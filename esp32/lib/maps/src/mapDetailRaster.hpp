#pragma once

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <type_traits>

#include "mapLabelRasterizer.hpp"
#include "mapBuildingCoverage.hpp"
#include "mapSurface.hpp"

namespace map_detail_raster {

inline uint8_t strokeAlpha(float distanceSquared, float outer,
                           float innerSquared, float outerSquared) {
  if (distanceSquared >= outerSquared)
    return 0;
  if (distanceSquared <= innerSquared)
    return 15;
  return static_cast<uint8_t>(
      std::lround((outer - std::sqrt(distanceSquared)) * 15.f));
}

// Visit only the capsule's row spans. Keep the opaque interior and feather
// the one-pixel perimeter without allocating an oversampled framebuffer.
template <bool tightenRoadBounds = false, typename DrawPixel, typename FillOpaqueSpan = std::nullptr_t,
          typename EdgeAlpha = std::nullptr_t, typename VisitRow = std::nullptr_t>
void stroke(int width, int height, float x0, float y0, float x1, float y1,
            float diameter, DrawPixel drawPixel,
            FillOpaqueSpan fillOpaqueSpan = nullptr,
            EdgeAlpha edgeAlpha = nullptr, VisitRow visitRow = nullptr) {
  constexpr bool spansEnabled =
      !std::is_same_v<FillOpaqueSpan, std::nullptr_t>;
  const float radius = diameter * 0.5f;
  const float outer = radius + 0.5f;
  const float inner = std::max(0.f, radius - 0.5f);
  if (y0 > y1) {
    std::swap(x0, x1);
    std::swap(y0, y1);
  }
  int top = std::max(0, static_cast<int>(std::ceil(y0 - outer)));
  int bottom = std::min(height - 1, static_cast<int>(std::floor(y1 + outer)));
  if (top > bottom)
    return;
  const float dx = x1 - x0;
  const float dy = y1 - y0;
  const float minimumX = std::min(x0, x1);
  const float maximumX = std::max(x0, x1);
  // Within this coordinate range, a subpixel guard comfortably exceeds
  // float rounding in the clipping and interior tests. Larger coordinates
  // retain the original row and pixel walk.
  const bool bounded = spansEnabled && std::abs(x0) <= 8192.f &&
      std::abs(x1) <= 8192.f && std::abs(y0) <= 8192.f && std::abs(y1) <= 8192.f &&
      (dy == 0.f || dy >= 0.0001f);
  if (bounded) {
    // Clip the range of rows only. Keep the original centerline and caps for
    // the coverage calculation, including where a stroke enters the raster.
    const float padding = outer + 1.f;
    const float left = -padding;
    const float right = float(width - 1) + padding;
    if (maximumX < left || minimumX > right)
      return;
    if (dx != 0.f && (minimumX < left || maximumX > right)) {
      const float a = (left - x0) / dx;
      const float b = (right - x0) / dx;
      const float enterY = y0 + std::max(0.f, std::min(a, b)) * dy;
      const float leaveY = y0 + std::min(1.f, std::max(a, b)) * dy;
      top = std::max(top, static_cast<int>(std::ceil(enterY - padding)));
      bottom = std::min(bottom, static_cast<int>(std::floor(leaveY + padding)));
    }
  }
  if (top > bottom)
    return;
  const float lengthSquared = dx * dx + dy * dy;
  const float reciprocal = lengthSquared > 0.f ? 1.f / lengthSquared : 0.f;
  const float reciprocalDy = bounded && dy > 0.f ? 1.f / dy : 0.f;
  const bool useOpaqueSpans = bounded &&
      (lengthSquared >= 0.00000001f || (dx == 0.f && dy == 0.f));
  const float outerSquared = outer * outer;
  const float innerSquared = inner * inner;
  float stripSlope = 0.f;
  float stripHalfWidth = 0.f;
  if constexpr (tightenRoadBounds) {
    // A capsule is contained within a strip about its infinite centerline.
    // Limit the slope and coordinate ranges so the padding comfortably
    // exceeds float rounding in both the strip and capsule calculations.
    const float horizontal = std::abs(dx);
    if (bounded && dy > 0.f && horizontal >= dy * 0.25f && horizontal <= dy * 4.f) {
      const float slope = dx * reciprocalDy;
      const float halfWidth = (outer + 0.125f) * std::sqrt(lengthSquared) * reciprocalDy;
      if (outer * (1.f + std::abs(slope)) - halfWidth >= 1.f) {
        stripSlope = slope;
        stripHalfWidth = halfWidth;
      }
    }
  }
  for (int y = top; y <= bottom; ++y) {
    const float a = dy > 0.f ? std::max(0.f, (y - outer - y0) / dy) : 0.f;
    const float b = dy > 0.f ? std::min(1.f, (y + outer - y0) / dy) : 1.f;
    const float start = x0 + a * dx;
    const float end = x0 + b * dx;
    float leftBound = std::min(start, end) - outer;
    float rightBound = std::max(start, end) + outer;
    if constexpr (tightenRoadBounds) {
      if (stripHalfWidth > 0.f) {
        const float centerX = x0 + (y - y0) * stripSlope;
        leftBound = std::max(leftBound, centerX - stripHalfWidth);
        rightBound = std::min(rightBound, centerX + stripHalfWidth);
      }
    }
    const int left = std::max(0, static_cast<int>(std::ceil(leftBound)));
    const int right = std::min(width - 1, static_cast<int>(std::floor(rightBound)));
    if constexpr (!std::is_same_v<VisitRow, std::nullptr_t>) {
      if (left <= right)
        visitRow(y, left, right);
    }
    const auto drawRange = [&](int first, int last) {
      for (int x = first; x <= last; ++x) {
        const float nearest = std::clamp(((x - x0) * dx + (y - y0) * dy) * reciprocal, 0.f, 1.f);
        const float ex = x - (x0 + nearest * dx);
        const float ey = y - (y0 + nearest * dy);
        const float distanceSquared = ex * ex + ey * ey;
        if (distanceSquared >= outerSquared)
          continue;
        uint8_t alpha;
        if constexpr (std::is_same_v<EdgeAlpha, std::nullptr_t>) {
          alpha = strokeAlpha(distanceSquared, outer, innerSquared, outerSquared);
        } else {
          alpha = distanceSquared <= innerSquared ? 15 : edgeAlpha(distanceSquared);
        }
        if (alpha)
          drawPixel(x, y, alpha);
      }
    };
    if constexpr (spansEnabled) {
      if (useOpaqueSpans && right - left >= 5 && inner >= 1.5f) {
        const float offsetY = y - y0;
        const float radiusAtRow = inner - 0.25f - std::max({0.f, -offsetY, y - y1});
        // These spans lie strictly inside the capsule. The horizontal
        // distance to a same-row centerline point, or the L1 distance to a
        // cap, bounds the Euclidean distance used by the feathering kernel.
        if (radiusAtRow > 0.f) {
          const float centerX = dy > 0.f
              ? x0 + std::clamp(offsetY * reciprocalDy, 0.f, 1.f) * dx : minimumX;
          const float lastCenterX = dy > 0.f ? centerX : maximumX;
          const int first = std::max(left, static_cast<int>(std::ceil(centerX - radiusAtRow)));
          const int last = std::min(right, static_cast<int>(std::floor(lastCenterX + radiusAtRow)));
          if (last - first >= 3) {
            drawRange(left, first - 1);
            fillOpaqueSpan(y, first, last + 1);
            drawRange(last + 1, right);
            continue;
          }
        }
      }
    }
    drawRange(left, right);
  }
}

template <typename OnOpaquePixel>
void smoothLine(map_surface::Rgb565Surface surface, float x0, float y0,
                float x1, float y1, float width, uint16_t color,
                OnOpaquePixel onOpaquePixel) {
  stroke(surface.width, surface.height, x0, y0, x1, y1, width, [&](int x, int y, uint8_t alpha) {
    auto &pixel = surface.pixels[y * surface.stridePixels + x];
    if (alpha == 15) {
      pixel = color;
      onOpaquePixel(x, y);
    } else {
      pixel = map_label_rasterizer::blendRgb565(pixel, color, alpha);
    }
  });
}

inline void smoothLine(map_surface::Rgb565Surface surface, float x0, float y0,
                       float x1, float y1, float width, uint16_t color) {
  stroke(surface.width, surface.height, x0, y0, x1, y1, width,
         [&](int x, int y, uint8_t alpha) {
           auto &pixel = surface.pixels[y * surface.stridePixels + x];
           pixel = alpha == 15 ? color
                               : map_label_rasterizer::blendRgb565(pixel, color, alpha);
         },
         [&](int y, int left, int right) {
           std::fill_n(surface.pixels + y * surface.stridePixels + left,
                       right - left, color);
         });
}

inline void smoothRoute(map_surface::Rgb565A8Surface surface, float x0, float y0,
                        float x1, float y1, float width, uint16_t color,
                        map_building_coverage::RouteOcclusion occlusion = {}) {
  stroke(surface.width, surface.height, x0, y0, x1, y1, width, [&](int x, int y, uint8_t alpha) {
    auto &coverage = surface.alpha[y * surface.alphaStrideBytes + x];
    const auto opacity = occlusion.opacityAt(x, y, alpha * 17);
    // Use coverage union for guidance segments, keeping joins the same blue.
    auto &pixel = surface.pixels[y * surface.colorStridePixels + x];
    if (coverage && pixel != color) {
      map_label_rasterizer::blendRgb565A8(pixel, coverage, color,
                                         (opacity + 8U) / 17U);
    } else if (opacity > coverage) {
      pixel = color;
      coverage = opacity;
    }
  });
}

// Exclusive byte bounds in the packed ink plane. Empty rows visit no bytes.
// A single interval also covers gaps between disjoint strokes on the same row.
struct RouteInkRow {
  uint16_t begin = UINT16_MAX;
  uint16_t end = 0;
};

// Accumulate the union of the smooth strokes before blending against the
// map. Overlapping segments must not make a covered pixel brighter.
inline void accumulateRouteInk(uint8_t *ink, int width, int height, float x0,
                               float y0, float x1, float y1, float lineWidth,
                               RouteInkRow *rows) {
  const size_t stride = (static_cast<size_t>(width) + 1) / 2;
  stroke(width, height, x0, y0, x1, y1, lineWidth,
         [&](int x, int y, uint8_t opacity) {
           auto &pair = ink[static_cast<size_t>(y) * stride + x / 2];
           const unsigned shift = (x % 2) * 4;
           const unsigned value = (pair >> shift) & 0xf;
           if (opacity > value)
             pair = static_cast<uint8_t>((pair & ~(0xfU << shift)) |
                                         (opacity << shift));
         }, nullptr, nullptr, [&](int y, int left, int right) {
           auto &row = rows[y];
           row.begin = std::min(row.begin, static_cast<uint16_t>(left / 2));
           row.end = std::max(row.end, static_cast<uint16_t>(right / 2 + 1));
         });
}

template <typename SavePixel>
void compositeRouteInk(map_surface::Rgb565Surface surface, const uint8_t *ink,
                       uint16_t color, map_building_coverage::RouteOcclusion occlusion,
                       const RouteInkRow *rows, SavePixel savePixel) {
  const size_t stride = (static_cast<size_t>(surface.width) + 1) / 2;
  for (int y = 0; y < surface.height; ++y) {
    for (size_t column = rows[y].begin; column < rows[y].end; ++column) {
      const uint8_t pair = ink[static_cast<size_t>(y) * stride + column];
      if (pair == 0)
        continue;
      for (int i = 0; i < 2; ++i) {
        const uint8_t alpha = (pair >> (i * 4)) & 0xf;
        if (alpha == 0)
          continue;
        const int x = static_cast<int>(column * 2) + i;
        const auto opacity = occlusion.opacityAt(x, y, alpha * 17);
        const size_t index = static_cast<size_t>(y) * surface.stridePixels + x;
        const uint16_t base = surface.pixels[index];
        savePixel(index, base);
        surface.pixels[index] =
            map_label_rasterizer::blendRgb565(base, color, (opacity + 8U) / 17U);
      }
    }
  }
}

template <typename Points>
unsigned drawWindows(map_surface::Rgb565Surface surface, const Points &quad,
                     uint16_t wallColor) {
  if (quad.size() != 4)
    return 0;
  const auto &a=quad[0], &b=quad[1], &c=quad[2], &d=quad[3];
  const int width = std::abs(b.x - a.x);
  const int height = ((a.y - d.y) + (b.y - c.y)) / 2;
  if (width < 13 || height < 8)
    return 0;
  const int columns = std::clamp(width / 8, 2, 7);
  const int rows = std::clamp(height / 11, 1, 7);
  const int markWidth = std::clamp(width / (columns * 2), 2, 3);
  const int markHeight = std::clamp(height / (rows * 2), 2, 4);
  const uint16_t color = map_label_rasterizer::blendRgb565(wallColor, 0, 3);
  const auto drawMark = [&](int centerX, int centerY, int w, int h) {
    const int left = centerX - (w - 1) / 2;
    const int top = centerY - (h - 1) / 2;
    if (left < 0 || top < 0 || left + w > surface.width || top + h > surface.height)
      return false;
    // Projected walls have vertical sides. Check both ends of the mark
    // against the sloped wall edges before checking the painted pixels.
    const auto insideWallAtX = [&](int x) {
      const int64_t fromA = b.x > a.x ? int64_t(x) - a.x : int64_t(a.x) - x;
      const int64_t fromB = width - fromA;
      return fromA >= 0 && fromB >= 0 &&
             int64_t(top) * width >= fromB * d.y + fromA * c.y &&
             int64_t(top + h - 1) * width <= fromB * a.y + fromA * b.y;
    };
    if (!insideWallAtX(left) || !insideWallAtX(left + w - 1))
      return false;
    for (int y = top; y < top + h; ++y) {
      const auto *pixels = surface.row(y) + left;
      if (std::any_of(pixels, pixels + w, [wallColor](uint16_t pixel) {
            return pixel != wallColor;
          }))
        return false;
    }
    for (int y = top; y < top + h; ++y)
      std::fill_n(surface.row(y) + left, w, color);
    return true;
  };
  unsigned marks = 0;
  for (int row = 0; row < rows; ++row) {
    const float v = (row + 0.5f) / rows;
    for (int column = 0; column < columns; ++column) {
      const float u = (column + 0.5f) / columns;
      const int x = std::lround((a.x + (b.x-a.x)*u)*(1-v) + (d.x + (c.x-d.x)*u)*v);
      const int y = std::lround((a.y + (b.y-a.y)*u)*(1-v) + (d.y + (c.y-d.y)*u)*v);
      if (drawMark(x, y, markWidth + 2, markHeight + 2) ||
          drawMark(x, y, markWidth, markHeight) ||
          ((markWidth > 2 || markHeight > 2) && drawMark(x, y, 2, 2)))
        ++marks;
    }
  }
  return marks;
}

} // namespace map_detail_raster
