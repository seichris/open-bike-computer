// Activating a map must need a small fixed amount of memory. The renderer may
// be showing a dense city that leaves about 1.3 MB of PSRAM free, while one
// dense block takes up to 2 MiB as a file and more once decoded. This test
// lets an activation allocate no more than kActivationBudget and gives it the
// smallest and nearly the largest blocks the format allows.
#include "../../lib/map_transfer/map_transfer.hpp"
#include "../../lib/map_transfer/map_selection_anchor.hpp"
#include "../../lib/maps/src/mapBlockFormat.hpp"
#include "../../lib/maps/src/mapBuildingPages.hpp"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <new>
#include <string>
#include <unistd.h>
#include <vector>

#define CHECK(condition)                                                       \
  do {                                                                         \
    if (!(condition)) {                                                        \
      std::fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__,    \
                   #condition);                                                \
      std::exit(1);                                                            \
    }                                                                          \
  } while (0)

// Every allocation is counted; above the armed limit it fails as it would on
// the device.
namespace {
size_t liveBytes = 0, peakBytes = 0, limitBytes = SIZE_MAX;
union alignas(std::max_align_t) AllocationHeader {
  size_t size;
};
} // namespace

void *operator new(size_t size) {
  if (size > limitBytes - std::min(limitBytes, liveBytes))
    throw std::bad_alloc();
  auto *header = static_cast<AllocationHeader *>(
      std::malloc(size + sizeof(AllocationHeader)));
  if (header == nullptr)
    throw std::bad_alloc();
  header->size = size;
  liveBytes += size;
  peakBytes = std::max(peakBytes, liveBytes);
  return header + 1;
}
void operator delete(void *memory) noexcept {
  if (memory == nullptr)
    return;
  auto *header = static_cast<AllocationHeader *>(memory) - 1;
  liveBytes -= header->size;
  std::free(header);
}
void operator delete(void *memory, size_t) noexcept { operator delete(memory); }

namespace {
using Bytes = std::vector<uint8_t>;
using map_transfer::InstallStatus;
using map_transfer::MapManifest;
using map_transfer::MapTransferInstaller;

// Measure the parser separately from activation. Once the output is built,
// only a small amount of temporary storage should have been needed above it.
void testManifestPeak() {
  const MapTransferInstaller installer(".");
  size_t previous = 0;
  for (size_t count : {2047, 2048, 2049}) {
    std::string text = R"({"schemaVersion":1,"mapId":"multi","files":[)";
    for (size_t i = 0; i < count; ++i) {
      if (i) text += ',';
      text += R"({"extra":[{"key":"escaped \" }]"}],"bytes":8,"path":"VECTMAP/multi/+0000+0000/)";
      text += std::to_string(10000 + i);
      text += R"(.fmb","sha256":")" + std::string(64, 'a') + R"("})";
    }
    text += "]}";
    const auto before = liveBytes;
    peakBytes = before;
    {
      MapManifest manifest;
      CHECK(installer.validateManifestText(text, manifest).ok);
      const auto retained = liveBytes - before;
      CHECK(manifest.files.size() == count);
      CHECK(peakBytes - before <= retained + 4096);
      if (previous != 0) CHECK(retained <= previous + 1024);
      previous = retained;
      CHECK(manifest.files.back().bytes == 8);
    }
    CHECK(liveBytes == before);
  }
  // An array of empty objects cannot drive an unbounded allocation before
  // the first file is rejected. Include a delimiter inside a quoted field.
  std::string text = R"({"schemaVersion":1,"mapId":"multi","files":[)";
  for (size_t i = 0; i < 20000; ++i) text += "{},";
  text += R"({"extra":"]"}]})";
  MapManifest manifest;
  const auto before = liveBytes;
  peakBytes = before;
  CHECK(installer.validateManifestText(text, manifest).code == "manifest_path");
  CHECK(peakBytes - before < 4096);
}

constexpr size_t kActivationBudget = 96U * 1024U;
// Two activations differ only by a few short strings such as file paths.
constexpr size_t kStringSlack = 512;
constexpr uint32_t kFingerprint = 0x12345678;

struct Measured {
  InstallStatus status;
  size_t peak = 0;
};
template <typename Work> Measured measure(Work work) {
  const size_t before = liveBytes;
  peakBytes = before;
  limitBytes = before + kActivationBudget;
  Measured result{work(), 0};
  limitBytes = SIZE_MAX;
  result.peak = peakBytes - before;
  return result;
}

