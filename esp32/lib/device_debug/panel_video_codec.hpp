#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace panel_video {

// A word describes a run of 1-16384 pixels: unchanged (00), one repeated
// RGB565 word (01), or that many literal RGB565 words (10).
inline size_t encode(const uint16_t *pixels, const uint16_t *previous,
                     size_t count, uint16_t *output, size_t capacity) {
  constexpr size_t kMaximumRun = 16384;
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
