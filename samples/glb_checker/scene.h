#pragma once
#import <alloy3d/metal/draw3d.h>
#include <chrono>
#include <alloy3d/metal/post_process.h>
#include <memory>
#include "overlaps.h"

namespace checker
{
using Clock = std::chrono::steady_clock;
inline double elapsed(Clock::time_point start)
{
  return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}

enum Mode
{
  Lit,
  Base,
  Normal,
  UV,
  Wire
};
enum class Lighting : NSInteger
{
  Standard,
  GLB,
  Both,
  Studio
};

struct Highlight
{
  NSInteger                  group = -1, hit = -1;
  bool                       visible = false, xray = false;
  id<MTLBuffer>              vertices = nil;
  id<MTLRenderPipelineState> pipeline[2]{};
  id<MTLDepthStencilState>   depth = nil, through = nil;
  NSString                  *prepare(id<MTLDevice> device);
  void encode(id<MTLRenderCommandEncoder> encoder, const alloy3d::CameraData &camera,
              simd_float3 pivot, bool hdr) const;
};

struct Scene
{
  id<MTLCommandQueue>     queue;
  Draw3D                 *draw;
  MetalModel             *model;
  alloy3d::ModelShaderPtr diagnostic;
  NSString               *path;
  NSDictionary           *info;
  alloy3d::Bounds3D       bounds, framing; // Preserve camera scale and pivot on reload.
  static constexpr float  defaultLight = .65f;
  float                   yaw = .55f, pitch = .25f, zoom = 1, light = defaultLight;
  simd_float2             pan  = {};
  Mode                    mode = Lit;
  Lighting                preset = Lighting::Standard;
  bool                    hdr = false, fixedCamera = false;
  float                   ambient = .32f, exposure = 1;
  alloy3d::ModelLighting3D                     lighting;
  NSUInteger                                   postPage = 0;
  simd_float3                                  eye{}, targetPoint{};
  std::unique_ptr<alloy3d::metal::PostProcess> post;
  bool ortho = false, grid = false, box = false, shadows = false, normalMap = true, detail = false;
  bool          studio() const { return preset == Lighting::Studio; }
  bool          standardLight() const { return preset != Lighting::GLB; }
  bool          glbLights() const { return preset == Lighting::GLB || preset == Lighting::Both; }
  bool          materialDetail() const { return studio() || detail; }
  MTLClearColor background = MTLClearColorMake(.032, .043, .062, 1);

  double               nearMM = 0;
  Overlaps             overlaps;
  Highlight            highlight;
  NSString            *focusOverlap(NSInteger group, NSInteger hit = -1, bool orient = true);
  NSInteger            debugLight  = -1;
  bool                 firstPerson = false;
  void                 enterRoom(size_t lightIndex);
  void                 drawLightGuide(simd_float3 pivot);
  NSString *initialize(MTKView *view);
  NSString *setMode(Mode value);
  void      viewpoint(NSUInteger index);
  NSString *load(NSString *file, NSUInteger clip = 0, float time = 0, bool reload = false);
  bool      fit();
  id<MTLCommandBuffer> encode(MTLRenderPassDescriptor *pass, float shift = 0);
};
int check(NSArray<NSString *> *args);
} // namespace checker
