#include "../samples/open_world/world.h"
#include <chrono>
#include <iostream>
#include <thread>

static void Check(bool pass, const char *message)
{
  if (!pass)
    throw std::runtime_error(message);
}
static void CheckTreeLod()
{
  const open_world::TreeLodSettings lod{.1f, .1f};
  const open_world::TreeHeight      height{7, 7};
  alloy3d::ModelInstance            tree;
  alloy3d::CameraData               camera;
  camera.buildPerspective(.95f, 1, .1f, 1000);
  const float pivot  = height.radius * camera.getProjectionMatrix().columns[1].y / lod.height;
  auto        weight = [&](float distance)
  {
    camera.buildModelView({0, 7, distance}, {0, 7, 0}, {0, 1, 0});
    return height.farWeight(camera, tree, lod);
  };
  // Approach, then back away. No dependence on prior frame or direction.
  std::array<float, 41> path{};
  for (int step = 0; step <= 40; ++step)
  {
    path[step] = weight(pivot * (1.2f - step * .01f));
    Check(!step || path[step] <= path[step - 1], "approaching tree lost detail");
  }
  Check(path.front() == 1 && path.back() == 0 && std::abs(path[20] - .5f) < 1e-4f,
        "tree transition has incorrect endpoints");
  for (int step = 40; step >= 0; --step)
    Check(weight(pivot * (1.2f - step * .01f)) == path[step], "return path changed LOD");
  camera.buildPerspective(.5f, 1, .1f, 1000);
  Check(weight(pivot) == 0, "zoom did not increase detail");
  camera.buildPerspective(1.4f, 1, .1f, 1000);
  Check(weight(pivot) == 1, "wide field did not reduce detail");
  tree.scale = {2, 2, 2};
  Check(weight(pivot) == 0, "tree scale was ignored");
  tree.scale = {1, 1, 1};
  camera.buildOrthographic(140, 1, .1f, 1000);
  Check(weight(50) == weight(500) && std::abs(weight(50) - .5f) < 1e-4f,
        "orthographic tree changed with distance");
}

static void CheckGrass(const open_world::World<int> &world, simd_float3 eye)
{
  open_world::GrassWindow window, reference;
  const simd_int2         origin{int(eye.x / 3), int(eye.z / 3)};
  bool                    block  = false;
  auto                    sample = [&](float x, float z) -> std::optional<float>
  {
    if (block || !world.landscape.GrassAllowed(x, z) || !world.ClearObjects(x, z, 1.2f, true))
      return std::nullopt;
    return world.landscape.Ground(x, z);
  };
  size_t peak  = 0;
  auto   check = [&](simd_int2 cell, size_t expected, bool invalidate = false)
  {
    Check(window.Update(cell, invalidate, sample) == expected, "grass resampled the wrong area");
    reference.Update(cell, true, sample);
    const auto &a = window.Plants(), &b = reference.Plants();
    Check(a.size() == b.size(), "grass count changed");
    peak = std::max(peak, a.size());
    for (size_t i = 0; i < a.size(); ++i)
      Check(simd_equal(a[i].position, b[i].position) && simd_equal(a[i].rotation, b[i].rotation) &&
                simd_equal(a[i].scale, b[i].scale),
            "grass order or placement changed");
  };
  check(origin, 2209);
  check(origin, 0);
  check(origin + simd_int2{1, 0}, 47);
  check(origin + simd_int2{0, -1}, 93);
  check(origin + simd_int2{-3, 2}, 2209 - 44 * 44);
  check(simd_int2{0, 0}, 2209);
  check(simd_int2{0, 1}, 47);
  check(origin, 2209);
  block = true;
  check(origin, 2209, true);
  Check(window.Plants().empty() && peak > 0, "grass invalidation not exercised");
  block = false;
  check(origin, 2209, true);
}

