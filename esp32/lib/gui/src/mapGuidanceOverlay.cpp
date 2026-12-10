/**
 * @file mapGuidanceOverlay.cpp
 * @brief The Map + Navigation overlay: street, turn arrow and distance.
 */

#include "mapGuidanceOverlay.hpp"
#include "../../board/board.hpp"
#include "mapGuidanceLayout.hpp"
#include "navScr.hpp"
#include "navigationInstructionLayout.hpp"
#include <array>
#include <cstdio>
#include <cstring>

namespace {

// Larger first. The Navigation screen already draws both.
const std::array<const lv_font_t *, 2> kStreetFonts = {
    &lv_font_montserrat_32, &lv_font_montserrat_24};
constexpr char kEllipsis[] = "...";
// An instruction is at most 63 bytes; room for it and the ellipsis.
constexpr std::size_t kStreetBytes = 72;

lv_obj_t *lastStreet = nullptr;
char lastInstruction[kStreetBytes] = "";
lv_obj_t *laidOutOverlay = nullptr;
bool laidOutStreetShown = false;

int32_t bandLineHeight() {
  return lv_font_get_line_height(kStreetFonts.front());
}

int32_t textWidth(const char *text, const lv_font_t *font) {
  lv_point_t size{};
  lv_text_get_size(&size, text, font, 0, 0, LV_COORD_MAX, LV_TEXT_FLAG_NONE);
  return size.x;
}

// The widest line shown whole with its top at screen row `top`.
int32_t streetWidth(const lv_font_t *font, int32_t top) {
  const int32_t contentWidth =
      TFT_WIDTH - 2 * map_guidance_layout::kOverlayPadding;
  if (!board::display::round) {
    return contentWidth;
  }
  const int32_t chord = navigation_instruction_layout::roundLineWidth(
      TFT_WIDTH, top, lv_font_get_line_height(font));
  return chord < contentWidth ? chord : contentWidth;
}

// Cuts `text` letter by letter until it and "..." fit in `width`.
void shorten(char *text, const lv_font_t *font, int32_t width) {
  std::size_t length = std::strlen(text);
  char candidate[kStreetBytes + sizeof(kEllipsis)];
  while (length > 0) {
    do {
      --length;
    } while (length > 0 &&
             (static_cast<unsigned char>(text[length]) & 0xC0) == 0x80);
    std::size_t kept = length;
    while (kept > 0 && text[kept - 1] == ' ') {
      --kept;
    }
    std::memcpy(candidate, text, kept);
    std::memcpy(candidate + kept, kEllipsis, sizeof(kEllipsis));
    if (textWidth(candidate, font) <= width) {
      std::memcpy(text, candidate, kept + sizeof(kEllipsis));
      return;
    }
  }
  text[0] = '\0';
}

} // namespace

void setMapGuidanceStreet(lv_obj_t *street, const char *instruction) {
  if (street == nullptr) {
    return;
  }
  char key[kStreetBytes];
  std::snprintf(key, sizeof(key), "%s", instruction ? instruction : "");
  if (street == lastStreet && std::strcmp(key, lastInstruction) == 0) {
    return;
  }
  lastStreet = street;
  std::memcpy(lastInstruction, key, sizeof(key));

  // Leaves room for shorten() to add the ellipsis.
  char text[kStreetBytes];
  map_guidance_layout::streetText(key, text,
                                  sizeof(text) - (sizeof(kEllipsis) - 1));
  const int32_t bandLine = bandLineHeight();
  const lv_font_t *font = kStreetFonts.back();
  int32_t width = 0;
  for (const lv_font_t *candidate : kStreetFonts) {
    font = candidate;
    width = streetWidth(
        font, map_guidance_layout::streetTop(TFT_HEIGHT, bandLine,
                                             lv_font_get_line_height(font)));
    if (textWidth(text, font) <= width) {
      break;
    }
  }
  if (textWidth(text, font) > width) {
    shorten(text, font, width);
  }

  const int32_t lineHeight = lv_font_get_line_height(font);
  lv_obj_set_style_text_font(street, font, 0);
  lv_obj_set_size(street, width, lineHeight);
  lv_obj_align(street, LV_ALIGN_TOP_MID, 0,
               map_guidance_layout::streetOffset(bandLine, lineHeight));
  lv_label_set_text(street, text);
}

