#pragma once

#include "../ble_navigation/ble_link_snapshot.hpp"
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace music_bond {
using ble_link_snapshot::Link;
using ble_link_snapshot::Recipient;
using Owner = std::array<uint8_t, 16>;

constexpr size_t kMaxLegacyPeers = 3;
constexpr uint8_t kRecordVersionV2 = 2;
constexpr size_t kRecordV1Size = 24;
constexpr size_t kRecordV2Size = 47;

constexpr bool validPeer(uint64_t peer) {
  return peer != 0 && (peer >> 49) == 0;
}

enum class State : uint8_t {
  None = 0,
  Active = 1,
  Retiring = 2,
  Legacy = 3,
  LegacyRetiring = 4,
  Erasing = 5,
};
enum class Action : uint8_t { Retire, Cancel, Erase };
enum class Result : uint8_t { Ok, Denied, Encrypted, StorageError };
enum class Proof : uint8_t { None, Restored, LegacyRestored, AwaitKeys, Reject };
enum class LoadStatus : uint8_t { Found, FoundV1, NotFound, Error };

struct PeerSet {
  std::array<uint64_t, kMaxLegacyPeers> peers{};
  uint8_t count = 0;

  static PeerSet single(uint64_t peer) {
    PeerSet set{};
    if (validPeer(peer)) set.add(peer);
    return set;
  }

  bool empty() const { return count == 0; }

  bool contains(uint64_t peer) const {
    if (!validPeer(peer)) return false;
    for (size_t i = 0; i < count && i < peers.size(); ++i)
      if (peers[i] == peer) return true;
    return false;
  }

  bool add(uint64_t peer) {
    if (!validPeer(peer)) return false;
    if (contains(peer)) return true;
    if (static_cast<size_t>(count) >= peers.size()) return false;
    peers[count++] = peer;
    return true;
  }

  bool valid() const {
    if (static_cast<size_t>(count) > peers.size()) return false;
    for (size_t i = 0; i < count; ++i) {
      if (!validPeer(peers[i])) return false;
      for (size_t j = 0; j < i; ++j)
        if (peers[i] == peers[j]) return false;
    }
    for (size_t i = count; i < peers.size(); ++i)
      if (peers[i] != 0) return false;
    return true;
  }

  bool operator==(const PeerSet &other) const {
    return count == other.count && peers == other.peers;
  }
  bool operator!=(const PeerSet &other) const { return !(*this == other); }
};

struct StoreAddr {
  uint8_t type = 0;
  std::array<uint8_t, 6> val{};

  bool operator==(const StoreAddr &other) const {
    return type == other.type && val == other.val;
  }
  bool operator!=(const StoreAddr &other) const { return !(*this == other); }
  bool isAny() const {
    return type == 0 && val == std::array<uint8_t, 6>{};
  }
};

constexpr uint64_t peerKeyFromAddr(const StoreAddr &addr) {
  uint64_t value = uint64_t(addr.type & 1U) << 48;
  for (size_t i = 0; i < 6; ++i) value |= uint64_t(addr.val[i]) << (8 * i);
  return value;
}

constexpr StoreAddr addrFromPeerKey(uint64_t peer) {
  StoreAddr addr{};
  addr.type = static_cast<uint8_t>(peer >> 48);
  for (size_t i = 0; i < 6; ++i)
    addr.val[i] = static_cast<uint8_t>(peer >> (8 * i));
  return addr;
}

enum class StoreObject : uint8_t { OurSec, PeerSec, Cccd };

struct SecPresence {
  bool ltk = false;
  bool irk = false;
  bool csrk = false;
  bool any() const { return ltk || irk || csrk; }
};

enum class KeyReadResult : uint8_t { Found, NotFound, Error };

// Non-allocating peer-store operations shared between the NimBLE store and
// host tests. Deletion enumerates OUR_SEC, PEER_SEC, and CCCD into a fixed
// buffer before deleting so interrupted deletes cannot leak PEER_SEC/CCCD
// entries, and partial keys are never promoted to Legacy.
template <typename Backend, size_t MaxBonds, size_t MaxCccds>
class PeerStoreOps {
public:
  static_assert(MaxBonds <= kMaxLegacyPeers,
                "kMaxLegacyPeers must cover BLE_STORE_MAX_BONDS");
  static constexpr size_t kMaxEnumeratedPeers = MaxBonds * 2 + MaxCccds;

  explicit PeerStoreOps(Backend &backend) : backend_(backend) {}

  bool readKeys(uint64_t peer, bool &present) {
    present = false;
    if (!validPeer(peer)) return false;
    const StoreAddr addr = addrFromPeerKey(peer);
    SecPresence our{};
    const auto local = backend_.readSec(StoreObject::OurSec, addr, our);
    if (local == KeyReadResult::Error) return false;
    SecPresence remote{};
    const auto peerRes = backend_.readSec(StoreObject::PeerSec, addr, remote);
    if (peerRes == KeyReadResult::Error) return false;
    present = local == KeyReadResult::Found && our.ltk &&
              peerRes == KeyReadResult::Found && remote.any();
    return true;
  }

  bool hasKeys(uint64_t peer) {
    bool present = false;
    return readKeys(peer, present) && present;
  }

  bool listBondedPeers(PeerSet &out) {
    out = {};
    std::array<StoreAddr, MaxBonds> entries{};
    size_t count = 0;
    bool overflow = false;
    const bool ok = backend_.iteratePeers(
        StoreObject::OurSec, [&](const StoreAddr &addr) {
          for (size_t i = 0; i < count; ++i)
            if (entries[i] == addr) return true;
          if (count >= entries.size()) {
            overflow = true;
            return false;
          }
          entries[count++] = addr;
          return true;
        });
    if (!ok || overflow) return false;
    for (size_t i = 0; i < count; ++i) {
      if (entries[i].type > 1) continue;
      const uint64_t key = peerKeyFromAddr(entries[i]);
      if (!validPeer(key)) continue;
      bool present = false;
      if (!readKeys(key, present)) return false;
      if (present && !out.add(key)) return false;
    }
    return true;
  }

  bool keepOnly(const PeerSet &keep) {
    if (keep.empty()) return backend_.clearAll();
    std::array<StoreAddr, kMaxEnumeratedPeers> toDelete{};
    size_t deleteCount = 0;
    bool invalid = false;
    const StoreObject stores[] = {
        StoreObject::OurSec,
        StoreObject::PeerSec,
        StoreObject::Cccd,
    };
    for (StoreObject obj : stores) {
      const bool ok = backend_.iteratePeers(obj, [&](const StoreAddr &addr) {
        if (addr.isAny()) {
          invalid = true;
          return false;
        }
        if (addr.type <= 1 && keep.contains(peerKeyFromAddr(addr))) return true;
        for (size_t i = 0; i < deleteCount; ++i)
          if (toDelete[i] == addr) return true;
        if (deleteCount >= toDelete.size()) {
          invalid = true;
          return false;
        }
        toDelete[deleteCount++] = addr;
        return true;
      });
      if (!ok || invalid) return false;
    }
    for (size_t i = 0; i < deleteCount; ++i) {
      if (!backend_.deletePeer(toDelete[i])) return false;
    }
    return true;
  }

private:
  Backend &backend_;
};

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
  PeerSet legacyPeers{};

  static Record none() { return {}; }
  static Record erasing() {
    Record record{};
    record.state = State::Erasing;
    return record;
  }
  static Record active(const Owner &current, uint64_t activePeer) {
    Record record{};
    record.state = State::Active;
    record.owner = current;
    record.peer = activePeer;
    return record;
  }
  static Record legacy(const Owner &current, const PeerSet &peers) {
    Record record{};
    record.state = State::Legacy;
    record.owner = current;
    record.legacyPeers = peers;
    return record;
  }

  bool isActiveFamily() const {
    return state == State::Active || state == State::Retiring;
  }
  bool isLegacyFamily() const {
    return state == State::Legacy || state == State::LegacyRetiring;
  }
  bool isRetiring() const {
    return state == State::Retiring || state == State::LegacyRetiring;
  }

  bool valid() const {
    switch (state) {
    case State::None:
    case State::Erasing:
      return owner == Owner{} && peer == 0 && legacyPeers.count == 0 &&
             legacyPeers.valid();
    case State::Active:
    case State::Retiring:
      return owner != Owner{} && validPeer(peer) && legacyPeers.count == 0 &&
             legacyPeers.valid();
    case State::Legacy:
    case State::LegacyRetiring:
      return owner != Owner{} && peer == 0 && legacyPeers.count > 0 &&
             legacyPeers.valid();
    }
    return false;
  }

  bool activeFor(const Owner &current) const {
    return current != Owner{} && owner == current && validPeer(peer) &&
           legacyPeers.count == 0 && isActiveFamily();
  }
  bool legacyFor(const Owner &current) const {
    return current != Owner{} && owner == current && peer == 0 &&
           legacyPeers.count > 0 && legacyPeers.valid() && isLegacyFamily();
  }
  bool belongsTo(const Owner &current) const { return activeFor(current); }

  PeerSet retainedPeers() const {
    if (isActiveFamily()) return PeerSet::single(peer);
    if (isLegacyFamily()) return legacyPeers;
    return {};
  }
};

