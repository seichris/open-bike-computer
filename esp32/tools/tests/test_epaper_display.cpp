#define WAVESHARE_EPAPER_397 1
#include "../../include/board_traits.hpp"
#include "../../lib/epaper_display/epaper_raster.hpp"
#include "../../lib/epaper_display/epaper_policy.hpp"
#include "../../lib/epaper_display/frame_mailbox.hpp"
#include "../../lib/epaper_display/ssd1677.hpp"
#include "../../lib/waveshare_board/shtc3_protocol.hpp"
#include "../../lib/board_input/button_policy.hpp"
#include "../../lib/ble_navigation/ownership_button_policy.hpp"
#include "../../lib/ble_navigation/device_capabilities_protocol.hpp"
#include "../../lib/ble_navigation/map_profile_protocol.hpp"
#include "../../lib/gui/src/waitingScreenLayout.hpp"
#include "../../lib/gui/src/preConnectionPresentation.hpp"
#include "../../lib/ble_navigation/screen_configuration.hpp"
#include <cassert>
#include <cstring>
#include <array>
#include <vector>
#include <iostream>

struct FakeTransport {
  bool waveform = true;
  unsigned resets = 0, completedWaveforms = 0;
  uint8_t command = 0;
  std::vector<uint8_t> commands;
  std::array<std::vector<uint8_t>, 256> dataByCommand;
  bool write(bool data, const uint8_t *bytes, size_t count) {
    if (!data) {
      command = *bytes;
      commands.push_back(command);
    } else {
      dataByCommand[command].insert(dataByCommand[command].end(), bytes,
                                    bytes + count);
    }
    return true;
  }
  void clearWrites() {
    commands.clear();
    for (auto &data : dataByCommand) data.clear();
  }
  void reset() { ++resets; }
  void yield() {}
  bool waitReady(uint32_t timeout) { assert(timeout == 10000); return true; }
  bool waitWaveform(uint32_t timeout) {
    assert(timeout == 10000);
    if (waveform) ++completedWaveforms;
    return waveform;
  }
};

