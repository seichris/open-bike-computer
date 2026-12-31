#include "../../lib/map_transfer/map_transfer.hpp"
#include "../../lib/map_transfer/map_renderer_status.hpp"
#include "../../lib/map_transfer/map_selection_anchor.hpp"
#include "../../lib/maps/src/mapBlockFormat.hpp"
#include "../../lib/maps/src/mapNearbyStorage.hpp"

#include <cassert>
#include <cerrno>
#include <cstring>
#include <cstdlib>
#include <fcntl.h>
#include <fstream>
#include <iostream>
#include <new>
#include <sstream>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <utility>
#include <vector>

// One-shot failure, armed only at the label-validation boundary below.
static size_t rejectAllocationSize = 0;
static bool rejectWorkspace = false; // The next allocation of 16 KiB or more.
static unsigned rejectedAllocations = 0;
void *operator new(size_t size) {
  if ((rejectAllocationSize != 0 && size == rejectAllocationSize) ||
      (rejectWorkspace && size >= 16U * 1024U)) {
    rejectAllocationSize = 0;
    rejectWorkspace = false;
    ++rejectedAllocations;
    throw std::bad_alloc();
  }
  if (void *memory = std::malloc(size == 0 ? 1 : size))
    return memory;
  throw std::bad_alloc();
}
void operator delete(void *memory) noexcept { std::free(memory); }
#if defined(__cpp_sized_deallocation)
void operator delete(void *memory, size_t) noexcept { std::free(memory); }
#endif

using map_transfer::root_state::ContentsState;
using map_transfer::ActivationBeginResult;
using map_transfer::ActivationStatus;
using map_transfer::ActiveMapSelection;
using map_transfer::MapActivationState;
using map_transfer::MapManifest;
using map_transfer::MapTransferInstaller;
using map_transfer::Sha256Hasher;
using map_transfer::sha256Hex;

class MetadataWriteFailingInstaller : public MapTransferInstaller {
public:
  using MapTransferInstaller::MapTransferInstaller;

protected:
  bool writeTextFileAtomic(const std::string &path,
                           const std::string &text) const override {
    constexpr const char *activeSuffix = "/VECTMAP/active-map.json";
    constexpr size_t activeSuffixLength = 24;
    if (path.size() >= activeSuffixLength &&
        path.rfind(activeSuffix) == path.size() - activeSuffixLength) {
      return false;
    }
    return MapTransferInstaller::writeTextFileAtomic(path, text);
  }
};

static bool exists(const std::string &path) {
  struct stat st;
  return ::stat(path.c_str(), &st) == 0;
}

static void writeFile(const std::string &path, const std::string &text) {
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  assert(out.good());
  out << text;
}

static std::string readFile(const std::string &path) {
  std::ifstream in(path, std::ios::binary);
  assert(in.good());
  std::stringstream buffer;
  buffer << in.rdbuf();
  return buffer.str();
}

static std::string tempRoot() {
  std::string tmpl = "/tmp/open-bike-map-transfer-XXXXXX";
  char *buffer = tmpl.data();
  char *created = ::mkdtemp(buffer);
  assert(created != nullptr);
  return std::string(created);
}

static std::string sha(const std::string &text) {
  return sha256Hex(reinterpret_cast<const uint8_t *>(text.data()), text.size());
}

static std::string validFmb(uint8_t version = 1) {
  const char bytes[] = {'F', 'M', 'B', static_cast<char>(version), 0, 0, 0, 0};
  return std::string(bytes, sizeof(bytes));
}

static std::string validFmp() { return "Polygons:0\nPolylines:0\n"; }

static void appendLe16(std::vector<uint8_t> &data, uint16_t value) {
  data.push_back(static_cast<uint8_t>(value));
  data.push_back(static_cast<uint8_t>(value >> 8U));
}

static void appendLe32(std::vector<uint8_t> &data, uint32_t value) {
  for (uint8_t shift = 0; shift < 32; shift += 8)
    data.push_back(static_cast<uint8_t>(value >> shift));
}

static uint32_t crc32(const std::vector<uint8_t> &data) {
  uint32_t crc = 0xFFFFFFFFU;
  for (const uint8_t byte : data) {
    crc ^= byte;
    for (uint8_t bit = 0; bit < 8; ++bit)
      crc = (crc >> 1U) ^ (0xEDB88320U & (0U - (crc & 1U)));
  }
  return crc ^ 0xFFFFFFFFU;
}

static std::string emptyLabelFmb(uint32_t fingerprint, uint8_t version = 3,
                                 bool withPoi = false, uint16_t poiCount = 1) {
  std::vector<uint8_t> data = {
      'F', 'M', 'B', version, 0, 0, 0, 0, 'E', 'X', 'T',
      static_cast<uint8_t>('0' + version), version, 0, 0, 0};
  std::vector<uint8_t> labels;
  appendLe32(labels, fingerprint);
  appendLe16(labels, 0);
  std::vector<std::vector<uint8_t>> sections = {{0, 0}, {0, 0}, labels};
  if (version >= 4)
    sections.push_back({0, 0, 0, 0, 0, 0, 0, 0});
  if (version >= 5)
    sections.push_back({1, 0, 20, 0, 100, 0, 0, 0, 0, 0, 0, 0});
  if (version >= 6) {
    std::vector<uint8_t> pois;
    appendLe16(pois, withPoi ? poiCount : 0);
    appendLe16(pois, 8);
    appendLe32(pois, withPoi ? 1 : 0);
    for (uint16_t index = 0; withPoi && index < poiCount; ++index) {
      appendLe16(pois, 120 + index);
      appendLe16(pois, 80);
      pois.insert(pois.end(), {1, 2, 0, 0});
    }
    sections.push_back(std::move(pois));
  }
  uint32_t offset =
      static_cast<uint32_t>(data.size() + sections.size() * 16U);
  for (uint8_t index = 0; index < sections.size(); ++index) {
    data.push_back(index + 1);
    data.push_back(1);
    appendLe16(data, 0);
    appendLe32(data, offset);
    appendLe32(data, static_cast<uint32_t>(sections[index].size()));
    appendLe32(data, crc32(sections[index]));
    offset += sections[index].size();
  }
  for (const auto &section : sections)
    data.insert(data.end(), section.begin(), section.end());
  return std::string(reinterpret_cast<const char *>(data.data()), data.size());
}

static std::string emptyFontAsset(uint32_t fingerprint) {
  const std::vector<uint8_t> language = {2, 'e', 'n'};
  std::vector<uint8_t> face = {1, 0};
  appendLe16(face, 5);
  face.insert(face.end(), 32, 0x5a);
  face.insert(face.end(), {'l', 'a', 't', 'i', 'n'});
  std::vector<uint8_t> data = {'F', 'M', 'A', '1', 1, 3, 1, 1};
  appendLe32(data, fingerprint);
  appendLe32(data, 0);
  appendLe32(data, static_cast<uint32_t>(language.size()));
  appendLe32(data, static_cast<uint32_t>(face.size()));
  appendLe32(data, 0);
  appendLe32(data, 0);
  data.insert(data.end(), language.begin(), language.end());
  data.insert(data.end(), face.begin(), face.end());
  return std::string(reinterpret_cast<const char *>(data.data()), data.size());
}

static std::string poiIndexOneBlock(int32_t x, int32_t y,
                                    uint32_t sectionOffset,
                                    uint32_t sectionBytes, uint16_t count = 1) {
  std::vector<uint8_t> body;
  appendLe32(body, static_cast<uint32_t>(x));
  appendLe32(body, static_cast<uint32_t>(y));
  appendLe32(body, 1);
  appendLe16(body, count);
  for (int category = 1; category < 5; ++category)
    appendLe16(body, 0);
  appendLe32(body, sectionOffset);
  appendLe32(body, sectionBytes);
  appendLe16(body, 0);
  assert(body.size() == 32);
  std::vector<uint8_t> data = {'F', 'P', 'I', '1'};
  appendLe16(data, 32);
  appendLe16(data, 0);
  appendLe32(data, 1);
  appendLe32(data, crc32(body));
  data.insert(data.end(), body.begin(), body.end());
  return std::string(reinterpret_cast<const char *>(data.data()), data.size());
}

static void testNearbyIndexReadsYieldBetweenBatches() {
  const std::string root = tempRoot();
  assert(::system((std::string("mkdir -p ") + root + "/assets").c_str()) == 0);
  std::vector<uint8_t> table;
  for (int x = 0; x < 1000; ++x) {
    const auto row = poiIndexOneBlock(x, 0, 142, 16);
    table.insert(table.end(), row.begin() + 16, row.end());
  }
  std::vector<uint8_t> bytes{'F', 'P', 'I', '1'};
  appendLe16(bytes, 32);
  appendLe16(bytes, 0);
  appendLe32(bytes, 1000);
  appendLe32(bytes, crc32(table));
  bytes.insert(bytes.end(), table.begin(), table.end());
  writeFile(root + "/assets/nearby-pois.fpi", std::string(bytes.begin(), bytes.end()));
  // No restaurants: the query must not try to open any block, but it must
  // still resume between bounded reads while validating the full index CRC.
  map_nearby_storage::SearchCursor query(root, {0, 0}, 2, 10000);
  size_t slices = 0;
  while (!query.step()) {
    assert(query.result().count == 0);
    assert(++slices < 20);
  }
  assert(slices >= 9);
  assert(query.result().status == map_nearby_storage::Status::Ok);
  assert(query.result().count == 0 && query.result().searchedBlocks == 0);
}

static void testTargetFiveIndexMatchesSignedBlocks() {
  const std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string mapId = "map-pois";
  const std::string blockPath = "VECTMAP/map-pois/+000+000/0_0.fmb";
  const std::string indexPath = "VECTMAP/map-pois/assets/nearby-pois.fpi";
  const std::string fontPath = "VECTMAP/map-pois/assets/street-labels.fma";
  const std::string block = emptyLabelFmb(0x12345678, 6, true);
  const std::string font = emptyFontAsset(0x12345678);
  const std::string index = poiIndexOneBlock(0, 0, 142, 16);
  const auto manifestText = [&](const std::string &indexBytes) {
    return "{\"schemaVersion\":1,\"mapId\":\"" + mapId +
           "\",\"target\":{\"renderer\":\"esp32-fmb\","
           "\"formatVersion\":5,\"labelProfileVersion\":1,"
           "\"labelLanguages\":[\"en\"],\"internationalFallback\":\"en\","
           "\"buildingProfileVersion\":1,\"poiProfileVersion\":1,"
           "\"poiIndexProfileVersion\":1,\"requestedFeatures\":["
           "\"3d-buildings\",\"map-pois\",\"street-labels\"]},"
           "\"nearbyCoverage\":{\"blockSizeMeters\":4096,"
           "\"blocks\":[[0,0]],\"profileVersion\":1},"
           "\"layers\":{\"contours\":\"not-included\"},"
           "\"buildings\":{\"recordCount\":0,\"explicitHeightCount\":0,"
           "\"levelsHeightCount\":0,\"inheritedHeightCount\":0,"
           "\"localMedianHeightCount\":0,\"classDefaultHeightCount\":0},"
           "\"pois\":{\"recordCount\":1,\"shopsCount\":1,"
           "\"restaurantsAndCafesCount\":0,\"publicToiletsCount\":0,"
           "\"gasStationsCount\":0,\"bicycleServicesCount\":0},"
           "\"files\":[{\"path\":\"" + blockPath + "\",\"bytes\":" +
           std::to_string(block.size()) + ",\"sha256\":\"" + sha(block) +
           "\"},{\"path\":\"" + indexPath + "\",\"bytes\":" +
           std::to_string(indexBytes.size()) + ",\"sha256\":\"" +
           sha(indexBytes) + "\"},{\"path\":\"" + fontPath +
           "\",\"bytes\":" + std::to_string(font.size()) +
           ",\"sha256\":\"" + sha(font) + "\"}]}\n";
  };
  const auto stage = [&](const std::string &session,
                         const std::string &indexBytes) {
    const std::string directory = installer.stagingRoot(session);
    assert(::system((std::string("mkdir -p ") + directory +
                     "/VECTMAP/map-pois/+000+000 " + directory +
                     "/VECTMAP/map-pois/assets").c_str()) == 0);
    writeFile(directory + "/" + blockPath, block);
    writeFile(directory + "/" + fontPath, font);
    writeFile(directory + "/" + indexPath, indexBytes);
    writeFile(directory + "/manifest.json", manifestText(indexBytes));
  };

  stage("session-pois", index);
  MapManifest parsed;
  const auto valid = installer.validateStagedMap("session-pois", parsed);
  if (!valid.ok) std::cerr << valid.code << ": " << valid.message << "\n";
  assert(valid.ok);
  assert(installer.activateStagedMap("session-pois", parsed).ok);
  ActiveMapSelection active;
  assert(installer.readActiveMap(active).ok);
  assert(active.target.formatVersion == 5);
  assert(active.target.poiProfileVersion == 1);
  assert(active.target.poiIndexProfileVersion == 1);
  assert(active.target.poiRecordCount == 1);
  assert(!active.target.contoursIncluded);
  assert(active.target.poiIndexSha256 == sha(index));
  // Golden bytes recorded from the operator+ serializers before they became
  // in-place appends: an unchanged manifest must keep its persisted receipt
  // and active-map metadata byte for byte.
  assert(readFile(root + active.root + "/.verified.sha256") ==
         "9b665e07393055d7cc4e24ee9e3fbe3143845b6bbdb3ccf1c4aa9bbea5a46ff0");
  assert(readFile(root + "/VECTMAP/active-map.json") ==
         "{\"mapId\":\"map-pois\",\"sessionId\":\"session-pois\","
         "\"root\":\"/VECTMAP/.maps/session-pois\",\"renderer\":\"esp32-fmb\","
         "\"formatVersion\":5,\"labelProfileVersion\":1,"
         "\"labelLanguages\":[\"en\"],\"internationalFallback\":\"en\","
         "\"buildingProfileVersion\":1,\"poiProfileVersion\":1,"
         "\"poiIndexProfileVersion\":1,\"poiRecordCount\":1,"
         "\"contoursIncluded\":0,\"poiIndexSha256\":\"" + sha(index) +
         "\"}\n");

  const std::string installedRoot = root + active.root;
  std::string status;
  map_transfer::appendRendererLayerStatus(status, active.target, false, true);
  assert(status.find("\"poiIndexHealthy\":true") != std::string::npos);
  assert(status.find("\"fontAssetHealthy\":false") != std::string::npos);
  assert(status.find("\"contourLayerIncluded\":false") != std::string::npos);
  assert(!map_nearby_storage::invalidatesHealth(map_nearby_storage::Status::ReadFailed));
  assert(!map_nearby_storage::invalidatesHealth(map_nearby_storage::Status::ResourceRejected));
  assert(map_nearby_storage::invalidatesHealth(map_nearby_storage::Status::Corrupt));
  map_nearby_storage::SearchCursor cursor(installedRoot, {0, 0}, 1, 10000);
  size_t slices = 0;
  while (!cursor.step()) {
    ++slices; // a pending render may run here without resetting query progress
    assert(cursor.result().count == 0);
  }
  assert(slices >= 6 && cursor.result().count == 1);
  const auto nearby = map_nearby_storage::search(
      installedRoot, {0.0, 0.0}, 1U, 10000.0);
  assert(nearby.status == map_nearby_storage::Status::Ok);
  assert(nearby.count == 1 && nearby.searchedBlocks == 1);
  assert(nearby.places[0].category == 1);
  assert(nearby.places[0].directDistanceM > 100.0 &&
         nearby.places[0].directDistanceM < 200.0);
  const auto noRestaurants = map_nearby_storage::search(
      installedRoot, {0.0, 0.0}, 2U, 10000.0);
  assert(noRestaurants.status == map_nearby_storage::Status::Ok &&
         noRestaurants.count == 0);
  auto cancel = [](void *) { return true; };
  const auto cancelled = map_nearby_storage::search(
      installedRoot, {0.0, 0.0}, 1U, 10000.0, cancel);
  assert(cancelled.status == map_nearby_storage::Status::Cancelled);

  std::string damagedBlock = block;
  damagedBlock.back() ^= 1;
  writeFile(installedRoot + "/+000+000/0_0.fmb", damagedBlock);
  const auto damaged = map_nearby_storage::search(
      installedRoot, {0.0, 0.0}, 1U, 10000.0);
  assert(damaged.status == map_nearby_storage::Status::Corrupt &&
         damaged.count == 0);

  // Three record batches are required. Simulate returning to the render loop
  // between batches, and prove no incomplete top-ten set leaks to the UI.
  constexpr uint16_t denseCount = 513;
  writeFile(installedRoot + "/+000+000/0_0.fmb",
            emptyLabelFmb(0x12345678, 6, true, denseCount));
  writeFile(installedRoot + "/assets/nearby-pois.fpi",
            poiIndexOneBlock(0, 0, 142, 8 + denseCount * 8, denseCount));
  map_nearby_storage::SearchCursor dense(installedRoot, {0, 0}, 1, 10000);
  size_t denseSlices = 0;
  while (!dense.step()) {
    assert(dense.result().count == 0);
    assert(++denseSlices < 30);
  }
  assert(denseSlices >= 8 && dense.result().count == 10);
  assert(dense.result().places[0].recordOrdinal == 0);
  assert(dense.result().places[9].recordOrdinal == 9);
  map_nearby_storage::SearchCursor interrupted(installedRoot, {0, 0}, 1, 10000);
  assert(!interrupted.step());
  assert(interrupted.step(cancel));
  assert(interrupted.result().status == map_nearby_storage::Status::Cancelled);
  assert(interrupted.result().count == 0);

  const std::string mismatched = poiIndexOneBlock(1, 0, 142, 16);
  stage("session-pois-mismatch", mismatched);
  const auto rejected = installer.validateStagedMap("session-pois-mismatch", parsed);
  assert(!rejected.ok && rejected.code == "poi_index_contract");
}

static void writeLe16(std::ofstream &out, uint16_t value) {
  const uint8_t bytes[] = {static_cast<uint8_t>(value & 0xff),
                           static_cast<uint8_t>((value >> 8) & 0xff)};
  out.write(reinterpret_cast<const char *>(bytes), sizeof(bytes));
}

static void writeLe32(std::ofstream &out, uint32_t value) {
  const uint8_t bytes[] = {static_cast<uint8_t>(value & 0xff),
                           static_cast<uint8_t>((value >> 8) & 0xff),
                           static_cast<uint8_t>((value >> 16) & 0xff),
                           static_cast<uint8_t>((value >> 24) & 0xff)};
  out.write(reinterpret_cast<const char *>(bytes), sizeof(bytes));
}

static void
writeStoredZip(const std::string &path,
               const std::vector<std::pair<std::string, std::string>> &entries,
               bool includeCentralDirectory = true) {
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  assert(out.good());
  for (const auto &entry : entries) {
    writeLe32(out, 0x04034b50);
    writeLe16(out, 20);
    writeLe16(out, 0);
    writeLe16(out, 0);
    writeLe16(out, 0);
    writeLe16(out, 0);
    writeLe32(out, 0);
    writeLe32(out, static_cast<uint32_t>(entry.second.size()));
    writeLe32(out, static_cast<uint32_t>(entry.second.size()));
    writeLe16(out, static_cast<uint16_t>(entry.first.size()));
    writeLe16(out, 0);
    out.write(entry.first.data(),
              static_cast<std::streamsize>(entry.first.size()));
    out.write(entry.second.data(),
              static_cast<std::streamsize>(entry.second.size()));
  }
  if (includeCentralDirectory)
    writeLe32(out, 0x02014b50);
  out.close();
  assert(out.good());
}

static void prepareInterruptedSelectedVersion(const std::string &root,
                                              const std::string &blockData) {
  MapTransferInstaller installer(root);
  const std::string vectmap = root + "/VECTMAP";
  const std::string oldRoot = vectmap + "/.maps/session-old";
  const std::string stagedDir =
      vectmap + "/.staging/session-commit/VECTMAP/map-new/+0032+0008";
  assert(::system((std::string("mkdir -p ") + oldRoot).c_str()) == 0);
  assert(::system((std::string("mkdir -p ") + stagedDir).c_str()) == 0);
  writeFile(oldRoot + "/old.fmb", "old");
  writeFile(vectmap + "/active-map.json",
            "{\"mapId\":\"map-old\",\"sessionId\":\"session-old\","
            "\"root\":\"/VECTMAP/.maps/session-old\"}\n");
  writeFile(stagedDir + "/new.fmb", blockData);
  writeFile(vectmap + "/.staging/session-commit/manifest.json",
            "{\"schemaVersion\":1,\"mapId\":\"map-new\",\"files\":[{"
            "\"path\":\"VECTMAP/map-new/+0032+0008/new.fmb\",\"bytes\":" +
                std::to_string(blockData.size()) + ",\"sha256\":\"" +
                sha(blockData) + "\"}]}\n");
  MapManifest manifest;
  assert(installer.validateStagedMap("session-commit", manifest).ok);
  assert(installer.activateStagedMap("session-commit", manifest).ok);
  writeFile(vectmap + "/.activation-transaction.json",
            "{\"sessionId\":\"session-commit\",\"mapId\":\"map-new\","
            "\"root\":\"/VECTMAP/.maps/session-commit\","
            "\"previousMapId\":\"map-old\","
            "\"previousSessionId\":\"session-old\","
            "\"previousRoot\":\"/VECTMAP/.maps/session-old\","
            "\"phase\":\"ready\"}\n");
}

