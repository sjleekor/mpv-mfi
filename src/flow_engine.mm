// Engine "flow": motion from VideoToolbox VTOpticalFlow (Apple's ML optical
// flow, motion=0) or from our own block matching (motion=1); everything else
// in our own Metal kernels (shaders.metal).
//
// Per frame pair:
//   1. Frames larger than 1920x1080 are scaled down for motion estimation,
//      which keeps it at 1080p cost for 4K input.
//   2. motion=0: VTOpticalFlow returns F01 and F10 at 1/8 of its input size.
//      motion=1: hierarchical block matching (bm_*) returns integer F01 and
//      F10 on an 8-pixel grid.
//   3. refine / refine_up: Lucas-Kanade steps put both flows on a 4-pixel
//      grid with sub-pixel accuracy (mode 0 only); above 1080p a second pass
//      runs at full size.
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
#include <map>
#include <mutex>
#include <tuple>
#include <vector>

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
static_assert(offsetof(SynthParams, flowCell) == 8, "float2 must be 8-byte aligned for Metal");

struct BMParams {
    uint32_t width, height, bw, bh, block;
    int32_t radius;
    float priorScale;
    float lambda;
    uint32_t usePrior;
    float outCost;
    uint32_t temporal;
    int32_t tmargin;
};

constexpr int kBlock = 8;         // block matching block size and spacing (bm_search assumes 8)
constexpr int kCoarseRadius = 8;  // full search radius on the coarsest level
constexpr int kMaxLevels = 6;
// bmTemporal: levels that get the previous pair's vectors as candidates (the
// finest ones; on coarser levels they kept false edge matches alive: stairs
// -6 dB with all five levels), and the frame-edge band without them, in
// blocks (stairs -0.16 dB with 4 blocks on level 1, +0.05 with 8).
constexpr int kTemporalLevels = 2;
constexpr int kTemporalMargin = 8;

