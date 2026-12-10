// Engine "flow": motion from VideoToolbox VTOpticalFlow (Apple's ML optical
// flow), everything else in our own Metal kernels (shaders.metal).
//
// Per frame pair:
//   1. Frames larger than 1920x1080 are scaled down for the flow call, which
//      keeps the ML part at 1080p cost for 4K input.
//   2. VTOpticalFlow returns F01 and F10 at 1/8 of its input size.
//   3. refine: Lucas-Kanade steps put both flows on a 4-pixel grid with
//      sub-pixel accuracy (mode 0 only).
// Per output phase t:
//   4. splat + splat_resolve: both flows are projected to time t; collisions
//      are resolved by forward-backward consistency (mode 0).
//   5. synth_splat: the best-matching trajectory per pixel, or a one-sided
//      fallback where only one frame sees the spot (mode 0);
//      synth_linear: Super SloMo flow approximation (mode 1, for comparison).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>

#include "engine.h"
#include "shaders_src.h"  // generated: kShaderSource

#include <mach/mach_time.h>

#include <algorithm>
#include <cstddef>
#include <cmath>

namespace {

constexpr int kMaxFlowW = 1920;
constexpr int kMaxFlowH = 1080;

// Must match the structs in shaders.metal.
struct SynthParams {
    uint32_t width, height;
    float flowCell[2];
    float t;
    float occK;
    float edgeK;
};

struct SplatParams {
    uint32_t width, height, gw, gh;
    float cell;
    float tau;
    float flowScale[2];
    float occK;
};

struct RefineParams {
    uint32_t width, height, gw, gh;
    float flowCell[2];
    float cell;
    uint32_t iters;
    float priorScale[2];
    float priorCell[2];
};
static_assert(offsetof(RefineParams, flowCell) == 16, "float2 must be 8-byte aligned for Metal");
static_assert(offsetof(RefineParams, priorScale) == 32, "float2 must be 8-byte aligned for Metal");
static_assert(offsetof(SplatParams, flowScale) == 24, "float2 must be 8-byte aligned for Metal");
static_assert(offsetof(SynthParams, flowCell) == 8, "float2 must be 8-byte aligned for Metal");

struct SplatSynthParams {
    uint32_t width, height, gw, gh;
    float cell;
    float t;
    float edgeK;
    float covLo;
    float covHi;
    float matchK;
};

constexpr float kEdgeK = 0.5f;

double now_ms() {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return double(mach_absolute_time()) * tb.numer / tb.denom / 1e6;
}

double gpu_ms(id<MTLCommandBuffer> cb) { return (cb.GPUEndTime - cb.GPUStartTime) * 1e3; }

CVPixelBufferPoolRef make_pool(NSDictionary *attrs, int w, int h, OSType fmt) {
    NSMutableDictionary *a = [attrs mutableCopy] ?: [NSMutableDictionary dictionary];
    a[(id)kCVPixelBufferWidthKey] = @(w);
    a[(id)kCVPixelBufferHeightKey] = @(h);
    a[(id)kCVPixelBufferPixelFormatTypeKey] = @(fmt);
    a[(id)kCVPixelBufferMetalCompatibilityKey] = @YES;
    if (!a[(id)kCVPixelBufferIOSurfacePropertiesKey]) a[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    CVPixelBufferPoolRef pool = nullptr;
    CVPixelBufferPoolCreate(kCFAllocatorDefault, nullptr, (__bridge CFDictionaryRef)a, &pool);
    return pool;
}

CVPixelBufferRef from_pool(CVPixelBufferPoolRef pool) {
    CVPixelBufferRef pb = nullptr;
    CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
    return pb;
}

OSType first_format(id v) {
    if ([v isKindOfClass:[NSArray class]]) v = [(NSArray *)v firstObject];
    return [v isKindOfClass:[NSNumber class]] ? [(NSNumber *)v unsignedIntValue] : 0;
}

class FlowEngine final : public Engine {
public:
    ~FlowEngine() override {
        @autoreleasepool {
            if (proc_) [proc_ endSession];
        }
        for (CVPixelBufferRef pb : {fwd_, bwd_, smallA_, smallB_})
            if (pb) CVPixelBufferRelease(pb);
        for (CVPixelBufferPoolRef p : {framePool_, smallPool_})
            if (p) CVPixelBufferPoolRelease(p);
        if (texCache_) CFRelease(texCache_);
    }

    bool init(int w, int h, const FlowOptions &opt, std::string &err) {
        w_ = w;
        h_ = h;
        opt_ = opt;
        if (@available(macOS 15.4, *)) {
            if (!VTOpticalFlowConfiguration.isSupported) { err = "VTOpticalFlow is not supported on this machine"; return false; }
        } else {
            err = "VTOpticalFlow needs macOS 15.4 or later";
            return false;
        }
        // Flow resolution: the frame itself up to 1080p, otherwise scaled to fit.
        const double s = std::min({1.0, double(kMaxFlowW) / w, double(kMaxFlowH) / h});
        fw_ = s < 1.0 ? std::max(64, int(std::lround(w * s / 2)) * 2) : w;
        fh_ = s < 1.0 ? std::max(64, int(std::lround(h * s / 2)) * 2) : h;
        scaled_ = fw_ != w || fh_ != h;

        auto q = opt.quality ? VTOpticalFlowConfigurationQualityPrioritizationQuality
                             : VTOpticalFlowConfigurationQualityPrioritizationNormal;
        VTOpticalFlowConfiguration *cfg = [[VTOpticalFlowConfiguration alloc]
            initWithFrameWidth:fw_ frameHeight:fh_ qualityPrioritization:q
                      revision:VTOpticalFlowConfiguration.defaultRevision];
        if (!cfg) { err = "VTOpticalFlow rejected the flow size"; return false; }
        if (![cfg.frameSupportedPixelFormats containsObject:@(kCVPixelFormatType_64RGBAHalf)]) {
            err = "VTOpticalFlow does not accept RGBA16F on this OS version";
            return false;
        }
        proc_ = [[VTFrameProcessor alloc] init];
        NSError *e = nil;
        if (![proc_ startSessionWithConfiguration:cfg error:&e]) {
            err = std::string("VTOpticalFlow startSession failed: ") + (e ? e.description.UTF8String : "unknown");
            proc_ = nil;
            return false;
        }

        // Full-size frames: the plugin converts into these and reads results from them.
        framePool_ = make_pool(scaled_ ? nil : cfg.sourcePixelBufferAttributes, w, h, kCVPixelFormatType_64RGBAHalf);
        if (scaled_) smallPool_ = make_pool(cfg.sourcePixelBufferAttributes, fw_, fh_, kCVPixelFormatType_64RGBAHalf);
        NSDictionary *da = cfg.destinationPixelBufferAttributes;
        const int gw = [da[(id)kCVPixelBufferWidthKey] intValue] ?: fw_;
        const int gh = [da[(id)kCVPixelBufferHeightKey] intValue] ?: fh_;
        const OSType ffmt = first_format(da[(id)kCVPixelBufferPixelFormatTypeKey]);
        if (ffmt != kCVPixelFormatType_TwoComponent16Half) {
            err = "VTOpticalFlow returns an unexpected flow format";
            return false;
        }
        CVPixelBufferPoolRef flowPool = make_pool(da, gw, gh, ffmt);
        if (!framePool_ || (scaled_ && !smallPool_) || !flowPool) {
            if (flowPool) CVPixelBufferPoolRelease(flowPool);
            err = "CVPixelBufferPoolCreate failed";
            return false;
        }
        fwd_ = from_pool(flowPool);
        bwd_ = from_pool(flowPool);
        CVPixelBufferPoolRelease(flowPool);  // buffers keep it alive
        if (scaled_) {
            smallA_ = from_pool(smallPool_);
            smallB_ = from_pool(smallPool_);
        }
        if (!fwd_ || !bwd_ || (scaled_ && (!smallA_ || !smallB_))) { err = "cannot allocate flow buffers"; return false; }
        flowObj_ = [[VTFrameProcessorOpticalFlow alloc] initWithForwardFlow:fwd_ backwardFlow:bwd_];
        // The flow buffer has a standard size (e.g. 240x135 for both 1920x1080
        // and 1920x800); the flow fills its top-left ceil(fw/C) x ceil(fh/C)
        // cells, C = 4 or 8 input pixels, and values are in cells. C is the
        // smallest power of two whose grid fits the buffer; this matched all
        // twelve sizes measured (720x480 .. 3840x2160, 16:9 and not).
        int C = 1;
        while ((fw_ + C - 1) / C > gw || (fh_ + C - 1) / C > gh) C *= 2;
        flowCell_[0] = float(C) * float(w) / float(fw_);
        flowCell_[1] = float(C) * float(h) / float(fh_);

        device_ = MTLCreateSystemDefaultDevice();
        if (!device_) { err = "no Metal device"; return false; }
        queue_ = [device_ newCommandQueue];
        NSError *ce = nil;
        id<MTLLibrary> lib = [device_ newLibraryWithSource:[NSString stringWithUTF8String:kShaderSource] options:nil error:&ce];
        if (!lib) { err = std::string("Metal shader compile failed: ") + ce.localizedDescription.UTF8String; return false; }
        for (auto [name, slot] : {std::pair{@"synth_linear", &synth_}, std::pair{@"downscale", &downscale_},
                                  std::pair{@"splat", &splat_}, std::pair{@"splat_resolve", &resolve_},
                                  std::pair{@"synth_splat", &synthSplat_}, std::pair{@"refine", &refine_},
                                  std::pair{@"refine_up", &refineUp_}}) {
            id<MTLFunction> f = [lib newFunctionWithName:name];
            *slot = f ? [device_ newComputePipelineStateWithFunction:f error:&ce] : nil;
            if (!*slot) { err = std::string("pipeline failed: ") + name.UTF8String; return false; }
        }
        if (CVMetalTextureCacheCreate(kCFAllocatorDefault, nullptr, device_, nullptr, &texCache_) != kCVReturnSuccess) {
            err = "CVMetalTextureCacheCreate failed";
            return false;
        }
        const int cell = std::max(1, opt.cell);
        gw_ = (w + cell - 1) / cell;
        gh_ = (h + cell - 1) / cell;
        sgw_ = (fw_ + cell - 1) / cell;
        sgh_ = (fh_ + cell - 1) / cell;
        return true;
    }

    const StageTimes *times() const override { return &times_; }

    CVPixelBufferRef newSourceBuffer() override { return from_pool(framePool_); }
    CVPixelBufferRef newDestinationBuffer() override { return from_pool(framePool_); }

    bool interpolate(CVPixelBufferRef a, CVPixelBufferRef b, const std::vector<float> &phases,
                     const std::vector<CVPixelBufferRef> &out, bool sequential, std::string &err) override {
        @autoreleasepool {
            const double t_start = now_ms();
            times_ = StageTimes{};
            std::vector<CVMetalTextureRef> holders;
            auto wrap = [&](CVPixelBufferRef pb, MTLPixelFormat fmt) -> id<MTLTexture> {
                CVMetalTextureRef h = nullptr;
                CVReturn r = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, texCache_, pb, nullptr, fmt,
                                                                       CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, &h);
                if (r != kCVReturnSuccess || !h) return nil;
                holders.push_back(h);
                return CVMetalTextureGetTexture(h);
            };
            auto release = [&] { for (auto h : holders) CFRelease(h); holders.clear(); };

            // 1. Bring the pair down to the flow resolution if needed.
            CVPixelBufferRef fa = a, fb = b;
            if (scaled_) {
                // In sequential order the previous "b" is this call's "a".
                const bool reuse = sequential && prevB_ == a;
                if (reuse) std::swap(smallA_, smallB_);
                id<MTLCommandBuffer> cb = [queue_ commandBuffer];
                id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                [enc setComputePipelineState:downscale_];
                for (int k = reuse ? 1 : 0; k < 2; k++) {
                    id<MTLTexture> s = wrap(k ? b : a, MTLPixelFormatRGBA16Float);
                    id<MTLTexture> d = wrap(k ? smallB_ : smallA_, MTLPixelFormatRGBA16Float);
                    if (!s || !d) { [enc endEncoding]; release(); err = "cannot wrap frame for downscale"; return false; }
                    [enc setTexture:s atIndex:0];
                    [enc setTexture:d atIndex:1];
                    dispatch(enc, downscale_, fw_, fh_);
                }
                [enc endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                release();
                if (cb.status != MTLCommandBufferStatusCompleted) { err = "downscale failed"; return false; }
                fa = smallA_;
                fb = smallB_;
            }
            prevB_ = b;
            const double t_flow = now_ms();
            times_.downscale = t_flow - t_start;

            // 2. Bidirectional flow (one call returns F01 and F10).
            VTFrameProcessorFrame *va = [[VTFrameProcessorFrame alloc] initWithBuffer:fa presentationTimeStamp:CMTimeMake(ts_, 1000)];
            VTFrameProcessorFrame *vb = [[VTFrameProcessorFrame alloc] initWithBuffer:fb presentationTimeStamp:CMTimeMake(ts_ + 1000, 1000)];
            ts_ += 1000;
            // Always Random: with Sequential, quality-mode flow drifted into
            // large wrong motion over flat areas for dozens of frames
            // (occlusion test, worst frame 17 dB vs 36 dB with Random), and
            // Sequential was not faster in normal mode.
            VTOpticalFlowParameters *p = [[VTOpticalFlowParameters alloc] initWithSourceFrame:va nextFrame:vb
                                                                               submissionMode:VTOpticalFlowParametersSubmissionModeRandom
                                                                       destinationOpticalFlow:flowObj_];
            NSError *e = nil;
            if (!p || ![proc_ processWithParameters:p error:&e]) {
                err = std::string("VTOpticalFlow: ") + (e ? e.description.UTF8String : "parameters rejected");
                return false;
            }
            times_.flow = now_ms() - t_flow;

            // 3. Synthesis, all phases in one command buffer.
            id<MTLTexture> t0 = wrap(a, MTLPixelFormatRGBA16Float);
            id<MTLTexture> t1 = wrap(b, MTLPixelFormatRGBA16Float);
            id<MTLTexture> tf = wrap(fwd_, MTLPixelFormatRG16Float);
            id<MTLTexture> tb = wrap(bwd_, MTLPixelFormatRG16Float);
            if (!t0 || !t1 || !tf || !tb) { release(); err = "cannot wrap synthesis inputs"; return false; }
            std::vector<id<MTLTexture>> outs;
            for (size_t k = 0; k < phases.size(); k++) {
                outs.push_back(wrap(out[k], MTLPixelFormatRGBA16Float));
                if (!outs.back()) { release(); err = "cannot wrap output frame"; return false; }
            }
            const bool splat = opt_.mode == 0;
            if (splat && !ensureSplat(phases.size())) { release(); err = "cannot allocate splat buffers"; return false; }
            const float occK = 1.0f / (opt_.occSigma * opt_.occSigma);

            // Refinement gets its own command buffer so its GPU time can be read
            // separately; both are committed before waiting.
            id<MTLCommandBuffer> rcb = nil;
            if (splat) {
                rcb = [queue_ commandBuffer];
                id<MTLBlitCommandEncoder> blit = [rcb blitCommandEncoder];
                for (size_t k = 0; k < 2 * phases.size(); k++) [blit fillBuffer:acc_[k] range:NSMakeRange(0, acc_[k].length) value:0];
                [blit endEncoding];
                id<MTLComputeCommandEncoder> renc = [rcb computeCommandEncoder];
                const uint32_t iters = uint32_t(std::max(0, opt_.refine));
                const float cell = float(std::max(1, opt_.cell));
                if (!scaled_) {
                    for (int side = 0; side < 2; side++) {
                        RefineParams rp{uint32_t(w_), uint32_t(h_), uint32_t(gw_), uint32_t(gh_), {flowCell_[0], flowCell_[1]},
                                        cell, iters, {1, 1}, {1, 1}};
                        [renc setComputePipelineState:refine_];
                        [renc setTexture:side ? t1 : t0 atIndex:0];
                        [renc setTexture:side ? t0 : t1 atIndex:1];
                        [renc setTexture:side ? tb : tf atIndex:2];
                        [renc setTexture:refined_[side] atIndex:3];
                        [renc setBytes:&rp length:sizeof(rp) atIndex:0];
                        dispatch(renc, refine_, gw_, gh_);
                    }
                } else {
                    // Level 1 on the scaled-down pair (cheap, catches errors of
                    // several full-size pixels), level 2 at full size.
                    id<MTLTexture> s0 = wrap(smallA_, MTLPixelFormatRGBA16Float);
                    id<MTLTexture> s1 = wrap(smallB_, MTLPixelFormatRGBA16Float);
                    if (!s0 || !s1) { [renc endEncoding]; release(); err = "cannot wrap scaled frames"; return false; }
                    const float sx = float(fw_) / float(w_), sy = float(fh_) / float(h_);
                    for (int side = 0; side < 2; side++) {
                        RefineParams rp{uint32_t(fw_), uint32_t(fh_), uint32_t(sgw_), uint32_t(sgh_),
                                        {flowCell_[0] * sx, flowCell_[1] * sy}, cell, iters, {1, 1}, {1, 1}};
                        [renc setComputePipelineState:refine_];
                        [renc setTexture:side ? s1 : s0 atIndex:0];
                        [renc setTexture:side ? s0 : s1 atIndex:1];
                        [renc setTexture:side ? tb : tf atIndex:2];
                        [renc setTexture:refinedS_[side] atIndex:3];
                        [renc setBytes:&rp length:sizeof(rp) atIndex:0];
                        dispatch(renc, refine_, sgw_, sgh_);
                    }
                    for (int side = 0; side < 2; side++) {
                        RefineParams rp{uint32_t(w_), uint32_t(h_), uint32_t(gw_), uint32_t(gh_), {flowCell_[0], flowCell_[1]},
                                        cell, uint32_t(std::max(0, opt_.refineFull)), {1.0f / sx, 1.0f / sy},
                                        {cell / sx, cell / sy}};
                        [renc setComputePipelineState:refineUp_];
                        [renc setTexture:side ? t1 : t0 atIndex:0];
                        [renc setTexture:side ? t0 : t1 atIndex:1];
                        [renc setTexture:refinedS_[side] atIndex:2];
                        [renc setTexture:refined_[side] atIndex:3];
                        [renc setBytes:&rp length:sizeof(rp) atIndex:0];
                        dispatch(renc, refineUp_, gw_, gh_);
                    }
                }
                [renc endEncoding];
                [rcb commit];
            }
            id<MTLCommandBuffer> cb = [queue_ commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
            for (size_t k = 0; k < phases.size(); k++) {
                const float t = phases[k];
                if (splat) {
                    // Project F01 to time t (frame 0's view) and F10 to time t (frame 1's view).
                    for (int side = 0; side < 2; side++) {
                        SplatParams pp{uint32_t(w_), uint32_t(h_), uint32_t(gw_), uint32_t(gh_), float(std::max(1, opt_.cell)),
                                       side ? 1.0f - t : t, {0, 0}, occK};
                        [enc setComputePipelineState:splat_];
                        [enc setTexture:refined_[side] atIndex:0];
                        [enc setTexture:refined_[1 - side] atIndex:1];
                        [enc setBuffer:acc_[2 * k + side] offset:0 atIndex:0];
                        [enc setBytes:&pp length:sizeof(pp) atIndex:1];
                        dispatch(enc, splat_, gw_, gh_);
                        [enc setComputePipelineState:resolve_];
                        [enc setTexture:proj_[2 * k + side] atIndex:0];
                        dispatch(enc, resolve_, gw_, gh_);
                    }
                    SplatSynthParams sp{uint32_t(w_), uint32_t(h_), uint32_t(gw_), uint32_t(gh_), float(std::max(1, opt_.cell)),
                                        t, kEdgeK, 0.05f, 0.5f, 1.0f / (opt_.matchSigma * opt_.matchSigma)};
                    [enc setComputePipelineState:synthSplat_];
                    [enc setTexture:t0 atIndex:0];
                    [enc setTexture:t1 atIndex:1];
                    [enc setTexture:proj_[2 * k] atIndex:2];
                    [enc setTexture:proj_[2 * k + 1] atIndex:3];
                    [enc setTexture:outs[k] atIndex:4];
                    [enc setBytes:&sp length:sizeof(sp) atIndex:0];
                    dispatch(enc, synthSplat_, w_, h_);
                } else {
                    SynthParams sp{uint32_t(w_), uint32_t(h_), {flowCell_[0], flowCell_[1]}, t, occK, kEdgeK};
                    [enc setComputePipelineState:synth_];
                    [enc setTexture:t0 atIndex:0];
                    [enc setTexture:t1 atIndex:1];
                    [enc setTexture:tf atIndex:2];
                    [enc setTexture:tb atIndex:3];
                    [enc setTexture:outs[k] atIndex:4];
                    [enc setBytes:&sp length:sizeof(sp) atIndex:0];
                    dispatch(enc, synth_, w_, h_);
                }
            }
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            release();
            if (cb.status != MTLCommandBufferStatusCompleted || (rcb && rcb.status != MTLCommandBufferStatusCompleted)) {
                err = "synthesis failed";
                return false;
            }
            if (rcb) times_.refineGpu = gpu_ms(rcb);
            times_.synthGpu = gpu_ms(cb);
            times_.total = now_ms() - t_start;
            return true;
        }
    }

private:
    // Two accumulators and two projected-flow textures per phase.
    bool ensureSplat(size_t phases) {
        for (int k = 0; k < 4; k++) {
            id<MTLTexture> __strong &r = k < 2 ? refined_[k] : refinedS_[k - 2];
            if (r || (k >= 2 && !scaled_)) continue;
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG32Float
                                                                                          width:k < 2 ? gw_ : sgw_
                                                                                         height:k < 2 ? gh_ : sgh_
                                                                                      mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            td.storageMode = MTLStorageModePrivate;
            r = [device_ newTextureWithDescriptor:td];
            if (!r) return false;
        }
        while (acc_.size() < 2 * phases) {
            id<MTLBuffer> b = [device_ newBufferWithLength:size_t(gw_) * gh_ * 4 * sizeof(float) options:MTLResourceStorageModePrivate];
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float
                                                                                          width:gw_ height:gh_ mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            td.storageMode = MTLStorageModePrivate;
            id<MTLTexture> t = [device_ newTextureWithDescriptor:td];
            if (!b || !t) return false;
            acc_.push_back(b);
            proj_.push_back(t);
        }
        return true;
    }

    static void dispatch(id<MTLComputeCommandEncoder> enc, id<MTLComputePipelineState> ps, int w, int h) {
        NSUInteger tw = ps.threadExecutionWidth;
        NSUInteger th = std::min<NSUInteger>(std::max<NSUInteger>(ps.maxTotalThreadsPerThreadgroup / tw, 1), 16);
        [enc dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
    }

    int w_ = 0, h_ = 0, fw_ = 0, fh_ = 0, gw_ = 0, gh_ = 0, sgw_ = 0, sgh_ = 0;
    bool scaled_ = false;
    FlowOptions opt_;
    float flowCell_[2] = {8, 8};  // frame pixels per VTOpticalFlow cell
    int64_t ts_ = 0;
    StageTimes times_;

    VTFrameProcessor *proc_ = nil;
    VTFrameProcessorOpticalFlow *flowObj_ = nil;
    CVPixelBufferPoolRef framePool_ = nullptr, smallPool_ = nullptr;
    CVPixelBufferRef fwd_ = nullptr, bwd_ = nullptr, smallA_ = nullptr, smallB_ = nullptr;
    CVPixelBufferRef prevB_ = nullptr;  // identity only, never dereferenced

    id<MTLDevice> device_ = nil;
    id<MTLCommandQueue> queue_ = nil;
    id<MTLComputePipelineState> synth_ = nil, downscale_ = nil, splat_ = nil, resolve_ = nil, synthSplat_ = nil, refine_ = nil;
    id<MTLTexture> refined_[2] = {nil, nil};   // F01, F10 on the splat grid
    id<MTLTexture> refinedS_[2] = {nil, nil};  // same on the scaled-down pair (frames above 1080p)
    id<MTLComputePipelineState> refineUp_ = nil;
    std::vector<id<MTLBuffer>> acc_;
    std::vector<id<MTLTexture>> proj_;
    CVMetalTextureCacheRef texCache_ = nullptr;
};

}  // namespace

std::unique_ptr<Engine> make_flow_engine(int width, int height, const FlowOptions &opt, std::string &err) {
    @autoreleasepool {
        auto e = std::make_unique<FlowEngine>();
        if (!e->init(width, height, opt, err)) return nullptr;
        return e;
    }
}