static void testSha256KnownVector() {
  assert(sha("abc") ==
         "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
  Sha256Hasher streaming;
  streaming.update(reinterpret_cast<const uint8_t *>("a"), 1);
  streaming.update(reinterpret_cast<const uint8_t *>("bc"), 2);
  assert(streaming.finalHex() ==
         "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
}

static void testTargetTwoLabelContractValidation() {
  const std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string session = "session-labels";
  const std::string blockPath = "VECTMAP/map-labels/+0000+0000/0_0.fmb";
  const std::string fontPath =
      "VECTMAP/map-labels/assets/street-labels.fma";
  const std::string block = emptyLabelFmb(0x12345678);
  const std::string font = emptyFontAsset(0x12345678);
  const std::string directory = installer.stagingRoot(session);
  assert(::system((std::string("mkdir -p ") + directory +
                   "/VECTMAP/map-labels/+0000+0000 " + directory +
                   "/VECTMAP/map-labels/assets")
                      .c_str()) == 0);
  writeFile(directory + "/" + blockPath, block);
  writeFile(directory + "/" + fontPath, font);
  const std::string manifest =
      "{\"schemaVersion\":1,\"mapId\":\"map-labels\",\"target\":{"
      "\"renderer\":\"esp32-fmb\",\"formatVersion\":2,"
      "\"labelProfileVersion\":1,\"labelLanguages\":[\"en\"],"
      "\"internationalFallback\":\"en\"},\"files\":[{\"path\":\"" +
      blockPath + "\",\"bytes\":" + std::to_string(block.size()) +
      ",\"sha256\":\"" + sha(block) + "\"},{\"path\":\"" + fontPath +
      "\",\"bytes\":" + std::to_string(font.size()) +
      ",\"sha256\":\"" + sha(font) + "\"}]}\n";
  writeFile(directory + "/manifest.json", manifest);
  MapManifest parsed;
  const auto valid = installer.validateStagedMap(session, parsed);
  assert(valid.ok);
  assert(parsed.formatVersion == 2);
  assert(parsed.labelProfileVersion == 1);
  assert(parsed.labelLanguages == std::vector<std::string>{"en"});
  const auto exhausted = installer.validateStagedMap(
      session, parsed, [&](const map_transfer::ActivationProgress &progress) {
        if (progress.completed == progress.total && progress.total != 0)
          rejectWorkspace = true;
      });
  assert(rejectedAllocations == 1);
  assert(!rejectWorkspace);
  assert(!exhausted.ok && exhausted.code == "out_of_memory");
  assert(!exists(root + "/VECTMAP/active-map.json"));
  // Same transfer remains retryable after memory becomes available.
  assert(installer.validateStagedMap(session, parsed).ok);
  assert(installer.activateStagedMap(session, parsed).ok);
  ActiveMapSelection activeSelection;
  assert(installer.readActiveMap(activeSelection).ok);
  assert(activeSelection.target.renderer == "esp32-fmb");
  assert(activeSelection.target.formatVersion == 2);
  assert(activeSelection.target.labelProfileVersion == 1);
  assert(activeSelection.target.labelLanguages ==
         std::vector<std::string>{"en"});
  assert(activeSelection.target.internationalFallback == "en");
  const std::string activePointer =
      readFile(root + "/VECTMAP/active-map.json");
  assert(activePointer.find("\"formatVersion\":2") != std::string::npos);
  assert(activePointer.find("\"files\"") == std::string::npos);

  const std::string mismatchSession = "session-labels-mismatch";
  const std::string mismatchDirectory = installer.stagingRoot(mismatchSession);
  assert(::system((std::string("mkdir -p ") + mismatchDirectory +
                   "/VECTMAP/map-labels/+0000+0000 " + mismatchDirectory +
                   "/VECTMAP/map-labels/assets")
                      .c_str()) == 0);
  const std::string mismatchedBlock = emptyLabelFmb(0x87654321);
  writeFile(mismatchDirectory + "/" + blockPath, mismatchedBlock);
  writeFile(mismatchDirectory + "/" + fontPath, font);
  std::string mismatchManifest = manifest;
  const std::string oldSize = "\"bytes\":" + std::to_string(block.size());
  const std::string newSize =
      "\"bytes\":" + std::to_string(mismatchedBlock.size());
  mismatchManifest.replace(mismatchManifest.find(oldSize), oldSize.size(),
                           newSize);
  mismatchManifest.replace(mismatchManifest.find(sha(block)), 64,
                           sha(mismatchedBlock));
  writeFile(mismatchDirectory + "/manifest.json", mismatchManifest);
  const auto mismatch =
      installer.validateStagedMap(mismatchSession, parsed);
  assert(!mismatch.ok);
  assert(mismatch.code == "label_block_contract");
}

// Activation rereads every block for the label cross-check. Each block feeds
// the storage heartbeat, and progress reports whole-percent block counts.
static void testLabelContractScanReportsEveryBlock() {
  const std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string session = "session-label-progress";
  const std::string directory = installer.stagingRoot(session);
  assert(::system((std::string("mkdir -p ") + directory +
                   "/VECTMAP/map-labels/+0000+0000 " + directory +
                   "/VECTMAP/map-labels/assets")
                      .c_str()) == 0);
  const std::string block = emptyLabelFmb(0x12345678);
  const std::string font = emptyFontAsset(0x12345678);
  std::string files;
  for (const char *name : {"0_0", "0_1", "1_0"}) {
    const std::string path = std::string("VECTMAP/map-labels/+0000+0000/") + name + ".fmb";
    writeFile(directory + "/" + path, block);
    files += "{\"path\":\"" + path + "\",\"bytes\":" + std::to_string(block.size()) +
             ",\"sha256\":\"" + sha(block) + "\"},";
  }
  const std::string fontPath = "VECTMAP/map-labels/assets/street-labels.fma";
  writeFile(directory + "/" + fontPath, font);
  files += "{\"path\":\"" + fontPath + "\",\"bytes\":" + std::to_string(font.size()) +
           ",\"sha256\":\"" + sha(font) + "\"}";
  writeFile(directory + "/manifest.json",
            "{\"schemaVersion\":1,\"mapId\":\"map-labels\",\"target\":{"
            "\"renderer\":\"esp32-fmb\",\"formatVersion\":2,"
            "\"labelProfileVersion\":1,\"labelLanguages\":[\"en\"],"
            "\"internationalFallback\":\"en\"},\"files\":[" + files + "]}\n");
  MapManifest parsed;
  assert(installer.validateStagedMap(session, parsed).ok);
  size_t heartbeats = 0;
  installer.setStorageProgressCallback(
      [](void *count) { ++*static_cast<size_t *>(count); }, &heartbeats);
  std::vector<map_transfer::ActivationProgress> reports;
  assert(installer.validateLabelContracts(
      directory, parsed, true, [&](const map_transfer::ActivationProgress &progress) {
        reports.push_back(progress);
      }).ok);
  assert(heartbeats == 3 && reports.size() == 3);
  for (size_t index = 0; index < reports.size(); ++index)
    assert(reports[index].completed == index + 1 && reports[index].total == 3);
  // Without a callback the scan still beats the heartbeat for its owner.
  assert(installer.validateLabelContracts(directory, parsed, true).ok && heartbeats == 6);
}

static void testTargetThreeBuildingContractValidation() {
  const std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string session = "session-buildings";
  const std::string blockPath =
      "VECTMAP/map-buildings/+0000+0000/0_0.fmb";
  const std::string fontPath =
      "VECTMAP/map-buildings/assets/street-labels.fma";
  const std::string block = emptyLabelFmb(0x12345678, 4);
  const std::string font = emptyFontAsset(0x12345678);
  const std::string directory = installer.stagingRoot(session);
  assert(::system((std::string("mkdir -p ") + directory +
                   "/VECTMAP/map-buildings/+0000+0000 " + directory +
                   "/VECTMAP/map-buildings/assets")
                      .c_str()) == 0);
  writeFile(directory + "/" + blockPath, block);
  writeFile(directory + "/" + fontPath, font);
  writeFile(
      directory + "/manifest.json",
      "{\"schemaVersion\":1,\"mapId\":\"map-buildings\",\"target\":{"
      "\"renderer\":\"esp32-fmb\",\"formatVersion\":3,"
      "\"labelProfileVersion\":1,\"labelLanguages\":[\"en\"],"
      "\"internationalFallback\":\"en\",\"buildingProfileVersion\":1},"
      "\"buildings\":{\"recordCount\":0,\"explicitHeightCount\":0,"
      "\"levelsHeightCount\":0,\"inheritedHeightCount\":0,"
      "\"localMedianHeightCount\":0,\"classDefaultHeightCount\":0},"
      "\"files\":[{\"path\":\"" + blockPath + "\",\"bytes\":" +
          std::to_string(block.size()) + ",\"sha256\":\"" + sha(block) +
          "\"},{\"path\":\"" + fontPath + "\",\"bytes\":" +
          std::to_string(font.size()) + ",\"sha256\":\"" + sha(font) +
          "\"}]}\n");
  MapManifest parsed;
  const auto validation = installer.validateStagedMap(session, parsed);
  if (!validation.ok)
    std::cerr << validation.code << ": " << validation.message << "\n";
  assert(validation.ok);
  assert(parsed.formatVersion == 3);
  assert(parsed.buildingProfileVersion == 1);
  assert(parsed.buildingRecordCount == 0);
  assert(installer.activateStagedMap(session, parsed).ok);
  ActiveMapSelection active;
  assert(installer.readActiveMap(active).ok);
  assert(active.target.formatVersion == 3);
  assert(active.target.buildingProfileVersion == 1);
  assert(active.manifestReceipt.empty());
  const std::string receiptPath =
      root + active.root + "/.verified.sha256";
  const std::string expectedReceipt = readFile(receiptPath);
  ActiveMapSelection identified;
  std::string contentReceipt;
  assert(installer.readActiveMapContentReceipt(identified, contentReceipt).ok);
  assert(identified.mapId == active.mapId);
  assert(contentReceipt == expectedReceipt);

  // Benchmark identity reads stay bounded even when the large installed
  // manifest is unavailable to a concurrent renderer job.
  writeFile(root + active.root + "/.manifest.json", "not-json");
  contentReceipt.clear();
  assert(installer.readActiveMapContentReceipt(identified, contentReceipt).ok);
  assert(contentReceipt == expectedReceipt);

  writeFile(receiptPath, "not-a-sha256");
  contentReceipt = "stale";
  const auto invalidReceipt =
      installer.readActiveMapContentReceipt(identified, contentReceipt);
  assert(!invalidReceipt.ok);
  assert(invalidReceipt.code == "installed_receipt");
  assert(contentReceipt.empty());
}

static void testActivationStatusWireNames() {
  // BLE status and HTTP JSON carry exactly these strings.
  assert(std::string(map_transfer::activationStatusName(ActivationStatus::Idle)) == "idle");
  assert(std::string(map_transfer::activationStatusName(ActivationStatus::Activating)) == "activating");
  assert(std::string(map_transfer::activationStatusName(ActivationStatus::Installed)) == "installed");
  assert(std::string(map_transfer::activationStatusName(ActivationStatus::Failed)) == "failed");
  assert(std::string(map_transfer::activationStatusName(ActivationStatus::Recovering)) == "recovering");
  assert(std::string(map_transfer::activationStatusName(ActivationStatus::Prepared)) == "prepared");
  MapActivationState state;
  assert(state.status() == ActivationStatus::Idle && state.snapshot().status == "idle");
  assert(state.begin("session") == ActivationBeginResult::Started);
  assert(state.status() == ActivationStatus::Activating &&
         state.snapshot().status == "activating");
  state.finish(ActivationStatus::Prepared, "", "", "");
  assert(state.snapshot().status == "prepared" && !state.snapshot().running);
  // Prepared is not installed, so the same session can begin again.
  assert(state.begin("session") == ActivationBeginResult::Started);
}

static void testActivationStateTracksAttemptsAndCompactStatus() {
  MapActivationState state;
  auto initial = state.snapshot();
  assert(!initial.running);
  assert(initial.sequence == 0);
  assert(initial.status == "idle");
  assert(state.acceptsUploads());

  assert(state.begin("session-1") == ActivationBeginResult::Started);
  assert(!state.acceptsUploads());
  auto first = state.snapshot();
  assert(first.running);
  assert(first.sequence == 1);
  assert(first.status == "activating");
  assert(first.sessionId == "session-1");
  assert(first.step == 1);
  assert(first.totalSteps == 5);
  assert(first.progress == 0);
  state.updateProgress({1, 5, 6, 100});
  assert(state.snapshot().progress == 6);
  assert(state.begin("session-1") == ActivationBeginResult::AlreadyRunning);
  assert(state.begin("session-2") == ActivationBeginResult::Busy);
  assert(state.snapshot().sequence == 1);

  state.finish(ActivationStatus::Failed, "map-1", "file_sha256",
               "staged map file sha256 mismatch: VECTMAP/map-1/123.fmb");
  auto failed = state.snapshot();
  assert(!failed.running);
  assert(state.acceptsUploads());
  assert(failed.status == "failed");
  assert(failed.mapId == "map-1");
  assert(failed.errorCode == "file_sha256");
  std::string full = state.json(false);
  assert(full.find("\"mapId\":\"map-1\"") != std::string::npos);
  assert(full.find("staged map file sha256 mismatch") != std::string::npos);
  std::string compact = state.json(true);
  assert(compact.find("\"sequence\":1") != std::string::npos);
  assert(compact.find("\"step\":1") != std::string::npos);
  assert(compact.find("\"progress\":6") != std::string::npos);
  assert(compact.find("\"code\":\"file_sha256\"") != std::string::npos);
  assert(compact.find("mapId") == std::string::npos);
  assert(compact.find("mismatch") == std::string::npos);
  assert(compact.size() <= 192);

  assert(state.begin("session-1") == ActivationBeginResult::Started);
  auto second = state.snapshot();
  assert(second.sequence == 2);
  assert(second.status == "activating");
  assert(second.errorCode.empty());

  state.finish(ActivationStatus::Installed, "map-1", "", "");
  assert(state.begin("session-1") == ActivationBeginResult::AlreadyInstalled);
  assert(state.snapshot().sequence == 2);
  assert(state.begin("session-2") == ActivationBeginResult::Started);
  assert(state.snapshot().sequence == 3);

  MapActivationState streamState;
  assert(streamState.begin("stream-session", 3) ==
         ActivationBeginResult::Started);
  streamState.updateProgress({3, 3, 2, 3});
  assert(streamState.snapshot().step == 3);
  assert(streamState.snapshot().totalSteps == 3);
  assert(streamState.snapshot().progress == 66);

  MapActivationState handedOffState;
  assert(handedOffState.begin("stream-session", 3, 8) ==
         ActivationBeginResult::Started);
  assert(handedOffState.snapshot().sequence == 8);
  handedOffState.finish(ActivationStatus::Failed, "", "test", "test");
  assert(handedOffState.begin("stream-session", 3, 4) ==
         ActivationBeginResult::Started);
  assert(handedOffState.snapshot().sequence == 9);

  MapActivationState recovering;
  assert(recovering.begin("accepted-session", 3) == ActivationBeginResult::Started);
  recovering.rememberOwnerRecovery("stream_active_write");
  recovering.finish(ActivationStatus::Recovering, "", "stream_transaction_recovery", "retry");
  assert(recovering.begin("accepted-session", 3) == ActivationBeginResult::Started);
  recovering.rememberOwnerRecovery("later_worker_error");
  recovering.finish(ActivationStatus::Failed, "map", "stream_finalization", "removed unselected staging");
  for (bool compactStatus : {false, true}) {
    const auto json = recovering.json(compactStatus);
    assert(json.find("\"ownerRecoveryCode\":\"stream_active_write\"") != std::string::npos);
    assert(json.find("\"terminalCode\":\"stream_finalization\"") != std::string::npos);
  }
  assert(recovering.begin("another-session", 3) == ActivationBeginResult::Started);
  assert(recovering.snapshot().ownerRecoveryCode[0] == '\0');
  assert(recovering.snapshot().terminalCode[0] == '\0');
  const std::string oversized(1000, 'x');
  recovering.rememberOwnerRecovery(oversized.c_str());
  recovering.finish(ActivationStatus::Failed, "map", oversized, "");
  assert(std::strlen(recovering.snapshot().ownerRecoveryCode.data()) == 63);
  assert(std::strlen(recovering.snapshot().terminalCode.data()) == 63);
  assert(recovering.begin("another-session", 3) == ActivationBeginResult::Started);
  assert(recovering.snapshot().ownerRecoveryCode[0] == '\0');

  // An allocation failure inside begin() leaves the state as it was, not
  // running under the previous session.
  MapActivationState unwound;
  assert(unwound.begin("previous", 3) == ActivationBeginResult::Started);
  unwound.finish(ActivationStatus::Installed, "map", "", "");
  const std::string longSession(47, 's'); // One 48-byte block in libstdc++ and libc++.
  const unsigned rejected = rejectedAllocations;
  rejectAllocationSize = longSession.size() + 1;
  bool threw = false;
  try {
    (void)unwound.begin(longSession, 3);
  } catch (const std::bad_alloc &) {
    threw = true;
  }
  rejectAllocationSize = 0;
  assert(threw && rejectedAllocations == rejected + 1);
  assert(unwound.acceptsUploads() && !unwound.runningFor("previous"));
  assert(unwound.snapshot().status == "installed");
  assert(unwound.begin(longSession, 3) == ActivationBeginResult::Started);
  assert(unwound.runningFor(longSession) && unwound.snapshot().sequence == 2);
}

static void testRejectsUnsafeManifestPath() {
  MapTransferInstaller installer("/tmp/root");
  MapManifest manifest;
  std::string manifestText =
      "{\"schemaVersion\":1,\"mapId\":\"map-1\",\"files\":[{\"path\":\"VECTMAP/"
      "map-1/../evil.fmb\",\"bytes\":1,\"sha256\":\"" +
      std::string(64, '0') + "\"}]}";

  auto status = installer.validateManifestText(manifestText, manifest);
  assert(!status.ok);
  assert(status.code == "manifest_path");

  for (const auto &path : {"VECTMAP/map-1/./evil.fmb",
                           "VECTMAP/map-1//evil.fmb",
                           "VECTMAP/map-1/.hidden/evil.fmb",
                           "VECTMAP/map-1/nested/.hidden.fmb",
                           "VECTMAP/map-1/nested/name..fmb",
                           "/VECTMAP/map-1/evil.fmb"}) {
    const std::string unsafe =
        "{\"schemaVersion\":1,\"mapId\":\"map-1\",\"files\":[{\"path\":\"" +
        std::string(path) + "\",\"bytes\":1,\"sha256\":\"" +
        std::string(64, '0') + "\"}]}";
    const auto rejected = installer.validateManifestText(unsafe, manifest);
    assert(!rejected.ok);
    assert(rejected.code == "manifest_path");
  }
}

static void testTargetFiveRequiresCompletePoiSummary() {
  MapTransferInstaller installer("/tmp/root");
  MapManifest manifest;
  const std::string target =
      "\"target\":{\"renderer\":\"esp32-fmb\",\"formatVersion\":5,"
      "\"labelProfileVersion\":1,\"labelLanguages\":[\"en\"],"
      "\"internationalFallback\":\"en\",\"buildingProfileVersion\":1,"
      "\"poiProfileVersion\":1,\"poiIndexProfileVersion\":1,"
      "\"requestedFeatures\":[\"3d-buildings\",\"map-pois\",\"street-labels\"]},"
      "\"nearbyCoverage\":{\"blockSizeMeters\":4096,"
      "\"blocks\":[[1,0]],\"profileVersion\":1},"
      "\"layers\":{\"contours\":\"not-included\"},"
      "\"buildings\":{\"recordCount\":0,\"explicitHeightCount\":0,"
      "\"levelsHeightCount\":0,\"inheritedHeightCount\":0,"
      "\"localMedianHeightCount\":0,\"classDefaultHeightCount\":0},"
      "\"pois\":{\"recordCount\":0,\"shopsCount\":0,"
      "\"restaurantsAndCafesCount\":0,\"publicToiletsCount\":0,"
      "\"gasStationsCount\":0,\"bicycleServicesCount\":0},";
  const std::string files =
      "\"files\":[{\"path\":\"VECTMAP/map-4/+000+000/1_0.fmb\","
      "\"bytes\":1,\"sha256\":\"" + std::string(64, '0') +
      "\"},{\"path\":\"VECTMAP/map-4/assets/nearby-pois.fpi\","
      "\"bytes\":16,\"sha256\":\"" + std::string(64, '2') +
      "\"},{\"path\":\"VECTMAP/map-4/assets/street-labels.fma\","
      "\"bytes\":1,\"sha256\":\"" + std::string(64, '1') + "\"}]}";
  const std::string valid =
      "{\"schemaVersion\":1,\"mapId\":\"map-4\"," + target + files;
  assert(installer.validateManifestText(valid, manifest).ok);
  for (const std::string &replacement : {
           std::string("\"blocks\":[]"),
           std::string("\"blocks\":[[0,0]]"),
           std::string("\"blocks\":[[1,0],[1,0]]")}) {
    std::string changed = valid;
    const std::string original = "\"blocks\":[[1,0]]";
    const size_t offset = changed.find(original);
    assert(offset != std::string::npos);
    changed.replace(offset, original.size(), replacement);
    const auto invalid = installer.validateManifestText(changed, manifest);
    assert(!invalid.ok && invalid.code == "manifest_poi_coverage");
  }

  std::string missingCategory = valid;
  const std::string field = "\"shopsCount\":0,";
  missingCategory.erase(missingCategory.find(field), field.size());
  const auto status = installer.validateManifestText(missingCategory, manifest);
  assert(!status.ok);
  assert(status.code == "manifest_pois");
}

static std::string presentationManifest(const std::string &metadata) {
  return "{\"schemaVersion\":1,\"mapId\":\"map-1\"," + metadata +
         "\"files\":[{\"path\":\"VECTMAP/map-1/+0000+0000/1.fmb\","
         "\"bytes\":1,\"sha256\":\"" + std::string(64, '0') +
         "\"}]}";
}

static void testParsesOptionalActiveMapPresentationMetadata() {
  MapTransferInstaller installer("/tmp/root");
  MapManifest manifest;

  auto status = installer.validateManifestText(
      presentationManifest(
          "\"displayName\":\"Shànghǎi 🚲\","
          "\"boundsE7\":[1209000000,307000000,1219500000,315500000],"),
      manifest);
  assert(status.ok);
  assert(manifest.displayName == "Shànghǎi 🚲");
  assert(manifest.hasBoundsE7);
  assert((manifest.boundsE7 ==
          std::array<int32_t, 4>{1209000000, 307000000, 1219500000,
                                 315500000}));

  status = installer.validateManifestText(
      presentationManifest(
          "\"displayName\":\"S\\u00e3o Paulo \\ud83d\\udeb2\","
          "\"bounds\":[-46.83,-24.01,-46.36,-23.35],"),
      manifest);
  assert(status.ok);
  assert(manifest.displayName == "São Paulo 🚲");
  assert(manifest.hasBoundsE7);
  assert((manifest.boundsE7 ==
          std::array<int32_t, 4>{-468300000, -240100000, -463600000,
                                 -233500000}));

  const std::string maximumName(240, 'x');
  status = installer.validateManifestText(
      presentationManifest("\"displayName\":\"" + maximumName + "\","),
      manifest);
  assert(status.ok);
  assert(manifest.displayName == maximumName);

  // A user's map name may equal a manifest key, and the backend's sorted
  // keys place displayName before buildings, layers, nearbyCoverage and pois.
  for (const char *name : {"pois", "layers", "nearbyCoverage", "buildings"}) {
    status = installer.validateManifestText(
        "{\"displayName\":\"" + std::string(name) +
            "\",\"files\":[{\"bytes\":1,\"path\":"
            "\"VECTMAP/map-1/+0000+0000/1.fmb\",\"sha256\":\"" +
            std::string(64, '0') + "\"}],\"mapId\":\"map-1\","
            "\"schemaVersion\":1}",
        manifest);
    assert(status.ok);
    assert(manifest.displayName == name);
  }
  std::vector<map_nearby_coverage::Block> coverage;
  assert(map_nearby_coverage::decodeManifest(
      "{\"displayName\":\"nearbyCoverage\",\"nearbyCoverage\":"
      "{\"blockSizeMeters\":4096,\"blocks\":[[0,0]],\"profileVersion\":1}}",
      coverage));
  assert(coverage.size() == 1 && coverage[0].x == 0 && coverage[0].y == 0);
}

static void testIgnoresInvalidOptionalActiveMapPresentationMetadata() {
  MapTransferInstaller installer("/tmp/root");
  MapManifest manifest;

  auto status = installer.validateManifestText(
      presentationManifest(
          "\"displayName\":\"line\\nbreak\","
          "\"boundsE7\":[1210000000,310000000,1200000000,320000000],"),
      manifest);
  assert(status.ok);
  assert(manifest.displayName.empty());
  assert(!manifest.hasBoundsE7);

  const std::string oversizedName(241, 'x');
  status = installer.validateManifestText(
      presentationManifest("\"displayName\":\"" + oversizedName +
                           "\",\"bounds\":[-181,-20,-180,-10],"),
      manifest);
  assert(status.ok);
  assert(manifest.displayName.empty());
  assert(!manifest.hasBoundsE7);

  status = installer.validateManifestText(
      presentationManifest(
          "\"displayName\":\"ride\\u0085name\","
          "\"boundsE7\":[1200000000,300000000,1210000000,310000000],"),
      manifest);
  assert(status.ok);
  assert(manifest.displayName.empty());
  assert(manifest.hasBoundsE7);
}

static void testBindsActivePresentationToManifestReceipt() {
  const std::string root = tempRoot();
  const std::string installedRoot =
      root + "/VECTMAP/.maps/signed-session";
  assert(::system((std::string("mkdir -p ") + installedRoot).c_str()) == 0);
  const std::string manifestText = presentationManifest(
      "\"displayName\":\"Signed Map\","
      "\"boundsE7\":[1209000000,307000000,1219500000,315500000],") + std::string(8192, ' ');
  writeFile(installedRoot + "/.manifest.json", manifestText);
  writeFile(
      root + "/VECTMAP/active-map.json",
      "{\"mapId\":\"map-1\",\"sessionId\":\"signed-session\","
      "\"root\":\"/VECTMAP/.maps/signed-session\","
      "\"renderer\":\"esp32-fmb\",\"formatVersion\":1,"
      "\"labelProfileVersion\":0,\"labelLanguages\":[],"
      "\"internationalFallback\":\"\",\"manifestReceipt\":\"" +
          sha(manifestText) +
          "\",\"signedManifestReceipt\":\"" + std::string(64, 'a') +
          "\"}\n");

  MapTransferInstaller installer(root);
  ActiveMapSelection selection;
  map_transfer::MapPresentationMetadata presentation;
  assert(installer.readActiveMapPresentation(selection, presentation).ok);
  assert(presentation.displayName == "Signed Map");
  map_transfer::MapPresentationRevision revision;
  assert(installer.readActiveMapPresentationRevision(selection, revision));
  assert(revision.bytes == manifestText.size());

  // Pause twice while a camera request is waiting, then verify the exact
  // signed bytes once. Neither a slow card nor a replacement may publish a
  // partly parsed selection.
  MapTransferInstaller::PresentationCursor cursor;
  const auto pause = [] { return true; };
  map_transfer::MapPresentationMetadata resumed;
  for (size_t offset : {4096U, 8192U}) {
    const auto part = installer.resumeActiveMapPresentation(selection, resumed, cursor, pause);
    assert(part.code == "library_deferred" && cursor.primary->read == offset);
    assert(resumed.displayName.empty());
  }
  assert(installer.resumeActiveMapPresentation(selection, resumed, cursor, nullptr).ok);
  assert(resumed.displayName == "Signed Map" && resumed.boundsE7 == presentation.boundsE7);

  cursor = {};
  resumed = {};
  assert(installer.resumeActiveMapPresentation(selection, resumed, cursor, pause).code ==
         "library_deferred");
  const auto path = installedRoot + "/.manifest.json";
  assert(::rename(path.c_str(), (path + ".bak").c_str()) == 0);
  writeFile(path, manifestText);
  assert(!installer.resumeActiveMapPresentation(selection, resumed, cursor, nullptr).ok);
  assert(resumed.displayName.empty());
  assert(::unlink((path + ".bak").c_str()) == 0);

  const std::string modifiedManifest = presentationManifest(
      "\"displayName\":\"Modified Map\","
      "\"boundsE7\":[100000000,100000000,200000000,200000000],");
  writeFile(installedRoot + "/.manifest.json", modifiedManifest);
  const auto status =
      installer.readActiveMapPresentation(selection, presentation);
  assert(!status.ok);
  assert(status.code == "installed_manifest_receipt");
  assert(::unlink((installedRoot + "/.manifest.json").c_str()) == 0);
  assert(!installer.readActiveMapPresentationRevision(selection, revision));
}

static void testRejectsMalformedActiveTargetMetadata() {
  const std::string root = tempRoot();
  assert(::system((std::string("mkdir -p ") + root + "/VECTMAP").c_str()) ==
         0);
  writeFile(root + "/VECTMAP/active-map.json",
            "{\"mapId\":\"map-1\",\"root\":\"/VECTMAP\","
            "\"renderer\":\"esp32-fmb\",\"formatVersion\":2,"
            "\"labelProfileVersion\":1,\"labelLanguages\":\"en\","
            "\"internationalFallback\":\"en\"}\n");
  MapTransferInstaller installer(root);
  ActiveMapSelection selection;
  const auto active = installer.readActiveMap(selection);
  assert(!active.ok);
  assert(active.code == "active_invalid");
}

static void testRejectsPathOutsideMapNamespace() {
  MapTransferInstaller installer("/tmp/root");
  MapManifest manifest;
  std::string manifestText =
      "{\"schemaVersion\":1,\"mapId\":\"map-1\",\"files\":[{\"path\":\"VECTMAP/"
      ".rollback/hidden.fmb\",\"bytes\":1,\"sha256\":\"" +
      std::string(64, '0') + "\"}]}";

  auto status = installer.validateManifestText(manifestText, manifest);
  assert(!status.ok);
  assert(status.code == "manifest_path");
}

static void testRejectsMapBlockOutsideRendererBudget() {
  MapTransferInstaller installer("/tmp/root");
  MapManifest manifest;
  const std::string manifestText =
      "{\"schemaVersion\":1,\"mapId\":\"map-1\",\"files\":[{\"path\":"
      "\"VECTMAP/map-1/+0000+0000/1.fmb\",\"bytes\":" +
      std::to_string(map_block_format::kMaximumBlockBytes + 1) +
      ",\"sha256\":\"" + std::string(64, '0') + "\"}]}";
  const auto status = installer.validateManifestText(manifestText, manifest);
  assert(!status.ok);
  assert(status.code == "manifest_bytes");
}

static void testValidatesStagedMapAndActivates() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string session = "session-1";
  const std::string stagedDir =
      root + "/VECTMAP/.staging/" + session + "/VECTMAP/map-1/+0032+0008";
  assert(::system((std::string("mkdir -p ") + stagedDir).c_str()) == 0);
  const std::string blockData = validFmb();
  const std::string previewData = validFmp();
  writeFile(stagedDir + "/123_456.fmb", blockData);
  writeFile(stagedDir + "/123_456.fmp", previewData);
  const std::string manifestText =
      "{\"schemaVersion\":1,\"mapId\":\"map-1\","
      "\"displayName\":\"Active Map\","
      "\"boundsE7\":[1209000000,307000000,1219500000,315500000],"
      "\"files\":["
      "{\"path\":\"VECTMAP/map-1/+0032+0008/123_456.fmb\",\"bytes\":" +
      std::to_string(blockData.size()) +
      ","
      "\"sha256\":\"" +
      sha(blockData) +
      "\"},"
      "{\"path\":\"VECTMAP/map-1/+0032+0008/123_456.fmp\",\"bytes\":" +
      std::to_string(previewData.size()) +
      ","
      "\"sha256\":\"" +
      sha(previewData) + "\"}]}";
  writeFile(root + "/VECTMAP/.staging/" + session + "/manifest.json",
            manifestText);

  MapManifest manifest;
  auto validated = installer.validateStagedMap(session, manifest);
  assert(validated.ok);
  assert(manifest.mapId == "map-1");
  assert(manifest.files[0].publishPath == "VECTMAP/+0032+0008/123_456.fmb");
  struct stat stagedStat;
  assert(::stat((stagedDir + "/123_456.fmb").c_str(), &stagedStat) == 0);

  auto activated = installer.activateStagedMap(session, manifest);
  assert(activated.ok);
  const std::string installed =
      root + "/VECTMAP/.maps/" + session + "/+0032+0008/123_456.fmb";
  assert(exists(installed));
  assert(readFile(installed) == blockData);
  struct stat installedStat;
  assert(::stat(installed.c_str(), &installedStat) == 0);
  assert(stagedStat.st_ino == installedStat.st_ino);
  ActiveMapSelection selection;
  auto active = installer.readActiveMap(selection);
  assert(active.ok);
  assert(selection.mapId == "map-1");
  assert(selection.sessionId == session);
  assert(selection.root == "/VECTMAP/.maps/session-1");
  assert(selection.target.renderer == "esp32-fmb");
  assert(selection.target.formatVersion == 1);
  assert(selection.previousRoot.empty());
  map_transfer::MapPresentationMetadata presentation;
  ActiveMapSelection presentedSelection;
  assert(installer.readActiveMapPresentation(presentedSelection, presentation)
             .ok);
  assert(presentedSelection.mapId == selection.mapId);
  assert(presentedSelection.sessionId == selection.sessionId);
  assert(presentedSelection.root == selection.root);
  assert(presentation.displayName == "Active Map");
  assert(presentation.hasBoundsE7);
  assert((presentation.boundsE7 ==
          std::array<int32_t, 4>{1209000000, 307000000, 1219500000,
                                 315500000}));
  assert(!exists(root + "/VECTMAP/.staging/" + session));
  assert(!exists(root + "/VECTMAP/.activation-transaction.json"));

  // Repeating a request whose staging directory was already cleaned is
  // idempotent because the content-derived version is active.
  auto repeated = installer.activateStagedMap(session, manifest);
  assert(repeated.ok);

  const auto cleared = installer.rollbackActiveMap(session);
  assert(cleared.ok);
  assert(cleared.code == "active_cleared");
  assert(installer.readActiveMap(selection).code == "active_missing");
  assert(installer.readActiveMapPresentation(presentedSelection, presentation)
             .code == "active_missing");
}

static void testActivationSwitchesPointerAndRetainsPreviousVersion() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string session = "session-replace";
  const std::string oldDir = root + "/VECTMAP/.maps/session-old/+9999+9999";
  const std::string stagedDir =
      root + "/VECTMAP/.staging/" + session + "/VECTMAP/map-new/+0032+0008";
  assert(::system((std::string("mkdir -p ") + oldDir).c_str()) == 0);
  assert(::system((std::string("mkdir -p ") + stagedDir).c_str()) == 0);
  writeFile(oldDir + "/old.fmb", "old-map-block");
  writeFile(root + "/VECTMAP/active-map.json",
            "{\"mapId\":\"map-old\",\"sessionId\":\"session-old\","
            "\"root\":\"/VECTMAP/.maps/session-old\","
            "\"renderer\":\"esp32-fmb\",\"formatVersion\":2,"
            "\"labelProfileVersion\":1,\"labelLanguages\":[\"en\"],"
            "\"internationalFallback\":\"en\"}\n");

  const std::string blockData = validFmb(2);
  writeFile(stagedDir + "/123_456.fmb", blockData);
  const std::string manifestText =
      "{\"schemaVersion\":1,\"mapId\":\"map-new\",\"files\":[{\"path\":"
      "\"VECTMAP/map-new/+0032+0008/123_456.fmb\",\"bytes\":" +
      std::to_string(blockData.size()) + ","
      "\"sha256\":\"" +
      sha(blockData) + "\"}]}";
  writeFile(root + "/VECTMAP/.staging/" + session + "/manifest.json",
            manifestText);

  MapManifest manifest;
  auto validated = installer.validateStagedMap(session, manifest);
  assert(validated.ok);
  auto activated = installer.activateStagedMap(session, manifest);
  assert(activated.ok);
  assert(readFile(oldDir + "/old.fmb") == "old-map-block");
  const std::string installed =
      root + "/VECTMAP/.maps/" + session + "/+0032+0008/123_456.fmb";
  assert(readFile(installed) == blockData);
  ActiveMapSelection selection;
  auto active = installer.readActiveMap(selection);
  assert(active.ok);
  assert(selection.mapId == "map-new");
  assert(selection.root == "/VECTMAP/.maps/session-replace");
  assert(selection.previousMapId == "map-old");
  assert(selection.previousRoot == "/VECTMAP/.maps/session-old");
  assert(selection.previousTarget.formatVersion == 2);
  assert(selection.previousTarget.labelLanguages ==
         std::vector<std::string>{"en"});

  const auto rolledBack = installer.rollbackActiveMap(session);
  assert(rolledBack.ok);
  assert(installer.readActiveMap(selection).ok);
  assert(selection.mapId == "map-old");
  assert(selection.sessionId == "session-old");
  assert(selection.root == "/VECTMAP/.maps/session-old");
  assert(selection.target.formatVersion == 2);
  assert(selection.target.labelLanguages ==
         std::vector<std::string>{"en"});
}

