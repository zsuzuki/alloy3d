#include "building_visit.h"
#include "building_grid.h"
#include "district.h"
#include "occlusion.h"
#include <atomic>
#include <chrono>
#include <iostream>
#include <mutex>
#include <semaphore>

using namespace river_town;

using Lod = BuildingLod;

void Check(bool pass, const char *message)
{
  if (!pass)
    throw std::runtime_error(message);
}

void CheckOcclusion()
{
  SceneryDepth            depth;
  alloy3d::CameraData     camera;
  const alloy3d::Bounds3D center{{-.5f, -.5f, -12}, {.5f, .5f, -10}};
  auto                    wall = [](float left, float right, float z, bool both = false) -> Wall
  { return {{{{left, -6, z}, {right, -6, z}, {right, 6, z}, {left, 6, z}}}, both}; };
  auto draw = [&](const Wall &face)
  {
    depth.begin(camera);
    depth.add(face);
    return depth.finish();
  };
  for (auto mode : {alloy3d::DepthMode::Forward, alloy3d::DepthMode::Reversed})
  {
    camera.buildPerspective(.95f, 1.6f, .05f, 400, mode);
    camera.buildModelView({0, 0, 0}, {0, 0, -1}, {0, 1, 0});
    Check(draw(wall(-6, 6, -5)) && depth.hidden(center), "solid wall");
    Check(depth.hidden({{-1.e12f, -1.e12f, -12}, {1.e12f, 1.e12f, -10}}),
          "bounds extending beyond every edge");
    Check(!depth.begin(camera, 7), "sparse view should skip");
    depth.add(wall(-6, 6, -5));
    Check(!depth.finish() && !depth.hidden(center), "skipped view reused a previous depth map");
    Check(depth.begin(camera, 8) && !depth.finish(), "no occluders");
    alloy3d::OcclusionWalls3D walls;
    walls.faces.push_back(wall(-1, 1, 0));
    Check(depth.begin(camera, 8), "ordinary candidate threshold");
    depth.add(walls, {.position = {0, 0, -5}, .rotation = {0, .1f, 0}, .scale = {3, 1, 1}});
    Check(!depth.hidden(center) && depth.finish() && depth.hidden(center), "transformed wall");
    depth.begin(camera);
    depth.add(walls, {.position = {0, 0, -5}, .color = {1, 1, 1, .5f}});
    depth.add(walls, {.position = {0, 0, -5}, .coverage = {.1f, 1}});
    depth.add(walls, {.position = {0, 0, -5}, .scale = {1, 1, -1}});
    Check(!depth.finish() && !depth.hidden(center), "faded, partial or mirrored wall");
    auto up = camera;
    up.buildModelView({0, 0, 0}, {0, 2, -1}, {0, 1, 0});
    Check(!depth.begin(up, 47) && depth.begin(up, 48) && depth.begin(up, 1, {1, 1}) &&
              !depth.begin(up, 0, {0, 0}) && depth.begin(up),
          "looking up threshold or manual override");
    up.buildModelView({0, 0, 0}, {0, -2, -1}, {0, 1, 0});
    Check(depth.begin(up, 8), "looking down is not looking up");
    Check(draw(wall(-6, 1, -5)) && !depth.hidden({{-1, -1, -12}, {1.e12f, 1, -10}}),
          "uncovered screen edge");
    Check(draw(wall(-6, 6, -5)), "reset wall");
    Check(!depth.hidden({}) && !depth.hidden({{-1, -1, -7}, {1, 1, -3}}) &&
              !depth.hidden({{-1, -1, -7}, {1, 1, 1}}),
          "invalid, crossing or near bounds");
    Check(draw(wall(-6, 6, -10)) && !depth.hidden(center), "touching depth");
    Check(!draw(wall(6, -6, -5)) && !depth.hidden(center), "back face");
    Check(draw(wall(6, -6, -5, true)) && depth.hidden(center), "double sided wall");
    depth.begin(camera);
    depth.add(wall(-6, -.01f, -4));
    depth.add(wall(.01f, 6, -5));
    Check(depth.finish() && !depth.hidden(center) && depth.hidden({{3, 0, -12}, {4, 1, -11}}),
          "narrow gap after opening");
    auto partial        = wall(-6, 6, -5);
    partial.points[2].z = -.01f;
    Check(!draw(partial) && !depth.hidden(center), "partly clipped wall");
    auto folded = wall(-6, 6, -5);
    std::swap(folded.points[2], folded.points[3]);
    Check(!draw(folded), "folded face");
    camera.buildModelView({0, 0, 0}, {0, 0, 1}, {0, 1, 0});
    Check(!draw(wall(-6, 6, -5)) && !depth.hidden(center), "stale camera");
  }
  camera.buildOrthographic(10, 1.6f, .05f, 400);
  Check(!draw(wall(-6, 6, 5, true)), "unsupported orthographic projection");
}

