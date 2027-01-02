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
                            "disconnected_shutdown_policy::Observation\n"
                            "BLENavigationServer::drainPendingInputsForShutdownCheck()",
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
  uint8_t mapTheme = 0;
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
disconnected_shutdown_policy::Link idleShutdownLink;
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
  bool tryCommitIdleShutdown(disconnected_shutdown_policy::Observation);
  disconnected_shutdown_policy::Observation drainPendingInputsForShutdownCheck();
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
  // Start countdown at t = 0 with two connected idle links (phone + Watch).
  assert(idleShutdownLink.reserve(2));
  idleShutdownLink.finishAdmission(true);
  assert(idleShutdownLink.reserve(2));
  idleShutdownLink.finishAdmission(true);
  assert(idleShutdownLink.connected == 2);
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

  // Clear route, restart countdown, then test ownership-reset restart hold.
  bleNavServer.stats.currentRoute = false;
  clockMs = 484000;
  processIdleShutdown();
  clockMs = 604000;
  bleNavServer.ownershipRestart = true;
  processIdleShutdown();
  assert(power.shutdownCalls == 0);

  // Release ownership restart, restart countdown, and verify physical wake
  // input (riderInputPending) resets the idle timer before deadline.
  bleNavServer.ownershipRestart = false;
  clockMs = 605000;
  processIdleShutdown();
  clockMs = 724000;
  riderInputPending = true;
  processIdleShutdown();
  assert(!riderInputPending && power.shutdownCalls == 0);
  clockMs = 725000;
  processIdleShutdown();
  assert(power.shutdownCalls == 0);

  // One link disconnects while the second link stays active and parked.
  // Connection transitions alone never restart the idle countdown.
  clockMs = 780000;
  assert(idleShutdownLink.beginDisconnect());
  idleShutdownLink.finishDisconnect(clockMs);
  assert(idleShutdownLink.connected == 1);
  processIdleShutdown();
  assert(power.shutdownCalls == 0);

  clockMs = 844999;
  processIdleShutdown();
  assert(power.shutdownCalls == 0);
  clockMs = 845000;
  // Inputs, writes, admissions, or disconnects racing the final sample
  // invalidate only that sample without restarting the timeout or poisoning
  // shutdownWritesClosed.
  const auto snap = bleNavServer.drainPendingInputsForShutdownCheck();
  pending = true;
  assert(!bleNavServer.tryCommitIdleShutdown(snap));
  pending = false;
  shutdownWritesInFlight = 1;
  processIdleShutdown();
  assert(!shutdownWritesClosed && !idleShutdownLink.committed);
  ++completedBleWrites;
  shutdownWritesInFlight = 0;
  assert(!bleNavServer.tryCommitIdleShutdown(snap));
  assert(!shutdownWritesClosed && !idleShutdownLink.committed);

  // In-flight second-slot admission blocks commit; a failed admission releases
  // only that reservation without touching the active first slot.
  assert(idleShutdownLink.reserve(2));
  processIdleShutdown();
  assert(!shutdownWritesClosed && !idleShutdownLink.committed && power.shutdownCalls == 0);
  idleShutdownLink.finishAdmission(false);
  assert(idleShutdownLink.connected == 1);

  // In-flight disconnect blocks commit; completing a disconnect between drain
  // and commit invalidates that stale observation without resetting the timer.
  const auto beforeDrop = bleNavServer.drainPendingInputsForShutdownCheck();
  assert(idleShutdownLink.beginDisconnect());
  processIdleShutdown();
  assert(!shutdownWritesClosed && !idleShutdownLink.committed && power.shutdownCalls == 0);
  idleShutdownLink.finishDisconnect(clockMs);
  assert(idleShutdownLink.connected == 0);
  assert(!bleNavServer.tryCommitIdleShutdown(beforeDrop));
  assert(!shutdownWritesClosed && !idleShutdownLink.committed);

  // Reconnect a parked link mid-sample: stale generation defers once, then the
  // next poll commits idle sleep even while the parked link remains connected.
  const auto beforeReconnect = bleNavServer.drainPendingInputsForShutdownCheck();
  assert(idleShutdownLink.reserve(2));
  idleShutdownLink.finishAdmission(true);
  assert(!bleNavServer.tryCommitIdleShutdown(beforeReconnect));
  assert(!shutdownWritesClosed && !idleShutdownLink.committed && power.shutdownCalls == 0);

  ++clockMs;
  processIdleShutdown();
  assert(shutdownWritesClosed && idleShutdownLink.committed &&
         idleShutdownLink.connected == 1 && power.shutdownCalls == 1 && drains == 1);
  assert(!idleShutdownLink.reserve(2));
  assert(!bleNavServer.tryCommitIdleShutdown(
      {completedBleWrites.load(), idleShutdownLink.generation}));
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

    def test_idle_ride_stats_reenables_start_and_tracks_role_without_new_data(self):
        main = "lib/gui/src/mainScr.cpp"
        ride = "lib/gui/src/rideTelemetryScr.cpp"
        self.run_cpp(r'''
#include "gui/src/uiUpdatePolicy.hpp"
#include "gui/src/mainScreenTypes.hpp"
#include <cassert>
''' + section("lib/ble_navigation/ble_navigation.hpp",
              "enum class WorkoutStartRequestPresentation", "/**") + r'''
using Presentation = WorkoutStartRequestPresentation;
struct {
  Presentation role = Presentation::StartOnIPhone;
  Presentation workoutStartRequestPresentation() { return role; }
} bleNavServer;
struct { bool showStartWorkoutButton = true; } rideMetricPlacement;
''' + section(ride, "bool rideStartWorkoutRequestPending", "using ConfigurableSlotViews") +
            section(ride, "bool rideStartWorkoutNeedsUpdate(", "ride_telemetry_presenter::ViewModel currentRideViewModel()") + r'''
uint32_t clockMs, lastRideStatsUpdateMs;
uint32_t millis() { return clockMs; }
ui_update_policy::ChangeTracker uiChangeTracker;
int redraws = 0;
void updateRidePage(tileName tile, bool) {
  assert(tile == RIDESTATS);
  ++redraws;
  struct { bool usesWorkout = false; } model;
''' + section(ride, "  const WorkoutStartRequestPresentation startWorkoutPresentation =", "  setStartWorkoutLoading(") + r'''
}
void tick(tileName activeTile, uint32_t nowMs) {
  clockMs = nowMs;
  switch (activeTile) {
''' + section(main, "    case SPEED:\n    case POWER_CADENCE:\n    case RIDESTATS:", "    case CLOCK:") + r'''
  default: break;
  }
}
int main() {
  constexpr uint32_t start = UINT32_MAX - 10000;
  clockMs = start;
  rideStartWorkoutRequestPending = true;
  rideStartWorkoutRequestStartedAtMs = start;
  updateRidePage(RIDESTATS, false);
  for (uint32_t elapsed = 0; elapsed < 20000; elapsed += 100)
    tick(RIDESTATS, start + elapsed);
  assert(rideStartWorkoutRequestPending && redraws == 1);
  tick(RIDESTATS, start + 20000);
  assert(!rideStartWorkoutRequestPending && redraws == 2);
  tick(RIDESTATS, start + 21000);
  assert(redraws == 2);
  bleNavServer.role = Presentation::StartOnAppleWatch;
  tick(SPEED, start + 22000);
  tick(POWER_CADENCE, start + 22000);
  tick(RIDESTATS, start + 22000);
  assert(redraws == 3);
  bleNavServer.role = Presentation::Unavailable;
  tick(RIDESTATS, start + 23000);
  assert(redraws == 4);
  tick(RIDESTATS, start + 24000);
  assert(redraws == 4);
}
''')

    def test_idle_ride_pages_observe_independent_workout_changes(self):
        main = "lib/gui/src/mainScr.cpp"
        self.run_cpp(r'''
#define FIRMWARE_DIAGNOSTICS 1
#include "ble_navigation/workout_telemetry_state.hpp"
#include "ride_automation/ride_automation_runtime.hpp"
#include "gui/src/uiUpdatePolicy.hpp"
#include <cassert>
#include <type_traits>
struct Server { bool hasRideWriter() const { return true; } } bleNavServer;
namespace workout_telemetry_runtime {
workout_telemetry::State state;
auto snapshot(uint32_t now) { return workout_telemetry::makeSnapshot(state, now); }
}
namespace ride_automation_runtime { UiSnapshot uiSnapshot(uint32_t) { return {}; } }
''' + section(main, "constexpr uint64_t FNV_OFFSET", "void hashText(") + \
            section(main, "template <typename T>\nvoid hashOptionalMetric", "uint64_t navigationSignature") + \
            section(main, "uint64_t workoutSignature(", "void hashScreenMapSettings(") + r'''
int main() {
  using namespace ui_update_policy;
  using namespace workout_telemetry_protocol;
  auto &state = workout_telemetry_runtime::state;
  state.coreReceived = state.extendedReceived = true;
  state.lastCoreReceivedAtMs = state.lastExtendedReceivedAtMs = 100;
  state.sessionState = SessionState::Paused;
  ChangeTracker tracker;
  SourceSignatures signatures;
  auto repaint = [&](uint32_t nowMs) {
    signatures[Source::Workout] = workoutSignature(nowMs);
    tracker.observe(signatures);
    return tracker.take(Source::Workout);
  };
  assert(repaint(100) && !repaint(101));
  state.originReceived = true;
  state.wallElapsedSeconds = {true, 20};
  assert(repaint(102));
  state.pauseOrigin = PauseOrigin::Automatic;
  assert(repaint(103));
  state.wallElapsedSeconds.value++;
  assert(repaint(104) && !repaint(105));
  state.sessionState = SessionState::Running;
  assert(repaint(106));
  for (auto *zone : {&state.zones.power, &state.zones.heartRate}) {
    zone->received = true;
    zone->sequence = 1;
    zone->receivedAtMs = 110;
    zone->sampleAgeMs = zone == &state.zones.power ? 4000 : 28000;
    zone->count = 5;
    zone->current = 2;
    assert(repaint(110));
    zone->sequence++;
    zone->current = 3;
    assert(repaint(111) && !repaint(112));
  }
  // With the same core and extended pair both highlights expire before
  // general telemetry becomes stale. Unchanged samples stay quiet.
  assert(!repaint(1109) && repaint(1110) && !repaint(1111));
  assert(!repaint(2109) && repaint(2110) && !repaint(2111));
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

    def test_imu_standby_after_drain(self):
        power = section("lib/power/power.cpp", "void Power::powerOffPeripherals()",
                        "sleep_audit::peripheralsReturned();")
        arm_wake = power.index("pwr_key_wake::prepareBeforeBusRelease()")
        self.assertLess(power.index("imu::prepareForSleep()"), arm_wake)
        self.assertLess(arm_wake, power.index("i2c::closeForShutdown()"))
        self.assertIn("board::power::qualifiedPowerControl", power)
        path = "lib/waveshare_board/qmi8658"
        self.run_cpp(r'''
#include <cassert>
#include <cstdint>
#include <math.h>
#define WAVESHARE_IMU_DIAGNOSTICS 1
struct { void printf(const char *, ...) {} void println(const char *) {} } Serial;
uint32_t now = 0;
void delay(unsigned ms) { now += ms; }
uint32_t millis() { return now; }
namespace waveshare_board {
constexpr uint8_t QMI8658_ADDR_PRIMARY = 0x6B, QMI8658_ADDR_FALLBACK = 0x6A;
namespace i2c {
uint8_t address = 0, regs[256] = {};
int failedWrite = -1, writes = 0;
bool mismatch = false;
bool probe(uint8_t addr, const char *, int) { return addr == address; }
bool readRegister8(uint8_t addr, uint8_t reg, uint8_t &v, const char *, int) {
  assert(addr == address);
  v = mismatch && reg == 8 ? 3 : regs[reg];
  return true;
}
bool readRegisterBlock8(uint8_t addr, uint8_t reg, uint8_t *v, uint8_t len,
                        const char *name, int tries) {
  for (int i=0; i<len; ++i) readRegister8(addr, reg+i, v[i], name, tries);
  return true;
}
bool writeRegister8(uint8_t addr, uint8_t reg, uint8_t v, const char *, int) {
  assert(addr == address);
  ++writes;
  if (reg == failedWrite) return false;
  regs[reg] = v;
  return true;
}
}
}
''' + section(path + ".hpp", "namespace waveshare_board", "} // namespace waveshare_board") +
        "}\n" + section(path + ".cpp", "namespace waveshare_board", "} // namespace waveshare_board") +
        r'''}
