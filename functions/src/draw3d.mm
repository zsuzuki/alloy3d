//
// Copyright 2024 Y.Suzuki(wave.suzuki.z@gmail.com)
//
#include "dsemaphore.h"
#include "ibl.h"
#include "instance_culling.h"
#include "planar_reflection.h"
#include "model_shader_source.h"
#include "model_placement.h"
#include "point_shadow_cache.h"
#include "shader_def.h"
#import <Metal/Metal.h>
#include <algorithm>
#import <alloy3d/camera.h>
#import <alloy3d/metal/draw3d.h>
#import <alloy3d/metal/font_render.h>
#import <alloy3d/metal/memory_cache.h>
#include <alloy3d/metal/normal_matrix.h>
#include <alloy3d/metal/post_process.h>
#include <alloy3d/metal/pass_timings.h>
#import <alloy3d/metal/texture.h>
#include <alloy3d/metal/vertex_buffer.h>
#include <alloy3d/shadow_camera.h>
#include <alloy3d/visibility.h>
#include <arm_neon.h>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <memory>
#include <simd/simd.h>
#include <utility>
#include <vector>

namespace
{
constexpr float Pi = 3.14159265358979323846f;

int ScaleParity(simd_float3 scale)
{
  const float det = scale.x * scale.y * scale.z;
  return !std::isfinite(det) || det == 0 ? 0 : (det < 0 ? -1 : 1);
}

MTLCullMode ModelCullMode(ModelPart *part, int parity)
{
  if (!parity || part.doubleSided)
    return MTLCullModeNone;
  const auto winding = parity * part.hardwareCullParity;
  return !winding ? MTLCullModeNone : winding < 0 ? MTLCullModeFront : MTLCullModeBack;
}

// One previous submission, not one copy per in-flight page. The base uniform
// prefix survives page rotation; compacted and transparent ranges never do.
struct InstanceHistory
{
  static constexpr size_t             threshold = 4096, blockSize = 64;
  std::vector<alloy3d::ModelInstance> previous;
  std::vector<uint8_t>                validPages;
  simd_float4x4                       views[3]{};
  bool                                hasTransforms = false;
  bool                                worldSpace[3]{};

  void finish(std::vector<alloy3d::ModelInstance> &current)
  {
    if (current.size() >= threshold)
      previous.swap(current);
    else
      previous.clear();
    current.clear();
  }
};

struct DrawText3D
{
  TextTexturePtr texture;
  simd_float3    pos[4];
  simd_float4    color;
};

struct MetalModelShader final : alloy3d::ModelShader
{
  std::shared_ptr<const int> owner;
  struct Style
  {
    std::string name;
    std::shared_ptr<MetalModelShader> shader;
    simd_float4 parameters, outline;
  };
  std::vector<Style> styles; // Empty for individual shader handles.
  std::shared_ptr<MetalModelShader> fallback;
  id<MTLRenderPipelineState> pipelines[6] =
      {}; // opaque, blend, instances, blend instances, coverage, coverage instances
  ~MetalModelShader() override
  {
    for (auto pipeline : pipelines)
      [pipeline release];
  }
};

enum ModelMode { Standard, Blended, AlphaToCoverage, Solid, ModelModeCount };

id<MTLFunction> NewModelFragment(id<MTLLibrary> library, bool coverage, NSError **error,
                                 bool solid = false, bool sharePositions = false)
{
  auto values = [[MTLFunctionConstantValues alloc] init];
  [values setConstantValue:&coverage type:MTLDataTypeBool atIndex:0];
  [values setConstantValue:&solid type:MTLDataTypeBool atIndex:1];
  if (sharePositions)
    [values setConstantValue:&sharePositions type:MTLDataTypeBool atIndex:2];
  auto function = [library newFunctionWithName:@"modelFrag3d" constantValues:values error:error];
  [values release];
  return function;
}

struct TreeLevels
{
  MetalModel *low;
  simd_float3 metric;
  TreeLevels(MetalModel *model, simd_float3 size) : low([model retain]), metric(size) {}
  TreeLevels(const TreeLevels &)            = delete;
  TreeLevels &operator=(const TreeLevels &) = delete;
  ~TreeLevels() { [low release]; }
};

struct DrawModel3D
{
  std::unique_ptr<TreeLevels> trees;
  // Compute jobs and indirect commands must visit the exact same parts in order.
  template <class Visit> bool visitWorldParts(Visit visit) const
  {
    auto lod = trees ? trees->metric : simd_float3{};
    for (ModelPart *part in model.parts)
      if (!visit(part, lod))
        return false;
    if (trees)
    {
      lod.z = -lod.z;
      for (ModelPart *part in trees->low.parts)
        if (!visit(part, lod))
          return false;
    }
    return true;
  }
  MetalModel                       *model;
  simd_float3                       position;
  simd_float3                       rotation;
  simd_float3                       scale;
  simd_float4                       color;
  std::shared_ptr<MetalModelShader> shader;
  simd_float4                       parameters{};
  alloy3d::ModelHighlight3D         highlight;
  alloy3d::ModelTextureTransform3D  textureTransform;
  uint32_t                          maxAnisotropy   = 1;
  bool                              alphaToCoverage = false;
  bool                              fullInstanceCoverage = false;
  bool                              autoBatch = false;
  // Unknown for mixed, singular or dynamically assembled transparent runs.
  int                               instanceParity = 0;
  int placementParity() const { return instanceCount ? instanceParity : ScaleParity(scale); }
  float                             normalStrength  = 1;
  bool                              materialDetail  = false;
  alloy3d::ModelTransmission3D      transmission;
  simd_float2                       coverage = {0, 1};
  alloy3d::ModelWind3D              wind;
  alloy3d::ModelVisibility3D        visibility;
  bool                              sunlightReceiver = false;
  float                             softDistance = 0;
  alloy3d::ModelScreenSpace3D       screenSpace;
  NSUInteger                        instanceOffset = 0;
  NSUInteger                        instanceCount  = 0;
  size_t shadowOffset = 0; // Filled after submission, before encoding depth passes.

  DrawModel3D(MetalModel *m, simd_float3 p, simd_float3 r, simd_float3 s, simd_float4 c)
      : model([m retain]), position(p), rotation(r), scale(s), color(c)
  {
  }
  DrawModel3D(MetalModel *m, NSUInteger offset, NSUInteger count)
      : model([m retain]), position{}, rotation{}, scale{}, color{}, instanceOffset(offset),
        instanceCount(count)
  {
  }
  DrawModel3D(const DrawModel3D &)            = delete;
  DrawModel3D &operator=(const DrawModel3D &) = delete;
  DrawModel3D(DrawModel3D &&other) noexcept
      : trees(std::move(other.trees)), model(std::exchange(other.model, nil)),
        position(other.position), rotation(other.rotation), scale(other.scale), color(other.color),
        shader(std::move(other.shader)), parameters(other.parameters), highlight(other.highlight),
        textureTransform(other.textureTransform), maxAnisotropy(other.maxAnisotropy),
        alphaToCoverage(other.alphaToCoverage), fullInstanceCoverage(other.fullInstanceCoverage),
        autoBatch(other.autoBatch), instanceParity(other.instanceParity),
        normalStrength(other.normalStrength), materialDetail(other.materialDetail),
        transmission(other.transmission), coverage(other.coverage), wind(other.wind),
        visibility(other.visibility), softDistance(other.softDistance),
        sunlightReceiver(other.sunlightReceiver), screenSpace(other.screenSpace),
        instanceOffset(other.instanceOffset), instanceCount(other.instanceCount)
  {
  }
  ~DrawModel3D() { [model release]; }
  DrawModel3D(const DrawModel3D &source, NSUInteger offset, NSUInteger count)
      : DrawModel3D(source.model, offset, count)
  {
    shader           = source.shader;
    parameters       = source.parameters;
    highlight        = source.highlight;
    textureTransform = source.textureTransform;
    maxAnisotropy    = source.maxAnisotropy;
    alphaToCoverage  = source.alphaToCoverage;
    fullInstanceCoverage = source.fullInstanceCoverage;
    instanceParity   = source.instanceParity;
    normalStrength   = source.normalStrength;
    materialDetail   = source.materialDetail;
    transmission     = source.transmission;
    coverage         = source.coverage;
    wind             = source.wind;
    visibility       = source.visibility;
    softDistance     = source.softDistance;
    screenSpace      = source.screenSpace;
    sunlightReceiver = source.sunlightReceiver;
  }
  // Called only for adjacent scalar submissions. Never reorder parts, merge
  // explicit instance lists, or collect outlines into a separate draw.
  bool appendOpaque(const DrawModel3D &next, std::vector<alloy3d::ModelInstance> &placements,
                    size_t limit)
  {
    if (!autoBatch || model != next.model || visibility.background != next.visibility.background ||
        !sameStyle(next))
      return false;
    const auto placement = [](const DrawModel3D &d) -> alloy3d::ModelInstance
    { return {d.position, d.rotation, d.scale, d.color, d.coverage}; };
    const auto full = [](simd_float2 c) { return c.x == 0 && c.y == 1; };
    if (!instanceCount)
    {
      if (model.parts.count != 1 || model.parts.firstObject.alphaMode != 0 ||
          placements.size() + 2 > limit)
        return false;
      const auto offset = placements.size();
      placements.insert(placements.end(), {placement(*this), placement(next)});
      instanceOffset = offset;
      instanceCount = 2;
      instanceParity = ScaleParity(scale);
      fullInstanceCoverage = full(coverage);
    }
    else
    {
      if (placements.size() >= limit)
        return false;
      placements.push_back(placement(next));
      ++instanceCount;
    }
    if (instanceParity != ScaleParity(next.scale))
      instanceParity = 0;
    fullInstanceCoverage &= full(next.coverage);
    return true;
  }

  bool sameStyle(const DrawModel3D &other) const
  {
    return sunlightReceiver == other.sunlightReceiver && screenSpace.refraction == other.screenSpace.refraction &&
           screenSpace.refractionPixels == other.screenSpace.refractionPixels &&
           screenSpace.reflection == other.screenSpace.reflection &&
           screenSpace.maxDistance == other.screenSpace.maxDistance &&
           screenSpace.thickness == other.screenSpace.thickness &&
           softDistance == other.softDistance && visibility.visible == other.visibility.visible &&
           visibility.occluded == other.visibility.occluded &&
           visibility.planarReceiver == other.visibility.planarReceiver &&
           visibility.reflectInPlane == other.visibility.reflectInPlane &&
           visibility.castShadow == other.visibility.castShadow && shader == other.shader &&
           simd_all(parameters == other.parameters) &&
           highlight.strength == other.highlight.strength &&
           highlight.shininess == other.highlight.shininess &&
           simd_all(textureTransform.scale == other.textureTransform.scale) &&
           simd_all(textureTransform.offset == other.textureTransform.offset) &&
           maxAnisotropy == other.maxAnisotropy && alphaToCoverage == other.alphaToCoverage &&
           normalStrength == other.normalStrength && wind.strength == other.wind.strength &&
           wind.time == other.wind.time && simd_all(wind.direction == other.wind.direction) &&
           wind.baseHeight == other.wind.baseHeight && wind.tipHeight == other.wind.tipHeight &&
           wind.frequency == other.wind.frequency && materialDetail == other.materialDetail &&
           transmission.strength == other.transmission.strength &&
           simd_all(transmission.color == other.transmission.color);
  }
};

float WindPhase(simd_float3 position) { return position.x * .65f + position.z * .38f; }

template <class Placement>
void WriteInstance(ModelInstanceUniforms &target, const Placement &source, simd_float4x4 modelView)
{
  target.modelView       = modelView;
  target.normalTransform = alloy3d::metal::NormalMatrix(modelView);
  target.color           = source.color;
  target.coverage        = source.coverage;
  target.windPhase       = WindPhase(source.position);
}

void  SetWindUniforms(MaterialUniforms &material, const DrawModel3D &draw)
{
  material.wind      = {draw.wind.direction.x,
                        draw.wind.direction.y,
                        draw.wind.strength,
                        draw.wind.time * draw.wind.frequency};
  material.windShape = {draw.wind.baseHeight,
                        1.f / (draw.wind.tipHeight - draw.wind.baseHeight),
                        draw.wind.strength > 0 ? WindPhase(draw.position) : 0.f,
                        0};
}
alloy3d::Bounds3D WindBounds(alloy3d::Bounds3D bounds, const alloy3d::ModelWind3D &wind)
{
  if (bounds.isValid() && wind.strength > 0)
  {
    auto expansion = simd_make_float3(
        std::abs(wind.direction.x) * wind.strength, 0, std::abs(wind.direction.y) * wind.strength);
    bounds.min -= expansion;
    bounds.max += expansion;
  }
  return bounds;
}

struct ShadowPlacement
{
  alloy3d::Bounds3D bounds;
  bool              culled;
};

struct TransparentPart
{
  const DrawModel3D *draw;
  ModelPart         *part;
  float              depth;
  size_t             order;
};

int ClampSegments(int value, int minValue) { return value < minValue ? minValue : value; }

// Compare ordered shadow inputs, not object addresses or approximate bounds.
// A single map is read/written only by the renderer's ordered GPU queue.
class DirectionalShadowCache
{
  struct Caster
  {
    simd_float3 position, rotation, scale;
    simd_float4 uv;
    simd_float2 coverage;
    uint32_t    anisotropy;
    size_t      parts;
    bool        operator==(const Caster &b) const
    {
      return parts == b.parts && anisotropy == b.anisotropy && simd_all(position == b.position) &&
             simd_all(rotation == b.rotation) && simd_all(scale == b.scale) &&
             simd_all(uv == b.uv) && simd_all(coverage == b.coverage);
    }
  };
  std::vector<Caster>               casters_;
  std::vector<uint64_t>             revisions_;
  simd_float4x4                     projection_{};
  float                             slope_   = 0;
  bool                              culling_ = false;
  std::shared_ptr<std::atomic_bool> valid_;

public:
  bool eligible() const { return bool(valid_); }
  void invalidate() { valid_.reset(); }
  void clear()
  {
    invalidate();
    std::vector<Caster>().swap(casters_);
    std::vector<uint64_t>().swap(revisions_);
  }

  bool matches(const std::vector<DrawModel3D> &draws, const simd_float4x4 &projection, float slope,
               bool culling, MetalModel *exclude = nil)
  {
    auto   previous = std::move(valid_);
    bool   same     = previous && previous->load() && simd_equal(projection_, projection) &&
                      slope_ == slope && culling_ == culling;
    size_t count = 0, parts = 0;
    for (const auto &draw : draws)
    {
      if (draw.model == exclude || !draw.visibility.castShadow || draw.visibility.background ||
          (!draw.instanceCount && draw.color.w < 1))
        continue;
      // Instance uniforms currently include the view matrix. Never reuse their
      // depth after a camera change, nor assume wind-deformed vertices are static.
      if (draw.instanceCount || draw.wind.strength > 0)
        return false;
      Caster key{draw.position,
                 draw.rotation,
                 draw.scale,
                 simd_make_float4(draw.textureTransform.scale, draw.textureTransform.offset),
                 draw.coverage,
                 draw.maxAnisotropy,
                 draw.model.parts.count};
      if (count == casters_.size())
      {
        same = false;
        casters_.push_back(key);
      }
      else if (!(casters_[count] == key))
      {
        same            = false;
        casters_[count] = key;
      }
      ++count;
      for (ModelPart *part in draw.model.parts)
      {
        const auto revision = part.shadowRevision;
        if (parts == revisions_.size())
        {
          same = false;
          revisions_.push_back(revision);
        }
        else if (revision != revisions_[parts])
        {
          same              = false;
          revisions_[parts] = revision;
        }
        ++parts;
      }
    }
    same &= count == casters_.size() && parts == revisions_.size();
    casters_.resize(count);
    revisions_.resize(parts);
    projection_ = projection;
    slope_      = slope;
    culling_    = culling;
    valid_      = same ? std::move(previous) : std::make_shared<std::atomic_bool>(false);
    return same;
  }

  void encoded(id<MTLCommandBuffer> commands)
  {
    if (!valid_)
      return;
    // A failed producer must not validate this map, or invalidate a later one.
    auto valid = valid_;
    valid->store(true);
    [commands addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
      if (buffer.status != MTLCommandBufferStatusCompleted)
        valid->store(false);
    }];
  }
};

void BuildBasis(simd_float3 axis, simd_float3 &basisX, simd_float3 &basisZ)
{
  auto helper = std::fabs(axis.y) < 0.95f ? simd_make_float3(0.0f, 1.0f, 0.0f)
                                          : simd_make_float3(1.0f, 0.0f, 0.0f);
  basisX      = simd_normalize(simd_cross(helper, axis));
  basisZ      = simd_normalize(simd_cross(axis, basisX));
}

using alloy3d::metal::BuildEulerBasis;
using alloy3d::metal::BuildModelMatrix;

} // namespace

@interface Draw3D ()
- (bool)encodeDepth:(id<MTLCommandBuffer>)commands
             camera:(alloy3d::CameraData *)camera
              light:(const alloy3d::CameraData &)lightCamera
                map:(id<MTLTexture>)map
              slice:(NSUInteger)slice
              point:(bool)point
            timings:(alloy3d::metal::PassTimings *)timings
              split:(bool)split;
@end

// Validate before replacing an immutable 3D lighting texture. An empty upload
// only changes settings and reuses the previous allocation.
template<class T>
static void UpdateLightVolume(id<MTLDevice> device, id<MTLTexture> &textureRef, const T &settings,
                              std::span<const uint8_t> texels, bool directional)
{
  auto size = settings.size;
  if (!(settings.strength >= 0 && settings.strength <= 1 && settings.normalBias >= 0 &&
        std::isfinite(settings.normalBias)))
    throw std::invalid_argument("Invalid lighting volume strength or bias");
  for (int i = 0; i < 3; ++i)
    if (!std::isfinite(settings.origin[i]) || !(settings.extent[i] > 0) ||
        !std::isfinite(settings.extent[i]) || !std::isfinite(1.f / settings.extent[i]) ||
        size[i] > 2048 || (!size[i] && (settings.strength > 0 || !texels.empty())))
      throw std::invalid_argument("Invalid lighting volume dimensions or bounds");
  if (directional && size.z > 1024)
    throw std::invalid_argument("Probe grid too deep for two slabs");
  const size_t stride = directional ? 4 : 1;
  if (directional) size.z *= 2;
  if (texels.empty()) {
    if (settings.strength > 0 && (!textureRef || textureRef.width != size.x ||
        textureRef.height != size.y || textureRef.depth != size.z))
      throw std::invalid_argument("Missing matching lighting texture");
  } else {
    if (texels.size() != size_t(size.x) * size.y * size.z * stride)
      throw std::invalid_argument("Invalid lighting volume texel count");
    auto desc = [[[MTLTextureDescriptor alloc] init] autorelease];
    desc.textureType = MTLTextureType3D;
    desc.pixelFormat = directional ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatR8Unorm;
    desc.width = size.x;
    desc.height = size.y;
    desc.depth = size.z;
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead;
    auto texture = [device newTextureWithDescriptor:desc];
    if (!texture) throw std::bad_alloc();
    [texture replaceRegion:MTLRegionMake3D(0,0,0,size.x,size.y,size.z) mipmapLevel:0 slice:0
                 withBytes:texels.data() bytesPerRow:size.x*stride bytesPerImage:size.x*stride*size.y];
    [textureRef release];
    textureRef = texture;
  }
}

