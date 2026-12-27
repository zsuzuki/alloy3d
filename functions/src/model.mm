//
// Copyright 2024 Y.Suzuki(wave.suzuki.z@gmail.com)
//
#include "shader_def.h"
#import <alloy3d/metal/model.h>
#include <alloy3d/metal/occlusion.h>

#include "a3m.h"

#import <Foundation/Foundation.h>
#import <MetalKit/MetalKit.h>
#import <ImageIO/ImageIO.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <arm_neon.h>
#include <CommonCrypto/CommonDigest.h>
#include <cmath>
#include <condition_variable>
#include <cstring>
#include <filesystem>
#include <limits>
#include <memory>
#include <mutex>
#include <numbers>
#include <string>
#include <string_view>
#include <type_traits>
#include <unordered_map>
#include <vector>

namespace
{
constexpr int NoIndex = -1;
uint64_t      NextShadowRevision()
{
  static std::atomic<uint64_t> serial{0};
  return serial.fetch_add(1, std::memory_order_relaxed) + 1;
}

// Models and their LODs often embed identical images. Keep a bounded cache of
// decoded Metal textures, with a single in-flight load per image/device/color
// space. Parts retain textures themselves, so cache eviction cannot invalidate
// an already loaded model.
struct TextureLoad {
  std::condition_variable ready;
  id<MTLTexture> texture = nil;
  bool complete = false;
  ~TextureLoad() { [texture release]; }
};

struct TextureCache {
  std::mutex mutex;
  NSCache<NSData *, id<MTLTexture>> *textures = [[NSCache alloc] init];
  size_t created = 0;
  // Weak references find textures still owned by live models after NSCache eviction.
  NSMapTable<NSData *, id<MTLTexture>> *liveTextures = [[NSMapTable alloc]
      initWithKeyOptions:NSPointerFunctionsStrongMemory
            valueOptions:NSPointerFunctionsWeakMemory capacity:0];
  std::unordered_map<std::string, std::shared_ptr<TextureLoad>> loading;
  // Keep only the latest device's queue. Concurrent loads own their reference
  // until the blit completes, even if a different device replaces the queue.
  id<MTLCommandQueue> mipQueue = nil;
  id<MTLCommandQueue> retainMipQueue(id<MTLDevice> device)
  {
    std::lock_guard lock(mutex);
    if (mipQueue.device != device)
    {
      [mipQueue release];
      mipQueue = [device newCommandQueue];
    }
    return [mipQueue retain];
  }

  TextureCache() { textures.totalCostLimit = 512ull * 1024 * 1024; }
};

TextureCache &SharedTextureCache()
{
  // The process-wide cache is intentionally not destroyed after AppKit exits.
  static auto *cache = new TextureCache;
  return *cache;
}

using GpuModelVertex = alloy3d::a3m::Vertex;
static_assert(sizeof(GpuModelVertex) == sizeof(VertexDataModel3D));

// Targets are shared across instances. Keep only nonzero deltas, including
// sparse accessors. Deltas apply in mesh space, before joint transforms.
struct MorphTarget
{
  struct Delta
  {
    uint32_t index;
    float x, y, z;
    simd_float3 value() const { return {x, y, z}; }
  };
  std::vector<Delta> position, normal, tangent;
  simd_float3 extent = {};
};

using MorphTargets = std::vector<MorphTarget>;

std::shared_ptr<const MorphTargets> ReadMorphTargets(const cgltf_primitive &primitive,
                                                     size_t first, size_t count)
{
  if (!primitive.targets_count)
    return {};
  auto targets = std::make_shared<MorphTargets>(primitive.targets_count);
  bool any = false;
  for (size_t t = 0; t < primitive.targets_count; ++t)
  {
    const auto &src = primitive.targets[t];
    auto &dst = (*targets)[t];
    for (size_t a = 0; a < src.attributes_count; ++a)
    {
      const auto &attr = src.attributes[a];
      if (!attr.data || attr.data->type != cgltf_type_vec3 || attr.data->count < first + count)
        continue;
      auto deltas = attr.type == cgltf_attribute_type_position ? &dst.position :
                    attr.type == cgltf_attribute_type_normal ? &dst.normal :
                    attr.type == cgltf_attribute_type_tangent ? &dst.tangent : nullptr;
      if (!deltas)
        continue;
      for (size_t i = 0; i < count; ++i)
      {
        float v[3];
        if (!cgltf_accessor_read_float(attr.data, first + i, v, 3) ||
            (!v[0] && !v[1] && !v[2]) || !std::isfinite(v[0]) ||
            !std::isfinite(v[1]) || !std::isfinite(v[2]))
          continue;
        any = true;
        deltas->push_back({uint32_t(i), v[0], v[1], v[2]});
        if (deltas == &dst.position)
          dst.extent = simd_max(dst.extent, simd_abs(deltas->back().value()));
      }
    }
  }
  return any ? targets : nullptr;
}

struct MorphPose
{
  std::shared_ptr<const MorphTargets> targets;
  size_t offset = 0;
  std::vector<float> weights;
  simd_float3 extent = {};
  bool active = false;

  bool update(const std::vector<float> &all)
  {
    if (offset > all.size() || weights.size() > all.size() - offset ||
        std::equal(weights.begin(), weights.end(), all.begin() + offset))
      return false;
    active = false;
    extent = simd_make_float3(0, 0, 0);
    for (size_t i = 0; i < weights.size(); ++i)
    {
      const auto &delta = (*targets)[i];
      const float w = weights[i] = all[offset + i];
      if (w && (!delta.position.empty() || !delta.normal.empty() || !delta.tangent.empty()))
      {
        active = true;
        extent += std::abs(w) * delta.extent;
      }
    }
    return true;
  }

  void apply(GpuModelVertex *vertices) const
  {
    for (size_t i = 0; i < weights.size(); ++i)
    {
      float w = weights[i];
      if (!w)
        continue;
      const auto &target = (*targets)[i];
      for (const auto &d : target.position)
        vertices[d.index].position += w * d.value();
      for (const auto &d : target.normal)
        vertices[d.index].normal += w * d.value();
      for (const auto &d : target.tangent)
        vertices[d.index].tangent.xyz += w * d.value();
    }
  }
};

// Per-frame pose contains only transform values, never names or hierarchy containers.
struct PoseData
{
  simd_float3   translation = simd_make_float3(0.0f, 0.0f, 0.0f);
  simd_float4   rotation    = simd_make_float4(0.0f, 0.0f, 0.0f, 1.0f);
  simd_float3   scale       = simd_make_float3(1.0f, 1.0f, 1.0f);
  simd_float4x4 matrix      = matrix_identity_float4x4;
  bool          hasMatrix   = false;
};

struct NodeData
{
  std::string name;
  int         parent = NoIndex;
  size_t      weightOffset = 0, weightCount = 0;
};

struct ElbowDriver
{
  int   arm, foreArm, elbow, armFold, foreFold;
  float offset, deepFlex;
};

struct SkinData
{
  std::vector<int>           joints;
  std::vector<simd_float4x4> inverseBindMatrices;
};

enum class AnimationPath
{
  Translation,
  Rotation,
  Scale,
  Weights,
};

struct AnimationSamplerData
{
  std::vector<float>       times;
  std::vector<simd_float4> values;
  cgltf_interpolation_type interpolation = cgltf_interpolation_type_linear;
};

struct AnimationChannelData
{
  int           samplerIndex = NoIndex;
  int           nodeIndex    = NoIndex;
  AnimationPath path         = AnimationPath::Translation;
};

struct AnimationClipData
{
  std::string                       name;
  float                             duration = 0.0f;
  std::vector<AnimationSamplerData> samplers;
  std::vector<AnimationChannelData> channels;
};

// Every node and every part belongs to exactly one partition. Each list
// retains the original relative order, including parent-before-child transforms.
struct PosePartition
{
  std::vector<int> nodes;
  std::vector<size_t> parts;
  std::vector<std::vector<size_t>> channelsByClip;
};
using PosePlan = std::array<PosePartition, alloy3d::JobSystem::Concurrency>;

// Immutable after loading, shared by independently animated model instances.
struct ModelAssetData
{
  std::vector<alloy3d::ModelLight3D>       lights;
  std::vector<alloy3d::ModelLightSwitch3D> switches;
  std::vector<std::vector<size_t>>         emitters;
  std::vector<NodeData>          nodes;
  std::vector<int>               transformOrder;
  std::vector<PoseData>          bindPose;
  std::vector<ElbowDriver>       elbows;
  std::vector<float>             bindWeights;
  std::vector<SkinData>          skins;
  std::vector<AnimationClipData> animations;
  std::unique_ptr<PosePlan>     posePlan;
};

void ReadLighting(ModelAssetData &asset, const cgltf_data *data, const cgltf_node *node)
{
  if (const auto *l = node->light)
  {
    using Type = alloy3d::PunctualType3D;
    Type type;
    switch (l->type)
    {
    case cgltf_light_type_point:
      type = Type::Point;
      break;
    case cgltf_light_type_spot:
      type = Type::Spot;
      break;
    case cgltf_light_type_directional:
      type = Type::Directional;
      break;
    default:
      return;
    }
    asset.lights.push_back({l->name ? l->name : (node->name ? node->name : ""),
                            size_t(node - data->nodes),
                            size_t(l - data->lights),
                            type,
                            {l->color[0], l->color[1], l->color[2]},
                            l->intensity,
                            l->range,
                            l->spot_inner_cone_angle,
                            l->spot_outer_cone_angle});
  }
  if (node->extras.data)
  {
    NSData *bytes = [NSData dataWithBytes:node->extras.data length:std::strlen(node->extras.data)];
    NSDictionary *extras = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nullptr];
    if ([extras isKindOfClass:NSDictionary.class] && [extras[@"interaction"] isEqual:@"toggle"] &&
        [extras[@"light"] isKindOfClass:NSString.class] &&
        [extras[@"emitter"] isKindOfClass:NSString.class])
      asset.switches.push_back({node->name ? node->name : "",
                                [extras[@"light"] UTF8String],
                                [extras[@"emitter"] UTF8String]});
  }
}

simd_float3 TransformPoint(const simd_float4x4 &m, simd_float3 p)
{
  auto v = simd_mul(m, simd_make_float4(p.x, p.y, p.z, 1.0f));
  return simd_make_float3(v.x, v.y, v.z);
}

simd_float3 TransformDirection(const simd_float4x4 &m, simd_float3 n)
{
  auto v = simd_mul(m, simd_make_float4(n.x, n.y, n.z, 0.0f));
  auto d = simd_make_float3(v.x, v.y, v.z);
  return simd_length_squared(d) > 0.000001f ? simd_normalize(d)
                                            : simd_make_float3(0.0f, 1.0f, 0.0f);
}

simd_float4 NormalizeQuat(simd_float4 q)
{
  auto len2 = q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w;
  if (len2 <= 0.000001f)
  {
    return simd_make_float4(0.0f, 0.0f, 0.0f, 1.0f);
  }
  return q / std::sqrt(len2);
}

simd_float4 LerpQuat(simd_float4 a, simd_float4 b, float t)
{
  auto dot = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w;
  if (dot < 0.0f)
  {
    b = -b;
  }
  return NormalizeQuat(a + (b - a) * t);
}

// glTF LINEAR rotation keys use the shortest arc. Clip blending retains its
// independent normalized linear interpolation.
simd_float4 SlerpQuat(simd_float4 a, simd_float4 b, float t)
{
  float cosine = simd_dot(a, b);
  if (cosine < 0)
  {
    b = -b;
    cosine = -cosine;
  }
  if (cosine > .995f)
  {
    // First-order expansion of sin(t*A)/(sin(t*A)+sin((1-t)*A)) in 1-cos(A).
    // Avoid trig for small rotations while correcting normalized lerp's speed.
    t += t * (1 - t) * (1 - 2 * t) * ((1 - cosine) / 3);
    return NormalizeQuat(a + (b - a) * t);
  }
  const float angle = std::acos(cosine);
  return NormalizeQuat(a * std::sin((1 - t) * angle) + b * std::sin(t * angle));
}

simd_float4x4 MatrixFromCgltf(const cgltf_float *m)
{
  return simd_matrix(simd_make_float4(m[0], m[1], m[2], m[3]),
                     simd_make_float4(m[4], m[5], m[6], m[7]),
                     simd_make_float4(m[8], m[9], m[10], m[11]),
                     simd_make_float4(m[12], m[13], m[14], m[15]));
}

