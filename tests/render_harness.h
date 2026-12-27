#pragma once
#include <algorithm>
#include <alloy3d/camera.h>
#import <alloy3d/metal/draw3d.h>
#include <alloy3d/metal/normal_matrix.h>
#include <alloy3d/metal/post_process.h>
#include <alloy3d/metal/pass_timings.h>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <functional>
#include <stdexcept>
#include <vector>

using Instance = alloy3d::ModelInstance;
using Pixels   = std::vector<uint32_t>;
static void Check(bool condition, const char *message)
{
  if (!condition)
    throw std::runtime_error(message);
}

struct Harness
{
  id<MTLDevice>                                device;
  id<MTLLibrary>                               library;
  MTKView                                     *view;
  Draw3D                                      *draw;
  id<MTLCommandQueue>                          queue;
  id<MTLTexture>                               colors[3];
  id<MTLTexture>                               depth;
  id<MTLTexture>                               multisampleColor = nil;
  id<MTLCommandBuffer>                         commands[3] = {nil, nil, nil};
  double                                       submitMs = 0, encodeMs = 0, gpuMs = 0;
  NSUInteger                                   size;
  std::unique_ptr<alloy3d::metal::PostProcess> post;
  MTLClearColor                                clearColor = MTLClearColorMake(0, 0, 0, 0);