void CheckTransitions()
{
  Lod        lod;
  const auto far = Lod::parts(2), middle = Lod::parts(1), detail = Lod::parts(0);
  const auto all = far | detail;
  Check(far.count() == 2 && far[Lod::Equipment] && far[Lod::Far], "initial components");
  Check(middle.count() == 3 && middle[Lod::Equipment] && middle[Lod::Shell] && middle[Lod::Visible],
        "middle components");
  Check(detail == Lod::Parts(middle).set(Lod::Interior) && all.count() == 5 && !all[Lod::Distant],
        "detailed components");

  lod.request(.3f, false);
  Check(lod.desired() == (far | middle), "retain far exterior");
  lod.handoff(Lod::Parts(far).set(Lod::Shell));
  Check(lod.requested == 1 && lod.active == 2, "partial exterior");
  lod.request(.28f, false);
  lod.handoff(far | middle);
  Check(lod.active == 1 && lod.desired() == middle, "release far after handoff");
  lod.request(1.f, false);
  lod.handoff(middle);
  Check(lod.requested == 0 && lod.active == 1 && lod.desired() == detail, "wait for interior");
  lod.request(.85f, false);
  lod.handoff(detail);
  Check(lod.active == 0, "keep detailed request at boundary");
  lod.request(.84f, false);
  lod.handoff(detail);
  Check(lod.active == 1 && lod.desired() == middle, "release interior");
  lod.request(.26f, false);
  lod.handoff(middle);
  Check(lod.active == 1, "middle hysteresis");
  lod.request(.25f, false);
  lod.handoff(middle);
  Check(lod.active == 1 && lod.desired() == (middle | far), "wait for far");
  lod.handoff(middle | far);
  Check(lod.active == 2 && lod.desired() == far, "release exterior");

  DelayedParts simulation;
  lod.request(2.f, false);
  simulation.update(lod, 0, 2);
  lod.request(.1f, false);
  simulation.update(lod, 1, 2);
  Check(lod.active == 2 && simulation.ready == far && lod.desired() == far, "cancel approach");
  lod.request(.1f, true);
  for (size_t i = 2; i <= 8; ++i)
  {
    simulation.update(lod, i, 2);
    Check(lod.requested == 0 && lod.active == (i < 8 ? 2 : 0), "sudden entrance handoff");
    if (i == 4)
      Check(simulation.ready == Lod::Parts(far).set(Lod::Shell), "exterior priority");
    if (i == 6)
      Check(simulation.ready == (far | middle), "interior priority");
  }
  lod.request(.1f, false);
  simulation.update(lod, 9, 2);
  Check(lod.active == 0 && simulation.ready == detail && lod.desired() == all, "sudden retreat");
  lod.request(2.f, false);
  simulation.update(lod, 10, 2);
  Check(lod.active == 0 && lod.desired() == detail, "cancel retreat");
  try
  {
    lod.handoff(middle);
    throw std::runtime_error("lost active interior was accepted");
  }
  catch (const std::logic_error &)
  {
  }
}

// Exercise ticket cancellation and failure handling in the actual cache, without Metal.
void CheckCache()
{
  using namespace std::chrono_literals;
  std::binary_semaphore             started(0), resume(0);
  std::atomic<unsigned>             shells = 0, interiors = 0;
  alloy3d::StreamingCache<unsigned> cache(
      [&](uint32_t key)
      {
        if (key == Lod::Shell)
        {
          const auto generation = ++shells;
          if (generation == 1)
          {
            started.release();
            if (!resume.try_acquire_for(3s))
              throw std::runtime_error("worker was not resumed");
          }
          return std::make_shared<unsigned>(generation);
        }
        if (key == Lod::Interior && ++interiors == 1)
          throw std::runtime_error("simulated interior failure");
        return std::make_shared<unsigned>(key);
      });
  Lod              lod;
  BuildingRequests requests(1);
  auto             update = [&]
  {
    requests.include(0, lod);
    requests.updateCache(cache);
    return requests.ready(0);
  };
  auto settle = [&](Lod::Parts expected)
  {
    const auto deadline = std::chrono::steady_clock::now() + 3s;
    while (update() != expected || cache.Stats().pending)
    {
      Check(std::chrono::steady_clock::now() < deadline, "cache did not settle");
      std::this_thread::sleep_for(1ms);
    }
    lod.handoff(expected);
  };
  settle(Lod::parts(2));
  auto equipment = cache.Find(Lod::Equipment);
  lod.request(.4f, false);
  lod.handoff(update());
  Check(started.try_acquire_for(3s), "shell did not start");
  lod.request(.1f, false);
  lod.handoff(update());
  lod.request(.4f, false);
  lod.handoff(update());
  resume.release();
  settle(Lod::parts(2) | Lod::parts(1));
  Check(lod.active == 1 && *cache.Find(Lod::Shell) == 2 && cache.Stats().discarded == 1,
        "cancelled shell replaced its successor");
  lod.request(1.f, false);
  settle(Lod::parts(1));
  Check(lod.active == 1 && cache.Failures().contains(Lod::Interior), "failed interior handoff");
  for (int i = 0; i < 10; ++i)
    lod.handoff(update());
  Check(interiors == 1 && !cache.Find(Lod::Far), "unexpected retry or retained far");
  lod.request(.5f, false);
  lod.handoff(update());
  lod.request(1.f, false);
  settle(Lod::parts(0));
  Check(lod.active == 0 && interiors == 2 && cache.Find(Lod::Equipment) == equipment,
        "revisit did not recover or replaced equipment");
}

