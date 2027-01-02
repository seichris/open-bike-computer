#pragma once

#include "mapPresentation.hpp"
#include "map_projection.hpp"
#include <cstring>

// Pure policy shared by the worker, presenter and host fixtures. No LVGL,
// storage ownership, dynamic allocation or platform clocks live here.
namespace map_camera {

constexpr uint32_t kRefreshIntervalMs = 100;
constexpr uint32_t kMaximumLagMs = 500;
constexpr double kPositionTolerancePixels = 1.0;
constexpr double kBearingToleranceDegrees = 0.5;

inline double predictionFreshness(double speed, uint32_t fixAgeMs) {
  constexpr uint32_t kFreshMs = 1100;
  constexpr uint32_t kStaleMs = 1700;
  if (!std::isfinite(speed) || speed < 1.0 || fixAgeMs >= kStaleMs)
    return 0.0;
  return fixAgeMs <= kFreshMs ? 1.0 :
      static_cast<double>(kStaleMs - fixAgeMs) / (kStaleMs - kFreshMs);
}

// Lead the render origin along the measured course. The live pose and bearing
// still own presentation, including at intersections.
inline double predictiveLeadMeters(double speed, uint32_t fixAgeMs,
                                   uint32_t drawMs, double pixelsPerMeter) {
  const double freshness = predictionFreshness(speed, fixAgeMs);
  if (freshness == 0.0 || !std::isfinite(pixelsPerMeter) || pixelsPerMeter <= 0)
    return 0.0;
  const double horizon = std::min<uint32_t>(drawMs, 3200U) / 1000.0;
  return freshness * std::min({speed * horizon, 25.0, 18.0 / pixelsPerMeter});
}

struct RigidFollowTarget {
  map_transform::WorldPoint center;
  double bearing;
  bool compact = false;
};

constexpr int kMaximumForwardHandoffOffset = 3;

// Compare upper ground landmarks in two anchored crops. A positive offset
// absorbs a backward step with one translation of the whole incoming image.
inline int forwardHandoffOffset(const map_projection::Projection &outgoing,
                                const map_projection::Projection &incoming,
                                int outgoingInset, int incomingInset,
                                double outgoingShiftY, int incomingShiftY) {
  double recoil = 0.0;
  for (const int aboveRider : {150, 183}) {
    const double y = incoming.anchorY() - aboveRider;
    const auto world = incoming.worldForGround(
        incoming.groundForScreen(incoming.anchorX(), y));
    const auto old = outgoing.projectWorld(world);
    if (!old.valid)
      continue;
    const double last = old.y - outgoingInset + outgoingShiftY;
    const double next = y - incomingInset + incomingShiftY;
    recoil = std::max(recoil, last - next);
  }
  return static_cast<int>(std::lround(std::min(
      recoil, static_cast<double>(kMaximumForwardHandoffOffset))));
}

struct ForwardHandoff {
  int offset = 0;
  int displayedBaseShift = 0;
  bool displayed = false;

  int remaining(int baseShift) const {
    if (!displayed)
      return offset;
    // Keep one visible pixel of forward movement. Only surplus motion since
    // the last displayed frame can release the offset.
    const bool canRelease = baseShift - displayedBaseShift >= 2;
    return std::max(0, offset - static_cast<int>(canRelease));
  }

