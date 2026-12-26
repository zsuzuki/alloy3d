#include "render_harness.h"
#import <objc/runtime.h>
#include <future>
#include <mutex>

// Observe and evict only caches in this test process. No engine test/public API.
namespace {
using Store = void (*)(id, SEL, id, id, NSUInteger);
Store originalStore;
std::vector<NSCache *> observed;
std::mutex observedMutex;
void ObserveStore(id cache, SEL command, id value, id key, NSUInteger cost) {
  originalStore(cache, command, value, key, cost);
  if ([value conformsToProtocol:@protocol(MTLTexture)]) {
    std::lock_guard lock(observedMutex);
    if (std::find(observed.begin(), observed.end(), cache) == observed.end())
      observed.push_back([cache retain]);
  }
}
struct CacheObserver {
  Method method = class_getInstanceMethod([NSCache class], @selector(setObject:forKey:cost:));
  CacheObserver() { originalStore = reinterpret_cast<Store>(method_setImplementation(method, reinterpret_cast<IMP>(ObserveStore))); }
  void Evict() { Check(!observed.empty(), "texture cache not observed"); for (auto cache : observed) [cache removeAllObjects]; }
  ~CacheObserver() { method_setImplementation(method, reinterpret_cast<IMP>(originalStore)); for (auto cache : observed) [cache release]; observed.clear(); }
};
bool LinearTexture(id<MTLTexture> texture) {
  return texture && (texture.pixelFormat == MTLPixelFormatRGBA8Unorm || texture.pixelFormat == MTLPixelFormatBGRA8Unorm);
}
}

