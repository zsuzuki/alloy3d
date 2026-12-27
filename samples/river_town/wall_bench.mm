// A fixed building is always drawn. Only its surrounding scenery is eligible
// for occlusion, just like the static placements in the River Town benchmark.
#include "render_harness.h"
#include "occluding_walls.h"
#include <alloy3d/visibility.h>
#include <fstream>
#include <iostream>
#include <numbers>

namespace
{
using namespace river_town;
using Clock                  = std::chrono::steady_clock;
using Path                   = std::filesystem::path;
using Bounds                 = alloy3d::Bounds3D;
constexpr int        Segment = 360, Frames = 5 * Segment, Warmup = 60;
constexpr std::array Names{"off", "current", "authored", "both"};
constexpr std::array Areas{"street", "entry", "inside", "upper", "high"};

double Ms(Clock::time_point start)
{
  return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}

alloy3d::CameraData Camera(int frame, float front)
{
  const float t = float(frame % Segment) / (Segment - 1), a = 2 * std::numbers::pi_v<float> * t;
  simd_float3 eye, target;
  switch (frame / Segment)
  {
  case 0:
    eye    = {24 * t - 12, 1.7f, front + 5};
    target = {0, 2.2f, 0};
    break;
  case 1:
    eye    = {.37f * std::sin(a), 1.72f, front + 4 - 5 * t};
    target = {0, 1.6f, 0};
    break;
  case 2:
  case 3:
    eye    = frame < 3 * Segment ? simd_float3{0, 1.72f, front - 1.45f} : simd_float3{0, 4.95f, 0};
    target = eye + simd_float3{std::sin(a), -.08f, std::cos(a)};
    break;
  default:
    eye    = {27 * std::sin(a), 48, 27 * std::cos(a)};
    target = {0, 0, 0};
  }
  alloy3d::CameraData camera;
  camera.buildPerspective(.95f, 1.6f, .05f, 160);
  camera.buildModelView(eye, target, {0, 1, 0});
  return camera;
}

std::vector<Wall> ReadWalls(const Path &file)
{
  std::ifstream input(file);
  Check(input.good(), "missing authored walls");
  std::vector<Wall> result;
  while ((input >> std::ws) && !input.eof())
  {
    Wall w{};
    for (auto &p : w.points)
    {
      float x, y, z;
      Check(bool(input >> x >> y >> z) && std::isfinite(x) && std::isfinite(y) && std::isfinite(z),
            "invalid wall");
      p = {x, y, z};
    }
    result.push_back(w);
  }
  Check(input.eof() && !result.empty(), "empty or incomplete walls");
  return result;
}

struct Item
{
  MetalModel *model;
  simd_float3 position;
  Bounds      bounds;
};

struct Sample
{
  size_t candidates{}, hidden{}, draws{}, shadows{};
  double occlusion{}, cpu{}, gpu{}, interval{};
};

struct Scene
{
  Harness          &h;
  MetalModel       *building, *ground;
  Bounds            bounds;
  std::vector<Item> items;
  std::vector<Wall> current, authored;
  SceneryDepth      depth;
  float             front;

  Scene(Harness &h, const Path &root, std::string name) : h(h), front(name == "clock" ? 3.8f : 4.8f)
  {
    auto load = [&](std::string key)
    {
      auto model = [h.Load(root / (key + ".glb")) autorelease];
      Check(!model.textureLoadFailed && ![model animationCount], "incomplete or animated fixture");
      return model;
    };
    building = load(name);
    Check([building getBounds:&bounds] && bounds.isValid(), "invalid building");
    ground    = load("ground");
    auto shop = load("exterior"), chair = load("chair"), lamp = load("lamp");
    auto place = [&](MetalModel *model, simd_float3 p)
    {
      Bounds box;
      Check([model getBounds:&box] && box.isValid(), "invalid scenery");
      items.push_back({model, p, {box.min + p, box.max + p}});
    };
    for (int row = -3; row <= 3; ++row)
      for (int col = -4; col <= 4; ++col)
      {
        if (std::abs(row) <= 1 && std::abs(col) <= 1)
          continue;
        const simd_float3 p{col * 10.f, 0, row * 10.f};
        place(shop, p);
        place(lamp, p + simd_float3{-3.7f, 0, 3.9f});
        for (float x : {1.5f, 2.5f})
          place(chair, p + simd_float3{x, 0, 3.9f});
      }
    // Both sets stay resident, including in the control. Only the choice of
    // surfaces changes, not the time at which the visibility test runs.
    const auto start = Clock::now();
    AppendWalls(current, building, matrix_identity_float4x4);
    const double extraction = Ms(start);
    Check(!current.empty(), "no current occluders");
    const auto read      = Clock::now();
    authored             = ReadWalls(root / (name + ".walls"));
    const double loading = Ms(read);
    std::cerr << name << " parts=" << building.parts.count << " scenery=" << items.size()
              << " current=" << current.size() << " authored=" << authored.size()
              << " bytes_per_wall=" << sizeof(Wall) << " extract_ms=" << extraction
              << " read_ms=" << loading << '\n';
  }

