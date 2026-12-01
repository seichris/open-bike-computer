#pragma once

#include "mapTerrain.hpp"

#include <algorithm>
#include <cstddef>

namespace map_terrain {

struct SurfaceVertex {
  int16_t x = 0;
  int16_t y = 0;
  float depthScale = 1;
  float u = 0;
  float v = 0;
};

struct TerrainGroundVertex {
  map_projection::GroundPoint ground;
  double heightPixels;
  float u;
  float v;
};

struct SurfacePolygon {
  std::array<SurfaceVertex, 5> vertices{};
  size_t count = 0;
  float depth = 0;
};

// Clipping a quad against one plane leaves at most five vertices. Carry
// height and texture coordinates along the new edge to keep seams aligned.
inline SurfacePolygon projectCell(
    const map_projection::Projection &projection,
    const std::array<TerrainGroundVertex, 4> &corners) {
  SurfacePolygon polygon;
  const auto emit = [&](const TerrainGroundVertex &corner) {
    const auto ground = projection.projectGround(corner.ground);
    const auto raised = projectHeight(ground, corner.heightPixels);
    if (!raised.valid || std::abs(raised.x) > 16000 || std::abs(raised.y) > 16000)
      return false;
    polygon.vertices[polygon.count++] = {
        int16_t(raised.x), int16_t(raised.y), float(raised.depthScale),
        corner.u, corner.v};
    polygon.depth += ground.y;
    return true;
  };

  const double plane = projection.nearPlaneForward();
  const auto inside = [&](const TerrainGroundVertex &corner) {
    return !projection.isBirdsEye() || corner.ground.forward >= plane;
  };
  auto previous = corners.back();
  for (const auto &corner : corners) {
    if (inside(previous) != inside(corner)) {
      const double fraction = (plane - previous.ground.forward) /
                              (corner.ground.forward - previous.ground.forward);
      const auto interpolate = [fraction](double a, double b) {
        return a + (b - a) * fraction;
      };
      if (!emit({{interpolate(previous.ground.lateral, corner.ground.lateral), plane},
                 interpolate(previous.heightPixels, corner.heightPixels),
                 float(interpolate(previous.u, corner.u)),
                 float(interpolate(previous.v, corner.v))}))
        return {};
    }
    if (inside(corner) && !emit(corner))
      return {};
    previous = corner;
  }
  if (polygon.count < 3)
    return {};
  polygon.depth /= polygon.count;
  return polygon;
}

// Render budgets. Faces are painted far to near (ascending depth: the mean
// screen row), so a budget must give way at the far end. Dropping a near face
// leaves a hole under the rider that nothing paints over; dropping a far one
// only shortens the view.
//
// Measured on a 1.75-inch board over Jebel Jais (2026-12-01, MAPIO "terrain"
// log line): full horizontal scenes used at most 425 faces and 297,000 filled
// pixels on the 594 x 594 surface, and draw time followed the filled pixels
// (about 111-205 ms per 100,000, the face count adding little). The fill
// budget caps overdraw at about 1.3x the surface, which keeps the slowest
// measured fill rate plus the mesh under the 1,250 ms render gate.
constexpr size_t kMaximumFaces = 512;
constexpr size_t kMaximumFaceFillPixels = 450000;

struct ScreenBox {
  int minX = 16000, minY = 16000, maxX = -16000, maxY = -16000;
};

inline ScreenBox screenBox(const SurfacePolygon &polygon) {
  ScreenBox box;
  for (size_t i = 0; i < polygon.count; ++i) {
    box.minX = std::min(box.minX, int(polygon.vertices[i].x));
    box.maxX = std::max(box.maxX, int(polygon.vertices[i].x));
    box.minY = std::min(box.minY, int(polygon.vertices[i].y));
    box.maxY = std::max(box.maxY, int(polygon.vertices[i].y));
  }
  return box;
}

// The face's area on the render surface: the projected polygon clipped to the
// surface (Sutherland-Hodgman, then the shoelace formula). This is the work
// drawTintedFace does. A bounding box overstates it about 2x and grows when
// the map rotates, which dropped most of a diagonal view on a device.
inline size_t clippedFacePixels(const SurfacePolygon &polygon, int width,
                                int height) {
  struct Point {
    double x, y;
  };
  // A convex polygon gains at most one vertex per rectangle edge; a twisted
  // projected cell can gain a few more. Extra vertices are dropped, not
  // written out of bounds.
  std::array<Point, 16> current{}, next{};
  size_t count = polygon.count;
  for (size_t i = 0; i < count; ++i)
    current[i] = {double(polygon.vertices[i].x), double(polygon.vertices[i].y)};
  const auto clip = [&](auto inside, auto cross) {
    size_t out = 0;
    for (size_t i = 0; i < count; ++i) {
      const Point a = current[(i + count - 1) % count];
      const Point b = current[i];
      const bool aInside = inside(a), bInside = inside(b);
      if (aInside != bInside && out < next.size())
        next[out++] = cross(a, b);
      if (bInside && out < next.size())
        next[out++] = b;
    }
    current = next;
    count = out;
  };
  const double right = width, bottom = height;
  const auto atX = [](Point a, Point b, double x) {
    return Point{x, a.y + (b.y - a.y) * (x - a.x) / (b.x - a.x)};
  };
  const auto atY = [](Point a, Point b, double y) {
    return Point{a.x + (b.x - a.x) * (y - a.y) / (b.y - a.y), y};
  };
  clip([](Point p) { return p.x >= 0; },
       [&](Point a, Point b) { return atX(a, b, 0); });
  clip([&](Point p) { return p.x <= right; },
       [&](Point a, Point b) { return atX(a, b, right); });
  clip([](Point p) { return p.y >= 0; },
       [&](Point a, Point b) { return atY(a, b, 0); });
  clip([&](Point p) { return p.y <= bottom; },
       [&](Point a, Point b) { return atY(a, b, bottom); });
  double twiceArea = 0;
  for (size_t i = 0; i < count; ++i) {
    const Point a = current[i], b = current[(i + 1) % count];
    twiceArea += a.x * b.y - b.x * a.y;
  }
  return size_t(std::fabs(twiceArea) / 2 + 0.5);
}

// Keeps at most `capacity` faces whatever order cells arrive in: once full, a
// nearer face replaces the farthest one held. Returns false when a face was
// dropped (either the new one or an evicted one).
template <typename Faces, typename Face>
bool keepNearestFace(Faces &faces, const Face &face, size_t capacity) {
  if (faces.size() < capacity) {
    faces.push_back(face);
    return true;
  }
  const auto farthest = std::min_element(
      faces.begin(), faces.end(), [](const Face &a, const Face &b) {
        return a.polygon.depth < b.polygon.depth;
      });
  if (farthest != faces.end() && face.polygon.depth > farthest->polygon.depth)
    *farthest = face;
  return false;
}

// `faces` is sorted far to near. Returns the index of the first face to paint
// so the nearest faces fit `budget` on-surface pixels (clippedFacePixels);
// every face before it is farther and is left out. `pixels` receives the
// admitted total.
template <typename Faces>
size_t firstFaceWithinBudget(const Faces &faces, int width, int height,
                             size_t budget, size_t &pixels) {
  pixels = 0;
  size_t first = faces.size();
  while (first > 0) {
    const size_t area =
        clippedFacePixels(faces[first - 1].polygon, width, height);
    if (pixels + area > budget)
      break;
    pixels += area;
    --first;
  }
  return first;
}

// Terrain and lighting are sampled within the same original height cell.
template <typename Cancel>
bool drawTintedFace(map_surface::Rgb565Surface surface,
                    const SurfacePolygon &polygon,
                    const Grid &terrain, const ShadeGrid *fineShade,
                    int cellX, int cellY, int minY, int maxY, Cancel cancelled,
                    size_t *filledPixels = nullptr) {
  struct Intersection {
    float x;
    float u;
    float v;
    float depthScale;
  };
  const auto &vertices = polygon.vertices;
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
    std::array<Intersection, 5> intersections;
    size_t count = 0;
    for (size_t i = 0; i < polygon.count; ++i) {
      const size_t next = (i + 1) % polygon.count;
      const size_t lower = vertices[i].y < vertices[next].y ? i : next;
      const size_t upper = lower == i ? next : i;
      const auto &a = vertices[lower];
      const auto &b = vertices[upper];
      if (y <= a.y || y > b.y)
        continue;
      const float t = float(y - a.y) / (b.y - a.y);
      const Intersection hit{
          lerp(a.x, b.x, t),
          lerp(a.u * a.depthScale, b.u * b.depthScale, t),
          lerp(a.v * a.depthScale, b.v * b.depthScale, t),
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
      if (filledPixels)
        *filledPixels += size_t(end - start);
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
