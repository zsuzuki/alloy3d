#pragma once
#include <cstdint>

namespace alloy3d
{
struct RenderOptions
{
  // Requested at launch. 1 (default), 2, 4 or 8 samples per pixel.
  // The bundled host falls back to the highest supported count <= this value.
  uint32_t sampleCount = 1;
  // Optional linear RGBA16Float scene target, tone mapped before the 2D overlay.
  bool hdr = false;
  // Opaque color/depth snapshots for soft particles and screen-space surfaces; requires HDR.
  bool sceneEffects = false;
  // A request to MTKView, not a guarantee. Zero preserves the view's default.
  uint32_t preferredFPS = 0;
};
} // namespace alloy3d
