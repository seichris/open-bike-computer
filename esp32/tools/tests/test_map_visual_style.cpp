// Host contract for the map style selection and its palettes. checks.json
// compiles this file once for each style that platformio.ini can select.
#include "../../lib/ble_navigation/map_profile_protocol.hpp"
#include "../../lib/bicino_style/bicino_visual_style.hpp"
#include "../../lib/maps/src/mapVisualPalette.hpp"

#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <set>

namespace {

using map_building_renderer::Surface;
using map_visual_palette::Fog;
using map_visual_palette::Palette;
using map_visual_style::Detail;
using map_visual_style::Theme;
using renderer_tuning::Profile;

#ifndef EXPECTED_DETAIL
#define EXPECTED_DETAIL 0
#endif

constexpr uint16_t kRouteBlue = bicino_visual_style::NAVIGATION_BLUE_RGB565;
constexpr Theme kThemes[] = {Theme::Night, Theme::Day};

double channel(unsigned value, unsigned maximum) {
  const double c = double(value) / maximum;
  return c <= 0.04045 ? c / 12.92 : std::pow((c + 0.055) / 1.055, 2.4);
}

double contrast(uint16_t first, uint16_t second) {
  const auto luminance = [](uint16_t color) {
    return 0.2126 * channel(color >> 11, 31) +
           0.7152 * channel((color >> 5) & 63, 63) +
           0.0722 * channel(color & 31, 31);
  };
  const double a = luminance(first), b = luminance(second);
  return (std::max(a, b) + 0.05) / (std::min(a, b) + 0.05);
}

// Hue matters as much as brightness for telling the route from a gray street.
double colorDistance(uint16_t first, uint16_t second) {
  const double r = (int(first >> 11) - int(second >> 11)) / 31.0;
  const double g = (int((first >> 5) & 63) - int((second >> 5) & 63)) / 63.0;
  const double b = (int(first & 31) - int(second & 31)) / 31.0;
  return std::sqrt(r * r + g * g + b * b);
}

int level(uint16_t color) { return color & 31; }

void assertSelectionIsIndependentOfDebugging() {
  // An empty style is the fallback used on monochrome displays.
  static_assert(map_visual_style::Style{}.detail == Detail::Classic);
  constexpr auto build = map_visual_style::kBuildStyle;
  static_assert(build.detail == static_cast<Detail>(EXPECTED_DETAIL));

  // Map setting 43: only 0 and 1 are accepted, and a damaged stored byte is
  // night. Boards whose style has one palette do not offer the choice.
  using map_visual_style::isTheme;
  using map_visual_style::themeFromValue;
  static_assert(isTheme(0) && isTheme(1) && !isTheme(-1) && !isTheme(2));
  static_assert(themeFromValue(0) == Theme::Night);
  static_assert(themeFromValue(1) == Theme::Day);
  static_assert(themeFromValue(255) == Theme::Night);
  static_assert(map_visual_style::kDefaultStyle.theme == Theme::Night);
  static_assert(map_visual_style::kSupportsThemes ==
                (board::maps::colorDisplay &&
                 (build.detail != Detail::Classic ||
                  renderer_tuning::kDesignReplayEnabled)));

  for (const auto profile :
       {Profile::Flat, Profile::Current, Profile::Medium, Profile::High}) {
    for (const auto theme : kThemes) {
      const auto style = map_visual_style::forProfile(profile, theme);
      assert(style.detail == build.detail && style.theme == theme);
      const auto off = map_visual_style::forProfile(profile, theme, false);
      assert(!off.mappedTrees() && !off.occludedRoute());
      assert(off.theme == style.theme && off.facadeWindows() == style.facadeWindows());
    }
  }
  for (const auto profile :
       {Profile::DesignNight, Profile::DesignDay, Profile::DesignNightReference,
        Profile::DesignNightPredictive, Profile::DesignNightTurns}) {
    for (const auto theme : kThemes) {
      const auto style = map_visual_style::forProfile(profile, theme);
      if (!renderer_tuning::kDesignReplayEnabled) {
        assert(style.detail == build.detail && style.theme == theme);
        continue;
      }
      // Remote Debug keeps its full look, whatever the build style is. It
      // starts in the rider's theme; a replay that names a palette keeps it.
      assert(style.detail == Detail::Full);
      if (profile == renderer_tuning::kDefaultProfile)
        assert(style.theme == theme);
      else
        assert(style.theme ==
               (profile == Profile::DesignDay ? Theme::Day : Theme::Night));
    }
  }

  for (const auto detail : {Detail::Classic, Detail::Enhanced,
                            Detail::Balanced, Detail::BalancedWithDepth,
                            Detail::Full}) {
    const map_visual_style::Style style{detail, Theme::Night};
    const bool full = detail == Detail::Full;
    assert(style.enhancedPalette() == (detail != Detail::Classic));
    const bool depth = detail == Detail::BalancedWithDepth;
    const bool balanced = detail == Detail::Balanced || depth;
    assert(style.facadeWindows() == (balanced || full));
    assert(style.streetWidthsByClass() == (balanced || full));
    assert(style.outlinedStreets() == full);
    assert(style.mappedTrees() == (depth || full));
    assert(style.occludedRoute() == (depth || full));
    assert(style.denserLabelDefaults() == full);

    const map_visual_style::Style off{detail, Theme::Night, false};
    assert(!off.mappedTrees() && !off.occludedRoute());
    assert(off.enhancedPalette() == style.enhancedPalette());
    assert(off.facadeWindows() == style.facadeWindows());
    assert(off.streetWidthsByClass() == style.streetWidthsByClass());
    assert(off.outlinedStreets() == style.outlinedStreets());
    assert(off.denserLabelDefaults() == style.denserLabelDefaults());
  }

  if (build.detail == Detail::BalancedWithDepth &&
      !renderer_tuning::kDesignReplayEnabled) {
    constexpr auto style = map_visual_style::kDefaultStyle;
    assert(style.facadeWindows() && style.streetWidthsByClass());
    assert(style.occludedRoute() && style.mappedTrees());
    assert(!style.outlinedStreets() && !style.denserLabelDefaults());
  }

  const bool denser =
      renderer_tuning::kDesignReplayEnabled || build.detail == Detail::Full;
  assert(map_profile_protocol::DEFAULT_LABEL_DENSITY == (denser ? 3 : 2));
  assert(map_profile_protocol::MAP_NAVIGATION_DEFAULT_LABEL_DENSITY ==
         (denser ? 3 : 0));
}

void assertSolidClassWidths() {
  using map_line_style::useClassWidth;
  using map_profile_protocol::streetWidthForClass;
  for (const auto theme : kThemes) {
    for (const auto variant : {Detail::Balanced, Detail::BalancedWithDepth}) {
      const map_visual_style::Style balanced{variant, theme};
      assert(useClassWidth(balanced, true, 6));
      assert(useClassWidth(balanced, true, 0));
      for (const uint8_t path : {50, 51, 99})
        assert(useClassWidth(balanced, false, path));
      assert(!useClassWidth(balanced, false, 0));
      assert(!useClassWidth(balanced, false, 100));
    }
    for (const auto detail : {Detail::Classic, Detail::Enhanced, Detail::Full}) {
      for (const uint8_t path : {50, 51, 99})
        assert(!useClassWidth({detail, theme}, false, path));
    }
  }
  for (const uint8_t setting : {1, 2, 4, 6, 8}) {
    assert(streetWidthForClass(1, setting) <= streetWidthForClass(3, setting));
    assert(streetWidthForClass(2, setting) <= streetWidthForClass(3, setting));
  }
}

void assertStreetRounding() {
  using map_line_style::projectedCoordinate;
  // A turn through 270 degrees can put the projected double just below
  // a half pixel that is exact in the float stroke buffer.
  for (const double tie : {-10.5, 100.5}) {
    const double x = std::nextafter(tie, tie - 1.0);
    for (const auto theme : kThemes) {
      const map_visual_style::Style balanced{Detail::Balanced, theme};
      const map_visual_style::Style full{Detail::Full, theme};
      assert(projectedCoordinate(x, full, true) == tie);
      for (const auto detail : {Detail::Classic, Detail::Enhanced,
                                Detail::Balanced, Detail::BalancedWithDepth})
        assert(projectedCoordinate(x, {detail, theme}, true) == std::floor(tie));
      for (const double endpoint : {128.499999, -127.500001, 128.5, -127.5}) {
        assert(projectedCoordinate(endpoint, balanced, true) ==
               128 + projectedCoordinate(endpoint - 128, balanced, true));
      }
      assert(projectedCoordinate(x, balanced, false) == std::floor(tie));
      assert(projectedCoordinate(x, full, false) == std::floor(tie));
    }
  }
}

void assertStyleLeavesBuildingQuotasAlone() {
  const auto check = [](Profile profile, size_t records, size_t points,
                        uint64_t pixels) {
    const auto &value = renderer_tuning::definition(profile);
    assert(value.buildings.maximumRecords == 384);
    assert(value.buildings.maximumPoints == 20000);
    assert(value.buildings.maximumProjectedPixels == 650000);
    assert(value.buildings.maximumExtrudedRecords == records);
    assert(value.buildings.maximumExtrudedPoints == points);
    assert(value.buildings.maximumExtrudedPixels == pixels);
    assert(value.minimumExtrusionAreaPixels == 6);
  };
  check(Profile::Flat, 0, 0, 0);
  check(Profile::Current, 192, 12000, 360000);
  check(Profile::Medium, 240, 15000, 450000);
  check(Profile::High, 288, 18000, 540000);
  check(Profile::DesignNight, 192, 12000, 360000);
  check(Profile::DesignDay, 192, 12000, 360000);
}

void assertPackColorsAreReplacedExactly() {
  for (const auto theme : kThemes) {
    const Palette &p = map_visual_palette::forTheme(theme);
    // Both style files of tools/OSM_Extract/conf.
    assert(p.area(0x9F93) == p.grass && p.area(0xB713) == p.grass);
    assert(p.area(0xCF6E) == p.farmland && p.area(0xD757) == p.farmland);
    assert(p.area(0x76EE) == p.forest);
    assert(p.area(0x6D3E) == p.water && p.area(0xA6DE) == p.water);
    assert(p.area(0xFFF1) == p.beach);
    assert(p.area(0xD69A) == p.openArea && p.area(0xC618) == p.openArea);
    assert(p.area(0xAD55) == p.buildingArea && p.area(0xDED6) == p.buildingArea);
    // A building stored as a plain area looks like a low flat building.
    assert(p.buildingArea == p.building(0, 0).color(Surface::Roof));
    assert(p.area(0x1234) == 0x1234);

    for (const uint8_t type : {uint8_t(0), uint8_t(3)}) {
      assert(p.line(type, 0xFFF1, 6, false) == p.majorStreet);
      assert(p.line(type, 0xFFF1, 6, true) == p.guidanceMajorStreet);
    }
    for (const uint8_t type : {uint8_t(0), uint8_t(1)}) {
      assert(p.line(type, 0xFCC2, 12, false) == p.motorway);
      assert(p.line(type, 0xFCC2, 12, true) == p.guidanceMajorStreet);
    }
    for (const uint8_t type : {uint8_t(0), uint8_t(7), uint8_t(10)}) {
      assert(p.line(type, 0xFFFF, 4, false) == p.localStreet);
      assert(p.line(type, 0xFFFF, 4, true) == p.guidanceLocalStreet);
    }
    for (const bool guidance : {false, true}) {
      assert(p.line(52, 0xFA45, 1, guidance) == p.path);
      assert(p.line(0, 0xFA45, 1, guidance) == p.path);
      assert(p.line(210, 0xFA45, 1, guidance) == 0xFA45);
      assert(p.line(51, 0x042E, 3, guidance) == p.cycleway);
      assert(p.line(50, 0xFCC2, 3, guidance) == p.track);
      assert(p.line(54, 0xAB00, 2, guidance) == p.steps);
      assert(p.line(152, 0xAA1F, 1, guidance) == p.waterway);
      assert(p.line(153, 0xFFF1, 2, guidance) == p.coastline);
      assert(p.line(210, 0x0000, 2, guidance) == p.rail);
      assert(p.line(52, 0x632C, 1, guidance) == p.path);
      assert(p.line(210, 0x632C, 2, guidance) == p.rail);
      assert(p.line(0, 0x1234, 1, guidance) == 0x1234);
    }
  }
}

void assertRouteAndStreetsStandOut() {
  for (const auto theme : kThemes) {
    const Palette &p = map_visual_palette::forTheme(theme);
    for (const auto color :
         {p.land, p.grass, p.farmland, p.forest, p.water, p.beach, p.openArea,
          p.buildingArea, p.guidanceMajorStreet, p.guidanceLocalStreet,
          p.outlinedStreet, p.streetOutline, p.cycleway, p.path, p.track,
          p.steps, p.waterway, p.coastline, p.rail})
      assert(colorDistance(color, kRouteBlue) > 0.35);
    for (const auto color : {p.land, p.water, p.grass, p.forest})
      assert(contrast(color, kRouteBlue) >= 1.7);
    // Plain streets carry the map on their own, outlined ones by their edge.
    for (const auto area : {p.land, p.openArea, p.grass, p.forest, p.water}) {
      assert(contrast(p.localStreet, area) >= 1.8);
      assert(contrast(p.guidanceLocalStreet, area) >= 1.8);
      assert(contrast(p.guidanceMajorStreet, area) >= 3.0);
    }
    assert(contrast(p.localStreet, p.land) >= 2.8);
    assert(contrast(p.outlinedStreet, p.streetOutline) >= 1.8);
    assert(contrast(p.guidanceLocalStreet, p.path) >= 1.15);
  }
  // Night is dark and day is light, including what shows behind the map.
  assert(contrast(map_visual_palette::kNight.land, 0x0000) < 1.1);
  assert(contrast(map_visual_palette::kDay.land, 0xFFFF) < 1.6);
}

void assertBuildingTonesAndFog() {
  using namespace map_visual_palette;
  // The unknown-height default stays in the first tone.
  assert(heightTone(0) == 0 && heightTone(90) == 0 && heightTone(99) == 0);
  assert(heightTone(100) == 1 && heightTone(179) == 1);
  assert(heightTone(180) == 2 && heightTone(299) == 2);
  assert(heightTone(300) == 3 && heightTone(UINT16_MAX) == 3);

  for (const auto theme : kThemes) {
    const Palette &p = forTheme(theme);
    std::set<uint16_t> roofs;
    for (const uint16_t height : {90, 120, 200, 500}) {
      const auto &near = p.building(height, 0);
      assert(level(near.color(Surface::Roof)) >
             level(near.color(Surface::WallLight)));
      assert(level(near.color(Surface::WallLight)) >
             level(near.color(Surface::WallMiddle)));
      assert(level(near.color(Surface::WallMiddle)) >
             level(near.color(Surface::WallDark)));
      roofs.insert(near.color(Surface::Roof));
      for (const auto surface : {Surface::WallLight, Surface::WallMiddle,
                                 Surface::WallDark, Surface::Roof}) {
        double previous = 1e9;
        for (size_t band = 0; band < kFogBands; ++band) {
          const uint16_t color = p.building(height, band).color(surface);
          // Every shade is the same warm gray, never pink or green.
          assert((color >> 11) == level(color) + 2);
          assert(((color >> 5) & 63) == 2 * level(color) + 3);
          const double distance = contrast(color, p.land);
          assert(distance <= previous);
          previous = distance;
          // Labels turn from white to black text at half brightness. One
          // answer per theme keeps neighboring labels alike.
          if (theme == Theme::Night) {
            const unsigned r = (color >> 11) * 255U / 31U;
            const unsigned g = ((color >> 5) & 63U) * 255U / 63U;
            const unsigned b = (color & 31U) * 255U / 31U;
            assert(r * 299U + g * 587U + b * 114U <= 128000U);
          }
        }
      }
      assert(p.building(height, kFogBands - 1).color(Surface::Roof) !=
             near.color(Surface::Roof));
    }
    // Four tones, one display level apart.
    assert(roofs.size() == 4);
    assert(level(*roofs.rbegin()) - level(*roofs.begin()) == 3);
  }

  // Courtyard surfaces are restored pixels and never take a wall color.
  assert(kNight.building(90, 0).color(Surface::Courtyard) ==
         kNight.building(90, 0).color(Surface::Roof));

  const Fog fog = Fog::upTo(500.0);
  size_t previous = 0;
  std::set<size_t> bands;
  for (int forward = -300; forward <= 900; ++forward) {
    const size_t band = fog.band(forward);
    assert(band >= previous && band < kFogBands);
    previous = band;
    bands.insert(band);
  }
  assert(bands.size() == kFogBands);
  assert(fog.band(-1e6) == 0 && fog.band(0.0) == 0 && fog.band(200.0) == 0);
  assert(fog.band(500.0) == kFogBands - 1 && fog.band(1e9) == kFogBands - 1);
  // A flat map, or a view without distance, has no fog.
  assert(Fog{}.band(1e9) == 0);
  assert(Fog::upTo(0.0).band(1e9) == 0 && Fog::upTo(-5.0).band(1e9) == 0);
}

void assertClassicBuildingColorsAreUnchanged() {
  const auto &classic = map_visual_palette::kClassicBuilding;
  assert(classic.color(Surface::WallLight) == 0x9470);
  assert(classic.color(Surface::WallMiddle) == 0x83CE);
  assert(classic.color(Surface::WallDark) == 0x6B2B);
  assert(classic.color(Surface::Roof) == 0xBD95);
  // The exit preview of a Classic build also comes from the night palette.
  assert(map_visual_palette::kNight.previewStreet == 0x63AF);
}

} // namespace

int main() {
  assertSelectionIsIndependentOfDebugging();
  assertStreetRounding();
  assertSolidClassWidths();
  assertStyleLeavesBuildingQuotasAlone();
  assertPackColorsAreReplacedExactly();
  assertRouteAndStreetsStandOut();
  assertBuildingTonesAndFog();
  assertClassicBuildingColorsAreUnchanged();
  return 0;
}