// More assets than outstanding jobs, with many placements sharing each asset.
// A missed interior on one asset must not prevent another asset's handoff.
void CheckBlock()
{
  using namespace std::chrono_literals;
  constexpr size_t                  assets = 8;
  BuildingRequests                  requests(assets);
  std::array<Lod, 256>              placements;
  std::mutex                        mutex;
  std::thread::id                   worker;
  std::atomic<bool>                 secondWorker = false;
  const auto                        missing      = BuildingRequests::key(1, Lod::Interior);
  alloy3d::StreamingCache<unsigned> cache(
      [&](uint32_t key)
      {
        std::lock_guard lock(mutex);
        if (worker == std::thread::id{})
          worker = std::this_thread::get_id();
        if (worker != std::this_thread::get_id())
          secondWorker = true;
        if (key == missing)
          throw std::runtime_error("missing interior");
        return std::make_shared<unsigned>(key);
      });
  auto settle = [&]
  {
    const auto deadline = std::chrono::steady_clock::now() + 3s;
    for (;;)
    {
      for (size_t i = 0; i < placements.size(); ++i)
        requests.include(i % assets, placements[i]);
      const auto before = cache.Stats();
      requests.updateCache(cache);
      const auto after = cache.Stats();
      Check(after.pending <= 4 && after.loaded - before.loaded <= 1, "per-block budget exceeded");
      if (!after.pending && after.resident + after.failed == requests.count())
        break;
      Check(std::chrono::steady_clock::now() < deadline, "block did not settle");
      std::this_thread::sleep_for(1ms);
    }
    for (size_t i = 0; i < placements.size(); ++i)
      placements[i].handoff(requests.ready(i % assets));
  };

  settle();
  Check(cache.Stats().loaded == 2 * assets, "duplicate initial models");
  for (size_t i = 0; i < assets; ++i)
    placements[i].request(1.f, false);
  placements[assets].request(.4f, false);
  settle();
  Check(!secondWorker && cache.Stats().loaded == 5 * assets - 1 &&
            cache.Failures().contains(missing),
        "shared loader or asset key mismatch");
  Check(placements[0].active == 0 && placements[1].active == 2 && placements[assets].active == 1 &&
            placements[2 * assets].active == 2,
        "placement handoff was not independent");

  auto shell = cache.Find(BuildingRequests::key(0, Lod::Shell));
  placements[0].request(.1f, false);
  settle();
  settle(); // Recompute the union after the handoff.
  Check(cache.Find(BuildingRequests::key(0, Lod::Shell)) == shell && shell &&
            !cache.Find(BuildingRequests::key(0, Lod::Interior)) &&
            cache.Find(BuildingRequests::key(2, Lod::Interior)),
        "wrong shared eviction");
  placements[assets].request(.1f, false);
  settle();
  settle();
  Check(shell.use_count() == 1 && cache.Stats().evicted == 3, "retained unrequested shell");
}

void CheckDistanceLimit()
{
  const alloy3d::Bounds3D box{{-4, 0, -6}, {4, 10, 6}};
  Check(DistanceSquared(simd_float3{0, 2, 1}, box) == 0 &&
            DistanceSquared(simd_float3{7, 14, 6}, box) == 25,
        "distance must use the nearest point in three dimensions");
  Lod  lod;
  auto check = [&](float distance, unsigned expected, float height = 2.f)
  {
    lod.request(height, false, distance * distance);
    Check(lod.requested == expected, "incorrect distance hysteresis");
  };
  // The display is still far while these requests change.
  check(160, 2, INFINITY);
  check(45, 2);
  check(44, 1);
  check(17, 1);
  check(16, 0);
  check(22, 0);
  check(22.01f, 1);
  check(20, 1);
  check(50, 1);
  check(50.01f, 2);
  check(49, 2);
  check(1, 2, .1f); // A cap cannot force an upgrade.
  check(1, 0);
  lod.handoff(Lod::parts(2) | Lod::parts(0));
  check(160, 2);
  lod.handoff(Lod::parts(0));
  Check(lod.active == 0 && lod.desired() == (Lod::parts(0) | Lod::parts(2)),
        "lost detail waiting for far exterior");
  check(3, 0);
  lod.handoff(Lod::parts(0) | Lod::parts(2));
  Check(lod.active == 0 && !lod.desired()[Lod::Far], "late far exterior replaced detail");
}

