#pragma once
#include "fields.h"
#include <dispatch/dispatch.h>

namespace shop
{
// At most one pending prediction. Only the render thread updates the Metal textures.
// Keep the Field alive until this worker drains when changing the scene.
class Worker
{
  dispatch_group_t   done = dispatch_group_create();
  std::exception_ptr error;
  bool               busy = false;
  Bytes              bytes;
  Cost               cost;
  double             duration = 0;

public:
  Worker()                          = default;
  Worker(const Worker &)            = delete;
  Worker &operator=(const Worker &) = delete;
  ~Worker()
  {
    dispatch_group_wait(done, DISPATCH_TIME_FOREVER);
    dispatch_release(done);
  }
  void start(Field &field, float phase)
  {
    require(!busy, "lighting update still pending");
    busy       = true;
    auto begin = Clock::now();
    auto queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_group_async(done, queue, ^{
      @autoreleasepool
      {
        try
        {
          cost     = field.evaluate(phase, bytes);
          duration = ms(begin);
        }
        catch (...)
        {
          error = std::current_exception();
        }
      }
    });
  }
  bool pending() const { return busy; }
  bool take(Bytes &out, Cost &timing, double &workerMs, bool wait = false)
  {
    if (!busy || dispatch_group_wait(done, wait ? DISPATCH_TIME_FOREVER : DISPATCH_TIME_NOW))
      return false;
    busy = false;
    if (error)
      std::rethrow_exception(error);
    out.swap(bytes);
    timing   = cost;
    workerMs = duration;
    return true;
  }
};
} // namespace shop
