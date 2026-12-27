//
// Copyright 2024 Y.Suzuki(wave.suzuki.z@gmail.com)
//
#include <alloy3d/sunlight_mask.h>
#import <MetalKit/MetalKit.h>
#import <alloy3d/camera.h>
#include <alloy3d/lighting.h>
#import <alloy3d/metal/model.h>
#include <alloy3d/model_instance.h>
#include <alloy3d/model_screen_space.h>
#include <alloy3d/model_shader.h>
#include <alloy3d/model_texture.h>
#include <alloy3d/model_wind.h>
#include <alloy3d/render_memory.h>
#include <alloy3d/visibility.h>
#include <simd/vector_types.h>
#include <span>
#include <string>
#include <string_view>

typedef NS_ENUM(NSInteger, DrawText3DAlign) {
  DrawText3DAlignLeftBottom = 0,
  DrawText3DAlignCenterBottom,
  DrawText3DAlignRightBottom,
};

namespace alloy3d::metal
{
class PostProcess;
class PassTimings;
// For the external benchmark's single-placement, rigid opaque parts only.
// Return false for a regular draw. Otherwise supply ordered index ranges
// (not byte offsets) valid through this draw. An empty selection skips it.
struct IndexRangeSelector
{
  virtual bool select(ModelPart *_Nonnull part, const alloy3d::Frustum3D &frustum,
                      std::span<const NSRange> &ranges) = 0;
};
struct InstanceReuse
{
  size_t worldTransforms = 0;
  size_t baseUniforms    = 0;
  size_t visibleIDs      = 0;
  size_t indirectDraws   = 0;
  bool   worldSpace      = false;
  bool   gpuCulling      = false;
  size_t cullingPage     = 0;
};
}
enum class ScenePhase
{
  All,
  Opaque,
  Transparent,
  Background,
  Reflection
};

@interface Draw3D : NSObject
- (alloy3d::ModelShaderPtr)createModelMaterialShader:(std::string_view)source
                                         diagnostics:(std::string &)diagnostics;
- (void)configurePostProcess:(alloy3d::metal::PostProcess *_Nonnull)post
                      camera:(const alloy3d::CameraData &)camera;
- (void)setPlanarReflection:(const alloy3d::PlanarReflection3D &)settings;
- (void)encodePlanarReflection:(nonnull id<MTLCommandBuffer>)commands
                        camera:(nonnull alloy3d::CameraData *)camera
                        target:(nonnull id<MTLTexture>)target;
- (void)encodePlanarReflection:(nonnull id<MTLCommandBuffer>)commands
                        camera:(nonnull alloy3d::CameraData *)camera
                        target:(nonnull id<MTLTexture>)target
                       timings:(alloy3d::metal::PassTimings *_Nullable)timings;
- (void)setModelScreenSpace:(const alloy3d::ModelScreenSpace3D &)settings;
- (void)setModelSoftParticles:(float)distance;
- (void)setSceneColor:(nullable id<MTLTexture>)color depth:(nullable id<MTLTexture>)depth;
- (void)render:(nullable id<MTLRenderCommandEncoder>)encoder
        camera:(nonnull alloy3d::CameraData *)camera
         phase:(ScenePhase)phase;
- (void)render:(nullable id<MTLRenderCommandEncoder>)encoder
        camera:(nonnull alloy3d::CameraData *)camera
         phase:(ScenePhase)phase
        ranges:(alloy3d::metal::IndexRangeSelector *_Nullable)selector;
