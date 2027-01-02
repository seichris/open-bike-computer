#include "../../lib/maps/src/mapCamera.hpp"
#include "../../lib/maps/src/mapCameraTurn.hpp"
#include "../../lib/ble_navigation/map_profile_protocol.hpp"
#include "../../lib/ble_navigation/device_capabilities_protocol.hpp"
#include <cassert>
#include <cmath>
#include <initializer_list>
#include <utility>
#include <vector>

namespace {

using map_camera::CameraTurn;
using map_camera::TurnPublication;
using map_transform::WorldPoint;

WorldPoint offset(WorldPoint from, double meters, double heading) {
  const double radians = heading * map_presentation::kPi / 180.0;
  return {from.x + meters * std::sin(radians), from.y + meters * std::cos(radians)};
}

bool near(WorldPoint a, WorldPoint b, double tolerance = 1e-6) {
  return std::hypot(a.x - b.x, a.y - b.y) < tolerance;
}

template <size_t N>
bool keeps(const CameraTurn &turn, const WorldPoint (&window)[N]) {
  return map_camera::routeWindowKeepsTurnExit(
      turn, N, [&](size_t i) { return window[i]; }, 1.0);
}

TurnPublication publication(const CameraTurn &turn, WorldPoint rider,
                            double course, bool sameRoute, double speed = 7) {
  return map_camera::turnPublication(
      turn, {rider.x - turn.corner.x, rider.y - turn.corner.y}, true, course,
      speed, 200, sameRoute, 700, 1700);
}

// Geometry of OrchardEdgeRoutes in the iOS renderer benchmark, in metres
// around a rider 15 m before the junction on the 222 degree approach.
constexpr double kApproach = 222.0;
const WorldPoint kRider{0, 0};
const WorldPoint kStart = offset(kRider, 25, kApproach - 180);
const WorldPoint kJunction = offset(kRider, 15, kApproach);

void testSharpContinuation() {
  const auto chamfer = offset(kJunction, 2.8, kApproach);
  const auto exitVertex = offset(chamfer, 5.7, kApproach + 110);
  const auto sharpEnd = offset(exitVertex, 300, kApproach + 123);
  const WorldPoint sharp[] = {kStart, kJunction, chamfer, exitVertex, sharpEnd};
  const auto turn = map_camera::upcomingCameraTurn(
      5, [&](size_t i) { return sharp[i]; }, kApproach, 25);
  // The 2.8 m leg continues the approach, so the corner lies behind it. The
  // exit faces the 345 degree street, not the 5.7 m rounding before it.
  assert(turn && near(turn->corner, chamfer));
  assert(std::fabs(turn->exitDegrees - 345.0) < 1e-6);
  assert(std::fabs(turn->distanceToCorner - 17.8) < 1e-6);
  // The 13 degree bend stays in the bounded exit, clipped at 30 m.
  assert(turn->exitPathCount == 2 && near(turn->exitPath[0], exitVertex));
  assert(near(turn->exitPath[1], offset(exitVertex, 24.3, kApproach + 123)));

  // Refreshed windows that keep the route: before the turn, on the first
  // exit leg, at the dropped exit vertex, and clipped after the bend.
  const auto onFirstLeg = offset(chamfer, 2, kApproach + 110);
  const auto afterBend = offset(exitVertex, 3, kApproach + 123);
  const WorldPoint beforeTurn[] = {offset(kRider, 5, kApproach), kJunction, chamfer,
                                   exitVertex, sharpEnd};
  const WorldPoint firstLeg[] = {onFirstLeg, exitVertex, sharpEnd};
  const WorldPoint atVertex[] = {exitVertex, sharpEnd};
  const WorldPoint clippedAfterBend[] = {afterBend, sharpEnd};
  assert(keeps(*turn, beforeTurn));
  assert(keeps(*turn, firstLeg));
  assert(keeps(*turn, atVertex));
  assert(keeps(*turn, clippedAfterBend));

  // Wrong direction along the exit, or a window that has moved beyond the
  // bounded exit, does not keep the turn.
  const WorldPoint reversed[] = {afterBend, exitVertex, chamfer, kJunction};
  const WorldPoint beyond[] = {offset(exitVertex, 40, kApproach + 123), sharpEnd};
  assert(!keeps(*turn, reversed));
  assert(!keeps(*turn, beyond));

  using Decision = TurnPublication;
  const bool refreshed = keeps(*turn, clippedAfterBend);
  assert(publication(*turn, afterBend, kApproach + 123, refreshed) == Decision::Publish);
  assert(publication(*turn, onFirstLeg, kApproach + 110, keeps(*turn, firstLeg)) ==
         Decision::Publish);
  // Still on the approach: a measured course that already reads the exit
  // must wait, even though a turn sharper than 90 degrees makes the approach
  // project forward onto the exit.
  assert(publication(*turn, offset(kJunction, 3, kApproach - 180), kApproach + 110,
                     true) == Decision::Wait);
  // Within 3 m of the corner the position cannot tell the two apart. There a
  // riding rider's course decides, but not a slow rider's or another street's.
  assert(publication(*turn, kJunction, kApproach + 110, true) == Decision::Publish);
  assert(publication(*turn, kJunction, kApproach + 110, true, 2.9) == Decision::Wait);
  assert(publication(*turn, kJunction, kApproach + 105, true) == Decision::Wait);
  // On the exit but riding against it, or with the approach course.
  assert(publication(*turn, afterBend, kApproach + 123 - 180, refreshed) == Decision::Wait);
  assert(publication(*turn, onFirstLeg, kApproach, refreshed) == Decision::Wait);
  assert(publication(*turn, afterBend, kApproach + 123, refreshed, 0) == Decision::Stopped);
  assert(publication(*turn, offset(chamfer, 11, kApproach), kApproach, true) ==
         Decision::MissedTurn);

  // A 2.8 m along-approach leg before a right-angle exit (CAMTURN-02).
  const WorldPoint chamferRoute[] = {{0, -10}, {0, 10}, {0, 12.8}, {16, 12.8}};
  const auto square = map_camera::upcomingCameraTurn(
      4, [&](size_t i) { return chamferRoute[i]; }, 0, 20);
  assert(square && near(square->corner, {0, 12.8}) &&
         std::fabs(square->exitDegrees - 90.0) < 1e-6);
  const WorldPoint squareRefresh[] = {{2, 12.8}, {16, 12.8}};
  assert(keeps(*square, squareRefresh));
}

void testOrchardReroute() {
  const auto originalExit = offset(kJunction, 60, kApproach + 76);
  const auto originalEnd = offset(originalExit, 200, kApproach + 76);
  const WorldPoint original[] = {kStart, kJunction, originalExit, originalEnd};
  const auto turn = map_camera::upcomingCameraTurn(
      4, [&](size_t i) { return original[i]; }, kApproach, 25);
  assert(turn && near(turn->corner, kJunction) &&
         std::fabs(turn->exitDegrees - 298.0) < 1e-6);
  assert(turn->exitPathCount == 1 &&
         near(turn->exitPath[0], offset(kJunction, 30, kApproach + 76)));

  // The covered Orchard refreshes still keep the original right turn.
  const auto onExit = offset(kJunction, 3, kApproach + 76);
  const WorldPoint beforeTurn[] = {offset(kRider, 5, kApproach), kJunction,
                                   originalExit, originalEnd};
  const WorldPoint afterTurn[] = {onExit, originalExit, originalEnd};
  assert(keeps(*turn, beforeTurn));
  assert(keeps(*turn, afterTurn));
  assert(publication(*turn, onExit, kApproach + 76, true) == TurnPublication::Publish);

  // A window keeps the last vertex passed, here far back on a street that
  // bends by 15 degrees. One that reaches the corner from a side street is a
  // different route.
  const auto farBack = offset(kStart, 60, kApproach - 180 + 15);
  const WorldPoint longApproach[] = {farBack, kStart, kJunction, originalExit, originalEnd};
  const WorldPoint sideStreet[] = {offset(kJunction, 60, kApproach - 90), kJunction,
                                   originalExit, originalEnd};
  assert(keeps(*turn, longApproach));
  assert(!keeps(*turn, sideStreet));

  // The replacement goes straight 18 m and turns left onto 147 degrees.
  const auto newJunction = offset(kJunction, 18, kApproach);
  const auto newExit = offset(newJunction, 60, kApproach - 75);
  const auto rerouteEnd = offset(newExit, 220, kApproach - 75);
  const WorldPoint replacement[] = {offset(kRider, 5, kApproach), kJunction,
                                    newJunction, newExit, rerouteEnd};
  const WorldPoint replacementPast[] = {offset(kJunction, 3, kApproach), newJunction,
                                        newExit, rerouteEnd};
  const WorldPoint replacementAtCorner[] = {kJunction, newJunction, newExit, rerouteEnd};
  assert(!keeps(*turn, replacement));
  assert(!keeps(*turn, replacementPast));
  assert(!keeps(*turn, replacementAtCorner));
  assert(publication(*turn, onExit, kApproach + 76, keeps(*turn, replacement)) ==
         TurnPublication::RouteChanged);

  // Routes that rejoin the saved exit farther ahead, cut the corner, or run
  // parallel to it fail closed.
  const auto rejoin = offset(kJunction, 20, kApproach + 76);
  const WorldPoint farRejoin[] = {offset(kRider, 5, kApproach), kJunction, newJunction,
                                  rejoin, originalExit, originalEnd};
  const WorldPoint farRejoinPast[] = {offset(kJunction, 3, kApproach), newJunction,
                                      rejoin, originalExit, originalEnd};
  const WorldPoint cutCorner[] = {offset(kRider, 5, kApproach), rejoin, originalExit};
  const auto shift = [](WorldPoint p) { return offset(p, 5, kApproach + 76 - 90); };
  const WorldPoint parallel[] = {shift(onExit), shift(originalExit), shift(originalEnd)};
  const WorldPoint parallelBefore[] = {offset(kRider, 5, kApproach), shift(kJunction),
                                       shift(originalExit), shift(originalEnd)};
  assert(!keeps(*turn, farRejoin));
  assert(!keeps(*turn, farRejoinPast));
  assert(!keeps(*turn, cutCorner));
  assert(!keeps(*turn, parallel));
  assert(!keeps(*turn, parallelBefore));

  // The replacement produces its own later left-turn frame instead.
  const auto left = map_camera::upcomingCameraTurn(
      5, [&](size_t i) { return replacement[i]; }, kApproach, 35);
  assert(left && near(left->corner, newJunction) &&
         std::fabs(left->exitDegrees - 147.0) < 1e-6);
  assert(!map_camera::upcomingCameraTurn(
      5, [&](size_t i) { return replacement[i]; }, kApproach, 25));

  // On the zoom 2 run the replacement arrived about 20 m before the turn.
  // The 1.4 s approach render only leads the raster by about 10 m, but the
  // planner can now queue the left turn from this same approach fix.
  const auto rerouteFix = offset(kRider, 13, kApproach);
  const auto atFix = [&](size_t i) {
    return WorldPoint{replacement[i].x - rerouteFix.x, replacement[i].y - rerouteFix.y};
  };
  const double rasterLead = map_camera::predictiveLeadMeters(7, 200, 1400, 1.2);
  assert(!map_camera::upcomingCameraTurn(5, atFix, kApproach, rasterLead));
  const double turnLookahead = map_camera::turnLookaheadMeters(7, 200, 1400);
  const auto earlyLeft = map_camera::upcomingCameraTurn(5, atFix, kApproach, turnLookahead);
  assert(earlyLeft && near(earlyLeft->corner, atFix(2)) && earlyLeft->distanceToCorner > rasterLead);
  assert(publication(*earlyLeft, {0, 0}, kApproach, true) == TurnPublication::Wait);
}

void testWarmTurnConfirmation() {
  using namespace map_camera;
  using Decision = TurnPublication;
  CameraTurn turn;
  turn.exitDegrees = 75;
  turn.expectedArrivalAfterRequestMs = estimateTurnArrivalMs(21, 7, 306);
  assert(turn.expectedArrivalAfterRequestMs == 2694);
  assert(estimateTurnArrivalMs(80, 7, 200) == kTurnPlanningHorizonMs);
  assert(estimateTurnArrivalMs(1, 7, 400) == 0);
  assert(estimateTurnArrivalMs(21, 0, 306) == 0);
  assert(estimateTurnArrivalMs(21, 7, 1700) == 0);

  // The old ready-only deadline discarded the Orchard frame at this age.
  const auto onExit = offset({0, 0}, 6, turn.exitDegrees);
  assert(turnPublication(turn, {0, -0.5}, true, 75, 7, 728, true, 1592, 3381) ==
         Decision::Publish);
  assert(turnPublication(turn, {0, -3.5}, true, 75, 7, 728, true, 1592, 3381) ==
         Decision::Wait);
  assert(turnPublication(turn, onExit, true, 75, 7, 50, true, 1870, 3659) ==
         Decision::Publish);
  assert(turnPublication(turn, {0, -4}, true, 0, 2, 200, true, 3404, 5193) ==
         Decision::Wait);
  // A rider who brakes arrives later than estimated. The view stays for the
  // approach, the corner and the confirming fix, but not without end.
  assert(turnPublication(turn, {0, -4}, true, 0, 2, 200, true, 4400, 6189) ==
         Decision::Wait);
  assert(turnPublication(turn, {1, 1}, true, 40, 2, 200, true, 5400, 7189) ==
         Decision::Wait);
  assert(turnPublication(turn, onExit, true, 75, 2, 50, true, 6404, 8193) ==
         Decision::Publish);
  assert(turnPublication(turn, onExit, true, 75, 2, 50, true, 6405, 8194) ==
         Decision::Expired);
  assert(turnPublication(turn, {0, -4}, true, 0, 2, 200, true, 6405, 8194) ==
         Decision::Expired);
  // Riding on past the corner, or away from the approach, does not extend it.
  assert(turnPublication(turn, {0, 4}, true, 0, 7, 200, true, 3405, 5194) ==
         Decision::Expired);
  assert(turnPublication(turn, {-9, -6}, true, 300, 7, 200, true, 3405, 5194) ==
         Decision::Expired);
  // The hardware's next presentation tick arrived 1616 ms after the
  // estimated corner time. The confirming fix was already available.
  turn.expectedArrivalAfterRequestMs = 2172;
  assert(turnPublication(turn, onExit, true, 75, 7, 237, true, 2014, 3788) ==
         Decision::Publish);

  // Geometry and live inputs still take priority over extending the wait.
  assert(turnPublication(turn, {0, 11}, true, 0, 7, 50, true, 1870, 3659) ==
         Decision::MissedTurn);
  assert(turnPublication(turn, {0, -3}, true, 0, 0, 50, true, 1870, 3659) ==
         Decision::Stopped);
  assert(turnPublication(turn, onExit, true, 75, 7, 50, false, 1870, 3659) ==
         Decision::RouteChanged);
  assert(turnPublication(turn, onExit, true, 75, 7, 1700, true, 1870, 3659) ==
         Decision::StaleFix);
  constexpr double kSharpExit = 122.0;
  turn.exitDegrees = kSharpExit;
  assert(turnPublication(turn, {0, -4}, true, kSharpExit, 7, 50, true, 1870, 3659) ==
         Decision::Wait);
  turn.exitDegrees = 75;
  // A cold render that finishes after the expected arrival still gets its
  // ready-time grace. A timestamp sampled before readiness is also valid.
  assert(turnPublication(turn, onExit, true, 75, 7, 50, true, -1, 5000) ==
         Decision::Publish);
  assert(turnPublication(turn, {0, 4}, true, 0, 7, 50, true, 1499, 6499) ==
         Decision::Wait);
  assert(turnPublication(turn, {0, 4}, true, 0, 7, 50, true, 1500, 6500) ==
         Decision::Expired);
}

void testSlowMissReturnsToNormalDeadline() {
  using namespace map_camera;
  using Decision = TurnPublication;
  CameraTurn turn;
  turn.exitDegrees = 285;
  turn.expectedArrivalAfterRequestMs = 1478;
  TurnFrameWait progress;
  const auto check = [&](WorldPoint rider, double course, uint32_t fixMs,
                         int32_t readyAge, uint32_t requestAge) {
    return turnPublication(turn, rider, true, course, 1.5, 200, true,
                           readyAge, requestAge, &progress, fixMs);
  };

  assert(check({0, 1.2}, 0, 2000, 342, 2156) == Decision::Wait);
  // Multiple UI checks of the first fix do not make a confirmed straight miss.
  assert(check({0, 1.2}, 0, 2000, 1500, 3314) == Decision::Wait);
  assert(check({0, 2.7}, 0, 3000, 1499, 3313) == Decision::Wait);
  assert(check({0, 2.7}, 0, 3000, 1500, 3314) == Decision::MissedTurn);

  // A course already swinging onto the exit at the old deadline retains
  // the later confirmation window even when the position is a little ahead.
  progress = {};
  turn.expectedArrivalAfterRequestMs = 1954;
  assert(check({0, 1.2}, 0, 2000, 1190, 2966) == Decision::Wait);
  assert(check({0, 2.7}, 285, 3000, 1700, 3476) == Decision::Wait);
  const auto onExit = offset({0, 0}, 3, turn.exitDegrees);
  assert(check(onExit, 285, 4000, 2235, 4011) == Decision::Publish);

  // A stray fix outside the corridor or a fix that went backwards in time
  // cannot turn the first position into valid forward continuation evidence.
  progress = {};
  assert(check({0, 1.2}, 0, 4000, 1400, 3176) == Decision::Wait);
  assert(check({0, 2.7}, 0, 3900, 1750, 3526) == Decision::Wait);
  assert(check({5, 2.7}, 0, 5000, 1750, 3526) == Decision::Wait);
  assert(check({0, 2.7}, 0, 6000, 1750, 3526) == Decision::Wait);
}

void testPreparedTurnWaitsThroughStop() {
  using namespace map_camera;
  using Decision = TurnPublication;
  CameraTurn turn;
  turn.exitDegrees = 76;
  turn.expectedArrivalAfterRequestMs = 1656;
  const WorldPoint approach{0, -5};
  const auto exit = offset({0, 0}, 5, turn.exitDegrees);
  TurnFrameWait wait;

  // A slow approach alone does not extend the ready-frame lifetime.
  assert(turnPublication(turn, approach, true, 0, 0.8, 100, true, 153, 3002, &wait) ==
         Decision::Stopped);
  assert(turnPublication(turn, approach, true, 0, 0, 100, true, 153, 3002, &wait) ==
         Decision::Wait);
  assert(wait.retainedAtStop);
  assert(turnPublication(turn, approach, true, 0, 0, 100, true, 1700, 4549, &wait) ==
         Decision::Wait);
  // An exit heading must still wait while the position remains on approach.
  assert(turnPublication(turn, approach, true, 76, 2, 100, true, 2551, 5400, &wait) ==
         Decision::Wait);
  assert(wait.resumeAtRequestAgeMs == 5300);
  const auto first = offset({0, 0}, 3, turn.exitDegrees);
  assert(turnPublication(turn, first, true, 92, 4, 100, true, 3651, 6500, &wait, 3000) ==
         Decision::Wait);
  assert(turnPublication(turn, exit, true, 76, 4, 200, true, 3751, 6600, &wait, 3000) ==
         Decision::Wait);
  assert(turnPublication(turn, exit, true, 76, 4, 100, true, 3751, 6600, &wait, 2999) ==
         Decision::Wait);
  assert(turnPublication(turn, exit, true, 76, 4, 100, true, 4651, 7500, &wait, 4000) ==
         Decision::Publish);
  assert(turnPublication(turn, exit, true, 76, 4, 100, false, 3651, 6500, &wait) ==
         Decision::RouteChanged);
  assert(turnPublication(turn, exit, true, 76, 4, 1700, true, 3651, 6500, &wait) ==
         Decision::StaleFix);

  // Stopping again after resuming does not restart the moving deadline.
  wait.exitFix.reset();
  assert(turnPublication(turn, approach, true, 0, 0, 100, true, 4351, 7200, &wait) ==
         Decision::Wait);
  assert(turnPublication(turn, exit, true, 76, 4, 100, true, 4951, 7800, &wait) ==
         Decision::Expired);

  wait = {};
  assert(turnPublication(turn, {5, -3}, true, 0, 0, 100, true, 0, 1800, &wait) ==
         Decision::Stopped);
  assert(turnPublication(turn, approach, true, 0, 0, 100, true, 928, 2733, &wait) ==
         Decision::Wait);
  assert(turnPublication(turn, approach, true, 0, 0, 100, true, 7499, 9304, &wait) ==
         Decision::Wait);
  assert(turnPublication(turn, approach, true, 0, 0, 100, true, 7500, 9305, &wait) ==
         Decision::Expired);

  // A resumed rider taking a different exit cannot display the saved turn.
  wait = {};
  assert(turnPublication(turn, approach, true, 0, 0, 100, true, 928, 2733, &wait) ==
         Decision::Wait);
  assert(turnPublication(turn, {0, 11}, true, 0, 4, 100, true, 5000, 6805, &wait) ==
         Decision::MissedTurn);
}

void testStoppedTurnNeedsIndependentExitEvidence() {
  using namespace map_camera;
  using Decision = TurnPublication;
  CameraTurn turn;
  turn.exitDegrees = 76;
  TurnFrameWait wait;
  const auto readyNearDeadline = [&] {
    wait = {};
    assert(turnPublication(turn, {0, -5}, true, 0, 0, 100, true, 5300, 7400, &wait, 1000) ==
           Decision::Wait);
    assert(turnPublication(turn, {0, -4}, true, 0, 2, 100, true, 6300, 8400, &wait, 2000) ==
           Decision::Wait);
  };
  const auto decide = [&](WorldPoint position, double course, uint32_t fixMs, uint32_t requestAge) {
    return turnPublication(turn, position, true, course, 6, requestAge - fixMs - 6300, true,
                           static_cast<int32_t>(requestAge - 2100), requestAge, &wait, fixMs);
  };

  readyNearDeadline();
  const auto first = offset({0, 0}, 3, 76);
  assert(decide(first, 92, 3000, 9400) == Decision::Wait);
  // The late first fix opens only enough time for an independent observation.
  assert(decide(offset(first, 5, 76), 76, 4000, 10400) == Decision::Publish);
  assert(decide(offset(first, 5, 76), 76, 4000, 10900) == Decision::UnconfirmedExit);

  readyNearDeadline();
  // Both noisy headings fit the broad exit check. The measured travel
  // between the two fixes still follows the wrong branch.
  const auto wrongFirst = offset(offset({0, 0}, 4, 48), 0.8, 138);
  const auto wrongSecond = offset(offset({0, 0}, 11, 48), 1.7, 138);
  assert(decide(wrongFirst, 57, 3000, 9400) == Decision::Wait);
  assert(decide(wrongSecond, 53, 4000, 10400) == Decision::UnconfirmedExit);

  readyNearDeadline();
  assert(decide(first, 79, 3000, 9400) == Decision::Publish);

  for (const double side : {-1.0, 1.0}) {
    turn.exitDegrees = map_presentation::normalizeDegrees(side * 76);
    const double branch = turn.exitDegrees + side * 28;
    readyNearDeadline();
    // On the sharper wrong branch, position drift brings the first fix back
    // into the exit corridor. The lagging heading still points out of it.
    const auto nearFork = offset(offset({0, 0}, 3, branch), 1.45, branch - side * 90);
    const auto beyondFork = offset(offset({0, 0}, 7, branch), 0.75, branch - side * 90);
    assert(decide(nearFork, turn.exitDegrees + side * 5, 3000, 9400) == Decision::Wait);
    assert(decide(beyondFork, branch - side * 8, 4000, 10400) == Decision::UnconfirmedExit);
    assert(wait.recoveryHeading && courseDifference(*wait.recoveryHeading, branch) < 3.0);

    // Displacement and course pointing to opposite sides are insufficient
    // evidence to force a recovery bearing.
    readyNearDeadline();
    assert(decide(nearFork, turn.exitDegrees + side * 5, 3000, 9400) == Decision::Wait);
    assert(decide(beyondFork, turn.exitDegrees - side * 20, 4000, 10400) ==
           Decision::UnconfirmedExit);
    assert(!wait.recoveryHeading);

    readyNearDeadline();
    const auto onExit = offset({0, 0}, 3, turn.exitDegrees);
    assert(decide(onExit, turn.exitDegrees + side * 2, 3000, 9400) == Decision::Publish);
    assert(!wait.recoveryHeading);
  }
  turn.exitDegrees = 76;

  // If course alone spikes toward the exit, a plausible off-axis position
  // must still take the corroboration path, even with noise toward the exit.
  readyNearDeadline();
  const auto offAxis = offset(offset({0, 0}, 6, 48), 1.7, 138);
  assert(decide(offAxis, 76, 3000, 9400) == Decision::Wait);
  assert(decide(wrongSecond, 53, 4000, 10400) == Decision::UnconfirmedExit);

  // Slow, older, or very near-corner fixes are too uncertain to publish early.
  readyNearDeadline();
  assert(turnPublication(turn, first, true, 76, 2.9, 100, true, 7300, 9400, &wait, 3000) ==
         Decision::Wait);
  readyNearDeadline();
  assert(decide(first, 76, 2150, 9400) == Decision::Wait);
  readyNearDeadline();
  assert(decide(offset({0, 0}, 1.8, 76), 76, 3000, 9400) == Decision::Wait);

  // This frame was built after the restart and has no stop in its own state.
  // The recent physical stop still prevents the replacement from bypassing
  // corroboration. Once started, verification survives the end of that window.
  wait = {};
  assert(turnPublication(turn, wrongFirst, true, 57, 4, 100, true, 800, 1600,
                         &wait, 5990, 1000) == Decision::Wait);
  assert(!wait.retainedAtStop && wait.exitFix.has_value());
  assert(turnPublication(turn, wrongSecond, true, 53, 4, 100, true, 1800, 2600,
                         &wait, 6990, 1000) == Decision::UnconfirmedExit);

  wait = {};
  assert(turnPublication(turn, first, true, 77, 4, 100, true, 800, 1600,
                         &wait, 4000, 1000) == Decision::Publish);
  wait = {};
  assert(turnPublication(turn, wrongFirst, true, 57, 4, 100, true, 800, 1600,
                         &wait, 6000, 1000) == Decision::Wait);
  wait = {};
  assert(turnPublication(turn, wrongFirst, true, 57, 4, 100, true, 800, 1600,
                         &wait, 7600, 1000) == Decision::Publish);
}

void testResumedTurnAtExpiry() {
  using namespace map_camera;
  using Decision = TurnPublication;
  CameraTurn turn;
  turn.exitDegrees = 76;
  TurnFrameWait wait;
  const auto prime = [&] {
    wait = {};
    assert(turnPublication(turn, {0, -5}, true, 0, 0, 100, true, 5510, 6880,
                           &wait, 10000) == Decision::Wait);
    assert(turnPublication(turn, {0, -4.4}, true, 0, 2, 100, true, 5580, 6950,
                           &wait, 11000) == Decision::Wait);
    // Orchard's next approach fix was about 1 m from the corner. The ready
    // frame expired 13 ms before the next fix was received.
    assert(turnPublication(turn, {0, -0.9}, true, 0, 3.8, 987, true, 7512, 8878,
                           &wait, 12000) == Decision::Wait);
  };
  const double wrongExit = turn.exitDegrees + 28;
  const auto nearFork = offset(offset({0, 0}, 3, wrongExit), 1.45, wrongExit - 90);
  const auto afterFork = offset(offset({0, 0}, 7, wrongExit), 0.75, wrongExit - 90);
  const auto plannedExit = offset({0, 0}, 3, 76);

  // A timely fork fix may be processed late. Only the next independent
  // displacement can corroborate the noisy wrong exit.
  for (const uint32_t age : {30U, 325U}) {
    prime();
    assert(turnPublication(turn, nearFork, true, 81, 4, age, true,
                           7530 + age, 8891 + age, &wait, 13000) == Decision::Wait);
    assert(!wait.recoveryHeading);
    assert(turnPublication(turn, afterFork, true, 96, 4, 30, true,
                           8560, 9921, &wait, 14000) == Decision::UnconfirmedExit);
    assert(wait.recoveryHeading && courseDifference(*wait.recoveryHeading, wrongExit) < 3);

    prime();
    assert(turnPublication(turn, plannedExit, true, 76, 4, age, true,
                           7530 + age, 8891 + age, &wait, 13000) == Decision::Publish);
  }

  prime();
  assert(turnPublication(turn, plannedExit, true, 76, 4, 0, true,
                         7800, 9141, &wait, 13250) == Decision::Expired);
  prime();
  assert(turnPublication(turn, plannedExit, true, 76, 4, 600, true,
                         8130, 9491, &wait, 13000) == Decision::Expired);
  prime();
  assert(turnPublication(turn, {0, 1}, true, 0, 4, 30, true, 7560, 8921,
                         &wait, 13000) == Decision::Expired);

  prime();
  assert(turnPublication(turn, {0, -0.9}, true, 0, 3.8, 1250, true, 7775, 9141,
                         &wait, 12000) == Decision::Wait);
  assert(turnPublication(turn, {0, -0.9}, true, 0, 3.8, 1600, true, 8125, 9491,
                         &wait, 12000) == Decision::Expired);
}

void testExpiredTurnRetryGuard() {
  using namespace map_camera;
  CameraTurn turn;
  turn.exitDegrees = 76;
  turn.exitPath[0] = offset({0, 0}, 30, turn.exitDegrees);
  turn.exitPathCount = 1;
  ExpiredTurnRetryGuard guard;
  assert(!guard.blocks(turn, 1.0));
  guard.remember(turn);
  guard.observePosition({0, -1}, 1.0);
  assert(guard.blocks(turn, 1.0));
  auto refreshed = turn;
  refreshed.exitPath[0] = offset({0, 0}, 10, turn.exitDegrees);
  assert(guard.blocks(refreshed, 1.0));
  auto reroute = turn;
  reroute.exitDegrees += 10;
  reroute.exitPath[0] = offset({0, 0}, 30, reroute.exitDegrees);
  assert(!guard.blocks(reroute, 1.0));
  assert(guard.blocks(turn, 1.0));
  guard.observePosition({0, -31}, 1.0);
  assert(!guard.blocks(turn, 1.0));
}

void testTurnedAwayStop() {
  constexpr double degree = map_presentation::kPi / 180.0;
  map_camera::TurnedAwayStop stop;
  assert(!stop.take(-157 * degree, -140 * degree, 4, false)); // An ordinary bend.
  assert(!stop.take(-157 * degree, -66 * degree, 0.5, false)); // No course when still.
  assert(!stop.take(-157 * degree, -66 * degree, NAN, false));
  assert(stop.take(-157 * degree, -66 * degree, 4, false));
  // An erratic course cannot stop frame after frame.
  assert(!stop.take(-66 * degree, -157 * degree, 4, false));
  stop.completeMapShown();
  assert(!stop.take(-350 * degree, -10 * degree, 4, false)); // 20 degrees across north.
  assert(stop.take(-350 * degree, -30 * degree, 4, false));

  // With the streets shown first, a corner ridden in two steps may stop twice
  // before the complete map has to finish.
  stop.completeMapShown();
  assert(stop.take(0, -45 * degree, 4, true));
  assert(stop.take(-45 * degree, -90 * degree, 4, true));
  assert(!stop.take(-90 * degree, -45 * degree, 4, true));
  stop.completeMapShown();
  assert(stop.take(-90 * degree, -45 * degree, 4, true));
}

void testOtherStreetDropsThePreparedTurn() {
  using namespace map_camera;
  using Decision = TurnPublication;
  // Approach north, prepared exit 76 degrees right, taken exit 28 degrees
  // sharper: the two streets of the Orchard fork.
  CameraTurn turn;
  turn.exitDegrees = 76;
  turn.expectedArrivalAfterRequestMs = 1500;
  TurnFrameWait wait;
  const auto check = [&](WorldPoint at, double course, uint32_t fixMs, double speed = 5) {
    return turnPublication(turn, at, true, course, speed, 100, true, 1000, 1600, &wait, fixMs);
  };
  const auto wrong = [](double metres) { return offset({0, 0}, metres, 104); };
  assert(check(wrong(3), 104, 1000) == Decision::Wait); // Still in the corner.
  assert(check(wrong(3), 104, 1000) == Decision::Wait); // The same fix again.
  assert(check(wrong(3), 104, 1350) == Decision::Wait); // Sent twice.
  assert(check(wrong(8), 104, 2000) == Decision::MissedTurn);

  // A wide corner: the course still changes from fix to fix.
  wait = {};
  assert(check(offset({0, 0}, 4, 30), 32, 1000) == Decision::Wait);
  assert(check(offset(offset({0, 0}, 4, 30), 5, 50), 50, 2000) == Decision::Wait);

  // One bad course on the planned exit keeps the view for the next fix.
  wait = {};
  assert(check(offset({0, 0}, 7, 76), 104, 1000) == Decision::Wait);
  assert(check(offset({0, 0}, 12, 76), 78, 2000) == Decision::Publish);

  // Nor does an erratic course while the rider is still on the approach.
  wait = {};
  assert(check({0, -12}, 40, 1000) == Decision::Wait);
  assert(check({1, -7}, 320, 2000) == Decision::Wait);
  // A slow rider's course says little.
  wait = {};
  assert(check(wrong(7), 130, 1000, 1.5) == Decision::Wait);
  assert(check(wrong(9), 130, 2000, 1.5) == Decision::Wait);
}

// The two London corners that the map data draws with short rounding legs.
void testRoundedCorners() {
  using namespace map_camera;
  using Decision = TurnPublication;
  const auto route = [](std::initializer_list<std::pair<double, double>> legs) {
    std::vector<WorldPoint> points{{0, 0}};
    for (const auto &[metres, bearing] : legs)
      points.push_back(offset(points.back(), metres, bearing));
    return points;
  };
  const auto plan = [](const std::vector<WorldPoint> &points, WorldPoint rider,
                       double course, double maxDistance = 25) {
    return upcomingCameraTurn(points.size(), [&](size_t i) {
      return WorldPoint{points[i].x - rider.x, points[i].y - rider.y};
    }, course, maxDistance);
  };

  // 20 degrees of a 28 degree bend come 6.7 m before its last vertex.
  const auto bend = route({{20.2, 38}, {3.7, 41}, {3.2, 43}, {6.7, 58}, {6.4, 67},
                           {15.5, 66}, {30.5, 66}});
  const auto turn = plan(bend, bend[0], 38, 40);
  assert(turn && near(turn->corner, bend[3]));
  assert(std::fabs(turn->distanceToCorner - 27.1) < 1e-6);
  assert(courseDifference(turn->exitDegrees, 66) < 1.0);
  assert(turn->exitPathCount >= 3 && near(turn->exitPath[0], bend[4]));
  // Route windows on the way through the bend keep the turn.
  for (size_t first = 0; first <= 4; ++first) {
    assert(routeWindowKeepsTurnExit(*turn, bend.size() - first,
        [&](size_t i) { return bend[first + i]; }, 1.0));
  }
  // The first fix on the bend shows the prepared view.
  const auto inBend = offset(bend[3], 3, 58);
  assert(publication(*turn, inBend, 62, true) == Decision::Publish);

  // The corner starts with 6.8 m towards 147 and 138 degrees. The street
  // itself runs towards 128.
  const auto rounded = route({{25.4, 63}, {4.2, 147}, {2.6, 138}, {45, 128}, {21.7, 128}});
  const auto corner = plan(rounded, rounded[0], 63, 40);
  assert(corner && near(corner->corner, rounded[1]));
  assert(courseDifference(corner->exitDegrees, 128) < 0.5);
  assert(near(corner->exitPath[0], rounded[2]) && near(corner->exitPath[1], rounded[3]));
  const auto past = offset(rounded[3], 1, 128);
  assert(publication(*corner, past, 118, true) == Decision::Publish);

  // A second corner right behind the first one does not bend the first exit,
  // and a long gentle leg before a corner does not move that corner.
  const auto twoCorners = route({{20, 0}, {10, 90}, {40, 0}});
  assert(std::fabs(plan(twoCorners, twoCorners[0], 0)->exitDegrees - 90) < 1e-6);
  const auto gentle = route({{10, 0}, {14, 15}, {40, 60}});
  const auto afterGentle = plan(gentle, gentle[0], 0);
  assert(afterGentle && near(afterGentle->corner, gentle[2]));
  const auto longGentle = route({{10, 0}, {40, 15}, {40, 60}});
  assert(!plan(longGentle, longGentle[0], 0));
}

// A rider who cuts the corner rides along the exit before reaching it.
void testCutCorner() {
  using namespace map_camera;
  using Decision = TurnPublication;
  CameraTurn turn;
  turn.exitDegrees = 90;
  turn.expectedArrivalAfterRequestMs = 1500;
  TurnFrameWait wait;
  const auto check = [&](WorldPoint at, double course, uint32_t fixMs) {
    return turnPublication(turn, at, true, course, 5, 100, true, 1000, 1600, &wait, fixMs);
  };
  const WorldPoint early{0.5, -6};
  assert(check(early, 84, 1000) == Decision::Wait); // One course proves little.
  assert(check(early, 84, 1350) == Decision::Wait);
  assert(check({4.5, -5.5}, 84, 2000) == Decision::Publish);
  // The course says exit, but the rider still moves along the approach.
  wait = {};
  assert(check({0, -11}, 84, 1000) == Decision::Wait);
  assert(check({0, -6}, 84, 2000) == Decision::Wait);
  // After a stop the course at the corner is not enough.
  wait = {};
  assert(turnPublication(turn, {0, -1}, true, 90, 5, 100, true, 1000, 1600, &wait,
                         4000, 2000) == Decision::Wait);
  assert(!wait.exitFix);
  // After a stop only the stricter check on the exit counts.
  wait = {};
  wait.retainedAtStop = true;
  assert(check(early, 84, 1000) == Decision::Wait);
  assert(check({4.5, -5.5}, 84, 2000) == Decision::Wait);
}

} // namespace

