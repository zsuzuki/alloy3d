#include "scene.h"
#include <algorithm>
#include <atomic>

using namespace checker;
static constexpr CGFloat Panel = 324;

@interface Inspector : NSView
@end
@implementation Inspector
- (BOOL)isFlipped
{
  return YES;
}
@end

@interface                                Stage : MTKView
@property(nonatomic, assign) Scene       *scene;
@property(nonatomic, weak) NSPopUpButton *views;
@property(nonatomic, copy) void (^openFile)(NSString *);
@end
@implementation Stage
- (void)mouseDragged:(NSEvent *)event
{
  if (event.modifierFlags & NSEventModifierFlagShift)
  {
    [self rightMouseDragged:event];
    return;
  }
  [_views selectItemAtIndex:5];
  _scene->yaw -= event.deltaX * .008f;
  _scene->pitch = std::clamp(_scene->pitch + float(event.deltaY) * .008f, -1.57f, 1.57f);
}
- (void)rightMouseDragged:(NSEvent *)event
{
  auto s = self.bounds.size;
  _scene->pan += simd_make_float2(-event.deltaX, event.deltaY) *
                 float(2.14 / (std::min(s.width, s.height) * _scene->zoom));
}
- (void)scrollWheel:(NSEvent *)event
{
  float speed = event.hasPreciseScrollingDeltas ? .004f : .08f;
  _scene->zoom =
      std::clamp(_scene->zoom * expf(std::clamp(float(speed * event.scrollingDeltaY), -.25f, .25f)),
                 .1f,
                 100.f);
}
- (void)magnifyWithEvent:(NSEvent *)event
{
  _scene->zoom = std::clamp(_scene->zoom * float(1 + event.magnification), .1f, 100.f);
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender
{
  return NSDragOperationCopy;
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender
{
  NSURL *url = [sender.draggingPasteboard
                   readObjectsForClasses:@[ NSURL.class ]
                                 options:@{NSPasteboardURLReadingFileURLsOnlyKey : @YES}]
                   .firstObject;
  if (!url)
    return NO;
  self.openFile(url.path);
  return YES;
}
@end

@interface Checker : NSObject <NSApplicationDelegate, MTKViewDelegate>
@end
@implementation Checker
{
  NSWindow            *window;
  Stage               *stage;
  Inspector           *panel;
  NSTextField         *nameLabel, *geometry, *perf, *timing, *welcome, *warnings;
  NSPopUpButton       *clips, *modes, *views, *backgrounds;
  NSButton            *play, *reload, *shadow, *grid, *box, *detail, *normalMap, *ortho;
  NSSlider            *timeline, *light;
  Scene                scene;
  float                seconds;
  bool                 playing;
  Clock::time_point    last, sample;
  double               cpuTotal;
  NSUInteger           frames;
  dispatch_semaphore_t slots;
  std::atomic<double>  gpu;
}

- (NSTextField *)label:(NSString *)text y:(CGFloat)y height:(CGFloat)height
{
  auto label          = [NSTextField labelWithString:text];
  label.frame         = NSMakeRect(20, y, Panel - 40, height);
  label.font          = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightRegular];
  label.lineBreakMode = NSLineBreakByTruncatingMiddle;
  [panel addSubview:label];
  return label;
}
- (void)heading:(NSString *)title y:(CGFloat)y
{
  auto label      = [self label:title y:y height:18];
  label.font      = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
  label.textColor = NSColor.systemTealColor;
}
- (NSButton *)button:(NSString *)title action:(SEL)action x:(CGFloat)x y:(CGFloat)y w:(CGFloat)w
{
  auto button  = [NSButton buttonWithTitle:title target:self action:action];
  button.frame = NSMakeRect(x, y, w, 30);
  [panel addSubview:button];
  return button;
}
- (NSButton *)toggle:(NSString *)title x:(CGFloat)x y:(CGFloat)y
{
  auto button  = [NSButton checkboxWithTitle:title target:self action:@selector(settings:)];
  button.frame = NSMakeRect(x, y, 143, 22);
  [panel addSubview:button];
  return button;
}
- (NSPopUpButton *)popup:(NSArray<NSString *> *)items
                  action:(SEL)action
                       x:(CGFloat)x
                       y:(CGFloat)y
                       w:(CGFloat)w
{
  auto popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(x, y, w, 28) pullsDown:NO];
  [popup addItemsWithTitles:items];
  popup.target = self;
  popup.action = action;
  [panel addSubview:popup];
  return popup;
}
- (void)buildInspector
{
  auto root              = window.contentView;
  panel                  = [[Inspector alloc]
      initWithFrame:NSMakeRect(stage.frame.size.width, 0, Panel, root.bounds.size.height)];
  panel.autoresizingMask = NSViewMinXMargin | NSViewHeightSizable;
  [root addSubview:panel];
  nameLabel          = [self label:@"GLB Checker" y:17 height:25];
  nameLabel.font     = [NSFont systemFontOfSize:17 weight:NSFontWeightSemibold];
  auto open          = [self button:@"GLB を開く…" action:@selector(open:) x:16 y:47 w:150];
  open.keyEquivalent = @"o";
  open.keyEquivalentModifierMask = NSEventModifierFlagCommand;
  reload               = [self button:@"再読み込み" action:@selector(reload:) x:168 y:47 w:140];
  reload.keyEquivalent = @"r";
  reload.keyEquivalentModifierMask = NSEventModifierFlagCommand;
  reload.enabled                   = NO;

  [self heading:@"モデル" y:90];
  geometry           = [self label:@"GLB を開くと情報が表示されます" y:110 height:92];
  warnings           = [self label:@"" y:202 height:20];
  warnings.textColor = NSColor.systemOrangeColor;
  [self heading:@"パフォーマンス" y:232];
  perf      = [self label:@"—" y:253 height:72];
  perf.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];

  [self heading:@"カメラ" y:330];
  views = [self popup:@[ @"斜め", @"正面  +Z", @"右  +X", @"背面  −Z", @"上  +Y", @"自由視点" ]
               action:@selector(viewpoint:)
                    x:16
                    y:349
                    w:130];
  [self button:@"全体表示" action:@selector(fit:) x:149 y:347 w:90];
  stage.views     = views;
  ortho           = [self toggle:@"平行" x:246 y:351];
  ortho.frameSize = NSMakeSize(72, 22);
  [self heading:@"描画" y:391];
  modes = [self popup:@[ @"標準", @"ベースカラー", @"法線", @"UV チェッカー", @"ワイヤーフレーム" ]
               action:@selector(settings:)
                    x:16
                    y:411
                    w:163];
  backgrounds     = [self popup:@[ @"背景・暗", @"背景・明", @"背景・黒" ]
                         action:@selector(settings:)
                              x:178
                              y:411
                              w:130];
  auto label      = [self label:@"光の向き" y:452 height:22];
  label.frameSize = NSMakeSize(75, 22);
  light           = [NSSlider sliderWithValue:scene.light
                                     minValue:-M_PI
                                     maxValue:M_PI
                                       target:self
                                       action:@selector(settings:)];
  light.frame     = NSMakeRect(94, 448, 210, 26);
  [panel addSubview:light];
  grid            = [self toggle:@"グリッド" x:20 y:480];
  box             = [self toggle:@"表示範囲" x:168 y:480];
  shadow          = [self toggle:@"影" x:20 y:506];
  normalMap       = [self toggle:@"法線マップ" x:168 y:506];
  normalMap.state = NSControlStateValueOn;
  detail          = [self toggle:@"金属・粗さ・AO" x:20 y:532];

  [self heading:@"アニメーション" y:571];
  clips          = [self popup:@[ @"クリップなし" ] action:@selector(selectClip:) x:16 y:592 w:292];
  clips.enabled  = NO;
  timeline       = [NSSlider sliderWithValue:0
                                    minValue:0
                                    maxValue:1
                                      target:self
                                      action:@selector(scrub:)];
  timeline.frame = NSMakeRect(18, 626, 288, 23);
  timeline.enabled = NO;
  [panel addSubview:timeline];
  play         = [self button:@"再生" action:@selector(play:) x:16 y:655 w:102];
  play.enabled = NO;
  timing       = [self label:@"—" y:660 height:23];
  timing.frame = NSMakeRect(130, 661, 174, 22);
  auto help    = [self label:@"ドラッグで回転  ·  右ドラッグで移動\nスクロールまたはピンチでズーム"
                           y:701
                      height:42];
  help.font    = [NSFont systemFontOfSize:12];
  help.textColor = NSColor.secondaryLabelColor;
}
- (void)error:(NSString *)message
{
  auto alert            = [NSAlert new];
  alert.messageText     = @"GLB Checker";
  alert.informativeText = message;
  [alert beginSheetModalForWindow:window completionHandler:nil];
}
- (void)open:(id)sender
{
  auto dialog = NSOpenPanel.openPanel;
  [dialog beginSheetModalForWindow:window
                 completionHandler:^(NSModalResponse response) {
                   if (response == NSModalResponseOK)
                     [self load:dialog.URL.path reload:NO];
                 }];
}
- (void)reload:(id)sender
{
  if (scene.path)
    [self load:scene.path reload:YES];
}
- (void)showGeometry
{
  auto s               = scene.info;
  auto d               = scene.bounds.max - scene.bounds.min;
  geometry.stringValue = [NSString
      stringWithFormat:@"%@ 三角形   ·   %@ パーツ   ·   %@ 材質\n%@ ノード   ·   %@ スキン   ·   "
                       @"%@ クリップ\nMASK %@   ·   BLEND %@   ·   法線マップ %@\nテクスチャ %@ 枚 "
                       @"  ·   UV なし %@\nXYZ   %.4g × %.4g × %.4g",
                       s[@"triangles"],
                       s[@"parts"],
                       s[@"materials"],
                       s[@"nodes"],
                       s[@"skins"],
                       @(scene.model.animationCount),
                       s[@"mask_parts"],
                       s[@"blend_parts"],
                       s[@"normal_map_parts"],
                       s[@"textures"],
                       s[@"primitives_without_uv0"],
                       d.x,
                       d.y,
                       d.z];
  geometry.toolTip     = geometry.stringValue;
  warnings.stringValue = [s[@"warnings"] componentsJoinedByString:@"  /  "];
  warnings.toolTip     = [s[@"warnings"] componentsJoinedByString:@"\n"];
}
- (void)load:(NSString *)path reload:(BOOL)again
{
  auto index = again ? scene.model.currentAnimationIndex : 0;
  auto error = scene.load(path, index, again ? seconds : 0, again);
  if (error)
  {
    [self error:error];
    return;
  }
  if (!again)
  {
    seconds = 0;
    playing = scene.model.animationCount > 0;
  }
  else
  {
    index          = scene.model.currentAnimationIndex;
    float duration = scene.model.currentAnimationDuration;
    seconds        = duration > 0 ? fmodf(seconds, duration) : 0;
  }
  nameLabel.stringValue = path.lastPathComponent;
  nameLabel.toolTip     = path;
  window.title   = [@"Alloy3D GLB Checker   —   " stringByAppendingString:path.lastPathComponent];
  welcome.hidden = YES;
  reload.enabled = YES;
  [self showGeometry];
  [clips removeAllItems];
  for (NSUInteger i = 0; i < scene.model.animationCount; ++i)
    [clips
        addItemWithTitle:[NSString
                             stringWithFormat:@"%lu  %@", i, [scene.model animationNameAtIndex:i]]];
  if (!clips.numberOfItems)
    [clips addItemWithTitle:@"クリップなし"];
  [clips selectItemAtIndex:index];
  clips.enabled = scene.model.animationCount > 0;
  [self updatePlayback];
  perf.stringValue = @"計測中…";
  cpuTotal         = 0;
  frames           = 0;
  sample = last = Clock::now();
  stage.paused  = NO;
  [stage draw];
}
- (void)updatePlayback
{
  float duration   = scene.model.currentAnimationDuration;
  timeline.enabled = play.enabled = duration > 0;
  if (!play.enabled)
    playing = false;
  play.title          = playing ? @"一時停止" : @"再生";
  timeline.maxValue   = std::max(.00001f, duration);
  timeline.floatValue = seconds;
  timing.stringValue  = [NSString stringWithFormat:@"%.3f  /  %.3f s", seconds, duration];
}
- (void)selectClip:(id)sender
{
  [scene.model setAnimationIndex:clips.indexOfSelectedItem];
  seconds = 0;
  [scene.model setAnimationTime:0];
  [self updatePlayback];
  [self fit:nil];
}
- (void)play:(id)sender
{
  playing = !playing;
  [self updatePlayback];
}
- (void)scrub:(id)sender
{
  playing = false;
  seconds =
      std::min(timeline.floatValue, std::nextafter(scene.model.currentAnimationDuration, 0.f));
  [scene.model setAnimationTime:seconds];
  [self updatePlayback];
}
- (void)fit:(id)sender
{
  if (scene.model && scene.fit())
    [self showGeometry];
}
- (void)viewpoint:(id)sender
{
  scene.viewpoint(views.indexOfSelectedItem);
}
- (void)settings:(id)sender
{
  if (auto error = scene.setMode(Mode(modes.indexOfSelectedItem)))
  {
    [modes selectItemAtIndex:scene.mode];
    [self error:error];
  }
  scene.ortho      = ortho.state;
  scene.box        = box.state;
  scene.grid       = grid.state;
  scene.shadows    = shadow.state;
  scene.normalMap  = normalMap.state;
  scene.detail     = detail.state;
  scene.light      = light.floatValue;
  scene.background = backgrounds.indexOfSelectedItem == 0   ? MTLClearColorMake(.032, .043, .062, 1)
                     : backgrounds.indexOfSelectedItem == 1 ? MTLClearColorMake(.85, .85, .85, 1)
                                                            : MTLClearColorMake(0, 0, 0, 1);
}
- (void)applicationDidFinishLaunching:(NSNotification *)note
{
  auto menu    = [NSMenu new];
  auto item    = [menu addItemWithTitle:@"" action:nil keyEquivalent:@""];
  item.submenu = [NSMenu new];
  [item.submenu addItemWithTitle:@"GLB Checker を終了"
                          action:@selector(terminate:)
                   keyEquivalent:@"q"];
  NSApp.mainMenu        = menu;
  window                = [[NSWindow alloc]
      initWithContentRect:NSMakeRect(0, 0, 1190, 782)
                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                          NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable
                  backing:NSBackingStoreBuffered
                    defer:NO];
  window.contentMinSize = NSMakeSize(780, 752);
  window.title          = @"Alloy3D GLB Checker";
  window.appearance     = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
  [window center];
  auto root   = window.contentView;
  auto size   = root.bounds.size;
  auto device = MTLCreateSystemDefaultDevice();
  if (!device)
  {
    fprintf(stderr, "Metal device unavailable\n");
    [NSApp terminate:nil];
    return;
  }
  stage        = [[Stage alloc] initWithFrame:NSMakeRect(0, 0, size.width - Panel, size.height)
                                       device:device];
  stage.paused = YES;
  stage.scene  = &scene;
  stage.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  [root addSubview:stage];
  [stage registerForDraggedTypes:@[ NSPasteboardTypeFileURL ]];
  __weak Checker *owner = self;
  stage.openFile        = ^(NSString *file) {
    [owner load:file reload:NO];
  };
  welcome = [NSTextField labelWithString:@"GLB をここにドロップ\nまたは ⌘O でファイルを開く"];
  welcome.alignment        = NSTextAlignmentCenter;
  welcome.font             = [NSFont systemFontOfSize:19 weight:NSFontWeightMedium];
  welcome.frame            = NSMakeRect(0, size.height / 2 - 32, size.width - Panel, 64);
  welcome.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin | NSViewMaxYMargin;
  [stage addSubview:welcome];
  [self buildInspector];
  [window makeKeyAndOrderFront:nil];
  [NSApp activate];
  if (auto error = scene.initialize(stage))
  {
    auto alert        = [NSAlert new];
    alert.messageText = error;
    [alert runModal];
    [NSApp terminate:nil];
    return;
  }
  slots                     = dispatch_semaphore_create(3);
  stage.delegate            = self;
  NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
  if (args.count >= 2 && ![args[1] hasPrefix:@"-"])
    [self load:[NSURL fileURLWithPath:args[1]].path reload:NO];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app
{
  return YES;
}
- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size
{
}
- (void)drawInMTKView:(MTKView *)view
{
  if (!scene.model)
    return;
  auto pass     = view.currentRenderPassDescriptor;
  auto drawable = view.currentDrawable;
  if (!pass || !drawable)
    return;
  dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
  auto  now = Clock::now();
  float dt  = std::min(.1, elapsed(last) / 1000);
  last      = now;
  if (playing)
  {
    seconds = fmodf(seconds + dt, scene.model.currentAnimationDuration);
    [scene.model setAnimationTime:seconds];
  }
  auto commands = scene.encode(pass);
  if (!commands)
  {
    dispatch_semaphore_signal(slots);
    view.paused = YES;
    [self error:@"Metal の描画コマンドを作成できません。"];
    return;
  }
  cpuTotal += elapsed(now);
  [commands addCompletedHandler:^(id<MTLCommandBuffer> cb) {
    self->gpu.store((cb.GPUEndTime - cb.GPUStartTime) * 1000);
    dispatch_semaphore_signal(self->slots);
    if (cb.error)
      dispatch_async(dispatch_get_main_queue(), ^{
        if (!view.paused)
          [self error:cb.error.localizedDescription];
        view.paused = YES;
      });
  }];
  [commands presentDrawable:drawable];
  [commands commit];
  if (playing && frames % 4 == 0)
    [self updatePlayback];
  ++frames;
  double ms = elapsed(sample);
  if (ms >= 400)
  {
    auto s           = scene.info;
    auto pixels      = view.drawableSize;
    perf.stringValue = [NSString
        stringWithFormat:@"%.1f FPS   %.2f ms/f   %.0f×%.0f\nCPU %.3f ms   GPU %.3f ms\nDraw %lu + "
                         @"影 %lu   Load %.1f ms\nBuffer %.2f   Tex %.2f MiB",
                         1000 * frames / ms,
                         ms / frames,
                         pixels.width,
                         pixels.height,
                         cpuTotal / frames,
                         gpu.load(),
                         scene.draw.modelDrawCallCount,
                         scene.draw.shadowDrawCallCount,
                         [s[@"load_ms"] doubleValue],
                         [s[@"buffer_bytes"] doubleValue] / 1048576,
                         [s[@"texture_bytes"] doubleValue] / 1048576];
    cpuTotal         = 0;
    frames           = 0;
    sample           = now;
  }
}
@end

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
    if (argc > 1 && [args[1] hasPrefix:@"--"])
      return check(args);
    auto app      = NSApplication.sharedApplication;
    auto delegate = [Checker new];
    app.delegate  = delegate;
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    [app run];
    return 0;
  }
}
