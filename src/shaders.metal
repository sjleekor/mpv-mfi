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

// ---------------------------------------------------------------------------
// Flow engine (engine="flow"): motion from VTOpticalFlow, synthesis here.
// ---------------------------------------------------------------------------

constexpr sampler kLinear(coord::normalized, address::clamp_to_edge, filter::linear);

// Resamples `src` into `dst` (used to bring large frames down to the flow
// resolution). For an exact 2x reduction the bilinear tap at the centre of
// each 2x2 block is the box average.
kernel void downscale(texture2d<half, access::sample> src [[texture(0)]],
                      texture2d<half, access::write> dst [[texture(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    float2 uv = (float2(gid) + 0.5f) / float2(dst.get_width(), dst.get_height());
    dst.write(src.sample(kLinear, uv), gid);
}

// VTOpticalFlow writes into a buffer of a standard size; the flow fills only
// its top-left part, one cell per flowCell frame pixels, and the rest is
// padding. Values are in cells. vt_flow() maps a frame position onto the
// valid part and returns frame pixels.
static inline float2 vt_flow(texture2d<half, access::sample> f, float2 p, float2 size, float2 flowCell) {
    const float2 g = float2(f.get_width(), f.get_height());
    const float2 cells = p / flowCell;                       // cell coordinates
    const float2 hi = min(size / flowCell, g) - 0.5f;        // last valid cell centre
    const float2 uv = clamp(cells, 0.5f, hi) / g;
    return float2(f.sample(kLinear, uv).xy) * flowCell;
}

struct SynthParams {
    uint  width;      // frame size in pixels
    uint  height;
    float2 flowCell;  // frame pixels per VTOpticalFlow cell (also value -> pixels)
    float t;          // phase in (0, 1)
    float occK;       // 1 / sigma^2 of the forward-backward consistency error (frame pixels)
    float edgeK;      // weight falloff for samples that leave the frame (per pixel outside)
};

static inline float2 flow_at(texture2d<half, access::sample> f, float2 p, constant SynthParams &sp) {
    return vt_flow(f, p, float2(sp.width, sp.height), sp.flowCell);
}

// Forward-backward consistency at p for the flow pair (fwd, bwd):
// following fwd from p and then bwd should come back to p.
static inline float fb_error(texture2d<half, access::sample> fwd, texture2d<half, access::sample> bwd,
                             float2 p, constant SynthParams &sp) {
    float2 a = flow_at(fwd, p, sp);
    float2 b = flow_at(bwd, p + a, sp);
    return length(a + b);
}

// Keys bicubic sample (a = -0.75) at pixel position p (pixel centres at
// +0.5), using 9 bilinear taps instead of 16 point reads. Sharper than
// Catmull-Rom (a = -0.5): real clips +0.0..0.36 dB, synthetic scenes
// -0.0..0.23 dB.
constant float kKeysA = -0.75f;
static inline float4 sample_cubic(texture2d<half, access::sample> t, float2 p, float2 size) {
    const float2 sp = p - 0.5f;
    const float2 base = floor(sp);
    const float2 f = sp - base;
    const float2 tc = base + 0.5f;
    const float2 g = 1.0f - f;
    const float a = kKeysA;
    const float2 w0 = a * f * g * g;
    const float2 w1 = ((a + 2.0f) * f - (a + 3.0f)) * f * f + 1.0f;
    const float2 w2 = ((a + 2.0f) * g - (a + 3.0f)) * g * g + 1.0f;
    const float2 w3 = a * g * f * f;
    const float2 w12 = w1 + w2;
    const float2 u0 = (tc - 1.0f) / size;
    const float2 u3 = (tc + 2.0f) / size;
    const float2 u12 = (tc + w2 / w12) / size;
    float4 r = float4(0.0f);
    r += float4(t.sample(kLinear, float2(u0.x,  u0.y)))  * (w0.x  * w0.y);
    r += float4(t.sample(kLinear, float2(u12.x, u0.y)))  * (w12.x * w0.y);
    r += float4(t.sample(kLinear, float2(u3.x,  u0.y)))  * (w3.x  * w0.y);
    r += float4(t.sample(kLinear, float2(u0.x,  u12.y))) * (w0.x  * w12.y);
    r += float4(t.sample(kLinear, float2(u12.x, u12.y))) * (w12.x * w12.y);
    r += float4(t.sample(kLinear, float2(u3.x,  u12.y))) * (w3.x  * w12.y);
    r += float4(t.sample(kLinear, float2(u0.x,  u3.y)))  * (w0.x  * w3.y);
    r += float4(t.sample(kLinear, float2(u12.x, u3.y)))  * (w12.x * w3.y);
    r += float4(t.sample(kLinear, float2(u3.x,  u3.y)))  * (w3.x  * w3.y);
    return r;
}

// Distance (L1, pixels) by which p lies outside the frame.
static inline float outside(float2 p, float2 size) {
    float2 lo = max(-p, 0.0f);
    float2 hi = max(p - size, 0.0f);
    return lo.x + lo.y + hi.x + hi.y;
}

// One output frame at phase t between i0 and i1.
//   F_t->0 ~ -(1-t) t F01 + t^2 F10,  F_t->1 ~ (1-t)^2 F01 - t (1-t) F10
// (Jiang et al., Super SloMo, CVPR 2018), then backward warp of both frames,
// weighted by temporal distance, forward-backward consistency and whether the
// sample stayed inside the frame.
kernel void synth_linear(texture2d<half, access::sample> i0 [[texture(0)]],
                  texture2d<half, access::sample> i1 [[texture(1)]],
                  texture2d<half, access::sample> f01 [[texture(2)]],
                  texture2d<half, access::sample> f10 [[texture(3)]],
                  texture2d<half, access::write> out [[texture(4)]],
                  constant SynthParams &sp [[buffer(0)]],
                  uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= sp.width || gid.y >= sp.height) return;
    const float t = sp.t;
    const float2 size = float2(sp.width, sp.height);
    const float2 p = float2(gid) + 0.5f;
    const float2 a = flow_at(f01, p, sp);
    const float2 b = flow_at(f10, p, sp);
    const float2 p0 = p + (-(1.0f - t) * t * a + t * t * b);
    const float2 p1 = p + ((1.0f - t) * (1.0f - t) * a - t * (1.0f - t) * b);
    const float4 c0 = sample_cubic(i0, p0, size);
    const float4 c1 = sample_cubic(i1, p1, size);
    const float e0 = fb_error(f01, f10, p0, sp);
    const float e1 = fb_error(f10, f01, p1, sp);
    float w0 = (1.0f - t) * exp(-e0 * e0 * sp.occK - outside(p0, size) * sp.edgeK);
    float w1 = t * exp(-e1 * e1 * sp.occK - outside(p1, size) * sp.edgeK);
    // Both sides unreliable: fall back to a plain temporal blend.
    const float floor_w = 1e-3f;
    w0 += floor_w * (1.0f - t);
    w1 += floor_w * t;
    const float3 c = (w0 * c0.rgb + w1 * c1.rgb) / (w0 + w1);
    out.write(half4(half3(c), 1.0h), gid);
}

// ---------------------------------------------------------------------------
// Flow projection (forward splatting) for synthesis at phase t.
//
// Every cell of a coarse grid in the source frame is pushed along its flow to
// where it sits at time t (tau = t for frame 0 with F01, tau = 1 - t for
// frame 1 with F10). Where several cells land on the same spot the one with
// the better forward-backward consistency wins (softmax splatting, Niklaus &
// Liu, CVPR 2020): content that is about to be covered is inconsistent, so
// the object in front keeps its motion. Spots nothing lands on are areas that
// are not visible in that source frame at time t, so that frame gets no
// weight there. Accumulator per cell: (sum w*z*fx, sum w*z*fy, sum w*z, sum w).
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Flow refinement: the ML flow is smooth and 1/8 of the frame size, so in fine
// texture it is often a few tenths of a pixel off. Every cell of the splat
// grid runs a few Lucas-Kanade steps on luma over an 8x8 window (Lucas &
// Kanade 1981) and keeps a step only if it lowers the window's SAD.
// Output: flow in frame pixels at the splat grid.
// ---------------------------------------------------------------------------

// Keep float2 members at 8-byte offsets: the host mirrors use float[2].

struct RefineParams {
    uint  width;      // frame size
    uint  height;
    uint  gw;         // grid size
    uint  gh;
    float2 flowCell;  // frame pixels per VTOpticalFlow cell
    float cell;
    uint  iters;      // 0 = resample only
    float2 priorScale; // refine_up: prior flow value -> pixels of this level
    float2 priorCell;  // refine_up: pixels of this level per prior grid cell
};

static inline float lum(texture2d<half, access::sample> t, float2 p, float2 inv) {
    return dot(float3(t.sample(kLinear, p * inv).rgb), float3(0.25f, 0.5f, 0.25f));
}

static inline float window_sad(texture2d<half, access::sample> base, texture2d<half, access::sample> other,
                               float2 p, float2 f, float2 inv) {
    float s = 0.0f;
    for (int dy = -4; dy < 4; dy++)
        for (int dx = -4; dx < 4; dx++) {
            const float2 x = p + float2(dx, dy) + 0.5f;
            s += fabs(lum(other, x + f, inv) - lum(base, x, inv));
        }
    return s;
}

// Lucas-Kanade steps from the starting flow f at grid point p.
static inline float2 lk_refine(texture2d<half, access::sample> base, texture2d<half, access::sample> other,
                               float2 p, float2 f, float2 inv, uint iters) {
    if (iters == 0) return f;
    float sad = window_sad(base, other, p, f, inv);
    for (uint it = 0; it < iters; it++) {
        float gxx = 0, gxy = 0, gyy = 0, bx = 0, by = 0;
        for (int dy = -4; dy < 4; dy++) {
            for (int dx = -4; dx < 4; dx++) {
                const float2 x = p + float2(dx, dy) + 0.5f;
                const float2 q = x + f;
                const float ix = 0.5f * (lum(other, q + float2(1, 0), inv) - lum(other, q - float2(1, 0), inv));
                const float iy = 0.5f * (lum(other, q + float2(0, 1), inv) - lum(other, q - float2(0, 1), inv));
                const float e = lum(other, q, inv) - lum(base, x, inv);
                gxx += ix * ix; gxy += ix * iy; gyy += iy * iy;
                bx += ix * e; by += iy * e;
            }
        }
        const float det = gxx * gyy - gxy * gxy;
        if (det < 1e-8f) break;
        float2 d = -float2(gyy * bx - gxy * by, gxx * by - gxy * bx) / det;
        const float len = length(d);
        if (len > 1.0f) d /= len;
        const float s2 = window_sad(base, other, p, f + d, inv);
        if (s2 >= sad) break;
        sad = s2;
        f += d;
        if (len < 0.01f) break;
    }
    return f;
}

// Starting flow from VTOpticalFlow. Also used on the scaled-down pair for
// large frames (then width/height are the scaled size).
kernel void refine(texture2d<half, access::sample> base [[texture(0)]],   // frame the flow starts in
                   texture2d<half, access::sample> other [[texture(1)]],  // frame it points into
                   texture2d<half, access::sample> flow [[texture(2)]],
                   texture2d<float, access::write> out [[texture(3)]],
                   constant RefineParams &rp [[buffer(0)]],
                   uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= rp.gw || gid.y >= rp.gh) return;
    const float2 size = float2(rp.width, rp.height);
    const float2 inv = 1.0f / size;
    const float2 p = min((float2(gid) + 0.5f) * rp.cell, size - 0.5f);
    const float2 f = lk_refine(base, other, p, vt_flow(flow, p, size, rp.flowCell), inv, rp.iters);
    out.write(float4(f, 0.0f, 0.0f), gid);
}

// Starting flow from a refined grid of the scaled-down pair (second level).
kernel void refine_up(texture2d<half, access::sample> base [[texture(0)]],
                      texture2d<half, access::sample> other [[texture(1)]],
                      texture2d<float, access::sample> prior [[texture(2)]],
                      texture2d<float, access::write> out [[texture(3)]],
                      constant RefineParams &rp [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= rp.gw || gid.y >= rp.gh) return;
    const float2 size = float2(rp.width, rp.height);
    const float2 inv = 1.0f / size;
    const float2 p = min((float2(gid) + 0.5f) * rp.cell, size - 0.5f);
    const float2 g = float2(prior.get_width(), prior.get_height());
    const float2 f0 = prior.sample(kLinear, p / (rp.priorCell * g)).xy * rp.priorScale;
    const float2 f = lk_refine(base, other, p, f0, inv, rp.iters);
    out.write(float4(f, 0.0f, 0.0f), gid);
}

struct SplatParams {
    uint  width;      // frame size in pixels
    uint  height;
    uint  gw;         // splat grid size in cells
    uint  gh;
    float cell;       // frame pixels per cell
    float tau;        // fraction of the flow to travel
    float occK;       // 1 / sigma^2 of the consistency error
};


// Refined flows live on the splat grid, already in frame pixels.
static inline float2 flow_px(texture2d<float, access::sample> f, float2 p, constant SplatParams &sp) {
    return f.sample(kLinear, p / (float2(sp.gw, sp.gh) * sp.cell)).xy;
}

kernel void splat(texture2d<float, access::sample> fs [[texture(0)]],  // refined flow of the source frame
                  texture2d<float, access::sample> fo [[texture(1)]],  // refined flow of the other frame
                  device atomic_float *acc [[buffer(0)]],
                  constant SplatParams &sp [[buffer(1)]],
                  uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= sp.gw || gid.y >= sp.gh) return;
    const float2 p = (float2(gid) + 0.5f) * sp.cell;
    const float2 f = flow_px(fs, p, sp);
    const float2 g = flow_px(fo, p + f, sp);
    const float2 d = f + g;
    const float z = exp(-min(dot(d, d) * sp.occK, 30.0f)) + 1e-6f;
    const float2 q = (p + sp.tau * f) / sp.cell - 0.5f;
    const float2 q0 = floor(q);
    const float2 fr = q - q0;
    for (int dy = 0; dy < 2; dy++) {
        for (int dx = 0; dx < 2; dx++) {
            const int x = int(q0.x) + dx, y = int(q0.y) + dy;
            if (x < 0 || y < 0 || x >= int(sp.gw) || y >= int(sp.gh)) continue;
            const float b = (dx ? fr.x : 1.0f - fr.x) * (dy ? fr.y : 1.0f - fr.y);
            if (b <= 0.0f) continue;
            device atomic_float *a = acc + 4 * (uint(y) * sp.gw + uint(x));
            atomic_fetch_add_explicit(a + 0, b * z * f.x, memory_order_relaxed);
            atomic_fetch_add_explicit(a + 1, b * z * f.y, memory_order_relaxed);
            atomic_fetch_add_explicit(a + 2, b * z, memory_order_relaxed);
            atomic_fetch_add_explicit(a + 3, b, memory_order_relaxed);
        }
    }
}

