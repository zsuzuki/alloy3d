#pragma once
#import <alloy3d/metal/model.h>
#include <array>
#include <vector>

struct cgltf_data;

namespace checker
{
// Intersection polygon, in model space after the node transforms. Each pair is
// ordered by (node, primitive, triangle), including pairs inside one primitive.
struct Overlap
{
  std::array<size_t, 2>    primitives, triangles;
  simd_float3              point, normal;
  double                   area, gap;
  bool                     contrast;
  std::vector<simd_float3> polygon;
  simd_float2              view() const;
};

struct OverlapGroup
{
  std::array<size_t, 2> nodes;
  std::vector<Overlap>  hits;
  double                area = 0, contrastArea = 0;
  size_t                contrastPairs = 0;
  simd_float2           view{};
  NSString             *label(MetalModel *model) const;
};

struct Overlaps
{
  std::vector<OverlapGroup> groups;
  size_t                    triangles = 0, skipped = 0, degenerate = 0, pairs = 0;
  size_t                    skinnedTriangles = 0;
  size_t                    exactGroups = 0, nearPairs = 0;
  double                    nearMM     = 0;
  NSString                 *nearStop   = nil;
  NSString                 *stopReason = nil;
  bool                      truncated() const { return stopReason != nil; }
  NSUInteger                clip = 0;
  float                     time = 0;
  NSDictionary *report(MetalModel *model, NSInteger selected, bool nearby = false) const;
  NSString     *summary(bool nearby = false) const;
};
Overlaps scanOverlaps(cgltf_data &data, NSString *file, MetalModel *model, size_t triangleCount,
                      double nearMM);
} // namespace checker
