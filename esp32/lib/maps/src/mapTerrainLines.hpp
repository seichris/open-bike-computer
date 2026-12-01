#pragma once

#include "../../utils/src/line_rasterizer.hpp"
#include "mapCamera.hpp"
#include "mapContourFormat.hpp"
#include "mapLabelLayout.hpp"
#include "mapRouteGeometry.hpp"
#include "mapTerrainSurface.hpp"

namespace map_terrain {

// Reserve enough work for the largest legal contour. Keep complete records
// in the existing index/distance priority order, including shorter records
// that still fit after an expensive one is skipped.
template <typename Record, typename SegmentCount>
size_t retainContourRecords(Record *records, size_t count,
                            const SegmentCount &segmentCount) {
  size_t remaining = map_contour_format::kMaximumRecordPoints - 1;
  size_t selected = 0;
  for (size_t i = 0; i < count; ++i) {
    const size_t segments = segmentCount(records[i]);
    if (segments <= remaining) {
      records[selected++] = records[i];
      remaining -= segments;
    }
  }
  return selected;
}

// Inside one bilinear height cell a diagonal may bend over a saddle. Split
// only when the projected midpoint strays from the segment: perspective alone
// moves it along a straight road. The stroke needs both projected endpoints
// (including depth for width), so carry them through the refinement.
template <typename Project, typename Emit>
void drapeCellSegment(map_transform::WorldPoint a, map_transform::WorldPoint b,
                      map_projection::ProjectedPoint p,
                      map_projection::ProjectedPoint q, const Project &project,
                      const Emit &emit, unsigned depth = 0) {
  if (!p.valid || !q.valid)
    return;
  if (depth < 4) {
    const map_transform::WorldPoint middle{(a.x + b.x) * .5, (a.y + b.y) * .5};
    const auto m = project(middle);
    if (!m.valid)
      return;
    if (map_route_geometry::distanceToSegment({m.x, m.y}, {p.x, p.y},
                                              {q.x, q.y}) > 1.25) {
      drapeCellSegment(a, middle, p, m, project, emit, depth + 1);
      drapeCellSegment(middle, b, m, q, project, emit, depth + 1);
      return;
    }
  }
  emit(p, q);
}

// Each painted terrain span records its owning block/cell. A road stroke may
// only change pixels owned by its ground cell. For names, a tagged pixel also
// identifies the actual road still visible there after all strokes are drawn.
class LineSurface {
public:
  static constexpr unsigned cellsPerAxis = SIDE - 1;
  static constexpr unsigned cellsPerBlock = cellsPerAxis * cellsPerAxis;
  static constexpr unsigned maxBlocks = 4;
  static constexpr unsigned cellCount = maxBlocks * cellsPerBlock;
  static constexpr uint16_t cellId(unsigned block, unsigned x, unsigned y) {
    return 1 + block * cellsPerBlock + y * cellsPerAxis + x;
  }

  LineSurface(map_surface::Rgb565Surface color, uint16_t *owners,
              const map_projection::Projection &projection, int origin,
              double heightScale)
      : color_(color), owners_(owners), projection_(projection),
        origin_(origin), heightScale_(heightScale) {}

  void admit(uint16_t id, const SurfacePolygon &polygon, const Grid &grid) {
    grids_[(id - 1) / cellsPerBlock] = &grid;
    // Two convex neighbors of the same winding meet at their shared edge.
    // Opposite windings can overlap at a ridge, so only their own strokes
    // may ink them. Concave or degenerate faces are also kept isolated.
    unsigned winding = 0;
    for (size_t i = 0; i < polygon.count; ++i) {
      const auto &a = polygon.vertices[i],
                 &b = polygon.vertices[(i + 1) % polygon.count],
                 &c = polygon.vertices[(i + 2) % polygon.count];
      const int32_t cross =
          int32_t(b.x - a.x) * (c.y - b.y) - int32_t(b.y - a.y) * (c.x - b.x);
      if (cross)
        winding |= cross > 0 ? 1u : 2u;
    }
    const unsigned index = id - 1;
    winding_[index / 4] |= (winding ? winding : 3u) << (2 * (index % 4));
  }
  bool hasNamedStrokes() const { return !tags_.empty(); }

