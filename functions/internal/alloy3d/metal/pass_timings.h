#pragma once
#import <Metal/Metal.h>
#include <algorithm>
#include <array>

namespace alloy3d::metal
{
// One per in-flight command buffer. No new encoders or waits: attach before encoding,
// resolve after completion and only then reuse. Durations may overlap across stages.
class PassTimings
{
public:
  enum Pass
  {
    Directional,
    Reflection,
    Scene,
    Transparent,
    Composite,
    Count
  };
  struct Result
  {
    const char *status = "unused";
    double      spanMs = 0, vertexMs = 0, fragmentMs = 0;
  };
  using Results = std::array<Result, Count>;

private:
  static constexpr NSUInteger Width   = 4;
  id<MTLCounterSampleBuffer>  buffer_ = nil;
  std::array<Pass, Count>     order_{};
  NSUInteger                  used_    = 0;
  const char                 *failure_ = "unsupported";
  MTLTimestamp                cpu_ = 0, gpu_ = 0;

public:
  explicit PassTimings(id<MTLDevice> device)
  {
    if (@available(macOS 11.0, *))
    {
      if (![device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary])
        return;
      for (id<MTLCounterSet> set in device.counterSets)
        if ([set.name isEqualToString:MTLCommonCounterSetTimestamp])
        {
          auto desc        = [[MTLCounterSampleBufferDescriptor alloc] init];
          desc.counterSet  = set;
          desc.sampleCount = Width * Count;
          desc.storageMode = MTLStorageModeShared;
          buffer_          = [device newCounterSampleBufferWithDescriptor:desc error:nullptr];
          [desc release];
          failure_ = "unavailable";
          if (buffer_)
            [device sampleTimestamps:&cpu_ gpuTimestamp:&gpu_];
          break;
        }
    }
  }
  PassTimings(const PassTimings &)            = delete;
  PassTimings &operator=(const PassTimings &) = delete;
  ~PassTimings() { [buffer_ release]; }

  void attach(MTLRenderPassDescriptor *pass, Pass kind)
  {
    const auto base  = used_ * Width;
    order_.at(used_) = kind;
    ++used_;
    if (!buffer_)
      return;
    if (@available(macOS 11.0, *))
    {
      auto a                       = pass.sampleBufferAttachments[0];
      a.sampleBuffer               = buffer_;
      a.startOfVertexSampleIndex   = base;
      a.endOfVertexSampleIndex     = base + 1;
      a.startOfFragmentSampleIndex = base + 2;
      a.endOfFragmentSampleIndex   = base + 3;
    }
  }
  Results resolve()
  {
    Results    results{};
    const auto count = used_;
    used_            = 0;
    if (!count)
      return results;
    for (NSUInteger i = 0; i < count; ++i)
      results[order_[i]].status = failure_;
    if (!buffer_)
      return results;
    // Metal's paired CPU samples are nanoseconds, not mach_absolute_time ticks.
    MTLTimestamp cpu = 0, gpu = 0;
    [buffer_.device sampleTimestamps:&cpu gpuTimestamp:&gpu];
    if (cpu <= cpu_ || gpu <= gpu_)
      return results;
    const double ms   = double(cpu - cpu_) / double(gpu - gpu_) / 1e6;
    auto         data = [buffer_ resolveCounterRange:NSMakeRange(0, count * Width)];
    if (data.length != count * Width * sizeof(MTLCounterResultTimestamp))
      return results;
    const auto samples = static_cast<const MTLCounterResultTimestamp *>(data.bytes);
    for (NSUInteger i = 0; i < count; ++i)
    {
      const auto p  = samples + i * Width;
      const auto v0 = p[0].timestamp, v1 = p[1].timestamp;
      const auto f0 = p[2].timestamp, f1 = p[3].timestamp;
      if (!v0 || !f0 || v1 < v0 || f1 < f0 || v1 == MTLCounterErrorValue ||
          f1 == MTLCounterErrorValue)
        continue;
      results[order_[i]] = {
          "ok", (std::max(v1, f1) - std::min(v0, f0)) * ms, (v1 - v0) * ms, (f1 - f0) * ms};
    }
    return results;
  }
};
} // namespace alloy3d::metal
