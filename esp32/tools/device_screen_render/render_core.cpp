// Host render harness core. See render_core.hpp and
// esp32/tools/render_device_screens.py.
#include "render_core.hpp"

#include "src/lvgl_private.h"
#include "src/misc/lv_text_private.h"

#if defined(WAVESHARE_EPAPER_397)
#include "../../lib/gui/src/epaper_ui.hpp"
#endif

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <utility>
#include <vector>

#if defined(WAVESHARE_AMOLED_175)
#define RENDER_PANEL "round466"
#define RENDER_WIDTH 466
#define RENDER_HEIGHT 466
#elif defined(WAVESHARE_AMOLED_206)
#define RENDER_PANEL "rect410x502"
#define RENDER_WIDTH 410
#define RENDER_HEIGHT 502
#elif defined(WAVESHARE_EPAPER_397)
#define RENDER_PANEL "epaper480x800"
#define RENDER_WIDTH 480
#define RENDER_HEIGHT 800
#else
#error "Define one board"
#endif

// The firmware's run-time panel size (lib/tft).
uint16_t TFT_WIDTH = RENDER_WIDTH;
uint16_t TFT_HEIGHT = RENDER_HEIGHT;

namespace render {
namespace {

uint32_t ticks = 1000;
uint16_t frame[RENDER_WIDTH * RENDER_HEIGHT];
uint16_t drawBuffer[RENDER_WIDTH * RENDER_HEIGHT];
lv_display_t *display = nullptr;
const char *outputFolder = ".";
const char *onlyScene = nullptr;
unsigned framesWritten = 0;

std::vector<std::pair<const char *, SceneFunction>> &scenes() {
  static std::vector<std::pair<const char *, SceneFunction>> registered;
  return registered;
}

uint32_t tick() { return ticks; }

void flush(lv_display_t *target, const lv_area_t *area, uint8_t *pixels) {
  const auto *source = reinterpret_cast<const uint16_t *>(pixels);
  const int32_t width = lv_area_get_width(area);
  for (int32_t y = area->y1; y <= area->y2; ++y)
    std::memcpy(&frame[y * RENDER_WIDTH + area->x1],
                source + (y - area->y1) * width, width * sizeof(uint16_t));
  lv_display_flush_ready(target);
}

void jsonString(FILE *out, const char *text) {
  std::fputc('"', out);
  for (const unsigned char *c = reinterpret_cast<const unsigned char *>(text);
       *c; ++c) {
    if (*c == '"' || *c == '\\')
      std::fprintf(out, "\\%c", *c);
    else if (*c == '\n')
      std::fputs("\\n", out);
    else if (*c < 0x20)
      std::fprintf(out, "\\u%04x", *c);
    else
      std::fputc(*c, out);
  }
  std::fputc('"', out);
}

bool visible(lv_obj_t *object) {
  for (; object != nullptr; object = lv_obj_get_parent(object))
    if (lv_obj_has_flag(object, LV_OBJ_FLAG_HIDDEN))
      return false;
  return true;
}

bool isAncestor(lv_obj_t *ancestor, lv_obj_t *object) {
  for (object = lv_obj_get_parent(object); object != nullptr;
       object = lv_obj_get_parent(object))
    if (object == ancestor)
      return true;
  return false;
}

// The part of an object its ancestors let it draw into.
bool clipArea(lv_obj_t *object, lv_area_t &clip) {
  lv_obj_get_coords(object, &clip);
  for (lv_obj_t *parent = lv_obj_get_parent(object); parent != nullptr;
       parent = lv_obj_get_parent(parent)) {
    if (lv_obj_has_flag(parent, LV_OBJ_FLAG_OVERFLOW_VISIBLE))
      continue;
    lv_area_t bounds;
    lv_obj_get_coords(parent, &bounds);
    if (!lv_area_intersect(&clip, &clip, &bounds))
      return false;
  }
  const lv_area_t panel{0, 0, RENDER_WIDTH - 1, RENDER_HEIGHT - 1};
  return lv_area_intersect(&clip, &clip, &panel);
}

void collect(lv_obj_t *object, std::vector<lv_obj_t *> &order) {
  if (object == nullptr || lv_obj_has_flag(object, LV_OBJ_FLAG_HIDDEN))
    return;
  order.push_back(object);
  for (uint32_t i = 0; i < lv_obj_get_child_count(object); ++i)
    collect(lv_obj_get_child(object, i), order);
}

int32_t widestWord(const char *text, const lv_font_t *font, int32_t letterSpace) {
  int32_t widest = 0;
  const char *start = text;
  for (const char *c = text;; ++c) {
    if (*c == ' ' || *c == '\n' || *c == '\0') {
      if (c > start)
        widest = std::max<int32_t>(
            widest, lv_text_get_width(start, static_cast<uint32_t>(c - start),
                                      font, letterSpace));
      if (*c == '\0')
        break;
      start = c + 1;
    }
  }
  return widest;
}

struct LabelRecord {
  lv_obj_t *object;
  lv_area_t coords, clip, content, text;
};

// Where a label's text lands: LVGL starts at the top of the content area and
// places each line by the text alignment.
lv_area_t textBox(lv_obj_t *label, const lv_area_t &content, const lv_point_t &size) {
  lv_area_t box = content;
  box.y2 = box.y1 + size.y - 1;
  const int32_t contentWidth = lv_area_get_width(&content);
  const lv_text_align_t align = lv_obj_get_style_text_align(label, LV_PART_MAIN);
  if (align == LV_TEXT_ALIGN_CENTER) {
    box.x1 = content.x1 + (contentWidth - size.x) / 2;
  } else if (align == LV_TEXT_ALIGN_RIGHT) {
    box.x1 = content.x2 - size.x + 1;
  }
  box.x2 = box.x1 + size.x - 1;
  return box;
}

void writeLabels(FILE *out) {
  std::vector<lv_obj_t *> order;
  collect(lv_screen_active(), order);
  collect(lv_layer_top(), order);
  collect(lv_layer_sys(), order);
  std::vector<LabelRecord> labels;
  bool first = true;
  std::fputs("[", out);
  for (std::size_t index = 0; index < order.size(); ++index) {
    lv_obj_t *label = order[index];
    if (!lv_obj_check_type(label, &lv_label_class) || !visible(label))
      continue;
    const char *text = lv_label_get_text(label);
    if (text == nullptr || text[0] == '\0')
      continue;
    lv_area_t coords, clip, content;
    lv_obj_get_coords(label, &coords);
    // Explicitly hidden labels are filtered above. Report all others
    // that parents or the panel clip completely out of view.
    bool hidden = !clipArea(label, clip);
    lv_obj_get_content_coords(label, &content);
    const lv_font_t *font = lv_obj_get_style_text_font(label, LV_PART_MAIN);
    // Validate the selected font, including inherited and dynamically fitted
    // labels. Measuring text alone silently accepts LVGL's placeholder box.
    for (uint32_t offset = 0; text[offset] != '\0';) {
      const uint32_t cp = lv_text_encoded_next(text, &offset);
      if (cp == '\n' || cp == '\r') continue;
      lv_font_glyph_dsc_t glyph{};
      if (!cp || !lv_font_get_glyph_dsc(font, &glyph, cp, 0) || glyph.is_placeholder) {
        std::fprintf(stderr, "%s missing glyph U+%04x in '%s' at line height %d\n",
                     RENDER_PANEL, unsigned(cp), text, int(font->line_height));
        std::exit(1);
      }
    }
    const int32_t letterSpace = lv_obj_get_style_text_letter_space(label, LV_PART_MAIN);
    const int32_t lineSpace = lv_obj_get_style_text_line_space(label, LV_PART_MAIN);
    const lv_label_long_mode_t mode = lv_label_get_long_mode(label);
    const lv_label_t *labelData = reinterpret_cast<const lv_label_t *>(label);
    // lv_label.c marks "no dots applied" with dot_end 0xFFFFFFFF.
    const bool dotted =
        mode == LV_LABEL_LONG_DOT && labelData->dot_end != 0xFFFFFFFFU;
    const int32_t contentWidth = lv_area_get_width(&content);
    // The flags lv_label.c draws with (get_label_flags): CLIP and the scroll
    // modes set `expand` (one line per '\n', never wrapped), and a
    // content-sized label fits its text.
    lv_text_flag_t flags = LV_TEXT_FLAG_NONE;
    if (labelData->expand)
      flags = lv_text_flag_t(flags | LV_TEXT_FLAG_EXPAND);
    if (lv_obj_get_style_width(label, LV_PART_MAIN) == LV_SIZE_CONTENT &&
        lv_obj_get_style_max_width(label, LV_PART_MAIN) == LV_COORD_MAX &&
        !label->w_layout)
      flags = lv_text_flag_t(flags | LV_TEXT_FLAG_FIT);
    const bool singleLine = (flags & (LV_TEXT_FLAG_EXPAND | LV_TEXT_FLAG_FIT)) != 0;
    lv_point_t size{}, natural{};
    lv_text_get_size(&size, text, font, letterSpace, lineSpace, contentWidth, flags);
    lv_text_get_size(&natural, text, font, letterSpace, lineSpace, LV_COORD_MAX,
                     LV_TEXT_FLAG_NONE);
    const lv_area_t text_box = textBox(label, content, size);

    // A label hidden behind an opaque object drawn after it (a panel over the
    // page) draws nothing a rider sees.
    lv_area_t seen;
    bool occluded = false;
    if (!hidden && lv_area_intersect(&seen, &text_box, &clip)) {
      for (std::size_t later = index + 1; later < order.size() && !occluded; ++later) {
        lv_obj_t *cover = order[later];
        if (isAncestor(label, cover) || !visible(cover) ||
            lv_obj_get_style_bg_opa(cover, LV_PART_MAIN) < LV_OPA_COVER)
          continue;
        lv_area_t bounds;
        if (!clipArea(cover, bounds))
          continue;
        occluded = lv_area_is_in(&seen, &bounds, 0);
      }
    } else {
      hidden = true; // nothing of the text is inside what its parents show
    }

    if (!first)
      std::fputs(",", out);
    first = false;
    std::fputs("\n {\"text\":", out);
    jsonString(out, text);
    std::fprintf(out, ",\"hidden\":%s", hidden ? "true" : "false");
    if (hidden)
      std::fputs(",\"clip\":null", out);
    else
      std::fprintf(out, ",\"clip\":[%d,%d,%d,%d]", int(clip.x1), int(clip.y1),
                   int(clip.x2), int(clip.y2));
    std::fprintf(out,
                 ",\"coords\":[%d,%d,%d,%d],"
                 "\"content\":[%d,%d,%d,%d],\"textBox\":[%d,%d,%d,%d],"
                 "\"textSize\":[%d,%d],\"naturalWidth\":%d,\"widestWord\":%d,"
                 "\"lineHeight\":%d,\"longMode\":%d,\"singleLine\":%s,\"dotted\":%s,"
                 "\"occluded\":%s}",
                 int(coords.x1), int(coords.y1), int(coords.x2), int(coords.y2),
                 int(content.x1), int(content.y1), int(content.x2), int(content.y2),
                 int(text_box.x1), int(text_box.y1), int(text_box.x2),
                 int(text_box.y2), int(size.x), int(size.y), int(natural.x),
                 int(widestWord(text, font, letterSpace)),
                 int(lv_font_get_line_height(font)), int(mode),
                 singleLine ? "true" : "false", dotted ? "true" : "false", occluded ? "true" : "false");
  }
  std::fputs("\n]\n", out);
}

} // namespace

const char *panelName() { return RENDER_PANEL; }
int32_t panelWidth() { return RENDER_WIDTH; }
int32_t panelHeight() { return RENDER_HEIGHT; }
uint32_t nowMs() { return ticks; }

void advance(uint32_t milliseconds) {
  for (uint32_t elapsed = 0; elapsed < milliseconds; elapsed += 10) {
    ticks += 10;
    lv_timer_handler();
  }
}

lv_obj_t *freshScreen() {
  lv_obj_t *previous = lv_screen_active();
  lv_obj_t *screen = lv_obj_create(nullptr);
  lv_obj_set_style_bg_color(screen, lv_color_black(), 0);
  lv_obj_set_style_bg_opa(screen, LV_OPA_COVER, 0);
  lv_obj_clear_flag(screen, LV_OBJ_FLAG_SCROLLABLE);
  lv_screen_load(screen);
  if (previous != nullptr && previous != screen)
    lv_obj_delete(previous);
  return screen;
}

void capture(const char *screen, const char *state) {
#if defined(WAVESHARE_EPAPER_397)
  // The e-paper's own pass over every frame (main.cpp runs it each loop and
  // on LV_EVENT_REFR_START): its status line, then black on white.
  epaper_ui::process();
  epaper_ui::prepareFrame();
#endif
  lv_obj_update_layout(lv_screen_active());
  lv_obj_update_layout(lv_layer_top());
  lv_obj_update_layout(lv_layer_sys());
  lv_obj_invalidate(lv_screen_active());
  lv_refr_now(display);
  const std::string base =
      std::string(outputFolder) + "/" + screen + "." + state;
  FILE *pixels = std::fopen((base + ".rgb").c_str(), "wb");
  if (pixels == nullptr)
    std::abort();
  for (int i = 0; i < RENDER_WIDTH * RENDER_HEIGHT; ++i) {
    const uint16_t v = frame[i];
    const uint8_t rgb[3] = {uint8_t(((v >> 11) & 31) * 255 / 31),
                            uint8_t(((v >> 5) & 63) * 255 / 63),
                            uint8_t((v & 31) * 255 / 31)};
    std::fwrite(rgb, 1, 3, pixels);
  }
  std::fclose(pixels);
  FILE *labels = std::fopen((base + ".json").c_str(), "wb");
  if (labels == nullptr)
    std::abort();
  writeLabels(labels);
  std::fclose(labels);
  ++framesWritten;
}

SceneRegistration::SceneRegistration(const char *name, SceneFunction function) {
  scenes().emplace_back(name, function);
}

} // namespace render