void put16(Bytes &out, uint32_t value) {
  out.push_back(static_cast<uint8_t>(value));
  out.push_back(static_cast<uint8_t>(value >> 8U));
}
void put32(Bytes &out, uint32_t value) {
  put16(out, value & 0xFFFFU);
  put16(out, value >> 16U);
}
uint32_t crc(const Bytes &bytes) {
  return map_building_pages::crc32(bytes.data(), bytes.size());
}

// `records` ten-point buildings on a 10-unit raster. Provenance 1 only.
Bytes buildingSection(uint16_t records) {
  Bytes out;
  put16(out, records);
  put16(out, 0);
  put32(out, records * 10U);
  for (uint16_t index = 0; index < records; ++index) {
    const uint16_t x = (index % 128U) * 10U, y = (index / 128U) * 10U;
    out.insert(out.end(), {100, 0, 1, 0});
    put16(out, 120);
    put16(out, 0);
    for (const uint32_t bound : {x + 0U, y + 0U, x + 8U, y + 8U})
      put16(out, bound);
    put16(out, 1);
    put16(out, 10);
    put16(out, 0);
    for (uint16_t point = 0; point < 10; ++point) {
      put16(out, point == 1 || point == 2 ? x + 8U : x);
      put16(out, point == 2 || point == 3 ? y + 8U : y);
    }
    put16(out, 0);
  }
  return out;
}

struct BlockOptions {
  uint16_t names = 1;
  uint16_t glyphsPerRun = 1;
  uint16_t buildings = 1;
  uint16_t glyph = 1;       // every glyph the block uses
  uint16_t swappedRuns = 0; // makes a variant name runs of the wrong size
};

// An FMB v4 block: one street, and `names` labels with one run per size.
Bytes block(const BlockOptions &options) {
  Bytes strings, runs, labels;
  put16(strings, options.names);
  put16(runs, options.names * 3U);
  put32(labels, kFingerprint);
  put16(labels, options.names);
  for (uint16_t name = 0; name < options.names; ++name) {
    put16(strings, 4);
    for (const char letter : {'M', 'a', 'i', 'n'})
      strings.push_back(static_cast<uint8_t>(letter));
    for (uint8_t size = 0; size < 3; ++size) {
      put16(runs, name + 1U);
      runs.push_back(size);
      runs.push_back(static_cast<uint8_t>(options.glyphsPerRun));
      for (uint16_t glyph = 0; glyph < options.glyphsPerRun; ++glyph) {
        put16(runs, options.glyph);
        put16(runs, 0);
        put32(runs, 768);
      }
    }
    put16(labels, 0);
    labels.insert(labels.end(), {0, 0, 5});
    put16(labels, 42);
    labels.insert(labels.end(), {1, 1, 0, 1});
    put16(labels, name + 1U);
    put16(labels, name * 3U + 1U + options.swappedRuns);
    put16(labels, name * 3U + 2U - options.swappedRuns);
    put16(labels, name * 3U + 3U);
    for (const uint32_t value : {10U, 0U, 90U, 0U})
      put16(labels, value);
    labels.insert(labels.end(), {200, 0});
  }
  Bytes out = {'F', 'M', 'B', 4,   0,   0, 1, 0, 0x34, 0x12, 2, 5, 7,
               0,   0,   0,   0,   100, 0, 0, 0, 2,    0,    0, 0, 0,
               0,   100, 0,   0,   0,   'E', 'X', 'T', '4', 4, 0, 0, 0};
  const Bytes sections[] = {strings, runs, labels, buildingSection(options.buildings)};
  uint32_t offset = static_cast<uint32_t>(out.size() + 4U * 16U);
  uint8_t type = 0;
  for (const Bytes &section : sections) {
    out.push_back(++type);
    out.insert(out.end(), {1, 0, 0});
    put32(out, offset);
    put32(out, static_cast<uint32_t>(section.size()));
    put32(out, crc(section));
    offset += static_cast<uint32_t>(section.size());
  }
  for (const Bytes &section : sections)
    out.insert(out.end(), section.begin(), section.end());
  CHECK(out.size() <= map_block_format::kMaximumBlockBytes);
  CHECK(map_block_format::validate(out.data(), out.size()));
  return out;
}