int main() {
  using namespace waveshare_board::imu;
  using namespace waveshare_board::i2c;
  assert(!begin() && prepareForSleep() == Standby::Missing && !writes);
  regs[0] = 5; regs[0x4d] = 0x80;
  for (address = 0x6a; address <= 0x6b; ++address) {
    assert(begin() && regs[8] == 3);
    regs[2] |= 0x20;
    auto start = now;
    assert(prepareForSleep() == Standby::Verified && now - start >= 20);
    assert(regs[8] == 0 && regs[2] == 0x61 && !status().configured);
    assert(begin() && regs[8] == 3 && regs[2] == 0x40);
    regs[0] = 0xff;
    int before = writes;
    assert(prepareForSleep() == Standby::Failed && writes == before);
    regs[0] = 5;
    failedWrite = 8;
    assert(prepareForSleep() == Standby::Failed && regs[2] == 0x40);
    failedWrite = 3;
    assert(!begin() && status().present);
    failedWrite = -1;
    mismatch = true;
    assert(prepareForSleep() == Standby::Failed);
    mismatch = false;
    assert(prepareForSleep() == Standby::Verified);
  }
}
''')

    def test_live_battery_availability_and_cache(self):
        axp = "lib/waveshare_board/axp2101"
        self.run_cpp(r'''
