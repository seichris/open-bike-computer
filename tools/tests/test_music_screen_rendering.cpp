// Render the actual LVGL Music screen at each panel size and check that every
// label, the progress bar and the buttons land inside the visible glass, and
// that taps reach the right command.
#include "musicScr.hpp"
#include "../../esp32/lib/board/board.hpp"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

namespace {
uint32_t ticks = 0;
uint32_t now() { return ticks; }

using music_screen::Action;
using music_screen::Link;
using music_screen::Model;

std::vector<Action> actions;
void record(Action action) { actions.push_back(action); }

music_screen::Input playing(const char *title, const char *artist) {
  music_screen::Input input;
  input.link = Link::Ready;
  const auto apply = [&](uint8_t entity, uint8_t attribute, const char *value) {
    std::vector<uint8_t> bytes{entity, attribute, 0};
    bytes.insert(bytes.end(), value, value + std::strlen(value));
    apple_media::applyEntityUpdate(input.now, bytes.data(), bytes.size(), 0);
  };
  apply(0, 0, "Spotify");
  apply(2, 2, title);
  apply(2, 0, artist);
  apply(2, 3, "227.0");
  apply(0, 1, "1,1.0,84.0");
  const uint8_t commands[] = {0, 1, 2, 3, 4};
  apple_media::applySupportedCommands(input.now, commands, sizeof(commands));
  return input;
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

bool visible(lv_obj_t *obj) {
  for (; obj != nullptr; obj = lv_obj_get_parent(obj))
    if (lv_obj_has_flag(obj, LV_OBJ_FLAG_HIDDEN))
      return false;
  return true;
}

bool hasText(const std::vector<lv_obj_t *> &labels, const char *text) {
  // A label resolves its size, and with it any shortening, during layout.
  lv_obj_update_layout(lv_screen_active());
  for (auto *label : labels)
    if (visible(label) && std::strcmp(lv_label_get_text(label), text) == 0)
      return true;
  return false;
}

// The page's buttons in the order it creates them: previous, play or pause,
// next, Pair.
struct Buttons {
  lv_obj_t *previous, *toggle, *next, *pair;
};

Buttons buttonsOf(lv_obj_t *page) {
  std::vector<lv_obj_t *> found;
  for (uint32_t i = 0; i < lv_obj_get_child_count(page); ++i) {
    auto *child = lv_obj_get_child(page, i);
    if (lv_obj_get_event_count(child) > 0 &&
        !lv_obj_check_type(child, &lv_label_class) &&
        lv_obj_get_child_count(child) == 1)
      found.push_back(child);
  }
  assert(found.size() == 4);
  return {found[0], found[1], found[2], found[3]};
}

// On the round 1.75-inch panel the corners of the framebuffer are not glass.
void verifyVisible(lv_obj_t *page, const std::vector<lv_obj_t *> &all, int width,
                   int height, bool round) {
  lv_obj_update_layout(page);
  for (auto *obj : all) {
    if (!visible(obj))
      continue;
    lv_area_t area;
    lv_obj_get_coords(obj, &area);
    if (area.x2 < area.x1 || area.y2 < area.y1)
      continue;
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

void tap(lv_obj_t *obj) { lv_obj_send_event(obj, LV_EVENT_CLICKED, nullptr); }

// True when the pixel at the middle of `obj` is nearer black than white.
bool darkCentre(lv_obj_t *page, lv_obj_t *obj) {
  lv_timer_handler();
  auto *image = lv_snapshot_take(page, LV_COLOR_FORMAT_ARGB8888);
  assert(image != nullptr);
  lv_area_t area;
  lv_obj_get_coords(obj, &area);
  const int x = (area.x1 + area.x2) / 2, y = (area.y1 + area.y2) / 2;
  const uint8_t value = image->data[y * image->header.stride + x * 4];
  lv_draw_buf_destroy(image);
  return value < 128;
}

void dump(lv_obj_t *page, const char *dumpPath, const char *name, int width,
          int height) {
  lv_timer_handler();
  auto *image = lv_snapshot_take(page, LV_COLOR_FORMAT_ARGB8888);
  assert(image && image->data[3] == 255);
  assert(image->data[0] == (board::display::monochrome ? 255 : 0));
  if (dumpPath != nullptr) {
    const std::string path = std::string(dumpPath) + "-" + name + "-" +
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
}

void verifyPage(int width, int height, const char *dumpPath) {
  auto *page = lv_obj_create(lv_screen_active());
  lv_obj_remove_style_all(page);
  lv_obj_set_size(page, width, height);
  const bool round = width == 466 && height == 466;

  // No phone: an explanation, no controls.
  music_screen::show(page, music_screen::present({}), record);
  std::vector<lv_obj_t *> labels, all;
  collect(page, labels, all);
  const uint32_t objects = static_cast<uint32_t>(all.size());
  const Buttons buttons = buttonsOf(page);
  assert(hasText(labels, "No iPhone"));
  assert(!visible(buttons.pair) && !visible(buttons.next) &&
         !visible(buttons.toggle) && !visible(buttons.previous));
  verifyVisible(page, all, width, height, round);

  // Every fixed line fits both panels whole: a line that had to be shortened
  // would read back with dots in place of its ending.
  for (Link link : {Link::NoPhone, Link::NeedsPairing, Link::Pairing,
                    Link::Connecting, Link::Unavailable, Link::NoTouch,
                    Link::Ready}) {
    music_screen::Input status;
    status.link = link;
    const Model model = music_screen::present(status);
    music_screen::show(page, model, record);
    lv_obj_update_layout(page);
    lv_timer_handler();
    assert(hasText(labels, model.title));
    assert(model.subtitle[0] == '\0' || hasText(labels, model.subtitle));
    verifyVisible(page, all, width, height, round);
  }

  // Not paired yet: one button that asks iOS to pair.
  music_screen::Input pairing;
  pairing.link = Link::NeedsPairing;
  music_screen::show(page, music_screen::present(pairing), record);
  assert(hasText(labels, "Pair with iPhone") && hasText(labels, "Pair") &&
         visible(buttons.pair) && !visible(buttons.toggle));
  verifyVisible(page, all, width, height, round);
  tap(buttons.pair);
  assert(actions.size() == 1 && actions.back() == Action::Pair);
  dump(page, dumpPath, "pair", width, height);

  // Playing: source, title, artist, bar with both times, three buttons.
  auto input = playing("Tour de France", "Kraftwerk");
  music_screen::show(page, music_screen::present(input), record);
  assert(hasText(labels, "Tour de France") && hasText(labels, "Kraftwerk") &&
         hasText(labels, "Spotify") && hasText(labels, "1:24") &&
         hasText(labels, "3:47") && !visible(buttons.pair));
  verifyVisible(page, all, width, height, round);
  tap(buttons.previous);
  tap(buttons.toggle);
  tap(buttons.next);
  assert(actions.size() == 4 && actions[1] == Action::Previous &&
         actions[2] == Action::Toggle && actions[3] == Action::Next);
  // The touch targets are finger-sized and do not overlap.
  lv_area_t left, middle, right;
  lv_obj_get_coords(buttons.previous, &left);
  lv_obj_get_coords(buttons.toggle, &middle);
  lv_obj_get_coords(buttons.next, &right);
  assert(left.x2 + 20 < middle.x1 && middle.x2 + 20 < right.x1);
  assert(left.x2 - left.x1 >= 56 && middle.x2 - middle.x1 >= 72);
  // Pause is two bars with a gap: the middle of the light button stays light.
  if (!board::display::monochrome)
    assert(!darkCentre(page, buttons.toggle));
  dump(page, dumpPath, "playing", width, height);

  // The longest text the model can carry stays on one line inside the glass.
  auto wide = playing(
      "WWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW",
      "WWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW");
  const uint8_t longName[] = {0, 0, 0, 'W', 'W', 'W', 'W', 'W', 'W', 'W', 'W',
                              'W', 'W', 'W', 'W', 'W', 'W', 'W', 'W', 'W', 'W',
                              'W', 'W', 'W', 'W', 'W', 'W', 'W', 'W', 'W', 'W'};
  apple_media::applyEntityUpdate(wide.now, longName, sizeof(longName), 0);
  music_screen::show(page, music_screen::present(wide), record);
  verifyVisible(page, all, width, height, round);

  // Paused, with a player that cannot skip: a play triangle, and dim skip
  // buttons that ignore taps.
  auto paused = playing("Podcast", "Host");
  const uint8_t toggleOnly[] = {0, 1, 2};
  apple_media::applySupportedCommands(paused.now, toggleOnly, sizeof(toggleOnly));
  const uint8_t info[] = {0, 1, 0, '0', ',', '0', ',', '9', '0'};
  apple_media::applyEntityUpdate(paused.now, info, sizeof(info), 0);
  music_screen::show(page, music_screen::present(paused), record);
  assert(hasText(labels, "1:30"));
  assert(!lv_obj_has_flag(buttons.next, LV_OBJ_FLAG_CLICKABLE) &&
         !lv_obj_has_flag(buttons.previous, LV_OBJ_FLAG_CLICKABLE) &&
         lv_obj_has_flag(buttons.toggle, LV_OBJ_FLAG_CLICKABLE));
  if (!board::display::monochrome)
    assert(darkCentre(page, buttons.toggle));
  dump(page, dumpPath, "paused", width, height);

  // Updates reuse the objects built on first use.
  std::vector<lv_obj_t *> labelsAfter, allAfter;
  collect(page, labelsAfter, allAfter);
  assert(allAfter.size() == objects);
  lv_obj_delete(page);
  actions.clear();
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
