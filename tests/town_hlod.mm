#include "render_harness.h"
#include "block_hlod.h"
#include "occluding_walls.h"

// No external town assets. Exercise the same packed vertex, material and
// transparent sorting paths on small fixtures with exactly representable offsets.
static void Test(Harness &h, const std::filesystem::path &root)
{
  using namespace river_town;
  auto                    opaque   = h.Load(root / "unlit.glb");
  auto                    lit      = h.Load(root / "single_sided.glb");
  auto                    glass    = h.Load(root / "blend_blue.glb");
  auto                    mirrored = h.Load(root / "mirrored_node.glb");
  {
    std::vector<Wall> walls;
    auto              placement = matrix_identity_float4x4;
    AppendWalls(walls, lit, placement);
    Check(walls.empty(), "small triangles used as walls");
    placement.columns[0].x = placement.columns[1].y = 4;
    placement.columns[3].z = -5;
    auto masked = h.Load(root / "mask_checker.glb");
    auto moving = h.Load(root / "animated_caster.glb");
    for (auto model : {glass, mirrored, masked, moving})
      AppendWalls(walls, model, placement);
    [masked release];
    [moving release];
    Check(walls.empty(), "transparent, mirrored, masked or animated wall");
    AppendWalls(walls, lit, placement);
    Check(walls.size() == 1 && walls[0].points[0].z == -5, "missing transformed rigid wall");
    alloy3d::CameraData camera;
    camera.buildPerspective(.95f, 1.6f, .05f, 400);
    camera.buildModelView({0, 0, 0}, {0, 0, -1}, {0, 1, 0});
    SceneryDepth depth;
    depth.begin(camera);
    depth.add(walls[0]);
    Check(depth.finish() && depth.hidden({{-.5f, -.5f, -12}, {.5f, .5f, -10}}),
          "opaque face winding or position");
  }
  std::array<Exterior, 4> inputs{{
      {opaque, {-.5f, 0, .75f}, 0},
      {opaque, {.5f, 0, .75f}, 0},
      {glass, {-.125f, 0, .25f}, 0},
      {glass, {.125f, 0, .5f}, 0},
  }};
  auto                    incompatible = inputs;
  incompatible.back().model            = mirrored;
  Check(!BuildBlock(incompatible), "partial block accepted a mirrored node");
  incompatible.back().model = lit;
  auto mixed                = BuildBlock(incompatible);
  Check(mixed && mixed.get().parts.count == 3, "merged incompatible materials");
  auto grouped = BuildBlock(inputs);
  Check(grouped && grouped.get().parts.count == 3 && grouped.get().parts[0].indexCount == 12 &&
            grouped.get().parts[1].alphaMode == 2 && grouped.get().parts[2].alphaMode == 2,
        "expected one opaque group and two sortable glass parts");
  alloy3d::Bounds3D bounds;
  Check([grouped.get() getBounds:&bounds] && bounds.min.x == -1 && bounds.max.x == 1 &&
            bounds.min.z == .25f && bounds.max.z == .75f,
        "incorrect block bounds");
  alloy3d::CameraData camera;
  auto                submit = [&](MetalModel *model, simd_float3 position)
  { [h.draw drawModel:model position:position rotation:{} scale:{1, 1, 1} color:{1, 1, 1, 1}]; };
  auto reference = h.Run(camera,
                         [&]
                         {
                           for (auto &input : inputs)
                             submit(input.model, input.position);
                         });
  Check([h.draw modelDrawCallCount] == 4 && reference[128 * 256 + 128] != reference[0],
        "missing reference surfaces");
  [opaque release];
  [lit release];
  [glass release];
  [mirrored release];
  mixed.reset();
  auto result = h.Run(camera, [&] { submit(grouped.get(), {}); });
  Check([h.draw modelDrawCallCount] == 3 && result == reference, "incorrect block image");
}

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      Check(argc == 3, "expected shaders and material fixtures");
      auto device = MTLCreateSystemDefaultDevice();
      if (!device)
        return 77;
      {
        Harness h(device, argv[1]);
        Test(h, argv[2]);
      }
      [device release];
      return 0;
    }
    catch (const std::exception &error)
    {
      std::fprintf(stderr, "%s\n", error.what());
      return 1;
    }
  }
}
