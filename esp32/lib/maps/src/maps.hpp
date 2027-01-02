#pragma once

#include <array>
#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <map>
#include <math.h>
#include <memory>
#include <optional>
#include <string>
#include <vector>

#include "../../ble_navigation/firmware_diagnostics_config.hpp"

// #include "../../compass/compass.hpp" // Circular dependency if not careful,
// but likely needed for getHeading
#include "../../ble_navigation/ble_navigation.hpp"
#include "../../storage/storage.hpp"
#include "../../renderer_diagnostics/renderer_diagnostics_policy.hpp"
#include "../../renderer_tuning/renderer_tuning.hpp"
// #include "../../tft/tft.hpp" // Removed or minimal include if possible?
#include "../../utils/src/gpsMath.hpp"
#include "../../utils/src/mapDragPreview.hpp"
#include "../../utils/src/mapRasterWindow.hpp"
#include "lvgl.h"
#include "../../gui/src/mapAvailabilityMessage.hpp"
#include "mapBuildingBlock.hpp"
#include "mapBlockStream.hpp"
#include "mapBuildingPages.hpp"
#include "mapBuildingCoverage.hpp"
#include "mapPoiBlock.hpp"
#include "mapPoiLayout.hpp"
#include "mapNearbyStorage.hpp"
#include "mapNearbyLayout.hpp"
#include "mapNearbyViewport.hpp"

struct RouteSnapshot;
struct BakedRoute;
#include "mapBuildingRenderer.hpp"
#include "mapCamera.hpp"
#include "mapCameraTurn.hpp"
#include "mapContourBlock.hpp"
#include "mapContourLabels.hpp"
#include "mapFontAsset.hpp"
#include "mapLabelBlock.hpp"
#include "mapLabelLayout.hpp"
#include "mapPoseInputPolicy.hpp"
#include "mapPresentation.hpp"
#include "mapProbeDiagnostics.hpp"
#include "mapRenderJob.hpp"
#include "mapSurface.hpp"
#include "mapTerrain.hpp"
#include "mapTransform.hpp"
#include "mapViewPresenter.hpp"
#include "mapVars.h"
#include "../../board/board.hpp"
#include "map_projection.hpp"
#include <Arduino.h>

namespace map_terrain { class LineSurface; }

// The map's runtime zoom level, shared by the UI, BLE settings and the map.
extern uint8_t zoom;

class Maps {
public:
  struct MapAvailabilityTransition {
    bool available = false;
    uint32_t renderDurationMs = 0;
    uint32_t blockLoadMs = 0;
    map_probe_diagnostics::Code code = map_probe_diagnostics::Code::NotRun;
  };

  // The visible base frame against the presented rider, for the family
  // presentation (the e-paper scheduler and status line read it).
  struct CameraState {
    bool hasBase = false;
    bool baseCompatible = false;
    bool mapCoverageAvailable = false;
    bool riderProjected = false;
    bool riderInsideViewport = false;
    double riderOffsetPixels = 0.0;
    double headingDeltaDegrees = 0.0;
    uint32_t baseAcceptedAtMs = 0;
    uint32_t baseFixSequence = 0;
    uint32_t baseCameraSequence = 0;
    bool renderRunning = false;
    bool successorPending = false;
    uint32_t latestRequestedFixSequence = 0;
    bool recoveryPending = false;
  };

  // Provenance of the last published worker frame: the fix it was rendered
  // for, as captured when the request was built.
  struct FramePublication {
    uint32_t cameraSequence = 0;
    uint32_t capturedFixSequence = 0;
    uint32_t capturedFixAtMs = 0;
    double capturedSpeedKmh = 0.0;
    double capturedHeadingDegrees = 0.0;
    bool capturedHeadingValid = false;
  };

private:
  // Vector Map
  static const int32_t MAPBLOCK_MASK =
      (1 << MAPBLOCK_SIZE_BITS) - 1; // ...00000000111111111111
  static const int32_t MAPFOLDER_MASK =
      (1 << MAPFOLDER_SIZE_BITS) - 1; // ...00001111
  struct Coord // Point in geographic (lat,lon) coordinates
  {
    Point32 getPoint32();
    double lat = 0;
    double lng = 0;
  };
  struct Polyline // Polyline struct
  {
    std::vector<Point16, PsramAllocator<Point16>> points;
    BBox bbox;
    uint16_t color;
    uint8_t width;
    uint8_t maxZoom;
    uint8_t typeId; // Feature type: 0=unknown, 1-49=roads, 50-99=paths,
                    // 100+=buildings/nature
  };
  struct Polygon // Polygon struct
  {
    std::vector<Point16, PsramAllocator<Point16>> points;
    BBox bbox;
    uint16_t color;
    uint8_t maxZoom;
    uint8_t typeId; // Feature type: 0=unknown, 100+=buildings, 150+=nature
  };
  struct MapPoints {
    const Point16 *decoded = nullptr;
    const uint8_t *encoded = nullptr;
    size_t count = 0;
    size_t size() const { return count; }
    Point16 operator[](size_t index) const;
  };
  struct GeometryView {
    BBox bbox;
    MapPoints points;
    uint16_t color;
    uint8_t width;
    uint8_t maxZoom;
    uint8_t typeId;
    const void *identity;
  };
  using MapFile = std::unique_ptr<char, decltype(&free)>;
  struct MapReadBuffer;
  // Spatial grid constants for polygon culling optimization
  static const int GRID_BITS = 4;              // 16x16 grid
  static const int GRID_SIZE = 1 << GRID_BITS; // 16 cells per axis
  static const int CELL_SHIFT =
      MAPBLOCK_SIZE_BITS - GRID_BITS; // Shift to get cell index

