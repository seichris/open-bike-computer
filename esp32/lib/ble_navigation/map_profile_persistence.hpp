#pragma once

#include "map_profile_protocol.hpp"

#include <stdint.h>

namespace map_profile_persistence {

template <typename Store>
inline uint8_t loadNavigationRotation(Store &store) {
  return map_profile_protocol::navigationRotation(
      store.getUChar("navRotMode", 1));
}

template <typename Store>
inline void persistNavigationRotation(Store &store, uint8_t value) {
  store.putUChar("navRotMode", map_profile_protocol::navigationRotation(value));
}

template <typename Store>
inline bool loadBirdsEyeEnabled(Store &store) {
  return store.getBool("navBirdEye", true);
}

template <typename Store>
inline void persistBirdsEyeEnabled(Store &store, bool enabled) {
  store.putBool("navBirdEye", enabled);
}

template <typename Store>
inline uint8_t loadBirdsEyePerspective(Store &store) {
  return static_cast<uint8_t>(map_profile_protocol::clampValue(
      map_profile_protocol::MAP_NAVIGATION_BIRDS_EYE_PERSPECTIVE_SETTING_ID,
      store.getUChar(
          "navBirdTilt",
          map_profile_protocol::MAP_NAVIGATION_DEFAULT_BIRDS_EYE_PERSPECTIVE)));
}

template <typename Store>
inline void persistBirdsEyePerspective(Store &store, uint8_t perspective) {
  store.putUChar(
      "navBirdTilt",
      static_cast<uint8_t>(map_profile_protocol::clampValue(
          map_profile_protocol::MAP_NAVIGATION_BIRDS_EYE_PERSPECTIVE_SETTING_ID,
          perspective)));
}

template <typename Store>
inline bool load3DBuildingsEnabled(Store &store) {
  return store.getBool("nav3DBuild", true);
}

template <typename Store>
inline void persist3DBuildingsEnabled(Store &store, bool enabled) {
  store.putBool("nav3DBuild", enabled);
}

template <typename Store, typename Profile>
inline void load(Store &store, Profile &mapStyle,
                 Profile &mapNavigationStyle) {
  const bool hasStoredMapStyle =
      store.isKey("minPolySize") || store.isKey("detailLevel") ||
      store.isKey("routeWidth") || store.isKey("streetWidth") ||
      store.isKey("streetBoost") ||
      store.isKey("markerScale") || store.isKey("zoomLevel") ||
      store.isKey("visMask");

  mapStyle.minPolygonSize = store.getUChar("minPolySize", 0);
  mapStyle.detailLevel = store.getUChar(
      "detailLevel", map_profile_protocol::MAP_DEFAULT_DETAIL_LEVEL);
  mapStyle.routeLineWidth = store.getUChar(
      "routeWidth", map_profile_protocol::MAP_DEFAULT_ROUTE_LINE_WIDTH);
  mapStyle.streetLineWidth = static_cast<uint8_t>(
      store.isKey("streetWidth")
          ? map_profile_protocol::clampAbsoluteStreetWidth(store.getUChar(
                "streetWidth", map_profile_protocol::DEFAULT_STREET_WIDTH))
          : map_profile_protocol::absoluteStreetWidthFromLegacyBoost(
                store.getUChar("streetBoost", 0)));
  mapStyle.positionMarkerScale = store.getUChar("markerScale", 2);
  mapStyle.zoomLevel = store.getUChar(
      "zoomLevel", map_profile_protocol::MAP_DEFAULT_ZOOM_LEVEL);
  const uint32_t storedMapVisibility = store.getUInt(
      "visMask", map_profile_protocol::MAP_DEFAULT_PERSISTED_VISIBILITY_MASK);
  mapStyle.visibilityMask =
      map_profile_protocol::normalizedFeatureVisibilityMask(storedMapVisibility);
  mapStyle.labelDensity = static_cast<uint8_t>(map_profile_protocol::clampValue(
      map_profile_protocol::MAP_LABEL_DENSITY_SETTING_ID,
      store.getUChar("labelDensity",
                     map_profile_protocol::DEFAULT_LABEL_DENSITY)));
  mapStyle.labelLanguageMode = static_cast<uint8_t>(
      map_profile_protocol::clampValue(
          map_profile_protocol::MAP_LABEL_LANGUAGE_MODE_SETTING_ID,
          store.getUChar("labelLang",
                         map_profile_protocol::DEFAULT_LABEL_LANGUAGE_MODE)));
  mapStyle.labelTextSize = static_cast<uint8_t>(map_profile_protocol::clampValue(
      map_profile_protocol::MAP_LABEL_TEXT_SIZE_SETTING_ID,
      store.getUChar("labelSize",
                     map_profile_protocol::DEFAULT_LABEL_TEXT_SIZE)));
  mapStyle.labelOrientation = static_cast<uint8_t>(
      map_profile_protocol::clampValue(
          map_profile_protocol::MAP_LABEL_ORIENTATION_SETTING_ID,
          store.getUChar("labelOrient",
                         map_profile_protocol::DEFAULT_LABEL_ORIENTATION)));

  mapNavigationStyle.minPolygonSize =
      store.getUChar("navMinPoly", mapStyle.minPolygonSize);
  mapNavigationStyle.detailLevel =
      store.getUChar(
          "navDetail",
          hasStoredMapStyle
              ? mapStyle.detailLevel
              : map_profile_protocol::MAP_NAVIGATION_DEFAULT_DETAIL_LEVEL);
  mapNavigationStyle.routeLineWidth =
      store.getUChar("navRouteW",
                     hasStoredMapStyle
                         ? mapStyle.routeLineWidth
                         : map_profile_protocol::
                               MAP_NAVIGATION_DEFAULT_ROUTE_LINE_WIDTH);
  if (store.isKey("navStreetW")) {
    mapNavigationStyle.streetLineWidth = static_cast<uint8_t>(
        map_profile_protocol::clampAbsoluteStreetWidth(store.getUChar(
            "navStreetW", map_profile_protocol::DEFAULT_STREET_WIDTH)));
  } else if (store.isKey("navStreetB")) {
    mapNavigationStyle.streetLineWidth = static_cast<uint8_t>(
        map_profile_protocol::absoluteStreetWidthFromLegacyBoost(
            store.getUChar("navStreetB", 0)));
  } else {
    mapNavigationStyle.streetLineWidth = mapStyle.streetLineWidth;
  }
  mapNavigationStyle.positionMarkerScale =
      store.getUChar("navMarkerS", mapStyle.positionMarkerScale);
  mapNavigationStyle.zoomLevel = store.getUChar(
      "navZoom", hasStoredMapStyle
                     ? mapStyle.zoomLevel
                     : map_profile_protocol::MAP_NAVIGATION_DEFAULT_ZOOM_LEVEL);
  mapNavigationStyle.visibilityMask =
      map_profile_protocol::normalizedFeatureVisibilityMask(store.getUInt(
          "navVis",
          (hasStoredMapStyle
               ? mapStyle.visibilityMask & ~map_profile_protocol::TERRAIN_EXPERIMENT_MASK
               : map_profile_protocol::MAP_NAVIGATION_DEFAULT_VISIBILITY_MASK) |
              map_profile_protocol::VISIBILITY_EXTENDED_MARKER)) &
      ~map_profile_protocol::NON_NAVIGATION_TERRAIN;
  mapNavigationStyle.labelDensity = static_cast<uint8_t>(
      map_profile_protocol::clampValue(
          map_profile_protocol::MAP_NAVIGATION_LABEL_DENSITY_SETTING_ID,
          store.getUChar(
              "navLabelDen",
              map_profile_protocol::MAP_NAVIGATION_DEFAULT_LABEL_DENSITY)));
  mapNavigationStyle.labelLanguageMode = static_cast<uint8_t>(
      map_profile_protocol::clampValue(
          map_profile_protocol::MAP_NAVIGATION_LABEL_LANGUAGE_MODE_SETTING_ID,
          store.getUChar("navLabelLng", mapStyle.labelLanguageMode)));
  mapNavigationStyle.labelTextSize = static_cast<uint8_t>(
      map_profile_protocol::clampValue(
          map_profile_protocol::MAP_NAVIGATION_LABEL_TEXT_SIZE_SETTING_ID,
          store.getUChar("navLabelSiz", mapStyle.labelTextSize)));
  mapNavigationStyle.labelOrientation = static_cast<uint8_t>(
      map_profile_protocol::clampValue(
          map_profile_protocol::MAP_NAVIGATION_LABEL_ORIENTATION_SETTING_ID,
          store.getUChar("navLabelOri", mapStyle.labelOrientation)));

  if (!store.isKey("streetWidth"))
    store.putUChar("streetWidth", mapStyle.streetLineWidth);
  if (!store.isKey("navStreetW"))
    store.putUChar("navStreetW", mapNavigationStyle.streetLineWidth);
}

template <typename Store, typename Profile>
inline bool persistSetting(Store &store, const Profile &mapStyle,
                           const Profile &mapNavigationStyle,
                           uint32_t navigationOverlayVisibilityMask,
                           uint8_t settingId, bool mirrorLegacySetting) {
  switch (settingId) {
  case 1:
    store.putUChar("minPolySize", mapStyle.minPolygonSize);
    if (mirrorLegacySetting)
      store.putUChar("navMinPoly", mapNavigationStyle.minPolygonSize);
    return true;
  case 2:
    store.putUChar("detailLevel", mapStyle.detailLevel);
    if (mirrorLegacySetting)
      store.putUChar("navDetail", mapNavigationStyle.detailLevel);
    return true;
  case 3:
    store.putUChar("routeWidth", mapStyle.routeLineWidth);
    if (mirrorLegacySetting)
      store.putUChar("navRouteW", mapNavigationStyle.routeLineWidth);
    return true;
  case 7:
    store.putUChar("zoomLevel", mapStyle.zoomLevel);
    if (mirrorLegacySetting)
      store.putUChar("navZoom", mapNavigationStyle.zoomLevel);
    return true;
  case 8:
    store.putUInt("visMask",
                  mapStyle.visibilityMask | navigationOverlayVisibilityMask |
                      map_profile_protocol::VISIBILITY_EXTENDED_MARKER);
    if (mirrorLegacySetting) {
      store.putUInt("navVis", mapNavigationStyle.visibilityMask |
                                    map_profile_protocol::VISIBILITY_EXTENDED_MARKER);
    }
    return true;
  case 9:
    store.putUChar("streetWidth", mapStyle.streetLineWidth);
    store.putUChar(
        "streetBoost",
        static_cast<uint8_t>(mapStyle.streetLineWidth >
                                     map_profile_protocol::DEFAULT_STREET_WIDTH
                                 ? mapStyle.streetLineWidth -
                                       map_profile_protocol::DEFAULT_STREET_WIDTH
                                 : 0));
    if (mirrorLegacySetting) {
      store.putUChar("navStreetW", mapNavigationStyle.streetLineWidth);
      store.putUChar(
          "navStreetB",
          static_cast<uint8_t>(
              mapNavigationStyle.streetLineWidth >
                      map_profile_protocol::DEFAULT_STREET_WIDTH
                  ? mapNavigationStyle.streetLineWidth -
                        map_profile_protocol::DEFAULT_STREET_WIDTH
                  : 0));
    }
    return true;
  case 10:
    store.putUChar("markerScale", mapStyle.positionMarkerScale);
    if (mirrorLegacySetting)
      store.putUChar("navMarkerS", mapNavigationStyle.positionMarkerScale);
    return true;
  case 16:
    store.putUChar("navMinPoly", mapNavigationStyle.minPolygonSize);
    return true;
  case 17:
    store.putUChar("navDetail", mapNavigationStyle.detailLevel);
    return true;
  case 18:
    store.putUChar("navRouteW", mapNavigationStyle.routeLineWidth);
    return true;
  case 19:
    store.putUChar("navZoom", mapNavigationStyle.zoomLevel);
    return true;
  case 20:
    store.putUInt("navVis", mapNavigationStyle.visibilityMask |
                                map_profile_protocol::VISIBILITY_EXTENDED_MARKER);
    return true;
  case 21:
    store.putUChar("navStreetW", mapNavigationStyle.streetLineWidth);
    store.putUChar(
        "navStreetB",
        static_cast<uint8_t>(
            mapNavigationStyle.streetLineWidth >
                    map_profile_protocol::DEFAULT_STREET_WIDTH
                ? mapNavigationStyle.streetLineWidth -
                      map_profile_protocol::DEFAULT_STREET_WIDTH
                : 0));
    return true;
  case 22:
    store.putUChar("navMarkerS", mapNavigationStyle.positionMarkerScale);
    return true;
  case map_profile_protocol::MAP_LABEL_DENSITY_SETTING_ID:
    store.putUChar("labelDensity", mapStyle.labelDensity);
    return true;
  case map_profile_protocol::MAP_LABEL_LANGUAGE_MODE_SETTING_ID:
    store.putUChar("labelLang", mapStyle.labelLanguageMode);
    return true;
  case map_profile_protocol::MAP_LABEL_TEXT_SIZE_SETTING_ID:
    store.putUChar("labelSize", mapStyle.labelTextSize);
    return true;
  case map_profile_protocol::MAP_LABEL_ORIENTATION_SETTING_ID:
    store.putUChar("labelOrient", mapStyle.labelOrientation);
    return true;
  case map_profile_protocol::MAP_NAVIGATION_LABEL_DENSITY_SETTING_ID:
    store.putUChar("navLabelDen", mapNavigationStyle.labelDensity);
    return true;
  case map_profile_protocol::MAP_NAVIGATION_LABEL_LANGUAGE_MODE_SETTING_ID:
    store.putUChar("navLabelLng", mapNavigationStyle.labelLanguageMode);
    return true;
  case map_profile_protocol::MAP_NAVIGATION_LABEL_TEXT_SIZE_SETTING_ID:
    store.putUChar("navLabelSiz", mapNavigationStyle.labelTextSize);
    return true;
  case map_profile_protocol::MAP_NAVIGATION_LABEL_ORIENTATION_SETTING_ID:
    store.putUChar("navLabelOri", mapNavigationStyle.labelOrientation);
    return true;
  default:
    return false;
  }
}

} // namespace map_profile_persistence
