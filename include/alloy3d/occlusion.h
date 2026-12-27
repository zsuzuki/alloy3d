#pragma once
#include <alloy3d/camera.h>
#include <alloy3d/model_instance.h>
#include <cstddef>
#include <limits>
#include <vector>
#include <algorithm>
#include <array>
#include <cmath>

namespace alloy3d
{
// The two opaque triangles ABC, ACD share the exact diagonal AC. Nothing
// outside those triangles (in particular a model's AABB) may occlude a pixel.
struct OcclusionWall3D
{
  std::array<simd_float3, 4> points{};
  bool                       doubleSided = false;
};

// A reusable snapshot in model space. Keep it with the exact static model/LOD
// that supplied it. No model buffers, application context or paths are retained.
struct OcclusionWalls3D
{
  enum class Source
  {
    None,
    Authored,
    Extracted
  };
  Source                       source = Source::None;
  std::vector<OcclusionWall3D> faces;
};

struct OcclusionOptions3D
{
  // Counts after frustum culling, excluding the occluders. A steep upward
  // view (>= 60 degrees, world +Y) can still benefit with enough candidates.
  std::size_t minCandidates          = 8;
  std::size_t minCandidatesLookingUp = 48;
};

// Per-view CPU Hi-Z for static opaque occluders, independent of forward/reversed
// GPU depth. Use the camera that will actually draw the scene. No GPU readback.
class OcclusionCulling3D
{
  static constexpr int         W = 160, H = 100, Step = 4;
  static constexpr float       Margin = .125f; // Two pixels at 2560 x 1600.
  static constexpr simd_float2 Scale{W * .5f, H * .5f};

  std::array<float, W * H>                 fine_;
  std::array<float, W * H / (Step * Step)> coarse_;
  simd_float4x4                            clip_;
  float                                    near_, far_;
  bool                                     collecting_ = false, covered_ = false;

public:
  // Always call begin for the new view, even if the caller expects to skip.
  // A false result invalidates the previous view and costs no depth-map clear.
  // Without a count the caller explicitly requests a pass for this camera.
  bool begin(const CameraData  &camera,
             std::size_t        candidates = std::numeric_limits<std::size_t>::max(),
             OcclusionOptions3D options    = {})
  {
    collecting_ = covered_ = false;
    if (!candidates || candidates < options.minCandidates ||
        camera.getProjectionMode() != ProjectionMode::Perspective)
      return false;
    const auto view = camera.getModelViewMatrix();
    if (candidates < options.minCandidatesLookingUp && -view.columns[1].z >= .8660254f)
      return false;
    clip_       = simd_mul(camera.getProjectionMatrix(), view);
    near_       = camera.getNearPlane() + .05f;
    far_        = camera.getFarPlane();
    collecting_ = far_ > near_ + .05f;
    return collecting_;
  }

  // Only add opaque, fixed placements drawn in full in this view. The same
  // model-space data may be shared by many placements. Nothing is retained.
  void add(const OcclusionWalls3D &walls, const ModelInstance &placement = {});

