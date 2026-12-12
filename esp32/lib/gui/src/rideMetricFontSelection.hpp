#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

namespace ride_metric_font_selection {

struct Candidate {
  int32_t width = 0;
  bool supportsText = false;
};

template <std::size_t N>
constexpr std::size_t firstFittingIndex(
    const std::array<Candidate, N> &candidates, int32_t availableWidth) {
  for (std::size_t index = 0; index < N; ++index) {
    if (candidates[index].supportsText &&
        candidates[index].width <= availableWidth) {
      return index;
    }
  }
  return N;
}

// The next UTF-8 code point of text from byte index, advancing index past it.
// Returns 0 at the end. A malformed sequence yields U+FFFD for its first byte
// so a font check fails rather than treating a lead byte as a Latin-1 glyph.
inline uint32_t nextCodePoint(const char *text, std::size_t &index) {
  const auto byte = [&](std::size_t at) {
    return static_cast<uint8_t>(text[at]);
  };
  const uint8_t lead = byte(index);
  if (lead == 0) return 0;
  if (lead < 0x80) {
    ++index;
    return lead;
  }
  std::size_t length = 0;
  uint32_t codePoint = 0;
  uint32_t minimum = 0;
  if ((lead & 0xE0) == 0xC0) {
    length = 2; codePoint = lead & 0x1F; minimum = 0x80;
  } else if ((lead & 0xF0) == 0xE0) {
    length = 3; codePoint = lead & 0x0F; minimum = 0x800;
  } else if ((lead & 0xF8) == 0xF0) {
    length = 4; codePoint = lead & 0x07; minimum = 0x10000;
  } else {
    ++index;
    return 0xFFFD;
  }
  for (std::size_t offset = 1; offset < length; ++offset) {
    const uint8_t next = byte(index + offset);
    if ((next & 0xC0) != 0x80) {  // also stops at the terminating NUL
      ++index;
      return 0xFFFD;
    }
    codePoint = (codePoint << 6) | (next & 0x3F);
  }
  index += length;
  if (codePoint < minimum || codePoint > 0x10FFFF ||
      (codePoint >= 0xD800 && codePoint <= 0xDFFF))
    return 0xFFFD;
  return codePoint;
}

// True when hasGlyph(codePoint) holds for every code point of text.
template <typename HasGlyph>
bool everyCodePoint(const char *text, HasGlyph hasGlyph) {
  std::size_t index = 0;
  for (uint32_t codePoint = nextCodePoint(text, index); codePoint != 0;
       codePoint = nextCodePoint(text, index)) {
    if (!hasGlyph(codePoint)) return false;
  }
  return true;
}

} // namespace ride_metric_font_selection