simd_float4x4 MatrixFromTRS(simd_float3 translation, simd_float4 rotation, simd_float3 scale)
{
  auto q = NormalizeQuat(rotation);
  auto x = q.x;
  auto y = q.y;
  auto z = q.z;
  auto w = q.w;

  auto x2 = x + x;
  auto y2 = y + y;
  auto z2 = z + z;
  auto xx = x * x2;
  auto xy = x * y2;
  auto xz = x * z2;
  auto yy = y * y2;
  auto yz = y * z2;
  auto zz = z * z2;
  auto wx = w * x2;
  auto wy = w * y2;
  auto wz = w * z2;

  auto col0 = simd_make_float3(1.0f - yy - zz, xy + wz, xz - wy) * scale.x;
  auto col1 = simd_make_float3(xy - wz, 1.0f - xx - zz, yz + wx) * scale.y;
  auto col2 = simd_make_float3(xz + wy, yz - wx, 1.0f - xx - yy) * scale.z;

  return simd_matrix(simd_make_float4(col0, 0.0f),
                     simd_make_float4(col1, 0.0f),
                     simd_make_float4(col2, 0.0f),
                     simd_make_float4(translation.x, translation.y, translation.z, 1.0f));
}

int NodeIndex(const cgltf_data *data, const cgltf_node *node)
{
  if (data == nullptr || node == nullptr || node < data->nodes ||
      node >= data->nodes + data->nodes_count)
  {
    return NoIndex;
  }
  return static_cast<int>(node - data->nodes);
}

int SkinIndex(const cgltf_data *data, const cgltf_skin *skin)
{
  if (data == nullptr || skin == nullptr || skin < data->skins ||
      skin >= data->skins + data->skins_count)
  {
    return NoIndex;
  }
  return static_cast<int>(skin - data->skins);
}


// Image URIs are local assets, resolved relative to the actual GLB file.
// A models/assets ancestor is the sharing boundary; otherwise use the GLB folder.
struct TextureSources {
  bool failed = false;
  std::filesystem::path directory, root;
  std::unordered_map<const cgltf_image *, NSData *> images;
  // These references live only for this GLB load, which uses a single device.
  std::unordered_map<const cgltf_image *, std::array<id<MTLTexture>, 2>> decoded;
  MTKTextureLoader *loader = nil;
  explicit TextureSources(const std::filesystem::path &modelPath) {
    std::error_code error;
    auto actual = std::filesystem::canonical(modelPath, error);
    if (error) return;
    directory = root = actual.parent_path();
    for (auto p = directory; !p.empty(); p = p.parent_path()) {
      if (p.filename() == "models" || p.filename() == "assets") { root = p; break; }
      if (p == p.parent_path()) break;
    }
  }
  ~TextureSources()
  {
    for (auto &[image, bytes] : images) [bytes release];
    for (auto &[image, variants] : decoded)
      for (auto texture : variants) [texture release];
    [loader release];
  }
  NSData *external(const cgltf_image *image) {
    if (auto found = images.find(image); found != images.end()) return found->second;
    NSData *bytes = nil;
    do {
      if (!image->uri || directory.empty() || root == root.root_path()) break;
      NSString *encoded = [NSString stringWithUTF8String:image->uri];
      NSString *decoded = [encoded stringByRemovingPercentEncoding];
      NSData *utf8 = [decoded dataUsingEncoding:NSUTF8StringEncoding];
      if (!utf8.length) break;
      std::string uri(static_cast<const char *>(utf8.bytes), utf8.length);
      if (uri.find('\0') != std::string::npos || uri.find_first_of(":\\?#") != std::string::npos) break;
      std::filesystem::path relative(uri);
      if (relative.is_absolute() || relative.has_root_name()) break;
      std::error_code error;
      auto resolved = std::filesystem::canonical(directory / relative, error);
      if (error) break;
      auto target = resolved.begin();
      bool contained = true;
      for (const auto &component : root) {
        if (target == resolved.end() || *target++ != component) { contained = false; break; }
      }
      if (!contained || !std::filesystem::is_regular_file(resolved, error) || error) break;
      auto extension = [[NSString stringWithUTF8String:resolved.extension().c_str()] lowercaseString];
      if (![extension isEqualToString:@".png"] && ![extension isEqualToString:@".jpg"] &&
          ![extension isEqualToString:@".jpeg"]) break;
      auto size = std::filesystem::file_size(resolved, error);
      if (error || !size || size > 128ull * 1024 * 1024) break;
      bytes = [[NSData alloc] initWithContentsOfFile:[NSString stringWithUTF8String:resolved.c_str()]
                                            options:NSDataReadingMappedIfSafe error:nil];
    } while (false);
    if (!bytes) NSLog(@"Rejected or missing local glTF image URI: %s", image->uri ? image->uri : "");
    images.emplace(image, bytes);
    return bytes;
  }
};

// MetalKit rejects some valid 1/2/4-bit indexed PNGs. Expand only this
// unsupported opaque format, retaining its RGB base color space so data-map
// components are not converted. The normal fast path and encoded-byte cache
// identity remain unchanged.
CGImageRef ExpandOpaqueIndexedImage(NSData *data)
{
  auto source = CGImageSourceCreateWithData((__bridge CFDataRef)data, nullptr);
  if (!source) return nullptr;
  auto image = CGImageSourceCreateImageAtIndex(source, 0, nullptr);
  CFRelease(source);
  if (!image) return nullptr;
  auto space = CGImageGetColorSpace(image);
  auto base = space ? CGColorSpaceGetBaseColorSpace(space) : nullptr;
  const size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
  CGImageRef result = nullptr;
  const size_t depth = CGImageGetBitsPerComponent(image);
  if (space && CGColorSpaceGetModel(space) == kCGColorSpaceModelIndexed &&
      base && CGColorSpaceGetModel(base) == kCGColorSpaceModelRGB &&
      CGImageGetAlphaInfo(image) == kCGImageAlphaNone && width && height &&
      (depth == 1 || depth == 2 || depth == 4 || depth == 8) &&
      width <= std::numeric_limits<size_t>::max() / 4 &&
      height <= (128ull * 1024 * 1024) / (width * 4)) {
    // Expand palette indices directly. Drawing through a bitmap context can
    // transform data-map RGB values; these bytes must remain exact.
    const size_t colors = CGColorSpaceGetColorTableCount(space);
    std::vector<uint8_t> palette(colors * 3), rgba(width * height * 4);
    CGColorSpaceGetColorTable(space, palette.data());
    auto pixels = CGDataProviderCopyData(CGImageGetDataProvider(image));
    const size_t stride = CGImageGetBytesPerRow(image);
    bool valid = pixels && stride >= (width * depth + 7) / 8 &&
                 stride && height <= size_t(CFDataGetLength(pixels)) / stride;
    if (valid) {
      const auto *input = CFDataGetBytePtr(pixels);
      for (size_t y = 0; y < height && valid; ++y)
        for (size_t x = 0; x < width; ++x) {
          const size_t index = (input[y * stride + x * depth / 8] >>
                               (8 - depth - (x * depth % 8))) & ((1u << depth) - 1);
          if (index >= colors) { valid = false; break; }
          auto *out = rgba.data() + (y * width + x) * 4;
          std::memcpy(out, palette.data() + index * 3, 3); out[3] = 255;
        }
      if (valid) {
        auto bytes = CFDataCreate(nullptr, rgba.data(), rgba.size());
        auto provider = CGDataProviderCreateWithCFData(bytes);
        result = CGImageCreate(width, height, 8, 32, width * 4, base,
                              CGBitmapInfo(kCGImageAlphaLast) | kCGBitmapByteOrder32Big,
                              provider, nullptr, false, kCGRenderingIntentDefault);
        CGDataProviderRelease(provider); CFRelease(bytes);
      }
    }
    if (pixels) CFRelease(pixels);
  }
  CGImageRelease(image);
  return result;
}

id<MTLTexture> LoadImage(const cgltf_image *image, id<MTLDevice> device, bool srgb,
                         TextureSources &sources)
{
  const uint8_t *bufferData = nullptr;
  NSUInteger byteCount = 0;
  if (auto *view = image->buffer_view) {
    auto *bufferBase = view->buffer ? static_cast<const uint8_t *>(view->buffer->data) : nullptr;
    bufferData = view->data ? static_cast<const uint8_t *>(view->data)
                           : bufferBase ? bufferBase + view->offset : nullptr;
    byteCount = view->size;
  } else {
    NSData *bytes = sources.external(image);
    bufferData = static_cast<const uint8_t *>(bytes.bytes);
    byteCount = bytes.length;
  }
  if (!bufferData || !byteCount || byteCount > std::numeric_limits<CC_LONG>::max()) return nil;

  std::array<uint8_t, CC_SHA256_DIGEST_LENGTH + sizeof(uintptr_t) + 1> keyBytes{};
  CC_SHA256(bufferData, static_cast<CC_LONG>(byteCount), keyBytes.data());
  uintptr_t deviceAddress = reinterpret_cast<uintptr_t>(device);
  std::memcpy(keyBytes.data() + CC_SHA256_DIGEST_LENGTH, &deviceAddress, sizeof(deviceAddress));
  keyBytes.back() = srgb ? 1 : 0;
  NSData *key = [NSData dataWithBytes:keyBytes.data() length:keyBytes.size()];
  std::string loadingKey(reinterpret_cast<const char *>(keyBytes.data()), keyBytes.size());
  auto &cache = SharedTextureCache();
  std::shared_ptr<TextureLoad> pending;
  {
    std::unique_lock lock(cache.mutex);
    id<MTLTexture> existing = [cache.textures objectForKey:key];
    if (!existing) {
      existing = [cache.liveTextures objectForKey:key];
      if (existing) [cache.textures setObject:existing forKey:key cost:existing.allocatedSize];
    }
    if (existing) return [existing retain];
    if (auto it = cache.loading.find(loadingKey); it != cache.loading.end())
    {
      pending = it->second;
      pending->ready.wait(lock, [&] { return pending->complete; });
      return [pending->texture retain];
    }
    pending = std::make_shared<TextureLoad>();
    cache.loading.emplace(loadingKey, pending);
  }

  NSData       *data    = [NSData dataWithBytesNoCopy:const_cast<uint8_t *>(bufferData) length:byteCount freeWhenDone:NO];
  if (!sources.loader)
    sources.loader = [[MTKTextureLoader alloc] initWithDevice:device];
  NSError      *error   = nil;
  NSDictionary *options = @{
    MTKTextureLoaderOptionSRGB : @(srgb),
    MTKTextureLoaderOptionAllocateMipmaps : @YES,
  };
  id<MTLTexture> tex = [sources.loader newTextureWithData:data options:options error:&error];
  if (!tex) {
    auto expanded = ExpandOpaqueIndexedImage(data);
    if (expanded) {
      // MetalKit's CGImage path can ignore OptionSRGB for a device RGB
      // image. Upload the exact expanded bytes in the requested GPU format.
      auto rgba = CGDataProviderCopyData(CGImageGetDataProvider(expanded));
      auto descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
          srgb ? MTLPixelFormatRGBA8Unorm_sRGB : MTLPixelFormatRGBA8Unorm
          width:CGImageGetWidth(expanded) height:CGImageGetHeight(expanded) mipmapped:YES];
      descriptor.storageMode = MTLStorageModeShared;
      descriptor.usage = MTLTextureUsageShaderRead;
      if (rgba) {
        tex = [device newTextureWithDescriptor:descriptor];
        [tex replaceRegion:MTLRegionMake2D(0, 0, descriptor.width, descriptor.height)
               mipmapLevel:0 withBytes:CFDataGetBytePtr(rgba)
               bytesPerRow:CGImageGetBytesPerRow(expanded)];
        CFRelease(rgba);
      }
      CGImageRelease(expanded);
    }
  }
  if (tex == nil && error != nil)
  {
    NSLog(@"Failed to load glTF texture: %@", error);
  }
  // Generate only when lower levels exist: the loader's GenerateMipmaps option
  // submits an invalid blit for 1x1 images with Metal API Validation enabled.
  // This synchronous load completes generation before any render queue uses it.
  if (tex.mipmapLevelCount > 1)
  {
    auto queue    = cache.retainMipQueue(device);
    auto commands = [queue commandBuffer];
    auto blit     = [commands blitCommandEncoder];
    [blit generateMipmapsForTexture:tex];
    [blit endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    if (!blit || commands.status != MTLCommandBufferStatusCompleted)
    {
      NSLog(@"Failed to generate glTF texture mipmaps: %@", commands.error);
      [tex release];
      tex = nil;
    }
    [queue release];
  }
  {
    std::lock_guard lock(cache.mutex);
    pending->texture = [tex retain];
    pending->complete = true;
    if (tex != nil) {
      // Bound dead-key metadata as well; this index never retains GPU textures.
      if (cache.liveTextures.count > 1024) {
        for (NSData *oldKey in cache.liveTextures.keyEnumerator.allObjects)
          if (![cache.liveTextures objectForKey:oldKey]) [cache.liveTextures removeObjectForKey:oldKey];
      }
      [cache.liveTextures setObject:tex forKey:key];
      [cache.textures setObject:tex forKey:key cost:tex.allocatedSize];
      ++cache.created;
    }
    cache.loading.erase(loadingKey);
  }
  pending->ready.notify_all();
  return tex;
}

