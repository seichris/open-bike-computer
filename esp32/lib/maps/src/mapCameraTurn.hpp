#pragma once

#include "mapCamera.hpp"
#include <algorithm>
#include <array>
#include <optional>

// The caller supplies points in a common local east/north plane, in metres.
namespace map_camera {

constexpr size_t kExitPathPoints = 5;

struct CameraTurn {
  double approachDegrees = 0.0;
  double exitDegrees = 0.0;
  map_transform::WorldPoint corner{};
  // Exit vertices after the corner, clipped to a bounded prefix whose legs
  // stay near exitDegrees.
  std::array<map_transform::WorldPoint, kExitPathPoints> exitPath{};
  size_t exitPathCount = 0;
  double distanceToCorner = 0.0;
  uint32_t expectedArrivalAfterRequestMs = 0;
};

inline uint32_t estimateTurnArrivalMs(double distanceToCorner, double speed,
                                     uint32_t fixAgeMs) {
  if (!std::isfinite(distanceToCorner) || predictionFreshness(speed, fixAgeMs) == 0.0)
    return 0;
  // The geometry uses the last measured fix. The request may be newer.
  const double remainingMs = distanceToCorner * 1000.0 / speed - fixAgeMs;
  return static_cast<uint32_t>(std::clamp(
      remainingMs, 0.0, static_cast<double>(kTurnPlanningHorizonMs)));
}

inline double courseDegrees(double east, double north) {
  return map_presentation::normalizeDegrees(
      std::atan2(east, north) * 180.0 / map_presentation::kPi);
}

inline double courseDifference(double first, double second) {
  return std::fabs(map_presentation::signedHeadingDelta(first, second));
}

constexpr double kExitGeometryToleranceMeters = 2.0;
constexpr double kExitPrefixMeters = 30.0;
constexpr double kExitBendDegrees = 15.0;

inline double segmentDistance(map_transform::WorldPoint p,
                              map_transform::WorldPoint a,
                              map_transform::WorldPoint b, double *fraction = nullptr) {
  const double dx = b.x - a.x, dy = b.y - a.y;
  const double lengthSq = dx * dx + dy * dy;
  const double t = lengthSq <= 0.0 ? 0.0 : std::min(1.0, std::max(0.0,
      ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSq));
  if (fraction) *fraction = t;
  return std::hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy));
}

