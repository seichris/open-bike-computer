#pragma once

#include <cstdint>
#include <type_traits>

// Pure, host-tested policy. A deadline NEVER grants permission. A failed boot
// remains closed to new transfers; continuing ordinary UI work cannot reset it.
namespace shutdown_barrier {
enum class Stage : uint8_t { Idle, Drain, Renderer, Diagnostics, Storage, Ready, Deferred, Bus };

constexpr uint8_t kBusReleaseAttempts = 3U;
constexpr uint32_t kBusReleaseRetryDelayMs = 20U;
constexpr uint8_t kMaxConsecutiveBusRecoveryRestarts = 2U;
constexpr uint32_t kBusRecoveryRestartDelayMs = 250U;
constexpr uint32_t kBusRecoveryMagic = 0x42555352U; // "BUSR"
constexpr uint16_t kBusRecoverySchema = 1U;

// Trivial POD retained across software restarts in RTC_NOINIT memory to bound
// bus-release recovery restarts and prevent tight reboot loops on permanent
// hardware I2C faults.
struct BusRecoveryState {
  uint32_t magic;
  uint16_t schema;
  uint8_t consecutiveRestarts;
  uint8_t reserved;
  uint32_t checksum;
};
static_assert(std::is_trivial<BusRecoveryState>::value &&
                  std::is_standard_layout<BusRecoveryState>::value,
              "RTC bus recovery state must be POD");

inline uint32_t busRecoveryChecksum(const BusRecoveryState &state) {
  return (state.magic ^ (static_cast<uint32_t>(state.schema) << 16) ^
          (static_cast<uint32_t>(state.consecutiveRestarts) * 0x9E3779B1U) ^
          (static_cast<uint32_t>(state.reserved) << 8)) +
         0x51A7C3D5U;
}

inline bool busRecoveryValid(const BusRecoveryState &state) {
  return state.magic == kBusRecoveryMagic &&
         state.schema == kBusRecoverySchema &&
         state.reserved == 0 &&
         state.checksum == busRecoveryChecksum(state);
}

inline void resetBusRecoveryState(BusRecoveryState &state) {
  state.magic = kBusRecoveryMagic;
  state.schema = kBusRecoverySchema;
  state.consecutiveRestarts = 0;
  state.reserved = 0;
  state.checksum = busRecoveryChecksum(state);
}

inline bool allowBusRecoveryRestart(BusRecoveryState &state, bool warmRestart) {
  if (!warmRestart || !busRecoveryValid(state)) {
    resetBusRecoveryState(state);
  }
  if (state.consecutiveRestarts >= kMaxConsecutiveBusRecoveryRestarts) {
    return false;
  }
  ++state.consecutiveRestarts;
  state.checksum = busRecoveryChecksum(state);
  return true;
}

class Barrier {
public:
  void request(uint32_t now) {
    if (stage_ != Stage::Idle) return;
    stage_ = Stage::Drain;
    started_ = progress_ = now;
  }
  Stage stage() const { return stage_; }
  bool requested() const { return stage_ != Stage::Idle; }
  bool permit() const { return stage_ == Stage::Ready; }
  void failBusRelease() {
    // Only a failure after all prior shutdown barriers reached Ready may
    // authorize a controlled recovery restart.
    busRecoveryReady_ = (stage_ == Stage::Ready);
    failed_ = Stage::Bus;
    stage_ = Stage::Deferred;
  }
  // Single-shot consumption: never spin-restarts within a single boot and
  // never restarts unless every prior barrier stage already drained.
  bool takeBusReleaseRecoveryRestart() {
    if (!busRecoveryReady_ || busRecoveryTaken_ ||
        stage_ != Stage::Deferred || failed_ != Stage::Bus) {
      return false;
    }
    busRecoveryTaken_ = true;
    return true;
  }
  Stage failedStage() const { return failed_; }
  // Narrow startup-abort-only recovery: once a deferred drain quiesces, enter
  // Renderer under a fresh bounded barrier; later stages must still ACK.
  bool resumeDeferredDrain(uint32_t now) {
    if (stage_ != Stage::Deferred || failed_ != Stage::Drain) return false;
    stage_ = Stage::Renderer;
    failed_ = Stage::Idle;
    acceptedSeen_ = false;
    started_ = progress_ = now;
    return true;
  }
  void noteProgress(uint32_t now) {
    if (stage_ == Stage::Drain) progress_ = now;
  }
  void poll(uint32_t now, bool drained, bool rendererStopped,
            bool diagnosticsSealed, bool storageStopped, bool acceptedWork) {
    if (stage_ == Stage::Idle || stage_ == Stage::Ready || stage_ == Stage::Deferred)
      return;
    if (stage_ == Stage::Drain && acceptedWork) acceptedSeen_ = true;
    // Releasing a grant must not retroactively shrink the drain deadline from
    // 30 s to 5 s on the same poll that observes its terminal ACK.
    const uint32_t budget = stage_ == Stage::Drain && acceptedSeen_ ? 30000U : 5000U;
    if (static_cast<uint32_t>(now - started_) >= 600000U ||
        static_cast<uint32_t>(now - progress_) >= budget) {
      failed_ = stage_;
      stage_ = Stage::Deferred;
      return;
    }
    const Stage previous = stage_;
    if (stage_ == Stage::Drain && drained) stage_ = Stage::Renderer;
    else if (stage_ == Stage::Renderer && rendererStopped) stage_ = Stage::Diagnostics;
    else if (stage_ == Stage::Diagnostics && diagnosticsSealed) stage_ = Stage::Storage;
    else if (stage_ == Stage::Storage && storageStopped) stage_ = Stage::Ready;
    if (stage_ != previous) progress_ = now;
  }
private:
  Stage stage_ = Stage::Idle;
  Stage failed_ = Stage::Idle;
  bool acceptedSeen_ = false;
  bool busRecoveryReady_ = false;
  bool busRecoveryTaken_ = false;
  uint32_t started_ = 0;
  uint32_t progress_ = 0;
};
} // namespace shutdown_barrier
