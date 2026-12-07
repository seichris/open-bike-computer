#pragma once

#include <cstdint>

#include "../board/board_power_key.hpp"

// PWR_KEY_DEEP_SLEEP_WAKE is the hardware gate of this feature: a profile
// that does not define it to 1 keeps BOOT as the only deep-sleep wake input
// and compiles none of the wake paths. Until a board passes its physical
// acceptance (hardware/README.md, "PWR key wake from deep sleep") only its
// developer *_REMOTE_DEBUG profile sets the flag;
// tools/tests/test_firmware_profile_config.py keeps it out of every other
// profile.
#ifndef PWR_KEY_DEEP_SLEEP_WAKE
#define PWR_KEY_DEEP_SLEEP_WAKE 0
#endif

// Portable decisions of the PWR-key wake feature: no Arduino, no registers.
namespace pwr_key_wake::policy {

constexpr bool kBuildEnabled = PWR_KEY_DEEP_SLEEP_WAKE != 0;

// What this build does with the board's route.
constexpr board::PowerKeyWake effectiveSource(board::PowerKeyWake boardSource,
                                              bool buildEnabled) {
  return buildEnabled ? boardSource : board::PowerKeyWake::None;
}

// esp_sleep_wakeup_cause_t values; lib/power/pwr_key_wake.cpp checks them
// against the SDK.
constexpr uint32_t kWakeCauseExt0 = 2;
constexpr uint32_t kWakeCauseExt1 = 3;
constexpr uint32_t kWakeCauseUlp = 6;

// Whether this boot left deep sleep because of the PWR key.
constexpr bool wokenByPowerKey(board::PowerKeyWake source, uint32_t wakeCause) {
  switch (source) {
    case board::PowerKeyWake::LevelGpio:
      return wakeCause == kWakeCauseExt0;
    case board::PowerKeyWake::PmuEventPoll:
      return wakeCause == kWakeCauseUlp;
    case board::PowerKeyWake::None:
      break;
  }
  return false;
}

// A level wake may only be armed while the key net rests at its idle level.
// A key that is down at that moment, or a net that idles at the wake level on
// a board revision nobody validated, would wake the board the instant it
// sleeps, every time. Such a sleep keeps BOOT as its only wake input.
constexpr bool levelKeyIdle(bool levelHigh, bool activeHigh) {
  return levelHigh != activeHigh;
}

// The PMU cuts power after the key has been held this long (register 0x27,
// set at boot), so a press that woke the board cannot be held longer.
constexpr uint32_t kHardOffHoldMs = 4000;

// Keeps the press that woke the board from also acting as a key press.
//
// The PMU reports a short press when the key is released, which can be long
// after the firmware has booted and started reading key events. The gate
// drops every key event from a PWR-key wake until that press has been
// released, plus a short settling time for the release's own events, and
// then gets out of the way: the next press is an ordinary one. Without a
// PWR-key wake it never drops anything.
class WakePressGate {
 public:
  enum class State : uint8_t { Idle, AwaitingRelease, Settling };

  // After the release edge the PMU may still deliver the short-press event of
  // the same press in a later read.
  static constexpr uint32_t kSettleMs = 250;
  // A lost release edge must not hold the gate closed. No wake press can be
  // held longer than the PMU's hard-off time.
  static constexpr uint32_t kMaxHoldMs = kHardOffHoldMs + 2000;

  // Once per boot, when key-event reading starts. `eventsRead` is false when
  // the PMU could not be read; `pressEdge` and `releaseEdge` are the edges
  // latched since the events were cleared on the way into sleep.
  constexpr void begin(bool wokenByKey, bool eventsRead, bool pressEdge,
                       bool releaseEdge, uint32_t nowMs) {
    sinceMs_ = nowMs;
    if (!wokenByKey) {
      state_ = State::Idle;
    } else if (!eventsRead) {
      // Unknown: assume the key may still be down. kMaxHoldMs bounds it.
      state_ = State::AwaitingRelease;
    } else if (releaseEdge) {
      state_ = State::Settling;
    } else if (pressEdge) {
      state_ = State::AwaitingRelease;
    } else {
      // No press is latched, so none is in progress and none can report later.
      state_ = State::Idle;
    }
  }

  // For every batch of key events read afterwards, including empty ones.
  // True when the batch belongs to the wake press and must be dropped.
  constexpr bool swallow(bool releaseEdge, uint32_t nowMs) {
    const uint32_t elapsedMs = nowMs - sinceMs_;
    switch (state_) {
      case State::Idle:
        return false;
      case State::AwaitingRelease:
        if (elapsedMs >= kMaxHoldMs) {
          state_ = State::Idle;
          return false;
        }
        if (releaseEdge) {
          state_ = State::Settling;
          sinceMs_ = nowMs;
        }
        return true;
      case State::Settling:
        if (elapsedMs >= kSettleMs) {
          state_ = State::Idle;
          return false;
        }
        return true;
    }
    return false;
  }

  constexpr State state() const { return state_; }

 private:
  State state_ = State::Idle;
  uint32_t sinceMs_ = 0;
};

// Result of arming the wake before deep sleep, kept for the next boot's
// report. The values are part of the PWR_KEY_WAKE serial line.
enum class ArmResult : uint8_t {
  NotAttempted = 0,
  Armed = 1,
  PmuEventsUnavailable = 2,
  BusNotIdle = 3,
  ProgramRejected = 4,
  WakeSourceRejected = 5,
  CoprocessorStartFailed = 6,
  KeyActiveAtSleep = 7,
};

constexpr const char *armResultName(ArmResult result) {
  switch (result) {
    case ArmResult::NotAttempted:
      return "not_attempted";
    case ArmResult::Armed:
      return "armed";
    case ArmResult::PmuEventsUnavailable:
      return "pmu_events_unavailable";
    case ArmResult::BusNotIdle:
      return "bus_not_idle";
    case ArmResult::ProgramRejected:
      return "program_rejected";
    case ArmResult::WakeSourceRejected:
      return "wake_source_rejected";
    case ArmResult::CoprocessorStartFailed:
      return "coprocessor_start_failed";
    case ArmResult::KeyActiveAtSleep:
      return "key_active_at_sleep";
  }
  return "unknown";
}

}  // namespace pwr_key_wake::policy
