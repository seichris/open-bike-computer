#pragma once

#include <cstdint>
#include <string>

// When the firmware ends a BLE link whose secure session is no longer valid.
//
// A successful UNPAIR answers on the link it invalidates: the protected
// UNPAIRED2 receipt is what lets the phone delete its credential. A local
// disconnect requested in the same pass as that notification can reach the
// controller before the receipt has been sent, and the controller then drops
// it: the phone sees a lost link and reports a failed deregistration although
// the device has deregistered.
//
// After a deregistration the link therefore stays up, already unauthenticated,
// until the phone ends it (it does so as soon as it has verified the receipt)
// or until the restart that completes the deregistration, whichever comes
// first. The link layer delivers the receipt while the link is up. Every other
// invalidation owes the phone nothing and disconnects in the next pass.
//
// A firmware maintenance boot never restarts for a deregistration and revokes
// its transfer session where the link ends, so it keeps the immediate
// disconnect; the phone then reads the receipt from the next INFO answer.
namespace ownership_disconnect_policy {

// Time between a deregistration and the restart that completes it. The
// invalidated link is kept at most this long.
constexpr uint32_t kDeregistrationRestartDelayMs = 500;

// How long a link whose session a command just invalidated stays up.
constexpr uint32_t holdMs(bool deregistered, bool maintenanceBoot) {
  return deregistered && !maintenanceBoot ? kDeregistrationRestartDelayMs : 0;
}

// A request that is still pending keeps its own cause and deadline: a later
// request on the same link must not cut the receipt's window short.
constexpr bool acceptsRequest(bool requestPending) { return !requestPending; }

// The unauthenticated-client deadline does not apply to a link whose end is
// already requested here. That deadline's window started when the link
// connected and has usually long passed by the time a deregistration
// invalidates the session, so it would end the link in the next pass and take
// the receipt with it, under the wrong cause.
constexpr bool unauthenticatedDeadlineApplies(bool requestPending) {
  return !requestPending;
}

// Unsigned subtraction keeps the comparison correct across millis() wrap.
constexpr bool due(uint32_t nowMs, uint32_t requestedMs, uint32_t heldForMs) {
  return static_cast<uint32_t>(nowMs - requestedMs) >= heldForMs;
}

constexpr bool restartDue(uint32_t nowMs, uint32_t requestedMs) {
  return due(nowMs, requestedMs, kDeregistrationRestartDelayMs);
}

// An iPhone bonded for the Music screen can keep this link open after the app
// process that signed in on it has ended: iOS holds the link for the Apple
// Media Service, so the device never sees a disconnect and never advertises.
// The next app process has none of that session's keys and starts over in
// plaintext with INFO, OWNER and PROOF, which an authenticated link otherwise
// rejects. Those three are handed to DeviceOwnership::handleSignedInTakeover,
// which ends the old session only for a valid owner proof; the device then
// ends the link and advertises, and the app signs in again on a fresh link.
// Any other plaintext on a signed-in link is still rejected.
inline bool isSignedInTakeoverHandshake(bool handshake,
                                        bool sessionAuthenticated,
                                        bool validFrame,
                                        const std::string &frame) {
  return handshake && sessionAuthenticated && !validFrame &&
         (frame == "INFO" || frame.compare(0, 6, "OWNER|") == 0 ||
          frame.compare(0, 6, "PROOF|") == 0);
}

// After LINK_END ends a bonded iPhone's link, iOS itself reconnects to the
// device within a second, holds the single connection without writing
// anything, and tries again after each drop (about four times, 12 s apart, on
// iOS 26). Meanwhile a Watch or another phone cannot connect. For a minute
// after LINK_END, a connection from that same iPhone that has written nothing
// to the auth characteristic after 3 s is dropped. The app's own reconnect
// writes INFO about 1.2 s after connecting, and any other central is
// unaffected.
constexpr uint32_t kReleasedPeerWindowMs = 60000;
constexpr uint32_t kReleasedPeerSilenceMs = 3000;

constexpr bool releasedPeerSilenceDue(uint32_t nowMs, uint32_t releasedAtMs,
                                      bool samePeer, bool authWritten,
                                      uint32_t connectedAtMs) {
  return releasedAtMs != 0 && samePeer && !authWritten &&
         !due(nowMs, releasedAtMs, kReleasedPeerWindowMs) &&
         due(nowMs, connectedAtMs, kReleasedPeerSilenceMs);
}

} // namespace ownership_disconnect_policy
