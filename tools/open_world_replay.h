#pragma once
#include "../samples/open_world/world.h"
#include "../tests/render_harness.h"
#include <bit>
#include <fstream>
#include <iomanip>
#include <optional>
#include <thread>
#include <unordered_set>

namespace open_world
{
// File names, unlike Metal handles, are stable across runs and asynchronous loads.
struct ReplayAsset
{
  std::string name;
  MetalModel *model;
  bool        farCell = name.ends_with("_far.glb");
  ReplayAsset(Harness &h, const std::filesystem::path &path)
      : name(path.filename().string()), model(h.Load(path))
  {
  }
  bool GetBounds(alloy3d::Bounds3D &bounds) const { return [model getBounds:&bounds]; }
  ~ReplayAsset() { [model release]; }
  ReplayAsset(const ReplayAsset &)            = delete;
  ReplayAsset &operator=(const ReplayAsset &) = delete;
};

struct ReplayOptions
{
  TreeLodSettings         trees;
  float                   fovy = .95f;
  std::optional<unsigned> captureFrame;
  std::filesystem::path   farRoot;
};

inline void Replay(Harness &h, const char *root, const char *prefix, unsigned frames, bool verify,
                   bool passes, const ReplayOptions &options, const alloy3d::ModelShaderPtr &water,
                   const alloy3d::ModelShaderPtr &grass)
{
  using Scene = World<ReplayAsset>;
  using Clock = std::chrono::steady_clock;
  auto ms     = [](auto duration)
  { return std::chrono::duration<double, std::milli>(duration).count(); };
  std::ofstream csv(std::string(prefix) + ".csv");
  Check(bool(csv), "cannot create replay CSV");
  csv << std::setprecision(9)
      << "frame,seconds,x,y,z,yaw,resident,loaded,evicted,detail_cells,far_cells,placements,"
         "instances,shadow_only,draws,shadow_draws,update_ms,settle_ms,gather_ms,submit_ms,"
         "encode_ms,gpu_ms,placement_hash,pixel_hash,tree_height,tree_band,tree_shadow_m,fovy,"
         "tree_near,tree_far,tree_blend,tree_shadow_near,tree_shadow_far,"
         "far_grid,far_instances,far_parts,far_triangles,far_resource_bytes,far_placement_bytes,"
         "instance_bytes\n";
  using Timings = alloy3d::metal::PassTimings;
  std::unique_ptr<Timings> timings[3];
  std::ofstream            intervals;
  if (passes)
  {
    intervals.open(std::string(prefix) + "-passes.csv");
    Check(bool(intervals), "cannot create pass CSV");
    intervals << std::setprecision(9) << "frame,pass,status,span_ms,vertex_ms,fragment_ms\n";
    for (auto &slot : timings)
      slot = std::make_unique<Timings>(h.device);
  }
  Scene world(
      root,
      [&](const auto &path)
      {
        @autoreleasepool
        {
          return std::make_shared<ReplayAsset>(h, path);
        }
      },
      options.farRoot);
  world.SetTreeLod(options.trees);
  size_t                     farBytes       = 0;
  const auto                 placementBytes = world.FarPlacementBytes();
  std::unordered_set<void *> seen;
  for (const auto &asset : world.Models())
    if (asset->farCell)
      for (ModelPart *part in asset->model.parts)
        for (auto resource : [part resourceFootprints])
          if (seen.insert(resource.identity).second)
            farBytes += resource.bytes;
  struct Batch
  {
    const ReplayAsset                      *asset;
    std::span<const alloy3d::ModelInstance> instances;
    alloy3d::ModelVisibility3D              visibility;
    Scene::Style                            style;
  };
  std::vector<Batch> batches;
  struct Sample
  {
    float                     time, yaw;
    simd_float3               eye;
    Scene::Stream::Statistics stream;
    Scene::FrameStats         scene;
    size_t                    instances, shadowOnly, draws, shadows;
    size_t                    farParts, farTriangles, instanceBytes;
    double                    update, settle, gather, submit, encode;
    uint64_t                  placements;
  } samples[3]{};
  constexpr uint64_t seed = 14695981039346656037ULL;
  auto mix     = [](uint64_t &hash, uint32_t value) { hash = (hash ^ value) * 1099511628211ULL; };
  auto collect = [&](unsigned frame)
  {
    const auto  slot = frame % 3;
    const auto &s    = samples[slot];
    auto        cmd  = h.commands[slot];
    [cmd waitUntilCompleted];
    Check(cmd.status == MTLCommandBufferStatusCompleted, "replay GPU command failed");
    if (passes)
    {
      const auto            results = timings[slot]->resolve();
      constexpr const char *names[] = {
          "directional", "reflection", "scene", "transparent", "composite"};
      static_assert(std::size(names) == Timings::Count);
      for (size_t i = 0; i < results.size(); ++i)
      {
        const auto &r = results[i];
        intervals << frame << ',' << names[i] << ',' << r.status << ',';
        if (std::string_view(r.status) == "ok")
          intervals << r.spanMs << ',' << r.vertexMs << ',' << r.fragmentMs;
        else
          intervals << ",,";
        intervals << '\n';
      }
    }
    csv << frame << ',' << s.time << ',' << s.eye.x << ',' << s.eye.y << ',' << s.eye.z << ','
        << s.yaw << ',' << s.stream.resident << ',' << s.stream.loaded << ',' << s.stream.evicted
        << ',' << s.scene.detailCells << ',' << s.scene.farCells << ',' << s.scene.placements << ','
        << s.instances << ',' << s.shadowOnly << ',' << s.draws << ',' << s.shadows << ','
        << s.update << ',' << s.settle << ',' << s.gather << ',' << s.submit << ',' << s.encode
        << ',';
    if (cmd.GPUStartTime > 0 && cmd.GPUEndTime > cmd.GPUStartTime)
      csv << (cmd.GPUEndTime - cmd.GPUStartTime) * 1000;
    csv << ',';
    if (verify)
    {
      uint64_t   pixels = seed;
      const auto image  = h.Read(slot);
      for (auto pixel : image)
        mix(pixels, pixel);
      if (options.captureFrame == frame)
      {
        const auto path = std::string(prefix) + "-" + std::to_string(frame) + ".bgra";
        Check(!std::filesystem::exists(path), "replay snapshot exists");
        std::ofstream file(path, std::ios::binary);
        file.write(reinterpret_cast<const char *>(image.data()), image.size() * sizeof(uint32_t));
        file.close();
        Check(bool(file), "cannot save replay snapshot");
      }
      csv << s.placements << ',' << pixels;
    }
    else
      csv << ',';
    csv << ',' << options.trees.height << ',' << options.trees.band << ','
        << options.trees.shadowDistance << ',' << options.fovy << ',' << s.scene.treeNear << ','
        << s.scene.treeFar << ',' << s.scene.treeBlend << ',' << s.scene.shadowNear << ','
        << s.scene.shadowFar << ',' << world.FarGrid() << ',' << s.scene.farInstances << ',';
    if (verify)
      csv << s.farParts << ',' << s.farTriangles;
    else
      csv << ',';
    csv << ',' << farBytes << ',' << placementBytes << ',' << s.instanceBytes << '\n';
  };
  for (unsigned frame = 0; frame < frames; ++frame)
    @autoreleasepool
    {
      if (frame >= 3)
        collect(frame - 3);
      const auto slot = frame % 3;
      h.Begin(slot);
      auto &s            = samples[slot];
      s                  = {};
      constexpr float dt = 1.f / 60;
      s.time             = float(frame) / 60;
      s.eye              = world.landscape.Tour(100 * s.time, s.yaw);
      alloy3d::CameraData camera;
      camera.buildPerspective(options.fovy, float(h.size) / h.colors[slot].height, .25f, 7500);
      camera.buildModelView(s.eye,
                            s.eye + simd_float3{std::sin(s.yaw), std::sin(-.06f), -std::cos(s.yaw)},
                            {0, 1, 0});
      alloy3d::DirectionalShadow3D shadow;
      shadow.enabled    = true;
      shadow.resolution = 1024;
      shadow.bounds     = {s.eye - simd_float3{180, 45, 180}, s.eye + simd_float3{180, 65, 180}};
      shadow.stabilize  = true;
      [h.draw setDirectionalShadow:shadow];

      const auto start = Clock::now();
      world.Update(s.eye, dt);
      const auto updated = Clock::now();
      s.update           = ms(updated - start);
      // Drain integrations without advancing scheduling, animation or the route.
      if (world.Stats().pending)
      {
        do
        {
          Check(Clock::now() - updated < std::chrono::seconds(15), "replay streaming timed out");
          std::this_thread::sleep_for(std::chrono::microseconds(100));
          world.Update(s.eye, 0);
        } while (world.Stats().pending);
        s.settle = ms(Clock::now() - updated);
      }
      s.stream = world.Stats();
      Check(!s.stream.failed && s.stream.resident, "replay asset loading failed");
      const auto gather = Clock::now();
      batches.clear();
      world.Draw(camera,
                 [&](const auto &asset, auto instances, auto visibility, auto style)
                 { batches.push_back({asset.get(), instances, visibility, style}); });
      const auto submit = Clock::now();
      for (const auto &b : batches)
      {
        [h.draw setModelWind:Scene::Wind(b.style, s.time)];
        [h.draw setModelShader:b.style == Scene::Water   ? water
                               : b.style == Scene::Grass ? grass
                                                         : nullptr
                    parameters:(simd_float4{s.time, 0, 0, 0})];
        [h.draw setModelHighlight:(alloy3d::ModelHighlight3D{b.style == Scene::Water ? .55f : 0.f,
                                                             80})];
        [h.draw setModelVisibility:b.visibility];
        [h.draw drawModelInstances:b.asset->model instances:b.instances];
      }
      const auto encode = Clock::now();
      h.Encode(slot, camera, {}, timings[slot].get());
      s.encode = ms(Clock::now() - encode);
      [h.commands[slot] commit];
      s.gather        = ms(submit - gather);
      s.submit        = ms(encode - submit);
      s.scene         = world.frame;
      s.draws         = [h.draw modelDrawCallCount];
      s.shadows       = [h.draw shadowDrawCallCount];
      s.placements    = seed;
      s.instanceBytes = [h.draw memoryStats].instanceBufferBytes;
      // Far cells are untransformed, static and never cast shadows. Count
      // their submitted geometry after the same per-part frustum test.
      const alloy3d::Frustum3D frustum(camera);
      for (const auto &b : batches)
      {
        if (verify && b.asset->farCell)
          for (ModelPart *part in b.asset->model.parts)
            if (frustum.intersects(part.renderBounds))
            {
              ++s.farParts;
              s.farTriangles += part.indexCount / 3;
            }
        s.instances += b.instances.size();
        if (!b.visibility.visible && b.visibility.castShadow)
          s.shadowOnly += b.instances.size();
        if (!verify)
          continue;
        // Hash named, ordered inputs, never SIMD padding or pointer values.
        for (unsigned char c : b.asset->name)
          mix(s.placements, c);
        mix(s.placements, b.style);
        mix(s.placements, b.visibility.visible | (b.visibility.castShadow << 1));
        mix(s.placements, b.instances.size());
        for (const auto &i : b.instances)
        {
          for (auto v : {i.position, i.rotation, i.scale})
            for (int k = 0; k < 3; ++k)
              mix(s.placements, std::bit_cast<uint32_t>(float(v[k])));
          for (int k = 0; k < 4; ++k)
            mix(s.placements, std::bit_cast<uint32_t>(float(i.color[k])));
          for (int k = 0; k < 2; ++k)
            mix(s.placements, std::bit_cast<uint32_t>(float(i.coverage[k])));
        }
      }
    }
  for (unsigned frame = frames > 3 ? frames - 3 : 0; frame < frames; ++frame)
    collect(frame);
  if (passes)
  {
    intervals.close();
    Check(bool(intervals), "cannot write pass CSV");
  }
  csv.close();
  Check(bool(csv), "cannot write replay CSV");
}
} // namespace open_world
