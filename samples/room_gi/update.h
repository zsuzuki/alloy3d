#pragma once

#include "room.h"
#import <CoreML/CoreML.h>
#include <sys/resource.h>

namespace room
{
struct Timing
{
  double input = 0, gpu = 0, predict = 0, pack = 0, total = 0;
};
inline double cpuMs()
{
  rusage u{};
  require(getrusage(RUSAGE_SELF, &u) == 0, "getrusage");
  return (u.ru_utime.tv_sec + u.ru_stime.tv_sec) * 1000. +
         (u.ru_utime.tv_usec + u.ru_stime.tv_usec) * .001;
}

// Probe RGB and signed luminance moment follow SetDiffuseProbeGrid3D.
// Material/shading comparisons use one fixed white point for every method.
constexpr float gain = .25f;
using Bytes          = std::vector<uint8_t>;
inline void quantize(const float *src, Bytes &dest, float range = gain)
{
  dest.resize(points * 8);
  auto v = reinterpret_cast<simd_uchar4 *>(dest.data());
  for (unsigned i = 0; i < points; ++i)
  {
    unsigned x = i % 32, z = (i / 32) % 32, y = i / 1024;
    unsigned j     = x + 32 * (y + 12 * z);
    auto     store = [&](int k, float scale, simd_float4 offset)
    {
      auto        p = src + k * points + i;
      simd_float4 a = {p[0], p[points], p[2 * points], 0};
      return __builtin_convertvector(
          simd_clamp(a * scale + offset + .5f, simd_float4{}, simd_float4{255, 255, 255, 0}),
          simd_uchar4);
    };
    v[j]          = store(0, 255.f / range, simd_float4{});
    v[j + points] = store(3, 127.f / range, simd_float4{128, 128, 128, 0});
  }
}

struct Update
{
  World                       &world;
  const int                    mode;
  const unsigned               channels;
  id<MTLBuffer>                data, slabs;
  id<MTLComputePipelineState>  arrange, smooth = nil;
  MLModel                     *model = nil;
  MLDictionaryFeatureProvider *input = nil;
  std::vector<float>           field;
  Bytes                        packed;
  double                       load = 0;
  Update(const Update &)            = delete;
  Update &operator=(const Update &) = delete;

  Update(World &w, const Path &folder, const std::string &device, int samples, bool filter = false)
      : world(w), mode(samples), channels(mode == sparseInput ? 24 : 16), field(values),
        packed(points * 8)
  {
    auto &m = w.metal;
    data    = m.allocate(mode > 0 ? values * sizeof(float) : points * channels * 2);
    if (filter)
    {
      require(mode > 0, "positive sample count required");
      slabs  = m.allocate(values * sizeof(float));
      smooth = m.pipeline(@"smoothAxis");
    }
    if (mode > 0)
      return;
    require(mode == directInput || mode == sparseInput, "unknown model");
    arrange     = m.pipeline(@"slabs");
    slabs       = m.allocate(6 * channels * 4 * 1024 * 2);
    auto config = [MLModelConfiguration new];
    if (device == "ane")
      config.computeUnits = MLComputeUnitsCPUAndNeuralEngine;
    else if (device == "gpu")
      config.computeUnits = MLComputeUnitsCPUAndGPU;
    else if (device == "cpu")
      config.computeUnits = MLComputeUnitsCPUOnly;
    else if (device == "auto")
      config.computeUnits = MLComputeUnitsAll;
    else
      throw std::invalid_argument("unknown compute device");
    NSError *err   = nil;
    auto     url   = [NSURL fileURLWithPath:@((folder / "Room.mlmodelc").c_str())];
    auto     start = Clock::now();
    model          = [MLModel modelWithContentsOfURL:url configuration:config error:&err];
    if (!model)
      throw std::runtime_error(err.localizedDescription.UTF8String);
    load = elapsed(start);
    // The input and producer share one Metal buffer for the entire serial update stream.
    auto keep = slabs;
    auto x = [[MLMultiArray alloc] initWithDataPointer:slabs.contents
                                                 shape:@[ @6, @(channels * 4), @32, @32 ]
                                              dataType:MLMultiArrayDataTypeFloat16
                                               strides:@[ @(channels * 4 * 1024), @1024, @32, @1 ]
                                           deallocator:^(void *) {
                                             (void)keep;
                                           }
                                                 error:&err];
    if (!x)
      throw std::runtime_error(err.localizedDescription.UTF8String);
    input = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{@"samples" : x} error:&err];
    if (!input)
      throw std::runtime_error(err.localizedDescription.UTF8String);
  }

