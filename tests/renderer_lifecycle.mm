#import "renderer.h"
#include "render_options.h"
#include <cstdio>
#include <cstdlib>
#include <array>
#include <stdexcept>
#include <thread>
#include <chrono>

// Exercise the actual host lifecycle, including the no-drawable path,
// without depending on a visible window or display refresh timing.
@interface NoDrawableView : MTKView
@end
@implementation NoDrawableView
- (MTLRenderPassDescriptor *)currentRenderPassDescriptor
{
  return nil;
}
- (id<CAMetalDrawable>)currentDrawable
{
  return nil;
}
@end

@interface TestOverlay : NSObject <Alloy3DRenderOverlay>
@property(nonatomic) NSUInteger calls;
@end
@implementation TestOverlay
- (void)encodeOverlay:(id<MTLRenderCommandEncoder>)encoder size:(CGSize)pixels
{
  if (!encoder || !CGSizeEqualToSize(pixels, CGSizeMake(72, 48)))
    throw std::runtime_error("overlay must use the actual color attachment");
  [encoder pushDebugGroup:@"TestOverlay"];
  [encoder popDebugGroup];
  ++_calls;
}
@end

// Pass a size distinct from the view. Missing drawables and subsequent calls
// through the original API must never invoke a previous frame's overlay.
static void checkOverlay(Renderer *renderer, NoDrawableView *view)
{
  auto overlay = [[TestOverlay alloc] init];
  if ([renderer drawInMTKView:view offscreen:nil overlay:overlay] || overlay.calls)
    throw std::runtime_error("overlay encoded without a drawable");
  auto texture = [&](MTLPixelFormat format)
  {
    auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                width:72
                                                               height:48
                                                            mipmapped:NO];
    d.usage       = MTLTextureUsageRenderTarget;
    d.storageMode = MTLStorageModePrivate;
    return [view.device newTextureWithDescriptor:d];
  };
  auto color = texture(view.colorPixelFormat);
  auto depth = texture(view.depthStencilPixelFormat);
  auto pass  = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture     = color;
  pass.colorAttachments[0].loadAction  = MTLLoadActionClear;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  pass.depthAttachment.texture         = depth;
  pass.depthAttachment.loadAction      = MTLLoadActionClear;
  pass.stencilAttachment.texture       = depth;
  pass.stencilAttachment.loadAction    = MTLLoadActionClear;
  if (![renderer drawInMTKView:view offscreen:pass overlay:overlay] || overlay.calls != 1 ||
      ![renderer drawInMTKView:view offscreen:pass] || overlay.calls != 1)
    throw std::runtime_error("overlay must run once, only on the requested frame");
  [depth release];
  [color release];
  [overlay release];
}

