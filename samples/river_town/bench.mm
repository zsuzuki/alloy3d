// Optional, external River Town v1 dataset. Never rewrite the source assets.
#include "render_harness.h"
#include <charconv>
#include <iostream>
#include <fstream>
#include <map>
#include <numbers>

namespace
{
using Clock = std::chrono::steady_clock;
using Path  = std::filesystem::path;
using Model = std::shared_ptr<MetalModel>;

struct Placement
{
  Model    model;
  Instance transform;
  bool     shadow;
};

struct Options
{
  unsigned                         frames = 60;
  bool                             cull = true, shadows = false;
  alloy3d::DirectionalShadowMode3D shadowMode = alloy3d::DirectionalShadowMode3D::Standard;
  Path                             merged, capture;
};

float Number(id value)
{
  Check([value isKindOfClass:[NSNumber class]] && std::isfinite([value floatValue]),
        "expected finite number");
  return [value floatValue];
}

simd_float3 Vector(id value)
{
  Check([value isKindOfClass:[NSArray class]] && [value count] == 3, "expected xyz");
  NSArray *v = value;
  return {Number(v[0]), Number(v[1]), Number(v[2])};
}

Model Load(Harness &h, const Path &file)
{
  Check(std::filesystem::is_regular_file(file), "missing town GLB");
  Model model(h.Load(file), [](MetalModel *m) { [m release]; });
  auto  m = model.get();
  Check(m.parts.count > 0, "empty town GLB");
  // Compare the same closed, unlit state in the packed and split exports.
  for (size_t i = 0; i < [m lightSwitches].size(); ++i)
    Check([m setLightSwitch:i enabled:false], "cannot disable lamp");
  return model;
}

std::vector<Placement> LoadScene(Harness &h, NSArray *placements, const Path &root,
                                 const Options &opt)
{
  if (!opt.merged.empty())
    return {{Load(h, opt.merged), {}, true}};
  Check([placements isKindOfClass:[NSArray class]] && placements.count, "no placements");
  std::map<Path, Model>  assets;
  std::vector<Placement> scene;
  for (NSDictionary *p in placements)
  {
    Check([p isKindOfClass:[NSDictionary class]] && [p[@"file"] isKindOfClass:[NSString class]] &&
              Number(p[@"lod"]) == 0,
          "expected LOD 0 placement");
    Path file([p[@"file"] UTF8String]);
    Check(file == file.filename() && file.extension() == ".glb", "expected local GLB filename");
    auto &asset = assets[file];
    if (!asset)
      asset = Load(h, root / file);
    Instance instance;
    instance.position   = Vector(p[@"position"]);
    instance.rotation.y = Number(p[@"yaw_deg"]) * (std::numbers::pi_v<float> / 180);
    scene.push_back({asset, instance, Number(p[@"shadow"]) != 0});
  }
  return scene;
}

void Measure(Harness &h, const std::vector<Placement> &scene, const Options &opt, NSString *name,
             NSArray *view)
{
  Check([view isKindOfClass:[NSArray class]] && view.count == 2, "expected eye and target");
  auto eye = Vector(view[0]), target = Vector(view[1]);
  Check(simd_length_squared(simd_cross(target - eye, simd_float3{0, 1, 0})) > 1e-8f,
        "invalid view");
  alloy3d::CameraData camera;
  camera.buildPerspective(.95f, 1.6f, .05f, 350);
  camera.buildModelView(eye, target, {0, 1, 0});
  constexpr unsigned  warmup = 10;
  const unsigned      total  = warmup + opt.frames;
  std::vector<double> submit, encode, gpu;
  unsigned            reused  = 0;
  auto                collect = [&](unsigned frame)
  {
    auto cmd = h.commands[frame % 3];
    [cmd waitUntilCompleted];
    Check(cmd.status == MTLCommandBufferStatusCompleted, "town GPU command failed");
    if (frame >= warmup && cmd.GPUStartTime > 0 && cmd.GPUEndTime > cmd.GPUStartTime)
      gpu.push_back((cmd.GPUEndTime - cmd.GPUStartTime) * 1000);
  };
  for (unsigned frame = 0; frame < total; ++frame)
    @autoreleasepool
    {
      if (frame >= 3)
        collect(frame - 3);
      auto slot = frame % 3;
      h.Begin(slot);
      const auto start = Clock::now();
      for (const auto &p : scene)
      {
        [h.draw setModelVisibility:(alloy3d::ModelVisibility3D{true, p.shadow})];
        const auto &i = p.transform;
        [h.draw drawModel:p.model.get()
                 position:i.position
                 rotation:i.rotation
                    scale:i.scale
                    color:i.color];
      }
      const auto queued = Clock::now();
      h.Encode(slot, camera);
      const auto encoded = Clock::now();
      [h.commands[slot] commit];
      if (frame >= warmup)
      {
        reused += [h.draw lightStats].directionalShadowReused;
        submit.push_back(std::chrono::duration<double, std::milli>(queued - start).count());
        encode.push_back(std::chrono::duration<double, std::milli>(encoded - queued).count());
      }
    }
  for (unsigned frame = total - 3; frame < total; ++frame)
    collect(frame);
  const auto pixels = h.Read((total - 1) % 3);
  Check(std::any_of(pixels.begin(), pixels.end(), [&](auto v) { return v != pixels.front(); }),
        "flat image");
  if (!opt.capture.empty())
  {
    auto path = opt.capture / (std::string(name.UTF8String) + ".bgra");
    Check(!std::filesystem::exists(path), "duplicate view filename");
    std::ofstream image(path, std::ios::binary);
    image.write(reinterpret_cast<const char *>(pixels.data()), pixels.size() * sizeof(uint32_t));
    image.close();
    Check(bool(image), "cannot write town snapshot");
  }
  uint64_t hash = 14695981039346656037ULL;
  for (auto pixel : pixels)
    hash = (hash ^ pixel) * 1099511628211ULL;
  auto median = [](auto &values)
  {
    std::sort(values.begin(), values.end());
    return (values[(values.size() - 1) / 2] + values[values.size() / 2]) / 2;
  };
  std::cout << (opt.merged.empty() ? "split" : "merged") << ',' << name.UTF8String << ','
            << opt.cull << ',' << opt.shadows << ',' << scene.size() << ',' <<
      [h.draw modelDrawCallCount] << ',' << [h.draw shadowDrawCallCount] << ',' << opt.frames << ','
            << median(submit) << ',' << median(encode) << ',' << gpu.size() << ',';
  if (!gpu.empty())
    std::cout << median(gpu);
  std::cout << ',' << hash << ',' << reused << ',' << [h.draw memoryStats].shadowMapBytes << '\n';
}

void Run(id<MTLDevice> device, const char *shader, const Path &manifest, const Options &opt)
{
  NSData *data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:manifest.c_str()]];
  Check(data != nil, "cannot read town.json");
  NSDictionary *town = [NSJSONSerialization JSONObjectWithData:data options:0 error:nullptr];
  Check([town isKindOfClass:[NSDictionary class]] && Number(town[@"version"]) == 1 &&
            [town[@"unit"] isEqual:@"m"] && [town[@"up"] isEqual:@"+Y"] &&
            [town[@"north"] isEqual:@"-Z"],
        "expected river town v1 (metres, +Y up, -Z north)");
  NSDictionary *views = town[@"views"];
  Check([views isKindOfClass:[NSDictionary class]] && views.count, "missing town views");
  Harness h(device, shader, 1440, 2, false, false, 900);
  h.clearColor = MTLClearColorMake(.48, .66, .79, 1);
  [h.draw setDirectionalLight:(alloy3d::DirectionalLight3D{
                                  {-.5f, -1, .3f}, {1, .96f, .86f}, .44f, .8f})];
  [h.draw setFrustumCulling:opt.cull];
  [h.draw setShadowCulling:true];
  if (opt.shadows)
  {
    alloy3d::DirectionalShadow3D shadow;
    shadow.mode       = opt.shadowMode;
    shadow.enabled    = true;
    shadow.resolution = 2048;
    shadow.bounds     = {{-65, -5, -65}, {65, 32, 65}};
    [h.draw setDirectionalShadow:shadow];
  }
  auto scene = LoadScene(h, town[@"placements"], manifest.parent_path(), opt);
  if (!opt.capture.empty())
    Check(std::filesystem::create_directory(opt.capture), "snapshot directory already exists");
  std::cout << "mode,view,cull,shadows,placements,draws,shadow_draws,frames,submit_ms,encode_ms,"
               "gpu_samples,gpu_ms,pixel_hash,shadow_reused_frames,shadow_bytes\n";
  for (NSString *name in [views.allKeys sortedArrayUsingSelector:@selector(compare:)])
    @autoreleasepool
    {
      auto allowed =
          [NSCharacterSet characterSetWithCharactersInString:
                              @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"];
      Check(name.length &&
                [name rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound,
            "invalid view name");
      Measure(h, scene, opt, name, views[name]);
    }
}
} // namespace

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    id<MTLDevice> device = nil;
    try
    {
      Check(argc >= 3,
            "usage: alloy3d_town_bench shaders town.json [--merged file.glb | --shadows | "
            "--world-shadows | --cache-shadows] "
            "[--no-cull] [--frames N] [--capture new-directory]");
      Options opt;
      for (int i = 3; i < argc; ++i)
      {
        const std::string_view flag(argv[i]);
        if (flag == "--merged" && i + 1 < argc)
          opt.merged = argv[++i];
        else if (flag == "--capture" && i + 1 < argc)
          opt.capture = argv[++i];
        else if (flag == "--shadows" || flag == "--world-shadows" || flag == "--cache-shadows")
        {
          Check(!opt.shadows, "choose one directional shadow mode");
          opt.shadows = true;
          if (flag == "--world-shadows")
            opt.shadowMode = alloy3d::DirectionalShadowMode3D::WorldSpace;
          if (flag == "--cache-shadows")
            opt.shadowMode = alloy3d::DirectionalShadowMode3D::CachedWorldSpace;
        }
        else if (flag == "--no-cull")
          opt.cull = false;
        else if (flag == "--frames" && i + 1 < argc)
        {
          const char *start = argv[++i], *end = start + std::strlen(start);
          auto        parsed = std::from_chars(start, end, opt.frames);
          Check(parsed.ec == std::errc{} && parsed.ptr == end && opt.frames && opt.frames <= 10000,
                "invalid frame count");
        }
        else
          throw std::invalid_argument("invalid option");
      }
      Check(!opt.shadows || opt.merged.empty(), "per-placement shadows require the split export");
      device = MTLCreateSystemDefaultDevice();
      if (!device)
        return 77;
      Run(device, argv[1], argv[2], opt);
      [device release];
      return 0;
    }
    catch (const std::exception &e)
    {
      [device release];
      std::cerr << e.what() << '\n';
      return 1;
    }
  }
}
