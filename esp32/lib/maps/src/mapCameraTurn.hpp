#pragma once

#include "mapCamera.hpp"
#include <optional>

// The caller supplies points in a common local east/north plane, in metres.
namespace map_camera {

struct CameraTurn {
  double approachDegrees = 0.0;
  double exitDegrees = 0.0;
  map_transform::WorldPoint corner{};
  map_transform::WorldPoint exitEnd{};
  double distanceToCorner = 0.0;
};

inline double courseDegrees(double east, double north) {
  return map_presentation::normalizeDegrees(
      std::atan2(east, north) * 180.0 / map_presentation::kPi);
}

inline double courseDifference(double first, double second) {
  return std::fabs(map_presentation::signedHeadingDelta(first, second));
}

constexpr double kExitGeometryToleranceMeters = 2.0;

template <typename PointAt>
std::optional<CameraTurn> upcomingCameraTurn(size_t count, PointAt pointAt,
                                            double measuredDegrees,
                                            double maxDistance) {
  constexpr double kRouteRadiusMeters = 12.0;
  constexpr double kApproachToleranceDegrees = 25.0;
  constexpr double kMinimumLegMeters = 3.0;
  double closestSq = kRouteRadiusMeters * kRouteRadiusMeters;
  size_t approach = count;
  double remaining = 0.0;
  double approachDegrees = 0.0;
  for (size_t i = 0; i + 1 < count; ++i) {
    const auto start = pointAt(i);
    const auto end = pointAt(i + 1);
    const double dx = end.x - start.x, dy = end.y - start.y;
    const double lengthSq = dx * dx + dy * dy;
    if (lengthSq < kMinimumLegMeters * kMinimumLegMeters)
      continue;
    const double t = -(start.x * dx + start.y * dy) / lengthSq;
    if (t >= 1.0)
      continue;
    const double x = start.x + std::max(0.0, t) * dx;
    const double y = start.y + std::max(0.0, t) * dy;
    const double distanceSq = x * x + y * y;
    if (distanceSq >= closestSq)
      continue;
    const double bearing = courseDegrees(dx, dy);
    if (courseDifference(bearing, measuredDegrees) > kApproachToleranceDegrees)
      continue;
    closestSq = distanceSq;
    approach = i;
    remaining = (1.0 - std::max(0.0, t)) * std::sqrt(lengthSq);
    approachDegrees = bearing;
  }
  if (approach == count)
    return std::nullopt;

  auto corner = pointAt(approach + 1);
  for (size_t i = approach + 2; i < count && remaining <= maxDistance; ++i) {
    const auto end = pointAt(i);
    const double dx = end.x - corner.x, dy = end.y - corner.y;
    const double length = std::hypot(dx, dy);
    if (length < kMinimumLegMeters)
      continue;
    const double exit = courseDegrees(dx, dy);
    const double angle = courseDifference(exit, approachDegrees);
    if (angle >= 25.0) {
      if (angle > 135.0) return std::nullopt;
      // Short vertices in a straight exit can disappear from the live window
      // while the frame is rendering. Anchor to the end of the straight run
      // through the first 30 metres, allowing small digitization offsets.
      constexpr double kExitPrefixMeters = 30.0;
      const double east = dx / length;
      const double north = dy / length;
      auto exitEnd = end;
      for (size_t j = i + 1; j < count &&
           std::hypot(exitEnd.x - corner.x, exitEnd.y - corner.y) < kExitPrefixMeters; ++j) {
        const auto next = pointAt(j);
        const double legX = next.x - exitEnd.x;
        const double legY = next.y - exitEnd.y;
        if (std::hypot(legX, legY) < 0.1) continue;
        const double cross = (next.x - corner.x) * north - (next.y - corner.y) * east;
        if (std::fabs(cross) > kExitGeometryToleranceMeters ||
            courseDifference(courseDegrees(legX, legY), exit) > 8.0)
          break;
        exitEnd = next;
      }
      return CameraTurn{approachDegrees, exit, corner, exitEnd, remaining};
    }
    remaining += length;
    corner = end;
  }
  return std::nullopt;
}

// The live route window can start partway along the exit leg after the turn.
// Match its original endpoint and directed line, allowing the clipped start.
template <typename PointAt>
bool routeWindowKeepsTurnExit(const CameraTurn &turn, size_t count,
                              PointAt pointAt, double metersPerWorldUnit) {
  const double exit = turn.exitDegrees * map_presentation::kPi / 180.0;
  const double east = std::sin(exit);
  const double north = std::cos(exit);
  for (size_t i = 1; i < count; ++i) {
    const auto end = pointAt(i);
    if (std::hypot(end.x - turn.exitEnd.x, end.y - turn.exitEnd.y) *
            metersPerWorldUnit > kExitGeometryToleranceMeters)
      continue;
    const auto start = pointAt(i - 1);
    const double dx = (start.x - turn.corner.x) * metersPerWorldUnit;
    const double dy = (start.y - turn.corner.y) * metersPerWorldUnit;
    const double legX = (end.x - start.x) * metersPerWorldUnit;
    const double legY = (end.y - start.y) * metersPerWorldUnit;
    if (dx * east + dy * north >= -kExitGeometryToleranceMeters &&
        std::fabs(dx * north - dy * east) <= kExitGeometryToleranceMeters &&
        std::hypot(legX, legY) >= 1.0 &&
        courseDifference(courseDegrees(legX, legY), turn.exitDegrees) <= 15.0)
      return true;
  }
  return false;
}

enum class TurnPublication {
  Wait, Publish, RouteChanged, NoMeasuredHeading, StaleFix, Stopped, Expired,
  MissedTurn, UnusableRaster
};

inline const char *turnDiscardReason(TurnPublication decision) {
  switch (decision) {
  case TurnPublication::RouteChanged: return "route-changed";
  case TurnPublication::NoMeasuredHeading: return "no-measured-heading";
  case TurnPublication::StaleFix: return "stale-fix";
  case TurnPublication::Stopped: return "stopped";
  case TurnPublication::Expired: return "expired";
  case TurnPublication::MissedTurn: return "missed-turn";
  case TurnPublication::UnusableRaster: return "unusable-raster";
  case TurnPublication::Wait:
  case TurnPublication::Publish: break;
  }
  return "none";
}

inline TurnPublication turnPublication(
    const CameraTurn &turn, map_transform::WorldPoint riderFromCorner,
    bool measuredHeading, double course, double speed, uint32_t fixAgeMs,
    bool sameRoute, int32_t readyAgeMs) {
  if (!sameRoute) return TurnPublication::RouteChanged;
  if (!measuredHeading) return TurnPublication::NoMeasuredHeading;
  if (fixAgeMs >= 1700U) return TurnPublication::StaleFix;
  if (speed < 1.0) return TurnPublication::Stopped;
  if (readyAgeMs >= 1500) return TurnPublication::Expired;
  const double dx = riderFromCorner.x, dy = riderFromCorner.y;
  const double exit = turn.exitDegrees * map_presentation::kPi / 180.0;
  const double alongExit = dx * std::sin(exit) + dy * std::cos(exit);
  const double crossExit = dx * std::cos(exit) - dy * std::sin(exit);
  if (alongExit >= 1.0 && std::fabs(crossExit) <= 12.0 &&
      courseDifference(course, turn.exitDegrees) <= 25.0 &&
      courseDifference(course, turn.exitDegrees) <
          courseDifference(course, turn.approachDegrees))
    return TurnPublication::Publish;

  const double approach = turn.approachDegrees * map_presentation::kPi / 180.0;
  const double alongApproach = dx * std::sin(approach) + dy * std::cos(approach);
  return alongApproach >= 10.0
      ? TurnPublication::MissedTurn : TurnPublication::Wait;
}

} // namespace map_camera