static void testSameSessionRetryRepairsDamagedInstalledVersion() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string session = "session-repair";
  const std::string stagedDir =
      root + "/VECTMAP/.staging/" + session + "/VECTMAP/map-1/+0032+0008";
  const std::string blockData = validFmb();
  const std::string manifestText =
      "{\"schemaVersion\":1,\"mapId\":\"map-1\",\"files\":[{"
      "\"path\":\"VECTMAP/map-1/+0032+0008/123_456.fmb\",\"bytes\":" +
      std::to_string(blockData.size()) + ","
      "\"sha256\":\"" +
      sha(blockData) + "\"}]}";

  assert(::system((std::string("mkdir -p ") + stagedDir).c_str()) == 0);
  writeFile(stagedDir + "/123_456.fmb", blockData);
  writeFile(root + "/VECTMAP/.staging/" + session + "/manifest.json",
            manifestText);
  MapManifest manifest;
  assert(installer.validateStagedMap(session, manifest).ok);
  assert(installer.activateStagedMap(session, manifest).ok);

  const std::string originalRoot = root + "/VECTMAP/.maps/" + session;
  writeFile(originalRoot + "/+0032+0008/123_456.fmb", "bad-block");
  assert(::system((std::string("mkdir -p ") + stagedDir).c_str()) == 0);
  writeFile(stagedDir + "/123_456.fmb", blockData);
  writeFile(root + "/VECTMAP/.staging/" + session + "/manifest.json",
            manifestText);
  assert(installer.validateStagedMap(session, manifest).ok);

  auto repaired = installer.activateStagedMap(session, manifest);
  assert(repaired.ok);
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.sessionId == session);
  assert(selected.root != "/VECTMAP/.maps/" + session);
  assert(readFile(root + selected.root + "/+0032+0008/123_456.fmb") ==
         blockData);
}

static void testActivationRestoresOldMapWhenMetadataWriteFails() {
  std::string root = tempRoot();
  MetadataWriteFailingInstaller installer(root);
  const std::string session = "session-rollback";
  const std::string oldDir = root + "/VECTMAP/.maps/session-old/+9999+9999";
  const std::string stagedDir =
      root + "/VECTMAP/.staging/" + session + "/VECTMAP/map-new/+0032+0008";
  assert(::system((std::string("mkdir -p ") + oldDir).c_str()) == 0);
  assert(::system((std::string("mkdir -p ") + stagedDir).c_str()) == 0);
  writeFile(oldDir + "/old.fmb", "old-map-block");
  const std::string activePath = root + "/VECTMAP/active-map.json";
  writeFile(activePath, "{\"mapId\":\"map-old\",\"sessionId\":\"session-old\","
                        "\"root\":\"/VECTMAP/.maps/session-old\"}\n");

  const std::string blockData = validFmb(2);
  writeFile(stagedDir + "/123_456.fmb", blockData);
  const std::string manifestText =
      "{\"schemaVersion\":1,\"mapId\":\"map-new\",\"files\":[{\"path\":"
      "\"VECTMAP/map-new/+0032+0008/123_456.fmb\",\"bytes\":" +
      std::to_string(blockData.size()) + ","
      "\"sha256\":\"" +
      sha(blockData) + "\"}]}";
  writeFile(root + "/VECTMAP/.staging/" + session + "/manifest.json",
            manifestText);

  MapManifest manifest;
  auto validated = installer.validateStagedMap(session, manifest);
  assert(validated.ok);
  auto activated = installer.activateStagedMap(session, manifest);
  assert(!activated.ok);
  assert(activated.code == "active_write");
  assert(exists(oldDir + "/old.fmb"));
  assert(readFile(oldDir + "/old.fmb") == "old-map-block");
  assert(!exists(root + "/VECTMAP/.maps/" + session));
  std::string activeMapId;
  auto active = installer.readActiveMapId(activeMapId);
  assert(active.ok);
  assert(activeMapId == "map-old");
  assert(!exists(root + "/VECTMAP/.staging/" + session));
  assert(!exists(root + "/VECTMAP/.activation-transaction.json"));
}

static void testPrunesAbandonedStagingSessions() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string staging = root + "/VECTMAP/.staging";
  assert(::system((std::string("mkdir -p ") + staging + "/keep").c_str()) == 0);
  assert(::system(
             (std::string("mkdir -p ") + staging + "/abandoned").c_str()) == 0);
  writeFile(staging + "/keep/manifest.json", "keep");
  writeFile(staging + "/abandoned/block.fmb", "old");

  assert(installer.pruneStagingSessions("keep"));
  assert(exists(staging + "/keep/manifest.json"));
  assert(!exists(staging + "/abandoned"));
}

static void testPruningPreservesForeignFilesystemEntries() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string staging = root + "/VECTMAP/.staging";
  const std::string maps = root + "/VECTMAP/.maps";
  assert(::system((std::string("mkdir -p ") + staging + "/keep").c_str()) ==
         0);
  assert(::system((std::string("mkdir -p ") + staging + "/abandoned").c_str()) ==
         0);
  assert(::system((std::string("mkdir -p ") + maps + "/obsolete").c_str()) ==
         0);
  writeFile(staging + "/.DS_Store", "foreign metadata");
  writeFile(maps + "/.DS_Store", "foreign metadata");
  writeFile(staging + "/abandoned/file", "old transfer");
  writeFile(maps + "/obsolete/file", "old map");

  assert(installer.pruneStagingSessions("keep"));
  assert(installer.pruneObsoleteInstalledMaps());
  assert(exists(staging + "/.DS_Store"));
  assert(exists(maps + "/.DS_Store"));
  assert(!exists(staging + "/abandoned"));
  assert(!exists(maps + "/obsolete"));
}

static void testPreservesPreviousAndPrunesObsoleteVersions() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string maps = root + "/VECTMAP/.maps";
  assert(::system((std::string("mkdir -p ") + maps + "/current").c_str()) == 0);
  assert(::system((std::string("mkdir -p ") + maps + "/previous").c_str()) ==
         0);
  assert(::system((std::string("mkdir -p ") + maps + "/obsolete").c_str()) ==
         0);
  writeFile(maps + "/current/map.fmb", "current");
  writeFile(maps + "/previous/map.fmb", "previous");
  writeFile(maps + "/obsolete/map.fmb", "obsolete");
  writeFile(root + "/VECTMAP/active-map.json",
            "{\"mapId\":\"map-current\",\"sessionId\":\"current\","
            "\"root\":\"/VECTMAP/.maps/current\","
            "\"previousMapId\":\"map-previous\","
            "\"previousSessionId\":\"previous\","
            "\"previousRoot\":\"/VECTMAP/.maps/previous\"}\n");

  assert(installer.pruneObsoleteInstalledMaps());
  assert(exists(maps + "/current/map.fmb"));
  assert(exists(maps + "/previous/map.fmb"));
  assert(!exists(maps + "/obsolete"));
}

static void testPruningPreservesLiveDurableStreamReferences() {
  const std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string maps = root + "/VECTMAP/.maps";
  for (const std::string name :
       {"active", "previous", "installing", "ready", "pending", "transaction",
        "transaction-previous", "obsolete"}) {
    assert(::system((std::string("mkdir -p ") + maps + "/" + name).c_str()) ==
           0);
    writeFile(maps + "/" + name + "/map.fmb", name);
  }
  writeFile(root + "/VECTMAP/active-map.json",
            "{\"mapId\":\"map-active\",\"sessionId\":\"active\","
            "\"root\":\"/VECTMAP/.maps/active\","
            "\"previousMapId\":\"map-previous\","
            "\"previousSessionId\":\"previous\","
            "\"previousRoot\":\"/VECTMAP/.maps/previous\"}\n");
  writeFile(maps + "/installing/.installing", "installing");
  writeFile(maps + "/ready/.ready", "ready");
  writeFile(root + "/VECTMAP/.pending-stream-activation.json",
            "{\"root\":\"/VECTMAP/.maps/pending\"}\n");
  writeFile(root + "/VECTMAP/.activation-transaction.json",
            "{\"root\":\"/VECTMAP/.maps/transaction\","
            "\"previousRoot\":\"/VECTMAP/.maps/transaction-previous\"}\n");
  assert(installer.pruneObsoleteInstalledMaps());
  for (const std::string name : {"active", "previous", "installing", "pending",
                                  "transaction", "transaction-previous"}) {
    assert(exists(maps + "/" + name + "/map.fmb"));
  }
  assert(!exists(maps + "/ready"));
  assert(!exists(maps + "/obsolete"));
}

static void testPreservesLegacyLayoutAfterVersionedMapIsActive() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string vectmap = root + "/VECTMAP";
  assert(::system(
             (std::string("mkdir -p ") + vectmap + "/.maps/current/+0032+0008")
                 .c_str()) == 0);
  assert(
      ::system((std::string("mkdir -p ") + vectmap + "/+9999+9999").c_str()) ==
      0);
  writeFile(vectmap + "/.maps/current/+0032+0008/new.fmb", "new");
  writeFile(vectmap + "/+9999+9999/old.fmb", "old");
  writeFile(vectmap + "/active-map.json",
            "{\"mapId\":\"map-current\",\"sessionId\":\"current\","
            "\"root\":\"/VECTMAP/.maps/current\","
            "\"previousMapId\":\"map-legacy\","
            "\"previousRoot\":\"/VECTMAP\"}\n");

  assert(installer.pruneObsoleteInstalledMaps());
  assert(exists(vectmap + "/.maps/current/+0032+0008/new.fmb"));
  assert(exists(vectmap + "/+9999+9999/old.fmb"));
  assert(exists(vectmap + "/active-map.json"));
}

static void testRollsBackInterruptedVersionPublish() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string vectmap = root + "/VECTMAP";
  const std::string oldRoot = vectmap + "/.maps/session-old";
  const std::string newRoot = vectmap + "/.maps/session-new";
  const std::string staging = vectmap + "/.staging/session-new";
  assert(::system((std::string("mkdir -p ") + oldRoot).c_str()) == 0);
  assert(::system((std::string("mkdir -p ") + newRoot).c_str()) == 0);
  assert(::system((std::string("mkdir -p ") + staging).c_str()) == 0);
  writeFile(oldRoot + "/old.fmb", "old");
  writeFile(newRoot + "/partial.fmb", "partial");
  writeFile(staging + "/manifest.json", "partial");
  writeFile(vectmap + "/active-map.json",
            "{\"mapId\":\"map-old\",\"sessionId\":\"session-old\","
            "\"root\":\"/VECTMAP/.maps/session-old\"}\n");
  writeFile(vectmap + "/.activation-transaction.json",
            "{\"sessionId\":\"session-new\",\"mapId\":\"map-new\","
            "\"root\":\"/VECTMAP/.maps/session-new\","
            "\"previousMapId\":\"map-old\","
            "\"previousSessionId\":\"session-old\","
            "\"previousRoot\":\"/VECTMAP/.maps/session-old\","
            "\"phase\":\"publishing\"}\n");

  auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_rollback");
  assert(readFile(oldRoot + "/old.fmb") == "old");
  assert(!exists(newRoot));
  assert(!exists(staging));
  std::string activeMapId;
  assert(installer.readActiveMapId(activeMapId).ok);
  assert(activeMapId == "map-old");
  assert(!exists(vectmap + "/.activation-transaction.json"));
}

static void testRollbackPreservesPendingArchiveForBootResume() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string vectmap = root + "/VECTMAP";
  const std::string session = "session-new";
  const std::string oldRoot = vectmap + "/.maps/session-old";
  const std::string newRoot = vectmap + "/.maps/" + session;
  const std::string staging = installer.stagingRoot(session);
  assert(::system((std::string("mkdir -p ") + oldRoot).c_str()) == 0);
  assert(::system((std::string("mkdir -p ") + newRoot).c_str()) == 0);
  assert(::system((std::string("mkdir -p ") + staging).c_str()) == 0);
  writeFile(oldRoot + "/old.fmb", "old");
  writeFile(newRoot + "/partial.fmb", "partial");
  writeFile(staging + "/manifest.json", "partial");
  writeFile(installer.stagedArchivePath(session), "complete-archive");
  assert(installer.markPendingArchiveActivation(session));
  writeFile(vectmap + "/active-map.json",
            "{\"mapId\":\"map-old\",\"sessionId\":\"session-old\","
            "\"root\":\"/VECTMAP/.maps/session-old\"}\n");
  writeFile(vectmap + "/.activation-transaction.json",
            "{\"sessionId\":\"session-new\",\"mapId\":\"map-new\","
            "\"root\":\"/VECTMAP/.maps/session-new\","
            "\"previousMapId\":\"map-old\","
            "\"previousSessionId\":\"session-old\","
            "\"previousRoot\":\"/VECTMAP/.maps/session-old\","
            "\"phase\":\"publishing\"}\n");

  auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_rollback");
  assert(!exists(newRoot));
  assert(exists(installer.stagedArchivePath(session)));
  std::string pendingSession;
  assert(installer.readPendingArchiveActivation(pendingSession));
  assert(pendingSession == session);
}

static void testCompletesPointerSwitchInterruptedBeforeJournalCommit() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string vectmap = root + "/VECTMAP";
  const std::string newRoot = vectmap + "/.maps/session-commit";
  const std::string oldRoot = vectmap + "/.maps/session-old";
  const std::string blockData = validFmb();
  prepareInterruptedSelectedVersion(root, blockData);

  auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_commit");
  assert(readFile(newRoot + "/+0032+0008/new.fmb") == blockData);
  assert(readFile(oldRoot + "/old.fmb") == "old");
  std::string activeMapId;
  assert(installer.readActiveMapId(activeMapId).ok);
  assert(activeMapId == "map-new");
}

static void testJournalRecoveryRollsBackPartialSelectedVersion() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  prepareInterruptedSelectedVersion(root, validFmb());
  const std::string installed =
      root + "/VECTMAP/.maps/session-commit/+0032+0008/new.fmb";
  assert(::unlink(installed.c_str()) == 0);

  auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_rollback");
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.mapId == "map-old");
  assert(!exists(root + "/VECTMAP/.maps/session-commit"));
}

static void testJournalRecoveryRollsBackSameSizeCorruptSelectedVersion() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  prepareInterruptedSelectedVersion(root, validFmb());
  writeFile(root + "/VECTMAP/.maps/session-commit/+0032+0008/new.fmb",
            std::string(8, 'x'));

  auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_rollback");
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.mapId == "map-old");
  assert(!exists(root + "/VECTMAP/.maps/session-commit"));
}

static void testJournalRecoveryRollsBackMissingSelectedVersion() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string vectmap = root + "/VECTMAP";
  const std::string oldRoot = vectmap + "/.maps/session-old";
  assert(::system((std::string("mkdir -p ") + oldRoot).c_str()) == 0);
  writeFile(oldRoot + "/old.fmb", "old");
  writeFile(vectmap + "/active-map.json",
            "{\"mapId\":\"map-new\",\"sessionId\":\"session-new\","
            "\"root\":\"/VECTMAP/.maps/session-new\","
            "\"previousMapId\":\"map-old\","
            "\"previousSessionId\":\"session-old\","
            "\"previousRoot\":\"/VECTMAP/.maps/session-old\"}\n");
  writeFile(vectmap + "/.activation-transaction.json",
            "{\"sessionId\":\"session-new\",\"mapId\":\"map-new\","
            "\"root\":\"/VECTMAP/.maps/session-new\","
            "\"previousMapId\":\"map-old\","
            "\"previousSessionId\":\"session-old\","
            "\"previousRoot\":\"/VECTMAP/.maps/session-old\","
            "\"phase\":\"ready\"}\n");

  auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_rollback");
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.mapId == "map-old");
  assert(selected.root == "/VECTMAP/.maps/session-old");
  assert(readFile(oldRoot + "/old.fmb") == "old");
  assert(!exists(vectmap + "/.activation-transaction.json"));
}

static void testMissingSelectedVersionRestoresPreviousPointer() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string previousRoot = root + "/VECTMAP/.maps/session-old";
  assert(::system((std::string("mkdir -p ") + previousRoot).c_str()) == 0);
  writeFile(previousRoot + "/old.fmb", "old");
  writeFile(root + "/VECTMAP/active-map.json",
            "{\"mapId\":\"map-new\",\"sessionId\":\"session-new\","
            "\"root\":\"/VECTMAP/.maps/session-new\","
            "\"previousMapId\":\"map-old\","
            "\"previousSessionId\":\"session-old\","
            "\"previousRoot\":\"/VECTMAP/.maps/session-old\"}\n");

  auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_rollback");
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.mapId == "map-old");
  assert(selected.root == "/VECTMAP/.maps/session-old");
}

static void testMissingFirstInstallVersionClearsSelection() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  assert(::system((std::string("mkdir -p ") + root + "/VECTMAP").c_str()) == 0);
  writeFile(root + "/VECTMAP/active-map.json",
            "{\"mapId\":\"map-new\",\"sessionId\":\"session-new\","
            "\"root\":\"/VECTMAP/.maps/session-new\"}\n");

  auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_rollback");
  ActiveMapSelection selected;
  auto active = installer.readActiveMap(selected);
  assert(!active.ok);
  assert(active.code == "active_missing");
  assert(installer.recoverInterruptedActivation().ok);
}

static void testJournalRecoveryRestoresPreviousFromCorruptActiveMetadata() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string vectmap = root + "/VECTMAP";
  const std::string previousRoot = vectmap + "/.maps/session-old";
  assert(::system((std::string("mkdir -p ") + previousRoot).c_str()) == 0);
  writeFile(previousRoot + "/old.fmb", "old");
  writeFile(vectmap + "/active-map.json", "{not-json}\n");
  writeFile(vectmap + "/.activation-transaction.json",
            "{\"sessionId\":\"session-new\",\"mapId\":\"map-new\","
            "\"root\":\"/VECTMAP/.maps/session-new\","
            "\"previousMapId\":\"map-old\","
            "\"previousSessionId\":\"session-old\","
            "\"previousRoot\":\"/VECTMAP/.maps/session-old\","
            "\"phase\":\"publishing\"}\n");

  auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_rollback");
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.mapId == "map-old");
  assert(selected.root == "/VECTMAP/.maps/session-old");
}

static void testJournalRecoveryClearsCorruptFirstInstallMetadata() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string vectmap = root + "/VECTMAP";
  assert(::system((std::string("mkdir -p ") + vectmap + "/.maps/session-new")
                      .c_str()) == 0);
  writeFile(vectmap + "/.maps/session-new/partial.fmb", "partial");
  writeFile(vectmap + "/active-map.json", "{not-json}\n");
  writeFile(vectmap + "/.activation-transaction.json",
            "{\"sessionId\":\"session-new\",\"mapId\":\"map-new\","
            "\"root\":\"/VECTMAP/.maps/session-new\",\"phase\":"
            "\"publishing\"}\n");

  auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_rollback");
  ActiveMapSelection selected;
  auto active = installer.readActiveMap(selected);
  assert(!active.ok);
  assert(active.code == "active_missing");
  assert(!exists(vectmap + "/.maps/session-new"));
  assert(!exists(vectmap + "/.activation-transaction.json"));
  assert(installer.recoverInterruptedActivation().ok);
}

static void testRecoveryClearsCorruptMetadataWithoutJournal() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  assert(::system((std::string("mkdir -p ") + root + "/VECTMAP").c_str()) == 0);
  writeFile(root + "/VECTMAP/active-map.json", "{not-json}\n");

  auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_rollback");
  ActiveMapSelection selected;
  auto active = installer.readActiveMap(selected);
  assert(!active.ok);
  assert(active.code == "active_missing");
}

static void testRecoveryClearsCorruptJournalWithoutBlockingActiveMap() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string blockData = validFmb();
  prepareInterruptedSelectedVersion(root, blockData);
  writeFile(root + "/VECTMAP/.activation-transaction.json", "{not-json}\n");

  auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_commit");
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.mapId == "map-new");
  assert(readFile(root + selected.root + "/+0032+0008/new.fmb") == blockData);
  assert(!exists(root + "/VECTMAP/.activation-transaction.json"));
}

static void testCorruptJournalRollsBackUnverifiableSelectedMap() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  prepareInterruptedSelectedVersion(root, validFmb());
  writeFile(root + "/VECTMAP/.maps/session-commit/+0032+0008/new.fmb",
            std::string(8, 'x'));
  writeFile(root + "/VECTMAP/.activation-transaction.json", "{not-json}\n");

  auto recovered = installer.recoverInterruptedActivation();
  assert(recovered.ok);
  assert(recovered.code == "recovered_rollback");
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.mapId == "map-old");
  assert(!exists(root + "/VECTMAP/.maps/session-commit"));
}

static void testDamagedPrimaryKeepsSignedBackupEvidence() {
  const std::string root = tempRoot();
  MapTransferInstaller installer(root);
  prepareInterruptedSelectedVersion(root, validFmb());
  const std::string journal = root + "/VECTMAP/.activation-transaction.json";
  const std::string primary = "{not-json}\n";
  const std::string backup = "{\"protocolVersion\":2,\"sessionId\":\"foreign\","
                             "\"operationID\":\"" + std::string(32, '8') + "\"}";
  writeFile(journal, primary);
  writeFile(journal + ".bak", backup);
  const std::string selectedBefore = readFile(root + "/VECTMAP/active-map.json");

  // The damaged primary says nothing; the backup is signed, durable evidence
  // of another operation. Legacy recovery would select and delete both.
  const auto recovered = installer.recoverInterruptedActivation();
  assert(!recovered.ok);
  assert(readFile(journal) == primary);
  assert(readFile(journal + ".bak") == backup);
  assert(readFile(root + "/VECTMAP/active-map.json") == selectedBefore);
  assert(exists(root + "/VECTMAP/.maps/session-commit"));
  assert(exists(root + "/VECTMAP/.maps/session-old"));
  assert(installer.hasInterruptedActivation());
}

static void testJournalVersionEvidenceBlocksLegacyRecovery() {
  struct Version { const char *name; bool present; std::string bytes; bool evidence; };
  const std::string oversized(5000, ' ');
  // "legacy" keeps the fixture's own interrupted legacy journal.
  const std::vector<Version> primaries = {
      {"absent", false, "", false}, {"legacy", true, "", false},
      {"damaged", true, "{not-json}\n", false}};
  const std::vector<Version> backups = {
      {"absent", false, "", false},
      {"torn", true, "{\"sessionId\":\"sess", false},
      {"v2", true, "{\"protocolVersion\":2,\"sessionId\":\"session-commit\"}", true},
      {"v2-foreign", true, "{\"protocolVersion\":2,\"sessionId\":\"foreign\","
                           "\"operationID\":\"" + std::string(32, '8') + "\"}", true},
      {"receipt", true, "{\"sessionId\":\"session-commit\",\"manifestReceipt\":\"" +
                            std::string(64, '3') + "\"}", true},
      {"operation", true, "{\"operationID\":\"" + std::string(32, '8') + "\"}", true},
      {"unreadable", true, oversized, true}};
  // An unpublished temporary only counts when it carries evidence itself.
  const std::vector<Version> temporaries = {
      {"absent", false, "", false}, {"torn", true, "{\"phase\":\"re", false},
      {"unreadable", true, oversized, false},
      {"v2", true, "{\"protocolVersion\":2,\"operationID\":\"" +
                       std::string(32, '9') + "\"}", true}};
  for (const auto &primary : primaries) {
    std::string baseline;
    for (const auto &backup : backups) {
      // Without a primary or backup the temporary alone is removed (liveness);
      // a v2 backup alone dispatches the unchanged v2 recovery.
      if (!primary.present && (!backup.present ||
          backup.bytes.find("\"protocolVersion\":2") != std::string::npos)) continue;
      for (const auto &temporary : temporaries) {
        const std::string label = std::string(primary.name) + "/" + backup.name + "/" +
                                  temporary.name;
        const std::string root = tempRoot();
        MapTransferInstaller installer(root);
        prepareInterruptedSelectedVersion(root, validFmb());
        const std::string journal = root + "/VECTMAP/.activation-transaction.json";
        if (!primary.present) assert(::unlink(journal.c_str()) == 0);
        else if (!primary.bytes.empty()) writeFile(journal, primary.bytes);
        if (backup.present) writeFile(journal + ".bak", backup.bytes);
        if (temporary.present) writeFile(journal + ".tmp", temporary.bytes);
        const std::string selectedBefore = readFile(root + "/VECTMAP/active-map.json");
        const std::string primaryBefore = primary.present ? readFile(journal) : "";
        const auto recovered = installer.recoverInterruptedActivation();
        const auto check = [&](bool condition, const char *expectation) {
          if (condition) return;
          std::cerr << "FAIL " << label << ": " << expectation << " (" << recovered.code
                    << ")\n";
          std::abort();
        };
        if (backup.evidence || temporary.evidence) {
          check(!recovered.ok, "evidence in any journal version blocks legacy recovery");
          check(!primary.present || readFile(journal) == primaryBefore, "primary preserved");
          check(!backup.present || readFile(journal + ".bak") == backup.bytes,
                "backup preserved");
          check(!temporary.present || readFile(journal + ".tmp") == temporary.bytes,
                "temporary preserved");
          check(readFile(root + "/VECTMAP/active-map.json") == selectedBefore,
                "selection unchanged");
          check(exists(root + "/VECTMAP/.maps/session-commit") &&
                    exists(root + "/VECTMAP/.maps/session-old"),
                "map versions kept");
          check(installer.hasInterruptedActivation(), "journal still pending");
        } else {
          check(recovered.ok, "evidence-free journals keep the legacy recovery");
          check(!exists(journal) && !exists(journal + ".bak") && !exists(journal + ".tmp"),
                "legacy recovery clears every journal version");
          check(!installer.hasInterruptedActivation(), "activation is no longer blocked");
          if (baseline.empty()) baseline = recovered.code;
          check(recovered.code == baseline, "same outcome as without other versions");
        }
      }
    }
  }
}

