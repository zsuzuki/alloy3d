#include "render_harness.h"
#include <fstream>
#include <future>
#include <iostream>
#include <limits>
static int R(uint32_t p) { return (p >> 16) & 255; }
static int G(uint32_t p) { return (p >> 8) & 255; }
static int B(uint32_t p) { return p & 255; }
int main(int argc, char **argv) {
  @autoreleasepool {
    try {
      Check(argc == 4,
            "usage: ibl_regression shaders pbr-fixtures ibl-fixtures");
      auto device = MTLCreateSystemDefaultDevice();
      if (!device)
        return 77;
      {
        Harness h(device, argv[1]);
        auto root = std::filesystem::path(argv[3]);
        alloy3d::CameraData camera;
        auto metal = h.Load(std::filesystem::path(argv[2]) / "metal.glb"),
             dielectric =
                 h.Load(std::filesystem::path(argv[2]) / "dielectric.glb"),
             rough = h.Load(std::filesystem::path(argv[2]) / "rough_metal.glb"),
             emission = h.Load(std::filesystem::path(argv[2]) / "emission.glb"),
             unlit =
                 h.Load(std::filesystem::path(argv[2]) / "unlit_emission.glb");
        [h.draw setLightDirection:{0, 0, -1} ambient:0 diffuse:0];
        [h.draw setModelMaterialDetail:{true}];
        auto submit = [&](MetalModel *m) {
          [h.draw drawModel:m
                   position:{0, 0, .4f}
                   rotation:{}
                      scale:{1, 1, 1}
                      color:{1, 1, 1, 1}];
        };
        auto pixels = [&](MetalModel *m) {
          return h.Run(camera, [&] { submit(m); });
        };
        auto center = [&](MetalModel *m) { return pixels(m)[128 * 256 + 128]; };
        auto before = pixels(metal);
        auto em = center(emission), ul = center(unlit);
        auto set = [&](std::string name, float intensity = 1,
                       float rotation = 0) {
          [h.draw setImageBasedLight:(alloy3d::ImageBasedLight3D{
                                         true, (root / name).string(),
                                         intensity, rotation})];
        };
        set("white.ibl");
        auto m = center(metal), d = center(dielectric);
        std::cout << "white metal " << R(m) << "," << G(m) << "," << B(m)
                  << " dielectric " << R(d) << "," << G(d) << "," << B(d)
                  << "\n";
        // At normal incidence GGX white-environment reflection is
        // baseColor*integrated visibility.
        Check(R(m) > 75 && R(m) < 105 && G(m) > 35 && G(m) < 55 && B(m) > 7 &&
                  B(m) < 16,
              "constant environment metal energy/tint");
        Check(R(d) > 85 && R(d) < 115 && G(d) > 40 && G(d) < 65 && B(d) > 15 &&
                  B(d) < 28,
              "dielectric diffuse/specular energy");
        Check(center(unlit) == ul, "IBL changed explicit unlit");
        // A worker prepares an immutable texture. Rebinding or releasing the
        // handle must never replace either volume's contents in place.
        alloy3d::SkyVisibility3D volume;
        volume.origin = {-2,-2,-2};
        volume.extent = {4,4,4};
        volume.size = {2,2,2};
        volume.strength = .5f;
        auto half = std::async(std::launch::async, [device, volume] {
          @autoreleasepool {
            uint8_t data[8]{};
            return alloy3d::metal::CreateVisibilityVolume3D(device, volume, data);
          }
        }).get();
        [h.draw setImageBasedLightVisibility:half];
        auto dim = center(dielectric);
        Check(R(dim) < R(d) && R(dim) > 0 && R(center(metal)) < R(m) &&
                  center(unlit) == ul, "IBL-only visibility");
        [h.draw setSkyVisibilityVolume:half];
        Check(R(center(dielectric)) < R(dim), "independent ambient and IBL fields");
        [h.draw setSkyVisibilityVolume:{}];
        Check(center(dielectric) == dim, "clearing AO changed IBL visibility");
        for (size_t n : {0u, 7u}) {
          bool rejected = false;
          try {
            uint8_t data[8]{};
            alloy3d::metal::CreateVisibilityVolume3D(device, volume, {data,n});
          } catch (const std::invalid_argument &) { rejected = true; }
          Check(rejected && center(dielectric) == dim, "invalid prepared volume");
        }
        [h.draw setSkyVisibilityVolume:half];
        [h.draw setImageBasedLightVisibility:{}];
        half.reset();
        Check(center(dielectric) == dim, "released handle invalidated bound AO");
        [h.draw setSkyVisibilityVolume:{}];
        Check(center(dielectric) == d && center(metal) == m, "unbind prepared volumes");
        // One surface spans the inside and outside of the field. The side
        // outside it stays byte-identical in the very same draw.
        auto open = pixels(dielectric);
        volume.origin.x = 0;
        volume.strength = 1;
        uint8_t black[8]{};
        auto room = alloy3d::metal::CreateVisibilityVolume3D(device, volume, black);
        [h.draw setImageBasedLightVisibility:room];
        auto split = pixels(dielectric);
        size_t inside = 0, outside = 0;
        for (size_t i = 0; i < split.size(); ++i) {
          if (i % 256 < 128) {
            Check(open[i] == split[i], "IBL field leaked across its boundary");
            outside += R(open[i]) > 10;
          } else {
            inside += R(open[i]) > 10 && !R(split[i]);
          }
        }
        Check(inside > 100 && outside > 100, "IBL field does not vary across a surface");
        [h.draw setImageBasedLightVisibility:{}];
        std::string emissionError;
        auto emissionProbe =
            [h.draw createModelShader:"float3 alloy3dShade(ModelSurface "
                                      "s,float4 p){return s.emissive;}"
                          diagnostics:emissionError];
        Check(bool(emissionProbe), emissionError.c_str());
        [h.draw setModelShader:emissionProbe parameters:{}];
        Check(center(emission) == em, "IBL changed native emission");
        [h.draw setModelShader:{} parameters:{}];
        std::string error;
        auto identity =
            [h.draw createModelMaterialShader:
                        "ModelMaterial alloy3dMaterial(ModelMaterial "
                        "m,ModelMaterialContext c,float4 p){return m;}"
                                  diagnostics:error];
        Check(bool(identity), error.c_str());
        [h.draw setModelShader:identity parameters:{}];
        Check(center(metal) == m, "custom material broke IBL");
        [h.draw setModelShader:{} parameters:{}];
        auto old = pixels(metal);
        bool threw = false;
        try {
          set("missing.ibl");
        } catch (const std::invalid_argument &) {
          threw = true;
        }
        Check(threw && pixels(metal) == old, "failed load mutated lighting");
        // Header, size, and radiance validation must reject malformed files
        // transactionally.
        std::ifstream source(root / "white.ibl", std::ios::binary);
        std::vector<char> original((std::istreambuf_iterator<char>(source)),
                                   {});
        for (int kind = 0; kind < 4; ++kind) {
          auto bad = original;
          if (kind == 0)
            bad.resize(23);
          if (kind == 1)
            bad.push_back(0);
          if (kind == 2) {
            float nan = std::numeric_limits<float>::quiet_NaN();
            std::memcpy(bad.data() + 24, &nan, 4);
          }
          if (kind == 3) {
            uint32_t wrong = 99;
            std::memcpy(bad.data() + 12, &wrong, 4);
          }
          auto path = root / ("invalid-" + std::to_string(kind) + ".ibl");
          {
            std::ofstream out(path, std::ios::binary);
            out.write(bad.data(), bad.size());
          }
          threw = false;
          try {
            set(path.filename().string());
          } catch (const std::invalid_argument &) {
            threw = true;
          }
          Check(threw && pixels(metal) == old,
                "malformed environment accepted or mutated state");
          std::filesystem::remove(path);
        }
        for (float invalid :
             {-1.f, 17.f, std::numeric_limits<float>::infinity()}) {
          threw = false;
          try {
            set("white.ibl", invalid);
          } catch (const std::invalid_argument &) {
            threw = true;
          }
          Check(threw && pixels(metal) == old,
                "invalid settings mutated lighting");
        }
        [h.draw
            setImageBasedLight:(alloy3d::ImageBasedLight3D{
                                   false, (root / "red.ibl").string(), 1, 0})];
        Check(pixels(metal) == before, "disabled IBL changed legacy output");
        set("red.ibl");
        auto red = center(metal);
        Check(R(red) > 75 && G(red) == 0 && B(red) == 0,
              "disabled-path cache aliased old environment");
        set("directional.ibl", 1, 0);
        auto sharp = center(metal), blurred = center(rough);
        set("directional.ibl", 1, 1.5f);
        auto turned = center(metal);
        std::cout << "directional sharp/rough/rotated " << R(sharp) << ","
                  << R(blurred) << "," << R(turned) << "\n";
        Check(std::abs(R(sharp) - R(blurred)) >= 2 && sharp != turned,
              "roughness mip or world yaw ignored");
        // Camera roll changes view basis but keeps world-space
        // surface/reflection invariant.
        set("directional.ibl");
        camera.buildModelView({0, 0, 3}, {0, 0, 0}, {0, 1, 0});
        camera.buildPerspective(.9f, 1, .1f, 20);
        auto c0 = center(metal);
        camera.buildModelView({0, 0, 3}, {0, 0, 0}, {1, 0, 0});
        auto c1 = center(metal);
        Check(std::abs(R(c0) - R(c1)) <= 2 && std::abs(G(c0) - G(c1)) <= 2,
              "environment rotated with camera");
        // Replacing maps after encoding must keep the pending command's
        // resources alive.
        camera = alloy3d::CameraData{};
        set("white.ibl");
        h.Begin(0);
        submit(metal);
        h.Encode(0, camera);
        set("red.ibl");
        [h.commands[0] commit];
        [h.commands[0] waitUntilCompleted];
        Check(h.commands[0].status == MTLCommandBufferStatusCompleted,
              "IBL replacement invalidated pending command");
        auto clone = [metal newInstance];
        [metal release];
        set("white.ibl");
        Check(center(clone) == m, "clone lost IBL material");
        std::array<Instance, 2> placements{
            {{{-.4f, 0, .4f}, {}, {.6f, .6f, 1}, {1, 1, 1, 1}},
             {{.4f, 0, .4f}, {}, {-.6f, .6f, 1}, {1, 1, 1, 1}}}};
        auto scalar = h.Run(camera, [&] {
          for (auto &i : placements)
            [h.draw drawModel:clone
                     position:i.position
                     rotation:i.rotation
                        scale:i.scale
                        color:i.color];
        });
        Check(scalar == h.Run(camera,
                              [&] {
                                [h.draw drawModelInstances:clone
                                                 instances:placements];
                              }),
              "IBL instances/parity differed");
        for (auto model : {clone, dielectric, rough, emission, unlit})
          [model release];
      }
      [device release];
      std::puts("IBL: constant energy/tint, diffuse, emission/unlit, custom "
                "shader, failed updates, disabled cache, roughness/yaw, world "
                "basis, pending resources, clone/instances passed");
      return 0;
    } catch (const std::exception &e) {
      std::fprintf(stderr, "FAIL: %s\n", e.what());
      return 1;
    }
  }
}
