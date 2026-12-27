// An optional viewer for the local snapshot, with switches at a fixed camera and sun angle.
#import <Cocoa/Cocoa.h>
#import <MetalKit/MetalKit.h>
#include <alloy3d/alloy3d.h>
#include "grove.h"
#include "walk.h"
#include "viewpoints.h"
#include "worker.h"

namespace shop
{
using namespace alloy3d;
using Key = keyboard::KeyCode;

struct State
{
  int   mode = 0, tick = 87;
  bool  operator==(const State &) const = default;
  float phase() const { return float(tick) / last; }
};
constexpr const char *names[]  = {"base", "keys", "ane", "dense"};
constexpr const char *labels[] = {"1   現行   IBL + SSAO",
                                  "2   ベイク補間   9 時刻",
                                  "3   Core ML   CPU + ANE",
                                  "4   ベイク補間   65 時刻"};

class Viewer final : public ApplicationLoop
{
  town::Daylight                               day;
  std::unique_ptr<town::Streets>               streets;
  ApplicationContext::ModelPtr                 model;
  foliage::Grove<ApplicationContext::ModelPtr> grove;
  std::array<std::unique_ptr<Field>, 4>        fields;
  Worker                                       worker;
  Bytes                                        gridBytes;
  State                                        target{}, shown{-1, 0}, requested{};
  double                                       duration = 0;
  Cost                                         cost;
  std::array<bool, size_t(Key::Num9) + 1>      held{};
  int               view = 0, direction = 1, testStep = 0, testFrames = 0;
  bool              overlay = true, running = false, test;
  Clock::time_point time;
  town::Vec         foot{};
  float             eyeY = 0, yaw = 0, pitch = 0, fov = 0, aspect = 1.6f, advance = 0;
  bool              down(Key k) const { return held[size_t(k)]; }

