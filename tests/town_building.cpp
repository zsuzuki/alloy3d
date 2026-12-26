#include "building_lod.h"
#include <iostream>

using namespace river_town;

int main()
{
  try
  {
    auto check = [](bool pass)
    {
      if (!pass)
        throw std::runtime_error("incorrect building LOD handoff or walk timing");
    };
    BuildingLod                   lod;
    constexpr std::array<bool, 3> all{true, true, true};
    // Delay the middle and detailed representations, including a sudden approach.
    lod.select(.3f, false, {false, false, true});
    check(lod.requested == 1 && lod.active == 2);
    lod.select(.28f, false, {false, true, true});
    check(lod.active == 1);
    lod.select(1.f, false, {false, true, true});
    check(lod.requested == 0 && lod.active == 1);
    lod.select(.9f, false, all);
    check(lod.active == 0);
    lod.select(.1f, true, all);
    check(lod.active == 0);
    lod.select(.84f, false, all);
    check(lod.active == 1);
    lod.select(.26f, false, all);
    check(lod.active == 1);
    lod.select(.25f, false, all);
    check(lod.active == 2);
    lod.select(2.f, false, {false, false, true});
    check(lod.requested == 0 && lod.active == 2);
    lod.select(.1f, false, all);
    check(lod.requested == 2 && lod.active == 2);
    lod.select(2.f, false, all);
    check(lod.active == 0);

    std::vector<WalkPoint> walk    = {{0, {0, 1, 0}, {0, 2, 0}, 0},
                                      {1, {4, 1, 0}, {4, 2, 0}, 0},
                                      {1.75f, {4, 1, 0}, {4, 2, 0}, .75f}};
    auto                   samples = Resample(walk, 2);
    check(samples.size() == 5 && samples[1].eye.x == 2 && samples[1].target.x == 2);
    check(samples[2].doorTime == 0 && samples[3].doorTime == .5f && samples[4].time == 1.75f &&
          samples[4].doorTime == .75f);
    walk[1].time = 0;
    try
    {
      Resample(walk, 0);
      check(false);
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
