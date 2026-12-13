#pragma once

#include "../../gps/gps_sample_timing.hpp"
#include <cstdint>

namespace map_pose_input_policy {

enum class Action : uint8_t {
  None = 0,
  ObservePhysicalFix,
  UpdateHeadingOnly,
};

// Unselected transport traffic never creates a new physical observation.
inline uint64_t mixSource(uint64_t signature, const GpsSampleTiming &sample,
                          uint32_t bleArrivalMs, uint32_t bleCount) {
  auto mix = [&](uint64_t value) {
    signature = (signature ^ value) * 1099511628211ULL;
  };
  mix(static_cast<uint8_t>(sample.source));
  mix(sample.capturedAtMs);
  mix(sample.ageKnown);
  mix(sample.speedAvailable);
  if (sample.source == RidePositionSource::AuthenticatedBle) {
    mix(bleArrivalMs);
    mix(bleCount);
  }
  return signature;
}

/** Classify the latest resolved pose input without conflating route heading
 * changes with physical GPS observations.
 *
 * The position signature includes the selected source identity. The complete
 * signature additionally includes the resolved display heading. Keeping both
 * histories here makes the production dispatch rule directly host-testable:
 * a fresh packet must re-observe position even when its coordinates repeat,
 * while a route-only heading change must not restart positional prediction.
 */
class Tracker {
public:
  Action classify(uint64_t positionSignature, uint64_t completeSignature,
                  bool presenterHasFix) {
    if (presenterHasFix && hasCompleteSignature_ &&
        completeSignature == lastCompleteSignature_) {
      return Action::None;
    }

    const bool physicalFixChanged =
        !presenterHasFix || !hasPositionSignature_ ||
        positionSignature != lastPositionSignature_;
    lastPositionSignature_ = positionSignature;
    lastCompleteSignature_ = completeSignature;
    hasPositionSignature_ = true;
    hasCompleteSignature_ = true;
    return physicalFixChanged ? Action::ObservePhysicalFix
                              : Action::UpdateHeadingOnly;
  }

  /** Force the current heading through the next classification without
   * treating the unchanged physical fix as newly arrived. */
  void invalidateHeading() { hasCompleteSignature_ = false; }

private:
  bool hasPositionSignature_ = false;
  bool hasCompleteSignature_ = false;
  uint64_t lastPositionSignature_ = 0;
  uint64_t lastCompleteSignature_ = 0;
};

} // namespace map_pose_input_policy
