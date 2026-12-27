#include "render_harness.h"
#include "block_hlod.h"
#include "occluding_walls.h"

static void TestPositionIndices(Harness &h, ModelPart *material)
{
  // The two faces share diagonal AC, but neither the colors nor the normals
  // along AC can be interpolated from a single vertex.
  std::array<RigidVertex3D, 6> vertices{{
      {{-.75f, -.75f, 0}},
      {{.75f, -.75f, 0}},
      {{.75f, .75f, 0}},
      {{-.75f, -.75f, 0}},
      {{.75f, .75f, 0}},
      {{-.75f, .75f, 0}},
  }};
  for (size_t i = 0; i < vertices.size(); ++i)
  {
    auto &v     = vertices[i];
    v.color     = i < 3 ? float16x4_t{1, 0, 0, 1} : float16x4_t{0, 1, 0, 1};
    v.normal[1] = i < 3 ? 0 : .6f;
    v.normal[2] = i < 3 ? 1 : .8f;
  }
  const uint16_t indices[]{0, 1, 2, 3, 4, 5};
  auto           make = [&]
  {
    alloy3d::metal::StaticMesh mesh{material, vertices, indices};
    return [[MetalModel newStaticModel:std::span(&mesh, 1)] autorelease];
  };
  auto model = make();
  auto part  = model.parts.firstObject;
  Check(part && !part.positionIndices, "position sharing must be explicit");
  alloy3d::CameraData camera;
  auto                submit = [&]
  {
    [h.draw drawModel:model position:{0, 0, .5f} rotation:{} scale:{1, 1, 1} color:{.8f, 1, 1, 1}];
  };
  const auto reference = h.Run(camera, submit);
  Check(reference[160 * 256 + 160] != reference[96 * 256 + 96], "missing face colors");
  auto resources = [part resourceFootprints].size();
  Check([part preparePositionIndicesLike:nil] && [part resourceFootprints].size() == resources + 1,
        "missing optional indices in resource accounting");
  const uint16_t expected[]{0, 1, 2, 0, 2, 5};
  Check(!std::memcmp(expected, part.positionIndices.contents, sizeof(expected)) &&
            !std::memcmp(indices, part.indexBuffer.contents, sizeof(indices)),
        "position sharing changed primitive order or source indices");
  auto copy = make().parts.firstObject;
  Check([copy preparePositionIndicesLike:part] && copy.positionIndices == part.positionIndices,
        "identical remap was duplicated");
  vertices[4].position[0] += .001f;
  Check(![make().parts.firstObject preparePositionIndicesLike:part], "remap crossed a seam");
  vertices[4].position[0] = .75f;
  vertices[4].color       = vertices[1].color;
  Check(![make().parts.firstObject preparePositionIndicesLike:part], "interpolated color lost");
  vertices[4].color     = vertices[3].color;
  vertices[4].normal[1] = 0;
  Check(![make().parts.firstObject preparePositionIndicesLike:part], "interpolated normal lost");
  Check([h.draw setSharedPositionLibrary:h.library], "missing shared position pipeline");
  Check(h.Run(camera, submit) == reference && [h.draw sharedPositionDrawCallCount] == 1,
        "face attributes changed");
  // Equal images alone cannot tell whether the draw used the remap. Collapse
  // just the second triangle of this fixture between completed GPU passes.
  auto remap         = static_cast<uint16_t *>(part.positionIndices.contents);
  remap[5]           = remap[4];
  const auto oneFace = h.Run(camera, submit);
  remap[5]           = expected[5];
  Check(oneFace[160 * 256 + 160] == reference[160 * 256 + 160] &&
            oneFace[96 * 256 + 96] != reference[96 * 256 + 96],
        "direct draw ignored the remapped index buffer");
  [h.draw setModelWind:(alloy3d::ModelWind3D{.1f, 1})];
  h.Run(camera, submit);
  Check(![h.draw sharedPositionDrawCallCount], "wind used rigid face data");
  [h.draw setModelWind:alloy3d::ModelWind3D{}];
  [h.draw setModelCoverage:{0, .5f}];
  h.Run(camera, submit);
  Check(![h.draw sharedPositionDrawCallCount], "dithered geometry used opaque pipeline");
  [h.draw setModelCoverage:{0, 1}];
  std::array<Instance, 2> instances{{{{.1f, 0, .5f}}, {{-.1f, 0, .5f}}}};
  h.Run(camera, [&] { [h.draw drawModelInstances:model instances:instances]; });
  Check(![h.draw sharedPositionDrawCallCount] && [h.draw modelDrawCallCount],
        "instances used scalar face data");
  std::string diagnostics;
  auto        custom = [h.draw
      createModelShader:"float3 alloy3dShade(ModelSurface s,float4 p){return abs(s.normal);}"
            diagnostics:diagnostics];
  Check(bool(custom), diagnostics.c_str());
  [h.draw setModelShader:custom parameters:{}];
  h.Run(camera, submit);
  Check(![h.draw sharedPositionDrawCallCount] && [h.draw modelDrawCallCount],
        "custom surface lost its attributes");
  [h.draw setModelShader:nullptr parameters:{}];
  Check([h.draw setSharedPositionLibrary:nil] && h.Run(camera, submit) == reference &&
            ![h.draw sharedPositionDrawCallCount],
        "position sharing did not revert to the standard pipeline");
}

// No external town assets. Exercise the same packed vertex, material and
// transparent sorting paths on small fixtures with exactly representable offsets.
static void Test(Harness &h, const std::filesystem::path &root)
{
  using namespace river_town;
  auto                    opaque   = h.Load(root / "unlit.glb");
  auto                    lit      = h.Load(root / "single_sided.glb");
  auto                    glass    = h.Load(root / "blend_blue.glb");
  auto                    mirrored = h.Load(root / "mirrored_node.glb");
  TestPositionIndices(h, lit.parts.firstObject);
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