void setMapGuidanceStreetShown(const MapGuidanceOverlayParts &parts,
                               bool shown) {
  if (parts.overlay == nullptr || parts.street == nullptr ||
      parts.arrow == nullptr || parts.distance == nullptr) {
    return;
  }
  if (parts.overlay == laidOutOverlay && shown == laidOutStreetShown) {
    return;
  }
  laidOutOverlay = parts.overlay;
  laidOutStreetShown = shown;

  const int32_t band =
      shown ? map_guidance_layout::streetBandHeight(bandLineHeight()) : 0;
  const int32_t height = map_guidance_layout::baseOverlayHeight(TFT_HEIGHT) + band;
  lv_obj_set_size(parts.overlay, TFT_WIDTH, height);
  lv_obj_set_pos(parts.overlay, 0, TFT_HEIGHT - height);
  if (shown) {
    lv_obj_clear_flag(parts.street, LV_OBJ_FLAG_HIDDEN);
  } else {
    lv_obj_add_flag(parts.street, LV_OBJ_FLAG_HIDDEN);
  }
  // With the street, the arrow and the distance sit half the band lower in an
  // overlay one band taller: the same pixels as without it.
  lv_obj_align(parts.arrow, LV_ALIGN_LEFT_MID, 76, band / 2);
  lv_obj_align(parts.distance, LV_ALIGN_LEFT_MID, 212, band / 2);
}

MapGuidanceOverlayParts createMapGuidanceOverlayParts(lv_obj_t *parent) {
  MapGuidanceOverlayParts parts;
  parts.overlay = lv_obj_create(parent);
  lv_obj_remove_style_all(parts.overlay);
  lv_obj_clear_flag(parts.overlay, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_add_flag(parts.overlay, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_set_style_bg_color(parts.overlay, lv_color_black(), 0);
  lv_obj_set_style_bg_opa(parts.overlay, 230, 0);
  lv_obj_set_style_pad_all(parts.overlay, map_guidance_layout::kOverlayPadding,
                           0);

  parts.street = lv_label_create(parts.overlay);
  lv_obj_set_style_text_color(parts.street, lv_color_white(), 0);
  lv_obj_set_style_text_align(parts.street, LV_TEXT_ALIGN_CENTER, 0);
  lv_label_set_long_mode(parts.street, LV_LABEL_LONG_CLIP);
  lastStreet = nullptr;
  setMapGuidanceStreet(parts.street, "");

  parts.arrow = lv_img_create(parts.overlay);
  LV_IMG_DECLARE(navup);
  lv_img_set_src(parts.arrow, &navup);
  applyNavigationArrowStyle(parts.arrow);
  lv_img_set_zoom(parts.arrow, TFT_HEIGHT > 320 ? iconScale * 2 : iconScale);
  lv_img_set_pivot(parts.arrow, 50, 50);

  parts.distance = lv_label_create(parts.overlay);
  lv_obj_set_width(parts.distance, 205);
  lv_obj_set_style_text_font(parts.distance, &lv_font_montserrat_48, 0);
  lv_obj_set_style_text_color(parts.distance, lv_color_white(), 0);
  lv_obj_set_style_text_align(parts.distance, LV_TEXT_ALIGN_LEFT, 0);
  lv_label_set_long_mode(parts.distance, LV_LABEL_LONG_CLIP);
  lv_label_set_text_static(parts.distance, "--");
  laidOutOverlay = nullptr;
  setMapGuidanceStreetShown(parts, true);
  return parts;
}
