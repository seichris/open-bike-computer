#pragma once

#include "mapTerrain.hpp"

namespace map_terrain {
namespace surface_palette {

// Quantizing the elevation ramp to RGB565 gives long runs of identical tints.
// Store one lighting row per run. Both tables live in read-only flash.
constexpr uint16_t tint(int height) {
  return color({int16_t(height), 0, 0}, TINT, 0xffff);
}

constexpr auto makeHeightBands() {
  std::array<uint8_t, maxTintHeight - minTintHeight + 1> bands{};
  auto previous = tint(minTintHeight);
  for (size_t i = 1; i < bands.size(); ++i) {
    const auto current = tint(minTintHeight + int(i));
    bands[i] = bands[i - 1] + (current != previous);
    previous = current;
  }
  return bands;
}
inline constexpr auto heightBands = makeHeightBands();

constexpr auto makeLitColors() {
  std::array<std::array<uint16_t, 256>, heightBands.back() + 1> colors{};
  for (size_t i = 0; i < heightBands.size(); ++i) {
    if (i && heightBands[i] == heightBands[i - 1])
      continue;
    const uint16_t rgb = tint(minTintHeight + int(i));
    auto &row = colors[heightBands[i]];
    for (int shade = 0; shade < 256; ++shade) {
      const int light = 45 + 210 * shade / 255;
      row[shade] = uint16_t(((rgb >> 11) * light / 255) << 11 |
                            (((rgb >> 5) & 63) * light / 255) << 5 |
                            (rgb & 31) * light / 255);
    }
  }
  return colors;
}
inline constexpr auto litColors = makeLitColors();

} // namespace surface_palette

inline uint16_t surfaceColor(int16_t height, uint8_t shade) {
  const int index = std::clamp(int(height), minTintHeight, maxTintHeight) - minTintHeight;
  return surface_palette::litColors[surface_palette::heightBands[index]][shade];
}
} // namespace map_terrain
