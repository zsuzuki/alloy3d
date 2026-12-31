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
- (BOOL)acceptsFirstResponder
{
  return YES;
}
- (void)mouseDown:(NSEvent *)event
{
  [self.window makeFirstResponder:self];
}
- (void)keyDown:(NSEvent *)event
{
  if (_scene->firstPerson && !(event.modifierFlags & NSEventModifierFlagCommand))
  {
    auto              key     = event.charactersIgnoringModifiers.lowercaseString;
    const auto        yaw     = _scene->yaw;
    const simd_float3 forward = {-sinf(yaw), 0, -cosf(yaw)}, right = {cosf(yaw), 0, -sinf(yaw)},
                      up   = {0, 1, 0};
    float             step = event.modifierFlags & NSEventModifierFlagShift ? .5f : .1f;
    if ([key isEqual:@"w"])
      _scene->eye += forward * step;
    else if ([key isEqual:@"s"])
      _scene->eye -= forward * step;
    else if ([key isEqual:@"a"])
      _scene->eye -= right * step;
    else if ([key isEqual:@"d"])
      _scene->eye += right * step;
    else if ([key isEqual:@"q"])
      _scene->eye -= up * step;
    else if ([key isEqual:@"e"])
      _scene->eye += up * step;
    else
      [super keyDown:event];
    return;
  }
  [super keyDown:event];
}
- (void)mouseDragged:(NSEvent *)event
{
  if (!_scene->firstPerson && (event.modifierFlags & NSEventModifierFlagShift))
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
  if (_scene->firstPerson)
    return;
  auto s = self.bounds.size;
  _scene->pan += simd_make_float2(-event.deltaX, event.deltaY) *
                 float(2.14 / (std::min(s.width, s.height) * _scene->zoom));
}
- (void)scrollWheel:(NSEvent *)event
{
  if (_scene->firstPerson)
    return;
  float speed = event.hasPreciseScrollingDeltas ? .004f : .08f;
  _scene->zoom =
      std::clamp(_scene->zoom * expf(std::clamp(float(speed * event.scrollingDeltaY), -.25f, .25f)),
                 .1f,
                 100.f);
}
- (void)magnifyWithEvent:(NSEvent *)event
{
  if (_scene->firstPerson)
    return;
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
  NSSlider            *timeline, *light, *ambient;
  NSPopUpButton       *lightingMode, *cellLimit, *pointLimit, *lamps;
  NSButton            *linkEmitters, *lampOn, *allOn, *allOff, *debugLight, *walk;
  NSTextField         *lightingStats;
  NSPopUpButton       *overlapMenu;
  NSButton            *showOverlap, *xray, *allHits, *prevHit, *nextHit;
  NSTextField         *overlapInfo;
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
  auto scroll                = [[NSScrollView alloc]
      initWithFrame:NSMakeRect(stage.frame.size.width, 0, Panel, root.bounds.size.height)];
  scroll.autoresizingMask    = NSViewMinXMargin | NSViewHeightSizable;
  scroll.hasVerticalScroller = YES;
  scroll.autohidesScrollers  = YES;
  panel                      = [[Inspector alloc] initWithFrame:NSMakeRect(0, 0, Panel, 1004)];
  scroll.documentView        = panel;
  [root addSubview:scroll];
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
  shadow          = [self toggle:@"標準光の影" x:20 y:506];
  normalMap       = [self toggle:@"法線マップ" x:168 y:506];
  normalMap.state = NSControlStateValueOn;
  detail          = [self toggle:@"金属・粗さ・AO" x:20 y:532];

  linkEmitters = [self toggle:@"発光を連動" x:168 y:532];
  [self heading:@"照明" y:568];
  lightingMode = [self popup:@[ @"標準", @"GLB のみ · HDR", @"併用 · HDR", @"スタジオ · HDR" ]
                      action:@selector(settings:)
                           x:16
                           y:590
                           w:155];
  lightingMode.toolTip = @"スタジオは固定照明と環境マップで金属・粗さ・ツヤを確認できます。";
  cellLimit    = [self popup:@[
    @"全体 64 灯",
    @"区画 8 灯",
    @"区画 12 灯",
    @"区画 16 灯",
    @"区画 24 灯",
    @"区画 32 灯",
    @"広域 16 灯"
  ]
                      action:@selector(settings:)
                           x:174
                           y:590
                           w:135];
  [cellLimit selectItemAtIndex:3];
  pointLimit = [self popup:@[
    @"点光源の影なし",
    @"点光源の影 1 灯",
    @"点光源の影 2 灯",
    @"点光源の影 3 灯",
    @"点光源の影 4 灯"
  ]
                    action:@selector(settings:)
                         x:16
                         y:621
                         w:155];
  [pointLimit selectItemAtIndex:4];
  debugLight             = [self toggle:@"位置・範囲" x:180 y:624];
  auto ambientLabel      = [self label:@"環境光" y:658 height:22];
  ambientLabel.frameSize = NSMakeSize(70, 22);
  ambient                = [NSSlider sliderWithValue:scene.ambient
                                            minValue:0
                                            maxValue:1
                                              target:self
                                              action:@selector(settings:)];
  ambient.frame          = NSMakeRect(94, 654, 210, 26);
  [panel addSubview:ambient];
  lamps            = [self popup:@[ @"光源なし" ] action:@selector(selectLamp:) x:16 y:683 w:218];
  lampOn           = [self toggle:@"点灯" x:240 y:686];
  lampOn.frameSize = NSMakeSize(68, 22);
  lampOn.action    = @selector(switchLamp:);
  allOn            = [self button:@"全点灯" action:@selector(switchLamp:) x:16 y:714 w:86];
  allOff           = [self button:@"全消灯" action:@selector(switchLamp:) x:103 y:714 w:86];
  walk             = [self toggle:@"一人称" x:201 y:718];
  walk.enabled     = NO;
  walk.frameSize   = NSMakeSize(107, 22);
  debugLight.frameSize = NSMakeSize(128, 22);
  lightingStats        = [self label:@"—" y:751 height:42];
  [self selectLamp:nil];
  [self heading:@"アニメーション" y:806];
  clips          = [self popup:@[ @"クリップなし" ] action:@selector(selectClip:) x:16 y:827 w:292];
  clips.enabled  = NO;
  timeline       = [NSSlider sliderWithValue:0
                                    minValue:0
                                    maxValue:1
                                      target:self
                                      action:@selector(scrub:)];
  timeline.frame = NSMakeRect(18, 861, 288, 23);
  timeline.enabled = NO;
  [panel addSubview:timeline];
  play         = [self button:@"再生" action:@selector(play:) x:16 y:890 w:102];
  play.enabled = NO;
  timing       = [self label:@"—" y:895 height:23];
  timing.frame = NSMakeRect(130, 896, 174, 22);
  auto help =
      [self label:@"ドラッグで回転  ·  右ドラッグで移動\nズームはスクロールかピンチ\n一人称は WASD "
                  @"で移動、Q / E で上下"
                y:935
           height:60];
  help.font    = [NSFont systemFontOfSize:12];
  help.textColor = NSColor.secondaryLabelColor;
  [self buildOverlapControls];
}
- (void)buildOverlapControls
{
  // Insert a compact row below the existing warning label, leaving the
  // camera, lighting and animation sections together in the scroll view.
  constexpr CGFloat extra = 88;
  panel.frameSize         = NSMakeSize(Panel, panel.frame.size.height + extra);
  for (NSView *v in panel.subviews)
    if (v.frame.origin.y >= 232)
      v.frame = NSOffsetRect(v.frame, 0, extra);

  overlapMenu = [self popup:@[ @"面の重なり" ] action:@selector(focusOverlap:) x:16 y:223 w:292];
  overlapMenu.enabled   = NO;
  showOverlap           = [self toggle:@"赤く表示" x:20 y:256];
  showOverlap.frameSize = NSMakeSize(82, 22);
  showOverlap.action    = @selector(toggleOverlap:);
  xray                  = [self toggle:@"透視" x:104 y:256];
  xray.frameSize        = NSMakeSize(64, 22);
  xray.action           = @selector(toggleOverlap:);
  xray.toolTip          = @"手前の面に隠れた部分も表示します";
  allHits               = [self button:@"全ペア" action:@selector(focusOverlap:) x:164 y:252 w:70];
  prevHit               = [self button:@"‹" action:@selector(focusOverlap:) x:234 y:252 w:36];
  nextHit               = [self button:@"›" action:@selector(focusOverlap:) x:272 y:252 w:36];
  prevHit.toolTip       = @"前の三角形ペアに移動";
  nextHit.toolTip       = @"次の三角形ペアに移動";
  overlapInfo           = [self label:@"" y:284 height:20];
  overlapInfo.font      = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
  overlapInfo.textColor = NSColor.secondaryLabelColor;
  [self updateOverlap];
}
- (void)updateOverlap
{
  auto &h             = scene.highlight;
  bool  selected      = h.group >= 0;
  showOverlap.enabled = xray.enabled = allHits.enabled = prevHit.enabled = nextHit.enabled =
      selected;
  showOverlap.state = h.visible;
  xray.state        = h.xray;
  if (!selected)
  {
    [overlapMenu selectItemAtIndex:0];
    auto &r = scene.overlaps;
    overlapInfo.stringValue =
        scene.model ? [NSString stringWithFormat:@"%zu 三角形を検査  ·  対象外 %zu プリミティブ",
                                                 r.triangles,
                                                 r.skipped]
                    : @"";
    overlapInfo.toolTip = @"不透明な剛体メッシュを読み込み時の姿勢で検査します";
    return;
  }
  const auto &g   = scene.overlaps.groups[h.group];
  auto       &hit = g.hits[h.hit < 0 ? 0 : h.hit];
  overlapInfo.stringValue =
      h.hit < 0 ? [NSString stringWithFormat:@"%zu ペア  ·  色差等 %zu  ·  %.4g m²",
                                             g.hits.size(),
                                             g.contrastPairs,
                                             g.area]
                : [NSString stringWithFormat:@"%ld / %zu  ·  %.3g mm  ·  %.4g m²",
                                             h.hit + 1,
                                             g.hits.size(),
                                             hit.gap * 1000,
                                             hit.area];
  auto p              = hit.point;
  overlapInfo.toolTip = [NSString
      stringWithFormat:@"%@\nノード #%zu / #%zu  ·  三角形 %zu / %zu\nXYZ  %.5g, %.5g, %.5g",
                       g.label(scene.model),
                       g.nodes[0],
                       g.nodes[1],
                       hit.triangles[0],
                       hit.triangles[1],
                       p.x,
                       p.y,
                       p.z];
}
- (void)clearOverlap
{
  scene.highlight.vertices = nil;
  scene.highlight.visible  = false;
  scene.highlight.group = scene.highlight.hit = -1;
  [self updateOverlap];
}
- (void)toggleOverlap:(id)sender
{
  scene.highlight.visible = showOverlap.state;
  scene.highlight.xray    = xray.state;
}
- (void)focusOverlap:(id)sender
{
  NSInteger index = overlapMenu.indexOfSelectedItem - 1;
  if (index < 0)
  {
    [self clearOverlap];
    return;
  }
  auto     &r = scene.overlaps;
  NSInteger n = r.groups[index].hits.size(), hit = -1, old = scene.highlight.hit;
  if (sender == nextHit)
    hit = (old + 1) % n;
  if (sender == prevHit)
    hit = old <= 0 ? n - 1 : old - 1;
  if (auto error = scene.focusOverlap(index, hit))
  {
    [overlapMenu selectItemAtIndex:scene.highlight.group + 1];
    [self error:error];
    return;
  }
  // The clipped polygons belong to the inspected pose, not a playing animation.
  playing = false;
  if (scene.model.animationCount)
  {
    [clips selectItemAtIndex:r.clip];
    [scene.model setAnimationIndex:r.clip];
    seconds = r.time;
    [scene.model setAnimationTime:seconds];
    [scene.model getBounds:&scene.bounds];
    [self updatePlayback];
    [self showGeometry];
  }
  walk.state        = NSControlStateValueOff;
  scene.firstPerson = false;
  ortho.enabled     = YES;
  [views selectItemAtIndex:5];
  [self updateOverlap];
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
  auto index   = again ? scene.model.currentAnimationIndex : 0;
  scene.nearMM = 2;
  auto error   = scene.load(path, index, again ? seconds : 0, again);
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
  [overlapMenu removeAllItems];
  auto &r             = scene.overlaps;
  overlapMenu.enabled = !r.groups.empty();
  [overlapMenu addItemWithTitle:r.groups.empty()
                                    ? (r.truncated() ? @"面の重なり検査が未完了"
                                       : r.triangles ? @"面の重なり候補なし"
                                                     : @"検査対象の面なし")
                                    : [NSString stringWithFormat:@"重複・近接面を選んで拡大  ·  %zu 組",
                                                                 r.groups.size()]];
  for (size_t i = 0; i < r.groups.size(); i++)
  {
    auto &g = r.groups[i];
    [overlapMenu addItemWithTitle:[NSString stringWithFormat:@"%zu  %@%@%@",
                                                             i,
                                                             i >= r.exactGroups ? @"近接 " : @"",
                                                             g.contrastPairs ? @"●  " : @"",
                                                             g.label(scene.model)]];
    overlapMenu.lastItem.toolTip = [NSString stringWithFormat:@"%@  ·  %zu ペア  ·  %.4g m²",
                                                              g.label(scene.model),
                                                              g.hits.size(),
                                                              g.area];
  }
  overlapMenu.toolTip =
      @"● は材質または頂点カラーの差あり。選択すると検査時の姿勢に戻り、一時停止します";
  [self updateOverlap];
  [lamps removeAllItems];
  auto lights = [scene.model lights];
  for (size_t i = 0; i < lights.size(); ++i)
    [lamps addItemWithTitle:[NSString stringWithFormat:@"%zu  %@", i, @(lights[i].name.c_str())]];
  if (lights.empty())
    [lamps addItemWithTitle:@"光源なし"];
  [lamps selectItemAtIndex:0];
  [self selectLamp:nil];
  walk.enabled = YES;
  if (!again)
  {
    walk.state        = NSControlStateValueOff;
    scene.firstPerson = false;
    ortho.enabled     = YES;
  }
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
  if (playing)
    [self clearOverlap];
  [self updatePlayback];
}
- (void)scrub:(id)sender
{
  [self clearOverlap];
  playing = false;
  seconds =
      std::min(timeline.floatValue, std::nextafter(scene.model.currentAnimationDuration, 0.f));
  [scene.model setAnimationTime:seconds];
  [self updatePlayback];
}
- (void)fit:(id)sender
{
  [self clearOverlap];
  walk.state        = NSControlStateValueOff;
  scene.firstPerson = false;
  ortho.enabled     = YES;
  if (scene.model && scene.fit())
    [self showGeometry];
}
- (void)viewpoint:(id)sender
{
  scene.viewpoint(views.indexOfSelectedItem);
}
- (void)selectLamp:(id)sender
{
  const bool hasLights = scene.model && ![scene.model lights].empty();
  cellLimit.enabled    = scene.glbLights();
  pointLimit.enabled   = scene.lighting.gridEnabled;
  lamps.enabled = debugLight.enabled = hasLights;
  lampOn.enabled = allOn.enabled = allOff.enabled = hasLights && scene.glbLights();
  linkEmitters.enabled = scene.model && ![scene.model lightSwitches].empty();
  lampOn.state         = hasLights && [scene.model lightMultipliers][lamps.indexOfSelectedItem] > 0;
  scene.debugLight     = hasLights && debugLight.state ? lamps.indexOfSelectedItem : -1;
}
- (void)switchLamp:(id)sender
{
  for (size_t i = 0; i < [scene.model lights].size(); ++i)
    if (sender != lampOn || i == lamps.indexOfSelectedItem)
      [scene.model
          setLightMultiplier:sender == allOn || (sender == lampOn && lampOn.state) ? 1.f : 0.f
                     atIndex:i];
  if (linkEmitters.state)
    [self syncEmitters];
  [self selectLamp:nil];
}
- (void)syncEmitters
{
  if (!scene.model)
    return;
  auto links = [scene.model lightSwitches];
  for (size_t i = 0; i < links.size(); ++i)
  {
    if (!links[i].resolved)
      continue;
    auto index = links[i].lightIndex;
    auto value = [scene.model lightMultipliers][index];
    // Unlinking restores the authored emission while preserving the current lamp state.
    [scene.model setLightSwitch:i enabled:!linkEmitters.state || value > 0];
    [scene.model setLightMultiplier:value atIndex:index];
  }
}
- (void)settings:(id)sender
{
  if (sender == linkEmitters)
    [self syncEmitters];
  if (sender == lightingMode)
  {
    const auto preset = Lighting(lightingMode.indexOfSelectedItem);
    const bool hdr    = preset != Lighting::Standard;
    const bool studio = preset == Lighting::Studio;
    if (hdr != scene.hdr || studio != scene.studio())
    {
      Scene next{};
      next.hdr    = hdr;
      next.preset = preset;
      if (auto error = next.initialize(stage))
      {
        [lightingMode selectItemAtIndex:NSInteger(scene.preset)];
        [self error:error];
        return;
      }
      // Finish reads of model pages before switching command queues.
      for (int i = 0; i < 3; ++i)
        dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
      scene.draw     = next.draw;
      scene.queue    = next.queue;
      scene.post     = std::move(next.post);
      scene.postPage = 0;
      scene.hdr      = hdr;
      scene.diagnostic.reset();
      for (int i = 0; i < 3; ++i)
        dispatch_semaphore_signal(slots);
    }
    scene.preset       = preset;
    ambient.floatValue = scene.standardLight() && !studio ? .32f : 0.f;
    ambient.enabled = detail.enabled = !studio;
    detail.state                     = scene.materialDetail();
    light.floatValue                 = studio ? Scene::defaultLight : scene.light;
  }
  constexpr unsigned limits[] = {0, 8, 12, 16, 24, 32, 16};
  const auto         index    = cellLimit.indexOfSelectedItem;
  const auto         limit    = limits[index];
  scene.lighting              = {};
  if (scene.glbLights() && limit)
  {
    scene.lighting =
        index == 6 ? alloy3d::ModelLighting3D::OpenWorld() : alloy3d::ModelLighting3D::Game();
    scene.lighting.lightsPerCell    = limit;
    scene.lighting.pointShadowCount = pointLimit.indexOfSelectedItem;
  }
  shadow.enabled                 = scene.standardLight();
  light.enabled                  = scene.standardLight() && !scene.studio();
  scene.ambient                  = ambient.floatValue;
  [self selectLamp:nil];
  if (sender == walk)
  {
    scene.firstPerson = walk.state;
    if (scene.firstPerson)
    {
      scene.enterRoom(lamps.indexOfSelectedItem);
      [window makeFirstResponder:stage];
    }
  }
  ortho.enabled = !scene.firstPerson;
  if (auto error = scene.setMode(Mode(modes.indexOfSelectedItem)))
  {
    [modes selectItemAtIndex:scene.mode];
    [self error:error];
  }
  scene.ortho      = ortho.state;
  scene.box        = box.state;
  scene.grid       = grid.state;
  scene.shadows    = shadow.enabled && shadow.state;
  scene.normalMap  = normalMap.state;
  if (!scene.studio())
  {
    scene.detail = detail.state;
    scene.light  = light.floatValue;
  }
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
    auto lights               = [scene.draw lightStats];
    lightingStats.stringValue = [NSString
        stringWithFormat:@"点灯 %zu   選択 %zu   区画内最大 %zu\n点光源の影 %zu 灯   更新 %zu 面",
                         lights.enabled,
                         lights.used,
                         lights.maxLightsInCell,
                         lights.shadowedLights,
                         lights.updatedShadowFaces];
    lightingStats.toolTip =
        [NSString stringWithFormat:@"距離で除外 %zu 灯・%zu 配置、フェード中 %zu 灯",
                                   lights.distanceCulledLights,
                                   lights.distanceCulledCasters,
                                   lights.fadingLights];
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
