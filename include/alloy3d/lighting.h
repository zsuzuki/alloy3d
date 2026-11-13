#pragma once
#include <alloy3d/bounds.h>
#include <cstdint>
#include <string>

namespace alloy3d
{
struct ModelTransmission3D
{
  // Thin-surface backlighting; does not change alpha or refract the background.
  float       strength = 0;         // Finite [0,1], zero disables.
  simd_float3 color    = {1, 1, 1}; // Finite linear RGB [0,1].
};

struct ModelMaterialDetail3D
{
  // Optional glTF metallic/roughness and occlusion. Direct GGX for metals; optional global IBL.
  // Disabled preserves the legacy diffuse/highlight response. Emission is always read.
  bool enabled = false;
};

struct ImageBasedLight3D
{
  bool enabled = false;
  // Absolute or bundle-relative baked .ibl path. See docs/image_based_light.md.
  std::string environment;
  float intensity = 1; // Finite [0,16], linear radiance multiplier.
  float rotation = 0; // Finite yaw in radians, about world +Y.
};

struct ModelHighlight3D
{
  // Blinn-Phong specular light. Zero strength disables it; no effect on Unlit materials.
  float strength  = 0;  // Finite [0,1].
  float shininess = 32; // Finite [1,128]; larger means a narrower highlight.
};

struct Fog3D
{
  bool enabled = false;
  // Linear RGB. Distance is camera-forward depth in world units, not radial distance.
  simd_float3 color = {.5f, .6f, .7f};
  float       start = 10;
  float       end   = 100;
};

struct HemisphereLight3D
{
  bool enabled = false;
  // Replaces DirectionalLight3D::ambient when enabled. Linear RGB and intensity in [0,1].
  simd_float3 skyColor    = {.65f, .8f, 1};
  simd_float3 groundColor = {.3f, .25f, .2f};
  simd_float3 up          = {0, 1, 0}; // Finite, nonzero world-space direction.
  float       intensity   = .35f;
};

struct HeightFog3D
{
  bool        enabled    = false;
  simd_float3 color      = {.5f, .6f, .7f}; // Linear RGB [0,1].
  float       density    = .02f;            // Extinction per world unit at baseHeight, [0,1].
  float       baseHeight = 0;
  float       falloff    = .5f; // Exponential density falloff per upward world unit, [0,100].
  float       maxOpacity = .8f; // [0,1].
};

struct DirectionalLight3D
{
  // World-space direction in which light travels. Finite, nonzero.
  simd_float3 direction = {-.4f, -.8f, -.6f};
  simd_float3 color     = {1, 1, 1};
  float       ambient   = .25f;
  float       diffuse   = .85f;
};

struct DirectionalShadow3D
{
  bool enabled = false;
  // Square depth map, allocated lazily for each of three frame pages. 64..4096.
  uint32_t resolution = 1024;
  // World-space region containing both casters and receivers. No automatic scene scan.
  Bounds3D bounds{{-10, -10, -10}, {10, 10, 10}};
  // Bias in normalized light depth. Valid range [0, 0.1].
  float depthBias = .001f;
  // Caster slope bias, [0,8]; 0 disables. Internal normalized depth clamp is 0.01.
  float slopeScale   = 2.0f;
  float filterRadius = 0;     // 0: hardware PCF; (0,4]: 3x3 PCF radius in texels.
  bool  stabilize    = false; // Snap light-space center to the shadow texel grid.
};
} // namespace alloy3d
