// One process per loading mode: do not carry over the decoded texture cache.
#include "render_harness.h"
#include <sys/resource.h>
#include <unordered_set>
#include <charconv>
#include <fstream>
#include <iostream>

using Clock = std::chrono::steady_clock;

static void Run(id<MTLDevice> device, const char *shader, const char *asset, const char *snapshot,
                int layers)
{
  Harness       h(device, shader, 1024);
  const auto    start = Clock::now();
  auto          model = h.Load(asset);
  const double  load  = std::chrono::duration<double, std::milli>(Clock::now() - start).count();
  struct rusage usage{};
  Check(getrusage(RUSAGE_SELF, &usage) == 0, "getrusage failed");
  alloy3d::Bounds3D bounds;
  if ([model animationCount])
    [model setAnimationTime:.37f];
  Check([model getBounds:&bounds] && bounds.isValid(), "invalid bounds");
  alloy3d::CameraData camera;
  camera.buildPerspective(.8f, 1, .01f, 1000);
  camera.buildModelView({.55f, .7f, 1}, {0, 0, 0}, {0, 1, 0});
  camera.fitBounds(bounds);
  std::vector<double> gpu;
  Pixels              pixels;
  if (layers)
  {
    // Draw far to near so hidden surfaces cannot rely on submission order.
    std::vector<Instance> placements(layers);
    const auto            center = (bounds.min + bounds.max) * .5f;
    const auto            away   = (center - camera.getEyePosition()) * .2f;
    for (int i = 0; i < layers; ++i)
      placements[i].position = away * (float(layers - i - 1) / std::max(1, layers - 1));

    // Match the renderer's three pages. Read only the last completed image.
    auto collect = [&](int frame)
    {
      auto command = h.commands[frame % 3];
      [command waitUntilCompleted];
      Check(command.status == MTLCommandBufferStatusCompleted, "GPU command failed");
      if (frame >= 5)
        gpu.push_back((command.GPUEndTime - command.GPUStartTime) * 1000);
    };
    for (int frame = 0; frame < 35; ++frame)
      @autoreleasepool
      {
        if (frame >= 3)
          collect(frame - 3);
        int slot = frame % 3;
        h.Begin(slot);
        [h.draw drawModelInstances:model instances:placements];
        h.Encode(slot, camera);
        [h.commands[slot] commit];
      }
    for (int frame = 32; frame < 35; ++frame)
      collect(frame);
    pixels = h.Read(34 % 3);
  }
  else
    for (int i = 0; i < 35; ++i)
      @autoreleasepool
      {
        auto frame = h.Run(camera,
                           [&]
                           {
                             [h.draw drawModel:model
                                 position:{}
                                 rotation:{}
                                 scale:{1, 1, 1}
                                 color:{1, 1, 1, 1}];
                           });
        if (i >= 5)
          gpu.push_back(h.gpuMs);
        if (i == 5)
          pixels = std::move(frame);
      }
  Check(gpu.size() == 30 && *std::min_element(gpu.begin(), gpu.end()) > 0, "invalid GPU timings");
  Check(std::any_of(pixels.begin(), pixels.end(), [](uint32_t v) { return v != 0; }),
        "empty image");
  std::ofstream image(snapshot, std::ios::binary);
  image.write(reinterpret_cast<const char *>(pixels.data()), pixels.size() * sizeof(uint32_t));
  image.close();
  Check(bool(image), "cannot write comparison image");
  std::sort(gpu.begin(), gpu.end());
  uint64_t                   bufferBytes = 0, textureBytes = 0, triangles = 0;
  uint64_t                   vertexBytes = 0, indexBytes = 0;
  std::unordered_set<void *> seen;
  for (ModelPart *part in model.parts)
  {
    triangles += part.indexCount / 3;
    vertexBytes += part.vertexBuffer.length;
    indexBytes += part.indexBuffer.length;
    for (id<MTLResource> resource in [part resources])
      if (seen.insert((void *)resource).second)
      {
        if ([(id)resource conformsToProtocol:@protocol(MTLTexture)])
          textureBytes += resource.allocatedSize;
        else
          bufferBytes += resource.allocatedSize;
      }
  }
  std::cout << "{\"load_ms\":" << load << ",\"cache_hit\":" << int(model.geometryCacheHit)
            << ",\"peak_rss_bytes\":" << usage.ru_maxrss << ",\"buffer_bytes\":" << bufferBytes
            << ",\"vertex_bytes\":" << vertexBytes << ",\"index_bytes\":" << indexBytes
            << ",\"texture_bytes\":" << textureBytes << ",\"triangles\":" << triangles
            << ",\"layers\":" << layers
            << ",\"submitted_triangles\":" << triangles * std::max(1, layers) << ",\"draws\":" <<
      [h.draw modelDrawCallCount] << ",\"gpu_median_ms\":" << (gpu[14] + gpu[15]) / 2
            << ",\"gpu_p95_ms\":" << gpu[28] << "}\n";
  [model release];
}

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    if (argc != 4 && argc != 5)
      return 2;
    int layers = 0;
    if (argc == 5)
    {
      const char *end    = argv[4] + std::strlen(argv[4]);
      auto        result = std::from_chars(argv[4], end, layers);
      if (result.ec != std::errc{} || result.ptr != end || layers < 1 || layers > 256)
        return 2;
    }
    auto device = MTLCreateSystemDefaultDevice();
    if (!device)
      return 77;
    try
    {
      Run(device, argv[1], argv[2], argv[3], layers);
    }
    catch (const std::exception &e)
    {
      std::cerr << e.what() << '\n';
      [device release];
      return 1;
    }
    [device release];
  }
}
