#include "scene.h"
#include "cgltf.h"
#include <algorithm>
#include <unordered_set>

namespace checker
{
NSString *Scene::initialize(MTKView *view)
{
  queue                        = [view.device newCommandQueue];
  view.colorPixelFormat        = MTLPixelFormatRGBA8Unorm_sRGB;
  view.depthStencilPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
  NSURL *url                   = [NSBundle.mainBundle URLForResource:@"shaders"
                                                       withExtension:@"metallib"
                                                        subdirectory:@"shaders"];
  if (!url || !queue)
    return @"Metal の初期化に失敗しました。アプリ内の shaders.metallib を確認してください。";
  NSError *error   = nil;
  auto     library = [view.device newLibraryWithURL:url error:&error];
  if (!library)
    return error.localizedDescription;
  draw =
      [[Draw3D alloc] initWithMetalKitView:view
                                 shaderlib:library
                               colorFormat:hdr ? MTLPixelFormatRGBA16Float : view.colorPixelFormat];
  if (studio())
  {
    try
    {
      // The softboxes provide dielectric highlights too. Adding Blinn-Phong
      // would leave a hard light boundary on rough, dark materials.
      [draw setImageBasedLight:alloy3d::ImageBasedLight3D{true, "studio.ibl"}];
    }
    catch (const std::exception &e)
    {
      return
          [NSString stringWithFormat:@"スタジオ照明 (studio.ibl) を読み込めません。%s", e.what()];
    }
  }
  if (hdr)
  {
    post = std::make_unique<alloy3d::metal::PostProcess>(view.device,
                                                         library,
                                                         view.colorPixelFormat,
                                                         view.depthStencilPixelFormat,
                                                         view.sampleCount);
    alloy3d::PostProcessing3D settings;
    settings.exposure = exposure;
    post->set(settings);
  }
  return nil;
}

void Scene::viewpoint(NSUInteger index)
{
  constexpr float angles[] = {.55f, 0, float(M_PI_2), float(M_PI), 0};
  if (index >= std::size(angles))
    return;
  yaw   = angles[index];
  pitch = index == 0 ? .25f : index == 4 ? M_PI_2 : 0;
}

NSString *Scene::setMode(Mode value)
{
  if (value == Lit || diagnostic)
  {
    mode = value;
    return nil;
  }
  std::string log;
  diagnostic = [draw createModelShader:R"metal(
float3 alloy3dShade(ModelSurface s, float4 p) {
  if (p.x == 1) return s.baseColor;
  if (p.x == 2) return s.normal * .5 + .5;
  if (p.x == 3) {
    float2 tile = floor(s.texcoord * 16);
    float checker = fract((tile.x + tile.y) * .5);
    return float3(fract(s.texcoord), .25) * (.4 + checker);
  }
  return float3(.16, .72, 1);
}
)metal"
                           diagnostics:log];
  if (!diagnostic)
    return @(log.c_str());
  mode = value;
  return nil;
}

