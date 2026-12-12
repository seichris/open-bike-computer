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

#include "ble_navigation/ble_link_outbox.hpp"
#define CONFIG_BT_NIMBLE_MAX_CONNECTIONS 2
using ble_link_snapshot::Link;
using ble_link_snapshot::Recipient;
using ble_link_snapshot::Key;
constexpr unsigned kNavigationSubscription = 1, kAuthSubscription = 4,
                   kScreenSubscription = 8, kAutomationSubscription = 2;
constexpr auto kDeferredNotificationCapacity = ble_link_outbox::capacity;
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
struct portMUX_TYPE { int unused = 0; };
#define portMUX_INITIALIZER_UNLOCKED {}
#define portENTER_CRITICAL(mux) (void)(mux)
#define portEXIT_CRITICAL(mux) (void)(mux)

static bool bleSessionAuthenticated = true;
static bool deviceOwnershipReady = true;
static int ownershipLockToken = 1, transportLockToken = 1;
static void *deviceOwnershipMutex = &ownershipLockToken;
static void *notificationTransportMutex = &transportLockToken;
static ble_link_snapshot::Registry links;
static Link ownerLink() { return links.byRole(ble_link_snapshot::Role::Owner); }
static Link writerLink() { return ownerLink(); }
static Link lookupLink(Key key) { return links.find(key); }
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
  uint64_t sessionId(Key link) { return lookupLink(link).session; }
  uint32_t authenticatedRideLeaseGeneration(uint32_t, Key) { return currentLease; }
  bool isSessionAuthenticated(Key) { return bleSessionAuthenticated; }
  bool protectAuthenticatedPayload(device_ownership::AuthenticatedChannel,
                                   const std::string &payload,
                                   std::string &frame, Key) {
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
static NimBLECharacteristic *authCharacteristic = nullptr;
static NimBLECharacteristic *screenConfigurationCharacteristic = nullptr;
static NimBLECharacteristic *mapTransferStatusCharacteristic = &statusCharacteristic;

// --- Extracted firmware --------------------------------------------------
template <typename T> struct StartupConstructed { T value{}; };
static std::atomic<bool> deferredNotificationEventReady{true};
static std::atomic<bool> deferredNotificationEventPending{false};
static std::atomic<uint32_t> deferredNotificationDrops{0};
@QUEUE@
@ENQUEUE@
static_assert(kDeferredNotificationBytes == ble_link_outbox::payloadBytes);
@ADMISSION@
static bool notifyAuthenticatedNavigation(
    NimBLECharacteristic *, const uint8_t *, size_t,
    NotificationKind = NotificationKind::Control, Recipient = {});
@WRAPPERS@
@DEFERRED@

#include "ble_navigation/map_transfer_status_chunk_session.hpp"
#include "ble_navigation/transfer_control_dispatch.hpp"
static map_transfer_status_protocol::ChunkTransmission pendingDeviceTransferStatusChunks;
static Recipient pendingDeviceTransferStatusRecipient{};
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
  lockAvailable = true;
  lockAttempts = 0;
  whileTakingLock = nullptr;
  links = {};
  const auto ready = links.admit(1, 0, 100, true);
  assert(links.setSession(ready, ble_link_snapshot::Role::Owner, session, 0));
  notificationQueues = {};
  deferredNotificationDrops = 0;
  ride_diagnostics::records.clear();
  pendingRideAcknowledgement = {};
}

// The first notification fails (lock busy inside the NimBLE callback), so
// the acknowledgement waits for the loop task.
static void pendOldAcknowledgement(uint32_t lease) {
  lockAvailable = false;
  notifyRideDeliveryAcknowledgement(acknowledgement(lease));
  lockAvailable = true;
  assert(notificationQueues.depth() == 0);
  assert(pendingRideAcknowledgement.pending);
}

static bool lastRecordIs(const char *phase) {
  return !ride_diagnostics::records.empty() &&
         ride_diagnostics::records.back().find(
             std::string("\"phase\":\"") + phase + "\"") != std::string::npos;
}

static DeferredNotification drainOne() {
  assert(notificationQueues.depth() > 0);
  DeferredNotification packet;
  assert(notificationQueues.next(packet));
  assert(links.owns(packet.recipient));
  notificationQueues.complete(packet, true, false);
  return packet;
}

