#pragma once
#include "shader_def.h"
#include <alloy3d/metal/vertex_buffer.h>
#include <alloy3d/visibility.h>
#include <alloy3d/lod.h>
#include <algorithm>
#include <cstdint>
#include <vector>

namespace alloy3d::metal
{
// Internal benchmark path. A single dispatch per stage covers all selected
// parts. There is no CPU-side per-instance frustum pass or count readback.
class InstanceCulling
{
  using Args = MTLDrawIndexedPrimitivesIndirectArguments;
  static_assert(sizeof(Args) == 5 * sizeof(uint32_t));
  static_assert(sizeof(InstanceCullJob) == 64);
  static constexpr size_t blockSize = 128;
  struct Page
  {
    VertexBuffer<InstanceCullJob> jobs;
    VertexBuffer<uint32_t>        owners;
    VertexBuffer<simd_uint2>      masks;
    size_t                        count = 0;
    CameraData                    camera;
  } pages_[3];
  id<MTLComputePipelineState>  kernels_[3]{};
  std::vector<InstanceCullJob> jobs_;
  size_t                       blocks_ = 0, candidates_ = 0;

public:
  InstanceCulling()                                   = default;
  InstanceCulling(const InstanceCulling &)            = delete;
  InstanceCulling &operator=(const InstanceCulling &) = delete;
  ~InstanceCulling()
  {
    for (auto pipeline : kernels_)
      [pipeline release];
  }

  bool initialize(id<MTLDevice> device, id<MTLLibrary> library)
  {
    NSString *names[] = {@"instanceCullMasks", @"instanceCullScan", @"instanceCullScatter"};
    for (unsigned i = 0; i < 3; ++i)
    {
      auto fn = [[library newFunctionWithName:names[i]] autorelease];
      if (!fn)
        return false;
      kernels_[i] = [device newComputePipelineStateWithFunction:fn error:nil];
      if (kernels_[i].threadExecutionWidth != 32 ||
          kernels_[i].maxTotalThreadsPerThreadgroup < blockSize)
        return false;
    }
    return true;
  }

  void begin()
  {
    jobs_.clear();
    blocks_ = candidates_ = 0;
  }

  bool add(Bounds3D bounds, size_t first, size_t count, size_t indices, size_t limit,
           simd_float3 lod)
  {
    const size_t blocks = (count + blockSize - 1) / blockSize;
    if (candidates_ + count > UINT32_MAX || jobs_.size() >= limit / sizeof(InstanceCullJob) ||
        blocks_ + blocks >
            std::min<size_t>((UINT32_MAX - 32) / 4, limit / (4 * sizeof(simd_uint2))))
      return false;
    jobs_.push_back({simd_make_float4(bounds.min, lod.x),
                     simd_make_float4(bounds.max, lod.y),
                     uint32_t(first),
                     uint32_t(count),
                     uint32_t(candidates_),
                     uint32_t(indices),
                     uint32_t(blocks_),
                     uint32_t(blocks),
                     lod.z});
    blocks_ += blocks;
    candidates_ += count;
    return true;
  }

  size_t output(size_t part) const { return jobs_[part].output; }

