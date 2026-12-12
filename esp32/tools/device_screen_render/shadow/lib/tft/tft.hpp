// Host stand-in for lib/tft/tft.hpp (render harness): the run-time panel size
// without the panel driver. render_core.cpp defines TFT_WIDTH/TFT_HEIGHT.
#pragma once

#include <Arduino.h>
#include <cstdint>

extern uint16_t TFT_WIDTH;
extern uint16_t TFT_HEIGHT;
extern bool waitScreenRefresh;

void tftOn(uint8_t brightness);
void tftOff();
void initTFT();
