#include <metal_stdlib>
#include <metal_raytracing>
using namespace metal;
using namespace raytracing;

// All positions are relative to the threshold. X is to the right, -Z into the room.
struct Vertex {
    packed_float3 p;
    packed_float2 uv;
    uchar4 color;
    uint texture;
};
static_assert(sizeof(Vertex) == 28,"vertex stride");
struct Lamp { float4 positionRange, color; };
struct Frame { float4 sliderCountXZ; Lamp lamps[3]; };
struct Scene {
    primitive_acceleration_structure fixed, door;
    device const Vertex *vertices, *leaf;
    device const uint4 *materials;
    device const half4 *texels;
    constant Frame &frame;
};
struct Hit {
    float3 normal, color;
    float distance;
};

constant uint count = 32*32*12;
constant float3 weights(.2126f, .7152f, .0722f);

// GPU-only control. The same fixed sigma=.8 voxels as the offline 8-ray diagnostic,
// with clamped borders. No learned weights or wall guide.
kernel void smoothAxis(device const float *src [[buffer(0)]], device float *dst [[buffer(1)]],
                       constant uint2 &axis [[buffer(2)]], uint q [[thread_position_in_grid]]) {
    const float w[4]={.498676452f,.228310716f,.0219103142f,.000440743367f};
    uint at=(q/axis.x)%axis.y;
    float value=w[0]*src[q];
    for(uint i=1;i<=3;++i) {
        uint lo=q-min(i,at)*axis.x;
        uint hi=q+min(i,axis.y-at-1)*axis.x;
        value+=w[i]*(src[lo]+src[hi]);
    }
    dst[q]=value;
}
inline float3 point(uint p, float2 corner) {
    uint3 cell(p%32, p/1024, (p/32)%32);
    return float3(corner.x,0,corner.y)+(float3(cell)+.5f)*float3(.3125f,.25f,.3125f);
}

inline float3 texel(thread const Scene &s, uint4 mat, int2 xy) {
    int2 r = int2(mat.yz);
    xy = (xy+r)%r;
    return float3(s.texels[mat.x+xy.y*mat.y+xy.x].rgb);
}

inline float3 albedo(thread const Scene &s, device const Vertex *v, float2 ab) {
    float3 w = float3(1.f-ab.x-ab.y,ab);
    float2 uv = float2(v[0].uv)*w.x+float2(v[1].uv)*w.y+float2(v[2].uv)*w.z;
    float3 color = (float3(v[0].color.rgb)*w.x+float3(v[1].color.rgb)*w.y+float3(v[2].color.rgb)*w.z)/255.f;
    uint4 m = s.materials[v->texture];
    float2 st = fract(uv)*float2(m.yz)-.5f;
    int2 q = int2(floor(st));
    float2 b = fract(st);
    return color * mix(mix(texel(s,m,q), texel(s,m,q+int2(1,0)), b.x),
                       mix(texel(s,m,q+int2(0,1)), texel(s,m,q+1), b.x), b.y);
}

// The two acceleration structures never change. Translate rays into the moving leaf's frame.
inline Hit first(thread const Scene &s, ray r) {
    intersector<triangle_data> caster;
    caster.assume_geometry_type(geometry_type::triangle);
    auto f = caster.intersect(r,s.fixed);
    bool anyFixed = f.type != intersection_type::none;
    if (anyFixed) r.max_distance = f.distance;
    r.origin.x -= s.frame.sliderCountXZ.x;
    auto d = caster.intersect(r,s.door);
    bool door = d.type != intersection_type::none;
    if (!door && !anyFixed) return {};
    device const Vertex *v = door ? s.leaf+3*d.primitive_id : s.vertices+3*f.primitive_id;
    float3 a=v[0].p, b=v[1].p, c=v[2].p;
    float3 n = normalize(cross(b-a,c-a));
    if (dot(n,r.direction)>0) n=-n;
    return {n,albedo(s,v,door ? d.triangle_barycentric_coord : f.triangle_barycentric_coord),
            door ? d.distance : f.distance};
}

