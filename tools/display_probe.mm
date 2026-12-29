// Windowed Metal control for display_check.py. No scene, HUD or readback.
// Store callbacks in memory and only write after the last frame drains.
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <atomic>
#include <cmath>
#include <string_view>

namespace
{
constexpr int maxFrames = 2220;
struct Row
{
  double              begin, deadline, target, end;
  std::atomic<double> shown{-1}, start{0}, finish{0};
  bool                visible;
};
Row  rows[maxFrames];
int  count = 0, frames = maxFrames;
bool direct = false, peer = false;
} // namespace

@interface DisplayProbe : NSObject <NSApplicationDelegate, CAMetalDisplayLinkDelegate>
@end

@implementation DisplayProbe
{
  NSWindow           *window;
  id<MTLCommandQueue> queue;
  CAMetalDisplayLink *link;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app
{
  return YES;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
  NSRect rect = NSMakeRect(0, 0, 1280, 720);
  NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable;
  if (peer)
  {
    // Small independent timing reference. No focus, input, screen capture or
    // dependency on the other process's run loop, drawables or command queue.
    auto frame = NSScreen.mainScreen.visibleFrame;
    rect = NSMakeRect(NSMinX(frame) + 8, NSMaxY(frame) - 64, 96, 54);
    style = NSWindowStyleMaskBorderless;
  }
  window = [[NSWindow alloc] initWithContentRect:rect
                                       styleMask:style
                                         backing:NSBackingStoreBuffered
                                           defer:NO];
  window.title              = @"Metal 表示間隔の計測（約37秒で終了）";
  window.releasedWhenClosed = NO;
  CAMetalLayer *layer       = [CAMetalLayer layer];
  layer.device              = MTLCreateSystemDefaultDevice();
  layer.pixelFormat         = MTLPixelFormatRGBA8Unorm_sRGB;
  layer.framebufferOnly     = NO;
  queue                     = [layer.device newCommandQueue];
  if (!queue)
  {
    fprintf(stderr, "Metal device unavailable\n");
    exit(77);
  }
  window.contentView.layer      = layer;
  window.contentView.wantsLayer = YES;
  if (peer)
  {
    window.hasShadow = NO;
    window.ignoresMouseEvents = YES;
    window.level = NSFloatingWindowLevel;
    [window orderFrontRegardless];
  }
  else
  {
    [window center];
    [window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
  }
  layer.drawableSize = peer ? rect.size : CGSizeMake(1600, 900);
  link                         = [[CAMetalDisplayLink alloc] initWithMetalLayer:layer];
  link.delegate                = self;
  float fps                    = frames == maxFrames ? 60 : 30;
  link.preferredFrameRateRange = CAFrameRateRangeMake(fps, fps, fps);
  [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)metalDisplayLink:(CAMetalDisplayLink *)sender needsUpdate:(CAMetalDisplayLinkUpdate *)update
{
  @autoreleasepool
  {
    if (count >= frames)
      return;
    int   i                      = count++;
    auto &r                      = rows[i];
    r.begin                      = CACurrentMediaTime();
    r.deadline                   = update.targetTimestamp;
    r.target                     = update.targetPresentationTimestamp;
    r.visible                    = (window.occlusionState & NSWindowOcclusionStateVisible) != 0;
    id<CAMetalDrawable> drawable = update.drawable;
    if (i == 0)
    {
      if (peer)
        fprintf(stderr, "display=%u ", [window.screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue]);
      CAMetalLayer *layer = drawable.layer;
      fprintf(stderr,
              "sync=%d screen=%ld latency=%g size=%lux%lu\n",
              layer.displaySyncEnabled,
              (long)window.screen.maximumFramesPerSecond,
              link.preferredFrameLatency,
              drawable.texture.width,
              drawable.texture.height);
    }
    auto pass         = [MTLRenderPassDescriptor renderPassDescriptor];
    auto color        = pass.colorAttachments[0];
    color.texture     = drawable.texture;
    color.loadAction  = MTLLoadActionClear;
    color.storeAction = MTLStoreActionStore;
    color.clearColor  = MTLClearColorMake(.014, .035 + .01 * std::sin(i * .02), .06, 1);
    auto buffer       = [queue commandBuffer];
    auto encoder      = [buffer renderCommandEncoderWithDescriptor:pass];
    [encoder endEncoding];
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> b) {
      if (b.status == MTLCommandBufferStatusCompleted)
      {
        rows[i].start  = b.GPUStartTime;
        rows[i].finish = b.GPUEndTime;
      }
    }];
    [drawable addPresentedHandler:^(id<MTLDrawable> d) {
      rows[i].shown = d.presentedTime;
    }];
    if (!direct)
      [buffer presentDrawable:drawable];
    [buffer commit];
    if (direct)
      [drawable present];
    r.end = CACurrentMediaTime();
    if (count == frames)
      dispatch_after(
          dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
            [NSApp terminate:nil];
          });
  }
}

- (void)applicationWillTerminate:(NSNotification *)notification
{
  [link invalidate];
  puts("frame,begin_ms,deadline_ms,target_ms,end_ms,shown_ms,start_ms,finish_ms,visible");
  for (int i = 0; i < count; ++i)
  {
    auto &r = rows[i];
    printf("%d,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%d\n",
           i + 1,
           1000 * r.begin,
           1000 * r.deadline,
           1000 * r.target,
           1000 * r.end,
           1000 * r.shown.load(),
           1000 * r.start.load(),
           1000 * r.finish.load(),
           r.visible);
  }
}
@end

int main(int argc, const char **argv)
{
  if (argc != 2)
    return 2;
  std::string_view mode = argv[1];
  if (mode == "half")
    frames = maxFrames / 2;
  else if (mode == "direct")
    direct = true;
  else if (mode == "peer")
    peer = true;
  else if (mode != "clear")
    return 2;
  @autoreleasepool
  {
    auto                                                 app   = [NSApplication sharedApplication];
    __attribute__((objc_precise_lifetime)) DisplayProbe *probe = [DisplayProbe new];
    app.delegate                                               = probe;
    [app setActivationPolicy:peer ? NSApplicationActivationPolicyAccessory
                                  : NSApplicationActivationPolicyRegular];
    [app run];
  }
}
