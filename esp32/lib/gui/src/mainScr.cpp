/**
 * @file mainScr.cpp
 * @author Jordi Gauchía (jgauchia@jgauchia.com)
 * @brief  LVGL - Main Screen
 * @version 0.2.2
 * @date 2025-05
 */

#include "mainScr.hpp"
#include "../../battery/battery.hpp"
#include "../../power/power.hpp"
#include "../../gps/gps.hpp"
#include "../../tft/tft.hpp"
#include "mainScreenRegistry.hpp"
#include "worldRadioScr.hpp"
#include "elevationScr.hpp"
#include "rideGaugeScr.hpp"
#include "clockFaceScr.hpp"
#include "musicScr.hpp"
#include "../../apple_media/apple_media_client.hpp"
#include "../../ble_navigation/ble_navigation.hpp" // Access mapRenderSettings
#include "../../ble_navigation/gps_input_freshness.hpp"
#include "../../ble_navigation/screen_configuration.hpp"
#include "mapSchedulerFamily.hpp"
#include "../../device_debug/device_debug_camera.hpp"
#include "../../route_overlay/route_overlay.hpp"
#include "../../ride_automation/ride_automation_runtime.hpp"
#include "destinationPicker.hpp"
#include "guiLayout.hpp"
#include "mapGuidanceLayout.hpp"
#include "mapGuidanceOverlay.hpp"
#include "mapRenderPolicy.hpp"
#include "mapTileTransition.hpp"
#include "navigationContentMode.hpp"
#include "nearbyScr.hpp"
#include "uiUpdatePolicy.hpp"
#include "../../ble_navigation/workout_telemetry_runtime.hpp"
#include "../../utils/src/mapTapArbiter.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <ctime>
#include <type_traits>
#include "../../panel/panelSelect.hpp"
#include "../../utils/src/mapPinchZoom.hpp"
#include "../../i18n/format.hpp"
// #include "../../compass/compass.hpp"

using i18n::Text;
using i18n::tr;

lv_timer_t *mainTimer = nullptr; // Main Screen Timer, paused until loadMainScreen()
bool isMainScreen = false; // Flag to indicate main screen is selected

bool isScrolled = true;    // Flag to indicate when tileview was scrolled
bool isReady = false;      // Flag to indicate when tileview scroll was finished
bool isScrollingMap = false;  // Flag to indicate if map is scrolling
bool canScrollMap = true;     // SIMPLIFIED: Always allow map scrolling
uint8_t activeTile = 0;       // Current active tile

extern Gps gps;
extern Battery battery;
extern Power power;


lv_obj_t *navTile;
lv_obj_t *rideStatsTile;
static lv_obj_t *speedTile;
static lv_obj_t *powerCadenceTile;
static lv_obj_t *clockTile;
static lv_obj_t *musicTile;
lv_obj_t *batteryStatusTile;
lv_obj_t *worldRadioTile;
lv_obj_t *elevationTile;
lv_obj_t *mapTile;

static lv_obj_t *mapMemoryNotice;
static lv_obj_t *mapGuidanceOverlay;
static lv_obj_t *mapGuidanceStreet;
static lv_obj_t *mapGuidanceArrow;
static lv_obj_t *mapGuidanceDistance;
// The visible Map + Navigation screen's "Show Street Name" setting.
static bool mapGuidanceStreetShown = true;
static uint8_t mapGuidanceSize = map_guidance_layout::kDefaultSize;
static map_tile_transition::State mapTileTransition;
static bool mapTileHiddenForMemoryPressure = false;
static uint32_t mapTileTransitionStartedMs = 0;
static bool mapTileTransitionUsedRenderAhead = false;
static bool mapRenderAheadPending = false;
static tileName mapRenderAheadTile = MAP;
static uint32_t mapRenderAheadInstanceID = 0;
static uint32_t mapRenderAheadProfileSignature = 0;
static uint8_t activeScreenInstanceIndex =
    screen_configuration::kInvalidInstanceIndex;
static uint32_t activeScreenInstanceID = 0;
static uint32_t activeScreenPayloadSignature = 0;
static uint32_t mapRenderInstanceID = 0;
static uint8_t mapRenderInstanceType = DEVICE_SCREEN_MAP;
static uint32_t mapRenderProfileSignature = 0;
static ui_update_policy::ChangeTracker uiChangeTracker;
static uint32_t lastRideStatsUpdateMs = 0;

namespace {

constexpr uint64_t FNV_OFFSET = 1469598103934665603ULL;
constexpr uint64_t FNV_PRIME = 1099511628211ULL;

template <typename T> void hashScalar(uint64_t &hash, const T &value) {
  static_assert(std::is_trivially_copyable<T>::value,
                "UI signatures only accept scalar values");
  const auto *bytes = reinterpret_cast<const uint8_t *>(&value);
  for (std::size_t index = 0; index < sizeof(T); ++index) {
    hash ^= bytes[index];
    hash *= FNV_PRIME;
  }
}

void hashText(uint64_t &hash, const char *text, std::size_t maximumLength) {
  if (text == nullptr) {
    const uint8_t empty = 0;
    hashScalar(hash, empty);
    return;
  }
  const std::size_t length = strnlen(text, maximumLength);
  for (std::size_t index = 0; index < length; ++index) {
    hash ^= static_cast<uint8_t>(text[index]);
    hash *= FNV_PRIME;
  }
  hashScalar(hash, length);
}

template <typename T>
void hashOptionalMetric(uint64_t &hash,
                        const workout_telemetry::OptionalMetric<T> &metric) {
  hashScalar(hash, metric.available);
  if (metric.available) {
    hashScalar(hash, metric.value);
  }
}

uint64_t navigationSignature() {
  const NavigationData navigation = getCurrentNavigationData();
  uint64_t hash = FNV_OFFSET;
  hashScalar(hash, navigation.iconID);
  hashScalar(hash, navigation.distance);
  hashText(hash, navigation.action, sizeof(navigation.action));
  hashText(hash, navigation.street, sizeof(navigation.street));
  if (activeTile == NAV) {
    const DestinationCatalogSnapshot catalog = getDestinationCatalogSnapshot();
    const DestinationPickerStatusSnapshot status =
        getDestinationPickerStatusSnapshot();
    hashScalar(hash, catalog.revision);
    hashScalar(hash, status.revision);
  }
  return hash;
}

uint64_t gpsSignature(uint32_t nowMs) {
  uint64_t hash = FNV_OFFSET;
  // Where packet identity is presentation provenance (the e-paper), identical
  // coordinates from a newer accepted BLE fix must still advance the
  // foreground/disposition state.
  const map_scheduler::FixProvenance provenance = map_scheduler::fixProvenance();
  if (provenance.tracked) {
    hashScalar(hash, provenance.sequence);
    hashScalar(hash, provenance.capturedAtMs);
  }
  const auto sourceSample = gps_input_freshness::presentationSample(
      gps.presentationSample, bleNavServer.getDebugStats().gpsSource);
  // A source can expire without changing any GPSDATA field. Make that
  // transition invalidate Ride Stats so its stale status and speed update.
  hashScalar(hash, gps_input_freshness::presentationStatusBits(sourceSample,
                                                                nowMs));
  // Phone totals can expire, or lose their session, without a GPSDATA change.
  hashScalar(hash, phoneRideTotalsFresh(nowMs));
  hashScalar(hash, gps.gpsData.satellites);
  hashScalar(hash, gps.gpsData.fixMode);
  hashScalar(hash, isGpsFixed);
  hashScalar(hash, gps.gpsData.altitude);
  hashScalar(hash, gps.gpsData.speed);
  hashScalar(hash, gps.presentationSample.source);
  hashScalar(hash, sourceSample.speedTenthsKmh);
  hashScalar(hash, gps.gpsData.distanceTraveled);
  hashScalar(hash, gps.gpsData.elapsedSeconds);
  hashScalar(hash, gps.gpsData.routeRemaining);
  hashScalar(hash, gps.gpsData.hasRouteRemaining);
  hashScalar(hash, gps.gpsData.latitude);
  hashScalar(hash, gps.gpsData.longitude);
  hashScalar(hash, gps.gpsData.heading);
  hashScalar(hash, gps.gpsData.headingValid);
  hashScalar(hash, gps.gpsData.hdop);
  hashScalar(hash, gps.gpsData.pdop);
  hashScalar(hash, gps.gpsData.vdop);
  hashScalar(hash, gps.gpsData.satInView);
  return hash;
}

uint64_t workoutSignature(uint32_t nowMs) {
  const workout_telemetry::Snapshot snapshot =
      workout_telemetry_runtime::snapshot(nowMs);
  const workout_telemetry::State &state = snapshot.state;
  uint64_t hash = FNV_OFFSET;
  // A lease change can change Ride Stats while the last sample stays put.
  hashScalar(hash, bleNavServer.hasRideWriter());
  hashScalar(hash, state.sessionState);
  hashScalar(hash, state.sessionToken);
  hashScalar(hash, state.lastCoreReceivedAtMs);
  hashScalar(hash, state.lastExtendedReceivedAtMs);
  hashScalar(hash, state.pendingUnavailableCoreReceivedAtMs);
  hashScalar(hash, state.coreReceived);
  hashScalar(hash, state.extendedReceived);
  hashScalar(hash, state.transportUnavailable);
  hashScalar(hash, state.pendingUnavailableCore);
  hashOptionalMetric(hash, state.elapsedSeconds);
  hashOptionalMetric(hash, state.distanceMeters);
  hashOptionalMetric(hash, state.speedCentimetersPerSecond);
  hashOptionalMetric(hash, state.maximumSpeedCentimetersPerSecond);
  hashOptionalMetric(hash, state.currentHeartRateBpm);
  hashScalar(hash, state.sourceFlags);
  hashOptionalMetric(hash, state.averageHeartRateBpm);
  hashOptionalMetric(hash, state.activeEnergyTenthsKilocalorie);
  hashOptionalMetric(hash, state.cyclingPowerWatts);
  hashOptionalMetric(hash, state.cyclingCadenceTenthsRpm);
  hashOptionalMetric(hash, state.currentHeartRateZone);
  hashOptionalMetric(hash, state.altitudeMeters);
  hashOptionalMetric(hash, state.heartRateZoneCount);
  // Origin and zone frames can arrive after the core/extended pair. A live
  // zone can also expire in the snapshot without receiving another frame.
  hashScalar(hash, state.originReceived);
  hashOptionalMetric(hash, state.wallElapsedSeconds);
  hashScalar(hash, state.pauseOrigin);
  hashScalar(hash, state.cadenceSumTenthsRpm);
  hashScalar(hash, state.cadenceSampleCount);
  if constexpr (workout_zones::ENABLED) {
    const auto hashZone = [&](const workout_zones::Metric &zone) {
      hashScalar(hash, zone.received);
      hashScalar(hash, zone.sequence);
      hashScalar(hash, zone.receivedAtMs);
      hashScalar(hash, zone.current);
    };
    hashZone(state.zones.heartRate);
    hashZone(state.zones.power);
  }
  hashScalar(hash, snapshot.stale);
  hashScalar(hash, snapshot.sensorsStale);
  const ride_automation_runtime::UiSnapshot automation =
      ride_automation_runtime::uiSnapshot(nowMs);
  hashScalar(hash, automation.phase);
  hashScalar(hash, automation.error);
  hashScalar(hash, automation.progressPercent);
  hashScalar(hash, automation.decisionSequence);
  hashScalar(hash, automation.remainingSeconds);
  return hash;
}

void hashScreenMapSettings(uint64_t &hash,
                           const ScreenMapRenderSettings &settings) {
  hashScalar(hash, settings.minPolygonSize);
  hashScalar(hash, settings.detailLevel);
  hashScalar(hash, settings.routeLineWidth);
  hashScalar(hash, settings.streetLineWidth);
  hashScalar(hash, settings.positionMarkerScale);
  hashScalar(hash, settings.zoomLevel);
  hashScalar(hash, settings.visibilityMask);
  hashScalar(hash, settings.show3DDetails);
}

uint64_t settingsSignature() {
  uint64_t hash = FNV_OFFSET;
  hashScreenMapSettings(hash, mapRenderSettings.mapStyle);
  hashScreenMapSettings(hash, mapRenderSettings.mapNavigationStyle);
  hashScalar(hash, mapRenderSettings.mapRotationMode);
  hashScalar(hash, mapRenderSettings.mapNavigationRotationMode);
  hashScalar(hash, mapRenderSettings.tapToSwitchScreens);
  hashScalar(hash, mapRenderSettings.enabledScreensMask);
  hashScalar(hash, mapRenderSettings.defaultScreen);
  hashScalar(hash, mapRenderSettings.disconnectedSleepTimeoutSeconds);
  hashScalar(hash, mapRenderSettings.navigationOverlayVisibilityMask);
  hashScalar(hash, mapRenderSettings.mapTheme);
  hashScalar(hash, zoom);
  return hash;
}

ui_update_policy::SourceSignatures captureSourceSignatures(uint32_t nowMs) {
  static uint64_t cachedWorkoutSignature = FNV_OFFSET;
  static uint64_t cachedDeviceBatterySignature = FNV_OFFSET;
  static uint32_t lastWorkoutSampleMs = 0;
  static uint32_t lastDeviceBatterySampleMs = 0;

  if (ui_update_policy::cadenceDue(
          nowMs, lastWorkoutSampleMs,
          ui_update_policy::kRideStatsPeriodMs)) {
    cachedWorkoutSignature = workoutSignature(nowMs);
  }
  if (ui_update_policy::cadenceDue(
          nowMs, lastDeviceBatterySampleMs,
          ui_update_policy::kDeviceBatteryPeriodMs)) {
    uint8_t percentage = 0;
    bool charging = false;
    const bool available = battery.readBatteryStatus(percentage, charging);
    cachedDeviceBatterySignature = FNV_OFFSET;
    hashScalar(cachedDeviceBatterySignature, available);
    if (available) {
      hashScalar(cachedDeviceBatterySignature, percentage);
      hashScalar(cachedDeviceBatterySignature, charging);
    }
  }

  ui_update_policy::SourceSignatures signatures;
  signatures[ui_update_policy::Source::Navigation] = navigationSignature();
  signatures[ui_update_policy::Source::Gps] = gpsSignature(nowMs);
  signatures[ui_update_policy::Source::Route] = routeOverlay.revision();
  signatures[ui_update_policy::Source::Workout] = cachedWorkoutSignature;
  uint64_t phoneBattery = FNV_OFFSET;
  const int16_t phoneLevel = getPhoneBatteryLevelPercent();
  const bool phoneCharging = isPhoneBatteryCharging();
  hashScalar(phoneBattery, phoneLevel);
  hashScalar(phoneBattery, phoneCharging);
  signatures[ui_update_policy::Source::PhoneBattery] = phoneBattery;
  signatures[ui_update_policy::Source::Settings] = settingsSignature();
  signatures[ui_update_policy::Source::DeviceBattery] =
      cachedDeviceBatterySignature;
  return signatures;
}

void setHiddenIfChanged(lv_obj_t *object, bool hidden) {
  if (object == nullptr || lv_obj_has_flag(object, LV_OBJ_FLAG_HIDDEN) == hidden) {
    return;
  }
  if (hidden) {
    lv_obj_add_flag(object, LV_OBJ_FLAG_HIDDEN);
  } else {
    lv_obj_clear_flag(object, LV_OBJ_FLAG_HIDDEN);
  }
}

void setLabelTextIfChanged(lv_obj_t *label, const char *text) {
  if (label != nullptr && text != nullptr &&
      strcmp(lv_label_get_text(label), text) != 0) {
    lv_label_set_text(label, text);
  }
}

void setImageAngleIfChanged(lv_obj_t *image, int16_t angle) {
  if (image != nullptr && lv_img_get_angle(image) != angle) {
    lv_img_set_angle(image, angle);
  }
}

} // namespace

