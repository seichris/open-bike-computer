// Render the actual LVGL clock face at each panel size and check that every
// label and icon lands inside the visible glass.
#include "clockFaceScr.hpp"
#include "../../esp32/lib/board/board.hpp"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

namespace {
uint32_t ticks = 0;
uint32_t now() { return ticks; }

using clock_face::Model;
using local_time::encodeSetting;

Model dubaiNoon(bool twelveHour) {
  // 2026-12-08 12:00 in Dubai: sunrise 06:52, sunset 17:29.
  return clock_face::present(
      {1796716800, encodeSetting(240, twelveHour), true, 25.2048, 55.2708});
}

void collect(lv_obj_t *parent, std::vector<lv_obj_t *> &labels,
             std::vector<lv_obj_t *> &all) {
  for (uint32_t i = 0; i < lv_obj_get_child_count(parent); ++i) {
    auto *child = lv_obj_get_child(parent, i);
    all.push_back(child);
    if (lv_obj_check_type(child, &lv_label_class))
      labels.push_back(child);
    collect(child, labels, all);
  }
}

bool hasText(const std::vector<lv_obj_t *> &labels, const char *text) {
  for (auto *label : labels)
    if (std::strcmp(lv_label_get_text(label), text) == 0)
      return true;
  return false;
}

// On the round 1.75-inch panel the corners of the framebuffer are not glass.
void verifyVisible(lv_obj_t *page, const std::vector<lv_obj_t *> &all, int width,
                   int height, bool round) {
  lv_obj_update_layout(page);
  for (auto *obj : all) {
    lv_area_t area;
    lv_obj_get_coords(obj, &area);
    if (area.x2 < area.x1 || area.y2 < area.y1)
      continue; // an empty label has no pixels
    assert(area.x1 >= 0 && area.y1 >= 0 && area.x2 < width && area.y2 < height);
    if (!round)
      continue;
    const long radius = width / 2 - 6;
    for (int x : {area.x1, area.x2}) {
      for (int y : {area.y1, area.y2}) {
        const long dx = x - width / 2, dy = y - height / 2;
        assert(dx * dx + dy * dy <= radius * radius);
      }
    }
  }
}

void verifyPaperLabels(const std::vector<lv_obj_t *> &labels,
                       const lv_draw_buf_t *image) {
  for (auto *label : labels) {
    if (lv_label_get_text(label)[0] == '\0')
      continue;
    lv_area_t area;
    lv_obj_get_coords(label, &area);
    bool black = false, white = false;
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
}

void verifyPage(int width, int height, const char *dumpPath) {
  auto *page = lv_obj_create(lv_screen_active());
  lv_obj_remove_style_all(page);
  lv_obj_set_size(page, width, height);
  const bool round = width == 466 && height == 466;

  // An RTC that was never set: placeholders, nothing off the glass.
  clock_face::show(page, Model{});
  std::vector<lv_obj_t *> labels, all;
  collect(page, labels, all);
  assert(labels.size() == 6);
  assert(hasText(labels, "Waiting for time") && hasText(labels, "--:--"));
  verifyVisible(page, all, width, height, round);
  const uint32_t objects = static_cast<uint32_t>(all.size());

  clock_face::show(page, dubaiNoon(false));
  assert(hasText(labels, "Tue 8 Dec") && hasText(labels, "12") &&
         hasText(labels, "00") && hasText(labels, "06:52") &&
         hasText(labels, "17:29") && !hasText(labels, "PM"));
  verifyVisible(page, all, width, height, round);

  // The widest 12-hour reading, with its marker.
  clock_face::show(page, dubaiNoon(true));
  assert(hasText(labels, "PM") && hasText(labels, "6:52") &&
         hasText(labels, "5:29"));
  verifyVisible(page, all, width, height, round);

  // A one-digit hour stays centred as a group with the colon and minutes.
  Model morning = clock_face::present(
      {1796716800 - 3 * 3600 - 7 * 60, encodeSetting(240, true), true, 25.2048,
       55.2708});
  clock_face::show(page, morning);
  assert(hasText(labels, "8") && hasText(labels, "53") && hasText(labels, "AM"));
  lv_obj_update_layout(page);
  lv_area_t hour{}, minute{};
  for (auto *label : labels) {
    if (std::strcmp(lv_label_get_text(label), "8") == 0)
      lv_obj_get_coords(label, &hour);
    if (std::strcmp(lv_label_get_text(label), "53") == 0)
      lv_obj_get_coords(label, &minute);
  }
  assert(hour.x2 < minute.x1);
  const int groupCentre = (hour.x1 + minute.x2) / 2;
  assert(groupCentre >= width / 2 - 2 && groupCentre <= width / 2 + 2);
  verifyVisible(page, all, width, height, round);

  // No phone zone yet: UTC is labelled and sun times are withheld.
  clock_face::show(page, clock_face::present({1796716800, local_time::UNKNOWN,
                                              true, 25.2048, 55.2708}));
  assert(hasText(labels, "UTC") && hasText(labels, "08") &&
         hasText(labels, "--:--"));

  // Updates reuse the objects built on first use.
  std::vector<lv_obj_t *> labelsAfter, allAfter;
  collect(page, labelsAfter, allAfter);
  assert(allAfter.size() == objects);

  clock_face::show(page, dubaiNoon(false));
  lv_timer_handler();
  auto *image = lv_snapshot_take(page, LV_COLOR_FORMAT_ARGB8888);
  assert(image && image->data[3] == 255);
  // The face is drawn on the panel's own background: black glass or white paper.
  assert(image->data[0] == (board::display::monochrome ? 255 : 0));
  if (board::display::monochrome)
    verifyPaperLabels(labels, image);
  if (dumpPath != nullptr) {
    const std::string path = std::string(dumpPath) + "-" +
                             std::to_string(width) + "x" +
                             std::to_string(height) + ".bgra";
    FILE *file = std::fopen(path.c_str(), "wb");
    assert(file != nullptr);
    for (uint32_t y = 0; y < image->header.h; ++y)
      std::fwrite(image->data + y * image->header.stride, 4, image->header.w,
                  file);
    std::fclose(file);
  }
  lv_draw_buf_destroy(image);
  lv_obj_delete(page);
}
} // namespace

int main(int argc, char **argv) {
  const char *dumpPath = argc > 1 ? argv[1] : nullptr;
  lv_init();
  lv_tick_set_cb(now);
  auto *display = lv_display_create(466, 466);
  if (board::display::monochrome) {
    lv_display_set_resolution(display, 480, 800);
    verifyPage(480, 800, dumpPath);
  } else {
    for (int width : {466, 410}) {
      const int height = width == 466 ? 466 : 502;
      lv_display_set_resolution(display, width, height);
      verifyPage(width, height, dumpPath);
    }
  }
  lv_display_delete(display);
  lv_deinit();
}