  void presented(int baseShift, int appliedOffset) {
    displayedBaseShift = baseShift;
    offset = appliedOffset;
    displayed = true;
  }
};

// Keep the distance between warm camera origins close to one render's worth
// of travel. Larger corrections and real turns keep the regular camera path.
inline RigidFollowTarget rigidFollowTarget(map_transform::WorldPoint previous,
                                         double previousBearing,
                                         map_transform::WorldPoint predicted,
                                         double bearing,
                                         double pixelsPerWorldUnit,
                                         double pixelsPerSecond,
                                         uint32_t recentDrawMs) {
  RigidFollowTarget target{predicted, bearing};
  const double bearingStep = map_presentation::signedHeadingDelta(
      previousBearing * 180.0 / map_presentation::kPi,
      bearing * 180.0 / map_presentation::kPi);
  const double dx = predicted.x - previous.x;
  const double dy = predicted.y - previous.y;
  const double step = std::hypot(dx, dy) * pixelsPerWorldUnit;
  if (!std::isfinite(step) || pixelsPerWorldUnit <= 0.0 ||
      !std::isfinite(pixelsPerSecond) || pixelsPerSecond < 1.0 ||
      pixelsPerSecond > 11.0 || recentDrawMs > 2200 ||
      std::abs(bearingStep) > 12.0)
    return target;

  const double budget = std::clamp(
      pixelsPerSecond * (recentDrawMs + 200U) / 1000.0, 4.0, 11.0);
  // Keep the cap on a catch-up frame if the full apron can still cover the
  // expected pose. Only a larger correction needs the unrestricted path.
  if (step > budget + 32.0)
    return target;
  if (step > budget)
    target.center = {previous.x + dx * budget / step,
                     previous.y + dy * budget / step};
  // Apply a small change in two rendered bearings without transforming any
  // cached pixels. The turn/exit planner continues to own confirmed turns.
  constexpr double kMinorBearingStep = 3.5;
  if (std::abs(bearingStep) > kMinorBearingStep)
    target.bearing = previousBearing +
        std::clamp(bearingStep, -kMinorBearingStep, kMinorBearingStep) *
            map_presentation::kPi / 180.0;
  target.compact = step <= budget + 14.0;
  return target;
}

constexpr uint32_t kTurnPlanningHorizonMs = 3200;

// A turn can need a different map block from the last approach render.
// Reserve time for GPS cadence and worker handoff without advancing the raster
// origin by the same amount. The heading and position still gate publication.
inline double turnLookaheadMeters(double speed, uint32_t fixAgeMs,
                                  uint32_t expectedRenderMs) {
  constexpr uint32_t kSchedulingMarginMs = 1700;
  const double freshness = predictionFreshness(speed, fixAgeMs);
  if (freshness == 0.0)
    return 0.0;
  const uint32_t horizonMs =
      std::min(expectedRenderMs, kTurnPlanningHorizonMs - kSchedulingMarginMs) +
      kSchedulingMarginMs;
  return freshness * std::min(25.0, speed * (horizonMs / 1000.0));
}

// The rider has left the street that a Course Up view faces. An ordinary bend
// stays below this and turns with the next complete frame.
inline bool facesAnotherStreet(double viewBearing, double courseBearing) {
  constexpr double kDegrees = 30.0;
  return std::fabs(map_presentation::signedHeadingDelta(
             viewBearing * 180.0 / map_presentation::kPi,
             courseBearing * 180.0 / map_presentation::kPi)) >= kDegrees;
}

// A frame that faces the old street is no use once the rider has turned. Stop
// drawing it so that the next one starts at once. The stops between complete
// maps are bounded: an erratic course must not keep the map from finishing any
// view. Where the streets show first, a corner ridden in two steps may take a
// second stop.
class TurnedAwayStop {
public:
  void completeMapShown() { stops_ = 0; }

