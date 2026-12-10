#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <CoreVideo/CoreVideo.h>

#include "metal_color.h"
#include "shaders_src.h"  // generated: kShaderSource

#include <cstring>
#include <vector>

namespace {

struct ConvParams {
    uint32_t width, height, ssw, ssh, strideY, strideC, bps, maxv;
    float yOff, yScale, cOff, cScale, kr, kb;
};

ConvParams make_params(const PlaneDesc &d, ptrdiff_t strideYBytes, ptrdiff_t strideCBytes) {
    ConvParams p{};
    const int bps = d.bits > 8 ? 2 : 1;
    const float s = float(1 << (d.bits - 8));
    p.width = d.width;
    p.height = d.height;
    p.ssw = d.ssw;
    p.ssh = d.ssh;
    p.strideY = uint32_t(strideYBytes / bps);
    p.strideC = uint32_t(strideCBytes / bps);
    p.bps = bps;
    p.maxv = (1u << d.bits) - 1;
    if (d.fullRange) {
        p.yOff = 0.0f;
        p.yScale = 1.0f / float(p.maxv);
        p.cOff = float(1 << (d.bits - 1));
        p.cScale = 1.0f / float(p.maxv);
    } else {
        p.yOff = 16.0f * s;
        p.yScale = 1.0f / (219.0f * s);
        p.cOff = 128.0f * s;
        p.cScale = 1.0f / (224.0f * s);
    }
    p.kr = float(d.kr);
    p.kb = float(d.kb);
    return p;
}

}  // namespace

void matrix_coeffs(int vsMatrix, int height, double &kr, double &kb) {
    switch (vsMatrix) {
    case 5:  // BT.470BG
    case 6:  // SMPTE 170M
        kr = 0.299; kb = 0.114; return;
    case 9:  // BT.2020 NCL
    case 10:
        kr = 0.2627; kb = 0.0593; return;
    case 1:
        kr = 0.2126; kb = 0.0722; return;
    default:  // unspecified: guess from size like most players do
        if (height < 720) { kr = 0.299; kb = 0.114; }
        else { kr = 0.2126; kb = 0.0722; }
    }
}

struct MetalColor::Impl {
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLComputePipelineState> toRGBA, toLuma, toChroma;
    CVMetalTextureCacheRef texCache = nullptr;
    // Staging buffers, reused across calls (one call at a time per instance).
    id<MTLBuffer> planes[3];
    size_t planeSize[3] = {0, 0, 0};

    id<MTLBuffer> staging(int i, size_t bytes) {
        if (planeSize[i] < bytes) {
            planes[i] = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
            planeSize[i] = bytes;
        }
        return planes[i];
    }

    id<MTLTexture> wrap(CVPixelBufferRef pb, CVMetalTextureRef *holder) {
        *holder = nullptr;
        CVReturn r = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, texCache, pb, nullptr, MTLPixelFormatRGBA16Float,
            CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, holder);
        if (r != kCVReturnSuccess || !*holder) return nil;
        return CVMetalTextureGetTexture(*holder);
    }

    void dispatch(id<MTLComputeCommandEncoder> enc, id<MTLComputePipelineState> ps, int w, int h) {
        [enc setComputePipelineState:ps];
        NSUInteger tw = ps.threadExecutionWidth;
        NSUInteger th = MAX(ps.maxTotalThreadsPerThreadgroup / tw, (NSUInteger)1);
        th = MIN(th, (NSUInteger)16);
        [enc dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
    }
};

MetalColor::MetalColor() {
    @autoreleasepool {
        auto *im = new Impl();
        im->device = MTLCreateSystemDefaultDevice();
        if (!im->device) { error_ = "no Metal device"; delete im; return; }
        im->queue = [im->device newCommandQueue];
        NSError *err = nil;
        NSString *src = [NSString stringWithUTF8String:kShaderSource];
        id<MTLLibrary> lib = [im->device newLibraryWithSource:src options:nil error:&err];
        if (!lib) {
            error_ = std::string("Metal shader compile failed: ") + err.localizedDescription.UTF8String;
            delete im; return;
        }
        auto pipe = [&](NSString *name) -> id<MTLComputePipelineState> {
            id<MTLFunction> f = [lib newFunctionWithName:name];
            NSError *e = nil;
            id<MTLComputePipelineState> ps = f ? [im->device newComputePipelineStateWithFunction:f error:&e] : nil;
            if (!ps) error_ = std::string("pipeline failed: ") + name.UTF8String;
            return ps;
        };
        im->toRGBA = pipe(@"yuv_to_rgba");
        im->toLuma = pipe(@"rgba_to_luma");
        im->toChroma = pipe(@"rgba_to_chroma");
        if (!im->toRGBA || !im->toLuma || !im->toChroma) { delete im; return; }
        if (CVMetalTextureCacheCreate(kCFAllocatorDefault, nullptr, im->device, nullptr, &im->texCache) != kCVReturnSuccess) {
            error_ = "CVMetalTextureCacheCreate failed";
            delete im; return;
        }
        impl_ = im;
    }
}

