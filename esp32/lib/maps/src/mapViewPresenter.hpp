/**
 * @file mapViewPresenter.hpp
 * @brief One host-testable presentation policy for the flat standalone map:
 *        pan, pinch, awaiting an eligible raster, and easing back to rest.
 *
 * Three cameras are kept apart:
 *   - the requested camera (centre, zoom, follow) the renderer is asked for;
 *   - the accepted raster with the projection it was really drawn with;
 *   - the effective screen camera, which is that raster seen through a
 *     Placement (screen = scale * raster + offset).
 *
 * Everything drawn over the map (image transform, rider marker, route line)
 * reads the same Snapshot, so a raster swap and its rebased placement reach
 * the panel in one UI update. At rest the placement is the identity crop and
 * the caller's ordinary stable-camera code runs unchanged.
 */

#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

#include "mapTransform.hpp"

namespace map_view_presenter {

constexpr uint32_t kEaseDurationMs = 160;
// A requested camera that has produced no eligible raster for this long, or
// failed this many times in a row, is reported as exhausted. The held view
// stays on screen and touch keeps working; only the retry cadence changes.
constexpr uint32_t kAwaitDeadlineMs = 8000;
constexpr uint8_t kFailureLimit = 3;
constexpr uint32_t kRetryBaseDelayMs = 250;
constexpr uint32_t kRetryMaximumDelayMs = 2000;
// The image is positioned on whole pixels and scaled in 1/256 steps. One
// pixel of spare raster beyond the panel absorbs both.
constexpr double kCoverageMarginPixels = 1.0;
constexpr double kRestPixelTolerance = 0.5;
constexpr double kCameraMatchPixels = 0.75;
constexpr double kImageScaleSteps = 256.0;
constexpr double kMaximumImageScale = 8.0;

struct ScreenPoint {
  double x = 0.0;
  double y = 0.0;
};

/** screen = scale * raster + offset, in map-tile pixels. */
struct Placement {
  double scale = 1.0;
  ScreenPoint offset{};

  ScreenPoint toScreen(ScreenPoint raster) const {
    return {scale * raster.x + offset.x, scale * raster.y + offset.y};
  }

  ScreenPoint toRaster(ScreenPoint screen) const {
    return {(screen.x - offset.x) / scale, (screen.y - offset.y) / scale};
  }
};

/** A complete flat frame and the camera it was actually rendered with. */
struct Raster {
  uint32_t sequence = 0;
  map_transform::WorldPoint center{}; // world point drawn at `anchor`
  ScreenPoint anchor{};               // raster pixel of `center`
  uint8_t zoom = 0;
  double rotationRad = 0.0;
  double width = 0.0;
  double height = 0.0;
  ScreenPoint rest{}; // tile position of raster pixel (0, 0) when shown as rendered
  bool follow = false;

  bool valid() const {
    return width > 0.0 && height > 0.0 &&
           zoom >= map_transform::kMinimumRuntimeZoom &&
           zoom <= map_transform::kMaximumRuntimeZoom;
  }

  double worldScale() const { return map_transform::worldToScreenScale(zoom); }

  ScreenPoint project(map_transform::WorldPoint world) const {
    const auto delta = map_transform::worldToScreen(
        {world.x - center.x, world.y - center.y}, zoom, rotationRad);
    return {anchor.x + delta.x, anchor.y + delta.y};
  }

  map_transform::WorldPoint unproject(ScreenPoint raster) const {
    const auto delta = map_transform::screenToWorld(
        {raster.x - anchor.x, raster.y - anchor.y}, zoom, rotationRad);
    return {center.x + delta.x, center.y + delta.y};
  }

  Placement restPlacement() const { return {1.0, rest}; }

  /** Where the camera centre sits on the tile when the raster is at rest. */
  ScreenPoint anchorOnScreen() const {
    return {rest.x + anchor.x, rest.y + anchor.y};
  }
};

/** The physical region that must never show past the raster's edge. */
struct Panel {
  ScreenPoint center{};
  double halfWidth = 0.0;
  double halfHeight = 0.0;

