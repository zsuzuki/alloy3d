#include "shadow.h"
#include <metal_stdlib>
using namespace metal;
struct PostVertex
{
  float4 position [[position]];
  float2 uv;
};
vertex PostVertex postProcessVertex(uint id [[vertex_id]])
{
  float2 p = float2(id == 1 ? 3.f : -1.f, id == 2 ? 3.f : -1.f);
  return {float4(p, 0, 1), p * float2(.5, -.5) + .5};
}
inline half4 finishToneMap(float3 color, half alpha, float4 parameters)
{
  color = select(clamp(color, 0.f, 65504.f), float3(0), isnan(color)) * parameters.x;
  if (parameters.y == 1)
    color = color / (1 + color);
  if (parameters.y == 2)
    // Krzysztof Narkowicz, "ACES Filmic Tone Mapping Curve" (2016), CC0-1.0.
    // https://knarkowicz.wordpress.com/2016/01/06/aces-filmic-tone-mapping-curve/
    // Coefficients inlined into the Metal expression; see THIRD_PARTY_NOTICES.md.
    color = saturate((color * (2.51f * color + .03f)) / (color * (2.43f * color + .59f) + .14f));
  return half4(half3(color), alpha);
}

inline float3 reconstructVolume(texture2d<half> volume, float2 uv, float depth, bool rejectForeground)
{
  float2            p     = uv * float2(volume.get_width(), volume.get_height()) - .5f;
  int2              base  = int2(floor(p));
  float2            f     = fract(p);
  float             total = 0;
  float3            sum   = 0;
  for (int y = 0; y < 2; ++y)
    for (int x = 0; x < 2; ++x)
    {
      uint2  q      = uint2(clamp(
          base + int2(x, y), int2(0), int2(volume.get_width() - 1, volume.get_height() - 1)));
      float4 v      = float4(volume.read(q));
      float  weight = (x ? f.x : 1 - f.x) * (y ? f.y : 1 - f.y) / (1 + abs(v.a - depth) * 8.f);
      sum += v.rgb * weight;
      total += weight;
    }
  // A thin foreground object can miss every half-resolution tap. In that
  // case avoid normalizing a distant, bright shaft back onto its silhouette.
  return sum / max(total, rejectForeground ? .12f : 1e-6f);
}

fragment half4 toneMapFragment(PostVertex in [[stage_in]], texture2d<half> hdr [[texture(0)]],
                               constant float4 &parameters [[buffer(0)]],
                               texture2d<half>  bloom [[texture(1)]],
                               texture2d<half>  volume [[texture(2)]],
                               texture2d<float> sceneDepth [[texture(3)]])
{
  constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
  half4             sample = hdr.sample(s, in.uv);
  float3            color  = float3(sample.rgb);
  if (parameters.z > 0)
    color += float3(bloom.sample(s, in.uv).rgb) * parameters.z;
  if (parameters.w > 0)
  {
    constexpr sampler nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
    float             depth = min(sceneDepth.sample(nearest, in.uv).r, 10000.f);
    color += reconstructVolume(volume, in.uv, depth, false);
  }
  return finishToneMap(color, sample.a, parameters);
}

// Reconstruct perspective view positions in X-right, Y-down, Z-forward space.
inline float3 aoPoint(depth2d<float, access::read> depth, int2 p, int2 size, float4 proj)
{
  p       = clamp(p, int2(0), size - 1);
  float z = proj.w / (depth.read(uint2(p)) + proj.z);
  return float3(((float2(p) + .5f) * 2.f / float2(size) - 1.f) / proj.xy, 1.f) * z;
}

