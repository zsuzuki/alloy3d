#pragma once
#import <Metal/Metal.h>
#include "shader_def.h"
#include <alloy3d/lighting.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <span>
#include <stdexcept>
#include <vector>

namespace alloy3d::metal
{
// Fade only during upload. Ranking by authored intensity keeps the grid stable
// while the camera moves through the fade band.
inline float LightWeight(const PunctualUniforms &light, simd_float3 eye,
                         const ModelLighting3D &settings)
{
  if (settings.lightCullDistance == 0 || light.position.w <= 0)
    return 1;
  float gap       = simd_distance(eye, light.position.xyz) - 1.f / light.position.w;
  float remaining = settings.lightCullDistance - gap;
  if (remaining <= 0)
    return 0;
  if (remaining >= settings.lightFadeWidth)
    return 1;
  float t = remaining / settings.lightFadeWidth;
  return t * t * (3 - 2 * t);
}

inline void CullLights(std::vector<PunctualUniforms> &lights, std::vector<float> &weights,
                       simd_float3 eye, const ModelLighting3D &settings, LightStats3D &stats)
{
  // Keep indices stable for streaming slots. Beyond the GPU limit, compact
  // after culling so distant submissions cannot displace local lights.
  const bool compact = lights.size() > MaxGridLights3D;
  weights.clear();
  size_t count    = 0;
  stats.submitted = 0;
  for (const auto &light : lights)
  {
    bool  active = simd_any(light.color.xyz > 0.f);
    float weight = active ? LightWeight(light, eye, settings) : 0;
    if (weight == 0)
    {
      stats.distanceCulledLights += active;
      if (!compact)
      {
        lights[count++] = {};
        weights.push_back(0);
      }
      continue;
    }
    if (count == MaxGridLights3D)
    {
      ++stats.dropped;
      continue;
    }
    stats.fadingLights += weight < 1;
    ++stats.submitted;
    lights[count++] = light;
    weights.push_back(weight);
  }
  // Empty trailing slots need neither a GPU record nor a view transform.
  while (count && weights[count - 1] == 0)
    --count;
  weights.resize(count);
  lights.resize(count);
}

// The zeroth list contains only global directions and applies outside the local grid.
// The other lists are indexed by world position, independent of camera and mesh order.
class LightGrid
{
  using Light                      = PunctualUniforms;
  static constexpr size_t MaxCells = 131072;
  LightGridUniforms       layout_{};
  std::vector<Light>      previous_;
  std::vector<uint16_t>   lists_;
  std::vector<uint8_t>    saturated_;
  std::vector<uint8_t>    selected_;
  id<MTLBuffer>           buffer_        = nil;
  float                   requestedSize_ = 0;
  size_t                  peak_ = 0, clipped_ = 0;

  static bool same(const Light &a, const Light &b)
  {
    return simd_all(a.position == b.position) && simd_all(a.color == b.color) &&
           simd_all(a.direction == b.direction);
  }

  // Bound both the dense table and the work of binning unusually large light volumes.
  bool fit(std::span<const Light> lights, const ModelLighting3D &settings)
  {
    simd_float3 lo = simd_make_float3(INFINITY), hi = -lo;
    double      volume = 0;
    for (const auto &l : lights)
      if (l.position.w > 0)
      {
        float r = 1.f / l.position.w;
        lo      = simd_min(lo, l.position.xyz - r);
        hi      = simd_max(hi, l.position.xyz + r);
        volume += double(r) * r * r * 8;
      }
    if (lo.x > hi.x)
      lo = hi = simd_make_float3(0);
    float       step = settings.cellSize;
    simd_float3 origin, dim;
    for (;;)
    {
      origin = __builtin_elementwise_floor(lo / step) * step;
      dim    = simd_max(simd_make_float3(1), __builtin_elementwise_ceil((hi - origin) / step));
      if (double(dim.x) * dim.y * dim.z <= MaxCells && volume <= 4.e6 * step * step * step)
        break;
      step *= 2;
      if (!std::isfinite(step))
        throw std::invalid_argument("Unrepresentable lighting bounds");
    }
    auto d = layout_.dimensions;
    if (buffer_ && requestedSize_ == settings.cellSize && d.w == settings.lightsPerCell + 1 &&
        layout_.origin.w == 1.f / step && simd_all(lo >= layout_.origin.xyz) &&
        simd_all(hi <= layout_.origin.xyz + simd_float3{float(d.x), float(d.y), float(d.z)} * step))
      return false;
    requestedSize_     = settings.cellSize;
    layout_.origin     = simd_make_float4(origin, 1.f / step);
    layout_.dimensions = {
        unsigned(dim.x), unsigned(dim.y), unsigned(dim.z), settings.lightsPerCell + 1};
    return true;
  }

