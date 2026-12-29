#include <alloy3d/metal/post_process.h>
//
// Copyright 2024 Y.Suzuki(wave.suzuki.z@gmail.com)
//
#import "renderer.h"
#include "frame_profile.h"
#include "render_options.h"
#include <atomic>
#include <AppKit/AppKit.h>
#import <Metal/Metal.h>
#include <alloy3d/application.h>
#import <alloy3d/camera.h>
#import <alloy3d/metal/draw2d.h>
#import <alloy3d/metal/draw3d.h>
#import <alloy3d/metal/model.h>
#import <alloy3d/metal/sprite.h>
#include <alloy3d/model.h>
#include <alloy3d/sprite.h>
#include <cstddef>
#include <memory>
#import <simd/simd.h>
#include <string>
#include <string_view>
#include <unordered_set>

static const NSUInteger MaxBuffersInFlight = 3;

namespace
{
// Return unsubmitted frames immediately, including when Update throws.
// After commit, only the GPU completion handler can return this slot.
struct FrameSlot
{
  dispatch_semaphore_t semaphore;
  Draw2D *draw2d;
  Draw3D *draw3d;
  bool submitted = false;

  void commit(id<MTLCommandBuffer> commands)
  {
    [commands commit];
    submitted = true;
  }
  ~FrameSlot()
  {
    if (!submitted)
    {
      [draw2d discardFrame];
      [draw3d discardFrame];
      dispatch_semaphore_signal(semaphore);
    }
  }
};

NSString *StringViewToNSString(std::string_view value)
{
  if (value.empty())
  {
    return @"";
  }

  NSString *string = [[NSString alloc] initWithBytes:value.data()
                                              length:value.size()
                                            encoding:NSUTF8StringEncoding];
  if (string == nil)
  {
    return @"";
  }
  return [string autorelease];
}

DrawText3DAlign ToDrawText3DAlign(alloy3d::TextAlign3D align)
{
  switch (align)
  {
  case alloy3d::TextAlign3D::CenterBottom:
    return DrawText3DAlignCenterBottom;
  case alloy3d::TextAlign3D::RightBottom:
    return DrawText3DAlignRightBottom;
  case alloy3d::TextAlign3D::LeftBottom:
  default:
    return DrawText3DAlignLeftBottom;
  }
}
} // namespace

//
class SpriteImpl : public alloy3d::Sprite
{
  MetalSprite *sprite_;

public:
  SpriteImpl(NSURL *url, id<MTLDevice> device)
      : sprite_([[MetalSprite alloc] initWithURL:url device:device]) {}
  ~SpriteImpl() override { [sprite_ release]; }

  bool IsLoaded() const override { return sprite_.texObj != nil; }

  void SetAlign(Align align) override { sprite_.align = (SpriteAlign)align; }
  void SetScale(float scale) override { sprite_.scale = scale; }
  void SetRotate(float rotate) override { sprite_.rotate = rotate; }
  void SetPosition(float x, float y) override { sprite_.position = simd_make_float2(x, y); }
  void SetFaceColor(float red, float green, float blue, float alpha) override
  {
    sprite_.color = simd_make_float4(red, green, blue, alpha);
  }

  MetalSprite *GetSprite() { return sprite_; }
};

//
class ModelImpl : public alloy3d::Model
{
  MetalModel *model_;

public:
  ModelImpl(MetalModel *model) : model_(model) {}
  ~ModelImpl() override { [model_ release]; }

