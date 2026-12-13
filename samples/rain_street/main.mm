#import "renderer.h"
#include "render_options.h"
#include "materials.h"
#include <alloy3d/camera.h>
#include <alloy3d/keyboard.h>
#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <filesystem>
#include <iostream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

namespace rain
{
using namespace alloy3d;
using Key   = keyboard::KeyCode;
using Clock = std::chrono::steady_clock;
struct Shot
{
  const char *name, *clip;
  float       time, yaw;
  simd_float3 eye, target;
  bool        street = true, hero = true;
};
constexpr float       Pi      = 3.14159265f;
constexpr simd_float3 Eye     = {.80697188f, 1.40030969f, 3.24230998f},
                      Target  = {-.04215438f, 1.01382738f, -.64737073f};
constexpr Shot        Shots[] = {
    {"chase", "Run", .198f, Pi, Eye, Target},
    {"street", "Idle", 0, 0, Eye, Target, true, false},
    {"stride", "Run", .198f, 0, {2.328f, .95f, 1.127f}, {0, .86f, 0}},
    {"wink", "Idle", 1.542f, 0, {.06f, 1.54f, .77f}, {0, 1.50f, 0}},
    {"walk", "Walk", .32f, 0, {.8f, 1.13f, 3.05f}, {0, .87f, 0}},
    {"portrait", "Idle", .81f, 0, {.28f, 1.49f, 1.32f}, {0, 1.35f, 0}, false, true},
};
class Loop final : public ApplicationLoop
{
  ApplicationContext::ModelPtr street, hero;
  ModelShaderPtr               asphalt, character, grouped, inked;
  Clock::time_point            before;
  std::array<bool, 256>        keys{};
  float                        width = 1280, height = 720, angle = 0, travel = 0;
  bool                         hud = true, paused = false, materials = true, lines = true;
  unsigned                     shot = 0;
  float                        time = 0;

public:
  RenderOptions options{.hdr = true};
  bool          fixed = false, styled = true, bloom = true, fog = true, wet = true;
  void          variant(bool useGroups, bool useLines)
  {
    materials = useGroups;
    lines     = useLines;
  }
  const char   *GetApplicationName() const override { return "Alloy3D · Rain Street"; }
  RenderOptions GetRenderOptions() const override { return options; }
  bool          InitialWindowSize(double &w, double &h, bool &border) override
  {
    w      = width;
    h      = height;
    border = true;
    return true;
  }
  void WindowClearColor(double &r, double &g, double &b, double &a) override
  {
    r = .034;
    g = .084;
    b = .144;
    a = 1;
  }
  void ResizeWindow(double w, double h) override
  {
    width  = w;
    height = h;
  }
  void select(unsigned index)
  {
    shot  = index;
    time  = Shots[shot].time;
    angle = travel = 0;
    if (!hero->SetAnimation(Shots[shot].clip))
      throw std::runtime_error("Mio clip missing");
  }
  void Start(ApplicationContext &ctx) override
  {
    street = ctx.LoadModel("Street.glb");
    hero   = ctx.LoadModel("Mio.glb");
    if (!street || !street->IsLoaded() || street->Lights().size() != 14 || !hero ||
        !hero->IsLoaded() || hero->AnimationCount() != 6)
      throw std::runtime_error("Expected the 14-light Kirisame block and Mio STRIDE");
    std::string log;
    asphalt = ctx.CreateModelShader(Street, log);
    if (!asphalt)
      throw std::runtime_error(log);
    character = ctx.CreateModelShader(Hero, log);
    if (!character)
      throw std::runtime_error(log);
    // Shader sets are immutable. Both variants reuse the same compiled pipelines.
    std::vector<ModelMaterialStyle3D> styles;
    auto add = [&](std::initializer_list<const char *> names, float role, simd_float4 ink)
    {
      for (auto name : names)
        styles.push_back({name, character, {role, 0, 0, 0}, ink});
    };
    add({"Portrait", "Honey", "Rose"}, 1, simd_float4{.12f, .031f, .059f, 1.15f});
    add({"Silk", "Frost", "Snow", "Twilight"}, 2, simd_float4{.051f, .039f, .14f, 1.05f});
    add({"Gold", "Lagoon", "Ceramic"}, 3, simd_float4{.007f, .009f, .033f, 1.2f});
    add({"Pearl", "Abyss", "Twill", "Stocking", "Persimmon", "Glove", "Rubber", "Slate", "Garnet"},
        4,
        simd_float4{.006f, .008f, .027f, 1.25f});
    add({"Iris R", "Iris L", "Brow", "Lid", "Mouth", "Lip", "Gleam", "Velvet", "Ion"}, 5, {});
    inked = ctx.CreateModelShaderSet(styles, character);
    for (auto &style : styles)
      style.outline = {};
    grouped = ctx.CreateModelShaderSet(styles, character);
    if (!inked || !grouped)
      throw std::runtime_error("invalid material styles");
    if (fixed)
    {
      auto stats = ctx.GetModelResourceStats(std::array{hero});
      std::cout << "Mio buffers before first render: " << stats.bufferBytes << " bytes\n";
    }
    auto lighting             = ModelLighting3D::Game();
    lighting.pointShadowCount = 0;
    ctx.SetModelLighting3D(lighting);
    ctx.SetFrustumCulling3D(true);
    ctx.SetModelTextureSampling3D({8, false});
    ctx.SetHemisphereLight3D({true, {.48f, .61f, 1}, {.32f, .24f, .5f}, {0, 1, 0}, .54f});
    ctx.SetTextFontSize(14);
    select(0);
    before = Clock::now();
  }
  void Update(ApplicationContext &ctx) override
  {
    if (!fixed)
      keyboard::Fetch(
          [&](Key key, bool down)
          {
            auto i = size_t(key);
            if (i >= keys.size())
              return;
            bool pressed = down && !keys[i];
            keys[i]      = down;
            if (!pressed)
              return;
            if (key >= Key::Num1 && key <= Key::Num6)
              select(i - size_t(Key::Num1));
            switch (key)
            {
            case Key::SPC:
              paused = !paused;
              break;
            case Key::TAB:
              hud = !hud;
              break;
            case Key::R:
              select(shot);
              break;
            case Key::M:
              materials = !materials;
              break;
            case Key::O:
              lines = !lines;
              break;
            case Key::E:
              wet = !wet;
              break;
            case Key::F:
              fog = !fog;
              break;
            case Key::B:
              bloom = !bloom;
              break;
            case Key::T:
              styled = !styled;
              break;
            case Key::RIGHT:
            case Key::LEFT:
              paused = true;
              time   = std::max(0.f, time + (key == Key::RIGHT ? 1.f : -1.f) / 60);
              break;
            default:
              break;
            }
          });
    auto  now = Clock::now();
    float dt =
        fixed ? 0.f : std::clamp(std::chrono::duration<float>(now - before).count(), 0.f, .05f);
    before = now;
    if (!paused)
      time += dt;
    auto held = [&](Key k) { return keys[size_t(k)] ? 1.f : 0.f; };
    angle += (held(Key::D) - held(Key::A)) * dt * 1.3f;
    travel  = std::clamp(travel + dt * (held(Key::W) - held(Key::S)) * 2.5f, -8.f, 24.f);
    auto &s = Shots[shot];
    float z = -travel;
    if (shot == 0)
      z -= std::fmod((time - s.time) * 3.65f, 15.f);
    if (shot == 4)
      z += std::fmod((time - s.time) * (1.2f / 1.08f), 9.f);
    simd_float3 pos = {0, 0, z};
    auto        eye = s.eye;
    eye.x           = cosf(angle) * s.eye.x + sinf(angle) * s.eye.z;
    eye.z           = cosf(angle) * s.eye.z - sinf(angle) * s.eye.x;
    auto &camera    = ctx.GetCamera();
    // Keep 10 cm for the street. Move the near plane in only for close-ups.
    const float nearPlane = std::clamp(.1f * simd_distance(eye, s.target), .01f, .10f);
    camera.buildPerspective(
        .7f, std::max(1.f, width) / std::max(1.f, height), nearPlane, 180.f, DepthMode::Reversed);
    camera.buildModelView(eye + pos, s.target + pos, {0, 1, 0});
    PostProcessing3D post;
    post.bloom = {bloom ? .48f : 0.f, .38f, 7.f};
    post.ssao = post.multiScaleSsao = true;
    ctx.SetPostProcessing3D(post);
    ctx.SetLight3D({-.5f, -.8f, -.7f}, .16f, 0.f);
    ctx.SetFog3D({s.street && fog, {.034f, .084f, .144f}, 5, 44});
    ctx.SetHeightFog3D({s.street && fog, {.045f, .10f, .19f}, .024f, 1, .46f, .72f});
    ctx.SetPlanarReflection3D({s.street && wet ? .92f : 0.f, 0, .5f, .58f, time});
    if (s.street)
    {
      ModelVisibility3D ground;
      ground.planarReceiver = true;
      ctx.SetModelVisibility3D(ground);
      ctx.SubmitModelLights3D(street, {}, {}, {1, 1, 1});
      if (!ctx.SetModelShader(styled ? asphalt : nullptr))
        throw std::runtime_error("street shader unavailable");
      ctx.SetModelHighlight3D({.035f, 19.f});
      ctx.DrawModel3D(street, {}, {}, {1, 1, 1});
      ctx.SetModelVisibility3D({});
    }
    if (s.hero)
    {
      hero->SetAnimationTime(time);
      ctx.SetModelHighlight3D({});
      if (!ctx.SetModelShader(!styled ? nullptr : !materials ? character : lines ? inked : grouped))
        throw std::runtime_error("character shader unavailable");
      ctx.DrawModel3D(hero, pos, {0, s.yaw, 0}, {1, 1, 1});
    }
    ctx.SetModelShader(nullptr);
    if (fixed && shot == 5)
    {
      std::cout << "Mio buffers after five views: "
                << ctx.GetModelResourceStats(std::array{hero}).bufferBytes << " bytes\n";
      std::cout << "Reflection targets: " << ctx.GetRenderMemoryStats().planarReflectionBytes
                << " bytes\n";
    }
    if (!fixed && hud)
    {
      float w = width / std::max(1.f, ctx.ContentScale());
      ctx.FillRoundRect(
          {12, 12}, {std::max(35.f, std::min(w - 12, 680.f)), 66}, 8, {.012f, .019f, .04f, .85f});
      ctx.SetTextColor(.69f, 1, .93f, 1);
      ctx.Print(std::string("RAIN STREET    /    ") + s.name + "    /    " + s.clip +
                    (paused ? "   PAUSED" : "") + "      1-6 view    A/D orbit    W/S move",
                24,
                31);
      ctx.SetTextColor(.89f, .9f, .96f, 1);
      ctx.Print("Space pause   R reset   E wet   M materials   O line   T style   F fog   B bloom  "
                " Tab hide",
                24,
                53);
    }
  }
};
void save(id<MTLTexture> color, const std::filesystem::path &path)
{
  const auto        w = color.width, h = color.height;
  NSBitmapImageRep *image = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr
                                                                    pixelsWide:w
                                                                    pixelsHigh:h
                                                                 bitsPerSample:8
                                                               samplesPerPixel:4
                                                                      hasAlpha:YES
                                                                      isPlanar:NO
                                                                colorSpaceName:NSDeviceRGBColorSpace
                                                                   bytesPerRow:4 * w
                                                                  bitsPerPixel:32];
  if (!image)
    throw std::runtime_error("image allocation failed");
  [color getBytes:image.bitmapData
      bytesPerRow:w * 4
       fromRegion:MTLRegionMake2D(0, 0, w, h)
      mipmapLevel:0];
  auto data = [image representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  if (![data writeToFile:[NSString stringWithUTF8String:path.c_str()] atomically:YES])
    throw std::runtime_error("PNG write failed");
}

int capture(Loop &loop, const std::filesystem::path &dir)
{
  auto device = MTLCreateSystemDefaultDevice();
  if (!device)
  {
    std::cerr << "Metal device unavailable\n";
    return 77;
  }
  std::filesystem::create_directories(dir);
  constexpr int w = 1280, h = 720;
  loop.fixed            = true;
  MTKView *view         = [[MTKView alloc] initWithFrame:NSMakeRect(0, 0, w, h) device:device];
  view.paused           = YES;
  view.colorPixelFormat = MTLPixelFormatRGBA8Unorm_sRGB;
  view.depthStencilPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
  const auto options           = loop.GetRenderOptions();
  view.sampleCount             = internal::SelectSampleCount(
      options.sampleCount, [&](uint32_t n) { return [device supportsTextureSampleCount:n]; });
  Renderer *renderer = [[Renderer alloc] initWithMetalKitView:view renderOptions:options];
  [renderer setApplicationLoop:&loop];
  [renderer startApplicationLoop];
  auto desc        = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:view.colorPixelFormat
                                                                        width:w
                                                                       height:h
                                                                    mipmapped:NO];
  desc.usage       = MTLTextureUsageRenderTarget;
  desc.storageMode = MTLStorageModeShared;
  id<MTLTexture> color = [device newTextureWithDescriptor:desc];
  desc.storageMode     = MTLStorageModePrivate;
  id<MTLTexture> msaa  = nil;
  if (view.sampleCount > 1)
  {
    desc.textureType = MTLTextureType2DMultisample;
    desc.sampleCount = view.sampleCount;
    msaa             = [device newTextureWithDescriptor:desc];
  }
  desc.pixelFormat = view.depthStencilPixelFormat;
  auto depth       = [device newTextureWithDescriptor:desc];
  if (!color || !depth || (view.sampleCount > 1 && !msaa))
    throw std::runtime_error("capture targets unavailable");
  auto pass                           = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture    = msaa ? msaa : color;
  pass.colorAttachments[0].loadAction = MTLLoadActionClear;
  pass.colorAttachments[0].storeAction =
      msaa ? MTLStoreActionMultisampleResolve : MTLStoreActionStore;
  if (msaa)
    pass.colorAttachments[0].resolveTexture = color;
  pass.colorAttachments[0].clearColor = MTLClearColorMake(.034, .084, .144, 1);
  pass.depthAttachment.texture = pass.stencilAttachment.texture = depth;
  pass.depthAttachment.loadAction = pass.stencilAttachment.loadAction = MTLLoadActionClear;
  for (unsigned i = 0; i < std::size(Shots); ++i)
    @autoreleasepool
    {
      loop.select(i);
      if (![renderer drawInMTKView:view offscreen:pass])
        throw std::runtime_error("offscreen render failed");
      save(color, dir / (std::string(Shots[i].name) + ".png"));
    }
  auto compare = [&](unsigned i, const char *name)
  {
    loop.select(i);
    if (![renderer drawInMTKView:view offscreen:pass])
      throw std::runtime_error("comparison render failed");
    save(color, dir / name);
  };
  loop.variant(true, false);
  compare(3, "wink-no-lines.png");
  loop.variant(false, false);
  compare(3, "wink-single.png");
  loop.variant(true, true);
  loop.wet = false;
  compare(0, "chase-dry.png");
  compare(1, "street-dry.png");
  loop.styled = false;
  compare(1, "street-plain.png");
  return 0;
}
} // namespace rain
int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      auto        loop       = std::make_shared<rain::Loop>();
      const char *captureDir = nullptr;
      for (int i = 1; i < argc; ++i)
      {
        const std::string_view arg(argv[i]);
        if (arg == "--msaa")
          loop->options.sampleCount = 4;
        else if (arg == "--capture")
        {
          if (++i == argc || std::string_view(argv[i]).starts_with("--"))
            throw std::invalid_argument("--capture requires an output directory");
          captureDir = argv[i];
        }
      }
      if (captureDir)
        return rain::capture(*loop, captureDir);
      alloy3d::LaunchApplication(loop);
    }
    catch (const std::exception &e)
    {
      std::cerr << e.what() << '\n';
      return 1;
    }
    return 0;
  }
}