  // When the window moves, keep rows at the same world coordinates. A row
  // references submission indices, so any changed index must still mark both
  // its old and new footprints after copying the overlap.
  void relocate(const LightGridUniforms &old, std::vector<uint8_t> &dirty)
  {
    const auto d = layout_.dimensions, prev = old.dimensions;
    auto       priorLists      = std::move(lists_);
    auto       priorSaturation = std::move(saturated_);
    lists_.assign(dirty.size() * d.w, 0);
    saturated_.assign(dirty.size(), 0);
    if (!buffer_ || prev.w != d.w || old.origin.w != layout_.origin.w || priorLists.empty())
      return;
    auto offset = (layout_.origin.xyz - old.origin.xyz) * layout_.origin.w;
    if (!simd_all(simd_abs(offset) < float(MaxCells)))
      return;
    simd_int3 delta = {
        int(std::round(offset.x)), int(std::round(offset.y)), int(std::round(offset.z))};
    // Only reuse exact alignments. Fractional cell sizes can introduce drift.
    if (!simd_all(simd_make_float3(delta.x, delta.y, delta.z) == offset))
      return;
    const int x0    = std::max(0, -delta.x);
    const int width = std::min(int(d.x), int(prev.x) - delta.x) - x0;
    if (width <= 0)
      return;
    for (int z = std::max(0, -delta.z); z < std::min(int(d.z), int(prev.z) - delta.z); ++z)
      for (int y = std::max(0, -delta.y); y < std::min(int(d.y), int(prev.y) - delta.y); ++y)
      {
        size_t src = 1 + x0 + delta.x + prev.x * (y + delta.y + prev.y * (z + delta.z));
        size_t dst = 1 + x0 + d.x * (y + d.y * z);
        std::copy_n(priorLists.data() + src * d.w, width * d.w, lists_.data() + dst * d.w);
        std::copy_n(priorSaturation.data() + src, width, saturated_.data() + dst);
        std::fill_n(dirty.data() + dst, width, 0);
      }
  }

  template <class F> void visit(const Light &light, F callback) const
  {
    if (light.position.w <= 0)
      return;
    auto  d  = layout_.dimensions;
    auto  p  = (light.position.xyz - layout_.origin.xyz) * layout_.origin.w;
    float r  = layout_.origin.w / light.position.w;
    auto  lo = simd_max(__builtin_elementwise_floor(p - r), simd_make_float3(0));
    auto  hi = simd_min(__builtin_elementwise_floor(p + r),
                        simd_float3{float(d.x - 1), float(d.y - 1), float(d.z - 1)});
    if (!simd_all(lo <= hi))
      return;
    for (int z = int(lo.z); z <= hi.z; ++z)
      for (int y = int(lo.y); y <= hi.y; ++y)
        for (int x = int(lo.x); x <= hi.x; ++x)
          callback(1 + x + d.x * (y + d.y * z));
  }

