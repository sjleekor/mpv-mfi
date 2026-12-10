// VapourSynth plugin "mfi": frame-rate conversion for mpv on Apple silicon.
//
//   core.mfi.Interpolate(clip, num=60, den=1, engine="flow", quality=0, scene=0.03, occ=1.5, mode=0, motion="vt")
//
// engine: "flow" = our Metal synthesis (default); occ, mode and motion apply here only
//         "vt"   = VideoToolbox VTFrameRateConversion (motion and synthesis by Apple)
// motion: "vt" = VTOpticalFlow (Apple's ML flow, default), "bm" = our block matching
// mode:   0 = flow projection (forward splatting, default), 1 = linear flow approximation (motion="vt" only)
// Tuning ("flow" only; defaults in engine.h FlowOptions):
//   cell (splat grid, px), refine (Lucas-Kanade steps), refine_full (steps at full size above 1080p),
//   match (two-sided luma match tolerance), lambda (block matching smoothness),
//   bm_out (block matching: cost of a pixel matched outside the frame),
//   bm_temporal (block matching: previous pair's vectors as candidates, 0/1),
//   zero (synthesis: zero-vector candidate margin, < 0 off),
//   fade (synthesis: brightness change between the pair that makes it a fade, < 0 never)
// debug:  0 = picture, 1 = motion as colours, 2 = synthesis decision (green both frames,
//         red frame 0 only, blue frame 1 only)
// scene:  scene-cut threshold, see cut_score(); 0 disables. A cut pair repeats the nearer source frame.
//
// Output frame n sits at source position n * (in_fps / out_fps). When that
// position falls on a source frame the source is passed through untouched;
// otherwise all output frames between source frames i and i+1 are produced
// with a single engine call and cached until requested.

#import <Foundation/Foundation.h>

#include <VapourSynth4.h>

#include <chrono>
#include <dlfcn.h>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include "engine.h"
#include "metal_color.h"

namespace {

struct FilterData {
    VSNode *node = nullptr;
    VSVideoInfo vi{};
    int inFrames = 0;
    int64_t inNum = 0, inDen = 1, outNum = 60, outDen = 1;
    double sceneThr = 0.03;
    std::map<int, double> pairDiff;            // pair index -> scene_diff, a few recent ones
    std::unique_ptr<Engine> engine;
    std::unique_ptr<MetalColor> color;

    std::map<int, CVPixelBufferRef> srcCache;  // source index -> RGBA16F
    int cachedPair = -1;
    std::map<int, const VSFrame *> outCache;   // output index -> frame
    int lastPair = -1;

    // Source position of output frame n: i + rem / den.
    void position(int n, int64_t &i, int64_t &rem, int64_t &den) const {
        const int64_t num = int64_t(n) * inNum * outDen;
        den = outNum * inDen;
        i = num / den;
        rem = num % den;
    }

    void clearOut(const VSAPI *vsapi) {
        for (auto &kv : outCache) vsapi->freeFrame(kv.second);
        outCache.clear();
        cachedPair = -1;
    }