  bool valid() const { return halfWidth > 0.0 && halfHeight > 0.0; }
};

inline Panel panelFor(double tileWidth, double tileHeight, bool round) {
  Panel panel;
  panel.center = {tileWidth * 0.5, tileHeight * 0.5};
  if (round) {
    // The bounding square of the circle, as the drag preview has always used.
    const double radius = std::max(tileWidth, tileHeight) * 0.5;
    panel.halfWidth = radius;
    panel.halfHeight = radius;
  } else {
    panel.halfWidth = tileWidth * 0.5;
    panel.halfHeight = tileHeight * 0.5;
  }
  return panel;
}

/** The camera the renderer is being asked for. */
struct Camera {
  map_transform::WorldPoint center{};
  uint8_t zoom = map_transform::kMinimumRuntimeZoom;
  bool follow = true;
};

enum class Phase : uint8_t { Rest, Panning, Pinching, Awaiting, Easing };
enum class Verdict : uint8_t { Present, Defer };

struct Snapshot {
  Phase phase = Phase::Rest;
  bool hasRaster = false;
  bool identity = true;
  bool exhausted = false;
  Placement placement{};
  ScreenPoint focal{};
  uint32_t rasterSequence = 0;
  uint8_t rasterZoom = 0;
  double effectiveScale = 0.0; // world units to panel pixels
};

/** What the image widget is given: whole pixels and a 1/256 scale. */
struct ImageTransform {
  int32_t left = 0;
  int32_t top = 0;
  int32_t pivotX = 0;
  int32_t pivotY = 0;
  uint32_t scale = static_cast<uint32_t>(kImageScaleSteps);

