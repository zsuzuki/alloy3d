#import "renderer.h"
#include <alloy3d/alloy3d.h>
#include <array>
#include <cstring>
#include <limits>
#include <stdexcept>
#include <vector>

using namespace alloy3d;

static void Check(bool ok, const char *why)
{
  if (!ok)
    throw std::runtime_error(why);
}

static void SamePose(const Model &a, const Model &b)
{
  Check(a.RigCount() && a.RigCount() == b.RigCount(), "missing nodes");
  for (size_t i = 0; i < a.RigCount(); ++i)
  {
    simd_float4x4 x, y;
    Check(a.RigTransform(i, x) && b.RigTransform(i, y) && !std::memcmp(&x, &y, sizeof(x)),
          "world pose differs");
  }
  Bounds3D x, y;
  Check(a.GetBounds(x) && b.GetBounds(y) && simd_equal(x.min, y.min) && simd_equal(x.max, y.max),
        "skin bounds differ");
}

class PoseTest final : public ApplicationLoop
{
public:
  char **files;
  bool   passed = false;
  void   Update(ApplicationContext &) override {}
  void   Start(ApplicationContext &ctx) override
  {
    JobSystem jobs;
    auto      single = ctx.LoadModel(files[1]);
    Check(single && single->IsLoaded(), "missing single rig");
    std::array<ApplicationContext::ModelPtr, 13> actors;
    std::array<ModelPoseUpdate, 13>              updates;
    for (size_t i = 0; i < actors.size(); ++i)
    {
      actors[i] = ctx.CreateModelInstance(single);
      Check(!!actors[i], "failed to create independent instance");
      updates[i] = {actors[i].get(), float(i) * .17f};
    }
    Check(UpdateModelPoses(jobs, {}) == 0, "empty update");
    for (auto bad : {ModelPoseUpdate{nullptr, .2f},
                     ModelPoseUpdate{actors[0].get(), .5f},
                     ModelPoseUpdate{actors.back().get(), std::numeric_limits<float>::infinity()}})
    {
      auto invalid   = updates;
      invalid.back() = bad;
      Check(UpdateModelPoses(jobs, invalid) == 0, "invalid update accepted");
      for (auto &a : actors)
        SamePose(*a, *single);
    }
    for (size_t n : {1, 11, 12, 13})
    {
      Check(UpdateModelPoses(jobs, std::span(updates).first(n)) == (n < 12 ? 1 : 4),
            "wrong batch size");
      for (size_t i = 0; i < n; ++i)
      {
        single->SetAnimationTime(updates[i].seconds);
        SamePose(*actors[i], *single);
        updates[i].seconds += .31f;
      }
    }

    for (int arg = 1; arg <= 3; ++arg)
    {
      auto asset = ctx.LoadModel(files[arg]);
      Check(asset && asset->IsLoaded() && asset->AnimationCount() == 2, "missing test asset");
      auto copy = ctx.CreateModelInstance(asset);
      Check(!!copy, "missing shared asset");
      for (int i = 0; i < 48; ++i)
      {
        for (auto &m : {asset, copy})
        {
          m->SetAnimationBlend(0, .25f, 1, .37f, .42f);
          m->SetAnimation(size_t(i % 2));
        }
        float seconds = (i - 1) * .17f;
        asset->SetAnimationTime(seconds);
        Check(copy->UpdatePose(jobs, seconds) == (arg == 2 ? 4 : 1),
              "unsafe or unexpected partition");
        SamePose(*asset, *copy);
        Check(copy->UpdatePose(jobs, NAN) == 0, "invalid time accepted");
        SamePose(*asset, *copy);
        RigPoseOverride correction{0, matrix_identity_float4x4};
        Check(copy->ApplyRigPoseOverrides({&correction, 1}), "override failed");
        Check(copy->ApplyRigPoseOverrides({}), "override reset failed");
        SamePose(*asset, *copy);
      }
    }
    passed = true;
  }
};

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    if (argc != 4)
      return 2;
    auto device = MTLCreateSystemDefaultDevice();
    if (!device)
      return 77;
    auto view   = [[MTKView alloc] initWithFrame:NSMakeRect(0, 0, 64, 64) device:device];
    view.paused = YES;
    view.depthStencilPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    auto     renderer            = [[Renderer alloc] initWithMetalKitView:view];
    PoseTest test;
    test.files = argv;
    [renderer setApplicationLoop:&test];
    [renderer startApplicationLoop];
    [renderer release];
    [view release];
    [device release];
    return test.passed ? 0 : 1;
  }
}
