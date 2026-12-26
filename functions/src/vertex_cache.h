#pragma once

#include <algorithm>
#include <cstdint>
#include <span>
#include <vector>

namespace alloy3d::a3m
{
// An offline locality estimate, not a model of the actual Metal hardware.
inline size_t VertexMisses(std::span<const uint32_t> indices, size_t vertices, uint32_t capacity)
{
  std::vector<uint32_t> stamps(vertices);
  uint32_t              clock = capacity + 1;
  for (auto i : indices)
    if (clock - stamps[i] > capacity)
      stamps[i] = clock++;
  return clock - capacity - 1;
}

// Input is a validated, rebased triangle list. Walk incident triangles using
// the Tipsify heuristic (Sander, Nehab and Barczak, 2007). Keep all three
// corners in their original order, even for repeated and degenerate faces.
inline bool OptimizeVertexCache(std::vector<uint32_t> &indices, size_t vertices)
{
  struct Fan
  {
    uint32_t begin = 0, live = 0, stamp = 0;
  };
  constexpr uint32_t capacity = 16;
  const size_t       n        = indices.size();
  // Cap converter scratch (fans, adjacency, output, stack, flags and scoring).
  // The bound also keeps all indices and timestamps within uint32_t.
  if (n < 96 || (vertices + 1) * (sizeof(Fan) + 4) + n * 13 > 256u * 1024 * 1024)
    return false;
  const size_t     before = VertexMisses(indices, vertices, capacity);
  std::vector<Fan> fans(vertices + 1);
  size_t           distinct = 0;
  for (auto i : indices)
    if (fans[i].live++ == 0)
      ++distinct;
  if (distinct * 10 > before * 9)
    return false; // Even perfect reuse cannot reach the minimum improvement.

  uint32_t end = 0;
  for (auto &fan : fans)
  {
    end += fan.live;
    fan.begin = end;
  }
  std::vector<uint32_t> adjacent(n);
  for (size_t i = n; i > 0; --i)
    adjacent[--fans[indices[i - 1]].begin] = static_cast<uint32_t>((i - 1) / 3);

  std::vector<uint8_t>  emitted(n / 3);
  std::vector<uint32_t> order, stack;
  order.reserve(n);
  stack.reserve(n);
  uint32_t clock = capacity + 1, seed = 0;
  uint32_t current = indices.front();
  while (order.size() < n)
  {
    const size_t first = order.size();
    for (auto j = fans[current].begin; j < fans[current + 1].begin; ++j)
    {
      const auto face = adjacent[j];
      if (emitted[face])
        continue;
      emitted[face] = 1;
      for (int corner = 0; corner < 3; ++corner)
      {
        const auto i = indices[3 * face + corner];
        order.push_back(i);
        auto &fan = fans[i];
        if (--fan.live)
          stack.push_back(i);
        if (clock - fan.stamp > capacity)
          fan.stamp = clock++;
      }
    }
    if (order.size() == n)
      break;

    // Prefer older entries that can finish their remaining fan before eviction.
    current       = UINT32_MAX;
    uint32_t best = 0;
    for (size_t j = first; j < order.size(); ++j)
    {
      const auto  i   = order[j];
      const auto &fan = fans[i];
      if (!fan.live)
        continue;
      const auto age   = clock - fan.stamp;
      const auto score = age + 2 * fan.live <= capacity ? age : 0;
      if (current == UINT32_MAX || score > best)
      {
        current = i;
        best    = score;
      }
    }
    if (current == UINT32_MAX)
    {
      while (!stack.empty() && !fans[stack.back()].live)
        stack.pop_back();
      if (!stack.empty())
        current = stack.back();
      else
      {
        while (!fans[seed].live)
          ++seed;
        current = seed;
      }
    }
  }
  if (VertexMisses(order, vertices, capacity) * 10 > before * 9 ||
      VertexMisses(order, vertices, 64) > VertexMisses(indices, vertices, 64))
    return false;
  indices.swap(order);
  return true;
}
} // namespace alloy3d::a3m
