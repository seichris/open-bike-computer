/**
 * @file destinationPicker.cpp
 * @brief The Navigation screen's destination list: the saved favourites the
 *        rider can tap to start a route, or the picker's status.
 */

#include "destinationPicker.hpp"
#include "mainScr.hpp"
#include "../../ble_navigation/ble_navigation.hpp"
#include "../../board/board.hpp"
#include "../../i18n/i18n.hpp"
#include "../../tft/tft.hpp"
#include "destinationPickerLayout.hpp"
#include <cstdint>

using i18n::Text;
using i18n::tr;

namespace destination_picker {

struct DestinationRowContext {
  uint32_t generation = 0;
  uint16_t token = 0;
};
struct DestinationPickerView {
  lv_obj_t *container = nullptr;
  i18n::Language language = i18n::Language::English;
  uint32_t catalogRevision = UINT32_MAX;
  uint32_t statusRevision = UINT32_MAX;
  bool showsHeading = false;
  DestinationRowContext
      rowContexts[destination_picker_protocol::MAX_ITEMS]{};
};
static DestinationPickerView navigationDestinationPicker;
static constexpr lv_point_precise_t DESTINATION_STAR_POINTS[] = {
    {9, 0},  {11, 6}, {18, 7}, {13, 11}, {15, 18}, {9, 14},
    {3, 18}, {5, 11}, {0, 7},  {7, 6},   {9, 0}};

static void refreshDestinationPickersAsync(void *userData);

static lv_obj_t *createDestinationPickerContainer(lv_obj_t *parent) {
  lv_obj_t *container = lv_obj_create(parent);
  lv_obj_remove_style_all(container);
  lv_obj_set_flex_flow(container, LV_FLEX_FLOW_COLUMN);
  lv_obj_set_flex_align(container, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START,
                        LV_FLEX_ALIGN_START);
  lv_obj_set_style_pad_all(container, 4, 0);
  lv_obj_set_style_pad_row(container, 4, 0);
  lv_obj_clear_flag(container, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_set_scrollbar_mode(container, LV_SCROLLBAR_MODE_OFF);
  lv_obj_clear_flag(container, LV_OBJ_FLAG_EVENT_BUBBLE);
  return container;
}

static void renderDestinationPicker(DestinationPickerView &picker) {
  if (!picker.container) {
    return;
  }

  const DestinationCatalogSnapshot catalog = getDestinationCatalogSnapshot();
  const DestinationPickerStatusSnapshot status =
      getDestinationPickerStatusSnapshot();
  const auto language = i18n::activeLanguage();
  if (language == picker.language && catalog.revision == picker.catalogRevision &&
      status.revision == picker.statusRevision) {
    return;
  }

  picker.language = language;
  picker.catalogRevision = catalog.revision;
  picker.statusRevision = status.revision;
  lv_obj_clean(picker.container);
  lv_obj_scroll_to_y(picker.container, 0, LV_ANIM_OFF);
  lv_obj_clear_flag(picker.container, LV_OBJ_FLAG_SCROLLABLE);
  lv_obj_set_scrollbar_mode(picker.container, LV_SCROLLBAR_MODE_OFF);
  lv_obj_set_style_pad_bottom(
      picker.container, destination_picker_layout::kBasePickerPadding, 0);

  uint8_t visibleFavoriteCount = 0;
  for (uint8_t i = 0; i < catalog.count; i++) {
    if (catalog.items[i].kind == DestinationKind::Favorite) {
      visibleFavoriteCount++;
    }
  }

  if (status.code != DestinationPickerStatusCode::Idle) {
    lv_obj_t *statusContent = lv_obj_create(picker.container);
    lv_obj_remove_style_all(statusContent);
    lv_obj_set_size(statusContent, LV_PCT(100), LV_PCT(100));
    lv_obj_clear_flag(statusContent, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_flex_flow(statusContent, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(statusContent, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_row(statusContent, 12, 0);

    // A spinner needs a panel that can animate; the e-paper shows the text.
    if (board::display::animations &&
        status.code == DestinationPickerStatusCode::Calculating) {
      lv_obj_t *spinner = lv_spinner_create(statusContent);
      lv_obj_set_size(spinner, 54, 54);
      lv_spinner_set_anim_params(spinner, 900, 220);
      lv_obj_set_style_arc_width(spinner, 5, LV_PART_MAIN);
      lv_obj_set_style_arc_color(spinner, lv_color_hex(0x3A3A3A),
                                 LV_PART_MAIN);
      lv_obj_set_style_arc_width(spinner, 5, LV_PART_INDICATOR);
      lv_obj_set_style_arc_color(spinner, lv_color_white(),
                                 LV_PART_INDICATOR);
    }

    lv_obj_t *label = lv_label_create(statusContent);
    lv_obj_set_width(label, LV_PCT(100));
    lv_obj_set_style_text_font(label, &lv_font_montserrat_18, 0);
    lv_obj_set_style_text_color(label, lv_color_white(), 0);
    lv_obj_set_style_text_align(label, LV_TEXT_ALIGN_CENTER, 0);
    lv_label_set_text_static(label, tr(status.message));
    return;
  }

  if (visibleFavoriteCount == 0) {
    lv_obj_t *label = lv_label_create(picker.container);
    lv_obj_set_width(label, LV_PCT(100));
    lv_obj_set_style_text_font(label, &lv_font_montserrat_18, 0);
    lv_obj_set_style_text_color(label, lv_color_white(), 0);
    lv_obj_set_style_text_align(label, LV_TEXT_ALIGN_CENTER, 0);
    lv_label_set_text_static(label, tr(Text::NavigationNoSavedDestinations));
    return;
  }

  int32_t headingHeight = 0;
  if (picker.showsHeading) {
    lv_obj_t *heading = lv_label_create(picker.container);
    lv_obj_set_width(heading, LV_PCT(100));
    lv_obj_set_height(heading, 34);
    lv_obj_set_style_text_font(heading, &lv_font_montserrat_24, 0);
    lv_obj_set_style_text_color(heading, lv_color_white(), 0);
    lv_obj_set_style_text_align(heading, LV_TEXT_ALIGN_CENTER, 0);
    lv_label_set_text_static(heading, tr(Text::NavigationChooseDestination));
    headingHeight = 34 + destination_picker_layout::kRowGap;
  }

  lv_obj_set_style_pad_bottom(
      picker.container,
      destination_picker_layout::bottomPadding(TFT_WIDTH, TFT_HEIGHT,
                                               visibleFavoriteCount),
      0);
  lv_obj_update_layout(picker.container);
  const int32_t rowWidth = lv_obj_get_content_width(picker.container);
  // Account for the row's horizontal padding and the label's left/right
  // padding, which reserves room for the favorite star.
  const int32_t labelTextWidth = rowWidth > 56 ? rowWidth - 56 : 1;
  int32_t totalRowHeight = 0;
  uint8_t createdRowCount = 0;
  for (uint8_t i = 0; i < catalog.count; i++) {
    const DeviceDestination &destination = catalog.items[i];
    if (destination.kind != DestinationKind::Favorite) {
      continue;
    }

    lv_point_t textSize{};
    lv_text_get_size(&textSize, destination.label, &lv_font_montserrat_24, 0,
                     0, labelTextWidth, LV_TEXT_FLAG_NONE);
    const int32_t rowHeight =
        destination_picker_layout::rowHeightForText(textSize.y);
    totalRowHeight += rowHeight;
    createdRowCount++;

    lv_obj_t *row = lv_btn_create(picker.container);
    lv_obj_remove_style_all(row);
    lv_obj_set_size(row, LV_PCT(100), rowHeight);
    lv_obj_clear_flag(row, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_clear_flag(row, LV_OBJ_FLAG_EVENT_BUBBLE);
    lv_obj_add_flag(row, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_flag(row, LV_OBJ_FLAG_PRESS_LOCK);
    lv_obj_set_style_pad_hor(row, 8, 0);
    lv_obj_set_style_pad_ver(row, 0, 0);
    lv_obj_add_event_cb(
        row,
        [](lv_event_t *event) {
          if (lv_event_get_code(event) != LV_EVENT_CLICKED) {
            return;
          }
          lv_event_stop_bubbling(event);
          const auto *context = static_cast<const DestinationRowContext *>(
              lv_event_get_user_data(event));
          if (context != nullptr) {
            const bool accepted = requestDestinationRoute(context->generation,
                                                          context->token);
            log_i("UI: destination tapped generation=%lu token=%u accepted=%d",
                  (unsigned long)context->generation, context->token,
                  accepted ? 1 : 0);
            (void)lv_async_call(refreshDestinationPickersAsync, nullptr);
          }
        },
        LV_EVENT_CLICKED, &picker.rowContexts[i]);
    picker.rowContexts[i].generation = catalog.generation;
    picker.rowContexts[i].token = destination.token;

    lv_obj_t *star = lv_line_create(row);
    lv_obj_remove_style_all(star);
    lv_line_set_points(star, DESTINATION_STAR_POINTS,
                       sizeof(DESTINATION_STAR_POINTS) /
                           sizeof(DESTINATION_STAR_POINTS[0]));
    lv_obj_set_style_line_width(star, 2, 0);
    lv_obj_set_style_line_color(star, lv_color_hex(0xFFD60A), 0);
    lv_obj_set_style_line_rounded(star, true, 0);
    lv_obj_align(star, LV_ALIGN_LEFT_MID, 5, 0);

    lv_obj_t *label = lv_label_create(row);
    lv_obj_set_width(label, LV_PCT(100));
    lv_obj_set_style_pad_left(label, 36, 0);
    lv_obj_set_style_pad_right(label, 4, 0);
    lv_obj_set_style_text_font(label, &lv_font_montserrat_24, 0);
    lv_obj_set_style_text_color(label, lv_color_white(), 0);
    lv_label_set_long_mode(label, LV_LABEL_LONG_WRAP);
    lv_label_set_text(label, destination.label);
    lv_obj_align(label, LV_ALIGN_LEFT_MID, 0, 0);
  }

  if (destination_picker_layout::needsScrolling(
          totalRowHeight + headingHeight, createdRowCount,
          lv_obj_get_content_height(picker.container))) {
    lv_obj_add_flag(picker.container, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(picker.container, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(picker.container, LV_SCROLLBAR_MODE_AUTO);
  }
}

static void refreshDestinationPickersAsync(void *userData) {
  (void)userData;
  if (!isMainScreen || mainScreen == nullptr) {
    return;
  }
  if (activeTile != NAV) {
    return;
  }
  updateNavEvent(nullptr);
  lv_obj_invalidate(mainScreen);
}

void createNavigationPicker(lv_obj_t *parent) {
  navigationDestinationPicker.container =
      createDestinationPickerContainer(parent);
  const int32_t navigationPickerInset =
      destination_picker_layout::fullScreenInset(TFT_WIDTH, TFT_HEIGHT);
  lv_obj_set_size(navigationDestinationPicker.container,
                  TFT_WIDTH - 2 * navigationPickerInset,
                  TFT_HEIGHT - 2 * navigationPickerInset);
  lv_obj_align(navigationDestinationPicker.container, LV_ALIGN_CENTER, 0, 0);
  lv_obj_set_style_bg_color(navigationDestinationPicker.container,
                            lv_color_black(), 0);
  lv_obj_set_style_bg_opa(navigationDestinationPicker.container, LV_OPA_COVER,
                          0);
  lv_obj_set_style_pad_all(navigationDestinationPicker.container, 4, 0);
  navigationDestinationPicker.catalogRevision = UINT32_MAX;
  navigationDestinationPicker.statusRevision = UINT32_MAX;
  navigationDestinationPicker.showsHeading = true;
}

lv_obj_t *navigationPickerContainer() {
  return navigationDestinationPicker.container;
}

void renderNavigationPicker() {
  renderDestinationPicker(navigationDestinationPicker);
}

} // namespace destination_picker