  map_projection::ProjectedPoint
  project(const Grid &grid, map_transform::WorldPoint world) const {
    Node node{};
    if (!grid.sample(world.x, world.y, node))
      return {};
    auto ground = projection_.groundForWorld(world);
    // Re-expressing a clipped world endpoint at full Mercator coordinates
    // can move it a fraction of a pixel behind the camera plane.
    const double plane = projection_.nearPlaneForward();
    if (projection_.isBirdsEye() && ground.forward < plane &&
        ground.forward >= plane - 1e-7)
      ground.forward = plane;
    return projectHeight(projection_.projectGround(ground),
                         (node.height - origin_) * heightScale_);
  }

  template <typename Cancel>
  bool segment(unsigned block, const Grid &grid, map_transform::WorldPoint a,
               map_transform::WorldPoint b, uint16_t ink, uint8_t baseWidth,
               const void *road, Cancel cancelled,
               uint32_t *visibleSegments = nullptr) {
    if (!clipToCamera(a, b))
      return !cancelled();
    bool stopped = false, painted = false;
    const auto checkpoint = [&] {
      if (!stopped)
        stopped = cancelled();
      return stopped;
    };
    map_route_geometry::forEachGridPiece(a, b, STEP, [&](auto start, auto end) {
      if (checkpoint())
        return;
      const double x = ((start.x + end.x) * .5 - grid.bx * 4096.) / STEP;
      const double y = ((start.y + end.y) * .5 - grid.by * 4096.) / STEP;
      if (x < 0 || x > cellsPerAxis || y < 0 || y > cellsPerAxis)
        return;
      // A segment on a grid edge can ink the two adjacent drawn cells.
      const int lastX = std::min(int(x), int(cellsPerAxis) - 1);
      const int lastY = std::min(int(y), int(cellsPerAxis) - 1);
      for (int cy = std::max(0, int(std::ceil(y)) - 1); cy <= lastY; ++cy) {
        for (int cx = std::max(0, int(std::ceil(x)) - 1); cx <= lastX; ++cx) {
          const auto cell = cellId(block, cx, cy);
          if (!winding(cell))
            continue;
          auto cells = neighborhood(block, cx, cy, cell);
          const auto screen = [&](auto world) { return project(grid, world); };
          drapeCellSegment(
              start, end, screen(start), screen(end), screen,
              [&](auto p, auto q) {
                if (stopped)
                  return;
                painted |= stroke(
                    cells, road, ink,
                    projection_.scaledLineWidth(
                        baseWidth, (p.depthScale + q.depthScale) * .5, 24),
                    p, q, checkpoint);
              });
        }
      }
    });
    if (painted && visibleSegments)
      ++*visibleSegments;
    return !stopped;
  }

