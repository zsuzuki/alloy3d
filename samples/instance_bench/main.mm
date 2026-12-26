// Synthetic, deterministic placement load. Does not require a window or the town dataset.
#include "render_harness.h"
#include "../open_world/tree_lod.h"
#include <algorithm>
#include <charconv>
#include <chrono>
#include <cstring>
#include <memory>
#include <optional>
#include <fstream>
#include <iostream>

namespace
{
using Clock = std::chrono::steady_clock;
struct Options
{
  unsigned count = 10000, visible = 50, moving = 0, frames = 30, batch = 100000;
  bool     shadows = false, cull = true, pan = false, world = false, perspective = false;
  bool     indirect = false, gpuCull = false, verify = false, serial = false;
  std::optional<unsigned>     inside;
  std::string                 capture, treeLow;
  open_world::TreeLodSettings lod;
};

Options Parse(int argc, char **argv)
{
  Check(argc >= 3,
        "usage: alloy3d_instance_bench shaders model [--count N] [--batch N] [--visible % | "
        "--inside N] "
        "[--moving %] [--frames N] [--pan] [--perspective] [--world | --indirect | --gpu-cull "
        "[--verify]] [--shadows] "
        "[--no-cull] [--serial] "
        "[--tree-low file.glb [--tree-lod height] [--tree-band fraction]] [--capture file.bgra]");
  Options opt;
  bool    percent = false;
  for (int i = 3; i < argc; ++i)
  {
    const std::string_view arg    = argv[i];
    auto                   number = [&](unsigned min, unsigned max)
    {
      Check(++i < argc, "missing number");
      const char *first = argv[i], *end = first + std::strlen(first);
      unsigned    n      = 0;
      const auto  result = std::from_chars(first, end, n);
      Check(result.ec == std::errc{} && result.ptr == end && n >= min && n <= max,
            "invalid number");
      return n;
    };
    if (arg == "--count")
      opt.count = number(1, 100000);
    else if (arg == "--batch")
      opt.batch = number(1, 100000);
    else if (arg == "--visible")
    {
      percent     = true;
      opt.visible = number(0, 100);
    }
    else if (arg == "--inside")
      opt.inside = number(0, 100000);
    else if (arg == "--moving")
      opt.moving = number(0, 100);
    else if (arg == "--frames")
      opt.frames = number(1, 10000);
    else if (arg == "--tree-low" && i + 1 < argc)
      opt.treeLow = argv[++i];
    else if (arg == "--tree-lod" && i + 1 < argc)
      opt.lod.height = open_world::LodNumber(argv[++i]);
    else if (arg == "--tree-band" && i + 1 < argc)
      opt.lod.band = open_world::LodNumber(argv[++i]);
    else if (arg == "--perspective")
      opt.perspective = true;
    else if (arg == "--serial")
      opt.serial = true;
    else if (arg == "--verify")
      opt.verify = true;
    else if (arg == "--world" || arg == "--indirect" || arg == "--gpu-cull")
    {
      Check(!opt.world, "choose one instance mode");
      opt.world    = true;
      opt.gpuCull  = arg == "--gpu-cull";
      opt.indirect = opt.gpuCull || arg == "--indirect";
    }
    else if (arg == "--shadows")
      opt.shadows = true;
    else if (arg == "--no-cull")
      opt.cull = false;
    else if (arg == "--pan")
      opt.pan = true;
    else if (arg == "--capture" && i + 1 < argc)
      opt.capture = argv[++i];
    else
      throw std::invalid_argument("invalid option");
  }
  Check(!opt.inside || (!percent && *opt.inside <= opt.count),
        "invalid number of inside placements");
  Check(!opt.verify || opt.gpuCull, "--verify requires --gpu-cull");
  opt.lod.validate();
  Check(!opt.treeLow.empty() || !opt.lod.height, "--tree-lod requires --tree-low");
  Check(opt.treeLow.empty() || (!opt.shadows && opt.batch >= opt.count),
        "tree comparison requires one batch without shadows");
  Check(!opt.world || opt.treeLow.empty() || (opt.cull && opt.count >= 4096 && !opt.lod.band),
        "world-space trees require culling, at least 4096 instances and no dither");
  return opt;
}

// Every vertex stays inside a sphere around the model origin, including during rotation.
// The second grid is translated far outside both the camera and shadow frusta.
std::vector<Instance> Grid(MetalModel *model, unsigned count, unsigned visible, MetalModel *low,
                           open_world::TreeHeight &height)
{
  alloy3d::Bounds3D bounds;
  Check([model getBounds:&bounds] && bounds.isValid(), "invalid bounds");
  if (low)
  {
    Check(bounds.max.y > bounds.min.y, "tree must have height");
    height = {(bounds.max.y + bounds.min.y) * .5f, (bounds.max.y - bounds.min.y) * .5f};
    alloy3d::Bounds3D other;
    Check([low getBounds:&other] && other.isValid(), "invalid low tree bounds");
    bounds.include(other);
  }
  const float radius = simd_length(simd_max(simd_abs(bounds.min), simd_abs(bounds.max)));
  Check(std::isfinite(radius) && radius > 0, "empty model");
  const unsigned        width = unsigned(std::ceil(std::sqrt(count)));
  const float           pitch = 1.8f / width, scale = pitch * .46f / radius;
  std::vector<Instance> items(count);
  for (unsigned i = 0; i < count; ++i)
  {
    const bool inside = (uint64_t(i + 1) * visible / count) != (uint64_t(i) * visible / count);
    auto      &p      = items[i];
    p.position        = {
        (i % width + .5f) * pitch - .9f + (inside ? 0.f : 8.f), (i / width + .5f) * pitch - .9f, 0};
    p.scale    = {scale, scale, scale};
    p.rotation = {.27f, float(i % 71) * .075f, .08f};
    if (low)
    {
      // Stable variation independent of the chosen threshold, without tilting the trunk.
      p.scale *= .5f + .5f * float((i * 37) % 101) / 100.f;
      p.rotation.x = p.rotation.z = 0;
    }
  }
  return items;
}

struct TreeBatches
{
  open_world::TreeHeight height;
  std::vector<Instance>  nearTrees, farTrees;

