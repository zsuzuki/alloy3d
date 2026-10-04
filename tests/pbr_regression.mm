#include "render_harness.h"
static int R(uint32_t p) { return (p >> 16) & 255; }
static int G(uint32_t p) { return (p >> 8) & 255; }
static int B(uint32_t p) { return p & 255; }
static float Linear(int b) { float s = b / 255.f; return s <= .04045f ? s / 12.92f : std::pow((s+.055f)/1.055f,2.4f); }
int main(int argc, char **argv) {
 @autoreleasepool { try {
  Check(argc==3,"usage: pbr_regression shaders.metallib fixtures");
  auto device=MTLCreateSystemDefaultDevice();if(!device)return 77;
  {
   Harness h(device,argv[1]);alloy3d::CameraData camera;auto root=std::filesystem::path(argv[2]);
   auto packed=h.Load(root/"packed.glb"), defaults=h.Load(root/"defaults.glb"), metal=h.Load(root/"metal.glb"), rough=h.Load(root/"rough_metal.glb"), dielectric=h.Load(root/"dielectric.glb");
   auto noNormals=h.Load(root/"emission_no_normals.glb"), hdr=h.Load(root/"emission_hdr.glb");
   auto emission=h.Load(root/"emission.glb"), textured=h.Load(root/"emission_texture.glb"), shared=h.Load(root/"shared_texture.glb"), unlit=h.Load(root/"unlit_emission.glb");
   Check(std::abs(packed.parts[0].metallic-.8)<1e-6 && defaults.parts[0].metallic==1 && defaults.parts[0].roughness==1,"factor/default metadata lost");
   Check(shared.parts[0].texture==shared.parts[0].emissiveTexture && shared.parts[0].emissiveTexture!=shared.parts[0].roughnessTexture,"sRGB/data texture cache aliasing");
   Check(shared.parts[0].emissiveTexture.pixelFormat==MTLPixelFormatRGBA8Unorm_sRGB || shared.parts[0].emissiveTexture.pixelFormat==MTLPixelFormatBGRA8Unorm_sRGB,"emission texture not sRGB");
   auto submit=[&](MetalModel*m){[h.draw drawModel:m position:{0,0,.4f} rotation:{} scale:{1,1,1} color:{1,1,1,1}];};
   auto center=[&](MetalModel*m){return h.Run(camera,[&]{submit(m);})[128*256+128];};
   [h.draw setModelMaterialDetail:{true}];[h.draw setLightDirection:{0,0,-1} ambient:0 diffuse:0];
   auto e=center(emission);Check(std::abs(R(e)-204)<=2 && std::abs(G(e)-102)<=2 && std::abs(B(e)-51)<=2,"native factor/strength emission incorrect");
   Check(center(noNormals)==e,"missing normals incorrectly disabled emission");
   auto t=center(textured);Check(std::abs(R(t)-std::round(.8f*Linear(128)*255))<=2 && std::abs(G(t)-std::round(.4f*Linear(64)*255))<=2 && std::abs(B(t)-std::round(.2f*Linear(192)*255))<=2,"emission factor or sRGB decoding incorrect");
   Check((center(unlit)&0xffffff)==0,"KHR unlit gained emission");
   std::string error;auto identity=[h.draw createModelMaterialShader:"ModelMaterial alloy3dMaterial(ModelMaterial m,ModelMaterialContext c,float4 p){return m;}" diagnostics:error];Check(bool(identity),error.c_str());
   [h.draw setModelShader:identity parameters:{}];Check(center(textured)==t,"identity hook doubled or lost native emission");
   auto probeHDR=[h.draw createModelMaterialShader:"ModelMaterial alloy3dMaterial(ModelMaterial m,ModelMaterialContext c,float4 p){m.baseColor=m.emissive/256;m.emissive=float3(0);return m;}" diagnostics:error];Check(bool(probeHDR),error.c_str());
   [h.draw setModelShader:probeHDR parameters:{}];[h.draw setLightDirection:{0,0,-1} ambient:1 diffuse:0];auto high=center(hdr);Check(std::abs(R(high)-128)<=2 && std::abs(G(high)-64)<=2 && std::abs(B(high)-32)<=2,"HDR strength was clamped before hook");
   // Two compiled identity paths must retain native values above the old user-output clamp.
   auto emissionDebug=[h.draw createModelShader:"float3 alloy3dShade(ModelSurface s,float4 p){return s.emissive/256;}" diagnostics:error];Check(bool(emissionDebug),error.c_str());
   [h.draw setModelShader:emissionDebug parameters:{}];Check(center(hdr)==high,"native HDR emission was clamped");
   auto sampled=[h.draw createModelShader:"float3 alloy3dShade(ModelSurface s,float4 p){return float3(s.metallic,s.roughness,0);}" diagnostics:error];Check(bool(sampled),error.c_str());
   [h.draw setModelShader:sampled parameters:{}];auto values=center(packed);Check(std::abs(R(values)-154)<=2 && std::abs(G(values)-38)<=2,"packed B/G channel/factor or linear decode wrong");
   [h.draw setModelMaterialDetail:{false}];Check((center(packed)&0xffffff)==0x0000ff00,"detail disabled default changed");
   [h.draw setModelShader:{} parameters:{}];[h.draw setModelMaterialDetail:{true}];[h.draw setLightDirection:{0,0,-1} ambient:1 diffuse:0];
   Check((center(metal)&0xffffff)==0 && R(center(dielectric))>=100,"metal retained diffuse hemisphere energy");
   [h.draw setLightDirection:{0,0,-1} ambient:0 diffuse:1];auto m=center(metal),r=center(rough);Check(R(m)>G(m)*1.8 && G(m)>B(m)*2 && R(m)>R(r)+40,"metal reflection tint/roughness response incorrect");
   [h.draw setModelMaterialDetail:{false}];Check(center(metal)==center(dielectric),"legacy detail disabled changed response");
   auto clone=[textured newInstance];[textured release];Check(center(clone)==t,"clone lost emission factors/texture lifetime");
   std::array<Instance,2> placements{{{{-.4f,0,.4f},{},{.6f,.6f,1},{1,1,1,1}},{{.4f,0,.4f},{},{-.6f,.6f,1},{1,1,1,1}}}};
   auto scalar=h.Run(camera,[&]{for(auto&i:placements)[h.draw drawModel:clone position:i.position rotation:i.rotation scale:i.scale color:i.color];});
   Check(scalar==h.Run(camera,[&]{[h.draw drawModelInstances:clone instances:placements];}),"emission instances differ");
   for(auto model:{packed,defaults,metal,rough,dielectric,emission,shared,unlit,clone,noNormals,hdr})[model release];
   std::puts("pbr: defaults, packed B/G, linear/sRGB cache, strength, unlit, hook, metallic direct/tint/roughness, legacy, clone/instances passed");
  }
  [device release];return 0;
 }catch(const std::exception&e){std::fprintf(stderr,"FAIL: %s\n",e.what());return 1;} }
}
