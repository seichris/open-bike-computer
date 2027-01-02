#pragma once

#include "../gps/gps_sample_timing.hpp"
#include <cstdint>

namespace disconnected_shutdown_policy {

constexpr uint32_t registrationGraceSeconds = 10 * 60;
// After the last confirmed movement a GNSS board stays awake for at least
// this long (or the configured timeout, if longer) before it may sleep, so a
// phone-off ride survives a stop at a light or a café but a parked board
// still powers down (docs/firmware-power-management.md).
constexpr uint32_t motionHoldSeconds = 5 * 60;

enum class Action : uint8_t {
  None,
  CountdownStarted,
  ShutdownDue,
  ShutdownRetry,
};

struct UpdateResult {
  Action action = Action::None;
  uint32_t timeoutSeconds = 0;
  bool waitingForRegistration = false;
  // The countdown has run out, but recent standalone movement holds the
  // board awake.
  bool heldByMotion = false;
};

// Standalone movement confirmed by the board's own receiver
// (gnss_motion_policy.hpp). Boards without one pass the default, which never
// holds, so their behaviour is unchanged.
struct MotionHold {
  bool moving = false;
  // Movement was confirmed at least once, so lastMovementMs is meaningful.
  bool moved = false;
  uint32_t lastMovementMs = 0;
};

inline bool motionHolds(const MotionHold &motion, uint32_t nowMs,
                        uint32_t timeoutSeconds) {
  if (motion.moving)
    return true;
  if (!motion.moved)
    return false;
  const uint32_t holdSeconds =
      timeoutSeconds > motionHoldSeconds ? timeoutSeconds : motionHoldSeconds;
  // A movement time up to a second after nowMs (same loop pass) is zero
  // elapsed rather than a wrapped age; anything older is plain elapsed time,
  // so a movement weeks ago never holds the board awake.
  const uint32_t raw = nowMs - motion.lastMovementMs;
  const uint32_t elapsed = raw > UINT32_MAX - 1'000U ? 0U : raw;
  return static_cast<uint64_t>(elapsed) <
         static_cast<uint64_t>(holdSeconds) * 1000ULL;
}

inline uint32_t effectiveTimeoutSeconds(uint32_t configuredTimeoutSeconds,
                                        bool ownershipClaimed) {
  if (configuredTimeoutSeconds == 0 || ownershipClaimed ||
      configuredTimeoutSeconds >= registrationGraceSeconds) {
    return configuredTimeoutSeconds;
  }
  return registrationGraceSeconds;
}

// Up to kMaxSlots accepted connections (1 on single-link profiles, 2 on
// two-link builds). Serialize admission, teardown, and the irreversible
// shutdown commit together. Never hold the lock across ownership or BLE IO.
struct Link {
  static constexpr uint8_t kMaxSlots = 2;

  uint32_t generation = 0;
  uint32_t disconnectedMs = 0;
  uint8_t accepting = 0;
  uint8_t connected = 0;
  uint8_t disconnecting = 0;
  bool committed = false;

  bool reserve(uint8_t maxSlots = 1) {
    const uint8_t limit = maxSlots > kMaxSlots ? kMaxSlots : maxSlots;
    if (committed || limit == 0 ||
        static_cast<uint16_t>(connected) + accepting >= limit) {
      return false;
    }
    ++accepting;
    return true;
  }

  void finishAdmission(bool accepted) {
    if (accepting > 0) --accepting;
    if (accepted) {
      if (connected < kMaxSlots) ++connected;
      ++generation;
    }
  }

  bool beginDisconnect() {
    if (disconnecting >= connected) return false;
    ++disconnecting;
    return true;
  }

  void finishDisconnect(uint32_t nowMs) {
    if (disconnecting > 0) --disconnecting;
    if (connected > 0) --connected;
    disconnectedMs = nowMs;
    ++generation;
  }

  void disconnected(uint32_t nowMs) {
    if (connected > 0) --connected;
    disconnectedMs = nowMs;
    ++generation;
  }

  bool quiescent() const {
    return accepting == 0 && disconnecting == 0;
  }

  // Idle shutdown may commit even while a parked device is connected,
  // provided no admission or teardown is in flight and no link transition
  // raced the sampled generation.
  bool commit(uint32_t expected) {
    if (committed || !quiescent() || generation != expected) return false;
    committed = true;
    return true;
  }

  // Explicit/manual shutdown closes future admission immediately; the barrier
  // still waits for quiescent() before radio/diagnostics teardown.
  void closeAdmission() {
    committed = true;
  }
};

struct Observation {
  uint32_t completedWrites = 0;
  uint32_t linkGeneration = 0;
};

// Protocol traffic alone (including repeated settings, status, lease renewals
// and stationary positions) is deliberately absent from the activity inputs.
struct Settings {
  uint32_t screenChanges = 0;
  uint16_t dimSeconds = 0;
  uint16_t offSeconds = 0;
  uint16_t friendMarkerScale = 0;
  uint8_t brightness = 0;
  bool autoDisplayOff = false;
  bool tapToSwitch = false;
  bool navigationBatterySaving = false;
  uint8_t mapTheme = 0;