void CheckDistantEquipment()
{
  Lod  lod{Lod::distant, Lod::distant};
  auto farOnly = Lod::parts(Lod::distant);
  auto request = [&](float distance) { lod.request(2.f, true, distance * distance, true); };
  Check(farOnly.count() == 1 && farOnly[Lod::Far], "unexpected distant equipment");
  request(91);
  Check(lod.desired() == farOnly, "restored equipment too early");
  request(90);
  lod.handoff(farOnly);
  Check(lod.requested == 2 && lod.active == Lod::distant && lod.desired() == Lod::parts(2),
        "switched without equipment");
  request(110);
  lod.handoff(Lod::parts(2));
  Check(lod.active == 2, "lost pending equipment in hysteresis band");
  request(111);
  lod.handoff(Lod::parts(2));
  Check(lod.active == Lod::distant && lod.desired() == farOnly, "retained distant equipment");
  request(5);
  lod.handoff(Lod::Parts().set().reset(Lod::Equipment));
  Check(lod.active == Lod::distant && lod.requested == 0, "partial close-up");
  request(112);
  lod.handoff(Lod::Parts().set());
  Check(lod.active == Lod::distant && lod.desired() == farOnly, "late equipment after retreat");
  request(5);
  lod.handoff(Lod::Parts().set());
  Check(lod.active == 0 && lod.desired() == Lod::parts(0), "direct approach");
  request(120);
  lod.handoff(Lod::parts(0));
  Check(lod.active == 0 && lod.desired() == (Lod::parts(0) | farOnly),
        "retired detail before far exterior");
  lod.request(2.f, true, 120.f * 120.f);
  Check(lod.requested == 2, "distant equipment must be opt-in");

  lod              = Lod{Lod::distant, Lod::distant, true};
  const auto baked = Lod::Parts{}.set(Lod::Distant);
  Check(lod.desired() == baked, "static exterior must not require far or equipment");
  request(90);
  const auto both = baked | Lod::parts(2);
  Check(lod.desired() == both, "lost distant exterior during approach");
  for (auto missing : {Lod::Equipment, Lod::Far})
  {
    lod.handoff(Lod::Parts(both).reset(missing));
    Check(lod.active == Lod::distant, "partial far handoff");
  }
  lod.handoff(both);
  Check(lod.active == 2 && lod.desired() == Lod::parts(2), "failed distant retirement");
  request(111);
  lod.handoff(Lod::parts(2));
  Check(lod.active == 2 && lod.desired() == both, "partial distant handoff");
  request(90);
  lod.handoff(both);
  Check(lod.active == 2 && lod.desired() == Lod::parts(2), "late distant replacement");
  request(111);
  lod.handoff(both);
  Check(lod.active == Lod::distant && lod.desired() == baked, "lost static exterior");
}

void CheckIntegrationBudget()
{
  using namespace std::chrono_literals;
  IntegrationBudget budget;
  Check(budget.limit(0) == 1, "budget has no previous frame");
  budget.record(2, .3, 1);
  Check(budget.limit(.1) == 4 && budget.limit(4) == 3 && budget.limit(4.5) == 2 &&
            budget.limit(6) == 1,
        "incorrect CPU headroom");
  budget.gpuMs = 8;
  Check(budget.limit(0) == 1, "slow GPU must restrict integrations");
  budget.gpuMs = 1;
  budget.record(6, 2, 1);
  Check(budget.limit(0) == 1, "expensive integration ignored");
  for (int i = 0; i < 20; ++i)
    budget.record(1, .1, 0);
  Check(budget.limit(0) == 4, "budget did not recover");

  // Once the fourth load starts, at least three results are already queued.
  // Test the owner-side limit independently of filesystem or worker latency.
  std::binary_semaphore             fourth(0);
  unsigned                          calls = 0;
  alloy3d::StreamingCache<unsigned> cache(
      [&](uint32_t key)
      {
        if (++calls == 4)
          fourth.release();
        return std::make_shared<unsigned>(key);
      });
  BuildingRequests requests(2);
  auto             poll = [&](size_t limit)
  {
    requests.include(0, Lod{});
    requests.include(1, Lod{});
    requests.updateCache(cache, limit);
  };
  poll(1);
  Check(fourth.try_acquire_for(3s), "worker did not reach fourth load");
  poll(budget.limit(8));
  Check(cache.Stats().loaded == 1, "slow frame integrated an extra result");
  poll(budget.limit(5.5));
  Check(cache.Stats().loaded == 3 && cache.Stats().pending == 1 &&
            requests.ready(0) == Lod::parts(2) && !requests.ready(1)[Lod::Far],
        "batch exceeded limit or lost a result");
}

