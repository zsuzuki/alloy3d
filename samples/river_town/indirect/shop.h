#pragma once
#include <alloy3d/lighting.h>
#include <cmath>
#include <numbers>

namespace shop
{
// Texel centres are 25 cm apart, X fastest. Leave a border behind the walls and below ground.
constexpr alloy3d::DiffuseProbeGrid3D grid{{48, 24, 48}, {6, -.5, -10}, {12, 6, 12}, 1, .16f};
constexpr unsigned                    count = 48 * 24 * 48, last = 128;

// A reproducible test path for the sun. Phase 0.5 matches daylight.h.
inline alloy3d::DirectionalLight3D sun(float phase)
{
  if (phase == .5f)
    return {{-.58f, -1, -.48f}, {1, .91f, .73f}, .35f, .94f};
  float angle = phase * std::numbers::pi_v<float>, high = std::sin(angle);
  return {{-1.45f * std::cos(angle) - .58f * high, -.34f - .66f * high, -.48f},
          {1, .57f + .34f * high, .29f + .44f * high},
          .35f,
          .68f + .26f * high};
}
} // namespace shop