static void testRejectsChecksumMismatch() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string session = "session-2";
  const std::string stagedDir =
      root + "/VECTMAP/.staging/" + session + "/VECTMAP/map-2/+0032+0008";
  assert(::system((std::string("mkdir -p ") + stagedDir).c_str()) == 0);
  const std::string actualData = validFmb();
  writeFile(stagedDir + "/123_456.fmb", actualData);
  const std::string manifestText =
      "{\"schemaVersion\":1,\"mapId\":\"map-2\",\"files\":[{\"path\":\"VECTMAP/"
      "map-2/+0032+0008/123_456.fmb\",\"bytes\":" +
      std::to_string(actualData.size()) + ",\"sha256\":\"" +
      sha(validFmb(2)) + "\"}]}";
  writeFile(root + "/VECTMAP/.staging/" + session + "/manifest.json",
            manifestText);

  MapManifest manifest;
  auto validated = installer.validateStagedMap(session, manifest);
  assert(!validated.ok);
  assert(validated.code == "file_sha256");
}

static void testVerificationReceiptControlsResumeEligibility() {
  std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string session = "session-receipt";
  const std::string stagedDir =
      root + "/VECTMAP/.staging/" + session + "/VECTMAP/map-1/+0032+0008";
  assert(::system((std::string("mkdir -p ") + stagedDir).c_str()) == 0);
  const std::string path = "VECTMAP/map-1/+0032+0008/123_456.fmb";
  const std::string blockData = validFmb();
  writeFile(stagedDir + "/123_456.fmb", blockData);
  writeFile(root + "/VECTMAP/.staging/" + session + "/manifest.json",
            "{\"schemaVersion\":1,\"mapId\":\"map-1\",\"files\":[{"
            "\"path\":\"" +
                path + "\",\"bytes\":" + std::to_string(blockData.size()) +
                ",\"sha256\":\"" + sha(blockData) + "\"}]}\n");

  map_transfer::ManifestFile expected;
  assert(installer.expectedStagedFile(session, path, expected).ok);
  assert(!installer.stagedFileVerified(session, expected));
  assert(installer.markStagedFileVerified(session, expected));
  assert(installer.stagedFileVerified(session, expected));
  installer.clearStagedFileVerification(session, expected);
  assert(!installer.stagedFileVerified(session, expected));

  const std::string legacyReceipt =
      installer.stagingRoot(session) + "/.verified/" + sha(path) +
      ".sha256";
  assert(::system((std::string("mkdir -p ") +
                   legacyReceipt.substr(0, legacyReceipt.find_last_of('/')))
                      .c_str()) == 0);
  writeFile(legacyReceipt, expected.sha256);
  assert(!installer.stagedFileVerified(session, expected));

  MapManifest manifest;
  assert(installer.validateStagedMap(session, manifest).ok);
  assert(installer.stagedFileVerified(session, manifest.files[0]));
}

static void testStoredArchivePreparesAndActivatesInBackgroundTransferPath() {
  const std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string session = "session-archive";
  const std::string blockPath = "VECTMAP/map-archive/+0032+0008/123_456.fmb";
  const std::string blockData = validFmb();
  const std::string manifest =
      "{\"schemaVersion\":1,\"mapId\":\"map-archive\",\"files\":[{"
      "\"path\":\"" +
      blockPath + "\",\"bytes\":" + std::to_string(blockData.size()) +
      ",\"sha256\":\"" + sha(blockData) +
      "\"}],\"preview\":{\"type\":\"boundary-png\",\"path\":"
      "\"preview.png\",\"width\":160,\"height\":96}}\n";
  assert(::system((std::string("mkdir -p ") + installer.stagingRoot(session))
                      .c_str()) == 0);
  writeStoredZip(installer.stagedArchivePath(session),
                 {{"manifest.json", manifest},
                  {blockPath, blockData},
                  {"ATTRIBUTION.txt", "OpenStreetMap"}});

  auto prepared = installer.prepareStagedArchive(session);
  assert(prepared.ok);
  assert(prepared.code == "archive_extracted");
  MapManifest parsed;
  assert(installer.validateStagedMap(session, parsed).ok);
  assert(parsed.mapId == "map-archive");
  assert(installer.activateStagedMap(session, parsed).ok);
  ActiveMapSelection selected;
  assert(installer.readActiveMap(selected).ok);
  assert(selected.mapId == "map-archive");
  assert(readFile(root + selected.root + "/+0032+0008/123_456.fmb") ==
         blockData);
  assert(!exists(installer.stagingRoot(session)));
}

static void testStoredArchiveResumesVerifiedFileCheckpoints() {
  const std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string session = "session-archive-resume";
  const std::string firstPath = "VECTMAP/map-resume/+0032+0008/100_100.fmb";
  const std::string secondPath = "VECTMAP/map-resume/+0032+0008/200_200.fmb";
  const std::string firstData = validFmb();
  const std::string secondData = validFmb(2);
  const std::string manifest =
      "{\"schemaVersion\":1,\"mapId\":\"map-resume\",\"files\":[{"
      "\"path\":\"" +
      firstPath + "\",\"bytes\":" + std::to_string(firstData.size()) +
      ",\"sha256\":\"" + sha(firstData) + "\"},{\"path\":\"" + secondPath +
      "\",\"bytes\":" + std::to_string(secondData.size()) + ",\"sha256\":\"" +
      sha(secondData) + "\"}]}\n";
  const std::string firstStaged =
      installer.stagingRoot(session) + "/" + firstPath;
  assert(::system((std::string("mkdir -p ") +
                   firstStaged.substr(0, firstStaged.find_last_of('/')))
                      .c_str()) == 0);
  writeFile(installer.stagingRoot(session) + "/manifest.json", manifest);
  writeFile(firstStaged, firstData);
  MapManifest stagedManifest;
  assert(installer.readStagedManifest(session, stagedManifest).ok);
  assert(installer.markStagedFileVerified(session, stagedManifest.files[0]));
  struct stat before = {};
  assert(::stat(firstStaged.c_str(), &before) == 0);

  writeStoredZip(installer.stagedArchivePath(session),
                 {{"manifest.json", manifest},
                  {firstPath, firstData},
                  {secondPath, secondData}});
  std::vector<map_transfer::ActivationProgress> progress;
  auto prepared = installer.prepareStagedArchive(
      session, [&](const map_transfer::ActivationProgress &value) {
        progress.push_back(value);
      });
  assert(prepared.ok);
  struct stat after = {};
  assert(::stat(firstStaged.c_str(), &after) == 0);
  assert(before.st_ino == after.st_ino);
  assert(readFile(installer.stagingRoot(session) + "/" + secondPath) ==
         secondData);
  MapManifest validated;
  assert(installer.validateStagedMap(session, validated).ok);
  assert(installer.stagedFileVerified(session, validated.files[0]));
  assert(installer.stagedFileVerified(session, validated.files[1]));
  assert(!progress.empty());
  assert(progress.front().step == 1);
  assert(progress.front().completed == 0);
  assert(progress.back().step == 2);
  assert(progress.back().completed == progress.back().total);
}

static void testStoredArchiveRejectsMissingCentralDirectory() {
  const std::string root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string session = "session-truncated-archive";
  assert(::system((std::string("mkdir -p ") + installer.stagingRoot(session))
                      .c_str()) == 0);
  writeStoredZip(installer.stagedArchivePath(session),
                 {{"manifest.json", "{}"}}, false);

  auto prepared = installer.prepareStagedArchive(session);
  assert(!prepared.ok);
  assert(prepared.code == "archive_truncated");
  assert(exists(installer.stagedArchivePath(session)));
  assert(!exists(installer.stagingRoot(session) + "/manifest.json"));
}

static void testPendingArchiveActivationSurvivesRestart() {
  const std::string root = tempRoot();
  MapTransferInstaller first(root);
  const std::string session = "session-pending-archive";
  assert(::system(
             (std::string("mkdir -p ") + first.stagingRoot(session)).c_str()) ==
         0);
  writeFile(first.stagedArchivePath(session), "archive");
  assert(first.markPendingArchiveActivation(session));

  MapTransferInstaller afterRestart(root);
  std::string recoveredSession;
  assert(afterRestart.readPendingArchiveActivation(recoveredSession));
  assert(recoveredSession == session);
  assert(afterRestart.discardStagedSession(session));
  assert(!exists(afterRestart.stagingRoot(session)));
  assert(afterRestart.clearPendingArchiveActivation());
  assert(!afterRestart.readPendingArchiveActivation(recoveredSession));
}

static map_transfer::InstalledMap checkedMap(const MapTransferInstaller &installer,
                                             const std::string &session) {
  map_transfer::MapTransferInstaller::LibraryFileCheck check;
  check.sessionId = session;
  // Pausing before every other card read must not change the answer.
  unsigned calls = 0;
  const auto shouldYield = [&calls] { return calls++ % 2 == 0; };
  auto status = installer.resumeInstalledMapCheck(check, shouldYield);
  assert(status.code == "library_deferred");
  while (status.code == "library_deferred")
    status = installer.resumeInstalledMapCheck(check, shouldYield);
  assert(status.ok);
  return check.map;
}

// Reads one map in full, pausing before every other card read.
static std::string contentsVerdict(const MapTransferInstaller &installer,
                                   const std::string &session) {
  map_transfer::MapTransferInstaller::ContentsCheck check;
  check.sessionId = session;
  unsigned calls = 0;
  for (;;) {
    const auto status = installer.resumeContentsCheck(check, [&calls] { return calls++ % 2 == 0; });
    if (status.code != "library_deferred") return status.code;
  }
}

// The saved index spares reads. It never adds a map that the card lacks, hides
// one that it holds, or decides anything about the payload files.
static void testLibraryIndex(const std::string &root,
                             const std::vector<map_transfer::InstalledMap> &maps) {
  MapTransferInstaller installer(root);
  const auto path = root + "/VECTMAP/.library-index.jsonl";
  std::vector<map_transfer::InstalledMap> index, listed;
  assert(!installer.readLibraryIndex(index) && index.empty());
  auto saved = maps;
  saved[0].presentation.displayName = "S\xc3\xa3o \\ \"payloadBytes\":7,\"mapId\":\"x\"";
  saved[1].presentation.hasBoundsE7 = false;
  saved[1].presentation.boundsE7.fill(0);
  saved[1].presentation.displayName.clear();
  saved[2].signedManifestReceipt = std::string(64, 'c');
  saved[3].available = false; saved[3].filesChecked = true;
  assert(installer.writeLibraryIndex(saved));
  assert(MapTransferInstaller(root).readLibraryIndex(index) && index.size() == saved.size());
  for (size_t i = 0; i < saved.size(); ++i) {
    assert(index[i].sameInstallation(saved[i]));
    // A restart checks every map again, a damaged one included.
    assert(index[i].available && !index[i].filesChecked);
  }
  assert(installer.writeLibraryIndex(maps) && installer.readLibraryIndex(index));

  // Every directory is known: nothing is left to pause for.
  map_transfer::MapTransferInstaller::LibraryScan scan;
  scan.known = index;
  const auto neverRead = []() -> bool { assert(!"a known map needs no metadata read"); return true; };
  assert(installer.resumeMapLibrary(scan, neverRead).ok && scan.maps.size() == maps.size());

  // Stale: one map is gone from the index, one from the card.
  auto stale = index; stale.erase(stale.begin());
  auto gone = index.back(); gone.sessionId = "zz-gone"; gone.root = "/VECTMAP/.maps/zz-gone";
  stale.push_back(gone);
  assert(installer.readMapLibrary(listed, stale).ok && listed.size() == maps.size());
  for (size_t i = 0; i < maps.size(); ++i) assert(listed[i].sameInstallation(maps[i]));

  // Stale metadata under a present directory is listed, but the check behind
  // the list reports the card, and a selection with the stale receipt fails.
  auto wrong = index; wrong[1].manifestReceipt = std::string(64, 'd');
  assert(installer.readMapLibrary(listed, wrong).ok && !listed[1].sameInstallation(maps[1]));
  assert(checkedMap(installer, listed[1].sessionId).sameInstallation(maps[1]));
  assert(installer.selectInstalledMap(listed[1].sessionId, listed[1].manifestReceipt).code ==
         "library_identity");
  assert(installer.removeInstalledMap(listed[1].sessionId, listed[1].manifestReceipt).code ==
         "library_identity");

  // A directory that is no completed installation fails its check.
  assert(::system(("mkdir -p " + root + "/VECTMAP/.maps/unfinished").c_str()) == 0);
  map_transfer::MapTransferInstaller::LibraryFileCheck unfinished;
  unfinished.sessionId = "unfinished";
  assert(installer.resumeInstalledMapCheck(unfinished, nullptr).code == "library_manifest");
  assert(installer.readMapLibrary(listed, index).ok && listed.size() == maps.size());
  assert(::system(("rm -r " + root + "/VECTMAP/.maps/unfinished").c_str()) == 0);

  // A damaged, truncated or future file is no index, never a shorter list.
  std::string text = readFile(path);
  for (const auto &bad : {std::string(), text.substr(0, text.size() - 40),
                          text.substr(0, text.find('\n')), text + "{}\n",
                          "{\"schemaVersion\":2" + text.substr(text.find(','))}) {
    writeFile(path, bad);
    assert(!installer.readLibraryIndex(index) && index.empty());
  }
  // A power cut at any step of a write leaves the old index, the new one or
  // none, and the next write succeeds.
  class IndexCut : public MapTransferInstaller {
  public:
    using MapTransferInstaller::MapTransferInstaller;
    mutable int remaining = 0;
  protected:
    void storageMutationBoundary(const char *, const std::string &, bool) const override {
      if (remaining-- == 0) throw 42;
    }
  };
  auto shorter = maps; shorter.pop_back();
  bool cut = true;
  for (int step = 0; cut; ++step) {
    assert(step < 64);
    assert(installer.writeLibraryIndex(maps));
    IndexCut cutting(root);
    cutting.remaining = step;
    cut = false;
    try { assert(cutting.writeLibraryIndex(shorter)); } catch (int) { cut = true; }
    if (installer.readLibraryIndex(index))
      assert(index.size() == maps.size() || index.size() == shorter.size());
    assert(cut || index.size() == shorter.size());
  }
  assert(installer.writeLibraryIndex({}) && installer.readLibraryIndex(index) && index.empty());
  assert(::unlink(path.c_str()) == 0);
}

static void testPersistentMapLibrary() {
  const auto root = tempRoot();
  MapTransferInstaller installer(root);
  const auto data = validFmb();
  for (int i = 0; i < 6; ++i) {
    const auto session = "city-" + std::to_string(i);
    const auto mapID = "map-" + std::to_string(i);
    const auto stage = installer.stagingRoot(session);
    assert(::system(("mkdir -p " + stage + "/VECTMAP/" + mapID + "/+0000+0000").c_str()) == 0);
    writeFile(stage + "/VECTMAP/" + mapID + "/+0000+0000/0.fmb", data);
    writeFile(stage + "/manifest.json", "{\"schemaVersion\":1,\"mapId\":\"" + mapID +
        "\",\"displayName\":\"City " + std::to_string(i) +
        "\",\"boundsE7\":[1200000000,300000000,1220000000,320000000],\"files\":[{\"path\":\"VECTMAP/" +
        mapID + "/+0000+0000/0.fmb\",\"bytes\":" + std::to_string(data.size()) +
        ",\"sha256\":\"" + sha(data) + "\"}]}");
    MapManifest manifest;
    assert(installer.validateStagedMap(session, manifest).ok);
    assert(installer.activateStagedMap(session, manifest).ok);
    assert(installer.pruneObsoleteInstalledMaps());
  }
  std::vector<map_transfer::InstalledMap> maps;
  assert(installer.readMapLibrary(maps).ok && maps.size() == 6);
  assert(maps[0].presentation.displayName == "City 0");
  // Golden receipt recorded before the receipt serializer used appends.
  assert(maps[0].manifestReceipt ==
         "1bb8e3b231b440be1d878d92341b02563724611b0b315b10958e05df8e7d46a5");
  assert(maps[0].payloadBytes == data.size());
  assert(maps[0].contains(310000000, 1210000000));
  assert(!maps[0].contains(310000000, 1030000000));
  assert(!installer.installedMapCovers(maps[0], 310000000, 1210000000));
  auto origin = maps[0]; origin.presentation.boundsE7 = {-1000000, -1000000, 1000000, 1000000};
  assert(::system(("mkdir -p " + root + origin.root + "/+000+000").c_str()) == 0);
  writeFile(root + origin.root + "/+000+000/0_0.fmb", data);
  assert(installer.installedMapCovers(origin, 0, 0));
  assert(installer.mapRootHasBlock(origin.root, 0, 0));
  assert(!installer.mapRootHasBlock(origin.root, 900000000, 0));
  assert(map_transfer::libraryPositionBlockKey(0, 0) == map_transfer::libraryPositionBlockKey(1, 1));


  assert(map_transfer::coveringLibraryMap(maps, "", 310000000, 1210000000)->sessionId == "city-0");
  assert(map_transfer::coveringLibraryMap(maps, maps[5].root, 310000000, 1210000000) == nullptr);
  assert(map_transfer::coveringLibraryMap(maps, "", 310000000, 1030000000) == nullptr);
  assert(map_transfer::coveringLibraryMap(maps, "", 310000000, 1210000000, {"city-0"})->sessionId == "city-1");
  auto smaller = maps[0]; smaller.sessionId = "smaller"; smaller.root += "-smaller";
  smaller.presentation.boundsE7 = {1205000000, 305000000, 1215000000, 315000000};
  maps.push_back(smaller);
  assert(map_transfer::coveringLibraryMap(maps, "", 310000000, 1210000000)->sessionId == "smaller");
  maps.pop_back();
  const auto path = root + maps[0].root + "/+0000+0000/0.fmb";
  struct stat before{}, after{};
  assert(::stat(path.c_str(), &before) == 0);
  ActiveMapSelection selected;
  assert(!installer.selectInstalledMap(maps[0].sessionId, std::string(64, '0'), false, &selected).ok);
  assert(selected.root.empty());
  // Both the switch and an idempotent retry owe the renderer the same selection.
  for (int attempt = 0; attempt < 2; ++attempt) {
    selected = {};
    assert(installer.selectInstalledMap(maps[0].sessionId, maps[0].manifestReceipt, false, &selected).ok);
    assert(selected.sessionId == "city-0" && selected.root == maps[0].root);
    assert(selected.previousSessionId == "city-5");
  }
  assert(installer.readActiveMap(selected).ok && selected.sessionId == "city-0");
  assert(selected.previousSessionId == "city-5");
  assert(::stat(path.c_str(), &after) == 0 && before.st_ino == after.st_ino);
  assert(installer.recoverInterruptedActivation().ok);
  assert(installer.readActiveMap(selected).ok && selected.sessionId == "city-0");
  assert(!installer.removeInstalledMap(maps[0].sessionId, maps[0].manifestReceipt).ok);
  assert(!installer.removeInstalledMap(maps[5].sessionId, maps[5].manifestReceipt).ok);
  assert(installer.removeInstalledMap(maps[2].sessionId, maps[2].manifestReceipt).ok);
  assert(installer.readMapLibrary(maps).ok && maps.size() == 5);
  // Resume the real filesystem scan across repeated pauses. It must list each
  // map exactly once, without reading any payload file.
  map_transfer::MapTransferInstaller::LibraryScan scan;
  static unsigned yieldChecks = 0;
  const auto shouldYield = [] { return ++yieldChecks % 3 == 0; };
  auto scanStatus = installer.resumeMapLibrary(scan, shouldYield);
  assert(scanStatus.code == "library_deferred");
  for (unsigned slices = 0; scanStatus.code == "library_deferred" && slices < 32; ++slices)
    scanStatus = installer.resumeMapLibrary(scan, shouldYield);
  assert(scanStatus.ok && scan.maps.size() == maps.size());
  for (size_t i = 0; i < maps.size(); ++i) {
    assert(scan.maps[i].sameInstallation(maps[i]));
    assert(scan.maps[i].available && !scan.maps[i].filesChecked);
  }
  testLibraryIndex(root, maps);
  // Same-size corruption is deliberately invisible to the inventory and to a
  // switch. The full read behind the switch finds it and names the way back.
  const auto corrupt = root + maps[1].root + "/+0000+0000/0.fmb";
  writeFile(corrupt, std::string(data.size(), 'x'));
  assert(installer.selectInstalledMap(maps[1].sessionId, maps[1].manifestReceipt).ok);
  assert(installer.contentsState(maps[1].root) == ContentsState::Pending);
  assert(contentsVerdict(installer, maps[1].sessionId) == "library_contents_damaged");
  assert(installer.leaveDamagedMap(maps[1].sessionId, selected).ok && selected.sessionId == "city-0");
  assert(selected.previousSessionId == maps[1].sessionId);
  // From then on it is listed as damaged and refused at once.
  assert(installer.contentsState(maps[1].root) == ContentsState::Damaged);
  assert(!checkedMap(installer, maps[1].sessionId).available);
  assert(installer.selectInstalledMap(maps[1].sessionId, maps[1].manifestReceipt).code == "library_integrity");
  assert(installer.readActiveMap(selected).ok && selected.sessionId == "city-0");
  MetadataWriteFailingInstaller failing(root);
  assert(!failing.selectInstalledMap(maps[3].sessionId, maps[3].manifestReceipt).ok);
  assert(installer.readActiveMap(selected).ok && selected.sessionId == "city-0");
  assert(!installer.selectInstalledMap("../city-1", maps[1].manifestReceipt).ok);
  assert(installer.automaticMapSelection());
  assert(installer.setAutomaticMapSelection(false));
  assert(!MapTransferInstaller(root).automaticMapSelection());
  assert(installer.setAutomaticMapSelection(true));
  assert(MapTransferInstaller(root).automaticMapSelection());
  // A truncated completed root remains visible and removable; a cut after
  // rename can no longer hide an undeletable half-removed installation.
  auto damaged = maps[3];
  writeFile(root + damaged.root + "/+0000+0000/0.fmb", "");
  assert(installer.readMapLibrary(maps).ok);
  const auto unavailable = std::find_if(maps.begin(), maps.end(), [&](const auto &m) { return m.sessionId == damaged.sessionId; });
  // The list itself never looks at payload files; the check behind it does.
  assert(unavailable != maps.end() && unavailable->available && !unavailable->filesChecked);
  assert(checkedMap(installer, damaged.sessionId).filesChecked);
  assert(!checkedMap(installer, damaged.sessionId).available);
  assert(!installer.selectInstalledMap(damaged.sessionId, damaged.manifestReceipt).ok);
  class RemovalCut : public MapTransferInstaller {
  public: using MapTransferInstaller::MapTransferInstaller;
  protected:
    void storageMutationBoundary(const char *op, const std::string &path, bool after) const override {
      if (after && std::string(op) == "rename" && path.find("/.removing-") != std::string::npos) throw 42;
    }
  } removal(root);
  bool interrupted = false;
  try { removal.removeInstalledMap(damaged.sessionId, damaged.manifestReceipt); } catch (int) { interrupted = true; }
  assert(interrupted);
  const auto tombstone = root + "/VECTMAP/.maps/.removing-" + damaged.sessionId;
  assert(exists(tombstone));
  assert(installer.pruneObsoleteInstalledMaps());
  assert(!exists(tombstone));
  const auto overflowRoot = tempRoot();
  for (int i = 0; i < 33; ++i) {
    const auto slot = overflowRoot + "/VECTMAP/.maps/external-" + std::to_string(i);
    assert(::system(("mkdir -p " + slot + " && cp -R " + root + "/VECTMAP/.maps/city-0/. " + slot).c_str()) == 0);
  }
  MapTransferInstaller overflow(overflowRoot);
  assert(overflow.readMapLibrary(maps).ok && maps.size() == 32);
  assert(overflow.removeInstalledMap(maps.front().sessionId, maps.front().manifestReceipt).ok);
  assert(overflow.readMapLibrary(maps).ok && maps.size() == 32);
}

// Simulates a power cut at an exact atomic-write boundary (before or after the
// write lands), or a write that fails without crashing.
struct WriteCut {};
class CuttingInstaller : public MapTransferInstaller {
public:
  enum class Mode { BeforeWrite, AfterWrite, FailWrite };
  CuttingInstaller(const std::string &root, std::string suffix, Mode mode)
      : MapTransferInstaller(root), suffix_(std::move(suffix)), mode_(mode) {}

protected:
  bool writeTextFileAtomic(const std::string &path, const std::string &text) const override {
    const bool target = path.size() >= suffix_.size() &&
        path.compare(path.size() - suffix_.size(), suffix_.size(), suffix_) == 0;
    if (target && mode_ == Mode::BeforeWrite) throw WriteCut{};
    if (target && mode_ == Mode::FailWrite) return false;
    const bool written = MapTransferInstaller::writeTextFileAtomic(path, text);
    if (target && mode_ == Mode::AfterWrite) throw WriteCut{};
    return written;
  }

private:
  std::string suffix_;
  Mode mode_;
};

static std::vector<map_transfer::InstalledMap> buildLibrary(const std::string &root, int count) {
  MapTransferInstaller installer(root);
  const auto data = validFmb();
  for (int i = 0; i < count; ++i) {
    const auto session = "town-" + std::to_string(i);
    const auto mapID = "town-map-" + std::to_string(i);
    const auto stage = installer.stagingRoot(session);
    assert(::system(("mkdir -p " + stage + "/VECTMAP/" + mapID + "/+0000+0000").c_str()) == 0);
    writeFile(stage + "/VECTMAP/" + mapID + "/+0000+0000/0.fmb", data);
    writeFile(stage + "/manifest.json", "{\"schemaVersion\":1,\"mapId\":\"" + mapID +
        "\",\"files\":[{\"path\":\"VECTMAP/" + mapID + "/+0000+0000/0.fmb\",\"bytes\":" +
        std::to_string(data.size()) + ",\"sha256\":\"" + sha(data) + "\"}]}");
    MapManifest manifest;
    assert(installer.validateStagedMap(session, manifest).ok);
    assert(installer.activateStagedMap(session, manifest).ok);
  }
  std::vector<map_transfer::InstalledMap> maps;
  assert(installer.readMapLibrary(maps).ok && maps.size() == size_t(count));
  return maps;
}

// A large file is read in steps over many pauses, continues at the same byte,
// and stays read after the memory of the check was given back.
static void testContentsCheckResumesInsideAFile() {
  const auto root = tempRoot();
  MapTransferInstaller installer(root);
  const std::string session = "large", folder = "/VECTMAP/large-map/+0000+0000/";
  const auto stage = installer.stagingRoot(session);
  assert(::system(("mkdir -p " + stage + folder).c_str()) == 0);
  std::string files;
  std::string contents[2];
  for (int i = 0; i < 2; ++i) {
    contents[i] = "Polygons:0\nPolylines:500\n";
    for (int line = 0; line < 500; ++line)
      contents[i] += "0x5678\n2\n14\n7\nbbox:0,0,5,6\ncoords:0," + std::to_string(i) + ";5,6;\n";
    const auto name = folder + std::to_string(i) + ".fmp";
    writeFile(stage + name, contents[i]);
    files += std::string(i ? "," : "") + "{\"path\":\"" + name.substr(1) + "\",\"bytes\":" +
        std::to_string(contents[i].size()) + ",\"sha256\":\"" + sha(contents[i]) + "\"}";
  }
  writeFile(stage + "/manifest.json",
            "{\"schemaVersion\":1,\"mapId\":\"large-map\",\"files\":[" + files + "]}");
  MapManifest manifest;
  const auto staged = installer.validateStagedMap(session, manifest);
  if (!staged.ok) std::cerr << staged.code << ": " << staged.message << "\n";
  assert(staged.ok && installer.activateStagedMap(session, manifest).ok);

  map_transfer::MapTransferInstaller::ContentsCheck check;
  check.sessionId = session;
  uint64_t lastOffset = 0;
  bool insideAFile = false;
  int slices = 0;
  // One read per slice at most.
  const auto oneRead = [&](unsigned &calls) { return [&calls, &check] { return check.opened && calls++ > 0; }; };
  while (check.nextFile == 0) {
    unsigned calls = 0;
    assert(installer.resumeContentsCheck(check, oneRead(calls)).code == "library_deferred");
    if (check.nextFile == 0) {
      insideAFile = insideAFile || check.offset != 0;
      assert(check.offset > lastOffset || slices == 0);
      lastOffset = check.offset;
    }
    assert(++slices < 20);
  }
  assert(insideAFile && slices >= 5);
  check.park();
  assert(!check.opened && check.nextFile == 1 && check.files.empty() && check.text.empty());
  // The first file is not read again; the second one is, from its start.
  const auto first = root + "/VECTMAP/.maps/large/+0000+0000/0.fmp";
  const auto second = root + "/VECTMAP/.maps/large/+0000+0000/1.fmp";
  assert(::chmod(first.c_str(), 0) == 0);
  assert(installer.resumeContentsCheck(check, nullptr).code == "library_contents_proven");
  assert(::chmod(first.c_str(), 0644) == 0);
  // One changed byte at the end of a large file is found.
  auto changed = contents[1]; changed.back() = ' ';
  writeFile(second, changed);
  assert(contentsVerdict(installer, session) == "library_contents_damaged");
  assert(installer.contentsState("/VECTMAP/.maps/large") == ContentsState::Damaged);
}

