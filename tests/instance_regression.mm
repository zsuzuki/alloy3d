#include "render_harness.h"

static void Individual(Draw3D *draw, MetalModel *model, std::span<const Instance> instances)
{
  for (const auto &i : instances)
    [draw drawModel:model position:i.position rotation:i.rotation scale:i.scale color:i.color];
}
static void Visible(const Pixels &pixels)
{
  Check(std::count_if(pixels.begin(), pixels.end(), [](auto p) { return (p & 0xffffff) != 0; }) >
            20,
        "reference has no visible geometry");
}

static void TestNormals(Harness &h, const std::filesystem::path &root)
{
  // Analytic normal from transformed surface tangents, independent of inverse transpose code.
  auto matrix         = matrix_identity_float4x4;
  matrix.columns[0].x = 2;
  matrix.columns[1].y = .5;
  matrix.columns[2].z = -1.5;
  auto u = simd_make_float3(1, -1, 0), v = simd_make_float3(1, 1, -2);
  auto normal      = simd_normalize(simd_cross(u, v));
  auto transformed = simd_normalize(simd_mul(alloy3d::metal::NormalMatrix(matrix), normal));
  auto tu          = simd_mul(matrix, simd_make_float4(u, 0)).xyz;
  auto tv          = simd_mul(matrix, simd_make_float4(v, 0)).xyz;
  Check(std::fabs(simd_dot(transformed, tu)) < 1e-5 && std::fabs(simd_dot(transformed, tv)) < 1e-5,
        "normal not perpendicular after nonuniform scale");
  matrix.columns[2].z = 0;
  auto degenerate     = simd_mul(alloy3d::metal::NormalMatrix(matrix), normal);
  Check(simd_length_squared(degenerate) == 0, "singular transform must have finite zero normal");

  const auto light = simd_normalize(simd_make_float3(1, .3, .1));
  [h.draw setLightDirection:-light ambient:.15 diffuse:.7];
  for (const char *name : {"normals.glb", "skinned_normals.glb"})
  {
    auto model = h.Load(root / name);
    for (float sign : {1.f, -1.f})
    {
      Instance i;
      i.scale             = {sign * .8f, .6f, .5f};
      i.position.z        = .3;
      auto expectedNormal = simd_normalize(
          simd_make_float3(1 / (sign * .8f * .8f), 1 / (.6f * 1.2f), 1 / (.5f * .6f)));
      int expected =
          std::lround(255 * (.15f + .7f * std::max(0.f, simd_dot(expectedNormal, light))));
      for (int view = 0; view < 2; ++view)
      {
        alloy3d::CameraData camera;
        if (view)
          camera.buildModelView({.6f, .2f, 2.f}, {0, 0, .4f}, {0, 1, 0});
        if (view)
          camera.buildPerspective(.9f, 1, .1f, 10);
        auto pixels = h.Run(camera, [&] { Individual(h.draw, model, {&i, 1}); });
        Visible(pixels);
        for (auto pixel : pixels)
          if (pixel & 0xffffff)
            for (int channel = 0; channel < 3; ++channel)
              Check(std::abs(int((pixel >> (8 * channel)) & 255) - expected) <= 2,
                    "GPU normal/light-space result differs from analytic intensity");
        auto batch = h.Run(camera, [&] { [h.draw drawModelInstances:model instances:{&i, 1}]; });
        Check(pixels == batch, "single-instance normal path differs");
      }
    }
    [model release];
  }
}

static std::vector<Instance> Placements(int count)
{
  std::vector<Instance> result(count);
  int                   columns = static_cast<int>(std::ceil(std::sqrt(count)));
  for (int n = 0; n < count; ++n)
  {
    auto &i      = result[n];
    float step   = 1.8f / columns;
    i.position   = {-.9f + (n % columns + .5f) * step, -.9f + (n / columns + .5f) * step, .25f};
    i.scale      = {step, step * .8f, step};
    i.rotation.z = (n % 3) * .15f;
    i.color      = {.4f + .1f * (n % 5), .6f, .9f, 1};
  }
  return result;
}

