#include "../../lib/map_transfer/map_transfer.hpp"
#include "../../lib/map_transfer/map_renderer_status.hpp"
#include "../../lib/maps/src/mapBlockFormat.hpp"
#include "../../lib/maps/src/mapNearbyStorage.hpp"

#include <cassert>
#include <cstring>
#include <cstdlib>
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
  assert(!installer.selectInstalledMap(maps[0].sessionId, std::string(64, '0')).ok);
  assert(installer.selectInstalledMap(maps[0].sessionId, maps[0].manifestReceipt).ok);
  ActiveMapSelection selected;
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

int main() {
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
