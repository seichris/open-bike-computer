#include "musicScr.hpp"
#include "../../board/board.hpp"
#include "../../i18n/i18n.hpp"

#include <algorithm>
#include <cstdint>
#include <cstring>

namespace music_screen {
namespace {
constexpr bool monochrome = board::display::monochrome;
constexpr uint32_t background = monochrome ? 0xFFFFFF : 0x000000;
constexpr uint32_t foreground = monochrome ? 0x000000 : 0xF5F5F7;
constexpr uint32_t muted = monochrome ? 0x000000 : 0xA2A2AB;
constexpr uint32_t disabled = monochrome ? 0xFFFFFF : 0x4A4A4F;
constexpr uint32_t groove = monochrome ? 0xFFFFFF : 0x2C2C2E;
constexpr uint32_t accent = monochrome ? 0x000000 : 0x30D158;

// The UI fonts carry no transport glyphs, so the icons are drawn as shapes.
enum class Icon : uintptr_t { Play, Pause, Previous, Next, Note };

lv_obj_t *source, *sourceIcon, *title, *subtitle, *bar, *elapsed, *duration;
lv_obj_t *previous, *toggle, *next, *pair, *pairText, *toggleIcon;
ActionHandler handler;

void clicked(lv_event_t *event) {
  if (handler != nullptr)
    handler(static_cast<Action>(
        reinterpret_cast<uintptr_t>(lv_event_get_user_data(event))));
}

void drawIcon(lv_event_t *event) {
  auto *obj = static_cast<lv_obj_t *>(lv_event_get_target(event));
  lv_layer_t *layer = lv_event_get_layer(event);
  lv_area_t box{};
  lv_obj_get_coords(obj, &box);
  const int32_t size = lv_area_get_width(&box);
  const int32_t middle = box.y1 + lv_area_get_height(&box) / 2;
  const lv_color_t color = lv_obj_get_style_text_color(obj, LV_PART_MAIN);

  lv_draw_rect_dsc_t fill{};
  lv_draw_rect_dsc_init(&fill);
  fill.bg_color = color;
  fill.bg_opa = LV_OPA_COVER;
  fill.radius = std::max<int32_t>(1, size / 12);
  const auto rect = [&](int32_t x1, int32_t y1, int32_t x2, int32_t y2) {
    const lv_area_t area = {x1, y1, x2, y2};
    lv_draw_rect(layer, &fill, &area);
  };
  lv_draw_triangle_dsc_t triangle{};
  lv_draw_triangle_dsc_init(&triangle);
  triangle.bg_color = color;
  triangle.bg_opa = LV_OPA_COVER;
  // A triangle with a vertical base at `base` and its point at `tip`.
  const auto arrow = [&](int32_t base, int32_t tip) {
    triangle.p[0] = {static_cast<lv_value_precise_t>(base),
                     static_cast<lv_value_precise_t>(box.y1)};
    triangle.p[1] = {static_cast<lv_value_precise_t>(base),
                     static_cast<lv_value_precise_t>(box.y2)};
    triangle.p[2] = {static_cast<lv_value_precise_t>(tip),
                     static_cast<lv_value_precise_t>(middle)};
    lv_draw_triangle(layer, &triangle);
  };
  const int32_t barWidth = std::max<int32_t>(3, size * 18 / 100);

  switch (static_cast<Icon>(
      reinterpret_cast<uintptr_t>(lv_obj_get_user_data(obj)))) {
  case Icon::Play:
    // Nudged right: a triangle's visual centre sits left of its box.
    arrow(box.x1 + size * 14 / 100, box.x2);
    break;
  case Icon::Pause: {
    const int32_t width = size * 30 / 100, inset = size * 12 / 100;
    rect(box.x1 + inset, box.y1, box.x1 + inset + width, box.y2);
    rect(box.x2 - inset - width, box.y1, box.x2 - inset, box.y2);
    break;
  }
  case Icon::Previous:
    rect(box.x1, box.y1, box.x1 + barWidth, box.y2);
    arrow(box.x2, box.x1 + barWidth + 1);
    break;
  case Icon::Next:
    rect(box.x2 - barWidth, box.y1, box.x2, box.y2);
    arrow(box.x1, box.x2 - barWidth - 1);
    break;
  case Icon::Note: {
    const int32_t head = size * 46 / 100, stem = std::max<int32_t>(2, size / 8);
    fill.radius = LV_RADIUS_CIRCLE;
    rect(box.x1, box.y2 - head, box.x1 + head, box.y2);
    fill.radius = 1;
    rect(box.x1 + head - stem, box.y1, box.x1 + head, box.y2 - head / 2);
    rect(box.x1 + head - stem, box.y1, box.x2 - size / 10,
         box.y1 + size * 24 / 100);
    break;
  }
  }
}

lv_obj_t *icon(lv_obj_t *parent, Icon kind, int size, uint32_t color) {
  auto *obj = lv_obj_create(parent);
  lv_obj_remove_style_all(obj);
  lv_obj_remove_flag(obj, static_cast<lv_obj_flag_t>(LV_OBJ_FLAG_CLICKABLE |
                                                     LV_OBJ_FLAG_SCROLLABLE));
  lv_obj_set_size(obj, size, size);
  lv_obj_set_style_text_color(obj, lv_color_hex(color), 0);
  lv_obj_set_user_data(obj, reinterpret_cast<void *>(kind));
  lv_obj_add_event_cb(obj, drawIcon, LV_EVENT_DRAW_POST_END, nullptr);
  return obj;
}

void setIcon(lv_obj_t *obj, Icon kind) {
  if (lv_obj_get_user_data(obj) == reinterpret_cast<void *>(kind))
    return;
  lv_obj_set_user_data(obj, reinterpret_cast<void *>(kind));
  lv_obj_invalidate(obj);
}

bool setText(lv_obj_t *obj, const char *text) {
  if (std::strcmp(text, lv_label_get_text(obj)) == 0)
    return false;
  lv_label_set_text(obj, text);
  return true;
}

void setHidden(lv_obj_t *obj, bool hidden) {
  if (lv_obj_has_flag(obj, LV_OBJ_FLAG_HIDDEN) == hidden)
    return;
  if (hidden)
    lv_obj_add_flag(obj, LV_OBJ_FLAG_HIDDEN);
  else
    lv_obj_remove_flag(obj, LV_OBJ_FLAG_HIDDEN);
}

// One line of text that ends in dots instead of leaving the glass.
lv_obj_t *line(lv_obj_t *page, const lv_font_t *font, uint32_t color, int width,
               int y, lv_text_align_t align = LV_TEXT_ALIGN_CENTER, int x = 0) {
  auto *obj = lv_label_create(page);
  lv_label_set_long_mode(obj, LV_LABEL_LONG_DOT);
  lv_label_set_text(obj, "");
  lv_obj_set_size(obj, width, lv_font_get_line_height(font));
  lv_obj_set_style_text_font(obj, font, 0);
  lv_obj_set_style_text_color(obj, lv_color_hex(color), 0);
  lv_obj_set_style_text_align(obj, align, 0);
  lv_obj_align(obj, LV_ALIGN_CENTER, x, y);
  return obj;
}

lv_obj_t *button(lv_obj_t *page, int width, int height, int x, int y,
                 bool filled, Action action) {
  auto *obj = lv_obj_create(page);
  lv_obj_remove_style_all(obj);
  lv_obj_set_size(obj, width, height);
  lv_obj_align(obj, LV_ALIGN_CENTER, x, y);
  lv_obj_set_style_radius(obj, LV_RADIUS_CIRCLE, 0);
  lv_obj_set_style_bg_color(obj, lv_color_hex(filled ? foreground : groove), 0);
  lv_obj_set_style_bg_opa(obj, LV_OPA_COVER, 0);
  lv_obj_set_style_bg_color(obj, lv_color_hex(muted), LV_STATE_PRESSED);
  if (monochrome) {
    lv_obj_set_style_border_color(obj, lv_color_hex(foreground), 0);
    lv_obj_set_style_border_width(obj, 2, 0);
  }
  lv_obj_remove_flag(obj, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_add_flag(obj, LV_OBJ_FLAG_CLICKABLE);
  // Gloved fingers: the touch target is larger than the drawn button.
  lv_obj_set_ext_click_area(obj, 10);
  lv_obj_add_event_cb(obj, clicked, LV_EVENT_CLICKED,
                      reinterpret_cast<void *>(
                          static_cast<uintptr_t>(action)));
  return obj;
}

lv_obj_t *iconButton(lv_obj_t *page, int diameter, int x, int y, bool filled,
                     Icon kind, Action action) {
  auto *obj = button(page, diameter, diameter, x, y, filled, action);
  lv_obj_center(icon(obj, kind, diameter * 36 / 100,
                     filled ? background : foreground));
  return obj;
}

// A command the player does not accept is drawn dim and ignores taps.
void setEnabled(lv_obj_t *obj, bool filled, bool enabled) {
  if (lv_obj_has_flag(obj, LV_OBJ_FLAG_CLICKABLE) == enabled)
    return;
  if (enabled)
    lv_obj_add_flag(obj, LV_OBJ_FLAG_CLICKABLE);
  else
    lv_obj_remove_flag(obj, LV_OBJ_FLAG_CLICKABLE);
  auto *glyph = lv_obj_get_child(obj, 0);
  if (filled) {
    lv_obj_set_style_bg_color(
        obj, lv_color_hex(enabled ? foreground : disabled), 0);
    lv_obj_set_style_text_color(
        glyph, lv_color_hex(enabled ? background : groove), 0);
  } else {
    lv_obj_set_style_text_color(
        glyph, lv_color_hex(enabled ? foreground : disabled), 0);
  }
}

// Centre the note and the player's name as one group.
void layoutSource(int y) {
  const lv_font_t *font = lv_obj_get_style_text_font(source, LV_PART_MAIN);
  const char *text = lv_label_get_text(source);
  lv_point_t textSize{};
  lv_text_get_size(&textSize, text, font, 0, 0, LV_COORD_MAX,
                   LV_TEXT_FLAG_NONE);
  const int iconSize = lv_obj_get_width(sourceIcon);
  const int maxText = lv_obj_get_width(source);
  const int textWidth = std::min<int>(textSize.x, maxText);
  const int gap = text[0] == '\0' ? 0 : iconSize / 2;
  const int total = iconSize + gap + textWidth;
  lv_obj_align(sourceIcon, LV_ALIGN_CENTER, -total / 2 + iconSize / 2, y);
  // The label keeps its fixed width and left-aligned text, so the text starts
  // right after the icon wherever the group lands.
  lv_obj_align(source, LV_ALIGN_CENTER,
               -total / 2 + iconSize + gap + maxText / 2, y);
}

int sourceY;

void build(lv_obj_t *page) {
  lv_obj_set_style_bg_color(page, lv_color_hex(background), 0);
  lv_obj_set_style_bg_opa(page, LV_OPA_COVER, 0);
  lv_obj_update_layout(page);
  // Lay the page out in a centered square so it fits both panel shapes.
  const int size = std::min(lv_obj_get_width(page), lv_obj_get_height(page));

  sourceY = -size * 33 / 100;
  source = line(page, &lv_font_montserrat_18, muted, size * 36 / 100, sourceY,
                LV_TEXT_ALIGN_LEFT);
  sourceIcon = icon(page, Icon::Note, 18, muted);
  title = line(page, &lv_font_montserrat_32, foreground, size * 78 / 100,
               -size * 19 / 100);
  subtitle = line(page, &lv_font_montserrat_24, muted, size * 80 / 100,
                  -size * 9 / 100);

  const int barWidth = size * 66 / 100;
  bar = lv_bar_create(page);
  lv_obj_remove_style_all(bar);
  lv_obj_set_size(bar, barWidth, std::max(6, size / 66));
  lv_obj_align(bar, LV_ALIGN_CENTER, 0, size * 2 / 100);
  lv_bar_set_range(bar, 0, 1000);
  lv_obj_set_style_radius(bar, LV_RADIUS_CIRCLE, LV_PART_MAIN);
  lv_obj_set_style_radius(bar, LV_RADIUS_CIRCLE, LV_PART_INDICATOR);
  lv_obj_set_style_bg_color(bar, lv_color_hex(groove), LV_PART_MAIN);
  lv_obj_set_style_bg_opa(bar, LV_OPA_COVER, LV_PART_MAIN);
  lv_obj_set_style_bg_color(bar, lv_color_hex(accent), LV_PART_INDICATOR);
  lv_obj_set_style_bg_opa(bar, LV_OPA_COVER, LV_PART_INDICATOR);
  if (monochrome) {
    lv_obj_set_style_border_color(bar, lv_color_hex(foreground), LV_PART_MAIN);
    lv_obj_set_style_border_width(bar, 1, LV_PART_MAIN);
  }
  const int timeWidth = barWidth / 2;
  elapsed = line(page, &lv_font_montserrat_18, muted, timeWidth,
                 size * 8 / 100, LV_TEXT_ALIGN_LEFT, -timeWidth / 2);
  duration = line(page, &lv_font_montserrat_18, muted, timeWidth,
                  size * 8 / 100, LV_TEXT_ALIGN_RIGHT, timeWidth / 2);

  const int row = size * 26 / 100;
  const int big = size * 19 / 100, small = size * 15 / 100;
  const int column = size * 24 / 100;
  previous = iconButton(page, small, -column, row, false, Icon::Previous,
                        Action::Previous);
  toggle = iconButton(page, big, 0, row, true, Icon::Play, Action::Toggle);
  toggleIcon = lv_obj_get_child(toggle, 0);
  next = iconButton(page, small, column, row, false, Icon::Next, Action::Next);
  pair = button(page, size * 44 / 100, size * 14 / 100, 0, row, true,
                Action::Pair);
  pairText = lv_label_create(pair);
  lv_label_set_text(pairText, i18n::tr(i18n::Text::MusicPairButton));
  lv_obj_set_style_text_font(pairText, &lv_font_montserrat_24, 0);
  lv_obj_set_style_text_color(pairText, lv_color_hex(background), 0);
  lv_obj_center(pairText);
}
} // namespace

void show(lv_obj_t *page, const Model &model, ActionHandler onAction) {
  const bool first = lv_obj_get_child_count(page) == 0;
  if (first)
    build(page);
  handler = onAction;

  if (setText(source, model.source) || first)
    layoutSource(sourceY);
  setText(title, model.title);
  setText(subtitle, model.subtitle);

  setHidden(bar, !model.hasProgress);
  setHidden(elapsed, !model.hasProgress);
  setHidden(duration, !model.hasProgress);
  if (model.hasProgress) {
    if (lv_bar_get_value(bar) != model.progressPermille)
      lv_bar_set_value(bar, model.progressPermille, LV_ANIM_OFF);
    char clock[12];
    formatClock(clock, model.elapsedSeconds);
    setText(elapsed, clock);
    formatClock(clock, model.durationSeconds);
    setText(duration, clock);
  }

  setHidden(previous, !model.showTransport);
  setHidden(toggle, !model.showTransport);
  setHidden(next, !model.showTransport);
  if (model.showPairAction) setText(pairText, i18n::tr(i18n::Text::MusicPairButton));
  setHidden(pair, !model.showPairAction);
  if (model.showTransport) {
    setIcon(toggleIcon, model.playing ? Icon::Pause : Icon::Play);
    setEnabled(previous, false, model.canPrevious);
    setEnabled(toggle, true, model.canToggle);
    setEnabled(next, false, model.canNext);
  }
}
} // namespace music_screen
