#pragma once
#include <alloy3d/lod.h>
#include <algorithm>
#include <array>
#include <vector>

namespace river_town
{
struct WalkPoint
{
  float       time;
  simd_float3 eye, target;
  float       doorTime;
};

// Preserve the endpoints, including a final fractional sample interval.
inline std::vector<WalkPoint> Resample(const std::vector<WalkPoint> &points, unsigned hz)
{
  if (points.size() < 2 || points.front().time != 0 || hz > 120 ||
      !std::isfinite(points.back().time) || points.back().time > 600)
    throw std::invalid_argument("invalid walk duration or frequency");
  for (size_t i = 1; i < points.size(); ++i)
    if (!(points[i].time > points[i - 1].time))
      throw std::invalid_argument("walk times must increase");
  if (!hz)
    return points;
  std::vector<WalkPoint> result;
  size_t                 end = 1;
  for (unsigned i = 0; float(i) / hz < points.back().time; ++i)
  {
    const float time = float(i) / hz;
    while (points[end].time < time)
      ++end;
    const auto &a = points[end - 1], &b = points[end];
    const float t = (time - a.time) / (b.time - a.time);
    result.push_back({time,
                      a.eye + (b.eye - a.eye) * t,
                      a.target + (b.target - a.target) * t,
                      a.doorTime + (b.doorTime - a.doorTime) * t});
  }
  result.push_back(points.back());
  return result;
}

// Trial thresholds for spindle, not a general policy for buildings.
// Start with a resident far model. A requested level replaces the current
// one only when all its components are available.
struct BuildingLod
{
  unsigned requested = 2, active = 2;
  void     select(float height, bool atEntrance, const std::array<bool, 3> &ready)
  {
    if (atEntrance || height >= 1.f)
      requested = 0;
    else if (requested != 0 || height < .85f)
    {
      if (height >= .30f)
        requested = 1;
      else if (height < .26f)
        requested = 2;
      else if (requested == 0)
        requested = 1;
    }
    if (ready[requested])
      active = requested;
    if (!ready[active])
      throw std::logic_error("current building LOD was evicted before handoff");
  }
};
} // namespace river_town
