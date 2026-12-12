#include "clockFaceScr.hpp"
#include "../../board/board.hpp"
#include "rideMetricTypography.hpp"

#include <algorithm>
#include <cstring>

namespace clock_face {
namespace {
using Role = ride_metric_typography::Role;
constexpr bool monochrome = board::display::monochrome;
constexpr uint32_t background = monochrome ? 0xFFFFFF : 0x000000;
constexpr uint32_t foreground = monochrome ? 0x000000 : 0xF5F5F7;
constexpr uint32_t muted = monochrome ? 0x000000 : 0xA2A2AB;
constexpr uint32_t dawn = monochrome ? 0x000000 : 0xFFC247;
constexpr uint32_t dusk = monochrome ? 0x000000 : 0xFF8A5B;
constexpr int iconWidth = 44, iconHeight = 30;

lv_obj_t *date, *hour, *minute, *marker, *sunrise, *sunset;
lv_obj_t *colon[2];
int faceSize;

lv_obj_t *label(lv_obj_t *page, const lv_font_t *font, uint32_t color, int x,
                int y) {
  auto *obj = lv_label_create(page);
  lv_label_set_text(obj, "");
  lv_obj_set_style_text_font(obj, font, 0);
  lv_obj_set_style_text_color(obj, lv_color_hex(color), 0);
  lv_obj_align(obj, LV_ALIGN_CENTER, x, y);
  return obj;
}

bool setText(lv_obj_t *obj, const char *text) {
  if (std::strcmp(text, lv_label_get_text(obj)) == 0)
    return false;
  lv_label_set_text(obj, text);
  return true;
}

lv_obj_t *plain(lv_obj_t *parent, int width, int height) {
  auto *obj = lv_obj_create(parent);
  lv_obj_remove_style_all(obj);
  lv_obj_remove_flag(obj, static_cast<lv_obj_flag_t>(LV_OBJ_FLAG_CLICKABLE |
                                                     LV_OBJ_FLAG_SCROLLABLE));
  lv_obj_set_size(obj, width, height);
  return obj;
}

void stroke(lv_obj_t *icon, const lv_point_precise_t *points, uint32_t count,
            uint32_t color) {
  auto *line = lv_line_create(icon);
  lv_line_set_points(line, points, count);
  lv_obj_set_style_line_color(line, lv_color_hex(color), 0);
  lv_obj_set_style_line_width(line, 3, 0);
  lv_obj_set_style_line_rounded(line, true, 0);
  lv_obj_set_pos(line, 0, 0);
}

// A half sun on the horizon with an arrow showing which way it is going.
void sunIcon(lv_obj_t *page, bool rising, int x, int y) {
  const uint32_t color = rising ? dawn : dusk;
  auto *icon = plain(page, iconWidth, iconHeight);
  lv_obj_align(icon, LV_ALIGN_CENTER, x, y);

  auto *disc = lv_arc_create(icon);
  lv_obj_remove_style_all(disc);
  lv_obj_remove_flag(disc, static_cast<lv_obj_flag_t>(
                               LV_OBJ_FLAG_CLICKABLE | LV_OBJ_FLAG_SCROLLABLE |
                               LV_OBJ_FLAG_CLICK_FOCUSABLE));
  lv_obj_set_size(disc, 22, 22);
  lv_obj_set_pos(disc, 11, 15);
  lv_arc_set_bg_angles(disc, 180, 360);
  lv_arc_set_value(disc, 0);
  lv_obj_set_style_arc_width(disc, 3, LV_PART_MAIN);
  lv_obj_set_style_arc_rounded(disc, true, LV_PART_MAIN);
  lv_obj_set_style_arc_color(disc, lv_color_hex(color), LV_PART_MAIN);
  lv_obj_set_style_arc_opa(disc, LV_OPA_COVER, LV_PART_MAIN);
  lv_obj_set_style_arc_opa(disc, LV_OPA_TRANSP, LV_PART_INDICATOR);

  static const lv_point_precise_t horizon[] = {{2, 27}, {42, 27}};
  static const lv_point_precise_t leftRay[] = {{5, 13}, {9, 17}};
  static const lv_point_precise_t rightRay[] = {{39, 13}, {35, 17}};
  static const lv_point_precise_t stem[] = {{22, 2}, {22, 11}};
  static const lv_point_precise_t up[] = {{17, 7}, {22, 2}, {27, 7}};
  static const lv_point_precise_t down[] = {{17, 6}, {22, 11}, {27, 6}};
  stroke(icon, horizon, 2, color);
  stroke(icon, leftRay, 2, color);
  stroke(icon, rightRay, 2, color);
  stroke(icon, stem, 2, color);
  stroke(icon, rising ? up : down, 3, color);
}

void build(lv_obj_t *page) {
  lv_obj_set_style_bg_color(page, lv_color_hex(background), 0);
  lv_obj_set_style_bg_opa(page, LV_OPA_COVER, 0);
  lv_obj_update_layout(page);
  // Lay the face out in a centered square so it fits both panel shapes.
  const int size = std::min(lv_obj_get_width(page), lv_obj_get_height(page));
  faceSize = size;

  date = label(page, &lv_font_montserrat_24, muted, 0, -size * 24 / 100);
  // Digits are tabular, so the widest pair picks one font for both fields.
  const lv_font_t *digits = ride_metric_typography::fontForText(
      "88", size * 34 / 100, size * 24 / 100, Role::Hero);
  if (digits == nullptr)
    digits = &lv_font_montserrat_48;
  hour = label(page, digits, foreground, 0, 0);
  minute = label(page, digits, foreground, 0, 0);
  const int dot = std::max(6, size / 42);
  for (int i = 0; i < 2; ++i) {
    colon[i] = plain(page, dot, dot);
    lv_obj_set_style_radius(colon[i], LV_RADIUS_CIRCLE, 0);
    lv_obj_set_style_bg_color(colon[i], lv_color_hex(foreground), 0);
    lv_obj_set_style_bg_opa(colon[i], LV_OPA_COVER, 0);
  }
  marker = label(page, &lv_font_montserrat_18, muted, 0, size * 7 / 100);

  const int column = size * 17 / 100;
  sunIcon(page, true, -column, size * 18 / 100);
  sunIcon(page, false, column, size * 18 / 100);
  sunrise = label(page, &lv_font_montserrat_24, foreground, -column,
                  size * 27 / 100);
  sunset = label(page, &lv_font_montserrat_24, foreground, column,
                 size * 27 / 100);
}

// Center "H:MM" as one group: a 12-hour face has one- and two-digit hours.
void layoutTime() {
  const int size = faceSize;
  const int y = -size * 7 / 100;
  const int gap = size / 30;
  lv_obj_update_layout(hour);
  lv_obj_update_layout(minute);
  const int hourWidth = lv_obj_get_width(hour);
  const int minuteWidth = lv_obj_get_width(minute);
  const int dot = lv_obj_get_width(colon[0]);
  const int total = hourWidth + minuteWidth + 2 * gap + dot;
  const int left = -total / 2;
  lv_obj_align(hour, LV_ALIGN_CENTER, left + hourWidth / 2, y);
  const int colonX = left + hourWidth + gap + dot / 2;
  lv_obj_align(colon[0], LV_ALIGN_CENTER, colonX, y - size * 4 / 100);
  lv_obj_align(colon[1], LV_ALIGN_CENTER, colonX, y + size * 4 / 100);
  lv_obj_align(minute, LV_ALIGN_CENTER, left + total - minuteWidth / 2, y);
}
} // namespace

void show(lv_obj_t *page, const Model &model) {
  if (lv_obj_get_child_count(page) == 0)
    build(page);
  // Room for a translated date ("mer. 11 déc.") or waiting line.
  char text[48];
  formatDate(model, text, sizeof(text));
  setText(date, text);
  formatHour(model, text, sizeof(text));
  bool moved = setText(hour, text);
  formatMinute(model, text, sizeof(text));
  moved |= setText(minute, text);
  if (moved)
    layoutTime();
  setText(marker, suffix(model));
  formatSunTime(model, true, text, sizeof(text));
  setText(sunrise, text);
  formatSunTime(model, false, text, sizeof(text));
  setText(sunset, text);
}
} // namespace clock_face