// Inspect the source separately: some attributes never reach the Metal parts.
using Source = std::unique_ptr<cgltf_data, decltype(&cgltf_free)>;
static NSDictionary *inspect(NSString *file, Source &data, NSString **error)
{
  cgltf_options options{};
  options.type       = cgltf_file_type_glb;
  cgltf_data *raw    = nullptr;
  auto        result = cgltf_parse_file(&options, file.fileSystemRepresentation, &raw);
  if (result != cgltf_result_success)
  {
    *error = [NSString
        stringWithFormat:@"GLB を開けません (cgltf %d)。パスとファイル形式を確認してください。",
                         result];
    return nil;
  }
  data.reset(raw);
  for (size_t i = 0; i < data->extensions_required_count; ++i)
    if (std::string_view(data->extensions_required[i]) == "EXT_meshopt_compression")
    {
      *error = @"meshopt 圧縮を解除して GLB を書き出してください。";
      return nil;
    }
  NSUInteger noNormal = 0, noUV = 0, morph = 0, skipped = 0, extraWeights = 0;
  for (size_t i = 0; i < data->meshes_count; ++i)
  {
    const auto &mesh = data->meshes[i];
    for (size_t j = 0; j < mesh.primitives_count; ++j)
    {
      const auto &p         = mesh.primitives[j];
      auto        positions = cgltf_find_accessor(&p, cgltf_attribute_type_position, 0);
      if (p.has_draco_mesh_compression && (!positions || !positions->buffer_view))
      {
        *error = @"Draco 圧縮を解除して GLB を書き出してください。";
        return nil;
      }
      if (p.type != cgltf_primitive_type_triangles)
      {
        ++skipped;
        continue;
      }
      noNormal += !cgltf_find_accessor(&p, cgltf_attribute_type_normal, 0);
      noUV += !cgltf_find_accessor(&p, cgltf_attribute_type_texcoord, 0);
      extraWeights += !!cgltf_find_accessor(&p, cgltf_attribute_type_weights, 1);
      morph += p.targets_count > 0;
    }
  }
  NSMutableArray *warnings = [NSMutableArray array];
  auto            warn     = [&](NSUInteger n, NSString *message)
  {
    if (n)
      [warnings addObject:[NSString stringWithFormat:@"%@ (%lu)", message, n]];
  };
  warn(noNormal, @"法線なし");
  warn(skipped, @"三角形以外は描画対象外");
  warn(extraWeights, @"WEIGHTS_1 は未対応");
  NSUInteger otherUV = 0;
  for (size_t i = 0; i < data->materials_count; ++i)
  {
    const auto &m = data->materials[i];
    for (auto &v : {m.normal_texture,
                    m.occlusion_texture,
                    m.emissive_texture,
                    m.pbr_metallic_roughness.base_color_texture,
                    m.pbr_metallic_roughness.metallic_roughness_texture})
      otherUV += v.texture && (v.has_transform || v.texcoord != 0);
  }
  warn(otherUV, @"UV 変換または TEXCOORD_0 以外を使用");
  return @{
    @"light_definitions" : @(data->lights_count),
    @"meshes" : @(data->meshes_count),
    @"materials" : @(data->materials_count),
    @"skins" : @(data->skins_count),
    @"images" : @(data->images_count),
    @"primitives_without_uv0" : @(noUV),
    @"primitives_with_morph_targets" : @(morph),
    @"warnings" : warnings
  };
}

static bool validBounds(MetalModel *model, alloy3d::Bounds3D &b)
{
  return [model getBounds:&b] && b.isValid() && std::isfinite(simd_length(b.max - b.min));
}

