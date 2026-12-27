#pragma once
#import <Cocoa/Cocoa.h>
#include "route.h"

namespace foliage
{
// A regular GRV2 launch keeps manual input and separate batches. Only the walk flags start replay.
class Replay
{
  Route       route;
  int         frame = 0;
  static bool option(NSString *flag)
  {
    return [NSProcessInfo.processInfo.arguments containsObject:flag];
  }

public:
  const bool separate = !option(@"--walk-mixed");
  const bool active   = !separate || option(@"--walk");

  void update(const town::Streets &streets, town::Vec &eye, town::Vec &look, float &elapsed)
  {
    constexpr int count = Route::duration() / 2;
    const int     i     = frame++ - Route::warmup;
    if (i >= 0 && i < count)
    {
      route.step(streets);
      route.step(streets);
    }
    eye     = route.eye;
    look    = route.look;
    elapsed = std::clamp(i + 1, 0, count) / 60.f;
    // Leave time for callbacks from the last measured drawable.
    if (i == count + 12)
      dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp terminate:nil];
      });
  }
};
} // namespace foliage
