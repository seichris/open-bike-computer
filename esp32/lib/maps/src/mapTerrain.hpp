#pragma once
#include "mapSurface.hpp"
#include "map_projection.hpp"
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>

namespace map_terrain {
constexpr size_t SIDE = 33, STEP = 128, BYTES = 16 + SIDE * SIDE * 4;
constexpr size_t SHADE_STEP = 32, SHADE_SIDE = 4096 / SHADE_STEP + 1,
                 SHADE_BYTES = 16 + SHADE_SIDE * SHADE_SIDE;
constexpr int16_t NO_DATA = -32768;
constexpr uint32_t HILLSHADE = 1u << 14, TINT = 1u << 15, SLOPE = 1u << 16,
                   HEIGHT = 1u << 17;
constexpr uint32_t MASK = HILLSHADE | TINT | SLOPE | HEIGHT;
struct Node {
  int16_t height;
  uint8_t shade, slope;
};
static_assert(sizeof(Node) == 4, "terrain node wire size");
// Constant-space streaming validation, including semantic and CRC checks.
class StreamValidator {
  size_t count_ = 0;
  uint32_t crc_ = 0xffffffffu, expected_ = 0;
  std::array<uint8_t, 16> header_{};
  std::array<uint8_t, 4> node_{};
  bool bad_ = false;
  bool fineShade_;

public:
  explicit StreamValidator(bool fineShade = false) : fineShade_(fineShade) {}
  size_t bytes() const { return fineShade_ ? SHADE_BYTES : BYTES; }

  bool feed(const uint8_t *data, size_t length) {
    if (bad_ || (!data && length) || length > bytes() - count_)
      return !(bad_ = true);
    for (size_t i = 0; i < length; ++i, ++count_) {
      const uint8_t v = data[i];
      if (count_ < 16) {
        header_[count_] = v;
        if (count_ == 15) {
          if (memcmp(header_.data(), fineShade_ ? "FMH1" : "FME1", 4))
            return !(bad_ = true);
          const auto u32 = [&](size_t p) {
            return uint32_t(header_[p]) | uint32_t(header_[p + 1]) << 8 |
                   uint32_t(header_[p + 2]) << 16 |
                   uint32_t(header_[p + 3]) << 24;
          };
          const int32_t x = int32_t(u32(4)), y = int32_t(u32(8));
          if (x < -4892 || x > 4891 || y < -4892 || y > 4891)
            return !(bad_ = true);
          expected_ = u32(12);
        }
      } else {
        crc_ ^= v;
        for (int bit = 0; bit < 8; ++bit)
          crc_ = (crc_ >> 1) ^ (0xedb88320u & (0u - (crc_ & 1u)));
        if (!fineShade_)
          node_[(count_ - 16) % 4] = v;
        if (!fineShade_ && (count_ - 16) % 4 == 3) {
          const int16_t h =
              int16_t(uint16_t(node_[0]) | uint16_t(node_[1]) << 8);
          if (h == NO_DATA ? node_[2] || node_[3]
                           : (h < -12000 || h > 10000 || node_[3] > 90))
            return !(bad_ = true);
        }
      }
    }
    return true;
  }
  bool finish() {
    return !bad_ && count_ == bytes() && (crc_ ^ 0xffffffffu) == expected_;
  }
  bool failed() const { return bad_; }
};

struct Grid {
  static constexpr size_t wireBytes = BYTES;
  int32_t bx = 0, by = 0;
  std::array<Node, SIDE * SIDE> nodes{};
  bool decode(const uint8_t *data, size_t size) {
    StreamValidator check;
    if (!check.feed(data, size) || !check.finish())
      return false;
    auto s32 = [&](int p) {
      return int32_t(uint32_t(data[p]) | uint32_t(data[p + 1]) << 8 |
                     uint32_t(data[p + 2]) << 16 | uint32_t(data[p + 3]) << 24);
    };
    bx = s32(4);
    by = s32(8);
    for (size_t i = 0; i < nodes.size(); ++i) {
      const auto p = data + 16 + i * 4;
      nodes[i] = {int16_t(uint16_t(p[0]) | uint16_t(p[1]) << 8), p[2], p[3]};
    }
    return true;
  }
  bool sample(double worldX, double worldY, Node &out) const {
    const double x = (worldX - double(bx) * 4096) / STEP,
                 y = (worldY - double(by) * 4096) / STEP;
    if (!(x >= 0 && x <= 32 && y >= 0 && y <= 32))
      return false;
    const int ix = std::min(31, int(x)), iy = std::min(31, int(y));
    const float fx = float(x - ix), fy = float(y - iy);
    const Node ns[] = {nodes[iy * SIDE + ix], nodes[iy * SIDE + ix + 1],
                       nodes[(iy + 1) * SIDE + ix],
                       nodes[(iy + 1) * SIDE + ix + 1]};
    const float ws[] = {(1 - fx) * (1 - fy), fx * (1 - fy), (1 - fx) * fy,
                        fx * fy};
    float height = 0, shade = 0, slope = 0;
    for (int i = 0; i < 4; ++i) {
      if (ws[i] > 0 && ns[i].height == NO_DATA)
        return false;
      height += ws[i] * ns[i].height;
      shade += ws[i] * ns[i].shade;
      slope += ws[i] * ns[i].slope;
    }
    out = {int16_t(std::lround(height)), uint8_t(std::lround(shade)),
           uint8_t(std::lround(slope))};
    return true;
  }

