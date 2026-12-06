#pragma once

#include <algorithm>
#include <cstdint>
#include <cstring>

namespace panel_arrow_window {

// Coordinates are half-open and expressed in the unrotated LVGL image.
struct Rect {
  int left = 0, top = 0, right = 0, bottom = 0;
  int width() const { return right - left; }
  int height() const { return bottom - top; }
};

inline Rect unite(Rect a, Rect b) {
  return {std::min(a.left, b.left), std::min(a.top, b.top),
          std::max(a.right, b.right), std::max(a.bottom, b.bottom)};
}

enum class Result { Full, Unchanged, Window };

inline Result find(const uint16_t *current, const uint16_t *previous,
                   int width, int height, Rect allowed, Rect &changed) {
  allowed.left = std::clamp(allowed.left, 0, width);
  allowed.right = std::clamp(allowed.right, 0, width);
  allowed.top = std::clamp(allowed.top, 0, height);
  allowed.bottom = std::clamp(allowed.bottom, 0, height);
  if (allowed.width() <= 0 || allowed.height() <= 0)
    return Result::Full;

  const auto equal = [=](int offset, int count) {
    return std::memcmp(current + offset, previous + offset,
                       size_t(count) * sizeof(uint16_t)) == 0;
  };
  if (!equal(0, allowed.top * width) ||
      !equal(allowed.bottom * width, (height - allowed.bottom) * width))
    return Result::Full;
  changed = {width, height, 0, 0};
  for (int y = allowed.top; y < allowed.bottom; ++y) {
    const int row = y * width;
    if (!equal(row, allowed.left) ||
        !equal(row + allowed.right, width - allowed.right))
      return Result::Full;
    if (equal(row + allowed.left, allowed.width()))
      continue;
    int first = allowed.left, last = allowed.right - 1;
    while (current[row + first] == previous[row + first])
      ++first;
    while (current[row + last] == previous[row + last])
      --last;
    changed.left = std::min(changed.left, first);
    changed.right = std::max(changed.right, last + 1);
    changed.top = std::min(changed.top, y);
    changed.bottom = y + 1;
  }
  if (changed.width() <= 0)
    return Result::Unchanged;
  // Even origins and extents preserve paired pixels under the 90° rotation.
  changed.left &= ~1;
  changed.top &= ~1;
  changed.right = std::min(width, (changed.right + 1) & ~1);
  changed.bottom = std::min(height, (changed.bottom + 1) & ~1);
  return Result::Window;
}

inline Rect clockwise(Rect logical, int screenHeight) {
  return {screenHeight - logical.bottom, logical.left,
          screenHeight - logical.top, logical.right};
}

inline void copyPatch(const uint16_t *source, int sourceStride,
                      uint16_t *destination, int destStride,
                      int columns, int rows) {
  for (int row = 0; row < rows; ++row)
    std::memcpy(destination + row * destStride, source + row * sourceStride,
                size_t(columns) * sizeof(uint16_t));
}

} // namespace panel_arrow_window