  ScreenPoint toScreen(ScreenPoint raster) const {
    const double factor = scale / kImageScaleSteps;
    return {left + pivotX + factor * (raster.x - pivotX),
            top + pivotY + factor * (raster.y - pivotY)};
  }
};

inline double quantizeScale(double scale) {
  return std::floor(scale * kImageScaleSteps + 0.5) / kImageScaleSteps;
}

/** Smallest scale at which the raster can still cover the panel. */
inline double minimumCoveringScale(const Raster &raster, const Panel &panel,
                                   double margin = kCoverageMarginPixels) {
  if (!raster.valid() || !panel.valid())
    return 1.0;
  const double needed =
      std::max((2.0 * (panel.halfWidth + margin)) / raster.width,
               (2.0 * (panel.halfHeight + margin)) / raster.height);
  // A raster smaller than the panel cannot cover it at any useful scale; it
  // is shown as rendered and centred instead of being magnified to fit.
  const double snapped = std::ceil(needed * kImageScaleSteps - 1e-9) /
                         kImageScaleSteps;
  return std::min(1.0, snapped);
}

inline bool covers(const Placement &placement, const Raster &raster,
                   const Panel &panel, double margin = 0.0) {
  if (!raster.valid() || !panel.valid() || !(placement.scale > 0.0))
    return false;
  constexpr double epsilon = 1e-6;
  const double left = panel.center.x - panel.halfWidth - margin;
  const double right = panel.center.x + panel.halfWidth + margin;
  const double top = panel.center.y - panel.halfHeight - margin;
  const double bottom = panel.center.y + panel.halfHeight + margin;
  return placement.offset.x <= left + epsilon &&
         placement.offset.x + placement.scale * raster.width >=
             right - epsilon &&
         placement.offset.y <= top + epsilon &&
         placement.offset.y + placement.scale * raster.height >=
             bottom - epsilon;
}

/** Re-scale about a screen point, which keeps its raster point in place. */
inline Placement scaledAbout(const Placement &placement, double scale,
                             ScreenPoint pivot) {
  const ScreenPoint held = placement.toRaster(pivot);
  return {scale, {pivot.x - scale * held.x, pivot.y - scale * held.y}};
}

/**
 * Nearest placement that leaves no panel pixel outside the raster. The scale
 * is raised about `pivot` first, then each axis is slid inside its limits.
 */
inline Placement clampToCoverage(Placement placement, const Raster &raster,
                                 const Panel &panel, ScreenPoint pivot,
                                 double margin = kCoverageMarginPixels) {
  if (!raster.valid() || !panel.valid())
    return placement;
  const double minimum = minimumCoveringScale(raster, panel, margin);
  if (!(placement.scale >= minimum))
    placement = scaledAbout(placement, minimum, pivot);
  else if (placement.scale > kMaximumImageScale)
    placement = scaledAbout(placement, kMaximumImageScale, pivot);

  const auto slide = [&](double offset, double center, double half,
                         double extent) {
    const double low = center + half + margin - placement.scale * extent;
    const double high = center - half - margin;
    if (low > high)
      return center - placement.scale * extent * 0.5;
    return std::min(high, std::max(low, offset));
  };
  placement.offset.x = slide(placement.offset.x, panel.center.x,
                             panel.halfWidth, raster.width);
  placement.offset.y = slide(placement.offset.y, panel.center.y,
                             panel.halfHeight, raster.height);
  return placement;
}

/**
 * The placement of `to` that shows the same thing `from` shows through
 * `shown`: the world point under `focal` stays under it and the effective
 * world-to-panel scale is unchanged. With equal rotations every other point
 * stays put as well, whatever centre `to` was rendered around.
 */
inline Placement carry(const Raster &from, const Placement &shown,
                       const Raster &to, ScreenPoint focal) {
  const double scale = shown.scale * from.worldScale() / to.worldScale();
  const map_transform::WorldPoint world =
      from.unproject(shown.toRaster(focal));
  const ScreenPoint point = to.project(world);
  return {scale, {focal.x - scale * point.x, focal.y - scale * point.y}};
}

/** True when the raster is a rendering of the requested camera. */
inline bool matches(const Raster &raster, const Camera &requested) {
  if (!raster.valid() || raster.zoom != requested.zoom)
    return false;
  if (requested.follow)
    return raster.follow;
  const auto delta = map_transform::worldToScreen(
      {raster.center.x - requested.center.x,
       raster.center.y - requested.center.y},
      raster.zoom, raster.rotationRad);
  return std::hypot(delta.x, delta.y) <= kCameraMatchPixels;
}

/**
 * Camera centre that puts `world` at `screen` once a raster of `zoom` is at
 * rest. Renderer centres are whole world units, so the result is rounded.
 */
inline map_transform::WorldPoint centerPlacing(const Raster &basis,
                                               map_transform::WorldPoint world,
                                               ScreenPoint screen,
                                               uint8_t zoom) {
  const ScreenPoint anchor = basis.anchorOnScreen();
  const auto delta = map_transform::screenToWorld(
      {screen.x - anchor.x, screen.y - anchor.y}, zoom, basis.rotationRad);
  return {std::round(world.x - delta.x), std::round(world.y - delta.y)};
}

inline bool nearlyEqual(const Placement &a, const Placement &b) {
  return std::fabs(a.scale - b.scale) < 0.5 / kImageScaleSteps &&
         std::fabs(a.offset.x - b.offset.x) <= kRestPixelTolerance &&
         std::fabs(a.offset.y - b.offset.y) <= kRestPixelTolerance;
}

/** Whole-pixel image transform that draws `placement` to within half a pixel. */
inline ImageTransform imageTransformFor(const Placement &placement,
                                        const Raster &raster,
                                        ScreenPoint focal) {
  ImageTransform transform;
  transform.scale = static_cast<uint32_t>(std::max(
      1.0, std::floor(placement.scale * kImageScaleSteps + 0.5)));
  const double factor = transform.scale / kImageScaleSteps;
  const ScreenPoint held = placement.toRaster(focal);
  transform.pivotX = static_cast<int32_t>(std::min(
      std::max(0.0, raster.width - 1.0),
      std::max(0.0, std::floor(held.x + 0.5))));
  transform.pivotY = static_cast<int32_t>(std::min(
      std::max(0.0, raster.height - 1.0),
      std::max(0.0, std::floor(held.y + 0.5))));
  transform.left = map_transform::quantizePixel(
      placement.offset.x - transform.pivotX * (1.0 - factor));
  transform.top = map_transform::quantizePixel(
      placement.offset.y - transform.pivotY * (1.0 - factor));
  return transform;
}

class Presenter {
public:
  /** Lifecycle reset: forget the raster, any gesture and any wait. */
  void reset() { *this = Presenter(); }

  /**
   * The map screen was left with its raster still valid: drop the gesture,
   * wait or ease, and show the accepted raster as rendered.
   */
  void abandon() {
    if (hasRaster_)
      enterRest();
    else
      reset();
  }

  void setPanel(const Panel &panel) { panel_ = panel; }

