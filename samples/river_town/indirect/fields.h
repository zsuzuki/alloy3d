#pragma once
#import <CoreML/CoreML.h>
#include "shop.h"
#include <algorithm>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <memory>
#include <string>
#include <vector>

namespace shop
{
using Path  = std::filesystem::path;
using Bytes = std::vector<uint8_t>;
using Clock = std::chrono::steady_clock;
inline double ms(Clock::time_point start)
{
  return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}
constexpr size_t fieldBytes = count * 8;
// The reference peaks below .5. Use twice the code range and halve the shader gain.
inline auto settings()
{
  auto v     = grid;
  v.strength = .5f;
  return v;
}
inline void require(bool ok, const std::string &msg)
{
  if (!ok)
    throw std::runtime_error(msg);
}
inline Bytes read(const Path &file, size_t n)
{
  require(std::filesystem::file_size(file) == n, "unexpected size: " + file.string());
  Bytes         bytes(n);
  std::ifstream in(file, std::ios::binary);
  require(bool(in.read(reinterpret_cast<char *>(bytes.data()), n)), "read failed");
  return bytes;
}
inline void write(std::ostream &out, const Bytes &v)
{
  require(bool(out.write(reinterpret_cast<const char *>(v.data()), v.size())), "write failed");
}

// The same boundary fade and encoding for the direct reference and ML output.
// Fade over three cells (one below ground). The dark border prevents
// a discontinuity on leaving the one experimental volume.
struct Pack
{
  std::vector<float> fade;
  Pack() : fade(count)
  {
    for (unsigned p = 0; p < count; ++p)
    {
      unsigned x = p % 48, y = p / 48 % 24, z = p / (48 * 24);
      fade[p] = 2.f * std::min({x, 47 - x, y * 3, 23 - y, z, 47 - z, 3u}) / 3.f;
    }
  }
  template <class T> void encode(const T *src, unsigned step, unsigned plane, Bytes &dest) const
  {
    dest.resize(fieldBytes);
    auto bytes = reinterpret_cast<simd_uchar4 *>(dest.data());
    for (unsigned i = 0; i < count; ++i)
    {
      auto p    = src + i * step;
      auto rgba = [&](unsigned k)
      {
        return simd_float4{
            float(p[k * plane]), float(p[(k + 1) * plane]), float(p[(k + 2) * plane]), 0};
      };
      auto quantize = [](simd_float4 v)
      {
        return __builtin_convertvector(
            simd_clamp(v + .5f, simd_float4{}, simd_float4{255, 255, 255, 255}), simd_uchar4);
      };
      bytes[i]         = quantize(rgba(0) * (fade[i] * 255));
      bytes[i + count] = quantize(rgba(3) * (fade[i] * 127) + simd_float4{128, 128, 128, 0});
    }
  }
};
struct Cost
{
  double prediction = 0, pack = 0;
};
struct Decoder
{
  MLModel                     *model = nil;
  MLDictionaryFeatureProvider *input = nil;
  MLMultiArray                *phase = nil;
  Pack                         pack;
  Decoder(const Decoder &)            = delete;
  Decoder &operator=(const Decoder &) = delete;
  ~Decoder()
  {
    [phase release];
    [input release];
    [model release];
  }
  Decoder(const Path &dir, const std::string &device)
  {
    auto url    = [NSURL fileURLWithPath:@((dir / "Outfitter.mlmodelc").c_str())];
    auto config = [[[MLModelConfiguration alloc] init] autorelease];
    if (device == "ane")
      config.computeUnits = MLComputeUnitsCPUAndNeuralEngine;
    else if (device == "cpu")
      config.computeUnits = MLComputeUnitsCPUOnly;
    else if (device == "gpu")
      config.computeUnits = MLComputeUnitsCPUAndGPU;
    else if (device == "auto")
      config.computeUnits = MLComputeUnitsAll;
    else
      throw std::invalid_argument("device must be ane, cpu, gpu or auto");
    NSError *err     = nil;
    auto     network = [MLModel modelWithContentsOfURL:url configuration:config error:&err];
    if (!network)
      throw std::runtime_error(err.localizedDescription.UTF8String);
    auto tensor = [](NSArray<NSNumber *> *shape)
    {
      NSError *error = nil;
      auto     t     = [[[MLMultiArray alloc] initWithShape:shape
                                                   dataType:MLMultiArrayDataTypeFloat16
                                                      error:&error] autorelease];
      if (!t)
        throw std::runtime_error(error.localizedDescription.UTF8String);
      return t;
    };
    auto        features = tensor(@[ @1, @32, @576, @96 ]);
    auto        data     = read(dir / "probes.f16", count * 32 * 2);
    const auto *p        = data.data();
    [features getMutableBytesWithHandler:^(void *buf, NSInteger n, NSArray<NSNumber *> *strides) {
      require(strides[3].intValue == 1 && strides[2].intValue == 96 &&
                  strides[1].intValue == count && n >= count * 32 * 2,
              "noncontiguous feature storage");
      memcpy(buf, p, count * 32 * 2);
    }];
    phase = tensor(@[ @1, @16, @1, @1 ]);
    input = [[MLDictionaryFeatureProvider alloc]
        initWithDictionary:@{@"features" : features, @"phase" : phase}
                     error:&err];
    if (!input)
      throw std::runtime_error(err.localizedDescription.UTF8String);
    [phase retain];
    model = [network retain];
  }
  Cost predict(float t, Bytes &dest, std::ostream *raw = nullptr)
  {
    @autoreleasepool
    {
      auto start = Clock::now();
      [phase getMutableBytesWithHandler:^(void *buf, NSInteger n, NSArray<NSNumber *> *strides) {
        size_t s = strides[1].unsignedIntegerValue;
        require(s && n >= NSInteger(2 * (15 * s + 1)), "bad phase strides");
        for (int i = 0; i < 16; ++i)
          static_cast<_Float16 *>(buf)[s * i] = std::cos(t * (i + 1) * std::numbers::pi_v<float>);
      }];
      NSError *err      = nil;
      auto     response = [model predictionFromFeatures:input error:&err];
      if (!response)
        throw std::runtime_error(err.localizedDescription.UTF8String);
      auto result = [response featureValueForName:@"lighting"].multiArrayValue;
      Cost cost{ms(start)};
      auto packing = Clock::now();
      require(result.dataType == MLMultiArrayDataTypeFloat16 && result.count == 6 * count &&
                  result.strides[3].intValue == 1 && result.strides[2].intValue == 96 &&
                  result.strides[1].intValue == count,
              "unexpected output layout");
      [result getBytesWithHandler:^(const void *bytes, NSInteger n) {
        require(n >= 12 * count, "truncated prediction");
        pack.encode(static_cast<const _Float16 *>(bytes), 1, count, dest);
        if (raw)
          raw->write(static_cast<const char *>(bytes), 12 * count);
      }];
      cost.pack = ms(packing);
      return cost;
    }
  }
};

struct Field
{
  Bytes                    table;
  unsigned                 intervals = 0;
  std::unique_ptr<Decoder> decoder;
  Field(const Path &root, const std::string &mode)
  {
    if (mode == "base")
      return;
    if (mode == "keys" || mode == "dense" || mode == "reference")
    {
      intervals = mode == "keys" ? 8 : mode == "dense" ? 64 : last;
      table     = read(root / (mode + ".bin"), (intervals + 1) * fieldBytes);
    }
    else
      decoder = std::make_unique<Decoder>(root / "net", mode);
  }
  Cost evaluate(float t, Bytes &dest)
  {
    require(t >= 0 && t <= 1, "sun phase outside [0,1]");
    if (decoder)
      return decoder->predict(t, dest);
    if (!intervals)
    {
      dest.clear();
      return {};
    }
    auto     start = Clock::now();
    unsigned i     = std::min(unsigned(t * intervals), intervals - 1);
    float    u     = t * intervals - i;
    auto     left = table.data() + i * fieldBytes, right = left + fieldBytes;
    dest.resize(fieldBytes);
    // The directional moment has a constant byte offset. Interpolating the
    // encoded bytes is equivalent to interpolating the decoded coefficients.
    for (size_t n = 0; n < fieldBytes; ++n)
      dest[n] = uint8_t(float(left[n]) + u * (float(right[n]) - float(left[n])) + .5f);
    return {0, ms(start)};
  }
};
} // namespace shop
