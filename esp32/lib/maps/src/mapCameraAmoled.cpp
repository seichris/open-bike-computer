#if defined(WAVESHARE_AMOLED_175) || defined(WAVESHARE_AMOLED_206)
/**
 * @file mapCameraAmoled.cpp
 * @brief The AMOLED family's stable camera: refresh requests when the
 *        presented rider or bearing drifts from the visible frame.
 */

#include "maps.hpp"
#include "../../gps/gps.hpp"
#include "mapCamera.hpp"
#include "mapPresentation.hpp"
#include "../../ble_navigation/ble_navigation.hpp"
#include "../../gui/src/mainScr.hpp"
#include "../../renderer_diagnostics/renderer_diagnostics.hpp"

#include <cmath>

extern Gps gps;

void Maps::serviceStableCamera(uint32_t nowMs) {
  if (!map_profile_protocol::STABLE_CAMERA_ENABLED ||
      !publishedMapFrame || !hasVisibleProjection)
    return;
  const bool current = renderResultStillCurrent(visibleRenderResult);
  const auto target = visibleRenderResult.followPosition && hasPresentedPose
      ? map_transform::WorldPoint{presentedPose.position.x, presentedPose.position.y}
      : visibleRenderResult.center;
  double bearing = visibleRenderResult.rotationRad;
  if (rotationMode == ROT_NORTH_UP)
    bearing = 0;
  else if (hasPresentedPose && presentedPose.headingValid)
    bearing = -presentedPose.headingDegrees * map_presentation::kPi / 180.0;
  const bool required = !current ||
      map_camera::needsRefresh(visibleProjection, target, bearing);
  cameraLag.observe(required, nowMs);
  renderer_diagnostics::CameraSample sample;
  sample.enabled = true;
  sample.hidden = false;
  sample.updateRequired = required;
  sample.frameSequence = visibleRenderResult.version.sequence;
  sample.sceneGeneration = visibleRenderResult.sceneGeneration;
  sample.sceneReused = visibleRenderResult.sceneReused;
  sample.requestedAtMs = visibleRenderResult.requestedAtMs;
  sample.observedAtMs = nowMs;
  sample.lagMs = cameraLag.age(nowMs);
  sample.displayedBearingTenths = static_cast<int16_t>(std::lround(
      visibleRenderResult.rotationRad * 1800 / map_presentation::kPi));
  sample.targetBearingTenths = static_cast<int16_t>(std::lround(
      bearing * 1800 / map_presentation::kPi));
  sample.markerAngleTenths = hasPresentedPose && presentedPose.headingValid
      ? static_cast<uint16_t>(std::lround(map_camera::markerAngle(
            visibleProjection, {presentedPose.position.x, presentedPose.position.y},
            presentedPose.headingDegrees) * 10)) % 3600
      : 0;
  sample.effectiveTopScalePermille = visibleProjection.isBirdsEye()
      ? static_cast<uint16_t>(std::lround(visibleProjection.config().topEdgeScale * 1000))
      : 1000;
  sample.requestedMode = isMapGuidanceScreenActive()
      ? mapRenderSettings.mapNavigationRotationMode : mapRenderSettings.mapRotationMode;
  sample.effectiveMode = visibleRenderResult.effectiveRotationMode;
  sample.labelDensity = visibleRenderResult.labelDensity;
  sample.labelOrientation = visibleRenderResult.labelOrientation;
  renderer_diagnostics::noteCameraForWindow(
      visibleRenderResult.version.diagnosticsWindowId, sample);
  cameraEvidence = sample;
#if FIRMWARE_DIAGNOSTICS
  if (renderer_tuning::kDesignReplayEnabled &&
      visibleRenderResult.version.diagnosticsWindowId != 0 &&
      visibleRenderResult.followPosition && hasPresentedPose &&
      gps.gpsData.headingValid && gps.gpsData.heading < 360 &&
      uint32_t(nowMs - lastMovingCameraSampleMs_) >= 250U) {
    lastMovingCameraSampleMs_ = nowMs;
    const double course = gps.gpsData.heading * map_presentation::kPi / 180.0;
    const double scale = std::cos(gps.gpsData.latitude * map_presentation::kPi / 180.0);
    const double dx = (target.x - visibleRenderResult.center.x) * scale;
    const double dy = (target.y - visibleRenderResult.center.y) * scale;
    Serial.printf(
        "CAMBENCH window=%lu profile=%s zoom=%u t=%lu frame=%lu req=%lu "
        "fix=%lu course=%u mapBearing=%d speed=%u alongCm=%ld crossCm=%ld "
        "leadCm=%ld turnFrame=%u fixAgeMs=%lu\n",
        (unsigned long)visibleRenderResult.version.diagnosticsWindowId,
        renderer_tuning::name(visibleRenderResult.tuningProfile), (unsigned)zoom,
        (unsigned long)nowMs, (unsigned long)sample.frameSequence,
        (unsigned long)sample.requestedAtMs,
        (unsigned long)presentedPose.sourceTimestampMs,
        (unsigned)gps.gpsData.heading, (int)sample.displayedBearingTenths,
        (unsigned)gps.gpsData.speed,
        std::lround(100.0 * (dx * std::sin(course) + dy * std::cos(course))),
        std::lround(100.0 * (dx * std::cos(course) - dy * std::sin(course))),
        std::lround(100.0 * visibleRenderResult.cameraLeadMeters),
        visibleRenderResult.cameraTurn ? 1U : 0U,
        (unsigned long)presentedPose.observationAgeMs);
  }
#endif
  // Start exit recovery immediately, then limit retries if the worker queue
  // is busy. A submitted exit request clears the pending flag.
  const bool requestDue = exitRecoveryPending_
      ? uint32_t(nowMs - lastExitRecoveryAttemptMs_) >= map_camera::kRefreshIntervalMs
      : required && viewPresenter.retryDue(nowMs) &&
            uint32_t(nowMs - lastCameraRequestMs) >= map_camera::kRefreshIntervalMs;
  if (requestDue) {
    if (exitRecoveryPending_)
      lastExitRecoveryAttemptMs_ = nowMs;
    RenderRequest request;
    if (buildRenderRequest(zoom, nowMs, request) && submitRenderRequest(request))
      lastCameraRequestMs = nowMs;
  }
}

bool Maps::readyFrameCovered(const RenderResult &ready, bool projectedValid,
                             double projectedX, double projectedY,
                             double rotationDelta) const {
  return map_profile_protocol::STABLE_CAMERA_ENABLED
      ? map_camera::cropCovered(
          ready.renderWidth, ready.renderHeight,
          ready.viewportWidth, ready.viewportHeight,
          ready.overscanPixels, MAP_RENDER_SAFETY_PIXELS,
          MAP_RENDER_ROUND_VIEWPORT)
      : projectedValid && map_presentation::frameCoversViewport(
          ready.renderWidth, ready.renderHeight,
          ready.viewportWidth, ready.viewportHeight,
          {projectedX, projectedY},
          {ready.projection.anchorX() - ready.overscanPixels,
           ready.projection.anchorY() - ready.overscanPixels},
          rotationDelta, MAP_RENDER_SAFETY_PIXELS,
          MAP_RENDER_ROUND_VIEWPORT);
}

void Maps::captureRequestProvenance(RenderRequest &request) const {
  // The AMOLED scheduler keys its base frames on the course fix alone.
  (void)request;
}
#endif
