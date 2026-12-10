// Engine backed by VideoToolbox VTFrameRateConversion (macOS 15.4+, Apple silicon).
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>

#include "engine.h"

namespace {

CVPixelBufferPoolRef make_pool(NSDictionary *vtAttrs, int w, int h) {
    NSMutableDictionary *a = [vtAttrs mutableCopy] ?: [NSMutableDictionary dictionary];
    a[(id)kCVPixelBufferWidthKey] = @(w);
    a[(id)kCVPixelBufferHeightKey] = @(h);
    a[(id)kCVPixelBufferPixelFormatTypeKey] = @(kCVPixelFormatType_64RGBAHalf);
    a[(id)kCVPixelBufferMetalCompatibilityKey] = @YES;
    if (!a[(id)kCVPixelBufferIOSurfacePropertiesKey]) a[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    CVPixelBufferPoolRef pool = nullptr;
    CVPixelBufferPoolCreate(kCFAllocatorDefault, nullptr, (__bridge CFDictionaryRef)a, &pool);
    return pool;
}

class VTEngine final : public Engine {
public:
    VTEngine(VTFrameProcessor *proc, CVPixelBufferPoolRef src, CVPixelBufferPoolRef dst)
        : proc_(proc), srcPool_(src), dstPool_(dst) {}

    ~VTEngine() override {
        @autoreleasepool { [proc_ endSession]; }
        CVPixelBufferPoolRelease(srcPool_);
        CVPixelBufferPoolRelease(dstPool_);
    }

    CVPixelBufferRef newSourceBuffer() override { return fromPool(srcPool_); }
    CVPixelBufferRef newDestinationBuffer() override { return fromPool(dstPool_); }

    bool interpolate(CVPixelBufferRef a, CVPixelBufferRef b, const std::vector<float> &phases,
                     const std::vector<CVPixelBufferRef> &out, bool sequential,
                     std::string &err) override {
        @autoreleasepool {
            // Timestamps only need to be increasing; the processor works on phases.
            VTFrameProcessorFrame *fa = [[VTFrameProcessorFrame alloc] initWithBuffer:a presentationTimeStamp:CMTimeMake(ts_, 1000)];
            VTFrameProcessorFrame *fb = [[VTFrameProcessorFrame alloc] initWithBuffer:b presentationTimeStamp:CMTimeMake(ts_ + 1000, 1000)];
            ts_ += 1000;
            NSMutableArray<NSNumber *> *ph = [NSMutableArray arrayWithCapacity:phases.size()];
            NSMutableArray<VTFrameProcessorFrame *> *dst = [NSMutableArray arrayWithCapacity:out.size()];
            for (size_t i = 0; i < phases.size(); i++) {
                [ph addObject:@(phases[i])];
                [dst addObject:[[VTFrameProcessorFrame alloc] initWithBuffer:out[i] presentationTimeStamp:CMTimeMake(ts_ - 1000 + int64_t(phases[i] * 1000), 1000)]];
            }
            if (!fa || !fb || dst.count != phases.size()) { err = "VTFrameProcessorFrame init failed"; return false; }
            auto mode = sequential ? VTFrameRateConversionParametersSubmissionModeSequential
                                   : VTFrameRateConversionParametersSubmissionModeRandom;
            VTFrameRateConversionParameters *p = [[VTFrameRateConversionParameters alloc]
                initWithSourceFrame:fa nextFrame:fb opticalFlow:nil interpolationPhase:ph
                     submissionMode:mode destinationFrames:dst];
            if (!p) { err = "VTFrameRateConversionParameters init failed"; return false; }
            NSError *e = nil;
            if (![proc_ processWithParameters:p error:&e]) {
                err = std::string("VTFrameProcessor: ") + (e ? e.description.UTF8String : "unknown error");
                return false;
            }
            return true;
        }
    }

private:
    static CVPixelBufferRef fromPool(CVPixelBufferPoolRef pool) {
        CVPixelBufferRef pb = nullptr;
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
        return pb;
    }

    VTFrameProcessor *proc_;
    CVPixelBufferPoolRef srcPool_;
    CVPixelBufferPoolRef dstPool_;
    int64_t ts_ = 0;
};

}  // namespace

std::unique_ptr<Engine> make_vt_engine(int width, int height, int quality, std::string &err) {
    @autoreleasepool {
        if (@available(macOS 15.4, *)) {
            if (!VTFrameRateConversionConfiguration.isSupported) {
                err = "VTFrameRateConversion is not supported on this machine";
                return nullptr;
            }
            auto q = quality ? VTFrameRateConversionConfigurationQualityPrioritizationQuality
                             : VTFrameRateConversionConfigurationQualityPrioritizationNormal;
            VTFrameRateConversionConfiguration *cfg = [[VTFrameRateConversionConfiguration alloc]
                initWithFrameWidth:width frameHeight:height usePrecomputedFlow:NO
                 qualityPrioritization:q revision:VTFrameRateConversionConfiguration.defaultRevision];
            if (!cfg) {
                err = "VTFrameRateConversion rejected the frame size (max 8192x4320)";
                return nullptr;
            }
            if (![cfg.frameSupportedPixelFormats containsObject:@(kCVPixelFormatType_64RGBAHalf)]) {
                err = "VTFrameRateConversion does not accept RGBA16F on this OS version";
                return nullptr;
            }
            VTFrameProcessor *proc = [[VTFrameProcessor alloc] init];
            NSError *e = nil;
            if (![proc startSessionWithConfiguration:cfg error:&e]) {
                err = std::string("startSession failed: ") + (e ? e.description.UTF8String : "unknown");
                return nullptr;
            }
            CVPixelBufferPoolRef sp = make_pool(cfg.sourcePixelBufferAttributes, width, height);
            CVPixelBufferPoolRef dp = make_pool(cfg.destinationPixelBufferAttributes, width, height);
            if (!sp || !dp) {
                err = "CVPixelBufferPoolCreate failed";
                [proc endSession];
                if (sp) CVPixelBufferPoolRelease(sp);
                if (dp) CVPixelBufferPoolRelease(dp);
                return nullptr;
            }
            return std::make_unique<VTEngine>(proc, sp, dp);
        }
        err = "VTFrameRateConversion needs macOS 15.4 or later";
        return nullptr;
    }
}
