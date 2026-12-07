#pragma once

#include <cstdint>

// How a short press of the PMIC PWR key can reach the sleeping SoC. PWR goes
// to AXP2101 PWRON on every board; what differs is whether the schematic also
// routes the key somewhere the ESP32-S3 can watch in deep sleep.
// hardware/README.md, "PWR key wake from deep sleep", holds the evidence.
namespace board {

enum class PowerKeyWake : uint8_t {
  // No qualified route. Only the EXT1 buttons wake the board.
  None,
  // The key's level reaches an RTC GPIO (SYS_OUT, the inverted PWRON net), so
  // the RTC controller wakes on that level without running any code.
  LevelGpio,
  // The key reaches only the PMU. The ULP reads the PMU's latched key event
  // over the shared I2C pins while the main cores stay asleep.
  PmuEventPoll,
};

}  // namespace board
