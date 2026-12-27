#pragma once
#include <alloy3d/lod.h>
#include <alloy3d/streaming_cache.h>
#include <alloy3d/visibility.h>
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
  Bank,
  Approach,
  Overview,
  Flight,
  Sweep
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
  size_t      shop  = 0; // Index into Shops on multi-building visits.
  size_t      cell  = 0;
};

// Repeatable far-range camera path for the v1 block. Approach the first
// walk.json view from the west bank and return, using automatic LOD.
inline std::vector<WalkPoint> BankWalk()
{
  std::vector<WalkPoint> points;
  for (int i = 0; i <= 26; ++i)
  {
    const float x = -40.f + .5f * std::min(i, 26 - i);
    points.push_back({.5f * i / 1.55f, {x, 1.755f, 0}, {5, 3, -6}, 0});
  }
  return points;
}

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

// Component types are in streaming priority order, independent of draw order.
struct BuildingLod
{
  static constexpr unsigned distant = 3;
  enum Part : uint32_t
  {
    Equipment,
    Far,
    Shell,
    Visible,
    Interior,
    Distant,
    Count
  };
  using Parts = std::bitset<Count>;
  static constexpr std::array<std::string_view, Count> files{
      "equipment.glb", "far.glb", "shell.glb", "visible.glb", "interior.glb", "distant.glb"};
  static Parts parts(unsigned level)
  {
    Parts result;
    if (level == distant)
      return result.set(Far);
    result.set(Equipment);
    if (level == 2)
      return result.set(Far);
    return result.set(Shell).set(Visible).set(Interior, level == 0);
  }

  unsigned requested = 2, active = 2;
  bool     staticExterior = false;
  Parts    required(unsigned level) const
  {
    return staticExterior && level == distant ? Parts{}.set(Distant) : parts(level);
  }
  // Hysteresis follows the camera even while a previous request is pending.
  void request(float height, bool preferDetail, float distanceSquared = 0,
               bool deferEquipment = false)
  {
    const auto previous = requested;
    if (requested == distant)
      requested = 2;
    if (preferDetail || height >= 1.f)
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
    // The distance cap can only reduce detail. Use the previous request,
    // not the worker-dependent displayed level, for both hysteresis bands.
    const float middle = previous >= 2 ? 44.f : 50.f;
    const float detail = previous == 0 ? 22.f : 16.f;
    if (distanceSquared > middle * middle)
      requested = 2;
    else if (requested == 0 && distanceSquared > detail * detail)
      requested = 1;
    // Start restoring equipment well before the middle-distance exterior.
    const float restore = previous == distant ? 90.f : 110.f;
    if (deferEquipment && distanceSquared > restore * restore)
      requested = distant;
  }

  // The next cache update drops obsolete parts after handoff. The renderer
  // must separately retain resources used by frames still in flight.
  Parts desired() const { return required(active) | required(requested); }

  void handoff(Parts ready, bool atDoor = false)
  {
    if ((required(active) & ~ready).any())
      throw std::logic_error("current building LOD was evicted before handoff");
    if ((required(requested) & ~ready).none())
      active = requested;
    // A fast arrival can skip levels 2 and 1. The complete level 1 is a
    // subset of level 0 and permits door control even if the floor is missing.
    else if (atDoor && active == distant && requested == 0 && (required(1) & ~ready).none())
      active = 1;
  }
};

inline float DistanceSquared(simd_float3 point, const alloy3d::Bounds3D &bounds)
{
  return simd_distance_squared(point, simd_clamp(point, bounds.min, bounds.max));
}

// Only order missing parts. Offscreen buildings still cast shadows and keep
// their current representation until the requested one is complete.
using LoadPriority = std::pair<unsigned, float>;
struct BuildingView
{
  alloy3d::Frustum3D frustum;
  simd_float3        eye, predicted, lookahead;

  BuildingView(const alloy3d::CameraData &camera, const WalkPoint &now, const WalkPoint &previous)
      : frustum(camera), eye(now.eye), predicted(eye), lookahead(eye)
  {
    const auto  delta = eye - previous.eye;
    const float dt    = now.time - previous.time;
    if (dt > 0 && simd_length_squared(delta) > 0)
    {
      const float distance = simd_length(delta);
      predicted += delta * std::min(.2f / dt, 12.f / distance);
      lookahead += delta * std::min(.5f / dt, 40.f / distance);
    }
  }

