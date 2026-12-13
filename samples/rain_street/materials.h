#pragma once
namespace rain {
inline constexpr char Street[] = R"msl(
float streetHash(float2 v) {
  float3 p = fract(float3(v.x,v.y,v.x)*float3(.1031f,.1030f,.0973f));
  p += dot(p,p.yzx+33.33f);
  return fract((p.x+p.y)*p.z);
}
float streetNoise(float2 uv) {
  float2 q=floor(uv),f=fract(uv); f=f*f*(3.f-2.f*f);
  return mix(mix(streetHash(q),streetHash(q+float2(1,0)),f.x),
             mix(streetHash(q+float2(0,1)),streetHash(q+1),f.x),f.y);
}
float3 alloy3dShade(ModelSurface s, float4 params) {
  float3 pos=s.worldPosition;
  float3 n=s.worldNormal;
  float3 color=s.litColor;
  if (s.unlit || dot(s.emissive,s.emissive)>.0001f) return color;
  float2 p=pos.xz-float2(0.f,110.446f);
  if (abs(pos.y)<.004f && n.y>.93f) {
    float fine=streetNoise(p*37.f), macro=streetNoise(p*1.93f);
    float chip=streetNoise(p*13.3f);
    float wear=smoothstep(.24f,.69f,.57f*fine+.43f*chip);
    float x=abs(p.x+.012f*(chip-.5f));
    float aa=clamp(fwidth(p.x)*.75f,.001f,.12f);
    float yellow=1.f-smoothstep(.033f-aa,.033f+aa,abs(x-1.82f));
    if(fract(p.y/1.7f)<.635f) yellow+=1.f-smoothstep(.021f-aa,.021f+aa,abs(x-1.71f));
    float white=step(abs(fract(p.y/24.f)*24.f-3.f),.77f)*step(x,1.64f)*step(fract(p.x/.48f),.54f);
    float under=1.f-.45f*(1.f-smoothstep(.001f,.006f,abs(fract(p.y*.25f+chip*.003f)-.5f)));
    color*=.43f+.56f*macro+.27f*chip+.32f*fine;
    color+=float3(.014f,.011f,.016f)*(.64f*macro+.45f*fine);
    color+=float3(.485f,.202f,.057f)*yellow*(.23f+.77f*wear);
    color+=float3(.285f,.307f,.37f)*white*wear;
    float2 plate=float2(p.x-.83f,fract((p.y+3.f)*.1f)*10.f-5.f);
    float rr=length(plate);
    if(rr<.367f) {
      float2 pattern=fract(float2(plate.x+plate.y,plate.x-plate.y)*12.f);
      color*=rr<.306f?(.42f+step(.55f,pattern.x)*step(.53f,pattern.y)):(.65f+.48f*cos(275.f*rr));
    }
    if(x>2.18f && x<2.36f) color*=fract(p.y/.087f)<.6f?.23f:1.22f;
    return color*under;
  }
  float2 q=float2(p.x+p.y,pos.y+.35f*p.x-.13f*p.y);
  float stain=streetNoise(float2(q.x*4.7f,pos.y*.36f));
  float grit=streetNoise(q*17.f);
  float rust=smoothstep(.71f,.96f,.63f*stain+.37f*grit)*(1.f-abs(n.y));
  return (color*(.65f+.33f*grit+.34f*stain)+float3(.085f,.021f,.007f)*rust)
    *(.58f+.42f*smoothstep(.03f,.79f,pos.y));
}
)msl";
inline constexpr char Hero[] = R"msl(
float3 alloy3dShade(ModelSurface s, float4 p)
{
  if (s.unlit) return s.litColor;
  float3 n = s.normal;
  float3 v = s.viewDirection;
  float3 key = normalize(float3(-0.48, 0.83, 0.47));
  float d = dot(n, key);
  float edge = 1.f - saturate(dot(n,v));
  float3 dye = s.baseColor;
  if (p.x == 5) return dye + s.emissive;
  if (p.x == 1) {
    float blush = smoothstep(.19f,.62f,-d) * (1.f - smoothstep(.53f,.94f,n.z));
    float3 skin = mix(float3(1.03,.95,.95),float3(.89,.59,.68),blush);
    return dye * skin + float3(.069,.022,.018)*smoothstep(.6f,.94f,d) + s.emissive;
  }
  if (p.x == 2) {
    float3 tone = mix(float3(.46,.45,.72),float3(.85,.85,.99),smoothstep(-.32f,-.16f,d));
    tone = mix(tone,float3(1.04,1.01,1.045),smoothstep(.44f,.58f,d));
    float stripe = abs(n.y - .28f + .12f*n.x + .045f*sin(49.f*n.x));
    float gloss = 1.f - smoothstep(.023f,.115f,stripe);
    float3 sheen = float3(.19,.22,.34) * gloss * smoothstep(.28f,.71f,n.z);
    float3 rim = mix(float3(.9,.32,.19),float3(.09,.71,1.),smoothstep(-.64f,.05f,n.x));
    return dye * tone + sheen + .28f * rim * smoothstep(.57f,.91f,edge) + s.emissive;
  }
  if (p.x == 3) {
    float gloss = pow(saturate(dot(n,normalize(v+key))),48.f);
    return dye * (.53f + .57f*saturate(d)) + float3(.56,.72,.87)*gloss +
           float3(.22,.34,.41) * edge*edge + s.emissive;
  }
  float t = smoothstep(-0.16f,-0.055f,d);
  float u = smoothstep(0.43f,0.61f,d);
  float3 value = mix(float3(.50,.45,.64), float3(.87,.82,.94), t);
  value = mix(value, float3(1.09,1.04,1.03),u);
  // Lighten camera-facing planes and keep the shaded contour cool.
  float front = smoothstep(.51f,.96f, dot(v,n));
  value = mix(value, float3(1.01,.98,1.03), front*.56f);
  float3 color = dye * value;
  float3 rim = mix(float3(1.,.48,.29),float3(.15,.79,1.),smoothstep(-.63f,.58f,n.x));
  float band = smoothstep(.53f,.79f,edge)*(1.f-smoothstep(.84f,.99f,edge));
  color += rim * band * (.17f+.07f*n.y) * (p.x == 4 ? .54f : 1.f);
  float spec = dot(n,normalize(v+key));
  color += smoothstep(.915f,.956f,spec)*float3(.098,.089,.095)*sqrt(dye);
  color *= 1.f-.40f*smoothstep(.90f,1.f,edge);
  return color + s.emissive;
}

)msl";
}
