#pragma once
#include "light_grid.h"
#include <alloy3d/visibility.h>
#include <array>
#include <cmath>
#include <span>

namespace alloy3d::metal
{
// The depth array is accessed exclusively by GPU commands on the renderer's
// ordered queue. Unlike CPU-written light buffers, it does not need three copies.
class PointShadowCache
{
  struct Caster
  {
    uint64_t      revision = 0; // Zero reserves a skipped part.
    simd_float4x4 model;
    simd_float4   uv;
    simd_float2   coverage;
    Bounds3D      world;
    bool          dynamic;
    unsigned      anisotropy;
  };
  std::vector<Caster>        casters_;
  size_t                     cursor_ = 0;
  std::vector<Bounds3D>      dirty_;
  bool                       redraw_ = true;
  std::array<simd_float4, 4> slots_{};
  id<MTLTexture>             depth_ = nil;
  void                       mark(const Bounds3D &b)
  {
    if (!b.isValid())
      redraw_ = true;
    else
      dirty_.push_back(b);
  }

public:
  PointShadowCache()                                    = default;
  PointShadowCache(const PointShadowCache &)            = delete;
  PointShadowCache &operator=(const PointShadowCache &) = delete;
  ~PointShadowCache() { [depth_ release]; }
  id<MTLTexture> texture() const { return depth_; }
  void           clear()
  {
    [depth_ release];
    depth_ = nil;
    slots_ = {};
    casters_.clear();
    dirty_.clear();
  }
  void begin(bool force)
  {
    redraw_ = force;
    cursor_ = 0;
    dirty_.clear();
  }
  // Preserve the ordinal of later parts when a placement crosses the cutoff.
  // A disappearing caster only invalidates its previous bounds once.
  void skip(size_t count)
  {
    const size_t end = cursor_ + count;
    if (end > casters_.size())
      casters_.resize(end);
    while (cursor_ < end)
    {
      auto &old = casters_[cursor_++];
      if (old.revision)
        mark(old.world);
      old.revision = 0;
    }
  }
  void track(uint64_t revision, const simd_float4x4 &model, simd_float4 uv, simd_float2 coverage,
             unsigned anisotropy, const Bounds3D &bounds, bool dynamic)
  {
    const auto index = cursor_++;
    if (index < casters_.size())
    {
      const auto &old = casters_[index];
      if (!dynamic && !old.dynamic && anisotropy == old.anisotropy && revision == old.revision &&
          simd_equal(old.model, model) && simd_all(uv == old.uv) &&
          simd_all(coverage == old.coverage))
        return;
      if (old.revision)
        mark(old.world);
    }
    else
      casters_.emplace_back();
    auto &caster = casters_[index];
    caster       = {revision, model, uv, coverage, bounds.transformed(model), dynamic, anisotropy};
    mark(caster.world);
  }

