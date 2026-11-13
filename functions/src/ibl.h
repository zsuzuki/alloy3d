#pragma once
#import <Metal/Metal.h>
#include <cmath>
#include <cstring>
#include <memory>
#include <stdexcept>
#include <vector>
// Versioned linear float32 offline payload, uploaded once as
// RGBA16Float/RG16Float.
struct IBLTextures {
  id<MTLTexture> specular = nil, diffuse = nil, brdf = nil;
  uint32_t mipCount = 1;
  ~IBLTextures() {
    [specular release];
    [diffuse release];
    [brdf release];
  }
  static std::shared_ptr<IBLTextures> Load(id<MTLDevice> device,
                                           NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data || data.length < 24)
      throw std::invalid_argument("Alloy3D IBL file missing/truncated");
    uint32_t h[6];
    std::memcpy(h, data.bytes, 24);
    auto power = [](uint32_t n) { return n && !(n & (n - 1)); };
    uint32_t levels = 1;
    for (uint32_t s = h[2]; s > 1; s >>= 1)
      ++levels;
    if (h[0] != 0x314c4249 || h[1] != 1 || !power(h[2]) || h[2] > 256 ||
        h[3] != levels || !power(h[4]) || h[4] > 64 || !power(h[5]) ||
        h[5] > 256)
      throw std::invalid_argument("Alloy3D invalid IBL header");
    size_t floats = 6ull * h[4] * h[4] * 4 + size_t(h[5]) * h[5] * 2;
    for (uint32_t s = h[2]; s; s >>= 1)
      floats += 6ull * s * s * 4;
    if (data.length != 24 + floats * 4)
      throw std::invalid_argument("Alloy3D IBL payload size mismatch");
    std::vector<float> source(floats);
    std::memcpy(source.data(), (const char *)data.bytes + 24, floats * 4);
    for (float v : source)
      if (!std::isfinite(v) || v < 0 || v > 65504)
        throw std::invalid_argument("Alloy3D invalid IBL radiance");
    std::vector<__fp16> halfs;
    halfs.reserve(floats);
    for (float v : source)
      halfs.push_back(v);
    auto result = std::make_shared<IBLTextures>();
    result->mipCount = h[3];
    auto cube = [&](uint32_t s, uint32_t m) {
      auto d = [MTLTextureDescriptor
          textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                          size:s
                                     mipmapped:m > 1];
      d.mipmapLevelCount = m;
      d.storageMode = MTLStorageModeShared;
      d.usage = MTLTextureUsageShaderRead;
      return [device newTextureWithDescriptor:d];
    };
    result->specular = cube(h[2], h[3]);
    result->diffuse = cube(h[4], 1);
    auto desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                     width:h[5]
                                    height:h[5]
                                 mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead;
    result->brdf = [device newTextureWithDescriptor:desc];
    if (!result->specular || !result->diffuse || !result->brdf)
      throw std::runtime_error("Alloy3D IBL GPU allocation failed");
    size_t cursor = 0;
    for (uint32_t m = 0; m < h[3]; ++m) {
      uint32_t s = h[2] >> m;
      for (int f = 0; f < 6; ++f) {
        [result->specular replaceRegion:MTLRegionMake2D(0, 0, s, s)
                            mipmapLevel:m
                                  slice:f
                              withBytes:halfs.data() + cursor
                            bytesPerRow:s * 8
                          bytesPerImage:s * s * 8];
        cursor += size_t(s) * s * 4;
      }
    }
    for (int f = 0; f < 6; ++f) {
      uint32_t s = h[4];
      [result->diffuse replaceRegion:MTLRegionMake2D(0, 0, s, s)
                         mipmapLevel:0
                               slice:f
                           withBytes:halfs.data() + cursor
                         bytesPerRow:s * 8
                       bytesPerImage:s * s * 8];
      cursor += size_t(s) * s * 4;
    }
    [result->brdf replaceRegion:MTLRegionMake2D(0, 0, h[5], h[5])
                    mipmapLevel:0
                      withBytes:halfs.data() + cursor
                    bytesPerRow:h[5] * 4];
    return result;
  }
};
