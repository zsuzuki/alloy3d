#pragma once
#include <filesystem>
#include <span>
#include <simd/simd.h>

namespace van
{
struct Camera
{
  simd_float3 eye, aim;
  float       fov;
};
struct DrawTime
{
  double upload, submit, gpu;
  size_t draws;
};
class Street
{
  struct Scene;
  Scene *scene;

public:
  Street(const std::filesystem::path &out, const std::filesystem::path &resources, int w, int h);
  ~Street();
  Street(const Street &)             = delete;
  Street  &operator=(const Street &) = delete;
  DrawTime draw(const Camera &c, float x, bool lights, float gain, std::span<const uint8_t> grid,
                bool capture = false);
};
} // namespace van
