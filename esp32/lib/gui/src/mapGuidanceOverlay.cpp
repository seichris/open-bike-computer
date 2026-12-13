/**
 * @file mapGuidanceOverlay.cpp
 * @brief The Map + Navigation overlay: street, turn arrow and distance.
 */

#include "mapGuidanceOverlay.hpp"
#include "../../tft/tft.hpp"
#include "../../board/board.hpp"
#include "mapGuidanceLayout.hpp"
#include "navScr.hpp"
#include "navigationInstructionLayout.hpp"
#include <array>
#include <cstdio>
#include <cstring>

namespace {

namespace layout = map_guidance_layout;

constexpr char kEllipsis[] = "...";
// A street or action part is at most 120 bytes; room for it and the ellipsis.
constexpr std::size_t kStreetBytes = 128;

// The overlay as last laid out.
struct Layout {
  lv_obj_t *overlay = nullptr;
  bool streetShown = true;
  uint8_t size = layout::kDefaultSize;
  int32_t height = 0;
  int32_t band = 0;
  int32_t zoom = 0;
  uint32_t generation = 0;
};
Layout laidOut;

// The street line as last placed.
lv_obj_t *placedStreet = nullptr;
char placedLine[kStreetBytes] = "";
int16_t placedAngle = 0;
uint32_t placedGeneration = 0;

const lv_font_t *montserrat(int32_t pixels) {
  switch (pixels) {
  case 12:
    return &lv_font_montserrat_12;
  case 14:
    return &lv_font_montserrat_14;
  case 16:
    return &lv_font_montserrat_16;
  case 18:
    return &lv_font_montserrat_18;
  case 32:
    return &lv_font_montserrat_32;
  case 38:
    return &lv_font_montserrat_38;
  case 48:
    return &lv_font_montserrat_48;
  case 24:
  default:
    return &lv_font_montserrat_24;
  }
}

// Larger first.
std::array<const lv_font_t *, 2> streetFonts(uint8_t size) {
  const std::size_t index = layout::sizeIndex(size);
  return {montserrat(layout::kStreetFontPixels[index]),
          montserrat(layout::kSmallStreetFontPixels[index])};
}

int32_t textWidth(const char *text, const lv_font_t *font) {
  lv_point_t size{};
  lv_text_get_size(&size, text, font, 0, 0, LV_COORD_MAX, LV_TEXT_FLAG_NONE);
  return size.x;
}

// The widest line shown whole with its top at screen row `top`.
int32_t streetWidth(const lv_font_t *font, int32_t top) {
  const int32_t contentWidth = TFT_WIDTH - 2 * layout::kOverlayPadding;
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

// Picks the font, cuts the text and places `line` for the current layout and
// the arrow's angle.
void placeStreet(lv_obj_t *street, const char *line, int16_t arrowAngle) {
  char text[kStreetBytes];
  std::snprintf(text, sizeof(text), "%s", line);
  const int32_t overlayTop = TFT_HEIGHT - laidOut.height;
  const int32_t arrowTop = layout::arrowTopRow(
      TFT_HEIGHT, laidOut.height, laidOut.band, laidOut.zoom, arrowAngle);
  const auto fonts = streetFonts(laidOut.size);
  const lv_font_t *font = fonts.back();
  int32_t width = 0;
  int32_t top = overlayTop;
  for (const lv_font_t *candidate : fonts) {
    font = candidate;
    top = layout::streetTopRow(overlayTop, arrowTop,
                               lv_font_get_line_height(font));
    width = streetWidth(font, top);
    if (textWidth(text, font) <= width) {
      break;
    }
  }
  if (textWidth(text, font) > width) {
    shorten(text, font, width);
  }

  lv_obj_set_style_text_font(street, font, 0);
  lv_obj_set_size(street, width, lv_font_get_line_height(font));
  // TOP_MID offsets count from the top of the overlay's padded content.
  lv_obj_align(street, LV_ALIGN_TOP_MID, 0,
               top - overlayTop - layout::kOverlayPadding);
  lv_label_set_text(street, text);
}

} // namespace

void setMapGuidanceStreet(const MapGuidanceOverlayParts &parts,
                          const char *action, const char *streetName,
                          int16_t arrowAngle) {
  lv_obj_t *street = parts.street;
  if (street == nullptr || parts.overlay != laidOut.overlay) {
    return;
  }
  // Leaves room for shorten() to add the ellipsis.
  char line[kStreetBytes];
  layout::streetText(action, streetName, line,
                     sizeof(line) - (sizeof(kEllipsis) - 1));
  if (street == placedStreet && arrowAngle == placedAngle &&
      placedGeneration == laidOut.generation &&
      std::strcmp(line, placedLine) == 0) {
    return;
  }
  placedStreet = street;
  placedAngle = arrowAngle;
  placedGeneration = laidOut.generation;
  std::memcpy(placedLine, line, sizeof(line));
  placeStreet(street, line, arrowAngle);
}

void setMapGuidanceLayout(const MapGuidanceOverlayParts &parts,
                          bool streetShown, uint8_t size) {
  if (parts.overlay == nullptr || parts.street == nullptr ||
      parts.arrow == nullptr || parts.distance == nullptr) {
    return;
  }
  size = layout::isValidSize(size) ? size : layout::kDefaultSize;
  if (parts.overlay == laidOut.overlay && streetShown == laidOut.streetShown &&
      size == laidOut.size) {
    return;
  }
  const std::size_t index = layout::sizeIndex(size);
  laidOut.overlay = parts.overlay;
  laidOut.streetShown = streetShown;
  laidOut.size = size;
  laidOut.band =
      streetShown
          ? layout::streetBandHeight(lv_font_get_line_height(
                montserrat(layout::kStreetFontPixels[index])))
          : 0;
  laidOut.height = layout::baseOverlayHeight(TFT_HEIGHT, size) + laidOut.band;
  laidOut.zoom = layout::arrowZoom(TFT_HEIGHT, size);
  ++laidOut.generation;

  lv_obj_set_size(parts.overlay, TFT_WIDTH, laidOut.height);
  lv_obj_set_pos(parts.overlay, 0, TFT_HEIGHT - laidOut.height);
  if (streetShown) {
    lv_obj_clear_flag(parts.street, LV_OBJ_FLAG_HIDDEN);
  } else {
    lv_obj_add_flag(parts.street, LV_OBJ_FLAG_HIDDEN);
  }
  // With the street, the arrow and the distance sit half the band lower in an
  // overlay one band taller: the same pixels as without it.
  lv_img_set_zoom(parts.arrow, laidOut.zoom);
  lv_obj_align(parts.arrow, LV_ALIGN_LEFT_MID,
               layout::arrowOffsetX(TFT_WIDTH, size), laidOut.band / 2);
  lv_obj_set_style_text_font(
      parts.distance, montserrat(layout::kDistanceFontPixels[index]), 0);
  lv_obj_set_width(parts.distance,
                   layout::scaled(layout::kDistanceWidth, size));
  lv_obj_align(parts.distance, LV_ALIGN_LEFT_MID,
               layout::distanceOffsetX(TFT_WIDTH, size), laidOut.band / 2);
  if (placedStreet == parts.street) {
    placedGeneration = laidOut.generation;
    placeStreet(parts.street, placedLine, placedAngle);
  }
}

MapGuidanceOverlayParts createMapGuidanceOverlayParts(lv_obj_t *parent) {
  MapGuidanceOverlayParts parts;
  parts.overlay = lv_obj_create(parent);
  lv_obj_remove_style_all(parts.overlay);
  lv_obj_clear_flag(parts.overlay, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_add_flag(parts.overlay, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_set_style_bg_color(parts.overlay, lv_color_black(), 0);
  lv_obj_set_style_bg_opa(parts.overlay, 230, 0);
  lv_obj_set_style_pad_all(parts.overlay, layout::kOverlayPadding, 0);

  parts.street = lv_label_create(parts.overlay);
  lv_obj_set_style_text_color(parts.street, lv_color_white(), 0);
  lv_obj_set_style_text_align(parts.street, LV_TEXT_ALIGN_CENTER, 0);
  lv_label_set_long_mode(parts.street, LV_LABEL_LONG_CLIP);

  parts.arrow = lv_img_create(parts.overlay);
  LV_IMG_DECLARE(navup);
  lv_img_set_src(parts.arrow, &navup);
  applyNavigationArrowStyle(parts.arrow);
  lv_img_set_pivot(parts.arrow, layout::kArrowPivot, layout::kArrowPivot);

  parts.distance = lv_label_create(parts.overlay);
  lv_obj_set_style_text_color(parts.distance, lv_color_white(), 0);
  lv_obj_set_style_text_align(parts.distance, LV_TEXT_ALIGN_LEFT, 0);
  lv_label_set_long_mode(parts.distance, LV_LABEL_LONG_CLIP);
  lv_label_set_text_static(parts.distance, "--");

  laidOut = Layout{};
  placedStreet = nullptr;
  setMapGuidanceLayout(parts, true, layout::kDefaultSize);
  setMapGuidanceStreet(parts, "", "", 0);
  return parts;
}