  bool IsLoaded() const override { return model_ != nil && model_.loaded; }
  bool TextureLoadFailed() const override { return model_.textureLoadFailed; }
  bool GetBounds(alloy3d::Bounds3D &bounds) const override
  {
    return model_ != nil && [model_ getBounds:&bounds];
  }
  std::span<const alloy3d::ModelLight3D>       Lights() const override { return [model_ lights]; }
  std::span<const alloy3d::ModelLightSwitch3D> LightSwitches() const override
  {
    return [model_ lightSwitches];
  }
  bool SetLightSwitch(size_t index, bool enabled) override
  {
    return [model_ setLightSwitch:index enabled:enabled];
  }
  bool SetLightMultiplier(size_t index, float value) override
  {
    return [model_ setLightMultiplier:value atIndex:index];
  }
  std::size_t AnimationCount() const override
  {
    return model_ != nil ? [model_ animationCount] : 0;
  }
  std::string AnimationName(std::size_t index) const override
  {
    if (model_ == nil)
    {
      return {};
    }
    auto *name = [model_ animationNameAtIndex:index];
    return name != nil ? std::string([name UTF8String]) : std::string{};
  }
  float AnimationDuration(std::size_t index) const override
  {
    return model_ != nil ? [model_ animationDurationAtIndex:index] : 0.0f;
  }
  std::size_t CurrentAnimationIndex() const override
  {
    return model_ != nil ? [model_ currentAnimationIndex] : 0;
  }
  float CurrentAnimationDuration() const override
  {
    return model_ != nil ? [model_ currentAnimationDuration] : 0.0f;
  }
  void SetAnimation(std::size_t index) override
  {
    if (model_ != nil)
    {
      [model_ setAnimationIndex:index];
    }
  }
  bool SetAnimation(std::string_view name) override
  {
    if (model_ == nil)
    {
      return false;
    }
    return [model_ setAnimationName:StringViewToNSString(name)];
  }
  void SetAnimationTime(float seconds) override
  {
    if (model_ != nil)
    {
      [model_ setAnimationTime:seconds];
    }
  }
  std::size_t UpdatePose(alloy3d::JobSystem &jobs, float seconds) override
  {
    return [model_ setAnimationTime:seconds jobs:jobs];
  }
  void SetAnimationBlend(std::size_t animationA, float timeASeconds, std::size_t animationB,
                         float timeBSeconds, float weight) override
  {
    if (model_ != nil)
    {
      [model_ setAnimationBlendFrom:animationA
                              timeA:timeASeconds
                                 to:animationB
                              timeB:timeBSeconds
                             weight:weight];
    }
  }
  std::size_t RigCount() const override { return model_ != nil ? [model_ rigCount] : 0; }
  std::string RigName(std::size_t index) const override
  {
    if (model_ == nil)
    {
      return {};
    }
    auto *name = [model_ rigNameAtIndex:index];
    return name != nil ? std::string([name UTF8String]) : std::string{};
  }
  int RigIndex(std::string_view name) const override
  {
    return model_ != nil ? static_cast<int>([model_ rigIndexForName:StringViewToNSString(name)])
                         : -1;
  }
  bool RigTransform(std::size_t index, simd_float4x4 &transform) const override
  {
    return model_ != nil && [model_ rigTransformAtIndex:index transform:&transform];
  }
  bool ApplyRigPoseOverrides(std::span<const alloy3d::RigPoseOverride> overrides) override
  {
    return model_ != nil && [model_ applyRigPoseOverrides:overrides];
  }

  MetalModel *GetModel() { return model_; }
};

//
class AppCtx : public alloy3d::ApplicationContext
{
public:
  Draw2D                      *draw2d_;
  Draw3D                      *draw3d_;
  alloy3d::CameraData         *camera_;
  id<MTLDevice>                device_;
  alloy3d::metal::PostProcess *post_ = nullptr;

  double gpuMs = 0;
  double GetGpuMilliseconds() const override { return gpuMs; }
  AppCtx()           = default;
  ~AppCtx() override = default;

  float ContentScale() const override { return [[NSScreen mainScreen] backingScaleFactor]; }

  void SetTextCacheBudget(alloy3d::TextCacheBudget budget) override
  {
    [draw2d_ setTextBitmapLimit:budget.bitmapBytes / 2 textureLimit:budget.textureBytes / 2];
    [draw3d_ setTextBitmapLimit:budget.bitmapBytes - budget.bitmapBytes / 2
                   textureLimit:budget.textureBytes - budget.textureBytes / 2];
  }

  alloy3d::RenderMemoryStats GetRenderMemoryStats() const override
  {
    auto       stats = [draw2d_ memoryStats];
    const auto other = [draw3d_ memoryStats];
    stats.vertexBufferBytes += other.vertexBufferBytes;
    stats.instanceBufferBytes += other.instanceBufferBytes;
    stats.shadowMapBytes += other.shadowMapBytes;
    stats.lightBufferBytes += other.lightBufferBytes;
    stats.planarReflectionBytes += other.planarReflectionBytes;
    stats.textBitmapCacheBytes += other.textBitmapCacheBytes;
    stats.textTextureCacheBytes += other.textTextureCacheBytes;
    stats.textCacheEntries += other.textCacheEntries;
    stats.releasePending |= other.releasePending;
    if (post_)
    {
      stats.postProcessBytes = post_->bytes();
      stats.releasePending |= post_->releasePending();
    }
    return stats;
  }

  void ReleaseUnusedMemory() override
  {
    [draw2d_ releaseUnusedMemory];
    [draw3d_ releaseUnusedMemory];
    if (post_)
      post_->releaseUnusedMemory();
  }

  void Print(std::string_view msg, float x, float y) override
  {
    [draw2d_ print:StringViewToNSString(msg) x:x y:y];
  }
  void SetTextColor(float red, float green, float blue, float alpha) override
  {
    [draw2d_ setTextColorRed:red green:green blue:blue alpha:alpha];
  }
  void SetTextFont(std::string_view fontName) override
  {
    auto string = StringViewToNSString(fontName);
    [draw2d_ setTextFont:string];
    [draw3d_ setTextFont:string];
  }
  void SetTextFontSize(float fontSize) override
  {
    [draw2d_ setTextFontSize:fontSize];
    [draw3d_ setTextFontSize:fontSize];
  }
  void SetTextFontColor(float red, float green, float blue, float alpha) override
  {
    [draw2d_ setTextFontColorRed:red green:green blue:blue alpha:alpha];
  }

  bool SetDrawPriority2D(int priority) override
  {
    [draw2d_ setDrawPriority:priority];
    return true;
  }

