#include <metal_stdlib>
#include <metal_raytracing>
using namespace metal;
using namespace raytracing;

struct Vertex {
    packed_float3 p;
    float u, v;
    uint material;
};
struct Surface {
    float3 position, normal, albedo;
};
struct Volume {
    uint4 size; // w = first probe in this batch
    float4 origin;
    float4 step;
};
struct Sun {
    float3 toSun, rgb;
};

// Skip the cutouts of leaves using their actual alpha texture. Double-sided
// triangles allow back-to-back surfaces and thin cloth to block sunlight.
inline Surface firstHit(primitive_acceleration_structure scene, device const Vertex *vertices,
                        device const uint4 *materials, device const half4 *pixels, ray r)
{
    intersector<triangle_data> caster;
    caster.assume_geometry_type(geometry_type::triangle);
    for (int i = 0; i < 32; ++i) {
        auto hit = caster.intersect(r, scene);
        if (hit.type == intersection_type::none)
            return {};
        device const Vertex *v = vertices + 3 * hit.primitive_id;
        uint4 info = materials[v->material];
        float2 ab = hit.triangle_barycentric_coord;
        float3 w = float3(1.f - ab.x - ab.y, ab);
        float2 st = float2(dot(w, float3(v[0].u, v[1].u, v[2].u)),
                           dot(w, float3(v[0].v, v[1].v, v[2].v)));
        uint2 uv = min(uint2(fract(st) * float2(info.yz)), info.yz - 1);
        half4 color = pixels[info.x + uv.y * info.y + uv.x];
        if (color.a > .5h) {
            float3 a = v[0].p, b = v[1].p, c = v[2].p;
            float3 n = normalize(cross(b - a, c - a));
            if (dot(n, r.direction) > 0) n = -n;
            return {r.origin + hit.distance * r.direction, n, float3(color.rgb)};
        }
        r.min_distance = hit.distance + .0005f;
        if (r.min_distance >= r.max_distance) break;
    }
    return {};
}

// Look up each probe's actual surroundings once, independently of the time of day.
kernel void gather(primitive_acceleration_structure scene [[buffer(0)]],
                   device const Vertex *vertices [[buffer(1)]],
                   device const uint4 *materials [[buffer(2)]],
                   device const half4 *pixels [[buffer(3)]],
                   device const float3 *directions [[buffer(4)]],
                   device Surface *hits [[buffer(5)]],
                   constant Volume &volume [[buffer(6)]],
                   uint2 gid [[thread_position_in_grid]], uint2 total [[threads_per_grid]])
{
    uint p = volume.size.w + gid.y;
    uint3 cell(p % volume.size.x, (p / volume.size.x) % volume.size.y, p / (volume.size.x * volume.size.y));
    float3 origin = volume.origin.xyz + (float3(cell) + .5f) * volume.step.xyz;
    hits[gid.y * total.x + gid.x] = firstHit(scene, vertices, materials, pixels,
                                             ray(origin, directions[gid.x], .001f, 24.f));
}

// Only the first diffuse bounce of the sun. No light from open sky, lamps or IBL
// is added to the existing lighting. One SIMD group integrates one probe at one time.
kernel void relight(primitive_acceleration_structure scene [[buffer(0)]],
                    device const Vertex *vertices [[buffer(1)]],
                    device const uint4 *materials [[buffer(2)]],
                    device const half4 *pixels [[buffer(3)]],
                    device const float3 *directions [[buffer(4)]],
                    device const Surface *hits [[buffer(5)]],
                    constant uint &rays [[buffer(6)]],
                    constant Sun *suns [[buffer(7)]],
                    device float *out [[buffer(8)]],
                    uint2 group [[threadgroup_position_in_grid]],
                    uint2 groups [[threadgroups_per_grid]],
                    uint lane [[thread_index_in_simdgroup]],
                    uint width [[threads_per_simdgroup]])
{
    float3 rgb = 0, moment = 0;
    Sun sun = suns[group.y];
    for (uint i = lane; i < rays; i += width) {
        Surface s = hits[group.x * rays + i];
        float cosine = dot(s.normal, sun.toSun);
        if (cosine <= 0.f) continue;
        ray shadow(s.position + .002f * s.normal, sun.toSun, .0005f, 100.f);
        Surface blocker = firstHit(scene, vertices, materials, pixels, shadow);
        if (any(blocker.normal != 0.f)) continue;
        float3 light = sun.rgb * s.albedo * cosine;
        rgb += light;
        moment += directions[i] * dot(light, float3(.2126f, .7152f, .0722f));
    }
    rgb = simd_sum(rgb) / float(rays);
    moment = simd_sum(moment) / float(rays);
    if (lane == 0) {
        device float *v = out + (group.y * groups.x + group.x) * 6;
        for (int k = 0; k < 3; ++k) {
            v[k] = rgb[k];
            v[k + 3] = moment[k];
        }
    }
}