NSString *Scene::load(NSString *file, NSUInteger clip, float time, bool reload)
{
  NSString     *error  = nil;
  Source        data(nullptr, cgltf_free);
  NSDictionary *source = inspect(file, data, &error);
  if (!source)
    return error;
  auto   start  = Clock::now();
  auto   next   = [[MetalModel alloc] initWithFile:file device:queue.device];
  double loadMs = elapsed(start);
  if (!next.loaded)
    return @"Alloy3D で読み込めません。GLB のデータと描画可能な三角形を確認してください。";
  if (reload && clip >= next.animationCount)
    clip = 0;
  if (clip >= std::max<NSUInteger>(1, next.animationCount))
    return @"クリップ番号が範囲外です。";
  if (next.animationCount)
  {
    [next setAnimationIndex:clip];
    [next setAnimationTime:time];
  }
  alloy3d::Bounds3D b;
  if (!validBounds(next, b))
    return @"モデルの表示範囲を取得できません。頂点とインデックスを確認してください。";
  NSUInteger triangles = 0, mask = 0, blend = 0, normalMaps = 0, textures = 0, textureBytes = 0,
             bufferBytes = 0;
  std::unordered_set<void *> seen;
  for (ModelPart *part in next.parts)
  {
    triangles += part.indexCount / 3;
    mask += part.alphaMode == cgltf_alpha_mode_mask;
    blend += part.alphaMode == cgltf_alpha_mode_blend;
    normalMaps += part.normalTexture != nil;
    for (id<MTLResource> r in part.resources)
    {
      if (!seen.insert((__bridge void *)r).second)
        continue;
      if ([r conformsToProtocol:@protocol(MTLTexture)])
      {
        ++textures;
        textureBytes += r.allocatedSize;
      }
      else
        bufferBytes += r.allocatedSize;
    }
  }
  NSMutableArray *clips = [NSMutableArray array];
  for (NSUInteger i = 0; i < next.animationCount; ++i)
    [clips addObject:@{
      @"name" : [next animationNameAtIndex:i] ?: @"",
      @"duration_s" : @([next animationDurationAtIndex:i])
    }];
  auto scanStart = Clock::now();
  overlaps       = scanOverlaps(*data, file, next, triangles, nearMM);
  double scanMs  = elapsed(scanStart);
  overlaps.clip = clip;
  overlaps.time = time;
  if (overlaps.pairs || overlaps.truncated())
    [source[@"warnings"] addObject:overlaps.summary()];
  if (overlaps.nearPairs)
    [source[@"warnings"] addObject:overlaps.summary(true)];
  if (overlaps.skipped)
    [source[@"warnings"]
        addObject:[NSString stringWithFormat:@"面の検査対象外 %zu プリミティブ", overlaps.skipped]];
  highlight.vertices = nil;
  highlight.visible  = false;
  highlight.group = highlight.hit = -1;
  model  = next;
  path   = file;
  bounds = b;
  if (!reload)
  {
    framing = b;
    zoom    = 1;
    pan     = {};
  }
  if (!textures && [source[@"images"] unsignedIntegerValue])
    [source[@"warnings"] addObject:@"画像はありますがテクスチャが読み込まれていません"];
  NSMutableDictionary *stats = [source mutableCopy];
  [stats addEntriesFromDictionary:@{
    @"file" : file.lastPathComponent,
    @"load_ms" : @(loadMs),
    @"overlap_scan_ms" : @(scanMs),
    @"nodes" : @(next.rigCount),
    @"clips" : clips,
    @"triangles" : @(triangles),
    @"parts" : @(next.parts.count),
    @"mask_parts" : @(mask),
    @"blend_parts" : @(blend),
    @"normal_map_parts" : @(normalMaps),
    @"textures" : @(textures),
    @"texture_bytes" : @(textureBytes),
    @"buffer_bytes" : @(bufferBytes)
  }];
  info = stats;
  return nil;
}

bool Scene::fit()
{
  alloy3d::Bounds3D b;
  if (!validBounds(model, b))
    return false;
  bounds = framing = b;
  zoom             = 1;
  pan              = {};
  return true;
}

void Scene::enterRoom(size_t index)
{
  auto          lamps = [model lights];
  simd_float4x4 pose;
  eye = framing.min + (framing.max - framing.min) * .5f;
  if (index < lamps.size() && lamps[index].type != alloy3d::PunctualType3D::Directional &&
      [model rigTransformAtIndex:lamps[index].node transform:&pose])
    eye = pose.columns[3].xyz - simd_make_float3(0, .8f, 0);
  pitch = 0;
}