// The direction of the street behind a corner. Maps often draw a corner
// rounded, with a few short legs before the street itself, so the first leg
// alone can point 20 degrees past it. leg is the index of the leg's end.
template <typename PointAt>
double exitStreetDegrees(size_t count, PointAt pointAt,
                         map_transform::WorldPoint corner, size_t leg,
                         double firstLegDegrees) {
  constexpr double kFromMeters = 8.0, kToMeters = 20.0;
  constexpr double kRoundedDegrees = 30.0;
  std::optional<map_transform::WorldPoint> from;
  auto last = corner;
  double travelled = 0.0;
  for (size_t i = leg; i < count; ++i) {
    const auto next = pointAt(i);
    const double dx = next.x - last.x, dy = next.y - last.y;
    const double length = std::hypot(dx, dy);
    if (length < 0.1) continue;
    // Another corner this close by is not part of this one.
    if (courseDifference(courseDegrees(dx, dy), firstLegDegrees) > kRoundedDegrees)
      break;
    const auto at = [&](double meters) {
      const double t = (meters - travelled) / length;
      return map_transform::WorldPoint{last.x + dx * t, last.y + dy * t};
    };
    if (!from && travelled + length > kFromMeters)
      from = at(kFromMeters);
    if (travelled + length >= kToMeters) {
      const auto to = at(kToMeters);
      return courseDegrees(to.x - from->x, to.y - from->y);
    }
    travelled += length;
    last = next;
  }
  return firstLegDegrees;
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
  // Short legs that already bend towards the exit belong to the corner: a
  // rider turns in where they begin.
  constexpr double kBendStartDegrees = 12.0;
  constexpr double kRoundedCornerMeters = 12.0;
  struct { map_transform::WorldPoint start; size_t first = 0; double meters = 0.0, side = 0.0; } bend;
  for (size_t i = approach + 2; i < count && remaining - bend.meters <= maxDistance; ++i) {
    const auto end = pointAt(i);
    const double dx = end.x - corner.x, dy = end.y - corner.y;
    const double length = std::hypot(dx, dy);
    if (length < 0.1)
      continue;
    const double exit = courseDegrees(dx, dy);
    const double side = map_presentation::signedHeadingDelta(approachDegrees, exit);
    const double angle = std::fabs(side);
    if (length < kMinimumLegMeters) {
      // A short leg that continues the approach, such as a stop-line split,
      // moves the corner forward. A short turning chamfer stays part of the
      // chord to the next vertex.
      if (angle < kApproachToleranceDegrees) {
        remaining += length;
        if (bend.meters > 0.0) bend.meters += length;
        corner = end;
      }
      continue;
    }
    if (angle >= kApproachToleranceDegrees) {
      if (angle > 135.0) return std::nullopt;
      double street = exitStreetDegrees(count, pointAt, corner, i, exit);
      const double streetAngle = courseDifference(street, approachDegrees);
      if (streetAngle < kApproachToleranceDegrees || streetAngle > 135.0)
        street = exit;
      const bool rounded = bend.meters > 0.0 && bend.meters <= kRoundedCornerMeters &&
                           bend.side * side > 0.0;
      if (rounded) {
        corner = bend.start;
        remaining -= bend.meters;
      }
      if (remaining > maxDistance) return std::nullopt;
      // Keep a short exit polyline so a refreshed window that has already
      // dropped early exit vertices can still be matched in order.
      CameraTurn turn{approachDegrees, street, corner, {}, 0, remaining};
      auto last = corner;
      double travelled = 0.0;
      const auto append = [&](map_transform::WorldPoint next) {
        const double leg = std::hypot(next.x - last.x, next.y - last.y);
        if (travelled + leg >= kExitPrefixMeters) {
          const double keep = (kExitPrefixMeters - travelled) / leg;
          next = {last.x + (next.x - last.x) * keep, last.y + (next.y - last.y) * keep};
          turn.exitPath[turn.exitPathCount++] = next;
          return false;
        }
        turn.exitPath[turn.exitPathCount++] = next;
        travelled += leg;
        last = next;
        return turn.exitPathCount < kExitPathPoints;
      };
      bool more = true;
      for (size_t j = rounded ? bend.first : i; j <= i && more; ++j) {
        const auto next = pointAt(j);
        if (std::hypot(next.x - last.x, next.y - last.y) >= 0.1)
          more = append(next);
      }
      if (more) {
        for (size_t j = i + 1; j < count; ++j) {
          const auto next = pointAt(j);
          const double legX = next.x - last.x, legY = next.y - last.y;
          if (std::hypot(legX, legY) < 0.1) continue;
          if (courseDifference(courseDegrees(legX, legY), street) > kExitBendDegrees ||
              !append(next))
            break;
        }
      }
      return turn;
    }
    if (angle < kBendStartDegrees || bend.meters > kRoundedCornerMeters ||
        bend.side * side < 0.0)
      bend = {};
    if (angle >= kBendStartDegrees) {
      if (bend.meters == 0.0) bend = {corner, i, 0.0, side};
      bend.meters += length;
    }
    remaining += length;
    corner = end;
  }
  return std::nullopt;
}