int main() {
  using namespace epaper;
  static_assert(board_traits::epaper && !board_traits::touch &&
                !board_traits::brightness && !board_traits::qualifiedPowerControl);
  static_assert(board_traits::width == logicalWidth && board_traits::height == logicalHeight);
  static_assert(board_traits::sda == 41 && board_traits::scl == 42);
  static_assert(board_traits::sdClock == 16 && board_traits::sdCommand == 17 && board_traits::sdData == 15);
  static_assert(board_traits::epdClock == 11 && board_traits::epdMosi == 12 &&
                board_traits::epdCs == 10 && board_traits::epdDc == 9 &&
                board_traits::epdReset == 46 && board_traits::epdBusy == 3);
  static_assert(board_traits::up == 4 && board_traits::center == 5 && board_traits::down == 6);
  // The same board rule waitingScr.cpp applies: a routed centre key confirms.
  static_assert(board::buttons::center != board::noPin);
  constexpr auto confirm = board::buttons::center != board::noPin
      ? pre_connection_presentation::ConfirmInput::CenterKey
      : pre_connection_presentation::ConfirmInput::EitherDeviceButton;
  assert(std::strstr(pre_connection_presentation::content(
      pre_connection_presentation::Phase::PairingComparison, confirm).copy,
      "center key"));
  static_assert(frameBytes == 48000 && rgbBytes == 768000);
  static_assert(waiting_screen_layout::isValid(
      waiting_screen_layout::makeLayout(480, 800)));
  for (uint16_t y = 0; y < logicalHeight; ++y)
    for (uint16_t x = 0; x < logicalWidth; ++x) {
      const auto native = nativePoint(x, y);
      assert(native.x < width && native.y < height);
      const auto logical = logicalPoint(native.x, native.y);
      assert(logical.x == x && logical.y == y);
    }
  std::vector<uint16_t> rgb(logicalWidth * logicalHeight, 0xFFFF);
  std::vector<uint8_t> packed(frameBytes), shown(frameBytes, 0xFF);
  packPortrait(rgb.data(), packed.data());
  assert(dirtyWindow(packed.data(), shown.data()).empty());
  assert(compareFrames(packed.data(), shown.data()).changedBytes == 0);
  for (const auto point : {Point{0, 0}, Point{479, 0}, Point{0, 799}, Point{479, 799}})
    rgb[point.y * logicalWidth + point.x] = 0;
  packPortrait(rgb.data(), packed.data());
  assert(packed[0] == 0x7F && packed[stride - 1] == 0xFE);
  assert(packed[(height - 1) * stride] == 0x7F && packed.back() == 0xFE);
  auto window = dirtyWindow(packed.data(), shown.data());
  assert(window.x == 0 && window.y == 0 && window.right == 800 && window.bottom == 480);
  packed = shown;
  packed[100 * stride + 0] = 0xFE;
  packed[101 * stride + 1] = 0x7F;
  window = dirtyWindow(packed.data(), shown.data());
  assert(compareFrames(packed.data(), shown.data()).changedBytes == 2);
  assert(window.x == 0 && window.right == 16 && window.y == 100 && window.bottom == 102);
  FakeTransport io;
  Ssd1677<FakeTransport> panel(io);
  assert(panel.present(packed.data(), nullptr, {0, 0, width, height}, true));
  assert(io.dataByCommand[0x11] == std::vector<uint8_t>{0x01});
  assert((io.dataByCommand[0x44] ==
          std::vector<uint8_t>{0x00, 0x00, 0x1F, 0x03}));
  assert((io.dataByCommand[0x45] ==
          std::vector<uint8_t>{0xDF, 0x01, 0x00, 0x00}));
  assert(io.dataByCommand[0x4E] == std::vector<uint8_t>({0x00, 0x00}));
  assert(io.dataByCommand[0x4F] == std::vector<uint8_t>({0xDF, 0x01}));
  assert(io.dataByCommand[0x24] == packed && io.dataByCommand[0x26] == packed &&
         io.completedWaveforms == 1);
  io.clearWrites();
  // A partial writes the complete new and previous planes, never only the
  // dirty window: the glass behaves as if RAM roles swap per update (E397-11).
  assert(panel.present(packed.data(), shown.data(), window, false));
  assert(io.dataByCommand[0x11] == std::vector<uint8_t>{0x01});
  assert((io.dataByCommand[0x44] ==
          std::vector<uint8_t>{0x00, 0x00, 0x1F, 0x03}));
  assert((io.dataByCommand[0x45] ==
          std::vector<uint8_t>{0xDF, 0x01, 0x00, 0x00}));
  assert((io.dataByCommand[0x4E] ==
          std::vector<uint8_t>{0x00, 0x00}));
  assert((io.dataByCommand[0x4F] ==
          std::vector<uint8_t>{0xDF, 0x01}));
  assert(io.dataByCommand[0x24] == packed && io.dataByCommand[0x26] == shown);
  assert(!panel.present(packed.data(), nullptr, window, false));
  io.waveform = false;
  assert(!panel.present(packed.data(), shown.data(), window, false));
  assert(io.completedWaveforms == 2);
  assert(!panel.present(packed.data(), shown.data(), {1, 0, 9, 1}, false));

  uint8_t a[8]{}, b[8]{}, c[8]{};
  FrameMailbox mailbox;
  mailbox.bind(a, b, c);
  assert(mailbox.beginWrite() == a);
  assert(!mailbox.claim().pixels); // Cannot observe incomplete conversion.
  assert(mailbox.publish(7, 1, {11, 21, 31, 41}) == 1);
  const auto first = mailbox.claim();
  assert(first.pixels == a && first.pairing == 7 && first.context == 1 &&
         first.provenance.composition == 11 &&
         first.provenance.acceptedGps == 21 &&
         first.provenance.baseCamera == 31 && first.provenance.submittedAtMs == 41);
  assert(mailbox.beginWrite() == b);
  assert(mailbox.publish(8) == 2);
  assert(mailbox.beginWrite() == b); // Latest frame replaces the pending one.
  assert(mailbox.publish(9, 2, {12, 22, 32, 42}) == 3);
  assert(!mailbox.claim().pixels); // Only one immutable flight.
  mailbox.finish(true);
  assert(mailbox.shown() == a);
  const auto latest = mailbox.claim();
  assert(latest.pixels == b && latest.generation == 3 && latest.pairing == 9 &&
         latest.context == 2 && latest.provenance.composition == 12 &&
         latest.provenance.acceptedGps == 22 &&
         latest.provenance.baseCamera == 32 && latest.provenance.submittedAtMs == 42);
  mailbox.finish(false);
  assert(mailbox.shown() == a); // Timeout never advances visible history.

  PresentationPolicy policy;
  assert(policy.fullRequired(0) && policy.ready(0, false));
  assert(policy.nextReason() == RefreshReason::Startup);
  policy.start(0); assert(!policy.ready(5000, true));
  policy.complete(100, true);
  assert(!policy.ready(1099, true) && policy.ready(1100, true));
  assert(!policy.ready(1099, false) && policy.ready(1100, false));
  assert(policy.nextReason() == RefreshReason::Partial);
  for (unsigned i = 0; i < partialLimit; ++i) {
    const uint32_t start = 1100 + i * 1000;
    assert(!policy.fullRequired(start) && policy.ready(start, false));
    policy.start(start); policy.complete(start + 510, false);
    assert(!policy.ready(start + 759, true));
    assert(policy.ready(start + 760, true));
    assert(!policy.ready(start + 999, false));
    assert(policy.ready(start + 1000, false));
  }
  // Cleaning follows the last of partialLimit successful partials.
  const uint32_t cleanAt = 1100 + partialLimit * 1000;
  assert(policy.fullRequired(cleanAt));
  assert(policy.nextReason() == RefreshReason::Cleaning);
  policy.start(cleanAt + 5510);
  policy.complete(cleanAt + 8000, true);
  const uint32_t idle = cleanAt + 8000 + panelIdleSleepMs;
  assert(!policy.fullRequired(idle)); // Static glass does not force cleaning.
  assert(!policy.shouldSleep(idle - 1));
  assert(policy.shouldSleep(idle));
  policy.sleep();
  // Idle sleep still takes a frame, so changed content can wake the panel;
  // explicit sleep is a policy state that waits for an explicit wake.
  assert(policy.sleeping() && !policy.explicitSleep());
  assert(policy.ready(idle, true));
  policy.sleep(true);
  assert(policy.explicitSleep() && !policy.ready(idle, true));
  policy.wake();
  assert(!policy.sleeping() && !policy.explicitSleep());
  assert(policy.nextReason() == RefreshReason::Wake);
  assert(policy.fail(idle));
  assert(policy.nextReason() == RefreshReason::Recovery);
  assert(!policy.fail(idle) && policy.fault());
  // A latched fault retries one full refresh after a delay instead of waiting
  // for a reboot; only the explicit diagnostic wake used to clear it.
  assert(!policy.ready(idle + faultRetryInitialMs - 1, true));
  assert(policy.faultRetryDue(idle + faultRetryInitialMs));
  assert(policy.ready(idle + faultRetryInitialMs, true));
  assert(policy.fullRequired(0) &&
         policy.nextReason() == RefreshReason::Recovery);
  const uint32_t firstRetry = idle + faultRetryInitialMs;
  policy.start(firstRetry);
  assert(!policy.ready(firstRetry, true)); // Busy with the retry.
  const uint32_t retryFailed = firstRetry + 3000;
  assert(!policy.fail(retryFailed) && policy.fault());
  assert(policy.faultRetryDelayMs() == 2 * faultRetryInitialMs);
  assert(!policy.ready(retryFailed + 2 * faultRetryInitialMs - 1, true));
  assert(policy.ready(retryFailed + 2 * faultRetryInitialMs, true));
  const uint32_t secondRetry = retryFailed + 2 * faultRetryInitialMs;
  policy.start(secondRetry);
  policy.complete(secondRetry + 2500, true);
  policy.recovered(); // A successful retry clears the fault.
  assert(!policy.fault() && !policy.faultRetryDue(secondRetry + 999999));
  assert(!policy.ready(secondRetry + 2500 + fullWaveformRestMs - 1, true));
  assert(policy.ready(secondRetry + 2500 + fullWaveformRestMs, true));
  assert(policy.fail(secondRetry + 9000));
  assert(!policy.fail(secondRetry + 9000) &&
         policy.faultRetryDelayMs() == faultRetryInitialMs);
  policy.wake(); assert(!policy.fault() && policy.fullRequired(0));
  policy.sleep(true); assert(!policy.ready(0, true));

  // Failed retries back off up to the maximum delay.
  PresentationPolicy capped;
  assert(capped.fail(0) && !capped.fail(0));
  for (unsigned i = 0; i < 12; ++i) assert(!capped.fail(i * 1000U));
  assert(capped.faultRetryDelayMs() == faultRetryMaximumMs);

  // A failed sleep command is not a waveform: it neither delays the next frame
  // nor restarts the waveform rest, and the next attempt waits its own
  // interval.
  PresentationPolicy sleeper;
  sleeper.start(0); sleeper.complete(1000, true);
  const uint32_t sleepAt = 1000 + panelIdleSleepMs;
  assert(sleeper.shouldSleep(sleepAt));
  sleeper.sleepFailed(sleepAt);
  assert(sleeper.ready(sleepAt, false));
  assert(!sleeper.shouldSleep(sleepAt + panelIdleSleepMs - 1));
  assert(sleeper.shouldSleep(sleepAt + panelIdleSleepMs));

  // The pairing comparison stays attested through a same-code partial
  // waveform, so a status update does not re-block the keys; a full waveform,
  // another pairing or another context withdraws it first.
  static_assert(keepsComparisonOnGlass(7, 3, 7, 3, false));
  static_assert(!keepsComparisonOnGlass(7, 3, 7, 3, true));
  static_assert(!keepsComparisonOnGlass(7, 3, 0, 3, false));
  static_assert(!keepsComparisonOnGlass(7, 3, 8, 3, false));
  static_assert(!keepsComparisonOnGlass(7, 3, 7, 4, false));
  static_assert(!keepsComparisonOnGlass(0, 3, 0, 3, false));
  static_assert(comparisonOnGlass(7, 3, 7, 3));
  static_assert(!comparisonOnGlass(7, 3, 8, 3) &&
                !comparisonOnGlass(7, 3, 7, 4));
  static_assert(!comparisonOnGlass(0, 3, 0, 3));

  PresentationPolicy slow;
  slow.start(0); slow.complete(1200, false);
  assert(!slow.ready(1449, false) && slow.ready(1450, false));
  PresentationPolicy wrapped;
  wrapped.start(UINT32_MAX - 600); wrapped.complete(UINT32_MAX - 100, false);
  assert(!wrapped.ready(148, true) && wrapped.ready(149, true));
  assert(!wrapped.ready(398, false) && wrapped.ready(399, false));

  constexpr uint8_t crcVector[] = {0xBE, 0xEF};
  static_assert(waveshare_board::shtc3_protocol::crc8(crcVector, 2) == 0x92);
  constexpr uint8_t validWord[] = {0x08, 0x07, 0x21};
  static_assert(
      waveshare_board::shtc3_protocol::responseWordValid(validWord));
  static_assert(waveshare_board::shtc3_protocol::validId(
      waveshare_board::shtc3_protocol::responseWord(validWord)));
  static_assert(waveshare_board::shtc3_protocol::temperatureC(0) == -45.0f);
  static_assert(
      waveshare_board::shtc3_protocol::humidityPercent(0xFFFF) == 100.0f);

  ownership_button_policy::ComparisonRenderGate gate;
  gate.request(7); gate.request(8);
  gate.displayGenerationCompleted(7); assert(gate.renderedGeneration() == 0);
  gate.displayGenerationCompleted(8); assert(gate.renderedGeneration() == 8);
  gate.cancel(); gate.displayGenerationCompleted(8); assert(gate.renderedGeneration() == 0);

  using board_input::Event;
  board_input::Button button;
  assert(button.sample(true, 1) == Event::None);
  assert(button.sample(true, 1000) == Event::None); // Held through presentation.
  assert(button.sample(false, 1001) == Event::None);
  assert(button.sample(false, 1042) == Event::None);
  assert(button.sample(true, 1050) == Event::None);
  assert(button.sample(true, 1091) == Event::None);
  assert(button.sample(false, 1100) == Event::None);
  assert(button.sample(false, 1141) == Event::Press);
  button.sample(true, 1200); button.sample(true, 1241);
  assert(button.sample(true, 1941) == Event::Hold);
  button.sample(false, 1950);
  assert(button.sample(false, 1991) == Event::None); // A hold is not also a click.

  auto mapProfile = screen_configuration_protocol::defaultMapProfile(
      screen_configuration_protocol::ScreenType::MapNavigation);
  mapProfile.zoomLevel = 3;
  mapProfile.rotationMode = 1;
  mapProfile.birdsEyeEnabled = true;
  mapProfile.buildings3DEnabled = true;
  const auto effective = screen_configuration::effectiveMapProfile(mapProfile);
  assert(effective.rotationMode == 0 && !effective.birdsEyeEnabled &&
         !effective.buildings3DEnabled && effective.zoomLevel == 3);
  assert(mapProfile.rotationMode == 1); // Stored preferences are not mutated.

  using namespace device_capabilities_protocol;
  namespace generated = ride_ble_protocol_generated;
  const uint8_t metadata[] = {1, 2, 1, 0xE0, 1, 0x20, 3, 0};
  const uint8_t power[] = {1, 2, 50};
  const uint32_t displayFeature = generated::EXTENDED_BOARD_DISPLAY_METADATA_FEATURE;
  uint8_t response[CAP2_MAX_BYTES]{};
  assert(encodeCap2(0, power, true, response, sizeof(response)) == 14);
  // The display record is TLV 4, after the extended feature word (bit 4).
  assert(encodeCap2(0, power, true, response, sizeof(response), nullptr, 0,
                    displayFeature, metadata) == 30);
  assert(response[14] == 3 && response[15] == 4 && response[16] == 0x10);
  assert(response[20] == 4 && response[21] == 8 && response[25] == 0xE0);
  assert(encodeCap2(0, nullptr, false, response, 24, nullptr, 0, displayFeature,
                    metadata) == 0);
  const uint8_t screens[SCREEN_CONFIGURATION_TLV_BYTES] = {2, 14, 1};
  // Display, position-source and device-language records.
  static_assert(CAP2_MAX_BYTES == 62);
  static_assert(generated::BOARD_DISPLAY_TLV_TYPE == 4);
  static_assert(displayFeature == (1UL << 4));
  static_assert(generated::EXTENDED_BOARD_DISPLAY_METADATA_MINIMUM_CLIENT_VERSION == 34);
  // Retired experimental allocations: bit 31 is terrain, TLV 3 the extended word.
  static_assert(generated::TERRAIN_EXPERIMENTS_FEATURE == (1UL << 31));
  static_assert(generated::EXTENDED_FEATURE_TLV_TYPE == 3);
  assert(encodeCap2(0, power, true, response, sizeof(response), screens,
                    sizeof(screens), displayFeature, metadata) == 46);
  assert(std::memcmp(response + 14, screens, sizeof(screens)) == 0);
  assert(response[30] == 3 && response[31] == 4 && response[32] == 0x10);
  assert(response[36] == 4 && response[37] == 8);
  assert(std::memcmp(response + 38, metadata, sizeof(metadata)) == 0);
  assert(encodeCap2(0, power, true, response, 45, screens, sizeof(screens),
                    displayFeature, metadata) == 0);
  // A screen TLV larger than its contract cannot overrun the fixed response.
  uint8_t oversized[SCREEN_CONFIGURATION_TLV_BYTES + 1]{};
  assert(encodeCap2(0, power, true, response, sizeof(response), oversized,
                    sizeof(oversized)) == 0);

  // Reader capabilities stay (durable maps install); presentation does not.
  constexpr uint32_t reader = generated::STREET_LABELS_FEATURE |
                              generated::OSM_3D_BUILDINGS_FEATURE |
                              generated::TOPOGRAPHIC_CONTOURS_FEATURE;
  static_assert((epaper_policy::UNSUPPORTED_FEATURES & reader) == 0);
  static_assert((epaper_policy::UNSUPPORTED_FEATURES &
                 (generated::BIRDS_EYE_MAP_NAVIGATION_FEATURE |
                  generated::BIRDS_EYE_PERSPECTIVE_FEATURE |
                  generated::BIRDS_EYE_STRONGER_PERSPECTIVE_FEATURE |
                  generated::MAP_NAVIGATION_ORIENTATION_FEATURE |
                  generated::AUTOMATIC_DISPLAY_OFF_FEATURE |
                  generated::DISPLAY_INACTIVITY_TIMEOUTS_FEATURE |
                  generated::TERRAIN_EXPERIMENTS_FEATURE)) ==
                (generated::BIRDS_EYE_MAP_NAVIGATION_FEATURE |
                 generated::BIRDS_EYE_PERSPECTIVE_FEATURE |
                 generated::BIRDS_EYE_STRONGER_PERSPECTIVE_FEATURE |
                 generated::MAP_NAVIGATION_ORIENTATION_FEATURE |
                 generated::AUTOMATIC_DISPLAY_OFF_FEATURE |
                 generated::DISPLAY_INACTIVITY_TIMEOUTS_FEATURE |
                 generated::TERRAIN_EXPERIMENTS_FEATURE));
  static_assert(epaper_policy::UNSUPPORTED_EXTENDED_FEATURES ==
                (generated::EXTENDED_MAP_POIS_FEATURE |
                 generated::EXTENDED_MAP_3D_DETAILS_FEATURE |
                 generated::EXTENDED_MUSIC_LIFECYCLE_FEATURE |
                 (generated::EXTENDED_FINE_HILLSHADE_FEATURE |
                  generated::EXTENDED_NAVIGATION_TERRAIN_3D_FEATURE)));
  static_assert((epaper_policy::SUPPORTED_EXTENDED_FEATURES & displayFeature) != 0);
  // Every entry point normalizes stored or written visibility the same way.
  using map_profile_protocol::VISIBILITY_CONTOURS;
  using map_profile_protocol::TERRAIN_EXPERIMENT_MASK;
  using map_profile_protocol::VISIBILITY_POI_MASK;
  static_assert((map_profile_protocol::VISIBILITY_RENDER_FEATURE_MASK &
                 (VISIBILITY_CONTOURS | TERRAIN_EXPERIMENT_MASK | VISIBILITY_POI_MASK)) == 0);
  const uint32_t requested = map_profile_protocol::VISIBILITY_BUILDINGS |
      map_profile_protocol::VISIBILITY_EXTENDED_MARKER | VISIBILITY_CONTOURS |
      TERRAIN_EXPERIMENT_MASK | VISIBILITY_POI_MASK;
  assert(map_profile_protocol::normalizedFeatureVisibilityMask(requested) ==
         map_profile_protocol::VISIBILITY_BUILDINGS);
  std::cout << "e-paper raster, transport, mailbox, recovery, input and capability tests passed\n";
}
