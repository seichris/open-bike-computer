#pragma once

#include <cstdint>
#include "../../ble_navigation/map_profile_protocol.hpp"
#include "../../renderer_tuning/map_visual_style.hpp"
#include "mapTransform.hpp"

namespace map_line_style {

constexpr uint16_t kWhiteRgb565 = 0xFFFF;
constexpr uint16_t kRedPathRgb565 = 0xFA45;

constexpr bool isStreet(uint8_t typeId, uint16_t color, uint8_t width) {
  if (typeId != 0) {
    // Map format v2 reserves 1-49 for major, local, and service roads.
    return typeId >= 1 && typeId < 50;
  }

  // Legacy map blocks have no type IDs, so retain the renderer's existing
  // road classification based on style color and width.
  const bool majorRoad =
      (color == 0xFFF1 || color == 0xFF36 || color == 0xFCC2 ||
       color == 0xF567) &&
      width >= 5;
  const bool localStreet = color == kWhiteRgb565 && width >= 3;
  return majorRoad || localStreet;
}

// Both class-width styles start from the same projected float endpoints.
// Balanced snaps those to solid pixels. Other solid lines keep the original
// double precision until rounding, which matters at half-pixel boundaries.
inline float projectedCoordinate(double value, map_visual_style::Style style,
                                 bool street) {
  if (street && style.outlinedStreets())
    return static_cast<float>(value);
  if (street && style.streetWidthsByClass())
    value = static_cast<float>(value);
  return static_cast<int16_t>(map_transform::quantizePixel(value));
}

constexpr uint16_t displayColor(uint8_t typeId, uint16_t color, uint8_t width,
                                bool mapNavigationActive) {
  if (color == kRedPathRgb565 &&
      (typeId == 0 || map_profile_protocol::isPathTypeId(typeId)))
    return kWhiteRgb565;
  return mapNavigationActive && isStreet(typeId, color, width)
             ? kWhiteRgb565
             : color;
}

} // namespace map_line_style
