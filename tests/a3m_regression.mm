#include "a3m.h"
#include "vertex_cache.h"
#include "render_harness.h"
#include <zlib.h>
#include <algorithm>
#include <future>
#include <fstream>

namespace fs = std::filesystem;
using namespace alloy3d::a3m;

struct Scratch
{
  fs::path path = fs::temp_directory_path() / [NSUUID UUID].UUIDString.UTF8String;
  Scratch() { fs::create_directory(path); }
  ~Scratch()
  {
    std::error_code ec;
    fs::remove_all(path, ec);
  }
};

static void TestOrder(const fs::path &src, const fs::path &dir)
{
  auto dst = dir / "order.a3m";
  Check(Convert(src, dst, {.optimizeVertexCache = true}), "cache order conversion");
  Document original(src, false), cooked(dst);
  Check(original.get() && cooked.get(), "cache order data missing");
  auto faces = [](const std::vector<uint32_t> &indices)
  {
    std::vector<std::array<uint32_t, 3>> result;
    for (size_t i = 0; i < indices.size(); i += 3)
      result.push_back({indices[i], indices[i + 1], indices[i + 2]});
    std::sort(result.begin(), result.end());
    return result;
  };
  for (size_t m = 0; m < 2; ++m)
    for (size_t i = 0; i < (m ? 1 : 3); ++i)
    {
      Geometry a, b;
      Check(original.geometry(original.get()->meshes[m].primitives[i], nullptr, a) &&
                cooked.geometry(cooked.get()->meshes[m].primitives[i], nullptr, b),
            "order primitive missing");
      Check(a.first == b.first && a.vertices.size() == b.vertices.size(), "vertex range changed");
      for (size_t j = 0; j < a.vertices.size(); ++j)
        Check(simd_equal(a.vertices[j].position, b.vertices[j].position) &&
                  simd_equal(a.vertices[j].normal, b.vertices[j].normal),
              "reordering changed positions or generated normals");
      if (m || i)
        Check(a.indices == b.indices, "reordered masked, blended or morphed primitive");
      else
      {
        Check(faces(a.indices) == faces(b.indices), "changed triangle corners or multiplicity");
        Check(VertexMisses(b.indices, b.vertices.size(), 16) <
                  VertexMisses(a.indices, a.vertices.size(), 16),
              "failed to improve grid locality");
        auto repeat = a.indices;
        Check(OptimizeVertexCache(repeat, a.vertices.size()) && repeat == b.indices,
              "non-deterministic cache order");
        // A 24-wide strip misses at 16 but reuses the entire row at 64.
        // Do not accept a 16-entry improvement that sacrifices that reuse.
        std::vector<uint32_t> narrow;
        for (uint32_t y = 0; y < 23; ++y)
          for (uint32_t x = 0; x < 23; ++x)
          {
            const auto j = y * 24 + x;
            narrow.insert(narrow.end(), {j, j + 1, j + 24, j + 24, j + 1, j + 25});
          }
        const auto saved = narrow;
        Check(!OptimizeVertexCache(narrow, 24 * 24) && narrow == saved,
              "regressed larger cache locality");
      }
    }
}

static void TestFetch(const fs::path &src, const fs::path &dir)
{
  for (bool reorder : {false, true})
  {
    auto baseline = dir / "order-only.a3m", optimized = dir / "fetch.a3m";
    Check(
        Convert(src, baseline, {.optimizeVertexCache = reorder}) &&
            Convert(src, optimized, {.optimizeVertexCache = reorder, .optimizeVertexFetch = true}),
        "fetch conversion failed");
    Document before(baseline), after(optimized);
    Check(before.get() && after.get(), "missing fetch records");
    for (size_t m = 0; m < 2; ++m)
      for (size_t i = 0; i < (m ? 1 : 3); ++i)
      {
        Geometry a, b;
        Check(before.geometry(before.get()->meshes[m].primitives[i], nullptr, a) &&
                  after.geometry(after.get()->meshes[m].primitives[i], nullptr, b),
              "missing fetch primitive");
        Check(a.first == b.first && a.indices.size() == b.indices.size() &&
                  a.vertices.size() == b.vertices.size(),
              "unexpected fetch range");
        if (m || i)
          Check(a.indices == b.indices, "fetch remapped mask, blend or morph");
        else
        {
          Check(a.indices != b.indices, "fixture did not exercise remapping");
          std::vector<uint32_t> remap(a.vertices.size(), UINT32_MAX);
          uint32_t              next = 0;
          for (size_t j = 0; j < a.indices.size(); ++j)
          {
            auto &mapped = remap[a.indices[j]];
            if (mapped == UINT32_MAX)
              mapped = next++;
            Check(mapped == b.indices[j], "vertices not stored in first-use order");
          }
        }
        for (size_t j = 0; j < a.indices.size(); ++j)
        {
          const auto &x = a.vertices[a.indices[j]], &y = b.vertices[b.indices[j]];
          Check(simd_equal(x.position, y.position) && simd_equal(x.normal, y.normal),
                "changed triangle sequence, corner or generated normal");
        }
      }
  }
}

