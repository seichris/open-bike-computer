#include "../../lib/power/shutdown_barrier_policy.hpp"
#include <cassert>
#include <cstdint>
#include <iostream>
using shutdown_barrier::Barrier;
using shutdown_barrier::Stage;

int main() {
  // Every nonterminal participant delays independently, including late ACKs
  // after the watchdog. A timeout can never turn into permission later.
  for (int failed = 0; failed != 4; ++failed) {
    Barrier barrier;
    assert(!barrier.permit());
    barrier.request(100);
    barrier.poll(101, failed != 0, false, false, false, false);
    if (failed != 0) barrier.poll(102, true, failed != 1, false, false, false);
    if (failed > 1) barrier.poll(103, true, true, failed != 2, false, false);
    assert(!barrier.permit());
    barrier.poll(6000, true, true, true, true, false);
    assert(barrier.stage() == Stage::Deferred);
    for (uint32_t now : {7000U, 30000U, 700000U}) {
      barrier.request(now); // Retrying may not reopen admission or reset poison.
      barrier.poll(now, true, true, true, true, false);
      assert(!barrier.permit());
    }
  }
  Barrier accepted;
  accepted.request(0);
  accepted.poll(5001, false, false, false, false, true);
  assert(accepted.stage() == Stage::Drain);
  accepted.poll(30000, true, true, true, true, true);
  assert(accepted.stage() == Stage::Deferred);

  Barrier released;
  released.request(0);
  released.poll(1, false, false, false, false, true);
  released.poll(20000, true, false, false, false, false);
  assert(released.stage() == Stage::Renderer);

  Barrier progressing;
  progressing.request(0);
  for (uint32_t now = 20000; now < 600000; now += 20000) {
    progressing.noteProgress(now);
    progressing.poll(now, false, false, false, false, true);
    assert(progressing.stage() == Stage::Drain);
  }
  progressing.noteProgress(600000);
  progressing.poll(600000, true, true, true, true, true);
  assert(progressing.stage() == Stage::Deferred); // Absolute cap cannot slide.

  Barrier ordered;
  ordered.request(0);
  ordered.poll(1, false, true, true, true, false);
  assert(ordered.stage() == Stage::Drain);
  ordered.poll(2, true, true, true, true, false);
  assert(ordered.stage() == Stage::Renderer && !ordered.permit());
  ordered.poll(3, true, true, true, true, false);
  assert(ordered.stage() == Stage::Diagnostics && !ordered.permit());
  ordered.poll(4, true, true, true, true, false);
  assert(ordered.stage() == Stage::Storage && !ordered.permit());
  ordered.poll(5, true, true, true, true, false);
  assert(ordered.permit());

  // Millis wrap must not disable the bound or accidentally grant a permit.
  Barrier wrapped;
  wrapped.request(UINT32_MAX - 20U);
  wrapped.poll(4980U, false, false, false, false, false);
  assert(wrapped.stage() == Stage::Deferred && !wrapped.permit());

  // Startup-abort-only deferred-drain recovery: only Deferred(Drain) resumes,
  // re-entering Renderer with a fresh budget so every remaining stage must ACK.
  Barrier idle;
  assert(!idle.resumeDeferredDrain(10U));
  Barrier deferredDrain;
  deferredDrain.request(0U);
  assert(!deferredDrain.resumeDeferredDrain(1U));
  deferredDrain.poll(5000U, false, false, false, false, false);
  assert(deferredDrain.stage() == Stage::Deferred &&
         deferredDrain.failedStage() == Stage::Drain);
  assert(deferredDrain.resumeDeferredDrain(9000U));
  assert(deferredDrain.stage() == Stage::Renderer &&
         deferredDrain.failedStage() == Stage::Idle && !deferredDrain.permit());
  deferredDrain.poll(9001U, true, true, true, true, false);
  assert(deferredDrain.stage() == Stage::Diagnostics && !deferredDrain.permit());
  deferredDrain.poll(9002U, true, true, true, true, false);
  assert(deferredDrain.stage() == Stage::Storage && !deferredDrain.permit());
  deferredDrain.poll(9003U, true, true, true, true, false);
  assert(deferredDrain.permit());
  assert(!deferredDrain.resumeDeferredDrain(9004U));

  // A later-stage deferral after resuming from Drain remains terminal.
  Barrier laterFail;
  laterFail.request(0U);
  laterFail.poll(5000U, false, false, false, false, false);
  assert(laterFail.resumeDeferredDrain(7000U));
  laterFail.poll(12000U, true, false, true, true, false);
  assert(laterFail.stage() == Stage::Deferred &&
         laterFail.failedStage() == Stage::Renderer && !laterFail.permit());
  assert(!laterFail.resumeDeferredDrain(12001U));

  // Bus-release recovery restart is authorized only once and only after every
  // prior barrier stage reached Ready.
  Barrier unreadyBusFail;
  unreadyBusFail.request(0U);
  unreadyBusFail.failBusRelease();
  assert(unreadyBusFail.stage() == Stage::Deferred &&
         unreadyBusFail.failedStage() == Stage::Bus && !unreadyBusFail.permit());
  assert(!unreadyBusFail.takeBusReleaseRecoveryRestart());
  assert(!unreadyBusFail.resumeDeferredDrain(1U));

  Barrier readyBusFail;
  readyBusFail.request(0U);
  for (uint32_t t = 1U; t <= 4U; ++t)
    readyBusFail.poll(t, true, true, true, true, false);
  assert(readyBusFail.permit());
  readyBusFail.failBusRelease();
  assert(!readyBusFail.permit() && readyBusFail.stage() == Stage::Deferred &&
         readyBusFail.failedStage() == Stage::Bus);
  assert(!readyBusFail.resumeDeferredDrain(5U));
  assert(readyBusFail.takeBusReleaseRecoveryRestart());
  assert(!readyBusFail.takeBusReleaseRecoveryRestart()); // single-shot

  // Retained bus-recovery restart budget prevents tight reboot loops across
  // warm restarts, rejects corrupted RTC bytes, and resets on cold/clean boots.
  shutdown_barrier::BusRecoveryState busState{};
  assert(!shutdown_barrier::busRecoveryValid(busState));
  assert(shutdown_barrier::allowBusRecoveryRestart(busState, true));
  assert(shutdown_barrier::busRecoveryValid(busState) &&
         busState.consecutiveRestarts == 1U);
  assert(shutdown_barrier::allowBusRecoveryRestart(busState, true));
  assert(busState.consecutiveRestarts ==
         shutdown_barrier::kMaxConsecutiveBusRecoveryRestarts);
  assert(!shutdown_barrier::allowBusRecoveryRestart(busState, true));
  assert(busState.consecutiveRestarts ==
         shutdown_barrier::kMaxConsecutiveBusRecoveryRestarts);
  // Cold boot clears the consecutive restart budget.
  assert(shutdown_barrier::allowBusRecoveryRestart(busState, false));
  assert(busState.consecutiveRestarts == 1U);
  // Corrupted RTC checksum reinitializes cleanly rather than reading garbage.
  busState.checksum ^= 0x1U;
  assert(!shutdown_barrier::busRecoveryValid(busState));
  assert(shutdown_barrier::allowBusRecoveryRestart(busState, true));
  assert(busState.consecutiveRestarts == 1U);
  shutdown_barrier::resetBusRecoveryState(busState);
  assert(shutdown_barrier::busRecoveryValid(busState) &&
         busState.consecutiveRestarts == 0U);

  std::cout << "shutdown barrier sequencing/fault tests passed\n";
}
