#include "frame_profile.h"
#include <cstdio>
#include <stdexcept>

using namespace alloy3d::internal;

int main(int argc, char **argv)
{
  if (argc != 2)
    return 2;
  FrameProfiler profile(argv[1]);
  FrameProfile  r;
  r.rendered = r.completed = true;
  r.preferredFPS           = 120;
  r.screenMaxFPS           = 60;
  // Both callback orders, shuffled frame completion, a skip, and a missing callback.
  profile.presented(3, 100000.03125);
  profile.submitted(2, 12, 13);
  profile.submitted(3, 21, 25);
  for (unsigned n : {2, 1, 5, 4, 3})
  {
    r.frame       = n;
    r.begin       = 10 * (n - 1);
    r.driverBegin = r.driverEnd = r.gpuBegin = r.gpuEnd = 0;
    if (n == 1)
    {
      r.gpuBegin = 5;
      r.gpuEnd   = 16;
    }
    if (n == 2)
    {
      r.driverBegin = 14;
      r.driverEnd   = 17;
      r.gpuBegin    = 18;
      r.gpuEnd      = 24;
    }
    if (n == 3)
    {
      r.driverBegin = 22;
      r.driverEnd   = 26;
      r.gpuBegin    = 23; // Overlaps the previous GPU work, driver and commit.
      r.gpuEnd      = 27;
    }
    if (n == 5)
    {
      r.gpuBegin = 46;
      r.gpuEnd   = 48;
    }
    if (n == 4)
      r.windowVisible.reset();
    else
      r.windowVisible = n != 2;
    profile.complete(r);
  }
  profile.presented(1, 100000);
  profile.submitted(1, 2, 3);
  profile.presented(2, 0);
  profile.presented(5, 100000.0625);
  profile.presented(6, 100000.1); // Still waiting for GPU completion.
  profile.write();
  std::ifstream csv(argv[1]);
  std::string   line;
  if (!std::getline(csv, line) ||
      line.find("gpu_ms,driver_ms,color_draws,shadow_draws,rendered,completed,commit_call_ms,"
                "commit_to_driver_ms,commit_to_gpu_ms,post_commit_gap_ms,after_scheduling_ms,"
                "frame_to_gpu_end_ms,gpu_interval_ms,") == std::string::npos ||
      !line.ends_with(
          "preferred_fps,screen_max_fps,presented_ms,present_interval_ms,window_visible"))
    throw std::runtime_error("CSV header");
  int n = 0;
  for (auto suffix : {",11,,0,0,1,1,1,,2,,,,,120,60,100000000,,1",
                      ",6,3,0,0,1,1,1,1,5,2,1,14,8,120,60,0,,0",
                      ",4,4,0,0,1,1,4,0,0,0,0,7,3,120,60,100000031.25,31.25,1",
                      ",,,0,0,1,1,,,,,,,,120,60,,,",
                      ",2,,0,0,1,1,,,,,,8,,120,60,100000062.5,,1"})
    if (!std::getline(csv, line) || !line.starts_with(std::to_string(++n) + ",") ||
        !line.ends_with(suffix))
      throw std::runtime_error("invalid frame order or timing: " + line);
  if (std::getline(csv, line))
    throw std::runtime_error("partial GPU frame reported");
  std::remove(argv[1]);
}