  bool prefetchFar(const alloy3d::Bounds3D &bounds) const
  {
    return DistanceSquared(lookahead, bounds) <= 90.f * 90.f &&
           DistanceSquared(eye, bounds) > 90.f * 90.f;
  }

  LoadPriority priority(const alloy3d::Bounds3D &bounds, bool entrance) const
  {
    const float next        = DistanceSquared(predicted, bounds);
    const bool  approaching = next < 9 * 9 && next < DistanceSquared(eye, bounds);
    return {entrance ? 0u : (frustum.intersects(bounds) || approaching ? 1u : 2u), next};
  }
};

// Estimate headroom before polling the worker. Never wait for results, and
// allow one completion even after a slow frame so an entrance cannot starve.
struct IntegrationBudget
{
  static constexpr double targetMs       = 1000. / 120;
  double                  previousTailMs = targetMs, gpuMs = 0, extraMs = .5;

  size_t limit(double elapsedMs) const
  {
    const double slack = targetMs - 1. - std::max(elapsedMs + previousTailMs, gpuMs);
    size_t       count = 1;
    while (count < 4 && count * extraMs <= slack)
      ++count;
    return count;
  }

  void record(double tailMs, double streamMs, size_t loaded)
  {
    previousTailMs = tailMs;
    // Include tracking and rebuilding in the estimate. Let spikes decay.
    extraMs = std::max(.5, extraMs * .9);
    if (loaded)
      extraMs = std::max(extraMs, streamMs / loaded);
  }
};

// Collect every placement before updating the shared cache. A second Update
// for a different building would cancel the first building's requests.
class BuildingRequests
{
  using Lod = BuildingLod;
  std::vector<Lod::Parts> wanted_, ready_;
  std::vector<uint32_t>   keys_;
  std::vector<LoadPriority> priorities_;
  std::vector<uint32_t>     ranked_;

public:
  explicit BuildingRequests(size_t assets)
  {
    if (!assets || assets > UINT32_MAX / Lod::Count)
      throw std::invalid_argument("invalid building asset count");
    wanted_.resize(assets);
    ready_.resize(assets);
    keys_.reserve(assets * Lod::Count);
    priorities_.resize(assets * Lod::Count, {3, 0});
  }

  static uint32_t key(size_t asset, Lod::Part part) { return uint32_t(asset * Lod::Count + part); }
  void            keepEquipment(size_t asset) { wanted_.at(asset).set(Lod::Equipment); }
  void            include(size_t asset, const Lod &lod, LoadPriority priority = {3, 0})
  {
    wanted_.at(asset) |= lod.desired();
    if (priority.first >= 3)
      return;
    const auto missing = lod.required(lod.requested) & ~ready_.at(asset);
    for (unsigned part = 0; part < Lod::Count; ++part)
      if (missing[part])
      {
        const auto k    = key(asset, Lod::Part(part));
        auto      &best = priorities_[k];
        if (best.first == 3)
          ranked_.push_back(k);
        best = std::min(best, priority);
      }
  }
  Lod::Parts      ready(size_t asset) const { return ready_.at(asset); }
  size_t          count() const { return keys_.size(); }

  template <class T> void updateCache(alloy3d::StreamingCache<T> &cache, size_t limit = 1)
  {
    keys_.clear();
    // A shared key inherits the best priority only from placements that
    // need that part. A visible facade must not promote a distant interior.
    std::sort(
        ranked_.begin(),
        ranked_.end(),
        [&](auto a, auto b)
        { return priorities_[a] == priorities_[b] ? a < b : priorities_[a] < priorities_[b]; });
    keys_.insert(keys_.end(), ranked_.begin(), ranked_.end());
    for (uint32_t part = 0; part < Lod::Count; ++part)
      for (size_t asset = 0; asset < wanted_.size(); ++asset)
        if (wanted_[asset][part] && priorities_[key(asset, Lod::Part(part))].first == 3)
          keys_.push_back(key(asset, Lod::Part(part)));
    for (auto k : ranked_)
      priorities_[k] = {3, 0};
    ranked_.clear();
    cache.Update(keys_, limit);
    std::ranges::fill(wanted_, Lod::Parts{});
    std::ranges::fill(ready_, Lod::Parts{});
    for (const auto &[k, model] : cache.Residents())
      ready_.at(k / Lod::Count).set(k % Lod::Count);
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
