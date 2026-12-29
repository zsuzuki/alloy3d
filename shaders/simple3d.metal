//
// Copyright 2024 Y.Suzuki(wave.suzuki.z@gmail.com)
//
#include "shader_def.h"
#include "environment.h"
#include "model_surface.h"
#include "shadow.h"

#include <metal_stdlib>
using namespace metal;
constant bool AlphaCoverage [[function_constant(0)]];
constant bool SolidSurface [[function_constant(1)]];
#ifndef ALLOY3D_CUSTOM_SURFACE
constant bool SharePositions [[function_constant(2)]];
constant bool PerFace = is_function_constant_defined(SharePositions) ? SharePositions : false;
#else
constant bool PerFace = false;
#endif

struct v2f
{
  float4 position [[position]];
  float3 normal;
  half4  color;
  float2 texcoord;
  float4 modelColor [[flat]];
  uint   mirrored [[flat]];
  float4 shadowPosition;
  float  viewDepth;
  float3 viewPosition;
  float4 tangent;
  float2 meshTexcoord;
  float2 coverage [[flat]];
};

//
//
//
vertex v2f simpleVert3d(device const VertexData3D *vertexData [[buffer(0)]],
                        device const Uniforms     &cameraData [[buffer(1)]],
                        uint                       vertexId [[vertex_id]])
{
  v2f o{};

  const device VertexData3D &vd = vertexData[vertexId];

  float4 pos  = float4(vd.position, 1.0);
  o.position  = cameraData.perspectiveTransform * cameraData.worldTransform * pos;
  o.viewDepth = cameraData.fogColorAndEnabled.w != 0 ? -(cameraData.worldTransform * pos).z : 0;
  if (cameraData.heightFogColorDensity.w > 0)
    o.viewPosition = (cameraData.worldTransform * pos).xyz;
  o.normal   = cameraData.worldNormalTransform * vd.normal;
  o.texcoord = vd.texcoord.xy;
  o.color    = vd.color;

  return o;
}

// Inverse transpose of the actual blended deformation, including node scale.
float3 TransformModelNormal(float4x4 matrix, float3 normal)
{
  float3 a = matrix[0].xyz, b = matrix[1].xyz, c = matrix[2].xyz;
  float  scale =
      max(max(max(abs(a.x), abs(a.y)), abs(a.z)),
          max(max(max(abs(b.x), abs(b.y)), abs(b.z)), max(max(abs(c.x), abs(c.y)), abs(c.z))));
  if (!(scale > 0.0) || !isfinite(scale))
    return float3(0.0);
  a /= scale;
  b /= scale;
  c /= scale;
  float3 x = cross(b, c), y = cross(c, a), z = cross(a, b);
  float  det = dot(a, x);
  if (abs(det) < 1e-8)
    return float3(0.0);
  return float3x3(x / det, y / det, z / det) * normal;
}

// Stride is uniform within each draw. Both model entry points (including
// shadow and outline passes) consume the same decoded attributes.
inline VertexDataModel3D ReadModelVertex(device const uchar *data, uint vertexId, uint stride)
{
  if (stride == 0)
    return reinterpret_cast<device const VertexDataModel3D *>(data)[vertexId];

  device const uchar *at = data + size_t(vertexId) * stride;
  device const auto &base = *reinterpret_cast<device const RigidVertex3D *>(at);
  VertexDataModel3D v{};
  v.position = float3(base.position);
  v.normal = float3(base.normal);
  v.texcoord = base.texcoord;
  v.color = base.color;
  if (stride == sizeof(RigidTangentVertex3D))
    v.tangent = float4(reinterpret_cast<device const RigidTangentVertex3D *>(at)->tangent);
  return v;
}

void SkinVertex(const thread VertexDataModel3D &vd, const device float4x4 *jointMatrices,
                thread float4 &position, thread float3 &normal, thread float &orientation,
                thread float3 &tangent, bool identityNode)
{
  // Unskinned geometry in model space still receives placement and wind below.
  if (identityNode)
  {
    position    = float4(vd.position, 1);
    normal      = vd.normal;
    orientation = 1;
    tangent     = vd.tangent.w != 0 ? vd.tangent.xyz : float3(0);
    return;
  }
  float4   weights = vd.weights;
  float    sum     = weights.x + weights.y + weights.z + weights.w;
  float4x4 transform;
  if (sum > 0.000001)
  {
    weights /= sum;
    transform = jointMatrices[vd.joints.x] * weights.x + jointMatrices[vd.joints.y] * weights.y +
                jointMatrices[vd.joints.z] * weights.z + jointMatrices[vd.joints.w] * weights.w;
  }
  else
    transform = jointMatrices[0];
  tangent     = vd.tangent.w != 0 ? (transform * float4(vd.tangent.xyz, 0)).xyz : float3(0);
  position    = transform * float4(vd.position, 1.0);
  normal      = TransformModelNormal(transform, vd.normal);
  orientation = determinant(float3x3(transform[0].xyz, transform[1].xyz, transform[2].xyz));
}

float3 UnitModelNormal(float3 normal)
{
  float magnitude = length(normal);
  return magnitude > 0.0 && isfinite(magnitude) ? normal / magnitude : float3(0.0);
}

// Deform after skinning, before placement. Analytic Jacobian keeps normals/tangents coherent.
void BendModelWind(thread float4 &position, thread float3 &normal, thread float3 &tangent,
                   constant MaterialUniforms &material, float phase)
{
  if (material.wind.z <= 0)
    return;
  float height = (position.y - material.windShape.x) * material.windShape.y;
  float u      = saturate(height);
  float wave =
      (sin(material.wind.w + phase) + .35f * sin(material.wind.w * 1.7777778f + phase * 1.7f)) /
      1.35f;
  float2 offset = material.wind.xy * (material.wind.z * wave);
  position.xz += offset * u * u;
  float2 slope = height > 0 && height < 1 ? offset * (2 * u * material.windShape.y) : float2(0);
  normal.y -= dot(slope, normal.xz);
  tangent.xz += slope * tangent.y;
}

