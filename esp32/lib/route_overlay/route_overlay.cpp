/**
 * @file route_overlay.cpp
 * @brief Route overlay implementation for iOS route geometry rendering
 *
 * Parses compressed route data from BLE and renders as thick blue line
 * overlay on the vector map canvas.
 */

#include "route_overlay.hpp"

#ifndef FIRMWARE_DIAGNOSTICS
#define FIRMWARE_DIAGNOSTICS 1
#endif
#include "../ble_navigation/ble_navigation.hpp"
#include "../maps/src/mapTransform.hpp"
#include "../maps/src/mapRouteGeometry.hpp"
#include "../maps/src/mapPresentation.hpp"
#include "../utils/src/line_rasterizer.hpp"
#include "../maps/src/mapDetailRaster.hpp"
#include "../../utils/src/gpsMath.hpp"
#include <Arduino.h>
#include <algorithm>
#include <cfloat>
#include <cmath>
#include <cstring>
#include <optional>
#include <utility>

// Global instances
RouteOverlay routeOverlay;
RouteReferenceTrack routeReferenceTrack;

bool RouteOverlay::parseRouteData(const uint8_t *data, size_t len) try {
  // Only the explicit empty packet clears a route. Reject incomplete points
  // before replacing geometry that is already being displayed.
  if (len != 0 && (data == nullptr || len < 8 || (len - 8) % 4 != 0)) {
    return false;
  }
  const auto validCoordinate = [](int64_t lat, int64_t lon) {
    return lat >= -90'000'000 && lat <= 90'000'000 &&
           lon >= -180'000'000 && lon <= 180'000'000;
  };
  std::vector<GeoPoint, PsramAllocator<GeoPoint>> parsed;
  if (len >= 8) {
    parsed.reserve(1U + (len - 8U) / 4U);
    int32_t lat = 0;
    int32_t lon = 0;
    memcpy(&lat, data, 4);
    memcpy(&lon, data + 4, 4);
    if (!validCoordinate(lat, lon))
      return false;
    parsed.push_back({lat, lon});

    size_t offset = 8;
    while (offset + 4 <= len) {
      int16_t dLat = 0;
      int16_t dLon = 0;
      memcpy(&dLat, data + offset, 2);
      memcpy(&dLon, data + offset + 2, 2);
      const int64_t nextLat = static_cast<int64_t>(lat) + dLat;
      const int64_t nextLon = static_cast<int64_t>(lon) + dLon;
      if (!validCoordinate(nextLat, nextLon))
        return false;
      lat = static_cast<int32_t>(nextLat);
      lon = static_cast<int32_t>(nextLon);
      parsed.push_back({lat, lon});
      offset += 4;
    }
  }

  const size_t parsedCount = parsed.size();
  portENTER_CRITICAL(&routeMutex);
  points.swap(parsed);
  ++revisionCounter;
  portEXIT_CRITICAL(&routeMutex);

  Serial.printf("Route parsed: %u points from %u bytes\n",
                static_cast<unsigned>(parsedCount),
                static_cast<unsigned>(len));
  return true;
} catch (const std::bad_alloc &) {
  Serial.println("ROUTE_RESOURCE_REJECTED: preserving prior route");
  return false;
}

bool RouteOverlay::matchesRouteData(const uint8_t *data, size_t len) const {
  if (data == nullptr || len < 8 || (len - 8) % 4 != 0)
    return false;

  int32_t lat = 0;
  int32_t lon = 0;
  memcpy(&lat, data, 4);
  memcpy(&lon, data + 4, 4);
  portENTER_CRITICAL(&routeMutex);
  bool matches = points.size() == 1U + (len - 8U) / 4U;
  if (matches) {
    matches = points[0].lat == lat && points[0].lon == lon;
    for (size_t index = 1; matches && index < points.size(); ++index) {
      int16_t dLat = 0;
      int16_t dLon = 0;
      const size_t offset = 8U + (index - 1U) * 4U;
      memcpy(&dLat, data + offset, 2);
      memcpy(&dLon, data + offset + 2, 2);
      matches = static_cast<int64_t>(points[index].lat) -
                        points[index - 1].lat == dLat &&
                static_cast<int64_t>(points[index].lon) -
                        points[index - 1].lon == dLon;
    }
  }
  portEXIT_CRITICAL(&routeMutex);
  return matches;
}