  void reset(int index)
  {
    view   = index;
    auto v = viewpoints()[view];
    auto d = simd_normalize(v.look - v.eye);
    yaw    = atan2f(d.x, -d.z);
    pitch  = asinf(d.y);
    fov    = v.fov;
    foot   = {v.eye.x, index < 2 ? 0.f : .12f, v.eye.z};
    require(streets->walk(foot, 0, 0), "invalid starting point");
    eyeY = v.eye.y;
  }
  void press(Key key)
  {
    if (key >= Key::Num1 && key <= Key::Num4)
      target.mode = int(key) - int(Key::Num1);
    if (key == Key::C)
      target.mode = (target.mode + 1) % 4;
    if (key == Key::V)
      reset((view + 1) % 4);
    if (key == Key::H)
      overlay = !overlay;
    if (key == Key::SPC)
      running = !running;
    if (key == Key::Z || key == Key::X)
    {
      running     = false;
      target.tick = std::clamp(target.tick + (key == Key::X ? 2 : -2), 1, 127);
    }
    if (key == Key::R)
    {
      reset(0);
      running     = false;
      target.tick = 87;
    }
  }
  void input(float dt)
  {
    keyboard::Fetch(
        [this](Key k, bool pressed)
        {
          if (pressed && !down(k))
            press(k);
          held[size_t(k)] = pressed;
        });
    if (running)
    {
      advance += dt;
      if (advance >= .1f)
      {
        advance -= .1f;
        if (target.tick >= 127)
          direction = -1;
        if (target.tick <= 1)
          direction = 1;
        target.tick += direction;
      }
    }
    yaw += dt * 1.77f * ((down(Key::RIGHT) || down(Key::L)) - (down(Key::LEFT) || down(Key::J)));
    pitch = std::clamp(
        pitch + dt * 1.31f * ((down(Key::UP) || down(Key::I)) - (down(Key::DOWN) || down(Key::K))),
        -1.28f,
        1.28f);
    float forward = down(Key::W) - down(Key::S), right = down(Key::D) - down(Key::A);
    float length = hypotf(forward, right);
    if (!length)
      return;
    float distance = dt * (down(Key::LSHT) || down(Key::RSHT) ? 5.34f : 2.827f);
    int   n        = std::max(1, int(ceilf(distance / .04f)));
    float dx       = (forward * sinf(yaw) + right * cosf(yaw)) * distance / (n * length);
    float dz       = (right * sinf(yaw) - forward * cosf(yaw)) * distance / (n * length);
    for (int i = 0; i < n; ++i)
      if (!streets->walk(foot, dx, dz))
      {
        if (dx)
          streets->walk(foot, dx, 0);
        if (dz)
          streets->walk(foot, 0, dz);
      }
    eyeY += (foot.y + town::EyeHeight - eyeY) * (1 - expf(-dt * 21));
  }
  void updateLighting(ApplicationContext &ctx)
  {
    // Keep the last matched pair while a new grid is being generated. Drop stale results.
    Cost   latest;
    double elapsed;
    if (worker.take(gridBytes, latest, elapsed) && requested == target)
    {
      cost     = latest;
      duration = elapsed;
      require(ctx.SetDiffuseProbeGrid3D(settings(), gridBytes), "probe upload failed");
      ctx.SetDirectionalLight3D(sun(target.phase()));
      shown = target;
    }
    if (shown == target)
      return;
    if (target.mode == 0)
    {
      cost     = {};
      duration = 0;
      require(ctx.SetDiffuseProbeGrid3D({}), "probe reset failed");
      ctx.SetDirectionalLight3D(sun(target.phase()));
      shown = target;
    }
    else if (!worker.pending())
    {
      requested = target;
      worker.start(*fields[target.mode], target.phase());
    }
  }
  void hud(ApplicationContext &ctx)
  {
    if (!overlay || shown.mode < 0)
      return;
    ctx.FillRoundRect({16, 16}, {496, 108}, 10, {.013, .025, .03, .89});
    ctx.SetTextFontSize(17);
    ctx.SetTextFontColor(.99, .88, .67, 1);
    ctx.Print(labels[shown.mode], 32, 27);
    char status[120];
    snprintf(
        status, sizeof(status), "太陽  %d / 128     %s", shown.tick, running ? "再生中" : "固定");
    ctx.Print(status, 292, 27);
    ctx.SetTextFontSize(14);
    ctx.SetTextFontColor(.92, .95, .98, 1);
    if (shown.mode == 2)
      snprintf(status,
               sizeof(status),
               "推論  %.2f ms      更新処理  %.2f ms   （直近の 1 回）",
               cost.prediction,
               duration);
    else if (shown.mode)
      snprintf(status,
               sizeof(status),
               "補間  %.2f ms      更新処理  %.2f ms   （直近の 1 回）",
               cost.pack,
               duration);
    else
      snprintf(status, sizeof(status), "店先から店内まで、太陽光が一度反射する効果を比較");
    ctx.Print(status, 32, 53);
    ctx.Print("1〜4 / C  方式     V  視点     Z / X  太陽     Space  再生・停止", 32, 76);
    ctx.Print("WASD  移動     IJKL / 矢印  見回す     R  初期位置     H  表示", 32, 98);
  }
  void verify(ApplicationContext &ctx)
  {
    if (shown != target || !ctx.GetGpuMilliseconds() || ++testFrames < 8)
      return;
    require(ctx.GetLightStats3D().enabled == 52, "missing lights");
    fprintf(stderr,
            "GPU frame completed, mode=%s view=%d phase=%d work=%.3f ms\n",
            names[shown.mode],
            view,
            shown.tick,
            duration);
    if (++testStep == 5)
    {
      test = false;
      dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp terminate:nil];
      });
      return;
    }
    testFrames = 0;
    press(Key::C);
    press(Key::V);
    press(Key::X);
    require(target.mode == testStep % 4 && view == testStep % 4 && target.tick == 87 + 2 * testStep,
            "input failed");
  }

