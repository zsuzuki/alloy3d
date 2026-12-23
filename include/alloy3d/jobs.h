#pragma once

#include <atomic>
#include <cstddef>

namespace alloy3d
{

// Synchronous CPU jobs. Keep one system alive across frames. Destruction
// requires that the caller has finished submitting work.
class JobSystem final
{
public:
  static constexpr std::size_t Concurrency = 4; // maximum concurrent partitions
  JobSystem()                              = default;
  JobSystem(const JobSystem &)             = delete;
  JobSystem &operator=(const JobSystem &)  = delete;

  // fn(index) may run concurrently on different indices. The callable is
  // borrowed until return. A nested/busy call executes on its own caller.
  // Returns the number of partitions used (zero for empty input).
  template <class F> std::size_t ParallelFor(std::size_t count, F &&fn)
  {
    auto call = [&](std::size_t i) { fn(i); };
    return Run(count,
               &call,
               [](void *context, std::size_t i) { (*static_cast<decltype(call) *>(context))(i); });
  }

private:
  using Task = void (*)(void *, std::size_t);
  std::size_t Run(std::size_t count, void *context, Task task);

  std::atomic_flag busy_ = ATOMIC_FLAG_INIT;
};

} // namespace alloy3d