// Specialise the existing pass so the single-scale path keeps its 24 samples.
template <bool multi>
inline void occlusionAt(depth2d<float, access::read> depth, texture2d<half, access::write> ao,
                        float4 proj, uint2 tid)
{
  int2   size(depth.get_width(), depth.get_height()), p = int2(tid) * 2;
  float3 c   = aoPoint(depth, p, size, proj);
  float  occ = 0;
  if (c.z < (multi ? 108.f : 65.f) && all(p > 0) && all(p < size - 1))
  {
    // Prefer derivatives on the same side of an edge.
    float3          l = c - aoPoint(depth, p - int2(1, 0), size, proj);
    float3          r = aoPoint(depth, p + int2(1, 0), size, proj) - c;
    float3          t = c - aoPoint(depth, p - int2(0, 1), size, proj);
    float3          b = aoPoint(depth, p + int2(0, 1), size, proj) - c;
    float3          n = normalize(cross(abs(t.z) < abs(b.z) ? t : b, abs(l.z) < abs(r.z) ? l : r));
    constexpr float radius = .9f;
    float           pixels = min(.5f * size.y * proj.y * radius / c.z, 128.f);
    constexpr float contact = .15f, broad = 2.7f;
    float density = .5f * size.y * proj.y / c.z;
    float span    = min(density * broad, 192.f);
    // Deterministic interleaved angles and sample radii; no frame-to-frame jitter.
    float  jitter = fract(52.982f * fract(dot(float2(tid), float2(.06711f, .00584f))));
    float2 dir    = float2(cos(jitter * .7854f), sin(jitter * .7854f));
    for (int a = 0; a < 8; ++a)
    {
      float horizon = 0, nearHorizon = 0, wideHorizon = 0;
      float phase = fract(jitter + a * .618f);
      for (int i = 0; i < (multi ? 5 : 3); ++i)
      {
        float u = (float(i) + .52f + .45f * fract(jitter + a * .618f)) / 3.f;
        float offset = pixels * u * u;
        // One tightly spaced tap for trim and one beyond the standard radius.
        if (multi && i == 3)
          offset = min(density * contact * (.06f + .12f * phase), 4.f);
        if (multi && i == 4)
          offset = span * (.42f + .39f * phase);
        int2 q = p + int2(round(dir * max(2.f, offset)));
        if (any(q < 0) || any(q >= size))
          continue;
        float3 v     = aoPoint(depth, q, size, proj) - c;
        float  d2    = dot(v, v);
        float  angle = (dot(v, n) - .003f) * rsqrt(max(d2, .00001f)) - .055f;
        if (i < 3)
          horizon = max(horizon, angle * saturate(1.f - d2 / (radius * radius)));
        if (multi)
        {
          nearHorizon = max(nearHorizon, angle * saturate(1.f - d2 / (contact * contact)));
          // A distant background behind a near silhouette is not a contact.
          // Suppress broad taps pointing almost straight towards the eye.
          float facing = saturate(1.25f - v.z * v.z / max(d2, .00001f));
          wideHorizon = max(wideHorizon, angle * facing * saturate(1.f - d2 / (broad * broad)));
        }
      }
      if (multi)
      {
        // Preserve the standard horizon. Only the excess of the wider
        // horizon contributes, so one blocker cannot add three full shadows.
        float local = max(horizon, nearHorizon);
        float detail = nearHorizon * (1.f - smoothstep(12.f, 32.f, c.z));
        occ += 1.65f * local + .46f * detail + .52f * max(0.f, wideHorizon - local);
      }
      else
        occ += horizon;
      dir = float2(dir.x - dir.y, dir.x + dir.y) * .70710678f;
    }
    if (multi)
      occ = min(.62f, occ / 8.f) * (1.f - smoothstep(54.f, 108.f, c.z));
    else
      occ = min(.50f, occ * (1.65f / 8.f)) * (1.f - smoothstep(42.f, 65.f, c.z));
  }
  ao.write(half4(occ, min(c.z, 60000.f), 0, 1), tid);
}

kernel void screenOcclusion(depth2d<float, access::read>   depth [[texture(0)]],
                            texture2d<half, access::write> ao [[texture(1)]],
                            constant float4               &proj [[buffer(0)]],
                            uint2                          tid [[thread_position_in_grid]])
{
  occlusionAt<false>(depth, ao, proj, tid);
}

kernel void screenOcclusionMultiScale(depth2d<float, access::read>   depth [[texture(0)]],
                            texture2d<half, access::write> ao [[texture(1)]],
                            constant float4               &proj [[buffer(0)]],
                            uint2                          tid [[thread_position_in_grid]])
{
  occlusionAt<true>(depth, ao, proj, tid);
}

