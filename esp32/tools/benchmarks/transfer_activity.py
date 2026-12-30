"""Run a static 60-second scheduler trace through production transfer readers.

Use tools/dev-env python esp32/tools/benchmarks/transfer_activity.py --ref <commit>.
The host supplies counters in place of ESP heap and TLS primitives. No wall
clock, network connection or assumption about device battery life is involved.
"""
import argparse
from pathlib import Path
import re
import subprocess as sp
import tempfile


def between(text, first, last):
    pos = text.index(first)
    return text[pos:text.index(last, pos)]


def function(text, signature):
    return between(text, signature, "\n}") + "\n}\n"


MOCKS = r"""
#include <cassert>
#include <cstdio>
#include <string>
#include <utility>
#include "snapshot_lock.hpp"
#include "display_inactivity_policy.hpp"
#include "ui_scheduler_policy.hpp"

struct Counts {
  unsigned locks = 0, tls = 0, free = 0, largest = 0, snapshots = 0;
  void report(const char *state) const {
    printf("%s full_snapshots=%u state_locks=%u tls_locks=%u heap_queries=%u largest=%u\n",
           state, snapshots, locks, tls, free + largest, largest);
  }
} counts;
constexpr int MALLOC_CAP_INTERNAL = 1, MALLOC_CAP_8BIT = 2,
              MALLOC_CAP_DMA = 4, MALLOC_CAP_SPIRAM = 8;
uint32_t heap_caps_get_free_size(int) { ++counts.free; return 100; }
uint32_t heap_caps_get_largest_free_block(int) { ++counts.largest; return 50; }
namespace device_transfer {
struct NetworkStartResult {};
struct TransferFailureRecord {};
struct NetworkOperationOwner {
  int accessPointIPAddress() const { return 0; }
  int stationIPAddress() const { return 0; }
  unsigned stackHighWaterBytes() const { return 0; }
};
struct IPAddress {
  explicit IPAddress(int = 0) {}
  bool operator!=(IPAddress) const { return false; }
  std::string toString() const { return {}; }
};
bool validTlsCertificateSha256(const std::string &) { return true; }
"""
SERVER = r"""
struct HttpTransferServer {
  bool requestInProgress_ = false, currentRequestAuthorized_ = false;
  NetworkOperationOwner *networkOperationOwner_ = nullptr;
  struct Store {
    struct Identity { std::string certificateSha256; uint32_t version = 0; };
    Identity active() const { return {}; }
    Identity pending() const { return {}; }
  } tlsIdentityStore_;
  mutable bool locked = false;
  void lockState() const { assert(!locked); locked = true; ++counts.locks; }
  void unlockState() const { assert(locked); locked = false; }
  void lockTlsIdentity() const { assert(!locked); ++counts.tls; }
  void unlockTlsIdentity() const {}
  HttpTransferStatus status() const;
  bool isSessionEnabled() const;
"""
UI = r"""
} // namespace device_transfer
static device_transfer::HttpTransferServer deviceTransferHttp;
static auto *transferServer_ = &deviceTransferHttp;
namespace map_transfer {
struct MapActivationSnapshot {
  uint32_t sequence = 0, progress = 0;
  bool running = false;
};
}
struct Maps {
  map_transfer::MapActivationSnapshot state;
  auto activationSnapshot() const { return state; }
} mapTransferHttp;
struct Signals {
  bool transferEnabled = false, activationRunning = false;
  uint32_t transferErrorSequence = 0, lastTransferPollMs = 0;
  uint32_t activationSequence = 0, activationProgress = 0;
  std::string transferMode;
} signals;
struct Log { void printf(const char *, const char *, int) {} } Serial;
bool stopActiveDeviceTransfer() { return true; }
"""
TRACE = r"""
int main() {
  display_inactivity::Policy policy;
  policy.begin(0);
  uint32_t last = 0;
  for (uint32_t now = 250; now <= 60000; now += 250) {
    if (ui_scheduler::shouldRunForReason(0, ui_scheduler::WakeReason::Transfer, now, last,
                                         ui_scheduler::kStaticMaximumWaitMs)) {
      last = now;
      assert(!libraryBusy());
      assert(!processTransferInactivityTimeout(now));
    }
    assert(!displayChanged(now));
    policy.update(now, {});
    if (now == 15000 || now == 45000 || now == 60000) {
      counts.report(now == 15000 ? "active_15s" : now == 45000 ? "dimmed_30s" : "off_15s");
      const auto seconds = now == 45000 ? 30U : 15U;
      assert(counts.locks == 9 * seconds);
#ifdef NARROW_ACTIVITY
      assert(counts.snapshots == 0 && !counts.tls && !counts.free && !counts.largest);
#else
      assert(counts.snapshots == 9 * seconds && counts.tls == counts.snapshots);
      assert(counts.free == 3 * counts.snapshots && counts.largest == counts.free);
#endif
      counts = {};
    }
  }
  assert(policy.mode() == display_inactivity::Mode::DisplayOff);
  auto &s = deviceTransferHttp;
  s.enabled_ = true;
  s.mode_ = "map";
  assert(libraryBusy() && displayChanged(60250) && !displayChanged(60500));
  s.mode_ = "diagnostics";
  assert(displayChanged(60750));
  s.lastErrorCode_ = "wifi_unavailable";
  ++s.errorSequence_;
  assert(displayChanged(61000) && !displayChanged(61250));
  s.lastErrorCode_.clear();
  ++s.errorSequence_;
  assert(!displayChanged(61500));
  s.lastUsefulTrafficMs_ = 100;
  s.requestInProgress_ = s.currentRequestAuthorized_ = true;
  assert(!processTransferInactivityTimeout(400000));
  s.currentRequestAuthorized_ = false;
  mapTransferHttp.state.running = true;
  assert(displayChanged(61750) && !processTransferInactivityTimeout(401000));
  mapTransferHttp.state.running = false;
  assert(processTransferInactivityTimeout(402000));
  s.lastUsefulTrafficMs_ = 403010;
  assert(!processTransferInactivityTimeout(403000));
  counts = {};
  const auto explicitStatus = s.status();
  assert(explicitStatus.mode == s.mode_ && explicitStatus.internalFree == 100);
  assert(counts.tls == 1 && counts.largest == 3 && counts.free == 3);
  counts.report("explicit_status");
}
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[3]
    sha = sp.check_output(["git", "rev-parse", "--verify", "--end-of-options",
                           args.ref + "^{commit}"], cwd=root, text=True).strip() if args.ref else None

    def read(path):
        if sha:
            return sp.check_output(["git", "show", sha + ":esp32/" + path], cwd=root, text=True)
        return (root / "esp32" / path).read_text()

    main_cpp = read("src/main.cpp")
    http = read("lib/device_transfer/device_transfer_http.cpp")
    header = read("lib/device_transfer/device_transfer_http.hpp")
    library = read("lib/map_transfer_http/map_transfer_http.cpp")
    status = function(http, "HttpTransferStatus HttpTransferServer::status() const")
    code = MOCKS + between(header, "struct HttpTransferStatus {", "\n};") + "\n};\n"
    narrow = "struct TransferActivity {" in header
    if narrow:
        code += between(header, "struct TransferActivity {", "\n};") + "\n};\n"
    code += SERVER
    # Mirror the fields read under the real status lock without pulling in
    # board headers. TLS, network and heap dependencies are stubbed above.
    for field_type, name in re.findall(r"  const (\w+(?:::\w+)?) \w+ = (\w+_);", status):
        code += f"  {field_type} {name}{{}};\n"
    if narrow:
        code += "  TransferActivity activity() const;\n"
    code += "};\n" + status.replace("  lockState();", "  ++counts.snapshots;\n  lockState();", 1)
    code += function(http, "bool HttpTransferServer::isSessionEnabled() const")
    if narrow:
        code += function(http, "TransferActivity HttpTransferServer::activity() const")
    code += UI + function(main_cpp, "static bool processTransferInactivityTimeout(")
    task = function(library, "void MapTransferHttpServer::submitLibraryTask() {")
    code += "bool libraryBusy() { return " + between(task, "  if (", ") {")[6:] + "; }\n"
    code += "bool displayChanged(uint32_t nowMs) {\n  bool meaningfulActivity = false;\n"
    code += between(main_cpp, "    constexpr uint32_t kTransferPollPeriodMs", "\n  }\n")
    code += "\n  return meaningfulActivity;\n}\n"
    if narrow or not sha:
        code += "#define NARROW_ACTIVITY 1\n"
    with tempfile.TemporaryDirectory() as work:
        unit = Path(work) / "activity.cpp"
        for path in ("device_transfer/snapshot_lock.hpp", "display_power/display_inactivity_policy.hpp",
                     "ui_scheduler/ui_scheduler_policy.hpp"):
            (unit.parent / Path(path).name).write_text(read("lib/" + path))
        unit.write_text(code + TRACE)
        exe = unit.with_suffix("")
        print("source", sha or "working tree", flush=True)
        sp.run(["c++", "-std=c++17", "-O2", "-Wall", "-Wextra", "-Werror",
                str(unit), "-o", str(exe)], check=True)
        sp.run([str(exe)], check=True)


if __name__ == "__main__":
    main()
