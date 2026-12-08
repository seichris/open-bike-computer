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
constexpr uint16_t kGattServiceUuid = 0x1801;
constexpr uint16_t kServiceChangedUuid = 0x2a05;
// Above any store size; only bounds the loops over stored records.
constexpr int kStoredRecordLimit = 64;
// One Service Changed subscription for each bond the store can hold, and
// room to spare.
constexpr size_t kPhoneLimit = 8;

// Written before advertising starts, then used on the host task only.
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
  if (ble_store_delete_cccd(&key) != 0)
    return false;
  return ble_store_write_cccd(&record) == 0;
}

// Removes every stored subscription except the ones to Service Changed, whose
// handle precedes the application's services and so does not move. The others
// would be restored onto whatever characteristic now has the old handle.
int dropStoredSubscriptions(uint16_t serviceChanged) {
  int dropped = 0;
  uint8_t index = 0;
  for (int pass = 0; pass < kStoredRecordLimit; ++pass) {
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
    if (ble_store_delete_cccd(&exact) != 0) {
      ++index; // leave it rather than read it again for ever
      continue;
    }
    ++dropped;
  }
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

  ble_store_value_cccd phones[kPhoneLimit] = {};
  const size_t phoneCount = readSubscriptions(serviceChanged, phones);
  bool indicationPending = false;
  for (size_t i = 0; i < phoneCount; ++i)
    indicationPending = indicationPending || phones[i].value_changed;

  const GattTableChangePlan plan = planGattTableChange(
      hasStored, stored, fingerprint.value(), indicationPending);
  int dropped = 0;
  if (plan.dropStoredSubscriptions)
    dropped = dropStoredSubscriptions(serviceChanged);

  size_t waiting = 0;
  bool flagged = true;
  if (plan.indicate) {
    // A changed table concerns every bonded phone; otherwise only the phones
    // an earlier boot flagged and that have not been back since.
    bool wanted[kPhoneLimit] = {};
    for (size_t i = 0; i < phoneCount; ++i) {
      wanted[i] = plan.dropStoredSubscriptions || phones[i].value_changed;
      if (wanted[i] && !phones[i].value_changed) {
        phones[i].value_changed = 1;
        flagged = rewrite(phones[i]) && flagged;
      }
    }
    // Sets the handle range of the indication, which the stack keeps in RAM,
    // and flags every phone's subscription there. The stack sends the
    // indication once a flagged phone's link is encrypted.
    ble_svc_gatt_changed(0x0001, 0xffff);
    for (size_t i = 0; i < phoneCount; ++i) {
      if (wanted[i]) {
        waitingPhones[waiting++] = phones[i].peer_addr;
      } else {
        phones[i].value_changed = 0; // as stored: this phone has the table
        ble_store_write_cccd(&phones[i]);
      }
    }
  }
  waitingPhoneCount.store(waiting);
  serviceChangedHandle.store(serviceChanged);

  bool saved = !plan.store;
  if (plan.store && opened)
    saved = preferences.putULong64(kFingerprintKey, fingerprint.value()) ==
            sizeof(uint64_t);
  if (opened)
    preferences.end();

  if (plan.indicate || !saved)
    Serial.printf("BLE: GATT table %s; Service Changed waits for %u of %u "
                  "bonded phones (flagged=%d), dropped %d stored "
                  "subscriptions, fingerprint saved=%d\n",
                  plan.store ? "changed" : "unchanged",
                  static_cast<unsigned>(waiting),
                  static_cast<unsigned>(phoneCount), flagged ? 1 : 0, dropped,
                  saved ? 1 : 0);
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
  // RAM only. Store that too, or the next boot would indicate again.
  const size_t count = waitingPhoneCount.load();
  size_t kept = 0;
  for (size_t i = 0; i < count; ++i) {
    ble_store_key_cccd key{};
    key.peer_addr = waitingPhones[i];
    key.chr_val_handle = serviceChanged;
    ble_store_value_cccd record{};
    const int found = ble_store_read_cccd(&key, &record);
    if (found == 0 && record.value_changed) {
      waitingPhones[kept++] = waitingPhones[i];
      continue;
    }
    // Acknowledged, or the bond and its records are gone.
    if (found == 0)
      Serial.printf("BLE: Service Changed acknowledged, stored=%d\n",
                    rewrite(record) ? 1 : 0);
  }
  waitingPhoneCount.store(kept);
}

} // namespace apple_media

#else // no bonded phones in this profile

namespace apple_media {

void announceGattTableChange() {}
void onGattTableGapEvent(const ble_gap_event *) {}

} // namespace apple_media

#endif
