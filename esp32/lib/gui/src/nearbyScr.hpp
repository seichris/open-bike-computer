/**
 * @file nearbyScr.hpp
 * @brief The Nearby screen: a category picker, then nearby places on the map.
 *
 * Nearby is a development path: everything here exists only when
 * MAP_POIS_RUNTIME_ENABLED is set (map_profile_protocol.hpp defaults it to 0).
 */

#pragma once

#include "lvgl.h"
#include "../../ble_navigation/map_profile_protocol.hpp"
#include <cstdint>

#if MAP_POIS_RUNTIME_ENABLED
namespace nearby_screen {

// Builds the category picker on mainScreen, the marker overlay on mapTile and
// the group chooser, all hidden.
void createNearbyScreen();

// Shows the category picker, ending any search on the map.
void showNearbyPicker();

// Hides the picker, the map overlay and the chooser, ending any search.
void hideNearbyScreen();

// The main-screen update while Nearby shows its map: search results, retries
// and marker positions.
void serviceNearbyScreen(uint32_t nowMs);

// Places the markers over the map as it is shown now (also during a drag).
void refreshNearbyMarkers(uint32_t nowMs);

// Whether Nearby shows its map rather than its category picker.
bool showingMap();

// The controls drawn over the map (status, markers, Search further), or
// nullptr before createNearbyScreen(). Map layers stay below it.
lv_obj_t *overlay();

} // namespace nearby_screen
#endif