static void TestFiles(const fs::path &root, const fs::path &dir)
{
  const auto src = dir / "source.glb", dst = dir / "test.a3m", cache = dir / "cache";
  fs::copy_file(root / "rendering/textured_parts.glb", src);
  Check(!Convert(src, src), "source overwrite");
  Check(Convert(src, dst), "conversion");
  Check(!Convert(root / "animation/elbow.gltf", dst), "unexpected glTF conversion");
  fs::remove(src);
  Check(Document(dst).get(), "standalone A3M");
  auto  bytes = [NSData dataWithContentsOfFile:@(dst.c_str())];
  auto  bad   = [NSMutableData dataWithData:bytes];
  auto *ptr   = static_cast<uint8_t *>(bad.mutableBytes);
  ptr[4]++;
  [bad writeToFile:@(dst.c_str()) atomically:YES];
  Check(!Document(dst).get(), "version accepted");
  ptr[4]--;
  ptr[bad.length - 1] ^= 1;
  [bad writeToFile:@(dst.c_str()) atomically:YES];
  Check(!Document(dst).get(), "checksum ignored");
  // Keep the checksum valid: this tests structural validation, not just the digest.
  uint32_t sceneSize;
  memcpy(&sceneSize, ptr + 8, 4);
  memset(ptr + 28 + sceneSize + 4, 0xff, 4);
  const auto size     = bad.length - 4;
  uint32_t   checksum = crc32(0, ptr, static_cast<uInt>(size));
  memcpy(ptr + size, &checksum, 4);
  [bad writeToFile:@(dst.c_str()) atomically:YES];
  Check(!Document(dst).get(), "oversized record accepted");
  fs::resize_file(dst, 10);
  Check(!Document(dst).get(), "truncated A3M");

  fs::copy_file(root / "rendering/textured_parts.glb", src);
  setenv("ALLOY3D_MODEL_CACHE_DIR", cache.c_str(), 1);
  Check(!Document(src).cached() && Document(src).cached(), "cold/warm path");
  const auto file = fs::directory_iterator(cache)->path();
  fs::resize_file(file, 3);
  Document rebuilt(src);
  Check(rebuilt.get() && !rebuilt.cached() && Document(src).cached(), "broken cache not rebuilt");
  const auto time = fs::last_write_time(src);
  fs::copy_file(root / "animation/rig_25.glb", src, fs::copy_options::overwrite_existing);
  fs::last_write_time(src, time);
  Check(!Document(src).cached() && Document(src).cached(), "stale cache");
  setenv("ALLOY3D_MODEL_CACHE_DIR", dst.c_str(), 1);
  Document blocked(src);
  Check(blocked.get() && !blocked.cached(), "cache failure blocked GLB");
  unsetenv("ALLOY3D_MODEL_CACHE_DIR");
}

