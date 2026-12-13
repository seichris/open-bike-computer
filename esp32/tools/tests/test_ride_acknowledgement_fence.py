"""Compile the firmware's deferred ride-acknowledgement resend on the host and
cross a session or lease boundary while an old acknowledgement is pending.

The real queue, admission, device status pump and resend blocks are
linked against stubs. The ownership-lock stub can replace the session or lease
at the instant the lock is granted, which is the race a check outside the lock
cannot see: the stale acknowledgement must be retired, never queued into the
new session.
"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = next(p for p in Path(__file__).resolve().parents
            if (p / "esp32/lib").is_dir()) / "esp32"
SOURCE = ROOT / "lib/ble_navigation/ble_navigation.cpp"


def marked(text, name):
    begin = f"// BEGIN {name}"
    end = f"// END {name}"
    first = text.index(begin)
    return text[first:text.index(end, first) + len(end)]


FIXTURE = r'''
#include <atomic>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <string>
#include <vector>

#include "ble_navigation/ride_command_admission.hpp"
#include "ble_navigation/ride_delivery_protocol.hpp"

// --- Stubs for the firmware environment ---------------------------------
struct NimBLECharacteristic {};
namespace device_ownership {
enum class AuthenticatedChannel { Navigation };
}
using TickType_t = int;
constexpr int pdTRUE = 1;
constexpr int pdMS_TO_TICKS(int ms) { return ms; }
constexpr uint16_t BLE_HS_CONN_HANDLE_NONE = 0xFFFF;
struct portMUX_TYPE { int unused = 0; };
#define portMUX_INITIALIZER_UNLOCKED {}
#define portENTER_CRITICAL(mux) (void)(mux)
#define portEXIT_CRITICAL(mux) (void)(mux)

static std::atomic<bool> bleSessionAuthenticated{true};
static bool deviceOwnershipReady = true;
static int ownershipLockToken = 1, transportLockToken = 1;
static void *deviceOwnershipMutex = &ownershipLockToken;
static void *notificationTransportMutex = &transportLockToken;
static uint16_t activeConnHandle = 1;
static struct {
  bool connected = true;
  bool isConnected() const { return connected; }
} bleNavServer;
static std::atomic<uint32_t> ridePayloadGeneration{5};
static uint32_t currentLease = 3;
static bool lockAvailable = true;
static int lockAttempts = 0;
// Runs while the lock is being granted: another task replacing the session
// or lease after the caller's last look, before the admission check.
static std::function<void()> whileTakingLock;

static int xSemaphoreTake(void *, int) {
  ++lockAttempts;
  if (whileTakingLock) {
    auto replace = whileTakingLock;
    whileTakingLock = nullptr;
    replace();
  }
  return lockAvailable ? pdTRUE : 0;
}
static void xSemaphoreGive(void *) {}
static bool isNimbleCallbackContext() { return false; }
static uint32_t now = 1000;
static uint32_t millis() { return now; }
static uint32_t protectedSession, protectedLease;

struct OwnershipStub {
  uint32_t authenticatedRideLeaseGeneration(uint32_t) { return currentLease; }
  bool isSessionAuthenticated() { return bleSessionAuthenticated; }
  bool protectAuthenticatedPayload(device_ownership::AuthenticatedChannel,
                                   const std::string &payload,
                                   std::string &frame) {
    protectedSession = ridePayloadGeneration.load();
    protectedLease = currentLease;
    frame = payload;
    return true;
  }
} deviceOwnership;

namespace ride_diagnostics {
enum class Level { Info, Warning };
static std::vector<std::string> records;
static bool record(Level, const char *, const char *event, const char *fields) {
  records.push_back(std::string(event) + " " + fields);
  return true;
}
}  // namespace ride_diagnostics

struct SerialStub {
  void println(const char *) {}
  template <typename... Args> void printf(const char *, Args...) {}
} Serial;
namespace ui_scheduler {
enum class WakeReason { Ble };
static void notify(WakeReason) {}
}  // namespace ui_scheduler
static NimBLECharacteristic statusCharacteristic;
static NimBLECharacteristic *mapTransferStatusCharacteristic = &statusCharacteristic;

// --- Extracted firmware --------------------------------------------------
template <typename T> struct StartupConstructed { T value{}; };
static std::atomic<bool> deferredNotificationEventReady{true};
static std::atomic<bool> deferredNotificationEventPending{false};
static std::atomic<bool> deferredNotificationEventScheduled{false};
static std::atomic<uint32_t> deferredNotificationDrops{0};
static std::atomic<bool> screenConfigurationResetRequested{false};
static bool screenActivationResultPending = false;
static bool screenConfigurationAckPending = false;
static std::atomic<bool> shutdownWritesClosed{false};
static bool scheduleSetsEventScheduled = false;
static int scheduleDeferredCalls = 0;
static int processDiagnosticsCalls = 0;
static int drainProbeCalls = 0;
static int superviseAdvertisingCalls = 0;
static void processCompletedDiagnosticsSessionStart() { ++processDiagnosticsCalls; }
static void drainProbeRecords() { ++drainProbeCalls; }
static void superviseAdvertising(bool) { ++superviseAdvertisingCalls; }
static void scheduleDeferredNotificationEvent() {
  if (deferredNotificationEventReady.load(std::memory_order_acquire) &&
      deferredNotificationEventPending.load(std::memory_order_acquire) &&
      !deferredNotificationEventScheduled.load(std::memory_order_acquire)) {
    ++scheduleDeferredCalls;
    if (scheduleSetsEventScheduled) {
      deferredNotificationEventScheduled.store(true, std::memory_order_release);
    }
  }
}
@QUEUE@
@ENQUEUE@
@ADMISSION@
static bool notifyAuthenticatedNavigation(
    NimBLECharacteristic *, const uint8_t *, size_t,
    NotificationKind = NotificationKind::Control);
@WRAPPERS@
static void pumpScreenConfigurationControlReplies() {
  const uint8_t reply[] = {0xA5};
  if (screenActivationResultPending &&
      deferredNotificationAvailableCapacity(NotificationKind::Control) > 0 &&
      notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, reply,
                                    sizeof(reply))) {
    screenActivationResultPending = false;
  }
  if (screenConfigurationAckPending &&
      deferredNotificationAvailableCapacity(NotificationKind::Control) > 0 &&
      notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, reply,
                                    sizeof(reply))) {
    screenConfigurationAckPending = false;
  }
}
@DEFERRED@
@SHUTDOWN_QUIESCENCE@
static void bleNavServerProcessHead() {
  const bool connected = bleNavServer.connected;
@PROCESS_SHUTDOWN_GUARD@
}

#include "ble_navigation/map_transfer_status_chunk_session.hpp"
#include "ble_navigation/transfer_control_dispatch.hpp"
static map_transfer_status_protocol::ChunkTransmission pendingDeviceTransferStatusChunks;
static std::atomic<bool> pendingDeviceTransferStatusContinuation{false};
static bool pendingDeviceTransferStatusRefresh = false;
static void queueTransferControl(ble_transfer::Action, uint8_t) { assert(false); }
@PUMP@

// --- Scenarios ------------------------------------------------------------
static ride_delivery_protocol::Acknowledgement acknowledgement(uint32_t lease) {
  ride_delivery_protocol::Acknowledgement value{};
  value.type = ride_delivery_protocol::CommandType::WorkoutState;
  value.result = ride_delivery_protocol::Result::Success;
  value.commandId.fill(0x5A);
  value.stateGeneration = 9;
  value.leaseGeneration = lease;
  return value;
}

static void reset(uint32_t session, uint32_t lease) {
  ridePayloadGeneration = session;
  currentLease = lease;
  bleSessionAuthenticated = true;
  bleNavServer.connected = true;
  activeConnHandle = 1;
  lockAvailable = true;
  lockAttempts = 0;
  whileTakingLock = nullptr;
  deferredNotificationHead = deferredNotificationTail = deferredNotificationCount = 0;
  deferredNotificationEventPending = false;
  deferredNotificationEventScheduled = false;
  deferredNotificationDrops = 0;
  screenConfigurationResetRequested = false;
  screenActivationResultPending = false;
  screenConfigurationAckPending = false;
  shutdownWritesClosed = false;
  scheduleSetsEventScheduled = false;
  scheduleDeferredCalls = 0;
  processDiagnosticsCalls = 0;
  drainProbeCalls = 0;
  superviseAdvertisingCalls = 0;
  beginShutdownBleReplyDrain();
  ride_diagnostics::records.clear();
  pendingRideAcknowledgement = {};
}

// The first notification fails (lock busy inside the NimBLE callback), so
// the acknowledgement waits for the loop task.
static void pendOldAcknowledgement(uint32_t lease) {
  lockAvailable = false;
  notifyRideDeliveryAcknowledgement(acknowledgement(lease));
  lockAvailable = true;
  assert(deferredNotificationCount == 0);
  assert(pendingRideAcknowledgement.pending);
}

static bool lastRecordIs(const char *phase) {
  return !ride_diagnostics::records.empty() &&
         ride_diagnostics::records.back().find(
             std::string("\"phase\":\"") + phase + "\"") != std::string::npos;
}

static DeferredNotification drainOne() {
  assert(deferredNotificationCount > 0);
  auto packet = deferredNotifications[deferredNotificationHead];
  deferredNotificationHead = (deferredNotificationHead + 1) % kDeferredNotificationCapacity;
  --deferredNotificationCount;
  return packet;
}

static void statusBurst(bool competingControl) {
  reset(5, 3);
  const auto chunkBytes = map_transfer_status_protocol::chunkPayloadBytes(293);
  assert(pendingDeviceTransferStatusChunks.beginStable(std::string(2106, 'x'), chunkBytes));
  assert(pendingDeviceTransferStatusChunks.chunkCount() == 17);
  pumpPendingDeviceTransferStatusChunks();
  assert(deferredNotificationCount == kDeferredNotificationCapacity - 1);
  // Even a producer that observed free space before another enqueue must yield.
  const uint8_t control = 42;
  assert(!enqueueDeferredNotification(mapTransferStatusCharacteristic, 1, &control, 1,
                                      NotificationKind::Bulk));
  if (competingControl)
    assert(notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, &control, 1));
  notifyRideDeliveryAcknowledgement(acknowledgement(3));
  assert(deferredNotificationCount == kDeferredNotificationCapacity);
  assert(deferredNotificationAvailableCapacity() == 0);
  for (int i = 0; i < 10; ++i) resendPendingRideAcknowledgement();
  assert(pendingRideAcknowledgement.pending == competingControl);
  assert(pendingRideAcknowledgement.attempts == 0);
  assert(deferredNotificationDrops == (competingControl ? 1U : 0U));
  int status = 0, replies = 0, controls = 0;
  for (int i = 0; i < 30 && deferredNotificationCount; ++i) {
    auto packet = drainOne();
    if (packet.length == 1) {
      assert(packet.payload[0] == control && status == 7);
      ++controls;
    } else if (std::memcmp(packet.payload, "DSTC", 4) == 0) {
      assert(packet.payload[5] == status);
      ++status;
    } else {
      assert(packet.length == ride_delivery_protocol::ACK_SIZE && status == 7);
      ++replies;
    }
    pumpPendingDeviceTransferStatusChunks();
    resendPendingRideAcknowledgement();
  }
  assert(status == 17 && replies == 1 && controls == int(competingControl));
  assert(!pendingRideAcknowledgement.pending && !pendingDeviceTransferStatusChunks.active());
  assert(!competingControl || lastRecordIs("resent"));
}

int main() {
  statusBurst(false);
  statusBurst(true);

  // A lease change while waiting still fences the pending reply when space returns.
  reset(5, 3);
  const uint8_t control = 42;
  for (int i = 0; i < kDeferredNotificationCapacity; ++i)
    assert(notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, &control, 1));
  notifyRideDeliveryAcknowledgement(acknowledgement(3));
  assert(lastRecordIs("queue_failed"));
  assert(ride_diagnostics::records.back().find("\"queueDepth\":8") != std::string::npos);
  resendPendingRideAcknowledgement();
  assert(pendingRideAcknowledgement.pending);
  ++currentLease;
  drainOne();
  resendPendingRideAcknowledgement();
  assert(!pendingRideAcknowledgement.pending && lastRecordIs("fenced"));
  assert(deferredNotificationCount == kDeferredNotificationCapacity - 1);

  // No drain at all. Check deadline math across the 32-bit clock wrap.
  reset(5, 3);
  now = UINT32_MAX - 100;
  for (int i = 0; i < kDeferredNotificationCapacity; ++i)
    assert(notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, &control, 1));
  notifyRideDeliveryAcknowledgement(acknowledgement(3));
  now += kRideAcknowledgementWaitMs - 1;
  resendPendingRideAcknowledgement();
  assert(pendingRideAcknowledgement.pending);
  ++now;
  resendPendingRideAcknowledgement();
  assert(!pendingRideAcknowledgement.pending && lastRecordIs("expired"));
  assert(deferredNotificationDrops == 1);

  // A new link and lease replace the old ones between the loop's last look
  // and the lock that admits the notification.
  reset(5, 3);
  pendOldAcknowledgement(3);
  whileTakingLock = [] { ridePayloadGeneration = 6; currentLease = 4; };
  resendPendingRideAcknowledgement();
  assert(deferredNotificationCount == 0 && "a stale acknowledgement never enters the new session");
  assert(!pendingRideAcknowledgement.pending && "the fenced acknowledgement is retired");
  assert(lastRecordIs("fenced"));
  const int attemptsAfterFence = lockAttempts;
  resendPendingRideAcknowledgement();
  assert(lockAttempts == attemptsAfterFence && deferredNotificationCount == 0);
  // The new session's own notifications still pass.
  const uint8_t fresh[] = {1, 2, 3};
  assert(notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, fresh, 3));
  assert(deferredNotificationCount == 1 && protectedSession == 6 && protectedLease == 4);

  // The lease alone is replaced on the same link.
  reset(7, 3);
  pendOldAcknowledgement(3);
  whileTakingLock = [] { currentLease = 5; };
  resendPendingRideAcknowledgement();
  assert(deferredNotificationCount == 0 && !pendingRideAcknowledgement.pending);
  assert(lastRecordIs("fenced"));

  // Nothing changed: the original acknowledgement is resent once.
  reset(8, 2);
  pendOldAcknowledgement(2);
  resendPendingRideAcknowledgement();
  assert(deferredNotificationCount == 1 && protectedSession == 8 && protectedLease == 2);
  uint8_t expected[ride_delivery_protocol::ACK_SIZE]{};
  assert(ride_delivery_protocol::encodeAcknowledgement(
             acknowledgement(2), expected, sizeof(expected)) ==
         ride_delivery_protocol::ACK_SIZE);
  assert(deferredNotifications[0].length == sizeof(expected));
  assert(std::memcmp(deferredNotifications[0].payload, expected, sizeof(expected)) == 0);
  assert(!pendingRideAcknowledgement.pending && lastRecordIs("resent"));

  // A busy lock is retried a bounded number of times, then dropped.
  reset(9, 6);
  pendOldAcknowledgement(6);
  lockAvailable = false;
  resendPendingRideAcknowledgement();
  resendPendingRideAcknowledgement();
  assert(pendingRideAcknowledgement.pending);
  resendPendingRideAcknowledgement();
  assert(!pendingRideAcknowledgement.pending && lastRecordIs("dropped"));
  assert(deferredNotificationCount == 0);

  // An unauthenticated session is never sent to, and the session that
  // follows it cannot receive the old acknowledgement either.
  reset(10, 7);
  pendOldAcknowledgement(7);
  bleSessionAuthenticated = false;
  resendPendingRideAcknowledgement();
  assert(deferredNotificationCount == 0 && pendingRideAcknowledgement.pending);
  bleSessionAuthenticated = true;
  ridePayloadGeneration = 11;
  resendPendingRideAcknowledgement();
  assert(deferredNotificationCount == 0 && !pendingRideAcknowledgement.pending);
  assert(lastRecordIs("fenced"));

  // Shutdown quiescence drains deferred notifications, pending ride ACKs, and
  // screen-configuration control replies before permitting Stage::Drain exit.
  reset(12, 8);
  now = 5000;
  for (int i = 0; i < kDeferredNotificationCapacity; ++i)
    assert(notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, &control, 1));
  notifyRideDeliveryAcknowledgement(acknowledgement(8));
  screenActivationResultPending = true;
  screenConfigurationAckPending = true;
  assert(pendingRideAcknowledgement.pending);
  assert(!pollShutdownBleReplyQuiescence(false));
  assert(scheduleDeferredCalls > 0);
  // Queue full: poll keeps scheduling drain without burning ACK retries.
  assert(!pollShutdownBleReplyQuiescence(true));
  assert(pendingRideAcknowledgement.pending && pendingRideAcknowledgement.attempts == 0);
  assert(screenActivationResultPending && screenConfigurationAckPending);
  // Drain 3 slots: both screen-config replies and the ride ACK enqueue into the FIFO.
  drainOne();
  drainOne();
  drainOne();
  assert(!pollShutdownBleReplyQuiescence(true));
  assert(!screenActivationResultPending && !screenConfigurationAckPending);
  assert(!pendingRideAcknowledgement.pending && lastRecordIs("resent"));
  assert(deferredNotificationCount == kDeferredNotificationCapacity);
  while (deferredNotificationCount > 0) {
    assert(!pollShutdownBleReplyQuiescence(true));
    drainOne();
  }
  // An active host drain event still holds quiescence until it finishes.
  deferredNotificationEventScheduled = true;
  assert(!pollShutdownBleReplyQuiescence(true));
  deferredNotificationEventScheduled = false;
  assert(pollShutdownBleReplyQuiescence(true));

  // Stalled peer: bounded drain retires undrainable replies after timeout
  // (including across 32-bit millis() wrap), well inside the 5 s drain barrier.
  reset(13, 9);
  now = UINT32_MAX - 500;
  for (int i = 0; i < kDeferredNotificationCapacity; ++i)
    assert(notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, &control, 1));
  notifyRideDeliveryAcknowledgement(acknowledgement(9));
  assert(!pollShutdownBleReplyQuiescence(true));
  now += kRideAcknowledgementWaitMs;
  assert(!pollShutdownBleReplyQuiescence(true));
  assert(!pendingRideAcknowledgement.pending && lastRecordIs("expired"));
  assert(deferredNotificationCount == kDeferredNotificationCapacity);
  now += kShutdownBleReplyDrainTimeoutMs - kRideAcknowledgementWaitMs - 1;
  assert(!pollShutdownBleReplyQuiescence(true));
  ++now;
  deferredNotificationEventScheduled = true;
  assert(!pollShutdownBleReplyQuiescence(true));
  deferredNotificationEventScheduled = false;
  assert(pollShutdownBleReplyQuiescence(true));
  assert(deferredNotificationCount == 0);

  // Disconnecting mid-drain retires pending replies immediately.
  reset(14, 10);
  now = 10000;
  pendOldAcknowledgement(10);
  assert(notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, &control, 1));
  screenConfigurationAckPending = true;
  assert(!pollShutdownBleReplyQuiescence(true));
  bleNavServer.connected = false;
  activeConnHandle = BLE_HS_CONN_HANDLE_NONE;
  bleSessionAuthenticated = false;
  assert(pollShutdownBleReplyQuiescence(true));
  assert(!pendingRideAcknowledgement.pending && !screenConfigurationAckPending &&
         deferredNotificationCount == 0);

  // Connected but unauthenticated (e.g. UNPAIRED2 receipt queued after UNPAIR):
  // clears authenticated retries while still draining queued notifications.
  reset(15, 11);
  now = 20000;
  pendOldAcknowledgement(11);
  assert(notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, &control, 1));
  screenActivationResultPending = true;
  bleSessionAuthenticated = false;
  assert(!pollShutdownBleReplyQuiescence(true));
  assert(!pendingRideAcknowledgement.pending && !screenActivationResultPending);
  assert(deferredNotificationCount == 1);
  drainOne();
  assert(pollShutdownBleReplyQuiescence(true));

  // SLP-6 regression: BLENavigationServer::process() interleaved with
  // pollShutdownBleReplyQuiescence(true) after drain timeout must not re-arm
  // scheduleDeferredNotificationEvent() or resend pending ride ACKs once
  // shutdownWritesClosed is set.
  reset(16, 12);
  now = 30000;
  scheduleSetsEventScheduled = true;
  shutdownWritesClosed = true;
  assert(notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, &control, 1));
  assert(!pollShutdownBleReplyQuiescence(true));
  assert(deferredNotificationEventScheduled.load(std::memory_order_acquire));
  now += kShutdownBleReplyDrainTimeoutMs;
  const int callsAtTimeout = scheduleDeferredCalls;
  // In-flight host drain still holds quiescence without scheduling another.
  assert(!pollShutdownBleReplyQuiescence(true));
  assert(scheduleDeferredCalls == callsAtTimeout);
  // NimBLE finishes deferredNotificationEventHandler() after a Retry result:
  // pending stays true, scheduled clears to false, WakeReason::Ble runs process().
  deferredNotificationEventPending = true;
  deferredNotificationEventScheduled = false;
  bleNavServerProcessHead();
  assert(processDiagnosticsCalls == 1 && drainProbeCalls == 1);
  assert(superviseAdvertisingCalls == 0);
  assert(scheduleDeferredCalls == callsAtTimeout);
  assert(!deferredNotificationEventScheduled.load(std::memory_order_acquire));
  // Next poll sees no scheduled host event, retires the queue, and succeeds.
  assert(pollShutdownBleReplyQuiescence(true));
  assert(deferredNotificationCount == 0);
  assert(!deferredNotificationEventPending.load(std::memory_order_acquire));
  assert(!deferredNotificationEventScheduled.load(std::memory_order_acquire));
  assert(scheduleDeferredCalls == callsAtTimeout);

  // During shutdown, BLENavigationServer::process() also does not invoke
  // resendPendingRideAcknowledgement(); outside shutdown it still runs normally.
  reset(17, 13);
  pendOldAcknowledgement(13);
  shutdownWritesClosed = true;
  bleNavServerProcessHead();
  assert(pendingRideAcknowledgement.pending && deferredNotificationCount == 0);
  assert(superviseAdvertisingCalls == 0 && scheduleDeferredCalls == 0);
  shutdownWritesClosed = false;
  bleNavServerProcessHead();
  assert(!pendingRideAcknowledgement.pending && deferredNotificationCount == 1);
  assert(superviseAdvertisingCalls == 1 &&
         deferredNotificationEventPending.load(std::memory_order_acquire));
  bleNavServerProcessHead();
  assert(scheduleDeferredCalls == 1);

  // SLP-6 regression: disconnecting while a host drain event is in flight
  // must wait without setting deferredNotificationEventPending or rescheduling,
  // then retire the queue once the host event finishes.
  reset(18, 14);
  now = 40000;
  scheduleSetsEventScheduled = true;
  shutdownWritesClosed = true;
  pendOldAcknowledgement(14);
  assert(notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, &control, 1));
  screenConfigurationAckPending = true;
  assert(!pollShutdownBleReplyQuiescence(true));
  assert(deferredNotificationEventScheduled.load(std::memory_order_acquire));
  // Peer disconnects while the host event is running (pending cleared at entry).
  bleNavServer.connected = false;
  activeConnHandle = BLE_HS_CONN_HANDLE_NONE;
  bleSessionAuthenticated = false;
  deferredNotificationEventPending = false;
  const int callsBeforeDisconnectPoll = scheduleDeferredCalls;
  assert(!pollShutdownBleReplyQuiescence(true));
  assert(!pendingRideAcknowledgement.pending && !screenConfigurationAckPending);
  assert(deferredNotificationCount > 0);
  assert(!deferredNotificationEventPending.load(std::memory_order_acquire));
  assert(scheduleDeferredCalls == callsBeforeDisconnectPoll);
  // Host event finishes leaving pending=true; interleaved process() does not re-arm.
  deferredNotificationEventPending = true;
  deferredNotificationEventScheduled = false;
  bleNavServerProcessHead();
  assert(scheduleDeferredCalls == callsBeforeDisconnectPoll);
  assert(!deferredNotificationEventScheduled.load(std::memory_order_acquire));
  // Next poll retires the queue immediately and reports quiescence.
  assert(pollShutdownBleReplyQuiescence(true));
  assert(deferredNotificationCount == 0);
  assert(!deferredNotificationEventPending.load(std::memory_order_acquire));
  assert(!deferredNotificationEventScheduled.load(std::memory_order_acquire));
  assert(scheduleDeferredCalls == callsBeforeDisconnectPoll);
  return 0;
}
'''


class RideAcknowledgementFenceTests(unittest.TestCase):
    def test_stale_acknowledgement_never_enters_a_new_session(self):
        text = SOURCE.read_text()
        fixture = (FIXTURE
                   .replace("@QUEUE@", marked(text, "deferred notification queue"))
                   .replace("@ENQUEUE@", marked(text, "deferred notification enqueue"))
                   .replace("@PUMP@", marked(text, "device transfer status pump"))
                   .replace("@WRAPPERS@", marked(text, "authenticated notification wrappers"))
                   .replace("@ADMISSION@",
                            marked(text, "authenticated notification admission"))
                   .replace("@DEFERRED@",
                            marked(text, "deferred ride acknowledgement"))
                   .replace("@SHUTDOWN_QUIESCENCE@",
                            marked(text, "shutdown reply quiescence"))
                   .replace("@PROCESS_SHUTDOWN_GUARD@",
                            marked(text, "ble process shutdown guard")))
        compiler = shutil.which("c++")
        self.assertIsNotNone(compiler, "a host C++ compiler is required")
        with tempfile.TemporaryDirectory(prefix="ride-ack-fence-") as directory:
            unit = Path(directory) / "fence.cpp"
            binary = Path(directory) / "fence"
            unit.write_text(fixture)
            subprocess.run([compiler, "-std=c++17", "-Wall", "-Wextra", "-Werror",
                            "-Wno-unused-function", "-fsanitize=address,undefined",
                            "-fno-sanitize-recover=all", "-I", str(ROOT / "lib"),
                            str(unit), "-o", str(binary)], check=True)
            result = subprocess.run([str(binary)], capture_output=True,
                                    text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
