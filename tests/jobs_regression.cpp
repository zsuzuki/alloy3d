#include <alloy3d/jobs.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <stdexcept>
#include <thread>

static void Check(bool ok)
{
  if (!ok)
    throw std::runtime_error("job scheduling regression");
}

int main()
{
  alloy3d::JobSystem jobs;
  Check(jobs.ParallelFor(0, [](size_t) { Check(false); }) == 0);
  for (std::size_t n = 1; n <= 65; ++n)
  {
    std::array<std::atomic<unsigned>, 65> visits{};
    Check(jobs.ParallelFor(n,
                           [&](size_t i)
                           {
                             Check(i < n);
                             ++visits[i];
                           }) == std::min(n, size_t(4)));
    for (size_t i = 0; i < n; ++i)
      Check(visits[i] == 1);
  }

  // A worker must not wait for more work on its own batch.
  std::atomic<int> hits = 0;
  jobs.ParallelFor(4,
                   [&](size_t)
                   {
                     const auto caller = std::this_thread::get_id();
                     Check(jobs.ParallelFor(5,
                                            [&](size_t)
                                            {
                                              Check(std::this_thread::get_id() == caller);
                                              ++hits;
                                            }) == 1);
                   });
  Check(hits == 20);

  for (size_t failed = 0; failed < 4; ++failed)
  {
    hits        = 0;
    bool caught = false;
    try
    {
      jobs.ParallelFor(4,
                       [&](size_t i)
                       {
                         if (i == failed)
                           throw std::logic_error("test failure");
                         ++hits;
                       });
    }
    catch (const std::logic_error &)
    {
      caught = true;
    }
    Check(caught && hits == 3);
    Check(jobs.ParallelFor(4, [](size_t) {}) == 4);
  }

  // Concurrent submitters use independent data, even when a call falls back.
  hits     = 0;
  auto run = [&]
  {
    for (int i = 0; i < 200; ++i)
      jobs.ParallelFor(17, [&](size_t) { ++hits; });
  };
  std::thread other(run);
  run();
  other.join();
  Check(hits == 6800);
}
