#include "point_shadow_cache.h"
#include <stdexcept>

using namespace alloy3d;
using namespace alloy3d::metal;

static void Check(bool ok, const char *message)
{
  if (!ok)
    throw std::runtime_error(message);
}

static void MovingWindow(id<MTLDevice> device)
{
  LightGrid                     live;
  auto                          settings = ModelLighting3D::Game();
  std::vector<PunctualUniforms> lights(5);
  for (int i = 0; i < 5; ++i)
  {
    lights[i].position = {12.f * i, 0, 0, .125f};
    lights[i].color    = {1, 1, 1, 1};
  }
  lights.back().position.w = -1;
  LightStats3D initial;
  live.prepare(device, lights, settings, initial);
  for (int step = 0; step < 12; ++step)
  {
    int slot = step < 6 ? step % 4 : (11 - step) % 4;
    lights[slot].position.x += step < 6 ? 48 : -48;
    LightStats3D next, reference;
    live.prepare(device, lights, settings, next);
    LightGrid fresh;
    fresh.prepare(device, lights, settings, reference);
    Check(next.updatedCells > 0 && next.updatedCells < next.gridCells,
          "streaming should reuse overlap");
    auto stride = live.layout().dimensions.w;
    auto a      = static_cast<const uint16_t *>(live.buffer().contents);
    auto b      = static_cast<const uint16_t *>(fresh.buffer().contents);
    Check(next.gridCells == reference.gridCells &&
              simd_all(live.layout().origin == fresh.layout().origin),
          "different rolling layout");
    for (size_t i = 0; i <= next.gridCells; ++i, a += stride, b += stride)
      Check(a[0] < stride && std::equal(a, a + 1 + a[0], b),
            "rolling light list differs from fresh grid");
  }
}

static void DistanceLimits()
{
  auto settings              = ModelLighting3D::OpenWorld();
  settings.lightCullDistance = 14;
  PunctualUniforms lamp{};
  lamp.position.w = .125f;
  lamp.color      = {1, 1, 1, 1};
  Check(LightWeight(lamp, simd_float3{16, 0, 0}, settings) == 1 &&
            LightWeight(lamp, simd_float3{19, 0, 0}, settings) == .5f &&
            LightWeight(lamp, simd_float3{22, 0, 0}, settings) == 0,
        "smooth distance fade");
  lamp.position.x = 5000;
  std::vector<PunctualUniforms> lights(MaxGridLights3D, lamp);
  lamp.position.w = -1;
  lights.push_back(lamp);
  lamp.position = {0, 0, 0, .125f};
  lights.push_back(lamp);
  LightStats3D       stats;
  std::vector<float> weights;
  CullLights(lights, weights, simd_float3{19, 0, 0}, settings, stats);
  Check(stats.distanceCulledLights == MaxGridLights3D && !stats.dropped && stats.submitted == 2 &&
            stats.fadingLights == 1 && lights.size() == 2 && weights[0] == 1 && weights[1] == .5f,
        "cull before imposing budget and preserve directional");
}

