#include "overlaps.h"
#include "cgltf.h"
#include <algorithm>
#include <map>
#include <numeric>
#include <optional>
#include <tuple>

namespace checker
{
namespace
{
// glTF units are metres. Limit work even on pathological stacks of duplicate
// triangles. A partial scan must never be reported as a clean result.
constexpr double Epsilon = 1e-5, MinArea = 1e-6;

using Point = simd_double3;
simd_float3 narrow(Point p) { return {float(p.x), float(p.y), float(p.z)}; }
struct Face
{
  size_t                     node, primitive, triangle;
  const cgltf_material      *material;
  std::array<Point, 3>       p;
  std::array<simd_float3, 3> rgb;
  Point                      normal;
  double                     twiceArea;
  bool                       mirrored;
  alloy3d::Bounds3D          bounds;

  simd_float3 color(Point q) const
  {
    auto u = simd_dot(simd_cross(q - p[0], p[2] - p[0]), normal) / twiceArea;
    auto v = simd_dot(simd_cross(p[1] - p[0], q - p[0]), normal) / twiceArea;
    return rgb[0] * float(1 - u - v) + rgb[1] * float(u) + rgb[2] * float(v);
  }
  Point front() const { return mirrored ? -normal : normal; }
};

std::optional<Overlap> intersect(const Face &a, const Face &b, double tolerance)
{
  if (simd_dot(a.front(), b.front()) < 1 - 1e-9)
    return {};
  double gap = 0;
  for (int i = 0; i < 3; i++)
  {
    gap = std::max({gap,
                    std::abs(simd_dot(a.normal, b.p[i] - a.p[0])),
                    std::abs(simd_dot(b.normal, a.p[i] - b.p[0]))});
    if (gap > tolerance)
      return {};
  }

  // Clip A against the three inward half-planes of B, in its own plane.
  // Each clip adds at most one vertex. A shared edge or point has zero area.
  std::array<Point, 12> poly{}, out{}; // Extra room for roundoff near collinear edges.
  std::copy(a.p.begin(), a.p.end(), poly.begin());
  int count = 3;
  for (int k = 0; k < 3; ++k)
  {
    Point base = b.p[k], inward = simd_cross(b.normal, b.p[(k + 1) % 3] - base);
    int   m = 0;
    for (int i = 0; i < count; ++i)
    {
      Point  p = poly[i], q = poly[(i + 1) % count];
      double x = simd_dot(inward, p - base), y = simd_dot(inward, q - base);
      if (x >= 0)
        out[m++] = p;
      if ((x < 0 && y > 0) || (x > 0 && y < 0))
        out[m++] = p + (q - p) * (x / (x - y));
    }
    if (m < 3)
      return {};
    count = m;
    poly  = out;
  }
  Point sum{}, areaVector{};
  for (int i = 0; i < count; ++i)
  {
    sum += poly[i];
    areaVector += simd_cross(poly[i] - poly[0], poly[(i + 1) % count] - poly[0]);
  }
  double area = .5 * simd_length(areaVector);
  if (area <= MinArea)
    return {};
  Point at = sum / double(count);
  // An affine color difference can vanish at the centroid. Check every corner.
  bool                     contrast = a.material != b.material;
  std::vector<simd_float3> polygon;
  for (int i = 0; i < count; ++i)
  {
    contrast |= simd_reduce_max(simd_abs(a.color(poly[i]) - b.color(poly[i]))) > 1.f / 255;
    // Place the overlay on the frontmost surface of a separated pair.
    double depth = simd_dot(b.normal, b.p[0] - poly[i]) / simd_dot(b.normal, a.front());
    polygon.push_back(narrow(poly[i] + a.front() * std::max(0., depth)));
  }
  return Overlap{{a.primitive, b.primitive},
                 {a.triangle, b.triangle},
                 narrow(at),
                 narrow(a.front()),
                 area,
                 gap,
                 contrast,
                 std::move(polygon)};
}

// Read source corners in glTF order, even when the renderer has compacted its
// indices. Borrow the palette for this exact pose, including inverse binds.
struct SkinReader
{
  alloy3d::metal::SkinPose pose;
  const cgltf_accessor    *joints = nullptr, *weights = nullptr;

