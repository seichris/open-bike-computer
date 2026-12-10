/**
 * @file mapGuidanceOverlay.hpp
 * @brief The Map + Navigation overlay: street, turn arrow and distance.
 */

#pragma once

#include "lvgl.h"

struct MapGuidanceOverlayParts {
  lv_obj_t *overlay = nullptr;
  lv_obj_t *street = nullptr;
  lv_obj_t *arrow = nullptr;
  lv_obj_t *distance = nullptr;
};

// Builds the overlay across the bottom of `parent` (see mapGuidanceLayout.hpp).
// The caller adds its events and hides it until there is guidance.
MapGuidanceOverlayParts createMapGuidanceOverlayParts(lv_obj_t *parent);

// Shows the street of `instruction` on the overlay's street line.
void setMapGuidanceStreet(lv_obj_t *street, const char *instruction);

// The Map + Navigation profile's "Show Street Name" setting. With the street
// shown the overlay is one street band taller; without it the overlay has its
// original height and the arrow and distance keep the same pixels either way.
void setMapGuidanceStreetShown(const MapGuidanceOverlayParts &parts,
                               bool shown);
