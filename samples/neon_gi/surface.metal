// Optional, independent of probe placement: integrate on the actual underside of the awning.
#include "../room_gi/field.metal"

struct Primary {
    float4 eye, direction;
};
kernel void checkSurface(RESOURCES, device float4 *out [[buffer(7)]],
                         device const Primary *camera [[buffer(8)]],
                         uint p [[threadgroup_position_in_grid]],
                         uint lane [[thread_index_in_simdgroup]],
                         uint width [[threads_per_simdgroup]]) {
    SCENE;
    float3 eye = camera[p].eye.xyz, direction = camera[p].direction.xyz;
    Hit h = first(s,ray(eye,direction,.003f,12.f));
    if (h.distance <= 0.f) return;
    float3 surface = eye + direction*h.distance;
    float3 origin = surface + .001f*h.normal;
    constexpr uint rays = 8192;
    float sum = 0.f;
    for (uint j = lane; j < rays; j += width) {
        float3 dir = sampleDirection(p,j,rays,334113u);
        float cosine = dot(dir,h.normal);
        // Uniform over the sphere. Divide the cosine-weighted integral by pi.
        if (cosine > 0.f) sum += 4.f*cosine*bounce(s,origin,dir).r;
    }
    sum = simd_sum(sum)/float(rays);
    if (lane == 0) {
        out[2*p] = float4(surface,sum);
        out[2*p+1] = float4(h.normal,h.color.r);
    }
}
