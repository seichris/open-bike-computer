// Exercise the actual LVGL progress rings with a deterministic animation clock.
#include "rideGaugeScr.hpp"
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
  update(page, model, true);
  advance(80);
  const int target = sensors ? 247 : 202;
  assert(lv_arc_get_value(rings[0]) > 0 && lv_arc_get_value(rings[0]) < target);
  advance(200);
  assert(lv_arc_get_value(rings[0]) == target);
  if (sensors) assert(lv_arc_get_value(rings[1]) == 920);

  model.speedTenthsKmh.value = 80;
  model.cyclingPowerWatts.value = 80;
  model.cyclingCadenceTenthsRpm = {};
  update(page, model, true);
  if (sensors) assert(lv_arc_get_value(rings[1]) == 0);
  advance(80);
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
  for (int width : {466, 410}) {
    const int height = width == 466 ? 466 : 502;
    lv_display_set_resolution(display, width, height);
    verifyPage(false, width, height);
    verifyPage(true, width, height);
  }
  lv_display_delete(display);
  lv_deinit();
}