  bool take(double activeBearing, double requestedBearing, double speed,
            bool streetsFirst) {
    if (stops_ >= (streetsFirst ? 2U : 1U) || !std::isfinite(speed) ||
        speed < 1.0 || !facesAnotherStreet(activeBearing, requestedBearing))
      return false;
    ++stops_;
    return true;
  }

private:
  uint8_t stops_ = 0;
};

inline uint64_t projectionSignature(const map_projection::Projection &p) {
  uint64_t hash = 1469598103934665603ULL;
  const auto &c = p.config();
  for (double value : {c.worldOrigin.x, c.worldOrigin.y, c.rotationRad,
                       c.anchorX, c.anchorY, c.topEdgeScale,
                       double(c.rasterCellOffset.x), double(c.rasterCellOffset.y),
                       double(c.zoom), double(c.viewportWidth),
                       double(c.viewportHeight), double(c.mode)}) {
    uint64_t bits = 0;
    std::memcpy(&bits, &value, sizeof(bits));
    hash = (hash ^ bits) * 1099511628211ULL;
  }
  return hash;
}

inline double markerAngle(const map_projection::Projection &projection,
                          map_transform::WorldPoint rider, double heading) {
  const double radians = heading * map_presentation::kPi / 180.0;
  const auto start = projection.projectWorld(rider);
  const auto end = projection.projectWorld(
      {rider.x + std::sin(radians), rider.y + std::cos(radians)});
  if (!start.valid || !end.valid)
    return map_presentation::markerRotationDegrees(
        heading, projection.config().rotationRad);
  return map_presentation::normalizeDegrees(
      std::atan2(end.x - start.x, start.y - end.y) *
      180.0 / map_presentation::kPi);
}

struct LabelSegment {
  double x = 0, y = 0, angle = 0, length = 0;
  bool valid = false;
};

inline LabelSegment projectLabel(const map_projection::Projection &projection,
                                 map_transform::WorldPoint start,
                                 map_transform::WorldPoint end,
                                 bool followRoads) {
  auto a = projection.groundForWorld(start);
  auto b = projection.groundForWorld(end);
  if (!projection.clipSegmentToNearPlane(a, b))
    return {};
  const auto p = projection.projectGround(a);
  const auto q = projection.projectGround(b);
  if (!p.valid || !q.valid)
    return {};
  const double dx = q.x - p.x, dy = q.y - p.y;
  const double length = std::hypot(dx, dy);
  if (!std::isfinite(length) || length < 1e-6)
    return {};
  double angle = followRoads ? std::atan2(dy, dx) : 0.0;
  if (angle > map_presentation::kPi / 2.0)
    angle -= map_presentation::kPi;
  else if (angle < -map_presentation::kPi / 2.0)
    angle += map_presentation::kPi;
  return {(p.x + q.x) / 2.0, (p.y + q.y) / 2.0, angle, length, true};
}

// The accepted raster is only cropped, never transformed. Prove the physical
// crop, including the round panel's area outside a shorter toolbar viewport.
inline bool cropCovered(uint16_t renderWidth, uint16_t renderHeight,
                        uint16_t width, uint16_t height, uint16_t gutter,
                        uint16_t safety, bool round) {
  return map_presentation::frameCoversViewport(
      renderWidth, renderHeight, width, height,
      {gutter + width / 2.0, gutter + height / 2.0},
      {width / 2.0, height / 2.0}, 0.0, safety, round);
}

inline bool needsRefresh(const map_projection::Projection &camera,
                         map_transform::WorldPoint target,
                         double bearingRad) {
  const auto p = camera.projectWorld(target);
  return !p.valid ||
         std::hypot(p.x - camera.anchorX(), p.y - camera.anchorY()) >=
             kPositionTolerancePixels ||
         std::fabs(map_presentation::signedHeadingDelta(
             camera.config().rotationRad * 180.0 / map_presentation::kPi,
             bearingRad * 180.0 / map_presentation::kPi)) >=
             kBearingToleranceDegrees;
}

// Only a compatible ordinary camera can reuse a street-preview refinement.
// Planned turns and recovery pairs own a different rendering sequence.
inline bool streetPreviewServes(const map_projection::Projection &preview,
                                map_transform::WorldPoint center, double rotation,
                                bool cameraTurn, bool exitPair) {
  return !cameraTurn && !exitPair && !needsRefresh(preview, center, rotation);
}

// A single worker owns the actual decoded blocks. This descriptor is a lease
// over that worker's current complete rectangular block set, not a second
// geometry cache. It is invalidated BEFORE any loader/evictor mutates the set.
struct PreparedScene {
  int32_t minX = 0, minY = 0, maxX = 0, maxY = 0;
  uint32_t mapEpoch = 0, generation = 0;
  bool valid = false;

  bool covers(uint32_t epoch, int32_t x0, int32_t y0,
              int32_t x1, int32_t y1) const {
    return valid && epoch == mapEpoch && x0 >= minX && y0 >= minY &&
           x1 <= maxX && y1 <= maxY;
  }
  void invalidate() { valid = false; }
  void prepared(uint32_t epoch, int32_t x0, int32_t y0,
                int32_t x1, int32_t y1) {
    mapEpoch = epoch;
    minX = x0; minY = y0; maxX = x1; maxY = y1;
    ++generation;
    valid = true;
  }
};
static_assert(sizeof(PreparedScene) <= 32, "scene metadata must remain bounded");

class Lag {
public:
  void observe(bool required, uint32_t nowMs) {
    if (!required) { pending_ = false; return; }
    if (!pending_) { since_ = nowMs; pending_ = true; }
  }
  void reflected(uint32_t requestMs) {
    if (pending_ && static_cast<int32_t>(requestMs - since_) > 0)
      since_ = requestMs;
  }
  uint32_t age(uint32_t nowMs) const { return pending_ ? nowMs - since_ : 0; }
  bool expired(uint32_t nowMs) const { return age(nowMs) > kMaximumLagMs; }
private:
  uint32_t since_ = 0;
  bool pending_ = false;
};

} // namespace map_camera
