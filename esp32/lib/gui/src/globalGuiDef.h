/**
 * @file globalGuiDef.h
 * @brief  Global GUI Variables
 * @version 0.2.2
 * @date 2025-05
 */

#pragma once

#include <lvgl.h>
#include "../../tft/tft.hpp"
#include "../../storage/storage.hpp"

/**
 * @Brief LVGL Display Driver
 * 
 */
extern lv_display_t *display;

/**
 * @brief Screens definitions
 *
 */
extern lv_obj_t *mainScreen;           // Main Screen
extern lv_obj_t *notifyBarIcons;       // Notify Bar Icons
extern lv_obj_t *notifyBarHour;        // Notify Bar Hour



extern Storage storage;

static const lv_font_t *fontDefault = &lv_font_montserrat_12;
static const lv_font_t *fontSmall = &lv_font_montserrat_8;
static const lv_font_t *fontLarge = &lv_font_montserrat_12;
static const lv_font_t *fontOptions = &lv_font_montserrat_12;
static const float scale = 0.75f;

static const int iconScale = LV_SCALE_NONE * scale;