int main() {
  using namespace map_camera;
  using map_projection::Mode;
  using renderer_tuning::Profile;
  constexpr bool moving = map_profile_protocol::movesMapWithRider(true, false, false, false);
  constexpr bool saving = map_profile_protocol::movesMapWithRider(true, true, false, false);
  constexpr bool unsupported = map_profile_protocol::movesMapWithRider(false, false, false, false);
  static_assert(renderer_tuning::hasCameraLead(Profile::Current, moving) ==
                !renderer_tuning::kDesignReplayEnabled);
  static_assert(!renderer_tuning::hasCameraLead(Profile::Current, saving));
  static_assert(!renderer_tuning::hasCameraLead(Profile::Current, unsupported));
  static_assert(!renderer_tuning::hasCameraLead(Profile::DesignNightReference, false));
  static_assert(renderer_tuning::hasCameraLead(Profile::DesignNightPredictive, false) ==
                renderer_tuning::kDesignReplayEnabled);
  // Ordinary and production images prepare turns wherever the map moves with
  // the rider. Of the replay profiles, only the turn benchmark does.
  static_assert(renderer_tuning::preparesTurns(Profile::Current, moving) ==
                !renderer_tuning::kDesignReplayEnabled);
  static_assert(!renderer_tuning::preparesTurns(Profile::Current, saving));
  static_assert(!renderer_tuning::preparesTurns(Profile::Current, unsupported));
  static_assert(!renderer_tuning::preparesTurns(Profile::DesignNightPredictive, false));
  static_assert(renderer_tuning::preparesTurns(Profile::DesignNightTurns, false) ==
                renderer_tuning::kDesignReplayEnabled);
  testTurnedAwayStop();
  testOtherStreetDropsThePreparedTurn();
  testRoundedCorners();
  testCutCorner();
  assert(predictiveLeadMeters(7, 100, 2000, 1) == 14);
  assert(predictiveLeadMeters(7, 100, 2800, 1) == 18);
  assert(predictiveLeadMeters(10, 100, 2800, 0.5) == 25);
  assert(predictiveLeadMeters(7, 1400, 2000, 1) == 7);
  assert(predictiveLeadMeters(7, 1700, 2000, 1) == 0);
  assert(predictiveLeadMeters(0, 100, 2000, 1) == 0);

  constexpr double degree = map_presentation::kPi / 180.0;
  const auto rigid = rigidFollowTarget({0, 0}, 0, {15, 0}, 7 * degree, 1, 5.5, 1450);
  assert(rigid.compact && near(rigid.center, {9.075, 0}));
  assert(std::abs(rigid.bearing - 3.5 * degree) < 1e-8);
  const auto catchUp = rigidFollowTarget({0, 0}, 0, {29, 0}, 7 * degree, 1, 5.5, 1450);
  assert(!catchUp.compact && near(catchUp.center, rigid.center));
  assert(catchUp.bearing == rigid.bearing);
  const auto next = rigidFollowTarget(catchUp.center, catchUp.bearing,
                                     {29, 0}, 7 * degree, 1, 5.5, 1450);
  assert(near(next.center, {18.15, 0}));
  assert(std::abs(next.bearing - 7 * degree) < 1e-8);
  const auto relocation = rigidFollowTarget({0, 0}, 0, {48, 0}, 0, 1, 5.5, 1450);
  assert(!relocation.compact && near(relocation.center, {48, 0}));
  const auto largeTurn =
      rigidFollowTarget({0, 0}, 0, {15, 0}, 40 * degree, 1, 5.5, 1450);
  assert(!largeTurn.compact && near(largeTurn.center, {15, 0}));
  assert(largeTurn.bearing == 40 * degree);
  const auto stopped = rigidFollowTarget({0, 0}, 0, {3, 0}, 0, 1, 0.4, 1450);
  assert(!stopped.compact);

  map_projection::Config beforeConfig{};
  beforeConfig.mode = map_projection::Mode::BirdsEye;
  beforeConfig.zoom = 2;
  beforeConfig.viewportWidth = beforeConfig.viewportHeight = 594;
  beforeConfig.anchorX = 297;
  beforeConfig.anchorY = 324;
  const map_projection::Projection before(beforeConfig);
  auto afterConfig = beforeConfig;
  afterConfig.worldOrigin = before.worldForGround({0, 11});
  const auto after = map_projection::Projection(afterConfig).insetRaster(16);
  assert(forwardHandoffOffset(before, before, 64, 64, 0.0, 0) == 0);
  const int offset = forwardHandoffOffset(before, after, 64, 48, 10.0, 0);
  assert(offset > 0 && offset <= kMaximumForwardHandoffOffset);
  ForwardHandoff release{3, -3};
  assert(release.remaining(-1) == 3); // Show the initial offset before spending it.
  release.presented(-3, 3);
  assert(release.remaining(-3) == 3);
  assert(release.remaining(-2) == 3); // Keep a one-pixel step.
  assert(release.remaining(-1) == 2);
  assert(release.remaining(-1) == 2); // Repeated UI ticks do not spend twice.
  release.presented(-1, 2);
  assert(release.remaining(-2) == 2);
  assert(release.remaining(0) == 2);
  assert(release.remaining(2) == 1);
  release.presented(2, 1);
  assert(release.remaining(3) == 1);
  assert(release.remaining(4) == 0);
  assert(turnLookaheadMeters(7, 100, 1400) > 20);
  assert(turnLookaheadMeters(7, 1400, 1400) < 12);
  assert(turnLookaheadMeters(7, 1700, 1400) == 0);
  assert(turnLookaheadMeters(0, 100, 2000) == 0);
  assert(turnLookaheadMeters(12, 100, 5000) == 25);
  using map_transform::WorldPoint;
  const WorldPoint route[] = {{0, -18}, {0, 10}, {0, 10}, {25, 10}};
  const auto pointAt = [&](size_t index) { return route[index]; };
  assert(!upcomingCameraTurn(4, pointAt, 0, 9));
  assert(!upcomingCameraTurn(4, pointAt, 180, 24));
  const auto turn = upcomingCameraTurn(4, pointAt, 0, 20);
  assert(turn && std::fabs(turn->distanceToCorner - 10.0) < 1e-8 &&
         std::fabs(turn->exitDegrees - 90.0) < 1e-8);
  const WorldPoint refreshed[] = {{5, 10}, {25, 10}, {25, 50}};
  const WorldPoint diverted[] = {{5, 16}, {25, 10}, {25, 50}};
  const WorldPoint reversed[] = {{25, 10}, {5, 10}};
  const bool refreshedConfirms = routeWindowKeepsTurnExit(
      *turn, 3, [&](size_t i) { return refreshed[i]; }, 1.0);
  assert(refreshedConfirms);
  assert(!routeWindowKeepsTurnExit(
      *turn, 3, [&](size_t i) { return diverted[i]; }, 1.0));
  assert(!routeWindowKeepsTurnExit(
      *turn, 2, [&](size_t i) { return reversed[i]; }, 1.0));
  assert(!routeWindowKeepsTurnExit(*turn, 0, pointAt, 1.0));
  const WorldPoint shortExitLeg[] = {{0, -18}, {0, 10}, {9.6, 10}, {122, 11.3}};
  const auto multiSegmentTurn = upcomingCameraTurn(
      4, [&](size_t i) { return shortExitLeg[i]; }, 0, 20);
  assert(multiSegmentTurn && multiSegmentTurn->exitPathCount == 2 &&
         multiSegmentTurn->exitPath[0].x == 9.6 &&
         std::fabs(multiSegmentTurn->exitPath[1].x - 30.0) < 0.01);
  const WorldPoint passedFirstVertex[] = {{13, 10.05}, {122, 11.3}};
  assert(routeWindowKeepsTurnExit(*multiSegmentTurn, 2,
      [&](size_t i) { return passedFirstVertex[i]; }, 1.0));
  using Decision = TurnPublication;
  testSharpContinuation();
  testOrchardReroute();
  testWarmTurnConfirmation();
  testSlowMissReturnsToNormalDeadline();
  testPreparedTurnWaitsThroughStop();
  testResumedTurnAtExpiry();
  testExpiredTurnRetryGuard();
  testStoppedTurnNeedsIndependentExitEvidence();
  assert(turnPublication(*turn, {0, -3}, true, 0, 7, 200, true, 500, 1200) == Decision::Wait);
  assert(turnPublication(*turn, {0, -3}, true, 90, 7, 200, true, 500, 1200) == Decision::Wait);
  assert(turnPublication(*turn, {5, 0}, true, 90, 7, 200, refreshedConfirms, 900, 1600) == Decision::Publish);
  assert(turnPublication(*turn, {0, 11}, true, 0, 7, 200, true, 600, 1300) == Decision::MissedTurn);
  assert(turnPublication(*turn, {0, -3}, true, 0, 0, 200, true, 600, 1300) == Decision::Stopped);
  assert(turnPublication(*turn, {5, 0}, false, 90, 7, 200, true, 900, 1600) == Decision::NoMeasuredHeading);
  assert(turnPublication(*turn, {5, 0}, true, 90, 7, 1700, true, 900, 1600) == Decision::StaleFix);
  assert(turnPublication(*turn, {5, 0}, true, 90, 7, 200, false, 900, 1600) == Decision::RouteChanged);
  assert(turnPublication(*turn, {5, 0}, true, 90, 7, 200, true, 1500, 2500) == Decision::Publish);
  assert(turnPublication(*turn, {5, 0}, true, 90, 7, 200, true, 4500, 5500) == Decision::Expired);
  for (auto mode : {Mode::Flat, Mode::BirdsEye}) {
    for (auto dimensions : {std::pair<int, int>{466, 366}, {466, 466},
                            {410, 402}, {410, 502}, {502, 410}}) {
      const int width = dimensions.first;
      const int height = dimensions.second;
      for (int tilt = 0; tilt <= 4; ++tilt) {
        for (double heading : {0.0, 90.0, 180.0, 270.0, 359.0, 1.0}) {
          map_projection::Config config;
          config.viewportWidth = width + 192;
          config.viewportHeight = height + 192;
          config.anchorX = 96 + width / 2.0;
          config.anchorY = 96 + (mode == Mode::BirdsEye
              ? map_projection::birdsEyeAnchorY(height) : height / 2.0);
          config.mode = mode;
          config.worldOrigin = {10000, 20000};
          config.zoom = 3;
          config.rotationRad = -heading * map_presentation::kPi / 180;
          config.topEdgeScale = map_projection::birdsEyeTopEdgeScale(
              static_cast<map_projection::BirdsEyePerspective>(tilt));
          map_projection::Projection p(config);
          assert(std::fabs(map_presentation::signedHeadingDelta(
              0, markerAngle(p, config.worldOrigin, heading))) < 1e-6);
          const auto ground = p.groundForWorld({10050, 20030});
          const auto base = p.projectElevatedGround(ground, 0);
          const auto roof = p.projectElevatedGround(ground, 20);
          if (base.valid) {
            assert(roof.x == base.x);
            assert(roof.y < base.y);
          }
          const auto label = projectLabel(p, {9985, 20030}, {10150, 20070}, false);
          const auto along = projectLabel(p, {9985, 20030}, {10150, 20070}, true);
          assert(label.valid == along.valid);
          if (label.valid) {
            assert(label.angle == 0);
            assert(std::fabs(along.angle) <= map_presentation::kPi / 2);
            assert(label.x == along.x && label.y == along.y);
            const auto a = p.projectWorld({9985, 20030});
            const auto b = p.projectWorld({10150, 20070});
            if (a.valid && b.valid) {
              assert(std::fabs(label.x - (a.x + b.x) / 2) < 1e-8);
              assert(std::fabs(label.y - (a.y + b.y) / 2) < 1e-8);
            }
          }
          assert(!needsRefresh(p, config.worldOrigin, config.rotationRad));
          assert(needsRefresh(p, config.worldOrigin, config.rotationRad + 0.1));
          assert(needsRefresh(p, {10100, 20000}, config.rotationRad));
          auto different = config;
          different.rotationRad += 0.01;
          assert(projectionSignature(p) != projectionSignature(map_projection::Projection(different)));
          different = config;
          different.mode = mode == Mode::Flat ? Mode::BirdsEye : Mode::Flat;
          assert(projectionSignature(p) != projectionSignature(map_projection::Projection(different)));
        }
      }
    }
  }
  // Perspective rotation does not commute with rotating already projected pixels.
  map_projection::Config c;
  c.mode = Mode::BirdsEye;
  c.anchorX = 233; c.anchorY = 300;
  c.viewportWidth = c.viewportHeight = 466;
  map_projection::Projection first(c);
  c.rotationRad = map_presentation::kPi / 2;
  map_projection::Projection turned(c);
  const auto old = first.projectWorld({100, 100});
  const auto actual = turned.projectWorld({100, 100});
  const auto rotated = map_presentation::presentFramePoint(
      {old.x, old.y}, {233, 300}, {233, 300}, c.rotationRad);
  assert(std::hypot(actual.x - rotated.x, actual.y - rotated.y) > 1);

  assert(cropCovered(658, 658, 466, 466, 96, 16, true));
  assert(!cropCovered(594, 494, 466, 366, 64, 16, true));
  assert(cropCovered(598, 498, 466, 366, 66, 16, true));
  assert(cropCovered(694, 602, 502, 410, 96, 16, false));
  assert(cropCovered(602, 694, 410, 502, 96, 16, false));
  assert(cropCovered(602, 594, 410, 402, 96, 16, false));
  assert(!cropCovered(500, 410, 502, 410, 0, 16, false));

  // A live eastbound marker on an accepted north-up camera points right,
  // including while a newer course-up camera is delayed. It must not be
  // forced upright against north-up roads.
  map_projection::Config northConfig;
  northConfig.worldOrigin = {10000, 20000};
  for (auto mode : {Mode::Flat, Mode::BirdsEye}) {
    northConfig.mode = mode;
    map_projection::Projection north(northConfig);
    assert(std::fabs(markerAngle(north, northConfig.worldOrigin, 90) - 90) < 1e-6);
    assert(needsRefresh(north, northConfig.worldOrigin, -map_presentation::kPi / 2));
  }

  PreparedScene scene;
  assert(!scene.covers(1, 0, 0, 10, 10));
  scene.prepared(1, -100, -100, 100, 100);
  assert(scene.covers(1, -20, -10, 40, 50));
  assert(!scene.covers(2, -20, -10, 40, 50));
  assert(!scene.covers(1, -101, -10, 40, 50));
  const auto generation = scene.generation;
  scene.invalidate();
  assert(!scene.covers(1, 0, 0, 10, 10));
  scene.prepared(2, -100, -100, 100, 100);
  assert(scene.generation == generation + 1);

  Lag lag;
  lag.observe(false, 1000000);
  assert(lag.age(2000000) == 0); // Static views do not expire.
  lag.observe(true, 100);
  lag.observe(true, 200); // Coalescing cannot forgive outstanding lag.
  assert(lag.age(601) == 501 && lag.expired(601));
  lag.reflected(150);
  assert(lag.age(601) == 451);
  lag.reflected(120); // Late old work cannot rewind reflected progress.
  assert(lag.age(601) == 451);
  lag.observe(false, 700);
  lag.observe(true, UINT32_MAX - 20);
  assert(lag.age(10) == 31);

  using namespace map_profile_protocol;
  assert(navigationRotation(-1) == 1 && navigationRotation(255) == 1);
  assert(navigationRotation(0) == 0 && navigationRotation(1) == 1);
  assert(!guidanceCourseUp(false, 1));
  assert(guidanceCourseUp(true, 0) == !STABLE_CAMERA_ENABLED);
  assert(guidanceCourseUp(true, 1));
  using device_capabilities_protocol::supportsMapNavigationOrientation;
  assert(!supportsMapNavigationOrientation(21, true));
  assert(supportsMapNavigationOrientation(22, true));
  assert(!supportsMapNavigationOrientation(22, false));
}
