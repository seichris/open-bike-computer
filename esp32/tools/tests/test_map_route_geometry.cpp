#include "../../lib/maps/src/mapRouteGeometry.hpp"

#include <cassert>
#include <cmath>
#include <iostream>
#include <optional>
#include <utility>
#include <vector>

int main() {
  using map_transform::WorldPoint;
  const std::vector<WorldPoint> route = {
      {0.0, 0.0}, {10.0, 0.0}, {20.0, 0.0}, {30.0, 10.0}};
  const WorldPoint current{15.0, 2.0};
  const auto match = map_route_geometry::closestSegment(
      current, route.size(), [&](size_t index) { return route[index]; });
  assert(match.valid);
  assert(match.index == 1);
  assert(std::fabs(match.fraction - 0.5) < 1e-9);
  assert(std::fabs(match.projected.x - 15.0) < 1e-9);
  assert(std::fabs(match.projected.y) < 1e-9);

  std::vector<WorldPoint> anchored;
  const size_t emitted = map_route_geometry::emitAnchored(
      current, route.size(), [&](size_t index) { return route[index]; },
      [&](WorldPoint point) { anchored.push_back(point); });
  assert(emitted == 4);
  assert(anchored.front().x == current.x && anchored.front().y == current.y);
  assert(std::fabs(anchored[1].x - 15.0) < 1e-9);
  assert(std::fabs(anchored[1].y) < 1e-9);
  assert(anchored[2].x == 20.0 && anchored[2].y == 0.0);

  // A rider fix a few metres off the route must connect to the projected
  // route position before following the route, rather than drawing a
  // diagonal shortcut to the next vertex.
  assert(anchored.size() == 4);
  assert(anchored[3].x == 30.0 && anchored[3].y == 10.0);

  const std::vector<WorldPoint> loop = {
      {0, 0}, {20, 0}, {20, 0}, {0, 0}, {0, 0}, {0, 20}};
  anchored.clear();
  map_route_geometry::emitAnchored(
      {0, 0}, loop.size(), [&](size_t i) { return loop[i]; },
      [&](WorldPoint p) { anchored.push_back(p); });
  assert(anchored.size() == 4);
  assert(anchored[1].x == 20 && anchored[2].x == 0 && anchored[2].y == 0);
  assert(anchored[3].x == 0 && anchored[3].y == 20);

  assert(!map_route_geometry::closestSegment(
              current, 1, [&](size_t index) { return route[index]; })
              .valid);
  // A route laid on 128-unit terrain cells is cut at every grid line, so its
  // elevation can be sampled where the drawn surface bends (review 3DN-004:
  // a 256-unit segment over a dip floated 30 px when only its ends were
  // raised).
  {
    using map_transform::WorldPoint;
    std::vector<std::pair<WorldPoint, WorldPoint>> pieces;
    const auto collect = [&](WorldPoint from, WorldPoint to) {
      pieces.emplace_back(from, to);
    };
    assert(map_route_geometry::forEachGridPiece({896, 1280}, {1152, 1280}, 128, collect) == 2);
    assert(pieces.size() == 2 && pieces[0].second.x == 1024 && pieces[1].first.x == 1024);
    assert(pieces[0].first.x == 896 && pieces[1].second.x == 1152);
    // Diagonal: crossings of x and y lines in order, contiguous, ending at b.
    pieces.clear();
    const WorldPoint start{10, 20}, end{-300, 410};
    const size_t count = map_route_geometry::forEachGridPiece(start, end, 128, collect);
    assert(count == pieces.size() && count == 7);
    assert(pieces.front().first.x == start.x && pieces.back().second.y == end.y);
    for (size_t i = 0; i + 1 < pieces.size(); ++i) {
      assert(pieces[i].second.x == pieces[i + 1].first.x);
      assert(pieces[i].second.y == pieces[i + 1].first.y);
    }
    // Every piece lies within the cell that holds its midpoint.
    for (const auto &piece : pieces) {
      const double cellX = std::floor((piece.first.x + piece.second.x) / 2 / 128) * 128;
      const double cellY = std::floor((piece.first.y + piece.second.y) / 2 / 128) * 128;
      for (const WorldPoint point : {piece.first, piece.second}) {
        assert(point.x >= cellX - 1e-6 && point.x <= cellX + 128 + 1e-6);
        assert(point.y >= cellY - 1e-6 && point.y <= cellY + 128 + 1e-6);
      }
    }
    // A segment inside one cell, a zero-length one, and no step: one piece.
    pieces.clear();
    assert(map_route_geometry::forEachGridPiece({5, 5}, {100, 90}, 128, collect) == 1);
    assert(map_route_geometry::forEachGridPiece({5, 5}, {5, 5}, 128, collect) == 1);
    assert(map_route_geometry::forEachGridPiece({0, 0}, {1000, 0}, 0, collect) == 1);
    // A segment that starts and ends on grid lines is not padded with empty
    // pieces.
    pieces.clear();
    assert(map_route_geometry::forEachGridPiece({128, 0}, {384, 0}, 128, collect) == 2);
    for (const auto &piece : pieces)
      assert(piece.second.x - piece.first.x == 128);
  }
  // Within one cell the drawn surface can still bend; a piece is halved while
  // its projected midpoint is off its chord (review 3DN-004: a saddle put a
  // cell's diagonal 14 px off the ground).
  {
    using map_route_geometry::ScreenPosition;
    using map_transform::WorldPoint;
    std::vector<std::pair<WorldPoint, WorldPoint>> pieces;
    const auto collect = [&](WorldPoint from, WorldPoint to) {
      pieces.emplace_back(from, to);
    };
    const auto flat = [](WorldPoint w) -> std::optional<ScreenPosition> {
      return ScreenPosition{w.x * 0.5, 300 - w.y * 0.25};
    };
    assert(map_route_geometry::forEachRefinedPiece({0, 0}, {128, 128}, flat, 1.5, 4, collect) == 1);
    // A saddle: height (and so screen row) varies with x * y inside the cell.
    const auto saddle = [](WorldPoint w) -> std::optional<ScreenPosition> {
      const double u = w.x / 128, v = w.y / 128;
      return ScreenPosition{w.x * 0.5, 300 - w.y * 0.25 + 60 * (u - 0.5) * (v - 0.5) * 4};
    };
    pieces.clear();
    const size_t count =
        map_route_geometry::forEachRefinedPiece({0, 0}, {128, 128}, saddle, 1.5, 4, collect);
    assert(count == pieces.size() && count > 1 && count <= 16);
    assert(pieces.front().first.x == 0 && pieces.back().second.x == 128);
    for (size_t i = 0; i + 1 < pieces.size(); ++i)
      assert(pieces[i].second.x == pieces[i + 1].first.x &&
             pieces[i].second.y == pieces[i + 1].first.y);
    for (const auto &piece : pieces) {
      const WorldPoint middle{(piece.first.x + piece.second.x) / 2,
                              (piece.first.y + piece.second.y) / 2};
      const auto a = *saddle(piece.first), b = *saddle(piece.second), m = *saddle(middle);
      const double error = map_route_geometry::distanceToSegment(m, a, b);
      const bool deepest = std::fabs(piece.second.x - piece.first.x) <= 128.0 / 16 + 1e-9;
      assert(error <= 1.5 || deepest);
    }
    // The whole diagonal's midpoint sat 60 px off its chord; now none does.
    // A point that cannot be projected leaves its piece whole.
    pieces.clear();
    const auto hidden = [](WorldPoint w) -> std::optional<ScreenPosition> {
      if (w.x > 100) return std::nullopt;
      return ScreenPosition{w.x, 1000 + w.x * w.x};
    };
    assert(map_route_geometry::forEachRefinedPiece({0, 0}, {128, 128}, hidden, 1.5, 4, collect) == 1);
    // With no refinements allowed, a piece is never split.
    assert(map_route_geometry::forEachRefinedPiece({0, 0}, {128, 128}, saddle, 1.5, 0, collect) == 1);
    // Perspective (PR bot, 3DN-005): a flat piece receding from 100 to 228
    // units ahead projects as y = 20000 / z. The line stays straight while its
    // midpoint slides about 22 px along it, which must not split it.
    const auto perspective = [](WorldPoint w) -> std::optional<ScreenPosition> {
      return ScreenPosition{297 + 3000 * w.x / w.y, 20000 / w.y};
    };
    {
      const auto a = *perspective({0, 100}), b = *perspective({0, 228});
      const auto m = *perspective({0, 164});
      assert(std::fabs(m.y - (a.y + b.y) / 2) > 20);
    }
    assert(map_route_geometry::forEachRefinedPiece({0, 100}, {0, 228}, perspective, 1.5, 4, collect) == 1);
    assert(map_route_geometry::forEachRefinedPiece({-40, 100}, {60, 228}, perspective, 1.5, 4, collect) == 1);
    // A crest straight ahead: every point stays on one screen column, but the
    // raised midpoint lands above both ends, past the drawn segment. It must
    // split so the line reaches the crest.
    const auto crest = [](WorldPoint w) -> std::optional<ScreenPosition> {
      const double u = w.y / 128;
      return ScreenPosition{297, 300 - 40 * u - 120 * u * (1 - u)};
    };
    pieces.clear();
    assert(map_route_geometry::forEachRefinedPiece({0, 0}, {0, 128}, crest, 1.5, 4, collect) > 1);
    double highest = 1e9;
    for (const auto &piece : pieces)
      highest = std::min({highest, crest(piece.first)->y, crest(piece.second)->y});
    assert(highest < crest({0, 64})->y + 1.5);
    // distanceToSegment measures to the nearest point of the segment.
    assert(map_route_geometry::distanceToSegment({5, 5}, {0, 0}, {10, 0}) == 5);
    assert(map_route_geometry::distanceToSegment({13, 4}, {0, 0}, {10, 0}) == 5);
    assert(map_route_geometry::distanceToSegment({3, 4}, {0, 0}, {0, 0}) == 5);
  }
  std::cout << "map route geometry tests passed\n";
  return 0;
}
