// Offscreen comparison. Captures, timed walks and Instruments runs use separate invocations.
#include "render_harness.h"
#include "grove.h"
#include "route.h"
#include "viewpoints.h"
#include "worker.h"
#include <sys/event.h>
#include <sys/resource.h>
#include <unistd.h>
#include <iostream>

namespace
{
using namespace foliage;
using shop::Clock;
using shop::ms;
constexpr int warmup = 60, frames = 1200;
double        now() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-6; }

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

using shop::preset;
struct Shot
{
  View  view;
  float phase;
  bool  reset = false;
};
std::vector<Shot> stills()
{
  std::vector<Shot> shots{{preset("branches"), .5f}, {preset("underleaf"), .5f}};
  // Always between training times, also between the 9 baked keys.
  for (int t = 1; t < 128; t += 2)
    for (auto v : shop::viewpoints())
      shots.push_back({v, float(t) / shop::last});
  shots.push_back({preset("underleaf"), .5f, true});
  return shots;
}
std::vector<Shot> walk(const Path &pack, int period)
{
  // Keep only the shop segment of the existing walk, including collision at the threshold.
  town::Streets streets(pack / "quarter.glb");
  Route         route;
  int           skip = 0;
  while (simd_distance(route.eye, town::Vec{6.82f, route.eye.y, 1.3f}) > .001f)
  {
    Check(++skip + frames <= route.duration(), "shop segment missing");
    route.step(streets);
  }
  std::vector<Shot> shots(warmup, {{"start", route.eye, route.look}, 0});
  for (int i = 0; i < frames; ++i)
  {
    route.step(streets);
    Check(route.eye.x >= 6 && route.eye.x <= 18 && route.eye.z >= -10 && route.eye.z <= 2,
          "left shop volume");
    shots.push_back(
        {{route.area, route.eye, route.look}, float(i / period + 1) / (frames / period)});
  }
  return shots;
}
void waitUntil(int queue, double target)
{
  auto delay = int64_t((target - now()) * 1e6);
  if (delay <= 0)
    return;
  struct kevent timer{}, event{};
  EV_SET(
      &timer, 1, EVFILT_TIMER, EV_ADD | EV_ONESHOT, NOTE_NSECONDS | NOTE_CRITICAL, delay, nullptr);
  Check(kevent(queue, &timer, 1, &event, 1, nullptr) == 1 && !(event.flags & EV_ERROR),
        "timer failed");
}

