// The e-paper's own UI (epaper_ui.cpp): the status line it draws over every
// screen in each of its states, and the key menu. Every e-paper frame also
// gets the status line and the black-on-white pass (render_core.cpp).
#if defined(WAVESHARE_EPAPER_397)
#include "render_core.hpp"
#include "render_state.hpp"

#include "../../lib/gui/src/clockFaceScr.hpp"
#include "../../lib/gui/src/epaper_ui.hpp"

namespace {

// A plain screen under the status line: the clock face.
void clockPage() {
  lv_obj_t *page = lv_obj_create(lv_screen_active());
  lv_obj_remove_style_all(page);
  lv_obj_set_size(page, render::panelWidth(), render::panelHeight());
  clock_face::show(page, clock_face::present(
                             {1796967660, local_time::encodeSetting(240, false),
                              true, 25.2048, 55.2708}));
}

RENDER_SCENE("epaper-status") {
  render_state::reset();
  clockPage();
  render::capture("epaper-status", "default-keys");
  render_state::epaperFault = true;
  render::capture("epaper-status", "display-fault");
  render_state::reset();
  render_state::ownershipPairingCode = true;
  render::capture("epaper-status", "pairing-keys");
  render_state::reset();
  render_state::ble.connected = false;
  render_state::ble.authenticated = false;
  render::capture("epaper-status", "disconnected");
  render_state::reset();
  render_state::ble.authenticated = false;
  render::capture("epaper-status", "waiting-registration");
  render_state::reset();
  render_state::phoneGpsArriving = false;
  render::capture("epaper-status", "gps-stale");
  // Map states: the status line on a map screen (the map is not drawn).
  render_state::reset();
  render_state::mapScreenActive = true;
  render_state::camera = {true, true, true, true, true, true};
  render::capture("epaper-status", "map-update-failed");
  render_state::camera = {true, true, false, true, true, false};
  render::capture("epaper-status", "map-no-coverage");
  render_state::camera = {true, false, true, true, true, false};
  render::capture("epaper-status", "map-unavailable");
  render_state::reset();

  // The key menu (hold the centre key), then the screen's own controls.
  epaper_ui::context();
  render::capture("epaper-menu", "screen");
  epaper_ui::moveFocus(1);
  render::capture("epaper-menu", "screen-back-selected");
  epaper_ui::closeContext();
  render_state::mapScreenActive = true;
  epaper_ui::context();
  render::capture("epaper-menu", "map");
  epaper_ui::closeContext();
  render_state::mapScreenActive = false;
  epaper_ui::context();
  epaper_ui::activate(); // "Screen controls"
  render::capture("epaper-status", "controls-keys");
  epaper_ui::closeContext();
}

} // namespace
#endif