int main()
try
{
  @autoreleasepool
  {
    auto device = MTLCreateSystemDefaultDevice();
    if (!device)
      return 77;
    DistanceLimits();
    MovingWindow(device);
    auto settings             = ModelLighting3D::Game();
    settings.pointShadowCount = 1;
    settings.shadowResolution = 64;
    settings.lightsPerCell    = 1;
    LightGrid                     grid;
    std::vector<PunctualUniforms> lights(3);
    for (auto &l : lights)
    {
      l.position = {0, 0, 0, 1.f / 8};
      l.color    = {1, 1, 1, 1};
    }
    lights[1].color      = {2, 2, 2, 1};
    lights[2].position.x = 32;
    auto update          = [&]()
    {
      LightStats3D stats;
      grid.prepare(device, lights, settings, stats);
      return stats;
    };
    auto stats = update();
    Check(stats.updatedCells == stats.gridCells && stats.saturatedCells, "initial grid");
    Check(!grid.selected(0) && grid.selected(1) && grid.selected(2), "rank by local contribution");
    Check(update().updatedCells == 0, "unchanged grid");
    lights[1].color = {0, 0, 0, 1};
    stats           = update();
    Check(stats.updatedCells && stats.updatedCells < stats.gridCells && grid.selected(0) &&
              !grid.selected(1) && grid.selected(2),
          "partial update after switch");
    lights[0].position.x = 32;
    update();
    Check(grid.selectedCount() == 1, "remove stale rows at previous position");
    lights[0].position.x = 0;
    update();

    // Record the slices requested by the cache. The checker test covers actual GPU depth.
    PointShadowCache cache;
    auto             faces = [&](int revision, float x, float eye = 0)
    {
      cache.begin(false);
      if (revision < 0)
        cache.skip(1);
      else if (revision)
      {
        auto model         = matrix_identity_float4x4;
        model.columns[3].x = x;
        cache.track(
            revision, model, {}, {0, 1}, 1, {simd_make_float3(-.1f), simd_make_float3(.1f)}, false);
      }
      LightStats3D frame;
      unsigned     mask = 0;
      cache.encode(device,
                   settings,
                   grid,
                   lights,
                   simd_float3{eye, 0, 0},
                   frame,
                   [&](const CameraData &, id<MTLTexture>, unsigned face)
                   {
                     mask |= 1u << face;
                     return true;
                   });
      if (settings.pointShadowCount == 1 && frame.shadowedLights)
      {
        auto &chosen = lights[lights[0].shadow.x ? 0 : 2];
        Check(simd_all(frame.nearestPointShadow.xyz == chosen.position.xyz) &&
                  frame.nearestPointShadow.w == chosen.direction.w,
              "per-frame point shadow statistics");
      }
      return mask;
    };
    Check(faces(1, 2) == 63 && faces(1, 2) == 0, "cache warmup");
    Check(faces(2, 2) == 1, "pose changes with identical bounds");
    Check(faces(-1, 0) == 1 && faces(-1, 0) == 0 && faces(2, 2) == 1,
          "exit and re-enter caster range");
    Check(faces(2, -2) == 3, "invalidate old and new faces");
    Check(faces(0, 0) == 2 && faces(0, 0) == 0, "removed caster");
    Check(faces(0, 0, 16.1f) == 0 && faces(0, 0, 30) == 63, "shadow selection hysteresis");
    settings.pointShadowFadeWidth = .32f;
    Check(faces(0, 0, 17) == 0 && lights[2].direction.w == 1, "full shadow before handover");
    Check(faces(0, 0, 16.08f) == 0 && std::abs(lights[2].direction.w - .5f) < .001f,
          "fade on a cached frame");
    Check(faces(0, 0, 16) == 63 && lights[0].direction.w == 0 && !lights[2].shadow.x,
          "invisible handover with just one shadow slot");
    Check(faces(0, 0, 15.92f) == 0 && std::abs(lights[0].direction.w - .5f) < .001f &&
              faces(0, 0, 15) == 0 && lights[0].direction.w == 1,
          "fade in and restore full opacity");
    settings.pointShadowCount = 2;
    faces(0, 0, 16);
    Check(lights[0].direction.w == 1 && lights[2].direction.w == 1,
          "no unshadowed competitor");
    lights[1].position.w = -1;
    lights[1].color      = {1, 1, 1, 1};
    update();
    Check(grid.selectedCount() == 1 && grid.selected(1), "global reservation");
    lights[2].position.x = 1000000;
    stats                = update();
    Check(stats.effectiveCellSize > settings.cellSize && stats.gridCells <= 131072,
          "large scene bound");
    [device release];
  }
  return 0;
}
catch (const std::exception &e)
{
  fprintf(stderr, "%s\n", e.what());
  return 1;
}
