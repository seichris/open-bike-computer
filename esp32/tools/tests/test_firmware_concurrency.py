"""Execute runtime owner boundaries with controlled host scheduling/allocations."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = next(p for p in Path(__file__).resolve().parents
            if (p / "esp32/lib").is_dir()) / "esp32"


def source(path):
    return (ROOT / path).read_text()


def section(path, start, end):
    text = source(path)
    first = text.index(start)
    return text[first:text.index(end, first)]


MAP_READ_BUFFER = section("lib/maps/src/maps.cpp", "struct Maps::MapReadBuffer {",
                          "bool Maps::refreshBuildingPages(")


class FirmwareConcurrencyTests(unittest.TestCase):
    def run_cpp(self, fixture, *arguments, block=b"FMB\x01" + bytes(32), ascii_block=False):
        with tempfile.TemporaryDirectory(prefix="firmware-concurrency-") as directory:
            root = Path(directory)
            unit, binary = root / "test.cpp", root / "test"
            unit.write_text(fixture)
            subprocess.run([shutil.which("c++"), "-std=c++17", "-Wall", "-Wextra",
                            "-Werror", "-Wno-unused-variable",
                            "-Wno-unused-but-set-variable", "-fsanitize=undefined",
                            "-fno-sanitize-recover=all", "-I", str(ROOT / "lib"),
                            str(unit), "-o", str(binary)], check=True)
            # Real POSIX fixture, never an ESP32 mount or a device port.
            (root / "block.fmb").write_bytes(block)
            if arguments and arguments[0] in ("validation", "buffer", "cancel") and ascii_block:
                (root / "block.fmb").unlink()
                (root / "block.fmp").write_text("Polygons:0\nPolylines:0\n")
            result = subprocess.run([str(binary), str(root / "block"), *arguments],
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_transfer_snapshot_allocation_unwinds_server_and_tls_locks(self):
        http = section("lib/device_transfer/device_transfer_http.cpp",
                       "HttpTransferStatus HttpTransferServer::status() const",
                       "  std::string baseUrl;")
        self.run_cpp(r'''
#include "device_transfer/snapshot_lock.hpp"
#include <cassert>
#include <cstdint>
#include <cstdlib>
#include <new>
#include <string>
int fault=-1;
void *operator new(size_t bytes) {
  if(fault>=0 && fault--==0) throw std::bad_alloc();
  if(void *p=std::malloc(bytes)) return p;
  throw std::bad_alloc();
}
void operator delete(void *p) noexcept {std::free(p);}
#if defined(__cpp_sized_deallocation)
void operator delete(void *p,size_t) noexcept {std::free(p);}
#endif
using TransferFailureRecord=int;
using NetworkStartResult=int;
using NetworkOperationOwner=int;
using HttpTransferStatus=void;
struct HttpTransferServer {
  mutable int lock=0;
  void lockState() const {assert(!lock); lock=1;}
  void unlockState() const {assert(lock==1); lock=0;}
  void lockTlsIdentity() const {assert(!lock); lock=2;}
  void unlockTlsIdentity() const {assert(lock==2); lock=0;}
  int configured_=0, enabled_=0, startedAp_=0, startedStation_=0, port_=0,
      hotspotFallback_=0, transferGeneration_=0, errorSequence_=0, lastTransferFailure_=0,
      lastUsefulTrafficMs_=0, statusRevision_=0, minimumInternalFree_=0, minimumInternalLargest_=0,
      minimumDmaFree_=0, minimumDmaLargest_=0, minimumPsramFree_=0, minimumPsramLargest_=0,
      workerStackHighWaterBytes_=0, networkStart_=0, requestInProgress_=0, currentRequestAuthorized_=0;
  NetworkOperationOwner *networkOperationOwner_=nullptr;
  std::string mode_=std::string(80,'x'), apSsid_=mode_, apPassphrase_=mode_, networkTransport_=mode_,
      networkSsid_=mode_, hotspotFallbackReason_=mode_, sessionToken_=mode_, lastErrorCode_=mode_,
      lastErrorMessage_=mode_, resourcePhase_=mode_;
  struct Identity {
    std::string certificateSha256=std::string(80,'y');
    uint32_t version=1;
    const Identity &active() const {return *this;}
    const Identity &pending() const {return *this;}
  } tlsIdentityStore_;
  void status() const;
};
''' + http + r'''
}
int main() {
  HttpTransferServer s;
  for(int i=0;i<12;++i) {
    fault=i;
    try { s.status(); assert(false); } catch(const std::bad_alloc&) {}
    assert(!s.lock);
    s.status();
    assert(!s.lock);
  }
}
''')

    def test_ble_boot_requires_riding_mailboxes_before_confirmation(self):
        ble = "lib/ble_navigation/ble_navigation.cpp"
        prefix = section(ble, "void BLENavigationServer::init(",
                         '  Serial.println("BLE: Initializing NimBLE server...')
        gate = section("src/main.cpp", '  bleNavServer.init("Bicino");',
                       "  boot_diagnostics::completeStage(boot_diagnostics::Stage::Ble)")
        self.assertLess(source("src/main.cpp").index(gate),
                        source("src/main.cpp").index("firmwareUpdateHttp.markRunningAppValid()"))
        self.run_cpp(r'''
#include <new>
#include <atomic>
#include <cassert>
#include <cstdlib>
#include <cstring>
#include "ble_navigation/ble_link_snapshot.hpp"
#include "ble_navigation/ride_delivery_protocol.hpp"
#include "ble_navigation/gps_input_freshness.hpp"
using ble_link_snapshot::Recipient;
using StaticSemaphore_t=int;
using SemaphoreHandle_t=int*;
int screenConfigurationMutexStorage=0, mapRenderSettings=0;
int *screenConfigurationMutex=nullptr;
bool psram=false, mutexReady=false, serverReady=false;
namespace firmware_maintenance {bool maintenance=false; bool active(){return maintenance;}}
void loadSettingsFromNVS() {}
namespace screen_configuration {bool initialize(int){return true;}}
constexpr int MALLOC_CAP_SPIRAM=1, MALLOC_CAP_8BIT=2, portMAX_DELAY=-1;
void *heap_caps_malloc(size_t n,int) {return psram ? malloc(n) : nullptr;}
struct { void println(const char*) {} void printf(const char*,...) {} } Serial;
''' + section(ble, "enum class PendingMapInputType", "static void noteRideDeliveryMember") + r'''
int *xSemaphoreCreateMutexStatic(int *p) {
  return p==&pendingMapInputMutexStorage && !mutexReady ? nullptr : p;
}
void xSemaphoreGive(int*) {}
bool takeTrackedMutex(int *p,int,const char*) {return p!=nullptr;}
struct DeliveryCallbackScope {
  void beginMailbox(){} void allocated(){} void locked(){} void released(){}
};
namespace power_metrics {enum class BlePacketClass{Gps}; void noteBlePacket(BlePacketClass){}}
namespace ui_scheduler {enum class WakeReason{Ble}; void notify(WakeReason){}}
uint32_t millis(){return 10;}
std::atomic<unsigned> ridePayloadGeneration{1};
bool pendingRouteDeliveryMatchesCurrentLease(const PendingRouteRideDelivery&){return false;}
void noteRideDeliveryMember(ride_delivery_protocol::CommandMember,ride_delivery_protocol::Result,unsigned){}
struct BLENavigationServer {
  bool initialized=false;
  void init(const char*);
  bool ready() const {return initialized;}
} bleNavServer;
''' + section(ble, "static bool queueMapInput(", "#if defined(WAVESHARE_AMOLED_175)") +
            prefix + r'''
  (void)deviceName;
  initialized=serverReady;
} catch (...) {assert(false);}
bool bleStartupAborted=false;
int rejected=0, restarted=0, confirmed=0;
struct {void rejectRunningApp(){++rejected;}} firmwareUpdateHttp;
struct {void deviceStartupAbortRestart(){++restarted;}} power;
void setup() {
  bleStartupAborted=false;
''' + gate + r'''
  ++confirmed;
}
int main() {
  using Type=PendingMapInputType;
  uint8_t data[8]={42};
  firmware_maintenance::maintenance=serverReady=true;
  bleNavServer.init("test");
  assert(bleNavServer.ready() && !pendingMapInputMutex && !pendingSettingInputs);
  firmware_maintenance::maintenance=bleNavServer.initialized=false;
  setup();
  assert(!pendingSettingInputs && !confirmed && bleStartupAborted);
  psram=true;
  setup();
  assert(!pendingMapInputMutex && !confirmed && bleStartupAborted && !queueMapInput({},Type::Gps,data,8,"native"));
  mutexReady=true; serverReady=false;
  setup();
  assert(!confirmed && bleStartupAborted && rejected==3 && restarted==3);
  serverReady=true;
  setup();
  assert(confirmed==1 && !bleStartupAborted && bleNavServer.ready());
  for (auto type:{Type::Gps, Type::Setting, Type::Route})
    assert(queueMapInput({},type,data,8,"native"));
  assert(pendingMapInputCount==3 && pendingSettingInputs[42].pending);
  free(pendingGpsInput.data); free(pendingRouteInput.data);
  free(pendingSettingInputs[42].data); free(pendingSettingInputs);
}
''')

    def test_ble_init_abort_drains_and_defers_without_ordinary_loop_work(self):
        gate = section("src/main.cpp", '  bleNavServer.init("Bicino");',
                       "  boot_diagnostics::completeStage(boot_diagnostics::Stage::Ble)")
        loop_guard = section("src/main.cpp", "void loop() {",
                             "  uint32_t now = millis();")
        power_src = source("lib/power/power.cpp")
        power_shutdown = power_src[power_src.index("void Power::deviceShutdown() {"):]
        self.run_cpp(r'''
#include <cassert>
#include <cstdint>
#include "power/power.hpp"
struct Restarted {};
struct { void println(const char*) {} void printf(const char*, ...) {} } Serial;
uint32_t nowMs = 100U;
uint32_t lastDelayMs = 0U;
uint32_t millis() { return nowMs; }
void delay(uint32_t ms) { lastDelayMs = ms; nowMs += ms; }
int usbRecoveryPolls = 0, watchdogHeartbeats = 0, ordinaryLoopRuns = 0;
int rejected = 0, confirmed = 0, espRestarts = 0;
int powerOffCalls = 0, deepSleepCalls = 0;
int recorderSealedCalls = 0;
bool recorderSealedOk = false;
int diagnosticsPolls = 0, diagnosticsPollsRemaining = 0;
int deferredNotes = 0;
uint8_t deferredStage = 0;
namespace usb_recovery_status { void process() { ++usbRecoveryPolls; } }
namespace runtime_watchdog_diagnostics {
enum class Role { Ui };
void heartbeat(Role) { ++watchdogHeartbeats; }
}
namespace boot_diagnostics {
bool safeMode = false;
bool safeModeActive() { return safeMode; }
}
namespace board::startup {
bool processFirmwareMaintenance() { return false; }
}
namespace ride_diagnostics {
bool pollShutdownQuiescence() {
  ++diagnosticsPolls;
  if (diagnosticsPollsRemaining < 0) return false;
  if (diagnosticsPollsRemaining > 0) {
    --diagnosticsPollsRemaining;
    return false;
  }
  return true;
}
void noteShutdownDeferred(uint8_t stage) {
  deferredStage = stage;
  ++deferredNotes;
}
}
namespace sleep_audit {
void recorderSealed(bool sealed) {
  recorderSealedOk = sealed;
  ++recorderSealedCalls;
}
}
struct {
  void restart() {
    ++espRestarts;
    throw Restarted{};
  }
} ESP;
void Power::powerOffPeripherals() { ++powerOffCalls; }
void Power::powerDeepSleep() { ++deepSleepCalls; }
''' + power_shutdown + r'''
static bool shutdownDeferredNoticeShown = false;
static bool bleStartupAborted = false;
bool bleReady = false;
struct {
  bool initialized = false;
  void init(const char*) { initialized = bleReady; }
  bool ready() const { return initialized; }
} bleNavServer;
struct {
  void rejectRunningApp() { ++rejected; }
} firmwareUpdateHttp;
static Power *activePower = nullptr;
#define power (*activePower)
void setup() {
''' + gate + r'''
  ++confirmed;
}
''' + loop_guard + r'''
  ++ordinaryLoopRuns;
}
#undef power
int beginCalls = 0, drainCalls = 0, rendererCalls = 0, storageCalls = 0;
int drainPollsRemaining = 0, rendererPollsRemaining = 0, storagePollsRemaining = 0;
int noticeCalls = 0;
uint8_t noticeStage = 0;
bool acceptedWork = false;
bool beginShutdownCb() { ++beginCalls; return true; }
bool drainShutdownCb() {
  ++drainCalls;
  if (drainPollsRemaining < 0) return false;
  if (drainPollsRemaining > 0) {
    --drainPollsRemaining;
    return false;
  }
  return true;
}
bool rendererShutdownCb() {
  ++rendererCalls;
  if (rendererPollsRemaining < 0) return false;
  if (rendererPollsRemaining > 0) {
    --rendererPollsRemaining;
    return false;
  }
  return true;
}
bool acceptedWorkCb() { return acceptedWork; }
bool storageShutdownCb() {
  ++storageCalls;
  if (storagePollsRemaining < 0) return false;
  if (storagePollsRemaining > 0) {
    --storagePollsRemaining;
    return false;
  }
  return true;
}
uint64_t progressCb() { return 0; }
void deferredNoticeCb(uint8_t stage) {
  noticeStage = stage;
  ++noticeCalls;
  shutdownDeferredNoticeShown = true;
}
void resetState(Power &instance) {
  activePower = &instance;
  instance.configureShutdown(beginShutdownCb, drainShutdownCb,
                             rendererShutdownCb, acceptedWorkCb,
                             storageShutdownCb, progressCb);
  instance.setShutdownDeferredCallback(deferredNoticeCb);
  nowMs = 100U;
  lastDelayMs = 0U;
  usbRecoveryPolls = watchdogHeartbeats = ordinaryLoopRuns = 0;
  rejected = confirmed = espRestarts = 0;
  powerOffCalls = deepSleepCalls = recorderSealedCalls = 0;
  recorderSealedOk = false;
  diagnosticsPolls = diagnosticsPollsRemaining = 0;
  deferredNotes = 0;
  deferredStage = 0;
  shutdownDeferredNoticeShown = false;
  bleStartupAborted = false;
  bleReady = false;
  bleNavServer.initialized = false;
  boot_diagnostics::safeMode = false;
  beginCalls = drainCalls = rendererCalls = storageCalls = 0;
  drainPollsRemaining = rendererPollsRemaining = storagePollsRemaining = 0;
  noticeCalls = 0;
  noticeStage = 0;
  acceptedWork = false;
}
int main() {
  // 1. Failed BLE init on an already-validated image with delayed drain/stages:
  //    services essential shutdown polling, prevents ordinary loop work, and
  //    restarts only after drain, renderer, diagnostics, and storage quiesce.
  {
    Power instance;
    resetState(instance);
    drainPollsRemaining = 3;
    rendererPollsRemaining = 2;
    diagnosticsPollsRemaining = 2;
    storagePollsRemaining = 2;
    setup();
    assert(!bleNavServer.ready() && bleStartupAborted && rejected == 1 &&
           confirmed == 0 && instance.shutdownPending());
    bool restarted = false;
    for (int i = 0; i < 30; ++i) {
      try {
        loop();
      } catch (const Restarted&) {
        restarted = true;
        break;
      }
      assert(ordinaryLoopRuns == 0 && lastDelayMs == 5U);
    }
    assert(restarted && espRestarts == 1 && powerOffCalls == 0 && deepSleepCalls == 0);
    assert(beginCalls == 1 && drainCalls == 4 && rendererCalls == 3 &&
           diagnosticsPolls == 3 && storageCalls == 3);
    assert(recorderSealedCalls == 1 && recorderSealedOk);
    assert(noticeCalls == 0 && !shutdownDeferredNoticeShown && deferredNotes == 0);
    assert(ordinaryLoopRuns == 0 && usbRecoveryPolls == 13 &&
           watchdogHeartbeats == 13 && nowMs < 5000U);
  }
  // 2. Failed BLE init with permanently stalled drain (no ACK ever):
  //    bounds drain via shutdown_barrier, never bypasses storage safety or
  //    forces ESP.restart(), shows deferred notice once, keeps servicing drain
  //    polling, and never falls through to ordinary loop work.
  {
    Power instance;
    resetState(instance);
    drainPollsRemaining = -1;
    setup();
    assert(bleStartupAborted && rejected == 1 && confirmed == 0 &&
           instance.shutdownPending());
    for (int i = 0; i < 1020; ++i) {
      loop();
      assert(ordinaryLoopRuns == 0 && espRestarts == 0);
    }
    assert(beginCalls == 1 && drainCalls == 1020);
    assert(rendererCalls == 0 && diagnosticsPolls == 0 && storageCalls == 0);
    assert(recorderSealedCalls == 0 && powerOffCalls == 0 && deepSleepCalls == 0);
    assert(deferredNotes == 1 &&
           deferredStage == static_cast<uint8_t>(shutdown_barrier::Stage::Drain));
    assert(noticeCalls == 1 &&
           noticeStage == static_cast<uint8_t>(shutdown_barrier::Stage::Drain));
    assert(shutdownDeferredNoticeShown && lastDelayMs == 50U);
    assert(usbRecoveryPolls == 1020 && watchdogHeartbeats == 1020);
  }
  // 3. Failed BLE init with temporarily stalled drain followed by a late ACK:
  //    defers at the drain deadline, waits for active work to clear, then
  //    resumes Renderer -> Diagnostics -> Storage and restarts only once every
  //    shutdown stage acknowledges, without running ordinary loop work.
  {
    Power instance;
    resetState(instance);
    drainPollsRemaining = -1;
    rendererPollsRemaining = 1;
    diagnosticsPollsRemaining = 1;
    storagePollsRemaining = 1;
    setup();
    assert(bleStartupAborted && rejected == 1 && confirmed == 0 &&
           instance.shutdownPending());
    for (int i = 0; i < 1005; ++i) {
      loop();
      assert(ordinaryLoopRuns == 0 && espRestarts == 0);
    }
    assert(deferredNotes == 1 && noticeCalls == 1 && shutdownDeferredNoticeShown);
    assert(drainCalls == 1005 && rendererCalls == 0 &&
           diagnosticsPolls == 0 && storageCalls == 0);
    acceptedWork = true;
    drainPollsRemaining = 0;
    loop();
    assert(drainCalls == 1006 && rendererCalls == 0 && storageCalls == 0 &&
           espRestarts == 0 && ordinaryLoopRuns == 0);
    acceptedWork = false;
    loop();
    assert(drainCalls == 1007 && rendererCalls == 0 && diagnosticsPolls == 0 &&
           storageCalls == 0 && espRestarts == 0 && ordinaryLoopRuns == 0);
    bool restarted = false;
    for (int i = 0; i < 10; ++i) {
      try {
        loop();
      } catch (const Restarted&) {
        restarted = true;
        break;
      }
      assert(ordinaryLoopRuns == 0 && espRestarts == 0);
    }
    assert(restarted && espRestarts == 1 && powerOffCalls == 0 && deepSleepCalls == 0);
    assert(drainCalls == 1007 && rendererCalls == 2 &&
           diagnosticsPolls == 2 && storageCalls == 2);
    assert(recorderSealedCalls == 1 && recorderSealedOk && ordinaryLoopRuns == 0);
    assert(deferredNotes == 1 && noticeCalls == 1);
  }
  // 4. Normal boot runtime shutdown still services ordinary loop mailboxes
  //    during Drain, pauses them once Drain completes, and keeps a runtime
  //    Drain deferral terminal even after a late drain ACK.
  {
    Power instance;
    resetState(instance);
    bleReady = true;
    drainPollsRemaining = -1;
    setup();
    assert(bleNavServer.ready() && !bleStartupAborted && confirmed == 1 &&
           !instance.shutdownPending());
    instance.deviceRestart();
    loop();
    assert(ordinaryLoopRuns == 1 && drainCalls == 1);
    nowMs = 5100U;
    loop();
    assert(ordinaryLoopRuns == 2 && drainCalls == 2 &&
           deferredNotes == 1 && noticeCalls == 1);
    drainPollsRemaining = 0;
    for (int i = 0; i < 5; ++i) {
      loop();
    }
    assert(drainCalls == 7 && rendererCalls == 0 &&
           diagnosticsPolls == 0 && storageCalls == 0);
    assert(espRestarts == 0 && recorderSealedCalls == 0 &&
           deferredNotes == 1 && noticeCalls == 1 && ordinaryLoopRuns == 7);
  }
  {
    Power instance;
    resetState(instance);
    bleReady = true;
    drainPollsRemaining = 1;
    setup();
    instance.deviceRestart();
    loop();
    assert(ordinaryLoopRuns == 1 && drainCalls == 1);
    loop();
    assert(ordinaryLoopRuns == 1 && drainCalls == 2 && lastDelayMs == 5U);
    bool restarted = false;
    for (int i = 0; i < 10; ++i) {
      try {
        loop();
      } catch (const Restarted&) {
        restarted = true;
        break;
      }
      assert(ordinaryLoopRuns == 1);
    }
    assert(restarted && espRestarts == 1 && rendererCalls == 1 &&
           diagnosticsPolls == 1 && storageCalls == 1);
  }
}
''')

    def test_wait_report_survives_worker_retirement_and_label_reuse(self):
        http = "lib/device_transfer/device_transfer_http"
        self.run_cpp(r'''
#include <cassert>
#include <cstdint>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <string>
using portMUX_TYPE=int;
constexpr int portMUX_INITIALIZER_UNLOCKED=0, configMAX_TASK_NAME_LEN=16;
constexpr int pdTRUE=1, portMAX_DELAY=-1;
int depth=0;
void portENTER_CRITICAL(int*) {assert(++depth==1);}
void portEXIT_CRITICAL(int*) {assert(--depth==0);}
uint32_t now=1;
uint32_t millis() {return now;}
bool locked=false;
char name[16]="worker";
const char *pcTaskGetName(void *task) {assert(!task); return name;}
namespace ride_diagnostics {
enum class Level {Warning,Info};
std::string records;
void record(Level,const char*,const char*,const char *fields) {
  assert(!locked && depth==0);
  records+=fields;
}
}
struct HttpTransferServer {
  void *stateMutex_=this;
  void lockState() const;
  void unlockState(bool report=true) const;
''' + section(http+".hpp", "  struct StateOwner", "  std::string lastErrorCode_;") + r'''
} server;
int xSemaphoreTake(void*,int wait) {
  if(locked && !wait) return 0;
  if(locked) {
    now+=150;
    std::strcpy(name,"worker");
    server.unlockState(false);
    assert(ride_diagnostics::records.empty());
    std::strcpy(name,"loop");
  }
  locked=true;
  return pdTRUE;
}
void xSemaphoreGive(void*) {assert(locked && !depth); locked=false;}
''' + section(http+".cpp", "static constexpr uint32_t kStateLockReportMs",
              "void HttpTransferServer::lockTlsIdentity") + r'''
int main() {
  server.lockState();
  std::strcpy(name,"loop");
  server.lockState();
  server.unlockState();
  const auto saved=ride_diagnostics::records;
  assert(saved.find("worker")!=std::string::npos && saved.find("loop")!=std::string::npos);
  recordStateLock(false, 150, "other", nullptr);
  assert(ride_diagnostics::records==saved);
  recordStateLock(true, 150, "other", nullptr);
  assert(ride_diagnostics::records!=saved);
}
''')

    def test_bus_close_is_exclusive_and_terminal(self):
        bus = "lib/waveshare_board/i2c_bus.cpp"
        self.run_cpp(r'''
#include <cassert>
#include <cstdint>
#include "power/shutdown_barrier_policy.hpp"
bool busy=true, busConfigured=true, busClosed=false, succeed=false;
int takes=0, ends=0;
int *busMutex=&takes;
constexpr int pdTRUE=1, TRANSACTION_TIMEOUT_MS=150;
void ensureMutex() {}
int pdMS_TO_TICKS(int ms) { return ms; }
int xSemaphoreTake(int*,int) { if(busy) return 0; ++takes; return 1; }
void xSemaphoreGive(int*) { --takes; }
namespace power_management {
enum class LockDomain { I2c };
struct ScopedLock { explicit ScopedLock(LockDomain) {} };
}
struct { bool end() { assert(takes==1 && busClosed); ++ends; return succeed; } } Wire;
''' + section(bus, "class BusLock", "void logFailure") +
            section(bus, "bool closeForShutdown()", "void configureBus") + r'''
int main() {
  assert(!closeForShutdown() && !ends && !busClosed);
  busy=false;
  shutdown_barrier::Barrier b;
  b.request(0);
  for(int i=1;i<=4;++i) b.poll(i,true,true,true,true,false);
  assert(b.permit());
  if (!closeForShutdown()) b.failBusRelease();
  assert(!b.permit() && b.failedStage()==shutdown_barrier::Stage::Bus);
  assert(!BusLock().ok());
  assert(!closeForShutdown() && ends==1 && !busConfigured && !takes);
  busClosed=false; succeed=true;
  assert(closeForShutdown() && ends==2);
  assert(!BusLock().ok());
}
''')

    def test_gnss_lifetime_and_delayed_handoff(self):
        receiver = section("lib/position_source/gnss_receiver.cpp",
                           "namespace position_source::gnss_receiver {",
                           "#else  // No receiver")
        arbiter = source("lib/position_source/position_source.cpp")
        arbiter = arbiter[arbiter.index("namespace position_source {"):]
        self.run_cpp(source("tools/tests/gnss_runtime_harness.cpp").replace(
            "// RECEIVER", receiver + arbiter))

    def test_settings_drain_is_bounded_and_fair_under_refill(self):
        drain = section("lib/ble_navigation/ble_navigation.cpp",
                        "static void processPendingMapInputs()", "// ============================================================================")
        self.run_cpp(r'''
#include <array>
#include <atomic>
#include <cassert>
#include <cstdint>
#include <cstdlib>
#include <cstdio>
#include <vector>
constexpr int pdTRUE=1, portMAX_DELAY=-1;
void *pendingMapInputMutex=reinterpret_cast<void *>(1);
int xSemaphoreTake(void *, int) { return pdTRUE; }
void xSemaphoreGive(void *) {}
uint32_t millis() { return 100; }
namespace ui_scheduler { enum class WakeReason { Ble }; unsigned wakes=0;
void notify(WakeReason) { ++wakes; } }
#include "ble_navigation/ble_link_snapshot.hpp"
ble_link_snapshot::Registry links;
ble_link_snapshot::Link lookupLink(ble_link_snapshot::Key k) { return links.find(k); }
enum class PendingMapInputType { Route, Gps, Setting };
struct PendingMapInput {
  bool pending=false, fallback=false;
  uint8_t *data=nullptr;
  unsigned length=0, payloadGeneration=1, gpsArrivals=0;
  PendingMapInputType type=PendingMapInputType::Route;
  ble_link_snapshot::Recipient source = links.current().recipient();
};
struct PendingRouteRideDelivery {
  bool pending=false;
  unsigned leaseGeneration=0, result=0;
  unsigned member() const { return 0; }
};
constexpr size_t MAP_SETTING_SLOT_COUNT=256, MAP_SETTING_MASK_BYTES=32;
std::array<PendingMapInput, MAP_SETTING_SLOT_COUNT> slots;
auto *pendingSettingInputs=slots.data();
uint8_t pendingSettingMask[MAP_SETTING_MASK_BYTES]{};
PendingMapInput pendingRouteInput, pendingGpsInput;
PendingRouteRideDelivery pendingRouteRideDelivery;
std::atomic<unsigned> pendingMapInputCount{0}, ridePayloadGeneration{1};
bool deviceOwnershipReady=false;
void *deviceOwnershipMutex=nullptr;
struct { unsigned rideLeaseGeneration(unsigned) { return 0; } } deviceOwnership;
namespace ride_delivery_protocol { bool leaseMatches(unsigned a,unsigned b) { return a==b; } }
void noteRideDeliveryMember(unsigned,unsigned,unsigned) {}
unsigned routeCalls=0, gpsCalls=0;
void handleRouteGeometryPayload(const uint8_t *,size_t,const char *) { ++routeCalls; }
void handleGpsPayload(const uint8_t *,size_t,const char *,unsigned,unsigned,const ble_link_snapshot::Recipient &) { ++gpsCalls; }
std::vector<unsigned> applied;
bool refill=true,refillScreens=false;
void enqueue(unsigned id, bool fallback=false) {
  auto &slot=slots[id];
  if (!slot.pending) ++pendingMapInputCount;
  free(slot.data);
  slot={true,fallback,static_cast<uint8_t *>(malloc(5)),5,1,0,PendingMapInputType::Setting};
  slot.data[0]=id;
  pendingSettingMask[id/8] |= uint8_t(1U << (id%8));
}
void handleMapSettingPayload(const uint8_t *data,size_t,const char *) {
  applied.push_back(data[0]);
  if (applied.size()>32) { std::fputs("settings drain did not yield\n",stderr); std::exit(42); }
  if (refill) enqueue(1); // Producer replenishes the lowest ID during application.
  if (refillScreens && data[0]==13) { enqueue(13); enqueue(14); }
}
''' + drain + r'''
int main() {
  const auto handle = links.admit(1, 0, 101, true);
  assert(links.setSession(handle, ble_link_snapshot::Role::Owner, 456, 1));
  pendingRouteInput.source = pendingGpsInput.source = links.current().recipient();
  enqueue(1); enqueue(250,true);
  pendingRouteInput.pending=true; pendingGpsInput.pending=true;
  pendingGpsInput.type=PendingMapInputType::Gps;
  pendingMapInputCount+=2;
  processPendingMapInputs();
  assert(applied.size()<=4 && routeCalls==1 && gpsCalls==1);
  assert(ui_scheduler::wakes>0 && pendingMapInputCount>0);
  for (unsigned tick=0; tick<4; ++tick) processPendingMapInputs();
  bool highSeen=false;
  for (auto id:applied) highSeen |= id==250;
  assert(highSeen); // A busy low slot cannot starve an older higher slot.
  refill=false;
  for (unsigned tick=0; tick<256 && pendingMapInputCount; ++tick) processPendingMapInputs();
  assert(pendingMapInputCount==0);
  // All IDs remain independently retained, including native/fallback origins.
  applied.clear();
  for (unsigned id=0; id<256; ++id) enqueue(id,id%2);
  for (unsigned tick=0; tick<256 && pendingMapInputCount; ++tick) {
    applied.clear(); processPendingMapInputs(); assert(applied.size()<=4);
  }
  // A mask-only write leaves the cursor on the default ID. At the next
  // sync, the default may be valid only in the newly enabled screen mask.
  enqueue(13);
  processPendingMapInputs();
  applied.clear();
  enqueue(13); enqueue(14,true);
  processPendingMapInputs();
  assert((applied==std::vector<unsigned>{13,14}));
  assert(pendingMapInputCount==0);
  // A busy screen mask cannot starve the paired default or unrelated IDs.
  enqueue(13);
  processPendingMapInputs();
  applied.clear();
  refillScreens=true;
  enqueue(13); enqueue(14); enqueue(250);
  processPendingMapInputs();
  assert(applied.size()>=3 && applied.size()<=4);
  assert(applied[0]==13 && applied[1]==14 && applied[2]==250);
  refillScreens=false;
  processPendingMapInputs();
  assert(pendingMapInputCount==0);
  // A replacement session on the same physical link cannot inherit settings.
  applied.clear();
  enqueue(42);
  assert(links.setSession(handle, ble_link_snapshot::Role::Owner, 457, 2));
  processPendingMapInputs();
  assert(applied.empty());
  assert(pendingMapInputCount==0);
}
''')

    def test_flash_http_stack_is_internal_and_sd_only_renderer_uses_psram(self):
        http = section("lib/device_transfer/device_transfer_http.cpp",
                       "    const bool workerStackInPsram =", "    // Publish the worker handle")
        http_create = section("lib/device_transfer/device_transfer_http.cpp",
                              "    const BaseType_t created = xTaskCreateWithCaps(",
                              "    if (created == pdPASS)")
        renderer = section("lib/maps/src/maps.cpp", "  // Rasterization needs a deliberately large stack",
                           "  if (created != pdPASS)")
        self.run_cpp(r'''
#include <cassert>
#include <cstdint>
#include <string>
using UBaseType_t=unsigned;
using BaseType_t=int;
using TaskHandle_t=void *;
constexpr unsigned MALLOC_CAP_SPIRAM=1, MALLOC_CAP_INTERNAL=2, MALLOC_CAP_8BIT=4;
constexpr unsigned kPsramHttpWorkerStackBytes=16384, kTransferHttpWorkerStackBytes=16384;
constexpr unsigned MAP_RENDER_WORKER_STACK_BYTES=24576, tskIDLE_PRIORITY=0;
unsigned lastCaps=0;
bool admission=true;
struct { bool sd=false, ffat=false;
  bool getSdLoaded() const { return sd; }
  bool hasInternalFallbackMounted() const { return ffat; }
} storage;
int xTaskCreateWithCaps(void (*)(void *),const char *,unsigned,void *,unsigned,void **,unsigned caps) {
  lastCaps=caps; return admission ? 1:0;
}
int xTaskCreatePinnedToCoreWithCaps(void (*)(void *),const char *,unsigned,void *,unsigned,void **,int,unsigned caps) {
  lastCaps=caps; return admission ? 1:0;
}
struct Owner {
  TaskHandle_t renderWorkerTaskHandle=nullptr;
  static void renderWorkerTaskThunk(void *) {}
  static void workerTaskThunk(void *) {}
  int http(const std::string &requestedMode) {
    TaskHandle_t worker=nullptr;
''' + http + http_create + r'''
    return created;
  }
  int render() {
''' + renderer + r'''
    return created;
  }
};
void flashRead() { assert((lastCaps & MALLOC_CAP_INTERNAL)!=0); }
int main() {
  Owner owner;
  for (bool ffat:{true,false}) {
    storage.ffat=ffat; storage.sd=!ffat;
    for (const char *mode:{"diagnostics","debug","map","firmware"}) {
      assert(owner.http(mode)==1);
      if (ffat) flashRead(); else assert(lastCaps & MALLOC_CAP_SPIRAM);
    }
    assert(owner.render()==1);
    assert(lastCaps & MALLOC_CAP_SPIRAM); // Map entry guards forbid FFat reads.
  }
  storage.sd=false; storage.ffat=false; owner.render();
  assert(lastCaps & MALLOC_CAP_SPIRAM);
  storage.ffat=true; admission=false;
  assert(owner.http("diagnostics")==0 && owner.render()==0);
}
''')

    def test_live_storage_backend_is_not_unmounted_on_retry(self):
        method = section("lib/storage/storage.cpp", "bool Storage::ensureSdMounted(",
                         "\nbool Storage::hasInternalFallbackMounted() const")
        method = method.replace("::stat(", "fakeStat(")
        self.run_cpp(r'''
#include "storage/storage_mount_policy.hpp"
#include "storage/storage_stream_admission.hpp"
#include <atomic>
#include <cassert>
#include <initializer_list>
#include <sys/stat.h>
#define WAVESHARE_AMOLED_175 1
using SemaphoreHandle_t=void *;
constexpr int ESP_OK=0, pdTRUE=1, portMAX_DELAY=-1, CARD_NONE=0;
SemaphoreHandle_t xSemaphoreCreateMutex() { return reinterpret_cast<void *>(1); }
int xSemaphoreTake(SemaphoreHandle_t,int) { return pdTRUE; }
void xSemaphoreGive(SemaphoreHandle_t) {}
void delay(unsigned) {}
namespace power_management { enum class LockDomain { Storage }; struct ScopedLock { explicit ScopedLock(LockDomain) {} }; }
enum class StorageBackend { Unavailable, NativeSdmmc, InternalFFat };
unsigned unmounts=0, mounts=0;
bool rootHealthy=false;
int fakeStat(const char *,struct stat *result) {
  result->st_mode=S_IFDIR;
  return rootHealthy ? 0:-1;
}
struct { void end() { ++unmounts; } } FFat;
void endRemovableStorage(StorageBackend) { ++unmounts; }
int removableCardType(StorageBackend) { return 1; }
struct File { explicit operator bool() const { return rootHealthy; } void close() {} };
File openRemovableRoot(StorageBackend) { return {}; }
class Storage {
public:
  storage_shutdown::StreamAdmission streamAdmission_;
  std::atomic<bool> shutdownAdmissionClosed_{false}, isSdLoaded{false}, internalFallbackMounted{false};
  std::atomic<StorageBackend> mountedBackend{StorageBackend::Unavailable};
  std::atomic<unsigned> mountGeneration_{0};
  SemaphoreHandle_t mountMutex=reinterpret_cast<void *>(1);
  int initSD() { ++mounts; isSdLoaded=true; mountedBackend=StorageBackend::NativeSdmmc; return ESP_OK; }
  int initSPIFFS() { ++mounts; return ESP_OK; }
  bool ensureSdMounted();
};
''' + method + r'''
int main() {
  for (bool ffat:{true,false}) {
    Storage store;
    store.mountedBackend=ffat ? StorageBackend::InternalFFat:StorageBackend::NativeSdmmc;
    store.internalFallbackMounted=ffat; store.isSdLoaded=!ffat;
    // The renderer may hold a raw FD outside the wrapper's stream registry.
    assert(!store.ensureSdMounted());
    assert(unmounts==0 && mounts==0 && store.mountGeneration_==0);
  }
  Storage empty;
  assert(!empty.ensureSdMounted() && mounts==0);
  // Even an initially empty backend stays pinned for this boot.
  empty.isSdLoaded=true;
  empty.mountedBackend=StorageBackend::NativeSdmmc;
  const unsigned initialUnmounts=unmounts;
  rootHealthy=true;
  assert(empty.ensureSdMounted() && mounts==0 && unmounts==initialUnmounts);
  empty.shutdownAdmissionClosed_=true;
  assert(!empty.ensureSdMounted() && mounts==0);
}
''')

    def test_failed_live_retry_invalidates_cached_diagnostics_readiness(self):
        method = section("lib/storage/storage.cpp",
                         "StoragePreparation Storage::prepareDiagnosticsStorage()",
                         "\nbool Storage::ensureDiagnosticsSdMounted()")
        self.run_cpp(r'''

#include "ride_diagnostics/ride_diagnostics_transfer_policy.hpp"
#include "storage/storage_stream_admission.hpp"
#include <atomic>
#include <cassert>
#include <initializer_list>
#define WAVESHARE_AMOLED_175 1
using ride_diagnostics::transfer_policy::StoragePreparation;
constexpr int pdTRUE=1, portMAX_DELAY=-1, CARD_NONE=0;
int xSemaphoreTake(void *,int) { return pdTRUE; }
void xSemaphoreGive(void *) {}
namespace power_management { enum class LockDomain { Storage }; struct ScopedLock { explicit ScopedLock(LockDomain) {} }; }
enum class StorageBackend { Unavailable,NativeSdmmc };
int removableCardType(StorageBackend) { return 1; }
bool mountedDirectoryAvailable(const char *) { return true; }
bool writableProbeSucceeded(const char *) { return true; }
class Storage {
public:
 storage_shutdown::StreamAdmission streamAdmission_;
 std::atomic<bool> shutdownAdmissionClosed_{false},isSdLoaded{false},internalFallbackMounted{false},diagnosticsSdHealthy{true};
 std::atomic<StorageBackend> mountedBackend{StorageBackend::NativeSdmmc};
 std::atomic<StoragePreparation> lastDiagnosticsMountResult{StoragePreparation::ReadyRemovable};
 void *mountMutex=reinterpret_cast<void *>(1);
 // The live-backend guard refuses remount after markSdUnavailable().
 bool ensureSdMounted(bool) { return false; }
 StoragePreparation prepareDiagnosticsStorage();
};
''' + method + r'''

int main() {
 for (auto previous:{StoragePreparation::ReadyRemovable,StoragePreparation::ReadyInternalFallback,StoragePreparation::CardMissing}) {
   Storage store; store.lastDiagnosticsMountResult=previous;
   const auto result=store.prepareDiagnosticsStorage();
   assert(!ride_diagnostics::transfer_policy::storageReady(result));
   assert(store.lastDiagnosticsMountResult==result && !store.diagnosticsSdHealthy);
   if (previous==StoragePreparation::CardMissing) assert(result==previous);
 }
 Storage healthy; healthy.isSdLoaded=true;
 assert(healthy.prepareDiagnosticsStorage()==StoragePreparation::ReadyRemovable);
 healthy.isSdLoaded=false; healthy.internalFallbackMounted=true;
 assert(healthy.prepareDiagnosticsStorage()==StoragePreparation::ReadyInternalFallback);
}
''')

    def test_storage_mount_mutex_exists_before_concurrent_callers(self):
        header = source("lib/storage/storage.hpp")
        fields = "\n".join(line for line in header.splitlines()
                           if "mountMutex" in line)
        constructor = section("lib/storage/storage.cpp", "Storage::Storage()",
                              "\nbool Storage::pollShutdownQuiescence()")
        self.run_cpp(r'''
#include <atomic>
#include <cassert>
using SemaphoreHandle_t=void *;
struct StaticSemaphore_t { int storage=0; };
unsigned creations=0;
SemaphoreHandle_t xSemaphoreCreateMutexStatic(StaticSemaphore_t *storage) { ++creations; return storage; }
#define configASSERT(value) assert(value)
class Storage {
public:
  std::atomic<bool> isSdLoaded;
  void *card;
''' + fields + r'''
  Storage();
};
''' + constructor + r'''
int main() { Storage store; assert(store.mountMutex!=nullptr && creations==1); }
''')

    def test_map_read_releases_resources_when_binary_decoder_throws(self):
        self.map_allocation_case("binary")

    def test_map_read_releases_block_when_filename_allocation_throws(self):
        self.map_allocation_case("filename")

    def test_map_read_releases_resources_when_ascii_validation_throws(self):
        self.map_allocation_case("validation")

    def test_binary_decoder_replacement_allocation_does_not_double_delete(self):
        self.binary_allocation_case("replacement")

    def test_binary_poi_rejection_releases_ownership_once(self):
        for fault in ("poi-reject", "poi-replacement"):
            with self.subTest(fault=fault):
                self.binary_allocation_case(fault)

    def test_binary_poi_allocation_failure_and_success(self):
        for fault in ("poi-allocation", "poi-success", "grid", "buffer", "cancel",
                      "truncated", "sweep"):
            with self.subTest(fault=fault):
                self.binary_allocation_case(fault)

    def binary_allocation_case(self, fault):
        reader = section("lib/maps/src/maps.cpp",
                         "Maps::MapBlock *Maps::readMapBlockBinary(",
                         "/**\n * @brief Build spatial grid index")
        reader = MAP_READ_BUFFER + reader
        golden = dict(line.split("=") for line in
                      (ROOT.parent / "tools/tests/fixtures/fmb/golden_blocks.txt")
                      .read_text().splitlines() if line.startswith("fmb_"))
        fixture = Path(__file__).with_name("map_read_allocation_harness.cpp").read_text()
        self.run_cpp("#define REAL_BINARY_READER 1\n" +
                     fixture.replace("// PRODUCTION_READER", reader), fault,
                     block=bytes.fromhex(golden["fmb_v6"]))

    def test_map_surface_admission_retries_without_partial_bindings(self):
        maps = "lib/maps/src/maps.cpp"
        production = section(maps, "class MapSurfaceReservation",
                             "static bool ensureMapForegroundBuffer")
        production += section(maps, "void Maps::createMapScrSprites()",
                              "bool Maps::shouldUseRollingRasterWindow")
        self.run_cpp(source("tools/tests/map_surface_admission_harness.cpp")
                     .replace("// PRODUCTION", production))
        owner = section("lib/gui/src/mainScr.cpp", "static bool prepareVisibleMapUpdate",
                        "  applyMapRotationForTile(")
        self.assertLess(owner.index("power.shutdownPending()"),
                        owner.index("mapView.createMapScrSprites()"))
        self.assertIn("mapView.blockMemoryPressure()", owner)

    def test_viewport_allocation_pressure_never_publishes_partial_coverage(self):
        blocks = section("lib/maps/src/maps.cpp", "bool Maps::getMapBlocks(",
                         "bool Maps::admitContours")
        self.run_cpp(r'''
#include "maps/src/mapProbeDiagnostics.hpp"
#include <array>
#include <atomic>
#include <cassert>
#include <memory>
#include <vector>
#define MAPIO_TIME_MS() 0
#define MAPIO_LOG(...) ((void)0)
#define ESP_LOGI(...) ((void)0)
#define ESP_LOGE(...) ((void)0)
#define ESP_LOGW(...) ((void)0)
constexpr int MAPBLOCK_SIZE_BITS=12, MAPBLOCK_MASK=4095, MAPBLOCKS_MAX=4;
struct Point32 {
  int x,y;
  Point32(int x=0,int y=0):x(x),y(y){}
};
struct BBox {Point32 min,max;};
namespace map_projection { double mercatorScaleForLatitude(double) {return 1;} }
bool shouldCancelMapRenderWork() {return false;}
void logMapMemorySnapshot(const char*) {}
uint32_t millis() {return 7;}
int live=0, attempts=0;
bool persist=false;
using map_probe_diagnostics::Code;
Code first=Code::Ok, second=Code::Ok;
struct Maps {
  struct MapBlock {
    bool inView=false;
    Point32 offset;
    int mercatorScale=1;
    map_probe_diagnostics::Code readCode=map_probe_diagnostics::Code::Ok;
    size_t geometryBytes() const {return 4096;}
    void releaseBuildingPages() {}
    MapBlock(){++live;}
    ~MapBlock(){--live;}
  };
  struct MemCache {
    std::vector<MapBlock*> blocks;
    ~MemCache(){for(auto *b:blocks) delete b;}
  };
  struct {void invalidate(){}} preparedScene;
  static constexpr uint8_t kPersistentBlockMemoryPressureFailures = 2;
  std::atomic<size_t> cachedBlockCount{0};
  std::atomic<bool> isMapFound{false},blockMemoryPressure_{false};
  std::atomic<uint8_t> blockMemoryPressureFailures_{0};
  std::atomic<uint32_t> blockRetrySinceMs_{0};
  bool persistentBlockMemoryPressure() const {
    return blockMemoryPressure_.load(std::memory_order_acquire) &&
           blockMemoryPressureFailures_.load(std::memory_order_acquire) >=
               kPersistentBlockMemoryPressureFailures;
  }
  double mercatorY2lat(double v){return v;}
  int mapBlockBasePath(Point32 p) {return p.x;}
  MapBlock *readMapBlock(int x) {
    if(!x && (++attempts==1 || persist)) throw std::bad_alloc();
    auto *block = new MapBlock();
    block->readCode = x ? second : first;
    return block;
  }
  // Page residency has its own host tests (test_map_building_pages).
  bool refreshBuildingPages(const BBox&,MemCache&) {return true;}
  bool getMapBlocks(BBox&,MemCache&,Code * = nullptr);
};
''' + blocks + r'''
int main() {
  // Missing coverage, faults mixed with misses in either order, and recovery.
  for (auto fault : {Code::BlockNotFound, Code::BlockInvalid,
                     Code::BlockOpenFailed, Code::RootUnavailable}) {
    for (bool reverse : {false,true}) {
      Maps m;
      Maps::MemCache cache;
      BBox bounds{{0,0},{4096,0}};
      attempts=1;
      first = reverse ? Code::BlockNotFound : fault;
      second = reverse ? fault : Code::BlockNotFound;
      Code reason = Code::NotRun;
      assert(m.getMapBlocks(bounds,cache,&reason));
      assert(!m.isMapFound && reason==fault && cache.blocks.empty());
      first=Code::Ok;
      assert(m.getMapBlocks(bounds,cache,&reason));
      assert(m.isMapFound && reason==Code::Ok && cache.blocks.size()==1);
    }
  }
  first=second=Code::Ok;
  for(int count:{1,2,4}) {
    for(bool persistent:{false,true}) {
      Maps m;
      Maps::MemCache cache;
      BBox bounds{{0,0},{(count-1)*4096,0}};
      assert(live==0);
      for(int i=1;i<count;++i) {
        auto *b=new Maps::MapBlock;
        b->offset.x=i*4096;
        cache.blocks.push_back(b);
      }
      auto *offscreen=new Maps::MapBlock;
      offscreen->offset.x=-4096;
      cache.blocks.push_back(offscreen);
      attempts=0; persist=persistent;
      m.isMapFound=count==1;
      assert(m.getMapBlocks(bounds,cache)==!persistent);
      assert(attempts==2 && live==count-int(persistent));
      assert(m.blockMemoryPressure_==persistent && m.cachedBlockCount==unsigned(live));
      assert(m.blockMemoryPressureFailures_==unsigned(persistent));
      assert(!m.persistentBlockMemoryPressure());
      if(persistent) {
        assert(m.isMapFound==(count==1));
        // Second consecutive failed cycle escalates to persistent pressure
        // while preserving all last-known-good in-view cached blocks and
        // refusing to publish partial coverage.
        assert(!m.getMapBlocks(bounds,cache));
        assert(live==count-1 && m.cachedBlockCount==unsigned(live));
        assert(m.blockMemoryPressure_ && m.blockMemoryPressureFailures_==2U);
        assert(m.persistentBlockMemoryPressure());
        assert(m.isMapFound==(count==1));
        persist=false;
        assert(m.getMapBlocks(bounds,cache) && live==count);
        // Publication clears pressure and failure count together.
        m.blockMemoryPressureFailures_.store(0, std::memory_order_release);
        m.blockMemoryPressure_.store(false, std::memory_order_release);
        assert(!m.blockMemoryPressure_ && !m.persistentBlockMemoryPressure());
      }
      assert(m.isMapFound);
      for(auto *b:cache.blocks) assert(b->inView && b->offset.x>=0);
    }
  }
}
''')

    def test_building_pages_yield_memory_to_blocks_and_drawing(self):
        refresh = section("lib/maps/src/maps.cpp", "struct Maps::MapReadBuffer {",
                          "Maps::MapBlock *Maps::readMapBlock(")
        accessors = section("lib/maps/src/maps.cpp", "bool Maps::MapBlock::hasResidentPage(",
                            "std::optional<map_building_block::PackedBuilding>\n")
        self.run_cpp(r'''
#define BOARD_HAS_PSRAM 1
#include "maps/src/mapBlockFormat.cpp"
#include "maps/src/mapBuildingBlock.cpp"
#include "maps/src/mapBlockStream.hpp"
#include <algorithm>
#include <atomic>
#include <cassert>
#include <cstdlib>
#include <fcntl.h>
#include <fstream>
#include <memory>
#include <string>
#include <unistd.h>
#include <vector>
#define MAPIO_LOG(...) ((void)0)
#define ESP_LOGE(...) ((void)0)
#define MALLOC_CAP_SPIRAM 0
constexpr size_t kBlock=600U*1024U;
size_t freeMemory=0;
unsigned seeks=0;
size_t heap_caps_get_free_size(int) {return freeMemory;}
size_t heap_caps_get_largest_free_block(int) {return freeMemory;}
void *heap_caps_malloc(size_t n,int) {
  if(n>freeMemory) return nullptr;
  auto *memory=static_cast<std::max_align_t*>(malloc(n+sizeof(std::max_align_t)));
  *reinterpret_cast<size_t*>(memory)=n; freeMemory-=n; return memory+1;
}
void trackedFree(void *pointer) {
  if(!pointer) return;
  auto *memory=static_cast<std::max_align_t*>(pointer)-1;
  freeMemory+=*reinterpret_cast<size_t*>(memory); free(memory);
}
off_t countedSeek(int fd,off_t offset,int whence) {++seeks; return ::lseek(fd,offset,whence);}
#define lseek countedSeek
#define free trackedFree
bool mapFiles=true;
bool mapFilesAvailable() {return mapFiles;}
bool shouldCancelMapRenderWork() {return false;}
struct Point32 {int x=0,y=0;};
struct BBox {Point32 min,max;};
struct Maps {
  using MapFile=std::unique_ptr<char,decltype(&free)>;
  struct MapReadBuffer;
  struct MapBlock {
    struct BuildingPage {
      uint16_t page=0; MapFile bytes{nullptr,&free};
      map_building_block::PackedBlock data; MapBuildingVector<uint16_t> records;
    };
    bool inView=true; Point32 offset; std::string buildingPagesPath;
    MapBuildingVector<map_building_pages::StoredPage> buildingPageDirectory;
    std::vector<std::unique_ptr<BuildingPage>> residentBuildingPages;
    bool hasResidentPage(uint16_t page) const;
    MapBlock() {freeMemory-=kBlock;}
    ~MapBlock() {residentBuildingPages.clear(); freeMemory+=kBlock;}
  };
  struct MemCache {std::vector<MapBlock*> blocks;};
  std::atomic<size_t> cachedBlockCount{0};
  bool refreshBuildingPages(const BBox&,MemCache&);
};
''' + accessors + refresh + r'''
// One building of `points` corners in the box x..x+5, y..y+10.
void append(std::vector<uint8_t> &out,int x,int y,int points) {
  const auto u16=[&](int value) {out.push_back(uint8_t(value)); out.push_back(uint8_t(value>>8));};
  out.insert(out.end(),{100,0,0,0,90,0,0,0});
  for(int value:{x,y,x+5,y+10,1,points,0}) u16(value);
  for(int i=0;i<points;++i) {u16(x+(i==1||i==2?5:0)); u16(y+(i==2||i==3?10:0));}
  out.resize(out.size()+(points+7)/8);
}
int main(int argc,char **argv) {
  using map_building_pages::kWorkingHeadroomBytes;
  assert(argc==2);
  const std::string path=std::string(argv[1])+".pages";
  freeMemory=16U<<20;
  Maps maps; Maps::MemCache cache;
  auto *seen=new Maps::MapBlock, *cached=new Maps::MapBlock;
  cached->inView=false; cached->offset.x=-4096;
  seen->buildingPagesPath=path;
  // Eight pages in a row, page 0 nearest to the middle of the view.
  std::vector<uint8_t> file;
  constexpr int kPoints=16000;
  for(int i=0;i<8;++i) {
    std::vector<uint8_t> page={1,0,0,0,uint8_t(kPoints),uint8_t(kPoints>>8),0,0};
    append(page,10*i,0,kPoints);
    map_building_pages::StoredPage stored;
    stored.entry={uint32_t(file.size()),uint32_t(page.size()),
                  map_building_pages::crc32(page.data(),page.size()),
                  1,int16_t(10*i),0,int16_t(10*i+5),10};
    stored.residentBytes=stored.entry.length;
    seen->buildingPageDirectory.push_back(stored);
    file.insert(file.end(),page.begin(),page.end());
  }
  const size_t kPage=seen->buildingPageDirectory[0].residentBytes;
  std::ofstream(path,std::ios::binary).write(reinterpret_cast<char*>(file.data()),file.size());
  cache.blocks={cached,seen};
  BBox view{{-100,-100},{100,100}};
  const auto resident=[&] {
    std::vector<int> out; for(auto &p:seen->residentBuildingPages) out.push_back(p->page);
    std::sort(out.begin(),out.end()); return out;
  };
  // Free memory while no page is resident; the read buffer is on top.
  constexpr size_t kStaging=16U*1024U;
  const auto leave=[&](size_t bytes) {seen->residentBuildingPages.clear(); freeMemory=bytes+kStaging;};

  // Plenty of memory: every page loads and the cached block stays.
  assert(maps.refreshBuildingPages(view,cache));
  assert(resident().size()==8 && cache.blocks.size()==2);
  // A second look at the same view reads nothing.
  seeks=0;
  assert(maps.refreshBuildingPages(view,cache) && resident().size()==8 && seeks==0);

  // Short of memory: the off-screen block goes before any building does.
  leave(kWorkingHeadroomBytes+2*kPage);
  assert(maps.refreshBuildingPages(view,cache));
  assert(cache.blocks.size()==1 && cache.blocks[0]==seen && maps.cachedBlockCount==1);
  assert(resident().size()==8 && freeMemory>=kWorkingHeadroomBytes);

  // Nothing left to drop: the nearest pages load and the refresh succeeds.
  leave(kWorkingHeadroomBytes+3*kPage);
  assert(maps.refreshBuildingPages(view,cache));
  assert((resident()==std::vector<int>{0,1,2}) && freeMemory>=kWorkingHeadroomBytes);

  // Memory taken since then: the farthest resident pages are given up.
  freeMemory=kWorkingHeadroomBytes-kPage-1U;
  assert(maps.refreshBuildingPages(view,cache));
  assert((resident()==std::vector<int>{0}) && freeMemory>=kWorkingHeadroomBytes);

  // Below the headroom without pages there are none, and still no failure.
  leave(1024);
  assert(maps.refreshBuildingPages(view,cache) && resident().empty());

  // Leaving the area releases everything.
  leave(4U<<20);
  assert(maps.refreshBuildingPages(view,cache) && resident().size()==8);
  assert(maps.refreshBuildingPages({{1000,1000},{1100,1100}},cache) && resident().empty());

  // Without map storage no file is opened.
  mapFiles=false; seeks=0;
  assert(maps.refreshBuildingPages(view,cache) && resident().empty() && seeks==0);
  mapFiles=true;

  // Bands of the block's own section: one read serves every wanted band, and
  // records keep their number in the block.
  file.assign(100,0);
  for(int band:{3,0,2,1,0}) append(file,0,band*1024+100,5);
  map_block_stream::BuildingIndex index;
  std::vector<uint8_t> section(8,0);
  section.insert(section.end(),file.begin()+100,file.end());
  index.append(section.data(),section.size(),92); index.finish();
  assert(index.pages.size()==4 && index.pages[0].entry.offset==100);
  std::ofstream(path,std::ios::binary).write(reinterpret_cast<char*>(file.data()),file.size());
  seen->buildingPageDirectory=index.pages;
  seeks=0;
  assert(maps.refreshBuildingPages({{0,0},{3000,3000}},cache));
  assert(resident().size()==4 && seeks==1);
  std::vector<std::vector<uint16_t>> numbers(4);
  for(auto &page:seen->residentBuildingPages) numbers[page->page].assign(page->records.begin(),page->records.end());
  assert((numbers==std::vector<std::vector<uint16_t>>{{1,4},{3},{2},{0}}));

  // A changed file or a missing card costs buildings, never the map.
  seen->residentBuildingPages.clear();
  file.back()^=1;
  std::ofstream(path,std::ios::binary).write(reinterpret_cast<char*>(file.data()),file.size());
  assert(maps.refreshBuildingPages({{0,0},{3000,3000}},cache) && resident().empty());
  ::unlink(path.c_str());
  assert(maps.refreshBuildingPages({{0,0},{3000,3000}},cache) && resident().empty());
  delete seen;
}
''')

    def test_persistent_block_memory_pressure_conceals_stale_map_and_recovers(self):
        presentation = section(
            "lib/gui/src/mainScr.cpp",
            "static void showMapMemoryNotice(bool visible) {",
            "  bool navigationOverlayChanged = false;",
        )
        self.run_cpp(r'''
#include "gui/src/mapTileTransition.hpp"
#include <cassert>
#include <cstdint>
constexpr uint32_t LV_OBJ_FLAG_HIDDEN = 1U;
struct lv_obj_t {
  uint32_t flags = 0;
  unsigned foregroundMoves = 0;
};
bool lv_obj_has_flag(const lv_obj_t *obj, uint32_t flag) {
  return (obj->flags & flag) != 0U;
}
void lv_obj_add_flag(lv_obj_t *obj, uint32_t flag) { obj->flags |= flag; }
void lv_obj_clear_flag(lv_obj_t *obj, uint32_t flag) { obj->flags &= ~flag; }
void lv_obj_move_foreground(lv_obj_t *obj) { ++obj->foregroundMoves; }
void setHiddenIfChanged(lv_obj_t *obj, bool hidden) {
  if (!obj || hidden == lv_obj_has_flag(obj, LV_OBJ_FLAG_HIDDEN)) return;
  if (hidden) lv_obj_add_flag(obj, LV_OBJ_FLAG_HIDDEN);
  else lv_obj_clear_flag(obj, LV_OBJ_FLAG_HIDDEN);
}
enum tileName : uint8_t { MAP = 0, MAP_GUIDANCE = 1, NEARBY = 2, NAV = 3 };
uint8_t activeTile = MAP;
bool isMapBackedTile(uint8_t tile) {
  return tile == MAP || tile == MAP_GUIDANCE || tile == NEARBY;
}
lv_obj_t mapTileObj{}, mapMemoryNoticeObj{LV_OBJ_FLAG_HIDDEN, 0},
    mapGuidanceOverlayObj{LV_OBJ_FLAG_HIDDEN, 0};
lv_obj_t *mapTile = &mapTileObj;
lv_obj_t *mapMemoryNotice = &mapMemoryNoticeObj;
lv_obj_t *mapGuidanceOverlay = &mapGuidanceOverlayObj;
map_tile_transition::State mapTileTransition;
bool mapTileHiddenForMemoryPressure = false;
bool isScrollingMap = false;
struct {
  bool shutdown = false;
  bool shutdownPending() const { return shutdown; }
} power;
bool navDataPresent = false;
bool hasCurrentNavigationData() { return navDataPresent; }
namespace navigation_content_mode {
bool showsMapGuidanceOverlay(bool hasData) { return hasData; }
}
struct {
  bool canvas = true, surfaceRetry = false, published = true;
  bool pressure = false, persistent = false, pendingRender = false;
  bool nextPublish = false, nextFailure = false;
  bool isPosMoved = false, redrawMap = false;
  unsigned createCalls = 0, cancelDragCalls = 0, resetPresentationCalls = 0,
           overlayCalls = 0;
  bool hasMapCanvas() const { return canvas; }
  bool surfaceRetryPending() const { return surfaceRetry; }
  void createMapScrSprites() { ++createCalls; }
  bool blockMemoryPressure() const { return pressure; }
  bool persistentBlockMemoryPressure() const { return pressure && persistent; }
  bool hasPublishedMapFrame() const { return published; }
  void cancelDragPreview() { ++cancelDragCalls; }
  void resetViewPresentation() { ++resetPresentationCalls; }
  bool serviceRenderPipeline(uint32_t) {
    if (!nextPublish) return false;
    nextPublish = false;
    published = true;
    pressure = false;
    persistent = false;
    return true;
  }
  void updatePositionOverlay() { ++overlayCalls; }
  bool takeRenderFailure() {
    if (!nextFailure) return false;
    nextFailure = false;
    return true;
  }
  bool hasPendingRenderForCurrentScreen() const { return pendingRender; }
} mapView;
void applyMapRotationForTile(tileName) {}
unsigned revealCalls = 0;
void acceptPublishedMapFrame(uint32_t) {
  mapTileTransition.noteFramePublished();
  if (mapTileTransition.pending) {
    lv_obj_clear_flag(mapTile, LV_OBJ_FLAG_HIDDEN);
    if (activeTile == MAP_GUIDANCE && navDataPresent)
      lv_obj_clear_flag(mapGuidanceOverlay, LV_OBJ_FLAG_HIDDEN);
    mapTileTransition.complete();
    ++revealCalls;
  }
}
namespace map_scheduler {
unsigned interrupted = 0;
void markInterrupted() { ++interrupted; }
}
namespace map_render_policy { enum class Reason { Screen }; }
unsigned screenRenderRequests = 0;
void requestMapRender(map_render_policy::Reason) {
  ++screenRenderRequests;
  mapView.isPosMoved = true;
  mapView.redrawMap = true;
}
''' + presentation + r'''  return false;
}
int main() {
  // 1. Active MAP with a prior published frame: a single transient failure
  //    keeps the visible frame steady without flashing the notice.
  activeTile = MAP;
  mapView.published = true;
  mapView.pressure = true;
  mapView.persistent = false;
  mapView.nextFailure = true;
  prepareVisibleMapUpdate(100U);
  assert(!lv_obj_has_flag(mapTile, LV_OBJ_FLAG_HIDDEN));
  assert(lv_obj_has_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN));
  assert(!mapTileHiddenForMemoryPressure);
  assert(mapView.isPosMoved && mapView.redrawMap);

  // 2. Once pressure persists, stale map coverage is concealed behind the
  //    notice so an outdated map never sits under the position marker, and
  //    active drag/presenter state is cancelled while retries stay armed.
  isScrollingMap = true;
  mapView.isPosMoved = false;
  mapView.redrawMap = false;
  mapView.persistent = true;
  prepareVisibleMapUpdate(1200U);
  assert(lv_obj_has_flag(mapTile, LV_OBJ_FLAG_HIDDEN));
  assert(!lv_obj_has_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN));
  assert(mapTileHiddenForMemoryPressure);
  assert(!isScrollingMap && mapView.cancelDragCalls == 1U &&
         mapView.resetPresentationCalls == 1U);
  assert(mapView.isPosMoved && mapView.redrawMap);

  // 3. Dynamic recovery on MAP: publishing a fresh complete frame immediately
  //    reveals mapTile and hides the notice in the same UI tick.
  mapView.nextPublish = true;
  prepareVisibleMapUpdate(2300U);
  assert(!lv_obj_has_flag(mapTile, LV_OBJ_FLAG_HIDDEN));
  assert(lv_obj_has_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN));
  assert(!mapTileHiddenForMemoryPressure);

  // 4. Active MAP_GUIDANCE under persistent pressure: conceal stale mapTile
  //    and show notice while keeping turn-by-turn guidance overlay visible.
  activeTile = MAP_GUIDANCE;
  navDataPresent = true;
  lv_obj_clear_flag(mapTile, LV_OBJ_FLAG_HIDDEN);
  lv_obj_clear_flag(mapGuidanceOverlay, LV_OBJ_FLAG_HIDDEN);
  mapView.pressure = true;
  mapView.persistent = true;
  prepareVisibleMapUpdate(3400U);
  assert(lv_obj_has_flag(mapTile, LV_OBJ_FLAG_HIDDEN));
  assert(!lv_obj_has_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN));
  assert(!lv_obj_has_flag(mapGuidanceOverlay, LV_OBJ_FLAG_HIDDEN));
  assert(mapTileHiddenForMemoryPressure);
  // Dynamic recovery on MAP_GUIDANCE restores mapTile and keeps guidance on top.
  const unsigned guidanceMovesBefore = mapGuidanceOverlay->foregroundMoves;
  mapView.nextPublish = true;
  prepareVisibleMapUpdate(4500U);
  assert(!lv_obj_has_flag(mapTile, LV_OBJ_FLAG_HIDDEN));
  assert(lv_obj_has_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN));
  assert(!lv_obj_has_flag(mapGuidanceOverlay, LV_OBJ_FLAG_HIDDEN));
  assert(mapGuidanceOverlay->foregroundMoves > guidanceMovesBefore);
  assert(!mapTileHiddenForMemoryPressure);

  // 5. Transition into MAP_GUIDANCE under pressure shows the notice while
  //    keeping mapTile concealed until a destination frame publishes.
  lv_obj_add_flag(mapTile, LV_OBJ_FLAG_HIDDEN);
  lv_obj_add_flag(mapGuidanceOverlay, LV_OBJ_FLAG_HIDDEN);
  mapTileTransition.begin();
  mapView.pressure = true;
  mapView.persistent = false;
  prepareVisibleMapUpdate(5600U);
  assert(lv_obj_has_flag(mapTile, LV_OBJ_FLAG_HIDDEN));
  assert(!lv_obj_has_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN));
  assert(lv_obj_has_flag(mapGuidanceOverlay, LV_OBJ_FLAG_HIDDEN));
  mapView.nextPublish = true;
  prepareVisibleMapUpdate(6700U);
  assert(revealCalls == 1U && !mapTileTransition.pending);
  assert(!lv_obj_has_flag(mapTile, LV_OBJ_FLAG_HIDDEN));
  assert(lv_obj_has_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN));
  assert(!lv_obj_has_flag(mapGuidanceOverlay, LV_OBJ_FLAG_HIDDEN));

  // 6. Leaving to a non-map screen or entering shutdown clears the notice.
  mapView.pressure = true;
  mapView.persistent = true;
  prepareVisibleMapUpdate(7800U);
  assert(!lv_obj_has_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN));
  activeTile = NAV;
  prepareVisibleMapUpdate(7900U);
  assert(lv_obj_has_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN));
  assert(!mapTileHiddenForMemoryPressure);
  activeTile = MAP;
  prepareVisibleMapUpdate(8000U);
  assert(!lv_obj_has_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN));
  power.shutdown = true;
  prepareVisibleMapUpdate(8100U);
  assert(lv_obj_has_flag(mapMemoryNotice, LV_OBJ_FLAG_HIDDEN));
  assert(!mapTileHiddenForMemoryPressure);
}
''')

    def test_boot_probe_bounds_pending_activation_and_preserves_committed_map(self):
        boot_selection = section(
            "src/main.cpp",
            "    map_transfer::ActiveMapSelection finalSelection = activeMap;",
            "    rendererMapDiagnosticIdentity =",
        )
        self.run_cpp(r'''
#include "maps/src/mapProbeDiagnostics.hpp"
#include <cassert>
#include <cstdint>
#include <string>
#include <vector>
namespace ride_diagnostics { enum class Level { Info, Warning }; }
enum class MapDiagnosticMetrics { None, Probe };
struct RendererMapDiagnosticIdentity { std::string mapId; };
namespace map_transfer {
struct ActiveMapSelection { std::string mapId, sessionId, root; };
struct InstallStatus { bool ok = true; std::string code = "ok"; std::string message; };
}
struct MapLoadAttempt {
  bool loaded = false;
  map_probe_diagnostics::Result probe{};
};
struct { void printf(const char *, ...) {} } Serial;
struct Observed {
  std::string sessionId;
  bool loaded = false;
  bool preserveAffected = false;
};
struct ProbeRecord {
  std::string event, result, code;
  bool rollback = false;
};
struct Scenario {
  map_transfer::InstallStatus recoveryStatus{true, "ok", ""};
  map_transfer::InstallStatus activeStatus{true, "ok", ""};
  map_transfer::ActiveMapSelection activeMap{"new-map", "sess-new", "/VECTMAP/.maps/sess-new"};
  map_transfer::ActiveMapSelection previousMap{"old-map", "sess-old", "/VECTMAP/.maps/sess-old"};
  bool installerPending = false;
  bool shutdownPending = false;
  bool shutdownAfterFirstAttempt = false;
  bool hasPrevious = true;
  std::vector<map_probe_diagnostics::Code> activeCodes;
  std::vector<map_probe_diagnostics::Code> rollbackCodes;
  std::vector<std::string> loadSources;
  std::vector<Observed> observed;
  std::vector<ProbeRecord> records;
  unsigned rollbackCalls = 0;
  std::string rolledBackSession;
  bool activeRolledBack = false;
  bool finalLoaded = false;
  bool probeDeferred = false;
  std::string finalSession;
  std::string finalCode;
};
void runScenario(Scenario &s) {
  auto &recoveryStatus = s.recoveryStatus;
  auto &activeStatus = s.activeStatus;
  auto &activeMap = s.activeMap;
  struct {
    Scenario &s;
    bool hasPendingSelectionActivation(const map_transfer::ActiveMapSelection &) const {
      return s.installerPending;
    }
    map_transfer::InstallStatus rollbackActiveMap(const std::string &sessionId) {
      ++s.rollbackCalls;
      s.rolledBackSession = sessionId;
      s.activeRolledBack = true;
      return s.hasPrevious
          ? map_transfer::InstallStatus{true, "active_rolled_back", ""}
          : map_transfer::InstallStatus{true, "active_cleared", ""};
    }
    map_transfer::InstallStatus readActiveMap(map_transfer::ActiveMapSelection &out) const {
      if (!s.activeRolledBack) { out = s.activeMap; return s.activeStatus; }
      if (!s.hasPrevious) return {false, "active_missing", ""};
      out = s.previousMap;
      return {true, "ok", ""};
    }
  } mapInstaller{s};
  struct {
    Scenario &s;
    bool shutdownPending() const { return s.shutdownPending; }
  } power{s};
  struct {
    Scenario &s;
    void observeBootSelection(const map_transfer::ActiveMapSelection &sel,
                              bool loaded, bool preserveAffected = false) {
      s.observed.push_back({sel.sessionId, loaded, preserveAffected});
    }
  } mapTransferHttp{s};
  const auto identifySelection = [](const map_transfer::ActiveMapSelection &sel) {
    return RendererMapDiagnosticIdentity{sel.mapId};
  };
  const auto recordMapDiagnostic =
      [&](ride_diagnostics::Level, const char *event, const char *,
          const char *result, const char *code,
          const RendererMapDiagnosticIdentity * = nullptr,
          bool rollback = false, uint32_t = 0, uint32_t = 0, uint8_t = 0,
          MapDiagnosticMetrics = MapDiagnosticMetrics::None, uint32_t = 0) {
        s.records.push_back({event, result, code, rollback});
      };
  size_t activeIdx = 0, rollbackIdx = 0;
  const auto loadSelection = [&](const map_transfer::ActiveMapSelection &sel,
                                 const char *timingSource) {
    s.loadSources.push_back(timingSource);
    MapLoadAttempt attempt;
    const bool isRollback = sel.sessionId == s.previousMap.sessionId;
    if (isRollback) {
      attempt.probe.code = rollbackIdx < s.rollbackCodes.size()
          ? s.rollbackCodes[rollbackIdx++]
          : map_probe_diagnostics::Code::Ok;
    } else {
      attempt.probe.code = activeIdx < s.activeCodes.size()
          ? s.activeCodes[activeIdx++]
          : map_probe_diagnostics::Code::ResourceRejected;
      if (s.shutdownAfterFirstAttempt && activeIdx == 1U)
        s.shutdownPending = true;
    }
    attempt.loaded = attempt.probe.loaded();
    return attempt;
  };
''' + boot_selection + r'''  s.finalLoaded = finalLoaded;
  s.probeDeferred = probeDeferred;
  s.finalSession = finalSelection.sessionId;
  s.finalCode = finalCode;
}
int main() {
  using map_probe_diagnostics::Code;

  // 1. Pending activation with deterministic ResourceRejected (e.g. oversized
  //    block) retries once after releasing probe resources, then rolls back to
  //    prior map without falsely classifying the map as BlockInvalid/corrupt.
  {
    Scenario s;
    s.recoveryStatus = {true, "operation_selected_pending_renderer", ""};
    s.activeCodes = {Code::ResourceRejected, Code::ResourceRejected};
    s.rollbackCodes = {Code::Ok};
    runScenario(s);
    assert(!s.probeDeferred && s.finalLoaded);
    assert(s.loadSources.size() == 3U && s.loadSources[0] == "boot" &&
           s.loadSources[1] == "boot_retry" && s.loadSources[2] == "boot_rollback");
    assert(s.rollbackCalls == 1U && s.rolledBackSession == "sess-new");
    assert(s.finalSession == "sess-old" && s.finalCode == "ok");
    assert(s.observed.size() == 2U &&
           s.observed[0].sessionId == "sess-new" && !s.observed[0].loaded &&
           s.observed[1].sessionId == "sess-old" && s.observed[1].loaded &&
           s.observed[1].preserveAffected);
    bool sawResourceRejectedProbe = false;
    for (const auto &r : s.records) {
      if (r.event == "renderer_probe" && !r.rollback) {
        assert(r.code == "resource_rejected");
        sawResourceRejectedProbe = true;
      }
    }
    assert(sawResourceRejectedProbe);
  }

  // 2. Pending activation succeeding on fresh retry loads cleanly without rollback.
  {
    Scenario s;
    s.installerPending = true;
    s.activeCodes = {Code::ResourceRejected, Code::Ok};
    runScenario(s);
    assert(!s.probeDeferred && s.finalLoaded);
    assert(s.loadSources.size() == 2U && s.loadSources[0] == "boot" &&
           s.loadSources[1] == "boot_retry");
    assert(s.rollbackCalls == 0U && s.finalSession == "sess-new");
    assert(s.observed.size() == 1U && s.observed[0].sessionId == "sess-new" &&
           s.observed[0].loaded);
  }

  // 3. Pending first-map install (no previous map) clears rejected selection
  //    and resolves boot observation instead of hanging indefinitely.
  {
    Scenario s;
    s.recoveryStatus = {true, "recovered_commit", ""};
    s.hasPrevious = false;
    s.activeCodes = {Code::ResourceRejected, Code::ResourceRejected};
    runScenario(s);
    assert(!s.probeDeferred && !s.finalLoaded);
    assert(s.rollbackCalls == 1U && s.observed.size() == 2U);
    assert(s.loadSources.size() == 2U);
  }

  // 4. Genuine shutdown cancels pending activation cleanly: no retry, no
  //    rollback, health stays unknown.
  {
    Scenario s;
    s.recoveryStatus = {true, "operation_selected_pending_renderer", ""};
    s.shutdownPending = true;
    s.activeCodes = {Code::Cancelled};
    runScenario(s);
    assert(s.probeDeferred && !s.finalLoaded);
    assert(s.loadSources.size() == 1U && s.rollbackCalls == 0U &&
           s.observed.empty() && s.finalCode == "cancelled");
  }

  // 5. Genuine shutdown arriving after the first attempt stops retry and defers.
  {
    Scenario s;
    s.installerPending = true;
    s.shutdownAfterFirstAttempt = true;
    s.activeCodes = {Code::ResourceRejected};
    runScenario(s);
    assert(s.probeDeferred && !s.finalLoaded);
    assert(s.loadSources.size() == 1U && s.rollbackCalls == 0U &&
           s.observed.empty());
  }

  // 6. Already committed map under transient pressure retries once then defers:
  //    preserves the durable selection and keeps health unknown.
  {
    Scenario s;
    s.activeCodes = {Code::ResourceRejected, Code::ResourceRejected};
    runScenario(s);
    assert(s.probeDeferred && !s.finalLoaded);
    assert(s.loadSources.size() == 2U && s.rollbackCalls == 0U &&
           s.observed.empty() && s.finalSession == "sess-new" &&
           s.finalCode == "resource_rejected");
  }

  // 7. Already committed map with structural corruption (BlockInvalid) still
  //    rolls back immediately without retrying.
  {
    Scenario s;
    s.activeCodes = {Code::BlockInvalid};
    s.rollbackCodes = {Code::Ok};
    runScenario(s);
    assert(!s.probeDeferred && s.finalLoaded);
    assert(s.loadSources.size() == 2U && s.loadSources[0] == "boot" &&
           s.loadSources[1] == "boot_rollback");
    assert(s.rollbackCalls == 1U && s.finalSession == "sess-old");
  }
}
''')

    def test_bus_release_failure_recovers_boundedly_without_sleep_or_reboot_loop(self):
        bus = "lib/waveshare_board/i2c_bus.cpp"
        power_src = source("lib/power/power.cpp")
        deep_sleep = section("lib/power/power.cpp", "void Power::powerDeepSleep() {",
                             "/**\n * @brief Sleep Mode Timer")
        power_off = section("lib/power/power.cpp", "void Power::powerOffPeripherals() {",
                            "/**\n * @brief Core light suspend")
        power_shutdown = power_src[power_src.index("void Power::deviceShutdown() {"):]
        self.run_cpp(r'''
#include <cassert>
#include <cstdint>
#include "power/power.hpp"
struct Restarted {};
struct Slept {};
struct { void println(const char*) {} void printf(const char*, ...) {} } Serial;
uint32_t nowMs = 100U, totalDelayMs = 0U;
uint32_t millis() { return nowMs; }
void delay(uint32_t ms) { nowMs += ms; totalDelayMs += ms; }
constexpr unsigned BOARD_BOOT_PIN = 0U;
constexpr int ESP_EXT1_WAKEUP_ANY_LOW = 0;
int digitalRead(unsigned) { return 1; }
int esp_bluedroid_disable() { return 0; }
int esp_bt_controller_disable() { return 0; }
void esp_deep_sleep_disable_rom_logging() {}
int wakeEnableCalls = 0, deepSleepCalls = 0, espRestarts = 0;
int esp_sleep_enable_ext1_wakeup(uint64_t, int) { ++wakeEnableCalls; return 0; }
void esp_deep_sleep_start() { ++deepSleepCalls; throw Slept{}; }
struct { void restart() { ++espRestarts; throw Restarted{}; } } ESP;
struct { unsigned endCalls = 0; void end() { ++endCalls; } } SPI;
namespace display_power { enum class State { Off }; }
struct {
  unsigned requests = 0, applies = 0;
  void requestState(display_power::State) { ++requests; }
  bool applyPendingPanelChange() { ++applies; return true; }
} displayPowerManager;
namespace pwr_key_wake {
unsigned prepareCalls = 0, armCalls = 0;
void prepareBeforeBusRelease() { ++prepareCalls; }
uint64_t armAfterBusRelease() { ++armCalls; return 0; }
}
namespace ride_diagnostics {
unsigned deferredNotes = 0;
uint8_t deferredStage = 0;
bool pollShutdownQuiescence() { return true; }
void noteShutdownDeferred(uint8_t stage) { deferredStage = stage; ++deferredNotes; }
}
namespace sleep_audit {
namespace policy { constexpr int32_t kNotAttempted = -1; }
unsigned sealedCalls = 0, panelCalls = 0, returnedCalls = 0, enteringCalls = 0;
void recorderSealed(bool) { ++sealedCalls; }
void panelRequested(bool) { ++panelCalls; }
void peripheralsReturned() { ++returnedCalls; }
void entering(int32_t, int32_t, int32_t, int32_t, uint64_t, uint8_t) { ++enteringCalls; }
}
namespace power_management {
enum class LockDomain { I2c };
struct ScopedLock { explicit ScopedLock(LockDomain) {} };
}
namespace waveshare_board::i2c {
bool busy = false, busConfigured = true, busClosed = false, wireEndSucceeds = true;
int busyFailuresRemaining = 0, takes = 0, ends = 0;
int *busMutex = &takes;
constexpr int pdTRUE = 1, TRANSACTION_TIMEOUT_MS = 150;
void ensureMutex() {}
int pdMS_TO_TICKS(int ms) { return ms; }
int xSemaphoreTake(int *, int) {
  if (busy || busyFailuresRemaining > 0) {
    if (busyFailuresRemaining > 0) --busyFailuresRemaining;
    return 0;
  }
  ++takes;
  return pdTRUE;
}
void xSemaphoreGive(int *) { --takes; }
struct {
  bool end() {
    assert(takes == 1 && busClosed);
    ++ends;
    return wireEndSucceeds;
  }
} Wire;
''' + section(bus, "class BusLock", "void logFailure") +
            section(bus, "bool closeForShutdown()", "void configureBus") + r'''
} // namespace waveshare_board::i2c
''' + deep_sleep + power_off + power_shutdown + r'''
bool alwaysTrue() { return true; }
bool alwaysFalse() { return false; }
uint64_t zeroProgress() { return 0; }
enum class ShutdownOutcome { Returned, Slept, Restarted };
ShutdownOutcome runShutdownToCompletion(Power &p) {
  p.configureShutdown(alwaysTrue, alwaysTrue, alwaysTrue, alwaysFalse,
                      alwaysTrue, zeroProgress);
  p.deviceShutdown();
  for (int step = 0; step < 10; ++step) {
    try {
      (void)p.processShutdown();
    } catch (const Slept &) {
      return ShutdownOutcome::Slept;
    } catch (const Restarted &) {
      return ShutdownOutcome::Restarted;
    }
    nowMs += 5U;
  }
  return ShutdownOutcome::Returned;
}
void resetBusAndCounters(bool isBusy, int transientBusy, bool wireOk) {
  using namespace waveshare_board::i2c;
  busy = isBusy;
  busyFailuresRemaining = transientBusy;
  busConfigured = true;
  busClosed = false;
  wireEndSucceeds = wireOk;
  takes = ends = 0;
  totalDelayMs = 0U;
  wakeEnableCalls = deepSleepCalls = espRestarts = 0;
  SPI.endCalls = 0;
  displayPowerManager.requests = displayPowerManager.applies = 0;
  pwr_key_wake::prepareCalls = pwr_key_wake::armCalls = 0;
  ride_diagnostics::deferredNotes = 0;
  ride_diagnostics::deferredStage = 0;
  sleep_audit::sealedCalls = sleep_audit::panelCalls =
      sleep_audit::returnedCalls = sleep_audit::enteringCalls = 0;
}
int main() {
  // 1. Transient BusLock timeout recovers within bounded attempts and sleeps.
  {
    Power p;
    resetBusAndCounters(false, 1, true);
    assert(runShutdownToCompletion(p) == ShutdownOutcome::Slept);
    assert(waveshare_board::i2c::ends == 1 && waveshare_board::i2c::busClosed);
    assert(waveshare_board::i2c::takes == 0);
    assert(sleep_audit::sealedCalls == 1 && sleep_audit::returnedCalls == 1 &&
           sleep_audit::enteringCalls == 1);
    assert(pwr_key_wake::prepareCalls == 1 && pwr_key_wake::armCalls == 1);
    assert(wakeEnableCalls == 1 && deepSleepCalls == 1 && espRestarts == 0);
  }
  // 2. Persistent BusLock timeout: never calls Wire.end(), never sleeps,
  //    never reuses I2C pins for wake, and performs bounded controlled restart
  //    after prior barrier drain.
  {
    Power p;
    resetBusAndCounters(true, 0, true);
    assert(runShutdownToCompletion(p) == ShutdownOutcome::Restarted);
    assert(waveshare_board::i2c::ends == 0 && !waveshare_board::i2c::busClosed);
    assert(sleep_audit::sealedCalls == 1 && sleep_audit::returnedCalls == 0 &&
           sleep_audit::enteringCalls == 0);
    assert(pwr_key_wake::prepareCalls == 1 && pwr_key_wake::armCalls == 0);
    assert(wakeEnableCalls == 0 && deepSleepCalls == 0 && espRestarts == 1);
    assert(ride_diagnostics::deferredNotes == 1 &&
           ride_diagnostics::deferredStage ==
               static_cast<uint8_t>(shutdown_barrier::Stage::Bus));
    assert(totalDelayMs >= shutdown_barrier::kBusRecoveryRestartDelayMs);
  }
  // 3. Wire.end() failure (consecutive boot #2): bus stays closed, Wire.end()
  //    is called once, no sleep or pin reuse, bounded controlled restart #2.
  {
    Power p;
    resetBusAndCounters(false, 0, false);
    assert(runShutdownToCompletion(p) == ShutdownOutcome::Restarted);
    assert(waveshare_board::i2c::ends == 1 && waveshare_board::i2c::busClosed &&
           !waveshare_board::i2c::busConfigured &&
           waveshare_board::i2c::takes == 0);
    assert(sleep_audit::sealedCalls == 1 && sleep_audit::returnedCalls == 0 &&
           sleep_audit::enteringCalls == 0);
    assert(pwr_key_wake::prepareCalls == 1 && pwr_key_wake::armCalls == 0);
    assert(wakeEnableCalls == 0 && deepSleepCalls == 0 && espRestarts == 1);
    assert(ride_diagnostics::deferredNotes == 1 &&
           ride_diagnostics::deferredStage ==
               static_cast<uint8_t>(shutdown_barrier::Stage::Bus));
  }
  // 4. Consecutive failure #3 hits the restart budget: avoids a tight reboot
  //    loop, keeps sleep & pin reuse inhibited, and stays paused on polls.
  {
    Power p;
    resetBusAndCounters(false, 0, false);
    assert(runShutdownToCompletion(p) == ShutdownOutcome::Returned);
    assert(waveshare_board::i2c::ends == 1 && waveshare_board::i2c::busClosed);
    assert(pwr_key_wake::armCalls == 0 && wakeEnableCalls == 0 &&
           deepSleepCalls == 0 && espRestarts == 0);
    assert(ride_diagnostics::deferredNotes == 1 &&
           ride_diagnostics::deferredStage ==
               static_cast<uint8_t>(shutdown_barrier::Stage::Bus));
    for (int extra = 0; extra < 5; ++extra) {
      assert(p.processShutdown());
      assert(espRestarts == 0 && deepSleepCalls == 0 &&
             pwr_key_wake::armCalls == 0);
    }
  }
  // 5. A clean bus release resets the retained restart budget so a later
  //    independent bus-release fault can recover cleanly again.
  {
    Power clean;
    resetBusAndCounters(false, 0, true);
    assert(runShutdownToCompletion(clean) == ShutdownOutcome::Slept);
    Power laterFault;
    resetBusAndCounters(true, 0, true);
    assert(runShutdownToCompletion(laterFault) == ShutdownOutcome::Restarted);
    assert(espRestarts == 1 && deepSleepCalls == 0 &&
           pwr_key_wake::armCalls == 0);
  }
}
''')

    def test_map_read_ordinary_and_cancelled_ownership(self):
        for fault in ("success", "cancel", "buffer", "missing"):
            with self.subTest(fault=fault):
                self.map_allocation_case(fault)

    def map_allocation_case(self, fault):
        reader = section("lib/maps/src/maps.cpp", "Maps::MapBlock *Maps::readMapBlock(String fileName)",
                         "Point16 Maps::MapPoints::operator[]")
        fixture = (Path(__file__).with_name("map_read_allocation_harness.cpp")).read_text()
        self.run_cpp(fixture.replace("// PRODUCTION_READER", MAP_READ_BUFFER + reader),
                     fault, ascii_block=True)


if __name__ == "__main__":
    unittest.main()