Maps mapView;

#if DEVICE_REMOTE_DEBUG
renderer_diagnostics::CameraSample device_debug::captureMapCameraForPanelFrame() {
  return mapView.captureCameraMetadata();
}
#endif
static map_tap_arbiter::Controller mapTapController;
static bool currentCourseUpHeading(uint16_t &headingDegrees);

static map_render_policy::Fix currentMapFix() {
  uint16_t headingDegrees = 0;
  const bool headingValid = currentCourseUpHeading(headingDegrees);
  return {gps.gpsData.latitude, gps.gpsData.longitude, headingDegrees,
          headingValid};
}

void requestMapRender(map_render_policy::Reason reason) {
  map_scheduler::request(reason);
  mapView.isPosMoved = true;
  mapView.redrawMap = true;
}

// Two-finger Map zoom exists where the touch controller reports a second
// contact (board::touch::multiTouch); every other board keeps the controller
// idle and the helpers below answer as if no second contact ever arrived.
[[maybe_unused]] static map_pinch_zoom::Controller mapPinchController;

[[maybe_unused]] static bool standaloneMapAcceptsMultiTouch() {
  return isMainScreen &&
         (activeTile == MAP
#if MAP_POIS_RUNTIME_ENABLED
          || (activeTile == NEARBY && nearby_screen::showingMap())
#endif
          );
}

[[maybe_unused]] static map_pinch_zoom::Frame
pinchFrameFromTouch(const waveshare_board::touch::TouchFrame &touchFrame) {
  map_pinch_zoom::Frame frame;
  frame.sequence = touchFrame.sequence;
  frame.count = touchFrame.count;
  for (uint8_t index = 0; index < frame.count && index < 2; ++index) {
    frame.contacts[index] = {
        touchFrame.contacts[index].id,
        static_cast<int16_t>(touchFrame.contacts[index].x),
        static_cast<int16_t>(touchFrame.contacts[index].y)};
  }
  return frame;
}

static void processMapPinchZoom() {
  if constexpr (!board::touch::multiTouch) {
    return;
  }
  const auto touchFrame = getTouchFrameSnapshot();
  const bool viewPinch = mapView.isViewPinchActive();
  map_pinch_zoom::Decision decision;
  if (!standaloneMapAcceptsMultiTouch()) {
    decision = mapPinchController.cancelForContext(touchFrame.count);
  } else {
    if (touchFrame.count >= 2 &&
        (mapView.isDragPreviewActive() ||
         mapView.isDragSettlementPending())) {
      mapView.handoffDragPreviewToPinch();
    }
    decision = mapPinchController.update(pinchFrameFromTouch(touchFrame),
                                         zoom, viewPinch);
  }

  switch (decision.action) {
  case map_pinch_zoom::Action::Begin:
    mapTapController.cancel();
    if (!mapView.beginPinchPreview(decision.midpointX, decision.midpointY,
                                   zoom)) {
      (void)mapPinchController.cancelForContext(touchFrame.count);
      mapView.cancelPinchPreview();
    }
    break;
  case map_pinch_zoom::Action::Update:
    mapView.updatePinchPreview(decision.previewRatio, decision.midpointX,
                               decision.midpointY);
    break;
  case map_pinch_zoom::Action::Commit: {
    // The map view has the last word on the zoom: it settles on the picture
    // the fingers left on screen, which the recognizer cannot see.
    const uint8_t previousZoom = zoom;
    zoom = mapView.commitPinchZoom(decision.targetZoom, decision.previewRatio,
                                   decision.midpointX, decision.midpointY);
    if (!viewPinch || zoom != previousZoom)
      requestMapRender(map_render_policy::Reason::Zoom);
    break;
  }
  case map_pinch_zoom::Action::Cancel:
    mapView.cancelPinchPreview();
    break;
  case map_pinch_zoom::Action::None:
    break;
  }
}

bool mapPinchOwnsInput() {
  if constexpr (board::touch::multiTouch) {
    return mapPinchController.ownsInput();
  }
  return false;
}

bool mapPinchBlocksMapRender() {
  if constexpr (board::touch::multiTouch) {
    return mapPinchController.blocksMapRender();
  }
  return false;
}

bool mapMultiTouchSuppressesPrimary() {
  if constexpr (board::touch::multiTouch) {
    return isPrimaryTouchSuppressed();
  }
  return false;
}

static uint8_t currentMapTouchContactCount() {
  if constexpr (board::touch::multiTouch) {
    return getTouchFrameSnapshot().count;
  } else if constexpr (board::display::touch) {
    return touchPressed ? 1 : 0;
  } else {
    return 0;
  }
}

static void processDeferredMapTap() {
  const bool standaloneMapActive =
      isMainScreen && activeTile == MAP && canScrollMap &&
      mapRenderSettings.tapToSwitchScreens;
  if (mapTapController.consumeIfReady(
          millis(), standaloneMapActive, currentMapTouchContactCount(),
          mapPinchOwnsInput())) {
    log_i("MAP SHORT TAP: grace period complete, cycling main screen");
    showNextMainScreen();
  }
}

static void serviceMapPinchZoomOutBackdrop() {
  if constexpr (!board::touch::multiTouch) {
    return;
  }
  static uint32_t idleSinceMs = 0;
  const bool canPrepare =
      isMainScreen && activeTile == MAP &&
      zoom < map_transform::kMaximumRuntimeZoom &&
      !mapPinchOwnsInput() && !isScrollingMap && !mapView.isPosMoved &&
      !mapView.redrawMap && currentMapTouchContactCount() == 0;
  const bool hasPreparedBackdrop = mapView.hasPinchZoomOutBackdrop(zoom);
  if (!canPrepare || hasPreparedBackdrop) {
    idleSinceMs = 0;
    return;
  }

  const uint32_t now = millis();
  constexpr uint32_t kBackdropIdleDelayMs = 240;
  if (idleSinceMs == 0) {
    idleSinceMs = now;
    return;
  }
  if (static_cast<uint32_t>(now - idleSinceMs) < kBackdropIdleDelayMs)
    return;

  (void)mapView.preparePinchZoomOutBackdrop(zoom);
  // A touch can interrupt preparation. Require another quiet interval before
  // retrying so map input remains responsive.
  idleSinceMs = millis();
}

bool isMapScreenActive() { return activeTile == MAP || activeTile == NEARBY; }

void raiseMapLayer(lv_obj_t *layer) {
#if MAP_POIS_RUNTIME_ENABLED
  lv_obj_t *const nearbyOverlay = nearby_screen::overlay();
  if (activeTile == NEARBY && nearbyOverlay != nullptr &&
      !lv_obj_has_flag(nearbyOverlay, LV_OBJ_FLAG_HIDDEN)) {
    // Keep map sprites immediately below the visible Nearby controls, even
    // between marker refreshes or while the chooser is open.
    const auto controlsIndex = lv_obj_get_index(nearbyOverlay);
    const auto layerIndex = lv_obj_get_index(layer);
    lv_obj_move_to_index(layer, layerIndex < controlsIndex
                                    ? controlsIndex - 1
                                    : controlsIndex);
    return;
  }
#endif
  lv_obj_move_foreground(layer);
}


bool isMapGuidanceScreenActive() { return activeTile == MAP_GUIDANCE; }

bool shouldInterruptMapRenderForScreenCycle() {
  if (!isMainScreen) {
    return false;
  }

  if (activeTile == MAP || activeTile == NEARBY) {
    return mapPinchBlocksMapRender() || hasUnattemptedTouchInterrupt();
  }
  if (activeTile != MAP_GUIDANCE) {
    return false;
  }

  // The BOOT button always handles the forward action. On Map + Navigation,
  // also use the touch controller's interrupt hint when tap-to-switch is
  // enabled so a new tap can pre-empt the synchronous vector renderer before
  // LVGL consumes the touch event.
  if (waveshareBootScreenCyclePending ||
      digitalRead(BOARD_BOOT_PIN) == LOW) {
    return true;
  }
  if constexpr (board::display::touch) {
    return mapRenderSettings.tapToSwitchScreens &&
           (touchPressed || digitalRead(TCH_I2C_INT) == LOW);
  }
  return false;
}

static const ScreenMapRenderSettings &mapStyleSettingsForTile(tileName tile) {
  return map_profile_protocol::select(mapRenderSettings.mapStyle,
                                      mapRenderSettings.mapNavigationStyle,
                                      tile == MAP_GUIDANCE);
}

const ScreenMapRenderSettings &currentMapStyleSettings() {
  return mapStyleSettingsForTile(static_cast<tileName>(activeTile));
}

uint32_t currentScreenInstanceID() { return activeScreenInstanceID; }

uint32_t currentMapRenderInstanceID() { return mapRenderInstanceID; }

uint8_t currentMapRenderInstanceType() { return mapRenderInstanceType; }

uint32_t currentMapRenderProfileSignature() {
  return mapRenderProfileSignature;
}