inline void ExpandOutline(thread v2f &out, const device Uniforms &cameraData, float pixels)
{
  if (pixels <= 0)
    return;
  float2 dir = out.normal.xy;
  float2 aspect = float2(cameraData.perspectiveTransform[0].x /
                         cameraData.perspectiveTransform[1].y, 1);
  out.position.xy += aspect * dir * rsqrt(max(dot(dir, dir), .1f)) *
                     (pixels / 360.f) * out.position.w;
}

vertex v2f modelVert3d(device const uchar             *vertexData [[buffer(0)]],
                       device const Uniforms          &cameraData [[buffer(1)]],
                       device const float4x4          *jointMatrices [[buffer(3)]],
                       constant MaterialUniforms      &material [[buffer(5)]],
                       uint                            vertexId [[vertex_id]])
{
  v2f                             o{};
  const auto vd = ReadModelVertex(vertexData, vertexId, material.rigidVertexStride);
  float4                          position;
  float3                          normal;
  float                           orientation;
  float3                          tangent;
  SkinVertex(vd, jointMatrices, position, normal, orientation, tangent, material.highlight.w != 0);
  BendModelWind(position, normal, tangent, material, material.windShape.z);
  o.position = cameraData.perspectiveTransform * cameraData.worldTransform * position;
  o.viewDepth =
      cameraData.fogColorAndEnabled.w != 0 ? -(cameraData.worldTransform * position).z : 0;
  // Custom surfaces need view position even with highlights disabled or unlit materials.
#ifndef ALLOY3D_CUSTOM_SURFACE
  if (cameraData.planar.x != 0 || cameraData.volumeLightingEnabled || cameraData.punctualCount > 0 ||
      (material.highlight.x > 0 && material.highlight.z != 0 && material.parameters.w == 0) ||
      (material.surfaceDetail.x != 0 && material.pbr.x > 0) ||
      material.normalMapping.x != 0 || material.transmission.w > 0 || material.softDistance > 0 ||
      material.screenSurface.x > 0 || material.screenSurface.z > 0 ||
      cameraData.heightFogColorDensity.w > 0 || material.sunlightReceiver.x > 0 || cameraData.iblParameters.x > 0)
#endif
    o.viewPosition = (cameraData.worldTransform * position).xyz;
  o.normal         = UnitModelNormal(cameraData.worldNormalTransform * normal);
  ExpandOutline(o, cameraData, material.outline.w);
  o.texcoord       = vd.texcoord * material.textureTransform.xy + material.textureTransform.zw;
  o.meshTexcoord   = vd.texcoord;
  o.color          = vd.color;
  o.modelColor     = cameraData.modelColor;
  o.coverage       = material.coverage;
  o.shadowPosition = cameraData.shadowTransform * cameraData.worldTransform * position;
  o.mirrored       = orientation * determinant(float3x3(cameraData.worldTransform[0].xyz,
                                                        cameraData.worldTransform[1].xyz,
                                                        cameraData.worldTransform[2].xyz)) <
                     0;
  o.tangent        = float4((cameraData.worldTransform * float4(tangent, 0)).xyz,
                            vd.tangent.w * (o.mirrored ? -1.f : 1.f));
  return o;
}

template <typename Placement>
inline v2f TransformInstance(device const uchar *vertexData, device const Uniforms &cameraData,
                             device const float4x4 *jointMatrices,
                             const Placement &instance,
                             constant MaterialUniforms &material, uint vertexId)
{
  v2f                                 o{};
  const auto vd = ReadModelVertex(vertexData, vertexId, material.rigidVertexStride);
  float4                              position;
  float3                              normal;
  float                               orientation;
  float3                              tangent;
  SkinVertex(vd, jointMatrices, position, normal, orientation, tangent, material.highlight.w != 0);
  BendModelWind(position, normal, tangent, material, instance.windPhase);
  o.position  = cameraData.perspectiveTransform * instance.modelView * position;
  o.viewDepth = cameraData.fogColorAndEnabled.w != 0 ? -(instance.modelView * position).z : 0;
  // Custom surfaces need view position even with highlights disabled or unlit materials.
#ifndef ALLOY3D_CUSTOM_SURFACE
  if (cameraData.planar.x != 0 || cameraData.volumeLightingEnabled || cameraData.punctualCount > 0 ||
      (material.highlight.x > 0 && material.highlight.z != 0 && material.parameters.w == 0) ||
      (material.surfaceDetail.x != 0 && material.pbr.x > 0) ||
      material.normalMapping.x != 0 || material.transmission.w > 0 || material.softDistance > 0 ||
      material.screenSurface.x > 0 || material.screenSurface.z > 0 ||
      cameraData.heightFogColorDensity.w > 0 || material.sunlightReceiver.x > 0 || cameraData.iblParameters.x > 0)
#endif
    o.viewPosition = (instance.modelView * position).xyz;
  o.normal         = UnitModelNormal(instance.normalTransform * normal);
  ExpandOutline(o, cameraData, material.outline.w);
  o.texcoord       = vd.texcoord * material.textureTransform.xy + material.textureTransform.zw;
  o.meshTexcoord   = vd.texcoord;
  o.color          = vd.color;
  o.modelColor     = instance.color;
  o.coverage       = instance.coverage;
  o.shadowPosition = cameraData.shadowTransform * instance.modelView * position;
  o.mirrored       = orientation * determinant(float3x3(instance.modelView[0].xyz,
                                                        instance.modelView[1].xyz,
                                                        instance.modelView[2].xyz)) <
                     0;
  o.tangent        = float4((instance.modelView * float4(tangent, 0)).xyz,
                            vd.tangent.w * (o.mirrored ? -1.f : 1.f));
  return o;
}

