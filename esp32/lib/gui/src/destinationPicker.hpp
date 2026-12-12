/**
 * @file destinationPicker.hpp
 * @brief The Navigation screen's destination list: the saved favourites the
 *        rider can tap to start a route, or the picker's status.
 */

#pragma once

#include "lvgl.h"

namespace destination_picker {

// Builds the list on the Navigation tile `parent`, inset from the screen edge
// (see destinationPickerLayout.hpp). The caller shows and hides it.
void createNavigationPicker(lv_obj_t *parent);

// The list built by createNavigationPicker(), or nullptr before it.
lv_obj_t *navigationPickerContainer();

// Redraws the list when the destination catalog or the picker status changed
// since it was last drawn.
void renderNavigationPicker();

} // namespace destination_picker