  Harness(id<MTLDevice> d, const char *shader, NSUInteger dimension = 256, NSUInteger samples = 1,
          bool hdr = false, bool sceneEffects = false, NSUInteger height = 0,
          bool srgb = false)
      : device(d), size(dimension)
  {
    NSError *error = nil;
    library = [d newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:shader]]
                             error:&error];
    Check(library != nil, "shader library missing");
    view                  = [[MTKView alloc] initWithFrame:NSMakeRect(0, 0, 256, 256) device:d];
    view.colorPixelFormat = srgb ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm;
    view.depthStencilPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    Check([d supportsTextureSampleCount:samples], "unsupported harness sample count");
    view.sampleCount = samples;
    draw             = [[Draw3D alloc]
        initWithMetalKitView:view
                   shaderlib:library
                 colorFormat:hdr ? MTLPixelFormatRGBA16Float : view.colorPixelFormat];
    if (hdr)
      post = std::make_unique<alloy3d::metal::PostProcess>(
          d, library, view.colorPixelFormat, view.depthStencilPixelFormat, samples, sceneEffects);
    queue      = [d newCommandQueue];
    auto desc        = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:view.colorPixelFormat
                                     width:size
                                    height:(height ? height : size)mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModeShared;
    for (auto &color : colors)
      color = [d newTextureWithDescriptor:desc];
    if (samples > 1)
    {
      desc.storageMode = MTLStorageModePrivate;
      desc.textureType = MTLTextureType2DMultisample;
      desc.sampleCount = samples;
      multisampleColor = [d newTextureWithDescriptor:desc];
      Check(multisampleColor != nil, "MSAA color allocation failed");
    }
    desc.pixelFormat        = view.depthStencilPixelFormat;
    desc.storageMode        = MTLStorageModePrivate;
    depth                   = [d newTextureWithDescriptor:desc];
  }
  ~Harness()
  {
    for (auto command : commands)
    {
      if (command && command.status < MTLCommandBufferStatusCommitted)
        [command commit];
      [command waitUntilCompleted];
      [command release];
    }
    post.reset();
    [draw release];
    [view release];
    [library release];
    [queue release];
    [depth release];
    [multisampleColor release];
    for (auto color : colors)
      [color release];
  }
  MetalModel *Load(const std::filesystem::path &path)
  {
    auto model = [[MetalModel alloc] initWithFile:[NSString stringWithUTF8String:path.c_str()]
                                           device:device];
    Check(model.loaded, "fixture failed to load");
    return model;
  }
  void Begin(int slot)
  {
    if (commands[slot])
    {
      [commands[slot] waitUntilCompleted];
      Check(commands[slot].status == MTLCommandBufferStatusCompleted, "GPU command failed");
      [commands[slot] release];
      commands[slot] = nil;
    }
    [draw beginFrame];
  }
  void Encode(int slot, alloy3d::CameraData &camera,
              const std::function<void(id<MTLRenderCommandEncoder>)> &after = {},
              alloy3d::metal::PassTimings *timings = nullptr,
              alloy3d::metal::IndexRangeSelector *selector = nullptr)
  {
    auto pass                            = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture     = colors[slot];
    pass.colorAttachments[0].clearColor  = clearColor;
    pass.colorAttachments[0].loadAction  = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (multisampleColor)
    {
      pass.colorAttachments[0].texture        = multisampleColor;
      pass.colorAttachments[0].resolveTexture = colors[slot];
      pass.colorAttachments[0].storeAction    = MTLStoreActionMultisampleResolve;
    }
    pass.depthAttachment.texture      = depth;
    pass.depthAttachment.loadAction   = MTLLoadActionClear;
    pass.depthAttachment.clearDepth   = camera.getClearDepth();
    pass.stencilAttachment.texture    = depth;
    pass.stencilAttachment.loadAction = MTLLoadActionClear;
    commands[slot]                    = [[queue commandBuffer] retain];
    [draw encodeShadowMap:commands[slot] camera:&camera timings:timings];
    [draw encodePlanarReflection:commands[slot] camera:&camera
                          target:pass.colorAttachments[0].texture timings:timings];
    [draw encodeInstanceCulling:commands[slot] camera:camera];
    auto scenePass = post ? post->begin(pass, slot, &camera) : pass;
    if (timings)
      timings->attach(scenePass, alloy3d::metal::PassTimings::Scene);
    auto encoder = [commands[slot] renderCommandEncoderWithDescriptor:scenePass];
    const bool split = post && post->sceneEffects();
    if (post && post->volumeEnabled())
      [draw configurePostProcess:post.get() camera:camera];
    [draw render:encoder camera:&camera phase:split ? ScenePhase::Opaque : ScenePhase::All
          ranges:selector];
    if (split)
    {
      [encoder endEncoding];
      post->captureScene(commands[slot], slot, camera);
      [draw setSceneColor:post->sceneColor(slot) depth:post->sceneDepth(slot)];
      auto transparent = post->transparentPass(pass, slot);
      if (timings)
        timings->attach(transparent, alloy3d::metal::PassTimings::Transparent);
      encoder = [commands[slot] renderCommandEncoderWithDescriptor:transparent];
      [draw render:encoder camera:&camera phase:ScenePhase::Transparent];
    }
    if (post)
    {
      [encoder endEncoding];
      post->prepare(commands[slot], slot);
      if (timings)
        timings->attach(pass, alloy3d::metal::PassTimings::Composite);
      encoder = [commands[slot] renderCommandEncoderWithDescriptor:pass];
      post->encode(encoder, slot);
    }
    if (after)
      after(encoder);
    [encoder endEncoding];
  }
  Pixels Read(int slot)
  {
    [commands[slot] waitUntilCompleted];
    Check(commands[slot].status == MTLCommandBufferStatusCompleted, "GPU command failed");
    gpuMs = (commands[slot].GPUEndTime - commands[slot].GPUStartTime) * 1000;
    Pixels result(size * colors[slot].height);
    [colors[slot] getBytes:result.data()
               bytesPerRow:size * 4
                fromRegion:MTLRegionMake2D(0, 0, size, colors[slot].height)
               mipmapLevel:0];
    return result;
  }
  Pixels Run(alloy3d::CameraData &camera, const std::function<void()> &submit,
             alloy3d::metal::PassTimings *timings = nullptr)
  {
    Begin(0);
    auto t0 = std::chrono::steady_clock::now();
    submit();
    auto t1 = std::chrono::steady_clock::now();
    Encode(0, camera, {}, timings);
    auto t2  = std::chrono::steady_clock::now();
    submitMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
    encodeMs = std::chrono::duration<double, std::milli>(t2 - t1).count();
    [commands[0] commit];
    return Read(0);
  }
};
