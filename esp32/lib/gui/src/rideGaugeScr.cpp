#include "rideGaugeScr.hpp"
#include "../../board/board.hpp"
#include "rideMetricTypography.hpp"
#include "../../i18n/format.hpp"

#include <algorithm>
#include <cstdio>
#include <cstring>

namespace ride_gauge {
namespace {
using Model = ride_telemetry_presenter::ViewModel;
using Role = ride_metric_typography::Role;
constexpr bool monochrome = board::display::monochrome;
constexpr uint32_t background = monochrome ? 0xFFFFFF : 0x000000;
constexpr uint32_t foreground = monochrome ? 0x000000 : 0xF5F5F7;
constexpr uint32_t muted = monochrome ? 0x000000 : 0xA2A2AB;
constexpr uint32_t violet = 0xBD8AFF, mint = 0x4DE5B6;
constexpr int speedRange = 500;    // 50.0 km/h
constexpr int powerRange = 600;    // watts
constexpr int cadenceRange = 1400; // 140.0 rpm

struct Dial {
  lv_obj_t *arc;
  lv_obj_t *value;
};
Dial speed{}, power{}, cadence{};
lv_obj_t *averageSpeed, *averageCadence, *elapsed;

void setPageBackground(lv_obj_t *page) {
  lv_obj_set_style_bg_color(page, lv_color_hex(background), 0);
  lv_obj_set_style_bg_opa(page, LV_OPA_COVER, 0);
}

// Lay out both faces in a centered square inside either panel shape.
int faceSize(lv_obj_t *page) {
  lv_obj_update_layout(page);
  return std::min(lv_obj_get_width(page), lv_obj_get_height(page));
}

lv_obj_t *label(lv_obj_t *page, const char *text, const lv_font_t *font,
                uint32_t color, int x, int y) {
  auto *obj = lv_label_create(page);
  lv_label_set_text_static(obj, text);
  lv_obj_set_style_text_font(obj, font, 0);
  lv_obj_set_style_text_color(obj, lv_color_hex(color), 0);
  lv_obj_align(obj, LV_ALIGN_CENTER, x, y);
  return obj;
}

lv_obj_t *box(lv_obj_t *page, int width, int height, int x, int y,
              uint32_t color) {
  auto *obj = lv_obj_create(page);
  lv_obj_remove_style_all(obj);
  lv_obj_remove_flag(obj, static_cast<lv_obj_flag_t>(LV_OBJ_FLAG_CLICKABLE |
                                                     LV_OBJ_FLAG_SCROLLABLE));
  lv_obj_set_size(obj, width, height);
  lv_obj_set_style_bg_color(obj, lv_color_hex(color), 0);
  if (monochrome && color != background) {
    lv_obj_set_style_border_width(obj, 1, 0);
    lv_obj_set_style_border_color(obj, lv_color_black(), 0);
  }
  lv_obj_set_style_bg_opa(obj, LV_OPA_COVER, 0);
  lv_obj_align(obj, LV_ALIGN_CENTER, x, y);
  return obj;
}

lv_obj_t *arc(lv_obj_t *page, int diameter, int stroke, int x, int y,
              int maxValue, uint32_t color, bool fullCircle) {
  auto *obj = lv_arc_create(page);
  lv_obj_remove_style_all(obj);
  lv_obj_remove_flag(obj, static_cast<lv_obj_flag_t>(
                              LV_OBJ_FLAG_CLICKABLE | LV_OBJ_FLAG_SCROLLABLE |
                              LV_OBJ_FLAG_CLICK_FOCUSABLE));
  lv_obj_set_size(obj, diameter, diameter);
  lv_obj_align(obj, LV_ALIGN_CENTER, x, y);
  lv_arc_set_rotation(obj, fullCircle ? 270 : 135);
  lv_arc_set_bg_angles(obj, 0, fullCircle ? 360 : 270);
  lv_arc_set_range(obj, 0, maxValue);
  lv_arc_set_value(obj, 0);
  const uint32_t track = monochrome ? 0xCCCCCC : 0x303039;
  for (const auto part : {LV_PART_MAIN, LV_PART_INDICATOR}) {
    lv_obj_set_style_arc_width(obj, stroke, part);
    lv_obj_set_style_arc_rounded(obj, fullCircle, part);
    lv_obj_set_style_arc_color(obj, lv_color_hex(part == LV_PART_MAIN ? track : color), part);
    lv_obj_set_style_arc_opa(obj, LV_OPA_COVER, part);
  }
  return obj;
}

void arcStep(void *obj, int32_t value) {
  lv_arc_set_value(static_cast<lv_obj_t *>(obj), value);
}

void setArc(lv_obj_t *obj, uint32_t value, bool animate) {
  const int target =
      static_cast<int>(std::min<uint32_t>(value, lv_arc_get_max_value(obj)));
  const int start = lv_arc_get_value(obj);
  lv_anim_delete(obj, arcStep);
  if (start == target)
    return;
  if (!animate || !board::display::animations) {
    lv_arc_set_value(obj, target);
    return;
  }
  lv_anim_t motion;
  lv_anim_init(&motion);
  lv_anim_set_var(&motion, obj);
  lv_anim_set_exec_cb(&motion, arcStep);
  lv_anim_set_values(&motion, start, target);
  lv_anim_set_duration(&motion, 220);
  lv_anim_set_path_cb(&motion, lv_anim_path_ease_out);
  lv_anim_start(&motion);
}

void number(lv_obj_t *obj, const char *text, int width, int height, Role role) {
  if (std::strcmp(text, lv_label_get_text(obj)) == 0)
    return;
  auto *font = ride_metric_typography::fontForText(text, width, height, role);
  lv_obj_set_style_text_font(obj, font ? font : &lv_font_montserrat_18, 0);
  lv_label_set_text(obj, font ? text : "--");
}

bool currentReadings(const Model &ride) {
  return !ride.stale && (!ride.usesWorkout ||
                         ride.sessionState ==
                             workout_telemetry_protocol::SessionState::Running);
}

void icon(lv_obj_t *parent, const lv_point_precise_t *points, size_t count,
          uint32_t color) {
  auto *line = lv_line_create(parent);
  lv_line_set_points(line, points, count);
  lv_obj_set_style_line_color(line, lv_color_hex(color), 0);
  lv_obj_set_style_line_width(line, 3, 0);
  lv_obj_set_style_line_rounded(line, true, 0);
  lv_obj_center(line);
}

Dial sensorRow(lv_obj_t *page, int size, int y, bool watts) {
  const int x = -size * 31 / 100;
  const uint32_t color = monochrome ? foreground : (watts ? violet : mint);
  auto *title = label(page,
                      i18n::tr(watts ? i18n::Text::GaugePower
                                     : i18n::Text::GaugeCadence),
                      &lv_font_montserrat_18, muted, 0, 0);
  lv_obj_align(title, LV_ALIGN_LEFT_MID, (lv_obj_get_width(page) / 2) + x,
               y - size * 7 / 100);
  auto *value = label(page, "", &lv_font_montserrat_48, foreground, 0, 0);
  lv_obj_align(value, LV_ALIGN_LEFT_MID, (lv_obj_get_width(page) / 2) + x,
               y + size / 40);
  label(page, watts ? "W" : "rpm", &lv_font_montserrat_18, muted, size / 16,
        y + size / 40);
  auto *ring = arc(page, size * 17 / 100, size / 64, size * 24 / 100, y,
                   watts ? powerRange : cadenceRange, color, true);
  static const lv_point_precise_t bolt[] = {
      {16, 0}, {3, 16}, {13, 16}, {8, 29}, {24, 10}, {14, 10}, {16, 0}};
  static const lv_point_precise_t crank[] = {
      {0, 22}, {7, 22}, {20, 4}, {27, 4}};
  if (watts) {
    icon(ring, bolt, sizeof(bolt) / sizeof(*bolt), color);
  } else {
    icon(ring, crank, sizeof(crank) / sizeof(*crank), color);
    auto *hub = box(ring, 9, 9, 0, 0, color);
    lv_obj_set_style_radius(hub, LV_RADIUS_CIRCLE, 0);
  }
  return {ring, value};
}
} // namespace

void showSpeed(lv_obj_t *page, const Model &ride, bool animate) {
  const int size = faceSize(page);
  static auto drawnLanguage = i18n::Language::English;
  if (const auto language = i18n::activeLanguage(); language != drawnLanguage) {
    // Captions are constructed once. Only this gauge owns the page children.
    lv_obj_clean(page);
    drawnLanguage = language;
  }
  if (lv_obj_get_child_count(page) == 0) {
    setPageBackground(page);
    speed.arc = arc(page, size * 69 / 100, size / 30, 0, size / 100, speedRange,
                    foreground, false);
    speed.value =
        label(page, "", &lv_font_montserrat_48, foreground, 0, -size * 11 / 100);
    label(page, "km/h", &lv_font_montserrat_24, foreground, 0, 0);
    label(page, i18n::tr(i18n::Text::GaugeAverageSpeedUnit),
          (i18n::chinese() ? &lv_font_montserrat_16 : &lv_font_montserrat_14), muted, 0, size * 14 / 100);
    auto *pill = box(page, size * 42 / 100, size * 11 / 100, 0, size * 24 / 100,
                     background);
    lv_obj_set_style_border_width(pill, 1, 0);
    lv_obj_set_style_border_color(pill, lv_color_hex(monochrome ? foreground : 0xCACAD0), 0);
    lv_obj_set_style_radius(pill, size / 30, 0);
    averageSpeed = label(pill, "", &lv_font_montserrat_24, foreground, 0, 0);
  }
  const bool live = currentReadings(ride) && ride.speedTenthsKmh.available;
  char text[24] = "--";
  if (live)
    ride_telemetry_presenter::formatSpeed(ride, text, sizeof(text));
  number(speed.value, text, size * 55 / 100, size * 16 / 100, Role::Hero);
  setArc(speed.arc, live ? ride.speedTenthsKmh.value : 0, live && animate);
  ride_telemetry_presenter::formatAverageSpeed(ride, text, sizeof(text));
  number(averageSpeed, text, size * 38 / 100, size * 9 / 100,
         Role::MetricCompact);
}

void showPowerCadence(lv_obj_t *page, const Model &ride, bool animate) {
  const int size = faceSize(page);
  static auto drawnLanguage = i18n::Language::English;
  if (const auto language = i18n::activeLanguage(); language != drawnLanguage) {
    // Captions are constructed once. Only this gauge owns the page children.
    lv_obj_clean(page);
    drawnLanguage = language;
  }
  if (lv_obj_get_child_count(page) == 0) {
    setPageBackground(page);
    power = sensorRow(page, size, -size * 17 / 100, true);
    cadence = sensorRow(page, size, size * 10 / 100, false);
    box(page, size * 71 / 100, 1, 0, -size * 4 / 100, 0x393940);
    box(page, size * 66 / 100, 1, 0, size * 23 / 100, 0x393940);
    box(page, 1, size / 10, 0, size * 32 / 100, 0x393940);
    const int x = size * 17 / 100;
    label(page, i18n::tr(i18n::Text::GaugeElapsed), (i18n::chinese() ? &lv_font_montserrat_16 : &lv_font_montserrat_14), muted, -x,
          size * 28 / 100);
    label(page, i18n::tr(i18n::Text::GaugeAverageCadence), (i18n::chinese() ? &lv_font_montserrat_16 : &lv_font_montserrat_14), muted, x,
          size * 28 / 100);
    elapsed =
        label(page, "", &lv_font_montserrat_24, foreground, -x, size * 35 / 100);
    averageCadence =
        label(page, "", &lv_font_montserrat_24, foreground, x, size * 35 / 100);
  }
  const bool live = currentReadings(ride) && !ride.sensorsStale;
  char text[24];
  const workout_telemetry::OptionalMetric<uint16_t> readings[] = {
      ride.cyclingPowerWatts, ride.cyclingCadenceTenthsRpm};
  const Dial rows[] = {power, cadence};
  for (int i = 0; i < 2; ++i) {
    const auto reading = readings[i];
    if (live && reading.available) {
      const unsigned value =
          i == 0 ? reading.value : (reading.value + 5U) / 10U;
      std::snprintf(text, sizeof(text), "%u", value);
    } else {
      ride_telemetry_presenter::unavailable(text, sizeof(text));
    }
    number(rows[i].value, text, size * 31 / 100, size * 14 / 100,
           Role::MetricLarge);
    setArc(rows[i].arc, live && reading.available ? reading.value : 0,
           live && reading.available && animate);
  }
  ride_telemetry_presenter::formatElapsed(ride.wallElapsedSeconds.available
                                              ? ride.wallElapsedSeconds
                                              : ride.elapsedSeconds,
                                          text, sizeof(text));
  number(elapsed, text, size * 29 / 100, size * 7 / 100, Role::MetricCompact);
  if (ride.averageCadenceTenthsRpm.available) {
    std::snprintf(text, sizeof(text), "%u",
                  (ride.averageCadenceTenthsRpm.value + 5U) / 10U);
  } else {
    ride_telemetry_presenter::unavailable(text, sizeof(text));
  }
  number(averageCadence, text, size * 27 / 100, size * 7 / 100,
         Role::MetricCompact);
}
} // namespace ride_gauge
