#pragma once

#include <array>
#include <cstring>
#include <limits>

#include "mapDesignReplay.hpp"

namespace map_road_raster {

static_assert(sizeof(float) == sizeof(uint32_t) &&
              std::numeric_limits<float>::is_iec559);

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
  const auto make = [](bool casingWidths) {
    std::array<CoverageThresholds, 24> result{};
    for (unsigned i = 0; i < result.size(); ++i)
      result[i] = CoverageThresholds(i + 1U + (casingWidths ? 2.6f : 0.f));
    return result;
  };
  static const auto fill = make(false);
  static const auto outline = make(true);
  return (casing ? outline : fill)[width - 1];
}

inline void drawStreet(map_surface::Rgb565Surface surface,
                       float x0, float y0, float x1, float y1,
                       uint8_t fillWidth, uint16_t color, bool casing) {
  const float diameter = fillWidth + (casing ? 2.6f : 0.f);
  const auto pixel = [&](int x, int y, uint8_t alpha) {
    auto &destination = surface.pixels[y * surface.stridePixels + x];
    destination = alpha == 15 ? color :
        map_label_rasterizer::blendRgb565(destination, color, alpha);
  };
  const auto span = [&](int y, int left, int right) {
    std::fill_n(surface.pixels + y * surface.stridePixels + left,
                right - left, color);
  };
  const auto &thresholds = coverage(fillWidth, casing);
  const auto alpha = [&](float distanceSquared) {
    return thresholds.alpha(distanceSquared);
  };
  map_design_replay::stroke<true>(surface.width, surface.height, x0, y0, x1, y1,
                                  diameter, pixel, span, alpha);
}

} // namespace map_road_raster