static void TestPolicy(const fs::path &root, const fs::path &dir)
{
  auto cache = dir / "bounded", small = root / "rendering/textured_parts.glb",
       rig = root / "animation/rig_25.glb";
  setenv("ALLOY3D_MODEL_CACHE_DIR", cache.c_str(), 1);
  unsetenv("ALLOY3D_MODEL_CACHE_MIN_GEOMETRY_BYTES");
  unsetenv("ALLOY3D_MODEL_CACHE_MAX_BYTES");
  Check(Document(small).get() && !fs::exists(cache), "small GLB created a cache");
  setenv("ALLOY3D_MODEL_CACHE_MIN_GEOMETRY_BYTES", "0", 1);
  setenv("ALLOY3D_MODEL_CACHE_MAX_BYTES", "0", 1);
  Check(Document(rig).get() && !fs::exists(cache), "cache should be disabled");
  unsetenv("ALLOY3D_MODEL_CACHE_MAX_BYTES");
  Check(Document(rig).get(), "rig load");
  const auto entry = fs::directory_iterator(cache)->path();
  auto       held  = Document(rig);
  Check(held.cached(), "missing rig cache");
  setenv("ALLOY3D_MODEL_CACHE_MAX_BYTES", std::to_string(fs::file_size(entry)).c_str(), 1);
  const auto unrelated = cache / "v1-00000000000000000000000000000000.cache";
  std::ofstream(unrelated) << "leave this alone";
  Check(Document(small).get() && Document(small).cached() && !fs::exists(entry) &&
            fs::exists(unrelated),
        "budget eviction");
  Geometry    g;
  const auto &node = held.get()->meshes[0];
  Check(held.geometry(node.primitives[0], nullptr, g), "eviction invalidated mapped data");
  setenv("ALLOY3D_MODEL_CACHE_MAX_BYTES", "1", 1);
  Check(Document(rig).get() && !fs::exists(entry) && fs::exists(unrelated),
        "oversized cache saved");
  unsetenv("ALLOY3D_MODEL_CACHE_MAX_BYTES");
  std::vector<std::future<bool>> requests;
  for (int i = 0; i < 4; ++i)
    requests.push_back(std::async(std::launch::async,
                                  [&]
                                  {
                                    @autoreleasepool
                                    {
                                      return Document(rig).get() != nullptr;
                                    }
                                  }));
  for (auto &r : requests)
    Check(r.get(), "concurrent load");
  Check(Document(rig).cached(), "concurrent cache corrupt");
  unsetenv("ALLOY3D_MODEL_CACHE_DIR");
}

static void TestExternal(Harness &h, const fs::path &file, const fs::path &dir)
{
  const auto root = dir / "models", cache = dir / "external",
             glb = root / "chunks/detail/shared_external.glb", png = root / "maps/shared_0.png";
  const auto maps = file.parent_path().parent_path().parent_path() / "maps";
  fs::create_directories(glb.parent_path());
  fs::create_directories(png.parent_path());
  fs::copy_file(file, glb);
  fs::copy_file(maps / "shared_0.png", png);
  setenv("ALLOY3D_MODEL_CACHE_DIR", cache.c_str(), 1);
  auto a = h.Load(glb);
  Check(!a.geometryCacheHit && a.parts.firstObject.texture && !Convert(glb, dir / "external.a3m"),
        "external GLB setup");
  fs::remove(png);
  fs::copy_file(maps / "palette_1_16_rgb.png", png);
  auto b = h.Load(glb);
  Check(b.geometryCacheHit && b.parts.firstObject.texture &&
            a.parts.firstObject.texture != b.parts.firstObject.texture,
        "stale external texture");
  fs::remove(png);
  auto c = h.Load(glb);
  Check(c.geometryCacheHit && !c.parts.firstObject.texture, "missing external texture resurrected");
  [a release];
  [b release];
  [c release];
  unsetenv("ALLOY3D_MODEL_CACHE_DIR");
}

