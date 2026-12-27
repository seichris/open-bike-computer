#include "../../lib/gui/src/batteryStatusLayout.hpp"
#include "../../lib/gui/src/destinationPickerLayout.hpp"
#include "../../lib/gui/src/guiLayout.hpp"
#include "../../lib/gui/src/mapGuidanceLayout.hpp"
#include "../../lib/gui/src/mapTileTransition.hpp"
#include "../../lib/gui/src/navigationContentMode.hpp"
#include "../../lib/gui/src/navigationInstructionLayout.hpp"
#include "../../lib/gui/src/rideMetricFontSelection.hpp"
#include "../../lib/gui/src/rideTelemetryLayout.hpp"
#include "../../lib/gui/src/waitingScreenLayout.hpp"
#include "../../lib/maps/src/mapLineStyle.hpp"

#include <cassert>
#include <cstring>
#include <vector>

// supportsText() asks the font for whole code points, never for UTF-8 bytes.
static std::vector<uint32_t> codePoints(const char *text) {
  std::vector<uint32_t> found;
  ride_metric_font_selection::everyCodePoint(text, [&](uint32_t codePoint) {
    found.push_back(codePoint);
    return true;
  });
  return found;
}

static void testUtf8CodePoints() {
  using Points = std::vector<uint32_t>;
  assert(codePoints("") == Points{});
  assert(codePoints("Z3") == (Points{'Z', '3'}));
  // Degree sign (2 bytes), bullet (3 bytes), CJK (3 bytes), emoji (4 bytes).
  assert(codePoints("12\xC2\xB0") == (Points{'1', '2', 0xB0}));
  assert(codePoints("a\xE2\x80\xA2" "b") == (Points{'a', 0x2022, 'b'}));
  assert(codePoints("\xE9\x80\x9F\xE5\xBA\xA6") == (Points{0x901F, 0x5EA6}));
  assert(codePoints("\xF0\x9F\x9A\xB2") == (Points{0x1F6B2}));
  // Malformed input never reaches the font as a Latin-1 byte.
  assert(codePoints("\xB0") == (Points{0xFFFD}));
  assert(codePoints("\xC2") == (Points{0xFFFD}));
  assert(codePoints("\xC2" "A") == (Points{0xFFFD, 'A'}));
  assert(codePoints("\xC0\xAF") == (Points{0xFFFD}));  // overlong '/'
  assert(codePoints("\xED\xA0\x80") == (Points{0xFFFD}));  // surrogate
  // A font with ASCII and the degree sign only: the old byte loop accepted
  // "12°" only by asking for U+00C2 and U+00B0; now it asks for U+00B0 alone.
  const auto asciiAndDegree = [](uint32_t codePoint) {
    return (codePoint >= 0x20 && codePoint <= 0x7E) || codePoint == 0xB0;
  };
  assert(ride_metric_font_selection::everyCodePoint("12\xC2\xB0", asciiAndDegree));
  assert(!ride_metric_font_selection::everyCodePoint("\xE9\x80\x9F", asciiAndDegree));
  assert(!ride_metric_font_selection::everyCodePoint("\xC3\xA9", asciiAndDegree));
}

