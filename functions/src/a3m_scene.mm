// Offline only. The v1 reader needs the original accessor numbers and counts,
// but does not need a second copy of the geometry it reads from A3M records.
#include "a3m.h"
#import <Foundation/Foundation.h>
#include <cstring>
#include <string_view>

namespace alloy3d::a3m
{
namespace
{
// Only remove accessors whose every known consumer reads an A3M record.
// In particular a POSITION stream can also be used as a morph delta.
std::vector<bool> RedundantAccessors(const cgltf_data &data)
{
  std::vector<bool> geometry(data.accessors_count), keep(data.accessors_count);
  auto              mark = [&](std::vector<bool> &flags, const cgltf_accessor *a)
  {
    if (a)
      flags[a - data.accessors] = true;
  };
  for (size_t i = 0; i < data.meshes_count; ++i)
  {
    const auto &mesh = data.meshes[i];
    for (size_t j = 0; j < mesh.primitives_count; ++j)
    {
      const auto &p     = mesh.primitives[j];
      auto       &flags = p.type == cgltf_primitive_type_triangles ? geometry : keep;
      mark(flags, p.indices);
      for (size_t k = 0; k < p.attributes_count; ++k)
        mark(flags, p.attributes[k].data);
      for (size_t k = 0; k < p.targets_count; ++k)
        for (size_t a = 0; a < p.targets[k].attributes_count; ++a)
          mark(keep, p.targets[k].attributes[a].data);
    }
  }
  for (size_t i = 0; i < data.skins_count; ++i)
    mark(keep, data.skins[i].inverse_bind_matrices);
  for (size_t i = 0; i < data.animations_count; ++i)
    for (size_t j = 0; j < data.animations[i].samplers_count; ++j)
    {
      mark(keep, data.animations[i].samplers[j].input);
      mark(keep, data.animations[i].samplers[j].output);
    }
  for (size_t i = 0; i < data.accessors_count; ++i)
    geometry[i] = geometry[i] && !keep[i] && !data.accessors[i].is_sparse;
  return geometry;
}

bool CanCompact(const cgltf_data &data)
{
  if (!data.bin || data.buffers_count != 1 || !data.buffer_views_count)
    return false;
  // Unknown extensions may reference a buffer or an accessor by number.
  for (size_t i = 0; i < data.extensions_used_count; ++i)
  {
    const std::string_view name = data.extensions_used[i];
    if (name != "KHR_materials_unlit" && name != "KHR_texture_transform" &&
        name != "KHR_materials_emissive_strength" && name != "KHR_lights_punctual" &&
        name != "KHR_mesh_quantization")
      return false;
  }
  return true;
}
} // namespace

std::vector<uint8_t> CompactScene(const cgltf_data &data)
{
  if (!CanCompact(data))
    return {};
  @autoreleasepool
  {
    const auto        redundant = RedundantAccessors(data);
    std::vector<bool> drop(data.buffer_views_count), keep(data.buffer_views_count);
    auto              mark = [&](std::vector<bool> &flags, const cgltf_buffer_view *view)
    {
      if (view)
        flags[view - data.buffer_views] = true;
    };
    for (size_t i = 0; i < data.accessors_count; ++i)
    {
      const auto &a = data.accessors[i];
      mark(redundant[i] ? drop : keep, a.buffer_view);
      if (a.is_sparse)
      {
        mark(keep, a.sparse.indices_buffer_view);
        mark(keep, a.sparse.values_buffer_view);
      }
    }
    for (size_t i = 0; i < data.images_count; ++i)
      mark(keep, data.images[i].buffer_view);
    NSData              *json = [NSData dataWithBytes:data.json length:data.json_size];
    NSMutableDictionary *doc =
        [NSJSONSerialization JSONObjectWithData:json
                                        options:NSJSONReadingMutableContainers
                                          error:nil];
    if (![doc isKindOfClass:[NSMutableDictionary class]])
      return {};
    NSArray        *accessors = doc[@"accessors"];
    NSMutableArray *views     = doc[@"bufferViews"];
    if (accessors.count != data.accessors_count || views.count != data.buffer_views_count)
      return {};
    for (size_t i = 0; i < data.accessors_count; ++i)
      if (redundant[i])
      {
        [accessors[i] removeObjectForKey:@"bufferView"];
        [accessors[i] removeObjectForKey:@"byteOffset"];
      }
    // Preserve view numbering. Unreferenced views alias a single zero word.
    std::vector<uint8_t> bin(4);
    for (size_t i = 0; i < data.buffer_views_count; ++i)
    {
      if (drop[i] && !keep[i])
      {
        views[i] = @{@"buffer" : @0, @"byteLength" : @4};
        continue;
      }
      const auto &v = data.buffer_views[i];
      if (v.offset > data.bin_size || v.size > data.bin_size - v.offset ||
          bin.size() + v.size > data.bin_size)
        return {};
      views[i][@"byteOffset"] = @(bin.size());
      auto *src               = static_cast<const uint8_t *>(data.bin) + v.offset;
      bin.insert(bin.end(), src, src + v.size);
      bin.resize((bin.size() + 3) & ~size_t(3));
    }
    doc[@"buffers"][0][@"byteLength"] = @(bin.size());
    NSData *meta                      = [NSJSONSerialization
        dataWithJSONObject:doc
                   options:NSJSONWritingSortedKeys | NSJSONWritingWithoutEscapingSlashes
                     error:nil];
    if (!meta)
      return {};
    const size_t padded = (meta.length + 3) & ~size_t(3);
    const size_t length = 28 + padded + bin.size();
    if (length >= data.file_size)
      return {};
    std::vector<uint8_t> scene(length, ' ');
    const uint32_t       header[] = {0x46546c67, 2, uint32_t(length), uint32_t(padded), 0x4e4f534a};
    const uint32_t       chunk[]  = {uint32_t(bin.size()), 0x004e4942};
    memcpy(scene.data(), header, 20);
    memcpy(scene.data() + 20, meta.bytes, meta.length);
    memcpy(scene.data() + 20 + padded, chunk, 8);
    memcpy(scene.data() + 28 + padded, bin.data(), bin.size());
    return scene;
  }
}
} // namespace alloy3d::a3m
