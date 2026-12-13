#pragma once
namespace alloy3d
{
// One horizontal plane in world space. Zero strength skips the reflection pass.
// Mark only the ground draws with ModelVisibility3D::planarReceiver.
struct PlanarReflection3D
{
  float strength        = 0; // [0,1]
  float height          = 0;
  float resolutionScale = .5f;  // [.125,1] per dimension
  float roughness       = .35f; // [0,1], zero for still water
  float time            = 0;    // seconds, controls the surface ripples
  float maxDistance     = 0;    // optional reflected camera far plane, 0 inherits scene depth
};

// Optional opaque scene lookup on BLEND/faded models. Requires RenderOptions.sceneEffects.
struct ModelScreenSpace3D
{
  float refraction       = 0;   // [0,1]
  float refractionPixels = 8;   // [0,128], normal-based screen offset
  float reflection       = 0;   // [0,1], dielectric Fresnel multiplier
  float maxDistance      = 24;  // (0,1000], view-space ray distance
  float thickness        = .5f; // (0,10], depth intersection tolerance
};
} // namespace alloy3d
