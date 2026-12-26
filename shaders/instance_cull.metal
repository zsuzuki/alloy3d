#include <metal_stdlib>
#include "shader_def.h"
using namespace metal;

// Same Metal clip volume, plane order and contact tolerance as Frustum3D.
// Match the column accumulation in simd_mul(clip, model).
inline bool Intersects(float4x4 clip, float4x4 model, float3 lo, float3 hi)
{
  float4x4 m;
  for (uint i = 0; i < 4; ++i)
  {
    const float4 c = model[i];
    float4 col = clip[0] * c.x;
    col = fma(clip[1], float4(c.y), col);
    col = fma(clip[2], float4(c.z), col);
    m[i] = fma(clip[3], float4(c.w), col);
  }
  const float4x4 r = transpose(m);
  const float4 planes[] = {r[3] + r[0], r[3] - r[0], r[3] + r[1],
                           r[3] - r[1], r[2], r[3] - r[2]};
  const float3 center = lo * .5f + hi * .5f, extent = hi * .5f - lo * .5f;
  for (uint i = 0; i < 6; ++i)
  {
    const float4 p = planes[i];
    const float d = dot(p.xyz, center) + p.w, radius = dot(abs(p.xyz), extent);
    if (d + radius < -1e-5f * (1 + abs(d) + radius))
      return false;
  }
  return true;
}

// Upright trees only. Evaluate both levels against the same detailed bounds.
// Match ProjectedHeight3D, including its eye-plane and exact-threshold rules.
inline bool SelectLevel(InstanceCullJob job, float4x4 model, float4x4 view, float2 projection)
{
  if (job.threshold == 0)
    return true;
  float3 center = model[3].xyz;
  center.y = fma(job.lower.w, model[1].y, center.y);
  const float radius = job.upper.w * model[1].y;
  float size = radius * projection.x;
  if (projection.y != 0)
  {
    float z = fma(view[1].z, center.y, view[0].z * center.x);
    z = fma(view[2].z, center.z, z);
    const float depth = -(z + view[3].z);
    if (depth <= radius)
      return job.threshold > 0;
    size = precise::divide(size, depth);
  }
  return (size >= abs(job.threshold)) == (job.threshold > 0);
}

// Four 32-lane SIMD groups per block, one bit per candidate. The tail lanes
// participate in the reduction, but never fetch an out-of-range transform.
kernel void instanceCullMasks(device const InstanceCullJob *jobs [[buffer(0)]],
                              device const uint *owners [[buffer(1)]],
                              device uint2 *masks [[buffer(2)]],
                              device const ModelInstanceUniforms *instances [[buffer(3)]],
                              constant float4x4 &clip [[buffer(4)]],
                              constant float4x4 &view [[buffer(7)]],
                              constant float2 &projection [[buffer(8)]],
                              uint block [[threadgroup_position_in_grid]],
                              uint tid [[thread_index_in_threadgroup]],
                              uint lane [[thread_index_in_simdgroup]])
{
  const auto job = jobs[owners[block]];
  const uint local = (block - job.block) * 128 + tid;
  bool hit = false;
  if (local < job.count)
  {
    const float4x4 model = instances[job.first + local].modelView;
    hit = SelectLevel(job, model, view, projection) &&
          Intersects(clip, model, job.lower.xyz, job.upper.xyz);
  }
  const uint bits = simd_sum(hit ? 1u << lane : 0u);
  if (!lane)
    masks[block * 4 + tid / 32] = uint2(bits, 0);
}

// One SIMD group per part. Prefix offsets preserve submission order, unlike
// an atomic append counter. Even empty parts overwrite all five argument words.
kernel void instanceCullScan(device const InstanceCullJob *jobs [[buffer(0)]],
                             device uint2 *masks [[buffer(2)]],
                             device uint *args [[buffer(5)]],
                             uint part [[threadgroup_position_in_grid]],
                             uint lane [[thread_index_in_simdgroup]])
{
  const auto job = jobs[part];
  const uint end = (job.block + job.blocks) * 4;
  uint total = 0;
  for (uint start = job.block * 4; start < end; start += 32)
  {
    const uint i = start + lane;
    const uint n = i < end ? popcount(masks[i].x) : 0u;
    const uint offset = total + simd_prefix_exclusive_sum(n);
    if (i < end)
      masks[i].y = offset;
    total += simd_sum(n);
  }
  if (!lane)
  {
    args[5 * part] = job.indexCount;
    args[5 * part + 1] = total;
    args[5 * part + 2] = args[5 * part + 3] = args[5 * part + 4] = 0;
  }
}

kernel void instanceCullScatter(device const InstanceCullJob *jobs [[buffer(0)]],
                                device const uint *owners [[buffer(1)]],
                                device const uint2 *masks [[buffer(2)]],
                                device uint *ids [[buffer(6)]],
                                uint block [[threadgroup_position_in_grid]],
                                uint tid [[thread_index_in_threadgroup]],
                                uint lane [[thread_index_in_simdgroup]])
{
  const uint2 mask = masks[block * 4 + tid / 32];
  const uint bit = 1u << lane;
  if (mask.x & bit)
  {
    const auto job = jobs[owners[block]];
    const uint offset = mask.y + popcount(mask.x & (bit - 1));
    ids[job.output + offset] = job.first + (block - job.block) * 128 + tid;
  }
}
