#pragma once
#include "building_visit.h"

namespace river_town
{
// The first two cells are always the original harbour and its northern
// neighbour. Larger grids add rings without changing the visit coordinates.
inline constexpr float  DistrictPitch      = 125;
inline constexpr float  DoorDuration       = .9f; // Checked again when each equipment GLB arrives.
inline constexpr size_t DistrictPlacements = 68;
inline constexpr size_t VisitedCells       = 2;
inline constexpr size_t DistrictStops      = VisitedCells * Shops.size();

// Project from the predicted eye with the current orientation. Only the
// request copy changes. Let the actual camera decide when to show it.
inline BuildingLod PredictExterior(const alloy3d::CameraData &camera, const BuildingView &view,
                                   const alloy3d::Bounds3D &bounds, simd_float3 center,
                                   float radius, BuildingLod lod, bool allowStatic)
{
  const auto  shifted = center + (view.eye - view.predicted);
  const float height  = alloy3d::ProjectedHeight3D(camera, shifted, radius);
  lod.request(height, false, DistanceSquared(view.predicted, bounds), allowStatic);
  lod.requested = std::max(lod.requested, 1u); // Never load rooms speculatively.
  return lod;
}

inline simd_float3 DistrictOffset(size_t cell, unsigned side)
{
  auto axis = [](size_t i) { return DistrictPitch * (i % 2 ? -float(i / 2 + 1) : float(i / 2)); };
  return {axis(cell / side), 0, axis(cell % side)};
}

// A1, B1, A2, B2. Use the same visit markers as the single block. Connecting
// camera flights lift clear of the trees and pass outside the 110 m LOD band.
inline std::vector<WalkPoint> DistrictWalk(float duration, unsigned hz, unsigned side,
                                           unsigned sweeps = 0)
{
  const auto             visits = ShopWalk(duration, hz, true, true);
  std::vector<WalkPoint> path;
  constexpr simd_float3  eye{-237, 180, 145}, target{0, 0, -DistrictPitch / 2};
  path.push_back({0, eye, target, -1, VisitArea::Flight});
  auto fly = [&](simd_float3 to,
                 simd_float3 look,
                 float       seconds,
                 size_t      cell,
                 unsigned    lap,
                 VisitArea   area = VisitArea::Flight)
  {
    const auto a = path.back();
    const auto n = std::max(1u, unsigned(seconds * hz));
    for (unsigned i = 1; i <= n; ++i)
    {
      const float t = float(i) / n;
      path.push_back({a.time + seconds * t,
                      i == n ? to : a.eye + (to - a.eye) * t,
                      i == n ? look : a.target + (look - a.target) * t,
                      -1,
                      area,
                      lap,
                      1,
                      cell});
    }
  };
  float start = 0;
  for (unsigned lap : {1u, 2u})
  {
    for (size_t cell = 0; cell < VisitedCells; ++cell)
    {
      const auto offset = DistrictOffset(cell, side);
      const auto bank   = visits.front().eye + offset;
      const auto view   = visits.front().target + offset;
      const auto above  = bank + simd_float3{0, 24, 0};
      fly(above, view, 6, cell, lap);
      fly(bank, view, 2, cell, lap);
      const auto atBank = path.back().time;
      for (auto p : visits)
      {
        if (p.visit != lap || p.time <= start)
          continue;
        p.time = atBank + (p.time - start);
        p.eye += offset;
        p.target += offset;
        p.cell = cell;
        path.push_back(p);
      }
      fly(above, view, 2, cell, lap);
      fly(eye, target, 6, cell, lap);
      path.back().area = VisitArea::Overview;
    }
    start = std::ranges::find_if(visits,
                                 [lap](const WalkPoint &p)
                                 { return p.visit == lap && p.area == VisitArea::Bank; })
                ->time;
  }
  for (unsigned pass = 0; pass < sweeps; ++pass)
  {
    // Leave all 24 visits and their checkpoints intact. Pass over the cluster
    // of six shops in each tile, travelling 125 m in 5 seconds between them.
    // The camera never operates a door or changes a lamp on this leg.
    const unsigned lap = sweeps == 1 ? 0 : pass + 1;
    for (unsigned row = 0; row < side; ++row)
      for (unsigned column = 0; column < side; ++column)
      {
        const float       x = float(row % 2 ? side - 1 - column : column) - float(side / 2);
        const float       z = float(side / 2) - 1 - float(row);
        const simd_float3 to{DistrictPitch * x + 11, 24, DistrictPitch * z};
        fly(to, to + simd_float3{9, -22, -6}, row || column ? 5.f : 16.f, 0, lap, VisitArea::Sweep);
      }
    fly(eye, target, 30, 0, lap, VisitArea::Sweep);
    path.back().area = VisitArea::Overview;
  }
  return path;
}
} // namespace river_town
