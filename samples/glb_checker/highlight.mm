#include "scene.h"
#include <algorithm>

namespace checker
{
// Draw after the model in the same pass. No model changes, extra shadows, or
// lighting dependence. Cache both color formats for live HDR switching.
NSString *Highlight::prepare(id<MTLDevice> device)
{
  if (pipeline[0] && pipeline[1] && depth && through)
    return nil;
  NSError  *error  = nil;
  NSString *source = @R"metal(
#include <metal_stdlib>
using namespace metal;
struct Transform { float4x4 viewProjection; float3 pivot; };
vertex float4 overlapVertex(uint i [[vertex_id]], device const float3 *points [[buffer(0)]],
                            constant Transform &t [[buffer(1)]]) {
  return t.viewProjection * float4(points[i] - t.pivot, 1);
}
fragment half4 overlapColor() { return half4(1, .006, .018, .83); }
)metal";
  auto      lib    = [device newLibraryWithSource:source options:nil error:&error];
  if (!lib)
    return error.localizedDescription ?: @"ハイライトのシェーダーを作成できません。";
  auto descriptor                       = [MTLRenderPipelineDescriptor new];
  descriptor.vertexFunction             = [lib newFunctionWithName:@"overlapVertex"];
  descriptor.fragmentFunction           = [lib newFunctionWithName:@"overlapColor"];
  descriptor.depthAttachmentPixelFormat = descriptor.stencilAttachmentPixelFormat =
      MTLPixelFormatDepth32Float_Stencil8;
  auto color                      = descriptor.colorAttachments[0];
  color.blendingEnabled           = YES;
  color.sourceRGBBlendFactor      = MTLBlendFactorSourceAlpha;
  color.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
  color.writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
  for (int i = 0; i < 2; ++i)
  {
    color.pixelFormat = i ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm_sRGB;
    pipeline[i]       = [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (!pipeline[i])
      return error.localizedDescription ?: @"ハイライトを初期化できません。";
  }
  auto test                 = [MTLDepthStencilDescriptor new];
  test.depthCompareFunction = MTLCompareFunctionLessEqual;
  test.depthWriteEnabled    = NO;
  depth                     = [device newDepthStencilStateWithDescriptor:test];
  test.depthCompareFunction = MTLCompareFunctionAlways;
  through                   = [device newDepthStencilStateWithDescriptor:test];
  return depth && through ? nil : @"ハイライトの深度テストを作成できません。";
}

void Highlight::encode(id<MTLRenderCommandEncoder> encoder, const alloy3d::CameraData &camera,
                       simd_float3 pivot, bool hdr) const
{
  struct Transform
  {
    simd_float4x4 viewProjection;
    simd_float3   pivot;
  } transform{simd_mul(camera.getProjectionMatrix(), camera.getModelViewMatrix()), pivot};
  [encoder setRenderPipelineState:pipeline[hdr]];
  [encoder setTriangleFillMode:MTLTriangleFillModeFill];
  [encoder setCullMode:MTLCullModeNone];
  [encoder setDepthStencilState:xray ? through : depth];
  // The overlay itself is coplanar. Bias it only for this last diagnostic draw.
  [encoder setDepthBias:-8 slopeScale:-1 clamp:-.0001f];
  [encoder setVertexBuffer:vertices offset:0 atIndex:0];
  [encoder setVertexBytes:&transform length:sizeof(transform) atIndex:1];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle
              vertexStart:0
              vertexCount:vertices.length / sizeof(simd_float3)];
}

NSString *Scene::focusOverlap(NSInteger group, NSInteger hit, bool orient)
{
  if (group < 0 || size_t(group) >= overlaps.groups.size())
    return @"面の重なりのグループ番号が範囲外です。";
  const auto &hits = overlaps.groups[group].hits;
  if (hit < -1 || hit >= NSInteger(hits.size()))
    return @"グループ内の三角形ペア番号が範囲外です。";
  if (auto error = highlight.prepare(queue.device))
    return error;
  alloy3d::Bounds3D        region;
  std::vector<simd_float3> vertices;
  const size_t             first = hit < 0 ? 0 : hit, end = hit < 0 ? hits.size() : first + 1;
  for (size_t i = first; i < end; ++i)
  {
    auto &p = hits[i].polygon;
    for (auto v : p)
      region.include(v);
    for (size_t j = 2; j < p.size(); ++j)
      vertices.insert(vertices.end(), {p[0], p[j - 1], p[j]});
  }
  auto buffer = [queue.device newBufferWithBytes:vertices.data()
                                          length:vertices.size() * sizeof(simd_float3)
                                         options:MTLResourceStorageModeShared];
  if (!buffer)
    return @"ハイライト用のバッファを確保できません。";
  highlight.vertices = buffer;
  highlight.group    = group;
  highlight.hit      = hit;
  highlight.visible  = true;
  if (!fixedCamera)
  {
    framing = region;
    pan     = {};
    zoom    = .95f;
    if (orient)
    {
      auto angles = hit < 0 ? overlaps.groups[group].view : hits[first].view();
      yaw         = angles.x;
      pitch       = angles.y;
    }
  }
  return nil;
}
} // namespace checker