namespace alloy3d
{
struct VisibilityVolume3D
{
  SkyVisibility3D settings;
  id<MTLTexture>  texture = nil;
  ~VisibilityVolume3D() { [texture release]; }
};

VisibilityVolumePtr metal::CreateVisibilityVolume3D(id<MTLDevice> device,
                                                     const SkyVisibility3D &settings,
                                                     std::span<const uint8_t> texels)
{
  if (!device || texels.empty())
    throw std::invalid_argument("A visibility volume needs a device and texels");
  auto volume = std::make_shared<VisibilityVolume3D>();
  volume->settings = settings;
  UpdateLightVolume(device, volume->texture, settings, texels, false);
  return volume;
}
} // namespace alloy3d

@implementation Draw3D
{
  id<MTLDevice>  device_;
  MTLPixelFormat colorFormat_;
  MTLPixelFormat depthFormat_;
  NSUInteger     sampleCount_;
  CGFloat        contentScale_;
  NSUInteger     pageIndex_;

  id<MTLRenderPipelineState>                          pipelineState_;
  id<MTLRenderPipelineState>                          pipelineStateText_;
  id<MTLRenderPipelineState>                          pipelineStateModel_[ModelModeCount];
  id<MTLRenderPipelineState>                          sharedPositionPipeline_;
  id<MTLRenderPipelineState>                          outlinePipeline_[2];
  id<MTLRenderPipelineState>                          pipelineStateModelInstances_[ModelModeCount];
  bool                                                transparentBatching_;
  bool                                                opaqueBatching_;
  size_t                                              instanceLimit_;
  bool                                                frustumCulling_;
  bool                                                shadowCulling_;
  simd_float2                                         modelCoverage_;
  alloy3d::ModelWind3D                                modelWind_;
  alloy3d::ModelVisibility3D                          modelVisibility_;
  alloy3d::BackgroundProjection3D                    backgroundProjection_;
  bool                                               backgroundRendered_;
  float                                               softDistance_;
  alloy3d::ModelScreenSpace3D                         screenSpace_;
  id<MTLTexture>                                      sceneColor_, sceneDepth_;
  size_t                                              instanceUsed_;
  id<MTLDepthStencilState>                            modelDepth_[2][2]; // [reversed][blend]
  std::vector<TransparentPart>                        transparentParts_;
  id<MTLBuffer>                                       uniformBuffer_[3][4];
  alloy3d::PlanarReflection3D                         planar_;
  alloy3d::metal::ReflectionTargets                   reflection_[3];
  alloy3d::metal::VertexBuffer<PunctualUniforms>      reflectedLights_[3];
  bool                                               reflected_;
  alloy3d::metal::VertexBuffer<VertexDataPrim3D>      vertices_[3];
  alloy3d::metal::VertexBuffer<VertexDataPrim3D>      verticesPlane_[3];
  alloy3d::metal::VertexBuffer<VertexData3D>          textVertices_[3];
  id<MTLTexture>                                      whiteTexture_;
  NSUInteger                                          nbPrimitives_;
  NSUInteger                                          nbPlanes_;
  simd_float3                                         lightDirection_;
  simd_float3                                         lightColor_;
  float                                               ambientIntensity_;
  float                                               diffuseIntensity_;
  FontRender                                         *fontRender_;
  MemoryCache                                        *textTextureCache_;
  bool                                                releasePending_[3];
  std::vector<DrawText3D>                            drawTextList_;
  std::vector<DrawModel3D>                            drawModelList_;
  std::vector<alloy3d::ModelInstance>                 modelInstances_;
  std::vector<simd_float4x4>                          instanceTransforms_;
  InstanceHistory                                     instanceHistory_;
  alloy3d::metal::InstanceReuse                        instanceReuse_;
  std::vector<size_t>                                 visibleInstances_;
  alloy3d::metal::VertexBuffer<ModelInstanceUniforms> instanceBuffers_[3];
  alloy3d::metal::VertexBuffer<uint32_t>              visibleIDs_[3];
  id<MTLRenderPipelineState>                          worldInstancePipeline_;
  id<MTLRenderPipelineState>                          worldMaskPipeline_;
  bool                                               indirectWorldInstances_;
  std::unique_ptr<alloy3d::metal::InstanceCulling>     instanceCuller_;
  alloy3d::metal::VertexBuffer<MTLDrawIndexedPrimitivesIndirectArguments> indirectArgs_[3];
  NSUInteger                                          modelDrawCalls_;
  NSUInteger                                          sharedPositionDrawCalls_;
  alloy3d::ModelLighting3D                            modelLighting_;
  std::vector<PunctualUniforms>                       lights_;
  std::vector<float>                                  lightWeights_;
  bool                                                lightsPrepared_;
  std::vector<ShadowPlacement>                        shadowPlacements_;
  std::vector<uint8_t>                                shadowInstanceMask_;
  alloy3d::metal::LightGrid                           grid_;
  alloy3d::metal::PointShadowCache                    pointCache_;
  alloy3d::metal::VertexBuffer<PunctualUniforms>      lightBuffers_[3];
  id<MTLTexture>                                      pointFallback_;
  alloy3d::LightStats3D                               lastLightStats_;
  alloy3d::LightStats3D                               lightStats_;

  std::shared_ptr<const int>        shaderOwner_;
  std::shared_ptr<MetalModelShader> modelShader_;
  simd_float4                       shaderParameters_;
  alloy3d::ModelHighlight3D         modelHighlight_;
  alloy3d::ModelTextureTransform3D  modelTextureTransform_;
  alloy3d::ModelTextureSampling3D   modelTextureSampling_;
  alloy3d::ModelNormalMapping3D     modelNormalMapping_;
  alloy3d::ModelMaterialDetail3D    modelMaterialDetail_;
  alloy3d::ModelTransmission3D      modelTransmission_;
  id<MTLSamplerState>               modelSamplers_[17]; // Bounded lazy cache, index 1..16.

  SimpleLock                   primLock_;
  SimpleLock                   planeLock_;
  alloy3d::DirectionalShadow3D shadowSettings_;
  alloy3d::SkyVisibility3D skySettings_;
  id<MTLTexture> skyTexture_, skyFallback_;
  alloy3d::VisibilityVolumePtr iblVisibility_;
  alloy3d::DiffuseProbeGrid3D probeSettings_;
  id<MTLTexture> probeTexture_;
  alloy3d::SunlightMask3D sunlightSettings_;
  id<MTLTexture> sunlightTexture_;
  bool modelSunlightReceiver_;
  alloy3d::Fog3D               fogSettings_;
  alloy3d::HemisphereLight3D   hemisphereSettings_;
  alloy3d::ImageBasedLight3D   iblSettings_;
  std::shared_ptr<IBLTextures> iblTextures_;
  std::string iblLoadedPath_;
  id<MTLTexture>              iblFallback_;
  alloy3d::HeightFog3D         heightFogSettings_;
  float                        fogInverseRange_;
  id<MTLTexture>               shadowMaps_[3];
  NSUInteger                   shadowPage_;
  DirectionalShadowCache       directionalCache_, staticCache_;
  id<MTLTexture>               staticDepth_;
  MetalModel                   *dynamicShadowModel_; // borrowed for this frame
  id<MTLTexture>               shadowFallback_;
  id<MTLRenderPipelineState>   opaqueInstanceShadow_;
  id<MTLRenderPipelineState>   shadowPipelines_[3]; // primitive, model, instanced model
  simd_float4x4                lightViewProjection_;
  bool                         hadPlanes_;
  bool                         shadowReady_, instancesPrepared_, deferInstanceUniforms_;
  NSUInteger                   shadowDrawCalls_;

  SimpleLock textLock_;
  SimpleLock modelLock_;
}

//
- (void)initializePipeline:(id<MTLLibrary>)library
{
  NSError *error        = nil;
  auto     pipelineDesc = [[MTLRenderPipelineDescriptor alloc] init];

  auto vertexFunction   = [library newFunctionWithName:@"primVert3d"];
  auto fragmentFunction = [library newFunctionWithName:@"primFrag3d"];

  // text
  pipelineDesc.label                        = @"PipelinePrim3D";
  pipelineDesc.rasterSampleCount            = sampleCount_;
  pipelineDesc.vertexFunction               = vertexFunction;
  pipelineDesc.fragmentFunction             = fragmentFunction;
  pipelineDesc.vertexDescriptor             = nil;
  pipelineDesc.depthAttachmentPixelFormat   = depthFormat_;
  pipelineDesc.stencilAttachmentPixelFormat = depthFormat_;

  auto colorAttachment                      = pipelineDesc.colorAttachments[0];
  colorAttachment.pixelFormat               = colorFormat_;
  colorAttachment.blendingEnabled           = YES;
  colorAttachment.sourceRGBBlendFactor      = MTLBlendFactorSourceAlpha;
  colorAttachment.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
  colorAttachment.rgbBlendOperation         = MTLBlendOperationAdd;

  pipelineState_ = [device_ newRenderPipelineStateWithDescriptor:pipelineDesc error:&error];
  [vertexFunction release];
  [fragmentFunction release];

  vertexFunction   = [library newFunctionWithName:@"textVert3d"];
  fragmentFunction = [library newFunctionWithName:@"textFrag3d"];

  pipelineDesc.label            = @"PipelineText3D";
  pipelineDesc.vertexFunction   = vertexFunction;
  pipelineDesc.fragmentFunction = fragmentFunction;

  pipelineStateText_ = [device_ newRenderPipelineStateWithDescriptor:pipelineDesc error:&error];
  [vertexFunction release];
  [fragmentFunction release];

  vertexFunction   = [library newFunctionWithName:@"modelVert3d"];
  fragmentFunction = NewModelFragment(library, false, &error);

  pipelineDesc.label            = @"PipelineModel3D";
  pipelineDesc.vertexFunction   = vertexFunction;
  pipelineDesc.fragmentFunction = fragmentFunction;

  auto coverageFragment = NewModelFragment(library, true, &error);
  auto solidFragment = NewModelFragment(library, false, &error, true);
  if (!fragmentFunction || !coverageFragment || !solidFragment)
    throw std::runtime_error("Alloy3D model fragment specialization failed");
  auto configureMode = [&](int mode)
  {
    pipelineDesc.fragmentFunction = mode == Solid ? solidFragment
                                    : mode == AlphaToCoverage ? coverageFragment : fragmentFunction;
    pipelineDesc.alphaToCoverageEnabled = pipelineDesc.alphaToOneEnabled =
        sampleCount_ > 1 && mode == AlphaToCoverage;
  };
  for (int mode = 0; mode < ModelModeCount; ++mode)
  {
    const bool blend = mode == Blended;
    configureMode(mode);
    colorAttachment.blendingEnabled             = blend;
    colorAttachment.sourceAlphaBlendFactor      = MTLBlendFactorOne;
    colorAttachment.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    pipelineStateModel_[mode] = [device_ newRenderPipelineStateWithDescriptor:pipelineDesc
                                                                        error:&error];
    if (!pipelineStateModel_[mode])
      throw std::runtime_error("Alloy3D model pipeline creation failed");
    if (mode < 2)
    {
      auto depth                 = [[MTLDepthStencilDescriptor alloc] init];
      depth.depthWriteEnabled    = !blend;
      depth.depthCompareFunction = MTLCompareFunctionLess;
      modelDepth_[0][mode]       = [device_ newDepthStencilStateWithDescriptor:depth];
      depth.depthCompareFunction = MTLCompareFunctionGreater;
      modelDepth_[1][mode]       = [device_ newDepthStencilStateWithDescriptor:depth];
      [depth release];
      if (!modelDepth_[0][mode] || !modelDepth_[1][mode])
        throw std::runtime_error("Alloy3D depth state creation failed");
    }
  }
  [vertexFunction release];
  vertexFunction              = [library newFunctionWithName:@"modelInstanceVert3d"];
  pipelineDesc.vertexFunction = vertexFunction;
  for (int mode = 0; mode < ModelModeCount; ++mode)
  {
    configureMode(mode);
    colorAttachment.blendingEnabled = mode == Blended;
    pipelineStateModelInstances_[mode] = [device_ newRenderPipelineStateWithDescriptor:pipelineDesc
                                                                                 error:&error];
    if (!pipelineStateModelInstances_[mode])
      throw std::runtime_error("Alloy3D instance pipeline creation failed");
  }
  [vertexFunction release];
  [fragmentFunction release];
  [coverageFragment release];
  [solidFragment release];

  pipelineDesc.label = @"Model outline";
  pipelineDesc.alphaToCoverageEnabled = pipelineDesc.alphaToOneEnabled = NO;
  pipelineDesc.fragmentFunction = [[library newFunctionWithName:@"modelOutline3d"] autorelease];
  for (int i = 0; i < 2; ++i)
  {
    pipelineDesc.vertexFunction =
        [[library newFunctionWithName:i ? @"modelInstanceVert3d" : @"modelVert3d"] autorelease];
    outlinePipeline_[i] = [device_ newRenderPipelineStateWithDescriptor:pipelineDesc error:&error];
    if (!outlinePipeline_[i])
      throw std::runtime_error("Alloy3D outline pipeline creation failed");
  }
  [pipelineDesc release];
  auto shadowDesc                          = [[MTLRenderPipelineDescriptor alloc] init];
  shadowDesc.depthAttachmentPixelFormat    = MTLPixelFormatDepth32Float;
  const std::array<NSString *, 3> vertices = {
      @"primVert3d", @"modelVert3d", @"modelInstanceVert3d"};
  for (int i = 0; i < 3; ++i)
  {
    shadowDesc.vertexFunction = [library newFunctionWithName:vertices[i]];
    shadowDesc.fragmentFunction =
        [library newFunctionWithName:i == 0 ? @"shadowPrimFrag3d" : @"shadowModelFrag3d"];
    shadowPipelines_[i] = [device_ newRenderPipelineStateWithDescriptor:shadowDesc error:&error];
    [shadowDesc.vertexFunction release];
    [shadowDesc.fragmentFunction release];
    if (!shadowPipelines_[i])
      throw std::runtime_error("Alloy3D shadow pipeline creation failed");
    if (i == 2)
    {
      // Fully covered, double-sided opaque batches never discard a shadow fragment.
      shadowDesc.fragmentFunction = nil;
      opaqueInstanceShadow_ = [device_ newRenderPipelineStateWithDescriptor:shadowDesc error:&error];
    }
  }
  [shadowDesc release];
  if (!opaqueInstanceShadow_)
    throw std::runtime_error("Alloy3D depth-only shadow pipeline creation failed");
  auto depthDesc =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                         width:1
                                                        height:1
                                                     mipmapped:NO];
  depthDesc.storageMode = MTLStorageModePrivate;
  depthDesc.usage       = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
  shadowFallback_       = [device_ newTextureWithDescriptor:depthDesc];
  pointFallback_        = [shadowFallback_ newTextureViewWithPixelFormat:MTLPixelFormatDepth32Float
                                                             textureType:MTLTextureType2DArray
                                                                  levels:NSMakeRange(0, 1)
                                                                  slices:NSMakeRange(0, 1)];
  if (!shadowFallback_ || !pointFallback_)
    throw std::bad_alloc();
}

- (alloy3d::ModelShaderPtr)createModelShader:(std::string_view)source
                                 diagnostics:(std::string &)diagnostics
{
  return [self createModelShader:source materialStage:false diagnostics:diagnostics];
}

- (alloy3d::ModelShaderPtr)createModelMaterialShader:(std::string_view)source
                                         diagnostics:(std::string &)diagnostics
{
  return [self createModelShader:source materialStage:true diagnostics:diagnostics];
}

