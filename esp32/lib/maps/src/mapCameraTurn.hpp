#pragma once

#include "mapCamera.hpp"
#include <optional>

// The caller supplies points in a common local east/north plane, in metres.
namespace map_camera {

struct CameraTurn {
  double approachDegrees = 0.0;
  double exitDegrees = 0.0;
  map_transform::WorldPoint corner{};
  double distanceToCorner = 0.0;
};

inline double courseDegrees(double east, double north) {
  return map_presentation::normalizeDegrees(
      std::atan2(east, north) * 180.0 / map_presentation::kPi);
}

inline double courseDifference(double first, double second) {
  return std::fabs(map_presentation::signedHeadingDelta(first, second));
}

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
    if (angle >= 25.0)
      return angle <= 135.0 ? std::optional<CameraTurn>(
          CameraTurn{approachDegrees, exit, corner, remaining}) : std::nullopt;
    remaining += length;
    corner = end;
  }
  return std::nullopt;
}

enum class TurnPublication { Wait, Publish, Discard };

inline TurnPublication turnPublication(
    const CameraTurn &turn, map_transform::WorldPoint riderFromCorner,
    bool measuredHeading, double course, double speed, uint32_t fixAgeMs,
    bool sameRoute, int32_t readyAgeMs) {
  if (!sameRoute || !measuredHeading || fixAgeMs >= 1700U ||
      speed < 1.0 || readyAgeMs >= 1500)
    return TurnPublication::Discard;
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
      ? TurnPublication::Discard : TurnPublication::Wait;
}

} // namespace map_camera
