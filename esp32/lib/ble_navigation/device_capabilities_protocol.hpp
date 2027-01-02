#pragma once

#include "ride_ble_protocol.generated.hpp"

#include <stddef.h>
#include <stdint.h>

namespace device_capabilities_protocol {
constexpr uint8_t EXPLICIT_LEASE_CLIENT_VERSION =
    ride_ble_protocol_generated::EXTENDED_EXPLICIT_LEASE_MINIMUM_CLIENT_VERSION;
constexpr uint8_t TWO_LINK_CLIENT_VERSION =
    ride_ble_protocol_generated::EXTENDED_MUSIC_LIFECYCLE_MINIMUM_CLIENT_VERSION;


constexpr uint8_t CAP2_CLIENT_VERSION =
    ride_ble_protocol_generated::STREET_LABELS_MINIMUM_CLIENT_VERSION;
constexpr uint8_t EXPLICIT_INVALID_GPS_HEADING_CLIENT_VERSION =
    ride_ble_protocol_generated::
        EXPLICIT_INVALID_GPS_HEADING_MINIMUM_CLIENT_VERSION;
constexpr uint8_t SCOPED_WATCH_CONTROLLER_CLIENT_VERSION =
    ride_ble_protocol_generated::
        SCOPED_WATCH_CONTROLLER_MINIMUM_CLIENT_VERSION;
constexpr uint8_t RIDE_AUTOMATION_V2_CLIENT_VERSION =
    ride_ble_protocol_generated::RIDE_AUTOMATION_V2_MINIMUM_CLIENT_VERSION;
constexpr uint8_t REMOTE_DEVICE_DEBUG_CLIENT_VERSION =
    ride_ble_protocol_generated::REMOTE_DEVICE_DEBUG_MINIMUM_CLIENT_VERSION;
constexpr uint8_t GPS_POSITION_QUALITY_V1_CLIENT_VERSION =
    ride_ble_protocol_generated::
        GPS_POSITION_QUALITY_V1_MINIMUM_CLIENT_VERSION;
constexpr uint8_t RENDERER_DIAGNOSTICS_CLIENT_VERSION =
    ride_ble_protocol_generated::RENDERER_DIAGNOSTICS_MINIMUM_CLIENT_VERSION;
constexpr uint8_t AUTOMATIC_DISPLAY_OFF_CLIENT_VERSION =
    ride_ble_protocol_generated::AUTOMATIC_DISPLAY_OFF_MINIMUM_CLIENT_VERSION;
constexpr uint8_t DISPLAY_INACTIVITY_TIMEOUTS_CLIENT_VERSION =
    ride_ble_protocol_generated::
        DISPLAY_INACTIVITY_TIMEOUTS_MINIMUM_CLIENT_VERSION;
constexpr uint8_t RIDE_DIAGNOSTICS_CLIENT_VERSION =
    ride_ble_protocol_generated::RIDE_DIAGNOSTICS_MINIMUM_CLIENT_VERSION;
constexpr uint8_t DETAILED_RIDE_DIAGNOSTICS_CLIENT_VERSION =
    ride_ble_protocol_generated::
        DETAILED_RIDE_DIAGNOSTICS_MINIMUM_CLIENT_VERSION;
constexpr uint8_t RIDE_DELIVERY_ACK_CLIENT_VERSION =
    ride_ble_protocol_generated::RIDE_DELIVERY_ACK_MINIMUM_CLIENT_VERSION;
constexpr uint8_t MAP_POIS_CLIENT_VERSION =
    ride_ble_protocol_generated::EXTENDED_MAP_POIS_MINIMUM_CLIENT_VERSION;
constexpr uint8_t WORLD_RADIO_CLIENT_VERSION =
    ride_ble_protocol_generated::WORLD_RADIO_MINIMUM_CLIENT_VERSION;
constexpr uint8_t SCREEN_CONFIGURATION_CLIENT_VERSION =
    ride_ble_protocol_generated::SCREEN_CONFIGURATION_V1_MINIMUM_CLIENT_VERSION;
constexpr uint8_t RENDERER_BENCHMARK_SAMPLE_CLIENT_VERSION =
    ride_ble_protocol_generated::
        RENDERER_BENCHMARK_SAMPLE_MINIMUM_CLIENT_VERSION;
constexpr uint8_t WATCH_GPS_MOTION_EVIDENCE_V1_CLIENT_VERSION =
    ride_ble_protocol_generated::
        WATCH_GPS_MOTION_EVIDENCE_V1_MINIMUM_CLIENT_VERSION;
constexpr uint8_t TOPOGRAPHIC_CONTOURS_CLIENT_VERSION =
    ride_ble_protocol_generated::TOPOGRAPHIC_CONTOURS_MINIMUM_CLIENT_VERSION;
constexpr uint8_t CAP2_SCHEMA_VERSION =
    ride_ble_protocol_generated::CAPABILITY_SCHEMA_VERSION;
constexpr uint32_t STREET_LABELS_FEATURE =
    ride_ble_protocol_generated::STREET_LABELS_FEATURE;
constexpr uint32_t BIRDS_EYE_MAP_NAVIGATION_FEATURE =
    ride_ble_protocol_generated::BIRDS_EYE_MAP_NAVIGATION_FEATURE;
constexpr uint32_t BIRDS_EYE_PERSPECTIVE_FEATURE =
    ride_ble_protocol_generated::BIRDS_EYE_PERSPECTIVE_FEATURE;
constexpr uint32_t BIRDS_EYE_STRONGER_PERSPECTIVE_FEATURE =
    ride_ble_protocol_generated::BIRDS_EYE_STRONGER_PERSPECTIVE_FEATURE;
constexpr uint32_t OSM_3D_BUILDINGS_FEATURE =
    ride_ble_protocol_generated::OSM_3D_BUILDINGS_FEATURE;
constexpr uint32_t EXPLICIT_INVALID_GPS_HEADING_FEATURE =
    ride_ble_protocol_generated::EXPLICIT_INVALID_GPS_HEADING_FEATURE;
// Complete scoped Watch-controller authentication and exclusive writer-lease
// contract. Runtime capability encoding keeps this bit clear if the durable
// controller store does not boot cleanly.
constexpr uint32_t SCOPED_WATCH_CONTROLLER_FEATURE =
    ride_ble_protocol_generated::SCOPED_WATCH_CONTROLLER_FEATURE;
constexpr uint32_t RIDE_AUTOMATION_V2_FEATURE =
    ride_ble_protocol_generated::RIDE_AUTOMATION_V2_FEATURE;
constexpr uint32_t REMOTE_DEVICE_DEBUG_FEATURE =
    ride_ble_protocol_generated::REMOTE_DEVICE_DEBUG_FEATURE;
constexpr uint32_t GPS_POSITION_QUALITY_V1_FEATURE =
    ride_ble_protocol_generated::GPS_POSITION_QUALITY_V1_FEATURE;
constexpr uint32_t RENDERER_DIAGNOSTICS_FEATURE =
    ride_ble_protocol_generated::RENDERER_DIAGNOSTICS_FEATURE;
// Connected-display inactivity control (setting ID 36).
constexpr uint32_t AUTOMATIC_DISPLAY_OFF_FEATURE =
    ride_ble_protocol_generated::AUTOMATIC_DISPLAY_OFF_FEATURE;
constexpr uint32_t DISPLAY_INACTIVITY_TIMEOUTS_FEATURE =
    ride_ble_protocol_generated::DISPLAY_INACTIVITY_TIMEOUTS_FEATURE;
constexpr uint32_t RIDE_DIAGNOSTICS_FEATURE =
    ride_ble_protocol_generated::RIDE_DIAGNOSTICS_FEATURE;
constexpr uint32_t DETAILED_RIDE_DIAGNOSTICS_FEATURE =
    ride_ble_protocol_generated::DETAILED_RIDE_DIAGNOSTICS_FEATURE;
constexpr uint32_t RIDE_DELIVERY_ACK_FEATURE =
    ride_ble_protocol_generated::RIDE_DELIVERY_ACK_FEATURE;
constexpr uint32_t MAP_POIS_FEATURE =
    ride_ble_protocol_generated::EXTENDED_MAP_POIS_FEATURE;
constexpr uint32_t WORLD_RADIO_FEATURE =
    ride_ble_protocol_generated::WORLD_RADIO_FEATURE;
constexpr uint32_t SCREEN_CONFIGURATION_FEATURE =
    ride_ble_protocol_generated::SCREEN_CONFIGURATION_V1_FEATURE;
constexpr uint32_t RENDERER_BENCHMARK_SAMPLE_FEATURE =
    ride_ble_protocol_generated::RENDERER_BENCHMARK_SAMPLE_FEATURE;
constexpr uint32_t WATCH_GPS_MOTION_EVIDENCE_V1_FEATURE =
    ride_ble_protocol_generated::WATCH_GPS_MOTION_EVIDENCE_V1_FEATURE;
constexpr uint32_t TOPOGRAPHIC_CONTOURS_FEATURE =
    ride_ble_protocol_generated::TOPOGRAPHIC_CONTOURS_FEATURE;
constexpr uint32_t MAP_NAVIGATION_ORIENTATION_FEATURE =
    ride_ble_protocol_generated::MAP_NAVIGATION_ORIENTATION_FEATURE;
constexpr uint8_t MAP_NAVIGATION_ORIENTATION_CLIENT_VERSION =
    ride_ble_protocol_generated::MAP_NAVIGATION_ORIENTATION_MINIMUM_CLIENT_VERSION;
inline bool supportsMapPois(uint8_t clientVersion, bool runtimeEnabled,
                            bool screenConfigurationReady) {
  return runtimeEnabled && screenConfigurationReady &&
         clientVersion >= MAP_POIS_CLIENT_VERSION;
}
// Remote screen activation (Siri and Shortcuts) is on in every profile. Only
// a 1.75 developer image has been checked on a board. The 1.75 production
// check is open; the 2.06 and e-paper checks are open with their residual
// risk accepted (docs/ble-protocol.md, "Screen activation"). False restores
// the button/tap-only cycle and makes SCSW an ignored frame again.
inline constexpr bool SCREEN_ACTIVATION_ENABLED = true;
// Activation travels on the screen-configuration characteristic and selects
// configured instances, so it is offered only alongside that feature.
inline bool supportsScreenActivation(uint8_t clientVersion,
                                     bool implementationEnabled,
                                     bool screenConfigurationAdvertised) {
  return implementationEnabled && screenConfigurationAdvertised &&
         clientVersion >= ride_ble_protocol_generated::
                              EXTENDED_SCREEN_ACTIVATION_V1_MINIMUM_CLIENT_VERSION;
}
// The two-line detour display (the saved route drawn under the detour window)
// stays in development profiles until a physical board check; production
// keeps the compatible single line.
#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS
inline constexpr bool ROUTE_REFERENCE_TRACK_ENABLED = true;
#else
inline constexpr bool ROUTE_REFERENCE_TRACK_ENABLED = false;
#endif
// The largest RTK1 frame is offered only when a smaller track still fits one
// protected write; the phone sizes the track to the session's write limit.
inline bool supportsRouteReferenceTrack(uint8_t clientVersion,
                                        bool implementationEnabled,
                                        uint16_t peerMtu) {
  return implementationEnabled &&
         peerMtu >= ride_ble_protocol_generated::ROUTE_REFERENCE_TRACK_MINIMUM_MTU &&
         clientVersion >= ride_ble_protocol_generated::
                              EXTENDED_ROUTE_REFERENCE_TRACK_V1_MINIMUM_CLIENT_VERSION;
}
// The Map + Navigation "Show Street Name" setting is the 20th byte of that
// screen's profile in the screen document, so it rides on screen
// configuration; older clients keep sending 19 bytes (street shown).
inline bool supportsMapNavigationStreetName(uint8_t clientVersion,
                                            bool screenConfiguration) {
  return screenConfiguration &&
         clientVersion >= ride_ble_protocol_generated::
                              EXTENDED_MAP_NAVIGATION_STREET_NAME_MINIMUM_CLIENT_VERSION;
}
// The Map + Navigation guidance size (1-6) is the 21st byte of that profile;
// clients before version 40 keep sending 20 bytes (size 6).
inline bool supportsMapNavigationGuidanceSize(uint8_t clientVersion,
                                              bool screenConfiguration) {
  return screenConfiguration &&
         clientVersion >= ride_ble_protocol_generated::
                              EXTENDED_MAP_NAVIGATION_GUIDANCE_SIZE_MINIMUM_CLIENT_VERSION;
}
inline bool supportsMap3DDetails(uint8_t clientVersion, bool screenConfiguration,
                                 bool styleSupportsDetails) {
  return screenConfiguration && styleSupportsDetails &&
         clientVersion >= ride_ble_protocol_generated::
                              EXTENDED_MAP_3D_DETAILS_MINIMUM_CLIENT_VERSION;
}
// The device's languages (CAP2 record 7, map setting 42, two-part turn
// instructions). Every CAP2 client gets the record: earlier clients skip an
// unknown record and bit, and a Watch at its own client version still needs
// the letter set to spell names. An app from client version 43 on does not
// navigate a Bicino that lacks the bit.
inline bool supportsDeviceLanguage(uint8_t clientVersion) {
  return clientVersion >= CAP2_CLIENT_VERSION;
}
// version, available languages (u16le, bit 1 << LanguageId), active
// LanguageId, letter set.
inline bool encodeDeviceLanguageRecord(uint16_t availableLanguages,
                                       uint8_t activeLanguage,
                                       uint8_t letterSet, uint8_t *output,
                                       size_t capacity) {
  if (output == nullptr ||
      capacity < ride_ble_protocol_generated::DEVICE_LANGUAGE_PAYLOAD_BYTES ||
      activeLanguage >= 16 || (availableLanguages & 1u) == 0 ||
      (availableLanguages & (1u << activeLanguage)) == 0)
    return false;
  output[0] = ride_ble_protocol_generated::DEVICE_LANGUAGE_VERSION;
  output[1] = static_cast<uint8_t>(availableLanguages);
  output[2] = static_cast<uint8_t>(availableLanguages >> 8);
  output[3] = activeLanguage;
  output[4] = letterSet;
  return true;
}
inline bool supportsMapNavigationOrientation(uint8_t clientVersion,
                                              bool implementationEnabled) {
  return implementationEnabled &&
         clientVersion >= MAP_NAVIGATION_ORIENTATION_CLIENT_VERSION;
}
// One-bit e-paper presentation policy. Bits 8, 12 and 30 keep their reader
// meaning (renderer targets 2-4, flat building footprints), so durable maps
// still install; the board never draws a bird's-eye view, LoD1 walls, a
// course-up camera, contours, terrain or POI icons, and has no dimmable
// backlight. Every contract bit must be classified here: a new feature fails
// to compile until someone decides whether this board can honour it.
namespace epaper_policy {
namespace generated = ride_ble_protocol_generated;
constexpr uint32_t UNSUPPORTED_FEATURES =
    generated::BIRDS_EYE_MAP_NAVIGATION_FEATURE |
    generated::BIRDS_EYE_PERSPECTIVE_FEATURE |
    generated::BIRDS_EYE_STRONGER_PERSPECTIVE_FEATURE |
    generated::AUTOMATIC_DISPLAY_OFF_FEATURE |
    generated::MAP_NAVIGATION_ORIENTATION_FEATURE |
    generated::DISPLAY_INACTIVITY_TIMEOUTS_FEATURE |
    generated::TERRAIN_EXPERIMENTS_FEATURE;
constexpr uint32_t SUPPORTED_FEATURES =
    generated::DEVICE_SOUNDS_FEATURE | generated::POWER_BUTTON_HONK_FEATURE |
    generated::POWER_BUTTON_HONK_ACK_FEATURE |
    generated::INDEPENDENT_MAP_PROFILES_FEATURE |
    generated::EXTENDED_MAP_VISIBILITY_FEATURE |
    generated::BATTERY_STATUS_SCREEN_FEATURE |
    generated::DESTINATION_PICKER_FEATURE | generated::WORKOUT_TELEMETRY_FEATURE |
    generated::STREET_LABELS_FEATURE | generated::OSM_3D_BUILDINGS_FEATURE |
    generated::EXPLICIT_INVALID_GPS_HEADING_FEATURE |
    generated::SCOPED_WATCH_CONTROLLER_FEATURE |
    generated::RIDE_AUTOMATION_V2_FEATURE | generated::REMOTE_DEVICE_DEBUG_FEATURE |
    generated::GPS_POSITION_QUALITY_V1_FEATURE |
    generated::RENDERER_DIAGNOSTICS_FEATURE | generated::RIDE_DIAGNOSTICS_FEATURE |
    generated::DETAILED_RIDE_DIAGNOSTICS_FEATURE |
    generated::RIDE_DELIVERY_ACK_FEATURE |
    generated::RENDERER_BENCHMARK_SAMPLE_FEATURE |
    generated::WATCH_GPS_MOTION_EVIDENCE_V1_FEATURE |
    generated::SCREEN_CONFIGURATION_V1_FEATURE | generated::WORLD_RADIO_FEATURE |
    generated::WORKOUT_ZONES_V1_FEATURE | generated::TOPOGRAPHIC_CONTOURS_FEATURE;
constexpr uint32_t UNSUPPORTED_EXTENDED_FEATURES =
    generated::EXTENDED_MAP_3D_DETAILS_FEATURE |
    generated::EXTENDED_MUSIC_LIFECYCLE_FEATURE |
    generated::EXTENDED_MAP_POIS_FEATURE |
    generated::EXTENDED_FINE_HILLSHADE_FEATURE |
    generated::EXTENDED_NAVIGATION_TERRAIN_3D_FEATURE;
constexpr uint32_t SUPPORTED_EXTENDED_FEATURES =
    generated::EXTENDED_EXPLICIT_LEASE_FEATURE |
    generated::EXTENDED_GROUP_RIDERS_V1_FEATURE |
    generated::EXTENDED_FRIEND_MARKER_SCALE_V1_FEATURE |
    generated::EXTENDED_ROUTE_ELEVATION_V1_FEATURE |
    generated::EXTENDED_BOARD_DISPLAY_METADATA_FEATURE |
    generated::EXTENDED_POSITION_SOURCE_METADATA_FEATURE |
    generated::EXTENDED_SCREEN_ACTIVATION_V1_FEATURE |
    // Drawn as a thin black line under the white-haloed guidance line.
    generated::EXTENDED_ROUTE_REFERENCE_TRACK_V1_FEATURE |
    // The board draws the same Map + Navigation overlay.
    generated::EXTENDED_MAP_NAVIGATION_STREET_NAME_FEATURE |
    generated::EXTENDED_MAP_NAVIGATION_GUIDANCE_SIZE_FEATURE |
    // E-paper draws the European languages (plan decision 8).
    generated::EXTENDED_DEVICE_LANGUAGE_V1_FEATURE;
static_assert((UNSUPPORTED_FEATURES & SUPPORTED_FEATURES) == 0 &&
                  (UNSUPPORTED_FEATURES | SUPPORTED_FEATURES) ==
                      generated::ALL_FEATURES,
              "classify every CAP2 feature for the e-paper board");
static_assert((UNSUPPORTED_EXTENDED_FEATURES & SUPPORTED_EXTENDED_FEATURES) == 0 &&
                  (UNSUPPORTED_EXTENDED_FEATURES | SUPPORTED_EXTENDED_FEATURES) ==
                      generated::ALL_EXTENDED_FEATURES,
              "classify every extended CAP2 feature for the e-paper board");
} // namespace epaper_policy

constexpr uint8_t POWER_BUTTON_CONFIG_TLV = 1;
constexpr size_t POWER_BUTTON_CONFIG_BYTES = 3;
constexpr size_t CAP2_BASE_BYTES = 9;
constexpr size_t SCREEN_CONFIGURATION_TLV_BYTES = 16;
constexpr size_t NAVIGATION_BATTERY_SAVING_TLV_BYTES =
    2 + ride_ble_protocol_generated::NAVIGATION_BATTERY_SAVING_PAYLOAD_BYTES;
constexpr size_t EXTENDED_FEATURE_TLV_BYTES = 6;
constexpr size_t BOARD_DISPLAY_TLV_BYTES =
    2 + ride_ble_protocol_generated::BOARD_DISPLAY_PAYLOAD_BYTES;
constexpr size_t POSITION_SOURCE_TLV_BYTES =
    2 + ride_ble_protocol_generated::POSITION_SOURCE_PAYLOAD_BYTES;
constexpr size_t DEVICE_LANGUAGE_TLV_BYTES =
    2 + ride_ble_protocol_generated::DEVICE_LANGUAGE_PAYLOAD_BYTES;
constexpr size_t MAP_THEME_TLV_BYTES =
    2 + ride_ble_protocol_generated::MAP_THEME_PAYLOAD_BYTES;
constexpr size_t CAP2_MAX_BYTES =
    CAP2_BASE_BYTES + 2 + POWER_BUTTON_CONFIG_BYTES +
    SCREEN_CONFIGURATION_TLV_BYTES + EXTENDED_FEATURE_TLV_BYTES +
    BOARD_DISPLAY_TLV_BYTES + POSITION_SOURCE_TLV_BYTES +
    DEVICE_LANGUAGE_TLV_BYTES + MAP_THEME_TLV_BYTES;
constexpr size_t CAP2_MAX_BYTES_WITH_NAVIGATION_BATTERY_SAVING =
    CAP2_MAX_BYTES + NAVIGATION_BATTERY_SAVING_TLV_BYTES;

// Append display, position source, Battery Saving, the device language and the
// map theme in that order. Older responses retain their byte layout when optional
// records are absent.
inline size_t encodeCap2(uint32_t featureFlags, const uint8_t *powerConfig,
                         bool includePowerConfig, uint8_t *output,
                         size_t capacity, const uint8_t *additionalTLV = nullptr,
                         size_t additionalTLVLength = 0,
                         uint32_t extendedFeatureFlags = 0,
                         const uint8_t *displayMetadata = nullptr,
                         const uint8_t *positionSource = nullptr,
                         const bool *navigationBatterySaving = nullptr,
                         const uint8_t *deviceLanguage = nullptr,
                         const uint8_t *mapTheme = nullptr) {
  if (additionalTLVLength > SCREEN_CONFIGURATION_TLV_BYTES)
    return 0;
  const size_t displayBytes =
      displayMetadata != nullptr ? BOARD_DISPLAY_TLV_BYTES : 0;
  const size_t positionBytes =
      positionSource != nullptr ? POSITION_SOURCE_TLV_BYTES : 0;
  const size_t navigationBytes = navigationBatterySaving != nullptr
      ? NAVIGATION_BATTERY_SAVING_TLV_BYTES : 0;
  const size_t languageBytes =
      deviceLanguage != nullptr ? DEVICE_LANGUAGE_TLV_BYTES : 0;
  const size_t themeBytes = mapTheme != nullptr ? MAP_THEME_TLV_BYTES : 0;
  const size_t required = CAP2_BASE_BYTES +
                          (includePowerConfig ? 2 + POWER_BUTTON_CONFIG_BYTES
                                              : 0) +
                          additionalTLVLength +
                          (extendedFeatureFlags != 0 ? EXTENDED_FEATURE_TLV_BYTES : 0) +
                          displayBytes + positionBytes + navigationBytes +
                          languageBytes + themeBytes;
  if (output == nullptr || capacity < required ||
      (includePowerConfig && powerConfig == nullptr) ||
      (additionalTLVLength != 0 && additionalTLV == nullptr))
    return 0;
  output[0] = 'C';
  output[1] = 'A';
  output[2] = 'P';
  output[3] = '2';
  output[4] = CAP2_SCHEMA_VERSION;
  for (uint8_t index = 0; index < 4; ++index)
    output[5 + index] = static_cast<uint8_t>(featureFlags >> (index * 8U));
  if (includePowerConfig) {
    output[9] = POWER_BUTTON_CONFIG_TLV;
    output[10] = POWER_BUTTON_CONFIG_BYTES;
    for (size_t index = 0; index < POWER_BUTTON_CONFIG_BYTES; ++index)
      output[11 + index] = powerConfig[index];
  }
  if (additionalTLVLength != 0) {
    const size_t offset = CAP2_BASE_BYTES +
                          (includePowerConfig
                               ? 2 + POWER_BUTTON_CONFIG_BYTES
                               : 0);
    for (size_t index = 0; index < additionalTLVLength; ++index)
      output[offset + index] = additionalTLV[index];
  }
  if (extendedFeatureFlags != 0) {
    const size_t offset =
        required - themeBytes - languageBytes - navigationBytes -
        positionBytes - displayBytes - EXTENDED_FEATURE_TLV_BYTES;
    output[offset] = ride_ble_protocol_generated::EXTENDED_FEATURE_TLV_TYPE;
    output[offset + 1] = 4;
    for (uint8_t index = 0; index < 4; ++index)
      output[offset + 2 + index] =
          static_cast<uint8_t>(extendedFeatureFlags >> (index * 8U));
  }
  if (displayMetadata != nullptr) {
    const size_t offset =
        required - themeBytes - languageBytes - navigationBytes -
        positionBytes - BOARD_DISPLAY_TLV_BYTES;
    output[offset] = ride_ble_protocol_generated::BOARD_DISPLAY_TLV_TYPE;
    output[offset + 1] = ride_ble_protocol_generated::BOARD_DISPLAY_PAYLOAD_BYTES;
    for (size_t index = 0;
         index < ride_ble_protocol_generated::BOARD_DISPLAY_PAYLOAD_BYTES; ++index)
      output[offset + 2 + index] = displayMetadata[index];
  }
  if (positionSource != nullptr) {
    const size_t offset =
        required - themeBytes - languageBytes - navigationBytes -
        POSITION_SOURCE_TLV_BYTES;
    output[offset] = ride_ble_protocol_generated::POSITION_SOURCE_TLV_TYPE;
    output[offset + 1] =
        ride_ble_protocol_generated::POSITION_SOURCE_PAYLOAD_BYTES;
    for (size_t index = 0;
         index < ride_ble_protocol_generated::POSITION_SOURCE_PAYLOAD_BYTES;
         ++index)
      output[offset + 2 + index] = positionSource[index];
  }
  if (navigationBatterySaving != nullptr) {
    const size_t offset =
        required - themeBytes - languageBytes - navigationBytes;
    output[offset] = ride_ble_protocol_generated::NAVIGATION_BATTERY_SAVING_TLV_TYPE;
    output[offset + 1] = ride_ble_protocol_generated::NAVIGATION_BATTERY_SAVING_PAYLOAD_BYTES;
    output[offset + 2] = *navigationBatterySaving ? 1 : 0;
  }
  if (deviceLanguage != nullptr) {
    const size_t offset = required - themeBytes - languageBytes;
    output[offset] = ride_ble_protocol_generated::DEVICE_LANGUAGE_TLV_TYPE;
    output[offset + 1] = ride_ble_protocol_generated::DEVICE_LANGUAGE_PAYLOAD_BYTES;
    for (size_t index = 0;
         index < ride_ble_protocol_generated::DEVICE_LANGUAGE_PAYLOAD_BYTES;
         ++index)
      output[offset + 2 + index] = deviceLanguage[index];
  }
  if (mapTheme != nullptr) {
    const size_t offset = required - themeBytes;
    output[offset] = ride_ble_protocol_generated::MAP_THEME_TLV_TYPE;
    output[offset + 1] = ride_ble_protocol_generated::MAP_THEME_PAYLOAD_BYTES;
    output[offset + 2] = *mapTheme;
  }
  return required;
}

} // namespace device_capabilities_protocol