  Phase phase() const { return phase_; }
  bool engaged() const { return phase_ != Phase::Rest; }
  bool fingerDown() const {
    return phase_ == Phase::Panning || phase_ == Phase::Pinching;
  }
  bool hasRaster() const { return hasRaster_; }
  bool exhausted() const { return exhausted_; }
  uint8_t failures() const { return failures_; }
  const Raster &raster() const { return raster_; }

  Snapshot snapshot() const {
    Snapshot view;
    view.phase = phase_;
    view.hasRaster = hasRaster_;
    view.exhausted = exhausted_;
    view.focal = focal_;
    if (!hasRaster_)
      return view;
    const Placement rest = raster_.restPlacement();
    view.placement = phase_ == Phase::Rest ? rest : shown_;
    view.identity = phase_ == Phase::Rest;
    view.rasterSequence = raster_.sequence;
    view.rasterZoom = raster_.zoom;
    view.effectiveScale = raster_.worldScale() * view.placement.scale;
    return view;
  }

  /** Advance easing and the await deadline. Call once per UI tick. */
  Snapshot sample(uint32_t nowMs) {
    if (phase_ == Phase::Easing) {
      const uint32_t elapsed = nowMs - easeStartMs_;
      if (elapsed >= easeDurationMs_) {
        enterRest();
      } else {
        const double remaining =
            1.0 - static_cast<double>(elapsed) / easeDurationMs_;
        const double eased = 1.0 - remaining * remaining * remaining;
        const Placement rest = raster_.restPlacement();
        Placement between;
        between.scale =
            easeFrom_.scale + (rest.scale - easeFrom_.scale) * eased;
        between.offset.x =
            easeFrom_.offset.x + (rest.offset.x - easeFrom_.offset.x) * eased;
        between.offset.y =
            easeFrom_.offset.y + (rest.offset.y - easeFrom_.offset.y) * eased;
        shown_ = bounded(between);
      }
    } else if (phase_ == Phase::Awaiting && !exhausted_ &&
               static_cast<uint32_t>(nowMs - awaitStartedMs_) >=
                   kAwaitDeadlineMs) {
      exhausted_ = true;
    }
    return snapshot();
  }

  /**
   * Whether a finished raster may replace the one on screen. A rendering of
   * the requested camera always may. An earlier compatible job may only when
   * it covers the view being held; otherwise the worker should move on.
   */
  Verdict evaluate(const Raster &next, const Camera &requested) const {
    if (!next.valid() || fingerDown())
      return Verdict::Defer;
    if (phase_ == Phase::Rest || !hasRaster_ || !panel_.valid())
      return Verdict::Present;
    if (matches(next, requested))
      return Verdict::Present;
    return covers(carried(next), next, panel_) ? Verdict::Present
                                               : Verdict::Defer;
  }

  /**
   * Swap to `next`. Outside rest the placement is rebased on the raster's
   * actual camera so the picture on the panel does not move; easing to rest
   * starts only once the raster is a rendering of the requested camera.
   */
  void accept(const Raster &next, const Camera &requested, uint32_t nowMs) {
    if (!next.valid())
      return;
    if (phase_ == Phase::Rest || !hasRaster_ || !panel_.valid()) {
      raster_ = next;
      hasRaster_ = true;
      enterRest();
      return;
    }
    if (fingerDown()) {
      // Publication is withheld while a finger is down. If a caller swaps
      // anyway, the gesture carries on from the same picture.
      const map_transform::WorldPoint held =
          raster_.unproject(pinchRasterPoint_);
      base_ = carry(raster_, base_, next, focal_);
      raw_ = carry(raster_, raw_, next, focal_);
      const Placement shown = carried(next);
      raster_ = next;
      pinchRasterPoint_ = raster_.project(held);
      shown_ = bounded(shown);
      return;
    }
    const Placement shown = carried(next);
    const bool wasEasing = phase_ == Phase::Easing;
    const uint32_t elapsed = nowMs - easeStartMs_;
    raster_ = next;
    shown_ = bounded(shown);
    if (matches(raster_, requested)) {
      const uint32_t duration =
          wasEasing && elapsed < easeDurationMs_ ? easeDurationMs_ - elapsed
                                                 : kEaseDurationMs;
      startEase(nowMs, duration);
      return;
    }
    if (phase_ != Phase::Awaiting) {
      phase_ = Phase::Awaiting;
      awaitStartedMs_ = nowMs;
    }
  }

