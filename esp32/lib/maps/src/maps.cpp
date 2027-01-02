#include "../../social_riders/social_riders_view.hpp"
#include "../../social_riders/social_riders_projection.hpp"
/**
 * @file maps.cpp
 * @author Jordi Gauchía (jgauchia@jgauchia.com) - Render Maps
 * @author @aresta - https://github.com/aresta/ESP32_GPS - Vector Maps
 * @brief  Maps draw class
 * @version 0.2.2
 * @date 2025-05
 */

#include "maps.hpp"
#include <cerrno>
#include <type_traits>
#include <esp_memory_utils.h>
#include "mapBlockFormat.hpp"
#include "mapStreetPreview.hpp"
#include "mapByteOrder.hpp"
#include "mapBuildingRenderer.hpp"
#include "mapBuildingAdmission.hpp"
#include "mapBuildingWorkspace.hpp"
#include "mapSurface.hpp"
#include "mapTerrainSurface.hpp"
#include "mapTerrainLines.hpp"
#include "mapLabelLayout.hpp"
#include "mapLabelRasterizer.hpp"
#include "mapLabelSelection.hpp"
#include "mapLineStyle.hpp"
#include "mapPoiIcon.hpp"
#include "mapAreaDrawing.hpp"
#include "mapScanline.hpp"
#include "mapTransform.hpp"
#include "map_projection.hpp"
#include "../../ble_navigation/ble_navigation.hpp"
#include "../../device_debug/panel_video.hpp"
#include "../../gps/gps.hpp"
#include "../../tft/tft.hpp"
#include "../../gui/src/guiLayout.hpp"
#include "../../gui/src/navigationContentMode.hpp"
#include "../../power_management/power_management.hpp"
#include "../../power_metrics/power_metrics.hpp"
#include "../../renderer_diagnostics/renderer_diagnostics.hpp"
#include "renderer_stack_metrics.hpp"
#include "../../runtime_watchdog_diagnostics/runtime_watchdog_diagnostics.hpp"
#include "../../utils/src/line_rasterizer.hpp"
#include "mapDetailRaster.hpp"
#include "mapRoadRaster.hpp"
#include "mapVisualPalette.hpp"
#include "../../ui_scheduler/ui_scheduler.hpp"

#ifndef FIRMWARE_DIAGNOSTICS
#define FIRMWARE_DIAGNOSTICS 1
#endif

extern Gps gps;
extern Storage storage;
// The configured screen replaces this first value before its first render.
uint8_t zoom = 2;
const char *TAG PROGMEM = "Maps";

#if defined(WAVESHARE_MAPIO_TIMING_LOG) ||                                  \
    defined(WAVESHARE_TOUCH_DIAGNOSTICS)
#define MAPIO_LOG(...) Serial.printf(__VA_ARGS__)
#else
#define MAPIO_LOG(...)                                                        \
  do {                                                                        \
  } while (0)
#endif
#if defined(WAVESHARE_MAPIO_TIMING_LOG) ||                                  \
    defined(WAVESHARE_TOUCH_DIAGNOSTICS) || DEVICE_REMOTE_DEBUG
#define MAPIO_TIME_MS() millis()
#else
#define MAPIO_TIME_MS() 0
#endif

#include "../../gui/src/mainScr.hpp"
#include "../../route_overlay/route_overlay.hpp"
#include "../../utils/src/task_data_placement.hpp"
#include <algorithm>
#include <atomic>
#include <esp_heap_caps.h>
#include <freertos/idf_additions.h>
#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <limits>
#include <memory>
#include <new>
#include <numeric>
#include <string_view>
#include <sys/stat.h>
#include <unordered_map>

namespace {

// Keep the main-branch memory diagnostics stable while moving raster work off
// the LVGL task. These samples are observational only and do not alter the
// renderer's allocation or scheduling policy.
static void logMapMemorySnapshot(const char *phase) {
#if defined(WAVESHARE_MAPIO_TIMING_LOG) || defined(WAVESHARE_TOUCH_DIAGNOSTICS)
  constexpr uint32_t kMapMemorySnapshotMinIntervalMs = 250;
  static uint32_t lastSnapshotMs[4] = {};
  size_t phaseIndex = 0;
  if (strcmp(phase, "canvas-draw") == 0)
    phaseIndex = 1;
  else if (strcmp(phase, "canvas-no-map") == 0)
    phaseIndex = 2;
  else if (strcmp(phase, "canvas-draw-empty") == 0)
    phaseIndex = 3;
  const uint32_t nowMs = millis();
  if (lastSnapshotMs[phaseIndex] != 0 &&
      nowMs - lastSnapshotMs[phaseIndex] < kMapMemorySnapshotMinIntervalMs)
    return;
  lastSnapshotMs[phaseIndex] = nowMs;
  constexpr uint32_t kInternalHeapCaps = MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT;
  const uint32_t freeInternalHeap =
      heap_caps_get_free_size(kInternalHeapCaps);
  const uint32_t largestInternalHeap =
      heap_caps_get_largest_free_block(kInternalHeapCaps);
  const uint32_t freePsram = heap_caps_get_free_size(MALLOC_CAP_SPIRAM);
  const uint32_t largestPsram =
      heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM);
  const uint32_t psramTotal = ESP.getPsramSize();
  const uint32_t psramUsed = psramTotal > freePsram
                                 ? psramTotal - freePsram
                                 : 0U;
  MAPIO_LOG("MAPIO: memory phase=%s freeInternalHeap=%u "
            "largestInternalHeap=%u "
            "freePsram=%u largestPsram=%u psramUsed=%u psramTotal=%u\n",
            phase, (unsigned)freeInternalHeap,
            (unsigned)largestInternalHeap, (unsigned)freePsram,
            (unsigned)largestPsram, (unsigned)psramUsed,
            (unsigned)psramTotal);
#else
  (void)phase;
#endif
}

// The map renderer has exactly one non-LVGL worker.  Rendering helpers use
// this task identity to turn their existing cooperative checkpoints into
// latest-wins cancellation points without changing non-worker callers.
TaskHandle_t gMapRenderWorkerTaskHandle = nullptr;
std::atomic<uint32_t> gMapRenderLatestSequence{0};
std::atomic<uint32_t> gMapRenderActiveSequence{0};
std::atomic<uint32_t> gMapRenderCancellationGeneration{0};
std::atomic<uint32_t> gMapRenderActiveCancellationGeneration{0};
std::atomic<bool> gMapRenderWorkerShutdown{false};
std::atomic<bool> gMapRenderControlOperation{false};
std::atomic<uint32_t> gMapRenderSliceCount{0};
std::atomic<uint32_t> gMapRenderLongestSliceUs{0};
uint32_t gMapRenderLastCheckpointUs = 0;
uint32_t gMapRenderLastIdleReleaseUs = 0;
constexpr uint32_t kMapRenderIdleReleaseIntervalUs = 10000;
static_assert(configUSE_PREEMPTION == 1,
              "map worker fairness requires FreeRTOS preemption");
static_assert(configUSE_TIME_SLICING == 1,
              "map worker fairness requires FreeRTOS time slicing");
static_assert(configIDLE_SHOULD_YIELD == 0,
              "map worker fairness requires the pinned IDF idle policy");

inline bool onMapRenderWorkerTask() {
  return gMapRenderWorkerTaskHandle != nullptr &&
         xTaskGetCurrentTaskHandle() == gMapRenderWorkerTaskHandle;
}

// Map files live only on removable SD (Storage::mapStorageAvailable). On a
// no-card boot FFat owns /sdcard, and reading it from this renderer's PSRAM
// stack would trip ESP-IDF's cache-disabled stack check. Every block, terrain,
// directory, font and Nearby lookup and every queued map operation checks
// this first, before any filesystem call.
bool mapFilesAvailable() { return storage.mapStorageAvailable(); }

bool shouldCancelMapRenderWork() {
  if (onMapRenderWorkerTask()) {
    const uint32_t nowUs = micros();
    if (gMapRenderLastCheckpointUs != 0) {
      const uint32_t elapsedUs = nowUs - gMapRenderLastCheckpointUs;
      gMapRenderSliceCount.fetch_add(1, std::memory_order_relaxed);
      uint32_t longest =
          gMapRenderLongestSliceUs.load(std::memory_order_relaxed);
      while (elapsedUs > longest &&
             !gMapRenderLongestSliceUs.compare_exchange_weak(
                 longest, elapsedUs, std::memory_order_relaxed)) {
      }
      // IDLE0 feeds the production task watchdog. The renderer runs one
      // priority above idle to avoid losing every other tick to time slicing,
      // while this bounded block guarantees an idle window during CPU-heavy
      // parsing/rasterization instead of waiting for a full frame to finish.
      if (gMapRenderLastIdleReleaseUs == 0 ||
          static_cast<uint32_t>(nowUs - gMapRenderLastIdleReleaseUs) >=
              kMapRenderIdleReleaseIntervalUs) {
        // Phase transitions are recorded separately and the retained slot
        // only refreshes progress once a second. Avoid validating that slot
        // at every vertex. Cancellation still checks each checkpoint.
        runtime_watchdog_diagnostics::heartbeat(
            runtime_watchdog_diagnostics::Role::MapRender,
            gMapRenderActiveSequence.load(std::memory_order_relaxed));
        vTaskDelay(pdMS_TO_TICKS(1));
        gMapRenderLastIdleReleaseUs = micros();
      }
    }
    gMapRenderLastCheckpointUs = micros();
    return map_render_job::shouldCancelWorkerOperation(
        gMapRenderWorkerShutdown.load(std::memory_order_acquire),
        gMapRenderControlOperation.load(std::memory_order_acquire),
        gMapRenderActiveCancellationGeneration.load(
            std::memory_order_acquire),
        gMapRenderCancellationGeneration.load(std::memory_order_acquire));
  }
  return shouldInterruptMapRenderForScreenCycle();
}

constexpr uint16_t rgb565FromRgb888(uint32_t rgb) {
  const uint16_t red = static_cast<uint16_t>((rgb >> 19U) & 0x1FU);
  const uint16_t green = static_cast<uint16_t>((rgb >> 10U) & 0x3FU);
  const uint16_t blue = static_cast<uint16_t>((rgb >> 3U) & 0x1FU);
  return static_cast<uint16_t>((red << 11U) | (green << 5U) | blue);
}

bool findMapBlock(const std::string &directory, std::string &basePath,
                  size_t &visited, size_t depth) {
  if (!mapFilesAvailable() || depth > 6 || visited >= 65536)
    return false;
  std::unique_ptr<DIR, decltype(&::closedir)> directoryOwner(
      ::opendir(directory.c_str()), &::closedir);
  DIR *handle = directoryOwner.get();
  if (handle == nullptr)
    return false;
  bool found = false;
  while (!found) {
    struct dirent *entry = ::readdir(handle);
    if (entry == nullptr)
      break;
    const std::string name = entry->d_name;
    if (name == "." || name == ".." || (!name.empty() && name[0] == '.'))
      continue;
    if (++visited > 65536)
      break;
    const std::string path = directory + "/" + name;
    struct stat metadata = {};
    if (::stat(path.c_str(), &metadata) != 0)
      continue;
    if (S_ISDIR(metadata.st_mode)) {
      found = findMapBlock(path, basePath, visited, depth + 1);
    } else if (S_ISREG(metadata.st_mode) && name.size() > 4 &&
               name.compare(name.size() - 4, 4, ".fmb") == 0) {
      basePath = path.substr(0, path.size() - 4);
      found = true;
    } else if (S_ISREG(metadata.st_mode) && basePath.empty() &&
               name.size() > 4 &&
               name.compare(name.size() - 4, 4, ".fmp") == 0) {
      // Keep searching for the binary form, which is what production packs
      // render when both companions exist. This remains a bounded fallback for
      // legacy ASCII-only packs.
      basePath = path.substr(0, path.size() - 4);
    }
  }
  return found || (depth == 0 && !basePath.empty());
}

#if FIRMWARE_DIAGNOSTICS
// Only immediate tile folders (for example +014-002) belong to this root.
// At boot the legacy root may also contain complete *other* installed maps.
bool isTerrainTileFolder(std::string_view name) {
  if (name.size() != 8)
    return false;
  for (size_t i = 0; i < name.size(); ++i) {
    if (i == 0 || i == 4) {
      if (name[i] != '+' && name[i] != '-') return false;
    } else if (name[i] < '0' || name[i] > '9') {
      return false;
    }
  }
  return true;
}

// Storage-owner operation. Check names directly from the directory stream so
// even a large flat pack needs no stat/open for its individual map blocks.
// Only a successful end of both directory streams proves absence.
std::optional<bool> probeTerrainGrid(const char *folderWithSlash,
                                     uint8_t probedBlockVersion = 0) try {
  const std::string root(folderWithSlash);
  // The installer validates a single block format for the complete pack.
  // Only renderer target 4 (FMB5) accepts .fme files. Unmanaged legacy
  // folders have no such guarantee and may contain mixed block versions.
  if (probedBlockVersion >= 1 && probedBlockVersion <= 6 &&
      probedBlockVersion != 5) {
    struct stat receipt{};
    if (::stat((root + ".verified.sha256").c_str(), &receipt) == 0 &&
        S_ISREG(receipt.st_mode))
      return false;
  }
  using Directory = std::unique_ptr<DIR, decltype(&::closedir)>;
  Directory folders(::opendir(root.c_str()), &::closedir);
  if (!folders) return std::nullopt;
  for (;;) {
    if (shouldCancelMapRenderWork()) return std::nullopt;
    errno = 0;
    const dirent *folder = ::readdir(folders.get());
    if (!folder) return errno == 0 ? std::optional<bool>(false) : std::nullopt;
    if (folder->d_type == DT_REG || !isTerrainTileFolder(folder->d_name))
      continue;
    const std::string tile = root + folder->d_name;
    Directory files(::opendir(tile.c_str()), &::closedir);
    if (!files) {
      if (errno == ENOTDIR) continue;
      return std::nullopt;
    }
    for (;;) {
      if (shouldCancelMapRenderWork()) return std::nullopt;
      errno = 0;
      const dirent *file = ::readdir(files.get());
      if (!file) {
        if (errno != 0) return std::nullopt;
        break;
      }
      const std::string_view name(file->d_name);
      if (name.size() <= 4 || name.front() == '.' ||
          name.substr(name.size() - 4) != ".fme")
        continue;
      if (file->d_type == DT_REG) return true;
      if (file->d_type != DT_UNKNOWN) continue;
      struct stat metadata{};
      if (::stat((tile + "/" + file->d_name).c_str(), &metadata) != 0)
        return std::nullopt;
      if (S_ISREG(metadata.st_mode)) return true;
    }
  }
} catch (const std::bad_alloc &) {
  return std::nullopt;
}
#endif

bool validateMapBlockCooperatively(const std::string &path,
                                   const uint8_t *data, size_t size,
                                   bool &interrupted) {
  constexpr size_t VALIDATION_CHUNK_BYTES = 16 * 1024;
  interrupted = false;
  map_block_format::StreamValidator validator(path);
  size_t offset = 0;
  while (offset < size) {
    if (shouldCancelMapRenderWork()) {
      interrupted = true;
      return false;
    }
    const size_t remaining = size - offset;
    const size_t chunkSize = remaining < VALIDATION_CHUNK_BYTES
                                 ? remaining
                                 : VALIDATION_CHUNK_BYTES;
    if (!validator.feed(data + offset, chunkSize)) {
      return false;
    }
    offset += chunkSize;
  }
  return validator.finish();
}

map_projection::Projection makeMapProjection(
    double rasterOriginX, double rasterOriginY, int32_t rasterCellOffsetX,
    int32_t rasterCellOffsetY, uint8_t zoom, double rotation,
    uint16_t viewportWidth, uint16_t viewportHeight,
    map_projection::Mode mode,
    map_projection::BirdsEyePerspective birdsEyePerspective =
        map_projection::BirdsEyePerspective::Standard) {
  map_projection::Config config;
  config.viewportWidth = viewportWidth;
  config.viewportHeight = viewportHeight;
  config.worldOrigin = {rasterOriginX, rasterOriginY};
  config.zoom = zoom;
  config.rotationRad = rotation;
  config.anchorX = gui_layout::mapAnchorX(viewportWidth);
  config.anchorY = mode == map_projection::Mode::BirdsEye
                       ? map_projection::birdsEyeAnchorY(viewportHeight)
                       : gui_layout::mapAnchorY(viewportHeight);
  config.rasterCellOffset = {rasterCellOffsetX, rasterCellOffsetY};
  config.mode = mode;
  config.topEdgeScale =
      map_projection::birdsEyeTopEdgeScale(birdsEyePerspective);
  return map_projection::Projection(config);
}

} // namespace

bool Maps::LabelLayoutCacheKey::operator==(
    const LabelLayoutCacheKey &other) const {
  return centerX == other.centerX && centerY == other.centerY &&
         rotationBucket == other.rotationBucket &&
         screenWidth == other.screenWidth && screenHeight == other.screenHeight &&
         fontFingerprint == other.fontFingerprint &&
         visibilityMask == other.visibilityMask &&
         blockSignature == other.blockSignature &&
         poiSignature == other.poiSignature && zoom == other.zoom &&
         density == other.density && languageMode == other.languageMode &&
         textSize == other.textSize && orientation == other.orientation &&
         markerX == other.markerX && markerY == other.markerY &&
         markerScale == other.markerScale &&
         markerVisible == other.markerVisible && guidance == other.guidance &&
         cameraSignature == other.cameraSignature;
}

enum class VisibilityClass : uint8_t {
  Always,
  MajorRoad,
  LocalStreet,
  ServiceRoad,
  Building,
  GreenSpace,
  Water,
  Path,
  Track,
  Rail,
  OtherArea,
};

static inline bool isClassVisible(VisibilityClass visibilityClass,
                                  const ScreenMapRenderSettings &settings) {
  if (visibilityClass == VisibilityClass::Always)
    return true;

  uint32_t visMask = settings.visibilityMask;
  switch (visibilityClass) {
  case VisibilityClass::MajorRoad:
    return (visMask & MAP_VISIBILITY_MAJOR_ROADS) != 0;
  case VisibilityClass::LocalStreet:
    return (visMask & MAP_VISIBILITY_LOCAL_STREETS) != 0;
  case VisibilityClass::ServiceRoad:
    return (visMask & MAP_VISIBILITY_SERVICE_ROADS) != 0;
  case VisibilityClass::Building:
    return (visMask & MAP_VISIBILITY_BUILDINGS) != 0;
  case VisibilityClass::GreenSpace:
    return (visMask & MAP_VISIBILITY_GREEN_SPACE) != 0;
  case VisibilityClass::Water:
    return (visMask & MAP_VISIBILITY_WATER) != 0;
  case VisibilityClass::Path:
    return (visMask & MAP_VISIBILITY_PATHS) != 0;
  case VisibilityClass::Track:
    return (visMask & MAP_VISIBILITY_TRACKS) != 0;
  case VisibilityClass::Rail:
    return (visMask & MAP_VISIBILITY_RAILWAYS) != 0;
  case VisibilityClass::OtherArea:
    return (visMask & MAP_VISIBILITY_OTHER_AREAS) != 0;
  case VisibilityClass::Always:
  default:
    return true;
  }
}

static inline VisibilityClass visibilityClassForTypeId(uint8_t typeId) {
  if (typeId >= 1 && typeId <= 5)
    return VisibilityClass::MajorRoad;
  if (map_profile_protocol::isServiceRoadTypeId(typeId))
    return VisibilityClass::ServiceRoad;
  if (map_profile_protocol::isLocalStreetTypeId(typeId))
    return VisibilityClass::LocalStreet;
  if (map_profile_protocol::isTrackTypeId(typeId))
    return VisibilityClass::Track;
  if (map_profile_protocol::isPathTypeId(typeId))
    return VisibilityClass::Path;
  if (typeId >= 100 && typeId < 150)
    return VisibilityClass::Building;
  if (typeId == 152 || typeId == 153)
    return VisibilityClass::Water;
  if (typeId >= 150 && typeId < 200)
    return VisibilityClass::GreenSpace;
  if (typeId == 210)
    return VisibilityClass::Rail;
  if (typeId >= 200)
    return VisibilityClass::OtherArea;
  return VisibilityClass::Always;
}

static inline VisibilityClass legacyPolygonVisibilityClass(uint16_t color) {
  switch (color) {
  case 0xAD55: // grayclear
  case 0xDED6: // apple_building
    return VisibilityClass::Building;
  case 0x9F93: // greenclear
  case 0xCF6E: // greenclear2
  case 0x76EE: // green
  case 0xB713: // apple_park
  case 0xD757: // apple_farm
    return VisibilityClass::GreenSpace;
  case 0x6D3E: // blueclear
  case 0x227E: // blue
  case 0xFFF1: // yellow/beach
  case 0xA6DE: // apple_water
    return VisibilityClass::Water;
  case 0xD69A: // grayclear2
  case 0xC618: // apple_land_gray
    return VisibilityClass::OtherArea;
  default:
    return VisibilityClass::Always;
  }
}

static inline VisibilityClass legacyLineVisibilityClass(uint16_t color,
                                                        uint8_t width) {
  if (color == map_line_style::kRedPathRgb565 || color == 0xAB00 || color == 0xA42B)
    return VisibilityClass::Path;
  if (color == 0x632C && width <= 1)
    return VisibilityClass::Path;
  if ((color == 0xAA1F || color == 0xA6DE) && width <= 2)
    return VisibilityClass::Water;
  if (color == 0x0000 || (color == 0x632C && width >= 2))
    return VisibilityClass::Rail;
  if ((color == 0xFFF1 || color == 0xFF36 || color == 0xFCC2 ||
       color == 0xF567) &&
      width >= 5)
    return VisibilityClass::MajorRoad;
  if (color == 0xFFFF && width >= 3)
    return VisibilityClass::LocalStreet;
  if ((color == 0xFCC2 || color == 0xF567) && width <= 3)
    return VisibilityClass::Path;
  return VisibilityClass::Always;
}

// Helper: Check if a typeId is visible based on detail level and visibilityMask.
// Bits: 0 buildings, 1 green space, 2 paths, 3 major roads, 4 local streets,
// 5 water, 6 rail, 7 other areas, 10 service roads, 11 tracks.
static inline bool isTypeVisible(uint8_t typeId,
                                 const ScreenMapRenderSettings &settings) {
  if (typeId == 0)
    return true; // Unknown types always visible
  return isClassVisible(visibilityClassForTypeId(typeId), settings);
}

static inline uint8_t detailPolygonSizeFloor(uint8_t detailLevel) {
  switch (detailLevel) {
  case 0:
    return 24;
  case 1:
    return 12;
  default:
    return 0;
  }
}

static inline uint8_t effectiveMinPolygonSize(
    const ScreenMapRenderSettings &settings) {
  return std::max(settings.minPolygonSize,
                  detailPolygonSizeFloor(settings.detailLevel));
}

static inline bool isPolygonVisible(uint8_t typeId, uint16_t color,
                                    const ScreenMapRenderSettings &settings) {
  if (typeId != 0)
    return isTypeVisible(typeId, settings);
  return isClassVisible(legacyPolygonVisibilityClass(color), settings);
}

static inline bool isLineVisible(uint8_t typeId, uint16_t color, uint8_t width,
                                 const ScreenMapRenderSettings &settings) {
  if (typeId != 0)
    return isTypeVisible(typeId, settings);
  return isClassVisible(legacyLineVisibilityClass(color, width), settings);
}

static inline bool isRouteOverlayVisible(const MapRenderSettings &settings) {
#if FIRMWARE_DIAGNOSTICS
  if (!isMapGuidanceScreenActive() &&
      (currentMapStyleSettings().visibilityMask & map_terrain::HEIGHT))
    return false;
#endif
  return (settings.navigationOverlayVisibilityMask & (1 << 8)) != 0;
}

static bool movesMapWithRider() {
  return map_profile_protocol::movesMapWithRider(
      board::display::navigationMapMotion, mapNavigationBatterySavingEnabled(),
      panel_video::useFollowCamera(), panel_video::useArrowWindows());
}

static inline bool isCurrentPositionVisible(const MapRenderSettings &settings) {
#if FIRMWARE_DIAGNOSTICS
  if (!isMapGuidanceScreenActive() &&
      (currentMapStyleSettings().visibilityMask & map_terrain::HEIGHT))
    return false;
#endif
  return (settings.navigationOverlayVisibilityMask & (1 << 9)) != 0;
}

static inline bool shouldBoostLineWidth(uint8_t typeId, uint8_t styleWidth) {
  if (typeId >= 1 && typeId < 100)
    return true;

  // Older/unknown map blocks may not carry type IDs. In our styles, ordinary
  // roads are 3px or wider, while waterways/rail/coastline are normally 1-2px.
  return typeId == 0 && styleWidth >= 3;
}

static void *bufMapScreen = nullptr;
static void *bufMapTemp = nullptr;
static void *bufMapForeground = nullptr;
static size_t bufMapScreenSize = 0;
static size_t bufMapTempSize = 0;
static size_t bufMapForegroundSize = 0;
static void *bufMapIcon = nullptr;

static bool ensureMapBuffer(void *&buffer, size_t &capacity,
                            size_t requiredSize, const char *name) {
  if (buffer != nullptr && capacity >= requiredSize)
    return true;

  const size_t previousCapacity = capacity;
  void *replacement = heap_caps_malloc(requiredSize, MALLOC_CAP_SPIRAM);
  if (replacement == nullptr) {
    ESP_LOGE(TAG, "MapBuff: %s allocation failed size=%u", name,
             (unsigned)requiredSize);
    return false;
  }
  if (buffer != nullptr)
    heap_caps_free(buffer);
  buffer = replacement;
  capacity = requiredSize;
  ESP_LOGI(TAG, "MapBuff: %s capacity %u -> %u freePsram=%u", name,
           (unsigned)previousCapacity, (unsigned)capacity,
           (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM));
  return true;
}

static bool ensureMapScreenBuffer(size_t requiredSize) {
  return ensureMapBuffer(bufMapScreen, bufMapScreenSize, requiredSize,
                         "screen");
}

// A reservation never changes a live canvas binding. Its destructor rolls
// back each uncommitted replacement independently, including on worker failure.
class MapSurfaceReservation {
public:
  MapSurfaceReservation(void *&slot, size_t &capacity, size_t bytes)
      : slot_(slot), capacity_(capacity), bytes_(bytes) {}
  MapSurfaceReservation(const MapSurfaceReservation &) = delete;
  MapSurfaceReservation &operator=(const MapSurfaceReservation &) = delete;
  ~MapSurfaceReservation() {
    if (replacement_) heap_caps_free(replacement_);
  }
  bool reserve() {
    if (slot_ && capacity_ >= bytes_) return true;
    replacement_ = heap_caps_malloc(bytes_, MALLOC_CAP_SPIRAM);
    return replacement_ != nullptr;
  }
  void commit() {
    if (!replacement_) return;
    if (slot_) heap_caps_free(slot_);
    slot_ = replacement_;
    capacity_ = bytes_;
    replacement_ = nullptr;
  }
private:
  void *&slot_;
  size_t &capacity_;
  size_t bytes_;
  void *replacement_ = nullptr;
};

static size_t rgb565A8BufferSize(uint16_t width, uint16_t height) {
  const uint32_t stride =
      lv_draw_buf_width_to_stride(width, LV_COLOR_FORMAT_RGB565A8);
  return static_cast<size_t>(stride) * height +
         static_cast<size_t>(stride / sizeof(uint16_t)) * height;
}

static bool ensureMapForegroundBuffer(uint16_t width, uint16_t height) {
  return ensureMapBuffer(bufMapForeground, bufMapForegroundSize,
                         rgb565A8BufferSize(width, height), "foreground");
}

static map_surface::Rgb565Surface rgb565SurfaceForCanvas(lv_obj_t *canvas) {
  if (canvas == nullptr)
    return {};
  lv_draw_buf_t *drawBuffer = lv_canvas_get_draw_buf(canvas);
  if (drawBuffer == nullptr || drawBuffer->data == nullptr ||
      drawBuffer->header.cf != LV_COLOR_FORMAT_RGB565)
    return {};
  return {reinterpret_cast<uint16_t *>(drawBuffer->data),
          static_cast<int32_t>(drawBuffer->header.w),
          static_cast<int32_t>(drawBuffer->header.h),
          static_cast<size_t>(drawBuffer->header.stride / sizeof(uint16_t))};
}

static map_surface::LabelSurface labelSurfaceForCanvas(
    lv_obj_t *canvas, const map_surface::Rgb565Surface *contrast = nullptr,
    int32_t contrastOffsetX = 0, int32_t contrastOffsetY = 0) {
  if (canvas == nullptr)
    return {};
  lv_draw_buf_t *drawBuffer = lv_canvas_get_draw_buf(canvas);
  if (drawBuffer == nullptr || drawBuffer->data == nullptr)
    return {};
  const bool transparent = drawBuffer->header.cf == LV_COLOR_FORMAT_RGB565A8;
  if (!transparent && drawBuffer->header.cf != LV_COLOR_FORMAT_RGB565)
    return {};
  map_surface::LabelSurface surface;
  surface.color = {
      reinterpret_cast<uint16_t *>(drawBuffer->data),
      static_cast<int32_t>(drawBuffer->header.w),
      static_cast<int32_t>(drawBuffer->header.h),
      static_cast<size_t>(drawBuffer->header.stride / sizeof(uint16_t))};
  if (transparent) {
    surface.alpha = static_cast<uint8_t *>(drawBuffer->data) +
                    static_cast<size_t>(drawBuffer->header.stride) *
                        drawBuffer->header.h;
    surface.alphaStrideBytes = drawBuffer->header.stride / sizeof(uint16_t);
  }
  surface.contrast = contrast;
  surface.contrastOffsetX = contrastOffsetX;
  surface.contrastOffsetY = contrastOffsetY;
  return surface;
}

static void bindMapForegroundCanvas(lv_obj_t *canvas, uint16_t width,
                                    uint16_t height) {
  lv_canvas_set_buffer(canvas, bufMapForeground, width, height,
                       LV_COLOR_FORMAT_RGB565A8);
  // LVGL 9.2's canvas convenience API records only the RGB565 plane size for
  // RGB565A8. The backing allocation also contains the trailing A8 plane, so
  // retain its real extent for decoders and diagnostics that inspect it.
  lv_draw_buf_t *drawBuffer = lv_canvas_get_draw_buf(canvas);
  if (drawBuffer != nullptr)
    drawBuffer->data_size = rgb565A8BufferSize(width, height);
}

static uint8_t lineClipOutCode(float x, float y, float minX, float minY,
                               float maxX, float maxY) {
  uint8_t code = 0;
  if (x < minX)
    code |= 1;
  else if (x > maxX)
    code |= 2;
  if (y < minY)
    code |= 4;
  else if (y > maxY)
    code |= 8;
  return code;
}

static bool clipLineToRect(int16_t &x1, int16_t &y1, int16_t &x2, int16_t &y2,
                           int32_t minX, int32_t minY, int32_t maxX,
                           int32_t maxY) {
  float fx1 = x1;
  float fy1 = y1;
  float fx2 = x2;
  float fy2 = y2;
  uint8_t code1 = lineClipOutCode(fx1, fy1, minX, minY, maxX, maxY);
  uint8_t code2 = lineClipOutCode(fx2, fy2, minX, minY, maxX, maxY);

  while (true) {
    if ((code1 | code2) == 0) {
      x1 = (int16_t)roundf(fx1);
      y1 = (int16_t)roundf(fy1);
      x2 = (int16_t)roundf(fx2);
      y2 = (int16_t)roundf(fy2);
      return true;
    }

    if ((code1 & code2) != 0)
      return false;

    uint8_t outsideCode = code1 != 0 ? code1 : code2;
    float x = 0;
    float y = 0;

    if (outsideCode & 8) {
      if (fy2 == fy1)
        return false;
      x = fx1 + (fx2 - fx1) * (maxY - fy1) / (fy2 - fy1);
      y = maxY;
    } else if (outsideCode & 4) {
      if (fy2 == fy1)
        return false;
      x = fx1 + (fx2 - fx1) * (minY - fy1) / (fy2 - fy1);
      y = minY;
    } else if (outsideCode & 2) {
      if (fx2 == fx1)
        return false;
      y = fy1 + (fy2 - fy1) * (maxX - fx1) / (fx2 - fx1);
      x = maxX;
    } else {
      if (fx2 == fx1)
        return false;
      y = fy1 + (fy2 - fy1) * (minX - fx1) / (fx2 - fx1);
      x = minX;
    }

    if (outsideCode == code1) {
      fx1 = x;
      fy1 = y;
      code1 = lineClipOutCode(fx1, fy1, minX, minY, maxX, maxY);
    } else {
      fx2 = x;
      fy2 = y;
      code2 = lineClipOutCode(fx2, fy2, minX, minY, maxX, maxY);
    }
  }
}

static uint8_t currentMarkerScale() {
  return (uint8_t)std::min(
      std::max((int)currentMapStyleSettings().positionMarkerScale, 1), 5);
}

static int16_t currentMarkerSize() {
  return navigation_visual_style::POSITION_MARKER_BASE_SIZE *
         currentMarkerScale();
}

static lv_value_precise_t markerCoord(int32_t origin, int16_t size,
                                      int16_t baseCoord) {
  return origin +
         (static_cast<lv_value_precise_t>(baseCoord) * size /
          navigation_visual_style::POSITION_MARKER_BASE_SIZE);
}

static double currentMarkerRotationDegrees = 0.0;

static lv_point_precise_t rotatedMarkerPoint(const lv_area_t &bounds,
                                             int16_t size,
                                             int16_t baseX, int16_t baseY,
                                             double rotationDegrees) {
  constexpr double kDegreesToRadians =
      3.14159265358979323846 / 180.0;
  const double centerX = bounds.x1 + size / 2.0;
  const double centerY = bounds.y1 + size / 2.0;
  const double x = markerCoord(bounds.x1, size, baseX) - centerX;
  const double y = markerCoord(bounds.y1, size, baseY) - centerY;
  const double angle = rotationDegrees * kDegreesToRadians;
  const double cosine = std::cos(angle);
  const double sine = std::sin(angle);
  // Screen Y grows downward, so this positive-angle matrix rotates the
  // north-facing glyph clockwise: heading 90 points east/right.
  return {static_cast<lv_value_precise_t>(
              std::round(centerX + x * cosine - y * sine)),
          static_cast<lv_value_precise_t>(
              std::round(centerY + x * sine + y * cosine))};
}

static void drawNavigationMarker(lv_layer_t *layer, const lv_area_t &bounds,
                                 int16_t size, lv_color_t color,
                                 double rotationDegrees) {
  // Filled Lucide navigation-2 polygon. Render horizontal spans at the final
  // on-screen size because this target's software renderer does not reliably
  // fill LVGL triangle draw tasks. The rounded outline softens the three outer
  // points without magnifying a bitmap.
  const std::array<lv_point_precise_t, 4> points = {
      rotatedMarkerPoint(bounds, size, 24, 4, rotationDegrees),
      rotatedMarkerPoint(bounds, size, 38, 42, rotationDegrees),
      rotatedMarkerPoint(bounds, size, 24, 34, rotationDegrees),
      rotatedMarkerPoint(bounds, size, 10, 42, rotationDegrees)};

  lv_draw_line_dsc_t fill;
  lv_draw_line_dsc_init(&fill);
  fill.color = color;
  fill.opa = LV_OPA_COVER;
  fill.width = 1;

  lv_value_precise_t minimumY = points.front().y;
  lv_value_precise_t maximumY = points.front().y;
  for (const auto &point : points) {
    minimumY = std::min(minimumY, point.y);
    maximumY = std::max(maximumY, point.y);
  }
  for (lv_value_precise_t y = minimumY; y <= maximumY; ++y) {
    std::array<lv_value_precise_t, 4> intersections{};
    size_t count = 0;
    for (size_t index = 0; index < points.size(); ++index) {
      const auto &start = points[index];
      const auto &end = points[(index + 1U) % points.size()];
      if (!((start.y <= y && end.y > y) ||
            (end.y <= y && start.y > y))) {
        continue;
      }
      intersections[count++] = static_cast<lv_value_precise_t>(std::round(
          start.x + static_cast<double>(end.x - start.x) *
                        static_cast<double>(y - start.y) /
                        static_cast<double>(end.y - start.y)));
    }
    std::sort(intersections.begin(), intersections.begin() + count);
    for (size_t index = 1; index < count; index += 2U) {
      fill.p1 = {intersections[index - 1U], y};
      fill.p2 = {intersections[index], y};
      lv_draw_line(layer, &fill);
    }
  }

  lv_draw_line_dsc_t outline;
  lv_draw_line_dsc_init(&outline);
  outline.color = color;
  outline.opa = LV_OPA_COVER;
  outline.width = std::max<int16_t>(
      1, 3 * size / navigation_visual_style::POSITION_MARKER_BASE_SIZE);
  outline.round_start = 1;
  outline.round_end = 1;

  for (size_t index = 0; index < points.size(); ++index) {
    outline.p1 = points[index];
    outline.p2 = points[(index + 1U) % points.size()];
    lv_draw_line(layer, &outline);
  }
}

static void drawPositionDotMarker(lv_layer_t *layer, const lv_area_t &bounds,
                                  int16_t size, lv_color_t color) {
  const int32_t diameter = size / 3;
  const int32_t centerX = bounds.x1 + size / 2;
  const int32_t centerY = bounds.y1 + size / 2;
  lv_area_t dotBounds = {centerX - diameter / 2, centerY - diameter / 2,
                         centerX + diameter / 2 - 1,
                         centerY + diameter / 2 - 1};

  lv_draw_rect_dsc_t dot;
  lv_draw_rect_dsc_init(&dot);
  dot.bg_color = color;
  dot.bg_opa = LV_OPA_COVER;
  dot.radius = LV_RADIUS_CIRCLE;
  lv_draw_rect(layer, &dot, &dotBounds);
}

static void drawCurrentPositionMarker(lv_event_t *event) {
  lv_obj_t *marker = static_cast<lv_obj_t *>(lv_event_get_target(event));
  lv_layer_t *layer = lv_event_get_layer(event);
  if (!marker || !layer)
    return;

  lv_area_t bounds;
  lv_obj_get_coords(marker, &bounds);
  const int16_t size = lv_obj_get_width(marker);
  const lv_color_t color =
      lv_color_hex(navigation_visual_style::ROUTE_BLUE_RGB888);
  if constexpr (board::display::monochrome) {
    // A white backing keeps the black marker distinguishable over black roads.
    lv_draw_rect_dsc_t backing;
    lv_draw_rect_dsc_init(&backing);
    backing.bg_color = lv_color_white();
    backing.bg_opa = LV_OPA_COVER;
    backing.radius = LV_RADIUS_CIRCLE;
    lv_draw_rect(layer, &backing, &bounds);
  }

  if (routeOverlay.hasRoute() || hasCurrentNavigationData()) {
    drawNavigationMarker(layer, bounds, size, color,
                         currentMarkerRotationDegrees);
  } else {
    drawPositionDotMarker(layer, bounds, size, color);
  }
}

static void updateCurrentPositionMarker(lv_obj_t *marker,
                                        double rotationDegrees = 0.0,
                                        bool force = false) {
  if (!marker)
    return;

  static bool hasLastShape = false;
  static bool lastWasNavigating = false;
  static uint8_t lastScale = 0;
  static int16_t lastRotationTenths = 0;

  const bool isNavigating =
      routeOverlay.hasRoute() || hasCurrentNavigationData();
  const bool fresh = gps_input_freshness::presentationSample(
      gps.presentationSample, bleNavServer.getDebugStats().gpsSource).fresh(millis());
  const lv_opa_t opacity = fresh ? LV_OPA_COVER : LV_OPA_50;
  if (lv_obj_get_style_opa(marker, LV_PART_MAIN) != opacity)
    lv_obj_set_style_opa(marker, opacity, 0);
  const uint8_t scale = currentMarkerScale();
  const int16_t rotationTenths = static_cast<int16_t>(
      std::round(map_presentation::normalizeDegrees(rotationDegrees) * 10.0));
  if (!force && hasLastShape && lastWasNavigating == isNavigating &&
      lastScale == scale &&
      (!isNavigating || lastRotationTenths == rotationTenths)) {
    return;
  }

  currentMarkerRotationDegrees = rotationTenths / 10.0;
  const int16_t size = currentMarkerSize();
  lv_obj_set_size(marker, size, size);
  lv_obj_invalidate(marker);
  hasLastShape = true;
  lastWasNavigating = isNavigating;
  lastScale = scale;
  lastRotationTenths = rotationTenths;
  log_i("Position marker updated: %s scale=%u",
        isNavigating ? "navigation arrow" : "location dot", scale);
}

static int16_t mapAnchorXForWidth(uint16_t width) {
  return gui_layout::mapAnchorX(width);
}

static int16_t mapAnchorYForHeight(uint16_t height) {
  return gui_layout::mapAnchorY(height);
}

static map_drag_preview::CanvasExtent canvasExtent(
    lv_obj_t *canvas, uint16_t fallbackWidth, uint16_t fallbackHeight) {
  const lv_draw_buf_t *drawBuffer =
      canvas != nullptr ? lv_canvas_get_draw_buf(canvas) : nullptr;
  if (drawBuffer == nullptr)
    return {fallbackWidth, fallbackHeight};
  return {static_cast<uint16_t>(drawBuffer->header.w),
          static_cast<uint16_t>(drawBuffer->header.h)};
}

// Where LVGL puts the first pixel of a center-aligned child of that extent.
static int32_t centerAlignedOrigin(int32_t containerExtent, int32_t extent) {
  return containerExtent / 2 - extent / 2;
}

static void setPinchCanvasScale(void *object, int32_t scale) {
  lv_image_set_scale(static_cast<lv_obj_t *>(object),
                     static_cast<uint32_t>(scale));
}

static void completePinchCanvasSettlement(lv_anim_t *animation) {
  auto *canvas = static_cast<lv_obj_t *>(animation->var);
  if (canvas != nullptr) {
    // The render-ahead presenter owns the image pivot. Resetting it here runs
    // after publication has already installed the live map transform and can
    // leave the settled frame rotating around the top-left corner. Animation
    // completion owns only the temporary scale.
    lv_image_set_scale(canvas, LV_SCALE_NONE);
    lv_obj_invalidate(canvas);
  }
}

#ifdef WAVESHARE_TOUCH_DIAGNOSTICS
static void recordPinchPreviewFrame(bool reset = false) {
  static uint32_t intervals[64] = {};
  static uint8_t intervalCount = 0;
  static uint32_t lastFrameMs = 0;
  static uint32_t lastReportMs = 0;
  const uint32_t now = millis();
  if (reset) {
    intervalCount = 0;
    lastFrameMs = 0;
    lastReportMs = now;
    return;
  }
  if (lastFrameMs != 0) {
    intervals[intervalCount++] = now - lastFrameMs;
  }
  lastFrameMs = now;
  if (intervalCount < 64 && now - lastReportMs < 1000) {
    return;
  }
  if (intervalCount == 0) {
    return;
  }
  uint32_t sorted[64] = {};
  memcpy(sorted, intervals, intervalCount * sizeof(uint32_t));
  std::sort(sorted, sorted + intervalCount);
  const uint8_t medianIndex = intervalCount / 2;
  const uint8_t p95Index = static_cast<uint8_t>(
      std::min<uint16_t>(intervalCount - 1,
                         (static_cast<uint16_t>(intervalCount) * 95 + 99) /
                                 100 -
                             1));
  Serial.printf(
      "Pinch diagnostic: frames=%u median_ms=%lu p95_ms=%lu "
      "free_psram=%u largest_psram=%u\n",
      intervalCount, static_cast<unsigned long>(sorted[medianIndex]),
      static_cast<unsigned long>(sorted[p95Index]),
      heap_caps_get_free_size(MALLOC_CAP_SPIRAM),
      heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM));
  intervalCount = 0;
  lastReportMs = now;
}
#endif

extern Point16::Point16(char *coordsPair) {
  char *next;
  x = (int16_t)round(strtod(
      coordsPair, &next)); // 1st coord // TODO: change by strtol and test
  y = (int16_t)round(strtod(++next, NULL)); // 2nd coord
}

bool BBox::containsPoint(const Point32 p) const {
  return p.x >= min.x && p.x <= max.x && p.y >= min.y && p.y <= max.y;
}

bool BBox::intersects(const BBox b) const {
  if (b.min.x > max.x || b.max.x < min.x || b.min.y > max.y || b.max.y < min.y)
    return false;
  return true;
}

/**
 * @brief Map Class constructor
 *
 */
Maps::Maps() {}

// Render Map Private section

#ifndef TFT_BLACK
#define TFT_BLACK 0x0000
#endif
#ifndef TFT_WHITE
#define TFT_WHITE 0xFFFF
#endif
#ifndef TFT_BLUE
#define TFT_BLUE 0x001F
#endif
#ifndef TFT_RED
#define TFT_RED 0xF800
#endif
#ifndef TFT_LIGHTGREY
#define TFT_LIGHTGREY 0xC618
#endif
// Map canvas background: white on a monochrome panel, black elsewhere.
static constexpr uint16_t kMapBackgroundColor =
    board::display::monochrome ? 0xFFFF : 0x0000;

// A monochrome panel has its own line and hatch drawing and no palette.
static_assert(!board::display::monochrome ||
                  !map_visual_style::kBuildStyle.occludedRoute(),
              "Route occlusion needs a color panel");
static constexpr map_visual_style::Style
mapVisualStyle(renderer_tuning::Profile profile, bool show3DDetails = true) {
  return board::display::monochrome ? map_visual_style::Style{}
                                    : map_visual_style::forProfile(profile, show3DDetails);
}
// What shows beside a map frame that is being pinched.
static constexpr uint32_t mapBackdropRgb888(renderer_tuning::Profile profile) {
  const auto visual = mapVisualStyle(profile);
  return visual.enhancedPalette()
             ? map_visual_palette::forTheme(visual.theme).landRgb888
             : kMapBackgroundColor;
}

// Vector Map Private section

/**
 * @brief Get pixel Y position from OpenStreetMap Vector map latitude
 *
 * @param lat -> latitude
 * @return Y position
 */
double Maps::lat2y(double lat) {
  return log(tan(DEG2RAD(lat) / 2 + M_PI / 4)) * EARTH_RADIUS;
}

/**
 * @brief Get pixel X position from OpenStreetMap Vector map longitude
 *
 * @param lon -> longitude
 * @return X position
 */
double Maps::lon2x(double lon) { return DEG2RAD(lon) * EARTH_RADIUS; }

/**
 * @brief Get longitude from X position in Vector Map (Mercator projection)
 *
 * @param x -> X position
 * @return longitude
 */
double Maps::mercatorX2lon(double x) {
  return (x / EARTH_RADIUS) * (180.0 / M_PI);
}

/**
 * @brief Get latitude from Y position in Vector Map (Mercator projection)
 *
 * @param y -> Y position
 * @return latitude
 */
double Maps::mercatorY2lat(double y) {
  return (atan(sinh(y / EARTH_RADIUS))) * (180.0 / M_PI);
}

/**
 * @brief Points to screen coordinates
 *
 * @param pxy
 * @param screenCenterxy
 * @return int16_t
 */
int16_t Maps::toScreenCoord(const int32_t pxy, const int32_t screenCenterxy) {
  int16_t result =
      round((double)(pxy - screenCenterxy) *
            map_transform::worldToScreenScale(zoom)) +
                   (double)Maps::mapScrWidth / 2;
  return result;
}

/**
 * @brief Returns int16 or 0 if empty
 *
 * @param file
 * @return int16_t
 */
int16_t Maps::parseInt16(char *file) {
  char *start = file + Maps::idx;
  char *end = nullptr;
  const long parsed = std::strtol(start, &end, 10);
  if (end == start || parsed < std::numeric_limits<int16_t>::min() ||
      parsed > std::numeric_limits<int16_t>::max()) {
    ESP_LOGE(TAG, "parseInt16 invalid value at offset %u", Maps::idx);
    return 0;
  }
  const char delimiter = *end;
  if (delimiter != ';' && delimiter != ',' && delimiter != '\n') {
    ESP_LOGE(TAG, "parseInt16 invalid delimiter: %c %i", delimiter,
             delimiter);
    return 0;
  }
  Maps::idx = static_cast<uint32_t>(end - file + 1);
  return static_cast<int16_t>(parsed);
}

/**
 * @brief Returns the string until terminator char or newline. The terminator
 * character is not included but consumed from stream.
 *
 * @param file
 * @param terminator
 * @param str
 */
void Maps::parseStrUntil(char *file, char terminator, char *str) {
  uint8_t i;
  char c;
  i = 0;
  c = file[Maps::idx];
  while (c != terminator && c != '\n') {
    assert(i < 29);
    str[i] = c;
    Maps::idx++;
    i++;
    c = file[Maps::idx];
  }
  str[i] = '\0';
  Maps::idx++;
}

/**
 * @brief Parse vector file to coords
 *
 * @param file
 * @param points
 */
bool Maps::parseCoords(char *file,
                       std::vector<Point16, PsramAllocator<Point16>> &points) {
  char str[30];
  assert(points.size() == 0);
  Point16 point;
  while (true) {
    if ((points.size() & 0x1F) == 0 &&
        shouldCancelMapRenderWork()) {
      return false;
    }
    try {
      parseStrUntil(file, ',', str);
      if (str[0] == '\0')
        break;
      point.x = (int16_t)std::stoi(str);
      parseStrUntil(file, ';', str);
      assert(str[0] != '\0');
      point.y = (int16_t)std::stoi(str);
    } catch (std::invalid_argument) {
      ESP_LOGE(TAG, "parseCoords invalid_argument: %s", str);
    } catch (std::out_of_range) {
      ESP_LOGE(TAG, "parseCoords out_of_range: %s", str);
    }
    points.push_back(point);
  }
  return true;
}

/**
 * @brief Parse Mapbox
 *
 * @param str
 * @return BBox
 */
BBox Maps::parseBbox(String str) {
  char *next;
  int32_t x1 = (int32_t)strtol(str.c_str(), &next, 10);
  int32_t y1 = (int32_t)strtol(++next, &next, 10);
  int32_t x2 = (int32_t)strtol(++next, &next, 10);
  int32_t y2 = (int32_t)strtol(++next, NULL, 10);
  return BBox(Point32(x1, y1), Point32(x2, y2));
}

/**
 * @brief Read vector map file to memory block
 *
 * @param fileName
 * @return MapBlock*
 */
uint32_t Maps::MapBlock::BuildingPage::keyAt(size_t index) const {
  return records.empty()
             ? map_building_pages::sourceKey(page + 1U, static_cast<uint32_t>(index))
             : map_building_pages::sourceKey(0U, records[index]);
}

bool Maps::MapBlock::hasResidentPage(uint16_t page) const {
  return std::any_of(residentBuildingPages.begin(), residentBuildingPages.end(),
                     [page](const auto &resident) { return resident->page == page; });
}

std::optional<map_building_block::PackedBuilding>
Maps::MapBlock::building(uint32_t key) const {
  const uint32_t source = map_building_pages::sourceOf(key);
  const uint32_t record = map_building_pages::recordOf(key);
  for (const auto &page : residentBuildingPages) {
    if (source != 0) {
      if (page->page + 1U == source && record < page->data.size())
        return page->data[record];
      continue;
    }
    const auto found =
        std::lower_bound(page->records.begin(), page->records.end(), record);
    if (found != page->records.end() && *found == record)
      return page->data[static_cast<size_t>(found - page->records.begin())];
  }
  return std::nullopt;
}

void Maps::readBuildingPageDirectory(MapBlock *block,
                                     const std::string &basePath) {
#if MAP_BUILDING_PAGES_RUNTIME_ENABLED
  if (block == nullptr || block->formatVersion < 4 ||
      !block->buildingPageDirectory.empty())
    return;
  const std::string path = basePath + ".fmd";
  const int fd = ::open(path.c_str(), O_RDONLY);
  if (fd < 0)
    return;
  struct FileGuard {
    int fd;
    ~FileGuard() { ::close(fd); }
  } guard{fd};
  struct stat info{};
  if (::fstat(fd, &info) != 0 || info.st_size <= 0 ||
      static_cast<uint64_t>(info.st_size) > map_building_pages::kMaximumFileBytes) {
    ESP_LOGE(TAG, "Building pages size is outside reader limits: %s", path.c_str());
    return;
  }
  const size_t fileBytes = static_cast<size_t>(info.st_size);
  try {
    uint8_t header[map_building_pages::kHeaderBytes];
    if (::read(fd, header, sizeof(header)) != static_cast<ssize_t>(sizeof(header)))
      return;
    const uint16_t count =
        map_building_pages::pageCount(header, sizeof(header), fileBytes);
    if (count == 0) {
      ESP_LOGE(TAG, "Building pages header is invalid: %s", path.c_str());
      return;
    }
    const size_t directoryBytes = map_building_pages::kHeaderBytes +
                                  map_building_pages::kEntryBytes * count;
    MapBuildingVector<uint8_t> directory(directoryBytes);
    std::memcpy(directory.data(), header, sizeof(header));
    size_t received = sizeof(header);
    while (received < directoryBytes) {
      const ssize_t chunk = ::read(fd, directory.data() + received,
                                   directoryBytes - received);
      if (chunk <= 0)
        return;
      received += static_cast<size_t>(chunk);
    }
    map_building_pages::Directory parsed;
    if (!map_building_pages::parseDirectory(directory.data(), directory.size(),
                                            fileBytes, parsed)) {
      ESP_LOGE(TAG, "Building pages directory is invalid: %s", path.c_str());
      return;
    }
    block->buildingPageDirectory.reserve(parsed.pages.size());
    for (const auto &entry : parsed.pages)
      block->buildingPageDirectory.push_back(
          {entry, entry.length, 0, map_building_pages::kNoBand});
    block->buildingPagesPath = path;
    MAPIO_LOG("MAPIO: building-pages file=%s pages=%u records=%u bytes=%u\n",
              path.c_str(), (unsigned)block->buildingPageDirectory.size(),
              (unsigned)parsed.records, (unsigned)fileBytes);
  } catch (const std::bad_alloc &) {
    block->buildingPageDirectory.clear();
    block->buildingPagesPath.clear();
  }
#else
  (void)block;
  (void)basePath;
#endif
}

// Staging for map file reads. ESP32-S3 SDMMC cannot DMA into PSRAM: an
// internal buffer lets FatFs read contiguous sectors in one transfer. Falls
// back to PSRAM when internal memory is short.
struct Maps::MapReadBuffer {
  explicit MapReadBuffer([[maybe_unused]] size_t expectedBytes) {
#if defined(ARDUINO) && defined(BOARD_HAS_PSRAM)
    constexpr size_t kDmaBytes = 8U * 1024U;
    if (expectedBytes >= kDmaBytes &&
        storage.storageBackend() == StorageBackend::NativeSdmmc) {
      bytes.reset(static_cast<char *>(heap_caps_aligned_alloc(
          32, kDmaBytes, MALLOC_CAP_INTERNAL | MALLOC_CAP_DMA)));
      if (bytes) {
        size = kDmaBytes;
        dma = true;
        return;
      }
    }
#endif
    size = 16U * 1024U;
#ifdef BOARD_HAS_PSRAM
    bytes.reset(static_cast<char *>(heap_caps_malloc(size, MALLOC_CAP_SPIRAM)));
#else
    bytes.reset(static_cast<char *>(malloc(size)));
#endif
    if (!bytes)
      throw std::bad_alloc();
  }
  MapFile bytes{nullptr, &free};
  size_t size = 0;
  bool dma = false;
};

bool Maps::refreshBuildingPages(const BBox &bbox, MemCache &memCache) {
  // Pages whose bounds reach the view, widened by a quarter of its larger
  // side for extruded walls and the perspective shift, are candidates. The
  // nearest prefix that fits the budget stays resident; everything else is
  // released before anything new is read, so the budget holds at all times.
  const double width = static_cast<double>(bbox.max.x) - bbox.min.x;
  const double height = static_cast<double>(bbox.max.y) - bbox.min.y;
  const double margin = std::max(width, height) * 0.25;
  const double minX = bbox.min.x - margin;
  const double minY = bbox.min.y - margin;
  const double maxX = bbox.max.x + margin;
  const double maxY = bbox.max.y + margin;
  const double focusX = (static_cast<double>(bbox.min.x) + bbox.max.x) * 0.5;
  const double focusY = (static_cast<double>(bbox.min.y) + bbox.max.y) * 0.5;
  MapBuildingVector<map_building_pages::ResidencyCandidate> candidates;
  MapBuildingVector<MapBlock *> owners;
  for (MapBlock *block : memCache.blocks) {
    if (block == nullptr || !block->inView || block->buildingPageDirectory.empty())
      continue;
    const auto &pages = block->buildingPageDirectory;
    for (size_t page = 0; page < pages.size(); ++page) {
      const auto &entry = pages[page].entry;
      const double pageMinX = static_cast<double>(block->offset.x) + entry.minX;
      const double pageMinY = static_cast<double>(block->offset.y) + entry.minY;
      const double pageMaxX = static_cast<double>(block->offset.x) + entry.maxX;
      const double pageMaxY = static_cast<double>(block->offset.y) + entry.maxY;
      if (pageMaxX < minX || pageMinX > maxX || pageMaxY < minY || pageMinY > maxY)
        continue;
      candidates.push_back({map_building_pages::distanceSquaredToBounds(
                                focusX, focusY, pageMinX, pageMinY, pageMaxX, pageMaxY),
                            block->offset.x, block->offset.y,
                            static_cast<uint16_t>(page), pages[page].residentBytes});
      owners.push_back(block);
    }
  }
  const auto chosen = map_building_pages::selectResident(
      candidates, map_building_pages::kResidentBudgetBytes);
  const auto wanted = [&](const MapBlock *block, uint16_t page) {
    for (size_t index : chosen) {
      if (owners[index] == block && candidates[index].page == page)
        return true;
    }
    return false;
  };
  size_t released = 0;
  for (MapBlock *block : memCache.blocks) {
    if (block == nullptr)
      continue;
    auto &resident = block->residentBuildingPages;
    const size_t before = resident.size();
    resident.erase(std::remove_if(resident.begin(), resident.end(),
                                  [&](const auto &page) {
                                    return !page || !wanted(block, page->page);
                                  }),
                   resident.end());
    released += before - resident.size();
  }
  const auto freeBytes = [] { return heap_caps_get_free_size(MALLOC_CAP_SPIRAM); };
  const auto fits = [&](size_t length) {
    return map_building_pages::pageFitsMemory(
        freeBytes(), heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM), length);
  };
  // Cached blocks outside the view only save a later read; buildings in the
  // view come first.
  const auto makeRoom = [&](size_t length) {
    for (auto it = memCache.blocks.begin(); !fits(length) && it != memCache.blocks.end();) {
      if (*it == nullptr || (*it)->inView) {
        ++it;
        continue;
      }
      delete *it;
      it = memCache.blocks.erase(it);
    }
    cachedBlockCount.store(memCache.blocks.size(), std::memory_order_release);
    return fits(length);
  };
  // Blocks loaded for this view may have used the drawing headroom: give up
  // the farthest pages first.
  if (!chosen.empty() && !makeRoom(0)) {
    for (size_t slot = chosen.size(); slot-- > 0 && !fits(0);) {
      auto &resident = owners[chosen[slot]]->residentBuildingPages;
      const auto page = std::find_if(resident.begin(), resident.end(), [&](const auto &entry) {
        return entry->page == candidates[chosen[slot]].page;
      });
      if (page != resident.end()) {
        resident.erase(page);
        ++released;
      }
    }
  }
  size_t loaded = 0;
  size_t rejected = 0;
  std::unique_ptr<MapReadBuffer> staging;
  MapBuildingVector<uint8_t> run;
  struct OpenFile {
    const MapBlock *block = nullptr;
    int fd = -1;
    ~OpenFile() { close(); }
    void close() {
      if (fd >= 0)
        ::close(fd);
      fd = -1;
      block = nullptr;
    }
  } file;
  const auto readRange = [&](uint32_t offset, char *destination, size_t length) {
    if (!staging)
      staging = std::make_unique<MapReadBuffer>(length);
    if (::lseek(file.fd, static_cast<off_t>(offset), SEEK_SET) != static_cast<off_t>(offset))
      return false;
    for (size_t received = 0; received < length;) {
      if (shouldCancelMapRenderWork())
        return false;
      const ssize_t chunk = ::read(file.fd, staging->bytes.get(),
                                   std::min(length - received, staging->size));
      if (chunk <= 0)
        return false;
      std::memcpy(destination + received, staging->bytes.get(), static_cast<size_t>(chunk));
      received += static_cast<size_t>(chunk);
    }
    return true;
  };
  try {
    for (size_t index : chosen) {
      if (shouldCancelMapRenderWork())
        return false;
      MapBlock *block = owners[index];
      if (block->hasResidentPage(candidates[index].page))
        continue;
      if (!mapFilesAvailable()) {
        ++rejected; // As for a missing block, without opening any file.
        break;
      }
      const auto &wantedPage = block->buildingPageDirectory[candidates[index].page];
      const bool banded = wantedPage.band != map_building_pages::kNoBand;
      if (!makeRoom(wantedPage.residentBytes + (banded ? wantedPage.entry.length : 0U))) {
        ++rejected;
        break;
      }
      if (file.block != block) {
        file.close();
        file.fd = ::open(block->buildingPagesPath.c_str(), O_RDONLY);
        if (file.fd < 0) {
          ++rejected;
          continue;
        }
        file.block = block;
      }
      if (banded) {
        run.resize(wantedPage.entry.length);
        if (!readRange(wantedPage.entry.offset, reinterpret_cast<char *>(run.data()),
                       run.size())) {
          if (shouldCancelMapRenderWork())
            return false;
          ++rejected;
          continue;
        }
      }
      // One read of a run serves every band of it that this view wants.
      for (size_t sibling : chosen) {
        const uint16_t page = candidates[sibling].page;
        if (sibling != index &&
            (!banded || owners[sibling] != block ||
             block->buildingPageDirectory[page].entry.offset != wantedPage.entry.offset ||
             block->hasResidentPage(page)))
          continue;
        const auto &stored = block->buildingPageDirectory[page];
        if (!makeRoom(stored.residentBytes)) {
          ++rejected;
          continue;
        }
#ifdef BOARD_HAS_PSRAM
        MapFile bytes(static_cast<char *>(heap_caps_malloc(stored.residentBytes,
                                                           MALLOC_CAP_SPIRAM)), &free);
#else
        MapFile bytes(static_cast<char *>(malloc(stored.residentBytes)), &free);
#endif
        if (!bytes)
          throw std::bad_alloc();
        auto resident = std::make_unique<MapBlock::BuildingPage>();
        resident->page = page;
        auto *section = reinterpret_cast<uint8_t *>(bytes.get());
        const bool valid =
            banded ? map_block_stream::extractPage(run.data(), run.size(), stored, section,
                                                   resident->records)
                   : readRange(stored.entry.offset, bytes.get(), stored.residentBytes) &&
                         map_building_pages::validatePage(section, stored.residentBytes,
                                                          stored.entry);
        if (!valid || !resident->data.indexSection(section, stored.residentBytes,
                                                   shouldCancelMapRenderWork)) {
          if (shouldCancelMapRenderWork())
            return false;
          ESP_LOGE(TAG, "Building page %u is unreadable or invalid: %s",
                   (unsigned)page, block->buildingPagesPath.c_str());
          ++rejected;
          continue;
        }
        resident->bytes = std::move(bytes);
        block->residentBuildingPages.push_back(std::move(resident));
        ++loaded;
      }
    }
  } catch (const std::bad_alloc &) {
    // The map is complete without the remaining buildings.
    ++rejected;
  }
  if (loaded != 0 || released != 0 || rejected != 0) {
    MAPIO_LOG("MAPIO: building-pages candidates=%u resident=%u loaded=%u "
              "released=%u rejected=%u\n",
              (unsigned)candidates.size(), (unsigned)chosen.size(),
              (unsigned)loaded, (unsigned)released, (unsigned)rejected);
  }
  return true;
}

Maps::MapBlock *Maps::readMapBlock(String fileName) {
  if (!fileName.length()) throw std::bad_alloc();
  ESP_LOGI(TAG, "readMapBlock: %s", fileName.c_str());
  char str[30];
  std::unique_ptr<MapBlock> blockOwner(new MapBlock());
  MapBlock *mblock = blockOwner.get();
  if (!mapFilesAvailable()) {
    mblock->readCode = map_probe_diagnostics::Code::RootUnavailable;
    return blockOwner.release();
  }
  const uint32_t blockStartMs = MAPIO_TIME_MS();

  // Try Binary first (.fmb) then ASCII (.fmp)
  std::string filePath = fileName.c_str() + std::string(".fmb");
  bool isBinary = true;

  if (onMapRenderWorkerTask()) {
    runtime_watchdog_diagnostics::notePhase(
        runtime_watchdog_diagnostics::Role::MapRender,
        runtime_watchdog_diagnostics::Phase::MapBlockIo,
        gMapRenderActiveSequence.load(std::memory_order_relaxed));
  }

  const uint32_t openStartMs = MAPIO_TIME_MS();
  int fd = ::open(filePath.c_str(), O_RDONLY);
  bool bothMissing = false;
  if (fd < 0) {
    // Capture errno before constructing the fallback path or logging. A
    // missing legacy file must not mask a binary file's I/O failure.
    const bool binaryMissing = errno == ENOENT;
    filePath = fileName.c_str() + std::string(".fmp");
    isBinary = false;
    fd = ::open(filePath.c_str(), O_RDONLY);
    bothMissing = fd < 0 && binaryMissing && errno == ENOENT;
  }
  const uint32_t openMs = MAPIO_TIME_MS() - openStartMs;

  if (fd < 0) {
    if (!bothMissing)
      ESP_LOGE(TAG, "Failed to open file: %s", filePath.c_str());
    MAPIO_LOG("MAPIO: block-open ok=0 base=%s openMs=%lu\n", fileName.c_str(),
              (unsigned long)openMs);
    mblock->readCode = bothMissing ? map_probe_diagnostics::Code::BlockNotFound
                                   : map_probe_diagnostics::Code::BlockOpenFailed;
    return blockOwner.release();
  } else {
    ESP_LOGI(TAG, "Loading %s (%s)", filePath.c_str(),
             isBinary ? "Binary" : "ASCII");
    // Get file size
    struct stat st;
    const uint32_t statStartMs = MAPIO_TIME_MS();
    if (fstat(fd, &st) != 0) {
      ESP_LOGE(TAG, "Failed to get file size: %s", filePath.c_str());
      ::close(fd);
      MAPIO_LOG("MAPIO: block-stat ok=0 file=%s openMs=%lu statMs=%lu\n",
                filePath.c_str(), (unsigned long)openMs,
                (unsigned long)(MAPIO_TIME_MS() - statStartMs));
      mblock->inView = false;
      return blockOwner.release();
    }
    const uint32_t statMs = MAPIO_TIME_MS() - statStartMs;
    size_t fileSize = st.st_size;
    if (fileSize == 0 || fileSize > map_block_format::kMaximumBlockBytes) {
      ESP_LOGE(TAG, "Map block size is outside renderer limits: %u bytes",
               (unsigned)fileSize);
      ::close(fd);
      mblock->inView = false;
      return blockOwner.release();
    }

    struct FileGuard {
      int fd;
      ~FileGuard() { ::close(fd); }
    } fileGuard{fd};

    if (isBinary) {
      const uint32_t binaryStartMs = MAPIO_TIME_MS();
      uint32_t readMs = 0;
      blockOwner.reset(readMapBlockBinary(fd, fileSize, filePath, readMs));
      mblock = blockOwner.get();
      if (mblock->readCode != map_probe_diagnostics::Code::Ok)
        return blockOwner.release();
      // A paged block keeps its buildings in the FMD1 sidecar; only its
      // directory is read now, pages follow the view.
      readBuildingPageDirectory(mblock, fileName.c_str());
#if FIRMWARE_DIAGNOSTICS
      // Optional terrain rasters use separate bounded PSRAM allocations.
      // Terrain profile 1 maps contain only the coarse FME1 grid.
      const auto loadTerrainRaster = [&](const char *extension, auto &raster) {
        using Raster = typename std::decay_t<decltype(raster)>::value_type;
        try {
          const std::string path = std::string(fileName.c_str()) + extension;
          const int fd = ::open(path.c_str(), O_RDONLY);
          if (fd < 0)
            return false;
          struct FileGuard {
            int fd;
            ~FileGuard() { ::close(fd); }
          } guard{fd};
          struct stat info{};
          if (::fstat(fd, &info) != 0 ||
              info.st_size != static_cast<off_t>(Raster::wireBytes))
            return false;
          std::vector<uint8_t, PsramAllocator<uint8_t>> bytes(Raster::wireBytes);
          raster.resize(1);
          if (map_terrain::loadGrid(bytes.data(), raster.front(),
                  [&](uint8_t *out, size_t count) { return ::read(fd, out, count); },
                  [] { return shouldCancelMapRenderWork(); }) ==
              map_terrain::LoadResult::Complete)
            return true;
        } catch (const std::bad_alloc &) {
          // Keep the usable map and any already decoded coarse terrain.
        }
        std::decay_t<decltype(raster)>{}.swap(raster);
        return false;
      };
      if (mblock && loadTerrainRaster(".fme", mblock->terrain) &&
          loadTerrainRaster(".fmh", mblock->fineShade)) {
        const auto &coarse = mblock->terrain.front();
        const auto &fine = mblock->fineShade.front();
        if (fine.bx != coarse.bx || fine.by != coarse.by)
          decltype(mblock->fineShade){}.swap(mblock->fineShade);
      }
#endif
      if (shouldCancelMapRenderWork()) {
        mblock->readCode = map_probe_diagnostics::Code::Cancelled;
        return blockOwner.release();
      }
      const uint32_t parseGridMs = MAPIO_TIME_MS() - binaryStartMs - readMs;
#if DEVICE_REMOTE_DEBUG
      if (onMapRenderWorkerTask()) {
        Serial.printf("COLDBLOCK frame=%lu bytes=%u readMs=%lu "
                      "parseGridMs=%lu totalMs=%lu ok=%u\n",
                      (unsigned long)gMapRenderActiveSequence.load(std::memory_order_relaxed),
                      (unsigned)fileSize, (unsigned long)readMs,
                      (unsigned long)parseGridMs,
                      (unsigned long)(MAPIO_TIME_MS() - blockStartMs),
                      mblock->readCode == map_probe_diagnostics::Code::Ok ? 1U : 0U);
      }
#endif
      MAPIO_LOG("MAPIO: block ok=1 file=%s format=binary size=%u "
                "openMs=%lu statMs=%lu readMs=%lu parseGridMs=%lu "
                "totalMs=%lu polygons=%u lines=%u\n",
                filePath.c_str(), (unsigned)fileSize, (unsigned long)openMs,
                (unsigned long)statMs, (unsigned long)readMs,
                (unsigned long)parseGridMs,
                (unsigned long)(MAPIO_TIME_MS() - blockStartMs),
                (unsigned)mblock->polygonCount(),
                (unsigned)mblock->polylineCount());
      return blockOwner.release();
    }

    MapReadBuffer staging(fileSize);
#ifdef BOARD_HAS_PSRAM
    char *file = (char *)heap_caps_malloc(fileSize + 1, MALLOC_CAP_SPIRAM);
#else
    char *file = (char *)malloc(fileSize + 1);
#endif
    std::unique_ptr<char, decltype(&free)> fileOwner(file, &free);
    if (!file) {
      ESP_LOGE(TAG, "Map file requires %u contiguous bytes",
               (unsigned)(fileSize + 1));
      throw std::bad_alloc();
    }
    const uint32_t readStartMs = MAPIO_TIME_MS();
    size_t bytesRead = 0;
    while (bytesRead < fileSize) {
      if (shouldCancelMapRenderWork()) {
        mblock->readCode = map_probe_diagnostics::Code::Cancelled;
        return blockOwner.release();
      }
      const ssize_t chunkRead = ::read(fd, staging.bytes.get(),
                                       std::min(fileSize - bytesRead, staging.size));
      if (chunkRead <= 0)
        break;
      std::memcpy(file + bytesRead, staging.bytes.get(), static_cast<size_t>(chunkRead));
      bytesRead += static_cast<size_t>(chunkRead);
    }
    const uint32_t readMs = MAPIO_TIME_MS() - readStartMs;
    if (bytesRead != fileSize) {
      ESP_LOGE(TAG, "Failed to read file completely: got %u of %u bytes",
               (unsigned)bytesRead, (unsigned)fileSize);
      MAPIO_LOG("MAPIO: block-read ok=0 file=%s size=%u got=%u "
                "openMs=%lu statMs=%lu readMs=%lu\n",
                filePath.c_str(), (unsigned)fileSize, (unsigned)bytesRead,
                (unsigned long)openMs, (unsigned long)statMs,
                (unsigned long)readMs);
      return blockOwner.release();
    }
    if (shouldCancelMapRenderWork())
      return blockOwner.release();
    if (onMapRenderWorkerTask()) {
      runtime_watchdog_diagnostics::notePhase(
          runtime_watchdog_diagnostics::Role::MapRender,
          runtime_watchdog_diagnostics::Phase::MapBlockParse,
          gMapRenderActiveSequence.load(std::memory_order_relaxed));
    }

    size_t normalizedSize = 0;
    for (size_t index = 0; index < fileSize; ++index) {
      if ((index & 0x0FFF) == 0 &&
          shouldCancelMapRenderWork()) {
        fileOwner.reset();
        return blockOwner.release();
      }
      if (file[index] != '\r')
        file[normalizedSize++] = file[index];
    }
    fileSize = normalizedSize;
    file[fileSize] = '\0';
    bool validationInterrupted = false;
    if (!validateMapBlockCooperatively(
            filePath, reinterpret_cast<const uint8_t *>(file), fileSize,
            validationInterrupted)) {
      if (validationInterrupted) {
        fileOwner.reset();
        return blockOwner.release();
      }
      ESP_LOGE(TAG, "Invalid or unsupported ASCII map block");
      fileOwner.reset();
      mblock->inView = false;
      return blockOwner.release();
    }

    try {
      uint32_t line = 0;
      Maps::idx = 0;
      const uint32_t parseStartMs = MAPIO_TIME_MS();

    // read polygons
    Maps::parseStrUntil(file, ':', str);
    if (strcmp(str, "Polygons") != 0) {
      ESP_LOGE(TAG, "Map error. Expected Polygons instead of: %s", str);
      fileOwner.reset();
      return blockOwner.release();
    }

    int16_t count = Maps::parseInt16(file);
    if (count <= 0) {
      ESP_LOGW(TAG, "No polygons in map block: %s", fileName.c_str());
      // Continue to lines anyway, or return? For now let's be safe.
      if (count < 0) {
        // fd already closed after read()
        fileOwner.reset();
        return blockOwner.release();
      }
    }
    line++;

    uint32_t totalPoints = 0;
    Polygon polygon;
    Point16 p;
    while (count > 0) {
      if (shouldCancelMapRenderWork()) {
        fileOwner.reset();
        return blockOwner.release();
      }
      Maps::parseStrUntil(file, '\n', str); // color
      if (str[0] != '0' || str[1] != 'x') {
        ESP_LOGE(TAG, "Expected hex color at line %i: %s", line, str);
        break;
      }
      polygon.color = (uint16_t)std::stoul(str, nullptr, 16);
      line++;

      Maps::parseStrUntil(file, '\n', str); // maxZoom
      polygon.maxZoom = str[0] ? (uint8_t)std::stoi(str) : MAX_ZOOM;
      line++;

      Maps::parseStrUntil(file, ':', str);
      polygon.typeId = 0;
      if (strcmp(str, "bbox") != 0) {
        polygon.typeId = (uint8_t)std::stoul(str, nullptr, 10);
        Maps::parseStrUntil(file, ':', str);
        line++;
      }
      if (strcmp(str, "bbox") != 0) {
        ESP_LOGE(TAG, "bbox error tag. Line %i : %s", line, str);
        break;
      }
      polygon.bbox.min.x = Maps::parseInt16(file);
      polygon.bbox.min.y = Maps::parseInt16(file);
      polygon.bbox.max.x = Maps::parseInt16(file);
      polygon.bbox.max.y = Maps::parseInt16(file);

      line++;
      polygon.points.clear();
      Maps::parseStrUntil(file, ':', str);
      if (strcmp(str, "coords") != 0) {
        ESP_LOGE(TAG, "coords error tag. Line %i : %s", line, str);
        break;
      }

      if (!Maps::parseCoords(file, polygon.points)) {
        fileOwner.reset();
        return blockOwner.release();
      }
      line++;
      mblock->polygons.push_back(polygon);
      totalPoints += polygon.points.size();
      count--;
    }

    // read lines
    Maps::parseStrUntil(file, ':', str);
    if (strcmp(str, "Polylines") != 0) {
      ESP_LOGW(TAG, "Expected Polylines instead of: %s", str);
    } else {
      count = Maps::parseInt16(file);
      line++;

      Polyline polyline;
      while (count > 0) {
        if (shouldCancelMapRenderWork()) {
          fileOwner.reset();
          return blockOwner.release();
        }
        Maps::parseStrUntil(file, '\n', str); // color
        if (str[0] != '0' || str[1] != 'x')
          break;
        polyline.color = (uint16_t)std::stoul(str, nullptr, 16);
        line++;
        Maps::parseStrUntil(file, '\n', str); // width
        polyline.width = str[0] ? (uint8_t)std::stoi(str) : 1;
        line++;
        Maps::parseStrUntil(file, '\n', str); // maxZoom
        polyline.maxZoom = str[0] ? (uint8_t)std::stoi(str) : MAX_ZOOM;
        line++;

        Maps::parseStrUntil(file, ':', str);
        polyline.typeId = 0;
        if (strcmp(str, "bbox") != 0) {
          polyline.typeId = (uint8_t)std::stoul(str, nullptr, 10);
          Maps::parseStrUntil(file, ':', str);
          line++;
        }
        if (strcmp(str, "bbox") != 0)
          break;

        polyline.bbox.min.x = Maps::parseInt16(file);
        polyline.bbox.min.y = Maps::parseInt16(file);
        polyline.bbox.max.x = Maps::parseInt16(file);
        polyline.bbox.max.y = Maps::parseInt16(file);

        line++;

        polyline.points.clear();
        Maps::parseStrUntil(file, ':', str);
        if (strcmp(str, "coords") != 0)
          break;
        if (!Maps::parseCoords(file, polyline.points)) {
          fileOwner.reset();
          return blockOwner.release();
        }
        line++;
        mblock->polylines.push_back(polyline);
        totalPoints += polyline.points.size();
        count--;
      }
    }
    // Build spatial grid for polygon culling optimization
    const uint32_t gridStartMs = MAPIO_TIME_MS();
    if (!buildPolygonGrid(mblock)) {
      if (shouldCancelMapRenderWork()) {
        fileOwner.reset();
        blockOwner.reset();
        return new MapBlock();
      }
      ESP_LOGE(TAG, "Polygon grid exceeds format limit");
      return new MapBlock();
    }
    mblock->readCode = map_probe_diagnostics::Code::Ok;
    const uint32_t gridMs = MAPIO_TIME_MS() - gridStartMs;
    MAPIO_LOG("MAPIO: block ok=1 file=%s format=ascii size=%u openMs=%lu "
              "statMs=%lu readMs=%lu parseMs=%lu gridMs=%lu totalMs=%lu "
              "polygons=%u lines=%u\n",
              filePath.c_str(), (unsigned)fileSize, (unsigned long)openMs,
              (unsigned long)statMs, (unsigned long)readMs,
              (unsigned long)(gridStartMs - parseStartMs),
              (unsigned long)gridMs,
              (unsigned long)(MAPIO_TIME_MS() - blockStartMs),
              (unsigned)mblock->polygonCount(),
              (unsigned)mblock->polylineCount());
      // File descriptor was already closed via ::close(fd) after reading.
      fileOwner.reset();
      return blockOwner.release();
    } catch (const std::bad_alloc &) {
      ESP_LOGE(TAG, "PSRAM exhausted while decoding ASCII map block");
      throw;
    }
  }
}

Point16 Maps::MapPoints::operator[](size_t index) const {
  if (decoded != nullptr)
    return decoded[index];
  const uint8_t *point = encoded + index * 4U;
  return {map_byte_order::readLeI16(point), map_byte_order::readLeI16(point + 2)};
}

size_t Maps::MapBlock::polygonCount() const {
  return binary ? geometry.polygons().size() : polygons.size();
}

size_t Maps::MapBlock::polylineCount() const {
  return binary ? geometry.polylines().size() : polylines.size();
}

Maps::GeometryView Maps::MapBlock::binaryGeometryAt(const uint8_t *record,
                                                    bool line) const {
  const uint8_t *style = record + 2U + line;
  const bool hasTypeId = formatVersion >= 2;
  const uint8_t *bounds = style + 1U + hasTypeId;
  const auto width = static_cast<uint8_t>(line ? record[2] : 0U);
  const auto typeId = static_cast<uint8_t>(hasTypeId ? style[1] : 0U);
  return {BBox(Point32(map_byte_order::readLeI16(bounds),
                       map_byte_order::readLeI16(bounds + 2)),
               Point32(map_byte_order::readLeI16(bounds + 4),
                       map_byte_order::readLeI16(bounds + 6))),
          {nullptr, bounds + 10, map_byte_order::readLe16(bounds + 8)},
          map_byte_order::readLe16(record), width, style[0], typeId, record};
}

Maps::GeometryView Maps::MapBlock::polygonAt(size_t index) const {
  if (binary)
    return binaryGeometryAt(geometry.polygons()[index], false);
  const auto &polygon = polygons[index];
  return {polygon.bbox, {polygon.points.data(), nullptr, polygon.points.size()},
          polygon.color, 0, polygon.maxZoom, polygon.typeId, &polygon};
}

Maps::GeometryView Maps::MapBlock::polylineAt(size_t index) const {
  if (binary)
    return binaryGeometryAt(geometry.polylines()[index], true);
  const auto &line = polylines[index];
  return {line.bbox, {line.points.data(), nullptr, line.points.size()},
          line.color, line.width, line.maxZoom, line.typeId, &line};
}

// Lower bound for pressure diagnostics. Excludes optional layer indexes,
// terrain and allocator overhead.
size_t Maps::MapBlock::geometryBytes() const {
  size_t bytes = geometry.retainedBytes() +
      polygons.capacity() * sizeof(Polygon) + polylines.capacity() * sizeof(Polyline) +
      polygonGrid.capacity() * sizeof(PolygonGridCell);
  for (const auto &polygon : polygons) bytes += polygon.points.capacity() * sizeof(Point16);
  for (const auto &line : polylines) bytes += line.points.capacity() * sizeof(Point16);
  for (const auto &cell : polygonGrid) bytes += cell.capacity() * sizeof(uint16_t);
  for (const auto &page : residentBuildingPages)
    bytes += buildingPageDirectory[page->page].residentBytes;
  return bytes;
}

Maps::MapBlock *Maps::readMapBlockBinary(int fd, size_t fileSize,
                                         const std::string &path, uint32_t &readMs) {
  const uint32_t startMs = MAPIO_TIME_MS();
  std::unique_ptr<MapBlock> blockOwner;
  try {
    blockOwner.reset(new MapBlock());
    MapBlock *mblock = blockOwner.get();
    const auto cancelled = [&] {
      blockOwner.reset();
      blockOwner.reset(new MapBlock());
      blockOwner->readCode = map_probe_diagnostics::Code::Cancelled;
      return blockOwner.release();
    };
    map_block_stream::BlockStream stream(fileSize);
    {
      MapReadBuffer staging(fileSize);
      // Validation runs in small steps so a newer request is noticed soon.
      constexpr size_t kStepBytes = 1024;
      size_t bytesRead = 0;
      bool valid = true;
      while (valid && bytesRead < fileSize) {
        if (shouldCancelMapRenderWork())
          return cancelled();
        const uint32_t chunkStartMs = MAPIO_TIME_MS();
        const ssize_t chunk = ::read(fd, staging.bytes.get(),
                                     std::min(fileSize - bytesRead, staging.size));
        readMs += MAPIO_TIME_MS() - chunkStartMs;
        if (chunk <= 0) {
          ESP_LOGE(TAG, "Failed to read file completely: got %u of %u bytes",
                   (unsigned)bytesRead, (unsigned)fileSize);
          return new MapBlock();
        }
        const size_t count = static_cast<size_t>(chunk);
        for (size_t offset = 0; valid && offset < count; offset += kStepBytes) {
          if (shouldCancelMapRenderWork())
            return cancelled();
          valid = stream.feed(
              reinterpret_cast<const uint8_t *>(staging.bytes.get()) + offset,
              std::min(count - offset, kStepBytes));
        }
        bytesRead += count;
      }
    }
    const auto block = stream.finish();
    if (!block) {
      ESP_LOGE(TAG, "Invalid or unsupported binary map block");
      return new MapBlock();
    }
    if (onMapRenderWorkerTask()) {
      runtime_watchdog_diagnostics::notePhase(
          runtime_watchdog_diagnostics::Role::MapRender,
          runtime_watchdog_diagnostics::Phase::MapBlockParse,
          gMapRenderActiveSequence.load(std::memory_order_relaxed));
    }
    [[maybe_unused]] const uint32_t validatedAtMs = MAPIO_TIME_MS();
    const uint8_t version = block->version();
    mblock->formatVersion = version;
    mblock->binary = true;
    mblock->geometry = std::move(stream.geometry);
    mblock->buildingPageDirectory = std::move(stream.buildings.pages);
    if (!mblock->buildingPageDirectory.empty())
      mblock->buildingPagesPath = path;
    const uint16_t lineCount = block->polylineCount();

    if (version >= 3) {
      std::string labelError;
      if (!map_label_block::decode(*block, lineCount, mblock->labelData, &labelError)) {
        ESP_LOGE(TAG, "Could not decode FMB v3 labels: %s", labelError.c_str());
        return new MapBlock();
      }
    }
    if (version >= 5 && !map_contour_block::decode(*block, mblock->contourData,
                                                   shouldCancelMapRenderWork)) {
      return new MapBlock();
    }
    if (version >= 6) {
      std::string poiError;
      if (!map_poi_block::decode(*block, mblock->poiData, &poiError)) {
        ESP_LOGE(TAG, "Could not decode FMB v6 POIs: %s", poiError.c_str());
        return new MapBlock();
      }
    }

    // Build spatial grid for polygon culling optimization
    const uint32_t gridStartMs = MAPIO_TIME_MS();
    if (!buildPolygonGrid(mblock)) {
      if (shouldCancelMapRenderWork()) {
        return new MapBlock();
      }
      ESP_LOGE(TAG, "Polygon grid exceeds format limit");
      return new MapBlock();
    }
    mblock->readCode = map_probe_diagnostics::Code::Ok;
    const uint32_t gridMs = MAPIO_TIME_MS() - gridStartMs;
#if DEVICE_REMOTE_DEBUG
    if (onMapRenderWorkerTask()) {
      Serial.printf("COLDDECODE frame=%lu bytes=%u validationMs=%lu "
                    "indexMs=%lu gridMs=%lu\n",
                    (unsigned long)gMapRenderActiveSequence.load(std::memory_order_relaxed),
                    (unsigned)fileSize, (unsigned long)(validatedAtMs - startMs - readMs),
                    (unsigned long)(gridStartMs - validatedAtMs), (unsigned long)gridMs);
    }
#endif
    MAPIO_LOG("MAPIO: vector-parse format=binary size=%u version=%u "
              "polygons=%u lines=%u buildingRecords=%u buildingRings=%u "
              "buildingPoints=%u poiRecords=%u heightExplicit=%u heightLevels=%u "
              "heightInherited=%u heightLocalMedian=%u heightClassDefault=%u "
              "parseMs=%lu gridMs=%lu totalMs=%lu\n",
              (unsigned)fileSize, version, (unsigned)mblock->polygonCount(),
              (unsigned)mblock->polylineCount(),
              (unsigned)stream.buildings.stats.records,
              (unsigned)stream.buildings.stats.rings,
              (unsigned)stream.buildings.stats.points,
              (unsigned)mblock->poiData.stats.records,
              (unsigned)stream.buildings.stats.provenance[0],
              (unsigned)stream.buildings.stats.provenance[1],
              (unsigned)stream.buildings.stats.provenance[2],
              (unsigned)stream.buildings.stats.provenance[3],
              (unsigned)stream.buildings.stats.provenance[4],
              (unsigned long)(gridStartMs - startMs - readMs),
              (unsigned long)gridMs,
              (unsigned long)(MAPIO_TIME_MS() - startMs));
    return blockOwner.release();
  } catch (const std::bad_alloc &) {
    ESP_LOGE(TAG, "PSRAM exhausted while decoding binary map block");
    throw;
  }
}

/**
 * @brief Build spatial grid index for polygon culling optimization.
 * Divides block into 16x16 grid cells and assigns polygon indices to cells
 * based on bounding box overlap. This reduces polygon iteration from O(n)
 * to O(cells_in_viewport * polygons_per_cell).
 *
 * @param mblock The map block to build the grid for
 */
bool Maps::buildPolygonGrid(MapBlock *mblock) {
  // Initialize grid with GRID_SIZE * GRID_SIZE cells (16x16 = 256 cells)
  try {
    mblock->polygonGrid.clear();
    mblock->polygonGrid.resize(GRID_SIZE * GRID_SIZE);

    size_t totalEntries = 0;
    for (uint16_t i = 0; i < mblock->polygonCount(); i++) {
      if ((i & 0x1F) == 0 && shouldCancelMapRenderWork()) {
        mblock->polygonGrid.clear();
        return false;
      }
      const auto &poly = mblock->polygonAt(i);

      // Calculate which grid cells this polygon's bounding box overlaps.
      // CELL_SHIFT converts block coords (0-4095) to a cell index (0-15).
      int minCX = std::max(0, (int)(poly.bbox.min.x >> CELL_SHIFT));
      int maxCX =
          std::min(GRID_SIZE - 1, (int)(poly.bbox.max.x >> CELL_SHIFT));
      int minCY = std::max(0, (int)(poly.bbox.min.y >> CELL_SHIFT));
      int maxCY =
          std::min(GRID_SIZE - 1, (int)(poly.bbox.max.y >> CELL_SHIFT));

      const size_t entries = minCX <= maxCX && minCY <= maxCY
                                 ? static_cast<size_t>(maxCX - minCX + 1) *
                                       static_cast<size_t>(maxCY - minCY + 1)
                                 : 0;
      if (entries > map_block_format::kMaximumPolygonGridEntries -
                        totalEntries) {
        mblock->polygonGrid.clear();
        return false;
      }
      totalEntries += entries;

      // Add polygon index to all overlapping cells.
      for (int cy = minCY; cy <= maxCY; cy++) {
        for (int cx = minCX; cx <= maxCX; cx++) {
          mblock->polygonGrid[cy * GRID_SIZE + cx].push_back(i);
        }
      }
    }

    log_d(
        "Built polygon grid: %d polygons -> %d cell entries (%.1fx expansion)",
        mblock->polygonCount(), totalEntries,
        mblock->polygonCount() > 0
            ? (float)totalEntries / mblock->polygonCount()
            : 0.0f);
    return true;
  } catch (const std::bad_alloc &) {
    mblock->polygonGrid.clear();
    throw;
  }
}

/**
 * @brief Fill polygon routine
 *
 * @param points
 * @param color
 */
/**
 * @brief Fill polygon routine
 *
 * @param points
 * @param color
 */
bool Maps::fillPolygon(const Polygon &p,
                       map_surface::Rgb565Surface surface) {
  std::vector<int16_t, PsramAllocator<int16_t>> scanlineNodes;
  return fillPolygon(p, surface, scanlineNodes);
}

bool Maps::fillPolygon(
    const Polygon &p, map_surface::Rgb565Surface surface,
    std::vector<int16_t, PsramAllocator<int16_t>> &scanlineNodes,
    BuildingCoverage *buildingCoverage, bool elevated) {
  if (!surface.valid() || p.points.size() < 2 || p.bbox.max.x <= 0 ||
      p.bbox.min.x >= surface.width)
    return true;

  int16_t maxY = std::min<int32_t>(p.bbox.max.y, surface.height - 1);
  int16_t minY = std::max<int32_t>(p.bbox.min.y, 0);
  if (minY >= maxY)
    return true;

  try {
    if (scanlineNodes.size() < p.points.size())
      scanlineNodes.resize(p.points.size());
  } catch (const std::bad_alloc &) {
    return false;
  }

  for (int16_t pixelY = minY; pixelY <= maxY; ++pixelY) {
    if ((pixelY & 0x0F) == 0) {
      if (shouldCancelMapRenderWork())
        return false;
    }
    const size_t nodes =
        map_scanline::sortedCrossings(p.points, pixelY, scanlineNodes);
    uint16_t *row = surface.row(pixelY);
    if (row == nullptr)
      continue;
    for (size_t index = 0; index + 1 < nodes; index += 2) {
      int32_t startX = std::max<int32_t>(0, scanlineNodes[index]);
      int32_t endX =
          std::min<int32_t>(surface.width, scanlineNodes[index + 1]);
      if (startX >= endX)
        continue;
      if constexpr (board::display::monochrome) {
        // Sparse diagonal hatching instead of a fill.
        for (int32_t x = startX; x < endX; ++x)
          row[x] = ((x + pixelY) % 16 == 0) ? 0x0000 : 0xFFFF;
      } else {
        std::fill(row + startX, row + endX, p.color);
        if (buildingCoverage != nullptr)
          buildingCoverage->paintSpan(pixelY, startX, endX, elevated);
      }
    }
  }
  return true;
}

bool Maps::fillPolygon(const Polygon &p, lv_obj_t *canvas) {
  return fillPolygon(p, rgb565SurfaceForCanvas(canvas));
}

void Maps::drawLine(map_surface::Rgb565Surface surface, int16_t x1,
                    int16_t y1, int16_t x2, int16_t y2, uint16_t color,
                    uint8_t width) {
  if (!surface.valid())
    return;
  line_rasterizer::drawFilledLine(surface.pixels, surface.width, surface.height,
                                  surface.stridePixels, x1, y1, x2, y2, color,
                                  width);
}

void Maps::drawLine(lv_obj_t *canvas, int16_t x1, int16_t y1, int16_t x2,
                    int16_t y2, uint16_t color, uint8_t width) {
  drawLine(rgb565SurfaceForCanvas(canvas), x1, y1, x2, y2, color, width);
}

String Maps::mapBlockBasePath(Point32 offset) const {
  const int32_t blockX = (offset.x >> MAPBLOCK_SIZE_BITS) & MAPFOLDER_MASK;
  const int32_t blockY = (offset.y >> MAPBLOCK_SIZE_BITS) & MAPFOLDER_MASK;
  const int32_t folderX = offset.x >> (MAPFOLDER_SIZE_BITS + MAPBLOCK_SIZE_BITS);
  const int32_t folderY = offset.y >> (MAPFOLDER_SIZE_BITS + MAPBLOCK_SIZE_BITS);
  char folder[12];
  snprintf(folder, sizeof(folder), "%+04d%+04d", int(folderX), int(folderY));
  return vectorMapFolder + folder + "/" + blockX + "_" + blockY;
}

namespace {
class StreetPrefixReader {
public:
  static constexpr size_t kBufferBytes = 32 * 1024;

  StreetPrefixReader(int file, size_t size, uint8_t *buffer)
      : file_(file), remaining_(size), buffer_(buffer) {}

  bool read(uint8_t *output, size_t size) {
    if (size > remaining_)
      return false;
    while (size != 0) {
      if (next_ == end_) {
        if (shouldCancelMapRenderWork())
          return false;
        const ssize_t received = ::read(file_, buffer_, std::min(remaining_, kBufferBytes));
        if (received <= 0)
          return false;
        next_ = 0;
        end_ = static_cast<size_t>(received);
      }
      const size_t count = std::min(size, end_ - next_);
      memcpy(output, buffer_ + next_, count);
      output += count;
      next_ += count;
      size -= count;
      remaining_ -= count;
    }
    return true;
  }

  bool skip(size_t size) {
    if (size > remaining_)
      return false;
    const size_t available = end_ - next_;
    if (size <= available) {
      next_ += size;
    } else {
      if (::lseek(file_, static_cast<off_t>(size - available), SEEK_CUR) < 0)
        return false;
      next_ = end_ = 0;
    }
    remaining_ -= size;
    return true;
  }

private:
  int file_;
  size_t remaining_;
  uint8_t *buffer_;
  size_t next_ = 0;
  size_t end_ = 0;
};
} // namespace

bool Maps::drawStreetPreview(const RenderRequest &request, RenderResult &result,
                             map_surface::Rgb565Surface surface) {
  if (!mapFilesAvailable() || !surface.valid())
    return false;
  const uint32_t started = millis();
  // A slow or unavailable preview must yield to the regular map pipeline.
  const auto cancelled = [started] {
    return millis() - started >= 1750U || shouldCancelMapRenderWork();
  };
  const auto visual = mapVisualStyle(request.context.tuning.profile,
                                     request.context.style.show3DDetails);
  const auto &palette = map_visual_palette::forTheme(visual.theme);
  surface.clear(visual.enhancedPalette() ? palette.land : kMapBackgroundColor);
  std::unique_ptr<uint8_t, decltype(&free)> bytes(
      static_cast<uint8_t *>(heap_caps_malloc(StreetPrefixReader::kBufferBytes,
                                             MALLOC_CAP_SPIRAM)), &free);
  if (!bytes)
    return false;

  BBox bounds = result.viewport.bbox;
  const auto &projection = result.projection;
  constexpr int32_t step = 1 << MAPBLOCK_SIZE_BITS;
  uint32_t segments = 0;
  unsigned blocks = 0;
  for (int64_t y = bounds.min.y & ~MAPBLOCK_MASK; y <= bounds.max.y; y += step) {
    for (int64_t x = bounds.min.x & ~MAPBLOCK_MASK; x <= bounds.max.x; x += step) {
      if (++blocks > MAPBLOCKS_MAX || cancelled())
        return false;
      const Point32 origin(static_cast<int32_t>(x), static_cast<int32_t>(y));
      const String path = mapBlockBasePath(origin) + ".fmb";
      const int fd = ::open(path.c_str(), O_RDONLY);
      if (fd < 0) {
        if (errno == ENOENT)
          continue;
        return false;
      }
      struct CloseFile {
        int fd;
        ~CloseFile() { ::close(fd); }
      } closeFile{fd};
      struct stat info;
      if (fstat(fd, &info) != 0 || info.st_size < 8 ||
          info.st_size > static_cast<off_t>(map_block_format::kMaximumBlockBytes))
        return false;
      StreetPrefixReader reader(fd, static_cast<size_t>(info.st_size), bytes.get());
      const BBox local = bounds - origin;
      uint16_t color = 0;
      uint8_t width = 0;
      const auto select = [&](const map_street_preview::Line &line) {
        const BBox box(Point32(line.minX, line.minY), Point32(line.maxX, line.maxY));
        if (request.zoom > line.maxZoom || !box.intersects(local) ||
            !map_line_style::isStreet(line.type, line.color, line.width) ||
            !isLineVisible(line.type, line.color, line.width, request.context.style))
          return false;
        color = visual.outlinedStreets() ? palette.previewStreet
              : visual.enhancedPalette()
                  ? palette.line(line.type, line.color, line.width, true)
                  : map_line_style::displayColor(line.type, line.color, line.width, true);
        width = line.width >= 5 ? 3 : 1;
        return true;
      };
      const auto ground = [&](map_street_preview::Point point) {
        return projection.groundForWorld({double(x) + point.x, double(y) + point.y});
      };
      map_projection::GroundPoint tail{};
      map_projection::ProjectedPoint tailPixel{};
      const auto draw = [&](map_street_preview::Point a, map_street_preview::Point b, bool firstSegment) {
        if (firstSegment) {
          tail = ground(a);
          tailPixel = projection.projectGround(tail);
        }
        auto start = tail;
        auto first = tailPixel;
        tail = ground(b);
        tailPixel = projection.projectGround(tail);
        auto last = tailPixel;
        if (!first.valid || !last.valid) {
          auto end = tail;
          if (!projection.clipSegmentToNearPlane(start, end))
            return;
          first = projection.projectGround(start);
          last = projection.projectGround(end);
          if (!first.valid || !last.valid)
            return;
        }
        float x1 = first.x, y1 = first.y, x2 = last.x, y2 = last.y;
        if (!line_rasterizer::detail::clipLine(x1, y1, x2, y2, 0, 0,
                                               surface.width - 1, surface.height - 1))
          return;
        const int ix1 = map_transform::quantizePixel(x1), iy1 = map_transform::quantizePixel(y1);
        const int ix2 = map_transform::quantizePixel(x2), iy2 = map_transform::quantizePixel(y2);
        if (width == 1) {
          line_rasterizer::detail::drawThinLine(surface.pixels, surface.width, surface.height,
                                               surface.stridePixels, ix1, iy1, ix2, iy2, color);
        } else {
          drawLine(surface, ix1, iy1, ix2, iy2, color, width);
        }
        ++segments;
      };
      if (!map_street_preview::visitGeometry(reader, select, draw, cancelled))
        return false;
    }
  }
  result.previewSegments = segments;
  return segments != 0 && !cancelled();
}

/**
 * @brief Get bounding objects in memory block
 *
 * @param memBlocks
 * @param bbox
 */
bool Maps::getMapBlocks(BBox &bbox, Maps::MemCache &memCache,
                        map_probe_diagnostics::Code *unavailableCode) try {
  using map_probe_diagnostics::Code;
  Code failure = Code::BlockNotFound;
  preparedScene.invalidate(); // The sole worker may now evict decoded blocks.
  ESP_LOGI(TAG, "getMapBlocks %i", millis());
  if (shouldCancelMapRenderWork()) {
    return false;
  }
  const uint32_t blocksStartMs = MAPIO_TIME_MS();
  uint16_t cacheHits = 0;
  uint16_t loadedBlocks = 0;
  uint16_t evictedBlocks = 0;
  cachedBlockCount.store(memCache.blocks.size(), std::memory_order_release);
  for (MapBlock *block : memCache.blocks) {
    block->inView = false;
  }

  // 1. Identify all required block offsets for the current viewport
  std::array<Point32, MAPBLOCKS_MAX> requiredOffsets;
  size_t requiredCount = 0;
  const int32_t minBlockX = bbox.min.x & (~MAPBLOCK_MASK);
  const int32_t maxBlockX = bbox.max.x & (~MAPBLOCK_MASK);
  const int32_t minBlockY = bbox.min.y & (~MAPBLOCK_MASK);
  const int32_t maxBlockY = bbox.max.y & (~MAPBLOCK_MASK);
  for (int64_t blockY = minBlockY; blockY <= maxBlockY;
       blockY += (1 << MAPBLOCK_SIZE_BITS)) {
    for (int64_t blockX = minBlockX; blockX <= maxBlockX;
         blockX += (1 << MAPBLOCK_SIZE_BITS)) {
      if (requiredCount >= MAPBLOCKS_MAX) {
        ESP_LOGE(TAG,
                 "Viewport needs more than %u map blocks: bbox[(%d,%d),"
                 "(%d,%d)]",
                 (unsigned)MAPBLOCKS_MAX, bbox.min.x, bbox.min.y, bbox.max.x,
                 bbox.max.y);
        return false;
      }
      requiredOffsets[requiredCount++] = Point32(blockX, blockY);
    }
  }

  // 2. Mark existing blocks as inView if they are in the required set
  for (MapBlock *memblock : memCache.blocks) {
    for (size_t i = 0; i < requiredCount; ++i) {
      const auto &req = requiredOffsets[i];
      if (memblock->offset.x == req.x && memblock->offset.y == req.y) {
        memblock->inView = true;
        break;
      }
    }
  }

  auto evictUnused = [&](bool all) {
    bool removed = false;
    [[maybe_unused]] size_t releasedBytes = 0;
    for (auto it = memCache.blocks.begin(); it != memCache.blocks.end();) {
      if ((*it)->inView) {
        // The block itself matters more than building pages, which reload
        // after every visible block is resident.
        if (all)
          (*it)->releaseBuildingPages();
        ++it;
        continue;
      }
      releasedBytes += (*it)->geometryBytes();
      delete *it;
      it = memCache.blocks.erase(it);
      ++evictedBlocks;
      removed = true;
      if (!all) break;
    }
    cachedBlockCount.store(memCache.blocks.size(), std::memory_order_release);
    if (all)
      ESP_LOGW(TAG, "Map block retry releasedGeometry=%u largestPsram=%u",
               (unsigned)releasedBytes,
               (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM));
    return removed;
  };

  // 3. Load missing blocks
  for (size_t i = 0; i < requiredCount; ++i) {
    const auto &req = requiredOffsets[i];
    if (shouldCancelMapRenderWork()) {
      return false;
    }

    bool found = false;
    for (MapBlock *memblock : memCache.blocks) {
      if (memblock->offset.x == req.x && memblock->offset.y == req.y) {
        found = true;
        break;
      }
    }

    if (found) {
      cacheHits++;
      continue;
    }

    ESP_LOGI(TAG, "getMapBlocks loading missing: offset(%d, %d)", req.x, req.y);

    // Reserve capacity before transferring ownership. On pressure, release
    // only off-screen geometry, even when below the count limit, and try
    // once more. Failure escapes to the worker before aggregate publication.
    std::unique_ptr<MapBlock> blockOwner;
    for (unsigned attempt = 0; ; ++attempt) {
      try {
        if (memCache.blocks.size() >= MAPBLOCKS_MAX && !evictUnused(false))
          return false;
        memCache.blocks.reserve(MAPBLOCKS_MAX);
        blockOwner.reset(readMapBlock(mapBlockBasePath(req)));
        break;
      } catch (const std::bad_alloc &) {
        if (shouldCancelMapRenderWork()) return false;
        if (attempt != 0) throw;
        evictUnused(true);
      }
    }
    if (shouldCancelMapRenderWork()) return false;
    MapBlock *newBlock = blockOwner.get();
    if (newBlock->readCode == map_probe_diagnostics::Code::Cancelled)
      return false;
    // Keep the first actual fault even if later blocks are just absent.
    if (newBlock->readCode != Code::Ok && failure == Code::BlockNotFound)
      failure = newBlock->readCode;
    if (newBlock->readCode == Code::Ok) {
      newBlock->inView = true;
      newBlock->offset = req;
#if FIRMWARE_DIAGNOSTICS
      if (!newBlock->terrain.empty() &&
          (newBlock->terrain[0].bx * 4096 != req.x ||
           newBlock->terrain[0].by * 4096 != req.y)) {
        newBlock->terrain.clear();
      }
#endif
      newBlock->mercatorScale = map_projection::mercatorScaleForLatitude(
          Maps::mercatorY2lat(static_cast<double>(req.y) +
                              (1 << (MAPBLOCK_SIZE_BITS - 1))));
      memCache.blocks.push_back(newBlock);
      blockOwner.release();
      cachedBlockCount.store(memCache.blocks.size(),
                             std::memory_order_release);
      loadedBlocks++;

      ESP_LOGI(TAG, "Block loaded: %p, offset(%d, %d)", newBlock, req.x, req.y);
      ESP_LOGI(TAG, "FreeHeap: %d", (int)esp_get_free_heap_size());
    }

    if (shouldCancelMapRenderWork()) {
      return false;
    }
  }

  if (!refreshBuildingPages(bbox, memCache))
    return false;

  // Commit coverage only after the entire viewport was examined.
  bool hasVisibleMapBlock = false;
  for (const MapBlock *block : memCache.blocks) {
    if (block->inView) {
      hasVisibleMapBlock = true;
      break;
    }
  }
  if (unavailableCode)
    *unavailableCode = hasVisibleMapBlock ? Code::Ok : failure;
  Maps::isMapFound = hasVisibleMapBlock;
  cachedBlockCount.store(memCache.blocks.size(), std::memory_order_release);

  ESP_LOGI(TAG, "memCache size: %i %i", memCache.blocks.size(), millis());
  MAPIO_LOG("MAPIO: blocks required=%u cacheHit=%u loaded=%u evicted=%u "
            "cache=%u elapsedMs=%lu\n",
            (unsigned)requiredCount, (unsigned)cacheHits,
            (unsigned)loadedBlocks, (unsigned)evictedBlocks,
            (unsigned)memCache.blocks.size(),
            (unsigned long)(MAPIO_TIME_MS() - blocksStartMs));
  logMapMemorySnapshot("block-cache");
  return true;
} catch (const std::bad_alloc &) {
  // Both the worker and the legacy rolling caller use false to abandon
  // the back surface. Do not publish a missing/partial viewport.
  blockRetrySinceMs_.store(millis(), std::memory_order_relaxed);
  uint8_t failures =
      blockMemoryPressureFailures_.load(std::memory_order_relaxed);
  if (failures < 255U) ++failures;
  blockMemoryPressureFailures_.store(failures, std::memory_order_release);
  blockMemoryPressure_.store(true, std::memory_order_release);
  ESP_LOGE(TAG, "MAP_RESOURCE_REJECTED: preserving prior frame");
  return false;
}

bool Maps::admitContours(
    ViewPort &viewPort, MemCache &memCache, uint8_t zoom,
    std::array<ContourCandidate, 128> &admitted, size_t &admittedCount,
    uint32_t &candidates,
    [[maybe_unused]] const map_terrain::LineSurface *terrain) {
  const auto less = [](const ContourCandidate &a, const ContourCandidate &b) {
    if (a.index != b.index)
      return a.index > b.index;
    if (a.distance != b.distance)
      return a.distance < b.distance;
    if (a.block->offset.y != b.block->offset.y)
      return a.block->offset.y < b.block->offset.y;
    if (a.block->offset.x != b.block->offset.x)
      return a.block->offset.x < b.block->offset.x;
    return a.record < b.record;
  };
  candidates = 0;
  admittedCount = 0;
  for (size_t blockIndex = 0; blockIndex < memCache.blocks.size();
       ++blockIndex) {
    MapBlock *block = memCache.blocks[blockIndex];
    if (!block || !block->inView)
      continue;
    const BBox local = viewPort.bbox - block->offset;
    for (size_t number = 0; number < block->contourData.records.size();
         ++number) {
      if (shouldCancelMapRenderWork())
        return false;
      const auto &record = block->contourData.records[number];
      const bool isIndex = (record.flags & 1U) != 0;
      if (zoom > (isIndex ? 6 : 3) || record.maxX < local.min.x ||
          record.minX > local.max.x || record.maxY < local.min.y ||
          record.minY > local.max.y)
        continue;
#if FIRMWARE_DIAGNOSTICS
      if (terrain && (block->terrain.empty() ||
                      !terrain->visibleBounds(
                          blockIndex, block->terrain.front(), record.minX,
                          record.minY, record.maxX, record.maxY)))
        continue;
#endif
      ++candidates;
      const double dx =
          double(record.minX + record.maxX) - double(local.min.x + local.max.x);
      const double dy =
          double(record.minY + record.maxY) - double(local.min.y + local.max.y);
      ContourCandidate value{block, static_cast<uint16_t>(number), isIndex,
                             dx * dx + dy * dy};
      size_t position = 0;
      while (position < admittedCount && !less(value, admitted[position]))
        ++position;
      if (position == admitted.size())
        continue;
      if (admittedCount < admitted.size())
        ++admittedCount;
      for (size_t move = admittedCount - 1; move > position; --move)
        admitted[move] = admitted[move - 1];
      admitted[position] = value;
    }
  }
  return true;
}

bool Maps::drawContourLabels(
    ViewPort &viewPort, MemCache &memCache, map_surface::LabelSurface surface,
    uint8_t zoom, double rotation, const RenderContext &context,
    const map_projection::Projection *projection,
    const MapLabelLayoutVector<map_label_layout::Placement> &streets) {
  using namespace map_contour_labels;
  if (!(context.style.visibilityMask &
        map_profile_protocol::VISIBILITY_CONTOURS) ||
      zoom > map_transform::kMaximumRuntimeZoom || !surface.valid())
    return true;
  const int width = surface.color.width, height = surface.color.height;
  // Conservative occupancy includes navigation, road strokes and street labels.
  // Its fixed 32x32 size bounds work and memory even in very dense maps.
  std::array<uint8_t, 1024> occupied{};
  const float cw = width / 32.f, ch = height / 32.f;
  const auto reserve = [&](Box b) {
    for (int y = std::max(0, int((b.y - b.h / 2) / ch));
         y <= std::min(31, int((b.y + b.h / 2) / ch)); ++y)
      for (int x = std::max(0, int((b.x - b.w / 2) / cw));
           x <= std::min(31, int((b.x + b.w / 2) / cw)); ++x)
        occupied[y * 32 + x] = 1;
  };
  const auto project = [&](double x, double y) {
    if (projection) {
      auto p = projection->projectWorld({x, y});
      p.x -= context.labelGutter;
      p.y -= context.labelGutter;
      return p;
    }
    const auto p = map_transform::worldToScreen(
        {x - viewPort.center.x, y - viewPort.center.y}, zoom, rotation);
    return map_projection::ProjectedPoint{p.x + mapAnchorXForWidth(width),
                                          p.y + mapAnchorYForHeight(height), 1,
                                          true};
  };
  const auto reserveSegment = [&](map_projection::ProjectedPoint a,
                                  map_projection::ProjectedPoint b,
                                  float margin) {
    if (!a.valid || !b.valid)
      return;
    // Clip to screen before sampling, preventing unbounded off-screen walks.
    float ax = a.x, ay = a.y, bx = b.x, by = b.y;
    if (!line_rasterizer::detail::clipLine(ax, ay, bx, by, -margin, -margin,
                                           width + margin, height + margin))
      return;
    // Each step spans at most half an occupancy cell along either axis.
    int steps = std::min(
        192, 1 + int(std::max(std::abs(bx - ax), std::abs(by - ay)) /
                     std::max(1.f, std::min(cw, ch) * .5f)));
    for (int i = 0; i <= steps; ++i)
      reserve({ax + (bx - ax) * i / steps, ay + (by - ay) * i / steps,
               margin * 2, margin * 2});
  };
  for (const auto &region : poiReservedRegions)
    reserve({region.centerX, region.centerY, region.width, region.height});
  for (const auto &p : streets) {
    const auto &o = p.option;
    float c = std::abs(std::cos(o.angleRadians)),
          s = std::abs(std::sin(o.angleRadians));
    reserve({o.centerX, o.centerY, c * o.width + s * o.height + 6,
             s * o.width + c * o.height + 6});
  }
  if (context.showCurrentPosition) {
    auto p = project(context.presentedWorld.x, context.presentedWorld.y);
    if (p.valid)
      reserve({float(p.x), float(p.y), float(32 * context.markerScale),
               float(32 * context.markerScale)});
  }
  if (context.guidanceScreenActive)
    reserve({width / 2.f, 34, float(width), 68});
  size_t segments = 0;
  for (const auto *block : memCache.blocks)
    if (block && block->inView)
      for (size_t lineIndex = 0; lineIndex < block->polylineCount(); ++lineIndex) {
        const auto road = block->polylineAt(lineIndex);
        if (zoom > road.maxZoom)
          continue;
        for (size_t i = 1; i < road.points.size(); ++i) {
          if (shouldCancelMapRenderWork())
            return false;
          if (++segments > 4096)
            return true;
          auto a = road.points[i - 1], b = road.points[i];
          reserveSegment(
              project(double(block->offset.x) + a.x,
                      double(block->offset.y) + a.y),
              project(double(block->offset.x) + b.x,
                      double(block->offset.y) + b.y),
              std::max(4.f, float(context.style.streetLineWidth) / 2 + 3));
        }
      }
  const auto route = routeOverlay.snapshot();
  for (size_t i = 1; i < route.count; ++i) {
    const auto &a = route.points[i - 1], &b = route.points[i];
    reserveSegment(project(lon2x(a.lon / 1e6), lat2y(a.lat / 1e6)),
                   project(lon2x(b.lon / 1e6), lat2y(b.lat / 1e6)),
                   context.style.routeLineWidth / 2.f + 5);
  }
  std::array<ContourCandidate, 128> admitted{};
  size_t admittedCount = 0;
  uint32_t candidates = 0;
  if (!admitContours(viewPort, memCache, zoom, admitted, admittedCount,
                     candidates))
    return false;
  size_t considered = 0, placed = 0, segmentsVisited = 0;
  std::array<int, 16> elevations{};
  // Give each visible elevation a chance before repeating a nearby contour.
  // Both passes share the existing candidate, segment and placement budgets.
  for (int pass = 0; pass < 2; ++pass) {
    for (size_t candidate = 0; candidate < admittedCount; ++candidate) {
      const auto *block = admitted[candidate].block;
      const auto &record = block->contourData.records[admitted[candidate].record];
      if (!(record.flags & 1))
        continue;
      if (pass == 0 && std::find(elevations.begin(), elevations.begin() + placed,
                                record.elevationM) != elevations.begin() + placed)
        continue;
      bool placedFirst = false;
      for (size_t i = 1; i < record.pointCount; ++i) {
        if (shouldCancelMapRenderWork())
          return false;
        if (++segmentsVisited > 8192)
          return true;
        auto a = block->contourData.points[record.pointOffset + i - 1],
             b = block->contourData.points[record.pointOffset + i];
        double ax = double(block->offset.x) + a.x,
               ay = double(block->offset.y) + a.y,
               bx = double(block->offset.x) + b.x,
               by = double(block->offset.y) + b.y;
        bool exhausted = false;
        visitAnchors(ax, ay, bx, by, zoom, [&](double x, double y) {
          auto p = project(x, y);
          if (!p.valid)
            return true;
          Box box{float(p.x), float(p.y),
                  float(characterCount(record.elevationM) * 12 + 8), 22};
          if (box.x - box.w / 2 < 6 || box.y - 11 < 6 ||
              box.x + box.w / 2 > width - 6 || box.y + 11 > height - 6)
            return true;
          if (++considered > 256 || placed == elevations.size()) {
            exhausted = true;
            return false;
          }
          if (MAP_RENDER_ROUND_VIEWPORT) {
            const float farX = std::abs(box.x - width / 2.f) + box.w / 2;
            const float farY = std::abs(box.y - height / 2.f) + 11;
            const float radius = std::min(width, height) / 2.f - 6;
            if (farX * farX + farY * farY > radius * radius)
              return true;
          }
          bool hit = false;
          for (int y = int((box.y - 11) / ch); y <= int((box.y + 11) / ch); ++y)
            for (int x = int((box.x - box.w / 2) / cw);
                 x <= int((box.x + box.w / 2) / cw); ++x)
              hit |= occupied[y * 32 + x] != 0;
          if (hit)
            return true;
          draw(surface, int(p.x), int(p.y), record.elevationM);
          reserve({box.x, box.y, box.w + 52, box.h + 42});
          elevations[placed++] = record.elevationM;
          placedFirst = pass == 0;
          return !placedFirst;
        });
        if (exhausted)
          return true;
        if (placedFirst)
          break;
      }
    }
  }
  return true;
}

bool Maps::drawStreetLabels(ViewPort &viewPort, MemCache &memCache,
                            map_surface::LabelSurface surface, uint8_t zoom,
                            double rotation, const RenderContext &context,
                            const map_projection::Projection *projection,
                            const map_terrain::LineSurface *terrain) {
  const ScreenMapRenderSettings &style = context.style;
  if (style.labelDensity == 0 || !labelFontAsset.healthy())
    return terrain || drawContourLabels(viewPort, memCache, surface, zoom,
                                        rotation, context, projection);
  const uint32_t labelStartMs = MAPIO_TIME_MS();
  const uint32_t cacheHitsBefore = labelFontAsset.cacheHits();
  const uint32_t cacheMissesBefore = labelFontAsset.cacheMisses();
  const uint32_t cacheEvictionsBefore = labelFontAsset.cacheEvictions();
  [[maybe_unused]] size_t peakDecodedLabelBytes = 0;
  if (!surface.valid())
    return true;
  const bool transparentSurface = surface.transparent();
  const int32_t screenWidth = surface.color.width;
  const int32_t screenHeight = surface.color.height;
  const int16_t screenAnchorX = mapAnchorXForWidth(screenWidth);
  const int16_t screenAnchorY = mapAnchorYForHeight(screenHeight);
  float markerX = screenAnchorX;
  float markerY = screenAnchorY;
  bool markerVisible = false;
  if (context.showCurrentPosition) {
    if (projection != nullptr) {
      auto marker = projection->projectWorld(context.presentedWorld);
#if FIRMWARE_DIAGNOSTICS
      if (terrain) {
        for (const auto *block : memCache.blocks) {
          if (!block || block->terrain.empty() ||
              !block->terrain.front().drawnAt(context.presentedWorld.x,
                                              context.presentedWorld.y))
            continue;
          const auto raised =
              terrain->project(block->terrain.front(), context.presentedWorld);
          if (raised.valid) {
            marker = raised;
            break;
          }
        }
      }
#endif
      markerX = static_cast<float>(marker.x - context.labelGutter);
      markerY = static_cast<float>(marker.y - context.labelGutter);
      if (!marker.valid) {
        markerX = -10000;
        markerY = -10000;
      }
    } else if (!context.followPosition) {
      const auto markerDelta = map_transform::worldToScreen(
          {context.measuredGpsWorld.x - viewPort.center.x,
           context.measuredGpsWorld.y - viewPort.center.y},
          zoom, rotation);
      markerX += markerDelta.x;
      markerY += markerDelta.y;
    }
    const float markerHalf =
        navigation_visual_style::POSITION_MARKER_BASE_SIZE *
        std::max<uint8_t>(1, context.markerScale) * 0.5F;
    markerVisible = markerX + markerHalf >= 0 && markerY + markerHalf >= 0 &&
                    markerX - markerHalf < screenWidth &&
                    markerY - markerHalf < screenHeight;
  }
  constexpr float LABEL_PI = 3.14159265358979323846F;
  constexpr size_t MAX_GATHERED_CANDIDATES = 4096;
  // Half-degree rotation buckets move an edge-of-screen label by at most two
  // pixels and make repeated sensor redraws reuse one stable collision result.
  const int16_t rotationBucket = static_cast<int16_t>(
      std::lround(rotation * 360.0 / static_cast<double>(LABEL_PI)));
  const double labelRotation =
      rotationBucket * static_cast<double>(LABEL_PI) / 360.0;
  const double mapCosine = std::cos(labelRotation);
  const double mapSine = std::sin(labelRotation);
  const int32_t centerQuantum = zoom >= 3 ? zoom - 1 : 1;
  const auto quantize = [](int32_t value, int32_t quantum) {
    if (quantum <= 1)
      return value;
    return (value >= 0 ? value + quantum / 2 : value - quantum / 2) /
           quantum * quantum;
  };
  Point32 labelCenter = viewPort.center;
  labelCenter.x = quantize(labelCenter.x, centerQuantum);
  labelCenter.y = quantize(labelCenter.y, centerQuantum);
  const uint8_t sizeId = std::min<uint8_t>(style.labelTextSize, 2);
  const float fontPixels[3] = {18.0F, 22.0F, 26.0F};

  uint64_t blockSignature = 1469598103934665603ULL;
  const auto mixSignature = [&](uint32_t value) {
    blockSignature ^= value;
    blockSignature *= 1099511628211ULL;
  };
  for (const MapBlock *block : memCache.blocks) {
    mixSignature(static_cast<uint32_t>(block->offset.x));
    mixSignature(static_cast<uint32_t>(block->offset.y));
    mixSignature(block->inView ? 1U : 0U);
    mixSignature(block->formatVersion);
    mixSignature(block->labelData.profileFingerprint);
    mixSignature(static_cast<uint32_t>(block->labelData.labels.size()));
    mixSignature(static_cast<uint32_t>(block->poiData.records.size()));
  }
  const bool guidance = context.guidanceScreenActive;
  const LabelLayoutCacheKey cacheKey{
      labelCenter.x,
      labelCenter.y,
      rotationBucket,
      static_cast<uint16_t>(screenWidth),
      static_cast<uint16_t>(screenHeight),
      labelFontAsset.profileFingerprint(),
      style.visibilityMask,
      blockSignature,
      poiLayoutSignature,
      zoom,
      style.labelDensity,
      style.labelLanguageMode,
      sizeId,
      style.labelOrientation,
      markerVisible ? static_cast<int16_t>(std::lround(markerX)) : 0,
      markerVisible ? static_cast<int16_t>(std::lround(markerY)) : 0,
      style.positionMarkerScale,
      markerVisible,
      guidance,
      projection != nullptr ? map_camera::projectionSignature(*projection) : 0};

  struct RenderItem {
    uint32_t key = 0;
    const map_label_block::ShapedRun *runs[2] = {nullptr, nullptr};
    uint8_t runCount = 0;
    float widths[2] = {0, 0};
  };
  MapLabelLayoutVector<map_label_layout::Option> options;
  std::vector<RenderItem, PsramAllocator<RenderItem>> items;
  using ItemIndexValue = std::pair<const uint32_t, size_t>;
  std::unordered_map<uint32_t, size_t, std::hash<uint32_t>,
                     std::equal_to<uint32_t>, PsramAllocator<ItemIndexValue>>
      itemByKey;
  options.reserve(MAX_GATHERED_CANDIDATES);
  items.reserve(1024);
  itemByKey.reserve(1024);

  const auto transformed = [&](Point16 point, Point16 center) {
    double dx = 0;
    double dy = 0;
    if (zoom == 0) {
      dx = static_cast<double>(point.x - center.x) * 2.0;
      dy = -static_cast<double>(point.y - center.y) * 2.0;
    } else if (zoom == 1) {
      dx = static_cast<double>(point.x - center.x) * 1.5;
      dy = -static_cast<double>(point.y - center.y) * 1.5;
    } else {
      const int divisor = zoom - 1;
      dx = static_cast<double>(point.x - center.x) / divisor;
      dy = -static_cast<double>(point.y - center.y) / divisor;
    }
    return Point16(static_cast<int16_t>(std::round(dx * mapCosine -
                                                   dy * mapSine)) +
                       screenAnchorX,
                   static_cast<int16_t>(std::round(dx * mapSine +
                                                   dy * mapCosine)) +
                       screenAnchorY);
  };
  const auto runWidth = [](const map_label_block::ShapedRun &run) {
    int32_t advance = 0;
    for (const auto &glyph : run.glyphs)
      advance += glyph.xAdvance26_6;
    return std::fabs(static_cast<float>(advance) / 64.0F);
  };
  // One pass over the names keeps those that can appear in this view, by rank.
  // Most names in a dense block are streets away, and everything after this
  // reads the road, measures the text and projects each stretch.
  constexpr uint8_t LOWEST_RANK = 6;
  // Without a projection, the name grid rounds the center and rotation.
  constexpr int32_t VIEW_MARGIN = 16;
  struct NameRef {
    uint16_t blockIndex;
    uint16_t labelIndex;
  };
  std::array<std::vector<NameRef, PsramAllocator<NameRef>>, LOWEST_RANK + 1U>
      namesByRank;
  for (size_t blockIndex = 0; blockIndex < memCache.blocks.size();
       ++blockIndex) {
    const MapBlock *block = memCache.blocks[blockIndex];
    if (!block->inView)
      continue;
#if defined(WAVESHARE_MAPIO_TIMING_LOG) || defined(WAVESHARE_TOUCH_DIAGNOSTICS)
    peakDecodedLabelBytes =
        std::max(peakDecodedLabelBytes, block->labelData.decodedBytes());
#endif
    if (block->formatVersion < 3 ||
        block->labelData.profileFingerprint !=
            labelFontAsset.profileFingerprint() ||
        !block->labelData.referencesResolve(labelFontAsset.glyphCount(),
                                            labelFontAsset.languageCount()))
      continue;
    const BBox view = viewPort.bbox - block->offset;
    for (size_t labelIndex = 0; labelIndex < block->labelData.labels.size();
         ++labelIndex) {
      if ((labelIndex & 0x3fU) == 0 && shouldCancelMapRenderWork())
        return false;
      const auto &label = block->labelData.labels[labelIndex];
      // Relief can lift a street from below the view into it.
      if (label.rank > LOWEST_RANK || zoom < label.minZoom ||
          zoom > label.maxZoom ||
          label.polylineIndex >= block->polylineCount() ||
          (!terrain &&
           !map_label_block::reaches(
               label, view.min.x - VIEW_MARGIN, view.min.y - VIEW_MARGIN,
               view.max.x + VIEW_MARGIN, view.max.y + VIEW_MARGIN)))
        continue;
      namesByRank[label.rank].push_back({static_cast<uint16_t>(blockIndex),
                                         static_cast<uint16_t>(labelIndex)});
    }
  }
  // Gathering by rank before the layout sort ensures that dense local roads
  // cannot crowd out high-priority road names merely due to block order.
  for (const auto &names : namesByRank) {
    for (size_t nameIndex = 0; nameIndex < names.size() &&
                               options.size() < MAX_GATHERED_CANDIDATES;
         ++nameIndex) {
      if ((nameIndex & 0x3fU) == 0 && shouldCancelMapRenderWork())
        return false;
      const auto [blockIndex, labelIndex] = names[nameIndex];
      MapBlock *block = memCache.blocks[blockIndex];
      const Point16 blockCenter =
          labelCenter.toPoint16() - block->offset.toPoint16();
      const auto &label = block->labelData.labels[labelIndex];
      const auto road = block->polylineAt(label.polylineIndex);
      if (!isLineVisible(road.typeId, road.color, road.width, style))
        continue;

      const auto selection =
          map_label_selection::select(label, style.labelLanguageMode);
      if (selection.count == 0)
        continue;

      RenderItem item;
      item.key = (static_cast<uint32_t>(blockIndex + 1U) << 16U) |
                 static_cast<uint32_t>(labelIndex + 1U);
      bool validRuns = true;
      float measuredWidth = 0;
      for (uint8_t line = 0; line < selection.count; ++line) {
        const uint16_t runId = selection.lines[line]->runIds[sizeId];
        if (runId == 0 || runId > block->labelData.runs.size()) {
          validRuns = false;
          break;
        }
        item.runs[line] = &block->labelData.runs[runId - 1U];
        item.widths[line] = runWidth(*item.runs[line]);
        measuredWidth = std::max(measuredWidth, item.widths[line]);
      }
      if (!validRuns || measuredWidth <= 0)
        continue;
      item.runCount = selection.count;
      const size_t itemIndex = items.size();
      items.push_back(item);
      itemByKey[item.key] = itemIndex;
      const float measuredHeight =
          fontPixels[sizeId] * selection.count +
          (selection.count == 2 ? 4.0F : 0.0F) + 6.0F;

      for (const auto &candidate : label.candidates) {
        if (options.size() >= MAX_GATHERED_CANDIDATES)
          break;
        const Point16 start = transformed(
            Point16(candidate.startX, candidate.startY), blockCenter);
        const Point16 end =
            transformed(Point16(candidate.endX, candidate.endY), blockCenter);
        const float dx = static_cast<float>(end.x - start.x);
        const float dy = static_cast<float>(end.y - start.y);
        float centerX = (start.x + end.x) * 0.5F;
        float centerY = (start.y + end.y) * 0.5F;
        float length = std::hypot(dx, dy);
        float angle = style.labelOrientation == 0 ? std::atan2(dy, dx) : 0;
        if (angle > LABEL_PI * 0.5F)
          angle -= LABEL_PI;
        else if (angle < -LABEL_PI * 0.5F)
          angle += LABEL_PI;
        if (projection != nullptr) {
          const map_transform::WorldPoint a{double(block->offset.x) + candidate.startX,
                                            double(block->offset.y) + candidate.startY};
          const map_transform::WorldPoint b{double(block->offset.x) + candidate.endX,
                                            double(block->offset.y) + candidate.endY};
          map_camera::LabelSegment segment;
#if FIRMWARE_DIAGNOSTICS
          if (terrain) {
            if (shouldCancelMapRenderWork())
              return false;
            if (block->terrain.empty())
              continue;
            segment = terrain->label(block->terrain.front(), road.identity, a, b,
                                     measuredWidth, style.labelOrientation == 0);
          } else
#endif
            segment = map_camera::projectLabel(*projection, a, b, style.labelOrientation == 0);
          if (!segment.valid)
            continue;
          centerX = static_cast<float>(segment.x - context.labelGutter);
          centerY = static_cast<float>(segment.y - context.labelGutter);
          angle = static_cast<float>(segment.angle);
          length = static_cast<float>(segment.length);
        }
        if (length < measuredWidth + 12.0F)
          continue;
        options.push_back(
            {item.key,
             label.repeatGroup,
             static_cast<uint16_t>(blockIndex),
             static_cast<uint16_t>(labelIndex),
             label.rank,
             candidate.quality,
             centerX,
             centerY,
             angle,
             measuredWidth + 6.0F,
             measuredHeight});
      }
    }
  }

  if (options.empty())
    return terrain || drawContourLabels(viewPort, memCache, surface, zoom,
                                        rotation, context, projection);
  MapLabelLayoutVector<map_label_layout::ReservedRegion> reserved =
      poiReservedRegions;
  if (markerVisible) {
    const float markerSize = static_cast<float>(
        navigation_visual_style::POSITION_MARKER_BASE_SIZE *
        std::max<uint8_t>(1, context.markerScale));
    reserved.push_back({markerX, markerY, markerSize, markerSize});
  }
  if (guidance)
    reserved.push_back(
        {screenWidth * 0.5F, 34.0F, static_cast<float>(screenWidth), 68.0F});
  const size_t gatheredOptions = options.size();
  map_label_layout::Diagnostics layoutDiagnostics;
  const uint32_t layoutStartMs = MAPIO_TIME_MS();
  const bool layoutCacheHit = !terrain && labelLayoutCache.valid &&
                              labelLayoutCache.key == cacheKey;
  MapLabelLayoutVector<map_label_layout::Placement> placements;
  if (layoutCacheHit) {
    placements = labelLayoutCache.placements;
    layoutDiagnostics = labelLayoutCache.diagnostics;
  } else {
    std::function<bool(const map_label_layout::Option &)> supportsPlacement;
#if FIRMWARE_DIAGNOSTICS
    if (terrain) {
      supportsPlacement = [terrain, gutter = context.labelGutter](
                              const map_label_layout::Option &option) {
        return terrain->supportsLabel(int32_t(option.centerX) + gutter,
                                      int32_t(option.centerY) + gutter,
                                      option.width, option.height,
                                      option.angleRadians);
      };
    }
#endif
    placements = map_label_layout::place(
        std::move(options),
        {static_cast<float>(screenWidth), static_cast<float>(screenHeight),
         terrain && MAP_RENDER_ROUND_VIEWPORT},
        style.labelDensity, reserved, &layoutDiagnostics, supportsPlacement);
    if (!terrain) {
      labelLayoutCache.key = cacheKey;
      labelLayoutCache.placements = placements;
      labelLayoutCache.diagnostics = layoutDiagnostics;
      labelLayoutCache.valid = true;
    }
  }
  const uint32_t layoutMs = MAPIO_TIME_MS() - layoutStartMs;
  const uint32_t drawLabelsStartMs = MAPIO_TIME_MS();

  uint16_t *pixels = surface.color.pixels;
  const uint32_t stride = surface.color.stridePixels;
  uint8_t *alphaPixels = transparentSurface ? surface.alpha : nullptr;
  const uint32_t alphaStride =
      transparentSurface ? surface.alphaStrideBytes : 0U;
  const map_surface::Rgb565Surface *contrastSurface = surface.contrast;
  const int32_t contrastOffsetX = surface.contrastOffsetX;
  const int32_t contrastOffsetY = surface.contrastOffsetY;
  for (const auto &placement : placements) {
    if (shouldCancelMapRenderWork())
      return false;
    const auto itemPosition = itemByKey.find(placement.option.labelKey);
    if (itemPosition == itemByKey.end())
      continue;
    const RenderItem &item = items[itemPosition->second];
    const int32_t centerX = static_cast<int32_t>(placement.option.centerX);
    const int32_t centerY = static_cast<int32_t>(placement.option.centerY);
    if (centerX < 0 || centerX >= screenWidth || centerY < 0 ||
        centerY >= screenHeight)
      continue;
    uint16_t fillColor = 0x0000U;
    uint16_t haloColor = 0xffffU;
    uint16_t background = 0;
    bool hasBackgroundSample = false;
    if (!transparentSurface) {
      background = pixels[centerY * stride + centerX];
      hasBackgroundSample = true;
    } else if (contrastSurface != nullptr && contrastSurface->valid()) {
      const int32_t contrastX = centerX + contrastOffsetX;
      const int32_t contrastY = centerY + contrastOffsetY;
      if (contrastSurface->contains(contrastX, contrastY)) {
        background = contrastSurface->pixels[
            static_cast<size_t>(contrastY) * contrastSurface->stridePixels +
            static_cast<size_t>(contrastX)];
        hasBackgroundSample = true;
      }
    }
    if (hasBackgroundSample) {
      const uint32_t luminance =
          ((background >> 11U) & 0x1fU) * 299U * 255U / 31U +
          ((background >> 5U) & 0x3fU) * 587U * 255U / 63U +
          (background & 0x1fU) * 114U * 255U / 31U;
      fillColor = luminance > 128000U ? 0x0000U : 0xffffU;
      haloColor = luminance > 128000U ? 0xffffU : 0x0000U;
    }
    const map_label_rasterizer::TransformQ15 transform{
        centerX,
        centerY,
        static_cast<int32_t>(std::lround(
            std::cos(placement.option.angleRadians) *
            map_label_rasterizer::kQ15One)),
        static_cast<int32_t>(std::lround(
            std::sin(placement.option.angleRadians) *
            map_label_rasterizer::kQ15One))};
    const int32_t fontHeight = static_cast<int32_t>(fontPixels[sizeId]);
    const int32_t totalHeight =
        fontHeight * item.runCount + (item.runCount == 2 ? 4 : 0);

    for (uint8_t pass = 0; pass < 2; ++pass) {
      for (uint8_t line = 0; line < item.runCount; ++line) {
        const auto &run = *item.runs[line];
        int32_t totalAdvance26_6 = 0;
        for (const auto &glyph : run.glyphs)
          totalAdvance26_6 += glyph.xAdvance26_6;
        int32_t penX26_6 = -std::abs(totalAdvance26_6) / 2;
        const int32_t baselineY26_6 =
            -totalHeight * 32 + line * (fontHeight + 4) * 64 +
            fontHeight * 50;
        for (const auto &glyph : run.glyphs) {
          map_font_asset::GlyphBitmap bitmap;
          if (!labelFontAsset.loadGlyph(glyph.glyphId, sizeId, bitmap)) {
            const char *error = map_font_asset::runtimeErrorCode(
                labelFontAsset.runtimeError());
            MAPIO_LOG("MAPIO: label-font-failure code=%s consecutive=%u "
                      "healthy=%u\n",
                      error, (unsigned)labelFontAsset.consecutiveFailures(),
                      (unsigned)labelFontAsset.healthy());
            if (!labelFontAsset.healthy()) {
              streetLabelFontHealthy.store(false, std::memory_order_release);
              streetLabelRuntimeFailure.store(labelFontAsset.runtimeError(),
                                              std::memory_order_release);
              labelLayoutCache.clear();
            }
            return true; // Keep the base map visible on any asset I/O failure.
          }
          const int32_t glyphX26_6 = penX26_6 + glyph.xOffset26_6 +
                                     bitmap.bearingX * 64;
          const int32_t glyphY26_6 = baselineY26_6 - glyph.yOffset26_6 -
                                     bitmap.bearingY * 64;
          const bool drawn =
              transparentSurface
                  ? map_label_rasterizer::drawGlyphPassRgb565A8(
                        pixels, alphaPixels, screenWidth, screenHeight,
                        stride, alphaStride, bitmap.fill, bitmap.distance,
                        bitmap.width, bitmap.height, glyphX26_6, glyphY26_6,
                        transform, pass, fillColor, haloColor,
                        shouldCancelMapRenderWork)
                  : map_label_rasterizer::drawGlyphPass(
                        pixels, screenWidth, screenHeight, stride, bitmap.fill,
                        bitmap.distance, bitmap.width, bitmap.height,
                        glyphX26_6, glyphY26_6, transform, pass, fillColor,
                        haloColor, shouldCancelMapRenderWork, surface.glyphCoverage);
          if (!drawn)
            return false;
          penX26_6 += glyph.xAdvance26_6;
        }
      }
    }
  }
  MAPIO_LOG(
      "MAPIO: labels gathered=%u invalid=%u duplicate=%u outside=%u "
      "collisionTested=%u collision=%u capacity=%u accepted=%u "
      "layoutCacheHit=%u layoutMs=%lu drawMs=%lu totalMs=%lu "
      "cacheHit=%lu cacheMiss=%lu cacheEvict=%lu cacheBytes=%u "
      "decodedBlockPeakBytes=%u\n",
      (unsigned)gatheredOptions,
      (unsigned)layoutDiagnostics.invalidOrDensityRejected,
      (unsigned)layoutDiagnostics.duplicateRejected,
      (unsigned)layoutDiagnostics.outsideScreenRejected,
      (unsigned)layoutDiagnostics.collisionTested,
      (unsigned)layoutDiagnostics.collisionRejected,
      (unsigned)layoutDiagnostics.capacityRejected,
      (unsigned)placements.size(), (unsigned)layoutCacheHit,
      (unsigned long)layoutMs,
      (unsigned long)(MAPIO_TIME_MS() - drawLabelsStartMs),
      (unsigned long)(MAPIO_TIME_MS() - labelStartMs),
      (unsigned long)(labelFontAsset.cacheHits() - cacheHitsBefore),
      (unsigned long)(labelFontAsset.cacheMisses() - cacheMissesBefore),
      (unsigned long)(labelFontAsset.cacheEvictions() - cacheEvictionsBefore),
      (unsigned)labelFontAsset.cachedBytes(), (unsigned)peakDecodedLabelBytes);
  return terrain || drawContourLabels(viewPort, memCache, surface, zoom, rotation, context,
                           projection, placements);
}

bool Maps::drawStreetLabels(ViewPort &viewPort, MemCache &memCache,
                            lv_obj_t *canvas, uint8_t zoom, double rotation,
                            const ScreenMapRenderSettings &style) {
  RenderContext context = captureRenderContext();
  context.style = style;
  map_surface::Rgb565Surface contrast{};
  int32_t offsetX = 0;
  int32_t offsetY = 0;
  if (canvas != nullptr && canvasMap != nullptr) {
    contrast = rgb565SurfaceForCanvas(canvasMap);
    offsetX = lv_obj_get_x_aligned(canvas) - lv_obj_get_x_aligned(canvasMap);
    offsetY = lv_obj_get_y_aligned(canvas) - lv_obj_get_y_aligned(canvasMap);
  }
  const map_surface::Rgb565Surface *contrastPtr =
      contrast.valid() ? &contrast : nullptr;
  return drawStreetLabels(
      viewPort, memCache,
      labelSurfaceForCanvas(canvas, contrastPtr, offsetX, offsetY), zoom,
      rotation, context);
}

#if FIRMWARE_DIAGNOSTICS
static constexpr uint32_t kTerrainRoadMask =
    MAP_VISIBILITY_MAJOR_ROADS | MAP_VISIBILITY_LOCAL_STREETS |
    MAP_VISIBILITY_SERVICE_ROADS | MAP_VISIBILITY_PATHS | MAP_VISIBILITY_TRACKS;

bool Maps::drawTerrainLines(ViewPort &viewPort, MemCache &memCache,
                            uint8_t zoom, const RenderContext &context,
                            map_terrain::LineSurface &lines, bool names,
                            RasterDiagnostics *diagnostics) {
  const auto draw = [&](size_t bi, const auto &points, size_t offset,
                        size_t count, uint16_t color, uint8_t width,
                        const void *road, uint32_t *visibleSegments = nullptr) {
    const auto *block = memCache.blocks[bi];
    const auto world = [&](const auto &p) -> map_transform::WorldPoint {
      return {double(block->offset.x) + p.x, double(block->offset.y) + p.y};
    };
    for (size_t i = 1; i < count; ++i) {
      if (!lines.segment(bi, block->terrain.front(),
                         world(points[offset + i - 1]),
                         world(points[offset + i]), color, width, road,
                         shouldCancelMapRenderWork, visibleSegments))
        return false;
    }
    return true;
  };
  if (context.style.visibilityMask &
      map_profile_protocol::VISIBILITY_CONTOURS) {
    std::array<ContourCandidate, 128> admitted{};
    size_t count = 0;
    uint32_t candidates = 0;
    if (!admitContours(viewPort, memCache, zoom, admitted, count, candidates,
                       &lines))
      return false;
    count = map_terrain::retainContourRecords(
        admitted.data(), count, [](const ContourCandidate &entry) {
          return entry.block->contourData.records[entry.record].pointCount - 1;
        });
    if (diagnostics) {
      diagnostics->candidateContours = candidates;
      diagnostics->suppressedContours = candidates - count;
    }
    for (bool index : {false, true}) {
      for (size_t i = 0; i < count; ++i) {
        const auto &entry = admitted[i];
        const auto *block = entry.block;
        if (entry.index != index || block->terrain.empty())
          continue;
        const auto bi =
            std::find(memCache.blocks.begin(), memCache.blocks.end(), block) -
            memCache.blocks.begin();
        const auto &record = block->contourData.records[entry.record];
        if (!draw(bi, block->contourData.points, record.pointOffset,
                  record.pointCount, index ? 0x8BCA : 0xBCF0, index ? 2 : 1,
                  nullptr, diagnostics ? &diagnostics->renderedContourSegments
                                       : nullptr))
          return false;
      }
    }
  }
  if (!(context.style.visibilityMask & kTerrainRoadMask))
    return true;
  for (size_t bi = 0; bi < memCache.blocks.size(); ++bi) {
    const auto *block = memCache.blocks[bi];
    if (!block || !block->inView || block->terrain.empty())
      continue;
    auto style = context.style;
    style.visibilityMask = map_profile_protocol::visibilityMaskForMapVersion(
        style.visibilityMask, block->formatVersion);
    const BBox local = viewPort.bbox - block->offset;
    for (size_t lineIndex = 0; lineIndex < block->polylineCount(); ++lineIndex) {
      const auto road = block->polylineAt(lineIndex);
      if (shouldCancelMapRenderWork())
        return false;
      const auto kind = road.typeId
                            ? visibilityClassForTypeId(road.typeId)
                            : legacyLineVisibilityClass(road.color, road.width);
      if (kind != VisibilityClass::MajorRoad &&
          kind != VisibilityClass::LocalStreet &&
          kind != VisibilityClass::ServiceRoad &&
          kind != VisibilityClass::Path && kind != VisibilityClass::Track)
        continue;
      if (!isClassVisible(kind, style) || zoom > road.maxZoom ||
          !road.bbox.intersects(local))
        continue;
      const auto color = map_line_style::displayColor(
          road.typeId, road.color, road.width, context.guidanceScreenActive);
      const auto width = shouldBoostLineWidth(road.typeId, road.width)
                             ? style.streetLineWidth
                             : road.width;
      if (!draw(bi, road.points, 0, road.points.size(), color, width,
                names ? road.identity : nullptr))
        return false;
    }
  }
  return true;
}
#endif

bool Maps::drawFrameLabels(ViewPort &viewPort, MemCache &memCache,
                           map_surface::Rgb565Surface surface, uint8_t zoom,
                           double rotation, const RenderContext &context,
                           const map_projection::Projection &projection,
                           const map_terrain::LineSurface *terrain,
                           BuildingCoverage *coverage) {
  map_surface::LabelSurface labelSurface;
  labelSurface.color = surface;
  if (coverage) {
    labelSurface.glyphCoverage.context = coverage;
    labelSurface.glyphCoverage.mark = [](void *mask, int32_t x, int32_t y) {
      static_cast<BuildingCoverage *>(mask)->paintSpan(y, x, x + 1, true);
    };
  }
  const map_projection::Projection *labelProjection =
      terrain ? &projection : nullptr;
  if ((terrain || map_profile_protocol::STABLE_CAMERA_ENABLED) &&
      context.labelViewportWidth > 0 && context.labelViewportHeight > 0) {
    // Layout and raster in the visible crop, not the overscan gutter.
    const size_t gutter = context.labelGutter;
    if (gutter * 2 + context.labelViewportWidth > size_t(surface.width) ||
        gutter * 2 + context.labelViewportHeight > size_t(surface.height))
      return false;
    labelSurface.color.pixels += gutter * surface.stridePixels + gutter;
    labelSurface.color.width = context.labelViewportWidth;
    labelSurface.color.height = context.labelViewportHeight;
    labelSurface.glyphCoverage.offset = gutter;
    labelProjection = &projection;
  }
  return drawStreetLabels(viewPort, memCache, labelSurface, zoom, rotation,
                          context, labelProjection, terrain);
}

/**
 * @brief Generate vectorized map
 *
 * @param viewPort
 * @param memblocks
 * @param map -> Map Sprite
 * @param zoom -> Zoom Level
 */
bool Maps::readVectorMap(
    ViewPort &viewPort, MemCache &memCache,
    map_surface::Rgb565Surface surface, uint8_t zoom, double rotation,
    const map_projection::Projection &projection, const RenderContext &context,
    bool drawLabels, bool suppressBuildings,
    RasterDiagnostics *diagnostics,
    [[maybe_unused]] std::shared_ptr<const NavigationTerrain> *navigationTerrain,
    std::shared_ptr<const BuildingCoverage> *buildingCoverage,
    uint32_t *exitPreviewSegments) {
  const bool exitPreview = exitPreviewSegments != nullptr;
  if (diagnostics != nullptr)
    *diagnostics = {};
  if (!surface.valid())
    return false;

  ScreenMapRenderSettings style = context.style;
  const bool mapNavigationActive = context.guidanceScreenActive;
  const uint32_t drawStartMs = MAPIO_TIME_MS();
  const auto stageTime = [diagnostics]() { return diagnostics ? millis() : 0U; };
  const uint32_t drawProfileStart = stageTime();
  const auto visual = mapVisualStyle(context.tuning.profile, context.style.show3DDetails);
  const auto &palette = map_visual_palette::forTheme(visual.theme);
  const bool enhanced = visual.enhancedPalette();
  // Replay-only comparison of the coverage mask with a full-frame reference.
  const bool referenceCoverage = !board::display::monochrome &&
      renderer_tuning::isDesignReplay(context.tuning.profile) &&
      context.tuning.profile == renderer_tuning::Profile::DesignNightReference;
  std::shared_ptr<BuildingCoverage> coverage;
  surface.clear(enhanced ? palette.land : kMapBackgroundColor);
  poiReservedRegions.clear();
  poiLayoutSignature = 1469598103934665603ULL;

  if (!Maps::isMapFound.load(std::memory_order_acquire) ||
      memCache.blocks.empty()) {
    MAPIO_LOG("MAPIO: raw-map ok=1 mapFound=0 blocks=%u totalMs=%lu\n",
              (unsigned)memCache.blocks.size(),
              (unsigned long)(MAPIO_TIME_MS() - drawStartMs));
    return true;
  }

#if FIRMWARE_DIAGNOSTICS
  if (style.visibilityMask & map_terrain::HEIGHT) {
    static_assert(map_projection::kHorizontalOverlayInset ==
                      double(map_terrain::STEP),
                  "Route and friend overlays stay one terrain cell inside the "
                  "horizontal scene the mesh is certain to cover.");
    struct Face {
      map_terrain::SurfacePolygon polygon;
      const MapBlock *block;
      uint8_t x, y, blockIndex;
    };
    [[maybe_unused]] const uint32_t terrainMeshStartMs = MAPIO_TIME_MS();
    std::vector<Face, PsramAllocator<Face>> faces;
    faces.reserve(map_terrain::kMaximumFaces);
    [[maybe_unused]] size_t capDroppedFaces = 0;
    map_terrain::Node origin{};
    for (const auto *b : memCache.blocks)
      if (b && !b->terrain.empty() &&
          b->terrain[0].sample(viewPort.center.x, viewPort.center.y, origin))
        break;
    const double heightScale =
        map_transform::worldToScreenScale(zoom) *
        map_projection::mercatorScaleForLatitude(
            (std::atan(std::sinh(viewPort.center.y / 6378137.0)) * 180.0 /
             3.141592653589793)) *
        .76;

    const auto scene = projection.isHorizontal()
        ? std::optional<map_transform::WorldBounds>(projection.worldBounds())
        : std::nullopt;
    for (size_t bi = 0; bi < memCache.blocks.size(); ++bi) {
      const auto *block = memCache.blocks[bi];
      if (block && !block->terrain.empty()) {
        terrainPackHasGrid = true;
        const auto &grid = block->terrain[0];
        if (shouldCancelMapRenderWork())
          return false;
        constexpr std::pair<int, int> fullRange{0, int(map_terrain::SIDE) - 1};
        const auto xsRange = scene
            ? map_terrain::sceneCellRange(scene->min.x, scene->max.x, grid.bx) : fullRange;
        const auto ysRange = scene
            ? map_terrain::sceneCellRange(scene->min.y, scene->max.y, grid.by) : fullRange;
        for (int y = ysRange.first; y < ysRange.second; ++y)
          for (int x = xsRange.first; x < xsRange.second; ++x) {
            if (shouldCancelMapRenderWork())
              return false;
            const int xs[] = {x, x + 1, x + 1, x}, ys[] = {y, y, y + 1, y + 1};
            Face face{};
            bool valid = true;
            std::array<map_terrain::TerrainGroundVertex, 4> corners{};
            for (int i = 0; i < 4; ++i) {
              const auto &n = grid.nodes[ys[i] * map_terrain::SIDE + xs[i]];
              if (n.height == map_terrain::NO_DATA) {
                valid = false;
                break;
              }
              const map_transform::WorldPoint world{
                  double(grid.bx) * 4096 + xs[i] * map_terrain::STEP,
                  double(grid.by) * 4096 + ys[i] * map_terrain::STEP};
              if (!projection.sceneContains(world)) {
                valid = false;
                break;
              }
              corners[i] = {projection.groundForWorld(world),
                            (n.height - origin.height) * heightScale,
                            float(xs[i] - x), float(ys[i] - y)};
            }
            if (!valid)
              continue;
            face.polygon = map_terrain::projectCell(projection, corners);
            if (face.polygon.count == 0)
              continue;
            const auto box = map_terrain::screenBox(face.polygon);
            if (box.maxX < 0 || box.maxY < 0 || box.minX >= surface.width ||
                box.minY >= surface.height)
              continue;
            face.block = block;
            face.blockIndex = bi;
            face.x = uint8_t(x);
            face.y = uint8_t(y);
            if (!map_terrain::keepNearestFace(faces, face,
                                              map_terrain::kMaximumFaces))
              ++capDroppedFaces;
          }
      }
    }
    if (!faces.empty()) {
      if (projection.isHorizontal())
        surface.clear(0xb65a); // Muted sky behind the terrain silhouette.
      std::sort(faces.begin(), faces.end(), [](const Face &a, const Face &b) {
        return a.polygon.depth < b.polygon.depth;
      });
      [[maybe_unused]] size_t areaPixels = 0;
      const auto budgeted = map_terrain::firstFaceWithinBudget(
          faces, surface.width, surface.height,
          map_terrain::kMaximumFaceFillPixels, areaPixels,
          [] { return shouldCancelMapRenderWork(); });
      if (!budgeted)
        return false;
      const size_t firstFace = *budgeted;
      [[maybe_unused]] const uint32_t terrainDrawStartMs = MAPIO_TIME_MS();
      static_assert(MAPBLOCKS_MAX <= map_terrain::LineSurface::maxBlocks);
      const bool roads = style.visibilityMask & kTerrainRoadMask;
      const bool contours =
          style.visibilityMask & map_profile_protocol::VISIBILITY_CONTOURS;
      const bool names =
          roads && drawLabels && style.labelDensity && labelFontAsset.healthy();
      std::unique_ptr<uint16_t, decltype(&free)> owners(
          roads || contours ? static_cast<uint16_t *>(heap_caps_calloc(
                                  size_t(surface.width) * surface.height,
                                  sizeof(uint16_t), MALLOC_CAP_SPIRAM))
                            : nullptr,
          &free);
      if ((roads || contours) && !owners) {
        if (diagnostics)
          diagnostics->allocationFallback = true;
        ESP_LOGW(TAG, "Rendering relief only after terrain line allocation failed");
      }
      map_terrain::LineSurface lines(surface, owners.get(), projection,
                                     origin.height, heightScale);
      // Stable Map + Navigation presents the accepted raster centered and
      // untransformed. The physical circle also covers a shorter toolbar view.
      const map_terrain::RoundTerrainCrop panel{
          surface.width / 2, surface.height / 2,
          std::max(context.labelViewportWidth, context.labelViewportHeight) / 2 +
              MAP_RENDER_SAFETY_PIXELS};
      const bool cropNavigation = mapNavigationActive && MAP_RENDER_ROUND_VIEWPORT &&
          map_profile_protocol::STABLE_CAMERA_ENABLED && context.labelViewportWidth &&
          context.labelViewportHeight &&
          surface.width == context.labelViewportWidth + 2 * context.labelGutter &&
          surface.height == context.labelViewportHeight + 2 * context.labelGutter;
      size_t filledPixels = 0;
      for (size_t index = firstFace; index < faces.size(); ++index) {
        const auto &face = faces[index];
        if (shouldCancelMapRenderWork())
          return false;
        const auto box = map_terrain::screenBox(face.polygon);
        const auto &fineShade = face.block->fineShade;
        const auto cell =
            map_terrain::LineSurface::cellId(face.blockIndex, face.x, face.y);
        if (owners)
          lines.admit(cell, face.polygon, face.block->terrain.front());
        if (!map_terrain::drawTintedFace(
                surface, face.polygon, face.block->terrain.front(),
                fineShade.empty() ? nullptr : &fineShade.front(), face.x,
                face.y, box.minY, box.maxY,
                [] { return shouldCancelMapRenderWork(); }, &filledPixels,
                owners.get(), cell, cropNavigation ? &panel : nullptr))
          return false;
      }
      [[maybe_unused]] const uint32_t lineStartMs = MAPIO_TIME_MS();
      if (owners && !drawTerrainLines(viewPort, memCache, zoom, context, lines,
                                      names, diagnostics))
        return false;
      [[maybe_unused]] const uint32_t nameStartMs = MAPIO_TIME_MS();
      if (names && lines.hasNamedStrokes()) {
        try {
          if (!drawFrameLabels(viewPort, memCache, surface, zoom, rotation, context,
                               projection, &lines))
            return false;
        } catch (const std::bad_alloc &) {
          if (diagnostics)
            diagnostics->allocationFallback = true;
          ESP_LOGW(TAG, "Terrain label workspace unavailable");
        }
      }
      // Navigation keeps its own grids for live overlays. Release the large
      // pixel plane before reserving that snapshot on memory-constrained maps.
      owners.reset();
      // One line per terrain frame, for measuring the budgets on a device.
      MAPIO_LOG(
          "MAPIO: terrain zoom=%u surface=%ux%u faces=%u drawn=%u "
          "capDropped=%u budgetDropped=%u areaPixels=%u filledPixels=%u "
          "meshMs=%lu drawMs=%lu lineMs=%lu nameMs=%lu contours=%u "
          "suppressedContours=%u contourSegments=%u\n",
          (unsigned)zoom, (unsigned)surface.width, (unsigned)surface.height,
          (unsigned)(faces.size() + capDroppedFaces),
          (unsigned)(faces.size() - firstFace), (unsigned)capDroppedFaces,
          (unsigned)firstFace, (unsigned)areaPixels, (unsigned)filledPixels,
          (unsigned long)(terrainDrawStartMs - terrainMeshStartMs),
          (unsigned long)(lineStartMs - terrainDrawStartMs),
          (unsigned long)(nameStartMs - lineStartMs),
          (unsigned long)(MAPIO_TIME_MS() - nameStartMs),
          diagnostics ? unsigned(diagnostics->candidateContours) : 0,
          diagnostics ? unsigned(diagnostics->suppressedContours) : 0,
          diagnostics ? unsigned(diagnostics->renderedContourSegments) : 0);
      if (mapNavigationActive && navigationTerrain) {
        auto terrain = std::make_shared<NavigationTerrain>();
        terrain->originHeight = origin.height;
        terrain->pixelsPerMeter = heightScale;
        terrain->grids.reserve(memCache.blocks.size());
        for (const auto *block : memCache.blocks)
          if (block && !block->terrain.empty())
            terrain->grids.push_back(block->terrain.front());
        *navigationTerrain = std::move(terrain);
      }
      return true;
    }
    // In a hole, preserve the fallback background without projecting the
    // optional lines on flat ground. Maps without elevation grids still use
    // the existing flat map and navigation renderer with its own settings.
    if (terrainPackHasGrid.value_or(true)) {
      if (mapNavigationActive && navigationTerrain)
        *navigationTerrain = std::make_shared<NavigationTerrain>();
      style.visibilityMask &=
          ~(kTerrainRoadMask | map_profile_protocol::VISIBILITY_CONTOURS);
      drawLabels = false;
    }
  }
#endif

  Polygon projectedPolygon;
  std::vector<int16_t, PsramAllocator<int16_t>> polygonScanlineNodes;
  std::vector<map_projection::GroundPoint,
              PsramAllocator<map_projection::GroundPoint>>
      groundPolygon;
  std::vector<map_projection::GroundPoint,
              PsramAllocator<map_projection::GroundPoint>>
      clippedGroundPolygon;
  uint32_t projectionClippedCount = 0;
  uint32_t projectionRejectedCount = 0;

  for (MapBlock *block : memCache.blocks) {
    if (shouldCancelMapRenderWork())
      return false;
    if (block == nullptr || !block->inView)
      continue;

    ScreenMapRenderSettings blockStyle = style;
    blockStyle.visibilityMask =
        map_profile_protocol::visibilityMaskForMapVersion(
            style.visibilityMask, block->formatVersion);
    const BBox localViewport = viewPort.bbox - block->offset;
    const auto worldPoint = [&](Point16 point) -> map_transform::WorldPoint {
      return {static_cast<double>(point.x) + block->offset.x,
              static_cast<double>(point.y) + block->offset.y};
    };

    const size_t polygonCount = block->polygonCount();
    std::vector<uint8_t, PsramAllocator<uint8_t>> reached(polygonCount, 0);
    const int minCellX =
        std::max(0, static_cast<int>(localViewport.min.x >> CELL_SHIFT));
    const int maxCellX = std::min(
        GRID_SIZE - 1,
        static_cast<int>(localViewport.max.x >> CELL_SHIFT));
    const int minCellY =
        std::max(0, static_cast<int>(localViewport.min.y >> CELL_SHIFT));
    const int maxCellY = std::min(
        GRID_SIZE - 1,
        static_cast<int>(localViewport.max.y >> CELL_SHIFT));
    size_t polygonChecks = 0;

    const auto drawPolygonRecord = [&](size_t polygonIndex) -> bool {
      if ((polygonChecks++ & 0x0fU) == 0 && shouldCancelMapRenderWork())
        return false;
      const auto polygon = block->polygonAt(polygonIndex);
      if (zoom > polygon.maxZoom || !polygon.bbox.intersects(localViewport) ||
          !isPolygonVisible(polygon.typeId, polygon.color, blockStyle)) {
        return true;
      }

      groundPolygon.clear();
      groundPolygon.reserve(polygon.points.size());
      for (size_t pointIndex = 0; pointIndex < polygon.points.size();
           ++pointIndex) {
        if ((pointIndex & 0x1fU) == 0 && shouldCancelMapRenderWork())
          return false;
        groundPolygon.push_back(
            projection.groundForWorld(worldPoint(polygon.points[pointIndex])));
      }
      const auto *projectedGround = &groundPolygon;
      if (projection.isBirdsEye()) {
        map_projection::clipPolygonToNearPlane(
            projection, groundPolygon, clippedGroundPolygon);
        projectedGround = &clippedGroundPolygon;
        if (clippedGroundPolygon.size() != groundPolygon.size())
          ++projectionClippedCount;
      }
      if (projectedGround->size() < 3) {
        ++projectionRejectedCount;
        return true;
      }

      projectedPolygon.points.clear();
      projectedPolygon.points.reserve(projectedGround->size() + 1U);
      projectedPolygon.color =
          enhanced ? palette.area(polygon.color) : polygon.color;
      if constexpr (board::display::monochrome) {
        // Sparse diagonal area hatching is distinct from roads and route weight.
        projectedPolygon.color = 0xFFFF;
      }
      int16_t minX = 32767;
      int16_t minY = 32767;
      int16_t maxX = -32768;
      int16_t maxY = -32768;
      for (const auto &ground : *projectedGround) {
        const auto projected = projection.projectGround(ground);
        if (!projected.valid)
          continue;
        const Point16 point(
            static_cast<int16_t>(map_transform::quantizePixel(projected.x)),
            static_cast<int16_t>(map_transform::quantizePixel(projected.y)));
        projectedPolygon.points.push_back(point);
        minX = std::min(minX, point.x);
        minY = std::min(minY, point.y);
        maxX = std::max(maxX, point.x);
        maxY = std::max(maxY, point.y);
      }
      if (projectedPolygon.points.size() < 3)
        return true;
      if (!(projectedPolygon.points.front().x ==
                projectedPolygon.points.back().x &&
            projectedPolygon.points.front().y ==
                projectedPolygon.points.back().y)) {
        projectedPolygon.points.push_back(projectedPolygon.points.front());
      }
      projectedPolygon.bbox.min = Point16(minX, minY);
      projectedPolygon.bbox.max = Point16(maxX, maxY);
      const auto &stored = polygon.bbox;
      if (map_area_drawing::tooSmallToDraw(
              maxX - minX, maxY - minY, effectiveMinPolygonSize(blockStyle),
              map_area_drawing::reachesBlockEdge(
                  stored.min.x, stored.min.y, stored.max.x, stored.max.y,
                  1 << MAPBLOCK_SIZE_BITS))) {
        return true;
      }
      projectedPolygon.typeId = polygon.typeId;
      return fillPolygon(projectedPolygon, surface, polygonScanlineNodes);
    };

    if (!block->polygonGrid.empty()) {
      if (!map_area_drawing::drawVisibleAreas(
              block->polygonGrid, GRID_SIZE, minCellX, maxCellX, minCellY,
              maxCellY, polygonCount, reached, drawPolygonRecord))
        return false;
    } else {
      for (size_t polygonIndex = 0; polygonIndex < polygonCount;
           ++polygonIndex) {
        if (!drawPolygonRecord(polygonIndex))
          return false;
      }
    }

  }

  // Terrain is composited before roads, contours, labels and navigation.
#if FIRMWARE_DIAGNOSTICS
  if (style.visibilityMask & map_terrain::MASK) {
    for (int y = 0; y < surface.height; y += 2) {
      if (shouldCancelMapRenderWork())
        return false;
      for (int x = 0; x < surface.width; x += 2) {
        const auto world =
            projection.worldForGround(projection.groundForScreen(x, y));
        map_terrain::Node node{};
        bool found = false;
        for (const auto *block : memCache.blocks)
          if (block && !block->terrain.empty() &&
              block->terrain[0].sample(world.x, world.y, node)) {
            if ((style.visibilityMask & map_terrain::HILLSHADE) &&
                !block->fineShade.empty())
              block->fineShade.front().sample(world.x, world.y, node.shade);
            found = true;
            break;
          }
        if (!found)
          continue;
        for (int dy = 0; dy < 2 && y + dy < surface.height; ++dy)
          for (int dx = 0; dx < 2 && x + dx < surface.width; ++dx) {
            auto &pixel =
                surface.pixels[(y + dy) * surface.stridePixels + x + dx];
            pixel = map_terrain::color(node, style.visibilityMask, pixel);
          }
      }
    }
  }
#endif

  // Contours share the accepted camera, raw surface, worker and semantic
  // cancellation policy. Draw after every area's fill, before any road/route.
  if ((style.visibilityMask & map_profile_protocol::VISIBILITY_CONTOURS) != 0) {
    std::array<ContourCandidate, 128> admitted{};
    size_t admittedCount = 0;
    uint32_t candidates = 0;
    if (!admitContours(viewPort, memCache, zoom, admitted, admittedCount,
                       candidates))
      return false;
    if (diagnostics) {
      diagnostics->candidateContours = candidates;
      diagnostics->suppressedContours = candidates - admittedCount;
    }
    for (bool indexPass : {false, true}) {
      for (size_t candidate = 0; candidate < admittedCount; ++candidate) {
        const auto &value = admitted[candidate];
        if (value.index != indexPass) continue;
        const auto &record = value.block->contourData.records[value.record];
        for (uint16_t point = 1; point < record.pointCount; ++point) {
          if (shouldCancelMapRenderWork()) return false;
          const auto &a = value.block->contourData.points[record.pointOffset + point - 1];
          const auto &b = value.block->contourData.points[record.pointOffset + point];
          auto start = projection.groundForWorld({double(value.block->offset.x) + a.x, double(value.block->offset.y) + a.y});
          auto end = projection.groundForWorld({double(value.block->offset.x) + b.x, double(value.block->offset.y) + b.y});
          if (!projection.clipSegmentToNearPlane(start, end)) continue;
          const auto first = projection.projectGround(start), last = projection.projectGround(end);
          if (!first.valid || !last.valid) continue;
          drawLine(surface, map_transform::quantizePixel(first.x), map_transform::quantizePixel(first.y),
                   map_transform::quantizePixel(last.x), map_transform::quantizePixel(last.y),
                   indexPass ? 0x8BCA : 0xBCF0, indexPass ? 2 : 1);
          if (diagnostics) ++diagnostics->renderedContourSegments;
        }
      }
    }
  }

  const uint32_t roadsStart = stageTime();
  const bool timeRoads = FIRMWARE_DIAGNOSTICS && diagnostics != nullptr &&
                         context.rendererDiagnosticsWindowId != 0;
  const auto roadTime = [timeRoads]() -> uint32_t {
    return timeRoads ? micros() : 0;
  };
  renderer_diagnostics::DrawStageSample::RoadTiming roadTiming{};
  if (timeRoads) {
    for (const auto *block : memCache.blocks) {
      if (block != nullptr) {
        ++roadTiming.residentBlocks;
        roadTiming.activeBlocks += block->inView ? 1U : 0U;
      }
    }
  }
  struct ProjectedRoadStroke {
    float x0, y0, x1, y1;
    uint16_t color;
    uint8_t width;
    bool street;
  };
  // Balanced keeps the single solid stroke and the Enhanced street colors.
  const bool widthsByClass = visual.streetWidthsByClass();
  const bool outlinedStreets = visual.outlinedStreets();
  const auto drawRoadStroke = [&](const ProjectedRoadStroke &stroke, bool casing) {
    if (stroke.street) {
      map_road_raster::drawStreet(surface, stroke.x0, stroke.y0,
          stroke.x1, stroke.y1, stroke.width,
          casing ? palette.streetOutline : stroke.color, casing);
    } else {
      // The projected stroke stores the same int16_t coordinates previously
      // passed to drawLine. A float represents every int16_t exactly.
      drawLine(surface, static_cast<int16_t>(stroke.x0), static_cast<int16_t>(stroke.y0),
               static_cast<int16_t>(stroke.x1), static_cast<int16_t>(stroke.y1),
               stroke.color, stroke.width);
    }
  };

  // Retain one frame's fill strokes while drawing casings. The order remains
  // all casings followed by all fills. Re-run the original fill traversal if
  // the bounded PSRAM workspace cannot hold the frame.
  using RoadStrokes = std::vector<ProjectedRoadStroke, PsramAllocator<ProjectedRoadStroke>>;
  RoadStrokes fillStrokes;
  const size_t maxRoadStrokeCount =
      ((zoom >= 3 ? 160U : 64U) * 1024U) / sizeof(ProjectedRoadStroke);
  bool reuseFillProjection = outlinedStreets && !exitPreview;
  if (reuseFillProjection) {
    try {
      fillStrokes.reserve(maxRoadStrokeCount);
    } catch (const std::bad_alloc &) {
      reuseFillProjection = false;
    }
  }

  const uint16_t exitStreetColor = palette.previewStreet;
  const auto drawRoads = [&](
      bool casing, renderer_diagnostics::DrawStageSample::RoadPass &timing) {
    const uint32_t passStartedUs = roadTime();
    for (MapBlock *block : memCache.blocks) {
      if (shouldCancelMapRenderWork()) return false;
      if (!block || !block->inView) continue;
      ScreenMapRenderSettings blockStyle = style;
      blockStyle.visibilityMask = map_profile_protocol::visibilityMaskForMapVersion(style.visibilityMask, block->formatVersion);
      const BBox localViewport = viewPort.bbox - block->offset;
      const auto worldPoint = [&](Point16 point) -> map_transform::WorldPoint {
        return {double(point.x) + block->offset.x, double(point.y) + block->offset.y};
      };
      for (size_t lineIndex = 0; lineIndex < block->polylineCount(); ++lineIndex) {
        const auto line = block->polylineAt(lineIndex);
        if (shouldCancelMapRenderWork())
          return false;
        if (zoom > line.maxZoom || line.points.size() < 2 ||
            !line.bbox.intersects(localViewport) ||
            !isLineVisible(line.typeId, line.color, line.width, blockStyle)) {
          continue;
        }
        const bool street = (widthsByClass || outlinedStreets || exitPreview) &&
            map_line_style::isStreet(line.typeId, line.color, line.width);
        if (exitPreview && !street)
          continue;
        const bool outlinedStreet = outlinedStreets && street;
        if (casing && !outlinedStreet && !reuseFillProjection)
          continue;
        const uint16_t displayColor =
            board::display::monochrome
                ? 0x0000
            : enhanced
                ? palette.line(line.typeId, line.color, line.width,
                               mapNavigationActive)
                : map_line_style::displayColor(line.typeId, line.color,
                                               line.width, mapNavigationActive);
        uint8_t baseWidth = static_cast<uint8_t>(std::max<int32_t>(line.width, 1));
        if (map_line_style::useClassWidth(visual, street, line.typeId))
          baseWidth = map_profile_protocol::streetWidthForClass(
              baseWidth, blockStyle.streetLineWidth);
        else if (shouldBoostLineWidth(line.typeId, line.width))
          baseWidth = blockStyle.streetLineWidth;
        auto tailGround = projection.groundForWorld(worldPoint(line.points[0]));
        auto tailProjected = projection.projectGround(tailGround);
        for (size_t index = 0; index + 1 < line.points.size(); ++index) {
          if ((index & 0x0fU) == 0 && shouldCancelMapRenderWork())
            return false;
          auto start = tailGround;
          auto projectedStart = tailProjected;
          tailGround =
              projection.groundForWorld(worldPoint(line.points[index + 1]));
          tailProjected = projection.projectGround(tailGround);
          auto projectedEnd = tailProjected;
          if (!projectedStart.valid || !projectedEnd.valid) {
            // Clipping is local to this segment. The next segment starts
            // from the original shared vertex, even when it is offscreen.
            auto end = tailGround;
            if (!projection.clipSegmentToNearPlane(start, end)) {
              ++projectionRejectedCount;
              continue;
            }
            if (!projectedStart.valid)
              projectedStart = projection.projectGround(start);
            if (!projectedEnd.valid)
              projectedEnd = projection.projectGround(end);
          }
          if (!projectedStart.valid || !projectedEnd.valid) {
            ++projectionRejectedCount;
            continue;
          }
          if (exitPreview) {
            float x0 = projectedStart.x, y0 = projectedStart.y;
            float x1 = projectedEnd.x, y1 = projectedEnd.y;
            if (!line_rasterizer::detail::clipLine(x0, y0, x1, y1, 0, 0,
                                                   surface.width - 1, surface.height - 1))
              continue;
            const int ix0 = map_transform::quantizePixel(x0);
            const int iy0 = map_transform::quantizePixel(y0);
            const int ix1 = map_transform::quantizePixel(x1);
            const int iy1 = map_transform::quantizePixel(y1);
            if (line.width >= 5) {
              drawLine(surface, ix0, iy0, ix1, iy1, exitStreetColor, 3);
            } else {
              line_rasterizer::detail::drawThinLine(
                  surface.pixels, surface.width, surface.height, surface.stridePixels,
                  ix0, iy0, ix1, iy1, exitStreetColor);
            }
            ++*exitPreviewSegments;
            continue;
          }
          const uint8_t width = projection.scaledLineWidth(
              baseWidth,
              (projectedStart.depthScale + projectedEnd.depthScale) * 0.5, 24);
          const auto coordinate = [visual, street](double value) {
            return map_line_style::projectedCoordinate(value, visual, street);
          };
          const ProjectedRoadStroke stroke{
              coordinate(projectedStart.x), coordinate(projectedStart.y),
              coordinate(projectedEnd.x), coordinate(projectedEnd.y),
              outlinedStreet ? palette.outlinedStreet : displayColor, width, outlinedStreet};
          // Use the raster coordinates, including legacy rounding. This
          // margin exceeds the outline, feather and cap reach in either
          // stroke kernel. Keep the original endpoints for actual drawing.
          const float margin = stroke.width + 4.f;
          if (outlinedStreets &&
              (std::max(stroke.x0, stroke.x1) < -margin ||
               std::min(stroke.x0, stroke.x1) > float(surface.width - 1) + margin ||
               std::max(stroke.y0, stroke.y1) < -margin ||
               std::min(stroke.y0, stroke.y1) > float(surface.height - 1) + margin)) {
            continue;
          }
          if (casing && reuseFillProjection) {
            if (fillStrokes.size() == maxRoadStrokeCount)
              reuseFillProjection = false;
            else
              fillStrokes.push_back(stroke);
          }

          if (casing && !outlinedStreet)
            continue;
          const uint32_t rasterStartedUs = roadTime();
          drawRoadStroke(stroke, casing);
          timing.rasterizationUs += roadTime() - rasterStartedUs;
        }
      }
    }
    // The rest of the pass includes traversal, filtering, projection and
    // near-plane clipping, including work for rejected geometry.
    timing.projectionUs = roadTime() - passStartedUs - timing.rasterizationUs;
    return true;
  };
  // The full pass will paint joined streets, buildings and annotations.
  if (exitPreview)
    return drawRoads(false, roadTiming.fill) && *exitPreviewSegments != 0;
  if (outlinedStreets && !drawRoads(true, roadTiming.casing))
    return false;
  roadTiming.fillWorkspaceBytes = fillStrokes.capacity() * sizeof(ProjectedRoadStroke);
  if (!reuseFillProjection)
    RoadStrokes{}.swap(fillStrokes);
  if (reuseFillProjection) {
    const uint32_t passStartedUs = roadTime();
    for (size_t index = 0; index < fillStrokes.size(); ++index) {
      if ((index & 0x0fU) == 0 && shouldCancelMapRenderWork())
        return false;
      const uint32_t rasterStartedUs = roadTime();
      drawRoadStroke(fillStrokes[index], false);
      roadTiming.fill.rasterizationUs += roadTime() - rasterStartedUs;
    }
    roadTiming.fill.projectionUs =
        roadTime() - passStartedUs - roadTiming.fill.rasterizationUs;
    roadTiming.reusedFillStrokes = fillStrokes.size();
  } else if (!drawRoads(false, roadTiming.fill)) {
    return false;
  }
  RoadStrokes{}.swap(fillStrokes);
  roadTiming.measured = timeRoads;
  const uint32_t canopySetupStart = stageTime();

  // Fog follows the ground depth between the rider and the top of the visible
  // map. A flat map has no depth and stays clear.
  const map_visual_palette::Fog fog =
      enhanced && projection.isBirdsEye()
          ? map_visual_palette::Fog::upTo(
                projection.groundForScreen(projection.anchorX(),
                                           context.labelGutter).forward)
          : map_visual_palette::Fog{};

  struct MappedCanopy {
    double depth;
    float x, y, baseX, baseY, diameter;
  };
  std::vector<MappedCanopy, PsramAllocator<MappedCanopy>> canopies;
  if (visual.mappedTrees()) {
    // Trees mapped along Orchard Road, drawn only at their own coordinates.
    static constexpr std::array<int32_t, 2> points[] = {
#include "mapOrchardTrees.inc"
    };
    try {
      for (const auto &point : points) {
        if (shouldCancelMapRenderWork())
          return false;
        if (point[0] < viewPort.bbox.min.x || point[0] > viewPort.bbox.max.x ||
            point[1] < viewPort.bbox.min.y || point[1] > viewPort.bbox.max.y)
          continue;
        auto ground = projection.groundForWorld({double(point[0]), double(point[1])});
        const auto base = projection.projectGround(ground);
        const auto crown = projection.projectElevatedGround(ground, 6.5, 1.0003);
        const float diameter = std::clamp(
            12.0 * map_transform::worldToScreenScale(zoom) * crown.depthScale, 5.0, 16.0);
        if (!base.valid || !crown.valid || crown.x + diameter < 0 ||
            crown.y + diameter < 0 || crown.x - diameter >= surface.width ||
            crown.y - diameter >= surface.height)
          continue;
        canopies.push_back({ground.forward, float(crown.x), float(crown.y),
                            float(base.x), float(base.y), diameter});
      }
    } catch (const std::bad_alloc &) {
      canopies.clear();
      MAPIO_LOG("MAPIO: tree canopy workspace allocation failed\n");
    }
    std::sort(canopies.begin(), canopies.end(), [](const auto &a, const auto &b) {
      if (a.depth != b.depth) return a.depth > b.depth;
      return a.x < b.x;
    });
  }
  const uint32_t buildingStageStart = stageTime();
  size_t nextCanopy = 0;
  unsigned windowMarks = 0;
  const auto paintCanopies = [&](double depth) {
    while (nextCanopy < canopies.size() && canopies[nextCanopy].depth >= depth) {
      if (shouldCancelMapRenderWork())
        return false;
      const auto &tree = canopies[nextCanopy++];
      using map_detail_raster::smoothLine;
      const auto &colors = palette.trees[fog.band(tree.depth)];
      const auto clearBuilding = [&](int x, int y) {
        if (coverage && referenceCoverage)
          coverage->paintSpan(y, x, x + 1, false);
        else if (coverage)
          coverage->clearPixel(x, y);
      };
      smoothLine(surface, tree.baseX, tree.baseY, tree.x, tree.y, 1.3f,
                 colors.trunk, clearBuilding);
      smoothLine(surface, tree.x, tree.y, tree.x, tree.y, tree.diameter,
                 colors.crown, clearBuilding);
      const float x = tree.x - tree.diameter * 0.10f;
      const float y = tree.y - tree.diameter * 0.09f;
      smoothLine(surface, x, y, x, y, tree.diameter * 0.73f,
                 colors.highlight, clearBuilding);
    }
    return true;
  };

  struct BuildingItem {
    MapBlock *block = nullptr;
    map_building_block::PackedBuilding building{};
    // map_building_pages::sourceKey of the record, the painter tie-break.
    uint32_t recordIndex = 0;
    double painterDepth = 0.0;
    bool extruded = false;
  };
  map_building_admission::Diagnostics admissionDiagnostics{};
  uint32_t candidateBuildings = 0;
  uint32_t renderedBuildings = 0;
  uint32_t oversizedBuildings = 0;
  uint32_t extrudedP90DistancePx = 0;
  uint32_t extrudedFarthestDistancePx = 0;
  uint32_t courtyardDeferred = 0;
  uint32_t buildingProjectionMs = 0;
  uint32_t buildingDrawMs = 0;
  renderer_diagnostics::DrawStageSample::BuildingSurfaces buildingSurfaces{};
  uint32_t metadataDeferredBuildings = 0;
  bool buildingAllocationFailed = false;
  uint32_t courtyardSnapshotCount = 0;
  size_t largestCourtyardBytes = 0;
  uint32_t buildingFailureInternalHeapFree = 0;
  uint32_t buildingFailureInternalHeapLargest = 0;
  uint32_t buildingFailurePsramFree = 0;
  uint32_t buildingFailurePsramLargest = 0;

  uint64_t buildingContextSignature = 1469598103934665603ULL;
  const auto mixBuildingContext = [&](uint64_t value) {
    buildingContextSignature ^= value;
    buildingContextSignature *= 1099511628211ULL;
  };
  mixBuildingContext(zoom);
  mixBuildingContext(projection.isBirdsEye() ? 1U : 0U);
  mixBuildingContext(style.visibilityMask);
  mixBuildingContext(context.buildings3DEnabled ? 1U : 0U);
  mixBuildingContext(context.birdsEyePerspective);
  const map_building_renderer::RenderRegion buildingRenderRegion{
      viewPort.bbox.min.x, viewPort.bbox.min.y, viewPort.bbox.max.x,
      viewPort.bbox.max.y};
  const bool flatFallbackOnly =
      suppressBuildings || buildingFailureRetryCooldown.shouldSuppress(
                               millis(), buildingContextSignature,
                               buildingRenderRegion);
  const bool buildingsVisible =
      (style.visibilityMask & MAP_VISIBILITY_BUILDINGS) != 0;
  const bool extrusionRequested =
      !flatFallbackOnly &&
      navigation_content_mode::extrudesMapGuidanceBuildings(
          buildingsVisible, context.guidanceScreenActive,
          projection.isBirdsEye(),
          context.buildings3DEnabled);

  // Keep coverage for every source pixel the translated viewport can show.
  if (buildingCoverage && visual.occludedRoute() &&
      (extrusionRequested || (mapNavigationActive && drawLabels &&
                              style.labelDensity != 0)) &&
      map_profile_protocol::STABLE_CAMERA_ENABLED) {
    const int gutter = context.labelGutter;
    const int shiftMargin = context.followViewportShift
        ? map_presentation::kMaximumPerspectiveShift : 0;
    const map_building_coverage::Rect raster{0, 0, surface.width, surface.height};
    const auto bounds = referenceCoverage ? raster : raster.intersection(
        {gutter - shiftMargin, gutter - shiftMargin,
         gutter + context.labelViewportWidth + shiftMargin,
         gutter + context.labelViewportHeight + shiftMargin});
    if (!bounds.empty()) {
      try {
        coverage = std::allocate_shared<BuildingCoverage>(
            PsramAllocator<BuildingCoverage>{}, bounds);
      } catch (const std::bad_alloc &) {
        MAPIO_LOG("MAPIO: building coverage allocation unavailable\n");
      }
    }
  }

  if (buildingsVisible) {
    if (flatFallbackOnly) {
      // FMB v4 removes extrudable buildings from the generic polygon stream,
      // so suppressing the 3D pass must not suppress every building.  This
      // exceptional path keeps a small deterministic nearest set of flat
      // footprints without allocating the normal candidate/sort workspace.
      // It intentionally omits courtyard restoration if memory is already in
      // a failed/cooldown state; preserving a useful flat city is preferable
      // to recursively failing or publishing a building-free frame.
      constexpr size_t kFallbackCandidateLimit = 48;
      constexpr size_t kFallbackPointLimit = 4096;
      constexpr uint64_t kFallbackPixelLimit = 120000;
      std::array<map_building_admission::Candidate,
                 kFallbackCandidateLimit>
          fallbackCandidates{};
      size_t fallbackCandidateCount = 0;
      size_t fallbackVisible = 0;

      const auto retainFallbackCandidate =
          [&](const map_building_admission::Candidate &candidate) {
            if (fallbackCandidateCount < kFallbackCandidateLimit) {
              fallbackCandidates[fallbackCandidateCount++] = candidate;
              return;
            }
            size_t farthest = 0;
            for (size_t index = 1; index < fallbackCandidateCount; ++index) {
              if (map_building_admission::nearer(
                      fallbackCandidates[farthest].key,
                      fallbackCandidates[index].key)) {
                farthest = index;
              }
            }
            if (map_building_admission::nearer(
                    candidate.key, fallbackCandidates[farthest].key)) {
              fallbackCandidates[farthest] = candidate;
            }
          };

      for (MapBlock *block : memCache.blocks) {
        if (shouldCancelMapRenderWork())
          return false;
        if (block == nullptr || !block->inView || block->formatVersion < 4)
          continue;
        const BBox localViewport = viewPort.bbox - block->offset;
        for (const auto &page : block->residentBuildingPages) {
        const auto &buildingSource = page->data;
        for (size_t recordIndex = 0;
             recordIndex < buildingSource.size();
             ++recordIndex) {
          if ((recordIndex & 0x1fU) == 0 && shouldCancelMapRenderWork())
            return false;
          const auto &building = buildingSource[recordIndex];
          const BBox bounds(Point32(building.minX, building.minY),
                            Point32(building.maxX, building.maxY));
          if (!bounds.intersects(localViewport))
            continue;
          size_t pointCount = 0;
          for (const auto &ring : building.rings)
            pointCount += ring.points.size();
          if (pointCount < 3 ||
              pointCount >
                  map_building_renderer::kMaximumRenderedBuildingPointsPerRecord) {
            ++oversizedBuildings;
            continue;
          }

          const double centerX = static_cast<double>(block->offset.x) +
                                 (building.minX + building.maxX) * 0.5;
          const double centerY = static_cast<double>(block->offset.y) +
                                 (building.minY + building.maxY) * 0.5;
          const double dx = centerX - context.presentedWorld.x;
          const double dy = centerY - context.presentedWorld.y;

          double minX = std::numeric_limits<double>::infinity();
          double minY = std::numeric_limits<double>::infinity();
          double maxX = -std::numeric_limits<double>::infinity();
          double maxY = -std::numeric_limits<double>::infinity();
          const std::array<map_transform::WorldPoint, 4> corners{{
              {static_cast<double>(block->offset.x + building.minX),
               static_cast<double>(block->offset.y + building.minY)},
              {static_cast<double>(block->offset.x + building.maxX),
               static_cast<double>(block->offset.y + building.minY)},
              {static_cast<double>(block->offset.x + building.maxX),
               static_cast<double>(block->offset.y + building.maxY)},
              {static_cast<double>(block->offset.x + building.minX),
               static_cast<double>(block->offset.y + building.maxY)},
          }};
          size_t validCorners = 0;
          for (const auto &corner : corners) {
            const auto projected = projection.projectWorld(corner);
            if (!projected.valid)
              continue;
            ++validCorners;
            minX = std::min(minX, projected.x);
            minY = std::min(minY, projected.y);
            maxX = std::max(maxX, projected.x);
            maxY = std::max(maxY, projected.y);
          }
          if (validCorners < 2)
            continue;
          const uint64_t projectedPixels = static_cast<uint64_t>(std::max(
              1.0, std::ceil(std::max(0.0, maxX - minX) *
                             std::max(0.0, maxY - minY))));
          map_building_admission::Candidate candidate;
          candidate.key = {dx * dx + dy * dy, block->offset.x,
                           block->offset.y,
                           page->keyAt(recordIndex)};
          candidate.pointCount = pointCount;
          candidate.projectedPixels = projectedPixels;
          retainFallbackCandidate(candidate);
          ++fallbackVisible;
        }
        }
      }

      std::sort(fallbackCandidates.begin(),
                fallbackCandidates.begin() + fallbackCandidateCount,
                [](const auto &left, const auto &right) {
                  return map_building_admission::nearer(left.key, right.key);
                });

      size_t selectedRecords = 0;
      size_t selectedPoints = 0;
      uint64_t selectedPixels = 0;
      Polygon buildingPolygon;
      auto &screenPoints = buildingPolygon.points;
      map_building_renderer::SurfaceStats fallbackSurfaceStats{};
      for (size_t candidateIndex = 0;
           candidateIndex < fallbackCandidateCount; ++candidateIndex) {
        if (shouldCancelMapRenderWork())
          return false;
        const auto &candidate = fallbackCandidates[candidateIndex];
        if (candidate.pointCount > kFallbackPointLimit - selectedPoints ||
            candidate.projectedPixels >
                kFallbackPixelLimit - selectedPixels) {
          continue;
        }
        MapBlock *block = nullptr;
        for (MapBlock *item : memCache.blocks) {
          if (item != nullptr && item->offset.x == candidate.key.blockX &&
              item->offset.y == candidate.key.blockY) {
            block = item;
            break;
          }
        }
        const auto resident = block == nullptr
                                  ? std::nullopt
                                  : block->building(candidate.key.recordIndex);
        if (!resident)
          continue;
        const auto &building = *resident;
        const uint16_t roofColor =
            (enhanced ? palette.building(building.heightDm, 0)
                      : map_visual_palette::kClassicBuilding)
                .color(map_building_renderer::Surface::Roof);
        bool rendered = false;
        bool drewFootprint = false;
        try {
          rendered = map_building_renderer::renderSurfaces(
              building, block->offset.x, block->offset.y,
              block->mercatorScale, projection, false,
              [&](map_building_renderer::Surface kind,
                  const auto &points) -> bool {
                if (shouldCancelMapRenderWork())
                  return false;
                if (kind != map_building_renderer::Surface::Roof ||
                    points.size() < 3) {
                  return true;
                }
                screenPoints.clear();
                screenPoints.reserve(points.size() + 1U);
                int16_t polygonMinX = 32767;
                int16_t polygonMinY = 32767;
                int16_t polygonMaxX = -32768;
                int16_t polygonMaxY = -32768;
                for (const auto &point : points) {
                  const Point16 converted(static_cast<int16_t>(point.x),
                                          static_cast<int16_t>(point.y));
                  screenPoints.push_back(converted);
                  polygonMinX = std::min(polygonMinX, converted.x);
                  polygonMinY = std::min(polygonMinY, converted.y);
                  polygonMaxX = std::max(polygonMaxX, converted.x);
                  polygonMaxY = std::max(polygonMaxY, converted.y);
                }
                screenPoints.push_back(screenPoints.front());
                buildingPolygon.color = roofColor;
                buildingPolygon.bbox.min = Point16(polygonMinX, polygonMinY);
                buildingPolygon.bbox.max = Point16(polygonMaxX, polygonMaxY);
                // A false result can mean cancellation or a small workspace
                // allocation failure. Cancellation aborts the job; otherwise
                // skip this footprint and preserve the rest of the flat city.
                const bool filled = fillPolygon(
                    buildingPolygon, surface, polygonScanlineNodes);
                drewFootprint = drewFootprint || filled;
                return filled || !shouldCancelMapRenderWork();
              },
              &fallbackSurfaceStats, shouldCancelMapRenderWork);
        } catch (const std::bad_alloc &) {
          rendered = false;
        }
        if (!rendered && shouldCancelMapRenderWork())
          return false;
        if (!rendered || !drewFootprint)
          continue;
        ++selectedRecords;
        ++renderedBuildings;
        selectedPoints += candidate.pointCount;
        selectedPixels += candidate.projectedPixels;
      }
      admissionDiagnostics.candidates = fallbackVisible;
      candidateBuildings = static_cast<uint32_t>(fallbackVisible);
      admissionDiagnostics.selected = selectedRecords;
      admissionDiagnostics.flat = selectedRecords;
      admissionDiagnostics.deferred = fallbackVisible - selectedRecords;
      admissionDiagnostics.selectedPoints = selectedPoints;
      admissionDiagnostics.selectedPixels = selectedPixels;
      MAPIO_LOG(
          "MAPIO: buildings fallback=flat candidates=%u retained=%u "
          "selected=%u deferred=%u points=%u pixels=%llu\n",
          (unsigned)fallbackVisible, (unsigned)fallbackCandidateCount,
          (unsigned)selectedRecords,
          (unsigned)(fallbackVisible - selectedRecords),
          (unsigned)selectedPoints,
          (unsigned long long)selectedPixels);
    } else {
    try {
      const uint32_t projectionStartMs = millis();
      // Candidate metadata is bounded independently of scene density and kept
      // in PSRAM. Selection still visits every visible FMB v4 record and
      // retains the globally nearest set, so cache/block iteration order cannot
      // change which buildings survive.
      // A few more than the building limit, so that a building too large to
      // draw does not leave a gap in the count.
      const size_t maximumCandidates =
          context.tuning.buildings.maximumRecords +
          context.tuning.buildings.maximumRecords / 4U;
      std::vector<map_building_admission::Candidate,
                  PsramAllocator<map_building_admission::Candidate>>
          candidates;
      candidates.reserve(maximumCandidates);
      uint32_t visibleRecords = 0;

      for (MapBlock *block : memCache.blocks) {
        if (shouldCancelMapRenderWork())
          return false;
        if (block == nullptr || !block->inView || block->formatVersion < 4)
          continue;
        const BBox localViewport = viewPort.bbox - block->offset;
        for (const auto &page : block->residentBuildingPages) {
        const auto &buildingSource = page->data;
        for (size_t recordIndex = 0;
             recordIndex < buildingSource.size();
             ++recordIndex) {
          if ((recordIndex & 0x1fU) == 0 && shouldCancelMapRenderWork())
            return false;
          const auto &building = buildingSource[recordIndex];
          const bool mayExtrude =
              extrusionRequested && map_building_renderer::usesExtrusion(
                                        true, building.flags);
          const int32_t heightMargin = mayExtrude
              ? static_cast<int32_t>(std::ceil(
                    building.heightDm / 10.0 * block->mercatorScale))
              : 0;
          const BBox bounds(
              Point32(building.minX - heightMargin,
                      building.minY - heightMargin),
              Point32(building.maxX + heightMargin,
                      building.maxY + heightMargin));
          if (!bounds.intersects(localViewport))
            continue;

          size_t pointCount = 0;
          for (const auto &ring : building.rings)
            pointCount += ring.points.size();
          if (pointCount < 3 ||
              pointCount >
                  map_building_renderer::kMaximumRenderedBuildingPointsPerRecord) {
            ++oversizedBuildings;
            continue;
          }
          // Discovery must stay independent of ring complexity. FMB v4
          // already carries validated record bounds, so use their projected
          // screen extent for the global nearest prepass and reserve exact
          // ring projection for the bounded retained set below.
          double projectedMinX = std::numeric_limits<double>::infinity();
          double projectedMinY = std::numeric_limits<double>::infinity();
          double projectedMaxX = -std::numeric_limits<double>::infinity();
          double projectedMaxY = -std::numeric_limits<double>::infinity();
          const std::array<map_transform::WorldPoint, 4> corners{{
              {static_cast<double>(block->offset.x + building.minX),
               static_cast<double>(block->offset.y + building.minY)},
              {static_cast<double>(block->offset.x + building.maxX),
               static_cast<double>(block->offset.y + building.minY)},
              {static_cast<double>(block->offset.x + building.maxX),
               static_cast<double>(block->offset.y + building.maxY)},
              {static_cast<double>(block->offset.x + building.minX),
               static_cast<double>(block->offset.y + building.maxY)},
          }};
          size_t validCorners = 0;
          for (const auto &corner : corners) {
            const auto projected = projection.projectWorld(corner);
            if (!projected.valid)
              continue;
            ++validCorners;
            projectedMinX = std::min(projectedMinX, projected.x);
            projectedMinY = std::min(projectedMinY, projected.y);
            projectedMaxX = std::max(projectedMaxX, projected.x);
            projectedMaxY = std::max(projectedMaxY, projected.y);
          }
          if (validCorners < 2)
            continue;
          const double projectedArea =
              std::max(1.0, std::ceil(
                                std::max(0.0, projectedMaxX - projectedMinX) *
                                std::max(0.0, projectedMaxY - projectedMinY)));

          ++visibleRecords;
          const double centerX = static_cast<double>(block->offset.x) +
                                 (building.minX + building.maxX) * 0.5;
          const double centerY = static_cast<double>(block->offset.y) +
                                 (building.minY + building.maxY) * 0.5;
          const double dx = centerX - context.presentedWorld.x;
          const double dy = centerY - context.presentedWorld.y;
          map_building_admission::Candidate candidate;
          candidate.key = {dx * dx + dy * dy, block->offset.x,
                           block->offset.y,
                           page->keyAt(recordIndex)};
          candidate.pointCount = pointCount;
          candidate.projectedPixels = static_cast<uint64_t>(
              std::max(1.0, std::ceil(projectedArea)));
          candidate.extrusionEligible =
              mayExtrude &&
              map_building_renderer::eligibleExtrusionZoom(zoom) &&
              projectedArea >=
                  context.tuning.minimumExtrusionAreaPixels;
          map_building_admission::retainNearest(
              candidates, candidate, maximumCandidates);
        }
        }
      }
      buildingProjectionMs = millis() - projectionStartMs;

      // Exact ring projection is deliberately after nearest retention. Sort
      // the inexpensive bounds-based candidates first, then stop projecting
      // as soon as the total admission budget is full. Any farther record is
      // guaranteed to lose the same nearest-first selection, so projecting all
      // retained candidates only adds latency without changing a pixel.
      std::sort(candidates.begin(), candidates.end(),
                [](const auto &left, const auto &right) {
                  return map_building_admission::nearer(left.key, right.key);
                });
      const map_building_admission::Quotas &quotas = context.tuning.buildings;
      MapBuildingVector<map_projection::GroundPoint> areaGround;
      MapBuildingVector<map_projection::GroundPoint> areaClipped;
      size_t usefulCandidateCount = 0;
      map_building_admission::BaseQuotaUsage provisionalUsage;
      for (size_t candidateIndex = 0; candidateIndex < candidates.size();
           ++candidateIndex) {
        if (provisionalUsage.full(quotas))
          break;
        if (shouldCancelMapRenderWork())
          return false;
        auto candidate = candidates[candidateIndex];
        MapBlock *candidateBlock = nullptr;
        for (MapBlock *block : memCache.blocks) {
          if (block != nullptr && block->offset.x == candidate.key.blockX &&
              block->offset.y == candidate.key.blockY) {
            candidateBlock = block;
            break;
          }
        }
        const auto resident = candidateBlock == nullptr
                                  ? std::nullopt
                                  : candidateBlock->building(candidate.key.recordIndex);
        if (!resident)
          continue;
        const auto &building = *resident;
        const double projectedArea =
            map_building_renderer::projectedFootprintAreaPixels(
                building, candidateBlock->offset.x, candidateBlock->offset.y,
                projection, areaGround, areaClipped,
                shouldCancelMapRenderWork);
        if (shouldCancelMapRenderWork())
          return false;
        if (!(projectedArea > 0.0))
          continue;
        candidate.projectedPixels = static_cast<uint64_t>(
            std::max(1.0, std::ceil(projectedArea)));
        candidate.extrusionEligible =
            extrusionRequested &&
            map_building_renderer::usesExtrusion(true, building.flags) &&
            map_building_renderer::eligibleExtrusionZoom(zoom) &&
            projectedArea >=
                context.tuning.minimumExtrusionAreaPixels;
        const auto baseFit = provisionalUsage.fit(candidate, quotas);
        if (baseFit.accepted())
          provisionalUsage.admit(candidate);
        candidates[usefulCandidateCount++] = candidate;
      }
      candidates.resize(usefulCandidateCount);
      buildingProjectionMs = millis() - projectionStartMs;

      for (size_t index = 0; index < candidates.size(); ++index)
        candidates[index].sourceIndex = index;

      // The profile is copied into the immutable render request. A debug
      // session can therefore cancel and replace a job between bounded units,
      // but can never change its admission limits halfway through a pass.
      const auto decisions = map_building_admission::selectOrdered(
          candidates, quotas, &admissionDiagnostics);
      candidateBuildings = visibleRecords;
      const size_t metadataDeferred =
          visibleRecords > candidates.size() ? visibleRecords - candidates.size()
                                             : 0U;
      metadataDeferredBuildings = static_cast<uint32_t>(metadataDeferred);
      if (metadataDeferred != 0 &&
          admissionDiagnostics.selected >= quotas.maximumRecords) {
        admissionDiagnostics.limiterFlags |=
            map_building_admission::LimiterRecords;
      }
      std::vector<uint8_t, PsramAllocator<uint8_t>> admission(
          candidates.size(), 0);
#if FIRMWARE_DIAGNOSTICS
      std::vector<uint32_t, PsramAllocator<uint32_t>> extrudedDistancesPx;
      extrudedDistancesPx.reserve(admissionDiagnostics.extruded);
#endif
      for (const auto &decision : decisions) {
        if (decision.sourceIndex >= admission.size())
          continue;
        admission[decision.sourceIndex] =
            decision.admitted ? (decision.extruded ? 2U : 1U) : 0U;
#if FIRMWARE_DIAGNOSTICS
        if (decision.extruded) {
          const double distancePx =
              std::sqrt(candidates[decision.sourceIndex].key.distanceSquared) *
              map_transform::worldToScreenScale(zoom);
          extrudedDistancesPx.push_back(
              static_cast<uint32_t>(std::max(0.0, std::round(distancePx))));
        }
#endif
      }
#if FIRMWARE_DIAGNOSTICS
      if (!extrudedDistancesPx.empty()) {
        std::sort(extrudedDistancesPx.begin(), extrudedDistancesPx.end());
        extrudedP90DistancePx =
            extrudedDistancesPx[(extrudedDistancesPx.size() * 90U + 99U) / 100U - 1U];
        extrudedFarthestDistancePx = extrudedDistancesPx.back();
      }
#endif

      std::vector<BuildingItem, PsramAllocator<BuildingItem>> items;
      items.reserve(admissionDiagnostics.selected);
      for (size_t candidateIndex = 0; candidateIndex < candidates.size();
           ++candidateIndex) {
        if (admission[candidateIndex] == 0)
          continue;
        const auto &candidate = candidates[candidateIndex];
        MapBlock *selectedBlock = nullptr;
        for (MapBlock *block : memCache.blocks) {
          if (block != nullptr && block->offset.x == candidate.key.blockX &&
              block->offset.y == candidate.key.blockY) {
            selectedBlock = block;
            break;
          }
        }
        const auto resident = selectedBlock == nullptr
                                  ? std::nullopt
                                  : selectedBlock->building(candidate.key.recordIndex);
        if (!resident)
          continue;
        const auto &building = *resident;
        const map_transform::WorldPoint center{
            static_cast<double>(selectedBlock->offset.x) +
                (building.minX + building.maxX) * 0.5,
            static_cast<double>(selectedBlock->offset.y) +
                (building.minY + building.maxY) * 0.5};
        items.push_back({selectedBlock, building,
                         candidate.key.recordIndex,
                         projection.groundForWorld(center).forward,
                         admission[candidateIndex] == 2U});
      }
      std::sort(items.begin(), items.end(),
                [](const BuildingItem &left, const BuildingItem &right) {
                  return map_building_renderer::rendersBefore(
                      {left.painterDepth, left.block->offset.x,
                       left.block->offset.y, left.recordIndex},
                      {right.painterDepth, right.block->offset.x,
                       right.block->offset.y, right.recordIndex});
                });

      constexpr size_t kMaximumCourtyardWorkspacePixels = 180000;

      Polygon buildingPolygon;
      auto &screenPoints = buildingPolygon.points;
      std::vector<int32_t, PsramAllocator<int32_t>> scanlineNodes;
      MapBuildingVector<map_projection::GroundPoint> holeGround;
      MapBuildingVector<map_projection::GroundPoint> holeClipped;
      MapBuildingVector<map_building_renderer::ScreenPoint> holeScreen;
      map_building_renderer::SurfaceStats surfaceStats{};
      map_building_renderer::SurfaceWorkspace surfaceWorkspace;
      const bool timeSurfaces = FIRMWARE_DIAGNOSTICS && diagnostics != nullptr;
      const auto surfaceTime = [timeSurfaces]() -> uint32_t {
        return timeSurfaces ? micros() : 0;
      };
      const uint32_t buildingDrawStartMs = millis();

      struct CourtyardSnapshot {
        map_building_workspace::Region region{};
        std::vector<uint16_t, PsramAllocator<uint16_t>> pixels;
        std::optional<BuildingCoverage> buildingCoverage;
        bool ready = false;
      };

      for (const BuildingItem &item : items) {
        if (shouldCancelMapRenderWork() || !paintCanopies(item.painterDepth))
          return false;

        const auto building =
            item.building;
        const auto &shades =
            enhanced ? palette.building(building.heightDm,
                                        fog.band(item.painterDepth))
                     : map_visual_palette::kClassicBuilding;
        size_t projectedCourtyardPixels = 0;
        size_t courtyardCount = 0;
        const double roofHeight = item.extruded
                                      ? building.heightDm / 10.0
                                      : 0.0;
        bool courtyardFits = true;
        for (const auto &ring : building.rings) {
          if (!ring.hole)
            continue;
          ++courtyardCount;
          holeGround.clear();
          holeGround.reserve(ring.points.size());
          for (size_t pointIndex = 0; pointIndex < ring.points.size(); ++pointIndex) {
            const auto point = ring.points[pointIndex];
            holeGround.push_back(projection.groundForWorld(
                {static_cast<double>(item.block->offset.x + point.x),
                 static_cast<double>(item.block->offset.y + point.y)}));
          }
          const auto *roof = &holeGround;
          if (projection.isBirdsEye()) {
            map_projection::clipPolygonToNearPlane(
                projection, holeGround, holeClipped);
            roof = &holeClipped;
          }
          holeScreen.clear();
          for (const auto &ground : *roof) {
            const auto point = projection.projectElevatedGround(
                ground, roofHeight, item.block->mercatorScale);
            if (point.valid) {
              holeScreen.push_back(
                  {map_transform::quantizePixel(point.x),
                   map_transform::quantizePixel(point.y)});
            }
          }
          const auto region = map_building_workspace::clippedRegion(
              holeScreen, surface.width, surface.height);
          if (region.valid())
            projectedCourtyardPixels += region.pixels();
          if (map_building_workspace::courtyardPolicy(
                  projectedCourtyardPixels,
                  kMaximumCourtyardWorkspacePixels,
                  static_cast<std::size_t>(surface.width) *
                      static_cast<std::size_t>(surface.height)) ==
              map_building_workspace::CourtyardPolicy::SolidRoofFallback) {
            courtyardFits = false;
            break;
          }
        }
        const bool preserveCourtyards = courtyardFits;
        if (!preserveCourtyards) {
          // Keep the admitted building and its walls/roof. Only the underlay
          // restoration is degraded, producing a deterministic solid roof
          // instead of making a large stadium or mall disappear entirely.
          ++courtyardDeferred;
        }

        std::vector<CourtyardSnapshot, PsramAllocator<CourtyardSnapshot>>
            courtyardSnapshots;
        if (preserveCourtyards)
          courtyardSnapshots.reserve(courtyardCount);
        size_t restoreIndex = 0;
        const auto paintSurface =
            [&](map_building_renderer::Surface kind,
                const auto &points) -> bool {
              if (shouldCancelMapRenderWork())
                return false;
              if (kind ==
                  map_building_renderer::Surface::CourtyardCapture) {
                if (!preserveCourtyards)
                  return true;
                CourtyardSnapshot snapshot;
                snapshot.region = map_building_workspace::clippedRegion(
                    points, surface.width, surface.height);
                if (snapshot.region.valid()) {
                  snapshot.ready = map_building_workspace::captureRegion(
                      surface, snapshot.region, snapshot.pixels,
                      kMaximumCourtyardWorkspacePixels);
                  if (!snapshot.ready)
                    throw std::bad_alloc();
                  if (coverage) {
                    const auto &region = snapshot.region;
                    const auto view = coverage->view();
                    const auto bounds = view.bounds.intersection(
                        {region.x, region.y, region.x + region.width,
                         region.y + region.height});
                    if (!bounds.empty()) {
                      try {
                        if (referenceCoverage) {
                          snapshot.buildingCoverage.emplace(
                              map_building_coverage::Rect{0, 0, region.width, region.height});
                          for (int y = 0; y < region.height; ++y)
                            for (int x = 0; x < region.width; ++x)
                              if (view.contains(region.x + x, region.y + y))
                                snapshot.buildingCoverage->paintSpan(y, x, x + 1, true);
                        } else {
                          snapshot.buildingCoverage.emplace(bounds);
                          for (int y = bounds.top; y < bounds.bottom; ++y)
                            snapshot.buildingCoverage->copySpanFrom(
                                view, y, bounds.left, bounds.right);
                        }
                      } catch (const std::bad_alloc &) {
                        coverage.reset();
                      }
                    }
                  }
                  ++courtyardSnapshotCount;
                  largestCourtyardBytes = std::max(
                      largestCourtyardBytes,
                      snapshot.pixels.capacity() * sizeof(uint16_t));
                }
                courtyardSnapshots.push_back(std::move(snapshot));
                return true;
              }
              if (kind == map_building_renderer::Surface::Courtyard) {
                if (!preserveCourtyards)
                  return true;
                if (restoreIndex >= courtyardSnapshots.size())
                  return false;
                const auto &snapshot = courtyardSnapshots[restoreIndex++];
                if (!snapshot.ready)
                  return true;
                return map_building_workspace::restorePolygon(
                    points, surface, snapshot.region, snapshot.pixels,
                    scanlineNodes, shouldCancelMapRenderWork,
                    [&](int y, int left, int right) {
                      if (!coverage || !snapshot.buildingCoverage)
                        return;
                      const auto underlay = snapshot.buildingCoverage->view();
                      if (referenceCoverage) {
                        for (int x = left; x < right; ++x)
                          coverage->paintSpan(y, x, x + 1, underlay.contains(
                              x - snapshot.region.x, y - snapshot.region.y));
                      } else {
                        coverage->copySpanFrom(underlay, y, left, right);
                      }
                    });
              }

              const uint16_t color = shades.color(kind);
              if (points.size() < 3)
                return true;
              screenPoints.clear();
              screenPoints.reserve(points.size() + 1U);
              int16_t minX = 32767;
              int16_t minY = 32767;
              int16_t maxX = -32768;
              int16_t maxY = -32768;
              for (const auto &point : points) {
                const Point16 converted(
                    static_cast<int16_t>(point.x),
                    static_cast<int16_t>(point.y));
                screenPoints.push_back(converted);
                minX = std::min(minX, converted.x);
                minY = std::min(minY, converted.y);
                maxX = std::max(maxX, converted.x);
                maxY = std::max(maxY, converted.y);
              }
              screenPoints.push_back(screenPoints.front());
              buildingPolygon.color = color;
              buildingPolygon.bbox.min = Point16(minX, minY);
              buildingPolygon.bbox.max = Point16(maxX, maxY);
              const uint32_t fillStartedUs = surfaceTime();
              const bool filled = fillPolygon(
                  buildingPolygon, surface, polygonScanlineNodes, coverage.get(),
                  item.extruded);
              buildingSurfaces.polygonFillUs += surfaceTime() - fillStartedUs;
              if (filled && visual.facadeWindows() &&
                  kind != map_building_renderer::Surface::Roof) {
                const uint32_t windowsStartedUs = surfaceTime();
                windowMarks += map_detail_raster::drawWindows(surface, points, color);
                buildingSurfaces.windowDrawUs += surfaceTime() - windowsStartedUs;
              }
              if (!filled && !shouldCancelMapRenderWork()) {
                // fillPolygon uses a bounded PSRAM node workspace and reports
                // allocation failure as false. Promote that result into the
                // surrounding allocation-safe building pass so it can render
                // the deterministic flat fallback instead of retrying the
                // same failing 3D job forever.
                throw std::bad_alloc();
              }
              return filled;
            };
        // Surface projection includes geometry setup and clipping, with the
        // compositor callbacks timed separately and excluded.
        uint32_t paintingUs = 0;
        const uint32_t geometryStartedUs = surfaceTime();
        const bool rendered = map_building_renderer::renderSurfaces(
            building, item.block->offset.x, item.block->offset.y,
            item.block->mercatorScale, projection, item.extruded,
            [&](auto kind, const auto &points) {
              const uint32_t paintStartedUs = surfaceTime();
              const bool painted = paintSurface(kind, points);
              paintingUs += surfaceTime() - paintStartedUs;
              return painted;
            },
            &surfaceStats, shouldCancelMapRenderWork, &surfaceWorkspace,
            enhanced ? map_building_renderer::WallLighting::Map
                     : map_building_renderer::WallLighting::Screen);
        buildingSurfaces.projectionUs +=
            surfaceTime() - geometryStartedUs - paintingUs;
        if (!rendered)
          return false;
        ++renderedBuildings;
      }
      buildingDrawMs = millis() - buildingDrawStartMs;
      buildingSurfaces.measured = timeSurfaces;

      MAPIO_LOG(
          "MAPIO: buildings candidates=%u retained=%u selected=%u "
          "extruded=%u flat=%u deferred=%u visible=%u oversized=%u "
          "rendered=%u courtyardDeferred=%u projectionMs=%lu drawMs=%lu "
          "courtyardSnapshots=%u courtyardMaxBytes=%u "
          "freeInternalHeap=%u largestInternalHeap=%u "
          "psramFree=%u psramLargest=%u wallFaces=%u suppressedWalls=%u\n",
          (unsigned)admissionDiagnostics.candidates,
          (unsigned)candidates.size(),
          (unsigned)admissionDiagnostics.selected,
          (unsigned)admissionDiagnostics.extruded,
          (unsigned)admissionDiagnostics.flat,
          (unsigned)(admissionDiagnostics.deferred + metadataDeferred),
          (unsigned)visibleRecords,
          (unsigned)oversizedBuildings, (unsigned)renderedBuildings,
          (unsigned)courtyardDeferred, (unsigned long)buildingProjectionMs,
          (unsigned long)buildingDrawMs,
          (unsigned)courtyardSnapshotCount,
          (unsigned)largestCourtyardBytes,
          (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL |
                                            MALLOC_CAP_8BIT),
          (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL |
                                                     MALLOC_CAP_8BIT),
          (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM),
          (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM),
          (unsigned)surfaceStats.generatedWallFaces,
          (unsigned)surfaceStats.suppressedWallFaces);
    } catch (const std::bad_alloc &) {
      buildingAllocationFailed = true;
      buildingFailureInternalHeapFree =
          heap_caps_get_free_size(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
      buildingFailureInternalHeapLargest = heap_caps_get_largest_free_block(
          MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
      buildingFailurePsramFree = heap_caps_get_free_size(MALLOC_CAP_SPIRAM);
      buildingFailurePsramLargest =
          heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM);
    }
    }
  }

  if (diagnostics != nullptr) {
    diagnostics->candidateBuildings = candidateBuildings;
    diagnostics->selectedBuildings =
        static_cast<uint32_t>(admissionDiagnostics.selected);
    diagnostics->extrudedBuildings =
        static_cast<uint32_t>(admissionDiagnostics.extruded);
    diagnostics->flatBuildings =
        static_cast<uint32_t>(admissionDiagnostics.flat);
    // Courtyard fallback only replaces a hole with a solid roof; the building
    // remains admitted and rendered. Keep the deferred count limited to
    // records that were actually excluded from the frame so profile ranking
    // cannot penalize a successfully rendered building twice.
    diagnostics->deferredBuildings = static_cast<uint32_t>(
        admissionDiagnostics.deferred + metadataDeferredBuildings);
    diagnostics->oversizedBuildings = oversizedBuildings;
    diagnostics->renderedBuildings = renderedBuildings;
    diagnostics->extrudedP90DistancePx = extrudedP90DistancePx;
    diagnostics->extrudedFarthestDistancePx =
        extrudedFarthestDistancePx;
    diagnostics->buildingProjectionMs = buildingProjectionMs;
    diagnostics->buildingDrawMs = buildingDrawMs;
    diagnostics->buildingLimiterFlags = admissionDiagnostics.limiterFlags;
    diagnostics->allocationFallback = buildingAllocationFailed;
  }

  if (buildingAllocationFailed) {
    coverage.reset();
    buildingFailureRetryCooldown.recordFailure(
        millis(), buildingContextSignature, buildingRenderRegion);
    MAPIO_LOG("MAPIO: buildings failure=allocation fallback=bounded-flat "
              "courtyardSnapshots=%u courtyardMaxBytes=%u "
              "freeInternalHeap=%u largestInternalHeap=%u "
              "buildingFailureInternalHeapFree=%u "
              "buildingFailureInternalHeapLargest=%u "
              "psramFree=%u psramLargest=%u\n",
              (unsigned)courtyardSnapshotCount,
              (unsigned)largestCourtyardBytes,
              (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL |
                                                MALLOC_CAP_8BIT),
              (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL |
                                                         MALLOC_CAP_8BIT),
              (unsigned)buildingFailureInternalHeapFree,
              (unsigned)buildingFailureInternalHeapLargest,
              (unsigned)buildingFailurePsramFree,
              (unsigned)buildingFailurePsramLargest);
    // reason=interrupt fallback=deferred: semantic invalidation keeps the
    // last complete frame visible and schedules the newest request.
    if (!suppressBuildings && !shouldCancelMapRenderWork()) {
      RasterDiagnostics fallbackDiagnostics{};
      const bool fallbackRendered = readVectorMap(
          viewPort, memCache, surface, zoom, rotation, projection, context,
          drawLabels, true, &fallbackDiagnostics);
      fallbackDiagnostics.allocationFallback = true;
      if (diagnostics != nullptr)
        *diagnostics = fallbackDiagnostics;
      return fallbackRendered;
    }
    return false;
  }

  if (!paintCanopies(-std::numeric_limits<double>::infinity()))
    return false;
  if (visual.mappedTrees() || visual.facadeWindows()) {
    MAPIO_LOG("MAPIO: detail profile=%s canopyCount=%u windowMarks=%u\n",
              context.tuning.name, (unsigned)nextCanopy, windowMarks);
  }
  const uint32_t annotationStart = stageTime();

  // Disabled profiles still parse compatible map blocks, but must not link
  // the POI renderer or spend their production image reserve on it.
#if MAP_POIS_RUNTIME_ENABLED
  map_poi_layout::Diagnostics poiDiagnostics{};
  uint32_t decodedPoiRecords = 0;
  uint32_t decodedPoiBytes = 0;
  uint32_t poiGatherMs = 0;
  uint32_t poiLayoutMs = 0;
  uint32_t poiDrawMs = 0;
  try {
    const uint32_t poiGatherStartMs = MAPIO_TIME_MS();
    // POIs and street labels must share visible-crop coordinates. The stable
    // camera projects into an overscanned backing surface, not the viewport.
    auto poiSurface = surface;
    int32_t poiGutter = 0;
    if (map_profile_protocol::STABLE_CAMERA_ENABLED &&
        context.labelViewportWidth > 0 && context.labelViewportHeight > 0) {
      poiGutter = context.labelGutter;
      if (poiGutter * 2 + context.labelViewportWidth > surface.width ||
          poiGutter * 2 + context.labelViewportHeight > surface.height)
        return false;
      poiSurface.pixels += poiGutter * surface.stridePixels + poiGutter;
      poiSurface.width = context.labelViewportWidth;
      poiSurface.height = context.labelViewportHeight;
    }
    MapPoiLayoutVector<map_poi_layout::Candidate> poiCandidates;
    const map_poi_layout::Viewport poiViewport{
        static_cast<float>(poiSurface.width),
        static_cast<float>(poiSurface.height),
        board::display::round ? TFT_WIDTH * 0.5F : 0.0F,
    };
    poiCandidates.reserve(map_poi_layout::kMaximumCandidates);
    MapLabelLayoutVector<map_label_layout::ReservedRegion> poiReserved;
    if (context.showCurrentPosition) {
      const auto projectedMarker = projection.projectWorld(
          map_profile_protocol::STABLE_CAMERA_ENABLED
              ? context.presentedWorld : context.measuredGpsWorld);
      if (projectedMarker.valid) {
        const float markerSize = static_cast<float>(
            navigation_visual_style::POSITION_MARKER_BASE_SIZE *
            std::max<uint8_t>(1, context.markerScale));
        poiReserved.push_back(
            {static_cast<float>(projectedMarker.x - poiGutter),
             static_cast<float>(projectedMarker.y - poiGutter),
             markerSize, markerSize});
      }
    }
    if (context.guidanceScreenActive) {
      poiReserved.push_back({poiSurface.width * 0.5F, 34.0F,
                             static_cast<float>(poiSurface.width), 68.0F});
    }

    for (size_t blockIndex = 0; blockIndex < memCache.blocks.size();
         ++blockIndex) {
      MapBlock *block = memCache.blocks[blockIndex];
      if (block == nullptr || !block->inView || block->formatVersion < 6)
        continue;
      decodedPoiRecords += block->poiData.stats.records;
      decodedPoiBytes += static_cast<uint32_t>(block->poiData.decodedBytes());
      for (size_t recordIndex = 0;
           recordIndex < block->poiData.records.size(); ++recordIndex) {
        if ((recordIndex & 0x3fU) == 0 && shouldCancelMapRenderWork())
          return false;
        const auto &record = block->poiData.records[recordIndex];
        if (zoom > record.maximumZoom ||
            (style.visibilityMask &
             map_poi_layout::visibilityBit(record.category)) == 0) {
          continue;
        }
        const map_transform::WorldPoint world{
            static_cast<double>(block->offset.x + record.localX),
            static_cast<double>(block->offset.y + record.localY)};
        const auto projected = projection.projectWorld(world);
        if (!projected.valid || !map_poi_layout::fitsViewport(
                static_cast<float>(projected.x - poiGutter),
                static_cast<float>(projected.y - poiGutter),
                poiViewport)) {
          ++poiDiagnostics.offscreen;
          continue;
        }
        const double riderX = world.x - context.presentedWorld.x;
        const double riderY = world.y - context.presentedWorld.y;
        map_poi_layout::retainBounded(
            poiCandidates,
            {static_cast<float>(projected.x - poiGutter),
             static_cast<float>(projected.y - poiGutter),
             riderX * riderX + riderY * riderY,
             record.category, static_cast<uint16_t>(blockIndex),
             static_cast<uint16_t>(recordIndex), record.rank},
            poiViewport,
            context.guidanceScreenActive, poiReserved, &poiDiagnostics);
      }
    }
    poiGatherMs = MAPIO_TIME_MS() - poiGatherStartMs;
    const uint32_t poiLayoutStartMs = MAPIO_TIME_MS();
    auto poiPlacements = map_poi_layout::place(
        std::move(poiCandidates),
        poiViewport,
        context.guidanceScreenActive, poiReserved, &poiDiagnostics);
    poiLayoutMs = MAPIO_TIME_MS() - poiLayoutStartMs;
    const uint32_t poiDrawStartMs = MAPIO_TIME_MS();
    const auto mixPoiSignature = [&](uint32_t value) {
      poiLayoutSignature ^= value;
      poiLayoutSignature *= 1099511628211ULL;
    };
    for (const auto &placement : poiPlacements) {
      const int32_t x = map_transform::quantizePixel(placement.candidate.x);
      const int32_t y = map_transform::quantizePixel(placement.candidate.y);
      map_poi_icon::draw(poiSurface, x, y, placement.candidate.category);
      poiReservedRegions.push_back(
          {static_cast<float>(x), static_cast<float>(y),
           map_poi_layout::kIconSize + 2.0F * map_poi_layout::kIconPadding,
           map_poi_layout::kIconSize + 2.0F * map_poi_layout::kIconPadding});
      mixPoiSignature(static_cast<uint32_t>(x));
      mixPoiSignature(static_cast<uint32_t>(y));
      mixPoiSignature(static_cast<uint32_t>(placement.candidate.category));
    }
    poiDrawMs = MAPIO_TIME_MS() - poiDrawStartMs;
  } catch (const std::bad_alloc &) {
    // The worker publishes only complete frames. Returning false preserves the
    // prior frame and lets the latest semantic request retry.
    return false;
  }

  if (diagnostics != nullptr) {
    diagnostics->candidatePois = static_cast<uint32_t>(poiDiagnostics.gathered);
    diagnostics->acceptedPois = static_cast<uint32_t>(poiDiagnostics.accepted);
    diagnostics->collisionRejectedPois =
        static_cast<uint32_t>(poiDiagnostics.collisionRejected);
    diagnostics->offscreenPois = static_cast<uint32_t>(poiDiagnostics.offscreen);
    diagnostics->capacityDeferredPois =
        static_cast<uint32_t>(poiDiagnostics.capacityDeferred);
    diagnostics->decodedPoiRecords = decodedPoiRecords;
    diagnostics->decodedPoiBytes = decodedPoiBytes;
    diagnostics->poiGatherMs = poiGatherMs;
    diagnostics->poiLayoutMs = poiLayoutMs;
    diagnostics->poiDrawMs = poiDrawMs;
    for (size_t index = 0; index < poiDiagnostics.acceptedCategories.size();
         ++index) {
      diagnostics->acceptedPoiCategories[index] =
          static_cast<uint32_t>(poiDiagnostics.acceptedCategories[index]);
    }
  }
  MAPIO_LOG(
      "MAPIO: pois candidates=%u accepted=%u collision=%u offscreen=%u "
      "capacity=%u decodedRecords=%u decodedBytes=%u gatherMs=%lu "
      "layoutMs=%lu drawMs=%lu categories=%u,%u,%u,%u,%u\n",
      (unsigned)poiDiagnostics.gathered, (unsigned)poiDiagnostics.accepted,
      (unsigned)poiDiagnostics.collisionRejected,
      (unsigned)poiDiagnostics.offscreen,
      (unsigned)poiDiagnostics.capacityDeferred, (unsigned)decodedPoiRecords,
      (unsigned)decodedPoiBytes, (unsigned long)poiGatherMs,
      (unsigned long)poiLayoutMs, (unsigned long)poiDrawMs,
      (unsigned)poiDiagnostics.acceptedCategories[0],
      (unsigned)poiDiagnostics.acceptedCategories[1],
      (unsigned)poiDiagnostics.acceptedCategories[2],
      (unsigned)poiDiagnostics.acceptedCategories[3],
      (unsigned)poiDiagnostics.acceptedCategories[4]);
#endif

  if (drawLabels && !drawFrameLabels(viewPort, memCache, surface, zoom, rotation,
                                     context, projection, nullptr, coverage.get()))
    return false;

  if (buildingCoverage)
    *buildingCoverage = std::move(coverage);
  if (diagnostics != nullptr) {
    diagnostics->drawStages = {
        roadsStart - drawProfileStart, canopySetupStart - roadsStart,
        buildingStageStart - canopySetupStart,
        annotationStart - buildingStageStart, stageTime() - annotationStart,
        true, buildingSurfaces, roadTiming};
  }

  MAPIO_LOG("MAPIO: raw-map ok=1 mode=%s clipped=%lu rejected=%lu "
            "blocks=%u totalMs=%lu\n",
            projection.isBirdsEye() ? "birds-eye" : "flat",
            (unsigned long)projectionClippedCount,
            (unsigned long)projectionRejectedCount,
            (unsigned)memCache.blocks.size(),
            (unsigned long)(MAPIO_TIME_MS() - drawStartMs));
  return true;
}

Maps::RenderContext Maps::captureRenderContext(uint32_t nowMs) {
  return captureRenderContextForScreen(
      nowMs, isMapScreenActive() || isMapGuidanceScreenActive(),
      isMapGuidanceScreenActive());
}

static bool terrainHeightEnabled([[maybe_unused]] uint32_t visibilityMask) {
#if FIRMWARE_DIAGNOSTICS
  return (visibilityMask & map_terrain::HEIGHT) != 0;
#else
  return false;
#endif
}

static bool mapUsesBirdsEye(bool guidanceScreen, uint32_t visibilityMask) {
  return navigation_content_mode::usesMapBirdsEye(
      guidanceScreen, mapRenderSettings.mapNavigationBirdsEyeEnabled,
      terrainHeightEnabled(visibilityMask));
}

static uint8_t mapBirdsEyePerspective(uint32_t visibilityMask) {
  return map_projection::perspectiveForScreen(
      terrainHeightEnabled(visibilityMask),
      mapRenderSettings.mapNavigationBirdsEyePerspective);
}

Maps::RenderContext Maps::captureRenderContextForScreen(
    uint32_t nowMs, bool mapVisible, bool guidanceScreenActive) {
  RenderContext context;
  context.tuning = renderer_tuning::definition(rendererTuningProfile_);
#if FIRMWARE_DIAGNOSTICS
  context.rendererDiagnosticsWindowId =
      renderer_diagnostics::currentWindowId();
#endif
  context.style = map_profile_protocol::select(
      mapRenderSettings.mapStyle, mapRenderSettings.mapNavigationStyle,
      guidanceScreenActive);
  context.measuredGpsWorld = {lon2x(gps.gpsData.longitude),
                              lat2y(gps.gpsData.latitude)};
  if (nowMs != 0)
    updatePresentedPoseForScreen(nowMs, mapVisible);
  context.presentedWorld = hasPresentedPose
                               ? map_transform::WorldPoint{
                                     presentedPose.position.x,
                                     presentedPose.position.y}
                               : context.measuredGpsWorld;
  context.guidanceScreenActive = guidanceScreenActive;
  context.followViewportShift = guidanceScreenActive && movesMapWithRider();
  context.bakeGuidanceRoute = guidanceScreenActive && movesMapWithRider() &&
      isRouteOverlayVisible(mapRenderSettings) &&
      (!RouteReferenceTrack::ENABLED || !routeReferenceTrack.hasTrack()) &&
      (context.style.visibilityMask & map_terrain::MASK) == 0 &&
      mapVisualStyle(context.tuning.profile, context.style.show3DDetails).occludedRoute();
  context.navigationSessionActive =
      routeOverlay.hasRoute() || hasCurrentNavigationData();
  context.followPosition = followGps || guidanceScreenActive;
  context.showCurrentPosition = isCurrentPositionVisible(mapRenderSettings);
  context.buildings3DEnabled =
      mapRenderSettings.mapNavigation3DBuildingsEnabled;
  context.markerScale = static_cast<uint8_t>(std::min(
      std::max(static_cast<int>(context.style.positionMarkerScale), 1), 5));
  context.birdsEyePerspective =
      mapBirdsEyePerspective(context.style.visibilityMask);
  return context;
}

bool Maps::readVectorMap(ViewPort &viewPort, MemCache &memCache,
                         lv_obj_t *canvas, uint8_t zoom, double rotation,
                         const map_projection::Projection &projection,
                         bool drawLabels, bool suppressBuildings) {
  RenderContext context = captureRenderContext();
  return readVectorMap(viewPort, memCache, rgb565SurfaceForCanvas(canvas), zoom,
                       rotation, projection, context, drawLabels,
                       suppressBuildings);
}

/**
 * @brief Get vector map Position from GPS position and check if is moved
 *
 * @param lat
 * @param lon
 */
namespace {

uint64_t fnvMix64(uint64_t hash, uint64_t value) {
  hash ^= value;
  return hash * 1099511628211ULL;
}

uint64_t doubleBits(double value) {
  uint64_t bits = 0;
  static_assert(sizeof(bits) == sizeof(value), "unexpected double size");
  memcpy(&bits, &value, sizeof(bits));
  return bits;
}

int16_t mapAngleTenths(double radians) {
  constexpr double kRadiansToTenths = 1800.0 / 3.14159265358979323846;
  double tenths = radians * kRadiansToTenths;
  while (tenths > 1800.0)
    tenths -= 3600.0;
  while (tenths < -1800.0)
    tenths += 3600.0;
  return static_cast<int16_t>(std::round(tenths));
}

} // namespace

uint64_t Maps::styleSignature(const ScreenMapRenderSettings &style) const {
  uint64_t hash = 1469598103934665603ULL;
  hash = fnvMix64(hash, style.minPolygonSize);
  hash = fnvMix64(hash, style.detailLevel);
  hash = fnvMix64(hash, style.routeLineWidth);
  hash = fnvMix64(hash, style.streetLineWidth);
  hash = fnvMix64(hash, style.positionMarkerScale);
  hash = fnvMix64(hash, style.zoomLevel);
  hash = fnvMix64(hash, style.visibilityMask);
  hash = fnvMix64(hash, style.show3DDetails);
  hash = fnvMix64(hash, style.labelDensity);
  hash = fnvMix64(hash, style.labelLanguageMode);
  hash = fnvMix64(hash, style.labelTextSize);
  hash = fnvMix64(hash, style.labelOrientation);
  hash = fnvMix64(hash, mapRenderSettings.navigationOverlayVisibilityMask);
  hash = fnvMix64(hash,
                  mapRenderSettings.mapNavigation3DBuildingsEnabled ? 1U : 0U);
  hash = fnvMix64(hash,
                  mapRenderSettings.mapNavigationBirdsEyeEnabled ? 1U : 0U);
  hash = fnvMix64(hash,
                  mapRenderSettings.mapNavigationBirdsEyePerspective);
  hash = fnvMix64(
      hash,
      renderer_tuning::fingerprint(
          renderer_tuning::definition(rendererTuningProfile_)));
  return hash;
}

bool Maps::setRendererTuningProfile(renderer_tuning::Profile profile,
                                    uint32_t nowMs) {
  if (rendererTuningProfile_ == profile) {
    renderer_diagnostics::setProfile(profile);
    return true;
  }
  rendererTuningProfile_ = profile;
  renderer_diagnostics::setProfile(profile);
  invalidateRenderSemantics(nowMs);
  return true;
}

uint64_t
Maps::navigationSignatureForScreen(bool guidanceScreenActive) const {
  // Only state that changes the base-frame contract belongs here. Maneuver
  // text/distance remains a lightweight LVGL overlay and must not cancel an
  // expensive base render every time its packet advances.
  uint64_t hash = 1469598103934665603ULL;
  const bool guidanceSession =
      routeOverlay.hasRoute() || hasCurrentNavigationData();
  hash = fnvMix64(hash, guidanceSession ? 1U : 0U);
  hash = fnvMix64(hash, guidanceScreenActive ? 1U : 0U);
  hash = fnvMix64(hash, static_cast<uint8_t>(rotationMode));
  if (guidanceScreenActive)
    hash = fnvMix64(hash, movesMapWithRider());
  return hash;
}

uint64_t Maps::projectionSignature(uint8_t requestedZoom,
                                   uint16_t viewportWidth,
                                   uint16_t viewportHeight, bool birdsEye,
                                   uint8_t perspective) const {
  uint64_t hash = 1469598103934665603ULL;
  hash = fnvMix64(hash, requestedZoom);
  hash = fnvMix64(hash, viewportWidth);
  hash = fnvMix64(hash, viewportHeight);
  hash = fnvMix64(hash, birdsEye ? 1U : 0U);
  hash = fnvMix64(hash, perspective);
  hash = fnvMix64(hash, MAP_RENDER_OVERSCAN_PIXELS);
  return hash;
}

void Maps::invalidateRenderSemantics(uint32_t nowMs) {
  invalidateRenderSemanticsForScreen(
      nowMs, zoom, isMapScreenActive() || isMapGuidanceScreenActive(),
      isMapGuidanceScreenActive());
}

void Maps::invalidateRenderSemanticsForScreen(uint32_t nowMs,
                                              uint8_t requestedZoom,
                                              bool mapVisible,
                                              bool guidanceScreenActive) {
  // Key on the zoom actually rendered. A stored 0 is rendered at 1; keying
  // callers on different values flipped the projection every tick and
  // cancelled each render before it could publish.
  requestedZoom = map_transform::clampRuntimeZoom(requestedZoom);
  bool semanticChanged = false;
  const ScreenMapRenderSettings &style = map_profile_protocol::select(
      mapRenderSettings.mapStyle, mapRenderSettings.mapNavigationStyle,
      guidanceScreenActive);
  const uint64_t currentStyle = styleSignature(style);
  if (lastStyleSignature == 0) {
    lastStyleSignature = currentStyle;
  } else if (lastStyleSignature != currentStyle) {
    lastStyleSignature = currentStyle;
    ++styleEpoch;
    isPosMoved = true;
    redrawMap = true;
    semanticChanged = true;
  }

  const uint64_t currentNavigation =
      navigationSignatureForScreen(guidanceScreenActive);
  if (lastNavigationSignature == 0) {
    lastNavigationSignature = currentNavigation;
  } else if (lastNavigationSignature != currentNavigation) {
    lastNavigationSignature = currentNavigation;
    ++navigationEpoch;
    expiredTurnRetry_.reset();
    isPosMoved = true;
    redrawMap = true;
    semanticChanged = true;
  }

  // Heading memory belongs to an explicit presentation session. Ordinary
  // sliding-window replacements are deliberately excluded: route geometry is
  // live foreground state, and resetting prediction on every packet makes the
  // rider jump back to the last raw GPS coordinate. A newly received route
  // bearing still replaces remembered heading through resolve().
  uint64_t headingSession = 1469598103934665603ULL;
  const bool routeActive = routeOverlay.hasRoute();
  const bool maneuverActive = hasCurrentNavigationData();
  headingSession = fnvMix64(headingSession, mapVisible ? 1U : 0U);
  headingSession =
      fnvMix64(headingSession, guidanceScreenActive ? 1U : 0U);
  headingSession = fnvMix64(
      headingSession, (routeActive || maneuverActive) ? 1U : 0U);
  headingSession = fnvMix64(headingSession,
                            static_cast<uint8_t>(rotationMode));
  if (lastHeadingSessionSignature == 0) {
    lastHeadingSessionSignature = headingSession;
  } else if (lastHeadingSessionSignature != headingSession) {
    lastHeadingSessionSignature = headingSession;
    ++headingSessionEpoch;
    headingResolver.setNavigationSession(false, headingSessionEpoch);
    posePresenter.resetHeading(nowMs);
    lastStoppedCameraFixMs_.reset();
    expiredTurnRetry_.reset();
    exitRecoveryPending_ = false;
    presentedPose.headingDegrees = 0.0;
    presentedPose.headingValid = false;
    // Re-run display heading through the new epoch without manufacturing a
    // fresh physical observation from the retained GPS fix.
    poseInputTracker.invalidateHeading();
  }

  const uint16_t viewportHeight = mapScrFull;
  const bool birdsEye = mapUsesBirdsEye(guidanceScreenActive, style.visibilityMask);
  const uint64_t currentProjection = projectionSignature(
      requestedZoom, mapScrWidth, viewportHeight, birdsEye,
      mapBirdsEyePerspective(style.visibilityMask));
  if (lastProjectionSignature == 0) {
    lastProjectionSignature = currentProjection;
  } else if (lastProjectionSignature != currentProjection) {
    lastProjectionSignature = currentProjection;
    ++projectionEpoch;
    isPosMoved = true;
    redrawMap = true;
    semanticChanged = true;
  }

  if (semanticChanged)
    cancelActiveRenderWork();
}

void Maps::cancelActiveRenderWork(bool discardPending) {
  if (renderStateMutex == nullptr) {
    gMapRenderCancellationGeneration.fetch_add(1, std::memory_order_acq_rel);
    return;
  }
  if (xSemaphoreTake(renderStateMutex, portMAX_DELAY) == pdTRUE) {
    // The cooperative token and LatestWins generation cross one mutex
    // boundary. A worker can therefore only capture the generation before or
    // after this cancellation, never the new atomic token with old job state.
    gMapRenderCancellationGeneration.fetch_add(1, std::memory_order_acq_rel);
    renderJobs.requestCancellation();
    if (discardPending) {
      latestRenderRequestValid = false;
      if (readyRenderResultValid) {
#if FIRMWARE_DIAGNOSTICS
        renderer_diagnostics::noteJobForWindow(
            readyRenderResult.version.diagnosticsWindowId,
            renderer_diagnostics::JobEvent::Stale);
#endif
        renderJobs.rejectReadyAsStale();
        discardReadyRenderResult();
      }
    }
    xSemaphoreGive(renderStateMutex);
  }
}

void Maps::releaseRouteCoverageOnScreenExit() {
  restoreBakedRoute();
  const bool canHoldRouteCoverage =
      mapVisualStyle(rendererTuningProfile_).occludedRoute();
  if (!visibleRenderResult.buildingCoverage && !canHoldRouteCoverage)
    return;

  visibleRenderResult.buildingCoverage.reset();
  renderer_diagnostics::noteVisibleRouteMaskBytes(0);
  lastForegroundPresentationSignature = 0;
  // Retire hidden worker results as well as the last published mask.
  cancelActiveRenderWork(true);
}

void Maps::updatePresentedPose(uint32_t nowMs) {
  updatePresentedPoseForScreen(
      nowMs, isMapScreenActive() || isMapGuidanceScreenActive());
}

void Maps::updatePresentedPoseForScreen(uint32_t nowMs, bool mapVisible) {
  const bool routeActive = routeOverlay.hasRoute();
  const bool maneuverActive = hasCurrentNavigationData();
  // The session is explicit and screen-scoped. A route window or a maneuver
  // snapshot is independently sufficient to make guidance course-up valid.
  const bool sessionActive =
      mapVisible &&
      (rotationMode == ROT_COURSE_UP || routeActive || maneuverActive);
  headingResolver.setNavigationSession(sessionActive, headingSessionEpoch);

  const bool measuredValid = gps.gpsData.headingValid &&
                             gps.gpsData.heading < 360U;
  const bool preferRoute = !bleNavServer.supportsExplicitInvalidGpsHeading();
  // Looking up a course copies the route and scans every segment. An
  // inactive session ignores both inputs. Modern clients also distinguish
  // measured north from an invalid fix, so the route cannot win that case.
  uint16_t routeHeading = 0;
  const bool routeValid = sessionActive && routeActive &&
      (preferRoute || !measuredValid) &&
      routeOverlay.headingNear(gps.gpsData.latitude, gps.gpsData.longitude,
                               routeHeading);

  double resolvedHeading = 0.0;
  const bool headingValid = headingResolver.resolve(
      measuredValid, gps.gpsData.heading, routeValid, routeHeading,
      resolvedHeading, preferRoute);
  const BLEDebugStats bleStats = bleNavServer.getDebugStats();
  const auto sourceSample = gps_input_freshness::presentationSample(
      gps.presentationSample, bleStats.gpsSource);

  uint64_t gpsPositionSignature = 1469598103934665603ULL;
  gpsPositionSignature =
      fnvMix64(gpsPositionSignature, doubleBits(gps.gpsData.latitude));
  gpsPositionSignature =
      fnvMix64(gpsPositionSignature, doubleBits(gps.gpsData.longitude));
  gpsPositionSignature = fnvMix64(gpsPositionSignature, gps.gpsData.speed);
  gpsPositionSignature = map_pose_input_policy::mixSource(
      gpsPositionSignature, sourceSample, bleStats.lastGpsPacketMs, bleStats.gpsPacketCount);
  uint64_t gpsSignature = gpsPositionSignature;
  gpsSignature = fnvMix64(gpsSignature, headingValid ? 1U : 0U);
  gpsSignature = fnvMix64(gpsSignature, doubleBits(resolvedHeading));
  const map_pose_input_policy::Action poseInputAction =
      poseInputTracker.classify(gpsPositionSignature, gpsSignature,
                                posePresenter.hasFix());
  if (poseInputAction != map_pose_input_policy::Action::None) {
    map_presentation::Fix fix;
    fix.position = {lon2x(gps.gpsData.longitude),
                    lat2y(gps.gpsData.latitude)};
    fix.headingDegrees = resolvedHeading;
    fix.headingValid = headingValid;
    fix.sourceTimeKnown = sourceSample.ageKnown;
    fix.speedMetersPerSecond = sourceSample.ageKnown && sourceSample.speedAvailable
                                  ? gps.gpsData.speed / 3.6 : 0.0;
    const double latitudeRadians =
        gps.gpsData.latitude * 3.14159265358979323846 / 180.0;
    fix.worldUnitsPerMeter =
        1.0 / std::max(0.2, std::fabs(std::cos(latitudeRadians)));
    // The source measurement owns freshness; arrival remains a separate BLE
    // diagnostic. Queue and UI delays must not restart the prediction horizon.
    fix.timestampMs = sourceSample.capturedAtMs;
    if (poseInputAction ==
        map_pose_input_policy::Action::ObservePhysicalFix) {
      posePresenter.observe(fix, nowMs);
      if (sourceSample.ageKnown && nowMs - fix.timestampMs < 1700U)
        expiredTurnRetry_.observePosition(
            {fix.position.x, fix.position.y}, 1.0 / fix.worldUnitsPerMeter);
      // Remember a fresh stationary observation across render jobs. A turn
      // built after resuming needs the same check as one held through the stop.
      if (mapVisible && routeActive && sourceSample.ageKnown &&
          sourceSample.speedAvailable && nowMs - fix.timestampMs < 1700U &&
          fix.speedMetersPerSecond < 1.0)
        lastStoppedCameraFixMs_ = fix.timestampMs;
    } else {
      posePresenter.updateHeading(resolvedHeading, headingValid, nowMs);
    }
  }
  if (posePresenter.hasFix()) {
    const bool firstPose = !hasPresentedPose;
    const bool wasGraceActive =
        hasPresentedPose && presentedPose.predictionGraceActive;
    const bool wasExhausted =
        hasPresentedPose && presentedPose.predictionExhausted;
    presentedPose = posePresenter.present(nowMs);
    hasPresentedPose = true;
    if (presentedPose.predictionExhausted && !wasExhausted) {
      ++predictionExhaustionCount;
      lastPredictionExhaustedMs = nowMs;
    }
    if (firstPose ||
        wasGraceActive != presentedPose.predictionGraceActive ||
        wasExhausted != presentedPose.predictionExhausted) {
      MAPIO_LOG(
          "MAPIO: presentation gpsAgeMs=%lu lastGpsGapMs=%lu "
          "maxGpsGapMs=%lu predictionAgeMs=%lu grace=%u "
          "predictionExhausted=%u exhaustionCount=%lu "
          "lastExhaustedMs=%lu\n",
          (unsigned long)presentedPose.observationAgeMs,
          (unsigned long)bleStats.lastGpsPacketGapMs,
          (unsigned long)bleStats.maximumGpsPacketGapMs,
          (unsigned long)presentedPose.predictionAgeMs,
          presentedPose.predictionGraceActive ? 1U : 0U,
          presentedPose.predictionExhausted ? 1U : 0U,
          (unsigned long)predictionExhaustionCount,
          (unsigned long)lastPredictionExhaustedMs);
    }
  }
}
map_projection::Projection
Maps::makeRequestProjection(const RenderRequest &request) const {
  map_projection::Config config;
  config.viewportWidth = request.renderWidth;
  config.viewportHeight = request.renderHeight;
  config.worldOrigin = request.center;
  config.zoom = request.zoom;
  config.rotationRad = request.rotationRad;
  config.anchorX = request.overscanPixels +
                   gui_layout::mapAnchorX(request.viewportWidth);
  config.anchorY = request.overscanPixels +
                   (request.birdsEye
                        ? map_projection::birdsEyeAnchorY(
                              request.viewportHeight)
                        : gui_layout::mapAnchorY(request.viewportHeight));
  const uint8_t perspective = request.context.birdsEyePerspective;
  config.mode = map_projection::modeForScreen(
      request.birdsEye,
      board::display::navigationMapMotion && request.context.guidanceScreenActive,
      perspective);
  if (config.mode == map_projection::Mode::Horizontal) {
    config.horizontalHorizonY =
        request.overscanPixels + request.viewportHeight * .16;
  } else {
    config.topEdgeScale = map_projection::birdsEyeTopEdgeScale(
        map_projection::birdsEyePerspectiveForValue(perspective));
  }
  return map_projection::Projection(config);
}

bool Maps::buildRenderRequest(uint8_t requestedZoom, uint32_t nowMs,
                              RenderRequest &request) {
  return buildRenderRequestForScreen(
      requestedZoom, nowMs,
      isMapScreenActive() || isMapGuidanceScreenActive(),
      isMapGuidanceScreenActive(), request);
}

bool Maps::buildRenderRequestForScreen(uint8_t requestedZoom, uint32_t nowMs,
                                       bool mapVisible,
                                       bool guidanceScreenActive,
                                       RenderRequest &request) {
  requestedZoom = map_transform::clampRuntimeZoom(requestedZoom);
  invalidateRenderSemanticsForScreen(nowMs, requestedZoom, mapVisible,
                                     guidanceScreenActive);
  updatePresentedPoseForScreen(nowMs, mapVisible);

  const uint16_t viewportHeight = mapScrFull;
  if (mapScrWidth == 0 || viewportHeight == 0)
    return false;

  request = {};
  request.requestedAtMs = nowMs;
  request.zoom = requestedZoom;
  request.viewportWidth = mapScrWidth;
  request.viewportHeight = viewportHeight;
  request.context = captureRenderContextForScreen(
      nowMs, mapVisible, guidanceScreenActive);
  request.birdsEye = mapUsesBirdsEye(
      guidanceScreenActive, request.context.style.visibilityMask);
  captureRequestProvenance(request);
  request.styleSignature = styleSignature(request.context.style);
  request.navigationSignature =
      navigationSignatureForScreen(guidanceScreenActive);
  request.projectionSignature = projectionSignature(
      request.zoom, request.viewportWidth, request.viewportHeight,
      request.birdsEye, request.context.birdsEyePerspective);
  request.screenInstanceID = currentMapRenderInstanceID();
  request.screenType = currentMapRenderInstanceType();
  request.screenProfileSignature = currentMapRenderProfileSignature();

  const bool followPosition = request.context.followPosition;
  request.center = followPosition && hasPresentedPose
                       ? map_transform::WorldPoint{presentedPose.position.x,
                                                   presentedPose.position.y}
                       : map_transform::WorldPoint{static_cast<double>(point.x),
                                                   static_cast<double>(point.y)};
  request.context.presentedWorld =
      hasPresentedPose
          ? map_transform::WorldPoint{presentedPose.position.x,
                                      presentedPose.position.y}
          : request.context.measuredGpsWorld;

  // A square display needs the full gutter so heading changes cannot expose a
  // corner. The 1.75-inch panel is physically round: size its frame from the
  // measured speed and the last completed render, while retaining a 64 px
  // minimum and the original 96 px ceiling. This avoids rasterizing roughly a
  // fifth of a dense 658 x 658 frame at ordinary cycling speed without
  // spending the safety margin or weakening the publication coverage proof.
  const uint32_t expectedLatencyMs =
      std::max<uint32_t>(250U,
                         std::min<uint32_t>(5000U,
                                            lastCompletedRenderDurationMs));
  const double speedMetersPerSecond =
      std::max(0.0, static_cast<double>(gps.gpsData.speed) / 3.6);
  const double latitudeRadians =
      gps.gpsData.latitude * 3.14159265358979323846 / 180.0;
  const double worldUnitsPerMeter =
      1.0 / std::max(0.2, std::fabs(std::cos(latitudeRadians)));
  const double pixelsPerMeter =
      worldUnitsPerMeter * map_transform::worldToScreenScale(request.zoom);
  const uint16_t minimumOverscanPixels = MAP_RENDER_ROUND_VIEWPORT
      ? map_presentation::minimumRoundViewportOverscan(
            request.viewportWidth, request.viewportHeight,
            MAP_RENDER_SAFETY_PIXELS, MAP_RENDER_MINIMUM_OVERSCAN_PIXELS)
      : MAP_RENDER_MINIMUM_OVERSCAN_PIXELS;
  const double desiredOverscan = MAP_RENDER_ROUND_VIEWPORT
      ? map_presentation::refreshLeadPixels(
            speedMetersPerSecond, pixelsPerMeter, expectedLatencyMs,
            MAP_RENDER_SAFETY_PIXELS + 8U,
            minimumOverscanPixels,
            MAP_RENDER_OVERSCAN_PIXELS)
      : MAP_RENDER_OVERSCAN_PIXELS;
  request.overscanPixels = static_cast<uint16_t>(std::ceil(desiredOverscan));
  request.renderWidth = static_cast<uint16_t>(
      request.viewportWidth + request.overscanPixels * 2U);
  request.renderHeight = static_cast<uint16_t>(
      request.viewportHeight + request.overscanPixels * 2U);
  request.renderStridePixels =
      lv_draw_buf_width_to_stride(request.renderWidth,
                                  LV_COLOR_FORMAT_RGB565) /
      sizeof(uint16_t);
  request.context.labelViewportWidth = request.viewportWidth;
  request.context.labelViewportHeight = request.viewportHeight;
  request.context.labelGutter = request.overscanPixels;
  request.context.effectiveRotationMode = rotationMode == ROT_COURSE_UP ? 1 : 0;

  // The rectangular AMOLED keeps the rider free to move over a fixed
  // guidance frame. Keep the full camera for selection and crop only the
  // raster, using the same safety margin checked at publication.
  if (board::identity::amoled && !MAP_RENDER_ROUND_VIEWPORT &&
      !board::display::navigationMapMotion &&
      map_profile_protocol::STABLE_CAMERA_ENABLED && guidanceScreenActive &&
      !request.context.followViewportShift && !presentationGestureOwnsTransforms() &&
      !panel_video::useFollowCamera() && !panel_video::useArrowWindows() &&
      (request.context.style.visibilityMask & map_terrain::MASK) == 0 &&
      request.overscanPixels > MAP_RENDER_SAFETY_PIXELS) {
    request.followRasterInset = request.overscanPixels - MAP_RENDER_SAFETY_PIXELS;
  }

  const bool recoveringExit = exitRecoveryPending_ && guidanceScreenActive &&
                              rotationMode == ROT_COURSE_UP && presentedPose.headingValid;
  if (recoveringExit && MAP_RENDER_ROUND_VIEWPORT &&
      map_profile_protocol::STABLE_CAMERA_ENABLED &&
      (request.context.style.visibilityMask & map_terrain::MASK) == 0) {
    constexpr uint16_t kRecoveryMinimumGutter = 16;
    const uint16_t gutter = map_presentation::minimumRoundViewportOverscan(
        request.viewportWidth, request.viewportHeight, MAP_RENDER_SAFETY_PIXELS,
        kRecoveryMinimumGutter);
    if (request.overscanPixels > gutter)
      request.recoveryRasterInset = request.overscanPixels - gutter;
  }
  request.rotationRad = 0.0;
  if (rotationMode == ROT_COURSE_UP) {
    if (cameraHeadingValid_ && !recoveringExit) {
      // The family's filtered camera heading wins where it is set.
      request.rotationRad =
          -cameraHeadingDegrees_ * 3.14159265358979323846 / 180.0;
      lastCourseUpRotationRad_ = request.rotationRad;
      lastCourseUpRotationValid_ = true;
    } else if (hasPresentedPose && presentedPose.headingValid) {
      request.rotationRad =
          -posePresenter.settledHeading() * 3.14159265358979323846 / 180.0;
      lastCourseUpRotationRad_ = request.rotationRad;
      lastCourseUpRotationValid_ = true;
    } else if (publishedMapFrame &&
               visibleRenderResult.version.navigationEpoch ==
                   navigationEpoch) {
      request.rotationRad = visibleRenderResult.rotationRad;
    } else if (!request.context.navigationSessionActive) {
      // Course-up has no semantic direction before guidance starts. Permit an
      // initial north-up base so the idle Map + Navigation screen can show its
      // configured bird's-eye/3D scene. Once a route or maneuver is active,
      // the branch below still refuses to invent north from a missing course.
      request.rotationRad = 0.0;
    } else if (screenEntryPending_) {
      // A screen switch hides the map until a frame for the new screen is
      // published, and Map + Navigation shows its turn arrow only then.
      // Waiting for a course would leave the screen blank, arrow included,
      // until a rider who has stopped moves on. Draw it in the last course-up
      // direction instead, or north before there was one, as the screen
      // already does at start-up; the next real course turns it.
      request.rotationRad =
          lastCourseUpRotationValid_ ? lastCourseUpRotationRad_ : 0.0;
    } else {
      ESP_LOGW(TAG,
               "Course-up frame deferred: neither measured course nor route "
               "bearing is valid");
      return false;
    }
  }

  request.version.routeRevision = routeOverlay.revision();
  const bool movingGuidance = request.context.followViewportShift &&
      MAP_RENDER_ROUND_VIEWPORT && request.birdsEye &&
      (request.context.style.visibilityMask & map_terrain::MASK) == 0;
  const bool cameraLead = renderer_tuning::hasCameraLead(
      request.context.tuning.profile, movingGuidance);
  const bool warmRigidFollow = movingGuidance && !recoveringExit &&
      (cameraLead || request.context.bakeGuidanceRoute) &&
      followPosition && hasPresentedPose &&
      publishedMapFound && hasVisibleProjection && visibleRenderResult.drawMs != 0 &&
      (visibleRenderResult.detail == RenderDetail::Full ||
       visibleRenderResult.detail == RenderDetail::UpgradeStreetPreview) &&
      !visibleRenderResult.cameraTurn &&
      visibleRenderResult.projectionSignature == request.projectionSignature &&
      renderResultStillCurrent(visibleRenderResult);
  // The shown map still faces the street that the rider has left. Draw the new
  // street's view at once, its streets first, before preparing a later turn.
  // A slower rider's measured course is too uncertain for that.
  const bool leftShownStreet = movingGuidance && !recoveringExit &&
      guidanceScreenActive && followPosition && rotationMode == ROT_COURSE_UP &&
      !cameraHeadingValid_ && speedMetersPerSecond >= 2.0 && hasPresentedPose &&
      headingResolver.source() == map_presentation::HeadingResolver::Source::Measured &&
      publishedMapFrame && publishedMapFound &&
      visibleRenderResult.effectiveRotationMode == 1 &&
      renderResultStillCurrent(visibleRenderResult) &&
      map_camera::facesAnotherStreet(visibleRenderResult.rotationRad,
                                     request.rotationRad);
  // The first completed draw may include a block load. Predict the first
  // moving frame from its paint time plus a UI handoff margin when following
  // the same warm camera, so startup I/O cannot over-lead the rider.
  const uint32_t warmFollowLatencyMs = warmRigidFollow
      ? std::max<uint32_t>(250U, visibleRenderResult.drawMs + 150U)
      : expectedLatencyMs;
  // Aim the full raster at the expected position at worker completion. In
  // stable-camera modes the entire raster, including its mask, swaps together.
  if (map_profile_protocol::STABLE_CAMERA_ENABLED && cameraLead &&
      followPosition && hasPresentedPose && !presentedPose.predictionExhausted &&
      headingResolver.source() == map_presentation::HeadingResolver::Source::Measured) {
    double leadMeters = map_camera::predictiveLeadMeters(
        speedMetersPerSecond, presentedPose.observationAgeMs,
        expectedLatencyMs, pixelsPerMeter);
    request.cameraLeadMeters = leadMeters;
    const double leadHeading = recoveringExit ? presentedPose.headingDegrees : gps.gpsData.heading;
    const double course = leadHeading * map_presentation::kPi / 180.0;
    if (renderer_tuning::preparesTurns(request.context.tuning.profile, movingGuidance) &&
        !recoveringExit && !leftShownStreet && guidanceScreenActive &&
        publishedMapFrame && rotationMode == ROT_COURSE_UP &&
        !isStreetsOnly(visibleRenderResult.detail) &&
        renderResultStillCurrent(visibleRenderResult) &&
        leadMeters > 0.0) {
      const auto route = routeOverlay.snapshot();
      constexpr double kMetersPerMicrodegree =
          map_presentation::kPi * EARTH_RADIUS / (180.0 * 1e6);
      const double rawLat = gps.gpsData.latitude * 1e6;
      const double rawLon = gps.gpsData.longitude * 1e6;
      const auto localPoint = [&](size_t index) {
        return map_transform::WorldPoint{
            (route.points[index].lon - rawLon) * kMetersPerMicrodegree / worldUnitsPerMeter,
            (route.points[index].lat - rawLat) * kMetersPerMicrodegree};
      };
      const double turnLookahead = map_camera::turnLookaheadMeters(
          speedMetersPerSecond, presentedPose.observationAgeMs, expectedLatencyMs);
      request.cameraTurn = map_camera::upcomingCameraTurn(
          route.count, localPoint, gps.gpsData.heading, turnLookahead);
      if (request.cameraTurn) {
        auto &turn = *request.cameraTurn;
        turn.expectedArrivalAfterRequestMs = map_camera::estimateTurnArrivalMs(
            turn.distanceToCorner, speedMetersPerSecond, presentedPose.observationAgeMs);
        turn.corner = {
            request.context.measuredGpsWorld.x + turn.corner.x * worldUnitsPerMeter,
            request.context.measuredGpsWorld.y + turn.corner.y * worldUnitsPerMeter};
        for (size_t i = 0; i < turn.exitPathCount; ++i) {
          auto &point = turn.exitPath[i];
          point = {request.context.measuredGpsWorld.x + point.x * worldUnitsPerMeter,
                   request.context.measuredGpsWorld.y + point.y * worldUnitsPerMeter};
        }
        if (expiredTurnRetry_.blocks(turn, 1.0 / worldUnitsPerMeter)) {
          request.cameraTurn.reset();
#if FIRMWARE_DIAGNOSTICS
          if (expiredTurnRetry_.firstBlockedReport())
            Serial.printf("CAMQUEUE window=%lu t=%lu reason=expired-turn-repeat\n",
                          (unsigned long)request.context.rendererDiagnosticsWindowId,
                          (unsigned long)nowMs);
#endif
        }
      }
      if (request.cameraTurn) {
        const auto &turn = *request.cameraTurn;
        const double exit = turn.exitDegrees * map_presentation::kPi / 180.0;
        const double exitLead = std::max(0.0, leadMeters - turn.distanceToCorner) *
                                worldUnitsPerMeter;
        request.center = {turn.corner.x + std::sin(exit) * exitLead,
                          turn.corner.y + std::cos(exit) * exitLead};
        request.rotationRad = -exit;
        request.version.routeRevision = route.revision;
      }
    }
    if (!request.cameraTurn) {
      if (warmRigidFollow || leftShownStreet) {
        constexpr uint32_t kTurnPreviewLatencyMs = 250;
        leadMeters = map_camera::predictiveLeadMeters(
            speedMetersPerSecond, presentedPose.observationAgeMs,
            leftShownStreet ? kTurnPreviewLatencyMs : warmFollowLatencyMs,
            pixelsPerMeter);
        request.cameraLeadMeters = leadMeters;
      }
      const double leadWorld = worldUnitsPerMeter * leadMeters;
      request.center.x += std::sin(course) * leadWorld;
      request.center.y += std::cos(course) * leadWorld;
    }
  } else if (!map_profile_protocol::STABLE_CAMERA_ENABLED && followPosition &&
      hasPresentedPose && presentedPose.headingValid) {
    const double leadPixels = map_presentation::refreshLeadPixels(
        speedMetersPerSecond, pixelsPerMeter, expectedLatencyMs, 0.0, 0.0,
        request.overscanPixels - MAP_RENDER_SAFETY_PIXELS);
    if (pixelsPerMeter > 0.0 && leadPixels > 0.0) {
      const double leadWorld =
          leadPixels / pixelsPerMeter * worldUnitsPerMeter;
      const double headingRadians =
          map_presentation::normalizeDegrees(presentedPose.headingDegrees) *
          3.14159265358979323846 / 180.0;
      request.center.x += std::sin(headingRadians) * leadWorld;
      request.center.y += std::cos(headingRadians) * leadWorld;
    }
  }

  request.version.navigationEpoch = navigationEpoch;
  request.version.styleEpoch = styleEpoch;
  request.version.mapEpoch = mapEpoch;
  request.version.projectionEpoch = projectionEpoch;
  request.version.diagnosticsWindowId =
      request.context.rendererDiagnosticsWindowId;
  if (request.recoveryRasterInset != 0 &&
      cachedBlockCount.load(std::memory_order_acquire) != 0) {
    request.detail = RenderDetail::TryExitPreview;
  } else if (leftShownStreet &&
             cachedBlockCount.load(std::memory_order_acquire) != 0) {
    request.detail = RenderDetail::TryTurnPreview;
  } else if (map_profile_protocol::STABLE_CAMERA_ENABLED && !board::display::monochrome &&
      mapVisible && !request.cameraTurn &&
      (request.context.style.visibilityMask & map_terrain::MASK) == 0 &&
      cachedBlockCount.load(std::memory_order_acquire) == 0 &&
      (!publishedMapFrame || !publishedMapFound ||
       !renderResultStillCurrent(visibleRenderResult))) {
    request.detail = RenderDetail::TryStreetPreview;
  }
  if (warmRigidFollow && request.detail == RenderDetail::Full && !request.cameraTurn)
    request.rigidFollowPixelsPerSecond = speedMetersPerSecond * pixelsPerMeter;
  return true;
}

bool Maps::cameraTurnMatchesRoute(const map_camera::CameraTurn &turn,
                                  uint32_t turnRevision, const RouteSnapshot &route) {
  if (route.revision == turnRevision)
    return true;
  const double scale = std::max(
      0.2, std::cos(gps.gpsData.latitude * map_presentation::kPi / 180.0));
  return map_camera::routeWindowKeepsTurnExit(
      turn, route.count, [&](size_t index) {
        const auto &point = route.points[index];
        return map_transform::WorldPoint{lon2x(point.lon / 1e6), lat2y(point.lat / 1e6)};
      }, scale);
}

bool Maps::submitRenderRequest(const RenderRequest &immutableRequest) {
  if (blockMemoryPressure_.load(std::memory_order_acquire) &&
      millis() - blockRetrySinceMs_.load(std::memory_order_relaxed) < 1000U)
    return false;
  if (renderStateMutex == nullptr || renderWorkerTaskHandle == nullptr)
    return false;
  RenderRequest request = immutableRequest;
  if (xSemaphoreTake(renderStateMutex, 0) != pdTRUE)
    return false;
  // Coalesce same-route camera requests until the matched exit frame is ready.
  // A changed route or render epoch can still supersede the pair.
  if (latestRenderRequestValid && isExitPreviewPair(latestRenderRequest.detail) &&
      (latestRenderRequest.version.sequence > lastTakenRenderSequence ||
       renderJobs.state() != map_render_job::State::Idle) &&
      latestRenderRequest.version.routeRevision == request.version.routeRevision &&
      map_render_job::Version::sameFrame(latestRenderRequest.version, request.version)) {
    xSemaphoreGive(renderStateMutex);
    return true;
  }
  // Coalesce subpixel motion only. A queued refinement must follow a
  // different camera without making it go through another cold preview.
  if (latestRenderRequestValid &&
      latestRenderRequest.detail == RenderDetail::UpgradeStreetPreview &&
      latestRenderRequest.version.sequence > lastTakenRenderSequence &&
      map_render_job::Version::sameFrame(latestRenderRequest.version, request.version)) {
    if (map_camera::streetPreviewServes(
            makeRequestProjection(latestRenderRequest), request.center, request.rotationRad,
            request.cameraTurn.has_value(), isExitPreviewPair(request.detail))) {
      xSemaphoreGive(renderStateMutex);
      return true;
    }
    if (request.detail == RenderDetail::TryStreetPreview ||
        (request.detail == RenderDetail::TryTurnPreview &&
         !map_camera::facesAnotherStreet(latestRenderRequest.rotationRad,
                                         request.rotationRad)))
      request.detail = RenderDetail::UpgradeStreetPreview;
  }
  if (!request.cameraTurn && activeCourseBearing_ && !cameraHeadingValid_ &&
      renderJobs.state() == map_render_job::State::Rendering &&
      request.context.effectiveRotationMode == 1 &&
      headingResolver.source() == map_presentation::HeadingResolver::Source::Measured &&
      turnedAwayStop_.take(*activeCourseBearing_, request.rotationRad,
                           gps.gpsData.speed / 3.6,
                           request.detail == RenderDetail::TryTurnPreview)) {
    // The worker stops at its next checkpoint and takes the newest request,
    // or a prepared turn that is already queued below.
    renderJobs.requestCancellation();
    gMapRenderCancellationGeneration.fetch_add(1, std::memory_order_acq_rel);
    activeCourseBearing_.reset();
  }
  // Give an already planned turn a chance to start after the active job
  // yields. A late ordinary request can otherwise overwrite the turn as the
  // rider crosses the corner. Expired turns and new map semantics still win.
  // So does a rider who has already turned: the streets alone are quicker.
  constexpr uint32_t kTurnQueueLimitMs = 1500;
  if (!request.cameraTurn && latestRenderRequestValid &&
      request.detail != RenderDetail::TryTurnPreview &&
      latestRenderRequest.cameraTurn &&
      latestRenderRequest.version.sequence > lastTakenRenderSequence &&
      map_render_job::Version::sameFrame(latestRenderRequest.version, request.version) &&
      request.requestedAtMs - latestRenderRequest.requestedAtMs < kTurnQueueLimitMs &&
      cameraTurnMatchesRoute(*latestRenderRequest.cameraTurn,
          latestRenderRequest.version.routeRevision, routeOverlay.snapshot())) {
    xSemaphoreGive(renderStateMutex);
    return true;
  }
  [[maybe_unused]] map_render_job::Version replacedTurn{};
  if (request.cameraTurn && renderJobs.state() == map_render_job::State::Rendering &&
      activeCameraTurn_ && request.version.routeRevision != renderJobs.active().routeRevision) {
    const auto route = routeOverlay.snapshot();
    if (route.revision == request.version.routeRevision &&
        !cameraTurnMatchesRoute(*activeCameraTurn_, renderJobs.active().routeRevision, route)) {
      // A geometry refresh that keeps the old exit still allows its render
      // to finish. A real reroute frees the worker at its next checkpoint.
      replacedTurn = renderJobs.active();
      renderJobs.requestCancellation();
      gMapRenderCancellationGeneration.fetch_add(1, std::memory_order_acq_rel);
      activeCameraTurn_.reset();
    }
  }
  request.version = renderJobs.submit(request.version);
#if FIRMWARE_DIAGNOSTICS
  renderer_diagnostics::noteJobForWindow(
      request.version.diagnosticsWindowId,
      renderer_diagnostics::JobEvent::Requested);
#endif
  latestRenderRequest = request;
  latestRenderRequestValid = true;
  exitRecoveryPending_ = false;
  if (renderJobs.state() == map_render_job::State::Ready &&
      !map_render_job::Version::sameFrame(renderJobs.ready(),
                                          request.version)) {
#if FIRMWARE_DIAGNOSTICS
    renderer_diagnostics::noteJobForWindow(
        renderJobs.ready().diagnosticsWindowId,
        renderer_diagnostics::JobEvent::Stale);
#endif
    renderJobs.rejectReadyAsStale();
    discardReadyRenderResult();
  }
  gMapRenderLatestSequence.store(request.version.sequence,
                                 std::memory_order_release);
  const TaskHandle_t worker = renderWorkerTaskHandle;
  xSemaphoreGive(renderStateMutex);
  if (worker != nullptr)
    xTaskNotifyGive(worker);
#if FIRMWARE_DIAGNOSTICS
  if (replacedTurn.sequence != 0) {
    Serial.printf("CAMQUEUE window=%lu t=%lu retired=%lu replacement=%lu "
                  "reason=route-replaced\n",
                  (unsigned long)request.version.diagnosticsWindowId,
                  (unsigned long)request.requestedAtMs, (unsigned long)replacedTurn.sequence,
                  (unsigned long)request.version.sequence);
  }
#endif
  MAPIO_LOG("MAPIO: render-submit seq=%lu route=%lu nav=%lu style=%lu "
            "map=%lu projection=%lu center=(%.1f,%.1f) rotation=%.3f\n",
            (unsigned long)request.version.sequence,
            (unsigned long)request.version.routeRevision,
            (unsigned long)request.version.navigationEpoch,
            (unsigned long)request.version.styleEpoch,
            (unsigned long)request.version.mapEpoch,
            (unsigned long)request.version.projectionEpoch, request.center.x,
            request.center.y, request.rotationRad);
  return true;
}

bool Maps::takeWorkerRequest(RenderRequest &request) {
  if (renderStateMutex == nullptr)
    return false;
  if (xSemaphoreTake(renderStateMutex, portMAX_DELAY) != pdTRUE)
    return false;
  const uint32_t cancellationGeneration =
      gMapRenderCancellationGeneration.load(std::memory_order_acquire);
  if (readyRenderResultValid &&
      readyRenderResult.cancellationGeneration != cancellationGeneration) {
    renderJobs.rejectReadyAsStale();
#if FIRMWARE_DIAGNOSTICS
    renderer_diagnostics::noteJobForWindow(
        readyRenderResult.version.diagnosticsWindowId,
        renderer_diagnostics::JobEvent::Stale);
#endif
    discardReadyRenderResult();
  }
  bool available =
      (pendingStorageControl_ == nullptr || pendingStorageControlDeferrable_) &&
      !pendingVectorMapActivationValid &&
      !completedVectorMapActivationValid && latestRenderRequestValid &&
      latestRenderRequest.version.sequence ==
          gMapRenderLatestSequence.load(std::memory_order_acquire) &&
      latestRenderRequest.version.sequence > lastTakenRenderSequence &&
      renderJobs.beginLatest();
  std::optional<RigidFollowReference> followReference;
  if (available) {
    request = latestRenderRequest;
    available = request.version == renderJobs.active();
    if (available) {
      request.cancellationGeneration =
          gMapRenderCancellationGeneration.load(std::memory_order_acquire);
      lastTakenRenderSequence = request.version.sequence;
      activeCameraTurn_ = request.cameraTurn;
      activeCourseBearing_.reset();
      if (!request.cameraTurn &&
          (request.detail == RenderDetail::Full ||
           request.detail == RenderDetail::UpgradeStreetPreview) &&
          request.context.followPosition && request.context.effectiveRotationMode == 1)
        activeCourseBearing_ = request.rotationRad;
      if (request.rigidFollowPixelsPerSecond > 0.0 && rigidFollowReference_ &&
          map_render_job::Version::sameFrame(rigidFollowReference_->version, request.version) &&
          rigidFollowReference_->projectionSignature == request.projectionSignature)
        followReference = rigidFollowReference_;
#if FIRMWARE_DIAGNOSTICS
      renderer_diagnostics::noteJobForWindow(
          request.version.diagnosticsWindowId,
          renderer_diagnostics::JobEvent::Started);
#endif
    } else {
#if FIRMWARE_DIAGNOSTICS
      renderer_diagnostics::noteJobForWindow(
          renderJobs.active().diagnosticsWindowId,
          renderer_diagnostics::JobEvent::Cancelled);
#endif
      renderJobs.cancelActive();
    }
  }
  xSemaphoreGive(renderStateMutex);
  if (followReference) {
    const auto rawCenter = request.center;
    const double rawBearing = request.rotationRad;
    const auto target = map_camera::rigidFollowTarget(
        followReference->center, followReference->bearing, rawCenter, rawBearing,
        map_transform::worldToScreenScale(request.zoom),
        request.rigidFollowPixelsPerSecond, followReference->drawMs + 150U);
    request.center = target.center;
    request.rotationRad = target.bearing;
    if (target.compact) {
      // Keep the full projection and block bounds when painting the crop.
      const uint16_t gutter = map_presentation::minimumRoundViewportOverscan(
          request.viewportWidth, request.viewportHeight,
          MAP_RENDER_SAFETY_PIXELS, 48);
      if (request.overscanPixels > gutter)
        request.followRasterInset = request.overscanPixels - gutter;
    }
#if DEVICE_REMOTE_DEBUG
    const auto step = [&](map_transform::WorldPoint center) {
      return std::lround(10.0 * map_transform::worldToScreenScale(request.zoom) *
          std::hypot(center.x - followReference->center.x,
                     center.y - followReference->center.y));
    };
    const auto angle = [&](double bearing) {
      return std::lround(10.0 * map_presentation::signedHeadingDelta(
          followReference->bearing * 180.0 / map_presentation::kPi,
          bearing * 180.0 / map_presentation::kPi));
    };
    Serial.printf("RIGIDJOB frame=%lu base=%lu t=%lu rawPx10=%ld stepPx10=%ld rawDeg10=%ld stepDeg10=%ld inset=%u\n",
                  (unsigned long)request.version.sequence,
                  (unsigned long)followReference->version.sequence, (unsigned long)millis(),
                  step(rawCenter), step(request.center), angle(rawBearing),
                  angle(request.rotationRad), (unsigned)request.followRasterInset);
#endif
  }
  return available;
}

bool Maps::renderRequestStillCurrent(const RenderRequest &request) const {
  const bool guidanceScreenActive = isMapGuidanceScreenActive();
  const ScreenMapRenderSettings &style = map_profile_protocol::select(
      mapRenderSettings.mapStyle, mapRenderSettings.mapNavigationStyle,
      guidanceScreenActive);
  return request.version.navigationEpoch == navigationEpoch &&
         request.version.styleEpoch == styleEpoch &&
         request.version.mapEpoch == mapEpoch &&
         request.version.projectionEpoch == projectionEpoch &&
         request.styleSignature == styleSignature(style) &&
         request.screenInstanceID == currentMapRenderInstanceID() &&
         request.screenType == currentMapRenderInstanceType() &&
         request.screenProfileSignature == currentMapRenderProfileSignature() &&
         request.navigationSignature ==
             navigationSignatureForScreen(guidanceScreenActive) &&
         request.projectionSignature == projectionSignature(
             request.zoom, request.viewportWidth, request.viewportHeight,
             mapUsesBirdsEye(guidanceScreenActive, style.visibilityMask),
             mapBirdsEyePerspective(style.visibilityMask));
}

bool Maps::renderResultStillCurrent(const RenderResult &result) const {
  RenderRequest request;
  request.version = result.version;
  request.styleSignature = result.styleSignature;
  request.navigationSignature = result.navigationSignature;
  request.projectionSignature = result.projectionSignature;
  request.screenInstanceID = result.screenInstanceID;
  request.screenType = result.screenType;
  request.screenProfileSignature = result.screenProfileSignature;
  request.zoom = result.viewport.zoom;
  request.viewportWidth = result.viewportWidth;
  request.viewportHeight = result.viewportHeight;
  request.birdsEye = result.projection.isBirdsEye();
  return (!isExitPreviewPair(result.detail) ||
          result.version.routeRevision == routeOverlay.revision()) &&
         renderRequestStillCurrent(request);
}

bool Maps::startRenderWorker() {
  if (shutdownAdmissionClosed_.load(std::memory_order_acquire)) return false;
  if (renderWorkerExited.load(std::memory_order_acquire) &&
      !reclaimRenderWorker()) return false;
  if (renderWorkerTaskHandle != nullptr) {
    return !renderWorkerShutdown.load(std::memory_order_acquire);
  }
  if (renderStateMutex == nullptr)
    renderStateMutex = xSemaphoreCreateMutex();
  if (renderStateMutex == nullptr)
    return false;

  renderWorkerShutdown.store(false, std::memory_order_release);
  renderWorkerExited.store(false, std::memory_order_release);
  renderWorkerRestartAfterExit.store(false, std::memory_order_release);
  gMapRenderWorkerShutdown.store(false, std::memory_order_release);
  gMapRenderControlOperation.store(false, std::memory_order_release);
  gMapRenderLatestSequence.store(0, std::memory_order_release);
  gMapRenderActiveSequence.store(0, std::memory_order_release);
  gMapRenderCancellationGeneration.store(0, std::memory_order_release);
  gMapRenderActiveCancellationGeneration.store(0,
                                               std::memory_order_release);
  renderJobs.reset();
  latestRenderRequestValid = false;
  pendingNearbySearchValid = false;
  readyNearbySearchValid = false;
  lastTakenRenderSequence = 0;
  discardReadyRenderResult();
  renderFailurePending = false;
  // Rasterization needs a deliberately large stack, but Wi-Fi AP startup also
  // needs a sizeable contiguous internal allocation. Keeping this always-on
  // worker in internal DRAM can therefore make map transfer crash inside the
  // Wi-Fi driver before it has a chance to report an allocation failure. The
  // AMOLED boards have PSRAM and their SDK configuration explicitly permits
  // external task stacks, so reserve internal RAM for radio/driver work.
  // ESP-IDF allows that only while the stack is never used with the flash
  // cache disabled. This worker reads removable SD alone: map files never use
  // the FFat fallback (see mapFilesAvailable()), whose reads disable the cache.
  constexpr UBaseType_t workerStackCaps = MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT;
  // IDLE0 is the only production TWDT subscriber. The renderer runs one level
  // above idle for deterministic progress, while its cooperative checkpoints
  // block every 10 ms to give IDLE0 a bounded watchdog-feeding window. FatFs
  // and SPI waits block independently and therefore also release the CPU.
  BaseType_t created = xTaskCreatePinnedToCoreWithCaps(
      renderWorkerTaskThunk, "map_render", MAP_RENDER_WORKER_STACK_BYTES, this,
      tskIDLE_PRIORITY + 1, &renderWorkerTaskHandle, 0, workerStackCaps);
  if (created != pdPASS) {
    renderWorkerTaskHandle = nullptr;
    renderWorkerExited.store(true, std::memory_order_release);
    ESP_LOGE(TAG, "Could not create map render worker");
    return false;
  }
  return true;
}

bool Maps::pollShutdownQuiescence() {
  // Called only after transfer activation, rollback and their UI mailboxes
  // are terminal. Never stop the sole storage owner before it ACKs that work.
  shutdownAdmissionClosed_.store(true, std::memory_order_release);
  (void)reclaimRenderWorker();
  if (renderStateMutex != nullptr &&
      xSemaphoreTake(renderStateMutex, 0) != pdTRUE) return false;
  const bool pending = pendingStorageControl_ != nullptr ||
                       pendingVectorMapActivationValid;
  if (pending) {
    if (renderStateMutex != nullptr) xSemaphoreGive(renderStateMutex);
    return false;
  }
  renderWorkerRestartAfterExit.store(false, std::memory_order_release);
  renderWorkerShutdown.store(true, std::memory_order_release);
  gMapRenderWorkerShutdown.store(true, std::memory_order_release);
  const TaskHandle_t worker = renderWorkerTaskHandle;
  if (worker != nullptr) xTaskNotifyGive(worker);
  const bool stopped = worker == nullptr &&
      renderWorkerExited.load(std::memory_order_acquire);
  if (renderStateMutex != nullptr) xSemaphoreGive(renderStateMutex);
  return stopped;
}

bool Maps::reclaimRenderWorker() {
  uint32_t stackMarker = 0;
  if (!esp_ptr_internal(&stackMarker)) return false;
  if (renderStateMutex != nullptr &&
      xSemaphoreTake(renderStateMutex, 0) != pdTRUE) return false;
  const TaskHandle_t worker = renderWorkerTaskHandle;
  const bool ready = worker == nullptr ||
      (renderWorkerExited.load(std::memory_order_acquire) &&
       worker != xTaskGetCurrentTaskHandle());
  if (worker != nullptr && ready) {
    // Only the owner reclaims the finished PSRAM worker. Publishing a null
    // handle before deletion would allow a restart to race the old task.
    vTaskDeleteWithCaps(worker);
    renderWorkerTaskHandle = nullptr;
  }
  if (renderStateMutex != nullptr) xSemaphoreGive(renderStateMutex);
  return ready;
}

bool Maps::stopRenderWorker() {
  TaskHandle_t worker = renderWorkerTaskHandle;
  if (worker == nullptr) {
    renderWorkerRestartAfterExit.store(false, std::memory_order_release);
    renderWorkerExited.store(true, std::memory_order_release);
    return true;
  }

  renderWorkerShutdown.store(true, std::memory_order_release);
  gMapRenderWorkerShutdown.store(true, std::memory_order_release);
  gMapRenderLatestSequence.fetch_add(1, std::memory_order_acq_rel);
  xTaskNotifyGive(worker);

  // This is an exceptional control-plane path (screen destruction or map-root
  // mutation), never a normal LVGL tick. Do not free worker-owned surfaces if
  // a bounded storage operation has not returned yet.
  const uint32_t started = millis();
  while (!renderWorkerExited.load(std::memory_order_acquire) &&
         static_cast<uint32_t>(millis() - started) < 2500U) {
    vTaskDelay(pdMS_TO_TICKS(2));
  }
  if (!renderWorkerExited.load(std::memory_order_acquire)) {
    // The caller leaves worker-owned state untouched. Once the delayed IO
    // checkpoint returns, the UI pipeline restarts the old, still-valid map
    // root instead of silently leaving navigation on a frozen frame.
    renderWorkerRestartAfterExit.store(true, std::memory_order_release);
    ESP_LOGE(TAG, "Map render worker did not stop cleanly; state preserved");
    return false;
  }
  if (!reclaimRenderWorker()) {
    renderWorkerRestartAfterExit.store(true, std::memory_order_release);
    return false;
  }
  renderWorkerRestartAfterExit.store(false, std::memory_order_release);
  gMapRenderWorkerShutdown.store(false, std::memory_order_release);
  renderWorkerShutdown.store(false, std::memory_order_release);
  return true;
}

bool Maps::recoverRenderWorkerIfNeeded() {
  if (!renderWorkerRestartAfterExit.load(std::memory_order_acquire))
    return renderWorkerTaskHandle != nullptr;
  if (!renderWorkerExited.load(std::memory_order_acquire))
    return false;
  if (startRenderWorker())
    return true;
  renderWorkerRestartAfterExit.store(true, std::memory_order_release);
  return false;
}

void Maps::renderWorkerTaskThunk(void *argument) {
  auto *maps = static_cast<Maps *>(argument);
  if (maps != nullptr) {
    maps->renderWorkerLoop();
    maps->renderWorkerExited.store(true, std::memory_order_release);
  }
  // All logging, stack sampling and renderer cleanup precede this publication.
  // The internal owner deletes this parked task with the matching WithCaps API.
  for (;;)
    vTaskSuspend(nullptr);
}

bool Maps::prepareMapScene(const RenderRequest &request, RenderResult &result) {
  const auto &bounds = result.viewport.bbox;
  if (map_profile_protocol::STABLE_CAMERA_ENABLED &&
      preparedScene.covers(request.version.mapEpoch, bounds.min.x, bounds.min.y,
                           bounds.max.x, bounds.max.y)) {
    result.sceneReused = true;
    result.sceneGeneration = preparedScene.generation;
    // The scene covers whole blocks, their resident buildings only the last
    // view.
    return refreshBuildingPages(bounds, memCache);
  }
  if (!getMapBlocks(result.viewport.bbox, memCache, &result.unavailableCode))
    return false;
  if (!map_profile_protocol::STABLE_CAMERA_ENABLED)
    return true;

  // A scene never owns another copy of the decoded geometry. The single
  // worker cannot mutate this block set until the view pass has finished.
  const int32_t minX = bounds.min.x & ~MAPBLOCK_MASK;
  const int32_t minY = bounds.min.y & ~MAPBLOCK_MASK;
  const int32_t maxX = bounds.max.x & ~MAPBLOCK_MASK;
  const int32_t maxY = bounds.max.y & ~MAPBLOCK_MASK;
  bool complete = true;
  for (int64_t y = minY; y <= maxY; y += (1 << MAPBLOCK_SIZE_BITS)) {
    for (int64_t x = minX; x <= maxX; x += (1 << MAPBLOCK_SIZE_BITS)) {
      const auto block = std::find_if(memCache.blocks.begin(), memCache.blocks.end(),
          [x, y](const MapBlock *b) { return b->offset.x == x && b->offset.y == y; });
      complete = complete && block != memCache.blocks.end();
    }
  }
  // Missing blocks are retried by the loader, never cached as a complete scene.
  if (complete) {
    preparedScene.prepared(request.version.mapEpoch, minX, minY,
                           maxX + MAPBLOCK_MASK, maxY + MAPBLOCK_MASK);
  }
  std::sort(memCache.blocks.begin(), memCache.blocks.end(),
      [](const MapBlock *a, const MapBlock *b) {
        return a->offset.y != b->offset.y ? a->offset.y < b->offset.y
                                         : a->offset.x < b->offset.x;
      });
  // Zero explicitly identifies an incomplete, non-reusable preparation rather
  // than attributing these pixels to a previous complete scene's generation.
  result.sceneGeneration = preparedScene.valid ? preparedScene.generation : 0;
  return true;
}

void Maps::renderWorkerLoop() {
  uint32_t lastStackSampleMs = 0;
  const auto sampleStack = [&lastStackSampleMs](bool force) {
    const uint32_t now = millis();
    if (force || static_cast<uint32_t>(now - lastStackSampleMs) >= 1000U) {
      renderer_diagnostics::sampleRendererStackBytes(
          static_cast<uint32_t>(uxTaskGetStackHighWaterMark(nullptr)));
      lastStackSampleMs = now;
    }
  };
  sampleStack(true);
  gMapRenderWorkerTaskHandle = xTaskGetCurrentTaskHandle();
  runtime_watchdog_diagnostics::registerCurrentTask(
      runtime_watchdog_diagnostics::Role::MapRender,
      runtime_watchdog_diagnostics::Phase::Waiting);
  MAPIO_LOG("MAPIO: render-worker started core=%d\n", xPortGetCoreID());
  while (!renderWorkerShutdown.load(std::memory_order_acquire)) {
    sampleStack(false);
    (void)ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(50));
    if (renderWorkerShutdown.load(std::memory_order_acquire))
      break;

    if (processPendingStorageControl() || processPendingVectorMapActivation())
      continue;

    // A sustained stream of superseding frames must not starve a Nearby
    // query. Render first, then allow one bounded query slice per frame.
#if MAP_POIS_RUNTIME_ENABLED
    bool nearbySliceRan = false;
#endif
    RenderRequest request;
    while (takeWorkerRequest(request)) {
      gMapRenderActiveSequence.store(request.version.sequence,
                                     std::memory_order_release);
      gMapRenderActiveCancellationGeneration.store(
          request.cancellationGeneration,
          std::memory_order_release);
      gMapRenderSliceCount.store(0, std::memory_order_relaxed);
      gMapRenderLongestSliceUs.store(0, std::memory_order_relaxed);
      gMapRenderLastCheckpointUs = micros();
      gMapRenderLastIdleReleaseUs = gMapRenderLastCheckpointUs;
      const uint32_t startMs = millis();
#if DEVICE_REMOTE_DEBUG
      if (startMs < 30000U || request.detail != RenderDetail::Full)
        Serial.printf("COLDWORK begin frame=%lu window=%lu stage=%u t=%lu req=%lu\n",
                      (unsigned long)request.version.sequence,
                      (unsigned long)request.version.diagnosticsWindowId,
                      (unsigned)request.detail, (unsigned long)startMs,
                      (unsigned long)request.requestedAtMs);
#endif
      RenderResult result;
      result.version = request.version;
      result.cancellationGeneration = request.cancellationGeneration;
      result.tuningProfile = request.context.tuning.profile;
      result.requestedAtMs = request.requestedAtMs;
      result.detail = request.detail;
      result.cameraTurn = request.cameraTurn;
      result.cameraLeadMeters = request.cameraLeadMeters;
      result.effectiveRotationMode = request.context.effectiveRotationMode;
      result.labelDensity = request.context.style.labelDensity;
      result.labelOrientation = request.context.style.labelOrientation;
      result.center = request.center;
      result.styleSignature = request.styleSignature;
      result.navigationSignature = request.navigationSignature;
      result.projectionSignature = request.projectionSignature;
      result.screenInstanceID = request.screenInstanceID;
      result.screenType = request.screenType;
      result.screenProfileSignature = request.screenProfileSignature;
      result.viewportWidth = request.viewportWidth;
      result.viewportHeight = request.viewportHeight;
      result.renderWidth = request.renderWidth;
      result.renderHeight = request.renderHeight;
      result.overscanPixels = request.overscanPixels;
      result.renderStridePixels = request.renderStridePixels;
      result.rotationRad = request.rotationRad;
      result.followPosition = request.context.followPosition;
      result.capturedFixSequence = request.capturedFixSequence;
      result.capturedFixAtMs = request.capturedFixAtMs;
      result.capturedSpeedKmh = request.capturedSpeedKmh;
      result.capturedHeadingDegrees = request.capturedHeadingDegrees;
      result.capturedHeadingValid = request.capturedHeadingValid;
      result.projection = makeRequestProjection(request);
      result.viewport.zoom = request.zoom;
      result.viewport.rasterOriginX = request.center.x;
      result.viewport.rasterOriginY = request.center.y;
      result.viewport.rasterCellOffsetX = 0;
      result.viewport.rasterCellOffsetY = 0;
      result.viewport.center = Point32(
          static_cast<int32_t>(std::round(request.center.x)),
          static_cast<int32_t>(std::round(request.center.y)));
      const auto worldBounds = result.projection.worldBounds(4.0);
      result.viewport.bbox.min = Point32(
          static_cast<int32_t>(std::floor(worldBounds.min.x)),
          static_cast<int32_t>(std::floor(worldBounds.min.y)));
      result.viewport.bbox.max = Point32(
          static_cast<int32_t>(std::ceil(worldBounds.max.x)),
          static_cast<int32_t>(std::ceil(worldBounds.max.y)));
      const uint16_t inset = std::max(request.recoveryRasterInset, request.followRasterInset);
      if (inset != 0) {
        // Keep the full camera's world bounds, near plane and selection
        // budget. Only pixels in the centered crop need to be painted.
        result.projection = result.projection.insetRaster(inset);
        result.overscanPixels -= inset;
        result.renderWidth = result.projection.config().viewportWidth;
        result.renderHeight = result.projection.config().viewportHeight;
        result.renderStridePixels =
            lv_draw_buf_width_to_stride(result.renderWidth, LV_COLOR_FORMAT_RGB565) /
            sizeof(uint16_t);
        request.context.labelGutter = result.overscanPixels;
      }

      bool completed = false;
      try {
        power_management::ScopedLock powerLock(
            power_management::LockDomain::Map);
        runtime_watchdog_diagnostics::notePhase(
            runtime_watchdog_diagnostics::Role::MapRender,
            runtime_watchdog_diagnostics::Phase::MapBlockPlanning,
            request.version.sequence);
        const size_t requiredBytes = result.renderStridePixels *
                                     result.renderHeight * sizeof(uint16_t);
        if (bufMapTemp != nullptr && requiredBytes <= bufMapTempSize) {
          map_surface::Rgb565Surface target{static_cast<uint16_t *>(bufMapTemp),
              result.renderWidth, result.renderHeight, result.renderStridePixels};
          if (request.detail == RenderDetail::TryStreetPreview) {
            const uint32_t previewStart = millis();
            completed = drawStreetPreview(request, result, target);
            result.mapFound = completed;
            result.drawMs = millis() - previewStart;
#if DEVICE_REMOTE_DEBUG
            Serial.printf("COLDPREP window=%lu frame=%lu zoom=%u usable=%u ms=%lu segments=%lu\n",
                          (unsigned long)request.version.diagnosticsWindowId,
                          (unsigned long)request.version.sequence, (unsigned)request.zoom,
                          completed ? 1U : 0U, (unsigned long)result.drawMs,
                          (unsigned long)result.previewSegments);
#endif
            if (!completed)
              result.detail = RenderDetail::Full;
          }
          const bool turnedStreets = request.detail == RenderDetail::TryExitPreview ||
                                     request.detail == RenderDetail::TryTurnPreview;
          bool streetsLoaded = turnedStreets && preparedScene.covers(
              request.version.mapEpoch,
              result.viewport.bbox.min.x, result.viewport.bbox.min.y,
              result.viewport.bbox.max.x, result.viewport.bbox.max.y);
          if (streetsLoaded) {
            // A covered view has its streets in memory. Only its buildings can
            // need the card, and the complete map after this one loads them.
            result.sceneReused = true;
            result.sceneGeneration = preparedScene.generation;
          } else if (request.detail == RenderDetail::TryTurnPreview &&
                     !shouldCancelMapRenderWork()) {
            // The new direction reaches beyond the loaded blocks. The complete
            // map needs them as well, and the streets are still much sooner.
            const uint32_t blocksStartMs = millis();
            streetsLoaded = prepareMapScene(request, result);
            result.blocksMs = millis() - blocksStartMs;
          }
          if (streetsLoaded && !shouldCancelMapRenderWork()) {
            const uint32_t streetsStartMs = millis();
            result.mapFound = isMapFound.load(std::memory_order_acquire);
            completed = readVectorMap(
                result.viewport, memCache, target, request.zoom,
                request.rotationRad, result.projection, request.context,
                false, true, nullptr, nullptr, nullptr, &result.previewSegments);
            result.drawMs = millis() - streetsStartMs;
          }
          if (turnedStreets && !completed) {
            result.detail = RenderDetail::Full;
            result.previewSegments = 0;
          }
          if (!completed && !shouldCancelMapRenderWork()) {
            const uint32_t blocksStartMs = millis();
            const bool blocksLoaded = prepareMapScene(request, result);
            result.blocksMs = millis() - blocksStartMs;
            result.mapFound = isMapFound.load(std::memory_order_acquire);
            if (blocksLoaded && !shouldCancelMapRenderWork()) {
              runtime_watchdog_diagnostics::notePhase(
                  runtime_watchdog_diagnostics::Role::MapRender,
                  runtime_watchdog_diagnostics::Phase::MapRaster,
                  request.version.sequence);
              const uint32_t drawStartMs = millis();
              completed = readVectorMap(
                  result.viewport, memCache, target, request.zoom,
                  request.rotationRad, result.projection, request.context, true,
                  false, &result.raster, &result.navigationTerrain,
                  &result.buildingCoverage);
              if (completed && result.mapFound && request.context.bakeGuidanceRoute &&
                  result.buildingCoverage && !shouldCancelMapRenderWork()) {
                const RouteSnapshot route = routeOverlay.snapshot();
                if (route.revision == request.version.routeRevision) {
                  result.bakedRoute = RouteOverlay::bakeSnapshot(
                      route, target, result.projection, request.context.style.routeLineWidth,
                      request.context.presentedWorld, {result.buildingCoverage->view()});
                }
              }
              result.drawMs = millis() - drawStartMs;
              if (completed) {
                if (result.mapFound) {
                  logMapMemorySnapshot("canvas-draw");
                } else {
                  logMapMemorySnapshot("canvas-no-map");
                  logMapMemorySnapshot("canvas-draw-empty");
                }
              }
            }
          }
        } else {
          ESP_LOGE(TAG, "Map render back buffer invariant failed required=%u capacity=%u",
                   (unsigned)requiredBytes, (unsigned)bufMapTempSize);
        }
      }
      catch (const std::bad_alloc &) {
        preparedScene.invalidate();
        completed = false; // Existing failed-job path retains the visible front.
        blockRetrySinceMs_.store(millis(), std::memory_order_relaxed);
        uint8_t failures =
            blockMemoryPressureFailures_.load(std::memory_order_relaxed);
        if (failures < 255U) ++failures;
        blockMemoryPressureFailures_.store(failures, std::memory_order_release);
        blockMemoryPressure_.store(true, std::memory_order_release);
        ESP_LOGE(TAG, "MAP_RESOURCE_REJECTED: preserving prior frame");
      }
      result.durationMs = millis() - startMs;
#if FIRMWARE_DIAGNOSTICS
      if (completed && request.recoveryRasterInset != 0)
        Serial.printf("CAMRECOVERY window=%lu frame=%lu full=%ux%u crop=%ux%u drawMs=%lu "
                      "buildings=%lu maskBytes=%u\n",
                      (unsigned long)request.version.diagnosticsWindowId,
                      (unsigned long)request.version.sequence,
                      (unsigned)request.renderWidth, (unsigned)request.renderHeight,
                      (unsigned)result.renderWidth, (unsigned)result.renderHeight,
                      (unsigned long)result.drawMs,
                      (unsigned long)result.raster.extrudedBuildings,
                      result.buildingCoverage ? (unsigned)result.buildingCoverage->byteSize() : 0U);
#endif
#if DEVICE_REMOTE_DEBUG
      if (startMs < 30000U || request.detail != RenderDetail::Full)
        Serial.printf("COLDWORK end frame=%lu stage=%u t=%lu blockMs=%lu drawMs=%lu ok=%u\n",
                      (unsigned long)request.version.sequence, (unsigned)request.detail,
                      (unsigned long)millis(), (unsigned long)result.blocksMs,
                      (unsigned long)result.drawMs, completed ? 1U : 0U);
#endif
      result.psramFree = heap_caps_get_free_size(MALLOC_CAP_SPIRAM);
      result.psramLargest =
          heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM);
#if FIRMWARE_DIAGNOSTICS
      if (completed) {
        renderer_diagnostics::RenderSample diagnosticsSample;
        diagnosticsSample.totalMs = result.durationMs;
        diagnosticsSample.blockLoadMs = result.blocksMs;
        diagnosticsSample.drawMs = result.drawMs;
        diagnosticsSample.buildingProjectionMs =
            result.raster.buildingProjectionMs;
        diagnosticsSample.buildingDrawMs = result.raster.buildingDrawMs;
        diagnosticsSample.poiGatherMs = result.raster.poiGatherMs;
        diagnosticsSample.poiLayoutMs = result.raster.poiLayoutMs;
        diagnosticsSample.poiDrawMs = result.raster.poiDrawMs;
        diagnosticsSample.drawStages = result.raster.drawStages;
        diagnosticsSample.buildings = {
            result.raster.candidateBuildings,
            result.raster.selectedBuildings,
            result.raster.extrudedBuildings,
            result.raster.flatBuildings,
            result.raster.deferredBuildings,
            result.raster.oversizedBuildings,
            result.raster.renderedBuildings,
            result.raster.extrudedP90DistancePx,
            result.raster.extrudedFarthestDistancePx,
            result.raster.buildingLimiterFlags,
            result.raster.allocationFallback,
        };
        diagnosticsSample.pois = {
            result.raster.candidatePois,
            result.raster.acceptedPois,
            result.raster.collisionRejectedPois,
            result.raster.offscreenPois,
            result.raster.capacityDeferredPois,
            result.raster.decodedPoiRecords,
            result.raster.decodedPoiBytes,
            result.raster.acceptedPoiCategories,
        };
        const bool recorded = renderer_diagnostics::noteRenderForWindow(
            request.context.rendererDiagnosticsWindowId,
            request.context.tuning.profile, diagnosticsSample);
#if defined(DEVICE_REMOTE_DEBUG) && DEVICE_REMOTE_DEBUG
        if (recorded) {
          Serial.printf("CAMWORK window=%lu frame=%lu queueMs=%lu blockMs=%lu "
                        "drawMs=%lu workMs=%lu turn=%u\n",
                        (unsigned long)request.context.rendererDiagnosticsWindowId,
                        (unsigned long)request.version.sequence,
                        (unsigned long)(startMs - request.requestedAtMs),
                        (unsigned long)result.blocksMs, (unsigned long)result.drawMs,
                        (unsigned long)result.durationMs, request.cameraTurn ? 1U : 0U);
        }
        const auto &surfaces = diagnosticsSample.drawStages.buildingSurfaces;
        if (recorded && surfaces.measured) {
          Serial.printf("MAPBENCH: building-surfaces window=%lu frame=%lu "
                        "projectionUs=%lu polygonFillUs=%lu windowDrawUs=%lu\n",
                        (unsigned long)request.context.rendererDiagnosticsWindowId,
                        (unsigned long)request.version.sequence,
                        (unsigned long)surfaces.projectionUs,
                        (unsigned long)surfaces.polygonFillUs,
                        (unsigned long)surfaces.windowDrawUs);
        }
        const auto &stages = diagnosticsSample.drawStages;
        if (recorded && stages.measured) {
          Serial.printf("MAPBENCH: stages window=%lu frame=%lu groundMs=%lu "
                        "roadsMs=%lu canopySetupMs=%lu buildingsAndCanopiesMs=%lu "
                        "annotationsMs=%lu buildings=%lu psramFree=%lu psramLargest=%lu\n",
                        (unsigned long)request.context.rendererDiagnosticsWindowId,
                        (unsigned long)request.version.sequence,
                        (unsigned long)stages.groundMs, (unsigned long)stages.roadsMs,
                        (unsigned long)stages.canopySetupMs,
                        (unsigned long)stages.buildingsAndCanopiesMs,
                        (unsigned long)stages.annotationsMs,
                        (unsigned long)result.raster.extrudedBuildings,
                        (unsigned long)result.psramFree, (unsigned long)result.psramLargest);
        }
        const auto &roads = stages.roadTiming;
        if (recorded && roads.measured) {
          Serial.printf("MAPBENCH: roads window=%lu frame=%lu "
                        "casingProjectionUs=%lu casingRasterizationUs=%lu "
                        "fillProjectionUs=%lu fillRasterizationUs=%lu "
                        "residentBlocks=%lu activeBlocks=%lu reusedFillStrokes=%lu "
                        "fillWorkspaceBytes=%lu\n",
                        (unsigned long)request.context.rendererDiagnosticsWindowId,
                        (unsigned long)request.version.sequence,
                        (unsigned long)roads.casing.projectionUs,
                        (unsigned long)roads.casing.rasterizationUs,
                        (unsigned long)roads.fill.projectionUs,
                        (unsigned long)roads.fill.rasterizationUs,
                        (unsigned long)roads.residentBlocks,
                        (unsigned long)roads.activeBlocks,
                        (unsigned long)roads.reusedFillStrokes,
                        (unsigned long)roads.fillWorkspaceBytes);
        }
#else
        (void)recorded;
#endif
      }
#endif

      if (renderStateMutex != nullptr &&
          xSemaphoreTake(renderStateMutex, portMAX_DELAY) == pdTRUE) {
        renderJobs.noteSlices(
            gMapRenderSliceCount.load(std::memory_order_relaxed),
            gMapRenderLongestSliceUs.load(std::memory_order_relaxed),
            MAP_RENDER_DECLARED_SLICE_US);
#if FIRMWARE_DIAGNOSTICS
        const bool activeJobStillTracked =
            renderJobs.state() == map_render_job::State::Rendering &&
            renderJobs.active() == request.version;
#endif
        const map_render_job::StopReason stopReason = renderJobs.checkpoint(
            renderWorkerShutdown.load(std::memory_order_acquire));
        const bool latest = stopReason == map_render_job::StopReason::None &&
            request.cancellationGeneration ==
                gMapRenderCancellationGeneration.load(std::memory_order_acquire) &&
            (!isExitPreviewPair(request.detail) ||
             request.version.routeRevision == routeOverlay.revision());
        if (completed && latest && renderJobs.completeActive()) {
#if FIRMWARE_DIAGNOSTICS
          renderer_diagnostics::noteJobForWindow(
              request.version.diagnosticsWindowId,
              renderer_diagnostics::JobEvent::Completed);
#endif
          MAPIO_LOG(
              "MAPIO: render-ready seq=%lu durationMs=%lu blocksMs=%lu "
              "drawMs=%lu mapFound=%u selected=%lu extruded=%lu flat=%lu "
              "deferred=%lu allocationFallback=%u psramFree=%lu "
              "psramLargest=%lu\n",
              (unsigned long)result.version.sequence,
              (unsigned long)result.durationMs,
              (unsigned long)result.blocksMs,
              (unsigned long)result.drawMs, result.mapFound ? 1U : 0U,
              (unsigned long)result.raster.selectedBuildings,
              (unsigned long)result.raster.extrudedBuildings,
              (unsigned long)result.raster.flatBuildings,
              (unsigned long)result.raster.deferredBuildings,
              result.raster.allocationFallback ? 1U : 0U,
              (unsigned long)result.psramFree,
              (unsigned long)result.psramLargest);
          result.readyAtMs = millis();
          if ((result.detail == RenderDetail::TryStreetPreview ||
               result.detail == RenderDetail::TryTurnPreview) &&
              latestRenderRequestValid &&
              latestRenderRequest.version.sequence > request.version.sequence &&
              !map_camera::streetPreviewServes(
                  result.projection, latestRenderRequest.center, latestRenderRequest.rotationRad,
                  latestRenderRequest.cameraTurn.has_value(), isExitPreviewPair(latestRenderRequest.detail))) {
            // Keep the already submitted newest version. Publish the usable
            // preview below while the worker prepares that camera in full.
            // A rider who has turned further still needs its streets first.
            if (latestRenderRequest.detail == RenderDetail::TryStreetPreview ||
                (latestRenderRequest.detail == RenderDetail::TryTurnPreview &&
                 !map_camera::facesAnotherStreet(result.rotationRad,
                                                 latestRenderRequest.rotationRad)))
              latestRenderRequest.detail = RenderDetail::UpgradeStreetPreview;
          } else if (isStreetsOnly(result.detail)) {
            RenderRequest upgrade = request;
            upgrade.detail = result.detail == RenderDetail::TryExitPreview
                ? RenderDetail::UpgradeExitPreview : RenderDetail::UpgradeStreetPreview;
            upgrade.version = renderJobs.submit(upgrade.version);
            latestRenderRequest = upgrade;
            latestRenderRequestValid = true;
            gMapRenderLatestSequence.store(upgrade.version.sequence, std::memory_order_release);
#if FIRMWARE_DIAGNOSTICS
            renderer_diagnostics::noteJobForWindow(upgrade.version.diagnosticsWindowId,
                                                   renderer_diagnostics::JobEvent::Requested);
#endif
          }
          readyRenderResult = std::move(result);
          readyRenderResultValid = true;
        } else {
#if FIRMWARE_DIAGNOSTICS
          // Screen teardown may already have invalidated and accounted for
          // this active job while the worker was outside the mutex. Do not
          // count the same cancellation again when it reaches this boundary.
          if (activeJobStillTracked) {
            renderer_diagnostics::noteJobForWindow(
                request.version.diagnosticsWindowId,
                renderer_diagnostics::JobEvent::Cancelled);
          }
#endif
          renderJobs.cancelActive();
#if FIRMWARE_DIAGNOSTICS
          if (stopReason != map_render_job::StopReason::None)
            renderer_diagnostics::noteInterruptedForWindow(
                request.version.diagnosticsWindowId);
#endif
          // Supersession and shutdown are normal scheduling events. Only an
          // actual render/invariant failure asks the UI to retry the last good
          // frame and records recovery diagnostics.
          if (!completed && latest) {
            renderFailurePending = true;
          }
          MAPIO_LOG(
              "MAPIO: render-cancel seq=%lu completed=%u reason=%u "
              "elapsedMs=%lu\n",
              (unsigned long)request.version.sequence,
              completed ? 1U : 0U, static_cast<unsigned>(stopReason),
              (unsigned long)(millis() - startMs));
        }
        xSemaphoreGive(renderStateMutex);
      }

      if (renderWorkerShutdown.load(std::memory_order_acquire))
        break;
      runtime_watchdog_diagnostics::notePhase(
          runtime_watchdog_diagnostics::Role::MapRender,
          runtime_watchdog_diagnostics::Phase::Waiting,
          request.version.sequence);
      sampleStack(false);
      taskYIELD();
      if (processPendingStorageControl() || processPendingVectorMapActivation())
        break;
#if MAP_POIS_RUNTIME_ENABLED
      (void)processPendingNearbySearch();
      nearbySliceRan = true;
#endif
    }
#if MAP_POIS_RUNTIME_ENABLED
    if (!nearbySliceRan)
      (void)processPendingNearbySearch();
#endif
  }

  if (renderStateMutex != nullptr &&
      xSemaphoreTake(renderStateMutex, portMAX_DELAY) == pdTRUE) {
#if FIRMWARE_DIAGNOSTICS
    if (renderJobs.state() == map_render_job::State::Rendering) {
      renderer_diagnostics::noteJobForWindow(
          renderJobs.active().diagnosticsWindowId,
          renderer_diagnostics::JobEvent::Cancelled);
    }
#endif
    renderJobs.cancelActive();
    discardReadyRenderResult();
    latestRenderRequestValid = false;
    pendingNearbySearchValid = false;
    readyNearbySearchValid = false;
    xSemaphoreGive(renderStateMutex);
  }
#if MAP_POIS_RUNTIME_ENABLED
  {
    power_management::ScopedLock powerLock(power_management::LockDomain::Storage);
    activeNearbyCursor.reset();
    activeNearbyRequest = {};
  }
#endif
  sampleStack(true);
  gMapRenderWorkerTaskHandle = nullptr;
  gMapRenderControlOperation.store(false, std::memory_order_release);
  MAPIO_LOG("MAPIO: render-worker stopped\n");
}

void Maps::discardReadyRenderResult() {
  readyRenderResultValid = false;
  readyRenderResult.buildingCoverage.reset();
  readyRenderResult.bakedRoute.reset();
}

bool Maps::publishReadyFrame(uint32_t nowMs) {
  if (renderStateMutex == nullptr || canvasMap == nullptr ||
      canvasMapTemp == nullptr)
    return false;

  RenderResult result;
  map_render_job::Version publishedVersion;
  if (xSemaphoreTake(renderStateMutex, 0) != pdTRUE)
    return false;
  if (!readyRenderResultValid ||
      renderJobs.state() != map_render_job::State::Ready) {
    xSemaphoreGive(renderStateMutex);
    return false;
  }
  if (!renderResultStillCurrent(readyRenderResult)) {
#if FIRMWARE_DIAGNOSTICS
    renderer_diagnostics::noteJobForWindow(
        readyRenderResult.version.diagnosticsWindowId,
        renderer_diagnostics::JobEvent::Stale);
#endif
    renderJobs.rejectReadyAsStale();
    discardReadyRenderResult();
    const TaskHandle_t worker = renderWorkerTaskHandle;
    xSemaphoreGive(renderStateMutex);
    if (worker != nullptr)
      xTaskNotifyGive(worker);
    MAPIO_LOG("MAPIO: render-stale rejected before publication\n");
    return false;
  }
  [[maybe_unused]] bool turnRouteRefreshed = false;
  std::optional<double> confirmedTurnHeading;
  if (readyRenderResult.cameraTurn) {
    const auto &turn = *readyRenderResult.cameraTurn;
    [[maybe_unused]] const auto expectedArrivalMs = turn.expectedArrivalAfterRequestMs;
    const double latitude = gps.gpsData.latitude;
    const double scale = std::max(
        0.2, std::cos(latitude * map_presentation::kPi / 180.0));
    const map_transform::WorldPoint offset{
        (lon2x(gps.gpsData.longitude) - turn.corner.x) * scale,
        (lat2y(latitude) - turn.corner.y) * scale};
    const uint32_t fixAge = hasPresentedPose
        ? presentedPose.observationAgeMs : UINT32_MAX;
    const uint16_t measuredCourse = gps.gpsData.heading;
    const bool measuredHeading = gps.gpsData.headingValid && measuredCourse < 360 &&
        headingResolver.source() == map_presentation::HeadingResolver::Source::Measured;
    const auto readyAge = static_cast<int32_t>(nowMs - readyRenderResult.readyAtMs);
    const uint32_t requestAge = nowMs - readyRenderResult.requestedAtMs;
    const auto route = routeOverlay.snapshot();
    turnRouteRefreshed = route.revision != readyRenderResult.version.routeRevision;
    const bool sameExit = cameraTurnMatchesRoute(
        turn, readyRenderResult.version.routeRevision, route);
    const bool usable = readyRenderResult.mapFound && !readyRenderResult.raster.allocationFallback;
    auto *turnWait = hasPresentedPose ? &readyRenderResult.turnFrameWait : nullptr;
    [[maybe_unused]] const bool checkingNextFix = turnWait && turnWait->expiryApproachFixMs;
    const auto decision = usable ? map_camera::turnPublication(
        turn, offset, measuredHeading, measuredCourse, gps.gpsData.speed / 3.6,
        fixAge, sameExit, readyAge, requestAge, turnWait,
        presentedPose.sourceTimestampMs, lastStoppedCameraFixMs_)
        : map_camera::TurnPublication::UnusableRaster;
    if (decision == map_camera::TurnPublication::Wait) {
#if FIRMWARE_DIAGNOSTICS
      if (turnWait && turnWait->expiryApproachFixMs && !checkingNextFix)
        Serial.printf("CAMQUEUE window=%lu t=%lu reason=awaiting-next-turn-fix\n",
                      (unsigned long)readyRenderResult.version.diagnosticsWindowId,
                      (unsigned long)nowMs);
#endif
      xSemaphoreGive(renderStateMutex);
      return false;
    }
    if (decision != map_camera::TurnPublication::Publish) {
      const auto version = readyRenderResult.version;
      if (decision == map_camera::TurnPublication::Expired && turnWait &&
          turnWait->retainedAtStop && gps.gpsData.speed / 3.6 >= 1.0)
        expiredTurnRetry_.remember(turn);
      const auto recoveryHeading = decision == map_camera::TurnPublication::UnconfirmedExit && turnWait
          ? turnWait->recoveryHeading : std::nullopt;
      [[maybe_unused]] const bool droppedRecoveryQueue = recoveryHeading &&
          latestRenderRequestValid && latestRenderRequest.version.sequence > version.sequence;
#if FIRMWARE_DIAGNOSTICS
      renderer_diagnostics::noteJobForWindow(version.diagnosticsWindowId,
                                             renderer_diagnostics::JobEvent::Stale);
#endif
      renderJobs.rejectReadyAsStale();
      discardReadyRenderResult();
      if (recoveryHeading) {
        // No ordinary request queued before corroboration may take the worker.
        latestRenderRequestValid = false;
        posePresenter.settleHeading(*recoveryHeading);
        exitRecoveryPending_ = true;
        lastExitRecoveryAttemptMs_ = nowMs - map_camera::kRefreshIntervalMs;
      } else if (latestRenderRequestValid && latestRenderRequest.cameraTurn) {
        const bool hasReplacement = decision == map_camera::TurnPublication::RouteChanged &&
            latestRenderRequest.version.sequence > version.sequence &&
            cameraTurnMatchesRoute(*latestRenderRequest.cameraTurn,
                latestRenderRequest.version.routeRevision, route);
        if (!hasReplacement)
          latestRenderRequestValid = false;
      }
      isPosMoved = true;
      redrawMap = true;
      const TaskHandle_t worker = renderWorkerTaskHandle;
      xSemaphoreGive(renderStateMutex);
      if (worker != nullptr)
        xTaskNotifyGive(worker);
#if FIRMWARE_DIAGNOSTICS
      Serial.printf("CAMTURN window=%lu frame=%lu t=%lu readyAge=%ld "
                    "decision=discard reason=%s routeRefreshed=%u requestAge=%lu arrivalMs=%lu "
                    "recoveryBearingTenths=%d droppedRecoveryQueue=%u\n",
                    (unsigned long)version.diagnosticsWindowId,
                    (unsigned long)version.sequence, (unsigned long)nowMs, (long)readyAge,
                    map_camera::turnDiscardReason(decision), turnRouteRefreshed ? 1U : 0U,
                    (unsigned long)requestAge,
                    (unsigned long)expectedArrivalMs,
                    recoveryHeading ? static_cast<int>(std::lround(*recoveryHeading * 10.0)) : -1,
                    droppedRecoveryQueue ? 1U : 0U);
#endif
      return false;
    }
    confirmedTurnHeading = measuredCourse;
  }
  if (readyRenderResult.followPosition && hasPresentedPose) {
    const map_transform::WorldPoint current{presentedPose.position.x,
                                             presentedPose.position.y};
    const auto projected = readyRenderResult.projection.projectWorld(current);
    double desiredRotation = readyRenderResult.rotationRad;
    if (rotationMode == ROT_COURSE_UP && presentedPose.headingValid) {
      if (cameraHeadingValid_) {
        desiredRotation =
            -cameraHeadingDegrees_ * 3.14159265358979323846 / 180.0;
      } else {
        desiredRotation = -presentedPose.headingDegrees *
                          3.14159265358979323846 / 180.0;
      }
    } else if (rotationMode == ROT_NORTH_UP) {
      desiredRotation = 0.0;
    }
    const double rotationDelta = map_presentation::signedHeadingDelta(
        readyRenderResult.rotationRad * 180.0 / 3.14159265358979323846,
        desiredRotation * 180.0 / 3.14159265358979323846) *
        3.14159265358979323846 / 180.0;
    const bool covered = readyFrameCovered(readyRenderResult, projected.valid,
                                           projected.x, projected.y,
                                           rotationDelta);
    if (!covered) {
#if FIRMWARE_DIAGNOSTICS
      renderer_diagnostics::noteJobForWindow(
          readyRenderResult.version.diagnosticsWindowId,
          renderer_diagnostics::JobEvent::Stale);
      renderer_diagnostics::noteCoverageRejectedForWindow(
          readyRenderResult.version.diagnosticsWindowId);
#endif
      renderJobs.rejectReadyAsStale();
      discardReadyRenderResult();
      isPosMoved = true;
      redrawMap = true;
      const TaskHandle_t worker = renderWorkerTaskHandle;
      xSemaphoreGive(renderStateMutex);
      if (worker != nullptr)
        xTaskNotifyGive(worker);
      MAPIO_LOG("MAPIO: render-coverage rejected before publication\n");
      return false;
    }
  }
  if (viewPresenter.engaged() && viewPresenterEligible() &&
      !readyRenderResult.projection.isBirdsEye() &&
      viewPresenter.evaluate(viewRaster(readyRenderResult),
                             requestedViewCamera()) ==
          map_view_presenter::Verdict::Defer) {
    // A gesture's view is being held. This job is current but was rendered
    // for another camera and cannot continue that view without uncovering
    // the panel, so the worker moves on to the camera that was asked for.
#if FIRMWARE_DIAGNOSTICS
    renderer_diagnostics::noteJobForWindow(
        readyRenderResult.version.diagnosticsWindowId,
        renderer_diagnostics::JobEvent::Stale);
#endif
    renderJobs.rejectReadyAsStale();
    readyRenderResultValid = false;
    isPosMoved = true;
    redrawMap = true;
    const TaskHandle_t worker = renderWorkerTaskHandle;
    xSemaphoreGive(renderStateMutex);
    if (worker != nullptr)
      xTaskNotifyGive(worker);
    MAPIO_LOG("MAPIO: render-view deferred before publication\n");
    return false;
  }
  const size_t requiredFrameBytes =
      static_cast<size_t>(readyRenderResult.renderStridePixels) *
      readyRenderResult.renderHeight * sizeof(uint16_t);
  if (readyRenderResult.renderWidth == 0 ||
      readyRenderResult.renderHeight == 0 ||
      readyRenderResult.renderStridePixels < readyRenderResult.renderWidth ||
      bufMapScreen == nullptr || bufMapTemp == nullptr ||
      requiredFrameBytes > bufMapScreenSize ||
      requiredFrameBytes > bufMapTempSize) {
#if FIRMWARE_DIAGNOSTICS
    renderer_diagnostics::noteJobForWindow(
        readyRenderResult.version.diagnosticsWindowId,
        renderer_diagnostics::JobEvent::InvariantFailed);
#endif
    renderJobs.rejectReadyAsInvariant();
    discardReadyRenderResult();
    renderFailurePending = true;
    const TaskHandle_t worker = renderWorkerTaskHandle;
    ESP_LOGE(TAG,
             "Map render publication invariant failed required=%u front=%u "
             "back=%u dimensions=%ux%u stride=%u",
             (unsigned)requiredFrameBytes, (unsigned)bufMapScreenSize,
             (unsigned)bufMapTempSize,
             (unsigned)readyRenderResult.renderWidth,
             (unsigned)readyRenderResult.renderHeight,
             (unsigned)readyRenderResult.renderStridePixels);
    xSemaphoreGive(renderStateMutex);
    if (worker != nullptr)
      xTaskNotifyGive(worker);
    return false;
  }
  if (!renderJobs.takeReady(publishedVersion) ||
      publishedVersion != readyRenderResult.version) {
    discardReadyRenderResult();
    xSemaphoreGive(renderStateMutex);
    return false;
  }
#if FIRMWARE_DIAGNOSTICS
  renderer_diagnostics::noteJobForWindow(
      publishedVersion.diagnosticsWindowId,
      renderer_diagnostics::JobEvent::Published);
#endif
  result = std::move(readyRenderResult);
  discardReadyRenderResult();
  if (!isStreetsOnly(result.detail))
    turnedAwayStop_.completeMapShown();
  [[maybe_unused]] bool turnDroppedQueued = false;
  if (confirmedTurnHeading) {
    // While Ready, the worker cannot take the queued request. Retire any
    // pre-confirmation request before releasing the buffer and worker.
    turnDroppedQueued = latestRenderRequestValid &&
        latestRenderRequest.version.sequence > publishedVersion.sequence;
    latestRenderRequestValid = false;
    // A request queued after the GPS fix can still carry the old heading
    // during convergence. Start subsequent requests from the confirmed fix.
    posePresenter.settleHeading(*confirmedTurnHeading);
  }
  std::swap(bufMapScreen, bufMapTemp);
  std::swap(bufMapScreenSize, bufMapTempSize);
  if (isMapGuidanceScreenActive() && movesMapWithRider() &&
      result.mapFound && result.followPosition &&
      !result.cameraTurn && (result.detail == RenderDetail::Full ||
                            result.detail == RenderDetail::UpgradeStreetPreview)) {
    rigidFollowReference_ = RigidFollowReference{
        result.version, result.projectionSignature, result.drawMs,
        result.center, result.rotationRad};
  } else {
    rigidFollowReference_.reset();
  }
  const map_render_job::Diagnostics jobDiagnostics = renderJobs.diagnostics();
  xSemaphoreGive(renderStateMutex);

  const uint32_t swapStartedUs = micros();
  beginForwardHandoff(result, nowMs);
  lv_canvas_set_buffer(canvasMap, bufMapScreen, result.renderWidth,
                       result.renderHeight, LV_COLOR_FORMAT_RGB565);
  lv_canvas_set_buffer(canvasMapTemp, bufMapTemp, result.renderWidth,
                       result.renderHeight, LV_COLOR_FORMAT_RGB565);
  lv_obj_add_flag(canvasMapTemp, LV_OBJ_FLAG_HIDDEN);
  // Keep text out of the movable raster. The UI overlay draws the current
  // language above the live route even when no new frame is published.
  if (!result.mapFound)
    lv_canvas_fill_bg(canvasMap, lv_color_hex(map_availability::kBackground),
                      LV_OPA_COVER);
  lv_img_set_angle(canvasMap, 0);
  lv_image_set_scale(canvasMap, LV_SCALE_NONE);
  lv_obj_clear_flag(canvasMap, LV_OBJ_FLAG_HIDDEN);
  visibleRenderResult = result;
#if DEVICE_REMOTE_DEBUG
  if (result.bakedRoute) {
    Serial.printf("FOLLOWBAKE frame=%lu t=%lu drawMs=%lu ink=%u gutter=%u buildings=%u bearingTenths=%d\n",
                  (unsigned long)result.version.sequence, (unsigned long)nowMs,
                  (unsigned long)result.drawMs, (unsigned)result.bakedRoute->underlay.size(),
                  (unsigned)result.overscanPixels, (unsigned)result.raster.extrudedBuildings,
                  int(std::lround(result.rotationRad * 1800 / map_presentation::kPi)));
  }
#endif
#if FIRMWARE_DIAGNOSTICS
  if (result.cameraTurn) {
    Serial.printf("CAMTURN window=%lu frame=%lu t=%lu readyAge=%ld "
                  "decision=publish routeRefreshed=%u droppedQueued=%u requestAge=%lu arrivalMs=%lu heldAtStop=%u exitFixes=%u\n",
                  (unsigned long)result.version.diagnosticsWindowId,
                  (unsigned long)result.version.sequence, (unsigned long)nowMs,
                  (long)static_cast<int32_t>(nowMs - result.readyAtMs),
                  turnRouteRefreshed ? 1U : 0U, turnDroppedQueued ? 1U : 0U,
                  (unsigned long)(nowMs - result.requestedAtMs),
                  (unsigned long)result.cameraTurn->expectedArrivalAfterRequestMs,
                  result.turnFrameWait.retainedAtStop ? 1U : 0U,
                  result.turnFrameWait.exitFix.has_value() ? 2U : 1U);
  }
#endif
  result.buildingCoverage.reset();
  renderer_diagnostics::noteVisibleRouteMaskBytes(
      visibleRenderResult.buildingCoverage
          ? visibleRenderResult.buildingCoverage->byteSize() : 0);
  cameraLag.reflected(result.requestedAtMs);
  recoveryPending_ = false;
  visibleFrameAcceptedAtMs_ = nowMs;
  framePublication_ = {
      result.version.sequence,
      result.capturedFixSequence,
      result.capturedFixAtMs,
      result.capturedSpeedKmh,
      result.capturedHeadingDegrees,
      result.capturedHeadingValid,
  };
  if (!isStreetsOnly(result.detail))
    lastCompletedRenderDurationMs = std::max<uint32_t>(250U, result.durationMs);
  visibleProjection = result.projection;
  hasVisibleProjection = true;
  viewPort = result.viewport;
  publishedMapFound = result.mapFound;
  blockMemoryPressureFailures_.store(0, std::memory_order_release);
  blockMemoryPressure_.store(false, std::memory_order_release);
  publishedMapFrame = true;
  framePublicationPending = true;
  const auto availabilityCode = result.mapFound ? map_probe_diagnostics::Code::Ok
                                                 : result.unavailableCode;
  if (!mapAvailabilityKnown || mapAvailabilityAvailable != result.mapFound ||
      mapAvailabilityTransition.code != availabilityCode) {
    mapAvailabilityKnown = true;
    mapAvailabilityAvailable = result.mapFound;
    mapAvailabilityTransition =
        {result.mapFound, result.durationMs, result.blocksMs, availabilityCode};
    mapAvailabilityTransitionPending = true;
  }

  totalBounds.lat_min = mercatorY2lat(result.viewport.bbox.min.y);
  totalBounds.lat_max = mercatorY2lat(result.viewport.bbox.max.y);
  totalBounds.lon_min = mercatorX2lon(result.viewport.bbox.min.x);
  totalBounds.lon_max = mercatorX2lon(result.viewport.bbox.max.x);
  if (isCoordInBounds(destLat, destLon, totalBounds)) {
    coords2map(destLat, destLon, totalBounds, &wptPosX, &wptPosY);
  } else {
    wptPosX = static_cast<uint16_t>(-1);
    wptPosY = static_cast<uint16_t>(-1);
  }

  finishDragSettlement();
  finishPinchSettlement();
  updatePresentedPose(nowMs);
  // The raster swap and the placement that keeps the picture where it was
  // belong to this one UI update: the presenter rebases on the camera this
  // frame was really rendered with before anything is drawn from it.
  if (map_profile_protocol::STABLE_CAMERA_ENABLED && isMainScreen &&
      isMapScreenActive() && mapTile != nullptr &&
      !result.projection.isBirdsEye()) {
    syncViewPanel();
    viewPresenter.accept(viewRaster(result), requestedViewCamera(), nowMs);
  } else {
    viewPresenter.reset();
  }
  if (viewPresenter.engaged() || viewPresentationApplied_)
    applyViewPresentation();
  if (!viewPresenter.engaged())
    updatePresentedFrameTransform();
  renderLiveForeground();
  lv_obj_invalidate(canvasMap);
  const uint32_t swapDurationUs = micros() - swapStartedUs;
  MAPIO_LOG(
      "MAPIO: render-publish seq=%lu durationMs=%lu uiSwapUs=%lu "
      "mapFound=%u allocationFallback=%u cancelled=%lu stale=%lu "
      "invariant=%lu units=%lu longestUnitUs=%lu detail=%u "
      "rotation=%.3f t=%lu\n",
      (unsigned long)result.version.sequence,
      (unsigned long)result.durationMs, (unsigned long)swapDurationUs,
      result.mapFound ? 1U : 0U,
      result.raster.allocationFallback ? 1U : 0U,
      (unsigned long)jobDiagnostics.cancelled,
      (unsigned long)jobDiagnostics.stalePublications,
      (unsigned long)jobDiagnostics.invariantFailures,
      (unsigned long)jobDiagnostics.boundedSlices,
      (unsigned long)jobDiagnostics.longestSliceUs,
      static_cast<unsigned>(result.detail), result.rotationRad,
      (unsigned long)nowMs);

  if (renderWorkerTaskHandle != nullptr)
    xTaskNotifyGive(renderWorkerTaskHandle);
  return true;
}

void Maps::beginForwardHandoff(const RenderResult &next, uint32_t nowMs) {
  forwardHandoff_ = {};
  const auto &old = visibleRenderResult;
  if (!movesMapWithRider() ||
      !isMapGuidanceScreenActive() || rotationMode != ROT_COURSE_UP ||
      !hasVisibleProjection || !hasPresentedPose || !presentedPose.headingValid ||
      presentedPose.predictionExhausted || !publishedMapFound || !next.mapFound ||
      !old.followPosition || !next.followPosition || old.navigationTerrain ||
      next.navigationTerrain || !old.projection.isBirdsEye() ||
      !next.projection.isBirdsEye() || old.projection.isHorizontal() ||
      next.projection.isHorizontal() || old.cameraTurn || next.cameraTurn ||
      isExitPreviewPair(old.detail) || isExitPreviewPair(next.detail) ||
      isStreetsOnly(old.detail) || isStreetsOnly(next.detail) ||
      old.projectionSignature != next.projectionSignature ||
      !map_render_job::Version::sameFrame(old.version, next.version) ||
      map_camera::predictionFreshness(gps.gpsData.speed / 3.6,
                                      presentedPose.observationAgeMs) == 0.0)
    return;
  const double degrees = 180.0 / map_presentation::kPi;
  // A parallel projection at the same bearing is already registered by the
  // rider translation. Leave the perspective correction for changes of angle.
  if (old.projection.isParallel() && next.projection.isParallel() &&
      old.rotationRad == next.rotationRad)
    return;
  if (std::abs(map_presentation::signedHeadingDelta(
          old.rotationRad * degrees, next.rotationRad * degrees)) > 1.0 ||
      std::abs(map_presentation::signedHeadingDelta(
          -next.rotationRad * degrees, presentedPose.headingDegrees)) > 12.0 ||
      old.projection.groundForWorld(next.center).forward <= 0.0)
    return;

  const auto rider = next.projection.projectWorld(
      {presentedPose.position.x, presentedPose.position.y});
  if (!rider.valid)
    return;
  const int nominalY = map_transform::quantizePixel(next.projection.anchorY()) -
                       map_transform::quantizePixel(rider.y);
  const int requested = map_camera::forwardHandoffOffset(
      old.projection, next.projection, old.overscanPixels, next.overscanPixels,
      stableViewportShift.y, nominalY);
  const auto covered = map_presentation::boundedViewportShift(
      next.renderWidth, next.renderHeight, next.viewportWidth, next.viewportHeight,
      {0.0, double(nominalY + requested)}, MAP_RENDER_SAFETY_PIXELS,
      MAP_RENDER_ROUND_VIEWPORT);
  const int offset = std::clamp(static_cast<int>(covered.y) - nominalY, 0, requested);
  forwardHandoff_ = {offset, nominalY};
#if DEVICE_REMOTE_DEBUG
  Serial.printf("FOLLOWOFFSET frame=%lu t=%lu y=%d\n",
                (unsigned long)next.version.sequence, (unsigned long)nowMs, offset);
#else
  (void)nowMs;
#endif
}

void Maps::updatePresentedFrameTransform() {
  stableViewportShift = {};
  shownForwardHandoffOffset_ = 0;
  if (!publishedMapFrame || canvasMap == nullptr || !hasVisibleProjection)
    return;
  if (map_profile_protocol::STABLE_CAMERA_ENABLED) {
    // Keep the accepted perspective and bearing between new 3D rasters. In
    // fixed-rider mode, translate the same overscanned pixels as the
    // rider moves. An uncovered position leaves the marker free to move.
    if (movesMapWithRider() && isMapGuidanceScreenActive() &&
        publishedMapFound && visibleRenderResult.followPosition &&
        hasPresentedPose) {
      const auto rider = projectVisibleRider(
          {presentedPose.position.x, presentedPose.position.y});
      if (rider.valid) {
        const int nominalX = map_transform::quantizePixel(visibleProjection.anchorX()) -
                             map_transform::quantizePixel(rider.x);
        const int nominalY = map_transform::quantizePixel(visibleProjection.anchorY()) -
                             map_transform::quantizePixel(rider.y);
        stableViewportShift = map_presentation::boundedViewportShift(
            visibleRenderResult.renderWidth, visibleRenderResult.renderHeight,
            visibleRenderResult.viewportWidth, visibleRenderResult.viewportHeight,
            {double(nominalX), double(nominalY)},
            MAP_RENDER_SAFETY_PIXELS, MAP_RENDER_ROUND_VIEWPORT);
        if (forwardHandoff_.offset != 0 &&
            rotationMode == ROT_COURSE_UP && routeOverlay.hasRoute()) {
          const int remaining =
              forwardHandoff_.remaining(static_cast<int>(stableViewportShift.y));
          const auto shifted = map_presentation::boundedViewportShift(
              visibleRenderResult.renderWidth, visibleRenderResult.renderHeight,
              visibleRenderResult.viewportWidth, visibleRenderResult.viewportHeight,
              {stableViewportShift.x, stableViewportShift.y + remaining},
              MAP_RENDER_SAFETY_PIXELS, MAP_RENDER_ROUND_VIEWPORT);
          shownForwardHandoffOffset_ =
              static_cast<int>(shifted.y - stableViewportShift.y);
          stableViewportShift = shifted;
        } else {
          forwardHandoff_ = {};
        }
      }
    } else {
      forwardHandoff_ = {};
    }
    const int32_t x = static_cast<int32_t>(stableViewportShift.x);
    const int32_t y = static_cast<int32_t>(stableViewportShift.y);
    if (lv_img_get_angle(canvasMap) != 0 ||
        lv_obj_get_style_align(canvasMap, LV_PART_MAIN) != LV_ALIGN_CENTER ||
        lv_obj_get_x_aligned(canvasMap) != x ||
        lv_obj_get_y_aligned(canvasMap) != y) {
      lv_img_set_angle(canvasMap, 0);
      lv_obj_align(canvasMap, LV_ALIGN_CENTER, x, y);
    }
    // Keep the last complete camera visible while its replacement renders.
    // It may be behind the live pose briefly, but replacing useful map context
    // with a loading state is worse during active navigation.
    lv_obj_clear_flag(canvasMap, LV_OBJ_FLAG_HIDDEN);
    return;
  }
  const map_transform::WorldPoint current =
      visibleRenderResult.followPosition && hasPresentedPose
          ? map_transform::WorldPoint{presentedPose.position.x,
                                      presentedPose.position.y}
          : visibleRenderResult.center;
  const auto projected = visibleProjection.projectWorld(current);
  if (!projected.valid)
    return;

  const int16_t pivotX = static_cast<int16_t>(
      map_transform::quantizePixel(projected.x));
  const int16_t pivotY = static_cast<int16_t>(
      map_transform::quantizePixel(projected.y));
  const uint16_t containerWidth = lv_obj_get_width(mapTile);
  const uint16_t containerHeight = lv_obj_get_height(mapTile);
  const int16_t viewportOriginX = gui_layout::centeredViewportOrigin(
      containerWidth, visibleRenderResult.viewportWidth);
  const int16_t viewportOriginY = gui_layout::centeredViewportOrigin(
      containerHeight, visibleRenderResult.viewportHeight);
  const int16_t screenAnchorX = static_cast<int16_t>(
      visibleRenderResult.projection.anchorX() -
      visibleRenderResult.overscanPixels);
  const int16_t screenAnchorY = static_cast<int16_t>(
      visibleRenderResult.projection.anchorY() -
      visibleRenderResult.overscanPixels);

  double desiredRotation = visibleRenderResult.rotationRad;
  if (rotationMode == ROT_COURSE_UP && hasPresentedPose &&
      presentedPose.headingValid) {
    desiredRotation =
        -presentedPose.headingDegrees * 3.14159265358979323846 / 180.0;
  } else if (rotationMode == ROT_NORTH_UP) {
    desiredRotation = 0.0;
  }
  const double rotationDelta = map_presentation::signedHeadingDelta(
      visibleRenderResult.rotationRad * 180.0 / 3.14159265358979323846,
      desiredRotation * 180.0 / 3.14159265358979323846) *
      3.14159265358979323846 / 180.0;
  // canvasMap remains LV_ALIGN_CENTER. Its style x/y are offsets from the
  // already-centered 658x658 overscan frame, not absolute parent coordinates.
  // Converting the desired parent-space pivot target into that aligned offset
  // prevents applying the 96 px overscan origin twice while the viewport-sized
  // route foreground and arrow use it once.
  const int32_t targetX = gui_layout::centerAlignedOffsetForPoint(
      containerWidth, visibleRenderResult.renderWidth, pivotX,
      viewportOriginX + screenAnchorX);
  const int32_t targetY = gui_layout::centerAlignedOffsetForPoint(
      containerHeight, visibleRenderResult.renderHeight, pivotY,
      viewportOriginY + screenAnchorY);
  const int16_t targetAngle = mapAngleTenths(rotationDelta);
  uint64_t presentationSignature = 1469598103934665603ULL;
  presentationSignature = fnvMix64(
      presentationSignature, visibleRenderResult.version.sequence);
  presentationSignature =
      fnvMix64(presentationSignature, doubleBits(projected.x));
  presentationSignature =
      fnvMix64(presentationSignature, doubleBits(projected.y));
  presentationSignature = fnvMix64(
      presentationSignature, static_cast<uint64_t>(containerWidth));
  presentationSignature = fnvMix64(
      presentationSignature, static_cast<uint64_t>(containerHeight));
  presentationSignature =
      fnvMix64(presentationSignature, doubleBits(rotationDelta));

  lv_point_t currentPivot{};
  lv_image_get_pivot(canvasMap, &currentPivot);
  const bool transformAlreadyApplied =
      currentPivot.x == pivotX && currentPivot.y == pivotY &&
      lv_obj_get_x_aligned(canvasMap) == targetX &&
      lv_obj_get_y_aligned(canvasMap) == targetY &&
      lv_img_get_angle(canvasMap) == targetAngle;
  if (presentationSignature == lastFramePresentationSignature &&
      transformAlreadyApplied) {
    return;
  }

  lv_image_set_pivot(canvasMap, pivotX, pivotY);
  lv_obj_set_pos(canvasMap, targetX, targetY);
  lv_img_set_angle(canvasMap, targetAngle);
  lv_obj_invalidate(canvasMap);

  const bool visibleCoversPose = map_presentation::frameCoversViewport(
      visibleRenderResult.renderWidth, visibleRenderResult.renderHeight,
      visibleRenderResult.viewportWidth, visibleRenderResult.viewportHeight,
      {projected.x, projected.y},
      {static_cast<double>(screenAnchorX),
       static_cast<double>(screenAnchorY)},
      rotationDelta, MAP_RENDER_SAFETY_PIXELS,
      MAP_RENDER_ROUND_VIEWPORT);

  RenderRequest latestRequestSnapshot;
  bool latestRequestSnapshotValid = false;
  if (renderStateMutex != nullptr &&
      xSemaphoreTake(renderStateMutex, 0) == pdTRUE) {
    latestRequestSnapshotValid = latestRenderRequestValid;
    if (latestRequestSnapshotValid)
      latestRequestSnapshot = latestRenderRequest;
    xSemaphoreGive(renderStateMutex);
  }

  bool latestCoversPose = false;
  if (latestRequestSnapshotValid &&
      renderRequestStillCurrent(latestRequestSnapshot)) {
    const auto latestProjection = makeRequestProjection(latestRequestSnapshot);
    const auto latestPoint = latestProjection.projectWorld(current);
    if (latestPoint.valid) {
      const double latestRotationDelta =
          map_presentation::signedHeadingDelta(
              latestRequestSnapshot.rotationRad * 180.0 /
                  3.14159265358979323846,
              desiredRotation * 180.0 / 3.14159265358979323846) *
          3.14159265358979323846 / 180.0;
      latestCoversPose = map_presentation::frameCoversViewport(
          latestRequestSnapshot.renderWidth,
          latestRequestSnapshot.renderHeight,
          latestRequestSnapshot.viewportWidth,
          latestRequestSnapshot.viewportHeight,
          {latestPoint.x, latestPoint.y},
          {latestProjection.anchorX() -
               latestRequestSnapshot.overscanPixels,
           latestProjection.anchorY() -
               latestRequestSnapshot.overscanPixels},
          latestRotationDelta, MAP_RENDER_SAFETY_PIXELS,
          MAP_RENDER_ROUND_VIEWPORT);
    }
  }
  if (!visibleCoversPose && !latestCoversPose) {
    isPosMoved = true;
    redrawMap = true;
  }
  lastFramePresentationSignature = presentationSignature;
}

#if MAP_POIS_RUNTIME_ENABLED
bool Maps::projectNearbyResult(
    const map_nearby_query::Result &place,
    map_nearby_layout::Input &output) const {
  output = {};
  if (!publishedMapFrame || !hasVisibleProjection || canvasMap == nullptr ||
      !map_nearby_query::valid(place.position) ||
      place.category < 1 || place.category > 5)
    return false;
  constexpr double pi = 3.14159265358979323846;
  constexpr double worldWidth = 2.0 * pi * EARTH_RADIUS;
  map_transform::WorldPoint world{
      map_nearby_query::degreesToRadians(place.position.longitude) * EARTH_RADIUS,
      std::log(std::tan(pi / 4.0 +
                        map_nearby_query::degreesToRadians(place.position.latitude) /
                            2.0)) * EARTH_RADIUS};
  if (!std::isfinite(world.x) || !std::isfinite(world.y)) return false;
  world.x += std::round((visibleProjection.config().worldOrigin.x - world.x) /
                        worldWidth) * worldWidth;
  const auto point = visibleProjection.projectWorld(world);
  const auto ground = visibleProjection.groundForWorld(world);
  lv_obj_update_layout(canvasMap);
  // Project through the canvas that is actually on screen, including live
  // drag, clamping, rolling-raster rebases and pending settlement. Rebuilding
  // an ideal viewport transform pins overlays to the display during a drag.
  const double rotationDelta = lv_image_get_rotation(canvasMap) * pi / 1800.0;
  const double scaleX = lv_image_get_scale_x(canvasMap) / double(LV_SCALE_NONE);
  const double scaleY = lv_image_get_scale_y(canvasMap) / double(LV_SCALE_NONE);
  const double cosine = std::cos(rotationDelta);
  const double sine = std::sin(rotationDelta);
  output.directionX = cosine * ground.lateral * scaleX + sine * ground.forward * scaleY;
  output.directionY = sine * ground.lateral * scaleX - cosine * ground.forward * scaleY;
  output.category = place.category;
  output.directDistanceM = place.directDistanceM;
  output.projected = point.valid;
  if (!point.valid) return true;

  lv_point_t pivot{};
  lv_image_get_pivot(canvasMap, &pivot);
  const double dx = (point.x - pivot.x) * scaleX;
  const double dy = (point.y - pivot.y) * scaleY;
  const auto shown = map_presentation::presentFramePoint(
      {dx, dy}, {0, 0},
      {double(lv_obj_get_x(canvasMap)) + pivot.x,
       double(lv_obj_get_y(canvasMap)) + pivot.y}, rotationDelta);
  output.x = shown.x;
  output.y = shown.y;
  return true;
}
#endif

std::optional<map_projection::ProjectedPoint>
Maps::NavigationTerrain::raiseOnSurface(
    map_transform::WorldPoint world, map_projection::ProjectedPoint point) const {
  if (!point.valid)
    return std::nullopt;
  // Only where the mesh draws a face: a height interpolated along the edge of
  // a hole has no surface under it.
  map_terrain::Node elevation{};
  for (const auto &grid : grids)
    if (grid.drawnAt(world.x, world.y) &&
        grid.sample(world.x, world.y, elevation))
      return map_terrain::projectHeight(
          point, (elevation.height - originHeight) * pixelsPerMeter);
  return std::nullopt;
}

map_projection::ProjectedPoint Maps::NavigationTerrain::raise(
    map_transform::WorldPoint world, map_projection::ProjectedPoint point) const {
  return raiseOnSurface(world, point).value_or(point);
}

map_projection::ProjectedPoint Maps::projectVisibleRider(
    map_transform::WorldPoint rider) const {
  const auto point = visibleProjection.projectWorld(rider);
  const auto &terrain = visibleRenderResult.navigationTerrain;
  return terrain ? terrain->raise(rider, point) : point;
}

void Maps::restoreBakedRoute() {
  if (!visibleRenderResult.bakedRoute)
    return;
  if (publishedMapFrame && bufMapScreen != nullptr && canvasMap != nullptr) {
    visibleRenderResult.bakedRoute->restore(static_cast<uint16_t *>(bufMapScreen));
    lv_obj_invalidate(canvasMap);
  }
  visibleRenderResult.bakedRoute.reset();
}

void Maps::renderLiveForeground() {
  if (canvasForeground == nullptr) {
    lastForegroundPresentationSignature = 0;
    return;
  }
  const auto hideForeground = [this]() {
    lastForegroundPresentationSignature = 0;
    if (!lv_obj_has_flag(canvasForeground, LV_OBJ_FLAG_HIDDEN))
      lv_obj_add_flag(canvasForeground, LV_OBJ_FLAG_HIDDEN);
  };
  const RouteSnapshot route = routeOverlay.snapshot();
  // Use one RTK1 revision and presence decision throughout this frame.
  // A BLE update after this read invalidates the next presentation.
  RouteReferenceTrack::State reference{};
  if constexpr (RouteReferenceTrack::ENABLED)
    reference = routeReferenceTrack.state();
  if (visibleRenderResult.bakedRoute) {
    if (currentMapStyleSettings().show3DDetails &&
        isMapGuidanceScreenActive() && movesMapWithRider() &&
        route.hasRoute() &&
        route.revision == visibleRenderResult.version.routeRevision &&
        visibleRenderResult.bakedRoute->width ==
            currentMapStyleSettings().routeLineWidth &&
        isRouteOverlayVisible(mapRenderSettings) &&
        !reference.hasTrack) {
      hideForeground();
      return;
    }
    // A route change can arrive before the worker publishes another map.
    // Restore the base immediately and let the live overlay draw the new route.
    restoreBakedRoute();
  }
  if (bufMapForeground == nullptr) {
    hideForeground();
    return;
  }
  if (!publishedMapFrame || !hasVisibleProjection || !route.hasRoute() ||
      !isRouteOverlayVisible(mapRenderSettings) || !hasPresentedPose) {
    hideForeground();
    return;
  }
  // The route is redrawn through the same snapshot as the base image while a
  // released gesture waits for or eases onto its raster. With a finger down
  // it stays hidden: redrawing it for every touch sample is not worth it.
  const map_view_presenter::Snapshot view = viewPresenter.snapshot();
  const bool viewOwnsPlacement = view.hasRaster && !view.identity;
  if (viewPresenter.fingerDown()) {
    hideForeground();
    return;
  }
  // Gesture placement uses the live panel size. Guidance keeps the accepted
  // raster and route mask registered until the replacement viewport arrives.
  const uint16_t width = viewOwnsPlacement ? mapScrWidth
                                           : visibleRenderResult.viewportWidth;
  const uint16_t height = viewOwnsPlacement
      ? mapScrFull
      : visibleRenderResult.viewportHeight;
  const size_t required = rgb565A8BufferSize(width, height);
  if (width == 0 || height == 0 || required > bufMapForegroundSize) {
    hideForeground();
    return;
  }

  const map_transform::WorldPoint presented{presentedPose.position.x,
                                             presentedPose.position.y};
  const map_transform::WorldPoint presentationPivotWorld =
      visibleRenderResult.followPosition && !map_profile_protocol::STABLE_CAMERA_ENABLED
          ? presented : visibleRenderResult.center;
  const auto projectedPivot =
      visibleProjection.projectWorld(presentationPivotWorld);
  if (!projectedPivot.valid) {
    hideForeground();
    return;
  }

  double desiredRotation = visibleRenderResult.rotationRad;
  if (!map_profile_protocol::STABLE_CAMERA_ENABLED &&
      rotationMode == ROT_COURSE_UP && presentedPose.headingValid) {
    desiredRotation =
        -presentedPose.headingDegrees * 3.14159265358979323846 / 180.0;
  } else if (!map_profile_protocol::STABLE_CAMERA_ENABLED &&
             rotationMode == ROT_NORTH_UP) {
    desiredRotation = 0.0;
  }
  const double rotationDelta = map_presentation::signedHeadingDelta(
      visibleRenderResult.rotationRad * 180.0 / 3.14159265358979323846,
      desiredRotation * 180.0 / 3.14159265358979323846) *
      3.14159265358979323846 / 180.0;
  const uint8_t routeLineWidth = static_cast<uint8_t>(std::min<int>(
      48, std::max<int>(1, currentMapStyleSettings().routeLineWidth)));
  const bool smooth =
      mapVisualStyle(visibleRenderResult.tuningProfile,
                     currentMapStyleSettings().show3DDetails).occludedRoute();
  uint64_t presentationSignature = 1469598103934665603ULL;
  presentationSignature =
      fnvMix64(presentationSignature, route.revision);
  if constexpr (RouteReferenceTrack::ENABLED)
    presentationSignature =
        fnvMix64(presentationSignature, reference.revision);
  presentationSignature = fnvMix64(
      presentationSignature, visibleRenderResult.version.sequence);
  presentationSignature =
      fnvMix64(presentationSignature, doubleBits(projectedPivot.x));
  presentationSignature =
      fnvMix64(presentationSignature, doubleBits(projectedPivot.y));
  presentationSignature =
      fnvMix64(presentationSignature, doubleBits(rotationDelta));
  presentationSignature =
      fnvMix64(presentationSignature, doubleBits(stableViewportShift.x));
  presentationSignature =
      fnvMix64(presentationSignature, doubleBits(stableViewportShift.y));
  presentationSignature = fnvMix64(presentationSignature, width);
  presentationSignature = fnvMix64(presentationSignature, height);
  presentationSignature =
      fnvMix64(presentationSignature, routeLineWidth);
  // The frame sequence identifies the immutable coverage mask and crop.
  // Viewport shifts above move the mask. Style can change between frames.
  presentationSignature = fnvMix64(presentationSignature, smooth);
  if (viewOwnsPlacement) {
    presentationSignature =
        fnvMix64(presentationSignature, doubleBits(view.placement.scale));
    presentationSignature =
        fnvMix64(presentationSignature, doubleBits(view.placement.offset.x));
    presentationSignature =
        fnvMix64(presentationSignature, doubleBits(view.placement.offset.y));
  }
  const uint64_t scene = presentationSignature;
  presentationSignature =
      fnvMix64(presentationSignature, doubleBits(presented.x));
  presentationSignature =
      fnvMix64(presentationSignature, doubleBits(presented.y));
  if (presentationSignature == lastForegroundPresentationSignature &&
      !lv_obj_has_flag(canvasForeground, LV_OBJ_FLAG_HIDDEN)) {
    return;
  }

  // This is the exact transform used by updatePresentedFrameTransform(): the
  // immutable base projection supplies source pixels, the presented rider is
  // the pivot, and the viewport anchor is the target. Route head, route line,
  // arrow, and translated/rotated map therefore share one PresentedPose.
  RoutePresentationTransform presentation;
  const bool translated = stableViewportShift.x != 0 || stableViewportShift.y != 0;
  presentation.inputPivotX = translated ? visibleProjection.anchorX() : projectedPivot.x;
  presentation.inputPivotY = translated ? visibleProjection.anchorY() : projectedPivot.y;
  presentation.outputPivotX =
      visibleProjection.anchorX() - visibleRenderResult.overscanPixels +
      stableViewportShift.x;
  presentation.outputPivotY =
      visibleProjection.anchorY() - visibleRenderResult.overscanPixels +
      stableViewportShift.y;
  presentation.rotationRad = rotationDelta;
  if (viewOwnsPlacement && mapTile != nullptr) {
    // Where the placement puts the frame's pivot, in this canvas's pixels.
    const auto pivotOnTile =
        view.placement.toScreen({projectedPivot.x, projectedPivot.y});
    presentation.outputPivotX =
        pivotOnTile.x - centerAlignedOrigin(lv_obj_get_width(mapTile), width);
    presentation.outputPivotY =
        pivotOnTile.y - centerAlignedOrigin(lv_obj_get_height(mapTile), height);
    presentation.scale = view.placement.scale;
  }
  if (visibleRenderResult.navigationTerrain) {
    presentation.elevationContext = visibleRenderResult.navigationTerrain.get();
    presentation.raiseForElevation = [](
        const void *terrain, map_transform::WorldPoint world,
        map_projection::ProjectedPoint point) {
      return static_cast<const NavigationTerrain *>(terrain)->raise(world, point);
    };
    presentation.elevationGridStep = double(map_terrain::STEP);
  }
  // The framebuffer and this bounded external-BSS workspace belong to the
  // UI task. Terrain may subdivide a segment. Preserve its direct drawing
  // path, as well as composited reference tracks and gestures.
  static BICINO_TASK_DATA LiveRouteCache cache;
  auto action = LiveRouteCache::Action::Direct;
  if (!board::display::monochrome && !viewOwnsPlacement) {
    const bool canvasValid = lastForegroundPresentationSignature != 0 &&
        !lv_obj_has_flag(canvasForeground, LV_OBJ_FLAG_HIDDEN);
    action = cache.prepare(route, visibleProjection, routeLineWidth, presented,
                           presentation, scene, canvasValid, reference.hasTrack);
    if (action == LiveRouteCache::Action::Reuse) {
      lastForegroundPresentationSignature = presentationSignature;
      return;
    }
  } else {
    cache.invalidate();
  }

  bindMapForegroundCanvas(canvasForeground, width, height);
  lv_obj_center(canvasForeground);
  lv_img_set_angle(canvasForeground, 0);
  lv_image_set_scale(canvasForeground, LV_SCALE_NONE);

  lv_draw_buf_t *drawBuffer = lv_canvas_get_draw_buf(canvasForeground);
  if (drawBuffer == nullptr || drawBuffer->data == nullptr) {
    hideForeground();
    return;
  }
  const size_t colorStridePixels =
      static_cast<size_t>(drawBuffer->header.stride / sizeof(uint16_t));
  auto *alpha = static_cast<uint8_t *>(drawBuffer->data) +
                static_cast<size_t>(drawBuffer->header.stride) * height;
  map_surface::Rgb565A8Surface surface{
      reinterpret_cast<uint16_t *>(drawBuffer->data), alpha, width, height,
      colorStridePixels, colorStridePixels};
  if (action == LiveRouteCache::Action::Paint)
    cache.clearPreviousAlpha(surface);
  else
    surface.clearAlpha();

  // Unanchored and muted, under the anchored guidance line.
  if constexpr (RouteReferenceTrack::ENABLED) {
    if (reference.hasTrack)
      RouteReferenceTrack::drawSnapshot(routeReferenceTrack.snapshot(), surface,
                                        visibleProjection, routeLineWidth,
                                        &presentation);
  }
  map_building_coverage::RouteOcclusion occlusion;
  if (smooth && visibleRenderResult.buildingCoverage) {
    occlusion = {visibleRenderResult.buildingCoverage->view(),
                 visibleRenderResult.overscanPixels,
                 static_cast<int>(stableViewportShift.x),
                 static_cast<int>(stableViewportShift.y)};
  }
  if (action == LiveRouteCache::Action::Paint)
    cache.draw(surface, smooth, occlusion);
  else
    RouteOverlay::drawSnapshot(route, surface, visibleProjection, routeLineWidth,
                               &presented, &presentation, smooth, occlusion);

  lv_obj_clear_flag(canvasForeground, LV_OBJ_FLAG_HIDDEN);
  lv_obj_invalidate(canvasForeground);
  lastForegroundPresentationSignature = presentationSignature;
  if (canvasArrow != nullptr)
    raiseMapLayer(positionOverlay);
}

bool Maps::presentationGestureOwnsTransforms() const {
  return dragPreviewController.active() ||
         dragPreviewController.settlementPending() ||
         pinchPresentation.active || pinchPresentation.settlementPending ||
         viewPresenter.engaged();
}

bool Maps::viewPresenterEligible() const {
  // Scale and translation can re-place only a flat frame. The presenter holds
  // the raster on screen, so a frame published for another screen or in
  // perspective leaves it empty and the older gesture path takes over.
  return map_profile_protocol::STABLE_CAMERA_ENABLED && isMainScreen &&
         isMapScreenActive() && mapTile != nullptr &&
         canvasMap != nullptr && publishedMapFrame && hasVisibleProjection &&
         !visibleProjection.isBirdsEye() && viewPresenter.hasRaster() &&
         viewPresenter.raster().sequence ==
             visibleRenderResult.version.sequence;
}

map_view_presenter::Raster
Maps::viewRaster(const RenderResult &result) const {
  // The camera the frame was actually rendered with, not the one wanted now.
  const map_projection::Config &config = result.projection.config();
  map_view_presenter::Raster raster;
  raster.sequence = result.version.sequence;
  raster.center = config.worldOrigin;
  raster.anchor = {config.anchorX - config.rasterCellOffset.x,
                   config.anchorY - config.rasterCellOffset.y};
  raster.zoom = config.zoom;
  raster.rotationRad = config.rotationRad;
  raster.width = result.renderWidth;
  raster.height = result.renderHeight;
  if (mapTile != nullptr) {
    raster.rest = {
        static_cast<double>(centerAlignedOrigin(lv_obj_get_width(mapTile),
                                                result.renderWidth)),
        static_cast<double>(centerAlignedOrigin(lv_obj_get_height(mapTile),
                                                result.renderHeight))};
  }
  raster.follow = result.followPosition;
  return raster;
}

map_view_presenter::Camera Maps::requestedViewCamera() const {
  map_view_presenter::Camera camera;
  camera.center = {static_cast<double>(Maps::point.x),
                   static_cast<double>(Maps::point.y)};
  camera.zoom = map_transform::clampRuntimeZoom(zoom);
  camera.follow = Maps::followGps;
  return camera;
}

map_view_presenter::ScreenPoint Maps::tilePoint(int16_t screenX,
                                                int16_t screenY) const {
  lv_area_t tile;
  lv_obj_get_coords(mapTile, &tile);
  return {static_cast<double>(screenX - tile.x1),
          static_cast<double>(screenY - tile.y1)};
}

void Maps::syncViewPanel() {
  if (mapTile == nullptr)
    return;
  viewPresenter.setPanel(map_view_presenter::panelFor(
      lv_obj_get_width(mapTile), lv_obj_get_height(mapTile),
      board::display::round));
}

void Maps::applyRequestedViewCamera(const map_view_presenter::Camera &camera) {
  if (camera.follow) {
    Maps::followGps = true;
  } else {
    Maps::point.x = static_cast<int32_t>(std::lround(camera.center.x));
    Maps::point.y = static_cast<int32_t>(std::lround(camera.center.y));
    Maps::followGps = false;
  }
  Maps::isPosMoved = true;
  Maps::redrawMap = true;
}

void Maps::applyViewPresentation() {
  if (canvasMap == nullptr || mapTile == nullptr)
    return;
  const map_view_presenter::Snapshot view = viewPresenter.snapshot();
  if (!view.hasRaster || view.identity) {
    if (!viewPresentationApplied_)
      return;
    // Back at rest: the accepted raster is shown exactly as rendered, and
    // the ordinary stable-camera presentation owns it again.
    lv_img_set_angle(canvasMap, 0);
    lv_image_set_scale(canvasMap, LV_SCALE_NONE);
    lv_image_set_pivot(canvasMap, 0, 0);
    lv_obj_center(canvasMap);
    lv_obj_invalidate(canvasMap);
    viewPresentationApplied_ = false;
    lastFramePresentationSignature = 0;
    lastForegroundPresentationSignature = 0;
    updatePositionOverlay();
    return;
  }

  const map_view_presenter::Raster &raster = viewPresenter.raster();
  const map_view_presenter::ImageTransform image =
      map_view_presenter::imageTransformFor(view.placement, raster,
                                            view.focal);
  // canvasMap stays center-aligned; its position is an offset from there.
  const int32_t alignedX = image.left - static_cast<int32_t>(raster.rest.x);
  const int32_t alignedY = image.top - static_cast<int32_t>(raster.rest.y);
  lv_point_t pivot{};
  lv_image_get_pivot(canvasMap, &pivot);
  const bool unchanged =
      viewPresentationApplied_ && pivot.x == image.pivotX &&
      pivot.y == image.pivotY &&
      static_cast<uint32_t>(lv_image_get_scale_x(canvasMap)) == image.scale &&
      lv_obj_get_x_aligned(canvasMap) == alignedX &&
      lv_obj_get_y_aligned(canvasMap) == alignedY &&
      !lv_obj_has_flag(canvasMap, LV_OBJ_FLAG_HIDDEN);
  if (!unchanged) {
    lv_obj_clear_flag(mapTile, LV_OBJ_FLAG_OVERFLOW_VISIBLE);
    lv_img_set_angle(canvasMap, 0);
    lv_image_set_pivot(canvasMap, image.pivotX, image.pivotY);
    lv_image_set_scale(canvasMap, image.scale);
    lv_obj_set_pos(canvasMap, alignedX, alignedY);
    lv_obj_clear_flag(canvasMap, LV_OBJ_FLAG_HIDDEN);
    lv_obj_invalidate(canvasMap);
    viewPresentationApplied_ = true;
  }
  // The rider marker reads the same snapshot in the same update.
  updatePositionOverlay();
}

void Maps::resetViewPresentation() {
  viewPresenter.abandon();
  viewPanSettling_ = false;
  viewExhaustionReported_ = false;
  applyViewPresentation();
}

void Maps::noteViewRenderFailure(uint32_t nowMs) {
  viewPresenter.noteFailure(nowMs);
}

renderer_diagnostics::CameraSample Maps::captureCameraMetadata() const {
  // Called only by the UI task at the completed full-panel flush boundary.
  // A gesture or another screen does not inherit stale map evidence.
  if (!map_profile_protocol::STABLE_CAMERA_ENABLED ||
      !isMainScreen || (!isMapScreenActive() && !isMapGuidanceScreenActive()) ||
      presentationGestureOwnsTransforms() || !publishedMapFrame ||
      cameraEvidence.frameSequence != visibleRenderResult.version.sequence)
    return {};
  auto sample = cameraEvidence;
  sample.hidden = canvasMap == nullptr ||
      lv_obj_has_flag(canvasMap, LV_OBJ_FLAG_HIDDEN);
  return sample;
}

void Maps::noteMapPanelPresented() {
  if (forwardHandoff_.offset > 0 && isMainScreen && isMapGuidanceScreenActive()) {
    forwardHandoff_.presented(
        static_cast<int>(stableViewportShift.y) - shownForwardHandoffOffset_,
        shownForwardHandoffOffset_);
  }
}

#if DEVICE_REMOTE_DEBUG
void Maps::noteColdMapPanelFlush(uint32_t nowMs) {
  const auto &frame = visibleRenderResult;
  if (!publishedMapFrame || !isMainScreen ||
      (!isMapScreenActive() && !isMapGuidanceScreenActive()) ||
      frame.detail == RenderDetail::Full ||
      frame.version.sequence == lastColdMapPanelSequence_)
    return;
  lastColdMapPanelSequence_ = frame.version.sequence;
  const bool preview = isStreetsOnly(frame.detail);
  Serial.printf("%s window=%lu frame=%lu stage=%s zoom=%u t=%lu req=%lu "
                "blockMs=%lu drawMs=%lu segments=%lu buildings=%lu maskBytes=%u "
                "cxDm=%ld cyDm=%ld bearingTenths=%ld\n",
                isExitPreviewPair(frame.detail) ? "CAMEXIT" : "COLDMAP",
                (unsigned long)frame.version.diagnosticsWindowId,
                (unsigned long)frame.version.sequence,
                preview ? "preview" : "full",
                (unsigned)frame.viewport.zoom, (unsigned long)nowMs,
                (unsigned long)frame.requestedAtMs, (unsigned long)frame.blocksMs,
                (unsigned long)frame.drawMs, (unsigned long)frame.previewSegments,
                (unsigned long)frame.raster.extrudedBuildings,
                frame.buildingCoverage ? (unsigned)frame.buildingCoverage->byteSize() : 0U,
                std::lround(frame.center.x * 10), std::lround(frame.center.y * 10),
                std::lround(frame.rotationRad * 1800 / map_presentation::kPi));
}
#endif

bool Maps::serviceRenderPipeline(uint32_t nowMs) {
  (void)recoverRenderWorkerIfNeeded();
  if (canvasMap == nullptr)
    return false;
  invalidateRenderSemantics(nowMs);
  updatePresentedPose(nowMs);
  // The flat standalone presentation does not outlive its screen or its
  // projection: leaving either puts the accepted raster back as rendered.
  if ((viewPresenter.engaged() || viewPresentationApplied_) &&
      !viewPresenterEligible())
    resetViewPresentation();
  // Easing is sampled here, on the UI tick. There is no animation callback
  // that could write the canvas after a newer gesture has taken it.
  const map_view_presenter::Snapshot view = viewPresenter.sample(nowMs);
  if (viewPanSettling_ &&
      static_cast<uint32_t>(nowMs - viewPanReleasedAtMs_) >=
          map_drag_preview::kSettlementDelayMs)
    viewPanSettling_ = false;
  if (view.exhausted != viewExhaustionReported_) {
    viewExhaustionReported_ = view.exhausted;
    if (view.exhausted) {
      ESP_LOGW(TAG,
               "Map view still waiting for zoom %u: holding frame %lu, "
               "retrying slowly",
               static_cast<unsigned>(map_transform::clampRuntimeZoom(zoom)),
               static_cast<unsigned long>(view.rasterSequence));
    }
  }
  const bool gestureActive = dragPreviewController.active() ||
                             pinchPresentation.active ||
                             viewPresenter.fingerDown();
  const bool settlementPending =
      dragPreviewController.settlementPending() ||
      pinchPresentation.settlementPending;
  // An active gesture owns the image pivot/position/scale and its marker. Keep
  // a ready worker frame hidden until release. During settlement, publication
  // is the event that ends ownership; until a replacement is ready, preserve
  // the exact preview endpoint instead of snapping back to follow mode.
  const bool published = gestureActive ? false : publishReadyFrame(nowMs);
  if (gestureActive || (settlementPending && !published))
    return false;
  serviceStableCamera(nowMs);
  if (viewPresenter.engaged() || viewPresentationApplied_)
    applyViewPresentation();
  if (!viewPresenter.engaged())
    updatePresentedFrameTransform();
  if (viewPresenter.phase() == map_view_presenter::Phase::Awaiting &&
      !isPosMoved && viewPresenter.retryDue(nowMs) &&
      !dragPreviewBlocksMapRender(nowMs) &&
      !hasPendingRenderForCurrentScreen()) {
    // Nothing is rendering for the camera being waited on (its job was
    // deferred, failed or superseded): ask for it again.
    isPosMoved = true;
    redrawMap = true;
  }
  renderLiveForeground();
  return published;
}

bool Maps::hasPendingRenderForCurrentScreen() const {
  if (renderStateMutex == nullptr)
    return false;
  if (xSemaphoreTake(renderStateMutex, 0) != pdTRUE) {
    // The worker holds this mutex only around short state transitions. Treat a
    // transient miss as pending so a BOOT press cannot supersede a render-ahead
    // frame at the instant it becomes ready.
    return true;
  }

  const map_render_job::State state = renderJobs.state();
  const bool queued = latestRenderRequestValid &&
                      (state == map_render_job::State::Rendering ||
                       state == map_render_job::State::Ready ||
                       renderJobs.hasRequestNewerThan(lastTakenRenderSequence));
  const bool current =
      queued && renderRequestStillCurrent(latestRenderRequest);
  xSemaphoreGive(renderStateMutex);
  return current;
}

bool Maps::takeFramePublication() {
  const bool pending = framePublicationPending;
  framePublicationPending = false;
  return pending;
}

bool Maps::takeFramePublication(FramePublication &publication) {
  const bool pending = framePublicationPending;
  if (pending)
    publication = framePublication_;
  framePublicationPending = false;
  return pending;
}

void Maps::setCameraHeading(double degrees, bool valid) {
  cameraHeadingDegrees_ = map_presentation::normalizeDegrees(degrees);
  cameraHeadingValid_ = valid;
}

Maps::CameraState Maps::captureCameraState() const {
  CameraState state;
  state.hasBase = publishedMapFrame && hasVisibleProjection;
  state.baseCompatible =
      state.hasBase && renderResultStillCurrent(visibleRenderResult);
  state.mapCoverageAvailable = state.hasBase && publishedMapFound;
  state.baseAcceptedAtMs = visibleFrameAcceptedAtMs_;
  if (state.hasBase) {
    state.baseFixSequence = visibleRenderResult.capturedFixSequence;
    state.baseCameraSequence = visibleRenderResult.version.sequence;
  }

  if (state.hasBase && hasPresentedPose) {
    const map_transform::WorldPoint rider{presentedPose.position.x,
                                          presentedPose.position.y};
    const auto projected = projectVisibleRider(rider);
    state.riderProjected = projected.valid;
    if (projected.valid) {
      const double x = projected.x - visibleRenderResult.overscanPixels +
                       stableViewportShift.x;
      const double y = projected.y - visibleRenderResult.overscanPixels +
                       stableViewportShift.y - shownForwardHandoffOffset_;
      const double anchorX = visibleProjection.anchorX() -
                             visibleRenderResult.overscanPixels;
      const double anchorY = visibleProjection.anchorY() -
                             visibleRenderResult.overscanPixels;
      state.riderOffsetPixels = std::hypot(x - anchorX, y - anchorY);
      state.riderInsideViewport =
          x >= MAP_RENDER_SAFETY_PIXELS &&
          y >= MAP_RENDER_SAFETY_PIXELS &&
          x < visibleRenderResult.viewportWidth - MAP_RENDER_SAFETY_PIXELS &&
          y < visibleRenderResult.viewportHeight - MAP_RENDER_SAFETY_PIXELS;
    }
  }
  if (state.hasBase && cameraHeadingValid_ &&
      rotationMode == ROT_COURSE_UP) {
    const double renderedDegrees =
        -visibleRenderResult.rotationRad * 180.0 /
        map_presentation::kPi;
    state.headingDeltaDegrees = map_presentation::headingDeltaDegrees(
        renderedDegrees, cameraHeadingDegrees_);
  }

  if (renderStateMutex != nullptr &&
      xSemaphoreTake(renderStateMutex, 0) == pdTRUE) {
    const map_render_job::State jobState = renderJobs.state();
    state.renderRunning = jobState == map_render_job::State::Rendering;
    const uint32_t activeSequence =
        state.renderRunning ? renderJobs.active().sequence : 0;
    state.successorPending =
        state.renderRunning && latestRenderRequestValid &&
        latestRenderRequest.version.sequence > activeSequence;
    if (latestRenderRequestValid) {
      state.latestRequestedFixSequence =
          latestRenderRequest.capturedFixSequence;
    }
    xSemaphoreGive(renderStateMutex);
  }
  state.recoveryPending = recoveryPending_;
  return state;
}

bool Maps::takeRenderFailure() {
  if (renderStateMutex == nullptr)
    return false;
  if (xSemaphoreTake(renderStateMutex, 0) != pdTRUE)
    return false;
  const bool pending = renderFailurePending;
  renderFailurePending = false;
  if (pending)
    recoveryPending_ = true;
  xSemaphoreGive(renderStateMutex);
  if (pending)
    noteViewRenderFailure(millis());
  return pending;
}

bool Maps::takeMapAvailabilityTransition(
    MapAvailabilityTransition &transition) {
  if (!mapAvailabilityTransitionPending)
    return false;
  transition = mapAvailabilityTransition;
  mapAvailabilityTransitionPending = false;
  return true;
}

void Maps::getPosition(double lat, double lon) {
  Coord pos;
  pos.lat = lat;
  pos.lng = lon;
  if (abs(pos.lat - Maps::prevLat) > 0.00005 &&
      abs(pos.lng - Maps::prevLon) > 0.00005) {
    Maps::point.x = Maps::lon2x(pos.lng);
    Maps::point.y = Maps::lat2y(pos.lat);
    Maps::prevLat = pos.lat;
    Maps::prevLon = pos.lng;
    Maps::isPosMoved = true;
  }
}

// Common Private section

/**
 * @brief Check if coordinates are in map bounds
 *
 * @param lat -> latitude
 * @param lon -> longitude
 * @param bound -> map bounds
 * @return true/false
 */
bool Maps::isCoordInBounds(double lat, double lon, tileBounds bound) {
  return (lat >= Maps::totalBounds.lat_min &&
          lat <= Maps::totalBounds.lat_max &&
          lon >= Maps::totalBounds.lon_min && lon <= Maps::totalBounds.lon_max);
}

/**
 * @brief Get position X,Y in render map for a coordinate
 *
 * @param lat -> latitude
 * @param lon -> longitude
 * @param bound -> map bounds
 * @param pixelX -> X position on map
 * @param pixelY -> Y position on map
 */
void Maps::coords2map(double lat, double lon, tileBounds bound,
                      uint16_t *pixelX, uint16_t *pixelY) {
  double lon_ratio = (lon - bound.lon_min) / (bound.lon_max - bound.lon_min);
  double lat_ratio = (bound.lat_max - lat) / (bound.lat_max - bound.lat_min);

  *pixelX = (int)(lon_ratio * Maps::tileWidth);
  *pixelY = (int)(lat_ratio * Maps::tileHeight);
}

/**
 * @brief Set center coordinates of viewport
 *
 * @param pcenter
 */
void Maps::ViewPort::setCenter(Point32 pcenter) {
  center = pcenter; // CRITICAL: Must assign center!
  rasterOriginX = pcenter.x;
  rasterOriginY = pcenter.y;
  rasterCellOffsetX = 0;
  rasterCellOffsetY = 0;
  const double zoomScale = map_transform::screenToWorldScale(zoom);
  bbox.min.x = pcenter.x - Maps::tileWidth * zoomScale / 2;
  bbox.min.y = pcenter.y - Maps::tileHeight * zoomScale / 2;
  bbox.max.x = pcenter.x + Maps::tileWidth * zoomScale / 2;
  bbox.max.y = pcenter.y + Maps::tileHeight * zoomScale / 2;
}

void Maps::ViewPort::setCenterForCanvas(Point32 pcenter,
                                        uint16_t canvasWidth,
                                        uint16_t canvasHeight,
                                        double rotation) {
  setCenterForCanvas(static_cast<double>(pcenter.x),
                     static_cast<double>(pcenter.y), canvasWidth,
                     canvasHeight, rotation);
}

void Maps::ViewPort::setCenterForCanvas(double centerX, double centerY,
                                        uint16_t canvasWidth,
                                        uint16_t canvasHeight,
                                        double rotation) {
  rasterOriginX = centerX;
  rasterOriginY = centerY;
  rasterCellOffsetX = 0;
  rasterCellOffsetY = 0;
  center = Point32(static_cast<int32_t>(std::round(centerX)),
                   static_cast<int32_t>(std::round(centerY)));
  const auto bounds = map_transform::canvasWorldBounds(
      {centerX, centerY}, canvasWidth, canvasHeight, zoom, rotation);
  bbox.min = Point32(static_cast<int32_t>(std::floor(bounds.min.x)),
                     static_cast<int32_t>(std::floor(bounds.min.y)));
  bbox.max = Point32(static_cast<int32_t>(std::ceil(bounds.max.x)),
                     static_cast<int32_t>(std::ceil(bounds.max.y)));
}

// Public section

/**
 * @brief Init map size
 *
 * @param mapWidth   -> Screen map width
 * @param mapHeight  -> Screen map height (the map is always full screen)
 */
void Maps::initMap(uint16_t mapWidth, uint16_t mapHeight) {
  Maps::mapScrWidth = mapWidth;
  Maps::mapScrFull = mapHeight;

  Maps::totalBounds = {90.0, -90.0, 180.0, -180.0};
  buildingFailureRetryCooldown.clear();
}

void Maps::bindMapStorageRoot(const char *root) {
  vectorMapFolder = String(root) + "/VECTMAP/";
#if FIRMWARE_DIAGNOSTICS
  terrainPackHasGrid = mapFilesAvailable() ? probeTerrainGrid(vectorMapFolder.c_str())
                                           : std::nullopt;
#endif
}

map_probe_diagnostics::Result
Maps::activateVectorMapFolderDetailed(const std::string &folder) {
  const uint32_t startedMs = millis();
  const bool restartWorker = renderWorkerTaskHandle != nullptr;
  if (restartWorker && !stopRenderWorker()) {
    ESP_LOGE(TAG, "Vector map activation deferred: render worker is busy");
    return {map_probe_diagnostics::Code::WorkerStopFailed,
            millis() - startedMs};
  }

  map_probe_diagnostics::Result result =
      activateVectorMapFolderOnStorageOwner(folder);
  if (result.loaded())
    finalizeVectorMapFolderSwitchOnUi();

  if (restartWorker && !startRenderWorker()) {
    ESP_LOGE(TAG, "Vector map activation completed but worker restart failed");
    result.code = map_probe_diagnostics::Code::WorkerRestartFailed;
  }
  result.elapsedMs = millis() - startedMs;
  return result;
}

map_probe_diagnostics::Result
Maps::activateVectorMapFolderOnStorageOwner(const std::string &folder) {
  const uint32_t startedMs = millis();
  map_font_asset::Asset validatedFont;
  map_probe_diagnostics::Result result;
  // The probe reads a block and the font of the new map. Give back what the
  // shown map can load again first: in a dense city its blocks leave less
  // memory than that needs. The frame on the display stays, and if the new map
  // is refused the next draw loads the old blocks again.
  dropCachedBlocks();
  labelFontAsset.releaseBitmaps();
  try {
    result = probeVectorMapFolderOnStorageOwner(folder, &validatedFont);
  } catch (const std::bad_alloc &) {
    result.code = map_probe_diagnostics::Code::ResourceRejected;
  }
  if (result.loaded()) {
    const bool reusable = validatedFont.isOpen();
    const uint32_t switchStartedMs = millis();
    const bool switched = switchVectorMapFolderOnStorageOwner(
        folder, &validatedFont, result.formatVersion);
    result.rootSwitchMs = millis() - switchStartedMs;
    // A moved-from asset is closed: the switch consumed the validated font.
    result.fontValidationReused =
        switched && reusable && !validatedFont.isOpen();
    if (!switched)
      result.code = map_probe_diagnostics::Code::RootSwitchFailed;
  }
  result.elapsedMs = millis() - startedMs;
  return result;
}

void Maps::dropCachedBlocks() {
  for (MapBlock *block : memCache.blocks)
    delete block;
  memCache.blocks.clear();
  preparedScene.invalidate();
  cachedBlockCount.store(0, std::memory_order_release);
}

bool Maps::switchVectorMapFolderOnStorageOwner(
    const std::string &folder, map_font_asset::Asset *validatedFont,
    [[maybe_unused]] uint8_t probedBlockVersion) {
  if (!mapFilesAvailable()) {
    ESP_LOGE(TAG, "Vector map root switch refused: no map storage");
    return false;
  }
  String normalized(folder.c_str());
  if (!normalized.endsWith("/"))
    normalized += "/";
  power_management::ScopedLock powerLock(
      power_management::LockDomain::Storage);
  if (normalized == vectorMapFolder) {
#if FIRMWARE_DIAGNOSTICS
    // Retry an interrupted or failed legacy boot probe on explicit activation.
    if (!terrainPackHasGrid.has_value()) {
      terrainPackHasGrid = probeTerrainGrid(normalized.c_str(), probedBlockVersion);
      return terrainPackHasGrid.has_value();
    }
#endif
    return true;
  }

  struct stat storageMetadata = {};
  if (::stat(normalized.c_str(), &storageMetadata) != 0 ||
      !S_ISDIR(storageMetadata.st_mode)) {
    ESP_LOGE(TAG, "Vector map root is unavailable: %s", normalized.c_str());
    return false;
  }

#if FIRMWARE_DIAGNOSTICS
  const auto candidateHasGrid =
      probeTerrainGrid(normalized.c_str(), probedBlockVersion);
  if (!candidateHasGrid.has_value()) {
    ESP_LOGE(TAG, "Terrain metadata unavailable; preserving active map");
    return false;
  }
#endif

  map_font_asset::Asset candidateFont;
  if (validatedFont != nullptr && validatedFont->isOpen()) {
    // The probe just validated this descriptor and its block contract on the
    // same storage owner; reopening would revalidate every byte again.
    candidateFont = std::move(*validatedFont);
  } else {
    const std::string fontPath =
        std::string(normalized.c_str()) + "assets/street-labels.fma";
    struct stat fontMetadata = {};
    if (::stat(fontPath.c_str(), &fontMetadata) == 0 &&
        (!S_ISREG(fontMetadata.st_mode) || !candidateFont.open(fontPath))) {
      ESP_LOGE(TAG, "Street-label font asset is invalid: %s", fontPath.c_str());
      return false;
    }
  }

#if MAP_POIS_RUNTIME_ENABLED
  bool poiIndexReady = false;
  map_nearby_storage::Status poiActivationStatus =
      map_nearby_storage::Status::Unavailable;
  std::vector<map_nearby_coverage::Block> candidateCoverage;
  try {
    std::string root(normalized.c_str());
    while (!root.empty() && root.back() == '/') root.pop_back();
    // Activation needs only the index's health. Queries stream the file
    // themselves, so validate it without materializing its entries.
    poiIndexReady = map_nearby_storage::validateIndex(
        root, nullptr, nullptr, poiActivationStatus);
    if (poiIndexReady) {
      poiIndexReady = map_nearby_storage::readCoverage(
          root, candidateCoverage, poiActivationStatus);
    }
  } catch (const std::bad_alloc &) {
    poiActivationStatus = map_nearby_storage::Status::ResourceRejected;
    ESP_LOGE(TAG, "MAP_RESOURCE_REJECTED: Nearby index activation");
  }
  if (poiActivationStatus == map_nearby_storage::Status::ReadFailed ||
      poiActivationStatus == map_nearby_storage::Status::ResourceRejected ||
      poiActivationStatus == map_nearby_storage::Status::Cancelled) {
    // Do not commit partial metadata or label a transient storage/allocation
    // failure as unhealthy POI data. The old active map remains intact.
    ESP_LOGE(TAG, "Nearby metadata activation deferred; preserving active map");
    return false;
  }
  cancelNearbySearch();
#endif
  dropCachedBlocks();
  labelFontAsset = std::move(candidateFont);
  streetLabelFontHealthy.store(labelFontAsset.healthy(),
                               std::memory_order_release);
#if MAP_POIS_RUNTIME_ENABLED
  nearbyCoverageBlocks = std::move(candidateCoverage);
  nearbyPoiIndexHealthy.store(poiIndexReady, std::memory_order_release);
#endif
  labelLayoutCache.clear();
  streetLabelRuntimeFailure.store(map_font_asset::RuntimeError::None,
                                  std::memory_order_release);
  buildingFailureRetryCooldown.clear();
#if FIRMWARE_DIAGNOSTICS
  terrainPackHasGrid = candidateHasGrid;
#endif
  vectorMapFolder = normalized;
  isMapFound = false;
  return true;
}

void Maps::finalizeVectorMapFolderSwitchOnUi() {
  ++mapEpoch;
  invalidateRollingRasterWindow();
  publishedMapFound = false;
  publishedMapFrame = false;
  blockMemoryPressureFailures_.store(0, std::memory_order_release);
  blockMemoryPressure_.store(false, std::memory_order_release);
  visibleRenderResult.buildingCoverage.reset();
  visibleRenderResult.bakedRoute.reset();
  renderer_diagnostics::noteVisibleRouteMaskBytes(0);
  mapAvailabilityKnown = false;
  mapAvailabilityTransitionPending = false;
  isPosMoved = true;
  redrawMap = true;
}

bool Maps::takeStreetLabelRuntimeFailure(std::string &code) {
  const map_font_asset::RuntimeError error = streetLabelRuntimeFailure.exchange(
      map_font_asset::RuntimeError::None, std::memory_order_acq_rel);
  if (error == map_font_asset::RuntimeError::None)
    return false;
  code = map_font_asset::runtimeErrorCode(error);
  return true;
}

map_probe_diagnostics::Result
Maps::probeVectorMapFolderOnStorageOwner(const std::string &folder,
                                         map_font_asset::Asset *validatedFont) {
  const uint32_t startedMs = millis();
  map_probe_diagnostics::Result result;
  if (!mapFilesAvailable()) {
    result.code = map_probe_diagnostics::Code::RootUnavailable;
    result.elapsedMs = millis() - startedMs;
    return result;
  }
  std::string normalized = folder;
  while (normalized.size() > 1 && normalized.back() == '/')
    normalized.pop_back();
  struct stat storageMetadata = {};
  if (::stat(normalized.c_str(), &storageMetadata) != 0 ||
      !S_ISDIR(storageMetadata.st_mode)) {
    result.code = map_probe_diagnostics::Code::RootUnavailable;
    result.elapsedMs = millis() - startedMs;
    return result;
  }

  bool loaded = false;
  power_management::ScopedLock powerLock(
      power_management::LockDomain::Storage);
  size_t visited = 0;
  std::string blockBase;
  const uint32_t lookupStartedMs = millis();
  const bool blockFound = findMapBlock(normalized, blockBase, visited, 0);
  result.blockLookupMs = millis() - lookupStartedMs;
  if (!blockFound) {
    ESP_LOGE(TAG, "No map block found under %s", normalized.c_str());
    result.code = map_probe_diagnostics::Code::BlockNotFound;
    result.elapsedMs = millis() - startedMs;
    result.visitedEntries = static_cast<uint32_t>(visited);
    return result;
  }
  result.visitedEntries = static_cast<uint32_t>(visited);

  const uint32_t blockStartedMs = millis();
  std::unique_ptr<MapBlock> blockOwner(readMapBlock(String(blockBase.c_str())));
  result.blockLoadMs = millis() - blockStartedMs;
  MapBlock *block = blockOwner.get();
  if (!block) throw std::bad_alloc();
  loaded = block->readCode == map_probe_diagnostics::Code::Ok;
  if (!loaded)
    result.code = shouldCancelMapRenderWork() ? map_probe_diagnostics::Code::Cancelled
                                             : block->readCode;
  if (loaded && block->formatVersion >= 3) {
    result.formatVersion = block->formatVersion;
    map_font_asset::Asset candidateFont;
    const std::string fontPath = normalized + "/assets/street-labels.fma";
    const uint32_t fontStartedMs = millis();
    const bool fontOpened = candidateFont.open(fontPath);
    result.fontValidationMs = millis() - fontStartedMs;
    if (!fontOpened) {
      loaded = false;
      result.code = map_probe_diagnostics::Code::FontOpenFailed;
    } else if (candidateFont.profileFingerprint() !=
               block->labelData.profileFingerprint) {
      loaded = false;
      result.code = map_probe_diagnostics::Code::FontProfileMismatch;
    } else if (!block->labelData.referencesResolve(
                   candidateFont.glyphCount(),
                   candidateFont.languageCount())) {
      loaded = false;
      result.code = map_probe_diagnostics::Code::FontReferencesInvalid;
    }
    if (!loaded) {
      ESP_LOGE(TAG, "Street-label block/font contract failed under %s",
               normalized.c_str());
    } else if (validatedFont != nullptr) {
      *validatedFont = std::move(candidateFont);
    }
  } else if (loaded) {
    result.formatVersion = block->formatVersion;
  }
  if (loaded)
    result.code = map_probe_diagnostics::Code::Ok;
  result.elapsedMs = millis() - startedMs;
  ESP_LOGI(TAG, "Vector map probe root=%s block=%s loaded=%d code=%s",
           normalized.c_str(), blockBase.c_str(), loaded,
           map_probe_diagnostics::name(result.code));
  return result;
}

bool Maps::firstMapRenderPendingLocked() const {
  return latestRenderRequestValid &&
      latestRenderRequest.detail != RenderDetail::Full &&
      (latestRenderRequest.version.sequence > lastTakenRenderSequence ||
       renderJobs.state() != map_render_job::State::Idle);
}

bool Maps::shouldDeferLibraryRefresh() const {
  if (panel_video::useFollowCamera())
    return true;
  if (renderStateMutex == nullptr)
    return false;
  if (xSemaphoreTake(renderStateMutex, portMAX_DELAY) != pdTRUE)
    return false;
  const bool pending = firstMapRenderPendingLocked();
  xSemaphoreGive(renderStateMutex);
  return pending;
}

bool Maps::shouldYieldLibraryScan() const {
  if (renderStateMutex == nullptr ||
      xSemaphoreTake(renderStateMutex, portMAX_DELAY) != pdTRUE)
    return false;
  // A short slice between regular renders gives the library forward progress
  // even on a ride with continuous GPS. The first map needs priority at once.
  const bool yield = panel_video::useFollowCamera() || firstMapRenderPendingLocked() ||
      (latestRenderRequestValid &&
       latestRenderRequest.version.sequence > lastTakenRenderSequence &&
       millis() - storageControlStartedAtMs_ >= 35U);
  xSemaphoreGive(renderStateMutex);
  return yield;
}

bool Maps::requestStorageControl(void (*work)(void *), void *context,
                                 bool deferrable) {
  if (shutdownAdmissionClosed_.load(std::memory_order_acquire)) return false;
  // Queued map operations read and write map storage; refuse them up front.
  if (!mapFilesAvailable()) return false;
  if (work == nullptr || renderWorkerShutdown.load(std::memory_order_acquire))
    return false;
  if (renderWorkerTaskHandle == nullptr && !startRenderWorker())
    return false;
  if (xSemaphoreTake(renderStateMutex, 0) != pdTRUE)
    return false;
  if (pendingStorageControl_ != nullptr ||
      (deferrable && (firstMapRenderPendingLocked() || panel_video::useFollowCamera()))) {
    xSemaphoreGive(renderStateMutex);
    return false;
  }
  pendingStorageControl_ = work;
  pendingStorageControlContext_ = context;
  pendingStorageControlDeferrable_ = deferrable;
  // A library refresh may resume after a first view without invalidating the
  // scene. Commands that can change the selected root keep their priority.
  if (!deferrable) {
    gMapRenderCancellationGeneration.fetch_add(1, std::memory_order_acq_rel);
    renderJobs.requestCancellation();
    latestRenderRequestValid = false;
    if (renderJobs.state() == map_render_job::State::Ready) {
#if FIRMWARE_DIAGNOSTICS
      renderer_diagnostics::noteJobForWindow(
          renderJobs.ready().diagnosticsWindowId,
          renderer_diagnostics::JobEvent::Stale);
#endif
      renderJobs.rejectReadyAsStale();
    }
    discardReadyRenderResult();
  }
  const TaskHandle_t worker = renderWorkerTaskHandle;
  xSemaphoreGive(renderStateMutex);
  xTaskNotifyGive(worker);
  return true;
}

#if MAP_POIS_RUNTIME_ENABLED
uint32_t Maps::requestNearbySearch(map_nearby_query::Position rider,
                                   uint32_t selectedMask, double radiusM) {
  if (!map_nearby_query::valid(rider) || selectedMask == 0 ||
      (selectedMask & ~0x1fU) != 0 || !std::isfinite(radiusM) ||
      radiusM <= 0.0 || radiusM > 25000.0 ||
      renderWorkerShutdown.load(std::memory_order_acquire))
    return 0;
  if (renderWorkerTaskHandle == nullptr && !startRenderWorker())
    return 0;
  if (renderStateMutex == nullptr ||
      xSemaphoreTake(renderStateMutex, pdMS_TO_TICKS(5)) != pdTRUE)
    return 0;
  const uint32_t sequence =
      nearbySearchGeneration.fetch_add(1, std::memory_order_acq_rel) + 1;
  pendingNearbySearch = {sequence, rider, selectedMask, radiusM};
  pendingNearbySearchValid = true;
  readyNearbySearchValid = false;
  const TaskHandle_t worker = renderWorkerTaskHandle;
  xSemaphoreGive(renderStateMutex);
  if (worker != nullptr) xTaskNotifyGive(worker);
  return sequence;
}

void Maps::cancelNearbySearch() {
  nearbySearchGeneration.fetch_add(1, std::memory_order_acq_rel);
  if (renderStateMutex != nullptr &&
      xSemaphoreTake(renderStateMutex, pdMS_TO_TICKS(5)) == pdTRUE) {
    pendingNearbySearchValid = false;
    readyNearbySearchValid = false;
    xSemaphoreGive(renderStateMutex);
  }
}

bool Maps::takeNearbySearchResult(
    uint32_t &sequence, map_nearby_storage::SearchResult &result) {
  if (renderStateMutex == nullptr ||
      xSemaphoreTake(renderStateMutex, 0) != pdTRUE)
    return false;
  const bool available = readyNearbySearchValid;
  if (available) {
    sequence = readyNearbySearch.sequence;
    result = readyNearbySearch.result;
    readyNearbySearchValid = false;
  }
  xSemaphoreGive(renderStateMutex);
  return available;
}

bool Maps::processPendingNearbySearch() {
  bool replaceCursor = false;
  if (renderStateMutex == nullptr ||
      xSemaphoreTake(renderStateMutex, portMAX_DELAY) != pdTRUE)
    return false;
  const bool suspended = pendingStorageControl_ != nullptr ||
      pendingVectorMapActivationValid || completedVectorMapActivationValid;
  if (pendingNearbySearchValid && !suspended) {
    replaceCursor = true;
    activeNearbyRequest = pendingNearbySearch;
    pendingNearbySearchValid = false;
  }
  const uint32_t generation = nearbySearchGeneration.load(std::memory_order_acquire);
  xSemaphoreGive(renderStateMutex);
  if (activeNearbyRequest.sequence == 0) return false;
  // Cursor teardown can fclose an SD handle, including after allocation
  // failure. Keep every cursor operation inside the worker's storage domain.
  power_management::ScopedLock powerLock(power_management::LockDomain::Storage);
  if (replaceCursor) activeNearbyCursor.reset();
  if (generation != activeNearbyRequest.sequence) {
    activeNearbyCursor.reset();
    activeNearbyRequest = {};
    return false;
  }
  if (suspended) {
    pauseNearbySearchOnStorageOwner();
    return false;
  }

  auto shouldCancel = [](void *opaque) {
    const auto *owner = static_cast<const Maps *>(opaque);
    // Preserve watchdog heartbeats and bounded IDLE windows, but a newer frame
    // interrupts only this slice, not the persistent Nearby query generation.
    (void)shouldCancelMapRenderWork();
    return owner->renderWorkerShutdown.load(std::memory_order_acquire) ||
        owner->nearbySearchGeneration.load(std::memory_order_acquire) !=
            owner->activeNearbyRequest.sequence;
  };
  map_nearby_storage::SearchResult result;
  bool complete = false;
  try {
    // The POI index is map data, so a no-card boot answers Unavailable
    // before any cursor can open a file.
    if (!mapFilesAvailable() || nearbyCoverageBlocks.empty()) {
      result.status = map_nearby_storage::Status::Unavailable;
      complete = true;
    } else {
      if (!activeNearbyCursor)
        activeNearbyCursor = std::make_unique<map_nearby_storage::SearchCursor>(
            std::string(vectorMapFolder.c_str()), activeNearbyRequest.rider,
            activeNearbyRequest.selectedMask, activeNearbyRequest.radiusM,
            &nearbyCoverageBlocks);
      complete = activeNearbyCursor->step(shouldCancel, this);
      if (complete) result = activeNearbyCursor->result();
    }
  } catch (const std::bad_alloc &) {
    result.status = map_nearby_storage::Status::ResourceRejected;
    complete = true;
    ESP_LOGE(TAG, "MAP_RESOURCE_REJECTED: Nearby search");
  }
  if (!complete) {
    // Return to the scheduler between every bounded storage/record batch.
    // Render requests take priority on the next iteration, without restarting
    // this query or discarding its nearest-ten frontier.
    xTaskNotifyGive(renderWorkerTaskHandle);
    return true;
  }
  if (xSemaphoreTake(renderStateMutex, portMAX_DELAY) == pdTRUE) {
    if (activeNearbyRequest.sequence ==
        nearbySearchGeneration.load(std::memory_order_acquire)) {
      if (pendingVectorMapActivationValid || pendingStorageControl_ != nullptr)
        result.status = map_nearby_storage::Status::Cancelled;
      if (map_nearby_storage::invalidatesHealth(result.status))
        nearbyPoiIndexHealthy.store(false, std::memory_order_release);
      readyNearbySearch = {activeNearbyRequest.sequence, result};
      readyNearbySearchValid = true;
    }
    xSemaphoreGive(renderStateMutex);
  }
  activeNearbyCursor.reset();
  activeNearbyRequest = {};
  return true;
}

// Caller holds the Storage power domain on the sole map worker. No query file
// may remain open while a control operation renames/removes installed storage.
void Maps::pauseNearbySearchOnStorageOwner() {
  if (activeNearbyRequest.sequence == 0) return;
  if (xSemaphoreTake(renderStateMutex, portMAX_DELAY) == pdTRUE) {
    if (!pendingNearbySearchValid && activeNearbyRequest.sequence ==
        nearbySearchGeneration.load(std::memory_order_acquire)) {
      pendingNearbySearch = activeNearbyRequest;
      pendingNearbySearchValid = true;
    }
    xSemaphoreGive(renderStateMutex);
  }
  activeNearbyCursor.reset();
  activeNearbyRequest = {};
}
#endif

bool Maps::processPendingStorageControl() {
  if (xSemaphoreTake(renderStateMutex, portMAX_DELAY) != pdTRUE)
    return false;
  auto work = pendingStorageControl_;
  void *context = pendingStorageControlContext_;
  const bool deferrable = pendingStorageControlDeferrable_;
  pendingStorageControl_ = nullptr;
  pendingStorageControlContext_ = nullptr;
  pendingStorageControlDeferrable_ = false;
  storageControlStartedAtMs_ = millis();
  xSemaphoreGive(renderStateMutex);
  if (work == nullptr)
    return false;
  power_management::ScopedLock powerLock(power_management::LockDomain::Storage);
#if MAP_POIS_RUNTIME_ENABLED
  pauseNearbySearchOnStorageOwner();
#endif
  runtime_watchdog_diagnostics::notePhase(
      runtime_watchdog_diagnostics::Role::MapRender,
      runtime_watchdog_diagnostics::Phase::MapActivation, 0);
#if DEVICE_REMOTE_DEBUG
  const auto startedAt = millis();
  Serial.printf("COLDSTORAGE begin t=%lu\n", (unsigned long)startedAt);
#endif
  work(context); // Command owns its completion mailbox and failure handling.
#if DEVICE_REMOTE_DEBUG
  Serial.printf("COLDSTORAGE end t=%lu elapsedMs=%lu\n",
                (unsigned long)millis(), (unsigned long)(millis() - startedAt));
#endif
  runtime_watchdog_diagnostics::notePhase(
      runtime_watchdog_diagnostics::Role::MapRender,
      runtime_watchdog_diagnostics::Phase::Waiting, 0);
  // After a background slice, allow the queued camera render to run before
  // checking for another storage slice. Foreground commands keep precedence.
  return !deferrable;
}

bool Maps::requestVectorMapFolderActivation(const std::string &folder) try {
  if (shutdownAdmissionClosed_.load(std::memory_order_acquire)) return false;
  if (!mapFilesAvailable()) return false; // Activation probes map storage.
  std::string ownedFolder = folder; // Allocate before taking the render mutex.
  if (folder.empty())
    return false;
  if (renderWorkerRestartAfterExit.load(std::memory_order_acquire) &&
      !recoverRenderWorkerIfNeeded())
    return false;
  if (renderWorkerTaskHandle == nullptr && !startRenderWorker())
    return false;
  if (renderWorkerShutdown.load(std::memory_order_acquire))
    return false;
  if (renderStateMutex == nullptr ||
      xSemaphoreTake(renderStateMutex, pdMS_TO_TICKS(5)) != pdTRUE)
    return false;
  if (pendingVectorMapActivationValid || completedVectorMapActivationValid) {
    xSemaphoreGive(renderStateMutex);
    return false;
  }

  pendingVectorMapActivation.sequence = ++vectorMapActivationSequence;
  pendingVectorMapActivation.folder.swap(ownedFolder);
  pendingVectorMapActivationValid = true;
  gMapRenderCancellationGeneration.fetch_add(1, std::memory_order_acq_rel);
  renderJobs.requestCancellation();
  if (renderJobs.state() == map_render_job::State::Ready) {
#if FIRMWARE_DIAGNOSTICS
    renderer_diagnostics::noteJobForWindow(
        renderJobs.ready().diagnosticsWindowId,
        renderer_diagnostics::JobEvent::Stale);
#endif
    renderJobs.rejectReadyAsStale();
    discardReadyRenderResult();
  }
  const TaskHandle_t worker = renderWorkerTaskHandle;
  xSemaphoreGive(renderStateMutex);
  if (worker != nullptr)
    xTaskNotifyGive(worker);
  return true;
}

catch (const std::bad_alloc &) { return false; }

bool Maps::takeVectorMapActivationRequest(
    VectorMapActivationRequest &request) {
  if (renderStateMutex == nullptr ||
      xSemaphoreTake(renderStateMutex, portMAX_DELAY) != pdTRUE)
    return false;
  const bool available = pendingVectorMapActivationValid &&
                         !completedVectorMapActivationValid;
  if (available) {
    request = std::move(pendingVectorMapActivation);
    pendingVectorMapActivation = {};
    pendingVectorMapActivationValid = false;
  }
  xSemaphoreGive(renderStateMutex);
  return available;
}

bool Maps::processPendingVectorMapActivation() {
  VectorMapActivationRequest request;
  if (!takeVectorMapActivationRequest(request))
    return false;
  power_management::ScopedLock powerLock(power_management::LockDomain::Storage);
#if MAP_POIS_RUNTIME_ENABLED
  pauseNearbySearchOnStorageOwner();
#endif

  // Control-plane storage work runs on the same sole owner as block rendering,
  // but starts a fresh cooperative token after the render it superseded has
  // quiesced. No SD traversal or block parsing runs in the LVGL loop.
  gMapRenderActiveCancellationGeneration.store(
      gMapRenderCancellationGeneration.load(std::memory_order_acquire),
      std::memory_order_release);
  gMapRenderControlOperation.store(true, std::memory_order_release);
  if (onMapRenderWorkerTask()) {
    runtime_watchdog_diagnostics::notePhase(
        runtime_watchdog_diagnostics::Role::MapRender,
        runtime_watchdog_diagnostics::Phase::MapActivation,
        request.sequence);
  }
  map_probe_diagnostics::Result probe;
  bool loaded = false;
  try {
    // Probe and root switch share one label-font validation; a failed switch
    // reports RootSwitchFailed and keeps the old root.
    probe = activateVectorMapFolderOnStorageOwner(request.folder);
    if (probe.code == map_probe_diagnostics::Code::ResourceRejected &&
        !shouldCancelMapRenderWork())
      probe = activateVectorMapFolderOnStorageOwner(request.folder);
    loaded = probe.loaded();
  } catch (const std::bad_alloc &) {
    loaded = false;
    probe.code = map_probe_diagnostics::Code::ResourceRejected;
    ESP_LOGE(TAG, "MAP_RESOURCE_REJECTED: activation");
  }
  gMapRenderControlOperation.store(false, std::memory_order_release);
  if (onMapRenderWorkerTask()) {
    runtime_watchdog_diagnostics::notePhase(
        runtime_watchdog_diagnostics::Role::MapRender,
        runtime_watchdog_diagnostics::Phase::Waiting,
        request.sequence);
  }

  MAPIO_LOG("MAPIO: activation-ready sequence=%lu loaded=%u root=%s\n",
            (unsigned long)request.sequence, loaded ? 1U : 0U,
            request.folder.c_str());

  if (renderStateMutex != nullptr &&
      xSemaphoreTake(renderStateMutex, portMAX_DELAY) == pdTRUE) {
    completedVectorMapActivation =
        {request.sequence, std::move(request.folder), loaded, probe};
    completedVectorMapActivationValid = true;
    latestRenderRequestValid = false;
    xSemaphoreGive(renderStateMutex);
  }
  ui_scheduler::notify(ui_scheduler::WakeReason::Transfer);
  return true;
}

bool Maps::takeVectorMapFolderActivationResult(
    VectorMapActivationResult &result) {
  if (renderStateMutex == nullptr ||
      xSemaphoreTake(renderStateMutex, 0) != pdTRUE)
    return false;
  if (!completedVectorMapActivationValid) {
    xSemaphoreGive(renderStateMutex);
    return false;
  }
  result.folder = std::move(completedVectorMapActivation.folder);
  result.loaded = completedVectorMapActivation.loaded;
  result.probe = completedVectorMapActivation.probe;
  completedVectorMapActivation = {};
  completedVectorMapActivationValid = false;
  xSemaphoreGive(renderStateMutex);

  if (result.loaded)
    finalizeVectorMapFolderSwitchOnUi();
  else {
    // Enqueuing the control job cancels any render that was using the old
    // storage snapshot.  A failed probe leaves that old root selected, so
    // explicitly request a replacement frame instead of waiting for a later
    // movement/heading threshold to happen to revive the renderer.
    isPosMoved = true;
    redrawMap = true;
  }
  if (renderWorkerTaskHandle != nullptr)
    xTaskNotifyGive(renderWorkerTaskHandle);
  return true;
}

/**
 * @brief Delete map screen and release PSRAM
 *
 */
void Maps::deleteMapScrSprites() {
  // The raster the presenter holds dies with these objects.
  viewPresenter.reset();
  viewPresentationApplied_ = false;
  viewPanSettling_ = false;
  viewExhaustionReported_ = false;
  cancelDragPreview();
  cancelPinchPreview();
  pinchZoomOutBackdrop = {};
  invalidateRollingRasterWindow();

  // The worker owns only raw back-buffer/cache state and may outlive this LVGL
  // screen. Cancel the semantic request without blocking the UI task; stale
  // completion is rejected before publication when the screen is recreated.
  ++projectionEpoch;
  if (renderStateMutex != nullptr &&
      xSemaphoreTake(renderStateMutex, pdMS_TO_TICKS(5)) == pdTRUE) {
    gMapRenderCancellationGeneration.fetch_add(1, std::memory_order_acq_rel);
    renderJobs.requestCancellation();
#if FIRMWARE_DIAGNOSTICS
    if (renderJobs.state() == map_render_job::State::Rendering) {
      renderer_diagnostics::noteJobForWindow(
          renderJobs.active().diagnosticsWindowId,
          renderer_diagnostics::JobEvent::Cancelled);
    } else if (renderJobs.state() == map_render_job::State::Ready) {
      renderer_diagnostics::noteJobForWindow(
          renderJobs.ready().diagnosticsWindowId,
          renderer_diagnostics::JobEvent::Stale);
    }
#endif
    const map_render_job::Version invalidated = renderJobs.invalidate();
    gMapRenderLatestSequence.store(invalidated.sequence,
                                   std::memory_order_release);
    latestRenderRequestValid = false;
    discardReadyRenderResult();
    xSemaphoreGive(renderStateMutex);
  } else {
    // The worker also checks this atomic token between bounded work units. If
    // the mutex is momentarily busy, publication still rejects the obsolete
    // projection epoch before the frame can become visible.
    gMapRenderCancellationGeneration.fetch_add(1, std::memory_order_acq_rel);
    gMapRenderLatestSequence.fetch_add(1, std::memory_order_acq_rel);
  }

  hasVisibleProjection = false;
  publishedMapFrame = false;
  visibleRenderResult.buildingCoverage.reset();
  visibleRenderResult.bakedRoute.reset();
  renderer_diagnostics::noteVisibleRouteMaskBytes(0);
  cameraLag = {};
  cameraEvidence = {};
  lastCameraRequestMs = 0;
  publishedMapFound = false;
  framePublicationPending = false;
  visibleFrameAcceptedAtMs_ = 0;
  framePublication_ = {};
  recoveryPending_ = false;
  lastFramePresentationSignature = 0;
  lastForegroundPresentationSignature = 0;
  mapMessage = {};
  if (positionOverlay)
    lv_obj_delete(positionOverlay);
  positionOverlay = nullptr;
  if (Maps::canvasMap)
    lv_obj_delete(Maps::canvasMap);
  if (Maps::canvasMapTemp)
    lv_obj_delete(Maps::canvasMapTemp);
  if (Maps::canvasForeground)
    lv_obj_delete(Maps::canvasForeground);

  Maps::canvasArrow = nullptr;
  Maps::canvasMap = nullptr;
  Maps::canvasMapTemp = nullptr;
  Maps::canvasForeground = nullptr;
  rollingForegroundReady = false;
}

/**
 * @brief Create map screen
 *
 */
void Maps::createMapScrSprites() {
  if (shutdownAdmissionClosed_.load(std::memory_order_acquire)) return;
  const uint32_t now = millis();
  if (now - surfaceAttemptMs_ < surfaceRetryMs_) return;
  surfaceAttemptMs_ = now;
  surfaceRetryMs_ = surfaceRetryMs_ == 0 ? 500U
                    : surfaceRetryMs_ >= 8000U ? 16000U : surfaceRetryMs_ * 2U;
  ESP_LOGI(TAG, "createMapScrSprites start");

  const uint16_t viewportWidth = Maps::mapScrWidth;
  const uint16_t viewportHeight = Maps::mapScrFull;
  const uint16_t maximumRenderWidth = static_cast<uint16_t>(
      Maps::mapScrWidth + MAP_RENDER_OVERSCAN_PIXELS * 2U);
  const uint16_t maximumRenderHeight = static_cast<uint16_t>(
      Maps::mapScrFull + MAP_RENDER_OVERSCAN_PIXELS * 2U);
  const uint16_t initialRenderHeight = static_cast<uint16_t>(
      viewportHeight + MAP_RENDER_OVERSCAN_PIXELS * 2U);
  const uint32_t frameStride = lv_draw_buf_width_to_stride(
      maximumRenderWidth, LV_COLOR_FORMAT_RGB565);
  const size_t frameBytes =
      static_cast<size_t>(frameStride) * maximumRenderHeight;
  const size_t foregroundBytes =
      rgb565A8BufferSize(Maps::mapScrWidth, Maps::mapScrFull);
  const size_t persistentSurfaceBytes = frameBytes * 2U + foregroundBytes;

  MapSurfaceReservation front(bufMapScreen, bufMapScreenSize, frameBytes);
  MapSurfaceReservation back(bufMapTemp, bufMapTempSize, frameBytes);
  MapSurfaceReservation foreground(bufMapForeground, bufMapForegroundSize,
                                   foregroundBytes);
  if (!front.reserve() || !back.reserve() || !foreground.reserve()) {
    ESP_LOGE(TAG,
             "Map render surfaces unavailable frame=%u foreground=%u total=%u",
             (unsigned)frameBytes, (unsigned)foregroundBytes,
             (unsigned)persistentSurfaceBytes);
    return;
  }

  // These objects are still private to this LVGL turn. Deleting the overlay
  // also deletes its arrow. No old surface has been detached at this point.
  using Object = std::unique_ptr<lv_obj_t, decltype(&lv_obj_delete)>;
  Object map(lv_canvas_create(mapTile), lv_obj_delete);
  if (!map) return;
  Object temp(lv_canvas_create(mapTile), lv_obj_delete);
  if (!temp) return;
  Object layer(lv_canvas_create(mapTile), lv_obj_delete);
  if (!layer) return;
  Object overlay(lv_obj_create(mapTile), lv_obj_delete);
  if (!overlay) return;
  lv_obj_t *arrow = lv_obj_create(overlay.get());
  if (!arrow) return;

  // Recreating LVGL objects is safe while the worker writes the hidden raw
  // back surface: the addresses remain stable and the object stays hidden.
  // Quiesce only when a front/back allocation must actually move. This keeps
  // an ordinary screen transition out of the render job's SD/geometry latency.
  const bool frameStorageMustMove =
      bufMapScreen == nullptr || bufMapScreenSize < frameBytes ||
      bufMapTemp == nullptr || bufMapTempSize < frameBytes;
  const bool workerCanOwnFrameStorage =
      bufMapScreen != nullptr && bufMapTemp != nullptr;
  if (frameStorageMustMove && workerCanOwnFrameStorage &&
      renderWorkerTaskHandle != nullptr &&
      !stopRenderWorker()) {
    ESP_LOGE(TAG, "Map screen creation deferred: render worker owns storage");
    return;
  }
  // A new worker starts with no render request. Only this UI owner can
  // submit its first job, after the complete set is bound below.
  if (!startRenderWorker()) {
    ESP_LOGE(TAG, "Map render worker unavailable");
    return;
  }
  if (canvasMap != nullptr || canvasMapTemp != nullptr ||
      canvasForeground != nullptr || canvasArrow != nullptr) {
    deleteMapScrSprites();
  }

  front.commit();
  back.commit();
  foreground.commit();
  surfaceRetryMs_ = 0;
  memset(bufMapForeground, 0, foregroundBytes);
  invalidateRollingRasterWindow();
  invalidatePinchZoomOutBackdrop();
  viewPresenter.reset();
  viewPresentationApplied_ = false;
  viewPanSettling_ = false;
  viewExhaustionReported_ = false;
  publishedMapFrame = false;
  publishedMapFound = false;
  framePublicationPending = false;
  hasVisibleProjection = false;
  visibleFrameAcceptedAtMs_ = 0;
  framePublication_ = {};
  recoveryPending_ = false;
  lastFramePresentationSignature = 0;
  lastForegroundPresentationSignature = 0;
  ++projectionEpoch;

  Maps::canvasMap = map.release();
  lv_obj_add_flag(Maps::canvasMap, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_add_flag(Maps::canvasMap, LV_OBJ_FLAG_EVENT_BUBBLE);
  lv_obj_add_flag(Maps::canvasMap, LV_OBJ_FLAG_HIDDEN);
  lv_canvas_set_buffer(Maps::canvasMap, bufMapScreen, maximumRenderWidth,
                       initialRenderHeight, LV_COLOR_FORMAT_RGB565);
  lv_obj_center(Maps::canvasMap);

  // This object is always hidden. Its raw storage is exclusively written by
  // the render worker; only the LVGL owner rebinds it after an atomic swap.
  Maps::canvasMapTemp = temp.release();
  lv_obj_add_flag(Maps::canvasMapTemp, LV_OBJ_FLAG_HIDDEN);
  lv_canvas_set_buffer(Maps::canvasMapTemp, bufMapTemp, maximumRenderWidth,
                       initialRenderHeight, LV_COLOR_FORMAT_RGB565);
  lv_obj_center(Maps::canvasMapTemp);

  Maps::canvasForeground = layer.release();
  lv_obj_add_flag(Maps::canvasForeground, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_add_flag(Maps::canvasForeground, LV_OBJ_FLAG_EVENT_BUBBLE);
  lv_obj_add_flag(Maps::canvasForeground, LV_OBJ_FLAG_HIDDEN);
  bindMapForegroundCanvas(Maps::canvasForeground, viewportWidth,
                          viewportHeight);
  lv_obj_center(Maps::canvasForeground);

  // Move position markers together when the raster stack changes. The arrow
  // is the first child, so every friend badge stays above it.
  positionOverlay = overlay.release();
  lv_obj_remove_style_all(positionOverlay);
  lv_obj_set_size(positionOverlay, lv_pct(100), lv_pct(100));
  lv_obj_remove_flag(positionOverlay, static_cast<lv_obj_flag_t>(
      LV_OBJ_FLAG_CLICKABLE | LV_OBJ_FLAG_SCROLLABLE));
  lv_obj_add_flag(positionOverlay, LV_OBJ_FLAG_EVENT_BUBBLE);
  Maps::canvasArrow = arrow;
  lv_obj_remove_style_all(Maps::canvasArrow);
  lv_obj_add_flag(Maps::canvasArrow, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_add_flag(Maps::canvasArrow, LV_OBJ_FLAG_EVENT_BUBBLE);
  lv_obj_add_flag(Maps::canvasArrow, LV_OBJ_FLAG_HIDDEN);
  lv_obj_add_event_cb(Maps::canvasArrow, drawCurrentPositionMarker,
                      LV_EVENT_DRAW_MAIN, nullptr);
  updateCurrentPositionMarker(Maps::canvasArrow, 0.0, true);
  raiseMapLayer(Maps::canvasMap);
  raiseMapLayer(Maps::canvasMapTemp);
  raiseMapLayer(Maps::canvasForeground);
  raiseMapLayer(positionOverlay);

  isPosMoved = true;
  redrawMap = true;
  ESP_LOGI(TAG,
           "Map render surfaces front=%u back=%u foreground=%u total=%u "
           "psramFree=%u psramLargest=%u",
           (unsigned)frameBytes, (unsigned)frameBytes,
           (unsigned)foregroundBytes, (unsigned)persistentSurfaceBytes,
           (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM),
           (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM));
  ESP_LOGI(TAG, "createMapScrSprites done");
}

bool Maps::shouldUseRollingRasterWindow(uint8_t requestedZoom) const {
  (void)requestedZoom;
  // The previous rolling raster synchronously loaded/rendered cells from the
  // LVGL task and shared the worker back buffer. Render-ahead overscan now
  // provides motion margin without violating ownership.
  return false;
}

uint64_t Maps::rollingRasterSignature() const {
  const ScreenMapRenderSettings &style = currentMapStyleSettings();
  uint64_t signature = 1469598103934665603ULL;
  auto mix = [&signature](uint64_t value) {
    signature ^= value;
    signature *= 1099511628211ULL;
  };
  mix(style.minPolygonSize);
  mix(style.detailLevel);
  mix(style.streetLineWidth);
  mix(style.zoomLevel);
  mix(style.visibilityMask);
  mix(static_cast<uint8_t>(rotationMode));
  return signature;
}

bool Maps::rollingRasterCompatible(uint8_t requestedZoom,
                                   uint16_t viewportWidth,
                                   uint16_t viewportHeight,
                                   uint64_t signature) const {
  const auto layout = map_raster_window::layoutForZoom(
      requestedZoom, map_transform::kMaximumRuntimeZoom);
  return rollingRasterWindow.valid &&
         rollingRasterWindow.zoom == requestedZoom &&
         rollingRasterWindow.gridRadius == layout.radius &&
         rollingRasterWindow.gridSpan == layout.span &&
         rollingRasterWindow.tileWidth == layout.cellExtent &&
         rollingRasterWindow.tileHeight == layout.cellExtent &&
         rollingRasterWindow.viewportWidth == viewportWidth &&
         rollingRasterWindow.viewportHeight == viewportHeight &&
         rollingRasterWindow.signature == signature &&
         map_raster_window::rotationIsCompatible(
             rollingRasterWindow.rotation, Maps::rotationRad);
}

void Maps::hideRollingForeground() {
  if (Maps::canvasForeground != nullptr)
    lv_obj_add_flag(Maps::canvasForeground, LV_OBJ_FLAG_HIDDEN);
}

void Maps::restoreRollingForeground() {
  if (rollingForegroundReady && Maps::canvasForeground != nullptr)
    lv_obj_clear_flag(Maps::canvasForeground, LV_OBJ_FLAG_HIDDEN);
}

void Maps::invalidateRollingRasterWindow() {
  rollingRasterWindow = {};
  rollingForegroundReady = false;
  hideRollingForeground();
}

double Maps::visibleMapRotation() const {
  // Course-up headings can move within the five-degree raster reuse window.
  // Coordinate interactions must use the rotation of the pixels currently on
  // screen until a replacement raster has been completed.
  if (rollingRasterWindow.valid && isMapScreenActive())
    return rollingRasterWindow.rotation;
  return Maps::rotationRad;
}

bool Maps::renderRollingRasterCell(double rasterOriginX,
                                   double rasterOriginY,
                                   int32_t cellOffsetX,
                                   int32_t cellOffsetY,
                                   uint8_t requestedZoom, double rotation,
                                   uint8_t scratchIndex,
                                   size_t scratchBaseOffset,
                                   bool preserveVisibleState,
                                   bool *mapFoundOut) {
  if (Maps::canvasMapTemp == nullptr || bufMapTemp == nullptr ||
      scratchIndex >= map_raster_window::kScratchTileCount ||
      scratchIndex >= rollingRasterWindow.gridSpan ||
      rollingRasterWindow.tileWidth == 0 ||
      rollingRasterWindow.tileHeight == 0) {
    return false;
  }

  const uint16_t tileWidth = rollingRasterWindow.tileWidth;
  const uint16_t tileHeight = rollingRasterWindow.tileHeight;
  const uint32_t tileStride =
      lv_draw_buf_width_to_stride(tileWidth, LV_COLOR_FORMAT_RGB565);
  const size_t tileSize = tileStride * tileHeight;
  const size_t scratchOffset =
      scratchBaseOffset + (tileSize * scratchIndex);
  if (scratchOffset + tileSize > bufMapTempSize) {
    ESP_LOGE(TAG, "Rolling raster scratch overflow index=%u need=%u have=%u",
             (unsigned)scratchIndex, (unsigned)(scratchOffset + tileSize),
             (unsigned)bufMapTempSize);
    return false;
  }

  const bool previousMapFound =
      Maps::isMapFound.load(std::memory_order_acquire);
  const tileBounds previousBounds = Maps::totalBounds;
  const uint16_t previousWptX = Maps::wptPosX;
  const uint16_t previousWptY = Maps::wptPosY;
  const ViewPort previousViewPort = Maps::viewPort;
  auto restoreVisibleState = [&]() {
    if (!preserveVisibleState)
      return;
    Maps::isMapFound = previousMapFound;
    Maps::totalBounds = previousBounds;
    Maps::wptPosX = previousWptX;
    Maps::wptPosY = previousWptY;
    Maps::viewPort = previousViewPort;
  };

  void *scratch = static_cast<uint8_t *>(bufMapTemp) + scratchOffset;
  lv_canvas_set_buffer(Maps::canvasMapTemp, scratch, tileWidth, tileHeight,
                       LV_COLOR_FORMAT_RGB565);

  ViewPort cellViewPort;
  cellViewPort.zoom = requestedZoom;
  const auto worldDelta = map_transform::screenToWorld(
      {static_cast<double>(cellOffsetX), static_cast<double>(cellOffsetY)},
      requestedZoom, rotation);
  const double centerX = rasterOriginX + worldDelta.x;
  const double centerY = rasterOriginY + worldDelta.y;
  cellViewPort.setCenterForCanvas(centerX, centerY, tileWidth, tileHeight,
                                  rotation);
  cellViewPort.rasterOriginX = rasterOriginX;
  cellViewPort.rasterOriginY = rasterOriginY;
  cellViewPort.rasterCellOffsetX = cellOffsetX;
  cellViewPort.rasterCellOffsetY = cellOffsetY;
  const auto cellProjection = makeMapProjection(
      cellViewPort.rasterOriginX, cellViewPort.rasterOriginY,
      cellViewPort.rasterCellOffsetX, cellViewPort.rasterCellOffsetY,
      requestedZoom, rotation, tileWidth, tileHeight,
      map_projection::Mode::Flat);
  if (!Maps::getMapBlocks(cellViewPort.bbox, Maps::memCache) ||
      !Maps::readVectorMap(cellViewPort, Maps::memCache,
                           Maps::canvasMapTemp, requestedZoom, rotation,
                           cellProjection, false)) {
    restoreVisibleState();
    return false;
  }

  if (shouldCancelMapRenderWork()) {
    restoreVisibleState();
    return false;
  }

  if (mapFoundOut != nullptr)
    *mapFoundOut = Maps::isMapFound.load(std::memory_order_acquire);
  restoreVisibleState();
  return true;
}

bool Maps::preserveVisibleFrameForRollingBuild(uint16_t viewportWidth,
                                               uint16_t viewportHeight,
                                               size_t &scratchBaseOffset) {
  scratchBaseOffset = 0;
  if (Maps::canvasMap == nullptr || bufMapTemp == nullptr)
    return false;

  lv_obj_update_layout(Maps::canvasMap);
  lv_obj_update_layout(mapTile);
  const lv_draw_buf_t *source = lv_canvas_get_draw_buf(Maps::canvasMap);
  if (source == nullptr || source->data == nullptr ||
      source->header.cf != LV_COLOR_FORMAT_RGB565) {
    ESP_LOGE(TAG, "Rolling raster could not snapshot the visible map frame");
    return false;
  }

  const uint32_t snapshotStride = lv_draw_buf_width_to_stride(
      viewportWidth, LV_COLOR_FORMAT_RGB565);
  const size_t snapshotSize = snapshotStride * viewportHeight;
  const uint32_t tileStride = lv_draw_buf_width_to_stride(
      rollingRasterWindow.tileWidth, LV_COLOR_FORMAT_RGB565);
  const size_t tileSize = tileStride * rollingRasterWindow.tileHeight;
  if (snapshotSize + tileSize > bufMapTempSize) {
    ESP_LOGE(TAG,
             "Rolling raster snapshot needs %u bytes plus tile=%u, "
             "scratch=%u",
             (unsigned)snapshotSize, (unsigned)tileSize,
             (unsigned)bufMapTempSize);
    return false;
  }

  lv_area_t canvasArea;
  lv_area_t containerArea;
  lv_obj_get_coords(Maps::canvasMap, &canvasArea);
  lv_obj_get_coords(mapTile, &containerArea);
  const int32_t viewportScreenX =
      containerArea.x1 + gui_layout::centeredViewportOrigin(
                             lv_obj_get_width(mapTile), viewportWidth);
  const int32_t viewportScreenY =
      containerArea.y1 + gui_layout::centeredViewportOrigin(
                             lv_obj_get_height(mapTile), viewportHeight);
  const int32_t sourceOriginX = viewportScreenX - canvasArea.x1;
  const int32_t sourceOriginY = viewportScreenY - canvasArea.y1;
  const int32_t sourceWidth = source->header.w;
  const int32_t sourceHeight = source->header.h;

  auto *snapshot = static_cast<uint8_t *>(bufMapTemp);
  const auto *sourceBytes = static_cast<const uint8_t *>(source->data);
  const bool alreadySnapshot =
      sourceBytes == snapshot && sourceOriginX == 0 && sourceOriginY == 0 &&
      sourceWidth == viewportWidth && sourceHeight == viewportHeight &&
      source->header.stride == snapshotStride;
  if (!alreadySnapshot) {
    memset(snapshot, 0, snapshotSize);
    const int32_t destinationX = std::max<int32_t>(0, -sourceOriginX);
    const int32_t destinationY = std::max<int32_t>(0, -sourceOriginY);
    const int32_t clippedSourceX = std::max<int32_t>(0, sourceOriginX);
    const int32_t clippedSourceY = std::max<int32_t>(0, sourceOriginY);
    const int32_t copyWidth = std::min<int32_t>(
        viewportWidth - destinationX, sourceWidth - clippedSourceX);
    const int32_t copyHeight = std::min<int32_t>(
        viewportHeight - destinationY, sourceHeight - clippedSourceY);
    if (copyWidth > 0 && copyHeight > 0) {
      const size_t copyBytes =
          static_cast<size_t>(copyWidth) * sizeof(uint16_t);
      for (int32_t y = 0; y < copyHeight; ++y) {
        memcpy(snapshot +
                   (static_cast<size_t>(destinationY + y) * snapshotStride) +
                   (static_cast<size_t>(destinationX) * sizeof(uint16_t)),
               sourceBytes +
                   (static_cast<size_t>(clippedSourceY + y) *
                    source->header.stride) +
                   (static_cast<size_t>(clippedSourceX) * sizeof(uint16_t)),
               copyBytes);
      }
    }
  }

  // Keep this complete viewport-sized snapshot on screen while bufMapScreen
  // is rebuilt cell by cell. A touch can interrupt that work without exposing
  // a partially populated rolling grid.
  lv_anim_delete(Maps::canvasMap, setPinchCanvasScale);
  lv_image_set_scale(Maps::canvasMap, LV_SCALE_NONE);
  lv_image_set_pivot(Maps::canvasMap, 0, 0);
  lv_canvas_set_buffer(Maps::canvasMap, snapshot, viewportWidth,
                       viewportHeight, LV_COLOR_FORMAT_RGB565);
  lv_obj_center(Maps::canvasMap);
  lv_obj_invalidate(Maps::canvasMap);
  scratchBaseOffset = snapshotSize;
  return true;
}

void Maps::restoreVisibleFrameAfterRollingBuildFailure(
    uint16_t viewportWidth, uint16_t viewportHeight) {
  if (Maps::canvasMap == nullptr || Maps::canvasMapTemp == nullptr ||
      bufMapScreen == nullptr || bufMapTemp == nullptr)
    return;
  const uint32_t stride = lv_draw_buf_width_to_stride(
      viewportWidth, LV_COLOR_FORMAT_RGB565);
  const size_t frameSize = stride * viewportHeight;
  if (frameSize > bufMapScreenSize || frameSize > bufMapTempSize)
    return;

  memcpy(bufMapScreen, bufMapTemp, frameSize);
  lv_canvas_set_buffer(Maps::canvasMap, bufMapScreen, viewportWidth,
                       viewportHeight, LV_COLOR_FORMAT_RGB565);
  lv_obj_center(Maps::canvasMap);
  lv_canvas_set_buffer(Maps::canvasMapTemp, bufMapTemp, viewportWidth,
                       viewportHeight, LV_COLOR_FORMAT_RGB565);
  lv_obj_center(Maps::canvasMapTemp);
  lv_obj_add_flag(Maps::canvasMapTemp, LV_OBJ_FLAG_HIDDEN);
  lv_obj_invalidate(Maps::canvasMap);
}

void Maps::copyScratchCellToGrid(uint8_t scratchIndex, uint8_t column,
                                 uint8_t row, size_t scratchBaseOffset) {
  const uint16_t tileWidth = rollingRasterWindow.tileWidth;
  const uint16_t tileHeight = rollingRasterWindow.tileHeight;
  const auto grid = map_raster_window::gridExtent(
      tileWidth, tileHeight, rollingRasterWindow.gridSpan);
  const uint32_t gridStride =
      lv_draw_buf_width_to_stride(grid.width, LV_COLOR_FORMAT_RGB565);
  const uint32_t tileStride =
      lv_draw_buf_width_to_stride(tileWidth, LV_COLOR_FORMAT_RGB565);
  const size_t tileSize = tileStride * tileHeight;
  const size_t rowBytes = static_cast<size_t>(tileWidth) * sizeof(uint16_t);
  auto *gridBytes = static_cast<uint8_t *>(bufMapScreen);
  const auto *scratch = static_cast<const uint8_t *>(bufMapTemp) +
                        scratchBaseOffset + (tileSize * scratchIndex);
  for (uint16_t y = 0; y < tileHeight; ++y) {
    uint8_t *destination =
        gridBytes + (static_cast<size_t>(row * tileHeight + y) * gridStride) +
        (static_cast<size_t>(column) * rowBytes);
    memcpy(destination, scratch + (static_cast<size_t>(y) * tileStride),
           rowBytes);
  }
}

void Maps::bindRollingRasterCanvas() {
  if (Maps::canvasMap == nullptr)
    return;
  const auto grid = map_raster_window::gridExtent(
      rollingRasterWindow.tileWidth, rollingRasterWindow.tileHeight,
      rollingRasterWindow.gridSpan);
  lv_canvas_set_buffer(Maps::canvasMap, bufMapScreen, grid.width, grid.height,
                       LV_COLOR_FORMAT_RGB565);
  lv_obj_center(Maps::canvasMap);
  lv_obj_add_flag(Maps::canvasMapTemp, LV_OBJ_FLAG_HIDDEN);
}

void Maps::updateVisibleVectorViewport() {
  if (!rollingRasterWindow.valid)
    return;
  Maps::viewPort.zoom = rollingRasterWindow.zoom;
  Maps::viewPort.setCenterForCanvas(
      Maps::point, rollingRasterWindow.viewportWidth,
      rollingRasterWindow.viewportHeight, rollingRasterWindow.rotation);
  Maps::totalBounds.lat_min = Maps::mercatorY2lat(Maps::viewPort.bbox.min.y);
  Maps::totalBounds.lat_max = Maps::mercatorY2lat(Maps::viewPort.bbox.max.y);
  Maps::totalBounds.lon_min = Maps::mercatorX2lon(Maps::viewPort.bbox.min.x);
  Maps::totalBounds.lon_max = Maps::mercatorX2lon(Maps::viewPort.bbox.max.x);
}

bool Maps::renderRollingForeground() {
  if (!rollingRasterWindow.valid || Maps::canvasForeground == nullptr ||
      bufMapForeground == nullptr) {
    rollingForegroundReady = false;
    hideRollingForeground();
    return false;
  }

  const uint16_t width = rollingRasterWindow.viewportWidth;
  const uint16_t height = rollingRasterWindow.viewportHeight;
  const size_t requiredSize = rgb565A8BufferSize(width, height);
  if (width == 0 || height == 0 ||
      !ensureMapForegroundBuffer(width, height) ||
      requiredSize > bufMapForegroundSize) {
    rollingForegroundReady = false;
    hideRollingForeground();
    return false;
  }

  memset(bufMapForeground, 0, requiredSize);
  lv_anim_delete(Maps::canvasForeground, setPinchCanvasScale);
  lv_image_set_scale(Maps::canvasForeground, LV_SCALE_NONE);
  lv_image_set_pivot(Maps::canvasForeground, 0, 0);
  bindMapForegroundCanvas(Maps::canvasForeground, width, height);
  lv_obj_center(Maps::canvasForeground);

  const ScreenMapRenderSettings &style = currentMapStyleSettings();
  if ((style.labelDensity != 0 &&
       streetLabelFontHealthy.load(std::memory_order_acquire)) ||
      (style.visibilityMask & map_profile_protocol::VISIBILITY_CONTOURS)) {
    if (!Maps::getMapBlocks(Maps::viewPort.bbox, Maps::memCache) ||
        !drawStreetLabels(Maps::viewPort, Maps::memCache,
                          Maps::canvasForeground, rollingRasterWindow.zoom,
                          rollingRasterWindow.rotation, style)) {
      rollingForegroundReady = false;
      hideRollingForeground();
      return false;
    }
  }

  const auto foregroundProjection = makeMapProjection(
      Maps::viewPort.rasterOriginX, Maps::viewPort.rasterOriginY,
      Maps::viewPort.rasterCellOffsetX, Maps::viewPort.rasterCellOffsetY,
      rollingRasterWindow.zoom, rollingRasterWindow.rotation, width, height,
      map_projection::Mode::Flat);
  if (routeOverlay.hasRoute() && isRouteOverlayVisible(mapRenderSettings)) {
    const bool referenceTrackDrawn =
        routeOverlay.drawRoute(Maps::canvasForeground, foregroundProjection);
    lv_draw_buf_t *drawBuffer =
        lv_canvas_get_draw_buf(Maps::canvasForeground);
    if (drawBuffer != nullptr && drawBuffer->data != nullptr &&
        drawBuffer->header.cf == LV_COLOR_FORMAT_RGB565A8) {
      const uint32_t colorStride =
          drawBuffer->header.stride / sizeof(uint16_t);
      auto *colors = reinterpret_cast<uint16_t *>(drawBuffer->data);
      auto *alpha = static_cast<uint8_t *>(drawBuffer->data) +
                    static_cast<size_t>(drawBuffer->header.stride) * height;
      map_label_rasterizer::makeColorOpaque(
          colors, alpha, width, height, colorStride, colorStride,
          navigation_visual_style::ROUTE_BLUE_RGB565);
      // A second full pass only when a reference track was drawn this frame
      // (never in builds without RTK1, where drawRoute always returns false).
      if constexpr (navigation_visual_style::REFERENCE_TRACK_RGB565 !=
                    navigation_visual_style::ROUTE_BLUE_RGB565) {
        if (referenceTrackDrawn)
          map_label_rasterizer::makeColorOpaque(
              colors, alpha, width, height, colorStride, colorStride,
              navigation_visual_style::REFERENCE_TRACK_RGB565);
      }
    }
  }

  rollingForegroundReady = true;
  lv_obj_clear_flag(Maps::canvasForeground, LV_OBJ_FLAG_HIDDEN);
  lv_obj_invalidate(Maps::canvasForeground);
  if (Maps::canvasArrow != nullptr)
    raiseMapLayer(positionOverlay);
  return true;
}

map_transform::PixelOffset
Maps::rollingRasterCenterOffset(Point32 center) const {
  return map_transform::rasterCellPixel(
      {static_cast<double>(center.x), static_cast<double>(center.y)},
      {rollingRasterWindow.phaseOriginX,
       rollingRasterWindow.phaseOriginY},
      {rollingRasterWindow.originPhaseOffsetX,
       rollingRasterWindow.originPhaseOffsetY},
      rollingRasterWindow.zoom, rollingRasterWindow.rotation);
}

void Maps::positionRollingRasterCanvas(Point32 center) {
  if (!rollingRasterWindow.valid || Maps::canvasMap == nullptr)
    return;
  const auto centerOffset = rollingRasterCenterOffset(center);
  lv_obj_center(Maps::canvasMap);
  lv_obj_set_pos(Maps::canvasMap, -centerOffset.x, -centerOffset.y);
  lv_obj_invalidate(Maps::canvasMap);
}

bool Maps::buildRollingRasterWindow(uint8_t requestedZoom,
                                    uint16_t viewportWidth,
                                    uint16_t viewportHeight,
                                    uint64_t signature) {
  const uint32_t buildStartMs = millis();
  rollingRasterWindow.valid = false;
  rollingRasterWindow.zoom = requestedZoom;
  const auto layout = map_raster_window::layoutForZoom(
      requestedZoom, map_transform::kMaximumRuntimeZoom);
  rollingRasterWindow.gridRadius = layout.radius;
  rollingRasterWindow.gridSpan = layout.span;
  rollingRasterWindow.tileWidth = layout.cellExtent;
  rollingRasterWindow.tileHeight = layout.cellExtent;
  rollingRasterWindow.viewportWidth = viewportWidth;
  rollingRasterWindow.viewportHeight = viewportHeight;
  rollingRasterWindow.rotation = Maps::rotationRad;
  rollingRasterWindow.phaseOriginX = Maps::point.x;
  rollingRasterWindow.phaseOriginY = Maps::point.y;
  rollingRasterWindow.originPhaseOffsetX = 0;
  rollingRasterWindow.originPhaseOffsetY = 0;
  rollingRasterWindow.signature = signature;

  const uint16_t tileWidth = rollingRasterWindow.tileWidth;
  const uint16_t tileHeight = rollingRasterWindow.tileHeight;
  const auto grid = map_raster_window::gridExtent(
      tileWidth, tileHeight, rollingRasterWindow.gridSpan);
  const uint32_t gridStride =
      lv_draw_buf_width_to_stride(grid.width, LV_COLOR_FORMAT_RGB565);
  const size_t gridSize = gridStride * grid.height;
  size_t scratchBaseOffset = 0;
  if (!preserveVisibleFrameForRollingBuild(viewportWidth, viewportHeight,
                                           scratchBaseOffset)) {
    return false;
  }
  // The previous complete frame now lives in scratch, so growing the front
  // allocation can safely release its old viewport-sized storage. Drop the
  // reloadable vector cache first to coalesce PSRAM if this upgrade happens
  // after the device has spent time on other map screens.
  if (bufMapScreenSize < gridSize)
    dropCachedBlocks();
  if (!ensureMapScreenBuffer(gridSize)) {
    restoreVisibleFrameAfterRollingBuildFailure(viewportWidth,
                                                viewportHeight);
    return false;
  }

  bool centerMapFound = false;
  for (uint8_t row = 0; row < rollingRasterWindow.gridSpan; ++row) {
    for (uint8_t column = 0; column < rollingRasterWindow.gridSpan; ++column) {
      const int8_t cellX = static_cast<int8_t>(column) -
                           rollingRasterWindow.gridRadius;
      const int8_t cellY =
          static_cast<int8_t>(row) - rollingRasterWindow.gridRadius;
      const int32_t cellOffsetX = static_cast<int32_t>(cellX) * tileWidth;
      const int32_t cellOffsetY = static_cast<int32_t>(cellY) * tileHeight;
      bool cellMapFound = false;
      if (!renderRollingRasterCell(
              rollingRasterWindow.phaseOriginX,
              rollingRasterWindow.phaseOriginY,
              cellOffsetX, cellOffsetY, requestedZoom, Maps::rotationRad, 0,
              scratchBaseOffset, true,
              &cellMapFound)) {
        ESP_LOGI(TAG, "Rolling raster build interrupted at cell %d,%d", cellX,
                 cellY);
        restoreVisibleFrameAfterRollingBuildFailure(viewportWidth,
                                                    viewportHeight);
        return false;
      }
      if (cellX == 0 && cellY == 0)
        centerMapFound = cellMapFound;
      copyScratchCellToGrid(0, column, row, scratchBaseOffset);
    }
  }

  rollingRasterWindow.valid = true;
  Maps::isMapFound = centerMapFound;
  bindRollingRasterCanvas();
  updateVisibleVectorViewport();
  positionRollingRasterCanvas(Maps::point);
  ESP_LOGI(TAG,
           "Rolling raster ready: zoom=%u cells=%ux%u cell=%ux%u "
           "viewport=%ux%u grid=%ux%u center=(%d,%d) elapsedMs=%lu "
           "freePsram=%u",
           (unsigned)requestedZoom, (unsigned)rollingRasterWindow.gridSpan,
           (unsigned)rollingRasterWindow.gridSpan,
           (unsigned)tileWidth, (unsigned)tileHeight,
           (unsigned)viewportWidth, (unsigned)viewportHeight,
           (unsigned)grid.width, (unsigned)grid.height, Maps::point.x,
           Maps::point.y, (unsigned long)(millis() - buildStartMs),
           (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM));
  return true;
}

bool Maps::shiftGridPixelsHorizontal(int8_t direction) {
  const uint16_t tileWidth = rollingRasterWindow.tileWidth;
  const uint16_t tileHeight = rollingRasterWindow.tileHeight;
  const auto grid = map_raster_window::gridExtent(
      tileWidth, tileHeight, rollingRasterWindow.gridSpan);
  const uint32_t gridStride =
      lv_draw_buf_width_to_stride(grid.width, LV_COLOR_FORMAT_RGB565);
  const uint32_t tileStride =
      lv_draw_buf_width_to_stride(tileWidth, LV_COLOR_FORMAT_RGB565);
  if (gridStride != static_cast<uint32_t>(grid.width) * sizeof(uint16_t) ||
      tileStride != static_cast<uint32_t>(tileWidth) * sizeof(uint16_t)) {
    ESP_LOGE(TAG, "Rolling raster requires packed RGB565 buffers");
    return false;
  }
  map_raster_window::shiftPixelsHorizontal(
      static_cast<uint16_t *>(bufMapScreen),
      static_cast<const uint16_t *>(bufMapTemp), tileWidth, tileHeight,
      direction, rollingRasterWindow.gridSpan);
  return true;
}

bool Maps::shiftGridPixelsVertical(int8_t direction) {
  const uint16_t tileWidth = rollingRasterWindow.tileWidth;
  const uint16_t tileHeight = rollingRasterWindow.tileHeight;
  const auto grid = map_raster_window::gridExtent(
      tileWidth, tileHeight, rollingRasterWindow.gridSpan);
  const uint32_t gridStride =
      lv_draw_buf_width_to_stride(grid.width, LV_COLOR_FORMAT_RGB565);
  const uint32_t tileStride =
      lv_draw_buf_width_to_stride(tileWidth, LV_COLOR_FORMAT_RGB565);
  if (gridStride != static_cast<uint32_t>(grid.width) * sizeof(uint16_t) ||
      tileStride != static_cast<uint32_t>(tileWidth) * sizeof(uint16_t)) {
    ESP_LOGE(TAG, "Rolling raster requires packed RGB565 buffers");
    return false;
  }
  map_raster_window::shiftPixelsVertical(
      static_cast<uint16_t *>(bufMapScreen),
      static_cast<const uint16_t *>(bufMapTemp), tileWidth, tileHeight,
      direction, rollingRasterWindow.gridSpan);
  return true;
}

bool Maps::shiftRollingRasterWindow(int8_t directionX, int8_t directionY) {
  if (!rollingRasterWindow.valid ||
      ((directionX == 0) == (directionY == 0))) {
    return false;
  }
  const uint32_t shiftStartMs = millis();

  const int32_t targetOriginPhaseOffsetX =
      rollingRasterWindow.originPhaseOffsetX +
      (static_cast<int32_t>(directionX) * rollingRasterWindow.tileWidth);
  const int32_t targetOriginPhaseOffsetY =
      rollingRasterWindow.originPhaseOffsetY +
      (static_cast<int32_t>(directionY) * rollingRasterWindow.tileHeight);
  const auto targetOriginDelta = map_transform::screenToWorld(
      {static_cast<double>(targetOriginPhaseOffsetX),
       static_cast<double>(targetOriginPhaseOffsetY)},
      rollingRasterWindow.zoom, rollingRasterWindow.rotation);
  const double targetOriginX =
      rollingRasterWindow.phaseOriginX + targetOriginDelta.x;
  const double targetOriginY =
      rollingRasterWindow.phaseOriginY + targetOriginDelta.y;

  for (uint8_t index = 0; index < rollingRasterWindow.gridSpan; ++index) {
    const int8_t crossCell = static_cast<int8_t>(index) -
                             rollingRasterWindow.gridRadius;
    // targetOrigin is already one cell beyond the old origin. The replacement
    // row/column must therefore be the outermost cell around the *new* origin
    // (one cell beyond the old edge), not the old edge itself. Re-rendering
    // that old edge here duplicates map content after the pixel shift.
    const int8_t cellX =
        directionX != 0
            ? map_raster_window::replacementCellOffset(
                  directionX, rollingRasterWindow.gridRadius)
            : crossCell;
    const int8_t cellY =
        directionY != 0
            ? map_raster_window::replacementCellOffset(
                  directionY, rollingRasterWindow.gridRadius)
            : crossCell;
    const int32_t cellPhaseOffsetX =
        targetOriginPhaseOffsetX +
        (static_cast<int32_t>(cellX) * rollingRasterWindow.tileWidth);
    const int32_t cellPhaseOffsetY =
        targetOriginPhaseOffsetY +
        (static_cast<int32_t>(cellY) * rollingRasterWindow.tileHeight);
    if (!renderRollingRasterCell(rollingRasterWindow.phaseOriginX,
                                 rollingRasterWindow.phaseOriginY,
                                 cellPhaseOffsetX, cellPhaseOffsetY,
                                 rollingRasterWindow.zoom,
                                 rollingRasterWindow.rotation, index, 0,
                                 true)) {
      ESP_LOGI(TAG, "Rolling raster shift interrupted direction=%d,%d",
               directionX, directionY);
      return false;
    }
  }

  const bool shifted = directionX != 0
                           ? shiftGridPixelsHorizontal(directionX)
                           : shiftGridPixelsVertical(directionY);
  if (!shifted)
    return false;
  rollingRasterWindow.originPhaseOffsetX = targetOriginPhaseOffsetX;
  rollingRasterWindow.originPhaseOffsetY = targetOriginPhaseOffsetY;
  // Each completed edge is a consistency checkpoint. A following axis may be
  // interrupted by a new touch, so the live canvas must already use this origin.
  updateVisibleVectorViewport();
  positionRollingRasterCanvas(Maps::point);
  ESP_LOGI(TAG,
           "Rolling raster shifted direction=%d,%d elapsedMs=%lu "
           "origin=(%.0f,%.0f)",
           directionX, directionY,
           (unsigned long)(millis() - shiftStartMs), targetOriginX,
           targetOriginY);
  return true;
}

bool Maps::settleRollingRasterWindow() {
  if (!rollingRasterWindow.valid)
    return false;

  auto centerOffset = rollingRasterCenterOffset(Maps::point);
  if (!map_raster_window::centerIsCovered(
          centerOffset.x, centerOffset.y,
          rollingRasterWindow.viewportWidth,
          rollingRasterWindow.viewportHeight,
          rollingRasterWindow.tileWidth, rollingRasterWindow.tileHeight,
          rollingRasterWindow.gridSpan)) {
    return buildRollingRasterWindow(
        rollingRasterWindow.zoom, rollingRasterWindow.viewportWidth,
        rollingRasterWindow.viewportHeight, rollingRasterWindow.signature);
  }

  for (uint8_t step = 0; step < rollingRasterWindow.gridRadius; ++step) {
    const int8_t directionX = map_raster_window::recycleDirection(
        centerOffset.x, rollingRasterWindow.tileWidth);
    if (directionX == 0)
      break;
    if (!shiftRollingRasterWindow(directionX, 0))
      return false;
    centerOffset = rollingRasterCenterOffset(Maps::point);
  }

  centerOffset = rollingRasterCenterOffset(Maps::point);
  for (uint8_t step = 0; step < rollingRasterWindow.gridRadius; ++step) {
    const int8_t directionY = map_raster_window::recycleDirection(
        centerOffset.y, rollingRasterWindow.tileHeight);
    if (directionY == 0)
      break;
    if (!shiftRollingRasterWindow(0, directionY))
      return false;
    centerOffset = rollingRasterCenterOffset(Maps::point);
  }

  bindRollingRasterCanvas();
  updateVisibleVectorViewport();
  positionRollingRasterCanvas(Maps::point);
  return true;
}

bool Maps::hasPinchZoomOutBackdrop(uint8_t baseZoom) const {
  (void)baseZoom;
  return false;
}

void Maps::invalidatePinchZoomOutBackdrop() {
  pinchZoomOutBackdrop = {};
  dragPresentation.hasBackdrop = false;
  if (Maps::canvasMapTemp == nullptr)
    return;
  lv_anim_delete(Maps::canvasMapTemp, setPinchCanvasScale);
  lv_image_set_scale(Maps::canvasMapTemp, LV_SCALE_NONE);
  lv_image_set_pivot(Maps::canvasMapTemp, 0, 0);
  lv_obj_add_flag(Maps::canvasMapTemp, LV_OBJ_FLAG_HIDDEN);
}

bool Maps::preparePinchZoomOutBackdrop(uint8_t baseZoom) {
  (void)baseZoom;
  // A second synchronous vector render into the worker-owned back buffer is
  // forbidden. Pinch preview scales the last complete front frame; release
  // submits a normal latest-wins render at the target zoom.
  return false;
}

void Maps::applyDragPreviewOffset(map_drag_preview::Offset offset) {
  map_drag_preview::Offset presented = offset;
  if (dragPresentation.waitsForRollingRaster) {
    // The first preload after a zoom change may have been interrupted by this
    // touch. Keep the last complete viewport fixed until the rolling window
    // is ready; moving that exact-size snapshot would expose empty pixels.
    presented = {};
  } else if (dragPresentation.usesRollingRaster &&
             rollingRasterWindow.valid) {
    presented.x = map_raster_window::clampDragOffset(
        dragPresentation.baseRasterOffsetX, offset.x,
        rollingRasterWindow.viewportWidth, rollingRasterWindow.tileWidth,
        rollingRasterWindow.gridSpan);
    presented.y = map_raster_window::clampDragOffset(
        dragPresentation.baseRasterOffsetY, offset.y,
        rollingRasterWindow.viewportHeight, rollingRasterWindow.tileHeight,
        rollingRasterWindow.gridSpan);
  } else if (!dragPresentation.hasBackdrop) {
    presented = dragPresentation.frontFrame.move(offset, dragPresentation.presentedOffset);
  }
  dragPresentation.presentedOffset = presented;
  const int32_t visualX = -presented.x;
  const int32_t visualY = -presented.y;
  if (Maps::canvasMap != nullptr) {
    lv_obj_set_pos(Maps::canvasMap,
                   static_cast<int32_t>(dragPresentation.canvasBaseX) +
                       visualX,
                   static_cast<int32_t>(dragPresentation.canvasBaseY) +
                       visualY);
    lv_obj_invalidate(Maps::canvasMap);
  }
  if (dragPresentation.hasBackdrop && Maps::canvasMapTemp != nullptr) {
    lv_obj_set_pos(Maps::canvasMapTemp,
                   static_cast<int32_t>(dragPresentation.canvasBaseX) +
                       visualX,
                   static_cast<int32_t>(dragPresentation.canvasBaseY) +
                       visualY);
    lv_obj_clear_flag(Maps::canvasMapTemp, LV_OBJ_FLAG_HIDDEN);
    lv_obj_invalidate(Maps::canvasMapTemp);
  }
  if (Maps::canvasArrow != nullptr) {
    lv_obj_set_pos(Maps::canvasArrow,
                   static_cast<int32_t>(dragPresentation.markerBaseX) +
                       visualX,
                   static_cast<int32_t>(dragPresentation.markerBaseY) +
                       visualY);
    lv_obj_invalidate(Maps::canvasArrow);
  }
}

Point32 Maps::dragPreviewVisibleCenter() const {
  const map_transform::WorldPoint center =
      map_transform::centerAfterScreenDrag(
          {static_cast<double>(dragPresentation.baseCenter.x),
           static_cast<double>(dragPresentation.baseCenter.y)},
          {static_cast<double>(dragPresentation.presentedOffset.x),
           static_cast<double>(dragPresentation.presentedOffset.y)},
          dragPresentation.baseZoom, dragPresentation.baseRotation);
  return {static_cast<int32_t>(std::round(center.x)),
          static_cast<int32_t>(std::round(center.y))};
}

void Maps::syncDragPreviewCenterToPresentedOffset() {
  Maps::point = dragPreviewVisibleCenter();
  Maps::isPosMoved = true;
  Maps::followGps = false;
}

void Maps::rebaseRollingDragAtVisibleEndpoint() {
  if (!rollingRasterWindow.valid || Maps::canvasMap == nullptr) {
    syncDragPreviewCenterToPresentedOffset();
    return;
  }
  const auto rebase = map_transform::rollingDragRebase(
      {static_cast<double>(dragPresentation.baseCenter.x),
       static_cast<double>(dragPresentation.baseCenter.y)},
      {static_cast<double>(dragPresentation.presentedOffset.x),
       static_cast<double>(dragPresentation.presentedOffset.y)},
      dragPresentation.baseZoom, dragPresentation.baseRotation,
      {rollingRasterWindow.phaseOriginX,
       rollingRasterWindow.phaseOriginY},
      {rollingRasterWindow.originPhaseOffsetX,
       rollingRasterWindow.originPhaseOffsetY});
  Maps::point = {rebase.center.x, rebase.center.y};
  Maps::isPosMoved = true;
  Maps::followGps = false;
  lv_obj_center(Maps::canvasMap);
  lv_obj_set_pos(Maps::canvasMap, rebase.canvasOffset.x,
                 rebase.canvasOffset.y);
  lv_obj_invalidate(Maps::canvasMap);
  dragPresentation.canvasBaseX = rebase.canvasOffset.x;
  dragPresentation.canvasBaseY = rebase.canvasOffset.y;
  dragPresentation.baseRasterOffsetX = rebase.rasterCenterOffset.x;
  dragPresentation.baseRasterOffsetY = rebase.rasterCenterOffset.y;
}

bool Maps::beginDragPreview(uint8_t baseZoom) {
  if (Maps::canvasMap == nullptr ||
      pinchPresentation.active || pinchPresentation.settlementPending ||
      dragPreviewController.active()) {
    return false;
  }

  if (viewPresenterEligible() && !dragPreviewController.settlementPending()) {
    // Flat standalone map: the drag starts from whatever is on screen now,
    // including a frame still waiting for its raster or easing onto it.
    syncViewPanel();
    if (viewPresenter.beginPan(millis())) {
      viewPanSettling_ = false;
      if (Maps::canvasForeground != nullptr)
        lv_obj_add_flag(Maps::canvasForeground, LV_OBJ_FLAG_HIDDEN);
      lastForegroundPresentationSignature = 0;
      applyViewPresentation();
      return true;
    }
  }

  const uint8_t normalizedZoom = map_transform::clampRuntimeZoom(baseZoom);
  const bool continuingSettlement =
      dragPreviewController.settlementPending();
  if (continuingSettlement && dragPresentation.baseZoom != normalizedZoom) {
    cancelDragPreview();
    return false;
  }

  // A new finger-down always gets a fresh presentation baseline, even if the
  // previous release is still waiting for raster recycling. Keeping the old
  // DragPresentation alive made an interrupted settlement capable of
  // restoring the first gesture's canvas origin.
  // A previous long drag may have requested a center beyond the pixels it
  // displayed. A pinch needs the visible endpoint of any consecutive drags.
  const Point32 visibleCenter = continuingSettlement && !dragPresentation.usesRollingRaster
      ? dragPreviewVisibleCenter() : Maps::point;
  dragPreviewController.replaceCommittedOffset({});
  dragPresentation = {};
  dragPresentation.baseZoom = normalizedZoom;
  dragPresentation.baseCenter = visibleCenter;
  dragPresentation.baseRotation = visibleMapRotation();
  // lv_obj_set_pos() updates the offset from the object's configured center
  // alignment, so preserve that aligned offset rather than its resolved
  // top-left coordinate. This works for both normal and oversized canvases.
  dragPresentation.canvasBaseX = lv_obj_get_x_aligned(Maps::canvasMap);
  dragPresentation.canvasBaseY = lv_obj_get_y_aligned(Maps::canvasMap);
  if (Maps::canvasArrow != nullptr) {
    dragPresentation.markerBaseX =
        lv_obj_get_x_aligned(Maps::canvasArrow);
    dragPresentation.markerBaseY =
        lv_obj_get_y_aligned(Maps::canvasArrow);
  }
  dragPresentation.usesRollingRaster =
      rollingRasterWindow.valid &&
      normalizedZoom == rollingRasterWindow.zoom && isMapScreenActive();
  // The rolling raster already covers drag exposure. Its prepared pinch
  // backdrop is viewport-sized and has a different aligned origin, so it is
  // only presented by the pinch path.
  dragPresentation.hasBackdrop =
      !dragPresentation.usesRollingRaster &&
      hasPinchZoomOutBackdrop(normalizedZoom);
  if (dragPresentation.hasBackdrop) {
    dragPresentation.backdropZoom = pinchZoomOutBackdrop.renderZoom;
  }
  dragPresentation.waitsForRollingRaster =
      shouldUseRollingRasterWindow(normalizedZoom) &&
      !rollingRasterWindow.valid;
  if (dragPresentation.usesRollingRaster) {
    const auto centerOffset = rollingRasterCenterOffset(Maps::point);
    dragPresentation.baseRasterOffsetX = centerOffset.x;
    dragPresentation.baseRasterOffsetY = centerOffset.y;
  } else if (publishedMapFrame && mapTile != nullptr) {
    // A moving GPS fix can be ahead of the displayed stable camera. Start
    // a new pinch handoff from the frame the rider actually touched.
    if (!continuingSettlement && map_profile_protocol::STABLE_CAMERA_ENABLED &&
        hasVisibleProjection && visibleRenderResult.viewport.zoom == normalizedZoom) {
      dragPresentation.baseCenter = {
          static_cast<int32_t>(std::round(visibleRenderResult.center.x)),
          static_cast<int32_t>(std::round(visibleRenderResult.center.y))};
    }
    lv_obj_update_layout(Maps::canvasMap);
    lv_area_t canvas, tile;
    lv_obj_get_coords(Maps::canvasMap, &canvas);
    lv_obj_get_coords(mapTile, &tile);
    lv_point_t pivot;
    lv_image_get_pivot(Maps::canvasMap, &pivot);
    // Toolbar buttons float above the map. Pixels outside the shorter
    // render viewport are still visible out to the physical tile edges.
    const auto tileWidth = static_cast<uint16_t>(lv_area_get_width(&tile));
    const auto tileHeight = static_cast<uint16_t>(lv_area_get_height(&tile));
    const double centerDx = tile.x1 + tileWidth * 0.5 - (canvas.x1 + pivot.x);
    const double centerDy = tile.y1 + tileHeight * 0.5 - (canvas.y1 + pivot.y);
    dragPresentation.frontFrame = map_drag_preview::frontFrameCoverage(
        {visibleRenderResult.renderWidth, visibleRenderResult.renderHeight},
        {tileWidth, tileHeight}, {pivot.x, pivot.y}, centerDx, centerDy,
        lv_image_get_rotation(Maps::canvasMap) * map_presentation::kPi / 1800.0,
        lv_image_get_scale_x(Maps::canvasMap) / double(LV_SCALE_NONE),
        lv_image_get_scale_y(Maps::canvasMap) / double(LV_SCALE_NONE),
        board::display::round);
  }

  if (!dragPreviewController.begin())
    return false;

  if (Maps::canvasForeground != nullptr)
    lv_obj_add_flag(Maps::canvasForeground, LV_OBJ_FLAG_HIDDEN);
  hideRollingForeground();
  lv_obj_clear_flag(mapTile, LV_OBJ_FLAG_OVERFLOW_VISIBLE);
  if (dragPresentation.hasBackdrop && Maps::canvasMapTemp != nullptr) {
    const uint16_t height = Maps::mapScrFull;
    const double backdropRatio = map_transform::backdropPresentationRatio(
        1.0, dragPresentation.baseZoom, dragPresentation.backdropZoom);
    const uint32_t backdropLvScale = static_cast<uint32_t>(
        std::max<double>(1.0, std::round(backdropRatio * LV_SCALE_NONE)));
    lv_image_set_pivot(Maps::canvasMapTemp,
                       mapAnchorXForWidth(Maps::mapScrWidth),
                       mapAnchorYForHeight(height));
    lv_image_set_scale(Maps::canvasMapTemp, backdropLvScale);
    lv_obj_move_background(Maps::canvasMapTemp);
    raiseMapLayer(Maps::canvasMap);
    if (Maps::canvasArrow != nullptr)
      raiseMapLayer(positionOverlay);
  }
  applyDragPreviewOffset(dragPreviewController.committedOffset());
  return true;
}

void Maps::updateDragPreview(int16_t sessionDx, int16_t sessionDy) {
  if (viewPresenter.phase() == map_view_presenter::Phase::Panning) {
    viewPresenter.updatePan({static_cast<double>(sessionDx),
                             static_cast<double>(sessionDy)});
    applyViewPresentation();
    return;
  }
  if (!dragPreviewController.active())
    return;
  applyDragPreviewOffset(dragPreviewController.preview(sessionDx, sessionDy));
  if (dragPresentation.usesRollingRaster ||
      dragPresentation.waitsForRollingRaster) {
    // Keep the logical map center synchronized with the pixels throughout the
    // drag. Release is now only a settlement boundary; it is no longer the
    // single point at which the drag endpoint becomes authoritative.
    syncDragPreviewCenterToPresentedOffset();
  }
}

void Maps::commitDragPreview(int16_t sessionDx, int16_t sessionDy,
                             uint32_t nowMs) {
  if (viewPresenter.phase() == map_view_presenter::Phase::Panning) {
    // The camera asked for is the whole drag, even where the picture stopped
    // at the frame's edge. The frame on screen stays where the finger left
    // it until a raster for that camera can take over.
    applyRequestedViewCamera(viewPresenter.endPan(
        {static_cast<double>(sessionDx), static_cast<double>(sessionDy)},
        map_transform::clampRuntimeZoom(zoom), nowMs));
    viewPanSettling_ = true;
    viewPanReleasedAtMs_ = nowMs;
    applyViewPresentation();
    return;
  }
  if (!dragPreviewController.active())
    return;
  const map_drag_preview::Offset committed =
      dragPreviewController.commit(sessionDx, sessionDy, nowMs);
  applyDragPreviewOffset(committed);
  if (dragPresentation.usesRollingRaster ||
      dragPresentation.waitsForRollingRaster) {
    const map_drag_preview::Offset presented =
        dragPresentation.presentedOffset;
    dragPreviewController.replaceCommittedOffset(presented);
    if (dragPresentation.usesRollingRaster && rollingRasterWindow.valid) {
      rebaseRollingDragAtVisibleEndpoint();
    } else {
      syncDragPreviewCenterToPresentedOffset();
    }
    // Maps::point now describes the exact endpoint already shown by the drag
    // preview. Make that endpoint the baseline immediately instead of keeping
    // the next gesture relative to the canvas position captured before the
    // first drag. Raster recycling may still be pending, but a rapid second
    // touch must start from the pixels that are currently visible.
    if (Maps::canvasArrow != nullptr) {
      dragPresentation.markerBaseX =
          lv_obj_get_x_aligned(Maps::canvasArrow);
      dragPresentation.markerBaseY =
          lv_obj_get_y_aligned(Maps::canvasArrow);
    }
    dragPresentation.presentedOffset = {};
    dragPreviewController.replaceCommittedOffset({});
    // A clamped drag can legitimately apply zero movement. It still needs one
    // generation pass to recycle/retry the window and clear settlement state.
    Maps::isPosMoved = true;
  } else {
    // The next camera should reach the full gesture endpoint even when the
    // visible front image ran out of margin during the drag.
    Maps::scrollMap(sessionDx, sessionDy);
  }
  Maps::redrawMap = true;
}

void Maps::handoffDragPreviewToPinch() {
  if (viewPresenter.phase() == map_view_presenter::Phase::Panning) {
    // The pinch takes over the picture under the fingers, so the camera is
    // the one on screen rather than the full distance the finger travelled.
    applyRequestedViewCamera(viewPresenter.handPanToPinch(
        map_transform::clampRuntimeZoom(zoom), millis()));
    viewPanSettling_ = false;
    applyViewPresentation();
    return;
  }
  if (!dragPreviewController.active() &&
      !dragPreviewController.settlementPending()) {
    return;
  }

  // A two-finger gesture may arrive in the same LVGL read that releases the
  // synthetic one-finger pointer. Keep the exact endpoint already visible,
  // normalize the rolling canvas against it, and drop only the old gesture's
  // bookkeeping. Restoring dragPresentation.canvasBase* here would jump back
  // to the first finger-down origin.
  if (dragPreviewController.active() &&
      (dragPresentation.usesRollingRaster ||
       dragPresentation.waitsForRollingRaster)) {
    if (dragPresentation.usesRollingRaster && rollingRasterWindow.valid) {
      rebaseRollingDragAtVisibleEndpoint();
    } else {
      syncDragPreviewCenterToPresentedOffset();
    }
  }
  if (dragPresentation.usesRollingRaster && rollingRasterWindow.valid) {
    positionRollingRasterCanvas(Maps::point);
  } else if (!dragPresentation.waitsForRollingRaster && !dragPresentation.hasBackdrop) {
    // The pinch takes over the image currently under the fingers, including
    // a bounded front frame waiting for its full-distance pan to render.
    syncDragPreviewCenterToPresentedOffset();
  }
  if (Maps::canvasMapTemp != nullptr) {
    lv_image_set_scale(Maps::canvasMapTemp, LV_SCALE_NONE);
    lv_image_set_pivot(Maps::canvasMapTemp, 0, 0);
    lv_obj_add_flag(Maps::canvasMapTemp, LV_OBJ_FLAG_HIDDEN);
  }
  dragPreviewController.reset();
  dragPresentation = {};
  Maps::isPosMoved = true;
  Maps::redrawMap = true;
}

void Maps::resetDragPresentationVisuals() {
  lastFramePresentationSignature = 0;
  lastForegroundPresentationSignature = 0;
  if (Maps::canvasMap != nullptr) {
    if (dragPresentation.usesRollingRaster && rollingRasterWindow.valid) {
      positionRollingRasterCanvas(Maps::point);
    } else {
      lv_obj_set_pos(Maps::canvasMap, dragPresentation.canvasBaseX,
                     dragPresentation.canvasBaseY);
    }
    lv_obj_invalidate(Maps::canvasMap);
  }
  if (Maps::canvasMapTemp != nullptr) {
    lv_image_set_scale(Maps::canvasMapTemp, LV_SCALE_NONE);
    lv_image_set_pivot(Maps::canvasMapTemp, 0, 0);
    lv_obj_set_pos(Maps::canvasMapTemp, dragPresentation.canvasBaseX,
                   dragPresentation.canvasBaseY);
    lv_obj_add_flag(Maps::canvasMapTemp, LV_OBJ_FLAG_HIDDEN);
  }
  if (Maps::canvasArrow != nullptr) {
    lv_obj_set_pos(Maps::canvasArrow, dragPresentation.markerBaseX,
                   dragPresentation.markerBaseY);
  }
}

void Maps::cancelDragPreview() {
  if (viewPresenter.phase() == map_view_presenter::Phase::Panning) {
    viewPresenter.cancelGesture(requestedViewCamera(), millis());
    applyViewPresentation();
  }
  if (dragPreviewController.active() ||
      dragPreviewController.settlementPending()) {
    resetDragPresentationVisuals();
  }
  dragPreviewController.reset();
  dragPresentation = {};
  restoreRollingForeground();
}

void Maps::finishDragSettlement() {
  if (!dragPreviewController.settlementPending())
    return;
  resetDragPresentationVisuals();
  dragPreviewController.reset();
  dragPresentation = {};
}

bool Maps::beginPinchPreview(int16_t midpointX, int16_t midpointY,
                             uint8_t baseZoom) {
  if (Maps::canvasMap == nullptr || pinchPresentation.settlementPending ||
      dragPreviewController.active() ||
      dragPreviewController.settlementPending()) {
    return false;
  }

  if (viewPresenterEligible() && !pinchPresentation.active) {
    // Flat standalone map: a pinch is accepted in every phase and starts
    // from the picture on screen, whichever zoom its raster was drawn at.
    syncViewPanel();
    if (viewPresenter.beginPinch(tilePoint(midpointX, midpointY),
                                 Maps::followGps, millis())) {
      viewPanSettling_ = false;
      if (Maps::canvasForeground != nullptr)
        lv_obj_add_flag(Maps::canvasForeground, LV_OBJ_FLAG_HIDDEN);
      lastForegroundPresentationSignature = 0;
      lv_obj_set_style_bg_color(
          mapTile, lv_color_hex(mapBackdropRgb888(rendererTuningProfile_)), 0);
      lv_obj_set_style_bg_opa(mapTile, LV_OPA_COVER, 0);
      applyViewPresentation();
#ifdef WAVESHARE_TOUCH_DIAGNOSTICS
      recordPinchPreviewFrame(true);
#endif
      return true;
    }
  }

  pinchPresentation.active = true;
  if (Maps::canvasForeground != nullptr)
    lv_obj_add_flag(Maps::canvasForeground, LV_OBJ_FLAG_HIDDEN);
  hideRollingForeground();
  pinchPresentation.capturedFollowGps = Maps::followGps;
  pinchPresentation.baseZoom = map_transform::clampRuntimeZoom(baseZoom);
  pinchPresentation.baseCenter = Maps::point;
  pinchPresentation.baseRotation = visibleMapRotation();
  pinchPresentation.initialMidpointX = midpointX;
  pinchPresentation.initialMidpointY = midpointY;
  pinchPresentation.canvasBaseX = lv_obj_get_x_aligned(Maps::canvasMap);
  pinchPresentation.canvasBaseY = lv_obj_get_y_aligned(Maps::canvasMap);
  if (Maps::canvasArrow != nullptr) {
    pinchPresentation.markerBaseX = lv_obj_get_x_aligned(Maps::canvasArrow);
    pinchPresentation.markerBaseY = lv_obj_get_y_aligned(Maps::canvasArrow);
  }

  lv_obj_update_layout(Maps::canvasMap);
  lv_area_t canvasArea;
  lv_obj_get_coords(Maps::canvasMap, &canvasArea);
  const uint16_t viewportHeight = Maps::mapScrFull;
  const auto currentExtent =
      canvasExtent(Maps::canvasMap, Maps::mapScrWidth, viewportHeight);
  const bool usesRollingRaster =
      rollingRasterWindow.valid &&
      pinchPresentation.baseZoom == rollingRasterWindow.zoom &&
      isMapScreenActive();
  int32_t rollingCenterOffsetX = 0;
  int32_t rollingCenterOffsetY = 0;
  if (usesRollingRaster) {
    const auto centerOffset = rollingRasterCenterOffset(Maps::point);
    rollingCenterOffsetX = centerOffset.x;
    rollingCenterOffsetY = centerOffset.y;
  }
  if (Maps::followGps) {
    pinchPresentation.pivotLocalX =
        mapAnchorXForWidth(currentExtent.width) + rollingCenterOffsetX;
    pinchPresentation.pivotLocalY =
        mapAnchorYForHeight(currentExtent.height) + rollingCenterOffsetY;
  } else {
    pinchPresentation.pivotLocalX = static_cast<int16_t>(
        std::max<int32_t>(0, std::min<int32_t>(
                                 currentExtent.width - 1,
                                 midpointX - canvasArea.x1)));
    pinchPresentation.pivotLocalY = static_cast<int16_t>(
        std::max<int32_t>(0, std::min<int32_t>(
                                 currentExtent.height - 1,
                                 midpointY - canvasArea.y1)));
  }
  if (usesRollingRaster || map_profile_protocol::STABLE_CAMERA_ENABLED) {
    // baseCenter already includes any visible drag. Its screen anchor stays
    // in the viewport even when the front image underneath it is translated.
    lv_area_t tile;
    lv_obj_get_coords(mapTile, &tile);
    pinchPresentation.anchorScreenX = tile.x1 + gui_layout::mapScreenAnchorX(
        lv_area_get_width(&tile), Maps::mapScrWidth);
    pinchPresentation.anchorScreenY = tile.y1 + gui_layout::mapScreenAnchorY(
        lv_area_get_height(&tile), viewportHeight);
  } else {
    pinchPresentation.anchorScreenX =
        canvasArea.x1 + mapAnchorXForWidth(currentExtent.width);
    pinchPresentation.anchorScreenY =
        canvasArea.y1 + mapAnchorYForHeight(currentExtent.height);
  }
  pinchPresentation.hasZoomOutBackdrop =
      hasPinchZoomOutBackdrop(pinchPresentation.baseZoom);
  if (pinchPresentation.hasZoomOutBackdrop) {
    pinchPresentation.zoomOutBackdropZoom = pinchZoomOutBackdrop.renderZoom;
    pinchPresentation.backdropBaseX =
        lv_obj_get_x_aligned(Maps::canvasMapTemp);
    pinchPresentation.backdropBaseY =
        lv_obj_get_y_aligned(Maps::canvasMapTemp);
    lv_obj_update_layout(Maps::canvasMapTemp);
    lv_area_t backdropArea;
    lv_obj_get_coords(Maps::canvasMapTemp, &backdropArea);
    if (Maps::followGps) {
      pinchPresentation.backdropPivotLocalX =
          mapAnchorXForWidth(Maps::mapScrWidth);
      pinchPresentation.backdropPivotLocalY =
          mapAnchorYForHeight(viewportHeight);
    } else {
      pinchPresentation.backdropPivotLocalX = static_cast<int16_t>(
          std::max<int32_t>(0, std::min<int32_t>(
                                   Maps::mapScrWidth - 1,
                                   midpointX - backdropArea.x1)));
      pinchPresentation.backdropPivotLocalY = static_cast<int16_t>(
          std::max<int32_t>(0, std::min<int32_t>(
                                   viewportHeight - 1,
                                   midpointY - backdropArea.y1)));
    }
  }

  lv_obj_clear_flag(mapTile, LV_OBJ_FLAG_OVERFLOW_VISIBLE);
  lv_obj_set_style_bg_color(
      mapTile, lv_color_hex(mapBackdropRgb888(rendererTuningProfile_)), 0);
  lv_obj_set_style_bg_opa(mapTile, LV_OPA_COVER, 0);
  lv_image_set_pivot(Maps::canvasMap, pinchPresentation.pivotLocalX,
                     pinchPresentation.pivotLocalY);
  lv_image_set_scale(Maps::canvasMap, LV_SCALE_NONE);
  if (pinchPresentation.hasZoomOutBackdrop) {
    lv_obj_set_pos(Maps::canvasMapTemp, pinchPresentation.backdropBaseX,
                   pinchPresentation.backdropBaseY);
    lv_image_set_pivot(Maps::canvasMapTemp,
                       pinchPresentation.backdropPivotLocalX,
                       pinchPresentation.backdropPivotLocalY);
    lv_obj_move_background(Maps::canvasMapTemp);
    raiseMapLayer(Maps::canvasMap);
    if (Maps::canvasArrow != nullptr)
      raiseMapLayer(positionOverlay);
  }
#ifdef WAVESHARE_TOUCH_DIAGNOSTICS
  recordPinchPreviewFrame(true);
#endif
  return true;
}

void Maps::updatePinchPreview(double previewRatio, int16_t midpointX,
                              int16_t midpointY) {
  if (viewPresenter.phase() == map_view_presenter::Phase::Pinching) {
    viewPresenter.updatePinch(previewRatio, tilePoint(midpointX, midpointY));
    applyViewPresentation();
#ifdef WAVESHARE_TOUCH_DIAGNOSTICS
    recordPinchPreviewFrame();
#endif
    return;
  }
  if (!pinchPresentation.active || Maps::canvasMap == nullptr) {
    return;
  }
  const double ratio = map_transform::clampPreviewRatio(
      previewRatio, pinchPresentation.baseZoom);
  const uint32_t lvScale = static_cast<uint32_t>(
      std::max<double>(1.0, std::round(ratio * LV_SCALE_NONE)));
  const int16_t translationX = pinchPresentation.capturedFollowGps
                                   ? 0
                                   : midpointX -
                                         pinchPresentation.initialMidpointX;
  const int16_t translationY = pinchPresentation.capturedFollowGps
                                   ? 0
                                   : midpointY -
                                         pinchPresentation.initialMidpointY;

  lv_obj_set_pos(Maps::canvasMap,
                 pinchPresentation.canvasBaseX + translationX,
                 pinchPresentation.canvasBaseY + translationY);
  lv_image_set_scale(Maps::canvasMap, lvScale);
  if (pinchPresentation.hasZoomOutBackdrop && Maps::canvasMapTemp != nullptr &&
      ratio < 0.999) {
    const double backdropRatio = map_transform::backdropPresentationRatio(
        ratio, pinchPresentation.baseZoom,
        pinchPresentation.zoomOutBackdropZoom);
    const uint32_t backdropLvScale = static_cast<uint32_t>(
        std::max<double>(1.0, std::round(backdropRatio * LV_SCALE_NONE)));
    lv_obj_set_pos(Maps::canvasMapTemp,
                   pinchPresentation.backdropBaseX + translationX,
                   pinchPresentation.backdropBaseY + translationY);
    lv_image_set_scale(Maps::canvasMapTemp, backdropLvScale);
    lv_obj_clear_flag(Maps::canvasMapTemp, LV_OBJ_FLAG_HIDDEN);
    lv_obj_invalidate(Maps::canvasMapTemp);
  } else if (Maps::canvasMapTemp != nullptr) {
    lv_obj_add_flag(Maps::canvasMapTemp, LV_OBJ_FLAG_HIDDEN);
  }
#ifdef WAVESHARE_TOUCH_DIAGNOSTICS
  recordPinchPreviewFrame();
#endif

  if (!pinchPresentation.capturedFollowGps && Maps::canvasArrow != nullptr) {
    const double pivotX = pinchPresentation.initialMidpointX;
    const double pivotY = pinchPresentation.initialMidpointY;
    const double markerCenterX = pinchPresentation.markerBaseX + 24.0;
    const double markerCenterY = pinchPresentation.markerBaseY + 24.0;
    const int16_t transformedX = static_cast<int16_t>(std::round(
        pivotX + ((markerCenterX - pivotX) * ratio) + translationX - 24.0));
    const int16_t transformedY = static_cast<int16_t>(std::round(
        pivotY + ((markerCenterY - pivotY) * ratio) + translationY - 24.0));
    lv_obj_set_pos(Maps::canvasArrow, transformedX, transformedY);
  }
  lv_obj_invalidate(Maps::canvasMap);
  if (Maps::canvasArrow != nullptr)
    lv_obj_invalidate(Maps::canvasArrow);
}

void Maps::resetPinchPresentationVisuals() {
  lastFramePresentationSignature = 0;
  lastForegroundPresentationSignature = 0;
  if (Maps::canvasMap != nullptr) {
    lv_anim_delete(Maps::canvasMap, setPinchCanvasScale);
    lv_image_set_scale(Maps::canvasMap, LV_SCALE_NONE);
    lv_image_set_pivot(Maps::canvasMap, 0, 0);
    lv_obj_set_pos(Maps::canvasMap, pinchPresentation.canvasBaseX,
                   pinchPresentation.canvasBaseY);
    lv_obj_invalidate(Maps::canvasMap);
  }
  if (Maps::canvasMapTemp != nullptr) {
    lv_anim_delete(Maps::canvasMapTemp, setPinchCanvasScale);
    lv_image_set_scale(Maps::canvasMapTemp, LV_SCALE_NONE);
    lv_image_set_pivot(Maps::canvasMapTemp, 0, 0);
    lv_obj_set_pos(
        Maps::canvasMapTemp,
        pinchPresentation.hasZoomOutBackdrop
            ? pinchPresentation.backdropBaseX
            : pinchPresentation.canvasBaseX,
        pinchPresentation.hasZoomOutBackdrop
            ? pinchPresentation.backdropBaseY
            : pinchPresentation.canvasBaseY);
    lv_obj_add_flag(Maps::canvasMapTemp, LV_OBJ_FLAG_HIDDEN);
  }
  if (Maps::canvasArrow != nullptr) {
    lv_obj_set_pos(Maps::canvasArrow, pinchPresentation.markerBaseX,
                   pinchPresentation.markerBaseY);
  }
}

void Maps::cancelPinchPreview() {
  if (viewPresenter.phase() == map_view_presenter::Phase::Pinching) {
    // Abandoned, not committed: the requested camera is unchanged and the
    // picture eases back to it (or goes on waiting for it) from where it is.
    viewPresenter.cancelGesture(requestedViewCamera(), millis());
    applyViewPresentation();
  }
  if (Maps::canvasMap != nullptr) {
    lv_anim_delete(Maps::canvasMap, setPinchCanvasScale);
  }
  if (pinchPresentation.active || pinchPresentation.settlementPending) {
    resetPinchPresentationVisuals();
  }
  pinchPresentation = {};
  restoreRollingForeground();
}

uint8_t Maps::commitPinchZoom(uint8_t targetZoom, double finalPreviewRatio,
                              int16_t finalMidpointX,
                              int16_t finalMidpointY) {
  targetZoom = map_transform::clampRuntimeZoom(targetZoom);
  if (viewPresenter.phase() == map_view_presenter::Phase::Pinching) {
    // Release keeps the scaled frame exactly as the fingers left it. The
    // presenter holds it until a raster at the zoom nearest that picture is
    // accepted, then rebases on that raster's camera and eases out the rest.
    const map_view_presenter::Camera previous = requestedViewCamera();
    const map_view_presenter::Camera requested = viewPresenter.endPinch(
        finalPreviewRatio, tilePoint(finalMidpointX, finalMidpointY),
        millis(), &previous);
    if (requested.zoom != previous.zoom)
      applyRequestedViewCamera(requested);
    applyViewPresentation();
    return requested.zoom;
  }
  if (!pinchPresentation.active) {
    return targetZoom;
  }
  if (!pinchPresentation.capturedFollowGps) {
    const double anchorX = pinchPresentation.anchorScreenX;
    const double anchorY = pinchPresentation.anchorScreenY;
    const map_transform::WorldPoint adjusted =
        map_transform::focalPreservingCenter(
            {static_cast<double>(pinchPresentation.baseCenter.x),
             static_cast<double>(pinchPresentation.baseCenter.y)},
            {static_cast<double>(pinchPresentation.initialMidpointX) - anchorX,
             static_cast<double>(pinchPresentation.initialMidpointY) - anchorY},
            {static_cast<double>(finalMidpointX) - anchorX,
             static_cast<double>(finalMidpointY) - anchorY},
            pinchPresentation.baseZoom, targetZoom,
            pinchPresentation.baseRotation);
    Maps::point.x = static_cast<int32_t>(std::round(adjusted.x));
    Maps::point.y = static_cast<int32_t>(std::round(adjusted.y));
    Maps::followGps = false;
  } else {
    Maps::followGps = true;
  }
  // Keep the old complete frame visible while the new discrete zoom frame is
  // rendered. This also prevents the prepared backdrop from being exposed if
  // a settlement render is interrupted by a new touch.
  resetPinchPresentationVisuals();
  pinchPresentation.finalPreviewRatio = finalPreviewRatio;
  pinchPresentation.finalMidpointX = finalMidpointX;
  pinchPresentation.finalMidpointY = finalMidpointY;
  pinchPresentation.active = false;
  pinchPresentation.settlementPending = true;
  Maps::isPosMoved = true;
  Maps::redrawMap = true;
  return targetZoom;
}

void Maps::finishPinchSettlement() {
  if (!pinchPresentation.settlementPending) {
    return;
  }
  if (Maps::canvasMap == nullptr) {
    pinchPresentation = {};
    return;
  }

  const double effectiveScale =
      map_transform::worldToScreenScale(pinchPresentation.baseZoom) *
      pinchPresentation.finalPreviewRatio;
  const double targetScale = map_transform::worldToScreenScale(zoomLevel);
  const uint32_t initialScale = static_cast<uint32_t>(std::round(
      (effectiveScale / targetScale) * static_cast<double>(LV_SCALE_NONE)));
  lv_obj_update_layout(Maps::canvasMap);
  lv_area_t canvasArea;
  lv_obj_get_coords(Maps::canvasMap, &canvasArea);
  const uint16_t viewportHeight = Maps::mapScrFull;
  const auto currentExtent =
      canvasExtent(Maps::canvasMap, Maps::mapScrWidth, viewportHeight);
  const int32_t pivotScreenX = pinchPresentation.capturedFollowGps
                                   ? pinchPresentation.anchorScreenX
                                   : pinchPresentation.finalMidpointX;
  const int32_t pivotScreenY = pinchPresentation.capturedFollowGps
                                   ? pinchPresentation.anchorScreenY
                                   : pinchPresentation.finalMidpointY;
  const int16_t settlementPivotX = static_cast<int16_t>(
      std::max<int32_t>(0, std::min<int32_t>(
                               currentExtent.width - 1,
                               pivotScreenX - canvasArea.x1)));
  const int16_t settlementPivotY = static_cast<int16_t>(
      std::max<int32_t>(0, std::min<int32_t>(
                               currentExtent.height - 1,
                               pivotScreenY - canvasArea.y1)));
  lv_anim_delete(Maps::canvasMap, setPinchCanvasScale);
  lv_obj_set_pos(Maps::canvasMap, pinchPresentation.canvasBaseX,
                 pinchPresentation.canvasBaseY);
  lv_image_set_pivot(Maps::canvasMap, settlementPivotX, settlementPivotY);
  lv_image_set_scale(Maps::canvasMap, initialScale);

  if (initialScale != LV_SCALE_NONE) {
    lv_anim_t animation;
    lv_anim_init(&animation);
    lv_anim_set_var(&animation, Maps::canvasMap);
    lv_anim_set_exec_cb(&animation, setPinchCanvasScale);
    lv_anim_set_values(&animation, static_cast<int32_t>(initialScale),
                       LV_SCALE_NONE);
    lv_anim_set_duration(&animation, 120);
    lv_anim_set_path_cb(&animation, lv_anim_path_ease_out);
    lv_anim_set_completed_cb(&animation, completePinchCanvasSettlement);
    lv_anim_start(&animation);
  } else {
    lv_image_set_pivot(Maps::canvasMap, 0, 0);
  }
  pinchPresentation = {};
}

/**
 * @brief Toggle Map Rotation Mode
 */
void Maps::toggleRotationMode() {
  if (rotationMode == ROT_NORTH_UP) {
    rotationMode = ROT_COURSE_UP;
    log_i("Map Rotation: COURSE UP");
  } else {
    rotationMode = ROT_NORTH_UP;
    rotationRad = 0;
    log_i("Map Rotation: NORTH UP");
  }
  // Update arrow color to indicate mode
  updateArrowColor();
  // Force redraw
  redrawMap = true;
  // If we switched to Course Up, update position immediately if possible
  if (rotationMode == ROT_COURSE_UP) {
    isPosMoved = true; // Trigger regeneration
  }
}

/**
 * @brief Update GPS indicator arrow color based on rotation mode
 */
void Maps::updateArrowColor() {
  if (!Maps::canvasArrow)
    return;

  updateCurrentPositionMarker(Maps::canvasArrow, 0.0, true);
}

/**
 * @brief Display Map (Stub for Vector Maps/Arduino_GFX)
 */
void Maps::displayMap() {
  if (Maps::canvasMap)
    lv_obj_invalidate(Maps::canvasMap);
  updatePositionOverlay();
}

void Maps::updateSocialOverlay() {
  if (!social_riders::ENABLED || !positionOverlay ||
      presentationGestureOwnsTransforms()) { social_riders::hideView(); return; }
  const uint32_t now=millis();
  const bool mapAvailable=hasVisibleProjection && publishedMapFound;
  const auto sourceSample=gps_input_freshness::presentationSample(
      gps.presentationSample,bleNavServer.getDebugStats().gpsSource);
  const bool locationFresh=sourceSample.fresh(now,15000) &&
      social_riders::validCoordinate(gps.gpsData.latitude,gps.gpsData.longitude);
  if(!mapAvailable && !locationFresh) {social_riders::hideView();return;}
  const bool courseUp=rotationMode==ROT_COURSE_UP && hasPresentedPose &&
      presentedPose.headingValid && std::isfinite(presentedPose.headingDegrees);
  const double w=lv_obj_get_width(mapTile),h=lv_obj_get_height(mapTile);
  const bool round=board::display::round;
  // One persisted size for every map screen; footprint, edge placement and
  // grouping all use the same scaled badge.
  const uint16_t scale=social_riders::clampMarkerScale(mapRenderSettings.friendMarkerScalePercent);
  const auto badge=social_riders::badgeGeometry(scale);
  const int ox=gui_layout::centeredViewportOrigin(w,visibleRenderResult.viewportWidth);
  const int oy=gui_layout::centeredViewportOrigin(h,visibleRenderResult.viewportHeight);
  // Shared scratch lives off the small UI task stack, reused under UI ownership.
  static std::array<social_riders::Rider,social_riders::CAPACITY> *snapshots=nullptr;
  if(!snapshots) {void *memory=heap_caps_malloc(sizeof(*snapshots),MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT);if(memory)snapshots=new(memory) std::array<social_riders::Rider,social_riders::CAPACITY>();}
  if(!snapshots)return;
  social_riders::beginFrame();
  struct Candidate {size_t slot;double meters;social_riders::RelativeLocation relative;};
  Candidate ordered[social_riders::CAPACITY];size_t candidates=0;
  for(size_t i=0;i<social_riders::CAPACITY;++i) {
    auto &r=(*snapshots)[i];if(!social_riders::snapshot(i,r))continue;
    const auto relative=locationFresh?social_riders::relativeLocation(
        gps.gpsData.latitude,gps.gpsData.longitude,r.latitude/1e6,r.longitude/1e6):
        social_riders::RelativeLocation{};
    ordered[candidates++]={i,relative.valid?relative.meters:INFINITY,relative};
  }
  std::sort(ordered,ordered+candidates,[](const Candidate &a,const Candidate &b) {return a.meters==b.meters?a.slot<b.slot:a.meters<b.meters;});
  social_riders::DrawnBadge used[social_riders::CAPACITY];
  size_t count = 0;
  for(size_t at=0;at<candidates;++at) {
    const size_t i=ordered[at].slot;const auto *r=&(*snapshots)[i];
    double x=w/2,y=h/2;
    bool fits=false;
    if(mapAvailable) {
      const map_transform::WorldPoint world{lon2x(r->longitude/1e6),lat2y(r->latitude/1e6)};
      // Map + Navigation keeps each frame's terrain heights (none when the map
      // has no terrain data and the ground is flat). Map's 3D Terrain keeps no
      // heights and hides position overlays, so friends there are edge badges.
      const auto *terrain=visibleRenderResult.navigationTerrain.get();
      const auto placement=social_riders::placeRider(visibleProjection,world,
          w/2-ox+visibleRenderResult.overscanPixels-stableViewportShift.x,
          h/2-oy+visibleRenderResult.overscanPixels-stableViewportShift.y,
          terrain!=nullptr || isMapGuidanceScreenActive(),
          [terrain](map_transform::WorldPoint at,map_projection::ProjectedPoint point)
              -> std::optional<map_projection::ProjectedPoint> {
            // Over a missing DEM cell the mesh has a hole: no surface to stand on.
            return terrain ? terrain->raiseOnSurface(at,point)
                           : std::optional<map_projection::ProjectedPoint>(point);
          });
      const auto &p=placement.point;
      x=ox+p.x-visibleRenderResult.overscanPixels+stableViewportShift.x;
      y=oy+p.y-visibleRenderResult.overscanPixels+stableViewportShift.y;
      fits=p.valid && placement.onMap &&
          social_riders::fits(x,y,w,h,round,badge.halfWidth(),badge.halfHeight());
      if(!p.valid)continue;
    }
    double meters=0;
    if(!fits) {
      if(!locationFresh || !ordered[at].relative.valid)continue;
      meters=ordered[at].meters;
      double dx=x-w/2,dy=y-h/2;
      if(!mapAvailable) {
        // No tile/projection is needed for global GPS bearing and distance.
        // Follow the selected orientation only when its heading is known.
        const auto direction=social_riders::screenDirection(
            ordered[at].relative,courseUp?presentedPose.headingDegrees:0);
        dx=direction.x;dy=direction.y;
      }
      auto edge=social_riders::edge(dx,dy,w,h,round,badge.halfWidth(),badge.halfHeight());x=edge.x;y=edge.y;
    }
    const bool hasLabel = !fits || r->ageMs(now) >= social_riders::STALE_MS;
    const social_riders::Position center{x, y};
    const size_t cluster = social_riders::nearestOverlappingBadge(
        used, count, center, hasLabel, badge);
    if (cluster < count) {
      social_riders::addClusterMember(used[cluster].slot);
      continue;
    }
    used[count++] = {center, i, hasLabel};
    social_riders::draw(i, positionOverlay, x, y, *r, !fits, meters, now, scale);
  }
  if(!mapAvailable && count) social_riders::showFallbackOrientation(positionOverlay,courseUp);
  social_riders::endFrame();
}

#if DEVICE_REMOTE_DEBUG
bool Maps::positionMarkerArea(lv_area_t &area) const {
  if (!canvasArrow || !lv_obj_is_visible(canvasArrow))
    return false;
  lv_obj_get_coords(canvasArrow, &area);
  return true;
}
#endif

void Maps::updatePositionOverlay() {
  const bool missingMap = publishedMapFrame && !publishedMapFound;
  mapMessage.update(positionOverlay, missingMap,
                    missingMap && storage.getSdLoaded());
  updateSocialOverlay();
  const uint32_t displayStartMs = MAPIO_TIME_MS();
  // Drag/pinch preview code owns the marker transform together with the base
  // image. A normal 30 ms presentation tick must not overwrite that preview
  // or its settlement endpoint while a replacement frame is pending. The flat
  // standalone presenter is the exception: its marker is placed below, from
  // the same snapshot that places the image.
  const map_view_presenter::Snapshot view = viewPresenter.snapshot();
  const bool viewOwnsPlacement = view.hasRaster && !view.identity;
  if (presentationGestureOwnsTransforms() && !viewOwnsPlacement)
    return;
  // Update Arrow Position
  if (Maps::canvasArrow) {
    if (!publishedMapFound || !isCurrentPositionVisible(mapRenderSettings)) {
      lv_obj_add_flag(Maps::canvasArrow, LV_OBJ_FLAG_HIDDEN);
      return;
    }
    const bool navigationActive =
        routeOverlay.hasRoute() || hasCurrentNavigationData();
    if (navigationActive &&
        (!hasPresentedPose || !presentedPose.headingValid)) {
      // A navigation glyph has directional meaning. Until the new session has
      // a measured course, route bearing, or remembered in-session course,
      // hiding it is the only honest presentation; zero degrees would recreate
      // the false-north bug that the explicit heading contract removes.
      lv_obj_add_flag(Maps::canvasArrow, LV_OBJ_FLAG_HIDDEN);
      return;
    }

    if (map_profile_protocol::STABLE_CAMERA_ENABLED && hasVisibleProjection) {
      if (!hasPresentedPose) {
        lv_obj_add_flag(canvasArrow, LV_OBJ_FLAG_HIDDEN);
        return;
      }
      const map_transform::WorldPoint rider{presentedPose.position.x,
                                            presentedPose.position.y};
      const auto projected = projectVisibleRider(rider);
      if (viewOwnsPlacement) {
        const auto shown = view.placement.toScreen({projected.x, projected.y});
        if (!projected.valid || shown.x < 0 || shown.y < 0 ||
            shown.x >= lv_obj_get_width(mapTile) ||
            shown.y >= lv_obj_get_height(mapTile)) {
          lv_obj_add_flag(canvasArrow, LV_OBJ_FLAG_HIDDEN);
          return;
        }
        updateCurrentPositionMarker(canvasArrow, presentedPose.headingValid
            ? map_camera::markerAngle(visibleProjection, rider, presentedPose.headingDegrees)
            : 0.0);
        const int half = currentMarkerSize() / 2;
        lv_obj_set_pos(canvasArrow, map_transform::quantizePixel(shown.x) - half,
                       map_transform::quantizePixel(shown.y) - half);
        lv_obj_clear_flag(canvasArrow, LV_OBJ_FLAG_HIDDEN);
        return;
      }
      const double x = projected.x - visibleRenderResult.overscanPixels +
                       stableViewportShift.x;
      const double y = projected.y - visibleRenderResult.overscanPixels +
                       stableViewportShift.y - shownForwardHandoffOffset_;
      if (!projected.valid || x < 0 || y < 0 ||
          x >= visibleRenderResult.viewportWidth || y >= visibleRenderResult.viewportHeight) {
        lv_obj_add_flag(canvasArrow, LV_OBJ_FLAG_HIDDEN);
        return;
      }
      updateCurrentPositionMarker(canvasArrow, presentedPose.headingValid
          ? map_camera::markerAngle(visibleProjection, rider, presentedPose.headingDegrees)
          : 0.0);
      const int half = currentMarkerSize() / 2;
      const int originX = gui_layout::centeredViewportOrigin(
          lv_obj_get_width(mapTile), visibleRenderResult.viewportWidth);
      const int originY = gui_layout::centeredViewportOrigin(
          lv_obj_get_height(mapTile), visibleRenderResult.viewportHeight);
      lv_obj_set_pos(canvasArrow, originX + map_transform::quantizePixel(x) - half,
                     originY + map_transform::quantizePixel(y) - half);
      lv_obj_clear_flag(canvasArrow, LV_OBJ_FLAG_HIDDEN);
      return;
    }

    uint16_t h = Maps::mapScrFull;
    const uint16_t containerWidth = lv_obj_get_width(mapTile);
    const uint16_t containerHeight = lv_obj_get_height(mapTile);
    const int16_t mapOriginX =
        gui_layout::centeredViewportOrigin(containerWidth, Maps::mapScrWidth);
    const int16_t mapOriginY =
        gui_layout::centeredViewportOrigin(containerHeight, h);
    const bool useSharedProjection = hasVisibleProjection;
    const int16_t anchorX = useSharedProjection
                                ? static_cast<int16_t>(
                                      map_transform::quantizePixel(
                                          visibleProjection.anchorX()) -
                                      visibleRenderResult.overscanPixels)
                                : mapAnchorXForWidth(Maps::mapScrWidth);
    const int16_t anchorY = useSharedProjection
                                ? static_cast<int16_t>(
                                      map_transform::quantizePixel(
                                          visibleProjection.anchorY()) -
                                      visibleRenderResult.overscanPixels)
                                : mapAnchorYForHeight(h);
    double displayedMapRotation = visibleRenderResult.rotationRad;
    if (rotationMode == ROT_COURSE_UP && hasPresentedPose &&
        presentedPose.headingValid) {
      displayedMapRotation =
          -presentedPose.headingDegrees * 3.14159265358979323846 / 180.0;
    } else if (rotationMode == ROT_NORTH_UP) {
      displayedMapRotation = 0.0;
    }
    const double markerRotation =
        hasPresentedPose && presentedPose.headingValid
            ? map_presentation::markerRotationDegrees(
                  presentedPose.headingDegrees, displayedMapRotation)
            : 0.0;
    updateCurrentPositionMarker(Maps::canvasArrow, markerRotation);
    const int16_t markerVisualHalf = currentMarkerSize() / 2;
    int16_t x, y;

    if (Maps::followGps) {
      // The marker is a sibling of the centered map canvas, so translate the
      // canvas-local anchor into map-tile coordinates before applying the
      // marker's center offset.
      x = mapOriginX + anchorX - markerVisualHalf;
      y = mapOriginY + anchorY - markerVisualHalf;
      lv_obj_clear_flag(Maps::canvasArrow, LV_OBJ_FLAG_HIDDEN);
      lv_obj_set_pos(Maps::canvasArrow, x, y);
    } else {
      // Calculate position relative to viewport center
      // Convert GPS lat/lon to Mercator coordinates
      int32_t gpsX = lon2x(gps.gpsData.longitude);
      int32_t gpsY = lat2y(gps.gpsData.latitude);

      if (useSharedProjection) {
        const auto markerPoint = visibleProjection.projectWorld(
            {static_cast<double>(gpsX), static_cast<double>(gpsY)});
        const map_transform::WorldPoint pivotWorld =
            visibleRenderResult.followPosition && hasPresentedPose
                ? map_transform::WorldPoint{presentedPose.position.x,
                                            presentedPose.position.y}
                : visibleRenderResult.center;
        const auto projectedPivot = visibleProjection.projectWorld(pivotWorld);
        if (!markerPoint.valid || !projectedPivot.valid) {
          lv_obj_add_flag(Maps::canvasArrow, LV_OBJ_FLAG_HIDDEN);
          return;
        }

        double desiredRotation = visibleRenderResult.rotationRad;
        if (rotationMode == ROT_COURSE_UP && hasPresentedPose &&
            presentedPose.headingValid) {
          desiredRotation = -presentedPose.headingDegrees *
                            3.14159265358979323846 / 180.0;
        } else if (rotationMode == ROT_NORTH_UP) {
          desiredRotation = 0.0;
        }
        const double rotationDelta = map_presentation::signedHeadingDelta(
            visibleRenderResult.rotationRad * 180.0 /
                3.14159265358979323846,
            desiredRotation * 180.0 / 3.14159265358979323846) *
            3.14159265358979323846 / 180.0;
        const auto presentedPoint = map_presentation::presentFramePoint(
            {markerPoint.x, markerPoint.y},
            {projectedPivot.x, projectedPivot.y},
            {visibleProjection.anchorX() -
                 visibleRenderResult.overscanPixels,
             visibleProjection.anchorY() -
                 visibleRenderResult.overscanPixels},
            rotationDelta);
        x = mapOriginX + map_transform::quantizePixel(presentedPoint.x) -
            markerVisualHalf;
        y = mapOriginY + map_transform::quantizePixel(presentedPoint.y) -
            markerVisualHalf;
      } else {
        const auto markerDelta = map_transform::worldToScreen(
            {static_cast<double>(gpsX - Maps::viewPort.center.x),
             static_cast<double>(gpsY - Maps::viewPort.center.y)},
            zoom, visibleMapRotation());
        x = mapOriginX + round(markerDelta.x) + anchorX - markerVisualHalf;
        y = mapOriginY + round(markerDelta.y) + anchorY - markerVisualHalf;
      }

      lv_obj_set_pos(Maps::canvasArrow, x, y);

      // Simple bounds check to hide if too far off screen
      const int16_t centerX = x + markerVisualHalf;
      const int16_t centerY = y + markerVisualHalf;
      if (centerX < mapOriginX - markerVisualHalf ||
          centerX > mapOriginX + (int16_t)Maps::mapScrWidth +
                        markerVisualHalf ||
          centerY < mapOriginY - markerVisualHalf ||
          centerY > mapOriginY + (int16_t)h + markerVisualHalf) {
        lv_obj_add_flag(Maps::canvasArrow, LV_OBJ_FLAG_HIDDEN);
      } else {
        lv_obj_clear_flag(Maps::canvasArrow, LV_OBJ_FLAG_HIDDEN);
      }
    }
    raiseMapLayer(positionOverlay);
  }
  MAPIO_LOG("MAPIO: display invalidateMs=%lu hasCanvas=%d hasArrow=%d\n",
            (unsigned long)(MAPIO_TIME_MS() - displayStartMs),
            Maps::canvasMap != nullptr, Maps::canvasArrow != nullptr);
}

/**
 * @brief Generate Vector Map
 *
 * @param zoom -> Zoom Level
 */
bool Maps::generateVectorMap(uint8_t requestedZoom) {
  (void)recoverRenderWorkerIfNeeded();
  if (canvasMap == nullptr || canvasMapTemp == nullptr ||
      renderWorkerTaskHandle == nullptr) {
    return false;
  }

  zoomLevel = map_transform::clampRuntimeZoom(requestedZoom);
  RenderRequest request;
  if (!buildRenderRequest(zoomLevel, millis(), request)) {
    // Course-up deliberately holds the last good frame until either a valid
    // measured course or route-segment bearing exists. This is a deferred
    // state, not an allocation/render failure and must never become north-up.
    // Return false so the UI scheduler does not mark a request as submitted or
    // clear the dirty state when no immutable job was actually queued.
    return false;
  }
  return submitRenderRequest(request);
}

bool Maps::prepareVectorMapForScreen(uint8_t requestedZoom,
                                     bool guidanceScreenActive) {
  // Only guidance can retain a route occlusion mask. Standalone maps
  // may prepare their first frame even with 3D details enabled.
  const auto &targetStyle = map_profile_protocol::select(
      mapRenderSettings.mapStyle, mapRenderSettings.mapNavigationStyle,
      guidanceScreenActive);
  if (guidanceScreenActive &&
      mapVisualStyle(rendererTuningProfile_, targetStyle.show3DDetails).occludedRoute())
    return false;
  (void)recoverRenderWorkerIfNeeded();
  if (canvasMap == nullptr || canvasMapTemp == nullptr ||
      renderWorkerTaskHandle == nullptr) {
    return false;
  }

  zoomLevel = map_transform::clampRuntimeZoom(requestedZoom);
  RenderRequest request;
  if (!buildRenderRequestForScreen(zoomLevel, millis(), true,
                                   guidanceScreenActive, request)) {
    return false;
  }
  return submitRenderRequest(request);
}

/**
 * @brief Set Waypoint coords in Map
 *
 * @param wptLat -> Waypoint Latitude
 * @param wptLon -> Waypoint Longitude
 */
void Maps::setWaypoint(double wptLat, double wptLon) {
  Maps::destLat = wptLat;
  Maps::destLon = wptLon;
}

/**
 * @brief Refresh current map
 *
 */
void Maps::updateMap() {
  Maps::isPosMoved = true;
}

/**
 * @brief Center map on current GPS location
 *
 * @param lat -> GPS Latitude
 * @param lon -> GPS Longitude
 */
void Maps::centerOnGps(double lat, double lon) {
  Maps::followGps = true;
  Maps::point.x = Maps::lon2x(lon);
  Maps::point.y = Maps::lat2y(lat);
  Maps::isPosMoved = true;

  ESP_LOGI(TAG, "centerOnGps: map center updated");
}

#if MAP_POIS_RUNTIME_ENABLED
void Maps::centerOnCoordinate(double lat, double lon) {
  if (!map_nearby_query::valid({lat, lon})) return;
  followGps = false;
  point.x = lon2x(lon);
  point.y = lat2y(lat);
  isPosMoved = true;
  redrawMap = true;
}
#endif

/**
 * @brief Smooth scroll current map
 *
 * @param dx
 * @param dy
 */
void Maps::scrollMap(int16_t dx, int16_t dy) {
  // Direct displacement without inertia: residual momentum from an earlier
  // drag made the map oscillate.
  const auto worldDelta = map_transform::screenToWorld(
      {static_cast<double>(dx), static_cast<double>(dy)}, zoom,
      visibleMapRotation());
  Maps::point.x += static_cast<int32_t>(std::round(worldDelta.x));
  Maps::point.y += static_cast<int32_t>(std::round(worldDelta.y));
  ESP_LOGI(TAG, "scrollMap: dx=%d dy=%d zoom=%d -> point(%d, %d)", dx, dy,
           zoom, Maps::point.x, Maps::point.y);
  Maps::isPosMoved = true;
  Maps::followGps = false;
}
