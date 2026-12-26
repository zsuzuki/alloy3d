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

// Four 32-lane SIMD groups per block, one bit per candidate. The tail lanes
// participate in the reduction, but never fetch an out-of-range transform.
kernel void instanceCullMasks(device const InstanceCullJob *jobs [[buffer(0)]],
                              device const uint *owners [[buffer(1)]],
                              device uint2 *masks [[buffer(2)]],
                              device const ModelInstanceUniforms *instances [[buffer(3)]],
                              constant float4x4 &clip [[buffer(4)]],
                              uint block [[threadgroup_position_in_grid]],
                              uint tid [[thread_index_in_threadgroup]],
                              uint lane [[thread_index_in_simdgroup]])
{
  const auto job = jobs[owners[block]];
  const uint local = (block - job.block) * 128 + tid;
  const bool hit = local < job.count &&
      Intersects(clip, instances[job.first + local].modelView, job.lower, job.upper);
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
