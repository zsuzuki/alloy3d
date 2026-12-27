#pragma once
#include <simd/simd.h>

namespace alloy3d
{
// Select color visibility and shadow casting independently (per draw).
struct ModelVisibility3D
{
  bool visible    = true;
  bool castShadow = true;
  // Background models use a separate projection, drawn before foreground depth.
  // They do not cast or receive shadows or scene fog. Default preserves old draws.
  bool background = false;
  bool planarReceiver = false; // lit, opaque, upward-facing surfaces within 1 cm of the plane
  bool reflectInPlane = true;  // include in the reflected scene
  bool occluded = false;       // skip only the main view, preserve reflections and shadows
};

// Background uses the current camera view, field of view and aspect ratio.
// Foreground near/far planes and depth precision remain unchanged.
struct BackgroundProjection3D
{
  float nearPlane = 1;
  float farPlane = 6000;
};

// One placement of a model. Rotations use radians, as in DrawModel3D.
// color.w is an application fade applied after glTF alpha-mode/cutoff rules.
struct ModelInstance
{
  simd_float3 position = {0, 0, 0};
  simd_float3 rotation = {0, 0, 0};
  simd_float3 scale    = {1, 1, 1};
  simd_float4 color    = {1, 1, 1, 1};
  // Dither coverage interval in [0,1]. Complementary intervals crossfade without blending.
  simd_float2 coverage = {0, 1};
};
} // namespace alloy3d
