// Optional replay of the external quarter. No presentation or readback in timed runs.
#include "render_harness.h"
#include "grove.h"
#include "daylight.h"
#include "route.h"
#include "cameras.h"
#include <sys/event.h>
#include <sys/resource.h>
#include <unistd.h>
#include <unordered_set>
#include <iostream>

namespace
{
using namespace foliage;
using Clock = std::chrono::steady_clock;
double elapsed(Clock::time_point t)
{
  return std::chrono::duration<double, std::milli>(Clock::now() - t).count();
}
double host() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-6; }

// Mirror the application's calls on the offscreen Metal encoder.
struct Context
{
  Draw3D *draw;
  void    SetModelVisibility3D(ModelVisibility3D v) { [draw setModelVisibility:v]; }
  void    SetModelCoverage3D(simd_float2 v) { [draw setModelCoverage:v]; }
  void SetModelTextureTransform3D(ModelTextureTransform3D v) { [draw setModelTextureTransform:v]; }
  void DrawModel3D(MetalModel *m, simd_float3 p, simd_float3 r, simd_float3 s)
  {
    [draw drawModel:m position:p rotation:r scale:s color:(simd_float4{1, 1, 1, 1})];
  }
  void DrawModelInstances3D(MetalModel *m, std::span<const ModelInstance> list)
  {
    [draw drawModelInstances:m instances:list];
  }
};

constexpr View distant{"distant", {8, 25, 92}, {0, 3, 0}, .89f};
constexpr View cross{"transition", {-4, 2.5, 20}, {-6.3, 4.5, 8.71}};
View           view(const char *name)
{
  if (!strcmp(name, distant.name))
    return distant;
  if (!strcmp(name, cross.name))
    return cross;
  for (auto v : views)
    if (!strcmp(name, v.name))
      return v;
  throw std::invalid_argument(name);
}
struct Segment
{
  const char *name;
  View        start, end;
};
constexpr int warmup = Route::warmup, duration = 240;
const Segment path[] = {{"distant", distant, view("quarter")},
                        {"overview", view("quarter"), view("aerial")},
                        {"bridge", {"start", {0, 1.64, 29.2}, {0, 3.2, 0}}, view("bridge")},
                        {"bank", view("bank"), view("crossing")},
                        {"approach", cross, view("branches")},
                        {"canopy", view("branches"), view("canopy")},
                        {"square", view("street"), view("square")},
                        {"inside", view("lobby"), {"end", {-.45, 1.76, -13.5}, {3, 1.55, -15}}}};

View shot(int i)
{
  i             = std::max(i - warmup, 0);
  const auto &s = path[i / duration];
  float       u = float(i % duration) / (duration - 1);
  return {s.name,
          simd_mix(s.start.eye, s.end.eye, u),
          simd_mix(s.start.look, s.end.look, u),
          std::lerp(s.start.fov, s.end.fov, u)};
}

// Two continuous close passes. Move along the bridge tree and look up from the shop's shade.
// Keep the warm-up at the first close eye, and the same 1,920 measured frames as the town tour.
View closeShot(int i)
{
  i                    = std::max(i - warmup, 0);
  constexpr int length = 4 * duration;
  float         u      = float(i % length) / (length - 1);
  float         s      = .5f - .5f * std::cos(2 * std::numbers::pi_v<float> * u);
  if (i < length)
  {
    const View a = view("branches"), b = view("canopy");
    return {"canopy", simd_mix(a.eye, b.eye, s), a.look, std::lerp(a.fov, b.fov, s)};
  }
  auto v = view("underleaf");
  v.eye += simd_float3{.4f, 0, -1.75f} * s;
  v.look.y += .85f * s;
  return v;
}
struct Frame
{
  Stats  trees;
  double cpu = 0, encode = 0, start = 0, wake = 0, gpu = 0, gap = 0, latency = 0;
  size_t draws = 0, shadows = 0, used = 0;
  bool   cached = false;
};

