/**
 * @file mapVisualPalette.hpp
 * @brief Precomputed RGB565 colors for the Enhanced, Balanced and Full map styles.
 *
 * Map packs store one display color per feature, taken from the small set in
 * tools/OSM_Extract/conf. The palette replaces exactly those known colors, so
 * typed and untyped features of one pack agree. A color it does not know is
 * drawn as stored.
 */

#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

#include "../../renderer_tuning/map_visual_style.hpp"
#include "mapBuildingRenderer.hpp"
#include "mapLineStyle.hpp"

namespace map_visual_palette {

constexpr uint16_t rgb565(uint32_t rgb) {
  return static_cast<uint16_t>(((rgb >> 8) & 0xf800) | ((rgb >> 5) & 0x07e0) |
                               ((rgb >> 3) & 0x001f));
}

// Blends two RGB888 colors; amount is in 1/256.
constexpr uint32_t mix(uint32_t from, uint32_t to, uint32_t amount) {
  uint32_t result = 0;
  for (unsigned shift = 0; shift <= 16; shift += 8) {
    const uint32_t a = (from >> shift) & 0xff;
    const uint32_t b = (to >> shift) & 0xff;
    result |= ((a * (256 - amount) + b * amount + 128) / 256) << shift;
  }
  return result;
}

constexpr size_t kHeightTones = 4;
constexpr size_t kFogBands = 4;

// Upper height limits of the first three tones, in decimeters. The map build
// assumes 9 m for a building of unknown kind and height, the first tone.
constexpr std::array<uint16_t, kHeightTones - 1> kToneHeightDm{100, 180, 300};

constexpr size_t heightTone(uint16_t heightDm) {
  size_t tone = 0;
  while (tone < kToneHeightDm.size() && heightDm >= kToneHeightDm[tone])
    ++tone;
  return tone;
}

// One building's colors in the order of map_building_renderer::Surface walls,
// then the roof.
struct BuildingShades {
  std::array<uint16_t, 4> colors{};

  constexpr uint16_t color(map_building_renderer::Surface surface) const {
    using map_building_renderer::Surface;
    static_assert(static_cast<unsigned>(Surface::WallLight) == 0 &&
                  static_cast<unsigned>(Surface::WallMiddle) == 1 &&
                  static_cast<unsigned>(Surface::WallDark) == 2);
    return colors[surface <= Surface::WallDark ? static_cast<size_t>(surface)
                                               : 3];
  }
};

struct TreeColors {
  uint16_t trunk = 0;
  uint16_t crown = 0;
  uint16_t highlight = 0;
};

struct Palette {
  // Background, also shown behind a map frame that is being moved.
  uint32_t landRgb888 = 0;
  uint16_t land = 0;

  uint16_t grass = 0;
  uint16_t farmland = 0;
  uint16_t forest = 0;
  uint16_t water = 0;
  uint16_t beach = 0;
  uint16_t openArea = 0;
  uint16_t buildingArea = 0;

  // Streets drawn as one plain stroke.
  uint16_t motorway = 0;
  uint16_t majorStreet = 0;
  uint16_t localStreet = 0;
  // Map + Navigation keeps streets neutral so only the route has a color.
  uint16_t guidanceMajorStreet = 0;
  uint16_t guidanceLocalStreet = 0;
  // Streets drawn with an outline, and their quick preview.
  uint16_t outlinedStreet = 0;
  uint16_t streetOutline = 0;
  uint16_t previewStreet = 0;

  uint16_t cycleway = 0;
  uint16_t path = 0;
  uint16_t track = 0;
  uint16_t steps = 0;
  uint16_t waterway = 0;
  uint16_t coastline = 0;
  uint16_t rail = 0;

  std::array<std::array<BuildingShades, kFogBands>, kHeightTones> buildings{};
  std::array<TreeColors, kFogBands> trees{};

  constexpr uint16_t area(uint16_t packColor) const {
    switch (packColor) {
    case 0x9F93: // greenclear
    case 0xB713: // apple_park
      return grass;
    case 0xCF6E: // greenclear2
    case 0xD757: // apple_farm
      return farmland;
    case 0x76EE: // green
      return forest;
    case 0x6D3E: // blueclear
    case 0x227E: // blue
    case 0xA6DE: // apple_water
      return water;
    case 0xFFF1: // yellow
      return beach;
    case 0xD69A: // grayclear2
    case 0xC618: // apple_land_gray
      return openArea;
    case 0xAD55: // grayclear
    case 0xDED6: // apple_building
      return buildingArea;
    default:
      return packColor;
    }
  }

