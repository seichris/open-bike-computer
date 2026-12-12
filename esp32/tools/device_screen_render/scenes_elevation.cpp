// Route Elevation (elevationScr.cpp): each message it shows before a profile
// arrives, and a profile with the rider's progress. The screen exists on the
// AMOLED boards only (route_elevation_config.hpp).
#include "../../lib/route_elevation/route_elevation_config.hpp"
#if ROUTE_ELEVATION_SCREEN_ENABLED
#include "render_core.hpp"

#include "../../lib/gui/src/elevationScr.hpp"
#include "../../lib/route_elevation/route_elevation_runtime.hpp"

namespace rep = route_elevation_protocol;

namespace {
route_elevation_runtime::Snapshot published{};
bool phoneConnected = true;
bool profilesSupported = true;
bool connected() { return phoneConnected; }
bool supported() { return profilesSupported; }

void publish() { published.revision += 1; }

void binding(rep::ProfileState state, rep::Reason reason = rep::Reason::Unspecified) {
  published.hasProfile = false;
  published.hasProgress = false;
  published.binding = {41, 3, state, reason};
  publish();
}

// A 42 km route over two climbs, from integer steps (no floating point, so
// every host draws the same chart).
rep::Profile hillyRoute(uint8_t flags) {
  rep::Profile profile{};
  profile.routeToken = 41;
  profile.revision = 3;
  profile.flags = flags;
  profile.source = static_cast<uint8_t>(rep::Source::HostedTerrain);
  profile.pointCount = 120;
  profile.coveragePermille = 1000;
  profile.totalDistanceM = 42000;
  profile.totalAscentM = 684;
  profile.totalDescentM = 652;
  int16_t elevation = 18;
  int16_t minimum = elevation, maximum = elevation;
  for (uint8_t i = 0; i < profile.pointCount; ++i) {
    const int step = i < 30 ? 6 : i < 45 ? -4 : i < 70 ? 9 : i < 90 ? -7 : i < 105 ? 2 : -5;
    elevation = static_cast<int16_t>(elevation + step);
    profile.points[i] = {i * 42000U / (profile.pointCount - 1U), elevation, 0};
    if (elevation < minimum) minimum = elevation;
    if (elevation > maximum) maximum = elevation;
  }
  profile.minimumElevationM = minimum;
  profile.maximumElevationM = maximum;
  return profile;
}
} // namespace

// The runtime's LVGL-task view (route_elevation_runtime.cpp).
namespace route_elevation_runtime {
bool snapshotIfChanged(uint32_t known, Snapshot &out) {
  if (known == published.revision)
    return false;
  out = published;
  return true;
}
} // namespace route_elevation_runtime

namespace {

RENDER_SCENE("elevation") {
  lv_obj_t *tile = lv_obj_create(lv_screen_active());
  lv_obj_remove_style_all(tile);
  lv_obj_set_size(tile, render::panelWidth(), render::panelHeight());
  ElevationScreenCallbacks callbacks{};
  callbacks.phoneConnected = connected;
  callbacks.profilesSupported = supported;
  phoneConnected = false;
  elevationScr(tile, callbacks);
  render::capture("elevation", "no-phone");
  phoneConnected = true;
  profilesSupported = false;
  updateElevationScr();
  render::capture("elevation", "app-update-needed");
  profilesSupported = true;
  binding(rep::ProfileState::Cleared);
  updateElevationScr();
  render::capture("elevation", "no-route");
  binding(rep::ProfileState::Loading);
  updateElevationScr();
  render::capture("elevation", "loading");
  const struct {
    const char *state;
    rep::Reason reason;
  } reasons[] = {
      {"unavailable-offline", rep::Reason::Offline},
      {"unavailable-not-permitted", rep::Reason::SourceNotPermitted},
      {"unavailable-service", rep::Reason::ServiceUnavailable},
      {"unavailable-quota", rep::Reason::QuotaExhausted},
      {"unavailable-no-coverage", rep::Reason::NoCoverage},
      {"failed-transfer", rep::Reason::TransferFailed},
      {"unavailable-route-too-long", rep::Reason::RouteTooLong},
  };
  for (const auto &item : reasons) {
    binding(item.reason == rep::Reason::TransferFailed ? rep::ProfileState::Failed
                                                       : rep::ProfileState::Unavailable,
            item.reason);
    updateElevationScr();
    render::capture("elevation", item.state);
  }

  const uint8_t complete = rep::BODY_FLAG_STATS_COMPLETE | rep::BODY_FLAG_ASCENT_VALID |
                           rep::BODY_FLAG_RANGE_VALID;
  const struct {
    const char *state;
    uint8_t flags;
    bool progress;
  } profiles[] = {
      {"profile-before-start", complete, false},
      {"profile-riding", complete, true},
      {"profile-some-estimated", complete | rep::BODY_FLAG_INCLUDES_ESTIMATED, true},
      {"profile-partial", rep::BODY_FLAG_PARTIAL | rep::BODY_FLAG_ASCENT_VALID, true},
      {"profile-uncertain-bridges", complete | rep::BODY_FLAG_AMBIGUOUS_STRUCTURES, true},
  };
  for (const auto &item : profiles) {
    published.binding = {41, 3, rep::ProfileState::Ready, rep::Reason::Unspecified};
    published.hasProfile = true;
    published.profile = hillyRoute(item.flags);
    published.hasProgress = item.progress;
    published.progress = {};
    if (item.progress) {
      published.progress.sequence = 9;
      published.progress.progressM = 17400;
      published.progress.flags = rep::PROGRESS_ON_ROUTE | rep::PROGRESS_ELEVATION_VALID |
                                 rep::PROGRESS_GRADE_VALID |
                                 rep::PROGRESS_ASCENT_REMAINING_VALID;
      published.progress.elevationM = 214;
      published.progress.gradeDeciPercent = 64;
      published.progress.ascentRemainingM = 312;
    }
    publish();
    updateElevationScr();
    render::capture("elevation", item.state);
  }
}

} // namespace
#endif