- (alloy3d::ModelShaderPtr)createModelShader:(std::string_view)source
                               materialStage:(bool)materialStage
                                 diagnostics:(std::string &)diagnostics
{
  diagnostics.clear();
  if (source.empty() || source.find('\0') != std::string_view::npos)
  {
    diagnostics = "Model shader source must be nonempty UTF-8 without null characters";
    return {};
  }
  @autoreleasepool
  {
    std::string combined = "#include <metal_stdlib>\n#define ALLOY3D_CUSTOM_SURFACE 1\n";
    if (materialStage)
      combined += "#define ALLOY3D_CUSTOM_MATERIAL 1\n";
    combined += ModelShaderPrefix;
    combined += "\n#line 1 \"model_surface_user.metal\"\n";
    combined.append(source);
    if (materialStage)
      combined += "\nfloat3 alloy3dShade(ModelSurface s,float4 p){return s.litColor;}\n";
    combined += "\n#line 1 \"simple3d.metal\"\n";
    combined += ModelShaderBody;
    auto text = [[[NSString alloc] initWithBytes:combined.data()
                                          length:combined.size()
                                        encoding:NSUTF8StringEncoding] autorelease];
    if (!text)
    {
      diagnostics = "Model shader source is not valid UTF-8";
      return {};
    }
    NSError *error   = nil;
    auto     library = [[device_ newLibraryWithSource:text options:nil error:&error] autorelease];
    if (!library)
    {
      diagnostics =
          error ? error.localizedDescription.UTF8String : "Model shader compilation failed";
      return {};
    }
    auto shader                  = std::make_shared<MetalModelShader>();
    shader->owner                = shaderOwner_;
    auto descriptor              = [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
    descriptor.label             = @"Alloy3D custom model surface";
    descriptor.rasterSampleCount = sampleCount_;
    descriptor.depthAttachmentPixelFormat   = depthFormat_;
    descriptor.stencilAttachmentPixelFormat = depthFormat_;
    auto baseFragment     = [NewModelFragment(library, false, &error) autorelease];
    auto coverageFragment = [NewModelFragment(library, true, &error) autorelease];
    if (!baseFragment || !coverageFragment)
    {
      diagnostics = error ? error.localizedDescription.UTF8String : "Model specialization failed";
      return {};
    }
    auto color                        = descriptor.colorAttachments[0];
    color.pixelFormat                 = colorFormat_;
    color.sourceRGBBlendFactor        = MTLBlendFactorSourceAlpha;
    color.destinationRGBBlendFactor   = MTLBlendFactorOneMinusSourceAlpha;
    color.sourceAlphaBlendFactor      = MTLBlendFactorOne;
    color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    for (int i = 0; i < 6; ++i)
    {
      descriptor.vertexFunction =
          [[library newFunctionWithName:(i == 2 || i == 3 || i == 5) ? @"modelInstanceVert3d"
                                                                     : @"modelVert3d"] autorelease];
      descriptor.fragmentFunction       = i >= 4 ? coverageFragment : baseFragment;
      descriptor.alphaToCoverageEnabled = descriptor.alphaToOneEnabled = sampleCount_ > 1 && i >= 4;
      color.blendingEnabled                                            = i == 1 || i == 3;
      shader->pipelines[i] = [device_ newRenderPipelineStateWithDescriptor:descriptor error:&error];
      if (!shader->pipelines[i])
      {
        diagnostics =
            error ? error.localizedDescription.UTF8String : "Model shader pipeline creation failed";
        return {};
      }
    }
    return shader;
  }
}

- (alloy3d::ModelShaderPtr)createModelShaderSet:(std::span<const alloy3d::ModelMaterialStyle3D>)styles
                                        fallback:(alloy3d::ModelShaderPtr)fallback
{
  auto valid = [&](const alloy3d::ModelShaderPtr &shader) {
    if (!shader)
      return true;
    auto p = dynamic_cast<MetalModelShader *>(shader.get());
    return p && p->owner == shaderOwner_ && p->styles.empty();
  };
  if (styles.empty() || !valid(fallback))
    return {};
  auto result = std::make_shared<MetalModelShader>();
  result->owner = shaderOwner_;
  result->fallback = std::static_pointer_cast<MetalModelShader>(fallback);
  for (const auto &style : styles)
  {
    if (style.name.empty() || !valid(style.shader) || style.outline.w < 0 ||
        style.outline.w > 16 || std::any_of(result->styles.begin(), result->styles.end(),
            [&](const auto &entry) { return entry.name == style.name; }))
      return {};
    for (int i = 0; i < 4; ++i)
      if (!std::isfinite(style.parameters[i]) || !std::isfinite(style.outline[i]))
        return {};
    result->styles.push_back({style.name, std::static_pointer_cast<MetalModelShader>(style.shader),
                              style.parameters, style.outline});
  }
  return result;
}

- (bool)setModelShader:(alloy3d::ModelShaderPtr)shader parameters:(simd_float4)parameters
{
  if (!std::isfinite(parameters.x) || !std::isfinite(parameters.y) ||
      !std::isfinite(parameters.z) || !std::isfinite(parameters.w))
    return false;
  auto concrete = std::dynamic_pointer_cast<MetalModelShader>(shader);
  if (shader && (!concrete || concrete->owner != shaderOwner_))
    return false;
  modelShader_      = std::move(concrete);
  shaderParameters_ = parameters;
  return true;
}

- (void)setModelTextureTransform:(const alloy3d::ModelTextureTransform3D &)transform
{
  if (!std::isfinite(transform.scale.x) || !std::isfinite(transform.scale.y) ||
      !std::isfinite(transform.offset.x) || !std::isfinite(transform.offset.y))
    throw std::invalid_argument("Alloy3D model texture scale and offset must be finite");
  modelTextureTransform_ = transform;
}

- (id<MTLSamplerState>)modelSampler:(uint32_t)anisotropy
{
  if (!modelSamplers_[anisotropy])
  {
    auto desc      = [[MTLSamplerDescriptor alloc] init];
    desc.minFilter = desc.magFilter = MTLSamplerMinMagFilterLinear;
    desc.mipFilter                  = MTLSamplerMipFilterLinear;
    desc.sAddressMode = desc.tAddressMode = desc.rAddressMode = MTLSamplerAddressModeRepeat;
    desc.maxAnisotropy                                        = anisotropy;
    auto sampler = [device_ newSamplerStateWithDescriptor:desc];
    [desc release];
    if (!sampler)
      throw std::bad_alloc();
    modelSamplers_[anisotropy] = sampler;
  }
  return modelSamplers_[anisotropy];
}

- (void)setModelTextureSampling:(const alloy3d::ModelTextureSampling3D &)sampling
{
  if (sampling.maxAnisotropy < 1 || sampling.maxAnisotropy > 16)
    throw std::invalid_argument("Alloy3D anisotropy must be in [1,16]");
  [self modelSampler:sampling.maxAnisotropy];
  modelTextureSampling_ = sampling;
}

- (void)setModelNormalMapping:(const alloy3d::ModelNormalMapping3D &)mapping
{
  if (!std::isfinite(mapping.strength) || mapping.strength < 0 || mapping.strength > 8)
    throw std::invalid_argument("Alloy3D normal strength must be finite in [0,8]");
  modelNormalMapping_ = mapping;
}

- (void)setModelMaterialDetail:(const alloy3d::ModelMaterialDetail3D &)detail
{
  modelMaterialDetail_ = detail;
}

- (void)setModelTransmission:(const alloy3d::ModelTransmission3D &)transmission
{
  auto color = transmission.color;
  if (!std::isfinite(transmission.strength) || transmission.strength < 0 ||
      transmission.strength > 1 || !simd_all(color >= 0) || !simd_all(color <= 1))
    throw std::invalid_argument("Alloy3D transmission strength and color must be finite in [0,1]");
  modelTransmission_ = transmission;
}

- (void)setModelHighlight:(const alloy3d::ModelHighlight3D &)highlight
{
  if (!std::isfinite(highlight.strength) || highlight.strength < 0 || highlight.strength > 1 ||
      !std::isfinite(highlight.shininess) || highlight.shininess < 1 || highlight.shininess > 128)
    throw std::invalid_argument(
        "Alloy3D model highlight requires strength in [0,1] and shininess in [1,128]");
  modelHighlight_ = highlight;
}

- (void)initializeWhiteTexture
{
  uint8_t pixel[] = {255, 255, 255, 255};

  auto texdesc        = [[MTLTextureDescriptor alloc] init];
  texdesc.width       = 1;
  texdesc.height      = 1;
  texdesc.pixelFormat = MTLPixelFormatRGBA8Unorm;
  texdesc.textureType = MTLTextureType2D;
  texdesc.storageMode = MTLStorageModeManaged;
  texdesc.usage       = MTLTextureUsageShaderRead;

  whiteTexture_ = [device_ newTextureWithDescriptor:texdesc];
  [whiteTexture_ replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                   mipmapLevel:0
                     withBytes:pixel
                   bytesPerRow:4];
  texdesc.textureType = MTLTextureType3D;
  texdesc.pixelFormat = MTLPixelFormatR8Unorm;
  texdesc.storageMode = MTLStorageModeShared;
  skyFallback_ = [device_ newTextureWithDescriptor:texdesc];
  uint8_t clearSky = 255;
  [skyFallback_ replaceRegion:MTLRegionMake3D(0,0,0,1,1,1) mipmapLevel:0 slice:0
                    withBytes:&clearSky bytesPerRow:1 bytesPerImage:1];
  [texdesc release];
}

//
- (nonnull instancetype)initWithMetalKitView:(nonnull MTKView *)view
                                   shaderlib:(nonnull id<MTLLibrary>)library
{
  return [self initWithMetalKitView:view shaderlib:library colorFormat:view.colorPixelFormat];
}

- (nonnull instancetype)initWithMetalKitView:(nonnull MTKView *)view
                                   shaderlib:(nonnull id<MTLLibrary>)library
                                 colorFormat:(MTLPixelFormat)format
{
  [super init];

  modelCoverage_ = {0, 1};
  shaderOwner_   = std::make_shared<const int>(0);
  device_        = view.device;
  instanceLimit_ = device_.maxBufferLength / sizeof(ModelInstanceUniforms);
  colorFormat_   = format;
  depthFormat_   = view.depthStencilPixelFormat;
  sampleCount_   = view.sampleCount;
  [self modelSampler:1];
  contentScale_     = [[NSScreen mainScreen] backingScaleFactor];
  pageIndex_        = 0;
  nbPrimitives_     = 0;
  nbPlanes_         = 0;
  lightDirection_   = simd_normalize(simd_make_float3(-0.4f, -0.8f, -0.6f));
  lightColor_       = simd_make_float3(1.0f, 1.0f, 1.0f);
  ambientIntensity_ = 0.25f;
  diffuseIntensity_ = 0.85f;
  [self initializePipeline:library];
  [self initializeWhiteTexture];
  auto iblDesc = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float size:1 mipmapped:NO];
  iblDesc.storageMode = MTLStorageModeShared;
  iblFallback_ = [device_ newTextureWithDescriptor:iblDesc];
  __fp16 black[4] = {};
  for (int face = 0; face < 6; ++face)
    [iblFallback_ replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 slice:face withBytes:black bytesPerRow:8 bytesPerImage:8];

  for (int i = 0; i < 3; i++)
  {
    for (int phase = 0; phase < 4; ++phase)
      uniformBuffer_[i][phase] = [device_ newBufferWithLength:sizeof(Uniforms)
                                                      options:MTLResourceStorageModeShared];
  }
  fontRender_ = [[FontRender alloc] init];
  textTextureCache_ =
      [[MemoryCache alloc] initWithLimit:alloy3d::TextCacheBudget{}.textureBytes / 2];

  [fontRender_ SetSize:64.0f];

  return self;
}

//
- (void)dealloc
{
  for (auto sampler : modelSamplers_)
    [sampler release];
  for (int i = 0; i < 3; i++)
  {
    for (auto buffer : uniformBuffer_[i])
      [buffer release];
    [shadowMaps_[i] release];
    [shadowPipelines_[i] release];
  }
  [staticDepth_ release];
  [opaqueInstanceShadow_ release];
  [worldMaskPipeline_ release];
  [sharedPositionPipeline_ release];
  [worldInstancePipeline_ release];
  [fontRender_ release];
  [textTextureCache_ release];
  [pipelineState_ release];
  [pipelineStateText_ release];
  for (int blend = 0; blend < ModelModeCount; ++blend)
  {
    [pipelineStateModel_[blend] release];
    if (blend < 2)
      for (auto &states : modelDepth_)
        [states[blend] release];
  }
  for (auto pipeline : outlinePipeline_)
    [pipeline release];
  for (auto pipeline : pipelineStateModelInstances_)
    [pipeline release];
  [skyTexture_ release];
  [skyFallback_ release];
  [probeTexture_ release];
  [whiteTexture_ release];
  iblTextures_.reset();
  [iblFallback_ release];
  [sunlightTexture_ release];
  [pointFallback_ release];
  [shadowFallback_ release];
  [super dealloc];
}

//
- (void)drawLine:(simd_float3)from to:(simd_float3)to color:(simd_float4)color
{
  SimpleGuard guard(primLock_);
  auto       *vtx3d = vertices_[pageIndex_].append(device_, nbPrimitives_, 2);
  nbPrimitives_ += 2;

  auto col16        = vcvt_f16_f32(color);
  vtx3d[0].position = from;
  vtx3d[0].normal   = simd_make_float3(0.0f, 0.0f, 0.0f);
  vtx3d[0].color    = col16;
  vtx3d[1].position = to;
  vtx3d[1].normal   = simd_make_float3(0.0f, 0.0f, 0.0f);
  vtx3d[1].color    = col16;
}

//
- (void)drawTriangle:(simd_float3)p0 p1:(simd_float3)p1 p2:(simd_float3)p2 color:(simd_float4)color
{
  auto normal = simd_cross(p1 - p0, p2 - p0);
  if (simd_length_squared(normal) > 0.000001f)
  {
    normal = simd_normalize(normal);
  }
  else
  {
    normal = simd_make_float3(0.0f, 0.0f, 0.0f);
  }

  [self drawTriangle:p0 normal:normal p1:p1 normal:normal p2:p2 normal:normal color:color];
}

//
- (void)drawTriangle:(simd_float3)p0
              normal:(simd_float3)n0
                  p1:(simd_float3)p1
              normal:(simd_float3)n1
                  p2:(simd_float3)p2
              normal:(simd_float3)n2
               color:(simd_float4)color
{
  SimpleGuard guard(planeLock_);
  auto       *vtx3d = verticesPlane_[pageIndex_].append(device_, nbPlanes_, 3);
  nbPlanes_ += 3;

  auto col16        = vcvt_f16_f32(color);
  vtx3d[0].position = p0;
  vtx3d[0].normal   = n0;
  vtx3d[0].color    = col16;
  vtx3d[1].position = p1;
  vtx3d[1].normal   = n1;
  vtx3d[1].color    = col16;
  vtx3d[2].position = p2;
  vtx3d[2].normal   = n2;
  vtx3d[2].color    = col16;
}

//
- (void)drawQuad:(simd_float3)p0
              p1:(simd_float3)p1
              p2:(simd_float3)p2
              p3:(simd_float3)p3
          normal:(simd_float3)normal
           color:(simd_float4)color
{
  [self drawTriangle:p0 normal:normal p1:p1 normal:normal p2:p2 normal:normal color:color];
  [self drawTriangle:p0 normal:normal p1:p2 normal:normal p2:p3 normal:normal color:color];
}

//
- (void)drawPlane:(simd_float3)p0
               p1:(simd_float3)p1
               p2:(simd_float3)p2
               p3:(simd_float3)p3
            color:(simd_float4)color
{
  [self drawTriangle:p2 p1:p1 p2:p0 color:color];
  [self drawTriangle:p3 p1:p2 p2:p0 color:color];
}

//
- (void)drawSphere:(simd_float3)center
            radius:(float)radius
             color:(simd_float4)color
            slices:(int)slices
            stacks:(int)stacks
{
  if (radius <= 0.0f)
  {
    return;
  }

  slices = ClampSegments(slices, 3);
  stacks = ClampSegments(stacks, 2);

  // Reserve the whole sphere once instead of locking and dispatching twice per cell.
  const NSUInteger maxCells = device_.maxBufferLength / sizeof(VertexDataPrim3D) / 6;
  if (static_cast<NSUInteger>(slices) > maxCells / static_cast<NSUInteger>(stacks))
    throw std::length_error("Alloy3D sphere exceeds device capacity");
  const NSUInteger vertexCount = static_cast<NSUInteger>(slices) * stacks * 6;
  SimpleGuard      guard(planeLock_);
  auto            *vertex = verticesPlane_[pageIndex_].append(device_, nbPlanes_, vertexCount);
  nbPlanes_ += vertexCount;
  const auto col16 = vcvt_f16_f32(color);
  auto       emit  = [&](simd_float3 position, simd_float3 normal)
  {
    vertex->position = position;
    vertex->normal   = normal;
    vertex->color    = col16;
    ++vertex;
  };

  for (int stack = 0; stack < stacks; stack++)
  {
    float phi0 = Pi * (float)stack / (float)stacks;
    float phi1 = Pi * (float)(stack + 1) / (float)stacks;

    for (int slice = 0; slice < slices; slice++)
    {
      float theta0 = 2.0f * Pi * (float)slice / (float)slices;
      float theta1 = 2.0f * Pi * (float)(slice + 1) / (float)slices;

      auto makeNormal = [](float phi, float theta)
      {
        float sinPhi = std::sin(phi);
        return simd_make_float3(sinPhi * std::cos(theta), std::cos(phi), sinPhi * std::sin(theta));
      };

      auto n00 = makeNormal(phi0, theta0);
      auto n10 = makeNormal(phi1, theta0);
      auto n11 = makeNormal(phi1, theta1);
      auto n01 = makeNormal(phi0, theta1);
      auto p00 = center + n00 * radius;
      auto p10 = center + n10 * radius;
      auto p11 = center + n11 * radius;
      auto p01 = center + n01 * radius;

      emit(p00, n00);
      emit(p10, n10);
      emit(p11, n11);
      emit(p00, n00);
      emit(p11, n11);
      emit(p01, n01);
    }
  }
}

//
- (void)drawBox:(simd_float3)center size:(simd_float3)size color:(simd_float4)color
{
  [self drawBox:center size:size rotation:simd_make_float3(0.0f, 0.0f, 0.0f) color:color];
}

//
- (void)drawBox:(simd_float3)center
           size:(simd_float3)size
      rotationY:(float)rotationY
          color:(simd_float4)color
{
  [self drawBox:center size:size rotation:simd_make_float3(0.0f, rotationY, 0.0f) color:color];
}

//
- (void)drawBox:(simd_float3)center
           size:(simd_float3)size
       rotation:(simd_float3)rotation
          color:(simd_float4)color
{
  simd_float3 axisX;
  simd_float3 axisY;
  simd_float3 axisZ;
  BuildEulerBasis(rotation, axisX, axisY, axisZ);

  auto halfSize = size * 0.5f;
  auto hx       = axisX * halfSize.x;
  auto hy       = axisY * halfSize.y;
  auto hz       = axisZ * halfSize.z;

  simd_float3 p000 = center - hx - hy - hz;
  simd_float3 p001 = center - hx - hy + hz;
  simd_float3 p010 = center - hx + hy - hz;
  simd_float3 p011 = center - hx + hy + hz;
  simd_float3 p100 = center + hx - hy - hz;
  simd_float3 p101 = center + hx - hy + hz;
  simd_float3 p110 = center + hx + hy - hz;
  simd_float3 p111 = center + hx + hy + hz;

  [self drawQuad:p001 p1:p101 p2:p111 p3:p011 normal:axisZ color:color];
  [self drawQuad:p100 p1:p000 p2:p010 p3:p110 normal:-axisZ color:color];
  [self drawQuad:p101 p1:p100 p2:p110 p3:p111 normal:axisX color:color];
  [self drawQuad:p000 p1:p001 p2:p011 p3:p010 normal:-axisX color:color];
  [self drawQuad:p010 p1:p011 p2:p111 p3:p110 normal:axisY color:color];
  [self drawQuad:p000 p1:p100 p2:p101 p3:p001 normal:-axisY color:color];
}

//
- (void)drawCylinder:(simd_float3)center
              radius:(float)radius
              height:(float)height
               color:(simd_float4)color
            segments:(int)segments
{
  [self drawCylinder:center
              radius:radius
              height:height
            rotation:simd_make_float3(0.0f, 0.0f, 0.0f)
               color:color
            segments:segments];
}

//
- (void)drawCylinder:(simd_float3)center
              radius:(float)radius
              height:(float)height
            rotation:(simd_float3)rotation
               color:(simd_float4)color
            segments:(int)segments
{
  if (radius <= 0.0f || height <= 0.0f)
  {
    return;
  }

  segments = ClampSegments(segments, 3);
  simd_float3 axisX;
  simd_float3 axisY;
  simd_float3 axisZ;
  BuildEulerBasis(rotation, axisX, axisY, axisZ);

  auto bottomCenter = center - axisY * (height * 0.5f);
  auto topCenter    = center + axisY * (height * 0.5f);
  auto bottomNormal = -axisY;
  auto topNormal    = axisY;

  for (int segment = 0; segment < segments; segment++)
  {
    float theta0 = 2.0f * Pi * (float)segment / (float)segments;
    float theta1 = 2.0f * Pi * (float)(segment + 1) / (float)segments;
    auto  n0     = axisX * std::cos(theta0) + axisZ * std::sin(theta0);
    auto  n1     = axisX * std::cos(theta1) + axisZ * std::sin(theta1);
    auto  b0     = bottomCenter + n0 * radius;
    auto  b1     = bottomCenter + n1 * radius;
    auto  t0     = topCenter + n0 * radius;
    auto  t1     = topCenter + n1 * radius;

    [self drawTriangle:b0 normal:n0 p1:t0 normal:n0 p2:t1 normal:n1 color:color];
    [self drawTriangle:b0 normal:n0 p1:t1 normal:n1 p2:b1 normal:n1 color:color];
    [self drawTriangle:bottomCenter
                normal:bottomNormal
                    p1:b1
                normal:bottomNormal
                    p2:b0
                normal:bottomNormal
                 color:color];
    [self drawTriangle:topCenter
                normal:topNormal
                    p1:t0
                normal:topNormal
                    p2:t1
                normal:topNormal
                 color:color];
  }
}

//
- (void)drawCone:(simd_float3)center
          radius:(float)radius
          height:(float)height
           color:(simd_float4)color
        segments:(int)segments
{
  [self drawCone:center
          radius:radius
          height:height
        rotation:simd_make_float3(0.0f, 0.0f, 0.0f)
           color:color
        segments:segments];
}

//
- (void)drawCone:(simd_float3)center
          radius:(float)radius
          height:(float)height
        rotation:(simd_float3)rotation
           color:(simd_float4)color
        segments:(int)segments
{
  simd_float3 axisX;
  simd_float3 axisY;
  simd_float3 axisZ;
  BuildEulerBasis(rotation, axisX, axisY, axisZ);

  [self drawCone:center direction:axisY radius:radius height:height color:color segments:segments];
}

