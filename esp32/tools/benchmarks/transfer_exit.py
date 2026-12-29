"""Measure simulated owner-task delay during diagnostics exit and admission.

Run tools/dev-env python esp32/tools/benchmarks/transfer_exit.py --ref <commit>.
The harness extracts the real shutdown function, worker poll and admission check.
A deterministic fake clock advances only when the owner yields or services UI.
"""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile


def function(source, name):
    start = source.index(name)
    return source[start:source.index("\n}", start) + 2]


SUPPORT = r"""
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <string>
static uint32_t clockMs, clientDoneAt, sleeps, uiPasses;
uint32_t millis() { return clockMs; }
unsigned pdMS_TO_TICKS(unsigned value) { return value; }
void vTaskDelay(unsigned ticks) { ++sleeps; clockMs += ticks; }
namespace device_transfer {
struct HttpTransferStatus { std::string mode = "diagnostics"; };
}
namespace ride_diagnostics {
bool lease;
void endTransferSnapshotLease() { lease = false; }
}
namespace device_debug {
struct Store { bool active() { return false; } };
Store frameStore() { return {}; }
}
namespace renderer_tuning { constexpr int kDefaultProfile = 0; }
namespace renderer_diagnostics { void endSession(unsigned) {} }
struct MapView { void setRendererTuningProfile(int, unsigned) {} } mapView;
class HttpTransferServer {
public:
  bool allowed = true;
  void *workerTask_ = this;
  device_transfer::HttpTransferStatus status() { return {}; }
  bool setEnabled(bool value) { allowed = value; return true; }
  void setLastError(const char *, const char *) {}
  void cancelSession() {}
  void finishSessionTeardown() {}
  void lockState() {}
  void unlockState() {}
  void process() { if (clockMs >= clientDoneAt) workerTask_ = nullptr; }
  bool waitUntilStopped(uint32_t);
  bool pollWorkerStopped();
  bool workerRetiring() const { return !allowed && workerTask_ != nullptr; }
} deviceTransferHttp, deviceDebugHttp, mapTransferHttp, firmwareUpdateHttp;
"""
REPLAY = r"""
int main() {
  for (const uint32_t delay : {0, 40, 1000, 6000}) {
    auto &server = deviceTransferHttp;
    clockMs = sleeps = uiPasses = 0;
    clientDoneAt = delay;
    server.workerTask_ = delay ? &server : nullptr;
    ride_diagnostics::lease = server.allowed = true;
    const bool accepted = stopActiveDeviceTransfer();
    assert(!server.allowed && !ride_diagnostics::lease);
    const auto blocked = clockMs, waits = sleeps;
    while (server.workerTask_) {
      ++uiPasses;
      clockMs += 10;
      server.process();
    }
    std::printf("client_ms=%u exit_blocked_ms=%u delay_calls=%u ui_passes=%u accepted=%d ",
                delay, blocked, waits, uiPasses, int(accepted));
    server.workerTask_ = &server;
    clockMs = sleeps = 0;
#if ADMISSION_BUDGET
    const bool ready = server.waitUntilStopped(ADMISSION_BUDGET);
#else
    const bool ready = server.pollWorkerStopped();
#endif
    assert(ready == (clockMs >= clientDoneAt));
    std::printf("admission_blocked_ms=%u admission_ready=%d\n", clockMs, int(ready));
    if (ADMISSION_BUDGET == 0) {
      assert(!blocked && !waits && !clockMs && !sleeps && accepted);
      assert(uiPasses == delay / 10);
    } else {
      assert(blocked == (delay > 5500 ? 5500 : delay));
    }
  }
}
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref", default="HEAD")
    args = parser.parse_args()
    sha = subprocess.check_output(["git", "rev-parse", "--verify", "--end-of-options",
                                   args.ref + "^{commit}"], text=True).strip()

    def source(path):
        return subprocess.check_output(["git", "show", sha + ":esp32/" + path], text=True)

    http = source("lib/device_transfer/device_transfer_http.cpp")
    stop = function(source("src/main.cpp"), "bool stopActiveDeviceTransfer()")
    if "bool HttpTransferServer::pollWorkerStopped()" in http:
        assert "enabled && !wasEnabled && !pollWorkerStopped()" in http
        poll = function(http, "bool HttpTransferServer::pollWorkerStopped()")
        budget = "0"
    else:
        poll = function(http, "bool HttpTransferServer::waitUntilStopped(")
        match = re.search(r"enabled && !wasEnabled && !waitUntilStopped\((\d+)\)", http)
        assert match
        budget = match.group(1)
    print("commit", sha, "simulated worker release and 10 ms UI turns", flush=True)
    with tempfile.TemporaryDirectory() as work:
        unit = Path(work) / "exit.cpp"
        unit.write_text(SUPPORT + poll + "\n" + stop + REPLAY)
        exe = unit.with_suffix("")
        subprocess.run(["c++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
                        "-DADMISSION_BUDGET=" + budget, str(unit), "-o", str(exe)], check=True)
        subprocess.run([str(exe)], check=True)


if __name__ == "__main__":
    main()
