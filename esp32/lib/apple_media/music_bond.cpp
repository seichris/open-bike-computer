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
    out.peer = 0;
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

Admission admission;
Store store;
Resolve resolveLink = nullptr;
Commit commitProof = nullptr;
ble_npl_event finishEvent;

void allowBonding(bool allow) {
  ble_hs_cfg.sm_bonding = allow ? 1 : 0;
  ble_hs_cfg.sm_sc = allow ? 1 : 0;
}

void finish(ble_npl_event *) {
  // In NimBLE-Arduino 1.4.3 SM emits ENC_CHANGE before resolving the final
  // identity and persisting keys. Re-read both on the next host event.
  const auto candidate = admission.pendingRecipient();
  auto link = candidate.link.valid() && resolveLink
                  ? resolveLink(candidate.link.handle)
                  : Link{};
  FinishState state{};
  ble_gap_conn_desc desc{};
  if (candidate.link.valid() && link.connected && link == candidate.link &&
      ble_gap_conn_find(link.handle, &desc) == 0) {
    state.connFound = true;
    state.connEncrypted = desc.sec_state.encrypted != 0;
    state.connBonded = desc.sec_state.bonded != 0;
    state.identity = addressKey(desc.peer_id_addr);
  }
  const auto result =
      admission.finish(store, link, state, readOwner(), millis());
  allowBonding(false);
  if (result.current && commitProof) commitProof(link, result.accepted);
}
} // namespace

void configure(Resolve resolve, Commit commit, bool maintenance) {
  resolveLink = resolve;
  commitProof = commit;
  ble_npl_event_init(&finishEvent, finish, nullptr);
  allowBonding(false);
  admission.configure(store, readOwner(), maintenance);
}

bool request(const Link &owner, bool watchLeads) {
  if (!admission.begin(owner, watchLeads, millis())) return false;
  allowBonding(true);
  if (ble_gap_security_initiate(owner.handle) == 0) return true;
  cancel();
  return false;
}

void cancel() {
  allowBonding(false);
  admission.cancel();
}

void expire(const Link &owner) {
  if (admission.expire(owner, millis())) allowBonding(false);
}

Proof observe(const Link &link, bool encrypted, uint64_t identity) {
  const bool wasPairing = admission.pairing();
  const Proof proof = admission.observe(store, link, encrypted, identity, millis());
  if ((wasPairing && !admission.pairing()) || proof == Proof::AwaitKeys)
    allowBonding(false);
  if (proof == Proof::AwaitKeys)
    ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &finishEvent);
  return proof;
}

State state() { return admission.state(); }
bool pairing() { return admission.pairing(); }
Result change(Action action, bool anyEncrypted) {
  return admission.change(store, action, anyEncrypted);
}
void forget() {
  allowBonding(false);
  admission.forget(store);
}

// The pinned stack strips the restoration flag from its public GAP callback,
// leaves res.bonded unset on fresh pairing (updating conn->bhc_sec_state
// instead), auto-deletes the existing bond on repeat pairing and enables
// bonding globally. These link-time hooks retain that proof and restrict key
// writes to the authorized pairing event. Never infer a bond from an address.
extern "C" void __real_ble_gap_enc_event(uint16_t, int, int, int);
extern "C" void __wrap_ble_gap_enc_event(uint16_t handle, int status,
                                          int restore, int bonded) {
  EncEvent event{};
  event.handle = handle;
  event.status = status;
  event.restore = restore != 0;
  event.bondedArg = bonded != 0;
  ble_gap_conn_desc desc{};
  if (status == 0 && ble_gap_conn_find(handle, &desc) == 0) {
    event.connFound = true;
    event.connEncrypted = desc.sec_state.encrypted != 0;
    event.connBonded = desc.sec_state.bonded != 0;
  }
  admission.enterEncEvent(event);
  __real_ble_gap_enc_event(handle, status, restore, bonded);
  admission.exitEncEvent();
}

extern "C" int __real_ble_gap_repeat_pairing_event(const ble_gap_repeat_pairing *);
extern "C" int __wrap_ble_gap_repeat_pairing_event(const ble_gap_repeat_pairing *event) {
  if (event && resolveLink &&
      admission.allowRepeatPairing(resolveLink(event->conn_handle), millis()))
    return __real_ble_gap_repeat_pairing_event(event);
  return BLE_GAP_REPEAT_PAIRING_IGNORE;
}

extern "C" int __real_ble_store_write_our_sec(const ble_store_value_sec *);
extern "C" int __real_ble_store_write_peer_sec(const ble_store_value_sec *);
extern "C" int __wrap_ble_store_write_our_sec(const ble_store_value_sec *value) {
  return admission.writeOurSec(
      value ? addressKey(value->peer_addr) : 0, value != nullptr,
      BLE_HS_EAUTHEN, [&] { return __real_ble_store_write_our_sec(value); });
}
extern "C" int __wrap_ble_store_write_peer_sec(const ble_store_value_sec *value) {
  return admission.writePeerSec(
      value ? addressKey(value->peer_addr) : 0, value != nullptr,
      BLE_HS_EAUTHEN, [&] { return __real_ble_store_write_peer_sec(value); });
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