  void update(id<MTLDevice> device, std::span<const Light> lights, const ModelLighting3D &settings,
              LightStats3D &stats)
  {
    const auto           old   = layout_;
    bool                 reset = fit(lights, settings);
    const auto           d     = layout_.dimensions;
    const size_t         cells = 1 + d.x * d.y * d.z;
    std::vector<uint8_t> dirty(cells, reset);
    if (reset)
      relocate(old, dirty);
    auto mark = [&](const Light &l)
    {
      if (l.position.w < 0)
        std::fill(dirty.begin(), dirty.end(), 1);
      else
        visit(l, [&](size_t i) { dirty[i] = 1; });
    };
    if (buffer_)
      for (size_t i = 0; i < std::max(lights.size(), previous_.size()); ++i)
      {
        if (i < lights.size() && i < previous_.size() && same(lights[i], previous_[i]))
          continue;
        if (i < previous_.size())
          mark(previous_[i]);
        if (i < lights.size())
          mark(lights[i]);
      }

    // Only re-rank affected cells. Binning by sphere AABB avoids a cells x lights scan.
    // Store candidate spans back-to-back, avoiding an allocation per cell.
    std::vector<uint32_t> ends(cells + 1, 0);
    std::vector<uint16_t> globals, locals;
    for (size_t i = 0; i < lights.size(); ++i)
    {
      if (!simd_any(lights[i].color.xyz > 0.f))
        continue;
      if (lights[i].position.w < 0)
        globals.push_back(i);
      else
      {
        locals.push_back(i);
        visit(lights[i], [&](size_t id) { ends[id + 1] += dirty[id]; });
      }
    }
    for (size_t i = 1; i < ends.size(); ++i)
      ends[i] += ends[i - 1];
    std::vector<uint16_t> bins(ends.back());
    for (auto i : locals)
      visit(lights[i],
            [&](size_t id)
            {
              if (dirty[id])
                bins[ends[id]++] = i;
            });
    const auto luminance = [&](uint16_t i)
    { return simd_dot(lights[i].color.xyz, simd_float3{.2126f, .7152f, .0722f}); };
    std::sort(globals.begin(),
              globals.end(),
              [&](auto a, auto b)
              { return luminance(a) == luminance(b) ? a < b : luminance(a) > luminance(b); });
    const size_t                            reserve = std::min<size_t>(globals.size(), d.w - 1);
    std::vector<std::pair<float, uint16_t>> scores;
    const float                             size = 1.f / layout_.origin.w;
    for (size_t id = 0; id < cells; ++id)
    {
      if (!dirty[id])
        continue;
      if (id)
        ++stats.updatedCells;
      scores.clear();
      if (id && ends[id] > ends[id - 1])
      {
        unsigned k = id - 1;
        auto     center =
            layout_.origin.xyz +
            (simd_float3{float(k % d.x), float(k / d.x % d.y), float(k / (d.x * d.y))} + .5f) *
                size;
        for (size_t j = ends[id - 1]; j < ends[id]; ++j)
        {
          auto        i     = bins[j];
          const auto &l     = lights[i];
          auto        delta = l.position.xyz - center;
          float       near2 =
              simd_length_squared(simd_max(simd_abs(delta) - .5f * size, simd_make_float3(0)));
          float q = near2 * l.position.w * l.position.w;
          if (q >= 1)
            continue;
          float score =
              luminance(i) * (1 - q * q) / (.25f + .7f * near2 + .3f * simd_length_squared(delta));
          scores.emplace_back(-score, i);
        }
      }
      const auto count = std::min<size_t>(d.w - 1 - reserve, scores.size());
      std::partial_sort(scores.begin(), scores.begin() + count, scores.end());
      auto *out = lists_.data() + id * d.w;
      out[0]    = reserve + count;
      std::copy_n(globals.begin(), reserve, out + 1);
      for (size_t k = 0; k < count; ++k)
        out[1 + reserve + k] = scores[k].second;
      saturated_[id] = globals.size() + scores.size() > d.w - 1;
    }
    peak_ = clipped_ = 0;
    selected_.assign(lights.size(), 0);
    for (size_t i = 0; i < cells; ++i)
    {
      auto *row = lists_.data() + i * d.w;
      peak_     = std::max<size_t>(peak_, row[0]);
      if (i)
        clipped_ += saturated_[i];
      for (unsigned j = 1; j <= row[0]; ++j)
        selected_[row[j]] = 1;
    }
    // A previous frame may still be reading the old immutable table.
    auto replacement = [device newBufferWithBytes:lists_.data()
                                           length:lists_.size() * sizeof(uint16_t)
                                          options:MTLResourceStorageModeShared];
    if (!replacement)
      throw std::bad_alloc();
    [buffer_ release];
    buffer_ = replacement;
    previous_.assign(lights.begin(), lights.end());
  }

public:
  LightGrid()                             = default;
  LightGrid(const LightGrid &)            = delete;
  LightGrid &operator=(const LightGrid &) = delete;
  ~LightGrid() { [buffer_ release]; }
  id<MTLBuffer>     buffer() const { return buffer_; }
  LightGridUniforms layout() const { return layout_; }
  bool              selected(size_t i) const { return selected_[i]; }
  void              clear()
  {
    [buffer_ release];
    buffer_ = nil;
    previous_.clear();
    lists_.clear();
    saturated_.clear();
    selected_.clear();
  }
  void prepare(id<MTLDevice> device, std::span<const Light> lights, const ModelLighting3D &settings,
               LightStats3D &stats)
  {
    if (!buffer_ || requestedSize_ != settings.cellSize ||
        layout_.dimensions.w != settings.lightsPerCell + 1 ||
        !std::equal(lights.begin(), lights.end(), previous_.begin(), previous_.end(), same))
      update(device, lights, settings, stats);
    stats.gridCells         = saturated_.size() - 1;
    stats.maxLightsInCell   = peak_;
    stats.saturatedCells    = clipped_;
    stats.effectiveCellSize = 1.f / layout_.origin.w;
  }
  size_t selectedCount() const { return std::count(selected_.begin(), selected_.end(), 1); }
};
} // namespace alloy3d::metal
