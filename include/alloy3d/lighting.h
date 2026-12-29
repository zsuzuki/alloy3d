#pragma once
#include <alloy3d/bounds.h>
#include <cstdint>
#include <cstddef>
#include <memory>
#include <string>

namespace alloy3d
{
enum class PunctualType3D
{
  Point,
  Spot,
  Directional
};

// One node attachment, indexed within a loaded model. The node supplies the
// current pose. A definition can be referenced by more than one node.
struct ModelLight3D
{
  std::string    name;
  size_t         node, definition;
  PunctualType3D type;
  simd_float3    color;
  float          intensity;            // candela (Point/Spot), lux (Directional)
  float          range;                // 0 = unlimited
  float          innerCone, outerCone; // half-angles in radians
};

struct ModelLightSwitch3D
{
  std::string name, light, emitter; // optional extras links, not inferred from names
  int         lightIndex = -1;
  bool        resolved   = false; // Both references are unique and the emitter material is in use.
};

// Opt-in world-space selection. Standalone defaults preserve the original light list.
struct ModelLighting3D
{
  bool     gridEnabled       = false;
  float    cellSize          = 2;   // World units, >= 0.25. May grow for very large scenes.
  float    defaultRange      = 8;   // Only applies to lights with no authored range.
  uint32_t lightsPerCell     = 16;  // 1..32, including GLB directional lights.
  uint32_t pointShadowCount  = 0;   // 0..4 nearest active point lights, requires gridEnabled.
  uint32_t shadowResolution  = 512; // 64..1024 per face
  bool     cachePointShadows = true;
  // Camera distance to the nearest edge of the light sphere / caster bounds.
  // Zero disables each limit. Fade affects local light only, never emission.
  float                  lightCullDistance    = 0;
  float                  lightFadeWidth       = 0;
  float                  shadowCasterDistance = 0;
  // World distance gap to the nearest unshadowed candidate. Zero keeps
  // slot hysteresis. A positive width fades only shadow opacity at a tie.
  float                  pointShadowFadeWidth = 0;
  static ModelLighting3D Game()
  {
    ModelLighting3D result;
    result.gridEnabled      = true;
    result.pointShadowCount = 4;
    return result;
  }
  static ModelLighting3D OpenWorld()
  {
    auto result                 = Game();
    result.lightCullDistance    = 32;
    result.lightFadeWidth       = 6;
    result.shadowCasterDistance = 18;
    return result;
  }
};

struct LightStats3D
{
  size_t enabled = 0, submitted = 0, used = 0, dropped = 0, invalid = 0;
  size_t gridCells = 0, updatedCells = 0, saturatedCells = 0, maxLightsInCell = 0;
  float  effectiveCellSize = 0;
  size_t shadowedLights = 0, updatedShadowFaces = 0, pointShadowDraws = 0;
  size_t distanceCulledLights = 0, fadingLights = 0, distanceCulledCasters = 0;
  bool directionalShadowReused = false;
  simd_float4 nearestPointShadow{}; // world xyz, opacity. Zero when shadowedLights == 0.
};

inline constexpr size_t MaxPunctualLights3D = 64;
inline constexpr size_t MaxGridLights3D     = 4096;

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

// Trilinear R8 volume of ambient visibility. Texel centres are half a cell
// inside the bounds. Upload order: X fastest, then Y, then Z. Zero blocks
// ambient light, 255 admits it. Direct light and emission are independent.
struct SkyVisibility3D
{
  simd_uint3  size       = {0, 0, 0};
  simd_float3 origin     = {0, 0, 0};
  simd_float3 extent     = {1, 1, 1};
  float       strength   = 0; // [0,1], zero bypasses sampling
  float       normalBias = 0; // offset from the surface in world units
};

// Immutable device-local handle. Prepared volumes can be shared between
// floors or rebound without a second CPU-to-texture copy.
struct VisibilityVolume3D;
using VisibilityVolumePtr = std::shared_ptr<const VisibilityVolume3D>;

// Baked diffuse irradiance. Two consecutive RGBA8 grids (X fastest).
// RGB of grid 0 = mean incident radiance, RGB of grid 1 = first directional
// moment of luminance in world space, encoded as 128 + 127 * moment.
// Alpha is reserved. Strength is a linear gain in [0,1]. Y is up.
struct DiffuseProbeGrid3D
{
  simd_uint3  size       = {0, 0, 0};
  simd_float3 origin     = {0, 0, 0};
  simd_float3 extent     = {1, 1, 1};
  float       strength   = 0; // [0,1], zero bypasses sampling
  float       normalBias = 0; // offset from the surface in world units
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

// World-space scalar casters avoid camera-dependent rounding. Cached mode
// skips the entire pass when eligible; immediate geometry, wind, instance
// batches and camera-distance cutoffs conservatively force a redraw.
enum class DirectionalShadowMode3D
{
  Standard,
  WorldSpace,
  CachedWorldSpace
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
  DirectionalShadowMode3D mode = DirectionalShadowMode3D::Standard;
};
} // namespace alloy3d
