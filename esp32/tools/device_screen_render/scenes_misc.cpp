// Battery status, map activation, deferred shutdown and friends' badges.
#include "render_core.hpp"
#include "render_state.hpp"
#include "../../lib/i18n/i18n.hpp"

#include "../../lib/gui/src/batteryStatusScr.hpp"
#include "../../lib/gui/src/mapOperationViews.hpp"
#include "../../lib/social_riders/social_riders_view.hpp"

#include <cstdio>

namespace {

bool round() { return render::panelWidth() == render::panelHeight(); }

RENDER_SCENE("battery-status") {
  render_state::reset();
  // mainScr.cpp createMainScr(): the Battery Status tile.
  lv_obj_t *tile = lv_obj_create(lv_screen_active());
  lv_obj_remove_style_all(tile);
  lv_obj_set_size(tile, render::panelWidth(), render::panelHeight());
  lv_obj_clear_flag(tile, LV_OBJ_FLAG_SCROLLABLE);
  batteryStatusScr(tile);
  lv_obj_add_event_cb(tile, updateBatteryStatusEvent, LV_EVENT_VALUE_CHANGED,
                      nullptr);
  const struct {
    const char *state;
    bool deviceKnown;
    uint8_t device;
    bool deviceCharging;
    int16_t phone;
    bool phoneCharging;
  } states[] = {
      {"both-known", true, 76, false, 54, false},
      {"both-charging", true, 12, true, 100, true},
      {"phone-unknown", true, 76, false, -1, false},
      {"device-unknown", false, 0, false, 54, false},
  };
  for (const auto &item : states) {
    render_state::batteryKnown = item.deviceKnown;
    render_state::batteryPercent = item.device;
    render_state::batteryCharging = item.deviceCharging;
    render_state::phoneBatteryPercent = item.phone;
    render_state::phoneBatteryCharging = item.phoneCharging;
    lv_obj_send_event(tile, LV_EVENT_VALUE_CHANGED, nullptr);
    render::capture("battery-status", item.state);
  }
}

RENDER_SCENE("map-activation") {
  map_operation_views::ActivationProgress progress;
  const auto selected = i18n::activeLanguageId();
  // Start in another language and reuse the same panel after the change.
  i18n::setActiveLanguage(selected == i18n::LanguageId::English
                              ? i18n::LanguageId::German
                              : i18n::LanguageId::English);
  progress.update(true, 1, 1);
  i18n::setActiveLanguage(selected);
  progress.update(true, 1, 3);
  render::capture("map-activation", "starting");
  progress.update(true, 2, 50);
  render::capture("map-activation", "halfway");
  progress.update(false, 0, 0);
  progress.update(true, 5, 100);
  render::capture("map-activation", "complete");
  lv_obj_delete(progress.panel);
}

RENDER_SCENE("shutdown") {
  map_operation_views::DeferredShutdown notice;
  const auto selected = i18n::activeLanguageId();
  i18n::setActiveLanguage(selected == i18n::LanguageId::English
                              ? i18n::LanguageId::German
                              : i18n::LanguageId::English);
  notice.prepare();
  i18n::setActiveLanguage(selected);
  notice.refreshLanguage();
  lv_obj_add_flag(lv_screen_active(), LV_OBJ_FLAG_HIDDEN);
  lv_obj_add_flag(lv_layer_top(), LV_OBJ_FLAG_HIDDEN);
  lv_obj_clear_flag(notice.panel, LV_OBJ_FLAG_HIDDEN);
  render::capture("shutdown", "deferred");
  lv_obj_delete(notice.panel);
  lv_obj_clear_flag(lv_layer_top(), LV_OBJ_FLAG_HIDDEN);
  lv_obj_clear_flag(lv_screen_active(), LV_OBJ_FLAG_HIDDEN);
}

RENDER_SCENE("friends") {
  // The badges are drawn over the map; the map itself is left black.
  lv_obj_t *overlay = lv_obj_create(lv_screen_active());
  lv_obj_remove_style_all(overlay);
  lv_obj_set_size(overlay, render::panelWidth(), render::panelHeight());
  const double cx = render::panelWidth() / 2.0, cy = render::panelHeight() / 2.0;
  const auto frame = [&](bool courseUp, bool fallback, uint16_t scale) {
    social_riders::beginFrame();
    const char *initials[] = {"NT", "AK", "MB", "JS"};
    const double positions[][2] = {{-90, -80}, {70, -40}, {-110, 40}};
    // The fourth friend is off screen: mapScr.cpp pins the badge to the rim.
    const auto badge = social_riders::badgeGeometry(scale);
    const auto rim = social_riders::edge(0.6, 0.8, render::panelWidth(),
                                         render::panelHeight(), round(),
                                         badge.halfWidth(), badge.halfHeight());
    for (std::size_t i = 0; i < 4; ++i) {
      social_riders::Rider rider{};
      rider.present = true;
      rider.age = i == 2 ? 20 : 0;
      std::snprintf(rider.initials, sizeof(rider.initials), "%s", initials[i]);
      const bool edge = i == 3;
      social_riders::draw(i, overlay, edge ? rim.x : cx + positions[i][0],
                          edge ? rim.y : cy + positions[i][1], rider, edge,
                          850 + 400 * i, 0, scale);
    }
    social_riders::addClusterMember(1);
    if (fallback)
      social_riders::showFallbackOrientation(overlay, courseUp);
    social_riders::endFrame();
  };
  frame(true, false, social_riders::MIN_MARKER_SCALE);
  render::capture("friends", "badges");
  frame(true, false, 200);
  render::capture("friends", "badges-size-200");
  // The same orientation must change wording and font when the rider
  // changes language without changing the map heading.
  const auto selected = i18n::activeLanguageId();
  i18n::setActiveLanguage(i18n::LanguageId::English);
  frame(true, true, social_riders::MIN_MARKER_SCALE);
  i18n::setActiveLanguage(selected);
  frame(true, true, social_riders::MIN_MARKER_SCALE);
  render::capture("friends", "no-map-course-up");
  frame(false, true, social_riders::MIN_MARKER_SCALE);
  render::capture("friends", "no-map-north-up");
  social_riders::hideView();
}

} // namespace
