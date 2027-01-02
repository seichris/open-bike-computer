#include "../../lib/ble_navigation/device_capabilities_protocol.hpp"

#include <cassert>
#include <cstdint>
#include <iostream>

int main() {
  static_assert(device_capabilities_protocol::CAP2_CLIENT_VERSION == 10);
  static_assert(device_capabilities_protocol::STREET_LABELS_FEATURE ==
                (1UL << 8));
  static_assert(
      device_capabilities_protocol::BIRDS_EYE_MAP_NAVIGATION_FEATURE ==
      (1UL << 9));
  static_assert(device_capabilities_protocol::BIRDS_EYE_PERSPECTIVE_FEATURE ==
                (1UL << 10));
  static_assert(
      device_capabilities_protocol::BIRDS_EYE_STRONGER_PERSPECTIVE_FEATURE ==
      (1UL << 11));
  static_assert(device_capabilities_protocol::OSM_3D_BUILDINGS_FEATURE ==
                (1UL << 12));
  static_assert(
      device_capabilities_protocol::EXPLICIT_INVALID_GPS_HEADING_CLIENT_VERSION ==
      11);
  static_assert(
      device_capabilities_protocol::EXPLICIT_INVALID_GPS_HEADING_FEATURE ==
      (1UL << 13));
  static_assert(
      device_capabilities_protocol::SCOPED_WATCH_CONTROLLER_CLIENT_VERSION ==
      12);
  static_assert(
      device_capabilities_protocol::SCOPED_WATCH_CONTROLLER_FEATURE ==
      (1UL << 14));
  static_assert(
      device_capabilities_protocol::RIDE_AUTOMATION_V2_CLIENT_VERSION == 13);
  static_assert(device_capabilities_protocol::RIDE_AUTOMATION_V2_FEATURE ==
                (1UL << 15));
  static_assert(
      device_capabilities_protocol::REMOTE_DEVICE_DEBUG_CLIENT_VERSION == 14);
  static_assert(device_capabilities_protocol::REMOTE_DEVICE_DEBUG_FEATURE ==
                (1UL << 16));
  static_assert(device_capabilities_protocol::
                    GPS_POSITION_QUALITY_V1_CLIENT_VERSION == 15);
  static_assert(device_capabilities_protocol::GPS_POSITION_QUALITY_V1_FEATURE ==
                (1UL << 17));
  static_assert(device_capabilities_protocol::RENDERER_DIAGNOSTICS_CLIENT_VERSION ==
                16);
  static_assert(device_capabilities_protocol::RENDERER_DIAGNOSTICS_FEATURE ==
                (1UL << 18));
  static_assert(
      device_capabilities_protocol::AUTOMATIC_DISPLAY_OFF_CLIENT_VERSION ==
      16);
  static_assert(
      device_capabilities_protocol::AUTOMATIC_DISPLAY_OFF_FEATURE ==
      (1UL << 19));
  static_assert(
      device_capabilities_protocol::RIDE_DIAGNOSTICS_CLIENT_VERSION == 18);
  static_assert(device_capabilities_protocol::RIDE_DIAGNOSTICS_FEATURE ==
                (1UL << 20));
  static_assert(device_capabilities_protocol::
                    DETAILED_RIDE_DIAGNOSTICS_CLIENT_VERSION == 19);
  static_assert(
      device_capabilities_protocol::DETAILED_RIDE_DIAGNOSTICS_FEATURE ==
      (1UL << 21));
  static_assert(
      device_capabilities_protocol::RIDE_DELIVERY_ACK_CLIENT_VERSION == 20);
  static_assert(device_capabilities_protocol::WORLD_RADIO_CLIENT_VERSION == 25);
  static_assert(device_capabilities_protocol::WORLD_RADIO_FEATURE ==
                (1UL << 27));
  static_assert(device_capabilities_protocol::
                    DISPLAY_INACTIVITY_TIMEOUTS_CLIENT_VERSION == 26);
  static_assert(device_capabilities_protocol::
                    DISPLAY_INACTIVITY_TIMEOUTS_FEATURE == (1UL << 28));
  static_assert(device_capabilities_protocol::TOPOGRAPHIC_CONTOURS_CLIENT_VERSION ==
                28);
  static_assert(device_capabilities_protocol::TOPOGRAPHIC_CONTOURS_FEATURE ==
                (1UL << 30));
  // Main's released route elevation owns extended bit 2/client 32; POIs use
  // the next unassigned bit and client version.
  static_assert(device_capabilities_protocol::MAP_POIS_CLIENT_VERSION == 33);
  static_assert(device_capabilities_protocol::MAP_POIS_FEATURE ==
                (1UL << 3));
  assert(!device_capabilities_protocol::supportsMapPois(30, true, true));
  assert(!device_capabilities_protocol::supportsMapPois(31, true, true));
  assert(!device_capabilities_protocol::supportsMapPois(32, true, true));
  assert(!device_capabilities_protocol::supportsMapPois(33, false, true));
  assert(!device_capabilities_protocol::supportsMapPois(33, true, false));
  assert(device_capabilities_protocol::supportsMapPois(33, true, true));
  static_assert((device_capabilities_protocol::MAP_POIS_FEATURE &
                 (ride_ble_protocol_generated::EXTENDED_GROUP_RIDERS_V1_FEATURE |
                  ride_ble_protocol_generated::EXTENDED_FRIEND_MARKER_SCALE_V1_FEATURE |
                  ride_ble_protocol_generated::EXTENDED_ROUTE_ELEVATION_V1_FEATURE)) == 0);
  static_assert((device_capabilities_protocol::WORLD_RADIO_FEATURE &
                 (device_capabilities_protocol::RENDERER_BENCHMARK_SAMPLE_FEATURE |
                  device_capabilities_protocol::MAP_NAVIGATION_ORIENTATION_FEATURE |
                  device_capabilities_protocol::WATCH_GPS_MOTION_EVIDENCE_V1_FEATURE)) == 0);
  static_assert(device_capabilities_protocol::RIDE_DELIVERY_ACK_FEATURE ==
                (1UL << 22));
  static_assert(
      device_capabilities_protocol::SCREEN_CONFIGURATION_CLIENT_VERSION == 24);
  static_assert(device_capabilities_protocol::SCREEN_CONFIGURATION_FEATURE ==
                (1UL << 26));
  static_assert(device_capabilities_protocol::
                    RENDERER_BENCHMARK_SAMPLE_CLIENT_VERSION == 21);
  static_assert(
      device_capabilities_protocol::RENDERER_BENCHMARK_SAMPLE_FEATURE ==
      (1UL << 23));
  static_assert(
      device_capabilities_protocol::WATCH_GPS_MOTION_EVIDENCE_V1_CLIENT_VERSION ==
      23);
  static_assert(
      device_capabilities_protocol::WATCH_GPS_MOTION_EVIDENCE_V1_FEATURE ==
      (1UL << 25));
  static_assert(device_capabilities_protocol::MAP_NAVIGATION_ORIENTATION_FEATURE ==
                (1UL << 24));
  static_assert(device_capabilities_protocol::MAP_NAVIGATION_ORIENTATION_CLIENT_VERSION == 22);
  static_assert((device_capabilities_protocol::SCREEN_CONFIGURATION_FEATURE &
                 (device_capabilities_protocol::RENDERER_BENCHMARK_SAMPLE_FEATURE |
                  device_capabilities_protocol::MAP_NAVIGATION_ORIENTATION_FEATURE |
                  device_capabilities_protocol::WATCH_GPS_MOTION_EVIDENCE_V1_FEATURE)) == 0);
  static_assert((device_capabilities_protocol::MAP_NAVIGATION_ORIENTATION_FEATURE &
                 device_capabilities_protocol::WATCH_GPS_MOTION_EVIDENCE_V1_FEATURE) == 0);
  uint8_t output[
      device_capabilities_protocol::CAP2_MAX_BYTES_WITH_NAVIGATION_BATTERY_SAVING]{};
  static_assert(ride_ble_protocol_generated::TERRAIN_EXPERIMENTS_FEATURE == (1UL << 31));
  static_assert(ride_ble_protocol_generated::EXTENDED_GROUP_RIDERS_V1_FEATURE == 1);
  static_assert(ride_ble_protocol_generated::EXTENDED_GROUP_RIDERS_V1_MINIMUM_CLIENT_VERSION == 30);
  const uint8_t screens[16] = {2, 14};
  const uint8_t extendedPower[] = {1, 4, 80};
  const size_t extendedSize = device_capabilities_protocol::encodeCap2(
      ride_ble_protocol_generated::TERRAIN_EXPERIMENTS_FEATURE,
      extendedPower, true, output, sizeof(output), screens, sizeof(screens),
      ride_ble_protocol_generated::EXTENDED_GROUP_RIDERS_V1_FEATURE);
  // The optional display, position-source, battery-setting, language and map
  // theme records follow the extended word.
  assert(extendedSize == 36 &&
         extendedSize + device_capabilities_protocol::BOARD_DISPLAY_TLV_BYTES +
                 device_capabilities_protocol::POSITION_SOURCE_TLV_BYTES +
                 device_capabilities_protocol::NAVIGATION_BATTERY_SAVING_TLV_BYTES +
                 device_capabilities_protocol::DEVICE_LANGUAGE_TLV_BYTES +
                 device_capabilities_protocol::MAP_THEME_TLV_BYTES ==
             sizeof(output));
  assert(output[8] == 0x80); // Terrain keeps its shipped first-word allocation.
  assert(output[9] == 1 && output[14] == 2); // Power and screen TLVs survive.
  const uint8_t extendedGolden[] = {3, 4, 1, 0, 0, 0};
  for (size_t index = 0; index < sizeof(extendedGolden); ++index)
    assert(output[30 + index] == extendedGolden[index]);
  assert(device_capabilities_protocol::encodeCap2(
      0, extendedPower, true, output, extendedSize - 1, screens, sizeof(screens), 1) == 0);
  static_assert(ride_ble_protocol_generated::EXTENDED_FRIEND_MARKER_SCALE_V1_FEATURE == 2);
  static_assert(ride_ble_protocol_generated::EXTENDED_FRIEND_MARKER_SCALE_V1_MINIMUM_CLIENT_VERSION == 31);
  static_assert(ride_ble_protocol_generated::EXTENDED_ROUTE_ELEVATION_V1_FEATURE == 4);
  static_assert(ride_ble_protocol_generated::EXTENDED_ROUTE_ELEVATION_V1_MINIMUM_CLIENT_VERSION == 32);
  static_assert(ride_ble_protocol_generated::CURRENT_CLIENT_VERSION == 44);
  static_assert(device_capabilities_protocol::EXPLICIT_LEASE_CLIENT_VERSION == 41);
  static_assert(device_capabilities_protocol::TWO_LINK_CLIENT_VERSION == 42);
  static_assert(ride_ble_protocol_generated::EXTENDED_EXPLICIT_LEASE_FEATURE == 4096);
  static_assert(ride_ble_protocol_generated::EXTENDED_MUSIC_LIFECYCLE_FEATURE == 8192);
  static_assert(ride_ble_protocol_generated::EXTENDED_DEVICE_LANGUAGE_V1_FEATURE == 16384);
  // The Map + Navigation street-name setting is extended bit 10 and rides on
  // screen configuration; both boards draw the street line.
  static_assert(ride_ble_protocol_generated::EXTENDED_MAP_NAVIGATION_STREET_NAME_FEATURE == 1024);
  static_assert(ride_ble_protocol_generated::EXTENDED_MAP_NAVIGATION_STREET_NAME_MINIMUM_CLIENT_VERSION == 39);
  assert(!device_capabilities_protocol::supportsMapNavigationStreetName(38, true));
  assert(!device_capabilities_protocol::supportsMapNavigationStreetName(39, false));
  assert(device_capabilities_protocol::supportsMapNavigationStreetName(39, true));
  static_assert((device_capabilities_protocol::epaper_policy::SUPPORTED_EXTENDED_FEATURES &
                 ride_ble_protocol_generated::EXTENDED_MAP_NAVIGATION_STREET_NAME_FEATURE) != 0);
  // The Map + Navigation guidance size is extended bit 11, also on screen
  // configuration and drawn by both boards.
  static_assert(ride_ble_protocol_generated::EXTENDED_MAP_NAVIGATION_GUIDANCE_SIZE_FEATURE == 2048);
  static_assert(ride_ble_protocol_generated::EXTENDED_MAP_NAVIGATION_GUIDANCE_SIZE_MINIMUM_CLIENT_VERSION == 40);
  assert(!device_capabilities_protocol::supportsMapNavigationGuidanceSize(39, true));
  assert(!device_capabilities_protocol::supportsMapNavigationGuidanceSize(40, false));
  assert(device_capabilities_protocol::supportsMapNavigationGuidanceSize(40, true));
  static_assert(ride_ble_protocol_generated::EXTENDED_MAP_3D_DETAILS_FEATURE == (1UL << 15));
  assert(!device_capabilities_protocol::supportsMap3DDetails(43, true, true));
  assert(!device_capabilities_protocol::supportsMap3DDetails(44, false, true));
  assert(!device_capabilities_protocol::supportsMap3DDetails(44, true, false));
  assert(device_capabilities_protocol::supportsMap3DDetails(44, true, true));
  static_assert((device_capabilities_protocol::epaper_policy::SUPPORTED_EXTENDED_FEATURES &
                 ride_ble_protocol_generated::EXTENDED_MAP_NAVIGATION_GUIDANCE_SIZE_FEATURE) != 0);
  // The two-line detour display is extended bit 7; it needs room for a
  // useful RTK1 track in one protected write.
  static_assert(ride_ble_protocol_generated::EXTENDED_ROUTE_REFERENCE_TRACK_V1_FEATURE == 128);
  static_assert(ride_ble_protocol_generated::EXTENDED_ROUTE_REFERENCE_TRACK_V1_MINIMUM_CLIENT_VERSION == 37);
  assert(!device_capabilities_protocol::supportsRouteReferenceTrack(36, true, 517));
  assert(!device_capabilities_protocol::supportsRouteReferenceTrack(37, false, 517));
  assert(!device_capabilities_protocol::supportsRouteReferenceTrack(37, true, 99));
  assert(device_capabilities_protocol::supportsRouteReferenceTrack(37, true, 100));
#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS
  static_assert(device_capabilities_protocol::ROUTE_REFERENCE_TRACK_ENABLED);
#else
  static_assert(!device_capabilities_protocol::ROUTE_REFERENCE_TRACK_ENABLED,
                "production keeps the single detour line until a board check");
#endif
  static_assert((device_capabilities_protocol::epaper_policy::SUPPORTED_EXTENDED_FEATURES &
                 ride_ble_protocol_generated::EXTENDED_ROUTE_REFERENCE_TRACK_V1_FEATURE) != 0);
  // Screen activation is extended bit 6 and rides on screen configuration.
  static_assert(ride_ble_protocol_generated::EXTENDED_SCREEN_ACTIVATION_V1_FEATURE == 64);
  static_assert(ride_ble_protocol_generated::EXTENDED_SCREEN_ACTIVATION_V1_MINIMUM_CLIENT_VERSION == 36);
  assert(!device_capabilities_protocol::supportsScreenActivation(35, true, true));
  assert(!device_capabilities_protocol::supportsScreenActivation(36, true, false));
  assert(!device_capabilities_protocol::supportsScreenActivation(36, false, true));
  assert(device_capabilities_protocol::supportsScreenActivation(36, true, true));
  // Every profile offers activation, production included. Board checks are
  // recorded in docs/ble-protocol.md, "Screen activation".
  static_assert(device_capabilities_protocol::SCREEN_ACTIVATION_ENABLED,
                "remote screen activation is on in every profile");
  assert(device_capabilities_protocol::encodeCap2(
      0, extendedPower, true, output, sizeof(output), screens, sizeof(screens),
      ride_ble_protocol_generated::EXTENDED_SCREEN_ACTIVATION_V1_FEATURE) == extendedSize);
  const uint8_t screenActivationGolden[] = {3, 4, 0x40, 0, 0, 0};
  for (size_t index = 0; index < sizeof(screenActivationGolden); ++index)
    assert(output[30 + index] == screenActivationGolden[index]);
  // The friend-marker size flag shares the extended word with group riders.
  assert(device_capabilities_protocol::encodeCap2(
      0, extendedPower, true, output, sizeof(output), screens, sizeof(screens),
      ride_ble_protocol_generated::EXTENDED_GROUP_RIDERS_V1_FEATURE |
          ride_ble_protocol_generated::EXTENDED_FRIEND_MARKER_SCALE_V1_FEATURE) == extendedSize);
  const uint8_t friendScaleGolden[] = {3, 4, 3, 0, 0, 0};
  for (size_t index = 0; index < sizeof(friendScaleGolden); ++index)
    assert(output[30 + index] == friendScaleGolden[index]);
  // Route elevation is extended bit 2, independent of the first word's bit 2.
  assert(device_capabilities_protocol::encodeCap2(
      0, extendedPower, true, output, sizeof(output), screens, sizeof(screens),
      ride_ble_protocol_generated::EXTENDED_ROUTE_ELEVATION_V1_FEATURE) == extendedSize);
  const uint8_t routeElevationGolden[] = {3, 4, 4, 0, 0, 0};
  for (size_t index = 0; index < sizeof(routeElevationGolden); ++index)
    assert(output[30 + index] == routeElevationGolden[index]);
  assert(output[5] == 0 && output[6] == 0 && output[7] == 0 && output[8] == 0);
  const uint8_t power[] = {1, 4, 80};
  const size_t size = device_capabilities_protocol::encodeCap2(
      0x00003fff, power, true, output, sizeof(output));
  const uint8_t expected[] = {'C', 'A', 'P', '2', 1, 0xff, 0x3f,
                              0x00, 0x00, 1,   3, 1,    4,    80};
  static_assert(sizeof(expected) == 14); // Legacy response is byte-for-byte stable.
  static_assert(sizeof(expected) <= device_capabilities_protocol::CAP2_MAX_BYTES);
  assert(size == sizeof(expected));
  for (size_t index = 0; index < size; ++index)
    assert(output[index] == expected[index]);
  uint8_t legacyBuffer[14]{};
  assert(device_capabilities_protocol::encodeCap2(
      0x00003fff, power, true, legacyBuffer, sizeof(legacyBuffer)) == 14);
  assert(device_capabilities_protocol::encodeCap2(0, nullptr, false, output,
                                                   8) == 0);
  assert(device_capabilities_protocol::encodeCap2(0, nullptr, false, output,
                                                   sizeof(output)) == 9);

  const size_t scopedControllerSize =
      device_capabilities_protocol::encodeCap2(
          device_capabilities_protocol::SCOPED_WATCH_CONTROLLER_FEATURE,
          nullptr, false, output, sizeof(output));
  const uint8_t expectedScopedController[] = {'C', 'A', 'P', '2', 1,
                                               0x00, 0x40, 0x00, 0x00};
  assert(scopedControllerSize == sizeof(expectedScopedController));
  for (size_t index = 0; index < scopedControllerSize; ++index)
    assert(output[index] == expectedScopedController[index]);
  const size_t rideAutomationSize = device_capabilities_protocol::encodeCap2(
      device_capabilities_protocol::RIDE_AUTOMATION_V2_FEATURE, nullptr, false,
      output, sizeof(output));
  const uint8_t expectedRideAutomation[] = {'C', 'A', 'P', '2', 1,
                                            0x00, 0x80, 0x00, 0x00};
  assert(rideAutomationSize == sizeof(expectedRideAutomation));
  for (size_t index = 0; index < rideAutomationSize; ++index)
    assert(output[index] == expectedRideAutomation[index]);
  const size_t remoteDebugSize = device_capabilities_protocol::encodeCap2(
      device_capabilities_protocol::REMOTE_DEVICE_DEBUG_FEATURE, nullptr,
      false, output, sizeof(output));
  const uint8_t expectedRemoteDebug[] = {'C', 'A', 'P', '2', 1,
                                          0x00, 0x00, 0x01, 0x00};
  assert(remoteDebugSize == sizeof(expectedRemoteDebug));
  for (size_t index = 0; index < remoteDebugSize; ++index)
    assert(output[index] == expectedRemoteDebug[index]);
  const size_t gpsQualitySize = device_capabilities_protocol::encodeCap2(
      device_capabilities_protocol::GPS_POSITION_QUALITY_V1_FEATURE, nullptr,
      false, output, sizeof(output));
  const uint8_t expectedGpsQuality[] = {'C', 'A', 'P', '2', 1,
                                        0x00, 0x00, 0x02, 0x00};
  assert(gpsQualitySize == sizeof(expectedGpsQuality));
  for (size_t index = 0; index < gpsQualitySize; ++index)
    assert(output[index] == expectedGpsQuality[index]);
  const size_t rendererDiagnosticsSize =
      device_capabilities_protocol::encodeCap2(
          device_capabilities_protocol::RENDERER_DIAGNOSTICS_FEATURE, nullptr,
          false, output, sizeof(output));
  const uint8_t expectedRendererDiagnostics[] = {
      'C', 'A', 'P', '2', 1, 0x00, 0x00, 0x04, 0x00};
  assert(rendererDiagnosticsSize == sizeof(expectedRendererDiagnostics));
  for (size_t index = 0; index < rendererDiagnosticsSize; ++index)
    assert(output[index] == expectedRendererDiagnostics[index]);
  const size_t automaticDisplayOffSize =
      device_capabilities_protocol::encodeCap2(
          device_capabilities_protocol::AUTOMATIC_DISPLAY_OFF_FEATURE, nullptr,
          false, output, sizeof(output));
  const uint8_t expectedAutomaticDisplayOff[] = {
      'C', 'A', 'P', '2', 1, 0x00, 0x00, 0x08, 0x00};
  assert(automaticDisplayOffSize == sizeof(expectedAutomaticDisplayOff));
  for (size_t index = 0; index < automaticDisplayOffSize; ++index)
    assert(output[index] == expectedAutomaticDisplayOff[index]);
  const size_t displayInactivityTimeoutsSize =
      device_capabilities_protocol::encodeCap2(
          device_capabilities_protocol::DISPLAY_INACTIVITY_TIMEOUTS_FEATURE,
          nullptr, false, output, sizeof(output));
  const uint8_t expectedDisplayInactivityTimeouts[] = {
      'C', 'A', 'P', '2', 1, 0x00, 0x00, 0x00, 0x10};
  assert(displayInactivityTimeoutsSize ==
         sizeof(expectedDisplayInactivityTimeouts));
  for (size_t index = 0; index < displayInactivityTimeoutsSize; ++index)
    assert(output[index] == expectedDisplayInactivityTimeouts[index]);
  const size_t topographicContoursSize =
      device_capabilities_protocol::encodeCap2(
          device_capabilities_protocol::TOPOGRAPHIC_CONTOURS_FEATURE, nullptr,
          false, output, sizeof(output));
  const uint8_t expectedTopographicContours[] = {
      'C', 'A', 'P', '2', 1, 0x00, 0x00, 0x00, 0x40};
  assert(topographicContoursSize == sizeof(expectedTopographicContours));
  for (size_t index = 0; index < topographicContoursSize; ++index)
    assert(output[index] == expectedTopographicContours[index]);
  const size_t mapPoisSize = device_capabilities_protocol::encodeCap2(
      0, nullptr, false, output, sizeof(output), nullptr, 0,
      device_capabilities_protocol::MAP_POIS_FEATURE);
  const uint8_t expectedMapPois[] = {
      'C', 'A', 'P', '2', 1, 0x00, 0x00, 0x00, 0x00,
      3, 4, 0x08, 0x00, 0x00, 0x00};
  assert(mapPoisSize == sizeof(expectedMapPois));
  for (size_t index = 0; index < mapPoisSize; ++index)
    assert(output[index] == expectedMapPois[index]);
  // Elevation and POIs are independent flags in the same extended word.
  const size_t elevationAndPoisSize = device_capabilities_protocol::encodeCap2(
      0, nullptr, false, output, sizeof(output), nullptr, 0,
      ride_ble_protocol_generated::EXTENDED_ROUTE_ELEVATION_V1_FEATURE |
          device_capabilities_protocol::MAP_POIS_FEATURE);
  assert(elevationAndPoisSize == sizeof(expectedMapPois));
  assert(output[11] == 0x0c && output[12] == 0 && output[13] == 0 &&
         output[14] == 0);
  const size_t rideDiagnosticsSize = device_capabilities_protocol::encodeCap2(
      device_capabilities_protocol::RIDE_DIAGNOSTICS_FEATURE, nullptr, false,
      output, sizeof(output));
  const uint8_t expectedRideDiagnostics[] = {
      'C', 'A', 'P', '2', 1, 0x00, 0x00, 0x10, 0x00};
  assert(rideDiagnosticsSize == sizeof(expectedRideDiagnostics));
  for (size_t index = 0; index < rideDiagnosticsSize; ++index)
    assert(output[index] == expectedRideDiagnostics[index]);
  const size_t detailedRideDiagnosticsSize =
      device_capabilities_protocol::encodeCap2(
          device_capabilities_protocol::DETAILED_RIDE_DIAGNOSTICS_FEATURE,
          nullptr, false, output, sizeof(output));
  const uint8_t expectedDetailedRideDiagnostics[] = {
      'C', 'A', 'P', '2', 1, 0x00, 0x00, 0x20, 0x00};
  assert(detailedRideDiagnosticsSize ==
         sizeof(expectedDetailedRideDiagnostics));
  for (size_t index = 0; index < detailedRideDiagnosticsSize; ++index)
    assert(output[index] == expectedDetailedRideDiagnostics[index]);
  const size_t rideDeliveryAckSize =
      device_capabilities_protocol::encodeCap2(
          device_capabilities_protocol::RIDE_DELIVERY_ACK_FEATURE, nullptr,
          false, output, sizeof(output));
  const uint8_t expectedRideDeliveryAck[] = {
      'C', 'A', 'P', '2', 1, 0x00, 0x00, 0x40, 0x00};
  assert(rideDeliveryAckSize == sizeof(expectedRideDeliveryAck));
  for (size_t index = 0; index < rideDeliveryAckSize; ++index)
    assert(output[index] == expectedRideDeliveryAck[index]);
  const uint8_t screenTLV[] = {2, 14, 1, 16, 24, 7, 0x1f, 0, 0, 0,
                               0xff, 0xff, 1, 0, 0, 0x10};
  const size_t screenSize = device_capabilities_protocol::encodeCap2(
      device_capabilities_protocol::SCREEN_CONFIGURATION_FEATURE, nullptr,
      false, output, sizeof(output), screenTLV, sizeof(screenTLV));
  assert(screenSize == device_capabilities_protocol::CAP2_BASE_BYTES +
                           sizeof(screenTLV));
  assert(output[7] == 0x00 && output[8] == 0x04);
  for (size_t index = 0; index < sizeof(screenTLV); ++index)
    assert(output[device_capabilities_protocol::CAP2_BASE_BYTES + index] ==
           screenTLV[index]);
  const size_t rendererBenchmarkSampleSize =
      device_capabilities_protocol::encodeCap2(
          device_capabilities_protocol::RENDERER_BENCHMARK_SAMPLE_FEATURE,
          nullptr, false, output, sizeof(output));
  const uint8_t expectedRendererBenchmarkSample[] = {
      'C', 'A', 'P', '2', 1, 0x00, 0x00, 0x80, 0x00};
  assert(rendererBenchmarkSampleSize ==
         sizeof(expectedRendererBenchmarkSample));
  for (size_t index = 0; index < rendererBenchmarkSampleSize; ++index)
    assert(output[index] == expectedRendererBenchmarkSample[index]);
  const size_t watchMotionSize = device_capabilities_protocol::encodeCap2(
      device_capabilities_protocol::WATCH_GPS_MOTION_EVIDENCE_V1_FEATURE,
      nullptr, false, output, sizeof(output));
  const uint8_t expectedWatchMotion[] = {
      'C', 'A', 'P', '2', 1, 0x00, 0x00, 0x00, 0x02};
  assert(watchMotionSize == sizeof(expectedWatchMotion));
  for (size_t index = 0; index < watchMotionSize; ++index)
    assert(output[index] == expectedWatchMotion[index]);
  // The position-source record follows the display record as the last TLV.
  static_assert(ride_ble_protocol_generated::POSITION_SOURCE_TLV_TYPE == 5);
  static_assert(ride_ble_protocol_generated::POSITION_SOURCE_VERSION == 1);
  static_assert(ride_ble_protocol_generated::POSITION_SOURCE_PAYLOAD_BYTES == 4);
  static_assert(ride_ble_protocol_generated::
                    EXTENDED_POSITION_SOURCE_METADATA_FEATURE == (1UL << 5));
  static_assert(ride_ble_protocol_generated::
                    EXTENDED_POSITION_SOURCE_METADATA_MINIMUM_CLIENT_VERSION == 35);
  static_assert(device_capabilities_protocol::POSITION_SOURCE_TLV_BYTES == 6);
  const uint8_t positionSource[] = {1, 3, 1, 0};  // v1, phone + GNSS, LC76G
  const size_t positionSize = device_capabilities_protocol::encodeCap2(
      0, nullptr, false, output, sizeof(output), nullptr, 0,
      ride_ble_protocol_generated::EXTENDED_POSITION_SOURCE_METADATA_FEATURE,
      nullptr, positionSource);
  const uint8_t expectedPositionSource[] = {
      'C', 'A', 'P', '2', 1, 0, 0, 0, 0, 3, 4, 0x20, 0, 0, 0, 5, 4, 1, 3, 1, 0};
  assert(positionSize == sizeof(expectedPositionSource));
  for (size_t index = 0; index < positionSize; ++index)
    assert(output[index] == expectedPositionSource[index]);
  // With a display record present the position record still comes last.
  const uint8_t display[] = {1, 1, 3, 0xd2, 0x01, 0xd2, 0x01, 29};
  const size_t bothSize = device_capabilities_protocol::encodeCap2(
      0, nullptr, false, output, sizeof(output), nullptr, 0,
      ride_ble_protocol_generated::EXTENDED_BOARD_DISPLAY_METADATA_FEATURE |
          ride_ble_protocol_generated::EXTENDED_POSITION_SOURCE_METADATA_FEATURE,
      display, positionSource);
  assert(bothSize == 9 + 6 + 10 + 6);
  assert(output[11] == 0x30 && output[15] == 4 && output[16] == 8 &&
         output[25] == 5 && output[26] == 4 && output[27] == 1 &&
         output[28] == 3 && output[29] == 1 && output[30] == 0);
  for (const bool enabled : {false, true}) {
    const size_t withBatteryMode = device_capabilities_protocol::encodeCap2(
        0, nullptr, false, output, sizeof(output), nullptr, 0,
        ride_ble_protocol_generated::EXTENDED_BOARD_DISPLAY_METADATA_FEATURE |
            ride_ble_protocol_generated::EXTENDED_POSITION_SOURCE_METADATA_FEATURE,
        display, positionSource, &enabled);
    assert(withBatteryMode == bothSize + 3);
    assert(output[15] == 4 && output[25] == 5 && output[bothSize] == 6 &&
           output[bothSize + 1] == 1 && output[bothSize + 2] == enabled);
  }
  // A phone-only board reports flags 1 and module 0.
  const uint8_t phoneOnly[] = {1, 1, 0, 0};
  assert(device_capabilities_protocol::encodeCap2(
             0, nullptr, false, output, sizeof(output), nullptr, 0,
             ride_ble_protocol_generated::EXTENDED_POSITION_SOURCE_METADATA_FEATURE,
             nullptr, phoneOnly) == sizeof(expectedPositionSource));
  assert(output[18] == 1 && output[19] == 0);
  // Capacity one byte short of the record fails closed.
  assert(device_capabilities_protocol::encodeCap2(
             0, nullptr, false, output, sizeof(expectedPositionSource) - 1,
             nullptr, 0,
             ride_ble_protocol_generated::EXTENDED_POSITION_SOURCE_METADATA_FEATURE,
             nullptr, phoneOnly) == 0);
  // Device language (CAP2 record 7, extended bit 14, client version 43):
  // version, u16le available languages, active LanguageId, letter set. It
  // follows every other record, and every CAP2 client receives it.
  static_assert(ride_ble_protocol_generated::DEVICE_LANGUAGE_TLV_TYPE == 7);
  static_assert(ride_ble_protocol_generated::DEVICE_LANGUAGE_SETTING_ID == 42);
  static_assert(ride_ble_protocol_generated::EXTENDED_DEVICE_LANGUAGE_V1_FEATURE ==
                (1UL << 14));
  static_assert(ride_ble_protocol_generated::
                    EXTENDED_DEVICE_LANGUAGE_V1_MINIMUM_CLIENT_VERSION == 43);
  static_assert(ride_ble_protocol_generated::CURRENT_CLIENT_VERSION == 44);
  static_assert((ride_ble_protocol_generated::EXTENDED_DEVICE_LANGUAGE_V1_FEATURE &
                 (ride_ble_protocol_generated::EXTENDED_EXPLICIT_LEASE_FEATURE |
                  ride_ble_protocol_generated::EXTENDED_MUSIC_LIFECYCLE_FEATURE)) == 0);
  static_assert(device_capabilities_protocol::DEVICE_LANGUAGE_TLV_BYTES == 7);
  static_assert(device_capabilities_protocol::CAP2_MAX_BYTES == 62);
  assert(!device_capabilities_protocol::supportsDeviceLanguage(9));
  assert(device_capabilities_protocol::supportsDeviceLanguage(10));
  assert(device_capabilities_protocol::supportsDeviceLanguage(27));
  assert(device_capabilities_protocol::supportsDeviceLanguage(41));
  assert(device_capabilities_protocol::supportsDeviceLanguage(42));
  assert(device_capabilities_protocol::supportsDeviceLanguage(43));
  uint8_t language[5]{};
  // English and French in the image, French active, Central European letters.
  assert(device_capabilities_protocol::encodeDeviceLanguageRecord(
      (1u << 0) | (1u << 3), 3, 2, language, sizeof(language)));
  assert(language[0] == 1 && language[1] == 0x09 && language[2] == 0 &&
         language[3] == 3 && language[4] == 2);
  // Chinese bits reach the high byte.
  assert(device_capabilities_protocol::encodeDeviceLanguageRecord(
      0x0061, 6, 2, language, sizeof(language)));
  assert(language[1] == 0x61 && language[2] == 0x00 && language[3] == 6);
  assert(device_capabilities_protocol::encodeDeviceLanguageRecord(
      0x7F, 0, 0, language, sizeof(language)));
  assert(language[1] == 0x7F && language[2] == 0x00);
  // English is always there, the active language must be in the set, and the
  // payload needs its five bytes.
  assert(!device_capabilities_protocol::encodeDeviceLanguageRecord(
      0x08, 3, 0, language, sizeof(language)));
  assert(!device_capabilities_protocol::encodeDeviceLanguageRecord(
      0x01, 3, 0, language, sizeof(language)));
  assert(!device_capabilities_protocol::encodeDeviceLanguageRecord(
      0x01, 0, 0, language, 4));
  assert(!device_capabilities_protocol::encodeDeviceLanguageRecord(
      0x01, 0, 0, nullptr, 5));
  {
    const uint8_t englishOnly[] = {1, 0x01, 0x00, 0, 0};
    const bool saving = true;
    uint8_t response[device_capabilities_protocol::
                         CAP2_MAX_BYTES_WITH_NAVIGATION_BATTERY_SAVING]{};
    const size_t withoutLanguage = device_capabilities_protocol::encodeCap2(
        0, nullptr, false, response, sizeof(response), nullptr, 0,
        ride_ble_protocol_generated::EXTENDED_DEVICE_LANGUAGE_V1_FEATURE,
        nullptr, nullptr, &saving);
    assert(withoutLanguage == 9 + 6 + 3);
    const size_t withLanguage = device_capabilities_protocol::encodeCap2(
        0, nullptr, false, response, sizeof(response), nullptr, 0,
        ride_ble_protocol_generated::EXTENDED_DEVICE_LANGUAGE_V1_FEATURE,
        nullptr, nullptr, &saving, englishOnly);
    assert(withLanguage == withoutLanguage + 7);
    // Extended word, then Battery Saving, then the language record last.
    assert(response[9] == 3 && response[12] == 0x40);
    assert(response[15] == 6 && response[17] == 1);
    assert(response[18] == 7 && response[19] == 5 && response[20] == 1 &&
           response[21] == 1 && response[22] == 0 && response[23] == 0 &&
           response[24] == 0);
    // Without Battery Saving the record follows the extended word.
    assert(device_capabilities_protocol::encodeCap2(
               0, nullptr, false, response, sizeof(response), nullptr, 0,
               ride_ble_protocol_generated::EXTENDED_DEVICE_LANGUAGE_V1_FEATURE,
               nullptr, nullptr, nullptr, englishOnly) == 9 + 6 + 7);
    assert(response[15] == 7 && response[16] == 5);
    // One byte short of the record fails closed.
    assert(device_capabilities_protocol::encodeCap2(
               0, nullptr, false, response, 9 + 6 + 6, nullptr, 0,
               ride_ble_protocol_generated::EXTENDED_DEVICE_LANGUAGE_V1_FEATURE,
               nullptr, nullptr, nullptr, englishOnly) == 0);
    // The map theme (CAP2 record 8, map setting 43) follows every other
    // record and leaves their bytes alone.
    static_assert(ride_ble_protocol_generated::MAP_THEME_TLV_TYPE == 8);
    static_assert(ride_ble_protocol_generated::MAP_THEME_SETTING_ID == 43);
    const uint8_t day =
        static_cast<uint8_t>(ride_ble_protocol_generated::MapTheme::Day);
    uint8_t themed[sizeof(response)]{};
    assert(device_capabilities_protocol::encodeCap2(
               0, nullptr, false, response, sizeof(response), nullptr, 0,
               ride_ble_protocol_generated::EXTENDED_DEVICE_LANGUAGE_V1_FEATURE,
               nullptr, nullptr, &saving, englishOnly) == withLanguage);
    assert(device_capabilities_protocol::encodeCap2(
               0, nullptr, false, themed, sizeof(themed), nullptr, 0,
               ride_ble_protocol_generated::EXTENDED_DEVICE_LANGUAGE_V1_FEATURE,
               nullptr, nullptr, &saving, englishOnly, &day) ==
           withLanguage + 3);
    for (size_t index = 0; index < withLanguage; ++index)
      assert(themed[index] == response[index]);
    assert(themed[withLanguage] == 8 && themed[withLanguage + 1] == 1 &&
           themed[withLanguage + 2] == 1);
    assert(device_capabilities_protocol::encodeCap2(
               0, nullptr, false, themed, withLanguage + 2, nullptr, 0,
               ride_ble_protocol_generated::EXTENDED_DEVICE_LANGUAGE_V1_FEATURE,
               nullptr, nullptr, &saving, englishOnly, &day) == 0);
  }
  // E-paper draws the European languages.
  static_assert((device_capabilities_protocol::epaper_policy::
                     SUPPORTED_EXTENDED_FEATURES &
                 ride_ble_protocol_generated::EXTENDED_DEVICE_LANGUAGE_V1_FEATURE) != 0);
  std::cout << "device capabilities protocol tests passed\n";
  return 0;
}