id<MTLTexture> LoadModelTexture(cgltf_texture *texture, id<MTLDevice> device, bool srgb,
                               TextureSources &sources)
{
  if (!texture)
    return nil;
  if (!texture->image)
  {
    sources.failed = true;
    return nil;
  }
  // Repeated materials can skip hashing the same bytes and locking the global cache.
  auto &cached = sources.decoded[texture->image][srgb];
  if (!cached)
    cached = LoadImage(texture->image, device, srgb, sources);
  if (!cached)
    sources.failed = true;
  return [cached retain];
}

template <bool Rotation = false>
simd_float4 SampleChannel(const AnimationSamplerData &sampler, float time,
                         size_t offset = 0, size_t stride = 1)
{
  const auto &times  = sampler.times;
  auto valueAt = [&](size_t i) { return sampler.values[i * stride + offset]; };
  const bool  cubic  = sampler.interpolation == cgltf_interpolation_type_cubic_spline;
  // glTF cubic keys store [incoming tangent, value, outgoing tangent].
  auto key = [&](size_t i) { return valueAt(cubic ? 3 * i + 1 : i); };
  auto finish = [](simd_float4 value) { return Rotation ? NormalizeQuat(value) : value; };
  if (time <= times.front())
    return finish(key(0));
  if (time >= times.back())
    return finish(key(times.size() - 1));

  const auto i1 = static_cast<size_t>(std::upper_bound(times.begin(), times.end(), time) - times.begin());
  const auto i0 = i1 - 1;
  if (sampler.interpolation == cgltf_interpolation_type_step)
    return finish(valueAt(i0));

  const float dt = times[i1] - times[i0];
  const float t  = (time - times[i0]) / dt;
  if (cubic)
  {
    // Tangents are derivatives per second. Interpolate the authored quaternion
    // components without flipping signs, then normalize the result.
    const float t2 = t * t, t3 = t2 * t;
    const auto  a = key(i0), b = key(i1);
    return finish((2 * t3 - 3 * t2 + 1) * a + ((t3 - 2 * t2 + t) * dt) * valueAt(3 * i0 + 2) +
                  (3 * t2 - 2 * t3) * b + ((t3 - t2) * dt) * valueAt(3 * i1));
  }
  if constexpr (Rotation)
    return SlerpQuat(valueAt(i0), valueAt(i1), t);
  return valueAt(i0) + (valueAt(i1) - valueAt(i0)) * t;
}

// Resolve local sibling names only once. A malformed binding never changes a pose.
std::vector<ElbowDriver> BuildElbowDrivers(const cgltf_data *data)
{
  std::vector<ElbowDriver> drivers;
  for (size_t i = 0; i < data->nodes_count; ++i)
  {
    const auto &arm = data->nodes[i];
    if (!arm.extras.data || arm.children_count < 4)
      continue;
    NSData *bytes = [NSData dataWithBytes:arm.extras.data length:std::strlen(arm.extras.data)];
    NSDictionary *extras = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nullptr];
    if (![extras isKindOfClass:NSDictionary.class])
      continue;
    NSDictionary *spec = extras[@"alloy3dElbowV1"];
    if (![spec isKindOfClass:NSDictionary.class])
      continue;
    NSNumber *offset = spec[@"offset"];
    if (![offset isKindOfClass:NSNumber.class] ||
        CFGetTypeID((CFTypeRef)offset) == CFBooleanGetTypeID() ||
        !std::isfinite(offset.floatValue) || offset.floatValue < 0)
      continue;

    // The deep-flex correction is opt-in. Preserve the previous profile when absent.
    NSNumber *amount = spec[@"deepFlex"];
    float deepFlex = 0;
    if ([amount isKindOfClass:NSNumber.class] &&
        CFGetTypeID((CFTypeRef)amount) != CFBooleanGetTypeID() &&
        amount.floatValue >= 0 && amount.floatValue <= 1)
      deepFlex = amount.floatValue;

    std::array<int, 4> children;
    size_t             count = 0;
    for (NSString *key in @[ @"foreArm", @"elbow", @"armFold", @"foreFold" ])
    {
      NSString *name = spec[key];
      if (![name isKindOfClass:NSString.class] || !name.length)
        break;
      const cgltf_node *child = nullptr;
      for (size_t n = 0; n < arm.children_count; ++n)
      {
        auto candidate = arm.children[n];
        if (!candidate->name || ![name isEqualToString:@(candidate->name)])
          continue;
        if (child) // Ambiguous among these siblings.
        {
          child = nullptr;
          break;
        }
        child = candidate;
      }
      // Helpers are leaves, so the post-pass cannot invalidate descendants.
      if (!child || child->has_matrix || (count && child->children_count))
        break;
      const int index = NodeIndex(data, child);
      if (index == NoIndex ||
          std::find(children.begin(), children.begin() + count, index) != children.begin() + count)
        break;
      children[count++] = index;
    }
    if (count == children.size())
      drivers.push_back(
          {int(i), children[0], children[1], children[2], children[3], offset.floatValue, deepFlex});
  }
  return drivers;
}

std::vector<NodeData> BuildNodes(const cgltf_data *data, std::vector<PoseData> &bindPose,
                                 std::vector<float> &bindWeights)
{
  std::vector<NodeData> nodes(data->nodes_count);
  bindPose.resize(data->nodes_count);
  for (cgltf_size i = 0; i < data->nodes_count; i++)
  {
    const auto &src  = data->nodes[i];
    auto       &dst  = nodes[i];
    auto       &pose = bindPose[i];
    dst.name         = src.name != nullptr ? src.name : "";
    dst.parent       = NodeIndex(data, src.parent);
    if (src.mesh && src.mesh->primitives_count)
    {
      dst.weightOffset = bindWeights.size();
      dst.weightCount = src.mesh->primitives[0].targets_count;
      const float *weights = src.weights ? src.weights : src.mesh->weights;
      const size_t n = src.weights ? src.weights_count : src.mesh->weights_count;
      for (size_t j = 0; j < dst.weightCount; ++j)
        bindWeights.push_back(j < n && std::isfinite(weights[j]) ? weights[j] : 0.f);
    }
    if (src.has_translation)
    {
      pose.translation =
          simd_make_float3(src.translation[0], src.translation[1], src.translation[2]);
    }
    if (src.has_rotation)
    {
      pose.rotation =
          simd_make_float4(src.rotation[0], src.rotation[1], src.rotation[2], src.rotation[3]);
    }
    if (src.has_scale)
    {
      pose.scale = simd_make_float3(src.scale[0], src.scale[1], src.scale[2]);
    }
    if (src.has_matrix)
    {
      pose.matrix    = MatrixFromCgltf(src.matrix);
      pose.hasMatrix = true;
    }
  }
  return nodes;
}

std::vector<int> BuildTransformOrder(const std::vector<NodeData> &nodes)
{
  // cgltf_validate has checked for cycles. Preserve rig indices and order only
  // the computation, including nodes outside the active scene.
  std::vector<int> order;
  order.reserve(nodes.size());
  std::vector<bool> scheduled(nodes.size());
  for (size_t i = 0; i < nodes.size(); ++i)
  {
    if (scheduled[i])
      continue;
    const auto begin = order.size();
    for (int node = static_cast<int>(i); node != NoIndex && !scheduled[node]; node = nodes[node].parent)
    {
      scheduled[node] = true;
      order.push_back(node);
    }
    std::reverse(order.begin() + begin, order.end());
  }
  return order;
}

std::vector<SkinData> BuildSkins(const cgltf_data *data)
{
  std::vector<SkinData> skins(data->skins_count);
  for (cgltf_size skinIndex = 0; skinIndex < data->skins_count; skinIndex++)
  {
    const auto &src = data->skins[skinIndex];
    auto       &dst = skins[skinIndex];
    dst.joints.resize(src.joints_count, NoIndex);
    dst.inverseBindMatrices.resize(src.joints_count, matrix_identity_float4x4);

    for (cgltf_size jointIndex = 0; jointIndex < src.joints_count; jointIndex++)
    {
      dst.joints[jointIndex] = NodeIndex(data, src.joints[jointIndex]);
    }

    if (src.inverse_bind_matrices != nullptr)
    {
      for (cgltf_size i = 0; i < src.joints_count && i < src.inverse_bind_matrices->count; i++)
      {
        cgltf_float matrix[16] = {};
        if (cgltf_accessor_read_float(src.inverse_bind_matrices, i, matrix, 16))
        {
          dst.inverseBindMatrices[i] = MatrixFromCgltf(matrix);
        }
      }
    }
  }
  return skins;
}

std::vector<AnimationClipData> BuildAnimations(const cgltf_data *data, const std::vector<NodeData> &nodes)
{
  std::vector<AnimationClipData> clips;
  clips.reserve(data->animations_count);

  for (cgltf_size animationIndex = 0; animationIndex < data->animations_count; animationIndex++)
  {
    const auto &src = data->animations[animationIndex];
    auto       &dst = clips.emplace_back();
    dst.name        = src.name != nullptr ? src.name : "";
    dst.samplers.resize(src.samplers_count);

    for (cgltf_size samplerIndex = 0; samplerIndex < src.samplers_count; samplerIndex++)
    {
      const auto &srcSampler = src.samplers[samplerIndex];
      auto       &dstSampler = dst.samplers[samplerIndex];
      dstSampler.interpolation = srcSampler.interpolation;

      if (srcSampler.input != nullptr)
      {
        dstSampler.times.resize(srcSampler.input->count);
        for (cgltf_size i = 0; i < srcSampler.input->count; i++)
        {
          cgltf_float value = 0.0f;
          if (!cgltf_accessor_read_float(srcSampler.input, i, &value, 1) ||
              !std::isfinite(value) || value < 0 || (i && value <= dstSampler.times[i - 1]))
          {
            dstSampler.times.clear();
            break;
          }
          dstSampler.times[i] = value;
        }
      }

      if (dstSampler.times.empty())
        continue;
      dst.duration = std::max(dst.duration, dstSampler.times.back());
      if (srcSampler.output != nullptr)
      {
        dstSampler.values.resize(srcSampler.output->count);
        for (cgltf_size i = 0; i < srcSampler.output->count; i++)
        {
          cgltf_float values[4] = {};
          cgltf_accessor_read_float(srcSampler.output, i, values, 4);
          auto value = simd_make_float4(values[0], values[1], values[2], values[3]);
          // Only rotations use VEC4. Normalize once, even for shared samplers.
          if (srcSampler.output->type == cgltf_type_vec4 &&
              dstSampler.interpolation == cgltf_interpolation_type_linear)
            value = NormalizeQuat(value);
          dstSampler.values[i] = value;
        }
      }
    }

    dst.channels.reserve(src.channels_count);
    for (cgltf_size channelIndex = 0; channelIndex < src.channels_count; channelIndex++)
    {
      const auto &srcChannel = src.channels[channelIndex];
      auto        nodeIndex  = NodeIndex(data, srcChannel.target_node);
      if (nodeIndex == NoIndex || srcChannel.sampler == nullptr)
      {
        continue;
      }

      AnimationChannelData channel;
      channel.nodeIndex    = nodeIndex;
      channel.samplerIndex = static_cast<int>(srcChannel.sampler - src.samplers);
      switch (srcChannel.target_path)
      {
      case cgltf_animation_path_type_translation:
        channel.path = AnimationPath::Translation;
        break;
      case cgltf_animation_path_type_rotation:
        channel.path = AnimationPath::Rotation;
        break;
      case cgltf_animation_path_type_weights:
        if (!nodes[nodeIndex].weightCount || !srcChannel.sampler->output ||
            srcChannel.sampler->output->type != cgltf_type_scalar)
          continue;
        channel.path = AnimationPath::Weights;
        break;
      case cgltf_animation_path_type_scale:
        channel.path = AnimationPath::Scale;
        break;
      default:
        continue;
      }
      const auto &sampler = dst.samplers[channel.samplerIndex];
      const bool cubic = sampler.interpolation == cgltf_interpolation_type_cubic_spline;
      const size_t width = channel.path == AnimationPath::Weights ? nodes[nodeIndex].weightCount : 1;
      if (sampler.times.size() < (cubic ? 2u : 1u) ||
          sampler.values.size() != sampler.times.size() * (cubic ? 3 : 1) * width)
        continue;
      dst.channels.push_back(channel);
    }
  }

  return clips;
}