void RouteOverlay::clear() {
  std::vector<GeoPoint, PsramAllocator<GeoPoint>> released;
  portENTER_CRITICAL(&routeMutex);
  points.swap(released);
  ++revisionCounter;
  portEXIT_CRITICAL(&routeMutex);
  Serial.println("Route overlay cleared");
}

bool RouteOverlay::hasRoute() const {
  portENTER_CRITICAL(&routeMutex);
  const bool result = points.size() >= 2;
  portEXIT_CRITICAL(&routeMutex);
  return result;
}

size_t RouteOverlay::getPointCount() const {
  portENTER_CRITICAL(&routeMutex);
  const size_t result = points.size();
  portEXIT_CRITICAL(&routeMutex);
  return result;
}

uint32_t RouteOverlay::revision() const {
  portENTER_CRITICAL(&routeMutex);
  const uint32_t result = revisionCounter;
  portEXIT_CRITICAL(&routeMutex);
  return result;
}

bool RouteOverlay::headingNear(double lat, double lon,
                               uint16_t &headingDeg) const {
  const RouteSnapshot route = snapshot();
  if (!route.hasRoute())
    return false;

  const double cosLat = cos(DEG2RAD(lat));
  double bestDistanceSq = DBL_MAX;
  size_t bestSegment = 0;
  for (size_t i = 0; i + 1 < route.count; ++i) {
    const double lat1 = route.points[i].lat / 1000000.0;
    const double lon1 = route.points[i].lon / 1000000.0;
    const double lat2 = route.points[i + 1].lat / 1000000.0;
    const double lon2 = route.points[i + 1].lon / 1000000.0;
    const double x1 = (lon1 - lon) * cosLat;
    const double y1 = lat1 - lat;
    const double x2 = (lon2 - lon) * cosLat;
    const double y2 = lat2 - lat;
    const double segX = x2 - x1;
    const double segY = y2 - y1;
    const double segLenSq = (segX * segX) + (segY * segY);
    if (segLenSq <= 0.0)
      continue;
    double t = -((x1 * segX) + (y1 * segY)) / segLenSq;
    t = std::max(0.0, std::min(1.0, t));
    const double closestX = x1 + (segX * t);
    const double closestY = y1 + (segY * t);
    const double distanceSq = (closestX * closestX) + (closestY * closestY);
    if (distanceSq < bestDistanceSq) {
      bestDistanceSq = distanceSq;
      bestSegment = i;
    }
  }
  if (bestDistanceSq == DBL_MAX)
    return false;

  const double segmentHeading =
      calcCourse(route.points[bestSegment].lat / 1000000.0,
                 route.points[bestSegment].lon / 1000000.0,
                 route.points[bestSegment + 1].lat / 1000000.0,
                 route.points[bestSegment + 1].lon / 1000000.0);
  headingDeg = static_cast<uint16_t>(round(segmentHeading)) % 360;
  return true;
}

#ifndef DEG2RAD
#define DEG2RAD(a) ((a) / (180.0 / M_PI))
#endif

void RouteOverlay::drawThickLine(uint16_t *buf, int32_t bufW, int32_t bufH,
                                 uint32_t stride, int16_t x1, int16_t y1,
                                 int16_t x2, int16_t y2, uint16_t color,
                                 int16_t thickness) {
  const uint8_t lineWidth =
      static_cast<uint8_t>(std::max<int16_t>(1, thickness));
  line_rasterizer::drawFilledLine(buf, bufW, bufH, stride, x1, y1, x2, y2,
                                  color, lineWidth);
}

namespace {
map_transform::WorldPoint routeWorldPoint(const GeoPoint &point) {
  const double lon = point.lon / 1000000.0;
  const double lat = point.lat / 1000000.0;
  return {DEG2RAD(lon) * EARTH_RADIUS,
          log(tan(DEG2RAD(lat) / 2.0 + M_PI / 4.0)) * EARTH_RADIUS};
}
}

RouteSnapshot RouteOverlay::snapshot() const {
  RouteSnapshot result;
  portENTER_CRITICAL(&routeMutex);
  result.revision = revisionCounter;
  result.count = static_cast<uint16_t>(
      std::min(points.size(), static_cast<size_t>(ROUTE_SNAPSHOT_MAX_POINTS)));
  for (uint16_t index = 0; index < result.count; ++index)
    result.points[index] = points[index];
  portEXIT_CRITICAL(&routeMutex);
  return result;
}