void CheckPriority()
{
  alloy3d::CameraData camera;
  camera.buildPerspective(1, 1, .05f, 350);
  camera.buildModelView({0, 0, 0}, {0, 0, -1}, {0, 1, 0});
  WalkPoint               now{1, {}, {0, 0, -1}, 0};
  const BuildingView      still(camera, now, now);
  const BuildingView      moving(camera, now, {.9f, {-10, 0, 0}, now.target, 0});
  const alloy3d::Bounds3D front{{-1, -1, -21}, {1, 1, -19}}, side{{13, -1, -1}, {15, 1, 1}};
  Check(still.priority(front, false) < still.priority(side, false) &&
            still.priority(side, true) < still.priority(front, false) &&
            moving.priority(side, false) < moving.priority(front, false) &&
            moving.predicted.x == 12,
        "visibility, entrance or approach priority");
  const alloy3d::Bounds3D crossing{{125, -1, -1}, {130, 1, 1}};
  Check(!still.prefetchFar(crossing) && moving.prefetchFar(crossing) &&
            !moving.prefetchFar({{131, -1, -1}, {140, 1, 1}}) &&
            !moving.prefetchFar({{-110, -1, -1}, {-100, 1, 1}}) && !moving.prefetchFar(side),
        "prefetch must predict an inward crossing within 40m");
  BuildingView slow(camera, now, {0, {-2, 0, 0}, now.target, 0});
  Check(slow.prefetchFar({{91, -1, -1}, {95, 1, 1}}) &&
            !slow.prefetchFar({{92, -1, -1}, {95, 1, 1}}),
        "prefetch must respect the half-second horizon");

  // Serialize loads so that scheduling never depends on the worker's speed.
  using namespace std::chrono_literals;
  BuildingRequests                  requests(3);
  alloy3d::StreamingCache<unsigned> cache(
      [](uint32_t key) { return std::make_shared<unsigned>(key); }, 1);
  Lod  detail{0, 2}, middle{1, 2};
  auto settle = [&](bool prime)
  {
    const auto            deadline = std::chrono::steady_clock::now() + 3s;
    std::vector<unsigned> order;
    do
    {
      if (prime)
        for (unsigned i = 0; i < 3; ++i)
          requests.include(i, Lod{});
      else
      {
        requests.include(0, detail, {2, 500});
        requests.include(1, middle, {1, 100});
        requests.include(0, middle, {1, 1});
        requests.include(2, detail, {0, 20});
      }
      const auto before = cache.Stats().loaded;
      requests.updateCache(cache);
      if (!prime && cache.Stats().loaded != before)
        for (const auto &[key, model] : cache.Residents())
          if (key % Lod::Count >= Lod::Shell && std::ranges::find(order, key) == order.end())
            order.push_back(key);
      Check(std::chrono::steady_clock::now() < deadline, "priority requests stalled");
      std::this_thread::sleep_for(1ms);
    } while (cache.Stats().resident != requests.count());
    return order;
  };
  settle(true);
  const auto key = BuildingRequests::key;
  Check(settle(false) == std::vector<unsigned>{key(2, Lod::Shell),
                                               key(2, Lod::Visible),
                                               key(2, Lod::Interior),
                                               key(0, Lod::Shell),
                                               key(0, Lod::Visible),
                                               key(1, Lod::Shell),
                                               key(1, Lod::Visible),
                                               key(0, Lod::Interior)},
        "shared part priority order");
}

