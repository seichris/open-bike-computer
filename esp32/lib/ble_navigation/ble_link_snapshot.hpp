#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

// The BLE host owns connect/disconnect events. The UI task copies a slot
// under the registry lock and validates the copy again before acting.
// Never hold this lock across cryptography, storage or a callback to the UI.
namespace ble_link_snapshot {

constexpr uint16_t kNoHandle = 0xffff;
constexpr size_t kMaxLinks = 2;

struct Key {
  uint16_t handle = kNoHandle;
  uint32_t generation = 0;

  constexpr bool valid() const { return handle != kNoHandle && generation != 0; }
  constexpr bool operator==(Key b) const {
    return handle == b.handle && generation == b.generation;
  }
  constexpr bool operator!=(Key b) const { return !(*this == b); }
};

enum class Role : uint8_t { Unknown, Owner, Watch };
enum class Scope : uint8_t { Link, Window, Session };

struct Recipient {
  Key link{};
  uint64_t session = 0;
  // Zero is permitted for a pre-authentication response. A receipt is
  // already sealed for the former owner when deregistration clears its keys.
  bool finalReceipt = false;

  constexpr bool operator==(Recipient b) const {
    return link == b.link && session == b.session &&
           finalReceipt == b.finalReceipt;
  }
  constexpr bool operator!=(Recipient b) const { return !(*this == b); }
};

struct Link : Key {
  bool connected = false;
  uint32_t windowEpoch = 0;
  uint32_t windowStartMs = 0;
  uint64_t peerKey = 0;
  uint64_t session = 0;
  Role role = Role::Unknown;
  bool encrypted = false;
  bool media = false;
  bool bondProven = false;
  bool legacyBond = false;
  bool writer = false;
  bool closing = false;
  uint16_t mtu = 23;
  uint16_t subscriptions = 0;
  uint16_t interval = 0;
  uint16_t latency = 0;
  uint16_t supervisionTimeout = 0;
  uint8_t slot = 0;
  uint8_t clientVersion = 0;
  uint32_t closeAt = 0;
  uint32_t startMs = 0;
  uint8_t localCause = 0;
  bool terminating = false;

  Recipient recipient() const { return {*this, session, false}; }
  bool signedIn() const { return session != 0; }
  bool owns(Recipient r) const {
    return connected && *this == r.link &&
           (r.finalReceipt || (!closing && session == r.session));
  }
};

class Registry {
public:
  using Slots = std::array<Link, kMaxLinks>;

  // Repeated callbacks for one physical connection do not start a new
  // generation. A rejected admission never touches the first slot.
  Link admit(uint16_t handle, uint32_t now, uint64_t peer, bool allowSecond) {
    if (handle == kNoHandle) return {};
    const auto existing = find(handle);
    if (existing.connected) return existing;
    if (!allowSecond && count() != 0) return {};
    for (uint8_t i = 0; i < slots_.size(); ++i) {
      auto &slot = slots_[i];
      if (slot.connected) continue;
      slot = {};
      slot.slot = i;
      slot.connected = true;
      slot.handle = handle;
      slot.generation = advance(generation_);
      slot.windowEpoch = advance(epoch_);
      slot.windowStartMs = now;
      slot.startMs = now;
      slot.peerKey = peer;
      return slot;
    }
    return {};
  }

  Link find(uint16_t handle) const {
    for (const auto &s : slots_)
      if (s.connected && s.handle == handle) return s;
    return {};
  }
  Link find(Key key) const {
    const auto slot = find(key.handle);
    return slot == key ? slot : Link{};
  }
  Link byRole(Role role) const {
    for (const auto &s : slots_)
      if (s.connected && !s.closing && s.role == role) return s;
    return {};
  }
  Link writer() const {
    for (const auto &s : slots_)
      if (s.connected && !s.closing && s.signedIn() && s.writer) return s;
    return {};
  }
  Link media() const {
    for (const auto &s : slots_)
      if (s.connected && !s.closing && s.media && s.encrypted) return s;
    return {};
  }
  const Slots &slots() const { return slots_; }
  uint8_t count() const {
    return static_cast<uint8_t>(slots_[0].connected + slots_[1].connected);
  }
  bool owns(Recipient recipient) const {
    return find(recipient.link).owns(recipient);
  }
  bool isCurrent(const Link &snapshot, Scope scope) const {
    if (!snapshot.connected) return false;
    const Link now = find(snapshot);
    return now.connected &&
           (scope != Scope::Window || now.windowEpoch == snapshot.windowEpoch) &&
           (scope != Scope::Session || now.session == snapshot.session);
  }

  template <typename F> bool update(Key key, F change) {
    for (auto &slot : slots_) {
      if (!slot.connected || slot != key) continue;
      change(slot);
      return true;
    }
    return false;
  }
  bool remove(Key key) {
    return update(key, [](Link &slot) { slot = {}; });
  }
  bool setSession(Key key, Role role, uint64_t session, uint32_t now) {
    if ((role == Role::Unknown) != (session == 0)) return false;
    return update(key, [&](Link &s) {
      s.windowEpoch = advance(epoch_);
      s.windowStartMs = now;
      s.session = session;
      s.role = role;
      s.writer = false;
      s.clientVersion = 0;
    });
  }
  void setWriter(Key key) {
    for (auto &s : slots_)
      if (s.connected) s.writer = s.signedIn() && !s.closing && s == key;
  }
  void restartWindow(Key key, uint32_t start) {
    update(key, [&](Link &s) {
      s.windowEpoch = advance(epoch_);
      s.windowStartMs = start;
    });
  }
  void security(Key key, bool encrypted, bool media) {
    update(key, [&](Link &s) {
      s.encrypted = encrypted;
      s.media = encrypted && media;
      s.windowEpoch = advance(epoch_);
    });
  }

  // Single-link convenience methods for existing serial applications.
  Link current() const {
    return slots_[0].connected ? slots_[0] : slots_[1];
  }
  void publishConnected(uint16_t handle, uint32_t now, uint64_t peer) {
    if (current().connected) remove(current());
    admit(handle, now, peer, false);
  }
  void publishDisconnected(uint16_t handle) { remove(find(handle)); }
  void restartWindow(uint32_t start) { restartWindow(current(), start); }
  void noteSignedIn() {
    update(current(), [&](Link &slot) { slot.windowEpoch = advance(epoch_); });
  }

private:
  static uint32_t advance(uint32_t &n) {
    if (++n == 0) ++n;
    return n;
  }
  Slots slots_{};
  uint32_t generation_ = 0;
  uint32_t epoch_ = 0;
};

template <typename Terminate>
bool terminateIfCurrent(const Registry &registry, const Link &snapshot,
                        Scope scope, Terminate terminate) {
  if (!registry.isCurrent(snapshot, scope)) return false;
  terminate(snapshot.handle);
  return true;
}

} // namespace ble_link_snapshot