class LifecycleLoop final : public alloy3d::ApplicationLoop
{
public:
  std::string textureFixtures;
  std::string occlusionRoot;
  alloy3d::ApplicationContext::OcclusionModelLoader loadWalls;
  alloy3d::ApplicationContext::ModelLoader loader;
  alloy3d::ApplicationContext::ModelPtr    loaded;
  alloy3d::ApplicationContext::SpritePtr sprite;
  void Start(alloy3d::ApplicationContext &ctx) override
  {
    loader = ctx.CreateModelLoader();
    if (!occlusionRoot.empty())
    {
      using Source = alloy3d::OcclusionWalls3D::Source;
      alloy3d::OcclusionWalls3D walls;
      auto                      check = [&](std::string name, Source source, float extent = 0)
      {
        auto model = ctx.LoadModelWithOcclusion(occlusionRoot + "/" + name + ".glb", walls);
        if (!model || model->IsLoaded() != (name != "absent") || walls.source != source ||
            walls.faces.size() != (extent ? 1u : 0u) ||
            (extent && (walls.faces.front().points[0].x != -extent ||
                        walls.faces.front().points[2].x != extent)))
          throw std::runtime_error("unexpected occlusion walls for " + name);
      };
      check("good", Source::Authored, 2);
      for (auto name : {"missing",
                        "stale",
                        "tampered",
                        "partial",
                        "outside",
                        "invalid",
                        "unlisted",
                        "separate"})
        check(name, Source::Extracted, 3);
      check("good", Source::Authored, 2); // Same GLB with geometry caching enabled.
      check("limit", Source::Extracted, 3);
      check("wide", Source::Extracted, 3);
      check("authored_wide", Source::Authored, 2);
      check("wide_mask", Source::None);
      check("absent", Source::None);
      for (auto name : {"MASK", "BLEND", "animated"})
        check(name, Source::None);
      loadWalls = ctx.CreateOcclusionModelLoader(occlusionRoot + "/separate");
    }
    if (!textureFixtures.empty())
    {
      const auto before   = alloy3d::GetModelTextureCacheStats();
      auto       external = ctx.LoadModel(textureFixtures + "/shared_external.glb");
      const auto after    = alloy3d::GetModelTextureCacheStats();
      auto       embedded = loader(textureFixtures + "/shared_embedded.glb");
      if (!external || !external->IsLoaded() || external->TextureLoadFailed() ||
          !embedded || !embedded->IsLoaded() || embedded->TextureLoadFailed() ||
          after.created != before.created + 2 || after.limitBytes != (128u << 20) ||
          alloy3d::GetModelTextureCacheStats().created != after.created)
        throw std::runtime_error("shared sRGB and linear model texture accounting");
      auto missing = ctx.LoadModel(textureFixtures + "/missing.glb");
      alloy3d::ApplicationContext::ModelPtr corrupt;
      std::thread worker([&] { corrupt = loader(textureFixtures + "/corrupt.glb"); });
      worker.join();
      for (const auto &model : {missing, corrupt})
      {
        if (!model || !model->IsLoaded() || !model->TextureLoadFailed())
          throw std::runtime_error("failed texture changed model load status");
        auto copy = ctx.CreateModelInstance(model);
        if (!copy || !copy->IsLoaded() || !copy->TextureLoadFailed())
          throw std::runtime_error("instance lost texture failure");
      }
      if (alloy3d::GetModelTextureCacheStats().created != after.created)
        throw std::runtime_error("failed textures counted as created");
      textureFixtures.clear();
    }
    if (ctx.CreateSprite("missing-sprite.png"))
      throw std::runtime_error("missing sprite accepted");
    // Release one request immediately, and configure a second before it loads.
    ctx.CreateSprite("crown_1_0.png").reset();
    sprite = ctx.CreateSprite("crown_1_0.png");
    if (!sprite)
      throw std::runtime_error("sprite resource missing");
    sprite->SetScale(.5f);
    sprite->SetPosition(5, 8);
    sprite->SetAlign(alloy3d::Sprite::Align::Center);
    sprite->SetFaceColor(1, 1, 1, 1);
    sprite->SetRotate(.25f);
    ctx.DrawSprite(sprite);
  }
  bool expectNoDrawable = true;
  bool failUpdate = false;
  void Update(alloy3d::ApplicationContext &ctx) override
  {
    if (expectNoDrawable && ctx.GetGpuMilliseconds() != 0)
      throw std::runtime_error("missing drawable submitted a GPU frame");
    if (failUpdate)
    {
      ctx.DrawSprite(sprite);
      throw std::logic_error("simulated update failure");
    }
    ctx.DrawSprite(sprite);
    if (loaded)
    {
      std::array single{loaded};
      std::array duplicate{loaded, loaded};
      const auto a = ctx.GetModelResourceStats(single), b = ctx.GetModelResourceStats(duplicate);
      if (!a.bufferBytes || !a.textureBytes || a.bufferBytes != b.bufferBytes ||
          a.textureBytes != b.textureBytes || a.resourceCount != b.resourceCount)
        throw std::runtime_error("model resource accounting failed to deduplicate");
      auto       clone = ctx.CreateModelInstance(loaded);
      std::array shared{loaded, clone};
      const auto c = ctx.GetModelResourceStats(shared);
      if (!clone || c.textureBytes != a.textureBytes || c.bufferBytes >= a.bufferBytes * 2)
        throw std::runtime_error("instance resources were counted twice");
    }
    ctx.DrawBox3D(
        simd_make_float3(0, 0, 0), simd_make_float3(1, 1, 1), simd_make_float4(1, 1, 1, 1));
  }
};

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    auto device = MTLCreateSystemDefaultDevice();
    if (!device)
      return 77;
    using alloy3d::internal::PreferredFPS;
    if (PreferredFPS(120, nullptr) != 120 || PreferredFPS(120, "0") != 0 ||
        PreferredFPS(60, "144") != 144 || PreferredFPS(120, "60hz") != 120 ||
        PreferredFPS(120, "-1") != 120 || PreferredFPS(0, "4294967296") != 0)
      throw std::runtime_error("invalid frame rate override handling");
    const int     frames = argc > 1 ? std::atoi(argv[1]) : 0;
    LifecycleLoop loop;
    const bool occlusion = argc == 3 && std::string_view(argv[1]) == "--occlusion";
    if (occlusion)
      loop.occlusionRoot = argv[2];
    if (argc > 3)
    {
      loop.textureFixtures = argv[3];
      if (alloy3d::GetModelTextureCacheStats().limitBytes != (512u << 20))
        throw std::runtime_error("unexpected default model texture budget");
      alloy3d::SetModelTextureCacheLimit(128u << 20);
      alloy3d::SetModelTextureCacheLimit(0);
    }
    for (int iteration = 0; iteration < 3; ++iteration)
    {
      auto view   = [[NoDrawableView alloc] initWithFrame:NSMakeRect(0, 0, 64, 64) device:device];
      view.paused = YES;
      view.colorPixelFormat        = MTLPixelFormatBGRA8Unorm;
      view.depthStencilPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
      view.sampleCount             = iteration == 1 ? 4 : 1;
      // Zero leaves an existing preference untouched. This tests the request, not display Hz.
      view.preferredFramesPerSecond = 30;
      if (iteration == 2)
        setenv("ALLOY3D_PREFERRED_FPS", "144", 1);
      else
        unsetenv("ALLOY3D_PREFERRED_FPS");
      alloy3d::RenderOptions options{uint32_t(view.sampleCount), iteration > 0, iteration > 0};
      options.preferredFPS = iteration == 0 ? 0 : 120;
      auto renderer = [[Renderer alloc] initWithMetalKitView:view renderOptions:options];
      const int expected[] = {30, 120, 144};
      if (view.preferredFramesPerSecond != expected[iteration])
        throw std::runtime_error("view did not receive requested frame rate");
      [renderer setApplicationLoop:&loop];
      [renderer startApplicationLoop];
      const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
      while (!loop.sprite->IsLoaded() && std::chrono::steady_clock::now() < deadline)
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
      if (!loop.sprite->IsLoaded())
        throw std::runtime_error("sprite failed to load");
      if (argc > 2 && !occlusion)
      {
        // Start's stack-allocated context no longer exists here.
        std::thread load([&] { loop.loaded = loop.loader(argv[2]); });
        load.join();
        if (!loop.loaded || !loop.loaded->IsLoaded())
          return 1;
      }
      if (frames == 3)
      {
        loop.failUpdate = true;
        // More failures than available frame slots must not block the next update.
        for (int attempt = 0; attempt < 4; ++attempt)
        {
          try
          {
            [renderer drawInMTKView:view];
            throw std::runtime_error("update exception swallowed");
          }
          catch (const std::logic_error &)
          {
          }
        }
        loop.failUpdate = false;
      }
      for (int frame = 0; frame < frames; ++frame)
        [renderer drawInMTKView:view];
      // Also exercise actual in-flight work when an offscreen layer is available.
      auto surface = [[MTKView alloc] initWithFrame:view.frame device:device];
      surface.paused = YES;
      surface.colorPixelFormat = view.colorPixelFormat;
      surface.depthStencilPixelFormat = view.depthStencilPixelFormat;
      surface.sampleCount = view.sampleCount;
      surface.delegate = renderer;
      loop.expectNoDrawable = false;
      if (frames == 3 && view.sampleCount == 1)
        checkOverlay(renderer, view);
      for (int frame = 0; frame < frames; ++frame)
        [surface draw];
      loop.expectNoDrawable = true;
      surface.delegate = nil;
      // Do not explicitly wait: destruction must drain submissions and balance
      // the semaphore before releasing it, even if no frames were submitted.
      [renderer release];
      [surface release];
      if (!loop.occlusionRoot.empty())
      {
        alloy3d::OcclusionWalls3D walls;
        std::thread               load(
            [&] { loop.loaded = loop.loadWalls(loop.occlusionRoot + "/separate.glb", walls); });
        load.join();
        if (!loop.loaded || !loop.loaded->IsLoaded() || walls.faces.size() != 1 ||
            walls.source != alloy3d::OcclusionWalls3D::Source::Authored)
          throw std::runtime_error("occlusion loader lost its device or directory");
        loop.loaded.reset();
        loop.occlusionRoot.clear();
      }
      if (argc > 2 && !occlusion)
      {
        std::thread load([&] { loop.loaded = loop.loader(argv[2]); });
        load.join();
        if (!loop.loaded || !loop.loaded->IsLoaded())
          return 1;
        loop.loaded.reset();
      }
      [view release];
    }
    [device release];
    std::printf("renderer shutdown: %d frames, 3 create/destroy cycles passed\n", frames);
    return 0;
  }
}
