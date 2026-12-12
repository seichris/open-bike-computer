/**
 * @file settings.hpp
 * @author Jordi Gauchía (jgauchia@jgauchia.com)
 * @brief  Settings functions
 * @version 0.2.2
 * @date 2025-05
 */

#pragma once

#include <Arduino.h> // For String class

/**
 * @brief Structure for map settings
 *
 */
struct MapSettings {
  bool showMapCompass;  // Compass in map screen
  bool compassRotation; // Compass rotation in map screen
  bool mapRotationComp; // Rotate map with compass
  bool mapFullScreen;   // Full Screen map
  bool showMapSpeed;    // Speed in map screen
  bool vectorMap;       // Map type (vector/render)
  bool showMapScale;    // Scale in map screen
};

// These headers participate in gps/settings/GUI dependency cycles. Resolve
// direct dependencies explicitly, not via LDF's traversal-dependent -I set.
#include "../battery/battery.hpp"
#include "../gps/gps.hpp"
#include "../tft/tft.hpp"
#include <NMEAGPS.h>

extern uint8_t minZoom;       // Min Zoom Level
extern uint8_t maxZoom;       // Max Zoom Level
extern uint8_t zoom;          // Actual Zoom Level

extern MapSettings mapSet;

void loadPreferences();

