#pragma once

#include "mapTerrain.hpp"

namespace map_terrain {

struct SurfaceVertex {
  int16_t x = 0;
  int16_t y = 0;
  float depthScale = 1;
};

// A face's four vertices are ordered southwest, southeast, northeast,
// northwest. Terrain and lighting are sampled within that same height cell.
template <typename Cancel>
bool drawTintedFace(map_surface::Rgb565Surface surface,
                    const std::array<SurfaceVertex, 4> &vertices,
                    const Grid &terrain, const ShadeGrid *fineShade,
                    int cellX, int cellY, int minY, int maxY, Cancel cancelled) {
  struct Intersection {
    float x;
    float u;
    float v;
    float depthScale;
  };
  constexpr std::array<float, 4> uCoordinates{0, 1, 1, 0};
  constexpr std::array<float, 4> vCoordinates{0, 0, 1, 1};
  constexpr int sampleWidth = 4;
  constexpr float shadeNodesPerCell = float(STEP) / SHADE_STEP;
  const size_t southwest = cellY * SIDE + cellX;
  const Node &sw = terrain.nodes[southwest];
  const Node &se = terrain.nodes[southwest + 1];
  const Node &ne = terrain.nodes[southwest + SIDE + 1];
  const Node &nw = terrain.nodes[southwest + SIDE];

  const auto lerp = [](float a, float b, float t) { return a + (b - a) * t; };
  const auto sampleColor = [&](float u, float v) {
    Node value{
        int16_t(std::lround(lerp(lerp(sw.height, se.height, u),
                                lerp(nw.height, ne.height, u), v))),
        uint8_t(std::lround(lerp(lerp(sw.shade, se.shade, u),
                                lerp(nw.shade, ne.shade, u), v))),
        0};
    if (fineShade)
      fineShade->sampleNodes((cellX + u) * shadeNodesPerCell,
                             (cellY + v) * shadeNodesPerCell, value.shade);
    const uint16_t tint = color(value, TINT, 0xffff);
    const int light = 45 + 210 * value.shade / 255;
    return uint16_t(((tint >> 11) * light / 255) << 11 |
                    (((tint >> 5) & 63) * light / 255) << 5 |
                    (tint & 31) * light / 255);
  };

  const int lastRow = std::min<int>(surface.height - 1, maxY);
  for (int y = std::max(0, minY + 1); y <= lastRow; ++y) {
    if ((y & 15) == 0 && cancelled())
      return false;
    std::array<Intersection, 4> intersections;
    size_t count = 0;
    for (size_t i = 0; i < vertices.size(); ++i) {
      const size_t next = (i + 1) % vertices.size();
      const size_t lower = vertices[i].y < vertices[next].y ? i : next;
      const size_t upper = lower == i ? next : i;
      const auto &a = vertices[lower];
      const auto &b = vertices[upper];
      if (y <= a.y || y > b.y)
        continue;
      const float t = float(y - a.y) / (b.y - a.y);
      const Intersection hit{
          lerp(a.x, b.x, t),
          lerp(uCoordinates[lower] * a.depthScale, uCoordinates[upper] * b.depthScale, t),
          lerp(vCoordinates[lower] * a.depthScale, vCoordinates[upper] * b.depthScale, t),
          lerp(a.depthScale, b.depthScale, t)};
      size_t index = count++;
      while (index > 0 && hit.x < intersections[index - 1].x) {
        intersections[index] = intersections[index - 1];
        --index;
      }
      intersections[index] = hit;
    }

    // Shade the original polygon spans so adjacent lighting samples cannot
    // open gaps in the geometry when vertices round to screen pixels.
    uint16_t *row = surface.row(y);
    for (size_t i = 0; i + 1 < count; i += 2) {
      const auto &left = intersections[i];
      const auto &right = intersections[i + 1];
      const int start = std::max(0, int(left.x));
      const int end = std::min<int>(surface.width, int(right.x));
      if (start >= end)
        continue;
      const float inverseWidth = 1 / (right.x - left.x);
      for (int x = start; x < end; x += sampleWidth) {
        const int next = std::min(x + sampleWidth, end);
        const float t = std::clamp(((x + next) * .5f - left.x) * inverseWidth, 0.f, 1.f);
        const float scale = lerp(left.depthScale, right.depthScale, t);
        const float u = std::clamp(lerp(left.u, right.u, t) / scale, 0.f, 1.f);
        const float v = std::clamp(lerp(left.v, right.v, t) / scale, 0.f, 1.f);
        std::fill(row + x, row + next, sampleColor(u, v));
      }
    }
  }
  return true;
}
} // namespace map_terrain
