// Draw the near buildings in full. Only static surroundings can be occluded.
#include "render_harness.h"
#include "occluding_walls.h"
#include <alloy3d/visibility.h>
#include <iostream>
#include <numbers>

namespace
{
using namespace river_town;
using Clock           = std::chrono::steady_clock;
using Path            = std::filesystem::path;
using Bounds          = alloy3d::Bounds3D;
constexpr int Segment = 360, CitySegment = 160, Warmup = 60;
enum Mode
{
  Off,
  Current,
  Authored,
  Both,
  Adaptive
};
constexpr std::array Names{"off", "current", "authored", "both", "adaptive"};
constexpr std::array Areas{"street", "entry", "inside", "upper", "high"};
constexpr std::array CityAreas{"street", "corner", "lookup", "elevated", "high"};

alloy3d::CameraData CityCamera(int frame)
{
  const float t = float(frame % CitySegment) / (CitySegment - 1);
  const float a = 2 * std::numbers::pi_v<float> * t;
  simd_float3 eye, target;
  switch (frame / CitySegment)
  {
  case 0: // Walk along a narrow street, looking into successive cross streets.
    eye    = {.45f * std::sin(a), 1.7f, 72 - 144 * t};
    target = eye + simd_float3{.48f * std::sin(a * 2), .13f, -1};
    break;
  case 1:
    eye    = {0, 1.7f, 0};
    target = eye + simd_float3{std::sin(a), .12f, std::cos(a)};
    break;
  case 2: // Approx. 67 degrees, like the view up from the base of a tower.
    eye    = {0, 1.7f, 12};
    target = eye + simd_float3{std::sin(a), 2.356f, std::cos(a)};
    break;
  case 3:
    eye    = {96 * t - 48, 45, 0};
    target = eye + simd_float3{1, -.2f, .6f * std::sin(a)};
    break;
  default:
    eye    = {80 * std::sin(a), 195, 80 * std::cos(a)};
    target = {0, 0, 0};
  }
  alloy3d::CameraData camera;
  camera.buildPerspective(.95f, 1.6f, .05f, 360);
  camera.buildModelView(eye, target, {0, 1, 0});
  return camera;
}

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

struct Faces
{
  alloy3d::OcclusionWalls3D current, preferred;
};

struct Item
{
  MetalModel  *model;
  simd_float3  position;
  Bounds       bounds;
  const Faces *faces = nullptr;
};

struct Sample
{
  size_t candidates{}, hidden{}, draws{}, shadows{};
  double occlusion{}, cpu{}, gpu{}, interval{};
  bool   skipped{};
};

struct Scene
{
  using Source = alloy3d::OcclusionWalls3D::Source;
  Harness             &h;
  MetalModel          *building = nil, *ground;
  Bounds               bounds;
  std::vector<Item>    items;
  std::array<Faces, 8> sources;
  enum Visibility : uint8_t
  {
    Outside,
    Candidate,
    Draw
  };
  std::vector<Visibility> visible;
  std::vector<size_t>     occluders;
  SceneryDepth            depth;
  float                   front;
  bool                    city;
  int                     segment() const { return city ? CitySegment : Segment; }
  int                     frames() const { return 5 * segment(); }
  const char *area(int frame) const { return (city ? CityAreas : Areas)[frame / segment()]; }

  Scene(Harness &h, const Path &root, std::string name) : h(h), front(name == "clock" ? 3.8f : 4.8f)
  {
    auto load = [&](std::string key, Faces *faces = nullptr)
    {
      auto file  = root / (key + ".glb");
      auto model = [[[MetalModel alloc] initWithFile:@(file.c_str())
                                              device:h.device
                                           occlusion:faces ? &faces->preferred : nullptr
                                      wallsDirectory:nil] autorelease];
      Check(model.loaded, "fixture failed to load");
      if (faces)
      {
        const bool authored = std::filesystem::exists(root / (key + ".walls"));
        Check(faces->preferred.source == (authored ? Source::Authored : Source::Extracted),
              "incorrect occluder source");
        AppendWalls(faces->current.faces, model, matrix_identity_float4x4);
        faces->current.source = Source::Extracted;
        Check(!faces->current.faces.empty(), "no current occluders");
      }
      Check(!model.textureLoadFailed && ![model animationCount], "incomplete or animated fixture");
      return model;
    };
    city   = name == "plain" || name == "tiled";
    ground = load("ground");
    if (city)
    {
      std::array<MetalModel *, 8> towers;
      size_t                      extracted = 0, preferred = 0, fallback = 0;
      for (size_t k = 0; k < towers.size(); ++k)
      {
        auto key  = name + std::to_string(k);
        towers[k] = load(key, &sources[k]);
        if (sources[k].preferred.source == Source::Authored)
          Check(sources[k].preferred.faces.size() == 8, "tower walls");
        else
          ++fallback;
        extracted += sources[k].current.faces.size();
        preferred += sources[k].preferred.faces.size();
      }
      // Integer sequence shared by the two topologies and every run.
      uint32_t seed = 4107;
      for (int row = -20; row < 20; ++row)
        for (int col = -20; col < 20; ++col)
        {
          seed                = 1664525u * seed + 1013904223u;
          const auto        k = seed >> 29;
          const simd_float3 p{24.f * col + 12, 0, 24.f * row + 12};
          Bounds            box;
          Check([towers[k] getBounds:&box] && box.isValid(), "tower bounds");
          items.push_back({towers[k], p, {box.min + p, box.max + p}, &sources[k]});
        }
      visible.resize(items.size());
      occluders.reserve(items.size());
      std::cerr << name << " towers=" << items.size() << " prototypes=" << towers.size()
                << " current=" << extracted << " preferred=" << preferred
                << " fallback=" << fallback << '\n';
      return;
    }
    building = load(name, &sources.front());
    Check([building getBounds:&bounds] && bounds.isValid(), "invalid building");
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
    visible.resize(items.size());
    const auto &[current, authored] = sources.front();
    std::cerr << name << " parts=" << building.parts.count << " scenery=" << items.size()
              << " current=" << current.faces.size() << " authored=" << authored.faces.size()
              << " bytes_per_wall=" << sizeof(Wall) << '\n';
  }