static void TestModel(Harness &h, const fs::path &src, const fs::path &dir, size_t indexWidth = 0)
{
  auto dst = dir / "scene.a3m", cache = dir / "render-cache";
  const bool share = src.filename() == "repeated.glb";
  if (share)
  {
    Check(Convert(src, dst), "default conversion failed");
    Document regular(dst);
    Geometry g;
    Check(regular.get() && regular.geometry(regular.get()->meshes[0].primitives[0], nullptr, g) &&
              g.vertices.size() == 15, "default conversion merged vertices");
  }
  Check(Convert(src, dst, {.shareVertices = share}), "model conversion failed");
  Document original(src, false), cooked(dst);
  Check(cooked.get() && original.get(), "scene data missing");
  // Tiny scenes may retain the original if rewriting the JSON would cost more.
  if (src.filename() != "textured_parts.glb")
    Check(cooked.get()->bin_size < original.get()->bin_size, "duplicate geometry retained");
  if (share)
  {
    Geometry base, morph;
    auto    *meshes = cooked.get()->meshes;
    Check(cooked.geometry(meshes[0].primitives[0], nullptr, base) &&
              cooked.geometry(meshes[1].primitives[0], nullptr, morph),
          "missing repeated geometry");
    Check(base.vertices.size() == 7 &&
              base.indices == std::vector<uint32_t>{0, 1, 2, 3, 1, 2, 4, 1, 2, 5, 1, 2, 6, 1, 2},
          "lost vertex seam or changed corner order");
    Check(morph.vertices.size() == 15, "morph correspondence lost");
    for (size_t i = 0; i < morph.indices.size(); ++i)
      Check(morph.indices[i] == i, "morph index remapped");
  }
  auto reference = h.Load(src);
  auto scene     = h.Load(dst);
  setenv("ALLOY3D_MODEL_CACHE_DIR", cache.c_str(), 1);
  auto cold = h.Load(src);
  Check(Document(src).cached(), "model loader did not populate cache");
  auto warm = h.Load(src);
  unsetenv("ALLOY3D_MODEL_CACHE_DIR");
  if (share)
  {
    Check(scene.parts[0].vertexBuffer.length == 7 * 56, "GPU did not use compact vertices");
    for (auto model : {reference, cold, warm})
      Check(model.parts[0].vertexBuffer.length == 15 * 56, "GLB/cache unexpectedly shared vertices");
  }
  alloy3d::CameraData camera;
  auto                render = [&](MetalModel *model, size_t width)
  {
    if ([model animationCount])
      [model setAnimationTime:.7f];
    if (width)
    {
      auto copy = [model newInstance];
      auto part = copy.parts.firstObject;
      Check(part.indexType == (width == 2 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32) &&
                part.indexBuffer.length == 3 * width, "wrong GPU index width");
      alloy3d::Bounds3D bounds;
      Check([copy getBounds:&bounds] && bounds.max.y == 1 && bounds.min.y == -1,
            "wrong relative index in CPU bounds");
      [copy release];
    }
    return h.Run(camera,
                 [&]
                 {
                   [h.draw drawModel:model
                            position:{0, 0, .5f}
                            rotation:{}
                               scale:{.8f, .8f, .8f}
                               color:{1, 1, 1, 1}];
                 });
  };
  auto pixels = render(reference, indexWidth);
  Check(std::any_of(pixels.begin(), pixels.end(), [](auto v) { return v != 0; }),
        "empty reference");
  if (indexWidth)
  {
    // Only three vertices are referenced across the 16/32-bit boundary.
    const auto packed = dir / "sparse-fetch.a3m";
    Check(Convert(src, packed, {.optimizeVertexFetch = true}), "sparse fetch conversion");
    auto compact = h.Load(packed);
    Check(compact.parts.firstObject.vertexBuffer.length == 3 * 40,
          "sparse fetch did not remove unreferenced vertices");
    Check(pixels == render(compact, 2), "sparse fetch changed pixels");
    [compact release];
  }
  for (auto model : {scene, cold, warm})
  {
    Check([model animationCount] == [reference animationCount] &&
              [model rigCount] == [reference rigCount],
          "animation metadata");
    Check(pixels == render(model, indexWidth), "render mismatch");
    for (NSUInteger i = 0; i < [reference rigCount]; ++i)
    {
      simd_float4x4 a, b;
      Check([model rigTransformAtIndex:i transform:&a] &&
                [reference rigTransformAtIndex:i transform:&b] && simd_equal(a, b),
            "rig mismatch");
    }
    [model release];
  }
  [reference release];
}

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    if (argc != 5)
      return 2;
    try
    {
      Scratch        scratch;
      const fs::path root(argv[2]);
      TestPolicy(root, scratch.path);
      TestFiles(root, scratch.path);
      TestOrder(fs::path(argv[4]) / "order.glb", scratch.path);
      TestFetch(fs::path(argv[4]) / "order.glb", scratch.path);
      const auto external = fs::path(argv[4]) / "external-buffer.glb";
      auto       skip     = scratch.path / "external-geometry";
      setenv("ALLOY3D_MODEL_CACHE_DIR", skip.c_str(), 1);
      Check(Document(external).get() && !fs::exists(skip), "external geometry cached");
      unsetenv("ALLOY3D_MODEL_CACHE_DIR");
      auto device = MTLCreateSystemDefaultDevice();
      if (!device)
        return 77;
      {
        Harness h(device, argv[1]);
        TestExternal(h, argv[3], scratch.path);
        TestModel(h, root / "rendering/textured_parts.glb", scratch.path);
        TestModel(h, root / "animation/rig_25.glb", scratch.path);
        TestModel(h, fs::path(argv[4]) / "shared-morph.glb", scratch.path);
        TestModel(h, fs::path(argv[4]) / "repeated.glb", scratch.path);
        TestModel(h, fs::path(argv[4]) / "index-65536.glb", scratch.path, 2);
        TestModel(h, fs::path(argv[4]) / "index-65537.glb", scratch.path, 4);
      }
      [device release];
    }
    catch (const std::exception &e)
    {
      fprintf(stderr, "%s\n", e.what());
      return 1;
    }
  }
}
