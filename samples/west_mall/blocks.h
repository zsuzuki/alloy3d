#pragma once
#include "scene.h"
#include "shader_def.h"
#include <unordered_map>

namespace west_mall
{
// The scene submits each scenery model once, with identity placement. The
// current node transform is still required for the elevator and moving doors.
struct Blocks final : metal::IndexRangeSelector
{
  static constexpr size_t                                Indices = 2048 * 3;
  std::unordered_map<ModelPart *, std::vector<Bounds3D>> parts;
  std::vector<NSRange>                                   visible;
  size_t                                                 blockCount = 0, narrow = 0, wide = 0;
  size_t                                                 before = 0, after = 0;

  template <class Index> void prepare(ModelPart *part, const Index *indices)
  {
    const auto count    = part.indexCount;
    const auto vertices = static_cast<const RigidVertex3D *>(part.vertexBuffer.contents);
    const auto size     = part.vertexBuffer.length / sizeof(*vertices);
    Check(indices && vertices && count <= part.indexBuffer.length / sizeof(Index), "invalid mesh");
    auto &boxes = parts[part];
    boxes.resize((count + Indices - 1) / Indices);
    for (size_t i = 0; i < count; i += Indices)
    {
      auto &box = boxes[i / Indices];
      for (size_t j = i, end = std::min<size_t>(count, i + Indices); j < end; ++j)
      {
        auto index = indices[j];
        Check(index < size, "invalid mesh index");
        const auto        p = vertices[index].position;
        const simd_float3 xyz{p[0], p[1], p[2]};
        box.min = simd_min(box.min, xyz);
        box.max = simd_max(box.max, xyz);
      }
      // Allow for local vs. world-space arithmetic near the clip planes.
      box.min -= .001f;
      box.max += .001f;
    }
    blockCount += boxes.size();
    visible.reserve(std::max(visible.capacity(), boxes.size()));
  }

  void build(const Scene &scene)
  {
    for (auto &item : scene.scenery)
    {
      if (item.model.animationCount)
        continue;
      for (ModelPart *part in item.model.parts)
      {
        simd_float4x4 transform;
        if (part.indexCount <= Indices || part.alphaMode || part.hardwareCullParity != 1 ||
            part.rigidVertexStride != sizeof(RigidVertex3D) ||
            part.vertexBuffer.storageMode != MTLStorageModeShared ||
            part.indexBuffer.storageMode != MTLStorageModeShared ||
            ![part getRigidTransform:&transform])
          continue;
        if (part.indexType == MTLIndexTypeUInt16)
        {
          prepare(part, static_cast<const uint16_t *>(part.indexBuffer.contents));
          ++narrow;
        }
        else if (part.indexType == MTLIndexTypeUInt32)
        {
          prepare(part, static_cast<const uint32_t *>(part.indexBuffer.contents));
          ++wide;
        }
      }
    }
    Check(blockCount > 0, "no large parts to test");
  }

  bool select(ModelPart *part, const Frustum3D &frustum, std::span<const NSRange> &out) override
  {
    const auto    it = parts.find(part);
    simd_float4x4 node;
    if (it == parts.end() || ![part getRigidTransform:&node])
      return false;
    const auto count = part.indexCount;
    before += count / 3;
    visible.clear();
    size_t start = 0;
    for (auto &box : it->second)
    {
      if (frustum.intersects(box, node))
      {
        const size_t length = std::min<size_t>(Indices, count - start);
        if (!visible.empty() && NSMaxRange(visible.back()) == start)
          visible.back().length += length;
        else
          visible.push_back(NSMakeRange(start, length));
        after += length / 3;
      }
      start += Indices;
    }
    if (visible.size() == 1 && visible[0].length == count)
      return false;
    out = visible;
    return true;
  }
};
} // namespace west_mall
