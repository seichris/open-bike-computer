#include "../../lib/ble_navigation/ble_connection_policy.hpp"
#include "../../lib/ble_navigation/ble_link_snapshot.hpp"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <vector>

using ble_link_snapshot::Link;
using ble_link_snapshot::Registry;
using ble_link_snapshot::Scope;
using ble_link_snapshot::terminateIfCurrent;

namespace {

struct Stack {
  std::vector<uint16_t> terminated;
  auto terminate() {
    return [this](uint16_t handle) { terminated.push_back(handle); };
  }
};

// process()'s unauthenticated deadline, decided on one snapshot.
bool deadlinePassed(const Link &link, uint32_t nowMs) {
  return link.connected && ble_connection_policy::unauthenticatedDeadlinePassed(
                               nowMs, link.windowStartMs, false);
}

void staleDeadlineCannotDropAReconnectThatReusedTheHandle() {
  Registry registry;
  Stack stack;
  registry.publishConnected(1, 0, 0xA);

  // process() reads the old link: its deadline has passed.
  const uint32_t nowMs = 13000;
  const Link stale = registry.current();
  assert(deadlinePassed(stale, nowMs));

  // Before process() disconnects, the host task ends that link and accepts a
  // new one from the same iPhone on the same handle number.
  registry.publishDisconnected(1);
  registry.publishConnected(1, 12990, 0xA);

  assert(!terminateIfCurrent(registry, stale, Scope::Window,
                             stack.terminate()));
  assert(!terminateIfCurrent(registry, stale, Scope::Link, stack.terminate()));
  assert(stack.terminated.empty());

  // The next pass sees the new link and its fresh window.
  const Link fresh = registry.current();
  assert(fresh.handle == 1 && fresh.generation != stale.generation);
  assert(!deadlinePassed(fresh, nowMs));
}

void staleDeadlineCannotDropANewHandle() {
  Registry registry;
  Stack stack;
  registry.publishConnected(1, 0, 0xA);
  const Link stale = registry.current();
  registry.publishDisconnected(1);
  registry.publishConnected(2, 12990, 0xB);
  assert(!terminateIfCurrent(registry, stale, Scope::Window,
                             stack.terminate()));
  assert(stack.terminated.empty());
}

void staleDeadlineAfterTheLinkEndedDoesNothing() {
  Registry registry;
  Stack stack;
  registry.publishConnected(1, 0, 0xA);
  const Link stale = registry.current();
  registry.publishDisconnected(1);
  assert(!terminateIfCurrent(registry, stale, Scope::Window,
                             stack.terminate()));
  assert(stack.terminated.empty());
  assert(!registry.current().connected);
}

void currentLinkIsDropped() {
  Registry registry;
  Stack stack;
  registry.publishConnected(3, 0, 0xA);
  const Link link = registry.current();
  assert(deadlinePassed(link, 13000));
  assert(terminateIfCurrent(registry, link, Scope::Window, stack.terminate()));
  assert(stack.terminated.size() == 1 && stack.terminated[0] == 3);
}

void pairingRestartRetiresTheOldDeadline() {
  Registry registry;
  Stack stack;
  registry.publishConnected(1, 0, 0xA);
  const Link beforePairing = registry.current();
  assert(deadlinePassed(beforePairing, 13000));
  registry.restartWindow(12990);
  assert(!terminateIfCurrent(registry, beforePairing, Scope::Window,
                             stack.terminate()));
  // An ownership disconnect asked for on this link still applies to it.
  assert(terminateIfCurrent(registry, beforePairing, Scope::Link,
                            stack.terminate()));
  assert(stack.terminated.size() == 1);
  assert(!deadlinePassed(registry.current(), 13000));
}

void signInRetiresTheOldDeadline() {
  Registry registry;
  Stack stack;
  registry.publishConnected(1, 0, 0xA);
  const Link beforeSignIn = registry.current();
  registry.noteSignedIn();
  assert(!terminateIfCurrent(registry, beforeSignIn, Scope::Window,
                             stack.terminate()));
  assert(stack.terminated.empty());
  // The window start is kept for a later session loss on the same link.
  assert(registry.current().windowStartMs == 0);
}

void lateDisconnectForAnOlderHandleKeepsTheCurrentLink() {
  Registry registry;
  registry.publishConnected(2, 100, 0xB);
  const Link link = registry.current();
  registry.publishDisconnected(1);
  assert(registry.isCurrent(link, Scope::Window));
}

void noLinkNeverMatches() {
  Registry registry;
  Stack stack;
  const Link none = registry.current();
  assert(!none.connected && none.generation == 0);
  assert(!terminateIfCurrent(registry, none, Scope::Link, stack.terminate()));
  registry.restartWindow(5);
  registry.noteSignedIn();
  assert(!registry.current().connected);
  assert(stack.terminated.empty());
}

void writerSelectionAndSessionResetStayScopedToActiveLink() {
  using ble_link_snapshot::Role;
  Registry registry;

  // Watch-only writer: owner slot is empty, writer is Watch.
  const auto watchOnly = registry.admit(4, 100, 0xAA, false);
  assert(watchOnly.valid());
  assert(registry.setSession(watchOnly, Role::Watch, 501, 101));
  registry.setWriter(watchOnly);
  assert(!registry.byRole(Role::Owner).connected);
  const Link activeWatch = registry.writer();
  assert(activeWatch == watchOnly && activeWatch.role == Role::Watch &&
         activeWatch.session == 501 && activeWatch.writer);

  // Two-link handoff: Owner joins, Watch remains writer until explicit handoff.
  registry.remove(watchOnly);
  const auto phone = registry.admit(1, 200, 0xBB, true);
  const auto watch = registry.admit(2, 201, 0xCC, true);
  assert(registry.setSession(phone, Role::Owner, 601, 202));
  assert(registry.setSession(watch, Role::Watch, 602, 203));
  registry.setWriter(watch);
  assert(registry.writer() == watch && !registry.byRole(Role::Owner).writer);
  assert(registry.writer().recipient() != registry.byRole(Role::Owner).recipient());

  // Handoff clears previous writer and assigns the new writer.
  registry.setWriter(phone);
  assert(registry.writer() == phone && !registry.find(watch).writer);

  // Changing or clearing a session clears stale writer status immediately.
  assert(registry.setSession(phone, Role::Owner, 603, 204));
  assert(!registry.writer().connected && !registry.find(phone).writer);
  registry.setWriter(phone);
  assert(registry.writer() == phone);
  assert(registry.setSession(phone, Role::Unknown, 0, 205));
  assert(!registry.writer().connected);

  // Unsigned-in or closing links cannot be selected as writer.
  registry.setWriter(phone);
  assert(!registry.writer().connected);
  assert(registry.setSession(phone, Role::Owner, 604, 206));
  registry.setWriter(phone);
  assert(registry.writer() == phone);
  assert(registry.update(phone, [](Link &slot) { slot.closing = true; }));
  assert(!registry.writer().connected);
  registry.setWriter(phone);
  assert(!registry.writer().connected);
}

} // namespace

