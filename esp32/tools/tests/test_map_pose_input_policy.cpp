#include "../../lib/maps/src/mapPoseInputPolicy.hpp"

#include "../../lib/maps/src/mapPresentation.hpp"
#include <cassert>
#include <cstdint>

int main() {
  using map_pose_input_policy::Action;
  using map_pose_input_policy::Tracker;

  Tracker tracker;
  {
    Tracker sourceTracker;
    GpsSampleTiming source{true, true, 1000, RidePositionSource::HardwareNmea, 360};
    const auto signature = [&](uint32_t count) {
      return map_pose_input_policy::mixSource(77, source, 1000 + count * 500, count);
    };
    map_presentation::Presenter presenter;
    map_presentation::Fix fix{};
    fix.timestampMs = 1000;
    fix.headingValid = true;
    fix.headingDegrees = 90;
    fix.speedMetersPerSecond = 10;
    fix.worldUnitsPerMeter = 1;
    fix.sourceTimeKnown = true;
    assert(sourceTracker.classify(signature(0), signature(0) ^ 90, false) == Action::ObservePhysicalFix);
    presenter.observe(fix, 1000);
    assert(sourceTracker.classify(signature(1), signature(1), true) == Action::UpdateHeadingOnly);
    presenter.updateHeading(0, true, 1500);
    const auto pose = presenter.present(1900);
    assert(std::abs(pose.position.x - 9) < 0.01 && std::abs(pose.position.y) < 0.01);
    assert(sourceTracker.classify(signature(2), signature(2), true) == Action::None);
    source.capturedAtMs++;
    assert(sourceTracker.classify(signature(2), signature(2), true) == Action::ObservePhysicalFix);
    source.source = RidePositionSource::AuthenticatedBle;
    assert(sourceTracker.classify(signature(2), signature(2), true) == Action::ObservePhysicalFix);
    assert(sourceTracker.classify(signature(3), signature(3), true) == Action::ObservePhysicalFix);
  }

  // The first input always establishes a physical presentation anchor.
  assert(tracker.classify(100U, 1000U, false) ==
         Action::ObservePhysicalFix);
  assert(tracker.classify(100U, 1000U, true) == Action::None);

  // A route-only heading refinement changes the complete signature but not
  // accepted GPS packet identity, so it can rotate presentation only.
  assert(tracker.classify(100U, 1001U, true) == Action::UpdateHeadingOnly);
  assert(tracker.classify(100U, 1001U, true) == Action::None);

  // An identical coordinate carried by a newly accepted GPS packet changes
  // the position signature and must refresh transport age/convergence.
  assert(tracker.classify(101U, 1002U, true) ==
         Action::ObservePhysicalFix);

  // A heading epoch reset re-resolves display direction but cannot manufacture
  // a physical observation from the retained fix.
  tracker.invalidateHeading();
  assert(tracker.classify(101U, 1002U, true) == Action::UpdateHeadingOnly);

  // If the presenter was independently reset, the retained signature history
  // cannot suppress rebuilding its physical anchor.
  assert(tracker.classify(101U, 1002U, false) ==
         Action::ObservePhysicalFix);

  // Zero is a valid hash value; explicit state, not a sentinel, owns history.
  Tracker zeroTracker;
  assert(zeroTracker.classify(0U, 0U, false) ==
         Action::ObservePhysicalFix);
  assert(zeroTracker.classify(0U, 0U, true) == Action::None);

  return 0;
}