vertex v2f modelInstanceVert3d(device const uchar                  *vertexData [[buffer(0)]],
                               device const Uniforms              &cameraData [[buffer(1)]],
                               device const float4x4              *jointMatrices [[buffer(3)]],
                               device const ModelInstanceUniforms *instances [[buffer(4)]],
                               constant MaterialUniforms          &material [[buffer(5)]],
                               uint vertexId [[vertex_id]], uint instanceId [[instance_id]])
{
  const device auto &instance = instances[instanceId];
  return TransformInstance(vertexData, cameraData, jointMatrices, instance, material, vertexId);
}

#ifndef ALLOY3D_CUSTOM_SURFACE
// Same layout, but the persistent prefix stores world transforms. The CPU
// compacts only the original placement indices in draw order for each part.
vertex v2f worldInstanceVert3d(device const uchar                  *vertexData [[buffer(0)]],
                               device const Uniforms              &cameraData [[buffer(1)]],
                               device const float4x4              *jointMatrices [[buffer(3)]],
                               device const ModelInstanceUniforms *instances [[buffer(4)]],
                               constant MaterialUniforms          &material [[buffer(5)]],
                               device const uint *visible [[buffer(6)]],
                               uint vertexId [[vertex_id]], uint instanceId [[instance_id]])
{
  const device auto &instance = instances[visible[instanceId]];
  // Match simd_mul's column order rather than re-associating the camera
  // translation with the projection on near-coincident triangles.
  float4x4 modelView;
  const float4x4 view = cameraData.worldTransform;
  for (uint i = 0; i < 4; ++i)
  {
    const float4 c = instance.modelView[i];
    float4 col = view[0] * c.x;
    col = fma(view[1], float4(c.y), col);
    col = fma(view[2], float4(c.z), col);
    modelView[i] = fma(view[3], float4(c.w), col);
  }
  ModelInstanceUniforms transformed = instance;
  transformed.modelView = modelView;
  transformed.normalTransform = cameraData.worldNormalTransform * instance.normalTransform;
  return TransformInstance(vertexData, cameraData, jointMatrices, transformed, material, vertexId);
}
#endif

fragment half4 simpleFrag3d(v2f in [[stage_in]], texture2d<half, access::sample> tex [[texture(0)]],
                            device const Uniforms &cameraData [[buffer(1)]])
{
  constexpr sampler s(address::repeat, filter::linear);

  half4 texel = tex.sample(s, in.texcoord).rgba;

  // assume light coming from (front-top-right)
  float3 l = normalize(float3(1.0, 1.0, 0.8));
  float3 n = normalize(in.normal);

  half ndotl = half(saturate(dot(n, l)));

  half3 illum = (in.color.rgb * texel.xyz * 0.1) + (in.color.rgb * texel.xyz * ndotl);

  return ApplyFog(half4(illum, in.color.a * texel.a), in.viewDepth, in.viewPosition, cameraData);
}

// Fixed 8x8 Bayer mask. Adjacent intervals partition the same samples exactly.
inline void ApplyModelCoverage(float2 pixel, float2 interval)
{
  if (interval.x <= 0 && interval.y >= 1)
    return;
  uint2 p    = uint2(pixel) & 7;
  uint  rank = 0;
  for (uint bit = 0; bit < 3; ++bit)
  {
    uint x = (p.x >> bit) & 1, y = (p.y >> bit) & 1;
    rank |= ((x ^ y) * 2 + y) << (4 - 2 * bit);
  }
  float threshold = (float(rank) + .5f) / 64.f;
  if (threshold < interval.x || threshold >= interval.y)
    discard_fragment();
}

inline half3 SceneSurfaceColor(half3 color, float2 pixel, float3 position, float3 normal,
                               constant MaterialUniforms &m, device const Uniforms &camera,
                               texture2d<half> scene, texture2d<float> depth)
{
  constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
  constexpr sampler depthSampler(coord::normalized, address::clamp_to_edge, filter::nearest);
  float2            uv       = pixel * camera.sceneParameters.yz;
  float             ownDepth = position.z * camera.sceneParameters.w;
  if (m.screenSurface.x > 0)
  {
    float2 offset =
        uv + float2(normal.x, -normal.y) * m.screenSurface.y * camera.sceneParameters.yz;
    // Reject foreground objects and offscreen displacement; use the undistorted background.
    if (any(offset < 0) || any(offset > 1) ||
        depth.sample(depthSampler, offset).r < ownDepth - .001f)
      offset = uv;
    color = mix(color, scene.sample(linearSampler, offset).rgb, half(m.screenSurface.x));
  }
  if (m.screenSurface.z > 0 && dot(normal, normal) > .5f)
  {
    float3 incident = camera.heightFogParameters.w > 0 ? normalize(position)
                                                       : float3(0, 0, camera.sceneParameters.w);
    float3 ray = reflect(incident, normal), origin = position + normal * .025f;
    float  previous = 0;
    for (uint i = 1; i <= 32; ++i)
    {
      float  distance = m.screenSurface.w * float(i) / 32.f;
      float3 point    = origin + ray * distance;
      float4 clip     = camera.perspectiveTransform * float4(point, 1);
      if (clip.w <= 0)
        break;
      float2 hit = clip.xy / clip.w * float2(.5f, -.5f) + .5f;
      if (any(hit <= 0) || any(hit >= 1) || clip.z < 0 || clip.z > clip.w)
        break;
      float gap = point.z * camera.sceneParameters.w - depth.sample(depthSampler, hit).r;
      if (gap >= 0 && gap < m.screenThickness && previous <= 0)
      {
        float edge    = saturate(min(min(hit.x, 1 - hit.x), min(hit.y, 1 - hit.y)) * 12.f);
        float fresnel = .02f + .98f * pow(1 - saturate(dot(-incident, normal)), 5.f);
        color         = mix(color,
                            scene.sample(linearSampler, hit).rgb,
                            half(m.screenSurface.z * fresnel * edge * (1 - float(i) / 33.f)));
        break;
      }
      previous = gap;
    }
  }
  return color;
}