  struct MapBlock // Map square area of aprox 4096 meters side. Correspond to
                  // one single map file.
  {
    map_probe_diagnostics::Code readCode = map_probe_diagnostics::Code::BlockInvalid;
    size_t geometryBytes() const;
    Point32 offset;
    double mercatorScale = 1.0;
    bool inView = false;
    uint8_t formatVersion = 1;
    // Streets and areas of a binary block; decoded vectors serve ASCII ones.
    bool binary = false;
    map_block_stream::Geometry geometry;
    std::vector<Polyline, PsramAllocator<Polyline>> polylines;
    std::vector<Polygon, PsramAllocator<Polygon>> polygons;
    size_t polygonCount() const;
    size_t polylineCount() const;
    GeometryView polygonAt(size_t index) const;
    GeometryView polylineAt(size_t index) const;
    GeometryView binaryGeometryAt(const uint8_t *record, bool line) const;
    map_label_block::Block labelData;
    // Buildings stay on storage in pages: bands of the block's own building
    // section, or the FMD1 sidecar of a crowded block
    // (docs/fmd-building-pages.md). The directory is made with the block;
    // pages near the view are loaded and dropped by refreshBuildingPages
    // within a fixed byte budget.
    struct BuildingPage {
      uint16_t page = 0;
      MapFile bytes{nullptr, &free};
      map_building_block::PackedBlock data;
      // Record numbers in the block's own section; empty for an FMD1 page.
      MapBuildingVector<uint16_t> records;
      // map_building_pages::sourceKey of a record. Records of the block's own
      // section keep their number in it, whichever page holds them.
      uint32_t keyAt(size_t index) const;
    };
    std::string buildingPagesPath;
    MapBuildingVector<map_building_pages::StoredPage> buildingPageDirectory;
    std::vector<std::unique_ptr<BuildingPage>> residentBuildingPages;
    bool hasResidentPage(uint16_t page) const;
    // The resident record with this key, if any.
    std::optional<map_building_block::PackedBuilding> building(uint32_t key) const;
    void releaseBuildingPages() { residentBuildingPages.clear(); }
    map_poi_block::Block poiData;
    map_contour_block::Block contourData;
#if FIRMWARE_DIAGNOSTICS
    std::vector<map_terrain::Grid, PsramAllocator<map_terrain::Grid>> terrain;
    std::vector<map_terrain::ShadeGrid, PsramAllocator<map_terrain::ShadeGrid>> fineShade;
#endif

    // Spatial grid for polygon culling: grid[cellIndex] = list of polygon
    // indices
    using PolygonGridCell = std::vector<uint16_t, PsramAllocator<uint16_t>>;
    std::vector<PolygonGridCell, PsramAllocator<PolygonGridCell>> polygonGrid;
  };
  struct ViewPort // Vector map viewport structure
  {
    void setCenter(Point32 pcenter);
    void setCenterForCanvas(Point32 pcenter, uint16_t canvasWidth,
                            uint16_t canvasHeight, double rotation);
    void setCenterForCanvas(double centerX, double centerY,
                            uint16_t canvasWidth, uint16_t canvasHeight,
                            double rotation);
    Point32 center;
    double rasterOriginX = 0.0;
    double rasterOriginY = 0.0;
    int32_t rasterCellOffsetX = 0;
    int32_t rasterCellOffsetY = 0;
    BBox bbox;
    uint8_t zoom;
  };
  ViewPort viewPort; // Vector map viewport
  struct MemBlocks   // MemBlocks stored in memory
  {
    std::map<String, u_int16_t> blocks_map; // block offset -> block index
    std::array<MapBlock *, MAPBLOCKS_MAX> blocks;
  };
  MemBlocks memBlocks; // Vector file map memory blocks
  struct MemCache      // MapBlocks memory store
  {
    std::vector<MapBlock *> blocks;
  };

  struct RenderContext {
    ScreenMapRenderSettings style{};
    renderer_tuning::Definition tuning = renderer_tuning::kCurrent;
    uint32_t rendererDiagnosticsWindowId = 0;
    map_transform::WorldPoint measuredGpsWorld{};
    map_transform::WorldPoint presentedWorld{};
    // Screen mode and route/session availability are distinct. The guidance
    // screen may be bird's-eye before a route starts and must still render its
    // configured 3D buildings.
    bool guidanceScreenActive = false;
    bool navigationSessionActive = false;
    bool followPosition = true;
    bool showCurrentPosition = true;
    bool buildings3DEnabled = false;
    uint8_t markerScale = 1;
    uint8_t birdsEyePerspective = 0;
    uint16_t labelViewportWidth = 0;
    uint16_t labelViewportHeight = 0;
    uint16_t labelGutter = 0;
    bool followViewportShift = false;
    bool bakeGuidanceRoute = false;
    uint8_t effectiveRotationMode = 0;
  };

  static constexpr uint16_t MAP_RENDER_OVERSCAN_PIXELS = 96;
  static constexpr uint16_t MAP_RENDER_SAFETY_PIXELS = 16;
  // A round panel keeps a 64-pixel overscan floor (see
  // docs/firmware-map-render-scheduler.md); a rectangular one renders the
  // full overscan.
  static constexpr bool MAP_RENDER_ROUND_VIEWPORT = board::display::round;
  static constexpr uint16_t MAP_RENDER_MINIMUM_OVERSCAN_PIXELS =
      board::display::round ? 64 : MAP_RENDER_OVERSCAN_PIXELS;
  static constexpr uint32_t MAP_RENDER_WORKER_STACK_BYTES = 24576;
  static constexpr uint32_t MAP_RENDER_DECLARED_SLICE_US = 50000;

  struct RasterDiagnostics {
    uint32_t candidateContours = 0;
    uint32_t renderedContourSegments = 0;
    uint32_t suppressedContours = 0;
    uint32_t candidateBuildings = 0;
    uint32_t selectedBuildings = 0;
    uint32_t extrudedBuildings = 0;
    uint32_t flatBuildings = 0;
    uint32_t deferredBuildings = 0;
    uint32_t oversizedBuildings = 0;
    uint32_t renderedBuildings = 0;
    uint32_t extrudedP90DistancePx = 0;
    uint32_t extrudedFarthestDistancePx = 0;
    uint32_t buildingProjectionMs = 0;
    uint32_t buildingDrawMs = 0;
    uint32_t candidatePois = 0;
    uint32_t acceptedPois = 0;
    uint32_t collisionRejectedPois = 0;
    uint32_t offscreenPois = 0;
    uint32_t capacityDeferredPois = 0;
    uint32_t decodedPoiRecords = 0;
    uint32_t decodedPoiBytes = 0;
    uint32_t poiGatherMs = 0;
    uint32_t poiLayoutMs = 0;
    uint32_t poiDrawMs = 0;
    renderer_diagnostics::DrawStageSample drawStages{};
    std::array<uint32_t, 5> acceptedPoiCategories = {};
    uint8_t buildingLimiterFlags = 0;
    bool allocationFallback = false;
  };

  enum class RenderDetail : uint8_t {
    Full, TryStreetPreview, UpgradeStreetPreview, TryExitPreview, UpgradeExitPreview,
    // The streets of the view along a street the rider has just turned into.
    // Like a cold preview, its complete map follows the newest camera.
    TryTurnPreview
  };
  static bool isStreetsOnly(RenderDetail detail) {
    return detail == RenderDetail::TryStreetPreview ||
           detail == RenderDetail::TryExitPreview ||
           detail == RenderDetail::TryTurnPreview;
  }
  static bool isExitPreviewPair(RenderDetail detail) {
    return detail == RenderDetail::TryExitPreview ||
           detail == RenderDetail::UpgradeExitPreview;
  }