static MapGuidanceOverlayParts mapGuidanceParts() {
  return {mapGuidanceOverlay, mapGuidanceStreet, mapGuidanceArrow,
          mapGuidanceDistance};
}

static void applyMapGuidanceLayout(bool streetShown, uint8_t size) {
  mapGuidanceStreetShown = streetShown;
  mapGuidanceSize = size;
  setMapGuidanceLayout(mapGuidanceParts(), streetShown, size);
}

static void applyMapInstanceProfile(
    const screen_configuration_protocol::ScreenInstance &instance) {
  if (instance.type != screen_configuration_protocol::ScreenType::Map &&
      instance.type != screen_configuration_protocol::ScreenType::Nearby &&
      instance.type !=
          screen_configuration_protocol::ScreenType::MapNavigation) {
    return;
  }
  const auto source = screen_configuration::effectiveMapProfile(instance.mapProfile);
  ScreenMapRenderSettings &target =
      instance.type != screen_configuration_protocol::ScreenType::MapNavigation
          ? mapRenderSettings.mapStyle
          : mapRenderSettings.mapNavigationStyle;
  target.minPolygonSize = source.minPolygonSize;
  target.detailLevel = source.detailLevel;
  target.routeLineWidth = source.routeLineWidth;
  target.streetLineWidth = source.streetLineWidth;
  target.positionMarkerScale = source.positionMarkerScale;
  target.zoomLevel = source.zoomLevel;
  target.visibilityMask =
      source.visibilityMask &
      map_profile_protocol::VISIBILITY_RENDER_FEATURE_MASK &
      (instance.type == screen_configuration_protocol::ScreenType::Nearby
           ? ~map_profile_protocol::VISIBILITY_POI_MASK : UINT32_MAX);
  target.show3DDetails = source.shows3DMapDetails();
  target.labelDensity = source.labelDensity;
  target.labelLanguageMode = source.labelLanguageMode;
  target.labelTextSize = source.labelTextSize;
  target.labelOrientation = source.labelOrientation;
  mapRenderSettings.navigationOverlayVisibilityMask =
      source.visibilityMask & MAP_VISIBILITY_OVERLAY_MASK;
  if (instance.type == screen_configuration_protocol::ScreenType::Map ||
      instance.type == screen_configuration_protocol::ScreenType::Nearby) {
    mapRenderSettings.mapRotationMode = source.rotationMode;
  } else {
    mapRenderSettings.mapNavigationRotationMode = source.rotationMode;
    mapRenderSettings.mapNavigationBirdsEyeEnabled = source.birdsEyeEnabled;
    mapRenderSettings.mapNavigationBirdsEyePerspective =
        source.birdsEyePerspective;
    mapRenderSettings.mapNavigation3DBuildingsEnabled =
        source.buildings3DEnabled;
    applyMapGuidanceLayout(source.streetNameShown, source.guidanceSize);
  }
  mapRenderInstanceID = instance.id;
  mapRenderInstanceType = static_cast<uint8_t>(instance.type);
  mapRenderProfileSignature =
      screen_configuration::mapProfileSignature(instance);
}

const screen_configuration_protocol::RideStatsLayout &
currentRideStatsLayout() {
  static const screen_configuration_protocol::RideStatsLayout defaultLayout{};
  if (!screen_configuration::isReady())
    return defaultLayout;
  const auto &snapshot = screen_configuration::activeSnapshot();
  const uint8_t index = screen_configuration::findInstanceIndex(
      snapshot.document, activeScreenInstanceID);
  if (index == screen_configuration::kInvalidInstanceIndex ||
      snapshot.document.instances[index].type !=
          screen_configuration_protocol::ScreenType::RideStats) {
    return defaultLayout;
  }
  return snapshot.document.instances[index].rideStatsLayout;
}

static void tapCycleScreenEvent(lv_event_t *event);
static void mapGuidanceOverlayTapEvent(lv_event_t *event);
static bool sendWorldRadioRequest(
    const world_radio_protocol::Request &request) {
  return bleNavServer.requestWorldRadio(request);
}
static void cycleFromWorldRadio() { showNextMainScreen(); }
static bool worldRadioTapCyclesScreens() {
  return mapRenderSettings.tapToSwitchScreens != 0;
}
static bool worldRadioPhoneReady() {
  return bleNavServer.canRequestWorldRadio();
}
static bool elevationPhoneConnected() {
  return bleNavServer.isConnected() && bleNavServer.isAuthenticated();
}
static bool elevationProfilesSupported() {
  return bleNavServer.routeElevationSessionActive();
}
static void updateMapGuidanceOverlay();
static void revealPendingMapTileIfReady();

static void acceptPublishedMapFrame(uint32_t nowMs) {
  mapTileTransition.noteFramePublished();
  map_scheduler::markFramePublished(nowMs, currentMapFix);
  revealPendingMapTileIfReady();
}

static int16_t mapInteractionAnchorX() {
  return gui_layout::mapScreenAnchorX(TFT_WIDTH, mapView.mapScrWidth);
}

static int16_t mapInteractionAnchorY() {
  return gui_layout::mapScreenAnchorY(TFT_HEIGHT, mapView.mapScrFull);
}

static bool currentCourseUpHeading(uint16_t &headingDegrees) {
  // Legacy clients encode missing course as zero and prefer a route when
  // possible. Explicit-invalid clients can use any valid measurement first,
  // including true north. Keep the scheduler's modulo normalization.
  const bool preferRoute = !bleNavServer.supportsExplicitInvalidGpsHeading();
  if ((preferRoute || !gps.gpsData.headingValid) &&
      routeOverlay.headingNear(gps.gpsData.latitude, gps.gpsData.longitude,
                               headingDegrees))
    return true;
  if (!gps.gpsData.headingValid) return false;
  headingDegrees = gps.gpsData.heading % 360U;
  return true;
}

static bool isMapBackedTile(uint8_t tile) {
  return main_screen_registry::isMapBacked(static_cast<tileName>(tile));
}

static uint8_t normalizedEnabledScreensMask() {
  return main_screen_registry::normalizedMask(
      mapRenderSettings.enabledScreensMask);
}

static bool isScreenEnabled(tileName tile) {
  return main_screen_registry::isEnabled(tile,
                                         normalizedEnabledScreensMask());
}

static uint8_t normalizedDefaultDeviceScreen() {
  return main_screen_registry::normalizedDefault(
      mapRenderSettings.defaultScreen, normalizedEnabledScreensMask());
}

static tileName configuredDefaultTile() {
  return main_screen_registry::tileForDeviceScreen(normalizedDefaultDeviceScreen());
}

static tileName nextEnabledTile(tileName current) {
  return main_screen_registry::nextEnabled(current,
                                           normalizedEnabledScreensMask());
}

static tileName previousEnabledTile(tileName current) {
  return main_screen_registry::previousEnabled(
      current, normalizedEnabledScreensMask());
}

static bool nextEnabledMapBackedTile(tileName current, tileName &next) {
  return main_screen_registry::nextEnabledMapBacked(
      current, normalizedEnabledScreensMask(), next);
}

static_assert(static_cast<uint8_t>(main_screen_registry::DeviceScreenId::Map) ==
                  DEVICE_SCREEN_MAP);
static_assert(static_cast<uint8_t>(main_screen_registry::DeviceScreenId::Navigation) ==
                  DEVICE_SCREEN_NAVIGATION);
static_assert(static_cast<uint8_t>(main_screen_registry::DeviceScreenId::RideStats) ==
                  DEVICE_SCREEN_RIDE_STATS);
static_assert(static_cast<uint8_t>(main_screen_registry::DeviceScreenId::MapPlusNavigation) ==
                  DEVICE_SCREEN_MAP_PLUS_NAVIGATION);
static_assert(static_cast<uint8_t>(main_screen_registry::DeviceScreenId::BatteryStatus) ==
                  DEVICE_SCREEN_BATTERY_STATUS);
static_assert(static_cast<uint8_t>(main_screen_registry::DeviceScreenId::WorldRadio) ==
                  DEVICE_SCREEN_WORLD_RADIO);
static_assert(static_cast<uint8_t>(main_screen_registry::DeviceScreenId::Elevation) ==
                  DEVICE_SCREEN_ELEVATION);
static_assert(static_cast<uint8_t>(main_screen_registry::DeviceScreenId::Nearby) ==
                  DEVICE_SCREEN_NEARBY);
static_assert(main_screen_registry::SUPPORTED_MASK ==
                  DEVICE_SCREEN_SUPPORTED_MASK);
static bool configuredInstance(uint8_t index,
                               const screen_configuration_protocol::ScreenInstance *&instance) {
  if (!screen_configuration::isReady())
    return false;
  const auto &document = screen_configuration::activeSnapshot().document;
  if (index >= document.instanceCount)
    return false;
  instance = &document.instances[index];
  return true;
}

static void showScreenInstance(uint8_t index);

static bool isGuidanceNavigating() {
  return routeOverlay.hasRoute() || hasCurrentNavigationData();
}

static int16_t navigationArrowAngle(uint8_t iconID) {
  switch (iconID) {
  case 2: // NavigationIconID.left
    return -900;
  case 3: // NavigationIconID.right
    return 900;
  case 4: // NavigationIconID.uTurn
    return 1800;
  case 1: // NavigationIconID.straight
  default:
    return 0;
  }
}

static void setNavigationDistanceLabel(lv_obj_t *label,
                                       uint16_t distanceMeters) {
  distanceMeters = map_scheduler::presentedDistanceMeters(distanceMeters);
  char text[24];
  if (distanceMeters >= 1000) {
    const uint16_t deciKilometers = (distanceMeters + 50U) / 100U;
    snprintf(text, sizeof(text), "%u%c%u km", deciKilometers / 10U, i18n::decimalPoint(),
             deciKilometers % 10U);
  } else {
    snprintf(text, sizeof(text), "%u m", distanceMeters);
  }
  setLabelTextIfChanged(label, text);
}

static void applyMapRotationForTile(tileName tile) {
  if (tile == MAP_GUIDANCE) {
    const Maps::RotationMode desiredMode =
        map_profile_protocol::guidanceCourseUp(
            isGuidanceNavigating(), mapRenderSettings.mapNavigationRotationMode)
            ? Maps::ROT_COURSE_UP : Maps::ROT_NORTH_UP;
    if (mapView.rotationMode != desiredMode) {
      mapView.rotationMode = desiredMode;
      if (desiredMode == Maps::ROT_NORTH_UP) {
        mapView.rotationRad = 0;
      }
      mapView.updateArrowColor();
      requestMapRender(map_render_policy::Reason::Heading);
      log_i("Map guidance: rotation switched to %s",
            desiredMode == Maps::ROT_COURSE_UP ? "Course Up" : "North Up");
    }
    return;
  }

  if (tile != MAP && tile != NEARBY) {
    return;
  }

  if (mapRenderSettings.mapRotationMode == 1 &&
      mapView.rotationMode != Maps::ROT_COURSE_UP) {
    mapView.rotationMode = Maps::ROT_COURSE_UP;
    mapView.updateArrowColor();
    requestMapRender(map_render_policy::Reason::Style);
    log_i("Creating Map: Syncing rotation to Course Up (from settings)");
  } else if (mapRenderSettings.mapRotationMode == 0 &&
             mapView.rotationMode != Maps::ROT_NORTH_UP) {
    mapView.rotationMode = Maps::ROT_NORTH_UP;
    mapView.rotationRad = 0;
    mapView.updateArrowColor();
    requestMapRender(map_render_policy::Reason::Style);
    log_i("Creating Map: Syncing rotation to North Up (from settings)");
  }
}