  bool prepare(const cgltf_primitive &p, size_t count)
  {
    for (size_t i = 0; i < p.attributes_count; ++i)
    {
      const auto &a = p.attributes[i];
      if ((a.type == cgltf_attribute_type_joints || a.type == cgltf_attribute_type_weights) &&
          a.index != 0)
        return false; // Never report full coverage for ignored influences.
    }
    joints       = cgltf_find_accessor(&p, cgltf_attribute_type_joints, 0);
    weights      = cgltf_find_accessor(&p, cgltf_attribute_type_weights, 0);
    auto integer = [](const cgltf_accessor *a)
    {
      return a->component_type == cgltf_component_type_r_8u ||
             a->component_type == cgltf_component_type_r_16u;
    };
    return !pose.matrices.empty() && joints && weights && joints->count == count &&
           weights->count == count && joints->type == cgltf_type_vec4 &&
           weights->type == cgltf_type_vec4 && !joints->is_sparse && !weights->is_sparse &&
           integer(joints) && !joints->normalized &&
           (weights->normalized ? integer(weights)
                                : weights->component_type == cgltf_component_type_r_32f);
  }

  bool deform(size_t index, const float *v, Point &q, bool *mirrored) const
  {
    cgltf_uint j[4];
    float      w[4];
    if (!cgltf_accessor_read_uint(joints, index, j, 4) ||
        !cgltf_accessor_read_float(weights, index, w, 4))
      return false;
    const float   sum = w[0] + w[1] + w[2] + w[3];
    simd_float4x4 m;
    if (!std::isfinite(sum) || sum <= 0.000001f || w[0] < 0 || w[1] < 0 || w[2] < 0 || w[3] < 0 ||
        !pose.vertexMatrix({j[0], j[1], j[2], j[3]}, {w[0], w[1], w[2], w[3]}, m))
      return false;
    const auto point = simd_mul(m, simd_make_float4(v[0], v[1], v[2], 1));
    if (!std::isfinite(point.w) || point.w == 0)
      return false;
    const auto xyz = point.xyz / point.w;
    q              = Point{xyz.x, xyz.y, xyz.z};
    // SkinVertex supplies a flat winding flag from the first corner.
    if (mirrored)
      *mirrored =
          simd_determinant(simd_matrix(m.columns[0].xyz, m.columns[1].xyz, m.columns[2].xyz)) < 0;
    return true;
  }
};

struct Scan
{
  Overlaps                                result;
  std::vector<Face>                       faces;
  std::map<std::array<size_t, 2>, size_t> keys, nearKeys;
  double                                  tolerance = Epsilon;
  size_t                                  tests = 0, branches = 0;
  size_t                                  maxTests = 0, maxBranches = 0;
  size_t                                  maxPairs = 0, maxGroups = 0;
  // Leave room for the BVH, sort indices, and the loaded model.
  const size_t maxFaces =
      std::min<uint64_t>(NSProcessInfo.processInfo.physicalMemory / 8, 2ULL << 30) /
      (sizeof(Face) + 64);
  bool stop(NSString *why)
  {
    result.stopReason = why;
    return false;
  }

