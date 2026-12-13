/**
 * @file mapGuidanceLayout.hpp
 * @brief The Map + Navigation overlay's street line: its text and fit.
 */

#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>

// Map + Navigation covers the bottom of the map with the turn arrow and the
// distance. A line above them names the street of the instruction: its street
// part, which the Navigation screen draws below the action ("Turn left" and
// "Kurfuerstendamm" shows "Kurfuerstendamm"), or the whole action when the
// turn names no street ("Continue on Unter den Linden"). A full stop at the
// end is left out. The arrow already shows the turn.
//
// The overlay grows upward by that line, so the arrow and the distance keep
// their place. The line is centred halfway between the overlay's top edge and
// the top of the arrow as it is turned, so it has black above it and keeps
// clear of the arrow's tip. It is drawn in the larger of two fonts that shows
// it whole on one line, else in the smaller one, cut and ended with "...".
//
// The Map + Navigation profile picks one of six sizes for the overlay. Size 6
// is the original; each smaller size shrinks the overlay, the arrow, the
// distance and the street line together, towards the middle of the screen.
// Size 5 is the default: with the street line, size 6 reaches into the rider's
// arrow while it moves.
namespace map_guidance_layout {

constexpr uint8_t kMinimumSize = 1;
constexpr uint8_t kMaximumSize = 6;
constexpr uint8_t kDefaultSize = 5;
constexpr std::size_t kSizeCount = kMaximumSize;

// Each size against size 6, in percent: the overlay's height and the arrow.
constexpr int32_t kSizePercent[kSizeCount] = {40, 48, 58, 70, 84, 100};
// How far the arrow and the distance stay from the middle of the screen. Size
// 5 comes in a little more than its arrow shrinks, so the round panel's edge
// cannot clip a U-turn's tip.
constexpr int32_t kPositionPercent[kSizeCount] = {40, 48, 58, 70, 76, 100};
// Montserrat pixel sizes the overlay draws with at each size. Every one of
// them is built into the firmware with the same characters.
constexpr int32_t kDistanceFontPixels[kSizeCount] = {16, 18, 24, 32, 38, 48};
constexpr int32_t kStreetFontPixels[kSizeCount] = {14, 16, 18, 24, 24, 32};
constexpr int32_t kSmallStreetFontPixels[kSizeCount] = {12, 14, 16, 18, 18,
                                                        24};

constexpr bool isValidSize(uint8_t size) {
  return size >= kMinimumSize && size <= kMaximumSize;
}
constexpr std::size_t sizeIndex(uint8_t size) {
  return isValidSize(size) ? size - kMinimumSize : kDefaultSize - kMinimumSize;
}
// Rounded to the nearest pixel, halves away from zero.
constexpr int32_t percentOf(int32_t value, int32_t percent) {
  const int32_t product = value * percent;
  return (product + (product < 0 ? -50 : 50)) / 100;
}
constexpr int32_t scaled(int32_t value, uint8_t size) {
  return percentOf(value, kSizePercent[sizeIndex(size)]);
}

// The overlay before the street line: the bottom third of the screen at
// size 6.
constexpr int32_t baseOverlayHeight(int32_t screenHeight, uint8_t size) {
  return scaled(screenHeight / 3, size);
}
constexpr int32_t kOverlayPadding = 8;
// At least this much between the street line and the row of arrow and
// distance, which begins below the old top padding.
constexpr int32_t kStreetGap = 4;

// How much the street line, `lineHeight` tall, grows the overlay. Even, so
// the arrow and the distance move down by exactly half of it and stay where
// they were before the line was added.
constexpr int32_t streetBandHeight(int32_t lineHeight) {
  return ((lineHeight + kStreetGap - kOverlayPadding + 1) / 2) * 2;
}
constexpr int32_t overlayHeight(int32_t screenHeight, int32_t lineHeight,
                                uint8_t size) {
  return baseOverlayHeight(screenHeight, size) + streetBandHeight(lineHeight);
}

// The turn arrow: a 100 px square image (navup.c) whose pixels drawn at half
// opacity or more span rows 9-87 and columns 26-73 (only faint edge pixels lie
// outside), turned about its centre and zoomed. Size 6
// zooms it by 384/256 on screens taller than 320 px, else by 192/256.
constexpr int32_t kArrowImageSize = 100;
constexpr int32_t kArrowPivot = 50;
constexpr int32_t kArrowFirstRow = 9;
constexpr int32_t kArrowLastRow = 87;
constexpr int32_t kArrowFirstColumn = 26;
constexpr int32_t kArrowLastColumn = 73;
constexpr int32_t arrowZoom(int32_t screenHeight, uint8_t size) {
  return scaled(screenHeight > 320 ? 384 : 192, size);
}
// How far the arrow's drawn pixels reach above its centre, in image pixels,
// for the angles Map + Navigation uses (tenths of a degree, clockwise).
constexpr int32_t arrowReachAbove(int32_t angleTenths) {
  const int32_t angle = ((angleTenths % 3600) + 3600) % 3600;
  if (angle == 900) // right: the image's left edge points up
    return kArrowPivot - kArrowFirstColumn;
  if (angle == 2700) // left: its right edge points up
    return kArrowLastColumn + 1 - kArrowPivot;
  if (angle == 1800) // U-turn: upside down
    return kArrowLastRow + 1 - kArrowPivot;
  return kArrowPivot - kArrowFirstRow; // ahead, and anything else
}

// Screen row of the arrow's centre: LVGL's LEFT_MID puts the 100 px image's
// middle at half the overlay's padded content, then the image moves down by
// half the street band.
constexpr int32_t arrowCentreRow(int32_t screenHeight, int32_t height,
                                 int32_t band) {
  return screenHeight - height + kOverlayPadding +
         (height - 2 * kOverlayPadding) / 2 - kArrowImageSize / 2 + band / 2 +
         kArrowPivot;
}
// Screen row of the arrow's top as drawn.
constexpr int32_t arrowTopRow(int32_t screenHeight, int32_t height,
                              int32_t band, int32_t zoom,
                              int32_t angleTenths) {
  return arrowCentreRow(screenHeight, height, band) -
         (arrowReachAbove(angleTenths) * zoom + 255) / 256;
}

// Size 6 puts the arrow's centre 134 px from the left and the distance at
// 220 px; smaller sizes move both towards the middle of the screen.
constexpr int32_t kArrowCentreX = 134;
constexpr int32_t kDistanceX = 220;
constexpr int32_t kDistanceWidth = 205;
constexpr int32_t towardsMiddle(int32_t screenWidth, int32_t x, uint8_t size) {
  return screenWidth / 2 +
         percentOf(x - screenWidth / 2, kPositionPercent[sizeIndex(size)]);
}
// LEFT_MID offsets inside the padded content.
constexpr int32_t arrowOffsetX(int32_t screenWidth, uint8_t size) {
  return towardsMiddle(screenWidth, kArrowCentreX, size) - kArrowPivot -
         kOverlayPadding;
}
constexpr int32_t distanceOffsetX(int32_t screenWidth, uint8_t size) {
  return towardsMiddle(screenWidth, kDistanceX, size) - kOverlayPadding;
}

// Screen row of the top of a street line `lineHeight` tall: centred halfway
// between the overlay's top and the arrow's top, never above the overlay.
constexpr int32_t streetTopRow(int32_t overlayTop, int32_t arrowTop,
                               int32_t lineHeight) {
  const int32_t top = (overlayTop + arrowTop - lineHeight + 1) / 2;
  return top > overlayTop ? top : overlayTop;
}

// Writes the street line for an instruction's `action` and `street` parts
// (navigation_instruction_packet.hpp) into `buffer`.
inline void streetText(const char *action, const char *street, char *buffer,
                       std::size_t size) {
  if (size == 0) {
    return;
  }
  buffer[0] = '\0';
  if (action == nullptr) {
    action = "";
  }

  const auto trimmed = [](const char *start, std::size_t &length) {
    while (*start == ' ') {
      ++start;
    }
    length = std::strlen(start);
    while (length > 0 && start[length - 1] == ' ') {
      --length;
    }
    if (length > 0 && start[length - 1] == '.') {
      --length;
    }
    while (length > 0 && start[length - 1] == ' ') {
      --length;
    }
    return start;
  };

  std::size_t length = 0;
  const char *start = trimmed(action, length);
  if (street != nullptr) {
    std::size_t streetLength = 0;
    const char *named = trimmed(street, streetLength);
    if (streetLength > 0) {
      start = named;
      length = streetLength;
    }
  }
  if (length >= size) {
    // Never half a letter: back up to the start of the cut code point.
    length = size - 1;
    while (length > 0 &&
           (static_cast<unsigned char>(start[length]) & 0xC0) == 0x80) {
      --length;
    }
  }
  std::memcpy(buffer, start, length);
  buffer[length] = '\0';
}

} // namespace map_guidance_layout
