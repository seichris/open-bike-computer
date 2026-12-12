#include "music_bond.hpp"
#if defined(BICINO_MEDIA_HOOKS) && !APPLE_MEDIA_CLIENT_ENABLED
// Compiling a diagnostic profile with the one-link rollback switch.
#include <NimBLEDevice.h>
extern "C" {
void __real_ble_gap_enc_event(uint16_t, int, int, int);
void __wrap_ble_gap_enc_event(uint16_t h, int s, int r, int b) {
  __real_ble_gap_enc_event(h, s, r, b);
}
int __wrap_ble_gap_repeat_pairing_event(const ble_gap_repeat_pairing *) {
  return BLE_GAP_REPEAT_PAIRING_IGNORE;
}
int __wrap_ble_store_write_our_sec(const ble_store_value_sec *) { return BLE_HS_EAUTHEN; }
int __wrap_ble_store_write_peer_sec(const ble_store_value_sec *) { return BLE_HS_EAUTHEN; }
}
#endif
#if APPLE_MEDIA_CLIENT_ENABLED
#include <Arduino.h>
#include <NimBLEDevice.h>
#include <Preferences.h>
#include <nimble/porting/nimble/include/nimble/nimble_port.h>
#include <cstring>
#endif

namespace music_bond {
#if APPLE_MEDIA_CLIENT_ENABLED
namespace {

constexpr const char *kOwnerNamespace = "bleOwner";
constexpr const char *kRecordKey = "amsBondV1";

uint64_t addressKey(const ble_addr_t &address) {
  uint64_t value = uint64_t(address.type & 1U) << 48;
  for (size_t i = 0; i < 6; ++i) value |= uint64_t(address.val[i]) << (8 * i);
  return value;
}

Owner readOwner() {
  Owner result{};
  Preferences p;
  if (p.begin(kOwnerNamespace, true)) {
    if (p.getBytes("ownerId", result.data(), result.size()) != result.size())
      result = {};
    p.end();
  }
  return result;
}

struct Store {
  // Store the state, owner ID and normalized identity address together. No
  // session material or Bluetooth keys are duplicated outside NimBLE.
  using Bytes = std::array<uint8_t, 24>;
  bool load(Record &out) {
    Preferences p;
    if (!p.begin(kOwnerNamespace, false)) return false;
    Bytes bytes{};
    const bool ok = !p.isKey(kRecordKey) ||
        (p.getBytesLength(kRecordKey) == bytes.size() &&
         p.getBytes(kRecordKey, bytes.data(), bytes.size()) == bytes.size());
    p.end();
    if (!ok) return false;
    out.state = static_cast<State>(bytes[0]);
    std::memcpy(out.owner.data(), bytes.data() + 1, out.owner.size());
    for (size_t i = 0; i < 7; ++i) out.peer |= uint64_t(bytes[17 + i]) << (8 * i);
    return true;
  }

  bool save(const Record &record) {
    Preferences p;
    if (!p.begin(kOwnerNamespace, false)) return false;
    bool ok = true;
    if (record.state == State::None) {
      ok = !p.isKey(kRecordKey) || p.remove(kRecordKey);
    } else {
      Bytes bytes{};
      bytes[0] = static_cast<uint8_t>(record.state);
      std::memcpy(bytes.data() + 1, record.owner.data(), record.owner.size());
      for (size_t i = 0; i < 7; ++i)
        bytes[17 + i] = static_cast<uint8_t>(record.peer >> (8 * i));
      ok = p.putBytes(kRecordKey, bytes.data(), bytes.size()) == bytes.size();
    }
    p.end();
    return ok;
  }

  bool hasKeys(uint64_t peer) {
    ble_store_key_sec key{};
    key.peer_addr.type = static_cast<uint8_t>(peer >> 48);
    for (size_t i = 0; i < 6; ++i)
      key.peer_addr.val[i] = static_cast<uint8_t>(peer >> (8 * i));
    ble_store_value_sec entry{};
    return (ble_store_read_our_sec(&key, &entry) == 0 && entry.ltk_present) ||
           (ble_store_read_peer_sec(&key, &entry) == 0 && entry.ltk_present);
  }

