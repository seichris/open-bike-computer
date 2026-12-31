"""Run the production BLE status producer through bounded queue backpressure."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def function(source, signature):
    start = source.index(signature)
    opening = source.index("{", start)
    while ";" in source[start:opening]:  # skip forward declarations
        start = source.index(signature, start + len(signature))
        opening = source.index("{", start)
    depth = 0
    for index in range(opening, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise AssertionError("unterminated function: " + signature)


class DeviceTransferStatusRefreshTests(unittest.TestCase):
    def test_status_response_avoids_always_internal_allocations(self):
        source = (ROOT / "lib/ble_navigation/ble_navigation.cpp").read_text()
        producer = function(source, "static std::string genericTransferStatusJson() {")
        # Execute the real initial allocation with observed wire-body sizes.
        # Arduino puts allocations up to 4096 bytes in scarce internal RAM.
        prefix = producer[:producer.index('  body = "{')]
        fixture = r'''
#include <cassert>
#include <cstdlib>
#include <new>
#include <string>
static size_t internalAllocations = 0;
void *operator new(size_t bytes) {
  if (bytes <= 4096) ++internalAllocations;
  if (void *value = std::malloc(bytes)) return value;
  throw std::bad_alloc();
}
void operator delete(void *value) noexcept { std::free(value); }
#if defined(__cpp_sized_deallocation)
void operator delete(void *value, size_t) noexcept { std::free(value); }
#endif
namespace device_transfer { struct HttpTransferStatus {}; }
struct Server { device_transfer::HttpTransferStatus status() { return {}; } } deviceTransferHttp;
'''
        fixture += prefix + r'''
  (void)transferStatus;
  body.append(2428, 'x');
  return body;
}
int main() {
  const std::string body = genericTransferStatusJson();
  assert(body.size() == 2428 && internalAllocations == 0);
}
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "status-allocation.cpp"
            path.write_text(fixture)
            executable = Path(directory) / "status-allocation"
            subprocess.run(["c++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
                            str(path), "-o", str(executable)], check=True)
            subprocess.run([str(executable)], check=True)

    def test_status_body_has_one_owner_and_is_released(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "status-ownership"
            subprocess.run(["c++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
                            str(ROOT / "tools/tests/test_status_body_ownership.cpp"),
                            "-o", str(executable)], check=True)
            subprocess.run([str(executable)], check=True)

    def test_changed_policy_is_delivered_after_inflight_status(self):
        compiler = shutil.which("c++")
        self.assertIsNotNone(compiler)
        source = (ROOT / "lib/ble_navigation/ble_navigation.cpp").read_text()
        fixture = r'''
#include <atomic>
#include <cassert>
#include <deque>
#include <string>
#include <vector>
#include "map_transfer_status_chunk_session.hpp"
#include "deferred_notification_dispatch_policy.hpp"
#include "transfer_control_dispatch.hpp"
#include <cstdlib>
#include <new>
static int fault=-1, failures=0;
void *operator new(size_t bytes) {
  if (fault>=0 && fault--==0) throw std::bad_alloc();
  if (void *p=std::malloc(bytes)) return p;
  throw std::bad_alloc();
}
void operator delete(void *p) noexcept {std::free(p);}
#if defined(__cpp_sized_deallocation)
void operator delete(void *p,size_t) noexcept {std::free(p);}
#endif
struct NimBLECharacteristic {} characteristic;
static NimBLECharacteristic *mapTransferStatusCharacteristic = &characteristic;
static struct {
  bool retiring = false;
  bool workerRetiring() const { return retiring; }
} deviceTransferHttp;
static map_transfer_status_protocol::ChunkTransmission pendingDeviceTransferStatusChunks;
static std::atomic<bool> pendingDeviceTransferStatusContinuation{false};
static bool pendingDeviceTransferStatusRefresh = false;
static std::atomic<uint16_t> activePeerMtu{185};
static constexpr uint16_t BLE_HS_CONN_HANDLE_NONE = 0xffff;
static uint16_t activeConnHandle = 1;
static bool bleSessionAuthenticated = true;
struct Recipient { uint64_t session = 0; };
static Recipient pendingDeviceTransferStatusRecipient;
static Recipient pendingMapTransferStatusRecipient;
static map_transfer_status_protocol::ChunkTransmission pendingMapTransferStatusChunks;
static std::atomic<bool> pendingMapTransferStatusContinuation{false};
static bool pendingMapTransferStatusRefresh = false;
struct TestLink {
  Recipient recipient() const { return {1}; }
  bool owns(Recipient r) const { return signedIn() && r.session == 1; }
  uint16_t mtu;
  bool signedIn() const { return activeConnHandle != BLE_HS_CONN_HANDLE_NONE; }
};
static TestLink ownerLink() { return {activePeerMtu.load()}; }
static ble_transfer::PendingRequest pendingTransferControl;
static std::string currentBody;
static std::deque<std::string> transport;
static std::vector<std::string> delivered, controlReplies;
static constexpr size_t capacity = 8;
static constexpr size_t kDeferredNotificationBytes = 256;
static bool rejectNextChunk = false;
static bool replyDuringChunk = false;
static size_t oversizedProtectionAttempts = 0;
struct SerialStub { void println(const char*) {++failures;} template<class... Args> void printf(const char *, Args...) {} } Serial;
namespace ui_scheduler {
enum class WakeReason { Ble };
void notify(WakeReason) {}
}
static std::string genericTransferStatusJson() {
  std::string body;
  body.reserve(4096);
  body.append(currentBody);
  return body;
}
enum class NotificationKind { Control, Bulk };
static size_t queueLimit(NotificationKind kind) {
  return kind == NotificationKind::Bulk
             ? capacity - ble_notification_dispatch_policy::kControlReplyReserve
             : capacity;
}
static uint8_t deferredNotificationAvailableCapacity(
    NotificationKind kind = NotificationKind::Bulk) {
  const size_t limit = queueLimit(kind);
  return transport.size() < limit ? static_cast<uint8_t>(limit - transport.size()) : 0;
}
static bool notifyAuthenticatedNavigation(NimBLECharacteristic *, const uint8_t *data,
                                          size_t size, NotificationKind kind, Recipient recipient) {
  assert(ownerLink().owns(recipient));
  if (size + 22U + 3U > activePeerMtu.load() || size + 22U > kDeferredNotificationBytes)
    ++oversizedProtectionAttempts;
  if (!bleSessionAuthenticated || activeConnHandle == BLE_HS_CONN_HANDLE_NONE ||
      transport.size() >= queueLimit(kind) || size + 22 > activePeerMtu.load() - 3U ||
      size + 22 > kDeferredNotificationBytes) return false;
  const std::string frame(reinterpret_cast<const char *>(data), size);
  if (frame.substr(0, 4) == "DSTS" || frame.substr(0, 4) == "DSTC")
    assert(kind == NotificationKind::Bulk);
  if (frame.substr(0, 4) == "DSTC" && rejectNextChunk) {
    rejectNextChunk = false;
    return false;
  }
  transport.push_back(frame);
  if (replyDuringChunk && frame.substr(0, 4) == "DSTC") {
    replyDuringChunk = false;
    transport.emplace_back("CAP2");
  }
  return true;
}
static void pumpPendingDeviceTransferStatusChunks();
static void resetPendingDeviceTransferStatusChunks();
static void queueTransferControl(ble_transfer::Action, uint8_t);
'''
        for signature in (
            "static void pumpPendingMapTransferStatusChunks() {",
            "static void rejectDeviceStatusAllocation() {",
            "static void sendGenericTransferStatus(NimBLECharacteristic *pChar) {",
            "static void sendPendingDeviceTransferStatusChunks() {",
            "static void notifyGenericTransferStatus(NimBLECharacteristic *pChar) {",
            "static void pumpPendingDeviceTransferStatusChunks() {",
            "static void resetPendingDeviceTransferStatusChunks() {",
            "static void queueTransferControl(ble_transfer::Action action,",
        ):
            fixture += function(source, signature) + "\n"
        fixture += r'''
static void drain() {
  std::string body;
  uint8_t id = 0, next = 0;
  for (unsigned tick = 0; tick < 100; ++tick) {
    while (!transport.empty()) {
      const std::string frame = transport.front(); transport.pop_front();
      if (frame == "CAP2" || frame == "RAK1") {
        controlReplies.push_back(frame);
        continue;
      }
      if (frame.substr(0, 4) == "DSTS") { delivered.push_back(frame.substr(4)); continue; }
      assert(frame.substr(0, 4) == "DSTC");
      if (next == 0) id = static_cast<uint8_t>(frame[4]);
      assert(static_cast<uint8_t>(frame[4]) == id);
      assert(static_cast<uint8_t>(frame[5]) == next);
      body += frame.substr(7);
      if (++next == static_cast<uint8_t>(frame[6])) {
        delivered.push_back(body); body.clear(); next = 0;
      }
    }
    const auto request = pendingTransferControl.take();
    if (request.notifications & ble_transfer::NotifyGeneric) notifyGenericTransferStatus(nullptr);
    pumpPendingDeviceTransferStatusChunks();
    if (transport.empty() && !pendingDeviceTransferStatusContinuation.load()) {
      const auto last = pendingTransferControl.take();
      if (last.empty()) { assert(body.empty()); return; }
      pendingTransferControl.merge(last.action, last.notifications);
    }
  }
  assert(false && "status did not finish within bounded owner ticks");
}
static void clear() {
  resetPendingDeviceTransferStatusChunks();
  queueTransferControl(ble_transfer::Action::None, ble_transfer::NotifyNone);
  pendingTransferControl.take(); transport.clear(); delivered.clear();
  controlReplies.clear(); replyDuringChunk = false;
  bleSessionAuthenticated = true; activeConnHandle = 1;
  mapTransferStatusCharacteristic = &characteristic; rejectNextChunk = false;
}
int main() {
  // Reserve, append, first and second chunk construction and protection.
  for(int allocation=0;allocation<16;++allocation) {
    clear(); currentBody.assign(5000,'x');
    fault=allocation;
    failures=0;
    notifyGenericTransferStatus(nullptr);
    fault=-1;
    if(!failures) {assert(allocation>=6); break;}
    assert(!pendingDeviceTransferStatusChunks.active());
    assert(!pendingDeviceTransferStatusContinuation.load());
    assert(!pendingDeviceTransferStatusChunks.bodySize());
    transport.clear(); // discard any old partial frames at the central
    notifyGenericTransferStatus(nullptr); drain();
    assert(delivered.size()==1 && delivered[0]==currentBody);
  }
  clear(); currentBody.assign(900,'z'); notifyGenericTransferStatus(nullptr);
  transport.clear();
  fault=0;
  pumpPendingDeviceTransferStatusChunks();
  assert(!pendingDeviceTransferStatusChunks.active() && fault==-1);

  // The iPhone asks for CAP2 while status chunks are in flight. A queue
  // filled by a long reply used to discard the single capability response.
  // Emulate the same 17-chunk status body as the 1.75 board on iOS.
  for (auto mtu : {185, 293}) {
    clear();
    activePeerMtu = mtu;
    currentBody = std::string(2076, 's');
    notifyGenericTransferStatus(nullptr);
    assert(!transport.empty() && pendingDeviceTransferStatusChunks.active());
    const auto sent = pendingDeviceTransferStatusChunks.nextIndex();
    assert(transport.size() == sent);
    pumpPendingDeviceTransferStatusChunks();
    assert(pendingDeviceTransferStatusChunks.nextIndex() == sent);
    for (auto reply : {"CAP2", "RAK1"}) {
      assert(notifyAuthenticatedNavigation(
          &characteristic, reinterpret_cast<const uint8_t *>(reply), 4,
          NotificationKind::Control, ownerLink().recipient()));
      pumpPendingDeviceTransferStatusChunks();
      assert(pendingDeviceTransferStatusChunks.nextIndex() == sent);
    }
    assert(transport.size() == capacity);
    drain();
    assert((controlReplies == std::vector<std::string>{"CAP2", "RAK1"}));
    assert(delivered == std::vector<std::string>{currentBody});
  }
  // The initial free count becomes stale if the callback queues a reply
  // while the owner task is still building a batch.
  clear();
  replyDuringChunk = true;
  currentBody = std::string(2076, 's');
  notifyGenericTransferStatus(nullptr);
  assert(!replyDuringChunk);
  assert(transport.size() == capacity - 2);
  assert(pendingDeviceTransferStatusChunks.nextIndex() == capacity - 3);
  drain();
  assert(controlReplies == std::vector<std::string>{"CAP2"});
  assert(delivered == std::vector<std::string>{currentBody});
  clear();
  activePeerMtu = 512;
  currentBody = std::string(300, 'q'); // fits MTU, exceeds deferred frame storage
  notifyGenericTransferStatus(nullptr);
  assert(oversizedProtectionAttempts == 0);
  drain();
  assert(delivered.size() == 1 && delivered[0] == currentBody);
  clear();
  activePeerMtu = 185;
  const std::string oldBody(1600, 'o'), acknowledged(1650, 'a'), newest(1700, 'n');
  currentBody = oldBody; notifyGenericTransferStatus(nullptr);
  assert(pendingDeviceTransferStatusChunks.active());
  assert(oversizedProtectionAttempts == 0); // no doomed whole-body encryption
  const auto progress = pendingDeviceTransferStatusChunks.nextIndex();
  currentBody = acknowledged;
  for (unsigned poll = 0; poll < 10; ++poll) notifyGenericTransferStatus(nullptr);
  assert(pendingDeviceTransferStatusChunks.nextIndex() == progress); // no restart
  currentBody = newest; notifyGenericTransferStatus(nullptr);
  drain();
  assert((delivered == std::vector<std::string>{oldBody, newest})); // latest state, no new request

  clear(); currentBody = oldBody; rejectNextChunk = true; notifyGenericTransferStatus(nullptr);
  assert(pendingDeviceTransferStatusChunks.nextIndex() == 0);
  currentBody = acknowledged; notifyGenericTransferStatus(nullptr); drain();
  assert((delivered == std::vector<std::string>{oldBody, acknowledged}));

  // Rebuild an interrupted map stream only for the same authenticated owner.
  for (int boundary = 0; boundary < 4; ++boundary) {
    clear();
    pendingMapTransferStatusRecipient = {1};
    assert(pendingMapTransferStatusChunks.begin(oldBody, 1, 120));
    pendingMapTransferStatusContinuation.store(true);
    pumpPendingMapTransferStatusChunks();
    assert(pendingMapTransferStatusChunks.active() && !transport.empty());
    transport.clear();
    pendingMapTransferStatusRefresh = true;
    deviceTransferHttp.retiring = true;
    if (boundary == 1) bleSessionAuthenticated = false;
    if (boundary == 2) pendingMapTransferStatusRecipient = {2};
    if (boundary == 3) mapTransferStatusCharacteristic = nullptr;
    pumpPendingMapTransferStatusChunks();
    assert(transport.empty() && !pendingMapTransferStatusChunks.active());
    assert(!pendingMapTransferStatusContinuation && !pendingMapTransferStatusRefresh);
    const auto request = pendingTransferControl.take();
    assert(request.notifications == (boundary == 0 ? ble_transfer::NotifyMap
                                                  : ble_transfer::NotifyNone));
    deviceTransferHttp.retiring = false;
  }

  // The old worker cannot send more chunks. Rebuild the deferred response
  // from current state only after the owner has reaped it.
  clear(); currentBody = oldBody; notifyGenericTransferStatus(nullptr);
  assert(pendingDeviceTransferStatusChunks.active());
  transport.clear(); // the central already consumed the first chunk(s)
  deviceTransferHttp.retiring = true;
  pumpPendingDeviceTransferStatusChunks();
  assert(!pendingDeviceTransferStatusChunks.active() && transport.empty());
  currentBody = acknowledged; notifyGenericTransferStatus(nullptr);
  assert(transport.empty() && !pendingTransferControl.empty());
  deviceTransferHttp.retiring = false;
  currentBody = newest; drain();
  assert((delivered == std::vector<std::string>{newest}));

  // Mode / authorization reset must discard the pending refresh and old body.
  clear(); currentBody = oldBody; notifyGenericTransferStatus(nullptr);
  currentBody = acknowledged; notifyGenericTransferStatus(nullptr);
  resetPendingDeviceTransferStatusChunks(); transport.clear(); drain();
  assert(delivered.empty());
  currentBody = "new mode"; notifyGenericTransferStatus(nullptr); drain();
  assert((delivered == std::vector<std::string>{"new mode"}));

  for (unsigned boundary = 0; boundary < 3; ++boundary) {
    clear(); currentBody = oldBody; notifyGenericTransferStatus(nullptr);
    currentBody = acknowledged; notifyGenericTransferStatus(nullptr); transport.clear();
    if (boundary == 0) bleSessionAuthenticated = false;
    else if (boundary == 1) activeConnHandle = BLE_HS_CONN_HANDLE_NONE;
    else mapTransferStatusCharacteristic = nullptr;
    pumpPendingDeviceTransferStatusChunks(); drain();
    assert(delivered.empty());
    assert(!pendingDeviceTransferStatusRefresh);
  }
}
'''
        with tempfile.TemporaryDirectory(prefix="device-status-refresh-") as temporary:
            path = Path(temporary)
            (path / "test.cpp").write_text(fixture)
            subprocess.run([compiler, "-std=c++17", "-Wall", "-Wextra", "-Werror",
                            "-I" + str(ROOT / "lib/ble_navigation"),
                            str(path / "test.cpp"), "-o", str(path / "test")], check=True)
            subprocess.run([str(path / "test")], check=True)


if __name__ == "__main__":
    unittest.main()