void Scene::drawLightGuide(simd_float3 pivot)
{
  auto lights = [model lights];
  if (size_t(debugLight) >= lights.size())
    return;
  const auto   &lamp = lights[debugLight];
  simd_float4x4 pose;
  if (![model rigTransformAtIndex:lamp.node transform:&pose])
    return;
  auto  p     = pose.columns[3].xyz - pivot;
  auto  color = simd_make_float4(1.f, .7f, .05f, 1.f);
  float range = lamp.range > 0 ? lamp.range : lighting.gridEnabled ? lighting.defaultRange : 0;
  using Type  = alloy3d::PunctualType3D;
  for (int axis = 0; axis < 3; ++axis)
  {
    simd_float3 delta{};
    delta[axis] = .12f;
    [draw drawLine:p - delta to:p + delta color:color];
  }
  auto ring = [&](simd_float3 center, simd_float3 u, simd_float3 v, bool rays)
  {
    auto prev = center + u;
    for (int i = 1; i <= 48; ++i)
    {
      float angle = float(M_PI) * i / 24;
      auto  point = center + u * cosf(angle) + v * sinf(angle);
      [draw drawLine:prev to:point color:color];
      if (rays && i % 12 == 0)
        [draw drawLine:p to:point color:color];
      prev = point;
    }
  };
  if (lamp.type == Type::Point)
  {
    if (range > 0)
      for (int axis = 0; axis < 3; ++axis)
      {
        simd_float3 u{}, v{};
        u[axis] = v[(axis + 1) % 3] = range;
        ring(p, u, v, false);
      }
  }
  else
  {
    auto d = simd_normalize(-pose.columns[2].xyz);
    if (!std::isfinite(simd_length(d)))
      return;
    float length = lamp.type == Type::Spot && range > 0 ? range : 1.f;
    [draw drawLine:p to:p + d * length color:color];
    if (lamp.type == Type::Spot)
    {
      auto u = simd_normalize(
          simd_cross(d, std::abs(d.y) < .9f ? simd_float3{0, 1, 0} : simd_float3{1, 0, 0}));
      auto  v = simd_cross(d, u);
      float r = length * sinf(lamp.outerCone);
      ring(p + d * (length * cosf(lamp.outerCone)), r * u, r * v, true);
    }
  }
}

