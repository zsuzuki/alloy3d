#include "street.h"
#include "render_harness.h"
#include <alloy3d/model.h>

namespace van
{
using namespace alloy3d;
using Path  = std::filesystem::path;
using Clock = std::chrono::steady_clock;
static double ms(Clock::time_point start)
{
  return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}
struct Street::Scene
{
  Harness                         h;
  MetalModel                     *city, *lamps;
  ModelShaderPtr                  shader;
  std::array<RigPoseOverride, 10> rest;
  DiffuseProbeGrid3D              grid{};
  float                           aspect;

  Scene(const Path &out, const Path &resources, int w, int height)
      : h([MTLCreateSystemDefaultDevice() autorelease],
          (out / "release/shaders/shaders.metallib").c_str(), w, 4, true, false, height, true),
        aspect(float(w) / height)
  {
    city  = h.Load(resources / "avenue78.glb");
    lamps = h.Load(out / "scene/lamps.glb");
    Check(!city.textureLoadFailed && city.lights.size() == 223 && lamps.lights.size() == 2,
          "wrong avenue");
    NSArray *names = @[
      @"KT_AvenueTruck",
      @"KT_AvenueVanHub0",
      @"KT_AvenueVanHub1",
      @"KT_AvenueVanHub2",
      @"KT_AvenueVanHub3",
      @"KT_AvenueBus",
      @"KT_AvenueBusHub0",
      @"KT_AvenueBusHub1",
      @"KT_AvenueBusHub2",
      @"KT_AvenueBusHub3"
    ];
    for (size_t i = 0; i < rest.size(); ++i)
    {
      auto &r = rest[i];
      r.index = [city rigIndexForName:names[i]];
      Check([city rigTransformAtIndex:r.index transform:&r.transform], "missing vehicle part");
      if (i >= 5)
        r.transform.columns[3].x += 90.f;
    }
    auto code = [NSString stringWithContentsOfFile:@((out / "bin/lenses.metal").c_str())
                                          encoding:NSUTF8StringEncoding
                                             error:nil];
    Check(code, "missing lens shader");
    std::string error;
    shader = [h.draw createModelShader:code.UTF8String diagnostics:error];
    Check(bool(shader), error.c_str());
    PostProcessing3D fx;
    fx.exposure = 1.45f;
    fx.bloom    = {.115f, .68f, 6.f};
    fx.ssao = fx.multiScaleSsao = true;
    h.post->set(fx);
    auto options             = ModelLighting3D::Game();
    options.pointShadowCount = 0;
    [h.draw setModelLighting:options];
    DirectionalLight3D sun;
    sun.ambient = sun.diffuse = 0;
    [h.draw setDirectionalLight:sun];
    HemisphereLight3D sky{true, {.45f, .65f, 1.f}, {.29f, .33f, .44f}, {0, 1, 0}, .064f};
    [h.draw setHemisphereLight:sky];
    Fog3D fog{true, {.013f, .028f, .063f}, 13.f, 85.f};
    [h.draw setFog:fog];
    [h.draw setFrustumCulling:true];
    h.clearColor    = MTLClearColorMake(.013, .028, .063, 1);
    grid.origin     = {-40.f, 0.f, -2.5f};
    grid.extent     = {20.f, 6.f, 20.f};
    grid.size       = {32, 12, 32};
    grid.normalBias = .33f;
  }
  ~Scene()
  {
    [lamps release];
    [city release];
  }
};
Street::Street(const Path &out, const Path &resources, int w, int h)
    : scene(new Scene(out, resources, w, h))
{
}
Street::~Street() { delete scene; }
DrawTime Street::draw(const Camera &c, float x, bool lights, float gain,
                      std::span<const uint8_t> grid, bool capture)
{
  @autoreleasepool
  {
    auto &s     = *scene;
    auto &h     = s.h;
    auto  start = Clock::now();
    h.Begin(0);
    auto poses = s.rest;
    auto wheel = simd_matrix4x4(simd_quaternion(-x / .292f, simd_float3{0, 0, 1}));
    for (int i = 0; i < 5; ++i)
    {
      auto &t = poses[i].transform;
      if (i)
        t = simd_mul(t, wheel);
      t.columns[3].x += x;
    }
    Check([s.city applyRigPoseOverrides:poses], "pose update failed");
    Check([h.draw setModelShader:s.shader parameters:{x, lights ? 1.f : 0.f, 0, 0}],
          "lens shader rejected");
    auto upload     = Clock::now();
    s.grid.strength = gain;
    [h.draw setDiffuseProbeGrid:s.grid texels:grid];
    double     cost = ms(upload);
    CameraData cam;
    cam.buildPerspective(c.fov, s.aspect, .04f, 160.f, DepthMode::Reversed);
    cam.buildModelView(c.eye, c.aim, {0, 1, 0});
    [h.draw submitModelLights:s.city position:{} rotation:{} scale:{1, 1, 1}];
    if (lights)
      [h.draw submitModelLights:s.lamps position:{x, 0, 0} rotation:{} scale:{1, 1, 1}];
    [h.draw drawModel:s.city position:{} rotation:{} scale:{1, 1, 1} color:{1, 1, 1, 1}];
    h.Encode(0, cam);
    auto cmd = h.commands[0];
    [cmd commit];
    double submit = ms(start);
    [cmd waitUntilCompleted];
    Check(cmd.status == MTLCommandBufferStatusCompleted, "draw failed");
    auto stats = h.draw.lightStats;
    Check(h.draw.modelDrawCallCount && !stats.dropped && !stats.invalid &&
              stats.enabled == s.city.lights.size() + 2 * lights && !stats.saturatedCells,
          "unexpected street lights");
    if (capture)
    {
      auto pix = h.Read(0);
      Check(fwrite(pix.data(), 4, pix.size(), stdout) == pix.size(), "image stream failed");
    }
    return {cost, submit, (cmd.GPUEndTime - cmd.GPUStartTime) * 1000., h.draw.modelDrawCallCount};
  }
}
} // namespace van