  void DrawLine(simd_float2 from, simd_float2 to, simd_float4 color) override
  {
    [draw2d_ drawLine:from to:to color:color];
  }
  void DrawRect(simd_float2 from, simd_float2 to, simd_float4 color) override
  {
    [draw2d_ drawRect:from to:to color:color];
  }
  void DrawRoundRect(simd_float2 from, simd_float2 to, float radius, simd_float4 color) override
  {
    [draw2d_ drawRoundRect:from to:to radius:radius color:color];
  }
  void DrawPolygon(simd_float2 pos, float rad, float rot, int sides, simd_float4 color) override
  {
    [draw2d_ drawPolygon:pos radius:rad rotate:rot numSides:sides color:color];
  }
  void FillPolygon(simd_float2 pos, float rad, float rot, int sides, simd_float4 color) override
  {
    [draw2d_ fillPolygon:pos radius:rad rotate:rot numSides:sides color:color];
  }

  void FillRect(simd_float2 from, simd_float2 to, simd_float4 color) override
  {
    [draw2d_ fillRect:from to:to color:color];
  }
  void FillRoundRect(simd_float2 from, simd_float2 to, float radius, simd_float4 color) override
  {
    [draw2d_ fillRoundRect:from to:to radius:radius color:color];
  }

  alloy3d::CameraData &GetCamera() override { return *camera_; }

  alloy3d::ModelShaderPtr CreateModelShader(std::string_view source,
                                            std::string     &diagnostics) override
  {
    return [draw3d_ createModelShader:source diagnostics:diagnostics];
  }
  alloy3d::ModelShaderPtr CreateModelMaterialShader(std::string_view source,
                                                    std::string     &diagnostics) override
  {
    return [draw3d_ createModelMaterialShader:source diagnostics:diagnostics];
  }
  alloy3d::ModelShaderPtr CreateModelShaderSet(
      std::span<const alloy3d::ModelMaterialStyle3D> styles,
      alloy3d::ModelShaderPtr fallback) override
  {
    return [draw3d_ createModelShaderSet:styles fallback:std::move(fallback)];
  }
  bool SetModelShader(alloy3d::ModelShaderPtr shader, simd_float4 parameters) override
  {
    return [draw3d_ setModelShader:std::move(shader) parameters:parameters];
  }
  bool SetModelHighlight3D(const alloy3d::ModelHighlight3D &highlight) override
  {
    [draw3d_ setModelHighlight:highlight];
    return true;
  }

  bool SetModelTextureTransform3D(const alloy3d::ModelTextureTransform3D &transform) override
  {
    [draw3d_ setModelTextureTransform:transform];
    return true;
  }

  bool SetModelTextureSampling3D(const alloy3d::ModelTextureSampling3D &sampling) override
  {
    [draw3d_ setModelTextureSampling:sampling];
    return true;
  }

  bool SetModelNormalMapping3D(const alloy3d::ModelNormalMapping3D &mapping) override
  {
    [draw3d_ setModelNormalMapping:mapping];
    return true;
  }

  bool SetModelMaterialDetail3D(const alloy3d::ModelMaterialDetail3D &detail) override
  {
    [draw3d_ setModelMaterialDetail:detail];
    return true;
  }

  bool SetModelTransmission3D(const alloy3d::ModelTransmission3D &transmission) override
  {
    [draw3d_ setModelTransmission:transmission];
    return true;
  }

  bool SetHeightFog3D(const alloy3d::HeightFog3D &fog) override
  {
    [draw3d_ setHeightFog:fog];
    return true;
  }

  bool SetPostProcessing3D(const alloy3d::PostProcessing3D &settings) override
  {
    if (!post_)
      return false;
    post_->set(settings);
    return true;
  }
  bool SetPlanarReflection3D(const alloy3d::PlanarReflection3D &settings) override
  {
    if (!post_)
      return false;
    [draw3d_ setPlanarReflection:settings];
    return true;
  }
  bool SetModelScreenSpace3D(const alloy3d::ModelScreenSpace3D &settings) override
  {
    if (!post_ || !post_->sceneEffects())
      return false;
    [draw3d_ setModelScreenSpace:settings];
    return true;
  }
  bool SetModelSoftParticles3D(float distance) override
  {
    if (!post_ || !post_->sceneEffects())
      return false;
    [draw3d_ setModelSoftParticles:distance];
    return true;
  }
  bool SetModelVisibility3D(const alloy3d::ModelVisibility3D &visibility) override
  {
    [draw3d_ setModelVisibility:visibility];
    return true;
  }
  bool SetBackgroundProjection3D(const alloy3d::BackgroundProjection3D &projection) override
  {
    [draw3d_ setBackgroundProjection:projection];
    return true;
  }
  bool SetModelWind3D(const alloy3d::ModelWind3D &wind) override
  {
    [draw3d_ setModelWind:wind];
    return true;
  }
  bool SetModelCoverage3D(simd_float2 interval) override
  {
    [draw3d_ setModelCoverage:interval];
    return true;
  }
  bool SetShadowCulling3D(bool enabled) override
  {
    [draw3d_ setShadowCulling:enabled];
    return true;
  }
  bool SetFrustumCulling3D(bool enabled) override
  {
    [draw3d_ setFrustumCulling:enabled];
    return true;
  }
  bool SetOpaqueBatching3D(bool enabled) override
  {
    [draw3d_ setOpaqueBatching:enabled];
    return true;
  }
  bool SetTransparentBatching3D(bool enabled) override
  {
    [draw3d_ setTransparentBatching:enabled];
    return true;
  }