id<MTLCommandBuffer> Scene::encode(MTLRenderPassDescriptor *pass, float shift)
{
  auto color                 = pass.colorAttachments[0];
  color.clearColor           = background;
  const float         aspect = float(color.texture.width) / color.texture.height;
  auto                half   = (bounds.max - bounds.min) * .5f;
  auto                center = framing.min + (framing.max - framing.min) * .5f;
  // Keep world-space grid boundaries aligned with a game placement at the origin.
  auto                pivot  = lighting.gridEnabled ? simd_make_float3(0) : center;
  auto                offset = bounds.min + half - pivot;
  const float         radius = std::max(1e-5f, simd_length(framing.max - framing.min) * .5f);
  const float         span   = 1.07f * radius / std::min(1.f, aspect) / zoom;
  const simd_float3   back   = {sinf(yaw) * cosf(pitch), sinf(pitch), cosf(yaw) * cosf(pitch)};
  const simd_float3   right  = {cosf(yaw), 0, -sinf(yaw)};
  const auto          up     = simd_cross(back, right);
  const auto          target = (right * pan.x + up * pan.y) * radius + (center - pivot);
  alloy3d::CameraData camera;
  constexpr float     fov      = .7f;
  float               distance = ortho ? 3 * radius : span / sinf(fov * .5f);
  auto                look     = [&](simd_float3 from, simd_float3 to, simd_float3 vertical)
  {
    if (shift)
    {
      auto axis = from - to;
      auto side = simd_normalize(simd_cross(vertical, axis));
      auto top  = simd_normalize(simd_cross(axis, side));
      // Keep the eye fixed so foreground parallax cannot dominate the test.
      to += shift * simd_length(axis) * (side + .5f * top);
    }
    camera.buildModelView(from, to, vertical);
  };
  if (fixedCamera || firstPerson)
  {
    camera.buildPerspective(fov, aspect, .01f, simd_length(eye - center) + 8 * radius + 1.f);
    look(eye - pivot, (firstPerson ? eye - back : targetPoint) - pivot, simd_make_float3(0, 1, 0));
  }
  else
  {
    if (ortho)
      camera.buildOrthographic(2 * span, aspect, .001f * radius, 10 * radius);
    else
      camera.buildPerspective(fov, aspect, .001f * radius, distance + 8 * radius);
    look(target + back * distance, target, up);
  }

  auto commands = [queue commandBuffer];
  if (!commands)
    return nil;
  [draw beginFrame];
  [draw setModelLighting:lighting];
  const float angle = studio() ? defaultLight : light;
  [draw setLightDirection:simd_make_float3(-sinf(angle), -.8f, -cosf(angle))
                  ambient:ambient
                  diffuse:studio()          ? .55f
                          : standardLight() ? .82f
                                            : 0.f];
  if (glbLights())
    [draw submitModelLights:model
                   position:-pivot
                   rotation:simd_make_float3(0)
                      scale:simd_make_float3(1, 1, 1)];
  alloy3d::DirectionalShadow3D shadow;
  shadow.enabled     = shadows;
  simd_float3 extent = std::max(1e-5f, simd_length(half)) * 1.2f;
  shadow.bounds      = {offset - extent, offset + extent};
  [draw setDirectionalShadow:shadow];
  [draw setModelMaterialDetail:alloy3d::ModelMaterialDetail3D{materialDetail()}];
  [draw setModelNormalMapping:alloy3d::ModelNormalMapping3D{normalMap ? 1.f : 0.f}];
  [draw setModelShader:mode == Lit ? nullptr : diagnostic
            parameters:simd_make_float4(float(mode), 0, 0, 0)];
  [draw drawModel:model
         position:-pivot
         rotation:simd_make_float3(0)
            scale:simd_make_float3(1, 1, 1)
            color:simd_make_float4(1, 1, 1, 1)];
  if (debugLight >= 0)
    drawLightGuide(pivot);
  if (grid)
  {
    float step = powf(10.f, floorf(log10f(radius * .5f)));
    for (int i = -10; i <= 10; ++i)
    {
      float p = step * i, w = step * 10, y = offset.y - half.y;
      auto  grey = simd_make_float4(.14, .17, .21, 1);
      [draw drawLine:simd_make_float3(-w, y, p)
                  to:simd_make_float3(w, y, p)
               color:i ? grey : simd_make_float4(.8, .14, .11, 1)];
      [draw drawLine:simd_make_float3(p, y, -w)
                  to:simd_make_float3(p, y, w)
               color:i ? grey : simd_make_float4(.1, .35, 1, 1)];
    }
  }
  if (box)
  {
    for (int i = 0; i < 8; ++i)
    {
      auto a = half * simd_make_float3(i & 1 ? 1 : -1, i & 2 ? 1 : -1, i & 4 ? 1 : -1);
      for (int axis = 0; axis < 3; ++axis)
        if (!(i & (1 << axis)))
        {
          auto b = a;
          b[axis] *= -1;
          [draw drawLine:a + offset to:b + offset color:simd_make_float4(.1, .8, .6, 1)];
        }
    }
  }
  [draw encodeShadowMap:commands camera:&camera];
  // Both CLI and GUI reuse a page only after its prior GPU work has completed.
  auto scenePass = post ? post->begin(pass, postPage, &camera) : pass;
  auto encoder   = [commands renderCommandEncoderWithDescriptor:scenePass];
  if (!encoder)
  {
    [draw discardFrame];
    return nil;
  }
  [encoder setFrontFacingWinding:MTLWindingCounterClockwise];
  [encoder setCullMode:MTLCullModeBack];
  if (mode == Wire)
    [encoder setTriangleFillMode:MTLTriangleFillModeLines];
  [draw render:encoder camera:&camera];
  if (highlight.visible)
    highlight.encode(encoder, camera, pivot, hdr);
  [encoder endEncoding];
  if (post)
  {
    post->prepare(commands, postPage);
    encoder = [commands renderCommandEncoderWithDescriptor:pass];
    if (!encoder)
      return nil;
    post->encode(encoder, postPage);
    postPage = (postPage + 1) % 3;
    [encoder endEncoding];
  }
  return commands;
}
} // namespace checker
