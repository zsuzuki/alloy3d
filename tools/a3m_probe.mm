// CPU only: parsing, validation and geometry preparation. No texture decode or Metal work.
#import <Foundation/Foundation.h>
#include "a3m.h"
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>

namespace fs = std::filesystem;
using namespace alloy3d::a3m;

static bool Run(const fs::path &src, const fs::path &dir)
{
  const auto output = dir / "scene.a3m";
  if (!Convert(src, output))
    return false;
  std::vector<double> samples[3];
  double              initial = 0;
  for (int run = 0; run < 14; ++run)
    for (int step = 0; step < 3; ++step)
      @autoreleasepool
      {
        const int  mode  = (run + step) % 3;
        const auto start = std::chrono::steady_clock::now();
        {
          Document doc(mode == 1 ? output : src, mode == 2);
          auto    *data = doc.get();
          if (!data || (mode == 2 && doc.cached() != (run != 0)))
            return false;
          for (size_t n = 0; n < data->nodes_count; ++n)
          {
            const auto &node = data->nodes[n];
            if (!node.mesh)
              continue;
            for (size_t i = 0; i < node.mesh->primitives_count; ++i)
            {
              const auto &p = node.mesh->primitives[i];
              if (p.type != cgltf_primitive_type_triangles)
                continue;
              Geometry geometry;
              if (!doc.geometry(p, node.skin, geometry))
                return false;
            }
          }
        }
        const double ms =
            std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start)
                .count();
        if (run == 0 && mode == 2)
          initial = ms;
        if (run >= 3)
          samples[mode].push_back(ms);
      }
  for (auto &s : samples)
    std::sort(s.begin(), s.end());
  std::printf("%s glb_bytes=%llu a3m_bytes=%llu glb_ms=%.3f a3m_ms=%.3f cached_ms=%.3f "
              "first_cache_ms=%.3f\n",
              src.c_str(),
              static_cast<unsigned long long>(fs::file_size(src)),
              static_cast<unsigned long long>(fs::file_size(output)),
              samples[0][5],
              samples[1][5],
              samples[2][5],
              initial);
  return true;
}

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    // Exercise all four paths even for tiny models or an inherited zero budget.
    setenv("ALLOY3D_MODEL_CACHE_MIN_GEOMETRY_BYTES", "0", 1);
    unsetenv("ALLOY3D_MODEL_CACHE_MAX_BYTES");
    if (argc < 2)
      return 2;
    for (int i = 1; i < argc; ++i)
    {
      const auto dir = fs::temp_directory_path() / [NSUUID UUID].UUIDString.UTF8String;
      if (!fs::create_directory(dir))
        return 1;
      setenv("ALLOY3D_MODEL_CACHE_DIR", dir.c_str(), 1);
      const bool ok = Run(argv[i], dir);
      fs::remove_all(dir);
      if (!ok)
        return 1;
    }
  }
}