  constexpr uint16_t line(uint8_t typeId, uint16_t packColor, uint8_t width,
                          bool guidance) const {
    if (map_line_style::isStreet(typeId, packColor, width)) {
      const bool wide = width >= 5;
      if (guidance)
        return wide ? guidanceMajorStreet : guidanceLocalStreet;
      switch (packColor) {
      case 0xFCC2: // orange
      case 0xF567: // apple_orange
        return motorway;
      case 0xFFF1: // yellow
      case 0xFF36: // apple_yellow
        return majorStreet;
      case map_line_style::kWhiteRgb565:
        return localStreet;
      default:
        return packColor;
      }
    }
    switch (packColor) {
    case map_line_style::kRedPathRgb565:
      return typeId == 0 || map_profile_protocol::isPathTypeId(typeId)
                 ? path
                 : packColor;
    case 0x042E: // cycleway
      return cycleway;
    case 0xFCC2: // orange
    case 0xF567: // apple_orange
      return track;
    case 0xAB00: // brown
    case 0xA42B: // apple_brown
      return steps;
    case 0xAA1F: // cyan
    case 0xA6DE: // apple_water
      return waterway;
    case 0xFFF1: // yellow
      return coastline;
    case 0x0000: // black
      return rail;
    case 0x632C: // apple_dark_gray, footways are one pixel wide
      return width <= 1 ? path : rail;
    case map_line_style::kWhiteRgb565:
      return localStreet;
    default:
      return packColor;
    }
  }

