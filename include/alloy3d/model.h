//
// Copyright 2024 Y.Suzuki(wave.suzuki.z@gmail.com)
//
#pragma once

#include <alloy3d/bounds.h>
#include <alloy3d/jobs.h>
#include <alloy3d/lighting.h>
#include <cmath>
#include <cstddef>
#include <simd/simd.h>
#include <simd/vector_make.h>
#include <string>
#include <string_view>
#include <span>

namespace alloy3d
{

// Process-wide model texture cache. Set a positive byte budget before loading
// models (default 512 MiB, zero is ignored). Live models keep their textures.
// The budget is an eviction hint, not a limit on total GPU memory.
void SetModelTextureCacheLimit(std::size_t bytes);
struct ModelTextureCacheStats
{
  std::size_t limitBytes;
  std::size_t created; // Successful creations since process start, excluding reuse.
};
ModelTextureCacheStats GetModelTextureCacheStats();

// Absolute model-space node pose, before DrawModel3D placement (not a skin matrix).
struct RigPoseOverride
{
  std::size_t index;
  simd_float4x4 transform;
};

class Model
{
public:
  Model()          = default;
  virtual ~Model() = default;

  virtual bool IsLoaded() const = 0;
  // Model-space AABB of the current pose, before DrawModel3D placement.
  // On-demand CPU query. Active morphs use temporary mesh-space vertices.
  // Does not read back the rendered image or mutate in-flight frame buffers.
  // False (and unchanged output) when unavailable, including custom implementations.
  virtual bool        GetBounds(Bounds3D &bounds) const { return false; }
  virtual std::span<const ModelLight3D>       Lights() const { return {}; }
  virtual std::span<const ModelLightSwitch3D> LightSwitches() const { return {}; }
  // Return -1 for missing, empty or ambiguous names.
  int LightIndex(std::string_view name) const
  {
    int  result = -1;
    auto lights = Lights();
    for (size_t i = 0; !name.empty() && i < lights.size(); ++i)
      if (lights[i].name == name)
      {
        if (result >= 0)
          return -1;
        result = int(i);
      }
    return result;
  }
  // Toggle an explicit extras link. Unresolved links leave both states unchanged.
  virtual bool SetLightSwitch(size_t index, bool enabled) { return false; }
  // Per-instance multiplier. Zero disables without modifying the asset.
  virtual bool        SetLightMultiplier(size_t index, float multiplier) { return false; }
  virtual std::size_t AnimationCount() const = 0;
  virtual std::string AnimationName(std::size_t index) const = 0;
  virtual float AnimationDuration(std::size_t index) const = 0;
  virtual std::size_t CurrentAnimationIndex() const = 0;
  virtual float CurrentAnimationDuration() const = 0;
  virtual void SetAnimation(std::size_t index) = 0;
  virtual bool SetAnimation(std::string_view name) = 0;
  // Non-finite times or blend weights leave the selected clip, time and pose unchanged.
  virtual void SetAnimationTime(float seconds) = 0;
  virtual void SetAnimationBlend(std::size_t animationA,
                                 float timeASeconds,
                                 std::size_t animationB,
                                 float timeBSeconds,
                                 float weight) = 0;

  virtual std::size_t RigCount() const = 0;
  virtual std::string RigName(std::size_t index) const = 0;
  virtual int RigIndex(std::string_view name) const = 0;
  virtual bool RigTransform(std::size_t index, simd_float4x4 &transform) const = 0;
  // Replace the previous correction of the sampled/blended pose. Unspecified
  // children retain their animation-local transform and follow corrected parents.
  // On arms tagged with extras.alloy3dElbowV1, overriding the forearm also
  // drives its three helper joints. Explicit helper overrides take precedence.
  // Empty input restores the sampled pose; the next animation update also clears
  // corrections. Changes are per instance and affect skinning, bounds and shadows.
  // Invalid indices, duplicate nodes or non-finite/non-affine matrices reject the
  // entire batch without changing the pose. Unsupported implementations return false.
  virtual bool ApplyRigPoseOverrides(std::span<const RigPoseOverride>) { return false; }
  // Opt in for a single asset containing independent skinned hierarchies.
  // Returns partitions used, or zero for an invalid request.
  virtual std::size_t UpdatePose(JobSystem &, float seconds)
  {
    if (!IsLoaded() || !std::isfinite(seconds))
      return 0;
    SetAnimationTime(seconds);
    return 1;
  }
  bool RigPosition(std::size_t index, simd_float3 &position) const
  {
    simd_float4x4 transform{};
    if (!RigTransform(index, transform))
    {
      return false;
    }
    position = simd_make_float3(transform.columns[3].x, transform.columns[3].y, transform.columns[3].z);
    return true;
  }
  // A model can load successfully with a missing or invalid texture. Instances
  // inherit this diagnostic. Implementations without diagnostics return false.
  virtual bool TextureLoadFailed() const { return false; }
};

inline constexpr std::size_t ParallelPoseThreshold = 12;

struct ModelPoseUpdate
{
  Model *model;
  float  seconds;
};

// One independently mutable instance per entry. Borrowed until return.
// Empty or invalid input (null/unloaded, non-finite time, duplicate model)
// returns zero without changing any pose. Otherwise returns the partition count.
std::size_t UpdateModelPoses(JobSystem &jobs, std::span<const ModelPoseUpdate> poses);

} // namespace alloy3d
