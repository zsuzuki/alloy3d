#pragma once
#include "building_lod.h"
#import <alloy3d/metal/model.h>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <functional>
#include <memory>
#include <unordered_map>
#include <thread>

namespace river_town
{
// Optional district diagnostics. The single loader owns events and observed
// textures until the worker is joined. The render thread owns reference counts.
// Neither the samples nor the weak table prolong a Metal resource's lifetime.
struct BuildingLoads
{
  using Clock = std::chrono::steady_clock;
  struct Event
  {
    size_t            slot;
    std::string       name;
    double            ms;
    Clock::time_point start;
  };
  std::vector<Event> events;
  NSHashTable       *observed = [NSHashTable weakObjectsHashTable];
  size_t             initialCreated = alloy3d::metal::GetModelTextureCacheStats().created;
  Clock::time_point  revisitStart{};
  size_t             beforeRevisit = 0;
  double             descriptionsMs = 0, blockPositionsMs = 0;
  size_t             count = 0, bytes = 0, peakCount = 0, peakBytes = 0;

  std::pair<size_t, size_t> liveTextures() const
  {
    @autoreleasepool
    {
      NSArray *textures = observed.allObjects;
      size_t   total    = 0;
      for (id<MTLTexture> texture in textures)
        total += texture.allocatedSize;
      return {textures.count, total};
    }
  }

  void loaded(size_t slot, std::string_view file, Clock::time_point start, MetalModel *model)
  {
    const auto ms = std::chrono::duration<double, std::milli>(Clock::now() - start).count();
    events.push_back({slot, std::string(file), ms, start});
    for (ModelPart *mesh in model.parts)
      for (auto texture : {mesh.texture,
                           mesh.normalTexture,
                           mesh.roughnessTexture,
                           mesh.occlusionTexture,
                           mesh.emissiveTexture})
        if (texture)
          [observed addObject:texture];
  }

  void retainTexture(size_t size)
  {
    ++count;
    bytes += size;
    peakCount = std::max(peakCount, count);
    peakBytes = std::max(peakBytes, bytes);
  }

  void releaseTexture(size_t size)
  {
    --count;
    bytes -= size;
  }
};

// One cache for the block. The worker sees only the device and immutable asset records.
// The owner thread binds the equipment and submits the active models.
class BuildingStream
{
public:
  struct Spec
  {
    alloy3d::Bounds3D bounds;
    size_t            parts, triangles;
  };
  struct Source
  {
    std::filesystem::path                root;
    std::array<Spec, BuildingLod::Count> specs{};
    std::function<void(const std::shared_ptr<MetalModel> &)> validateEquipment;
  };

private:
  using Lod   = BuildingLod;
  using Cache = alloy3d::StreamingCache<MetalModel>;
  // Only the worker writes these. It is joined by cache_ before destruction.
  struct FirstLoads
  {
    std::atomic<double> equipment{}, far{};
  } first_;
  Cache                   cache_;
  BuildingLoads          *loads_;
  NSHashTable            *buffers_; // Borrowed from the verification run. Weak entries only.
  BuildingRequests        requests_;
  size_t                  sharedEquipment_;
  std::vector<Lod::Parts> previous_, failures_;
  // Diagnostic references only. These records must not keep Metal objects alive.
  struct Generation
  {
    std::weak_ptr<MetalModel>                      model;
    std::vector<alloy3d::metal::ResourceFootprint> resources;
  };
  std::vector<Generation>            live_;
  std::unordered_map<void *, size_t> references_;
  size_t                             bytes_ = 0;

public:
  // Only examine a private, newly loaded model. The cache must never publish
  // an incomplete model, even if the general GLB loader can draw a fallback.
  static const char *validate(MetalModel *model, uint32_t key, const Spec &spec)
  {
    if (!model.loaded)
      return "invalid building GLB";
    if (model.textureLoadFailed)
      return "missing or invalid building texture";
    if (key != Lod::Equipment &&
        (![model lights].empty() || ![model lightSwitches].empty() || [model animationCount]))
      return "unexpected equipment in static building component";
    if (key == Lod::Distant &&
        (model.parts.count != 1 || ((ModelPart *)model.parts.firstObject).alphaMode != 0))
      return "expected a single opaque distant exterior";
    size_t triangles = 0;
    for (ModelPart *mesh in model.parts)
      triangles += mesh.indexCount / 3;
    alloy3d::Bounds3D box;
    if (model.parts.count != spec.parts || triangles != spec.triangles || ![model getBounds:&box] ||
        !box.isValid() || simd_any(simd_abs(box.min - spec.bounds.min) > 1e-4f) ||
        simd_any(simd_abs(box.max - spec.bounds.max) > 1e-4f))
      return "building geometry disagrees with sizes.json";
    return nullptr;
  }

private:
  static Cache::Loader loader(id<MTLDevice> device, std::vector<Source> sources, FirstLoads *first,
                              BuildingLoads *loads)
  {
    auto owner = std::shared_ptr<void>((void *)[device retain], [](void *p) { [(id)p release]; });
    return [owner, sources = std::move(sources), first, loads](uint32_t key) -> Cache::Ptr
    {
      const auto &source = sources.at(key / Lod::Count);
      const auto  part   = key % Lod::Count;
      auto       *timer   = !first                   ? nullptr
                            : part == Lod::Far       ? &first->far
                            : part == Lod::Equipment ? &first->equipment
                                                     : nullptr;
      using Clock         = std::chrono::steady_clock;
      const bool  measure = timer && !timer->load(std::memory_order_relaxed);
      const auto  start   = measure || loads ? Clock::now() : Clock::time_point{};
      const auto  path   = source.root / Lod::files[part];
      if (!std::filesystem::is_regular_file(path))
        throw std::runtime_error("missing building GLB: " + path.string());
      Cache::Ptr  model;
      const char *error;
      @autoreleasepool
      {
        model.reset([[MetalModel alloc] initWithFile:[NSString stringWithUTF8String:path.c_str()]
                                              device:(id<MTLDevice>)owner.get()],
                    [](MetalModel *m) { [m release]; });
        if (loads)
          loads->loaded(key / Lod::Count, Lod::files[part], start, model.get());
        error = validate(model.get(), part, source.specs[part]);
        if (!error && part == Lod::Equipment && source.validateEquipment)
          source.validateEquipment(model);
      }
      if (error)
        throw std::runtime_error(std::string(error) + ": " + path.string());
      if (measure)
        timer->store(std::chrono::duration<double, std::milli>(Clock::now() - start).count(),
                     std::memory_order_relaxed);
      return model;
    };
  }