static void TestInstances(Harness &h, const std::filesystem::path &root)
{
  alloy3d::CameraData camera;
  [h.draw setLightDirection:{0, 0, -1} ambient:1 diffuse:0];
  for (const char *name :
       {"normals.glb", "opaque_parts.glb", "transparent_parts.glb", "textured_parts.glb"})
  {
    auto model     = h.Load(root / name);
    auto list      = Placements(9);
    auto reference = h.Run(camera, [&] { Individual(h.draw, model, list); });
    Visible(reference);
    const auto calls = [h.draw modelDrawCallCount];
    auto       batch = h.Run(camera, [&] { [h.draw drawModelInstances:model instances:list]; });
    Check(reference == batch, "instanced pixels differ from individual draws");
    bool transparent = std::strcmp(name, "transparent_parts.glb") == 0;
    Check([h.draw modelDrawCallCount] == (transparent ? calls : model.parts.count),
          "draw calls were not batched/fallback correctly");
    // Overlap placements, use alpha, mix scalar and two batch requests, then mutate input.
    list.resize(3);
    for (int n = 0; n < 3; ++n)
    {
      list[n].position = {n * .08f, 0, .3f - n * .03f};
      list[n].scale    = {1, 1, 1};
      list[n].color.w  = .5;
    }
    reference = h.Run(camera, [&] { Individual(h.draw, model, list); });
    batch     = h.Run(camera,
                      [&]
                      {
                    [h.draw drawModelInstances:model instances:std::span(list).first(1)];
                    Individual(h.draw, model, std::span(list).subspan(1, 1));
                    [h.draw drawModelInstances:model instances:std::span(list).last(1)];
                    for (auto &i : list)
                      i.position.x = 50;
                      });
    Check(reference == batch, "mixed submissions/input lifetime changed draw order");
    [model release];
  }
  // Compare interleaved state changes with isolated passes. The placements
  // occupy disjoint cells, so their union must be identical in a single pass.
  auto plain      = h.Load(root / "normals.glb");
  auto textured   = h.Load(root / "textured_parts.glb");
  auto cells      = Placements(9);
  auto submitCell = [&](size_t i)
  {
    auto model = i == 3 || i == 6 ? textured : plain;
    auto p     = cells[i];
    p.scale *= .5f;
    if (i == 4 || i == 5)
      p.scale.x *= -1;
    if (i == 1 || i == 5)
      p.coverage = {0, .5f};
    if (i % 3 == 1)
    {
      [h.draw setModelCoverage:p.coverage];
      Individual(h.draw, model, {&p, 1});
      [h.draw setModelCoverage:(simd_float2{0, 1})];
    }
    else
      [h.draw drawModelInstances:model instances:{&p, 1}];
  };
  Pixels isolated;
  for (size_t i = 0; i < cells.size(); ++i)
  {
    auto cell = h.Run(camera, [&] { submitCell(i); });
    Visible(cell);
    isolated.resize(cell.size());
    for (size_t j = 0; j < cell.size(); ++j)
      if (cell[j])
      {
        Check(!isolated[j], "state test placements overlap");
        isolated[j] = cell[j];
      }
  }
  auto combined = h.Run(camera,
                        [&]
                        {
                          for (size_t i = 0; i < cells.size(); ++i)
                            submitCell(i);
                        });
  Check(isolated == combined, "bindings leaked between consecutive draws");
  [plain release];
  auto texturedCopy = [textured newInstance];
  Check(textured.parts[0].texture != nil &&
            textured.parts[0].texture == texturedCopy.parts[0].texture,
        "textured clone did not share a real texture");
  [textured release];
  auto texturedPixels = h.Run(camera, [&] { Individual(h.draw, texturedCopy, Placements(4)); });
  Visible(texturedPixels);
  auto retainedPixels = h.Run(camera,
                              [&]
                              {
                                auto pending = [texturedCopy newInstance];
                                [h.draw drawModelInstances:pending instances:Placements(4)];
                                [pending release]; // Only the queued request owns this model now.
                              });
  Check(texturedPixels == retainedPixels, "queued request did not retain its model");
  [texturedCopy release];
  auto model = h.Load(root / "normals.glb");
  auto empty = h.Run(camera, [&] { [h.draw drawModelInstances:model instances:{}]; });
  Check([h.draw modelDrawCallCount] == 0 &&
            std::all_of(empty.begin(), empty.end(), [](auto p) { return (p & 0xffffff) == 0; }),
        "empty batch drew geometry");
  [h.draw drawModelInstances:model instances:Placements(10)];
  [h.draw discardFrame];
  h.Run(camera, [] {});
  Check([h.draw modelDrawCallCount] == 0, "discarded instances remained queued");

  // Three distinct pages in flight, growth, release, and regrowth. Encode all before commit.
  std::array<Pixels, 3> expected;
  for (int phase = 0; phase < 3; ++phase)
  {
    for (int slot = 0; slot < 3; ++slot)
    {
      h.Begin(slot);
      auto list = Placements(phase == 1 ? 9 : 10000);
      for (auto &i : list)
        i.color = {.3f + .2f * slot, .7f, .9f, 1};
      [h.draw drawModelInstances:model instances:list];
      if (slot == 0 && phase == 0)
        [h.draw releaseUnusedMemory]; // queued CPU data stays valid
      h.Encode(slot, camera);
      Check([h.draw modelDrawCallCount] == 1, "large batch did not use one draw call");
    }
    for (auto command : h.commands)
      [command commit];
    for (int slot = 0; slot < 3; ++slot)
    {
      auto pixels = h.Read(slot);
      Visible(pixels);
      if (phase == 0)
        expected[slot] = pixels;
      if (phase == 2)
        Check(expected[slot] == pixels, "regrown instance page changed pixels");
    }
    auto bytes = [h.draw memoryStats].instanceBufferBytes;
    if (phase == 0)
    {
      Check(bytes > 1000000, "instance buffers did not grow");
      [h.draw releaseUnusedMemory];
    }
    if (phase == 1)
      Check(bytes < 200000 && ![h.draw memoryStats].releasePending,
            "instance pages did not shrink");
  }
  Check(expected[0] != expected[1] && expected[1] != expected[2], "frame data was overwritten");
  [model release];
}