static void prepareNextMapScreenRenderAhead(tileName current) {
  if (isMapBackedTile(current) || !mapView.hasMapCanvas()) {
    mapRenderAheadPending = false;
    return;
  }

  tileName target = MAP;
  uint32_t targetInstanceID = 0;
  uint32_t targetProfileSignature = 0;
  if (screen_configuration::isReady()) {
    const auto &document = screen_configuration::activeSnapshot().document;
    const uint8_t targetIndex =
        screen_configuration::nextEnabledInstanceOfType(
            document, activeScreenInstanceIndex,
            screen_configuration_protocol::ScreenType::Map,
            screen_configuration_protocol::ScreenType::MapNavigation);
    if (targetIndex == screen_configuration::kInvalidInstanceIndex) {
      mapRenderAheadPending = false;
      return;
    }
    const auto &targetInstance = document.instances[targetIndex];
    target = main_screen_registry::tileForDeviceScreen(static_cast<uint8_t>(targetInstance.type));
    targetInstanceID = targetInstance.id;
    applyMapInstanceProfile(targetInstance);
    targetProfileSignature = mapRenderProfileSignature;
  } else if (!nextEnabledMapBackedTile(current, target)) {
    mapRenderAheadPending = false;
    return;
  }
  if (mapRenderAheadPending && mapRenderAheadTile == target &&
      mapRenderAheadInstanceID == targetInstanceID &&
      mapRenderAheadProfileSignature == targetProfileSignature) {
    return;
  }

  // The visible screen is already a lightweight LVGL tile. Prepare the next
  // map profile on the low-priority worker now, using the existing hidden back
  // buffer, so a later BOOT press only needs the bounded pointer publication.
  applyMapRotationForTile(target);
  const ScreenMapRenderSettings &style = mapStyleSettingsForTile(target);
  const uint32_t nowMs = millis();
  if (!mapView.prepareVectorMapForScreen(style.zoomLevel,
                                         target == MAP_GUIDANCE)) {
    mapRenderAheadPending = false;
    return;
  }

  mapView.isPosMoved = false;
  mapView.redrawMap = false;
  map_scheduler::markSubmittedForRenderAhead(nowMs, currentMapFix);
  mapRenderAheadPending = true;
  mapRenderAheadTile = target;
  mapRenderAheadInstanceID = targetInstanceID;
  mapRenderAheadProfileSignature = targetProfileSignature;
  log_i("UI: render-ahead requested instance=%lu type=%s profile=%lu",
        static_cast<unsigned long>(targetInstanceID),
        target == MAP_GUIDANCE ? "map guidance" : "map",
        static_cast<unsigned long>(mapRenderProfileSignature));
}

static void updateMapGuidanceOverlay() {
  if (!mapGuidanceOverlay || !mapGuidanceStreet || !mapGuidanceArrow ||
      !mapGuidanceDistance) {
    return;
  }

  const bool hasNavigationData = hasCurrentNavigationData();
  if (navigation_content_mode::hidesMapGuidanceOverlay(hasNavigationData)) {
    setMapGuidanceStreet(mapGuidanceParts(), "", "", 0);
    setImageAngleIfChanged(mapGuidanceArrow, 0);
    setLabelTextIfChanged(mapGuidanceDistance, "--");
    setHiddenIfChanged(mapGuidanceOverlay, true);
    return;
  }

  NavigationData navData = getCurrentNavigationData();
  const int16_t arrowAngle = navigationArrowAngle(navData.iconID);
  setMapGuidanceStreet(mapGuidanceParts(), navData.action, navData.street,
                       arrowAngle);
  setImageAngleIfChanged(mapGuidanceArrow, arrowAngle);
  setNavigationDistanceLabel(mapGuidanceDistance, navData.distance);
  if (activeTile == MAP_GUIDANCE && !mapTileTransition.pending && mapTile &&
      (!lv_obj_has_flag(mapTile, LV_OBJ_FLAG_HIDDEN) ||
       mapTileHiddenForMemoryPressure)) {
    setHiddenIfChanged(mapGuidanceOverlay, false);
    lv_obj_move_foreground(mapGuidanceOverlay);
  }
}

static void showMapMemoryNotice(bool visible) {
  if (!mapMemoryNotice ||
      visible != lv_obj_has_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN))
    return;
  if (visible) {
    lv_obj_move_foreground(mapMemoryNotice);
    lv_obj_clear_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN);
  } else {
    lv_obj_add_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN);
  }
}

static void applyMapMemoryPresentation(bool waiting, bool blockPressure,
                                       bool persistentPressure) {
  const bool mapActive =
      isMapBackedTile(activeTile) && !power.shutdownPending();
  const bool guidanceActive = activeTile == MAP_GUIDANCE;
  const bool hasGuidanceOverlay =
      guidanceActive &&
      navigation_content_mode::showsMapGuidanceOverlay(
          hasCurrentNavigationData());
  const auto presentation = map_tile_transition::evaluateMemoryPressure(
      mapActive, guidanceActive, hasGuidanceOverlay, waiting,
      mapTileTransition.pending, mapView.hasPublishedMapFrame(),
      blockPressure, persistentPressure);
  if (presentation.concealStaleMapTile) {
    if (mapTile && !lv_obj_has_flag(mapTile, LV_OBJ_FLAG_HIDDEN)) {
      isScrollingMap = false;
      mapView.cancelDragPreview();
      mapView.resetViewPresentation();
      lv_obj_add_flag(mapTile, LV_OBJ_FLAG_HIDDEN);
    }
    mapTileHiddenForMemoryPressure = true;
    if (presentation.keepGuidanceOverlay && mapGuidanceOverlay) {
      setHiddenIfChanged(mapGuidanceOverlay, false);
      lv_obj_move_foreground(mapGuidanceOverlay);
    }
  } else if (mapTileHiddenForMemoryPressure) {
    mapTileHiddenForMemoryPressure = false;
    if (mapActive && !mapTileTransition.pending && mapTile &&
        mapView.hasPublishedMapFrame()) {
      lv_obj_clear_flag(mapTile, LV_OBJ_FLAG_HIDDEN);
      if (presentation.keepGuidanceOverlay && mapGuidanceOverlay) {
        setHiddenIfChanged(mapGuidanceOverlay, false);
        lv_obj_move_foreground(mapGuidanceOverlay);
      }
    }
  }
  showMapMemoryNotice(presentation.showNotice);
}

static bool prepareVisibleMapUpdate(uint32_t nowMs) {
  if (!isMapBackedTile(activeTile) || power.shutdownPending()) {
    mapTileHiddenForMemoryPressure = false;
    showMapMemoryNotice(false);
    return false;
  }
  if (!mapView.hasMapCanvas() || mapView.surfaceRetryPending())
    mapView.createMapScrSprites();
  const bool waiting = !mapView.hasMapCanvas() || mapView.surfaceRetryPending();
  applyMapMemoryPresentation(waiting, mapView.blockMemoryPressure(),
                             mapView.persistentBlockMemoryPressure());
  if (waiting) return false;

  applyMapRotationForTile(static_cast<tileName>(activeTile));

  // Publication, pose interpolation, front-frame translation, live route, and
  // marker work are all bounded LVGL-owner operations and run at display
  // cadence even while the render worker is busy.
  const bool framePublished = mapView.serviceRenderPipeline(nowMs);
  mapView.updatePositionOverlay();
  if (framePublished) {
    acceptPublishedMapFrame(nowMs);
    applyMapMemoryPresentation(false, mapView.blockMemoryPressure(),
                               mapView.persistentBlockMemoryPressure());
  }
  if (mapView.takeRenderFailure()) {
    map_scheduler::markInterrupted();
    mapView.isPosMoved = true;
    mapView.redrawMap = true;
  } else if (mapView.blockMemoryPressure() && !mapView.isPosMoved &&
             !mapView.hasPendingRenderForCurrentScreen()) {
    mapView.isPosMoved = true;
    mapView.redrawMap = true;
  }
  if (!framePublished && mapTileTransition.pending &&
      !mapView.isPosMoved && !mapView.redrawMap &&
      !mapView.hasPendingRenderForCurrentScreen()) {
    // A render-ahead result can become stale between its off-screen build and
    // this screen entry. Fall back to the normal latest-state request instead
    // of leaving the previous non-map tile visible indefinitely.
    requestMapRender(map_render_policy::Reason::Screen);
  }

  bool navigationOverlayChanged = false;
  if (activeTile == MAP_GUIDANCE) {
    mapView.followGps = true;
    navigationOverlayChanged =
        uiChangeTracker.take(ui_update_policy::Source::Navigation);
    if (navigationOverlayChanged)
      updateMapGuidanceOverlay();
  }

  // A route window can change the resolved course even when the phone has not
  // sent a new GPS fix. Feed that observation through the normal 12-degree
  // policy instead of forcing every sliding route packet to cancel/rebuild the
  // base frame.
  const bool gpsChanged =
      uiChangeTracker.take(ui_update_policy::Source::Gps);
  const bool routeChanged =
      uiChangeTracker.take(ui_update_policy::Source::Route);
  map_scheduler::observe(nowMs, gpsChanged, routeChanged, currentMapFix);
  const bool followPosition =
      mapView.followGps || activeTile == MAP_GUIDANCE;
  const bool courseUp = mapView.rotationMode == Maps::ROT_COURSE_UP;
  const map_scheduler::Decision decision =
      map_scheduler::evaluate(nowMs, followPosition, courseUp);
  if (decision.render) {
    if (followPosition) {
      mapView.followGps = true;
      mapView.centerOnGps(gps.gpsData.latitude, gps.gpsData.longitude);
    } else {
      mapView.isPosMoved = true;
    }
    mapView.redrawMap = true;
  }

  return navigationOverlayChanged;
}

// The face changes once a minute; comparing the presented model keeps the
// one-second poll from touching LVGL in between.
static void updateClockPage(bool force) {
  static clock_face::Model shown{};
  static bool everShown = false;
  // The boot-time map centre is a build default, not where the rider is: sun
  // times wait for a real phone or receiver position and then keep the last.
  static bool positionSeen = false;
  static double latitude = 0.0, longitude = 0.0;
  if (gps.presentationSample.source != RidePositionSource::None) {
    positionSeen = true;
    latitude = gps.gpsData.latitude;
    longitude = gps.gpsData.longitude;
  }
  const clock_face::Model model = clock_face::present(
      {static_cast<int64_t>(time(nullptr)), getLocalTimeSetting(), positionSeen,
       latitude, longitude});
  if (!force && everShown && model == shown)
    return;
  shown = model;
  everShown = true;
  clock_face::show(clockTile, model);
}

static music_screen::Link musicLink() {
  if constexpr (!board::display::touch)
    return music_screen::Link::NoTouch;
  switch (apple_media::linkState()) {
  case apple_media::LinkState::NoPhone: return music_screen::Link::NoPhone;
  case apple_media::LinkState::NeedsPairing: return music_screen::Link::NeedsPairing;
  case apple_media::LinkState::Pairing: return music_screen::Link::Pairing;
  case apple_media::LinkState::Connecting: return music_screen::Link::Connecting;
  case apple_media::LinkState::Ready: return music_screen::Link::Ready;
  case apple_media::LinkState::Unavailable: return music_screen::Link::Unavailable;
  }
  return music_screen::Link::NoPhone;
}

// Runs on the LVGL task from a button tap. The phone answers a command with a
// playback update, which the next poll draws.
static void handleMusicAction(music_screen::Action action) {
  using apple_media::Command;
  switch (action) {
  case music_screen::Action::Pair:
    apple_media::requestPairing();
    break;
  case music_screen::Action::Previous:
    (void)apple_media::sendCommand(Command::PreviousTrack);
    break;
  case music_screen::Action::Next:
    (void)apple_media::sendCommand(Command::NextTrack);
    break;
  case music_screen::Action::Toggle:
    (void)apple_media::sendCommand(
        music_screen::toggleCommand(apple_media::nowPlaying()));
    break;
  }
}

// The presented model changes at most once a second while a track plays, so
// the frequent poll that keeps taps feeling immediate rarely touches LVGL.
static void updateMusicPage(bool force) {
  static music_screen::Model shown{};
  static bool everShown = false;
  music_screen::Input input;
  input.link = musicLink();
  input.now = apple_media::nowPlaying();
  input.nowMs = millis();
  const music_screen::Model model = music_screen::present(input);
  if (!force && everShown && model == shown)
    return;
  shown = model;
  everShown = true;
  music_screen::show(musicTile, model, handleMusicAction);
}

// The iPhone is asked for its media service only while a Music screen exists.
static void serviceMusicLink(uint32_t nowMs) {
  static uint32_t lastServiceMs = 0;
  if (!ui_update_policy::cadenceDue(nowMs, lastServiceMs, 1000))
    return;
  bool configured = false;
  if (screen_configuration::isReady()) {
    const auto &document = screen_configuration::activeSnapshot().document;
    for (uint8_t index = 0; index < document.instanceCount; ++index) {
      const auto &instance = document.instances[index];
      configured |= instance.enabled &&
                    instance.type == screen_configuration::ScreenType::Music;
    }
  }
  // Without a touch panel nobody could tap Pair, so the phone is never asked.
  apple_media::setWanted(configured && board::display::touch);
  apple_media::poll(nowMs);
}