  // True when a cell the 3D Terrain mesh draws touches (worldX, worldY): the
  // mesh draws a cell only when all four of its corners have heights. A point
  // on a cell edge or corner may use any adjoining drawn cell. sample() alone
  // can succeed there from the one or two nodes it weights, although no face
  // is drawn around the point.
  bool drawnAt(double worldX, double worldY) const {
    const double x = (worldX - double(bx) * 4096) / STEP,
                 y = (worldY - double(by) * 4096) / STEP;
    if (!(x >= 0 && x <= 32 && y >= 0 && y <= 32))
      return false;
    // Cells (0..31) whose closed square contains the coordinate.
    const auto cells = [](double value, int (&out)[2]) {
      const int base = int(std::floor(value));
      int count = 0;
      if (base <= 31)
        out[count++] = base;
      if (value == double(base) && base >= 1)
        out[count++] = base - 1;
      return count;
    };
    int columns[2], rows[2];
    const int columnCount = cells(x, columns), rowCount = cells(y, rows);
    for (int r = 0; r < rowCount; ++r)
      for (int c = 0; c < columnCount; ++c) {
        const size_t southwest = size_t(rows[r]) * SIDE + size_t(columns[c]);
        if (nodes[southwest].height != NO_DATA &&
            nodes[southwest + 1].height != NO_DATA &&
            nodes[southwest + SIDE].height != NO_DATA &&
            nodes[southwest + SIDE + 1].height != NO_DATA)
          return true;
      }
    return false;
  }
};
// Optional fine relief plane in terrain profile 2. The FME1 height/slope
// grid stays independent so a flat style never increases the mesh size.
struct ShadeGrid {
  static constexpr size_t step = SHADE_STEP, side = SHADE_SIDE, wireBytes = SHADE_BYTES;
  static constexpr uint8_t missing = 255;
  int32_t bx = 0, by = 0;
  std::array<uint8_t, side * side> shades{};

  bool decode(const uint8_t *data, size_t size) {
    StreamValidator check(/*fineShade=*/true);
    if (!check.feed(data, size) || !check.finish())
      return false;
    const auto coordinate = [&](size_t p) {
      return int32_t(uint32_t(data[p]) | uint32_t(data[p + 1]) << 8 |
                     uint32_t(data[p + 2]) << 16 | uint32_t(data[p + 3]) << 24);
    };
    bx = coordinate(4);
    by = coordinate(8);
    std::memcpy(shades.data(), data + 16, shades.size());
    return true;
  }