// A refreshed route window keeps the turn only when it reaches the saved
// corner from the approach side and then follows the saved exit polyline in
// order. The window may start partway along the exit after the turn, and may
// leave the saved polyline only after covering all of it. Rejoining the exit
// farther ahead, cutting the corner, or running parallel fails closed.
template <typename PointAt>
bool routeWindowKeepsTurnExit(const CameraTurn &turn, size_t count,
                              PointAt pointAt, double metersPerWorldUnit) {
  constexpr double tolerance = kExitGeometryToleranceMeters;
  const size_t pathCount = std::min(turn.exitPathCount, kExitPathPoints);
  if (count == 0 || pathCount == 0)
    return false;
  const auto local = [&](map_transform::WorldPoint point) {
    return map_transform::WorldPoint{(point.x - turn.corner.x) * metersPerWorldUnit,
                                     (point.y - turn.corner.y) * metersPerWorldUnit};
  };
  std::array<map_transform::WorldPoint, kExitPathPoints + 1> path{};
  std::array<double, kExitPathPoints + 1> along{};
  for (size_t k = 0; k < pathCount; ++k) {
    path[k + 1] = local(turn.exitPath[k]);
    along[k + 1] = along[k] + std::hypot(path[k + 1].x - path[k].x,
                                         path[k + 1].y - path[k].y);
  }
  const double total = along[pathCount];
  const double approach = turn.approachDegrees * map_presentation::kPi / 180.0;
  const double approachEast = std::sin(approach), approachNorth = std::cos(approach);
  const double reach = turn.distanceToCorner + 5.0;
  // A window keeps the last vertex the rider has passed, which can lie far
  // back on the approach. Allow for a slight bend in that street.
  constexpr double kApproachSpread = 0.35; // About 19 degrees.

  struct Match { bool found = false; size_t segment = 0; double along = 0.0, distance = 0.0; };
  const auto project = [&](map_transform::WorldPoint p, size_t first) {
    Match best;
    for (size_t j = first; j < pathCount; ++j) {
      double fraction = 0.0;
      const double distance = segmentDistance(p, path[j], path[j + 1], &fraction);
      if (best.found ? distance < best.distance : distance <= tolerance) {
        best.found = true;
        best.segment = j;
        best.distance = distance;
        best.along = along[j] + fraction * (along[j + 1] - along[j]);
      }
    }
    return best;
  };
  // Saved vertices strictly between two window positions must lie on the
  // window leg joining them, so the window cannot skip part of the exit.
  const auto covers = [&](map_transform::WorldPoint from, map_transform::WorldPoint to,
                          double low, double high) {
    for (size_t k = 0; k <= pathCount; ++k) {
      if (along[k] > low + 1e-6 && along[k] < high - 1e-6 &&
          segmentDistance(path[k], from, to) > tolerance)
        return false;
    }
    return true;
  };

  bool onExit = false;
  size_t segment = 0;
  double reached = 0.0, start = 0.0;
  map_transform::WorldPoint previous{};
  for (size_t i = 0; i < count; ++i) {
    const auto p = local(pointAt(i));
    const auto match = project(p, segment);
    if (!onExit) {
      const double alongApproach = p.x * approachEast + p.y * approachNorth;
      const double approachDistance = alongApproach >= 0.0
          ? std::hypot(p.x, p.y)
          : std::fabs(p.x * approachNorth - p.y * approachEast);
      if (match.found && match.distance < approachDistance) {
        if (i > 0 && !covers(previous, p, -1.0, match.along))
          return false;
        onExit = true;
        segment = match.segment;
        reached = match.along;
        start = i == 0 ? match.along : 0.0;
      } else if (i > 0 && covers(previous, p, -1.0, total + 1.0)) {
        // One window leg runs from the approach through the corner and the
        // whole saved exit.
        onExit = true;
        reached = total;
        break;
      } else if (alongApproach > tolerance ||
                 (std::hypot(p.x, p.y) > reach &&
                  (alongApproach >= 0.0 ||
                   approachDistance > -alongApproach * kApproachSpread))) {
        return false;
      }
      previous = p;
      continue;
    }
    if (match.found && match.along >= reached - 1.0) {
      if (!covers(previous, p, reached, match.along))
        return false;
      segment = match.segment;
      reached = std::max(reached, match.along);
      previous = p;
      continue;
    }
    if (!covers(previous, p, reached, total + 1.0))
      return false;
    reached = total;
    break;
  }
  return onExit && reached >= start + 1.0;
}

enum class TurnPublication {
  Wait, Publish, RouteChanged, NoMeasuredHeading, StaleFix, Stopped, Expired,
  MissedTurn, UnconfirmedExit, UnusableRaster
};

class ExpiredTurnRetryGuard {
 public:
  void remember(const CameraTurn &turn) {
    expired_ = turn;
    reported_ = false;
  }

  void reset() { expired_.reset(); }

  void observePosition(map_transform::WorldPoint rider, double metersPerWorldUnit) {
    if (expired_ &&
        distanceFromCorner(rider, metersPerWorldUnit) > kExitPrefixMeters)
      reset();
  }

