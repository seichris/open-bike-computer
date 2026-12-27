// The production map-renderer storage entry points are inserted by
// test_sd_only_map_storage.py: block/terrain lookup, directory probe, root
// probe and switch, queued storage control and activation admission, Nearby
// queries and root binding. Every filesystem call they can make is counted.
// argv[1] holds a complete installed map under maps/a. With map storage
// available it must load; without it (a no-card boot whose FFat would own
// /sdcard) nothing may be opened, probed or queued.
#define BOARD_HAS_PSRAM 1
#define FIRMWARE_DIAGNOSTICS 1
#define MAP_POIS_RUNTIME_ENABLED 1
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <memory>
#include <new>
#include <optional>
#include <string>
#include <string_view>
#include <sys/stat.h>
#include <type_traits>
#include <unistd.h>
#include <vector>
#include "../../lib/device_debug/panel_video.hpp"
#include "../../lib/maps/src/mapProbeDiagnostics.hpp"
#include "../../lib/maps/src/mapTerrain.hpp"

#define CHECK(condition)                                                       \
  do {                                                                         \
    if (!(condition)) {                                                        \
      std::fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__,    \
                   #condition);                                                \
      std::exit(42);                                                           \
    }                                                                          \
  } while (0)

// Counted filesystem. The production code below reaches these through the
// function-like macros defined just before it is inserted.
unsigned fsCalls = 0, dirReads = 0, dirOpens = 0, statCalls = 0;
unsigned failReadAt = 0, cancelAt = 0;
const char *failOpenSuffix = nullptr;
bool failGridStat = false;
bool endsWith(const char *value, std::string_view suffix) {
  const std::string_view text(value);
  return text.size() >= suffix.size() && text.substr(text.size() - suffix.size()) == suffix;
}
int countedOpen(const char *path, int flags) {
  ++fsCalls;
  if (failOpenSuffix && endsWith(path, failOpenSuffix)) {
    errno = EIO;
    return -1;
  }
  return ::open(path, flags);
}
int countedStat(const char *path, struct stat *out) {
  ++fsCalls;
  ++statCalls;
  if (failGridStat && endsWith(path, ".fme")) { errno = EIO; return -1; }
  return ::stat(path, out);
}
DIR *countedOpendir(const char *path) {
  ++fsCalls;
  ++dirOpens;
  if (failOpenSuffix && endsWith(path, failOpenSuffix)) { errno = EIO; return nullptr; }
  return ::opendir(path);
}

dirent *countedReaddir(DIR *dir) {
  ++fsCalls;
  if (++dirReads == failReadAt) { errno = EIO; return nullptr; }
  dirent *entry = ::readdir(dir);
  if (entry && failGridStat) entry->d_type = DT_UNKNOWN;
  return entry;
}

template <typename... Arguments> void discardLog(const Arguments &...) {}
#define ESP_LOGI(...) discardLog(__VA_ARGS__)
#define ESP_LOGW(...) discardLog(__VA_ARGS__)
#define ESP_LOGE(...) discardLog(__VA_ARGS__)
#define MAPIO_LOG(...) discardLog(__VA_ARGS__)
#define MAPIO_TIME_MS() 0U
static const char *TAG = "Maps";
uint32_t millis() { return 0; }

struct FakeStorage {
  bool mapStorage = false;
  bool mapStorageAvailable() const { return mapStorage; }
} storage;

class String {
public:
  String() = default;
  String(const char *text) : text_(text) {}
  size_t length() const {return text_.size();}
  const char *c_str() const { return text_.c_str(); }
  bool endsWith(const char *suffix) const {
    const size_t length = std::strlen(suffix);
    return text_.size() >= length &&
           text_.compare(text_.size() - length, length, suffix) == 0;
  }
  String &operator+=(const char *suffix) {
    text_ += suffix;
    return *this;
  }
  String operator+(const char *suffix) const {
    return String((text_ + suffix).c_str());
  }
  bool operator==(const String &other) const { return text_ == other.text_; }

private:
  std::string text_;
};