// Look straight down on all cells, including while the streamed terrain
// has not arrived. Every cell must choose exactly one representation.
static void CheckFarHandoff(const std::filesystem::path &root)
{
  using namespace open_world;
  auto load = [](const std::filesystem::path &path)
  {
    auto name = path.stem().string();
    if (name.empty() || name[0] < '0' || name[0] > '9')
      return std::make_shared<int>(0);
    const int key = std::stoi(name) + 1;
    return std::make_shared<int>(name.ends_with("_far") ? -key : key);
  };
  World<int> world(root, load);
  alloy3d::CameraData camera;
  camera.buildOrthographic(5500, 1, 1, 3000);
  camera.buildModelView({2500, 1500, 2500}, {2500, 0, 2500}, {0, 0, -1});
  auto inspect = [&]
  {
    std::array<int, Count> selected{};
    world.Draw(camera,
               [&](const auto &model, auto, auto, auto)
               {
                 if (!*model)
                   return;
                 int &cell = selected.at(std::abs(*model) - 1);
                 Check(!cell, "duplicate far and detail submissions");
                 cell = *model;
               });
    Check(std::none_of(selected.begin(), selected.end(), [](int n) { return n == 0; }),
          "hole in far coverage");
    return selected;
  };
  inspect();
  Check(world.frame.farCells == Count, "cold start needs complete far coverage");
  for (float x : {2950.f, 2949.f, 2950.f, 400.f, 2949.f})
  {
    const simd_float3 eye{x, 100, 2600};
    world.Update(eye, .1f);
    inspect();
    for (int i = 0; world.Stats().pending && i < 500; ++i)
    {
      std::this_thread::sleep_for(std::chrono::milliseconds(1));
      world.Update(eye, 0);
      inspect();
    }
    Check(!world.Stats().failed && !world.Stats().pending, "far handoff timeout");
    auto selected = inspect();
    for (unsigned key = 0; key < Count; ++key)
      Check((selected[key] > 0) == (Distance(key, eye) < 450), "incorrect far switch");
  }
}

int main(int argc, char **argv)
{
  try
  {
    Check(argc == 2, "usage: navigation assets");
    CheckTreeLod();
    CheckFarHandoff(argv[1]);
    open_world::World<int> world(argv[1],
                                 [](const auto &p)
                                 {
                                   if (!std::filesystem::exists(p))
                                     return std::shared_ptr<int>{};
                                   return std::make_shared<int>(1);
                                 });
    for (const auto &b : world.landscape.bridges)
    {
      simd_float3 p{b.x - b.halfSpan - 15, 0, b.z};
      for (int i = 0; i < 200; ++i)
      {
        world.Update(p, .1f);
        if (!world.Stats().pending)
          break;
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
      }
      Check(!world.Stats().failed, "streaming failed");
      const float target = b.x + b.halfSpan + 15;
      for (int i = 0; i < 160; ++i)
        p = world.Move(p, {1, 0, 0});
      if (p.x < target)
        std::cerr << "bridge stopped at " << p.x - b.x << " relative to center\n";
      Check(p.x >= target, "bridge approach or deck is not walkable");
      p = {b.x, 0, b.z};
      for (int i = 0; i < 20; ++i)
        p = world.Move(p, {0, 0, 1});
      Check(std::abs(p.z - b.z) < 4, "player walked through bridge parapet");
      const auto r = world.landscape.River(b.z + 100);
      p            = {r.x - r.halfWidth * 3, 0, b.z + 100};
      p            = world.Move(p, {r.halfWidth * 6, 0, 0});
      Check(p.x < r.x - r.halfWidth, "fast movement tunneled through river");
    }
    // The complete scenic route crosses both bridges and stays on dry walkable ground.
    for (size_t i = 1; i < world.landscape.route.size(); ++i)
    {
      auto  a = world.landscape.route[i - 1], b = world.landscape.route[i];
      int   steps = int(std::ceil(simd_length(b - a)));
      auto  prev  = a;
      float h     = world.landscape.WalkHeight(a.x, a.y);
      for (int j = 1; j <= steps; ++j)
      {
        auto  p    = a + (b - a) * (float(j) / steps);
        float next = world.landscape.WalkHeight(p.x, p.y);
        Check(world.landscape.Dry(p.x, p.y), "scenic trail crosses water outside a bridge");
        Check(std::abs(next - h) < simd_length(p - prev) * .9f + .05f,
              "scenic trail exceeds walking slope");
        prev = p;
        h    = next;
      }
    }
    auto p = world.landscape.Spawn();
    world.Update(p, .1f);
    for (int i = 0; i < 100; ++i)
    {
      world.Update(p, .1f);
      std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    CheckGrass(world, p);
    const auto &b = world.landscape.bridges.front();
    Check(!world.ClearObjects(b.x - 240, b.z + 22), "village house collision missing");
    Check(world.ClearObjects(b.x - 240, b.z), "village main road is blocked");
    std::cout
        << "navigation: both bridges, rails, river, scenic trail and house collision passed\n";
    return 0;
  }
  catch (const std::exception &e)
  {
    std::cerr << e.what() << '\n';
    return 1;
  }
}
