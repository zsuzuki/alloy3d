#pragma once
#include <algorithm>
#include <cmath>
#include <map>
#include <stdexcept>
#include <string>

namespace river_town
{
// The simulation owns these values, not the current GLB or its node indices.
class Door
{
  float fraction_;
  bool  target_;

public:
  explicit Door(bool open = false) : fraction_(open ? 1.f : 0.f), target_(open) {}
  float fraction() const { return fraction_; }
  bool  targetOpen() const { return target_; }
  void  request(bool open) { target_ = open; }

  // Advance only on a simulation tick, never as a side effect of rendering.
  void advance(float seconds, float duration)
  {
    if (!std::isfinite(seconds) || seconds < 0 || !std::isfinite(duration) || duration <= 0)
      throw std::invalid_argument("invalid door timing");
    const float step = seconds / duration;
    fraction_        = target_ ? std::min(1.f, fraction_ + step) : std::max(0.f, fraction_ - step);
  }
};

struct BuildingState
{
  std::string                 asset;
  std::map<std::string, Door> doors;
  std::map<std::string, bool> lamps;

  // The baked exterior includes closed doors and unlit emitters.
  bool canUseStaticExterior() const
  {
    return std::ranges::none_of(lamps, [](const auto &l) { return l.second; }) &&
           std::ranges::none_of(doors, [](const auto &d)
                                { return d.second.targetOpen() || d.second.fraction() != 0; });
  }
};

// Outer key: placement ID. Inner keys: equipment IDs from town.json.
using EquipmentState = std::map<std::string, BuildingState>;
} // namespace river_town