struct Frame
{
  double      start = 0, wake = 0, cpu = 0, gpu = 0, interval = 0, latency = 0;
  shop::Cost  cost{};
  double      work = 0, upload = 0, wait = 0;
  size_t      draws = 0, shadows = 0, lights = 0;
  bool        cached = false;
  std::string file;
};
void run(id<MTLDevice> d, const Path &root, const std::string &mode, int period, const Path &out)
{
  Check(std::filesystem::create_directory(out), "use a new output directory");
  auto                pack    = root / "pack";
  bool                capture = !period;
  auto                shots   = capture ? stills() : walk(pack, period);
  int                 width   = capture ? 1600 : 2560;
  Harness             h(d,
                        (root / "release/shaders/shaders.metallib").c_str(),
                        width,
                        2,
                        true,
                        false,
                        width * 5 / 8,
                        true);
  Context             ctx{h.draw};
  Grove<MetalModel *> grove;
  auto                owners = [NSMutableArray array];
  auto                load   = [&](const Path &file)
  {
    auto m = h.Load(file);
    [owners addObject:m];
    [m release];
    Check(!m.textureLoadFailed, "missing texture");
    return m;
  };
  auto base = load(pack / "quarter.glb");
  Check(grove.load(pack, load) == 54, "expected a GRV2 pack");
  town::Daylight day;
  day.ibl.environment = std::filesystem::absolute(pack / day.ibl.environment).string();
  h.clearColor        = MTLClearColorMake(town::Sky.x, town::Sky.y, town::Sky.z, 1);
  h.post->set(day.post);
  [h.draw setModelMaterialDetail:day.detail];
  [h.draw setImageBasedLight:day.ibl];
  [h.draw setDirectionalShadow:day.shadow];
  [h.draw setModelLighting:day.lamps];
  [h.draw setModelTextureSampling:(ModelTextureSampling3D{8})];
  [h.draw setFrustumCulling:true];
  [h.draw setShadowCulling:true];

  auto               start = Clock::now();
  shop::Field        field(root, mode);
  double             loadMs = ms(start);
  shop::Worker       worker;
  shop::Bytes        bytes;
  bool               useGrid = mode != "base";
  const int          n       = int(shots.size());
  std::vector<Frame> data(n);
  double             previous = 0;
  auto               finish   = [&](int i)
  {
    auto c = h.commands[i % 3];
    [c waitUntilCompleted];
    Check(c.status == MTLCommandBufferStatusCompleted && c.GPUEndTime > c.GPUStartTime &&
              c.GPUEndTime >= previous,
          "GPU command or timestamps failed");
    auto &f    = data[i];
    f.gpu      = (c.GPUEndTime - c.GPUStartTime) * 1000;
    f.interval = previous ? (c.GPUEndTime - previous) * 1000 : 0;
    f.latency  = c.GPUEndTime * 1000 - f.start;
    previous   = c.GPUEndTime;
    if (capture)
    {
      auto pixels = h.Read(i % 3);
      Check(std::any_of(pixels.begin(), pixels.end(), [&](auto p) { return p != pixels[0]; }),
            "flat capture");
      f.file =
          std::string(shots[i].view.name) + "-" + [NSUUID UUID].UUIDString.UTF8String + ".bgra";
      std::ofstream image(out / f.file, std::ios::binary);
      image.write(reinterpret_cast<char *>(pixels.data()), pixels.size() * 4);
      Check(image.good(), "save failed");
    }
  };
  int queue = capture ? -1 : kqueue();
  Check(capture || queue >= 0, "timer unavailable");
  // Warm up model loading and the first prediction before starting the paced run.
  if (useGrid && !capture)
    field.evaluate(0, bytes);
  double origin = now();
  for (int i = 0; i < n; ++i)
    @autoreleasepool
    {
      if (i >= 3)
        finish(i - 3);
      auto &f = data[i];
      auto &s = shots[i];
      auto &v = s.view;
      f.start = capture ? now() : origin + i * 1000. / 120;
      if (!capture)
        waitUntil(queue, f.start);
      f.wake     = now() - f.start;
      auto begin = Clock::now();
      int  slot  = i % 3;
      h.Begin(slot);
      if (!i || s.phase != shots[i - 1].phase || s.reset)
      {
        [h.draw setDirectionalLight:shop::sun(s.phase)];
        if (useGrid)
        {
          if (capture)
          {
            if (s.reset)
              bytes.clear();
            else
              f.cost = field.evaluate(s.phase, bytes);
          }
          else if (i)
          {
            // Count late results. Only this controlled replay waits on a miss:
            // every measured frame must have identical direct and indirect sun angles.
            if (!worker.take(bytes, f.cost, f.work))
            {
              auto blocked = Clock::now();
              Check(worker.take(bytes, f.cost, f.work, true), "missing lighting request");
              f.wait = ms(blocked);
            }
          }
          auto stamp = Clock::now();
          [h.draw setDiffuseProbeGrid:(s.reset ? DiffuseProbeGrid3D{} : shop::settings())
                               texels:bytes];
          f.upload = ms(stamp);
        }
      }
      if (!capture && useGrid && i >= warmup - period && !(i % period) && i + period < n)
        worker.start(field, shots[i + period].phase);
      CameraData camera;
      camera.buildPerspective(v.fov, 1.6f, .044f, 180);
      camera.buildModelView(v.eye, v.look, {0, 1, 0});
      day.river.time = capture ? .5f : i / 120.f;
      [h.draw setFog:day.haze(v.eye.y)];
      [h.draw setPlanarReflection:day.river];
      ctx.SetModelVisibility3D(day.visibility);
      [h.draw submitModelLights:base position:town::Zero rotation:town::Zero scale:town::One];
      ctx.DrawModel3D(base, town::Zero, town::Zero, town::One);
      grove.draw(ctx, camera);
      h.Encode(slot, camera);
      [h.commands[slot] commit];
      f.cpu      = ms(begin);
      f.draws    = h.draw.modelDrawCallCount;
      f.shadows  = h.draw.shadowDrawCallCount;
      auto stats = h.draw.lightStats;
      f.cached   = stats.directionalShadowReused;
      f.lights   = stats.used;
      Check(f.draws && stats.enabled == 52 && !stats.invalid && !stats.dropped,
            "missing draws or lights");
      Check(f.cached == bool(i && s.phase == shots[i - 1].phase) && f.cached == !f.shadows,
            "unexpected shadow reuse");
    }
  for (int i = n - 3; i < n; ++i)
    finish(i);
  if (!capture)
    close(queue);
  rusage usage{};
  getrusage(RUSAGE_SELF, &usage);
  std::ofstream csv(out / "frames.csv");
  csv << "frame,view,phase,reset,cpu,gpu,interval,latency,wake,draws,shadows,cached,lights,predict,"
         "pack,work,upload,wait,file\n";
  for (int i = capture ? 0 : warmup; i < n; ++i)
  {
    auto &f = data[i];
    csv << i << ',' << shots[i].view.name << ',' << shots[i].phase << ',' << shots[i].reset << ','
        << f.cpu << ',' << f.gpu << ',' << f.interval << ',' << f.latency << ',' << f.wake << ','
        << f.draws << ',' << f.shadows << ',' << f.cached << ',' << f.lights << ','
        << f.cost.prediction << ',' << f.cost.pack << ',' << f.work << ',' << f.upload << ','
        << f.wait << ',' << f.file << '\n';
  }
  std::ofstream info(out / "run.csv");
  info << "device,mode,width,load_ms,rss\n"
       << d.name.UTF8String << ',' << mode << ',' << width << ',' << loadMs << ','
       << usage.ru_maxrss << '\n';
  Check(csv.good() && info.good(), "CSV write failed");
  std::cout << out.filename() << " " << d.name.UTF8String << " " << mode << " " << n
            << " frames, lighting setup " << loadMs << " ms\n";
}
} // namespace

int main(int argc, char **argv)
{
  if (argc != 5)
    return 2;
  std::string action = argv[3];
  if (action != "check" && action != "walk" && action != "stress")
    return 2;
  @autoreleasepool
  {
    auto d = MTLCreateSystemDefaultDevice();
    if (!d)
      return 77;
    try
    {
      run(d, argv[1], argv[2], action == "check" ? 0 : action == "walk" ? 12 : 1, argv[4]);
    }
    catch (const std::exception &e)
    {
      std::cerr << e.what() << '\n';
      return 1;
    }
    [d release];
  }
}
