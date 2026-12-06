#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <memory>
#include <vector>

namespace map_building_coverage {

struct Rect {
  int left = 0;
  int top = 0;
  int right = 0;
  int bottom = 0;

  bool empty() const { return left >= right || top >= bottom; }

  Rect intersection(Rect other) const {
    return {std::max(left, other.left), std::max(top, other.top),
            std::min(right, other.right), std::min(bottom, other.bottom)};
  }
};

struct View {
  const uint8_t *bits = nullptr;
  Rect bounds{};
  size_t stride = 0;

  bool contains(int x, int y) const {
    return bits && x >= bounds.left && x < bounds.right && y >= bounds.top &&
           y < bounds.bottom && (row(y)[x / 8 - bounds.left / 8] & (1U << (x % 8)));
  }

  const uint8_t *row(int y) const {
    return bits + static_cast<size_t>(y - bounds.top) * stride;
  }
};

template <typename Allocator = std::allocator<uint8_t>> class Mask {
public:
  // Keep byte boundaries in raster coordinates, even when a clipped rectangle
  // starts mid-byte. All masks then share the same bit alignment.
  explicit Mask(Rect bounds)
      : bounds_(bounds),
        stride_(bounds.empty() ? 0 : (size_t(bounds.right) + 7) / 8 - bounds.left / 8),
        bits_(bounds.empty() ? 0 : stride_ * size_t(bounds.bottom - bounds.top),
              uint8_t{0}) {}

  View view() const { return {bits_.data(), bounds_, stride_}; }
  size_t byteSize() const { return bits_.size(); }

  void clearPixel(int x, int y) {
    if (x >= bounds_.left && x < bounds_.right && y >= bounds_.top &&
        y < bounds_.bottom) {
      row(y)[x / 8 - bounds_.left / 8] &= ~(1U << (x % 8));
    }
  }

  void paintSpan(int y, int left, int right, bool covered) {
    if (y < bounds_.top || y >= bounds_.bottom)
      return;
    left = std::max(left, bounds_.left);
    right = std::min(right, bounds_.right);
    if (left >= right)
      return;
    const int first = left / 8 - bounds_.left / 8;
    const int last = (right - 1) / 8 - bounds_.left / 8;
    auto *destination = row(y);
    const auto write = [covered](uint8_t &byte, uint8_t mask) {
      byte = covered ? byte | mask : byte & ~mask;
    };
    if (first == last) {
      write(destination[first], leftBits(left) & rightBits(right));
      return;
    }
    write(destination[first], leftBits(left));
    std::memset(destination + first + 1, covered ? 0xff : 0, last - first - 1);
    write(destination[last], rightBits(right));
  }

  void copySpanFrom(View source, int y, int left, int right) {
    if (source.bits == nullptr || y < source.bounds.top || y >= source.bounds.bottom ||
        y < bounds_.top || y >= bounds_.bottom)
      return;
    left = std::max(left, std::max(bounds_.left, source.bounds.left));
    right = std::min(right, std::min(bounds_.right, source.bounds.right));
    if (left >= right)
      return;
    const int first = left / 8;
    const int last = (right - 1) / 8 - first;
    auto *destination = row(y) + (first - bounds_.left / 8);
    const auto *origin = source.row(y) + (first - source.bounds.left / 8);
    const auto copyBits = [&](int offset, uint8_t mask) {
      destination[offset] = (destination[offset] & ~mask) | (origin[offset] & mask);
    };
    if (last == 0) {
      copyBits(0, leftBits(left) & rightBits(right));
      return;
    }
    copyBits(0, leftBits(left));
    std::memmove(destination + 1, origin + 1, last - 1);
    copyBits(last, rightBits(right));
  }

private:
  static uint8_t leftBits(int x) { return static_cast<uint8_t>(0xffU << (x % 8)); }
  static uint8_t rightBits(int right) {
    return static_cast<uint8_t>(0xffU >> (7 - (right - 1) % 8));
  }

  uint8_t *row(int y) {
    return bits_.data() + static_cast<size_t>(y - bounds_.top) * stride_;
  }

  Rect bounds_;
  size_t stride_;
  std::vector<uint8_t, Allocator> bits_;
};

struct RouteOcclusion {
  View mask{};
  int cropOffset = 0;
  int viewportShiftX = 0;
  int viewportShiftY = 0;

  uint8_t opacityAt(int x, int y, uint8_t coverage) const {
    if (mask.contains(x + cropOffset - viewportShiftX,
                      y + cropOffset - viewportShiftY))
      return static_cast<uint8_t>((coverage + 2U) / 5U);
    return coverage;
  }
};

} // namespace map_building_coverage
