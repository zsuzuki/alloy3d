#include "render_harness.h"
#include <alloy3d/visibility.h>
int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      Check(argc == 3, "usage: visibility_regression shaders.metallib fixtures");
      alloy3d::CameraData camera;
      alloy3d::Frustum3D  identity(camera);
      Check(identity.intersects({{1, 0, 0}, {2, 1, 1}}), "touching side plane was culled");
      Check(!identity.intersects({{1.01f, 0, 0}, {2, 1, 1}}), "outside side plane was visible");
      Check(!identity.intersects({{0, 0, -2}, {1, 1, -1}}), "Metal near clip plane was ignored");
      Check(identity.intersects({}), "unknown bounds should stay visible");
      camera.buildPerspective(.9f, 1, .1f, 50);
      camera.buildModelView({2, 3, 6}, {0, 0, 0}, {0, 1, 0});
      Check(alloy3d::Frustum3D(camera).intersects({{-1, -1, -1}, {1, 1, 1}}),
            "rotated camera lost target");
      auto device = MTLCreateSystemDefaultDevice();
      if (!device)
        return 77;
      {
        Harness                      h(device, argv[1]);
        auto                         root = std::filesystem::path(argv[2]);
        // With no shadow pass, culled placements should never consume a GPU page.
        auto opaque = h.Load(root / "opaque_alpha.glb");
        std::vector<Instance> outside(4096);
        for (auto &i : outside)
          i.position.x = 200;
        [h.draw setFrustumCulling:true];
        h.Run(camera, [&] { [h.draw drawModelInstances:opaque instances:outside]; });
        Check([h.draw memoryStats].instanceBufferBytes == 0, "offscreen batch allocated uniforms");
        outside[100].position = {-.7f, 0, 0};
        outside[100].color = {1, .3f, .3f, 1};
        Instance right{{.7f, 0, 0}, {}, {-1, 1, 1}, {.3f, 1, .3f, 1}};
        auto sparse = h.Run(camera, [&] {
          [h.draw drawModelInstances:opaque instances:outside];
          [h.draw drawModelInstances:opaque instances:std::span(&right, 1)];
        });
        Check([h.draw modelDrawCallCount] == 2 && [h.draw memoryStats].instanceBufferBytes < 65536,
              "sparse batches did not compact visible placements");
        [h.draw setFrustumCulling:false];
        auto expected = h.Run(camera, [&] {
          [h.draw drawModelInstances:opaque instances:std::span(&outside[100], 1)];
          [h.draw drawModelInstances:opaque instances:std::span(&right, 1)];
        });
        Check(sparse == expected, "compacting mixed batches changed visible pixels");
        auto pair = [&]
        {
          [h.draw setModelVisibility:{.occluded = true}];
          [h.draw drawModel:opaque
                   position:{-.7f, 0, 0}
                   rotation:{}
                      scale:{1, 1, 1}
                      color:{1, 1, 1, 1}];
          [h.draw setModelVisibility:{}];
          [h.draw drawModel:opaque
                   position:{.7f, 0, 0}
                   rotation:{}
                      scale:{1, 1, 1}
                      color:{1, 1, 1, 1}];
        };
        auto one = h.Run(camera, pair);
        [h.draw setOpaqueBatching:true];
        Check(one == h.Run(camera, pair) && [h.draw modelDrawCallCount] == 1,
              "batching merged different occlusion results");
        [h.draw setOpaqueBatching:false];
        [opaque release];

        alloy3d::DirectionalShadow3D shadow;
        shadow.enabled = true;
        [h.draw setDirectionalShadow:shadow];
        [h.draw setTransparentBatching:true];
        for (const char *name : {"opaque_alpha", "mask_checker", "blend_parts", "animated_blend"})
        {
          auto model = h.Load(root / (std::string(name) + ".glb"));
          [model setAnimationTime:.6f];
          std::vector<Instance> instances;
          for (int i = 0; i < 60; ++i)
            instances.push_back({{float(i % 10) * 4 - 18, float(i / 10) * 3 - 7, 0},
                                 {0, float(i) * .1f, 0},
                                 {i % 2 ? -.9f : .9f, 1, 1},
                                 {1, 1, 1, 1}});
          for (bool instanced : {false, true})
          {
            auto submit = [&]
            {
              if (instanced)
                [h.draw drawModelInstances:model instances:instances];
              else
                for (auto &i : instances)
                  [h.draw drawModel:model
                           position:i.position
                           rotation:i.rotation
                              scale:i.scale
                              color:i.color];
            };
            [h.draw setFrustumCulling:false];
            auto reference = h.Run(camera, submit);
            auto shadows   = [h.draw shadowDrawCallCount];
            auto calls     = [h.draw modelDrawCallCount];
            h.Run(camera,
                  [&]
                  {
                    [h.draw setModelVisibility:{.occluded = true}];
                    submit();
                    [h.draw setModelVisibility:{}];
                  });
            Check([h.draw modelDrawCallCount] == 0 && [h.draw shadowDrawCallCount] == shadows,
                  "main-view occlusion changed shadows or retained color draws");
            [h.draw setFrustumCulling:true];
            Check(reference == h.Run(camera, submit), "culling changed visible pixels or shadows");
            Check([h.draw shadowDrawCallCount] == shadows, "culling removed shadow casters");
            Check([h.draw modelDrawCallCount] <= calls, "culling increased draw count");
            [h.draw setShadowCulling:true];
            Check(reference == h.Run(camera, submit), "light-frustum culling changed pixels");
            Check([h.draw shadowDrawCallCount] <= shadows, "shadow culling increased draw count");
            if (!instanced)
            {
              [h.draw setOpaqueBatching:true];
              Check(reference == h.Run(camera, submit),
                    "automatic batches changed culled geometry or shadows");
              if (std::string_view(name) == "opaque_alpha")
                Check([h.draw modelDrawCallCount] == 1 && [h.draw shadowDrawCallCount] == 1,
                      "opaque color and shadow batches did not merge");
              [h.draw setOpaqueBatching:false];
            }
            [h.draw setShadowCulling:false];
          }
          [model release];
        }
      }
      [device release];
      return 0;
    }
    catch (const std::exception &e)
    {
      std::fprintf(stderr, "FAIL: %s\n", e.what());
      return 1;
    }
  }
}
