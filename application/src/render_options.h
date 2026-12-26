#pragma once
#include <charconv>
#include <cstdint>
#include <string_view>
#include <stdexcept>

namespace alloy3d::internal
{
// A diagnostic override lets the same binary run at different display rates.
inline uint32_t PreferredFPS(uint32_t requested, const char *overrideValue)
{
  if (!overrideValue || !*overrideValue)
    return requested;
  const std::string_view value(overrideValue);
  uint32_t fps = 0;
  const auto result = std::from_chars(value.begin(), value.end(), fps);
  return result.ec == std::errc{} && result.ptr == value.end() ? fps : requested;
}

template <class Supports> uint32_t SelectSampleCount(uint32_t requested, Supports supports)
{
  if (requested != 1 && requested != 2 && requested != 4 && requested != 8)
    throw std::invalid_argument("Alloy3D sample count must be 1, 2, 4 or 8");
  while (requested > 1 && !supports(requested))
    requested /= 2;
  return requested;
}
} // namespace alloy3d::internal