// Small reference batches never use the large-placement history. Place the same
// three objects on either side of a block boundary and in the short final block.
static void TestInstanceReuse(Harness &h, const std::filesystem::path &root)
{
  auto                  multi  = h.Load(root / "opaque_parts.glb");
  auto                  single = h.Load(root / "normals.glb");
  constexpr size_t      count  = 4097;
  std::vector<Instance> items(count);
  for (auto &p : items)
    p.position.x = 20;
  auto sample  = Placements(4);
  items[63]    = sample[0];
  items[64]    = sample[1];
  items.back() = sample[2];
  [h.draw setFrustumCulling:true];
  alloy3d::CameraData camera;
  auto                reference = [&](MetalModel *model)
  {
    std::array<Instance, 3> small{items[63], items[64], items.back()};
    return h.Run(camera, [&] { [h.draw drawModelInstances:model instances:small]; });
  };
  const auto original   = reference(multi);
  const auto deferred   = reference(single);
  items[64].color       = {1, .1f, .2f, 1};
  const auto tinted     = reference(multi);
  items.back().coverage = {0, .4f};
  const auto masked     = reference(multi);
  items[63].position.x  = 20;
  const auto moved      = reference(multi);
  camera.buildModelView({.12f, 0, 0}, {.12f, 0, -1}, {0, 1, 0});
  const auto panned = reference(multi);
  Check(original != tinted && tinted != masked && masked != moved && moved != panned,
        "instance history reference lacks contrast");

  camera       = alloy3d::CameraData{};
  items[63]    = sample[0];
  items[64]    = sample[1];
  items.back() = sample[2];
  auto verify  = [&](MetalModel *model, const Pixels &expected, size_t world, size_t base)
  {
    const auto pixels = h.Run(camera, [&] { [h.draw drawModelInstances:model instances:items]; });
    Check(expected == pixels, "stale instance data");
    const auto reuse = [h.draw instanceReuse];
    Check(reuse.worldTransforms == world && reuse.baseUniforms == base,
          "unexpected transform or page reuse");
  };
  for (int i = 0; i < 4; ++i)
    verify(multi, original, i ? count : 0, i >= 3 ? count : 0);
  // Compaction in a deferred frame overwrites only the current page's prefix.
  verify(single, deferred, count, 0);
  verify(multi, original, count, count);
  verify(multi, original, count, count);
  verify(multi, original, count, 0);
  items[64].color = {1, .1f, .2f, 1};
  for (int i = 0; i < 3; ++i)
    verify(multi, tinted, i ? count : count - 64, count - 64);
  items.back().coverage = {0, .4f};
  verify(multi, masked, count - 1, count - 1);
  items[63].position.x = 20;
  verify(multi, moved, count - 64, count - 65);
  camera.buildModelView({.12f, 0, 0}, {.12f, 0, -1}, {0, 1, 0});
  for (int i = 0; i < 4; ++i)
    verify(multi, panned, count, i >= 3 ? count : 0);
  [h.draw discardFrame];
  verify(multi, panned, 0, 0);
  [h.draw releaseUnusedMemory];
  for (int i = 0; i < 3; ++i)
    verify(multi, panned, 0, 0);
  [h.draw setFrustumCulling:false];
  [multi release];
  [single release];
}