// N6: a manual Use journals its exact target before the pointer moves. Every
// pointer/policy boundary reconciles to the durable pointer: pinned manual if
// it moved, otherwise the earlier policy is untouched.
static void testManualSelectionJournalRecovery() {
  using Mode = CuttingInstaller::Mode;
  const auto useTarget = [](MapTransferInstaller &installer, const map_transfer::InstalledMap &map) {
    assert(installer.writeManualSelectionIntent(map.sessionId, map.root, map.manifestReceipt));
    return installer.selectInstalledMap(map.sessionId, map.manifestReceipt);
  };
  for (const bool earlierAutomatic : {true, false}) {
    // Cut after the journal, before the pointer: Use never happened.
    {
      const auto root = tempRoot(); const auto maps = buildLibrary(root, 3);
      assert(MapTransferInstaller(root).setAutomaticMapSelection(earlierAutomatic));
      CuttingInstaller cut(root, "/.library-selection-intent.json", Mode::AfterWrite);
      bool interrupted = false;
      try { (void)useTarget(cut, maps[0]); } catch (const WriteCut &) { interrupted = true; }
      assert(interrupted);
      MapTransferInstaller rebooted(root);
      assert(rebooted.manualSelectionIntentPending());
      assert(rebooted.reconcileManualSelectionIntent().code == "library_intent_discarded");
      assert(rebooted.automaticMapSelection() == earlierAutomatic && !rebooted.manualSelectionIntentPending());
    }
    // Cut before the canonical pointer write lands: Use never happened.
    {
      const auto root = tempRoot(); const auto maps = buildLibrary(root, 3);
      assert(MapTransferInstaller(root).setAutomaticMapSelection(earlierAutomatic));
      CuttingInstaller cut(root, "/VECTMAP/active-map.json", Mode::BeforeWrite);
      bool interrupted = false;
      try { (void)useTarget(cut, maps[0]); } catch (const WriteCut &) { interrupted = true; }
      assert(interrupted);
      MapTransferInstaller rebooted(root);
      ActiveMapSelection active; assert(rebooted.readActiveMap(active).ok && active.root != maps[0].root);
      assert(rebooted.reconcileManualSelectionIntent().code == "library_intent_discarded");
      assert(rebooted.automaticMapSelection() == earlierAutomatic);
    }
    // Cut after the pointer, before the policy: the reboot pins manual.
    {
      const auto root = tempRoot(); const auto maps = buildLibrary(root, 3);
      assert(MapTransferInstaller(root).setAutomaticMapSelection(earlierAutomatic));
      CuttingInstaller cut(root, "/VECTMAP/active-map.json", Mode::AfterWrite);
      bool interrupted = false;
      try { (void)useTarget(cut, maps[0]); } catch (const WriteCut &) { interrupted = true; }
      assert(interrupted);
      MapTransferInstaller rebooted(root);
      ActiveMapSelection active; assert(rebooted.readActiveMap(active).ok && active.root == maps[0].root);
      assert(rebooted.reconcileManualSelectionIntent().code == "library_intent_manual");
      assert(!rebooted.automaticMapSelection() && !rebooted.manualSelectionIntentPending());
    }
    // Cut after the policy, before the journal cleanup: settles idempotently.
    {
      const auto root = tempRoot(); const auto maps = buildLibrary(root, 3);
      assert(MapTransferInstaller(root).setAutomaticMapSelection(earlierAutomatic));
      MapTransferInstaller installer(root);
      assert(useTarget(installer, maps[0]).ok);
      CuttingInstaller cut(root, "/VECTMAP/.library-automatic", Mode::AfterWrite);
      bool interrupted = false;
      try { (void)cut.reconcileManualSelectionIntent(); } catch (const WriteCut &) { interrupted = true; }
      assert(interrupted && installer.manualSelectionIntentPending() && !installer.automaticMapSelection());
      MapTransferInstaller rebooted(root);
      assert(rebooted.reconcileManualSelectionIntent().code == "library_intent_manual");
      assert(!rebooted.automaticMapSelection() && !rebooted.manualSelectionIntentPending());
    }
    // Renderer rollback after a durable pointer write: the journal is dropped
    // and the earlier policy stays exactly as it was.
    {
      const auto root = tempRoot(); const auto maps = buildLibrary(root, 3);
      assert(MapTransferInstaller(root).setAutomaticMapSelection(earlierAutomatic));
      MapTransferInstaller installer(root);
      assert(useTarget(installer, maps[0]).ok);
      assert(installer.rollbackActiveMap(maps[0].sessionId).ok);
      assert(installer.reconcileManualSelectionIntent().code == "library_intent_discarded");
      assert(installer.automaticMapSelection() == earlierAutomatic);
    }
  }
  // A path can exist and still be unreadable. Substitute a directory to
  // force a failed read even when the host runs these tests as root.
  for (const auto *name : {"active-map.json", ".library-selection-intent.json"}) {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 3);
    MapTransferInstaller installer(root);
    assert(useTarget(installer, maps[0]).ok);
    const auto path = root + "/VECTMAP/" + name;
    const auto saved = path + ".saved";
    assert(::rename(path.c_str(), saved.c_str()) == 0);
    assert(::mkdir(path.c_str(), 0755) == 0);
    if (std::string(name) == "active-map.json") {
      const auto use = installer.selectInstalledMap(maps[1].sessionId,
                                                    maps[1].manifestReceipt, true);
      assert(!use.ok && use.code == "active_read");
    }
    assert(installer.reconcileManualSelectionIntent().code == "library_policy_write");
    assert(installer.manualSelectionIntentPending());
    assert(::rmdir(path.c_str()) == 0);
    assert(::rename(saved.c_str(), path.c_str()) == 0);
    assert(installer.reconcileManualSelectionIntent().code == "library_intent_manual");
    assert(!installer.manualSelectionIntentPending() && !installer.automaticMapSelection());
  }
  // Only an absent primary permits a stale automatic policy to be read
  // from its backup. An unreadable primary keeps the manual choice safe.
  {
    const auto root = tempRoot();
    MapTransferInstaller installer(root);
    assert(installer.setAutomaticMapSelection(false));
    const auto path = root + "/VECTMAP/.library-automatic";
    writeFile(path + ".bak", "auto\n");
    assert(!installer.automaticMapSelection());
    assert(::rename(path.c_str(), (path + ".saved").c_str()) == 0);
    assert(installer.automaticMapSelection());
    assert(::mkdir(path.c_str(), 0755) == 0);
    assert(!installer.automaticMapSelection());
  }
  // Permanent damage must still be recoverable. Temporarily losing access
  // to the backup must not consume the last good selection.
  {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 3);
    MapTransferInstaller installer(root);
    assert(useTarget(installer, maps[0]).ok);
    const auto primary = root + "/VECTMAP/active-map.json";
    const auto backup = primary + ".bak";
    const auto original = readFile(primary);
    writeFile(primary, std::string(4097, 'x'));
    assert(::mkdir(backup.c_str(), 0755) == 0);
    assert(installer.recoverInterruptedActivation().code == "active_read");
    assert(installer.manualSelectionIntentPending());
    assert(::rmdir(backup.c_str()) == 0);
    writeFile(backup, original);
    assert(installer.recoverInterruptedActivation().code == "recovered_rollback");
    assert(readFile(primary) == original);
    assert(installer.reconcileManualSelectionIntent().code == "library_intent_manual");
    assert(!installer.automaticMapSelection() && !installer.manualSelectionIntentPending());
  }
  for (const bool withBackup : {false, true}) {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 3);
    MapTransferInstaller installer(root);
    assert(installer.setAutomaticMapSelection(true));
    assert(useTarget(installer, maps[0]).ok);
    const auto intent = root + "/VECTMAP/.library-selection-intent.json";
    if (withBackup) writeFile(intent + ".bak", readFile(intent));
    writeFile(intent, std::string(1025, 'x'));
    const auto reconciled = installer.reconcileManualSelectionIntent();
    assert(reconciled.code == (withBackup ? "library_intent_manual" : "library_intent_discarded"));
    assert(!installer.manualSelectionIntentPending());
    assert(installer.automaticMapSelection() == !withBackup);
  }
  // A policy write failure keeps the journal as the durable manual pin and is
  // retried until it lands; a failed journal write performs no selection.
  {
    const auto root = tempRoot(); const auto maps = buildLibrary(root, 3);
    MapTransferInstaller installer(root);
    assert(useTarget(installer, maps[1]).ok);
    CuttingInstaller failing(root, "/VECTMAP/.library-automatic", Mode::FailWrite);
    assert(failing.reconcileManualSelectionIntent().code == "library_policy_write");
    assert(failing.manualSelectionIntentPending() && failing.automaticMapSelection());
    assert(installer.reconcileManualSelectionIntent().code == "library_intent_manual");
    assert(!installer.automaticMapSelection() && !installer.manualSelectionIntentPending());
    CuttingInstaller noJournal(root, "/.library-selection-intent.json", Mode::FailWrite);
    assert(!noJournal.writeManualSelectionIntent(maps[2].sessionId, maps[2].root, maps[2].manifestReceipt));
    assert(!noJournal.manualSelectionIntentPending());
    // An explicit automatic choice discards an unsettled journal.
    assert(installer.writeManualSelectionIntent(maps[2].sessionId, maps[2].root, maps[2].manifestReceipt));
    assert(installer.setAutomaticMapSelection(true) && installer.discardManualSelectionIntent());
    assert(installer.reconcileManualSelectionIntent().code == "library_intent_none" && installer.automaticMapSelection());
  }
}

static void testHasPendingSelectionActivationUsesExistingDurableState() {
  const auto root = tempRoot();
  const auto maps = buildLibrary(root, 2);
  MapTransferInstaller installer(root);
  ActiveMapSelection active;
  assert(installer.readActiveMap(active).ok && !active.sessionId.empty());
  // Already committed map has no pending transaction, unsettled upload, or
  // manual selection intent.
  assert(!installer.hasPendingSelectionActivation(active));

  // Legacy inline selection with empty sessionId is never pending.
  ActiveMapSelection legacy;
  legacy.root = "/VECTMAP";
  assert(!installer.hasPendingSelectionActivation(legacy));

  // Matching activation transaction marks selection pending; unrelated does not.
  const std::string txPath = root + "/VECTMAP/.activation-transaction.json";
  writeFile(txPath,
            "{\"protocolVersion\":2,\"sessionId\":\"other-session\",\"root\":"
            "\"/VECTMAP/.maps/other-session\",\"phase\":\"ready\"}\n");
  assert(!installer.hasPendingSelectionActivation(active));
  writeFile(txPath,
            "{\"protocolVersion\":2,\"sessionId\":\"" + active.sessionId +
            "\",\"root\":\"" + active.root + "\",\"phase\":\"ready\"}\n");
  assert(installer.hasPendingSelectionActivation(active));
  assert(::unlink(txPath.c_str()) == 0);
  assert(!installer.hasPendingSelectionActivation(active));

  // Unsettled upload marker (.operation-ready without .activation-consumed)
  // marks selection pending; once consumed it is committed again.
  const std::string readyPath = root + active.root + "/.operation-ready";
  const std::string consumedPath =
      root + active.root + "/.activation-consumed";
  writeFile(readyPath, "{}\n");
  assert(installer.hasPendingSelectionActivation(active));
  writeFile(consumedPath, "{}\n");
  assert(!installer.hasPendingSelectionActivation(active));
  assert(::unlink(readyPath.c_str()) == 0);
  assert(::unlink(consumedPath.c_str()) == 0);

  // Matching manual selection intent marks selection pending; another session
  // does not.
  const auto &activeLib =
      maps[0].sessionId == active.sessionId ? maps[0] : maps[1];
  const auto &otherLib =
      maps[0].sessionId == active.sessionId ? maps[1] : maps[0];
  assert(activeLib.sessionId == active.sessionId &&
         otherLib.sessionId != active.sessionId);
  assert(installer.writeManualSelectionIntent(
      otherLib.sessionId, otherLib.root, otherLib.manifestReceipt));
  assert(!installer.hasPendingSelectionActivation(active));
  assert(installer.writeManualSelectionIntent(
      activeLib.sessionId, activeLib.root, activeLib.manifestReceipt));
  assert(installer.hasPendingSelectionActivation(active));
  assert(installer.discardManualSelectionIntent());
  assert(!installer.hasPendingSelectionActivation(active));
}

// Deterministic host fault seam for stat/rename/power-cut tests during recovery.
class StorageFaultInstaller : public MapTransferInstaller {
public:
  struct PowerCut {};

  explicit StorageFaultInstaller(const std::string &root)
      : MapTransferInstaller(root) {}

  mutable std::string failStatSuffix;
  mutable int failStatErrno = EIO;
  mutable int failStatSkip = 0;
  mutable int failStatRemaining = 0;
  mutable int statCallCount = 0;
  mutable int failStatAtCall = -1;

  mutable std::string failRenameToSuffix;
  mutable int failRenameErrno = EIO;
  mutable int failRenameRemaining = 0;

  mutable std::string cutOperation;
  mutable std::string cutPathSuffix;
  mutable bool cutAfter = false;
  mutable bool cutArmed = false;

  void armStatFault(std::string suffix, int count = 1, int err = EIO,
                    int skip = 0) const {
    failStatSuffix = std::move(suffix);
    failStatErrno = err;
    failStatSkip = skip;
    failStatRemaining = count;
    failStatAtCall = -1;
  }

  void armStatCallFault(int callIndex, int err = EIO) const {
    failStatRemaining = 0;
    failStatAtCall = callIndex;
    failStatErrno = err;
    statCallCount = 0;
  }

  void armRenameFault(std::string toSuffix, int count = 1,
                      int err = EIO) const {
    failRenameToSuffix = std::move(toSuffix);
    failRenameErrno = err;
    failRenameRemaining = count;
  }

  void armMutationPowerCut(std::string op, std::string suffix,
                           bool after) const {
    cutOperation = std::move(op);
    cutPathSuffix = std::move(suffix);
    cutAfter = after;
    cutArmed = true;
  }

protected:
  int statStoragePath(const char *path, struct stat *info) const override {
    const int idx = statCallCount++;
    if (failStatAtCall >= 0 && idx == failStatAtCall) {
      failStatAtCall = -1;
      errno = failStatErrno;
      return -1;
    }
    if (failStatRemaining > 0 && path != nullptr && endsWith(path, failStatSuffix)) {
      if (failStatSkip > 0) {
        --failStatSkip;
      } else {
        --failStatRemaining;
        errno = failStatErrno;
        return -1;
      }
    }
    return MapTransferInstaller::statStoragePath(path, info);
  }

  int renameStoragePath(const char *from, const char *to) const override {
    if (failRenameRemaining > 0 && to != nullptr &&
        endsWith(to, failRenameToSuffix)) {
      --failRenameRemaining;
      errno = failRenameErrno;
      return -1;
    }
    return MapTransferInstaller::renameStoragePath(from, to);
  }

  void storageMutationBoundary(const char *operation, const std::string &path,
                               bool after) const override {
    if (cutArmed && after == cutAfter && operation != nullptr &&
        cutOperation == operation && endsWith(path.c_str(), cutPathSuffix)) {
      cutArmed = false;
      throw PowerCut{};
    }
  }

private:
  static bool endsWith(const char *value, const std::string &suffix) {
    const size_t len = std::strlen(value);
    return !suffix.empty() && len >= suffix.size() &&
           std::memcmp(value + len - suffix.size(), suffix.data(),
                       suffix.size()) == 0;
  }
};

struct StreamFixture {
  std::string sessionId;
  std::string mapId;
  std::string root;
  std::string manifestReceipt;
  std::string signedManifestReceipt;
  std::string selectionJson;
};

static StreamFixture buildReadyStreamFixture(const std::string &storageRoot,
                                             const std::string &sessionId,
                                             const std::string &mapId,
                                             uint8_t variant = 1) {
  const std::string relRoot = "/VECTMAP/.maps/" + sessionId;
  const std::string absRoot = storageRoot + relRoot;
  assert(::system(("mkdir -p " + absRoot + "/+0000+0000").c_str()) == 0);
  const std::string payload = validFmb(variant);
  writeFile(absRoot + "/+0000+0000/0.fmb", payload);
  const std::string manifestText =
      "{\"schemaVersion\":1,\"mapId\":\"" + mapId +
      "\",\"files\":[{\"path\":\"VECTMAP/" + mapId +
      "/+0000+0000/0.fmb\",\"bytes\":" + std::to_string(payload.size()) +
      ",\"sha256\":\"" + sha(payload) + "\"}]}";
  const std::string manifestReceipt = sha(manifestText);
  const std::string signedReceipt = sha("signed:" + manifestReceipt);
  writeFile(absRoot + "/.manifest.json", manifestText);
  writeFile(absRoot + "/.verified.sha256", manifestReceipt);
  writeFile(absRoot + "/.ready",
            "{\"protocolVersion\":2,\"streamFormatVersion\":1,"
            "\"validationVersion\":1,\"sessionId\":\"" +
                sessionId + "\",\"mapId\":\"" + mapId +
                "\",\"manifestReceipt\":\"" + manifestReceipt +
                "\",\"signedManifestReceipt\":\"" + signedReceipt +
                "\",\"fileCount\":1,\"payloadBytes\":" +
                std::to_string(payload.size()) + "}\n");
  writeFile(absRoot + "/.activation-consumed",
            "{\"manifestReceipt\":\"" + manifestReceipt + "\",\"mapId\":\"" +
                mapId + "\",\"sessionId\":\"" + sessionId +
                "\",\"signedManifestReceipt\":\"" + signedReceipt +
                "\",\"operationID\":\"\"}\n");
  const std::string selectionJson =
      "{\"mapId\":\"" + mapId + "\",\"sessionId\":\"" + sessionId +
      "\",\"root\":\"" + relRoot + "\",\"manifestReceipt\":\"" +
      manifestReceipt + "\",\"signedManifestReceipt\":\"" + signedReceipt +
      "\"}\n";
  return {sessionId, mapId, relRoot, manifestReceipt, signedReceipt,
          selectionJson};
}

// A single lookup failure must never allow cleanup to erase a retained map.
static void testPruningKeepsUncertainLibraryMarkers() {
  for (const std::string marker : {".activation-consumed", ".library-retained", ".ready"}) {
    for (int skip : {0, 1}) {
      const auto root = tempRoot();
      const auto dir = root + "/VECTMAP/.maps/kept";
      assert(::system(("mkdir -p " + dir).c_str()) == 0);
      writeFile(dir + "/" + marker, "kept");
      const auto payload = validFmb();
      writeFile(dir + "/file.fmb", payload);
      StorageFaultInstaller fault(root);
      fault.armStatFault("/kept/" + marker, 1, EIO, skip);
      assert(fault.pruneObsoleteInstalledMaps(""));
      assert(readFile(dir + "/file.fmb") == payload);
      assert(readFile(dir + "/" + marker) == "kept");
    }
  }
}

// Resource pressure is not evidence that the file is damaged. It also
// interrupts any pending series of storage errors, even across installers.
static void testRecoveryUnderResourcePressure() {
  const auto root = tempRoot();
  buildLibrary(root, 3);
  const std::string pointer = "/VECTMAP/active-map.json";
  const auto original = readFile(root + pointer);
  for (int error : {EMFILE, ENFILE, ENOMEM, EAGAIN}) {
    for (int injected : {EIO, EIO, error, error, error, error, EIO, EIO}) {
      StorageFaultInstaller attempt(root);
      attempt.armStatFault(pointer, 1, injected);
      const auto result = attempt.recoverInterruptedActivation();
      assert(!result.ok && result.code == "active_read");
      assert(readFile(root + pointer) == original);
      assert(!exists(root + pointer + ".unreadable-0"));
    }
    MapTransferInstaller healthy(root);
    assert(healthy.recoverInterruptedActivation().ok);
    assert(readFile(root + pointer) == original);
  }
}

