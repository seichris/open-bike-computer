/**
 * @file mainScr.hpp
 * @author Jordi Gauchía (jgauchia@jgauchia.com)
 * @brief  LVGL - Main Screen
 * @version 0.1.9
 * @date 2025-05
 */

#pragma once

#include "maps.hpp"
#include "mainScreenTypes.hpp"
#include "mapRenderPolicy.hpp"
#include "../../ble_navigation/screen_configuration_protocol.hpp"

#include "buttonBar.hpp"
#include "batteryStatusScr.hpp"
#include "globalGuiDef.h"
#include "navScr.hpp"
#include "rideTelemetryScr.hpp"
#include "satInfoScr.hpp"
#include "widgets.hpp"

extern lv_timer_t *mainTimer;    // Main Screen Timer
#define UPDATE_MAINSCR_PERIOD 30 // Main Screen update time

extern bool isScrolled;   // Flag to indicate when tileview was scrolled
extern bool isMainScreen; // Flag to indicate main screen is selected
extern bool isReady;      // Flag to indicate when tileview scroll was finished
extern bool canScrollMap; // Flag to indicate whet can scroll map
extern bool isScrollingMap; // Flag to indicate if map is scrolling
// static TFT_eSprite zoomSprite = TFT_eSprite(&tft); // Zoom sprite

extern uint8_t activeTile; // Active Tile in TileView control
extern int heading;        // Heading value (Compass or GPS)


/**
 * @brief Main Screen Tiles
 *
 */
extern lv_obj_t *compassTile;
extern lv_obj_t *navTile;
extern lv_obj_t *rideStatsTile;
extern lv_obj_t *batteryStatusTile;
extern lv_obj_t *worldRadioTile;
extern lv_obj_t *elevationTile;
extern lv_obj_t *mapTile;
extern lv_obj_t *satTrackTile;
extern lv_obj_t *tilesScreen;

/**
 * @brief Map Toolbar Buttons
 *
 */
extern lv_obj_t *btnFullScreen;
extern lv_obj_t *btnZoomIn;
extern lv_obj_t *btnZoomOut;
extern uint8_t toolBarOffset;
extern uint8_t toolBarSpace;

void updateCompassScr(lv_event_t *event);

void getActTile(lv_event_t *event);
void scrollTile(lv_event_t *event);

void updateMainScreen(lv_timer_t *t);
void gestureEvent(lv_event_t *event);

void updateMap(lv_event_t *event);
void requestMapRender(map_render_policy::Reason reason);
void updateSatTrack(lv_event_t *event);
void mapToolBarEvent(lv_event_t *event);
void scrollMapEvent(lv_event_t *event);
void fullScreenEvent(lv_event_t *event);
void zoomOutEvent(lv_event_t *event);
void zoomInEvent(lv_event_t *event);
void updateNavEvent(lv_event_t *event);
void showNextMainScreen();
void showPreviousMainScreen();
bool isMapScreenActive();
bool isMapGuidanceScreenActive();
void raiseMapLayer(lv_obj_t *layer);
uint32_t currentScreenInstanceID();
uint32_t currentMapRenderInstanceID();
uint8_t currentMapRenderInstanceType();
uint32_t currentMapRenderProfileSignature();
const screen_configuration_protocol::RideStatsLayout &currentRideStatsLayout();
bool shouldInterruptMapRenderForScreenCycle();
bool mapPinchOwnsInput();
bool mapPinchBlocksMapRender();
bool mapMultiTouchSuppressesPrimary();
extern volatile bool waveshareBootScreenCyclePending;

void createMainScr();
void toggleNavigationScreen();
void togglePreviousNavigationScreen();
void showConfiguredDefaultMainScreen();
void applyDeviceScreenSettings();
void applyDeviceScreenConfiguration();
// Runs on the UI task. Reports the screen visible afterwards.
screen_configuration_protocol::ScreenActivationResult activateMainScreen(
    const screen_configuration_protocol::ActivationRequest &request,
    uint32_t &activeInstanceID, uint8_t &activeType);