int main(int argc, char **argv) {
  @autoreleasepool { try {
    Check(argc == 3 || argc == 4, "usage: external_texture_regression shaders.metallib fixtures [--observe-cache]");
    bool observeOnly = argc == 4 && std::string(argv[3]) == "--observe-cache";
    auto device = MTLCreateSystemDefaultDevice(); if (!device) return 77;
    @autoreleasepool {
      CacheObserver caches;
      Harness h(device, argv[1]);
      auto root = std::filesystem::path(argv[2]) / "assets/models/chunks/detail";
      auto embedded = h.Load(root / "shared_embedded.glb");
      auto external = h.Load(root / "shared_external.glb");
      Check(!external.textureLoadFailed && !embedded.textureLoadFailed, "valid texture marked missing");
      Check(embedded.parts[0].texture == external.parts[0].texture, "embedded/external content not shared");
      Check(external.parts[0].texture == external.parts[0].emissiveTexture, "sRGB slots not shared");
      Check(external.parts[0].texture != external.parts[0].roughnessTexture && LinearTexture(external.parts[0].roughnessTexture), "sRGB and linear aliased");
      Check(external.parts[0].texture.mipmapLevelCount == embedded.parts[0].texture.mipmapLevelCount, "external mip count differs");

      caches.Evict();
      auto afterEviction = h.Load(root / "shared_external.glb");
      bool retainedDuplicate = external.parts[0].texture != afterEviction.parts[0].texture;
      std::printf("cache observation: retained_duplicate=%s; cache_count=%zu; srgb_bytes=%lu; linear_bytes=%lu\n", retainedDuplicate ? "true" : "false", observed.size(), external.parts[0].texture.allocatedSize, external.parts[0].roughnessTexture.allocatedSize);
      if (!observeOnly) Check(!retainedDuplicate && external.parts[0].roughnessTexture == afterEviction.parts[0].roughnessTexture, "cache eviction duplicated live model textures");

      alloy3d::CameraData camera;
      [h.draw setModelMaterialDetail:{true}];
      [h.draw setLightDirection:{-.6f, 0, -.8f} ambient:.2f diffuse:.8f];
      auto pixels = [&](MetalModel *model, float mirror = 1) {
        return h.Run(camera, [&] { [h.draw drawModel:model position:{0,0,.5f} rotation:{} scale:{mirror,1,1} color:{1,1,1,1}]; });
      };
      Check(pixels(embedded) == pixels(external), "external image changed native rendering");
      for (const char *name : {"packed", "normal", "mirror", "jpeg"}) {
        auto a = h.Load(root / (std::string(name) + "_embedded.glb"));
        auto b = h.Load(root / (std::string(name) + "_external.glb"));
        if (std::string(name) == "normal" || std::string(name) == "mirror")
          Check(LinearTexture(b.parts[0].normalTexture) && a.parts[0].normalTexture == b.parts[0].normalTexture, "external normal format/sharing changed");
        if (std::string(name) == "packed")
          Check(LinearTexture(b.parts[0].roughnessTexture) && a.parts[0].roughnessTexture == b.parts[0].roughnessTexture, "external ORM format/sharing changed");
        Check(pixels(a) == pixels(b) && pixels(a, -1) == pixels(b, -1), "external normal/ORM/JPEG/mirror rendering differs");
        [a release]; [b release];
      }
      for (const char *name : {"palette_1_16", "palette_2_16", "palette_4_16", "palette_8_16", "palette_1_1"}) {
        auto indexed = h.Load(root / (std::string(name) + "_indexed.glb"));
        auto rgb = h.Load(root / (std::string(name) + "_rgb.glb"));
        auto part = indexed.parts[0];
        Check(part.texture && part.emissiveTexture && LinearTexture(part.roughnessTexture) && LinearTexture(part.normalTexture), "indexed PNG dropped a material slot");
        Check(part.texture == part.emissiveTexture && part.texture != part.roughnessTexture, "indexed sRGB/linear sharing changed");
        Check(pixels(indexed) == pixels(rgb) && pixels(indexed, -1) == pixels(rgb, -1), "indexed PNG changed truecolor rendering/UV orientation");
        Check(part.texture.mipmapLevelCount == rgb.parts[0].texture.mipmapLevelCount, "indexed PNG mip count changed");
        caches.Evict();auto reload = h.Load(root / (std::string(name) + "_indexed.glb"));
        Check(reload.parts[0].texture == part.texture && reload.parts[0].roughnessTexture == part.roughnessTexture, "indexed PNG cache eviction duplicated live texture");
        [reload release];[indexed release];[rgb release];
      }
      for (const char *name : {"missing", "absolute", "network", "escape", "encoded_escape", "symlink", "corrupt", "directory", "nul", "bad_encoding", "backslash", "query"}) {
        auto invalid = h.Load(root / (std::string(name) + ".glb"));
        auto copy = [invalid newInstance];
        Check(invalid.loaded && invalid.textureLoadFailed && copy.textureLoadFailed, "lost texture failure");
        [copy release];
        Check(!invalid.parts[0].texture && !invalid.parts[0].emissiveTexture && !invalid.parts[0].roughnessTexture, "invalid URI did not fail closed");
        pixels(invalid); [invalid release];
      }
      auto space = h.Load(root / "encoded_space.glb");
      Check(space.parts[0].texture == afterEviction.parts[0].texture, "valid percent-encoded local image differs");
      [space release];
      auto clone = [external newInstance];
      [embedded release]; [external release];
      Check(clone.parts[0].texture == afterEviction.parts[0].texture || observeOnly, "clone lost retained sharing");

      // Single-flight must also preserve sharing after a cache eviction.
      caches.Evict();
      std::vector<std::future<MetalModel *>> futures;
      for (int i = 0; i < 8; ++i) futures.push_back(std::async(std::launch::async, [&] {
        @autoreleasepool { return h.Load(root / "shared_external.glb"); }
      }));
      std::vector<MetalModel *> concurrent;
      for (auto &future : futures) concurrent.push_back(future.get());
      for (auto model : concurrent) {
        Check(model.parts[0].texture == concurrent[0].parts[0].texture, "concurrent texture decode duplicated");
        if (!observeOnly) Check(model.parts[0].texture == clone.parts[0].texture, "concurrent reload duplicated retained texture");
      }
      for (auto model : concurrent) [model release];
      [afterEviction release]; [clone release];
    }
    // A weak live-image index must not keep unloaded stage textures alive.
    auto weak = [[NSHashTable alloc] initWithOptions:NSPointerFunctionsWeakMemory capacity:0];
    {
      CacheObserver caches;
      for (int iteration = 0; iteration < 12; ++iteration) {
        @autoreleasepool {
          auto root = std::filesystem::path(argv[2]) / "assets/models/chunks/detail";
          auto model = [[MetalModel alloc] initWithFile:[NSString stringWithUTF8String:(root / "jpeg_external.glb").c_str()] device:device];
          Check(model.loaded && model.parts[0].texture, "repeat load failed");
          [weak addObject:model.parts[0].texture];
          [weak addObject:model.parts[0].roughnessTexture];
          caches.Evict(); [model release];
        }
        Check(weak.allObjects.count == 0, "unloaded model textures remain strongly retained");
      }
    }
    [weak release]; [device release];
    std::puts("external textures: PNG/JPEG, relative paths, embedded compatibility, sRGB/linear, native ORM/normal/mirrors, invalid URI, cache eviction, concurrent decode, clone and 12 unload cycles passed");
    return 0;
  } catch (const std::exception &error) { std::fprintf(stderr, "FAIL: %s\n", error.what()); return 1; } }
}