  bool sample(double worldX, double worldY, uint8_t &shade) const {
    return sampleNodes((worldX - double(bx) * 4096) / step,
                       (worldY - double(by) * 4096) / step, shade);
  }

  template <typename Coordinate>
  bool sampleNodes(Coordinate x, Coordinate y, uint8_t &shade) const {
    if (!(x >= 0 && x <= side - 1 && y >= 0 && y <= side - 1))
      return false;
    const size_t ix = std::min(side - 2, size_t(x));
    const size_t iy = std::min(side - 2, size_t(y));
    const float fx = float(x - ix), fy = float(y - iy);
    const size_t p = iy * side + ix;
    const uint8_t values[] = {shades[p], shades[p + 1],
                              shades[p + side], shades[p + side + 1]};
    const float weights[] = {(1 - fx) * (1 - fy), fx * (1 - fy),
                             (1 - fx) * fy, fx * fy};
    float value = 0;
    for (size_t i = 0; i < 4; ++i) {
      if (weights[i] > 0 && values[i] == missing)
        return false;
      value += values[i] * weights[i];
    }
    shade = uint8_t(std::lround(value * (255.f / 254.f)));
    return true;
  }
};

// Reuse the screen's ground camera. Elevations are relative to the camera
// origin, so valleys below it must project down, and distant relief shrinks.
inline map_projection::ProjectedPoint projectHeight(
    map_projection::ProjectedPoint point, double relativeHeightPixels) {
  if (point.valid)
    point.y -= relativeHeightPixels * point.depthScale;
  return point;
}

// A superseded render must discard the whole block, including a fully read
// sidecar cancelled during decoding. The caller owns the bounded PSRAM buffer.
enum class LoadResult { Complete, Unavailable, Cancelled };
template <typename Raster, typename Read, typename Cancel>
LoadResult loadGrid(uint8_t *bytes, Raster &grid, Read read, Cancel cancelled) {
  size_t received = 0;
  while (received < Raster::wireBytes) {
    if (cancelled()) return LoadResult::Cancelled;
    const auto n = read(bytes + received, Raster::wireBytes - received);
    if (n <= 0 || size_t(n) > Raster::wireBytes - received)
      return cancelled() ? LoadResult::Cancelled : LoadResult::Unavailable;
    received += size_t(n);
  }
  if (cancelled()) return LoadResult::Cancelled;
  const bool valid = grid.decode(bytes, Raster::wireBytes);
  if (cancelled()) return LoadResult::Cancelled;
  return valid ? LoadResult::Complete : LoadResult::Unavailable;
}

constexpr int minTintHeight = -200, maxTintHeight = 3000;

constexpr uint16_t color(Node n, uint32_t mode, uint16_t base) {
  int r = (base >> 11) * 255 / 31, g = ((base >> 5) & 63) * 255 / 63,
      b = (base & 31) * 255 / 31;
  // Unfilled map areas use black. Multiplication cannot reveal relief there,
  // so the standalone hillshade experiment supplies a neutral ground color.
  if (base == 0 && (mode & HILLSHADE) && !(mode & (TINT | SLOPE | HEIGHT)))
    r = g = b = 192;
  if (mode & (TINT | SLOPE | HEIGHT)) {
    float t = mode & SLOPE ? std::min(1.f, n.slope / 45.f)
                           : std::clamp(float(n.height - minTintHeight) /
                                            (maxTintHeight - minTintHeight), 0.f, 1.f);
    int tr = int(105 + 130 * t), tg = int(180 - 55 * t), tb = int(110 - 25 * t);
    r = (r + tr * 2) / 3;
    g = (g + tg * 2) / 3;
    b = (b + tb * 2) / 3;
  }
  if (mode & (HILLSHADE | HEIGHT)) {
    const int shade = 192 + n.shade / 4;
    r = r * shade / 255;
    g = g * shade / 255;
    b = b * shade / 255;
  }
  return uint16_t((r * 31 / 255) << 11 | (g * 63 / 255) << 5 | b * 31 / 255);
}
} // namespace map_terrain