  bool SetModelLighting3D(const alloy3d::ModelLighting3D &settings) override
  {
    [draw3d_ setModelLighting:settings];
    return true;
  }
  bool SubmitModelLights3D(ModelPtr model, simd_float3 position, simd_float3 rotation,
                           simd_float3 scale) override
  {
    auto impl = std::dynamic_pointer_cast<ModelImpl>(model);
    if (!impl)
      return false;
    [draw3d_ submitModelLights:impl->GetModel() position:position rotation:rotation scale:scale];
    return true;
  }
  alloy3d::LightStats3D GetLightStats3D() const override { return [draw3d_ lightStats]; }
  void SetDirectionalLight3D(const alloy3d::DirectionalLight3D &light) override
  {
    [draw3d_ setDirectionalLight:light];
  }
  bool SetDirectionalShadow3D(const alloy3d::DirectionalShadow3D &shadow) override
  {
    [draw3d_ setDirectionalShadow:shadow];
    return true;
  }

  bool SetSkyVisibility3D(const alloy3d::SkyVisibility3D &settings, std::span<const uint8_t> texels) override
  { [draw3d_ setSkyVisibility:settings texels:texels]; return true; }
  VisibilityVolumeLoader CreateVisibilityVolumeLoader() override
  {
    auto device = std::shared_ptr<void>((void *)[device_ retain], [](void *p) { [(id)p release]; });
    return [device](const alloy3d::SkyVisibility3D &settings, std::span<const uint8_t> texels)
    {
      @autoreleasepool
      {
        return alloy3d::metal::CreateVisibilityVolume3D((id<MTLDevice>)device.get(), settings, texels);
      }
    };
  }
  bool SetSkyVisibilityVolume3D(const alloy3d::VisibilityVolumePtr &volume) override
  {
    [draw3d_ setSkyVisibilityVolume:volume];
    return true;
  }
  bool SetImageBasedLightVisibility3D(const alloy3d::VisibilityVolumePtr &volume) override
  {
    [draw3d_ setImageBasedLightVisibility:volume];
    return true;
  }
  bool SetDiffuseProbeGrid3D(const alloy3d::DiffuseProbeGrid3D &settings, std::span<const uint8_t> texels) override
  { [draw3d_ setDiffuseProbeGrid:settings texels:texels]; return true; }
  bool SetSunlightMask3D(const alloy3d::SunlightMask3D &mask, std::span<const uint8_t> texels) override
  { [draw3d_ setSunlightMask:mask texels:texels]; return true; }
  bool SetModelSunlightReceiver3D(bool receiver) override
  { [draw3d_ setModelSunlightReceiver:receiver]; return true; }

  void SetLight3D(simd_float3 direction, float ambient, float diffuse) override
  {
    [draw3d_ setLightDirection:direction ambient:ambient diffuse:diffuse];
  }

  bool SetFog3D(const alloy3d::Fog3D &fog) override
  {
    [draw3d_ setFog:fog];
    return true;
  }
  bool SetImageBasedLight3D(const alloy3d::ImageBasedLight3D &light) override
  {
    [draw3d_ setImageBasedLight:light];
    return true;
  }
  bool SetHemisphereLight3D(const alloy3d::HemisphereLight3D &light) override
  {
    [draw3d_ setHemisphereLight:light];
    return true;
  }

