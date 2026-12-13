#pragma once

#include "../ble_navigation/ble_link_snapshot.hpp"
#include <array>
#include <cstdint>

namespace music_bond {
using ble_link_snapshot::Link;
using ble_link_snapshot::Recipient;
using Owner = std::array<uint8_t, 16>;
enum class State : uint8_t { None, Active, Retiring };
enum class Action : uint8_t { Retire, Cancel, Erase };
enum class Result : uint8_t { Ok, Denied, Encrypted, StorageError };
enum class Proof : uint8_t { None, Restored, AwaitKeys, Reject };

struct EncEvent {
  uint16_t handle = ble_link_snapshot::kNoHandle;
  int status = -1;
  bool restore = false;
  bool bondedArg = false;
  bool connFound = false;
  bool connEncrypted = false;
  bool connBonded = false;
};

struct FinishState {
  bool connFound = false;
  bool connEncrypted = false;
  bool connBonded = false;
  uint64_t identity = 0;
};

struct FinishResult {
  bool current = false;
  bool accepted = false;
};

struct Record {
  State state = State::None;
  Owner owner{};
  uint64_t peer = 0;

  bool belongsTo(const Owner &current) const {
    return current != Owner{} && owner == current && peer && (peer >> 49) == 0 &&
           (state == State::Active || state == State::Retiring);
  }
};

struct Window {
  Recipient owner{};
  uint32_t openedMs = 0;
  static constexpr uint32_t durationMs = 30000;
  bool open() const { return owner.link.valid(); }
  bool matches(const Link &link, uint32_t now) const {
    return open() && link.role == ble_link_snapshot::Role::Owner &&
           owner.session && link.owns(owner) && now - openedMs < durationMs;
  }
};

// Storage writes are synchronous, single-record NVS commits. Key deletion
// always precedes saving None. A boot between them is reconciled by restore.
class Lifecycle {
public:
  State state() const { return record_.state; }
  uint64_t peer() const { return record_.peer; }
  const Window &pairing() const { return window_; }
  void close() { window_ = {}; }

  template <typename Store>
  bool restore(Store &store, const Owner &owner) {
    window_ = {};
    record_ = {};
    Record saved{};
    if (!store.load(saved)) return false;
    if (saved.belongsTo(owner) && store.hasKeys(saved.peer)) {
      if (!store.keepOnly(saved.peer)) return false;
      record_ = saved;
      return true;
    }
    return store.keepOnly(0) && store.save({});
  }

  bool begin(const Link &link, bool watchLeads, bool maintenance, uint32_t now) {
    if (watchLeads || maintenance || window_.open() || state() == State::Retiring ||
        !link.signedIn() || link.role != ble_link_snapshot::Role::Owner ||
        !link.connected || link.closing || link.media)
      return false;
    window_ = {link.recipient(), now};
    return true;
  }

  template <typename Store>
  bool complete(Store &store, const Link &link, const Owner &owner,
                uint64_t peer, uint32_t now) {
    const Record next{State::Active, owner, peer};
    if (!window_.matches(link, now) || !next.belongsTo(owner) ||
        !link.encrypted || !store.hasKeys(peer)) return false;
    close();
    if (!store.keepOnly(peer) || !store.save(next)) return false;
    record_ = next;
    return true;
  }

  bool proven(uint64_t peer, bool encrypted, bool restored) const {
    return encrypted && restored && peer && peer == record_.peer &&
           state() != State::None;
  }

  template <typename Store>
  Result change(Store &store, Action action, bool anyEncrypted) {
    if (window_.open()) return Result::Denied;
    Record next = record_;
    switch (action) {
    case Action::Retire:
      if (state() == State::None) return Result::Ok;
      next.state = State::Retiring;
      break;
    case Action::Cancel:
      if (state() != State::Retiring) return Result::Denied;
      next.state = State::Active;
      break;
    case Action::Erase:
      if (state() == State::None) return Result::Ok;
      if (state() != State::Retiring) return Result::Denied;
      if (anyEncrypted) return Result::Encrypted;
      if (!store.keepOnly(0)) return Result::StorageError;
      next = {};
      break;
    }
    if (!store.save(next)) return Result::StorageError;
    record_ = next;
    return Result::Ok;
  }
private:
  Record record_{};
  Window window_{};
};

class Admission {
public:
  template <typename Store>
  bool configure(Store &store, const Owner &owner, bool maintenance) {
    resetTransient();
    enabled_ = lifecycle_.restore(store, owner) && !maintenance;
    return enabled_;
  }

  bool enabled() const { return enabled_; }
  State state() const { return lifecycle_.state(); }
  uint64_t peer() const { return lifecycle_.peer(); }
  bool pairing() const { return lifecycle_.pairing().open(); }
  bool pending() const { return pending_.link.valid(); }
  Recipient pendingRecipient() const { return pending_; }

  bool begin(const Link &owner, bool watchLeads, uint32_t now) {
    if (!enabled_ || pending_.link.valid()) return false;
    return lifecycle_.begin(owner, watchLeads, false, now);
  }

  void cancel() {
    lifecycle_.close();
    allowOurWrite_ = false;
    allowPeerWrite_ = false;
  }

  bool expire(const Link &owner, uint32_t now) {
    if (!pairing() || lifecycle_.pairing().matches(owner, now)) return false;
    cancel();
    return true;
  }

  bool allowRepeatPairing(const Link &link, uint32_t now) const {
    return enabled_ && !pending_.link.valid() &&
           lifecycle_.pairing().matches(link, now);
  }

