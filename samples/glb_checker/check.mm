#include "scene.h"
#include "flicker.h"
#include <algorithm>
#include <charconv>
#include <exception>
#include <vector>

namespace checker
{
static int fail(NSString *message, int code = 1)
{
  fprintf(stderr, "%s\n", message.UTF8String);
  return code;
}

static bool savePNG(id<MTLTexture> color, NSString *path)
{
  const NSUInteger w = color.width, h = color.height;
  auto             bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr
                                                                    pixelsWide:w
                                                                    pixelsHigh:h
                                                                 bitsPerSample:8
                                                               samplesPerPixel:4
                                                                      hasAlpha:YES
                                                                      isPlanar:NO
                                                                colorSpaceName:NSDeviceRGBColorSpace
                                                                   bytesPerRow:w * 4
                                                                  bitsPerPixel:32];
  if (!bitmap)
    return false;
  [color getBytes:bitmap.bitmapData
      bytesPerRow:w * 4
       fromRegion:MTLRegionMake2D(0, 0, w, h)
      mipmapLevel:0];
  // Match the opaque window, including the background behind BLEND surfaces.
  for (NSUInteger i = 3; i < w * h * 4; i += 4)
    bitmap.bitmapData[i] = 255;
  NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  return [png writeToFile:path options:NSDataWritingWithoutOverwriting error:nil];
}

static bool number(NSString *arg, int &value)
{
  std::string_view text = arg.UTF8String;
  auto             end  = text.data() + text.size();
  auto             r    = std::from_chars(text.data(), end, value);
  return r.ec == std::errc{} && r.ptr == end && value >= 0;
}

static bool point(NSString *arg, simd_float3 &out)
{
  auto parts = [arg componentsSeparatedByString:@","];
  if (parts.count != 3)
    return false;
  for (int i = 0; i < 3; ++i)
  {
    char     *end  = nullptr;
    NSString *part = parts[i];
    float     v    = strtof(part.UTF8String, &end);
    if (!part.length || *end || !std::isfinite(v))
      return false;
    out[i] = v;
  }
  return true;
}

