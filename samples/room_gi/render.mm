// The original GLB is submitted to Alloy3D. The separate cropped mesh is used only for light
// transport.
#include "render.h"
#include "render_harness.h"
#import <ImageIO/ImageIO.h>
#include <alloy3d/model.h>

namespace room
{
using namespace alloy3d;
using Path          = std::filesystem::path;
constexpr int width = 1280, height = 800;

void savePNG(const Path &path, const Pixels &rgba)
{
  Check(!std::filesystem::exists(path), "refusing to overwrite image");
  auto space    = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  auto provider = CGDataProviderCreateWithData(nullptr, rgba.data(), rgba.size() * 4, nullptr);
  auto image    = CGImageCreate(width,
                                height,
                                8,
                                32,
                                width * 4,
                                space,
                                CGBitmapInfo(kCGBitmapByteOrder32Little) |
                                    CGBitmapInfo(kCGImageAlphaNoneSkipFirst),
                                provider,
                                nullptr,
                                false,
                                kCGRenderingIntentDefault);
  auto url      = [NSURL fileURLWithPath:@(path.c_str())];
  auto dest     = CGImageDestinationCreateWithURL((CFURLRef)url, CFSTR("public.png"), 1, nullptr);
  Check(dest && image, "capture creation failed");
  CGImageDestinationAddImage(dest, image, nullptr);
  auto ok = CGImageDestinationFinalize(dest);
  CFRelease(dest);
  CGImageRelease(image);
  CGDataProviderRelease(provider);
  CGColorSpaceRelease(space);
  Check(ok, "capture failed");
}

struct Renderer::Scene
{
  Harness             h;
  MetalModel         *model;
  size_t              slider, candle;
  simd_float4x4       closed, flame;
  simd_float3         origin;
  DiffuseProbeGrid3D  grid{};
  std::vector<size_t> lampIndices;
  Scene(const Path &root, const Path &resources, const std::string &key)
      : h([MTLCreateSystemDefaultDevice() autorelease],
          (root / "release/shaders/shaders.metallib").c_str(), width, 2, true, false, height, true)
  {
    NSData *data = [NSData dataWithContentsOfFile:@((root / "test/scenes.json").c_str())];
    Check(data != nil, "missing test scene");
    NSDictionary *table = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSDictionary *room  = table[@"rooms"][@(key.c_str())];
    Check([room[@"source"] isEqual:@"waka52"] && [room[@"sign"] intValue] == 1,
          "expected test district");
    NSArray *o = room[@"origin"];
    origin     = simd_float3{[o[0] floatValue], [o[1] floatValue], [o[2] floatValue]};
    grid.origin =
        origin + simd_float3{[room[@"corner"][0] floatValue], 0, [room[@"corner"][1] floatValue]};
    grid.extent     = simd_float3{10, 3, 10};
    grid.size       = simd_uint3{32, 12, 32};
    grid.normalBias = .18f;
    model           = h.Load(resources / "waka52.glb");
    Check(!model.textureLoadFailed, "the GLB has a missing texture");
    slider = [model rigIndexForName:room[@"leaf"]];
    Check([model rigTransformAtIndex:slider transform:&closed], "missing door");
    candle = [model rigIndexForName:@"KT_WakaFlame"];
    Check([model rigTransformAtIndex:candle transform:&flame], "missing candle flame");
    Check(simd_distance(closed.columns[3].xyz, origin) < .03f, "door is not in closed pose");
    auto lights = [model lights];
    for (size_t i = 0; i < lights.size(); ++i)
      Check([model setLightMultiplier:0 atIndex:i], "lamp disable failed");
    for (NSDictionary *lamp in room[@"lamps"])
    {
      auto found = std::find_if(lights.begin(),
                                lights.end(),
                                [&](const ModelLight3D &l)
                                { return l.definition == [lamp[@"id"] unsignedIntegerValue]; });
      Check(found != lights.end(), "missing light definition");
      simd_float4x4 pose;
      NSArray      *p = lamp[@"position"];
      auto expected = origin + simd_float3{[p[0] floatValue], [p[1] floatValue], [p[2] floatValue]};
      Check([model rigTransformAtIndex:found->node transform:&pose] &&
                simd_distance(pose.columns[3].xyz, expected) < .001f,
            "point light placement mismatch");
      lampIndices.push_back(size_t(found - lights.begin()));
    }
    PostProcessing3D fx;
    fx.exposure = 1.55f;
    fx.bloom    = {.045f, 1.1f, 3.5f};
    fx.ssao = fx.multiScaleSsao = true;
    h.post->set(fx);
    auto options             = ModelLighting3D::Game();
    options.pointShadowCount = 3;
    options.shadowResolution = 512;
    [h.draw setModelLighting:options];
    DirectionalLight3D sun;
    sun.ambient = sun.diffuse = 0;
    [h.draw setDirectionalLight:sun];
    HemisphereLight3D sky{true, {.55f, .73f, 1.f}, {.43f, .4f, .42f}, {0, 1, 0}, .075f};
    [h.draw setHemisphereLight:sky];
    [h.draw setFrustumCulling:true];
    [h.draw setShadowCulling:true];
    h.clearColor = MTLClearColorMake(.012, .02, .042, 1);
  }
  ~Scene() { [model release]; }
};

Renderer::Renderer(const Path &root, const Path &resources, const std::string &room)
    : scene(new Scene(root, resources, room))
{
}
Renderer::~Renderer() { delete scene; }

RenderTime Renderer::draw(float shift, int mask, int view, float phase,
                          std::span<const uint8_t> texels, float strength, const Path &save)
{
  @autoreleasepool
  {
    auto &s = *scene;
    auto &h = s.h;
    h.Begin(0);
    auto pose = s.closed;
    pose.columns[3].x += shift;
    auto flame = s.flame;
    for (int axis = 0; axis < 3; ++axis)
      flame.columns[axis] *= (mask & 2) ? .97f : .00013f;
    const RigPoseOverride overrides[] = {{s.slider, pose}, {s.candle, flame}};
    Check([s.model applyRigPoseOverrides:overrides], "pose update failed");
    size_t active = 0;
    for (size_t k = 0; k < s.lampIndices.size(); k++)
    {
      bool on = mask & (k == 2 ? 2 : 1);
      active += on;
      Check([s.model setLightMultiplier:on ? 4.f : 0.f atIndex:s.lampIndices[k]],
            "lamp update failed");
    }
    auto start      = std::chrono::steady_clock::now();
    s.grid.strength = strength;
    [h.draw setDiffuseProbeGrid:s.grid texels:texels];
    auto upload =
        std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count();
    struct Shot
    {
      simd_float3 eye, look;
      float       fov;
    };
    const Shot views[] = {{{0, 1.48f, 1.12f}, {.65f, 1.3f, -3.6f}, 1.22f},
                          {{.46f, 1.45f, -1.28f}, {1.57f, 1.04f, -4.75f}, 1.12f},
                          {{.76f, 1.24f, -2.84f}, {1.94f, .81f, -3.46f}, 1.06f},
                          {{.74f, 1.35f, -3.06f}, {.29f, .94f, -.20f}, 1.18f}};
    auto       shot    = views[view];
    shot.eye.x += phase * .15f;
    CameraData camera;
    camera.buildPerspective(shot.fov, float(width) / height, .037f, 120, DepthMode::Reversed);
    camera.buildModelView(s.origin + shot.eye, s.origin + shot.look, {0, 1, 0});
    simd_float3 zero = {}, one = {1, 1, 1};
    simd_float4 white = {1, 1, 1, 1};
    [h.draw submitModelLights:s.model position:zero rotation:zero scale:one];
    [h.draw drawModel:s.model position:zero rotation:zero scale:one color:white];
    h.Encode(0, camera);
    auto cmd = h.commands[0];
    [cmd commit];
    [cmd waitUntilCompleted];
    Check(cmd.status == MTLCommandBufferStatusCompleted, "Alloy3D rendering failed");
    auto stats = h.draw.lightStats;
    Check(h.draw.modelDrawCallCount && stats.enabled == active && !stats.invalid && !stats.dropped,
          "lamp count or submission changed");
    if (!save.empty())
      savePNG(save, h.Read(0));
    return {upload, 1000 * (cmd.GPUEndTime - cmd.GPUStartTime), h.draw.modelDrawCallCount, active};
  }
}
} // namespace room