  void DrawLine3D(simd_float3 from, simd_float3 to, simd_float4 color) override
  {
    [draw3d_ drawLine:from to:to color:color];
  }
  void DrawTriangle3D(simd_float3 p0, simd_float3 p1, simd_float3 p2, simd_float4 color) override
  {
    [draw3d_ drawTriangle:p0 p1:p1 p2:p2 color:color];
  }
  void DrawPlane3D(simd_float3 p0, simd_float3 p1, simd_float3 p2, simd_float3 p3,
                   simd_float4 color) override
  {
    [draw3d_ drawPlane:p0 p1:p1 p2:p2 p3:p3 color:color];
  }
  void DrawSphere3D(simd_float3 center, float radius, simd_float4 color, int slices,
                    int stacks) override
  {
    [draw3d_ drawSphere:center radius:radius color:color slices:slices stacks:stacks];
  }
  void DrawBox3D(simd_float3 center, simd_float3 size, simd_float4 color) override
  {
    [draw3d_ drawBox:center size:size color:color];
  }
  void DrawBox3D(simd_float3 center, simd_float3 size, float rotationY, simd_float4 color) override
  {
    [draw3d_ drawBox:center size:size rotationY:rotationY color:color];
  }
  void DrawBox3D(simd_float3 center, simd_float3 size, simd_float3 rotation,
                 simd_float4 color) override
  {
    [draw3d_ drawBox:center size:size rotation:rotation color:color];
  }
  void DrawCylinder3D(simd_float3 center, float radius, float height, simd_float4 color,
                      int segments) override
  {
    [draw3d_ drawCylinder:center radius:radius height:height color:color segments:segments];
  }
  void DrawCylinder3D(simd_float3 center, float radius, float height, simd_float3 rotation,
                      simd_float4 color, int segments) override
  {
    [draw3d_ drawCylinder:center
                   radius:radius
                   height:height
                 rotation:rotation
                    color:color
                 segments:segments];
  }
  void DrawCone3D(simd_float3 center, float radius, float height, simd_float4 color,
                  int segments) override
  {
    [draw3d_ drawCone:center radius:radius height:height color:color segments:segments];
  }
  void DrawCone3D(simd_float3 center, float radius, float height, simd_float3 rotation,
                  simd_float4 color, int segments) override
  {
    [draw3d_ drawCone:center
               radius:radius
               height:height
             rotation:rotation
                color:color
             segments:segments];
  }
  void DrawCone3D(simd_float3 center, simd_float3 direction, float radius, float height,
                  simd_float4 color, int segments) override
  {
    [draw3d_ drawCone:center
            direction:direction
               radius:radius
               height:height
                color:color
             segments:segments];
  }
  void DrawText3D(std::string_view msg, simd_float3 position, float lineHeight, simd_float4 color,
                  alloy3d::TextAlign3D align) override
  {
    [draw3d_ drawText:StringViewToNSString(msg)
             position:position
           lineHeight:lineHeight
                align:ToDrawText3DAlign(align)
                color:color];
  }
  void DrawText3D(std::string_view msg, simd_float3 position, float lineHeight,
                  simd_float3 rotation, simd_float4 color, alloy3d::TextAlign3D align) override
  {
    [draw3d_ drawText:StringViewToNSString(msg)
             position:position
           lineHeight:lineHeight
             rotation:rotation
                align:ToDrawText3DAlign(align)
                color:color];
  }

  static ModelPtr Load(id<MTLDevice> device, const std::string &path,
                       alloy3d::OcclusionWalls3D *walls = nullptr, NSString *directory = nil)
  {
    @autoreleasepool
    {
      auto model = [[MetalModel alloc] initWithFile:[NSString stringWithUTF8String:path.c_str()]
                                             device:device
                                          occlusion:walls
                                     wallsDirectory:directory];
      try
      {
        return std::make_shared<ModelImpl>(model);
      }
      catch (...)
      {
        [model release];
        throw;
      }
    }
  }

  ModelPtr LoadModel(std::string fname) override { return Load(device_, fname); }

  ModelLoader CreateModelLoader() override
  {
    auto device = std::shared_ptr<void>((void *)[device_ retain], [](void *p) { [(id)p release]; });
    return [device](std::string path) { return Load((id<MTLDevice>)device.get(), path); };
  }

  OcclusionModelLoader CreateOcclusionModelLoader(std::string wallsDirectory) override
  {
    auto device = std::shared_ptr<void>((void *)[device_ retain], [](void *p) { [(id)p release]; });
    return [device, directory = std::move(wallsDirectory)](std::string path,
                                                            alloy3d::OcclusionWalls3D &walls)
    {
      @autoreleasepool
      {
        return Load((id<MTLDevice>)device.get(), path, &walls, StringViewToNSString(directory));
      }
    };
  }

  alloy3d::ModelResourceStats GetModelResourceStats(std::span<const ModelPtr> models) const override
  {
    alloy3d::ModelResourceStats stats;
    std::unordered_set<void *>  seen;
    @autoreleasepool
    {
      for (const auto &source : models)
        if (auto model = std::dynamic_pointer_cast<ModelImpl>(source))
          for (ModelPart *part in model->GetModel().parts)
            for (const auto &resource : [part resourceFootprints])
              if (seen.insert(resource.identity).second)
              {
                ++stats.resourceCount;
                if (resource.texture)
                  stats.textureBytes += resource.bytes;
                else
                  stats.bufferBytes += resource.bytes;
              }
    }
    return stats;
  }

  ModelPtr CreateModelInstance(ModelPtr source) override
  {
    auto model = std::dynamic_pointer_cast<ModelImpl>(source);
    if (!model || !model->IsLoaded())
      return {};
    auto instance = [model->GetModel() newInstance];
    try
    {
      return std::make_shared<ModelImpl>(instance);
    }
    catch (...)
    {
      [instance release];
      throw;
    }
  }

  void DrawModelInstances3D(ModelPtr                                model,
                            std::span<const alloy3d::ModelInstance> instances) override
  {
    auto impl = std::dynamic_pointer_cast<ModelImpl>(model);
    if (impl && impl->IsLoaded())
      [draw3d_ drawModelInstances:impl->GetModel() instances:instances];
  }

