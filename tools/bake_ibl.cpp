// Offline split-sum GGX IBL baker. All radiance is linear HDR. No third-party
// runtime.
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>
struct V {
  float x, y, z;
  V operator+(V b) const { return {x + b.x, y + b.y, z + b.z}; }
  V operator*(float s) const { return {x * s, y * s, z * s}; }
};
float dot(V a, V b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
V cross(V a, V b) {
  return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x};
}
V norm(V a) { return a * (1 / std::sqrt(dot(a, a))); }
constexpr float pi = 3.14159265358979323846f;
float radical(uint32_t b) {
  b = (b << 16) | (b >> 16);
  b = ((b & 0x55555555) << 1) | ((b & 0xAAAAAAAA) >> 1);
  b = ((b & 0x33333333) << 2) | ((b & 0xCCCCCCCC) >> 2);
  b = ((b & 0x0F0F0F0F) << 4) | ((b & 0xF0F0F0F0) >> 4);
  b = ((b & 0x00FF00FF) << 8) | ((b & 0xFF00FF00) >> 8);
  return b * 2.3283064365386963e-10f;
}
V basis(V n, V h) {
  V t = norm(cross(std::abs(n.z) < .999f ? V{0, 0, 1} : V{1, 0, 0}, n));
  return norm(t * h.x + cross(n, t) * h.y + n * h.z);
}
V ggx(V n, float rough, uint32_t i, uint32_t count) {
  float a = rough * rough, u = float(i) / count, v = radical(i),
        phi = 2 * pi * u, c = std::sqrt((1 - v) / (1 + (a * a - 1) * v)),
        s = std::sqrt(std::max(0.f, 1 - c * c));
  return basis(n, {std::cos(phi) * s, std::sin(phi) * s, c});
}
V face(int f, float u, float v) {
  switch (f) {
  case 0:
    return norm({1, -v, -u});
  case 1:
    return norm({-1, -v, u});
  case 2:
    return norm({u, 1, v});
  case 3:
    return norm({u, -1, -v});
  case 4:
    return norm({u, -v, 1});
  default:
    return norm({-u, -v, -1});
  }
}
std::string mode;
// A neutral cyclorama with a dark horizon band and three softboxes.
// Project onto each panel so polished surfaces reflect distinct edges.
V studio(V n) {
  auto panel = [&](V direction, float width, float height) {
    V axis = norm(direction);
    float z = dot(n, axis);
    if (z <= 0)
      return 0.f;
    V right = norm(cross({0, 1, 0}, axis));
    float x = std::abs(dot(n, right)) / (width * z);
    float y = std::abs(dot(n, cross(axis, right))) / (height * z);
    float t = std::clamp((1.f - std::max(x, y)) * 8.f, 0.f, 1.f);
    return t * t * (3.f - 2.f * t);
  };
  float value = .045f + .25f * std::max(n.y, 0.f) +
                .14f * std::clamp(-n.y * 4.f, 0.f, 1.f) +
                3.4f * panel({-.85f, .82f, 1}, .58f, .35f) +
                1.8f * panel({1, .24f, .28f}, .16f, .72f) +
                2.8f * panel({-.2f, .65f, -1}, .85f, .19f);
  return {value, value, value};
}
V env(V n) {
  if (mode == "studio")
    return studio(n);
  if (mode == "white")
    return {1, 1, 1};
  if (mode == "red")
    return {1, 0, 0};
  if (mode == "black")
    return {};
  if (mode == "directional") {
    float q = std::pow(std::max(0.f, dot(n, norm({.7f, .15f, 1}))), 200.f) * 8;
    return {q, q * .2f, q * .05f};
  }
  float sky = std::max(0.f, n.y), ground = std::max(0.f, -n.y);
  V c = {.10f + .18f * sky - .06f * ground, .15f + .25f * sky - .1f * ground,
         .25f + .4f * sky - .18f * ground};
  struct Lamp {
    V d, c;
    float power;
  };
  for (auto l :
       std::array<Lamp, 5>{{{{1, .13f, .3f}, {.08f, 1.7f, 2.8f}, 120},
                            {{-.6f, .09f, -1}, {2.4f, .12f, .9f}, 160},
                            {{.2f, .28f, -1}, {1.7f, .8f, .22f}, 90},
                            {{-.5f, .15f, 1}, {.15f, .65f, 1.8f}, 110},
                            {{.7f, .65f, -.2f}, {.4f, .65f, 1.1f}, 30}}})
    c = c + l.c * std::pow(std::max(0.f, dot(n, norm(l.d))), l.power);
  return c;
}
int main(int argc, char **argv) {
  try {
    if (argc < 3)
      throw std::runtime_error("usage: bake_ibl output.ibl "
                               "neon|studio|white|red|black|directional [face-size]");
    mode = argv[2];
    if (mode != "neon" && mode != "white" && mode != "red" && mode != "black" &&
        mode != "directional" && mode != "studio")
      throw std::runtime_error("unknown environment");
    uint32_t size = argc > 3 ? std::stoul(argv[3]) : 128;
    if (size < 4 || size > 256 || (size & (size - 1)))
      throw std::runtime_error("size must be power of two, 4..256");
    uint32_t mip = 1;
    for (auto s = size; s > 1; s /= 2)
      ++mip;
    std::ofstream out(argv[1], std::ios::binary);
    if (!out)
      throw std::runtime_error("cannot open output");
    uint32_t head[] = {0x314c4249, 1, size, mip, 16, 64};
    out.write((char *)head, sizeof head);
    auto rgba = [&](V c) {
      float x[] = {c.x, c.y, c.z, 1};
      out.write((char *)x, sizeof x);
    };
    for (uint32_t m = 0; m < mip; ++m) {
      uint32_t s = size >> m;
      float rough = float(m) / (mip - 1);
      for (int f = 0; f < 6; ++f)
        for (uint32_t y = 0; y < s; ++y)
          for (uint32_t x = 0; x < s; ++x) {
            V n = face(f, 2 * (x + .5f) / s - 1, 2 * (y + .5f) / s - 1), c{};
            float total = 0;
            if (m == 0)
              c = env(n);
            else
              for (uint32_t i = 0; i < 256; ++i) {
                V h = ggx(n, rough, i, 256),
                  l = norm(h * (2 * dot(n, h)) + n * -1);
                float w = std::max(0.f, dot(n, l));
                c = c + env(l) * w;
                total += w;
              }
            rgba(m == 0 ? c : c * (1 / std::max(total, 1e-5f)));
          }
    }
    for (int f = 0; f < 6; ++f)
      for (int y = 0; y < 16; ++y)
        for (int x = 0; x < 16; ++x) {
          V n = face(f, 2 * (x + .5f) / 16 - 1, 2 * (y + .5f) / 16 - 1), c{};
          for (uint32_t i = 0; i < 512; ++i) {
            float u = (i + .5f) / 512, v = radical(i), phi = 2 * pi * v;
            V l = basis(n, {std::sqrt(u) * std::cos(phi),
                            std::sqrt(u) * std::sin(phi), std::sqrt(1 - u)});
            c = c + env(l);
          }
          rgba(c * (1 / 512.f));
        }
    for (int y = 0; y < 64; ++y)
      for (int x = 0; x < 64; ++x) {
        float rough = (y + .5f) / 64, nv = (x + .5f) / 64, a = rough * rough,
              a2 = a * a, A = 0, B = 0;
        V v = {std::sqrt(1 - nv * nv), 0, nv}, n = {0, 0, 1};
        for (uint32_t i = 0; i < 512; ++i) {
          V h = ggx(n, rough, i, 512), l = norm(h * (2 * dot(v, h)) + v * -1);
          float nl = std::max(0.f, l.z), nh = std::max(0.f, h.z),
                vh = std::max(0.f, dot(v, h));
          if (nl > 0) {
            float g = 2 * nv / (nv + std::sqrt(a2 + (1 - a2) * nv * nv)) * 2 *
                      nl / (nl + std::sqrt(a2 + (1 - a2) * nl * nl));
            float vis = g * vh / std::max(nh * nv, 1e-5f),
                  fc = std::pow(1 - vh, 5.f);
            A += (1 - fc) * vis;
            B += fc * vis;
          }
        }
        float ab[] = {A / 512, B / 512};
        out.write((char *)ab, sizeof ab);
      }
    if (!out)
      throw std::runtime_error("write failed");
    std::cout << argv[1] << " baked " << size << " cube, " << mip << " mips\n";
    return 0;
  } catch (const std::exception &e) {
    std::cerr << e.what() << '\n';
    return 1;
  }
}
