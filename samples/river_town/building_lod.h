#pragma once
#include <alloy3d/lod.h>
#include <alloy3d/streaming_cache.h>
#include <algorithm>
#include <array>
#include <bitset>
#include <cstdint>
#include <string_view>
#include <vector>

namespace river_town
{
enum class VisitArea
{
  Street,
  Entrance,
  Inside,
  Exit,
  Bank
};
inline bool NeedsInterior(VisitArea area)
{
  return area == VisitArea::Entrance || area == VisitArea::Inside || area == VisitArea::Exit;
}

struct WalkPoint
{
  float       time;
  simd_float3 eye, target;
  float       doorTime;
  VisitArea   area  = VisitArea::Street;
  unsigned    visit = 0;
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

// Spindle only. Keys are in streaming priority order, independent of draw order.
struct BuildingLod
{
  enum Part : uint32_t
  {
    Equipment,
    Far,
    Shell,
    Visible,
    Interior,
    Count
  };
  using Parts = std::bitset<Count>;
  static constexpr std::array<std::string_view, Count> files{
      "equipment.glb", "far.glb", "shell.glb", "visible.glb", "interior.glb"};
  static Parts parts(unsigned level)
  {
    Parts result;
    result.set(Equipment);
    if (level == 2)
      return result.set(Far);
    return result.set(Shell).set(Visible).set(Interior, level == 0);
  }

  unsigned requested = 2, active = 2;
  // Hysteresis follows the camera even while a previous request is pending.
  void request(float height, bool atEntrance)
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
  }

  // The next cache update drops obsolete parts after handoff. The renderer
  // must separately retain resources used by frames still in flight.
  Parts desired() const { return parts(active) | parts(requested); }

  // Prime the initial far level before the first request/handoff pair.
  template <class T> Parts updateCache(alloy3d::StreamingCache<T> &cache) const
  {
    const auto                  wanted = desired();
    std::array<uint32_t, Count> keys;
    size_t                      count = 0;
    for (uint32_t key = 0; key < Count; ++key)
      if (wanted[key])
        keys[count++] = key;
    cache.Update({keys.data(), count}, 1);
    Parts ready;
    for (const auto &[key, part] : cache.Residents())
      ready.set(key);
    return ready;
  }

  void handoff(Parts ready)
  {
    if ((parts(active) & ~ready).any())
      throw std::logic_error("current building LOD was evicted before handoff");
    if ((parts(requested) & ~ready).none())
      active = requested;
  }
};

// Deterministic replay only. The far exterior and equipment are ready at startup.
// Complete one missing part every delay frames, cancelling obsolete requests.
struct DelayedParts
{
  BuildingLod::Parts ready   = BuildingLod::parts(2);
  size_t             loading = BuildingLod::Count, due = 0;

  void update(BuildingLod &lod, size_t frame, unsigned delay)
  {
    const auto wanted = lod.desired();
    ready &= wanted;
    if (loading != BuildingLod::Count && !wanted[loading])
      loading = BuildingLod::Count;
    if (loading != BuildingLod::Count && frame >= due)
    {
      ready.set(loading);
      loading = BuildingLod::Count;
    }
    if (loading == BuildingLod::Count)
      for (size_t key = 0; key < BuildingLod::Count; ++key)
        if (wanted[key] && !ready[key])
        {
          loading = key;
          due     = frame + delay;
          break;
        }
    lod.handoff(ready);
    ready &= lod.desired();
  }
};
} // namespace river_town
