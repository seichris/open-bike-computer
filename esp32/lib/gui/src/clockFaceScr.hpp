#pragma once

#include "clockFacePresenter.hpp"
#include <lvgl.h>

namespace clock_face {
// Builds the face on first use and then rewrites only the labels that changed.
void show(lv_obj_t *page, const Model &model);
} // namespace clock_face
