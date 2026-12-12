//
// Copyright 2023 Y.Suzuki(wave.suzuki.z@gmail.com)
//
#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#import <CoreText/CTFont.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#include <cinttypes>
#import <alloy3d/metal/texture.h>
#include <memory>

@class MemoryCache;

// A queued draw owns its texture even if the cache evicts it before encoding.
struct ReleaseTextTexture
{
  void operator()(Texture *_Nonnull texture) const { [texture release]; }
};
using TextTexturePtr = std::unique_ptr<Texture, ReleaseTextTexture>;

//
//
//
@interface FontRender : NSObject

- (void)SetFont:(const char *_Nonnull)fontName;
- (void)SetSize:(float)fontSize;
- (void)SetColor:(CGFloat)red green:(CGFloat)green blue:(CGFloat)blue;
- (void)SetColor:(CGFloat)red green:(CGFloat)green blue:(CGFloat)blue alpha:(CGFloat)alpha;
- (void)ClearFont;
- (void)clearRenderCache;
- (void)setCacheLimit:(NSUInteger)limit;
- (NSUInteger)cacheBytes;
- (NSUInteger)cacheCount;
- (nonnull NSString *)CacheKey:(nonnull NSString *)message;
- (nonnull Texture *)newTextureForMessage:(nonnull NSString *)message
                                   device:(nonnull id<MTLDevice>)device
                                    cache:(nonnull MemoryCache *)cache
                                     rect:(nonnull CGRect *)rect;

@end
