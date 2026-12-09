#include "gatt_table_change.hpp"

#if defined(APPLE_MEDIA_CLIENT_ENABLED) && APPLE_MEDIA_CLIENT_ENABLED

#include "gatt_table_fingerprint.hpp"

#include <Arduino.h>
#include <NimBLEDevice.h>
#include <Preferences.h>

#include <atomic>
#include <cstring>

#include "nimble/nimble/host/services/gatt/include/services/gatt/ble_svc_gatt.h"

// The host's walk over its registered services. NimBLE declares it only in
// ble_gatt_priv.h, beside internals this file has no use for; its callback
// type is public. A host that drops it fails the link, not the device.
extern "C" void ble_gatts_lcl_svc_foreach(ble_gatt_svc_foreach_fn cb,
                                          void *arg);

namespace apple_media {
namespace {

constexpr char kPreferences[] = "gattTable";
constexpr char kFingerprintKey[] = "print";
constexpr char kOwedKey[] = "owed";
constexpr uint16_t kGattServiceUuid = 0x1801;
constexpr uint16_t kServiceChangedUuid = 0x2a05;
// The CCCD bit a phone sets to receive indications.
constexpr uint16_t kIndicate = 0x0002;
// Above any store size; only bounds the loops over stored records.
constexpr int kStoredRecordLimit = 64;
// One Service Changed subscription for each bond the store can hold, and
// room to spare.
constexpr size_t kPhoneLimit = 8;
static_assert(sizeof(ble_addr_t) == 7, "stored as raw bytes");

// The bonded phones still owed an indication, as stored under kOwedKey. This
// list, not the stack's record, decides who is indicated: a changed table
// puts every bonded phone on it, and it is saved before any Service Changed
// record is touched. Each boot makes the records follow it, so a record
// write that fails or is cut off by a power loss is repeated or made good
// then. Written before advertising starts, then used on the host task only.
std::atomic<uint16_t> serviceChangedHandle{0};
ble_addr_t waitingPhones[kPhoneLimit];
std::atomic<size_t> waitingPhoneCount{0};

ble_uuid16_t uuid16(uint16_t value) {
  ble_uuid16_t uuid{};
  uuid.u.type = BLE_UUID_TYPE_16;
  uuid.value = value;
  return uuid;
}

// Little-endian bytes of `uuid`, as they go over the air.
size_t flatten(const ble_uuid_t *uuid, uint8_t out[16]) {
  if (uuid == nullptr)
    return 0;
  switch (uuid->type) {
  case BLE_UUID_TYPE_16: {
    const uint16_t value = reinterpret_cast<const ble_uuid16_t *>(uuid)->value;
    out[0] = static_cast<uint8_t>(value & 0xff);
    out[1] = static_cast<uint8_t>(value >> 8);
    return 2;
  }
  case BLE_UUID_TYPE_32: {
    const uint32_t value = reinterpret_cast<const ble_uuid32_t *>(uuid)->value;
    for (int i = 0; i < 4; ++i)
      out[i] = static_cast<uint8_t>((value >> (8 * i)) & 0xff);
    return 4;
  }
  case BLE_UUID_TYPE_128:
    std::memcpy(out, reinterpret_cast<const ble_uuid128_t *>(uuid)->value, 16);
    return 16;
  default:
    return 0;
  }
}

void addService(const ble_gatt_svc_def *service, uint16_t handle,
                uint16_t endGroupHandle, void *arg) {
  if (service == nullptr || arg == nullptr)
    return;
  auto &fingerprint = *static_cast<GattTableFingerprint *>(arg);
  uint8_t uuid[16];
  size_t length = flatten(service->uuid, uuid);
  fingerprint.addService(uuid, length, handle, endGroupHandle);
  for (auto include = service->includes;
       include != nullptr && *include != nullptr; ++include) {
    length = flatten((*include)->uuid, uuid);
    fingerprint.addIncludedService(uuid, length);
  }
  for (auto characteristic = service->characteristics;
       characteristic != nullptr && characteristic->uuid != nullptr;
       ++characteristic) {
    length = flatten(characteristic->uuid, uuid);
    fingerprint.addCharacteristic(uuid, length, characteristic->flags);
    for (auto descriptor = characteristic->descriptors;
         descriptor != nullptr && descriptor->uuid != nullptr; ++descriptor) {
      length = flatten(descriptor->uuid, uuid);
      fingerprint.addDescriptor(uuid, length, descriptor->att_flags);
    }
  }
}

bool contains(const ble_addr_t *phones, size_t count, const ble_addr_t &phone) {
  for (size_t i = 0; i < count; ++i)
    if (ble_addr_cmp(&phones[i], &phone) == 0)
      return true;
  return false;
}

bool isBonded(const ble_addr_t &phone) {
  ble_store_key_sec key{};
  key.peer_addr = phone;
  ble_store_value_sec value{};
  // Which side's keys a bond stores depends on the pairing method.
  return ble_store_read_peer_sec(&key, &value) == 0 ||
         ble_store_read_our_sec(&key, &value) == 0;
}

size_t loadOwed(Preferences &preferences, ble_addr_t out[kPhoneLimit]) {
  const size_t bytes = preferences.getBytesLength(kOwedKey);
  if (bytes == 0 || bytes % sizeof(ble_addr_t) != 0 ||
      bytes > kPhoneLimit * sizeof(ble_addr_t))
    return 0;
  if (preferences.getBytes(kOwedKey, out, bytes) != bytes)
    return 0;
  return bytes / sizeof(ble_addr_t);
}

bool saveOwed(Preferences &preferences, const ble_addr_t *phones,
              size_t count) {
  if (count == 0)
    return !preferences.isKey(kOwedKey) || preferences.remove(kOwedKey);
  const size_t bytes = count * sizeof(ble_addr_t);
  return preferences.putBytes(kOwedKey, phones, bytes) == bytes;
}

// The stored Service Changed subscriptions, one for each bonded phone.
size_t readSubscriptions(uint16_t serviceChanged,
                         ble_store_value_cccd out[kPhoneLimit]) {
  ble_store_key_cccd key{}; // a zero address matches every phone
  key.chr_val_handle = serviceChanged;
  size_t count = 0;
  while (count < kPhoneLimit) {
    key.idx = static_cast<uint8_t>(count);
    if (ble_store_read_cccd(&key, &out[count]) != 0)
      break;
    ++count;
  }
  return count;
}

// NimBLE's flash store writes a record when it is created and erases it when
// it is deleted; a change to an existing record stays in RAM, and the stack
// only ever changes `value_changed` that way. Deleting the record and writing
// it again is what reaches flash. Every other record has to match its stored
// copy while this runs, because the store finds the one to erase by
// comparing the two.
bool rewrite(const ble_store_value_cccd &record) {
  ble_store_key_cccd key{};
  ble_store_key_from_value_cccd(&key, &record);
  const bool erased = ble_store_delete_cccd(&key) == 0;
  // Written back even after a failed erase: by then the store has taken the
  // record out of RAM, and without it the phone is never indicated again.
  bool written = ble_store_write_cccd(&record) == 0;
  if (!written)
    written = ble_store_write_cccd(&record) == 0;
  return erased && written;
}

// Removes every stored subscription except the ones to Service Changed, whose
// handle precedes the application's services and so does not move. The others
// would be restored onto whatever characteristic now has the old handle.
// Sets `complete` to false when a record may have stayed in flash.
int dropStoredSubscriptions(uint16_t serviceChanged, bool &complete) {
  complete = true;
  int dropped = 0;
  uint8_t index = 0;
  int pass = 0;
  for (; pass < kStoredRecordLimit; ++pass) {
    ble_store_key_cccd key{};
    key.idx = index;
    ble_store_value_cccd value{};
    if (ble_store_read_cccd(&key, &value) != 0)
      break;
    if (value.chr_val_handle == serviceChanged) {
      ++index;
      continue;
    }
    ble_store_key_cccd exact{};
    ble_store_key_from_value_cccd(&exact, &value);
    // The store takes the record out of RAM before it erases flash, so the
    // next record is at this index whether or not the erase worked.
    if (ble_store_delete_cccd(&exact) != 0)
      complete = false;
    else
      ++dropped;
  }
  if (pass == kStoredRecordLimit)
    complete = false;
  return dropped;
}

} // namespace

void announceGattTableChange() {
  const ble_uuid16_t service = uuid16(kGattServiceUuid);
  const ble_uuid16_t characteristic = uuid16(kServiceChangedUuid);
  uint16_t serviceChanged = 0;
  if (ble_gatts_find_chr(&service.u, &characteristic.u, nullptr,
                         &serviceChanged) != 0 ||
      serviceChanged == 0) {
    Serial.println("BLE: Service Changed is not registered; bonded phones "
                   "keep their cached table");
    return;
  }

  GattTableFingerprint fingerprint;
  ble_gatts_lcl_svc_foreach(addService, &fingerprint);

  // Without the stored value every boot counts as a change: one reconnect
  // more for a bonded phone, never a stale table.
  Preferences preferences;
  const bool opened = preferences.begin(kPreferences, false);
  const bool hasStored = opened && preferences.isKey(kFingerprintKey);
  const uint64_t stored =
      hasStored ? preferences.getULong64(kFingerprintKey, 0) : 0;
  ble_addr_t owed[kPhoneLimit] = {};
  size_t owedCount = opened ? loadOwed(preferences, owed) : 0;

  ble_store_value_cccd phones[kPhoneLimit] = {};
  const size_t phoneCount = readSubscriptions(serviceChanged, phones);

  const GattTableChangePlan plan = planGattTableChange(
      hasStored, stored, fingerprint.value(), owedCount > 0);
  int dropped = 0;
  bool dropComplete = true;
  if (plan.dropStoredSubscriptions) {
    dropped = dropStoredSubscriptions(serviceChanged, dropComplete);
    // A changed table concerns every bonded phone, whether or not its
    // Service Changed record is still there: one that is missing is written
    // below.
    ble_addr_t bonded[kPhoneLimit] = {};
    int bondedCount = 0;
    if (ble_store_util_bonded_peers(bonded, &bondedCount,
                                    static_cast<int>(kPhoneLimit)) != 0)
      bondedCount = 0;
    for (int i = 0; i < bondedCount; ++i)
      if (!contains(owed, owedCount, bonded[i]) && owedCount < kPhoneLimit)
        owed[owedCount++] = bonded[i];
    for (size_t i = 0; i < phoneCount; ++i)
      if (!contains(owed, owedCount, phones[i].peer_addr) &&
          owedCount < kPhoneLimit)
        owed[owedCount++] = phones[i].peer_addr;
  }
  // A phone with neither a record nor a bond has been removed; it discovers
  // the table afresh if it ever pairs again.
  size_t known = 0;
  for (size_t i = 0; i < owedCount; ++i) {
    bool hasRecord = false;
    for (size_t j = 0; j < phoneCount; ++j)
      hasRecord =
          hasRecord || ble_addr_cmp(&phones[j].peer_addr, &owed[i]) == 0;
    if (hasRecord || isBonded(owed[i]))
      owed[known++] = owed[i];
  }
  owedCount = known;

  // The fingerprint is stored only once the old subscriptions are gone and
  // the list is saved; until then the next boot does all of this again.
  bool saved = opened && saveOwed(preferences, owed, owedCount);
  if (plan.store && saved && dropComplete)
    saved = preferences.putULong64(kFingerprintKey, fingerprint.value()) ==
            sizeof(uint64_t);
  if (opened)
    preferences.end();

  // Make the stored records say what the list says, each while every other
  // record matches its stored copy.
  bool recorded = true;
  for (size_t i = 0; i < phoneCount; ++i) {
    const bool wanted = contains(owed, owedCount, phones[i].peer_addr);
    if ((phones[i].value_changed != 0) == wanted)
      continue;
    phones[i].value_changed = wanted ? 1 : 0;
    recorded = rewrite(phones[i]) && recorded;
  }
  // An owed, still bonded phone without a record never subscribed, or lost
  // the record to a rewrite that failed or was cut off.
  for (size_t i = 0; i < owedCount; ++i) {
    bool found = false;
    for (size_t j = 0; j < phoneCount; ++j)
      found = found || ble_addr_cmp(&phones[j].peer_addr, &owed[i]) == 0;
    if (found)
      continue;
    ble_store_value_cccd record{};
    record.peer_addr = owed[i];
    record.chr_val_handle = serviceChanged;
    record.flags = kIndicate;
    record.value_changed = 1;
    recorded = ble_store_write_cccd(&record) == 0 && recorded;
  }
  if (owedCount > 0) {
    // Sets the handle range of the indication, which the stack keeps in RAM,
    // and flags every phone's subscription there. The stack sends the
    // indication once a flagged phone's link is encrypted.
    ble_svc_gatt_changed(0x0001, 0xffff);
    for (size_t i = 0; i < phoneCount; ++i) {
      if (contains(owed, owedCount, phones[i].peer_addr))
        continue;
      phones[i].value_changed = 0; // as stored: this phone has the table
      ble_store_write_cccd(&phones[i]);
    }
  }
  for (size_t i = 0; i < owedCount; ++i)
    waitingPhones[i] = owed[i];
  waitingPhoneCount.store(owedCount);
  serviceChangedHandle.store(serviceChanged);

  if (owedCount > 0 || plan.store || !saved || !recorded || !dropComplete)
    Serial.printf("BLE: GATT table %s; Service Changed waits for %u phones "
                  "(%u had a record, records=%d, saved=%d), dropped %d stored "
                  "subscriptions (complete=%d)\n",
                  plan.store ? "changed" : "unchanged",
                  static_cast<unsigned>(owedCount),
                  static_cast<unsigned>(phoneCount), recorded ? 1 : 0,
                  saved ? 1 : 0, dropped, dropComplete ? 1 : 0);
}

void onGattTableGapEvent(const ble_gap_event *event) {
  if (event == nullptr || event->type != BLE_GAP_EVENT_NOTIFY_TX ||
      !event->notify_tx.indication ||
      event->notify_tx.status != BLE_HS_EDONE)
    return;
  const uint16_t serviceChanged = serviceChangedHandle.load();
  if (serviceChanged == 0 || event->notify_tx.attr_handle != serviceChanged)
    return;

  // The stack has just cleared the flag of the phone that acknowledged, in
  // RAM only, so that record is the one that differs from its stored copy
  // and the one rewrite() may touch. The stack finds a phone's records by
  // the same identity address.
  ble_gap_conn_desc connection{};
  if (ble_gap_conn_find(event->notify_tx.conn_handle, &connection) != 0)
    return;
  const ble_addr_t phone = connection.peer_id_addr;
  ble_store_key_cccd key{};
  key.peer_addr = phone;
  key.chr_val_handle = serviceChanged;
  ble_store_value_cccd record{};
  bool recorded = true;
  if (ble_store_read_cccd(&key, &record) == 0) {
    if (record.value_changed)
      return; // not cleared: the stack indicates again
    recorded = rewrite(record);
  }

  const size_t count = waitingPhoneCount.load();
  size_t kept = 0;
  for (size_t i = 0; i < count; ++i)
    if (ble_addr_cmp(&waitingPhones[i], &phone) != 0)
      waitingPhones[kept++] = waitingPhones[i];
  if (kept == count)
    return;
  waitingPhoneCount.store(kept);
  // The phone leaves the list whether or not its record reached flash: the
  // next boot clears a flag that stayed, and the next changed table writes a
  // record that went missing. If the list is not saved the next boot
  // indicates once more: a reconnect, not a stale table.
  Preferences preferences;
  bool saved = false;
  if (preferences.begin(kPreferences, false)) {
    saved = saveOwed(preferences, waitingPhones, kept);
    preferences.end();
  }
  Serial.printf("BLE: Service Changed acknowledged; %u phones still waiting "
                "(records=%d, saved=%d)\n",
                static_cast<unsigned>(kept), recorded ? 1 : 0, saved ? 1 : 0);
}

} // namespace apple_media

#else // no bonded phones in this profile

namespace apple_media {

void announceGattTableChange() {}
void onGattTableGapEvent(const ble_gap_event *) {}

} // namespace apple_media

#endif