//
- (void)drawCone:(simd_float3)center
       direction:(simd_float3)direction
          radius:(float)radius
          height:(float)height
           color:(simd_float4)color
        segments:(int)segments
{
  if (radius <= 0.0f || height <= 0.0f || simd_length_squared(direction) <= 0.000001f)
  {
    return;
  }

  segments = ClampSegments(segments, 3);

  auto        axis         = simd_normalize(direction);
  auto        bottomCenter = center - axis * (height * 0.5f);
  auto        apex         = center + axis * (height * 0.5f);
  auto        bottomNormal = -axis;
  simd_float3 basisX;
  simd_float3 basisZ;
  BuildBasis(axis, basisX, basisZ);

  for (int segment = 0; segment < segments; segment++)
  {
    float theta0     = 2.0f * Pi * (float)segment / (float)segments;
    float theta1     = 2.0f * Pi * (float)(segment + 1) / (float)segments;
    auto  d0         = basisX * std::cos(theta0) + basisZ * std::sin(theta0);
    auto  d1         = basisX * std::cos(theta1) + basisZ * std::sin(theta1);
    auto  b0         = bottomCenter + d0 * radius;
    auto  b1         = bottomCenter + d1 * radius;
    auto  n0         = simd_normalize(d0 * height + axis * radius);
    auto  n1         = simd_normalize(d1 * height + axis * radius);
    auto  apexNormal = simd_normalize(n0 + n1);

    [self drawTriangle:b0 normal:n0 p1:b1 normal:n1 p2:apex normal:apexNormal color:color];
    [self drawTriangle:bottomCenter
                normal:bottomNormal
                    p1:b1
                normal:bottomNormal
                    p2:b0
                normal:bottomNormal
                 color:color];
  }
}

//
- (void)setTextFont:(nonnull NSString *)fontName
{
  [fontRender_ SetFont:[fontName UTF8String]];
}

//
- (void)setTextFontSize:(float)fontSize
{
  [fontRender_ SetSize:fontSize];
}

//
- (void)drawText:(nonnull NSString *)message
        position:(simd_float3)position
      lineHeight:(float)lineHeight
           align:(DrawText3DAlign)align
           color:(simd_float4)color
{
  [self drawText:message
        position:position
      lineHeight:lineHeight
        rotation:simd_make_float3(0.0f, 0.0f, 0.0f)
           align:align
           color:color];
}

//
- (void)drawText:(nonnull NSString *)message
        position:(simd_float3)position
      lineHeight:(float)lineHeight
        rotation:(simd_float3)rotation
           align:(DrawText3DAlign)align
           color:(simd_float4)color
{
  if ([message length] == 0 || lineHeight <= 0.0f)
  {
    return;
  }

  CGRect     rect;
  DrawText3D dtext;
  dtext.texture.reset([fontRender_ newTextureForMessage:message
                                                 device:device_
                                                  cache:textTextureCache_
                                                   rect:&rect]);
  auto bitmapWidth  = static_cast<float>(std::max<CGFloat>(1.0f, rect.size.width));
  auto bitmapHeight = static_cast<float>(std::max<CGFloat>(1.0f, rect.size.height));
  auto textWidth    = lineHeight * bitmapWidth / bitmapHeight;

  simd_float3 axisX;
  simd_float3 axisY;
  simd_float3 axisZ;
  BuildEulerBasis(rotation, axisX, axisY, axisZ);

  float anchorX = 0.0f;
  if (align == DrawText3DAlignCenterBottom)
  {
    anchorX = -textWidth * 0.5f;
  }
  else if (align == DrawText3DAlignRightBottom)
  {
    anchorX = -textWidth;
  }

  auto p0 = position + axisX * (anchorX + textWidth);
  auto p1 = position + axisX * anchorX;
  auto p2 = p0 + axisY * lineHeight;
  auto p3 = p1 + axisY * lineHeight;

  dtext.color  = color;
  dtext.pos[0] = p0;
  dtext.pos[1] = p1;
  dtext.pos[2] = p2;
  dtext.pos[3] = p3;

  SimpleGuard guard(textLock_);
  drawTextList_.push_back(std::move(dtext));
}

//
- (alloy3d::LightStats3D)lightStats
{
  return lastLightStats_;
}

- (void)setModelLighting:(const alloy3d::ModelLighting3D &)settings
{
  if (!std::isfinite(settings.cellSize) || settings.cellSize < .25f ||
      !std::isfinite(settings.defaultRange) || settings.defaultRange < .01f ||
      settings.lightsPerCell < 1 || settings.lightsPerCell > 32 || settings.pointShadowCount > 4 ||
      (settings.pointShadowCount && !settings.gridEnabled) || settings.shadowResolution < 64 ||
      settings.shadowResolution > 1024 || !std::isfinite(settings.lightCullDistance) ||
      settings.lightCullDistance < 0 || !std::isfinite(settings.lightFadeWidth) ||
      settings.lightFadeWidth < 0 || settings.lightFadeWidth > settings.lightCullDistance ||
      !std::isfinite(settings.shadowCasterDistance) || settings.shadowCasterDistance < 0 ||
      !std::isfinite(settings.pointShadowFadeWidth) || settings.pointShadowFadeWidth < 0 ||
      (settings.lightCullDistance && !settings.gridEnabled))
    throw std::invalid_argument("Invalid model lighting settings");
  if (!lights_.empty())
    throw std::logic_error("Configure lighting before light submission");
  modelLighting_ = settings;
  if (!settings.gridEnabled)
    grid_.clear();
  if (!settings.pointShadowCount)
    pointCache_.clear();
}

- (void)submitModelLights:(MetalModel *)model
                 position:(simd_float3)position
                 rotation:(simd_float3)rotation
                    scale:(simd_float3)scale
{
  if (!model)
    return;
  const auto placement   = BuildModelMatrix(position, rotation, scale);
  const auto lights      = [model lights];
  const auto multipliers = [model lightMultipliers];
  using Type             = alloy3d::PunctualType3D;
  for (size_t i = 0; i < lights.size(); ++i)
  {
    const auto &light     = lights[i];
    float       intensity = light.intensity * multipliers[i];
    if (intensity == 0 && !modelLighting_.gridEnabled)
      continue;
    const bool    spot        = light.type == Type::Spot;
    const bool    directional = light.type == Type::Directional;
    simd_float4x4 node;
    if (!std::isfinite(intensity) || intensity < 0 || !std::isfinite(light.range) ||
        light.range < 0 || !simd_all(light.color >= 0.f) || !simd_all(light.color <= 1.f) ||
        (spot && !(light.innerCone >= 0 && light.innerCone < light.outerCone &&
                   light.outerCone <= Pi * .5f)) ||
        ![model rigTransformAtIndex:light.node transform:&node])
    {
      ++lightStats_.invalid;
      continue;
    }
    auto        world = simd_mul(placement, node);
    simd_float3 axis  = {0, 0, 0};
    if (spot || directional)
      axis = simd_normalize(-world.columns[2].xyz);
    auto pos = world.columns[3].xyz;
    if (!std::isfinite(simd_length_squared(pos)) || !std::isfinite(simd_length_squared(axis)))
    {
      ++lightStats_.invalid;
      continue;
    }
    if (intensity > 0)
      ++lightStats_.enabled;
    const auto limit =
        modelLighting_.gridEnabled ? alloy3d::MaxGridLights3D : alloy3d::MaxPunctualLights3D;
    if (!modelLighting_.lightCullDistance && lights_.size() >= limit)
    {
      if (intensity > 0)
        ++lightStats_.dropped;
      continue;
    }
    float distance = light.range;
    if (distance == 0 && modelLighting_.gridEnabled)
      distance = modelLighting_.defaultRange;
    const float range = directional ? -1.f : distance > 0 ? 1.f / distance : 0.f;
    if (!std::isfinite(range) || (range > 0 && !std::isfinite(1.f / range)))
    {
      ++lightStats_.invalid;
      continue;
    }
    const float outer = std::cos(light.outerCone);
    const float cone  = spot ? 1.f / std::max(.001f, std::cos(light.innerCone) - outer) : 0.f;
    // Match the engine's unit diffuse response at 1000 lux.
    if (intensity > 0)
      ++lightStats_.submitted;
    lights_.push_back(
        {simd_make_float4(pos, range),
         simd_make_float4(axis, cone),
         simd_make_float4(light.color * (intensity * .001f), spot ? -outer * cone : 1.f),
         {}});
  }
}

- (void)setLightDirection:(simd_float3)direction ambient:(float)ambient diffuse:(float)diffuse
{
  if (std::isfinite(direction.x) && std::isfinite(direction.y) && std::isfinite(direction.z))
  {
    auto wide = simd_make_double3(direction.x, direction.y, direction.z);
    if (simd_length_squared(wide) > 0.000001)
    {
      wide                  = simd_normalize(wide);
      const auto normalized = simd_make_float3(wide.x, wide.y, wide.z);
      if (shadowSettings_.enabled)
        alloy3d::BuildDirectionalShadowCamera3D(shadowSettings_, normalized);
      lightDirection_ = normalized;
    }
  }
  ambientIntensity_ = fmaxf(0.0f, fminf(1.0f, ambient));
  diffuseIntensity_ = fmaxf(0.0f, fminf(1.0f, diffuse));
}

- (void)setDirectionalLight:(const alloy3d::DirectionalLight3D &)light
{
  for (int i = 0; i < 3; ++i)
    if (!std::isfinite(light.direction[i]) || !std::isfinite(light.color[i]) ||
        light.color[i] < 0 || light.color[i] > 1)
      throw std::invalid_argument(
          "Alloy3D directional light requires finite direction and RGB in [0,1]");
  if (!std::isfinite(light.ambient) || !std::isfinite(light.diffuse) || light.ambient < 0 ||
      light.ambient > 1 || light.diffuse < 0 || light.diffuse > 1)
    throw std::invalid_argument("Alloy3D light intensities must be in [0,1]");
  auto direction = simd_make_double3(light.direction.x, light.direction.y, light.direction.z);
  if (simd_length_squared(direction) == 0)
    throw std::invalid_argument("Alloy3D light direction is zero");
  direction             = simd_normalize(direction);
  const auto normalized = simd_make_float3(direction.x, direction.y, direction.z);
  if (shadowSettings_.enabled)
    alloy3d::BuildDirectionalShadowCamera3D(shadowSettings_, normalized);
  lightDirection_   = normalized;
  lightColor_       = light.color;
  ambientIntensity_ = light.ambient;
  diffuseIntensity_ = light.diffuse;
}

- (void)setModelSunlightReceiver:(bool)receiver { modelSunlightReceiver_ = receiver; }
- (void)setSkyVisibility:(const alloy3d::SkyVisibility3D &)settings texels:(std::span<const uint8_t>)texels
{
  UpdateLightVolume(device_, skyTexture_, settings, texels, false);
  skySettings_ = settings;
}

- (void)setSkyVisibilityVolume:(const alloy3d::VisibilityVolumePtr &)volume
{
  if (volume && volume->texture.device != device_)
    throw std::invalid_argument("Visibility volume belongs to another device");
  auto texture = volume ? [volume->texture retain] : nil;
  [skyTexture_ release];
  skyTexture_ = texture;
  skySettings_ = volume ? volume->settings : alloy3d::SkyVisibility3D{};
}

- (void)setImageBasedLightVisibility:(const alloy3d::VisibilityVolumePtr &)volume
{
  if (volume && volume->texture.device != device_)
    throw std::invalid_argument("IBL visibility volume belongs to another device");
  iblVisibility_ = volume;
}

- (void)setDiffuseProbeGrid:(const alloy3d::DiffuseProbeGrid3D &)settings texels:(std::span<const uint8_t>)texels
{
  UpdateLightVolume(device_, probeTexture_, settings, texels, true);
  probeSettings_ = settings;
}

- (void)setSunlightMask:(const alloy3d::SunlightMask3D &)settings texels:(std::span<const uint8_t>)texels
{
  auto direction = simd_make_double3(settings.bakedDirection.x,
                                     settings.bakedDirection.y,
                                     settings.bakedDirection.z);
  if (!(std::isfinite(settings.rect.x) && std::isfinite(settings.rect.y) && std::isfinite(settings.rect.z) && std::isfinite(settings.rect.w)) || settings.rect.z <= 0 || settings.rect.w <= 0 ||
      !(std::isfinite(settings.bakedDirection.x) && std::isfinite(settings.bakedDirection.y) && std::isfinite(settings.bakedDirection.z)) || simd_length(direction) < 1e-6f ||
      !(std::isfinite(settings.dynamicCenter.x) && std::isfinite(settings.dynamicCenter.y)) || !std::isfinite(settings.dynamicInner) ||
      !std::isfinite(settings.dynamicOuter) || settings.dynamicInner < 0 || settings.dynamicOuter <= settings.dynamicInner ||
      !std::isfinite(settings.edgeFade) || settings.edgeFade <= 0 ||
      settings.width > 4096 || settings.height > 4096 ||
      (settings.enabled && (!settings.width || !settings.height)) ||
      (!texels.empty() && texels.size() != size_t(settings.width)*settings.height))
    throw std::invalid_argument("Invalid sunlight mask settings or texel count");
  if (texels.empty() && settings.enabled && (!sunlightTexture_ || sunlightTexture_.width != settings.width || sunlightTexture_.height != settings.height))
    throw std::invalid_argument("Sunlight mask requires matching uploaded texels");
  if (!texels.empty()) {
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:settings.width height:settings.height mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead;
    auto texture = [device_ newTextureWithDescriptor:desc];
    if (!texture) throw std::bad_alloc();
    [texture replaceRegion:MTLRegionMake2D(0,0,settings.width,settings.height) mipmapLevel:0 withBytes:texels.data() bytesPerRow:settings.width];
    [sunlightTexture_ release]; sunlightTexture_ = texture;
  }
  direction = simd_normalize(direction);
  sunlightSettings_ = settings;
  sunlightSettings_.bakedDirection = simd_make_float3(direction.x, direction.y, direction.z);
}

- (void)setDynamicShadowModel:(MetalModel *)model
{
  dynamicShadowModel_ = model;
}

- (void)releaseStaticShadow
{
  staticCache_.clear();
  [staticDepth_ release];
  staticDepth_ = nil;
}

- (void)setDirectionalShadow:(const alloy3d::DirectionalShadow3D &)settings
{
  alloy3d::BuildDirectionalShadowCamera3D(
      settings, lightDirection_); // validate before changing live settings
  if (shadowSettings_.mode != settings.mode || (!settings.enabled && shadowSettings_.enabled))
  {
    directionalCache_.clear();
    [self releaseStaticShadow];
  }
  shadowSettings_ = settings;
}

- (void)setFog:(const alloy3d::Fog3D &)fog
{
  for (int i = 0; i < 3; ++i)
    if (!std::isfinite(fog.color[i]) || fog.color[i] < 0 || fog.color[i] > 1)
      throw std::invalid_argument("Alloy3D fog RGB must be finite and in [0,1]");
  if (!std::isfinite(fog.start) || !std::isfinite(fog.end) || fog.start < 0 || fog.end <= fog.start)
    throw std::invalid_argument("Alloy3D fog requires finite 0 <= start < end");
  const float inverseRange = 1.0f / (fog.end - fog.start);
  if (!std::isfinite(inverseRange))
    throw std::invalid_argument("Alloy3D fog range is too small");
  fogSettings_     = fog;
  fogInverseRange_ = inverseRange;
}

- (void)setSceneColor:(id<MTLTexture>)color depth:(id<MTLTexture>)depth
{
  sceneColor_ = color;
  sceneDepth_ = depth;
}
- (void)configurePostProcess:(alloy3d::metal::PostProcess *)post
                      camera:(const alloy3d::CameraData &)camera
{
  post->setVolumeScene(camera,
                       lightDirection_,
                       lightColor_ * diffuseIntensity_,
                       lightViewProjection_,
                       simd_float4{shadowReady_ ? 1.f : 0.f, shadowSettings_.depthBias, 0, 0},
                       shadowReady_ ? shadowMaps_[shadowPage_] : shadowFallback_);
}
- (void)setPlanarReflection:(const alloy3d::PlanarReflection3D &)s
{
  planar_ = {};
  if (std::isfinite(s.strength) && std::isfinite(s.height) && std::isfinite(s.time) &&
      std::isfinite(s.resolutionScale) && std::isfinite(s.roughness) && std::isfinite(s.maxDistance))
  {
    planar_ = s;
    planar_.strength = std::clamp(s.strength, 0.f, 1.f);
    planar_.roughness = std::clamp(s.roughness, 0.f, 1.f);
    planar_.resolutionScale = std::clamp(s.resolutionScale, .125f, 1.f);
  }
}

- (void)encodePlanarReflection:(id<MTLCommandBuffer>)commands
                        camera:(alloy3d::CameraData *)camera target:(id<MTLTexture>)target
{
  [self encodePlanarReflection:commands camera:camera target:target timings:nullptr];
}

- (void)encodePlanarReflection:(id<MTLCommandBuffer>)commands
                        camera:(alloy3d::CameraData *)camera
                        target:(id<MTLTexture>)target
                       timings:(alloy3d::metal::PassTimings *)timings
{
  auto &targets = reflection_[pageIndex_];
  if (planar_.strength == 0)
  {
    targets.clear();
    return;
  }
  if (camera->getProjectionMode() == alloy3d::ProjectionMode::Identity)
    return;
  auto eye = camera->getEyePosition(), look = camera->getLookAt(), up = camera->getUpDirection();
  if (eye.y <= planar_.height || simd_length_squared(eye - look) < 1e-12f ||
      std::none_of(drawModelList_.begin(), drawModelList_.end(), [](const auto &d) {
        return d.visibility.visible && !d.visibility.occluded && !d.visibility.background &&
               d.visibility.planarReceiver;
      }))
    return;
  const NSUInteger w = std::max(1u, unsigned(target.width * planar_.resolutionScale));
  const NSUInteger h = std::max(1u, unsigned(target.height * planar_.resolutionScale));
  if (!targets.prepare(device_, colorFormat_, depthFormat_, sampleCount_, w, h))
    return;
  auto reflected = *camera;
  eye.y = 2 * planar_.height - eye.y;
  look.y = 2 * planar_.height - look.y;
  up.y = -up.y;
  reflected.buildModelView(eye, look, up);
  // Limiting depth also limits the number of reflected draws when culling is enabled.
  const float far = planar_.maxDistance;
  if (far > camera->getNearPlane() && far < camera->getFarPlane())
  {
    if (camera->getProjectionMode() == alloy3d::ProjectionMode::Perspective)
      reflected.buildPerspective(camera->getFieldOfView(), camera->getAspect(),
                                 camera->getNearPlane(), far, camera->getDepthMode());
    if (camera->getProjectionMode() == alloy3d::ProjectionMode::Orthographic)
      reflected.buildOrthographic(camera->getOrthographicHeight(), camera->getAspect(),
                                  camera->getNearPlane(), far, camera->getDepthMode());
  }
  [self prepareInstances:camera->getModelViewMatrix()];
  [self prepareLightList:camera->getEyePosition()];
  auto pass = targets.pass(reflected.getClearDepth());
  if (timings)
    timings->attach(pass, alloy3d::metal::PassTimings::Reflection);
  auto encoder = [commands renderCommandEncoderWithDescriptor:pass];
  if (!encoder)
    return;
  encoder.label = @"Planar reflection";
  [self render:encoder camera:&reflected phase:ScenePhase::Reflection];
  [encoder endEncoding];
  reflected_ = true;
}

