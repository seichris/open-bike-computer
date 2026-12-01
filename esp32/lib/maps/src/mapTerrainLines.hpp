#pragma once

#include "../../utils/src/line_rasterizer.hpp"
#include "mapCamera.hpp"
#include "mapLabelLayout.hpp"
#include "mapRouteGeometry.hpp"
#include "mapTerrain.hpp"
#include <bitset>

namespace map_terrain {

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

  void admit(uint16_t id) { admitted_.set(id - 1); }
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
          if (!admitted_.test(cell - 1))
            continue;
          const auto screen = [&](auto world) { return project(grid, world); };
          drapeCellSegment(
              start, end, screen(start), screen(end), screen,
              [&](auto p, auto q) {
                if (stopped)
                  return;
                painted |= stroke(
                    cell, road, ink,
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
  std::bitset<cellCount> admitted_;
  MapLabelLayoutVector<Tag> tags_;
  bool tagsFull_ = false;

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
  bool stroke(uint16_t cell, const void *road, uint16_t ink, int width,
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
    uint16_t id = 0;
    for (int u = int(std::round(x)); u <= int(std::round(endX)); ++u) {
      if ((u & 63) == 0 && cancelled())
        break;
      const int center = int(std::round(y + (u - x) * slope));
      for (int v = center - (span - 1) / 2; v <= center + span / 2; ++v) {
        const int px = steep ? v : u, py = steep ? u : v;
        if (!color_.contains(px, py))
          continue;
        auto &owner = owners_[size_t(py) * color_.width + px];
        if ((owner > cellCount ? tags_[owner - cellCount - 1].cell : owner) !=
            cell)
          continue;
        color_.row(py)[px] = ink;
        if (!id)
          id = tag(cell, road);
        if (owner != id)
          owner = id;
      }
    }
    return id != 0;
  }
};
} // namespace map_terrain
