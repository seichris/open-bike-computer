#pragma once

#include <cstdint>

#include "../board/board_map.hpp"
#include "renderer_tuning.hpp"

// How much map styling a firmware image draws. The choice is independent of
// remote debugging, map trust, replay control and building quotas. AMOLED
// production and ordinary builds share the same default. Explicit comparison
// builds can override it (docs/map-visual-style.md).
//   0 Classic   the colors stored in the map pack, screen-space wall shading
//   1 Enhanced  palette, building tones, fog and map-anchored wall shading
//   2 Full      Enhanced plus windows, outlined streets, mapped trees and a
//               smooth route that passes behind buildings
//   3 Balanced  Enhanced plus windows and solid streets sized by road class
//   4 Balanced with depth and trees   solid streets, occluded route, mapped trees
namespace map_visual_style {

// Existing build IDs stay stable. These values do not rank drawing cost.
enum class Detail : uint8_t {
  Classic = 0,
  Enhanced = 1,
  Full = 2,
  Balanced = 3,
  BalancedWithDepth = 4,
};
// The rider's choice, map setting 43 (docs/ble-protocol.md). The numbers are
// on the wire and in NVS.
enum class Theme : uint8_t { Night = 0, Day = 1 };
constexpr bool isTheme(int32_t value) { return value == 0 || value == 1; }
constexpr Theme themeFromValue(int32_t value) {
  return value == 1 ? Theme::Day : Theme::Night;
}

struct Style {
  Detail detail = Detail::Classic;
  Theme theme = Theme::Night;
  bool show3DDetails = true;

  // The features are named separately so that each drawing site states what it
  // needs. Both Balanced variants use the same single-pass road drawing.
  constexpr bool balancedStreets() const {
    return detail == Detail::Balanced || detail == Detail::BalancedWithDepth;
  }
  constexpr bool enhancedPalette() const { return detail != Detail::Classic; }
  constexpr bool facadeWindows() const {
    return balancedStreets() || detail == Detail::Full;
  }
  constexpr bool streetWidthsByClass() const {
    return balancedStreets() || detail == Detail::Full;
  }
  constexpr bool outlinedStreets() const { return detail == Detail::Full; }
  constexpr bool mappedTrees() const {
    return show3DDetails && (detail == Detail::BalancedWithDepth || detail == Detail::Full);
  }
  constexpr bool occludedRoute() const {
    return show3DDetails && (detail == Detail::BalancedWithDepth || detail == Detail::Full);
  }
  constexpr bool denserLabelDefaults() const { return detail == Detail::Full; }
};

#ifdef MAP_VISUAL_DETAIL
static_assert(MAP_VISUAL_DETAIL >= 0 && MAP_VISUAL_DETAIL <= 4,
              "MAP_VISUAL_DETAIL must identify a supported map style (0 to 4)");
constexpr Detail kBuildDetail = static_cast<Detail>(MAP_VISUAL_DETAIL);
#else
constexpr Detail kBuildDetail =
    board::maps::colorDisplay ? Detail::BalancedWithDepth : Detail::Classic;
#endif
constexpr Style kBuildStyle{kBuildDetail};

// The design replay profiles keep their full look in the builds that contain
// them. A replay that names a palette keeps it, so its frames stay comparable.
// The profile such a build starts with follows the rider's theme, like every
// profile of every other build.
constexpr Style forProfile(renderer_tuning::Profile profile, Theme theme,
                           bool show3DDetails = true) {
  if (!renderer_tuning::isDesignReplay(profile))
    return {kBuildStyle.detail, theme, show3DDetails};
  if (profile != renderer_tuning::kDefaultProfile)
    theme = profile == renderer_tuning::Profile::DesignDay ? Theme::Day : Theme::Night;
  return {Detail::Full, theme, show3DDetails};
}

constexpr Style kDefaultStyle =
    forProfile(renderer_tuning::kDefaultProfile, Theme::Night);
// Classic draws the colors stored in the map pack, which have no day version.
constexpr bool kSupportsThemes =
    board::maps::colorDisplay && kDefaultStyle.enhancedPalette();
constexpr bool kSupports3DDetails = board::maps::colorDisplay &&
                                    kDefaultStyle.mappedTrees() && kDefaultStyle.occludedRoute();

} // namespace map_visual_style
