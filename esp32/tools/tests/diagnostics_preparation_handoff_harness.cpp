#include "ride_diagnostics_transfer_policy.hpp"
#include "device_transfer_network_owner.hpp"
#include "ble_link_snapshot.hpp"
#include "disconnected_shutdown_policy.hpp"
#include <atomic>
#include <cassert>
#include <cstdio>
#include <string>
using Storage = ride_diagnostics::transfer_policy::StoragePreparation;
using Seal = ride_diagnostics::transfer_policy::SealPreparation;
using TaskHandle_t = void *;
enum eTaskState { eRunning, eSuspended };
constexpr int pdTRUE = 1, portMAX_DELAY = 0;
static int mutex, task, idleAdmissionMux;
static void portENTER_CRITICAL(int *) {}
static void portEXIT_CRITICAL(int *) {}
static disconnected_shutdown_policy::Link idleShutdownLink;
static void *diagnosticsSessionMutex = &mutex;
static TaskHandle_t diagnosticsSessionStartTaskHandle = &task;
static std::atomic<bool> diagnosticsSessionPreparationComplete{true};
static std::atomic<bool> diagnosticsSessionStartInProgress{true};
static std::atomic<bool> bleSessionSupportsRideDiagnostics{true};
static std::atomic<bool> shutdownWritesClosed{false};
static std::atomic<unsigned> shutdownWritesInFlight{0};
static std::atomic<unsigned> diagnosticsSessionStartGeneration{7};
static std::atomic<unsigned> diagnosticsSessionActiveGeneration{7};
static Storage diagnosticsStorageResult = Storage::ReadyRemovable;
static Seal diagnosticsSealResult = Seal::Ready;
static eTaskState taskState = eRunning;
static unsigned deletes = 0, enables = 0, released = 0;
static unsigned replyDrainBegins = 0;
static bool repliesQuiescent = true;
static unsigned internalFree = 58 * 1024;
eTaskState eTaskGetState(TaskHandle_t handle) { assert(handle == &task); return taskState; }
void vTaskDelete(TaskHandle_t handle) {
  assert(handle == &task && taskState == eSuspended);
  ++deletes; internalFree += 6144;
}
int xSemaphoreTake(void *, int) { return pdTRUE; }
void xSemaphoreGive(void *) {}
static ble_link_snapshot::Link owner = [] {
  ble_link_snapshot::Registry registry;
  auto link = registry.admit(1, 1, 1, false);
  link.role = ble_link_snapshot::Role::Owner;
  link.session = 42;
  return link;
}();
static auto diagnosticsStartRecipient = owner.recipient();
static auto ownerLink() { return owner; }
struct { template<class... T> void printf(const char *, T...) {} void println(const char *) {} } Serial;
namespace device_transfer { struct HttpTransferStatus { bool enabled = false; std::string lastErrorCode; }; }
struct {
  device_transfer::HttpTransferStatus state;
  auto status() { return state; }
  bool setEnabled(bool enabled, const char *) {
    assert(enabled && deletes > 0);
    ++enables;
    const bool admitted = device_transfer::wifiStartupMemoryAboveObservedFailure(
        {internalFree, internalFree, internalFree, internalFree});
    state.enabled = admitted;
    state.lastErrorCode = admitted ? "" : "wifi_memory";
    return admitted;
  }
  void setLastError(const char *code, const char *) { state.lastErrorCode = code; }
} deviceTransferHttp;
namespace ride_diagnostics {
enum class Level { Info, Warning };
bool record(Level, const char *, const char *, const char *) { return true; }
void endTransferSnapshotLease() { ++released; }
}
void cancelDiagnosticsSessionStart() { ++diagnosticsSessionStartGeneration; }
void beginShutdownBleReplyDrain() { ++replyDrainBegins; }
bool pollShutdownBleReplyQuiescence(bool writesQuiescent) {
  return writesQuiescent && repliesQuiescent;
}
// PRODUCTION_FUNCTION
// PRODUCTION_SHUTDOWN
void reset() {
  deletes = enables = released = 0; internalFree = 58 * 1024;
  replyDrainBegins = 0; repliesQuiescent = true;
  taskState = eSuspended; diagnosticsSessionStartTaskHandle = &task;
  diagnosticsSessionPreparationComplete = true; diagnosticsSessionStartInProgress = true;
  diagnosticsSessionStartGeneration = diagnosticsSessionActiveGeneration = 7;
  owner.connected = true;
  owner.session = diagnosticsStartRecipient.session;
  bleSessionSupportsRideDiagnostics = true;
  diagnosticsStorageResult = Storage::ReadyRemovable; diagnosticsSealResult = Seal::Ready;
  deviceTransferHttp.state = {};
  shutdownWritesClosed = false; shutdownWritesInFlight = 0;
  idleShutdownLink = {};
}
int main() {
  processCompletedDiagnosticsSessionStart();
  assert(deletes == 0 && enables == 0 && diagnosticsSessionStartInProgress);
  taskState = eSuspended;
  processCompletedDiagnosticsSessionStart();
  assert(deletes == 1 && enables == 1 && deviceTransferHttp.state.enabled);
  assert(!diagnosticsSessionStartInProgress && released == 0);
  processCompletedDiagnosticsSessionStart(); assert(deletes == 1 && enables == 1);
  reset(); diagnosticsSessionStartGeneration = 8; // Cancelled while sealing.
  processCompletedDiagnosticsSessionStart(); assert(deletes == 1 && enables == 0 && released == 1);
  reset(); owner.connected = false;
  processCompletedDiagnosticsSessionStart(); assert(enables == 0 && released == 1);
  // Same handle, but another session took over during preparation.
  reset(); ++owner.session;
  processCompletedDiagnosticsSessionStart(); assert(enables == 0 && released == 1);
  reset(); diagnosticsSealResult = Seal::FlushFailed;
  processCompletedDiagnosticsSessionStart();
  assert(enables == 0 && released == 1 && deviceTransferHttp.state.lastErrorCode == "diagnostics_flush_failed");
  reset(); internalFree = 32 * 1024; // Reclamation does not waive the actual guard.
  processCompletedDiagnosticsSessionStart();
  assert(enables == 1 && !deviceTransferHttp.state.enabled && released == 1);
  assert(deviceTransferHttp.state.lastErrorCode == "wifi_memory");
  reset(); taskState = eRunning;
  assert(!pollShutdownQuiescence()); // Storage work must finish before shutdown.
  assert(replyDrainBegins == 1);
  assert(deletes == 0 && enables == 0 && diagnosticsSessionStartGeneration == 8);
  taskState = eSuspended;
  repliesQuiescent = false;
  assert(!pollShutdownQuiescence()); // Pending BLE replies must drain before Stage::Drain finishes.
  assert(replyDrainBegins == 1);
  assert(deletes == 1 && enables == 0 && released == 1);
  repliesQuiescent = true;
  assert(pollShutdownQuiescence());
  assert(deletes == 1 && enables == 0 && released == 1);
  // Manual shutdown closes future admission and waits for in-flight link work.
  reset(); taskState = eSuspended;
  assert(idleShutdownLink.reserve(2));
  assert(!pollShutdownQuiescence());
  assert(idleShutdownLink.committed && !idleShutdownLink.reserve(2));
  idleShutdownLink.finishAdmission(true);
  assert(idleShutdownLink.beginDisconnect());
  assert(!pollShutdownQuiescence());
  idleShutdownLink.finishDisconnect(100);
  assert(pollShutdownQuiescence());
}
