"""Compare UI and worker descriptor reads for map status on two Git revisions.

Run from a repository checkout using tools/dev-env python esp32/tools/benchmarks/map_status.py --ref <commit>.
Requires the same compiler, pkg-config and mbedcrypto as the firmware host tests.
Only the temporary archive receives instrumentation. No BLE or hardware is used.
"""
import argparse
import json
from pathlib import Path
import shlex
import subprocess as sp
import tempfile

SUPPORT = r"""
#include "lib/utils/src/descriptor_file.hpp"
#define main originalStreamTestMain
#include "tools/tests/test_map_stream_install.cpp"
#undef main
template<typename T> struct StartupConstructed { T value{}; };
static struct TestStorage {
  std::string root;
  bool mapStorageAvailable() const { return true; }
  bool getSdLoaded() const { return true; }
  const std::string &mapStorageRoot() const { return root; }
} storage;
"""
WORKER = r"""
// Only APIs outside the measured status read and scheduling path are mocked.
#include "lib/ble_navigation/map_status_work.hpp"
static map_status_work::Mailbox mapStorageWork;
static struct {
  bool streamInstallSupported() { return true; }
  map_status_work::Revision statusStorageRevision() { return {}; }
  struct Activation { bool running = false; };
  Activation activationSnapshot() { return {}; }
  void setLastError(const char *, const char *) { assert(false); }
} mapTransferHttp;
static struct {
  bool isSessionEnabled() { return false; }
  bool bindAuthenticatedBleSession(int) { return true; }
} deviceTransferHttp;
static struct {
  bool cameraWaiting = false;
  bool shouldYieldLibraryScan() { return cameraWaiting; }
  void (*work)(void *) = nullptr;
  bool requestStorageControl(void (*task)(void *), void *context, bool deferrable) {
    assert(!work && !context && deferrable);
    work = task;
    return true;
  }
} mapView;
namespace ui_scheduler {
enum class WakeReason { Ble };
void notify(WakeReason) {}
}
static struct { bool active() { return false; } } pendingMapTransferStatusChunks;
static bool pendingMapTransferStatusRefresh = false;
static bool pendingMapSessionReady = false, bleSessionAuthenticated = true;
static int mapTransferStatusCharacteristic, delivered;
static struct Owner {
  ble_link_snapshot::Recipient recipient() { return {{1,1},2}; }
  bool owns(ble_link_snapshot::Recipient r) { return r == recipient(); }
} owner;
static Owner ownerLink() { return owner; }
static uint32_t millis() { return 100; }
static void notifyMapTransferStatus(int, ble_link_snapshot::Recipient r) {
  assert(owner.owns(r));
  ++delivered;
}
// The entry path is covered separately by the storage backend tests.
static map_status_work::Result probeMapEntry() { std::abort(); }
static void finishMapEntry(map_status_work::Result) { std::abort(); }
static struct { bool transitionPending() { return false; } } pendingTransferControl;
static std::atomic<bool> diagnosticsSessionStartInProgress{false};
static int currentAuthenticatedTransferSessionId() { return 0; }
namespace ble_transfer {
enum class Action { None };
constexpr int NotifyMap = 1, NotifyGeneric = 2;
}
static void queueTransferControl(ble_transfer::Action, int) { std::abort(); }
"""
HARNESS = r"""
static auto &measure(bool cameraWaiting = false) {
  using descriptor_file::stats;
  const auto dataReads = [&] { return stats.manifestReads + stats.otherReads; };
  size_t worker = 0, turns = 0, mostReads = 0;
#ifdef STORAGE_WORKER
  mapView.cameraWaiting = cameraWaiting;
  delivered = 0;
  requestMapStatus();
  serviceMapStorageWork();
  assert(mapView.work && !delivered && !dataReads());
  while (mapView.work) {
    assert(++turns < 1024 && !delivered);
    const auto task = mapView.work;
    mapView.work = nullptr;
    const auto before = stats.manifestReads;
    task(nullptr);
    mostReads = std::max(mostReads, stats.manifestReads - before);
    worker = dataReads();
    assert(!delivered);
    serviceMapStorageWork();
    assert(worker == dataReads());
  }
  assert(delivered == 1 && !mapStorageWork.pending());
#else
  readActiveMapStatusSnapshot();
  mostReads = stats.manifestReads;
#endif
#ifdef WINDOWED_PRESENTATION
  if (cameraWaiting) assert(mostReads <= 16);
#else
  (void)cameraWaiting;
#endif
  std::cout << "ui_data_reads=" << dataReads() - worker
            << " worker_data_reads=" << worker << " worker_turns=" << turns
            << " peak_manifest_reads=" << mostReads << " ";
  return activeMapStatusSnapshotStorage.value;
}


// Also exercise a larger compact manifest with sorted unique names. Use the
// existing FMB payload and test receipt from the repository's stream helper.
static void prepareCompactRoot(const std::string &root, const std::string &id,
                               size_t count) {
  const auto base = kManifest;
  const auto start = base.find('[')+1;
  const auto entry = base.substr(start,base.find("},",start)+1-start);
  const auto key = entry.find("0.fmb");
  kManifest = base.substr(0,start);
  for (size_t i = 0; i < count; ++i) {
    auto item = entry;
    item.replace(key, 1, std::to_string(i + 10000));
    if (i) kManifest.push_back(',');
    kManifest += item;
  }
  kManifest += base.substr(base.find(']'));
  VerifiedMapStreamManifest value;
  MapStreamHeader header;
  header.fileCount = count;
  header.payloadBytes = count*kPayload0.size();
  assert(map_transfer::parseMapStreamManifest(kManifest,header,value.manifest));
  value.manifestReceipt = map_transfer::mapStreamManifestReceipt(
      reinterpret_cast<const uint8_t *>(kManifest.data()), kManifest.size());
  value.signedManifestReceipt = std::string(64,'2');
  value.signatureKeyId = "test-key";
  value.payloadBytes = header.payloadBytes;
  MapStreamInstallSession session(root,id,{256,10000});
  assert(session.onManifest(value,kManifest));
  for (size_t i=0; i<count; ++i)
    consumeFile(session,value,i,kPayload0,MapStreamFileAction::VerifyAndConsume);
  assert(session.onComplete(value));
}
int main() {
  using descriptor_file::stats;
  const auto original = kManifest;
  const std::string id = "review";
  for (size_t count : std::array<size_t,4>{3,32,512,2048}) {
    kManifest = original;
    storage.root = (std::filesystem::current_path() / ("probe-" + std::to_string(count))).string();
    assert(std::filesystem::create_directory(storage.root));
    std::cout << "entries=" << count << std::endl;
    if (count == 3) prepareReadyRoot(storage.root, id);
    else prepareCompactRoot(storage.root,id,count);
    const auto size = kManifest.size();
    MapTransferInstaller installer(storage.root);
    const auto activated = installer.activateReadyStreamMap(id);
    if (!activated.ok) std::cerr << "activation " << activated.code << std::endl;
    assert(activated.ok);
    const auto manifest = storage.root + "/VECTMAP/.maps/" + id + "/.manifest.json";
    struct stat s{};
    assert(::stat(manifest.c_str(), &s) == 0 && static_cast<size_t>(s.st_size) == size);
    descriptor_file::watched = s.st_ino;
    const auto report = [&](const char *name) {
      std::cout << name << " fixture_bytes=" << size << " manifest_bytes=" << stats.manifestBytes
                << " manifest_data_reads=" << stats.manifestReads
                << " manifest_eof_reads=" << stats.manifestEof
                << " other_bytes=" << stats.otherBytes << " other_data_reads=" << stats.otherReads
                << " other_eof_reads=" << stats.otherEof << std::endl;
    };
    activePresentationCacheStorage.value.clear();
    stats = {};
    auto &cold = measure();
    assert(cold.available && cold.activeMap.sessionId == id);
    report("status_cold");
    const auto coldOther = stats.otherBytes;
#ifdef WINDOWED_PRESENTATION
    constexpr unsigned passes = 1;
#else
    constexpr unsigned passes = 2;
#endif
    assert(stats.manifestReads == passes*((size+255)/256) && stats.manifestBytes == passes*size);
    stats = {};
    auto &warm = measure();
    assert(warm.available && warm.activeMap.sessionId == id);
    report("status_warm");
    assert(stats.manifestBytes == 0 && stats.otherBytes && 2*stats.otherBytes < coldOther);
    activePresentationCacheStorage.value.clear();
    stats = {};
    auto &contended = measure(true);
    assert(contended.available && contended.activeMap.sessionId == id);
    assert(stats.manifestBytes == passes * size);
    report("status_camera_waiting");
#ifdef WINDOWED_PRESENTATION
    // A valid backup proves the ready marker only. A changed primary cannot
    // supply display fields for the original selection.
    if (count == 512) {
      std::filesystem::copy_file(manifest, manifest + ".bak");
      writeFile(manifest, kManifest + " ");
      activePresentationCacheStorage.value.clear();
      stats = {};
      auto &damaged = measure(true);
      assert(!damaged.available && damaged.errorCode == "installed_manifest_receipt");
      assert(!damaged.cursor.primary && !damaged.cursor.backup);
      report("status_changed_primary");
    }
#endif
  }
  std::cout << "All storage assertions passed." << std::endl;
}
"""
COUNTERS = r"""
#include <sys/stat.h>
namespace descriptor_file {
inline ino_t watched = 0;
inline struct Counts {
 size_t manifestBytes{}, manifestReads{}, manifestEof{}, otherBytes{}, otherReads{}, otherEof{};
} stats;
"""
COUNT = r"""
  if (watched != 0 && result >= 0) {
    struct stat st{};
    if (::fstat(fd, &st) != 0) std::abort();
    if (st.st_ino == watched) {
      stats.manifestBytes += result;
      if (result) ++stats.manifestReads; else ++stats.manifestEof;
    } else {
      stats.otherBytes += result;
      if (result) ++stats.otherReads; else ++stats.otherEof;
    }
  }
  return result;"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref", default="HEAD")
    args = parser.parse_args()
    sha = sp.check_output(["git","rev-parse","--verify","--end-of-options",
                           args.ref + "^{commit}"],text=True).strip()
    root = Path(sp.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip())
    with tempfile.TemporaryDirectory() as work:
        temp = Path(work)
        archive = temp / "input.tar"
        sp.run(["git", "archive", "-o", str(archive), sha, "esp32/lib",
                "esp32/tools/tests/test_map_stream_install.cpp", "tools/development/checks.json"],
               cwd=root, check=True)
        sp.run(["tar", "-xf", str(archive), "-C", str(temp)], check=True)
        esp = temp / "esp32"
        adapter = esp / "lib/utils/src/descriptor_file.hpp"
        code = adapter.read_text()
        assert code.count("  return result;") >= 1
        code = code.replace("namespace descriptor_file {", "#include <cstdlib>\n"+COUNTERS, 1)
        adapter.write_text(code.replace("  return result;", COUNT, 1))
        fixture = esp / "tools/tests/test_map_stream_install.cpp"
        # Allow the original three-file stream fixture to be resized for the test.
        fixture.write_text(fixture.read_text().replace("const std::string kManifest =",
                                                       "std::string kManifest =", 1))
        ble = (esp / "lib/ble_navigation/ble_navigation.cpp").read_text()
        snapshot = ble[ble.index("struct ActivePresentationCache {"):
                       ble.index("static void appendActiveMapPresentationStatus(")]
        worker = ""
        if (esp / "lib/ble_navigation/map_status_work.hpp").exists():
            start = ble.index("static void runMapStorageWork(")
            end = ble.index("static void processPendingTransferControl()", start)
            worker = "#define STORAGE_WORKER\n" + WORKER
            if "resumeActiveMapPresentation" in snapshot:
                worker += "#define WINDOWED_PRESENTATION\n"
            snapshot, worker = worker + snapshot, ble[start:end]
        (esp / "review.cpp").write_text(SUPPORT + snapshot + worker + HARNESS)
        checks = json.loads((temp / "tools/development/checks.json").read_text())["checks"]
        cmd = next(c["command"] for c in checks if c["id"]=="esp32-host-map-stream-format-host-tests")
        start = cmd.index("g++ -std=c++17 -Wall -Wextra -Werror $test_flags")
        cmd = cmd[start:cmd.index("\n  ${TMPDIR}/${test}",start)].replace("\\\n"," ")
        crypto = sp.check_output(["pkg-config","--cflags","--libs","mbedcrypto"],text=True)
        cmd = cmd.replace("$test_flags", "-I. -DFIRMWARE_DIAGNOSTICS=0")
        cmd = cmd.replace("tools/tests/${test}.cpp","review.cpp")
        cmd = cmd.replace("${TMPDIR}/${test}", "review").replace("$(pkg-config --cflags --libs mbedcrypto)",crypto)
        print("commit", sha, "stream fixtures", flush=True)
        sp.run(shlex.split(cmd), cwd=esp, check=True)
        sp.run(["./review"], cwd=esp, check=True)


if __name__ == "__main__":
    main()