inline uint64_t readPeer7(const uint8_t *src) {
  uint64_t value = 0;
  for (size_t i = 0; i < 7; ++i)
    value |= static_cast<uint64_t>(src[i]) << (8 * i);
  return value;
}

inline void writePeer7(uint8_t *dst, uint64_t value) {
  for (size_t i = 0; i < 7; ++i)
    dst[i] = static_cast<uint8_t>(value >> (8 * i));
}

inline bool decodeV1(const uint8_t *data, size_t len, Record &out) {
  if (!data || len != kRecordV1Size) return false;
  if (data[0] > static_cast<uint8_t>(State::Retiring)) return false;
  Record candidate{};
  candidate.state = static_cast<State>(data[0]);
  std::memcpy(candidate.owner.data(), data + 1, candidate.owner.size());
  candidate.peer = readPeer7(data + 17);
  if (!candidate.valid()) return false;
  out = candidate;
  return true;
}

inline bool encodeV2(const Record &record,
                     std::array<uint8_t, kRecordV2Size> &out) {
  if (!record.valid()) return false;
  out.fill(0);
  out[0] = kRecordVersionV2;
  out[1] = static_cast<uint8_t>(record.state);
  std::memcpy(out.data() + 2, record.owner.data(), record.owner.size());
  writePeer7(out.data() + 18, record.peer);
  out[25] = record.legacyPeers.count;
  for (size_t i = 0; i < kMaxLegacyPeers; ++i)
    writePeer7(out.data() + 26 + 7 * i, record.legacyPeers.peers[i]);
  return true;
}