static void updateRidePage(tileName tile, bool animate) {
  switch (tile) {
  case SPEED:
    ride_gauge::showSpeed(speedTile, currentRideViewModel(), animate);
    break;
  case POWER_CADENCE:
    ride_gauge::showPowerCadence(powerCadenceTile, currentRideViewModel(), animate);
    break;
  default:
    lv_obj_send_event(rideStatsTile, LV_EVENT_VALUE_CHANGED, nullptr);
    break;
  }
}

/**
 * @brief Update Main Screen
 *
 */
void updateMainScreen(lv_timer_t *t) {
  (void)t;
  processMapPinchZoom();
  processDeferredMapTap();

  // The 30 ms timer remains the input path for touch responsiveness, but
  // source acquisition is unnecessary while another screen is active.
  if (!isMainScreen) {
    serviceMapPinchZoomOutBackdrop();
    return;
  }

  const uint32_t nowMs = millis();
  // BLE publishes the language atomically. Invalidate drawing on the UI
  // task, including stationary rides with no new samples or navigation.
  static auto drawnLanguage = i18n::Language::English;
  if (const auto language = i18n::activeLanguage(); language != drawnLanguage) {
    drawnLanguage = language;
    if (mapMemoryNotice)
      lv_label_set_text_static(mapMemoryNotice, tr(Text::MapMemoryLow));
    uiChangeTracker.mark(ui_update_policy::Source::Navigation);
    uiChangeTracker.mark(ui_update_policy::Source::Workout);
    uiChangeTracker.mark(ui_update_policy::Source::DeviceBattery);
    if constexpr (screen_configuration_protocol::CLOCK_FACE_ENABLED)
      if (activeTile == CLOCK) updateClockPage(true);
    if constexpr (screen_configuration_protocol::MUSIC_SCREEN_ENABLED)
      if (activeTile == MUSIC) updateMusicPage(true);
  }
  (void)uiChangeTracker.observe(captureSourceSignatures(nowMs));
  const bool navigationOverlayChanged = prepareVisibleMapUpdate(nowMs);
#if MAP_POIS_RUNTIME_ENABLED
  nearby_screen::serviceNearbyScreen(nowMs);
#endif
  if constexpr (screen_configuration_protocol::MUSIC_SCREEN_ENABLED) {
    serviceMusicLink(nowMs);
  }
  // Capture after publication/foreground servicing so the next complete frame
  // records the exact logical state it represents (the e-paper's provenance).
  map_scheduler::captureFrameProvenance();

  if (isScrolled && isMainScreen) {
    switch (activeTile) {
    case MAP:
    case NEARBY:
    case MAP_GUIDANCE:
      break;

    case NAV:
      if (uiChangeTracker.take(ui_update_policy::Source::Navigation)) {
        lv_obj_send_event(navTile, LV_EVENT_VALUE_CHANGED, NULL);
      }
      break;

    case SPEED:
    case POWER_CADENCE:
    case RIDESTATS: {
      constexpr uint32_t rideSources =
          ui_update_policy::sourceMask(ui_update_policy::Source::Gps) |
          ui_update_policy::sourceMask(ui_update_policy::Source::Workout);
      const bool dataChanged = (uiChangeTracker.pending() & rideSources) != 0;
      if (!dataChanged && activeTile != RIDESTATS) break;
      if (ui_update_policy::cadenceDue(
              nowMs, lastRideStatsUpdateMs,
              ui_update_policy::kRideStatsPeriodMs) &&
          (dataChanged || rideStartWorkoutNeedsUpdate(nowMs))) {
        (void)uiChangeTracker.take(rideSources);
        updateRidePage(static_cast<tileName>(activeTile), true);
      }
      break;
    }

    case CLOCK:
      if constexpr (screen_configuration_protocol::CLOCK_FACE_ENABLED) {
        static uint32_t lastClockPollMs = 0;
        if (ui_update_policy::cadenceDue(nowMs, lastClockPollMs, 1000))
          updateClockPage(false);
      }
      break;

    case MUSIC:
      if constexpr (screen_configuration_protocol::MUSIC_SCREEN_ENABLED) {
        static uint32_t lastMusicPollMs = 0;
        if (ui_update_policy::cadenceDue(nowMs, lastMusicPollMs, 200))
          updateMusicPage(false);
      }
      break;

    case BATTERY_STATUS: {
      constexpr uint32_t batterySources =
          ui_update_policy::sourceMask(
              ui_update_policy::Source::PhoneBattery) |
          ui_update_policy::sourceMask(
              ui_update_policy::Source::DeviceBattery);
      if (uiChangeTracker.take(batterySources) != 0) {
        lv_obj_send_event(batteryStatusTile, LV_EVENT_VALUE_CHANGED, NULL);
      }
      break;
    }

    case WORLD_RADIO:
      if constexpr (world_radio_config::ENABLED) {
        updateWorldRadioScr();
      }
      break;

    case ELEVATION:
      // Revision-gated: a no-op until the BLE profile, progress or session changes.
      if constexpr (route_elevation_config::ENABLED) {
        updateElevationScr();
      }
      break;

    default:
      break;
    }
  }

  // Settings handlers already apply the concrete map redraw flags. Consuming
  // the signature prevents stale work from being mistaken for a later visible
  // widget change. Route changes are consumed by prepareVisibleMapUpdate so a
  // material course change can pass through the normal render policy.
  (void)uiChangeTracker.take(ui_update_policy::Source::Settings);

  // Keep maneuver/foreground presentation ahead of render-job submission
  // when both arrive in one cycle. Submission itself is bounded; all storage,
  // parsing, and raster work belongs to the low-priority worker.
  if (!navigationOverlayChanged && isMapBackedTile(activeTile) &&
      mapView.hasMapCanvas() &&
      (mapView.isPosMoved || mapView.redrawMap)) {
    if (shouldInterruptMapRenderForScreenCycle()) {
      return;
    }
    lv_obj_send_event(mapTile, LV_EVENT_VALUE_CHANGED, NULL);
  }

  serviceMapPinchZoomOutBackdrop();
}

/**
 * @brief Update map event
 *
 * @param event
 */
void updateMap(lv_event_t *event) {
  (void)event;
  if (mapPinchBlocksMapRender() || isScrollingMap ||
      mapView.dragPreviewBlocksMapRender(millis())) {
    return;
  }

  if (mapView.isPosMoved) {
    const uint32_t submittedAtMs = millis();
    if (!mapView.generateVectorMap(zoom)) {
      // No UI work was blocked and the last complete frame remains visible.
      // A missing course-up heading is intentionally deferred until either
      // measured course or route geometry becomes valid.
      return;
    }
    mapView.isPosMoved = false;
    map_scheduler::markSubmitted(submittedAtMs, currentMapFix);
    if (mapView.takeDeferredVectorRedraw())
      requestMapRender(map_render_policy::Reason::Heading);
  }

  if (mapView.redrawMap) {
    mapView.displayMap();
    mapView.redrawMap = false;
  }

  revealPendingMapTileIfReady();
}

// LVGL formats labels without float support (lv_conf.h: LV_USE_FLOAT 0), so
// show a dilution of precision as whole tenths.
/**
 * @brief Scrool Map Event
 *
 * @param event
 */
void scrollMapEvent(lv_event_t *event) {
  if (mapPinchOwnsInput()) {
    return;
  }

  if (!canScrollMap) {
    if (activeTile == MAP_GUIDANCE &&
        lv_event_get_code(event) == LV_EVENT_CLICKED) {
      if (mapRenderSettings.tapToSwitchScreens) {
        log_i("MAP GUIDANCE TAP: cycling main screen");
        showNextMainScreen();
      }
    }
    return;
  }

  if (canScrollMap) {
    lv_event_code_t code = lv_event_get_code(event);
    lv_indev_t *indev = lv_event_get_indev(event);
    static int last_x = 0, last_y = 0;
    static bool isDragging = false;
    static bool dragStarted = false;
    static bool dragPreviewStarted = false;
    static uint32_t pressStartTime = 0;
    static bool longPressTriggered = false;
    static int pressStartX = 0, pressStartY = 0;
    static int32_t pendingDx = 0, pendingDy = 0;
    static uint32_t lastDragRedrawTime = 0;
    lv_point_t p;

    auto flushLegacyDragMovement = [](bool force) {
      if (pendingDx == 0 && pendingDy == 0)
        return;

      const uint32_t now = millis();
      const uint32_t DRAG_REDRAW_INTERVAL_MS = 220;
      const int32_t DRAG_REDRAW_MIN_DELTA = 36;
      const int32_t totalDelta = abs(pendingDx) + abs(pendingDy);

      if (!force && lastDragRedrawTime != 0 &&
          now - lastDragRedrawTime < DRAG_REDRAW_INTERVAL_MS &&
          totalDelta < DRAG_REDRAW_MIN_DELTA) {
        return;
      }

      int16_t dx = pendingDx;
      int16_t dy = pendingDy;
      pendingDx = 0;
      pendingDy = 0;
      lastDragRedrawTime = now;

      log_i("LEGACY DRAG FLUSH: dx=%d dy=%d force=%d", dx, dy, force);
      mapView.scrollMap(dx, dy);
      mapView.redrawMap = true;
      lv_obj_send_event(mapTile, LV_EVENT_VALUE_CHANGED, NULL);
    };

    switch (code) {
    case LV_EVENT_PRESSED: {
      mapTapController.cancel();
      lv_indev_get_point(indev, &p);

      // Filter out phantom touches at corner (touch driver error value)
      if (p.x >= 460 && p.y >= 460) {
        log_w("PHANTOM TOUCH IGNORED: x=%d y=%d (corner)", p.x, p.y);
        break;
      }

      last_x = p.x;
      last_y = p.y;
      pressStartX = p.x;
      pressStartY = p.y;
      pressStartTime = millis();
      isDragging = true;
      longPressTriggered = false;
      pendingDx = 0;
      pendingDy = 0;
      lastDragRedrawTime = 0;
      isScrollingMap = true;
      dragStarted = false;
      dragPreviewStarted = false;
      log_i("PRESSED: x=%d y=%d", p.x, p.y);
      break;
    }

    case LV_EVENT_PRESSING: {
      if (!isDragging)
        break; // Guard: only process if we're in a drag session

      lv_indev_get_point(indev, &p);

      int dx = p.x - last_x;
      int dy = p.y - last_y;

      // SANITY FILTER: Reject sudden large jumps (touch driver glitch)
      // A human can't move more than ~100px between samples
      // INCREASED to 400 because low FPS (150ms redraw) allows finger to move
      // further
      const int MAX_JUMP = 400;
      if (abs(dx) > MAX_JUMP || abs(dy) > MAX_JUMP) {
        log_w("GLITCH REJECTED: p(%d,%d) last(%d,%d) jump: dx=%d dy=%d", p.x,
              p.y, last_x, last_y, dx, dy);
        break; // Don't update last_x/y - treat this as invalid data
      }

      const int SCROLL_THRESHOLD = map_drag_preview::kSampleThresholdPx;
      const int DRAG_START_THRESHOLD =
          map_drag_preview::kDragStartThresholdPx;
      int totalMoveX = abs(p.x - pressStartX);
      int totalMoveY = abs(p.y - pressStartY);
      int totalMove = totalMoveX + totalMoveY;

      // Check for long press (1 second hold without significant movement)
      if (!longPressTriggered && pressStartTime > 0) {
        if (totalMoveX < 20 && totalMoveY < 20) {
          // Finger hasn't moved much - check for long press
          if (millis() - pressStartTime > 1800) {
            // Long press detected! Re-enable GPS following
            log_i("LONG PRESS DETECTED: Re-enabling GPS following");
            mapView.followGps = true;
            mapView.centerOnGps(gps.gpsData.latitude, gps.gpsData.longitude);
            requestMapRender(map_render_policy::Reason::Other);
            longPressTriggered = true;
            // Don't process as a scroll
            break;
          }
        } else {
          // Finger moved - this is a scroll, not a long press
          pressStartTime = 0;
        }
      }

      if (!dragStarted) {
        if (totalMove < DRAG_START_THRESHOLD) {
          break;
        }

        dragStarted = true;
        mapTapController.cancel();
        pendingDx = gui_layout::mapDragDelta(p.x - pressStartX);
        pendingDy = gui_layout::mapDragDelta(p.y - pressStartY);
        dragPreviewStarted = mapView.beginDragPreview(zoom);
        if (dragPreviewStarted) {
          mapView.updateDragPreview(static_cast<int16_t>(pendingDx),
                                    static_cast<int16_t>(pendingDy));
#if MAP_POIS_RUNTIME_ENABLED
          nearby_screen::refreshNearbyMarkers(millis());
#endif
        } else {
          pendingDx = 0;
          pendingDy = 0;
        }
        last_x = p.x;
        last_y = p.y;
        pressStartTime = 0;
        log_i("DRAG START: p(%d,%d) start(%d,%d) total=%d", p.x, p.y,
              pressStartX, pressStartY, totalMove);
        break;
      }

      if (abs(dx) > SCROLL_THRESHOLD || abs(dy) > SCROLL_THRESHOLD) {
        log_i("PRESSING: p(%d,%d) last(%d,%d) -> dx=%d dy=%d", p.x, p.y, last_x,
              last_y, dx, dy);
        pendingDx += gui_layout::mapDragDelta(dx);
        pendingDy += gui_layout::mapDragDelta(dy);
        last_x = p.x;
        last_y = p.y;
        pressStartTime = 0;
        if (dragPreviewStarted) {
          mapView.updateDragPreview(static_cast<int16_t>(pendingDx),
                                    static_cast<int16_t>(pendingDy));
#if MAP_POIS_RUNTIME_ENABLED
          nearby_screen::refreshNearbyMarkers(millis());
#endif
        } else {
          flushLegacyDragMovement(false);
        }
      }
      break;
    }

    case LV_EVENT_RELEASED:
    case LV_EVENT_PRESS_LOST: {
      lv_indev_get_point(indev, &p);

      if (isDragging && dragStarted) {
        int dx = p.x - last_x;
        int dy = p.y - last_y;
        const int MAX_JUMP = 400;
        const int SCROLL_THRESHOLD = map_drag_preview::kSampleThresholdPx;
        if (abs(dx) <= MAX_JUMP && abs(dy) <= MAX_JUMP &&
            (abs(dx) > SCROLL_THRESHOLD || abs(dy) > SCROLL_THRESHOLD)) {
          pendingDx += gui_layout::mapDragDelta(dx);
          pendingDy += gui_layout::mapDragDelta(dy);
        }
        if (dragPreviewStarted) {
          mapView.updateDragPreview(static_cast<int16_t>(pendingDx),
                                    static_cast<int16_t>(pendingDy));
          mapView.commitDragPreview(static_cast<int16_t>(pendingDx),
                                    static_cast<int16_t>(pendingDy), millis());
#if MAP_POIS_RUNTIME_ENABLED
          nearby_screen::refreshNearbyMarkers(millis());
#endif
        } else {
          flushLegacyDragMovement(true);
        }
      }

      // Detect short-tap on GPS indicator dot to toggle rotation mode
      // Short tap = released within 300ms with minimal movement
      if (!mapMultiTouchSuppressesPrimary() && !longPressTriggered &&
          pressStartTime > 0 &&
          millis() - pressStartTime < 300) {
        int totalMove = abs(p.x - pressStartX) + abs(p.y - pressStartY);
        if (totalMove < 30) {
          if (mapRenderSettings.tapToSwitchScreens) {
            log_i("MAP SHORT TAP: waiting for second touch or drag");
            mapTapController.arm(millis());
          } else {
            // GPS indicator is centered in the rendered map viewport when
            // followGps is true. When followGps is false, use that center area
            // since users expect to tap the center indicator.
            int centerX = mapInteractionAnchorX();
            int centerY = mapInteractionAnchorY();
            int distX = abs(p.x - centerX);
            int distY = abs(p.y - centerY);
            log_i("SHORT TAP CHECK: pos(%d,%d) center(%d,%d) dist(%d,%d)", p.x,
                  p.y, centerX, centerY, distX, distY);
            // Increased hit area to 120px radius (user request to double it)
            if (distX < 120 && distY < 120) {
              log_i("SHORT TAP ON GPS DOT: Toggling rotation mode");
              mapView.toggleRotationMode();
              requestMapRender(map_render_policy::Reason::Style);

              // Sync back to mapRenderSettings so it persists if we save or app
              // queries it (though app push is one-way usually)
              mapRenderSettings.mapRotationMode =
                  (mapView.rotationMode == Maps::ROT_COURSE_UP) ? 1 : 0;
              log_i("Synced rotation mode to settings: %d",
                    mapRenderSettings.mapRotationMode);
            }
          }
        }
      }

      isDragging = false;
      dragStarted = false;
      dragPreviewStarted = false;
      isScrollingMap = false;
      pressStartTime = 0;
      log_i("RELEASED/LOST: drag ended%s",
            longPressTriggered ? " (long press)" : "");
      break;
    }
    }
  }
}