std::unique_ptr<PosePlan> BuildPosePlan(const ModelAssetData &asset, const cgltf_data *data,
                                        const std::vector<int> &partNodes)
{
  if (asset.skins.size() < alloy3d::ParallelPoseThreshold || asset.animations.empty())
    return {};

  std::vector<int> root(asset.nodes.size());
  for (int i : asset.transformOrder)
  {
    const auto parent = asset.nodes[i].parent;
    root[i]           = parent == NoIndex ? i : root[parent];
  }

  // Fail closed for cross-tree skinning. A mesh may read all of its joints
  // during its update, even those not weighted by any visible vertex.
  std::vector<int> rank(root.size(), NoIndex);
  size_t           count = 0;
  for (int node : partNodes)
  {
    if (node == NoIndex)
      return {};
    const int skin = SkinIndex(data, data->nodes[node].skin);
    if (skin == NoIndex)
      continue;
    for (int joint : asset.skins[skin].joints)
      if (joint == NoIndex || root[joint] != root[node])
        return {};
    if (rank[root[node]] == NoIndex)
      rank[root[node]] = static_cast<int>(count++);
  }
  if (count < alloy3d::ParallelPoseThreshold)
    return {};

  auto plan      = std::make_unique<PosePlan>();
  auto partition = [&](int node) -> PosePartition &
  {
    auto i = rank[root[node]];
    return (*plan)[i == NoIndex ? 0 : size_t(i) * plan->size() / count];
  };
  for (auto &group : *plan)
    group.channelsByClip.resize(asset.animations.size());
  for (int i : asset.transformOrder)
    partition(i).nodes.push_back(i);
  for (size_t i = 0; i < partNodes.size(); ++i)
    partition(partNodes[i]).parts.push_back(i);
  for (size_t i = 0; i < asset.animations.size(); ++i)
  {
    const auto &channels = asset.animations[i].channels;
    for (size_t j = 0; j < channels.size(); ++j)
      partition(channels[j].nodeIndex).channelsByClip[i].push_back(j);
  }
  return plan;
}

inline simd_float4x4 LocalMatrix(const PoseData &p)
{
  return p.hasMatrix ? p.matrix : MatrixFromTRS(p.translation, p.rotation, p.scale);
}

// Evaluate after all absolute overrides, before skinning. Always start from the bind pose:
// the sampled helpers may already contain a baked correction for a different bend.
void DriveElbow(const ElbowDriver &d, const std::vector<PoseData> &bind,
                const std::vector<uint8_t> &overridden, std::vector<simd_float4x4> &world)
{
  if (!overridden[d.foreArm])
    return;
  auto linear = [](const simd_float4x4 &m)
  { return simd_matrix(m.columns[0].xyz, m.columns[1].xyz, m.columns[2].xyz); };
  auto  arm = linear(world[d.arm]);
  float det = simd_determinant(arm);
  if (!std::isfinite(det) || det == 0)
    return;
  auto local = simd_mul(simd_inverse(arm), linear(world[d.foreArm]));
  for (auto &column : local.columns)
  {
    float length = simd_length(column);
    if (!std::isfinite(length) || length < 1.e-7f)
      return;
    column /= length;
  }
  if (!(simd_determinant(local) > .99999f)) // Skip reflected or sheared local frames.
    return;

  auto rest = [&](int index) { return simd_quaternion(NormalizeQuat(bind[index].rotation)); };
  auto fore = rest(d.foreArm);
  auto q    = simd_mul(simd_conjugate(fore), simd_quaternion(local));
  if (q.vector.w < 0)
    q.vector = -q.vector;
  // Remove local Y twist. Use the half bend angle in radians for the profile.
  float norm = std::hypot(q.vector.y, q.vector.w);
  if (!(norm > 1.e-6f)) // Swing/twist decomposition is undefined at 180 degrees.
    return;
  auto  twist     = simd_quaternion(0.f, q.vector.y / norm, 0.f, q.vector.w / norm);
  auto  swing     = simd_mul(q, simd_conjugate(twist));
  auto  halfSwing = simd_normalize(simd_quaternion(swing.vector + simd_make_float4(0, 0, 0, 1)));
  float a         = std::atan2(simd_length(swing.vector.xyz), norm);
  auto  smooth    = [a](float lo, float hi)
  {
    float t = std::clamp((a - lo) / (hi - lo), 0.f, 1.f);
    return t * t * (3 - 2 * t);
  };
  if (!overridden[d.elbow])
  {
    float roll     = 2 * std::atan2(q.vector.y, q.vector.w) * (.5f - .28f * smooth(.06f, .58f));
    auto  rotate   = simd_mul(halfSwing, simd_quaternion(roll, simd_make_float3(0, 1, 0)));
    auto &e        = bind[d.elbow];
    auto  pose     = MatrixFromTRS(e.translation, simd_mul(rest(d.elbow), rotate).vector, e.scale);
    world[d.elbow] = simd_mul(world[d.arm], pose);
  }

  // Compress the inner crease, relaxing it again at deep flexion. Both sides
  // share the displacement, but only the forearm fold takes the full swing.
  float push  = smooth(.18f, .80f);
  float y     = 1 - .113f * push * (1 - smooth(.80f, .975f));
  float z     = std::min(1 + .164f * push * (1 - smooth(.80f, .965f)),
                         y * 1.412f / std::max(.01f, std::tan(std::min(a, 1.1f))));
  // The profile uses half angles. Shorten the fold as its tip advances so
  // the rest of the forearm keeps its volume. Only helper joints are affected.
  constexpr float rad = std::numbers::pi_v<float> / 180;
  const float deep = d.deepFlex * smooth(50 * rad, 60 * rad);
  const float lift = d.offset * (6.25f * deep);
  // Retain lateral volume at the transition to the twisted forearm.
  auto scale = simd_make_float3(1 + .035f * push + .075f * deep, y - .35f * deep, z - .204f * deep);
  auto  toArm = [fore](simd_quatf r) { return simd_mul(simd_mul(fore, r), simd_conjugate(fore)); };
  auto  halfInArm = toArm(halfSwing);
  // A small separation along the tangent keeps the two sides of the crease distinct.
  auto tangent = simd_act(simd_mul(fore, halfSwing), simd_make_float3(0, .1f * lift, 0));
  for (int index : {d.armFold, d.foreFold})
  {
    if (overridden[index])
      continue;
    auto &b           = bind[index];
    auto  rotation    = rest(index);
    auto  normal      = simd_act(rotation, simd_make_float3(0, 0, d.offset * push + lift));
    auto  translation = b.translation + simd_act(halfInArm, normal);
    translation += index == d.foreFold ? tangent : -tangent;
    if (index == d.foreFold)
      rotation = simd_mul(toArm(swing), rotation);
    world[index] =
        simd_mul(world[d.arm], MatrixFromTRS(translation, rotation.vector, b.scale * scale));
  }
}

inline void SamplePoseChannel(const ModelAssetData &asset, const AnimationClipData &clip,
                              const AnimationChannelData &channel, float time,
                              std::vector<PoseData> &pose, std::vector<float> &weights)
{
  if (channel.nodeIndex < 0 || channel.nodeIndex >= pose.size() || channel.samplerIndex < 0 ||
      channel.samplerIndex >= clip.samplers.size())
  {
    return;
  }

  const auto &sampler = clip.samplers[channel.samplerIndex];
  auto       &node    = pose[channel.nodeIndex];
  switch (channel.path)
  {
  case AnimationPath::Weights:
  {
    const auto &def = asset.nodes[channel.nodeIndex];
    for (size_t i = 0; i < def.weightCount; ++i)
    {
      const float w = SampleChannel(sampler, time, i, def.weightCount).x;
      if (std::isfinite(w))
        weights[def.weightOffset + i] = w;
    }
    break;
  }
  case AnimationPath::Translation:
  {
    auto value       = SampleChannel(sampler, time);
    node.translation = simd_make_float3(value.x, value.y, value.z);
    node.hasMatrix   = false;
    break;
  }
  case AnimationPath::Rotation:
  {
    node.rotation  = SampleChannel<true>(sampler, time);
    node.hasMatrix = false;
    break;
  }
  case AnimationPath::Scale:
  {
    auto value     = SampleChannel(sampler, time);
    node.scale     = simd_make_float3(value.x, value.y, value.z);
    node.hasMatrix = false;
    break;
  }
  }
}
} // namespace

void alloy3d::SetModelTextureCacheLimit(std::size_t bytes)
{
  if (!bytes)
    return;
  auto &cache = SharedTextureCache();
  std::lock_guard lock(cache.mutex);
  cache.textures.totalCostLimit = bytes;
}

alloy3d::ModelTextureCacheStats alloy3d::GetModelTextureCacheStats()
{
  auto &cache = SharedTextureCache();
  std::lock_guard lock(cache.mutex);
  return {cache.textures.totalCostLimit, cache.created};
}

// Same four influences and normalization as SkinVertex in simple3d.metal.
bool alloy3d::metal::SkinPose::vertexMatrix(simd_uint4 joints, simd_float4 weights,
                                            simd_float4x4 &result) const
{
  if (matrices.empty())
    return false;
  const float sum = weights.x + weights.y + weights.z + weights.w;
  if (!(sum > 0.000001f))
  {
    result = matrices[0];
    return true;
  }
  weights /= sum;
  result = simd_float4x4{};
  for (int joint = 0; joint < 4; ++joint)
  {
    if (joints[joint] >= matrices.size())
      return false;
    for (int column = 0; column < 4; ++column)
      result.columns[column] += matrices[joints[joint]].columns[column] * weights[joint];
  }
  return true;
}

@interface ModelPart ()
- (void)configureMorph:(std::shared_ptr<const MorphTargets>)targets offset:(size_t)offset;
- (void)applyMorphWeights:(const std::vector<float> &)weights;

- (BOOL)getBounds:(alloy3d::Bounds3D *)bounds;
- (void)configureMaterial:(const cgltf_material *)material
                 vertices:(const std::vector<GpuModelVertex> &)vertices
               jointCount:(NSUInteger)jointCount
                  sources:(TextureSources &)sources;

- (nonnull instancetype)initWithGeometry:(const alloy3d::a3m::Geometry &)geometry
                               hasMorphs:(bool)hasMorphs
                                 texture:(nullable id<MTLTexture>)texture
                               baseColor:(simd_float4)baseColor
                               nodeIndex:(int)nodeIndex
                               skinIndex:(int)skinIndex
                                  device:(nonnull id<MTLDevice>)device;
- (void)updateWithNodeWorldMatrices:(const std::vector<simd_float4x4> &)nodeWorldMatrices
                              skins:(const std::vector<SkinData> &)skins;

@end

@implementation ModelPart
{
  id<MTLDevice>                                         device_;
  id<MTLBuffer>                                         vertexBuffer_;
  std::unique_ptr<MorphPose>                            morph_;
  id<MTLBuffer>                                         morphedVertices_[3];
  std::vector<alloy3d::metal::ResourceFootprint>        resourceFootprints_;
  bool                                                  morphDirty_[3];
  id<MTLBuffer>                                         indexBuffer_;
  id<MTLBuffer>                                         positionIndices_;
  id<MTLBuffer>                                         jointMatrixBuffers_[3];
  bool                                                  jointMatricesDirty_[3];
  id<MTLTexture>                                        texture_;
  id<MTLTexture>                                        normalTexture_;
  float                                                 normalScale_;
  id<MTLTexture>                                        roughnessTexture_, occlusionTexture_;
  float                                                 roughness_, occlusionStrength_, metallic_;
  simd_float3                                           emissive_;
  bool                                                  emissionDisabled_;
  id<MTLTexture>                                        emissiveTexture_;
  NSUInteger                                            indexCount_;
  std::string                                           materialName_;
  simd_float4                                           baseColor_;
  std::vector<simd_float4x4>                            jointMatrices_;
  int                                                   nodeIndex_;
  int                                                   skinIndex_;
  NSUInteger                                            alphaMode_;
  float                                                 alphaCutoff_;
  BOOL                                                  doubleSided_, unlit_;
  std::shared_ptr<const std::vector<alloy3d::Bounds3D>> influenceBounds_;
  simd_float3                                           sortCenter_;
  alloy3d::Bounds3D                                     renderBounds_;
  uint64_t                                              shadowRevision_;
  bool                                                  sortCenterDirty_;
}