// Dedicated back-face pass. Keep the normal material path and its facing
// correction independent, including on MSAA targets and mirrored placements.
fragment half4 modelOutline3d(v2f in [[stage_in]], bool frontFacing [[front_facing]],
                              device const Uniforms &cameraData [[buffer(1)]],
                              constant MaterialUniforms &material [[buffer(5)]],
                              texture2d<half> tex [[texture(0)]],
                              sampler colorSampler [[sampler(0)]])
{
  ApplyModelCoverage(in.position.xy, in.coverage);
  if (frontFacing != bool(in.mirrored))
    discard_fragment();
  if (material.parameters.x == 1 &&
      float(in.color.a * tex.sample(colorSampler, in.texcoord).a) < material.parameters.y)
    discard_fragment();
  return ApplyFog(half4(half3(material.outline.rgb), 1.h), in.viewDepth, in.viewPosition, cameraData);
}

// Same +/-X, +/-Y, +/-Z order and camera up axes as PointShadowCache.
inline float PointVisibility(float3 delta, float4 shadow, depth2d_array<float> maps)
{
  float3 a = abs(delta);
  float major = max(a.x, max(a.y, a.z));
  if (major <= 0) return 1;
  float depth = shadow.y + shadow.z / major;
  if (depth <= 0 || depth >= 1) return 1;
  float2 uv;
  uint face;
  if (a.x >= max(a.y, a.z)) {
    face = delta.x > 0 ? 0 : 1;
    uv = float2(delta.x > 0 ? -delta.z : delta.z, delta.y);
  } else if (a.y >= a.z) {
    face = delta.y > 0 ? 2 : 3;
    uv = float2(delta.x, delta.y > 0 ? -delta.z : delta.z);
  } else {
    face = delta.z > 0 ? 4 : 5;
    uv = float2(delta.z > 0 ? delta.x : -delta.x, delta.y);
  }
  constexpr sampler pcf(coord::normalized, address::clamp_to_edge, filter::linear,
                        compare_func::less_equal);
  return maps.sample_compare(pcf, uv * (.5f / major) + .5f, uint(shadow.x) - 1 + face,
                             depth - shadow.w);
}

