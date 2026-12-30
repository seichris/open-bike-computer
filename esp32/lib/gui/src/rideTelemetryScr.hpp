/**
 * @file rideTelemetryScr.hpp
 * @brief Watch workout and legacy GPS Ride Stats screen.
 */

#pragma once

#include "globalGuiDef.h"
#include "rideTelemetryPresenter.hpp"

ride_telemetry_presenter::ViewModel currentRideViewModel();
void rideTelemetryScr(_lv_obj_t *screen);
void updateRideTelemetryEvent(lv_event_t *event);
bool rideStartWorkoutNeedsUpdate(uint32_t nowMs);