  template <class Render>
  bool encode(id<MTLDevice> device, const ModelLighting3D &settings, const LightGrid &grid,
              std::span<PunctualUniforms> lights, simd_float3 eye, LightStats3D &stats,
              Render render)
  {
    for (size_t i = cursor_; i < casters_.size(); ++i)
      if (casters_[i].revision)
        mark(casters_[i].world);
    casters_.resize(cursor_);
    std::vector<std::pair<float, size_t>> candidates;
    for (size_t i = 0; i < lights.size(); ++i)
    {
      auto &l  = lights[i];
      l.shadow = {};
      // Point lights have zero axis. A spotlight can also have a very narrow cone.
      if (grid.selected(i) && l.position.w > 0 && simd_all(l.direction.xyz == 0.f) &&
          simd_all(simd_abs(l.position.xyz) < 16777216.f))
      {
        float distance = simd_distance_squared(l.position.xyz, eye);
        // A faded handover must switch at the actual distance tie.
        if (!settings.pointShadowFadeWidth)
          for (auto p : slots_)
            if (simd_all(p == l.position))
            {
              distance *= .81f;
              break;
            }
        candidates.emplace_back(distance, i);
      }
    }
    const auto count = std::min<size_t>(settings.pointShadowCount, candidates.size());
    if (!count)
    {
      clear();
      return true;
    }
    const bool fade = settings.pointShadowFadeWidth > 0 && count < candidates.size();
    std::partial_sort(candidates.begin(), candidates.begin() + count + fade, candidates.end());
    stats.shadowedLights = count;
    if (!depth_ || depth_.width != settings.shadowResolution ||
        depth_.arrayLength != settings.pointShadowCount * 6)
    {
      auto desc =
          [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                             width:settings.shadowResolution
                                                            height:settings.shadowResolution
                                                         mipmapped:NO];
      desc.textureType = MTLTextureType2DArray;
      desc.arrayLength = settings.pointShadowCount * 6;
      desc.storageMode = MTLStorageModePrivate;
      desc.usage       = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      auto texture     = [device newTextureWithDescriptor:desc];
      if (!texture)
        throw std::bad_alloc();
      [depth_ release];
      depth_ = texture;
      slots_ = {};
    }
    // Reuse by world position and far plane, not by selection order.
    std::array<int, 4> assignment{-1, -1, -1, -1};
    for (int pass = 0; pass < 2; ++pass)
      for (int i = 0; i < count; ++i)
      {
        if (std::find(assignment.begin(), assignment.end(), i) != assignment.end())
          continue;
        for (unsigned k = 0; k < settings.pointShadowCount; ++k)
          if (assignment[k] < 0 &&
              (pass || simd_all(slots_[k] == lights[candidates[i].second].position)))
          {
            assignment[k] = i;
            break;
          }
      }
    for (unsigned k = 0; k < settings.pointShadowCount; ++k)
    {
      if (assignment[k] < 0)
      {
        slots_[k] = {};
        continue;
      }
      auto       &light     = lights[candidates[assignment[k]].second];
      const auto  pos       = light.position.xyz;
      // The cone axis is zero on point lights. Keep this factor in the
      // unused cone scale, including on frames reusing all six faces.
      light.direction.w = 1;
      if (fade)
      {
        const float gap = std::sqrt(candidates[count].first) -
                          std::sqrt(candidates[assignment[k]].first);
        const float t = std::clamp(gap / settings.pointShadowFadeWidth, 0.f, 1.f);
        light.direction.w = t * t * (3.f - 2.f * t);
      }
      if (!assignment[k])
        stats.nearestPointShadow = simd_make_float4(pos, light.direction.w);
      const float farPlane  = 1.f / light.position.w;
      const float nearPlane = std::min(.03f, .1f * farPlane);
      bool        refresh   = redraw_ || !simd_all(slots_[k] == light.position);
      CameraData  camera;
      camera.buildPerspective(float(M_PI_2), 1, nearPlane, farPlane);
      auto projection = camera.getProjectionMatrix();
      light.shadow = {float(k * 6 + 1), -projection.columns[2].z, projection.columns[3].z, .0001f};
      if (!refresh && dirty_.empty())
        continue;
      for (unsigned face = 0; face < 6; ++face)
      {
        simd_float3 d{};
        d[face / 2] = face % 2 ? -1.f : 1.f;
        camera.buildModelView(
            pos, pos + d, face / 2 == 1 ? simd_float3{0, 0, d.y} : simd_float3{0, -1, 0});
        Frustum3D frustum(camera);
        if (!refresh && std::none_of(dirty_.begin(),
                                     dirty_.end(),
                                     [&](const auto &b) { return frustum.intersects(b); }))
          continue;
        if (!render(camera, depth_, 6 * k + face))
        {
          clear();
          return false;
        }
        ++stats.updatedShadowFaces;
      }
      slots_[k] = light.position;
    }
    return true;
  }
};
} // namespace alloy3d::metal
