#pragma once
#include <alloy3d/model_instance.h>
#include <array>
#include <cstdint>
#include <cstdlib>
#include <optional>
#include <vector>

namespace open_world
{
// Cache the expensive terrain and building tests, including rejected locations.
// A slot has exactly one owner in any Side x Side window. Iterate in world order
// so a different approach to the same area never changes the submission order.
class GrassWindow
{
  static constexpr int                          Radius = 23, Side = 2 * Radius + 1;
  std::array<std::optional<float>, Side * Side> heights_{};
  std::optional<simd_int2>                      center_;
  std::vector<alloy3d::ModelInstance>           plants_;

  static int Slot(int x) { return (x % Side + Side) % Side; }

public:
  const auto &Plants() const { return plants_; }
  size_t      Bytes() const
  {
    return sizeof(heights_) + plants_.capacity() * sizeof(alloy3d::ModelInstance);
  }

  template <class Sample> size_t Update(simd_int2 cell, bool invalidate, Sample sample)
  {
    if (!invalidate && center_ && simd_equal(*center_, cell))
      return 0;
    plants_.clear();
    size_t sampled = 0;
    for (int z = cell.y - Radius; z <= cell.y + Radius; ++z)
      for (int x = cell.x - Radius; x <= cell.x + Radius; ++x)
      {
        uint32_t hash = uint32_t(x) * 73856093u ^ uint32_t(z) * 19349663u;
        hash ^= hash >> 13;
        hash *= 1274126177u;
        const float px     = x * 3.f + float(hash & 255) / 255 * 2,
                    pz     = z * 3.f + float((hash >> 8) & 255) / 255 * 2;
        auto       &height = heights_[Slot(z) * Side + Slot(x)];
        if (invalidate || !center_ || std::abs(x - center_->x) > Radius ||
            std::abs(z - center_->y) > Radius)
        {
          height = sample(px, pz);
          ++sampled;
        }
        if (!height)
          continue;
        auto &plant      = plants_.emplace_back();
        plant.position   = {px, *height - .04f, pz};
        plant.rotation.y = float((hash >> 16) & 255) / 255 * 6.2831853f;
        float scale      = .7f + float((hash >> 24) & 255) / 255 * .6f;
        plant.scale      = {scale, scale, scale};
      }
    center_ = cell;
    return sampled;
  }
};
} // namespace open_world