constexpr unsigned MALLOC_CAP_SPIRAM = 1;
bool failBuffer = false;
void *heap_caps_malloc(size_t bytes, unsigned) { return failBuffer ? nullptr : std::malloc(bytes); }
template <class T> using PsramAllocator = std::allocator<T>;
constexpr uint8_t MAX_ZOOM = 18;
using TaskHandle_t = void *;
using SemaphoreHandle_t = void *;
constexpr int pdTRUE = 1;
constexpr unsigned portMAX_DELAY = 0xffffffffU;
constexpr unsigned pdMS_TO_TICKS(unsigned milliseconds) { return milliseconds; }
int xSemaphoreTake(SemaphoreHandle_t, unsigned) { return pdTRUE; }
void xSemaphoreGive(SemaphoreHandle_t) {}
unsigned notifications = 0;
void xTaskNotifyGive(TaskHandle_t) { ++notifications; }

namespace power_management {
enum class LockDomain { Storage };
struct ScopedLock {
  explicit ScopedLock(LockDomain) {}
};
} // namespace power_management
namespace runtime_watchdog_diagnostics {
enum class Role { MapRender };
enum class Phase { MapBlockIo, MapBlockParse };
void notePhase(Role, Phase, uint32_t) {}
} // namespace runtime_watchdog_diagnostics
namespace map_block_format {
constexpr size_t kMaximumBlockBytes = 2 * 1024 * 1024;
}
namespace map_render_job {
enum class State { Idle, Ready };
}
namespace renderer_diagnostics {
enum class JobEvent { Stale };
void noteJobForWindow(uint32_t, JobEvent) {}
} // namespace renderer_diagnostics

namespace map_font_asset {
enum class RuntimeError { None };
unsigned opens = 0;
// Production calls Asset::open(); the counting macro renames that call site.
struct Asset {
  Asset() = default;
  Asset(Asset &&other) noexcept : file(other.file) { other.file = nullptr; }
  Asset &operator=(Asset &&other) noexcept {
    if (this != &other) {
      reset();
      file = other.file;
      other.file = nullptr;
    }
    return *this;
  }
  ~Asset() { reset(); }
  bool countedOpen(const std::string &path) {
    ++opens;
    ++fsCalls;
    reset();
    file = std::fopen(path.c_str(), "rb");
    return file != nullptr;
  }
  bool isOpen() const { return file != nullptr; }
  uint32_t profileFingerprint() const { return 7; }
  uint16_t glyphCount() const { return 1; }
  uint8_t languageCount() const { return 1; }
  bool healthy() const { return true; }
  void releaseBitmaps() { ++bitmapReleases; }
  unsigned bitmapReleases = 0;

private:
  void reset() {
    if (file != nullptr)
      std::fclose(file);
    file = nullptr;
  }
  std::FILE *file = nullptr;
};
} // namespace map_font_asset

namespace map_nearby_query {
struct Position {
  double latitude = 0;
  double longitude = 0;
};
} // namespace map_nearby_query
namespace map_poi_index {
struct Entry {};
}
namespace map_nearby_coverage {
struct Block {};
}
template <class T> using MapNearbyVector = std::vector<T>;
namespace map_nearby_storage {
enum class Status : uint8_t {
  Ok, Unavailable, Corrupt, ReadFailed, Cancelled, ResourceRejected
};
using Cancel = bool (*)(void *);
struct SearchResult {
  Status status = Status::Unavailable;
};
bool invalidatesHealth(Status status) { return status == Status::Corrupt; }
unsigned indexReads = 0, cursors = 0;
bool validateIndex(const std::string &, Cancel, void *, Status &status) {
  ++indexReads;
  ++fsCalls;
  status = Status::Ok;
  return true;
}
bool readCoverage(const std::string &,
                  std::vector<map_nearby_coverage::Block> &blocks,
                  Status &status) {
  ++indexReads;
  ++fsCalls;
  blocks.resize(1);
  status = Status::Ok;
  return true;
}
class SearchCursor {
public:
  SearchCursor(std::string, map_nearby_query::Position, uint32_t, double,
               const std::vector<map_nearby_coverage::Block> *) {
    ++cursors;
    ++fsCalls;
  }
  bool step(Cancel, void *) { return true; }
  SearchResult result() const { return {Status::Ok}; }
};
} // namespace map_nearby_storage

std::atomic<uint32_t> gMapRenderActiveSequence{0};
std::atomic<uint32_t> gMapRenderCancellationGeneration{0};
bool onMapRenderWorkerTask() { return true; }
bool shouldCancelMapRenderWork() { return cancelAt && dirReads >= cancelAt; }
bool validateMapBlockCooperatively(const std::string &, const uint8_t *, size_t,
                                   bool &interrupted) {
  interrupted = false;
  return false;
}

