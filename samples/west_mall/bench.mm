#include "blocks.h"
#include <sys/resource.h>
#include <fstream>
#include <iostream>

namespace
{
using namespace west_mall;
using Clock = std::chrono::steady_clock;

struct Shot
{
  double seconds;
  int    hour;
};

struct Options
{
  int               width = 2560, samples = 2, count = 360, warmup = 60, hour = 0;
  std::string       mode   = "cull";
  bool              verify = false;
  Path              capture;
  std::vector<Shot> shots;

  Options(int argc, char **argv)
  {
    Check(argc >= 3, "usage: alloy3d_west_mall_bench shaders.metallib Resources [options]");
    for (int i = 3; i < argc; ++i)
    {
      std::string key = argv[i];
      if (key == "--verify")
      {
        verify = true;
        continue;
      }
      Check(++i < argc, "expected option value");
      std::string value = argv[i];
      if (key == "--mode")
        mode = value;
      else if (key == "--width")
        width = std::stoi(value);
      else if (key == "--msaa")
        samples = std::stoi(value);
      else if (key == "--frames")
        count = std::stoi(value);
      else if (key == "--warmup")
        warmup = std::stoi(value);
      else if (key == "--hour")
        hour = std::stoi(value);
      else if (key == "--capture")
      {
        capture = value;
        verify  = true;
      }
      else if (key == "--shots")
      {
        auto     data = [NSData dataWithContentsOfFile:@(argv[i])];
        NSArray *list =
            data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        Check([list isKindOfClass:NSArray.class] && list.count, "missing shots");
        for (NSArray *row in list)
        {
          Check([row isKindOfClass:NSArray.class] && row.count == 3 && [row[1] intValue] == 0,
                "expected tour [time, 0, hour]");
          Shot shot{[row[0] doubleValue], [row[2] intValue]};
          Check(shot.seconds >= 0 && shot.seconds <= 305 && shot.hour >= 0 && shot.hour <= 2,
                "invalid tour shot");
          shots.push_back(shot);
        }
      }
      else
        throw std::runtime_error("unknown option " + key);
    }
    Check(mode == "reference" || mode == "cull" || mode == "hiz" || mode == "blocks",
          "invalid mode");
    Check(width >= 320 && width <= 5120 && width % 8 == 0 && (samples == 2 || samples == 4) &&
              hour >= 0 && hour <= 2,
          "invalid view settings");
    if (!shots.empty())
      count = int(shots.size());
    Check(count > 0 && count <= 100000 && warmup >= 0 && warmup <= 10000, "invalid frame count");
  }
  Shot at(int i) const
  {
    const int k = i < warmup ? i * count / warmup : i - warmup;
    return shots.empty() ? Shot{k * 305. / count, hour} : shots[k];
  }
};

double Millis(Clock::time_point t)
{
  return std::chrono::duration<double, std::milli>(Clock::now() - t).count();
}

struct Frame
{
  double   submit, encode, gpu, interval;
  size_t   hidden, draws, shadows, lights, before, after;
  uint64_t hash = 0;
};

void Replay(id<MTLDevice> device, const Options &options, const char *shaders, const Path &root)
{
  std::ofstream output;
  if (!options.capture.empty())
  {
    Check(!std::filesystem::exists(options.capture), "capture already exists");
    output.open(options.capture, std::ios::binary);
    Check(output.good(), "cannot create capture");
  }
  Harness h(
      device, shaders, options.width, options.samples, true, false, options.width * 5 / 8, true);
  [h.draw setFrustumCulling:options.mode != "reference"];
  [h.draw setShadowCulling:options.mode != "reference"];
  auto       start = Clock::now();
  Scene      scene(h, root, options.mode == "hiz");
  double     load = Millis(start);
  Blocks     blocks;
  const bool split = options.mode == "blocks";
  if (split)
  {
    start = Clock::now();
    blocks.build(scene);
    std::cerr << "prepare_ms=" << Millis(start) << " blocks=" << blocks.blockCount
              << " u16_parts=" << blocks.narrow << " u32_parts=" << blocks.wide << "\n";
  }
  std::cerr << device.name.UTF8String << " mode=" << options.mode
            << " models=" << scene.owners.count << " walls=" << scene.walls.faces.size()
            << " load_ms=" << load << "\n";

  const int          n = options.count + options.warmup;
  std::vector<Frame> results(n);
  double             previous = 0;
  auto               finish   = [&](int i)
  {
    auto command = h.commands[i % 3];
    [command waitUntilCompleted];
    Check(command.status == MTLCommandBufferStatusCompleted &&
              command.GPUEndTime > command.GPUStartTime && command.GPUEndTime >= previous,
          "render failed or GPU timings missing");
    auto &s    = results[i];
    s.gpu      = (command.GPUEndTime - command.GPUStartTime) * 1000;
    s.interval = previous ? (command.GPUEndTime - previous) * 1000 : 0;
    previous   = command.GPUEndTime;
    if (i >= options.warmup && options.verify)
    {
      auto pixels = h.Read(i % 3);
      s.hash      = 14695981039346656037ULL;
      for (auto pixel : pixels)
        s.hash = (s.hash ^ pixel) * 1099511628211ULL;
      if (output.is_open())
      {
        output.write(reinterpret_cast<const char *>(pixels.data()), pixels.size() * 4);
        Check(output.good(), "cannot write capture");
      }
    }
  };
  for (int i = 0; i < n; ++i)
    @autoreleasepool
    {
      int slot = i % 3;
      if (i >= 3)
        finish(i - 3);
      const auto shot  = options.at(i);
      auto      &s     = results[i];
      auto       begin = Clock::now();
      h.Begin(slot);
      auto camera   = scene.update(shot.seconds, shot.hour);
      s.submit      = Millis(begin);
      begin         = Clock::now();
      blocks.before = blocks.after = 0;
      h.Encode(slot, camera, {}, nullptr, split ? &blocks : nullptr);
      [h.commands[slot] commit];
      s.encode  = Millis(begin);
      s.hidden  = scene.hidden;
      s.before  = blocks.before;
      s.after   = blocks.after;
      s.draws   = h.draw.modelDrawCallCount;
      s.shadows = h.draw.shadowDrawCallCount;
      s.lights  = h.draw.lightStats.used;
      Check(s.draws && s.shadows, "missing color or shadow draws");
    }
  for (int i = std::max(n - 3, 0); i < n; ++i)
    finish(i);
  rusage usage{};
  getrusage(RUSAGE_SELF, &usage);
  std::cerr << "peak_rss_bytes=" << usage.ru_maxrss << "\n";
  std::cout << "frame,seconds,hour,draws,shadows,lights,hidden,submit_ms,encode_ms,gpu_ms,interval_"
               "ms,pixel_hash,eligible_triangles,kept_triangles\n";
  for (int i = options.warmup; i < n; ++i)
  {
    auto        shot = options.at(i);
    const auto &s    = results[i];
    std::cout << i - options.warmup << ',' << shot.seconds << ',' << shot.hour << ',' << s.draws
              << ',' << s.shadows << ',' << s.lights << ',' << s.hidden << ',' << s.submit << ','
              << s.encode << ',' << s.gpu << ',' << s.interval << ',' << s.hash << ',' << s.before
              << ',' << s.after << '\n';
  }
}
} // namespace

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      Options options(argc, argv);
      auto    device = [MTLCreateSystemDefaultDevice() autorelease];
      if (!device)
        return 77;
      Replay(device, options, argv[1], std::filesystem::absolute(argv[2]));
    }
    catch (const std::exception &error)
    {
      std::cerr << error.what() << '\n';
      return 1;
    }
  }
  return 0;
}