- (void)setModelScreenSpace:(const alloy3d::ModelScreenSpace3D &)s
{
  if (!std::isfinite(s.refraction) || s.refraction < 0 || s.refraction > 1 ||
      !std::isfinite(s.reflection) || s.reflection < 0 || s.reflection > 1 ||
      !std::isfinite(s.refractionPixels) || s.refractionPixels < 0 || s.refractionPixels > 128 ||
      !std::isfinite(s.maxDistance) || s.maxDistance <= 0 || s.maxDistance > 1000 ||
      !std::isfinite(s.thickness) || s.thickness <= 0 || s.thickness > 10)
    throw std::invalid_argument("Invalid screen-space surface settings");
  screenSpace_ = s;
}
- (void)setModelSoftParticles:(float)distance
{
  if (!std::isfinite(distance) || distance < 0 || distance > 100)
    throw std::invalid_argument("Soft particle distance must be in [0,100]");
  softDistance_ = distance;
}
- (void)setModelVisibility:(const alloy3d::ModelVisibility3D &)visibility
{
  modelVisibility_ = visibility;
}

- (void)setBackgroundProjection:(const alloy3d::BackgroundProjection3D &)projection
{
  if (!std::isfinite(projection.nearPlane) || !std::isfinite(projection.farPlane) ||
      projection.nearPlane <= 0 || projection.farPlane <= projection.nearPlane)
    throw std::invalid_argument("Invalid background projection planes");
  backgroundProjection_ = projection;
}
- (bool)hasBackground
{
  return std::any_of(drawModelList_.begin(), drawModelList_.end(), [](const auto &draw) {
    return draw.visibility.visible && !draw.visibility.occluded && draw.visibility.background;
  });
}
- (alloy3d::CameraData)backgroundCamera:(const alloy3d::CameraData &)camera
{
  auto result = camera;
  if (camera.getProjectionMode() == alloy3d::ProjectionMode::Perspective)
    result.buildPerspective(camera.getFieldOfView(), camera.getAspect(),
                            backgroundProjection_.nearPlane, backgroundProjection_.farPlane,
                            camera.getDepthMode());
  else if (camera.getProjectionMode() == alloy3d::ProjectionMode::Orthographic)
    result.buildOrthographic(camera.getOrthographicHeight(), camera.getAspect(),
                             backgroundProjection_.nearPlane, backgroundProjection_.farPlane,
                             camera.getDepthMode());
  return result;
}

- (void)setModelWind:(const alloy3d::ModelWind3D &)wind
{
  if (!std::isfinite(wind.strength) || wind.strength < 0 || wind.strength > 10 ||
      !std::isfinite(wind.time) || !simd_all(simd_abs(wind.direction) < INFINITY) ||
      !std::isfinite(wind.baseHeight) || !std::isfinite(wind.tipHeight) ||
      wind.tipHeight <= wind.baseHeight ||
      !std::isfinite(1.f / (wind.tipHeight - wind.baseHeight)) || !std::isfinite(wind.frequency) ||
      wind.frequency < 0 || wind.frequency > 100 || !std::isfinite(wind.time * wind.frequency))
    throw std::invalid_argument("Alloy3D wind requires finite parameters, strength in [0,10], "
                                "frequency in [0,100], tip above base");
  auto direction = simd_make_double2(wind.direction.x, wind.direction.y);
  if (simd_length_squared(direction) == 0)
    throw std::invalid_argument("Alloy3D wind direction is zero");
  direction            = simd_normalize(direction);
  modelWind_           = wind;
  modelWind_.direction = simd_make_float2(direction.x, direction.y);
}

- (void)setModelCoverage:(simd_float2)interval
{
  if (!simd_all(interval >= 0) || !simd_all(interval <= 1) || interval.x > interval.y)
    throw std::invalid_argument("Alloy3D coverage requires 0 <= start <= end <= 1");
  modelCoverage_ = interval;
}

- (void)setShadowCulling:(bool)enabled
{
  shadowCulling_ = enabled;
}

- (void)setFrustumCulling:(bool)enabled
{
  frustumCulling_ = enabled;
}

- (void)setOpaqueBatching:(bool)enabled
{
  opaqueBatching_ = enabled;
}

- (void)setTransparentBatching:(bool)enabled
{
  transparentBatching_ = enabled;
}

- (void)setHeightFog:(const alloy3d::HeightFog3D &)fog
{
  if (!simd_all(fog.color >= 0) || !simd_all(fog.color <= 1) || !std::isfinite(fog.baseHeight) ||
      !std::isfinite(fog.density) || fog.density < 0 || fog.density > 1 ||
      !std::isfinite(fog.falloff) || fog.falloff < 0 || fog.falloff > 100 ||
      !std::isfinite(fog.maxOpacity) || fog.maxOpacity < 0 || fog.maxOpacity > 1)
    throw std::invalid_argument("Alloy3D height fog requires finite height, RGB/density/opacity in "
                                "[0,1], falloff in [0,100]");
  heightFogSettings_ = fog;
}

- (void)setImageBasedLight:(const alloy3d::ImageBasedLight3D &)light
{
  if (!std::isfinite(light.intensity) || light.intensity < 0 || light.intensity > 16 ||
      !std::isfinite(light.rotation))
    throw std::invalid_argument("Alloy3D IBL requires intensity in [0,16] and finite rotation");
  // Disabled does not load. Failed enabled updates leave the previous state intact.
  if (light.enabled && (!iblTextures_ || light.environment != iblLoadedPath_))
  {
    NSString *path = [NSString stringWithUTF8String:light.environment.c_str()];
    if (!path.length) throw std::invalid_argument("Alloy3D IBL environment path is empty");
    if (![path isAbsolutePath]) path = [[[NSBundle mainBundle] resourcePath] stringByAppendingPathComponent:path];
    auto textures = IBLTextures::Load(device_, path);
    iblTextures_ = std::move(textures);
    iblLoadedPath_ = light.environment;
  }
  iblSettings_ = light;
}

- (void)setHemisphereLight:(const alloy3d::HemisphereLight3D &)light
{
  for (int i = 0; i < 3; ++i)
    if (!std::isfinite(light.skyColor[i]) || light.skyColor[i] < 0 || light.skyColor[i] > 1 ||
        !std::isfinite(light.groundColor[i]) || light.groundColor[i] < 0 ||
        light.groundColor[i] > 1 || !std::isfinite(light.up[i]))
      throw std::invalid_argument("Alloy3D hemisphere requires finite up and RGB in [0,1]");
  if (!std::isfinite(light.intensity) || light.intensity < 0 || light.intensity > 1)
    throw std::invalid_argument("Alloy3D hemisphere intensity must be in [0,1]");
  auto up = simd_make_double3(light.up.x, light.up.y, light.up.z);
  if (simd_length_squared(up) == 0)
    throw std::invalid_argument("Alloy3D hemisphere up is zero");
  up                     = simd_normalize(up);
  hemisphereSettings_    = light;
  hemisphereSettings_.up = simd_make_float3(up.x, up.y, up.z);
}

