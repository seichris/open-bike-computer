#pragma once

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <type_traits>

#include "mapLabelRasterizer.hpp"
#include "mapBuildingCoverage.hpp"
#include "mapSurface.hpp"

namespace map_design_replay {

constexpr uint16_t rgb565(uint32_t rgb) {
  return ((rgb >> 8) & 0xf800) | ((rgb >> 5) & 0x07e0) | ((rgb >> 3) & 0x001f);
}

struct OpaqueSpan {
  int first = 0;
  int last = -1;
};

inline OpaqueSpan opaqueSpan(int left, int right, float inner,
                             float y, float x0, float y0, float y1,
                             float dx, float reciprocalDy,
                             float minimumX, float maximumX) {
  const float offsetY = y - y0;
  const float radius = inner - 0.25f - std::max({0.f, -offsetY, y - y1});
  if (radius <= 0.f)
    return {};
  // This L1 distance bound leaves a subpixel guard for float rounding.
  const float firstX = reciprocalDy > 0.f
      ? x0 + std::clamp(offsetY * reciprocalDy, 0.f, 1.f) * dx : minimumX;
  const float lastX = reciprocalDy > 0.f ? firstX : maximumX;
  return {
      std::max(left, static_cast<int>(std::ceil(firstX - radius))),
      std::min(right, static_cast<int>(std::floor(lastX + radius)))};
}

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
template <typename DrawPixel, typename FillOpaqueSpan = std::nullptr_t,
          typename EdgeAlpha = std::nullptr_t>
void stroke(int width, int height, float x0, float y0, float x1, float y1,
            float diameter, DrawPixel drawPixel,
            FillOpaqueSpan fillOpaqueSpan = nullptr,
            int firstRow = 0, int lastRow = INT32_MAX,
            float coveredFillWidth = 0.f, EdgeAlpha edgeAlpha = nullptr) {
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
  top = std::max(top, firstRow);
  bottom = std::min(bottom, lastRow - 1);
  if (top > bottom)
    return;
  const float lengthSquared = dx * dx + dy * dy;
  const float reciprocal = lengthSquared > 0.f ? 1.f / lengthSquared : 0.f;
  const float reciprocalDy = bounded && dy > 0.f ? 1.f / dy : 0.f;
  const bool useOpaqueSpans = bounded &&
      (lengthSquared >= 0.00000001f || (dx == 0.f && dy == 0.f));
  const float outerSquared = outer * outer;
  const float innerSquared = inner * inner;
  for (int y = top; y <= bottom; ++y) {
    const float a = dy > 0.f ? std::max(0.f, (y - outer - y0) / dy) : 0.f;
    const float b = dy > 0.f ? std::min(1.f, (y + outer - y0) / dy) : 1.f;
    const float start = x0 + a * dx;
    const float end = x0 + b * dx;
    const int left = std::max(0, static_cast<int>(std::ceil(std::min(start, end) - outer)));
    const int right = std::min(width - 1, static_cast<int>(std::floor(std::max(start, end) + outer)));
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
        const auto span = opaqueSpan(left, right, inner, y, x0, y0, y1,
                                    dx, reciprocalDy, minimumX, maximumX);
        if (span.last - span.first >= 3) {
          drawRange(left, span.first - 1);
          // The corresponding opaque street fill is painted after every
          // casing. Inside it the casing cannot contribute to the result.
          const auto covered = coveredFillWidth >= 4.f
              ? opaqueSpan(span.first, span.last, coveredFillWidth * 0.5f - 0.5f,
                           y, x0, y0, y1, dx, reciprocalDy, minimumX, maximumX)
              : OpaqueSpan{};
          if (covered.first <= covered.last) {
            fillOpaqueSpan(y, span.first, covered.first);
            fillOpaqueSpan(y, covered.last + 1, span.last + 1);
          } else {
            fillOpaqueSpan(y, span.first, span.last + 1);
          }
          drawRange(span.last + 1, right);
          continue;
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
    // Check the entire mark before writing so windows stay on the facade.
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
      if (drawMark(x, y, markWidth, markHeight) ||
          ((markWidth > 2 || markHeight > 2) && drawMark(x, y, 2, 2)))
        ++marks;
    }
  }
  return marks;
}

} // namespace map_design_replay