void CheckVisits()
{
  using Area = VisitArea;
  Check(CheckPassage(Area::Entrance, 1, true, false, true) == Passage::Wait,
        "walked through missing floor");
  Check(CheckPassage(Area::Entrance, 0, false, false, true) == Passage::Blocked &&
            CheckPassage(Area::Entrance, 2, true, true, true) == Passage::Blocked,
        "entered through a closed door or failed load");
  Lod lod;
  for (auto area : {Area::Entrance, Area::Inside, Area::Exit})
  {
    // Simulate a view that would normally drop even the mid-range exterior.
    lod.request(.01f, NeedsInterior(area));
    lod.handoff(Lod::Parts{}.set());
    Check(lod.active == 0 && lod.desired() == Lod::parts(0) &&
              CheckPassage(area, lod.active, true, false, true) == Passage::Advance,
          "released interior before exit");
  }
  lod.request(.01f, NeedsInterior(Area::Street));
  Check(lod.requested == 2 && CheckPassage(Area::Bank, 2, false, false, false) == Passage::Wait,
        "did not retire previous visit");

  std::vector<WalkPoint> walk;
  for (float time : {0.f, 1.1f, 1.55f, 1.999f, 3.f, 4.1f, 5.f})
    walk.push_back({time, {0, 0, 1}, {0, 0, 0}, std::clamp(time - 1.1f, 0.f, .899f)});
  walk[3].doorTime = .899f;
  const auto route = VisitWalk(walk, {1, 2, 3, 5}, .9f, 1);
  Check(std::ranges::count(route, Area::Entrance, &WalkPoint::area) == 2 &&
            std::ranges::count(route, Area::Exit, &WalkPoint::area) == 2,
        "interpolation skipped a doorway");
  walk[4].doorTime = 0;
  try
  {
    VisitWalk(walk, {1, 2, 3, 5}, .9f, 60);
    throw std::runtime_error("accepted door closure while inside");
  }
  catch (const std::invalid_argument &)
  {
  }
}

void CheckShopWalk(bool allBuildings)
{
  using Area = VisitArea;
  const std::vector<size_t> order =
      allBuildings ? std::vector<size_t>{1, 0, 3, 2, 4, 5} : std::vector<size_t>{1, 0, 2};
  for (unsigned hz : {0u, 1u, 60u, 120u})
  {
    const auto                      path = ShopWalk(.9f, hz, allBuildings);
    std::array<float, Shops.size()> doors{};
    size_t                          entered = 0, exited = 0, banks = 0;
    float                           previous = -1;
    simd_float3                     outside{};
    for (const auto &p : path)
    {
      Check(p.time > previous && p.shop < order.size() &&
                simd_length_squared(simd_cross(p.target - p.eye, simd_float3{0, 1, 0})) > 1e-8f,
            "invalid tour time, camera or shop");
      previous = p.time;
      if (p.doorTime >= 0)
        doors[p.shop] = p.doorTime;
      if (p.area == Area::Entrance)
      {
        Check(entered == exited && entered < 2 * order.size() &&
                  p.shop == order[entered % order.size()] && p.visit == entered / order.size() + 1,
              "unexpected store entrance");
        // Deterministic missing-floor test, independent of the actual worker.
        Check(CheckPassage(p.area, 1, true, false, true) == Passage::Wait &&
                  CheckPassage(p.area, 0, true, false, true) == Passage::Advance,
              "invalid tour readiness gate");
        outside = p.eye;
        ++entered;
      }
      if (NeedsInterior(p.area))
        Check(entered == exited + 1 && p.shop == order[exited % order.size()] &&
                  doors[p.shop] == .899f,
              "lost open door during tour");
      if (p.area == Area::Exit)
      {
        Check(simd_distance(outside, p.eye) < .001f, "did not return outside");
        ++exited;
      }
      if (p.area == Area::Bank)
      {
        ++banks;
        Check(exited == order.size() * banks && simd_distance(path.front().eye, p.eye) < .001f,
              "missed tour checkpoint");
        for (size_t k : order)
          Check(doors[k] == (banks == 1 ? (k == 1 || k == 4 ? .45f : .899f) : 0.f),
                "lost independent door states");
      }
    }
    Check(banks == 2 && exited == 2 * order.size(), "incomplete tour");
  }
}

void CheckGrid()
{
  for (unsigned side : {2u, 4u, 8u})
  {
    const auto count = side * side;
    Check(simd_equal(GridOffset(count / 2, side), simd_float3{0, 0, 20}) &&
              simd_equal(GridOffset(count / 2 - side, side), simd_float3{0, 0, -20}),
          "central rows must stay fixed");
    for (unsigned i = 0; i < count; ++i)
    {
      auto offset = GridOffset(i, side);
      Check(offset.x >= 0 && offset.x <= 336 && std::abs(offset.z) <= 140,
            "cell outside synthetic shadow bounds");
      for (unsigned j = 0; j < i; ++j)
        Check(simd_distance(offset, GridOffset(j, side)) >= 40, "overlapping grid origins");
    }
  }
  for (unsigned hz : {0u, 60u, 120u})
  {
    const auto path = Resample(GridWalk(), hz);
    Check(path.size() == (hz ? 10 * hz + 1 : 21) && simd_equal(path.front().eye, path.back().eye),
          "incomplete grid path");
    for (const auto &p : path)
      Check(p.eye.x <= -10 && p.eye.x < p.target.x && p.doorTime == 0,
            "unexpected grid camera or door movement");
  }
}

