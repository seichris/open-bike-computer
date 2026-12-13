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

// Shows the instruction's street (or its action when it names none) on the
// overlay's street line, centred halfway between the overlay's top and the
// top of the arrow turned to `arrowAngle` (tenths of a degree, as set on the
// arrow image).
void setMapGuidanceStreet(const MapGuidanceOverlayParts &parts,
                          const char *action, const char *street,
                          int16_t arrowAngle);

// The Map + Navigation profile's "Show Street Name" setting and overlay size
// (1-6, see mapGuidanceLayout.hpp). With the street shown the overlay is one
// street band taller; the arrow and distance keep the same pixels either way.
void setMapGuidanceLayout(const MapGuidanceOverlayParts &parts,
                          bool streetShown, uint8_t size);