#include <cassert>
#include "power/sleep_audit_policy.hpp"
uint32_t now = 1;
uint32_t millis() { return now; }
namespace waveshare_board::axp2101 {
bool pmuAvailable = true;
bool begin() { return true; }
uint8_t regs[256] = {};
int failure = -1;
bool readRegister(uint8_t reg, uint8_t &v) {
  v = regs[reg];
  return failure != reg;
}
''' + section(axp + ".hpp", "struct PowerStatus", "struct PowerButtonEvents") +
        section(axp + ".cpp", "constexpr uint8_t AXP2101_STATUS1_REG", "constexpr uint8_t AXP2101_LDO") +
        section(axp + ".cpp", "bool readPowerStatus", "bool readBatteryPercentage") +
        "}\n" +
        "class Battery" + (ROOT / "lib/battery/battery.hpp").read_text().split("class Battery", 1)[1] +
        section("lib/battery/battery.cpp", "Battery::Battery()", "bool Battery::readBatteryPercent(") +
        r'''
int main() {
  using namespace waveshare_board::axp2101;
  Battery battery;
  uint8_t pct = 0;
  bool charging = false;
  regs[0] = 0x28; regs[0xa4] = 72;
  assert(!battery.readBatteryStatus(pct, charging));
  regs[0x18] = 8;
  now += 4999;
  assert(!battery.readBatteryStatus(pct, charging));
  ++now;
  assert(battery.readBatteryStatus(pct, charging) && pct == 72 && charging);
  for (int reg : {0, 1, 0x18, 0xa4}) {
    now += 5000;
    failure = reg;
    assert(!battery.readBatteryStatus(pct, charging) && !charging);
  }
  failure = -1;
  regs[0] = 0x20;
  assert(!readBatteryStatus(pct, charging));
  regs[0] = 8;
  regs[0xa4] = 0;
  now += 5000;
  assert(battery.readBatteryStatus(pct, charging) && !pct && !charging);
  regs[0] = 0x28; regs[1] = 4; regs[0xa4] = 100;
  assert(readBatteryStatus(pct, charging) && pct == 100 && !charging);
  regs[0xa4] = 101;
  assert(!readBatteryStatus(pct, charging));
}
''')

    def test_link_admission_and_disconnected_timer(self):
        ble_src = (ROOT / "lib/ble_navigation/ble_navigation.cpp").read_text()
        on_connect = section(
            "lib/ble_navigation/ble_navigation.cpp",
            "  void onConnect(NimBLEServer *stack, ble_gap_conn_desc *desc) override {",
            "  void onMTUChange(",
        )
        on_disconnect = section(
            "lib/ble_navigation/ble_navigation.cpp",
            "  void onDisconnect(NimBLEServer *, ble_gap_conn_desc *desc) override {",
            "\nstatic void recordSubscription(",
        )
        refresh_adv = section(
            "lib/ble_navigation/ble_navigation.cpp",
            "static void refreshLinkAdvertising() {",
            "\n// All GAP actions run on NimBLE's host task.",
        )
        # Verify production wiring of two-link admission, disconnect fencing, and
        # advertising suppression during shutdown.
        self.assertIn("reserveShutdownLinkSlot(maxLinks)", on_connect)
        self.assertIn("finishShutdownLinkAdmission(false)", on_connect)
        self.assertIn("finishShutdownLinkAdmission(true)", on_connect)
        self.assertLess(
            on_connect.index("stack->disconnect(desc->conn_handle);"),
            on_connect.index("finishShutdownLinkAdmission(false);"),
        )
        self.assertLess(
            on_connect.index("refreshLinkAdvertising();"),
            on_connect.index("finishShutdownLinkAdmission(true);"),
        )
        self.assertIn("beginShutdownLinkDisconnect()", on_disconnect)
        self.assertLess(
            on_disconnect.index("beginShutdownLinkDisconnect()"),
            on_disconnect.index("deviceOwnership.closeLink("),
        )
        self.assertLess(
            on_disconnect.index("refreshLinkAdvertising();"),
            on_disconnect.index("finishShutdownLinkDisconnect("),
        )
        self.assertIn("shutdownWritesClosed.load(", refresh_adv)
        self.assertIn("disconnected_shutdown_policy::Link::kMaxSlots ==", ble_src)

        self.run_cpp(r'''
#include <cassert>
#include <initializer_list>
#include "ble_navigation/disconnected_shutdown_policy.hpp"
using namespace disconnected_shutdown_policy;
int main() {
  // Single-link capacity: one slot, failed admission rolls back cleanly,
  // disconnect keeps slot busy through teardown.
  {
    Link single;
    assert(!single.beginDisconnect());
    assert(!single.reserve(0));
    assert(single.reserve(1));
    assert(!single.reserve(1));
    assert(!single.quiescent());
    assert(!single.commit(single.generation));
    single.finishAdmission(false);
    assert(single.quiescent() && single.connected == 0 && single.generation == 0);

    assert(single.reserve(1));
    single.finishAdmission(true);
    assert(single.quiescent() && single.connected == 1 && single.generation == 1);
    assert(!single.reserve(1));

    assert(single.beginDisconnect());
    assert(!single.quiescent() && !single.reserve(1));
    assert(!single.commit(single.generation));
    single.finishDisconnect(500);
    assert(single.quiescent() && single.connected == 0 && single.generation == 2 &&
           single.disconnectedMs == 500);
    assert(!single.commit(1));
    assert(single.commit(2));
    assert(!single.commit(2) && !single.reserve(1));
  }

  // Two-link capacity: both slots admit independently, failed second admission
  // preserves slot 1, third link rejected, one disconnect keeps other link active.
  {
    Link dual;
    assert(dual.reserve(2));
    dual.finishAdmission(true);
    assert(dual.connected == 1 && dual.generation == 1);

    // Failed second admission leaves slot 1 intact.
    assert(dual.reserve(2));
    assert(!dual.reserve(2)); // 1 connected + 1 accepting == 2
    assert(!dual.commit(dual.generation));
    dual.finishAdmission(false);
    assert(dual.connected == 1 && dual.generation == 1 && dual.quiescent());

    // Second slot admitted; third slot rejected.
    assert(dual.reserve(2));
    dual.finishAdmission(true);
    assert(dual.connected == 2 && dual.generation == 2);
    assert(!dual.reserve(2));
    assert(!dual.reserve(5)); // Clamped to kMaxSlots.

    // One link disconnects while the other link remains active.
    assert(dual.beginDisconnect());
    assert(!dual.reserve(2)); // Teardown keeps both slots accounted for.
    assert(!dual.commit(dual.generation));
    dual.finishDisconnect(1000);
    assert(dual.connected == 1 && dual.generation == 3 && dual.quiescent());
    // Capacity reduced to 1 (e.g. unclaimed/maintenance) rejects a second link.
    assert(!dual.reserve(1));
    // With two-link available, slot 2 can be admitted again.
    assert(dual.reserve(2));
    dual.finishAdmission(true);
    assert(dual.connected == 2 && dual.generation == 4);

    // Both links parked & idle: commit succeeds with fresh generation, rejects
    // new admissions, and still tracks disconnects during Stage::Drain.
    assert(!dual.commit(3));
    assert(dual.commit(4));
    assert(!dual.reserve(2));
    assert(dual.beginDisconnect());
    assert(!dual.quiescent());
    assert(dual.beginDisconnect());
    assert(!dual.beginDisconnect());
    dual.finishDisconnect(1100);
    assert(!dual.quiescent() && dual.connected == 1);
    dual.finishDisconnect(1200);
    assert(dual.quiescent() && dual.connected == 0);
  }

  // Combined activity-based timer + admission/commit serialization across wrap.
  for (uint32_t base : {0U, UINT32_MAX - 59900}) {
    Link live;
    Tracker timer;
    auto poll = [&](uint32_t ms, bool inUse = false, uint32_t timeout = 60,
                    bool claimed = true, MotionHold motion = {}) {
      const uint32_t observedGen = live.generation;
      auto next = timer;
      const auto res = next.update(base + ms, inUse, timeout, claimed, motion);
      const bool due = res.action == Action::ShutdownDue ||
                       res.action == Action::ShutdownRetry;
      if (due && !live.commit(observedGen)) return Action::None;
      timer = next;
      return res.action;
    };
    assert(poll(0) == Action::CountdownStarted);
    assert(poll(59750) == Action::None);
    // Routine connect/disconnect of a parked peer does NOT restart the timer.
    assert(live.reserve(2));
    live.finishAdmission(true);
    assert(poll(59950) == Action::None);
    // In-flight second-link admission defers deadline without resetting timer.
    assert(live.reserve(2));
    assert(poll(60000) == Action::None);
    live.finishAdmission(false);
    // Motion hold keeps board awake; "Never" (0) resets; unclaimed gets 600s grace.
    assert(poll(60001, false, 60, true, {true}) == Action::None);
    assert(poll(60002, false, 0) == Action::None);
    assert(poll(70000, false, 60, false) == Action::CountdownStarted);
    assert(poll(669999, false, 60, false) == Action::None);
    assert(live.reserve(2));
    assert(poll(670000, false, 60, false) == Action::None);
    live.finishAdmission(false);
    assert(poll(670001, false, 60, false) == Action::ShutdownDue);
    assert(!live.reserve(2) && live.connected == 1);
  }
}
''')

    def test_disconnected_timeout_persistence(self):
        self.run_cpp(r'''
#include <cassert>
#include <initializer_list>
#include "ble_navigation/disconnected_timeout_setting.hpp"
using namespace disconnected_timeout_setting;
struct Prefs {
  bool open = true, shortWrite = false, loseWrite = false;
  int opened = 0, closed = 0, writes = 0;
  uint32_t stored = UINT32_MAX;
  bool begin(const char *, bool) { if (open) ++opened; return open; }
  void end() { ++closed; }
  uint32_t getUInt(const char *, uint32_t fallback) {
    return stored == UINT32_MAX ? fallback : stored;
  }
  unsigned putUInt(const char *, uint32_t value) {
    ++writes;
    if (shortWrite) return 2;
    if (!loseWrite) stored = value;
    return 4;
  }
};
int main() {
  Prefs prefs;
  uint32_t ram = 300;
  for (int s : {INT32_MIN, -1, 1, 59, 61, 119, 301, 601, INT32_MAX})
    assert(apply(prefs, s, ram) == Result::Invalid && ram == 300 && !prefs.opened);
  assert(load(prefs) == 120);
  prefs.stored = 61;
  assert(load(prefs) == 120);
  prefs.stored = 300;
  prefs.open = false;
  assert(apply(prefs, 0, ram) == Result::Failed && ram == 300);
  prefs.open = true;
  prefs.shortWrite = true;
  assert(apply(prefs, 0, ram) == Result::Failed && ram == 300);
  prefs.shortWrite = false;
  prefs.loseWrite = true;
  assert(apply(prefs, 0, ram) == Result::Failed && ram == 300 && load(prefs) == 300);
  prefs.loseWrite = false;
  for (uint32_t s : {0, 60, 120, 300, 600}) {
    assert(apply(prefs, s, ram) == Result::Applied && load(prefs) == s && ram == s);
    const int writes = prefs.writes;
    assert(apply(prefs, s, ram) == Result::Applied && prefs.writes == writes);
  }
  assert(prefs.opened == prefs.closed);
}
''')

    def test_physical_boot_hold_excludes_release_and_synthetic_time(self):
        state = section("src/main.cpp", "static ownership_button_policy::FreshBootButtonGate",
                        "static ownership_button_policy::FreshPowerButtonGate")
        handler = section("src/main.cpp", "static bool processWaveshareBootButton()",
                          "static bool processWavesharePowerButton()")
        self.run_cpp(r'''
#include <cassert>
#include <initializer_list>
#include "ble_navigation/ownership_button_policy.hpp"
#define log_i(...) ((void)0)
constexpr int BOARD_BOOT_PIN = 0, LOW = 0;
uint32_t nowMs;
bool down, edge, remote, pairing;
int recoveries;
int digitalRead(int) { return !down; }
uint32_t millis() { return nowMs; }
bool takeWaveshareBootScreenCycle() { bool latched = edge; edge = false; return latched; }
void toggleNavigationScreen() {}
namespace board::startup { bool keepBootPairingGateArmed() { return false; } }
struct {
  bool bootPressRequested() { return remote; }
  bool takeBootPressRequest() { bool pending = remote; remote = false; return pending; }
} deviceDebugHttp;
struct {
  bool confirmOwnershipPairing() { return pairing; }
  bool hasOwnershipPairingCode() { return pairing; }
  bool forgetOwner() { ++recoveries; return true; }
} bleNavServer;
''' + state + handler + r'''
void sample(uint32_t ms, bool pressed, bool latched = false) {
  nowMs = ms; down = pressed; edge = latched; processWaveshareBootButton();
}
int main() {
  for (uint32_t start : {1U, UINT32_MAX - 5000}) {
    for (int duration : {7949, 7999, 8000}) {
      recoveries = 0;
      sample(start, true, true);
      sample(start + duration, true);
      sample(start + duration + 1, false);
      sample(start + 12000, false);
      assert(recoveries == (duration >= 8000));
    }
  }
  recoveries = 0;
  sample(0, true, true); sample(7940, true); sample(7950, false); sample(8000, false);
  sample(0, true, true); sample(15000, false); sample(15100, false);
  sample(0, true, true); sample(7990, true, true); sample(8100, true);
  sample(9000, false); sample(9100, false);
  remote = true;
  sample(0, false); sample(9900, true, true); sample(19900, true);
  sample(20000, false); sample(20100, false);
  pairing = true;
  sample(0, true, true); sample(8100, true); sample(8200, false); sample(8300, false);
  sample(0, true, true); sample(8100, true); sample(8105, false, true); sample(8160, false);
  assert(recoveries == 0);
  pairing = false;
  // Confirmed 8s physical hold survives both release-bounce sequences.
  for (uint32_t start : {0U, UINT32_MAX - 5000}) {
    recoveries = 0;
    sample(start, true, true);
    sample(start + 8000, true);
    sample(start + 8005, false, true);
    sample(start + 8050, false);
    assert(recoveries == 0);
    sample(start + 8060, false);
    assert(recoveries == 1);

    recoveries = 0;
    sample(start, true, true);
    sample(start + 8000, true);
    sample(start + 8005, false);
    sample(start + 8010, true, true);
    sample(start + 8012, true);
    sample(start + 8015, false);
    sample(start + 8060, false);
    assert(recoveries == 0);
    sample(start + 8070, false);
    assert(recoveries == 1);

    // Earned recovery latch must not leak into a subsequent short press.
    sample(start + 8100, true, true);
    sample(start + 8120, false);
    sample(start + 8180, false);
    assert(recoveries == 1);
  }
  // Unconfirmed hold must not earn recovery on release bounce or missed release.
  recoveries = 0;
  sample(0, true, true); sample(7999, true); sample(8005, false, true); sample(8060, false);
  sample(0, true, true); sample(7990, true); sample(7995, false);
  sample(8000, true, true); sample(8005, true); sample(8010, false); sample(8070, false);
  sample(0, true, true); sample(8000, true, true); sample(8010, false); sample(8070, false);
  assert(recoveries == 0);
}
''')

    def test_display_wake_pointer_and_pinch_share_release(self):
        path = "lib/panel/WAVESHARE_AMOLED_175.cpp"
        panel = (ROOT / path).read_text()
        self.assertEqual(panel.count("beginTouchAttempt(interruptPending,"), 2)
        self.assertEqual(panel.count("    confirmTouchRelease();"), 3)
        ft_sample = section(path, "  uint8_t points = data[0] & 0x0F;", "  uint16_t rawX =")
        state = section(path, "bool touchPressed = false;", "#if AUTOMATIC_LIGHT_SLEEP")
        gate = section(path, "waveshare_board::touch::TouchFrame getTouchFrameSnapshot()",
                       "#ifdef WAVESHARE_AMOLED_206")
        pinch = section("lib/gui/src/mainScr.cpp", "[[maybe_unused]] static map_pinch_zoom::Frame",
                        "static void processMapPinchZoom()")
        signal = section("src/main.cpp", "  // The IRQ can arrive after", "  if (!signals.initialized)")
        self.run_cpp(r'''
#include <cassert>
#include "waveshare_board/touch_sampling_policy.hpp"
#include "waveshare_board/cst9217_touch_frame.hpp"
#include "utils/src/mapPinchZoom.hpp"
#include "utils/src/touchInterruptGate.hpp"
namespace waveshare_board::touch { constexpr uint16_t MAX_X=465, MAX_Y=465; }
uint8_t touchCoordinateRotation() { return 0; }
using MultiTouchSuppressionPolicy = bool (*)();
bool hasUnattemptedTouchInterrupt();
''' + state + gate + pinch + r'''
namespace waveshare_board::touch {
constexpr uint32_t ACTIVE_FAILURE_GRACE_MS = 600, ACTIVE_READ_INTERVAL_MS = 25;
}
uint32_t lastValidTouchMs = 0, touchBackoffUntilMs = 0;
void setTouchPressed(bool pressed) { touchPressed = pressed; }
void ftSample(uint32_t now, uint8_t count) {
  uint8_t data[] = {count};
''' + ft_sample + r'''
  lastValidTouchMs = now;
  setTouchPressed(true);
}
int main() {
  using namespace map_pinch_zoom;
  setMultiTouchSuppressionPolicy([]{return true;});
  waveshare_board::touch::TouchFrame frame;
  frame.contacts[0] = {0,100,150,6};
  frame.contacts[1] = {1,200,150,6};
  // CST9217 pre-poll gets only an acknowledged release. No published
  // pointer frame was required, and the next gesture must be delivered.
  setDisplayTouchInactive(true);
  ++touchInterruptGeneration;
  beginTouchAttempt(true, false, 1);
  attemptedTouchInterruptGeneration = touchInterruptGeneration;
  confirmTouchRelease();
  // The next tap arrives after the release ACK but before the policy
  // completes the wake transition. Its IRQ must remain pending for LVGL.
  ++touchInterruptGeneration;
  setDisplayTouchInactive(false);
  assert(hasUnattemptedTouchInterrupt());
  beginTouchAttempt(true, false, 50);
  attemptedTouchInterruptGeneration = touchInterruptGeneration;
  frame.count = 1;
  publishTouchFrame(frame, 50);
  assert(!isPrimaryTouchSuppressed());
  publishTouchFrame({}, 100);

  // IRQ after the scheduler snapshot. LVGL resumes before any FT3168 read.
  setDisplayTouchInactive(true);
  ++touchInterruptGeneration;
  bool touchWake = false, observedTouchActivity = false;
  struct { bool touchPending = false; } signals;
  const bool touchPending = hasUnattemptedTouchInterrupt();
''' + signal + r'''
  assert(observedTouchActivity && meaningfulActivity);
  setDisplayTouchInactive(false);
  beginTouchAttempt(true, false, 105);
  attemptedTouchInterruptGeneration = touchInterruptGeneration;
  touchReadWindow.arm(105, 700);
  beginTouchAttempt(false, false, 355); // Failed first read, no release.
  ftSample(355, 1);
  assert(touchPressed && isPrimaryTouchSuppressed());
  ftSample(380, 0);  // An empty sample in a held FT3168 wake contact.
  assert(touchPressed && isPrimaryTouchSuppressed() && touchBackoffUntilMs == 405);
  ftSample(405, 1);
  assert(touchPressed && isPrimaryTouchSuppressed());
  ftSample(1004, 0);
  assert(touchPressed && isPrimaryTouchSuppressed());
  ftSample(1005, 0);
  assert(!touchPressed && !isPrimaryTouchSuppressed());
  ftSample(1030, 1);
  assert(touchPressed && !isPrimaryTouchSuppressed());
  setTouchPressed(false);

  // A late decoded contact while dimmed must not reach either reader.
  Controller pinch;
  setDisplayTouchInactive(true);
  frame.count = 2;
  publishTouchFrame(frame, 500);
  setDisplayTouchInactive(false);
  touchPressed = true;
  beginTouchAttempt(false, false, 2000);
  assert(isPrimaryTouchSuppressed());
  assert(pinch.update(pinchFrameFromTouch(getTouchFrameSnapshot()), 3).action == Action::None);
  touchPressed = false;
  confirmTouchRelease();
  publishTouchFrame({}, 2100);
  publishTouchFrame(frame, 2200);
  assert(isPrimaryTouchSuppressed()); // ordinary pinch still owns both fingers
  assert(pinch.update(pinchFrameFromTouch(getTouchFrameSnapshot()), 3).action == Action::Begin);
  publishTouchFrame({}, 2300);
  assert(!isPrimaryTouchSuppressed());

  // No frame at all. Idle retries must end even across millis rollover.
  setDisplayTouchInactive(true);
  beginTouchAttempt(true, false, UINT32_MAX - 200);
  touchReadWindow.arm(UINT32_MAX - 200, 700);
  setDisplayTouchInactive(false);
  beginTouchAttempt(false, false, 500);
  assert(!isPrimaryTouchSuppressed() && !touchReadWindow.active(500));
}
''')


if __name__ == "__main__":
    unittest.main()
