#pragma once
#include "building_lod.h"

namespace river_town
{
// Synthetic copies of the six building placements only. Column zero faces
// the camera. All sizes contain the same two central rows at z = +/-20.
inline simd_float3 GridOffset(size_t cell, unsigned side)
{
  if (!side)
    return {};
  return {48.f * (cell % side), 0, 40.f * (float(cell / side) - (side - 1) * .5f)};
}

// The camera stays west of every building. This avoids conflating the
// eye-plane LOD fallback with the cost of approaching the nearest row.
inline std::vector<WalkPoint> GridWalk()
{
  const simd_float3 start{-150, 65, -31}, end{-150, 65, 9};
  const simd_float3 nearA{-10, 2, 9}, nearB{-10, 2, -31};
  auto point = [](float time, simd_float3 eye) { return WalkPoint{time, eye, {50, 4, eye.z}, 0}; };
  // Include the exact turns in both the short readback and the timed replay.
  std::vector<WalkPoint> points;
  auto                   leg = [&](unsigned steps, simd_float3 a, simd_float3 b)
  {
    for (unsigned i = 0; i < steps; ++i)
      points.push_back(point(.5f * points.size(), a + (b - a) * (float(i) / steps)));
  };
  leg(6, start, end);
  leg(4, end, nearA);
  leg(6, nearA, nearB);
  leg(4, nearB, start);
  points.push_back(point(10, start));
  return points;
}
} // namespace river_town
