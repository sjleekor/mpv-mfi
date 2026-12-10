// Interpolation engine interface. Every engine works on RGBA16F IOSurface
// pixel buffers so the VapourSynth glue (format handling, timing, caching)
// can be shared between the VideoToolbox engine and future Metal engines.
#pragma once

#include <CoreVideo/CoreVideo.h>
#include <memory>
#include <string>
#include <vector>

// Wall-clock / GPU time of the last interpolate() call, in milliseconds.
struct StageTimes {
    double downscale = 0;   // CPU wall, includes GPU wait
    double flow = 0;        // VTOpticalFlow: CPU wall of the call; block matching: GPU time
    double refineGpu = 0;   // GPU time of flow refinement
    double synthGpu = 0;    // GPU time of projection and synthesis, all phases
    double total = 0;       // CPU wall of the whole call
};

class Engine {
public:
    virtual ~Engine() = default;

    // Stage timings of the last call; nullptr if the engine does not keep them.
    virtual const StageTimes *times() const { return nullptr; }

    // Pixel buffer for an input frame. The caller owns the returned reference.
    virtual CVPixelBufferRef newSourceBuffer() = 0;
    // Pixel buffer for an output frame. The caller owns the returned reference.
    virtual CVPixelBufferRef newDestinationBuffer() = 0;

    // Writes one frame per entry of `phases` (each in (0, 1)) into `out`.
    // `sequential` tells the engine that `a` follows the previous call's `b`.
    virtual bool interpolate(CVPixelBufferRef a, CVPixelBufferRef b, const std::vector<float> &phases,
                             const std::vector<CVPixelBufferRef> &out, bool sequential,
                             std::string &err) = 0;
};

// quality: 0 = normal, 1 = quality.
std::unique_ptr<Engine> make_vt_engine(int width, int height, int quality, std::string &err);

struct FlowOptions {
    int motion = 0;          // motion source: 0 = VTOpticalFlow, 1 = block matching on Metal
    int quality = 0;         // VTOpticalFlow quality prioritization: 0 = normal, 1 = quality
    float occSigma = 1.5f;   // forward-backward consistency tolerance in frame pixels
    int mode = 0;            // 0 = flow projection (splatting), 1 = linear flow approximation
    int cell = 4;            // splat grid cell size in frame pixels
    int refine = 3;          // Lucas-Kanade refinement steps per grid cell (0 = off)
    int refineFull = 2;      // frames above 1080p: steps at full size after the scaled-down pass
    float matchSigma = 0.03f;  // two-sided luma match tolerance before falling back to one side
    float bmLambda = 0.3f;   // block matching: cost per pixel of distance from the predicted vector
    float bmOut = 0.06f;     // block matching: cost of a window pixel whose match falls outside the frame
    int bmTemporal = 1;      // block matching: also try the previous pair's vectors (0 off, 1 on)
    float zero = 0.0f;       // synthesis: also try the zero vector at every pixel if better by this much (< 0 off)
    float fade = 0.02f;      // synthesis: a pair whose mean brightness ratio is off 1 by this much is a fade:
                             // matched across the change, no zero vector (< 0: never)
    int debug = 0;           // 0 = picture, 1 = motion colours, 2 = synthesis decision (mode 0)
};
// Engine with VTOpticalFlow or block-matching motion and Metal synthesis (see flow_engine.mm).
std::unique_ptr<Engine> make_flow_engine(int width, int height, const FlowOptions &opt, std::string &err);
