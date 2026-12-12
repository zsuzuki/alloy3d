#pragma once
#import <alloy3d/metal/draw3d.h>
#include <chrono>
#include <alloy3d/metal/post_process.h>
#include <memory>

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
struct Scene
{
  id<MTLCommandQueue>     queue;
  Draw3D                 *draw;
  MetalModel             *model;
  alloy3d::ModelShaderPtr diagnostic;
  NSString               *path;
  NSDictionary           *info;
  alloy3d::Bounds3D       bounds, framing; // Preserve camera scale and pivot on reload.
  float                   yaw = .55f, pitch = .25f, zoom = 1, light = .65f;
  simd_float2             pan  = {};
  Mode                    mode = Lit;
  bool                    standardLight = true, glbLights = false, hdr = false, fixedCamera = false;
  float                   ambient = .32f, exposure = 1;
  alloy3d::ModelLighting3D                     lighting;
  NSUInteger                                   postPage = 0;
  simd_float3                                  eye{}, targetPoint{};
  std::unique_ptr<alloy3d::metal::PostProcess> post;
  bool ortho = false, grid = false, box = false, shadows = false, normalMap = true, detail = false;
  MTLClearColor background = MTLClearColorMake(.032, .043, .062, 1);

  NSInteger            debugLight  = -1;
  bool                 firstPerson = false;
  void                 enterRoom(size_t lightIndex);
  void                 drawLightGuide(simd_float3 pivot);
  NSString *initialize(MTKView *view);
  NSString *setMode(Mode value);
  void      viewpoint(NSUInteger index);
  NSString *load(NSString *file, NSUInteger clip = 0, float time = 0, bool reload = false);
  bool      fit();
  id<MTLCommandBuffer> encode(MTLRenderPassDescriptor *pass);
};
int check(NSArray<NSString *> *args);
} // namespace checker
