// Each of the four faces shares the atlas and material with much of the avenue.
// Preserve all built-in lighting. Replace only the self-emission inside these bounds.
float3 alloy3dShade(ModelSurface s, float4 p)
{
    if (!any(s.emissive > 0.f))
        return s.litColor;
    float3 q = s.worldPosition;
    bool flag = abs(q.y - 7.764f) < 2.46f && abs(q.z + 9.65f) < .71f;
    bool red = (flag && abs(q.x + 13.12f) < .23f) ||
               all(abs(q - float3(-15.f, 3.49f, -11.98f)) < float3(2.29f, .44f, .03f));
    bool cyan = (flag && abs(q.x + 10.88f) < .23f) ||
                all(abs(q - float3(-6.f, 3.43f, -11.882f)) < float3(2.51f, .54f, .03f));
    if (!red && !cyan)
        return s.litColor;
    float3 tube = red ? float3(1.f, .034f, .012f) : float3(.009f, .69f, 1.f);
    float3 letters = red ? float3(3.1f, 1.55f, 1.05f) : float3(1.4f, 2.7f, 3.6f);
    float ink = smoothstep(.16f, .70f, dot(s.emissive, float3(.2126f,.7152f,.0722f)));
    bool edge = flag && abs(q.z + 9.65f) > .60f;
    float3 emission = edge ? 2.2f * tube : mix((red ? .43f : .31f) * tube, letters, ink);
    return max(s.litColor - s.emissive, 0.f) + emission * (red ? p.x : p.y);
}