fragment half4 modelFrag3d(
#ifndef ALLOY3D_CUSTOM_SURFACE
    uint face [[primitive_id, function_constant(PerFace)]],
    device const RigidVertex3D *faceVertices [[buffer(0), function_constant(PerFace)]],
    device const ushort *faceIndices [[buffer(2), function_constant(PerFace)]],
#endif
    v2f source [[stage_in]], bool frontFacing [[front_facing]],
    device const Uniforms          &cameraData [[buffer(1)]],
    constant MaterialUniforms      &material [[buffer(5)]],
    texture2d<half, access::sample> tex [[texture(0)]], depth2d<float> shadowMap [[texture(1)]],
    sampler colorSampler [[sampler(0)]], texture2d<half> normalMap [[texture(2)]],
    texture2d<half> roughnessMap [[texture(3)]], texture2d<half> occlusionMap [[texture(4)]],
    texture2d<half> sceneColor [[texture(5)]], texture2d<float> sceneDepth [[texture(6)]],
    texture2d<half> sunlightMap [[texture(7)]], texture2d<half> emissiveMap [[texture(8)]],
    texturecube<half> environmentSpecular [[texture(9)]],
    texturecube<half> environmentDiffuse [[texture(10)]],
    texture2d<half> environmentBRDF [[texture(11)]],
    device const PunctualUniforms *lights [[buffer(8)]],
    device const ushort *cells [[buffer(9)]],
    constant LightGridUniforms &grid [[buffer(10)]],
    depth2d_array<float> pointDepth [[texture(12)]],
    texture3d<half> skyVisibility [[texture(13)]],
    constant SkyVisibilityUniforms &sky [[buffer(11)]],
    texture3d<half> probes [[texture(14)]],
    texture2d<half> reflectedScene [[texture(15)]],
    constant SkyVisibilityUniforms &field [[buffer(12)]],
    texture3d<half> iblVisibility [[texture(16)]],
    constant SkyVisibilityUniforms &cover [[buffer(13)]],
    constant SunlightMaskUniforms &sunlight [[buffer(7)]]
#ifdef ALLOY3D_CUSTOM_SURFACE
                                               ,
    constant float4 &parameters [[buffer(6)]]
#endif
)
{
  v2f in = source;
#ifndef ALLOY3D_CUSTOM_SURFACE
  if (PerFace)
  {
    // The original three corners agree on color and normal. Only positions
    // are shared. Each primitive still uses its own original face attributes.
    const auto &v = faceVertices[faceIndices[face * 3]];
    in.normal     = UnitModelNormal(cameraData.worldNormalTransform * float3(v.normal));
    in.color      = v.color;
    in.texcoord   = 0;
    in.modelColor = cameraData.modelColor;
  }
#endif
  const bool front = frontFacing != bool(in.mirrored);
  if (!SolidSurface)
  {
    ApplyModelCoverage(in.position.xy, in.coverage);
    if (cameraData.planar.x < 0 &&
        (sunlight.viewToWorld * float4(in.viewPosition, 1)).y <= cameraData.planar.y + .01f)
      discard_fragment();
    // Fragment culling allows mixed mirrored placements in one instance batch.
    if (!front && material.parameters.z == 0)
      discard_fragment();
  }
  half4 baseColor = in.color * tex.sample(colorSampler, in.texcoord).rgba;
  // Keep the binary-cutout discard outside the derivative branch. In particular,
  // discarded samples must never update depth when a later opaque draw overlaps.
  if (!SolidSurface && material.parameters.x == 1 && !AlphaCoverage &&
      float(baseColor.a) < material.parameters.y)
    discard_fragment();
  float maskCoverage = 1;
  if (!SolidSurface && material.parameters.x == 1 && AlphaCoverage)
  {
    float alpha = float(baseColor.a);
    maskCoverage =
        saturate((alpha - material.parameters.y) / max(fwidth(alpha), 1.f / 255.f) + .5f);
    if (maskCoverage <= 0)
      discard_fragment();
  }
  if (SolidSurface || material.parameters.x != 2)
    baseColor.a = half(maskCoverage);
  // Placement alpha is an explicit application fade, applied after glTF alpha rules.
  baseColor *= half4(in.modelColor);
  if (material.softDistance > 0 && cameraData.sceneParameters.x > 0)
  {
    constexpr sampler depthSampler(coord::normalized, address::clamp_to_edge, filter::nearest);
    float             opaqueDepth =
        sceneDepth.sample(depthSampler, in.position.xy * cameraData.sceneParameters.yz).r;
    baseColor.a *= half(saturate((opaqueDepth - in.viewPosition.z * cameraData.sceneParameters.w) /
                                 material.softDistance));
  }
  float normalLength = length(in.normal);
  bool  unlit        = material.parameters.w != 0 || normalLength < 0.001;
#ifndef ALLOY3D_CUSTOM_SURFACE
  if (material.parameters.w != 0 && material.screenSurface.x == 0 && material.screenSurface.z == 0 &&
      cameraData.planar.x >= 0)
    return ApplyFog(baseColor, in.viewDepth, in.viewPosition, cameraData);
#endif
  float3 n = normalLength >= 0.001 ? in.normal / normalLength : float3(0);
  if (!PerFace && material.normalMapping.x != 0 && !unlit)
  {
    float3 t          = in.tangent.xyz;
    float  handedness = in.tangent.w;
    if (handedness == 0)
    {
      float3 dx = dfdx(in.viewPosition), dy = dfdy(in.viewPosition);
      float2 ux = dfdx(in.meshTexcoord), uy = dfdy(in.meshTexcoord);
      float  det = ux.x * uy.y - ux.y * uy.x;
      if (abs(det) > 1e-12)
      {
        t          = (dx * uy.y - dy * ux.y) / det;
        float3 b   = (dy * ux.x - dx * uy.x) / det;
        handedness = dot(cross(n, t), b) < 0 ? -1.f : 1.f;
      }
    }
    t = UnitModelNormal(t - n * dot(n, t));
    if (handedness != 0 && dot(t, t) > .5f)
    {
      float3 mapped = float3(normalMap.sample(colorSampler, in.texcoord).xyz) * 2 - 1;
      mapped.xy *= material.normalMapping.y;
      float3 result =
          UnitModelNormal(t * mapped.x + cross(n, t) * handedness * mapped.y + n * mapped.z);
      if (dot(result, result) > .5f)
        n = result;
    }
  }
  if (!front)
    n = -n;
  float3 l                 = normalize(-cameraData.lightDirectionAndAmbient.xyz);
  // Missing normals use unlit lighting, but only KHR_materials_unlit disables emission.
  half3  emissive = material.parameters.w != 0 ? half3(0) : half3(material.emissive.rgb) *
      (material.pbr.y != 0 ? emissiveMap.sample(colorSampler, in.texcoord).rgb : half3(1));
  bool   modifiedRoughness = false;
  float  roughness = 1, occlusion = 1, metallic = 0;
  if (material.surfaceDetail.x != 0 && !unlit)
  {
    uint flags = uint(material.surfaceDetail.w);
    roughness =
        saturate(material.surfaceDetail.y *
                 ((flags & 1) ? float(roughnessMap.sample(colorSampler, in.texcoord).g) : 1.f));
    metallic = saturate(material.pbr.x *
        ((flags & 1) ? float(roughnessMap.sample(colorSampler, in.texcoord).b) : 1.f));
    if (flags & 2)
      occlusion = mix(
          1.f, float(occlusionMap.sample(colorSampler, in.texcoord).r), material.surfaceDetail.z);
  }
#ifdef ALLOY3D_CUSTOM_MATERIAL
  ModelMaterial        input{float3(baseColor.rgb), n, roughness, occlusion, float3(emissive), metallic};
  ModelMaterialContext context{in.texcoord,
                               in.viewPosition,
                               material.highlight.z != 0 ? UnitModelNormal(-in.viewPosition)
                                                         : float3(0, 0, 1),
                               unlit};
  ModelMaterial        result = alloy3dMaterial(input, context, parameters);
  // Invalid user output falls back per channel; a bad normal does not poison the frame.
  if (all(isfinite(result.baseColor)))
    baseColor.rgb = half3(clamp(result.baseColor, 0.f, 64.f));
  if (any(result.normal != n) && all(isfinite(result.normal)) &&
      dot(result.normal, result.normal) > 1e-8f)
    n = UnitModelNormal(result.normal);
  if (isfinite(result.roughness))
  {
    modifiedRoughness = result.roughness != roughness;
    roughness         = saturate(result.roughness);
  }
  if (isfinite(result.metallic))
    metallic = saturate(result.metallic);
  if (isfinite(result.occlusion))
    occlusion = saturate(result.occlusion);
  if (all(isfinite(result.emissive)) && any(result.emissive != input.emissive))
    emissive = half3(clamp(result.emissive, 0.f, 64.f));
#endif
  // Sample after normal mapping. Keep material AO available separately to
  // custom shaders and apply the volume only to the indirect components.
  float indirectAO = occlusion;
  if (!unlit && sky.origin.w > 0)
  {
    float3 probe = (sunlight.viewToWorld * float4(in.viewPosition + sky.scale.w * n, 1)).xyz;
    float3 uvw = (probe - sky.origin.xyz) * sky.scale.xyz;
    if (all(uvw >= 0) && all(uvw <= 1)) {
      constexpr sampler tri(address::clamp_to_edge, filter::linear);
      indirectAO *= mix(1.f, float(skyVisibility.sample(tri, uvw, level(0.f)).r), sky.origin.w);
    }
  }
  half3 ambientColor = cameraData.iblParameters.x > 0 ? half3(0) : EnvironmentAmbient(n, cameraData) * half(indirectAO);
  half  diffuse      = half(saturate(dot(n, l)) * saturate(cameraData.lightColorAndDiffuse.w));
  half  shadow =
      unlit ? half(1) : ShadowVisibility(in.shadowPosition, cameraData.shadowParameters, shadowMap);
  if (!unlit && material.sunlightReceiver.x > 0 && sunlight.control.x > 0) {
    float2 world = (sunlight.viewToWorld * float4(in.viewPosition,1)).xz;
    float2 uv = (world - sunlight.rect.xy) * sunlight.rect.zw;
    if (all(uv >= 0) && all(uv <= 1)) {
      constexpr sampler maskSampler(address::clamp_to_edge, filter::linear);
      float staticVisibility = float(sunlightMap.sample(maskSampler,uv).r);
      float2 metresToEdge = min(uv,1-uv) / sunlight.rect.zw;
      float edgeWeight = smoothstep(0.f,sunlight.control.y,min(metresToEdge.x,metresToEdge.y));
      float2 delta = abs(world-sunlight.transition.xy);
      float farWeight = smoothstep(sunlight.transition.z,sunlight.transition.w,max(delta.x,delta.y));
      // Two observations of the same sun: never multiply their occlusion.
      // Dynamic character/leaf shadows remain present throughout the transition.
      shadow = min(shadow,half(mix(1.f,staticVisibility,farWeight*edgeWeight)));
    }
  }
  half3 lightColor = half3(cameraData.lightColorAndDiffuse.xyz);
  half3 litColor =
      unlit ? baseColor.rgb : baseColor.rgb * half(1 - metallic) *
          (ambientColor + diffuse * shadow * lightColor);
  half3 specularColor     = half3(0);
  half3 transmissionColor = half3(0);
  if (!unlit && material.transmission.w > 0)
  {
    float3 v = material.highlight.z != 0 ? UnitModelNormal(-in.viewPosition) : float3(0, 0, 1);
    float  forward    = saturate(dot(-l, v));
    float  back       = saturate(-dot(n, l));
    transmissionColor = baseColor.rgb * lightColor * half3(material.transmission.rgb) *
                        half(material.transmission.w * back * (.35f + .65f * forward * forward) *
                             saturate(cameraData.lightColorAndDiffuse.w) * float(shadow));
    litColor += transmissionColor;
  }
  if (!unlit && (material.highlight.x > 0 || metallic > 0) && diffuse > 0 && shadow > 0)
  {
    // Orthographic rays are parallel. Perspective rays point toward the camera origin.
    float3 v   = material.highlight.z != 0 ? UnitModelNormal(-in.viewPosition) : float3(0, 0, 1);
    float3 sum = l + v;
    float  h2  = dot(sum, sum);
    if (dot(n, v) > 0 && h2 > 1e-8f)
    {
      float nh       = saturate(dot(n, sum * rsqrt(h2)));
      float exponent = material.surfaceDetail.x != 0 || modifiedRoughness
                           ? clamp(2.f / max(roughness * roughness, .015f) - 2.f, 1.f, 128.f)
                           : material.highlight.y;
      float specular = material.highlight.x * pow(nh, exponent) *
                       saturate(cameraData.lightColorAndDiffuse.w) * float(shadow);
      // Preserve legacy dielectric highlights at metallic=0. Metals use GGX/Smith
      // direct-light reflection, with baseColor as conductor F0.
      float nv = max(saturate(dot(n, v)), 1e-4f), nl = saturate(dot(n, l));
      float vh = saturate(dot(v, sum * rsqrt(h2)));
      float alpha = max(roughness * roughness, .04f), a2 = alpha * alpha;
      float denominator = nh * nh * (a2 - 1) + 1;
      float distribution = a2 / (M_PI_F * denominator * denominator);
      float geometry = 2 * nv / (nv + sqrt(a2 + (1-a2)*nv*nv)) *
                       2 * nl / (nl + sqrt(a2 + (1-a2)*nl*nl));
      float3 fresnel = float3(baseColor.rgb) + (1-float3(baseColor.rgb)) * pow(1-vh, 5.f);
      float3 conductor = fresnel * (distribution * geometry / (4 * nv)) *
          saturate(cameraData.lightColorAndDiffuse.w) * float(shadow);
      specularColor = half3(mix(float3(specular), conductor, metallic)) * lightColor;
      litColor += specularColor;
    }
  }
  if (!unlit && cameraData.punctualCount > 0)
  {
    float3 direct = 0;
    float3 albedo = float3(baseColor.rgb);
    float3 v = material.highlight.z != 0 ? UnitModelNormal(-in.viewPosition) : float3(0,0,1);
    float nv = saturate(dot(n,v));
    float exponent = material.surfaceDetail.x != 0 || modifiedRoughness
        ? clamp(2.f / max(roughness * roughness, .015f) - 2.f, 1.f, 128.f)
        : material.highlight.y;
    uint count = cameraData.punctualCount, offset = 0;
    if (grid.dimensions.w) {
      float3 world = (sunlight.viewToWorld * float4(in.viewPosition, 1)).xyz;
      float3 cell = floor((world - grid.origin.xyz) * grid.origin.w);
      uint3 dims = grid.dimensions.xyz;
      if (all(cell >= 0) && all(cell < float3(dims))) {
        uint3 p = uint3(cell);
        offset = (1 + p.x + dims.x * (p.y + dims.y * p.z)) * grid.dimensions.w;
      }
      count = cells[offset];
    }
    for (uint i = 0; i < count; ++i)
    {
      PunctualUniforms light = lights[grid.dimensions.w ? uint(cells[offset + 1 + i]) : i];
      float3 ray = -light.direction.xyz;
      float attenuation = 1;
      if (light.position.w >= 0)
      {
        float3 delta = light.position.xyz - in.viewPosition;
        float d2 = max(dot(delta, delta), 1.e-8f);
        ray = delta * rsqrt(d2);
        float r2 = d2 * light.position.w * light.position.w;
        float cone = saturate(dot(-ray, light.direction.xyz) * light.direction.w + light.color.w);
        attenuation = saturate(1 - r2*r2) * (cone * cone) / d2;
      }
      float nl = saturate(dot(n, ray));
      if (nl * attenuation <= 0)
        continue;
      if (light.shadow.x > 0) {
        float3 delta = cameraData.iblViewToWorld * (in.viewPosition - light.position.xyz);
        attenuation *= mix(1.f, PointVisibility(delta, light.shadow, pointDepth), light.direction.w);
      }
      float3 response = albedo * ((1-metallic) * nl);
      if (nv > 0 && (metallic > 0 || material.highlight.x > 0))
      {
        float3 h = UnitModelNormal(ray + v);
        float nh = saturate(dot(n,h));
        float spec = material.highlight.x * pow(nh,exponent);
        float alpha = max(roughness * roughness, .04f), a2 = alpha * alpha;
        float denom = nh * nh * (a2 - 1) + 1;
        float distribution = a2 / (M_PI_F * denom * denom);
        float geometry = nl / ((nv + sqrt(a2 + (1-a2)*nv*nv)) * (nl + sqrt(a2 + (1-a2)*nl*nl)));
        float3 fresnel = albedo + (1-albedo) * pow(1-saturate(dot(v,h)),5.f);
        response += mix(float3(spec), fresnel * (distribution * geometry), metallic);
      }
      direct += response * light.color.rgb * attenuation;
    }
    litColor = half3(min(float3(litColor) + direct, float3(65504)));
  }
  if (!unlit && cameraData.iblParameters.x > 0)
  {
    constexpr sampler environmentSampler(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float3 v = material.highlight.z != 0 ? UnitModelNormal(-in.viewPosition) : float3(0,0,1);
    float nv = saturate(dot(n,v));
    float3 wn = cameraData.iblViewToWorld * n;
    float3 wr = cameraData.iblViewToWorld * reflect(-v,n);
    float cs = cos(cameraData.iblParameters.z), sn = sin(cameraData.iblParameters.z);
    wn = float3(cs*wn.x-sn*wn.z,wn.y,sn*wn.x+cs*wn.z);
    wr = float3(cs*wr.x-sn*wr.z,wr.y,sn*wr.x+cs*wr.z);
    float3 f0 = mix(float3(.04f),float3(baseColor.rgb),metallic);
    float3 fresnel = f0 + (max(float3(1-roughness),f0)-f0)*pow(1-nv,5.f);
    float3 irradiance = float3(environmentDiffuse.sample(environmentSampler,wn).rgb);
    float3 radiance = float3(environmentSpecular.sample(environmentSampler,wr,level(roughness*cameraData.iblParameters.w)).rgb);
    float2 brdf = float2(environmentBRDF.sample(environmentSampler,float2(nv,roughness)).rg);
    float3 diffuseIBL = irradiance * float3(baseColor.rgb) * (1-metallic) * (1-fresnel) * indirectAO;
    float3 specularIBL = radiance * (f0*brdf.x+brdf.y) * indirectAO;
    float gain = cameraData.iblParameters.y;
    if (cover.origin.w > 0)
    {
      float3 probe = (sunlight.viewToWorld * float4(in.viewPosition + cover.scale.w * n, 1)).xyz;
      float3 uvw = (probe - cover.origin.xyz) * cover.scale.xyz;
      if (all(uvw >= 0) && all(uvw <= 1)) {
        constexpr sampler tri(address::clamp_to_edge, filter::linear);
        gain *= mix(1.f, float(iblVisibility.sample(tri, uvw, level(0.f)).r), cover.origin.w);
      }
    }
    ambientColor = half3(irradiance * (1-fresnel) * indirectAO * gain);
    specularColor = half3(min(float3(specularColor) + specularIBL * gain, float3(65504)));
    litColor = half3(min(float3(litColor) + (diffuseIBL+specularIBL)*gain, float3(65504)));
  }
  if (!unlit && field.origin.w > 0.f && metallic < 1.f)
  {
    float3 probe = (sunlight.viewToWorld * float4(in.viewPosition + field.scale.w*n, 1)).xyz;
    float3 uvw = (probe - field.origin.xyz) * field.scale.xyz;
    if (all(uvw >= 0) && all(uvw <= 1))
    {
      constexpr sampler tri(address::clamp_to_edge, filter::linear);
      // Two slabs in a single texture. Stay half a texel from the shared boundary.
      float halfTexel = .5f / float(probes.get_depth());
      uvw.z = clamp(.5f * uvw.z, halfTexel, .5f - halfTexel);
      float3 energy = float3(probes.sample(tri, uvw, level(0.f)).rgb);
      uvw.z += .5f;
      float3 moment = (float3(probes.sample(tri, uvw, level(0.f)).rgb) * 255.f - 128.f) / 127.f;
      float lum = dot(energy, float3(.2126f, .7152f, .0722f));
      float3 worldNormal = cameraData.iblViewToWorld * n;
      // First-order cosine convolution. Baked rays already include occlusion
      // from buildings, so only apply local material AO.
      float response = clamp(1.f + 2.f * dot(worldNormal, moment) / max(lum,.008f), 0.f, 3.f);
      half3 indirect = half3(energy * (response * field.origin.w * occlusion));
      ambientColor += indirect;
      litColor += baseColor.rgb * half(1.f - metallic) * indirect;
    }
  }
  litColor += emissive;
#ifdef ALLOY3D_CUSTOM_SURFACE
  half         ambient = half(saturate(cameraData.lightDirectionAndAmbient.w));
  ModelSurface surface{float3(baseColor.rgb),
                       float3(litColor),
                       n,
                       in.texcoord,
                       float3(lightColor),
                       float(ambient),
                       float(diffuse),
                       float(shadow),
                       unlit,
                       float3(ambientColor),
                       float3(specularColor),
                       in.viewPosition,
                       material.highlight.z != 0 ? UnitModelNormal(-in.viewPosition)
                                                 : float3(0, 0, 1),
                       l,
                       saturate(cameraData.lightColorAndDiffuse.w),
                       roughness,
                       occlusion,
                       float3(transmissionColor),
                       metallic,
                       float3(emissive),
                       (sunlight.viewToWorld * float4(in.viewPosition, 1)).xyz,
                       (sunlight.viewToWorld * float4(n, 0)).xyz};
  litColor = half3(alloy3dShade(surface, parameters));
#endif
  half4 output = ApplyFog(half4(litColor, baseColor.a), in.viewDepth, in.viewPosition, cameraData);
  if (cameraData.sceneParameters.x > 0 &&
      (material.screenSurface.x > 0 || material.screenSurface.z > 0))
    output.rgb = SceneSurfaceColor(output.rgb,
                                   in.position.xy,
                                   in.viewPosition,
                                   n,
                                   material,
                                   cameraData,
                                   sceneColor,
                                   sceneDepth);
  if (cameraData.planar.x < 0)
  {
    float far = cameraData.planar.w;
    return output * half(1.f - smoothstep(far*.82f, far, -in.viewPosition.z));
  }
  if (cameraData.planar.x > 0 && material.sunlightReceiver.y > 0 && !unlit)
  {
    float3 world = (sunlight.viewToWorld * float4(in.viewPosition, 1)).xyz;
    float3 normal = (sunlight.viewToWorld * float4(in.normal, 0)).xyz;
    if (abs(world.y - cameraData.planar.y) <= .01f && normal.y > .85f)
    {
      // Mirroring the up vector keeps the camera right-handed and reverses screen X.
      float4 clip = cameraData.perspectiveTransform * float4(in.viewPosition, 1);
      float2 uv = .5f - .5f * clip.xy / clip.w;
      float r = cameraData.planar.z;
      float2 p = world.xz;
      float t = cameraData.planar.w;
      float pool = smoothstep(-.7f, .9f, sin(3.1f*p.x + 2.3f*p.y) + .63f*sin(5.7f*p.y - 4.2f*p.x)
                               + .34f*sin(20.f*p.y + 11.f*p.x));
      float rough = r * (1.f - .64f*pool);
      float fade = 1.f - smoothstep(6.f, 21.f, length(in.viewPosition));
      float2 wave = sin(p * float2(61, 92) + sin(p.yx * 36.f) * 2.f + t * 1.6f);
      uv += rough * wave * float2(.008f, .028f) * fade;
      float2 stepUV = float2(.0022f * wave.x, .014f) * rough;
      constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear);
      half4 c = reflectedScene.sample(linearClamp, uv) * .4h;
      for (int i = 1; i <= 2; ++i)
        c += (reflectedScene.sample(linearClamp, uv + i*stepUV) +
              reflectedScene.sample(linearClamp, uv - i*stepUV)) * (i == 1 ? .2h : .1h);
      float grazing = 1.f - saturate(abs(dot(n, normalize(in.viewPosition))));
      float k = cameraData.planar.x * (.27f + .73f * grazing * grazing) * (1.f - .8f * rough);
      output.rgb = output.rgb * (1.h - c.a * half(k)) + c.rgb * half(k);
    }
  }
  return output;
}