  void read(const cgltf_node &node, size_t id, size_t part, simd_float4x4 world,
            alloy3d::metal::SkinPose pose)
  {
    auto      &p     = node.mesh->primitives[part];
    auto       pos   = cgltf_find_accessor(&p, cgltf_attribute_type_position, 0);
    auto       color = cgltf_find_accessor(&p, cgltf_attribute_type_color, 0);
    SkinReader skin{pose};
    if (node.has_mesh_gpu_instancing || p.targets_count ||
        p.type != cgltf_primitive_type_triangles || p.has_draco_mesh_compression ||
        (p.material && p.material->alpha_mode != cgltf_alpha_mode_opaque) ||
        (p.indices && p.indices->is_sparse) || !pos || pos->type != cgltf_type_vec3 ||
        (node.skin && !skin.prepare(p, pos->count)))
    {
      ++result.skipped;
      return;
    }
    auto column = [&](int i)
    {
      auto c = world.columns[i];
      return Point{c.x, c.y, c.z};
    };
    Point      x = column(0), y = column(1), z = column(2), offset = column(3);
    bool       mirrored = simd_dot(x, simd_cross(y, z)) < 0;
    size_t     count    = p.indices ? p.indices->count : pos->count;
    const auto start = faces.size(), degenerate = result.degenerate;
    auto       skip = [&]
    {
      faces.resize(start);
      result.degenerate = degenerate;
      ++result.skipped;
    };
    for (size_t i = 0; i + 2 < count; i += 3)
    {
      if (faces.size() + result.degenerate >= maxFaces)
      {
        if (node.skin)
          result.skinnedTriangles += faces.size() - start;
        stop(@"memory_budget");
        return;
      }
      Face face{};
      face.node      = id;
      face.primitive = part;
      face.triangle  = i / 3;
      face.material  = p.material;
      face.mirrored  = mirrored;
      for (int k = 0; k < 3; k++)
      {
        size_t index = p.indices ? cgltf_accessor_read_index(p.indices, i + k) : i + k;
        float  v[3], rgb[4] = {1, 1, 1, 1};
        if (index >= pos->count || !cgltf_accessor_read_float(pos, index, v, 3) ||
            (color && (index >= color->count || !cgltf_accessor_read_float(color, index, rgb, 4))))
          return skip();
        Point q;
        if (node.skin)
        {
          if (!skin.deform(index, v, q, k == 0 ? &face.mirrored : nullptr))
            return skip();
        }
        else
          q = offset + x * v[0] + y * v[1] + z * v[2];
        if (!std::isfinite(simd_length(narrow(q))))
          return skip();
        face.p[k] = q;
        face.bounds.include(narrow(q));
        face.rgb[k] = {rgb[0], rgb[1], rgb[2]};
      }
      auto n         = simd_cross(face.p[1] - face.p[0], face.p[2] - face.p[0]);
      face.twiceArea = simd_length(n);
      if (face.twiceArea < 1e-12)
      {
        ++result.degenerate;
        continue;
      }
      face.normal = n / face.twiceArea;
      faces.push_back(face);
    }
    if (node.skin)
      result.skinnedTriangles += faces.size() - start;
  }

  // Median-split AABB tree. Partition indices, not the vertex/color data.
  struct Branch
  {
    alloy3d::Bounds3D bounds;
    size_t            begin, end, left = 0, right = 0;
  };
  std::vector<Branch> tree;
  std::vector<size_t> order;
  size_t              build(size_t begin, size_t end)
  {
    Branch b{{}, begin, end};
    for (size_t i = begin; i < end; ++i)
      b.bounds.include(faces[order[i]].bounds);
    if (end - begin > 12)
    {
      auto span = b.bounds.max - b.bounds.min;
      int  axis = span.x > span.y ? 0 : 1;
      if (span.z > span[axis])
        axis = 2;
      auto center = [&](size_t i)
      {
        auto &box = faces[i].bounds;
        return box.min[axis] + box.max[axis];
      };
      auto mid = begin + (end - begin) / 2;
      std::nth_element(order.begin() + begin,
                       order.begin() + mid,
                       order.begin() + end,
                       [&](size_t a, size_t c) { return center(a) < center(c); });
      b.left  = build(begin, mid);
      b.right = build(mid, end);
    }
    tree.push_back(b);
    return tree.size() - 1;
  }

  bool touches(const alloy3d::Bounds3D &a, const alloy3d::Bounds3D &b) const
  {
    return simd_all(a.min <= b.max + float(tolerance)) &&
           simd_all(b.min <= a.max + float(tolerance));
  }

