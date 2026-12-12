// The pre-connection screens (waitingScr.cpp): Welcome with the app code,
// the pairing comparison, and each status the device shows while it waits
// for, connects to and hears from the iPhone.
#include "render_core.hpp"
#include "render_state.hpp"

#include "../../lib/gui/src/waitingScr.hpp"

#include <cstdlib>

namespace {

using pre_connection_presentation::Phase;
using pre_connection_presentation::Snapshot;

RENDER_SCENE("pairing") {
  render_state::reset();
  createWaitingScr();
  lv_screen_load(waitingScreen);
  const struct {
    const char *state;
    Phase phase;
    Snapshot snapshot;
  } phases[] = {
      {"welcome", Phase::Welcome, {false, false, false, false, false, 0}},
      {"pairing-code", Phase::PairingComparison,
       {false, true, false, true, false, 482915}},
      {"pairing-confirmed", Phase::PairingConfirmed,
       {false, true, false, true, true, 482915}},
      {"waiting-for-iphone", Phase::WaitingForIPhone,
       {true, false, false, false, false, 0}},
      {"connecting", Phase::Connecting, {true, true, false, false, false, 0}},
      {"getting-location", Phase::GettingLocation,
       {true, true, true, false, false, 0}},
  };
  for (const auto &item : phases) {
    if (pre_connection_presentation::resolve(item.snapshot) != item.phase)
      std::abort(); // the snapshot no longer means this phase
    updateWaitingOwnershipStatus(item.snapshot);
    render::advance(100);
    render::capture("pairing", item.state);
  }
  render_state::batteryCharging = true;
  render_state::batteryPercent = 12;
  lv_obj_send_event(waitingScreen, LV_EVENT_SCREEN_LOADED, nullptr);
  render::capture("pairing", "getting-location-low-battery-charging");
}

} // namespace
