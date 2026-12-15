#pragma once

#include "../../ble_navigation/workout_telemetry_state.hpp"
#include "../../i18n/format.hpp"

#include <cstddef>
#include <cstdint>
#include <cstdio>

namespace ride_telemetry_presenter {

using SessionState = workout_telemetry_protocol::SessionState;

struct LegacyRideTelemetry {
  uint16_t speedTenthsKmh = 0;
  int16_t altitudeMeters = 0;
  uint32_t distanceMeters = 0;
  uint32_t elapsedSeconds = 0;
  bool hasRouteRemaining = false;
  uint32_t routeRemainingMeters = 0;
  bool gpsFresh = true;
  bool speedAvailable = true;
  // Distance, elapsed time and route remaining come only from the phone or
  // Watch and have their own freshness (phone_ride_totals.hpp): position
  // freshness may come from the board's receiver instead.
  bool totalsFresh = true;
  bool writerConnected = false;
  bool waitingForFix = false;
};

struct ViewModel {
  bool usesWorkout = false;
  bool hasActiveNavigation = false;
  bool stale = false;
  bool writerConnected = false;
  bool waitingForFix = false;
  bool sensorsStale = false;
  workout_zones::State zones{};
  SessionState sessionState = SessionState::Idle;
  uint8_t sourceFlags = 0;

