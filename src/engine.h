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