struct Point16 {
  int16_t x = 0, y = 0;
};
struct Bounds {
  Point16 min, max;
};
struct Polygon {
  uint16_t color = 0;
  uint8_t maxZoom = 0, typeId = 0;
  Bounds bbox;
  std::vector<Point16> points;
};
struct Polyline : Polygon {
  uint8_t width = 1;
};

uint8_t binaryFormatVersion = 3;
bool rejectBlock = false;

class Maps {
public:
  struct LabelData {
    uint32_t profileFingerprint = 7;
    bool referencesResolve(uint16_t, uint8_t) const { return true; }
  };
  struct MapBlock {
    map_probe_diagnostics::Code readCode = map_probe_diagnostics::Code::BlockInvalid;
    bool inView = false;
    uint8_t formatVersion = 1;
    LabelData labelData;
    std::vector<map_terrain::Grid> terrain;
    std::vector<map_terrain::ShadeGrid> fineShade;
    std::vector<Polygon> polygons;
    std::vector<Polyline> polylines;
    size_t polygonCount() const { return polygons.size(); }
    size_t polylineCount() const { return polylines.size(); }
  };
  struct MemCache {
    std::vector<MapBlock *> blocks;
  } memCache;
  struct {
    unsigned invalidations = 0;
    void invalidate() { ++invalidations; }
  } preparedScene;
  struct {
    void clear() {}
  } labelLayoutCache, buildingFailureRetryCooldown;
  struct NearbySearchRequest {
    uint32_t sequence = 0;
    map_nearby_query::Position rider{};
    uint32_t selectedMask = 0;
    double radiusM = 10000.0;
  } pendingNearbySearch{}, activeNearbyRequest{};
  struct NearbySearchCompletion {
    uint32_t sequence = 0;
    map_nearby_storage::SearchResult result{};
  } readyNearbySearch{};
  struct VectorMapActivationRequest {
    uint32_t sequence = 0;
    std::string folder;
  } pendingVectorMapActivation{};
  struct {
    uint16_t diagnosticsWindowId = 0;
  } readyJob;
  struct {
    map_render_job::State current = map_render_job::State::Idle;
    unsigned cancellations = 0;
    void requestCancellation() { ++cancellations; }
    map_render_job::State state() const { return current; }
    decltype(readyJob) ready() const { return {}; }
    void rejectReadyAsStale() {}
  } renderJobs;

  std::atomic<bool> isMapFound{false};
  uint32_t idx = 0;
  std::optional<bool> terrainPackHasGrid;
  String vectorMapFolder;
  map_font_asset::Asset labelFontAsset;
  std::atomic<bool> streetLabelFontHealthy{false};
  std::atomic<bool> nearbyPoiIndexHealthy{false};
  std::vector<map_nearby_coverage::Block> nearbyCoverageBlocks;
  std::atomic<map_font_asset::RuntimeError> streetLabelRuntimeFailure{
      map_font_asset::RuntimeError::None};
  std::atomic<size_t> cachedBlockCount{0};
  std::atomic<bool> shutdownAdmissionClosed_{false};
  std::atomic<bool> renderWorkerShutdown{false};
  std::atomic<bool> renderWorkerRestartAfterExit{false};
  std::atomic<uint32_t> nearbySearchGeneration{0};
  TaskHandle_t renderWorkerTaskHandle = nullptr;
  SemaphoreHandle_t renderStateMutex = this;
  void (*pendingStorageControl_)(void *) = nullptr;
  void *pendingStorageControlContext_ = nullptr;
  bool pendingStorageControlDeferrable_ = false;
  bool pendingVectorMapActivationValid = false;
  bool completedVectorMapActivationValid = false;
  bool pendingNearbySearchValid = false;
  bool readyNearbySearchValid = false;
  bool latestRenderRequestValid = true;
  bool readyRenderResultValid = true;
  uint32_t vectorMapActivationSequence = 0;
  std::unique_ptr<map_nearby_storage::SearchCursor> activeNearbyCursor;
  unsigned workerStarts = 0;

