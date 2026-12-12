/**
 * @file settings.cpp
 * @author Jordi Gauchía (jgauchia@jgauchia.com)
 * @brief  Map view settings
 * @version 0.2.2
 * @date 2025-05
 */

#include "settings.hpp"

MapSettings mapSet;

uint8_t minZoom = 0; // Min Zoom Level
uint8_t maxZoom = 0; // Max Zoom Level
uint8_t zoom = 0;    // Actual Zoom Level

/**
 * @brief Set the fixed map view settings and the vector map's zoom range
 *
 * The rider's choices arrive from the phone; these are the fixed values the
 * map view starts from.
 */
void loadPreferences() {
  mapSet.mapRotationComp = false;
  mapSet.showMapCompass = true;
  mapSet.compassRotation = true;
  mapSet.mapFullScreen = true;
  mapSet.showMapSpeed = true;
  mapSet.vectorMap = true;
  mapSet.showMapScale = true;
  minZoom = 1;
  maxZoom = 5;
  zoom = 2;
}