  // Traverse pairs of subtrees once. A diagonal branch splits into LL, LR, RR.
  // Distinct branches have disjoint index ranges, even at a partition boundary.
  bool query(size_t left, size_t right)
  {
    if (++branches > maxBranches)
      return stop(@"branch_budget");
    const auto &a = tree[left], &b = tree[right];
    if (left != right && !touches(a.bounds, b.bounds))
      return true;
    if (left == right && a.right)
      return query(a.left, a.left) && query(a.left, a.right) && query(a.right, a.right);
    if (a.right && (!b.right || a.end - a.begin >= b.end - b.begin))
      return query(a.left, right) && query(a.right, right);
    if (b.right)
      return query(left, b.left) && query(left, b.right);

    for (size_t i = a.begin; i < a.end; ++i)
    {
      if (!touches(faces[order[i]].bounds, b.bounds))
        continue;
      for (size_t j = left == right ? i + 1 : b.begin; j < b.end; ++j)
      {
        if (!touches(faces[order[i]].bounds, faces[order[j]].bounds))
          continue;
        if (++tests > maxTests)
          return stop(@"comparison_budget");
        auto &first  = faces[std::min(order[i], order[j])];
        auto &second = faces[std::max(order[i], order[j])];
        auto  hit    = intersect(first, second, tolerance);
        if (!hit)
          continue;
        std::array<size_t, 2> key{first.node, second.node};
        bool                  nearby = hit->gap > Epsilon;
        if (nearby && result.nearStop)
          continue;
        auto &map        = nearby ? nearKeys : keys;
        auto &count      = nearby ? result.nearPairs : result.pairs;
        auto [it, added] = map.emplace(key, result.groups.size());
        if (count >= maxPairs || (added && map.size() > maxGroups))
        {
          NSString *reason = count >= maxPairs ? @"pair_budget" : @"group_budget";
          if (!nearby)
            return stop(reason);
          // A flood of close surfaces must not suppress exact duplicates.
          result.nearStop = reason;
          continue;
        }
        if (added)
        {
          result.groups.push_back({key, {}});
          if (!nearby)
            ++result.exactGroups;
        }
        ++count;
        auto &g = result.groups[it->second];
        g.area += hit->area;
        if (hit->contrast)
        {
          ++g.contrastPairs;
          g.contrastArea += hit->area;
        }
        g.hits.push_back(std::move(*hit));
      }
    }
    return true;
  }

  // Only used to choose an initial camera angle. A blocked sample must not
  // suppress an overlap: the user can still inspect it through a wall.
  size_t rayBudget = 1000000;
  bool   blocked(Point start, Point ray, size_t index)
  {
    auto &b = tree[index];
    if (!rayBudget)
      return true;
    --rayBudget;
    double lo = 0, hi = 1;
    for (int k = 0; k < 3; ++k)
    {
      double a = b.bounds.min[k] - start[k], z = b.bounds.max[k] - start[k];
      if (std::abs(ray[k]) < 1e-12)
      {
        if (a > 0 || z < 0)
          return false;
        continue;
      }
      if (ray[k] < 0)
        std::swap(a, z);
      lo = std::max(lo, a / ray[k]);
      hi = std::min(hi, z / ray[k]);
      if (lo > hi)
        return false;
    }
    if (b.right)
      return blocked(start, ray, b.left) || blocked(start, ray, b.right);
    for (size_t i = b.begin; i < b.end; ++i)
    {
      auto  &f = faces[order[i]];
      double d = simd_dot(f.normal, ray);
      if (std::abs(d) < 1e-12)
        continue;
      double t = simd_dot(f.normal, f.p[0] - start) / d;
      if (t <= 0 || t >= 1)
        continue;
      Point p      = start + t * ray;
      bool  inside = true;
      for (int j = 0; j < 3; ++j)
        inside &= simd_dot(f.normal, simd_cross(f.p[(j + 1) % 3] - f.p[j], p - f.p[j])) >= 0;
      if (inside)
        return true;
    }
    return false;
  }