/**
 * @brief Zoom In Event Toolbar
 *
 * @param event
 */
static bool requestVectorRuntimeZoom(int8_t levelDelta) {
  const int16_t requested = static_cast<int16_t>(zoom) + levelDelta;
  const uint8_t target = map_transform::clampRuntimeZoom(
      static_cast<uint8_t>(std::max<int16_t>(0, requested)));
  if (target == zoom) {
    return false;
  }
  zoom = target;
  requestMapRender(map_render_policy::Reason::Zoom);
  return true;
}

void zoomInEvent(lv_event_t *event) {
  if (mapPinchOwnsInput() || mapMultiTouchSuppressesPrimary()) {
    return;
  }
  (void)requestVectorRuntimeZoom(-1);

  lv_obj_send_event(mapTile, LV_EVENT_REFRESH, NULL);
}

/**
 * @brief Zoom Out Event Toolbar
 *
 * @param event
 */
void zoomOutEvent(lv_event_t *event) {
  if (mapPinchOwnsInput() || mapMultiTouchSuppressesPrimary()) {
    return;
  }
  (void)requestVectorRuntimeZoom(1);

  lv_obj_send_event(mapTile, LV_EVENT_REFRESH, NULL);
}

/**
 * @brief Navigation update event
 *
 * @param event
 */
void updateNavEvent(lv_event_t *event) {
  (void)event;
  lv_obj_t *const destinationPicker =
      destination_picker::navigationPickerContainer();
  if (!nameNav || !distNav || !arrowNav || !destinationPicker) {
    return;
  }

  const navigation_content_mode::Mode contentMode =
      navigation_content_mode::forNavigationState(hasCurrentNavigationData());
  if (contentMode == navigation_content_mode::Mode::FavoriteDestinations) {
    setHiddenIfChanged(nameNav, true);
    setHiddenIfChanged(distNav, true);
    setHiddenIfChanged(arrowNav, true);
    setHiddenIfChanged(destinationPicker, false);
    setLabelTextIfChanged(distNav, "--");
    setImageAngleIfChanged(arrowNav, 0);
    destination_picker::renderNavigationPicker();
    return;
  }

  setHiddenIfChanged(destinationPicker, true);
  setHiddenIfChanged(nameNav, false);
  setHiddenIfChanged(distNav, false);
  setHiddenIfChanged(arrowNav, false);

  NavigationData navData = getCurrentNavigationData();
  char formattedInstruction[sizeof(navData.action) + sizeof(navData.street)];
  formatNavigationInstruction(navData.action, navData.street,
                              formattedInstruction,
                              sizeof(formattedInstruction));
  setNavigationInstruction(formattedInstruction);
  setNavigationDistanceLabel(distNav, navData.distance);

  setImageAngleIfChanged(arrowNav, navigationArrowAngle(navData.iconID));
}

static void createMapGuidanceOverlay() {
  const MapGuidanceOverlayParts parts =
      createMapGuidanceOverlayParts(mainScreen);
  mapGuidanceOverlay = parts.overlay;
  mapGuidanceStreet = parts.street;
  mapGuidanceArrow = parts.arrow;
  mapGuidanceDistance = parts.distance;
  applyMapGuidanceLayout(mapGuidanceStreetShown, mapGuidanceSize);
  lv_obj_add_event_cb(mapGuidanceOverlay, mapGuidanceOverlayTapEvent,
                      LV_EVENT_CLICKED, NULL);

  updateMapGuidanceOverlay();

  lv_obj_add_flag(mapGuidanceOverlay, LV_OBJ_FLAG_HIDDEN);
}

