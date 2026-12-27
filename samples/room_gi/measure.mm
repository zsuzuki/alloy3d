// Keep capture, latency measurement and Instruments tracing in different processes.
#include "update.h"

using namespace room;

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      require(argc == 8,
              "measure SCENE_BASE MODEL_DIR direct|hybrid|8|32|... ane|gpu|cpu|auto "
              "export|bench|trace COUNT DIR");
      Path        base = argv[1], dir = argv[7];
      std::string kind = argv[3], task = argv[5];
      int         mode = kind == "direct"   ? directInput
                         : kind == "hybrid" ? sparseInput
                         : kind == "blur"   ? 256
                                            : std::stoi(kind);
      int         n    = std::stoi(argv[6]);
      require((mode == directInput || mode == sparseInput || (mode >= 8 && mode <= 32768)) &&
                  (task == "bench" || task == "export" || task == "trace") && n > 0 &&
                  fs::create_directory(dir),
              "expected valid mode, count and a new output directory");
      Metal  m(fs::absolute(argv[0]).parent_path());
      size_t initial = m.gpu.currentAllocatedSize;
      auto   start   = Clock::now();
      World  w(m, base);
      double loadScene = elapsed(start);
      size_t scene     = m.gpu.currentAllocatedSize;
      Update update(w, Path(argv[2]) / kind, argv[4], mode, kind == "blur");
      if (task == "export")
      {
        auto raw = output(dir / "field.f32"), packed = output(dir / "grid.bin");
        auto reference = output(dir / "input.f16");
        for (size_t i = 0; i < w.frames.size(); ++i)
        {
          update.evaluate(w.frames[i]);
          if (i == 0 && mode <= 0)
            reference.write(static_cast<const char *>(update.slabs.contents), update.slabs.length);
          for (float v : update.field)
            require(std::isfinite(v), "nonfinite field");
          raw.write(reinterpret_cast<const char *>(update.field.data()), values * sizeof(float));
          packed.write(reinterpret_cast<const char *>(update.packed.data()), update.packed.size());
        }
        std::cout << kind << " " << argv[4] << " " << w.frames.size() << " predictions"
                  << std::endl;
        return 0;
      }
      // An active room. Avoid constant inputs, candle-only and the trivial lights-off bypass.
      Frame current = w.frames.front();
      require(current.sliderCountXZ.y > 0, "first state must contain lamps");
      std::vector<Timing> records;
      constexpr int       warmup = 40;
      records.reserve(warmup + n);
      double cpu = 0;
      for (int i = -warmup; i < n; ++i)
      {
        if (!i)
          cpu = cpuMs();
        float phase             = float((i + warmup) % 120) / 60.f;
        current.sliderCountXZ.x = w.h.travel * (1.f - std::abs(phase - 1.f));
        records.push_back(update.evaluate(current));
      }
      cpu       = cpuMs() - cpu;
      auto rows = output(dir / "times.csv");
      rows << "i,input_ms,gpu_ms,predict_ms,pack_ms,update_ms\n";
      int index = -warmup;
      for (auto t : records)
        rows << index++ << ',' << t.input << ',' << t.gpu << ',' << t.predict << ',' << t.pack
             << ',' << t.total << '\n';
      auto   usage = output(dir / "usage.csv");
      rusage u{};
      require(getrusage(RUSAGE_SELF, &u) == 0, "missing peak memory");
      usage << "measured,cpu_ms,load_scene_ms,load_model_ms,initial_metal,scene_metal,peak_rss\n"
            << n << ',' << cpu << ',' << loadScene << ',' << update.load << ',' << initial << ','
            << scene << ',' << u.ru_maxrss << '\n';
      std::cout << kind << " " << argv[4] << " cpu_ms/step=" << cpu / n
                << " load_ms=" << update.load << std::endl;
      return 0;
    }
    catch (const std::exception &e)
    {
      std::cerr << e.what() << std::endl;
      return 1;
    }
  }
}