int main() {
  testUtf8CodePoints();
  static_assert(navigation_content_mode::forNavigationState(false) ==
                navigation_content_mode::Mode::FavoriteDestinations);
  static_assert(navigation_content_mode::forNavigationState(true) ==
                navigation_content_mode::Mode::ActiveGuidance);
  static_assert(!navigation_content_mode::showsMapGuidanceOverlay(false));
  static_assert(navigation_content_mode::showsMapGuidanceOverlay(true));
  static_assert(navigation_content_mode::hidesMapGuidanceOverlay(false));
  static_assert(!navigation_content_mode::hidesMapGuidanceOverlay(true));
  static_assert(navigation_content_mode::usesMapGuidanceBirdsEye(true, true));
  static_assert(!navigation_content_mode::usesMapGuidanceBirdsEye(true, false));
  static_assert(!navigation_content_mode::usesMapGuidanceBirdsEye(false, true));
  static_assert(!navigation_content_mode::usesMapGuidanceBirdsEye(false, false));
  static_assert(navigation_content_mode::extrudesMapGuidanceBuildings(
      true, true, true, true));
  static_assert(!navigation_content_mode::extrudesMapGuidanceBuildings(
      false, true, true, true));
  static_assert(!navigation_content_mode::extrudesMapGuidanceBuildings(
      true, false, true, true));
  static_assert(!navigation_content_mode::extrudesMapGuidanceBuildings(
      true, true, false, true));
  static_assert(!navigation_content_mode::extrudesMapGuidanceBuildings(
      true, true, true, false));

  map_tile_transition::State mapTransition;
  assert(!mapTransition.canReveal(false, false));
  mapTransition.begin();
  assert(!mapTransition.canReveal(false, false));
  assert(!mapTransition.canReveal(true, true));
  assert(!mapTransition.canReveal(true, false));
  assert(!mapTransition.canReveal(false, true));
  mapTransition.noteFramePublished();
  assert(!mapTransition.canReveal(true, true));
  assert(!mapTransition.canReveal(true, false));
  assert(!mapTransition.canReveal(false, true));
  assert(mapTransition.canReveal(false, false));
  mapTransition.complete();
  assert(!mapTransition.canReveal(false, false));
  mapTransition.noteFramePublished();
  assert(!mapTransition.canReveal(false, false));
  mapTransition.begin();
  mapTransition.cancel();
  assert(!mapTransition.canReveal(false, false));

#if defined(WAVESHARE_AMOLED_206)
  // Drag preview moves the map canvas by the inverse of mapDragDelta().
  // A finger moving right/down must move the visible map right/down too.
  assert(-gui_layout::mapDragDelta(36) == 36);
  assert(-gui_layout::mapDragDelta(-24) == -24);
  // 2.06-inch full-screen map viewport.
  assert(gui_layout::mapScreenAnchorX(410, 410) == 205);
  assert(gui_layout::mapScreenAnchorY(502, 502) == 251);
  constexpr auto rideLayout = ride_telemetry_layout::makeLayout(410, 502);
  constexpr auto batteryLayout = battery_status_layout::makeLayout(410, 502);
  constexpr auto waitingLayout = waiting_screen_layout::makeLayout(410, 502);
  static_assert(!ride_telemetry_layout::useLargeMetricValueFont(
      rideLayout.screenWidth));
  static_assert(!waitingLayout.round);
#elif defined(WAVESHARE_AMOLED_175)
  // The calibrated CST9217 coordinates now follow the physical finger.
  assert(-gui_layout::mapDragDelta(36) == 36);
  assert(-gui_layout::mapDragDelta(-24) == -24);
  // 1.75-inch full-screen map viewport.
  assert(gui_layout::mapScreenAnchorX(466, 466) == 233);
  assert(gui_layout::mapScreenAnchorY(466, 466) == 233);
  constexpr auto rideLayout = ride_telemetry_layout::makeLayout(466, 466);
  constexpr auto batteryLayout = battery_status_layout::makeLayout(466, 466);
  constexpr auto waitingLayout = waiting_screen_layout::makeLayout(466, 466);
  static_assert(ride_telemetry_layout::useLargeMetricValueFont(
      rideLayout.screenWidth));
  static_assert(waitingLayout.round);
  static_assert(waiting_screen_layout::roundOpaqueContentIsSafe(
      waitingLayout));
  constexpr auto unsafeCompactBrand = [] {
    auto layout = waiting_screen_layout::makeLayout(466, 466);
    layout.compactBrand = {0, 0, 160, 38};
    return layout;
  }();
  constexpr auto unsafeWelcomeHeadline = [] {
    auto layout = waiting_screen_layout::makeLayout(466, 466);
    layout.welcomeHeadline = {0, 0, 320, 48};
    return layout;
  }();
  constexpr auto unsafePairingHeadline = [] {
    auto layout = waiting_screen_layout::makeLayout(466, 466);
    layout.pairingHeadline = {0, 0, 320, 48};
    return layout;
  }();
  static_assert(!waiting_screen_layout::roundOpaqueContentIsSafe(
      unsafeCompactBrand));
  static_assert(!waiting_screen_layout::roundOpaqueContentIsSafe(
      unsafeWelcomeHeadline));
  static_assert(!waiting_screen_layout::roundOpaqueContentIsSafe(
      unsafePairingHeadline));
#endif
  static_assert(waiting_screen_layout::isValid(waitingLayout));
  static_assert(waitingLayout.statusHero.width == 112);
  static_assert(waitingLayout.statusHero.height == 112);
  static_assert(waitingLayout.pairingHeadline.width >=
                waiting_screen_layout::kConfirmCodeTextWidth +
                    waiting_screen_layout::kHeadlineHorizontalMargin);
  static_assert(waitingLayout.statusHeadline.width >=
                waiting_screen_layout::kWaitingForIPhoneTextWidth +
                    waiting_screen_layout::kHeadlineHorizontalMargin);
  static_assert(waitingLayout.qr.width == 165);
  static_assert(waitingLayout.qr.height == 165);
  static_assert(batteryLayout.topMargin == batteryLayout.bottomMargin);
  assert(batteryLayout.deviceY == batteryLayout.topMargin);
  assert(batteryLayout.phoneY + batteryLayout.diameter +
             batteryLayout.bottomMargin ==
         rideLayout.screenHeight);
  assert(batteryLayout.gap >= 16);
  assert(batteryLayout.gap <= 36);
  static_assert(destination_picker_layout::rowHeightForText(54) == 88);
  static_assert(destination_picker_layout::rowHeightForText(108) == 116);
  static_assert(destination_picker_layout::bottomPadding(466, 466, 3) ==
                186);
  static_assert(destination_picker_layout::bottomPadding(410, 502, 3) == 4);
  static_assert(destination_picker_layout::fullScreenInset(466, 466) == 52);
  static_assert(destination_picker_layout::fullScreenInset(410, 502) == 16);
  static_assert(!destination_picker_layout::needsScrolling(88 * 3, 3, 280));
  static_assert(destination_picker_layout::needsScrolling(116 * 3, 3, 280));
  static_assert(map_line_style::displayColor(1, 0xF567, 7, false) ==
                0xF567);
  static_assert(map_line_style::displayColor(1, 0xF567, 7, true) ==
                map_line_style::kWhiteRgb565);
  static_assert(map_line_style::displayColor(10, 0xFFF1, 3, true) ==
                map_line_style::kWhiteRgb565);
  static_assert(map_line_style::displayColor(51, 0xF567, 3, true) ==
                0xF567);
  static_assert(map_line_style::displayColor(0, 0xF567, 5, true) ==
                map_line_style::kWhiteRgb565);
  static_assert(map_line_style::displayColor(0, 0xA6DE, 2, true) ==
                0xA6DE);
  static_assert(map_line_style::displayColor(52, 0xFA45, 1, false) ==
                map_line_style::kWhiteRgb565);
  static_assert(map_line_style::displayColor(53, 0xFA45, 1, true) ==
                map_line_style::kWhiteRgb565);
  static_assert(map_line_style::displayColor(0, 0xFA45, 1, true) ==
                map_line_style::kWhiteRgb565);
  static_assert(map_line_style::displayColor(210, 0xFA45, 1, false) ==
                0xFA45);
  static_assert(ride_telemetry_layout::isValid(rideLayout));
  assert(rideLayout.metrics.size() == 6);
  assert(rideLayout.heroUnit.bottom() == rideLayout.metrics[0].y);
  assert(rideLayout.metrics[0].right() <= rideLayout.metrics[1].x);
  for (std::size_t row = 0; row + 1 < 3; ++row) {
    assert(rideLayout.metrics[(row + 1) * 2].y -
               rideLayout.metrics[row * 2].bottom() ==
           ride_telemetry_layout::kMetricRowGap);
  }
  for (const auto &metric : rideLayout.metrics) {
    assert(ride_telemetry_layout::fits(
        metric, rideLayout.screenWidth, rideLayout.screenHeight));
  }
  constexpr auto workoutMetrics =
      ride_telemetry_layout::makeMetricPlacement(
          rideLayout,
          ride_telemetry_layout::MetricLayoutMode::Workout);
  static_assert(workoutMetrics.showWorkoutOnlyMetrics);
  static_assert(workoutMetrics.showBottomMetrics);
  static_assert(!workoutMetrics.showStartWorkoutButton);
  static_assert(workoutMetrics.heartRate.x == rideLayout.metrics[0].x);
  static_assert(workoutMetrics.heartRateZone.x == rideLayout.metrics[1].x);
  static_assert(workoutMetrics.distance.y == rideLayout.metrics[2].y);
  static_assert(workoutMetrics.elapsed.y == rideLayout.metrics[3].y);
  constexpr auto navigationMetrics =
      ride_telemetry_layout::makeMetricPlacement(
          rideLayout,
          ride_telemetry_layout::MetricLayoutMode::NavigationOnly);
  static_assert(!navigationMetrics.showWorkoutOnlyMetrics);
  static_assert(navigationMetrics.showBottomMetrics);
  static_assert(navigationMetrics.showStartWorkoutButton);
  static_assert(navigationMetrics.distance.x == rideLayout.metrics[0].x);
  static_assert(navigationMetrics.distance.y == rideLayout.metrics[0].y);
  static_assert(navigationMetrics.elapsed.x == rideLayout.metrics[1].x);
  static_assert(navigationMetrics.elapsed.y == rideLayout.metrics[1].y);
  static_assert(navigationMetrics.bottomLeft.y == rideLayout.metrics[2].y);
  static_assert(navigationMetrics.bottomRight.y == rideLayout.metrics[3].y);
  static_assert(navigationMetrics.bottomLeft.y -
                    navigationMetrics.distance.bottom() ==
                ride_telemetry_layout::kMetricRowGap);
  static_assert(navigationMetrics.startWorkoutButton.y -
                    navigationMetrics.bottomLeft.bottom() >=
                ride_telemetry_layout::kStartWorkoutButtonGap);
  static_assert(navigationMetrics.startWorkoutButton.height == 68);
  static_assert(navigationMetrics.startWorkoutHitTarget.width ==
                rideLayout.screenWidth);
  static_assert(navigationMetrics.startWorkoutHitTarget.height ==
                navigationMetrics.startWorkoutButton.height * 2);
  static_assert(navigationMetrics.startWorkoutHitTarget.x <=
                navigationMetrics.startWorkoutButton.x);
  static_assert(navigationMetrics.startWorkoutHitTarget.y <=
                navigationMetrics.startWorkoutButton.y);
  static_assert(navigationMetrics.startWorkoutHitTarget.right() >=
                navigationMetrics.startWorkoutButton.right());
  static_assert(navigationMetrics.startWorkoutHitTarget.bottom() >=
                navigationMetrics.startWorkoutButton.bottom());
  constexpr auto idleMetrics =
      ride_telemetry_layout::makeMetricPlacement(
          rideLayout, ride_telemetry_layout::MetricLayoutMode::Idle);
  static_assert(!idleMetrics.showWorkoutOnlyMetrics);
  static_assert(!idleMetrics.showBottomMetrics);
  static_assert(idleMetrics.showStartWorkoutButton);
  static_assert(idleMetrics.distance.y == rideLayout.metrics[0].y);
  static_assert(idleMetrics.elapsed.y == rideLayout.metrics[1].y);
  static_assert(idleMetrics.startWorkoutButton.y -
                    idleMetrics.distance.bottom() >=
                ride_telemetry_layout::kStartWorkoutButtonGap);
#if defined(WAVESHARE_AMOLED_206)
  static_assert(idleMetrics.startWorkoutButton.y -
                    idleMetrics.distance.bottom() ==
                ride_telemetry_layout::kStartWorkoutButtonGap);
#else
  static_assert(idleMetrics.startWorkoutButton.y <=
                navigationMetrics.startWorkoutButton.y);
  static_assert(idleMetrics.startWorkoutButton.bottom() ==
                rideLayout.screenHeight -
                    ride_telemetry_layout::kRoundStartWorkoutButtonBottomInset);
  static_assert(idleMetrics.startWorkoutButton.x ==
                ride_telemetry_layout::
                    kRoundStartWorkoutButtonHorizontalInset);
  static_assert(idleMetrics.startWorkoutButton.width == 314);
  static_assert(idleMetrics.startWorkoutButton.y == 294);
  static_assert(idleMetrics.startWorkoutHitTarget.x == 0);
  static_assert(idleMetrics.startWorkoutHitTarget.y == 260);
  static_assert(idleMetrics.startWorkoutHitTarget.width == 466);
  static_assert(idleMetrics.startWorkoutHitTarget.height == 136);
  static_assert(idleMetrics.startWorkoutHitTarget.x <=
                idleMetrics.startWorkoutButton.x);
  static_assert(idleMetrics.startWorkoutHitTarget.y <=
                idleMetrics.startWorkoutButton.y);
  static_assert(idleMetrics.startWorkoutHitTarget.right() >=
                idleMetrics.startWorkoutButton.right());
  static_assert(idleMetrics.startWorkoutHitTarget.bottom() >=
                idleMetrics.startWorkoutButton.bottom());
  static_assert(ride_telemetry_layout::kRoundStartWorkoutIconSize == 34);
#endif
  static_assert(ride_telemetry_layout::fits(
      navigationMetrics.startWorkoutButton, rideLayout.screenWidth,
      rideLayout.screenHeight));
  static_assert(ride_telemetry_layout::fits(
      idleMetrics.startWorkoutButton, rideLayout.screenWidth,
      rideLayout.screenHeight));
  static_assert(ride_telemetry_layout::fits(
      navigationMetrics.startWorkoutHitTarget, rideLayout.screenWidth,
      rideLayout.screenHeight));
  static_assert(ride_telemetry_layout::fits(
      idleMetrics.startWorkoutHitTarget, rideLayout.screenWidth,
      rideLayout.screenHeight));
  constexpr int32_t representativeHeartRateTextWidth = 100;
  const auto unavailableHeartRate =
      ride_telemetry_layout::makeHeartRatePresentation(
          rideLayout.metrics[0], rideLayout.screenWidth, false);
  assert(!unavailableHeartRate.showHeart);
#if defined(WAVESHARE_AMOLED_206)
  assert(unavailableHeartRate.fontTier ==
         ride_telemetry_layout::MetricValueFontTier::RegularCompact);
#else
  assert(unavailableHeartRate.fontTier ==
         ride_telemetry_layout::MetricValueFontTier::RegularLarge);
#endif
  for (bool available : {true, true, true, false, true}) {
    const auto presentation =
        ride_telemetry_layout::makeHeartRatePresentation(
            rideLayout.metrics[0], rideLayout.screenWidth, available);
    assert(presentation.showHeart == available);
    assert(presentation.fontTier == unavailableHeartRate.fontTier);
    assert(presentation.maximumValueWidth ==
           unavailableHeartRate.maximumValueWidth);
    assert(presentation.fontSelectionWidth ==
           unavailableHeartRate.fontSelectionWidth);
    assert(presentation.unavailableValue.x == rideLayout.metrics[0].x);
    assert(presentation.unavailableValue.width ==
           rideLayout.metrics[0].width);
  }
  const auto heartRate = ride_telemetry_layout::makeHeartRateValueLayout(
      rideLayout.metrics[0], rideLayout.screenWidth,
      representativeHeartRateTextWidth);
  assert(heartRate.value.x >= rideLayout.metrics[0].x);
  assert(heartRate.value.y >= rideLayout.metrics[0].y +
                                  ride_telemetry_layout::kMetricValueOffsetY);
  assert(heartRate.value.right() + heartRate.gap == heartRate.heart.x);
  assert(heartRate.heart.right() <= rideLayout.metrics[0].right());
  assert(heartRate.heart.bottom() <= rideLayout.metrics[0].bottom());
  assert(heartRate.heart.width ==
         ride_telemetry_layout::heartRateHeartSize(rideLayout.screenWidth));
  assert(heartRate.value.width == representativeHeartRateTextWidth);
  const std::array<ride_metric_font_selection::Candidate, 3>
      ordinaryHeartRateCandidates = {{{100, true}, {90, true}, {80, true}}};
  for (int heartRateBpm : {157, 158, 158, 159}) {
    (void)heartRateBpm;
    assert(ride_metric_font_selection::firstFittingIndex(
               ordinaryHeartRateCandidates,
               unavailableHeartRate.fontSelectionWidth) == 0);
  }
#if defined(WAVESHARE_AMOLED_206)
  const std::array<ride_metric_font_selection::Candidate, 4>
      maximumAcceptedHeartRateCandidates =
          {{{126, true}, {114, true}, {72, true}, {54, true}}};
#else
  const std::array<ride_metric_font_selection::Candidate, 7>
      maximumAcceptedHeartRateCandidates = {{{198, true}, {168, true},
                                              {145, true}, {126, true},
                                              {114, true}, {72, true},
                                              {54, true}}};
#endif
  const std::size_t maximumAcceptedHeartRateFont =
      ride_metric_font_selection::firstFittingIndex(
          maximumAcceptedHeartRateCandidates,
          unavailableHeartRate.fontSelectionWidth);
#if defined(WAVESHARE_AMOLED_206)
  assert(maximumAcceptedHeartRateFont == 0);
#else
  assert(maximumAcceptedHeartRateFont == 2);
#endif
  assert(maximumAcceptedHeartRateCandidates[maximumAcceptedHeartRateFont]
             .width <= unavailableHeartRate.fontSelectionWidth);
  const auto maximumHeartRateLayout =
      ride_telemetry_layout::makeHeartRateValueLayout(
          rideLayout.metrics[0], rideLayout.screenWidth,
          maximumAcceptedHeartRateCandidates[maximumAcceptedHeartRateFont]
              .width);
  assert(maximumHeartRateLayout.value.right() +
             maximumHeartRateLayout.gap ==
         maximumHeartRateLayout.heart.x);
  assert(maximumHeartRateLayout.heart.right() <=
         rideLayout.metrics[0].right());
  using ride_telemetry_layout::ZoneUpdateAction;
  int8_t displayedZone = -2;
  auto zonePresentation = ride_telemetry_layout::makeZonePresentation(
      rideLayout.metrics[1], rideLayout.screenWidth, displayedZone, -1);
  assert(zonePresentation.update.action == ZoneUpdateAction::Hide);
  assert(!zonePresentation.heartVisible);
  assert(!zonePresentation.labelVisible);
  for (bool visible : zonePresentation.segmentVisible) {
    assert(!visible);
  }
  displayedZone = zonePresentation.update.zoneIndex;
  for (int8_t nextZone : {int8_t{0}, int8_t{0}, int8_t{4}, int8_t{-1}}) {
    zonePresentation = ride_telemetry_layout::makeZonePresentation(
        rideLayout.metrics[1], rideLayout.screenWidth, displayedZone,
        nextZone);
    if (nextZone == displayedZone) {
      assert(zonePresentation.update.action == ZoneUpdateAction::None);
      continue;
    }
    if (nextZone < 0) {
      assert(zonePresentation.update.action == ZoneUpdateAction::Hide);
      assert(!zonePresentation.heartVisible);
      assert(!zonePresentation.labelVisible);
      for (bool visible : zonePresentation.segmentVisible) {
        assert(!visible);
      }
    } else {
      assert(zonePresentation.update.action == ZoneUpdateAction::Show);
      assert(zonePresentation.heartVisible);
      assert(zonePresentation.labelVisible);
      assert(zonePresentation.labelZoneNumber == nextZone + 1);
      const char expectedLabel[] = {'Z', 'O', 'N', 'E', ' ',
                                    static_cast<char>('1' + nextZone), '\0'};
      assert(std::strcmp(zonePresentation.labelText.data(), expectedLabel) == 0);
      assert(zonePresentation.foregroundColor ==
             ride_telemetry_layout::zoneForegroundColorHex(nextZone));
      for (std::size_t index = 0;
           index < ride_telemetry_layout::kHeartRateZoneCount; ++index) {
        assert(zonePresentation.segmentVisible[index]);
        assert(zonePresentation.segmentColors[index] ==
               ride_telemetry_layout::zoneColorHex(
                   index, index == static_cast<std::size_t>(nextZone)));
      }
      assert(zonePresentation.segments[nextZone].width >
             zonePresentation.segments[(nextZone + 1) % 5].width);
      assert(zonePresentation.heart.x >=
             zonePresentation.segments[nextZone].x);
      assert(zonePresentation.label.right() <=
             zonePresentation.segments[nextZone].right());
    }
    displayedZone = zonePresentation.update.zoneIndex;
  }
  for (std::size_t activeIndex = 0;
       activeIndex < ride_telemetry_layout::kHeartRateZoneCount;
       ++activeIndex) {
    const auto zoneStrip = ride_telemetry_layout::makeZoneStripLayout(
        rideLayout.metrics[1], rideLayout.screenWidth, activeIndex);
    assert(ride_telemetry_layout::zoneColorHex(activeIndex, true) !=
           ride_telemetry_layout::zoneColorHex(activeIndex, false));
    assert(ride_telemetry_layout::zoneForegroundColorHex(activeIndex) ==
           (activeIndex == 2 || activeIndex == 3 ? 0x000000U : 0xFFFFFFU));
    assert(zoneStrip.bounds.x == rideLayout.metrics[1].x);
    assert(zoneStrip.bounds.right() == rideLayout.metrics[1].right());
    assert(zoneStrip.bounds.y >= rideLayout.metrics[1].y +
                                     ride_telemetry_layout::kMetricValueOffsetY);
    assert(zoneStrip.bounds.bottom() <= rideLayout.metrics[1].bottom());
    assert(zoneStrip.segments.front().x == zoneStrip.bounds.x);
    assert(zoneStrip.segments[ride_telemetry_layout::kHeartRateZoneCount - 1].right() == zoneStrip.bounds.right());
    for (std::size_t index = 0; index < ride_telemetry_layout::kHeartRateZoneCount; ++index) {
      const auto &segment = zoneStrip.segments[index];
      assert(segment.y == zoneStrip.bounds.y);
      assert(segment.height == zoneStrip.bounds.height);
      assert(segment.width > 0);
      if (index == activeIndex) {
        assert(segment.width >
               zoneStrip.segments[(index + 1) %
                                  ride_telemetry_layout::kHeartRateZoneCount]
                   .width);
        assert(zoneStrip.heart.x >= segment.x);
        assert(zoneStrip.label.right() <= segment.right());
        assert(zoneStrip.label.width >= 58);
      }
      if (index + 1 < ride_telemetry_layout::kHeartRateZoneCount) {
        assert(segment.right() + ride_telemetry_layout::kZoneStripGap ==
               zoneStrip.segments[index + 1].x);
      }
    }
  }

  {
    // Navigation screen: the instruction is drawn in the largest font whose
    // wrapped text ends above the distance and, on the round panel, has every
    // line inside it. Line heights of Montserrat 48, 38, 32 and 24.
    namespace nav = navigation_instruction_layout;
    using nav::Candidate;
    static constexpr std::array<int32_t, 4> lineHeight{50, 39, 35, 27};
    static_assert(nav::distanceTop(466, 50) == 246);
    static_assert(nav::availableHeight(466, 50) == 170);
    static_assert(nav::availableHeight(502, 50) == 188);
    constexpr int32_t screenHeight = board::display::height;
    constexpr int32_t available =
        nav::availableHeight(screenHeight, lineHeight[0]);
    // Each font at the label's width, then at the round panel's.
    const auto candidates = [](int32_t lines48, int32_t lines38,
                               int32_t lines32, int32_t lines24,
                               bool fullWidthInside = true) {
      return std::array<Candidate, 8>{
          Candidate{lines48 * lineHeight[0], fullWidthInside},
          Candidate{(lines48 + 1) * lineHeight[0], true},
          Candidate{lines38 * lineHeight[1], fullWidthInside},
          Candidate{(lines38 + 1) * lineHeight[1], true},
          Candidate{lines32 * lineHeight[2], fullWidthInside},
          Candidate{(lines32 + 1) * lineHeight[2], true},
          Candidate{lines24 * lineHeight[3], fullWidthInside},
          Candidate{(lines24 + 1) * lineHeight[3], true}};
    };

    // Up to three lines stay in the largest font, as they always were.
    assert(nav::candidateIndex(candidates(1, 1, 1, 1), available) == 0);
    assert(nav::candidateIndex(candidates(3, 3, 3, 2), available) == 0);
    // "Turn right / Rua Antonio / Maria Cardoso." was four lines with "onto" in
    // the largest font. From y 72 they ended at y 272, inside the distance
    // (y 246 to 296 on the 1.75).
    assert(nav::kInstructionTop + 4 * lineHeight[0] >
           nav::distanceTop(screenHeight, lineHeight[0]));
    assert(nav::candidateIndex(candidates(4, 4, 3, 3), available) == 2);
    assert(nav::candidateIndex(candidates(6, 5, 4, 4), available) == 4);
    assert(nav::candidateIndex(candidates(7, 6, 6, 5), available) == 6);
    // A line outside the round panel: the same font wrapped narrower when
    // that still ends above the distance, else the next font.
    assert(nav::candidateIndex(candidates(1, 1, 1, 1, false), available) == 1);
    assert(nav::candidateIndex(candidates(2, 2, 2, 2, false), available) == 1);
    assert(nav::candidateIndex(candidates(3, 3, 3, 3, false), available) == 3);
    assert(nav::candidateIndex(candidates(4, 4, 4, 4, false), available) ==
           (screenHeight == 502 ? 5 : 7));
    // A way that splits a word is passed over while another fits: "Kurfuer-
    // stendamm 21" is wider than the round panel's first line in 48, so 48
    // at the narrow width would split it; 38 at the label's width keeps it.
    {
      auto splitAtNarrow = candidates(1, 1, 1, 1, false);
      splitAtNarrow[1].wholeWords = false;
      splitAtNarrow[2].insideScreen = true; // narrower in 38
      assert(nav::candidateIndex(splitAtNarrow, available) == 2);
      // When every way splits a word, the first that fits is still used.
      for (Candidate &candidate : splitAtNarrow) {
        candidate.wholeWords = false;
      }
      assert(nav::candidateIndex(splitAtNarrow, available) == 1);
    }
    static constexpr const char *kBreakChars = " ,.;:-_)]}";
    static_assert(nav::splitsWord('a', 'm', kBreakChars));
    static_assert(nav::splitsWord('2', '1', kBreakChars));
    static_assert(!nav::splitsWord(' ', 'r', kBreakChars));
    static_assert(!nav::splitsWord('t', ' ', kBreakChars));
    static_assert(!nav::splitsWord('-', 'd', kBreakChars));
    static_assert(!nav::splitsWord('\n', 'o', kBreakChars));
    static_assert(!nav::splitsWord('.', '\0', kBreakChars));
    static_assert(!nav::splitsWord('d', '\0', kBreakChars));
    // Nothing fits: the last one, cut to whole lines.
    assert(nav::candidateIndex(candidates(12, 10, 9, 8), available) == 7);
    assert(nav::candidateIndex(candidates(12, 10, 9, 8, false), available) ==
           7);
    assert(nav::clippedHeight(available, lineHeight[3]) == 6 * lineHeight[3]);
    assert(nav::clippedHeight(available, lineHeight[3]) <= available);
    assert(nav::clippedHeight(20, lineHeight[3]) == 20);
    assert(nav::clippedHeight(-5, lineHeight[3]) == 0);
    assert(nav::clippedHeight(available, 0) == available);

    // The text is centred in the space above the distance: one line of the
    // largest font sits at y 132 on the 1.75 (y 141 on the 2.06), not at the
    // top. A text that fills the space, or is cut, starts at the top.
    static_assert(nav::centredTop(170, 50) == 132);
    static_assert(nav::centredTop(188, 50) == 141);
    static_assert(nav::centredTop(170, 39) == 137);
    static_assert(nav::centredTop(170, 100) == 107);
    static_assert(nav::centredTop(170, 170) == nav::kInstructionTop);
    static_assert(nav::centredTop(170, 200) == nav::kInstructionTop);

    // Every text that fits some font ends above the distance with the gap,
    // and as much space is left above it as below.
    for (int32_t lines = 1; lines <= 6; ++lines) {
      for (const bool inside : {true, false}) {
        const auto wrapped = candidates(lines, lines, lines, lines, inside);
        const std::size_t index = nav::candidateIndex(wrapped, available);
        if (wrapped[index].height > available) {
          assert(index == wrapped.size() - 1);
          continue;
        }
        assert(wrapped[index].insideScreen);
        const int32_t top = nav::centredTop(available, wrapped[index].height);
        const int32_t bottom = top + wrapped[index].height;
        assert(top >= nav::kInstructionTop);
        assert(bottom + nav::kGapAboveDistance <=
               nav::distanceTop(screenHeight, lineHeight[0]));
        const int32_t below =
            nav::kInstructionTop + available - bottom;
        assert(below - (top - nav::kInstructionTop) >= 0 &&
               below - (top - nav::kInstructionTop) <= 1);
      }
    }
    assert(available / lineHeight[0] == 3);
    assert(available / lineHeight[1] == 4);
    assert(available / lineHeight[2] == (screenHeight == 502 ? 5 : 4));
    assert(available / lineHeight[3] == 6);

    // The round 466 px panel: how wide it is at a row, and the widest line
    // it shows at the instruction's first line in each font.
    static_assert(nav::chordWidth(466, 233) == 466);
    static_assert(nav::chordWidth(466, 0) == 0);
    static_assert(nav::chordWidth(466, 466) == 0);
    static_assert(nav::chordWidth(466, -3) == 0);
    static_assert(nav::chordWidth(466, 88) == 364);
    static_assert(nav::chordWidth(466, 88) == nav::chordWidth(466, 466 - 88));
    static_assert(nav::roundLineWidth(466, nav::kInstructionTop, 50) == 362);
    static_assert(nav::roundLineWidth(466, nav::kInstructionTop, 39) == 357);
    static_assert(nav::roundLineWidth(466, nav::kInstructionTop, 35) == 354);
    static_assert(nav::roundLineWidth(466, nav::kInstructionTop, 27) == 351);
    static_assert(nav::roundLineWidth(466, 0, 0) == 0);
    // Each line down to the distance has at least the first line's width, so
    // a text wrapped at that width is inside the panel.
    for (const int32_t height : lineHeight) {
      const int32_t first =
          nav::roundLineWidth(466, nav::kInstructionTop, height);
      for (int32_t top = nav::kInstructionTop;
           top + height <= nav::distanceTop(466, lineHeight[0]);
           top += height) {
        assert(nav::roundLineWidth(466, top, height) >= first);
      }
    }
    // "Make a U-turn." is 360 px in the largest font and stays one line;
    // "Turn sharp right" is 395 px and lost its end letters' corners.
    static_assert(360 <= nav::roundLineWidth(466, nav::kInstructionTop, 50));
    static_assert(395 > nav::roundLineWidth(466, nav::kInstructionTop, 50));
    // Centred lower down, the panel is wider: one line of the largest font
    // may be 431 px ("Head northeast." is 393 px), two lines 408 px, and
    // "Kurfuerstendamm 21" (404 px in Montserrat 38) is one line of 38.
    static_assert(nav::roundLineWidth(466, nav::centredTop(170, 50), 50) ==
                  431);
    static_assert(nav::roundLineWidth(466, nav::centredTop(170, 100), 50) ==
                  408);
    static_assert(nav::roundLineWidth(466, nav::centredTop(170, 39), 39) ==
                  433);
    // A centred text's first line is never narrower than at the top.
    for (std::size_t font = 0; font < lineHeight.size(); ++font) {
      for (int32_t lines = 1; lines * lineHeight[font] <= 170; ++lines) {
        const int32_t top = nav::centredTop(170, lines * lineHeight[font]);
        assert(nav::roundLineWidth(466, top, lineHeight[font]) >=
               nav::roundLineWidth(466, nav::kInstructionTop, lineHeight[font]));
      }
    }
  }

  {
    // Map + Navigation's street line, above the arrow and the distance.
    namespace guide = map_guidance_layout;
    namespace nav = navigation_instruction_layout;
    // The phone sends the action and the street as two parts
    // (navigation_instruction_packet.hpp); the line is the street, or the
    // whole action when the turn names none.
    const auto streetIs = [](const char *action, const char *street,
                             const char *expected, std::size_t size = 128) {
      char buffer[128];
      guide::streetText(action, street, buffer, size);
      return std::strcmp(buffer, expected) == 0;
    };
    assert(streetIs("Turn left", "Kurfuerstendamm", "Kurfuerstendamm"));
    assert(streetIs("Turn left", "Strasse des 17. Juni.",
                    "Strasse des 17. Juni"));
    assert(streetIs("At the roundabout, take the 2nd exit", "Sheikh Zayed Road",
                    "Sheikh Zayed Road"));
    assert(streetIs("Keep right", "the ramp onto A 100",
                    "the ramp onto A 100"));
    assert(streetIs("Continue on Unter den Linden.", "",
                    "Continue on Unter den Linden"));
    assert(streetIs("Links abbiegen", "Kurfürstendamm", "Kurfürstendamm"));
    assert(streetIs("Links abbiegen auf Kurfuerstendamm", nullptr,
                    "Links abbiegen auf Kurfuerstendamm"));
    assert(streetIs("  Make a U-turn. ", "", "Make a U-turn"));
    // A street of only a full stop names nothing: the action is shown.
    assert(streetIs("Turn left", " . ", "Turn left"));
    assert(streetIs("Turn right", "", "Turn right"));
    assert(streetIs("", "", ""));
    assert(streetIs(nullptr, nullptr, ""));
    assert(streetIs("Turn left", "Kurfuerstendamm", "Kurf", 5));
    // A cut never splits a letter: "Kurfü" would need six bytes.
    assert(streetIs("Turn left", "Kurfürstendamm", "Kurf", 6));
    assert(streetIs("Turn left", "Kurfürstendamm", "Kurfü", 7));
    char untouched[2] = "x";
    guide::streetText("Turn right", "", untouched, 0);
    assert(untouched[0] == 'x');

    // A Montserrat 32 line (35 px) at the overlay's top edge grows it by 32
    // px: the line and the gap less the top padding it replaces, rounded up
    // to even. The arrow and the distance, moved down by half of it, keep
    // their place.
    static_assert(guide::streetBandHeight(35) == 32);
    static_assert(guide::streetBandHeight(36) == 32);
    static_assert(guide::streetBandHeight(27) == 24);
    static_assert(guide::baseOverlayHeight(466, 6) == 155);
    static_assert(guide::overlayHeight(466, 35, 6) == 187);
    static_assert(guide::overlayHeight(502, 35, 6) == 199);
    // The arrow's centre is the same row with and without the street band:
    // the arrow and the distance keep their pixels.
    static_assert(guide::arrowCentreRow(466, 187, 32) == 388);
    static_assert(guide::arrowCentreRow(466, 155, 0) == 388);
    static_assert(guide::arrowCentreRow(502, 199, 32) == 418);
    static_assert(guide::arrowCentreRow(502, 167, 0) == 418);
    // How far the arrow reaches above its centre (navup.c's pixels at half
    // opacity or more).
    static_assert(guide::arrowReachAbove(0) == 41);
    static_assert(guide::arrowReachAbove(900) == 24);
    static_assert(guide::arrowReachAbove(-900) == 24);
    static_assert(guide::arrowReachAbove(1800) == 38);
    // Size 6 is the overlay as it was: zoom 384, arrow at 76 px and distance
    // at 212 px inside the padding, 205 px wide.
    static_assert(guide::arrowZoom(466, 6) == 384);
    static_assert(guide::arrowZoom(240, 6) == 192);
    static_assert(guide::arrowOffsetX(466, 6) == 76);
    static_assert(guide::distanceOffsetX(466, 6) == 212);
    static_assert(guide::scaled(guide::kDistanceWidth, 6) == 205);
    // Size 5 is the default, also for a size out of range.
    static_assert(guide::kDefaultSize == 5);
    static_assert(guide::sizeIndex(0) == 4 && guide::sizeIndex(7) == 4);
    // Smaller sizes: lower overlays, smaller arrows, all towards the middle.
    constexpr int32_t kBase466[6] = {62, 74, 90, 109, 130, 155};
    for (uint8_t size = 1; size <= 6; ++size) {
      assert(guide::baseOverlayHeight(466, size) == kBase466[size - 1]);
      if (size > 1) {
        assert(guide::baseOverlayHeight(466, size - 1) <
               guide::baseOverlayHeight(466, size));
        assert(guide::arrowZoom(466, size - 1) < guide::arrowZoom(466, size));
        assert(guide::kDistanceFontPixels[size - 2] <
               guide::kDistanceFontPixels[size - 1]);
        assert(guide::kStreetFontPixels[size - 2] <=
               guide::kStreetFontPixels[size - 1]);
        assert(guide::arrowOffsetX(466, size - 1) >
               guide::arrowOffsetX(466, size));
      }
    }
    static_assert(guide::arrowZoom(466, 1) == 154);

    // The street line is centred halfway between the overlay's top and the
    // arrow's top as turned, so it has black above it and ends above the
    // arrow's tip, in both fonts of every size, for every turn.
    const auto lineHeight = [](int32_t pixels) {
      switch (pixels) {
      case 12: return 15;
      case 14: return 16;
      case 16: return 18;
      case 18: return 21;
      case 24: return 27;
      case 32: return 35;
      default: return 0;
      }
    };
    for (const int32_t screenHeight : {466, 502}) {
      for (uint8_t size = 1; size <= 6; ++size) {
        const std::size_t index = guide::sizeIndex(size);
        const int32_t band = guide::streetBandHeight(
            lineHeight(guide::kStreetFontPixels[index]));
        const int32_t height =
            guide::overlayHeight(screenHeight,
                                 lineHeight(guide::kStreetFontPixels[index]),
                                 size);
        const int32_t overlayTop = screenHeight - height;
        // The arrow and the distance sit on the same row without the band.
        assert(guide::arrowCentreRow(screenHeight, height, band) ==
               guide::arrowCentreRow(
                   screenHeight, guide::baseOverlayHeight(screenHeight, size),
                   0));
        for (const int32_t angle : {0, 900, -900, 1800}) {
          const int32_t arrowTop = guide::arrowTopRow(
              screenHeight, height, band, guide::arrowZoom(screenHeight, size),
              angle);
          assert(arrowTop > overlayTop);
          for (const int32_t pixels : {guide::kStreetFontPixels[index],
                                       guide::kSmallStreetFontPixels[index]}) {
            const int32_t line = lineHeight(pixels);
            const int32_t top = guide::streetTopRow(overlayTop, arrowTop, line);
            assert(top > overlayTop);
            assert(top + line <= arrowTop);
            // Centred: the space above and below differ by at most a pixel.
            const int32_t above = top - overlayTop;
            const int32_t below = arrowTop - (top + line);
            assert(above - below >= -1 && above - below <= 1);
          }
        }
      }
      // The rider's arrow while moving, at its default size (96 px) in the
      // course-up 3D view, reached 73 px below mid-screen on the 1.75 board
      // (rows 217-306 of 466, at 1.2 and 7 m/s, including when it turned a
      // little against the map). At the default size the panel, street line
      // included, begins below it; so does size 6 without the street line.
      // Size 6 with the street line reaches into it, which is why it is not
      // the default.
      constexpr int32_t kMovingArrowBelowMiddle = 73;
      const int32_t arrowBottom = screenHeight / 2 + kMovingArrowBelowMiddle;
      const std::size_t defaultIndex = guide::sizeIndex(guide::kDefaultSize);
      assert(screenHeight -
                 guide::overlayHeight(
                     screenHeight,
                     lineHeight(guide::kStreetFontPixels[defaultIndex]),
                     guide::kDefaultSize) >
             arrowBottom);
      assert(screenHeight - guide::baseOverlayHeight(screenHeight, 6) >
             arrowBottom);
      assert(screenHeight - guide::overlayHeight(screenHeight, 35, 6) <=
             arrowBottom);
    }
    // Size 6 with the street, arrow ahead: the line (Montserrat 32) starts 6
    // px below the overlay's top instead of at it; for a turn, 19 px. The
    // round panel narrows below its middle, so the line has 430 and 418 px
    // there instead of 434 at the top.
    static_assert(guide::arrowTopRow(466, 187, 32, 384, 0) == 326);
    static_assert(guide::streetTopRow(279, 326, 35) == 285);
    static_assert(guide::arrowTopRow(466, 187, 32, 384, -900) == 352);
    static_assert(guide::streetTopRow(279, 352, 35) == 298);
    static_assert(nav::roundLineWidth(466, 285, 35) == 430);
    static_assert(nav::roundLineWidth(466, 298, 35) == 418);
    // On the round panel the smaller sizes keep the arrow's tip, tail and
    // sides, as turned, inside the circle (size 6 is the original layout).
    for (uint8_t size = 1; size <= 5; ++size) {
      const int32_t height = guide::baseOverlayHeight(466, size);
      const int32_t zoom = guide::arrowZoom(466, size);
      const int32_t centreX = guide::arrowOffsetX(466, size) +
                              guide::kOverlayPadding + guide::kArrowPivot;
      const int32_t centreY = guide::arrowCentreRow(466, height, 0);
      const int32_t reach[4] = {
          guide::kArrowPivot - guide::kArrowFirstRow,      // up
          guide::kArrowLastColumn + 1 - guide::kArrowPivot, // right
          guide::kArrowLastRow + 1 - guide::kArrowPivot,   // down
          guide::kArrowPivot - guide::kArrowFirstColumn,   // left
      };
      for (int turn = 0; turn < 4; ++turn) {
        for (int side = 0; side < 4; ++side) {
          const int32_t distance = reach[(side + 4 - turn) % 4] * zoom / 256;
          const int64_t dx = centreX - 233 +
                             (side == 1 ? distance : side == 3 ? -distance : 0);
          const int64_t dy = centreY - 233 +
                             (side == 2 ? distance : side == 0 ? -distance : 0);
          assert(dx * dx + dy * dy <= 233LL * 233LL);
        }
      }
    }
  }
  return 0;
}
