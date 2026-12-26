#pragma once
#include "building_lod.h"
#import <alloy3d/metal/model.h>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <memory>
#include <set>
#include <thread>

namespace river_town
{
// One cache per spindle. Workers own only the device and immutable file paths.
// The owner thread binds the equipment and submits the active models.
class BuildingStream
{
  using Lod   = BuildingLod;
  using Cache = alloy3d::StreamingCache<MetalModel>;
  using Path  = std::filesystem::path;
  Cache        cache_;
  NSHashTable *buffers_; // Borrowed from the verification run. Weak entries only.
  Lod::Parts   previous_, failures_;
  std::vector<std::weak_ptr<MetalModel>> live_;
  size_t                                 bytes_ = 0;

  static Cache::Loader loader(id<MTLDevice> device, Path root)
  {
    auto owner = std::shared_ptr<void>((void *)[device retain], [](void *p) { [(id)p release]; });
    return [owner, root = std::move(root)](uint32_t key) -> Cache::Ptr
    {
      const auto path = root / Lod::files.at(key);
      if (!std::filesystem::is_regular_file(path))
        throw std::runtime_error("missing building GLB: " + path.string());
      Cache::Ptr model;
      @autoreleasepool
      {
        model.reset([[MetalModel alloc] initWithFile:[NSString stringWithUTF8String:path.c_str()]
                                              device:(id<MTLDevice>)owner.get()],
                    [](MetalModel *m) { [m release]; });
      }
      if (!model.get().loaded)
        throw std::runtime_error("invalid building GLB: " + path.string());
      return model;
    };
  }

public:
  struct Snapshot
  {
    Cache::Statistics cache{};
    size_t            released = 0, bytes = 0, buffers = 0;
  };

  BuildingStream(id<MTLDevice> device, const Path &root, NSHashTable *buffers)
      : cache_(loader(device, root)), buffers_(buffers)
  {
    // Only startup waits. Never stall the walk for a more detailed representation.
    const Lod  initial;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(30);
    while (update(initial) != initial.desired())
    {
      if (!cache_.Failures().empty())
        throw std::runtime_error(cache_.Failures().begin()->second);
      if (std::chrono::steady_clock::now() >= deadline)
        throw std::runtime_error("timed out preparing initial building");
      std::this_thread::sleep_for(std::chrono::microseconds(100));
    }
  }

  Cache::Ptr find(uint32_t key) const { return cache_.Find(key); }

  Lod::Parts update(const Lod &lod)
  {
    const auto ready = lod.updateCache(cache_);
    Lod::Parts failed;
    for (const auto &[key, message] : cache_.Failures())
    {
      failed.set(key);
      if (!failures_[key])
        std::fprintf(stderr, "%s\n", message.c_str());
    }
    failures_ = failed;
    // Track integrated generations, including evicted ones pinned by submitted frames.
    // Recount shared textures only on membership changes, never from the worker.
    const auto added = ready & ~previous_;
    previous_        = ready;
    for (uint32_t key = 0; key < Lod::Count; ++key)
      if (added[key])
      {
        const auto model = find(key);
        if (key != Lod::Equipment &&
            (![model.get() lightSwitches].empty() || [model.get() animationCount]))
          throw std::runtime_error("unexpected equipment in static building component");
        if (buffers_)
          for (ModelPart *mesh in model.get().parts)
          {
            [buffers_ addObject:mesh.vertexBuffer];
            [buffers_ addObject:mesh.indexBuffer];
          }
        live_.push_back(model);
      }
    const auto dropped = std::erase_if(live_, [](const auto &part) { return part.expired(); });
    if (added.any() || dropped)
      @autoreleasepool
      {
        // resourceFootprints builds a temporary NSArray on first use. Drain it
        // here even for startup models loaded outside the frame autorelease pool.
        std::set<void *> seen;
        bytes_ = 0;
        for (const auto &part : live_)
        {
          auto model = part.lock();
          for (ModelPart *mesh in model.get().parts)
            for (auto resource : [mesh resourceFootprints])
              if (seen.insert(resource.identity).second)
                bytes_ += resource.bytes;
        }
      }
    return ready;
  }

  Snapshot snapshot() const
  {
    const auto stats = cache_.Stats();
    return {stats, stats.loaded - live_.size(), bytes_, buffers_.allObjects.count};
  }
};
} // namespace river_town
