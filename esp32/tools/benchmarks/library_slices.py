"""Count manifest data reads before yielding and through completion on a Git revision.

Run from a repository checkout using tools/dev-env python esp32/tools/benchmarks/library_slices.py --ref <commit>.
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
static struct { std::string root; } storage;
"""
HARNESS = r"""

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
    MapTransferInstaller::LibraryFileCheck check;
    check.sessionId = id;
    stats = {};
    unsigned calls = 0;
    // Allow entry. A render request is due on the next yield poll.
    auto first = installer.resumeInstalledMapCheck(check,[&]{return calls++ > 0;});
    assert(first.code == "library_deferred" && calls == 2 && check.nextFile == 0);
    report("availability_before_yield");
    const auto firstReads = stats.manifestReads;
    assert(installer.resumeInstalledMapCheck(check, nullptr).ok);
    assert(check.map.filesChecked && check.map.available);
    report("availability_total");
    const auto totalReads = stats.manifestReads;
    MapTransferInstaller::ContentsCheck contents;
    contents.sessionId = id;
    stats = {};
    calls = 0;
    auto opened = installer.resumeContentsCheck(contents,[&]{return calls++ > 0;});
    assert(opened.code == "library_deferred" && calls == 2 && contents.nextFile == 0);
    report("contents_before_yield");
    assert(firstReads == stats.manifestReads);
    assert(installer.resumeContentsCheck(contents, nullptr).code == "library_contents_proven");
    report("contents_total");
    assert(totalReads == stats.manifestReads);
    // Allow the same script to run against both baseline and sliced sources.
    const size_t reads = (size + 255) / 256;
    assert((firstReads == 3*reads && totalReads == firstReads) ||
           (firstReads <= 16 && totalReads == reads));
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
    sha = sp.check_output(["git", "rev-parse", "--verify", "--end-of-options",
                           args.ref + "^{commit}"], text=True).strip()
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
        (esp / "review.cpp").write_text(SUPPORT + HARNESS)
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
