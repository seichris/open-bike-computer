// Host stand-in for lib/maps/src/maps.hpp (render harness). mainScr.hpp
// includes it for the map tile, which the harness does not render: the map
// is drawn by the tile renderer, not by LVGL widgets. Only what the e-paper's
// own UI (epaper_ui.cpp) asks of the map view is declared; runtime_stubs.cpp
// answers from render_state.
#pragma once

#include <cstdint>

class Maps {
public:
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