  bool keepOnly(uint64_t peer) {
    ble_addr_t entries[MYNEWT_VAL(BLE_STORE_MAX_BONDS)]{};
    int count = 0;
    if (ble_store_util_bonded_peers(entries, &count, MYNEWT_VAL(BLE_STORE_MAX_BONDS)))
      return false;
    for (int i = 0; i < count; ++i)
      if (addressKey(entries[i]) != peer && ble_store_util_delete_peer(&entries[i]))
        return false;
    return true;
  }
};

Lifecycle lifecycle;
Store store;
bool enabled = false;
Resolve resolveLink = nullptr;
Commit commitProof = nullptr;
ble_npl_event finishEvent;
Recipient pending{};
bool pendingWrite = false;
bool pendingError = false;
bool restored = false;
bool fresh = false;

void allowBonding(bool allow) {
  ble_hs_cfg.sm_bonding = allow ? 1 : 0;
  ble_hs_cfg.sm_sc = allow ? 1 : 0;
}

void finish(ble_npl_event *) {
  // In NimBLE-Arduino 1.4.3 SM emits ENC_CHANGE before resolving the final
  // identity and persisting keys. Re-read both on the next host event.
  pendingWrite = false;
  const auto candidate = pending;
  pending = {};
  auto link = resolveLink(candidate.link.handle);
  ble_gap_conn_desc desc{};
  const bool current = link.owns(candidate);
  bool ok = false;
  if (!pendingError && current && ble_gap_conn_find(link.handle, &desc) == 0 &&
      desc.sec_state.encrypted && desc.sec_state.bonded) {
    link.encrypted = true;
    link.peerKey = addressKey(desc.peer_id_addr);
    ok = lifecycle.complete(store, link, readOwner(), link.peerKey, millis());
  }
  cancel();
  if (!ok) store.keepOnly(lifecycle.peer());
  if (current) commitProof(link, ok);
}
} // namespace

void configure(Resolve resolve, Commit commit, bool maintenance) {
  resolveLink = resolve;
  commitProof = commit;
  ble_npl_event_init(&finishEvent, finish, nullptr);
  allowBonding(false);
  enabled = lifecycle.restore(store, readOwner()) && !maintenance;
}

bool request(const Link &owner, bool watchLeads) {
  if (!enabled || pending.link.valid() ||
      !lifecycle.begin(owner, watchLeads, false, millis())) return false;
  allowBonding(true);
  if (ble_gap_security_initiate(owner.handle) == 0) return true;
  cancel();
  return false;
}

void cancel() {
  allowBonding(false);
  lifecycle.close();
  pendingWrite = false;
}

void expire(const Link &owner) {
  if (pairing() && !lifecycle.pairing().matches(owner, millis())) cancel();
}

Proof observe(const Link &link, bool encrypted, uint64_t identity) {
  if (!encrypted) {
    if (lifecycle.pairing().owner.link == link) cancel();
    return Proof::None;
  }
  if (lifecycle.proven(identity, encrypted, restored) && store.hasKeys(identity))
    return Proof::Restored;
  if (fresh && enabled && !pending.link.valid() &&
      lifecycle.pairing().matches(link, millis())) {
    pending = link.recipient();
    pendingWrite = true;
    pendingError = false;
    allowBonding(false);
    ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &finishEvent);
    return Proof::AwaitKeys;
  }
  // No new pairing on an unapproved link gets persisted or becomes media.
  return Proof::Reject;
}

State state() { return lifecycle.state(); }
bool pairing() { return lifecycle.pairing().open(); }
Result change(Action action, bool anyEncrypted) {
  return enabled ? lifecycle.change(store, action, anyEncrypted) : Result::Denied;
}
void forget() {
  cancel();
  lifecycle = {};
  store.keepOnly(0);
  store.save({});
}

// The pinned stack strips the restoration flag from its public GAP callback,
// auto-deletes the existing bond on repeat pairing and enables bonding
// globally. These link-time hooks retain that proof and restrict key writes
// to the authorized pairing event. Never infer a bond from an address.
extern "C" void __real_ble_gap_enc_event(uint16_t, int, int, int);
extern "C" void __wrap_ble_gap_enc_event(uint16_t handle, int status,
                                          int restore, int bonded) {
  restored = status == 0 && restore;
  fresh = status == 0 && !restore && bonded;
  pendingWrite = false;
  __real_ble_gap_enc_event(handle, status, restore, bonded);
  restored = fresh = false;
}

extern "C" int __real_ble_gap_repeat_pairing_event(const ble_gap_repeat_pairing *);
extern "C" int __wrap_ble_gap_repeat_pairing_event(const ble_gap_repeat_pairing *event) {
  if (event && enabled && lifecycle.pairing().matches(
          resolveLink(event->conn_handle), millis()))
    return __real_ble_gap_repeat_pairing_event(event);
  return BLE_GAP_REPEAT_PAIRING_IGNORE;
}

extern "C" int __real_ble_store_write_our_sec(const ble_store_value_sec *);
extern "C" int __real_ble_store_write_peer_sec(const ble_store_value_sec *);
extern "C" int __wrap_ble_store_write_our_sec(const ble_store_value_sec *value) {
  if (!pendingWrite) return BLE_HS_EAUTHEN;
  const int rc = __real_ble_store_write_our_sec(value);
  pendingError |= rc != 0;
  return rc;
}
extern "C" int __wrap_ble_store_write_peer_sec(const ble_store_value_sec *value) {
  if (!pendingWrite) return BLE_HS_EAUTHEN;
  pendingWrite = false;
  const int rc = __real_ble_store_write_peer_sec(value);
  pendingError |= rc != 0;
  return rc;
}
#else
void configure(Resolve, Commit, bool) {}
bool request(const Link &, bool) { return false; }
void expire(const Link &) {}
void cancel() {}
Proof observe(const Link &, bool, uint64_t) { return Proof::None; }
State state() { return State::None; }
bool pairing() { return false; }
Result change(Action, bool) { return Result::Denied; }
void forget() {}
#endif
} // namespace music_bond
