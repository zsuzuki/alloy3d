#pragma once
#include "scene.h"
#include <algorithm>
#include <vector>

namespace checker
{
// Only called after the timed frames and the main PNG have been recorded.
inline NSDictionary *checkFlicker(Scene &scene, MTLRenderPassDescriptor *pass)
{
  id<MTLTexture> color = pass.colorAttachments[0].texture;
  const int      w = int(color.width), h = int(color.height);
  using Pixel = std::array<uint8_t, 4>;
  std::vector<Pixel> base(w * h), side(w * h);
  auto               read = [&](auto &pixels)
  {
    [color getBytes:pixels.data()
        bytesPerRow:w * sizeof(Pixel)
         fromRegion:MTLRegionMake2D(0, 0, w, h)
        mipmapLevel:0];
  };
  read(base);
  auto changed = [](Pixel a, Pixel b)
  {
    for (int k = 0; k < 3; ++k)
      if (std::abs(int(a[k]) - b[k]) > 32)
        return true;
    return false;
  };

  auto samples = [NSMutableArray array];
  int  peak    = 0;
  // A fraction of a pixel at the focus distance. Use both directions to
  // catch transitions that only occur on one side of a depth boundary.
  for (float direction : {-1.f, 1.f})
  {
    float shift    = direction * .06f / h;
    auto  commands = scene.encode(pass, shift);
    if (!commands)
      return nil;
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.status != MTLCommandBufferStatusCompleted)
      return nil;
    read(side);
    std::vector<uint8_t> mask(w * h);
    int                  changes = 0;
    for (int y = 1; y < h - 1; ++y)
      for (int x = 1; x < w - 1; ++x)
      {
        int i = y * w + x;
        if (!changed(base[i], side[i]))
          continue;
        ++changes;
        // Reject ordinary edge motion: the two colors already occur within
        // one pixel in the opposite image.
        bool forward = false, backward = false;
        for (int dy = -1; dy <= 1; ++dy)
          for (int dx = -1; dx <= 1; ++dx)
          {
            int j = i + dy * w + dx;
            forward |= !changed(base[i], side[j]);
            backward |= !changed(side[i], base[j]);
          }
        mask[i] = !(forward && backward);
      }
    int dense = 0, best = 0, bx = 0, by = 0;
    for (int y = 2; y < h - 2; ++y)
      for (int x = 2; x < w - 2; ++x)
      {
        int i = y * w + x;
        if (!mask[i])
          continue;
        int count = 0;
        for (int dy = -2; dy <= 2; ++dy)
          for (int dx = -2; dx <= 2; ++dx)
            count += mask[i + dy * w + dx];
        if (count >= 8)
          ++dense;
        if (count > best)
        {
          best = count;
          bx   = x;
          by   = y;
        }
      }
    peak = std::max(peak, dense);
    [samples addObject:@{
      @"target_offset_ratio" : @(shift),
      @"changed_pixels" : @(changes),
      @"dense_pixels" : @(dense),
      @"peak_5x5" : @(best),
      @"peak_xy" : best ? @[ @(bx), @(by) ] : NSNull.null
    }];
  }
  return @{@"samples" : samples, @"max_dense_pixels" : @(peak), @"suspect" : @(peak >= 16)};
}
} // namespace checker
