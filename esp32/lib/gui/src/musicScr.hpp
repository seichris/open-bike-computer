#pragma once

#include "musicPresenter.hpp"
#include <lvgl.h>

namespace music_screen {
enum class Action : uint8_t { Previous, Toggle, Next, Pair };
using ActionHandler = void (*)(Action);

// Builds the page on first use and then rewrites only what changed. Buttons
// report taps through `onAction`; a tap anywhere else stays with the page.
void show(lv_obj_t *page, const Model &model, ActionHandler onAction);
} // namespace music_screen
