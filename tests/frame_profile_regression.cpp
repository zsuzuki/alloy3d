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
  for (unsigned n : {2, 1, 5, 4, 3})
  {
    r.frame = n;
    if (n == 4)
      r.windowVisible.reset();
    else
      r.windowVisible = n != 2;
    profile.complete(r);
  }
  profile.presented(1, 100000);
  profile.presented(2, 0);
  profile.presented(5, 100000.0625);
  profile.presented(6, 100000.1); // Still waiting for GPU completion.
  profile.write();
  std::ifstream csv(argv[1]);
  std::string   line;
  if (!std::getline(csv, line) ||
      !line.ends_with(
          "preferred_fps,screen_max_fps,presented_ms,present_interval_ms,window_visible"))
    throw std::runtime_error("CSV header");
  int n = 0;
  for (auto suffix : {"120,60,100000000,,1",
                      "120,60,0,,0",
                      "120,60,100000031.25,31.25,1",
                      "120,60,,,",
                      "120,60,100000062.5,,1"})
    if (!std::getline(csv, line) || !line.starts_with(std::to_string(++n) + ",") ||
        !line.ends_with(suffix))
      throw std::runtime_error("invalid frame order or timing: " + line);
  if (std::getline(csv, line))
    throw std::runtime_error("partial GPU frame reported");
  std::remove(argv[1]);
}