  void track(MetalModel *model, Generation *generation)
  {
    for (ModelPart *mesh in model.parts)
    {
      if (buffers_)
      {
        [buffers_ addObject:mesh.vertexBuffer];
        [buffers_ addObject:mesh.indexBuffer];
        if (mesh.positionIndices)
          [buffers_ addObject:mesh.positionIndices];
      }
      for (const auto &r : [mesh resourceFootprints])
      {
        if (generation)
          generation->resources.push_back(r);
        if (!references_[r.identity]++)
        {
          bytes_ += r.bytes;
          if (loads_ && r.texture)
            loads_->retainTexture(r.bytes);
        }
      }
    }
  }

public:
  struct Snapshot
  {
    Cache::Statistics cache{};
    size_t            released = 0, bytes = 0, buffers = 0;
    double            equipmentMs = 0, farMs = 0;
  };

  BuildingStream(id<MTLDevice> device, const std::vector<Source> &sources, NSHashTable *buffers,
                 size_t sharedEquipment = 0, bool profile = false, BuildingLoads *loads = nullptr)
      : cache_(loader(device, sources, profile ? &first_ : nullptr, loads)), loads_(loads),
        buffers_(buffers), requests_(sources.size()), sharedEquipment_(sharedEquipment),
        previous_(sources.size()), failures_(sources.size())
  {
  }

  void prime(Lod initial, size_t first, size_t count)
  {
    // Prime each asset once, even if it has many placements.
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(30);
    for (;;)
    {
      for (size_t asset = first; asset < first + count; ++asset)
        include(asset, initial);
      update();
      if (!cache_.Failures().empty())
        throw std::runtime_error(cache_.Failures().begin()->second);
      if (cache_.Residents().size() == requests_.count())
        break;
      if (std::chrono::steady_clock::now() >= deadline)
        throw std::runtime_error("timed out preparing initial buildings");
      std::this_thread::sleep_for(std::chrono::microseconds(100));
    }
  }

  Cache::Ptr find(size_t asset, Lod::Part part) const
  {
    return cache_.Find(BuildingRequests::key(asset, part));
  }

  void include(size_t asset, const Lod &lod, LoadPriority priority = {3, 0})
  {
    requests_.include(asset, lod, priority);
  }
  Lod::Parts ready(size_t asset) const { return requests_.ready(asset); }
  bool       failed(size_t asset, unsigned level) const
  {
    return (failures_.at(asset) & Lod::parts(level)).any();
  }
  size_t requestedCount() const { return requests_.count(); }

  // The block owns this model for the entire run. Its textures can also
  // belong to transient generations. Do not count it as a cache entry.
  void trackPermanent(MetalModel *model) { track(model, nullptr); }

  void update(size_t limit = 1)
  {
    for (size_t asset = 0; asset < sharedEquipment_; ++asset)
      requests_.keepEquipment(asset);
    requests_.updateCache(cache_, limit);
    for (const auto &[key, message] : cache_.Failures())
      if (!failures_[key / Lod::Count][key % Lod::Count])
        std::fprintf(stderr, "%s\n", message.c_str());
    std::ranges::fill(failures_, Lod::Parts{});
    for (const auto &[key, message] : cache_.Failures())
      failures_[key / Lod::Count].set(key % Lod::Count);
    // Retire expired generations before adding new ones. A resource address
    // can be reused. Count shared textures once, without rescanning other assets.
    std::erase_if(live_,
                  [&](const Generation &part)
                  {
                    if (!part.model.expired())
                      return false;
                    for (const auto &r : part.resources)
                    {
                      auto it = references_.find(r.identity);
                      if (--it->second == 0)
                      {
                        bytes_ -= r.bytes;
                        if (loads_ && r.texture)
                          loads_->releaseTexture(r.bytes);
                        references_.erase(it);
                      }
                    }
                    return true;
                  });
    for (const auto &[key, model] : cache_.Residents())
      if (!previous_[key / Lod::Count][key % Lod::Count])
        @autoreleasepool
        {
          auto &part = live_.emplace_back();
          part.model = model;
          track(model.get(), &part);
        }
    for (size_t asset = 0; asset < previous_.size(); ++asset)
      previous_[asset] = ready(asset);
  }

  Snapshot snapshot() const
  {
    const auto stats = cache_.Stats();
    return {stats,
            stats.loaded - live_.size(),
            bytes_,
            buffers_.allObjects.count,
            first_.equipment.load(std::memory_order_relaxed),
            first_.far.load(std::memory_order_relaxed)};
  }
};
} // namespace river_town
