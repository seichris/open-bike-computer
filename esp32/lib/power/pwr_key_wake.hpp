#pragma once

#include <cstdint>
#include <cstdio>

#include "pwr_key_wake_policy.hpp"

// Waking from deep sleep with a short press of the PMIC PWR key.
//
// BOOT stays an EXT1 wake input that this code never replaces: every failure
// below leaves the board waking on BOOT exactly as before. Holding PWR for the
// PMU's hard-off time still cuts power in hardware; nothing here changes a
// PMIC rail or the hard-off setting.
//
// A build without PWR_KEY_DEEP_SLEEP_WAKE=1 gets the empty functions at the
// end of this file and compiles none of pwr_key_wake.cpp.
namespace pwr_key_wake {

#if PWR_KEY_DEEP_SLEEP_WAKE

struct BootSnapshot {
  uint32_t wakeCause = 0;
  policy::ArmResult armed = policy::ArmResult::NotAttempted;
  bool coprocessorTimerWasEnabled = false;
  bool pollStateRead = false;
  uint16_t strikes = 0;
  uint16_t lastReason = 0;
  uint16_t lastStatus = 0;
  uint16_t busFaults = 0;
  const char *lastBusFault = "unknown";
  // The transmit register of the coprocessor when a byte was last left
  // unacknowledged; 0 when none was. See pmu_key_poll::completeShift().
  uint16_t nackShift = 0;

  bool formatPollAudit(char *out, std::size_t size) const {
    if (!out || !size) return false;
    const int n = std::snprintf(
        out, size,
        "source=pmu_event_poll;armed=%s;wake_cause=%lu;coprocessor_timer=%u;"
        "poll_state_read=%u;strikes=%u;last_reason=%u;last_status=0x%04X;bus_faults=%u;"
        "last_bus_fault=%s;nack_shift=0x%04X",
        policy::armResultName(armed), static_cast<unsigned long>(wakeCause),
        coprocessorTimerWasEnabled ? 1U : 0U, pollStateRead ? 1U : 0U,
        static_cast<unsigned>(strikes), static_cast<unsigned>(lastReason),
        static_cast<unsigned>(lastStatus), static_cast<unsigned>(busFaults),
        lastBusFault, static_cast<unsigned>(nackShift));
    return n >= 0 && static_cast<std::size_t>(n) < size;
  }
};

// Available for a PMU poll profile only. No live hardware access.
bool formatPollAudit(char *out, std::size_t size);

// First thing in setup(), on every boot. A PWR-key wake path leaves pins
// routed to the RTC domain (and on the 1.75 a coprocessor timer running), so
// this stops the coprocessor, waits out a poll in progress and returns BOOT,
// the key pin and the I2C pins to the digital domain before anything
// configures them. Touches no I2C device.
void reclaimPinsAtBoot();

// Stage::WakeConfiguration: one PWR_KEY_WAKE line for bench evidence.
void reportBoot();

// Whether this boot left deep sleep because of the PWR key.
bool bootWokenByPowerKey();

// Power::powerOffPeripherals(), while the I2C bus still works: has the PMU
// forget old key events and latch new ones.
void prepareBeforeBusRelease();

// Power::powerDeepSleep(), after the I2C bus was released and the EXT1 BOOT
// wake was configured: adds the board's PWR-key wake path. Returns the mask of
// GPIOs added as wake inputs (the 2.06 key pin, none on the 1.75), for the
// sleep audit.
uint64_t armAfterBusRelease();

// For the "press ... to wake" serial hint.
constexpr bool kBuildEnabled = true;

#else

inline void reclaimPinsAtBoot() {}
inline void reportBoot() {}
inline bool bootWokenByPowerKey() { return false; }
inline void prepareBeforeBusRelease() {}
inline uint64_t armAfterBusRelease() { return 0; }
constexpr bool kBuildEnabled = false;

#endif

}  // namespace pwr_key_wake
