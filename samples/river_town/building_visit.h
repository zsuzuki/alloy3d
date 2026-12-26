#pragma once
#include "building_lod.h"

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
