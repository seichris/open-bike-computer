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
#include <new>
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

static std::atomic<bool> bleSessionAuthenticated{true};
static bool deviceOwnershipReady = true;
static int ownershipLockToken = 1, transportLockToken = 1;
static void *deviceOwnershipMutex = &ownershipLockToken;
static void *notificationTransportMutex = &transportLockToken;
static ble_link_snapshot::Registry links;
static Link ownerLink() { return links.byRole(ble_link_snapshot::Role::Owner); }
static Link writerLink() { return links.writer(); }
static Link lookupLink(Key key) { return links.find(key); }
static struct {
  bool connected = true;
  bool isConnected() const { return connected; }
} bleNavServer;
static std::atomic<uint32_t> ridePayloadGeneration{5};
static uint32_t currentLease = 3;
static bool lockAvailable = true;
static bool failProtection = false;
static int locks = 0;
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
  if (lockAvailable) assert(++locks == 1);
  return lockAvailable ? pdTRUE : 0;
}
static void xSemaphoreGive(void *) { assert(--locks == 0); }
static bool isNimbleCallbackContext() { return false; }
static uint32_t now = 1000;
static uint32_t millis() { return now; }
static uint32_t protectedSession, protectedLease;
static Key protectedLink;
static int protectCalls = 0;