struct SplatSynthParams {
    uint32_t width, height, gw, gh;
    float cell;
    float t;
    float edgeK;
    float covLo;
    float covHi;
    float matchK;
    uint32_t debug;
    float zero;
    float fade;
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

// VTOpticalFlow sessions outlive engines. mpv rebuilds the filter on every
// seek, and starting a session takes about 0.5 s (1080p), which stalled each
// seek; a session from the last engine with the same flow size and quality
// is taken over instead. At most kIdlePerKey idle sessions are kept per key.
bool log_on() {  // MFI_LOG=1, as in plugin.mm
    static const bool on = [] { const char *v = getenv("MFI_LOG"); return v && *v && *v != '0'; }();
    return on;
}

struct VTSession {
    VTFrameProcessor *proc;
    VTOpticalFlowConfiguration *cfg;
};
using VTKey = std::tuple<int, int, int>;  // flow width, height, quality
constexpr size_t kIdlePerKey = 2;
std::mutex g_vtMutex;
std::map<VTKey, std::vector<VTSession>> &vt_idle() {
    static auto *m = new std::map<VTKey, std::vector<VTSession>>;  // never destroyed: outlives engines at exit
    return *m;
}

class FlowEngine final : public Engine {
public:
    ~FlowEngine() override {
        @autoreleasepool {
            if (proc_) {
                std::lock_guard<std::mutex> lock(g_vtMutex);
                auto &idle = vt_idle()[VTKey{fw_, fh_, opt_.quality}];
                if (idle.size() < kIdlePerKey) idle.push_back({proc_, cfg_});
                else [proc_ endSession];
                if (log_on()) fprintf(stderr, "mfi: VTOpticalFlow session parked (%zu idle)\n", idle.size());
                proc_ = nil;
            }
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
        vt_ = opt.motion == 0;
        if (!vt_ && opt.mode != 0) { err = "mode=1 needs motion=vt"; return false; }
        // Motion resolution: the frame itself up to 1080p, otherwise scaled to fit.
        const double s = std::min({1.0, double(kMaxFlowW) / w, double(kMaxFlowH) / h});
        fw_ = s < 1.0 ? std::max(64, int(std::lround(w * s / 2)) * 2) : w;
        fh_ = s < 1.0 ? std::max(64, int(std::lround(h * s / 2)) * 2) : h;
        scaled_ = fw_ != w || fh_ != h;

        NSDictionary *srcAttrs = nil;
        if (vt_ && !initVT(srcAttrs, err)) return false;

        // Full-size frames: the plugin converts into these and reads results from them.
        framePool_ = make_pool(scaled_ ? nil : srcAttrs, w, h, kCVPixelFormatType_64RGBAHalf);
        if (scaled_) smallPool_ = make_pool(srcAttrs, fw_, fh_, kCVPixelFormatType_64RGBAHalf);
        if (!framePool_ || (scaled_ && !smallPool_)) { err = "CVPixelBufferPoolCreate failed"; return false; }
        if (scaled_) {
            smallA_ = from_pool(smallPool_);
            smallB_ = from_pool(smallPool_);
            if (!smallA_ || !smallB_) { err = "cannot allocate scaled frames"; return false; }
        }

        device_ = MTLCreateSystemDefaultDevice();
        if (!device_) { err = "no Metal device"; return false; }
        queue_ = [device_ newCommandQueue];
        NSError *ce = nil;
        id<MTLLibrary> lib = [device_ newLibraryWithSource:[NSString stringWithUTF8String:kShaderSource] options:nil error:&ce];
        if (!lib) { err = std::string("Metal shader compile failed: ") + ce.localizedDescription.UTF8String; return false; }
        for (auto [name, slot] : {std::pair{@"synth_linear", &synth_}, std::pair{@"downscale", &downscale_},
                                  std::pair{@"splat", &splat_}, std::pair{@"splat_resolve", &resolve_},
                                  std::pair{@"synth_splat", &synthSplat_}, std::pair{@"refine", &refine_},
                                  std::pair{@"refine_up", &refineUp_}, std::pair{@"bm_luma", &bmLuma_},
                                  std::pair{@"bm_down", &bmDown_}, std::pair{@"bm_search", &bmSearch_},
                                  std::pair{@"luma_sum", &lumaSum_}}) {
            id<MTLFunction> f = [lib newFunctionWithName:name];
            *slot = f ? [device_ newComputePipelineStateWithFunction:f error:&ce] : nil;
            if (!*slot) { err = std::string("pipeline failed: ") + name.UTF8String; return false; }
        }
        if (bmSearch_.threadExecutionWidth != 32) {  // bm_search: one 32-lane SIMD group per block
            err = "block matching needs a SIMD width of 32";
            return false;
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
        if (!vt_ && !initBM()) { err = "cannot allocate block matching textures"; return false; }
        sums_ = [device_ newBufferWithLength:2 * sizeof(float) options:MTLResourceStorageModePrivate];
        if (!sums_) { err = "cannot allocate brightness buffer"; return false; }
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
            if (vt_) {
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
            }

            // 3. Synthesis, all phases in one command buffer.
            id<MTLTexture> t0 = wrap(a, MTLPixelFormatRGBA16Float);
            id<MTLTexture> t1 = wrap(b, MTLPixelFormatRGBA16Float);
            id<MTLTexture> tf = vt_ ? wrap(fwd_, MTLPixelFormatRG16Float) : nil;
            id<MTLTexture> tb = vt_ ? wrap(bwd_, MTLPixelFormatRG16Float) : nil;
            id<MTLTexture> s0 = scaled_ ? wrap(smallA_, MTLPixelFormatRGBA16Float) : t0;
            id<MTLTexture> s1 = scaled_ ? wrap(smallB_, MTLPixelFormatRGBA16Float) : t1;
            if (!t0 || !t1 || !s0 || !s1 || (vt_ && (!tf || !tb))) { release(); err = "cannot wrap synthesis inputs"; return false; }
            std::vector<id<MTLTexture>> outs;
            for (size_t k = 0; k < phases.size(); k++) {
                outs.push_back(wrap(out[k], MTLPixelFormatRGBA16Float));
                if (!outs.back()) { release(); err = "cannot wrap output frame"; return false; }
            }
            const bool splat = opt_.mode == 0;
            if (splat && !ensureSplat(phases.size())) { release(); err = "cannot allocate splat buffers"; return false; }
            const float occK = 1.0f / (opt_.occSigma * opt_.occSigma);

            // Block matching, refinement and synthesis get their own command
            // buffers so their GPU times can be read separately; all are
            // committed before waiting.
            id<MTLCommandBuffer> mcb = nil;
            if (!vt_) {
                mcb = [queue_ commandBuffer];
                id<MTLComputeCommandEncoder> menc = [mcb computeCommandEncoder];
                encodeBM(menc, s0, s1, sequential);
                [menc endEncoding];
                [mcb commit];
            }
            id<MTLCommandBuffer> rcb = nil;
            if (splat) {
                rcb = [queue_ commandBuffer];
                id<MTLBlitCommandEncoder> blit = [rcb blitCommandEncoder];
                for (size_t k = 0; k < 2 * phases.size(); k++) [blit fillBuffer:acc_[k] range:NSMakeRange(0, acc_[k].length) value:0];
                [blit fillBuffer:sums_ range:NSMakeRange(0, sums_.length) value:0];
                [blit endEncoding];
                id<MTLComputeCommandEncoder> renc = [rcb computeCommandEncoder];
                // Mean brightness of the pair, for synth_splat (fades).
                [renc setComputePipelineState:lumaSum_];
                [renc setTexture:s0 atIndex:0];
                [renc setTexture:s1 atIndex:1];
                [renc setBuffer:sums_ offset:0 atIndex:0];
                dispatch(renc, lumaSum_, (fw_ + 7) / 8, (fh_ + 7) / 8);
                const uint32_t iters = uint32_t(std::max(0, opt_.refine));
                const float cell = float(std::max(1, opt_.cell));
                const float sx = float(fw_) / float(w_), sy = float(fh_) / float(h_);
                // Level 1 at the motion resolution, from VTOpticalFlow or from
                // the block vectors. Above 1080p it runs on the scaled-down pair
                // (cheap, catches errors of several full-size pixels) and
                // level 2 refines at full size.
                id<MTLTexture> __strong *lvl1 = scaled_ ? refinedS_ : refined_;
                const int lgw = scaled_ ? sgw_ : gw_, lgh = scaled_ ? sgh_ : gh_;
                for (int side = 0; side < 2; side++) {
                    RefineParams rp{uint32_t(fw_), uint32_t(fh_), uint32_t(lgw), uint32_t(lgh),
                                    {flowCell_[0] * sx, flowCell_[1] * sy}, cell, iters, {1, 1},
                                    {float(kBlock), float(kBlock)}};
                    id<MTLComputePipelineState> ps = vt_ ? refine_ : refineUp_;
                    [renc setComputePipelineState:ps];
                    [renc setTexture:side ? s1 : s0 atIndex:0];
                    [renc setTexture:side ? s0 : s1 atIndex:1];
                    [renc setTexture:vt_ ? (side ? tb : tf) : vec_[side][1][0] atIndex:2];
                    [renc setTexture:lvl1[side] atIndex:3];
                    [renc setBytes:&rp length:sizeof(rp) atIndex:0];
                    dispatch(renc, ps, lgw, lgh);
                }
                if (scaled_) {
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
                                       side ? 1.0f - t : t, occK};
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
                                        t, kEdgeK, 0.05f, 0.5f, 1.0f / (opt_.matchSigma * opt_.matchSigma),
                                        uint32_t(opt_.debug), opt_.zero, opt_.fade};
                    [enc setComputePipelineState:synthSplat_];
                    [enc setTexture:t0 atIndex:0];
                    [enc setTexture:t1 atIndex:1];
                    [enc setTexture:proj_[2 * k] atIndex:2];
                    [enc setTexture:proj_[2 * k + 1] atIndex:3];
                    [enc setTexture:outs[k] atIndex:4];
                    [enc setBytes:&sp length:sizeof(sp) atIndex:0];
                    [enc setBuffer:sums_ offset:0 atIndex:1];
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
            if (cb.status != MTLCommandBufferStatusCompleted || (rcb && rcb.status != MTLCommandBufferStatusCompleted) ||
                (mcb && mcb.status != MTLCommandBufferStatusCompleted)) {
                err = "synthesis failed";
                return false;
            }
            if (mcb) times_.flow = gpu_ms(mcb);

            if (rcb) times_.refineGpu = gpu_ms(rcb);
            times_.synthGpu = gpu_ms(cb);
            times_.total = now_ms() - t_start;
            return true;
        }
    }

private:
    bool initVT(NSDictionary *__strong &srcAttrs, std::string &err) {
        if (@available(macOS 15.4, *)) {
            if (!VTOpticalFlowConfiguration.isSupported) { err = "VTOpticalFlow is not supported on this machine"; return false; }
        } else {
            err = "VTOpticalFlow needs macOS 15.4 or later";
            return false;
        }
        {
            std::lock_guard<std::mutex> lock(g_vtMutex);
            auto &idle = vt_idle()[VTKey{fw_, fh_, opt_.quality}];
            if (!idle.empty()) {
                proc_ = idle.back().proc;
                cfg_ = idle.back().cfg;
                idle.pop_back();
            }
        }
        if (log_on()) fprintf(stderr, "mfi: VTOpticalFlow session %s\n", proc_ ? "reused" : "new");
        if (!proc_) {
            auto q = opt_.quality ? VTOpticalFlowConfigurationQualityPrioritizationQuality
                                  : VTOpticalFlowConfigurationQualityPrioritizationNormal;
            cfg_ = [[VTOpticalFlowConfiguration alloc] initWithFrameWidth:fw_ frameHeight:fh_ qualityPrioritization:q
                                                                  revision:VTOpticalFlowConfiguration.defaultRevision];
            if (!cfg_) { err = "VTOpticalFlow rejected the flow size"; return false; }
            if (![cfg_.frameSupportedPixelFormats containsObject:@(kCVPixelFormatType_64RGBAHalf)]) {
                err = "VTOpticalFlow does not accept RGBA16F on this OS version";
                return false;
            }
            proc_ = [[VTFrameProcessor alloc] init];
            NSError *e = nil;
            if (![proc_ startSessionWithConfiguration:cfg_ error:&e]) {
                err = std::string("VTOpticalFlow startSession failed: ") + (e ? e.description.UTF8String : "unknown");
                proc_ = nil;
                return false;
            }
        }
        VTOpticalFlowConfiguration *cfg = cfg_;
        srcAttrs = cfg.sourcePixelBufferAttributes;
        NSDictionary *da = cfg.destinationPixelBufferAttributes;
        const int gw = [da[(id)kCVPixelBufferWidthKey] intValue] ?: fw_;
        const int gh = [da[(id)kCVPixelBufferHeightKey] intValue] ?: fh_;
        const OSType ffmt = first_format(da[(id)kCVPixelBufferPixelFormatTypeKey]);
        if (ffmt != kCVPixelFormatType_TwoComponent16Half) {
            err = "VTOpticalFlow returns an unexpected flow format";
            return false;
        }
        CVPixelBufferPoolRef flowPool = make_pool(da, gw, gh, ffmt);
        if (!flowPool) { err = "CVPixelBufferPoolCreate failed"; return false; }
        fwd_ = from_pool(flowPool);
        bwd_ = from_pool(flowPool);
        CVPixelBufferPoolRelease(flowPool);  // buffers keep it alive
        if (!fwd_ || !bwd_) { err = "cannot allocate flow buffers"; return false; }
        flowObj_ = [[VTFrameProcessorOpticalFlow alloc] initWithForwardFlow:fwd_ backwardFlow:bwd_];
        // The flow buffer has a standard size (e.g. 240x135 for both 1920x1080
        // and 1920x800); the flow fills its top-left ceil(fw/C) x ceil(fh/C)
        // cells, C = 4 or 8 input pixels, and values are in cells. C is the
        // smallest power of two whose grid fits the buffer; this matched all
        // twelve sizes measured (720x480 .. 3840x2160, 16:9 and not).
        int C = 1;
        while ((fw_ + C - 1) / C > gw || (fh_ + C - 1) / C > gh) C *= 2;
        flowCell_[0] = float(C) * float(w_) / float(fw_);
        flowCell_[1] = float(C) * float(h_) / float(fh_);
        return true;
    }

    // Luma pyramid of both frames and two vector fields (search, propagation)
    // per level and direction. Levels halve until the short side would drop
    // below 48 pixels.
    bool initBM() {
        int lw = fw_, lh = fh_;
        for (levels_ = 0; levels_ < kMaxLevels; levels_++) {
            lw_[levels_] = lw;
            lh_[levels_] = lh;
            if (std::min(lw, lh) / 2 < 48) { levels_++; break; }
            lw = (lw + 1) / 2;
            lh = (lh + 1) / 2;
        }
        auto tex = [&](MTLPixelFormat f, int w, int h) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            td.storageMode = MTLStorageModePrivate;
            return [device_ newTextureWithDescriptor:td];
        };
        for (int l = 0; l < levels_; l++) {
            const int bw = (lw_[l] + kBlock - 1) / kBlock, bh = (lh_[l] + kBlock - 1) / kBlock;
            for (int k = 0; k < 2; k++) {
                lum_[k][l] = tex(MTLPixelFormatR16Float, lw_[l], lh_[l]);
                if (!lum_[k][l]) return false;
                for (int pass = 0; pass < 2; pass++) {
                    vec_[k][pass][l] = tex(MTLPixelFormatRG32Float, bw, bh);
                    if (!vec_[k][pass][l]) return false;
                }
                if (opt_.bmTemporal) {
                    prevVec_[k][l] = tex(MTLPixelFormatRG32Float, bw, bh);
                    if (!prevVec_[k][l]) return false;
                }
            }
        }
        return true;
    }