  bool startRenderWorker() {
    ++workerStarts;
    renderWorkerTaskHandle = this;
    return true;
  }
  bool recoverRenderWorkerIfNeeded() { return true; }
  void cancelNearbySearch() {}
  void pauseNearbySearchOnStorageOwner() { activeNearbyCursor.reset(); }
  void discardReadyRenderResult() { readyRenderResultValid = false; }
  using MapFile = std::unique_ptr<char, decltype(&free)>;
  struct MapReadBuffer;
  MapBlock *readMapBlockBinary(int, size_t, const std::string &, uint32_t &);
  MapBlock *validBlock() {
    auto *block = new MapBlock();
    block->formatVersion = binaryFormatVersion;
    if (!rejectBlock)
      block->readCode = map_probe_diagnostics::Code::Ok;
    return block;
  }
  size_t cachedBlocksAtRead = 0;
  unsigned buildingPageDirectoryReads = 0;
  // Production reads the block's own "<base>.fmd" sidecar, beside the block
  // on the same storage root; the boundary checks here concern the block.
  void readBuildingPageDirectory(MapBlock *, const std::string &) {
    ++buildingPageDirectoryReads;
  }
  void parseStrUntil(char *, char, char *out) { out[0] = '\0'; }
  int16_t parseInt16(char *) { return 0; }
  bool parseCoords(char *, std::vector<Point16> &) { return false; }
  bool buildPolygonGrid(MapBlock *) { return true; }

  MapBlock *readMapBlock(String fileName);
  map_probe_diagnostics::Result
  probeVectorMapFolderOnStorageOwner(const std::string &folder,
                                     map_font_asset::Asset *validatedFont = nullptr);
  void dropCachedBlocks();
  bool switchVectorMapFolderOnStorageOwner(
      const std::string &folder, map_font_asset::Asset *validatedFont = nullptr,
      uint8_t probedBlockVersion = 0);
  map_probe_diagnostics::Result
  activateVectorMapFolderOnStorageOwner(const std::string &folder);
  bool firstMapRenderPendingLocked() const { return false; }
  bool requestStorageControl(void (*work)(void *), void *context, bool deferrable = false);
  bool requestVectorMapFolderActivation(const std::string &folder);
  bool processPendingNearbySearch();
  void bindMapStorageRoot(const char *root);
};

#define open(...) countedOpen(__VA_ARGS__)
#define stat(...) countedStat(__VA_ARGS__)
#define opendir(...) countedOpendir(__VA_ARGS__)
#define readdir(...) countedReaddir(__VA_ARGS__)
// PRODUCTION_RENDERER
Maps::MapBlock *Maps::readMapBlockBinary(int, size_t, const std::string &, uint32_t &) {
  // An activation must have released the shown map's blocks by now.
  cachedBlocksAtRead = memCache.blocks.size();
  MapReadBuffer staging(0); // Production allocates its read buffer first.
  return validBlock();
}
#undef readdir
#undef opendir
#undef stat
#undef open

void queuedWork(void *) {}

struct Outcome {
  bool blockFound = false;
  bool missingFound = true;
  bool directoryFound = false;
  map_probe_diagnostics::Code probe = map_probe_diagnostics::Code::NotRun;
  bool switched = false;
  bool controlAdmitted = false;
  bool activationAdmitted = false;
  map_nearby_storage::Status nearby = map_nearby_storage::Status::Corrupt;
  unsigned workerStarts = 0;
  map_probe_diagnostics::Code activation = map_probe_diagnostics::Code::NotRun;
  unsigned activationFontOpens = 0;
  bool activationReusedFont = false;
  bool activationSwitched = false;
};