  constexpr const BuildingShades &building(uint16_t heightDm,
                                           size_t fogBand) const {
    return buildings[heightTone(heightDm)][fogBand];
  }
};

// A warm gray at a brightness level of 1 to 30. RGB565 has one step of red and
// blue for every two of green. Moving all three together keeps the hue, while
// rounding a blend per channel tints some buildings pink and others green.
constexpr uint16_t warmGray(int level) {
  return static_cast<uint16_t>(((level + 1) << 11) | ((2 * level + 1) << 5) |
                               (level - 1));
}

struct BuildingLevels {
  int wallLight;
  int wallMiddle;
  int wallDark;
  int roof;
  // Added once per height tone: one level is the smallest visible step.
  int toneStep;
  // The level distant buildings approach, close to the land color.
  int fog;
};

constexpr void fillBuildings(Palette &palette, BuildingLevels levels) {
  const int source[] = {levels.wallLight, levels.wallMiddle, levels.wallDark,
                        levels.roof};
  for (size_t tone = 0; tone < kHeightTones; ++tone) {
    for (size_t band = 0; band < kFogBands; ++band) {
      for (size_t surface = 0; surface < 4; ++surface) {
        const int level =
            source[surface] + static_cast<int>(tone) * levels.toneStep;
        // Each band covers a sixth of the way to the fog.
        palette.buildings[tone][band].colors[surface] = warmGray(
            level + (levels.fog - level) * static_cast<int>(band) / 6);
      }
    }
  }
  palette.buildingArea = palette.buildings[0][0].colors[3];
}

constexpr void fillTrees(Palette &palette, uint32_t trunk, uint32_t crown,
                         uint32_t highlight, uint32_t fog, uint32_t fogStep) {
  for (size_t band = 0; band < kFogBands; ++band) {
    const uint32_t amount = static_cast<uint32_t>(band) * fogStep;
    palette.trees[band] = {rgb565(mix(trunk, fog, amount)),
                           rgb565(mix(crown, fog, amount)),
                           rgb565(mix(highlight, fog, amount))};
  }
}

constexpr Palette makeNight() {
  Palette p;
  p.landRgb888 = 0x080D14;
  p.land = rgb565(p.landRgb888);
  p.grass = rgb565(0x1C3A28);
  p.farmland = rgb565(0x2A3922);
  p.forest = rgb565(0x163021);
  p.water = rgb565(0x12304C);
  p.beach = rgb565(0x4A4230);
  p.openArea = rgb565(0x1C222A);
  p.motorway = rgb565(0xE0A864);
  p.majorStreet = rgb565(0xE3D9B4);
  p.localStreet = rgb565(0xB4BCC6);
  p.guidanceMajorStreet = rgb565(0xDFE4EA);
  p.guidanceLocalStreet = rgb565(0xB4BCC6);
  p.outlinedStreet = rgb565(0x46515A);
  p.streetOutline = rgb565(0x74808A);
  p.previewStreet = rgb565(0x64747E);
  p.cycleway = rgb565(0x35B08E);
  p.path = rgb565(0x66717A);
  p.track = rgb565(0xA98356);
  p.steps = rgb565(0x9A7446);
  p.waterway = rgb565(0x2C5F8A);
  p.coastline = rgb565(0x2C5F8A);
  p.rail = rgb565(0x5C5A6E);
  // Every roof stays dark enough for white street labels.
  fillBuildings(p, {10, 7, 4, 12, 1, 1});
  fillTrees(p, 0x3E3A30, 0x35523A, 0x4A6B47, p.landRgb888, 38);
  return p;
}

constexpr Palette makeDay() {
  Palette p;
  p.landRgb888 = 0xDCD5C6;
  p.land = rgb565(p.landRgb888);
  p.grass = rgb565(0xBCCBA9);
  p.farmland = rgb565(0xC6C9A2);
  p.forest = rgb565(0xA9BE98);
  p.water = rgb565(0xA5BFCA);
  p.beach = rgb565(0xE8DBB0);
  p.openArea = rgb565(0xD0C8B8);
  p.motorway = rgb565(0xA8622A);
  p.majorStreet = rgb565(0x6E5F48);
  p.localStreet = rgb565(0x82796D);
  p.guidanceMajorStreet = rgb565(0x5C554B);
  p.guidanceLocalStreet = rgb565(0x82796D);
  p.outlinedStreet = rgb565(0xF3ECDF);
  p.streetOutline = rgb565(0xACA498);
  p.previewStreet = rgb565(0x82796D);
  p.cycleway = rgb565(0x1A7A5E);
  p.path = rgb565(0x9A9184);
  p.track = rgb565(0x8C6A42);
  p.steps = rgb565(0x7C5C34);
  p.waterway = rgb565(0x6F9BB0);
  p.coastline = rgb565(0x6F9BB0);
  p.rail = rgb565(0x9890A0);
  fillBuildings(p, {20, 17, 14, 23, -1, 26});
  fillTrees(p, 0x545243, 0x4E6547, 0x658054, p.landRgb888, 38);
  return p;
}

inline constexpr Palette kNight = makeNight();
inline constexpr Palette kDay = makeDay();

constexpr const Palette &forTheme(map_visual_style::Theme theme) {
  return theme == map_visual_style::Theme::Day ? kDay : kNight;
}

// Classic buildings: one tone, no fog.
inline constexpr BuildingShades kClassicBuilding{
    {rgb565(0x958E84), rgb565(0x827B72), rgb565(0x6D665E), rgb565(0xB9B2A8)}};

// Chooses a fog band from a ground depth the renderer already has. The limits
// are fixed for a frame, so each object costs one comparison, or one more
// multiplication when it lies in the distance.
class Fog {
public:
  constexpr Fog() = default;

  // `farForward` is the depth at the top edge of the visible map.
  static constexpr Fog upTo(double farForward) {
    Fog fog;
    if (farForward > 0.0) {
      fog.start_ = static_cast<float>(farForward) * kClearPart;
      fog.bandsPerUnit_ =
          static_cast<float>(kFogBands - 1) /
          (static_cast<float>(farForward) - fog.start_);
    }
    return fog;
  }

  constexpr size_t band(double forward) const {
    const float distance = static_cast<float>(forward) - start_;
    if (bandsPerUnit_ == 0.f || distance <= 0.f)
      return 0;
    const float index = distance * bandsPerUnit_;
    return index >= static_cast<float>(kFogBands - 2)
               ? kFogBands - 1
               : static_cast<size_t>(index) + 1;
  }

private:
  // The nearer part of the view, where the rider turns, stays clear.
  static constexpr float kClearPart = 0.4f;
  float start_ = 0.f;
  float bandsPerUnit_ = 0.f;
};

} // namespace map_visual_palette