  // NimBLE-Arduino 1.4.3's ble_sm_key_exch_success updates conn->bhc_sec_state
  // (encrypted=1, bonded=!!(flags & BONDING)) before invoking ble_gap_enc_event
  // with restore=0 and bonded=0; res.bonded is only populated on restore.
  // Derive fresh bonding from the connection's actual sec_state instead of the
  // stripped callback argument.
  void enterEncEvent(const EncEvent &event) {
    allowOurWrite_ = false;
    allowPeerWrite_ = false;
    const bool ok = event.status == 0 && event.connFound && event.connEncrypted;
    encHandle_ = ok ? event.handle : ble_link_snapshot::kNoHandle;
    encRestored_ = ok && event.restore && event.connBonded;
    encFresh_ = ok && !event.restore && event.connBonded;
  }

  void exitEncEvent() {
    encHandle_ = ble_link_snapshot::kNoHandle;
    encRestored_ = false;
    encFresh_ = false;
  }

  template <typename Store>
  Proof observe(Store &store, const Link &link, bool encrypted,
                uint64_t identity, uint32_t now) {
    if (!encrypted) {
      if (lifecycle_.pairing().owner.link == link) cancel();
      return Proof::None;
    }
    if (link.handle != encHandle_) return Proof::Reject;
    if (lifecycle_.proven(identity, encrypted, encRestored_) &&
        store.hasKeys(identity))
      return Proof::Restored;
    if (encFresh_ && enabled_ && !pending_.link.valid() &&
        lifecycle_.pairing().matches(link, now)) {
      pending_ = link.recipient();
      allowOurWrite_ = true;
      allowPeerWrite_ = true;
      wroteOur_ = false;
      wrotePeer_ = false;
      ourPeer_ = 0;
      peerPeer_ = 0;
      writeError_ = false;
      return Proof::AwaitKeys;
    }
    // No new pairing on an unapproved link gets persisted or becomes media.
    return Proof::Reject;
  }

  template <typename Write>
  int writeOurSec(uint64_t peer, bool validValue, int authError, Write &&write) {
    if (!allowOurWrite_ || !validValue || !peer || (peer >> 49) != 0)
      return authError;
    allowOurWrite_ = false;
    const int rc = write();
    if (rc == 0) {
      wroteOur_ = true;
      ourPeer_ = peer;
    } else {
      writeError_ = true;
    }
    return rc;
  }

  template <typename Write>
  int writePeerSec(uint64_t peer, bool validValue, int authError, Write &&write) {
    if (!allowPeerWrite_ || !validValue || !peer || (peer >> 49) != 0)
      return authError;
    allowPeerWrite_ = false;
    if (wroteOur_ && ourPeer_ != peer) {
      writeError_ = true;
      return authError;
    }
    const int rc = write();
    if (rc == 0) {
      wrotePeer_ = true;
      peerPeer_ = peer;
    } else {
      writeError_ = true;
    }
    return rc;
  }

  template <typename Store>
  FinishResult finish(Store &store, Link &link, const FinishState &state,
                      const Owner &owner, uint32_t now) {
    allowOurWrite_ = false;
    allowPeerWrite_ = false;
    const auto candidate = pending_;
    pending_ = {};
    const bool keysPersisted = !writeError_ && wroteOur_ && wrotePeer_;
    const uint64_t persistedOur = ourPeer_;
    const uint64_t persistedPeer = peerPeer_;
    wroteOur_ = false;
    wrotePeer_ = false;
    ourPeer_ = 0;
    peerPeer_ = 0;
    writeError_ = false;
    const bool sameLink =
        candidate.link.valid() && link.connected && link == candidate.link;
    const bool sameSession = sameLink && link.owns(candidate);
    bool ok = false;
    // A failed key write or same-link session change still leaves an encrypted
    // transport. Publish that fact so the rejection path closes it instead of
    // treating it as idle.
    if (sameLink && state.connFound) link.encrypted = state.connEncrypted;
    if (keysPersisted && sameSession && state.connFound && link.encrypted &&
        state.connBonded && state.identity &&
        persistedOur == state.identity && persistedPeer == state.identity) {
      link.peerKey = state.identity;
      ok = lifecycle_.complete(store, link, owner, link.peerKey, now);
    }
    cancel();
    if (!ok) store.keepOnly(lifecycle_.peer());
    return {sameLink, ok};
  }

  template <typename Store>
  Result change(Store &store, Action action, bool anyEncrypted) {
    if (!enabled_ || pending_.link.valid()) return Result::Denied;
    return lifecycle_.change(store, action, anyEncrypted);
  }

  template <typename Store>
  void forget(Store &store) {
    cancel();
    wroteOur_ = false;
    wrotePeer_ = false;
    ourPeer_ = 0;
    peerPeer_ = 0;
    writeError_ = false;
    lifecycle_ = {};
    store.keepOnly(0);
    store.save({});
  }

private:
  void resetTransient() {
    lifecycle_.close();
    pending_ = {};
    encHandle_ = ble_link_snapshot::kNoHandle;
    encRestored_ = false;
    encFresh_ = false;
    allowOurWrite_ = false;
    allowPeerWrite_ = false;
    wroteOur_ = false;
    wrotePeer_ = false;
    ourPeer_ = 0;
    peerPeer_ = 0;
    writeError_ = false;
  }

  Lifecycle lifecycle_{};
  bool enabled_ = false;
  Recipient pending_{};
  uint16_t encHandle_ = ble_link_snapshot::kNoHandle;
  bool encRestored_ = false;
  bool encFresh_ = false;
  bool allowOurWrite_ = false;
  bool allowPeerWrite_ = false;
  bool wroteOur_ = false;
  bool wrotePeer_ = false;
  uint64_t ourPeer_ = 0;
  uint64_t peerPeer_ = 0;
  bool writeError_ = false;
};
} // namespace music_bond
