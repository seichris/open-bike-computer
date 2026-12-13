#pragma once

#include "../../board/board.hpp"
#include "../../i18n/format.hpp"
#include "lvgl.h"

namespace map_operation_views {

// Only the UI task touches these widgets. The LVGL layers own their lifetime.
struct ActivationProgress {
  lv_obj_t *panel = nullptr;
  lv_obj_t *label = nullptr;
  lv_obj_t *bar = nullptr;

  void update(bool running, unsigned step, unsigned progress) {
    if (!running) {
      if (panel) lv_obj_add_flag(panel, LV_OBJ_FLAG_HIDDEN);
      return;
    }
    if (!panel) create();
    lv_label_set_text_fmt(label, i18n::tr(i18n::Text::MapUploadProgress),
                          step, progress);
    lv_bar_set_value(bar, progress, LV_ANIM_OFF);
    lv_obj_clear_flag(panel, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(panel);
  }

private:
  void create() {
    panel = lv_obj_create(lv_layer_top());
    if constexpr (board::display::round) {
      // At the bottom of the circle the first and last parts of the bar
      // disappear under the bezel. Keep the entire panel inside the glass.
      lv_obj_set_size(panel, board::display::width - 64, 120);
      lv_obj_align(panel, LV_ALIGN_CENTER, 0, 40);
    } else {
      lv_obj_set_size(panel, board::display::width - 32, 120);
      lv_obj_align(panel, LV_ALIGN_BOTTOM_MID, 0, -24);
    }
    lv_obj_set_style_bg_color(panel, lv_color_hex(0x101010), 0);
    lv_obj_set_style_bg_opa(panel, 235, 0);
    lv_obj_set_style_border_color(panel, lv_color_hex(0x4A90E2), 0);
    lv_obj_set_style_border_width(panel, 2, 0);
    lv_obj_set_style_radius(panel, 14, 0);
    lv_obj_set_style_pad_all(panel, 14, 0);
    lv_obj_clear_flag(panel, LV_OBJ_FLAG_SCROLLABLE);

    label = lv_label_create(panel);
    lv_obj_set_style_text_font(label, &lv_font_montserrat_24, 0);
    lv_obj_set_style_text_color(label, lv_color_white(), 0);
    lv_obj_set_width(label, LV_PCT(100));
    lv_obj_set_style_text_align(label, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_align(label, LV_ALIGN_TOP_MID, 0, -2);

    bar = lv_bar_create(panel);
    lv_obj_set_size(bar, LV_PCT(100), 12);
    lv_obj_align(bar, LV_ALIGN_BOTTOM_MID, 0, 0);
    lv_bar_set_range(bar, 0, 100);
    lv_obj_set_style_bg_color(bar, lv_color_hex(0x303030), LV_PART_MAIN);
    lv_obj_set_style_bg_color(bar, lv_color_hex(0x4A90E2), LV_PART_INDICATOR);
  }
};

struct DeferredShutdown {
  lv_obj_t *panel = nullptr;
  lv_obj_t *label = nullptr;

  void prepare() {
    // The system layer survives hiding the active screen and top layer.
    // On e-paper it also bypasses the normal black-on-white styling pass.
    constexpr bool paper = board::display::monochrome;
    panel = lv_obj_create(lv_layer_sys());
    lv_obj_set_size(panel, LV_PCT(100), LV_PCT(100));
    lv_obj_center(panel);
    lv_obj_set_style_bg_color(panel, paper ? lv_color_white() : lv_color_black(), 0);
    lv_obj_set_style_bg_opa(panel, LV_OPA_COVER, 0);
    lv_obj_set_style_border_width(panel, 0, 0);
    lv_obj_set_style_radius(panel, 0, 0);
    lv_obj_clear_flag(panel, LV_OBJ_FLAG_SCROLLABLE);
    label = lv_label_create(panel);
    lv_obj_set_width(label, board::display::width - 48);
    lv_obj_set_style_text_color(label, paper ? lv_color_black() : lv_color_white(), 0);
    lv_obj_set_style_text_align(label, LV_TEXT_ALIGN_CENTER, 0);
    refreshLanguage();
    lv_obj_center(label);
    lv_obj_add_flag(panel, LV_OBJ_FLAG_HIDDEN);
  }

  // Called once more at shutdown entry, before stopping any storage or
  // rendering work. The one-shot fallback only reveals the prepared panel.
  void refreshLanguage() {
    if (!label) return; // Maintenance can run without a UI.
    const auto language = i18n::activeLanguage();
    const char *text = i18n::tr(i18n::Text::MapShutdownDeferred, language);
    if (lv_label_get_text(label) == text) return;
    lv_obj_set_style_text_font(label, i18n::chinese(language)
                                        ? &lv_font_montserrat_16
                                        : LV_FONT_DEFAULT, 0);
    lv_label_set_text_static(label, text);
  }
};

} // namespace map_operation_views
