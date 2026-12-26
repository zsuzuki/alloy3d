#pragma once

#include <arm_neon.h>
#include <simd/simd.h>
#include "cgltf.h"
#include <filesystem>
#include <span>
#include <unordered_map>
#include <vector>

@class NSData;

namespace alloy3d::a3m
{
// Runtime layout only. The wire format never contains native structure padding.
struct Vertex
{
  simd_float3 position;
  simd_float3 normal;
  simd_float2 texcoord;
  simd_uint4  joints;
  simd_float4 weights;
  float16x4_t color;
  simd_float4 tangent;
};

struct Geometry
{
  size_t                first = 0;
  bool                  hasTangents = false;
  std::vector<Vertex>   vertices;
  std::vector<uint32_t> indices;
};

simd_float4 MaterialBaseColor(const cgltf_material *material);
// Empty means retain the original scene (unsupported layout or no size benefit).
std::vector<uint8_t> CompactScene(const cgltf_data &data);
struct ConvertOptions
{
  bool shareVertices = false;
  bool optimizeVertexCache = false;
  bool optimizeVertexFetch = false;
};
bool Convert(const std::filesystem::path &input, const std::filesystem::path &output,
             ConvertOptions options = {});

class Document
{
public:
  explicit Document(const std::filesystem::path &path, bool useCache = true);
  ~Document();
  Document(const Document &)              = delete;
  Document   &operator=(const Document &) = delete;
  cgltf_data *get() const { return data_; }
  bool        cached() const { return cacheHit_; }
  bool geometry(const cgltf_primitive &primitive, const cgltf_skin *skin, Geometry &out) const;

private:
  using Bytes = std::span<const uint8_t>;
  bool                                               index(Bytes records);
  cgltf_data                                        *data_     = nullptr;
  bool                                               cacheHit_ = false;
  NSData                                            *storage_  = nullptr;
  std::vector<uint8_t>                               generated_;
  std::unordered_map<const cgltf_primitive *, Bytes> records_;
};
} // namespace alloy3d::a3m