// Accumulator -> texture (projected flow xy, coverage). Holes get the flow of
// their neighbourhood so warping stays smooth, but keep their low coverage.
kernel void splat_resolve(device const float4 *acc [[buffer(0)]],
                          constant SplatParams &sp [[buffer(1)]],
                          texture2d<float, access::write> out [[texture(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= sp.gw || gid.y >= sp.gh) return;
    const float4 a = acc[gid.y * sp.gw + gid.x];
    float2 f = float2(0.0f);
    if (a.w > 0.05f) {
        f = a.xy / a.z;
    } else {
        float3 s = float3(0.0f);
        for (int r = 1; r <= 4 && s.z <= 0.0f; r *= 2) {
            for (int dy = -r; dy <= r; dy += r) {
                for (int dx = -r; dx <= r; dx += r) {
                    const int x = clamp(int(gid.x) + dx, 0, int(sp.gw) - 1);
                    const int y = clamp(int(gid.y) + dy, 0, int(sp.gh) - 1);
                    const float4 n = acc[uint(y) * sp.gw + uint(x)];
                    if (n.w > 0.05f) s += float3(n.xy / n.z, 1.0f);
                }
            }
        }
        if (s.z > 0.0f) f = s.xy / s.z;
    }
    out.write(float4(f, a.w, 0.0f), gid);
}

// Mean brightness of the pair, sampled every 8 pixels: sums[0] frame 0,
// sums[1] frame 1. Their ratio is the brightness change between the frames
// (a fade); synth_splat matches across it.
kernel void luma_sum(texture2d<half, access::read> i0 [[texture(0)]],
                     texture2d<half, access::read> i1 [[texture(1)]],
                     device atomic_float *sums [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]],
                     uint lane [[thread_index_in_simdgroup]]) {
    const uint2 p = gid * 8 + 4;
    float a = 0.0f, b = 0.0f;
    if (p.x < i0.get_width() && p.y < i0.get_height()) {
        a = dot(float3(i0.read(p).rgb), float3(0.25f, 0.5f, 0.25f));
        b = dot(float3(i1.read(p).rgb), float3(0.25f, 0.5f, 0.25f));
    }
    a = simd_sum(a);
    b = simd_sum(b);
    if (lane == 0) {
        atomic_fetch_add_explicit(sums + 0, a, memory_order_relaxed);
        atomic_fetch_add_explicit(sums + 1, b, memory_order_relaxed);
    }
}

struct SplatSynthParams {
    uint  width;
    uint  height;
    uint  gw;         // projected-flow grid size
    uint  gh;
    float cell;       // frame pixels per grid cell
    float t;
    float edgeK;
    float covLo;      // coverage below this: frame not visible here
    float covHi;      // coverage above this: frame fully visible
    float matchK;     // 1 / sigma^2 of the two-sided match cost (luma, 0..1)
    uint  debug;      // 0 = picture, 1 = motion colours, 2 = synthesis decision
    float zero;       // >= 0: also try the zero vector at every pixel, if better by this much; < 0: off
    float fade;       // >= 0: a pair whose brightness ratio is off 1 by this much is a fade; < 0: never
};

// Motion as colour: hue = direction, saturation = length (full at 32 px).
static inline float3 flow_colour(float2 f) {
    const float h = (atan2(f.y, f.x) / (2.0f * M_PI_F)) + 0.5f;
    const float sat = min(length(f) / 32.0f, 1.0f);
    const float3 rgb = clamp(abs(fract(h + float3(0.0f, 2.0f / 3.0f, 1.0f / 3.0f)) * 6.0f - 3.0f) - 1.0f, 0.0f, 1.0f);
    return mix(float3(1.0f), rgb, sat);
}


constant float3 kLumaW = float3(0.25f, 0.5f, 0.25f);

static inline float luma_at(texture2d<half, access::sample> t, float2 p, float2 size, float3 w) {
    return dot(float3(t.sample(kLinear, p / size).rgb), w);
}

// Mean absolute luma difference between frame 0 around p0 and frame 1 around
// p1 (5-point cross). Low when both samples show the same content. Frame 0's
// luma weights w0 carry a brightness factor (kLumaW: none).
static inline float match_cost(texture2d<half, access::sample> i0, texture2d<half, access::sample> i1,
                               float2 p0, float2 p1, float2 size, float3 w0) {
    const float2 o[5] = {float2(0, 0), float2(-1.5f, 0), float2(1.5f, 0), float2(0, -1.5f), float2(0, 1.5f)};
    float c = 0.0f;
    for (int k = 0; k < 5; k++) c += fabs(luma_at(i0, p0 + o[k], size, w0) - luma_at(i1, p1 + o[k], size, kLumaW));
    return c * 0.2f;
}

// One output frame at phase t from the two projected flows.
//
// 1. Candidates: the projected flows of the 2x2 grid cells around the pixel,
//    from both frames (8 trajectories). The one whose two ends look most
//    alike is taken; this puts motion boundaries on the right pixel even
//    though the flow itself is coarse.
// 2. If even the best trajectory does not match (the pixel is visible in
//    only one frame), each frame is warped with its own interpolated
//    projected flow and weighted by its coverage: the frame where nothing
//    landed does not see this spot.
kernel void synth_splat(texture2d<half, access::sample> i0 [[texture(0)]],
                        texture2d<half, access::sample> i1 [[texture(1)]],
                        texture2d<float, access::sample> pa [[texture(2)]],  // from frame 0 (F01)
                        texture2d<float, access::sample> pb [[texture(3)]],  // from frame 1 (F10)
                        texture2d<half, access::write> out [[texture(4)]],
                        constant SplatSynthParams &sp [[buffer(0)]],
                        device const float *sums [[buffer(1)]],  // luma_sum
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= sp.width || gid.y >= sp.height) return;
    const float t = sp.t;
    const float2 size = float2(sp.width, sp.height);
    const float2 p = float2(gid) + 0.5f;
    // A fade: the mean brightness changes by more than the moving content
    // changes it (up to 0.9 % per pair in the test clips). Every pixel then
    // changes by about this factor, so frame 0 is matched with it applied,
    // and the zero vector is left out (below).
    const float gain = (sums[1] + 1e-3f) / (sums[0] + 1e-3f);
    const bool fade = sp.fade >= 0.0f && fabs(gain - 1.0f) >= sp.fade;
    const float3 w0 = fade ? gain * kLumaW : kLumaW;

    // Step 1: best two-sided trajectory among the neighbouring cells.
    const float2 q = p / sp.cell - 0.5f;
    const int2 q0 = int2(floor(q));
    float best = 1e9f;
    float2 b0 = p, b1 = p;
    for (int side = 0; side < 2; side++) {
        for (int k = 0; k < 4; k++) {
            const uint2 c = uint2(clamp(q0 + int2(k & 1, k >> 1), int2(0), int2(sp.gw - 1, sp.gh - 1)));
            const float4 v = side ? pb.read(c) : pa.read(c);
            // Frame 0's view: the content moves by f from frame 0 to 1.
            // Frame 1's view: it moves by -g.
            const float2 f = side ? -v.xy : v.xy;
            const float2 p0 = p - t * f;
            const float2 p1 = p + (1.0f - t) * f;
            if (outside(p0, size) > 0.0f || outside(p1, size) > 0.0f) continue;
            const float cost = match_cost(i0, i1, p0, p1, size, w0) + (v.z < sp.covLo ? 0.01f : 0.0f);
            if (cost < best) { best = cost; b0 = p0; b1 = p1; }
        }
    }
    // A static overlay (logo, subtitle) sits among moving content, and its
    // pixels get the content's vectors. The zero vector, tried last so that
    // ties keep the flow, keeps them in place.
    // Not in a fade: there the brightness change looks like motion along
    // smooth gradients, the zero vector matched it over as much as half of
    // the picture, and those pixels blended two different places.
    if (sp.zero >= 0.0f && !fade) {
        const float cost = match_cost(i0, i1, p, p, size, kLumaW) + sp.zero;
        if (cost < best) { best = cost - sp.zero; b0 = p; b1 = p; }
    }
    const float alpha = best < 1e8f ? exp(-best * best * sp.matchK) : 0.0f;

    float3 c = float3(0.0f);
    float2 motion = b1 - b0;  // for debug views
    float side1 = 0.5f;       // fallback: share taken from frame 1
    if (alpha > 0.0f) {
        c = alpha * ((1.0f - t) * sample_cubic(i0, b0, size).rgb + t * sample_cubic(i1, b1, size).rgb);
    }
    if (alpha < 1.0f) {
        // Step 2: one-sided fallback.
        const float4 A = pa.sample(kLinear, p / size);
        const float4 B = pb.sample(kLinear, p / size);
        const float2 p0 = p - t * A.xy;
        const float2 p1 = p - (1.0f - t) * B.xy;
        const float4 c0 = sample_cubic(i0, p0, size);
        const float4 c1 = sample_cubic(i1, p1, size);
        float w0 = (1.0f - t) * smoothstep(sp.covLo, sp.covHi, A.z) * exp(-outside(p0, size) * sp.edgeK);
        float w1 = t * smoothstep(sp.covLo, sp.covHi, B.z) * exp(-outside(p1, size) * sp.edgeK);
        const float floor_w = 1e-3f;
        w0 += floor_w * (1.0f - t);
        w1 += floor_w * t;
        c += (1.0f - alpha) * (w0 * c0.rgb + w1 * c1.rgb) / (w0 + w1);
        side1 = w1 / (w0 + w1);
        if (alpha < 0.5f) motion = side1 < 0.5f ? A.xy : -B.xy;
    }
    if (sp.debug == 1) {
        c = flow_colour(motion);
    } else if (sp.debug == 2) {
        // green: both frames agree; red: frame 0 only; blue: frame 1 only.
        const float3 d = alpha * float3(0.0f, 1.0f, 0.0f) +
                         (1.0f - alpha) * ((1.0f - side1) * float3(1.0f, 0.0f, 0.0f) + side1 * float3(0.0f, 0.3f, 1.0f));
        c = 0.35f * dot(c, float3(0.25f, 0.5f, 0.25f)) + 0.65f * d;
    }
    out.write(half4(half3(c), 1.0h), gid);
}