    void clearSrc() {
        for (auto &kv : srcCache) CVPixelBufferRelease(kv.second);
        srcCache.clear();
    }
};

PlaneDesc plane_desc(const VSVideoInfo &vi, const VSFrame *f, const VSAPI *vsapi) {
    PlaneDesc d;
    d.width = vi.width;
    d.height = vi.height;
    d.ssw = vi.format.subSamplingW;
    d.ssh = vi.format.subSamplingH;
    d.bits = vi.format.bitsPerSample;
    const VSMap *props = vsapi->getFramePropertiesRO(f);
    int err = 0;
    int64_t range = vsapi->mapGetInt(props, "_ColorRange", 0, &err);
    d.fullRange = !err && range == 0;
    int64_t matrix = vsapi->mapGetInt(props, "_Matrix", 0, &err);
    matrix_coeffs(err ? 2 : int(matrix), vi.height, d.kr, d.kb);
    return d;
}

// Mean absolute luma difference on a sparse grid, normalised to [0, 1].
double scene_diff(const VSFrame *a, const VSFrame *b, const VSVideoInfo &vi, const VSAPI *vsapi) {
    const uint8_t *pa = vsapi->getReadPtr(a, 0);
    const uint8_t *pb = vsapi->getReadPtr(b, 0);
    const ptrdiff_t sa = vsapi->getStride(a, 0), sb = vsapi->getStride(b, 0);
    const int step = 4;
    const bool wide = vi.format.bytesPerSample == 2;
    double acc = 0.0;
    int64_t n = 0;
    for (int y = 0; y < vi.height; y += step) {
        const uint8_t *ra = pa + y * sa, *rb = pb + y * sb;
        for (int x = 0; x < vi.width; x += step) {
            int va = wide ? reinterpret_cast<const uint16_t *>(ra)[x] : ra[x];
            int vb = wide ? reinterpret_cast<const uint16_t *>(rb)[x] : rb[x];
            acc += std::abs(va - vb);
            n++;
        }
    }
    const double maxv = double((1 << vi.format.bitsPerSample) - 1);
    return n ? acc / n / maxv : 0.0;
}

// MFI_LOG=1 prints filter lifetime and engine start-up times to stderr.
bool log_on() {
    static const bool on = [] { const char *v = getenv("MFI_LOG"); return v && *v && *v != '0'; }();
    return on;
}
double wall_ms() {
    using namespace std::chrono;
    return duration<double, std::milli>(steady_clock::now().time_since_epoch()).count();
}

// Scene cut score: how far this pair's difference d stands above both
// neighbouring pairs, min(d - d_prev, d - d_next). A fast pan differs a lot
// on every pair, so it barely stands out; a cut spikes on exactly one pair.
// Comparing with the previous pair alone (ffmpeg scdet) also fires on the
// pair right after a cut, whose d_prev is the cut itself.
double cut_score(FilterData *d, int i, const VSFrame *fprev, const VSFrame *fa, const VSFrame *fb,
                 const VSFrame *fnext, const VSAPI *vsapi) {
    auto diff_of = [&](int pair, const VSFrame *x, const VSFrame *y) {
        auto it = d->pairDiff.find(pair);
        if (it != d->pairDiff.end()) return it->second;
        const double v = scene_diff(x, y, d->vi, vsapi);
        if (d->pairDiff.size() >= 8) d->pairDiff.erase(d->pairDiff.begin());
        d->pairDiff[pair] = v;
        return v;
    };
    const double cur = diff_of(i, fa, fb);
    double score = cur;  // a missing neighbour (first or last pair) does not count
    if (fprev) score = std::min(score, cur - diff_of(i - 1, fprev, fa));
    if (fnext) score = std::min(score, cur - diff_of(i + 1, fb, fnext));
    if (log_on()) fprintf(stderr, "mfi: pair %d diff %.4f score %.4f%s\n", i, cur, score, score > d->sceneThr ? " CUT" : "");
    return score;
}

void set_props(VSFrame *f, const FilterData *d, double phase, double sdiff, const VSAPI *vsapi) {
    VSMap *p = vsapi->getFramePropertiesRW(f);
    vsapi->mapSetInt(p, "_DurationNum", d->outDen, maReplace);
    vsapi->mapSetInt(p, "_DurationDen", d->outNum, maReplace);
    vsapi->mapSetFloat(p, "MFI_Phase", phase, maReplace);
    if (sdiff >= 0) vsapi->mapSetFloat(p, "MFI_SceneDiff", sdiff, maReplace);
}

const VSFrame *pass_through(const VSFrame *src, FilterData *d, double phase, double sdiff, VSCore *core,
                            const VSAPI *vsapi) {
    VSFrame *f = vsapi->copyFrame(src, core);
    set_props(f, d, phase, sdiff, vsapi);
    return f;
}

CVPixelBufferRef source_rgba(FilterData *d, int idx, const VSFrame *f, const PlaneDesc &pd,
                             const VSAPI *vsapi, std::string &err) {
    auto it = d->srcCache.find(idx);
    if (it != d->srcCache.end()) return it->second;
    CVPixelBufferRef pb = d->engine->newSourceBuffer();
    if (!pb) { err = "cannot allocate source pixel buffer"; return nullptr; }
    const uint8_t *src[3];
    ptrdiff_t stride[3];
    for (int p = 0; p < 3; p++) {
        src[p] = vsapi->getReadPtr(f, p);
        stride[p] = vsapi->getStride(f, p);
    }
    if (!d->color->toRGBA(pd, src, stride, pb)) {
        err = d->color->error();
        CVPixelBufferRelease(pb);
        return nullptr;
    }
    while (d->srcCache.size() >= 3) {
        CVPixelBufferRelease(d->srcCache.begin()->second);
        d->srcCache.erase(d->srcCache.begin());
    }
    d->srcCache[idx] = pb;
    return pb;
}

// Produces every output frame that falls strictly between sources i and i+1.
bool render_pair(FilterData *d, int i, const VSFrame *fprev, const VSFrame *fa, const VSFrame *fb,
                 const VSFrame *fnext, VSCore *core, const VSAPI *vsapi, std::string &err) {
    d->clearOut(vsapi);
    const int64_t A = d->inNum * d->outDen;   // output index -> source numerator step
    const int64_t D = d->outNum * d->inDen;
    const int64_t nlo = (int64_t(i) * D + A - 1) / A;
    const int64_t nhi = ((int64_t(i) + 1) * D + A - 1) / A - 1;
    std::vector<int> idx;
    std::vector<float> phases;
    for (int64_t n = nlo; n <= nhi && n < d->vi.numFrames; n++) {
        int64_t si, rem, den;
        d->position(int(n), si, rem, den);
        if (si != i || rem == 0) continue;
        idx.push_back(int(n));
        phases.push_back(float(double(rem) / double(den)));
    }
    if (idx.empty()) { d->cachedPair = i; return true; }

    const double sdiff = d->sceneThr > 0 ? cut_score(d, i, fprev, fa, fb, fnext, vsapi) : -1.0;
    if (d->sceneThr > 0 && sdiff > d->sceneThr) {
        // Scene cut: repeat the nearest source frame instead of morphing.
        for (size_t k = 0; k < idx.size(); k++)
            d->outCache[idx[k]] = pass_through(phases[k] < 0.5f ? fa : fb, d, phases[k], sdiff, core, vsapi);
        d->cachedPair = i;
        d->lastPair = -1;
        d->clearSrc();
        return true;
    }

    const PlaneDesc pd = plane_desc(d->vi, fa, vsapi);
    const bool sequential = d->lastPair >= 0 && i == d->lastPair + 1;
    if (!sequential) d->clearSrc();
    CVPixelBufferRef a = source_rgba(d, i, fa, pd, vsapi, err);
    if (!a) return false;
    CFRetain(a);  // keep alive even if evicted below
    CVPixelBufferRef b = source_rgba(d, i + 1, fb, pd, vsapi, err);
    if (!b) { CFRelease(a); return false; }

    std::vector<CVPixelBufferRef> outs;
    for (size_t k = 0; k < idx.size(); k++) {
        CVPixelBufferRef o = d->engine->newDestinationBuffer();
        if (!o) { err = "cannot allocate destination pixel buffer"; break; }
        outs.push_back(o);
    }
    bool ok = err.empty() && d->engine->interpolate(a, b, phases, outs, sequential, err);
    CFRelease(a);
    if (ok) {
        for (size_t k = 0; k < idx.size() && ok; k++) {
            VSFrame *f = vsapi->newVideoFrame(&d->vi.format, d->vi.width, d->vi.height, phases[k] < 0.5f ? fa : fb, core);
            uint8_t *dst[3];
            ptrdiff_t stride[3];
            for (int p = 0; p < 3; p++) {
                dst[p] = vsapi->getWritePtr(f, p);
                stride[p] = vsapi->getStride(f, p);
            }
            if (!d->color->fromRGBA(pd, outs[k], dst, stride)) {
                err = d->color->error();
                vsapi->freeFrame(f);
                ok = false;
                break;
            }
            set_props(f, d, phases[k], sdiff, vsapi);
            vsapi->mapSetInt(vsapi->getFramePropertiesRW(f), "MFI_Interpolated", 1, maReplace);
            d->outCache[idx[k]] = f;
        }
    }
    for (CVPixelBufferRef o : outs) CVPixelBufferRelease(o);
    if (!ok) { d->clearOut(vsapi); d->lastPair = -1; return false; }
    d->cachedPair = i;
    d->lastPair = i;
    return true;
}

const VSFrame *VS_CC get_frame(int n, int ar, void *instanceData, void **, VSFrameContext *ctx, VSCore *core,
                              const VSAPI *vsapi) {
    @autoreleasepool {
        auto *d = static_cast<FilterData *>(instanceData);
        int64_t i, rem, den;
        d->position(n, i, rem, den);
        const bool passthrough = rem == 0 || i + 1 >= d->inFrames;

        if (ar == arInitial) {
            if (!passthrough) {
                auto it = d->outCache.find(n);
                if (it != d->outCache.end()) {
                    const VSFrame *f = it->second;
                    d->outCache.erase(it);
                    return f;
                }
                if (d->sceneThr > 0 && i > 0) vsapi->requestFrameFilter(int(i) - 1, d->node, ctx);
                vsapi->requestFrameFilter(int(i), d->node, ctx);
                vsapi->requestFrameFilter(int(i) + 1, d->node, ctx);
                if (d->sceneThr > 0 && i + 2 < d->inFrames) vsapi->requestFrameFilter(int(i) + 2, d->node, ctx);
            } else {
                vsapi->requestFrameFilter(int(std::min<int64_t>(i, d->inFrames - 1)), d->node, ctx);
            }
            return nullptr;
        }
        if (ar != arAllFramesReady) return nullptr;

        if (passthrough) {
            const VSFrame *src = vsapi->getFrameFilter(int(std::min<int64_t>(i, d->inFrames - 1)), d->node, ctx);
            const VSFrame *f = pass_through(src, d, 0.0, -1.0, core, vsapi);
            vsapi->freeFrame(src);
            return f;
        }

        auto it = d->outCache.find(n);
        if (it == d->outCache.end()) {
            const VSFrame *fp = d->sceneThr > 0 && i > 0 ? vsapi->getFrameFilter(int(i) - 1, d->node, ctx) : nullptr;
            const VSFrame *fa = vsapi->getFrameFilter(int(i), d->node, ctx);
            const VSFrame *fb = vsapi->getFrameFilter(int(i) + 1, d->node, ctx);
            const VSFrame *fn =
                d->sceneThr > 0 && i + 2 < d->inFrames ? vsapi->getFrameFilter(int(i) + 2, d->node, ctx) : nullptr;
            std::string err;
            bool ok = render_pair(d, int(i), fp, fa, fb, fn, core, vsapi, err);
            if (fp) vsapi->freeFrame(fp);
            if (fn) vsapi->freeFrame(fn);
            vsapi->freeFrame(fa);
            vsapi->freeFrame(fb);
            if (!ok) {
                vsapi->setFilterError(("mfi.Interpolate: " + err).c_str(), ctx);
                return nullptr;
            }
            it = d->outCache.find(n);
            if (it == d->outCache.end()) {
                vsapi->setFilterError("mfi.Interpolate: internal error, frame not produced", ctx);
                return nullptr;
            }
        }
        const VSFrame *f = it->second;
        d->outCache.erase(it);
        return f;
    }
}

void VS_CC free_filter(void *instanceData, VSCore *, const VSAPI *vsapi) {
    if (log_on()) fprintf(stderr, "mfi: %.0f free filter\n", wall_ms());
    auto *d = static_cast<FilterData *>(instanceData);
    d->clearOut(vsapi);
    d->clearSrc();
    vsapi->freeNode(d->node);
    delete d;
}

int64_t gcd64(int64_t a, int64_t b) {
    while (b) { int64_t t = a % b; a = b; b = t; }
    return a;
}

void VS_CC create(const VSMap *in, VSMap *out, void *, VSCore *core, const VSAPI *vsapi) {
    @autoreleasepool {
        auto d = std::make_unique<FilterData>();
        int err = 0;
        d->node = vsapi->mapGetNode(in, "clip", 0, nullptr);
        const VSVideoInfo *vi = vsapi->getVideoInfo(d->node);
        auto fail = [&](const std::string &msg) {
            vsapi->mapSetError(out, ("mfi.Interpolate: " + msg).c_str());
            vsapi->freeNode(d->node);
        };
        if (vi->format.colorFamily != cfYUV || vi->format.sampleType != stInteger ||
            vi->format.bitsPerSample > 16 || vi->format.subSamplingW > 1 || vi->format.subSamplingH > 1)
            return fail("only constant-format YUV 4:2:0/4:2:2/4:4:4, 8-16 bit integer");
        if (vi->width <= 0 || vi->height <= 0) return fail("clip must have constant dimensions");
        if (vi->fpsNum <= 0 || vi->fpsDen <= 0) return fail("clip must have a known frame rate");

        d->outNum = vsapi->mapGetInt(in, "num", 0, &err);
        if (err) d->outNum = 60;
        d->outDen = vsapi->mapGetInt(in, "den", 0, &err);
        if (err) d->outDen = 1;
        if (d->outNum <= 0 || d->outDen <= 0) return fail("num and den must be positive");
        int64_t g = gcd64(d->outNum, d->outDen);
        d->outNum /= g;
        d->outDen /= g;
        d->inNum = vi->fpsNum;
        d->inDen = vi->fpsDen;
        if (d->outNum * d->inDen < d->inNum * d->outDen) return fail("output frame rate must not be lower than the input");

        int quality = int(vsapi->mapGetInt(in, "quality", 0, &err));
        if (err) quality = 0;
        double scene = vsapi->mapGetFloat(in, "scene", 0, &err);
        d->sceneThr = err ? 0.03 : scene;
        const char *engineName = vsapi->mapGetData(in, "engine", 0, &err);
        std::string engine = err ? "flow" : engineName;

        int mode = int(vsapi->mapGetInt(in, "mode", 0, &err));
        if (err) mode = 0;
        if (mode != 0 && mode != 1) return fail("mode must be 0 or 1");
        double occ = vsapi->mapGetFloat(in, "occ", 0, &err);
        if (err) occ = FlowOptions().occSigma;
        if (!(occ > 0)) return fail("occ must be positive");
        FlowOptions fo;
        auto getInt = [&](const char *key, int &v, int lo, int hi) -> bool {
            int e = 0;
            const int64_t x = vsapi->mapGetInt(in, key, 0, &e);
            if (e) return true;
            if (x < lo || x > hi) return false;
            v = int(x);
            return true;
        };
        auto getFloat = [&](const char *key, float &v, float lo, float hi) -> bool {
            int e = 0;
            const double x = vsapi->mapGetFloat(in, key, 0, &e);
            if (e) return true;
            if (!(x >= lo && x <= hi)) return false;
            v = float(x);
            return true;
        };
        if (!getInt("cell", fo.cell, 2, 16)) return fail("cell must be 2..16");
        if (!getInt("refine", fo.refine, 0, 20)) return fail("refine must be 0..20");
        if (!getInt("refine_full", fo.refineFull, 0, 20)) return fail("refine_full must be 0..20");
        if (!getFloat("match", fo.matchSigma, 0.001f, 1000.0f)) return fail("match must be 0.001..1000");
        if (!getFloat("lambda", fo.bmLambda, 0.0f, 100.0f)) return fail("lambda must be 0..100");
        if (!getFloat("bm_out", fo.bmOut, 0.0f, 1.0f)) return fail("bm_out must be 0..1");
        if (!getInt("bm_temporal", fo.bmTemporal, 0, 1)) return fail("bm_temporal must be 0 or 1");
        if (!getInt("debug", fo.debug, 0, 2)) return fail("debug must be 0, 1 or 2");
        if (!getFloat("zero", fo.zero, -1.0f, 1.0f)) return fail("zero must be -1..1");
        if (!getFloat("fade", fo.fade, -1.0f, 1.0f)) return fail("fade must be -1..1");
        const char *motionName = vsapi->mapGetData(in, "motion", 0, &err);
        const std::string motion = err ? "vt" : motionName;
        if (motion != "vt" && motion != "bm") return fail("motion must be \"vt\" or \"bm\"");

        std::string emsg;
        const double tEngine = wall_ms();
        if (engine == "vt") {
            d->engine = make_vt_engine(vi->width, vi->height, quality, emsg);
        } else if (engine == "flow") {
            fo.quality = quality;
            fo.occSigma = float(occ);
            fo.mode = mode;
            fo.motion = motion == "bm" ? 1 : 0;
            d->engine = make_flow_engine(vi->width, vi->height, fo, emsg);
        } else {
            return fail("unknown engine '" + engine + "' (available: vt, flow)");
        }
        if (!d->engine) return fail(emsg);
        static int created = 0;  // counts across seeks only if the library stays loaded
        created++;
        if (log_on()) fprintf(stderr, "mfi: %.0f create filter #%d %dx%d engine=%s: %.1f ms\n", wall_ms(), created, vi->width,
                              vi->height, engine.c_str(), wall_ms() - tEngine);
        d->color = std::make_unique<MetalColor>();
        if (!d->color->ok()) return fail(d->color->error());

        d->inFrames = vi->numFrames;
        d->vi = *vi;
        d->vi.fpsNum = d->outNum;
        d->vi.fpsDen = d->outDen;
        // Output length: every output time strictly before the end of the input.
        const int64_t outFrames = (int64_t(vi->numFrames) * d->outNum * d->inDen + d->inNum * d->outDen - 1) /
                                  (d->inNum * d->outDen);
        if (outFrames > INT32_MAX) return fail("output clip too long");
        d->vi.numFrames = int(outFrames);

        VSFilterDependency dep{d->node, rpGeneral};
        vsapi->createVideoFilter(out, "Interpolate", &d->vi, get_frame, free_filter, fmUnordered, &dep, 1,
                                 d.release(), core);
    }
}

}  // namespace