  workout_telemetry::OptionalMetric<uint32_t> speedTenthsKmh{};
  workout_telemetry::OptionalMetric<uint32_t> averageSpeedTenthsKmh{};
  workout_telemetry::OptionalMetric<uint32_t> maximumSpeedTenthsKmh{};
  workout_telemetry::OptionalMetric<uint16_t> currentHeartRateBpm{};
  workout_telemetry::OptionalMetric<uint16_t> averageHeartRateBpm{};
  workout_telemetry::OptionalMetric<uint8_t> currentHeartRateZone{};
  workout_telemetry::OptionalMetric<uint8_t> heartRateZoneCount{};
  workout_telemetry::OptionalMetric<uint32_t> distanceMeters{};
  workout_telemetry::OptionalMetric<uint32_t> elapsedSeconds{};
  workout_telemetry::OptionalMetric<uint32_t> wallElapsedSeconds{};
  workout_telemetry_protocol::PauseOrigin pauseOrigin =
      workout_telemetry_protocol::PauseOrigin::None;
  workout_telemetry::OptionalMetric<uint16_t>
      activeEnergyTenthsKilocalorie{};
  workout_telemetry::OptionalMetric<uint16_t> cyclingPowerWatts{};
  workout_telemetry::OptionalMetric<uint16_t> cyclingCadenceTenthsRpm{};
  workout_telemetry::OptionalMetric<uint16_t> averageCadenceTenthsRpm{};
  workout_telemetry::OptionalMetric<int16_t> altitudeMeters{};
  workout_telemetry::OptionalMetric<uint32_t> routeRemainingMeters{};
};

enum class BottomMetric : uint8_t {
  WallElapsed,
  Altitude,
  RouteRemaining,
  Power,
  Cadence,
  MaximumSpeed,
  Energy,
};

struct BottomMetricSelection {
  BottomMetric left = BottomMetric::Altitude;
  BottomMetric right = BottomMetric::RouteRemaining;
};

inline workout_telemetry::OptionalMetric<uint32_t> averageSpeed(
    const workout_telemetry::OptionalMetric<uint32_t> &distance,
    const workout_telemetry::OptionalMetric<uint32_t> &elapsed) {
  if (!distance.available || !elapsed.available || elapsed.value == 0) {
    return {};
  }

  // m * 36 / s is km/h in tenths. Keep the multiplication wide so a valid
  // but large workout cannot wrap before the division.
  const uint64_t scaledDistance =
      static_cast<uint64_t>(distance.value) * 36ULL;
  const uint64_t rounded =
      (scaledDistance + static_cast<uint64_t>(elapsed.value) / 2ULL) /
      static_cast<uint64_t>(elapsed.value);
  return {true, rounded > UINT32_MAX ? UINT32_MAX
                                      : static_cast<uint32_t>(rounded)};
}

inline workout_telemetry::OptionalMetric<uint32_t> speedTenths(
    const workout_telemetry::OptionalMetric<uint16_t> &speed) {
  if (!speed.available) {
    return {};
  }
  return {true, (static_cast<uint32_t>(speed.value) * 36U + 50U) / 100U};
}

inline ViewModel makeViewModel(
    const workout_telemetry::Snapshot &workout,
    const LegacyRideTelemetry &legacy) {
  ViewModel model{};
  model.writerConnected = legacy.writerConnected;
  model.waitingForFix = !legacy.gpsFresh && legacy.waitingForFix;
  // Stale phone totals never show Route Left: the route may have ended, or
  // the rider moved on, while the phone could not say so.
  const bool routeRemainingLive =
      legacy.hasRouteRemaining && legacy.totalsFresh;
  model.hasActiveNavigation = routeRemainingLive;
  model.routeRemainingMeters = routeRemainingLive
                                   ? workout_telemetry::OptionalMetric<uint32_t>{
                                         true, legacy.routeRemainingMeters}
                                   : workout_telemetry::OptionalMetric<uint32_t>{};

  const workout_telemetry::State &state = workout.state;
  if (state.coreReceived && state.sessionState != SessionState::Idle) {
    model.usesWorkout = true;
    model.stale = workout.stale;
    model.sensorsStale = workout.sensorsStale;
    model.sessionState = state.sessionState;
    model.sourceFlags = state.sourceFlags;
    model.zones = state.zones;
    if (!workout.stale) {
      model.speedTenthsKmh = speedTenths(state.speedCentimetersPerSecond);
    }
    model.currentHeartRateBpm = state.currentHeartRateBpm;
    model.averageHeartRateBpm = state.averageHeartRateBpm;
    model.currentHeartRateZone = state.currentHeartRateZone;
    model.heartRateZoneCount = state.heartRateZoneCount;
    model.distanceMeters = state.distanceMeters;
    model.elapsedSeconds = state.elapsedSeconds;
    model.averageSpeedTenthsKmh =
        averageSpeed(model.distanceMeters, model.elapsedSeconds);
    model.maximumSpeedTenthsKmh =
        speedTenths(state.maximumSpeedCentimetersPerSecond);
    if (state.originReceived) {
      model.wallElapsedSeconds = state.wallElapsedSeconds;
      model.pauseOrigin = state.pauseOrigin;
    }
    model.activeEnergyTenthsKilocalorie =
        state.activeEnergyTenthsKilocalorie;
    model.cyclingPowerWatts = state.cyclingPowerWatts;
    model.cyclingCadenceTenthsRpm = state.cyclingCadenceTenthsRpm;
    if (state.cadenceSampleCount != 0) {
      model.averageCadenceTenthsRpm = {true, static_cast<uint16_t>(
          (state.cadenceSumTenthsRpm + state.cadenceSampleCount / 2U) /
          state.cadenceSampleCount)};
    }
    model.altitudeMeters = state.altitudeMeters;
    return model;
  }

  model.stale = !legacy.gpsFresh;
  model.speedTenthsKmh = {
      legacy.gpsFresh && legacy.speedAvailable,
      legacy.speedTenthsKmh};
  model.altitudeMeters = {true, legacy.altitudeMeters};
  // Without fresh phone totals the values are frozen, not live: show them as
  // unavailable rather than as a ride that stopped counting.
  if (legacy.totalsFresh) {
    model.distanceMeters = {true, legacy.distanceMeters};
    model.elapsedSeconds = {true, legacy.elapsedSeconds};
    model.averageSpeedTenthsKmh = averageSpeed(model.distanceMeters, model.elapsedSeconds);
  }
  return model;
}

inline void unavailable(char *buffer, std::size_t size) {
  if (buffer != nullptr && size > 0) {
    std::snprintf(buffer, size, "--");
  }
}

inline void formatTenths(uint32_t value, char *buffer, std::size_t size) {
  std::snprintf(buffer, size, "%lu%c%lu", static_cast<unsigned long>(value / 10),
                i18n::decimalPoint(),
                static_cast<unsigned long>(value % 10));
}

inline void formatSpeed(const ViewModel &model, char *buffer,
                        std::size_t size) {
  if (!model.speedTenthsKmh.available) {
    unavailable(buffer, size);
    return;
  }
  formatTenths(model.speedTenthsKmh.value, buffer, size);
}

inline void formatAverageSpeed(const ViewModel &model, char *buffer,
                               std::size_t size) {
  if (!model.averageSpeedTenthsKmh.available) {
    unavailable(buffer, size);
    return;
  }
  formatTenths(model.averageSpeedTenthsKmh.value, buffer, size);
}

inline void formatMaximumSpeed(const ViewModel &model, char *buffer,
                               std::size_t size) {
  if (!model.maximumSpeedTenthsKmh.available) {
    unavailable(buffer, size);
    return;
  }
  formatTenths(model.maximumSpeedTenthsKmh.value, buffer, size);
}

template <typename T>
inline void formatInteger(const workout_telemetry::OptionalMetric<T> &metric,
                          char *buffer, std::size_t size) {
  if (!metric.available) {
    unavailable(buffer, size);
    return;
  }
  std::snprintf(buffer, size, "%lld",
                static_cast<long long>(metric.value));
}

inline void formatDistance(
    const workout_telemetry::OptionalMetric<uint32_t> &metric, char *buffer,
    std::size_t size) {
  if (!metric.available) {
    unavailable(buffer, size);
    return;
  }
  const uint32_t meters = metric.value;
  if (meters >= 10000) {
    std::snprintf(buffer, size, "%lu km",
                  static_cast<unsigned long>(meters / 1000));
  } else if (meters >= 1000) {
    const uint32_t deciKilometers = (meters + 50U) / 100U;
    std::snprintf(buffer, size, "%lu%c%lu km",
                  static_cast<unsigned long>(deciKilometers / 10U), i18n::decimalPoint(),
                  static_cast<unsigned long>(deciKilometers % 10U));
  } else {
    std::snprintf(buffer, size, "%lu m",
                  static_cast<unsigned long>(meters));
  }
}

inline void formatElapsed(
    const workout_telemetry::OptionalMetric<uint32_t> &metric, char *buffer,
    std::size_t size) {
  if (!metric.available) {
    unavailable(buffer, size);
    return;
  }
  const uint32_t elapsed = metric.value;
  const uint32_t hours = elapsed / 3600;
  const uint32_t minutes = (elapsed / 60) % 60;
  const uint32_t seconds = elapsed % 60;
  if (hours > 0) {
    std::snprintf(buffer, size, "%lu:%02lu:%02lu",
                  static_cast<unsigned long>(hours),
                  static_cast<unsigned long>(minutes),
                  static_cast<unsigned long>(seconds));
  } else {
    std::snprintf(buffer, size, "%02lu:%02lu",
                  static_cast<unsigned long>(minutes),
                  static_cast<unsigned long>(seconds));
  }
}

inline int8_t fiveZoneIndex(const ViewModel &model) {
  if (!model.currentHeartRateZone.available ||
      !model.heartRateZoneCount.available ||
      model.heartRateZoneCount.value != 5 ||
      model.currentHeartRateZone.value < 1 ||
      model.currentHeartRateZone.value > 5) {
    return -1;
  }
  return static_cast<int8_t>(model.currentHeartRateZone.value - 1);
}

// A received unavailable native packet suppresses the legacy fallback. A
// missing packet from an old app retains the established five-band display.
inline int8_t zoneIndex(const ViewModel &model, bool power = false) {
  const auto &zone = power ? model.zones.power : model.zones.heartRate;
  if (!zone.received) return power ? -1 : fiveZoneIndex(model);
  return zone.count >= 3 && zone.count <= 9 && zone.current > 0 &&
                 zone.current <= zone.count
             ? static_cast<int8_t>(zone.current - 1) : -1;
}
inline uint8_t zoneCount(const ViewModel &model, bool power = false) {
  const auto &zone = power ? model.zones.power : model.zones.heartRate;
  return zone.received ? zone.count : (power ? 0 : 5);
}
inline const char *zoneTitle(const ViewModel &model, bool power = false) {
  const auto &zone = power ? model.zones.power : model.zones.heartRate;
  using i18n::Text;
  if (!zone.received || !zone.count)
    return i18n::tr(power ? Text::RidePowerZone : Text::RideHeartRateZone);
  return i18n::tr(zone.native() ? (power ? Text::RidePowerZoneHealth
                                         : Text::RideHeartRateZoneHealth)
                                : Text::RideHeartRateZoneBicino);
}

inline void formatEnergy(const ViewModel &model, char *buffer,
                         std::size_t size) {
  if (!model.activeEnergyTenthsKilocalorie.available) {
    unavailable(buffer, size);
    return;
  }
  formatTenths(model.activeEnergyTenthsKilocalorie.value, buffer, size);
}

inline void formatCadence(const ViewModel &model, char *buffer,
                          std::size_t size) {
  if (!model.cyclingCadenceTenthsRpm.available) {
    unavailable(buffer, size);
    return;
  }
  formatTenths(model.cyclingCadenceTenthsRpm.value, buffer, size);
}

inline BottomMetricSelection selectBottomMetrics(const ViewModel &model) {
  if (model.usesWorkout && model.sessionState == SessionState::Ended) {
    return {BottomMetric::MaximumSpeed, BottomMetric::Energy};
  }

  const bool hasPower = model.cyclingPowerWatts.available;
  const bool hasCadence = model.cyclingCadenceTenthsRpm.available;
  if (model.usesWorkout && model.wallElapsedSeconds.available) {
    if (hasPower) {
      return {BottomMetric::WallElapsed, BottomMetric::Power};
    }
    if (hasCadence) {
      return {BottomMetric::WallElapsed, BottomMetric::Cadence};
    }
    return {BottomMetric::WallElapsed,
            model.hasActiveNavigation ? BottomMetric::RouteRemaining
                                      : BottomMetric::Altitude};
  }
  if (hasPower && hasCadence) {
    return {BottomMetric::Power, BottomMetric::Cadence};
  }
  if (hasPower) {
    return {BottomMetric::Power, BottomMetric::RouteRemaining};
  }
  if (hasCadence) {
    return {BottomMetric::Cadence, BottomMetric::RouteRemaining};
  }
  return {BottomMetric::Altitude, BottomMetric::RouteRemaining};
}

inline const char *bottomMetricTitle(BottomMetric metric) {
  using i18n::Text;
  switch (metric) {
  case BottomMetric::WallElapsed:
    return i18n::tr(Text::RideElapsedTime);
  case BottomMetric::Altitude:
    return i18n::tr(Text::RideAltitude);
  case BottomMetric::RouteRemaining:
    return i18n::tr(Text::RideRouteRemaining);
  case BottomMetric::Power:
    return i18n::tr(Text::RidePower);
  case BottomMetric::Cadence:
    return i18n::tr(Text::RideCadence);
  case BottomMetric::MaximumSpeed:
    return i18n::tr(Text::RideMaximumSpeed);
  case BottomMetric::Energy:
    return i18n::tr(Text::RideCalories);
  }
  return "--";
}

inline void formatBottomMetric(BottomMetric metric, const ViewModel &model,
                               char *buffer, std::size_t size) {
  switch (metric) {
  case BottomMetric::WallElapsed:
    formatElapsed(model.wallElapsedSeconds, buffer, size);
    return;
  case BottomMetric::Altitude:
    formatInteger(model.altitudeMeters, buffer, size);
    return;
  case BottomMetric::RouteRemaining:
    formatDistance(model.routeRemainingMeters, buffer, size);
    return;
  case BottomMetric::Power:
    formatInteger(model.cyclingPowerWatts, buffer, size);
    return;
  case BottomMetric::Cadence:
    formatCadence(model, buffer, size);
    return;
  case BottomMetric::MaximumSpeed:
    formatMaximumSpeed(model, buffer, size);
    return;
  case BottomMetric::Energy:
    formatEnergy(model, buffer, size);
    return;
  }
  unavailable(buffer, size);
}

inline bool shouldShowStatus(const ViewModel &model) {
  if (!model.usesWorkout && model.stale) return true;
  if (!model.usesWorkout) {
    return false;
  }
  if (model.stale) {
    return true;
  }
  return model.sessionState != SessionState::Running &&
         model.sessionState != SessionState::Idle;
}

// The status word at the top of Ride Stats. Empty while it is hidden: a
// phone-GPS ride with fresh data, or a running or idle workout.
inline const char *statusLabel(const ViewModel &model) {
  using i18n::Text;
  if (!shouldShowStatus(model)) return "";
  if (!model.usesWorkout) {
    return i18n::tr(model.waitingForFix ? Text::RideStatusGpsWaiting
                                       : Text::RideStatusGpsStale);
  }
  if (model.stale) {
    return i18n::tr(model.writerConnected ? Text::RideStatusDataStale
                                          : Text::RideStatusLinkLost);
  }
  switch (model.sessionState) {
  case SessionState::Starting:
    return i18n::tr(Text::RideStatusStarting);
  case SessionState::Paused:
    return i18n::tr(model.pauseOrigin ==
                            workout_telemetry_protocol::PauseOrigin::Automatic
                        ? Text::RideStatusAutoPaused
                        : Text::RideStatusPaused);
  case SessionState::Ending:
    return i18n::tr(Text::RideStatusEnding);
  case SessionState::Ended:
    return i18n::tr(Text::RideStatusEnded);
  case SessionState::Failed:
    return i18n::tr(Text::RideStatusFailed);
  case SessionState::Running:
  case SessionState::Idle:
    break;
  }
  return "";
}

} // namespace ride_telemetry_presenter
