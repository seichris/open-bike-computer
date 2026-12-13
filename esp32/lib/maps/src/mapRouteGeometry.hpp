/**
 * @file mapRouteGeometry.hpp
 * @brief Pure helpers for anchoring a live route at the presented rider pose.
 */

#pragma once

#include "mapTransform.hpp"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <limits>
#include <optional>

namespace map_route_geometry {

struct SegmentMatch {
  bool valid = false;
  size_t index = 0;
  double fraction = 0.0;
  map_transform::WorldPoint projected{};
  double distanceSquared = std::numeric_limits<double>::max();
};

template <typename PointAt>
SegmentMatch closestSegment(map_transform::WorldPoint current, size_t count,
                            PointAt pointAt) {
  SegmentMatch best;
  if (count < 2)
    return best;
  for (size_t index = 0; index + 1 < count; ++index) {
    const auto start = pointAt(index);
    const auto end = pointAt(index + 1);
    const double dx = end.x - start.x;
    const double dy = end.y - start.y;
    const double lengthSquared = dx * dx + dy * dy;
    if (!(lengthSquared > 0.0))
      continue;
    const double fraction = std::max(
        0.0, std::min(1.0, ((current.x - start.x) * dx +
                            (current.y - start.y) * dy) /
                               lengthSquared));
    const map_transform::WorldPoint projected = {
        start.x + fraction * dx, start.y + fraction * dy};
    const double offsetX = current.x - projected.x;
    const double offsetY = current.y - projected.y;
    const double distanceSquared = offsetX * offsetX + offsetY * offsetY;
    if (!best.valid || distanceSquared < best.distanceSquared) {
      best = {true, index, fraction, projected, distanceSquared};
    }
  }
  return best;
}

/**
 * Emits a route whose first point is exactly the current presented position,
 * followed by the forward geometry after the nearest segment.  The current
 * point is intentionally not snapped to a stale coarse vertex: it is the same
 * world coordinate used by the marker and presentation transform.
 */
template <typename PointAt, typename Emit>
size_t emitAnchored(map_transform::WorldPoint current, size_t count,
                    PointAt pointAt, Emit emit) {
  const SegmentMatch match = closestSegment(current, count, pointAt);
  if (!match.valid)
    return 0;
  size_t emitted = 0;
  emit(current);
  ++emitted;

  // Keep the live rider attached to the route even when the GPS fix is a
  // little off the polyline (which is common after a coordinate-space
  // conversion or during a fresh fix).  Omitting this point makes the first
  // segment run directly from the off-route rider to the next vertex, which
  // visibly skews the blue line across nearby roads.  The projection is in
  // the same Web-Mercator world space as the route, so inserting it preserves
  // the route's actual direction before continuing with forward vertices.
  constexpr double kProjectionEqualitySquared = 1e-12;
  const double projectionDeltaX = match.projected.x - current.x;
  const double projectionDeltaY = match.projected.y - current.y;
  if (projectionDeltaX * projectionDeltaX +
          projectionDeltaY * projectionDeltaY >
      kProjectionEqualitySquared) {
    emit(match.projected);
    ++emitted;
  }

  auto previous = match.projected;
  for (size_t index = match.index + 1; index < count; ++index) {
    const auto next = pointAt(index);
    const double deltaX = next.x - previous.x;
    const double deltaY = next.y - previous.y;
    if (deltaX * deltaX + deltaY * deltaY <=
        kProjectionEqualitySquared)
      continue;
    emit(next);
    previous = next;
    ++emitted;
  }
  return emitted;
}

// Splits the segment a-b where it crosses the lines x = k * step and
// y = k * step, and calls emit(from, to) for each piece in order. A route laid
// on terrain sampled at those grid nodes can then follow the surface: raising
// only a long segment's endpoints would draw it straight over a valley. With
// step <= 0 the segment is emitted whole. Returns the number of pieces.
template <typename Emit>
size_t forEachGridPiece(map_transform::WorldPoint a, map_transform::WorldPoint b,
                        double step, Emit emit) {
  const double dx = b.x - a.x;
  const double dy = b.y - a.y;
  if (!(step > 0.0) || (dx == 0.0 && dy == 0.0)) {
    emit(a, b);
    return 1;
  }
  // Fractions along a-b of the next x and y grid line crossings.
  const auto firstCrossing = [step](double from, double delta) {
    if (delta == 0.0)
      return std::numeric_limits<double>::infinity();
    const double line = delta > 0.0 ? (std::floor(from / step) + 1.0) * step
                                     : (std::ceil(from / step) - 1.0) * step;
    return (line - from) / delta;
  };
  const double xIncrement = dx == 0.0 ? std::numeric_limits<double>::infinity()
                                      : step / std::fabs(dx);
  const double yIncrement = dy == 0.0 ? std::numeric_limits<double>::infinity()
                                      : step / std::fabs(dy);
  double nextX = firstCrossing(a.x, dx);
  double nextY = firstCrossing(a.y, dy);
  double previous = 0.0;
  map_transform::WorldPoint from = a;
  size_t pieces = 0;
  // Cut slightly short of 1 so a crossing that lands on b does not emit an
  // empty final piece.
  constexpr double kEnd = 1.0 - 1e-9;
  while (true) {
    const double next = std::min(nextX, nextY);
    if (!(next < kEnd))
      break;
    if (next > previous) {
      const map_transform::WorldPoint to{a.x + dx * next, a.y + dy * next};
      emit(from, to);
      ++pieces;
      from = to;
      previous = next;
    }
    if (nextX <= next)
      nextX += xIncrement;
    if (nextY <= next)
      nextY += yIncrement;
  }
  emit(from, b);
  return pieces + 1;
}

struct ScreenPosition {
  double x = 0.0;
  double y = 0.0;
};

// Distance from p to the segment a-b. Perspective keeps straight lines
// straight but slides a midpoint along its chord, so the distance to the
// chord's own midpoint would split flat, receding pieces for nothing. The
// segment, not the infinite line, also catches a midpoint pushed past an end,
// as over a crest straight ahead.
inline double distanceToSegment(ScreenPosition p, ScreenPosition a,
                                ScreenPosition b) {
  const double dx = b.x - a.x, dy = b.y - a.y;
  const double lengthSquared = dx * dx + dy * dy;
  const double t = lengthSquared > 0
                       ? std::clamp(((p.x - a.x) * dx + (p.y - a.y) * dy) /
                                        lengthSquared,
                                    0.0, 1.0)
                       : 0.0;
  return std::hypot(p.x - (a.x + dx * t), p.y - (a.y + dy * t));
}

namespace detail {
template <typename Screen, typename Emit>
size_t refinePiece(map_transform::WorldPoint a, map_transform::WorldPoint b,
                   const std::optional<ScreenPosition> &screenA,
                   const std::optional<ScreenPosition> &screenB, Screen &screen,
                   double tolerance, int depthLeft, Emit &emit) {
  if (depthLeft > 0 && screenA && screenB) {
    const map_transform::WorldPoint middle{(a.x + b.x) / 2, (a.y + b.y) / 2};
    const std::optional<ScreenPosition> screenMiddle = screen(middle);
    if (screenMiddle &&
        distanceToSegment(*screenMiddle, *screenA, *screenB) > tolerance)
      return refinePiece(a, middle, screenA, screenMiddle, screen, tolerance,
                         depthLeft - 1, emit) +
             refinePiece(middle, b, screenMiddle, screenB, screen, tolerance,
                         depthLeft - 1, emit);
  }
  emit(a, b);
  return 1;
}
} // namespace detail

// Halves the segment a-b while the screen position of its midpoint is more
// than `tolerance` pixels from the drawn segment between its ends' screen
// positions, at most `maxDepth` times, and calls emit(from, to) for each piece
// in order. Within one terrain cell the drawn surface still bends (a saddle
// put a cell's diagonal 14 px off the ground), which a grid split alone
// cannot follow. `screen(world)` returns the drawn position, or nothing where
// a point cannot be projected; such a piece is emitted whole.
template <typename Screen, typename Emit>
size_t forEachRefinedPiece(map_transform::WorldPoint a,
                           map_transform::WorldPoint b, Screen screen,
                           double tolerance, int maxDepth, Emit emit) {
  return detail::refinePiece(a, b, screen(a), screen(b), screen, tolerance,
                             maxDepth, emit);
}

} // namespace map_route_geometry
