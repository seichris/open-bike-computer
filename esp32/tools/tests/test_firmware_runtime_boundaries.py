"""Execute production firmware boundaries with deterministic host dependencies."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def section(path, start, end):
    source = (ROOT / path).read_text()
    first = source.index(start)
    return source[first:source.index(end, first)]


class FirmwareRuntimeBoundaryTests(unittest.TestCase):
    def run_cpp(self, fixture):
        compiler = shutil.which("c++")
        self.assertIsNotNone(compiler)
        with tempfile.TemporaryDirectory(prefix="firmware-boundary-") as directory:
            path = Path(directory)
            (path / "test.cpp").write_text(fixture)
            subprocess.run([
                compiler, "-std=c++17", "-Wall", "-Wextra", "-Werror",
                "-fsanitize=undefined", "-fno-sanitize-recover=all",
                "-I", str(ROOT / "lib"), str(path / "test.cpp"),
                "-o", str(path / "test"),
            ], check=True)
            result = subprocess.run([str(path / "test")], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_ride_evaluation_clock_follows_imu_acquisition(self):
        calls = section("src/main.cpp", "  waveshare_board::imu::process();",
                        "\n  logSystemDebugHeartbeat();")
        calls = "\n".join(line for line in calls.splitlines()
                          if not line.startswith("#"))
        self.run_cpp(r'''
#include "ride_automation/ride_automation_policy.hpp"
#include <cassert>
#include <cstdint>
uint32_t clockMs = 0;
uint32_t sampleDelayMs = 0;
ride_automation::TimedMetric sample{};
uint32_t millis() { return clockMs; }
namespace waveshare_board::imu {
void process() {
  clockMs += sampleDelayMs;
  sample = {true, 0.1F, clockMs, 3000};
}
}
namespace waveshare_board::shtc3 {
// The experimental e-paper profile can acquire another sensor before the
// shadow evaluation. Its delay must also precede the evaluation's clock read.
void process() { clockMs += sampleDelayMs; }
}
namespace ride_automation_runtime {
void processFirmwareShadow(uint32_t nowMs) {
  assert(ride_automation::metricFresh(sample, nowMs, 3000));
}
}
void loopBoundary() {
  const uint32_t now = millis();
  (void)now;
''' + calls + r'''
}
int main() {
  for (const uint32_t start : {1000U, UINT32_MAX - 5U}) {
    for (const uint32_t delay : {1U, 25U, 250U}) {
      clockMs = start;
      sampleDelayMs = delay;
      loopBoundary();
    }
  }
}
''')

    def test_owner_lease_reclaim_preserves_same_session_ride_activity(self):
        generation = section("lib/ble_navigation/ble_navigation.cpp",
                             "static void advanceRidePayloadGeneration()",
                             "\n// Native route/GPS timing only;")
        decode = section("lib/ble_navigation/ble_navigation.cpp",
                         "static bool decodeSessionPayload(",
                         "\n// Deliberately distinct APIs:")
        lease_hold = section("lib/ble_navigation/ble_navigation.cpp",
                             "bool BLENavigationServer::rideLeaseMayHoldSleep() const",
                             "\nbool BLENavigationServer::isDiagnosticsSessionStartInProgress() const")
        lease_hold = lease_hold.replace("BLENavigationServer::", "").replace(") const {", ") {")
        authorize = section("lib/ble_navigation/device_ownership.cpp",
                            "bool DeviceOwnership::authorizeRideWrite(",
                            "\nvoid DeviceOwnership::clearStagedWatchControllerMemory()")
        authorize = authorize.replace("DeviceOwnership::", "")
        self.run_cpp(r'''
#include "ble_navigation/disconnected_shutdown_policy.hpp"
#include "ble_navigation/ride_command_admission.hpp"
#include "ble_navigation/ride_controller_lease.hpp"
#include <atomic>
#include <cassert>
#include <cstdint>
#include <string>
struct SerialStub {
  void println(const char *) {}
  template<class... T> void printf(const char *, T...) {}
} Serial;
constexpr int pdTRUE = 1;
constexpr int pdMS_TO_TICKS(int ms) { return ms; }
int ownershipLockToken = 1;
void *deviceOwnershipMutex = &ownershipLockToken;
int xSemaphoreTake(void *, int) { return pdTRUE; }
void xSemaphoreGive(void *) {}
uint32_t clockMs = 1000;
uint32_t millis() { return clockMs; }
namespace device_ownership {
enum class AuthenticatedChannel : uint8_t {
  Navigation, Route, Gps, Settings, Auth, Workout, RideAutomation, ScreenConfiguration
};
enum class SessionRole : uint8_t { None, Owner, WatchRide };
}
using device_ownership::AuthenticatedChannel;
using device_ownership::SessionRole;
struct DeviceOwnership {
  bool sessionAuthenticated_ = true;
  SessionRole sessionRole_ = SessionRole::Owner;
  ride_controller_lease::RideControllerLease rideLease_{15000};
  ride_controller_lease::ControllerIdentity identity_{{0x1111, 0x2222}, 42,
      ride_controller_lease::ControllerRole::Owner};
  ride_controller_lease::ControllerIdentity currentControllerIdentity() const {
    return identity_;
  }
  bool isSessionAuthenticated() const { return sessionAuthenticated_; }
  bool isWatchRideSession() const { return sessionRole_ == SessionRole::WatchRide; }
  bool unwrapAuthenticatedPayload(AuthenticatedChannel, const std::string &frame,
                                  std::string &payload) {
    payload = frame;
    return true;
  }
  bool authorizeRideWrite(AuthenticatedChannel channel, uint32_t nowMs);
  uint32_t authenticatedRideLeaseGeneration(uint32_t nowMs);
} deviceOwnership;
bool DeviceOwnership::''' + authorize.replace("bool authorizeRideWrite(", "authorizeRideWrite(").replace("uint32_t authenticatedRideLeaseGeneration(", "uint32_t DeviceOwnership::authenticatedRideLeaseGeneration(") + r'''
bool deviceOwnershipReady = true;
std::atomic<bool> bleSessionAuthenticated{true};
std::atomic<uint32_t> ridePayloadGeneration{1};
std::atomic<uint32_t> rideDeliveryLeaseGenerationSnapshot{0};
std::atomic<bool> bleSessionSupportsGroupRiders{false};
std::atomic<bool> bleSessionSupportsRouteElevation{false};
std::atomic<bool> bleSessionSupportsExplicitInvalidGpsHeading{false};
std::atomic<bool> bleSessionSupportsRendererDiagnostics{false};
std::atomic<bool> bleSessionSupportsRendererBenchmarkSample{false};
std::atomic<bool> bleSessionSupportsRideDiagnostics{false};
namespace social_riders { void reset() {} }
namespace route_elevation_runtime { void reset() {} }
namespace firmware_maintenance { bool active() { return false; } }
namespace ble_disconnect_diagnostics { enum class LocalCause { OwnershipLost }; }
namespace ownership_disconnect_policy { uint32_t holdMs(bool, bool) { return 0; } }
void clearAuthenticatedBleGpsRideObservation() {}
void resetRouteReferenceTrackSession() {}
void clearRendererWindowRequest() {}
void requestOwnershipDisconnect(ble_disconnect_diagnostics::LocalCause, uint32_t) {}
int resetTrackingCalls = 0;
void resetRideDeliveryTracking() { ++resetTrackingCalls; }
struct BLEDebugStats {
  bool connected = true;
  bool authenticated = true;
  GpsSampleTiming gpsSource{};
  bool currentRoute = false;
  bool currentManeuver = false;
  bool currentWorkout = false;
  uint32_t rejectedUnauthenticatedCount = 0;
  uint32_t lastRejectedUnauthenticatedMs = 0;
  void clearRideActivity() {
    gpsSource = {};
    currentRoute = currentManeuver = currentWorkout = false;
  }
};
struct Stats {
  BLEDebugStats state;
  template<class F> void updateWith(F f) { f(state); }
} bleDebugStats;
''' + generation + decode + lease_hold + r'''
disconnected_shutdown_policy::Activity currentActivity() {
  disconnected_shutdown_policy::Activity activity;
  activity.authenticated = bleDebugStats.state.connected &&
                           bleDebugStats.state.authenticated;
  activity.navigating = bleDebugStats.state.currentRoute ||
                        bleDebugStats.state.currentManeuver;
  activity.workout = bleDebugStats.state.currentWorkout;
  activity.liveRideLease = activity.authenticated &&
                           (activity.navigating || activity.workout) &&
                           rideLeaseMayHoldSleep();
  activity.position = bleDebugStats.state.gpsSource;
  return activity;
}
int main() {
  // Owner authenticates and starts active navigation with a live lease.
  clockMs = 1000;
  assert(deviceOwnership.rideLease_.claim(deviceOwnership.identity_, clockMs) ==
         ride_controller_lease::ClaimResult::Granted);
  rideDeliveryLeaseGenerationSnapshot.store(
      deviceOwnership.authenticatedRideLeaseGeneration(clockMs));
  bleDebugStats.state.currentRoute = true;
  bleDebugStats.state.currentManeuver = true;
  bleDebugStats.state.currentWorkout = true;
  assert(rideLeaseMayHoldSleep());
  assert(currentActivity().inUse(clockMs));

  // After a >= 15 s pause, the lease expires: a truly silent/dead app stops
  // holding sleep and counts down to deep sleep.
  clockMs = 16000;
  assert(!rideLeaseMayHoldSleep());
  assert(!currentActivity().inUse(clockMs));
  {
    disconnected_shutdown_policy::Tracker silentTracker;
    assert(silentTracker.update(clockMs, currentActivity().inUse(clockMs), 120, true).action ==
           disconnected_shutdown_policy::Action::CountdownStarted);
    assert(silentTracker.update(clockMs + 120000, currentActivity().inUse(clockMs + 120000),
                                120, true).action ==
           disconnected_shutdown_policy::Action::ShutdownDue);
  }

  // Same authenticated owner sends ScreenConfiguration while lease is expired
  // (leaseGeneration == 0 -> generation snapshot changes): must NOT wipe
  // same-session navigation or workout retention.
  std::string out;
  assert(decodeSessionPayload(AuthenticatedChannel::ScreenConfiguration, "scfg",
                              out, "screen config", false));
  assert(bleDebugStats.state.currentRoute && bleDebugStats.state.currentManeuver &&
         bleDebugStats.state.currentWorkout);
  assert(!rideLeaseMayHoldSleep());

  // Same authenticated owner then sends stationary GPS or battery setting
  // (silently reclaiming the owner lease and bumping generation): route,
  // maneuver, and workout stay retained and liveRideLease becomes true again.
  clockMs = 20000;
  const uint32_t genBefore = ridePayloadGeneration.load();
  assert(decodeSessionPayload(AuthenticatedChannel::Gps, "gps", out, "gps", false));
  assert(ridePayloadGeneration.load() != genBefore);
  assert(bleDebugStats.state.currentRoute && bleDebugStats.state.currentManeuver &&
         bleDebugStats.state.currentWorkout);
  assert(rideLeaseMayHoldSleep());
  assert(currentActivity().inUse(clockMs));

  // Second >= 15 s pause followed by battery Settings packet: same invariant.
  clockMs = 40000;
  assert(!rideLeaseMayHoldSleep());
  assert(decodeSessionPayload(AuthenticatedChannel::Settings, "batt", out, "settings", false));
  assert(bleDebugStats.state.currentRoute && bleDebugStats.state.currentManeuver &&
         bleDebugStats.state.currentWorkout);
  assert(rideLeaseMayHoldSleep());
  assert(currentActivity().inUse(clockMs));

  // Real session / explicit lease-release boundary clears all retained activity.
  resetRideSessionGeneration();
  assert(!bleDebugStats.state.currentRoute && !bleDebugStats.state.currentManeuver &&
         !bleDebugStats.state.currentWorkout);
  assert(!currentActivity().inUse(clockMs));
}
''')

    def test_idle_shutdown_drains_ble_inputs_and_protects_maintenance_and_transfers(self):
        idle_fn = section("src/main.cpp", "static void processIdleShutdown()",
                          "\n// Builds the LVGL interface:")
        admission = section("lib/ble_navigation/ble_navigation.cpp",
                            "uint32_t BLENavigationServer::drainPendingInputsForShutdownCheck()",
                            "bool BLENavigationServer::rideLeaseMayHoldSleep()")
        self.run_cpp(r'''
#include "ble_navigation/disconnected_shutdown_policy.hpp"
#include "firmware_maintenance/firmware_maintenance.hpp"
#include <cassert>
#include <cstdint>
#include <functional>
namespace board::power { constexpr bool qualifiedPowerControl = true; }
namespace pwr_key_wake { constexpr bool kBuildEnabled = false; }
struct SerialStub {
  void println(const char *) {}
  void flush() {}
  template<class... T> void printf(const char *, T...) {}
} Serial;
uint32_t clockMs = 0;
uint32_t millis() { return clockMs; }
namespace screen_configuration {
uint32_t changes = 0;
uint32_t contentChangeCount() { return changes; }
}
struct DisplayTimeouts { uint16_t dimAfterSeconds = 15, displayOffAfterSeconds = 45; };
struct {
  DisplayTimeouts timeouts{};
  uint8_t brightness = 80;
  bool autoOff = true;
  DisplayTimeouts displayInactivityTimeouts() const { return timeouts; }
  uint8_t savedBrightnessPercent() const { return brightness; }
  bool automaticDisplayOffEnabled() const { return autoOff; }
} displayPowerManager;
struct {
  uint16_t friendMarkerScalePercent = 100;
  uint8_t tapToSwitchScreens = 0;
  uint32_t disconnectedSleepTimeoutSeconds = 120;
} mapRenderSettings;
bool navBatterySaving = false;
bool mapNavigationBatterySavingEnabled() { return navBatterySaving; }
bool riderInputPending = false;
namespace apple_media {
enum class LinkState { Idle, Pairing };
LinkState state = LinkState::Idle;
LinkState linkState() { return state; }
}
namespace firmware_maintenance {
Stage currentStage = Stage::Normal;
Stage stage() { return currentStage; }
}
enum class PendingMapRendererActivationSource { None, Transfer };
struct {
  PendingMapRendererActivationSource source = PendingMapRendererActivationSource::None;
} pendingMapRendererActivation;
struct {
  bool enabled = false;
  bool commit = false;
  bool isSessionEnabled() const { return enabled; }
  bool commitInProgress() const { return commit; }
} deviceTransferHttp;
struct {
  bool sleepHoldWork = false;
  bool hasActiveSleepHoldWork() const { return sleepHoldWork; }
} mapTransferHttp;
struct BLEDebugStats {
  bool connected = true;
  bool authenticated = true;
  bool currentRoute = false;
  bool currentManeuver = false;
  bool currentWorkout = false;
  GpsSampleTiming gpsSource{};
};
#include <atomic>
std::atomic<uint32_t> completedBleWrites{0}, shutdownWritesInFlight{0};
std::atomic<bool> shutdownWritesClosed{false};
bool pending = false;
bool hasPendingInboundBleInput() { return pending; }
int idleAdmissionMux, drains;
void portENTER_CRITICAL(int *) {}
void portEXIT_CRITICAL(int *) {}
void beginShutdownBleReplyDrain() { ++drains; }
struct BLENavigationServer {
  BLEDebugStats stats{};
  bool pairing = false;
  bool claimed = true;
  bool leaseLive = true;
  bool diagnosticsStarting = false;
  bool ownershipRestart = false;
  int drainCalls = 0;
  std::function<void()> onDrain;
  bool tryCommitIdleShutdown(uint32_t);
  uint32_t drainPendingInputsForShutdownCheck();
  void process() {
    pending = false;
    ++drainCalls;
    if (onDrain) {
      auto fn = onDrain;
      onDrain = nullptr;
      fn();
    }
  }
  bool hasOwnershipPairingCode() const { return pairing; }
  bool isOwnershipClaimed() const { return claimed; }
  bool rideLeaseMayHoldSleep() const { return leaseLive; }
  bool isDiagnosticsSessionStartInProgress() const { return diagnosticsStarting; }
  bool isOwnershipRestartPending() const { return ownershipRestart; }
  BLEDebugStats getDebugStats() const { return stats; }
} bleNavServer;
disconnected_shutdown_policy::MotionHold currentGnssMotionHold() { return {}; }
struct {
  int shutdownCalls = 0;
  void deviceShutdown() { ++shutdownCalls; }
} power;
''' + admission + idle_fn + r'''
int main() {
  // Start countdown at t = 0 with a connected idle phone.
  clockMs = 0;
  pending = true;
  processIdleShutdown();
  assert(bleNavServer.drainCalls == 1 && power.shutdownCalls == 0);

  // Just before ShutdownDue at t = 120000, a queued BLE DTRN prepare|firmware
  // command is drained before ShutdownDue commits and holds sleep via RebootPending.
  clockMs = 120000;
  pending = true;
  bleNavServer.onDrain = [] {
    firmware_maintenance::currentStage = firmware_maintenance::Stage::RebootPending;
  };
  processIdleShutdown();
  assert(bleNavServer.drainCalls == 2 && power.shutdownCalls == 0);

  // Release RebootPending, restart countdown, then test async diagnostics start.
  firmware_maintenance::currentStage = firmware_maintenance::Stage::Normal;
  clockMs = 121000;
  processIdleShutdown();
  assert(power.shutdownCalls == 0);
  clockMs = 241000;
  pending = true;
  bleNavServer.onDrain = [] { bleNavServer.diagnosticsStarting = true; };
  processIdleShutdown();
  assert(power.shutdownCalls == 0);

  // Release diagnostics start, restart countdown, then test map library/rollback work.
  bleNavServer.diagnosticsStarting = false;
  clockMs = 242000;
  processIdleShutdown();
  clockMs = 362000;
  pending = true;
  bleNavServer.onDrain = [] { mapTransferHttp.sleepHoldWork = true; };
  processIdleShutdown();
  assert(power.shutdownCalls == 0);

  // Release map work, restart countdown, then test queued Route arriving at deadline.
  mapTransferHttp.sleepHoldWork = false;
  clockMs = 363000;
  processIdleShutdown();
  clockMs = 483000;
  pending = true;
  bleNavServer.onDrain = [] { bleNavServer.stats.currentRoute = true; };
  processIdleShutdown();
  assert(power.shutdownCalls == 0);

  // Clear route, restart countdown, then verify routine idle traffic (no holds)
  // commits ShutdownDue at the deadline.
  bleNavServer.stats.currentRoute = false;
  clockMs = 484000;
  processIdleShutdown();
  clockMs = 603999;
  processIdleShutdown();
  assert(power.shutdownCalls == 0);
  clockMs = 604000;
  // Inputs racing the final sample invalidate it without restarting the timeout.
  pending = true;
  assert(!bleNavServer.tryCommitIdleShutdown(0));
  pending = false;
  shutdownWritesInFlight = 1;
  processIdleShutdown();
  ++completedBleWrites;
  shutdownWritesInFlight = 0;
  assert(!bleNavServer.tryCommitIdleShutdown(0));
  assert(!shutdownWritesClosed && power.shutdownCalls == 0 && drains == 0);
  ++clockMs;
  processIdleShutdown();
  assert(shutdownWritesClosed && power.shutdownCalls == 1 && drains == 1);
  assert(!bleNavServer.tryCommitIdleShutdown(1));
}
''')

    def test_route_rejection_has_no_map_side_effects(self):
        handler = section("lib/ble_navigation/ble_navigation.cpp",
                          "static void handleRouteGeometryPayload(",
                          "\nstatic void handleGpsPayload(")
        self.run_cpp(r'''
#include <cassert>
#include <cstdint>
#include <cstring>
#include <cstddef>
#include <vector>
struct SerialStub {
  void println(const char *) {}
  template<class... T> void printf(const char *, T...) {}
} Serial;
namespace power_metrics {
enum class BlePacketClass { Route };
void noteBlePacket(BlePacketClass) {}
}
namespace map_render_policy { enum class Reason { Route }; }
void requestMapRender(map_render_policy::Reason) {}
void clearCurrentNavigationData() {}
struct BLEDebugStats {
  uint32_t routePacketCount=0, lastRoutePacketMs=0;
  bool currentRoute = false;
};
struct Stats {
  BLEDebugStats state;
  template<class F> void updateWith(F f) { f(state); }
} bleDebugStats;
uint32_t millis() { return 1000; }
uint32_t lastRouteHash = 0;
size_t lastRouteLen = 0;
bool gpsReceivedFromApp = false;
struct Gps { struct Data { double latitude=10, longitude=20; } gpsData; } gps;
int mapEntryCalls = 0;
bool noteNavigationInputForMapEntry() { ++mapEntryCalls; return true; }
struct Overlay {
  bool accept = false;
  int parseCalls = 0;
  bool hasRoute() { return true; }
  void clear() {}
  std::vector<uint8_t> stored;
  bool matchesRouteData(const uint8_t *bytes, size_t length) const {
    return stored == std::vector<uint8_t>(bytes, bytes + length);
  }
  bool parseRouteData(const uint8_t *bytes, size_t length) {
    ++parseCalls;
    if (accept) stored.assign(bytes, bytes + length);
    return accept;
  }
} routeOverlay;
// Development profiles (RTK1 compiled in); production compiles the clear out.
struct RouteReferenceTrack {
  static constexpr bool ENABLED = true;
  int clearCalls = 0;
  bool clear() { ++clearCalls; return true; }
} routeReferenceTrack;
''' + handler + r'''
int main() {
  const int32_t points[] = {30000000, 40000000, 0};
  const auto *bytes = reinterpret_cast<const uint8_t *>(points);
  handleRouteGeometryPayload(bytes, sizeof(points), "native");
  assert(gps.gpsData.latitude == 10 && gps.gpsData.longitude == 20);
  assert(mapEntryCalls == 0 && lastRouteLen == 0);
  assert(!bleDebugStats.state.currentRoute);
  routeOverlay.accept = true;
  handleRouteGeometryPayload(bytes, sizeof(points), "fallback");
  assert(gps.gpsData.latitude == 30 && gps.gpsData.longitude == 40);
  assert(mapEntryCalls == 1 && lastRouteLen == sizeof(points));
  assert(bleDebugStats.state.currentRoute);
  bleDebugStats.state.currentRoute = false; // New controller session.
  // Re-pairing may require map entry even when route content is unchanged.
  handleRouteGeometryPayload(bytes, sizeof(points), "fallback");
  assert(mapEntryCalls == 2 && routeOverlay.parseCalls == 2);
  assert(bleDebugStats.state.currentRoute);
  // These distinct WGS-84 routes have equal length and the same base-31 hash.
  uint8_t colliding[12] = {0, 31};
  handleRouteGeometryPayload(colliding, sizeof(colliding), "native");
  const uint32_t collisionHash = lastRouteHash;
  assert(routeOverlay.parseCalls == 3);
  colliding[0] = 1; colliding[1] = 0;
  handleRouteGeometryPayload(colliding, sizeof(colliding), "fallback");
  assert(lastRouteHash == collisionHash);
  assert(routeOverlay.parseCalls == 4);
  // Route windows never touch the saved route drawn under a detour; only the
  // explicit empty packet (navigation stopped) clears it with the route.
  assert(routeReferenceTrack.clearCalls == 0);
  handleRouteGeometryPayload(nullptr, 0, "native");
  assert(routeReferenceTrack.clearCalls == 1);
  assert(!bleDebugStats.state.currentRoute);
}
''')

    def test_malformed_route_preserves_previous_geometry(self):
        parser = section("lib/route_overlay/route_overlay.cpp",
                         "bool RouteOverlay::parseRouteData(",
                         "\nvoid RouteOverlay::clear()")
        self.run_cpp(r'''
#include <cassert>
#include <cstdint>
#include <cstring>
#include <vector>
#include <memory>
#include <new>
struct SerialStub {
  void println(const char *) {}
  template<class... T> void printf(const char *, T...) {}
} Serial;
struct GeoPoint { int32_t lat, lon; };
template<class T> using PsramAllocator = std::allocator<T>;
void portENTER_CRITICAL(int *) {}
void portEXIT_CRITICAL(int *) {}
class RouteOverlay {
public:
  std::vector<GeoPoint, PsramAllocator<GeoPoint>> points{{1, 2}, {3, 4}};
  mutable int routeMutex = 0;
  uint32_t revisionCounter = 0;
  bool parseRouteData(const uint8_t *, size_t);
  bool matchesRouteData(const uint8_t *, size_t) const;
};
''' + parser + r'''
void reject(const uint8_t *bytes, size_t length) {
  RouteOverlay route;
  assert(!route.parseRouteData(bytes, length));
  assert(route.points.size() == 2 && route.points[0].lat == 1);
  assert(route.revisionCounter == 0);
}
int main() {
  uint8_t bytes[16]{};
  int32_t first = INT32_MAX;
  std::memcpy(bytes, &first, sizeof(first));
  bytes[8] = 1;
  reject(bytes, 12); // Previously overflowed signed latitude accumulation.
  std::memset(bytes, 0, sizeof(bytes));
  for (size_t length : {1U, 7U, 9U, 11U, 13U}) reject(bytes, length);
  first = 89999999;
  std::memcpy(bytes, &first, sizeof(first));
  bytes[8] = 2;
  reject(bytes, 12); // Valid seed, invalid accumulated WGS-84 point.
  first = 1000000;
  std::memcpy(bytes, &first, sizeof(first));
  bytes[8] = 0xff; bytes[9] = 0xff; // Negative little-endian delta.
  RouteOverlay route;
  assert(route.parseRouteData(bytes, 12));
  assert(route.points.size() == 2 && route.points[1].lat == 999999);
  assert(route.matchesRouteData(bytes, 12));
  const uint32_t acceptedRevision = route.revisionCounter;
  bytes[10] = 1;
  assert(!route.matchesRouteData(bytes, 12));
  bytes[10] = 0;
  assert(!route.matchesRouteData(bytes, 13));
  assert(!route.matchesRouteData(nullptr, 12));
  assert(route.revisionCounter == acceptedRevision);
  assert(route.parseRouteData(nullptr, 0));
  assert(!route.matchesRouteData(bytes, 12));
  assert(route.points.empty());
}
''')

    def test_legacy_gps_rejects_out_of_range_coordinates_at_ingress(self):
        self.run_cpp(r'''
#include "ble_navigation/gps_input_freshness.hpp"
#include <cassert>
#include <cstdint>
#include <cstring>
#include <initializer_list>
int main() {
  uint8_t bytes[30]{};
  for (size_t length : {8U, 10U, 14U, 16U, 18U, 22U, 26U, 30U}) {
    for (int32_t latitude : {90000001, -90000001, INT32_MAX, INT32_MIN}) {
      std::memcpy(bytes, &latitude, sizeof(latitude));
      assert(!gps_input_freshness::acceptsPayload(bytes, length));
    }
    std::memset(bytes, 0, sizeof(bytes));
    for (int32_t longitude : {180000001, -180000001, INT32_MAX, INT32_MIN}) {
      std::memcpy(bytes + 4, &longitude, sizeof(longitude));
      assert(!gps_input_freshness::acceptsPayload(bytes, length));
    }
    std::memset(bytes, 0, sizeof(bytes));
    assert(gps_input_freshness::acceptsPayload(bytes, length));
  }
}
''')


if __name__ == "__main__":
    unittest.main()
