#include "render_harness.h"
#include "shader_def.h"

// The first vertex in the fixture is intentionally unused. Both targets are
// indexed from the original attribute stream, before the primitive is rebased.
static void Morphs(MetalModel *model)
{
  auto part = model.parts.firstObject;
  Check(!part.rigidVertexStride && part.vertexBuffer.length == 4 * sizeof(VertexDataModel3D),
        "invalid morph layout or unused vertices retained");
  auto near   = [](float a, float b) { return std::abs(a - b) < .0001f; };
  auto expect = [&](MetalModel *m, int page, float x, float z)
  {
    auto        p      = m.parts.firstObject;
    auto        buffer = [p vertexBufferForPage:page];
    const auto &v      = *static_cast<const VertexDataModel3D *>(buffer.contents);
    Check(near(v.position.x, -1 + .8f * x) && near(v.position.z, .4f * z), "morph position");
    Check(near(v.normal.x, .2f * x) && near(v.tangent.y, .4f * x) && v.tangent.w == 1,
          "morph normal/tangent");
    alloy3d::Bounds3D bounds;
    Check([m getBounds:&bounds] && near(bounds.min.x, v.position.x) &&
              near(bounds.max.z, v.position.z),
          "exact morph bounds");
    Check(p.renderBounds.min.x <= bounds.min.x && p.renderBounds.max.x >= bounds.max.x,
          "morph culling");
  };
  [model setAnimationIndex:0];
  [model setAnimationTime:0];
  auto       revision          = part.shadowRevision;
  const auto originalResources = [part resourceFootprints].size();
  Check([part vertexBufferForPage:0] == part.vertexBuffer, "zero pose buffer");
  [model setAnimationTime:1];
  expect(model, 0, .5f, -.5f);
  Check(revision != part.shadowRevision, "morph did not invalidate shadows");
  auto copy = [model newInstance];
  Check(copy.parts.firstObject.vertexBuffer == part.vertexBuffer, "base buffer was copied");
  [model setAnimationIndex:1];
  [model setAnimationTime:1];
  expect(model, 1, 1, .5f);
  expect(copy, 0, .5f, -.5f);
  [model setAnimationIndex:2];
  [model setAnimationTime:1];
  expect(model, 2, .75f, -.5f); // nonzero outgoing tangent, two-second interval
  Check([part resourceFootprints].size() == originalResources + 3,
        "resource accounting missed morph allocations");
  [model setAnimationBlendFrom:0 timeA:1 to:1 timeB:1 weight:.5f];
  expect(model, 0, .75f, 0);
  [model setAnimationIndex:3];
  expect(model, 1, .25f, -.5f); // channel omitted, node overrides mesh
  [model setAnimationIndex:0];
  [model setAnimationTime:0];
  expect(model, 2, 0, 0);
  [copy release];
}

