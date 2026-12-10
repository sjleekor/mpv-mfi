// Interpolation engine interface. Every engine works on RGBA16F IOSurface
// pixel buffers so the VapourSynth glue (format handling, timing, caching)
// can be shared between the VideoToolbox engine and future Metal engines.
#pragma once

#include <CoreVideo/CoreVideo.h>
#include <memory>
#include <string>
#include <vector>

class Engine {
public:
    virtual ~Engine() = default;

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
    int quality = 0;         // VTOpticalFlow quality prioritization: 0 = normal, 1 = quality
    float occSigma = 1.5f;   // forward-backward consistency tolerance in frame pixels
    int mode = 0;            // 0 = flow projection (splatting), 1 = linear flow approximation
    int cell = 4;            // splat grid cell size in frame pixels
    int refine = 3;          // Lucas-Kanade refinement steps per grid cell (0 = off)
    float matchSigma = 0.03f;  // two-sided luma match tolerance before falling back to one side
};
// Engine with VTOpticalFlow motion and Metal synthesis (see flow_engine.mm).
std::unique_ptr<Engine> make_flow_engine(int width, int height, const FlowOptions &opt, std::string &err);