void CheckDistrict()
{
  using Area = VisitArea;
  alloy3d::CameraData camera;
  camera.buildPerspective(1, 1, .05f, 1600);
  camera.buildModelView({0, 0, 0}, {0, 0, -1}, {0, 1, 0});
  WalkPoint          now{1, {}, {0, 0, -1}, -1};
  const BuildingView in(camera, now, {.9f, {0, 0, 5}, now.target, -1});
  const BuildingView out(camera, now, {.9f, {0, 0, -5}, now.target, -1});
  const Lod          far{2, 2, true}, middle{1, 1, true};
  auto               predict = [&](const BuildingView &view, float z, Lod lod, bool closed = true)
  {
    const simd_float3 center{0, 0, z};
    return PredictExterior(camera, view, {center - 1, center + 1}, center, 4, lod, closed);
  };
  // At 30 m, a 10 m approach crosses the projected height threshold.
  const auto next = predict(in, -30, far);
  Check(next.requested == 1 && next.active == 2 && !next.desired()[Lod::Interior] &&
            predict(in, -12, far).requested == 1 && predict(out, -20, middle).requested == 2,
        "approach and retreat must prefetch only exterior parts");
  Check(predict(out, -105, far).requested == Lod::distant &&
            predict(out, -105, far, false).requested == 2,
        "a changed building cannot prefetch the static exterior for itself");
  Lod  jump{0, Lod::distant, true};
  auto available = jump.required(Lod::distant) | jump.required(1);
  jump.handoff(available);
  Check(jump.active == Lod::distant, "unexpected intermediate LOD away from the door");
  jump.handoff(available & ~Lod::Parts().set(Lod::Visible), true);
  Check(jump.active == Lod::distant, "incomplete entrance facade");
  jump.handoff(available, true);
  Check(jump.active == 1 && jump.requested == 0, "door usable before interior");
  jump.handoff(jump.required(0), true);
  Check(jump.active == 0, "interior never became available");
  Check(CheckPassage(Area::Approach, Lod::distant, false, false, true) == Passage::Wait &&
            CheckPassage(Area::Approach, Lod::distant, false, true, true) == Passage::Blocked &&
            CheckPassage(Area::Approach, 2, false, false, true) == Passage::Advance &&
            CheckPassage(Area::Entrance, 2, true, false, true) == Passage::Wait &&
            CheckPassage(Area::Entrance, 2, true, true, true) == Passage::Blocked,
        "district door and interior readiness must be independent");
  for (unsigned side : {2u, 4u, 8u})
  {
    Check(simd_equal(DistrictOffset(0, side), simd_float3{}) &&
              simd_equal(DistrictOffset(1, side), simd_float3{0, 0, -125}),
          "changed district visit origins");
    for (size_t i = 0; i < side * side; ++i)
    {
      const auto offset = DistrictOffset(i, side);
      Check(simd_all(offset >= -125.f * (side / 2)) && simd_all(offset < 125.f * (side / 2)),
            "district exceeds tile extent");
      for (size_t j = 0; j < i; ++j)
        Check(simd_distance(offset, DistrictOffset(j, side)) >= 125, "overlapping harbour tiles");
    }
  }
  for (unsigned hz : {0u, 1u, 60u, 120u})
  {
    const auto                       path = DistrictWalk(.9f, hz, 8);
    std::array<float, DistrictStops> doors{};
    size_t                           visits = 0, approaches = 0, entries = 0, exits = 0;
    float                            previous = -1;
    for (const auto &p : path)
    {
      Check(p.time > previous && p.cell < VisitedCells && p.shop < Shops.size() &&
                simd_length_squared(simd_cross(p.target - p.eye, simd_float3{0, 1, 0})) > 1e-8f,
            "invalid district camera, time or index");
      previous = p.time;
      const auto index = p.cell * Shops.size() + p.shop;
      if (p.doorTime >= 0)
        doors[index] = p.doorTime;
      if (p.area == VisitArea::Approach)
      {
        Check(p.cell == visits % VisitedCells && p.visit == 1 + visits / VisitedCells &&
                  simd_distance(p.eye, Shops[p.shop].origin + DistrictOffset(p.cell, 8)) < 7,
              "approaching the wrong building");
        const float expected = p.visit == 1 ? 0.f : Shops[p.shop].leaveHalfOpen ? .45f : .899f;
        Check(doors[index] == expected, "visit lost the previous door state");
        ++approaches;
      }
      if (NeedsInterior(p.area))
        Check(doors[index] == .899f, "crossed a closed district door");
      entries += p.area == VisitArea::Entrance;
      exits += p.area == VisitArea::Exit;
      if (p.area == VisitArea::Overview)
      {
        ++visits;
        Check(simd_equal(p.eye, path.front().eye) && simd_equal(p.target, path.front().target) &&
                  approaches == visits * Shops.size() && entries == approaches && exits == entries,
              "incomplete district lap");
      }
    }
    Check(visits == 4 && std::ranges::all_of(doors, [](float t) { return t == 0; }),
          "district did not return to its initial state");
    if (!hz)
      continue;
    const auto extended = DistrictWalk(.9f, hz, 8, 1);
    Check(extended.size() == path.size() + 361 * hz, "wrong district sweep duration");
    const auto twice = DistrictWalk(.9f, hz, 8, 2);
    Check(twice.size() == extended.size() + 361 * hz, "wrong district revisit duration");
    for (size_t i = 0; i < path.size(); ++i)
      Check(path[i].time == extended[i].time && path[i].area == extended[i].area &&
                simd_equal(path[i].eye, extended[i].eye) &&
                simd_equal(path[i].target, extended[i].target),
            "sweep changed the original visits");
    for (size_t i = path.size(); i < extended.size(); ++i)
    {
      const auto &p = extended[i];
      const auto &q = twice[i + 361 * hz];
      Check(twice[i].visit == 1 && q.visit == 2 && q.area == p.area &&
                q.time > twice[i + 361 * hz - 1].time && simd_equal(p.eye, q.eye) &&
                simd_equal(p.target, q.target),
            "district revisit changed the camera route");
      Check(p.time > extended[i - 1].time && p.doorTime < 0 &&
                p.area == (i + 1 == extended.size() ? VisitArea::Overview : VisitArea::Sweep) &&
                simd_length_squared(simd_cross(p.target - p.eye, simd_float3{0, 1, 0})) > 1e-8f,
            "invalid district sweep point");
    }
    uint64_t covered = 0;
    for (size_t i = 0; i < 64; ++i)
    {
      const auto j = path.size() - 1 + (16 + 5 * i) * hz;
      if (i)
        Check(simd_distance(extended[j].eye, extended[j - 5 * hz].eye) == DistrictPitch,
              "sweep skipped a neighbouring cell");
      for (size_t cell = 0; cell < 64; ++cell)
        if (simd_equal(extended[j].eye, DistrictOffset(cell, 8) + simd_float3{11, 24, 0}))
          covered |= uint64_t{1} << cell;
    }
    Check(covered == UINT64_MAX && simd_equal(extended.back().eye, path.front().eye) &&
              simd_equal(extended.back().target, path.front().target),
          "district sweep missed a cell or failed to return to the overview");
  }
}