  struct RenderRequest {
    map_render_job::Version version{};
    uint32_t requestedAtMs = 0;
    std::optional<map_camera::CameraTurn> cameraTurn;
    double cameraLeadMeters = 0.0;
    map_transform::WorldPoint center{};
    RenderContext context{};
    uint64_t styleSignature = 0;
    uint64_t navigationSignature = 0;
    uint64_t projectionSignature = 0;
    uint32_t screenInstanceID = 0;
    uint32_t screenProfileSignature = 0;
    uint8_t screenType = 0;
    uint8_t zoom = map_transform::kMinimumRuntimeZoom;
    uint16_t viewportWidth = 0;
    uint16_t viewportHeight = 0;
    uint16_t renderWidth = 0;
    uint16_t renderHeight = 0;
    uint16_t overscanPixels = 0;
    uint16_t recoveryRasterInset = 0;
    uint16_t followRasterInset = 0;
    double rigidFollowPixelsPerSecond = 0.0;
    size_t renderStridePixels = 0;
    double rotationRad = 0.0;
    uint32_t cancellationGeneration = 0;
    bool birdsEye = false;
    RenderDetail detail = RenderDetail::Full;
    // Fix provenance, filled by the family's captureRequestProvenance().
    uint32_t capturedFixSequence = 0;
    uint32_t capturedFixAtMs = 0;
    double capturedSpeedKmh = 0.0;
    double capturedHeadingDegrees = 0.0;
    bool capturedHeadingValid = false;
  };

  // Retained with the published raster so live route updates sample the same
  // elevations even as the worker loads and evicts blocks for the next camera.
  struct NavigationTerrain {
    double originHeight = 0;
    double pixelsPerMeter = 0;
    std::vector<map_terrain::Grid, PsramAllocator<map_terrain::Grid>> grids;

    // Lifts `point` onto the terrain height at `world`. Returns nothing where
    // the mesh draws no face (a missing DEM cell or the edge of one), where
    // it leaves a hole.
    std::optional<map_projection::ProjectedPoint> raiseOnSurface(
        map_transform::WorldPoint world, map_projection::ProjectedPoint point) const;
    // As raiseOnSurface, but keeps `point` unraised where no height is known.
    map_projection::ProjectedPoint raise(
        map_transform::WorldPoint world, map_projection::ProjectedPoint point) const;
  };

  using BuildingCoverage = map_building_coverage::Mask<PsramAllocator<uint8_t>>;

  struct RenderResult {
    map_render_job::Version version{};
    uint32_t cancellationGeneration = 0;
    renderer_tuning::Profile tuningProfile = renderer_tuning::Profile::Current;
    uint32_t requestedAtMs = 0;
    uint32_t readyAtMs = 0;
    RenderDetail detail = RenderDetail::Full;
    uint32_t previewSegments = 0;
    std::optional<map_camera::CameraTurn> cameraTurn;
    map_camera::TurnFrameWait turnFrameWait;
    double cameraLeadMeters = 0.0;
    uint32_t sceneGeneration = 0;
    bool sceneReused = false;
    uint8_t effectiveRotationMode = 0;
    uint8_t labelDensity = 0;
    uint8_t labelOrientation = 0;
    map_projection::Projection projection{};
    ViewPort viewport{};
    map_transform::WorldPoint center{};
    uint64_t styleSignature = 0;
    uint64_t navigationSignature = 0;
    uint64_t projectionSignature = 0;
    uint32_t screenInstanceID = 0;
    uint32_t screenProfileSignature = 0;
    uint8_t screenType = 0;
    uint16_t viewportWidth = 0;
    uint16_t viewportHeight = 0;
    uint16_t renderWidth = 0;
    uint16_t renderHeight = 0;
    uint16_t overscanPixels = 0;
    size_t renderStridePixels = 0;
    uint32_t durationMs = 0;
    uint32_t blocksMs = 0;
    uint32_t drawMs = 0;
    uint32_t psramFree = 0;
    uint32_t psramLargest = 0;
    double rotationRad = 0.0;
    bool mapFound = false;
    map_probe_diagnostics::Code unavailableCode = map_probe_diagnostics::Code::NotRun;
    bool followPosition = true;
    RasterDiagnostics raster{};
    std::shared_ptr<const NavigationTerrain> navigationTerrain;
    std::shared_ptr<const BuildingCoverage> buildingCoverage;
    std::shared_ptr<const BakedRoute> bakedRoute;
    uint32_t capturedFixSequence = 0;
    uint32_t capturedFixAtMs = 0;
    double capturedSpeedKmh = 0.0;
    double capturedHeadingDegrees = 0.0;
    bool capturedHeadingValid = false;
  };

  MemCache memCache;               // Worker-owned memory cache
  map_camera::PreparedScene preparedScene;
  std::atomic<size_t> cachedBlockCount{0};
#if FIRMWARE_DIAGNOSTICS
  // Classified by the storage owner. An incomplete legacy probe is unknown.
  std::optional<bool> terrainPackHasGrid;
#endif
  // Set by bindMapStorageRoot() in setup(), before any render or probe.
  String vectorMapFolder;
  map_font_asset::Asset labelFontAsset;
  std::atomic<bool> streetLabelFontHealthy{false};
  std::atomic<bool> nearbyPoiIndexHealthy{false};
  std::vector<map_nearby_coverage::Block> nearbyCoverageBlocks;
  std::atomic<map_font_asset::RuntimeError> streetLabelRuntimeFailure{
      map_font_asset::RuntimeError::None};
  map_building_renderer::FailureRetryCooldown buildingFailureRetryCooldown;
  struct LabelLayoutCacheKey {
    int32_t centerX = 0;
    int32_t centerY = 0;
    int16_t rotationBucket = 0;
    uint16_t screenWidth = 0;
    uint16_t screenHeight = 0;
    uint32_t fontFingerprint = 0;
    uint32_t visibilityMask = 0;
    uint64_t blockSignature = 0;
    uint64_t poiSignature = 0;
    uint8_t zoom = 0;
    uint8_t density = 0;
    uint8_t languageMode = 0;
    uint8_t textSize = 0;
    uint8_t orientation = 0;
    int16_t markerX = 0;
    int16_t markerY = 0;
    uint8_t markerScale = 0;
    bool markerVisible = false;
    bool guidance = false;
    uint64_t cameraSignature = 0;

    bool operator==(const LabelLayoutCacheKey &other) const;
  };
  struct LabelLayoutCache {
    bool valid = false;
    LabelLayoutCacheKey key;
    MapLabelLayoutVector<map_label_layout::Placement> placements;
    map_label_layout::Diagnostics diagnostics;

