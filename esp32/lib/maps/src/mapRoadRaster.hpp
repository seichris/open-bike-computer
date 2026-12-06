#pragma once

#include <array>
#include <cstring>

#include "../../utils/src/line_rasterizer.hpp"
#include "mapDesignReplay.hpp"

namespace map_road_raster {

struct Stroke {
  float x0, y0, x1, y1;
  uint16_t color;
  uint8_t width;
  bool street;
};

struct CoverageThresholds {
  std::array<float, 16> minimumDistanceSquared{};

  CoverageThresholds() = default;

  explicit CoverageThresholds(float diameter) {
    const float outer = diameter * 0.5f + 0.5f;
    const float inner = diameter * 0.5f - 0.5f;
    const float outerSquared = outer * outer;
    const float innerSquared = inner * inner;
    // Nonnegative IEEE float bit patterns have the same order as the
    // represented distances. Find the first distance below each alpha
    // with the original float operations, preserving every rounding tie.
    uint32_t outerBits;
    std::memcpy(&outerBits, &outerSquared, sizeof(outerBits));
    for (unsigned alpha = 1; alpha < 16; ++alpha) {
      uint32_t first = 0;
      uint32_t last = outerBits;
      while (first < last) {
        const uint32_t mid = first + (last - first) / 2;
        float distanceSquared;
        std::memcpy(&distanceSquared, &mid, sizeof(mid));
        if (map_design_replay::strokeAlpha(distanceSquared, outer, innerSquared,
                                          outerSquared) < alpha)
          last = mid;
        else
          first = mid + 1;
      }
      std::memcpy(&minimumDistanceSquared[alpha], &first, sizeof(first));
    }
  }

  uint8_t alpha(float distanceSquared) const {
    unsigned result = 0;
    for (unsigned step = 8; step != 0; step >>= 1) {
      if (distanceSquared < minimumDistanceSquared[result + step])
        result += step;
    }
    return result;
  }
};

inline const CoverageThresholds &coverage(uint8_t width, bool casing) {
  const auto make = [](bool expanded) {
    std::array<CoverageThresholds, 24> result{};
    for (unsigned i = 0; i < result.size(); ++i)
      result[i] = CoverageThresholds(i + 1U + (expanded ? 2.6f : 0.f));
    return result;
  };
  static const auto fill = make(false);
  static const auto outline = make(true);
  return (casing ? outline : fill)[width - 1];
}

template <bool fasterEdge = false, bool skipCasingInterior = false>
void draw(map_surface::Rgb565Surface surface, const Stroke &stroke,
          uint16_t casingColor, bool casing,
          line_rasterizer::RasterRows rows = {}) {
  if (!stroke.street) {
    if (!casing) {
      line_rasterizer::drawFilledLine(
          surface.pixels, surface.width, surface.height, surface.stridePixels,
          static_cast<int16_t>(stroke.x0), static_cast<int16_t>(stroke.y0),
          static_cast<int16_t>(stroke.x1), static_cast<int16_t>(stroke.y1),
          stroke.color, stroke.width, rows);
    }
    return;
  }
  const uint16_t color = casing ? casingColor : stroke.color;
  const float width = stroke.width + (casing ? 2.6f : 0.f);
  const float coveredWidth = skipCasingInterior && casing ? stroke.width : 0.f;
  const auto pixel = [&](int x, int y, uint8_t alpha) {
    auto &destination = surface.pixels[(y - rows.first) * surface.stridePixels + x];
    destination = alpha == 15 ? color :
        map_label_rasterizer::blendRgb565(destination, color, alpha);
  };
  const auto span = [&](int y, int left, int right) {
    std::fill_n(surface.pixels + (y - rows.first) * surface.stridePixels + left,
                right - left, color);
  };
  if constexpr (fasterEdge) {
    const auto &thresholds = coverage(stroke.width, casing);
    const auto alpha = [&](float distanceSquared) { return thresholds.alpha(distanceSquared); };
    map_design_replay::stroke(surface.width, surface.height, stroke.x0, stroke.y0,
        stroke.x1, stroke.y1, width, pixel, span, rows.first, rows.end, coveredWidth, alpha);
  } else {
    map_design_replay::stroke(surface.width, surface.height, stroke.x0, stroke.y0,
        stroke.x1, stroke.y1, width, pixel, span, rows.first, rows.end, coveredWidth);
  }
}

template <bool fasterEdge = false, bool skipCasingInterior = false,
          typename Strokes, typename ShouldCancel>
bool drawPass(map_surface::Rgb565Surface surface, const Strokes &strokes,
              uint16_t casingColor, bool casing, ShouldCancel shouldCancel,
              line_rasterizer::RasterRows rows = {}) {
  for (size_t i = 0; i < strokes.size(); ++i) {
    if ((i & 0x0fU) == 0 && shouldCancel())
      return false;
    const auto &stroke = strokes[i];
    // Match the generous viewport cull used by the projection traversal.
    const float margin = stroke.width + 4.f;
    if (std::max(stroke.y0, stroke.y1) < rows.first - margin ||
        std::min(stroke.y0, stroke.y1) > (rows.end - 1) + margin)
      continue;
    draw<fasterEdge, skipCasingInterior>(surface, stroke, casingColor, casing, rows);
  }
  return true;
}

template <bool fasterEdge = false, bool skipCasingInterior = false,
          typename Strokes, typename ShouldCancel>
bool drawBands(map_surface::Rgb565Surface surface, uint16_t *bandPixels,
               int bandHeight, const Strokes &strokes, uint16_t casingColor,
               ShouldCancel shouldCancel) {
  const size_t stride = surface.width;
  for (int first = 0; first < surface.height; first += bandHeight) {
    const int end = std::min<int32_t>(surface.height, first + bandHeight);
    const line_rasterizer::RasterRows rows{first, end};
    for (int y = first; y < end; ++y)
      std::copy_n(surface.row(y), stride, bandPixels + (y - first) * stride);
    const map_surface::Rgb565Surface band{bandPixels, surface.width, surface.height, stride};
    if (!drawPass<fasterEdge, skipCasingInterior>(band, strokes, casingColor,
            true, shouldCancel, rows) ||
        !drawPass<fasterEdge, skipCasingInterior>(band, strokes, casingColor,
            false, shouldCancel, rows))
      return false;
    for (int y = first; y < end; ++y)
      std::copy_n(bandPixels + (y - first) * stride, stride, surface.row(y));
  }
  return true;
}

} // namespace map_road_raster