fragment half4 toneMapAO(PostVertex in [[stage_in]], texture2d<half> hdr [[texture(0)]],
                         constant float4              &parameters [[buffer(0)]],
                         texture2d<half>               bloom [[texture(1)]],
                         texture2d<half>               volume [[texture(2)]],
                         depth2d<float, access::read>  depth [[texture(4)]],
                         texture2d<half, access::read> ao [[texture(5)]],
                         constant float4              &proj [[buffer(1)]],
                         constant float               &aoEnd [[buffer(2)]])
{
  constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
  half4             sample = hdr.sample(s, in.uv);
  float3            color  = float3(sample.rgb);
  int2              p      = int2(in.position.xy);
  float             z      = proj.w / (depth.read(uint2(p)) + proj.z);
  if (z < aoEnd)
  {
    float sum = 0, weight = .0001f;
    // Bilateral reconstruction. Avoid bleeding foreground darkness onto the sky.
    for (int y = -1; y <= 2; ++y)
      for (int x = -1; x <= 2; ++x)
      {
        int2   q     = p / 2 + int2(x, y);
        float2 delta = float2(q * 2 - p) * .5f;
        q            = clamp(q, int2(0), int2(ao.get_width(), ao.get_height()) - 1);
        float2 tap   = float2(ao.read(uint2(q)).rg);
        float  dz    = (tap.y - z) / (.035f + .006f * z);
        float  w     = exp2(-.92f * dot(delta, delta) - dz * dz);
        sum += tap.x * w;
        weight += w;
      }
    // Protect bright signage and add the unmodified bloom afterwards.
    float lit = smoothstep(.35f, 1.15f, max(color.r, max(color.g, color.b)));
    color *= 1.f - sum / weight * (1.f - lit);
  }
  if (parameters.z > 0)
    color += float3(bloom.sample(s, in.uv).rgb) * parameters.z;
  if (parameters.w > 0)
    color += reconstructVolume(volume, in.uv, min(z, parameters.w), true);
  return finishToneMap(color, sample.a, parameters);
}

kernel void bloomExtract(texture2d<half, access::read>  scene [[texture(0)]],
                         texture2d<half, access::write> bloom [[texture(1)]],
                         constant float4 &p [[buffer(0)]], uint2 id [[thread_position_in_grid]])
{
  if (id.x >= bloom.get_width() || id.y >= bloom.get_height())
    return;
  float3 sum = 0;
  for (uint y = 0; y < 2; ++y)
    for (uint x = 0; x < 2; ++x)
    {
      float3 color = max(float3(scene
                                    .read(min(id * 2 + uint2(x, y),
                                              uint2(scene.get_width() - 1, scene.get_height() - 1)))
                                    .rgb),
                         0.f);
      color        = select(clamp(color, 0.f, 65504.f), float3(0), isnan(color));
      float brightness = max(color.x, max(color.y, color.z)), knee = max(p.x * .5f, 1e-5f);
      float soft = clamp(brightness - p.x + knee, 0.f, 2 * knee);
      soft       = soft * soft / (4 * knee);
      sum += color * (max(brightness - p.x, soft) / max(brightness, 1e-5f));
    }
  bloom.write(half4(half3(sum * .25f), 0), id);
}
kernel void bloomBlur(texture2d<half, access::sample> input [[texture(0)]],
                      texture2d<half, access::write>  output [[texture(1)]],
                      constant float4 &p [[buffer(0)]], uint2 id [[thread_position_in_grid]])
{
  if (id.x >= output.get_width() || id.y >= output.get_height())
    return;
  constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
  float2 size = float2(output.get_width(), output.get_height()), uv = (float2(id) + .5f) / size;
  float2 step                = p.yz * p.x / (4 * size);
  constexpr float weights[5] = {.227027027f, .194594595f, .121621622f, .054054054f, .016216216f};
  float3          color      = float3(input.sample(s, uv).rgb) * weights[0];
  for (int i = 1; i <= 4; ++i)
    color += (float3(input.sample(s, uv + step * float(i)).rgb) +
              float3(input.sample(s, uv - step * float(i)).rgb)) *
             weights[i];
  output.write(half4(half3(color), 0), id);
}

struct SceneDepthUniforms
{
  float4x4 inverseProjection;
  float4   parameters; // view-space depth sign, camera clear depth, unused, unused
};
inline float LinearSceneDepth(float depth, uint2 p, uint2 size, constant SceneDepthUniforms &u)
{
  if (depth == u.parameters.y)
    return 1e6f;
  float2 uv   = (float2(p) + .5f) / float2(size);
  float4 view = u.inverseProjection * float4(uv.x * 2 - 1, 1 - uv.y * 2, depth, 1);
  return view.z / view.w * u.parameters.x;
}
kernel void resolveSceneDepth(depth2d<float, access::read>    source [[texture(0)]],
                              texture2d<float, access::write> target [[texture(1)]],
                              constant SceneDepthUniforms    &u [[buffer(0)]],
                              uint2                           p [[thread_position_in_grid]])
{
  uint2 size(target.get_width(), target.get_height());
  if (any(p >= size))
    return;
  target.write(float4(LinearSceneDepth(source.read(p), p, size, u)), p);
}
kernel void resolveSceneDepthMS(depth2d_ms<float, access::read> source [[texture(0)]],
                                texture2d<float, access::write> target [[texture(1)]],
                                constant SceneDepthUniforms    &u [[buffer(0)]],
                                uint2                           p [[thread_position_in_grid]])
{
  uint2 size(target.get_width(), target.get_height());
  if (any(p >= size))
    return;
  // Select the nearest covered sample before reconstructing linear depth.
  float d = u.parameters.y;
  for (uint i = 0; i < source.get_num_samples(); ++i)
  {
    float z = source.read(p, i);
    d = u.parameters.y == 0 ? max(d, z) : min(d, z);
  }
  target.write(float4(LinearSceneDepth(d, p, size, u)), p);
}

