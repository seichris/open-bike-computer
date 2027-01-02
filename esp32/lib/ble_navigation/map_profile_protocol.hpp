#pragma once

#include <stdint.h>
#include "firmware_diagnostics_config.hpp"
#include "ride_ble_protocol.generated.hpp"
#include "../renderer_tuning/map_visual_style.hpp"

#ifndef MAP_STABLE_CAMERA
#define MAP_STABLE_CAMERA 0
#endif

// Nearby remains a development qualification path until both physical board
// families have passed the signed-map, query, touch, and edge-layout gates.
#ifndef MAP_POIS_RUNTIME_ENABLED
#define MAP_POIS_RUNTIME_ENABLED 0
#endif

namespace map_profile_protocol {

constexpr uint8_t CAPABILITY_MASK = 1 << 3;
constexpr uint8_t CLIENT_VERSION = 2;
constexpr uint8_t EXTENDED_VISIBILITY_CAPABILITY_MASK = 1 << 4;
constexpr uint8_t EXTENDED_VISIBILITY_CLIENT_VERSION = 3;
constexpr uint8_t BIRDS_EYE_EXTENDED_CAPABILITY_MASK = 1 << 0;
constexpr uint8_t BIRDS_EYE_CLIENT_VERSION = 7;
constexpr uint8_t BIRDS_EYE_PERSPECTIVE_EXTENDED_CAPABILITY_MASK = 1 << 1;
constexpr uint8_t BIRDS_EYE_PERSPECTIVE_CLIENT_VERSION = 8;
constexpr uint8_t BIRDS_EYE_STRONGER_PERSPECTIVE_EXTENDED_CAPABILITY_MASK =
    1 << 2;
constexpr uint8_t BIRDS_EYE_STRONGER_PERSPECTIVE_CLIENT_VERSION = 9;
constexpr uint8_t MAP_NAVIGATION_BIRDS_EYE_SETTING_ID = 25;
constexpr uint8_t MAP_NAVIGATION_BIRDS_EYE_PERSPECTIVE_SETTING_ID = 26;
constexpr uint8_t MAP_LABEL_DENSITY_SETTING_ID = 27;
constexpr uint8_t MAP_LABEL_LANGUAGE_MODE_SETTING_ID = 28;
constexpr uint8_t MAP_LABEL_TEXT_SIZE_SETTING_ID = 29;
constexpr uint8_t MAP_LABEL_ORIENTATION_SETTING_ID = 30;
constexpr uint8_t MAP_NAVIGATION_LABEL_DENSITY_SETTING_ID = 31;
constexpr uint8_t MAP_NAVIGATION_LABEL_LANGUAGE_MODE_SETTING_ID = 32;
constexpr uint8_t MAP_NAVIGATION_LABEL_TEXT_SIZE_SETTING_ID = 33;
constexpr uint8_t MAP_NAVIGATION_LABEL_ORIENTATION_SETTING_ID = 34;
constexpr uint8_t MAP_NAVIGATION_3D_BUILDINGS_SETTING_ID = 35;
constexpr uint8_t MAP_NAVIGATION_ROTATION_SETTING_ID = 37;
constexpr uint8_t MAP_NAVIGATION_BATTERY_SAVING_SETTING_ID =
    ride_ble_protocol_generated::NAVIGATION_BATTERY_SAVING_SETTING_ID;
constexpr uint8_t MAP_THEME_SETTING_ID =
    ride_ble_protocol_generated::MAP_THEME_SETTING_ID;
static_assert(
    static_cast<uint8_t>(map_visual_style::Theme::Night) ==
            static_cast<uint8_t>(ride_ble_protocol_generated::MapTheme::Night) &&
        static_cast<uint8_t>(map_visual_style::Theme::Day) ==
            static_cast<uint8_t>(ride_ble_protocol_generated::MapTheme::Day),
    "map_visual_style::Theme numbers are the contract's");
constexpr bool STABLE_CAMERA_ENABLED = MAP_STABLE_CAMERA != 0;

constexpr bool movesMapWithRider(bool boardSupportsMotion, bool batterySaving,
                                 bool followRecording, bool arrowRecording) {
  return followRecording || (boardSupportsMotion && !batterySaving && !arrowRecording);
}
constexpr bool POIS_RUNTIME_ENABLED = MAP_POIS_RUNTIME_ENABLED != 0;

inline uint8_t navigationRotation(int32_t value) {
  return value == 0 ? 0 : 1;
}

inline bool guidanceCourseUp(bool navigating, uint8_t preference) {
  return navigating && (!STABLE_CAMERA_ENABLED || preference != 0);
}
constexpr uint8_t MAP_NAVIGATION_DEFAULT_BIRDS_EYE_PERSPECTIVE = 1;
constexpr uint8_t DEFAULT_STREET_WIDTH = 4;
constexpr uint8_t MAP_DEFAULT_DETAIL_LEVEL = 2;
constexpr uint8_t MAP_DEFAULT_ROUTE_LINE_WIDTH = 15;
constexpr uint8_t NEARBY_DEFAULT_ROUTE_LINE_WIDTH = 4;
constexpr uint8_t MAP_DEFAULT_ZOOM_LEVEL = 3;
constexpr uint8_t MAP_NAVIGATION_DEFAULT_ROUTE_LINE_WIDTH =
    MAP_DEFAULT_ROUTE_LINE_WIDTH;
constexpr uint8_t MAP_NAVIGATION_DEFAULT_ZOOM_LEVEL = 3;
// Defaults only: a label density the rider has chosen is stored and wins.
constexpr uint8_t DEFAULT_LABEL_DENSITY =
    map_visual_style::kDefaultStyle.denserLabelDefaults() ? 3 : 2;
constexpr uint8_t MAP_NAVIGATION_DEFAULT_LABEL_DENSITY =
    map_visual_style::kDefaultStyle.denserLabelDefaults() ? 3 : 0;
constexpr uint8_t DEFAULT_LABEL_LANGUAGE_MODE = 2;
constexpr uint8_t DEFAULT_LABEL_TEXT_SIZE = 0;
constexpr uint8_t DEFAULT_LABEL_ORIENTATION = 1;

constexpr uint32_t VISIBILITY_BUILDINGS = 1u << 0;
constexpr uint32_t VISIBILITY_GREEN_SPACE = 1u << 1;
constexpr uint32_t VISIBILITY_PATHS = 1u << 2;
constexpr uint32_t VISIBILITY_MAJOR_ROADS = 1u << 3;
constexpr uint32_t VISIBILITY_LOCAL_STREETS = 1u << 4;
constexpr uint32_t VISIBILITY_WATER = 1u << 5;
constexpr uint32_t VISIBILITY_RAILWAYS = 1u << 6;
constexpr uint32_t VISIBILITY_OTHER_AREAS = 1u << 7;
constexpr uint32_t VISIBILITY_ROUTE_OVERLAY = 1u << 8;
constexpr uint32_t VISIBILITY_POSITION_MARKER = 1u << 9;
constexpr uint32_t VISIBILITY_SERVICE_ROADS = 1u << 10;
constexpr uint32_t VISIBILITY_TRACKS = 1u << 11;
constexpr uint32_t VISIBILITY_EXTENDED_MARKER = 1u << 12;
constexpr uint32_t VISIBILITY_CONTOURS = 1u << 13;
constexpr uint32_t TERRAIN_EXPERIMENT_MASK = 0x3c000;
#if FIRMWARE_DIAGNOSTICS
constexpr uint32_t VISIBILITY_TERRAIN = TERRAIN_EXPERIMENT_MASK;
#else
constexpr uint32_t VISIBILITY_TERRAIN = 0;
#endif
constexpr uint32_t VISIBILITY_NAVIGATION_TERRAIN = VISIBILITY_TERRAIN & (1u << 17);
constexpr uint32_t NON_NAVIGATION_TERRAIN =
    TERRAIN_EXPERIMENT_MASK & ~VISIBILITY_NAVIGATION_TERRAIN;
constexpr uint32_t VISIBILITY_POI_SHOPS = 1u << 18;
constexpr uint32_t VISIBILITY_POI_RESTAURANTS_AND_CAFES = 1u << 19;
constexpr uint32_t VISIBILITY_POI_PUBLIC_TOILETS = 1u << 20;
constexpr uint32_t VISIBILITY_POI_GAS_STATIONS = 1u << 21;
constexpr uint32_t VISIBILITY_POI_BICYCLE_SERVICES = 1u << 22;
constexpr uint32_t VISIBILITY_POI_MASK =
    VISIBILITY_POI_SHOPS | VISIBILITY_POI_RESTAURANTS_AND_CAFES |
    VISIBILITY_POI_PUBLIC_TOILETS | VISIBILITY_POI_GAS_STATIONS |
    VISIBILITY_POI_BICYCLE_SERVICES;
constexpr uint32_t VISIBILITY_LEGACY_FEATURE_MASK = 0xFF;
constexpr uint32_t VISIBILITY_EXTENDED_FEATURE_MASK =
    VISIBILITY_LEGACY_FEATURE_MASK | VISIBILITY_SERVICE_ROADS |
    VISIBILITY_TRACKS | VISIBILITY_POI_MASK;
#ifdef WAVESHARE_EPAPER_397
// A one-bit threshold turns index contours into road-like strokes, drops minor
// contours and terrain shading, and terrain height mode hides the route. The
// board reads maps carrying these layers but never draws them.
constexpr uint32_t BOARD_UNDRAWN_VISIBILITY =
    VISIBILITY_CONTOURS | TERRAIN_EXPERIMENT_MASK | VISIBILITY_POI_MASK;
#else
constexpr uint32_t BOARD_UNDRAWN_VISIBILITY = 0;
#endif
constexpr uint32_t VISIBILITY_RENDER_FEATURE_MASK =
    ((VISIBILITY_EXTENDED_FEATURE_MASK & ~VISIBILITY_POI_MASK) |
     VISIBILITY_CONTOURS | VISIBILITY_TERRAIN |
     (POIS_RUNTIME_ENABLED ? VISIBILITY_POI_MASK : 0U)) &
    ~BOARD_UNDRAWN_VISIBILITY;
constexpr uint32_t MAP_DEFAULT_VISIBILITY_MASK =
    VISIBILITY_EXTENDED_FEATURE_MASK &
    ~(POIS_RUNTIME_ENABLED ? 0U : VISIBILITY_POI_MASK);
constexpr uint32_t MAP_DEFAULT_PERSISTED_VISIBILITY_MASK =
    MAP_DEFAULT_VISIBILITY_MASK | VISIBILITY_EXTENDED_MARKER;
constexpr uint32_t VISIBILITY_OVERLAY_MASK =
    VISIBILITY_ROUTE_OVERLAY | VISIBILITY_POSITION_MARKER;
constexpr uint8_t MAP_NAVIGATION_DEFAULT_DETAIL_LEVEL = 0;
constexpr uint32_t MAP_NAVIGATION_DEFAULT_VISIBILITY_MASK =
    VISIBILITY_BUILDINGS | VISIBILITY_MAJOR_ROADS | VISIBILITY_LOCAL_STREETS |
    VISIBILITY_WATER;

inline bool clientSupportsIndependentProfiles(uint8_t clientVersion) {
  return clientVersion >= CLIENT_VERSION;
}

inline bool clientSupportsExtendedVisibility(uint8_t clientVersion) {
  return clientVersion >= EXTENDED_VISIBILITY_CLIENT_VERSION;
}

inline bool clientSupportsBirdsEyeProjection(uint8_t clientVersion) {
  return clientVersion >= BIRDS_EYE_CLIENT_VERSION;
}

inline bool clientSupportsBirdsEyePerspective(uint8_t clientVersion) {
  return clientVersion >= BIRDS_EYE_PERSPECTIVE_CLIENT_VERSION;
}

inline bool clientSupportsStrongerBirdsEyePerspective(uint8_t clientVersion) {
  return clientVersion >= BIRDS_EYE_STRONGER_PERSPECTIVE_CLIENT_VERSION;
}

inline uint8_t extendedCapabilityFlagsForClient(uint8_t clientVersion) {
  uint8_t flags = 0;
  if (clientSupportsBirdsEyeProjection(clientVersion))
    flags |= BIRDS_EYE_EXTENDED_CAPABILITY_MASK;
  if (clientSupportsBirdsEyePerspective(clientVersion))
    flags |= BIRDS_EYE_PERSPECTIVE_EXTENDED_CAPABILITY_MASK;
  if (clientSupportsStrongerBirdsEyePerspective(clientVersion))
    flags |= BIRDS_EYE_STRONGER_PERSPECTIVE_EXTENDED_CAPABILITY_MASK;
  return flags;
}

inline uint32_t normalizedFeatureVisibilityMask(uint32_t mask) {
  uint32_t normalized = mask & (VISIBILITY_LEGACY_FEATURE_MASK | VISIBILITY_CONTOURS | VISIBILITY_TERRAIN);
  if ((mask & VISIBILITY_EXTENDED_MARKER) != 0) {
    normalized |= mask &
                  (VISIBILITY_SERVICE_ROADS | VISIBILITY_TRACKS |
                   (POIS_RUNTIME_ENABLED ? VISIBILITY_POI_MASK : 0U));
  } else {
    if ((normalized & VISIBILITY_LOCAL_STREETS) != 0)
      normalized |= VISIBILITY_SERVICE_ROADS;
    if ((normalized & VISIBILITY_PATHS) != 0)
      normalized |= VISIBILITY_TRACKS;
  }
  return normalized & ~BOARD_UNDRAWN_VISIBILITY;
}

inline uint32_t visibilityMaskForMapVersion(uint32_t mask,
                                            uint8_t mapVersion) {
  if (mapVersion < 5)
    mask &= ~VISIBILITY_CONTOURS;
  if (mapVersion < 6 || !POIS_RUNTIME_ENABLED)
    mask &= ~VISIBILITY_POI_MASK;
  if (mapVersion >= 2)
    return mask;

  const uint32_t localAndService =
      VISIBILITY_LOCAL_STREETS | VISIBILITY_SERVICE_ROADS;
  const uint32_t pathsAndTracks = VISIBILITY_PATHS | VISIBILITY_TRACKS;
  if ((mask & localAndService) != 0)
    mask |= localAndService;
  else
    mask &= ~localAndService;
  if ((mask & pathsAndTracks) != 0)
    mask |= pathsAndTracks;
  else
    mask &= ~pathsAndTracks;
  return mask;
}

inline bool isServiceRoadTypeId(uint8_t typeId) { return typeId == 10; }

inline bool isTrackTypeId(uint8_t typeId) { return typeId == 50; }

constexpr bool isPathTypeId(uint8_t typeId) {
  return typeId > 50 && typeId < 100;
}

inline bool isLocalStreetTypeId(uint8_t typeId) {
  return typeId >= 6 && typeId < 50 && !isServiceRoadTypeId(typeId);
}

inline bool isIndependentSetting(uint8_t settingId) {
  return (settingId >= 16 && settingId <= 22) ||
         (settingId >= MAP_NAVIGATION_LABEL_DENSITY_SETTING_ID &&
          settingId <= MAP_NAVIGATION_LABEL_ORIENTATION_SETTING_ID) ||
         settingId == MAP_NAVIGATION_3D_BUILDINGS_SETTING_ID ||
         settingId == MAP_NAVIGATION_ROTATION_SETTING_ID;
}

inline bool isLabelSetting(uint8_t settingId) {
  return settingId >= MAP_LABEL_DENSITY_SETTING_ID &&
         settingId <= MAP_NAVIGATION_LABEL_ORIENTATION_SETTING_ID;
}

inline bool isLegacySetting(uint8_t settingId) {
  return settingId == 1 || settingId == 2 || settingId == 3 ||
         settingId == 7 || settingId == 8 || settingId == 9 ||
         settingId == 10;
}

inline bool shouldMirrorLegacySetting(uint8_t settingId,
                                      bool independentProfilesEnabled) {
  return isLegacySetting(settingId) && !independentProfilesEnabled;
}

inline bool shouldApplyMirroredZoomToMapNavigation(
    bool mirrorLegacySetting, bool mapNavigationActive) {
  return mirrorLegacySetting && mapNavigationActive;
}

inline int32_t clampValue(uint8_t settingId, int32_t value) {
  int32_t minimum = 0;
  int32_t maximum = 0;
  switch (settingId) {
  case MAP_NAVIGATION_ROTATION_SETTING_ID:
    return navigationRotation(value);
  case 1:
  case 16:
    maximum = 50;
    break;
  case 2:
  case 17:
    maximum = 2;
    break;
  case 3:
  case 18:
    minimum = 2;
    maximum = 48;
    break;
  case 7:
  case 19:
    maximum = 5;
    break;
  case 9:
  case 21:
    minimum = 1 - DEFAULT_STREET_WIDTH;
    maximum = 24 - DEFAULT_STREET_WIDTH;
    break;
  case 10:
  case 22:
    minimum = 1;
    maximum = 5;
    break;
  case MAP_NAVIGATION_BIRDS_EYE_SETTING_ID:
    maximum = 1;
    break;
  case MAP_NAVIGATION_BIRDS_EYE_PERSPECTIVE_SETTING_ID:
    maximum = 4;
    break;
  case MAP_LABEL_DENSITY_SETTING_ID:
  case MAP_NAVIGATION_LABEL_DENSITY_SETTING_ID:
    maximum = 3;
    break;
  case MAP_LABEL_LANGUAGE_MODE_SETTING_ID:
  case MAP_NAVIGATION_LABEL_LANGUAGE_MODE_SETTING_ID:
  case MAP_LABEL_TEXT_SIZE_SETTING_ID:
  case MAP_NAVIGATION_LABEL_TEXT_SIZE_SETTING_ID:
    maximum = 2;
    break;
  case MAP_LABEL_ORIENTATION_SETTING_ID:
  case MAP_NAVIGATION_LABEL_ORIENTATION_SETTING_ID:
  case MAP_NAVIGATION_3D_BUILDINGS_SETTING_ID:
    maximum = 1;
    break;
  default:
    return value;
  }
  return value < minimum ? minimum : (value > maximum ? maximum : value);
}

inline int32_t clampAbsoluteStreetWidth(int32_t width) {
  return width < 1 ? 1 : (width > 24 ? 24 : width);
}

inline int32_t absoluteStreetWidthFromLegacyBoost(int32_t boost) {
  return clampAbsoluteStreetWidth(DEFAULT_STREET_WIDTH + boost);
}

inline int32_t legacyStreetWidthBoostFromAbsolute(int32_t width) {
  return clampAbsoluteStreetWidth(width) - DEFAULT_STREET_WIDTH;
}

// Apply the rider's adjustment to each exported street class width.
inline uint8_t streetWidthForClass(uint8_t classWidth, uint8_t widthSetting) {
  const int32_t baseWidth = classWidth == 0 ? 1 : classWidth;
  return static_cast<uint8_t>(clampAbsoluteStreetWidth(
      baseWidth + legacyStreetWidthBoostFromAbsolute(widthSetting)));
}

template <typename Profile>
inline const Profile &select(const Profile &mapStyle,
                             const Profile &mapNavigationStyle,
                             bool mapNavigationActive) {
  return mapNavigationActive ? mapNavigationStyle : mapStyle;
}

} // namespace map_profile_protocol
