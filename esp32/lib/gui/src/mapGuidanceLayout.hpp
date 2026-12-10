/**
 * @file mapGuidanceLayout.hpp
 * @brief The Map + Navigation overlay's street line: its text and fit.
 */

#pragma once

#include <cstddef>
#include <cstdint>
#include <cstring>

// Map + Navigation covers the bottom of the map with the turn arrow and the
// distance. A line above them names the street of the instruction: the text
// after " onto ", where the Navigation screen also splits it ("Turn left onto
// Kurfuerstendamm" shows "Kurfuerstendamm"), or the whole instruction when it
// has none ("Continue on Unter den Linden"). A full stop at the end is left
// out. The arrow already shows the turn.
//
// The overlay grows upward by that line, so the arrow and the distance keep
// their place. The line sits at the overlay's top edge, in place of its top
// padding, which keeps the overlay below the rider's marker in the middle of
// the map. It is drawn in the larger of two fonts that shows it whole on one
// line, else in the smaller one, cut and ended with "...".
namespace map_guidance_layout {

// The overlay before the street line: the bottom third of the screen.
constexpr int32_t baseOverlayHeight(int32_t screenHeight) {
  return screenHeight / 3;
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
constexpr int32_t overlayHeight(int32_t screenHeight, int32_t lineHeight) {
  return baseOverlayHeight(screenHeight) + streetBandHeight(lineHeight);
}
// The street line's offset from the top of the overlay's padded content: a
// line `fontLineHeight` tall centred where the larger font's
// `bandLineHeight` line sits, at the overlay's top edge.
constexpr int32_t streetOffset(int32_t bandLineHeight,
                               int32_t fontLineHeight) {
  return -kOverlayPadding + (bandLineHeight - fontLineHeight) / 2;
}
// Screen row of that line's top.
constexpr int32_t streetTop(int32_t screenHeight, int32_t bandLineHeight,
                            int32_t fontLineHeight) {
  return screenHeight - overlayHeight(screenHeight, bandLineHeight) +
         kOverlayPadding + streetOffset(bandLineHeight, fontLineHeight);
}

// Writes the street line for `instruction` into `buffer`.
inline void streetText(const char *instruction, char *buffer,
                       std::size_t size) {
  if (size == 0) {
    return;
  }
  buffer[0] = '\0';
  if (instruction == nullptr) {
    return;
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
  const char *start = trimmed(instruction, length);
  static constexpr char kOnto[] = " onto ";
  if (const char *onto = std::strstr(instruction, kOnto)) {
    std::size_t streetLength = 0;
    const char *street = trimmed(onto + sizeof(kOnto) - 1, streetLength);
    if (streetLength > 0) {
      start = street;
      length = streetLength;
    }
  }
  if (length >= size) {
    length = size - 1;
  }
  std::memcpy(buffer, start, length);
  buffer[length] = '\0';
}

} // namespace map_guidance_layout
