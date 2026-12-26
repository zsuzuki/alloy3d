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
  bool                             cull = true, shadows = false, replay = false;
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

NSDictionary *ReadTown(const Path &manifest)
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
  return town;
}

void Submit(Harness &h, const std::vector<Placement> &scene)
{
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
}

alloy3d::CameraData Camera(NSArray *view)
{
  Check([view isKindOfClass:[NSArray class]] && view.count == 2, "expected eye and target");
  auto eye = Vector(view[0]), target = Vector(view[1]);
  Check(simd_length_squared(simd_cross(target - eye, simd_float3{0, 1, 0})) > 1e-8f,
        "invalid view");
  alloy3d::CameraData camera;
  camera.buildPerspective(.95f, 1.6f, .05f, 350);
  camera.buildModelView(eye, target, {0, 1, 0});
  return camera;
}

void Measure(Harness &h, const std::vector<Placement> &scene, const Options &opt, NSString *name,
             NSArray *view)
{
  auto                camera = Camera(view);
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
      Submit(h, scene);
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

// Use one set of MetalModel objects throughout. Reloading identical meshes at
// each transition would hide missed invalidations behind new geometry IDs.
void ReplayCargo(Harness &h, alloy3d::DirectionalShadow3D shadow, const Path &root,
                 NSDictionary *town, const std::vector<Placement> &a)
{
  using Mode     = alloy3d::DirectionalShadowMode3D;
  NSArray *items = town[@"placements"];
  auto     index = [&](NSString *name)
  {
    NSUInteger found = NSNotFound;
    for (NSUInteger i = 0; i < items.count; ++i)
      if ([items[i][@"id"] isEqual:name])
      {
        Check(found == NSNotFound, "duplicate replay ID");
        found = i;
      }
    Check(found != NSNotFound, "expected town_a.json with cargo and spindle placements");
    return found;
  };
  const auto moving = index(@"cargo_moving"), fixed = index(@"cargo_fixed");
  Check(a[moving].model == a[fixed].model && a[moving].shadow && a[fixed].shadow,
        "expected two shadow casters sharing one crate");
  NSDictionary *next      = ReadTown(root / "town_b.json");
  NSDictionary *removed   = ReadTown(root / "town_removed.json");
  NSArray      *nextItems = next[@"placements"];
  Check([nextItems isKindOfClass:[NSArray class]] && nextItems.count == items.count,
        "invalid cargo B placements");
  NSDictionary *moved = nextItems[moving];
  Check([moved isKindOfClass:[NSDictionary class]], "invalid moving crate");
  NSMutableArray      *expected = [[items mutableCopy] autorelease];
  NSMutableDictionary *crate    = [[items[moving] mutableCopy] autorelease];
  crate[@"position"]            = moved[@"position"];
  expected[moving]              = crate;
  Check([expected isEqual:nextItems] && ![items isEqual:nextItems],
        "only cargo position may change");
  [expected removeObjectAtIndex:moving];
  Check([expected isEqual:removed[@"placements"]], "expected only moving crate removed");
  NSDictionary *views = town[@"views"];
  Check([views isEqual:next[@"views"]] && [views isEqual:removed[@"views"]], "cargo views differ");

  auto b = a, absent = a;
  b[moving].transform.position = Vector(moved[@"position"]);
  absent.erase(absent.begin() + moving);
  auto shop = a[index(@"spindle")].model.get();
  Check([shop setAnimationName:@"Door_01_Open"], "missing shop door clip");
  struct Step
  {
    NSString                     *view;
    const char                   *name;
    const std::vector<Placement> *scene;
    float                         doorTime;
    bool                          refresh;
  };
  const Step steps[] = {{@"cargo", "A", &a, 0, true},
                        {@"cargo", "B", &b, 0, true},
                        {@"cargo", "removed", &absent, 0, true},
                        {@"cargo", "A", &a, 0, true},
                        {@"cargo_edge", "A", &a, 0, false},
                        {@"cargo_edge", "B", &b, 0, true},
                        {@"cargo_edge", "removed", &absent, 0, true},
                        {@"cargo_edge", "A", &a, 0, true},
                        {@"bank", "A", &a, 0, false},
                        {@"square", "A", &a, 0, false},
                        {@"shop", "A", &a, 0, false},
                        {@"bank", "A", &a, 0, false},
                        {@"entrance", "closed", &a, 0, false},
                        {@"entrance", "half", &a, .45f, true},
                        {@"entrance", "open", &a, .899f, true},
                        {@"across", "open", &a, .899f, false},
                        {@"across", "closed", &a, 0, true}};
  shadow.mode        = Mode::WorldSpace;
  [h.draw setDirectionalShadow:shadow];
  std::map<std::string, Pixels> references;
  std::vector<const Pixels *>   expectedFrames;
  for (const auto &step : steps)
  {
    [shop setAnimationTime:step.doorTime];
    auto camera               = Camera(views[step.view]);
    auto pixels               = h.Run(camera, [&] { Submit(h, *step.scene); });
    auto key                  = std::string(step.view.UTF8String) + "/" + step.name;
    const auto [it, inserted] = references.try_emplace(key, std::move(pixels));
    Check(inserted || it->second == pixels, "reference image changed on repeat visit");
    expectedFrames.push_back(&it->second);
  }
  // A broken input where the moving box has no visible shadow cannot validate caching.
  auto noCast           = b;
  noCast[moving].shadow = false;
  auto        edge      = Camera(views[@"cargo_edge"]);
  auto        control   = h.Run(edge, [&] { Submit(h, noCast); });
  const auto &edgeB     = references.at("cargo_edge/B");
  Check(control == references.at("cargo_edge/removed") && control != edgeB,
        "expected only the off-screen box shadow to be visible at cargo_edge");
  size_t shadowPixels = 0;
  for (size_t i = 0; i < control.size(); ++i)
    shadowPixels += control[i] != edgeB[i];
  std::cerr << "cargo_edge: " << shadowPixels << " shadow-only pixels\n";
  Check(references.at("cargo/A") != references.at("cargo/B") &&
            references.at("cargo/A") != references.at("cargo/removed") &&
            references.at("cargo/B") != references.at("cargo/removed"),
        "cargo transitions lack contrast");
  Check(references.at("entrance/closed") != references.at("entrance/open") &&
            references.at("across/open") != references.at("across/closed"),
        "door transitions lack contrast");

  shadow.mode = Mode::CachedWorldSpace;
  [h.draw setDirectionalShadow:shadow];
  constexpr unsigned hold = 6, total = hold * std::size(steps);
  auto               compare = [&](unsigned frame)
  {
    if (h.Read(frame % 3) != *expectedFrames[frame / hold])
      throw std::runtime_error("stale shadow or changed pixels at frame " + std::to_string(frame));
  };
  std::cout << "frame,view,state,shadow_draws,reused\n";
  for (unsigned frame = 0; frame < total; ++frame)
    @autoreleasepool
    {
      if (frame >= 3)
        compare(frame - 3);
      const auto &step = steps[frame / hold];
      const auto  slot = frame % 3;
      h.Begin(slot);
      if (frame % hold == 0)
        [shop setAnimationTime:step.doorTime];
      auto camera = Camera(views[step.view]);
      Submit(h, *step.scene);
      h.Encode(slot, camera);
      [h.commands[slot] commit];
      const bool reused = [h.draw lightStats].directionalShadowReused;
      const auto calls  = [h.draw shadowDrawCallCount];
      if (reused != (!step.refresh || frame % hold != 0) || reused != (calls == 0))
        throw std::runtime_error("unexpected shadow update at frame " + std::to_string(frame));
      std::cout << frame << ',' << step.view.UTF8String << ',' << step.name << ',' << calls << ','
                << reused << '\n';
    }
  for (unsigned frame = total - 3; frame < total; ++frame)
    compare(frame);
}

void Run(id<MTLDevice> device, const char *shader, const Path &manifest, const Options &opt)
{
  NSDictionary *town  = ReadTown(manifest);
  NSDictionary *views = town[@"views"];
  Harness       h(device, shader, 1440, 2, false, false, 900);
  h.clearColor = MTLClearColorMake(.48, .66, .79, 1);
  [h.draw setDirectionalLight:(alloy3d::DirectionalLight3D{
                                  {-.5f, -1, .3f}, {1, .96f, .86f}, .44f, .8f})];
  [h.draw setFrustumCulling:opt.cull];
  [h.draw setShadowCulling:true];
  auto scene = LoadScene(h, town[@"placements"], manifest.parent_path(), opt);
  if (opt.shadows || opt.replay)
  {
    alloy3d::DirectionalShadow3D shadow;
    shadow.mode       = opt.shadowMode;
    shadow.enabled    = true;
    shadow.resolution = 2048;
    shadow.bounds     = {{-65, -5, -65}, {65, 32, 65}};
    if (opt.replay)
      return ReplayCargo(h, shadow, manifest.parent_path(), town, scene);
    [h.draw setDirectionalShadow:shadow];
  }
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
            "[--no-cull] [--frames N] [--capture new-directory] OR shaders town_a.json "
            "--cargo-replay");
      Options opt;
      if (argc == 4 && std::string_view(argv[3]) == "--cargo-replay")
        opt.replay = true;
      for (int i = 3; !opt.replay && i < argc; ++i)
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
