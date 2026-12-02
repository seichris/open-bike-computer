// Exercise the actual LVGL progress rings with a deterministic animation clock.
#include "rideGaugeScr.hpp"
#include "../../esp32/lib/board/board.hpp"
#include <array>
#include <cassert>

namespace {
uint32_t ticks = 0;
uint32_t now() { return ticks; }
void advance(int ms) {
  for (int i = 0; i < ms; i += 10) {
    ticks += 10;
    lv_timer_handler();
  }
}

// Verify text against the composited page, including the average-speed pill.
void verifyPaperLabels(lv_obj_t *parent, const lv_draw_buf_t *image) {
  for (uint32_t i = 0; i < lv_obj_get_child_count(parent); ++i) {
    auto *child = lv_obj_get_child(parent, i);
    if (lv_obj_check_type(child, &lv_label_class)) {
      lv_area_t area;
      lv_obj_get_coords(child, &area);
      bool black = false, white = false;
      assert(area.x1 >= 0 && area.y1 >= 0 &&
             area.x2 < static_cast<int>(image->header.w) &&
             area.y2 < static_cast<int>(image->header.h));
      for (int y = area.y1; y <= area.y2; ++y) {
        for (int x = area.x1; x <= area.x2; ++x) {
          const auto *pixel = image->data + y * image->header.stride + x * 4;
          assert(pixel[3] == 255);
          black |= pixel[0] < 32;
          white |= pixel[0] > 223;
        }
      }
      assert(black && white);
    }
    verifyPaperLabels(child, image);
  }
}

void verifyPage(bool sensors, int width, int height) {
  auto *page = lv_obj_create(lv_screen_active());
  lv_obj_remove_style_all(page);
  lv_obj_set_size(page, width, height);
  ride_telemetry_presenter::ViewModel model{};
  auto update = sensors ? ride_gauge::showPowerCadence : ride_gauge::showSpeed;
  update(page, model, false);

  std::array<lv_obj_t *, 2> rings{};
  size_t count = 0;
  for (uint32_t i = 0; i < lv_obj_get_child_count(page); ++i) {
    auto *child = lv_obj_get_child(page, i);
    if (!lv_obj_check_type(child, &lv_arc_class)) continue;
    assert(count < rings.size());
    rings[count++] = child;
    assert(lv_arc_get_value(child) == 0);
    assert(!lv_obj_has_flag(child, LV_OBJ_FLAG_CLICKABLE));
  }
  assert(count == (sensors ? 2 : 1));
  model.speedTenthsKmh = {true, 202};
  model.cyclingPowerWatts = {true, 247};
  model.cyclingCadenceTenthsRpm = {true, 920};
  model.averageSpeedTenthsKmh = {true, 148};
  model.averageCadenceTenthsRpm = {true, 840};
  model.elapsedSeconds = {true, 1122};
  update(page, model, true);
  advance(80);
  const int target = sensors ? 247 : 202;
  if (board::display::animations) {
    assert(lv_arc_get_value(rings[0]) > 0 && lv_arc_get_value(rings[0]) < target);
  } else {
    assert(lv_arc_get_value(rings[0]) == target);
    for (size_t i = 0; i < count; ++i) {
      assert(lv_color_eq(lv_obj_get_style_arc_color(rings[i], LV_PART_INDICATOR), lv_color_black()));
    }
    auto *image = lv_snapshot_take(page, LV_COLOR_FORMAT_ARGB8888);
    assert(image && image->data[0] == 255 && image->data[3] == 255);
    verifyPaperLabels(page, image);
    lv_draw_buf_destroy(image);
  }
  advance(200);
  assert(lv_arc_get_value(rings[0]) == target);
  if (sensors) assert(lv_arc_get_value(rings[1]) == 920);

  model.speedTenthsKmh.value = 80;
  model.cyclingPowerWatts.value = 80;
  model.cyclingCadenceTenthsRpm = {};
  update(page, model, true);
  if (sensors) assert(lv_arc_get_value(rings[1]) == 0);
  advance(80);
  if (board::display::animations)
    assert(lv_arc_get_value(rings[0]) > 80 && lv_arc_get_value(rings[0]) < target);
  advance(200);
  assert(lv_arc_get_value(rings[0]) == 80);

  model.stale = true;
  update(page, model, true);
  assert(lv_arc_get_value(rings[0]) == 0);
  lv_obj_delete(page);
}
} // namespace

int main() {
  lv_init();
  lv_tick_set_cb(now);
  auto *display = lv_display_create(466, 466);
  if (board::display::monochrome) {
    lv_display_set_resolution(display, 480, 800);
    verifyPage(false, 480, 800);
    verifyPage(true, 480, 800);
  } else {
    for (int width : {466, 410}) {
      const int height = width == 466 ? 466 : 502;
      lv_display_set_resolution(display, width, height);
      verifyPage(false, width, height);
      verifyPage(true, width, height);
    }
  }
  lv_display_delete(display);
  lv_deinit();
}
