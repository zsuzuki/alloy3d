// Offscreen street experiment. The input is a list of shots; stdout is a stream of BGRA8 frames.
#include "render_harness.h"
#include <alloy3d/model.h>
#include <fstream>
#include <iostream>
#include <sstream>

namespace
{
using namespace alloy3d;
using Path             = std::filesystem::path;
using Clock            = std::chrono::steady_clock;
constexpr size_t cells = 32 * 23 * 32;
constexpr float  range = .25f;

double ms(Clock::time_point t)
{
  return std::chrono::duration<double, std::milli>(Clock::now() - t).count();
}

struct Basis
{
  std::vector<simd_half4> texels;

  void load(const Path &file)
  {
    Check(std::filesystem::file_size(file) == cells * 4 * sizeof(simd_half4), "bad basis size");
    texels.resize(4 * cells);
    std::ifstream in(file, std::ios::binary);
    in.read(reinterpret_cast<char *>(texels.data()), texels.size() * sizeof(simd_half4));
    Check(bool(in), "missing basis");
  }

  // The two irradiance fields and their first moments are linear in lamp intensity.
  // Mix before quantisation. Do not add the offset twice in the signed moment slab.
  void mix(float red, float cyan, std::vector<simd_uchar4> &dest) const
  {
    Check(!texels.empty(), "requested basis was not generated");
    for (size_t slab = 0; slab < 2; ++slab)
    {
      const float scale  = (slab ? 127.f : 255.f) / range;
      simd_float4 offset = slab ? simd_float4{128, 128, 128, 0} : simd_float4{};
      for (size_t j = slab * cells; j < (slab + 1) * cells; ++j)
      {
        auto a  = __builtin_convertvector(texels[j], simd_float4);
        auto b  = __builtin_convertvector(texels[j + 2 * cells], simd_float4);
        auto t  = (a * red + b * cyan) * scale + offset + .5f;
        dest[j] = __builtin_convertvector(
            simd_clamp(t, simd_float4{}, simd_float4{255, 255, 255, 0}), simd_uchar4);
      }
    }
  }
};

struct Shot
{
  std::string method;
  float       red, cyan, gain;
  simd_float3 eye, aim;
  float       fov;
  explicit Shot(const std::string &line)
  {
    std::istringstream in(line);
    float              x, y, z, u, v, w;
    Check(bool(in >> method >> red >> cyan >> gain >> x >> y >> z >> u >> v >> w >> fov),
          "expected METHOD RED CYAN GAIN eye_xyz aim_xyz vertical_fov");
    Check((method == "signs" || method == "direct" || method == "reference" || method == "hybrid" ||
           method == "tinted") &&
              red >= 0 && red <= 1 && cyan >= 0 && cyan <= 1 && gain >= 0 && gain * range <= 1 &&
              fov > .1f && fov < 2.5f,
          "bad frame");
    eye = {x, y, z};
    aim = {u, v, w};
  }
};

struct Street
{
  Harness                  h;
  MetalModel              *city, *rig;
  ModelShaderPtr           shader;
  Basis                    baked, hybrid, tinted;
  std::vector<simd_uchar4> mixed;
  DiffuseProbeGrid3D       grid{};
  float                    aspect;
  Street(const Path &root, const Path &resources, int width, int height)
      : h([MTLCreateSystemDefaultDevice() autorelease],
          (root / "release/shaders/shaders.metallib").c_str(), width, 4, true, false, height, true),
        mixed(2 * cells), aspect(float(width) / height)
  {
    city = h.Load(resources / "avenue78.glb");
    rig  = h.Load(root / "scene/neon.glb");
    Check(!city.textureLoadFailed && city.lights.size() == 223 && rig.lights.size() == 227,
          "asset mismatch");
    for (size_t i = 0; i < 4; ++i)
      Check(rig.lights[i].definition == i, "unexpected circuit order");
    auto code = [NSString stringWithContentsOfFile:@((root / "bin/signs.metal").c_str())
                                          encoding:NSUTF8StringEncoding
                                             error:nil];
    Check(code != nil, "missing sign shader");
    std::string error;
    shader = [h.draw createModelShader:code.UTF8String diagnostics:error];
    Check(bool(shader), error.c_str());
    grid.origin = {-22, 0, -19};
    grid.extent = {20, 11.5f, 20};
    grid.size   = {32, 23, 32};
    // Nearly a full cell: a half-cell still samples the bright top of the thin awning.
    grid.normalBias = .60f;
    baked.load(root / "basis/reference.f16");
    auto file = root / "basis/hybrid.f16";
    if (std::filesystem::exists(file))
    {
      hybrid.load(file);
      tinted.load(root / "basis/tinted.f16");
    }

    PostProcessing3D fx;
    fx.exposure = 1.45f;
    fx.bloom    = {.115f, .68f, 6.f};
    fx.ssao = fx.multiScaleSsao = true;
    h.post->set(fx);
    auto options             = ModelLighting3D::Game();
    options.shadowResolution = 512;
    [h.draw setModelLighting:options];
    DirectionalLight3D sun;
    sun.ambient = sun.diffuse = 0;
    [h.draw setDirectionalLight:sun];
    HemisphereLight3D sky{true, {.45f, .65f, 1.f}, {.29f, .33f, .44f}, {0, 1, 0}, .083f};
    [h.draw setHemisphereLight:sky];
    Fog3D fog{true, {.013f, .028f, .063f}, 13.f, 85.f};
    [h.draw setFog:fog];
    [h.draw setFrustumCulling:true];
    [h.draw setShadowCulling:true];
    h.clearColor = MTLClearColorMake(.013, .028, .063, 1);
  }
  ~Street()
  {
    [city release];
    [rig release];
  }

