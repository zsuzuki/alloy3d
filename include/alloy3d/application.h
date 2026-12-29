//
// Copyright 2024 Y.Suzuki(wave.suzuki.z@gmail.com)
//
#pragma once
#include <alloy3d/post_processing.h>
#include <alloy3d/render_options.h>

#include <alloy3d/lighting.h>
#include <alloy3d/sunlight_mask.h>
#include <alloy3d/model.h>
#include <alloy3d/model_instance.h>
#include <alloy3d/model_screen_space.h>
#include <alloy3d/model_shader.h>
#include <alloy3d/model_texture.h>
#include <alloy3d/model_wind.h>
#include <alloy3d/occlusion.h>
#include <alloy3d/render_memory.h>
#include <alloy3d/sprite.h>
#include <memory>
#include <functional>
#include <simd/vector_types.h>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace alloy3d
{

class CameraData;

enum class TextAlign3D
{
  LeftBottom = 0,
  CenterBottom,
  RightBottom,
};

//
class ApplicationContext
{

public:
  // Submit drawing and resource/animation changes from the application callbacks.
  // Concurrent rendering or mutation of a context/model is not supported.
  // Transient vertex storage grows on demand and reuses its peak capacity.
  ApplicationContext()          = default;
  virtual ~ApplicationContext() = default;

  // info
  virtual float ContentScale() const = 0;

  // Optional hooks for custom contexts; implemented by the bundled Metal host.
  virtual void              SetTextCacheBudget(TextCacheBudget budget) {}
  // Most recently completed GPU frame, or zero when unavailable. Does not wait for the GPU.
  virtual double            GetGpuMilliseconds() const { return 0; }
  virtual RenderMemoryStats GetRenderMemoryStats() const { return {}; }
  // Clear caches now and release vertex pages when next safe to reuse. Queued
  // draws remain valid. Does not unload models or wait synchronously for the GPU.
  virtual void ReleaseUnusedMemory() {}

  // text
  virtual void Print(std::string_view msg, float x, float y)                     = 0;
  virtual void SetTextColor(float red, float green, float blue, float alpha)     = 0;
  virtual void SetTextFont(std::string_view fontName)                            = 0;
  virtual void SetTextFontSize(float fontSize)                                   = 0;
  virtual void SetTextFontColor(float red, float green, float blue, float alpha) = 0;

  // 2D
  // Opt in to unified painter order for this frame: lower priorities first;
  // equal priorities preserve submission order across shapes, sprites and text.
  // Applies to subsequent submissions. Calling this even with 0 enables ordering
  // for all queued draws (earlier draws have priority 0). Resets after rendering
  // or discarding a frame. Without a call, legacy fill/line/sprite/text order is
  // preserved. Custom contexts may return false when unsupported.
  virtual bool SetDrawPriority2D(int priority) { return false; }
  virtual void DrawLine(simd_float2 from, simd_float2 to, simd_float4 color)                    = 0;
  virtual void DrawRect(simd_float2 from, simd_float2 to, simd_float4 color)                    = 0;
  virtual void DrawRoundRect(simd_float2 from, simd_float2 to, float radius, simd_float4 color) = 0;
  virtual void FillRect(simd_float2 from, simd_float2 to, simd_float4 color)                    = 0;
  virtual void FillRoundRect(simd_float2 from, simd_float2 to, float radius, simd_float4 color) = 0;
  virtual void DrawPolygon(simd_float2 pos, float rad, float rot, int sides, simd_float4 color) = 0;
  virtual void FillPolygon(simd_float2 pos, float rad, float rot, int sides, simd_float4 color) = 0;

  using SpritePtr                                   = std::shared_ptr<Sprite>;
  virtual SpritePtr CreateSprite(std::string fname) = 0;
  virtual void      DrawSprite(SpritePtr spr)       = 0;

  // 3D
  virtual CameraData &GetCamera() = 0;

  // Compile once (e.g. Start), then reuse. Returns null with diagnostics on failure.
  // Source defines float3 alloy3dShade(ModelSurface s, float4 parameters).
  virtual ModelShaderPtr CreateModelShader(std::string_view source, std::string &diagnostics)
  {
    diagnostics = "Model surface shaders are unsupported by this context";
    return {};
  }
  // Source defines ModelMaterial alloy3dMaterial(ModelMaterial m, ModelMaterialContext c, float4
  // p). Edits material inputs before the library's lighting, shadows and fog.
  virtual ModelShaderPtr CreateModelMaterialShader(std::string_view source,
                                                   std::string     &diagnostics)
  {
    diagnostics = "Model material shaders are unsupported by this context";
    return {};
  }
  // Create once. Unmatched materials use fallback and the SetModelShader parameters.
  // Empty names, duplicate keys, nested sets and foreign shaders are rejected.
  virtual ModelShaderPtr CreateModelShaderSet(std::span<const ModelMaterialStyle3D> styles,
                                              ModelShaderPtr fallback = {})
  {
    return {};
  }
  // Persistent model draw state; handle and parameters are copied at submission.
  // Null restores built-in shading. Returns false for foreign/unsupported shaders
  // or non-finite parameters, leaving the previous state intact.
  virtual bool SetModelShader(ModelShaderPtr shader, simd_float4 parameters = {0, 0, 0, 0})
  {
    return !shader;
  }
  // Persistent model draw state, copied at submission (also for an instance batch).
  // Default strength is zero. Invalid settings throw without changing state.
  virtual bool SetModelHighlight3D(const ModelHighlight3D &highlight) { return false; }
  virtual bool SetModelMaterialDetail3D(const ModelMaterialDetail3D &detail) { return false; }
  virtual bool SetModelTransmission3D(const ModelTransmission3D &transmission) { return false; }
  // Per-draw dither interval, default [0,1]. Instances provide their own interval.
  // Available when RenderOptions.hdr was enabled at launch.
  virtual bool SetPostProcessing3D(const PostProcessing3D &settings) { return false; }
  // One horizontal plane. Requires HDR. A zero strength disables the extra pass.
  virtual bool SetPlanarReflection3D(const PlanarReflection3D &settings) { return false; }
  virtual bool SetModelScreenSpace3D(const ModelScreenSpace3D &settings) { return false; }
  // Fade BLEND surfaces near opaque geometry; world-space distance, 0 disables.
  virtual bool SetModelSoftParticles3D(float distance) { return false; }
  virtual bool SetModelVisibility3D(const ModelVisibility3D &visibility) { return false; }
  // Frame-level background projection. Finite positive near < far; invalid settings throw.
  virtual bool SetBackgroundProjection3D(const BackgroundProjection3D &projection) { return false; }
  virtual bool SetModelWind3D(const ModelWind3D &wind) { return false; }
  virtual bool SetModelCoverage3D(simd_float2 interval) { return false; }
  // Frame-level conservative color-pass culling. Shadow casters remain submitted.
  virtual bool SetFrustumCulling3D(bool enabled) { return false; }
  // Optional light-frustum culling; preserves off-camera casters. Default disabled.
  virtual bool SetShadowCulling3D(bool enabled) { return false; }
  // Frame-level batching after sorting. Both optimizations default to disabled.
  virtual bool SetTransparentBatching3D(bool enabled) { return false; }

  // Transform base-color UVs, including MASK shadow coverage and custom surface UVs.
  // Identity by default. Invalid values throw without changing state in the bundled host.
  virtual bool SetModelTextureTransform3D(const ModelTextureTransform3D &transform)
  {
    return false;
  }
  // Per-draw base-color sampling, including MASK shadows. Default anisotropy is 1.
  virtual bool SetModelTextureSampling3D(const ModelTextureSampling3D &sampling) { return false; }
  virtual bool SetModelNormalMapping3D(const ModelNormalMapping3D &mapping) { return false; }

  // Direction the light travels, in world coordinates.
  virtual void SetLight3D(simd_float3 direction, float ambient, float diffuse) = 0;
  // Finite color/ambient/diffuse in [0,1]. Bundled host validates transactionally.
  virtual void SetDirectionalLight3D(const DirectionalLight3D &light)
  {
    SetLight3D(light.direction, light.ambient, light.diffuse);
  }
  // Returns false on unsupported custom contexts; bundled host throws on invalid settings.
  virtual bool SetDirectionalShadow3D(const DirectionalShadow3D &shadow) { return false; }
  // Upload once, then pass an empty span to adjust settings or disable.
  virtual bool SetSkyVisibility3D(const SkyVisibility3D &settings, std::span<const uint8_t> texels = {}) { return false; }
  // The loader owns its device and may run after this call on a worker.
  // It consumes the supplied bytes before returning. Bind only on the
  // render thread of the same device. Passing nullptr unbinds the volume.
  using VisibilityVolumeLoader =
      std::function<VisibilityVolumePtr(const SkyVisibility3D &, std::span<const uint8_t>)>;
  virtual VisibilityVolumeLoader CreateVisibilityVolumeLoader() { return {}; }
  virtual bool SetSkyVisibilityVolume3D(const VisibilityVolumePtr &volume) { return false; }
  // Optional, independent attenuation of diffuse and specular IBL alone.
  virtual bool SetImageBasedLightVisibility3D(const VisibilityVolumePtr &volume) { return false; }
  virtual bool SetDiffuseProbeGrid3D(const DiffuseProbeGrid3D &settings, std::span<const uint8_t> texels = {}) { return false; }
  // Upload immutable R8 texels once. Empty texels retain the tile. Default OFF.
  // A changed light direction disables the tile at render time.
  virtual bool SetSunlightMask3D(const SunlightMask3D &mask, std::span<const uint8_t> texels = {}) { return false; }
  // Persistent per-model ground receiver flag, copied at submission. Default false.
  virtual bool SetModelSunlightReceiver3D(bool receiver) { return false; }
  // Persistent scene state, evaluated at render time like the directional light.
  // Returns false on unsupported contexts. Invalid settings throw without changing state.
  virtual bool SetFog3D(const Fog3D &fog) { return false; }
  virtual bool SetHeightFog3D(const HeightFog3D &fog) { return false; }
  // Optional, default-disabled model environment light. Throws on invalid asset/settings.
  virtual bool SetImageBasedLight3D(const ImageBasedLight3D &) { return false; }
  virtual bool SetHemisphereLight3D(const HemisphereLight3D &light) { return false; }
  virtual void DrawLine3D(simd_float3 from, simd_float3 to, simd_float4 color)            = 0;
  virtual void DrawTriangle3D(simd_float3 p0, simd_float3 p1, simd_float3 p2,
                              simd_float4 color)                                          = 0;
  virtual void DrawPlane3D(simd_float3 p0, simd_float3 p1, simd_float3 p2, simd_float3 p3,
                           simd_float4 color)                                             = 0;
  virtual void DrawSphere3D(simd_float3 center, float radius, simd_float4 color, int slices = 24,
                            int stacks = 12)                                              = 0;
  virtual void DrawBox3D(simd_float3 center, simd_float3 size, simd_float4 color)         = 0;
  virtual void DrawBox3D(simd_float3 center, simd_float3 size, float rotationY,
                         simd_float4 color)                                               = 0;
  virtual void DrawBox3D(simd_float3 center, simd_float3 size, simd_float3 rotation,
                         simd_float4 color)                                               = 0;
  virtual void DrawCylinder3D(simd_float3 center, float radius, float height, simd_float4 color,
                              int segments = 24)                                          = 0;
  virtual void DrawCylinder3D(simd_float3 center, float radius, float height, simd_float3 rotation,
                              simd_float4 color, int segments = 24)                       = 0;
  virtual void DrawCone3D(simd_float3 center, float radius, float height, simd_float4 color,
                          int segments = 24)                                              = 0;
  virtual void DrawCone3D(simd_float3 center, float radius, float height, simd_float3 rotation,
                          simd_float4 color, int segments = 24)                           = 0;
  virtual void DrawCone3D(simd_float3 center, simd_float3 direction, float radius, float height,
                          simd_float4 color, int segments = 24)                           = 0;
  virtual void DrawText3D(std::string_view msg, simd_float3 position, float lineHeight,
                          simd_float4 color, TextAlign3D align = TextAlign3D::LeftBottom) = 0;
  virtual void DrawText3D(std::string_view msg, simd_float3 position, float lineHeight,
                          simd_float3 rotation, simd_float4 color,
                          TextAlign3D align = TextAlign3D::LeftBottom)                    = 0;
  using ModelPtr                                = std::shared_ptr<Model>;
  // Persistent. Configure before submitting any light placements in a frame.
  virtual bool SetModelLighting3D(const ModelLighting3D &) { return false; }
  // Opt in once per placement per frame, independently of mesh visibility.
  virtual bool SubmitModelLights3D(ModelPtr model, simd_float3 position, simd_float3 rotation,
                                   simd_float3 scale)
  {
    return false;
  }
  virtual LightStats3D GetLightStats3D() const { return {}; }

  virtual ModelPtr LoadModel(std::string fname) = 0;
  // Retains only loading dependencies; callable from worker threads after this callback
  // context has expired. Each returned model must be published before owner-thread use.
  // Empty on unsupported contexts. Does not make drawing/model mutation thread safe.
  using ModelLoader = std::function<ModelPtr(std::string)>;
  virtual ModelLoader CreateModelLoader() { return {}; }
  // Unique resources referenced by this set of models. Excludes texture cache-only entries,
  // in-flight retired resources, CPU model data and renderer targets. No GPU synchronization.
  virtual ModelResourceStats GetModelResourceStats(std::span<const ModelPtr> models) const
  {
    return {};
  }
  // Share immutable resources, copy the current pose, then animate independently.
  // The bundled host implements this; unsupported custom contexts return null.
  virtual ModelPtr CreateModelInstance(ModelPtr source) { return {}; }
  // Copies placements at submission; all use the model's pose at render time.
  // BLEND materials or faded placements are sorted individually, then optionally batched.
  // Custom contexts retain correct behavior through this individual-draw fallback.
  virtual void DrawModelInstances3D(ModelPtr model, std::span<const ModelInstance> instances)
  {
    for (const auto &instance : instances)
    {
      SetModelCoverage3D(instance.coverage);
      DrawModel3D(model, instance.position, instance.rotation, instance.scale, instance.color);
    }
    SetModelCoverage3D({0, 1});
  }
  virtual void DrawModel3D(ModelPtr model, simd_float3 position, simd_float3 rotation,
                           simd_float3 scale,
                           simd_float4 color = simd_float4{1.0f, 1.0f, 1.0f, 1.0f}) = 0;
  // Opt in for subsequent DrawModel3D calls. Only adjacent, compatible opaque
  // draws of the same single-part model are combined. No sorting.
  virtual bool SetOpaqueBatching3D(bool enabled) { return false; }

  // Same lifetime and thread rules as CreateModelLoader. Use separate outputs
  // per request. Empty directory looks beside the resolved GLB. Missing or
  // stale AlloyModel panels fall back to extracting static opaque triangles.
  using OcclusionModelLoader = std::function<ModelPtr(std::string, OcclusionWalls3D &)>;
  virtual OcclusionModelLoader CreateOcclusionModelLoader(std::string wallsDirectory = {})
  {
    return {};
  }
  ModelPtr LoadModelWithOcclusion(std::string fname, OcclusionWalls3D &walls,
                                  std::string wallsDirectory = {})
  {
    if (auto load = CreateOcclusionModelLoader(std::move(wallsDirectory)))
      return load(std::move(fname), walls);
    walls = {};
    return LoadModel(std::move(fname));
  }
};

//
class ApplicationLoop
{
public:
  ApplicationLoop()          = default;
  virtual ~ApplicationLoop() = default;

  // window title
  [[nodiscard]] virtual const char *GetApplicationName() const { return "Alloy3D"; };

  // Read once before creating the window and render pipelines.
  [[nodiscard]] virtual RenderOptions GetRenderOptions() const { return {}; }

  // start window size
  virtual bool InitialWindowSize(double &width, double &height, bool &border) { return true; }
  // to close window
  virtual void WillCloseWindow() {}
  // window clear color
  virtual void WindowClearColor(double &red, double &green, double &blue, double &alpha) {}
  // resize window
  virtual void ResizeWindow(double width, double height) {}
  // file drop
  virtual void DroppedFiles(const std::vector<std::string> &paths) {}

  // start after window initialization
  virtual void Start(ApplicationContext &ctx) {}
  // main update loop
  virtual void Update(ApplicationContext &ctx) = 0;
};

//
void LaunchApplication(std::shared_ptr<ApplicationLoop> apploop);

} // namespace alloy3d