@synthesize indexBuffer       = indexBuffer_;
@synthesize positionIndices   = positionIndices_;
@synthesize texture           = texture_;
@synthesize normalTexture     = normalTexture_;
@synthesize normalScale       = normalScale_;
@synthesize roughnessTexture  = roughnessTexture_;
@synthesize occlusionTexture  = occlusionTexture_;
@synthesize roughness         = roughness_;
@synthesize metallic          = metallic_;
- (simd_float3)emissive
{
  return emissionDisabled_ ? simd_make_float3(0) : emissive_;
}
- (void)setEmissionDisabled:(bool)value
{
  emissionDisabled_ = value;
}
@synthesize emissiveTexture   = emissiveTexture_;
@synthesize occlusionStrength = occlusionStrength_;
@synthesize indexCount        = indexCount_;
@synthesize rigidVertexStride = rigidVertexStride_;
@synthesize indexType         = indexType_;
@synthesize baseColor         = baseColor_;
@synthesize alphaMode         = alphaMode_;
@synthesize alphaCutoff       = alphaCutoff_;
@synthesize doubleSided       = doubleSided_;
@synthesize unlit             = unlit_;

- (nullable id<MTLBuffer>)vertexBuffer
{
  return vertexBuffer_;
}

- (nonnull instancetype)initWithVertexBuffer:(nonnull id<MTLBuffer>)vertexBuffer
                                 indexBuffer:(nonnull id<MTLBuffer>)indexBuffer
                                     texture:(nullable id<MTLTexture>)texture
                                  indexCount:(NSUInteger)indexCount
                                   baseColor:(simd_float4)baseColor
{
  self = [super init];
  if (self != nil)
  {
    shadowRevision_ = NextShadowRevision();
    device_       = [vertexBuffer.device retain];
    vertexBuffer_ = [vertexBuffer retain];
    indexBuffer_  = [indexBuffer retain];
    texture_      = [texture retain];
    indexCount_   = indexCount;
    indexType_    = MTLIndexTypeUInt32; // Original caller-supplied buffer contract.
    baseColor_    = baseColor;
    nodeIndex_    = NoIndex;
    skinIndex_    = NoIndex;
    jointMatrices_.push_back(matrix_identity_float4x4);
    std::fill(std::begin(jointMatricesDirty_), std::end(jointMatricesDirty_), true);
  }
  return self;
}

- (nonnull instancetype)initWithGeometry:(const alloy3d::a3m::Geometry &)geometry
                               hasMorphs:(bool)hasMorphs
                                 texture:(nullable id<MTLTexture>)texture
                               baseColor:(simd_float4)baseColor
                               nodeIndex:(int)nodeIndex
                               skinIndex:(int)skinIndex
                                  device:(nonnull id<MTLDevice>)device
{
  self = [super init];
  if (self != nil)
  {
    shadowRevision_ = NextShadowRevision();
    device_     = [device retain];
    texture_    = [texture retain];
    const auto &vertices = geometry.vertices;
    const auto &indices  = geometry.indices;
    indexCount_          = indices.size();
    baseColor_           = baseColor;
    nodeIndex_           = nodeIndex;
    skinIndex_           = skinIndex;

    if (skinIndex == NoIndex && !hasMorphs)
    {
      rigidVertexStride_ =
          geometry.hasTangents ? sizeof(RigidTangentVertex3D) : sizeof(RigidVertex3D);
      vertexBuffer_ = [device newBufferWithLength:rigidVertexStride_ * vertices.size()
                                          options:MTLResourceStorageModeShared];
      if (!vertexBuffer_)
      {
        [self release];
        throw std::bad_alloc();
      }
      // Write directly to shared storage, without a second CPU vertex array.
      auto pack = [&]<class T>(T *dst)
      {
        for (const auto &v : vertices)
        {
          RigidVertex3D base;
          memcpy(base.position, &v.position, sizeof(base.position));
          memcpy(base.normal, &v.normal, sizeof(base.normal));
          base.texcoord = v.texcoord;
          base.color    = v.color;
          if constexpr (std::is_same_v<T, RigidVertex3D>)
            *dst = base;
          else
          {
            dst->base = base;
            memcpy(dst->tangent, &v.tangent, sizeof(dst->tangent));
          }
          ++dst;
        }
      };
      if (geometry.hasTangents)
        pack(static_cast<RigidTangentVertex3D *>(vertexBuffer_.contents));
      else
        pack(static_cast<RigidVertex3D *>(vertexBuffer_.contents));
    }
    else
      vertexBuffer_ = [device newBufferWithBytes:vertices.data()
                                          length:sizeof(GpuModelVertex) * vertices.size()
                                         options:MTLResourceStorageModeShared];
    // Geometry is validated and rebased, so the largest possible index is count - 1.
    if (vertices.size() <= size_t(UINT16_MAX) + 1)
    {
      indexType_ = MTLIndexTypeUInt16;
      indexBuffer_ = [device newBufferWithLength:sizeof(uint16_t) * indices.size()
                                         options:MTLResourceStorageModeShared];
      if (indexBuffer_)
        std::copy(indices.begin(), indices.end(), static_cast<uint16_t *>(indexBuffer_.contents));
    }
    else
    {
      indexType_ = MTLIndexTypeUInt32;
      indexBuffer_ = [device newBufferWithBytes:indices.data()
                                         length:sizeof(uint32_t) * indices.size()
                                        options:MTLResourceStorageModeShared];
    }
    if (!indexBuffer_ || !vertexBuffer_)
    {
      [self release];
      throw std::bad_alloc();
    }
    jointMatrices_.push_back(matrix_identity_float4x4);
    std::fill(std::begin(jointMatricesDirty_), std::end(jointMatricesDirty_), true);
    for (auto &jointMatrixBuffer : jointMatrixBuffers_)
    {
      jointMatrixBuffer = [device newBufferWithLength:sizeof(simd_float4x4)
                                              options:MTLResourceStorageModeShared];
    }
  }
  return self;
}

// Bounds per influencing joint provide a conservative skinned bound without
// scanning vertices each frame. Immutable bounds are shared by model instances.
- (void)configureMaterial:(const cgltf_material *)material
                 vertices:(const std::vector<GpuModelVertex> &)vertices
               jointCount:(NSUInteger)jointCount
                   sources:(TextureSources &)sources
{
  if (material && material->name)
    materialName_ = material->name;
  alphaMode_    = material ? material->alpha_mode : cgltf_alpha_mode_opaque;
  alphaCutoff_  = material ? material->alpha_cutoff : .5f;
  doubleSided_  = material && material->double_sided;
  unlit_        = material && material->unlit;
  roughness_    = material && material->has_pbr_metallic_roughness
                      ? material->pbr_metallic_roughness.roughness_factor
                      : 1.f;
  roughness_    = std::isfinite(roughness_) ? std::clamp(roughness_, 0.f, 1.f) : 1.f;
  metallic_ = material && material->has_pbr_metallic_roughness
                  ? material->pbr_metallic_roughness.metallic_factor : 1.f;
  metallic_ = std::isfinite(metallic_) ? std::clamp(metallic_, 0.f, 1.f) : 1.f;
  if (material)
  {
    const float strength = material->has_emissive_strength
        ? material->emissive_strength.emissive_strength : 1.f;
    for (int i = 0; i < 3; ++i)
    {
      const float value = material->emissive_factor[i] * strength;
      emissive_[i] = std::isfinite(value) ? std::max(0.f, value) : 0.f;
    }
    const auto &e = material->emissive_texture;
    if (e.texture && (e.texcoord != 0 || e.has_transform))
      NSLog(@"Alloy3D emissive textures currently require untransformed TEXCOORD_0");
    else
      emissiveTexture_ = LoadModelTexture(e.texture, device_, true, sources);
  }
  auto loadData = [&](const cgltf_texture_view &view) -> id<MTLTexture>
  {
    if (!view.texture)
      return nil;
    if (view.texcoord != 0 || view.has_transform)
    {
      NSLog(@"Alloy3D material data textures currently require untransformed TEXCOORD_0");
      return nil;
    }
    return LoadModelTexture(view.texture, device_, false, sources);
  };
  if (material)
  {
    const auto &rough = material->pbr_metallic_roughness.metallic_roughness_texture;
    const auto &ao    = material->occlusion_texture;
    if (material->has_pbr_metallic_roughness)
      roughnessTexture_ = loadData(rough);
    occlusionTexture_  = roughnessTexture_ && ao.texture == rough.texture &&
                                 ao.texcoord == rough.texcoord && !ao.has_transform
                             ? [roughnessTexture_ retain]
                             : loadData(ao);
    occlusionStrength_ = std::isfinite(ao.scale) ? std::clamp(ao.scale, 0.f, 1.f) : 1.f;
  }
  if (material && material->normal_texture.texture)
  {
    const auto &normal = material->normal_texture;
    if (normal.texcoord != 0 || normal.has_transform)
      NSLog(@"Alloy3D normal textures currently require untransformed TEXCOORD_0");
    else
    {
      normalTexture_ = LoadModelTexture(normal.texture, device_, false, sources);
      normalScale_   = std::isfinite(normal.scale) ? normal.scale : 1.f;
    }
  }
  auto bounds =
      std::make_shared<std::vector<alloy3d::Bounds3D>>(std::max<NSUInteger>(1, jointCount));
  for (const auto &vertex : vertices)
  {
    float sum = vertex.weights[0] + vertex.weights[1] + vertex.weights[2] + vertex.weights[3];
    if (sum <= .000001f)
      (*bounds)[0].include(vertex.position);
    else
      for (int i = 0; i < 4; ++i)
        if (vertex.weights[i] > 0 && vertex.joints[i] < bounds->size())
          (*bounds)[vertex.joints[i]].include(vertex.position);
  }
  influenceBounds_ = bounds;
  sortCenterDirty_ = true;
}

// A flat face can fetch its attributes with the original index of its first
// corner. The vertex stage then needs only one vertex per bit-identical position.
// Keep both original buffers untouched for shadows and all other pipelines.
- (bool)preparePositionIndicesLike:(ModelPart *)other
{
  if (positionIndices_)
    return true;
  if (alphaMode_ || texture_ || normalTexture_ || roughnessTexture_ || occlusionTexture_ ||
      emissiveTexture_ || rigidVertexStride_ != sizeof(RigidVertex3D) || morph_ ||
      !self.hasIdentityTransform || indexType_ != MTLIndexTypeUInt16 || !indexCount_ ||
      indexCount_ % 3 || vertexBuffer_.storageMode != MTLStorageModeShared ||
      indexBuffer_.storageMode != MTLStorageModeShared ||
      indexCount_ > indexBuffer_.length / sizeof(uint16_t))
    return false;

  const auto vertices = static_cast<const RigidVertex3D *>(vertexBuffer_.contents);
  const auto indices  = static_cast<const uint16_t *>(indexBuffer_.contents);
  const auto count    = vertexBuffer_.length / sizeof(RigidVertex3D);
  if (!vertices || !indices || !count || count > UINT16_MAX ||
      vertexBuffer_.length % sizeof(RigidVertex3D))
    return false;
  // Repeated blocks may share the remap even if their original meshes have
  // different origins. Verify every position, not just the mesh size.
  const auto bytes = indexCount_ * sizeof(uint16_t);
  auto       reuse = other.positionIndices;
  auto       map   = reuse.device == device_ && reuse.length == bytes
                         ? static_cast<const uint16_t *>(reuse.contents)
                         : nullptr;
  for (size_t i = 0; i < indexCount_; ++i)
  {
    if (indices[i] >= count)
      return false;
    const auto &v = vertices[indices[i]];
    const auto &a = vertices[indices[i - i % 3]];
    if (std::memcmp(a.normal, v.normal, sizeof(v.normal)) ||
        std::memcmp(&a.color, &v.color, sizeof(v.color)))
      return false;
    if (map &&
        (map[i] >= count || std::memcmp(v.position, vertices[map[i]].position, sizeof(v.position))))
      map = nullptr;
  }
  if (map)
    positionIndices_ = [reuse retain];
  else
  {
    // Views of the position bytes are borrowed only while building the index.
    std::unordered_map<std::string_view, uint16_t> positions;
    std::vector<uint16_t>                          remap(indexCount_);
    positions.reserve(count);
    for (size_t i = 0; i < indexCount_; ++i)
    {
      const auto      &p = vertices[indices[i]].position;
      std::string_view key(reinterpret_cast<const char *>(p), sizeof(p));
      remap[i] = positions.try_emplace(key, indices[i]).first->second;
    }
    if (positions.size() * 4 >= count * 3)
      return false;
    positionIndices_ = [device_ newBufferWithBytes:remap.data()
                                            length:bytes
                                           options:MTLResourceStorageModeShared];
  }
  resourceFootprints_.clear();
  return positionIndices_ != nil;
}