// A one-glyph font in one language.
Bytes font() {
  Bytes face = {1, 0};
  put16(face, 5);
  face.insert(face.end(), 32, 0x5a);
  face.insert(face.end(), {'l', 'a', 't', 'i', 'n'});
  Bytes index, payload;
  for (uint8_t size = 0; size < 3; ++size) {
    put16(index, 1);
    index.push_back(1);
    index.push_back(size);
    for (const uint32_t value : {0U, 0U, 64U, 2U, 2U, 0U})
      put16(index, value);
    for (int bitmap = 0; bitmap < 2; ++bitmap) {
      put32(index, static_cast<uint32_t>(payload.size()));
      put32(index, 5);
      payload.insert(payload.end(), {3, 0, 5, 10, 15});
    }
  }
  Bytes out = {'F', 'M', 'A', '1', 1, 3, 1, 1};
  put32(out, kFingerprint);
  put32(out, 3);
  put32(out, 3);
  put32(out, static_cast<uint32_t>(face.size()));
  put32(out, static_cast<uint32_t>(index.size()));
  put32(out, static_cast<uint32_t>(payload.size()));
  out.insert(out.end(), {2, 'e', 'n'});
  for (const Bytes *part : {&face, &index, &payload})
    out.insert(out.end(), part->begin(), part->end());
  return out;
}

#if MAP_BUILDING_PAGES_RUNTIME_ENABLED
// A sidecar of `pages` equal pages.
Bytes buildingPages(uint16_t pages, uint16_t recordsPerPage) {
  const Bytes section = buildingSection(recordsPerPage);
  Bytes out = {'F', 'M', 'D', '1', map_building_pages::kVersion, 0};
  put16(out, pages);
  put32(out, static_cast<uint32_t>(pages) * recordsPerPage);
  put32(out, static_cast<uint32_t>(pages) * recordsPerPage * 10U);
  for (uint32_t page = 0; page < pages; ++page) {
    put32(out, static_cast<uint32_t>(map_building_pages::kHeaderBytes +
                                     map_building_pages::kEntryBytes * pages +
                                     section.size() * page));
    put32(out, static_cast<uint32_t>(section.size()));
    put32(out, crc(section));
    put16(out, recordsPerPage);
    for (const uint32_t value : {0U, 0U, 0U, 4096U, 4096U})
      put16(out, value);
  }
  for (uint16_t page = 0; page < pages; ++page)
    out.insert(out.end(), section.begin(), section.end());
  return out;
}
#endif

class TemporaryRoot {
public:
  TemporaryRoot() {
    std::string path =
        (std::filesystem::temp_directory_path() / "map-activation-memory-XXXXXX").string();
    CHECK(::mkdtemp(path.data()) != nullptr);
    path_ = path;
  }
  ~TemporaryRoot() { std::filesystem::remove_all(path_); }
  const std::string &path() const { return path_; }

private:
  std::string path_;
};

// A broken pointer can require a second pass over the very same inventory.
// Recovery should need one parsed inventory at a time, plus fixed metadata.
size_t selectionPeak(bool recover) {
  TemporaryRoot root;
  MapTransferInstaller installer(root.path());
  const std::string device(32, 'a');
  installer.setOperationDeviceID(device);
  const std::string maps = root.path() + "/VECTMAP";
  const std::string dir = maps + "/.maps/selection";
  std::filesystem::create_directories(dir + "/+0000+0000");
  const auto digest = [](const std::string &text) {
    return map_transfer::sha256Hex(
        reinterpret_cast<const uint8_t *>(text.data()), text.size());
  };
  const std::string payload = "12345678";
  const auto hash = digest(payload);
  constexpr size_t count = 512;
  std::string text = R"({"schemaVersion":1,"mapId":"multi","files":[)";
  for (size_t i = 0; i < count; ++i) {
    const auto suffix = "/+0000+0000/" + std::to_string(i) + ".fmb";
    CHECK(std::ofstream(dir + suffix, std::ios::binary) << payload);
    if (i) text += ',';
    text += R"({"path":"VECTMAP/multi)" + suffix +
            R"(","bytes":8,"sha256":")" + hash + R"("})";
  }
  text += "]}";
  const auto receipt = digest(text);
  const std::string fields =
      R"("mapId":"multi","sessionId":"selection","manifestReceipt":")" +
      receipt + R"(","signedManifestReceipt":")" + digest("signed:" + receipt) + "\"";
  const auto selection = "{" + fields + R"(,"root":"/VECTMAP/.maps/selection"})";
  CHECK(std::ofstream(dir + "/.manifest.json") << text);
  CHECK(std::ofstream(dir + "/.verified.sha256") << receipt);
  CHECK(std::ofstream(dir + "/.ready") << "{" << fields <<
        R"(,"protocolVersion":2,"streamFormatVersion":1,"validationVersion":1,)" <<
        R"("fileCount":)" << count << R"(,"payloadBytes":)" << count * payload.size() << "}");
  CHECK(std::ofstream(dir + "/.activation-consumed") << "{" << fields << R"(,"operationID":""})");
  CHECK(std::ofstream(maps + "/.selection-anchor-0") <<
        map_transfer::selection_anchor::encode({1, device, "", selection}));
  CHECK(std::ofstream(maps + "/active-map.json") << (recover ? "{broken" : selection));

  const auto before = liveBytes;
  peakBytes = before;
  map_transfer::ActiveMapSelection selected;
  CHECK(installer.selectInstalledMap("selection", receipt, true, &selected).ok);
  CHECK(selected.sessionId == "selection");
  return peakBytes - before;
}

