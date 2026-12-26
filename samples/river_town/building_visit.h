#pragma once
#include "building_lod.h"
#include <numbers>

namespace river_town
{
// Markers belong to spindle's authored walk, not to a general collision system.
struct VisitMarkers
{
  size_t origin = 0, half = 0, open = 0, exit = 0;
};

// Keep the exact threshold samples even when they fall between camera samples.
// Two trips through the store, plus a retreat and return with each half-open pose.
// time remains the source camera time, not a clock for advancing equipment.
inline std::vector<WalkPoint> VisitWalk(const std::vector<WalkPoint> &source, VisitMarkers markers,
                                        float duration, unsigned hz)
{
  auto path                       = Resample(source, hz);
  auto [origin, half, open, exit] = markers;
  if (!(origin && origin < half && half < open && open + 1 < exit && exit < source.size() - 1) ||
      source[origin].doorTime != 0 || std::abs(source[half].doorTime - duration * .5f) > 1e-5f ||
      source[open].doorTime < duration - .0011f ||
      simd_distance(source[origin].eye, source[exit].eye) > .001f)
    throw std::invalid_argument("invalid spindle visit markers");
  for (size_t i = origin; i <= open; ++i)
    if (simd_distance(source[origin].eye, source[i].eye) > .001f)
      throw std::invalid_argument("camera moved while opening the door");
  for (size_t i = open; i <= exit; ++i)
    if (source[i].doorTime != source[open].doorTime)
      throw std::invalid_argument("door not open during passage");

  for (auto index : {&origin, &half, &open, &exit})
  {
    const auto &p  = source[*index];
    auto        it = std::ranges::lower_bound(path, p.time, {}, &WalkPoint::time);
    if (it == path.end() || it->time != p.time)
      it = path.insert(it, p);
    else
      *it = p;
    *index = size_t(it - path.begin());
  }

  std::vector<WalkPoint> result;
  auto add = [&](size_t i, unsigned visit, float door, VisitArea area = VisitArea::Street)
  {
    auto p     = path[i];
    p.visit    = visit;
    p.area     = area;
    p.doorTime = door;
    result.push_back(p);
  };
  const float midway = path[half].doorTime, opened = path[open].doorTime;
  auto        retreat = [&](unsigned visit)
  {
    for (size_t i = origin; i > 0; --i)
      add(i, visit, midway);
    add(0, visit, midway, VisitArea::Bank);
    for (size_t i = 1; i <= origin; ++i)
      add(i, visit, midway);
  };
  for (unsigned visit : {1u, 2u})
  {
    for (size_t i = 0; i < open; ++i)
    {
      add(i, visit, visit == 1 ? path[i].doorTime : opened);
      if (visit == 1 && i == half)
        retreat(visit);
    }
    add(open, visit, opened, VisitArea::Entrance);
    for (size_t i = open + 1; i < exit; ++i)
      add(i, visit, opened, VisitArea::Inside);
    add(exit, visit, opened, VisitArea::Exit);
    if (visit == 1)
    {
      for (size_t i = exit + 1; i < path.size(); ++i)
        add(i, visit, opened, i + 1 == path.size() ? VisitArea::Bank : VisitArea::Street);
    }
    else
    {
      // Reverse the authored opening while stationary outside the doorway.
      for (size_t i = open; i > origin;)
      {
        --i;
        add(i, visit, path[i].doorTime);
        if (i == half)
          retreat(visit);
      }
      for (size_t i = exit + 1; i < path.size(); ++i)
        add(i, visit, 0, i + 1 == path.size() ? VisitArea::Bank : VisitArea::Street);
    }
  }
  return result;
}

// Fixed cameras for the v1 block, indexed independently of town.json order.
// At a new stop the previous door state is observed, never reset on arrival.
struct ShopStop
{
  std::string_view id;
  simd_float3      origin;
  float            yaw;
};
inline constexpr std::array<ShopStop, 3> Shops{{
    {"spindle", {5, 0, -11}, 0},
    {"baker", {-4, 0, -11}, 0},
    {"lane", {27, 0, -4}, -std::numbers::pi_v<float> / 2},
}};

inline std::vector<WalkPoint> ShopWalk(float duration, unsigned hz)
{
  if (!std::isfinite(duration) || std::abs(duration - .9f) > 1e-5f || hz > 120)
    throw std::invalid_argument("expected v1 shop door and walk frequency");
  constexpr float        hold = -1, half = .45f, open = .899f;
  constexpr simd_float3  bank{-40, 1.755f, 0}, view{5, 3, -6};
  std::vector<WalkPoint> path;
  for (unsigned visit : {1u, 2u})
  {
    size_t shop = 1;
    // Keep every waypoint, including the exact first and last sample of a
    // crossing. Interpolated points leaving the store still require its floor.
    auto move = [&](simd_float3 eye,
                    simd_float3 target,
                    VisitArea   area = VisitArea::Street,
                    float       from = hold,
                    float       to   = hold)
    {
      WalkPoint p{0, eye, target, to, area, visit, shop};
      if (!path.empty())
      {
        const auto a  = path.back();
        float      dt = std::max(simd_distance(a.eye, eye) / 1.55f, std::abs(to - from));
        if (!dt)
          dt = .25f;
        p.time = a.time + dt;
        for (unsigned j = 1; hz && float(j) / hz < dt - .0001f; ++j)
        {
          float      t       = float(j) / hz / dt;
          const auto between = area == VisitArea::Inside || area == VisitArea::Exit
                                   ? VisitArea::Inside
                                   : VisitArea::Street;
          path.push_back({a.time + float(j) / hz,
                          a.eye + (eye - a.eye) * t,
                          a.target + (target - a.target) * t,
                          from + (to - from) * t,
                          between,
                          visit,
                          shop});
        }
      }
      path.push_back(p);
    };

    auto enter = [&](size_t index)
    {
      shop              = index;
      const auto &stop  = Shops[shop];
      auto        local = [&](float x, float y, float z)
      {
        const float c = std::cos(stop.yaw), s = std::sin(stop.yaw);
        return stop.origin + simd_float3{c * x + s * z, y, c * z - s * x};
      };
      const float counter = index == 0 ? -2.08f : -1.82f;
      const auto  outside = local(0, 1.8f, 6.32f), front = local(0, 1.5f, 1);
      const auto  aisle = local(-.2f, 1.8f, 3.62f), goods = local(counter, 1.35f, -.82f);
      move(outside, front);
      if (visit == 1)
        move(outside, front, VisitArea::Street, 0, half);
      if (visit == 1 || index == 1)
        move(outside, front, VisitArea::Entrance, half, open);
      else
        move(outside, front, VisitArea::Entrance);
      move(aisle, goods, VisitArea::Inside);
      move(local(counter, 1.8f, 2.19f), goods, VisitArea::Inside);
      move(aisle, goods, VisitArea::Inside);
      move(outside, front, VisitArea::Exit);
      if (visit == 2 || index == 1)
        move(outside, front, VisitArea::Street, open, half);
      if (visit == 2)
        move(outside, front, VisitArea::Street, half, 0);
    };

    // Cross the bridge, visit both orientations of the bakery and the shop
    // between them. Retrace the street to retire both sets of interiors.
    if (visit == 1)
      move(bank, view);
    move(simd_float3{-20, 1.755f, 0}, view);
    move(simd_float3{-4, 1.755f, 0}, simd_float3{-4, 1.6f, -10});
    enter(1);
    enter(0);
    struct Corner
    {
      simd_float3 eye, target;
    };
    constexpr std::array<Corner, 4> street{{
        {{9.4f, 1.755f, -4.68f}, {17, 2, -6}},
        {{9.8f, 1.755f, -4.28f}, {19, 2, -6}},
        {{10.5f, 1.787f, -4.28f}, {21, 2, -6}},
        {{10.8f, 1.787f, -3.98f}, {23, 2, -6}},
    }};
    for (const auto &corner : street)
      move(corner.eye, corner.target);
    enter(2);
    for (auto it = street.rbegin(); it != street.rend(); ++it)
      move(it->eye, it->target);
    move(simd_float3{5, 1.8f, -4.68f}, simd_float3{5, 1.5f, -10});
    move(simd_float3{-4, 1.8f, -4.68f}, simd_float3{-4, 1.5f, -10});
    move(simd_float3{-4, 1.755f, 0}, view);
    move(simd_float3{-20, 1.755f, 0}, view);
    move(bank, view, VisitArea::Bank);
  }
  return path;
}

enum class Passage
{
  Advance,
  Wait,
  Blocked
};

inline Passage CheckPassage(VisitArea area, unsigned level, bool open, bool failed, bool retired)
{
  if (area == VisitArea::Entrance)
  {
    if (!open || failed)
      return Passage::Blocked;
    if (level != 0)
      return Passage::Wait;
  }
  if ((area == VisitArea::Inside || area == VisitArea::Exit) && (level != 0 || !open))
    throw std::logic_error("lost door or detailed building during passage");
  // Make the next visit a genuine reload. Do not wait at intermediate LOD changes.
  if (area == VisitArea::Bank && (level != 2 || !retired))
    return failed ? Passage::Blocked : Passage::Wait;
  return Passage::Advance;
}
} // namespace river_town
