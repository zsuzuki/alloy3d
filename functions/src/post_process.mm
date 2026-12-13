#include <alloy3d/metal/post_process.h>
#include <cmath>
#include <simd/simd.h>
#include <stdexcept>

namespace alloy3d::metal
{
PostProcess::PostProcess(id<MTLDevice> device, id<MTLLibrary> library, MTLPixelFormat colorFormat,
                         MTLPixelFormat depthFormat, NSUInteger samples, bool sceneEffects)
    : device_(device), samples_(samples), sceneEffects_(sceneEffects)
{
  auto desc              = [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
  desc.label             = @"Alloy3D HDR tone mapping";
  desc.vertexFunction    = [[library newFunctionWithName:@"postProcessVertex"] autorelease];
  desc.fragmentFunction  = [[library newFunctionWithName:@"toneMapFragment"] autorelease];
  desc.rasterSampleCount = samples;
  desc.colorAttachments[0].pixelFormat = colorFormat;
  desc.depthAttachmentPixelFormat = desc.stencilAttachmentPixelFormat = depthFormat;
  NSError *error                                                      = nil;
  pipeline_ = [device newRenderPipelineStateWithDescriptor:desc error:&error];
  if (!pipeline_)
    throw std::runtime_error(error ? error.localizedDescription.UTF8String
                                   : "HDR pipeline creation failed");
  auto depth                 = [[[MTLDepthStencilDescriptor alloc] init] autorelease];
  depth.depthCompareFunction = MTLCompareFunctionAlways;
  depth.depthWriteEnabled    = NO;
  depthState_                = [device newDepthStencilStateWithDescriptor:depth];
  library_                   = [library retain];
}
PostProcess::~PostProcess()
{
  for (auto &page : pages_)
  {
    [page.color release];
    [page.multisample release];
    [page.bloom release];
    [page.bloomScratch release];
    [page.depth release];
    [page.sceneColor release];
    [page.sceneDepth release];
    [page.aoDepth release];
    [page.ao release];
    page.aoDepth = page.ao = nil;
    [page.volume release];
  }
  for (auto kernel : aoKernel_)
    [kernel release];
  [aoComposite_ release];
  [volumePipeline_ release];
  [depthPipeline_ release];
  [pipeline_ release];
  [depthState_ release];
  [library_ release];
  [bloomExtract_ release];
  [bloomBlur_ release];
}
void PostProcess::set(const PostProcessing3D &settings)
{
  if (settings.ssao && sceneEffects_)
    throw std::invalid_argument("SSAO cannot be combined with split scene effects");
  if (!std::isfinite(settings.exposure) || settings.exposure < 0 || settings.exposure > 16 ||
      int(settings.toneMapping) < 0 || int(settings.toneMapping) > 2 ||
      !std::isfinite(settings.bloom.strength) || settings.bloom.strength < 0 ||
      settings.bloom.strength > 4 || !std::isfinite(settings.bloom.threshold) ||
      settings.bloom.threshold < 0 || settings.bloom.threshold > 64 ||
      !std::isfinite(settings.volumetric.strength) || settings.volumetric.strength < 0 ||
      settings.volumetric.strength > 4 || !std::isfinite(settings.volumetric.density) ||
      settings.volumetric.density < 0 || settings.volumetric.density > 1 ||
      !std::isfinite(settings.volumetric.baseHeight) ||
      !std::isfinite(settings.volumetric.falloff) || settings.volumetric.falloff < 0 ||
      settings.volumetric.falloff > 10 || !std::isfinite(settings.volumetric.maxDistance) ||
      settings.volumetric.maxDistance <= 0 || settings.volumetric.maxDistance > 1000 ||
      !std::isfinite(settings.volumetric.anisotropy) ||
      std::abs(settings.volumetric.anisotropy) > .9f || settings.volumetric.steps < 8 ||
      settings.volumetric.steps > 64 ||
      !std::isfinite(settings.bloom.radius) || settings.bloom.radius < 1 ||
      settings.bloom.radius > 32)
    throw std::invalid_argument("Invalid post-processing settings");
  settings_ = settings;
}
MTLRenderPassDescriptor *PostProcess::begin(MTLRenderPassDescriptor *output, NSUInteger index,
                                            const CameraData *camera)
{
  auto &page   = pages_.at(index);
  auto  target = output.colorAttachments[0].texture;
  if (!target || !target.width || !target.height)
    throw std::invalid_argument("HDR requires a nonempty output target");
  if (!page.color || page.color.width != target.width || page.color.height != target.height ||
      page.releasePending)
  {
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                   width:target.width
                                                                  height:target.height
                                                               mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage       = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    auto color       = [device_ newTextureWithDescriptor:desc];
    if (!color)
      throw std::bad_alloc();
    id<MTLTexture> multisample = nil;
    if (samples_ > 1)
    {
      desc.textureType = MTLTextureType2DMultisample;
      desc.sampleCount = samples_;
      desc.usage       = MTLTextureUsageRenderTarget;
      multisample      = [device_ newTextureWithDescriptor:desc];
      if (!multisample)
      {
        [color release];
        throw std::bad_alloc();
      }
    }
    [page.color release];
    [page.multisample release];
    [page.bloom release];
    [page.bloomScratch release];
    page.bloom = page.bloomScratch = nil;
    page.color                     = color;
    page.multisample               = multisample;
    page.releasePending            = false;
    [page.aoDepth release];
    [page.ao release];
    page.aoDepth = page.ao = nil;
    [page.volume release];
    page.volume = nil;
    [page.depth release];
    [page.sceneColor release];
    [page.sceneDepth release];
    page.depth = page.sceneColor = page.sceneDepth = nil;
    if (sceneEffects_)
    {
      desc.textureType = MTLTextureType2D;
      desc.sampleCount = 1;
      desc.usage       = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      page.sceneColor  = [device_ newTextureWithDescriptor:desc];
      desc.pixelFormat = MTLPixelFormatR32Float;
      desc.usage       = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
      page.sceneDepth  = [device_ newTextureWithDescriptor:desc];
      desc.pixelFormat = output.depthAttachment.texture.pixelFormat;
      desc.textureType = samples_ > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
      desc.sampleCount = samples_;
      desc.usage       = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      page.depth       = [device_ newTextureWithDescriptor:desc];
      if (!page.sceneColor || !page.sceneDepth || !page.depth)
        throw std::bad_alloc();
    }
  }
  MTLRenderPassDescriptor *pass  = [[output copy] autorelease];
  auto                     color = pass.colorAttachments[0];
  color.texture                  = page.multisample ? page.multisample : page.color;
  color.resolveTexture           = page.multisample ? page.color : nil;
  color.loadAction               = MTLLoadActionClear;
  color.storeAction = page.multisample ? MTLStoreActionMultisampleResolve : MTLStoreActionStore;
  if (sceneEffects_)
  {
    color.resolveTexture = page.multisample ? page.sceneColor : nil;
    color.storeAction =
        page.multisample ? MTLStoreActionStoreAndMultisampleResolve : MTLStoreActionStore;
    pass.depthAttachment.texture = pass.stencilAttachment.texture = page.depth;
    pass.depthAttachment.storeAction = pass.stencilAttachment.storeAction = MTLStoreActionStore;
  }
  if (settings_.ssao || (!sceneEffects_ && volumeEnabled()))
  {
    if (!camera || camera->getProjectionMode() != ProjectionMode::Perspective ||
        !output.depthAttachment.texture)
      throw std::invalid_argument("Depth effects require a perspective camera and a depth target");
    beginDepthEffects(page, pass, target.pixelFormat, *camera);
  }
  return pass;
}
void PostProcess::beginDepthEffects(Page &page, MTLRenderPassDescriptor *pass,
                                 MTLPixelFormat outputFormat, const CameraData &camera)
{
  const auto m    = camera.getProjectionMatrix();
  page.projection = {m.columns[0].x, m.columns[1].y, m.columns[2].z, m.columns[3].z};
  if (!aoComposite_)
  {
    NSError *error         = nil;
    auto     desc          = [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
    desc.vertexFunction    = [[library_ newFunctionWithName:@"postProcessVertex"] autorelease];
    desc.fragmentFunction  = [[library_ newFunctionWithName:@"toneMapAO"] autorelease];
    desc.rasterSampleCount = samples_;
    desc.colorAttachments[0].pixelFormat = outputFormat;
    desc.depthAttachmentPixelFormat      = desc.stencilAttachmentPixelFormat =
        pass.depthAttachment.texture.pixelFormat;
    auto composite = [device_ newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!composite)
      throw std::runtime_error(error.localizedDescription.UTF8String);
    aoComposite_ = composite;
  }
  auto &kernel = aoKernel_[settings_.multiScaleSsao];
  if (settings_.ssao && !kernel)
  {
    NSError  *error = nil;
    NSString *name = settings_.multiScaleSsao ? @"screenOcclusionMultiScale" : @"screenOcclusion";
    auto function = [[library_ newFunctionWithName:name] autorelease];
    if (!function)
      throw std::runtime_error("Missing SSAO kernel in metallib");
    kernel = [device_ newComputePipelineStateWithFunction:function error:&error];
    if (!kernel)
      throw std::runtime_error(error.localizedDescription.UTF8String);
  }
  if (!page.aoDepth)
  {
    auto d        = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:pass.depthAttachment.texture.pixelFormat
                                     width:page.color.width
                                    height:page.color.height
                                 mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage       = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    page.aoDepth  = [device_ newTextureWithDescriptor:d];
    if (!page.aoDepth)
      throw std::bad_alloc();
  }
  if (settings_.ssao && !page.ao)
  {
    auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                                               width:(page.color.width + 1) / 2
                                                              height:(page.color.height + 1) / 2
                                                           mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage       = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    page.ao       = [device_ newTextureWithDescriptor:d];
    if (!page.ao)
      throw std::bad_alloc();
  }
  if (samples_ > 1)
  {
    pass.depthAttachment.resolveTexture     = page.aoDepth;
    pass.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterSample0;
    pass.depthAttachment.storeAction        = MTLStoreActionMultisampleResolve;
  }
  else
  {
    pass.depthAttachment.texture = pass.stencilAttachment.texture = page.aoDepth;
    pass.depthAttachment.storeAction                              = MTLStoreActionStore;
  }
}
MTLRenderPassDescriptor *PostProcess::transparentPass(MTLRenderPassDescriptor *output,
                                                      NSUInteger               index)
{
  auto                    &page  = pages_.at(index);
  MTLRenderPassDescriptor *pass  = [[output copy] autorelease];
  auto                     color = pass.colorAttachments[0];
  color.texture                  = page.multisample ? page.multisample : page.color;
  color.resolveTexture           = page.multisample ? page.color : nil;
  color.loadAction               = MTLLoadActionLoad;
  color.storeAction = page.multisample ? MTLStoreActionMultisampleResolve : MTLStoreActionStore;
  pass.depthAttachment.texture = pass.stencilAttachment.texture = page.depth;
  pass.depthAttachment.loadAction = pass.stencilAttachment.loadAction = MTLLoadActionLoad;
  pass.depthAttachment.storeAction = pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
  return pass;
}
void PostProcess::captureScene(id<MTLCommandBuffer> commands, NSUInteger index,
                               const CameraData &camera)
{
  auto &page = pages_.at(index);
  if (!sceneEffects_)
    return;
  if (samples_ == 1)
  {
    auto blit = [commands blitCommandEncoder];
    [blit copyFromTexture:page.color toTexture:page.sceneColor];
    [blit endEncoding];
  }
  if (!depthPipeline_)
  {
    NSError *error = nil;
    depthPipeline_ = [device_
        newComputePipelineStateWithFunction:[[library_
                                                newFunctionWithName:samples_ > 1
                                                                        ? @"resolveSceneDepthMS"
                                                                        : @"resolveSceneDepth"]
                                                autorelease]
                                      error:&error];
    if (!depthPipeline_)
      throw std::runtime_error(error.localizedDescription.UTF8String);
  }
  struct
  {
    simd_float4x4 inverseProjection;
    simd_float4   parameters;
  } uniforms{simd_inverse(camera.getProjectionMatrix()),
             {camera.getProjectionMode() == ProjectionMode::Identity ? 1.f : -1.f,
              camera.getClearDepth(), 0, 0}};
  auto encoder = [commands computeCommandEncoder];
  [encoder setComputePipelineState:depthPipeline_];
  [encoder setTexture:page.depth atIndex:0];
  [encoder setTexture:page.sceneDepth atIndex:1];
  [encoder setBytes:&uniforms length:sizeof(uniforms) atIndex:0];
  [encoder dispatchThreads:MTLSizeMake(page.color.width, page.color.height, 1)
      threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
  [encoder endEncoding];
}
void PostProcess::prepare(id<MTLCommandBuffer> commands, NSUInteger index)
{
  if (settings_.ssao)
  {
    auto &p       = pages_.at(index);
    auto  encoder = [commands computeCommandEncoder];
    encoder.label = @"Half-resolution SSAO";
    [encoder setComputePipelineState:aoKernel_[settings_.multiScaleSsao]];
    [encoder setTexture:p.aoDepth atIndex:0];
    [encoder setTexture:p.ao atIndex:1];
    [encoder setBytes:&p.projection length:sizeof(p.projection) atIndex:0];
    [encoder dispatchThreads:MTLSizeMake(p.ao.width, p.ao.height, 1)
        threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [encoder endEncoding];
  }
  prepareVolume(commands, index);
  if (settings_.bloom.strength <= 0)
    return;
  auto &page = pages_.at(index);
  if (!bloomExtract_)
  {
    NSError *error = nil;
    auto     extract =
        [device_ newComputePipelineStateWithFunction:[[library_ newFunctionWithName:@"bloomExtract"]
                                                         autorelease]
                                               error:&error];
    auto blur =
        [device_ newComputePipelineStateWithFunction:[[library_ newFunctionWithName:@"bloomBlur"]
                                                         autorelease]
                                               error:&error];
    if (!extract || !blur)
    {
      [extract release];
      [blur release];
      throw std::runtime_error("Bloom pipeline creation failed");
    }
    bloomExtract_ = extract;
    bloomBlur_    = blur;
  }
  if (!page.bloom)
  {
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                   width:(page.color.width + 1) / 2
                                                                  height:(page.color.height + 1) / 2
                                                               mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage       = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    auto bloom       = [device_ newTextureWithDescriptor:desc],
         scratch     = [device_ newTextureWithDescriptor:desc];
    if (!bloom || !scratch)
    {
      [bloom release];
      [scratch release];
      throw std::bad_alloc();
    }
    page.bloom        = bloom;
    page.bloomScratch = scratch;
  }
  auto dispatch = [&](id<MTLComputePipelineState> pipeline,
                      id<MTLTexture>
                          input,
                      id<MTLTexture>
                                  output,
                      simd_float4 parameters)
  {
    auto encoder  = [commands computeCommandEncoder];
    encoder.label = @"Alloy3D bloom";
    [encoder setComputePipelineState:pipeline];
    [encoder setTexture:input atIndex:0];
    [encoder setTexture:output atIndex:1];
    [encoder setBytes:&parameters length:sizeof(parameters) atIndex:0];
    [encoder dispatchThreads:MTLSizeMake(output.width, output.height, 1)
        threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [encoder endEncoding];
  };
  dispatch(bloomExtract_, page.color, page.bloom, simd_float4{settings_.bloom.threshold, 0, 0, 0});
  dispatch(bloomBlur_, page.bloom, page.bloomScratch, simd_float4{settings_.bloom.radius, 1, 0, 0});
  dispatch(bloomBlur_, page.bloomScratch, page.bloom, simd_float4{settings_.bloom.radius, 0, 1, 0});
}
void PostProcess::encode(id<MTLRenderCommandEncoder> encoder, NSUInteger page)
{
  simd_float4 parameters = {settings_.exposure,
                            float(settings_.toneMapping),
                            settings_.bloom.strength,
                            volumeEnabled() ? settings_.volumetric.maxDistance : 0.f};
  const bool useDepth = settings_.ssao || (!sceneEffects_ && volumeEnabled());
  [encoder setRenderPipelineState:useDepth ? aoComposite_ : pipeline_];
  if (useDepth)
  {
    auto &p = pages_.at(page);
    const float end = !settings_.ssao ? 0.f : settings_.multiScaleSsao ? 108.f : 65.f;
    [encoder setFragmentBytes:&end length:sizeof(end) atIndex:2];
    [encoder setFragmentTexture:p.aoDepth atIndex:4];
    [encoder setFragmentTexture:p.ao ?: p.color atIndex:5];
    [encoder setFragmentBytes:&p.projection length:sizeof(p.projection) atIndex:1];
  }
  [encoder setDepthStencilState:depthState_];
  [encoder setCullMode:MTLCullModeNone];
  [encoder setFragmentTexture:pages_.at(page).color atIndex:0];
  [encoder setFragmentTexture:settings_.bloom.strength > 0 ? pages_.at(page).bloom
                                                           : pages_.at(page).color
                      atIndex:1];
  [encoder
      setFragmentTexture:pages_.at(page).volume ? pages_.at(page).volume : pages_.at(page).color
                 atIndex:2];
  [encoder setFragmentTexture:pages_.at(page).sceneDepth ? pages_.at(page).sceneDepth
                                                         : pages_.at(page).color
                      atIndex:3];
  [encoder setFragmentBytes:&parameters length:sizeof(parameters) atIndex:0];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}
void PostProcess::setVolumeScene(const CameraData &camera, simd_float3 direction, simd_float3 color,
                                 simd_float4x4 shadow, simd_float4 parameters, id<MTLTexture> map)
{
  if (!volumeEnabled())
  {
    volumeShadow_ = nil;
    return;
  }
  volumeUniforms_.inverseProjection = simd_inverse(camera.getProjectionMatrix());
  volumeUniforms_.inverseView       = simd_inverse(camera.getModelViewMatrix());
  volumeUniforms_.shadowTransform   = shadow;
  volumeUniforms_.shadowParameters  = parameters;
  volumeUniforms_.lightDirection    = simd_make_float4(direction, camera.getClearDepth());
  volumeUniforms_.lightColor        = simd_make_float4(color, settings_.volumetric.strength);
  auto &s                           = settings_.volumetric;
  volumeUniforms_.densityParameters = {s.density, s.baseHeight, s.falloff, s.anisotropy};
  volumeUniforms_.marchParameters   = {
      s.maxDistance,
      float(s.steps),
      camera.getProjectionMode() == ProjectionMode::Identity ? 1.f : -1.f,
      camera.getProjectionMode() == ProjectionMode::Perspective ? 1.f : 0.f};
  volumeShadow_ = map;
}
void PostProcess::prepareVolume(id<MTLCommandBuffer> commands, NSUInteger index)
{
  if (!volumeEnabled())
    return;
  if (!volumeShadow_)
    throw std::logic_error("Volumetric scene lighting was not configured");
  auto &page = pages_.at(index);
  if (!volumePipeline_)
  {
    NSError *error = nil;
    NSString *name = sceneEffects_ ? @"volumeLight" : @"volumeLightPerspective";
    volumePipeline_ =
        [device_ newComputePipelineStateWithFunction:[[library_ newFunctionWithName:name]
                                                         autorelease]
                                               error:&error];
    if (!volumePipeline_)
      throw std::runtime_error(error.localizedDescription.UTF8String);
  }
  if (!page.volume)
  {
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                   width:(page.color.width + 1) / 2
                                                                  height:(page.color.height + 1) / 2
                                                               mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage       = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    page.volume      = [device_ newTextureWithDescriptor:desc];
    if (!page.volume)
      throw std::bad_alloc();
  }
  auto encoder  = [commands computeCommandEncoder];
  encoder.label = @"Alloy3D volumetric light";
  [encoder setComputePipelineState:volumePipeline_];
  [encoder setTexture:sceneEffects_ ? page.sceneDepth : page.aoDepth atIndex:0];
  [encoder setTexture:volumeShadow_ atIndex:1];
  [encoder setTexture:page.volume atIndex:2];
  [encoder setBytes:&volumeUniforms_ length:sizeof(volumeUniforms_) atIndex:0];
  [encoder dispatchThreads:MTLSizeMake(page.volume.width, page.volume.height, 1)
      threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
  [encoder endEncoding];
  volumeShadow_ = nil;
}
void PostProcess::releaseUnusedMemory()
{
  for (auto &page : pages_)
    page.releasePending = true;
}
size_t PostProcess::bytes() const
{
  size_t total = 0;
  for (const auto &page : pages_)
    total += page.color.allocatedSize + page.multisample.allocatedSize + page.bloom.allocatedSize +
             page.bloomScratch.allocatedSize + page.depth.allocatedSize +
             page.sceneColor.allocatedSize + page.sceneDepth.allocatedSize +
             page.volume.allocatedSize + page.aoDepth.allocatedSize + page.ao.allocatedSize;
  return total;
}
bool PostProcess::releasePending() const
{
  for (const auto &page : pages_)
    if (page.releasePending)
      return true;
  return false;
}
} // namespace alloy3d::metal