inline bool shadow(thread const Scene &s, ray r) {
    intersector<triangle_data> caster;
    caster.assume_geometry_type(geometry_type::triangle);
    caster.accept_any_intersection(true);
    if (caster.intersect(r,s.fixed).type!=intersection_type::none) return true;
    r.origin.x -= s.frame.sliderCountXZ.x;
    return caster.intersect(r,s.door).type!=intersection_type::none;
}

// Finite range inverse square point light. A small exclusion around a light
// avoids masking it with its own decorative bulb. Both paths use the same rule.
inline float3 incident(thread const Scene &s, float3 p, float3 n, thread float3 &moment,
                       thread float &beforeShadow, bool receiver) {
    float3 rgb=0;
    for (uint i=0; i<uint(s.frame.sliderCountXZ.y); ++i) {
        Lamp lamp=s.frame.lamps[i];
        float3 v=lamp.positionRange.xyz-p;
        float r=lamp.positionRange.w;
        float d2=dot(v,v);
        if (d2>=r*r) continue;
        float d=sqrt(max(d2,.000001f));
        float3 dir=v/d;
        float cosine=receiver ? max(dot(n,dir),0.f) : 1.f;
#if defined(ALLOY3D_GI_SPOT_PAIR)
        // Two parallel headlights. The unused third lamp carries the common
        // emission axis, cos(outer) and 1/(cos(inner)-cos(outer)).
        float4 cone=s.frame.lamps[2].positionRange;
        float edge=saturate((dot(-dir,cone.xyz)-cone.w)*s.frame.lamps[2].color.x);
        cosine*=edge*edge;
#endif
        if (cosine<=0) continue;
#if defined(ALLOY3D_GI_MATCH_POINT_LIGHT)
        // The avenue's proxies are in open air. Match simple3d.metal's point attenuation.
        float q=d2/(r*r);
        float3 light=lamp.color.rgb*(cosine*(1.f-q*q)/max(d2,1.e-8f));
        float stop=d-.002f;
#else
        float q=1.f-d2/(r*r);
        float3 light=lamp.color.rgb*(cosine*q*q/(d2+.09f));
        float stop=d-min(.14f,r*.055f);
#endif
        float lum=dot(light,weights);
        beforeShadow+=lum;
        if (stop>.002f && shadow(s,ray(p+.0015f*n,dir,.001f,stop))) continue;
        rgb+=light;
        moment+=dir*lum;
    }
    return rgb;
}

inline float3 bounce(thread const Scene &s, float3 p, float3 dir) {
    Hit h=first(s,ray(p,dir,.001f,14.f));
    if (h.distance<=0) return 0;
    float3 unused=0;
    float before=0;
    return h.color*incident(s,p+h.distance*dir,h.normal,unused,before,true);
}

inline uint permute(uint a) {
    a^=a>>16; a*=0x7feb352du; a^=a>>15; a*=0x846ca68bu; return a^(a>>16);
}
// Uniform sphere using a Fibonacci sequence with a probe-specific rotation.
// The input and the raw 8-ray baseline use the same seed. References use separate seeds.
inline float3 sampleDirection(uint p, uint j, uint rays, uint seed) {
    float z=1.f-2.f*(float(j)+.5f)/float(rays);
    float r=sqrt(max(1.f-z*z,0.f));
    float a=float(j)*2.39996323f+(permute(p+seed)&65535u)*(.000095873799f);
    float b=(permute(p*137u+seed)&65535u)*(.000095873799f);
    float x=r*cos(a);
    return float3(x*cos(b)-z*sin(b),x*sin(b)+z*cos(b),r*sin(a));
}

