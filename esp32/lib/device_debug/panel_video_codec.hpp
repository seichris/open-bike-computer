#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace panel_video {

inline constexpr size_t kMaximumRun = 16384;

constexpr size_t literalWordCount(size_t pixels) {
  return pixels + (pixels + kMaximumRun - 1) / kMaximumRun;
}

// An incompressible frame can always be sent as BCV3 literal runs. It then
// becomes a new reference for subsequent deltas.
inline size_t encodeLiteral(const uint16_t *pixels, size_t count,
                            uint16_t *output, size_t capacity) {
  if (capacity < literalWordCount(count))
    return 0;
  size_t written = 0;
  for (size_t offset = 0; offset < count;) {
    const size_t run = std::min(kMaximumRun, count - offset);
    output[written++] = static_cast<uint16_t>(0x8000 | (run - 1));
    std::memcpy(output + written, pixels + offset, run * sizeof(uint16_t));
    written += run;
    offset += run;
  }
  return written;
}

// A word describes a run of 1-16384 pixels: unchanged (00), one repeated
// RGB565 word (01), or that many literal RGB565 words (10).
inline size_t encode(const uint16_t *pixels, const uint16_t *previous,
                     size_t count, uint16_t *output, size_t capacity) {
  size_t written = 0;
  const auto same = [&](size_t index) {
    return previous && pixels[index] == previous[index];
  };
  const auto beginsRepeat = [&](size_t index, size_t limit) {
    return limit - index >= 3 && pixels[index] == pixels[index + 1] &&
           pixels[index] == pixels[index + 2];
  };
  for (size_t index = 0; index < count;) {
    const size_t limit = std::min(index + kMaximumRun, count);
    size_t next = index + 1;
    if (same(index)) {
      while (next < limit && same(next))
        ++next;
      if (written == capacity)
        return 0;
      output[written++] = static_cast<uint16_t>(next - index - 1);
    } else if (beginsRepeat(index, limit)) {
      while (next < limit && pixels[next] == pixels[index])
        ++next;
      if (capacity - written < 2)
        return 0;
      output[written++] = static_cast<uint16_t>(0x4000 | (next - index - 1));
      output[written++] = pixels[index];
    } else {
      while (next < limit && !same(next) && !beginsRepeat(next, limit))
        ++next;
      const size_t length = next - index;
      if (capacity - written < length + 1)
        return 0;
      output[written++] = static_cast<uint16_t>(0x8000 | (length - 1));
      std::memcpy(output + written, pixels + index, length * sizeof(uint16_t));
      written += length;
    }
    index = next;
  }
  return written;
}

} // namespace panel_video
