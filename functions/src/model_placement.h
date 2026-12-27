#pragma once
#include <cmath>
#include <simd/simd.h>

namespace alloy3d::metal
{
inline void BuildEulerBasis(simd_float3 rotation, simd_float3 &axisX, simd_float3 &axisY,
                            simd_float3 &axisZ)
{
  float cx = std::cos(rotation.x);
  float sx = std::sin(rotation.x);
  float cy = std::cos(rotation.y);
  float sy = std::sin(rotation.y);
  float cz = std::cos(rotation.z);
  float sz = std::sin(rotation.z);

  axisX = simd_make_float3(cy * cz, sx * sy * cz + cx * sz, -cx * sy * cz + sx * sz);
  axisY = simd_make_float3(-cy * sz, -sx * sy * sz + cx * cz, cx * sy * sz + sx * cz);
  axisZ = simd_make_float3(sy, -sx * cy, cx * cy);
}

inline simd_float4x4 BuildModelMatrix(simd_float3 position, simd_float3 rotation, simd_float3 scale)
{
  simd_float3 axisX;
  simd_float3 axisY;
  simd_float3 axisZ;
  BuildEulerBasis(rotation, axisX, axisY, axisZ);

  return simd_matrix(simd_make_float4(axisX * scale.x, 0.0f),
                     simd_make_float4(axisY * scale.y, 0.0f),
                     simd_make_float4(axisZ * scale.z, 0.0f),
                     simd_make_float4(position.x, position.y, position.z, 1.0f));
}

} // namespace alloy3d::metal