  void decode(const _Float16 *code)
  {
    for (unsigned i = 0; i < points; ++i)
    {
      unsigned    y = i / 1024;
      const auto *p = code + ((y / 2) * 12 + y % 2) * 1024 + (i % 1024);
      simd_float3 c = {float(p[0]), float(p[2048]), float(p[4096])};
      c             = simd_max(c, simd_float3{}) * .125f;
      c *= c;
      float f = .125f * std::sqrt(1.e-6f + simd_dot(c, simd_float3{.2126f, .7152f, .0722f}));
      for (int k = 0; k < 3; ++k)
      {
        field[k * points + i]       = c[k];
        field[(k + 3) * points + i] = f * float(p[(k + 3) * 2048]);
      }
    }
  }

  Timing evaluate(const Frame &frame, float range = gain)
  {
    @autoreleasepool
    {
      Timing cost;
      auto   begin = Clock::now();
      auto   cmd   = [world.metal.queue commandBuffer];
      world.encode(cmd, frame, data, mode);
      if (smooth)
      {
        // Three separate encoders make the data dependency explicit.
        const simd_uint2 axes[] = {{1024, 12}, {32, 32}, {1, 32}};
        for (int k = 0; k < 3; ++k)
        {
          auto enc = [cmd computeCommandEncoder];
          [enc setComputePipelineState:smooth];
          [enc setBuffer:k == 1 ? slabs : data offset:0 atIndex:0];
          [enc setBuffer:k == 1 ? data : slabs offset:0 atIndex:1];
          [enc setBytes:&axes[k] length:sizeof(axes[k]) atIndex:2];
          [enc dispatchThreads:MTLSizeMake(values, 1, 1)
              threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
          [enc endEncoding];
        }
      }
      if (model)
      {
        auto enc = [cmd computeCommandEncoder];
        [enc setComputePipelineState:arrange];
        [enc setBuffer:data offset:0 atIndex:0];
        [enc setBuffer:slabs offset:0 atIndex:1];
        [enc setBytes:&channels length:sizeof(channels) atIndex:2];
        [enc dispatchThreads:MTLSizeMake(slabs.length / 2, 1, 1)
            threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
        [enc endEncoding];
      }
      cost.gpu     = finish(cmd);
      cost.input   = elapsed(begin);
      auto packing = Clock::now();
      if (model)
      {
        NSError *err    = nil;
        auto     result = [model predictionFromFeatures:input error:&err];
        if (!result)
          throw std::runtime_error(err.localizedDescription.UTF8String);
        auto output  = [result featureValueForName:@"lighting"].multiArrayValue;
        cost.predict = elapsed(packing);
        packing      = Clock::now();
        require(output.dataType == MLMultiArrayDataTypeFloat16 && output.count == values &&
                    [output.strides isEqualToArray:@[ @12288, @1024, @32, @1 ]],
                "unexpected output strides");
        [output getBytesWithHandler:^(const void *p, NSInteger length) {
          require(length >= NSInteger(values * 2), "insufficient prediction buffer");
          this->decode(static_cast<const _Float16 *>(p));
        }];
      }
      else
        memcpy(field.data(), smooth ? slabs.contents : data.contents, values * sizeof(float));
      quantize(field.data(), packed, range);
      cost.pack  = elapsed(packing);
      cost.total = elapsed(begin);
      return cost;
    }
  }
};
} // namespace room