  void chooseView(OverlapGroup &g, size_t root)
  {
    g.view = g.hits.front().view();
    if (!rayBudget)
      return;
    alloy3d::Bounds3D bounds;
    for (auto &h : g.hits)
      for (auto v : h.polygon)
        bounds.include(v);
    auto   center   = (bounds.min + bounds.max) * .5f;
    float  distance = simd_length(bounds.max - bounds.min) * 1.65f;
    double best     = 0;
    // The largest patch can be on the back of a wall. Try both directions
    // and left/right obliques, scoring a bounded sample of the group.
    auto front = g.view;
    for (float side : {0.f, float(M_PI)})
      for (float turn : {0.f, -.46f})
      {
        float       yaw   = front.x + side + turn;
        float       pitch = side == 0 ? front.y : std::clamp(.4f - front.y, -1.35f, 1.35f);
        simd_float3 dir   = {sinf(yaw) * cosf(pitch), sinf(pitch), cosf(yaw) * cosf(pitch)};
        auto        eye   = center + dir * distance;
        double      score = 0;
        for (size_t i = 0; i < std::min<size_t>(48, g.hits.size()); ++i)
        {
          auto &h      = g.hits[i];
          auto  facing = simd_dot(dir, h.normal);
          if (facing <= 0)
            continue;
          auto p   = h.point + 4 * float(Epsilon) * h.normal;
          auto ray = eye - p;
          if (!blocked({p.x, p.y, p.z}, {ray.x, ray.y, ray.z}, root))
            score += h.area * facing;
        }
        if (score > best)
        {
          best   = score;
          g.view = {yaw, pitch};
        }
      }
  }