  Sample encode(int slot, int frame, int mode)
  {
    auto camera = city ? CityCamera(frame) : Camera(frame, front);
    h.Begin(slot);
    Sample                   s;
    const auto               start = Clock::now();
    const alloy3d::Frustum3D frustum(camera);
    const auto               eye    = camera.getEyePosition();
    auto                     nearby = [&](const Bounds &box)
    { return simd_distance_squared(eye, simd_clamp(eye, box.min, box.max)) <= 32 * 32; };
    occluders.clear();
    std::fill(visible.begin(), visible.end(), Outside);
    for (size_t i = 0; i < items.size(); ++i)
    {
      const auto &box = items[i].bounds;
      if (!frustum.intersects(box))
        continue;
      if (items[i].faces && nearby(box))
      {
        visible[i] = Draw;
        occluders.push_back(i);
      }
      else
      {
        ++s.candidates;
        visible[i] = Candidate;
      }
    }
    if (mode != Off)
    {
      const bool started =
          mode == Adaptive ? depth.begin(camera, s.candidates) : depth.begin(camera);
      s.skipped = !started;
      if (started)
      {
        auto add = [&](const Faces &faces, simd_float3 p)
        {
          const alloy3d::ModelInstance placement{.position = p};
          if (mode == Current || (mode == Both && faces.preferred.source == Source::Authored))
            depth.add(faces.current, placement);
          if (mode != Current)
            depth.add(faces.preferred, placement);
        };
        if (building && nearby(bounds) && frustum.intersects(bounds))
          add(sources.front(), {});
        for (auto i : occluders)
          add(*items[i].faces, items[i].position);
        if (depth.finish())
          for (size_t i = 0; i < items.size(); ++i)
            if (visible[i] == Candidate && depth.hidden(items[i].bounds))
            {
              visible[i] = Outside;
              ++s.hidden;
            }
      }
    }
    s.occlusion = Ms(start);
    auto draw   = [&](MetalModel *model, simd_float3 p, bool color)
    {
      [h.draw setModelVisibility:(alloy3d::ModelVisibility3D{.occluded = !color})];
      [h.draw drawModel:model position:p rotation:{} scale:{1, 1, 1} color:{1, 1, 1, 1}];
    };
    if (building)
      [h.draw submitModelLights:building position:{} rotation:{} scale:{1, 1, 1}];
    draw(ground, {}, true);
    if (building)
      draw(building, {}, true);
    for (size_t i = 0; i < items.size(); ++i)
      draw(items[i].model, items[i].position, visible[i] != Outside);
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
  for (int frame = 0; frame < scene.frames(); ++frame)
    if (frame % 8 == 0 || frame % scene.segment() == scene.segment() - 1)
      @autoreleasepool
      {
        Pixels reference;
        Sample base;
        for (int mode = 0; mode < int(Names.size()); ++mode)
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
            if (mode == Authored && (scene.city ? frame % CitySegment == 32
                                                : (frame == 120 || frame == 520 || frame == 720)))
              Snapshot(out, scene.area(frame), pixels);
            ++checked;
          }
        }
      }
  std::cout << "verified " << checked << " color and shadow comparisons\n";
}

void Measure(Scene &scene, int mode)
{
  const int           frames = scene.frames();
  std::vector<Sample> results(frames + Warmup);
  auto               &h        = scene.h;
  double              previous = 0;
  auto                collect  = [&](int i)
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
  for (int i = 0; i < Warmup + frames; ++i)
    @autoreleasepool
    {
      if (i >= 3)
        collect(i - 3);
      // Warm up the same materials and views in every condition.
      results[i] = scene.encode(i % 3, i < Warmup ? i * frames / Warmup : i - Warmup, mode);
    }
  for (int i = Warmup + frames - 3; i < Warmup + frames; ++i)
    collect(i);
  std::cout << "frame,area,candidates,hidden,draws,shadows,selection_ms,cpu_ms,gpu_ms,interval_ms,"
               "skipped\n";
  for (int i = 0; i < frames; ++i)
  {
    const auto &s = results[i + Warmup];
    Check(!s.shadows, "static shadow cache missed");
    std::cout << i << ',' << scene.area(i) << ',' << s.candidates << ',' << s.hidden << ','
              << s.draws << ',' << s.shadows << ',' << s.occlusion << ',' << s.cpu << ',' << s.gpu
              << ',' << s.interval << ',' << s.skipped << '\n';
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
            "usage: wall_bench shaders input clock|inn|detail|plain|tiled verify|time "
            "output-dir|mode");
      id<MTLDevice> device = [MTLCreateSystemDefaultDevice() autorelease];
      if (!device)
        return 77;
      const std::string model = argv[3], action = argv[4];
      const bool        city = model == "plain" || model == "tiled";
      Check(city || model == "clock" || model == "inn" || model == "detail", "unknown building");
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
      if (city)
        shadow.bounds = {{-500, -2, -500}, {500, 120, 500}};
      shadow.mode = action == "verify" ? alloy3d::DirectionalShadowMode3D::WorldSpace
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
