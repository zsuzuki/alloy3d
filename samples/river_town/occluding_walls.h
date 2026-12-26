#pragma once
#include "occlusion.h"
#include "shader_def.h"
#import <alloy3d/metal/model.h>
#include <vector>

namespace river_town
{
// Use the active rigid GLB's own opaque faces. Skip unsupported layouts and
// small details. The depth test also rejects folded or back-facing pairs.
inline void AppendWalls(std::vector<Wall> &walls, MetalModel *model, simd_float4x4 placement)
{
  if (!model || [model animationCount])
    return;
  for (ModelPart *part in model.parts)
  {
    simd_float4x4 node;
    if (part.alphaMode || part.hardwareCullParity != 1 ||
        part.rigidVertexStride != sizeof(RigidVertex3D) || part.indexType != MTLIndexTypeUInt16 ||
        part.vertexBuffer.storageMode != MTLStorageModeShared ||
        part.indexBuffer.storageMode != MTLStorageModeShared || ![part getRigidTransform:&node])
      continue;
    const auto   matrix   = simd_mul(placement, node);
    const auto   vertices = static_cast<const RigidVertex3D *>(part.vertexBuffer.contents);
    const auto   indices  = static_cast<const uint16_t *>(part.indexBuffer.contents);
    const size_t count    = part.vertexBuffer.length / sizeof(RigidVertex3D);
    const size_t length   = part.indexCount;
    if (!vertices || !indices || length > part.indexBuffer.length / sizeof(uint16_t))
      continue;
    auto point = [&](uint16_t index) -> simd_float3
    {
      const auto p = vertices[index].position;
      return simd_mul(matrix, simd_float4{p[0], p[1], p[2], 1}).xyz;
    };
    const bool both = part.doubleSided;
    for (size_t i = 0; i + 5 < length; i += 3)
    {
      const auto v = indices + i;
      if (v[0] != v[3] || v[2] != v[4] || std::max({v[0], v[1], v[2], v[5]}) >= count)
        continue;
      const auto a = point(v[0]), b = point(v[1]), c = point(v[2]);
      if (simd_length_squared(simd_cross(b - a, c - a)) < 4) // First triangle under 1 m².
        continue;
      walls.push_back({{a, b, c, point(v[5])}, both});
      i += 3;
    }
  }
}
} // namespace river_town