- (bool)setSharedPositionLibrary:(id<MTLLibrary>)library
{
  if (instancesPrepared_)
    return false;
  [sharedPositionPipeline_ release];
  sharedPositionPipeline_ = nil;
  if (!library)
    return true;
  // Older shader libraries do not understand a remapped index stream.
  auto fragment = [[library newFunctionWithName:@"modelFrag3d"] autorelease];
  if (!fragment.functionConstantsDictionary[@"SharePositions"])
    return false;
  NSError *error        = nil;
  auto     desc         = [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
  desc.label            = @"Alloy3D shared positions";
  desc.vertexFunction   = [[library newFunctionWithName:@"modelVert3d"] autorelease];
  desc.fragmentFunction = [NewModelFragment(library, false, &error, true, true) autorelease];
  if (!desc.vertexFunction || !desc.fragmentFunction)
    return false;
  desc.rasterSampleCount          = sampleCount_;
  desc.depthAttachmentPixelFormat = desc.stencilAttachmentPixelFormat = depthFormat_;
  desc.colorAttachments[0].pixelFormat                                = colorFormat_;
  sharedPositionPipeline_ = [device_ newRenderPipelineStateWithDescriptor:desc error:&error];
  return sharedPositionPipeline_ != nil;
}

- (bool)setWorldInstanceLibrary:(id<MTLLibrary>)library indirect:(bool)indirect
{
  if (instancesPrepared_)
    return false;
  instanceCuller_.reset();
  [worldInstancePipeline_ release];
  [worldMaskPipeline_ release];
  worldMaskPipeline_      = nil;
  worldInstancePipeline_  = nil;
  indirectWorldInstances_ = indirect;
  if (!library)
    return true;
  NSError *error        = nil;
  auto     desc         = [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
  desc.label            = @"Alloy3D world-space instance experiment";
  desc.vertexFunction   = [[library newFunctionWithName:@"worldInstanceVert3d"] autorelease];
  desc.fragmentFunction = [NewModelFragment(library, false, &error, true) autorelease];
  if (!desc.vertexFunction || !desc.fragmentFunction)
    return false;
  desc.rasterSampleCount          = sampleCount_;
  desc.depthAttachmentPixelFormat = desc.stencilAttachmentPixelFormat = depthFormat_;
  desc.colorAttachments[0].pixelFormat                                = colorFormat_;
  worldInstancePipeline_ = [device_ newRenderPipelineStateWithDescriptor:desc error:&error];
  if (!worldInstancePipeline_)
    return false;
  desc.fragmentFunction = [NewModelFragment(library, false, &error) autorelease];
  if (desc.fragmentFunction)
    worldMaskPipeline_ = [device_ newRenderPipelineStateWithDescriptor:desc error:&error];
  if (!worldMaskPipeline_)
  {
    [worldInstancePipeline_ release];
    worldInstancePipeline_ = nil;
    return false;
  }
  return true;
}

- (bool)enableGPUInstanceCulling:(id<MTLLibrary>)library
{
  if (instancesPrepared_ || !worldInstancePipeline_ || !indirectWorldInstances_)
    return false;
  auto culler = std::make_unique<alloy3d::metal::InstanceCulling>();
  if (!culler->initialize(device_, library))
    return false;
  instanceCuller_ = std::move(culler);
  return true;
}

// One prefix layout per page. Reject the whole frame if a consumer needs
// view-relative uniforms, or the original ID cannot be represented in 32 bits.
- (bool)prepareWorldInstanceLayout
{
  if (!worldInstancePipeline_ || !frustumCulling_ || shadowSettings_.enabled ||
      modelLighting_.pointShadowCount || planar_.strength > 0 ||
      modelInstances_.size() < InstanceHistory::threshold || modelInstances_.size() > UINT32_MAX)
    return false;
  const size_t limit = device_.maxBufferLength;
  if (instanceCuller_)
    instanceCuller_->begin();
  size_t remaining = limit / sizeof(uint32_t);
  size_t commands  = 0;
  for (const auto &draw : drawModelList_)
  {
    if (!draw.instanceCount)
      continue;
    if (draw.shader || draw.visibility.background || !draw.fullInstanceCoverage ||
        !draw.instanceParity || draw.wind.strength > 0)
      return false;
    auto add = [&](ModelPart *part, simd_float3 lod)
    {
      const bool mask = part.alphaMode == 1 && !(draw.alphaToCoverage && sampleCount_ > 1);
      if ((part.alphaMode && !mask) || !part.rigidVertexStride || !part.renderBounds.isValid() ||
          (!part.doubleSided && ModelCullMode(part, draw.instanceParity) == MTLCullModeNone) ||
          draw.instanceCount > remaining)
        return false;
      if (indirectWorldInstances_ && part.indexCount > UINT32_MAX)
        return false;
      if (instanceCuller_ && draw.visibility.visible && !draw.visibility.occluded &&
          !instanceCuller_->add(part.renderBounds,
                                draw.instanceOffset,
                                draw.instanceCount,
                                part.indexCount,
                                limit,
                                lod))
        return false;
      ++commands;
      remaining -= draw.instanceCount;
      return true;
    };
    if (!draw.visitWorldParts(add))
      return false;
  }
  if (indirectWorldInstances_)
  {
    if (commands > device_.maxBufferLength / sizeof(MTLDrawIndexedPrimitivesIndirectArguments))
      return false;
    // Allocate once per page rather than growing during individual draws.
    SimpleGuard guard(modelLock_);
    indirectArgs_[pageIndex_].append(device_, 0, commands);
  }
  return true;
}

- (void)prepareInstances:(simd_float4x4)view
{
  if (instancesPrepared_)
    return;
  // A shadow pass or multiple parts can reuse the same uniforms. For single-part
  // color batches, only write uniforms for placements that survive culling.
  const bool world          = worldInstancePipeline_ && [self prepareWorldInstanceLayout];
  instanceReuse_.worldSpace = world;
  deferInstanceUniforms_ =
      !world && frustumCulling_ && !shadowSettings_.enabled && !modelLighting_.pointShadowCount &&
      !modelInstances_.empty() &&
      std::none_of(drawModelList_.begin(),
                   drawModelList_.end(),
                   [](const auto &draw)
                   { return draw.instanceCount && draw.model.parts.count > 1; });
  const size_t count = deferInstanceUniforms_ ? 0 : modelInstances_.size();
  auto instances = instanceBuffers_[pageIndex_].append(device_, 0, count);
  const bool   needTransforms = frustumCulling_ || shadowCulling_ || planar_.strength > 0 ||
                                modelLighting_.pointShadowCount ||
                                modelLighting_.shadowCasterDistance;
  const auto   size           = modelInstances_.size();
  if (needTransforms)
    instanceTransforms_.resize(size);

  auto      &history = instanceHistory_;
  const auto pageBit = uint8_t(1u << pageIndex_);
  const bool cache   = size >= InstanceHistory::threshold;
  if (!cache)
    history.previous.clear();
  const bool compare   = cache && history.previous.size() == size;
  const bool sameSpace = compare && history.worldSpace[pageIndex_] == world &&
                         (world || !std::memcmp(&view, &history.views[pageIndex_], sizeof(view)));
  if (cache)
    history.validPages.resize((size + InstanceHistory::blockSize - 1) / InstanceHistory::blockSize);

  for (size_t first = 0; first < size;)
  {
    const auto block = first / InstanceHistory::blockSize;
    const auto end   = cache ? std::min(first + InstanceHistory::blockSize, size) : size;
    // Padding differences can only cause a redundant rebuild, never a false hit.
    const bool same       = compare && !std::memcmp(modelInstances_.data() + first,
                                                    history.previous.data() + first,
                                                    (end - first) * sizeof(alloy3d::ModelInstance));
    uint8_t    pages      = same ? history.validPages[block] : 0;
    const bool reuseWorld = same && needTransforms && history.hasTransforms;
    const bool reuseBase  = !deferInstanceUniforms_ && sameSpace && (pages & pageBit);
    if (reuseWorld)
      instanceReuse_.worldTransforms += end - first;
    if (reuseBase)
      instanceReuse_.baseUniforms += end - first;
    const bool writeWorld = needTransforms && !reuseWorld;
    const bool writeBase  = !deferInstanceUniforms_ && !reuseBase;
    if (writeWorld || writeBase)
      for (size_t i = first; i < end; ++i)
      {
        const auto &source = modelInstances_[i];
        const auto  transform =
            reuseWorld ? instanceTransforms_[i]
                       : BuildModelMatrix(source.position, source.rotation, source.scale);
        if (writeWorld)
          instanceTransforms_[i] = transform;
        if (writeBase)
          WriteInstance(instances[i], source, world ? transform : simd_mul(view, transform));
      }
    if (cache)
      history.validPages[block] = deferInstanceUniforms_ ? pages & ~pageBit : pages | pageBit;
    first = end;
  }
  history.worldSpace[pageIndex_] = world;
  history.views[pageIndex_]      = view;
  history.hasTransforms          = needTransforms;
  instanceUsed_                  = count;
  instancesPrepared_        = true;
}

- (NSUInteger)shadowDrawCallCount
{
  return shadowDrawCalls_;
}

- (void)prepareLightList:(simd_float3)eye
{
  if (lightsPrepared_)
    return;
  lightsPrepared_ = true;
  if (modelLighting_.lightCullDistance > 0)
    alloy3d::metal::CullLights(lights_, lightWeights_, eye, modelLighting_, lightStats_);
  if (modelLighting_.gridEnabled && lightStats_.submitted)
    grid_.prepare(device_, lights_, modelLighting_, lightStats_);
}

// One conservative world-space bound per placement. Use the same decision
// for cache invalidation, the directional pass and every point shadow face.
- (void)prepareShadowPlacements:(alloy3d::CameraData *)camera
{
  shadowPlacements_.clear();
  const float limit = modelLighting_.shadowCasterDistance;
  if (!limit ||
      (!shadowSettings_.enabled && !(modelLighting_.pointShadowCount && lightStats_.submitted)))
    return;
  [self prepareInstances:camera->getModelViewMatrix()];
  const auto eye = camera->getEyePosition();
  for (auto &draw : drawModelList_)
  {
    if (!draw.visibility.castShadow || draw.visibility.background ||
        (!draw.instanceCount && draw.color.w < 1))
      continue;
    const auto bounds = WindBounds(draw.model.casterBounds, draw.wind);
    draw.shadowOffset = shadowPlacements_.size();
    for (size_t i = 0; i < std::max<size_t>(1, draw.instanceCount); ++i)
    {
      auto transform = draw.instanceCount
                           ? instanceTransforms_[draw.instanceOffset + i]
                           : BuildModelMatrix(draw.position, draw.rotation, draw.scale);
      auto world     = bounds.transformed(transform);
      bool culled =
          world.isValid() &&
          simd_distance_squared(eye, simd_clamp(eye, world.min, world.max)) > limit * limit;
      shadowPlacements_.push_back({world, culled});
      lightStats_.distanceCulledCasters += culled;
    }
  }
}

- (void)preparePointShadows:(id<MTLCommandBuffer>)commands camera:(alloy3d::CameraData *)camera
{
  if (!modelLighting_.gridEnabled || !lightStats_.submitted)
  {
    pointCache_.clear();
    return;
  }
  if (!modelLighting_.pointShadowCount)
    return;
  [self prepareInstances:camera->getModelViewMatrix()];
  // Immediate triangles have no persistent identity. Refresh conservatively.
  pointCache_.begin(!modelLighting_.cachePointShadows || nbPlanes_ > 0 || hadPlanes_);
  hadPlanes_ = nbPlanes_ > 0;
  for (const auto &draw : drawModelList_)
  {
    if (!draw.visibility.castShadow || draw.visibility.background ||
        (!draw.instanceCount && draw.color.w < 1))
      continue;
    auto uv = simd_make_float4(draw.textureTransform.scale, draw.textureTransform.offset);
    for (NSUInteger i = 0; i < std::max<NSUInteger>(1, draw.instanceCount); ++i)
    {
      if (!shadowPlacements_.empty() && shadowPlacements_[draw.shadowOffset + i].culled)
      {
        pointCache_.skip(draw.model.parts.count);
        continue;
      }
      auto index     = draw.instanceOffset + i;
      auto transform = draw.instanceCount
                           ? instanceTransforms_[index]
                           : BuildModelMatrix(draw.position, draw.rotation, draw.scale);
      auto coverage  = draw.instanceCount ? modelInstances_[index].coverage : draw.coverage;
      for (ModelPart *part in draw.model.parts)
      {
        if (part.alphaMode == 2)
        {
          if (!shadowPlacements_.empty())
            pointCache_.skip(1);
          continue;
        }
        pointCache_.track(part.shadowRevision,
                          transform,
                          uv,
                          coverage,
                          draw.maxAnisotropy,
                          WindBounds(part.renderBounds, draw.wind),
                          draw.wind.strength > 0);
      }
    }
  }
  bool ok =
      pointCache_.encode(device_,
                         modelLighting_,
                         grid_,
                         lights_,
                         camera->getEyePosition(),
                         lightStats_,
                         [&](const alloy3d::CameraData &light, id<MTLTexture> map, NSUInteger slice)
                         {
                           return [self encodeDepth:commands
                                             camera:camera
                                              light:light
                                                map:map
                                              slice:slice
                                              point:true
                                            timings:nullptr
                                              split:false];
                         });
  if (!ok)
  {
    for (auto &l : lights_)
      l.shadow = {};
    lightStats_.shadowedLights = 0;
    lightStats_.nearestPointShadow = {};
  }
}

- (void)encodeShadowMap:(id<MTLCommandBuffer>)commands camera:(alloy3d::CameraData *)camera
{
  [self encodeShadowMap:commands camera:camera timings:nullptr];
}

- (void)encodeShadowMap:(id<MTLCommandBuffer>)commands
                 camera:(alloy3d::CameraData *)camera
                timings:(alloy3d::metal::PassTimings *)timings
{
  shadowReady_     = false;
  shadowDrawCalls_ = 0;
  [self prepareLightList:camera->getEyePosition()];
  [self prepareShadowPlacements:camera];
  [self preparePointShadows:commands camera:camera];
  if (!shadowSettings_.enabled)
    return;
  const bool cached = shadowSettings_.mode == alloy3d::DirectionalShadowMode3D::CachedWorldSpace;
  shadowPage_ = cached ? 0 : pageIndex_;
  auto &map = shadowMaps_[shadowPage_];
  if (!map || map.width != shadowSettings_.resolution)
  {
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                   width:shadowSettings_.resolution
                                                                  height:shadowSettings_.resolution
                                                               mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage       = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    auto replacement = [device_ newTextureWithDescriptor:desc];
    if (!replacement)
      throw std::bad_alloc();
    directionalCache_.invalidate();
    [self releaseStaticShadow];
    [map release];
    map = replacement;
  }
  auto lightCamera = alloy3d::BuildDirectionalShadowCamera3D(shadowSettings_, lightDirection_);
  lightViewProjection_ =
      simd_mul(lightCamera.getProjectionMatrix(), lightCamera.getModelViewMatrix());
  if (staticDepth_ && !dynamicShadowModel_)
    [self releaseStaticShadow];
  if (!cached || nbPlanes_ || modelLighting_.shadowCasterDistance > 0)
    directionalCache_.invalidate();
  else if (directionalCache_.matches(drawModelList_, lightViewProjection_,
                                     shadowSettings_.slopeScale, shadowCulling_))
  {
    lightStats_.directionalShadowReused = true;
    shadowReady_ = true;
    return;
  }
  const auto view = camera->getModelViewMatrix();
  [self prepareInstances:view];
  // The full cache still wins for stationary frames. On a miss, only
  // eligible scalar world-space casters can use the two-map experiment.
  if (dynamicShadowModel_ && directionalCache_.eligible() && !timings)
  {
    if (!staticDepth_)
    {
      auto desc        = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:map.pixelFormat
                                                                            width:map.width
                                                                           height:map.height
                                                                        mipmapped:NO];
      desc.storageMode = MTLStorageModePrivate;
      desc.usage       = MTLTextureUsageRenderTarget;
      staticDepth_     = [device_ newTextureWithDescriptor:desc];
      if (!staticDepth_)
        throw std::bad_alloc();
    }
    if (!staticCache_.matches(drawModelList_,
                              lightViewProjection_,
                              shadowSettings_.slopeScale,
                              shadowCulling_,
                              dynamicShadowModel_))
    {
      if (![self encodeDepth:commands
                      camera:camera
                       light:lightCamera
                         map:staticDepth_
                       slice:0
                       point:false
                     timings:nullptr
                       split:true])
        return;
      staticCache_.encoded(commands);
    }
    // Always start from clean static depth; overlaying the previous result
    // would leave the old door silhouette behind when it moves.
    auto blit = [commands blitCommandEncoder];
    if (!blit)
      return;
    [blit copyFromTexture:staticDepth_ toTexture:map];
    [blit endEncoding];
    shadowReady_ = [self encodeDepth:commands
                              camera:camera
                               light:lightCamera
                                 map:map
                               slice:0
                               point:false
                             timings:nullptr
                               split:true];
  }
  else
    shadowReady_ = [self encodeDepth:commands
                              camera:camera
                               light:lightCamera
                                 map:map
                               slice:0
                               point:false
                             timings:timings
                               split:false];
  if (cached && shadowReady_)
    directionalCache_.encoded(commands);
}

- (bool)encodeDepth:(id<MTLCommandBuffer>)commands
             camera:(alloy3d::CameraData *)camera
              light:(const alloy3d::CameraData &)lightCamera
                map:(id<MTLTexture>)map
              slice:(NSUInteger)slice
              point:(bool)point
            timings:(alloy3d::metal::PassTimings *)timings
              split:(bool)split
{
  const bool overlay = split && map != staticDepth_;
  const bool cull      = point || shadowCulling_;
  auto      &drawCalls = point ? lightStats_.pointShadowDraws : shadowDrawCalls_;
  auto       viewProjection =
      simd_mul(lightCamera.getProjectionMatrix(), lightCamera.getModelViewMatrix());
  const alloy3d::Frustum3D shadowFrustum(lightCamera);
  const auto               view = camera->getModelViewMatrix();

  auto pass                        = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.depthAttachment.texture     = map;
  pass.depthAttachment.slice       = slice;
  pass.depthAttachment.loadAction  = overlay ? MTLLoadActionLoad : MTLLoadActionClear;
  pass.depthAttachment.storeAction = MTLStoreActionStore;
  pass.depthAttachment.clearDepth  = 1;
  if (timings)
    timings->attach(pass, alloy3d::metal::PassTimings::Directional);
  auto encoder = [commands renderCommandEncoderWithDescriptor:pass];
  if (!encoder)
    return false;
  encoder.label = point ? @"Alloy3D point shadow" : @"Alloy3D directional shadow";
  [encoder setDepthBias:0 slopeScale:point ? 2.f : shadowSettings_.slopeScale clamp:.01f];
  // Shadow projections and compare samplers always use forward depth.
  [encoder setDepthStencilState:modelDepth_[0][0]];
  [encoder setFrontFacingWinding:MTLWindingCounterClockwise];
  [encoder setCullMode:MTLCullModeNone];
  Uniforms uniform{};
  if (nbPlanes_)
  {
    uniform.perspectiveTransform = viewProjection;
    uniform.worldTransform       = matrix_identity_float4x4;
    [encoder setRenderPipelineState:shadowPipelines_[0]];
    [encoder setVertexBytes:&uniform length:sizeof(uniform) atIndex:1];
    [encoder setVertexBuffer:verticesPlane_[pageIndex_].buffer() offset:0 atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:nbPlanes_];
    ++drawCalls;
  }
  // Bindings are local to this depth encoder (including each point-light face).
  id<MTLRenderPipelineState> boundPipeline = nil;
  MTLCullMode boundCull = MTLCullModeNone;
  id<MTLTexture> boundTexture = nil;
  uint32_t boundAnisotropy = 0;
  MaterialUniforms boundMaterial{};
  bool hasMaterial = false, fragmentMatches = false;
  const auto fromView = simd_mul(viewProjection, simd_inverse(view));
  for (const auto &draw : drawModelList_)
  {
    if (!draw.visibility.castShadow || draw.visibility.background)
      continue;
    if (split && (draw.model == dynamicShadowModel_) != overlay)
      continue;
    bool instanced = draw.instanceCount != 0;
    if (!instanced && draw.color.w < 1)
      continue;
    if (!shadowPlacements_.empty())
    {
      bool any = false;
      if (instanced)
        shadowInstanceMask_.resize(draw.instanceCount);
      for (size_t i = 0; i < std::max<size_t>(1, draw.instanceCount); ++i)
      {
        const auto &placement = shadowPlacements_[draw.shadowOffset + i];
        bool visible = !placement.culled && (!cull || shadowFrustum.intersects(placement.bounds));
        if (instanced)
          shadowInstanceMask_[i] = visible;
        any |= visible;
      }
      if (!any)
        continue;
    }
    // Both cached and reference world-space passes use identical projection math.
    const bool worldSpace = point ||
        shadowSettings_.mode != alloy3d::DirectionalShadowMode3D::Standard;
    uniform.perspectiveTransform = worldSpace && !instanced ? viewProjection : fromView;
    uniform.worldTransform       = view;
    simd_float4x4 model{};
    if (!instanced)
    {
      model                  = BuildModelMatrix(draw.position, draw.rotation, draw.scale);
      uniform.worldTransform = worldSpace ? model : simd_mul(view, model);
    }
    uniform.modelColor = instanced ? simd_make_float4(1, 1, 1, 1) : draw.color;
    [encoder setVertexBytes:&uniform length:sizeof(uniform) atIndex:1];
    if (instanced)
      [encoder setVertexBuffer:instanceBuffers_[pageIndex_].buffer()
                        offset:draw.instanceOffset * sizeof(ModelInstanceUniforms)
                       atIndex:BufferIndexInstances];
    for (ModelPart *part in draw.model.parts)
    {
      if (part.alphaMode == 2)
        continue;
      NSUInteger count  = instanced ? draw.instanceCount : 1;
      NSUInteger offset = draw.instanceOffset;
      if (cull || (instanced && !shadowPlacements_.empty()))
      {
        const auto bounds = WindBounds(part.renderBounds, draw.wind);
        if (instanced)
        {
          visibleInstances_.clear();
          for (size_t i = 0; i < draw.instanceCount; ++i)
            if ((shadowPlacements_.empty() || shadowInstanceMask_[i]) &&
                (!cull ||
                 shadowFrustum.intersects(bounds, instanceTransforms_[draw.instanceOffset + i])))
              visibleInstances_.push_back(draw.instanceOffset + i);
          count = visibleInstances_.size();
          if (!count)
            continue;
          if (count != draw.instanceCount)
          {
            offset               = instanceUsed_;
            auto        target   = instanceBuffers_[pageIndex_].append(device_, offset, count);
            const auto *original = static_cast<const ModelInstanceUniforms *>(
                instanceBuffers_[pageIndex_].buffer().contents);
            for (size_t i = 0; i < count; ++i)
              target[i] = original[visibleInstances_[i]];
            instanceUsed_ += count;
          }
        }
        else if (!shadowFrustum.intersects(bounds, model))
          continue;
      }
      if (instanced && (cull || !shadowPlacements_.empty()))
        [encoder setVertexBuffer:instanceBuffers_[pageIndex_].buffer()
                          offset:offset * sizeof(ModelInstanceUniforms)
                         atIndex:BufferIndexInstances];
      const auto cullMode = ModelCullMode(part, draw.placementParity());
      if (boundCull != cullMode)
      {
        [encoder setCullMode:cullMode];
        boundCull = cullMode;
      }
      const bool depthOnly = draw.fullInstanceCoverage && part.alphaMode == 0 &&
                             (part.doubleSided || cullMode != MTLCullModeNone);
      auto pipeline = depthOnly ? opaqueInstanceShadow_ : shadowPipelines_[instanced ? 2 : 1];
      if (boundPipeline != pipeline)
      {
        [encoder setRenderPipelineState:pipeline];
        boundPipeline = pipeline;
      }
      MaterialUniforms material{
          {float(part.alphaMode), part.alphaCutoff, float(part.doubleSided), float(part.unlit)},
          {},
          simd_make_float4(draw.textureTransform.scale, draw.textureTransform.offset)};
      material.coverage = draw.coverage;
      SetWindUniforms(material, draw);
      material.highlight.w = float(part.hasIdentityTransform);
      material.rigidVertexStride = static_cast<unsigned>(part.rigidVertexStride);
      if (!hasMaterial || std::memcmp(&boundMaterial, &material, sizeof(material)) != 0)
      {
        [encoder setVertexBytes:&material length:sizeof(material) atIndex:BufferIndexMaterial];
        boundMaterial = material;
        hasMaterial = true;
        // A depth-only draw may change vertex bytes without touching fragment bytes.
        fragmentMatches = false;
      }
      if (!depthOnly)
      {
        if (boundAnisotropy != draw.maxAnisotropy)
        {
          [encoder setFragmentSamplerState:[self modelSampler:draw.maxAnisotropy] atIndex:0];
          boundAnisotropy = draw.maxAnisotropy;
        }
        if (!fragmentMatches)
        {
          [encoder setFragmentBytes:&material length:sizeof(material) atIndex:BufferIndexMaterial];
          fragmentMatches = true;
        }
        auto texture = part.texture ?: whiteTexture_;
        if (boundTexture != texture)
        {
          [encoder setFragmentTexture:texture atIndex:TextureIndexColor];
          boundTexture = texture;
        }
      }
      [encoder setVertexBuffer:[part vertexBufferForPage:pageIndex_] offset:0 atIndex:0];
      [part bindJointMatrices:encoder page:pageIndex_];
      [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                          indexCount:part.indexCount
                           indexType:part.indexType
                         indexBuffer:part.indexBuffer
                   indexBufferOffset:0
                       instanceCount:count];
      ++drawCalls;
    }
  }
  [encoder endEncoding];
  return true;
}

//
- (void)drawModel:(nonnull MetalModel *)model
         position:(simd_float3)position
         rotation:(simd_float3)rotation
            scale:(simd_float3)scale
            color:(simd_float4)color
{
  if (model == nil || !model.loaded)
  {
    return;
  }

  SimpleGuard guard(modelLock_);
  drawModelList_.emplace_back(model, position, rotation, scale, color);
  drawModelList_.back().shader           = modelShader_;
  drawModelList_.back().parameters       = shaderParameters_;
  drawModelList_.back().highlight        = modelHighlight_;
  drawModelList_.back().textureTransform = modelTextureTransform_;
  drawModelList_.back().maxAnisotropy    = modelTextureSampling_.maxAnisotropy;
  drawModelList_.back().alphaToCoverage  = modelTextureSampling_.alphaToCoverage;
  drawModelList_.back().normalStrength   = modelNormalMapping_.strength;
  drawModelList_.back().materialDetail   = modelMaterialDetail_.enabled;
  drawModelList_.back().transmission     = modelTransmission_;
  drawModelList_.back().wind             = modelWind_;
  drawModelList_.back().visibility       = modelVisibility_;
  drawModelList_.back().softDistance     = softDistance_;
  drawModelList_.back().screenSpace      = screenSpace_;
  drawModelList_.back().sunlightReceiver = modelSunlightReceiver_;
  drawModelList_.back().coverage         = modelCoverage_;
  if (opaqueBatching_ && !modelShader_ && color.w >= 1)
  {
    auto &next = drawModelList_.back();
    next.autoBatch = true;
    const auto count = drawModelList_.size();
    if (count > 1 &&
        drawModelList_[count - 2].appendOpaque(next, modelInstances_, instanceLimit_))
      drawModelList_.pop_back();
  }
}

- (void)drawModelInstances:(MetalModel *)model
                 instances:(std::span<const alloy3d::ModelInstance>)instances
{
  [self drawModelInstances:model instances:instances treeLow:nil threshold:0];
}

- (void)drawModelInstances:(MetalModel *)model
                 instances:(std::span<const alloy3d::ModelInstance>)instances
                   treeLow:(MetalModel *)low
                 threshold:(float)threshold
{
  if (model == nil || !model.loaded || instances.empty())
    return;
  bool opaque = true, fullCoverage = true;
  bool upright = low && instanceCuller_;
  int parity = ScaleParity(instances.front().scale);
  for (const auto &i : instances)
  {
    if (parity && ScaleParity(i.scale) != parity)
      parity = 0;
    if (upright)
      upright = !i.rotation.x && !i.rotation.z && i.scale.y > 0 && simd_all(i.scale == i.scale.y);
    opaque &= i.color.w >= 1.f;
    fullCoverage &= i.coverage.x == 0 && i.coverage.y == 1;
    if (!simd_all(i.coverage >= 0) || !simd_all(i.coverage <= 1) || i.coverage.x > i.coverage.y)
      throw std::invalid_argument("Alloy3D instance coverage requires 0 <= start <= end <= 1");
  }
  if (instances.size() > instanceLimit_ || modelInstances_.size() > instanceLimit_ - instances.size())
    throw std::length_error("Alloy3D instances exceed device capacity");

  // Blended parts must be sorted together with other models/parts. Only batches
  // with depth-writing parts and fully opaque placement colors can remain instanced.
  bool batch = opaque;
  for (ModelPart *part in model.parts)
    batch &= part.alphaMode != 2;
  SimpleGuard guard(modelLock_);
  if (!batch)
  {
    drawModelList_.reserve(drawModelList_.size() + instances.size());
    for (const auto &i : instances)
    {
      drawModelList_.emplace_back(model, i.position, i.rotation, i.scale, i.color);
      drawModelList_.back().shader           = modelShader_;
      drawModelList_.back().parameters       = shaderParameters_;
      drawModelList_.back().highlight        = modelHighlight_;
      drawModelList_.back().textureTransform = modelTextureTransform_;
      drawModelList_.back().maxAnisotropy    = modelTextureSampling_.maxAnisotropy;
      drawModelList_.back().alphaToCoverage  = modelTextureSampling_.alphaToCoverage;
      drawModelList_.back().normalStrength   = modelNormalMapping_.strength;
      drawModelList_.back().materialDetail   = modelMaterialDetail_.enabled;
      drawModelList_.back().transmission     = modelTransmission_;
      drawModelList_.back().wind             = modelWind_;
      drawModelList_.back().visibility       = modelVisibility_;
      drawModelList_.back().softDistance     = softDistance_;
      drawModelList_.back().screenSpace      = screenSpace_;
  drawModelList_.back().sunlightReceiver = modelSunlightReceiver_;
      drawModelList_.back().coverage         = i.coverage;
    }
    return;
  }
  std::unique_ptr<TreeLevels> trees;
  if (upright && low.loaded && low.parts.count && std::isfinite(threshold) && threshold > 0)
  {
    alloy3d::Bounds3D bounds;
    if ([model getBounds:&bounds] && bounds.isValid() && bounds.max.y > bounds.min.y)
      trees = std::make_unique<TreeLevels>(low,
                                           simd_make_float3((bounds.max.y + bounds.min.y) * .5f,
                                                            (bounds.max.y - bounds.min.y) * .5f,
                                                            threshold));
  }
  const auto offset = modelInstances_.size();
  modelInstances_.insert(modelInstances_.end(), instances.begin(), instances.end());
  try
  {
    drawModelList_.emplace_back(model, offset, instances.size());
    drawModelList_.back().trees = std::move(trees);
    drawModelList_.back().fullInstanceCoverage = fullCoverage;
    drawModelList_.back().instanceParity = parity;
    drawModelList_.back().shader           = modelShader_;
    drawModelList_.back().parameters       = shaderParameters_;
    drawModelList_.back().highlight        = modelHighlight_;
    drawModelList_.back().textureTransform = modelTextureTransform_;
    drawModelList_.back().maxAnisotropy    = modelTextureSampling_.maxAnisotropy;
    drawModelList_.back().alphaToCoverage  = modelTextureSampling_.alphaToCoverage;
    drawModelList_.back().normalStrength   = modelNormalMapping_.strength;
    drawModelList_.back().materialDetail   = modelMaterialDetail_.enabled;
    drawModelList_.back().transmission     = modelTransmission_;
    drawModelList_.back().wind             = modelWind_;
    drawModelList_.back().visibility       = modelVisibility_;
    drawModelList_.back().softDistance     = softDistance_;
    drawModelList_.back().screenSpace      = screenSpace_;
  drawModelList_.back().sunlightReceiver = modelSunlightReceiver_;
  }
  catch (...)
  {
    modelInstances_.resize(offset);
    throw;
  }
}

- (void)encodeInstanceCulling:(id<MTLCommandBuffer>)commands
                       camera:(const alloy3d::CameraData &)camera
{
  if (!instanceCuller_ || instancesPrepared_ || shadowSettings_.enabled ||
      modelLighting_.pointShadowCount || planar_.strength > 0)
    return;
  [self prepareInstances:camera.getModelViewMatrix()];
  if (!instanceReuse_.worldSpace)
    return;
  instanceReuse_.cullingPage = pageIndex_;
  instanceReuse_.gpuCulling  = instanceCuller_->encode(commands,
                                                       camera,
                                                       pageIndex_,
                                                       instanceBuffers_[pageIndex_].buffer(),
                                                       visibleIDs_[pageIndex_],
                                                       indirectArgs_[pageIndex_].buffer());
}

- (size_t)verifyInstanceCulling:(size_t)page
{
  if (!instanceCuller_ || page >= 3)
    throw std::invalid_argument("invalid GPU culling page");
  return instanceCuller_->verify(page,
                                 instanceBuffers_[page].buffer(),
                                 visibleIDs_[page].buffer(),
                                 indirectArgs_[page].buffer());
}

- (alloy3d::metal::InstanceReuse)instanceReuse
{
  return instanceReuse_;
}

- (NSUInteger)modelDrawCallCount
{
  return modelDrawCalls_;
}

- (NSUInteger)sharedPositionDrawCallCount
{
  return sharedPositionDrawCalls_;
}

//
- (void)render:(nullable id<MTLRenderCommandEncoder>)renderEncoder
        camera:(nonnull alloy3d::CameraData *)camera;
{
  [self render:renderEncoder camera:camera phase:ScenePhase::All];
}
- (void)render:(nullable id<MTLRenderCommandEncoder>)renderEncoder
        camera:(nonnull alloy3d::CameraData *)camera
         phase:(ScenePhase)phase
{
  [renderEncoder pushDebugGroup:@"Draw3D"];
  const bool background = phase == ScenePhase::Background;
  const bool mirror = phase == ScenePhase::Reflection;
  if (!reflected_ && (background || (phase != ScenePhase::Transparent && !backgroundRendered_)))
    modelDrawCalls_ = sharedPositionDrawCalls_ = 0;
  if (background)
    backgroundRendered_ = true;

  if (nbPrimitives_ > 0 || nbPlanes_ > 0 || !drawModelList_.empty() || !drawTextList_.empty())
  {
    auto uniformBuff = uniformBuffer_[pageIndex_][mirror ? 3 : background ? 2 : (phase == ScenePhase::Transparent ? 1 : 0)];
    auto uniform     = (Uniforms *)uniformBuff.contents;

    auto mdlview                  = camera->getModelViewMatrix();
    uniform->perspectiveTransform = camera->getProjectionMatrix();
    uniform->worldTransform       = mdlview;
    const bool usePlane = reflected_ && !background && !mirror;
    uniform->planar = {mirror ? -1.f : usePlane ? planar_.strength : 0.f, planar_.height,
                       planar_.roughness, mirror ? camera->getFarPlane() : planar_.time};
    [renderEncoder setFragmentTexture:usePlane ? reflection_[pageIndex_].color : whiteTexture_ atIndex:15];
    const bool ibl = iblSettings_.enabled && bool(iblTextures_);
    uniform->iblParameters = {float(ibl), iblSettings_.intensity, iblSettings_.rotation,
                              ibl ? float(iblTextures_->mipCount - 1) : 0.f};
    const auto inverseView = simd_inverse(mdlview);
    uniform->iblViewToWorld = simd_matrix(inverseView.columns[0].xyz, inverseView.columns[1].xyz, inverseView.columns[2].xyz);
    [renderEncoder setFragmentTexture:ibl ? iblTextures_->specular : iblFallback_ atIndex:9];
    [renderEncoder setFragmentTexture:ibl ? iblTextures_->diffuse : iblFallback_ atIndex:10];
    [renderEncoder setFragmentTexture:ibl ? iblTextures_->brdf : whiteTexture_ atIndex:11];
    uniform->worldNormalTransform = alloy3d::metal::NormalMatrix(mdlview);
    // Public light direction is in world coordinates; normals are in view coordinates.
    auto viewLight = simd_mul(mdlview, simd_make_float4(lightDirection_, 0.0f)).xyz;
    uniform->lightDirectionAndAmbient = simd_make_float4(viewLight, ambientIntensity_);
    uniform->lightColorAndDiffuse =
        simd_make_float4(lightColor_.x, lightColor_.y, lightColor_.z, diffuseIntensity_);
    uniform->modelColor      = simd_make_float4(1.0f, 1.0f, 1.0f, 1.0f);
    uniform->sceneParameters = {
        sceneDepth_ && phase == ScenePhase::Transparent ? 1.f : 0.f,
        sceneDepth_ ? 1.f / sceneDepth_.width : 0.f,
        sceneDepth_ ? 1.f / sceneDepth_.height : 0.f,
        camera->getProjectionMode() == alloy3d::ProjectionMode::Identity ? 1.f : -1.f};
    [renderEncoder setFragmentTexture:sceneColor_ ? sceneColor_ : whiteTexture_ atIndex:5];
    [renderEncoder setFragmentTexture:sceneDepth_ ? sceneDepth_ : whiteTexture_ atIndex:6];
    uniform->shadowTransform  = shadowReady_ ? simd_mul(lightViewProjection_, inverseView)
                                             : matrix_identity_float4x4;
    uniform->shadowParameters = simd_make_float4(shadowReady_ && !background ? 1 : 0,
                                                 shadowSettings_.depthBias,
                                                 shadowSettings_.filterRadius,
                                                 1.f / shadowSettings_.resolution);
    uniform->fogColorAndEnabled = simd_make_float4(fogSettings_.color, float(fogSettings_.enabled && !background));
    uniform->fogParameters      = simd_make_float4(fogSettings_.start, fogInverseRange_, 0, 0);
    uniform->heightFogColorDensity = simd_make_float4(
        heightFogSettings_.color, heightFogSettings_.enabled && !background ? heightFogSettings_.density : 0.f);
    uniform->heightFogParameters = {
        heightFogSettings_.baseHeight,
        heightFogSettings_.falloff,
        heightFogSettings_.maxOpacity,
        camera->getProjectionMode() == alloy3d::ProjectionMode::Perspective ? 1.f : 0.f};
    uniform->heightFogWorldUp = {0, 1, 0, 0};
    if (uniform->heightFogColorDensity.w > 0)
    {
      uniform->heightFogWorldUp = {inverseView.columns[0].y,
                                   inverseView.columns[1].y,
                                   inverseView.columns[2].y,
                                   inverseView.columns[3].y};
    }
    uniform->hemisphereSky =
        simd_make_float4(hemisphereSettings_.skyColor * hemisphereSettings_.intensity, 0);
    uniform->hemisphereGround =
        simd_make_float4(hemisphereSettings_.groundColor * hemisphereSettings_.intensity, 0);
    auto viewUp = simd_mul(mdlview, simd_make_float4(hemisphereSettings_.up, 0)).xyz;
    uniform->hemisphereUpAndEnabled = simd_make_float4(viewUp, float(hemisphereSettings_.enabled));
    [renderEncoder setFragmentTexture:shadowReady_ ? shadowMaps_[shadowPage_] : shadowFallback_
                              atIndex:TextureIndexShadow];
    const auto *depthStates = modelDepth_[camera->getDepthMode() == alloy3d::DepthMode::Reversed];
    [renderEncoder setDepthStencilState:depthStates[0]];
    [renderEncoder setCullMode:MTLCullModeNone];
    [renderEncoder setFrontFacingWinding:MTLWindingCounterClockwise];
    // primitive draw
    if (!mirror && !background && (nbPrimitives_ > 0 || nbPlanes_ > 0))
    {
      [renderEncoder setRenderPipelineState:pipelineState_];
      [renderEncoder setVertexBuffer:uniformBuff offset:0 atIndex:1];
      [renderEncoder setFragmentBuffer:uniformBuff offset:0 atIndex:1];

      if (nbPrimitives_ > 0)
      {
        auto vtx = vertices_[pageIndex_].buffer();

        [renderEncoder setVertexBuffer:vtx offset:0 atIndex:0];
        [renderEncoder drawPrimitives:MTLPrimitiveTypeLine vertexStart:0 vertexCount:nbPrimitives_];
      }
      if (nbPlanes_ > 0)
      {
        auto vtx = verticesPlane_[pageIndex_].buffer();

        [renderEncoder setVertexBuffer:vtx offset:0 atIndex:0];
        [renderEncoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:nbPlanes_];
      }
    }

    // The background pass draws only models. Keep foreground geometry for its pass.
    if (!mirror && !background)
    {
      nbPrimitives_ = 0;
      nbPlanes_     = 0;
    }

    if (!drawModelList_.empty())
    {
      [self prepareInstances:mdlview];
      // One view-space list per pass, shared by regular and instanced draws.
      if (!background)
        [self prepareLightList:camera->getEyePosition()];
      uniform->volumeLightingEnabled = !background && (skySettings_.strength > 0 || probeSettings_.strength > 0);
      uniform->punctualCount = background ? 0 : unsigned(lightStats_.submitted);
      LightGridUniforms gridLayout{};
      if (uniform->punctualCount)
      {
        if (modelLighting_.gridEnabled)
        {
          gridLayout = grid_.layout();
          [renderEncoder setFragmentBuffer:grid_.buffer() offset:0 atIndex:9];
        }
        auto &buffer     = mirror ? reflectedLights_[pageIndex_] : lightBuffers_[pageIndex_];
        auto  viewLights = buffer.append(device_, 0, lights_.size());
        for (size_t i = 0; i < lights_.size(); ++i)
        {
          auto &dst = viewLights[i];
          dst       = lights_[i];
          if (modelLighting_.lightCullDistance > 0)
            dst.color.xyz *= lightWeights_[i];
          dst.position.xyz  = simd_mul(mdlview, simd_make_float4(dst.position.xyz, 1.f)).xyz;
          dst.direction.xyz = simd_mul(mdlview, simd_make_float4(dst.direction.xyz, 0.f)).xyz;
        }
        [renderEncoder setFragmentBuffer:buffer.buffer() offset:0 atIndex:8];
      }
      else
      {
        PunctualUniforms empty{};
        [renderEncoder setFragmentBytes:&empty length:sizeof(empty) atIndex:8];
      }
      if (!gridLayout.dimensions.w)
      {
        uint32_t empty = 0;
        [renderEncoder setFragmentBytes:&empty length:sizeof(empty) atIndex:9];
      }
      [renderEncoder setFragmentBytes:&gridLayout length:sizeof(gridLayout) atIndex:10];
      [renderEncoder setFragmentTexture:pointCache_.texture() ?: pointFallback_ atIndex:12];

      SkyVisibilityUniforms sky{};
      sky.origin = simd_make_float4(skySettings_.origin, background ? 0.f : skySettings_.strength);
      sky.scale = simd_make_float4(1.f / skySettings_.extent, skySettings_.normalBias);
      [renderEncoder setFragmentBytes:&sky length:sizeof(sky) atIndex:11];
      [renderEncoder setFragmentTexture:skyTexture_ ?: skyFallback_ atIndex:13];

      sky.origin = simd_make_float4(probeSettings_.origin, background ? 0.f : probeSettings_.strength);
      sky.scale = simd_make_float4(1.f / probeSettings_.extent, probeSettings_.normalBias);
      [renderEncoder setFragmentBytes:&sky length:sizeof(sky) atIndex:12];
      [renderEncoder setFragmentTexture:probeTexture_ ?: skyFallback_ atIndex:14];

      SkyVisibilityUniforms cover{};
      if (iblVisibility_ && !background)
      {
        const auto &s = iblVisibility_->settings;
        cover.origin = simd_make_float4(s.origin, s.strength);
        cover.scale = simd_make_float4(1.f / s.extent, s.normalBias);
      }
      [renderEncoder setFragmentBytes:&cover length:sizeof(cover) atIndex:13];
      [renderEncoder setFragmentTexture:iblVisibility_ ? iblVisibility_->texture : skyFallback_ atIndex:16];

      SunlightMaskUniforms sunlight{};
      sunlight.viewToWorld = inverseView;
      const auto &tile = sunlightSettings_;
      sunlight.rect = {tile.rect.x,tile.rect.y,1.f/tile.rect.z,1.f/tile.rect.w};
      sunlight.transition = {tile.dynamicCenter.x,tile.dynamicCenter.y,tile.dynamicInner,tile.dynamicOuter};
      const bool matchingSun = simd_dot(tile.bakedDirection,lightDirection_) >= .99999f;
      sunlight.control = {tile.enabled && sunlightTexture_ && matchingSun ? 1.f : 0.f,tile.edgeFade,0,0};
      [renderEncoder setFragmentBytes:&sunlight length:sizeof(sunlight) atIndex:7];
      [renderEncoder setFragmentTexture:sunlightTexture_ ? sunlightTexture_ : whiteTexture_ atIndex:7];
      // Encoder bindings survive draws and pipeline changes, but never carry
      // this cache across passes. Winding, depth and culling were set above.
      id<MTLRenderPipelineState> boundPipeline = nil;
      MTLCullMode boundCull = MTLCullModeNone;
      bool boundBlend = false, cameraBufferBound = false;
      // Scalar parts refer to stable entries in drawModelList_ for this pass.
      // Culling/sorting can visit a different entry without changing Metal bindings.
      const DrawModel3D *cachedPlacement = nullptr, *boundScalar = nullptr;
      simd_float4x4 placementMatrix{};
      auto placement = [&](const DrawModel3D &draw) -> const simd_float4x4 &
      {
        if (cachedPlacement != &draw)
        {
          placementMatrix = BuildModelMatrix(draw.position, draw.rotation, draw.scale);
          cachedPlacement = &draw;
        }
        return placementMatrix;
      };
      uint32_t boundAnisotropy = 0;
      ModelPart *boundPart = nil, *boundFacePart = nil;
      id<MTLTexture> boundTextures[9] = {};
      auto bindTexture = [&](NSUInteger slot, id<MTLTexture> texture)
      {
        if (!texture)
          texture = whiteTexture_;
        if (boundTextures[slot] != texture)
        {
          [renderEncoder setFragmentTexture:texture atIndex:slot];
          boundTextures[slot] = texture;
        }
      };
      auto bindPipeline = [&](id<MTLRenderPipelineState> pipeline, MTLCullMode cull)
      {
        if (boundPipeline != pipeline)
        {
          [renderEncoder setRenderPipelineState:pipeline];
          boundPipeline = pipeline;
        }
        if (boundCull != cull)
        {
          [renderEncoder setCullMode:cull];
          boundCull = cull;
        }
      };
      MaterialUniforms boundMaterial{};
      bool hasMaterial = false;
      auto bindMaterial = [&](const MaterialUniforms &material)
      {
        if (hasMaterial && std::memcmp(&boundMaterial, &material, sizeof(material)) == 0)
          return;
        [renderEncoder setVertexBytes:&material length:sizeof(material) atIndex:BufferIndexMaterial];
        [renderEncoder setFragmentBytes:&material length:sizeof(material) atIndex:BufferIndexMaterial];
        boundMaterial = material;
        hasMaterial = true;
      };
      auto drawPart = [&](const DrawModel3D &dmodel, ModelPart *part, bool blend, bool world = false)
      {
        if (boundAnisotropy != dmodel.maxAnisotropy)
        {
          [renderEncoder setFragmentSamplerState:[self modelSampler:dmodel.maxAnisotropy] atIndex:0];
          boundAnisotropy = dmodel.maxAnisotropy;
        }
        const bool instanced = dmodel.instanceCount != 0;
        const auto cullMode = ModelCullMode(part, dmodel.placementParity());
        const bool coverage =
            part.alphaMode == 1 && dmodel.alphaToCoverage && sampleCount_ > 1 && !blend;
        // A discard-free fragment lets Metal remove hidden surfaces before shading.
        // Mirror clipping, dither, masks and fragment winding still need the general path.
        const bool fullCoverage = instanced ? dmodel.fullInstanceCoverage
                                            : dmodel.coverage.x == 0 && dmodel.coverage.y == 1;
        const bool solid = !mirror && !blend && part.alphaMode == 0 && fullCoverage &&
                           (part.doubleSided || cullMode != MTLCullModeNone);
        const auto mode = solid ? Solid : coverage ? AlphaToCoverage : blend ? Blended : Standard;
        auto shader = dmodel.shader.get();
        auto parameters = dmodel.parameters;
        simd_float4 outline{};
        if (shader && !shader->styles.empty())
        {
          const auto name = [part materialName];
          const auto &styles = shader->styles;
          const auto it = std::find_if(styles.begin(), styles.end(),
                                      [&](const auto &style) { return name == style.name; });
          if (it != styles.end())
          {
            shader = it->shader.get();
            parameters = it->parameters;
            outline = it->outline;
          }
          else
            shader = shader->fallback.get();
        }
        auto pipeline = shader ? shader->pipelines[coverage ? (instanced ? 5 : 4)
                                                                      : instanced ? 2 + int(blend)
                                                                                  : int(blend)]
                                           : (instanced ? pipelineStateModelInstances_[mode]
                                                        : pipelineStateModel_[mode]);
        if (world)
          pipeline = part.alphaMode == 1 ? worldMaskPipeline_ : worldInstancePipeline_;
        const bool    identityNode    = part.hasIdentityTransform;
        id<MTLBuffer> positionIndices = nil;
        if (sharedPositionPipeline_ && solid && !instanced && !world && !dmodel.shader &&
            dmodel.wind.strength == 0 && identityNode)
          positionIndices = part.positionIndices;
        if (positionIndices)
        {
          ++sharedPositionDrawCalls_;
          pipeline = sharedPositionPipeline_;
          if (boundFacePart != part)
          {
            [renderEncoder setFragmentBuffer:part.vertexBuffer offset:0 atIndex:0];
            [renderEncoder setFragmentBuffer:part.indexBuffer offset:0 atIndex:2];
            boundFacePart = part;
          }
        }
        bindPipeline(pipeline, cullMode);
        if (shader)
          [renderEncoder setFragmentBytes:&parameters length:sizeof(parameters) atIndex:6];
        if (boundBlend != blend)
        {
          [renderEncoder setDepthStencilState:depthStates[blend]];
          boundBlend = blend;
        }
        MaterialUniforms material{
            {float(part.alphaMode), part.alphaCutoff, float(part.doubleSided), float(part.unlit)},
            {dmodel.highlight.strength,
             dmodel.highlight.shininess,
             float(camera->getProjectionMode() == alloy3d::ProjectionMode::Perspective),
             float(identityNode)},
            simd_make_float4(dmodel.textureTransform.scale, dmodel.textureTransform.offset)};
        material.normalMapping = {part.normalTexture && dmodel.normalStrength > 0 ? 1.f : 0.f,
                                  part.normalScale * dmodel.normalStrength};
        material.rigidVertexStride = static_cast<unsigned>(part.rigidVertexStride);
        material.surfaceDetail = {
            dmodel.materialDetail ? 1.f : 0.f,
            part.roughness,
            part.occlusionStrength,
            float((part.roughnessTexture ? 1 : 0) | (part.occlusionTexture ? 2 : 0))};
        material.pbr = {part.metallic, part.emissiveTexture ? 1.f : 0.f, 0, 0};
        material.emissive = simd_make_float4(part.emissive, 0);
        material.transmission =
            simd_make_float4(dmodel.transmission.color, dmodel.transmission.strength);
        material.softDistance    = blend ? dmodel.softDistance : 0;
        material.screenSurface   = {blend ? dmodel.screenSpace.refraction : 0.f,
                                    dmodel.screenSpace.refractionPixels,
                                    blend ? dmodel.screenSpace.reflection : 0.f,
                                    dmodel.screenSpace.maxDistance};
        material.screenThickness = dmodel.screenSpace.thickness;
        material.coverage        = dmodel.coverage;
        material.sunlightReceiver = {float(dmodel.sunlightReceiver),
                                     float(dmodel.visibility.planarReceiver && !blend), 0, 0};
        SetWindUniforms(material, dmodel);
        bindMaterial(material);
        if (instanced)
        {
          if (!cameraBufferBound)
          {
            [renderEncoder setVertexBuffer:uniformBuff offset:0 atIndex:1];
            [renderEncoder setFragmentBuffer:uniformBuff offset:0 atIndex:1];
            cameraBufferBound = true;
            boundScalar = nullptr;
          }
          [renderEncoder setVertexBuffer:instanceBuffers_[pageIndex_].buffer()
                                  offset:dmodel.instanceOffset * sizeof(ModelInstanceUniforms)
                                 atIndex:BufferIndexInstances];
        }
        else if (boundScalar != &dmodel)
        {
          cameraBufferBound = false;
          boundScalar = &dmodel;
          Uniforms modelUniform = *uniform;
          modelUniform.worldTransform = simd_mul(mdlview, placement(dmodel));
          modelUniform.worldNormalTransform =
              alloy3d::metal::NormalMatrix(modelUniform.worldTransform);
          modelUniform.modelColor = dmodel.color;
          [renderEncoder setVertexBytes:&modelUniform length:sizeof(modelUniform) atIndex:1];
          [renderEncoder setFragmentBytes:&modelUniform length:sizeof(modelUniform) atIndex:1];
        }
        if (boundPart != part)
        {
          [renderEncoder setVertexBuffer:[part vertexBufferForPage:pageIndex_] offset:0 atIndex:0];
          [part bindJointMatrices:renderEncoder page:pageIndex_];
          bindTexture(TextureIndexColor, part.texture);
          bindTexture(2, part.normalTexture);
          bindTexture(3, part.roughnessTexture);
          bindTexture(4, part.occlusionTexture);
          bindTexture(8, part.emissiveTexture);
          boundPart = part;
        }
        auto issue = [&]
        {
          if (world && indirectWorldInstances_)
          {
            // CPU and compute paths share the same argument layout. Never
            // read or overwrite a GPU-selected count on the host.
            auto      &page  = indirectArgs_[pageIndex_];
            const auto index = instanceReuse_.indirectDraws;
            using Args       = MTLDrawIndexedPrimitivesIndirectArguments;
            if (!instanceReuse_.gpuCulling)
            {
              auto args   = static_cast<Args *>(page.buffer().contents);
              args[index] = {uint32_t(part.indexCount), uint32_t(dmodel.instanceCount), 0, 0, 0};
            }
            [renderEncoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                       indexType:part.indexType
                                     indexBuffer:part.indexBuffer
                               indexBufferOffset:0
                                  indirectBuffer:page.buffer()
                            indirectBufferOffset:index * sizeof(Args)];
            ++instanceReuse_.indirectDraws;
          }
          else
            [renderEncoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                      indexCount:part.indexCount
                                       indexType:part.indexType
                                     indexBuffer:positionIndices ? positionIndices : part.indexBuffer
                               indexBufferOffset:0
                                   instanceCount:instanced ? dmodel.instanceCount : 1];
          ++modelDrawCalls_;
        };
        issue();
        // Inverted hull after skinning. Mixed instance parity is handled in the fragment shader.
        if (!blend && !mirror && !background && outline.w > 0)
        {
          material.outline = outline;
          bindPipeline(outlinePipeline_[instanced], MTLCullModeNone);
          bindMaterial(material);
          issue();
        }
        if (!part.unlit && uniform->punctualCount && !lightStats_.used)
          lightStats_.used =
              modelLighting_.gridEnabled ? grid_.selectedCount() : uniform->punctualCount;
      };
      size_t                   usedInstances = instanceUsed_;
      // Scalar draws still need the camera frustum when batches use compute.
      const alloy3d::Frustum3D frustum(*camera);
      auto                    &visible = visibleInstances_;
      transparentParts_.clear();
      for (const auto &dmodel : drawModelList_)
      {
        if (!dmodel.visibility.visible || dmodel.visibility.background != background ||
            (mirror ? !dmodel.visibility.reflectInPlane : dmodel.visibility.occluded))
          continue;
        if (instanceReuse_.gpuCulling && dmodel.instanceCount)
        {
          if (phase != ScenePhase::Transparent)
          {
            // Both levels use the same placement prefix, even for zero-count draws.
            DrawModel3D selected(dmodel, 0, dmodel.instanceCount);
            dmodel.visitWorldParts(
                [&](ModelPart *part, simd_float3)
                {
                  const auto offset = instanceCuller_->output(instanceReuse_.indirectDraws);
                  [renderEncoder setVertexBuffer:visibleIDs_[pageIndex_].buffer()
                                          offset:offset * sizeof(uint32_t)
                                         atIndex:BufferIndexVisibleIDs];
                  drawPart(selected, part, false, true);
                  return true;
                });
          }
          continue;
        }
        for (ModelPart *part in dmodel.model.parts)
        {
          bool blend = part.alphaMode == 2 || (dmodel.instanceCount == 0 && dmodel.color.w < 1);
          if (((phase == ScenePhase::Opaque || mirror) && blend) ||
              (phase == ScenePhase::Transparent && !blend))
            continue;
          if (frustumCulling_ || (mirror && dmodel.instanceCount))
          {
            const auto bounds = WindBounds(part.renderBounds, dmodel.wind);
            if (dmodel.instanceCount)
            {
              if (instanceReuse_.worldSpace)
              {
                const auto offset = instanceReuse_.visibleIDs;
                auto      &page   = visibleIDs_[pageIndex_];
                uint32_t  *ids;
                {
                  SimpleGuard guard(modelLock_);
                  ids = page.append(device_, offset, dmodel.instanceCount);
                }
                size_t count = 0;
                for (size_t i = 0; i < dmodel.instanceCount; ++i)
                {
                  const auto index = dmodel.instanceOffset + i;
                  if (frustum.intersects(bounds, instanceTransforms_[index]))
                    ids[count++] = static_cast<uint32_t>(index);
                }
                if (count)
                {
                  [renderEncoder setVertexBuffer:page.buffer()
                                          offset:offset * sizeof(uint32_t)
                                         atIndex:BufferIndexVisibleIDs];
                  instanceReuse_.visibleIDs += count;
                  // IDs are absolute indices into the shared page, not batch-relative.
                  DrawModel3D selected(dmodel, 0, count);
                  drawPart(selected, part, false, true);
                }
                continue;
              }
              visible.clear();
              for (size_t i = 0; i < dmodel.instanceCount; ++i)
              {
                if (!frustumCulling_ || frustum.intersects(bounds, instanceTransforms_[dmodel.instanceOffset + i]))
                  visible.push_back(dmodel.instanceOffset + i);
              }
              if (visible.empty())
                continue;
              if (mirror || deferInstanceUniforms_ || visible.size() != dmodel.instanceCount)
              {
                SimpleGuard guard(modelLock_);
                auto        target =
                    instanceBuffers_[pageIndex_].append(device_, usedInstances, visible.size());
                if (mirror || deferInstanceUniforms_)
                {
                  for (size_t i = 0; i < visible.size(); ++i)
                  {
                    const size_t index = visible[i];
                    WriteInstance(target[i], modelInstances_[index],
                                  simd_mul(mdlview, instanceTransforms_[index]));
                  }
                }
                else
                {
                  auto original = static_cast<const ModelInstanceUniforms *>(
                      instanceBuffers_[pageIndex_].buffer().contents);
                  for (size_t i = 0; i < visible.size(); ++i)
                    target[i] = original[visible[i]];
                }
                DrawModel3D culled(dmodel, usedInstances, visible.size());
                usedInstances += visible.size();
                drawPart(culled, part, false);
                continue;
              }
            }
            else if (!frustum.intersects(bounds, placement(dmodel)))
              continue;
          }
          if (!blend)
            drawPart(dmodel, part, false);
          else
          {
            auto modelView = simd_mul(mdlview, placement(dmodel));
            auto  clip  = simd_mul(uniform->perspectiveTransform,
                                   simd_mul(modelView, simd_make_float4(part.sortCenter, 1)));
            float depth = clip.w != 0 ? clip.z / clip.w : 0;
            if (!std::isfinite(depth))
              depth = 0;
            transparentParts_.push_back({&dmodel, part, depth, transparentParts_.size()});
          }
        }
      }
      // Deterministic ties retain submission order without stable_sort's temporary allocation.
      std::sort(transparentParts_.begin(),
                transparentParts_.end(),
                [](const auto &a, const auto &b)
                { return a.depth == b.depth ? a.order < b.order : a.depth > b.depth; });
      instanceUsed_ = usedInstances;
      for (size_t first = 0; first < transparentParts_.size();)
      {
        const auto &part = transparentParts_[first];
        size_t      end  = first + 1;
        if (transparentBatching_)
          while (end < transparentParts_.size() && transparentParts_[end].part == part.part &&
                 part.draw->sameStyle(*transparentParts_[end].draw))
            ++end;
        if (end - first > 1)
        {
          // Singletons use drawPart's scalar uniforms. Pack only actual runs,
          // keeping prior passes and earlier runs on this page intact.
          const size_t count = end - first;
          DrawModel3D batch(*part.draw, instanceUsed_, count);
          {
            SimpleGuard guard(modelLock_);
            auto instances = instanceBuffers_[pageIndex_].append(device_, instanceUsed_, count);
            for (size_t i = 0; i < count; ++i)
            {
              const auto &source = *transparentParts_[first + i].draw;
              auto model = BuildModelMatrix(source.position, source.rotation, source.scale);
              WriteInstance(instances[i], source, simd_mul(mdlview, model));
            }
            instanceUsed_ += count;
          }
          drawPart(batch, part.part, true);
        }
        else
          drawPart(*part.draw, part.part, true);
        first = end;
      }
      transparentParts_.clear();
      if (phase != ScenePhase::Opaque && !mirror && !background)
      {
        drawModelList_.clear();
        instanceHistory_.finish(modelInstances_);
      }
    }

    [renderEncoder setDepthStencilState:depthStates[0]];
    if (phase != ScenePhase::Opaque && !mirror && !background && !drawTextList_.empty())
    {
      if (drawTextList_.size() > device_.maxBufferLength / sizeof(VertexData3D) / 4)
        throw std::length_error("Alloy3D 3D text exceeds device capacity");
      textVertices_[pageIndex_].append(device_, 0, drawTextList_.size() * 4);
      auto               textVtx  = textVertices_[pageIndex_].buffer();
      __block NSUInteger vtxCount = 0;
      for (const auto &dtext : drawTextList_)
      {
        auto *vtx3d = (VertexData3D *)textVtx.contents + vtxCount;
        auto  col16 = vcvt_f16_f32(dtext.color);

        vtx3d[0].position = dtext.pos[0];
        vtx3d[0].normal   = simd_make_float3(0.0f, 0.0f, 0.0f);
        vtx3d[0].texcoord = simd_make_float2(1.0f, 1.0f);
        vtx3d[0].color    = col16;
        vtx3d[1].position = dtext.pos[1];
        vtx3d[1].normal   = simd_make_float3(0.0f, 0.0f, 0.0f);
        vtx3d[1].texcoord = simd_make_float2(0.0f, 1.0f);
        vtx3d[1].color    = col16;
        vtx3d[2].position = dtext.pos[2];
        vtx3d[2].normal   = simd_make_float3(0.0f, 0.0f, 0.0f);
        vtx3d[2].texcoord = simd_make_float2(1.0f, 0.0f);
        vtx3d[2].color    = col16;
        vtx3d[3].position = dtext.pos[3];
        vtx3d[3].normal   = simd_make_float3(0.0f, 0.0f, 0.0f);
        vtx3d[3].texcoord = simd_make_float2(0.0f, 0.0f);
        vtx3d[3].color    = col16;
        vtxCount += 4;
      }

      [renderEncoder setCullMode:MTLCullModeNone];
      [renderEncoder setRenderPipelineState:pipelineStateText_];
      [renderEncoder setVertexBuffer:textVtx offset:0 atIndex:0];
      [renderEncoder setVertexBuffer:uniformBuff offset:0 atIndex:1];
      [renderEncoder setFragmentBuffer:uniformBuff offset:0 atIndex:1];

      vtxCount = 0;
      for (const auto &dtext : drawTextList_)
      {
        [renderEncoder setFragmentTexture:dtext.texture.get().object atIndex:TextureIndexColor];
        [renderEncoder drawPrimitives:MTLPrimitiveTypeTriangleStrip
                          vertexStart:vtxCount
                          vertexCount:4];
        vtxCount += 4;
      }
      drawTextList_.clear();
    }
  }

  [renderEncoder popDebugGroup];
  if (phase == ScenePhase::Opaque || mirror || background)
    return;
  sceneColor_ = sceneDepth_ = nil;

  lastLightStats_    = lightStats_;
  shadowReady_       = false;
  instancesPrepared_ = false;
  pageIndex_         = (pageIndex_ + 1) % 3;
}

// No GPU submission: keep the current page available for the next update.
- (void)discardFrame
{
  // Depth and compute prepasses may be in flight even if color encoding failed.
  pointCache_.clear();
  directionalCache_.invalidate();
  staticCache_.invalidate();
  if (shadowReady_ || reflected_ || backgroundRendered_ || lightStats_.updatedShadowFaces ||
      instanceReuse_.gpuCulling)
    pageIndex_ = (pageIndex_ + 1) % 3;
  shadowReady_       = false;
  instancesPrepared_ = false;
  nbPrimitives_      = 0;
  nbPlanes_          = 0;
  drawTextList_.clear();
  drawModelList_.clear();
  modelInstances_.clear();
  instanceHistory_.previous.clear();
}

// Called after the host acquires a free frame slot, before adding any draws.
- (void)beginFrame
{
  dynamicShadowModel_ = nil;
  instanceReuse_ = {};
  lights_.clear();
  lightsPrepared_     = false;
  lightStats_         = {};
  backgroundRendered_ = false;
  reflected_ = false;
  sceneColor_ = sceneDepth_ = nil;
  shadowDrawCalls_          = 0;
  if (!shadowSettings_.enabled ||
      (pageIndex_ != 0 && shadowSettings_.mode == alloy3d::DirectionalShadowMode3D::CachedWorldSpace))
  {
    [shadowMaps_[pageIndex_] release];
    shadowMaps_[pageIndex_] = nil;
  }
  if (releasePending_[pageIndex_] && nbPrimitives_ == 0 && nbPlanes_ == 0)
  {
    vertices_[pageIndex_].releaseUnused();
    verticesPlane_[pageIndex_].releaseUnused();
    textVertices_[pageIndex_].releaseUnused();
    instanceBuffers_[pageIndex_].releaseUnused();
    visibleIDs_[pageIndex_].releaseUnused();
    indirectArgs_[pageIndex_].releaseUnused();
    if (instanceCuller_)
      instanceCuller_->release(pageIndex_);
    instanceHistory_.previous.clear();
    lightBuffers_[pageIndex_].releaseUnused();
    reflectedLights_[pageIndex_].releaseUnused();
    reflection_[pageIndex_].clear();
    releasePending_[pageIndex_] = false;
  }
}

- (void)setTextBitmapLimit:(NSUInteger)bitmapBytes textureLimit:(NSUInteger)textureBytes
{
  [fontRender_ setCacheLimit:bitmapBytes];
  [textTextureCache_ setLimit:textureBytes];
}

- (void)releaseUnusedMemory
{
  if (drawTextList_.empty())
    std::vector<DrawText3D>{}.swap(drawTextList_);
  if (drawModelList_.empty())
    std::vector<DrawModel3D>{}.swap(drawModelList_);
  if (transparentParts_.empty())
    std::vector<TransparentPart>{}.swap(transparentParts_);
  if (modelInstances_.empty())
  {
    std::vector<alloy3d::ModelInstance>{}.swap(modelInstances_);
    instanceHistory_ = {};
    std::vector<simd_float4x4>{}.swap(instanceTransforms_);
    std::vector<size_t>{}.swap(visibleInstances_);
  }
  if (lights_.empty())
  {
    std::vector<PunctualUniforms>{}.swap(lights_);
    std::vector<float>{}.swap(lightWeights_);
  }
  grid_.clear();
  pointCache_.clear();
  directionalCache_.clear();
  [self releaseStaticShadow];
  [fontRender_ clearRenderCache];
  [textTextureCache_ removeAllObjects];
  for (auto &pending : releasePending_)
    pending = true;
}

- (alloy3d::RenderMemoryStats)memoryStats
{
  alloy3d::RenderMemoryStats stats;
  for (NSUInteger page = 0; page < 3; ++page)
  {
    stats.vertexBufferBytes +=
        vertices_[page].bytes() + verticesPlane_[page].bytes() + textVertices_[page].bytes();
    if (instanceCuller_)
      stats.instanceBufferBytes += instanceCuller_->bytes(page);
    stats.instanceBufferBytes += instanceBuffers_[page].bytes() + visibleIDs_[page].bytes() +
                                 indirectArgs_[page].bytes();
    stats.lightBufferBytes += lightBuffers_[page].bytes() + reflectedLights_[page].bytes();
    stats.planarReflectionBytes += reflection_[page].bytes();
    stats.releasePending |= releasePending_[page];
    if (shadowMaps_[page])
    {
      stats.shadowMapBytes += shadowMaps_[page].width * shadowMaps_[page].height * sizeof(float);
      stats.releasePending |=
          !shadowSettings_.enabled || shadowMaps_[page].width != shadowSettings_.resolution ||
          (page != 0 && shadowSettings_.mode == alloy3d::DirectionalShadowMode3D::CachedWorldSpace);
    }
  }
  stats.lightBufferBytes += grid_.buffer().length;
  stats.shadowMapBytes += staticDepth_.width * staticDepth_.height * sizeof(float);
  auto point = pointCache_.texture();
  stats.shadowMapBytes += point.width * point.height * point.arrayLength * sizeof(float);
  stats.shadowMapBytes += shadowFallback_ ? sizeof(float) : 0;
  stats.textBitmapCacheBytes  = [fontRender_ cacheBytes];
  stats.textTextureCacheBytes = [textTextureCache_ bytes];
  stats.textCacheEntries      = [fontRender_ cacheCount] + [textTextureCache_ count];
  return stats;
}

@end