int main() {
  {
    using ble_link_snapshot::Role;
    Registry links;
    const auto phone = links.admit(0, 10, 101, true);
    assert(!links.admit(1, 11, 102, false).valid());
    const auto watch = links.admit(1, 12, 102, true);
    assert(links.count() == 2 && !links.admit(2, 13, 103, true).valid());
    assert(links.setSession(phone, Role::Owner, 1001, 14));
    assert(links.setSession(watch, Role::Watch, 1002, 15));
    links.security(phone, true, true);
    const auto owner = links.byRole(Role::Owner);
    const auto ride = links.byRole(Role::Watch);
    auto receipt = owner.recipient();
    assert(links.owns(receipt) && links.media() == phone);
    assert(links.setSession(phone, Role::Unknown, 0, 16));
    assert(!links.owns(receipt));
    receipt.finalReceipt = true;
    assert(links.owns(receipt));
    assert(links.isCurrent(ride, Scope::Session) && links.owns(ride.recipient()));
    assert(links.remove(phone));
    assert(!links.owns(receipt));
    const auto replacement = links.admit(0, 17, 101, true);
    assert(replacement != phone && !links.owns(receipt));
    assert(!links.remove(phone) && !links.media().valid());
    assert(links.count() == 2 && links.byRole(Role::Watch) == watch);
  }
  staleDeadlineCannotDropAReconnectThatReusedTheHandle();
  staleDeadlineCannotDropANewHandle();
  staleDeadlineAfterTheLinkEndedDoesNothing();
  currentLinkIsDropped();
  pairingRestartRetiresTheOldDeadline();
  signInRetiresTheOldDeadline();
  lateDisconnectForAnOlderHandleKeepsTheCurrentLink();
  noLinkNeverMatches();
  writerSelectionAndSessionResetStayScopedToActiveLink();
  std::puts("ble link snapshot tests passed");
  return 0;
}
