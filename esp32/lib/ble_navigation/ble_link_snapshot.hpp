#pragma once

#include <cstdint>

// One coherent record of the current BLE link, for the deadline teardowns in
// BLENavigationServer::process().
//
// process() runs on the UI task while NimBLE's connect and disconnect
// callbacks run on the host task. Reading the window start, the connected
// flag and the connection handle one at a time let a callback publish a new
// link between those reads: a stale deadline could then drop a legitimate
// reconnect at once, even one that reused the same handle number.
//
// Callers hold one lock around every Registry call. A deadline is decided on a
// Link copied out under that lock, and the teardown re-takes the lock and
// disconnects only if that Link is still current: the same link generation
// (a new connection always gets a new one, whatever its handle) and, for the
// unauthenticated deadlines, the same window epoch (a pairing restarts the
// window and a sign-in ends it, both after the deadline was read).
namespace ble_link_snapshot {

constexpr uint16_t kNoHandle = 0xFFFF;

struct Link {
  bool connected = false;
  uint32_t generation = 0;
  uint16_t handle = kNoHandle;
  uint32_t windowEpoch = 0;
  uint32_t windowStartMs = 0;
  uint64_t peerKey = 0;
};

enum class Scope : uint8_t {
  // The link itself: an ownership disconnect asked for on this link.
  Link,
  // The link and its unauthenticated window: the sign-in deadlines.
  Window,
};

class Registry {
public:
  void publishConnected(uint16_t handle, uint32_t windowStartMs,
                        uint64_t peerKey) {
    current_.connected = true;
    current_.generation = nextGeneration();
    current_.handle = handle;
    current_.windowEpoch = ++windowEpoch_;
    current_.windowStartMs = windowStartMs;
    current_.peerKey = peerKey;
  }

  // Called with the handle the stack reported, so a late callback for an
  // older link cannot clear the current one.
  void publishDisconnected(uint16_t handle) {
    if (!current_.connected || current_.handle != handle) return;
    current_.connected = false;
    current_.generation = nextGeneration();
    current_.handle = kNoHandle;
    current_.windowEpoch = ++windowEpoch_;
  }

  void restartWindow(uint32_t windowStartMs) {
    if (!current_.connected) return;
    current_.windowEpoch = ++windowEpoch_;
    current_.windowStartMs = windowStartMs;
  }

  // A sign-in keeps the window start (a later session loss on the same link
  // still meets the old deadline) but retires every deadline read before it.
  void noteSignedIn() {
    if (!current_.connected) return;
    current_.windowEpoch = ++windowEpoch_;
  }

  Link current() const { return current_; }

  bool isCurrent(const Link &snapshot, Scope scope) const {
    if (!snapshot.connected || !current_.connected ||
        snapshot.generation != current_.generation ||
        snapshot.handle != current_.handle) {
      return false;
    }
    return scope == Scope::Link || snapshot.windowEpoch == current_.windowEpoch;
  }

private:
  // Zero is never a live generation, so a default Link never matches.
  uint32_t nextGeneration() {
    if (++generation_ == 0) ++generation_;
    return generation_;
  }

  Link current_;
  uint32_t generation_ = 0;
  uint32_t windowEpoch_ = 0;
};

// Disconnects `snapshot`'s handle only while it is still the current link in
// `scope`; `terminate` runs inside the caller's lock, so no callback can
// publish another link between the check and the disconnect.
template <typename Terminate>
bool terminateIfCurrent(const Registry &registry, const Link &snapshot,
                        Scope scope, Terminate terminate) {
  if (!registry.isCurrent(snapshot, scope)) return false;
  terminate(snapshot.handle);
  return true;
}

} // namespace ble_link_snapshot
