// 120 Hz offscreen rendering with separate, non-blocking probe transport.
#include "street.h"
#include "transport.h"
#include <mach/mach_time.h>

namespace van
{
using namespace room;
constexpr int    warm = 48, hz = 120;
constexpr Camera view = {{-34.7f, .96f, 6.7f}, {-25.f, 1.1f, 4.5f}, .85f};

struct Observation
{
  int      tick, lo, hi, q;
  float    x, at;
  double   age, draw, elapsed, late, complete;
  DrawTime gpu;
};

void interpolate(Bytes &dest, const uint8_t *prev, const uint8_t *next, int weight)
{
  for (size_t k = 0; k < dest.size(); ++k)
    dest[k] = uint8_t(((256 - weight) * prev[k] + weight * next[k] + 128) >> 8);
}

void run(const Path &out, const Path &res, const Path &models, const Path &dir, std::string method,
         int period, std::string policy, int loops, std::string route, bool audit)
{
  bool base = method == "base", keys = method == "keys",
       gpu = method == "blur" || method == "blur32", async = policy != "sync",
       adaptive = policy == "adaptive", lead = policy == "lead" || adaptive;
  require((base || keys || gpu || method == "ane" || method == "cpu") &&
              (lead || policy == "sync" || policy == "hold") &&
              (period == 1 || period == 2 || period == 4) && (route == "van" || route == "stop") &&
              loops >= 1 && loops <= 30 && (!(base || keys) || (period == 1 && !async)) &&
              (!audit || (!base && loops == 1)),
          "bad run configuration");
  require(fs::create_directory(dir), "need a new run directory");
  auto frames = read<Frame>(out / "scene" / (route + ".states"));
  int  n      = int(frames.size());
  require(n == (route == "van" ? 360 : 480), "unexpected route");
  Street                     street(out, res, 1280, 720);
  std::unique_ptr<Metal>     metal;
  std::unique_ptr<World>     world;
  std::unique_ptr<Update>    update;
  std::unique_ptr<Transport> stream;
  Bytes                      baked;
  if (keys)
  {
    baked = read<uint8_t>(out / "reference/keys.bin");
    require(baked.size() == 31 * points * 8, "bad fixed-route key count");
  }
  else if (!base)
  {
    metal    = std::make_unique<Metal>(out / "bin");
    world    = std::make_unique<World>(*metal, out / "scene" / route);
    int rays = method == "blur32" ? 32 : 256;
    update =
        std::make_unique<Update>(*world, models / "hybrid", method, gpu ? rays : sparseInput, gpu);
    stream = std::make_unique<Transport>(*update, frames.front(), async, n * loops + warm);
  }
  std::vector<Observation> results;
  results.reserve(n * loops + warm);
  Bytes                     blended(points * 8);
  Bytes                     replay(audit ? n * points * 8 : 0);
  Ready                     before, after;
  mach_timebase_info_data_t scale{};
  mach_timebase_info(&scale);
  double   ticksPerMs = 1.e6 * scale.denom / scale.numer;
  uint64_t epoch      = 0;
  double   cpu        = 0;
  float    lastStep   = 0;
  bool     burst      = false;
  for (int i = -warm; i < n * loops; ++i)
  {
    @autoreleasepool
    {
      // Two dozen paced wakeups before collecting statistics. Avoid allocating logs
      // or reading back pixels anywhere in the measured interval.
      if (i == -24)
        epoch = mach_absolute_time();
      if (i == -12 && loops > 1)
        output(dir / "started") << "paced warmup\n";
      uint64_t due = epoch ? epoch + uint64_t((i + 24) * (1000. / hz) * ticksPerMs) : 0;
      if (due)
        mach_wait_until(due);
      if (!i)
        cpu = cpuMs();
      const double late  = due ? (double(mach_absolute_time()) - double(due)) / ticksPerMs : 0;
      auto         start = Clock::now();
      int          t     = std::max(0, i) % n;
      auto         state = frames[t];
      float        x     = state.sliderCountXZ.x * 2.f - 9.f;
      Observation  a{};
      a.tick = i;
      a.x    = x;
      a.at   = x;
      std::span<const uint8_t> data;
      if (keys)
      {
        // The precomputed track is sampled every metre. The last segment is 11/12 m.
        float u    = std::clamp((-9.f - x) * 12.f, 0.f, 359.f);
        int   k    = std::min(29, int(u / 12.f));
        auto  left = baked.data() + k * blended.size();
        interpolate(blended,
                    left,
                    left + blended.size(),
                    int(std::lround((u - k * 12) * 256 / (k == 29 ? 11 : 12))));
        data = blended;
      }
      else if (stream)
      {
        int  look    = lead ? period : 0;
        bool refresh = i % period == 0;
        // Cruise speed is known at entry. Only past and current poses are available.
        float dx = t ? state.sliderCountXZ.x - frames[t - 1].sliderCountXZ.x : -5.f / hz;
        if (i < 0)
          dx = 0;
        if (adaptive)
        {
          // A large change of velocity invalidates the forecast. Request each pose
          // until we rejoin the usual cadence. dx is measured in half-scale units.
          if (refresh)
            burst = false;
          if (t && std::abs(dx - lastStep) * 2.f * hz > 2.f)
            burst = true;
          if (burst)
          {
            refresh = true;
            look    = 1;
          }
          lastStep = dx;
        }
        if (refresh && look)
        {
          state.sliderCountXZ.x += dx * look;
          state.lamps[0].x += dx * look;
          state.lamps[2].x += dx * look;
        }
        auto result = stream->step(i, i + look, refresh ? &state : nullptr);
        if (result != after)
        {
          before = after;
          after  = result;
        }
        int weight = 256;
        if (lead && before && before->target < after->target && i < after->target)
          weight =
              std::clamp((i - before->target) * 256 / (after->target - before->target), 0, 256);
        a.lo  = weight == 256 ? after->tick : before->tick;
        a.hi  = after->tick;
        a.q   = weight;
        a.at  = after->x;
        a.age = (i - a.hi) * 1000. / hz;
        data  = after->grid;
        if (weight != 256)
        {
          auto *prev = before->grid.data(), *next = after->grid.data();
          interpolate(blended, prev, next, weight);
          data = blended;
          a.at = before->x + (after->x - before->x) * (weight / 256.f);
        }
      }
      auto render = Clock::now();
      a.gpu       = street.draw(view, x, true, base ? 0.f : gridRange, data);
      a.draw      = elapsed(render);
      a.elapsed   = elapsed(start);
      a.late      = late;
      a.complete  = due ? (double(mach_absolute_time()) - double(due)) / ticksPerMs : a.elapsed;
      results.push_back(a);
      if (audit && i >= 0)
        std::memcpy(replay.data() + i * points * 8, data.data(), points * 8);
    }
  }
  // Drain once for the complete job count and CPU cost, outside all frame timings.
  if (stream)
    stream->drain();
  double drain = cpuMs();
  rusage usage{};
  require(getrusage(RUSAGE_SELF, &usage) == 0, "getrusage");
  if (stream)
    stream->write(dir);
  if (audit)
    output(dir / "grid.bin").write(reinterpret_cast<const char *>(replay.data()), replay.size());
  output(dir / "usage.csv") << "frames,cpu_ms,peak_rss\n"
                            << n * loops << ',' << drain - cpu << ',' << usage.ru_maxrss << '\n';
  auto log = output(dir / "frames.csv");
  log << "tick,x,lo,hi,q,at,source_age_ms,draw_ms,frame_ms,wake_ms,complete_ms,upload_ms,submit_ms,"
         "render_gpu_ms,draws\n";
  for (auto &v : results)
  {
    log << v.tick << ',' << std::setprecision(10) << v.x << ',' << v.lo << ',' << v.hi << ',' << v.q
        << ',' << v.at << ',' << v.age << ',' << v.draw << ',' << v.elapsed << ',' << v.late << ','
        << v.complete << ',' << v.gpu.upload << ',' << v.gpu.submit << ',' << v.gpu.gpu << ','
        << v.gpu.draws << '\n';
  }
}
} // namespace van

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      room::require(argc == 10 || (argc == 11 && std::string(argv[10]) == "--audit"),
                    "drive OUT RES MODELS LOGDIR base|keys|blur32|blur|ane|cpu PERIOD "
                    "sync|hold|lead|adaptive "
                    "LOOPS van|stop [--audit]");
      van::run(argv[1],
               argv[2],
               argv[3],
               argv[4],
               argv[5],
               std::stoi(argv[6]),
               argv[7],
               std::stoi(argv[8]),
               argv[9],
               argc == 11);
      return 0;
    }
    catch (const std::exception &e)
    {
      std::cerr << e.what() << std::endl;
      return 1;
    }
  }
}
