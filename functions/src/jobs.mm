#include <alloy3d/jobs.h>
#include <alloy3d/model.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <exception>
#include <functional>
#include <dispatch/dispatch.h>
#include <vector>

namespace alloy3d
{

std::size_t JobSystem::Run(std::size_t count, void *context, Task task)
{
  if (!count)
    return 0;
  if (count == 1 || busy_.test_and_set(std::memory_order_acquire))
  {
    for (std::size_t i = 0; i < count; ++i)
      task(context, i);
    return 1;
  }
  struct Reset
  {
    std::atomic_flag &busy;
    ~Reset() { busy.clear(std::memory_order_release); }
  } reset{busy_};

  // GCD may run several partitions on one thread. No callback may unwind
  // through libdispatch; propagate errors only after all partitions finish.
  struct Batch
  {
    Task                                        task;
    void                                       *context;
    std::size_t                                 count, width;
    std::array<std::exception_ptr, Concurrency> errors{};
  } batch{task, context, count, std::min(count, Concurrency)};

  dispatch_apply_f(batch.width,
                   DISPATCH_APPLY_AUTO,
                   &batch,
                   [](void *arg, std::size_t i)
                   {
                     auto      &b     = *static_cast<Batch *>(arg);
                     const auto chunk = b.count / b.width;
                     const auto extra = b.count % b.width;
                     const auto first = i * chunk + std::min(i, extra);
                     const auto end   = first + chunk + (i < extra);
                     @autoreleasepool
                     {
                       try
                       {
                         for (auto index = first; index < end; ++index)
                           b.task(b.context, index);
                       }
                       catch (...)
                       {
                         b.errors[i] = std::current_exception();
                       }
                     }
                   });
  for (const auto &error : batch.errors)
    if (error)
      std::rethrow_exception(error);
  return batch.width;
}

std::size_t UpdateModelPoses(JobSystem &jobs, std::span<const ModelPoseUpdate> poses)
{
  if (poses.empty())
    return 0;
  for (const auto &p : poses)
    if (!p.model || !std::isfinite(p.seconds) || !p.model->IsLoaded())
      return 0;
  // A repeated instance would race on both the pose and the skinning buffers.
  // Keep the scratch capacity for subsequent frames, but retain no models.
  thread_local std::vector<Model *> seen;
  seen.clear();
  seen.reserve(poses.size());
  for (const auto &p : poses)
    seen.push_back(p.model);
  std::sort(seen.begin(), seen.end(), std::less<Model *>{});
  if (std::adjacent_find(seen.begin(), seen.end()) != seen.end())
    return 0;

  auto update = [&](std::size_t index)
  {
    const auto &p = poses[index];
    p.model->SetAnimationTime(p.seconds);
  };
  if (poses.size() >= ParallelPoseThreshold)
    return jobs.ParallelFor(poses.size(), update);
  for (std::size_t i = 0; i < poses.size(); ++i)
    update(i);
  return 1;
}

} // namespace alloy3d
