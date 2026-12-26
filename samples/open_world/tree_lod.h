#pragma once
#include <alloy3d/lod.h>
#include <alloy3d/model_instance.h>
#include <array>
#include <charconv>
#include <string_view>

namespace open_world
{
struct TreeLodSettings
{
  static constexpr float legacyDistance = 145;
  float                  height         = 0; // zero preserves the original distance switch
  float                  band           = 0;
  float                  shadowDistance = legacyDistance;

  bool enabled() const { return height > 0 || shadowDistance != legacyDistance; }

  void validate() const
  {
    if (!std::isfinite(height) || height < 0 || height > 1 || !std::isfinite(band) || band < 0 ||
        band >= 1 || (band && !height) || !std::isfinite(shadowDistance) || shadowDistance < 0)
      throw std::invalid_argument("invalid tree LOD height, band or shadow distance");
  }
};

inline float LodNumber(std::string_view text)
{
  float value  = 0;
  auto  end    = text.data() + text.size();
  auto  result = std::from_chars(text.data(), end, value);
  if (result.ec != std::errc{} || result.ptr != end || !std::isfinite(value))
    throw std::invalid_argument("invalid LOD number");
  return value;
}

// Valley trees are upright with a ground-level pivot, yaw and uniform scale.
// Measure the detailed tree once; changing levels must not change the metric.
struct TreeHeight
{
  float center = 0, radius = 0;

  float farWeight(const alloy3d::CameraData &camera, const alloy3d::ModelInstance &tree,
                  const TreeLodSettings &lod) const
  {
    auto point = tree.position;
    point.y += center * tree.scale.y;
    const float height     = alloy3d::ProjectedHeight3D(camera, point, radius * tree.scale.y);
    const auto  transition = alloy3d::SelectLod3D(height, std::array{lod.height}, lod.band);
    return transition.nearLevel ? 1.f : transition.farWeight;
  }
};
} // namespace open_world
