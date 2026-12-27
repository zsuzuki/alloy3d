#pragma once
#include <alloy3d/application.h>
#include <alloy3d/lod.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <numbers>
#include <stdexcept>
#include <vector>

namespace foliage
{
using namespace alloy3d;
using Path = std::filesystem::path;
struct Stats
{
  std::array<int, 4> trees{};
  int                instances = 0, fading = 0;
};

// The walk-through and the offscreen replay share the same placements and draw sequence.
template <class Model> class Grove
{
  struct Branch
  {
    uint32_t      type;
    ModelInstance placement;
  };
  struct Tree
  {
    simd_float3         center;
    float               radius;
    Model               mid, far;
    std::vector<Branch> placements;
  };
  std::vector<Model>                      branches;
  Model                                   crown;
  std::vector<Tree>                       trees;
  std::vector<std::vector<ModelInstance>> batches, transitions;

public:
  template <class Loader>
  unsigned load(const Path &root, Loader loadModel, bool separateTransitions = true)
  {
    std::ifstream in(root / "trees.bin", std::ios::binary);
    in.exceptions(std::ios::badbit | std::ios::failbit);
    // Same little-endian record layout for individual shoots and five-shoot forks.
    std::array<uint32_t, 4> header;
    in.read(reinterpret_cast<char *>(header.data()), sizeof(header));
    if (header != std::array<uint32_t, 4>{0x31565247, 32, 28, 270} &&
        header != std::array<uint32_t, 4>{0x32565247, 16, 28, 54})
      throw std::runtime_error("bad quarter vegetation header");
    auto load = [&](const char *name, unsigned i)
    { return loadModel(root / (name + std::to_string(i) + ".glb")); };
    for (unsigned i = 0; i < header[1]; ++i)
      branches.push_back(load("branch", i));
    batches.resize(branches.size());
    if (separateTransitions && header[0] == 0x32565247) // Only the GRV2 five-shoot pack.
      transitions.resize(branches.size());
    crown = loadModel(root / "crown.glb");
    for (unsigned i = 0; i < header[2]; ++i)
    {
      auto       &t = trees.emplace_back();
      simd_float4 sphere;
      in.read(reinterpret_cast<char *>(&sphere), sizeof(sphere));
      if (!simd_all(simd_abs(sphere) < 1000) || sphere.w <= 0)
        throw std::runtime_error("invalid crown bounds");
      t.center = sphere.xyz;
      t.radius = sphere.w;
      t.mid    = load("mid", i);
      t.far    = load("far", i);
      t.placements.resize(header[3]);
      for (auto &s : t.placements)
      {
        float v[11];
        in.read(reinterpret_cast<char *>(&s.type), sizeof(s.type));
        in.read(reinterpret_cast<char *>(v), sizeof(v));
        if (s.type >= branches.size() || v[6] <= 0 || v[7] <= 0 ||
            !std::all_of(std::begin(v), std::end(v), [](float x) { return std::abs(x) < 1000; }))
          throw std::runtime_error("invalid branch placement");
        s.placement = {
            {v[0], v[1], v[2]}, {v[3], v[4], v[5]}, {v[6], v[6], v[7]}, {v[8], v[9], v[10], 1}};
      }
    }
    if (in.peek() != std::char_traits<char>::eof())
      throw std::runtime_error("unexpected placement data");
    return header[3];
  }

  template <class Context> Stats draw(Context &ctx, const CameraData &camera)
  {
    Stats                 stats;
    constexpr simd_float3 zero{}, one{1, 1, 1};
    // Constant world-space casters keep offscreen shadows and permit directional cache reuse.
    ctx.SetModelVisibility3D({false, true});
    for (auto &t : trees)
      ctx.DrawModel3D(t.mid, zero, zero, one);
    ctx.SetModelVisibility3D({true, false});
    for (auto &batch : batches)
      batch.clear();
    for (auto &batch : transitions)
      batch.clear();
    const float row = 1.f / trees.size();
    for (size_t i = 0; i < trees.size(); ++i)
    {
      const auto &t   = trees[i];
      auto        eye = camera.getEyePosition() - t.center;
      // Evaluate the projected diameter at radial distance. Turning the camera should not
      // put every tree behind the eye in the highest LOD (the river still reflects them).
      float distance = simd_length(eye);
      float size =
          t.radius * std::abs(camera.getProjectionMatrix().columns[1].y) / std::max(.01f, distance);
      constexpr std::array<float, 3> thresholds = {.64f, .28f, .102f};
      // No upright billboards for top-down views.
      if (std::abs(eye.y) > .68f * distance)
        size = std::max(size, .12f);
      auto lod    = SelectLod3D(size, thresholds, .11f);
      auto submit = [&](size_t level, simd_float2 interval)
      {
        if (interval.x >= interval.y)
          return;
        ++stats.trees[level];
        if (level == 0)
        {
          // One partial instance disables the solid shader for its entire batch.
          const bool fading = interval.x > 0 || interval.y < 1;
          stats.fading += int(fading);
          auto &group = fading && !transitions.empty() ? transitions : batches;
          for (auto &s : t.placements)
          {
            auto &p    = group[s.type].emplace_back(s.placement);
            p.coverage = interval;
            ++stats.instances;
          }
          return;
        }
        ctx.SetModelCoverage3D(interval);
        if (level < 3)
          ctx.DrawModel3D(level == 1 ? t.mid : t.far, zero, zero, one);
        else
        {
          float yaw  = std::atan2(eye.x, eye.z);
          int   tile = (int(std::round(yaw * 4 / std::numbers::pi_v<float>)) + 8) % 8;
          ctx.SetModelTextureTransform3D({{.125f, row}, {tile * .125f, i * row}});
          ctx.DrawModel3D(crown, t.center, simd_float3{0, yaw, 0}, one * t.radius);
          ctx.SetModelTextureTransform3D({});
        }
      };
      float split = 1 - lod.farWeight;
      submit(lod.nearLevel, simd_float2{0, split});
      if (lod.farWeight > 0)
        submit(lod.farLevel, simd_float2{split, 1});
    }
    ctx.SetModelCoverage3D({0, 1});
    auto submitBatches = [&](const auto &group)
    {
      for (size_t i = 0; i < group.size(); ++i)
        if (!group[i].empty())
          ctx.DrawModelInstances3D(branches[i], group[i]);
    };
    submitBatches(batches);
    submitBatches(transitions);
    ctx.SetModelVisibility3D({});
    return stats;
  }
};
} // namespace foliage