void testSelectionPeak() {
  const size_t healthy = selectionPeak(false);
  const size_t recovery = selectionPeak(true);
  std::printf("selection peak %zu, pointer recovery peak %zu\n", healthy, recovery);
  CHECK(recovery <= healthy + 32 * 1024);
}

struct StagedMap {
  TemporaryRoot root;
  MapTransferInstaller installer{root.path()};
  std::string directory = installer.stagingRoot("session");
  std::string files;

  void add(const std::string &name, const Bytes &bytes) {
    const std::string path = "VECTMAP/map/" + name;
    const std::filesystem::path file = directory + "/" + path;
    std::filesystem::create_directories(file.parent_path());
    std::ofstream(file, std::ios::binary)
        .write(reinterpret_cast<const char *>(bytes.data()),
               static_cast<std::streamsize>(bytes.size()));
    files += (files.empty() ? "" : ",") + std::string("{\"path\":\"") + path +
             "\",\"bytes\":" + std::to_string(bytes.size()) + ",\"sha256\":\"" +
             map_transfer::sha256Hex(bytes.data(), bytes.size()) + "\"}";
  }
  MapManifest finish(uint32_t buildings) {
    const std::string count = std::to_string(buildings);
    const std::string text =
        "{\"schemaVersion\":1,\"mapId\":\"map\",\"target\":{"
        "\"renderer\":\"esp32-fmb\",\"formatVersion\":3,\"labelProfileVersion\":1,"
        "\"labelLanguages\":[\"en\"],\"internationalFallback\":\"en\","
        "\"buildingProfileVersion\":1},\"buildings\":{\"recordCount\":" + count +
        ",\"explicitHeightCount\":0,\"levelsHeightCount\":" + count +
        ",\"inheritedHeightCount\":0,\"localMedianHeightCount\":0,"
        "\"classDefaultHeightCount\":0},\"files\":[" + files + "]}\n";
    std::ofstream(directory + "/manifest.json", std::ios::binary) << text;
    MapManifest manifest;
    const InstallStatus status = installer.validateManifestText(text, manifest);
    if (!status.ok)
      std::fprintf(stderr, "%s: %s\n", status.code.c_str(), status.message.c_str());
    CHECK(status.ok);
    return manifest;
  }
};

size_t activate(StagedMap &map, uint32_t buildings) {
  map.add("assets/street-labels.fma", font());
  MapManifest manifest = map.finish(buildings);
  const Measured contracts = measure([&] {
    return map.installer.validateLabelContracts(map.directory, manifest, true);
  });
  const Measured whole = measure(
      [&] { return map.installer.activateStagedMap("session", manifest); });
  std::printf("contracts %s peak %zu, activation %s peak %zu\n",
              contracts.status.code.c_str(), contracts.peak,
              whole.status.code.c_str(), whole.peak);
  CHECK(contracts.status.ok);
  CHECK(whole.status.ok);
  return contracts.peak;
}