// FW-08: recover valid active-map.json.bak on active_missing and after an
// interrupted restore, while respecting authoritative independent anchors,
// intentional removal, stale/invalid backups, and pending manual intent.
static void testActiveSelectionBackupRecoveryAndAuthorityOrder() {
  namespace anchor = map_transfer::selection_anchor;

  // 1. Simulator fixtures: only a valid legacy active-map.json.bak pointing at
  // golden-gate-labels-t3 with intact map files and no independent anchor
  // (/VECTMAP, no-session/no-manifest versioned dir, and session+manifest dir).
  struct LegacyCase {
    std::string relRoot;
    bool withSessionAndManifest;
  };
  const std::string simMapId = "golden-gate-labels-t3";
  for (const auto &variant : std::vector<LegacyCase>{
           {"/VECTMAP", false},
           {"/VECTMAP/.maps/" + simMapId, false},
           {"/VECTMAP/.maps/" + simMapId, true}}) {
    const auto root = tempRoot();
    const std::string absRoot = root + variant.relRoot;
    assert(::system(("mkdir -p " + absRoot + "/+0000+0000").c_str()) == 0);
    const std::string payload = validFmb();
    writeFile(absRoot + "/+0000+0000/0.fmb", payload);
    if (variant.withSessionAndManifest) {
      const std::string manifestText =
          "{\"schemaVersion\":1,\"mapId\":\"" + simMapId +
          "\",\"files\":[{\"path\":\"VECTMAP/" + simMapId +
          "/+0000+0000/0.fmb\",\"bytes\":" + std::to_string(payload.size()) +
          ",\"sha256\":\"" + sha(payload) + "\"}]}";
      writeFile(absRoot + "/.manifest.json", manifestText);
    }
    const std::string backupJson =
        variant.withSessionAndManifest
            ? "{\"mapId\":\"" + simMapId + "\",\"sessionId\":\"" + simMapId +
                  "\",\"root\":\"" + variant.relRoot + "\"}\n"
            : "{\"mapId\":\"" + simMapId + "\",\"root\":\"" + variant.relRoot +
                  "\"}\n";
    const std::string activePath = root + "/VECTMAP/active-map.json";
    writeFile(activePath + ".bak", backupJson);
    assert(!exists(activePath));

    MapTransferInstaller installer(root);
    const auto recovered = installer.recoverInterruptedActivation();
    assert(recovered.ok && recovered.code == "recovered_rollback");
    ActiveMapSelection selected;
    assert(installer.readActiveMap(selected).ok);
    assert(selected.mapId == simMapId && selected.root == variant.relRoot);
    assert(selected.sessionId ==
           (variant.withSessionAndManifest ? simMapId : std::string()));
    assert(readFile(activePath) == backupJson);
    assert(!exists(activePath + ".bak") && !exists(activePath + ".tmp"));
    // Subsequent boot is an idempotent no-op.
    const auto nextBoot = installer.recoverInterruptedActivation();
    assert(nextBoot.ok && nextBoot.code == "ok");
  }

  // 2. Interrupted normal atomic write on a legacy SD card without anchors
  // (missing primary, valid .bak, torn .tmp).
  {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 2);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string saved = readFile(activePath);
    assert(::rename(activePath.c_str(), (activePath + ".bak").c_str()) == 0);
    writeFile(activePath + ".tmp", "{torn");
    MapTransferInstaller installer(root);
    const auto recovered = installer.recoverInterruptedActivation();
    assert(recovered.ok && recovered.code == "recovered_rollback");
    assert(readFile(activePath) == saved);
    assert(!exists(activePath + ".bak") && !exists(activePath + ".tmp"));
  }

  // 3. Interrupted restore after malformed primary: failed rename leaves only
  // .bak; pending manual Use survives reconciliation and next boot recovers.
  {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 3);
    MapTransferInstaller clean(root);
    assert(clean.setAutomaticMapSelection(true));
    assert(clean.writeManualSelectionIntent(maps[0].sessionId, maps[0].root,
                                            maps[0].manifestReceipt));
    assert(clean.selectInstalledMap(maps[0].sessionId, maps[0].manifestReceipt)
               .ok);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string expected = readFile(activePath);
    writeFile(activePath + ".bak", expected);
    writeFile(activePath, "{malformed\n");

    StorageFaultInstaller fault(root);
    fault.armRenameFault("/VECTMAP/active-map.json", 1, EIO);
    const auto firstBoot = fault.recoverInterruptedActivation();
    assert(!firstBoot.ok && firstBoot.code == "active_recovery");
    assert(!exists(activePath));
    assert(exists(activePath + ".bak") &&
           readFile(activePath + ".bak") == expected);
    assert(clean.manualSelectionIntentPending());
    // Pending manual Use must survive while .bak still awaits recovery.
    const auto pendingReconcile = clean.reconcileManualSelectionIntent();
    assert(!pendingReconcile.ok &&
           pendingReconcile.code == "library_policy_write");
    assert(clean.manualSelectionIntentPending());

    // Next normal boot recovers .bak on active_missing and pins manual Use.
    const auto secondBoot = clean.recoverInterruptedActivation();
    assert(secondBoot.ok && secondBoot.code == "recovered_rollback");
    assert(readFile(activePath) == expected);
    assert(!exists(activePath + ".bak") && !exists(activePath + ".tmp"));
    const auto settled = clean.reconcileManualSelectionIntent();
    assert(settled.ok && settled.code == "library_intent_manual");
    assert(!clean.automaticMapSelection() &&
           !clean.manualSelectionIntentPending());
  }

  // 4. Authoritative independent anchor reconciliation and conflict / newer /
  // foreign / unusable anchor controls on both active_missing and active_invalid.
  for (const bool invalidPrimary : {false, true}) {
    const std::string deviceA(32, 'a');
    const std::string deviceB(32, 'b');
    const auto setupPair = [&](std::string &root, StreamFixture &anchored,
                               StreamFixture &backupMap) {
      root = tempRoot();
      anchored = buildReadyStreamFixture(root, "stream-a", "map-a", 1);
      backupMap = buildReadyStreamFixture(root, "stream-b", "map-b", 2);
      const std::string activePath = root + "/VECTMAP/active-map.json";
      writeFile(activePath + ".bak", backupMap.selectionJson);
      if (invalidPrimary)
        writeFile(activePath, "{corrupt\n");
    };

    // 4a. Valid own anchor wins over valid .bak.
    {
      std::string root;
      StreamFixture mapA, mapB;
      setupPair(root, mapA, mapB);
      writeFile(root + "/VECTMAP/.selection-anchor-0",
                anchor::encode({1, deviceA, "", mapA.selectionJson}));
      MapTransferInstaller installer(root);
      installer.setOperationDeviceID(deviceA);
      const auto recovered = installer.recoverInterruptedActivation();
      assert(recovered.ok && recovered.code == "recovered_anchor");
      ActiveMapSelection selected;
      assert(installer.readActiveMap(selected).ok &&
             selected.sessionId == mapA.sessionId);
      assert(!exists(root + "/VECTMAP/active-map.json.bak"));
    }

    // 4b. Newer-schema anchor fails closed; .bak is not restored or deleted.
    {
      std::string root;
      StreamFixture mapA, mapB;
      setupPair(root, mapA, mapB);
      auto future = anchor::encode({1, deviceA, "", mapA.selectionJson});
      future[future.find("/1") + 1] = '2';
      writeFile(root + "/VECTMAP/.selection-anchor-0", future);
      MapTransferInstaller installer(root);
      installer.setOperationDeviceID(deviceA);
      const auto recovered = installer.recoverInterruptedActivation();
      assert(!recovered.ok && recovered.code == "selection_anchor_schema");
      assert(readFile(root + "/VECTMAP/active-map.json.bak") ==
             mapB.selectionJson);
      assert(readFile(root + "/VECTMAP/.selection-anchor-0") == future);
      if (!invalidPrimary)
        assert(!exists(root + "/VECTMAP/active-map.json"));
    }

    // 4c. Conflicting same-sequence anchors fail closed; .bak stays intact.
    {
      std::string root;
      StreamFixture mapA, mapB;
      setupPair(root, mapA, mapB);
      writeFile(root + "/VECTMAP/.selection-anchor-0",
                anchor::encode({2, deviceA, "", mapA.selectionJson}));
      writeFile(root + "/VECTMAP/.selection-anchor-1",
                anchor::encode({2, deviceA, "", mapB.selectionJson}));
      MapTransferInstaller installer(root);
      installer.setOperationDeviceID(deviceA);
      const auto recovered = installer.recoverInterruptedActivation();
      assert(!recovered.ok && recovered.code == "selection_anchor_conflict");
      assert(readFile(root + "/VECTMAP/active-map.json.bak") ==
             mapB.selectionJson);
    }

    // 4d. Newer foreign-device anchor fails closed; .bak stays intact.
    {
      std::string root;
      StreamFixture mapA, mapB;
      setupPair(root, mapA, mapB);
      writeFile(root + "/VECTMAP/.selection-anchor-0",
                anchor::encode({5, deviceB, "", mapA.selectionJson}));
      MapTransferInstaller installer(root);
      installer.setOperationDeviceID(deviceA);
      const auto recovered = installer.recoverInterruptedActivation();
      assert(!recovered.ok && recovered.code == "selection_anchor_device");
      assert(readFile(root + "/VECTMAP/active-map.json.bak") ==
             mapB.selectionJson);
    }

    // 4e. Unusable anchor (damaged payload) with .bak pointing at the SAME
    // damaged stream map must reject and clear the stale .bak.
    {
      std::string root;
      StreamFixture mapA, mapB;
      setupPair(root, mapA, mapB);
      writeFile(root + mapA.root + "/+0000+0000/0.fmb", "damaged");
      writeFile(root + "/VECTMAP/.selection-anchor-0",
                anchor::encode({1, deviceA, "", mapA.selectionJson}));
      writeFile(root + "/VECTMAP/active-map.json.bak", mapA.selectionJson);
      MapTransferInstaller installer(root);
      installer.setOperationDeviceID(deviceA);
      const auto recovered = installer.recoverInterruptedActivation();
      assert(recovered.ok);
      assert(recovered.code ==
             (invalidPrimary ? "recovered_rollback"
                             : "selection_anchor_unusable"));
      assert(!exists(root + "/VECTMAP/active-map.json"));
      assert(!exists(root + "/VECTMAP/active-map.json.bak"));
    }

    // 4f. Unusable anchor (damaged mapA) with .bak pointing at intact mapB
    // recovers intact mapB.
    {
      std::string root;
      StreamFixture mapA, mapB;
      setupPair(root, mapA, mapB);
      writeFile(root + mapA.root + "/+0000+0000/0.fmb", "damaged");
      writeFile(root + "/VECTMAP/.selection-anchor-0",
                anchor::encode({1, deviceA, "", mapA.selectionJson}));
      MapTransferInstaller installer(root);
      installer.setOperationDeviceID(deviceA);
      const auto recovered = installer.recoverInterruptedActivation();
      assert(recovered.ok && recovered.code == "recovered_rollback");
      ActiveMapSelection selected;
      assert(installer.readActiveMap(selected).ok &&
             selected.sessionId == mapB.sessionId);
      assert(!exists(root + "/VECTMAP/active-map.json.bak"));
    }
  }

  // 5. Intentional removal leaves no selection and next boot does not resurrect.
  {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 1);
    MapTransferInstaller installer(root);
    assert(installer.rollbackActiveMap(maps[0].sessionId).code ==
           "active_cleared");
    assert(!exists(root + "/VECTMAP/active-map.json") &&
           !exists(root + "/VECTMAP/active-map.json.bak"));
    const auto nextBoot = installer.recoverInterruptedActivation();
    assert(nextBoot.ok && nextBoot.code == "ok");
    ActiveMapSelection selected;
    assert(installer.readActiveMap(selected).code == "active_missing");
  }

  // 6. Stale, invalid, mismatched, and unready backups are rejected & cleared.
  for (const auto *mode :
       {"missing_root", "wrong_map_id", "wrong_receipt", "installing",
        "corrupt_json", "oversized"}) {
    const auto root = tempRoot();
    const auto activePath = root + "/VECTMAP/active-map.json";
    const auto backupPath = activePath + ".bak";
    const std::string kind = mode;
    if (kind == "missing_root") {
      assert(::system(("mkdir -p " + root + "/VECTMAP").c_str()) == 0);
      writeFile(backupPath,
                "{\"mapId\":\"gone\",\"sessionId\":\"gone\","
                "\"root\":\"/VECTMAP/.maps/gone\"}\n");
    } else if (kind == "wrong_map_id") {
      const auto maps = buildLibrary(root, 1);
      assert(::unlink(activePath.c_str()) == 0);
      writeFile(backupPath,
                "{\"mapId\":\"different-map\",\"sessionId\":\"" +
                    maps[0].sessionId + "\",\"root\":\"" + maps[0].root +
                    "\"}\n");
    } else if (kind == "wrong_receipt") {
      const auto stream = buildReadyStreamFixture(root, "stream-r", "map-r");
      writeFile(backupPath,
                "{\"mapId\":\"" + stream.mapId + "\",\"sessionId\":\"" +
                    stream.sessionId + "\",\"root\":\"" + stream.root +
                    "\",\"manifestReceipt\":\"" + std::string(64, '0') +
                    "\",\"signedManifestReceipt\":\"" +
                    stream.signedManifestReceipt + "\"}\n");
    } else if (kind == "installing") {
      const auto maps = buildLibrary(root, 1);
      const auto saved = readFile(activePath);
      assert(::unlink(activePath.c_str()) == 0);
      writeFile(root + maps[0].root + "/.installing", "1\n");
      writeFile(backupPath, saved);
    } else if (kind == "corrupt_json") {
      assert(::system(("mkdir -p " + root + "/VECTMAP").c_str()) == 0);
      writeFile(backupPath, "{not-json}\n");
    } else {
      assert(::system(("mkdir -p " + root + "/VECTMAP").c_str()) == 0);
      writeFile(backupPath, std::string(4097, 'x'));
    }
    MapTransferInstaller installer(root);
    const auto recovered = installer.recoverInterruptedActivation();
    assert(recovered.ok && recovered.code == "recovered_rollback");
    assert(!exists(activePath) && !exists(backupPath));
    ActiveMapSelection selected;
    assert(installer.readActiveMap(selected).code == "active_missing");
    assert(installer.recoverInterruptedActivation().code == "ok");
  }

  // 7. Interrupted deliberate selection removal must remove .bak/.tmp before
  // active-map.json so power loss right after primary unlink cannot revive a
  // rejected or stale map, and unconfirmed .bak removal abandons the clear.
  {
    // 7a. Duplicate valid .bak during rollbackActiveMap of the first map.
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 1);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string activeJson = readFile(activePath);
    writeFile(activePath + ".bak", activeJson);
    writeFile(activePath + ".tmp", "{stale");

    StorageFaultInstaller fault(root);
    fault.armStatFault("/VECTMAP/active-map.json.bak", 1, EIO);
    assert(fault.rollbackActiveMap(maps[0].sessionId).code ==
           "active_rollback_clear");
    assert(readFile(activePath) == activeJson);
    assert(exists(activePath + ".bak"));

    fault.armMutationPowerCut("unlink", "/VECTMAP/active-map.json", true);
    bool cut = false;
    try {
      (void)fault.rollbackActiveMap(maps[0].sessionId);
    } catch (const StorageFaultInstaller::PowerCut &) {
      cut = true;
    }
    assert(cut);
    assert(!exists(activePath) && !exists(activePath + ".bak") &&
           !exists(activePath + ".tmp"));

    MapTransferInstaller reboot(root);
    const auto boot = reboot.recoverInterruptedActivation();
    assert(boot.ok && boot.code == "ok");
    ActiveMapSelection selected;
    assert(reboot.readActiveMap(selected).code == "active_missing");
  }
  {
    // 7b. Stale valid .bak beside a healthy pointer whose selected root and
    // predecessor are both genuinely missing.
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 3);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string activeJson = readFile(activePath);
    const std::string staleBackup =
        "{\"mapId\":\"" + maps[0].mapId + "\",\"sessionId\":\"" +
        maps[0].sessionId + "\",\"root\":\"" + maps[0].root + "\"}\n";
    writeFile(activePath + ".bak", staleBackup);
    writeFile(activePath + ".tmp", "{stale");
    assert(::system(("rm -rf " + root + maps[2].root + " " + root +
                     maps[1].root)
                        .c_str()) == 0);

    StorageFaultInstaller fault(root);
    fault.armStatFault("/VECTMAP/active-map.json.bak", 1, EIO);
    assert(fault.recoverInterruptedActivation().code == "active_recovery");
    assert(readFile(activePath) == activeJson);
    assert(exists(activePath + ".bak"));

    fault.armMutationPowerCut("unlink", "/VECTMAP/active-map.json", true);
    bool cut = false;
    try {
      (void)fault.recoverInterruptedActivation();
    } catch (const StorageFaultInstaller::PowerCut &) {
      cut = true;
    }
    assert(cut);
    assert(!exists(activePath) && !exists(activePath + ".bak") &&
           !exists(activePath + ".tmp"));

    MapTransferInstaller reboot(root);
    const auto boot = reboot.recoverInterruptedActivation();
    assert(boot.ok && boot.code == "ok");
    ActiveMapSelection selected;
    assert(reboot.readActiveMap(selected).code == "active_missing");
  }
  {
    // 7c. Deliberate no-selection clear in damaged legacy transaction recovery
    // also clears stale .bak before active-map.json.
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 2);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string staleBackup =
        "{\"mapId\":\"" + maps[0].mapId + "\",\"sessionId\":\"" +
        maps[0].sessionId + "\",\"root\":\"" + maps[0].root + "\"}\n";
    writeFile(activePath,
              "{\"mapId\":\"" + maps[1].mapId + "\",\"sessionId\":\"" +
                  maps[1].sessionId + "\",\"root\":\"" + maps[1].root +
                  "\"}\n");
    writeFile(activePath + ".bak", staleBackup);
    writeFile(root + maps[1].root + "/.verified.sha256", std::string(64, '0'));
    writeFile(root + "/VECTMAP/.activation-transaction.json", "{not-json}\n");

    StorageFaultInstaller fault(root);
    fault.armMutationPowerCut("unlink", "/VECTMAP/active-map.json", true);
    bool cut = false;
    try {
      (void)fault.recoverInterruptedActivation();
    } catch (const StorageFaultInstaller::PowerCut &) {
      cut = true;
    }
    assert(cut);
    assert(!exists(activePath) && !exists(activePath + ".bak") &&
           !exists(activePath + ".tmp"));

    MapTransferInstaller reboot(root);
    const auto boot = reboot.recoverInterruptedActivation();
    assert(boot.ok && boot.code == "recovered_rollback");
    ActiveMapSelection selected;
    assert(reboot.readActiveMap(selected).code == "active_missing");
  }
}

// FW-08: pruning must defer while active-map.json is missing and its backup is
// not confirmed absent, so a library refresh between failed/pending backup
// recovery and retry cannot delete a markerless legacy selected map.
static void testPruningDefersWhileActiveBackupAwaitsRecovery() {
  const std::string mapId = "golden-gate-labels-t3";
  const std::string relRoot = "/VECTMAP/.maps/" + mapId;
  const std::string backupJson =
      "{\"mapId\":\"" + mapId + "\",\"root\":\"" + relRoot + "\"}\n";
  const std::string payload = validFmb();

  const auto createMarkerlessLegacyFixture = [&](const std::string &root,
                                                 bool withBackup) {
    const std::string mapDir = root + relRoot;
    assert(::system(("mkdir -p " + mapDir + "/-209+069").c_str()) == 0);
    writeFile(mapDir + "/-209+069/15_7.fmb", payload);
    if (withBackup)
      writeFile(root + "/VECTMAP/active-map.json.bak", backupJson);
  };

  // 1. Interrupted restore (one-off root stat EIO or rename promotion EIO)
  // leaves only .bak; an intervening library refresh prune must defer without
  // deleting the markerless map or selecting anything, and clean retry recovers.
  for (const bool renameFailure : {false, true}) {
    const auto root = tempRoot();
    createMarkerlessLegacyFixture(root, true);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string payloadPath = root + relRoot + "/-209+069/15_7.fmb";

    StorageFaultInstaller fault(root);
    if (renameFailure) {
      fault.armRenameFault("/VECTMAP/active-map.json", 1, EIO);
    } else {
      fault.armStatFault(relRoot, 1, EIO);
    }
    const auto failed = fault.recoverInterruptedActivation();
    assert(!failed.ok &&
           failed.code == (renameFailure ? "active_recovery" : "active_read"));
    assert(!exists(activePath) && readFile(activePath + ".bak") == backupJson);

    MapTransferInstaller clean(root);
    assert(clean.reconcileManualSelectionIntent().ok);
    (void)clean.automaticMapSelection();
    assert(!clean.pruneObsoleteInstalledMaps(""));
    assert(exists(root + relRoot) && readFile(payloadPath) == payload);
    assert(!exists(activePath) && readFile(activePath + ".bak") == backupJson);

    const auto retried = clean.recoverInterruptedActivation();
    assert(retried.ok && retried.code == "recovered_rollback");
    ActiveMapSelection selected;
    assert(clean.readActiveMap(selected).ok);
    assert(selected.mapId == mapId && selected.root == relRoot &&
           selected.sessionId.empty());
    assert(readFile(activePath) == backupJson);
    assert(!exists(activePath + ".bak") && !exists(activePath + ".tmp"));
    assert(readFile(payloadPath) == payload);
    assert(clean.pruneObsoleteInstalledMaps(""));
    assert(exists(root + relRoot) && readFile(payloadPath) == payload);
  }

  // 2. Transient EIO probing active-map.json.bak while primary is missing also
  // defers pruning instead of deleting a markerless directory.
  for (const bool backupPresent : {true, false}) {
    const auto root = tempRoot();
    createMarkerlessLegacyFixture(root, backupPresent);
    const std::string payloadPath = root + relRoot + "/-209+069/15_7.fmb";

    StorageFaultInstaller fault(root);
    fault.armStatFault("/VECTMAP/active-map.json.bak", 1, EIO);
    assert(!fault.pruneObsoleteInstalledMaps(""));
    assert(exists(root + relRoot) && readFile(payloadPath) == payload);
    assert(!exists(root + "/VECTMAP/active-map.json"));
    assert(exists(root + "/VECTMAP/active-map.json.bak") == backupPresent);
  }

  // 3. Control: when both active-map.json and active-map.json.bak are genuinely
  // absent (ENOENT), abandoned markerless directories are still pruned.
  {
    const auto root = tempRoot();
    createMarkerlessLegacyFixture(root, false);
    assert(!exists(root + "/VECTMAP/active-map.json") &&
           !exists(root + "/VECTMAP/active-map.json.bak"));

    MapTransferInstaller clean(root);
    assert(clean.pruneObsoleteInstalledMaps(""));
    assert(!exists(root + relRoot));
  }
}

// FW-09: propagate transient I/O errors separately from confirmed
// missing/invalid across root, predecessor, backup, anchor, journal, and
// pending manual selection recovery paths.
static void testActiveSelectionRecoveryPropagatesTransientIoErrors() {
  namespace anchor = map_transfer::selection_anchor;

  // 1. town-0 selected manually with predecessor town-2: a single EIO at
  // stat(town-0 root) must NOT roll back to town-2, must preserve selection
  // and pending manual intent, and next clean boot selects town-0 & pins manual.
  {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 3);
    MapTransferInstaller clean(root);
    assert(clean.setAutomaticMapSelection(true));
    assert(clean.writeManualSelectionIntent(maps[0].sessionId, maps[0].root,
                                            maps[0].manifestReceipt));
    assert(clean.selectInstalledMap(maps[0].sessionId, maps[0].manifestReceipt)
               .ok);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string beforeActive = readFile(activePath);
    ActiveMapSelection before;
    assert(clean.readActiveMap(before).ok && before.sessionId == "town-0" &&
           before.previousSessionId == "town-2");

    StorageFaultInstaller fault(root);
    fault.armStatFault("/VECTMAP/.maps/town-0", 1, EIO);
    const auto failed = fault.recoverInterruptedActivation();
    assert(!failed.ok && failed.code == "active_read");
    assert(readFile(activePath) == beforeActive);
    assert(clean.manualSelectionIntentPending());

    // Next normal boot selects town-0 and pins manual policy.
    const auto retried = clean.recoverInterruptedActivation();
    assert(retried.ok && retried.code == "ok");
    ActiveMapSelection after;
    assert(clean.readActiveMap(after).ok && after.sessionId == "town-0" &&
           after.previousSessionId == "town-2");
    assert(clean.reconcileManualSelectionIntent().code ==
           "library_intent_manual");
    assert(!clean.automaticMapSelection() &&
           !clean.manualSelectionIntentPending());
  }

  // 2. Confirmed-missing control: when town-0 is genuinely absent (ENOENT),
  // recovery rolls back to town-2; when stat(town-2) hits EIO, selection is
  // preserved until clean retry rolls back to town-2.
  {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 3);
    MapTransferInstaller clean(root);
    assert(clean.setAutomaticMapSelection(true));
    assert(clean.writeManualSelectionIntent(maps[0].sessionId, maps[0].root,
                                            maps[0].manifestReceipt));
    assert(clean.selectInstalledMap(maps[0].sessionId, maps[0].manifestReceipt)
               .ok);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string beforeActive = readFile(activePath);
    assert(::system(("rm -rf " + root + "/VECTMAP/.maps/town-0").c_str()) == 0);

    // EIO on predecessor town-2 must NOT clear active-map.json.
    StorageFaultInstaller fault(root);
    fault.armStatFault("/VECTMAP/.maps/town-2", 1, EIO);
    const auto ioErr = fault.recoverInterruptedActivation();
    assert(!ioErr.ok && ioErr.code == "active_read");
    assert(readFile(activePath) == beforeActive);

    // Clean retry sees town-0 confirmed missing and rolls back to town-2.
    const auto rolledBack = clean.recoverInterruptedActivation();
    assert(rolledBack.ok && rolledBack.code == "recovered_rollback");
    ActiveMapSelection after;
    assert(clean.readActiveMap(after).ok && after.sessionId == "town-2");
    assert(clean.reconcileManualSelectionIntent().code ==
           "library_intent_discarded");
    assert(clean.automaticMapSelection() &&
           !clean.manualSelectionIntentPending());
  }

  // 3. Corrupt primary + valid backup + single EIO on backup root/marker/manifest
  // must preserve primary, backup, and pending manual intent, then clean retry
  // restores town-0 and pins manual policy.
  for (const auto *faultSuffix :
       {"/VECTMAP/.maps/town-0", "/VECTMAP/.maps/town-0/.installing",
        "/VECTMAP/.maps/town-0/.manifest.json"}) {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 3);
    MapTransferInstaller clean(root);
    assert(clean.setAutomaticMapSelection(true));
    assert(clean.writeManualSelectionIntent(maps[0].sessionId, maps[0].root,
                                            maps[0].manifestReceipt));
    assert(clean.selectInstalledMap(maps[0].sessionId, maps[0].manifestReceipt)
               .ok);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string expected = readFile(activePath);
    writeFile(activePath + ".bak", expected);
    writeFile(activePath, "{corrupt\n");

    StorageFaultInstaller fault(root);
    fault.armStatFault(faultSuffix, 1, EIO);
    const auto failed = fault.recoverInterruptedActivation();
    assert(!failed.ok && failed.code == "active_read");
    assert(readFile(activePath) == "{corrupt\n");
    assert(readFile(activePath + ".bak") == expected);
    assert(clean.manualSelectionIntentPending());
    assert(!clean.reconcileManualSelectionIntent().ok);
    assert(clean.manualSelectionIntentPending());

    const auto recovered = clean.recoverInterruptedActivation();
    assert(recovered.ok && recovered.code == "recovered_rollback");
    assert(readFile(activePath) == expected);
    assert(!exists(activePath + ".bak"));
    assert(clean.reconcileManualSelectionIntent().code ==
           "library_intent_manual");
    assert(!clean.automaticMapSelection() &&
           !clean.manualSelectionIntentPending());
  }

  // 4. Stream & anchor recovery EIO propagation: transient EIO on the anchor
  // file, root dir, .ready, .manifest.json, .verified.sha256, or payload file
  // must fail with selection_anchor_read, preserve anchor and .bak, and clean
  // retry restores the anchored map.
  for (const auto *faultSuffix :
       {"/VECTMAP/.selection-anchor-0", "/VECTMAP/.maps/stream-a",
        "/VECTMAP/.maps/stream-a/.ready",
        "/VECTMAP/.maps/stream-a/.manifest.json",
        "/VECTMAP/.maps/stream-a/.verified.sha256",
        "/VECTMAP/.maps/stream-a/+0000+0000/0.fmb"}) {
    const auto root = tempRoot();
    const std::string device(32, 'a');
    const auto mapA = buildReadyStreamFixture(root, "stream-a", "map-a", 1);
    const auto mapB = buildReadyStreamFixture(root, "stream-b", "map-b", 2);
    const auto anchorBytes = anchor::encode({1, device, "", mapA.selectionJson});
    writeFile(root + "/VECTMAP/.selection-anchor-0", anchorBytes);
    writeFile(root + "/VECTMAP/active-map.json.bak", mapB.selectionJson);

    StorageFaultInstaller fault(root);
    fault.setOperationDeviceID(device);
    fault.armStatFault(faultSuffix, 1, EIO);
    const auto failed = fault.recoverInterruptedActivation();
    assert(!failed.ok && failed.code == "selection_anchor_read");
    assert(!exists(root + "/VECTMAP/active-map.json"));
    assert(readFile(root + "/VECTMAP/.selection-anchor-0") == anchorBytes);
    assert(readFile(root + "/VECTMAP/active-map.json.bak") ==
           mapB.selectionJson);

    MapTransferInstaller clean(root);
    clean.setOperationDeviceID(device);
    const auto recovered = clean.recoverInterruptedActivation();
    assert(recovered.ok && recovered.code == "recovered_anchor");
    ActiveMapSelection selected;
    assert(clean.readActiveMap(selected).ok &&
           selected.sessionId == mapA.sessionId);
  }

  // 5. EIO on activation journal stat fails closed instead of skipping journal
  // recovery; EIO on manual intent cleanup and backup stat preserves intent.
  {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 3);
    const std::string txPath = root + "/VECTMAP/.activation-transaction.json";
    writeFile(txPath,
              "{\"sessionId\":\"session-new\",\"mapId\":\"map-new\","
              "\"root\":\"/VECTMAP/.maps/session-new\","
              "\"previousMapId\":\"town-map-2\","
              "\"previousSessionId\":\"town-2\","
              "\"previousRoot\":\"/VECTMAP/.maps/town-2\","
              "\"phase\":\"publishing\"}\n");
    StorageFaultInstaller fault(root);
    fault.armStatFault("/VECTMAP/.activation-transaction.json", 1, EIO);
    const auto txIo = fault.recoverInterruptedActivation();
    assert(!txIo.ok && txIo.code == "transaction_recovery");
    assert(exists(txPath));

    MapTransferInstaller clean(root);
    assert(clean.recoverInterruptedActivation().code == "recovered_rollback");
    assert(!exists(txPath));

    // Corrupt (non-oversized) manual intent falls back to valid .bak, and EIO
    // on .bak or on cleanup preserves pending intent until retry succeeds.
    assert(clean.setAutomaticMapSelection(true));
    assert(clean.writeManualSelectionIntent(maps[0].sessionId, maps[0].root,
                                            maps[0].manifestReceipt));
    assert(clean.selectInstalledMap(maps[0].sessionId, maps[0].manifestReceipt)
               .ok);
    const std::string intentPath =
        root + "/VECTMAP/.library-selection-intent.json";
    const std::string validIntent = readFile(intentPath);
    writeFile(intentPath + ".bak", validIntent);
    writeFile(intentPath, "{torn");

    fault.armStatFault("/VECTMAP/.library-selection-intent.json.bak", 1, EIO);
    assert(fault.reconcileManualSelectionIntent().code ==
           "library_policy_write");
    assert(clean.manualSelectionIntentPending());

    // Fail the stat inside removeTree during discardManualSelectionIntent()
    // (after the initial readBoundedText of primary succeeds).
    fault.armStatFault("/VECTMAP/.library-selection-intent.json", 1, EIO, 1);
    assert(fault.reconcileManualSelectionIntent().code ==
           "library_intent_cleanup");
    assert(clean.manualSelectionIntentPending());
    assert(!clean.automaticMapSelection());

    assert(clean.reconcileManualSelectionIntent().code ==
           "library_intent_manual");
    assert(!clean.manualSelectionIntentPending() &&
           !clean.automaticMapSelection());
  }

  // 6. EIO on stat(active-map.json.bak) when primary is missing preserves
  // pending manual intent instead of discarding it.
  {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 2);
    MapTransferInstaller clean(root);
    assert(clean.setAutomaticMapSelection(true));
    assert(clean.writeManualSelectionIntent(maps[0].sessionId, maps[0].root,
                                            maps[0].manifestReceipt));
    assert(clean.selectInstalledMap(maps[0].sessionId, maps[0].manifestReceipt)
               .ok);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string saved = readFile(activePath);
    assert(::unlink(activePath.c_str()) == 0);
    writeFile(activePath + ".bak", saved);

    StorageFaultInstaller fault(root);
    fault.armStatFault("/VECTMAP/active-map.json.bak", 1, EIO);
    assert(fault.reconcileManualSelectionIntent().code ==
           "library_policy_write");
    assert(clean.manualSelectionIntentPending());

    assert(clean.recoverInterruptedActivation().code == "recovered_rollback");
    assert(clean.reconcileManualSelectionIntent().code ==
           "library_intent_manual");
    assert(!clean.automaticMapSelection() &&
           !clean.manualSelectionIntentPending());
  }

  // 7. Legacy transaction replay (valid and damaged journal): single EIO on
  // selected root, manifest, receipt, payload, or any stat call must preserve
  // pointer, transaction, and installed map; healthy retry settles on
  // session-commit while genuine corruption still rolls back to session-old.
  for (const bool damagedJournal : {false, true}) {
    const auto prepare = [&](const std::string &root) {
      prepareInterruptedSelectedVersion(root, validFmb());
      if (damagedJournal) {
        writeFile(root + "/VECTMAP/.activation-transaction.json",
                  "{not-json}\n");
      }
    };

    for (const auto *faultSuffix :
         {"/VECTMAP/.maps/session-commit",
          "/VECTMAP/.maps/session-commit/.installing",
          "/VECTMAP/.maps/session-commit/.manifest.json",
          "/VECTMAP/.maps/session-commit/.verified.sha256",
          "/VECTMAP/.maps/session-commit/+0032+0008/new.fmb"}) {
      const auto root = tempRoot();
      prepare(root);
      const std::string activePath = root + "/VECTMAP/active-map.json";
      const std::string txPath = root + "/VECTMAP/.activation-transaction.json";
      const std::string payloadPath =
          root + "/VECTMAP/.maps/session-commit/+0032+0008/new.fmb";
      const std::string beforeActive = readFile(activePath);
      const std::string beforeTx = readFile(txPath);

      StorageFaultInstaller fault(root);
      fault.armStatFault(faultSuffix, 1, EIO);
      const auto failed = fault.recoverInterruptedActivation();
      assert(!failed.ok && failed.code == "active_read");
      assert(readFile(activePath) == beforeActive);
      assert(readFile(txPath) == beforeTx);
      assert(readFile(payloadPath) == validFmb());

      MapTransferInstaller clean(root);
      const auto retried = clean.recoverInterruptedActivation();
      assert(retried.ok && retried.code == "recovered_commit");
      ActiveMapSelection selected;
      assert(clean.readActiveMap(selected).ok &&
             selected.sessionId == "session-commit" &&
             selected.mapId == "map-new");
      assert(!exists(txPath));
      assert(readFile(payloadPath) == validFmb());
    }

    // Sweep every single statStoragePath call once: zero cases lose
    // session-commit or fall back to session-old.
    int totalStats = 0;
    {
      const auto root = tempRoot();
      prepare(root);
      StorageFaultInstaller probe(root);
      const auto clean = probe.recoverInterruptedActivation();
      assert(clean.ok && clean.code == "recovered_commit");
      totalStats = probe.statCallCount;
      assert(totalStats > 0);
    }
    for (int call = 0; call < totalStats; ++call) {
      const auto root = tempRoot();
      prepare(root);
      const std::string activePath = root + "/VECTMAP/active-map.json";
      const std::string txPath = root + "/VECTMAP/.activation-transaction.json";
      const std::string payloadPath =
          root + "/VECTMAP/.maps/session-commit/+0032+0008/new.fmb";
      const std::string beforeActive = readFile(activePath);
      const std::string beforeTx = readFile(txPath);

      StorageFaultInstaller fault(root);
      fault.armStatCallFault(call, EIO);
      const auto step = fault.recoverInterruptedActivation();
      assert(readFile(payloadPath) == validFmb());
      assert(readFile(activePath) == beforeActive);
      if (!step.ok) {
        assert(readFile(txPath) == beforeTx);
        MapTransferInstaller retry(root);
        const auto settled = retry.recoverInterruptedActivation();
        assert(settled.ok && settled.code == "recovered_commit");
      } else {
        assert(step.code == "recovered_commit");
      }
      MapTransferInstaller verify(root);
      ActiveMapSelection selected;
      assert(verify.readActiveMap(selected).ok &&
             selected.sessionId == "session-commit");
      assert(!exists(txPath));
      assert(readFile(payloadPath) == validFmb());
    }

    // Uppercase legacy SHA-256 hex in manifest still commits cleanly.
    {
      const auto root = tempRoot();
      MapTransferInstaller installer(root);
      const std::string vectmap = root + "/VECTMAP";
      const std::string oldRoot = vectmap + "/.maps/session-old";
      const std::string stagedDir =
          vectmap + "/.staging/session-commit/VECTMAP/map-new/+0032+0008";
      assert(::system(("mkdir -p " + oldRoot + " " + stagedDir).c_str()) == 0);
      writeFile(oldRoot + "/old.fmb", "old");
      writeFile(vectmap + "/active-map.json",
                "{\"mapId\":\"map-old\",\"sessionId\":\"session-old\","
                "\"root\":\"/VECTMAP/.maps/session-old\"}\n");
      const std::string block = validFmb();
      std::string upperHash = sha(block);
      std::transform(upperHash.begin(), upperHash.end(), upperHash.begin(),
                     ::toupper);
      writeFile(stagedDir + "/new.fmb", block);
      writeFile(vectmap + "/.staging/session-commit/manifest.json",
                "{\"schemaVersion\":1,\"mapId\":\"map-new\",\"files\":[{"
                "\"path\":\"VECTMAP/map-new/+0032+0008/new.fmb\",\"bytes\":" +
                    std::to_string(block.size()) + ",\"sha256\":\"" +
                    upperHash + "\"}]}\n");
      MapManifest staged;
      assert(installer.validateStagedMap("session-commit", staged).ok);
      assert(installer.activateStagedMap("session-commit", staged).ok);
      writeFile(vectmap + "/.activation-transaction.json",
                damagedJournal
                    ? "{not-json}\n"
                    : "{\"sessionId\":\"session-commit\",\"mapId\":\"map-new\","
                      "\"root\":\"/VECTMAP/.maps/session-commit\","
                      "\"previousMapId\":\"map-old\","
                      "\"previousSessionId\":\"session-old\","
                      "\"previousRoot\":\"/VECTMAP/.maps/session-old\","
                      "\"phase\":\"ready\"}\n");
      const auto recovered = installer.recoverInterruptedActivation();
      assert(recovered.ok && recovered.code == "recovered_commit");
      ActiveMapSelection selected;
      assert(installer.readActiveMap(selected).ok &&
             selected.sessionId == "session-commit");
    }

    // Genuine receipt corruption still rolls back to session-old.
    {
      const auto root = tempRoot();
      prepare(root);
      writeFile(root + "/VECTMAP/.maps/session-commit/.verified.sha256",
                std::string(64, '0'));
      MapTransferInstaller clean(root);
      const auto rolled = clean.recoverInterruptedActivation();
      assert(rolled.ok && rolled.code == "recovered_rollback");
      ActiveMapSelection selected;
      assert(clean.readActiveMap(selected).ok &&
             selected.sessionId == "session-old");
      assert(!exists(root + "/VECTMAP/.maps/session-commit"));
    }

    // Genuine payload corruption (same-size digest mismatch) still rolls back.
    {
      const auto root = tempRoot();
      prepare(root);
      std::string bad = validFmb();
      bad[0] ^= 0xFF;
      writeFile(root + "/VECTMAP/.maps/session-commit/+0032+0008/new.fmb", bad);
      MapTransferInstaller clean(root);
      const auto rolled = clean.recoverInterruptedActivation();
      assert(rolled.ok && rolled.code == "recovered_rollback");
      ActiveMapSelection selected;
      assert(clean.readActiveMap(selected).ok &&
             selected.sessionId == "session-old");
      assert(!exists(root + "/VECTMAP/.maps/session-commit"));
    }
  }
}

