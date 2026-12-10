#include "apple_media_client.hpp"

#if defined(APPLE_MEDIA_CLIENT_ENABLED) && APPLE_MEDIA_CLIENT_ENABLED

#include <Arduino.h>
#include <NimBLEDevice.h>

#include <atomic>
#include <cstring>

namespace apple_media {
namespace {

// A characteristic of the service and the handles found for it.
struct Characteristic {
  uint16_t definition = 0;
  uint16_t value = 0;
  uint16_t end = 0;
  uint16_t cccd = 0;
};

portMUX_TYPE stateMux = portMUX_INITIALIZER_UNLOCKED;
NowPlaying current; // guarded by stateMux
std::atomic<uint16_t> connection{BLE_HS_CONN_HANDLE_NONE};
std::atomic<bool> wanted{false};
std::atomic<LinkState> state{LinkState::NoPhone};
// Written by host-task callbacks, read for sendCommand from the UI task.
std::atomic<uint16_t> remoteCommandHandle{0};
std::atomic<uint32_t> retryAtMs{0};
std::atomic<uint8_t> retriesLeft{0};

// Host task only.
uint16_t serviceStart = 0, serviceEnd = 0;
Characteristic remoteCommand, entityUpdate;
uint16_t otherDefinitions[4];
uint8_t otherDefinitionCount = 0;
uint8_t subscribeStep = 0;

constexpr uint8_t kDiscoveryRetries = 3;
constexpr uint32_t kDiscoveryRetryMs = 2000;
constexpr uint16_t kCccdUuid = 0x2902;

ble_uuid128_t uuid128(const uint8_t bytes[16]) {
  ble_uuid128_t uuid{};
  uuid.u.type = BLE_UUID_TYPE_128;
  std::memcpy(uuid.value, bytes, 16);
  return uuid;
}

void setState(LinkState next) {
  if (state.exchange(next) != next)
    Serial.printf("AMS: link state %u\n", static_cast<unsigned>(next));
}

void clearTrack() {
  portENTER_CRITICAL(&stateMux);
  const uint32_t revision = current.revision + 1;
  current = NowPlaying{};
  current.revision = revision;
  portEXIT_CRITICAL(&stateMux);
}

void resetDiscovery() {
  serviceStart = serviceEnd = 0;
  remoteCommand = Characteristic{};
  entityUpdate = Characteristic{};
  otherDefinitionCount = 0;
  subscribeStep = 0;
  remoteCommandHandle.store(0);
}

bool isCurrent(uint16_t handle) {
  return handle != BLE_HS_CONN_HANDLE_NONE && handle == connection.load();
}

void fail(uint16_t handle, const char *stage, int status) {
  if (!isCurrent(handle))
    return;
  Serial.printf("AMS: %s failed status=%d\n", stage, status);
  // ATT "insufficient authentication/encryption": the bond is gone on one side.
  const int att = status - BLE_HS_ERR_ATT_BASE;
  setState(att == BLE_ATT_ERR_INSUFFICIENT_AUTHEN ||
                   att == BLE_ATT_ERR_INSUFFICIENT_ENC
               ? LinkState::NeedsPairing
               : LinkState::Unavailable);
}

void scheduleRetry(uint16_t handle) {
  if (!isCurrent(handle))
    return;
  const uint8_t left = retriesLeft.load();
  if (left == 0) {
    Serial.println("AMS: the iPhone does not offer the media service");
    setState(LinkState::Unavailable);
    return;
  }
  retriesLeft.store(left - 1);
  uint32_t at = millis() + kDiscoveryRetryMs;
  retryAtMs.store(at == 0 ? 1 : at);
}

int onWritten(uint16_t handle, const ble_gatt_error *error, ble_gatt_attr *,
              void *);

// CCCDs first, then one Entity Update subscription per entity. Each write is
// acknowledged before the next: iOS rejects overlapping requests.
void subscribeNext(uint16_t handle) {
  static const uint8_t notify[] = {0x01, 0x00};
  uint16_t attribute = 0;
  const uint8_t *data = nullptr;
  uint16_t length = 0;
  switch (subscribeStep) {
  case 0:
    attribute = entityUpdate.cccd, data = notify, length = sizeof(notify);
    break;
  case 1:
    attribute = remoteCommand.cccd, data = notify, length = sizeof(notify);
    break;
  case 2:
    attribute = entityUpdate.value, data = PLAYER_SUBSCRIPTION,
    length = sizeof(PLAYER_SUBSCRIPTION);
    break;
  case 3:
    attribute = entityUpdate.value, data = TRACK_SUBSCRIPTION,
    length = sizeof(TRACK_SUBSCRIPTION);
    break;
  default:
    remoteCommandHandle.store(remoteCommand.value);
    if (isCurrent(handle))
      setState(LinkState::Ready);
    return;
  }
  const int rc =
      ble_gattc_write_flat(handle, attribute, data, length, onWritten, nullptr);
  if (rc != 0)
    fail(handle, "subscribe", rc);
}

int onWritten(uint16_t handle, const ble_gatt_error *error, ble_gatt_attr *,
              void *) {
  if (!isCurrent(handle))
    return 0;
  if (error->status != 0) {
    fail(handle, "subscribe", error->status);
    return 0;
  }
  ++subscribeStep;
  subscribeNext(handle);
  return 0;
}

int onDescriptor(uint16_t handle, const ble_gatt_error *error, uint16_t,
                 const ble_gatt_dsc *descriptor, void *argument) {
  if (!isCurrent(handle))
    return 0;
  auto *characteristic = static_cast<Characteristic *>(argument);
  if (error->status == 0 && descriptor != nullptr) {
    if (ble_uuid_u16(&descriptor->uuid.u) == kCccdUuid)
      characteristic->cccd = descriptor->handle;
    return 0;
  }
  if (error->status != BLE_HS_EDONE || characteristic->cccd == 0) {
    fail(handle, "descriptor discovery",
         error->status == BLE_HS_EDONE ? BLE_HS_ENOENT : error->status);
    return 0;
  }
  if (characteristic == &entityUpdate) {
    const int rc = ble_gattc_disc_all_dscs(handle, remoteCommand.value,
                                           remoteCommand.end, onDescriptor,
                                           &remoteCommand);
    if (rc != 0)
      fail(handle, "descriptor discovery", rc);
    return 0;
  }
  subscribeStep = 0;
  subscribeNext(handle);
  return 0;
}

// A characteristic's descriptors end where the next declaration begins.
uint16_t endOf(const Characteristic &characteristic) {
  uint16_t end = serviceEnd;
  const auto consider = [&](uint16_t definition) {
    if (definition > characteristic.definition && definition - 1 < end)
      end = definition - 1;
  };
  consider(remoteCommand.definition);
  consider(entityUpdate.definition);
  for (uint8_t index = 0; index < otherDefinitionCount; ++index)
    consider(otherDefinitions[index]);
  return end;
}

int onCharacteristic(uint16_t handle, const ble_gatt_error *error,
                     const ble_gatt_chr *found, void *) {
  if (!isCurrent(handle))
    return 0;
  if (error->status == 0 && found != nullptr) {
    static const ble_uuid128_t commandUuid = uuid128(REMOTE_COMMAND_UUID);
    static const ble_uuid128_t updateUuid = uuid128(ENTITY_UPDATE_UUID);
    Characteristic *target = nullptr;
    if (ble_uuid_cmp(&found->uuid.u, &commandUuid.u) == 0)
      target = &remoteCommand;
    else if (ble_uuid_cmp(&found->uuid.u, &updateUuid.u) == 0)
      target = &entityUpdate;
    if (target != nullptr) {
      target->definition = found->def_handle;
      target->value = found->val_handle;
    } else if (otherDefinitionCount <
               sizeof(otherDefinitions) / sizeof(otherDefinitions[0])) {
      otherDefinitions[otherDefinitionCount++] = found->def_handle;
    }
    return 0;
  }
  if (error->status != BLE_HS_EDONE || remoteCommand.value == 0 ||
      entityUpdate.value == 0) {
    fail(handle, "characteristic discovery",
         error->status == BLE_HS_EDONE ? BLE_HS_ENOENT : error->status);
    return 0;
  }
  remoteCommand.end = endOf(remoteCommand);
  entityUpdate.end = endOf(entityUpdate);
  const int rc = ble_gattc_disc_all_dscs(handle, entityUpdate.value,
                                         entityUpdate.end, onDescriptor,
                                         &entityUpdate);
  if (rc != 0)
    fail(handle, "descriptor discovery", rc);
  return 0;
}

int onService(uint16_t handle, const ble_gatt_error *error,
              const ble_gatt_svc *service, void *) {
  if (!isCurrent(handle))
    return 0;
  if (error->status == 0 && service != nullptr) {
    serviceStart = service->start_handle;
    serviceEnd = service->end_handle;
    return 0;
  }
  if (serviceStart == 0) {
    // iOS can take a moment to publish the service after a first pairing.
    Serial.printf("AMS: service not found status=%d\n", error->status);
    scheduleRetry(handle);
    return 0;
  }
  if (error->status != BLE_HS_EDONE) {
    fail(handle, "service discovery", error->status);
    return 0;
  }
  const int rc = ble_gattc_disc_all_chrs(handle, serviceStart, serviceEnd,
                                         onCharacteristic, nullptr);
  if (rc != 0)
    fail(handle, "characteristic discovery", rc);
  return 0;
}

// Only one discovery runs at a time: the UI task (a Music screen was just
// enabled) and the host task (encryption just came up) can both ask for it.
bool claimDiscovery() {
  LinkState seen = state.load();
  while (seen != LinkState::Connecting && seen != LinkState::Ready) {
    if (state.compare_exchange_weak(seen, LinkState::Connecting)) {
      Serial.printf("AMS: link state %u\n",
                    static_cast<unsigned>(LinkState::Connecting));
      return true;
    }
  }
  return false;
}

// Call only after claimDiscovery() returned true.
void discover(uint16_t handle) {
  static const ble_uuid128_t serviceUuid = uuid128(SERVICE_UUID);
  resetDiscovery();
  retriesLeft.store(kDiscoveryRetries);
  const int rc =
      ble_gattc_disc_svc_by_uuid(handle, &serviceUuid.u, onService, nullptr);
  if (rc != 0)
    fail(handle, "service discovery", rc);
}

// Bonding is switched on only between a security request this client sent on
// the owner's session and its result. At any other time a central that asks
// to pair gets an unbonded pairing that stores nothing, as in firmware without
// this screen, so it cannot fill the bond store or push the owner's bond out.
void allowBonding(bool allow) {
  portENTER_CRITICAL(&stateMux);
  ble_hs_cfg.sm_bonding = allow ? 1 : 0;
  ble_hs_cfg.sm_sc = allow ? 1 : 0;
  portEXIT_CRITICAL(&stateMux);
}

int requestSecurity(uint16_t handle) {
  allowBonding(true);
  const int rc = ble_gap_security_initiate(handle);
  if (rc != 0 && rc != BLE_HS_EALREADY)
    allowBonding(false);
  return rc;
}

bool hasBond(const ble_gap_conn_desc &description) {
  ble_store_key_sec key{};
  ble_store_value_sec value{};
  key.peer_addr = description.peer_id_addr;
  return ble_store_read_peer_sec(&key, &value) == 0 && value.ltk_present;
}

// Brings the link up as far as it can go without asking the rider anything:
// a bonded iPhone re-encrypts silently, an unbonded one waits for a tap.
void advance() {
  const uint16_t handle = connection.load();
  if (handle == BLE_HS_CONN_HANDLE_NONE) {
    setState(LinkState::NoPhone);
    return;
  }
  if (!wanted.load())
    return;
  const LinkState now = state.load();
  if (now == LinkState::Pairing || now == LinkState::Connecting ||
      now == LinkState::Ready)
    return;
  ble_gap_conn_desc description{};
  if (ble_gap_conn_find(handle, &description) != 0)
    return;
  if (description.sec_state.encrypted) {
    if (claimDiscovery())
      discover(handle);
    return;
  }
  if (!hasBond(description)) {
    setState(LinkState::NeedsPairing);
    return;
  }
  setState(LinkState::Pairing);
  const int rc = requestSecurity(handle);
  if (rc != 0 && rc != BLE_HS_EALREADY) {
    Serial.printf("AMS: encryption request failed rc=%d\n", rc);
    setState(LinkState::NeedsPairing);
  }
}

} // namespace

void configureSecurity() {
  // Just Works: the panel has no keypad, and the owner credential still
  // authenticates every session above the link. Bonding itself stays off
  // until requestSecurity() opens it for one pairing; stored bonds are kept.
  NimBLEDevice::setSecurityAuth(false, false, false);
  NimBLEDevice::setSecurityIOCap(BLE_HS_IO_NO_INPUT_OUTPUT);
}

void setWanted(bool value) {
  if (wanted.exchange(value) == value)
    return;
  if (value)
    advance();
}

void onSessionAuthenticated(uint16_t connHandle) {
  connection.store(connHandle);
  state.store(LinkState::NeedsPairing);
  retryAtMs.store(0);
  advance();
}

void onDisconnected() {
  allowBonding(false);
  connection.store(BLE_HS_CONN_HANDLE_NONE);
  remoteCommandHandle.store(0);
  retryAtMs.store(0);
  clearTrack();
  setState(LinkState::NoPhone);
}

void onGapEvent(const ble_gap_event *event) {
  if (event == nullptr)
    return;
  switch (event->type) {
  case BLE_GAP_EVENT_ENC_CHANGE: {
    const uint16_t handle = event->enc_change.conn_handle;
    allowBonding(false);
    if (!isCurrent(handle))
      return;
    if (event->enc_change.status != 0) {
      // Declined on the iPhone, or one side no longer has the bond.
      Serial.printf("AMS: encryption failed status=%d\n",
                    event->enc_change.status);
      setState(LinkState::NeedsPairing);
      return;
    }
    if (!wanted.load()) {
      // The Music screen was removed while iOS asked: leave "Confirm on
      // iPhone" so a screen added later starts from the encrypted link.
      LinkState pairing = LinkState::Pairing;
      state.compare_exchange_strong(pairing, LinkState::NeedsPairing);
      return;
    }
    if (claimDiscovery())
      discover(handle);
    return;
  }
  case BLE_GAP_EVENT_NOTIFY_RX: {
    const uint16_t handle = event->notify_rx.conn_handle;
    if (!isCurrent(handle) || event->notify_rx.om == nullptr)
      return;
    uint8_t data[200];
    const uint16_t available = OS_MBUF_PKTLEN(event->notify_rx.om);
    const uint16_t length =
        available < sizeof(data) ? available : sizeof(data);
    if (os_mbuf_copydata(event->notify_rx.om, 0, length, data) != 0)
      return;
    const uint16_t attribute = event->notify_rx.attr_handle;
    const uint32_t nowMs = millis();
    if (attribute == entityUpdate.value && entityUpdate.value != 0) {
      portENTER_CRITICAL(&stateMux);
      applyEntityUpdate(current, data, length, nowMs);
      portEXIT_CRITICAL(&stateMux);
    } else if (attribute == remoteCommand.value && remoteCommand.value != 0) {
      portENTER_CRITICAL(&stateMux);
      applySupportedCommands(current, data, length);
      portEXIT_CRITICAL(&stateMux);
    }
    return;
  }
  default:
    return;
  }
}

void requestPairing() {
  const uint16_t handle = connection.load();
  if (handle == BLE_HS_CONN_HANDLE_NONE || !wanted.load() ||
      state.load() != LinkState::NeedsPairing)
    return;
  setState(LinkState::Pairing);
  const int rc = requestSecurity(handle);
  if (rc != 0 && rc != BLE_HS_EALREADY) {
    Serial.printf("AMS: pairing request failed rc=%d\n", rc);
    setState(LinkState::NeedsPairing);
  }
}

void poll(uint32_t nowMs) {
  const uint32_t at = retryAtMs.load();
  if (at == 0 || static_cast<int32_t>(nowMs - at) < 0)
    return;
  retryAtMs.store(0);
  const uint16_t handle = connection.load();
  if (handle == BLE_HS_CONN_HANDLE_NONE ||
      state.load() != LinkState::Connecting)
    return;
  if (!wanted.load()) {
    // No retry is pending any more, so leave Connecting: a screen added
    // later starts over from the encrypted link.
    LinkState connecting = LinkState::Connecting;
    state.compare_exchange_strong(connecting, LinkState::NeedsPairing);
    return;
  }
  static const ble_uuid128_t serviceUuid = uuid128(SERVICE_UUID);
  const int rc =
      ble_gattc_disc_svc_by_uuid(handle, &serviceUuid.u, onService, nullptr);
  if (rc != 0)
    fail(handle, "service discovery", rc);
}

bool sendCommand(Command command) {
  const uint16_t handle = connection.load();
  const uint16_t attribute = remoteCommandHandle.load();
  if (handle == BLE_HS_CONN_HANDLE_NONE || attribute == 0 ||
      state.load() != LinkState::Ready)
    return false;
  const uint8_t value = static_cast<uint8_t>(command);
  const int rc = ble_gattc_write_flat(handle, attribute, &value, 1, nullptr,
                                      nullptr);
  if (rc != 0)
    Serial.printf("AMS: command %u failed rc=%d\n", unsigned(value), rc);
  return rc == 0;
}

LinkState linkState() { return state.load(); }

NowPlaying nowPlaying() {
  portENTER_CRITICAL(&stateMux);
  const NowPlaying copy = current;
  portEXIT_CRITICAL(&stateMux);
  return copy;
}

} // namespace apple_media

#else // no Music screen in this profile

namespace apple_media {
void configureSecurity() {}
void setWanted(bool) {}
void onSessionAuthenticated(uint16_t) {}
void onDisconnected() {}
void onGapEvent(const ble_gap_event *) {}
void requestPairing() {}
void poll(uint32_t) {}
bool sendCommand(Command) { return false; }
LinkState linkState() { return LinkState::NoPhone; }
NowPlaying nowPlaying() { return {}; }
} // namespace apple_media

#endif