// Diagnostics only. Does not allocate/upload joint data or wait for the GPU.
- (NSArray<id<MTLResource>> *)resources
{
  auto resources = [NSMutableArray array];
  for (id<MTLResource> resource : {(id<MTLResource>)vertexBuffer_,
                                   (id<MTLResource>)indexBuffer_,
                                   (id<MTLResource>)positionIndices_,
                                   (id<MTLResource>)texture_,
                                   (id<MTLResource>)normalTexture_,
                                   (id<MTLResource>)roughnessTexture_,
                                   (id<MTLResource>)occlusionTexture_,
                                   (id<MTLResource>)emissiveTexture_})
    if (resource)
      [resources addObject:resource];
  for (auto buffer : jointMatrixBuffers_)
    if (buffer)
      [resources addObject:buffer];
  for (auto buffer : morphedVertices_)
    if (buffer)
      [resources addObject:buffer];
  return resources;
}

// Static geometry and material resources do not change after loading. Avoid
// repeatedly constructing an NSArray and asking Metal about every allocation.
- (std::span<const alloy3d::metal::ResourceFootprint>)resourceFootprints
{
  if (resourceFootprints_.empty())
  {
    auto resources = [self resources];
    resourceFootprints_.reserve(resources.count);
    for (id<MTLResource> resource in resources)
      resourceFootprints_.push_back({(void *)resource, resource.allocatedSize,
                                    (bool)[(id)resource conformsToProtocol:@protocol(MTLTexture)]});
  }
  return resourceFootprints_;
}

- (uint64_t)shadowRevision
{
  return shadowRevision_;
}

- (bool)hasIdentityTransform
{
  return skinIndex_ == NoIndex && jointMatrices_.size() == 1 &&
         simd_equal(jointMatrices_[0], matrix_identity_float4x4);
}

- (bool)getRigidTransform:(simd_float4x4 *)transform
{
  if (!rigidVertexStride_ || morph_ || skinIndex_ != NoIndex || jointMatrices_.size() != 1)
    return false;
  *transform = jointMatrices_.front();
  return true;
}

- (NSInteger)hardwareCullParity
{
  // A blended skin can change local orientation, even with positive joint determinants.
  if (skinIndex_ != NoIndex || jointMatrices_.size() != 1)
    return 0;
  const auto &m = jointMatrices_[0];
  const float det = simd_determinant(simd_matrix(m.columns[0].xyz, m.columns[1].xyz, m.columns[2].xyz));
  return !std::isfinite(det) || det == 0 ? 0 : (det < 0 ? -1 : 1);
}

- (simd_float3)sortCenter
{
  if (sortCenterDirty_)
  {
    alloy3d::Bounds3D bounds;
    if (influenceBounds_)
      for (size_t i = 0; i < std::min(influenceBounds_->size(), jointMatrices_.size()); ++i)
        if ((*influenceBounds_)[i].isValid())
        {
          auto local = (*influenceBounds_)[i];
          if (morph_ && morph_->active)
          {
            local.min -= morph_->extent;
            local.max += morph_->extent;
          }
          bounds.include(local.transformed(jointMatrices_[i]));
        }
    renderBounds_ = bounds;
    sortCenter_ =
        bounds.isValid() ? bounds.min * .5f + bounds.max * .5f : simd_make_float3(0, 0, 0);
    sortCenterDirty_ = false;
  }
  return sortCenter_;
}

- (alloy3d::Bounds3D)renderBounds
{
  (void)[self sortCenter];
  return renderBounds_;
}

- (alloy3d::metal::SkinPose)skinPose
{
  return {skinIndex_, jointMatrices_};
}

// Shared vertex/index buffers are immutable after loading. Querying the current
// CPU pose needs neither a duplicate vertex array nor a GPU synchronization.
- (BOOL)getBounds:(alloy3d::Bounds3D *)bounds
{
  if (!bounds || !vertexBuffer_ || !indexBuffer_ || jointMatrices_.empty())
    return NO;
  const bool narrow = indexType_ == MTLIndexTypeUInt16;
  const auto width = narrow ? sizeof(uint16_t) : sizeof(uint32_t);
  if (indexCount_ == 0 || indexCount_ > indexBuffer_.length / width)
    return NO;
  const auto *vertices = static_cast<const GpuModelVertex *>(vertexBuffer_.contents);
  // A bounds query must not write into a page currently owned by the GPU.
  std::vector<GpuModelVertex> posed;
  if (morph_ && morph_->active)
  {
    posed.assign(vertices, vertices + vertexBuffer_.length / sizeof(GpuModelVertex));
    morph_->apply(posed.data());
    vertices = posed.data();
  }
  const void *indices = indexBuffer_.contents;
  if (!vertices || !indices)
    return NO;
  const auto        stride      = rigidVertexStride_ ? rigidVertexStride_ : sizeof(GpuModelVertex);
  const auto        vertexCount = vertexBuffer_.length / stride;
  const auto        pose        = [self skinPose];
  alloy3d::Bounds3D result;
  for (NSUInteger i = 0; i < indexCount_; ++i)
  {
    const uint32_t index = narrow ? static_cast<const uint16_t *>(indices)[i]
                                  : static_cast<const uint32_t *>(indices)[i];
    if (index >= vertexCount)
      return NO;
    simd_float3 local{};
    auto        transform = jointMatrices_[0];
    if (rigidVertexStride_)
    {
      const auto *bytes = reinterpret_cast<const uint8_t *>(vertices);
      memcpy(&local, bytes + index * stride, 3 * sizeof(float));
    }
    else
    {
      const auto &vertex  = vertices[index];
      local               = vertex.position;
      if (!pose.vertexMatrix(vertex.joints, vertex.weights, transform))
        return NO;
    }
    const auto point = simd_mul(transform, simd_make_float4(local, 1));
    if (point.w == 0)
      return NO;
    auto position = point.xyz / point.w;
    if (!std::isfinite(position.x) || !std::isfinite(position.y) || !std::isfinite(position.z))
      return NO;
    result.include(position);
  }
  if (!result.isValid())
    return NO;
  *bounds = result;
  return YES;
}

- (std::string_view)materialName { return materialName_; }

- (ModelPart *)newInstance
{
  auto part = [[ModelPart alloc] initWithVertexBuffer:vertexBuffer_
                                          indexBuffer:indexBuffer_
                                              texture:texture_
                                           indexCount:indexCount_
                                            baseColor:baseColor_];
  try
  {
    if (morph_)
      part->morph_ = std::make_unique<MorphPose>(*morph_);
    part->materialName_      = materialName_;
    part->indexType_         = indexType_;
    part->rigidVertexStride_ = rigidVertexStride_;
    part->nodeIndex_         = nodeIndex_;
    part->skinIndex_         = skinIndex_;
    part->alphaMode_         = alphaMode_;
    part->alphaCutoff_       = alphaCutoff_;
    part->doubleSided_       = doubleSided_;
    part->unlit_             = unlit_;
    part->normalTexture_     = [normalTexture_ retain];
    part->normalScale_       = normalScale_;
    part->roughnessTexture_  = [roughnessTexture_ retain];
    part->occlusionTexture_  = [occlusionTexture_ retain];
    part->roughness_         = roughness_;
    part->metallic_          = metallic_;
    part->emissive_          = emissive_;
    part->emissionDisabled_  = emissionDisabled_;
    part->emissiveTexture_   = [emissiveTexture_ retain];
    part->occlusionStrength_ = occlusionStrength_;
    part->influenceBounds_   = influenceBounds_;
    part->sortCenter_        = sortCenter_;
    part->renderBounds_      = renderBounds_;
    part->sortCenterDirty_   = sortCenterDirty_;
    part->jointMatrices_     = jointMatrices_;
    return part;
  }
  catch (...)
  {
    [part release];
    throw;
  }
}

- (nullable ModelPart *)newStaticPart:(const alloy3d::metal::StaticMesh &)mesh
{
  if (mesh.vertices.empty() || mesh.indices.empty() || mesh.indices.size() % 3 ||
      mesh.vertices.size() > UINT16_MAX || rigidVertexStride_ != sizeof(RigidVertex3D) ||
      !self.hasIdentityTransform || morph_ || normalTexture_)
    return nil;
  auto bounds = std::make_shared<std::vector<alloy3d::Bounds3D>>(1);
  for (auto index : mesh.indices)
    if (index >= mesh.vertices.size())
      return nil;
  for (const auto &v : mesh.vertices)
    bounds->front().include(simd_float3{v.position[0], v.position[1], v.position[2]});

  // Share all material state through the regular instance path. The copy has
  // a fresh shadow revision, no cached footprints and no allocated pose pages.
  auto part = [self newInstance];
  [part->vertexBuffer_ release];
  [part->indexBuffer_ release];
  part->vertexBuffer_ = [device_ newBufferWithBytes:mesh.vertices.data()
                                             length:mesh.vertices.size_bytes()
                                            options:MTLResourceStorageModeShared];
  part->indexBuffer_  = [device_ newBufferWithBytes:mesh.indices.data()
                                             length:mesh.indices.size_bytes()
                                            options:MTLResourceStorageModeShared];
  if (!part->vertexBuffer_ || !part->indexBuffer_)
  {
    [part release];
    return nil;
  }
  part->nodeIndex_       = NoIndex;
  part->indexType_       = MTLIndexTypeUInt16;
  part->indexCount_      = mesh.indices.size();
  part->influenceBounds_ = std::move(bounds);
  part->sortCenterDirty_ = true;
  return part;
}

- (void)dealloc
{
  [device_ release];
  [vertexBuffer_ release];
  for (auto buffer : morphedVertices_)
    [buffer release];
  for (auto &jointMatrixBuffer : jointMatrixBuffers_)
  {
    [jointMatrixBuffer release];
  }
  [indexBuffer_ release];
  [positionIndices_ release];
  [texture_ release];
  [normalTexture_ release];
  [roughnessTexture_ release];
  [occlusionTexture_ release];
  [emissiveTexture_ release];
  [super dealloc];
}

- (void)configureMorph:(std::shared_ptr<const MorphTargets>)targets offset:(size_t)offset
{
  if (targets)
  {
    morph_ = std::make_unique<MorphPose>();
    morph_->offset = offset;
    morph_->weights.resize(targets->size());
    morph_->targets = std::move(targets);
  }
}

- (void)applyMorphWeights:(const std::vector<float> &)weights
{
  if (morph_ && morph_->update(weights))
  {
    std::fill(std::begin(morphDirty_), std::end(morphDirty_), true);
    sortCenterDirty_ = true;
    shadowRevision_ = NextShadowRevision();
  }
}

- (nullable id<MTLBuffer>)vertexBufferForPage:(NSUInteger)pageIndex
{
  if (!morph_ || !morph_->active)
    return vertexBuffer_;
  const size_t page = pageIndex % 3;
  auto &buffer = morphedVertices_[page];
  if (!buffer || morphDirty_[page])
  {
    if (!buffer)
    {
      buffer = [device_ newBufferWithLength:vertexBuffer_.length options:MTLResourceStorageModeShared];
      resourceFootprints_.clear();
    }
    if (!buffer)
      throw std::bad_alloc();
    std::memcpy(buffer.contents, vertexBuffer_.contents, vertexBuffer_.length);
    morph_->apply(static_cast<GpuModelVertex *>(buffer.contents));
    morphDirty_[page] = false;
  }
  return buffer;
}