    void clear() {
      valid = false;
      placements.clear();
      diagnostics = {};
    }
  } labelLayoutCache;
  MapLabelLayoutVector<map_label_layout::ReservedRegion> poiReservedRegions;
  uint64_t poiLayoutSignature = 0;
  Point32 point = viewPort.center; // Vector map GPS position point
  double lat2y(double lat);
  double lon2x(double lon);
  double mercatorX2lon(double x);
  double mercatorY2lat(double y);
  int16_t toScreenCoord(const int32_t pxy, const int32_t screenCenterxy);
  uint32_t idx;
  int16_t parseInt16(char *file);
  void parseStrUntil(char *file, char terminator, char *str);
  bool parseCoords(char *file,
                   std::vector<Point16, PsramAllocator<Point16>> &points);
  BBox parseBbox(String str);
  MapBlock *readMapBlock(String fileName);
  MapBlock *readMapBlockBinary(int fd, size_t fileSize, const std::string &path,
                               uint32_t &readMs);
  bool buildPolygonGrid(
      MapBlock *mblock); // Build spatial grid for polygon culling
  bool fillPolygon(const Polygon &p,
                   map_surface::Rgb565Surface surface);
  bool fillPolygon(
      const Polygon &p, map_surface::Rgb565Surface surface,
      std::vector<int16_t, PsramAllocator<int16_t>> &scanlineNodes,
      BuildingCoverage *buildingCoverage = nullptr, bool elevated = false);
  bool fillPolygon(const Polygon &p, lv_obj_t *canvas);
  void drawLine(map_surface::Rgb565Surface surface, int16_t x1, int16_t y1,
                int16_t x2, int16_t y2, uint16_t color, uint8_t width);
  void drawLine(lv_obj_t *canvas, int16_t x1, int16_t y1, int16_t x2,
                int16_t y2, uint16_t color, uint8_t width);
  bool getMapBlocks(BBox &bbox, MemCache &memCache,
                    map_probe_diagnostics::Code *unavailableCode = nullptr);
  // Keeps the FMD1 building pages nearest the view resident within
  // map_building_pages::kResidentBudgetBytes. Returns false only when
  // cancelled; a page that cannot be read or validated is skipped.
  bool refreshBuildingPages(const BBox &bbox, MemCache &memCache);
  void readBuildingPageDirectory(MapBlock *block, const std::string &basePath);
  bool readVectorMap(ViewPort &viewPort, MemCache &memCache,
                     map_surface::Rgb565Surface surface, uint8_t zoom,
                     double rotation,
                     const map_projection::Projection &projection,
                     const RenderContext &context, bool drawLabels = true,
                     bool suppressBuildings = false,
                     RasterDiagnostics *diagnostics = nullptr,
                     std::shared_ptr<const NavigationTerrain> *navigationTerrain = nullptr,
                     std::shared_ptr<const BuildingCoverage> *buildingCoverage = nullptr,
                     uint32_t *exitPreviewSegments = nullptr);
  bool readVectorMap(ViewPort &viewPort, MemCache &memCache, lv_obj_t *canvas,
                     uint8_t zoom, double rotation,
                     const map_projection::Projection &projection,
                     bool drawLabels = true, bool suppressBuildings = false);
  bool renderRollingRasterCell(double rasterOriginX, double rasterOriginY,
                               int32_t cellOffsetX, int32_t cellOffsetY,
                               uint8_t zoom, double rotation,
                               uint8_t scratchIndex,
                               size_t scratchBaseOffset,
                               bool preserveVisibleState,
                               bool *mapFoundOut = nullptr);
  bool buildRollingRasterWindow(uint8_t zoom, uint16_t viewportWidth,
                                uint16_t viewportHeight, uint64_t signature);
  bool shiftRollingRasterWindow(int8_t directionX, int8_t directionY);
  bool settleRollingRasterWindow();
  map_transform::PixelOffset rollingRasterCenterOffset(Point32 center) const;
  bool preserveVisibleFrameForRollingBuild(uint16_t viewportWidth,
                                           uint16_t viewportHeight,
                                           size_t &scratchBaseOffset);
  void restoreVisibleFrameAfterRollingBuildFailure(uint16_t viewportWidth,
                                                   uint16_t viewportHeight);
  void copyScratchCellToGrid(uint8_t scratchIndex, uint8_t column,
                             uint8_t row, size_t scratchBaseOffset = 0);
  bool shiftGridPixelsHorizontal(int8_t direction);
  bool shiftGridPixelsVertical(int8_t direction);
  void bindRollingRasterCanvas();
  void positionRollingRasterCanvas(Point32 center);
  void updateVisibleVectorViewport();
  void invalidateRollingRasterWindow();
  bool renderRollingForeground();
  void hideRollingForeground();
  void restoreRollingForeground();
  bool rollingRasterCompatible(uint8_t zoom, uint16_t viewportWidth,
                               uint16_t viewportHeight,
                               uint64_t signature) const;
  bool shouldUseRollingRasterWindow(uint8_t zoom) const;
  uint64_t rollingRasterSignature() const;
  double visibleMapRotation() const;
  struct ContourCandidate {
    MapBlock *block = nullptr;
    uint16_t record = 0;
    bool index = false;
    double distance = 0;
  };
  bool admitContours(ViewPort &viewPort, MemCache &memCache, uint8_t zoom,
                     std::array<ContourCandidate, 128> &admitted,
                     size_t &admittedCount, uint32_t &candidates,
                     const map_terrain::LineSurface *terrain = nullptr);
  bool drawContourLabels(
      ViewPort &viewPort, MemCache &memCache, map_surface::LabelSurface surface,
      uint8_t zoom, double rotation, const RenderContext &context,
      const map_projection::Projection *projection,
      const MapLabelLayoutVector<map_label_layout::Placement> &streets = {});
  bool drawFrameLabels(ViewPort &viewPort, MemCache &memCache,
                       map_surface::Rgb565Surface surface, uint8_t zoom,
                       double rotation, const RenderContext &context,
                       const map_projection::Projection &projection,
                       const map_terrain::LineSurface *terrain = nullptr,
                       BuildingCoverage *coverage = nullptr);
#if FIRMWARE_DIAGNOSTICS
  bool drawTerrainLines(ViewPort &viewPort, MemCache &memCache, uint8_t zoom,
                        const RenderContext &context, map_terrain::LineSurface &lines,
                        bool names, RasterDiagnostics *diagnostics);
#endif
  bool drawStreetLabels(ViewPort &viewPort, MemCache &memCache,
                        map_surface::LabelSurface surface, uint8_t zoom,
                        double rotation, const RenderContext &context,
                        const map_projection::Projection *projection = nullptr,
                        const map_terrain::LineSurface *terrain = nullptr);
  bool drawStreetLabels(ViewPort &viewPort, MemCache &memCache,
                        lv_obj_t *canvas, uint8_t zoom, double rotation,
                        const ScreenMapRenderSettings &style);
  RenderContext captureRenderContext(uint32_t nowMs = 0);
  RenderContext captureRenderContextForScreen(uint32_t nowMs,
                                              bool mapVisible,
                                              bool guidanceScreenActive);
  static void renderWorkerTaskThunk(void *argument);
  void renderWorkerLoop();
  struct VectorMapActivationRequest {
    uint32_t sequence = 0;
    std::string folder;
  };
  struct VectorMapActivationCompletion {
    uint32_t sequence = 0;
    std::string folder;
    bool loaded = false;
    map_probe_diagnostics::Result probe;
  };
  bool takeVectorMapActivationRequest(VectorMapActivationRequest &request);
  bool processPendingVectorMapActivation();
  bool processPendingStorageControl();
  bool firstMapRenderPendingLocked() const;
  bool processPendingNearbySearch();
#if MAP_POIS_RUNTIME_ENABLED
  void pauseNearbySearchOnStorageOwner();
#endif
  void (*pendingStorageControl_)(void *) = nullptr;
  void *pendingStorageControlContext_ = nullptr;
  bool pendingStorageControlDeferrable_ = false;
  uint32_t storageControlStartedAtMs_ = 0;
  // A probe that passes its block/font contract may hand the validated label
  // font to the immediately following root switch on the same storage owner.
  map_probe_diagnostics::Result
  probeVectorMapFolderOnStorageOwner(const std::string &folder,
                                     map_font_asset::Asset *validatedFont = nullptr);
  // Deletes every cached block of the shown map; the next draw loads them.
  void dropCachedBlocks();
  bool switchVectorMapFolderOnStorageOwner(
      const std::string &folder, map_font_asset::Asset *validatedFont = nullptr,
      uint8_t probedBlockVersion = 0);
  // Probe, then switch when loadable, validating the label font once.
  map_probe_diagnostics::Result
  activateVectorMapFolderOnStorageOwner(const std::string &folder);
  void finalizeVectorMapFolderSwitchOnUi();
  bool startRenderWorker();
  bool stopRenderWorker();
  bool reclaimRenderWorker();
  bool recoverRenderWorkerIfNeeded();
  bool buildRenderRequest(uint8_t zoom, uint32_t nowMs,
                          RenderRequest &request);
  bool buildRenderRequestForScreen(uint8_t zoom, uint32_t nowMs,
                                   bool mapVisible,
                                   bool guidanceScreenActive,
                                   RenderRequest &request);
  bool submitRenderRequest(const RenderRequest &request);
  bool cameraTurnMatchesRoute(const map_camera::CameraTurn &turn,
                              uint32_t turnRevision, const RouteSnapshot &route);
  void cancelActiveRenderWork(bool discardPending = false);
  bool takeWorkerRequest(RenderRequest &request);
  void discardReadyRenderResult();
  bool publishReadyFrame(uint32_t nowMs);
  bool renderRequestStillCurrent(const RenderRequest &request) const;
  bool renderResultStillCurrent(const RenderResult &result) const;
  void updatePresentedPose(uint32_t nowMs);
  void updatePresentedPoseForScreen(uint32_t nowMs, bool mapVisible);
  void updatePresentedFrameTransform();
  void beginForwardHandoff(const RenderResult &next, uint32_t nowMs);
  void renderLiveForeground();
  void restoreBakedRoute();
  map_projection::ProjectedPoint projectVisibleRider(
      map_transform::WorldPoint rider) const;
  // Defined per display family in mapCameraAmoled.cpp / mapCameraEpaper.cpp:
  // the stable-camera service, the coverage rule a ready frame must meet
  // before publication, and the fix provenance captured into a request.
  void serviceStableCamera(uint32_t nowMs);
  bool readyFrameCovered(const RenderResult &ready, bool projectedValid,
                         double projectedX, double projectedY,
                         double rotationDelta) const;
  void captureRequestProvenance(RenderRequest &request) const;
  bool prepareMapScene(const RenderRequest &request, RenderResult &result);
  bool drawStreetPreview(const RenderRequest &request, RenderResult &result,
                         map_surface::Rgb565Surface surface);
  String mapBlockBasePath(Point32 offset) const;
  void invalidateRenderSemantics(uint32_t nowMs);
  void invalidateRenderSemanticsForScreen(uint32_t nowMs, uint8_t zoom,
                                          bool mapVisible,
                                          bool guidanceScreenActive);
  bool presentationGestureOwnsTransforms() const;
  // Flat standalone pan and pinch: one presentation policy decides what the
  // base image, rider marker and route line show between a gesture and the
  // raster that settles it. Perspective frames, guidance and builds without
  // the stable camera keep the older drag/pinch presentation below.
  bool viewPresenterEligible() const;
  map_view_presenter::Raster viewRaster(const RenderResult &result) const;
  map_view_presenter::Camera requestedViewCamera() const;
  map_view_presenter::ScreenPoint tilePoint(int16_t screenX,
                                            int16_t screenY) const;
  void syncViewPanel();
  void applyRequestedViewCamera(const map_view_presenter::Camera &camera);
  void applyViewPresentation();
  void noteViewRenderFailure(uint32_t nowMs);
  uint64_t styleSignature(const ScreenMapRenderSettings &style) const;
  uint64_t navigationSignatureForScreen(bool guidanceScreenActive) const;
  uint64_t projectionSignature(uint8_t zoom, uint16_t viewportWidth,
                               uint16_t viewportHeight, bool birdsEye,
                               uint8_t perspective) const;
  map_projection::Projection makeRequestProjection(
      const RenderRequest &request) const;
  void getPosition(double lat, double lon);