  void DrawModel3D(ModelPtr model, simd_float3 position, simd_float3 rotation, simd_float3 scale,
                   simd_float4 color) override
  {
    if (auto modeli = std::dynamic_pointer_cast<ModelImpl>(model))
    {
      if (modeli->IsLoaded())
      {
        [draw3d_ drawModel:modeli->GetModel()
                  position:position
                  rotation:rotation
                     scale:scale
                     color:color];
      }
    }
  }

  SpritePtr CreateSprite(std::string fname) override
  {
    auto fnstr = [NSString stringWithUTF8String:fname.c_str()];

    if (!fnstr || !fnstr.length)
      return {};
    auto url = [[NSBundle mainBundle] URLForResource:fnstr withExtension:nil];
    if (!url)
      return {};
    return std::make_shared<SpriteImpl>(url, device_);
  }
  void DrawSprite(SpritePtr spr) override
  {
    if (auto spri = std::dynamic_pointer_cast<SpriteImpl>(spr))
    {
      if (spri->IsLoaded())
      {
        [draw2d_ drawSprite:spri->GetSprite()];
      }
    }
  }
};

@implementation Renderer
{
  dispatch_semaphore_t     renderSemaphore_;
  id<MTLDevice>            device_;
  id<MTLCommandQueue>      commandQueue_;
  id<MTLLibrary>           shaderLibrary_;

  alloy3d::ApplicationLoop *appLoop_;

  alloy3d::CameraData                          camera_;
  Draw2D                                      *draw2d_;
  Draw3D                                      *draw3d_;
  bool                                         applicationStarted_;
  std::unique_ptr<alloy3d::metal::PostProcess> post_;
  NSUInteger                                   postPage_;
  std::shared_ptr<std::atomic<double>>              gpuTime_;
  std::shared_ptr<alloy3d::internal::FrameProfiler> profiler_;
}

+ (id<MTLLibrary>)createShaderLibrary:(id<MTLDevice>)device fromName:(NSString *)libraryName
{
  NSURL *libraryURL = [[NSBundle mainBundle] URLForResource:libraryName withExtension:@"metallib"];
  if (libraryURL == nil)
  {
    NSLog(@"Couldn't find library file: %@", libraryName);
    return nil;
  }

  NSError       *libraryError = nil;
  id<MTLLibrary> library      = [device newLibraryWithURL:libraryURL error:&libraryError];
  if (library == nil)
  {
    NSLog(@"Couldn't create library: %@", libraryName);
    return nil;
  }

  return library;
}

- (nonnull instancetype)initWithMetalKitView:(nonnull MTKView *)view
{
  return [self initWithMetalKitView:view renderOptions:alloy3d::RenderOptions{}];
}

- (nonnull instancetype)initWithMetalKitView:(nonnull MTKView *)view
                               renderOptions:(alloy3d::RenderOptions)options
{
  self = [super init];
  if (self != nil)
  {
    const auto fps = alloy3d::internal::PreferredFPS(options.preferredFPS,
                                                    std::getenv("ALLOY3D_PREFERRED_FPS"));
    if (fps)
      view.preferredFramesPerSecond = fps;
    device_          = view.device;
    renderSemaphore_ = dispatch_semaphore_create(MaxBuffersInFlight);
    commandQueue_    = [device_ newCommandQueue];
    gpuTime_         = std::make_shared<std::atomic<double>>(0);
    if(const char *path=std::getenv("ALLOY3D_FRAME_PROFILE");path && *path)
      profiler_=std::make_shared<alloy3d::internal::FrameProfiler>(path);

    // Establish the host default once. Resizes subsequently update only aspect.
    auto  size   = view.drawableSize;
    float aspect = size.width > 0 && size.height > 0 ? size.width / size.height : 1.0f;
    camera_.buildPerspective(0.785398163f, aspect, 0.1f, 1000.0f);

    // initialize
    shaderLibrary_ = [Renderer createShaderLibrary:device_ fromName:@"shaders/shaders"];
    draw2d_        = [[Draw2D alloc] initWithMetalKitView:view shaderlib:shaderLibrary_];
    draw3d_        = [[Draw3D alloc]
        initWithMetalKitView:view
                   shaderlib:shaderLibrary_
                 colorFormat:options.hdr ? MTLPixelFormatRGBA16Float : view.colorPixelFormat];
    if (options.hdr)
      post_ = std::make_unique<alloy3d::metal::PostProcess>(device_,
                                                            shaderLibrary_,
                                                            view.colorPixelFormat,
                                                            view.depthStencilPixelFormat,
                                                            view.sampleCount,
                                                            options.sceneEffects);
  }

  return self;
}