static void Street(Harness &h, MetalModel *panel)
{
  alloy3d::CameraData camera;
  camera.buildPerspective(.9f, 1, .01f, 50);
  camera.buildModelView({0, 1.5f, 4}, {0, .45f, 0}, {0, 1, 0});
  [h.draw setLightDirection:{0, -1, -1} ambient:1 diffuse:0];
  std::string diagnostics;
  auto shader = [h.draw createModelShader:"float3 alloy3dShade(ModelSurface s,float4 p) {"
                                          "return s.worldNormal.y > .9 ? float3(.02) : p.rgb; }"
                              diagnostics:diagnostics];
  Check(bool(shader), diagnostics.c_str());
  std::array<alloy3d::ModelMaterialStyle3D, 1> styles;
  styles[0]  = {"Panel", shader, {1, .04f, .02f, 1}, {}};
  auto group = [h.draw createModelShaderSet:styles fallback:nullptr];
  Check(bool(group), "shader set creation");
  Check(![h.draw createModelShaderSet:styles fallback:group], "nested shader set accepted");
  std::array<Instance, 2> poles;
  poles[0].position = {-.85f, 1, 0};
  poles[1].position = {.8f, 1, 0};
  poles[0].scale    = {.32f, .95f, 1};
  poles[1].scale    = {-.38f, .95f, 1};
  float far         = 0;
  bool  occluded    = false;
  using Timings     = alloy3d::metal::PassTimings;
  auto render       = [&](float    gain,
                          bool     reflect,
                          bool     ground,
                          bool     cull,
                          auto     surface,
                          Timings *timings = nullptr)
  {
    return h.Run(
        camera,
        [&]
        {
          Check([h.draw setModelShader:surface parameters:{0, 0, 0, 0}], "set shader");
          [h.draw setFrustumCulling:cull];
          [h.draw setPlanarReflection:{gain, 0, .5f, 0, 0, far}];
          [h.draw setModelVisibility:{true, false, false, ground, false}];
          [h.draw drawModel:panel
                   position:{0, 0, 0}
                   rotation:{-1.57079633f, 0, 0}
                      scale:{6, 6, 6}
                      color:{1, 1, 1, 1}];
          [h.draw setModelVisibility:{true, false, false, false, reflect, occluded}];
          [h.draw drawModelInstances:panel instances:poles];
        },
        timings);
  };
  auto dry = render(0, true, true, false, group);
  Check([h.draw memoryStats].planarReflectionBytes == 0, "disabled target allocated");
  auto    wet = render(1, true, true, false, group);
  Timings timings(h.device);
  Check(wet == render(1, true, true, false, group, &timings), "pass timing changed reflection");
  const auto active = timings.resolve();
  for (auto pass : {Timings::Reflection, Timings::Scene, Timings::Composite})
    Check(std::string_view(active[pass].status) != "unused", "missing render pass sample");
  Check(dry == render(0, true, true, false, group, &timings), "pass timing changed dry street");
  Check(std::string_view(timings.resolve()[Timings::Reflection].status) == "unused",
        "stale reflection sample");
  size_t added = 0, changedAbove = 0;
  for (size_t i = 0; i < wet.size(); ++i)
  {
    added += ((wet[i] >> 16) & 255) > ((dry[i] >> 16) & 255) + 8;
    if (i < wet.size() / 2)
      changedAbove += wet[i] != dry[i];
  }
  Check(added > 50 && changedAbove == 0, "reflections outside the receiving floor or absent");
  Check(wet == render(1, true, true, true, group), "reflection frustum culling changed pixels");
  Check(dry == render(1, false, true, true, group), "excluded model reflected");
  Check(dry == render(1, true, false, true, group), "unmarked surface reflected");
  occluded     = true;
  auto noPoles = render(0, true, true, true, group);
  Check(noPoles != dry && noPoles == render(1, false, true, true, group) &&
            noPoles != render(1, true, true, true, group),
        "main-view occlusion must preserve planar reflections");
  occluded = false;
  far = 2;
  Check(dry == render(1, true, true, true, group), "reflected far plane leaked into main view");
  camera.buildPerspective(.9f, 1, .01f, 50, alloy3d::DepthMode::Reversed);
  Check(dry == render(1, true, true, true, group), "reversed mirror far clipping");
  far = 0;
  Check(wet == render(1, true, true, true, group), "reversed reflection changed pixels");
  camera.buildPerspective(.9f, 1, .01f, 50);
  styles[0].outline = {.01f, .04f, .09f, 1};
  auto outline      = [h.draw createModelShaderSet:styles fallback:nullptr];
  render(0, true, true, true, outline);
  Check([h.draw modelDrawCallCount] == 4, "missing outline draw");
  for (int i = 0; i < 3; ++i)
    Check(dry == render(0, true, true, true, group), "stale target or shader set mutation");
  Check([h.draw memoryStats].planarReflectionBytes == 0, "disabled reflection targets retained");
}

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      Check(argc == 3, "usage: rain_regression shaders.metallib rain_street.gltf");
      auto device = MTLCreateSystemDefaultDevice();
      if (!device)
        return 77;
      for (auto samples : {1u, 2u, 4u})
      {
        if (![device supportsTextureSampleCount:samples])
          continue;
        Harness h(device, argv[1], 192, samples, true);
        auto    panel = h.Load(argv[2]);
        Morphs(panel);
        Street(h, panel);
        [panel release];
      }
      return 0;
    }
    catch (const std::exception &e)
    {
      std::fprintf(stderr, "%s\n", e.what());
      return 1;
    }
  }
}