static void TestWorldInstances(Harness &h, const std::filesystem::path &root)
{
  auto model = h.Load(root / "opaque_parts.glb");
  [h.draw setFrustumCulling:true];
  auto small = Placements(4);
  // Two groups: camera changes select different IDs without changing the array.
  for (size_t i = 2; i < small.size(); ++i)
    small[i].position.x += 5;
  std::vector<Instance> items(4099);
  for (auto &item : items)
    item.position.x = 20;
  const size_t positions[] = {0, 4098, 65, 2048};
  for (size_t i = 0; i < small.size(); ++i)
    items[positions[i]] = small[i];
  auto camera = [](int group)
  {
    alloy3d::CameraData c;
    const float         x = group ? 5.f : 0.f;
    c.buildModelView({x, 0, 0}, {x, 0, -1}, {0, 1, 0});
    return c;
  };
  std::array<Pixels, 2> reference;
  for (int i = 0; i < 2; ++i)
  {
    auto view    = camera(i);
    reference[i] = h.Run(view, [&] { [h.draw drawModelInstances:model instances:small]; });
    Visible(reference[i]);
  }
  Check(reference[0] != reference[1], "world reference lacks contrast");
  Check([h.draw setWorldInstanceLibrary:h.library indirect:true], "world instance pipeline");
  auto submit = [&]
  {
    [h.draw drawModelInstances:model instances:std::span(items).first(128)];
    [h.draw drawModelInstances:model instances:std::span(items).subspan(128)];
  };
  for (int frame = 0; frame < 12; ++frame)
  {
    const auto slot = frame % 3;
    if (frame >= 3)
      Check(h.Read(slot) == reference[(frame - 3) % 2], "world page overwritten or stale ID");
    h.Begin(slot);
    auto view = camera(frame % 2);
    submit();
    h.Encode(slot, view);
    [h.commands[slot] commit];
    const auto reuse = [h.draw instanceReuse];
    Check(reuse.worldSpace && reuse.visibleIDs == 4 && reuse.indirectDraws == 4 &&
              reuse.baseUniforms == (frame < 3 ? 0 : items.size()),
          "world prefix not reused");
  }
  for (int frame = 9; frame < 12; ++frame)
    Check(h.Read(frame % 3) == reference[frame % 2], "world frame tail");

  Check([h.draw enableGPUInstanceCulling:h.library], "compute pipeline unavailable");
  // Revisit each page with different visible IDs and empty commands. Verify
  // both the full image and every GPU-produced ID/count before reusing a slot.
  size_t pages[3]{};
  auto   check = [&](unsigned frame)
  {
    const auto slot   = frame % 3;
    const auto pixels = h.Read(slot);
    const bool empty  = frame % 4 == 2;
    Check([h.draw verifyInstanceCulling:pages[slot]] == (empty ? 0 : 4),
          "GPU count did not track camera");
    if (empty)
      Check(std::all_of(pixels.begin(), pixels.end(), [](auto p) { return !(p & 0xffffff); }),
            "stale indirect count after empty selection");
    else
      Check(pixels == reference[frame % 2], "GPU placement image changed");
  };
  for (unsigned frame = 0; frame < 12; ++frame)
  {
    const auto slot = frame % 3;
    if (frame >= 3)
      check(frame - 3);
    h.Begin(slot);
    auto c = camera(frame % 2);
    if (frame % 4 == 2)
      c.buildModelView({10, 0, 0}, {10, 0, -1}, {0, 1, 0});
    submit();
    h.Encode(slot, c);
    [h.commands[slot] commit];
    const auto reuse = [h.draw instanceReuse];
    Check(reuse.gpuCulling && reuse.indirectDraws == 4, "missing GPU culling draws");
    pages[slot] = reuse.cullingPage;
  }
  for (unsigned frame = 9; frame < 12; ++frame)
    check(frame);

  // Dropping the color encoder must not let the next frame overwrite
  // buffers referenced by a submitted compute prepass.
  h.Begin(0);
  auto discarded = camera(0);
  submit();
  h.commands[0] = [[h.queue commandBuffer] retain];
  [h.draw encodeInstanceCulling:h.commands[0] camera:discarded];
  const auto before = [h.draw instanceReuse];
  [h.draw discardFrame];
  [h.commands[0] commit];
  h.Begin(1);
  auto next = camera(1);
  submit();
  h.Encode(1, next);
  [h.commands[1] commit];
  Check(before.gpuCulling && [h.draw instanceReuse].cullingPage != before.cullingPage,
        "discarded compute pass reused its page");
  Check(h.Read(1) == reference[1] && [h.draw verifyInstanceCulling:before.cullingPage] == 4,
        "discarded compute pass corrupted the next frame");

  // Keep the view constant across a layout change on the same page.
  auto view = camera(1);
  for (int pass = 0; pass < 2; ++pass)
  {
    [h.draw setFrustumCulling:pass != 0];
    for (int frame = 0; frame < 3; ++frame)
    {
      Check(h.Run(view, submit) == reference[1], "wrong layout on page reuse");
      const auto reuse = [h.draw instanceReuse];
      Check(reuse.worldSpace == (pass != 0) && !reuse.baseUniforms, "stale layout bit");
    }
  }
  items[65].scale.x *= -1;
  h.Run(view, submit);
  Check(![h.draw instanceReuse].worldSpace, "mixed parity used world pipeline");
  items[65].scale.x *= -1;
  items[65].coverage = {0, .5f};
  h.Run(view, submit);
  Check(![h.draw instanceReuse].worldSpace, "partial coverage used solid shader");
  items[65].coverage = {0, 1};
  for (auto &item : items)
    item.scale.x = -item.scale.x;
  // A hidden request still occupies the input prefix, but generates no jobs.
  // Exercise mirrored placements, contact at the right plane and reverse Z.
  items[0].rotation   = {};
  items[0].position.x = 1 + model.parts[0].renderBounds.max.x * -items[0].scale.x;
  items[4098]         = items[0];
  items[4098].position.x += .01f;
  auto reversed = camera(0);
  reversed.buildModelView({0, 0, 4}, {0, 0, 0}, {0, 1, 0});
  reversed.buildOrthographic(2, 1, .1f, 10, alloy3d::DepthMode::Reversed);
  auto submitWithHidden = [&]
  {
    [h.draw setModelVisibility:(alloy3d::ModelVisibility3D{false, false})];
    [h.draw drawModelInstances:model instances:std::span(items).first(32)];
    [h.draw setModelVisibility:{.occluded = true}];
    [h.draw drawModelInstances:model instances:std::span(items).first(32)];
    [h.draw setModelVisibility:alloy3d::ModelVisibility3D{}];
    submit();
  };
  const auto expectedVisible = h.Run(reversed, submit);
  const auto withHidden      = h.Run(reversed, submitWithHidden);
  const auto stats           = [h.draw instanceReuse];
  Check(withHidden == expectedVisible && stats.gpuCulling && stats.indirectDraws == 4 &&
            [h.draw verifyInstanceCulling:stats.cullingPage] > 0,
        "missing boundary contact or displaced indirect draw");
  // One visible tree at the end of a second batch. Compare exact equality,
  // both adjacent floats, a tilted tree and fallback without culling.
  auto                  low = h.Load(root / "normals.glb");
  std::vector<Instance> trees(4099);
  for (auto &tree : trees)
    tree.position.x = 20;
  trees.back().position = {};
  alloy3d::Bounds3D bounds;
  Check([model getBounds:&bounds], "missing detailed bounds");
  const float threshold = (bounds.max.y - bounds.min.y) * .5f;
  auto        render    = [&](float size, bool detailed, bool paired)
  {
    const auto pixels = h.Run(reversed,
                              [&]
                              {
                                [h.draw drawModelInstances:model
                                                 instances:std::span(trees).first(128)];
                                [h.draw drawModelInstances:model
                                                 instances:std::span(trees).subspan(128)
                                                   treeLow:low
                                                 threshold:size];
                              });
    const auto state  = [h.draw instanceReuse];
    Check(state.gpuCulling && state.indirectDraws == (paired ? 5 : 4) &&
              [h.draw verifyInstanceCulling:state.cullingPage] == (detailed ? 2 : 1),
          "incorrect tree threshold, fallback or batch offset");
    return pixels;
  };
  auto detailed = render(threshold, true, true);
  Check(render(std::nextafter(threshold, 0.f), true, true) == detailed, "unstable near tree");
  Check(render(std::nextafter(threshold, INFINITY), false, true) != detailed, "missing low tree");
  trees.back().rotation.x = .1f;
  render(threshold * 2, true, false);
  trees.back().rotation.x = 0;
  [h.draw setFrustumCulling:false];
  Check(h.Run(reversed,
              [&]
              {
                [h.draw drawModelInstances:model
                                 instances:trees
                                   treeLow:low
                                 threshold:threshold * 2];
              }) == detailed &&
            ![h.draw instanceReuse].worldSpace,
        "tree fallback did not use high only");
  [low release];
  [h.draw releaseUnusedMemory];
  for (int frame = 0; frame < 3; ++frame)
    h.Run(view, [] {});
  Check(![h.draw memoryStats].instanceBufferBytes, "world pages not released");
  [h.draw setWorldInstanceLibrary:nil indirect:false];
  [h.draw setFrustumCulling:false];
  [model release];
}

