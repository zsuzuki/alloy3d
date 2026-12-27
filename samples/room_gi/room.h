#pragma once

#import <Metal/Metal.h>
#include <simd/simd.h>
#include <array>
#include <chrono>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

namespace room
{
namespace fs                 = std::filesystem;
using Path                   = fs::path;
using Clock                  = std::chrono::steady_clock;
constexpr size_t points      = 32 * 32 * 12;
constexpr size_t values      = points * 6;
constexpr int    sparseInput = -1;
constexpr int    directInput = 0;
struct Frame
{
  simd_float4 sliderCountXZ;
  simd_float4 lamps[6];
};
struct Header
{
  char     magic[4];
  uint32_t fixed, door, materials, texels;
  float    x, z, travel;
};
static_assert(sizeof(Frame) == 112 && sizeof(Header) == 32);
inline void require(bool ok, const std::string &why)
{
  if (!ok)
    throw std::runtime_error(why);
}
inline double elapsed(Clock::time_point start)
{
  return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}

template <class T> std::vector<T> read(const Path &path)
{
  size_t bytes = fs::file_size(path);
  require(bytes && bytes % sizeof(T) == 0, "unexpected length: " + path.string());
  std::vector<T> data(bytes / sizeof(T));
  std::ifstream  f(path, std::ios::binary);
  require(bool(f.read(reinterpret_cast<char *>(data.data()), bytes)),
          "cannot read " + path.string());
  return data;
}
inline std::ofstream output(const Path &path)
{
  require(!fs::exists(path), "choose a new file: " + path.string());
  std::ofstream f(path, std::ios::binary);
  f.exceptions(std::ios::badbit | std::ios::failbit);
  return f;
}
inline double finish(id<MTLCommandBuffer> cmd)
{
  [cmd commit];
  [cmd waitUntilCompleted];
  if (cmd.status != MTLCommandBufferStatusCompleted)
    throw std::runtime_error(cmd.error.localizedDescription.UTF8String);
  return (cmd.GPUEndTime - cmd.GPUStartTime) * 1000.;
}

struct Metal
{
  id<MTLDevice>               gpu;
  id<MTLCommandQueue>         queue;
  id<MTLLibrary>              library;
  id<MTLComputePipelineState> features, sparse, integrate;
  explicit Metal(const Path &bin)
  {
    gpu = MTLCreateSystemDefaultDevice();
    require(gpu && gpu.supportsRaytracing, "requires a Metal ray tracing device");
    queue          = [gpu newCommandQueue];
    NSError *error = nil;
    library = [gpu newLibraryWithURL:[NSURL fileURLWithPath:@((bin / "field.metallib").c_str())]
                               error:&error];
    if (!library)
      throw std::runtime_error(error.localizedDescription.UTF8String);
    features  = pipeline(@"features");
    sparse    = pipeline(@"sparse");
    integrate = pipeline(@"integrate");
    std::cout << gpu.name.UTF8String << std::endl;
  }
  id<MTLComputePipelineState> pipeline(NSString *name)
  {
    NSError *error = nil;
    auto     p     = [gpu newComputePipelineStateWithFunction:[library newFunctionWithName:name]
                                                        error:&error];
    if (!p)
      throw std::runtime_error(error.localizedDescription.UTF8String);
    return p;
  }
  id<MTLBuffer> allocate(size_t bytes) const
  {
    auto b = [gpu newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    if (!b)
      throw std::bad_alloc();
    return b;
  }
};

struct World
{
  Metal                       &metal;
  Header                       h{};
  id<MTLBuffer>                buffers[4];
  id<MTLAccelerationStructure> bvh[2];
  std::vector<Frame>           frames;
  explicit World(Metal &m, const Path &base)
      : metal(m), frames(read<Frame>(base.string() + ".states"))
  {
    Path          path = base.string() + ".bin";
    std::ifstream f(path, std::ios::binary);
    f.exceptions(std::ios::failbit | std::ios::badbit);
    f.read(reinterpret_cast<char *>(&h), sizeof(h));
    const size_t bytes[] = {28ull * h.fixed, 28ull * h.door, 16ull * h.materials, 8ull * h.texels};
    require(std::string(h.magic, 4) == "RGI1" && h.fixed && h.door && h.fixed % 3 == 0 &&
                h.door % 3 == 0 && h.materials && h.texels &&
                sizeof(h) + bytes[0] + bytes[1] + bytes[2] + bytes[3] == fs::file_size(path),
            "expected extract.py output");
    for (auto &frame : frames)
    {
      auto v = frame.sliderCountXZ;
      require(v.y >= 0 && v.y <= 3 && v.y == std::floor(v.y) && v.z == h.x && v.w == h.z &&
                  v.x / h.travel >= 0 && v.x / h.travel <= 1.001f,
              "bad frame or room mismatch");
    }
    for (int i = 0; i < 4; ++i)
    {
      buffers[i] = metal.allocate(bytes[i]);
      f.read(static_cast<char *>(buffers[i].contents), bytes[i]);
    }
    @autoreleasepool
    {
      auto cmd     = [metal.queue commandBuffer];
      auto encoder = [cmd accelerationStructureCommandEncoder];
      for (int i = 0; i < 2; ++i)
      {
        auto geom                = [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
        geom.vertexBuffer        = buffers[i];
        geom.vertexStride        = 28;
        geom.vertexFormat        = MTLAttributeFormatFloat3;
        geom.triangleCount       = bytes[i] / (3 * 28);
        geom.opaque              = YES;
        auto desc                = [MTLPrimitiveAccelerationStructureDescriptor descriptor];
        desc.geometryDescriptors = @[ geom ];
        auto sizes               = [metal.gpu accelerationStructureSizesWithDescriptor:desc];
        bvh[i] = [metal.gpu newAccelerationStructureWithSize:sizes.accelerationStructureSize];
        require(bvh[i] != nil, "acceleration structure allocation failed");
        [encoder buildAccelerationStructure:bvh[i]
                                 descriptor:desc
                              scratchBuffer:metal.allocate(sizes.buildScratchBufferSize)
                        scratchBufferOffset:0];
      }
      [encoder endEncoding];
      finish(cmd);
    }
  }

  void bind(id<MTLComputeCommandEncoder> enc, const Frame &state, id<MTLBuffer> destination) const
  {
    [enc setAccelerationStructure:bvh[0] atBufferIndex:0];
    [enc setAccelerationStructure:bvh[1] atBufferIndex:1];
    for (int i = 0; i < 4; ++i)
      [enc setBuffer:buffers[i] offset:0 atIndex:i + 2];
    [enc setBytes:&state length:sizeof(state) atIndex:6];
    [enc setBuffer:destination offset:0 atIndex:7];
  }

  // Positive ray counts generate an independent field; zero and -1 generate ML inputs.
  void encode(id<MTLCommandBuffer> cmd, const Frame &state, id<MTLBuffer> destination, int samples,
              unsigned seed = 473u) const
  {
    auto enc = [cmd computeCommandEncoder];
    bind(enc, state, destination);
    if (samples > 0)
    {
      require(destination.length >= values * sizeof(float), "field buffer too small");
      auto p = metal.integrate;
      [enc setComputePipelineState:p];
      simd_uint2 settings = {unsigned(samples), seed};
      [enc setBytes:&settings length:sizeof(settings) atIndex:8];
      [enc dispatchThreadgroups:MTLSizeMake(points, 1, 1)
          threadsPerThreadgroup:MTLSizeMake(p.threadExecutionWidth, 1, 1)];
    }
    else
    {
      require(destination.length >= (samples == sparseInput ? 24 : 16) * points * 2,
              "input buffer too small");
      for (int i = 0; i < (samples == sparseInput ? 2 : 1); ++i)
      {
        [enc setComputePipelineState:i ? metal.sparse : metal.features];
        [enc dispatchThreads:MTLSizeMake(points, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
      }
    }
    [enc endEncoding];
  }
};
} // namespace room
