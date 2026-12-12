// Screens whose files already build on the host without stubs: the Speed and
// Power and Cadence gauges, the clock face and Music.
#include "render_core.hpp"

#include "../../lib/board/board.hpp"
#include "../../lib/gui/src/clockFaceScr.hpp"
#include "../../lib/gui/src/musicScr.hpp"
#include "../../lib/gui/src/rideGaugeScr.hpp"

#include <cstring>
#include <vector>

namespace {

using ride_telemetry_presenter::ViewModel;
using workout_telemetry_protocol::SessionState;

lv_obj_t *fullPage() {
  lv_obj_t *page = lv_obj_create(lv_screen_active());
  lv_obj_remove_style_all(page);
  lv_obj_set_size(page, render::panelWidth(), render::panelHeight());
  return page;
}

ViewModel liveRide() {
  ViewModel model{};
  model.usesWorkout = true;
  model.sessionState = SessionState::Running;
  model.speedTenthsKmh = {true, 284};
  model.averageSpeedTenthsKmh = {true, 252};
  model.maximumSpeedTenthsKmh = {true, 512};
  model.cyclingPowerWatts = {true, 247};
  model.cyclingCadenceTenthsRpm = {true, 920};
  model.averageCadenceTenthsRpm = {true, 840};
  model.currentHeartRateBpm = {true, 148};
  model.distanceMeters = {true, 42195};
  model.elapsedSeconds = {true, 5025};
  model.wallElapsedSeconds = {true, 5400};
  return model;
}

void gauge(const char *screen,
           void (*show)(lv_obj_t *, const ViewModel &, bool)) {
  lv_obj_t *page = fullPage();
  ViewModel idle{};
  show(page, idle, false);
  render::advance(600);
  render::capture(screen, "no-data");

  ViewModel live = liveRide();
  show(page, live, true);
  render::advance(1500);
  render::capture(screen, "live");

  ViewModel noSensor = liveRide();
  noSensor.cyclingPowerWatts = {};
  noSensor.cyclingCadenceTenthsRpm = {};
  noSensor.averageCadenceTenthsRpm = {};
  show(page, noSensor, true);
  render::advance(1500);
  render::capture(screen, "no-sensor");

  ViewModel stale = liveRide();
  stale.stale = true;
  show(page, stale, true);
  render::advance(1500);
  render::capture(screen, "stale");
}

RENDER_SCENE("gauge-speed") { gauge("gauge-speed", ride_gauge::showSpeed); }

RENDER_SCENE("gauge-power-cadence") {
  gauge("gauge-power-cadence", ride_gauge::showPowerCadence);
}

RENDER_SCENE("clock") {
  lv_obj_t *page = fullPage();
  // 2026-12-11 (a Friday) 09:41 in Dubai (UTC+4), sunrise and sunset shown.
  const int64_t friday = 1796967660;
  clock_face::show(page, clock_face::present(
                             {friday, local_time::encodeSetting(240, false),
                              true, 25.2048, 55.2708}));
  render::capture("clock", "24h");
  clock_face::show(page, clock_face::present(
                             {friday, local_time::encodeSetting(240, true),
                              true, 25.2048, 55.2708}));
  render::capture("clock", "12h");
  clock_face::show(page, clock_face::present(
                             {friday, local_time::UNKNOWN, false, 0, 0}));
  render::capture("clock", "utc-no-position");
  clock_face::show(page, clock_face::present({0, local_time::UNKNOWN, false, 0, 0}));
  render::capture("clock", "no-time");
}

void ignoreAction(music_screen::Action) {}

music_screen::Input playing(const char *title, const char *artist,
                            const char *info) {
  music_screen::Input input;
  input.link = music_screen::Link::Ready;
  const auto apply = [&](uint8_t entity, uint8_t attribute, const char *value) {
    std::vector<uint8_t> bytes{entity, attribute, 0};
    bytes.insert(bytes.end(), value, value + std::strlen(value));
    apple_media::applyEntityUpdate(input.now, bytes.data(), bytes.size(), 0);
  };
  apply(0, 0, "Spotify");
  apply(2, 2, title);
  apply(2, 0, artist);
  apply(2, 3, "227.0");
  apply(0, 1, info);
  const uint8_t commands[] = {0, 1, 2, 3, 4};
  apple_media::applySupportedCommands(input.now, commands, sizeof(commands));
  return input;
}

RENDER_SCENE("music") {
  lv_obj_t *page = fullPage();
  using music_screen::Link;
  const struct {
    Link link;
    const char *state;
  } statuses[] = {
      {Link::NoPhone, "no-phone"},     {Link::NeedsPairing, "needs-pairing"},
      {Link::Pairing, "pairing"},      {Link::Connecting, "connecting"},
      {Link::Unavailable, "unavailable"}, {Link::NoTouch, "no-touch"},
      {Link::Ready, "ready-nothing-playing"},
  };
  for (const auto &status : statuses) {
    music_screen::Input input;
    input.link = status.link;
    music_screen::show(page, music_screen::present(input), ignoreAction);
    render::capture("music", status.state);
  }
  music_screen::show(
      page,
      music_screen::present(playing("Tour de France", "Kraftwerk", "1,1.0,84.0")),
      ignoreAction);
  render::capture("music", "playing");
  music_screen::show(
      page, music_screen::present(playing("Podcast", "Host", "0,0,90")),
      ignoreAction);
  render::capture("music", "paused");
}

} // namespace