static std::vector<simd_float4x4> Pose(MetalModel *model)
{
  std::vector<simd_float4x4> result([model rigCount]);
  for (NSUInteger i = 0; i < result.size(); ++i)
    Check([model rigTransformAtIndex:i transform:&result[i]], "rig missing");
  return result;
}
static bool SamePose(const std::vector<simd_float4x4> &a, const std::vector<simd_float4x4> &b)
{
  return a.size() == b.size() &&
         std::memcmp(a.data(), b.data(), a.size() * sizeof(simd_float4x4)) == 0;
}
static void TestSharing(Harness &h, const std::filesystem::path &rig)
{
  auto source = h.Load(rig);
  [source setAnimationBlendFrom:0 timeA:.7 to:1 timeB:1.3 weight:.4];
  auto saved = Pose(source);
  auto a     = [source newInstance];
  auto b     = [a newInstance];
  Check([a sharesAssetWith:source] && [b sharesAssetWith:source], "asset metadata was copied");
  Check(SamePose(Pose(a), saved) && SamePose(Pose(b), saved),
        "clone did not preserve blended pose");
  for (NSUInteger part = 0; part < source.parts.count; ++part)
  {
    auto p = source.parts[part], q = a.parts[part];
    Check(p != q && p.vertexBuffer == q.vertexBuffer && p.indexBuffer == q.indexBuffer &&
              p.texture == q.texture,
          "geometry/texture resources were not shared");
    for (int page = 0; page < 3; ++page)
    {
      (void)[p resourceFootprints];
      auto x = [p jointMatrixBufferForPage:page], y = [q jointMatrixBufferForPage:page];
      const auto resources = [p resourceFootprints];
      Check(std::any_of(resources.begin(), resources.end(), [&](const auto &r) {
              return r.identity == (void *)x && !r.texture && r.bytes == x.allocatedSize;
            }), "resource accounting retained an old joint buffer");
      Check(x != y && x.length == y.length && std::memcmp(x.contents, y.contents, x.length) == 0,
            "clone joint pages were shared or initial pose changed");
    }
  }
  [a setAnimationIndex:0];
  [a setAnimationTime:1];
  Check(!SamePose(Pose(a), saved) && SamePose(Pose(source), saved) && SamePose(Pose(b), saved),
        "independent animation changed another instance");
  [source release];
  [a release];
  Check(SamePose(Pose(b), saved), "source destruction invalidated clone");
  alloy3d::CameraData camera;
  Instance            i;
  i.scale       = {.8, .8, .8};
  i.position.z  = .5;
  auto original = h.Run(camera, [&] { Individual(h.draw, b, {&i, 1}); });
  Visible(original);
  [b setAnimationIndex:1];
  [b setAnimationTime:2];
  auto updated = h.Run(camera, [&] { [h.draw drawModelInstances:b instances:{&i, 1}]; });
  Check(original != updated, "surviving clone cannot animate/render");
  [b release];
}

