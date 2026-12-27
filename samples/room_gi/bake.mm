// Training and test targets are produced by separate invocations, never by a model.
#include "room.h"

using namespace room;
int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      require(argc >= 6, "bake DATA_DIR OUTPUT_DIR RAYS SEED ROOM...");
      Path     base = argv[1], dir = argv[2];
      int      rays = std::stoi(argv[3]);
      unsigned seed = std::stoul(argv[4]);
      require(rays >= 8 && rays <= 262144 && (rays <= 16384 || rays % 16384 == 0) &&
                  fs::create_directory(dir),
              "use a fresh directory; use multiples of 16384 for high sample counts");
      const int passes = std::max(1, rays / 16384);
      Metal     metal(fs::absolute(argv[0]).parent_path());
      auto input = metal.allocate(24 * points * 2), field = metal.allocate(values * sizeof(float));
      auto log = output(dir / "bake.csv");
      log << "room,index,rays,seed,gpu_ms,red_mean,red_max\n";
      for (int i = 5; i < argc; i++)
      {
        @autoreleasepool
        {
          std::string key = argv[i];
          World       world(metal, base / key);
          auto   features = output(dir / (key + ".f16")), reference = output(dir / (key + ".f32"));
          double duration = 0;
          float  first    = 0;
          for (size_t j = 0; j < world.frames.size(); ++j)
          {
            @autoreleasepool
            {
              auto &frame = world.frames[j];
              // Rotate each partial Fibonacci sequence independently. Bound dispatch
              // duration even for the convergence check, and reduce in double precision.
              std::vector<double> accum(values);
              double              ms = 0;
              for (int part = 0; part < passes; ++part)
              {
                auto cmd = [metal.queue commandBuffer];
                if (!part)
                  world.encode(cmd, frame, input, sparseInput);
                world.encode(cmd, frame, field, rays / passes, seed + part * 1640531527u);
                ms += finish(cmd);
                auto partial = static_cast<const float *>(field.contents);
                for (size_t k = 0; k < values; ++k)
                  accum[k] += partial[k];
              }
              duration += ms;
              auto  *v    = static_cast<float *>(field.contents);
              double sum  = 0;
              float  peak = 0;
              for (size_t k = 0; k < values; ++k)
              {
                v[k] = float(accum[k] / passes);
                require(std::isfinite(v[k]), "nonfinite reference");
                if (k < points)
                {
                  sum += v[k];
                  peak = std::max(peak, v[k]);
                }
              }
              if (!j)
                first = sum / points;
              require(frame.sliderCountXZ.y > 0 || peak == 0, "unexpected light when switched off");
              features.write(static_cast<const char *>(input.contents), input.length);
              reference.write(static_cast<const char *>(field.contents), field.length);
              log << key << ',' << j << ',' << rays << ',' << seed << ',' << ms << ','
                  << sum / points << ',' << peak << '\n';
            }
          }
          require(first > 0, "no light at all for " + key);
          std::cout << key << " frames=" << world.frames.size() << " gpu_ms=" << duration
                    << " red_mean=" << first << std::endl;
        }
      }
      return 0;
    }
    catch (const std::exception &e)
    {
      std::cerr << e.what() << std::endl;
      return 1;
    }
  }
}