  void select(const alloy3d::CameraData &camera, std::span<const Instance> items,
              const open_world::TreeLodSettings &lod)
  {
    nearTrees.clear();
    farTrees.clear();
    for (auto tree : items)
    {
      const auto weight = height.farWeight(camera, tree, lod);
      if (weight < 1)
      {
        tree.coverage = {0, 1 - weight};
        nearTrees.push_back(tree);
      }
      if (weight > 0)
      {
        tree.coverage = {1 - weight, 1};
        farTrees.push_back(tree);
      }
    }
  }
};

double Median(std::vector<double> &v)
{
  std::sort(v.begin(), v.end());
  return (v[(v.size() - 1) / 2] + v[v.size() / 2]) * .5;
}

void Run(id<MTLDevice> device, const char *shader, const char *file, const Options &opt)
{
  Harness                     h(device, shader, 1024);
  std::shared_ptr<MetalModel> model(h.Load(file), [](MetalModel *m) { [m release]; });
  std::shared_ptr<MetalModel> low;
  size_t                      lowTriangles = 0;
  if (!opt.treeLow.empty())
  {
    low.reset(h.Load(opt.treeLow), [](MetalModel *m) { [m release]; });
    for (ModelPart *part in low.get().parts)
    {
      Check(part.alphaMode != 2 && part.renderBounds.isValid(),
            "expected bounded opaque or mask tree");
      lowTriangles += part.indexCount / 3;
    }
    Check(lowTriangles, "empty low tree");
  }
  size_t triangles = 0, parts32 = 0;
  for (ModelPart *part in model.get().parts)
  {
    Check((!part.alphaMode || (low && part.alphaMode == 1)) && part.renderBounds.isValid(),
          "expected bounded OPAQUE parts (MASK allowed in tree test)");
    triangles += part.indexCount / 3;
    parts32 += part.indexType == MTLIndexTypeUInt32;
  }
  Check(triangles, "no triangles");
  Check(model.get().parts.count != 0, "missing parts");
  const auto  visible = opt.inside.value_or(opt.count * opt.visible / 100);
  const auto  moving  = opt.count * opt.moving / 100;
  TreeBatches trees;
  auto        items = Grid(model.get(), opt.count, visible, low.get(), trees.height);
  if (opt.world)
    Check([h.draw setWorldInstanceLibrary:h.library indirect:opt.indirect],
          "world instance pipeline unavailable");
  if (opt.gpuCull)
    Check([h.draw enableGPUInstanceCulling:h.library], "GPU instance culling unavailable");
  [h.draw setFrustumCulling:opt.cull];
  [h.draw setShadowCulling:opt.cull];
  if (opt.shadows)
  {
    [h.draw
        setDirectionalLight:(alloy3d::DirectionalLight3D{{-.4f, -.7f, -1}, {1, 1, 1}, .3f, .7f})];
    alloy3d::DirectionalShadow3D shadow;
    shadow.enabled = true;
    shadow.bounds  = {{-1, -1, -.6f}, {1, 1, .6f}};
    [h.draw setDirectionalShadow:shadow];
  }
  alloy3d::CameraData camera;
  if (opt.perspective)
    camera.buildPerspective(.62f, 1, .1f, 10);
  else
    camera.buildOrthographic(2, 1, .1f, 10);
  constexpr unsigned warmup   = 6;
  const auto         total    = warmup + opt.frames;
  size_t             expected = 0;
  for (unsigned i = 0; i < opt.count; i += opt.batch)
    if (!opt.cull || uint64_t(i) * visible / opt.count !=
                         uint64_t(std::min(i + opt.batch, opt.count)) * visible / opt.count)
      expected += model.get().parts.count;
  std::vector<double> update, submit, encode, gpu;
  auto                ms = [](auto duration)
  { return std::chrono::duration<double, std::milli>(duration).count(); };
  size_t pages[3]{}, verified = 0, verifiedIDs = 0;
  // GPUStartTime..GPUEndTime can overlap other buffers. Compare the rate
  // of completion as well, from the last warmup to the last measured frame.
  double         firstEnd = 0, lastEnd = 0;
  const unsigned depth   = opt.serial ? 1 : 3;
  auto           collect = [&](unsigned frame)
  {
    auto cmd = h.commands[frame % 3];
    [cmd waitUntilCompleted];
    Check(cmd.status == MTLCommandBufferStatusCompleted, "GPU command failed");
    if (frame + 1 == warmup)
      firstEnd = cmd.GPUEndTime;
    if (frame + 1 == total)
      lastEnd = cmd.GPUEndTime;
    if (opt.verify)
    {
      verifiedIDs = [h.draw verifyInstanceCulling:pages[frame % 3]];
      if (!opt.lod.height || low.get().parts.count == model.get().parts.count)
        Check(verifiedIDs == visible * model.get().parts.count, "unexpected visible ID count");
      ++verified;
    }
    if (frame >= warmup && cmd.GPUStartTime > 0 && cmd.GPUEndTime > cmd.GPUStartTime)
      gpu.push_back((cmd.GPUEndTime - cmd.GPUStartTime) * 1000);
  };
  for (unsigned f = 0; f < total; ++f)
    @autoreleasepool
    {
      if (f >= depth)
        collect(f - depth);
      const auto slot = f % 3;
      h.Begin(slot);
      const float x = opt.pan ? .06f * std::sin(f * .11f) : 0;
      if (opt.perspective)
        camera.buildModelView({.45f + x, .32f, 4}, {0, 0, 0}, {0, 1, 0});
      else
        camera.buildModelView({x, 0, 4}, {x, 0, 0}, {0, 1, 0});
      const auto start = Clock::now();
      for (unsigned i = 0; i < moving; ++i)
        items[i].rotation.y = float(i % 71) * .075f + f * .03f;
      if (opt.lod.height && !opt.gpuCull)
        trees.select(camera, items, opt.lod);
      const auto updated = Clock::now();
      if (opt.lod.height && opt.gpuCull)
        [h.draw drawModelInstances:model.get()
                         instances:items
                           treeLow:low.get()
                         threshold:opt.lod.height];
      else if (opt.lod.height)
      {
        if (!trees.nearTrees.empty())
          [h.draw drawModelInstances:model.get() instances:trees.nearTrees];
        if (!trees.farTrees.empty())
          [h.draw drawModelInstances:low.get() instances:trees.farTrees];
      }
      else
        for (unsigned i = 0; i < opt.count; i += opt.batch)
        {
          const std::span<const Instance> batch(items.data() + i,
                                                std::min(opt.batch, opt.count - i));
          [h.draw drawModelInstances:model.get() instances:batch];
        }
      const auto queued = Clock::now();
      h.Encode(slot, camera);
      const auto encoded = Clock::now();
      [h.commands[slot] commit];
      if (opt.verify)
      {
        const auto stats = [h.draw instanceReuse];
        Check(stats.gpuCulling, "GPU culling verification requires an eligible batch");
        pages[slot] = stats.cullingPage;
      }
      if (f >= warmup)
      {
        update.push_back(ms(updated - start));
        submit.push_back(ms(queued - updated));
        encode.push_back(ms(encoded - queued));
      }
    }
  for (unsigned f = total - depth; f < total; ++f)
    collect(f);
  const auto pixels = h.Read((total - 1) % 3);
  uint64_t   hash   = 14695981039346656037ULL;
  for (auto pixel : pixels)
    hash = (hash ^ pixel) * 1099511628211ULL;
  if (!opt.capture.empty())
  {
    Check(!std::filesystem::exists(opt.capture), "snapshot exists");
    std::ofstream image(opt.capture, std::ios::binary);
    image.write(reinterpret_cast<const char *>(pixels.data()), pixels.size() * sizeof(uint32_t));
    image.close();
    Check(bool(image), "cannot write snapshot");
  }
  auto       draws = [h.draw modelDrawCallCount], shadows = [h.draw shadowDrawCallCount];
  const auto reuse     = [h.draw instanceReuse];
  size_t     nearCount = opt.cull ? visible : opt.count, farCount = 0, blendCount = 0;
  if (opt.lod.height)
  {
    // Report the same CPU reference for both paths. No GPU readback in timed runs.
    if (opt.gpuCull)
      trees.select(camera, items, opt.lod);
    // The two synthetic grids are disjoint. Count the final selection outside
    // the timing loop, including both copies of a transition.
    const auto submitted = [&](const Instance &item) { return !opt.cull || item.position.x < 4; };
    nearCount            = std::count_if(trees.nearTrees.begin(), trees.nearTrees.end(), submitted);
    farCount             = std::count_if(trees.farTrees.begin(), trees.farTrees.end(), submitted);
    blendCount           = nearCount + farCount - (opt.cull ? visible : opt.count);
    Check(blendCount <= std::min(nearCount, farCount), "invalid tree selection");
    expected = (nearCount ? model.get().parts.count : 0) + (farCount ? low.get().parts.count : 0);
  }
  if (low && opt.world)
    Check(reuse.worldSpace && reuse.gpuCulling == opt.gpuCull, "tree selection unavailable");
  if (opt.gpuCull && low)
  {
    expected = model.get().parts.count + (opt.lod.height ? low.get().parts.count : 0);
    if (opt.verify)
      Check(verifiedIDs == nearCount * model.get().parts.count + farCount * low.get().parts.count,
            "unexpected visible tree IDs");
  }
  else if (reuse.gpuCulling)
    expected = ((opt.count + opt.batch - 1) / opt.batch) * model.get().parts.count;
  Check(draws == expected && shadows == (opt.shadows ? expected : 0), "unexpected draw counts");
  std::cout
      << "count,batch,inside,moving,pan,cull,shadows,parts,triangles,draws,shadow_draws,"
         "instance_bytes,"
         "frames,update_ms,submit_ms,encode_ms,gpu_samples,gpu_ms,pixel_hash,encode_p95_ms,"
         "gpu_p95_ms,reused_world,reused_base,world_space,visible_ids,perspective,"
         "indirect_draws,parts32,gpu_culling,verified_frames,in_flight,completion_ms,"
         "tree_height,tree_band,low_triangles,near_count,far_count,blend_count,draw_triangles\n"
      << opt.count << ',' << std::min(opt.count, opt.batch) << ',' << visible << ',' << moving
      << ',' << opt.pan << ',' << opt.cull << ',' << opt.shadows << ',' << model.get().parts.count
      << ',' << triangles << ',' << draws << ',' << shadows << ','
      << [h.draw memoryStats].instanceBufferBytes << ',' << opt.frames << ',' << Median(update)
      << ',' << Median(submit) << ',' << Median(encode) << ',' << gpu.size() << ',';
  if (!gpu.empty())
    std::cout << Median(gpu);
  // Median sorted each sample vector.
  std::cout << ',' << hash << ',' << encode[(encode.size() * 95 - 1) / 100] << ',';
  if (!gpu.empty())
    std::cout << gpu[(gpu.size() * 95 - 1) / 100];
  std::cout << ',' << reuse.worldTransforms << ',' << reuse.baseUniforms << ',' << reuse.worldSpace
            << ',';
  if (!reuse.gpuCulling)
    std::cout << reuse.visibleIDs;
  else if (opt.verify)
    std::cout << verifiedIDs;
  std::cout << ',' << opt.perspective << ',' << reuse.indirectDraws << ',' << parts32 << ','
            << reuse.gpuCulling << ',' << verified << ',' << depth << ',';
  if (firstEnd > 0 && lastEnd > firstEnd)
    std::cout << 1000 * (lastEnd - firstEnd) / opt.frames;
  std::cout << ',' << opt.lod.height << ',' << opt.lod.band << ',' << lowTriangles << ','
            << nearCount << ',' << farCount << ',' << blendCount << ','
            << nearCount * triangles + farCount * lowTriangles << '\n';
}
} // namespace

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    id<MTLDevice> device = nil;
    try
    {
      const auto opt = Parse(argc, argv);
      device         = MTLCreateSystemDefaultDevice();
      if (!device)
        return 77;
      Run(device, argv[1], argv[2], opt);
      [device release];
      return 0;
    }
    catch (const std::exception &e)
    {
      [device release];
      std::cerr << e.what() << '\n';
      return 1;
    }
  }
}