    // Block matching on the motion-resolution pair; result in vec_[side][1][0].
    // With bmTemporal the previous pair's final vectors are kept by swapping
    // them into prevVec_ (no copy) and offered as candidates when this pair
    // directly follows it (not after a seek, a scene cut or an error).
    // The GPU runs this pair's search after the previous pair's on the same
    // queue, so the swapped textures hold finished results.
    void encodeBM(id<MTLComputeCommandEncoder> enc, id<MTLTexture> f0, id<MTLTexture> f1, bool sequential) {
        const bool temporal = opt_.bmTemporal && sequential && havePrev_;
        if (opt_.bmTemporal) {
            for (int side = 0; side < 2; side++)
                for (int l = 0; l < levels_; l++) std::swap(vec_[side][1][l], prevVec_[side][l]);
            havePrev_ = true;
        }
        for (int k = 0; k < 2; k++) {
            [enc setComputePipelineState:bmLuma_];
            [enc setTexture:k ? f1 : f0 atIndex:0];
            [enc setTexture:lum_[k][0] atIndex:1];
            dispatch(enc, bmLuma_, lw_[0], lh_[0]);
            for (int l = 1; l < levels_; l++) {
                [enc setComputePipelineState:bmDown_];
                [enc setTexture:lum_[k][l - 1] atIndex:0];
                [enc setTexture:lum_[k][l] atIndex:1];
                dispatch(enc, bmDown_, lw_[l], lh_[l]);
            }
        }
        [enc setComputePipelineState:bmSearch_];
        for (int l = levels_ - 1; l >= 0; l--) {
            const uint32_t bw = uint32_t((lw_[l] + kBlock - 1) / kBlock), bh = uint32_t((lh_[l] + kBlock - 1) / kBlock);
            const bool coarsest = l == levels_ - 1;
            for (int pass = 0; pass < 2; pass++) {
                for (int side = 0; side < 2; side++) {
                    BMParams bp{uint32_t(lw_[l]), uint32_t(lh_[l]), bw, bh, uint32_t(kBlock),
                                pass ? 1 : (coarsest ? kCoarseRadius : 2), pass ? 1.0f : 2.0f, opt_.bmLambda,
                                uint32_t(pass || !coarsest), opt_.bmOut,
                                uint32_t(temporal && pass == 0 && l < kTemporalLevels),
                                kTemporalMargin};
                    id<MTLTexture> prior = pass ? vec_[side][0][l] : (coarsest ? vec_[side][1][l] : vec_[side][1][l + 1]);
                    [enc setTexture:lum_[side][l] atIndex:0];
                    [enc setTexture:lum_[1 - side][l] atIndex:1];
                    [enc setTexture:prior atIndex:2];
                    [enc setTexture:vec_[side][pass][l] atIndex:3];
                    [enc setTexture:opt_.bmTemporal ? prevVec_[side][l] : prior atIndex:4];  // unread when off
                    [enc setBytes:&bp length:sizeof(bp) atIndex:0];
                    // One SIMD group per block, four per threadgroup.
                    [enc dispatchThreadgroups:MTLSizeMake((bw * bh + 3) / 4, 1, 1) threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
                }
            }
        }
    }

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
    bool vt_ = true;  // motion from VTOpticalFlow (else block matching)
    FlowOptions opt_;
    float flowCell_[2] = {8, 8};  // frame pixels per VTOpticalFlow cell
    int64_t ts_ = 0;
    StageTimes times_;

    VTFrameProcessor *proc_ = nil;
    VTOpticalFlowConfiguration *cfg_ = nil;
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
    id<MTLComputePipelineState> bmLuma_ = nil, bmDown_ = nil, bmSearch_ = nil, lumaSum_ = nil;
    id<MTLBuffer> sums_ = nil;  // mean brightness of the pair (luma_sum)
    int levels_ = 0, lw_[kMaxLevels] = {}, lh_[kMaxLevels] = {};
    id<MTLTexture> lum_[2][kMaxLevels] = {};        // luma pyramid of frame 0 and 1
    id<MTLTexture> vec_[2][2][kMaxLevels] = {};     // [direction][pass][level] block vectors
    id<MTLTexture> prevVec_[2][kMaxLevels] = {};    // previous pair's vec_[direction][1][level] (bmTemporal)
    bool havePrev_ = false;                         // prevVec_ holds a pair's vectors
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