  bool blocks(const CameraTurn &candidate, double metersPerWorldUnit) const {
    if (!expired_ || distanceFromCorner(candidate.corner, metersPerWorldUnit) >
                         2.0 * kExitGeometryToleranceMeters ||
        courseDifference(candidate.approachDegrees, expired_->approachDegrees) > kExitBendDegrees ||
        courseDifference(candidate.exitDegrees, expired_->exitDegrees) > kExitBendDegrees)
      return false;
    // A sliding route window can change revision even for the same corner.
    // Match its exit geometry so a genuinely different branch can pre-render.
    return routeWindowKeepsTurnExit(
        *expired_, candidate.exitPathCount + 1,
        [&](size_t i) { return i == 0 ? candidate.corner : candidate.exitPath[i - 1]; },
        metersPerWorldUnit);
  }

  bool firstBlockedReport() {
    if (reported_) return false;
    reported_ = true;
    return true;
  }

 private:
  double distanceFromCorner(map_transform::WorldPoint point, double scale) const {
    return std::hypot(point.x - expired_->corner.x, point.y - expired_->corner.y) * scale;
  }

  std::optional<CameraTurn> expired_;
  bool reported_ = false;
};

struct TurnApproachProgress {
  std::optional<uint32_t> fixAtMs;
  double alongMeters = 0.0;
  bool continuedStraight = false;

  void observe(uint32_t measuredFixMs, double along, bool onContinuation) {
    if (!onContinuation) {
      *this = {};
      return;
    }
    const uint32_t elapsed = fixAtMs ? measuredFixMs - *fixAtMs : 0;
    if (fixAtMs && (elapsed == 0 || elapsed > INT32_MAX))
      return;
    // The first position can be close to the corner. Require an independent
    // fix farther along the straight continuation before cutting the wait.
    continuedStraight = fixAtMs && elapsed <= 2000U &&
                        along >= 2.0 && along - alongMeters >= 0.5;
    fixAtMs = measuredFixMs;
    alongMeters = along;
  }
};

// Two measured fixes that agree on a course, with the movement between them
// pointing the same way: the rider is riding in that direction. One noisy
// course, a wide corner still being ridden, or the same fix sent twice is not
// enough.
struct SettledCourse {
  std::optional<uint32_t> fixAtMs;
  map_transform::WorldPoint at{};
  double course = 0.0;

  bool observe(uint32_t measuredFixMs, map_transform::WorldPoint rider,
               double measuredCourse, double speed) {
    constexpr double kMinimumSpeed = 2.0, kMinimumMeters = 1.5;
    constexpr double kCourseSpread = 15.0, kMovementSpread = 30.0;
    const uint32_t elapsed = fixAtMs ? measuredFixMs - *fixAtMs : 0;
    if (fixAtMs && (elapsed == 0 || elapsed > INT32_MAX))
      return false;
    if (speed < kMinimumSpeed) {
      fixAtMs.reset();
      return false;
    }
    const double dx = rider.x - at.x, dy = rider.y - at.y;
    const bool recent = fixAtMs && elapsed <= 2000U;
    const bool sameCourse = courseDifference(measuredCourse, course) <= kCourseSpread;
    // Wait for enough movement instead of comparing with an almost equal fix.
    if (recent && sameCourse && std::hypot(dx, dy) < kMinimumMeters)
      return false;
    const bool settled = recent && sameCourse &&
        courseDifference(courseDegrees(dx, dy), measuredCourse) <= kMovementSpread;
    fixAtMs = measuredFixMs;
    at = rider;
    course = measuredCourse;
    return settled;
  }
};

struct TurnFrameWait {
  struct ExitFix {
    uint32_t atMs;
    uint32_t requestAgeMs;
    double alongMeters;
    double crossMeters;
  };

  TurnApproachProgress approach;
  SettledCourse settled;
  std::optional<uint32_t> resumeAtRequestAgeMs;
  std::optional<uint32_t> expiryApproachFixMs;
  std::optional<ExitFix> exitFix;
  std::optional<double> recoveryHeading;
  bool retainedAtStop = false;
};

