/**
 * @file navigationInstructionLayout.hpp
 * @brief How the Navigation screen's instruction is drawn: font and width.
 */

#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

// The Navigation screen stacks the instruction, the distance and the arrow.
// The distance and the arrow keep their place and size, so the instruction has
// a fixed height above the distance. It is drawn in the largest font whose
// wrapped text ends there: "Turn right / onto / Rua Antonio / Maria Cardoso."
// is four lines in the largest font and ran into the distance. The text is
// centred in that height, so a short one sits just above the distance rather
// than at the top of the screen.
//
// On the round panel a line near the top is also narrower than the label, so
// each font is tried at the label's width first and then at the width the
// panel shows whole at the text's first line. A way of drawing it that splits
// a word is used only when no other fits.
namespace navigation_instruction_layout {

constexpr int32_t kInstructionTop = 72;
// The distance label is centred this far below the middle of the screen.
constexpr int32_t kDistanceCenterOffset = 38;
constexpr int32_t kGapAboveDistance = 4;
// Kept free between a line's ends and the edge of a round panel.
constexpr int32_t kRoundMargin = 1;

constexpr int32_t distanceTop(int32_t screenHeight, int32_t distanceHeight) {
  return (screenHeight - distanceHeight) / 2 + kDistanceCenterOffset;
}

constexpr int32_t availableHeight(int32_t screenHeight,
                                  int32_t distanceHeight) {
  return distanceTop(screenHeight, distanceHeight) - kGapAboveDistance -
         kInstructionTop;
}

// Top of a text `height` tall centred in the `available` height below
// kInstructionTop. A text taller than that starts at kInstructionTop.
constexpr int32_t centredTop(int32_t available, int32_t height) {
  return height < available ? kInstructionTop + (available - height) / 2
                            : kInstructionTop;
}

// Width of a round panel of `diameter` at pixel row `y`, 0 outside it.
constexpr int32_t chordWidth(int32_t diameter, int32_t y) {
  if (y <= 0 || y >= diameter) {
    return 0;
  }
  // (chord / 2)^2 = r^2 - (r - y)^2 = y * (diameter - y)
  const int64_t square = 4 * static_cast<int64_t>(y) * (diameter - y);
  int64_t root = 0;
  while ((root + 1) * (root + 1) <= square) {
    ++root;
  }
  return static_cast<int32_t>(root);
}

// The widest centred line a round panel shows when the line's top edge is at
// `lineTop`. The panel is measured where lowercase letters begin, about a
// third of the line height below that edge: "Make a U-turn." in the largest
// font is as wide as that and is drawn whole, while a wider first line loses
// the corners of its end letters. A capital that ends a line of exactly this
// width loses a sliver of its top corner.
constexpr int32_t roundLineWidth(int32_t diameter, int32_t lineTop,
                                 int32_t lineHeight) {
  const int32_t top = chordWidth(diameter, lineTop + lineHeight / 3);
  const int32_t bottom = chordWidth(diameter, lineTop + lineHeight);
  const int32_t chord = top < bottom ? top : bottom;
  return chord > 2 * kRoundMargin ? chord - 2 * kRoundMargin : 0;
}

// True when a wrapped line ends inside a word: the letters on both sides of
// the line end are neither a break character nor a line end. The label wraps
// after a space or another of `breakChars`, and splits a word only when it is
// wider than the line on its own ("Kurfuerstenda / mm").
constexpr bool splitsWord(char last, char next, const char *breakChars) {
  if (next == '\0') {
    return false;
  }
  for (const char character : {last, next}) {
    if (character == '\n' || character == '\r') {
      return false;
    }
    for (const char *breakChar = breakChars; *breakChar != '\0';
         ++breakChar) {
      if (character == *breakChar) {
        return false;
      }
    }
  }
  return true;
}

// One way to draw the text: a font at a wrap width.
struct Candidate {
  int32_t height = 0;        // of the wrapped text
  bool insideScreen = false; // every line lies inside the panel
  bool wholeWords = true;    // no line ends inside a word
  std::size_t visibleBytes = 0; // end of the last fully visible UTF-8 line
};

// `candidates` are in order of preference, largest font first. The first
// that ends above the distance, inside the panel and with whole words is
// used; else the first that splits a word; else the last, and the label is
// cut to clippedHeight().
template <std::size_t N>
constexpr std::size_t
candidateIndex(const std::array<Candidate, N> &candidates, int32_t available) {
  for (const bool needWholeWords : {true, false}) {
    for (std::size_t index = 0; index < N; ++index) {
      const Candidate &candidate = candidates[index];
      if (candidate.insideScreen && candidate.height <= available &&
          (candidate.wholeWords || !needWholeWords)) {
        return index;
      }
    }
  }
  return N - 1;
}

// Whole lines only, so no line is cut through.
constexpr int32_t clippedHeight(int32_t available, int32_t lineHeight) {
  if (lineHeight <= 0 || available < lineHeight) {
    return available > 0 ? available : 0;
  }
  return (available / lineHeight) * lineHeight;
}

} // namespace navigation_instruction_layout
