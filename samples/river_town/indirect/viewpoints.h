#pragma once
#include "daylight.h"
#include "cameras.h"
#include <array>
#include <stdexcept>

namespace shop
{
inline View preset(std::string name)
{
  for (auto v : views)
    if (name == v.name)
      return v;
  throw std::invalid_argument(name);
}
inline auto viewpoints()
{
  return std::array{preset("outfitter"),
                    preset("key"),
                    preset("supply"),
                    View{"doorway", {12.8, 1.76, -3.96}, {9, 1.61, -4.06}, 1.095f}};
}
} // namespace shop