  bool beginPan(uint32_t nowMs) {
    if (!beginGesture(nowMs))
      return false;
    focal_ = panel_.center;
    lastPanOffset_ = {};
    phase_ = Phase::Panning;
    return true;
  }

  /**
   * `cameraOffset` is the whole drag so far, in the camera's direction (the
   * picture moves the other way). The picture follows each increment and
   * stops at the raster's edge, so reversing there responds at once; the
   * full offset is kept as intent for the requested camera.
   */
  void updatePan(ScreenPoint cameraOffset) {
    if (phase_ != Phase::Panning)
      return;
    raw_ = base_;
    raw_.offset.x -= cameraOffset.x;
    raw_.offset.y -= cameraOffset.y;
    Placement moved = shown_;
    moved.offset.x -= cameraOffset.x - lastPanOffset_.x;
    moved.offset.y -= cameraOffset.y - lastPanOffset_.y;
    lastPanOffset_ = cameraOffset;
    shown_ = bounded(moved);
  }

  /** Release: the camera asked for is the full drag, shown or not. */
  Camera endPan(ScreenPoint cameraOffset, uint8_t requestedZoom,
                uint32_t nowMs) {
    updatePan(cameraOffset);
    return releasePan(raw_, requestedZoom, nowMs);
  }

  /**
   * A second finger arrived: the pinch takes over the picture under the
   * fingers, so the camera asked for is the one actually on screen.
   */
  Camera handPanToPinch(uint8_t requestedZoom, uint32_t nowMs) {
    return releasePan(shown_, requestedZoom, nowMs);
  }

  bool beginPinch(ScreenPoint focal, bool followPivot, uint32_t nowMs) {
    if (!beginGesture(nowMs))
      return false;
    followPivot_ = followPivot;
    focal_ = followPivot ? raster_.anchorOnScreen() : focal;
    pinchRasterPoint_ = base_.toRaster(focal_);
    phase_ = Phase::Pinching;
    return true;
  }

  void updatePinch(double ratio, ScreenPoint focal) {
    if (phase_ != Phase::Pinching)
      return;
    if (!(ratio > 0.0) || !std::isfinite(ratio))
      ratio = 1.0;
    if (!followPivot_)
      focal_ = focal;
    const double worldScale = raster_.worldScale();
    const double closest = map_transform::worldToScreenScale(
                               map_transform::kMinimumRuntimeZoom) /
                           worldScale;
    const double farthest = map_transform::worldToScreenScale(
                                map_transform::kMaximumRuntimeZoom) /
                            worldScale;
    raw_.scale = std::min(closest, std::max(farthest, base_.scale * ratio));
    raw_.offset = {focal_.x - raw_.scale * pinchRasterPoint_.x,
                   focal_.y - raw_.scale * pinchRasterPoint_.y};
    shown_ = bounded(raw_);
  }

  /**
   * Runtime zoom nearest to the scale the fingers have brought the picture
   * to. It is measured from the raster on screen, so a pinch begun while an
   * earlier one still waits or eases settles where this one left the picture
   * and not where the earlier request would have put it. The full pinch
   * counts, including the part a bounded preview could not show.
   */
  uint8_t pinchZoom() const {
    if (!hasRaster_)
      return map_transform::kMinimumRuntimeZoom;
    return map_transform::nearestRuntimeZoom(raster_.worldScale() *
                                             raw_.scale);
  }

  /**
   * Release: the zoom asked for is pinchZoom(), and the world point first
   * touched lands under the fingers at it. A following map keeps following
   * the rider.
   */
  Camera endPinch(double ratio, ScreenPoint focal, uint32_t nowMs,
                  const Camera *previousRequest = nullptr) {
    Camera requested;
    requested.zoom = hasRaster_ ? raster_.zoom
                                : map_transform::kMinimumRuntimeZoom;
    if (phase_ != Phase::Pinching)
      return requested;
    updatePinch(ratio, focal);
    requested.zoom = pinchZoom();
    if (previousRequest && requested.zoom == previousRequest->zoom) {
      settle(*previousRequest, nowMs, false);
      return *previousRequest;
    }
    requested.follow = followPivot_;
    requested.center = centerPlacing(
        raster_, raster_.unproject(pinchRasterPoint_), focal_, requested.zoom);
    settle(requested, nowMs, true);
    return requested;
  }