inline bool decodeV2(const uint8_t *data, size_t len, Record &out) {
  if (!data || len != kRecordV2Size || data[0] != kRecordVersionV2)
    return false;
  if (data[1] > static_cast<uint8_t>(State::Erasing)) return false;
  if (data[25] > kMaxLegacyPeers) return false;
  Record candidate{};
  candidate.state = static_cast<State>(data[1]);
  std::memcpy(candidate.owner.data(), data + 2, candidate.owner.size());
  candidate.peer = readPeer7(data + 18);
  candidate.legacyPeers.count = data[25];
  for (size_t i = 0; i < kMaxLegacyPeers; ++i)
    candidate.legacyPeers.peers[i] = readPeer7(data + 26 + 7 * i);
  if (!candidate.valid()) return false;
  out = candidate;
  return true;
}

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

// Storage writes are synchronous, single-record versioned NVS commits.
// Erasure persists Erasing before deleting keys and always persists explicit
// None afterward so a reboot never resurrects removed bonds as Legacy.
class Lifecycle {
public:
  State state() const { return record_.state; }
  uint64_t peer() const { return record_.peer; }
  const PeerSet &legacyPeers() const { return record_.legacyPeers; }
  uint8_t legacyCount() const { return record_.legacyPeers.count; }
  bool legacyContains(uint64_t peer) const {
    return record_.isLegacyFamily() && record_.legacyPeers.contains(peer);
  }
  PeerSet retainedPeers() const { return record_.retainedPeers(); }
  const Window &pairing() const { return window_; }
  void close() { window_ = {}; }

