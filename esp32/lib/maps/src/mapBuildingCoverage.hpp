#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <vector>

namespace map_building_coverage {

struct View {
  const uint8_t *bits = nullptr;
  int width = 0;
  int height = 0;
  size_t stride = 0;

  bool contains(int x, int y) const {
    return bits && x >= 0 && x < width && y >= 0 && y < height &&
           (bits[static_cast<size_t>(y) * stride + x / 8] & (1U << (x % 8)));
  }
};

template <typename Allocator = std::allocator<uint8_t>> class Mask {
public:
  Mask(int width, int height)
      : width_(width), height_(height), stride_((size_t(width) + 7) / 8),
        bits_(stride_ * size_t(height), uint8_t{0}) {}

  View view() const { return {bits_.data(), width_, height_, stride_}; }

  // The polygon rasterizer supplies a clipped, half-open span.
  void paintSpan(int y, int left, int right, bool covered) {
    if (left >= right)
      return;
    uint8_t *row = bits_.data() + static_cast<size_t>(y) * stride_;
    const int first = left / 8;
    const int last = (right - 1) / 8;
    const auto firstBits = static_cast<uint8_t>(0xffU << (left % 8));
    const auto lastBits = static_cast<uint8_t>(0xffU >> (7 - (right - 1) % 8));
    const auto write = [covered](uint8_t &byte, uint8_t mask) {
      byte = covered ? byte | mask : byte & ~mask;
    };
    if (first == last) {
      write(row[first], firstBits & lastBits);
      return;
    }
    write(row[first], firstBits);
    std::fill(row + first + 1, row + last, covered ? uint8_t{255} : uint8_t{0});
    write(row[last], lastBits);
  }

private:
  int width_;
  int height_;
  size_t stride_;
  std::vector<uint8_t, Allocator> bits_;
};

struct RouteOcclusion {
  View mask{};
  int cropOffset = 0;

  uint8_t opacityAt(int x, int y, uint8_t coverage) const {
    if (mask.contains(x + cropOffset, y + cropOffset))
      return static_cast<uint8_t>((coverage + 2U) / 5U);
    return coverage;
  }
};

} // namespace map_building_coverage