- (void)bindJointMatrices:(nonnull id<MTLRenderCommandEncoder>)encoder page:(NSUInteger)page
{
  // A rigid part has a single transform. Copy it into Metal's command storage
  // without a separate per-part allocation the first time it enters the view.
  if (skinIndex_ == NoIndex && jointMatrices_.size() == 1)
    [encoder setVertexBytes:jointMatrices_.data()
                     length:sizeof(simd_float4x4)
                    atIndex:BufferIndexJointMatrices];
  else
    [encoder setVertexBuffer:[self jointMatrixBufferForPage:page]
                      offset:0
                     atIndex:BufferIndexJointMatrices];
}

- (nullable id<MTLBuffer>)jointMatrixBufferForPage:(NSUInteger)pageIndex
{
  auto         buffer         = jointMatrixBuffers_[pageIndex % 3];
  const size_t jointCount     = std::max<size_t>(1, jointMatrices_.size());
  const size_t requiredLength = sizeof(simd_float4x4) * jointCount;
  if ((buffer == nil || buffer.length < requiredLength) && device_ != nil)
  {
    auto replacement = [device_ newBufferWithLength:requiredLength
                                            options:MTLResourceStorageModeShared];
    if (replacement == nil)
      throw std::bad_alloc();
    resourceFootprints_.clear();
    [buffer release];
    buffer                             = replacement;
    jointMatricesDirty_[pageIndex % 3] = true;
    jointMatrixBuffers_[pageIndex % 3] = buffer;
  }
  if (buffer != nil && jointMatricesDirty_[pageIndex % 3] && !jointMatrices_.empty())
  {
    std::memcpy(buffer.contents, jointMatrices_.data(), requiredLength);
    jointMatricesDirty_[pageIndex % 3] = false;
  }
  return buffer;
}

- (void)updateWithNodeWorldMatrices:(const std::vector<simd_float4x4> &)nodeWorldMatrices
                              skins:(const std::vector<SkinData> &)skins
{
  std::fill(std::begin(jointMatricesDirty_), std::end(jointMatricesDirty_), true);
  sortCenterDirty_          = true;
  auto            nodeWorld = nodeIndex_ >= 0 && nodeIndex_ < nodeWorldMatrices.size()
                                  ? nodeWorldMatrices[nodeIndex_]
                                  : matrix_identity_float4x4;
  const SkinData *skin =
      skinIndex_ >= 0 && skinIndex_ < skins.size() ? &skins[skinIndex_] : nullptr;
  if (skin == nullptr)
  {
    if (jointMatrices_.size() != 1 || !simd_equal(jointMatrices_[0], nodeWorld))
      shadowRevision_ = NextShadowRevision();
    jointMatrices_.resize(1);
    jointMatrices_[0] = nodeWorld;
    return;
  }

  bool changed = jointMatrices_.size() != skin->joints.size();
  jointMatrices_.resize(std::max<size_t>(1, skin->joints.size()));
  for (size_t i = 0; i < skin->joints.size(); i++)
  {
    auto jointNode    = skin->joints[i];
    auto matrix       = jointNode >= 0 && jointNode < nodeWorldMatrices.size()
                            ? simd_mul(nodeWorldMatrices[jointNode], skin->inverseBindMatrices[i])
                            : matrix_identity_float4x4;
    changed |= !simd_equal(jointMatrices_[i], matrix);
    jointMatrices_[i] = matrix;
  }
  if (changed)
    shadowRevision_ = NextShadowRevision();
}

@end

@interface MetalModel ()

- (void)samplePoseForAnimation:(NSUInteger)index
                          time:(float)seconds
                          into:(std::vector<PoseData> &)pose
                       weights:(std::vector<float> &)weights;
- (void)applyPose:(const std::vector<PoseData> &)pose;
- (void)rebuildWorldPose:(std::span<const alloy3d::RigPoseOverride>)overrides;
- (void)updatePoseAtTime:(float)seconds;

@end

@implementation MetalModel
{
  BOOL                                  loaded_;
  NSArray<ModelPart *>                 *parts_;
  std::shared_ptr<const ModelAssetData> asset_;
  std::vector<PoseData>                 poseScratch_[2];
  std::vector<float>                    morphScratch_[2];
  std::vector<simd_float4x4>            localMatrices_;
  std::vector<simd_float4x4>            currentWorldMatrices_;
  std::vector<uint8_t>                  overridden_;
  std::vector<float>                    lightMultipliers_;
  alloy3d::Bounds3D                     casterBounds_;
  bool                                  casterBoundsReady_;

  NSUInteger animationIndex_;
  float      currentTime_;
}

@synthesize loaded = loaded_;
@synthesize textureLoadFailed = textureLoadFailed_;
@synthesize geometryCacheHit = geometryCacheHit_;
@synthesize parts  = parts_;

- (nonnull instancetype)initWithFile:(nonnull NSString *)fname device:(nonnull id<MTLDevice>)device
{
  return [self initWithFile:fname device:device occlusion:nullptr wallsDirectory:nil];
}

- (nonnull instancetype)initWithFile:(nonnull NSString *)fname
                              device:(nonnull id<MTLDevice>)device
                           occlusion:(alloy3d::OcclusionWalls3D *_Nullable)walls
                      wallsDirectory:(nullable NSString *)directory
{
  if (walls)
    *walls = {};
  self = [super init];
  if (self != nil)
  {
    auto asset      = std::make_shared<ModelAssetData>();
    asset_          = asset;
    loaded_         = NO;
    animationIndex_ = 0;
    currentTime_    = 0.0f;
    auto *parts     = [[NSMutableArray<ModelPart *> alloc] init];

    std::filesystem::path path([fname UTF8String]);
    if (!path.is_absolute())
    {
      NSURL *resourceURL = [[NSBundle mainBundle] URLForResource:fname withExtension:nil];
      if (resourceURL != nil)
      {
        path = std::filesystem::path([[resourceURL path] UTF8String]);
      }
    }

    alloy3d::a3m::Document document(path);
    geometryCacheHit_ = document.cached();
    auto *data = document.get();
    if (data)
    {
      TextureSources textureSources(path);
      asset->nodes          = BuildNodes(data, asset->bindPose, asset->bindWeights);
      asset->transformOrder = BuildTransformOrder(asset->nodes);
      asset->elbows         = BuildElbowDrivers(data);
      // Allocate both blend poses and matrix workspace once at model load.
      for (auto &pose : poseScratch_)
        pose.resize(asset_->nodes.size());
      localMatrices_.resize(asset_->nodes.size());
      currentWorldMatrices_.resize(asset_->nodes.size());
      overridden_.resize(asset_->nodes.size());
      asset->skins      = BuildSkins(data);
      asset->animations = BuildAnimations(data, asset->nodes);

      std::vector<int> partNodes;
      std::vector<const cgltf_material *> materials;
      auto buildNode = [&](auto &&selfRef, const cgltf_node *node) -> void
      {
        if (node == nullptr)
        {
          return;
        }

        auto nodeIndex = NodeIndex(data, node);
        if (data->scene && data->lights_count)
          ReadLighting(*asset, data, node);
        if (node->mesh != nullptr)
        {
          for (cgltf_size primitiveIndex = 0; primitiveIndex < node->mesh->primitives_count;
               primitiveIndex++)
          {
            const auto &primitive = node->mesh->primitives[primitiveIndex];
            if (primitive.type != cgltf_primitive_type_triangles)
            {
              NSLog(@"Skipping non-triangle glTF primitive.");
              continue;
            }

            alloy3d::a3m::Geometry geometry;
            if (!document.geometry(primitive, node->skin, geometry))
              continue;
            const auto &vertices  = geometry.vertices;
            const auto  baseColor = alloy3d::a3m::MaterialBaseColor(primitive.material);
            const auto  skinIndex = SkinIndex(data, node->skin);

            auto material = primitive.material;
            auto texture =
                LoadModelTexture(material && material->has_pbr_metallic_roughness
                                     ? material->pbr_metallic_roughness.base_color_texture.texture
                                     : nullptr,
                                 device,
                                 true,
                                 textureSources);
            auto part = [[ModelPart alloc] initWithGeometry:geometry
                                                  hasMorphs:primitive.targets_count != 0
                                                    texture:texture
                                                  baseColor:baseColor
                                                  nodeIndex:nodeIndex
                                                  skinIndex:skinIndex
                                                     device:device];
            if (primitive.targets_count && nodeIndex != NoIndex)
              [part configureMorph:ReadMorphTargets(primitive, geometry.first, vertices.size())
                            offset:asset->nodes[nodeIndex].weightOffset];
            [part configureMaterial:primitive.material
                           vertices:vertices
                         jointCount:skinIndex == NoIndex ? 1 : data->skins[skinIndex].joints_count
                            sources:textureSources];
            if (data->lights_count)
              materials.push_back(material);
            if (asset->skins.size() >= alloy3d::ParallelPoseThreshold)
              partNodes.push_back(nodeIndex);
            [parts addObject:part];
            [part release];
            [texture release];
          }
        }

        for (cgltf_size i = 0; i < node->children_count; i++)
        {
          selfRef(selfRef, node->children[i]);
        }
      };

      if (data->scene != nullptr)
      {
        for (cgltf_size i = 0; i < data->scene->nodes_count; i++)
        {
          buildNode(buildNode, data->scene->nodes[i]);
        }
      }
      else
      {
        for (cgltf_size i = 0; i < data->nodes_count; i++)
        {
          // The mesh fallback traverses descendants recursively. Read each light only once.
          if (data->lights_count)
            ReadLighting(*asset, data, &data->nodes[i]);
          buildNode(buildNode, &data->nodes[i]);
        }
      }
      lightMultipliers_.assign(asset->lights.size(), 1.f);
      for (auto &link : asset->switches)
      {
        auto &indices = asset->emitters.emplace_back();
        if (link.light.empty() || link.emitter.empty())
          continue;
        for (size_t i = 0; i < asset->lights.size(); ++i)
        {
          if (asset->lights[i].name != link.light)
            continue;
          if (link.lightIndex >= 0)
          {
            link.lightIndex = -1;
            break;
          }
          link.lightIndex = int(i);
        }
        if (link.lightIndex < 0)
          continue;
        const cgltf_material *match = nullptr;
        for (size_t i = 0; i < materials.size(); ++i)
        {
          auto m = materials[i];
          if (!m || !m->name || link.emitter != m->name)
            continue;
          if (match && match != m)
          {
            indices.clear();
            break;
          }
          match = m;
          indices.push_back(i);
        }
        link.resolved = !indices.empty();
      }
      asset->posePlan = BuildPosePlan(*asset, data, partNodes);
      loaded_ = parts.count > 0;
      textureLoadFailed_ = textureSources.failed;
    }
    else
    {
      NSLog(@"Failed to load model: %@", fname);
    }

    parts_ = [parts copy];
    [parts release];
    if (loaded_)
    {
      [self updatePoseAtTime:0.0f];
      if (walls && ![self animationCount])
      {
        std::span<const uint8_t> glb;
        if (data && data->file_type == cgltf_file_type_glb && data->file_data)
          glb = {static_cast<const uint8_t *>(data->file_data), data->file_size};
        alloy3d::metal::PrepareOcclusionWalls(*walls, self, path, glb, directory);
      }
    }
  }
  return self;
}

- (alloy3d::Bounds3D)casterBounds
{
  if (!casterBoundsReady_)
  {
    casterBounds_ = {};
    for (ModelPart *part in parts_)
    {
      if (part.alphaMode == 2)
        continue;
      const auto b = part.renderBounds;
      if (!b.isValid())
      {
        casterBounds_ = {}; // Unknown bounds must remain visible.
        break;
      }
      casterBounds_.include(b);
    }
    casterBoundsReady_ = true;
  }
  return casterBounds_;
}

- (std::span<const alloy3d::ModelLight3D>)lights
{
  return asset_->lights;
}
- (std::span<const alloy3d::ModelLightSwitch3D>)lightSwitches
{
  return asset_->switches;
}
- (std::span<const float>)lightMultipliers
{
  return lightMultipliers_;
}
- (bool)setLightSwitch:(NSUInteger)index enabled:(bool)enabled
{
  if (index >= asset_->switches.size() || !asset_->switches[index].resolved)
    return false;
  lightMultipliers_[asset_->switches[index].lightIndex] = enabled ? 1.f : 0.f;
  for (auto part : asset_->emitters[index])
    [parts_[part] setEmissionDisabled:!enabled];
  return true;
}
- (bool)setLightMultiplier:(float)value atIndex:(NSUInteger)index
{
  if (index >= lightMultipliers_.size() || !std::isfinite(value) || value < 0)
    return false;
  lightMultipliers_[index] = value;
  return true;
}