namespace {

template <typename Snapshot, typename DrawSegment>
void drawRouteSnapshotImpl(
    const Snapshot &snapshot,
    const map_projection::Projection &projection, uint8_t baseLineWidth,
    const map_transform::WorldPoint *presentedWorld,
    const RoutePresentationTransform *presentation, DrawSegment drawSegment,
    const map_transform::WorldPoint *world = nullptr) {
  if (snapshot.count < 2)
    return;

  constexpr size_t capacity =
      sizeof(snapshot.points) / sizeof(snapshot.points[0]);
  std::array<map_transform::WorldPoint, capacity + 1> path{};
  size_t pathCount = 0;
  const auto pointAt = [&](size_t index) {
    return world ? world[index] : routeWorldPoint(snapshot.points[index]);
  };
  if (presentedWorld != nullptr) {
    size_t storedCount = 0;
    (void)map_route_geometry::emitAnchored(
        *presentedWorld, snapshot.count, pointAt, [&](auto point) {
          if (storedCount < path.size())
            path[storedCount++] = point;
        });
    pathCount = storedCount;
  } else {
    pathCount = snapshot.count;
    for (size_t index = 0; index < pathCount; ++index)
      path[index] = pointAt(index);
  }
  if (pathCount < 2)
    return;

  const uint8_t width = static_cast<uint8_t>(
      std::max<int>(1, std::min<int>(48, baseLineWidth)));
  const auto present = [&](double x, double y) {
    if (presentation == nullptr)
      return map_presentation::ScreenPoint{x, y};
    const auto shown = map_presentation::presentFramePoint(
        {x, y},
        {presentation->inputPivotX, presentation->inputPivotY},
        {presentation->outputPivotX, presentation->outputPivotY},
        presentation->rotationRad);
    if (presentation->scale == 1.0)
      return shown;
    return map_presentation::ScreenPoint{
        presentation->outputPivotX +
            (shown.x - presentation->outputPivotX) * presentation->scale,
        presentation->outputPivotY +
            (shown.y - presentation->outputPivotY) * presentation->scale};
  };

  const bool raised = presentation && presentation->raiseForElevation;
  // Pixels a route piece's midpoint may sit off the surface before the piece
  // is halved, and how many halvings a piece may take (up to 16 pieces per
  // terrain cell).
  constexpr double kSurfaceTolerance = 1.5;
  constexpr int kSurfaceRefinements = 4;
  // The drawn position of a world point raised onto the surface, or nothing
  // behind the near plane.
  const auto screenOnSurface = [&](map_transform::WorldPoint world)
      -> std::optional<map_route_geometry::ScreenPosition> {
    const auto ground = projection.groundForWorld(world);
    if (projection.isBirdsEye() && ground.forward < projection.nearPlaneForward())
      return std::nullopt;
    const auto point = presentation->raiseForElevation(
        presentation->elevationContext, world, projection.projectGround(ground));
    if (!point.valid)
      return std::nullopt;
    return map_route_geometry::ScreenPosition{point.x, point.y};
  };
  const auto drawPiece = [&](map_transform::WorldPoint world1,
                             map_transform::WorldPoint world2) {
    auto ground1 = projection.groundForWorld(world1);
    auto ground2 = projection.groundForWorld(world2);
    if (!projection.clipSegmentToNearPlane(ground1, ground2))
      return;
    auto projected1 = projection.projectGround(ground1);
    auto projected2 = projection.projectGround(ground2);
    if (raised) {
      projected1 = presentation->raiseForElevation(
          presentation->elevationContext, projection.worldForGround(ground1), projected1);
      projected2 = presentation->raiseForElevation(
          presentation->elevationContext, projection.worldForGround(ground2), projected2);
    }
    if (!projected1.valid || !projected2.valid)
      return;
    const uint8_t lineWidth = projection.scaledLineWidth(
        width, (projected1.depthScale + projected2.depthScale) / 2.0, 48);
    const auto point1 = present(projected1.x, projected1.y);
    const auto point2 = present(projected2.x, projected2.y);
    drawSegment(
        static_cast<int16_t>(map_transform::quantizePixel(point1.x)),
        static_cast<int16_t>(map_transform::quantizePixel(point1.y)),
        static_cast<int16_t>(map_transform::quantizePixel(point2.x)),
        static_cast<int16_t>(map_transform::quantizePixel(point2.y)),
        lineWidth);
  };

  for (size_t index = 0; index + 1 < pathCount; ++index) {
    // The horizontal 3D Terrain camera draws ground only near the rider. Keep
    // the line on that ground instead of drawing it into the sky beyond it.
    auto world1 = path[index];
    auto world2 = path[index + 1];
    if (!projection.clipWorldSegmentToScene(
            world1, world2, map_projection::kHorizontalOverlayInset))
      continue;
    if (!raised) {
      drawPiece(world1, world2);
      continue;
    }
    // Raised onto terrain, a segment is split at the height grid's lines so it
    // bends with the drawn surface rather than bridging a dip between its
    // ends. Within a cell the surface can still bend (a saddle), so a piece is
    // halved while its projected midpoint is visibly off its chord.
    map_route_geometry::forEachGridPiece(
        world1, world2, presentation->elevationGridStep,
        [&](map_transform::WorldPoint from, map_transform::WorldPoint to) {
          map_route_geometry::forEachRefinedPiece(
              from, to, screenOnSurface, kSurfaceTolerance, kSurfaceRefinements,
              drawPiece);
        });
  }
}

} // namespace