MetalColor::~MetalColor() {
    if (impl_) {
        if (impl_->texCache) CFRelease(impl_->texCache);
        delete impl_;
    }
}

bool MetalColor::toRGBA(const PlaneDesc &d, const uint8_t *const src[3], const ptrdiff_t stride[3],
                        CVPixelBufferRef dst) {
    @autoreleasepool {
        Impl *im = impl_;
        const int ch = (d.height + (1 << d.ssh) - 1) >> d.ssh;
        const size_t bytes[3] = {size_t(stride[0]) * d.height, size_t(stride[1]) * ch, size_t(stride[2]) * ch};
        id<MTLBuffer> bufs[3];
        for (int i = 0; i < 3; i++) {
            bufs[i] = im->staging(i, bytes[i]);
            std::memcpy(bufs[i].contents, src[i], bytes[i]);
        }
        CVMetalTextureRef holder = nullptr;
        id<MTLTexture> tex = im->wrap(dst, &holder);
        if (!tex) { error_ = "cannot wrap destination pixel buffer as Metal texture"; return false; }
        ConvParams p = make_params(d, stride[0], stride[1]);
        id<MTLCommandBuffer> cb = [im->queue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setBuffer:bufs[0] offset:0 atIndex:0];
        [enc setBuffer:bufs[1] offset:0 atIndex:1];
        [enc setBuffer:bufs[2] offset:0 atIndex:2];
        [enc setBytes:&p length:sizeof(p) atIndex:3];
        [enc setTexture:tex atIndex:0];
        im->dispatch(enc, im->toRGBA, d.width, d.height);
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        CFRelease(holder);
        if (cb.status != MTLCommandBufferStatusCompleted) { error_ = "toRGBA command buffer failed"; return false; }
        return true;
    }
}

bool MetalColor::fromRGBA(const PlaneDesc &d, CVPixelBufferRef src, uint8_t *const dst[3],
                          const ptrdiff_t stride[3]) {
    @autoreleasepool {
        Impl *im = impl_;
        const int ch = (d.height + (1 << d.ssh) - 1) >> d.ssh;
        const int cw = (d.width + (1 << d.ssw) - 1) >> d.ssw;
        const size_t bytes[3] = {size_t(stride[0]) * d.height, size_t(stride[1]) * ch, size_t(stride[2]) * ch};
        id<MTLBuffer> bufs[3];
        for (int i = 0; i < 3; i++) bufs[i] = im->staging(i, bytes[i]);
        CVMetalTextureRef holder = nullptr;
        id<MTLTexture> tex = im->wrap(src, &holder);
        if (!tex) { error_ = "cannot wrap source pixel buffer as Metal texture"; return false; }
        ConvParams p = make_params(d, stride[0], stride[1]);
        id<MTLCommandBuffer> cb = [im->queue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setTexture:tex atIndex:0];
        [enc setBuffer:bufs[0] offset:0 atIndex:0];
        [enc setBuffer:bufs[1] offset:0 atIndex:1];
        [enc setBuffer:bufs[2] offset:0 atIndex:2];
        [enc setBytes:&p length:sizeof(p) atIndex:3];
        im->dispatch(enc, im->toLuma, d.width, d.height);
        im->dispatch(enc, im->toChroma, cw, ch);
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        CFRelease(holder);
        if (cb.status != MTLCommandBufferStatusCompleted) { error_ = "fromRGBA command buffer failed"; return false; }
        for (int i = 0; i < 3; i++) std::memcpy(dst[i], bufs[i].contents, bytes[i]);
        return true;
    }
}