void run(id<MTLDevice> d, const char *shader, const Path &root, const std::string &variant,
         const std::string &mode, const Path &out)
{
  bool test = variant != "natural", closePass = mode == "close" || mode == "close-pace";
  bool walk    = mode == "walk" || mode == "walk-pace" || mode == "walk-check";
  bool capture = mode == "check" || mode == "walk-check",
       paced   = mode == "pace" || mode == "close-pace" || mode == "walk-pace",
       sweep   = mode == "sweep" || mode == "close-sweep";
  Check(capture || paced || sweep || closePass || walk || mode == "fast", "invalid replay mode");
  Check(std::filesystem::create_directory(out), "choose a new output directory");
  town::Daylight      day;
  int                 width = sweep ? 960 : capture && !walk ? 1600 : 2560;
  Harness             h(d, shader, width, 2, true, false, width * 5 / 8, true);
  Context             ctx{h.draw};
  Grove<MetalModel *> grove;
  NSMutableArray     *owners = [NSMutableArray array];
  auto                load   = [&](const Path &p)
  {
    auto m = h.Load(p);
    [owners addObject:m];
    [m release];
    Check(!m.textureLoadFailed, "missing texture");
    return m;
  };
  auto          t = Clock::now();
  town::Streets streets(root / "quarter.glb");
  double        collision = elapsed(t);
  t                       = Clock::now();
  auto base               = load(root / "quarter.glb");
  if (test)
  {
    auto count = variant == "forks" ? grove.load(root, load, false) : grove.load(root, load);
    Check(count == (variant == "grove" ? 270u : 54u), "wrong vegetation pack");
  }
  double                     loadMs = elapsed(t);
  std::unordered_set<void *> seen;
  size_t                     bytes = 0;
  for (MetalModel *model in owners)
    for (ModelPart *part in model.parts)
      for (const auto &r : [part resourceFootprints])
        if (seen.insert(r.identity).second)
          bytes += r.bytes;
  day.ibl.environment = std::filesystem::absolute(root / day.ibl.environment).string();
  h.clearColor        = MTLClearColorMake(town::Sky.x, town::Sky.y, town::Sky.z, 1);
  h.post->set(day.post);
  [h.draw setDirectionalLight:day.sun];
  [h.draw setModelMaterialDetail:day.detail];
  [h.draw setImageBasedLight:day.ibl];
  [h.draw setDirectionalShadow:day.shadow];
  [h.draw setModelLighting:day.lamps];
  [h.draw setModelTextureSampling:(ModelTextureSampling3D{8})];
  [h.draw setFrustumCulling:true];
  [h.draw setShadowCulling:true];
  std::vector<View> shots;
  Route             route;
  constexpr int     sampleStride = 60;
  static_assert(Route::duration() % sampleStride == 0);
  if (walk)
    shots.resize(capture ? route.duration() / sampleStride : warmup + route.duration());
  else if (mode == "close-sweep")
  {
    // Show the outbound half of both measured near passes in five seconds.
    for (int site = 0; site < 2; ++site)
      for (int i = 0; i < duration / 2; ++i)
      {
        int sample = i * (2 * duration - 1) / (duration / 2 - 1);
        shots.push_back(closeShot(warmup + site * 4 * duration + sample));
      }
  }
  else if (sweep)
  {
    // Start on the opposite bank, before the central tree enters the near transition.
    const View end = view("branches");
    for (int i = 0; i < duration; ++i)
    {
      float u   = float(i) / (duration - 1);
      auto  eye = simd_mix(simd_float3{-4, 2.8f, 27}, end.eye, u);
      shots.push_back({"approach", eye, end.look, end.fov});
    }
  }
  else if (capture)
  {
    for (auto name : {"quarter",
                      "bank",
                      "bridge",
                      "promenade",
                      "canopy",
                      "branches",
                      "underleaf",
                      "copse",
                      "square",
                      "lobby",
                      "distant",
                      "transition",
                      "tower",
                      "map",
                      "canopy"})
      shots.push_back(view(name));
  }
  else
    for (int i = 0; i < warmup + int(std::size(path)) * duration; ++i)
      shots.push_back(closePass ? closeShot(i) : shot(i));
  const int                n = int(shots.size());
  std::vector<Frame>       frames(n);
  Pixels                   repeat;
  std::vector<std::string> files(n);
  double                   previous = 0;
  auto                     finish   = [&](int i)
  {
    auto c = h.commands[i % 3];
    [c waitUntilCompleted];
    Check(c.status == MTLCommandBufferStatusCompleted && c.GPUEndTime > c.GPUStartTime &&
              c.GPUEndTime >= previous,
          "GPU timing missing");
    auto &s   = frames[i];
    s.gpu     = (c.GPUEndTime - c.GPUStartTime) * 1000;
    s.gap     = previous ? (c.GPUEndTime - previous) * 1000 : 0;
    s.latency = c.GPUEndTime * 1000 - s.start;
    previous  = c.GPUEndTime;
    if (sweep)
    {
      auto pixels = h.Read(i % 3);
      std::cout.write(reinterpret_cast<const char *>(pixels.data()), pixels.size() * 4);
      Check(std::cout.good(), "cannot write sweep");
    }
    else if (capture)
    {
      auto pixels = h.Read(i % 3);
      Check(std::any_of(pixels.begin(), pixels.end(), [&](auto p) { return p != pixels.front(); }),
            "flat capture");
      if (!walk && i == n - 1)
      {
        Check(pixels == repeat, "canopy changed on revisit");
        return;
      }
      if (!walk && !strcmp(shots[i].name, "canopy"))
        repeat = pixels;
      files[i] = std::string(shots[i].name) + "-" + [NSUUID UUID].UUIDString.UTF8String + ".bgra";
      std::ofstream image(out / files[i], std::ios::binary);
      image.write(reinterpret_cast<char *>(pixels.data()), pixels.size() * 4);
      Check(image.good(), "cannot save capture");
    }
  };
  int queue = paced ? kqueue() : -1;
  Check(!paced || queue >= 0, "timer unavailable");
  double origin = host();
  for (int i = 0; i < n; ++i)
    @autoreleasepool
    {
      if (i >= 3)
        finish(i - 3);
      auto &f = frames[i];
      auto &v = shots[i];
      f.start = paced ? origin + i * 1000. / 120 : host();
      if (paced)
      {
        auto wait = static_cast<int64_t>((f.start - host()) * 1e6);
        if (wait > 0)
        {
          struct kevent timer{}, event{};
          EV_SET(&timer,
                 1,
                 EVFILT_TIMER,
                 EV_ADD | EV_ONESHOT,
                 NOTE_NSECONDS | NOTE_CRITICAL,
                 wait,
                 nullptr);
          Check(kevent(queue, &timer, 1, &event, 1, nullptr) == 1 && !(event.flags & EV_ERROR),
                "timer failed");
        }
        f.wake = host() - f.start;
      }
      auto begin = Clock::now();
      if (walk)
      {
        int steps = capture ? sampleStride : int(i >= warmup);
        for (int j = 0; j < steps; ++j)
          route.step(streets);
        v = {route.area, route.eye, route.look};
      }
      int slot = i % 3;
      h.Begin(slot);
      CameraData camera;
      camera.buildPerspective(v.fov, 1.6f, .044f, 180);
      camera.buildModelView(v.eye, v.look, {0, 1, 0});
      day.river.time =
          walk      ? (capture ? (i + 1) * sampleStride : std::max(0, i - warmup + 1)) / 120.f
          : capture ? .5f
                    : i / (sweep ? 48.f : 120.f);
      [h.draw setFog:day.haze(v.eye.y)];
      [h.draw setPlanarReflection:day.river];
      ctx.SetModelVisibility3D(day.visibility);
      [h.draw submitModelLights:base position:town::Zero rotation:town::Zero scale:town::One];
      ctx.DrawModel3D(base, town::Zero, town::Zero, town::One);
      if (test)
        f.trees = grove.draw(ctx, camera);
      auto encode = Clock::now();
      h.Encode(slot, camera);
      [h.commands[slot] commit];
      f.encode    = elapsed(encode);
      f.cpu       = elapsed(begin);
      f.draws     = h.draw.modelDrawCallCount;
      f.shadows   = h.draw.shadowDrawCallCount;
      auto lights = h.draw.lightStats;
      f.cached    = lights.directionalShadowReused;
      f.used      = lights.used;
      Check(f.draws && lights.enabled == 52 && !lights.invalid && !lights.dropped,
            "missing draws or lights");
      Check(i ? f.cached && !f.shadows : bool(f.shadows), "unexpected shadow cache state");
    }
  for (int i = n - 3; i < n; ++i)
    finish(i);
  if (paced)
    close(queue);
  rusage usage{};
  getrusage(RUSAGE_SELF, &usage);
  std::ofstream csv(out / "frames.csv");
  csv << "frame,area,cpu,encode,gpu,interval,latency,wake,draws,shadows,cached,lights,near,mid,far,"
         "billboard,instances,fading,file\n";
  for (int i = capture || sweep ? 0 : warmup; i < n - int(capture && !walk); ++i)
  {
    const auto &s = frames[i];
    csv << i << ',' << shots[i].name << ',' << s.cpu << ',' << s.encode << ',' << s.gpu << ','
        << s.gap << ',' << s.latency << ',' << s.wake << ',' << s.draws << ',' << s.shadows << ','
        << s.cached << ',' << s.used;
    for (int count : s.trees.trees)
      csv << ',' << count;
    csv << ',' << s.trees.instances << ',' << s.trees.fading << ',' << files[i] << '\n';
  }
  std::ofstream info(out / "run.csv");
  info << "device,mode,variant,collision_ms,load_ms,bytes,rss\n"
       << d.name.UTF8String << ',' << mode << ',' << variant << ',' << collision << ',' << loadMs
       << ',' << bytes << ',' << usage.ru_maxrss << '\n';
  Check(csv.good() && info.good(), "write failed");
  std::cerr << out.filename() << " load=" << loadMs << " ms, model=" << bytes
            << " B, RSS=" << usage.ru_maxrss << " B\n";
}
} // namespace
int main(int argc, char **argv)
{
  if (argc != 6)
    return 2;
  @autoreleasepool
  {
    auto d = MTLCreateSystemDefaultDevice();
    if (!d)
      return 77;
    try
    {
      Check(!strcmp(argv[3], "grove") || !strcmp(argv[3], "natural") || !strcmp(argv[3], "forks") ||
                !strcmp(argv[3], "split"),
            "specify split, forks, grove or natural");
      run(d, argv[1], argv[2], argv[3], argv[4], argv[5]);
    }
    catch (const std::exception &e)
    {
      fprintf(stderr, "%s\n", e.what());
      return 1;
    }
    [d release];
  }
}