struct OwnershipStub {
  uint64_t sessionId(Key link) { return lookupLink(link).session; }
  uint32_t authenticatedRideLeaseGeneration(uint32_t, Key link) {
    return lookupLink(link).writer ? currentLease : 0;
  }
  bool isSessionAuthenticated(Key link) {
    return bleSessionAuthenticated && lookupLink(link).signedIn();
  }
  bool protectAuthenticatedPayload(device_ownership::AuthenticatedChannel,
                                   const std::string &payload,
                                   std::string &frame, Key link) {
    if (failProtection) throw std::bad_alloc();
    protectedSession = ridePayloadGeneration.load();
    protectedLease = currentLease;
    protectedLink = link;
    ++protectCalls;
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

static struct { bool workerRetiring() const { return false; } } deviceTransferHttp;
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
static_assert(kDeferredNotificationBytes == ble_link_outbox::payloadBytes);
@ADMISSION@
static bool notifyAuthenticatedNavigation(
    NimBLECharacteristic *, const uint8_t *, size_t,
    NotificationKind = NotificationKind::Control, Recipient = {});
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

static void resetCommon(uint32_t session, uint32_t lease) {
  ridePayloadGeneration = session;
  currentLease = lease;
  bleSessionAuthenticated = true;
  bleNavServer.connected = true;
  lockAvailable = true;
  failProtection = false;
  assert(locks == 0);
  lockAttempts = 0;
  protectCalls = 0;
  protectedLink = {};
  whileTakingLock = nullptr;
  links = {};
  notificationQueues = {};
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

static void reset(uint32_t session, uint32_t lease) {
  resetCommon(session, lease);
  const auto ready = links.admit(1, 0, 100, true);
  assert(links.setSession(ready, ble_link_snapshot::Role::Owner, session, 0));
  links.setWriter(ready);
}

static Link resetWatchOnly(uint32_t session, uint32_t lease) {
  resetCommon(session, lease);
  const auto watch = links.admit(2, 0, 200, false);
  assert(links.setSession(watch, ble_link_snapshot::Role::Watch, session, 0));
  links.setWriter(watch);
  assert(!ownerLink().connected && writerLink() == watch);
  return links.find(watch);
}

static void resetTwoLinkWatchWriter(uint32_t ownerSession, uint32_t watchSession,
                                    uint32_t lease, Link &ownerOut, Link &watchOut) {
  resetCommon(watchSession, lease);
  const auto owner = links.admit(1, 0, 100, true);
  assert(links.setSession(owner, ble_link_snapshot::Role::Owner, ownerSession, 0));
  const auto watch = links.admit(2, 0, 200, true);
  assert(links.setSession(watch, ble_link_snapshot::Role::Watch, watchSession, 0));
  links.setWriter(watch);
  ownerOut = links.find(owner);
  watchOut = links.find(watch);
  assert(ownerLink() == ownerOut && writerLink() == watchOut);
}

// The first notification fails (lock busy inside the NimBLE callback), so
// the acknowledgement waits for the loop task.
static void pendOldAcknowledgement(uint32_t lease) {
  const uint8_t depthBefore = notificationQueues.depth();
  lockAvailable = false;
  notifyRideDeliveryAcknowledgement(acknowledgement(lease));
  lockAvailable = true;
  assert(notificationQueues.depth() == depthBefore);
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
  const uint8_t bulkLimit = NotificationQueues::limit(NotificationKind::Bulk);
  assert(bulkLimit == kDeferredNotificationCapacity -
                          ble_notification_dispatch_policy::kControlReplyReserve);
  assert(notificationQueues.depth() == bulkLimit);
  // Even a producer that observed free space before another enqueue must yield.
  const uint8_t control = 42;
  assert(!enqueueDeferredNotification(mapTransferStatusCharacteristic, ownerLink(), &control, 1,
                                      NotificationKind::Bulk));
  // One control reply (for example CAP2 with the active language) fits
  // alongside the ride ACK. A second competing reply fills the reserve and
  // defers the ACK until a slot drains.
  const int competingReplies = competingControl ? 2 : 1;
  for (int i = 0; i < competingReplies; ++i)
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
      assert(packet.payload[0] == control && status == bulkLimit);
      ++controls;
    } else if (std::memcmp(packet.payload, "DSTC", 4) == 0) {
      assert(packet.payload[5] == status);
      ++status;
    } else {
      assert(packet.length == ride_delivery_protocol::ACK_SIZE && status == bulkLimit);
      ++replies;
    }
    pumpPendingDeviceTransferStatusChunks();
    resendPendingRideAcknowledgement();
  }
  assert(status == 17 && replies == 1 && controls == competingReplies);
  assert(!pendingRideAcknowledgement.pending && !pendingDeviceTransferStatusChunks.active());
  assert(!competingControl || lastRecordIs("resent"));
}

int main() {
  reset(5, 3);
  failProtection = true;
  NimBLECharacteristic target;
  try {
    notifyAuthenticatedPayloadResult(&target, device_ownership::AuthenticatedChannel::Navigation,
        reinterpret_cast<const uint8_t *>("test"), 4, {});
    assert(false);
  } catch (const std::bad_alloc &) {}
  assert(locks == 0 && notificationQueues.depth() == 0);
  failProtection = false;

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

  // Watch-only writer (no owner connected, including single-link shipping
  // profiles): pending ACK resends must check Watch's outbox, never the empty
  // owner link, and deliver directly to Watch.
  {
    const Link watch = resetWatchOnly(20, 3);
    assert(deferredNotificationAvailableCapacity() == 0);
    assert(deferredNotificationAvailableCapacity(watch, NotificationKind::Control) ==
           kDeferredNotificationCapacity);
    pendOldAcknowledgement(3);
    resendPendingRideAcknowledgement();
    assert(!pendingRideAcknowledgement.pending && lastRecordIs("resent"));
    assert(protectedLink == watch && notificationQueues.depth() == 1);
    const auto delivered = drainOne();
    assert(delivered.recipient == watch.recipient());
    assert(delivered.length == ride_delivery_protocol::ACK_SIZE);

    // Watch queue full: polling must wait without consuming attempts, then
    // resend as soon as one Watch frame drains while ownerLink() stays empty.
    const Link fullWatch = resetWatchOnly(21, 4);
    for (int i = 0; i < kDeferredNotificationCapacity; ++i) {
      assert(enqueueDeferredNotification(mapTransferStatusCharacteristic, fullWatch,
                                         &control, 1, NotificationKind::Control));
    }
    notifyRideDeliveryAcknowledgement(acknowledgement(4));
    assert(pendingRideAcknowledgement.pending && lastRecordIs("queue_failed"));
    for (int i = 0; i < 10; ++i) resendPendingRideAcknowledgement();
    assert(pendingRideAcknowledgement.pending && pendingRideAcknowledgement.attempts == 0);
    assert(!ownerLink().connected && deferredNotificationAvailableCapacity() == 0);
    drainOne();
    resendPendingRideAcknowledgement();
    assert(!pendingRideAcknowledgement.pending && lastRecordIs("resent"));
    assert(protectedLink == fullWatch);
    assert(notificationQueues.depth() == kDeferredNotificationCapacity);
  }

  // Two links active (Owner + Watch), Watch is the ride writer:
  // 1) A full Owner outbox must not starve Watch ACK resends or Bulk sends.
  // 2) An empty Owner outbox with a full Watch outbox must not burn Watch's
  //    resend attempts or a Bulk sequence number.
  {
    Link owner, watch;
    resetTwoLinkWatchWriter(100, 200, 5, owner, watch);
    for (int i = 0; i < kDeferredNotificationCapacity; ++i) {
      assert(enqueueDeferredNotification(mapTransferStatusCharacteristic, owner,
                                         &control, 1, NotificationKind::Control));
    }
    assert(deferredNotificationAvailableCapacity() == 0);
    assert(deferredNotificationAvailableCapacity(watch, NotificationKind::Control) ==
           kDeferredNotificationCapacity);
    pendOldAcknowledgement(5);
    resendPendingRideAcknowledgement();
    assert(!pendingRideAcknowledgement.pending && lastRecordIs("resent"));
    assert(protectedLink == watch);
    assert(notificationQueues.depth() == kDeferredNotificationCapacity + 1);

    // Bulk admission for Watch must check Watch's queue, not Owner's full queue.
    const uint8_t bulkByte = 7;
    assert(notifyAuthenticatedPayloadResult(
               mapTransferStatusCharacteristic,
               device_ownership::AuthenticatedChannel::Navigation, &bulkByte, 1,
               {}, NotificationKind::Bulk, watch.recipient()) ==
           AuthenticatedNotifyResult::Queued);

    // Reverse: Owner outbox empty, Watch outbox full.
    resetTwoLinkWatchWriter(101, 201, 6, owner, watch);
    for (int i = 0; i < kDeferredNotificationCapacity; ++i) {
      assert(enqueueDeferredNotification(mapTransferStatusCharacteristic, watch,
                                         &control, 1, NotificationKind::Control));
    }
    assert(deferredNotificationAvailableCapacity() ==
           NotificationQueues::limit(NotificationKind::Bulk));
    assert(deferredNotificationAvailableCapacity(watch, NotificationKind::Control) == 0);
    notifyRideDeliveryAcknowledgement(acknowledgement(6));
    assert(pendingRideAcknowledgement.pending && lastRecordIs("queue_failed"));
    for (int i = 0; i < 10; ++i) resendPendingRideAcknowledgement();
    assert(pendingRideAcknowledgement.pending && pendingRideAcknowledgement.attempts == 0);

    // Bulk admission for Watch must fail before protecting a sequence number
    // when Watch's Bulk queue is full, even though Owner's queue is empty.
    const int beforeBulkProtect = protectCalls;
    assert(notifyAuthenticatedPayloadResult(
               mapTransferStatusCharacteristic,
               device_ownership::AuthenticatedChannel::Navigation, &bulkByte, 1,
               {}, NotificationKind::Bulk, watch.recipient()) ==
           AuthenticatedNotifyResult::Unavailable);
    assert(protectCalls == beforeBulkProtect);

    // Draining one Watch frame lets the pending Watch ACK resend on attempt 1.
    const auto drained = drainOne();
    assert(drained.recipient == watch.recipient());
    resendPendingRideAcknowledgement();
    assert(!pendingRideAcknowledgement.pending && lastRecordIs("resent"));
    assert(protectedLink == watch);
  }

  // Already-fenced initial ACKs must never pend or overwrite an active retry,
  // and link loss, writer handoff, or same-handle reconnect must immediately
  // fence a pending ACK instead of waiting for expiry or retargeting it.
  {
    Link owner, watch;
    resetTwoLinkWatchWriter(110, 210, 7, owner, watch);
    pendOldAcknowledgement(7);
    const size_t recordsBeforeStale = ride_diagnostics::records.size();
    // Stale lease ACK is immediately fenced and must not clobber the valid slot.
    notifyRideDeliveryAcknowledgement(acknowledgement(6));
    assert(pendingRideAcknowledgement.pending);
    assert(pendingRideAcknowledgement.authorization.leaseGeneration == 7);
    assert(ride_diagnostics::records.size() == recordsBeforeStale);

    // Writer handoff from Watch to Owner immediately fences Watch's pending ACK
    // and never delivers it to Owner.
    links.setWriter(owner);
    ridePayloadGeneration = 211;
    currentLease = 8;
    const int protectsBeforeHandoff = protectCalls;
    resendPendingRideAcknowledgement();
    assert(!pendingRideAcknowledgement.pending && lastRecordIs("fenced"));
    assert(protectCalls == protectsBeforeHandoff && notificationQueues.depth() == 0);

    // Watch disconnects while its outbox is full: fenced immediately, not starved
    // until kRideAcknowledgementWaitMs.
    const Link lostWatch = resetWatchOnly(220, 9);
    for (int i = 0; i < kDeferredNotificationCapacity; ++i) {
      assert(enqueueDeferredNotification(mapTransferStatusCharacteristic, lostWatch,
                                         &control, 1, NotificationKind::Control));
    }
    notifyRideDeliveryAcknowledgement(acknowledgement(9));
    assert(pendingRideAcknowledgement.pending);
    assert(links.remove(lostWatch));
    resendPendingRideAcknowledgement();
    assert(!pendingRideAcknowledgement.pending && lastRecordIs("fenced"));

    // Watch disconnects and a new Watch reconnects on the same handle (new
    // generation/session): old Watch's pending ACK is fenced and never sent.
    const Link oldWatch = resetWatchOnly(230, 10);
    pendOldAcknowledgement(10);
    assert(links.remove(oldWatch));
    const auto newWatch = links.admit(oldWatch.handle, 50, 200, false);
    assert(newWatch != oldWatch);
    assert(links.setSession(newWatch, ble_link_snapshot::Role::Watch, 231, 51));
    links.setWriter(newWatch);
    const int protectsBeforeReconnect = protectCalls;
    resendPendingRideAcknowledgement();
    assert(!pendingRideAcknowledgement.pending && lastRecordIs("fenced"));
    assert(protectCalls == protectsBeforeReconnect && notificationQueues.depth() == 0);

    // No active writer at all: initial ACK never schedules retries.
    resetWatchOnly(240, 11);
    links.setWriter({});
    notifyRideDeliveryAcknowledgement(acknowledgement(11));
    assert(!pendingRideAcknowledgement.pending && ride_diagnostics::records.empty());
  }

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
  assert(deferredNotificationDepth() == kDeferredNotificationCapacity);
  while (deferredNotificationDepth() > 0) {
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
  assert(deferredNotificationDepth() == kDeferredNotificationCapacity);
  now += kShutdownBleReplyDrainTimeoutMs - kRideAcknowledgementWaitMs - 1;
  assert(!pollShutdownBleReplyQuiescence(true));
  ++now;
  deferredNotificationEventScheduled = true;
  assert(!pollShutdownBleReplyQuiescence(true));
  deferredNotificationEventScheduled = false;
  assert(pollShutdownBleReplyQuiescence(true));
  assert(deferredNotificationDepth() == 0);

  // Disconnecting mid-drain retires pending replies immediately.
  reset(14, 10);
  now = 10000;
  pendOldAcknowledgement(10);
  assert(notifyAuthenticatedNavigation(mapTransferStatusCharacteristic, &control, 1));
  screenConfigurationAckPending = true;
  assert(!pollShutdownBleReplyQuiescence(true));
  bleNavServer.connected = false;
  bleSessionAuthenticated = false;
  assert(pollShutdownBleReplyQuiescence(true));
  assert(!pendingRideAcknowledgement.pending && !screenConfigurationAckPending &&
         deferredNotificationDepth() == 0);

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
  assert(deferredNotificationDepth() == 1);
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
  assert(deferredNotificationDepth() == 0);
  assert(!deferredNotificationEventPending.load(std::memory_order_acquire));
  assert(!deferredNotificationEventScheduled.load(std::memory_order_acquire));
  assert(scheduleDeferredCalls == callsAtTimeout);

  // During shutdown, BLENavigationServer::process() also does not invoke
  // resendPendingRideAcknowledgement(); outside shutdown it still runs normally.
  reset(17, 13);
  pendOldAcknowledgement(13);
  shutdownWritesClosed = true;
  bleNavServerProcessHead();
  assert(pendingRideAcknowledgement.pending && deferredNotificationDepth() == 0);
  assert(superviseAdvertisingCalls == 0 && scheduleDeferredCalls == 0);
  shutdownWritesClosed = false;
  bleNavServerProcessHead();
  assert(!pendingRideAcknowledgement.pending && deferredNotificationDepth() == 1);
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
  bleSessionAuthenticated = false;
  deferredNotificationEventPending = false;
  const int callsBeforeDisconnectPoll = scheduleDeferredCalls;
  assert(!pollShutdownBleReplyQuiescence(true));
  assert(!pendingRideAcknowledgement.pending && !screenConfigurationAckPending);
  assert(deferredNotificationDepth() > 0);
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
  assert(deferredNotificationDepth() == 0);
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