- (void)dealloc
{
  for (NSUInteger i = 0; i < MaxBuffersInFlight; ++i)
    dispatch_semaphore_wait(renderSemaphore_, DISPATCH_TIME_FOREVER);
  if(profiler_)profiler_->write();
  // All submitted frames are complete. Balance the shutdown waits before
  // disposal: libdispatch rejects a semaphore below its initial count.
  // Return permits only after acquiring all of them, so none is reused by
  // this drain loop in place of waiting for an outstanding frame.
  for (NSUInteger i = 0; i < MaxBuffersInFlight; ++i)
    dispatch_semaphore_signal(renderSemaphore_);
  [draw2d_ release];
  [draw3d_ release];
  [shaderLibrary_ release];
  [commandQueue_ release];
  dispatch_release(renderSemaphore_);
  [super dealloc];
}

- (void)writeFrameProfile
{
  if(profiler_)profiler_->write();
}

- (void)drawInMTKView:(nonnull MTKView *)view
{
  [self drawInMTKView:view offscreen:nil];
}

- (BOOL)drawInMTKView:(MTKView *)view offscreen:(MTLRenderPassDescriptor *)pass
{
  return [self drawInMTKView:view offscreen:pass overlay:nil];
}

- (BOOL)drawInMTKView:(MTKView *)view
            offscreen:(MTLRenderPassDescriptor *)pass
              overlay:(id<Alloy3DRenderOverlay>)overlay
{
  using alloy3d::internal::profileNow;
  auto profile=profiler_;
  auto row=profile?std::make_shared<alloy3d::internal::FrameProfile>():nullptr;
  double mark=profile?profileNow():0;
  if (row)
  {
    row->frame = ++profile->frame;
    row->begin = mark;
    row->interval = profile->last ? mark - profile->last : 0;
    profile->last = mark;
    row->width = view.drawableSize.width;
    row->height = view.drawableSize.height;
    row->samples = view.sampleCount;
    if (!pass)
    {
      row->preferredFPS = view.preferredFramesPerSecond;
      if (auto window = view.window)
      {
        row->windowVisible = (window.occlusionState & NSWindowOcclusionStateVisible) != 0;
        if (@available(macOS 12.0, *))
          row->screenMaxFPS = window.screen.maximumFramesPerSecond;
      }
    }
  }
  auto measure=[&](double &value){double now=profileNow();value=now-mark;mark=now;};
  dispatch_semaphore_wait(renderSemaphore_, DISPATCH_TIME_FOREVER);
  FrameSlot slot{renderSemaphore_, draw2d_, draw3d_};
  if(row)measure(row->wait);

  AppCtx appctx;
  appctx.draw2d_ = draw2d_;
  appctx.draw3d_ = draw3d_;
  appctx.camera_ = &camera_;
  appctx.device_ = device_;
  appctx.post_   = post_.get();
  appctx.gpuMs   = gpuTime_->load();
  [draw2d_ beginFrame];
  [draw3d_ beginFrame];
  if(row)measure(row->setup);
  appLoop_->Update(appctx);
  if(row)measure(row->update);

  // render
  auto renderPassDescriptor = pass ?: view.currentRenderPassDescriptor;
  auto drawable             = pass ? nil : view.currentDrawable;
  if(row)measure(row->drawable);

  if (!renderPassDescriptor || (!pass && !drawable))
  {
    if (row)
      profile->complete(*row);
    return NO;
  }

  id<MTLCommandBuffer> commandBuffer = [commandQueue_ commandBuffer];
  if (commandBuffer == nil)
    return NO;
  commandBuffer.label = @"MyCommand";

  dispatch_semaphore_t block_sema = renderSemaphore_;
  auto gpuTime = gpuTime_;
  [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
    if (buffer.status == MTLCommandBufferStatusCompleted)
      gpuTime->store((buffer.GPUEndTime - buffer.GPUStartTime) * 1000);
    if(row)
    {
      row->gpuBegin    = buffer.GPUStartTime * 1000;
      row->gpuEnd      = buffer.GPUEndTime * 1000;
      row->driverBegin = buffer.kernelStartTime * 1000;
      row->driverEnd   = buffer.kernelEndTime * 1000;
      row->completed=buffer.status==MTLCommandBufferStatusCompleted;
      profile->complete(*row);
    }
    dispatch_semaphore_signal(block_sema);
  }];

  {
    [draw3d_ encodeShadowMap:commandBuffer camera:&camera_];
    [draw3d_ encodePlanarReflection:commandBuffer camera:&camera_
                             target:renderPassDescriptor.colorAttachments[0].texture];
    auto scenePass =
        post_ ? post_->begin(renderPassDescriptor, postPage_, &camera_) : renderPassDescriptor;
    // Background and foreground have separate depth clears, but share the camera's depth mode.
    scenePass.depthAttachment.clearDepth = camera_.getClearDepth();
    if ([draw3d_ hasBackground])
    {
      // Preserve multisample color across passes; foreground starts with fresh depth.
      // This reuses the normal attachments and adds no full-resolution textures.
      MTLRenderPassDescriptor *backgroundPass = [[scenePass copy] autorelease];
      backgroundPass.colorAttachments[0].storeAction = MTLStoreActionStore;
      backgroundPass.colorAttachments[0].resolveTexture = nil;
      backgroundPass.depthAttachment.storeAction = MTLStoreActionDontCare;
      backgroundPass.depthAttachment.resolveTexture     = nil;
      backgroundPass.stencilAttachment.storeAction = MTLStoreActionDontCare;
      auto encoder = [commandBuffer renderCommandEncoderWithDescriptor:backgroundPass];
      if (!encoder)
      {
        [draw2d_ discardFrame];
        [draw3d_ discardFrame];
        slot.commit(commandBuffer);
        return NO;
      }
      encoder.label = @"Background";
      auto backgroundCamera = [draw3d_ backgroundCamera:camera_];
      [draw3d_ render:encoder camera:&backgroundCamera phase:ScenePhase::Background];
      [encoder endEncoding];
      scenePass.colorAttachments[0].loadAction = MTLLoadActionLoad;
      scenePass.depthAttachment.loadAction = MTLLoadActionClear;
      scenePass.stencilAttachment.loadAction = MTLLoadActionClear;
      scenePass.stencilAttachment.clearStencil = 0;
    }
    auto renderEncoder = [commandBuffer renderCommandEncoderWithDescriptor:scenePass];
    if (renderEncoder == nil)
    {
      [draw2d_ discardFrame];
      [draw3d_ discardFrame];
      slot.commit(commandBuffer);
      return NO;
    }
    renderEncoder.label = @"MyRenderEncoder";

    [renderEncoder setFrontFacingWinding:MTLWindingCounterClockwise];
    [renderEncoder setCullMode:MTLCullModeBack];

    // 3D Graphics
    const bool split = post_ && post_->sceneEffects();
    if (post_ && post_->volumeEnabled())
      [draw3d_ configurePostProcess:post_.get() camera:camera_];
    [draw3d_ render:renderEncoder
             camera:&camera_
              phase:split ? ScenePhase::Opaque : ScenePhase::All];
    if (split)
    {
      [renderEncoder endEncoding];
      post_->captureScene(commandBuffer, postPage_, camera_);
      [draw3d_ setSceneColor:post_->sceneColor(postPage_) depth:post_->sceneDepth(postPage_)];
      renderEncoder = [commandBuffer
          renderCommandEncoderWithDescriptor:post_->transparentPass(renderPassDescriptor,
                                                                    postPage_)];
      [draw3d_ render:renderEncoder camera:&camera_ phase:ScenePhase::Transparent];
    }

    if (post_)
    {
      [renderEncoder endEncoding];
      post_->prepare(commandBuffer, postPage_);
      renderEncoder = [commandBuffer renderCommandEncoderWithDescriptor:renderPassDescriptor];
      if (!renderEncoder)
      {
        [draw2d_ discardFrame];
        slot.commit(commandBuffer);
        postPage_ = (postPage_ + 1) % 3;
        return NO;
      }
      post_->encode(renderEncoder, postPage_);
      postPage_ = (postPage_ + 1) % 3;
    }
    // 2D Graphics
    [renderEncoder setCullMode:MTLCullModeNone];
    [draw2d_ render:renderEncoder];

    if (overlay)
    {
      auto target = renderPassDescriptor.colorAttachments[0].texture;
      [overlay encodeOverlay:renderEncoder size:CGSizeMake(target.width, target.height)];
    }

    [renderEncoder endEncoding];
    if (drawable)
    {
      if (row)
      {
        const unsigned number = row->frame;
        [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
          profile->presented(number, shown.presentedTime);
        }];
      }
      [commandBuffer presentDrawable:drawable];
    }
    if(row) {
      row->rendered=true;row->colorDraws=[draw3d_ modelDrawCallCount];row->shadowDraws=[draw3d_ shadowDrawCallCount];
    }
  }

  if (row)
    measure(row->encode);
  const unsigned number = row ? row->frame : 0;
  slot.commit(commandBuffer);
  if (row)
    profile->submitted(number, mark, profileNow());
  if (!pass)
    return YES;
  [commandBuffer waitUntilCompleted];
  return commandBuffer.status == MTLCommandBufferStatusCompleted;
}

- (void)mtkView:(nonnull MTKView *)view drawableSizeWillChange:(CGSize)size
{
  float aspect =
      size.width > 0 && size.height > 0 ? size.width / (float)size.height : camera_.getAspect();
  draw2d_.screenSize = size;
  camera_.setAspectRatio(aspect);
  appLoop_->ResizeWindow(size.width, size.height);
}

- (void)setApplicationLoop:(nonnull alloy3d::ApplicationLoop *)appLoop
{
  appLoop_ = appLoop;
}

- (void)startApplicationLoop
{
  if (appLoop_ == nullptr || applicationStarted_)
  {
    return;
  }

  applicationStarted_ = true;

  AppCtx appctx;
  appctx.draw2d_ = draw2d_;
  appctx.draw3d_ = draw3d_;
  appctx.camera_ = &camera_;
  appctx.device_ = device_;
  appctx.post_   = post_.get();
  appLoop_->Start(appctx);
}

@end