  bool differsFrom(const Settings &other) const {
    return screenChanges != other.screenChanges ||
           dimSeconds != other.dimSeconds || offSeconds != other.offSeconds ||
           friendMarkerScale != other.friendMarkerScale ||
           brightness != other.brightness ||
           autoDisplayOff != other.autoDisplayOff ||
           tapToSwitch != other.tapToSwitch ||
           navigationBatterySaving != other.navigationBatterySaving ||
           mapTheme != other.mapTheme;
  }
};

// In-flight maintenance, transfer, restart, and durable map-storage work that
// must complete before idle sleep may commit. Routine status polls (DSTS/MSTS)
// and background library refreshes/suggestions are deliberately excluded.
struct TransferWork {
  bool sessionEnabled = false;
  bool commitInProgress = false;
  bool firmwareMaintenancePending = false;
  bool diagnosticsStartInProgress = false;
  bool ownershipRestartPending = false;
  bool mapStorageWorkActive = false;
  bool mapRendererActivationPending = false;

  bool active() const {
    return sessionEnabled || commitInProgress || firmwareMaintenancePending ||
           diagnosticsStartInProgress || ownershipRestartPending ||
           mapStorageWorkActive || mapRendererActivationPending;
  }
};

struct Activity {
  bool riderInput = false;
  bool pairing = false;
  bool transfer = false;
  bool authenticated = false;
  bool liveRideLease = false;
  bool navigating = false;
  bool workout = false;
  GpsSampleTiming position{};

  bool inUse(uint32_t nowMs) const {
    if (riderInput || pairing || transfer)
      return true;
    if (!authenticated)
      return false;
    // Ignore GPS drift below the standalone receiver's stop threshold.
    return (liveRideLease && (navigating || workout)) ||
           (position.source == RidePositionSource::AuthenticatedBle &&
            position.speedAvailable && position.fresh(nowMs) &&
            position.speedTenthsKmh >= 40);
  }
};

class Tracker {
public:
  // A hold or a rider action grants a full new idle period. A connection
  // transition alone never starts or restarts the timer.
  UpdateResult update(uint32_t nowMs, bool inUse,
                      uint32_t configuredTimeoutSeconds,
                      bool ownershipClaimed,
                      const MotionHold &motion = {}) {
    const uint32_t timeoutSeconds = effectiveTimeoutSeconds(
        configuredTimeoutSeconds, ownershipClaimed);
    const bool waitingForRegistration = !ownershipClaimed;

    if (inUse || timeoutSeconds == 0) {
      reset();
      return {Action::None, timeoutSeconds, waitingForRegistration};
    }

    if (!counting_ || timeoutSeconds != activeTimeoutSeconds_ ||
        ownershipClaimed != activeOwnershipClaimed_) {
      counting_ = true;
      countdownStartedMs_ = nowMs;
      activeTimeoutSeconds_ = timeoutSeconds;
      activeOwnershipClaimed_ = ownershipClaimed;
      shutdownAnnounced_ = false;
      return {Action::CountdownStarted, timeoutSeconds,
              waitingForRegistration};
    }

    const uint32_t elapsedMs = nowMs - countdownStartedMs_;
    const uint64_t deadlineMs =
        static_cast<uint64_t>(timeoutSeconds) * 1000ULL;
    if (static_cast<uint64_t>(elapsedMs) < deadlineMs) {
      return {Action::None, timeoutSeconds, waitingForRegistration};
    }

    if (!shutdownAnnounced_ && motionHolds(motion, nowMs, timeoutSeconds)) {
      UpdateResult held{Action::None, timeoutSeconds, waitingForRegistration};
      held.heldByMotion = true;
      return held;
    }

    if (!shutdownAnnounced_) {
      shutdownAnnounced_ = true;
      return {Action::ShutdownDue, timeoutSeconds, waitingForRegistration};
    }
    return {Action::ShutdownRetry, timeoutSeconds, waitingForRegistration};
  }

private:
  void reset() {
    counting_ = false;
    countdownStartedMs_ = 0;
    activeTimeoutSeconds_ = 0;
    activeOwnershipClaimed_ = false;
    shutdownAnnounced_ = false;
  }

  bool counting_ = false;
  uint32_t countdownStartedMs_ = 0;
  uint32_t activeTimeoutSeconds_ = 0;
  bool activeOwnershipClaimed_ = false;
  bool shutdownAnnounced_ = false;
};

} // namespace disconnected_shutdown_policy
