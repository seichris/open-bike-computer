#include "../../lib/i18n/i18n.hpp"
// Ride Stats (rideTelemetryScr.cpp with rideStatsAmoled.cpp or
// rideStatsEpaper.cpp): before a workout, a workout in each session state,
// the phone's configured layout, and every ride-detection panel.
#include "render_core.hpp"
#include "render_state.hpp"

#include "../../lib/gps/gps.hpp"
#include "../../lib/gui/src/rideTelemetryScr.hpp"
#include "../../lib/tft/tft.hpp"

#include <cstdio>

extern Gps gps;

namespace {

using ride_automation_runtime::UiError;
using ride_automation_runtime::UiPhase;
using screen_configuration_protocol::RideStatsWidget;
using workout_telemetry_protocol::SessionState;

lv_obj_t *rideStatsTile = nullptr;

// mainScr.cpp createMainScr(): the Ride Stats tile.
void createRideStatsTile() {
  rideStatsTile = lv_obj_create(lv_screen_active());
  lv_obj_remove_style_all(rideStatsTile);
  lv_obj_set_size(rideStatsTile, TFT_WIDTH, TFT_HEIGHT);
  lv_obj_set_pos(rideStatsTile, 0, 0);
  lv_obj_clear_flag(rideStatsTile, LV_OBJ_FLAG_SCROLLABLE);
  rideTelemetryScr(rideStatsTile);
}

// The phone's GPS feed, fresh at the moment of the frame.
void phoneGps(bool fresh) {
  gps.presentationSample.source = RidePositionSource::AuthenticatedBle;
  auto &sample = render_state::ble.gpsSource;
  sample.ageKnown = true;
  sample.speedAvailable = true;
  sample.source = RidePositionSource::AuthenticatedBle;
  sample.speedTenthsKmh = 231;
  sample.capturedAtMs = fresh ? render::nowMs() : render::nowMs() - 60000;
}

// Phone ride totals before a workout (the legacy GPS ride).
void phoneTotals(bool route) {
  render_state::phoneTotalsFresh = true;
  gps.gpsData.altitude = 112;
  gps.gpsData.distanceTraveled = 18450;
  gps.gpsData.elapsedSeconds = 2710;
  gps.gpsData.hasRouteRemaining = route;
  gps.gpsData.routeRemaining = route ? 12400 : 0;
}

workout_telemetry::State workout(SessionState session, bool heartRate = true) {
  workout_telemetry::State state{};
  state.sessionState = session;
  state.coreReceived = true;
  state.extendedReceived = true;
  state.originReceived = true;
  state.elapsedSeconds = {true, 7525};
  state.wallElapsedSeconds = {true, 8307};
  state.distanceMeters = {true, 46000};
  state.speedCentimetersPerSecond = {true, 733};
  state.maximumSpeedCentimetersPerSecond = {true, 1386};
  state.activeEnergyTenthsKilocalorie = {true, 4120};
  state.altitudeMeters = {true, 112};
  if (heartRate) {
    state.currentHeartRateBpm = {true, 148};
    state.averageHeartRateBpm = {true, 142};
    state.currentHeartRateZone = {true, 3};
    state.heartRateZoneCount = {true, 5};
    auto &zones = state.zones.heartRate;
    zones.received = true;
    zones.source = workout_zone_wire::SOURCE_BICINO;
    zones.count = 5;
    zones.current = 3;
    zones.flags = workout_zone_wire::FLAG_DURATIONS;
    zones.boundaries = {114, 133, 152, 171};
    zones.milliseconds = {600000, 1080000, 1200000, 300000, 60000};
  }
  return state;
}

bool gpsFresh = true;

void update(const char *state) {
  phoneGps(gpsFresh);
  updateRideTelemetryEvent(nullptr);
  render::advance(400);
  render::capture("ride-stats", state);
}

void detection(const char *state, UiPhase phase, UiError error = UiError::None) {
  auto &automation = render_state::automation;
  automation = {};
  automation.phase = phase;
  automation.error = error;
  automation.progressPercent = 60;
  automation.remainingSeconds = 8;
  update(state);
}

RENDER_SCENE("ride-stats") {
  render_state::reset();
  gps.gpsData = {};
  gps.presentationSample = {};
  // First pairing changes the language after creating the English screen.
  const auto selected = i18n::activeLanguageId();
  i18n::setActiveLanguage(i18n::LanguageId::English);
  createRideStatsTile();
  i18n::setActiveLanguage(selected);

  // Before a workout: the Start Workout button and the phone's ride totals.
  phoneGps(true);
  update("idle-start-workout");
  render_state::startPresentation = WorkoutStartRequestPresentation::StartOnAppleWatch;
  update("idle-start-on-apple-watch");
  render_state::startPresentation = WorkoutStartRequestPresentation::Unavailable;
  update("idle-start-unavailable");
  render_state::startPresentation = WorkoutStartRequestPresentation::StartOnIPhone;
  gpsFresh = false;
  update("idle-gps-stale");
  gpsFresh = true;
  phoneTotals(false);
  update("idle-phone-totals");
  phoneTotals(true);
  update("idle-navigating");

  // Ride detection before a workout starts.
  detection("detection-start-candidate", UiPhase::StartCandidate);
  detection("detection-start-prompt", UiPhase::StartPrompt);
  detection("detection-starting", UiPhase::Starting);
  detection("detection-error-phone-unavailable", UiPhase::Error,
            UiError::PhoneOrWatchUnavailable);
  detection("detection-error-session-mismatch", UiPhase::Error,
            UiError::SessionMismatch);
  detection("detection-error-rejected", UiPhase::Error, UiError::Rejected);
  detection("detection-error-no-confirmation", UiPhase::Error, UiError::None);
  render_state::automation = {};

  // A workout without a configured layout (the fixed Ride Stats page).
  const struct {
    const char *state;
    SessionState session;
    bool heartRate;
    bool stale;
  } fixed[] = {
      {"workout-starting", SessionState::Starting, true, false},
      {"workout-live", SessionState::Running, true, false},
      {"workout-no-heart-rate", SessionState::Running, false, false},
      {"workout-stale", SessionState::Running, true, true},
      {"workout-paused", SessionState::Paused, true, false},
      {"workout-ending", SessionState::Ending, true, false},
      {"workout-ended", SessionState::Ended, true, false},
      {"workout-failed", SessionState::Failed, true, false},
  };
  for (const auto &item : fixed) {
    render_state::workout = {workout(item.session, item.heartRate), item.stale,
                             false};
    update(item.state);
  }

  // The phone's configured layout: the default, and one with power, cadence
  // and the smart fields.
  render_state::screenConfigurationReady = true;
  render_state::rideStatsLayout = {};
  const struct {
    const char *state;
    SessionState session;
    bool heartRate;
  } configured[] = {
      {"layout-live", SessionState::Running, true},
      {"layout-no-heart-rate", SessionState::Running, false},
      {"layout-paused", SessionState::Paused, true},
      {"layout-ended", SessionState::Ended, true},
  };
  for (const auto &item : configured) {
    render_state::workout = {workout(item.session, item.heartRate), false, false};
    update(item.state);
  }
  render_state::rideStatsLayout.slots = {
      RideStatsWidget::Speed,         RideStatsWidget::Power,
      RideStatsWidget::Cadence,       RideStatsWidget::ElapsedTime,
      RideStatsWidget::Calories,      RideStatsWidget::Altitude,
      RideStatsWidget::AverageSpeed};
  auto sensors = workout(SessionState::Running, true);
  sensors.cyclingPowerWatts = {true, 245};
  sensors.cyclingCadenceTenthsRpm = {true, 880};
  sensors.cadenceSumTenthsRpm = 860 * 100;
  sensors.cadenceSampleCount = 100;
  render_state::workout = {sensors, false, false};
  update("layout-power-cadence");
  auto noSensors = workout(SessionState::Running, true);
  render_state::workout = {noSensors, false, false};
  update("layout-power-cadence-no-sensor");
  render_state::rideStatsLayout.slots = {
      RideStatsWidget::Speed,           RideStatsWidget::HeartRateZoneTime,
      RideStatsWidget::HeartRateZoneRange, RideStatsWidget::AverageHeartRate,
      RideStatsWidget::MaximumSpeed,    RideStatsWidget::RouteRemaining,
      RideStatsWidget::Distance};
  render_state::workout = {workout(SessionState::Running, true), false, false};
  phoneTotals(true);
  update("layout-zones-and-route");

  // Ride detection during a workout.
  render_state::rideStatsLayout = {};
  render_state::workout = {workout(SessionState::Running), false, false};
  detection("detection-pause-candidate", UiPhase::PauseCandidate);
  detection("detection-awaiting-pause", UiPhase::AwaitingPause);
  render_state::workout = {workout(SessionState::Paused), false, false};
  detection("detection-resume-candidate", UiPhase::ResumeCandidate);
  detection("detection-awaiting-resume", UiPhase::AwaitingResume);
  render_state::workout = {workout(SessionState::Running), false, false};
  detection("detection-ride-resumed", UiPhase::RideResumed);
  render_state::automation = {};
}

} // namespace
