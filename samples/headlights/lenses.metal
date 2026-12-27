// Only the two domed lenses, in vehicle coordinates. The actual spots move with the chassis.
float3 alloy3dShade(ModelSurface s, float4 p)
{
    float3 q=s.worldPosition-float3(p.x-2.17f,.801f,4.25f);
    float2 d=float2(q.y,abs(q.z)-.595f);
    float intensity=abs(q.x)<.032f ? 1.f-smoothstep(.084f,.102f,length(d)) : 0.f;
    return s.litColor + float3(8.f,6.92f,5.44f)*p.y*intensity;
}
