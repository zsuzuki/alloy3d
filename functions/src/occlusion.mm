#include "model_placement.h"
#include "shader_def.h"
#include <alloy3d/metal/occlusion.h>
#include <CommonCrypto/CommonDigest.h>
#include <sstream>

// Use the active rigid GLB's own opaque faces. Skip unsupported layouts and
// small details. The depth test also rejects folded or back-facing pairs.
void alloy3d::metal::AppendWalls(std::vector<OcclusionWall3D> &walls, MetalModel *model,
                                 simd_float4x4 placement)
{
  if (!model || [model animationCount])
    return;
  for (ModelPart *part in model.parts)
  {
    simd_float4x4 node;
    if (part.alphaMode || part.hardwareCullParity != 1 ||
        part.rigidVertexStride != sizeof(RigidVertex3D) ||
        part.vertexBuffer.storageMode != MTLStorageModeShared ||
        part.indexBuffer.storageMode != MTLStorageModeShared || ![part getRigidTransform:&node])
      continue;
    const auto   matrix   = simd_mul(placement, node);
    const auto   vertices = static_cast<const RigidVertex3D *>(part.vertexBuffer.contents);
    const size_t count    = part.vertexBuffer.length / sizeof(RigidVertex3D);
    const size_t length   = part.indexCount;
    auto         extract  = [&]<class Index>(const Index *indices)
    {
      if (!vertices || !indices || length > part.indexBuffer.length / sizeof(Index))
        return;
      auto point = [&](Index index) -> simd_float3
      {
        const auto p = vertices[index].position;
        return simd_mul(matrix, simd_float4{p[0], p[1], p[2], 1}).xyz;
      };
      const bool both = part.doubleSided;
      for (size_t i = 0; i + 5 < length; i += 3)
      {
        const auto v = indices + i;
        if (v[0] != v[3] || v[2] != v[4] || std::max({v[0], v[1], v[2], v[5]}) >= count)
          continue;
        const auto a = point(v[0]), b = point(v[1]), c = point(v[2]);
        if (simd_length_squared(simd_cross(b - a, c - a)) < 4) // First triangle under 1 m².
          continue;
        walls.push_back({{a, b, c, point(v[5])}, both});
        i += 3;
      }
    };
    if (part.indexType == MTLIndexTypeUInt16)
      extract(static_cast<const uint16_t *>(part.indexBuffer.contents));
    else if (part.indexType == MTLIndexTypeUInt32)
      extract(static_cast<const uint32_t *>(part.indexBuffer.contents));
  }
}