- (void)setModelVisibility:(const alloy3d::ModelVisibility3D &)visibility;
- (void)setBackgroundProjection:(const alloy3d::BackgroundProjection3D &)projection;
- (bool)hasBackground;
- (alloy3d::CameraData)backgroundCamera:(const alloy3d::CameraData &)camera;
- (void)setModelWind:(const alloy3d::ModelWind3D &)wind;
- (void)setModelCoverage:(simd_float2)interval;
- (void)setFrustumCulling:(bool)enabled;
- (void)setShadowCulling:(bool)enabled;
- (void)setOpaqueBatching:(bool)enabled;
- (void)setTransparentBatching:(bool)enabled;
- (void)setHeightFog:(const alloy3d::HeightFog3D &)fog;
- (void)setModelTransmission:(const alloy3d::ModelTransmission3D &)transmission;
- (void)setModelMaterialDetail:(const alloy3d::ModelMaterialDetail3D &)detail;
- (void)setModelNormalMapping:(const alloy3d::ModelNormalMapping3D &)mapping;
- (void)setModelTextureSampling:(const alloy3d::ModelTextureSampling3D &)sampling;

- (nonnull instancetype)initWithMetalKitView:(nonnull MTKView *)view
                                   shaderlib:(nonnull id<MTLLibrary>)library
                                 colorFormat:(MTLPixelFormat)format;
- (nonnull instancetype)initWithMetalKitView:(nonnull MTKView *)view
                                   shaderlib:(nonnull id<MTLLibrary>)library;
- (void)render:(nullable id<MTLRenderCommandEncoder>)renderEncoder
        camera:(nonnull alloy3d::CameraData *)camera;
- (void)drawLine:(simd_float3)from to:(simd_float3)to color:(simd_float4)color;
- (void)drawTriangle:(simd_float3)p0 p1:(simd_float3)p1 p2:(simd_float3)p2 color:(simd_float4)color;
- (void)drawPlane:(simd_float3)p0
               p1:(simd_float3)p1
               p2:(simd_float3)p2
               p3:(simd_float3)p3
            color:(simd_float4)color;
- (void)drawSphere:(simd_float3)center
            radius:(float)radius
             color:(simd_float4)color
            slices:(int)slices
            stacks:(int)stacks;
- (void)drawBox:(simd_float3)center size:(simd_float3)size color:(simd_float4)color;
- (void)drawBox:(simd_float3)center
           size:(simd_float3)size
      rotationY:(float)rotationY
          color:(simd_float4)color;
- (void)drawBox:(simd_float3)center
           size:(simd_float3)size
       rotation:(simd_float3)rotation
          color:(simd_float4)color;
- (void)drawCylinder:(simd_float3)center
              radius:(float)radius
              height:(float)height
               color:(simd_float4)color
            segments:(int)segments;
- (void)drawCylinder:(simd_float3)center
              radius:(float)radius
              height:(float)height
            rotation:(simd_float3)rotation
               color:(simd_float4)color
            segments:(int)segments;
- (void)drawCone:(simd_float3)center
          radius:(float)radius
          height:(float)height
           color:(simd_float4)color
        segments:(int)segments;
- (void)drawCone:(simd_float3)center
          radius:(float)radius
          height:(float)height
        rotation:(simd_float3)rotation
           color:(simd_float4)color
        segments:(int)segments;
- (void)drawCone:(simd_float3)center
       direction:(simd_float3)direction
          radius:(float)radius
          height:(float)height
           color:(simd_float4)color
        segments:(int)segments;
- (void)setTextFont:(nonnull NSString *)fontName;
- (void)setTextFontSize:(float)fontSize;
- (void)drawText:(nonnull NSString *)message
        position:(simd_float3)position
      lineHeight:(float)lineHeight
           align:(DrawText3DAlign)align
           color:(simd_float4)color;
- (void)drawText:(nonnull NSString *)message
        position:(simd_float3)position
      lineHeight:(float)lineHeight
        rotation:(simd_float3)rotation
           align:(DrawText3DAlign)align
           color:(simd_float4)color;
- (void)drawModel:(nonnull MetalModel *)model
         position:(simd_float3)position
         rotation:(simd_float3)rotation
            scale:(simd_float3)scale
            color:(simd_float4)color;
- (alloy3d::ModelShaderPtr)createModelShader:(std::string_view)source
                                 diagnostics:(std::string &)diagnostics;
- (alloy3d::ModelShaderPtr)createModelShaderSet:(std::span<const alloy3d::ModelMaterialStyle3D>)styles
                                        fallback:(alloy3d::ModelShaderPtr)fallback;