  /** The gesture was abandoned; the requested camera did not change. */
  void cancelGesture(const Camera &requested, uint32_t nowMs) {
    if (!fingerDown())
      return;
    settle(requested, nowMs, false);
  }

  /** A render for the awaited camera failed. Rest keeps its usual retry. */
  void noteFailure(uint32_t nowMs) {
    if (phase_ != Phase::Awaiting)
      return;
    if (failures_ < UINT8_MAX)
      ++failures_;
    const uint8_t doublings = static_cast<uint8_t>(
        std::min<int>(failures_ - 1, 8));
    const uint32_t delay =
        exhausted_ ? kRetryMaximumDelayMs
                   : std::min<uint32_t>(kRetryMaximumDelayMs,
                                        kRetryBaseDelayMs << doublings);
    retryNotBeforeMs_ = nowMs + delay;
    retryGated_ = true;
    if (failures_ >= kFailureLimit)
      exhausted_ = true;
  }

  /** False only while a failed wait is backing off before its next request. */
  bool retryDue(uint32_t nowMs) const {
    if (phase_ != Phase::Awaiting || !retryGated_)
      return true;
    return static_cast<int32_t>(nowMs - retryNotBeforeMs_) >= 0;
  }

private:
  Placement carried(const Raster &next) const {
    return carry(raster_, shown_, next, focal_);
  }

  Placement bounded(Placement placement) const {
    placement = scaledAbout(placement, quantizeScale(placement.scale), focal_);
    return clampToCoverage(placement, raster_, panel_, focal_);
  }

  void enterRest() {
    phase_ = Phase::Rest;
    shown_ = raster_.restPlacement();
    failures_ = 0;
    exhausted_ = false;
    retryGated_ = false;
  }

  bool beginGesture(uint32_t nowMs) {
    if (!hasRaster_ || !panel_.valid())
      return false;
    (void)sample(nowMs);
    if (phase_ == Phase::Rest)
      shown_ = raster_.restPlacement();
    base_ = shown_;
    raw_ = shown_;
    return true;
  }

  Camera releasePan(const Placement &intent, uint8_t requestedZoom,
                    uint32_t nowMs) {
    Camera requested;
    requested.zoom = map_transform::clampRuntimeZoom(requestedZoom);
    requested.follow = false;
    if (phase_ != Phase::Panning)
      return requested;
    const ScreenPoint anchor = raster_.anchorOnScreen();
    requested.center = centerPlacing(
        raster_, raster_.unproject(intent.toRaster(anchor)), anchor,
        requested.zoom);
    settle(requested, nowMs, true);
    return requested;
  }

  void settle(const Camera &requested, uint32_t nowMs, bool committed) {
    if (committed) {
      failures_ = 0;
      exhausted_ = false;
      retryGated_ = false;
    }
    if (matches(raster_, requested)) {
      startEase(nowMs, kEaseDurationMs);
      return;
    }
    phase_ = Phase::Awaiting;
    awaitStartedMs_ = nowMs;
  }

  void startEase(uint32_t nowMs, uint32_t durationMs) {
    if (nearlyEqual(shown_, raster_.restPlacement())) {
      enterRest();
      return;
    }
    easeFrom_ = shown_;
    easeStartMs_ = nowMs;
    easeDurationMs_ = std::max<uint32_t>(1, durationMs);
    phase_ = Phase::Easing;
    failures_ = 0;
    exhausted_ = false;
    retryGated_ = false;
  }

  Panel panel_{};
  Raster raster_{};
  bool hasRaster_ = false;
  Phase phase_ = Phase::Rest;
  Placement shown_{};
  Placement base_{};
  Placement raw_{};
  ScreenPoint focal_{};
  ScreenPoint lastPanOffset_{};
  ScreenPoint pinchRasterPoint_{};
  bool followPivot_ = false;
  Placement easeFrom_{};
  uint32_t easeStartMs_ = 0;
  uint32_t easeDurationMs_ = kEaseDurationMs;
  uint32_t awaitStartedMs_ = 0;
  uint32_t retryNotBeforeMs_ = 0;
  uint8_t failures_ = 0;
  bool exhausted_ = false;
  bool retryGated_ = false;
};

} // namespace map_view_presenter