// Match training exactly: six independent samples in the batch; no wrap between floors.
kernel void slabs(device const half *source [[buffer(0)]], device half *dest [[buffer(1)]],
                  constant uint &channels [[buffer(2)]], uint q [[thread_position_in_grid]]) {
    uint layer=q/1024;
    uint feature=(layer/4)%channels;
    uint level=uint(clamp(int(layer/(4*channels))*2 + int(layer%4) - 1,0,11));
    dest[q]=source[feature*count + level*1024 + q%1024];
}

#define RESOURCES \
    primitive_acceleration_structure fixed [[buffer(0)]], \
    primitive_acceleration_structure door [[buffer(1)]], \
    device const Vertex *v [[buffer(2)]], device const Vertex *leaf [[buffer(3)]], \
    device const uint4 *materials [[buffer(4)]], device const half4 *texels [[buffer(5)]], \
    constant Frame &frame [[buffer(6)]]
#define SCENE Scene s{fixed,door,v,leaf,materials,texels,frame}

// f-major, then height, depth and X. The two models have an identical geometric input.
kernel void features(RESOURCES, device half *out [[buffer(7)]], uint p [[thread_position_in_grid]]) {
    SCENE;
    float3 origin=point(p,frame.sliderCountXZ.zw);
    float3 mean=0;
    float norm=.0001f;
    for (uint j=0; j<6; ++j) {
        float3 dir=0;
        dir[j/2]=(j%2) ? -1.f : 1.f;
        Hit h=first(s,ray(origin,dir,.001f,6.f));
        float proximity=h.distance>0 ? 1.f/(1.f+4.f*h.distance) : 0.f;
        out[j*count+p]=half(proximity);
        mean+=h.color*proximity;
        norm+=proximity;
    }
    float3 moment=0;
    float expected=0;
    float3 direct=incident(s,origin,float3(0),moment,expected,false);
    float lum=dot(direct,weights);
    for (uint j=0; j<3; ++j) {
        out[(6+j)*count+p]=half(3.f*mean[j]/norm);
        out[(9+j)*count+p]=half(sqrt(direct[j]));
        out[(12+j)*count+p]=half(moment[j]*rsqrt(.0001f+lum));
    }
    out[15*count+p]=half(sqrt(expected));
}

kernel void sparse(RESOURCES, device half *out [[buffer(7)]], uint p [[thread_position_in_grid]]) {
    SCENE;
    float3 origin=point(p,frame.sliderCountXZ.zw);
    float3 rgb=0, moment=0;
    float peak=0, lit=0;
    for (uint j=0; j<8; ++j) {
        float3 dir=sampleDirection(p,j,8,473u);
        float3 light=bounce(s,origin,dir);
        rgb+=light;
        float lum=dot(light,weights);
        peak=max(peak,lum);
        lit+=float(lum>.00001f);
        moment+=dir*lum;
    }
    rgb*=.125f;
    moment*=.125f;
    float scale=8.f*rsqrt(.000001f+dot(rgb,weights));
    for (uint j=0; j<3; ++j) {
        out[(16+j)*count+p]=half(8.f*sqrt(rgb[j]));
        out[(19+j)*count+p]=half(moment[j]*scale);
    }
    out[22*count+p]=half(4.f*sqrt(peak));
    out[23*count+p]=half(lit*.125f);
}

kernel void integrate(RESOURCES, device float *out [[buffer(7)]], constant uint2 &sampling [[buffer(8)]],
                      uint p [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]],
                      uint width [[threads_per_simdgroup]]) {
    SCENE;
    float3 origin=point(p,frame.sliderCountXZ.zw);
    float3 rgb=0, moment=0;
    for (uint j=lane; j<sampling.x; j+=width) {
        float3 dir=sampleDirection(p,j,sampling.x,sampling.y);
        float3 light=bounce(s,origin,dir);
        rgb+=light;
        moment+=dir*dot(light,weights);
    }
    rgb=simd_sum(rgb)/float(sampling.x);
    moment=simd_sum(moment)/float(sampling.x);
    if (lane==0) for (uint j=0; j<3; ++j) {
        out[j*count+p]=rgb[j];
        out[(3+j)*count+p]=moment[j];
    }
}
