// Stage timing benchmark for the interpolation engines, without mpv.
//
//   build/mfi_bench <width> <height> [phases=2] [pairs=40] [engine=flow|bm|vt] [quality=0] [refine=3]
//
// Runs the plugin's per-pair work on synthetic 8-bit 4:2:0 frames:
// one YUV -> RGBA16F conversion (the new source frame), one engine call
// producing `phases` frames, and one RGBA16F -> YUV conversion per output.
// phases=2 matches 23.976 -> 60 (4 interpolated frames per 2 source frames),
// phases=1 matches 59.94 -> 120. The first 5 pairs are warm-up.
#import <Foundation/Foundation.h>

#include "engine.h"
#include "metal_color.h"

#include <mach/mach_time.h>

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

namespace {

double now_ms() {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return double(mach_absolute_time()) * tb.numer / tb.denom / 1e6;
}

struct Frame {
    std::vector<uint8_t> y, u, v;
};

// Textured content shifted by `shift` pixels per frame index.
Frame make_frame(int w, int h, int k) {
    Frame f;
    f.y.resize(size_t(w) * h);
    const int cw = (w + 1) / 2, ch = (h + 1) / 2;
    f.u.resize(size_t(cw) * ch);
    f.v.resize(size_t(cw) * ch);
    const float dx = 10.0f * k, dy = 4.0f * k;
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            const float X = x - dx, Y = y - dy;
            const float t = 0.5f + 0.2f * sinf(X * 0.071f + 1.3f * sinf(Y * 0.023f)) +
                            0.15f * sinf(Y * 0.093f + 0.7f * sinf(X * 0.031f)) + 0.1f * sinf((X + Y) * 0.21f);
            f.y[size_t(y) * w + x] = uint8_t(std::lround(16 + 219 * fminf(fmaxf(t, 0.0f), 1.0f)));
        }
    for (int y = 0; y < ch; y++)
        for (int x = 0; x < cw; x++) {
            f.u[size_t(y) * cw + x] = uint8_t(128 + 40 * sinf((x - dx / 2) * 0.05f));
            f.v[size_t(y) * cw + x] = uint8_t(128 + 40 * cosf((y - dy / 2) * 0.04f));
        }
    return f;
}

}  // namespace

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "usage: %s <width> <height> [phases=2] [pairs=40] [engine=flow|bm|vt] [quality=0] [refine=3]\n", argv[0]);
            return 2;
        }
        const int w = atoi(argv[1]), h = atoi(argv[2]);
        const int nph = argc > 3 ? atoi(argv[3]) : 2;
        const int pairs = argc > 4 ? atoi(argv[4]) : 40;
        const std::string engine = argc > 5 ? argv[5] : "flow";
        const int quality = argc > 6 ? atoi(argv[6]) : 0;
        const int refine = argc > 7 ? atoi(argv[7]) : 3;
        const int warm = 5;

        std::string err;
        std::unique_ptr<Engine> eng;
        const double tInit = now_ms();
        if (engine == "vt") {
            eng = make_vt_engine(w, h, quality, err);
        } else {
            FlowOptions fo;
            fo.motion = engine == "bm" ? 1 : 0;
            fo.quality = quality;
            fo.refine = refine;
            if (const char *z = getenv("MFI_ZERO")) fo.zero = float(atof(z));  // A/B the zero-vector candidate
            eng = make_flow_engine(w, h, fo, err);
        }
        if (!eng) { fprintf(stderr, "engine: %s\n", err.c_str()); return 1; }
        const double initMs = now_ms() - tInit;
        // mpv recreates the filter on every seek: time a second engine too.
        double reinitMs = 0;
        if (engine != "vt") {
            FlowOptions fo;
            fo.motion = engine == "bm" ? 1 : 0;
            fo.quality = quality;
            eng.reset();
            const double t = now_ms();
            eng = make_flow_engine(w, h, fo, err);
            reinitMs = now_ms() - t;
            if (!eng) { fprintf(stderr, "engine: %s\n", err.c_str()); return 1; }
        }
        MetalColor color;
        if (!color.ok()) { fprintf(stderr, "color: %s\n", color.error().c_str()); return 1; }

        PlaneDesc pd;
        pd.width = w;
        pd.height = h;
        pd.ssw = pd.ssh = 1;
        pd.bits = 8;
        const int cw = (w + 1) / 2;
        const ptrdiff_t stride[3] = {w, cw, cw};
        std::vector<Frame> frames;
        for (int k = 0; k < 4; k++) frames.push_back(make_frame(w, h, k));
        Frame outf = make_frame(w, h, 0);

        std::vector<float> phases;
        for (int k = 0; k < nph; k++) phases.push_back(float(k + 1) / float(nph + 1));
        std::vector<CVPixelBufferRef> outs;
        for (int k = 0; k < nph; k++) outs.push_back(eng->newDestinationBuffer());

        CVPixelBufferRef prev = eng->newSourceBuffer();
        {
            const Frame &f = frames[0];
            const uint8_t *src[3] = {f.y.data(), f.u.data(), f.v.data()};
            color.toRGBA(pd, src, stride, prev);
        }
        StageTimes sum;
        double sumTo = 0, sumFrom = 0, sumPair = 0;
        for (int i = 0; i < pairs + warm; i++) {
            const double t0 = now_ms();
            CVPixelBufferRef cur = eng->newSourceBuffer();
            const Frame &f = frames[(i + 1) % 4];
            const uint8_t *src[3] = {f.y.data(), f.u.data(), f.v.data()};
            if (!color.toRGBA(pd, src, stride, cur)) { fprintf(stderr, "toRGBA: %s\n", color.error().c_str()); return 1; }
            const double t1 = now_ms();
            if (!eng->interpolate(prev, cur, phases, outs, true, err)) { fprintf(stderr, "interpolate: %s\n", err.c_str()); return 1; }
            const double t2 = now_ms();
            for (int k = 0; k < nph; k++) {
                uint8_t *dst[3] = {outf.y.data(), outf.u.data(), outf.v.data()};
                if (!color.fromRGBA(pd, outs[k], dst, stride)) { fprintf(stderr, "fromRGBA: %s\n", color.error().c_str()); return 1; }
            }
            const double t3 = now_ms();
            CVPixelBufferRelease(prev);
            prev = cur;
            if (i < warm) continue;
            sumTo += t1 - t0;
            sumFrom += t3 - t2;
            sumPair += t3 - t0;
            if (const StageTimes *st = eng->times()) {
                sum.downscale += st->downscale;
                sum.flow += st->flow;
                sum.refineGpu += st->refineGpu;
                sum.synthGpu += st->synthGpu;
                sum.total += st->total;
            } else {
                sum.total += t2 - t1;
            }
        }
        const double n = pairs;
        printf("%dx%d engine=%s quality=%d refine=%d phases/pair=%d pairs=%d (ms per pair)\n", w, h, engine.c_str(),
               quality, refine, nph, pairs);
        printf("  engine init    %7.2f  (again after release: %.2f)\n", initMs, reinitMs);
        printf("  yuv->rgba      %7.2f\n", sumTo / n);
        printf("  engine total   %7.2f  (downscale %.2f, flow %.2f, refine gpu %.2f, synth gpu %.2f)\n", sum.total / n,
               sum.downscale / n, sum.flow / n, sum.refineGpu / n, sum.synthGpu / n);
        printf("  rgba->yuv      %7.2f  (%d frames)\n", sumFrom / n, nph);
        printf("  pair total     %7.2f  -> %.2fx realtime at 23.976 fps input, %.2fx at 59.94\n", sumPair / n,
               (1000.0 / 23.976) / (sumPair / n), (1000.0 / 59.94) / (sumPair / n));
        CVPixelBufferRelease(prev);
        for (auto o : outs) CVPixelBufferRelease(o);
        return 0;
    }
}
