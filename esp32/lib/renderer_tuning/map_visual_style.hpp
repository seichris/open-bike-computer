#pragma once

#include <cstdint>

#include "renderer_tuning.hpp"

// How much map styling a firmware image draws, and with which palette. The
// choice is independent of remote debugging, map trust, replay control and
// building quotas. Classic stays the default until all styles have been
// timed on both boards. platformio.ini has named test environments that select
// them in the production renderer (docs/map-visual-style.md).
//   0 Classic   the colors stored in the map pack, screen-space wall shading
//   1 Enhanced  palette, building tones, fog and map-anchored wall shading
//   2 Full      Enhanced plus windows, outlined streets, mapped trees and a
//               smooth route that passes behind buildings
//   3 Balanced  Enhanced plus windows and solid streets sized by road class
#ifndef MAP_VISUAL_DETAIL
#define MAP_VISUAL_DETAIL 0
#endif
#ifndef MAP_VISUAL_DAY
#define MAP_VISUAL_DAY 0
#endif

static_assert(MAP_VISUAL_DETAIL >= 0 && MAP_VISUAL_DETAIL <= 3,
              "MAP_VISUAL_DETAIL is 0 (Classic), 1 (Enhanced), 2 (Full) or 3 (Balanced)");
static_assert(MAP_VISUAL_DAY == 0 || MAP_VISUAL_DAY == 1,
              "MAP_VISUAL_DAY is 0 (night) or 1 (day)");
static_assert(MAP_VISUAL_DETAIL != 0 || MAP_VISUAL_DAY == 0,
              "Classic has no day palette");

namespace map_visual_style {

// Existing build IDs stay stable. These values do not rank drawing cost.
enum class Detail : uint8_t { Classic = 0, Enhanced = 1, Full = 2, Balanced = 3 };
enum class Theme : uint8_t { Night = 0, Day = 1 };

struct Style {
  Detail detail = Detail::Classic;
  Theme theme = Theme::Night;

  // The features are named separately so that each drawing site states what it
  // needs. The Full extras cost extra passes or memory; Enhanced does not.
  constexpr bool enhancedPalette() const { return detail != Detail::Classic; }
  constexpr bool facadeWindows() const {
    return detail == Detail::Balanced || detail == Detail::Full;
  }
  constexpr bool streetWidthsByClass() const {
    return detail == Detail::Balanced || detail == Detail::Full;
  }
  constexpr bool outlinedStreets() const { return detail == Detail::Full; }
  constexpr bool mappedTrees() const { return detail == Detail::Full; }
  constexpr bool occludedRoute() const { return detail == Detail::Full; }
  constexpr bool denserLabelDefaults() const { return detail == Detail::Full; }
};

constexpr Style kBuildStyle{static_cast<Detail>(MAP_VISUAL_DETAIL),
                            MAP_VISUAL_DAY ? Theme::Day : Theme::Night};

// The design replay profiles keep their full look in the builds that contain
// them. Every other profile, and so every other build, uses the build style.
constexpr Style forProfile(renderer_tuning::Profile profile) {
  if (renderer_tuning::isDesignReplay(profile)) {
    return {Detail::Full, profile == renderer_tuning::Profile::DesignDay
                              ? Theme::Day
                              : Theme::Night};
  }
  return kBuildStyle;
}

constexpr Style kDefaultStyle = forProfile(renderer_tuning::kDefaultProfile);

} // namespace map_visual_style
