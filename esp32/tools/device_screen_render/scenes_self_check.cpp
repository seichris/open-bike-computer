// A frame the checks must flag, so a run proves they still see what they are
// for (render_device_screens.py SELF_CHECK). Not part of the baseline.
#include "render_core.hpp"

namespace {

lv_obj_t *label(lv_obj_t *parent, const char *text, int32_t x, int32_t y) {
  lv_obj_t *object = lv_label_create(parent);
  lv_obj_set_style_text_font(object, &lv_font_montserrat_24, 0);
  lv_obj_set_style_text_color(object, lv_color_white(), 0);
  lv_label_set_text(object, text);
  lv_obj_set_pos(object, x, y);
  return object;
}

RENDER_SCENE("render-self-check") {
  lv_obj_t *screen = lv_screen_active();
  lv_obj_set_style_bg_color(screen, lv_color_black(), 0);
  // A box whose label a longer text has pushed out of it entirely.
  lv_obj_t *box = lv_obj_create(screen);
  lv_obj_remove_style_all(box);
  lv_obj_set_size(box, 120, 40);
  lv_obj_align(box, LV_ALIGN_CENTER, 0, -60);
  lv_obj_clear_flag(box, LV_OBJ_FLAG_SCROLLABLE);
  label(box, "Pushed out of its box", 130, 0);
  // A label below the bottom of the panel.
  label(screen, "Pushed off the panel", 100, render::panelHeight() + 10);
  // A label that is shown: no violation.
  label(screen, "Shown", render::panelWidth() / 2 - 30, render::panelHeight() / 2);
  // A label hidden on purpose: not reported.
  lv_obj_add_flag(label(screen, "Hidden on purpose", 100, 300), LV_OBJ_FLAG_HIDDEN);
  render::capture("render-self-check", "hidden-labels");
}

} // namespace