Outcome exercise(const std::string &root, bool mapStorage) {
  storage.mapStorage = mapStorage;
  fsCalls = map_font_asset::opens = 0;
  map_nearby_storage::indexReads = map_nearby_storage::cursors = 0;
  Maps maps;
  maps.bindMapStorageRoot(root.c_str());
  CHECK(std::string(maps.vectorMapFolder.c_str()) == root + "/VECTMAP/");
  // An installed map root, distinct from the bound legacy default folder.
  const std::string tree = root + "/maps/a";
  Outcome outcome;

  std::unique_ptr<Maps::MapBlock> block(
      maps.readMapBlock(String((tree + "/+000+000/0_0").c_str())));
  outcome.blockFound = block && block->readCode == map_probe_diagnostics::Code::Ok;
  if (outcome.blockFound && mapStorage) {
    CHECK(block->terrain.size() == 1);
    CHECK(block->fineShade.size() == 1);
  }
  std::unique_ptr<Maps::MapBlock> missing(
      maps.readMapBlock(String((tree + "/+000+000/9_9").c_str())));
  using map_probe_diagnostics::Code;
  outcome.missingFound = missing->readCode == Code::Ok;
  CHECK(missing->readCode == (mapStorage ? Code::BlockNotFound : Code::RootUnavailable));
  if (mapStorage) {
    // The alternate format is absent. Its ENOENT must not mask a read fault.
    for (const char *suffix : {"9_9.fmb", "9_9.fmp"}) {
      failOpenSuffix = suffix;
      missing.reset(maps.readMapBlock(String((tree + "/+000+000/9_9").c_str())));
      CHECK(missing->readCode == Code::BlockOpenFailed);
    }
    failOpenSuffix = nullptr;
  }

  std::string base;
  size_t visited = 0;
  outcome.directoryFound = findMapBlock(tree, base, visited, 0);
  if (mapStorage) {
    failBuffer = true;
    maps.isMapFound = true;
    CHECK(maps.activateVectorMapFolderOnStorageOwner(tree).code ==
          map_probe_diagnostics::Code::ResourceRejected);
    CHECK(maps.isMapFound && maps.vectorMapFolder == String((root + "/VECTMAP/").c_str()));
    failBuffer = false;
    // The shown map gives its blocks and glyph bitmaps back before the new map
    // is read, whether or not that map is then accepted. A refused one leaves
    // the old root, font and frame, and nothing that still counts as cached.
    for (const bool accepted : {false, true}) {
      Maps shown;
      shown.bindMapStorageRoot(root.c_str());
      for (int index = 0; index < 4; ++index)
        shown.memCache.blocks.push_back(new Maps::MapBlock());
      shown.cachedBlockCount = 4;
      shown.isMapFound = true;
      const unsigned invalidations = shown.preparedScene.invalidations;
      const unsigned releases = shown.labelFontAsset.bitmapReleases;
      shown.cachedBlocksAtRead = 99;
      rejectBlock = !accepted;
      CHECK(shown.activateVectorMapFolderOnStorageOwner(tree).loaded() == accepted);
      rejectBlock = false;
      CHECK(shown.cachedBlocksAtRead == 0);
      CHECK(shown.memCache.blocks.empty() && shown.cachedBlockCount == 0);
      CHECK(shown.preparedScene.invalidations > invalidations);
      if (!accepted) {
        CHECK(shown.labelFontAsset.bitmapReleases == releases + 1);
        CHECK(shown.isMapFound &&
              shown.vectorMapFolder == String((root + "/VECTMAP/").c_str()));
      }
    }
  }
  outcome.probe = maps.probeVectorMapFolderOnStorageOwner(tree).code;
  outcome.switched = maps.switchVectorMapFolderOnStorageOwner(tree);
  if (!outcome.switched)
    CHECK(std::string(maps.vectorMapFolder.c_str()) == root + "/VECTMAP/");

  // Boot and runtime activation probe then switch on one owner, handing the
  // validated label font across instead of validating it twice.
  Maps activated;
  activated.bindMapStorageRoot(root.c_str());
  const unsigned opensBeforeActivation = map_font_asset::opens;
  const map_probe_diagnostics::Result activation =
      activated.activateVectorMapFolderOnStorageOwner(tree);
  outcome.activation = activation.code;
  outcome.activationFontOpens = map_font_asset::opens - opensBeforeActivation;
  outcome.activationReusedFont = activation.fontValidationReused;
  outcome.activationSwitched =
      std::string(activated.vectorMapFolder.c_str()) == tree + "/";

  int context = 0;
  outcome.controlAdmitted = maps.requestStorageControl(queuedWork, &context);
  CHECK(outcome.controlAdmitted == (maps.pendingStorageControl_ != nullptr));
  maps.pendingStorageControl_ = nullptr;
  outcome.activationAdmitted = maps.requestVectorMapFolderActivation(tree);
  CHECK(outcome.activationAdmitted == maps.pendingVectorMapActivationValid);
  maps.pendingVectorMapActivationValid = false;

  // A query with stale coverage must still not reach the POI index.
  maps.nearbyCoverageBlocks.resize(1);
  maps.pendingNearbySearch.sequence = 1;
  maps.pendingNearbySearchValid = true;
  maps.nearbySearchGeneration = 1;
  CHECK(maps.processPendingNearbySearch());
  CHECK(maps.readyNearbySearchValid && maps.readyNearbySearch.sequence == 1);
  outcome.nearby = maps.readyNearbySearch.result.status;
  outcome.workerStarts = maps.workerStarts;
  return outcome;
}