  void render(const Shot &shot, std::ostream &log, bool capture)
  {
    @autoreleasepool
    {
      auto start = Clock::now();
      h.Begin(0);
      bool   direct = shot.method != "signs";
      bool   gi     = direct && shot.method != "direct";
      size_t active = 0;
      for (unsigned i = 0; i < 4; ++i)
      {
        float power = direct ? (i < 2 ? shot.red : shot.cyan) : 0;
        Check([rig setLightMultiplier:power atIndex:i], "could not set sign power");
        active += power > 0;
      }
      Check([h.draw setModelShader:shader parameters:{shot.red, shot.cyan, 0, 0}],
            "shader rejected");
      auto mixStart = Clock::now();
      if (gi)
      {
        const auto &field = shot.method == "hybrid"   ? hybrid
                            : shot.method == "tinted" ? tinted
                                                      : baked;
        field.mix(shot.red, shot.cyan, mixed);
      }
      double mixing = ms(mixStart);
      auto   upload = Clock::now();
      grid.strength = gi ? range * shot.gain : 0.f;
      std::span<const uint8_t> data;
      if (gi)
        data = {reinterpret_cast<const uint8_t *>(mixed.data()),
                mixed.size() * sizeof(simd_uchar4)};
      [h.draw setDiffuseProbeGrid:grid texels:data];
      double uploadMs = ms(upload);

      CameraData camera;
      camera.buildPerspective(shot.fov, aspect, .04f, 160.f, DepthMode::Reversed);
      camera.buildModelView(shot.eye, shot.aim, {0, 1, 0});
      // Only submit lamps from the companion GLB. Only draw geometry from the avenue.
      [h.draw submitModelLights:rig position:{} rotation:{} scale:{1, 1, 1}];
      [h.draw drawModel:city position:{} rotation:{} scale:{1, 1, 1} color:{1, 1, 1, 1}];
      h.Encode(0, camera);
      auto cmd = h.commands[0];
      [cmd commit];
      double encode = ms(start);
      [cmd waitUntilCompleted];
      const double wall = ms(start);
      Check(cmd.status == MTLCommandBufferStatusCompleted, "render failed");
      auto stats = h.draw.lightStats;
      Check(h.draw.modelDrawCallCount && !stats.dropped && !stats.invalid &&
                stats.enabled == active + city.lights.size() && stats.shadowedLights == active,
            "unexpected light count or shadows");
      log << shot.method << ',' << shot.red << ',' << shot.cyan << ',' << shot.gain << ',' << mixing
          << ',' << uploadMs << ',' << encode << ',' << (cmd.GPUEndTime - cmd.GPUStartTime) * 1000
          << ',' << wall << ',' << h.draw.modelDrawCallCount << ',' << active << ','
          << stats.updatedShadowFaces << '\n';
      if (capture)
      {
        auto pixels = h.Read(0);
        Check(fwrite(pixels.data(), 4, pixels.size(), stdout) == pixels.size(), "capture failed");
      }
    }
  }
};
} // namespace

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      Check(argc == 8, "avenue OUT RESOURCES WIDTH HEIGHT SHOTS LOG capture|bench");
      int width = std::stoi(argv[3]), height = std::stoi(argv[4]);
      Check(width > 0 && height > 0 && width <= 4096 && height <= 4096, "bad dimensions");
      bool capture = std::string(argv[7]) == "capture";
      Check(capture || std::string(argv[7]) == "bench", "unknown mode");
      std::ifstream frames(argv[5]);
      Check(frames && !std::filesystem::exists(argv[6]), "need shots and a new log");
      std::ofstream log(argv[6]);
      log.exceptions(std::ios::failbit | std::ios::badbit);
      log << "method,red,cyan,gain,mix_ms,upload_ms,encode_ms,gpu_ms,wall_ms,draws,active,faces\n";
      Street street(argv[1], argv[2], width, height);
      size_t count = 0;
      for (std::string line; std::getline(frames, line);)
      {
        street.render(Shot(line), log, capture);
        ++count;
      }
      Check(count && frames.eof(), "no complete frame list");
      return 0;
    }
    catch (const std::exception &e)
    {
      std::cerr << e.what() << std::endl;
      return 1;
    }
  }
}