void testMemoryDoesNotDependOnTheMap() {
  StagedMap small;
  small.add("+0000+0000/0_0.fmb", block({}));
  const size_t smallPeak = activate(small, 1);

  BlockOptions dense;
  dense.names = 2048;
  dense.glyphsPerRun = 20;
  dense.buildings = map_block_format::kMaximumBuildings;
  const Bytes denseBlock = block(dense);
  CHECK(denseBlock.size() > 1800U * 1024U);
  StagedMap city;
  city.add("+0000+0000/0_0.fmb", denseBlock);
  city.add("+0000+0000/1_0.fmb", denseBlock);
  CHECK(activate(city, 2U * dense.buildings) <= smallPeak + kStringSlack);
}

std::string contractError(const Bytes &blockBytes, uint32_t buildings) {
  StagedMap map;
  map.add("+0000+0000/0_0.fmb", blockBytes);
  map.add("assets/street-labels.fma", font());
  auto manifest = map.finish(buildings);
  const auto status = map.installer.validateLabelContracts(map.directory, manifest, true);
  using Mode = map_transfer::MapTransferInstaller::BlockDigest;
  const auto verify = [&] {
    return map.installer.validateLabelContracts(
        map.directory, manifest, true, {}, Mode::DuringValidation);
  };
  CHECK(verify().code == status.code);
  auto &file = manifest.files.front();
  const auto digest = file.sha256;
  file.sha256.assign(64, '0');
  CHECK(verify().code == "stream_payload_integrity");
  file.sha256 = digest;
  CHECK(std::filesystem::remove(map.directory + "/" + file.path));
  CHECK(verify().code == "stream_payload_integrity");
  return status.code;
}

void testBrokenContractsAreStillRefused() {
  CHECK(contractError(block({}), 1) == "ok");
  BlockOptions missingGlyph;
  missingGlyph.glyph = 2;
  CHECK(contractError(block(missingGlyph), 1) == "label_block_contract");
  BlockOptions wrongRuns;
  wrongRuns.swappedRuns = 1;
  CHECK(contractError(block(wrongRuns), 1) == "label_block_contract");
  CHECK(contractError(block({}), 2) == "building_block_contract");
  Bytes damaged = block({});
  damaged.back() ^= 1;
  CHECK(contractError(damaged, 1) == "label_block_contract");
  Bytes cut = block({});
  cut.pop_back();
  CHECK(contractError(cut, 1) == "label_block_contract");
  Bytes otherVersion = block({});
  otherVersion[3] = 3;
  CHECK(contractError(otherVersion, 1) == "label_block_version");
  CHECK(contractError({'F', 'M'}, 1) == "label_block_version");
}

#if MAP_BUILDING_PAGES_RUNTIME_ENABLED
void testMemoryDoesNotDependOnBuildingPages() {
  BlockOptions unpaged;
  unpaged.buildings = 0;
  const auto paged = [&](uint16_t recordsPerPage) {
    StagedMap map;
    map.add("+0000+0000/0_0.fmb", block(unpaged));
    map.add("+0000+0000/0_0.fmd", buildingPages(3, recordsPerPage));
    return activate(map, 3U * recordsPerPage);
  };
  const size_t smallPeak = paged(1);
  CHECK(paged(map_block_format::kMaximumBuildings) <= smallPeak + kStringSlack);

  Bytes damaged = buildingPages(1, 2);
  // The height class of a record counts towards the manifest totals.
  const size_t section = map_building_pages::kHeaderBytes + map_building_pages::kEntryBytes;
  damaged[section + 8 + 2] = 3;
  const Bytes page(damaged.begin() + static_cast<std::ptrdiff_t>(section), damaged.end());
  Bytes checksum;
  put32(checksum, crc(page));
  std::copy(checksum.begin(), checksum.end(),
            damaged.begin() + map_building_pages::kHeaderBytes + 8);
  StagedMap map;
  map.add("+0000+0000/0_0.fmb", block(unpaged));
  map.add("+0000+0000/0_0.fmd", damaged);
  map.add("assets/street-labels.fma", font());
  CHECK(map.installer.validateLabelContracts(map.directory, map.finish(2), true).code ==
        "building_block_contract");
}
#endif
} // namespace

int main() {
  testManifestPeak();
  testSelectionPeak();
  testMemoryDoesNotDependOnTheMap();
  testBrokenContractsAreStillRefused();
#if MAP_BUILDING_PAGES_RUNTIME_ENABLED
  testMemoryDoesNotDependOnBuildingPages();
#endif
  std::puts("map activation memory tests passed");
  return 0;
}
