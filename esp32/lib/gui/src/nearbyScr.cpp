/**
 * @file nearbyScr.cpp
 * @brief The Nearby screen: a category picker, then nearby places on the map.
 *
 * Compiled only with MAP_POIS_RUNTIME_ENABLED; without it this file defines
 * nothing.
 */

#include "nearbyScr.hpp"
#include "mainScr.hpp"
#include "../../ble_navigation/ble_navigation.hpp"
#include "../../ble_navigation/gps_input_freshness.hpp"
#include "../../gps/gps.hpp"
#include "../../i18n/format.hpp"
#include "../../maps/src/mapNearbyIcons.hpp"
#include "../../tft/tft.hpp"
#include "../../utils/src/startup_constructed.hpp"
#include "../../utils/src/task_data_placement.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <new>

#if MAP_POIS_RUNTIME_ENABLED

using i18n::Text;
using i18n::tr;

extern Gps gps;
extern Maps mapView;

namespace nearby_screen {

struct NearbyMarkerView {
  lv_obj_t *button = nullptr;
  lv_obj_t *icon = nullptr;
  lv_obj_t *distance = nullptr;
  lv_obj_t *count = nullptr;
  lv_obj_t *arrow = nullptr;
  lv_point_precise_t arrowPoints[3]{};
};
struct NearbyView {
  lv_obj_t *picker = nullptr;
  i18n::Language language = i18n::Language::English;
  lv_obj_t *title = nullptr;
  lv_obj_t *categoryNames[5]{};
  lv_obj_t *showLabel = nullptr;
  lv_obj_t *furtherLabel = nullptr;
  lv_obj_t *categoryButtons[5]{};
  lv_obj_t *showButton = nullptr;
  lv_obj_t *pickerStatus = nullptr;
  lv_obj_t *overlay = nullptr;
  lv_obj_t *status = nullptr;
  Text statusMessage = Text::NearbyFinding;
  lv_obj_t *furtherButton = nullptr;
  lv_obj_t *chooser = nullptr;
  NearbyMarkerView markers[map_nearby_layout::kMaximumMarkers]{};
  map_nearby_storage::SearchResult result{};
  map_nearby_storage::SearchResult replacement{};
  std::array<map_nearby_layout::Input, map_nearby_layout::kMaximumResults> projected{};
  map_nearby_layout::Layout layout{};
  std::array<bool, map_nearby_layout::kMaximumResults> wasOnMap{};
  std::array<bool, map_nearby_layout::kMaximumResults> distanceKilometres{};
  uint32_t selectedMask = 0;
  uint32_t mapEpoch = 0;
  uint32_t querySequence = 0;
  uint32_t lastQueryMs = 0;
  uint32_t lastLayoutMs = 0;
  map_nearby_query::Position lastQueryPosition{};
  double radiusM = 10000.0;
  bool showingMap = false;
  bool querying = false;
  bool haveResults = false;
  bool waitingForPosition = false;
  uint8_t highlightedResult = 255;
};
static BICINO_TASK_DATA StartupConstructed<NearbyView> nearbyStorage;
static NearbyView &nearby = nearbyStorage.value;

// Reset in the existing backing storage. Assigning a value-initialized
// NearbyView can put both result buffers and the marker layout on the
// UI task's stack. Placement new calls the member initializers in place.
template <typename T> static void nearbyReset(T &value) {
  value.~T();
  ::new (&value) T{};
}

// LVGL consumes these canvas pixels on its task; the display DMA buffer and
// full-refresh strategy are unchanged.
alignas(4) static BICINO_TASK_DATA std::array<std::array<uint8_t,
    map_nearby_icons::kSize * map_nearby_icons::kSize * 3>, 5> nearbyIconPixels{};

static bool nearbyFreshPosition(uint32_t nowMs,
                                map_nearby_query::Position &position) {
  const auto sample = gps_input_freshness::presentationSample(
      gps.presentationSample, bleNavServer.getDebugStats().gpsSource);
  position = {gps.gpsData.latitude, gps.gpsData.longitude};
  // isGpsFixed describes only the onboard NMEA receiver. Phone positions use
  // their own source timestamp, including BLE disconnect invalidation above.
  return sample.fresh(nowMs) && map_nearby_query::valid(position);
}

static void nearbyPickerStatus() {
  if (nearby.pickerStatus == nullptr) return;
  lv_label_set_text(nearby.pickerStatus,
      nearby.selectedMask == 0
          ? tr(Text::NearbyChooseCategories)
          : "");
  if (nearby.showButton != nullptr) {
    if (nearby.selectedMask == 0)
      lv_obj_add_state(nearby.showButton, LV_STATE_DISABLED);
    else
      lv_obj_clear_state(nearby.showButton, LV_STATE_DISABLED);
  }
  for (uint8_t index = 0; index < 5; ++index) {
    if (nearby.categoryButtons[index] == nullptr) continue;
    const bool selected = (nearby.selectedMask & (1U << index)) != 0;
    // The selection persists across visits and a tap toggles it, so make the
    // state unmistakable: tapping an already selected tile deselects it.
    lv_obj_set_style_border_width(nearby.categoryButtons[index], selected ? 3 : 0, 0);
    lv_obj_set_style_bg_opa(nearby.categoryButtons[index],
                            selected ? LV_OPA_30 : LV_OPA_TRANSP, 0);
  }
}

static void nearbyCategoryTap(lv_event_t *event) {
  if (lv_event_get_code(event) != LV_EVENT_CLICKED) return;
  const auto index = static_cast<uint8_t>(
      reinterpret_cast<uintptr_t>(lv_event_get_user_data(event)) - 1U);
  if (index >= 5) return;
  nearby.selectedMask ^= 1U << index;
  nearbyPickerStatus();
}

static void nearbySetStatus(Text message) {
  nearby.statusMessage = message;
  lv_label_set_text(nearby.status, tr(message));
}

static void nearbyStartSearch(uint32_t nowMs) {
  if (!nearby.showingMap || nearby.selectedMask == 0) return;
  nearby.lastQueryMs = nowMs;
  map_nearby_query::Position position;
  if (!nearbyFreshPosition(nowMs, position)) {
    nearby.waitingForPosition = true;
    nearby.querying = false;
    nearbySetStatus(Text::NearbyWaitingForGps);
    return;
  }
  nearby.waitingForPosition = false;
  const uint32_t sequence = mapView.requestNearbySearch(
      position, nearby.selectedMask, nearby.radiusM);
  if (sequence == 0) {
    nearby.querying = false;
    nearby.querySequence = 0; // keep the paced retry eligible without movement
    nearbySetStatus(Text::NearbySearchUnavailable);
    return;
  }
  nearby.querySequence = sequence;
  nearby.lastQueryPosition = position;
  nearby.querying = true;
  nearbySetStatus(nearby.haveResults ? Text::NearbyUpdating : Text::NearbyFinding);
}

static void nearbyShowMapTap(lv_event_t *event) {
  if (lv_event_get_code(event) != LV_EVENT_CLICKED ||
      nearby.selectedMask == 0) return;
  mapView.beginNearbyViewport();
  map_nearby_query::Position position;
  if (nearbyFreshPosition(millis(), position))
    mapView.centerOnGps(position.latitude, position.longitude);
  nearby.showingMap = true;
  nearby.radiusM = 10000.0;
  nearby.mapEpoch = mapView.currentMapEpoch();
  nearby.haveResults = false;
  nearbyReset(nearby.result);
  nearby.querySequence = 0;
  nearby.wasOnMap.fill(false);
  nearby.distanceKilometres.fill(false);
  nearby.highlightedResult = 255;
  for (auto &marker : nearby.markers)
    lv_obj_add_flag(marker.button, LV_OBJ_FLAG_HIDDEN);
  lv_obj_add_flag(nearby.picker, LV_OBJ_FLAG_HIDDEN);
  lv_obj_clear_flag(nearby.overlay, LV_OBJ_FLAG_HIDDEN);
  lv_obj_move_foreground(nearby.overlay);
  nearbyStartSearch(millis());
}

static void nearbySearchFurther(lv_event_t *event) {
  if (lv_event_get_code(event) != LV_EVENT_CLICKED ||
      nearby.radiusM >= 25000.0) return;
  nearby.radiusM = 25000.0;
  lv_obj_add_flag(nearby.furtherButton, LV_OBJ_FLAG_HIDDEN);
  nearbyStartSearch(millis());
}

static void nearbyDismissChooser() {
  lv_obj_add_flag(nearby.chooser, LV_OBJ_FLAG_HIDDEN);
  if (nearby.showingMap)
    lv_obj_clear_flag(nearby.overlay, LV_OBJ_FLAG_HIDDEN);
}

static void nearbyFocusResult(uint8_t resultIndex) {
  if (resultIndex >= nearby.result.count) return;
  const auto &place = nearby.result.places[resultIndex];
  nearby.highlightedResult = resultIndex;
  mapView.centerOnCoordinate(place.position.latitude, place.position.longitude);
  requestMapRender(map_render_policy::Reason::Screen);
  nearbyDismissChooser();
  nearby.lastLayoutMs = 0;
}

static void nearbyChooserResultTap(lv_event_t *event) {
  if (lv_event_get_code(event) != LV_EVENT_CLICKED) return;
  nearbyFocusResult(static_cast<uint8_t>(
      reinterpret_cast<uintptr_t>(lv_event_get_user_data(event)) - 1U));
}

static void nearbyCloseChooser(lv_event_t *event) {
  if (lv_event_get_code(event) == LV_EVENT_CLICKED)
    nearbyDismissChooser();
}

static const char *nearbyCategoryName(uint8_t category) {
  switch (category) {
  case 1: return tr(Text::NearbyPlaceShop);
  case 2: return tr(Text::NearbyPlaceRestaurant);
  case 3: return tr(Text::NearbyPlaceToilet);
  case 4: return tr(Text::NearbyPlaceGasStation);
  case 5: return tr(Text::NearbyPlaceBicycleService);
  default: return tr(Text::NearbyPlaceMixed);
  }
}

static int nearbyChooserHeight() {
  return TFT_WIDTH == TFT_HEIGHT ? 324 : std::min<int>(TFT_HEIGHT - 95, 430);
}

static void nearbyMarkerTap(lv_event_t *event) {
  if (lv_event_get_code(event) != LV_EVENT_CLICKED) return;
  const auto index = static_cast<size_t>(
      reinterpret_cast<uintptr_t>(lv_event_get_user_data(event)) - 1U);
  if (index >= nearby.layout.count) return;
  const auto &placement = nearby.layout.placements[index];
  if (placement.count == 1) {
    for (uint8_t member = 0; member < nearby.result.count; ++member) {
      if ((placement.members & (uint64_t{1} << member)) != 0) {
        nearbyFocusResult(member);
        return;
      }
    }
    return;
  }
  lv_obj_clean(nearby.chooser);
  lv_obj_t *heading = lv_label_create(nearby.chooser);
  if (i18n::chinese()) lv_obj_set_style_text_font(heading, &lv_font_montserrat_16, 0);
  lv_label_set_text(heading, tr(Text::NearbyChooserTitle));
  lv_obj_align(heading, LV_ALIGN_TOP_MID, 0, 8);
  lv_obj_set_style_text_color(heading, lv_color_white(), 0);
  lv_obj_t *list = lv_obj_create(nearby.chooser);
  // The hidden chooser and its new list have no measured size yet.
  // Resolve both against their parent during LVGL's layout pass.
  lv_obj_set_size(list, lv_pct(100), nearbyChooserHeight() - 85);
  lv_obj_align(list, LV_ALIGN_TOP_MID, 0, 34);
  lv_obj_set_style_bg_opa(list, LV_OPA_TRANSP, 0);
  lv_obj_set_style_border_width(list, 0, 0);
  lv_obj_set_style_pad_all(list, 0, 0);
  lv_obj_set_scroll_dir(list, LV_DIR_VER);
  map_nearby_query::Position rider;
  const bool fresh = nearbyFreshPosition(millis(), rider);
  uint8_t row = 0;
  for (uint8_t member = 0; member < nearby.result.count; ++member) {
    if ((placement.members & (uint64_t{1} << member)) == 0) continue;
    lv_obj_t *button = lv_btn_create(list);
    lv_obj_set_size(button, lv_pct(98), 37);
    lv_obj_set_pos(button, 2, row * 42);
    lv_obj_add_event_cb(button, nearbyChooserResultTap, LV_EVENT_CLICKED,
                        reinterpret_cast<void *>(uintptr_t(member + 1U)));
    lv_obj_t *label = lv_label_create(button);
    if (i18n::chinese()) lv_obj_set_style_text_font(label, &lv_font_montserrat_16, 0);
    char distance[24];
    const double directDistance = fresh
        ? map_nearby_query::distanceMeters(
              rider, nearby.result.places[member].position)
        : nearby.result.places[member].directDistanceM;
    (void)map_nearby_layout::formatDirectDistance(
        directDistance, nearby.distanceKilometres[member],
        distance, sizeof(distance));
    lv_label_set_text_fmt(label, tr(Text::NearbyChooserRow),
                          nearbyCategoryName(nearby.result.places[member].category),
                          distance);
    lv_obj_center(label);
    ++row;
  }
  lv_obj_t *close = lv_btn_create(nearby.chooser);
  lv_obj_set_size(close, 80, 34);
  lv_obj_align(close, LV_ALIGN_BOTTOM_MID, 0, -7);
  lv_obj_add_event_cb(close, nearbyCloseChooser, LV_EVENT_CLICKED, nullptr);
  lv_obj_t *closeLabel = lv_label_create(close);
  if (i18n::chinese()) lv_obj_set_style_text_font(closeLabel, &lv_font_montserrat_16, 0);
  lv_label_set_text(closeLabel, tr(Text::NearbyChooserClose));
  lv_obj_center(closeLabel);
  lv_obj_add_flag(nearby.overlay, LV_OBJ_FLAG_HIDDEN);
  lv_obj_clear_flag(nearby.chooser, LV_OBJ_FLAG_HIDDEN);
  lv_obj_move_foreground(nearby.chooser);
}

static void nearbyBindIcon(lv_obj_t *icon, uint8_t category) {
  if (icon == nullptr || category < 1 || category > 5) return;
  lv_canvas_set_buffer(icon, nearbyIconPixels[category - 1U].data(),
                       map_nearby_icons::kSize, map_nearby_icons::kSize,
                       LV_COLOR_FORMAT_RGB565A8);
  // LVGL 9.2 records only RGB565 bytes, omitting the trailing A8 plane.
  // As with the map foreground, describe the entire backing allocation.
  if (auto *buffer = lv_canvas_get_draw_buf(icon))
    buffer->data_size = nearbyIconPixels[category - 1U].size();
}

static lv_obj_t *nearbyIcon(lv_obj_t *parent, uint8_t category) {
  if (category < 1 || category > 5) return nullptr;
  lv_obj_t *icon = lv_canvas_create(parent);
  nearbyBindIcon(icon, category);
  lv_image_set_pivot(icon, 0, 0);
  lv_image_set_scale(icon, LV_SCALE_NONE * 2);
  lv_obj_clear_flag(icon, LV_OBJ_FLAG_CLICKABLE);
  return icon;
}

static constexpr Text categoryTitles[] = {
    Text::NearbyCategoryShops, Text::NearbyCategoryRestaurants,
    Text::NearbyCategoryToilets, Text::NearbyCategoryGasStations,
    Text::NearbyCategoryBicycleShops};

void createNearbyScreen() {
  nearbyReset(nearby);
  nearby.language = i18n::activeLanguage();
  for (uint8_t category = 1; category <= 5; ++category) {
    auto *pixels = nearbyIconPixels[category - 1U].data();
    constexpr int size = map_nearby_icons::kSize;
    map_nearby_icons::draw({reinterpret_cast<uint16_t *>(pixels),
        pixels + size * size * 2, size, size, size, size}, category);
  }
  const bool round = TFT_WIDTH == TFT_HEIGHT;
  const int16_t centerX = TFT_WIDTH / 2;
  const int16_t tileWidth = 178;
  const int16_t gap = round ? 10 : 9;
  const int16_t tileHeight = 64;
  const int16_t leftX = centerX - gap / 2 - tileWidth;
  const int16_t rightX = centerX + gap / 2;
  const int rowY[3] = {round ? 94 : 112, round ? 173 : 195, round ? 252 : 278};
  nearby.picker = lv_obj_create(mainScreen);
  lv_obj_remove_style_all(nearby.picker);
  lv_obj_set_size(nearby.picker, TFT_WIDTH, TFT_HEIGHT);
  lv_obj_set_style_bg_color(nearby.picker, lv_color_black(), 0);
  lv_obj_set_style_bg_opa(nearby.picker, LV_OPA_COVER, 0);
  lv_obj_clear_flag(nearby.picker, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_t *title = nearby.title = lv_label_create(nearby.picker);
  lv_label_set_text(title, tr(Text::NearbyTitle));
  lv_obj_set_style_text_font(title, &lv_font_montserrat_24, 0);
  lv_obj_set_style_text_color(title, lv_color_white(), 0);
  lv_obj_align(title, LV_ALIGN_TOP_MID, 0, round ? 43 : 55);
  for (uint8_t index = 0; index < 5; ++index) {
    const int16_t x = index == 4 ? centerX - 126 :
        (index % 2 == 0 ? leftX : rightX);
    const int16_t y = rowY[index / 2];
    lv_obj_t *button = lv_btn_create(nearby.picker);
    lv_obj_remove_style_all(button);
    nearby.categoryButtons[index] = button;
    lv_obj_set_size(button, index == 4 ? 252 : tileWidth, tileHeight);
    lv_obj_set_pos(button, x, y);
    lv_obj_set_style_bg_opa(button, LV_OPA_TRANSP, 0);
    lv_obj_set_style_bg_color(button, lv_color_hex(0x80E8A1), 0);
    lv_obj_set_style_border_color(button, lv_color_hex(0x80E8A1), 0);
    lv_obj_set_style_border_width(button, 0, 0);
    lv_obj_set_style_radius(button, 15, 0);
    lv_obj_add_event_cb(button, nearbyCategoryTap, LV_EVENT_CLICKED,
                        reinterpret_cast<void *>(uintptr_t(index + 1U)));
    lv_obj_t *icon = nearbyIcon(button, index + 1U);
    lv_obj_set_pos(icon, 12, 16);
    lv_obj_t *label = lv_label_create(button);
    nearby.categoryNames[index] = label;
    lv_label_set_text(label, tr(categoryTitles[index]));
    lv_obj_set_style_text_font(label, &lv_font_montserrat_18, 0);
    lv_obj_set_style_text_color(label, lv_color_white(), 0);
    lv_obj_set_width(label, (index == 4 ? 252 : tileWidth) - 58);
    lv_obj_set_pos(label, 52, index == 1 || index == 4 ? 9 : 22);
  }
  nearby.showButton = lv_btn_create(nearby.picker);
  lv_obj_set_size(nearby.showButton, 190, 52);
  lv_obj_align(nearby.showButton, LV_ALIGN_TOP_MID, 0,
               round ? 345 : 390);
  lv_obj_add_event_cb(nearby.showButton, nearbyShowMapTap, LV_EVENT_CLICKED,
                      nullptr);
  lv_obj_t *showLabel = nearby.showLabel = lv_label_create(nearby.showButton);
  lv_obj_set_style_text_font(showLabel,
      i18n::chinese() ? &lv_font_montserrat_16 : &lv_font_montserrat_14, 0);
  lv_label_set_text(showLabel, tr(Text::NearbyShowButton));
  lv_obj_center(showLabel);
  nearby.pickerStatus = lv_label_create(nearby.picker);
  lv_obj_set_style_text_font(nearby.pickerStatus, (i18n::chinese() ? &lv_font_montserrat_16 : &lv_font_montserrat_14), 0);
  lv_obj_set_style_text_color(nearby.pickerStatus, lv_color_hex(0xB7C7D2), 0);
  lv_obj_align(nearby.pickerStatus, LV_ALIGN_TOP_MID, 0,
               round ? 411 : 458);
  nearbyPickerStatus();
  lv_obj_add_flag(nearby.picker, LV_OBJ_FLAG_HIDDEN);

  nearby.overlay = lv_obj_create(mapTile);
  lv_obj_remove_style_all(nearby.overlay);
  lv_obj_set_size(nearby.overlay, TFT_WIDTH, TFT_HEIGHT);
  lv_obj_set_style_bg_opa(nearby.overlay, LV_OPA_TRANSP, 0);
  lv_obj_clear_flag(nearby.overlay, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_clear_flag(nearby.overlay, LV_OBJ_FLAG_CLICKABLE);
  nearby.status = lv_label_create(nearby.overlay);
  lv_obj_set_width(nearby.status, round ? 260 : TFT_WIDTH - 30);
  lv_label_set_long_mode(nearby.status, LV_LABEL_LONG_WRAP);
  lv_obj_set_style_text_align(nearby.status, LV_TEXT_ALIGN_CENTER, 0);
  lv_obj_set_style_text_font(nearby.status, (i18n::chinese() ? &lv_font_montserrat_16 : &lv_font_montserrat_14), 0);
  lv_obj_set_style_text_color(nearby.status, lv_color_white(), 0);
  lv_obj_align(nearby.status, LV_ALIGN_TOP_MID, 0, round ? 42 : 22);
  nearby.furtherButton = lv_btn_create(nearby.overlay);
  lv_obj_set_size(nearby.furtherButton, 150, 42);
  lv_obj_align(nearby.furtherButton, LV_ALIGN_BOTTOM_MID, 0,
               round ? -52 : -30);
  lv_obj_add_event_cb(nearby.furtherButton, nearbySearchFurther,
                      LV_EVENT_CLICKED, nullptr);
  lv_obj_t *furtherLabel = nearby.furtherLabel = lv_label_create(nearby.furtherButton);
  lv_label_set_text(furtherLabel, tr(Text::NearbySearchFurther));
  lv_obj_set_style_text_font(furtherLabel, (i18n::chinese() ? &lv_font_montserrat_16 : &lv_font_montserrat_14), 0);
  lv_obj_center(furtherLabel);
  lv_obj_add_flag(nearby.furtherButton, LV_OBJ_FLAG_HIDDEN);
  for (uint8_t index = 0; index < map_nearby_layout::kMaximumMarkers; ++index) {
    NearbyMarkerView &marker = nearby.markers[index];
    marker.button = lv_btn_create(nearby.overlay);
    lv_obj_remove_style_all(marker.button);
    lv_obj_set_size(marker.button, 76, 64);
    lv_obj_set_style_radius(marker.button, 11, 0);
    lv_obj_set_style_bg_opa(marker.button, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(marker.button, 0, 0);
    lv_obj_set_style_border_color(marker.button, lv_color_white(), 0);
    lv_obj_add_event_cb(marker.button, nearbyMarkerTap, LV_EVENT_CLICKED,
                        reinterpret_cast<void *>(uintptr_t(index + 1U)));
    marker.icon = nearbyIcon(marker.button, 1);
    lv_obj_set_pos(marker.icon, 4, 4);
    marker.distance = lv_label_create(marker.button);
    lv_obj_set_style_text_font(marker.distance, (i18n::chinese() ? &lv_font_montserrat_16 : &lv_font_montserrat_14), 0);
    lv_obj_set_style_text_color(marker.distance, lv_color_white(), 0);
    lv_obj_align(marker.distance, LV_ALIGN_BOTTOM_MID, 0, -3);
    marker.count = lv_label_create(marker.button);
    lv_obj_set_style_text_font(marker.count, (i18n::chinese() ? &lv_font_montserrat_16 : &lv_font_montserrat_14), 0);
    lv_obj_set_style_text_color(marker.count, lv_color_white(), 0);
    lv_obj_set_style_bg_color(marker.count, lv_color_white(), 0);
    lv_obj_set_style_radius(marker.count, LV_RADIUS_CIRCLE, 0);
    lv_obj_set_style_pad_hor(marker.count, 3, 0);
    lv_obj_align(marker.count, LV_ALIGN_TOP_RIGHT, -5, 4);
    marker.arrow = lv_line_create(marker.button);
    lv_obj_set_style_line_color(marker.arrow, lv_color_white(), 0);
    lv_obj_set_style_line_width(marker.arrow, 2, 0);
    lv_obj_add_flag(marker.button, LV_OBJ_FLAG_HIDDEN);
  }
  lv_obj_add_flag(nearby.overlay, LV_OBJ_FLAG_HIDDEN);

  nearby.chooser = lv_obj_create(mainScreen);
  lv_obj_set_size(nearby.chooser, std::min<int>(TFT_WIDTH - 70, 320),
                  nearbyChooserHeight());
  lv_obj_set_style_pad_hor(nearby.chooser, 10, 0);
  lv_obj_set_style_pad_ver(nearby.chooser, 0, 0);
  lv_obj_set_style_border_width(nearby.chooser, 0, 0);
  lv_obj_clear_flag(nearby.chooser, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_center(nearby.chooser);
  lv_obj_set_style_bg_color(nearby.chooser, lv_color_hex(0x152630), 0);
  lv_obj_set_style_bg_opa(nearby.chooser, LV_OPA_COVER, 0);
  lv_obj_add_flag(nearby.chooser, LV_OBJ_FLAG_HIDDEN);
}

void showNearbyPicker() {
  mapView.endNearbyViewport();
  mapView.cancelNearbySearch();
  nearby.querying = false;
  nearby.showingMap = false;
  nearby.haveResults = false;
  nearby.querySequence = 0;
  if (nearby.overlay != nullptr)
    lv_obj_add_flag(nearby.overlay, LV_OBJ_FLAG_HIDDEN);
  if (nearby.chooser != nullptr)
    lv_obj_add_flag(nearby.chooser, LV_OBJ_FLAG_HIDDEN);
  if (nearby.picker != nullptr) {
    nearbyPickerStatus();
    lv_obj_clear_flag(nearby.picker, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(nearby.picker);
  }
}

void hideNearbyScreen() {
  mapView.endNearbyViewport();
  mapView.cancelNearbySearch();
  nearby.querying = false;
  nearby.showingMap = false;
  nearby.querySequence = 0;
  if (nearby.picker != nullptr)
    lv_obj_add_flag(nearby.picker, LV_OBJ_FLAG_HIDDEN);
  if (nearby.overlay != nullptr)
    lv_obj_add_flag(nearby.overlay, LV_OBJ_FLAG_HIDDEN);
  if (nearby.chooser != nullptr)
    lv_obj_add_flag(nearby.chooser, LV_OBJ_FLAG_HIDDEN);
}

void refreshNearbyMarkers(uint32_t nowMs) {
  if (!nearby.showingMap || !nearby.haveResults ||
      !mapView.hasPublishedMapFrame()) return;
  if (!mapView.isDragPreviewActive() && !mapView.isDragSettlementPending() &&
      !mapView.isViewPresentationEngaged() && nearby.lastLayoutMs != 0 &&
      static_cast<uint32_t>(nowMs - nearby.lastLayoutMs) < 100U) return;
  nearby.lastLayoutMs = nowMs;
  auto &projected = nearby.projected;
  map_nearby_query::Position rider;
  const bool fresh = nearbyFreshPosition(nowMs, rider);
  for (uint8_t index = 0; index < nearby.result.count; ++index) {
    if (!mapView.projectNearbyResult(nearby.result.places[index],
                                     projected[index])) return;
    if (fresh) {
      projected[index].directDistanceM = map_nearby_query::distanceMeters(
          rider, nearby.result.places[index].position);
    }
  }
  const bool round = TFT_WIDTH == TFT_HEIGHT;
  nearby.layout = map_nearby_layout::arrange(
      projected.data(), nearby.result.count, TFT_WIDTH, TFT_HEIGHT, round,
      round ? 80.0 : 60.0, round ? 95.0 : 80.0, nearby.wasOnMap);
  nearby.wasOnMap = nearby.layout.onMap;
  for (uint8_t index = 0; index < map_nearby_layout::kMaximumMarkers; ++index) {
    NearbyMarkerView &marker = nearby.markers[index];
    if (index >= nearby.layout.count) {
      lv_obj_add_flag(marker.button, LV_OBJ_FLAG_HIDDEN);
      continue;
    }
    const auto &placed = nearby.layout.placements[index];
    const int16_t width = placed.edge ? 76 : 40;
    const int16_t height = placed.edge ? 64 : 40;
    lv_obj_set_size(marker.button, width, height);
    lv_obj_set_pos(marker.button,
        static_cast<int16_t>(std::lround(placed.x)) - width / 2,
        static_cast<int16_t>(std::lround(placed.y)) - height / 2);
    const bool highlighted = nearby.highlightedResult < nearby.result.count &&
        (placed.members & (uint64_t{1} << nearby.highlightedResult)) != 0;
    lv_obj_set_style_border_width(marker.button, highlighted ? 2 : 0, 0);
    lv_obj_set_style_border_color(marker.button, lv_color_hex(0xFFE269), 0);
    const uint8_t displayCategory = map_nearby_layout::displayCategory(
        placed, projected.data(), nearby.result.count);
    if (displayCategory != 0) {
      nearbyBindIcon(marker.icon, displayCategory);
      lv_obj_set_pos(marker.icon, 4, 4);
      lv_obj_clear_flag(marker.icon, LV_OBJ_FLAG_HIDDEN);
    } else {
      lv_obj_add_flag(marker.icon, LV_OBJ_FLAG_HIDDEN);
    }
    if (placed.count > 1) {
      lv_label_set_text_fmt(marker.count, "%u", placed.count);
      // A mixed group shows its nearest member's icon. Mark its count so the
      // other categories in it, such as a toilet beside a cafe, are visible.
      const bool mixed = placed.category == 0;
      lv_obj_set_style_bg_opa(marker.count, mixed ? LV_OPA_COVER : LV_OPA_TRANSP, 0);
      lv_obj_set_style_text_color(marker.count,
                                  mixed ? lv_color_black() : lv_color_white(), 0);
      lv_obj_clear_flag(marker.count, LV_OBJ_FLAG_HIDDEN);
    } else {
      lv_obj_add_flag(marker.count, LV_OBJ_FLAG_HIDDEN);
    }
    if (placed.edge) {
      char distance[24];
      uint8_t nearest = 0;
      while (nearest < nearby.result.count &&
             (placed.members & (uint64_t{1} << nearest)) == 0)
        ++nearest;
      if (nearest >= nearby.result.count) {
        lv_obj_add_flag(marker.button, LV_OBJ_FLAG_HIDDEN);
        continue;
      }
      (void)map_nearby_layout::formatDirectDistance(
          placed.nearestDistanceM, nearby.distanceKilometres[nearest],
          distance, sizeof(distance));
      lv_label_set_text(marker.distance, distance);
      lv_obj_clear_flag(marker.distance, LV_OBJ_FLAG_HIDDEN);
      const double ux = placed.directionX;
      const double uy = placed.directionY;
      const double px = -uy;
      const double py = ux;
      const auto arrowPoint = [](double x, double y) {
        lv_point_precise_t point{};
        point.x = static_cast<decltype(point.x)>(std::lround(x));
        point.y = static_cast<decltype(point.y)>(std::lround(y));
        return point;
      };
      marker.arrowPoints[0] = arrowPoint(
          55 - ux * 8 + px * 4, 19 - uy * 8 + py * 4);
      marker.arrowPoints[1] = arrowPoint(55 + ux * 3, 19 + uy * 3);
      marker.arrowPoints[2] = arrowPoint(
          55 - ux * 8 - px * 4, 19 - uy * 8 - py * 4);
      lv_line_set_points(marker.arrow, marker.arrowPoints, 3);
      lv_obj_clear_flag(marker.arrow, LV_OBJ_FLAG_HIDDEN);
    } else {
      lv_obj_add_flag(marker.distance, LV_OBJ_FLAG_HIDDEN);
      lv_obj_add_flag(marker.arrow, LV_OBJ_FLAG_HIDDEN);
    }
    lv_obj_clear_flag(marker.button, LV_OBJ_FLAG_HIDDEN);
  }
  // Keep a tapped group chooser above its markers while position/camera
  // refreshes continue behind it.
  if (nearby.chooser == nullptr ||
      lv_obj_has_flag(nearby.chooser, LV_OBJ_FLAG_HIDDEN))
    lv_obj_move_foreground(nearby.overlay);
}

static bool nearbyRefreshPosition(uint32_t nowMs,
                                  map_nearby_query::Position &position) {
  if (!nearbyFreshPosition(nowMs, position)) {
    nearby.waitingForPosition = true;
    if (!nearby.querying && (nearby.haveResults || nearby.querySequence == 0))
      nearbySetStatus(nearby.haveResults ? Text::NearbyWaitingForGpsStale
                                         : Text::NearbyWaitingForGps);
    return false;
  }
  // A short source gap must not latch the stale warning forever when the
  // rider remains stationary. Keep the freshness horizon; refresh on recovery.
  if (nearby.waitingForPosition) {
    nearby.waitingForPosition = false;
    if (!nearby.querying) nearbyStartSearch(nowMs);
  }
  return true;
}

// LVGL formats labels without float support (lv_conf.h: LV_USE_FLOAT 0): a
// float conversion there consumes no argument, so every later conversion
// reads the wrong one. Show the search radius as whole kilometres.
static unsigned nearbyRadiusKm() {
  return static_cast<unsigned>(nearby.radiusM / 1000.0 + 0.5);
}

// Language changes must leave an in-flight search and its retry timing
// alone. Rebuild the summary from the result behind the visible markers,
// never from the worker's scratch buffer for the next reply.
static void nearbyShowResults() {
  nearby.statusMessage = Text::NearbyResultsSummary;
  const auto &result = nearby.result;
  if (result.count == 0) {
    if (result.coverageComplete)
      lv_label_set_text_fmt(nearby.status,
          tr(Text::NearbyNoMatchesComplete),
          nearbyRadiusKm());
    else
      lv_label_set_text_fmt(nearby.status,
          tr(Text::NearbyNoMatchesPartial),
          nearbyRadiusKm());
  } else {
    // Each selected category has its own quota. Missing categories have
    // no matches in the searched radius/downloaded coverage.
    uint8_t categories[map_nearby_layout::kMaximumResults]{};
    const size_t count = std::min<size_t>(
        result.count, map_nearby_layout::kMaximumResults);
    for (size_t index = 0; index < count; ++index)
      categories[index] = result.places[index].category;
    char absent[192];
    const bool missing = map_nearby_layout::formatAbsentCategories(
        nearby.selectedMask, categories, count, nearby.radiusM / 1000.0,
        absent, sizeof(absent));
    lv_label_set_text_fmt(nearby.status, tr(Text::NearbyResultsSummary),
        result.count, nearbyRadiusKm(),
        missing ? "\n" : "", missing ? absent : "",
        result.coverageComplete ? "" :
            tr(Text::NearbyPartialCoverage));
  }
}

static void nearbyRefreshStatus() {
  if (nearby.statusMessage == Text::NearbyResultsSummary)
    nearbyShowResults();
  else
    nearbySetStatus(nearby.statusMessage);
}

void serviceNearbyScreen(uint32_t nowMs) {
  const auto language = i18n::activeLanguage();
  if (nearby.picker && language != nearby.language) {
    nearby.language = language;
    const auto *caption = i18n::chinese(language) ? &lv_font_montserrat_16 : &lv_font_montserrat_14;
    for (auto *label : {nearby.showLabel, nearby.pickerStatus, nearby.status, nearby.furtherLabel})
      lv_obj_set_style_text_font(label, caption, 0);
    lv_label_set_text(nearby.title, tr(Text::NearbyTitle));
    for (unsigned i = 0; i < 5; ++i)
      lv_label_set_text(nearby.categoryNames[i], tr(categoryTitles[i]));
    lv_label_set_text(nearby.showLabel, tr(Text::NearbyShowButton));
    lv_label_set_text(nearby.furtherLabel, tr(Text::NearbySearchFurther));
    nearbyPickerStatus();
    for (auto &marker : nearby.markers) {
      lv_obj_set_style_text_font(marker.distance, caption, 0);
      lv_obj_set_style_text_font(marker.count, caption, 0);
    }
    if (nearby.showingMap) {
      nearbyDismissChooser();
      nearbyRefreshStatus();
      nearby.lastLayoutMs = 0; // Refresh localized distances on this tick.
    }
  }
  if (activeTile != NEARBY || !nearby.showingMap) return;
  const uint32_t currentEpoch = mapView.currentMapEpoch();
  if (nearby.mapEpoch != currentEpoch) {
    mapView.cancelNearbySearch();
    nearby.mapEpoch = currentEpoch;
    nearby.querying = false;
    nearby.querySequence = 0;
    nearby.haveResults = false;
    nearbyReset(nearby.result);
    nearbyReset(nearby.layout);
    nearby.wasOnMap.fill(false);
    nearby.distanceKilometres.fill(false);
    nearby.highlightedResult = 255;
    nearby.lastLayoutMs = 0;
    for (auto &marker : nearby.markers)
      lv_obj_add_flag(marker.button, LV_OBJ_FLAG_HIDDEN);
    nearbyDismissChooser();
    nearbyStartSearch(nowMs);
  }
  uint32_t sequence = 0;
  auto &replacement = nearby.replacement;
  if (mapView.takeNearbySearchResult(sequence, replacement) &&
      sequence == nearby.querySequence) {
    // Chooser rows refer to this result snapshot. Never let a row tap select
    // a different place after a fresh query reorders the result indices.
    nearbyDismissChooser();
    nearby.querying = false;
    if (replacement.status == map_nearby_storage::Status::Ok) {
      std::array<bool, map_nearby_layout::kMaximumResults> nextUnits{};
      std::array<bool, map_nearby_layout::kMaximumResults> nextOnMap{};
      uint8_t nextHighlighted = 255;
      for (uint8_t next = 0; next < replacement.count; ++next) {
        nextUnits[next] = replacement.places[next].directDistanceM >= 1000.0;
        if (!nearby.haveResults) continue;
        for (uint8_t previous = 0; previous < nearby.result.count; ++previous) {
          if (!map_nearby_query::sameRecord(replacement.places[next],
                                            nearby.result.places[previous]))
            continue;
          nextUnits[next] = nearby.distanceKilometres[previous];
          nextOnMap[next] = nearby.wasOnMap[previous];
          if (previous == nearby.highlightedResult)
            nextHighlighted = next;
          break;
        }
      }
      nearby.result = replacement;
      nearby.haveResults = true;
      nearby.distanceKilometres = nextUnits;
      nearby.wasOnMap = nextOnMap;
      nearby.highlightedResult = nextHighlighted;
      nearby.lastLayoutMs = 0;
    } else if (replacement.status != map_nearby_storage::Status::Cancelled) {
      nearby.haveResults = false;
      nearbyReset(nearby.result);
      for (auto &marker : nearby.markers)
        lv_obj_add_flag(marker.button, LV_OBJ_FLAG_HIDDEN);
    }
    switch (replacement.status) {
    case map_nearby_storage::Status::Ok:
      nearbyShowResults();
      break;
    case map_nearby_storage::Status::Unavailable:
      nearbySetStatus(Text::NearbyMapUpdateRequired);
      break;
    case map_nearby_storage::Status::Corrupt:
      nearbySetStatus(Text::NearbyPoiCorrupt);
      break;
    case map_nearby_storage::Status::ReadFailed:
      nearbySetStatus(Text::NearbyPoiReadFailed);
      break;
    case map_nearby_storage::Status::ResourceRejected:
      nearbySetStatus(Text::NearbyOutOfMemory);
      break;
    case map_nearby_storage::Status::Cancelled:
      nearby.querySequence = 0;
      nearbySetStatus(nearby.haveResults ? Text::NearbyInterruptedStale
                                         : Text::NearbyInterrupted);
      break;
    }
  }
  if (nearby.querying &&
      !mapView.nearbySearchIsCurrent(nearby.querySequence)) {
    // Map activation can supersede a worker query without returning a result
    // to this screen. Retire only that sequence; never cancel a replacement
    // generation or discard a slow query that is still making bounded progress.
    nearby.querying = false;
    nearby.querySequence = 0;
    nearby.lastQueryMs = nowMs;
    nearbySetStatus(nearby.haveResults ? Text::NearbyInterruptedStale
                                       : Text::NearbyInterrupted);
  }
  const bool canExpand = nearby.radiusM < 25000.0 &&
      !nearby.querying && nearby.haveResults && nearby.result.count < map_nearby_query::resultLimit(nearby.selectedMask);
  if (canExpand)
    lv_obj_clear_flag(nearby.furtherButton, LV_OBJ_FLAG_HIDDEN);
  else
    lv_obj_add_flag(nearby.furtherButton, LV_OBJ_FLAG_HIDDEN);

  map_nearby_query::Position current;
  if (!nearbyRefreshPosition(nowMs, current)) {
    refreshNearbyMarkers(nowMs);
    return;
  }
  if (!nearby.querying &&
      static_cast<uint32_t>(nowMs - nearby.lastQueryMs) >= 5000U &&
      (nearby.querySequence == 0 ||
       (nearby.haveResults &&
       map_nearby_query::distanceMeters(current, nearby.lastQueryPosition) >=
           50.0))) {
    nearbyStartSearch(nowMs);
  }
  refreshNearbyMarkers(nowMs);
}

bool showingMap() { return nearby.showingMap; }

lv_obj_t *overlay() { return nearby.overlay; }

} // namespace nearby_screen

#endif // MAP_POIS_RUNTIME_ENABLED
