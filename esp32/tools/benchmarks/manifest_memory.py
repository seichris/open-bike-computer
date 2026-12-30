"""Measure peak live allocation requests during production manifest parsing.

Run tools/dev-env python esp32/tools/benchmarks/manifest_memory.py --ref <commit>.
The host allocator includes one input buffer. It does not model PSRAM or RSS.
"""
import argparse
import json
from pathlib import Path
import shlex
import subprocess as sp
import tempfile

HARNESS = r"""
using namespace map_transfer;
static std::string fixture(size_t count) {
  std::string text = R"({"files":[)";
  for (size_t i=0; i<count; ++i) {
    if (i) text += ',';
    text += R"({"bytes":8,"path":"VECTMAP/multi/+0000+0000/)";
    text += std::to_string(10000+i);
    text += R"(.fmb","sha256":"8b359fbdc6bda4e7f061783a8ed844e7733d6573881cf302b7d2833981848f7b"})";
  }
  text += R"(],"mapId":"multi","schemaVersion":1,"target":{"formatVersion":1,"minFirmwareVersion":"0.0.0","renderer":"esp32-fmb"}})";
  return text;
}

int main() {
  const MapTransferInstaller installer(".");
  for (size_t count : {3,32,512,2047,2048,2049,8192,8193,15000}) {
    // The generator's storage is outside the measurement. Count one exactly
    // sized input buffer in the same form that MapReadFile::readAll uses.
    const std::string source = fixture(count);
    CHECK(source.size() <= 2097152);
    const auto before = liveBytes;
    peakBytes = before;
    allocations = 0;
    {
      std::string input;
      input.resize(source.size());
      std::copy(source.begin(),source.end(),input.begin());
      const size_t inputBytes = liveBytes-before;
      MapManifest manifest;
      const auto status = installer.validateManifestText(input,manifest);
      const auto peak=peakBytes-before;
      const auto retained=liveBytes-before-inputBytes;
      const auto allocationCount=allocations;
      CHECK(status.ok && manifest.mapId=="multi" && manifest.files.size()==count);
      for (size_t i=0; i<count; ++i) {
        const auto &file = manifest.files[i];
        const auto name = "+0000+0000/" + std::to_string(i+10000) + ".fmb";
        CHECK(file.path=="VECTMAP/multi/"+name);
        CHECK(file.publishPath=="VECTMAP/"+name);
        CHECK(file.bytes==8 && file.sha256=="8b359fbdc6bda4e7f061783a8ed844e7733d6573881cf302b7d2833981848f7b");
      }
      std::printf("entries=%zu text=%zu input=%zu peak=%zu retained_excluding_input=%zu allocations=%zu\n",
                  count,input.size(),inputBytes,peak,retained,allocationCount);
    }
    CHECK(liveBytes==before);
  }
  // Sample validation failures for both builds, including late failures.
  for (const size_t index : {0, 511}) {
    auto input=fixture(512);
    const auto path=input.find(std::to_string(index+10000)+".fmb");
    CHECK(path!=std::string::npos);
    input.replace(path+5,4,".zzz");
    MapManifest manifest;
    auto status=installer.validateManifestText(input,manifest);
    CHECK(!status.ok && status.code=="manifest_path");
  }
  std::puts("File records and rejection assertions passed.");
}
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref", default="HEAD")
    args = parser.parse_args()
    sha = sp.check_output(["git", "rev-parse", "--verify", "--end-of-options",
                           args.ref + "^{commit}"], text=True).strip()
    root = Path(sp.check_output(["git","rev-parse","--show-toplevel"],text=True).strip())
    with tempfile.TemporaryDirectory() as work:
        temp = Path(work)
        archive = temp / "input.tar"
        sp.run(["git","archive","-o",str(archive),sha,"esp32/lib",
                "esp32/tools/tests/test_map_activation_memory.cpp","tools/development/checks.json"],
               cwd=root,check=True)
        sp.run(["tar","-xf",str(archive),"-C",str(temp)],check=True)
        esp = temp / "esp32"
        tests = esp / "tools/tests"
        tracker = (tests/"test_map_activation_memory.cpp").read_text()
        tracker = tracker[:tracker.index("namespace {\nusing Bytes")]
        tracker = tracker.replace("size_t liveBytes = 0", "size_t allocations = 0, liveBytes = 0")
        tracker = tracker.replace("  liveBytes += size;", "  ++allocations; liveBytes += size;")
        (tests/"memory.cpp").write_text(tracker + HARNESS)
        checks = json.loads((temp/"tools/development/checks.json").read_text())["checks"]
        cmd = next(c["command"] for c in checks if c["id"]=="esp32-host-map-transfer-host-tests")
        start = cmd.index("g++ -std=c++17 -DMAP_POIS_RUNTIME_ENABLED=${poi_runtime}")
        cmd = cmd[start:cmd.index("\n${TMPDIR}/test_map_transfer",start)].replace("\\\n"," ")
        cmd = cmd.replace("${poi_runtime}","0 -DFIRMWARE_DIAGNOSTICS=0")
        cmd = cmd.replace("tools/tests/test_map_transfer.cpp","tools/tests/memory.cpp")
        cmd = cmd.replace("${TMPDIR}/test_map_transfer","memory")
        print("commit", sha, "synthetic manifest allocation probe", flush=True)
        sp.run(shlex.split(cmd), cwd=esp, check=True)
        sp.run(["./memory"], cwd=esp, check=True)


if __name__ == "__main__":
    main()
