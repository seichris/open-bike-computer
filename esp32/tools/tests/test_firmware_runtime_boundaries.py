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
        publish = section("lib/ble_navigation/ble_navigation.cpp",
                          "enum class WriterChange",
                          "\nstatic void publishSessionsLocked(")
        self.run_cpp(r'''
#include "ble_navigation/ride_controller_lease.hpp"
#include "ble_navigation/ble_link_snapshot.hpp"
#include <atomic>
#include <cassert>
using namespace ble_link_snapshot;
using namespace ride_controller_lease;
Registry links;
constexpr int portMAX_DELAY = 1;
template<class F> void withLinkRegistry(int, F fn) { fn(links); }
struct {
  Key link{1, 11};
  uint64_t session = 42;
  RideControllerLease lease{15000};
  uint32_t rideLeaseGeneration(uint32_t now) {
    return lease.isActive(now) ? lease.generation() : 0;
  }
  Key rideWriter(uint32_t now) { return lease.isActive(now) ? link : Key{}; }
  uint64_t sessionId(Key key) const { return key == link ? session : 0; }
} deviceOwnership;
std::atomic<uint32_t> ridePayloadGeneration{1}, rideDeliveryLeaseGenerationSnapshot{0};
struct BLEDebugStats {
  int gpsSource = 0;
  bool currentRoute = false, currentManeuver = false, currentWorkout = false;
  void clearRideActivity() { *this = {}; }
  template<class F> void updateWith(F fn) { fn(*this); }
} bleDebugStats;
int resets = 0, fences = 0;
void resetRideDeliveryTracking() { ++fences; }
void clearAuthenticatedBleGpsRideObservation() { ++resets; }
namespace social_riders { void reset() { ++resets; } }
namespace route_elevation_runtime { void reset() { ++resets; } }
void resetRouteReferenceTrackSession() { ++resets; }
namespace workout_telemetry_runtime { void beginAuthenticatedResynchronization() { ++resets; } }
''' + generation + publish + r'''
bool updateWriter(uint32_t now, bool release = false) {
  auto change = publishWriterLocked(now, release);
  writerChanged(change);
  return change != WriterChange::None;
}
int main() {
  auto &owner = deviceOwnership;
  ControllerIdentity rider{{0x1111, 0x2222}, 42, ControllerRole::Owner};
  owner.lease.claim(rider, 100);
  assert(updateWriter(100));
  bleDebugStats = {5, true, true, true};
  assert(!updateWriter(500)); // unrelated link event
  assert(bleDebugStats.gpsSource == 5);
  assert(updateWriter(15101));
  assert(!rideDeliveryLeaseGenerationSnapshot && !bleDebugStats.gpsSource);
  owner.lease.claim(rider, 16000);
  assert(updateWriter(16000));
  assert(resets == 5 && fences == 3);
  assert(rideDeliveryLeaseGenerationSnapshot && bleDebugStats.currentRoute &&
         bleDebugStats.currentManeuver && bleDebugStats.currentWorkout);
  assert(owner.lease.release(rider));
  assert(updateWriter(16100, true));
  assert(resets == 10 && fences == 4);
  assert(!bleDebugStats.currentRoute && !bleDebugStats.currentManeuver &&
         !bleDebugStats.currentWorkout);
  owner.lease.claim(rider, 17000);
  assert(updateWriter(17000));
  bleDebugStats.currentRoute = true;
  assert(updateWriter(33000));
  ++owner.link.generation; // handle reused while the lease is already expired
  assert(updateWriter(33001) && !bleDebugStats.currentRoute);
  owner.lease.claim(rider, 34000);
  assert(updateWriter(34000));
  bleDebugStats.currentWorkout = true;
  ++owner.session; // re-authentication on the same connection
  assert(updateWriter(34001) && !bleDebugStats.currentWorkout);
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