  Sample encode(int slot, int frame, int mode)
  {
    auto camera = Camera(frame, front);
    h.Begin(slot);
    Sample                   s;
    const auto               start = Clock::now();
    const alloy3d::Frustum3D frustum(camera);
    bool                     active = false;
    if (mode)
    {
      const auto eye = camera.getEyePosition();
      if (simd_distance_squared(eye, simd_clamp(eye, bounds.min, bounds.max)) <= 32 * 32 &&
          frustum.intersects(bounds))
      {
        depth.begin(camera);
        if (mode & 1)
          for (const auto &w : current)
            depth.add(w);
        if (mode & 2)
          for (const auto &w : authored)
            depth.add(w);
        active = depth.finish();
      }
    }
    std::array<bool, 216> visible{};
    Check(items.size() == visible.size(), "unexpected street layout");
    for (size_t i = 0; i < items.size(); ++i)
    {
      const auto &box = items[i].bounds;
      if (!frustum.intersects(box))
        continue;
      ++s.candidates;
      visible[i] = !active || !depth.hidden(box);
      s.hidden += !visible[i];
    }
    s.occlusion = Ms(start);
    auto draw   = [&](MetalModel *model, simd_float3 p, bool color)
    {
      [h.draw setModelVisibility:(alloy3d::ModelVisibility3D{color, true})];
      [h.draw drawModel:model position:p rotation:{} scale:{1, 1, 1} color:{1, 1, 1, 1}];
    };
    [h.draw submitModelLights:building position:{} rotation:{} scale:{1, 1, 1}];
    draw(ground, {}, true);
    draw(building, {}, true);
    for (size_t i = 0; i < items.size(); ++i)
      draw(items[i].model, items[i].position, visible[i]);
    h.Encode(slot, camera);
    [h.commands[slot] commit];
    s.cpu     = Ms(start);
    s.draws   = [h.draw modelDrawCallCount];
    s.shadows = [h.draw shadowDrawCallCount];
    return s;
  }
};

void Snapshot(const Path &folder, const std::string &name, const Pixels &pixels)
{
  auto image = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr
                                                        pixelsWide:2560
                                                        pixelsHigh:1600
                                                     bitsPerSample:8
                                                   samplesPerPixel:3
                                                          hasAlpha:NO
                                                          isPlanar:NO
                                                    colorSpaceName:NSDeviceRGBColorSpace
                                                       bytesPerRow:2560 * 3
                                                      bitsPerPixel:24] autorelease];
  auto dst   = image.bitmapData;
  Check(dst, "snapshot allocation");
  std::array<uint8_t, 256> srgb;
  for (int i = 0; i < 256; ++i)
  {
    double c = i / 255.;
    srgb[i]  = std::lround(255 * (c <= .0031308 ? 12.92 * c : 1.055 * std::pow(c, 1 / 2.4) - .055));
  }
  for (auto p : pixels)
    for (int shift : {16, 8, 0})
      *dst++ = srgb[(p >> shift) & 255];
  auto file = folder / (name + "-" + [NSUUID UUID].UUIDString.UTF8String + ".png");
  auto data = [image representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  Check([data writeToFile:@(file.c_str()) atomically:YES], "write snapshot");
}

