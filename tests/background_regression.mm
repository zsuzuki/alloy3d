#include "render_harness.h"
#include <limits>

static Pixels BackgroundFrame(Harness &h, alloy3d::CameraData &camera,
                              const std::function<void()> &submit)
{
  h.Begin(0);submit();
  auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture=h.multisampleColor?:h.colors[0];
  pass.colorAttachments[0].resolveTexture=h.multisampleColor?h.colors[0]:nil;
  pass.colorAttachments[0].loadAction=MTLLoadActionClear;
  pass.colorAttachments[0].storeAction=h.multisampleColor?MTLStoreActionMultisampleResolve:MTLStoreActionStore;
  pass.depthAttachment.texture=pass.stencilAttachment.texture=h.depth;
  pass.depthAttachment.loadAction=pass.stencilAttachment.loadAction=MTLLoadActionClear;
  pass.depthAttachment.clearDepth=camera.getClearDepth();
  h.commands[0]=[[h.queue commandBuffer] retain];
  [h.draw encodeShadowMap:h.commands[0] camera:&camera];
  auto scenePass=h.post?h.post->begin(pass,0):pass;
  if([h.draw hasBackground]){
    MTLRenderPassDescriptor *bg=[[scenePass copy] autorelease];
    bg.colorAttachments[0].storeAction=MTLStoreActionStore;
    bg.colorAttachments[0].resolveTexture=nil;
    bg.depthAttachment.storeAction=bg.stencilAttachment.storeAction=MTLStoreActionDontCare;
    auto encoder=[h.commands[0] renderCommandEncoderWithDescriptor:bg];
    auto view=[h.draw backgroundCamera:camera];
    [h.draw render:encoder camera:&view phase:ScenePhase::Background];
    [encoder endEncoding];
    scenePass.colorAttachments[0].loadAction=MTLLoadActionLoad;
    scenePass.depthAttachment.loadAction=scenePass.stencilAttachment.loadAction=MTLLoadActionClear;
  }
  auto encoder=[h.commands[0] renderCommandEncoderWithDescriptor:scenePass];
  const bool split=h.post&&h.post->sceneEffects();
  if(split)[h.draw configurePostProcess:h.post.get() camera:camera];
  [h.draw render:encoder camera:&camera phase:split?ScenePhase::Opaque:ScenePhase::All];
  if(split){
    [encoder endEncoding];h.post->captureScene(h.commands[0],0,camera);
    [h.draw setSceneColor:h.post->sceneColor(0) depth:h.post->sceneDepth(0)];
    encoder=[h.commands[0] renderCommandEncoderWithDescriptor:h.post->transparentPass(pass,0)];
    [h.draw render:encoder camera:&camera phase:ScenePhase::Transparent];
  }
  if(h.post){[encoder endEncoding];h.post->prepare(h.commands[0],0);encoder=[h.commands[0] renderCommandEncoderWithDescriptor:pass];h.post->encode(encoder,0);}
  [encoder endEncoding];[h.commands[0] commit];return h.Read(0);
}
static void Submit(Harness&h,MetalModel*m,float z,float size,bool background){
  [h.draw setModelVisibility:alloy3d::ModelVisibility3D{true,true,background}];
  [h.draw drawModel:m position:{0,0,z} rotation:{0,0,0} scale:{size,size,size} color:{1,1,1,1}];
  [h.draw setModelVisibility:alloy3d::ModelVisibility3D{}];
}
static void Test(Harness&h,const std::filesystem::path&root){
  auto red=h.Load(root/"opaque_alpha.glb"),sky=h.Load(root/"unlit.glb"),blend=h.Load(root/"blend_blue.glb");
  alloy3d::CameraData camera;camera.buildPerspective(.9,1,.01,850);camera.buildModelView({0,0,0},{0,0,-1},{0,1,0});
  auto projection=camera.getProjectionMatrix();
  [h.draw setBackgroundProjection:alloy3d::BackgroundProjection3D{1,6000}];
  for(auto bad:{alloy3d::BackgroundProjection3D{0,6000},alloy3d::BackgroundProjection3D{4,3},alloy3d::BackgroundProjection3D{1,std::numeric_limits<float>::quiet_NaN()}}){
    bool threw=false;try{[h.draw setBackgroundProjection:bad];}catch(const std::invalid_argument&){threw=true;}Check(threw,"invalid background projection accepted");
  }
  auto bg=BackgroundFrame(h,camera,[&]{Submit(h,sky,-1800,4000,true);});
  auto triangle = [&] {
    [h.draw drawTriangle:{-1, -1, -3} p1:{1, -1, -3} p2:{0, 1, -3} color:{1, 0, 1, 1}];
  };
  auto foreground = BackgroundFrame(h, camera, triangle);
  auto combined = BackgroundFrame(h, camera, [&] {
    Submit(h, sky, -1800, 4000, true);
    triangle();
  });
  constexpr size_t center = 128 * 256 + 128;
  Check(foreground[center] != bg[center] && combined[center] == foreground[center],
        "background pass consumed foreground triangle");

  auto layers = [&] {
    Submit(h, blend, -1800, 2000, true);
    Submit(h, blend, -1600, 1600, true);
    Submit(h, blend, -5, .4f, false);
    Submit(h, blend, -4, .4f, false);
  };
  [h.draw setTransparentBatching:false];
  auto reference = BackgroundFrame(h, camera, layers);
  [h.draw setTransparentBatching:true];
  auto batched = BackgroundFrame(h, camera, layers);
  Check([h.draw modelDrawCallCount] == 2, "expected one transparent batch per pass");
  Check(batched == reference, "foreground overwrote transparent background instances");
  [h.draw setTransparentBatching:false];

  [h.draw setFog:alloy3d::Fog3D{true,{0,0,0},0,1}];
  [h.draw setHeightFog:alloy3d::HeightFog3D{true,{0,0,0},.5f,0,0,1}];
  Check(BackgroundFrame(h,camera,[&]{Submit(h,sky,-1800,4000,true);})==bg,"foreground fog changed background");
  [h.draw setFog:alloy3d::Fog3D{}];[h.draw setHeightFog:alloy3d::HeightFog3D{}];
  auto baseline=BackgroundFrame(h,camera,[&]{Submit(h,red,-10,20,false);});
  auto both=BackgroundFrame(h,camera,[&]{Submit(h,red,-10,20,false);Submit(h,sky,-1800,4000,true);});
  Check((bg[128*256+128]&0xffffff)!=0,"background clipped at foreground far plane");
  Check(both[128*256+128]==baseline[128*256+128],"foreground lost after background depth pass");
  Check([h.draw modelDrawCallCount]==2,"background and foreground draw counters wrong");
  for(size_t i=0;i<baseline.size();++i)if(baseline[i]&0xffffff)Check(baseline[i]==both[i],"foreground coverage/color changed");
  auto clipped=BackgroundFrame(h,camera,[&]{Submit(h,sky,-1800,4000,true);Submit(h,red,-900,2000,false);});
  Check(clipped==bg,"foreground far clipping changed by background camera");
  auto alpha=BackgroundFrame(h,camera,[&]{Submit(h,blend,-1000,4000,true);Submit(h,sky,-1800,4000,true);});
  Check(alpha[128*256+128]!=bg[128*256+128],"background BLEND missing");
  auto ordered=BackgroundFrame(h,camera,[&]{Submit(h,sky,-1800,4000,true);Submit(h,blend,-1000,4000,true);});
  Check(alpha==ordered,"background transparent sort depends on submission order");
  alloy3d::DirectionalShadow3D shadows;shadows.enabled=true;shadows.bounds={{-4000,-4000,-4000},{4000,4000,0}};
  [h.draw setDirectionalShadow:shadows];
  BackgroundFrame(h,camera,[&]{Submit(h,sky,-1800,4000,true);});
  Check([h.draw shadowDrawCallCount]==0,"background cast a shadow");
  shadows.enabled=false;[h.draw setDirectionalShadow:shadows];
  auto currentProjection=camera.getProjectionMatrix();
  Check(std::memcmp(&projection,&currentProjection,sizeof(projection))==0,"foreground camera mutated");
  for(int i=0;i<12;++i){
    Check(BackgroundFrame(h,camera,[&]{Submit(h,sky,-1800,4000,true);Submit(h,red,-10,20,false);})==both,"repeated background page reuse changed pixels");
    Check(BackgroundFrame(h,camera,[&]{Submit(h,red,-10,20,false);})==baseline,"background draws leaked into subsequent frame");
  }
  camera.buildPerspective(.9, 1, .01, 850, alloy3d::DepthMode::Reversed);
  auto reversed = BackgroundFrame(h, camera, [&] {
    Submit(h, sky, -1800, 4000, true);
    Submit(h, red, -10, 20, false);
  });
  Check(reversed == both, "reversed background changed foreground visibility");
  Check(BackgroundFrame(h, camera, layers) == reference, "reversed transparent layers");
  [red release];[sky release];[blend release];
}
int main(int argc,char**argv){@autoreleasepool{auto device=MTLCreateSystemDefaultDevice();if(!device)return 77;try{
  Check(argc==3,"shader and fixtures required");
  for(auto samples:{1ul,4ul})for(int mode=0;mode<3;++mode){Harness h(device,argv[1],256,samples,mode!=0,mode==2);Test(h,argv[2]);}
  std::puts("PASS background projection/depth/BLEND/shadow/frame reuse; MSAA1/4, LDR/HDR/scene effects");[device release];return 0;
}catch(const std::exception&e){std::fprintf(stderr,"FAIL %s\n",e.what());[device release];return 1;}}}