  map_camera::LabelSegment label(const Grid &grid, const void *road,
                                 map_transform::WorldPoint a,
                                 map_transform::WorldPoint b, float textWidth,
                                 bool followRoad) const {
    // The map builder assigns candidates by their midpoint, so their ends
    // can lie in another block or behind the camera. Keep the drawable span.
    const double ox = grid.bx * 4096., oy = grid.by * 4096.;
    float ax = a.x - ox, ay = a.y - oy, bx = b.x - ox, by = b.y - oy;
    if (!line_rasterizer::detail::clipLine(ax, ay, bx, by, 0, 0, 4096, 4096))
      return {};
    a = {ox + ax, oy + ay};
    b = {ox + bx, oy + by};
    if (!clipToCamera(a, b))
      return {};
    const map_transform::WorldPoint center{(a.x + b.x) * .5, (a.y + b.y) * .5};
    const auto mid = project(grid, center);
    if (!mid.valid ||
        !color_.contains(int(std::round(mid.x)), int(std::round(mid.y))))
      return {};
    const auto endpoint = [&](map_transform::WorldPoint w) {
      auto pt = project(grid, w);
      for (int i = 0; i < 4 && !pt.valid; ++i) {
        w = {(w.x + center.x) * .5, (w.y + center.y) * .5};
        pt = project(grid, w);
      }
      return pt;
    };
    const auto p = endpoint(a), q = endpoint(b);
    if (!p.valid || !q.valid)
      return {};
    const double len = std::hypot(q.x - p.x, q.y - p.y);
    if (len < textWidth + 12 ||
        textWidth > std::hypot(color_.width, color_.height))
      return {};
    // Long candidates may cross the camera's scale cap or another slope.
    // Orient the glyphs along the street here, where the name is placed.
    const double wx = b.x - a.x, wy = b.y - a.y;
    const double fraction = std::min(.5, .25 * STEP / std::hypot(wx, wy));
    const auto left =
        endpoint({center.x - wx * fraction, center.y - wy * fraction});
    const auto right =
        endpoint({center.x + wx * fraction, center.y + wy * fraction});
    const double dx = right.x - left.x, dy = right.y - left.y;
    const double tangent = std::hypot(dx, dy);
    if (!left.valid || !right.valid || tangent < 1e-6)
      return {};
    const auto anchor = roadPixel(road, mid.x, mid.y, 5);
    if (!anchor)
      return {};
    // Require a visible street under the text run, including both ends.
    // The pack supplies nearly straight candidate chords. Reject candidates
    // bent too far by relief or interrupted by a nearer ridge.
    const int steps = std::max(1, int(std::ceil(textWidth / 4)));
    for (int i = 0; i <= steps; ++i) {
      const double t = (double(i) / steps - .5) * textWidth / tangent;
      if (!roadPixel(road, anchor->x + dx * t, anchor->y + dy * t, 2))
        return {};
    }
    double angle = followRoad ? std::atan2(dy, dx) : 0;
    if (angle > map_presentation::kPi / 2)
      angle -= map_presentation::kPi;
    if (angle < -map_presentation::kPi / 2)
      angle += map_presentation::kPi;
    return {anchor->x, anchor->y, angle, len, true};
  }

  // Cull candidates before spending the bounded contour slots. Elevation
  // only changes screen Y, so the near plane and lateral bounds are safe
  // even for a cliff. Keep large records spanning any admitted DEM cell.
  bool visibleBounds(unsigned block, const Grid &grid, int x0, int y0, int x1,
                     int y1) const {
    double far = -1e30, left = 1e30, right = -1e30;
    for (int y : {y0, y1})
      for (int x : {x0, x1}) {
        const auto g = projection_.groundForWorld(
            {grid.bx * 4096. + x, grid.by * 4096. + y});
        far = std::max(far, g.forward);
        left = std::min(left, g.lateral);
        right = std::max(right, g.lateral);
      }
    if (far < projection_.nearPlaneForward() ||
        projection_.projectGround({left, far}).x > color_.width + 2 ||
        projection_.projectGround({right, far}).x < -2)
      return false;
    for (int y = std::max(0, (y0 - 1) / int(STEP));
         y <= std::min(int(cellsPerAxis) - 1, y1 / int(STEP)); ++y)
      for (int x = std::max(0, (x0 - 1) / int(STEP));
           x <= std::min(int(cellsPerAxis) - 1, x1 / int(STEP)); ++x)
        if (winding(cellId(block, x, y)))
          return true;
    return false;
  }