// ---------------------------------------------------------------------------
// Motion source B: hierarchical block matching (motion="bm").
//
// Luma pyramid of both frames (bm_luma, bm_down). From the coarsest level
// down, each 8x8 block picks the best of a few candidate vectors (zero, the
// coarser level's vector at the block and its four neighbours; on the two
// finest levels optionally the previous pair's vectors too) and then
// searches all integer vectors within a small radius of it (bm_search). A
// second pass at the same level takes the neighbours' results as candidates,
// which spreads good vectors across flat areas (3DRS-style). The cost is
// the SAD of a 12x12 window around the block plus lambda per pixel of
// distance from the block's own predictor. The level-0 vectors are integers;
// refine_up turns them into sub-pixel flow on the 4-pixel grid.

kernel void bm_luma(texture2d<half, access::read> src [[texture(0)]],
                    texture2d<half, access::write> dst [[texture(1)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    const float3 c = float3(src.read(gid).rgb);
    dst.write(half4(half(dot(c, float3(0.25f, 0.5f, 0.25f)))), gid);
}

kernel void bm_down(texture2d<half, access::read> src [[texture(0)]],
                    texture2d<half, access::write> dst [[texture(1)]],
                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    const uint2 hi = uint2(src.get_width() - 1, src.get_height() - 1);
    const uint2 p = gid * 2;
    const float s = float(src.read(min(p, hi)).r) + float(src.read(min(p + uint2(1, 0), hi)).r) +
                    float(src.read(min(p + uint2(0, 1), hi)).r) + float(src.read(min(p + uint2(1, 1), hi)).r);
    dst.write(half4(half(0.25f * s)), gid);
}

struct BMParams {
    uint  width;      // level size
    uint  height;
    uint  bw;         // block grid
    uint  bh;
    uint  block;      // block size and spacing in level pixels
    int   radius;     // full search radius around the best candidate
    float priorScale; // prior vector -> this level (2 from the coarser level, 1 same level)
    float lambda;     // cost per pixel of distance from the predictor
    uint  usePrior;   // 0: no prior (coarsest level, first pass)
    float outCost;    // cost of a window pixel whose match falls outside the frame (FlowOptions::bmOut)
    uint  temporal;   // 1: the previous pair's vectors are candidates (texture 4)
    int   tmargin;    // ... except in the outermost tmargin blocks on each side
};

// One SIMD group (32 lanes) per block, four blocks per threadgroup. The
// block's 12x12 window of the base frame and the search area of the other
// frame sit in threadgroup memory; lanes split the candidate vectors.
constant int kBMWin = 12;           // 8x8 block plus 2 pixels on each side
constant int kBMMaxR = 8;
constant int kBMMaxS = kBMWin + 2 * kBMMaxR;
// Cost of a window pixel whose match falls outside the frame. Content that
// enters or leaves at the frame edge has no match; a fixed cost (about 15
// times a true match, below a wrong one in texture) lets the predicted
// vector win there instead of a false match against the clamped edge.
// It also stands for "no match": where content leaves or enters, the best
// in-frame candidate is a false match, and a higher cost lets it win. The
// default 0.06 is a trade-off (docs/plan.md): real footage wants more
// (0.045 -> 0.06: stairs +1.9 dB, real fast pans +0.7..0.9 dB), the
// synthetic 60 px/frame pan wants less (-1.4 dB). Tried and dropped: a cost
// relative to the candidate's in-frame SAD, and a cost that grows per level.

static inline float bm_pix(float a, float b, float outCost) {
    return a < 0.0f ? 0.0f : (b < 0.0f ? outCost : fabs(a - b));
}

static inline float bm_read(texture2d<half, access::read> t, int2 q, int2 hi) {
    return any(q < 0) || any(q > hi) ? -1.0f : float(t.read(uint2(q)).r);
}

static inline float bm_lambda(float2 v, float2 pred, float lambda) {
    return lambda * (fabs(v.x - pred.x) + fabs(v.y - pred.y));
}

kernel void bm_search(texture2d<half, access::read> base [[texture(0)]],    // frame the vectors start in
                      texture2d<half, access::read> other [[texture(1)]],   // frame they point into
                      texture2d<float, access::read> prior [[texture(2)]],  // coarser or same level vectors
                      texture2d<float, access::write> out [[texture(3)]],
                      texture2d<float, access::read> prev [[texture(4)]],   // previous pair's vectors, this level
                      constant BMParams &bp [[buffer(0)]],
                      uint tg [[threadgroup_position_in_grid]],
                      uint sg [[simdgroup_index_in_threadgroup]],
                      uint lane [[thread_index_in_simdgroup]]) {
    threadgroup float baseW[4][kBMWin * kBMWin];
    threadgroup float otherW[4][kBMMaxS * kBMMaxS];
    const uint idx = tg * 4 + sg;
    if (idx >= bp.bw * bp.bh) return;  // whole SIMD group
    const uint2 gid = uint2(idx % bp.bw, idx / bp.bw);
    const int2 hi = int2(bp.width, bp.height) - 1;
    // A block that would hang past the right or bottom edge (the level size is
    // rarely a multiple of the block size: 1080 rows give 67.5 blocks at 540)
    // is moved back inside. Half off-frame, its few valid rows made every
    // vector that points across the edge pay outCost on most of the window, so
    // a false in-frame match won and spread down the pyramid.
    const int2 bstart = min(int2(gid * bp.block), max(int2(bp.width, bp.height) - int(bp.block), int2(0)));
    const int2 org = bstart - (kBMWin - int(bp.block)) / 2;
    for (uint i = lane; i < uint(kBMWin * kBMWin); i += 32)
        baseW[sg][i] = bm_read(base, org + int2(i % kBMWin, i / kBMWin), hi);
    simdgroup_barrier(mem_flags::mem_threadgroup);

    // Candidates: lane 0 zero, lanes 1..5 the prior at the block and its neighbours.
    float2 pred = 0.0f;
    float2 cand = 0.0f;
    uint nc = 1;
    if (bp.usePrior) {
        nc = 6;
        const int2 pg = int2(prior.get_width(), prior.get_height()) - 1;
        const int2 pc = clamp(int2(floor((float2(gid) + 0.5f) / bp.priorScale)), int2(0), pg);
        pred = round(prior.read(uint2(pc)).xy * bp.priorScale);
        const int2 off[6] = {int2(0, 0), int2(0, 0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1)};
        if (lane >= 1 && lane < 6)
            cand = round(prior.read(uint2(clamp(pc + off[lane], int2(0), pg))).xy * bp.priorScale);
    }
    // Temporal candidates (3DRS): the previous pair's final vectors at this
    // block and its four neighbours, on the next five lanes. The predictor
    // stays the spatial one. Not near the frame edge: there content enters or
    // leaves without a true match, and the previous pair's vector brings back
    // a false in-frame match that bm_out would otherwise keep out (stairs).
    if (bp.temporal && all(int2(gid) >= bp.tmargin) && all(int2(gid) < int2(bp.bw, bp.bh) - bp.tmargin)) {
        const int2 tmax = int2(prev.get_width(), prev.get_height()) - 1;
        const int2 off[5] = {int2(0, 0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1)};
        if (lane >= nc && lane < nc + 5)
            cand = round(prev.read(uint2(clamp(int2(gid) + off[lane - nc], int2(0), tmax))).xy);
        nc += 5;
    }
    float cost = INFINITY;
    if (lane < nc) {
        const int2 v = int2(cand);
        float sad = 0.0f;
        for (int i = 0; i < kBMWin * kBMWin; i++) {
            sad += bm_pix(baseW[sg][i], bm_read(other, org + int2(i % kBMWin, i / kBMWin) + v, hi), bp.outCost);
        }
        cost = sad + bm_lambda(cand, pred, bp.lambda);
    }
    float m = simd_min(cost);
    uint who = simd_min(cost == m ? lane : 64u);
    const float2 centre = simd_shuffle(cand, ushort(who));

    // Full search within the radius around the best candidate.
    const int R = min(bp.radius, kBMMaxR);
    const int S = kBMWin + 2 * R;
    const int2 ro = org + int2(centre) - R;
    for (int i = int(lane); i < S * S; i += 32)
        otherW[sg][i] = bm_read(other, ro + int2(i % S, i / S), hi);
    simdgroup_barrier(mem_flags::mem_threadgroup);
    float bestCost = m;
    float2 best = centre;
    const int D = 2 * R + 1;
    for (int k = int(lane); k < D * D; k += 32) {
        const int dx = k % D, dy = k / D;  // offsets into the search area, R = no move
        if (dx == R && dy == R) continue;
        float sad = 0.0f;
        for (int y = 0; y < kBMWin; y++)
            for (int x = 0; x < kBMWin; x++)
                sad += bm_pix(baseW[sg][y * kBMWin + x], otherW[sg][(y + dy) * S + x + dx], bp.outCost);
        const float2 v = centre + float2(dx - R, dy - R);
        const float c = sad + bm_lambda(v, pred, bp.lambda);
        if (c < bestCost) { bestCost = c; best = v; }
    }
    m = simd_min(bestCost);
    who = simd_min(bestCost == m ? lane : 64u);
    best = simd_shuffle(best, ushort(who));
    if (lane == 0) out.write(float4(best, 0.0f, 0.0f), gid);
}