  template <typename Store>
  bool restore(Store &store, const Owner &owner) {
    window_ = {};
    record_ = {};
    Record saved{};
    const LoadStatus status = store.load(saved);
    if (status == LoadStatus::Error) return false;
    if (status == LoadStatus::NotFound) {
      PeerSet existing{};
      if (!store.listBondedPeers(existing)) return false;
      if (owner != Owner{} && !existing.empty()) {
        const Record legacy = Record::legacy(owner, existing);
        if (!store.save(legacy)) return false;
        if (!store.keepOnly(existing)) return false;
        record_ = legacy;
        return true;
      }
      if (!existing.empty() && !store.save(Record::erasing())) return false;
      return store.keepOnly({}) && store.save(Record::none());
    }
    const bool fromV1 = status == LoadStatus::FoundV1;
    switch (saved.state) {
    case State::None:
      if (!store.keepOnly({})) return false;
      if (fromV1 && !store.save(Record::none())) return false;
      return true;
    case State::Erasing:
      return store.keepOnly({}) && store.save(Record::none());
    case State::Active:
    case State::Retiring: {
      bool present = false;
      if (saved.activeFor(owner) && !store.readKeys(saved.peer, present))
        return false;
      if (present) {
        if (fromV1 && !store.save(saved)) return false;
        if (!store.keepOnly(PeerSet::single(saved.peer))) return false;
        record_ = saved;
        return true;
      }
      if (!store.save(Record::erasing())) return false;
      return store.keepOnly({}) && store.save(Record::none());
    }
    case State::Legacy:
    case State::LegacyRetiring:
      if (saved.legacyFor(owner)) {
        bool anyKeys = false;
        for (uint8_t i = 0; i < saved.legacyPeers.count; ++i) {
          bool present = false;
          if (!store.readKeys(saved.legacyPeers.peers[i], present)) return false;
          anyKeys |= present;
        }
        if (anyKeys) {
          if (!store.keepOnly(saved.legacyPeers)) return false;
          record_ = saved;
          return true;
        }
      }
      if (!store.save(Record::erasing())) return false;
      return store.keepOnly({}) && store.save(Record::none());
    }
    return false;
  }

  bool begin(const Link &link, bool watchLeads, bool maintenance, uint32_t now) {
    if (watchLeads || maintenance || window_.open() || record_.isRetiring() ||
        state() == State::Erasing ||
        (state() == State::Legacy && record_.legacyPeers.count > 1) ||
        !link.signedIn() || link.role != ble_link_snapshot::Role::Owner ||
        !link.connected || link.closing || link.media)
      return false;
    window_ = {link.recipient(), now};
    return true;
  }

  template <typename Store>
  bool promote(Store &store, const Link &link, const Owner &owner,
               bool watchLeads, bool maintenance) {
    if (watchLeads || maintenance || window_.open() ||
        state() != State::Legacy || record_.legacyPeers.count != 1 ||
        !record_.legacyFor(owner) || !link.signedIn() ||
        link.role != ble_link_snapshot::Role::Owner || !link.connected ||
        link.closing || link.media || !link.encrypted || !link.legacyBond ||
        link.peerKey != record_.legacyPeers.peers[0] ||
        !store.hasKeys(link.peerKey))
      return false;
    const Record next = Record::active(owner, link.peerKey);
    // Single-peer Legacy already retains only link.peerKey; clean stray entries
    // before persisting Active so a keepOnly() failure never desyncs RAM/flash
    // from the live owner link.
    if (!store.keepOnly(PeerSet::single(link.peerKey))) return false;
    if (!store.save(next)) return false;
    record_ = next;
    return true;
  }

  template <typename Store>
  bool complete(Store &store, const Link &link, const Owner &owner,
                uint64_t peer, uint32_t now) {
    const Record next = Record::active(owner, peer);
    if (!window_.matches(link, now) || !next.activeFor(owner) ||
        !link.encrypted || !store.hasKeys(peer))
      return false;
    close();
    if (!store.save(next)) return false;
    record_ = next;
    return store.keepOnly(PeerSet::single(peer));
  }

