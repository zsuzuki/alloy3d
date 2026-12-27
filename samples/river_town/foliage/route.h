#pragma once
#include "walk.h"

namespace foliage
{
// One continuous eye-level walk. The app advances two 120 Hz steps per 60 Hz frame.
// Positions go through the viewer's GLB collision queries, including the bridge and doorstep.
class Route
{
  struct Leg
  {
    const char *area;
    int         ticks;
    float       x, z, yaw, pitch;
  };
  static constexpr Leg start{"bridge", 0, town::Start.x, town::Start.z, 0, .053f};
  static constexpr Leg legs[] = {
      {"bridge", 480, 0, 18, -.08f, .12f},
      {"bridge", 324, 0, 10.61f, -.92f, .26f},
      {"canopy", 228, -5.3f, 10.61f, -.65f, .88f},
      {"canopy", 36, -5.3f, 10.05f, -.48f, .99f},
      {"canopy", 84, -5.3f, 10.61f, -.12f, .58f},
      {"canopy", 228, 0, 10.61f, .31f, .06f},
      {"square", 264, 0, 4.6f, 1.05f, .08f},
      {"square", 300, 6.82f, 4.6f, .52f, .33f},
      {"shade", 144, 6.82f, 1.3f, 1.12f, .91f},
      {"shade", 228, 6.82f, -3.96f, 1.58f, .03f},
      {"shop", 288, 13.4f, -3.96f, 1.47f, .04f},
      {"shop", 252, 13.4f, -3.96f, -1.55f, -.09f},
      {"shop", 288, 6.82f, -3.96f, -2.23f, .19f},
      {"return", 372, 6.82f, 4.6f, -3.75f, .14f},
      {"return", 300, 0, 4.6f, -4.73f, .16f},
      {"return", 264, 0, 10.61f, -3.14f, .06f},
  };
  int       leg = 0, tick = 0;
  town::Vec foot = town::Start;

public:
  static constexpr int warmup = 60;
  static constexpr int duration()
  {
    int total = 0;
    for (auto &s : legs)
      total += s.ticks;
    return total;
  }
  const char *area = start.area;
  town::Vec   eye{start.x, town::EyeHeight, start.z};
  town::Vec   look = eye + town::Vec{0, sinf(start.pitch), -cosf(start.pitch)};

  void step(const town::Streets &streets)
  {
    const Leg  &a  = leg ? legs[leg - 1] : start;
    const Leg  &b  = legs[leg];
    const float u  = float(++tick) / b.ticks;
    const float dx = std::lerp(a.x, b.x, u) - foot.x, dz = std::lerp(a.z, b.z, u) - foot.z;
    const char *hit = "floor";
    if (hypotf(dx, dz) > .04f || !streets.walk(foot, dx, dz, &hit))
      throw std::runtime_error(std::string("walk blocked at ") + b.area + " by " + hit);
    area = b.area;
    eye  = {foot.x, eye.y + (foot.y + town::EyeHeight - eye.y) * (1 - expf(-21.f / 120)), foot.z};
    const float s   = u * u * (3 - 2 * u);
    const float yaw = std::lerp(a.yaw, b.yaw, s), pitch = std::lerp(a.pitch, b.pitch, s);
    look = eye + town::Vec{sinf(yaw) * cosf(pitch), sinf(pitch), -cosf(yaw) * cosf(pitch)};
    if (tick == b.ticks)
    {
      tick = 0;
      ++leg;
    }
  }
};
} // namespace foliage
