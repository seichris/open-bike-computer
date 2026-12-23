#include "music_bond.hpp"
#if defined(BICINO_MEDIA_HOOKS) && !APPLE_MEDIA_CLIENT_ENABLED
// Keep the linker wrappers inert when a Music profile rolls back to one link.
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
#include <nvs.h>
#include <nimble/porting/nimble/include/nimble/nimble_port.h>
#include <cstring>
#endif

namespace music_bond {
#if APPLE_MEDIA_CLIENT_ENABLED
namespace {

constexpr const char *kOwnerNamespace = "bleOwner";
constexpr const char *kRecordKeyV1 = "amsBondV1";
constexpr const char *kRecordKeyV2 = "amsBondV2";

StoreAddr toStoreAddr(const ble_addr_t &address) {
  StoreAddr out{};
  out.type = address.type;
  std::memcpy(out.val.data(), address.val, out.val.size());
  return out;
}

ble_addr_t toBleAddr(const StoreAddr &address) {
  ble_addr_t out{};
  out.type = address.type;
  std::memcpy(out.val, address.val.data(), address.val.size());
  return out;
}

uint64_t addressKey(const ble_addr_t &address) {
  return peerKeyFromAddr(toStoreAddr(address));
}

int nimbleObjectType(StoreObject obj) {
  switch (obj) {
  case StoreObject::OurSec:
    return BLE_STORE_OBJ_TYPE_OUR_SEC;
  case StoreObject::PeerSec:
    return BLE_STORE_OBJ_TYPE_PEER_SEC;
  case StoreObject::Cccd:
    return BLE_STORE_OBJ_TYPE_CCCD;
  }
  return BLE_STORE_OBJ_TYPE_OUR_SEC;
}

struct IterateTrampoline {
  bool (*onPeer)(const StoreAddr &, void *);
  void *arg;
  bool stopped;
};

int storeIterateCallback(int objType, union ble_store_value *val, void *cookie) {
  auto *ctx = static_cast<IterateTrampoline *>(cookie);
  if (!val || !ctx || !ctx->onPeer) {
    if (ctx) ctx->stopped = true;
    return 1;
  }
  ble_addr_t raw{};
  if (objType == BLE_STORE_OBJ_TYPE_CCCD) {
    raw = val->cccd.peer_addr;
  } else if (objType == BLE_STORE_OBJ_TYPE_OUR_SEC ||
             objType == BLE_STORE_OBJ_TYPE_PEER_SEC) {
    raw = val->sec.peer_addr;
  } else {
    ctx->stopped = true;
    return 1;
  }
  if (!ctx->onPeer(toStoreAddr(raw), ctx->arg)) {
    ctx->stopped = true;
    return 1;
  }
  return 0;
}

// A failed read is never proof that a record is absent. Only an explicit
// not-found result may start migration or indicate an unclaimed device.
template <size_t N>
LoadStatus readBlob(const char *key, std::array<uint8_t, N> &out) {
  nvs_handle_t handle{};
  if (nvs_open(kOwnerNamespace, NVS_READWRITE, &handle) != ESP_OK)
    return LoadStatus::Error;
  size_t size = N;
  const auto rc = nvs_get_blob(handle, key, out.data(), &size);
  nvs_close(handle);
  if (rc == ESP_ERR_NVS_NOT_FOUND) return LoadStatus::NotFound;
  return rc == ESP_OK && size == N ? LoadStatus::Found : LoadStatus::Error;
}

struct NimbleBackend {
  KeyReadResult readSec(StoreObject obj, const StoreAddr &addr,
                        SecPresence &out) {
    out = {};
    ble_store_key_sec key{};
    key.peer_addr = toBleAddr(addr);
    ble_store_value_sec entry{};
    int rc = BLE_HS_ENOTSUP;
    if (obj == StoreObject::OurSec) {
      rc = ble_store_read_our_sec(&key, &entry);
    } else if (obj == StoreObject::PeerSec) {
      rc = ble_store_read_peer_sec(&key, &entry);
    }
    if (rc == BLE_HS_ENOENT) return KeyReadResult::NotFound;
    if (rc != 0) return KeyReadResult::Error;
    out.ltk = entry.ltk_present != 0;
    out.irk = entry.irk_present != 0;
    out.csrk = entry.csrk_present != 0;
    return KeyReadResult::Found;
  }

  template <typename Fn>
  bool iteratePeers(StoreObject obj, Fn &&onPeer) {
    using FnPtr = decltype(&onPeer);
    IterateTrampoline ctx{
        [](const StoreAddr &addr, void *arg) -> bool {
          return (*static_cast<FnPtr>(arg))(addr);
        },
        &onPeer,
        false,
    };
    const int rc =
        ble_store_iterate(nimbleObjectType(obj), storeIterateCallback, &ctx);
    return rc == 0 && !ctx.stopped;
  }

