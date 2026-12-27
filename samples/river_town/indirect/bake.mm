// Offline, one-bounce reference fields for the outfitter. Requires Metal ray tracing.
#import <Metal/Metal.h>
#include "shop.h"
#include <array>
#include <filesystem>
#include <fstream>
#include <vector>

namespace
{
using namespace shop;
using Path = std::filesystem::path;

void finish(id<MTLCommandBuffer> cmd)
{
  [cmd commit];
  [cmd waitUntilCompleted];
  if (cmd.status != MTLCommandBufferStatusCompleted)
    throw std::runtime_error(cmd.error.localizedDescription.UTF8String);
}

void bake(id<MTLDevice> device, const Path &library, const Path &scene, const Path &output,
          uint32_t samples)
{
  namespace fs = std::filesystem;
  if (fs::exists(output) || !samples || samples > 16384)
    throw std::invalid_argument("choose a new file and 1..16384 rays");
  std::ifstream in(scene, std::ios::binary);
  in.exceptions(std::ios::failbit | std::ios::badbit);
  uint32_t header[4];
  in.read(reinterpret_cast<char *>(header), sizeof(header));
  const size_t vertices = header[1], materials = header[2], pixels = header[3];
  if (header[0] != 0x31304947 || !vertices || vertices % 3 || !materials || !pixels ||
      sizeof(header) + vertices * 24 + materials * 16 + pixels * 8 != fs::file_size(scene))
    throw std::invalid_argument("expected scene.py output");
  auto allocate = [&](size_t size)
  {
    auto b = [device newBufferWithLength:size options:MTLResourceStorageModeShared];
    if (!b)
      throw std::bad_alloc();
    return b;
  };
  auto read = [&](size_t n)
  {
    auto b = allocate(n);
    in.read(static_cast<char *>(b.contents), n);
    return b;
  };
  auto triangles           = read(vertices * 24);
  auto atlas               = read(materials * 16);
  auto colors              = read(pixels * 8);
  auto geometry            = [MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
  geometry.vertexBuffer    = triangles;
  geometry.vertexStride    = 24;
  geometry.vertexFormat    = MTLAttributeFormatFloat3;
  geometry.triangleCount   = vertices / 3;
  geometry.opaque          = YES;
  auto desc                = [MTLPrimitiveAccelerationStructureDescriptor descriptor];
  desc.geometryDescriptors = @[ geometry ];
  auto sizes               = [device accelerationStructureSizesWithDescriptor:desc];
  auto structure = [device newAccelerationStructureWithSize:sizes.accelerationStructureSize];
  auto scratch   = allocate(sizes.buildScratchBufferSize);
  auto queue     = [device newCommandQueue];
  auto build     = [queue commandBuffer];
  auto encoder   = [build accelerationStructureCommandEncoder];
  [encoder buildAccelerationStructure:structure
                           descriptor:desc
                        scratchBuffer:scratch
                  scratchBufferOffset:0];
  [encoder endEncoding];
  finish(build);
  NSError *error = nil;
  auto     lib = [device newLibraryWithURL:[NSURL fileURLWithPath:@(library.c_str())] error:&error];
  if (!lib)
    throw std::runtime_error(error.localizedDescription.UTF8String);
  auto pipeline = [&](NSString *name)
  {
    NSError *err   = nil;
    auto     state = [device newComputePipelineStateWithFunction:[lib newFunctionWithName:name]
                                                           error:&err];
    if (!state)
      throw std::runtime_error(err.localizedDescription.UTF8String);
    return state;
  };
  auto gather = pipeline(@"gather"), relight = pipeline(@"relight");
  auto directions = allocate(samples * sizeof(simd_float3));
  auto rays       = static_cast<simd_float3 *>(directions.contents);
  for (unsigned i = 0; i < samples; ++i)
  {
    float y = 1.f - 2.f * (i + .5f) / samples;
    // Rotate the much denser validation sequence so it does not reuse training rays.
    float a = i * 2.399963229728653f + (samples > 4096 ? .739f : 0.f);
    float r = std::sqrt(1.f - y * y);
    rays[i] = {r * std::cos(a), y, r * std::sin(a)};
  }
  struct Sun
  {
    simd_float3 toSun, rgb;
  };
  std::array<Sun, last + 1> suns;
  for (unsigned t = 0; t <= last; ++t)
  {
    auto s  = sun(float(t) / last);
    suns[t] = {-simd_normalize(s.direction), s.color * s.diffuse};
  }
  constexpr size_t batch = 512;
  static_assert(count % batch == 0);
  auto sunlight = [device newBufferWithBytes:suns.data()
                                      length:sizeof(suns)
                                     options:MTLResourceStorageModeShared];
  auto hits     = allocate(batch * samples * 48);
  auto results  = allocate(batch * suns.size() * 6 * sizeof(float));
  // Batches keep memory and per-command GPU work bounded. Reorder to [time, z, y, x, 6].
  std::vector<float> fields(size_t(count) * suns.size() * 6);
  double             gpu = 0;
  for (unsigned p = 0; p < count; p += batch)
    @autoreleasepool
    {
      auto cmd = [queue commandBuffer];
      auto c   = [cmd computeCommandEncoder];
      [c setAccelerationStructure:structure atBufferIndex:0];
      [c setBuffer:triangles offset:0 atIndex:1];
      [c setBuffer:atlas offset:0 atIndex:2];
      [c setBuffer:colors offset:0 atIndex:3];
      [c setBuffer:directions offset:0 atIndex:4];
      [c setBuffer:hits offset:0 atIndex:5];
      struct
      {
        simd_uint4  size;
        simd_float3 origin, step;
      } volume{simd_make_uint4(grid.size, p), grid.origin, grid.extent / simd_float(grid.size)};
      [c setComputePipelineState:gather];
      [c setBytes:&volume length:sizeof(volume) atIndex:6];
      [c dispatchThreads:MTLSizeMake(samples, batch, 1)
          threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
      [c memoryBarrierWithScope:MTLBarrierScopeBuffers];
      [c setComputePipelineState:relight];
      [c setBytes:&samples length:sizeof(samples) atIndex:6];
      [c setBuffer:sunlight offset:0 atIndex:7];
      [c setBuffer:results offset:0 atIndex:8];
      [c dispatchThreadgroups:MTLSizeMake(batch, suns.size(), 1)
          threadsPerThreadgroup:MTLSizeMake(relight.threadExecutionWidth, 1, 1)];
      [c endEncoding];
      finish(cmd);
      gpu += cmd.GPUEndTime - cmd.GPUStartTime;
      auto values = static_cast<const float *>(results.contents);
      for (size_t t = 0; t < suns.size(); ++t)
        std::copy_n(values + t * batch * 6, batch * 6, fields.data() + (t * count + p) * 6);
      if (p % (12 * batch) == 0)
        fprintf(stderr, "%u / %u probes, GPU %.2f s\n", unsigned(p + batch), count, gpu);
    }
  float maxEnergy = 0;
  for (size_t i = 0; i < fields.size(); ++i)
  {
    float x = fields[i];
    if (!std::isfinite(x) || std::abs(x) > 1 || (i % 6 < 3 && x < 0))
      throw std::runtime_error("invalid radiance");
    if (i % 6 < 3)
      maxEnergy = std::max(maxEnergy, x);
  }
  if (maxEnergy <= .01f)
    throw std::runtime_error("no reflected light");
  std::ofstream out(output, std::ios::binary);
  out.exceptions(std::ios::badbit | std::ios::failbit);
  out.write(reinterpret_cast<const char *>(fields.data()), fields.size() * sizeof(float));
  out.close();
  printf("%s, %zu triangles, %u rays, %zu sun positions, %.3f s GPU, peak %.5f\n",
         device.name.UTF8String,
         vertices / 3,
         samples,
         suns.size(),
         gpu,
         maxEnergy);
}
} // namespace

int main(int argc, char **argv)
{
  if (argc != 5)
    return 2;
  @autoreleasepool
  {
    auto d = MTLCreateSystemDefaultDevice();
    if (!d.supportsRaytracing)
      return 77;
    try
    {
      bake(d, argv[1], argv[2], argv[3], std::stoul(argv[4]));
    }
    catch (const std::exception &e)
    {
      fprintf(stderr, "%s\n", e.what());
      return 1;
    }
  }
}