  mutable SemaphoreHandle_t renderStateMutex = nullptr;
  TaskHandle_t renderWorkerTaskHandle = nullptr;
  map_render_job::LatestWins renderJobs;
  RenderRequest latestRenderRequest{};
  // Captured with renderJobs.active() under renderStateMutex.
  std::optional<map_camera::CameraTurn> activeCameraTurn_;
  // Bearing of the active full Course Up frame, unless it prepares a turn.
  std::optional<double> activeCourseBearing_;
  map_camera::TurnedAwayStop turnedAwayStop_;
  RenderResult readyRenderResult{};
  bool latestRenderRequestValid = false;
  uint32_t lastTakenRenderSequence = 0;
  bool readyRenderResultValid = false;
  bool framePublicationPending = false;
  // UI owner only. Zero delay means no surface creation retry is pending.
  uint32_t surfaceAttemptMs_ = 0;
  uint32_t surfaceRetryMs_ = 0;
  static constexpr uint8_t kPersistentBlockMemoryPressureFailures = 2;
  bool renderFailurePending = false;
  std::atomic<bool> blockMemoryPressure_{false};
  std::atomic<uint8_t> blockMemoryPressureFailures_{0};
  std::atomic<uint32_t> blockRetrySinceMs_{0};
  VectorMapActivationRequest pendingVectorMapActivation{};
  VectorMapActivationCompletion completedVectorMapActivation{};
  bool pendingVectorMapActivationValid = false;
  bool completedVectorMapActivationValid = false;
  struct NearbySearchRequest {
    uint32_t sequence = 0;
    map_nearby_query::Position rider{};
    uint32_t selectedMask = 0;
    double radiusM = 10000.0;
  } pendingNearbySearch{};
  struct NearbySearchCompletion {
    uint32_t sequence = 0;
    map_nearby_storage::SearchResult result{};
  } readyNearbySearch{};
  std::atomic<uint32_t> nearbySearchGeneration{0};
  bool pendingNearbySearchValid = false;
  bool readyNearbySearchValid = false;
#if MAP_POIS_RUNTIME_ENABLED
  NearbySearchRequest activeNearbyRequest{};
  std::unique_ptr<map_nearby_storage::SearchCursor> activeNearbyCursor;
  map_nearby_viewport::Bookmark nearbyViewport;
#endif
  uint32_t vectorMapActivationSequence = 0;
  bool publishedMapFrame = false;
  bool publishedMapFound = false;
  bool mapAvailabilityKnown = false;
  bool mapAvailabilityAvailable = false;
  bool mapAvailabilityTransitionPending = false;
  MapAvailabilityTransition mapAvailabilityTransition{};
  uint32_t lastCompletedRenderDurationMs = 1000;
  // Published with the front-buffer swap, read when the worker claims a job.
  struct RigidFollowReference {
    map_render_job::Version version;
    uint64_t projectionSignature;
    uint32_t drawMs;
    map_transform::WorldPoint center;
    double bearing;
  };
  std::optional<RigidFollowReference> rigidFollowReference_;
#if FIRMWARE_DIAGNOSTICS
  uint32_t lastMovingCameraSampleMs_ = 0;
#endif
#if DEVICE_REMOTE_DEBUG
  uint32_t lastColdMapPanelSequence_ = 0;
#endif
  uint32_t navigationEpoch = 1;
  uint32_t styleEpoch = 1;
  uint32_t mapEpoch = 1;
  uint32_t projectionEpoch = 1;
  uint64_t lastStyleSignature = 0;
  uint64_t lastNavigationSignature = 0;
  uint64_t lastProjectionSignature = 0;
  renderer_tuning::Profile rendererTuningProfile_ =
      renderer_tuning::kDefaultProfile;
  uint64_t lastHeadingSessionSignature = 0;
  uint32_t headingSessionEpoch = 1;
  map_pose_input_policy::Tracker poseInputTracker;
  map_presentation::Presenter posePresenter;
  std::optional<uint32_t> lastStoppedCameraFixMs_;
  map_camera::ExpiredTurnRetryGuard expiredTurnRetry_;
  bool exitRecoveryPending_ = false;
  bool screenEntryPending_ = false;
  // The rotation of the last course-up request built from a real course.
  bool lastCourseUpRotationValid_ = false;
  double lastCourseUpRotationRad_ = 0.0;
  uint32_t lastExitRecoveryAttemptMs_ = 0;
  map_presentation::HeadingResolver headingResolver;
  map_presentation::PresentedPose presentedPose{};
  bool hasPresentedPose = false;
  uint32_t predictionExhaustionCount = 0;
  uint32_t lastPredictionExhaustedMs = 0;
  uint64_t lastFramePresentationSignature = 0;
  uint64_t lastForegroundPresentationSignature = 0;
  map_presentation::ScreenPoint stableViewportShift{};
  map_camera::ForwardHandoff forwardHandoff_{};
  int shownForwardHandoffOffset_ = 0;
  RenderResult visibleRenderResult{};
  map_camera::Lag cameraLag;
  uint32_t lastCameraRequestMs = 0;
  renderer_diagnostics::CameraSample cameraEvidence{};
  // Filtered camera heading set by the family scheduler (the e-paper); never
  // valid where the family does not set it.
  double cameraHeadingDegrees_ = 0.0;
  bool cameraHeadingValid_ = false;
  uint32_t visibleFrameAcceptedAtMs_ = 0;
  FramePublication framePublication_{};
  bool recoveryPending_ = false;
  std::atomic<bool> shutdownAdmissionClosed_{false};
  std::atomic<bool> renderWorkerShutdown{false};
  std::atomic<bool> renderWorkerExited{true};
  std::atomic<bool> renderWorkerRestartAfterExit{false};