static void showMainTile(tileName tile) {
  if (!screen_configuration_protocol::RIDE_GAUGES_ENABLED &&
      (tile == SPEED || tile == POWER_CADENCE)) return;
  if (!screen_configuration_protocol::CLOCK_FACE_ENABLED && tile == CLOCK) return;
  if (!screen_configuration_protocol::MUSIC_SCREEN_ENABLED && tile == MUSIC) return;
  if (!mapTile || !navTile || !rideStatsTile || !batteryStatusTile ||
      (world_radio_config::ENABLED && !worldRadioTile) ||
      (route_elevation_config::ENABLED && !elevationTile) ||
      !mapGuidanceOverlay) {
    return;
  }

  lv_obj_add_flag(mapGuidanceOverlay, LV_OBJ_FLAG_HIDDEN);

#if MAP_POIS_RUNTIME_ENABLED
  if (tile != NEARBY) nearby_screen::hideNearbyScreen();
#endif

  const bool leavingMap = isMapBackedTile(activeTile) && !isMapBackedTile(tile);
  activeTile = tile;
  canScrollMap = tile == MAP || tile == NEARBY;
  if (tile != MAP && tile != NEARBY) {
    mapView.cancelDragPreview();
  }
  // A held or easing gesture view belongs to the screen it was made on. Every
  // tile change starts from the accepted frame as rendered; map-backed tiles
  // stay concealed below until a frame for the destination is published.
  mapView.resetViewPresentation();
  if (isMapBackedTile(activeTile)) {
    // Map and Map + Navigation share one front canvas but have different
    // style/projection semantics. Conceal that canvas for every map-backed
    // transition, including MAP <-> MAP_GUIDANCE, until the worker publishes
    // a frame built for the destination profile. Otherwise the source
    // profile remains visible briefly while the replacement renders.
    lv_obj_add_flag(mapTile, LV_OBJ_FLAG_HIDDEN);
    mapTileHiddenForMemoryPressure = false;
    mapTileTransition.begin();
    mapView.setScreenEntryPending(true);
    mapTileTransitionStartedMs = millis();
    mapTileTransitionUsedRenderAhead =
        mapRenderAheadPending && mapRenderAheadTile == tile &&
        (!screen_configuration::isReady() ||
         (mapRenderAheadInstanceID == activeScreenInstanceID &&
          mapRenderAheadProfileSignature == mapRenderProfileSignature));
    zoom = currentMapStyleSettings().zoomLevel;
    if (tile == MAP_GUIDANCE) {
      mapView.followGps = true;
    }
    applyMapRotationForTile(tile);

    bool framePublished = false;
    bool renderPending = false;
    if (mapRenderAheadPending && mapRenderAheadTile == tile &&
        (!screen_configuration::isReady() ||
         (mapRenderAheadInstanceID == activeScreenInstanceID &&
          mapRenderAheadProfileSignature == mapRenderProfileSignature))) {
      const uint32_t nowMs = millis();
      framePublished = mapView.serviceRenderPipeline(nowMs);
      if (framePublished) {
        // Publication validates current profile semantics and viewport
        // coverage. Clear the old intake flags so the prepared frame can be
        // revealed now; ordinary source tracking can schedule a later refresh.
        mapView.isPosMoved = false;
        mapView.redrawMap = false;
        acceptPublishedMapFrame(nowMs);
        log_i("UI: render-ahead frame published on BOOT press");
      } else {
        renderPending = mapView.hasPendingRenderForCurrentScreen();
        if (renderPending) {
          // Keep the worker's back buffer intact instead of replacing the
          // already-correct request with a duplicate screen-cycle request.
          mapView.isPosMoved = false;
          mapView.redrawMap = false;
        }
      }
    }
    mapRenderAheadPending = false;
    if (!framePublished && !renderPending) {
      requestMapRender(map_render_policy::Reason::Screen);
    }
  } else {
    mapTileHiddenForMemoryPressure = false;
    showMapMemoryNotice(false);
    mapTileTransition.cancel();
    mapView.setScreenEntryPending(false);
    mapTileTransitionStartedMs = 0;
    mapTileTransitionUsedRenderAhead = false;
    lv_obj_add_flag(mapTile, LV_OBJ_FLAG_HIDDEN);
    // A non-map tile may already have queued a mask-free frame for the next
    // map. Keep that job and its pending flag together across non-map tiles.
    if (leavingMap) {
      mapView.releaseRouteCoverageOnScreenExit();
      mapRenderAheadPending = false;
    }
    lv_obj_add_flag(navTile, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(rideStatsTile, LV_OBJ_FLAG_HIDDEN);
    if constexpr (screen_configuration_protocol::RIDE_GAUGES_ENABLED) {
      lv_obj_add_flag(speedTile, LV_OBJ_FLAG_HIDDEN);
      lv_obj_add_flag(powerCadenceTile, LV_OBJ_FLAG_HIDDEN);
    }
    if constexpr (screen_configuration_protocol::CLOCK_FACE_ENABLED) {
      lv_obj_add_flag(clockTile, LV_OBJ_FLAG_HIDDEN);
    }
    if constexpr (screen_configuration_protocol::MUSIC_SCREEN_ENABLED) {
      lv_obj_add_flag(musicTile, LV_OBJ_FLAG_HIDDEN);
    }
    if (worldRadioTile != nullptr) {
      lv_obj_add_flag(worldRadioTile, LV_OBJ_FLAG_HIDDEN);
    }
    if (elevationTile != nullptr) {
      lv_obj_add_flag(elevationTile, LV_OBJ_FLAG_HIDDEN);
    }
    lv_obj_add_flag(batteryStatusTile, LV_OBJ_FLAG_HIDDEN);
  }

  switch (tile) {
#if MAP_POIS_RUNTIME_ENABLED
  case NEARBY:
    lv_obj_send_event(mapTile, LV_EVENT_VALUE_CHANGED, NULL);
    nearby_screen::showNearbyPicker();
    log_i("UI: switched to Nearby screen");
    break;
#endif
  case MAP_GUIDANCE:
    uiChangeTracker.mark(ui_update_policy::Source::Navigation);
    updateMapGuidanceOverlay();
    (void)uiChangeTracker.take(ui_update_policy::Source::Navigation);
    lv_obj_send_event(mapTile, LV_EVENT_VALUE_CHANGED, NULL);
    log_i("UI: switched to map guidance screen");
    break;
  case NAV:
    uiChangeTracker.mark(ui_update_policy::Source::Navigation);
    lv_obj_clear_flag(navTile, LV_OBJ_FLAG_HIDDEN);
    lv_obj_send_event(navTile, LV_EVENT_VALUE_CHANGED, NULL);
    (void)uiChangeTracker.take(ui_update_policy::Source::Navigation);
    log_i("UI: switched to navigation instruction screen");
    break;
  case SPEED:
  case POWER_CADENCE:
  case RIDESTATS: {
    uiChangeTracker.mark(ui_update_policy::Source::Gps);
    uiChangeTracker.mark(ui_update_policy::Source::Workout);
    lv_obj_t *page = tile == SPEED ? speedTile :
                     tile == POWER_CADENCE ? powerCadenceTile : rideStatsTile;
    lv_obj_clear_flag(page, LV_OBJ_FLAG_HIDDEN);
    updateRidePage(tile, false);
    (void)uiChangeTracker.take(
        ui_update_policy::sourceMask(ui_update_policy::Source::Gps) |
        ui_update_policy::sourceMask(ui_update_policy::Source::Workout));
    lastRideStatsUpdateMs = millis();
    log_i("UI: switched to %s screen", main_screen_registry::descriptorForTile(tile)->debugName);
    break;
  }
  case CLOCK:
    if constexpr (screen_configuration_protocol::CLOCK_FACE_ENABLED) {
      lv_obj_clear_flag(clockTile, LV_OBJ_FLAG_HIDDEN);
      updateClockPage(true);
      log_i("UI: switched to clock screen");
    }
    break;
  case MUSIC:
    if constexpr (screen_configuration_protocol::MUSIC_SCREEN_ENABLED) {
      lv_obj_clear_flag(musicTile, LV_OBJ_FLAG_HIDDEN);
      updateMusicPage(true);
      log_i("UI: switched to music screen");
    }
    break;
  case BATTERY_STATUS:
    uiChangeTracker.mark(ui_update_policy::Source::PhoneBattery);
    uiChangeTracker.mark(ui_update_policy::Source::DeviceBattery);
    lv_obj_clear_flag(batteryStatusTile, LV_OBJ_FLAG_HIDDEN);
    lv_obj_send_event(batteryStatusTile, LV_EVENT_VALUE_CHANGED, NULL);
    (void)uiChangeTracker.take(
        ui_update_policy::sourceMask(
            ui_update_policy::Source::PhoneBattery) |
        ui_update_policy::sourceMask(
            ui_update_policy::Source::DeviceBattery));
    log_i("UI: switched to battery status screen");
    break;
  case WORLD_RADIO:
    if constexpr (world_radio_config::ENABLED) {
      lv_obj_clear_flag(worldRadioTile, LV_OBJ_FLAG_HIDDEN);
      activateWorldRadioScr();
      log_i("UI: switched to world radio screen");
    }
    break;
  case ELEVATION:
    if constexpr (route_elevation_config::ENABLED) {
      lv_obj_clear_flag(elevationTile, LV_OBJ_FLAG_HIDDEN);
      activateElevationScr();
      log_i("UI: switched to elevation screen");
    }
    break;
  case MAP:
  default:
    lv_obj_send_event(mapTile, LV_EVENT_VALUE_CHANGED, NULL);
    log_i("UI: switched to map screen");
    break;
  }

  if (!isMapBackedTile(tile)) {
    prepareNextMapScreenRenderAhead(tile);
  }
}

static void showScreenInstance(uint8_t index) {
  const screen_configuration_protocol::ScreenInstance *instance = nullptr;
  if (!configuredInstance(index, instance) || instance == nullptr ||
      !instance->enabled) {
    return;
  }
  map_scheduler::screenInstanceChanged();
  activeScreenInstanceIndex = index;
  activeScreenInstanceID = instance->id;
  activeScreenPayloadSignature =
      screen_configuration::screenPayloadSignature(*instance);
  applyMapInstanceProfile(*instance);
  const tileName tile =
      main_screen_registry::tileForDeviceScreen(static_cast<uint8_t>(instance->type));
  log_i("UI: switching screen instance=%lu type=%u index=%u",
        static_cast<unsigned long>(instance->id),
        static_cast<unsigned>(instance->type), index);
  showMainTile(tile);
}

static void revealPendingMapTileIfReady() {
  if (!mapView.hasPublishedMapFrame() ||
      !mapTileTransition.canReveal(mapView.isPosMoved, mapView.redrawMap)) {
    return;
  }

  lv_obj_add_flag(navTile, LV_OBJ_FLAG_HIDDEN);
  lv_obj_add_flag(rideStatsTile, LV_OBJ_FLAG_HIDDEN);
  if constexpr (screen_configuration_protocol::RIDE_GAUGES_ENABLED) {
    lv_obj_add_flag(speedTile, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(powerCadenceTile, LV_OBJ_FLAG_HIDDEN);
  }
  if constexpr (screen_configuration_protocol::CLOCK_FACE_ENABLED) {
    lv_obj_add_flag(clockTile, LV_OBJ_FLAG_HIDDEN);
  }
  if constexpr (screen_configuration_protocol::MUSIC_SCREEN_ENABLED) {
    lv_obj_add_flag(musicTile, LV_OBJ_FLAG_HIDDEN);
  }
  if (worldRadioTile != nullptr) {
    lv_obj_add_flag(worldRadioTile, LV_OBJ_FLAG_HIDDEN);
  }
  if (elevationTile != nullptr) {
    lv_obj_add_flag(elevationTile, LV_OBJ_FLAG_HIDDEN);
  }
  lv_obj_add_flag(batteryStatusTile, LV_OBJ_FLAG_HIDDEN);
  lv_obj_clear_flag(mapTile, LV_OBJ_FLAG_HIDDEN);

  if (activeTile == MAP_GUIDANCE &&
      navigation_content_mode::showsMapGuidanceOverlay(
          hasCurrentNavigationData())) {
    lv_obj_clear_flag(mapGuidanceOverlay, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(mapGuidanceOverlay);
  } else {
    lv_obj_add_flag(mapGuidanceOverlay, LV_OBJ_FLAG_HIDDEN);
  }

  const uint32_t visibleAtMs = millis();
  log_i("UI: map transition visible after %lu ms renderAhead=%u",
        static_cast<unsigned long>(visibleAtMs - mapTileTransitionStartedMs),
        mapTileTransitionUsedRenderAhead ? 1U : 0U);
  mapTileTransitionStartedMs = 0;
  mapTileTransitionUsedRenderAhead = false;
  mapTileTransition.complete();
  mapView.setScreenEntryPending(false);
}

void showNextMainScreen() {
  if (screen_configuration::isReady()) {
    const auto &document = screen_configuration::activeSnapshot().document;
    showScreenInstance(screen_configuration::nextEnabledInstanceIndex(
        document, activeScreenInstanceIndex));
    return;
  }
  showMainTile(nextEnabledTile((tileName)activeTile));
}

void showPreviousMainScreen() {
  if (screen_configuration::isReady()) {
    const auto &document = screen_configuration::activeSnapshot().document;
    showScreenInstance(screen_configuration::previousEnabledInstanceIndex(
        document, activeScreenInstanceIndex));
    return;
  }
  showMainTile(previousEnabledTile((tileName)activeTile));
}

void showConfiguredDefaultMainScreen() {
  if (screen_configuration::isReady()) {
    showScreenInstance(screen_configuration::defaultInstanceIndex(
        screen_configuration::activeSnapshot().document));
    return;
  }
  showMainTile(configuredDefaultTile());
}

void applyDeviceScreenSettings() {
  if (!isMainScreen || !mainScreen || !mapTile || !navTile || !rideStatsTile ||
      !batteryStatusTile || (world_radio_config::ENABLED && !worldRadioTile) ||
      (route_elevation_config::ENABLED && !elevationTile) ||
      !mapGuidanceOverlay) {
    return;
  }

  if (screen_configuration::isReady()) {
    const auto &document = screen_configuration::activeSnapshot().document;
    const uint8_t matchingIndex = screen_configuration::findInstanceIndex(
        document, activeScreenInstanceID);
    if (matchingIndex == screen_configuration::kInvalidInstanceIndex ||
        !document.instances[matchingIndex].enabled) {
      showScreenInstance(screen_configuration::defaultInstanceIndex(document));
    } else {
      const auto &matching = document.instances[matchingIndex];
      activeScreenInstanceIndex = matchingIndex;
      // Reordering, renaming, or changing only the default screen must not
      // interrupt the screen currently being ridden. Rebind only when its
      // render-affecting payload changed.
      if (activeScreenPayloadSignature !=
          screen_configuration::screenPayloadSignature(matching)) {
        showScreenInstance(matchingIndex);
      } else if (isMapBackedTile(static_cast<tileName>(activeTile))) {
        // Legacy scalar handling temporarily uses the shared settings. Restore
        // the visible instance even when only a different instance changed.
        applyMapInstanceProfile(matching);
        zoom = currentMapStyleSettings().zoomLevel;
        applyMapRotationForTile(static_cast<tileName>(activeTile));
      } else if (!isMapBackedTile(static_cast<tileName>(activeTile))) {
        // The visible payload is unchanged, but reordering/enabling another
        // instance can change which map should be rendered ahead.
        prepareNextMapScreenRenderAhead(static_cast<tileName>(activeTile));
      }
    }
    return;
  }
  if (!isScreenEnabled((tileName)activeTile)) {
    showMainTile(configuredDefaultTile());
  }
}

void applyDeviceScreenConfiguration() { applyDeviceScreenSettings(); }

static void tapCycleScreenEvent(lv_event_t *event) {
  if (!mapRenderSettings.tapToSwitchScreens) {
    return;
  }

  if (lv_event_get_code(event) != LV_EVENT_CLICKED) {
    return;
  }

  log_i("UI: short tap cycling main screen");
  showNextMainScreen();
}

static void mapGuidanceOverlayTapEvent(lv_event_t *event) {
  tapCycleScreenEvent(event);
}

void toggleNavigationScreen() {
  if (!isMainScreen || !mainScreen || !mapTile || !navTile || !rideStatsTile ||
      !batteryStatusTile || (world_radio_config::ENABLED && !worldRadioTile) ||
      (route_elevation_config::ENABLED && !elevationTile) ||
      !mapGuidanceOverlay) {
    return;
  }

#if MAP_POIS_RUNTIME_ENABLED
  if (activeTile == NEARBY && nearby_screen::showingMap()) {
    nearby_screen::showNearbyPicker();
    return;
  }
#endif
  showNextMainScreen();
}

void togglePreviousNavigationScreen() {
  if (!isMainScreen || !mainScreen || !mapTile || !navTile || !rideStatsTile ||
      !batteryStatusTile || (world_radio_config::ENABLED && !worldRadioTile) ||
      (route_elevation_config::ENABLED && !elevationTile) ||
      !mapGuidanceOverlay) {
    return;
  }

#if MAP_POIS_RUNTIME_ENABLED
  if (activeTile == NEARBY && nearby_screen::showingMap()) {
    nearby_screen::showNearbyPicker();
    return;
  }
#endif
  showPreviousMainScreen();
}

// The same readiness the BOOT/PWR toggles require before cycling.
static bool mainScreenTilesReady() {
  return isMainScreen && mainScreen && mapTile && navTile && rideStatsTile &&
         batteryStatusTile && (!world_radio_config::ENABLED || worldRadioTile) &&
         (!route_elevation_config::ENABLED || elevationTile) &&
         mapGuidanceOverlay;
}

screen_configuration_protocol::ScreenActivationResult activateMainScreen(
    const screen_configuration_protocol::ActivationRequest &request,
    uint32_t &activeInstanceID, uint8_t &activeType) {
  using Action = screen_configuration_protocol::ScreenActivationAction;
  using Result = screen_configuration_protocol::ScreenActivationResult;
  const bool ready = mainScreenTilesReady() && screen_configuration::isReady();
  const auto report = [&](Result result) {
    activeInstanceID = activeScreenInstanceID;
    activeType = screen_configuration_protocol::ACTIVATION_NO_SCREEN_TYPE;
    if (screen_configuration::isReady()) {
      const auto &document = screen_configuration::activeSnapshot().document;
      if (activeScreenInstanceIndex < document.instanceCount) {
        activeType = static_cast<uint8_t>(
            document.instances[activeScreenInstanceIndex].type);
      }
    }
    return result;
  };
  if (!ready) {
    return report(Result::Unavailable);
  }

  // Next and Previous follow the physical buttons, including the Nearby
  // map-to-picker step, so remote and on-device cycling stay identical.
  const uint32_t previousInstanceID = activeScreenInstanceID;
  if (request.action == Action::ShowTypes) {
    bool alreadyActive = false;
    const uint8_t index = screen_configuration::activationTargetIndex(
        screen_configuration::activeSnapshot().document,
        activeScreenInstanceIndex, request.types.data(), request.typeCount,
        alreadyActive);
    if (alreadyActive) {
      return report(Result::AlreadyActive);
    }
    if (index == screen_configuration::kInvalidInstanceIndex) {
      return report(Result::NoMatchingScreen);
    }
    showScreenInstance(index);
  } else {
#if MAP_POIS_RUNTIME_ENABLED
    // Leaving a Nearby POI map for its picker changes the view, not the
    // instance, and is still a switch.
    const bool nearbyStep = activeTile == NEARBY && nearby_screen::showingMap();
#else
    const bool nearbyStep = false;
#endif
    if (request.action == Action::Next) {
      toggleNavigationScreen();
    } else {
      togglePreviousNavigationScreen();
    }
    if (nearbyStep) {
      return report(Result::Switched);
    }
  }
  return report(activeScreenInstanceID == previousInstanceID
                    ? Result::AlreadyActive
                    : Result::Switched);
}

/**
 * @brief Create Main Screen - SIMPLIFIED: Map Only
 *
 */
void createMainScr() {
  mainScreen = lv_obj_create(NULL);
  lv_obj_set_style_bg_color(mainScreen, lv_color_black(), 0);
  lv_obj_set_style_bg_opa(mainScreen, LV_OPA_COVER, 0);

  if constexpr (board::touch::multiTouch) {
    // The CST9217's second contact belongs exclusively to the standalone Map.
    // Other screens continue receiving their primary LVGL pointer unchanged.
    setMultiTouchSuppressionPolicy(standaloneMapAcceptsMultiTouch);
  }

  // SIMPLIFIED: No tileview, just map directly on screen
  // Create a simple container for the map that takes the full screen
  mapTile = lv_obj_create(mainScreen);
  lv_obj_remove_style_all(mapTile);
  lv_obj_set_size(mapTile, TFT_WIDTH, TFT_HEIGHT);
  lv_obj_set_pos(mapTile, 0, 0);
  lv_obj_clear_flag(mapTile, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_add_flag(mapTile, LV_OBJ_FLAG_CLICKABLE);
  activeTile = MAP; // Ensure map logic runs in updateMainScreen

  navTile = lv_obj_create(mainScreen);
  lv_obj_remove_style_all(navTile);
  lv_obj_set_size(navTile, TFT_WIDTH, TFT_HEIGHT);
  lv_obj_set_pos(navTile, 0, 0);
  lv_obj_clear_flag(navTile, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_add_flag(navTile, LV_OBJ_FLAG_CLICKABLE);
  navigationScr(navTile);
  destination_picker::createNavigationPicker(navTile);
  lv_obj_add_event_cb(navTile, updateNavEvent, LV_EVENT_VALUE_CHANGED, NULL);
  lv_obj_add_event_cb(navTile, tapCycleScreenEvent, LV_EVENT_CLICKED, NULL);
  lv_obj_add_flag(navTile, LV_OBJ_FLAG_HIDDEN);

  const auto createPlainPage = [](lv_obj_t *&slot) {
    slot = lv_obj_create(mainScreen);
    lv_obj_remove_style_all(slot);
    lv_obj_set_size(slot, TFT_WIDTH, TFT_HEIGHT);
    lv_obj_set_pos(slot, 0, 0);
    lv_obj_clear_flag(slot, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_flag(slot, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_event_cb(slot, tapCycleScreenEvent, LV_EVENT_CLICKED, nullptr);
    lv_obj_add_flag(slot, LV_OBJ_FLAG_HIDDEN);
  };
  if constexpr (screen_configuration_protocol::RIDE_GAUGES_ENABLED) {
    createPlainPage(speedTile);
    createPlainPage(powerCadenceTile);
  }
  if constexpr (screen_configuration_protocol::CLOCK_FACE_ENABLED) {
    createPlainPage(clockTile);
  }
  if constexpr (screen_configuration_protocol::MUSIC_SCREEN_ENABLED) {
    createPlainPage(musicTile);
  }

  rideStatsTile = lv_obj_create(mainScreen);
  lv_obj_remove_style_all(rideStatsTile);
  lv_obj_set_size(rideStatsTile, TFT_WIDTH, TFT_HEIGHT);
  lv_obj_set_pos(rideStatsTile, 0, 0);
  lv_obj_clear_flag(rideStatsTile, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_add_flag(rideStatsTile, LV_OBJ_FLAG_CLICKABLE);
  rideTelemetryScr(rideStatsTile);
  lv_obj_add_event_cb(rideStatsTile, updateRideTelemetryEvent,
                      LV_EVENT_VALUE_CHANGED, NULL);
  lv_obj_add_event_cb(rideStatsTile, tapCycleScreenEvent, LV_EVENT_CLICKED,
                      NULL);
  lv_obj_add_flag(rideStatsTile, LV_OBJ_FLAG_HIDDEN);

  if constexpr (world_radio_config::ENABLED) {
    worldRadioTile = lv_obj_create(mainScreen);
    lv_obj_remove_style_all(worldRadioTile);
    lv_obj_set_size(worldRadioTile, TFT_WIDTH, TFT_HEIGHT);
    lv_obj_set_pos(worldRadioTile, 0, 0);
    lv_obj_clear_flag(worldRadioTile, LV_OBJ_FLAG_SCROLLABLE);
    WorldRadioScreenCallbacks worldRadioCallbacks{};
    worldRadioCallbacks.sendRequest = sendWorldRadioRequest;
    worldRadioCallbacks.cycleScreen = cycleFromWorldRadio;
    worldRadioCallbacks.tapToSwitchScreens = worldRadioTapCyclesScreens;
    worldRadioCallbacks.phoneReady = worldRadioPhoneReady;
    worldRadioScr(worldRadioTile, worldRadioCallbacks);
    lv_obj_add_flag(worldRadioTile, LV_OBJ_FLAG_HIDDEN);
  }

  if constexpr (route_elevation_config::ENABLED) {
    elevationTile = lv_obj_create(mainScreen);
    lv_obj_remove_style_all(elevationTile);
    lv_obj_set_size(elevationTile, TFT_WIDTH, TFT_HEIGHT);
    lv_obj_set_pos(elevationTile, 0, 0);
    lv_obj_clear_flag(elevationTile, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_flag(elevationTile, LV_OBJ_FLAG_CLICKABLE);
    ElevationScreenCallbacks elevationCallbacks{};
    elevationCallbacks.phoneConnected = elevationPhoneConnected;
    elevationCallbacks.profilesSupported = elevationProfilesSupported;
    elevationScr(elevationTile, elevationCallbacks);
    lv_obj_add_event_cb(elevationTile, tapCycleScreenEvent, LV_EVENT_CLICKED, NULL);
    lv_obj_add_flag(elevationTile, LV_OBJ_FLAG_HIDDEN);
  }

  batteryStatusTile = lv_obj_create(mainScreen);
  lv_obj_remove_style_all(batteryStatusTile);
  lv_obj_set_size(batteryStatusTile, TFT_WIDTH, TFT_HEIGHT);
  lv_obj_set_pos(batteryStatusTile, 0, 0);
  lv_obj_clear_flag(batteryStatusTile, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_add_flag(batteryStatusTile, LV_OBJ_FLAG_CLICKABLE);
  batteryStatusScr(batteryStatusTile);
  lv_obj_add_event_cb(batteryStatusTile, updateBatteryStatusEvent,
                      LV_EVENT_VALUE_CHANGED, NULL);
  lv_obj_add_event_cb(batteryStatusTile, tapCycleScreenEvent,
                      LV_EVENT_CLICKED, NULL);
  lv_obj_add_flag(batteryStatusTile, LV_OBJ_FLAG_HIDDEN);

  createMapGuidanceOverlay();
#if MAP_POIS_RUNTIME_ENABLED
  nearby_screen::createNearbyScreen();
#endif

  // Reserve the failure message before PSRAM is under pressure. It must
  // remain visible even while the destination tile awaits its first frame.
  mapMemoryNotice = lv_label_create(mainScreen);
  if (mapMemoryNotice) {
    lv_obj_set_style_text_font(mapMemoryNotice, &lv_font_montserrat_18, 0);
    lv_obj_set_style_text_color(mapMemoryNotice, lv_color_white(), 0);
    lv_obj_set_style_bg_color(mapMemoryNotice, lv_color_black(), 0);
    lv_obj_set_style_bg_opa(mapMemoryNotice, LV_OPA_COVER, 0);
    lv_obj_set_style_text_align(mapMemoryNotice, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_set_width(mapMemoryNotice, 360);
    lv_label_set_text_static(mapMemoryNotice, tr(Text::MapMemoryLow));
    lv_obj_center(mapMemoryNotice);
    lv_obj_add_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN);
  }

  // Map Tile Events
  lv_obj_add_event_cb(mapTile, updateMap, LV_EVENT_VALUE_CHANGED, NULL);
  lv_obj_add_event_cb(mapTile, scrollMapEvent, LV_EVENT_ALL, NULL);

  // Initialize Map Rotation Mode from Settings
  // Sync map view state with persisted BLE setting
  if (mapRenderSettings.mapRotationMode == 1) { // 1 = Course Up
    mapView.rotationMode = Maps::ROT_COURSE_UP;
  } else {
    mapView.rotationMode = Maps::ROT_NORTH_UP;
  }
  mapView.rotationRad = 0; // Reset rotation
  mapView.updateArrowColor();

  // Sync zoom level from settings
  extern uint8_t zoom;
  if (mapRenderSettings.mapStyle.zoomLevel <= 5) {
    zoom = mapRenderSettings.mapStyle.zoomLevel;
  }
}
