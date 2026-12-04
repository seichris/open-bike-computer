#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

#include "mapLabelRasterizer.hpp"
#include "mapBuildingCoverage.hpp"
#include "mapSurface.hpp"

namespace map_design_replay {

constexpr uint16_t rgb565(uint32_t rgb) {
  return ((rgb >> 8) & 0xf800) | ((rgb >> 5) & 0x07e0) | ((rgb >> 3) & 0x001f);
}

// Visit only the capsule's row spans. Keep the opaque interior and feather
// the one-pixel perimeter without allocating an oversampled framebuffer.
template <typename DrawPixel>
void stroke(int width, int height, float x0, float y0, float x1, float y1,
            float diameter, DrawPixel drawPixel) {
  const float radius = diameter * 0.5f;
  const float outer = radius + 0.5f;
  const float inner = std::max(0.f, radius - 0.5f);
  if (y0 > y1) {
    std::swap(x0, x1);
    std::swap(y0, y1);
  }
  const float dx = x1 - x0;
  const float dy = y1 - y0;
  const float lengthSquared = dx * dx + dy * dy;
  const float reciprocal = lengthSquared > 0.f ? 1.f / lengthSquared : 0.f;
  const int top = std::max(0, static_cast<int>(std::ceil(y0 - outer)));
  const int bottom = std::min(height - 1, static_cast<int>(std::floor(y1 + outer)));
  for (int y = top; y <= bottom; ++y) {
    const float a = dy > 0.f ? std::max(0.f, (y - outer - y0) / dy) : 0.f;
    const float b = dy > 0.f ? std::min(1.f, (y + outer - y0) / dy) : 1.f;
    const float start = x0 + a * dx;
    const float end = x0 + b * dx;
    const int left = std::max(0, static_cast<int>(std::ceil(std::min(start, end) - outer)));
    const int right = std::min(width - 1, static_cast<int>(std::floor(std::max(start, end) + outer)));
    for (int x = left; x <= right; ++x) {
      const float nearest = std::clamp(((x - x0) * dx + (y - y0) * dy) * reciprocal, 0.f, 1.f);
      const float ex = x - (x0 + nearest * dx);
      const float ey = y - (y0 + nearest * dy);
      const float distanceSquared = ex * ex + ey * ey;
      if (distanceSquared >= outer * outer)
        continue;
      const auto alpha = distanceSquared <= inner * inner ? uint8_t{15} :
          static_cast<uint8_t>(std::lround((outer - std::sqrt(distanceSquared)) * 15.f));
      if (alpha)
        drawPixel(x, y, alpha);
    }
  }
}

template <typename OnOpaquePixel>
void smoothLine(map_surface::Rgb565Surface surface, float x0, float y0,
                float x1, float y1, float width, uint16_t color,
                OnOpaquePixel onOpaquePixel) {
  stroke(surface.width, surface.height, x0, y0, x1, y1, width, [&](int x, int y, uint8_t alpha) {
    auto &pixel = surface.pixels[y * surface.stridePixels + x];
    pixel = map_label_rasterizer::blendRgb565(pixel, color, alpha);
    if (alpha == 15)
      onOpaquePixel(x, y);
  });
}

inline void smoothLine(map_surface::Rgb565Surface surface, float x0, float y0,
                       float x1, float y1, float width, uint16_t color) {
  smoothLine(surface, x0, y0, x1, y1, width, color, [](int, int) {});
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
