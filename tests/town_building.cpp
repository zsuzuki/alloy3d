#include "building_visit.h"
#include <atomic>
#include <chrono>
#include <iostream>
#include <semaphore>

using namespace river_town;

using Lod = BuildingLod;

void Check(bool pass, const char *message)
{
  if (!pass)
    throw std::runtime_error(message);
}

void CheckTransitions()
{
  Lod        lod;
  const auto far = Lod::parts(2), middle = Lod::parts(1), detail = Lod::parts(0);
  const auto all = far | detail;
  Check(far.count() == 2 && far[Lod::Equipment] && far[Lod::Far], "initial components");
  Check(middle.count() == 3 && middle[Lod::Equipment] && middle[Lod::Shell] && middle[Lod::Visible],
        "middle components");
  Check(detail == Lod::Parts(middle).set(Lod::Interior) && all.all(), "detailed components");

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
  Lod  lod;
  auto settle = [&](Lod::Parts expected)
  {
    const auto deadline = std::chrono::steady_clock::now() + 3s;
    while (lod.updateCache(cache) != expected || cache.Stats().pending)
    {
      Check(std::chrono::steady_clock::now() < deadline, "cache did not settle");
      std::this_thread::sleep_for(1ms);
    }
    lod.handoff(expected);
  };
  settle(Lod::parts(2));
  auto equipment = cache.Find(Lod::Equipment);
  lod.request(.4f, false);
  lod.handoff(lod.updateCache(cache));
  Check(started.try_acquire_for(3s), "shell did not start");
  lod.request(.1f, false);
  lod.handoff(lod.updateCache(cache));
  lod.request(.4f, false);
  lod.handoff(lod.updateCache(cache));
  resume.release();
  settle(Lod::parts(2) | Lod::parts(1));
  Check(lod.active == 1 && *cache.Find(Lod::Shell) == 2 && cache.Stats().discarded == 1,
        "cancelled shell replaced its successor");
  lod.request(1.f, false);
  settle(Lod::parts(1));
  Check(lod.active == 1 && cache.Failures().contains(Lod::Interior), "failed interior handoff");
  for (int i = 0; i < 10; ++i)
    lod.handoff(lod.updateCache(cache));
  Check(interiors == 1 && !cache.Find(Lod::Far), "unexpected retry or retained far");
  lod.request(.5f, false);
  lod.handoff(lod.updateCache(cache));
  lod.request(1.f, false);
  settle(Lod::parts(0));
  Check(lod.active == 0 && interiors == 2 && cache.Find(Lod::Equipment) == equipment,
        "revisit did not recover or replaced equipment");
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

int main()
{
  try
  {
    CheckTransitions();
    CheckCache();
    CheckVisits();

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
