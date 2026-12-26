#pragma once
#include <algorithm>
#include <cstdlib>
#include <fstream>
#include <iomanip>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <time.h>
#include <vector>

// Optional local diagnostic. Disabled unless ALLOY3D_FRAME_PROFILE is a CSV path.
// No disk writes or GPU waits inside a frame. Presentation can arrive before or
// after GPU completion, and the last few callbacks can be missing at shutdown.
namespace alloy3d::internal
{
inline double profileNow()
{
  // Metal command buffer timestamps share this Mach clock, excluding sleep.
  return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-6;
}

struct FrameProfile
{
  unsigned frame = 0, width = 0, height = 0, samples = 0, colorDraws = 0, shadowDraws = 0;
  unsigned preferredFPS = 0, screenMaxFPS = 0;
  std::optional<bool> windowVisible;
  double              interval = 0, wait = 0, setup = 0, update = 0, drawable = 0, encode = 0;
  double              begin = 0, driverBegin = 0, driverEnd = 0, gpuBegin = 0, gpuEnd = 0;
  bool                rendered = false, completed = false;
};

class FrameProfiler
{
  struct Record
  {
    FrameProfile          timing;
    double                commitBegin = 0, commitEnd = 0;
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
  // A very short command can complete before commit returns. Do not write
  // to the frame shared with the completion handler after submission.
  void submitted(unsigned number, double begin, double end)
  {
    std::lock_guard lock(mutex);
    auto           &entry = record(number);
    entry.commitBegin     = begin;
    entry.commitEnd       = end;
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
           "completed,commit_call_ms,commit_to_driver_ms,commit_to_gpu_ms,post_commit_gap_ms,"
           "after_scheduling_ms,frame_to_gpu_end_ms,gpu_interval_ms,"
           "preferred_fps,screen_max_fps,presented_ms,present_interval_ms,window_visible\n";
    out << std::setprecision(15);
    double previous = 0, previousGpuEnd = 0;
    for (const auto &entry : rows)
    {
      const auto &r = entry.timing;
      if (!r.frame)
      {
        previous       = 0;
        previousGpuEnd = 0;
        continue;
      }
      out << r.frame << ',' << r.width << ',' << r.height << ',' << r.samples << ',' << r.interval
          << ',' << r.wait << ',' << r.setup << ',' << r.update << ',' << r.drawable << ','
          << r.encode << ',';
      const bool gpu      = r.rendered && r.completed && r.gpuBegin > 0 && r.gpuEnd > r.gpuBegin;
      const bool driver   = r.driverBegin > 0 && r.driverEnd >= r.driverBegin;
      const bool sent     = entry.commitBegin > 0 && entry.commitEnd >= entry.commitBegin;
      const bool adjacent = gpu && previousGpuEnd > 0 && previousGpuEnd <= r.gpuEnd;
      auto       value    = [&](bool known, double duration)
      {
        if (known)
          out << std::max(0., duration);
        out << ',';
      };
      value(gpu, r.gpuEnd - r.gpuBegin);
      value(driver, r.driverEnd - r.driverBegin);
      out << r.colorDraws << ',' << r.shadowDraws << ',' << r.rendered << ',' << r.completed << ',';
      value(sent, entry.commitEnd - entry.commitBegin);
      value(sent && driver, r.driverBegin - entry.commitEnd);
      value(sent && gpu, r.gpuBegin - entry.commitEnd);
      value(sent && adjacent, r.gpuBegin - std::max(entry.commitEnd, previousGpuEnd));
      value(adjacent && driver, r.gpuBegin - std::max(r.driverEnd, previousGpuEnd));
      value(gpu && r.begin > 0 && r.begin <= r.gpuEnd, r.gpuEnd - r.begin);
      value(adjacent, r.gpuEnd - previousGpuEnd);
      previousGpuEnd = gpu ? r.gpuEnd : 0;
      out << r.preferredFPS << ',' << r.screenMaxFPS << ',';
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