struct VolumeUniforms
{
  float4x4 inverseProjection, inverseView, shadowTransform;
  float4   lightDirection; // xyz light direction, w camera clear depth (far plane)
  float4   lightColor, shadowParameters, densityParameters, marchParameters;
};
inline half4 integrateLight(float2 uv, float endDepth, float offset, depth2d<float> shadow,
                            constant VolumeUniforms &u)
{
  float4 farPoint = u.inverseProjection * float4(uv.x * 2 - 1, 1 - uv.y * 2, u.lightDirection.w, 1);
  float3            farView  = farPoint.xyz / farPoint.w;
  float3            origin   = u.marchParameters.w > 0 ? float3(0) : float3(farView.xy, 0);
  float3 ray = u.marchParameters.w > 0 ? normalize(farView) : float3(0, 0, u.marchParameters.z);
  float  distance    = min(u.marchParameters.x, endDepth / max(ray.z * u.marchParameters.z, 1e-4f));
  float3 worldOrigin = (u.inverseView * float4(origin, 1)).xyz;
  float3 worldRay    = normalize((u.inverseView * float4(ray, 0)).xyz);
  float  g           = u.densityParameters.w;
  float  cosine      = clamp(dot(worldRay, -u.lightDirection.xyz), -1.f, 1.f);
  float  phase       = (1 - g * g) / pow(max(1 + g * g - 2 * g * cosine, .01f), 1.5f);
  float  step = distance / u.marchParameters.y, transmittance = 1, scatter = 0;
  for (uint i = 0; i < uint(u.marchParameters.y); ++i)
  {
    float3 point = worldOrigin + worldRay * ((float(i) + offset) * step);
    float  density =
        u.densityParameters.x *
        exp(clamp(-u.densityParameters.z * (point.y - u.densityParameters.y), -16.f, 8.f));
    float extinction = exp(-density * step);
    float visibility =
        float(ShadowVisibility(u.shadowTransform * float4(point, 1), u.shadowParameters, shadow));
    scatter += transmittance * (1 - extinction) * visibility;
    transmittance *= extinction;
  }
  float3 color = u.lightColor.rgb * (u.lightColor.w * phase * scatter);
  return half4(half3(color), half(min(endDepth, 10000.f)));
}

kernel void volumeLight(texture2d<float> depth [[texture(0)]], depth2d<float> shadow [[texture(1)]],
                        texture2d<half, access::write> output [[texture(2)]],
                        constant VolumeUniforms       &u [[buffer(0)]],
                        uint2                          p [[thread_position_in_grid]])
{
  uint2 size(output.get_width(), output.get_height());
  if (any(p >= size))
    return;
  float2            uv = (float2(p) + .5f) / float2(size);
  constexpr sampler nearest(coord::normalized, address::clamp_to_edge, filter::nearest);
  float             endDepth = depth.sample(nearest, uv).r;
  output.write(integrateLight(uv, endDepth, .5f, shadow, u), p);
}

// Use the same resolved depth as SSAO, without a scene-color copy or a split
// transparent pass. A fixed interleaved offset breaks up visible step planes.
kernel void volumeLightPerspective(depth2d<float, access::read> depth [[texture(0)]],
                                   depth2d<float> shadow [[texture(1)]],
                                   texture2d<half, access::write> output [[texture(2)]],
                                   constant VolumeUniforms &u [[buffer(0)]],
                                   uint2 p [[thread_position_in_grid]])
{
  uint2 size(output.get_width(), output.get_height());
  if (any(p >= size))
    return;
  float2 uv = (float2(p) + .5f) / float2(size);
  uint2 q = uint2(uv * float2(depth.get_width(), depth.get_height()));
  float d = depth.read(q);
  float4 v = u.inverseProjection * float4(uv.x * 2 - 1, 1 - uv.y * 2, d, 1);
  // Compare only the portion of depth that can contribute. A clear pixel
  // and a distant building both traverse the entire scattering interval.
  float endDepth = d == u.lightDirection.w ? u.marchParameters.x
                                            : min(-v.z / v.w, u.marchParameters.x);
  float offset = fract(52.982f * fract(dot(float2(p), float2(.06711f, .00584f))));
  output.write(integrateLight(uv, endDepth, offset, shadow, u), p);
}
