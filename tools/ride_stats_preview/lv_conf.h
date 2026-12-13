#pragma once
#define LV_CONF_H
// Native preview generation only. Production continues to use esp32/lib/lvgl.
#define LV_COLOR_DEPTH 32
#define LV_USE_OS LV_OS_NONE
#define LV_USE_STDLIB_MALLOC LV_STDLIB_CLIB
#define LV_USE_STDLIB_STRING LV_STDLIB_CLIB
#define LV_USE_STDLIB_SPRINTF LV_STDLIB_CLIB
#define LV_USE_LOG 0
#define LV_USE_SNAPSHOT 1
// Use the exact compressed subsets and line metrics shipped on the boards.
#define LV_USE_FONT_COMPRESSED 1
#define LV_FONT_MONTSERRAT_14 0
#define LV_FONT_CUSTOM_DECLARE \
  LV_FONT_DECLARE(lv_font_montserrat_8) \
  LV_FONT_DECLARE(lv_font_montserrat_10) \
  LV_FONT_DECLARE(lv_font_montserrat_12) \
  LV_FONT_DECLARE(lv_font_montserrat_14) \
  LV_FONT_DECLARE(lv_font_montserrat_16) \
  LV_FONT_DECLARE(lv_font_montserrat_18) \
  LV_FONT_DECLARE(lv_font_montserrat_24) \
  LV_FONT_DECLARE(lv_font_montserrat_32) \
  LV_FONT_DECLARE(lv_font_montserrat_38) \
  LV_FONT_DECLARE(lv_font_montserrat_48)