  bool proven(uint64_t peer, bool encrypted, bool restored) const {
    return encrypted && restored && validPeer(peer) && peer == record_.peer &&
           record_.isActiveFamily();
  }

  bool legacyProven(uint64_t peer, bool encrypted, bool restored) const {
    return encrypted && restored && validPeer(peer) &&
           record_.isLegacyFamily() && record_.legacyPeers.contains(peer);
  }

  template <typename Store>
  Result change(Store &store, Action action, bool anyEncrypted) {
    if (window_.open()) return Result::Denied;
    Record next = record_;
    switch (action) {
    case Action::Retire:
      if (state() == State::None) return Result::Ok;
      if (state() == State::Erasing) return Result::Denied;
      next.state = record_.isLegacyFamily() ? State::LegacyRetiring
                                            : State::Retiring;
      break;
    case Action::Cancel:
      if (state() == State::Retiring) {
        next.state = State::Active;
      } else if (state() == State::LegacyRetiring) {
        next.state = State::Legacy;
      } else {
        return Result::Denied;
      }
      break;
    case Action::Erase:
      if (state() == State::None) return Result::Ok;
      if (!record_.isRetiring() && state() != State::Erasing)
        return Result::Denied;
      if (anyEncrypted) return Result::Encrypted;
      if (state() != State::Erasing) {
        const Record erasing = Record::erasing();
        if (!store.save(erasing)) return Result::StorageError;
        record_ = erasing;
      }
      if (!store.keepOnly({})) return Result::StorageError;
      if (!store.save(Record::none())) return Result::StorageError;
      record_ = {};
      return Result::Ok;
    }
    if (!store.save(next)) return Result::StorageError;
    record_ = next;
    return Result::Ok;
  }

  template <typename Store>
  void forget(Store &store) {
    window_ = {};
    const Record erasing = Record::erasing();
    const bool savedErasing = store.save(erasing);
    record_ = savedErasing ? erasing : Record::none();
    if (store.keepOnly({}) && store.save(Record::none())) record_ = {};
  }

private:
  Record record_{};
  Window window_{};
};

class Admission {
public:
  void disable() {
    resetTransient();
    lifecycle_ = {};
    enabled_ = false;
  }

  template <typename Store>
  bool configure(Store &store, const Owner &owner, bool maintenance) {
    resetTransient();
    enabled_ = lifecycle_.restore(store, owner) && !maintenance;
    return enabled_;
  }

  template <typename Store>
  bool configure(Store &store, bool ownershipValid, const Owner &owner,
                 bool maintenance) {
    if (!ownershipValid) {
      disable();
      return false;
    }
    return configure(store, owner, maintenance);
  }

  bool enabled() const { return enabled_; }
  State state() const { return lifecycle_.state(); }
  uint64_t peer() const { return lifecycle_.peer(); }
  const PeerSet &legacyPeers() const { return lifecycle_.legacyPeers(); }
  bool pairing() const { return lifecycle_.pairing().open(); }
  bool pending() const { return pending_.link.valid(); }
  Recipient pendingRecipient() const { return pending_; }

  bool canPair(const Link &owner) const {
    if (!enabled_ || pending_.link.valid() || !owner.signedIn() ||
        owner.role != ble_link_snapshot::Role::Owner || !owner.connected ||
        owner.closing || owner.media)
      return false;
    const auto s = lifecycle_.state();
    if (s == State::Retiring || s == State::LegacyRetiring ||
        s == State::Erasing)
      return false;
    if (s == State::Legacy) {
      if (lifecycle_.legacyCount() != 1) return false;
      if (owner.encrypted) {
        return owner.legacyBond && hasLegacyProof(owner, owner.peerKey) &&
               lifecycle_.legacyContains(owner.peerKey);
      }
      return true;
    }
    if (s == State::Active && owner.encrypted) return false;
    return true;
  }

  bool begin(const Link &owner, bool watchLeads, uint32_t now) {
    if (!enabled_ || pending_.link.valid()) return false;
    return lifecycle_.begin(owner, watchLeads, false, now);
  }

