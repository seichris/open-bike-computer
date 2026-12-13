// Exercise the firmware's LVGL setters, including their blank / "--" fallback.
// A pixel baseline alone can accept an empty label on both preview and device.
#define RIDE_STATS_PREVIEW_NO_MAIN
#include "../ride_stats_preview/emit_preview.cpp"

static void verifySlot(std::size_t index) {
  auto &slot = configurableSlots[index];
  const auto rect = ride_telemetry_layout::configurableSlotRect(rideLayout, index);
  ride_stats_widget::Presentation widget{};
  widget.kind = ride_stats_widget::PresentationKind::ZoneStrip;
  widget.available = true;
  for (auto heart : {true, false}) {
    widget.zoneShowsHeart = heart;
    for (std::size_t count = 3; count <= ride_telemetry_layout::kMaximumZoneCount; ++count) {
      widget.zoneCount = count;
      const bool showHeart = heart && count == 5;
      const auto key = showHeart ? i18n::Text::RideZoneStripLabel
                                 : i18n::Text::RideZoneStripLabelShort;
      for (std::size_t active = 0; active < count; ++active) {
        widget.zoneIndex = active;
        slot.displayedZone = -2;  // Fresh slot, as in updateConfigurableSlots.
        updateConfigurableZone(slot, rect, widget);
        char expected[32]{};
        std::snprintf(expected, sizeof expected, i18n::tr(key),
                      static_cast<unsigned>(active + 1));
        lv_obj_update_layout(ridePage);
        auto *label = slot.zoneLabel;
        assert(lv_obj_has_flag(slot.zoneHeart, LV_OBJ_FLAG_HIDDEN) == !showHeart);
        assert(!lv_obj_has_flag(label, LV_OBJ_FLAG_HIDDEN));
        assert(*expected && std::strcmp(lv_label_get_text(label), expected) == 0);
        const auto *font = lv_obj_get_style_text_font(label, LV_PART_MAIN);
        assert(ride_metric_typography::supportsText(font, expected));
        assert(!i18n::chinese() || nominalSize(font) >= 16);
        assert(font->line_height <= lv_obj_get_height(label));
        assert(lv_text_get_width(expected, std::strlen(expected), font, 0) <=
               lv_obj_get_width(label) - 4);
      }
    }
  }
}

int main() {
  lv_init();
  auto *display = lv_display_create(466, 466);
  assert(display);
  for (uint8_t id = 0; id < i18n::kLanguageIdCount; ++id) {
    if (!i18n::setActiveLanguage(static_cast<i18n::LanguageId>(id))) return 1;
    for (int width : {466, 410}) {
      const int height = width == 466 ? 466 : 502;
      lv_display_set_resolution(display, width, height);
      rideLayout = ride_telemetry_layout::makeLayout(width, height);
      ridePage = lv_obj_create(lv_screen_active());
      lv_obj_remove_style_all(ridePage);
      lv_obj_set_size(ridePage, width, height);
      for (std::size_t index = 0; index < configurableSlots.size(); ++index) {
        createConfigurableSlot(index);
        verifySlot(index);
      }
      lv_obj_delete(ridePage);
      ridePage = nullptr;
    }
  }
  lv_display_delete(display);
  lv_deinit();
}