void RouteOverlay::drawSnapshot(
    const RouteSnapshot &snapshot, map_surface::Rgb565Surface surface,
    const map_projection::Projection &projection, uint8_t baseLineWidth,
    const map_transform::WorldPoint *presentedWorld,
    const RoutePresentationTransform *presentation) {
  if (!surface.valid())
    return;
#ifdef WAVESHARE_EPAPER_397
  // Lay down every halo first, so the next segment cannot erase a route join.
  drawRouteSnapshotImpl(
      snapshot, projection, baseLineWidth, presentedWorld, presentation,
      [&](int16_t x1, int16_t y1, int16_t x2, int16_t y2, uint8_t lineWidth) {
        line_rasterizer::drawFilledLine(
            surface.pixels, surface.width, surface.height,
            static_cast<uint32_t>(surface.stridePixels), x1, y1, x2, y2,
            uint16_t{0xFFFF}, static_cast<uint8_t>(lineWidth + 6));
      });
#endif
  drawRouteSnapshotImpl(
      snapshot, projection, baseLineWidth, presentedWorld, presentation,
      [&](int16_t x1, int16_t y1, int16_t x2, int16_t y2,
          uint8_t lineWidth) {
        line_rasterizer::drawFilledLine(
            surface.pixels, surface.width, surface.height,
            static_cast<uint32_t>(surface.stridePixels), x1, y1, x2, y2,
            navigation_visual_style::ROUTE_BLUE_RGB565, lineWidth);
      });
}

static void drawOpaqueStroke(map_surface::Rgb565A8Surface surface,
                             int16_t x1, int16_t y1, int16_t x2, int16_t y2,
                             uint8_t lineWidth) {
  line_rasterizer::drawFilledLine(
      surface.pixels, surface.width, surface.height,
      static_cast<uint32_t>(surface.colorStridePixels), x1, y1, x2, y2,
      navigation_visual_style::ROUTE_BLUE_RGB565, lineWidth);
  line_rasterizer::drawFilledLine(
      surface.alpha, surface.width, surface.height,
      static_cast<uint32_t>(surface.alphaStrideBytes), x1, y1, x2, y2,
      uint8_t{255}, lineWidth);
}

static void drawGuidanceStroke(
    map_surface::Rgb565A8Surface surface, int16_t x1, int16_t y1, int16_t x2,
    int16_t y2, uint8_t lineWidth, bool smoothEdges,
    map_building_coverage::RouteOcclusion occlusion) {
  if (smoothEdges) {
    map_detail_raster::smoothRoute(surface, x1, y1, x2, y2, lineWidth,
                                   navigation_visual_style::ROUTE_BLUE_RGB565,
                                   occlusion);
  } else {
    drawOpaqueStroke(surface, x1, y1, x2, y2, lineWidth);
  }
}