  // Common
  static const uint16_t tileHeight = 466;        // Tile 9x9 Height Size
  static const uint16_t tileWidth = 466;         // Tile 9x9 Width Size
  uint16_t wptPosX, wptPosY; // Waypoint position on screen map
  lv_obj_t *positionOverlay = nullptr; // Map notice, rider arrow and friend layer
  map_availability::Message mapMessage;
  lv_obj_t *canvasArrow;     // Canvas for Navigation Arrow in map
  lv_obj_t *canvasForeground; // Viewport labels/route above rolling map cells
  lv_obj_t *canvasMapTemp;   // Full map canvas (not showed)
  lv_obj_t *canvasMap;       // Screen map canvas (showed)
  double prevLat, prevLon;   // Previous Latitude and Longitude
  double destLat, destLon;   // Waypoint destination latitude and longitude
  uint8_t zoomLevel;         // Zoom level for map display
  std::atomic<bool> isMapFound{false}; // Worker-owned map-block load state
  struct tileBounds          // Map boundaries structure
  {
    double lat_min;
    double lat_max;
    double lon_min;
    double lon_max;
  };
  tileBounds totalBounds; // Map boundaries
  bool isCoordInBounds(double lat, double lon, tileBounds bound);
  void coords2map(double lat, double lon, tileBounds bound, uint16_t *pixelX,
                  uint16_t *pixelY);
  void resetPinchPresentationVisuals();

  struct PinchZoomOutBackdrop {
    bool prepared = false;
    uint8_t baseZoom = map_transform::kMinimumRuntimeZoom;
    uint8_t renderZoom = map_transform::kMaximumRuntimeZoom;
    Point32 center = {0, 0};
    double rotation = 0.0;
    uint16_t canvasHeight = 0;
  } pinchZoomOutBackdrop;

