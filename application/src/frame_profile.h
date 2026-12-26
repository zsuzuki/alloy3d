#pragma once
#include <chrono>
#include <cstdlib>
#include <fstream>
#include <iomanip>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

// Optional local diagnostic. Disabled unless ALLOY3D_FRAME_PROFILE is a CSV path.
// No disk writes or GPU waits inside a frame. Presentation can arrive before or
// after GPU completion, and the last few callbacks can be missing at shutdown.
namespace alloy3d::internal
{
using ProfileClock = std::chrono::steady_clock;
inline double profileNow()
{
  return std::chrono::duration<double, std::milli>(ProfileClock::now().time_since_epoch()).count();
}

struct FrameProfile
{
  unsigned frame = 0, width = 0, height = 0, samples = 0, colorDraws = 0, shadowDraws = 0;
  unsigned preferredFPS = 0, screenMaxFPS = 0;
  std::optional<bool> windowVisible;
  double interval = 0, wait = 0, setup = 0, update = 0, drawable = 0, encode = 0, gpu = 0,
         driver   = 0;
  bool   rendered = false, completed = false;
};

class FrameProfiler
{
  struct Record
  {
    FrameProfile          timing;
    std::optional<double> presentedMs;
  };
  std::string         path;
  std::mutex          mutex;
  std::vector<Record> rows;

  // Frame numbers start at 1. Never rely on callback order or drawable reuse.
  Record &record(unsigned number)
  {
    if (rows.size() < number)
      rows.resize(number);
    return rows[number - 1];
  }

public:
  unsigned frame = 0;
  double   last  = 0;
  explicit FrameProfiler(const char *p) : path(p) { rows.reserve(8192); }

  void complete(const FrameProfile &row)
  {
    std::lock_guard lock(mutex);
    record(row.frame).timing = row;
  }
  void presented(unsigned number, double hostSeconds)
  {
    std::lock_guard lock(mutex);
    record(number).presentedMs = hostSeconds * 1000;
  }
  void write()
  {
    std::lock_guard lock(mutex);
    std::ofstream   out(path);
    out << "frame,width,height,msaa,interval_ms,inflight_wait_ms,setup_ms,game_ms,"
           "drawable_wait_ms,encode_ms,gpu_ms,driver_ms,color_draws,shadow_draws,rendered,"
           "completed,"
           "preferred_fps,screen_max_fps,presented_ms,present_interval_ms,window_visible\n";
    out << std::setprecision(15);
    double previous = 0;
    for (const auto &entry : rows)
    {
      const auto &r = entry.timing;
      if (!r.frame)
      {
        previous = 0;
        continue;
      }
      out << r.frame << ',' << r.width << ',' << r.height << ',' << r.samples << ',' << r.interval
          << ',' << r.wait << ',' << r.setup << ',' << r.update << ',' << r.drawable << ','
          << r.encode << ',' << r.gpu << ',' << r.driver << ',' << r.colorDraws << ','
          << r.shadowDraws << ',' << r.rendered << ',' << r.completed << ',' << r.preferredFPS
          << ',' << r.screenMaxFPS << ',';
      if (entry.presentedMs)
        out << *entry.presentedMs;
      out << ',';
      // A zero timestamp denotes a skipped presentation; include the resulting
      // gap in the next displayed frame. Never invent a timestamp for a skip.
      if (auto now = entry.presentedMs.value_or(0); now > 0)
      {
        if (previous > 0 && now > previous)
          out << now - previous;
        previous = now;
      }
      else if (r.rendered && !entry.presentedMs)
        previous = 0;
      out << ',';
      if (r.windowVisible.has_value())
        out << *r.windowVisible;
      out << '\n';
    }
  }
};
} // namespace alloy3d::internal