void RouteOverlay::drawSnapshot(
    const RouteSnapshot &snapshot, map_surface::Rgb565A8Surface surface,
    const map_projection::Projection &projection, uint8_t baseLineWidth,
    const map_transform::WorldPoint *presentedWorld,
    const RoutePresentationTransform *presentation, bool smoothEdges,
    map_building_coverage::RouteOcclusion occlusion) {
  if (!surface.valid())
    return;
#ifdef WAVESHARE_EPAPER_397
  drawRouteSnapshotImpl(
      snapshot, projection, baseLineWidth, presentedWorld, presentation,
      [&](int16_t x1, int16_t y1, int16_t x2, int16_t y2, uint8_t lineWidth) {
        line_rasterizer::drawFilledLine(
            surface.pixels, surface.width, surface.height,
            static_cast<uint32_t>(surface.colorStridePixels), x1, y1, x2, y2,
            uint16_t{0xFFFF}, static_cast<uint8_t>(lineWidth + 6));
        line_rasterizer::drawFilledLine(
            surface.alpha, surface.width, surface.height,
            static_cast<uint32_t>(surface.alphaStrideBytes), x1, y1, x2, y2,
            uint8_t{255}, static_cast<uint8_t>(lineWidth + 6));
      });
#endif
  drawRouteSnapshotImpl(
      snapshot, projection, baseLineWidth, presentedWorld, presentation,
      [&](int16_t x1, int16_t y1, int16_t x2, int16_t y2,
          uint8_t lineWidth) {
        drawGuidanceStroke(surface, x1, y1, x2, y2, lineWidth, smoothEdges,
                           occlusion);
      });
}

LiveRouteCache::Action LiveRouteCache::prepare(
    const RouteSnapshot &route, const map_projection::Projection &projection,
    uint8_t width, map_transform::WorldPoint rider,
    const RoutePresentationTransform &presentation, uint64_t scene, bool canvasValid,
    bool hasReferenceTrack) {
  if (hasReferenceTrack || presentation.raiseForElevation || route.count > world_.size()) {
    invalidate();
    return Action::Direct;
  }
  if (!canvasValid)
    invalidate();
  if (revision_ != route.revision || points_ != route.count) {
    for (size_t i = 0; i < route.count; ++i)
      world_[i] = routeWorldPoint(route.points[i]);
    revision_ = route.revision;
    points_ = route.count;
    painted_ = false; // Previous ink still needs clearing on this canvas.
  }
  bool equal = painted_ && canvasValid && scene_ == scene;
  uint16_t next = 0;
  // Only unraised geometry enters this path. Anchoring adds at most one
  // point, so the 129-point path emits at most 128 strokes. Compare in place.
  drawRouteSnapshotImpl(
      route, projection, width, &rider, &presentation,
      [&](int16_t x1, int16_t y1, int16_t x2, int16_t y2, uint8_t w) {
        const Stroke stroke{x1, y1, x2, y2, w};
        if (next >= count_ || !(strokes_[next] == stroke)) {
          equal = false;
          strokes_[next] = stroke;
        }
        ++next;
      },
      world_.data());
  painted_ = equal && next == count_;
  count_ = next;
  scene_ = scene;
  return painted_ ? Action::Reuse : Action::Paint;
}

size_t LiveRouteCache::clearPreviousAlpha(map_surface::Rgb565A8Surface surface) const {
  if (surface.alpha != previous_.alpha || surface.width != previous_.width ||
      surface.height != previous_.height ||
      surface.alphaStrideBytes != previous_.alphaStrideBytes) {
    surface.clearAlpha();
    return static_cast<size_t>(surface.width) * surface.height;
  }
  if (left_ >= right_ || top_ >= bottom_)
    return 0;
  for (int32_t y = top_; y < bottom_; ++y)
    std::fill_n(surface.alpha + y * surface.alphaStrideBytes + left_,
                right_ - left_, uint8_t{0});
  return static_cast<size_t>(right_ - left_) * (bottom_ - top_);
}