static std::string selectionWithPrevious(const StreamFixture &current,
                                         const StreamFixture &previous) {
  return std::string("{\"mapId\":\"") + current.mapId + "\",\"sessionId\":\"" +
         current.sessionId + "\",\"root\":\"" + current.root +
         "\",\"previousMapId\":\"" + previous.mapId +
         "\",\"previousSessionId\":\"" + previous.sessionId +
         "\",\"previousRoot\":\"" + previous.root +
         "\",\"previousManifestReceipt\":\"" + previous.manifestReceipt +
         "\",\"previousSignedManifestReceipt\":\"" +
         previous.signedManifestReceipt + "\",\"manifestReceipt\":\"" +
         current.manifestReceipt + "\",\"signedManifestReceipt\":\"" +
         current.signedManifestReceipt + "\"}\n";
}

static void testIndependentAnchorRetries() {
  namespace anchor = map_transfer::selection_anchor;
  const std::string device(32, 'a');
  for (int slot : {0, 1}) {
    const auto root = tempRoot();
    const auto damaged = buildReadyStreamFixture(root, "bad", "damaged", 1);
    const auto denied = buildReadyStreamFixture(root, "denied", "unreadable", 2);
    const auto backup = buildReadyStreamFixture(root, "good", "healthy", 3);
    const auto pointer = root + "/VECTMAP/active-map.json";
    const auto prefix = root + "/VECTMAP/.selection-anchor-";
    writeFile(pointer, "{torn");
    writeFile(pointer + ".bak", backup.selectionJson);
    writeFile(prefix + std::to_string(slot),
              anchor::encode({2, device, "", selectionWithPrevious(damaged, denied)}));
    writeFile(prefix + std::to_string(slot ^ 1),
              anchor::encode({1, device, "", denied.selectionJson}));
    writeFile(root + damaged.root + "/+0000+0000/0.fmb", validFmb(4));
    for (int attempt = 1; attempt <= 3; ++attempt) {
      StorageFaultInstaller boot(root);
      boot.setOperationDeviceID(device);
      boot.armStatFault(denied.root + "/+0000+0000/0.fmb", 10);
      const auto recovery = boot.recoverInterruptedActivation();
      if (attempt < 3) {
        assert(recovery.code == "selection_anchor_read");
        assert(readFile(pointer) == "{torn");
      } else {
        assert(recovery.ok && readFile(pointer) == backup.selectionJson);
        assert(boot.selectInstalledMap(backup.sessionId, backup.manifestReceipt).ok);
      }
    }
  }
}

static void testUnavailablePredecessorRecovery() {
  for (const std::string state : {"missing", "corrupt", "damaged", "unreadable", "transient"}) {
    const auto root = tempRoot();
    const auto a = buildReadyStreamFixture(root, "current", "map-a", 1);
    const auto b = buildReadyStreamFixture(root, "previous", "map-b", 2);
    const auto pointer = root + "/VECTMAP/active-map.json";
    const auto original = selectionWithPrevious(a, b);
    writeFile(pointer, original);
    const auto previous = root + b.root;
    if (state == "missing")
      assert(::rename(previous.c_str(), (previous + "-missing").c_str()) == 0);
    if (state == "corrupt")
      writeFile(previous + "/.manifest.json", "{bad");
    if (state == "damaged")
      writeFile(previous + "/+0000+0000/0.fmb", validFmb(4));
    assert(::chmod((root + a.root + "/.manifest.json").c_str(), 0) == 0);
    const int limit = state == "unreadable" ? 5 : state == "transient" ? 4 : 3;
    for (int attempt = 1; attempt <= limit; ++attempt) {
      StorageFaultInstaller boot(root);
      if (state == "unreadable" || (state == "transient" && attempt == 3))
        boot.armStatFault(b.root, 10);
      const auto recovery = boot.recoverInterruptedActivation();
      if (attempt < limit) {
        assert(!recovery.ok && readFile(pointer) == original);
      } else if (state == "transient") {
        ActiveMapSelection restored;
        assert(recovery.ok && boot.readActiveMap(restored).ok && restored.root == b.root);
      } else {
        assert(recovery.ok && !exists(pointer));
        assert(readFile(pointer + ".unreadable-0") == original);
        assert(boot.recoverInterruptedActivation().ok);
        assert(boot.pruneObsoleteInstalledMaps(""));
        assert(exists(root + a.root + "/+0000+0000/0.fmb"));
      }
    }
  }
}

// A missing or damaged selected map must not wait forever for a previous map
// that cannot be read. The previous map gets its own three attempts.
static void testUnreadablePredecessorOfDamagedSelection() {
  for (const std::string journal : {"none", "stream", "legacy", "malformed"}) {
    for (bool missing : {false, true}) {
      for (bool transient : {false, true}) {
        const auto root = tempRoot();
        const auto pointer = root + "/VECTMAP/active-map.json";
        const auto journalPath = root + "/VECTMAP/.activation-transaction.json";
        std::string current, previous, payload;
        if (journal == "legacy") {
          prepareInterruptedSelectedVersion(root, validFmb());
          current = "/VECTMAP/.maps/session-commit";
          previous = "/VECTMAP/.maps/session-old";
          payload = root + current + "/+0032+0008/new.fmb";
        } else {
          const auto a = buildReadyStreamFixture(root, "current", "map-a", 1);
          const auto b = buildReadyStreamFixture(root, "previous", "map-b", 2);
          current = a.root;
          previous = b.root;
          payload = root + a.root + "/+0000+0000/0.fmb";
          writeFile(pointer, selectionWithPrevious(a, b));
          if (journal == "stream")
            writeFile(journalPath,
                      "{\"protocolVersion\":2,\"sessionId\":\"" + a.sessionId +
                          "\",\"mapId\":\"" + a.mapId + "\",\"root\":\"" + a.root +
                          "\",\"manifestReceipt\":\"" + a.manifestReceipt +
                          "\",\"signedManifestReceipt\":\"" + a.signedManifestReceipt +
                          "\",\"previousMapId\":\"" + b.mapId +
                          "\",\"previousSessionId\":\"" + b.sessionId +
                          "\",\"previousRoot\":\"" + b.root +
                          "\",\"previousManifestReceipt\":\"" + b.manifestReceipt +
                          "\",\"previousSignedManifestReceipt\":\"" +
                          b.signedManifestReceipt + "\",\"phase\":\"ready\"}\n");
          if (journal == "malformed")
            writeFile(journalPath, "{torn");
        }
        const auto original = readFile(pointer);
        const auto evidence = journal == "none" ? pointer : journalPath;
        const auto before = readFile(evidence);
        if (missing)
          assert(::rename((root + current).c_str(),
                          (root + current + "-missing").c_str()) == 0);
        else if (journal == "none")
          writeFile(root + current + "/.manifest.json", "{bad");
        else
          writeFile(payload, "damaged");
        for (int attempt = 1; attempt <= 3; ++attempt) {
          StorageFaultInstaller boot(root);
          if (!transient || attempt < 3)
            boot.armStatFault(previous, 10);
          const auto recovery = boot.recoverInterruptedActivation();
          if (attempt < 3) {
            assert(recovery.code == "active_read");
            assert(readFile(pointer) == original);
          } else {
            assert(recovery.ok);
          }
        }
        MapTransferInstaller boot(root);
        ActiveMapSelection selected;
        const auto active = boot.readActiveMap(selected);
        if (transient)
          assert(active.ok && selected.root == previous);
        else {
          assert(active.code == "active_missing");
          assert(readFile(evidence + ".unreadable-0") == before);
        }
        assert(exists(root + previous) && !exists(journalPath));
        assert(boot.recoverInterruptedActivation().ok);
      }
    }
  }
}

static void testReadyStreamUnreadablePointer() {
  for (bool operation : {false, true}) {
    for (bool previous : {false, true}) {
      const auto root = tempRoot();
      const auto a = buildReadyStreamFixture(root, "current", "map-a", 1);
      const auto b = buildReadyStreamFixture(root, "previous", "map-b", 2);
      const auto pointer = root + "/VECTMAP/active-map.json";
      const auto journal = root + "/VECTMAP/.activation-transaction.json";
      const auto selection = previous ? selectionWithPrevious(a, b) : a.selectionJson;
      const std::string op = operation ? "\"operationID\":\"" + std::string(32, 'f') + "\"," : "";
      const auto transaction = "{\"protocolVersion\":2,\"phase\":\"ready\"," + op +
                               selection.substr(1);
      writeFile(pointer, selection);
      writeFile(journal, transaction);
      assert(::unlink((root + a.root + "/.activation-consumed").c_str()) == 0);
      for (int attempt = 1; attempt <= 3; ++attempt) {
        StorageFaultInstaller boot(root);
        boot.setOperationDeviceID(std::string(32, 'a'));
        boot.armStatFault("/active-map.json", 1);
        const auto result = boot.recoverInterruptedActivation();
        if (operation || attempt < 3) {
          assert(!result.ok && result.code == "active_read");
          assert(readFile(journal) == transaction && readFile(pointer) == selection);
          assert(!exists(pointer + ".unreadable-0"));
        } else {
          assert(result.ok && !exists(journal));
          assert(readFile(pointer + ".unreadable-0") == selection);
          ActiveMapSelection restored;
          assert(boot.readActiveMap(restored).ok);
          assert(restored.sessionId == (previous ? b.sessionId : a.sessionId));
          assert(boot.recoverInterruptedActivation().ok);
        }
      }
    }
  }
}

static void testBrokenStreamWithUnreadablePredecessor() {
  for (bool operation : {false, true}) {
    const auto root = tempRoot();
    const auto a = buildReadyStreamFixture(root, "current", "map-a", 1);
    const auto b = buildReadyStreamFixture(root, "previous", "map-b", 2);
    const auto pointer = root + "/VECTMAP/active-map.json";
    const auto journal = root + "/VECTMAP/.activation-transaction.json";
    const auto selection = selectionWithPrevious(a, b);
    const std::string op = operation ? "\"operationID\":\"" + std::string(32, 'f') + "\"," : "";
    const auto transaction = "{\"protocolVersion\":2,\"phase\":\"ready\"," + op +
                             selection.substr(1);
    writeFile(pointer, selection);
    writeFile(journal, transaction);
    assert(::unlink((root + a.root + "/.activation-consumed").c_str()) == 0);
    writeFile(root + a.root + "/+0000+0000/0.fmb", "broken");
    for (int attempt = 1; attempt <= (operation ? 5 : 3); ++attempt) {
      StorageFaultInstaller boot(root);
      boot.setOperationDeviceID(std::string(32, 'a'));
      boot.armStatFault(b.root, 10);
      const auto result = boot.recoverInterruptedActivation();
      if (operation || attempt < 3) {
        assert(!result.ok && result.code == "active_read");
        assert(readFile(journal) == transaction && readFile(pointer) == selection);
      } else {
        assert(result.ok && !exists(journal) && !exists(pointer));
        assert(readFile(journal + ".unreadable-0") == transaction);
        assert(readFile(root + "/VECTMAP/.unreadable-maps/current-0/+0000+0000/0.fmb") ==
               "broken");
      }
    }
  }
}

static void testBackupAndAnchorRetriesAfterRecovery() {
  namespace anchor = map_transfer::selection_anchor;
  for (bool useAnchor : {false, true}) {
    const auto root = tempRoot();
    const std::string device(32, 'a');
    const auto a = buildReadyStreamFixture(root, "first", "map-a", 1);
    const auto b = buildReadyStreamFixture(root, "second", "map-b", 2);
    const auto pointer = root + "/VECTMAP/active-map.json";
    const auto backup = useAnchor ? b.selectionJson : a.selectionJson;
    if (useAnchor)
      writeFile(root + "/VECTMAP/.selection-anchor-0",
                anchor::encode({1, device, "", a.selectionJson}));
    for (int incident = 0; incident < 2; ++incident) {
      writeFile(pointer, "{invalid");
      writeFile(pointer + ".bak", backup);
      for (int attempt = 1; attempt <= 3; ++attempt) {
        StorageFaultInstaller boot(root);
        boot.setOperationDeviceID(device);
        boot.armStatFault(a.root, 10);
        const auto result = boot.recoverInterruptedActivation();
        if (attempt < 3) {
          assert(!result.ok && result.code == (useAnchor ? "selection_anchor_read" : "active_read"));
          assert(readFile(pointer) == "{invalid" && readFile(pointer + ".bak") == backup);
        } else {
          assert(result.ok && result.code == "recovered_rollback");
        }
      }
    }
  }
}

static void testNewRecoveryIncidentGetsFreshRetries() {
  for (bool journal : {false, true}) {
    const auto root = tempRoot();
    const auto a = buildReadyStreamFixture(root, "current", "map-a", 1);
    for (int incident = 0; incident < 2; ++incident) {
      if (journal)
        prepareInterruptedSelectedVersion(root, validFmb());
      else
        assert(MapTransferInstaller(root).selectInstalledMap(a.sessionId, a.manifestReceipt).ok);
      for (int attempt = 1; attempt <= 3; ++attempt) {
        StorageFaultInstaller boot(root);
        boot.armStatFault(journal ? "/new.fmb" : a.root, 10);
        const auto result = boot.recoverInterruptedActivation();
        if (attempt < 3)
          assert(!result.ok && result.code == "active_read");
        else
          assert(result.ok && result.code == "recovered_rollback");
      }
    }
  }
}

static void testInterruptedInstallWithoutUsablePredecessor() {
  for (bool malformed : {false, true}) {
    const auto root = tempRoot();
    prepareInterruptedSelectedVersion(root, validFmb());
    const auto dir = root + "/VECTMAP";
    const auto journal = dir + "/.activation-transaction.json";
    const auto previous = dir + "/.maps/session-old";
    assert(::rename(previous.c_str(), (previous + "-missing").c_str()) == 0);
    if (malformed)
      writeFile(journal, "{torn");
    const auto original = readFile(journal);
    for (int attempt = 1; attempt <= 3; ++attempt) {
      StorageFaultInstaller boot(root);
      boot.armStatFault("/new.fmb", 10);
      assert(boot.recoverInterruptedActivation().ok == (attempt == 3));
    }
    assert(!exists(journal) && !exists(dir + "/active-map.json"));
    assert(readFile(journal + ".unreadable-0") == original);
    assert(exists(dir + "/.maps/session-commit/+0032+0008/new.fmb"));
    assert(MapTransferInstaller(root).recoverInterruptedActivation().ok);
  }
}

static void testLowDmaReadFailuresAndQuarantineCapacity() {
  class LowMemoryInstaller : public StorageFaultInstaller {
  public:
    using StorageFaultInstaller::StorageFaultInstaller;
    bool recoveryMemoryAvailable() const override { return false; }
  };
  for (bool journal : {false, true}) {
    const auto root = tempRoot();
    if (journal)
      prepareInterruptedSelectedVersion(root, validFmb());
    else
      buildLibrary(root, 3);
    const auto pointer = root + "/VECTMAP/active-map.json";
    const auto original = readFile(pointer);
    for (int i = 0; i < 6; ++i) {
      LowMemoryInstaller boot(root);
      boot.armStatFault(journal ? "/new.fmb" : "/active-map.json", 10);
      assert(boot.recoverInterruptedActivation().code == "active_read");
      assert(readFile(pointer) == original && !exists(pointer + ".unreadable-0"));
      if (journal)
        assert(exists(root + "/VECTMAP/.activation-transaction.json"));
    }
    assert(MapTransferInstaller(root).recoverInterruptedActivation().ok);
  }

  const auto root = tempRoot();
  buildLibrary(root, 3);
  const auto pointer = root + "/VECTMAP/active-map.json";
  const auto original = readFile(pointer);
  for (int incident = 0; incident < 6; ++incident) {
    writeFile(pointer, original + std::string(incident, ' '));
    for (int attempt = 1; attempt <= 3; ++attempt) {
      StorageFaultInstaller boot(root);
      boot.armStatFault("/active-map.json", 10);
      assert(boot.recoverInterruptedActivation().ok == (attempt == 3));
    }
    assert(!exists(pointer));
    for (int saved = 0; saved <= incident; ++saved)
      assert(readFile(pointer + ".unreadable-" + std::to_string(saved)) ==
             original + std::string(saved, ' '));
  }
}

