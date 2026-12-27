// Matched captures and serial, same-frame measurements in the real Alloy3D pipeline.
#include "update.h"
#include "render.h"
#include <mach/mach_time.h>
#include <memory>

using namespace room;

namespace
{
int mask(const Frame &f)
{
  switch (int(f.sliderCountXZ.y))
  {
  case 0:
    return 0;
  case 1:
    return 2; // Only court202's candle has an independent single-light control.
  case 2:
    return 1;
  case 3:
    return 3;
  }
  throw std::runtime_error("bad lamp count");
}

void run(const Path &root, const Path &resources, const std::string &roomName,
         const std::string &method, const Path &out, int n, int period, bool paced)
{
  require(n >= 0 && (!paced || n) && period > 0 && fs::create_directory(out),
          "invalid arguments or reused output directory");
  const bool capture = n == 0, base = method == "base", reference = method == "reference";
  const bool direct = method == "direct", keys = method == "keys";
  const bool hybrid = method == "hybrid" || method.starts_with("hybrid-");
  require(!reference || capture, "do not time the offline reference");
  Metal                               metal(root / "bin");
  World                               world(metal, root / "test" / roomName);
  Renderer                            renderer(root, resources, roomName);
  std::unique_ptr<Update>             update;
  std::vector<float>                  offline;
  std::array<std::array<Bytes, 2>, 4> endpoints;
  if (reference || keys)
  {
    offline = read<float>(root / "refined" / (roomName + ".f32"));
    require(offline.size() == values * world.frames.size(), "reference length");
    if (keys)
    {
      for (size_t i = 0; i < world.frames.size(); ++i)
      {
        const auto &f = world.frames[i];
        float       t = f.sliderCountXZ.x / world.h.travel;
        if (mask(f) && (t < .001f || t > .999f))
          quantize(offline.data() + values * i, endpoints[mask(f)][t > .5f]);
      }
      std::vector<float>().swap(offline);
    }
  }
  else if (!base)
  {
    int k = direct             ? directInput
            : hybrid           ? sparseInput
            : method == "blur" ? 256
                               : std::stoi(method);
    require(direct || hybrid || (k >= 8 && k <= 8192), "unknown method");
    auto device = method.starts_with("hybrid-") ? method.substr(7) : "ane";
    update      = std::make_unique<Update>(
        world, root / "models" / (hybrid ? "hybrid" : method), device, k, method == "blur");
  }
  Bytes oracle(points * 8);
  auto  csv = output(out / "frames.csv");
  csv << "index,frame,mask,view,shift,update_ms,input_gpu_ms,predict_ms,pack_ms,upload_ms,render_"
         "gpu_ms,frame_ms,wake_ms,complete_ms,draws,lamps,image\n";
  mach_timebase_info_data_t scale{};
  mach_timebase_info(&scale);
  const double ticksPerMs = 1.e6 * scale.denom / scale.numer;
  uint64_t     epoch = 0, due = 0;
  auto         shot = [&](int index, int state, const Frame &f, int view, bool refresh, float phase)
  {
    @autoreleasepool
    {
      int  active = mask(f);
      Path file;
      if (capture)
        file = out / (roomName + "-" + std::to_string(state) + "-" + std::to_string(view) + "-" +
                      [NSUUID UUID].UUIDString.UTF8String + ".png");
      Timing                   cost;
      std::span<const uint8_t> texels;
      if (due)
        mach_wait_until(due);
      const double late  = due ? (double(mach_absolute_time()) - double(due)) / ticksPerMs : 0;
      auto         start = Clock::now();
      if (!base && active && refresh)
      {
        if (keys)
        {
          auto    &pair = endpoints[active];
          unsigned t    = unsigned(std::lround(256.f * f.sliderCountXZ.x / world.h.travel));
          require(pair[0].size() == oracle.size() && pair[1].size() == oracle.size() && t <= 256,
                  "invalid lighting keys");
          for (size_t i = 0; i < oracle.size(); ++i)
            oracle[i] = uint8_t(((256 - t) * pair[0][i] + t * pair[1][i] + 128) >> 8);
          texels     = oracle;
          cost.total = cost.pack = elapsed(start);
        }
        else if (reference)
        {
          quantize(offline.data() + values * state, oracle);
          texels = oracle;
        }
        else
        {
          cost   = update->evaluate(f);
          texels = update->packed;
        }
      }
      auto v = renderer.draw(
          f.sliderCountXZ.x, active, view, phase, texels, !base && active ? gain : 0, file);
      double ms       = elapsed(start);
      double complete = due ? (double(mach_absolute_time()) - double(due)) / ticksPerMs : ms;
      csv << index << ',' << state << ',' << active << ',' << view << ',' << f.sliderCountXZ.x
          << ',' << cost.total << ',' << cost.gpu << ',' << cost.predict << ',' << cost.pack << ','
          << v.upload << ',' << v.gpu << ',' << ms << ',' << late << ',' << complete << ','
          << v.draws << ',' << v.lights << ',' << file.filename().string() << '\n';
    }
  };
  if (capture)
  {
    int i = 0;
    for (size_t j = 0; j < world.frames.size(); ++j)
    {
      const auto &f       = world.frames[j];
      float       opening = f.sliderCountXZ.x / world.h.travel;
      if (mask(f) == 1)
      {
        if (std::abs(opening - .5f) > .001f && opening > .001f && opening < .999f)
          continue;
        for (int v : {0, 1, 3})
          shot(i++, int(j), f, v, true, 0);
      }
      else if (roomName == "court202" && opening > .999f)
      {
        for (int v : {1, 2})
          shot(i++, int(j), f, v, true, 0);
      }
    }
  }
  else
  {
    Frame         f      = world.frames.front();
    double        cpu    = 0;
    constexpr int warmup = 48;
    for (int i = -warmup; i < n; ++i)
    {
      if (!i)
        cpu = cpuMs();
      int  t       = i + warmup;
      bool refresh = t % period == 0;
      // Start a fixed timeline after initial resource warm-up. Keep every late tick
      // in the sample. With pacing, the door moves even when lighting is reused.
      if (paced && i >= -24)
      {
        if (i == -24)
          epoch = mach_absolute_time();
        due = epoch + uint64_t((i + 24) * (1000. / 120.) * ticksPerMs);
      }
      if (refresh || paced)
        f.sliderCountXZ.x = world.h.travel * (1.f - std::abs(float(t % 120) / 60.f - 1.f));
      shot(i, 0, f, 3, refresh, std::sin(t * .021f));
    }
    cpu = cpuMs() - cpu;
    output(out / "cpu.txt") << cpu / n << '\n';
  }
}
} // namespace

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      require(
          argc == 8 || (argc == 9 && std::string(argv[8]) == "--pace"),
          "play ROOT RESOURCES ROOM METHOD OUTPUT_DIR FRAMES(0=captures) UPDATE_PERIOD [--pace]");
      run(fs::absolute(argv[1]),
          argv[2],
          argv[3],
          argv[4],
          argv[5],
          std::stoi(argv[6]),
          std::stoi(argv[7]),
          argc == 9);
      return 0;
    }
    catch (const std::exception &e)
    {
      std::cerr << e.what() << std::endl;
      return 1;
    }
  }
}
