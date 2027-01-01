#pragma once

/**
 * @file route_overlay.hpp
 * @brief Route overlay for displaying Apple Maps route on OSM vector map
 *
 * Receives compressed route geometry from iOS app via BLE and renders
 * as a thick blue line overlay on the existing vector map.
 */

#include "../utils/src/psram_allocator.hpp"
#include "../maps/src/map_projection.hpp"
#include "../maps/src/mapSurface.hpp"
#include "../maps/src/mapBuildingCoverage.hpp"
#include "navigation_visual_style.hpp"
#include "../ble_navigation/route_reference_track_protocol.hpp"
#include "../ble_navigation/device_capabilities_protocol.hpp"
#include "lvgl.h"
#include <Arduino.h>
#include <array>
#include <cstdint>
#include <memory>
#include <vector>

/**
 * @brief Geographic point in microdegrees (lat/lon * 1,000,000)
 */
struct GeoPoint {
  int32_t lat; // Latitude * 1,000,000 (microdegrees)
  int32_t lon; // Longitude * 1,000,000 (microdegrees)
};

static constexpr size_t ROUTE_SNAPSHOT_MAX_POINTS = 128;

/** Immutable, bounded copy captured by the UI before a render job starts. */
struct RouteSnapshot {
  std::array<GeoPoint, ROUTE_SNAPSHOT_MAX_POINTS> points{};
  uint16_t count = 0;
  uint32_t revision = 0;

  constexpr bool hasRoute() const { return count >= 2; }
};

/**
 * Maps points from the immutable base-frame projection into the live viewport.
 * The base image uses the same pivot, target, and rotation delta through LVGL.
 */
struct RoutePresentationTransform {
  double inputPivotX = 0.0;
  double inputPivotY = 0.0;
  double outputPivotX = 0.0;
  double outputPivotY = 0.0;
  double rotationRad = 0.0;
  // Magnification about the output pivot. 1 except while the standalone map
  // holds a scaled frame between a pinch and the raster that settles it.
  double scale = 1.0;
  const void *elevationContext = nullptr;
  map_projection::ProjectedPoint (*raiseForElevation)(
      const void *, map_transform::WorldPoint,
      map_projection::ProjectedPoint) = nullptr;
  // Spacing of the height grid behind raiseForElevation, in world units.
  // Segments are split at its lines so the route follows the drawn surface
  // instead of bridging dips between distant points. 0 leaves them whole.
  double elevationGridStep = 0.0;
};

// UI-owned. The world points survive camera changes. Raster reuse additionally
// requires the previous canvas and the exact same ordered pixel commands.
class LiveRouteCache {
public:
  enum class Action { Direct, Paint, Reuse };
  Action prepare(const RouteSnapshot &route, const map_projection::Projection &projection,
               uint8_t width, map_transform::WorldPoint rider,
               const RoutePresentationTransform &presentation,
               uint64_t scene, bool canvasValid, bool hasReferenceTrack = false);
  void draw(map_surface::Rgb565A8Surface surface, bool smoothEdges,
            map_building_coverage::RouteOcclusion occlusion);
  // Called before Paint only. Direct drawing clears and owns the whole layer.
  size_t clearPreviousAlpha(map_surface::Rgb565A8Surface surface) const;
  void invalidate() {
    painted_ = false;
    previous_ = {};
  }

private:
  struct Stroke {
    int16_t x1, y1, x2, y2;
    uint8_t width;
    bool operator==(const Stroke &other) const {
      return x1 == other.x1 && y1 == other.y1 && x2 == other.x2 &&
             y2 == other.y2 && width == other.width;
    }
  };
  std::array<map_transform::WorldPoint, ROUTE_SNAPSHOT_MAX_POINTS> world_{};
  std::array<Stroke, ROUTE_SNAPSHOT_MAX_POINTS> strokes_{};
  uint64_t scene_ = 0;
  uint32_t revision_ = 0;
  uint16_t points_ = 0, count_ = 0;
  bool painted_ = false;
  map_surface::Rgb565A8Surface previous_{};
  int32_t left_ = 0, top_ = 0, right_ = 0, bottom_ = 0;
};

struct BakedRoute {
  struct Pixel {
    uint32_t offset;
    uint16_t baseColor;
  };
  std::vector<Pixel, PsramAllocator<Pixel>> underlay;
  uint8_t width = 0;

  void restore(uint16_t *pixels) const {
    for (const auto &pixel : underlay)
      pixels[pixel.offset] = pixel.baseColor;
  }
};

/**
 * @brief Route overlay manager for rendering iOS route on ESP32 map
 */
class RouteOverlay {
public:
  RouteOverlay() = default;

  /**
   * @brief Parse compressed route geometry received from iOS via BLE
   *
   * Format: [StartLat:4][StartLon:4][DeltaLat:2][DeltaLon:2]...
   * All values are little-endian.
   *
   * @param data Pointer to compressed route data
   * @param len Length of data in bytes
   */
  bool parseRouteData(const uint8_t *data, size_t len);

  /** Exact, allocation-free comparison against the accepted route. */
  bool matchesRouteData(const uint8_t *data, size_t len) const;