static void TestOpaqueBatching(Harness &h, const std::filesystem::path &root)
{
  alloy3d::CameraData camera;
  auto                model = h.Load(root / "normals.glb");
  auto                other = [model newInstance];
  auto                list  = Placements(9);
  list[2].scale.x *= -1;
  list[3].coverage = {0, .5f};
  auto one         = [&](MetalModel *m, size_t i)
  {
    const auto &p = list[i];
    [h.draw setModelCoverage:p.coverage];
    Individual(h.draw, m, {&p, 1});
    [h.draw setModelCoverage:(simd_float2{0, 1})];
  };
  auto all = [&]
  {
    for (size_t i = 0; i < list.size(); ++i)
      one(model, i);
  };
  auto compare = [&](auto submit, size_t before, size_t after)
  {
    auto reference = h.Run(camera, submit);
    Visible(reference);
    Check([h.draw modelDrawCallCount] == before, "unexpected individual draw count");
    [h.draw setOpaqueBatching:true];
    auto result = h.Run(camera, submit);
    [h.draw setOpaqueBatching:false];
    Check(reference == result, "automatic batching changed pixels");
    Check([h.draw modelDrawCallCount] == after, "incorrect automatic batch boundaries");
  };
  compare(all, 9, 1);
  [h.draw setFrustumCulling:true];
  list.back().position.x += 10;
  compare(all, 8, 1);
  list.back().position.x -= 10;
  [h.draw setFrustumCulling:false];
  // A shared mesh is not a shared pose. Do not join across a different model,
  // a sampling change, an explicit instance list or a faded placement.
  compare(
      [&]
      {
        one(model, 0);
        one(model, 1);
        one(other, 2);
        one(model, 3);
        [h.draw setModelTextureSampling:{8}];
        one(model, 4);
        one(model, 5);
        [h.draw setModelTextureSampling:{1}];
        [h.draw drawModelInstances:model instances:{&list[6], 1}];
        one(model, 7);
        list[8].color.w = .5f;
        one(model, 8);
      },
      9,
      7);
  list[8].color.w = 1;
  // Equal-depth overlap is sensitive to reordering.
  list[1].position = list[0].position;
  list[1].rotation = list[0].rotation;
  compare(all, 9, 1);
  for (auto name : {"opaque_parts.glb", "transparent_parts.glb"})
  {
    auto parts = h.Load(root / name);
    compare([&] { Individual(h.draw, parts, list); }, 18, 18);
    [parts release];
  }
  [h.draw setOpaqueBatching:true];
  auto mixed = h.Run(camera,
                     [&]
                     {
                       one(model, 0);
                       one(model, 1);
                       [h.draw setOpaqueBatching:false];
                       one(model, 2);
                       [h.draw setOpaqueBatching:true];
                       one(model, 3);
                       one(model, 4);
                     });
  Visible(mixed);
  Check([h.draw modelDrawCallCount] == 3, "batching changed earlier submissions");
  [h.draw setOpaqueBatching:false];
  [other release];
  [model release];
}