- (bool)setModelShader:(alloy3d::ModelShaderPtr)shader parameters:(simd_float4)parameters;
- (void)setModelTextureTransform:(const alloy3d::ModelTextureTransform3D &)transform;
- (void)setModelHighlight:(const alloy3d::ModelHighlight3D &)highlight;
- (void)setModelLighting:(const alloy3d::ModelLighting3D &)settings;
- (void)submitModelLights:(nonnull MetalModel *)model
                 position:(simd_float3)position
                 rotation:(simd_float3)rotation
                    scale:(simd_float3)scale;
- (alloy3d::LightStats3D)lightStats;
- (void)setLightDirection:(simd_float3)direction ambient:(float)ambient diffuse:(float)diffuse;
- (void)setDirectionalLight:(const alloy3d::DirectionalLight3D &)light;
- (void)setDirectionalShadow:(const alloy3d::DirectionalShadow3D &)shadow;
// Internal experiment: mark one submitted model for this frame's cached directional pass.
- (void)setDynamicShadowModel:(nonnull MetalModel *)model;
- (void)setSkyVisibility:(const alloy3d::SkyVisibility3D &)settings texels:(std::span<const uint8_t>)texels;
- (void)setDiffuseProbeGrid:(const alloy3d::DiffuseProbeGrid3D &)settings texels:(std::span<const uint8_t>)texels;
- (void)setSunlightMask:(const alloy3d::SunlightMask3D &)settings texels:(std::span<const uint8_t>)texels;
- (void)setModelSunlightReceiver:(bool)receiver;
- (void)setFog:(const alloy3d::Fog3D &)fog;
- (void)setImageBasedLight:(const alloy3d::ImageBasedLight3D &)light;
- (void)setHemisphereLight:(const alloy3d::HemisphereLight3D &)light;
// Encode before the color pass, using the same queue, camera and current frame page.
- (void)encodeShadowMap:(nonnull id<MTLCommandBuffer>)commands
                 camera:(nonnull alloy3d::CameraData *)camera;
- (void)encodeShadowMap:(nonnull id<MTLCommandBuffer>)commands
                 camera:(nonnull alloy3d::CameraData *)camera
                timings:(alloy3d::metal::PassTimings *_Nullable)timings;
- (NSUInteger)shadowDrawCallCount;

- (void)discardFrame;
- (void)drawModelInstances:(nonnull MetalModel *)model
                 instances:(std::span<const alloy3d::ModelInstance>)instances;
// Internal GPU test: upright trees, two levels sharing one placement range.
// Unsupported frames draw only the detailed model.
- (void)drawModelInstances:(nonnull MetalModel *)model
                 instances:(std::span<const alloy3d::ModelInstance>)instances
                   treeLow:(nullable MetalModel *)low
                 threshold:(float)threshold;
// Number of model draw calls encoded by the most recent render, for diagnostics.
- (NSUInteger)modelDrawCallCount;
- (alloy3d::metal::InstanceReuse)instanceReuse;
// Internal experiments only. Passing nil disables the corresponding pipeline.
- (bool)setSharedPositionLibrary:(nullable id<MTLLibrary>)library;
- (NSUInteger)sharedPositionDrawCallCount;
- (bool)setWorldInstanceLibrary:(nullable id<MTLLibrary>)library indirect:(bool)indirect;
- (bool)enableGPUInstanceCulling:(nonnull id<MTLLibrary>)library;
- (void)encodeInstanceCulling:(nonnull id<MTLCommandBuffer>)commands
                       camera:(const alloy3d::CameraData &)camera;
// Verification only, after GPU completion and before reusing this page.
- (size_t)verifyInstanceCulling:(size_t)page;
- (void)beginFrame;
- (void)setTextBitmapLimit:(NSUInteger)bitmapBytes textureLimit:(NSUInteger)textureBytes;
- (void)releaseUnusedMemory;
- (alloy3d::RenderMemoryStats)memoryStats;

@end