  struct PinchPresentation {
    bool active = false;
    bool settlementPending = false;
    bool capturedFollowGps = true;
    uint8_t baseZoom = map_transform::kMinimumRuntimeZoom;
    Point32 baseCenter = {0, 0};
    double baseRotation = 0.0;
    int16_t initialMidpointX = 0;
    int16_t initialMidpointY = 0;
    int16_t canvasBaseX = 0;
    int16_t canvasBaseY = 0;
    int16_t pivotLocalX = 0;
    int16_t pivotLocalY = 0;
    int16_t backdropBaseX = 0;
    int16_t backdropBaseY = 0;
    int16_t backdropPivotLocalX = 0;
    int16_t backdropPivotLocalY = 0;
    int16_t anchorScreenX = 0;
    int16_t anchorScreenY = 0;
    int16_t markerBaseX = 0;
    int16_t markerBaseY = 0;
    bool hasZoomOutBackdrop = false;
    uint8_t zoomOutBackdropZoom = map_transform::kMaximumRuntimeZoom;
    double finalPreviewRatio = 1.0;
    int16_t finalMidpointX = 0;
    int16_t finalMidpointY = 0;
  } pinchPresentation;

  struct RollingRasterWindow {
    bool valid = false;
    uint8_t zoom = map_transform::kMaximumRuntimeZoom;
    uint8_t gridRadius = map_raster_window::kGridRadius;
    uint8_t gridSpan = map_raster_window::kGridSpan;
    uint16_t tileWidth = map_raster_window::kCellExtentPx;
    uint16_t tileHeight = map_raster_window::kCellExtentPx;
    uint16_t viewportWidth = 0;
    uint16_t viewportHeight = 0;
    double rotation = 0.0;
    double phaseOriginX = 0.0;
    double phaseOriginY = 0.0;
    int32_t originPhaseOffsetX = 0;
    int32_t originPhaseOffsetY = 0;
    uint64_t signature = 0;
  } rollingRasterWindow;
  bool rollingForegroundReady = false;

  map_drag_preview::Controller dragPreviewController;
  map_projection::Projection visibleProjection;
  bool hasVisibleProjection = false;
  bool deferredVectorRedraw = false;
  struct DragPresentation {
    uint8_t baseZoom = map_transform::kMinimumRuntimeZoom;
    int16_t canvasBaseX = 0;
    int16_t canvasBaseY = 0;
    int16_t markerBaseX = 0;
    int16_t markerBaseY = 0;
    bool hasBackdrop = false;
    uint8_t backdropZoom = map_transform::kMaximumRuntimeZoom;
    bool usesRollingRaster = false;
    bool waitsForRollingRaster = false;
    Point32 baseCenter = {};
    double baseRotation = 0.0;
    int32_t baseRasterOffsetX = 0;
    int32_t baseRasterOffsetY = 0;
    map_drag_preview::FrontFrameDrag frontFrame{};
    map_drag_preview::Offset presentedOffset = {};
  } dragPresentation;

  map_view_presenter::Presenter viewPresenter;
  // The base image currently carries a presenter transform that the first
  // tick back at rest must take off again.
  bool viewPresentationApplied_ = false;
  bool viewExhaustionReported_ = false;
  // A released drag waits kSettlementDelayMs before its camera is requested,
  // so a quick second drag does not start a render it will supersede.
  bool viewPanSettling_ = false;
  uint32_t viewPanReleasedAtMs_ = 0;

  void applyDragPreviewOffset(map_drag_preview::Offset offset);
  Point32 dragPreviewVisibleCenter() const;
  void syncDragPreviewCenterToPresentedOffset();
  void rebaseRollingDragAtVisibleEndpoint();
  void resetDragPresentationVisuals();

public:
  struct VectorMapActivationResult {
    std::string folder;
    bool loaded = false;
    map_probe_diagnostics::Result probe;
  };
  uint16_t mapScrWidth;   // Screen map size width
  uint16_t mapScrFull;    // Screen map size height (always full screen)
  bool redrawMap = true;  // Flag to indicate need redraw Map
  bool isPosMoved = true; // Flag when current position changes (vector map)
  bool followGps = true;  // Flag to indicate if map follow GPS signal