namespace
{
// AlloyModel writes <stem>.walls and inputs.json together. Match the bytes
// parsed for this model, even if the GLB on disk has since been replaced.
NSData *ReadOptional(const std::filesystem::path &path)
{
  std::error_code error;
  auto            size = std::filesystem::file_size(path, error);
  if (error || !size || size > (16u << 20))
    return nil;
  auto bytes = [NSData dataWithContentsOfFile:@(path.c_str())];
  return bytes.length == size ? bytes : nil;
}

bool Matches(id expected, std::span<const uint8_t> bytes)
{
  if (![expected isKindOfClass:NSString.class] || [expected length] != 64 || bytes.empty() ||
      bytes.size() > UINT32_MAX)
    return false;
  uint8_t digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(bytes.data(), static_cast<CC_LONG>(bytes.size()), digest);
  constexpr char digits[] = "0123456789abcdef";
  char           hex[65]{};
  for (size_t i = 0; i < sizeof(digest); ++i)
  {
    hex[2 * i]     = digits[digest[i] >> 4];
    hex[2 * i + 1] = digits[digest[i] & 15];
  }
  return [expected isEqualToString:[NSString stringWithUTF8String:hex]];
}

bool ValidRectangle(const alloy3d::OcclusionWall3D &wall, const alloy3d::Bounds3D &bounds)
{
  const auto &[a, b, c, d] = wall.points;
  for (auto p : wall.points)
    if (simd_any(p < bounds.min - .0001f) || simd_any(p > bounds.max + .0001f))
      return false;
  // Vertical, axis-aligned, in the cyclic order written by the skill.
  return a.y == b.y && c.y == d.y && a.y != c.y && a.x == d.x && a.z == d.z && b.x == c.x &&
         b.z == c.z && ((a.x == b.x) != (a.z == b.z));
}

bool ReadAuthored(std::vector<alloy3d::OcclusionWall3D> &faces, MetalModel *model,
                  const std::filesystem::path &path, std::span<const uint8_t> glb,
                  NSString *directory)
{
  if (glb.empty())
    return false;
  const auto folder =
      directory.length ? std::filesystem::path(directory.UTF8String) : path.parent_path();
  const auto stem = path.stem().string();
  auto       data = ReadOptional(folder / (stem + ".walls"));
  if (!data)
    return false;
  auto manifest = ReadOptional(folder / "inputs.json");
  if (!manifest)
    return false;
  id records = [NSJSONSerialization JSONObjectWithData:manifest options:0 error:nil];
  if (![records isKindOfClass:NSDictionary.class])
    return false;
  id record = [records objectForKey:@(stem.c_str())];
  if (![record isKindOfClass:NSDictionary.class] ||
      !Matches(record[@"sidecar_sha256"],
               {static_cast<const uint8_t *>(data.bytes), data.length}) ||
      !Matches(record[@"sha256"], glb))
    return false;

  alloy3d::Bounds3D bounds;
  if (![model getBounds:&bounds] || !bounds.isValid())
    return false;
  std::istringstream input(std::string(static_cast<const char *>(data.bytes), data.length));
  std::string        line;
  std::vector<alloy3d::OcclusionWall3D> checked;
  while (std::getline(input, line))
  {
    std::istringstream row(line);
    row.imbue(std::locale::classic());
    alloy3d::OcclusionWall3D wall;
    for (auto &p : wall.points)
    {
      float x, y, z;
      if (!(row >> x >> y >> z) || !std::isfinite(x) || !std::isfinite(y) || !std::isfinite(z))
        return false;
      p = {x, y, z};
    }
    if (!(row >> std::ws).eof() || !ValidRectangle(wall, bounds))
      return false;
    checked.push_back(wall);
  }
  if (checked.empty() || !input.eof())
    return false;
  faces = std::move(checked);
  return true;
}
} // namespace

void alloy3d::metal::PrepareOcclusionWalls(OcclusionWalls3D &walls, MetalModel *model,
                                           const std::filesystem::path &path,
                                           std::span<const uint8_t> glb, NSString *directory)
{
  if (ReadAuthored(walls.faces, model, path, glb, directory))
    walls.source = OcclusionWalls3D::Source::Authored;
  else
  {
    AppendWalls(walls.faces, model, matrix_identity_float4x4);
    if (!walls.faces.empty())
      walls.source = OcclusionWalls3D::Source::Extracted;
  }
}

void alloy3d::OcclusionCulling3D::add(const OcclusionWalls3D &walls, const ModelInstance &placement)
{
  if (!collecting_ || walls.faces.empty() || !std::isfinite(placement.color.w) ||
      placement.color.w < 1 || !simd_all(placement.coverage == simd_float2{0, 1}) ||
      !simd_all(placement.scale > 0))
    return;
  if (simd_all(placement.rotation == 0) && simd_all(placement.scale == 1))
  {
    for (auto w : walls.faces)
    {
      for (auto &point : w.points)
        point += placement.position;
      add(w);
    }
    return;
  }
  const auto matrix =
      metal::BuildModelMatrix(placement.position, placement.rotation, placement.scale);
  for (auto w : walls.faces)
  {
    for (auto &point : w.points)
      point = simd_mul(matrix, simd_make_float4(point, 1)).xyz;
    add(w);
  }
}