void Verify(Scene &scene, const Path &out)
{
  size_t checked = 0;
  // Include all five segment starts and the last sample before each camera cut.
  for (int frame = 0; frame < Frames; ++frame)
    if (frame % 8 == 0 || frame % Segment == Segment - 1)
      @autoreleasepool
      {
        Pixels reference;
        Sample base;
        for (int mode = 0; mode < 4; ++mode)
        {
          auto s      = scene.encode(0, frame, mode);
          auto pixels = scene.h.Read(0);
          if (!mode)
          {
            reference = std::move(pixels);
            base      = s;
            Check(base.draws && base.shadows, "missing reference or shadow pass");
          }
          else
          {
            if (reference != pixels || s.shadows != base.shadows || s.draws > base.draws ||
                s.candidates != base.candidates)
              throw std::runtime_error("reference mismatch: " + std::string(Names[mode]) +
                                       " frame " + std::to_string(frame));
            if (mode == 2 && (frame == 120 || frame == 520 || frame == 720))
              Snapshot(out, Areas[frame / Segment], pixels);
            ++checked;
          }
        }
      }
  std::cout << "verified " << checked << " color and shadow comparisons\n";
}

void Measure(Scene &scene, int mode)
{
  std::array<Sample, Frames + Warmup> results{};
  auto                               &h        = scene.h;
  double                              previous = 0;
  auto                                collect  = [&](int i)
  {
    auto cmd = h.commands[i % 3];
    [cmd waitUntilCompleted];
    Check(cmd.status == MTLCommandBufferStatusCompleted && cmd.GPUEndTime > cmd.GPUStartTime &&
              cmd.GPUEndTime >= previous,
          "missing GPU timings");
    results[i].gpu      = (cmd.GPUEndTime - cmd.GPUStartTime) * 1000;
    results[i].interval = (cmd.GPUEndTime - previous) * 1000;
    previous            = cmd.GPUEndTime;
  };
  for (int i = 0; i < Warmup + Frames; ++i)
    @autoreleasepool
    {
      if (i >= 3)
        collect(i - 3);
      // Warm up the same materials and views in every condition.
      results[i] = scene.encode(i % 3, i < Warmup ? i * (Frames / Warmup) : i - Warmup, mode);
    }
  for (int i = Warmup + Frames - 3; i < Warmup + Frames; ++i)
    collect(i);
  std::cout
      << "frame,area,candidates,hidden,draws,shadows,selection_ms,cpu_ms,gpu_ms,interval_ms\n";
  for (int i = 0; i < Frames; ++i)
  {
    const auto &s = results[i + Warmup];
    Check(!s.shadows, "static shadow cache missed");
    std::cout << i << ',' << Areas[i / Segment] << ',' << s.candidates << ',' << s.hidden << ','
              << s.draws << ',' << s.shadows << ',' << s.occlusion << ',' << s.cpu << ',' << s.gpu
              << ',' << s.interval << '\n';
  }
}
} // namespace

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      Check(argc == 6,
            "usage: wall_bench shaders input clock|inn|detail verify|time output-dir|mode");
      id<MTLDevice> device = [MTLCreateSystemDefaultDevice() autorelease];
      if (!device)
        return 77;
      const std::string model = argv[3], action = argv[4];
      Check(model == "clock" || model == "inn" || model == "detail", "unknown building");
      Harness h(device, argv[1], 2560, 2, false, false, 1600);
      h.clearColor = MTLClearColorMake(.42, .63, .83, 1);
      [h.draw setFrustumCulling:true];
      [h.draw setShadowCulling:true];
      [h.draw setDirectionalLight:(alloy3d::DirectionalLight3D{
                                      {-.5f, -1, -.3f}, {1, .96f, .86f}, .45f, .8f})];
      [h.draw setModelMaterialDetail:(alloy3d::ModelMaterialDetail3D{true})];
      [h.draw setModelLighting:(alloy3d::ModelLighting3D{true})];
      alloy3d::DirectionalShadow3D shadow;
      shadow.enabled    = true;
      shadow.resolution = 2048;
      shadow.bounds     = {{-50, -2, -50}, {50, 15, 50}};
      shadow.mode       = action == "verify" ? alloy3d::DirectionalShadowMode3D::WorldSpace
                                             : alloy3d::DirectionalShadowMode3D::CachedWorldSpace;
      [h.draw setDirectionalShadow:shadow];
      Scene scene(h, argv[2], model);
      if (action == "verify")
        Verify(scene, argv[5]);
      else
      {
        auto mode = std::ranges::find(Names, std::string_view(argv[5]));
        Check(action == "time" && mode != Names.end(), "unknown mode");
        Measure(scene, mode - Names.begin());
      }
    }
    catch (const std::exception &e)
    {
      std::cerr << e.what() << '\n';
      return 1;
    }
  }
  return 0;
}
