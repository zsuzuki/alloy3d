#pragma once
#import <alloy3d/metal/model.h>
#include <alloy3d/occlusion.h>
#include <filesystem>
#include <span>

namespace alloy3d::metal
{
void AppendWalls(std::vector<OcclusionWall3D> &walls, MetalModel *model, simd_float4x4 placement);
void PrepareOcclusionWalls(OcclusionWalls3D &walls, MetalModel *model,
                           const std::filesystem::path &path, std::span<const uint8_t> glb,
                           NSString *directory);
} // namespace alloy3d::metal