  // Each selected text box must rest on one continuous patch of ground,
  // regardless of the screen orientation chosen for its glyphs. No glyph
  // or halo may spill across a ridge or a void beside the labeled road.
  bool supportsLabel(double cx, double cy, double width, double height,
                     double angle) const {
    const double cs = std::cos(angle), sn = std::sin(angle);
    SurfacePolygon box{};
    box.count = 4;
    for (unsigned i = 0; i < 4; ++i) {
      const double x = (i == 1 || i == 2 ? 1 : -1) * (width * .5 + 1);
      const double y = (i >= 2 ? 1 : -1) * (height * .5 + 1);
      const int px = std::lround(cx + x * cs - y * sn),
                py = std::lround(cy + x * sn + y * cs);
      if (!color_.contains(px, py))
        return false;
      box.vertices[i] = {int16_t(px), int16_t(py)};
    }
    const auto bounds = screenBox(box);
    int prevStart = 0, prevEnd = 0;
    bool valid = true;
    forEachFaceSpan(
        box, color_.width, color_.height, bounds.minY, bounds.maxY,
        [&] { return !valid; },
        [&](int y, auto, auto, int start, int end) {
          if (!valid)
            return;
          uint16_t left = 0;
          for (int x = start; x < end; ++x) {
            const auto here = groundCell(x, y);
            if (!here || (left && !continuous(left, here)) ||
                (x >= prevStart && x < prevEnd &&
                 !continuous(groundCell(x, y - 1), here))) {
              valid = false;
              break;
            }
            left = here;
          }
          prevStart = start;
          prevEnd = end;
        });
    return valid;
  }

private:
  struct Tag {
    uint16_t cell;
    const void *road;
  };
  map_surface::Rgb565Surface color_;
  uint16_t *owners_;
  const map_projection::Projection &projection_;
  int origin_;
  double heightScale_;
  std::array<uint8_t, cellCount / 4> winding_{};
  std::array<const Grid *, maxBlocks> grids_{};
  unsigned winding(uint16_t id) const {
    const unsigned index = id - 1;
    return (winding_[index / 4] >> (2 * (index % 4))) & 3;
  }
  struct InkCell {
    uint16_t id, tag;
  };
  struct Neighborhood {
    std::array<InkCell, 9> cells{};
    unsigned count = 0;
  };
  // Resolve edge neighbors in world-grid order, including across map blocks.
  // Packs sample shared boundary nodes independently. A discontinuous seam
  // must not carry ink, even when both faces have the same orientation.
  uint16_t neighbor(unsigned bi, int x, int y, int dx, int dy) const {
    const Grid &g = *grids_[bi];
    const int nx = x + dx, ny = y + dy;
    constexpr int side = cellsPerAxis;
    if (nx >= 0 && nx < side && ny >= 0 && ny < side)
      return cellId(bi, nx, ny);
    const int bx = (nx >= side) - (nx < 0), by = (ny >= side) - (ny < 0);
    for (unsigned other = 0; other < grids_.size(); ++other) {
      const Grid *next = grids_[other];
      if (!next || next->bx != g.bx + bx || next->by != g.by + by)
        continue;
      for (int yy = std::max(y, ny); yy <= std::min(y, ny) + 1; ++yy)
        for (int xx = std::max(x, nx); xx <= std::min(x, nx) + 1; ++xx)
          if (g.nodes[yy * SIDE + xx].height !=
              next->nodes[(yy - by * side) * SIDE + xx - bx * side].height)
            return 0;
      return cellId(other, nx - bx * side, ny - by * side);
    }
    return 0;
  }
  Neighborhood neighborhood(unsigned bi, int x, int y, uint16_t cell) const {
    Neighborhood result{};
    result.cells[result.count++] = {cell, 0};
    const unsigned orientation = winding(cell);
    if (orientation == 3)
      return result;
    bool horizontal[2]{}, vertical[2]{};
    const auto add = [&](int dx, int dy) {
      const uint16_t id = neighbor(bi, x, y, dx, dy);
      if (!id || winding(id) != orientation)
        return false;
      result.cells[result.count++] = {id, 0};
      return true;
    };
    for (int i = 0; i < 2; ++i) {
      horizontal[i] = add(2 * i - 1, 0);
      vertical[i] = add(0, 2 * i - 1);
    }
    for (int i = 0; i < 2; ++i)
      for (int j = 0; j < 2; ++j)
        if (horizontal[i] && vertical[j])
          add(2 * i - 1, 2 * j - 1);
    return result;
  }
  MapLabelLayoutVector<Tag> tags_;
  bool tagsFull_ = false;

  uint16_t groundCell(int x, int y) const {
    const auto owner = owners_[size_t(y) * color_.width + x];
    return owner > cellCount ? tags_[owner - cellCount - 1].cell : owner;
  }
  bool continuous(uint16_t a, uint16_t b) const {
    if (a == b)
      return true;
    if (!a || !b)
      return false;
    const unsigned ix = a - 1;
    const auto nearby = neighborhood(ix / cellsPerBlock, ix % cellsPerAxis,
                                     (ix / cellsPerAxis) % cellsPerAxis, a);
    for (unsigned i = 1; i < nearby.count; ++i)
      if (nearby.cells[i].id == b)
        return true;
    return false;
  }
  bool clipToCamera(map_transform::WorldPoint &a,
                    map_transform::WorldPoint &b) const {
    if (!projection_.isBirdsEye())
      return true;
    const double start = projection_.groundForWorld(a).forward;
    const double end = projection_.groundForWorld(b).forward;
    const double plane = projection_.nearPlaneForward();
    if (start < plane && end < plane)
      return false;
    if (start < plane || end < plane) {
      const double t = (plane - start) / (end - start);
      // Interpolate in world coordinates so grid-aligned roads stay on their
      // edge.
      const map_transform::WorldPoint clipped{a.x + (b.x - a.x) * t,
                                              a.y + (b.y - a.y) * t};
      (start < plane ? a : b) = clipped;
    }
    return true;
  }