  // One trusted opaque world-space quad, with front-facing CCW triangles.
  // Only cells completely inside one projected face are covered. Its farthest
  // corner overestimates depth at every sample, including shared MSAA edges.
  void add(const OcclusionWall3D &face)
  {
    if (!collecting_)
      return;
    std::array<simd_float2, 4> p;
    simd_float2                lo{W, H}, hi{0, 0};
    float                      z = 0;
    for (size_t i = 0; i < 4; ++i)
    {
      auto c = simd_mul(clip_, simd_make_float4(face.points[i], 1));
      if (!(c.w > near_ && c.w < far_ - .05f))
        return;
      p[i] = (c.xy / c.w + 1) * Scale;
      if (!std::isfinite(p[i].x) || !std::isfinite(p[i].y))
        return;
      lo = simd_min(lo, p[i]);
      hi = simd_max(hi, p[i]);
      z  = std::max(z, c.w);
    }
    lo = simd_max(lo + Margin, simd_float2{0, 0});
    hi = simd_min(hi - Margin, simd_float2{W, H});
    if (simd_any(hi - lo < 1))
      return;

    // Reject folds, degenerate projections and back faces.
    auto turn = [&](size_t i)
    {
      auto a = p[(i + 1) % 4] - p[i], b = p[(i + 2) % 4] - p[i];
      return a.x * b.y - a.y * b.x;
    };
    if (face.doubleSided && turn(0) < 0)
      std::reverse(p.begin(), p.end());
    for (size_t i = 0; i < 4; ++i)
      if (!(turn(i) > 0))
        return;

    // Intersect the four edge half-planes with a full row of cells. For
    // a sloping edge use the tighter of the two ends of each row.
    struct Edge
    {
      float slope, offset;
      bool  left;
    };
    std::array<Edge, 4> edges;
    int                 n = 0;
    for (size_t i = 0; i < 4; ++i)
    {
      auto a = p[i], d = p[(i + 1) % 4] - a;
      if (!d.y)
        continue; // Horizontal edges are covered by the y limits.
      const float slope = d.x / d.y;
      if (!std::isfinite(slope) || std::abs(slope) > 1.e8f)
        return;
      const float margin = Margin * (1 + std::abs(slope));
      const float inset  = d.y < 0 ? std::max(slope, 0.f) + margin : std::min(slope, 0.f) - margin;
      edges[n++]         = {slope, a.x - slope * a.y + inset, d.y < 0};
    }
    for (int y = int(std::ceil(lo.y)); y + 1 <= hi.y; ++y)
    {
      float left = lo.x, right = hi.x;
      for (int i = 0; i < n; ++i)
      {
        const auto &e = edges[i];
        const float x = e.slope * y + e.offset;
        if (e.left)
          left = std::max(left, x);
        else
          right = std::min(right, x);
      }
      const float first = std::ceil(left);
      if (first + 1 > right)
        continue;
      if (!covered_)
      {
        fine_.fill(far_);
        covered_ = true;
      }
      for (int x = int(first); x + 1 <= right; ++x)
      {
        float &value = fine_[y * W + x];
        value        = std::min(value, z + .05f);
      }
    }
  }

  // Returns true only if at least one cell was covered.
  bool finish()
  {
    if (!collecting_)
      return covered_;
    collecting_ = false;
    if (!covered_)
      return false;
    for (int y = 0; y < H; y += Step)
      for (int x = 0; x < W; x += Step)
      {
        float z = 0;
        for (int j = 0; j < Step; ++j)
          for (int i = 0; i < Step; ++i)
            z = std::max(z, fine_[(y + j) * W + x + i]);
        coarse_[(y / Step) * (W / Step) + x / Step] = z;
      }
    return true;
  }

  // False keeps the object visible, including before finish or after a skip.
  bool hidden(const Bounds3D &box) const
  {
    if (collecting_ || !covered_ || !box.isValid())
      return false;
    simd_float2 lo{1, 1}, hi{-1, -1};
    float       z = far_;
    for (int i = 0; i < 8; ++i)
    {
      const auto a = box.min, b = box.max;
      const auto c =
          simd_mul(clip_, simd_float4{i & 1 ? b.x : a.x, i & 2 ? b.y : a.y, i & 4 ? b.z : a.z, 1});
      if (!(c.w > near_) || !std::isfinite(c.w))
        return false;
      z            = std::min(z, c.w);
      const auto q = c.xy / c.w;
      if (!std::isfinite(q.x) || !std::isfinite(q.y))
        return false;
      lo = simd_min(lo, q);
      hi = simd_max(hi, q);
    }
    if (simd_any(lo > hi))
      return false;
    // Clip in floating point before converting even very large projections.
    lo            = simd_max(lo, simd_float2{-1, -1});
    hi            = simd_min(hi, simd_float2{1, 1});
    lo            = (lo + 1) * Scale - Margin;
    hi            = (hi + 1) * Scale + Margin;
    const int  x0 = std::max(0, int(lo.x)), x1 = std::min(W - 1, int(hi.x));
    const int  y0 = std::max(0, int(lo.y)), y1 = std::min(H - 1, int(hi.y));
    const auto covered = [&](const auto &depth, int step)
    {
      for (int y = y0 / step; y <= y1 / step; ++y)
        for (int x = x0 / step; x <= x1 / step; ++x)
          if (!(depth[y * (W / step) + x] < z))
            return false;
      return true;
    };
    return covered(coarse_, Step) || covered(fine_, 1);
  }
};
} // namespace alloy3d