public:
  explicit Viewer(bool smoke) : test(smoke) {}
  const char *GetApplicationName() const override
  {
    return "三日月橋の道具屋  ·  間接光の比較  ·  H  操作";
  }
  RenderOptions GetRenderOptions() const override { return {2, true, false, 120}; }
  bool          InitialWindowSize(double &w, double &h, bool &border) override
  {
    w      = 1280;
    h      = 800;
    border = true;
    return true;
  }
  void ResizeWindow(double w, double h) override
  {
    if (w > 0 && h > 0)
      aspect = w / h;
  }
  void WillCloseWindow() override { keyboard::Fetch({}); }
  void WindowClearColor(double &r, double &g, double &b, double &a) override
  {
    r = town::Sky.x;
    g = town::Sky.y;
    b = town::Sky.z;
    a = 1;
  }
  void Start(ApplicationContext &ctx) override
  {
    Path root = NSBundle.mainBundle.resourcePath.fileSystemRepresentation;
    streets   = std::make_unique<town::Streets>(root / "quarter.glb");
    reset(0);
    auto load = [&](const Path &file)
    {
      auto part = ctx.LoadModel(file.string());
      require(part && part->IsLoaded() && !part->TextureLoadFailed(),
              "load failed: " + file.string());
      return part;
    };
    model = load(root / "quarter.glb");
    require(grove.load(root, load) == 54, "expected a GRV2 pack");
    for (int i = 1; i < 4; ++i)
      fields[i] = std::make_unique<Field>(root, names[i]);
    require(ctx.SetImageBasedLight3D(day.ibl) && ctx.SetDirectionalShadow3D(day.shadow) &&
                ctx.SetModelLighting3D(day.lamps) && ctx.SetModelMaterialDetail3D(day.detail),
            "lighting unavailable");
    ctx.SetModelTextureSampling3D({8});
    ctx.SetFrustumCulling3D(true);
    ctx.SetShadowCulling3D(true);
    ctx.SetPostProcessing3D(day.post);
    updateLighting(ctx);
    if (test)
      [NSTimer scheduledTimerWithTimeInterval:.1
                                      repeats:YES
                                        block:^(NSTimer *timer) {
                                          for (NSWindow *w in NSApp.windows)
                                            if ([w.contentView isKindOfClass:MTKView.class])
                                              [(MTKView *)w.contentView draw];
                                        }];
    time = Clock::now();
  }
  void Update(ApplicationContext &ctx) override
  {
    auto  now = Clock::now();
    float dt  = std::clamp(std::chrono::duration<float>(now - time).count(), 0.f, .055f);
    time      = now;
    if (!test)
      input(dt);
    updateLighting(ctx);
    town::Vec eye{foot.x, eyeY, foot.z};
    auto     &camera = ctx.GetCamera();
    camera.buildPerspective(fov, aspect, .044f, 180);
    camera.buildModelView(
        eye,
        eye + town::Vec{sinf(yaw) * cosf(pitch), sinf(pitch), -cosf(yaw) * cosf(pitch)},
        {0, 1, 0});
    ctx.SetFog3D(day.haze(eye.y));
    day.river.time = .5f;
    ctx.SetPlanarReflection3D(day.river);
    ctx.SetModelVisibility3D(day.visibility);
    ctx.SubmitModelLights3D(model, town::Zero, town::Zero, town::One);
    ctx.DrawModel3D(model, town::Zero, town::Zero, town::One);
    grove.draw(ctx, camera);
    hud(ctx);
    if (test)
      verify(ctx);
  }
};
} // namespace shop

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    bool smoke = argc == 2 && !strcmp(argv[1], "--smoke");
    if (smoke)
      dispatch_after(
          dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            fprintf(stderr, "GPU frame timeout\n");
            exit(1);
          });
    alloy3d::LaunchApplication(std::make_shared<shop::Viewer>(smoke));
  }
}
