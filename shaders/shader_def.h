//
// Copyright 2024 Y.Suzuki(wave.suzuki.z@gmail.com)
//
#pragma once

#ifndef __METAL_VERSION__
#include <arm_neon.h>
#endif
#include <simd/simd.h>

#ifdef __METAL_VERSION__
#define NS_ENUM(_type, _name)                                                                      \
  enum _name : _type _name;                                                                        \
  enum _name : _type
typedef metal::int32_t EnumBackingType;
#else
#import <Foundation/Foundation.h>
typedef NSInteger EnumBackingType;
#endif

#include <simd/simd.h>

typedef NS_ENUM(EnumBackingType, BufferIndex) {
  BufferIndexMeshPositions = 0,
  BufferIndexMeshGenerics  = 1,
  BufferIndexUniforms      = 2,
  BufferIndexJointMatrices = 3,
  BufferIndexInstances     = 4,
  BufferIndexMaterial      = 5,
  BufferIndexVisibleIDs    = 6
};

typedef NS_ENUM(EnumBackingType, VertexAttribute) {
  VertexAttributePosition = 0,
  VertexAttributeTexcoord = 1,
};

typedef NS_ENUM(EnumBackingType, TextureIndex) {
  TextureIndexColor  = 0,
  TextureIndexShadow = 1,
};

typedef struct
{
  matrix_float4x4 perspectiveTransform;
  matrix_float4x4 worldTransform;
  matrix_float3x3 worldNormalTransform;
  simd_float4     lightDirectionAndAmbient;
  simd_float4     lightColorAndDiffuse;
  simd_float4     modelColor;
  matrix_float4x4 shadowTransform;  // view space -> light clip space
  simd_float4     shadowParameters; // enabled, depth bias, filter radius, inverse map size
  simd_float4     fogColorAndEnabled;
  simd_float4     fogParameters; // start, 1/(end-start), reserved, reserved
  simd_float4     heightFogColorDensity;
  simd_float4     heightFogParameters; // base height, falloff, max opacity, perspective
  simd_float4     heightFogWorldUp;    // view-space world up, camera world height
  simd_float4     hemisphereSky;       // RGB scaled by intensity
  simd_float4     hemisphereGround;
  simd_float4     hemisphereUpAndEnabled; // view-space up, enabled
  simd_float4     planar;                 // gain (-1 clips reflected pass), height, roughness, time or reflected far
  simd_float4     sceneParameters;        // snapshot ready, inverse size, view-depth sign
  simd_float4 iblParameters; // enabled, intensity, yaw, maximum specular mip
  simd_float3x3 iblViewToWorld;
  unsigned int punctualCount;
  unsigned int volumeLightingEnabled;
} Uniforms;

struct PunctualUniforms
{
  simd_float4 position; // view xyz, w = reciprocal range, 0 unlimited, -1 directional
  simd_float4 direction; // light travel direction, w = spot cosine scale or point shadow opacity
  simd_float4 color; // linear intensity in scene units, w = spot cosine offset
  simd_float4 shadow; // first array slice + 1, depth projection scale, offset, depth bias
};

struct LightGridUniforms
{
  simd_float4 origin; // world-space lower corner and reciprocal cell size
  simd_uint4 dimensions; // xyz cell counts, w = indices per cell including count (0 = flat)
};

struct MaterialUniforms
{
  // alphaMode (OPAQUE=0, MASK=1, BLEND=2), cutoff, doubleSided, unlit.
  simd_float4 parameters;
  simd_float4 highlight;        // strength, shininess, perspective camera, identity node without skin
  simd_float4 textureTransform; // UV scale.xy, offset.zw (identity: 1,1,0,0)
  simd_float2 normalMapping;    // enabled, scale
  unsigned int rigidVertexStride; // 0 = full layout, otherwise stride in bytes
  unsigned int reserved;
  simd_float4 surfaceDetail;    // enabled, roughness factor, AO strength, texture flags
  simd_float4 transmission;     // RGB tint, strength
  simd_float4 screenSurface;    // refraction, pixel offset, reflection, ray distance
  float       screenThickness;
  float       softDistance;
  simd_float2 coverage;  // dither interval
  simd_float4 wind;      // direction XZ, strength, time * frequency
  simd_float4 windShape; // base height, inverse height range, placement phase, reserved
  simd_float4 sunlightReceiver; // x: receives optional ground sunlight tile
  simd_float4 pbr;              // metallic factor, emissive texture present, reserved
  simd_float4 emissive;         // linear RGB factor * KHR emissive strength
  simd_float4 outline;          // linear RGB, width at 720p (0 is the regular pass)
};

// One GPU culling job per indexed part. Output slices have worst-case capacity
// so the renderer can bind each slice before its visible count is known.
struct InstanceCullJob
{
  // xyz: local part bounds. w: center Y and half-height of the detailed model.
  simd_float4 lower, upper;
  unsigned int first, count, output, indexCount;
  unsigned int block, blocks;
  float threshold; // 0: no LOD, positive: detailed, negative: lightweight
};

struct ModelInstanceUniforms
{
  matrix_float4x4 modelView;
  matrix_float3x3 normalTransform;
  simd_float4     color;
  simd_float2     coverage;
  float           windPhase;
};

typedef struct
{
  simd_float2 size;
} Uniforms2D;

struct VertexDataPrim2D
{
  simd_float2 position;
#ifdef __METAL_VERSION__
  half4 color;
#else
  float16x4_t color;
#endif
};

struct VertexDataPrim3D
{
  simd_float3 position;
  simd_float3 normal;
#ifdef __METAL_VERSION__
  half4 color;
#else
  float16x4_t color;
#endif
};

struct VertexData3D
{
  simd_float3 position;
  simd_float3 normal;
  simd_float2 texcoord;
#ifdef __METAL_VERSION__
  half4 color;
#else
  float16x4_t color;
#endif
};

// Rigid streams retain full precision, but have no skin influences or SIMD
// padding. The optional trailing tangent starts at byte 40, not a float4 boundary.
struct RigidVertex3D
{
#ifdef __METAL_VERSION__
  metal::packed_float3 position;
  metal::packed_float3 normal;
  simd_float2 texcoord;
  half4 color;
#else
  float position[3];
  float normal[3];
  simd_float2 texcoord;
  float16x4_t color;
#endif
};

struct RigidTangentVertex3D
{
  RigidVertex3D base;
#ifdef __METAL_VERSION__
  metal::packed_float4 tangent;
#else
  float tangent[4];
#endif
};
static_assert(sizeof(RigidVertex3D) == 40, "rigid vertex layout mismatch");
static_assert(sizeof(RigidTangentVertex3D) == 56, "tangent vertex layout mismatch");

struct VertexDataModel3D
{
  simd_float3 position;
  simd_float3 normal;
  simd_float2 texcoord;
  simd_uint4  joints;
  simd_float4 weights;
#ifdef __METAL_VERSION__
  half4 color;
#else
  float16x4_t color;
#endif
  simd_float4 tangent; // xyz tangent, w handedness; w=0 derives a frame from UVs
};

struct SkyVisibilityUniforms {
 simd_float4 origin; // world origin, strength
 simd_float4 scale;  // reciprocal extent, normal bias
};

struct SunlightMaskUniforms {
 matrix_float4x4 viewToWorld;
 simd_float4 rect; // minX, minZ, inverse sizeX, inverse sizeZ
 simd_float4 transition; // centerX, centerZ, inner, outer
 simd_float4 control; // enabled, edgeFade, reserved, reserved
};
