/**
 * @file axp2101.hpp
 * @brief AXP2101 PMU helpers for the Waveshare ESP32-S3 Touch AMOLED 1.75.
 */

#pragma once


#include <Arduino.h>

namespace waveshare_board::axp2101 {

struct PowerStatus {
  uint8_t status1 = 0;
  uint8_t status2 = 0;
  bool vbusGood = false;
  bool batteryPresent = false;
  uint8_t batteryCurrentDirection = 0;
  bool systemOn = false;
  bool vindpmActive = false;
  uint8_t chargingStatus = 0;
};

struct PowerButtonEvents {
  bool shortPress = false;
  bool negativeEdge = false;
  bool positiveEdge = false;
};

enum class PowerButtonOffLevel : uint8_t {
  FourSeconds = 0,
  SixSeconds = 1,
  EightSeconds = 2,
  TenSeconds = 3,
};

bool begin();
bool isAvailable();
bool readRegister(uint8_t reg, uint8_t &value);
bool readPowerStatus(PowerStatus &status);
bool readBatteryStatus(uint8_t &percentage, bool &charging);
bool readBatteryPercentage(uint8_t &percentage);
bool setPowerButtonOffLevel(PowerButtonOffLevel level);
// Enables or disables the PWR-key events and acknowledges the latched ones.
bool setPowerButtonEventMonitoring(bool enabled);
// Enables the PWR-key events and keeps what is latched, for the boot after a
// PWR-key wake: the caller then reads the press that woke the board. False on
// a board without a PWR-key wake route.
bool enablePowerButtonEventsKeepingLatched();
// On the way into deep sleep: enables the PWR-key events, acknowledges the
// latched ones and verifies the enable bits, so a later press stays latched
// for the wake path. Writes only the two allowlisted PWR-key registers. False
// on a board without a PWR-key wake route.
bool armPowerButtonWakeEvents();
bool readAndClearPowerButtonEvents(PowerButtonEvents &events);
// Probe and report the PMIC state. The 1.75-inch target leaves every output
// rail unchanged. The 2.06-inch target may set its established display-enable
// bit. The e-paper target programs and enables only its schematic-defined
// ALDO3 3.3 V panel supply. Each exception preserves every unrelated bit.
bool initializePowerState();

} // namespace waveshare_board::axp2101

