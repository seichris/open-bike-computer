#pragma once

#include "mapTerrainPalette.hpp"

#include <algorithm>
#include <cstddef>
#include <optional>
#include <utility>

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

// One crossing of a scanline with a polygon edge. Texture coordinates are
// pre-multiplied by depthScale for perspective-correct interpolation.
struct SpanEdge {
  float x;
  float u;
  float v;
  float depthScale;
};

// Calls onSpan(y, left, right, start, end) for every pixel span a face covers:
// rows minY + 1 through maxY on the surface, even-odd pairs of edge crossings,
// columns [start, end) clipped to the surface. drawTintedFace shades these
// spans and faceFillPixels counts them, so the budget measures the full source spans
// even when the navigation panel skips shading hidden pixels. Returns false when cancelled.
template <typename Cancel, typename OnSpan>
bool forEachFaceSpan(const SurfacePolygon &polygon, int width, int height,
                     int minY, int maxY, Cancel cancelled, OnSpan onSpan) {
  const auto &vertices = polygon.vertices;
  const auto lerp = [](float a, float b, float t) { return a + (b - a) * t; };
  const int lastRow = std::min(height - 1, maxY);
  for (int y = std::max(0, minY + 1); y <= lastRow; ++y) {
    if ((y & 15) == 0 && cancelled())
      return false;
    std::array<SpanEdge, 5> crossings;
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
      const SpanEdge hit{
          lerp(a.x, b.x, t),
          lerp(a.u * a.depthScale, b.u * b.depthScale, t),
          lerp(a.v * a.depthScale, b.v * b.depthScale, t),
          lerp(a.depthScale, b.depthScale, t)};
      size_t index = count++;
      while (index > 0 && hit.x < crossings[index - 1].x) {
        crossings[index] = crossings[index - 1];
        --index;
      }
      crossings[index] = hit;
    }
    for (size_t i = 0; i + 1 < count; i += 2) {
      const int start = std::max(0, int(crossings[i].x));
      const int end = std::min(width, int(crossings[i + 1].x));
      if (start < end)
        onSpan(y, crossings[i], crossings[i + 1], start, end);
    }
  }
  return true;
}

// The pixels drawTintedFace fills for a face. A polygon area cannot stand in:
// a projected cell can fold over itself on steep relief, its signed area then
// cancels its two lobes (3 pixels for a fold that fills 303), and a bounding
// box overstates a plain cell about 2x and grows when the map rotates.
// Adds the face's filled pixels to `filled`. Returns false, with a partial
// count, when `cancelled` asks to stop (checked as drawTintedFace does).
template <typename Cancel>
bool faceFillPixels(const SurfacePolygon &polygon, int width, int height,
                    Cancel cancelled, size_t &filled) {
  const ScreenBox box = screenBox(polygon);
  return forEachFaceSpan(polygon, width, height, box.minY, box.maxY, cancelled,
                         [&](int, const SpanEdge &, const SpanEdge &,
                             int start, int end) {
                           filled += size_t(end - start);
                         });
}

inline size_t faceFillPixels(const SurfacePolygon &polygon, int width,
                             int height) {
  size_t filled = 0;
  faceFillPixels(polygon, width, height, [] { return false; }, filled);
  return filled;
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
// so the nearest faces fit `budget` filled pixels (faceFillPixels); every face
// before it is farther and is left out. `pixels` receives the admitted total.
// Counting can take as long as a large face's scanlines, so `cancelled` is
// checked before every face and inside its spans, like drawing: it is the
// render worker's checkpoint (screen changes, shutdown, the watchdog
// heartbeat and its idle release). Returns nothing when cancelled.
template <typename Faces, typename Cancel>
std::optional<size_t> firstFaceWithinBudget(const Faces &faces, int width,
                                            int height, size_t budget,
                                            size_t &pixels, Cancel cancelled) {
  pixels = 0;
  size_t first = faces.size();
  while (first > 0) {
    if (cancelled())
      return std::nullopt;
    size_t area = 0;
    if (!faceFillPixels(faces[first - 1].polygon, width, height, cancelled,
                        area))
      return std::nullopt;
    if (pixels + area > budget)
      break;
    pixels += area;
    --first;
  }
  return first;
}

// A horizontal scene admits a terrain cell only when all four corners are
// inside its world square. Round the search outwards and leave exact edge
// decisions to the existing sceneContains test, including at block seams.
inline std::pair<int, int> sceneCellRange(double low, double high, int block) {
  const double base = double(block) * 4096;
  const auto clampIndex = [](double index) {
    return int(std::clamp(index, 0.0, double(SIDE - 1)));
  };
  return {clampIndex(std::floor((low - base) / STEP)),
          clampIndex(std::ceil((high - base) / STEP))};
}

// Conservative horizontal span of the centered, round AMOLED panel. The
// caller supplies the presentation safety margin. Round outwards at pixel edges.
struct RoundTerrainCrop {
  int centerX, centerY, radius;
  std::pair<int, int> rowSpan(int y) const {
    const int dy = std::abs(y - centerY);
    if (dy > radius)
      return {0, 0};
    const int half = int(std::ceil(std::sqrt(float(radius * radius - dy * dy))));
    return {centerX - half - 1, centerX + half + 2};
  }
};

// Terrain and lighting are sampled within the same original height cell.
template <typename Cancel>
bool drawTintedFace(map_surface::Rgb565Surface surface,
                    const SurfacePolygon &polygon,
                    const Grid &terrain, const ShadeGrid *fineShade,
                    int cellX, int cellY, int minY, int maxY, Cancel cancelled,
                    size_t *filledPixels = nullptr, uint16_t *owners = nullptr,
                    uint16_t cellId = 0, const RoundTerrainCrop *crop = nullptr) {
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
    return surfaceColor(value.height, value.shade);
  };

  // Shade the original polygon spans so adjacent lighting samples cannot open
  // gaps in the geometry when vertices round to screen pixels.
  return forEachFaceSpan(
      polygon, surface.width, surface.height, minY, maxY, cancelled,
      [&](int y, const SpanEdge &left, const SpanEdge &right, int start,
          int end) {
        if (owners)
          std::fill(owners + size_t(y) * surface.width + start,
                    owners + size_t(y) * surface.width + end, cellId);
        // Leave ownership complete for draped roads and label placement.
        // Keep the original sampling phase even at the circular panel edge.
        int first = start, stop = end;
        if (crop) {
          const auto span = crop->rowSpan(y);
          const int visibleStart = std::max(start, span.first);
          const int visibleEnd = std::min(end, span.second);
          if (visibleStart >= visibleEnd)
            return;
          first = start + ((visibleStart - start) / sampleWidth) * sampleWidth;
          const int groups = (visibleEnd - start + sampleWidth - 1) / sampleWidth;
          stop = std::min(end, start + groups * sampleWidth);
        }
        if (filledPixels)
          *filledPixels += size_t(stop - first);
        uint16_t *row = surface.row(y);
        const float inverseWidth = 1 / (right.x - left.x);
        for (int x = first; x < stop; x += sampleWidth) {
          const int next = std::min(x + sampleWidth, end);
          const float t = std::clamp(((x + next) * .5f - left.x) * inverseWidth, 0.f, 1.f);
          const float scale = lerp(left.depthScale, right.depthScale, t);
          const float u = std::clamp(lerp(left.u, right.u, t) / scale, 0.f, 1.f);
          const float v = std::clamp(lerp(left.v, right.v, t) / scale, 0.f, 1.f);
          std::fill(row + x, row + next, sampleColor(u, v));
        }
      });
}
} // namespace map_terrain
