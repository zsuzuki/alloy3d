//
// Copyright 2024 Y.Suzuki(wave.suzuki.z@gmail.com)
//
#import <MetalKit/MetalKit.h>

#include <alloy3d/application.h>

// A borrowed encoder for the end of one frame, after post processing and Draw2D.
// Set all pipeline state needed for the overlay. Do not retain or end the encoder.
@protocol Alloy3DRenderOverlay <NSObject>
- (void)encodeOverlay:(nonnull id<MTLRenderCommandEncoder>)encoder size:(CGSize)pixels;
@end

@interface Renderer : NSObject <MTKViewDelegate>

- (nonnull instancetype)initWithMetalKitView:(nonnull MTKView *)view
                               renderOptions:(alloy3d::RenderOptions)options;
- (nonnull instancetype)initWithMetalKitView:(nonnull MTKView *)view;
- (void)mtkView:(nonnull MTKView *)view drawableSizeWillChange:(CGSize)size;
- (void)drawInMTKView:(nonnull MTKView *)view;
// Synchronously render the same application loop to a caller-owned offscreen pass.
- (BOOL)drawInMTKView:(nonnull MTKView *)view offscreen:(nullable MTLRenderPassDescriptor *)pass;
// The overlay is optional and is never stored. A nil pass selects the window drawable.
- (BOOL)drawInMTKView:(nonnull MTKView *)view
            offscreen:(nullable MTLRenderPassDescriptor *)pass
              overlay:(nullable id<Alloy3DRenderOverlay>)overlay;
- (void)writeFrameProfile;

- (void)setApplicationLoop:(nonnull alloy3d::ApplicationLoop *)appLoop;
- (void)startApplicationLoop;

@end