  /**
   * @brief Draw route overlay on LVGL canvas
   *
   * Uses the same immutable projection as the base vector map so the route
   * remains aligned in both flat and bird's-eye modes.
   *
   * @param canvas LVGL canvas object to draw on
   * @param projection Projection snapshot used for the current map frame
   * @return true when the saved route under a detour was drawn as well
   */
  bool drawRoute(lv_obj_t *canvas,
                 const map_projection::Projection &projection);

  /** Capture a fixed-size immutable route for a worker or UI presentation. */
  RouteSnapshot snapshot() const;

  /**
   * Draw a snapshot to a raw surface.  No LVGL object is touched.  When a
   * presented rider coordinate is supplied, the first route segment begins at
   * that exact world point and continues from the nearest forward segment.
   */
  static void drawSnapshot(
      const RouteSnapshot &snapshot, map_surface::Rgb565Surface surface,
      const map_projection::Projection &projection, uint8_t baseLineWidth,
      const map_transform::WorldPoint *presentedWorld = nullptr,
      const RoutePresentationTransform *presentation = nullptr);

  /** Draw the route directly into RGB565+A8 without scanning the color plane. */
  static void drawSnapshot(
      const RouteSnapshot &snapshot, map_surface::Rgb565A8Surface surface,
      const map_projection::Projection &projection, uint8_t baseLineWidth,
      const map_transform::WorldPoint *presentedWorld = nullptr,
      const RoutePresentationTransform *presentation = nullptr,
      bool smoothEdges = false,
      map_building_coverage::RouteOcclusion occlusion = {});

  static std::shared_ptr<const BakedRoute> bakeSnapshot(
      const RouteSnapshot &snapshot, map_surface::Rgb565Surface surface,
      const map_projection::Projection &projection, uint8_t baseLineWidth,
      const map_transform::WorldPoint &rider,
      map_building_coverage::RouteOcclusion occlusion);

  /**
   * @brief Clear all route points
   */
  void clear();

  /**
   * @brief Check if route data is loaded
   * @return true if route has at least 2 points
   */
  bool hasRoute() const;

  /**
   * @brief Get number of points in current route
   */
  size_t getPointCount() const;

  /** Monotonic content revision for invalidating prepared raster map cells. */
  uint32_t revision() const;

  /**
   * @brief Estimate route bearing near a current GPS position.
   *
   * @param lat Current latitude in degrees
   * @param lon Current longitude in degrees
   * @param headingDeg Output route segment bearing in degrees, 0-359
   * @return true when a usable route segment was found
   */
  bool headingNear(double lat, double lon, uint16_t &headingDeg) const;

private:
  mutable portMUX_TYPE routeMutex = portMUX_INITIALIZER_UNLOCKED;
  std::vector<GeoPoint, PsramAllocator<GeoPoint>> points;
  uint32_t revisionCounter = 0;

  /**
   * @brief Draw a single line segment with thickness
   */
  void drawThickLine(uint16_t *buf, int32_t bufW, int32_t bufH, uint32_t stride,
                     int16_t x1, int16_t y1, int16_t x2, int16_t y2,
                     uint16_t color, int16_t thickness);

};

// Global route overlay instance
extern RouteOverlay routeOverlay;

/** Immutable copy of the reference track for one foreground draw. */
struct RouteReferenceTrackSnapshot {
  std::array<GeoPoint, route_reference_track_protocol::MAXIMUM_POINTS> points{};
  uint16_t count = 0;
  uint32_t revision = 0;

  constexpr bool hasTrack() const { return count >= 2; }
};

/**
 * The saved route around a temporary detour (RTK1). It is drawn unanchored,
 * in a muted style, under the guidance line (the detour window on 2A6F).
 * Fixed storage: no allocation on the BLE path.
 */
class RouteReferenceTrack {
public:
  /**
   * False in builds that never advertise RTK1 (every production profile):
   * renderers then compile out the reference-track snapshot, draw and opacity
   * pass, so those frames match a build without the feature.
   */
  static constexpr bool ENABLED =
      device_capabilities_protocol::ROUTE_REFERENCE_TRACK_ENABLED;

  /** Applies a parsed frame; returns true when the stored track changed. */
  bool apply(const route_reference_track_protocol::Frame &frame);
  /** Returns true when a track was removed. */
  bool clear();
  struct State {
    uint32_t revision;
    bool hasTrack;
  };
  State state() const;
  bool hasTrack() const { return state().hasTrack; }
  RouteReferenceTrackSnapshot snapshot() const;

  /** Muted line width derived from the guidance line width. */
  static uint8_t lineWidth(uint8_t routeLineWidth);

  static void drawSnapshot(const RouteReferenceTrackSnapshot &snapshot,
                           map_surface::Rgb565Surface surface,
                           const map_projection::Projection &projection,
                           uint8_t routeLineWidth,
                           const RoutePresentationTransform *presentation = nullptr);
  static void drawSnapshot(const RouteReferenceTrackSnapshot &snapshot,
                           map_surface::Rgb565A8Surface surface,
                           const map_projection::Projection &projection,
                           uint8_t routeLineWidth,
                           const RoutePresentationTransform *presentation = nullptr);

private:
  mutable portMUX_TYPE trackMutex = portMUX_INITIALIZER_UNLOCKED;
  std::array<GeoPoint, route_reference_track_protocol::MAXIMUM_POINTS> points{};
  uint16_t count = 0;
  uint32_t revisionCounter = 0;
};

extern RouteReferenceTrack routeReferenceTrack;
