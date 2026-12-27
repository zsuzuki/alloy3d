//
// Copyright 2024 Y.Suzuki(wave.suzuki.z@gmail.com)
//
#import <MetalKit/MetalKit.h>
#include <alloy3d/bounds.h>
#include <alloy3d/model.h>
#include <simd/vector_types.h>

namespace alloy3d::metal
{
// Keep the old sample names available to existing clients of this internal header.
using alloy3d::GetModelTextureCacheStats;
using alloy3d::ModelTextureCacheStats;
using alloy3d::SetModelTextureCacheLimit;

// Diagnostic snapshot only. Identity is borrowed and never dereferenced.
struct ResourceFootprint
{
  void *_Nonnull identity;
  uint64_t bytes;
  bool texture;
};

// Owner thread only. Borrowed from the part until its next pose update.
// Matrices already include the inverse bind and map straight to model space.
struct SkinPose
{
  int                            skinIndex = -1;
  std::span<const simd_float4x4> matrices;
  bool vertexMatrix(simd_uint4 joints, simd_float4 weights, simd_float4x4 &result) const;
};
}

@interface ModelPart : NSObject

@property(readonly) _Nullable id<MTLBuffer>  vertexBuffer;
@property(readonly) _Nullable id<MTLBuffer>  indexBuffer;
// Optional, immutable indices for the flat-face pipeline. Prepare on the
// owner thread before recording residency or drawing this part.
@property(readonly) _Nullable id<MTLBuffer>  positionIndices;
- (bool)preparePositionIndicesLike:(nullable ModelPart *)other;
@property(readonly) _Nullable id<MTLTexture> texture;
@property(readonly) _Nullable id<MTLTexture> normalTexture;
@property(readonly) float                    normalScale;
@property(readonly) _Nullable id<MTLTexture> roughnessTexture;
@property(readonly) _Nullable id<MTLTexture> occlusionTexture;
@property(readonly) float                    roughness;
@property(readonly) float                    metallic;
@property(readonly) simd_float3              emissive;
@property(readonly) _Nullable id<MTLTexture> emissiveTexture;
// Static node parity; zero requires per-fragment winding (skinned/degenerate).
@property(readonly) NSInteger                hardwareCullParity;
@property(readonly) bool                     hasIdentityTransform;
// Copy the single rigid node transform without allocating a pose buffer.
- (bool)getRigidTransform:(nonnull simd_float4x4 *)transform;
- (alloy3d::metal::SkinPose)skinPose;
@property(readonly) float                    occlusionStrength;
@property(readonly) NSUInteger               indexCount;
@property(readonly) MTLIndexType             indexType;
// Zero for full vertices (skins, morph targets or caller-supplied buffers).
@property(readonly) NSUInteger               rigidVertexStride;
- (std::string_view)materialName;
@property(readonly) simd_float4              baseColor;
// glTF alpha modes: 0 OPAQUE, 1 MASK, 2 BLEND.
@property(readonly) NSUInteger alphaMode;
@property(readonly) float      alphaCutoff;
@property(readonly) BOOL       doubleSided;
@property(readonly) BOOL       unlit;
// Conservative current-pose center for per-part transparency sorting (cached).
@property(readonly) simd_float3       sortCenter;
@property(readonly) alloy3d::Bounds3D renderBounds;
// Unique for each geometry and pose revision, including motion with unchanged bounds.
@property(readonly) uint64_t shadowRevision;

- (nonnull instancetype)initWithVertexBuffer:(nonnull id<MTLBuffer>)vertexBuffer
                                 indexBuffer:(nonnull id<MTLBuffer>)indexBuffer
                                     texture:(nullable id<MTLTexture>)texture
                                  indexCount:(NSUInteger)indexCount
                                   baseColor:(simd_float4)baseColor;
- (nonnull NSArray<id<MTLResource>> *)resources;
// Owner thread only. Consume immediately; preparing indices or a new pose page invalidates the span.
- (std::span<const alloy3d::metal::ResourceFootprint>)resourceFootprints;
- (nullable id<MTLBuffer>)vertexBufferForPage:(NSUInteger)pageIndex;
- (void)bindJointMatrices:(nonnull id<MTLRenderCommandEncoder>)encoder page:(NSUInteger)page;
- (nullable id<MTLBuffer>)jointMatrixBufferForPage:(NSUInteger)pageIndex;

@end

struct RigidVertex3D;
namespace alloy3d::metal
{
// Borrowed only during construction. Positions and normals are already
// transformed. Keep the source material and textures, not its geometry or pose.
struct StaticMesh
{
  ModelPart *_Nonnull material;
  std::span<const RigidVertex3D> vertices;
  std::span<const uint16_t>      indices;
};
} // namespace alloy3d::metal

namespace alloy3d
{
struct OcclusionWalls3D;
}

@interface MetalModel : NSObject

@property(readonly) BOOL loaded;
// Geometry may still be usable when a requested material texture failed to load.
@property(readonly) BOOL textureLoadFailed;
// Diagnostics only: an existing on-disk geometry cache was consumed.
@property(readonly) BOOL geometryCacheHit;
// Conservative aggregate for the current pose. No vertex readback.
@property(readonly) alloy3d::Bounds3D casterBounds;
@property(readonly) NSArray<ModelPart *> *_Nonnull parts;

- (nonnull instancetype)initWithFile:(nonnull NSString *)fname device:(nonnull id<MTLDevice>)device;
- (nonnull instancetype)initWithFile:(nonnull NSString *)fname
                              device:(nonnull id<MTLDevice>)device
                           occlusion:(alloy3d::OcclusionWalls3D *_Nullable)walls
                      wallsDirectory:(nullable NSString *)directory;
+ (nullable MetalModel *)newStaticModel:(std::span<const alloy3d::metal::StaticMesh>)meshes;
- (nonnull MetalModel *)newInstance;
- (BOOL)getBounds:(nonnull alloy3d::Bounds3D *)bounds;
// Diagnostic identity for immutable node/skin/clip data (not a public API).
- (BOOL)sharesAssetWith:(nonnull MetalModel *)other;
- (std::span<const alloy3d::ModelLight3D>)lights;
- (std::span<const alloy3d::ModelLightSwitch3D>)lightSwitches;
- (std::span<const float>)lightMultipliers;
- (bool)setLightSwitch:(NSUInteger)index enabled:(bool)enabled;
- (bool)setLightMultiplier:(float)value atIndex:(NSUInteger)index;
- (NSUInteger)animationCount;
- (nonnull NSString *)animationNameAtIndex:(NSUInteger)index;
- (float)animationDurationAtIndex:(NSUInteger)index;
- (NSUInteger)currentAnimationIndex;
- (float)currentAnimationDuration;
- (void)setAnimationIndex:(NSUInteger)index;
- (BOOL)setAnimationName:(nonnull NSString *)name;
- (void)setAnimationTime:(float)seconds;
- (NSUInteger)setAnimationTime:(float)seconds jobs:(alloy3d::JobSystem &)jobs;
- (void)setAnimationBlendFrom:(NSUInteger)animationA
                        timeA:(float)timeASeconds
                           to:(NSUInteger)animationB
                        timeB:(float)timeBSeconds
                       weight:(float)weight;
- (NSUInteger)rigCount;
- (nonnull NSString *)rigNameAtIndex:(NSUInteger)index;
- (NSInteger)rigIndexForName:(nonnull NSString *)name;
- (BOOL)rigTransformAtIndex:(NSUInteger)index transform:(nonnull simd_float4x4 *)transform;
- (BOOL)applyRigPoseOverrides:(std::span<const alloy3d::RigPoseOverride>)overrides;

@end
