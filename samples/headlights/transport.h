#pragma once
#include "update.h"
#include <condition_variable>
#include <exception>
#include <iomanip>
#include <memory>
#include <mutex>
#include <optional>
#include <thread>

namespace van
{
using namespace room;
// Match the strength supplied to DiffuseProbeGrid3D. The outdoor bounce is dim.
constexpr float gridRange = .0625f;

struct Request
{
  int               tick, target;
  Frame             state;
  Clock::time_point posted;
};
struct Result
{
  int   tick, target;
  float x;
  Bytes grid;
};
using Ready = std::shared_ptr<const Result>;
struct Entry
{
  int    tick, target;
  float  x;
  double queue, ready;
  Timing stages;
};

// The only owner of the mutable ML input during a run is the worker. Rendering sees
// immutable copies of the 96 KiB packed grid, never buffers still owned by Metal/Core ML.
class Transport
{
  Update                 &update;
  std::mutex              lock;
  std::condition_variable changed;
  std::optional<Request>  pending;
  Ready                   latest;
  bool                    closing = false;
  std::exception_ptr      error;
  std::vector<Entry>      entries;
  std::thread             worker;

  Ready compute(const Request &r)
  {
    @autoreleasepool
    {
      double queue     = elapsed(r.posted);
      auto   timing    = update.evaluate(r.state, gridRange);
      auto   completed = std::make_shared<Result>(
          Result{r.tick, r.target, r.state.sliderCountXZ.x * 2.f - 9.f, {}});
      completed->grid = update.packed;
      entries.push_back({r.tick, r.target, completed->x, queue, elapsed(r.posted), timing});
      return completed;
    }
  }

  void work()
  {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    try
    {
      while (true)
      {
        Request req;
        {
          std::unique_lock guard(lock);
          changed.wait(guard, [&] { return closing || pending.has_value(); });
          if (!pending)
            return;
          req = *pending;
          pending.reset();
        }
        auto            result = compute(req);
        std::lock_guard guard(lock);
        latest = std::move(result);
      }
    }
    catch (...)
    {
      std::lock_guard guard(lock);
      error = std::current_exception();
    }
  }

  void stop()
  {
    if (!worker.joinable())
      return;
    {
      std::lock_guard guard(lock);
      closing = true;
    }
    changed.notify_one();
    worker.join();
  }

public:
  Transport(Update &u, const Frame &initial, bool async, size_t capacity) : update(u)
  {
    entries.reserve(capacity);
    latest = compute({-100, -100, initial, Clock::now()});
    entries.clear();
    if (async)
      worker = std::thread(&Transport::work, this);
  }
  ~Transport() { stop(); }
  // Sample before publishing the new request. Never wait for a result, never build
  // a FIFO when frames arrive faster than one inference can finish.
  Ready step(int tick, int target, const Frame *state)
  {
    if (!worker.joinable())
    {
      if (state)
        latest = compute({tick, target, *state, Clock::now()});
      return latest;
    }
    std::unique_lock guard(lock);
    if (error)
      std::rethrow_exception(error);
    auto result = latest;
    if (state)
      pending = Request{tick, target, *state, Clock::now()};
    guard.unlock();
    if (state)
      changed.notify_one();
    return result;
  }
  void drain()
  {
    stop();
    if (error)
      std::rethrow_exception(error);
  }
  void write(const Path &out) const
  {
    auto log = output(out / "updates.csv");
    log << "tick,target,x,queue_ms,ready_ms,work_ms,input_ms,input_gpu_ms,predict_ms,pack_ms\n";
    for (const auto &v : entries)
    {
      auto &a = v.stages;
      log << v.tick << ',' << v.target << ',' << std::setprecision(10) << v.x << ',' << v.queue
          << ',' << v.ready << ',' << a.total << ',' << a.input << ',' << a.gpu << ',' << a.predict
          << ',' << a.pack << '\n';
    }
  }
};
} // namespace van