void LiveRouteCache::draw(map_surface::Rgb565A8Surface surface, bool smoothEdges,
                          map_building_coverage::RouteOcclusion occlusion) {
  previous_ = surface;
  left_ = surface.width;
  top_ = surface.height;
  right_ = bottom_ = 0;
  for (size_t i = 0; i < count_; ++i) {
    const auto &s = strokes_[i];
    // Conservative bounds cover rounded caps, raster rounding and feathering.
    const int32_t margin = s.width + 2;
    left_ = std::min(left_, std::min(s.x1, s.x2) - margin);
    top_ = std::min(top_, std::min(s.y1, s.y2) - margin);
    right_ = std::max(right_, std::max(s.x1, s.x2) + margin + 1);
    bottom_ = std::max(bottom_, std::max(s.y1, s.y2) + margin + 1);
    drawGuidanceStroke(surface, s.x1, s.y1, s.x2, s.y2, s.width, smoothEdges,
                       occlusion);
  }
  left_ = std::max<int32_t>(left_, 0);
  top_ = std::max<int32_t>(top_, 0);
  right_ = std::min(right_, surface.width);
  bottom_ = std::min(bottom_, surface.height);
  painted_ = true;
}

std::shared_ptr<const BakedRoute> RouteOverlay::bakeSnapshot(
    const RouteSnapshot &snapshot, map_surface::Rgb565Surface surface,
    const map_projection::Projection &projection, uint8_t baseLineWidth,
    const map_transform::WorldPoint &rider,
    map_building_coverage::RouteOcclusion occlusion) try {
  if (!surface.valid() || surface.width > UINT16_MAX || !snapshot.hasRoute())
    return {};
  const size_t inkBytes = ((static_cast<size_t>(surface.width) + 1) / 2) *
                         surface.height;
  std::unique_ptr<uint8_t, decltype(&free)> ink(
      static_cast<uint8_t *>(heap_caps_calloc(inkBytes, 1, MALLOC_CAP_SPIRAM)),
      &free);
  if (!ink)
    return {};
  using Row = map_detail_raster::RouteInkRow;
  std::vector<Row, PsramAllocator<Row>> rows(surface.height);
  drawRouteSnapshotImpl(
      snapshot, projection, baseLineWidth, &rider, nullptr,
      [&](int16_t x1, int16_t y1, int16_t x2, int16_t y2, uint8_t width) {
        map_detail_raster::accumulateRouteInk(ink.get(), surface.width,
                                            surface.height, x1, y1, x2, y2, width, rows.data());
      });
  auto route = std::allocate_shared<BakedRoute>(PsramAllocator<BakedRoute>{});
  route->width = baseLineWidth;
  size_t inkPixels = 0;
  const size_t stride = (static_cast<size_t>(surface.width) + 1) / 2;
  for (size_t y = 0; y < rows.size(); ++y) {
    for (size_t column = rows[y].begin; column < rows[y].end; ++column) {
      const auto pair = ink.get()[y * stride + column];
      inkPixels += (pair >> 4) != 0;
      inkPixels += (pair & 0xf) != 0;
    }
  }
  // Reserve before changing any map pixels, so allocation failure leaves the
  // original raster available to the live overlay.
  route->underlay.reserve(inkPixels);
  map_detail_raster::compositeRouteInk(
      surface, ink.get(), navigation_visual_style::ROUTE_BLUE_RGB565, occlusion,
      rows.data(),
      [&](size_t index, uint16_t baseColor) {
        route->underlay.push_back({static_cast<uint32_t>(index), baseColor});
      });
  return route;
} catch (const std::bad_alloc &) {
  return {};
}

bool RouteReferenceTrack::apply(
    const route_reference_track_protocol::Frame &frame) {
  using route_reference_track_protocol::FrameKind;
  if (frame.kind == FrameKind::Clear)
    return clear();
  if (frame.kind != FrameKind::Set || frame.count < 2 ||
      frame.count > route_reference_track_protocol::MAXIMUM_POINTS)
    return false;
  bool changed = false;
  portENTER_CRITICAL(&trackMutex);
  changed = count != frame.count;
  for (uint16_t index = 0; index < frame.count; ++index) {
    const GeoPoint point{frame.points[index].lat, frame.points[index].lon};
    if (!changed &&
        (points[index].lat != point.lat || points[index].lon != point.lon))
      changed = true;
    points[index] = point;
  }
  count = frame.count;
  if (changed)
    ++revisionCounter;
  portEXIT_CRITICAL(&trackMutex);
  return changed;
}

