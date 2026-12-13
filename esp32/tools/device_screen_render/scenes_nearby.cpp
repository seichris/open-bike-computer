// Exercise the POI-enabled screen using the same tap callbacks as the
// hardware. Include the screen here so the test can drive its private
// buttons without adding any test API to the firmware.
#include "render_core.hpp"
#include "render_state.hpp"
#include "../../lib/gui/src/nearbyScr.cpp"
#include <cstdlib>
#include <cstring>

lv_obj_t *mapTile = nullptr;

namespace nearby_screen {

RENDER_SCENE("nearby") {
  render_state::reset();
  mainScreen = lv_screen_active();
  mapTile = lv_obj_create(mainScreen);
  lv_obj_remove_style_all(mapTile);
  lv_obj_set_size(mapTile, TFT_WIDTH, TFT_HEIGHT);
  activeTile = NEARBY;
  const auto now = render::nowMs();
  gps.presentationSample.source = RidePositionSource::AuthenticatedBle;
  gps.gpsData.latitude = 47.0;
  gps.gpsData.longitude = 5.0;
  auto &sample = render_state::ble.gpsSource;
  sample.ageKnown = true;
  sample.source = RidePositionSource::AuthenticatedBle;
  sample.capturedAtMs = now;
  const auto selected = i18n::activeLanguageId();
  const auto other = selected == i18n::LanguageId::English
                         ? i18n::LanguageId::German
                         : i18n::LanguageId::English;
  auto tap = [](lv_obj_t *control) {
    lv_obj_send_event(control, LV_EVENT_CLICKED, nullptr);
  };

  i18n::setActiveLanguage(other);
  createNearbyScreen();
  showNearbyPicker();
  i18n::setActiveLanguage(selected);
  serviceNearbyScreen(now);
  render::capture("nearby", "picker");

  i18n::setActiveLanguage(other);
  serviceNearbyScreen(now);
  for (int i = 0; i < 3; ++i)
    tap(nearby.categoryButtons[i]);
  tap(nearby.showButton);
  i18n::setActiveLanguage(selected);
  serviceNearbyScreen(now);
  if (!nearby.querying || mapView.requests != 1 ||
      std::strcmp(lv_label_get_text(nearby.status), tr(Text::NearbyFinding)))
    std::abort();
  render::capture("nearby", "search");

  // Two categories in one group. Leave the third category missing and
  // exercise the partial coverage warning at the same time.
  auto &result = mapView.reply;
  result.status = map_nearby_storage::Status::Ok;
  result.coverageComplete = false;
  result.count = 2;
  result.places[0].category = 1;
  result.places[1].category = 2;
  result.places[0].position = {47.01, 5.0};
  result.places[1].position = {47.02, 5.0};
  mapView.ready = true;
  serviceNearbyScreen(now + 10);
  if (nearby.querying || !nearby.haveResults || !nearby.layout.count)
    std::abort();
  render::capture("nearby", "partial");
  tap(nearby.markers[0].button);
  if (lv_obj_has_flag(nearby.chooser, LV_OBJ_FLAG_HIDDEN))
    std::abort();
  render::capture("nearby", "chooser");

  // A language switch dismisses rows bound to the old snapshot. It must
  // not discard the map, issue another request or change the retry clock.
  const auto lastRequest = nearby.lastQueryMs;
  i18n::setActiveLanguage(other);
  serviceNearbyScreen(now + 20);
  i18n::setActiveLanguage(selected);
  serviceNearbyScreen(now + 25);
  if (!lv_obj_has_flag(nearby.chooser, LV_OBJ_FLAG_HIDDEN) ||
      lv_obj_has_flag(nearby.overlay, LV_OBJ_FLAG_HIDDEN) ||
      nearby.querying || mapView.requests != 1 || nearby.lastQueryMs != lastRequest)
    std::abort();
  render::capture("nearby", "cached");

  sample.ageKnown = false;
  serviceNearbyScreen(now + 30);
  if (!nearby.waitingForPosition) std::abort();
  render::capture("nearby", "stale");
  sample.ageKnown = true;
  serviceNearbyScreen(now + 40);
  if (!nearby.querying || mapView.requests != 2) std::abort();
  render::capture("nearby", "updating");
  result.count = 0;
  mapView.ready = true;
  serviceNearbyScreen(now + 50);
  render::capture("nearby", "empty-partial");
  tap(nearby.furtherButton);
  result.coverageComplete = true;
  mapView.ready = true;
  serviceNearbyScreen(now + 60);
  if (mapView.requests != 3 || nearby.result.count || nearby.querying)
    std::abort();
  render::capture("nearby", "empty-complete");
  hideNearbyScreen();
  mainScreen = mapTile = nullptr;
  activeTile = 0;
}

} // namespace nearby_screen