  template <typename Store>
  bool promoteLegacy(Store &store, const Link &ownerLink, const Owner &owner,
                     bool watchLeads) {
    if (!enabled_ || pending_.link.valid() ||
        !hasLegacyProof(ownerLink, ownerLink.peerKey))
      return false;
    const bool ok = lifecycle_.promote(store, ownerLink, owner, watchLeads, false);
    if (lifecycle_.state() == State::Active) legacyProofs_ = {};
    return ok;
  }

  bool linkClosed(ble_link_snapshot::Key link) {
    clearLegacyProof(link);
    if (lifecycle_.pairing().owner.link == link) {
      cancel();
      return true;
    }
    return false;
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
                uint64_t identity, uint32_t now, bool ownershipValid = true) {
    if (!ownershipValid) disable();
    if (!encrypted) {
      clearLegacyProof(link);
      if (lifecycle_.pairing().owner.link == link) cancel();
      return Proof::None;
    }
    if (link.handle != encHandle_) return Proof::Reject;
    if (lifecycle_.proven(identity, encrypted, encRestored_) &&
        store.hasKeys(identity)) {
      clearLegacyProof(link);
      if (lifecycle_.pairing().owner.link == link) cancel();
      return Proof::Restored;
    }
    if (lifecycle_.legacyProven(identity, encrypted, encRestored_) &&
        store.hasKeys(identity)) {
      recordLegacyProof(link, identity);
      if (lifecycle_.pairing().owner.link == link) cancel();
      return Proof::LegacyRestored;
    }
    clearLegacyProof(link);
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
    if (!allowOurWrite_ || !validValue || !validPeer(peer)) return authError;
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
    if (!allowPeerWrite_ || !validValue || !validPeer(peer)) return authError;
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
    if (enabled_ && keysPersisted && sameSession && state.connFound &&
        link.encrypted && state.connBonded && state.identity &&
        persistedOur == state.identity && persistedPeer == state.identity) {
      link.peerKey = state.identity;
      ok = lifecycle_.complete(store, link, owner, link.peerKey, now);
    }
    if (lifecycle_.state() != State::Legacy &&
        lifecycle_.state() != State::LegacyRetiring)
      legacyProofs_ = {};
    cancel();
    if (!ok && enabled_) store.keepOnly(lifecycle_.retainedPeers());
    return {sameLink, ok};
  }

  template <typename Store>
  Result change(Store &store, Action action, bool anyEncrypted) {
    if (!enabled_ || pending_.link.valid()) return Result::Denied;
    const Result result = lifecycle_.change(store, action, anyEncrypted);
    if (lifecycle_.state() != State::Legacy &&
        lifecycle_.state() != State::LegacyRetiring)
      legacyProofs_ = {};
    return result;
  }

  template <typename Store>
  void forget(Store &store) {
    cancel();
    wroteOur_ = false;
    wrotePeer_ = false;
    ourPeer_ = 0;
    peerPeer_ = 0;
    writeError_ = false;
    legacyProofs_ = {};
    lifecycle_.forget(store);
  }

private:
  struct LegacyProof {
    ble_link_snapshot::Key link{};
    uint64_t peer = 0;
  };

  void recordLegacyProof(const Link &link, uint64_t identity) {
    clearLegacyProof(link);
    for (auto &entry : legacyProofs_) {
      if (!entry.link.valid() || entry.link.handle == link.handle) {
        entry = {link, identity};
        return;
      }
    }
  }

  void clearLegacyProof(ble_link_snapshot::Key link) {
    for (auto &entry : legacyProofs_) {
      if (entry.link == link) entry = {};
    }
  }

  bool hasLegacyProof(const Link &link, uint64_t identity) const {
    if (!link.valid() || !validPeer(identity)) return false;
    for (const auto &entry : legacyProofs_) {
      if (entry.link == link && entry.peer == identity) return true;
    }
    return false;
  }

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
    legacyProofs_ = {};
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
  std::array<LegacyProof, ble_link_snapshot::kMaxLinks> legacyProofs_{};
};
} // namespace music_bond
