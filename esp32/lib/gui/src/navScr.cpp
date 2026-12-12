/**
 * @file navScr.cpp
 * @author Jordi Gauchía (jgauchia@jgauchia.com)
 * @brief  LVGL - Navigation screen 
 * @version 0.2.2
 * @date 2025-05
 */

#include "navScr.hpp"
#include "../../tft/tft.hpp"
#include "../../board/board.hpp"
#include "lvgl_private.h"
#include "navigationInstructionLayout.hpp"
#include "../../ble_navigation/navigation_instruction_packet.hpp"
#include <array>
#include <cstdio>
#include <cstring>

lv_obj_t *nameNav;
lv_obj_t *latNav;
lv_obj_t *lonNav;
lv_obj_t *distNav;
lv_obj_t *arrowNav;

void applyNavigationArrowStyle(lv_obj_t *arrow) {
  if (!arrow) {
    return;
  }
  lv_obj_set_style_image_recolor(arrow, lv_color_white(), 0);
  lv_obj_set_style_image_recolor_opa(arrow, LV_OPA_COVER, 0);
}

void formatNavigationInstruction(const char *action, const char *street,
                                 char *buffer, size_t bufferSize) {
  navigation_instruction_packet::lines(action, street, buffer, bufferSize);
}

// Largest first. Other screens already use all four, so none is new to the
// image.
static const std::array<const lv_font_t *, 4> kInstructionFonts = {
    &lv_font_montserrat_48, &lv_font_montserrat_38, &lv_font_montserrat_32,
    &lv_font_montserrat_24};

// Cache the source, since a clipped label holds only its visible prefix.
// A new maneuver can be identical to that prefix and need a larger font.
static char lastInstruction[2 * navigation_instruction_packet::kPartBytes + 2]{};

static int32_t instructionWidth() { return TFT_WIDTH - 24; }
// 0 on a rectangular panel.
static int32_t roundDiameter() {
  return board::display::round ? TFT_WIDTH : 0;
}

// How tall `text` is when wrapped at `width`, whether a round panel shows
// each of its lines whole where the text is centred in `available`, and
// whether a line ends inside a word. The wrapping and the widths are the
// label's own.
static navigation_instruction_layout::Candidate
measureInstruction(const char *text, const lv_font_t *font, int32_t width,
                   int32_t letterSpace, int32_t lineSpace, int32_t available) {
  lv_point_t size{};
  lv_text_get_size(&size, text, font, letterSpace, lineSpace, width,
                   LV_TEXT_FLAG_NONE);
  navigation_instruction_layout::Candidate measured{size.y, true, true};
  const int32_t diameter = roundDiameter();
  const int32_t lineHeight = lv_font_get_line_height(font);
  const int32_t bottom = navigation_instruction_layout::kInstructionTop +
      navigation_instruction_layout::clippedHeight(available, lineHeight + lineSpace);
  int32_t lineTop = navigation_instruction_layout::centredTop(available, size.y);
  for (const char *cursor = text; *cursor != '\0';) {
    int32_t lineWidth = 0;
    const uint32_t length = lv_text_get_next_line(
        cursor, font, letterSpace, width, &lineWidth, LV_TEXT_FLAG_NONE);
    if (length == 0) {
      break;
    }
    if (diameter > 0 &&
        lineWidth > navigation_instruction_layout::roundLineWidth(
                        diameter, lineTop, lineHeight)) {
      measured.insideScreen = false;
    }
    if (navigation_instruction_layout::splitsWord(
            cursor[length - 1], cursor[length], LV_TXT_BREAK_CHARS)) {
      measured.wholeWords = false;
    }
    cursor += length;
    if (lineTop + lineHeight <= bottom) {
      measured.visibleBytes = static_cast<std::size_t>(cursor - text);
    }
    lineTop += lineHeight + lineSpace;
  }
  return measured;
}