int main()
{
  try
  {
    CheckGrid();
    CheckDistrict();
    CheckOcclusion();
    CheckTransitions();
    CheckCache();
    CheckBlock();
    CheckPriority();
    CheckDistanceLimit();
    CheckDistantEquipment();
    CheckIntegrationBudget();
    CheckVisits();
    CheckShopWalk(false);
    CheckShopWalk(true);

    const auto bank = BankWalk();
    Check(bank.size() == 27 && bank.front().eye.x == -40.f && bank[13].eye.x == -33.5f,
          "unexpected far camera endpoints");
    for (unsigned hz : {0u, 60u, 120u})
    {
      const auto path = Resample(bank, hz);
      Check(simd_equal(path.front().eye, path.back().eye) &&
                std::ranges::all_of(
                    path,
                    [](const auto &p)
                    { return p.eye.x >= -40 && p.eye.x <= -33.5f && p.doorTime == 0; }),
            "far camera left the bank");
    }

    std::vector<WalkPoint> walk    = {{0, {0, 1, 0}, {0, 2, 0}, 0},
                                      {1, {4, 1, 0}, {4, 2, 0}, 0},
                                      {1.75f, {4, 1, 0}, {4, 2, 0}, .75f}};
    auto                   samples = Resample(walk, 2);
    Check(samples.size() == 5 && samples[1].eye.x == 2 && samples[1].target.x == 2,
          "walk positions");
    Check(samples[2].doorTime == 0 && samples[3].doorTime == .5f && samples[4].time == 1.75f &&
              samples[4].doorTime == .75f,
          "walk timing");
    walk[1].time = 0;
    try
    {
      Resample(walk, 0);
      throw std::runtime_error("duplicate walk timestamp accepted");
    }
    catch (const std::invalid_argument &)
    {
    }
  }
  catch (const std::exception &e)
  {
    std::cerr << e.what() << '\n';
    return 1;
  }
}