int check(NSArray<NSString *> *args)
try
{
  NSString *usage =
      @"Usage: alloy3d_glb_checker [model.glb]\n"
       "       alloy3d_glb_checker --check model.glb [--png new.png] [--frames 1..10000]\n"
       "          [--clip index] [--time seconds] [--view angle|front|side|back|top]\n"
       "          [--mode lit|base|normal|uv|wire] [--zoom 0.1..100] [--ortho] [--shadows] "
       "[--detail] [--no-normal-map]\n"
       "          [--near-mm distance] [--flicker] [--strict]\n"
       "          [--highlight-overlap group [--overlap-hit index] [--overlap-xray]]\n"
       "          [--lighting standard|glb|both|studio] [--lights all|none|N] [--link-emitters] "
       "[--ambient 0..1]\n"
       "          [--hdr] [--exposure 0..16] [--eye x,y,z --target x,y,z] [--size WxH]\n"
       "          [--also-view x,y,z tx,ty,tz new.png]...\n"
       "          [--game-lights | --open-world] [--lights-per-cell 1..32] [--cell-size metres] "
       "[--default-range "
       "metres]\n"
       "          [--point-shadows 0..4] [--point-shadow-size 64..1024] [--no-shadow-cache]";
  if ([args[1] isEqual:@"--help"])
  {
    puts(usage.UTF8String);
    return 0;
  }
  if (args.count < 3 || ![args[1] isEqual:@"--check"])
    return fail(usage, 2);
  struct ExtraView
  {
    simd_float3 eye, target;
    NSString   *path;
  };
  std::vector<ExtraView> extra;
  Scene                  scene{};
  NSString              *png = nil, *viewName = @"angle", *mode = @"lit";
  int                    frames = 30, clip = 0, overlap = -1, hit = -1;
  bool      explicitView = false, flicker = false, strict = false, nearSpecified = false;
  float     time = 0, zoom = 1;
  NSString *lighting     = nil;
  bool      linkEmitters = false, game = false, overrideGrid = false;
  auto      settings = alloy3d::ModelLighting3D::Game();
  int       limit = -1, width = 1024, height = 1024;
  bool      hasEye = false, hasTarget = false, hasAmbient = false;
  for (NSUInteger i = 3; i < args.count; ++i)
  {
    auto flag = args[i];
    if ([flag isEqual:@"--strict"])
      strict = true;
    else if ([flag isEqual:@"--flicker"])
      flicker = true;
    else if ([flag isEqual:@"--open-world"])
    {
      const auto preset             = alloy3d::ModelLighting3D::OpenWorld();
      game                          = true;
      settings.lightCullDistance    = preset.lightCullDistance;
      settings.lightFadeWidth       = preset.lightFadeWidth;
      settings.shadowCasterDistance = preset.shadowCasterDistance;
    }
    else if ([flag isEqual:@"--game-lights"])
      game = true;
    else if ([flag isEqual:@"--no-shadow-cache"])
    {
      settings.cachePointShadows = false;
      overrideGrid               = true;
    }
    else if ([flag isEqual:@"--overlap-xray"])
      scene.highlight.xray = true;
    else if ([flag isEqual:@"--link-emitters"])
      linkEmitters = true;
    else if ([flag isEqual:@"--hdr"])
      scene.hdr = true;
    else if ([flag isEqual:@"--ortho"])
      scene.ortho = true;
    else if ([flag isEqual:@"--shadows"])
      scene.shadows = true;
    else if ([flag isEqual:@"--detail"])
      scene.detail = true;
    else if ([flag isEqual:@"--no-normal-map"])
      scene.normalMap = false;
    else
    {
      if (++i == args.count)
        return fail(usage, 2);
      auto value = args[i];
      if ([flag isEqual:@"--png"] && [value.pathExtension.lowercaseString isEqual:@"png"])
        png = value;
      else if ([flag isEqual:@"--also-view"])
      {
        ExtraView v{};
        if (i + 2 >= args.count || !point(value, v.eye) || !point(args[i + 1], v.target) ||
            !(simd_length(simd_cross(v.target - v.eye, simd_make_float3(0, 1, 0))) > 1e-6f))
          return fail(usage, 2);
        i += 2;
        v.path = args[i];
        if (![v.path.pathExtension.lowercaseString isEqual:@"png"])
          return fail(usage, 2);
        extra.push_back(v);
      }
      else if ([flag isEqual:@"--near-mm"])
      {
        char *end = nullptr;
        double v = strtod(value.UTF8String, &end);
        if (!value.length || *end || !std::isfinite(v) || (v != 0 && (v <= .01 || v > 10)))
          return fail(usage, 2);
        nearSpecified = true;
        scene.nearMM  = v;
      }
      else if ([flag isEqual:@"--mode"])
        mode = value;
      else if ([flag isEqual:@"--view"])
      {
        viewName = value;
        explicitView = true;
      }
      else if ([flag isEqual:@"--highlight-overlap"] || [flag isEqual:@"--overlap-hit"])
      {
        if (!number(value, [flag isEqual:@"--highlight-overlap"] ? overlap : hit))
          return fail(usage, 2);
      }
      else if ([flag isEqual:@"--size"])
      {
        auto dims = [value componentsSeparatedByString:@"x"];
        if (dims.count != 2 || !number(dims[0], width) || !number(dims[1], height) || width < 64 ||
            height < 64 || width > 4096 || height > 4096)
          return fail(usage, 2);
      }
      else if ([flag isEqual:@"--lights-per-cell"] || [flag isEqual:@"--point-shadows"] ||
               [flag isEqual:@"--point-shadow-size"])
      {
        int v = 0;
        if (!number(value, v))
          return fail(usage, 2);
        if ([flag isEqual:@"--lights-per-cell"] && v >= 1 && v <= 32)
          settings.lightsPerCell = v;
        else if ([flag isEqual:@"--point-shadows"] && v <= 4)
          settings.pointShadowCount = v;
        else if ([flag isEqual:@"--point-shadow-size"] && v >= 64 && v <= 1024)
          settings.shadowResolution = v;
        else
          return fail(usage, 2);
        overrideGrid = true;
      }
      else if ([flag isEqual:@"--cell-size"] || [flag isEqual:@"--default-range"])
      {
        char *end = nullptr;
        float v   = strtof(value.UTF8String, &end);
        if (!value.length || *end || !std::isfinite(v))
          return fail(usage, 2);
        if ([flag isEqual:@"--cell-size"] && v >= .25f)
          settings.cellSize = v;
        else if ([flag isEqual:@"--default-range"] && v >= .01f)
          settings.defaultRange = v;
        else
          return fail(usage, 2);
        overrideGrid = true;
      }
      else if ([flag isEqual:@"--lighting"])
        lighting = value;
      else if ([flag isEqual:@"--lights"])
      {
        if ([value isEqual:@"all"])
          limit = -1;
        else if ([value isEqual:@"none"])
          limit = 0;
        else if (!number(value, limit))
          return fail(usage, 2);
      }
      else if ([flag isEqual:@"--eye"] || [flag isEqual:@"--target"])
      {
        bool eye = [flag isEqual:@"--eye"];
        if (!point(value, eye ? scene.eye : scene.targetPoint))
          return fail(usage, 2);
        (eye ? hasEye : hasTarget) = true;
      }
      else if ([flag isEqual:@"--time"] || [flag isEqual:@"--zoom"] ||
               [flag isEqual:@"--exposure"] || [flag isEqual:@"--ambient"])
      {
        char *end = nullptr;
        float v   = strtof(value.UTF8String, &end);
        if (!value.length || *end || !std::isfinite(v) || v < 0)
          return fail(usage, 2);
        if ([flag isEqual:@"--time"])
          time = v;
        else if ([flag isEqual:@"--ambient"] && v <= 1)
        {
          scene.ambient = v;
          hasAmbient    = true;
        }
        else if ([flag isEqual:@"--exposure"] && v <= 16)
        {
          scene.exposure = v;
          scene.hdr      = true;
        }
        else if ([flag isEqual:@"--zoom"] && v >= .1f && v <= 100)
          zoom = v;
        else
          return fail(usage, 2);
      }
      else if ([flag isEqual:@"--frames"])
      {
        if (!number(value, frames) || frames < 1 || frames > 10000)
          return fail(usage, 2);
      }
      else if ([flag isEqual:@"--clip"])
      {
        if (!number(value, clip))
          return fail(usage, 2);
      }
      else
        return fail(usage, 2);
    }
  }
  if (strict)
  {
    flicker = true;
    if (!nearSpecified)
      scene.nearMM = 2;
    if (!scene.nearMM)
      return fail(usage, 2);
  }
  if ((overlap < 0 && (hit >= 0 || scene.highlight.xray)) || (overlap >= 0 && flicker))
    return fail(usage, 2);
  auto index = [@[ @"lit", @"base", @"normal", @"uv", @"wire" ] indexOfObject:mode];
  if (index == NSNotFound)
    return fail(usage, 2);
  auto direction = [@[ @"angle", @"front", @"side", @"back", @"top" ] indexOfObject:viewName];
  if (direction == NSNotFound)
    return fail(usage, 2);
  scene.viewpoint(direction);

  if (!lighting)
    lighting = game ? @"both" : @"standard";
  auto preset = [@[ @"standard", @"glb", @"both", @"studio" ] indexOfObject:lighting];
  if (preset == NSNotFound)
    return fail(usage, 2);
  scene.preset = Lighting(preset);
  if (scene.studio())
  {
    if (game || hasAmbient)
      return fail(@"studio は固定の環境光を使うため --ambient、--game-lights、--open-world "
                  @"は併用できません。",
                  2);
    scene.hdr     = true;
    scene.ambient = 0;
  }
  if ((overrideGrid && !game) || (game && !scene.glbLights()))
    return fail(usage, 2);
  if (game)
  {
    scene.lighting = settings;
    scene.hdr      = true;
  }
  scene.fixedCamera   = hasEye && hasTarget;
  if (hasEye != hasTarget || (!scene.standardLight() && scene.shadows) ||
      (scene.fixedCamera && (scene.ortho || direction || zoom != 1 ||
                             !(simd_length(simd_cross(scene.targetPoint - scene.eye,
                                                      simd_make_float3(0, 1, 0))) > 1e-6f))))
    return fail(usage, 2);
  if (!extra.empty())
  {
    if (!scene.fixedCamera || !png || overlap >= 0)
      return fail(usage, 2);
    auto paths = [NSMutableSet setWithObject:png.stringByStandardizingPath];
    for (const auto &v : extra)
    {
      if ([paths containsObject:v.path.stringByStandardizingPath])
        return fail(usage, 2);
      [paths addObject:v.path.stringByStandardizingPath];
    }
  }
  if (!scene.standardLight() && !hasAmbient)
    scene.ambient = 0;

  auto device = MTLCreateSystemDefaultDevice();
  if (!device)
    return fail(@"Metal device unavailable", 77);
  auto view = [[MTKView alloc] initWithFrame:NSMakeRect(0, 0, width, height) device:device];
  if (auto error = scene.initialize(view))
    return fail(error);
  if (auto error = scene.load([NSURL fileURLWithPath:args[2]].path, clip, time))
    return fail(error);
  if (overlap >= 0)
  {
    if (auto error = scene.focusOverlap(overlap, hit, !explicitView))
      return fail(error, 2);
    if (!explicitView)
      viewName = @"overlap";
  }
  scene.zoom *= zoom;
  const auto lights = [scene.model lights];
  if (limit >= 0 && size_t(limit) > lights.size())
    return fail(@"指定した灯数がモデルの光源数を超えています。", 2);
  auto unsupported = [NSMutableArray array];
  auto hasType     = [&](alloy3d::PunctualType3D type)
  {
    return std::any_of(lights.begin(), lights.end(), [&](const auto &l) { return l.type == type; });
  };
  if (hasType(alloy3d::PunctualType3D::Spot))
    [unsupported addObject:@"spot_shadows"];
  if (hasType(alloy3d::PunctualType3D::Directional))
    [unsupported addObject:@"glb_directional_shadows"];
  size_t enabled = 0;
  for (size_t i = 0; i < lights.size(); ++i)
  {
    if (limit >= 0 && i >= size_t(limit))
      [scene.model setLightMultiplier:0 atIndex:i];
    else if (lights[i].intensity > 0)
      ++enabled;
  }
  if (linkEmitters)
  {
    auto links = [scene.model lightSwitches];
    for (size_t i = 0; i < links.size(); ++i)
      if (links[i].resolved)
        [scene.model setLightSwitch:i enabled:limit < 0 || links[i].lightIndex < limit];
  }
  if (auto error = scene.setMode(Mode(index)))
    return fail(error);
  auto desc        = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:view.colorPixelFormat
                                                                        width:width
                                                                       height:height
                                                                    mipmapped:NO];
  desc.usage       = MTLTextureUsageRenderTarget;
  desc.storageMode = MTLStorageModeShared;
  auto color       = [device newTextureWithDescriptor:desc];
  desc.pixelFormat = view.depthStencilPixelFormat;
  desc.storageMode = MTLStorageModePrivate;
  auto depth       = [device newTextureWithDescriptor:desc];
  if (!color || !depth)
    return fail(@"Metal render target allocation failed");
  auto pass                            = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture     = color;
  pass.colorAttachments[0].loadAction  = MTLLoadActionClear;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  pass.depthAttachment.texture         = depth;
  pass.depthAttachment.loadAction      = MTLLoadActionClear;
  pass.depthAttachment.clearDepth      = 1;
  pass.stencilAttachment.texture       = depth;
  pass.stencilAttachment.loadAction    = MTLLoadActionClear;
  // Keep the scene, pose, pipelines and render targets alive for every camera.
  // Geometry diagnostics and the optional flicker probe belong to the first view.
  auto reports = [NSMutableArray<NSMutableDictionary *> array];
  auto capture = [&](NSString *output, bool primary) -> int
  {
    std::vector<double>   cpu, gpu;
    alloy3d::LightStats3D initial{};
    size_t                measuredFaces = 0, measuredCells = 0;
    for (int frame = -3; frame < frames; ++frame)
    {
      @autoreleasepool
      {
        auto   start    = Clock::now();
        auto   commands = scene.encode(pass);
        double ms       = elapsed(start);
        if (!commands)
          return fail(@"Metal encoding failed");
        [commands commit];
        [commands waitUntilCompleted];
        if (commands.status != MTLCommandBufferStatusCompleted)
          return fail(commands.error.localizedDescription ?: @"Metal command failed");
        auto lightStats = [scene.draw lightStats];
        if (frame == -3)
          initial = lightStats;
        if (frame >= 0)
        {
          measuredFaces += lightStats.updatedShadowFaces;
          measuredCells += lightStats.updatedCells;
          cpu.push_back(ms);
          double duration = (commands.GPUEndTime - commands.GPUStartTime) * 1000;
          if (duration > 0)
            gpu.push_back(duration);
        }
      }
    }
    if (output && !savePNG(color, output))
      return fail(@"PNG を保存できません。未使用のファイル名と保存先を確認してください。");
    auto summary = [](std::vector<double> &v)
    {
      std::sort(v.begin(), v.end());
      return v.empty()
                 ? @{}
                 : @{@"p50" : @(v[(v.size() - 1) / 2]), @"p95" : @(v[(95 * v.size() - 1) / 100])};
    };
    NSMutableDictionary *report = [scene.info mutableCopy];
    auto                 span   = scene.bounds.max - scene.bounds.min;
    auto                 stats  = [scene.draw lightStats];
    [report removeObjectForKey:@"light_definitions"];
    if (primary)
      report[@"overlaps"] = scene.overlaps.report(scene.model, overlap);
    if (primary && scene.nearMM)
      report[@"near_faces"] = scene.overlaps.report(scene.model, overlap, true);
    if (overlap >= 0)
      report[@"highlight"] = @{
        @"group" : @(overlap),
        @"hit" : hit < 0 ? NSNull.null : @(hit),
        @"xray" : @(scene.highlight.xray)
      };
    NSMutableArray *switches = [NSMutableArray array];
    for (auto &link : [scene.model lightSwitches])
      [switches addObject:@{
        @"name" : @(link.name.c_str()),
        @"light" : @(link.light.c_str()),
        @"emitter" : @(link.emitter.c_str()),
        @"resolved" : @(link.resolved)
      }];
    if (scene.fixedCamera)
    {
      auto xyz          = [](simd_float3 v) { return @[ @(v.x), @(v.y), @(v.z) ]; };
      report[@"eye"]    = xyz(scene.eye);
      report[@"target"] = xyz(scene.targetPoint);
      viewName          = @"fixed";
    }
    [report addEntriesFromDictionary:@{
      @"lighting" : @{
        @"mode" : lighting,
        @"ibl" : @(scene.studio()),
        @"link_emitters" : @(linkEmitters),
        @"ambient" : @(scene.ambient),
        @"hdr" : @(scene.hdr),
        @"exposure" : @(scene.exposure),
        @"light_instances" : @(lights.size()),
        @"light_definitions" : scene.info[@"light_definitions"],
        @"enabled_lights" : @(enabled),
        @"submitted_lights" : @(stats.submitted),
        @"used_lights" : @(stats.used),
        @"budget_dropped" : @(stats.dropped),
        @"invalid_lights" : @(stats.invalid),
        @"switches" : switches,
        @"grid_enabled" : @(game),
        @"light_cull_distance" : @(settings.lightCullDistance),
        @"light_fade_width" : @(settings.lightFadeWidth),
        @"shadow_caster_distance" : @(settings.shadowCasterDistance),
        @"distance_culled_lights" : @(stats.distanceCulledLights),
        @"fading_lights" : @(stats.fadingLights),
        @"distance_culled_casters" : @(stats.distanceCulledCasters),
        @"lights_per_cell" : @(game ? settings.lightsPerCell : 0),
        @"default_range" : @(game ? settings.defaultRange : 0),
        @"effective_cell_size" : @(stats.effectiveCellSize),
        @"grid_cells" : @(stats.gridCells),
        @"max_lights_in_cell" : @(stats.maxLightsInCell),
        @"saturated_cells" : @(stats.saturatedCells),
        @"initial_updated_cells" : @(initial.updatedCells),
        @"measured_updated_cells" : @(measuredCells),
        @"point_shadow_limit" : @(game ? settings.pointShadowCount : 0),
        @"point_shadow_size" : @(game ? settings.shadowResolution : 0),
        @"shadowed_lights" : @(stats.shadowedLights),
        @"point_shadow_draws" : @(stats.pointShadowDraws),
        @"initial_shadow_faces" : @(initial.updatedShadowFaces),
        @"measured_shadow_faces" : @(measuredFaces),
        @"shadow_cache" : @(game && settings.cachePointShadows),
        @"unsupported" : unsupported
      },
      @"device" : device.name,
      @"resolution" : @[ @(width), @(height) ],
      @"frames" : @(frames),
      @"size_xyz" : @[ @(span.x), @(span.y), @(span.z) ],
      @"clip" : @(clip),
      @"time_s" : @(time),
      @"view" : viewName,
      @"zoom" : @(zoom),
      @"mode" : mode,
      @"orthographic" : @(scene.ortho),
      @"shadows" : @(scene.shadows),
      @"detail" : @(scene.materialDetail()),
      @"normal_map" : @(scene.normalMap),
      @"color_draws" : @(scene.draw.modelDrawCallCount),
      @"shadow_draws" : @(scene.draw.shadowDrawCallCount),
      @"cpu_encode_ms" : summary(cpu),
      @"gpu_ms" : summary(gpu)
    }];
    if (primary && flicker)
    {
      auto result = checkFlicker(scene, pass);
      if (!result)
        return fail(@"ちらつき検査の追加描画に失敗しました。");
      report[@"flicker"] = result;
      if ([result[@"suspect"] boolValue])
        report[@"warnings"] =
            [report[@"warnings"] arrayByAddingObject:@"微小な視点移動でちらつき候補あり"];
    }
    auto failures = [NSMutableArray array];
    if (primary && strict)
    {
      const auto &scan = scene.overlaps;
      if (scan.truncated() || scan.nearStop)
        [failures addObject:@"incomplete"];
      if (!scan.triangles || scan.skipped)
        [failures addObject:@"uninspected"];
      if (scan.pairs)
        [failures addObject:@"overlap"];
      if (scan.nearPairs)
        [failures addObject:@"near_faces"];
      if ([report[@"flicker"][@"suspect"] boolValue])
        [failures addObject:@"flicker"];
      report[@"strict_failures"] = failures;
    }
    [reports addObject:report];
    return 0;
  };
  if (int error = capture(png, true))
    return error;
  for (const auto &v : extra)
  {
    @autoreleasepool
    {
      scene.eye         = v.eye;
      scene.targetPoint = v.target;
      if (int error = capture(v.path, false))
        return error;
    }
  }
  auto report = reports.firstObject;
  if (!extra.empty())
    report[@"additional_views"] = [reports subarrayWithRange:NSMakeRange(1, extra.size())];
  NSData *json =
      [NSJSONSerialization dataWithJSONObject:report
                                      options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                        error:nil];
  if (!json)
    return fail(@"JSON encoding failed");
  fwrite(json.bytes, 1, json.length, stdout);
  puts("");
  return [report[@"strict_failures"] count] ? 4 : 0;
}
catch (const std::exception &error)
{
  return fail(@(error.what()));
}
} // namespace checker