  std::optional<map_route_geometry::ScreenPosition>
  roadPixel(const void *road, double x, double y, int radius) const {
    const int cx = int(std::round(x)), cy = int(std::round(y));
    std::optional<map_route_geometry::ScreenPosition> best;
    int nearest = radius * radius + 1;
    for (int yy = std::max(0, cy - radius);
         yy <= std::min<int32_t>(color_.height - 1, cy + radius); ++yy)
      for (int xx = std::max(0, cx - radius);
           xx <= std::min<int32_t>(color_.width - 1, cx + radius); ++xx) {
        const unsigned id = owners_[size_t(yy) * color_.width + xx];
        const int distance = (xx - cx) * (xx - cx) + (yy - cy) * (yy - cy);
        if (distance < nearest && id > cellCount &&
            tags_[id - cellCount - 1].road == road) {
          best = {double(xx), double(yy)};
          nearest = distance;
          if (!distance)
            return best;
        }
      }
    return best;
  }

  uint16_t tag(uint16_t cell, const void *road) {
    if (!road)
      return cell;
    if (!tags_.empty() && tags_.back().cell == cell &&
        tags_.back().road == road)
      return uint16_t(cellCount + tags_.size());
    // Bound optional label metadata independently of pack density. Roads
    // continue to paint after the name budget fills.
    if (tagsFull_ || tags_.size() >= 8192)
      return cell;
    try {
      tags_.push_back({cell, road});
    } catch (const std::bad_alloc &) {
      tagsFull_ = true;
      return cell;
    }
    return uint16_t(cellCount + tags_.size());
  }

  template <typename Cancel>
  bool stroke(Neighborhood &allowed, const void *road, uint16_t ink, int width,
              map_projection::ProjectedPoint p,
              map_projection::ProjectedPoint q, const Cancel &cancelled) {
    float x = p.x, y = p.y, endX = q.x, endY = q.y;
    if (!line_rasterizer::detail::clipLine(x, y, endX, endY, -width, -width,
                                           color_.width - 1 + width,
                                           color_.height - 1 + width))
      return false;
    // Sweep perpendicular spans along the major axis; no unbounded walks
    // through points outside the raster and no repeated width-squared stamps.
    const bool steep = std::abs(endY - y) > std::abs(endX - x);
    if (steep) {
      std::swap(x, y);
      std::swap(endX, endY);
    }
    if (x > endX) {
      std::swap(x, endX);
      std::swap(y, endY);
    }
    const float slope = endX > x ? (endY - y) / (endX - x) : 0;
    const int span =
        std::max(1, int(std::round(width * std::sqrt(1 + slope * slope))));
    bool painted = false;
    for (int u = int(std::round(x)); u <= int(std::round(endX)); ++u) {
      if ((u & 63) == 0 && cancelled())
        break;
      const int center = int(std::round(y + (u - x) * slope));
      for (int v = center - (span - 1) / 2; v <= center + span / 2; ++v) {
        const int px = steep ? v : u, py = steep ? u : v;
        if (!color_.contains(px, py))
          continue;
        auto &owner = owners_[size_t(py) * color_.width + px];
        if (!owner)
          continue;
        const auto ground =
            owner > cellCount ? tags_[owner - cellCount - 1].cell : owner;
        for (unsigned i = 0; i < allowed.count; ++i) {
          auto &target = allowed.cells[i];
          if (target.id != ground)
            continue;
          color_.row(py)[px] = ink;
          if (!target.tag)
            target.tag = tag(ground, road);
          owner = target.tag;
          painted = true;
          break;
        }
      }
    }
    return painted;
  }
};
} // namespace map_terrain
