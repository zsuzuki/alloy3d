#pragma once

#include <filesystem>
#include <span>
#include <string>

// Small interface between the non-ARC Alloy3D offscreen harness and the ARC predictor.
namespace room
{
struct RenderTime
{
  double upload, gpu;
  size_t draws, lights;
};
class Renderer
{
  struct Scene;
  Scene *scene;

public:
  Renderer(const std::filesystem::path &root, const std::filesystem::path &resources,
           const std::string &room);
  ~Renderer();
  Renderer(const Renderer &)             = delete;
  Renderer  &operator=(const Renderer &) = delete;
  RenderTime draw(float shift, int mask, int view, float phase, std::span<const uint8_t> texels,
                  float strength, const std::filesystem::path &save = {});
};
} // namespace room
