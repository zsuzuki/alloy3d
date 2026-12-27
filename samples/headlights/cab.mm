// A vehicle-mounted orthographic ray grid. Reuse the awning test's surface integrator.
#include "room.h"
#include <cstring>

using namespace room;
int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      require(argc == 4, "cab BASE PRIMARY OUTPUT");
      Metal  metal(fs::absolute(argv[0]).parent_path());
      World  world(metal, argv[1]);
      auto   pipeline = metal.pipeline(@"checkSurface");
      auto   primary  = read<simd_float4>(argv[2]);
      size_t n        = primary.size() / world.frames.size() / 2;
      require(n && primary.size() == n * world.frames.size() * 2,
              "one set of primary rays per tick");
      auto table = output(argv[3]);
      auto in    = metal.allocate(2 * n * sizeof(simd_float4));
      auto out   = metal.allocate(in.length);
      for (size_t t = 0; t < world.frames.size(); ++t)
      {
        @autoreleasepool
        {
          std::memcpy(in.contents, primary.data() + 2 * n * t, in.length);
          std::memset(out.contents, 0, out.length);
          auto cmd = [metal.queue commandBuffer];
          auto enc = [cmd computeCommandEncoder];
          world.bind(enc, world.frames[t], out);
          [enc setComputePipelineState:pipeline];
          [enc setBuffer:in offset:0 atIndex:8];
          [enc dispatchThreadgroups:MTLSizeMake(n, 1, 1)
              threadsPerThreadgroup:MTLSizeMake(pipeline.threadExecutionWidth, 1, 1)];
          [enc endEncoding];
          finish(cmd);
          table.write(static_cast<const char *>(out.contents), out.length);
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