static void Benchmark(Harness &h, const std::filesystem::path &root)
{
  auto                model = h.Load(root / "normals.glb");
  alloy3d::CameraData camera;
  for (int count : {1000, 10000})
  {
    auto list = Placements(count);
    for (std::string_view mode : {"individual", "automatic", "instanced"})
    {
      [h.draw setOpaqueBatching:mode == "automatic"];
      std::vector<double> submit, encode, gpu;
      for (int run = 0; run < 60; ++run)
      {
        @autoreleasepool
        {
          h.Run(camera,
                [&]
                {
                  if (mode == "instanced")
                    [h.draw drawModelInstances:model instances:list];
                  else
                    Individual(h.draw, model, list);
                });
          if (run >= 10)
          {
            submit.push_back(h.submitMs);
            encode.push_back(h.encodeMs);
            gpu.push_back(h.gpuMs);
          }
        }
      }
      Check([h.draw modelDrawCallCount] == (mode == "individual" ? count : 1),
            "incorrect benchmark draw count");
      auto median = [](auto v)
      {
        std::sort(v.begin(), v.end());
        return v[v.size() / 2];
      };
      std::printf("%s count=%d calls=%lu submit_ms=%.4f encode_ms=%.4f gpu_ms=%.4f\n",
                  mode.data(),
                  count,
                  (unsigned long)[h.draw modelDrawCallCount],
                  median(submit),
                  median(encode),
                  median(gpu));
    }
  }
  [model release];
}

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    if (argc < 4)
      return 2;
    try
    {
      auto device = MTLCreateSystemDefaultDevice();
      if (!device)
        return 77;
      {
        Harness h(device, argv[1]);
        TestNormals(h, argv[2]);
        TestInstances(h, argv[2]);
        TestInstanceReuse(h, argv[2]);
        TestWorldInstances(h, argv[2]);
        TestOpaqueBatching(h, argv[2]);
        TestSharing(h, argv[3]);
        if (argc > 4 && std::strcmp(argv[4], "--benchmark") == 0)
          Benchmark(h, argv[2]);
        std::puts("PASS: analytic normals, camera-independent lighting, instancing/order, 3 "
                  "pages/shrink/regrow, shared resources and independent animation");
      }
      [device release];
    }
    catch (const std::exception &e)
    {
      std::fprintf(stderr, "FAIL: %s\n", e.what());
      return 1;
    }
  }
}