bool RouteReferenceTrack::clear() {
  portENTER_CRITICAL(&trackMutex);
  const bool changed = count != 0;
  count = 0;
  if (changed)
    ++revisionCounter;
  portEXIT_CRITICAL(&trackMutex);
  return changed;
}

RouteReferenceTrack::State RouteReferenceTrack::state() const {
  portENTER_CRITICAL(&trackMutex);
  const State result{revisionCounter, count >= 2};
  portEXIT_CRITICAL(&trackMutex);
  return result;
}

RouteReferenceTrackSnapshot RouteReferenceTrack::snapshot() const {
  RouteReferenceTrackSnapshot result;
  portENTER_CRITICAL(&trackMutex);
  result.revision = revisionCounter;
  result.count = count;
  for (uint16_t index = 0; index < count; ++index)
    result.points[index] = points[index];
  portEXIT_CRITICAL(&trackMutex);
  return result;
}

uint8_t RouteReferenceTrack::lineWidth(uint8_t routeLineWidth) {
  return navigation_visual_style::referenceTrackLineWidth(routeLineWidth);
}

void RouteReferenceTrack::drawSnapshot(
    const RouteReferenceTrackSnapshot &snapshot,
    map_surface::Rgb565Surface surface,
    const map_projection::Projection &projection, uint8_t routeLineWidth,
    const RoutePresentationTransform *presentation) {
  if (!surface.valid() || !snapshot.hasTrack())
    return;
  drawRouteSnapshotImpl(
      snapshot, projection, lineWidth(routeLineWidth), nullptr, presentation,
      [&](int16_t x1, int16_t y1, int16_t x2, int16_t y2, uint8_t width) {
        line_rasterizer::drawFilledLine(
            surface.pixels, surface.width, surface.height,
            static_cast<uint32_t>(surface.stridePixels), x1, y1, x2, y2,
            navigation_visual_style::REFERENCE_TRACK_RGB565, width);
      });
}

void RouteReferenceTrack::drawSnapshot(
    const RouteReferenceTrackSnapshot &snapshot,
    map_surface::Rgb565A8Surface surface,
    const map_projection::Projection &projection, uint8_t routeLineWidth,
    const RoutePresentationTransform *presentation) {
  if (!surface.valid() || !snapshot.hasTrack())
    return;
  drawRouteSnapshotImpl(
      snapshot, projection, lineWidth(routeLineWidth), nullptr, presentation,
      [&](int16_t x1, int16_t y1, int16_t x2, int16_t y2, uint8_t width) {
        line_rasterizer::drawFilledLine(
            surface.pixels, surface.width, surface.height,
            static_cast<uint32_t>(surface.colorStridePixels), x1, y1, x2, y2,
            navigation_visual_style::REFERENCE_TRACK_RGB565, width);
        line_rasterizer::drawFilledLine(
            surface.alpha, surface.width, surface.height,
            static_cast<uint32_t>(surface.alphaStrideBytes), x1, y1, x2, y2,
            uint8_t{255}, width);
      });
}

bool RouteOverlay::drawRoute(
    lv_obj_t *canvas, const map_projection::Projection &projection) {
  if (canvas == nullptr)
    return false;
  lv_draw_buf_t *drawBuffer = lv_canvas_get_draw_buf(canvas);
  if (drawBuffer == nullptr)
    return false;
  map_surface::Rgb565Surface surface{
      reinterpret_cast<uint16_t *>(drawBuffer->data),
      static_cast<int32_t>(drawBuffer->header.w),
      static_cast<int32_t>(drawBuffer->header.h),
      static_cast<size_t>(drawBuffer->header.stride / sizeof(uint16_t))};
  const uint8_t routeLineWidth = static_cast<uint8_t>(std::min<int>(
      48, std::max<int>(1, currentMapStyleSettings().routeLineWidth)));
  bool referenceTrackDrawn = false;
  if constexpr (RouteReferenceTrack::ENABLED) {
    // The saved route under a detour goes down first, below the guidance line.
    const RouteReferenceTrackSnapshot reference = routeReferenceTrack.snapshot();
    referenceTrackDrawn = reference.hasTrack();
    RouteReferenceTrack::drawSnapshot(reference, surface, projection,
                                      routeLineWidth);
  }
  drawSnapshot(snapshot(), surface, projection, routeLineWidth);
  return referenceTrackDrawn;
}
