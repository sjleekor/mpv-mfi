// YUV planar <-> RGBA16F conversion on the GPU (Metal).
#pragma once

#include <CoreVideo/CoreVideo.h>
#include <cstddef>
#include <cstdint>
#include <string>

struct PlaneDesc {
    int width = 0;         // luma width
    int height = 0;        // luma height
    int ssw = 0;           // log2 chroma subsampling
    int ssh = 0;
    int bits = 8;          // 8..16
    bool fullRange = false;
    double kr = 0.2126;    // BT.709 by default
    double kb = 0.0722;
};

// Returns Kr/Kb for a VapourSynth _Matrix value; falls back to BT.709.
void matrix_coeffs(int vsMatrix, int height, double &kr, double &kb);

class MetalColor {
public:
    MetalColor();
    ~MetalColor();
    bool ok() const { return impl_ != nullptr; }
    const std::string &error() const { return error_; }

    // Converts the three planes into `dst` (an IOSurface-backed RGBA16F buffer).
    bool toRGBA(const PlaneDesc &d, const uint8_t *const src[3], const ptrdiff_t stride[3],
                CVPixelBufferRef dst);

    // Converts `src` (RGBA16F) back into three planes.
    bool fromRGBA(const PlaneDesc &d, CVPixelBufferRef src, uint8_t *const dst[3],
                  const ptrdiff_t stride[3]);

private:
    struct Impl;
    Impl *impl_ = nullptr;
    std::string error_;
};
