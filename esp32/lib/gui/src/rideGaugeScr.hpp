#pragma once

#include "rideTelemetryPresenter.hpp"
#include <lvgl.h>

namespace ride_gauge {
void showSpeed(lv_obj_t *page, const ride_telemetry_presenter::ViewModel &ride,
               bool animate);
void showPowerCadence(lv_obj_t *page,
                      const ride_telemetry_presenter::ViewModel &ride,
                      bool animate);
} // namespace ride_gauge