static void statusBurst(bool competingControl) {
  reset(5, 3);
  const auto chunkBytes = map_transfer_status_protocol::chunkPayloadBytes(293);
  pendingDeviceTransferStatusRecipient = ownerLink().recipient();
  assert(pendingDeviceTransferStatusChunks.beginStable(std::string(2106, 'x'), chunkBytes));
  assert(pendingDeviceTransferStatusChunks.chunkCount() == 17);
  pumpPendingDeviceTransferStatusChunks();
  assert(notificationQueues.depth() == kDeferredNotificationCapacity - 1);
  // Even a producer that observed free space before another enqueue must yield.
  const uint8_t control = 42;
  assert(!enqueueDeferredNotification(mapTransferStatusCharacteristic, ownerLink(), &control, 1,
                                      NotificationKind::Bulk));
  if (competingControl)
    assert(notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, &control, 1));
  notifyRideDeliveryAcknowledgement(acknowledgement(3));
  assert(notificationQueues.depth() == kDeferredNotificationCapacity);
  assert(deferredNotificationAvailableCapacity() == 0);
  for (int i = 0; i < 10; ++i) resendPendingRideAcknowledgement();
  assert(pendingRideAcknowledgement.pending == competingControl);
  assert(pendingRideAcknowledgement.attempts == 0);
  assert(deferredNotificationDrops == (competingControl ? 1U : 0U));
  int status = 0, replies = 0, controls = 0;
  for (int i = 0; i < 30 && notificationQueues.depth(); ++i) {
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
  assert(notificationQueues.depth() == kDeferredNotificationCapacity - 1);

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
  assert(notificationQueues.depth() == 0 && "a stale acknowledgement never enters the new session");
  assert(!pendingRideAcknowledgement.pending && "the fenced acknowledgement is retired");
  assert(lastRecordIs("fenced"));
  const int attemptsAfterFence = lockAttempts;
  resendPendingRideAcknowledgement();
  assert(lockAttempts == attemptsAfterFence && notificationQueues.depth() == 0);
  // The new session's own notifications still pass.
  const uint8_t fresh[] = {1, 2, 3};
  assert(notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, fresh, 3));
  assert(notificationQueues.depth() == 1 && protectedSession == 6 && protectedLease == 4);

  // The lease alone is replaced on the same link.
  reset(7, 3);
  pendOldAcknowledgement(3);
  whileTakingLock = [] { currentLease = 5; };
  resendPendingRideAcknowledgement();
  assert(notificationQueues.depth() == 0 && !pendingRideAcknowledgement.pending);
  assert(lastRecordIs("fenced"));

  // Nothing changed: the original acknowledgement is resent once.
  reset(8, 2);
  pendOldAcknowledgement(2);
  resendPendingRideAcknowledgement();
  assert(notificationQueues.depth() == 1 && protectedSession == 8 && protectedLease == 2);
  uint8_t expected[ride_delivery_protocol::ACK_SIZE]{};
  assert(ride_delivery_protocol::encodeAcknowledgement(
             acknowledgement(2), expected, sizeof(expected)) ==
         ride_delivery_protocol::ACK_SIZE);
  const auto delivered = drainOne();
  assert(delivered.length == sizeof(expected));
  assert(std::memcmp(delivered.payload, expected, sizeof(expected)) == 0);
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
  assert(notificationQueues.depth() == 0);

  // An unauthenticated session is never sent to, and the session that
  // follows it cannot receive the old acknowledgement either.
  reset(10, 7);
  pendOldAcknowledgement(7);
  bleSessionAuthenticated = false;
  resendPendingRideAcknowledgement();
  assert(notificationQueues.depth() == 0 && pendingRideAcknowledgement.pending);
  bleSessionAuthenticated = true;
  ridePayloadGeneration = 11;
  resendPendingRideAcknowledgement();
  assert(notificationQueues.depth() == 0 && !pendingRideAcknowledgement.pending);
  assert(lastRecordIs("fenced"));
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
                            marked(text, "deferred ride acknowledgement")))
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
