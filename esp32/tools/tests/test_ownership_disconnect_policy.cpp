// Host test for when the firmware ends a link whose session is invalid.
//
//   g++ -std=c++17 -Wall -Wextra -Werror tools/tests/test_ownership_disconnect_policy.cpp
#include "../../lib/ble_navigation/ownership_disconnect_policy.hpp"

#include <cassert>
#include <cstdint>

int main() {
  using namespace ownership_disconnect_policy;

  // A deregistration answers with a receipt on the link it invalidates. The
  // link must outlive the pass that queued the receipt, or the disconnect
  // overtakes it and the phone reports a failed deregistration.
  const uint32_t unpairedHoldMs = holdMs(true, false);
  assert(unpairedHoldMs > 0);
  assert(!due(1000, 1000, unpairedHoldMs));
  assert(!due(1001, 1000, unpairedHoldMs));
  assert(!due(1000 + unpairedHoldMs - 1, 1000, unpairedHoldMs));
  assert(due(1000 + unpairedHoldMs, 1000, unpairedHoldMs));
  assert(due(1000 + unpairedHoldMs + 250, 1000, unpairedHoldMs));

  // The device does not keep the link past the restart that completes the
  // deregistration: both fall due in the same pass.
  assert(unpairedHoldMs == kDeregistrationRestartDelayMs);
  assert(!restartDue(1000 + kDeregistrationRestartDelayMs - 1, 1000));
  assert(restartDue(1000 + kDeregistrationRestartDelayMs, 1000));
  assert(due(1000 + kDeregistrationRestartDelayMs, 1000, unpairedHoldMs) ==
         restartDue(1000 + kDeregistrationRestartDelayMs, 1000));

  // Any other invalidation has no answer to deliver and ends the link in the
  // next pass, as before.
  assert(holdMs(false, false) == 0);
  assert(due(1000, 1000, holdMs(false, false)));

  // A maintenance boot does not restart for a deregistration and ends its
  // transfer session with the link: it keeps the immediate disconnect.
  assert(holdMs(true, true) == 0);
  assert(holdMs(false, true) == 0);
  assert(due(1000, 1000, holdMs(true, true)));

  // A second request on the same link must not shorten a hold in progress.
  assert(acceptsRequest(false));
  assert(!acceptsRequest(true));

  // A held link is unauthenticated on a connection that is usually far older
  // than the unauthenticated-client window. That deadline must not end it.
  assert(unauthenticatedDeadlineApplies(false));
  assert(!unauthenticatedDeadlineApplies(true));

  // millis() wraps after 49 days; the hold still ends on time.
  const uint32_t beforeWrap = UINT32_MAX - 99;
  assert(!due(beforeWrap + 100, beforeWrap, unpairedHoldMs));
  assert(!due(static_cast<uint32_t>(beforeWrap + unpairedHoldMs - 1),
              beforeWrap, unpairedHoldMs));
  assert(due(static_cast<uint32_t>(beforeWrap + unpairedHoldMs), beforeWrap,
             unpairedHoldMs));

  // A new app process on a link iOS kept open starts over in plaintext with
  // INFO, OWNER and PROOF; those reach the takeover handler instead of being
  // rejected. DeviceOwnership decides whether the old session ends.
  const std::string owner = "OWNER|0123456789abcdef|00112233445566778899aabbccddeeff";
  assert(isSignedInTakeoverHandshake(true, true, false, "INFO"));
  assert(isSignedInTakeoverHandshake(true, true, false, owner));
  assert(isSignedInTakeoverHandshake(true, true, false, "PROOF|a|b|c|d"));
  // Only on a signed-in link: before sign-in they are the ordinary handshake.
  assert(!isSignedInTakeoverHandshake(true, false, false, owner));
  // A protected frame that decodes is the current session's own traffic.
  assert(!isSignedInTakeoverHandshake(true, true, true, owner));
  // Only the auth characteristic's handshake path, and only those three:
  // other plaintext (a command or deregistration) stays rejected.
  assert(!isSignedInTakeoverHandshake(false, true, false, owner));
  assert(!isSignedInTakeoverHandshake(true, true, false, "INFO|x"));
  assert(!isSignedInTakeoverHandshake(true, true, false, "LINK_END"));
  assert(!isSignedInTakeoverHandshake(true, true, false, "UNPAIR"));
  assert(isSignedInTakeoverHandshake(true, true, false, "WATCH|00|11"));
  assert(!isSignedInTakeoverHandshake(true, true, false, "S2garbage"));
  assert(!isSignedInTakeoverHandshake(true, true, false, "OWNER"));
  assert(!isSignedInTakeoverHandshake(true, true, false, ""));

  assert(!isSignedInTakeoverHandshake(true, true, false, "SESSION_END"));
  assert(isSignedInTakeoverHandshake(true, true, false, "WATCH_PROOF|a|b|c|d"));
  return 0;
}