+ (nullable MetalModel *)newStaticModel:(std::span<const alloy3d::metal::StaticMesh>)meshes
{
  if (meshes.empty())
    return nil;
  auto asset = std::make_shared<ModelAssetData>();
  auto parts = [NSMutableArray arrayWithCapacity:meshes.size()];
  for (const auto &mesh : meshes)
  {
    auto part = [mesh.material newStaticPart:mesh];
    if (!part)
      return nil;
    [parts addObject:part];
    [part release];
  }
  auto model     = [[MetalModel alloc] init];
  model->asset_  = std::move(asset);
  model->parts_  = [parts copy];
  model->loaded_ = YES;
  return model;
}

- (MetalModel *)newInstance
{
  auto            instance = [[MetalModel alloc] init];
  NSMutableArray *parts    = nil;
  try
  {
    instance->asset_          = asset_;
    instance->lightMultipliers_ = lightMultipliers_;
    instance->loaded_         = loaded_;
    instance->textureLoadFailed_ = textureLoadFailed_;
    instance->animationIndex_ = animationIndex_;
    instance->currentTime_    = currentTime_;
    // Preserve blended poses exactly, not just the selected clip and time.
    instance->currentWorldMatrices_ = currentWorldMatrices_;
    instance->localMatrices_        = localMatrices_;
    instance->overridden_.resize(asset_->nodes.size());
    for (int i = 0; i < 2; ++i)
      instance->poseScratch_[i] = asset_->bindPose;
    parts = [[NSMutableArray alloc] initWithCapacity:parts_.count];
    for (ModelPart *part in parts_)
    {
      auto copy = [part newInstance];
      [parts addObject:copy];
      [copy release];
    }
    instance->parts_ = [parts copy];
    [parts release];
    return instance;
  }
  catch (...)
  {
    [parts release];
    [instance release];
    throw;
  }
}

- (BOOL)getBounds:(alloy3d::Bounds3D *)bounds
{
  if (!loaded_ || !bounds)
    return NO;
  alloy3d::Bounds3D result;
  for (ModelPart *part in parts_)
  {
    alloy3d::Bounds3D partBounds;
    if (![part getBounds:&partBounds])
      return NO;
    result.include(partBounds);
  }
  if (!result.isValid())
    return NO;
  *bounds = result;
  return YES;
}

- (BOOL)sharesAssetWith:(MetalModel *)other
{
  return other != nil && asset_ == other->asset_;
}

- (void)dealloc
{
  [parts_ release];
  [super dealloc];
}

- (NSUInteger)animationCount
{
  return asset_->animations.size();
}

- (nonnull NSString *)animationNameAtIndex:(NSUInteger)index
{
  if (index >= asset_->animations.size())
  {
    return @"";
  }
  return [NSString stringWithUTF8String:asset_->animations[index].name.c_str()];
}

- (float)animationDurationAtIndex:(NSUInteger)index
{
  return index < asset_->animations.size() ? asset_->animations[index].duration : 0.0f;
}

- (NSUInteger)currentAnimationIndex
{
  return animationIndex_;
}

- (float)currentAnimationDuration
{
  return animationIndex_ < asset_->animations.size() ? asset_->animations[animationIndex_].duration
                                                     : 0.0f;
}

- (void)setAnimationIndex:(NSUInteger)index
{
  if (index < asset_->animations.size())
  {
    animationIndex_ = index;
    [self updatePoseAtTime:currentTime_];
  }
}

- (BOOL)setAnimationName:(nonnull NSString *)name
{
  auto targetName = std::string([name UTF8String]);
  for (size_t i = 0; i < asset_->animations.size(); i++)
  {
    if (asset_->animations[i].name == targetName)
    {
      [self setAnimationIndex:i];
      return YES;
    }
  }
  return NO;
}

- (void)setAnimationTime:(float)seconds
{
  if (!std::isfinite(seconds))
    return;
  currentTime_ = seconds;
  [self updatePoseAtTime:seconds];
}

- (NSUInteger)setAnimationTime:(float)seconds jobs:(alloy3d::JobSystem &)jobs
{
  if (!loaded_ || !std::isfinite(seconds))
    return 0;
  const auto &asset = *asset_;
  if (!asset.posePlan || animationIndex_ >= asset.animations.size())
  {
    [self setAnimationTime:seconds];
    return 1;
  }

  const auto &clip = asset.animations[animationIndex_];
  const auto  time =
      clip.duration > 0.0f ? std::fmod(std::max(0.0f, seconds), clip.duration) : seconds;
  auto &pose         = poseScratch_[0];
  auto &weights      = morphScratch_[0];
  weights            = asset.bindWeights;
  currentTime_       = seconds;
  casterBoundsReady_ = false;

  // Hierarchies own disjoint pose, morph, local, world and part ranges.
  // No vector resizing of shared storage or Metal encoding in a worker.
  auto used = jobs.ParallelFor(
      asset.posePlan->size(),
      [&](size_t i)
      {
        const auto &group = (*asset.posePlan)[i];
        for (int node : group.nodes)
          pose[node] = asset.bindPose[node];
        for (size_t channel : group.channelsByClip[animationIndex_])
          SamplePoseChannel(asset, clip, clip.channels[channel], time, pose, weights);
        for (int node : group.nodes)
        {
          const auto local     = LocalMatrix(pose[node]);
          localMatrices_[node] = local;
          const int parent     = asset.nodes[node].parent;
          currentWorldMatrices_[node] =
              parent == NoIndex ? local : simd_mul(currentWorldMatrices_[parent], local);
        }
        for (size_t index : group.parts)
          [parts_[index] updateWithNodeWorldMatrices:currentWorldMatrices_ skins:asset.skins];
      });
  if (!weights.empty())
    for (ModelPart *part in parts_)
      [part applyMorphWeights:weights];
  return used;
}

- (void)setAnimationBlendFrom:(NSUInteger)animationA
                        timeA:(float)timeASeconds
                           to:(NSUInteger)animationB
                        timeB:(float)timeBSeconds
                       weight:(float)weight
{
  if (asset_->nodes.empty())
  {
    return;
  }
  if (animationA >= asset_->animations.size() || animationB >= asset_->animations.size() ||
      !std::isfinite(timeASeconds) || !std::isfinite(timeBSeconds) || !std::isfinite(weight))
  {
    return;
  }

  auto blendWeight = std::clamp(weight, 0.0f, 1.0f);
  if (blendWeight <= 0.0f)
  {
    animationIndex_ = animationA;
    currentTime_    = timeASeconds;
    [self updatePoseAtTime:timeASeconds];
    return;
  }
  if (blendWeight >= 1.0f)
  {
    animationIndex_ = animationB;
    currentTime_    = timeBSeconds;
    [self updatePoseAtTime:timeBSeconds];
    return;
  }
  auto       &pose  = poseScratch_[0];
  const auto &poseB = poseScratch_[1];
  [self samplePoseForAnimation:animationA time:timeASeconds into:pose weights:morphScratch_[0]];
  [self samplePoseForAnimation:animationB time:timeBSeconds into:poseScratch_[1] weights:morphScratch_[1]];
  for (size_t i = 0; i < morphScratch_[0].size(); ++i)
    morphScratch_[0][i] += (morphScratch_[1][i] - morphScratch_[0][i]) * blendWeight;
  for (size_t i = 0; i < pose.size() && i < poseB.size(); i++)
  {
    // Each output element depends only on the two corresponding input elements.
    const auto &a = pose[i];
    const auto &b = poseB[i];
    auto       &p = pose[i];

    if (a.hasMatrix && b.hasMatrix)
    {
      p.matrix    = blendWeight < 0.5f ? a.matrix : b.matrix;
      p.hasMatrix = true;
      continue;
    }

    p.translation = a.translation + (b.translation - a.translation) * blendWeight;
    p.rotation    = LerpQuat(a.rotation, b.rotation, blendWeight);
    p.scale       = a.scale + (b.scale - a.scale) * blendWeight;
    p.hasMatrix   = false;
  }

  animationIndex_ = animationB;
  currentTime_    = timeBSeconds;
  [self applyPose:pose];
}

- (NSUInteger)rigCount
{
  return asset_->nodes.size();
}

- (nonnull NSString *)rigNameAtIndex:(NSUInteger)index
{
  if (index >= asset_->nodes.size())
  {
    return @"";
  }
  return [NSString stringWithUTF8String:asset_->nodes[index].name.c_str()];
}

- (NSInteger)rigIndexForName:(nonnull NSString *)name
{
  auto targetName = std::string([name UTF8String]);
  for (size_t i = 0; i < asset_->nodes.size(); i++)
  {
    if (asset_->nodes[i].name == targetName)
    {
      return static_cast<NSInteger>(i);
    }
  }
  return -1;
}

- (BOOL)rigTransformAtIndex:(NSUInteger)index transform:(nonnull simd_float4x4 *)transform
{
  if (transform == nullptr || index >= currentWorldMatrices_.size())
  {
    return NO;
  }
  *transform = currentWorldMatrices_[index];
  return YES;
}

- (void)samplePoseForAnimation:(NSUInteger)index
                          time:(float)seconds
                          into:(std::vector<PoseData> &)pose
                       weights:(std::vector<float> &)weights
{
  // Reset every component: channels omitted by a new clip must use the bind pose.
  pose = asset_->bindPose;
  weights = asset_->bindWeights;
  if (index < asset_->animations.size())
  {
    const auto &clip = asset_->animations[index];
    auto time = clip.duration > 0.0f ? std::fmod(std::max(0.0f, seconds), clip.duration) : seconds;
    for (const auto &channel : clip.channels)
    {
      SamplePoseChannel(*asset_, clip, channel, time, pose, weights);
    }
  }
}

- (void)applyPose:(const std::vector<PoseData> &)pose
{
  if (pose.empty())
  {
    return;
  }

  auto &localMatrices = localMatrices_;
  for (size_t i = 0; i < pose.size(); i++)
  {
    localMatrices[i] = LocalMatrix(pose[i]);
  }
  if (!asset_->bindWeights.empty())
    for (ModelPart *part in parts_)
      [part applyMorphWeights:morphScratch_[0]];
  [self rebuildWorldPose:{}];
}

- (BOOL)applyRigPoseOverrides:(std::span<const alloy3d::RigPoseOverride>)overrides
{
  if (!loaded_ || overrides.size() > asset_->nodes.size())
    return NO;
  // Validate the entire batch before writing any world or skin matrices.
  // Empty batches ignore the scratch flags, including after a rejected batch.
  if (!overrides.empty())
    std::fill(overridden_.begin(), overridden_.end(), 0);
  for (const auto &entry : overrides)
  {
    if (entry.index >= overridden_.size() || overridden_[entry.index])
      return NO;
    overridden_[entry.index] = 1;
    for (const auto &column : entry.transform.columns)
      for (int k = 0; k < 4; ++k)
        if (!std::isfinite(column[k]))
          return NO;
    if (entry.transform.columns[0].w != 0 || entry.transform.columns[1].w != 0 ||
        entry.transform.columns[2].w != 0 || entry.transform.columns[3].w != 1)
      return NO;
  }
  [self rebuildWorldPose:overrides];
  return YES;
}

- (void)rebuildWorldPose:(std::span<const alloy3d::RigPoseOverride>)overrides
{
  const auto &localMatrices = localMatrices_;
  auto       &worldMatrices = currentWorldMatrices_;
  for (const auto &entry : overrides)
    worldMatrices[entry.index] = entry.transform;
  for (int index : asset_->transformOrder)
  {
    if (!overrides.empty() && overridden_[index])
      continue;
    int parent = asset_->nodes[index].parent;
    worldMatrices[index] = parent == NoIndex ? localMatrices[index]
                                             : simd_mul(worldMatrices[parent], localMatrices[index]);
  }

  if (!overrides.empty())
    for (const auto &elbow : asset_->elbows)
      DriveElbow(elbow, asset_->bindPose, overridden_, worldMatrices);

  casterBoundsReady_ = false;
  for (ModelPart *part in parts_)
  {
    [part updateWithNodeWorldMatrices:worldMatrices skins:asset_->skins];
  }
}

- (void)updatePoseAtTime:(float)seconds
{
  if (asset_->nodes.empty())
  {
    return;
  }

  [self samplePoseForAnimation:animationIndex_ time:seconds into:poseScratch_[0] weights:morphScratch_[0]];
  [self applyPose:poseScratch_[0]];
}

@end
