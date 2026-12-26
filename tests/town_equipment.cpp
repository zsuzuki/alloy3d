#include "equipment_state.h"
#include <iostream>
#include <limits>

using namespace river_town;

int main()
{
  try
  {
    auto check = [](bool ok)
    {
      if (!ok)
        throw std::runtime_error("unexpected equipment state");
    };
    EquipmentState state;
    BuildingState  initial;
    initial.asset = "shop";
    initial.doors.emplace("front", Door{});
    initial.doors.emplace("back", Door{true});
    initial.lamps.emplace("room", false);
    state.emplace("a", initial);
    state.emplace("b", initial);

    auto &door = state.at("a").doors.at("front");
    door.request(true);
    door.advance(.45f, .9f);
    door.request(false);
    state.at("a").lamps.at("room") = true;
    check(door.fraction() == .5f && !door.targetOpen());
    check(state.at("b").doors.at("front").fraction() == 0 && !state.at("b").lamps.at("room"));

    // A saved logical value has no dependency on a particular model or binding.
    auto restored = state;
    state.clear();
    auto &building = restored.at("a");
    auto &front    = building.doors.at("front");
    check(building.lamps.at("room") && front.fraction() == .5f && !front.targetOpen());
    front.advance(.225f, .9f);
    check(front.fraction() == .25f);
    front.request(true);
    front.advance(0, .9f);
    check(front.fraction() == .25f);
    front.advance(100, .9f);
    check(front.fraction() == 1 && front.targetOpen());
    front.request(false);
    front.advance(100, .9f);
    check(front.fraction() == 0 && building.doors.at("back").fraction() == 1);
    check(!building.canUseStaticExterior());
    building.doors.at("back") = Door{};
    check(!building.canUseStaticExterior()); // lamp alone
    building.lamps.at("room") = false;
    check(building.canUseStaticExterior());
    front.request(true);
    check(!building.canUseStaticExterior()); // opening before the first tick
    front.advance(.45f, .9f);
    front.request(false);
    check(!building.canUseStaticExterior()); // still closing
    front.advance(.45f, .9f);
    check(building.canUseStaticExterior());

    auto invalid = [&](float dt, float duration)
    {
      try
      {
        front.advance(dt, duration);
      }
      catch (const std::invalid_argument &)
      {
        return;
      }
      throw std::runtime_error("accepted invalid door timing");
    };
    invalid(-1, 1);
    invalid(1, 0);
    invalid(std::numeric_limits<float>::quiet_NaN(), 1);
    invalid(1, std::numeric_limits<float>::infinity());
    check(front.fraction() == 0);
  }
  catch (const std::exception &error)
  {
    std::cerr << error.what() << '\n';
    return 1;
  }
}
