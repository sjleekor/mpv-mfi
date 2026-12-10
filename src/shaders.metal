// Colour conversion between VapourSynth planar YUV (8..16-bit integer) and
// the RGBA16F pixel buffers that VideoToolbox frame-rate conversion expects.
//
// Normalisation: n = (v - off) * scale, so for limited-range 8-bit luma
// off = 16, scale = 1/219; for chroma off = 128, scale = 1/224.
// The same offsets/scales are used in both directions, so a round trip is
// lossless apart from quantisation and chroma resampling.

#include <metal_stdlib>
using namespace metal;

struct ConvParams {
    uint  width;      // luma width
    uint  height;     // luma height
    uint  ssw;        // log2 chroma subsampling, horizontal
    uint  ssh;        // log2 chroma subsampling, vertical
    uint  strideY;    // luma stride in samples
    uint  strideC;    // chroma stride in samples
    uint  bps;        // bytes per sample: 1 or 2
    uint  maxv;       // (1 << bits) - 1
    float yOff;
    float yScale;
    float cOff;
    float cScale;
    float kr;
    float kb;
};

static inline float ld(device const uchar *p, uint idx, uint bps) {
    return bps == 1 ? float(p[idx]) : float(((device const ushort *)p)[idx]);
}

static inline void st(device uchar *p, uint idx, uint bps, float v, uint maxv) {
    uint q = uint(clamp(rint(v), 0.0f, float(maxv)));
    if (bps == 1) p[idx] = uchar(q);
    else ((device ushort *)p)[idx] = ushort(q);
}

static inline float3 ycbcr_to_rgb(float y, float cb, float cr, float kr, float kb) {
    float kg = 1.0f - kr - kb;
    float r = y + 2.0f * (1.0f - kr) * cr;
    float b = y + 2.0f * (1.0f - kb) * cb;
    float g = (y - kr * r - kb * b) / kg;
    return float3(r, g, b);
}

static inline float rgb_to_y(float3 c, float kr, float kb) {
    return kr * c.r + (1.0f - kr - kb) * c.g + kb * c.b;
}

// Chroma at luma position (x, y): the sample is replicated over its block.
// This is the exact inverse of the box average in rgba_to_chroma (both are
// linear, as is the YCbCr<->RGB matrix), so unchanged areas survive a round
// trip without chroma blur. Bilinear upsampling here cost about 11 dB of
// chroma PSNR on a static clip.
static inline float chroma_at(device const uchar *p, constant ConvParams &cp, uint x, uint y) {
    return ld(p, (y >> cp.ssh) * cp.strideC + (x >> cp.ssw), cp.bps);
}

kernel void yuv_to_rgba(device const uchar *Y [[buffer(0)]],
                        device const uchar *U [[buffer(1)]],
                        device const uchar *V [[buffer(2)]],
                        constant ConvParams &cp [[buffer(3)]],
                        texture2d<half, access::write> out [[texture(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= cp.width || gid.y >= cp.height) return;
    float y  = (ld(Y, gid.y * cp.strideY + gid.x, cp.bps) - cp.yOff) * cp.yScale;
    float cb = (chroma_at(U, cp, gid.x, gid.y) - cp.cOff) * cp.cScale;
    float cr = (chroma_at(V, cp, gid.x, gid.y) - cp.cOff) * cp.cScale;
    float3 rgb = ycbcr_to_rgb(y, cb, cr, cp.kr, cp.kb);
    out.write(half4(half3(rgb), 1.0h), gid);
}

kernel void rgba_to_luma(texture2d<half, access::read> in [[texture(0)]],
                         device uchar *Y [[buffer(0)]],
                         constant ConvParams &cp [[buffer(3)]],
                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= cp.width || gid.y >= cp.height) return;
    float3 c = float3(in.read(gid).rgb);
    float y = rgb_to_y(c, cp.kr, cp.kb);
    st(Y, gid.y * cp.strideY + gid.x, cp.bps, y / cp.yScale + cp.yOff, cp.maxv);
}

// One thread per chroma sample: box-average RGB over the subsampling block.
kernel void rgba_to_chroma(texture2d<half, access::read> in [[texture(0)]],
                           device uchar *U [[buffer(1)]],
                           device uchar *V [[buffer(2)]],
                           constant ConvParams &cp [[buffer(3)]],
                           uint2 gid [[thread_position_in_grid]]) {
    uint cw = (cp.width + (1u << cp.ssw) - 1) >> cp.ssw;
    uint ch = (cp.height + (1u << cp.ssh) - 1) >> cp.ssh;
    if (gid.x >= cw || gid.y >= ch) return;
    float3 acc = float3(0.0f);
    float n = 0.0f;
    for (uint dy = 0; dy < (1u << cp.ssh); dy++) {
        for (uint dx = 0; dx < (1u << cp.ssw); dx++) {
            uint2 p = uint2((gid.x << cp.ssw) + dx, (gid.y << cp.ssh) + dy);
            if (p.x < cp.width && p.y < cp.height) {
                acc += float3(in.read(p).rgb);
                n += 1.0f;
            }
        }
    }
    acc /= max(n, 1.0f);
    float y = rgb_to_y(acc, cp.kr, cp.kb);
    float cb = (acc.b - y) / (2.0f * (1.0f - cp.kb));
    float cr = (acc.r - y) / (2.0f * (1.0f - cp.kr));
    uint idx = gid.y * cp.strideC + gid.x;
    st(U, idx, cp.bps, cb / cp.cScale + cp.cOff, cp.maxv);
    st(V, idx, cp.bps, cr / cp.cScale + cp.cOff, cp.maxv);
}
