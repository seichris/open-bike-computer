// What the harness's stand-ins for the firmware runtime report (BLE, the
// workout and ride-detection runtimes, the destination list, the battery).
// A scene sets these, then asks the production screen code to update.
#pragma once

#include "../../lib/ble_navigation/ble_navigation.hpp"
#include "../../lib/ble_navigation/screen_configuration_protocol.hpp"
#include "../../lib/ble_navigation/workout_telemetry_state.hpp"
#include "../../lib/ride_automation/ride_automation_runtime.hpp"

#include <maps.hpp>

namespace render_state {

extern workout_telemetry::Snapshot workout;
extern ride_automation_runtime::UiSnapshot automation;
extern WorkoutStartRequestPresentation startPresentation;
extern bool phoneTotalsFresh;
// Ride Stats: a configured layout from the phone (screen_configuration).
extern bool screenConfigurationReady;
extern screen_configuration_protocol::RideStatsLayout rideStatsLayout;
extern BLEDebugStats ble;
extern bool ownershipPairingCode;
extern DestinationCatalogSnapshot destinations;
extern DestinationPickerStatusSnapshot destinationStatus;
extern uint8_t batteryPercent;
extern bool batteryCharging;
extern bool batteryKnown;
extern int16_t phoneBatteryPercent; // -1: unknown
extern bool phoneBatteryCharging;
// Navigation from the phone, and what the map and the e-paper panel report
// (read by the e-paper's status line).
extern bool navigationActive;
extern NavigationData navigation;
extern bool routeLoaded;
extern bool mapScreenActive;
extern Maps::CameraState camera;
extern bool epaperFault;
// The phone's GPS packets keep arriving (BLEDebugStats::lastGpsPacketMs is
// "now" at every frame).
extern bool phoneGpsArriving;

// Back to "the owner's iPhone is connected, nothing running".
void reset();

} // namespace render_state