VS_EXTERNAL_API(void) VapourSynthPluginInit2(VSPlugin *plugin, const VSPLUGINAPI *vspapi) {
    // mpv rebuilds the VapourSynth core, and with it unloads this library, on
    // every seek. Keep the library loaded so process-wide state (the
    // VTOpticalFlow session cache in flow_engine.mm) survives.
    Dl_info self;
    if (dladdr(reinterpret_cast<void *>(&create), &self) && self.dli_fname)
        dlopen(self.dli_fname, RTLD_NOW | RTLD_NODELETE);
    vspapi->configPlugin("local.mfi", "mfi", "Frame interpolation for Apple silicon (VideoToolbox / Metal)",
                         VS_MAKE_VERSION(0, 1), VAPOURSYNTH_API_VERSION, 0, plugin);
    vspapi->registerFunction("Interpolate",
                             "clip:vnode;num:int:opt;den:int:opt;engine:data:opt;quality:int:opt;scene:float:opt;occ:float:opt;mode:int:opt;motion:data:opt;"
                             "cell:int:opt;refine:int:opt;refine_full:int:opt;match:float:opt;lambda:float:opt;bm_out:float:opt;bm_temporal:int:opt;zero:float:opt;fade:float:opt;debug:int:opt;",
                             "clip:vnode;", create, nullptr, plugin);
}