  Maps();
  void initMap(uint16_t mapWidth, uint16_t mapHeight);
  // Called once by setup() with Storage::mapStorageRoot(), before any render.
  // Sets the legacy default folder without touching storage.
  void bindMapStorageRoot(const char *root);
  // Boot-time activation on the UI task before the render worker owns storage.
  // Returns the probe result; RootSwitchFailed means the old root remains.
  map_probe_diagnostics::Result
  activateVectorMapFolderDetailed(const std::string &folder);
  bool requestVectorMapFolderActivation(const std::string &folder);
  // Bounded command admission; callback/context must live through completion.
  // Runs between jobs on the sole map storage owner, never on the UI task.
  bool requestStorageControl(void (*work)(void *), void *context,
                             bool deferrable = false);
  bool shouldDeferLibraryRefresh() const;
  bool shouldYieldLibraryScan() const;
  uint32_t requestNearbySearch(map_nearby_query::Position rider,
                               uint32_t selectedMask, double radiusM);
  void cancelNearbySearch();
  bool nearbySearchIsCurrent(uint32_t sequence) const {
    return sequence != 0 && sequence ==
        nearbySearchGeneration.load(std::memory_order_acquire) &&
        !renderWorkerShutdown.load(std::memory_order_acquire);
  }
  bool takeNearbySearchResult(uint32_t &sequence,
                              map_nearby_storage::SearchResult &result);
  bool projectNearbyResult(const map_nearby_query::Result &place,
                           map_nearby_layout::Input &projected) const;
  bool nearbyIndexHealthy() const {
    return nearbyPoiIndexHealthy.load(std::memory_order_acquire);
  }
#if MAP_POIS_RUNTIME_ENABLED
  void beginNearbyViewport() { nearbyViewport.capture(followGps, point); }
  void endNearbyViewport() {
    if (nearbyViewport.restore(followGps, point)) {
      isPosMoved = true;
      redrawMap = true;
    }
  }
#endif
  uint32_t currentMapEpoch() const { return mapEpoch; }
  bool pollShutdownQuiescence();
  bool takeVectorMapFolderActivationResult(VectorMapActivationResult &result);
  void releaseRouteCoverageOnScreenExit();
  void deleteMapScrSprites();
  void createMapScrSprites();
  renderer_diagnostics::CameraSample captureCameraMetadata() const;
  void noteMapPanelPresented();
#if DEVICE_REMOTE_DEBUG
  void noteColdMapPanelFlush(uint32_t nowMs);
#endif
  bool generateVectorMap(uint8_t zoom);
  bool prepareVectorMapForScreen(uint8_t zoom, bool guidanceScreenActive);
  bool serviceRenderPipeline(uint32_t nowMs);
  bool hasPendingRenderForCurrentScreen() const;
  bool takeFramePublication();
  bool takeFramePublication(FramePublication &publication);
  CameraState captureCameraState() const;
  void setCameraHeading(double degrees, bool valid);
  uint32_t visibleCameraSequence() const {
    return publishedMapFrame ? visibleRenderResult.version.sequence : 0;
  }
  bool takeRenderFailure();
  bool takeMapAvailabilityTransition(MapAvailabilityTransition &transition);
  bool hasPublishedMapFrame() const { return publishedMapFrame; }
  // Set while a screen switch keeps the map hidden until a frame built for
  // the new screen is published (see showMainTile in mainScr.cpp).
  void setScreenEntryPending(bool pending) { screenEntryPending_ = pending; }
  bool blockMemoryPressure() const {
    return blockMemoryPressure_.load(std::memory_order_acquire);
  }
  bool persistentBlockMemoryPressure() const {
    return blockMemoryPressure_.load(std::memory_order_acquire) &&
           blockMemoryPressureFailures_.load(std::memory_order_acquire) >=
               kPersistentBlockMemoryPressureFailures;
  }
  bool surfaceRetryPending() const { return surfaceRetryMs_ != 0; }
  bool hasMapCanvas() const { return canvasMap != nullptr; }
#if DEVICE_REMOTE_DEBUG
  bool positionMarkerArea(lv_area_t &area) const;
#endif
  void displayMap();
  void updatePositionOverlay();
  void updateSocialOverlay();
  void setWaypoint(double wptLat, double wptLon);
  void updateMap();
  void centerOnGps(double lat, double lon);
  void centerOnCoordinate(double lat, double lon);
  void scrollMap(int16_t dx, int16_t dy);
  bool preparePinchZoomOutBackdrop(uint8_t baseZoom);
  bool hasPinchZoomOutBackdrop(uint8_t baseZoom) const;
  void invalidatePinchZoomOutBackdrop();
  bool beginDragPreview(uint8_t baseZoom);
  void updateDragPreview(int16_t sessionDx, int16_t sessionDy);
  void commitDragPreview(int16_t sessionDx, int16_t sessionDy,
                         uint32_t nowMs);
  void handoffDragPreviewToPinch();
  void cancelDragPreview();
  void finishDragSettlement();
  // Lifecycle reset of the flat gesture presentation: the map screen was left
  // or rebuilt, so no held view, wait or ease may outlive it.
  void resetViewPresentation();
  bool dragPreviewBlocksMapRender(uint32_t nowMs) const {
    if (viewPresenter.phase() == map_view_presenter::Phase::Panning)
      return true;
    if (viewPanSettling_ &&
        static_cast<uint32_t>(nowMs - viewPanReleasedAtMs_) <
            map_drag_preview::kSettlementDelayMs)
      return true;
    // A failed render for an awaited camera is retried on a backoff rather
    // than as fast as the scheduler can ask.
    if (!viewPresenter.retryDue(nowMs))
      return true;
    // A prepared standalone-Map raster should start replenishing its edge on
    // the first update after release. The generic delay is useful for legacy
    // viewport rerenders, but here it only lets a rapid second drag consume
    // the remaining prepared margin before recycling begins.
    const uint32_t settlementDelay =
        dragPresentation.usesRollingRaster
            ? 0
            : map_drag_preview::kSettlementDelayMs;
    return dragPreviewController.blocksRender(nowMs, settlementDelay);
  }
  bool isDragPreviewActive() const {
    return dragPreviewController.active() ||
           viewPresenter.phase() == map_view_presenter::Phase::Panning;
  }
  bool isDragSettlementPending() const {
    return dragPreviewController.settlementPending();
  }
  // True while the standalone map shows anything but an accepted raster as
  // rendered: a finger is down, a raster is awaited, or a residual is easing.
  bool isViewPresentationEngaged() const { return viewPresenter.engaged(); }
  bool beginPinchPreview(int16_t midpointX, int16_t midpointY,
                         uint8_t baseZoom);
  void updatePinchPreview(double previewRatio, int16_t midpointX,
                          int16_t midpointY);
  void cancelPinchPreview();
  // Returns the zoom now being asked for. On the flat standalone map that is
  // the runtime zoom nearest to the picture the fingers left on screen, which
  // differs from the recognizer's target when the pinch began on a frame that
  // was still waiting for an earlier request.
  uint8_t commitPinchZoom(uint8_t targetZoom, double finalPreviewRatio,
                          int16_t finalMidpointX, int16_t finalMidpointY);
  void finishPinchSettlement();
  bool isPinchPreviewActive() const {
    return pinchPresentation.active || isViewPinchActive();
  }
  bool isViewPinchActive() const {
    return viewPresenter.phase() == map_view_presenter::Phase::Pinching;
  }
  bool isPinchSettlementPending() const {
    return pinchPresentation.settlementPending;
  }
  bool takeDeferredVectorRedraw() {
    const bool pending = deferredVectorRedraw;
    deferredVectorRedraw = false;
    return pending;
  }

  // Map rotation
  enum RotationMode { ROT_NORTH_UP = 0, ROT_COURSE_UP = 1 };
  RotationMode rotationMode = ROT_NORTH_UP;
  double rotationRad = 0; // Current rotation in radians
  void toggleRotationMode();
  void updateArrowColor();
  bool debugIsMapFound() const { return publishedMapFound; }
  uint32_t debugPredictionAgeMs() const {
    return hasPresentedPose ? presentedPose.predictionAgeMs : 0U;
  }
  bool debugPredictionGraceActive() const {
    return hasPresentedPose && presentedPose.predictionGraceActive;
  }
  bool debugPredictionExhausted() const {
    return hasPresentedPose && presentedPose.predictionExhausted;
  }
  uint32_t debugPredictionExhaustionCount() const {
    return predictionExhaustionCount;
  }
  uint32_t debugLastPredictionExhaustedMs() const {
    return lastPredictionExhaustedMs;
  }
  size_t debugCachedBlockCount() const {
    return cachedBlockCount.load(std::memory_order_acquire);
  }
  bool debugStreetLabelFontHealthy() const {
    return streetLabelFontHealthy.load(std::memory_order_acquire);
  }
  bool setRendererTuningProfile(renderer_tuning::Profile profile,
                                uint32_t nowMs);
  renderer_tuning::Profile rendererTuningProfile() const {
    return rendererTuningProfile_;
  }
  bool takeStreetLabelRuntimeFailure(std::string &code);
};