uint32_t millis() { return render::nowMs(); }

#include "../../lib/i18n/i18n.hpp"

int main(int argc, char **argv) {
  if (argc < 3) {
    std::fprintf(stderr, "usage: %s OUTPUT_FOLDER LANGUAGE [SCENE]\n", argv[0]);
    return 2;
  }
  render::outputFolder = argv[1];
  render::onlyScene = argc > 3 ? argv[3] : nullptr;
  i18n::LanguageId language{};
  if (!i18n::languageIdFromCode(argv[2], &language) || !i18n::setActiveLanguage(language))
    return 2;
  lv_init();
  lv_tick_set_cb(render::tick);
  render::display = lv_display_create(RENDER_WIDTH, RENDER_HEIGHT);
  lv_display_set_buffers(render::display, render::drawBuffer, nullptr,
                         sizeof(render::drawBuffer),
                         LV_DISPLAY_RENDER_MODE_FULL);
  lv_display_set_flush_cb(render::display, render::flush);
  auto &all = render::scenes();
  std::sort(all.begin(), all.end(), [](const auto &a, const auto &b) {
    return std::strcmp(a.first, b.first) < 0;
  });
  for (const auto &[name, function] : all) {
    if (render::onlyScene != nullptr && std::strcmp(render::onlyScene, name) != 0)
      continue;
    render::freshScreen();
    function();
  }
  render::freshScreen();
  std::printf("%s: %u frames\n", RENDER_PANEL, render::framesWritten);
  return 0;
}
