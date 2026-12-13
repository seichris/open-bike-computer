#pragma once

#include "../../i18n/i18n.hpp"
#include "lvgl.h"

namespace map_availability {

constexpr uint32_t kBackground = 0x101820;

// The route and the map can move independently. Keep the notice in screen
// coordinates above both, below the rider badges and clear of the turn strip.
// Only the LVGL task touches these objects. Their parent owns their lifetime.
class Message {
public:
  void update(lv_obj_t *overlay, bool missingMap, bool sdPresent) {
    if (!missingMap || !overlay) {
      if (root_ && !lv_obj_has_flag(root_, LV_OBJ_FLAG_HIDDEN))
        lv_obj_add_flag(root_, LV_OBJ_FLAG_HIDDEN);
      return;
    }
    const auto language = i18n::activeLanguage();
    if (!root_) {
      root_ = lv_obj_create(overlay);
      lv_obj_remove_style_all(root_);
      lv_obj_remove_flag(root_, static_cast<lv_obj_flag_t>(
          LV_OBJ_FLAG_CLICKABLE | LV_OBJ_FLAG_SCROLLABLE));
      lv_obj_set_size(root_, LV_SIZE_CONTENT, LV_SIZE_CONTENT);
      lv_obj_set_flex_flow(root_, LV_FLEX_FLOW_COLUMN);
      lv_obj_set_flex_align(root_, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                            LV_FLEX_ALIGN_CENTER);
      lv_obj_set_style_pad_all(root_, 8, 0);
      lv_obj_set_style_pad_row(root_, 4, 0);
      lv_obj_set_style_radius(root_, 10, 0);
      lv_obj_set_style_bg_color(root_, lv_color_hex(kBackground), 0);
      lv_obj_set_style_bg_opa(root_, LV_OPA_COVER, 0);
      lv_obj_align(root_, LV_ALIGN_TOP_MID, 0, lv_pct(18));
      lv_obj_move_to_index(root_, 0);
      title_ = label(&lv_font_montserrat_24, lv_color_white());
      hint_ = label(&lv_font_montserrat_16, lv_color_hex(0xB8C7D9));
    } else {
      if (lv_obj_has_flag(root_, LV_OBJ_FLAG_HIDDEN))
        lv_obj_remove_flag(root_, LV_OBJ_FLAG_HIDDEN);
      if (language_ == language && sdPresent_ == sdPresent)
        return;
    }
    // Resolve both lines against one published language snapshot, even if
    // the BLE task receives another setting while we update the first line.
    language_ = language;
    sdPresent_ = sdPresent;
    lv_label_set_text_static(title_, i18n::tr(
        sdPresent ? i18n::Text::MapNoMapForArea : i18n::Text::MapNoSdCard,
        language));
    lv_label_set_text_static(hint_, i18n::tr(
        sdPresent ? i18n::Text::MapDownloadHint : i18n::Text::MapInsertSdHint,
        language));
  }

private:
  lv_obj_t *label(const lv_font_t *font, lv_color_t color) {
    auto *line = lv_label_create(root_);
    lv_obj_set_style_text_font(line, font, 0);
    lv_obj_set_style_text_color(line, color, 0);
    lv_obj_set_style_text_align(line, LV_TEXT_ALIGN_CENTER, 0);
    return line;
  }

  lv_obj_t *root_ = nullptr;
  lv_obj_t *title_ = nullptr;
  lv_obj_t *hint_ = nullptr;
  i18n::Language language_ = i18n::Language::English;
  bool sdPresent_ = false;
};

} // namespace map_availability
