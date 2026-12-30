"""Run the production DRDY scheduling block and check where it is wired."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCE = (ROOT / "lib/ble_navigation/ble_navigation.cpp").read_text()
HTTP = (ROOT / "lib/device_transfer/device_transfer_http.cpp").read_text()
BLOCK = SOURCE[SOURCE.index("// BEGIN map session ready"):SOURCE.index("// END map session ready")]


def between(source, start, end):
    begin = source.index(start)
    return source[begin:source.index(end, begin)]


class MapSessionReadyTests(unittest.TestCase):
    def test_schedule(self):
        map_command = between(SOURCE, 'if (command == "enter|map")',
                              'if (command == "enter|firmware")')
        fixture = r'''
#include <cassert>
#include <cstdint>
#include <string>
#include <vector>
#include "map_transfer_status_chunk_session.hpp"
#include "transfer_control_dispatch.hpp"
#include "device_transfer_session_ready.hpp"
static uint32_t now = 0;
static uint32_t millis() { return now; }
static std::string logged;
struct SerialStub {
  void println(const char *) {}
  template <class... Args> void printf(const char *format, Args...) { logged += format; }
} Serial;
struct NimBLECharacteristic {} characteristic;
static NimBLECharacteristic *mapTransferStatusCharacteristic = &characteristic;
static constexpr size_t kDeferredNotificationBytes = 256;
static bool bleSessionAuthenticated = true;
struct Recipient { uint64_t session = 0; };
static uint64_t owner = 1;
struct TestLink {
  uint16_t mtu = 185;
  Recipient recipient() const { return {owner}; }
  bool owns(Recipient r) const { return owner != 0 && r.session == owner; }
} link;
static TestLink ownerLink() { return link; }
enum class NotificationKind { Control, Bulk };
static uint8_t freeSlots = 8;
static uint8_t deferredNotificationAvailableCapacity(NotificationKind) { return freeSlots; }
static std::vector<std::string> sent;
static bool notifyAuthenticatedNavigation(NimBLECharacteristic *, const uint8_t *data,
    size_t size, NotificationKind kind, Recipient recipient) {
  assert(bleSessionAuthenticated && link.owns(recipient) && kind == NotificationKind::Control);
  sent.emplace_back(reinterpret_cast<const char *>(data), size);
  return true;
}
static unsigned streamResets = 0;
static void resetPendingDeviceTransferStatusChunks() { ++streamResets; }
static ble_transfer::PendingRequest pendingTransferControl;
static void queueTransferControl(ble_transfer::Action action, uint8_t notifications) {
  pendingTransferControl.merge(action, notifications);
}
struct Server {
  std::string error;
  void setLastError(const char *code, const char *) { error = code; }
  device_transfer::SessionStart start = device_transfer::SessionStart::Starting;
  device_transfer::SessionReady session;
  unsigned reads = 0;
  device_transfer::SessionStart sessionStart(device_transfer::SessionReady &ready) {
    ++reads;
    ready = session;
    return start;
  }
} deviceTransferHttp;
static bool pendingMapSessionReady = false;
static Recipient pendingMapSessionReadyRecipient{};
static uint32_t pendingMapSessionReadySinceMs = 0;
namespace firmware_maintenance {
  static bool maintenance = false;
  bool active() { return maintenance; }
}
static void enterMap(const std::string &command) {
  ''' + map_command + r'''
}
''' + BLOCK + r'''
using device_transfer::SessionStart;
static void begin(uint32_t at) {
  now = at; owner = 1; link.mtu = 185; bleSessionAuthenticated = true; freeSlots = 8;
  sent.clear(); logged.clear(); streamResets = 0; pendingTransferControl.take();
  deviceTransferHttp = Server{};
  auto &s = deviceTransferHttp.session;
  s.secureTransferV1 = s.signedMapStreamV1 = s.legacyArchiveDisabled = true;
  s.transferGeneration = 3; s.tlsIdentityVersion = 1; s.port = 443;
  s.address = {192, 168, 4, 1};
  s.tlsCertificateSha256 = std::string(64, 'c');
  s.sessionToken = std::string(32, 'e');
  s.ssid = "Bicino-Transfer"; s.passphrase = "secret-password-of-24-by";
  armMapSessionReady();
}
static bool bothStatusesDue() {
  return pendingTransferControl.take().notifications ==
         (ble_transfer::NotifyMap | ble_transfer::NotifyGeneric);
}
int main() {
  using namespace ble_transfer;
  firmware_maintenance::maintenance = true;
  enterMap("enter|map");
  assert(deviceTransferHttp.error == "firmware_maintenance_active");
  const auto rejected = pendingTransferControl.take();
  assert(rejected.action == Action::None && rejected.notifications == NotifyGeneric);
  queueTransferControl(Action::None, NotifyGeneric);  // subsequent DSTS
  assert(pendingTransferControl.take().notifications == NotifyGeneric);
  firmware_maintenance::maintenance = false;
  enterMap("enter|map");
  const auto accepted = pendingTransferControl.take();
  assert(accepted.action == Action::EnableMap);
  assert(accepted.notifications == (NotifyMap | NotifyGeneric));

  pumpPendingMapSessionReady();
  assert(sent.empty() && !mapSessionStartHoldsStatus());

  // Nothing is sent while the network starts; both statuses wait.
  begin(100);
  now = 240; pumpPendingMapSessionReady();
  assert(sent.empty() && mapSessionStartHoldsStatus() && pendingTransferControl.take().empty());
  deviceTransferHttp.start = SessionStart::Ready;
  now = 250; pumpPendingMapSessionReady();
  assert(sent.size() == 1 && sent[0].rfind("DRDY", 0) == 0 && streamResets == 1);
  assert(!mapSessionStartHoldsStatus() && bothStatusesDue());
  assert(logged.find("secret") == std::string::npos && logged.find("%s") == std::string::npos);
  pumpPendingMapSessionReady();
  assert(sent.size() == 1 && pendingTransferControl.take().empty());

  // A full queue delays the message but does not lose it.
  begin(100); deviceTransferHttp.start = SessionStart::Ready; freeSlots = 0;
  pumpPendingMapSessionReady();
  assert(sent.empty() && mapSessionStartHoldsStatus());
  freeSlots = 1; pumpPendingMapSessionReady();
  assert(sent.size() == 1 && bothStatusesDue());

  // A slow start frees the statuses after two seconds and still sends it.
  begin(0xffffff00U);
  now += 1999; assert(mapSessionStartHoldsStatus());
  now += 1; assert(!mapSessionStartHoldsStatus());
  pumpPendingMapSessionReady(); assert(sent.empty());
  deviceTransferHttp.start = SessionStart::Ready;
  pumpPendingMapSessionReady(); assert(sent.size() == 1 && bothStatusesDue());

  // A failed start, or a frame the link cannot carry, leaves the full status.
  begin(100); deviceTransferHttp.start = SessionStart::Stopped;
  pumpPendingMapSessionReady();
  assert(sent.empty() && !mapSessionStartHoldsStatus() && bothStatusesDue());
  begin(100); deviceTransferHttp.start = SessionStart::Ready; link.mtu = 100;
  pumpPendingMapSessionReady();
  assert(sent.empty() && streamResets == 0 && bothStatusesDue());

  // Another owner session, or none, never receives or reads the credentials.
  for (unsigned boundary = 0; boundary < 4; ++boundary) {
    begin(100); deviceTransferHttp.start = SessionStart::Ready;
    if (boundary == 0) owner = 2;
    if (boundary == 1) owner = 0;
    if (boundary == 2) bleSessionAuthenticated = false;
    if (boundary == 3) mapTransferStatusCharacteristic = nullptr;
    pumpPendingMapSessionReady();
    assert(sent.empty() && deviceTransferHttp.reads == 0 && !pendingMapSessionReady);
    mapTransferStatusCharacteristic = &characteristic;
  }
  return 0;
}
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "session-ready.cpp"
            path.write_text(fixture)
            executable = Path(directory) / "session-ready"
            subprocess.run(["c++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
                            "-I" + str(ROOT / "lib/ble_navigation"),
                            "-I" + str(ROOT / "lib/device_transfer"),
                            str(path), "-o", str(executable)], check=True)
            subprocess.run([str(executable)], check=True)

    def test_storage_mailbox(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "map-status-work"
            subprocess.run(["c++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
                            "-I" + str(ROOT / "lib/ble_navigation"),
                            str(ROOT / "tools/tests/test_map_status_work.cpp"),
                            "-o", str(executable)], check=True)
            subprocess.run([str(executable)], check=True)

    def test_only_map_entry_arms_the_message(self):
        control = between(SOURCE, "static void processPendingTransferControl() {",
                          "// pumpPendingMapSessionReady answers statuses held here.")
        self.assertEqual(SOURCE.count("armMapSessionReady();"), 2)
        entry = between(control, "case ble_transfer::Action::EnableMap", "break;")
        self.assertEqual(entry.count("armMapSessionReady();"), 1)
        self.assertIn("mapStorageWork.request(map_status_work::Kind::Entry", entry)
        completion = between(SOURCE, "static void finishMapEntry(", "static void runMapStorageWork(")
        self.assertIn("armMapSessionReady();", completion)
        self.assertIn("mapStorageWork.entering() || mapSessionStartHoldsStatus()", SOURCE)
        # A boundary forgets the message together with the plaintext statuses.
        boundary = between(control, "resetPendingDeviceTransferStatusChunks();", "}")
        self.assertIn("pendingMapSessionReady = false;", boundary)

    def test_message_precedes_the_statuses(self):
        process = SOURCE[SOURCE.index("void BLENavigationServer::process() {"):]
        self.assertLess(process.index("processPendingTransferControl();"),
                        process.index("pumpPendingMapSessionReady();"))
        self.assertLess(process.index("pumpPendingMapSessionReady();"),
                        process.index("pumpPendingMapTransferStatusChunks();"))
        for status in ("NotifyMap", "NotifyGeneric"):
            self.assertIn("!holdStatus && (request.notifications & ble_transfer::" + status, SOURCE)

    def test_listener_state_is_published_only_for_the_bound_listener(self):
        self.assertEqual(HTTP.count("sessionListening_ = true;"), 1)
        start = between(HTTP, "bool HttpTransferServer::startNetwork() {", "sessionListening_ = true;")
        self.assertIn('observeResources("network_ready");', start)
        enable = between(HTTP, "bool HttpTransferServer::setEnabled(", "networkTransport_ = \"starting\";")
        self.assertIn("sessionListening_ = false;", enable)


if __name__ == "__main__":
    unittest.main()
