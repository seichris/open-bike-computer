#include "../../lib/i18n/format.hpp"
// The Navigation screen (navScr.cpp and its destination list,
// destinationPicker.cpp) and the Map + Navigation overlay
// (mapGuidanceOverlay.cpp). mainScr.cpp's glue cannot be built on the host;
// the few lines of it these screens need are mirrored here and marked so.
#include "render_core.hpp"
#include "render_state.hpp"

#include "../../lib/gui/src/destinationPicker.hpp"
#include "../../lib/gui/src/mapAvailabilityMessage.hpp"
#include "../../lib/gui/src/mapGuidanceLayout.hpp"
#include "../../lib/gui/src/mapGuidanceOverlay.hpp"
#include "../../lib/gui/src/navScr.hpp"
#include "../../lib/i18n/i18n.hpp"
#include "../../lib/tft/tft.hpp"

#include <cstdio>
#include <cstring>

namespace {

using i18n::Text;
using i18n::tr;

// mainScr.cpp navigationArrowAngle().
int16_t arrowAngle(uint8_t iconID) {
  switch (iconID) {
  case 2: return -900;
  case 3: return 900;
  case 4: return 1800;
  default: return 0;
  }
}

// mainScr.cpp setNavigationDistanceLabel(), without the map scheduler's
// presentation hysteresis (a still frame shows the distance it was given).
void setDistance(lv_obj_t *label, uint16_t meters) {
  char text[24];
  if (meters >= 1000) {
    const uint16_t deciKilometers = (meters + 50U) / 100U;
    std::snprintf(text, sizeof(text), "%u%c%u km", deciKilometers / 10U, i18n::decimalPoint(),
                  deciKilometers % 10U);
  } else {
    std::snprintf(text, sizeof(text), "%u m", meters);
  }
  lv_label_set_text(label, text);
}

#include "actions.inc"

struct Instruction {
  const char *state;
  uint8_t icon;
  uint16_t meters;
  unsigned index;
  const char *street = "";
  const char *action() const {
    return actions[static_cast<unsigned>(i18n::activeLanguage())][index];
  }
};

constexpr Instruction kInstructions[] = {
    {"continue", 1, 1200, 0},
    {"turn-right-onto", 3, 250, 1, "Rua António"},
    {"turn-left-long-street", 2, 80, 2, "Al Mustaqbal Street Service Road"},
    {"roundabout-exit", 3, 450, 3, "Jumeirah Beach Road"},
    {"u-turn", 4, 15, 4},
    {"arrive", 1, 0, 5},
};

lv_obj_t *navTile = nullptr;

// mainScr.cpp createMainScr(): the Navigation tile.
void createNavigationTile() {
  navTile = lv_obj_create(lv_screen_active());
  lv_obj_remove_style_all(navTile);
  lv_obj_set_size(navTile, TFT_WIDTH, TFT_HEIGHT);
  lv_obj_set_pos(navTile, 0, 0);
  lv_obj_clear_flag(navTile, LV_OBJ_FLAG_SCROLLABLE);
  navigationScr(navTile);
  destination_picker::createNavigationPicker(navTile);
}

// mainScr.cpp updateNavEvent(): guidance, or the destination list.
void showGuidance(const Instruction *instruction) {
  lv_obj_t *picker = destination_picker::navigationPickerContainer();
  const bool guiding = instruction != nullptr;
  const auto setHidden = [](lv_obj_t *object, bool hidden) {
    if (hidden)
      lv_obj_add_flag(object, LV_OBJ_FLAG_HIDDEN);
    else
      lv_obj_clear_flag(object, LV_OBJ_FLAG_HIDDEN);
  };
  setHidden(nameNav, !guiding);
  setHidden(distNav, !guiding);
  setHidden(arrowNav, !guiding);
  setHidden(picker, guiding);
  if (!guiding) {
    lv_label_set_text(distNav, "--");
    lv_image_set_rotation(arrowNav, 0);
    destination_picker::renderNavigationPicker();
    return;
  }
  char formatted[242];
  formatNavigationInstruction(instruction->action(), instruction->street, formatted, sizeof(formatted));
  setNavigationInstruction(formatted);
  setDistance(distNav, instruction->meters);
  lv_image_set_rotation(arrowNav, arrowAngle(instruction->icon));
}

void favourites(std::initializer_list<const char *> names) {
  static uint32_t revision = 0;
  auto &catalog = render_state::destinations;
  catalog = DestinationCatalogSnapshot{};
  catalog.generation = 7;
  catalog.revision = ++revision;
  for (const char *name : names) {
    DeviceDestination &item = catalog.items[catalog.count];
    item.token = static_cast<uint16_t>(catalog.count + 1);
    item.kind = DestinationKind::Favorite;
    std::snprintf(item.label, sizeof(item.label), "%s", name);
    ++catalog.count;
  }
}

void pickerStatus(DestinationPickerStatusCode code, Text message) {
  auto &status = render_state::destinationStatus;
  status.revision += 1;
  status.code = code;
  status.message = message;

}

RENDER_SCENE("navigation") {
  render_state::reset();
  createNavigationTile();
  for (const Instruction &instruction : kInstructions) {
    showGuidance(&instruction);
    render::capture("navigation", instruction.state);
  }

  // A sign plus a full 120-byte street exceeds the smallest font's
  // available height. A fixed-height WRAP label can still draw the top
  // of its next line in LVGL's extended draw area.
  constexpr char longStreet[] =
      "Avenida de la Constitución / Paseo de la Castellana / Calle de Alcalá / "
      "Avenida de América / Camino Real de San José";
  static_assert(sizeof(longStreet) == 121);
  char action[121];
  std::snprintf(action, sizeof(action), "%s - %s",
                actions[static_cast<unsigned>(i18n::activeLanguage())][3],
                "Łódź / Łęczyca / Frankfurt am Main / Straße des 17. Juni / Dresden");
  char text[242];
  formatNavigationInstruction(action, longStreet, text, sizeof(text));
  setNavigationInstruction(text);
  setDistance(distNav, 120);
  lv_image_set_rotation(arrowNav, 0);
  render::capture("navigation", "long-instruction");

  // The destination list (no route): empty, saved places, and the statuses
  // ble_navigation.cpp stores for a tapped place.
  render_state::destinationStatus.revision = 1;
  favourites({});
  showGuidance(nullptr);
  render::capture("navigation", "list-no-saved-destinations");
  favourites({"Home", "Office", "Kite Beach"});
  showGuidance(nullptr);
  render::capture("navigation", "list-three-saved");
  favourites({"Home", "Office", "Kite Beach", "Dubai Marina Mall",
              "Al Qudra Cycle Track Car Park", "Nad Al Sheba Cycle Park",
              "Jumeirah Beach Hotel Bike Rental Station", "Gym"});
  showGuidance(nullptr);
  render::capture("navigation", "list-eight-saved-long");
  favourites({"Home", "Office", "Kite Beach"});
  pickerStatus(DestinationPickerStatusCode::Calculating, Text::NavigationStarting);
  showGuidance(nullptr);
  render::advance(300);
  render::capture("navigation", "list-starting");
  pickerStatus(DestinationPickerStatusCode::Failed, Text::NavigationOpenApp);
  showGuidance(nullptr);
  render::capture("navigation", "list-failed-open-app");
  pickerStatus(DestinationPickerStatusCode::Failed, Text::NavigationOpenIphone);
  showGuidance(nullptr);
  render::capture("navigation", "list-failed-open-iphone");
  pickerStatus(DestinationPickerStatusCode::Failed,
               Text::NavigationNotificationFailed);
  showGuidance(nullptr);
  render::capture("navigation", "list-failed-notification");
  pickerStatus(DestinationPickerStatusCode::Stale,
               Text::NavigationDestinationListChanged);
  showGuidance(nullptr);
  render::capture("navigation", "list-changed");
}

RENDER_SCENE("map-availability") {
  // A route crossing behind the notice must stay behind its opaque backing.
  auto *tile = lv_screen_active();
  auto *line = lv_obj_create(tile);
  lv_obj_remove_style_all(line);
  lv_obj_set_size(line, 12, render::panelHeight() - 64);
  lv_obj_center(line);
  lv_obj_set_style_bg_color(line, lv_color_hex(0x008CFF), 0);
  lv_obj_set_style_bg_opa(line, LV_OPA_COVER, 0);
  auto *overlay = lv_obj_create(tile);
  lv_obj_remove_style_all(overlay);
  lv_obj_set_size(overlay, render::panelWidth(), render::panelHeight());
  map_availability::Message message;
  const auto selected = i18n::activeLanguageId();
  i18n::setActiveLanguage(i18n::LanguageId::English);
  message.update(overlay, true, true);
  i18n::setActiveLanguage(selected);
  message.update(overlay, true, true);
  render::capture("map-availability", "no-coverage");
  message.update(overlay, false, true);
  message.update(overlay, true, false);
  render::capture("map-availability", "no-card");
}

RENDER_SCENE("map-navigation") {
  render_state::reset();
  // The overlay sits on the main screen above the map tile; the map itself
  // is drawn by the tile renderer and is left black here.
  const MapGuidanceOverlayParts parts =
      createMapGuidanceOverlayParts(lv_screen_active());
  const auto show = [&parts](const Instruction &instruction) {
    setMapGuidanceStreet(parts, instruction.action(), instruction.street, arrowAngle(instruction.icon));
    lv_image_set_rotation(parts.arrow, arrowAngle(instruction.icon));
    setDistance(parts.distance, instruction.meters);
    lv_obj_clear_flag(parts.overlay, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(parts.overlay);
  };
  for (uint8_t size = map_guidance_layout::kMinimumSize;
       size <= map_guidance_layout::kMaximumSize; ++size) {
    for (bool street : {true, false}) {
      setMapGuidanceLayout(parts, street, size);
      show(kInstructions[2]);
      char state[48];
      std::snprintf(state, sizeof(state), "size-%u-%s", size,
                    street ? "street" : "no-street");
      render::capture("map-navigation", state);
    }
  }
  setMapGuidanceLayout(parts, true, map_guidance_layout::kDefaultSize);
  for (const Instruction &instruction : kInstructions) {
    show(instruction);
    char state[64];
    std::snprintf(state, sizeof(state), "default-%s", instruction.state);
    render::capture("map-navigation", state);
  }
}

} // namespace