vertex v2f textVert3d(device const VertexData3D *vertexData [[buffer(0)]],
                      device const Uniforms &cameraData [[buffer(1)]], uint vertexId [[vertex_id]])
{
  v2f o{};

  const device VertexData3D &vd = vertexData[vertexId];

  float4 pos  = float4(vd.position, 1.0);
  o.position  = cameraData.perspectiveTransform * cameraData.worldTransform * pos;
  o.viewDepth = cameraData.fogColorAndEnabled.w != 0 ? -(cameraData.worldTransform * pos).z : 0;
  if (cameraData.heightFogColorDensity.w > 0)
    o.viewPosition = (cameraData.worldTransform * pos).xyz;
  o.normal   = float3(0.0, 0.0, 0.0);
  o.texcoord = vd.texcoord.xy;
  o.color    = vd.color;

  return o;
}

fragment half4 textFrag3d(v2f in [[stage_in]], texture2d<half, access::sample> tex [[texture(0)]],
                          device const Uniforms &cameraData [[buffer(1)]])
{
  constexpr sampler s(address::clamp_to_edge, filter::linear);
  half4             texel = tex.sample(s, in.texcoord).rgba;
  return ApplyFog(in.color * texel, in.viewDepth, in.viewPosition, cameraData);
}

// Same skinning, winding and MASK coverage as the color pass. No color attachment.
fragment void shadowModelFrag3d(v2f in [[stage_in]], bool frontFacing [[front_facing]],
                                constant MaterialUniforms      &material [[buffer(5)]],
                                texture2d<half, access::sample> tex [[texture(0)]],
                                sampler                         colorSampler [[sampler(0)]],
                                texture2d<half>                 normalMap [[texture(2)]])
{
  ApplyModelCoverage(in.position.xy, in.coverage);
  if ((frontFacing == bool(in.mirrored)) && material.parameters.z == 0)
    discard_fragment();
  if (material.parameters.x == 1)
  {
    if (float(in.color.a * tex.sample(colorSampler, in.texcoord).a) < material.parameters.y)
      discard_fragment();
  }
}
