#include "../room_gi/room.h"

using namespace room;
int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      require(argc == 4, "surface SCENE_BASE RAYS OUTPUT");
      Metal metal(fs::absolute(argv[0]).parent_path());
      World world(metal, argv[1]);
      auto  pipeline = metal.pipeline(@"checkSurface");
      auto  primary  = read<simd_float4>(argv[2]);
      require(!primary.empty() && primary.size() % 2 == 0 && world.frames.size() == 2,
              "expected camera rays and two circuits");
      auto input = metal.allocate(primary.size() * sizeof(simd_float4));
      memcpy(input.contents, primary.data(), input.length);
      auto dest = metal.allocate(input.length);
      memset(dest.contents, 0, dest.length);
      auto cmd = [metal.queue commandBuffer];
      auto enc = [cmd computeCommandEncoder];
      world.bind(enc, world.frames[0], dest);
      [enc setComputePipelineState:pipeline];
      [enc setBuffer:input offset:0 atIndex:8];
      [enc dispatchThreadgroups:MTLSizeMake(primary.size() / 2, 1, 1)
          threadsPerThreadgroup:MTLSizeMake(pipeline.threadExecutionWidth, 1, 1)];
      [enc endEncoding];
      finish(cmd);
      auto file = output(argv[3]);
      file.write(static_cast<const char *>(dest.contents), dest.length);
      return 0;
    }
    catch (const std::exception &e)
    {
      std::cerr << e.what() << std::endl;
      return 1;
    }
  }
}
