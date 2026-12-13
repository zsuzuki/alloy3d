#pragma once
#import <Metal/Metal.h>

namespace alloy3d::metal
{
// One set per in-flight frame. Draw3D uses manual reference counting.
struct ReflectionTargets
{
  id<MTLTexture> color = nil, depth = nil, msaa = nil;

  ~ReflectionTargets() { clear(); }
  void clear()
  {
    [color release];
    [depth release];
    [msaa release];
    color = depth = msaa = nil;
  }

  bool prepare(id<MTLDevice> device, MTLPixelFormat format, MTLPixelFormat depthFormat,
               NSUInteger samples, NSUInteger width, NSUInteger height)
  {
    if (color && color.width == width && color.height == height)
      return true;
    clear();
    auto desc        = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                          width:width
                                                                         height:height
                                                                      mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage       = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    color            = [device newTextureWithDescriptor:desc];
    desc.usage       = MTLTextureUsageRenderTarget;
    if (samples > 1)
    {
      desc.textureType = MTLTextureType2DMultisample;
      desc.sampleCount = samples;
      msaa             = [device newTextureWithDescriptor:desc];
    }
    desc.pixelFormat = depthFormat;
    depth            = [device newTextureWithDescriptor:desc];
    if (!color || !depth || (samples > 1 && !msaa))
    {
      clear();
      return false;
    }
    return true;
  }

  MTLRenderPassDescriptor *pass(double clearDepth) const
  {
    auto pass       = [MTLRenderPassDescriptor renderPassDescriptor];
    auto dst        = pass.colorAttachments[0];
    dst.texture     = msaa ?: color;
    dst.loadAction  = MTLLoadActionClear;
    dst.clearColor  = MTLClearColorMake(0, 0, 0, 0);
    dst.storeAction = msaa ? MTLStoreActionMultisampleResolve : MTLStoreActionStore;
    if (msaa)
      dst.resolveTexture = color;
    pass.depthAttachment.texture = pass.stencilAttachment.texture = depth;
    pass.depthAttachment.loadAction = pass.stencilAttachment.loadAction = MTLLoadActionClear;
    pass.depthAttachment.clearDepth                                     = clearDepth;
    return pass;
  }
  size_t bytes() const { return color.allocatedSize + depth.allocatedSize + msaa.allocatedSize; }
};
} // namespace alloy3d::metal
