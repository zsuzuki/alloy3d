#include "scene.h"
#include <algorithm>
#include <charconv>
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

int check(NSArray<NSString *> *args)
{
  NSString *usage =
      @"Usage: alloy3d_glb_checker [model.glb]\n"
       "       alloy3d_glb_checker --check model.glb [--png new.png] [--frames 1..10000]\n"
       "          [--clip index] [--time seconds] [--view angle|front|side|back|top]\n"
       "          [--mode lit|base|normal|uv|wire] [--zoom 0.1..100] [--ortho] [--shadows] "
       "[--detail] [--no-normal-map]";
  if ([args[1] isEqual:@"--help"])
  {
    puts(usage.UTF8String);
    return 0;
  }
  if (args.count < 3 || ![args[1] isEqual:@"--check"])
    return fail(usage, 2);
  Scene     scene{};
  NSString *png = nil, *viewName = @"angle", *mode = @"lit";
  int       frames = 30, clip = 0;
  float     time = 0, zoom = 1;
  for (NSUInteger i = 3; i < args.count; ++i)
  {
    auto flag = args[i];
    if ([flag isEqual:@"--ortho"])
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
      else if ([flag isEqual:@"--mode"])
        mode = value;
      else if ([flag isEqual:@"--view"])
        viewName = value;
      else if ([flag isEqual:@"--time"] || [flag isEqual:@"--zoom"])
      {
        char *end = nullptr;
        float v   = strtof(value.UTF8String, &end);
        if (!value.length || *end || !std::isfinite(v) || v < 0)
          return fail(usage, 2);
        if ([flag isEqual:@"--time"])
          time = v;
        else if (v >= .1f && v <= 100)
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
  auto index = [@[ @"lit", @"base", @"normal", @"uv", @"wire" ] indexOfObject:mode];
  if (index == NSNotFound)
    return fail(usage, 2);
  auto direction = [@[ @"angle", @"front", @"side", @"back", @"top" ] indexOfObject:viewName];
  if (direction == NSNotFound)
    return fail(usage, 2);
  scene.viewpoint(direction);

  auto device = MTLCreateSystemDefaultDevice();
  if (!device)
    return fail(@"Metal device unavailable", 77);
  constexpr int size = 1024;
  auto          view = [[MTKView alloc] initWithFrame:NSMakeRect(0, 0, size, size) device:device];
  if (auto error = scene.initialize(view))
    return fail(error);
  if (auto error = scene.load([NSURL fileURLWithPath:args[2]].path, clip, time))
    return fail(error);
  scene.zoom = zoom;
  if (auto error = scene.setMode(Mode(index)))
    return fail(error);
  auto desc        = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:view.colorPixelFormat
                                                                        width:size
                                                                       height:size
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
  std::vector<double> cpu, gpu;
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
      if (frame >= 0)
      {
        cpu.push_back(ms);
        double duration = (commands.GPUEndTime - commands.GPUStartTime) * 1000;
        if (duration > 0)
          gpu.push_back(duration);
      }
    }
  }
  if (png && !savePNG(color, png))
    return fail(@"PNG を保存できません。未使用のファイル名と保存先を確認してください。");
  auto summary = [](std::vector<double> &v)
  {
    std::sort(v.begin(), v.end());
    return v.empty()
               ? @{}
               : @{@"p50" : @(v[(v.size() - 1) / 2]),
                   @"p95" : @(v[(95 * v.size() - 1) / 100])};
  };
  NSMutableDictionary *report = [scene.info mutableCopy];
  auto                 span   = scene.bounds.max - scene.bounds.min;
  [report addEntriesFromDictionary:@{
    @"device" : device.name,
    @"resolution" : @[ @(size), @(size) ],
    @"frames" : @(frames),
    @"size_xyz" : @[ @(span.x), @(span.y), @(span.z) ],
    @"clip" : @(clip),
    @"time_s" : @(time),
    @"view" : viewName,
    @"zoom" : @(zoom),
    @"mode" : mode,
    @"orthographic" : @(scene.ortho),
    @"shadows" : @(scene.shadows),
    @"detail" : @(scene.detail),
    @"normal_map" : @(scene.normalMap),
    @"color_draws" : @(scene.draw.modelDrawCallCount),
    @"shadow_draws" : @(scene.draw.shadowDrawCallCount),
    @"cpu_encode_ms" : summary(cpu),
    @"gpu_ms" : summary(gpu)
  }];
  NSData *json =
      [NSJSONSerialization dataWithJSONObject:report
                                      options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                        error:nil];
  if (!json)
    return fail(@"JSON encoding failed");
  fwrite(json.bytes, 1, json.length, stdout);
  puts("");
  return 0;
}
} // namespace checker