void setNavigationInstruction(const char *formatted) {
  if (!nameNav || !formatted || strcmp(lastInstruction, formatted) == 0) {
    return;
  }

  const int32_t letterSpace =
      lv_obj_get_style_text_letter_space(nameNav, LV_PART_MAIN);
  const int32_t lineSpace =
      lv_obj_get_style_text_line_space(nameNav, LV_PART_MAIN);
  // The distance label is one line of the largest font.
  const int32_t available = navigation_instruction_layout::availableHeight(
      TFT_HEIGHT, lv_font_get_line_height(kInstructionFonts[0]));
  // Each font at the label's width, then at the width a round panel shows at
  // the text's first line. Lines further down have more room than the first,
  // so a text wrapped at that width is inside the panel.
  std::array<navigation_instruction_layout::Candidate,
             2 * kInstructionFonts.size()>
      candidates{};
  std::array<int32_t, 2 * kInstructionFonts.size()> widths{};
  const int32_t fullWidth = instructionWidth();
  const int32_t diameter = roundDiameter();
  for (std::size_t index = 0; index < kInstructionFonts.size(); ++index) {
    const lv_font_t *font = kInstructionFonts[index];
    const int32_t lineHeight = lv_font_get_line_height(font);
    const std::size_t full = 2 * index;
    const std::size_t narrow = full + 1;
    widths[full] = fullWidth;
    candidates[full] = measureInstruction(formatted, font, fullWidth,
                                          letterSpace, lineSpace, available);
    // A rectangular panel has one width for every line.
    widths[narrow] = fullWidth;
    candidates[narrow] = candidates[full];
    if (diameter <= 0) {
      continue;
    }
    // Wrapping at the first line's width can add a line, which moves the
    // centred text up where the panel is narrower, so narrow it again until
    // the lines fit. The width at kInstructionTop always does.
    for (int attempt = 0; attempt < 4 && !candidates[narrow].insideScreen;
         ++attempt) {
      const int32_t width = navigation_instruction_layout::roundLineWidth(
          diameter,
          navigation_instruction_layout::centredTop(available,
                                                    candidates[narrow].height),
          lineHeight);
      if (width >= widths[narrow]) {
        break;
      }
      widths[narrow] = width;
      candidates[narrow] = measureInstruction(formatted, font, width,
                                              letterSpace, lineSpace,
                                              available);
    }
    if (!candidates[narrow].insideScreen) {
      widths[narrow] = navigation_instruction_layout::roundLineWidth(
          diameter, navigation_instruction_layout::kInstructionTop, lineHeight);
      candidates[narrow] = measureInstruction(
          formatted, font, widths[narrow], letterSpace, lineSpace, available);
    }
  }

  const std::size_t chosen =
      navigation_instruction_layout::candidateIndex(candidates, available);
  const lv_font_t *font = kInstructionFonts[chosen / 2];
  if (lv_obj_get_style_text_font(nameNav, LV_PART_MAIN) != font) {
    lv_obj_set_style_text_font(nameNav, font, 0);
  }
  lv_obj_set_width(nameNav, widths[chosen]);
  lv_obj_set_height(
      nameNav, candidates[chosen].height <= available
                   ? LV_SIZE_CONTENT
                   : navigation_instruction_layout::clippedHeight(
                         available, lv_font_get_line_height(font) + lineSpace));
  lv_obj_align(nameNav, LV_ALIGN_TOP_MID, 0,
               navigation_instruction_layout::centredTop(
                   available, candidates[chosen].height));
  // LVGL gives wrapped text an extra draw margin for accents. A height
  // limit alone leaves the tops of the next row of letters on screen.
  // Use LVGL's own line ends so we never split a UTF-8 character.
  if (candidates[chosen].height > available) {
    auto end = candidates[chosen].visibleBytes;
    while (end && (formatted[end - 1] == '\n' || formatted[end - 1] == '\r' ||
                   formatted[end - 1] == ' ')) {
      --end;
    }
    lv_label_set_text_fmt(nameNav, "%.*s", static_cast<int>(end), formatted);
  } else {
    lv_label_set_text(nameNav, formatted);
  }
  std::snprintf(lastInstruction, sizeof(lastInstruction), "%s", formatted);
}

/**
 * @brief Navigation screen
 *
 * @param screen 
 */
void navigationScr(_lv_obj_t *screen) {
  lv_obj_set_style_bg_color(screen, lv_color_black(), 0);
  lv_obj_set_style_bg_opa(screen, LV_OPA_COVER, 0);

  lastInstruction[0] = '\0';
  nameNav = lv_label_create(screen);
  lv_obj_set_style_text_font(nameNav, kInstructionFonts[0], 0);
  lv_obj_set_style_text_color(nameNav, lv_color_white(), 0);
  lv_obj_set_style_text_align(nameNav, LV_TEXT_ALIGN_CENTER, 0);
  lv_label_set_long_mode(nameNav, LV_LABEL_LONG_WRAP);
  lv_obj_set_width(nameNav, instructionWidth());
  lv_label_set_text_static(nameNav, "");
  lv_obj_align(nameNav, LV_ALIGN_TOP_MID, 0,
               navigation_instruction_layout::kInstructionTop);

  latNav = lv_label_create(screen);
  lv_obj_set_style_text_font(latNav, fontOptions, 0);
  lv_label_set_text_fmt(latNav, "%s", "");
  lv_obj_add_flag(latNav, LV_OBJ_FLAG_HIDDEN);
  
  lonNav = lv_label_create(screen);
  lv_obj_set_style_text_font(lonNav, fontOptions, 0);
  lv_label_set_text_fmt(lonNav, "%s", "");
  lv_obj_add_flag(lonNav, LV_OBJ_FLAG_HIDDEN);

  distNav = lv_label_create(screen);
  lv_obj_set_style_text_font(distNav, &lv_font_montserrat_48, 0);
  lv_obj_set_style_text_color(distNav, lv_color_white(), 0);
  lv_obj_set_style_text_align(distNav, LV_TEXT_ALIGN_CENTER, 0);
  lv_label_set_text_static(distNav, "--");
  lv_obj_set_width(distNav, TFT_WIDTH);
  lv_obj_align(distNav, LV_ALIGN_CENTER, 0,
               navigation_instruction_layout::kDistanceCenterOffset);

  arrowNav = lv_img_create(screen);
  lv_img_set_zoom(arrowNav, iconScale * 2);
  lv_obj_update_layout(arrowNav);
  lv_obj_align(arrowNav, LV_ALIGN_BOTTOM_MID, 0, -30);

  LV_IMG_DECLARE(navup);
  lv_img_set_src(arrowNav, &navup);
  applyNavigationArrowStyle(arrowNav);
  lv_img_set_pivot(arrowNav, 50, 50);
}