  bool deletePeer(const StoreAddr &addr) {
    const ble_addr_t raw = toBleAddr(addr);
    return ble_store_util_delete_peer(&raw) == 0;
  }

  bool clearAll() { return ble_store_clear() == 0; }
};

struct Store {
  NimbleBackend backend{};
  PeerStoreOps<NimbleBackend, MYNEWT_VAL(BLE_STORE_MAX_BONDS),
               MYNEWT_VAL(BLE_STORE_MAX_CCCDS)>
      ops{backend};

  // Store the state, owner ID, active peer and any preserved pre-record legacy
  // peers in one versioned NVS record. No session material or Bluetooth keys
  // are duplicated outside NimBLE.
  LoadStatus load(Record &out) {
    out = {};
    std::array<uint8_t, kRecordV2Size> bytes{};
    const auto v2 = readBlob(kRecordKeyV2, bytes);
    if (v2 == LoadStatus::Found)
      return decodeV2(bytes.data(), bytes.size(), out) ? v2 : LoadStatus::Error;
    if (v2 != LoadStatus::NotFound) return v2;

    std::array<uint8_t, kRecordV1Size> old{};
    const auto v1 = readBlob(kRecordKeyV1, old);
    if (v1 != LoadStatus::Found) return v1;
    return decodeV1(old.data(), old.size(), out) ? LoadStatus::FoundV1
                                                 : LoadStatus::Error;
  }

  bool save(const Record &record) {
    std::array<uint8_t, kRecordV2Size> bytes{};
    if (!encodeV2(record, bytes)) return false;
    Preferences p;
    if (!p.begin(kOwnerNamespace, false)) return false;
    const bool ok =
        p.putBytes(kRecordKeyV2, bytes.data(), bytes.size()) == bytes.size();
    if (ok && p.isKey(kRecordKeyV1)) (void)p.remove(kRecordKeyV1);
    p.end();
    return ok;
  }

  bool readKeys(uint64_t peer, bool &present) {
    return ops.readKeys(peer, present);
  }
  bool hasKeys(uint64_t peer) { return ops.hasKeys(peer); }
  bool listBondedPeers(PeerSet &out) { return ops.listBondedPeers(out); }
  bool keepOnly(const PeerSet &keep) { return ops.keepOnly(keep); }
};

Admission admission;
Store store;
Resolve resolveLink = nullptr;
Commit commitProof = nullptr;
ReadOwner readCurrentOwner = nullptr;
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
  Owner currentOwner{};
  if (!readCurrentOwner || !readCurrentOwner(currentOwner)) currentOwner = {};
  const auto result =
      admission.finish(store, link, state, currentOwner, millis());
  allowBonding(false);
  if (result.current && commitProof) commitProof(link, result.accepted);
}
} // namespace

void configure(Resolve resolve, Commit commit, ReadOwner readOwner,
               bool maintenance, bool ownershipValid, const Owner &owner) {
  resolveLink = resolve;
  commitProof = commit;
  readCurrentOwner = readOwner;
  ble_npl_event_init(&finishEvent, finish, nullptr);
  allowBonding(false);
  (void)admission.configure(store, ownershipValid && readCurrentOwner != nullptr,
                            owner, maintenance);
}

bool canPair(const Link &owner) { return admission.canPair(owner); }

bool request(const Link &owner, bool watchLeads) {
  if (admission.state() == State::Legacy && owner.encrypted) {
    Owner currentOwner{};
    if (!readCurrentOwner || !readCurrentOwner(currentOwner) ||
        currentOwner == Owner{})
      return false;
    if (!admission.promoteLegacy(store, owner, currentOwner, watchLeads))
      return false;
    if (commitProof) commitProof(owner, true);
    return true;
  }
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

void linkClosed(ble_link_snapshot::Key link) {
  if (admission.linkClosed(link)) allowBonding(false);
}

void expire(const Link &owner) {
  if (admission.expire(owner, millis())) allowBonding(false);
}

Proof observe(const Link &link, bool encrypted, uint64_t identity,
              bool ownershipValid) {
  if (!ownershipValid) allowBonding(false);
  const bool wasPairing = admission.pairing();
  const Proof proof =
      admission.observe(store, link, encrypted, identity, millis(), ownershipValid);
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
void disable() {
  allowBonding(false);
  admission.disable();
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
void configure(Resolve, Commit, ReadOwner, bool, bool, const Owner &) {}
bool canPair(const Link &) { return false; }
bool request(const Link &, bool) { return false; }
void expire(const Link &) {}
void cancel() {}
void linkClosed(ble_link_snapshot::Key) {}
Proof observe(const Link &, bool, uint64_t, bool) { return Proof::None; }
State state() { return State::None; }
bool pairing() { return false; }
Result change(Action, bool) { return Result::Denied; }
void disable() {}
void forget() {}
#endif
} // namespace music_bond
