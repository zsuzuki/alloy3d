#pragma once
#include <simd/simd.h>
#include <cstdint>
namespace alloy3d {
// One linear R8 visibility tile for ground receivers, world X/Z coordinates.
// Rows run from minZ to maxZ; 0 blocks sunlight, 255 admits sunlight.
struct SunlightMask3D {
 bool enabled = false;
 uint32_t width = 0, height = 0;
 simd_float4 rect = {0,0,1,1}; // minX, minZ, sizeX, sizeZ in metres
 simd_float3 bakedDirection = {.55f,-1.f,-.38f}; // direction light travels
 simd_float2 dynamicCenter = {0,0};
 float dynamicInner = 32, dynamicOuter = 44;
 float edgeFade = 8;
};
}