inline const char *turnDiscardReason(TurnPublication decision) {
  switch (decision) {
  case TurnPublication::RouteChanged: return "route-changed";
  case TurnPublication::NoMeasuredHeading: return "no-measured-heading";
  case TurnPublication::StaleFix: return "stale-fix";
  case TurnPublication::Stopped: return "stopped";
  case TurnPublication::Expired: return "expired";
  case TurnPublication::MissedTurn: return "missed-turn";
  case TurnPublication::UnconfirmedExit: return "unconfirmed-exit";
  case TurnPublication::UnusableRaster: return "unusable-raster";
  case TurnPublication::Wait:
  case TurnPublication::Publish: break;
  }
  return "none";
}

inline TurnPublication turnPublication(
    const CameraTurn &turn, map_transform::WorldPoint riderFromCorner,
    bool measuredHeading, double course, double speed, uint32_t fixAgeMs,
    bool sameRoute, int32_t readyAgeMs, uint32_t requestAgeMs,
    TurnFrameWait *wait = nullptr, uint32_t measuredFixMs = 0,
    std::optional<uint32_t> lastStoppedFixMs = std::nullopt) {
  if (!sameRoute) return TurnPublication::RouteChanged;
  if (!measuredHeading) return TurnPublication::NoMeasuredHeading;
  if (fixAgeMs >= 1700U) return TurnPublication::StaleFix;
  const double dx = riderFromCorner.x, dy = riderFromCorner.y;
  const double approach = turn.approachDegrees * map_presentation::kPi / 180.0;
  const double alongApproach = dx * std::sin(approach) + dy * std::cos(approach);
  const double crossApproach = dx * std::cos(approach) - dy * std::sin(approach);
  const double approachHeadingError = courseDifference(course, turn.approachDegrees);

  // Keep the completed raster through a brief stop on the approach. It
  // owns the single back buffer until confirmation or expiry. The first
  // eligible exit fix can open one short window for an independent fix.
  constexpr int32_t kStoppedReadyLimitMs = 7500;
  constexpr uint32_t kResumedConfirmationMs = 2500;
  constexpr uint32_t kExitVerificationMs = 1600;
  constexpr uint32_t kRecentStopMs = 5000;
  const uint32_t requestedAtMs = measuredFixMs + fixAgeMs - requestAgeMs;
  const bool recentlyStopped = lastStoppedFixMs &&
      (measuredFixMs - *lastStoppedFixMs < kRecentStopMs ||
       requestedAtMs - *lastStoppedFixMs < kRecentStopMs);
  const auto *firstExit = wait && wait->exitFix ? &*wait->exitFix : nullptr;
  const bool retainedDeadline = !firstExit && wait && wait->retainedAtStop &&
      (readyAgeMs >= kStoppedReadyLimitMs ||
       (wait->resumeAtRequestAgeMs &&
        requestAgeMs - *wait->resumeAtRequestAgeMs >= kResumedConfirmationMs));
  if (firstExit) {
    if (speed < 1.0 || requestAgeMs - firstExit->requestAgeMs >= kExitVerificationMs)
      return TurnPublication::UnconfirmedExit;
  } else if (retainedDeadline && speed < 1.0) {
    return TurnPublication::Expired;
  }
  if (speed < 1.0) {
    const bool stoppedOnApproach = alongApproach >= -12.0 && alongApproach <= -0.5 &&
        std::fabs(crossApproach) <= 4.0 && approachHeadingError <= 20.0;
    if (!wait || !stoppedOnApproach || (speed != 0.0 && !wait->retainedAtStop))
      return TurnPublication::Stopped;
    if (readyAgeMs >= kStoppedReadyLimitMs)
      return TurnPublication::Expired;
    wait->retainedAtStop = true;
    wait->approach = {};
    return TurnPublication::Wait;
  }
  if (wait && wait->retainedAtStop && !wait->resumeAtRequestAgeMs)
    wait->resumeAtRequestAgeMs = requestAgeMs - std::min(requestAgeMs, fixAgeMs);

  // Allow two 1 Hz fixes and time for the presenter to check them after the
  // expected corner arrival. The heading can change one fix before the rider
  // is far enough onto the exit to confirm. The estimate is fixed at request
  // time. Only a rider who is still coming to the corner, or in it, extends the
  // hold, by a bounded time: braking makes the arrival later than estimated.
  constexpr uint32_t kArrivalGraceMs = 2500;
  constexpr uint32_t kLateArrivalMs = 3000;
  constexpr uint32_t kStraightArrivalGraceMs = 1500;
  constexpr int32_t kReadyGraceMs = 1500;
  const uint32_t deadlineMs = turn.expectedArrivalAfterRequestMs + kArrivalGraceMs;
  const bool pastDeadline = !firstExit && (!wait || !wait->retainedAtStop) &&
      readyAgeMs >= kReadyGraceMs && requestAgeMs >= deadlineMs;
  if (pastDeadline && requestAgeMs >= deadlineMs + kLateArrivalMs)
    return TurnPublication::Expired;
  const double exit = turn.exitDegrees * map_presentation::kPi / 180.0;
  const double alongExit = dx * std::sin(exit) + dy * std::cos(exit);
  const double crossExit = dx * std::cos(exit) - dy * std::sin(exit);
  const double signedExitHeadingError =
      map_presentation::signedHeadingDelta(turn.exitDegrees, course);
  const double exitHeadingError = std::fabs(signedExitHeadingError);
  // Past a turn sharper than 90 degrees, a rider still on the approach also
  // projects forward onto the exit. Require the measured position to be
  // nearer the exit than the approach leg behind the corner.
  const double approachDistance = alongApproach >= 0.0
      ? std::hypot(dx, dy)
      : std::fabs(crossApproach);
  const bool onExit = alongExit >= 1.0 && std::fabs(crossExit) <= 12.0 &&
      std::fabs(crossExit) < approachDistance &&
      exitHeadingError <= 25.0 && exitHeadingError < approachHeadingError;
  if (pastDeadline && !onExit) {
    const bool coming = alongApproach <= 0.5 && std::fabs(crossApproach) <= 6.0 &&
                        approachHeadingError <= 30.0;
    const bool turning = std::hypot(dx, dy) <= 8.0 &&
        exitHeadingError < courseDifference(turn.approachDegrees, turn.exitDegrees) - 15.0;
    if (!coming && !turning)
      return TurnPublication::Expired;
  }
  if (retainedDeadline) {
    // A rider who has restarted and is just short of the corner can be one
    // GPS sample away from a decision. Bound the gap between captured fixes
    // separately from the time the UI has to process that sample.
    constexpr uint32_t kNextFixLimitMs = 1250;
    constexpr uint32_t kNextFixProcessingLimitMs = 1600;
    if (!wait->expiryApproachFixMs && fixAgeMs >= 750 && fixAgeMs < kNextFixLimitMs &&
        alongApproach >= -6.0 && alongApproach <= 0.0 &&
        std::fabs(crossApproach) <= 4.0 && approachHeadingError <= 20.0)
      wait->expiryApproachFixMs = measuredFixMs;
    if (!wait->expiryApproachFixMs)
      return TurnPublication::Expired;
    const uint32_t sinceApproachFix = measuredFixMs - *wait->expiryApproachFixMs;
    if (sinceApproachFix >= kNextFixLimitMs ||
        fixAgeMs >= kNextFixProcessingLimitMs - sinceApproachFix)
      return TurnPublication::Expired;
    if (sinceApproachFix == 0)
      return TurnPublication::Wait;
    if (!onExit)
      return TurnPublication::Expired;
  }
  if (firstExit) {
    const uint32_t elapsed = measuredFixMs - firstExit->atMs;
    if (elapsed != 0 && elapsed <= INT32_MAX) {
      // Use measured displacement along the saved exit to corroborate the
      // reported course. A nearby branch can pass the course check twice.
      constexpr double kMinimumExitProgressMeters = 1.5;
      constexpr double kMaxCrossToAlongRatio = 0.30; // About 17 degrees.
      const double progress = alongExit - firstExit->alongMeters;
      if (progress >= kMinimumExitProgressMeters) {
        const double crossProgress = crossExit - firstExit->crossMeters;
        const bool followsExit = std::fabs(crossProgress) <= progress * kMaxCrossToAlongRatio;
        if (onExit && followsExit)
          return TurnPublication::Publish;
        // When both displacement and reported course leave the planned exit
        // on the same side, use them to aim the first ordinary map redraw.
        const double movementError = std::atan2(crossProgress, progress) *
                                     180.0 / map_presentation::kPi;
        if (!followsExit && elapsed >= 400U && exitHeadingError >= 12.0 &&
            movementError * signedExitHeadingError > 0.0 &&
            std::fabs(movementError - signedExitHeadingError) <= 25.0) {
          wait->recoveryHeading = map_presentation::normalizeDegrees(
              turn.exitDegrees + (signedExitHeadingError + movementError) * 0.5);
        }
        return TurnPublication::UnconfirmedExit;
      }
    }
    return TurnPublication::Wait;
  }
  // A position is not accurate enough to tell the last metres of the approach
  // from the first ones of the exit. At the corner itself, a riding rider's
  // course decides: it points along the exit and well away from the approach.
  constexpr double kAtCornerMeters = 3.0;
  const bool turnedAtCorner = speed >= 3.0 && std::hypot(dx, dy) < kAtCornerMeters &&
      exitHeadingError <= 15.0 && approachHeadingError >= 25.0;
  if (onExit || turnedAtCorner) {
    if (!wait || (!wait->retainedAtStop && !recentlyStopped))
      return TurnPublication::Publish;
  }
  if (onExit) {

    // Close to the fork, a fix can land on the exit while its course is
    // already veering away. Check where that course crosses a line farther
    // down the exit before trusting a single fix. Otherwise wait for measured
    // displacement between two fixes.
    constexpr double kDirectExitCourseError = 12.0;
    constexpr double kDirectExitCrossToAlongRatio = 0.18;
    constexpr double kDirectExitCorridorMeters = 1.0;
    constexpr double kDirectExitCheckMeters = 20.0;
    if (fixAgeMs <= 850 && speed >= 3.0 && alongExit >= 2.0 &&
        exitHeadingError <= kDirectExitCourseError &&
        std::fabs(crossExit) <= std::min(kDirectExitCorridorMeters,
                                        alongExit * kDirectExitCrossToAlongRatio)) {
      const double remaining = std::max(0.0, kDirectExitCheckMeters - alongExit);
      const double projectedCross = crossExit + remaining *
          std::tan(signedExitHeadingError * map_presentation::kPi / 180.0);
      if (std::fabs(projectedCross) <= kDirectExitCorridorMeters)
        return TurnPublication::Publish;
    }

    wait->exitFix = TurnFrameWait::ExitFix{
        measuredFixMs, requestAgeMs - std::min(requestAgeMs, fixAgeMs), alongExit, crossExit};
    return TurnPublication::Wait;
  }

  if (alongApproach >= 10.0)
    return TurnPublication::MissedTurn;
  if (wait) {
    if (wait->settled.observe(measuredFixMs, riderFromCorner, course, speed)) {
      // A rider who cuts the corner is riding along the exit before the
      // position says so. The checks after a stop need their own evidence.
      constexpr double kCutCornerMeters = 12.0;
      const double fromCorner = std::hypot(dx, dy);
      if (fromCorner <= kCutCornerMeters && exitHeadingError <= 15.0 &&
          exitHeadingError + 10.0 <= approachHeadingError &&
          !wait->retainedAtStop && !recentlyStopped)
        return TurnPublication::Publish;
      // A direction that fits neither street, clear of the corner: the rider
      // has taken another one.
      constexpr double kClearOfCornerMeters = 4.0;
      if (fromCorner >= kClearOfCornerMeters && approachHeadingError >= 30.0 &&
          exitHeadingError > 25.0 &&
          (alongApproach >= 0.0 || std::fabs(crossApproach) > 4.0))
        return TurnPublication::MissedTurn;
    }
    const bool onContinuation = alongApproach >= 0.5 &&
        std::fabs(crossApproach) <= 4.0 && approachHeadingError <= 12.0 &&
        exitHeadingError > 25.0;
    wait->approach.observe(measuredFixMs, alongApproach, onContinuation);
    if (wait->approach.continuedStraight && readyAgeMs >= kReadyGraceMs &&
        requestAgeMs >= turn.expectedArrivalAfterRequestMs + kStraightArrivalGraceMs)
      return TurnPublication::MissedTurn;
  }
  return TurnPublication::Wait;
}

} // namespace map_camera