  bool encode(id<MTLCommandBuffer> commands, const CameraData &camera, size_t slot,
              id<MTLBuffer> instances, VertexBuffer<uint32_t> &ids, id<MTLBuffer> args)
  {
    if (jobs_.empty() || !instances || !args)
      return false;
    auto &page   = pages_[slot];
    auto  device = commands.device;
    auto  jobs   = page.jobs.append(device, 0, jobs_.size());
    auto  owners = page.owners.append(device, 0, blocks_);
    page.masks.append(device, 0, blocks_ * 4);
    ids.append(device, 0, candidates_);
    std::copy(jobs_.begin(), jobs_.end(), jobs);
    for (size_t i = 0; i < jobs_.size(); ++i)
      std::fill_n(owners + jobs[i].block, jobs[i].blocks, uint32_t(i));
    auto encoder = [commands computeCommandEncoder];
    if (!encoder)
      return false;
    page.count      = jobs_.size();
    page.camera     = camera;
    const auto clip = simd_mul(camera.getProjectionMatrix(), camera.getModelViewMatrix());
    encoder.label   = @"Alloy3D stable instance culling";
    [encoder setBuffer:page.jobs.buffer() offset:0 atIndex:0];
    [encoder setBuffer:page.owners.buffer() offset:0 atIndex:1];
    [encoder setBuffer:page.masks.buffer() offset:0 atIndex:2];
    [encoder setBuffer:instances offset:0 atIndex:3];
    [encoder setBytes:&clip length:sizeof(clip) atIndex:4];
    const auto        view       = camera.getModelViewMatrix();
    const simd_float2 projection = {
        std::abs(camera.getProjectionMatrix().columns[1].y),
        float(camera.getProjectionMode() == ProjectionMode::Perspective)};
    [encoder setBytes:&view length:sizeof(view) atIndex:7];
    [encoder setBytes:&projection length:sizeof(projection) atIndex:8];
    [encoder setBuffer:args offset:0 atIndex:5];
    [encoder setBuffer:ids.buffer() offset:0 atIndex:6];
    // Default serial encoder and tracked resources order the three stages and
    // the subsequent indirect draw without a CPU wait.
    for (unsigned i = 0; i < 3; ++i)
    {
      [encoder setComputePipelineState:kernels_[i]];
      [encoder dispatchThreadgroups:MTLSizeMake(i == 1 ? jobs_.size() : blocks_, 1, 1)
              threadsPerThreadgroup:MTLSizeMake(i == 1 ? 32 : blockSize, 1, 1)];
    }
    [encoder endEncoding];
    return true;
  }

  // Tests only: call after completion and before the page is recycled.
  size_t verify(size_t slot, id<MTLBuffer> instances, id<MTLBuffer> ids, id<MTLBuffer> args) const
  {
    const auto     &page = pages_[slot];
    const Frustum3D frustum(page.camera);
    const auto     *jobs    = static_cast<const InstanceCullJob *>(page.jobs.buffer().contents);
    const auto     *data    = static_cast<const ModelInstanceUniforms *>(instances.contents);
    const auto     *visible = static_cast<const uint32_t *>(ids.contents);
    const auto     *draws   = static_cast<const Args *>(args.contents);
    size_t          total   = 0;
    for (size_t i = 0; i < page.count; ++i)
    {
      const auto &job   = jobs[i];
      const auto &draw  = draws[i];
      size_t      count = 0;
      for (size_t j = job.first; j < size_t(job.first) + job.count; ++j)
      {
        const auto &model = data[j].modelView;
        if (job.threshold)
        {
          auto        center = model.columns[3].xyz;
          const float scale  = model.columns[1].y;
          center.y += job.lower.w * scale;
          const float size = ProjectedHeight3D(page.camera, center, job.upper.w * scale);
          if ((size >= std::abs(job.threshold)) != (job.threshold > 0))
            continue;
        }
        if (frustum.intersects({job.lower.xyz, job.upper.xyz}, model))
        {
          if (count >= draw.instanceCount || visible[job.output + count] != j)
            throw std::runtime_error("GPU visible IDs differ from CPU order");
          ++count;
        }
      }
      if (draw.indexCount != job.indexCount || draw.instanceCount != count || draw.indexStart ||
          draw.baseVertex || draw.baseInstance)
        throw std::runtime_error("GPU indirect arguments differ from CPU reference");
      total += count;
    }
    return total;
  }

  void release(size_t slot)
  {
    auto &page = pages_[slot];
    page.jobs.releaseUnused();
    page.owners.releaseUnused();
    page.masks.releaseUnused();
    page.count = 0;
    std::vector<InstanceCullJob>().swap(jobs_);
  }

  size_t bytes(size_t slot) const
  {
    const auto &p = pages_[slot];
    return p.jobs.bytes() + p.owners.bytes() + p.masks.bytes();
  }
};
} // namespace alloy3d::metal
