// Host stand-ins for the firmware runtime the rendered screen files call:
// BLE, the workout and ride-detection runtimes, the destination list, GPS,
// the battery and the main screen's globals. Each reports render_state.
// None of this is production code; the screens drawn with it are.
#include "render_state.hpp"

#include "../../lib/battery/battery.hpp"
#include "../../lib/epaper_display/epaper_display.hpp"
#include "../../lib/ble_navigation/screen_configuration.hpp"
#include "../../lib/ble_navigation/workout_telemetry_runtime.hpp"
#include "../../lib/gps/gps.hpp"
#include "../../lib/gui/src/mainScr.hpp"
#include "render_core.hpp"

#include <route_overlay.hpp>

namespace render_state {

workout_telemetry::Snapshot workout{};
ride_automation_runtime::UiSnapshot automation{};
WorkoutStartRequestPresentation startPresentation =
    WorkoutStartRequestPresentation::StartOnIPhone;
bool phoneTotalsFresh = false;
bool screenConfigurationReady = false;
screen_configuration_protocol::RideStatsLayout rideStatsLayout{};
BLEDebugStats ble{};
bool ownershipPairingCode = false;
DestinationCatalogSnapshot destinations{};
DestinationPickerStatusSnapshot destinationStatus{};
uint8_t batteryPercent = 76;
bool batteryCharging = false;
bool batteryKnown = true;
int16_t phoneBatteryPercent = -1;
bool phoneBatteryCharging = false;
bool navigationActive = false;
NavigationData navigation{};
bool routeLoaded = false;
bool mapScreenActive = false;
Maps::CameraState camera{};
bool epaperFault = false;
bool phoneGpsArriving = true;

void reset() {
  workout = {};
  automation = {};
  startPresentation = WorkoutStartRequestPresentation::StartOnIPhone;
  phoneTotalsFresh = false;
  screenConfigurationReady = false;
  rideStatsLayout = {};
  ble = {};
  ble.initialized = true;
  ble.connected = true;
  ble.authenticated = true;
  ownershipPairingCode = false;
  destinations = DestinationCatalogSnapshot{};
  destinationStatus = {};
  batteryPercent = 76;
  batteryCharging = false;
  batteryKnown = true;
  phoneBatteryPercent = -1;
  phoneBatteryCharging = false;
  navigationActive = false;
  navigation = {};
  routeLoaded = false;
  mapScreenActive = false;
  camera = {};
  epaperFault = false;
  phoneGpsArriving = true;
}

} // namespace render_state

// BLE (lib/ble_navigation/ble_navigation.cpp).
BLENavigationServer bleNavServer;
MapRenderSettings mapRenderSettings{};
bool BLENavigationServer::requestWorkoutStart() { return false; }
WorkoutStartRequestPresentation
BLENavigationServer::workoutStartRequestPresentation() const {
  return render_state::startPresentation;
}
BLEDebugStats BLENavigationServer::getDebugStats() const {
  BLEDebugStats stats = render_state::ble;
  if (render_state::phoneGpsArriving)
    stats.lastGpsPacketMs = render::nowMs();
  return stats;
}
bool BLENavigationServer::hasOwnershipPairingCode() {
  return render_state::ownershipPairingCode;
}
bool BLENavigationServer::hasRideWriter() const {
  return render_state::ble.authenticated;
}

bool BLENavigationServer::isAuthenticated() const {
  return render_state::ble.authenticated;
}
int16_t getPhoneBatteryLevelPercent() { return render_state::phoneBatteryPercent; }
bool isPhoneBatteryCharging() { return render_state::phoneBatteryCharging; }
bool phoneRideTotalsFresh(uint32_t) { return render_state::phoneTotalsFresh; }
DestinationCatalogSnapshot getDestinationCatalogSnapshot() {
  return render_state::destinations;
}
DestinationPickerStatusSnapshot getDestinationPickerStatusSnapshot() {
  return render_state::destinationStatus;
}
bool requestDestinationRoute(uint32_t, uint16_t) { return false; }
NavigationData getCurrentNavigationData() { return render_state::navigation; }
bool hasCurrentNavigationData() { return render_state::navigationActive; }

// Workout telemetry and ride detection.
namespace workout_telemetry_runtime {
workout_telemetry::Snapshot snapshot(uint32_t) { return render_state::workout; }
} // namespace workout_telemetry_runtime
namespace ride_automation_runtime {
UiSnapshot uiSnapshot(uint32_t) { return render_state::automation; }
bool respondToStartPrompt(bool, uint32_t) { return false; }
} // namespace ride_automation_runtime
namespace screen_configuration {
bool isReady() { return render_state::screenConfigurationReady; }
} // namespace screen_configuration
const screen_configuration_protocol::RideStatsLayout &currentRideStatsLayout() {
  return render_state::rideStatsLayout;
}

// GPS: the board's own receiver is idle; Ride Stats reads phone data.
// Every Gps member has a default initialiser (gpsData{}, presentationSample{}).
Gps::Gps() = default;
Gps gps;

// Battery.
Battery::Battery() {}
bool Battery::readBatteryStatus(uint8_t &percentage, bool &charging) {
  percentage = render_state::batteryPercent;
  charging = render_state::batteryCharging;
  return render_state::batteryKnown;
}
Battery battery;

// The main screen (mainScr.cpp), which the harness replaces.
lv_obj_t *mainScreen = nullptr;
bool isMainScreen = false;
uint8_t activeTile = 0;
bool waitScreenRefresh = false;
void updateNavEvent(lv_event_t *) {}
void loadMainScreen() {}
uint32_t currentScreenInstanceID() { return 1; }
bool isMapScreenActive() { return render_state::mapScreenActive; }
bool isMapGuidanceScreenActive() { return false; }
void showNextMainScreen() {}
void showPreviousMainScreen() {}
void zoomInEvent(lv_event_t *) {}
void zoomOutEvent(lv_event_t *) {}
void requestMapRender(map_render_policy::Reason) {}

// The map view and the route (lib/maps, lib/route_overlay).
Maps::CameraState Maps::captureCameraState() const { return render_state::camera; }
void Maps::centerOnGps(double, double) {}
Maps mapView;
bool RouteOverlay::hasRoute() const { return render_state::routeLoaded; }
RouteOverlay routeOverlay;

// The e-paper panel driver (lib/epaper_display).
namespace epaper {
void prioritize() {}
void invalidateContext() {}
Status status() {
  Status status{};
  status.fault = render_state::epaperFault;
  return status;
}
} // namespace epaper
