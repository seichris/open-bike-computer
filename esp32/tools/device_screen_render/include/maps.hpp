// Host stand-in for lib/maps/src/maps.hpp (render harness). mainScr.hpp
// includes it for the map tile, which the harness does not render: the map
// is drawn by the tile renderer, not by LVGL widgets. The POI scene supplies a
// deterministic GPS fix and map-worker replies to exercise the live UI.
#pragma once

#include <cstdint>
#if MAP_POIS_RUNTIME_ENABLED
#include "../../../lib/maps/src/mapNearbyLayout.hpp"
#include "../../../lib/maps/src/mapNearbyStorage.hpp"
#endif

class Maps {
public:
#if MAP_POIS_RUNTIME_ENABLED
  unsigned requests = 0;
  bool ready = false;
  map_nearby_storage::SearchResult reply;
  void beginNearbyViewport() {}
  void cancelNearbySearch() {}
  void endNearbyViewport() {}
  void centerOnCoordinate(double, double) {}
  bool hasPublishedMapFrame() const { return true; }
  bool isDragPreviewActive() const { return false; }
  bool isDragSettlementPending() const { return false; }
  bool isViewPresentationEngaged() const { return false; }
  uint32_t currentMapEpoch() const { return 1; }
  bool nearbySearchIsCurrent(uint32_t sequence) const { return sequence == requests; }
  uint32_t requestNearbySearch(map_nearby_query::Position, uint32_t, double) {
    return ++requests;
  }
  bool takeNearbySearchResult(uint32_t &sequence, map_nearby_storage::SearchResult &out) {
    if (!ready) return false;
    ready = false;
    out = reply;
    sequence = requests;
    return true;
  }
  bool projectNearbyResult(const map_nearby_query::Result &item,
                           map_nearby_layout::Input &out) const {
    out.projected = true;
    out.x = 235;
    out.y = 230;
    out.category = item.category;
    out.directDistanceM = item.directDistanceM;
    return true;
  }
#endif
  struct CameraState {
    bool hasBase = false;
    bool baseCompatible = false;
    bool mapCoverageAvailable = false;
    bool riderProjected = false;
    bool riderInsideViewport = false;
    bool recoveryPending = false;
  };
  CameraState captureCameraState() const;
  void centerOnGps(double lat, double lon);
};
