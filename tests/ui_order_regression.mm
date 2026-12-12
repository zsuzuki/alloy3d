#import <alloy3d/metal/draw2d.h>
#include <alloy3d/application.h>
#include <cmath>
#include <cstdio>
#include <functional>
#include <stdexcept>
#include <vector>

static void Check(bool value,const char *message) { if(!value)throw std::runtime_error(message); }
using Pixels=std::vector<uint32_t>;
struct Fixture {
  id<MTLDevice> device;id<MTLCommandQueue> queue;id<MTLLibrary> library;
  MTKView *view;Draw2D *draw;id<MTLTexture> color,depth,multisample,spriteTexture;MetalSprite *sprite;
  float scale;NSUInteger samples;
  Fixture(id<MTLDevice> d,const char *shaders,NSUInteger count):device(d),samples(count) {
    NSError *error=nil;library=[d newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:shaders]] error:&error];
    Check(library!=nil,"shader library missing");queue=[d newCommandQueue];
    view=[[MTKView alloc]initWithFrame:NSMakeRect(0,0,256,256) device:d];view.colorPixelFormat=MTLPixelFormatBGRA8Unorm;
    view.depthStencilPixelFormat=MTLPixelFormatDepth32Float_Stencil8;view.sampleCount=count;
    draw=[[Draw2D alloc]initWithMetalKitView:view shaderlib:library];draw.screenSize=CGSizeMake(256,256);
    scale=[[NSScreen mainScreen]backingScaleFactor];[draw setTextFont:@"Helvetica"];[draw setTextFontSize:28];
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:view.colorPixelFormat width:256 height:256 mipmapped:NO];
    desc.usage=MTLTextureUsageRenderTarget;desc.storageMode=MTLStorageModeShared;color=[d newTextureWithDescriptor:desc];
    desc.storageMode=MTLStorageModePrivate;
    if(count>1){desc.textureType=MTLTextureType2DMultisample;desc.sampleCount=count;multisample=[d newTextureWithDescriptor:desc];}
    else multisample=nil;
    desc.pixelFormat=view.depthStencilPixelFormat;depth=[d newTextureWithDescriptor:desc];
    auto sprDesc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:32 height:32 mipmapped:NO];
    sprDesc.storageMode=MTLStorageModeShared;sprDesc.usage=MTLTextureUsageShaderRead;
    spriteTexture=[d newTextureWithDescriptor:sprDesc];std::vector<uint32_t> whites(32*32,0xffffffff);
    [spriteTexture replaceRegion:MTLRegionMake2D(0,0,32,32) mipmapLevel:0 withBytes:whites.data() bytesPerRow:32*4];
    sprite=[[MetalSprite alloc]initWithTexture:spriteTexture];sprite.position=simd_make_float2(12,24)*scale;sprite.scale=scale;sprite.color=simd_make_float4(0,0,1,1);
  }
  ~Fixture(){[sprite release];[spriteTexture release];[multisample release];[depth release];[color release];[draw release];[view release];[library release];[queue release];}
  void Green(float alpha=1){[draw fillRect:{0,0} to:{256/scale,256/scale} color:{0,1,0,alpha}];}
  void Text(simd_float4 c={1,0,0,1}){[draw setTextColorRed:c.x green:c.y blue:c.z alpha:c.w];[draw print:@"WW" x:12 y:24];}
  Pixels Frame(const std::function<void()> &submit){
    [draw beginFrame];submit();auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture=multisample?:color;pass.colorAttachments[0].resolveTexture=multisample?color:nil;
    pass.colorAttachments[0].loadAction=MTLLoadActionClear;pass.colorAttachments[0].storeAction=multisample?MTLStoreActionMultisampleResolve:MTLStoreActionStore;
    pass.depthAttachment.texture=pass.stencilAttachment.texture=depth;
    pass.depthAttachment.loadAction=pass.stencilAttachment.loadAction=MTLLoadActionClear;
    auto cmd=[queue commandBuffer];auto encoder=[cmd renderCommandEncoderWithDescriptor:pass];[draw render:encoder];[encoder endEncoding];
    [cmd commit];[cmd waitUntilCompleted];Check(cmd.status==MTLCommandBufferStatusCompleted,"GPU command failed");
    Pixels pixels(256*256);[color getBytes:pixels.data() bytesPerRow:256*4 fromRegion:MTLRegionMake2D(0,0,256,256) mipmapLevel:0];return pixels;
  }
};
static void Test(Fixture &f){
  auto solid=f.Frame([&]{f.Green();});auto visible=f.Frame([&]{f.Green();f.Text();});
  Check(solid!=visible,"text reference missing");
  // Keep the GPU texture while evicting its CPU bitmap. The cached layout must
  // still be enough to place the text without invoking CoreText again.
  [f.draw setTextBitmapLimit:0 textureLimit:1024*1024];
  [f.draw setTextBitmapLimit:1024*1024 textureLimit:1024*1024];
  Check(f.Frame([&]{f.Green();f.Text();})==visible,"cached text lost its original layout");
  Check([f.draw memoryStats].textBitmapCacheBytes==0,"texture hit rebuilt the text bitmap");
  Check(f.Frame([&]{f.Green();f.Text();[f.draw setTextBitmapLimit:0 textureLimit:0];})==visible,
        "eviction released queued text");
  [f.draw setTextBitmapLimit:1024*1024 textureLimit:1024*1024];
  Check(f.Frame([&]{f.Text();f.Green();})==visible,"legacy text-last order changed");
  Check(f.Frame([&]{[f.draw setDrawPriority:0];f.Text();f.Green();})==solid,"same-priority rear text escaped opaque panel");
  Check(f.Frame([&]{[f.draw setDrawPriority:0];f.Green();f.Text();})==visible,"same-priority foreground text missing");
  Check(f.Frame([&]{[f.draw setDrawPriority:30];f.Text();[f.draw setDrawPriority:-20];f.Green();})==visible,"priority ignored for text");
  Check(f.Frame([&]{[f.draw setDrawPriority:30];f.Green();[f.draw setDrawPriority:-20];f.Text();})==solid,"priority ignored for panel");
  Check(f.Frame([&]{f.Text();[f.draw setDrawPriority:0];f.Green();})==solid,"draws queued before opt-in lost submission order");
  auto blue=f.Frame([&]{f.Green();[f.draw drawSprite:f.sprite];});
  Check(blue!=solid,"sprite reference missing");
  Check(f.Frame([&]{[f.draw setDrawPriority:0];[f.draw drawSprite:f.sprite];f.Green();})==solid,"sprite escaped later panel");
  Check(f.Frame([&]{[f.draw setDrawPriority:0];f.Green();[f.draw drawSprite:f.sprite];})==blue,"sprite over panel missing");
  Check(f.Frame([&]{[f.draw setDrawPriority:9];[f.draw drawSprite:f.sprite];[f.draw setDrawPriority:-5];f.Green();})==blue,"sprite priority ignored");
  auto spriteText=f.Frame([&]{f.Green();[f.draw drawSprite:f.sprite];f.Text();});
  Check(f.Frame([&]{[f.draw setDrawPriority:0];f.Green();[f.draw drawSprite:f.sprite];f.Text();})==spriteText,"sprite/text call order incorrect");
  auto topBlue=f.Frame([&]{f.Green();f.Text({0,0,1,1});});
  for(int i=0;i<12;++i)Check(f.Frame([&]{[f.draw setDrawPriority:0];f.Text();f.Green();f.Text({0,0,1,1});})==topBlue,"alternating text/panel/text unstable across pages");
  Check(f.Frame([&]{[f.draw setDrawPriority:0];f.Text();[f.draw drawSprite:f.sprite];f.Green();})==solid,"alternating text/sprite/panel incorrect");
  // Alpha must blend with the already rendered glyph rather than overlaying it later.
  auto glyph=f.Frame([&]{f.Text();});
  auto translucent=f.Frame([&]{[f.draw setDrawPriority:0];f.Text();f.Green(.5f);});
  bool blended=false;for(size_t i=0;i<glyph.size();++i){const auto red=(glyph[i]>>16)&255;if(red>200){
    const auto r=(translucent[i]>>16)&255,g=(translucent[i]>>8)&255;
    Check(r>=98&&r<=132&&g>=124&&g<=132,"panel alpha did not attenuate rear text");blended=true;}}
  Check(blended,"no glyph interior for alpha check");
  Check(f.Frame([&]{[f.draw setDrawPriority:0];
    [f.draw drawLine:{0,20} to:{90,20} color:{1,0,0,1}];
    [f.draw drawRect:{10,10} to:{80,80} color:{1,0,0,1}];
    [f.draw drawRoundRect:{10,10} to:{80,80} radius:8 color:{1,0,0,1}];
    [f.draw drawPolygon:{40,40} radius:12 rotate:0 numSides:6 color:{1,0,0,1}];
    [f.draw fillRoundRect:{10,10} to:{80,80} radius:8 color:{1,0,0,1}];
    [f.draw fillPolygon:{40,40} radius:12 rotate:0 numSides:6 color:{1,0,0,1}];f.Green();
  })==solid,"primitive kind bypassed ordered commands");
  Check(f.Frame([&]{f.Text();f.Green();})==visible,"priority/mode leaked into next frame");
  [f.draw beginFrame];[f.draw setDrawPriority:999];f.Text();[f.draw discardFrame];
  Check(f.Frame([&]{f.Text();f.Green();})==visible,"discard did not reset priority/mode");
  [f.draw beginFrame];[f.draw setDrawPriority:0];f.Text();f.Green();[f.draw releaseUnusedMemory];
  Check(f.Frame([]{})==solid,"beginFrame/cache release dropped queued ordered draws");
  Check(f.Frame([&]{f.Text();f.Green();})==visible,"page release changed legacy text");
}
int main(int argc,char **argv){@autoreleasepool{if(argc!=2)return 2;auto d=MTLCreateSystemDefaultDevice();if(!d)return 77;try{
  for(auto count:{1ul,4ul}){Fixture f(d,argv[1],count);Test(f);}std::puts("PASS unified text/shape/sprite priorities, stable equal-priority order, alpha, legacy, page/discard/cache reuse; MSAA1/4");[d release];return 0;
}catch(const std::exception&e){std::fprintf(stderr,"FAIL %s\n",e.what());[d release];return 1;}}}