// Persistent read failures across fresh installer instances must keep one-shot
// and two-shot transient errors fail-closed (no mutations), then recover safely
// on the third consecutive identical error while preserving unreadable evidence,
// hard anchor/operation safety gates, and unverified roots.
static void testPersistentReadFailuresRecoverSafelyWithoutTrappingUser() {
  namespace anchor = map_transfer::selection_anchor;
  const auto denyRead = [](const std::string &path) {
    assert(::chmod(path.c_str(), 0000) == 0);
    assert(::open(path.c_str(), O_RDONLY) == -1 && errno == EACCES);
  };
  const auto restoreRead = [](const std::string &path) {
    assert(::chmod(path.c_str(), 0600) == 0);
  };

  // Mode 1a: unreadable active-map.json — transient control across 2 failed
  // attempts recovers original selection when access returns, and resets count.
  {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 3);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string original = readFile(activePath);
    denyRead(activePath);

    for (int attempt = 1; attempt <= 2; ++attempt) {
      MapTransferInstaller boot(root);
      const auto rec = boot.recoverInterruptedActivation();
      assert(!rec.ok && rec.code == "active_read");
      assert(exists(activePath));
      assert(!exists(activePath + ".unreadable-0"));
    }

    restoreRead(activePath);
    {
      MapTransferInstaller boot(root);
      const auto rec = boot.recoverInterruptedActivation();
      assert(rec.ok && rec.code == "ok");
      ActiveMapSelection selected;
      assert(boot.readActiveMap(selected).ok &&
             selected.sessionId == maps[2].sessionId);
      assert(readFile(activePath) == original);
    }

    // A later single read failure starts fresh at attempt 1 (still fail-closed).
    denyRead(activePath);
    {
      MapTransferInstaller boot(root);
      const auto rec = boot.recoverInterruptedActivation();
      assert(!rec.ok && rec.code == "active_read");
      assert(exists(activePath) && !exists(activePath + ".unreadable-0"));
    }
    restoreRead(activePath);
  }

  // Mode 1b: permanently unreadable active-map.json without anchor/.bak —
  // attempts 1-2 fail closed with zero mutations; attempt 3 quarantines exact
  // unreadable evidence, allows Use/Remove/uploads, and does not prune
  // unverified markerless roots.
  {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 3);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string original = readFile(activePath);
    const std::string markerlessDir = root + "/VECTMAP/.maps/markerless-legacy";
    assert(::system(("mkdir -p " + markerlessDir + "/+0000+0000").c_str()) == 0);
    writeFile(markerlessDir + "/+0000+0000/0.fmb", validFmb());
    denyRead(activePath);

    for (int attempt = 1; attempt <= 2; ++attempt) {
      MapTransferInstaller boot(root);
      const auto rec = boot.recoverInterruptedActivation();
      assert(!rec.ok && rec.code == "active_read");
      assert(exists(activePath) && !exists(activePath + ".unreadable-0"));
    }

    {
      MapTransferInstaller boot(root);
      const auto rec = boot.recoverInterruptedActivation();
      assert(rec.ok && rec.code == "recovered_rollback");
      assert(!exists(activePath));
      assert(exists(activePath + ".unreadable-0"));
      restoreRead(activePath + ".unreadable-0");
      assert(readFile(activePath + ".unreadable-0") == original);

      // Pruning succeeds for replacement uploads without deleting unverified roots.
      assert(boot.pruneObsoleteInstalledMaps(""));
      assert(exists(markerlessDir + "/+0000+0000/0.fmb"));

      // Rider can now select and remove installed maps.
      assert(boot.selectInstalledMap(maps[0].sessionId, maps[0].manifestReceipt)
                 .ok);
      ActiveMapSelection selected;
      assert(boot.readActiveMap(selected).ok &&
             selected.sessionId == maps[0].sessionId);
      assert(boot.removeInstalledMap(maps[1].sessionId, maps[1].manifestReceipt)
                 .ok);
    }
  }

  // Mode 1c: permanently unreadable active-map.json WITH a verified anchor
  // restores the anchor on attempt 3 while preserving unreadable evidence;
  // a newer-schema or foreign-device anchor still fails closed without moving
  // active-map.json.
  {
    const auto root = tempRoot();
    const std::string device(32, 'a');
    const auto mapA = buildReadyStreamFixture(root, "stream-a", "map-a", 1);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    writeFile(activePath, mapA.selectionJson);
    writeFile(root + "/VECTMAP/.selection-anchor-0",
              anchor::encode({1, device, "", mapA.selectionJson}));
    denyRead(activePath);

    for (int attempt = 1; attempt <= 2; ++attempt) {
      MapTransferInstaller boot(root);
      boot.setOperationDeviceID(device);
      assert(boot.recoverInterruptedActivation().code == "active_read");
      assert(exists(activePath) && !exists(activePath + ".unreadable-0"));
    }
    {
      MapTransferInstaller boot(root);
      boot.setOperationDeviceID(device);
      const auto rec = boot.recoverInterruptedActivation();
      assert(rec.ok && rec.code == "recovered_anchor");
      assert(exists(activePath + ".unreadable-0"));
      ActiveMapSelection selected;
      assert(boot.readActiveMap(selected).ok &&
             selected.sessionId == mapA.sessionId);
      restoreRead(activePath + ".unreadable-0");
      assert(readFile(activePath + ".unreadable-0") == mapA.selectionJson);
    }
  }
  for (const bool foreign : {false, true}) {
    const auto root = tempRoot();
    const std::string deviceA(32, 'a');
    const std::string deviceB(32, 'b');
    const auto mapA = buildReadyStreamFixture(root, "stream-a", "map-a", 1);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    writeFile(activePath, mapA.selectionJson);
    auto encoded =
        anchor::encode({5, foreign ? deviceB : deviceA, "", mapA.selectionJson});
    if (!foreign)
      encoded[encoded.find("/1") + 1] = '2';
    writeFile(root + "/VECTMAP/.selection-anchor-0", encoded);
    denyRead(activePath);

    for (int attempt = 1; attempt <= 4; ++attempt) {
      MapTransferInstaller boot(root);
      boot.setOperationDeviceID(deviceA);
      const auto rec = boot.recoverInterruptedActivation();
      assert(!rec.ok);
      assert(rec.code ==
             (attempt < 3 ? "active_read"
                          : (foreign ? "selection_anchor_device"
                                     : "selection_anchor_schema")));
      assert(exists(activePath) && !exists(activePath + ".unreadable-0"));
    }
    restoreRead(activePath);
  }

  // Mode 2a: corrupt primary, anchor target has unreadable file, healthy .bak —
  // transient recovery restores anchor; sustained failure reaches healthy .bak
  // while keeping anchor and unreadable map intact.
  for (const bool transient : {true, false}) {
    const auto root = tempRoot();
    const std::string device(32, 'a');
    const auto first = buildReadyStreamFixture(root, "first", "map-first", 1);
    const auto second = buildReadyStreamFixture(root, "second", "map-second", 2);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string anchorPath = root + "/VECTMAP/.selection-anchor-0";
    const std::string anchorBytes =
        anchor::encode({1, device, "", first.selectionJson});
    writeFile(anchorPath, anchorBytes);
    writeFile(activePath + ".bak", second.selectionJson);
    writeFile(activePath, "{invalid");
    const std::string badFile = root + first.root + "/+0000+0000/0.fmb";
    denyRead(badFile);

    for (int attempt = 1; attempt <= 2; ++attempt) {
      MapTransferInstaller boot(root);
      boot.setOperationDeviceID(device);
      const auto rec = boot.recoverInterruptedActivation();
      assert(!rec.ok && rec.code == "selection_anchor_read");
      assert(readFile(activePath + ".bak") == second.selectionJson);
      assert(readFile(activePath) == "{invalid");
      assert(readFile(anchorPath) == anchorBytes);
    }

    if (transient) {
      restoreRead(badFile);
      MapTransferInstaller boot(root);
      boot.setOperationDeviceID(device);
      const auto rec = boot.recoverInterruptedActivation();
      assert(rec.ok && rec.code == "recovered_anchor");
      ActiveMapSelection selected;
      assert(boot.readActiveMap(selected).ok &&
             selected.sessionId == first.sessionId);
    } else {
      MapTransferInstaller boot(root);
      boot.setOperationDeviceID(device);
      const auto rec = boot.recoverInterruptedActivation();
      assert(rec.ok && rec.code == "recovered_rollback");
      ActiveMapSelection selected;
      assert(boot.readActiveMap(selected).ok &&
             selected.sessionId == second.sessionId);
      assert(!exists(activePath + ".bak"));
      // Unreadable anchor and map files remain preserved.
      assert(readFile(anchorPath) == anchorBytes);
      assert(exists(badFile));
      restoreRead(badFile);
    }
  }

  // Mode 2b: corrupt primary, newest anchor slot target permanently unreadable,
  // older alternate anchor slot healthy — attempt 3 recovers alternate anchor.
  {
    const auto root = tempRoot();
    const std::string device(32, 'a');
    const auto first = buildReadyStreamFixture(root, "first", "map-first", 1);
    const auto second = buildReadyStreamFixture(root, "second", "map-second", 2);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    writeFile(root + "/VECTMAP/.selection-anchor-0",
              anchor::encode({2, device, "", first.selectionJson}));
    writeFile(root + "/VECTMAP/.selection-anchor-1",
              anchor::encode({1, device, "", second.selectionJson}));
    writeFile(activePath, "{invalid");
    const std::string badFile = root + first.root + "/+0000+0000/0.fmb";
    denyRead(badFile);

    for (int attempt = 1; attempt <= 2; ++attempt) {
      MapTransferInstaller boot(root);
      boot.setOperationDeviceID(device);
      assert(boot.recoverInterruptedActivation().code == "selection_anchor_read");
    }
    {
      MapTransferInstaller boot(root);
      boot.setOperationDeviceID(device);
      const auto rec = boot.recoverInterruptedActivation();
      assert(rec.ok && rec.code == "recovered_anchor");
      ActiveMapSelection selected;
      assert(boot.readActiveMap(selected).ok &&
             selected.sessionId == second.sessionId);
      assert(exists(badFile));
      restoreRead(badFile);
    }
  }

  // Mode 2c: worst case — only map installed is anchored and permanently
  // unreadable; attempt 3 unblocks recovery/uploads and explicit Remove works.
  {
    const auto root = tempRoot();
    const std::string device(32, 'a');
    const auto only = buildReadyStreamFixture(root, "only", "map-only", 1);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    writeFile(root + "/VECTMAP/.selection-anchor-0",
              anchor::encode({1, device, "", only.selectionJson}));
    writeFile(activePath, "{invalid");
    const std::string badFile = root + only.root + "/+0000+0000/0.fmb";
    denyRead(badFile);

    for (int attempt = 1; attempt <= 2; ++attempt) {
      MapTransferInstaller boot(root);
      boot.setOperationDeviceID(device);
      assert(boot.recoverInterruptedActivation().code == "selection_anchor_read");
    }
    {
      MapTransferInstaller boot(root);
      boot.setOperationDeviceID(device);
      const auto rec = boot.recoverInterruptedActivation();
      assert(rec.ok && rec.code == "recovered_rollback");
      assert(!exists(activePath));
    }
    // Subsequent recovery (e.g. HTTP upload gate) stays unblocked (no 503).
    {
      MapTransferInstaller upload(root);
      upload.setOperationDeviceID(device);
      const auto rec = upload.recoverInterruptedActivation();
      assert(rec.ok && rec.code == "selection_anchor_unusable");
      // Explicit rider Remove is no longer trapped in library_in_use.
      assert(upload.removeInstalledMap(only.sessionId, only.manifestReceipt).ok);
      assert(!exists(root + only.root));
    }
  }

  // Mode 3a: interrupted legacy activation (valid and damaged journal) with
  // unreadable new payload and valid old selection — attempts 1-2 fail closed,
  // transient restore commits new map, persistent failure rolls back to old
  // selection while preserving journal and unreadable new map evidence.
  for (const bool damagedJournal : {false, true}) {
    for (const bool transient : {true, false}) {
      const auto root = tempRoot();
      prepareInterruptedSelectedVersion(root, validFmb());
      const std::string txPath = root + "/VECTMAP/.activation-transaction.json";
      if (damagedJournal)
        writeFile(txPath, "{not-json}\n");
      const std::string txBytes = readFile(txPath);
      const std::string badPayload =
          root + "/VECTMAP/.maps/session-commit/+0032+0008/new.fmb";
      denyRead(badPayload);

      for (int attempt = 1; attempt <= 2; ++attempt) {
        MapTransferInstaller boot(root);
        const auto rec = boot.recoverInterruptedActivation();
        assert(!rec.ok && rec.code == "active_read");
        assert(exists(txPath));
      }

      if (transient) {
        restoreRead(badPayload);
        MapTransferInstaller boot(root);
        const auto rec = boot.recoverInterruptedActivation();
        assert(rec.ok && rec.code == "recovered_commit");
        ActiveMapSelection selected;
        assert(boot.readActiveMap(selected).ok &&
               selected.sessionId == "session-commit");
        assert(!exists(txPath));
      } else {
        MapTransferInstaller boot(root);
        const auto rec = boot.recoverInterruptedActivation();
        assert(rec.ok && rec.code == "recovered_rollback");
        assert(!exists(txPath));
        assert(readFile(txPath + ".unreadable-0") == txBytes);
        ActiveMapSelection selected;
        assert(boot.readActiveMap(selected).ok &&
               selected.sessionId == "session-old");
        // Unreadable new map evidence is preserved (not deleted).
        assert(exists(badPayload));
        // Device is no longer trapped in library_busy or 503.
        assert(!boot.hasInterruptedActivation());
        assert(boot.recoverInterruptedActivation().ok);
        restoreRead(badPayload);
        assert(readFile(badPayload) == validFmb());
      }
    }
  }

  // Mode 3b: interrupted non-operation stream v2 activation with unreadable
  // new payload rolls back to valid old selection on attempt 3 and quarantines
  // both journal and unreadable stream root without deleting evidence.
  for (bool full : {false, true}) {
    const auto root = tempRoot();
    const auto oldMap = buildReadyStreamFixture(root, "stream-old", "map-old", 1);
    const auto newMap = buildReadyStreamFixture(root, "stream-new", "map-new", 2);
    assert(::unlink((root + newMap.root + "/.activation-consumed").c_str()) == 0);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    writeFile(activePath, oldMap.selectionJson);
    const std::string txPath = root + "/VECTMAP/.activation-transaction.json";
    const std::string txJson =
        "{\"protocolVersion\":2,\"sessionId\":\"" + newMap.sessionId +
        "\",\"mapId\":\"" + newMap.mapId + "\",\"root\":\"" + newMap.root +
        "\",\"manifestReceipt\":\"" + newMap.manifestReceipt +
        "\",\"signedManifestReceipt\":\"" + newMap.signedManifestReceipt +
        "\",\"previousMapId\":\"" + oldMap.mapId + "\",\"previousSessionId\":\"" +
        oldMap.sessionId + "\",\"previousRoot\":\"" + oldMap.root +
        "\",\"previousManifestReceipt\":\"" + oldMap.manifestReceipt +
        "\",\"previousSignedManifestReceipt\":\"" + oldMap.signedManifestReceipt +
        "\",\"phase\":\"ready\"}\n";
    const auto prefix = root + "/VECTMAP/.unreadable-maps/" + newMap.sessionId + "-";
    if (full) {
      writeFile(activePath, selectionWithPrevious(newMap, oldMap));
      writeFile(root + oldMap.root + "/.manifest.json", "{corrupt");
      for (int i = 0; i < 4; ++i) {
        const auto dir = prefix + std::to_string(i);
        assert(::system(("mkdir -p " + dir).c_str()) == 0);
        writeFile(dir + "/prior", "retained");
        writeFile(txPath + ".unreadable-" + std::to_string(i), "prior");
      }
    }
    writeFile(txPath, txJson);
    const std::string badPayload = root + newMap.root + "/+0000+0000/0.fmb";
    denyRead(badPayload);

    for (int attempt = 1; attempt <= 2; ++attempt) {
      MapTransferInstaller boot(root);
      assert(boot.recoverInterruptedActivation().code == "active_read");
      assert(exists(txPath) && exists(badPayload));
    }
    {
      MapTransferInstaller boot(root);
      const auto rec = boot.recoverInterruptedActivation();
      assert(rec.ok && rec.code == "recovered_rollback");
      assert(!exists(txPath));
      assert(readFile(txPath + ".unreadable-" + (full ? sha(txJson) : "0")) == txJson);
      ActiveMapSelection selected;
      if (full) {
        assert(!exists(activePath));
        for (int i = 0; i < 4; ++i) {
          assert(readFile(prefix + std::to_string(i) + "/prior") == "retained");
          assert(readFile(txPath + ".unreadable-" + std::to_string(i)) == "prior");
        }
      } else {
        assert(boot.readActiveMap(selected).ok && selected.sessionId == oldMap.sessionId);
      }
      assert(!exists(root + newMap.root));
      const std::string quarantined =
          prefix + (full ? "4" : "0") + "/+0000+0000/0.fmb";
      assert(exists(quarantined));
      restoreRead(quarantined);
      assert(readFile(quarantined) == validFmb(2));
      assert(boot.recoverInterruptedActivation().ok);
    }
  }

  // Mode 3c: operation-backed stream v2 journal (unresolved operationID) never
  // silently rolls back or deletes operation history even across repeated errors.
  {
    const auto root = tempRoot();
    const std::string device(32, 'a');
    const std::string opId(32, 'f');
    const auto oldMap = buildReadyStreamFixture(root, "stream-old", "map-old", 1);
    const auto newMap = buildReadyStreamFixture(root, "stream-new", "map-new", 2);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    writeFile(activePath, oldMap.selectionJson);
    const std::string txPath = root + "/VECTMAP/.activation-transaction.json";
    const std::string txJson =
        "{\"protocolVersion\":2,\"operationID\":\"" + opId +
        "\",\"sessionId\":\"" + newMap.sessionId + "\",\"mapId\":\"" +
        newMap.mapId + "\",\"root\":\"" + newMap.root +
        "\",\"manifestReceipt\":\"" + newMap.manifestReceipt +
        "\",\"signedManifestReceipt\":\"" + newMap.signedManifestReceipt +
        "\",\"previousMapId\":\"" + oldMap.mapId + "\",\"previousSessionId\":\"" +
        oldMap.sessionId + "\",\"previousRoot\":\"" + oldMap.root +
        "\",\"previousManifestReceipt\":\"" + oldMap.manifestReceipt +
        "\",\"previousSignedManifestReceipt\":\"" + oldMap.signedManifestReceipt +
        "\",\"phase\":\"ready\"}\n";
    writeFile(txPath, txJson);
    const std::string badPayload = root + newMap.root + "/+0000+0000/0.fmb";
    denyRead(badPayload);

    for (int attempt = 1; attempt <= 4; ++attempt) {
      MapTransferInstaller boot(root);
      boot.setOperationDeviceID(device);
      const auto rec = boot.recoverInterruptedActivation();
      assert(!rec.ok);
      assert(exists(txPath));
    }
    restoreRead(badPayload);
  }
}

// Recent fully verified .bak with proven direct lineage from the newest own
// anchor (e.g. two quick switches while contents checks are pending) must win
// over reverting to the older anchor, while unlinked, older, damaged, or
// tampered backups still yield to trustworthy anchor precedence.
static void testRecentVerifiedBackupPriorityOverOlderAnchor() {
  namespace anchor = map_transfer::selection_anchor;
  const std::string device(32, 'a');
  const std::string foreignDevice(32, 'b');

  // 1. Two quick switches with contents checks pending, then corrupt primary
  // (and interrupted-write missing primary): .bak names mapA with lineage from
  // newest anchor mapOld -> mapA wins instead of reverting to mapOld.
  for (const bool invalidPrimary : {true, false}) {
    const auto root = tempRoot();
    const auto mapPrev = buildReadyStreamFixture(root, "map-prev", "id-prev", 1);
    const auto mapOld = buildReadyStreamFixture(root, "map-old", "id-old", 2);
    const auto mapA = buildReadyStreamFixture(root, "map-a", "id-a", 3);
    const auto mapB = buildReadyStreamFixture(root, "map-b", "id-b", 4);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    writeFile(activePath, selectionWithPrevious(mapOld, mapPrev));
    writeFile(root + "/VECTMAP/.selection-anchor-0",
              anchor::encode({1, device, "", mapPrev.selectionJson}));
    writeFile(root + "/VECTMAP/.selection-anchor-1",
              anchor::encode({2, device, "", mapPrev.selectionJson}));

    MapTransferInstaller installer(root);
    installer.setOperationDeviceID(device);
    // Quick switch 1: mapOld (settled) -> mapA (contents check now pending).
    // mapOld is written to anchor slot 0 (seq=3); both slots are now occupied.
    assert(installer.selectInstalledMap(mapA.sessionId, mapA.manifestReceipt).ok);
    assert(installer.contentsState(mapA.root) ==
           map_transfer::root_state::ContentsState::Pending);
    const std::string mapASelection = readFile(activePath);

    // Quick switch 2: mapA (still pending) -> mapB, with damaged/interrupted
    // pointer write. Because mapA is pending and both anchor slots are full,
    // anchors still name mapOld while .bak holds mapA<mapOld.
    assert(installer.selectInstalledMap(mapB.sessionId, mapB.manifestReceipt).ok);
    anchor::Record slot0, slot1;
    assert(anchor::decode(readFile(root + "/VECTMAP/.selection-anchor-0"), slot0) ==
           anchor::Decode::Valid);
    assert(anchor::decode(readFile(root + "/VECTMAP/.selection-anchor-1"), slot1) ==
           anchor::Decode::Valid);
    const auto &newest = slot0.sequence > slot1.sequence ? slot0 : slot1;
    assert(newest.selection.find("\"sessionId\":\"map-old\"") != std::string::npos);

    writeFile(activePath + ".bak", mapASelection);
    if (invalidPrimary)
      writeFile(activePath, "{corrupt\n");
    else
      assert(::unlink(activePath.c_str()) == 0);

    MapTransferInstaller reboot(root);
    reboot.setOperationDeviceID(device);
    const auto rec = reboot.recoverInterruptedActivation();
    assert(rec.ok && rec.code == "recovered_rollback");
    ActiveMapSelection selected;
    assert(reboot.readActiveMap(selected).ok &&
           selected.sessionId == mapA.sessionId &&
           selected.previousSessionId == mapOld.sessionId);
    assert(!exists(activePath + ".bak"));
  }

  // O -> A -> B -> C. Neither pending predecessor may displace O.
  // Only an intact backup bound to this board and generation can supersede it.
  for (const std::string mode : {"valid", "damaged", "tampered", "stale"}) {
    const auto root = tempRoot();
    const auto old = buildReadyStreamFixture(root, "original", "old", 1);
    const auto a = buildReadyStreamFixture(root, "first", "a", 2);
    const auto b = buildReadyStreamFixture(root, "second", "b", 3);
    const auto c = buildReadyStreamFixture(root, "third", "c", 4);
    const auto pointer = root + "/VECTMAP/active-map.json";
    const auto slot = root + "/VECTMAP/.selection-anchor-";
    writeFile(pointer, old.selectionJson);
    for (int index : {0, 1})
      writeFile(slot + std::to_string(index),
                anchor::encode({uint64_t(index + 1), device, "", old.selectionJson}));
    MapTransferInstaller writer(root);
    writer.setOperationDeviceID(device);
    assert(writer.selectInstalledMap(a.sessionId, a.manifestReceipt).ok);
    assert(writer.selectInstalledMap(b.sessionId, b.manifestReceipt).ok);
    auto backup = readFile(pointer);
    assert(writer.selectInstalledMap(c.sessionId, c.manifestReceipt).ok);
    const auto stamp = backup.find("anchorStamp");
    assert(stamp != std::string::npos);
    if (mode == "tampered")
      backup.at(stamp + 14) = 'z';
    if (mode == "stale")
      writeFile(slot + "0", anchor::encode({10, device, "", old.selectionJson}));
    if (mode == "damaged")
      writeFile(root + b.root + "/+0000+0000/0.fmb", validFmb(5));
    writeFile(pointer + ".bak", backup);
    writeFile(pointer, "{torn");
    MapTransferInstaller boot(root);
    boot.setOperationDeviceID(device);
    assert(boot.recoverInterruptedActivation().ok);
    ActiveMapSelection selected;
    assert(boot.readActiveMap(selected).ok);
    assert(selected.root == (mode == "valid" ? b.root : old.root));
  }

  // 2. Rapid two-map ping-pong (mapOld -> mapA -> mapOld with corrupt write):
  // mapA<mapOld in .bak still proves lineage from newest anchor mapOld<mapA.
  {
    const auto root = tempRoot();
    const auto mapOld = buildReadyStreamFixture(root, "map-old", "id-old", 1);
    const auto mapA = buildReadyStreamFixture(root, "map-a", "id-a", 2);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    writeFile(root + "/VECTMAP/.selection-anchor-0",
              anchor::encode({3, device, "", selectionWithPrevious(mapOld, mapA)}));
    writeFile(activePath + ".bak", selectionWithPrevious(mapA, mapOld));
    writeFile(activePath, "{corrupt\n");

    MapTransferInstaller reboot(root);
    reboot.setOperationDeviceID(device);
    const auto rec = reboot.recoverInterruptedActivation();
    assert(rec.ok && rec.code == "recovered_rollback");
    ActiveMapSelection selected;
    assert(reboot.readActiveMap(selected).ok &&
           selected.sessionId == mapA.sessionId);
  }

  // 3. Trustworthy anchor precedence MUST still win when .bak cannot prove
  // recency/authority or fails full identity/payload verification.
  for (const auto *mode :
       {"unlinked", "older_than_anchor", "wrong_lineage_receipt",
        "damaged_payload", "marked_damaged", "wrong_target_receipt"}) {
    const auto root = tempRoot();
    const auto mapPrev = buildReadyStreamFixture(root, "map-prev", "id-prev", 1);
    const auto mapOld = buildReadyStreamFixture(root, "map-old", "id-old", 2);
    const auto mapA = buildReadyStreamFixture(root, "map-a", "id-a", 3);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    writeFile(root + "/VECTMAP/.selection-anchor-0",
              anchor::encode({2, device, "", selectionWithPrevious(mapOld, mapPrev)}));
    writeFile(activePath, "{corrupt\n");

    const std::string kind = mode;
    if (kind == "unlinked") {
      writeFile(activePath + ".bak", mapA.selectionJson);
    } else if (kind == "older_than_anchor") {
      writeFile(activePath + ".bak", mapPrev.selectionJson);
    } else if (kind == "wrong_lineage_receipt") {
      auto tampered = selectionWithPrevious(mapA, mapOld);
      const auto pos = tampered.find(mapOld.manifestReceipt);
      assert(pos != std::string::npos);
      tampered[pos] = tampered[pos] == '0' ? '1' : '0';
      writeFile(activePath + ".bak", tampered);
    } else if (kind == "damaged_payload") {
      writeFile(activePath + ".bak", selectionWithPrevious(mapA, mapOld));
      std::string bad = validFmb(3);
      bad[0] ^= 0xFF;
      writeFile(root + mapA.root + "/+0000+0000/0.fmb", bad);
    } else if (kind == "marked_damaged") {
      writeFile(activePath + ".bak", selectionWithPrevious(mapA, mapOld));
      writeFile(root + mapA.root + "/.contents-check", "damaged\n");
    } else {
      auto tampered = selectionWithPrevious(mapA, mapOld);
      const auto pos = tampered.find(mapA.manifestReceipt);
      assert(pos != std::string::npos);
      tampered[pos] = tampered[pos] == '0' ? '1' : '0';
      writeFile(activePath + ".bak", tampered);
    }

    MapTransferInstaller reboot(root);
    reboot.setOperationDeviceID(device);
    const auto rec = reboot.recoverInterruptedActivation();
    assert(rec.ok && rec.code == "recovered_anchor");
    ActiveMapSelection selected;
    assert(reboot.readActiveMap(selected).ok &&
           selected.sessionId == mapOld.sessionId);
    assert(!exists(activePath + ".bak"));
  }

  // 4. Newer-schema, conflicting, or foreign-newer anchors still fail closed
  // even when a lineage-valid .bak is present.
  for (const auto *hazard : {"schema", "conflict", "foreign"}) {
    const auto root = tempRoot();
    const auto mapOld = buildReadyStreamFixture(root, "map-old", "id-old", 1);
    const auto mapA = buildReadyStreamFixture(root, "map-a", "id-a", 2);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string bakJson = selectionWithPrevious(mapA, mapOld);
    writeFile(activePath + ".bak", bakJson);
    writeFile(activePath, "{corrupt\n");
    const std::string kind = hazard;
    if (kind == "schema") {
      auto future = anchor::encode({2, device, "", mapOld.selectionJson});
      future[future.find("/1") + 1] = '2';
      writeFile(root + "/VECTMAP/.selection-anchor-0", future);
    } else if (kind == "conflict") {
      writeFile(root + "/VECTMAP/.selection-anchor-0",
                anchor::encode({2, device, "", mapOld.selectionJson}));
      writeFile(root + "/VECTMAP/.selection-anchor-1",
                anchor::encode({2, device, "", mapA.selectionJson}));
    } else {
      writeFile(root + "/VECTMAP/.selection-anchor-0",
                anchor::encode({5, foreignDevice, "", mapOld.selectionJson}));
    }
    MapTransferInstaller reboot(root);
    reboot.setOperationDeviceID(device);
    const auto rec = reboot.recoverInterruptedActivation();
    assert(!rec.ok);
    assert(readFile(activePath + ".bak") == bakJson);
  }

  // 5. Intentional clear removes .bak before primary so no stale resurrection
  // happens on subsequent boot.
  {
    const auto root = tempRoot();
    const auto maps = buildLibrary(root, 1);
    const std::string activePath = root + "/VECTMAP/active-map.json";
    const std::string saved = readFile(activePath);
    writeFile(activePath + ".bak", saved);
    MapTransferInstaller installer(root);
    assert(installer.rollbackActiveMap(maps[0].sessionId).code ==
           "active_cleared");
    assert(!exists(activePath) && !exists(activePath + ".bak"));
    MapTransferInstaller reboot(root);
    assert(reboot.recoverInterruptedActivation().code == "ok");
    ActiveMapSelection selected;
    assert(reboot.readActiveMap(selected).code == "active_missing");
  }
}

int main() {
  testPruningKeepsUncertainLibraryMarkers();
  testRecoveryUnderResourcePressure();
  testActiveSelectionBackupRecoveryAndAuthorityOrder();
  testPruningDefersWhileActiveBackupAwaitsRecovery();
  testActiveSelectionRecoveryPropagatesTransientIoErrors();
  testPersistentReadFailuresRecoverSafelyWithoutTrappingUser();
  testIndependentAnchorRetries();
  testUnavailablePredecessorRecovery();
  testUnreadablePredecessorOfDamagedSelection();
  testReadyStreamUnreadablePointer();
  testBrokenStreamWithUnreadablePredecessor();
  testBackupAndAnchorRetriesAfterRecovery();
  testNewRecoveryIncidentGetsFreshRetries();
  testInterruptedInstallWithoutUsablePredecessor();
  testLowDmaReadFailuresAndQuarantineCapacity();
  testRecentVerifiedBackupPriorityOverOlderAnchor();
  testHasPendingSelectionActivationUsesExistingDurableState();
  testNearbyIndexReadsYieldBetweenBatches();
  testContentsCheckResumesInsideAFile();
  testManualSelectionJournalRecovery();
  testPersistentMapLibrary();
  testSha256KnownVector();
  testTargetTwoLabelContractValidation();
  testLabelContractScanReportsEveryBlock();
  testTargetThreeBuildingContractValidation();
  testActivationStatusWireNames();
  testActivationStateTracksAttemptsAndCompactStatus();
  testRejectsUnsafeManifestPath();
#if MAP_POIS_RUNTIME_ENABLED
  testTargetFiveRequiresCompletePoiSummary();
  testTargetFiveIndexMatchesSignedBlocks();
#else
  {
    MapTransferInstaller installer("/tmp/map-transfer-disabled-pois");
    MapManifest parsed;
    const auto disabled = installer.validateManifestText(
        "{\"schemaVersion\":1,\"mapId\":\"map-pois\",\"target\":"
        "{\"renderer\":\"esp32-fmb\",\"formatVersion\":5}}",
        parsed);
    assert(!disabled.ok && disabled.code == "manifest_target");
  }
#endif
  testParsesOptionalActiveMapPresentationMetadata();
  testIgnoresInvalidOptionalActiveMapPresentationMetadata();
  testBindsActivePresentationToManifestReceipt();
  testRejectsMalformedActiveTargetMetadata();
  testRejectsPathOutsideMapNamespace();
  testRejectsMapBlockOutsideRendererBudget();
  testValidatesStagedMapAndActivates();
  testActivationSwitchesPointerAndRetainsPreviousVersion();
  testSameSessionRetryRepairsDamagedInstalledVersion();
  testActivationRestoresOldMapWhenMetadataWriteFails();
  testPrunesAbandonedStagingSessions();
  testPruningPreservesForeignFilesystemEntries();
  testPreservesPreviousAndPrunesObsoleteVersions();
  testPruningPreservesLiveDurableStreamReferences();
  testPreservesLegacyLayoutAfterVersionedMapIsActive();
  testRollsBackInterruptedVersionPublish();
  testRollbackPreservesPendingArchiveForBootResume();
  testCompletesPointerSwitchInterruptedBeforeJournalCommit();
  testJournalRecoveryRollsBackPartialSelectedVersion();
  testJournalRecoveryRollsBackSameSizeCorruptSelectedVersion();
  testJournalRecoveryRollsBackMissingSelectedVersion();
  testMissingSelectedVersionRestoresPreviousPointer();
  testMissingFirstInstallVersionClearsSelection();
  testJournalRecoveryRestoresPreviousFromCorruptActiveMetadata();
  testJournalRecoveryClearsCorruptFirstInstallMetadata();
  testRecoveryClearsCorruptMetadataWithoutJournal();
  testRecoveryClearsCorruptJournalWithoutBlockingActiveMap();
  testCorruptJournalRollsBackUnverifiableSelectedMap();
  testDamagedPrimaryKeepsSignedBackupEvidence();
  testJournalVersionEvidenceBlocksLegacyRecovery();
  testRejectsChecksumMismatch();
  testVerificationReceiptControlsResumeEligibility();
  testStoredArchivePreparesAndActivatesInBackgroundTransferPath();
  testStoredArchiveResumesVerifiedFileCheckpoints();
  testStoredArchiveRejectsMissingCentralDirectory();
  testPendingArchiveActivationSurvivesRestart();
  std::cout << "map_transfer tests passed\n";
  return 0;
}
