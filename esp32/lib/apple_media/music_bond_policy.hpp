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
} // namespace music_bond
