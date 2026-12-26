#pragma once
#include "shader_def.h"
#import <alloy3d/metal/model.h>
#include <algorithm>
#include <cmath>
#include <memory>
#include <vector>

namespace river_town
{
// Input is the resident static far exterior of each placement in town order.
// River Town v1 has translation and yaw only, no skinned or scaled buildings.
struct Exterior
{
  MetalModel *model;
  simd_float3 position;
  float       yaw;
};

namespace detail
{
inline bool SameSurface(ModelPart *a, ModelPart *b)
{
  return a.alphaMode == 0 && b.alphaMode == 0 && [a materialName] == [b materialName] &&
         a.texture == b.texture && simd_equal(a.baseColor, b.baseColor) &&
         a.doubleSided == b.doubleSided && a.unlit == b.unlit && a.roughness == b.roughness &&
         a.metallic == b.metallic && simd_equal(a.emissive, b.emissive);
}

struct Surface
{
  ModelPart                 *material;
  std::vector<RigidVertex3D> vertices;
  std::vector<uint16_t>      indices;

  bool append(ModelPart *part, const Exterior &placement)
  {
    const size_t base  = vertices.size();
    const size_t count = part.vertexBuffer.length / sizeof(RigidVertex3D);
    if (!count || count > UINT16_MAX - base || !part.indexCount ||
        part.indexCount > part.indexBuffer.length / sizeof(uint16_t))
      return false;
    auto src = static_cast<const RigidVertex3D *>(part.vertexBuffer.contents);
    auto idx = static_cast<const uint16_t *>(part.indexBuffer.contents);
    if (!src || !idx)
      return false;
    const float c = std::cos(placement.yaw), s = std::sin(placement.yaw);
    auto        rotate = [&](float *v, simd_float3 offset)
    {
      const float x = v[0], z = v[2];
      v[0] = c * x + s * z + offset.x;
      v[1] += offset.y;
      v[2] = c * z - s * x + offset.z;
    };
    vertices.insert(vertices.end(), src, src + count);
    for (size_t i = base; i < vertices.size(); ++i)
    {
      rotate(vertices[i].position, placement.position);
      rotate(vertices[i].normal, {});
    }
    for (size_t i = 0; i < part.indexCount; ++i)
    {
      if (idx[i] >= count)
        return false;
      indices.push_back(uint16_t(base + idx[i]));
    }
    return true;
  }
};
} // namespace detail

// Assemble once, before the first frame. A partial block must never replace
// the individual exteriors. Glass retains a separate sort center per placement.
inline std::shared_ptr<MetalModel> BuildBlock(std::span<const Exterior> exteriors)
{
  std::vector<detail::Surface> surfaces;
  for (const auto &p : exteriors)
  {
    auto model = p.model;
    if (!model.loaded || model.textureLoadFailed || !model.parts.count || [model animationCount] ||
        ![model lights].empty())
      return {};
    for (ModelPart *part in model.parts)
    {
      if (part.rigidVertexStride != sizeof(RigidVertex3D) || !part.hasIdentityTransform ||
          part.indexType != MTLIndexTypeUInt16 || part.normalTexture || part.roughnessTexture ||
          part.occlusionTexture || part.emissiveTexture)
        return {};
      auto  it    = std::ranges::find_if(surfaces,
                                         [&](const auto &surface)
                                         { return detail::SameSurface(surface.material, part); });
      auto &group = it == surfaces.end() ? surfaces.emplace_back(part) : *it;
      if (!group.append(part, p))
        return {};
    }
  }
  std::vector<alloy3d::metal::StaticMesh> meshes;
  for (const auto &s : surfaces)
    meshes.push_back({s.material, s.vertices, s.indices});
  return {[MetalModel newStaticModel:meshes], [](MetalModel *m) { [m release]; }};
}
} // namespace river_town