  void run()
  {
    result.triangles = faces.size();
    order.resize(faces.size());
    std::iota(order.begin(), order.end(), 0);
    auto root   = build(0, order.size());
    maxBranches = std::max<size_t>(50000000, 128 * faces.size());
    maxTests    = std::max<size_t>(5000000, 96 * faces.size());
    maxPairs    = std::clamp<size_t>(faces.size() / 8, 32768, 262144);
    maxGroups   = std::clamp<size_t>(faces.size() / 128, 2048, 16384);
    query(root, root);
    for (auto &g : result.groups)
      std::sort(g.hits.begin(),
                g.hits.end(),
                [](const Overlap &a, const Overlap &b)
                {
                  if (a.contrast != b.contrast)
                    return a.contrast;
                  if (a.area != b.area)
                    return a.area > b.area;
                  return std::tie(a.primitives, a.triangles) < std::tie(b.primitives, b.triangles);
                });
    std::sort(result.groups.begin(),
              result.groups.end(),
              [](const OverlapGroup &a, const OverlapGroup &b)
              {
                if ((a.hits.front().gap > Epsilon) != (b.hits.front().gap > Epsilon))
                  return a.hits.front().gap <= Epsilon;
                if (a.contrastArea != b.contrastArea)
                  return a.contrastArea > b.contrastArea;
                if (a.area != b.area)
                  return a.area > b.area;
                return a.nodes < b.nodes;
              });
    for (auto &g : result.groups)
      chooseView(g, root);
  }
};
} // namespace

simd_float2 Overlap::view() const
{
  return {atan2f(normal.x, normal.z) + .23f,
          std::clamp(asinf(std::clamp(normal.y, -1.f, 1.f)) + .2f, -1.35f, 1.35f)};
}

Overlaps scanOverlaps(cgltf_data &data, NSString *file, MetalModel *model, size_t triangleCount,
                      double nearMM)
{
  Scan  scan;
  auto &result   = scan.result;
  result.nearMM  = nearMM;
  scan.tolerance = std::max(Epsilon, double(float(nearMM * .001)));
  cgltf_options options{};
  if (cgltf_load_buffers(&options, &data, file.fileSystemRepresentation) != cgltf_result_success ||
      cgltf_validate(&data) != cgltf_result_success)
  {
    scan.stop(@"source");
    return std::move(result);
  }
  scan.faces.reserve(std::min(triangleCount, scan.maxFaces));
  std::vector<alloy3d::metal::SkinPose> poses(data.skins_count);
  if (!poses.empty())
    for (ModelPart *part in model.parts)
    {
      auto pose = [part skinPose];
      if (pose.skinIndex >= 0 && size_t(pose.skinIndex) < poses.size())
        poses[pose.skinIndex] = pose;
    }
  std::vector<bool> active(data.nodes_count, !data.scene);
  if (data.scene)
  {
    auto visit = [&](auto &&self, cgltf_node *n) -> void
    {
      size_t i = n - data.nodes;
      if (active[i])
        return;
      active[i] = true;
      for (size_t j = 0; j < n->children_count; ++j)
        self(self, n->children[j]);
    };
    for (size_t i = 0; i < data.scene->nodes_count; i++)
      visit(visit, data.scene->nodes[i]);
  }
  for (size_t i = 0; i < data.nodes_count && !result.truncated(); ++i)
  {
    auto &n = data.nodes[i];
    if (!active[i] || !n.mesh)
      continue;
    simd_float4x4            world = matrix_identity_float4x4;
    alloy3d::metal::SkinPose skin;
    if (n.skin)
      skin = poses[n.skin - data.skins];
    else if (![model rigTransformAtIndex:i transform:&world])
    {
      result.skipped += n.mesh->primitives_count;
      continue;
    }
    for (size_t j = 0; j < n.mesh->primitives_count && !result.truncated(); ++j)
      scan.read(n, i, j, world, skin);
  }
  scan.run();
  return std::move(result);
}

static NSString *nodeName(MetalModel *model, size_t i)
{
  auto name = [model rigNameAtIndex:i];
  return name.length ? name : [NSString stringWithFormat:@"#%zu", i];
}

NSString *OverlapGroup::label(MetalModel *model) const
{
  return
      [NSString stringWithFormat:@"%@ × %@", nodeName(model, nodes[0]), nodeName(model, nodes[1])];
}

NSString *Overlaps::summary(bool nearby) const
{
  NSString *why = nearby ? (nearStop ?: stopReason) : stopReason;
  return [NSString
      stringWithFormat:@"%@ %zu 組%@",
                       nearby ? @"近接面候補" : @"面の重なり候補",
                       nearby ? groups.size() - exactGroups : exactGroups,
                       why ? [NSString stringWithFormat:@"（検査未完了・%@）", why] : @""];
}

NSDictionary *Overlaps::report(MetalModel *model, NSInteger selected, bool nearby) const
{
  NSString *why   = nearby ? (nearStop ?: stopReason) : stopReason;
  auto      list  = [NSMutableArray array];
  auto      point = [](simd_float3 v) { return @[ @(v.x), @(v.y), @(v.z) ]; };
  for (size_t i = nearby ? exactGroups : 0; i < (nearby ? groups.size() : exactGroups); ++i)
  {
    auto                &g     = groups[i];
    NSMutableDictionary *entry = [@{
      @"index" : @(i),
      @"nodes" : @[ @(g.nodes[0]), @(g.nodes[1]) ],
      @"names" : @[ nodeName(model, g.nodes[0]), nodeName(model, g.nodes[1]) ],
      @"triangle_pairs" : @(g.hits.size()),
      @"contrast_pairs" : @(g.contrastPairs),
      @"area_m2" : @(g.area),
      @"gap_mm" : @(g.hits.front().gap * 1000),
      @"point" : point(g.hits.front().point)
    } mutableCopy];
    if (NSInteger(i) == selected)
    {
      auto details = [NSMutableArray array];
      for (auto &hit : g.hits)
        [details addObject:@{
          @"primitives" : @[ @(hit.primitives[0]), @(hit.primitives[1]) ],
          @"triangles" : @[ @(hit.triangles[0]), @(hit.triangles[1]) ],
          @"area_m2" : @(hit.area),
          @"gap_mm" : @(hit.gap * 1000),
          @"point" : point(hit.point),
          @"normal" : point(hit.normal),
          @"contrast" : @(hit.contrast)
        }];
      entry[@"hits"] = details;
    }
    [list addObject:entry];
  }
  return @{
    @"triangles" : @(triangles),
    @"skinned_triangles" : @(skinnedTriangles),
    @"skipped_primitives" : @(skipped),
    @"degenerate_triangles" : @(degenerate),
    @"truncated" : @(why != nil),
    @"max_gap_mm" : @(nearby ? nearMM : Epsilon * 1000),
    @"stop_reason" : why ?: NSNull.null,
    @"triangle_pairs" : @(nearby ? nearPairs : pairs),
    @"groups" : list,
    @"plane_epsilon_m" : @(Epsilon),
    @"min_area_m2" : @(MinArea)
  };
}
} // namespace checker