void checkTerrainDiscovery(const std::string &root) {
  storage.mapStorage = true;
  Maps maps;
  const std::string legacy = root + "/VECTMAP/";
  const std::string terrain = root + "/terrain/";
  maps.bindMapStorageRoot(root.c_str());
  CHECK(maps.terrainPackHasGrid == false);  // Ignores nested packs and hidden files.
  CHECK(dirOpens == 17 && dirReads >= 4096 && statCalls == 0);
  const unsigned legacyReads = dirReads;
  CHECK(maps.switchVectorMapFolderOnStorageOwner(legacy));
  CHECK(dirReads == legacyReads);

  // An installed non-terrain format can rule out FME from its probed block
  // version. Even on the first selection it need not enumerate tile files.
  const std::string installed = root + "/flat/";
  CHECK(maps.switchVectorMapFolderOnStorageOwner(installed, nullptr, 4));
  CHECK(maps.terrainPackHasGrid == false && dirReads == legacyReads);

  // Open, enumeration, unknown-type stat and cancellation must all preserve
  // the committed flat map. The next activation retries without a stale miss.
  for (int fault = 0; fault < 4; ++fault) {
    if (fault == 0) failOpenSuffix = "+000+000";
    if (fault == 1) failReadAt = dirReads + 1;
    if (fault == 2) failGridStat = true;
    if (fault == 3) cancelAt = dirReads + 1;
    CHECK(!maps.switchVectorMapFolderOnStorageOwner(terrain, nullptr, 5));
    CHECK(maps.terrainPackHasGrid == false && maps.vectorMapFolder == String(installed.c_str()));
    failOpenSuffix = nullptr;
    failReadAt = cancelAt = 0;
    failGridStat = false;
  }
  CHECK(maps.switchVectorMapFolderOnStorageOwner(terrain, nullptr, 5));
  CHECK(maps.terrainPackHasGrid == true);
  // A legacy bind has no old root to retain. It remains unknown on failure
  // and can recover on explicit selection of that very same root.
  failReadAt = dirReads + 1;
  maps.bindMapStorageRoot(root.c_str());
  CHECK(!maps.terrainPackHasGrid.has_value());
  CHECK(maps.switchVectorMapFolderOnStorageOwner(legacy));
  CHECK(maps.terrainPackHasGrid == false);
  std::printf("4096 flat blocks: %u directory reads once, 0 block stats; "
              "verified flat selection: 0 directory reads\n", legacyReads);
}

int main(int argc, char **argv) {
  if (argc == 3 && std::string_view(argv[2]) == "terrain") {
    checkTerrainDiscovery(argv[1]);
    return 0;
  }
  CHECK(argc == 2);
  const std::string root = argv[1];

  // Ordinary SD behavior: blocks, terrain, probe, font, switch, Nearby and
  // queued work all run, and a missing block is a real filesystem lookup.
  const Outcome sd = exercise(root, true);
  CHECK(sd.blockFound && !sd.missingFound && sd.directoryFound);
  CHECK(sd.probe == map_probe_diagnostics::Code::Ok);
  CHECK(sd.switched && map_font_asset::opens >= 2);
  CHECK(sd.activation == map_probe_diagnostics::Code::Ok);
  CHECK(sd.activationSwitched && sd.activationReusedFont);
  CHECK(sd.activationFontOpens == 1);
  CHECK(sd.controlAdmitted && sd.activationAdmitted);
  CHECK(sd.nearby == map_nearby_storage::Status::Ok);
  // Index and coverage once for the separate switch and for each of the two
  // accepted activations.
  CHECK(map_nearby_storage::cursors == 1 && map_nearby_storage::indexReads == 6);
  CHECK(fsCalls > 0);

  // No-card boot: the same complete tree stands in for files on FFat. No
  // lookup, probe, font, index or queued operation may touch it.
  const Outcome noCard = exercise(root, false);
  CHECK(!noCard.blockFound && !noCard.missingFound && !noCard.directoryFound);
  CHECK(noCard.probe == map_probe_diagnostics::Code::RootUnavailable);
  CHECK(!noCard.switched);
  CHECK(noCard.activation == map_probe_diagnostics::Code::RootUnavailable);
  CHECK(!noCard.activationSwitched && noCard.activationFontOpens == 0);
  CHECK(!noCard.controlAdmitted && !noCard.activationAdmitted);
  CHECK(noCard.workerStarts == 0);
  CHECK(noCard.nearby == map_nearby_storage::Status::Unavailable);
  CHECK(map_font_asset::opens == 0 && map_nearby_storage::indexReads == 0);
  CHECK(map_nearby_storage::cursors == 0);
  CHECK(fsCalls == 0);
  std::puts("map storage boundary harness passed");
  return 0;
}
