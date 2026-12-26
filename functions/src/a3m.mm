#define CGLTF_IMPLEMENTATION
#include "a3m.h"
#include "vertex_cache.h"
#import <Foundation/Foundation.h>
#include <functional>
#include <string_view>
#include <algorithm>
#include <array>
#include <bit>
#include <cstring>
#include <cstdlib>
#include <charconv>
#include <fstream>
#include <mutex>
#include <memory>
#include <zlib.h>

namespace alloy3d::a3m
{
static const cgltf_accessor *FindAttribute(const cgltf_primitive &primitive,
                                           cgltf_attribute_type   type)
{
  for (cgltf_size i = 0; i < primitive.attributes_count; i++)
  {
    const auto &attribute = primitive.attributes[i];
    if (attribute.type == type && attribute.index == 0)
    {
      return attribute.data;
    }
  }
  return nullptr;
}

simd_float4 MaterialBaseColor(const cgltf_material *material)
{
  if (material != nullptr && material->has_pbr_metallic_roughness)
  {
    const auto *factor = material->pbr_metallic_roughness.base_color_factor;
    return simd_make_float4(factor[0], factor[1], factor[2], factor[3]);
  }
  return simd_make_float4(1.0f, 1.0f, 1.0f, 1.0f);
}

namespace
{
bool Build(const cgltf_primitive &primitive, bool skin, Geometry &out)
{
  auto *positions = FindAttribute(primitive, cgltf_attribute_type_position);
  if (!positions || !positions->count || positions->count > UINT32_MAX)
  {
    NSLog(@"Skipping glTF primitive without POSITION.");
    return false;
  }
  auto *normals   = FindAttribute(primitive, cgltf_attribute_type_normal);
  auto *tangents  = FindAttribute(primitive, cgltf_attribute_type_tangent);
  auto *texcoords = FindAttribute(primitive, cgltf_attribute_type_texcoord);
  auto *colors    = FindAttribute(primitive, cgltf_attribute_type_color);
  auto *joints    = FindAttribute(primitive, cgltf_attribute_type_joints);
  auto *weights   = FindAttribute(primitive, cgltf_attribute_type_weights);
  auto  baseColor = MaterialBaseColor(primitive.material);

  auto &indices = out.indices;
  if (primitive.indices != nullptr)
  {
    indices.resize(primitive.indices->count);
    for (cgltf_size i = 0; i < primitive.indices->count; i++)
    {
      indices[i] = static_cast<uint32_t>(cgltf_accessor_read_index(primitive.indices, i));
    }
  }
  else
  {
    indices.resize(positions->count);
    for (size_t i = 0; i < indices.size(); i++)
    {
      indices[i] = i;
    }
  }
  if (indices.size() < 3 || (indices.size() % 3) != 0)
  {
    NSLog(@"Skipping glTF primitive with invalid triangle index count.");
    return false;
  }
  if (std::any_of(indices.begin(),
                  indices.end(),
                  [&](uint32_t index) { return index >= positions->count; }))
  {
    NSLog(@"Skipping glTF primitive with out-of-range indices.");
    return false;
  }
  // A glTF mesh may share the full attribute stream across materials.
  // Keep only the interval referenced by this primitive, including morphs.
  const auto   range = std::minmax_element(indices.begin(), indices.end());
  const size_t first = *range.first, count = size_t(*range.second) - first + 1;
  for (auto &index : indices)
    index -= first;
  out.first      = first;
  auto &vertices = out.vertices;
  vertices.resize(count);
  for (cgltf_size vertexIndex = 0; vertexIndex < count; vertexIndex++)
  {
    cgltf_float tmp[4] = {};
    cgltf_accessor_read_float(positions, first + vertexIndex, tmp, 3);
    vertices[vertexIndex].position = simd_make_float3(tmp[0], tmp[1], tmp[2]);
    if (tangents && cgltf_accessor_read_float(tangents, first + vertexIndex, tmp, 4))
      vertices[vertexIndex].tangent = simd_make_float4(tmp[0], tmp[1], tmp[2], tmp[3]);
    if (normals != nullptr && cgltf_accessor_read_float(normals, first + vertexIndex, tmp, 3))
    {
      vertices[vertexIndex].normal = simd_make_float3(tmp[0], tmp[1], tmp[2]);
    }
    else
    {
      vertices[vertexIndex].normal = simd_make_float3(0.0f, 0.0f, 0.0f);
    }
    if (texcoords != nullptr && cgltf_accessor_read_float(texcoords, first + vertexIndex, tmp, 2))
    {
      vertices[vertexIndex].texcoord = simd_make_float2(tmp[0], tmp[1]);
    }
    else
    {
      vertices[vertexIndex].texcoord = simd_make_float2(0.0f, 0.0f);
    }
    simd_float4 vertexColor = simd_make_float4(1.0f, 1.0f, 1.0f, 1.0f);
    if (colors != nullptr && cgltf_accessor_read_float(colors, first + vertexIndex, tmp, 4))
    {
      vertexColor = simd_make_float4(tmp[0], tmp[1], tmp[2], tmp[3]);
    }
    vertices[vertexIndex].color = vcvt_f16_f32(baseColor * vertexColor);
    if (joints && weights && skin)
    {
      cgltf_uint  jointValues[4]  = {};
      cgltf_float weightValues[4] = {};
      if (cgltf_accessor_read_uint(joints, first + vertexIndex, jointValues, 4) &&
          cgltf_accessor_read_float(weights, first + vertexIndex, weightValues, 4))
      {
        for (size_t influence = 0; influence < 4; influence++)
        {
          vertices[vertexIndex].joints[influence]  = jointValues[influence];
          vertices[vertexIndex].weights[influence] = weightValues[influence];
        }
      }
    }
  }
  if (normals == nullptr)
  {
    for (size_t i = 0; i < indices.size(); i += 3)
    {
      auto i0     = indices[i + 0];
      auto i1     = indices[i + 1];
      auto i2     = indices[i + 2];
      auto normal = simd_cross(vertices[i1].position - vertices[i0].position,
                               vertices[i2].position - vertices[i0].position);
      if (simd_length_squared(normal) > 0.000001f)
      {
        normal = simd_normalize(normal);
        vertices[i0].normal += normal;
        vertices[i1].normal += normal;
        vertices[i2].normal += normal;
      }
    }
    for (auto &vertex : vertices)
    {
      vertex.normal = simd_length_squared(vertex.normal) > 0.000001f
                          ? simd_normalize(vertex.normal)
                          : simd_make_float3(0.0f, 1.0f, 0.0f);
    }
  }
  return true;
}

using Bytes  = std::span<const uint8_t>;
using Buffer = std::vector<uint8_t>;
using Digest = std::array<uint8_t, 16>;
static_assert(std::endian::native == std::endian::little);
constexpr uint32_t Magic    = 0x004d3341; // A3M\0
constexpr uint32_t Version  = 1;
constexpr size_t   MaxBytes = 512ull << 20;
constexpr size_t   Header   = 12 + sizeof(Digest);

std::string Key(const Digest &digest)
{
  constexpr char digits[] = "0123456789abcdef";
  std::string    key      = "v" + std::to_string(Version) + "-";
  for (auto b : digest)
  {
    key += digits[b >> 4];
    key += digits[b & 15];
  }
  return key + ".cache";
}

bool Internal(const cgltf_data &data)
{
  if (data.file_type != cgltf_file_type_glb)
    return false;
  for (size_t i = 0; i < data.buffers_count; ++i)
    if (data.buffers[i].uri)
      return false;
  for (size_t i = 0; i < data.images_count; ++i)
    if (data.images[i].uri)
      return false;
  return true;
}

size_t Setting(const char *name, size_t fallback)
{
  const char *value = std::getenv(name);
  if (!value || !*value)
    return fallback;
  size_t      parsed = 0;
  const char *end    = value + strlen(value);
  auto        result = std::from_chars(value, end, parsed);
  return result.ec == std::errc{} && result.ptr == end ? parsed : fallback;
}

Bytes ReadFile(const std::filesystem::path &path, NSData *&storage)
{
  std::error_code error;
  if (!std::filesystem::is_regular_file(path, error) ||
      std::filesystem::file_size(path, error) > MaxBytes)
    return {};
  storage = [[NSData alloc] initWithContentsOfFile:[NSString stringWithUTF8String:path.c_str()]
                                           options:NSDataReadingMappedIfSafe
                                             error:nil];
  if (storage.length > MaxBytes)
    return {};
  return {static_cast<const uint8_t *>(storage.bytes), storage.length};
}

// CRC protects against accidental damage. Cache identity is checked separately.
constexpr size_t Trailer = sizeof(uint32_t);
uint32_t         Checksum(Bytes bytes)
{
  return static_cast<uint32_t>(crc32(0, bytes.data(), static_cast<uInt>(bytes.size())));
}

bool Save(const std::filesystem::path &path, Buffer &bytes)
{
  @autoreleasepool
  {
    NSData *data = [NSData dataWithBytesNoCopy:bytes.data() length:bytes.size() freeWhenDone:NO];
    return [data writeToFile:[NSString stringWithUTF8String:path.c_str()]
                     options:NSDataWritingAtomic
                       error:nil];
  }
}

// Writes are serialized in-process. Hits never enumerate the cache or update timestamps.
void Store(const std::filesystem::path &file, Buffer &bytes, size_t limit)
{
  namespace fs = std::filesystem;
  if (bytes.size() > limit)
    return;
  static std::mutex writer;
  std::lock_guard   lock(writer);
  struct Entry
  {
    fs::path           path;
    fs::file_time_type time;
    uintmax_t          size;
  };
  std::vector<Entry> entries;
  uintmax_t          total = bytes.size();
  std::error_code    ec;
  const auto         prefix  = "v" + std::to_string(Version) + "-";
  const auto         keySize = Key({}).size();
  for (fs::directory_iterator it(file.parent_path(), ec), end; !ec && it != end; it.increment(ec))
  {
    const auto &path = it->path();
    if (path == file || path.extension() != ".cache" ||
        !fs::is_regular_file(it->symlink_status(ec)))
      continue;
    auto name = path.filename().string();
    if (name.size() != keySize || !name.starts_with(prefix))
      continue;
    auto size = it->file_size(ec);
    if (ec || UINTMAX_MAX - total < size)
      return;
    auto time = it->last_write_time(ec);
    if (ec)
      return;
    total += size;
    entries.push_back({path, time, size});
  }
  if (ec)
    return;
  if (total > limit)
  {
    // Exclude unrelated files before deciding how many old entries to evict.
    std::erase_if(entries,
                  [&](const Entry &entry)
                  {
                    // A matching extension alone must never give us permission to remove a file.
                    uint32_t      header[3];
                    Digest        digest;
                    std::ifstream input(entry.path, std::ios::binary);
                    if (!input.read(reinterpret_cast<char *>(header), 12) ||
                        !input.read(reinterpret_cast<char *>(digest.data()), digest.size()) ||
                        header[0] != Magic || header[1] != Version || header[2] != 0 ||
                        Key(digest) != entry.path.filename())
                    {
                      total -= entry.size;
                      return true;
                    }
                    return false;
                  });
    std::sort(entries.begin(),
              entries.end(),
              [](const auto &a, const auto &b) { return a.time < b.time; });
    for (const auto &entry : entries)
    {
      if (total <= limit)
        break;
      if (fs::remove(entry.path, ec))
        total -= entry.size;
      if (ec)
        return;
    }
  }
  if (total <= limit)
    Save(file, bytes);
}

// All sizes are checked before walking a record. No unaligned typed loads.
uint32_t Word(Bytes data, size_t offset)
{
  uint32_t value;
  memcpy(&value, data.data() + offset, 4);
  return value;
}

bool Unpack(Bytes bytes, bool standalone, const Digest &expected, Bytes &scene, Bytes &records)
{
  if (bytes.size() < Header + Trailer || Word(bytes, 0) != Magic || Word(bytes, 4) != Version)
    return false;
  const auto   payload = bytes.first(bytes.size() - Trailer);
  const size_t size    = Word(bytes, 8);
  if ((size != 0) != standalone || size > payload.size() - Header)
    return false;
  if (Word(bytes, payload.size()) != Checksum(payload))
    return false;
  scene = payload.subspan(Header, size);
  if (!standalone && memcmp(expected.data(), bytes.data() + 12, expected.size()))
    return false;
  records = payload.subspan(Header + size);
  return true;
}

template <class F> bool EachTriangle(const cgltf_data &data, F visit)
{
  size_t count = 0;
  for (size_t m = 0; m < data.meshes_count; ++m)
  {
    auto &mesh = data.meshes[m];
    for (size_t i = 0; i < mesh.primitives_count; ++i)
    {
      const auto &p = mesh.primitives[i];
      if (p.type != cgltf_primitive_type_triangles)
        continue;
      if (!visit(p))
        return false;
      ++count;
    }
  }
  return count != 0;
}

bool HasSkin(const cgltf_primitive &p)
{
  return FindAttribute(p, cgltf_attribute_type_joints) &&
         FindAttribute(p, cgltf_attribute_type_weights);
}

// 3 floats each for position and normal, 2 for UV, 4 halfs for color,
// 4 floats for tangent. Joint numbers and weights follow only on rigged meshes.
constexpr size_t Stride(bool skin) { return skin ? 88 : 56; }
size_t Width(size_t count) { return count <= 65536 ? 2 : 4; }

bool Cacheable(const cgltf_data &data)
{
  if (data.file_type != cgltf_file_type_glb || data.file_size > MaxBytes)
    return false;
  // Images are resolved anew by TextureSources. A buffer outside the GLB may
  // contain an image, but must not supply any accessor, including sparse data.
  auto external = [](const cgltf_buffer_view *v)
  { return v && (!v->buffer || v->buffer->uri || v->has_meshopt_compression); };
  for (size_t i = 0; i < data.accessors_count; ++i)
  {
    const auto &a = data.accessors[i];
    if (external(a.buffer_view) || (a.is_sparse && (external(a.sparse.indices_buffer_view) ||
                                                    external(a.sparse.values_buffer_view))))
      return false;
  }
  const auto threshold = Setting("ALLOY3D_MODEL_CACHE_MIN_GEOMETRY_BYTES", 256u << 10);
  if (!threshold)
    return true;
  size_t            estimate = 0;
  std::vector<bool> seen(data.accessors_count);
  auto              count = [&](const cgltf_accessor *a, size_t width)
  {
    if (!a || seen[a - data.accessors])
      return;
    seen[a - data.accessors] = true;
    estimate += std::min<size_t>(a->count, UINT32_MAX) * width;
  };
  EachTriangle(data,
               [&](const cgltf_primitive &p)
               {
                 count(FindAttribute(p, cgltf_attribute_type_position), Stride(HasSkin(p)));
                 count(p.indices, 2);
                 return estimate < threshold;
               });
  return estimate >= threshold;
}

// Only for non-indexed, non-morphed rigid streams. Compare the wire bytes,
// not the padded SIMD objects. Keep first occurrence order and rewrite each
// corner in place; no triangle or attribute can move across a material seam.
size_t ShareVertices(uint8_t *vertices, std::span<uint32_t> indices)
{
  constexpr size_t      stride = Stride(false);
  std::vector<uint32_t> table(std::bit_ceil(indices.size() * 2), UINT32_MAX);
  const size_t          mask = table.size() - 1;
  size_t                kept = 0;
  for (auto &index : indices)
  {
    auto  *src  = vertices + index * stride;
    auto   key  = std::string_view(reinterpret_cast<const char *>(src), stride);
    size_t slot = std::hash<std::string_view>{}(key) & mask;
    // Bound work even for pathological input. On overflow keep a duplicate.
    uint32_t match = UINT32_MAX;
    for (size_t probe = 0; probe < 16; ++probe)
    {
      auto &candidate = table[slot];
      if (candidate == UINT32_MAX)
      {
        candidate = static_cast<uint32_t>(kept);
        break;
      }
      if (memcmp(src, vertices + candidate * stride, stride) == 0)
      {
        match = candidate;
        break;
      }
      slot = (slot + probe + 1) & mask;
    }
    if (match != UINT32_MAX)
      index = match;
    else
    {
      if (index != kept)
        memcpy(vertices + kept * stride, src, stride);
      index = static_cast<uint32_t>(kept++);
    }
  }
  return kept;
}

// Remap the final index stream without reordering any triangle or corner.
// A destination belongs to the record currently at that slot. Swapping the
// record and its destination together fixes one slot per swap, even if a
// cycle ends at an unreferenced vertex. Only the referenced prefix is saved.
size_t OptimizeVertexFetch(uint8_t *vertices, size_t count, std::span<uint32_t> indices)
{
  constexpr size_t      stride = Stride(false);
  std::vector<uint32_t> destination(count, UINT32_MAX);
  uint32_t              used = 0;
  for (auto &index : indices)
  {
    auto &slot = destination[index];
    if (slot == UINT32_MAX)
      slot = used++;
    index = slot;
  }

  for (size_t i = 0; i < count; ++i)
  {
    while (destination[i] != UINT32_MAX && destination[i] != i)
    {
      const auto target = destination[i];
      auto      *src    = vertices + i * stride;
      std::swap_ranges(src, src + stride, vertices + target * stride);
      std::swap(destination[i], destination[target]);
    }
  }
  return used;
}

bool Pack(const cgltf_data &data, bool standalone, const Digest &digest, Buffer &out,
          ConvertOptions options = {})
{
  // Cache files hold no scene. Only the explicit converter rewrites GLB metadata.
  Buffer compact;
  Bytes  scene;
  if (standalone)
  {
    compact = CompactScene(data);
    scene   = compact.empty() ? Bytes(static_cast<const uint8_t *>(data.file_data), data.file_size)
                              : Bytes(compact);
  }
  const auto sourceSize = static_cast<uint32_t>(scene.size());
  if (sourceSize > MaxBytes - Header)
    return false;
  out.resize(Header + sourceSize);
  uint32_t header[] = {Magic, Version, sourceSize};
  memcpy(out.data(), header, 12);
  memcpy(out.data() + 12, digest.data(), digest.size());
  if (sourceSize)
    memcpy(out.data() + Header, scene.data(), sourceSize);

  auto append = [&](const cgltf_primitive &p)
  {
    Geometry   g;
    const bool skin = HasSkin(p);
    if (!Build(p, skin, g))
      return false;
    size_t count = g.vertices.size(), n = g.indices.size();
    if (g.first > UINT32_MAX || count > UINT32_MAX || n > UINT32_MAX)
      return false;
    size_t length = 12 + count * Stride(skin) + n * Width(count);
    if (length + Trailer > MaxBytes - out.size())
      return false;
    const size_t start = out.size();
    out.resize(start + length);
    auto *dst = out.data() + start;
    auto  put = [&](const void *value, size_t size)
    {
      memcpy(dst, value, size);
      dst += size;
    };
    uint32_t info[] = {uint32_t(g.first), uint32_t(count), uint32_t(n)};
    put(info, 12);
    for (auto &v : g.vertices)
    {
      put(&v.position, 12);
      put(&v.normal, 12);
      put(&v.texcoord, 8);
      put(&v.color, 8);
      put(&v.tangent, 16);
      if (skin)
      {
        put(&v.joints, 16);
        put(&v.weights, 16);
      }
    }
    auto *vertices = out.data() + start + sizeof(info);
    if (options.shareVertices && !p.indices && !skin && !p.targets_count)
      count = ShareVertices(vertices, g.indices);

    // Only the explicit converter changes static OPAQUE records. Fetch order
    // depends on the final triangle order; sharing alone already uses it.
    if ((options.optimizeVertexCache || options.optimizeVertexFetch) && !skin && !p.targets_count &&
        (!p.material || p.material->alpha_mode == cgltf_alpha_mode_opaque))
    {
      const bool reordered = options.optimizeVertexCache && (p.indices || count < n) &&
                             OptimizeVertexCache(g.indices, count);
      if (options.optimizeVertexFetch && (p.indices || reordered))
        count = OptimizeVertexFetch(vertices, count, g.indices);
    }
    if (count != g.vertices.size())
    {
      info[1] = static_cast<uint32_t>(count);
      memcpy(out.data() + start, info, sizeof(info));
      dst = vertices + count * Stride(skin);
    }
    for (auto index : g.indices)
      put(&index, Width(count));
    out.resize(dst - out.data());
    return true;
  };
  if (!EachTriangle(data, append))
    return false;
  auto checksum = Checksum(out);
  out.resize(out.size() + Trailer);
  memcpy(out.data() + out.size() - Trailer, &checksum, Trailer);
  return true;
}

Digest SourceHash(const cgltf_data &data)
{
  // Local, disposable cache only. A different libc++ hash implementation
  // simply gives a cache miss. Do not use this as an authenticity check.
  std::string_view content(static_cast<const char *>(data.file_data), data.file_size);
  uint64_t         hash = std::hash<std::string_view>{}(content);
  uint32_t         size = static_cast<uint32_t>(content.size());
  uint32_t         crc  = Checksum({static_cast<const uint8_t *>(data.file_data), size});
  Digest           key;
  memcpy(key.data(), &hash, 8);
  memcpy(key.data() + 8, &size, 4);
  memcpy(key.data() + 12, &crc, 4);
  return key;
}
} // namespace

bool Document::index(Bytes records)
{
  std::unordered_map<const cgltf_primitive *, Bytes> parts;
  auto                                               consume = [&](const cgltf_primitive &p)
  {
    auto *positions = FindAttribute(p, cgltf_attribute_type_position);
    if (!positions || records.size() < 12)
      return false;
    size_t first = Word(records, 0), count = Word(records, 4), n = Word(records, 8);
    if (!count || first + count > positions->count || !n || n % 3 ||
        n != (p.indices ? p.indices->count : positions->count))
      return false;
    const size_t offset = 12 + count * Stride(HasSkin(p));
    const size_t width  = Width(count);
    const size_t size   = offset + n * width;
    if (size > records.size())
      return false;
    for (size_t i = offset; i < size; i += width)
    {
      if (width == 4)
      {
        if (Word(records, i) >= count)
          return false;
      }
      else
      {
        uint16_t value;
        memcpy(&value, records.data() + i, 2);
        if (value >= count)
          return false;
      }
    }
    parts.emplace(&p, records.first(size));
    records = records.subspan(size);
    return true;
  };
  if (!EachTriangle(*data_, consume) || !records.empty())
    return false;
  records_ = std::move(parts);
  return true;
}

bool Document::geometry(const cgltf_primitive &p, const cgltf_skin *skin, Geometry &out) const
{
  out = {};
  out.hasTangents = FindAttribute(p, cgltf_attribute_type_tangent) != nullptr;
  auto found = records_.find(&p);
  if (found == records_.end())
  {
    if (!Build(p, skin != nullptr, out))
      return false;
    if (skin)
      for (const auto &v : out.vertices)
        if (simd_reduce_max(v.joints) >= skin->joints_count)
          return false;
    return true;
  }
  const Bytes record = found->second;
  out.first          = Word(record, 0);
  size_t count       = Word(record, 4);
  out.vertices.resize(count);
  out.indices.resize(Word(record, 8));
  auto *src  = record.data() + 12;
  auto  take = [&](void *value, size_t size)
  {
    memcpy(value, src, size);
    src += size;
  };
  const bool rigged = HasSkin(p);
  for (auto &v : out.vertices)
  {
    take(&v.position, 12);
    take(&v.normal, 12);
    take(&v.texcoord, 8);
    take(&v.color, 8);
    take(&v.tangent, 16);
    if (rigged)
    {
      if (!skin)
        src += 32;
      else
      {
        take(&v.joints, 16);
        take(&v.weights, 16);
        if (simd_reduce_max(v.joints) >= skin->joints_count)
          return false;
      }
    }
  }
  if (Width(count) == 4)
    take(out.indices.data(), out.indices.size() * 4);
  else
    for (auto &index : out.indices)
    {
      uint16_t value;
      take(&value, 2);
      index = value;
    }
  return true;
}

Document::Document(const std::filesystem::path &path, bool useCache)
{
  const bool standalone = [[NSString stringWithUTF8String:path.extension().c_str()].lowercaseString
      isEqualToString:@".a3m"];
  cgltf_options options = {};
  cgltf_data   *parsed  = nullptr;
  Bytes         scene, records;
  if (standalone)
  {
    if (!Unpack(ReadFile(path, storage_), true, {}, scene, records) ||
        cgltf_parse(&options, scene.data(), scene.size(), &parsed) != cgltf_result_success)
      return;
  }
  else if (cgltf_parse_file(&options, path.c_str(), &parsed) != cgltf_result_success)
    return;
  std::unique_ptr<cgltf_data, decltype(&cgltf_free)> owner(parsed, cgltf_free);
  if (standalone && !Internal(*parsed))
    return;
  if (cgltf_load_buffers(&options, parsed, path.c_str()) != cgltf_result_success ||
      cgltf_validate(parsed) != cgltf_result_success)
    return;
  data_ = parsed;
  if (standalone)
  {
    if (!index(records))
    {
      data_ = nullptr;
      return;
    }
  }
  else if (const char *directory = std::getenv("ALLOY3D_MODEL_CACHE_DIR");
           useCache && directory && *directory && Cacheable(*parsed) &&
           Setting("ALLOY3D_MODEL_CACHE_MAX_BYTES", MaxBytes) > 0)
  {
    const auto      digest = SourceHash(*parsed);
    const auto      file   = std::filesystem::path(directory) / Key(digest);
    std::error_code ec;
    std::filesystem::create_directories(file.parent_path(), ec);
    if (!ec)
    {
      cacheHit_ = Unpack(ReadFile(file, storage_), false, digest, scene, records) && index(records);
      if (!cacheHit_ && Pack(*parsed, false, digest, generated_))
      {
        records = Bytes(generated_).subspan(Header, generated_.size() - Header - Trailer);
        if (index(records))
          Store(file, generated_, Setting("ALLOY3D_MODEL_CACHE_MAX_BYTES", MaxBytes));
      }
    }
  }
  owner.release();
}

Document::~Document()
{
  if (data_)
    cgltf_free(data_);
  [storage_ release];
}

bool Convert(const std::filesystem::path &input, const std::filesystem::path &output,
             ConvertOptions options)
{
  std::error_code ec;
  if (std::filesystem::equivalent(input, output, ec))
    return false;
  Document doc(input, false);
  auto    *data = doc.get();
  if (!data || !data->file_data || !Internal(*data) || data->file_size > MaxBytes)
    return false;
  Buffer bytes;
  return Pack(*data, true, {}, bytes, options) && Save(output, bytes);
}
} // namespace alloy3d::a3m
