#include "apple_media_client.hpp"

#if defined(APPLE_MEDIA_CLIENT_ENABLED) && APPLE_MEDIA_CLIENT_ENABLED

#include <Arduino.h>
#include <NimBLEDevice.h>
#include <nimble/porting/nimble/include/nimble/nimble_port.h>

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
std::atomic<uint32_t> generation{0};
std::atomic<bool> canPair{false};
PairRequest pairRequest = nullptr;
ble_npl_event mediaEvent;
std::atomic<bool> eventPosted{false};
std::atomic<uint32_t> queuedCommandGeneration{0};
std::atomic<uint16_t> queuedCommand{0};
uint32_t discoveryEpoch = 0;
void *tag(bool command = false) {
  return reinterpret_cast<void *>(static_cast<uintptr_t>((discoveryEpoch << 1) | command));
}
bool currentCallback(uint16_t handle, void *argument) {
  return handle == connection.load() && generation.load() &&
      (reinterpret_cast<uintptr_t>(argument) >> 1) == discoveryEpoch;
}
void tick(ble_npl_event *);
void post() {
  if (!eventPosted.exchange(true))
    ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &mediaEvent);
}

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
      ble_gattc_write_flat(handle, attribute, data, length, onWritten, tag());
  if (rc != 0)
    fail(handle, "subscribe", rc);
}

int onWritten(uint16_t handle, const ble_gatt_error *error, ble_gatt_attr *,
              void *argument) {
  if (!currentCallback(handle, argument))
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
  if (!currentCallback(handle, argument)) return 0;
  auto *characteristic = (reinterpret_cast<uintptr_t>(argument) & 1U)
      ? &remoteCommand : &entityUpdate;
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
                                           tag(true));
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
                     const ble_gatt_chr *found, void *argument) {
  if (!currentCallback(handle, argument))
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
                                         tag());
  if (rc != 0)
    fail(handle, "descriptor discovery", rc);
  return 0;
}

int onService(uint16_t handle, const ble_gatt_error *error,
              const ble_gatt_svc *service, void *argument) {
  if (!currentCallback(handle, argument))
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
                                         onCharacteristic, tag());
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
      ble_gattc_disc_svc_by_uuid(handle, &serviceUuid.u, onService, tag());
  if (rc != 0)
    fail(handle, "service discovery", rc);
}

void advance() {
  const uint16_t handle = connection.load();
  if (handle == BLE_HS_CONN_HANDLE_NONE || !wanted.load()) return;
  if (claimDiscovery()) discover(handle);
}

void tick(ble_npl_event *) {
  eventPosted.store(false);
  const uint16_t command = queuedCommand.exchange(0);
  const uint16_t handle = connection.load();
  if (!wanted.load() || handle == BLE_HS_CONN_HANDLE_NONE) return;
  if (command && queuedCommandGeneration.load() == generation.load() &&
      state.load() == LinkState::Ready) {
    const uint8_t value = static_cast<uint8_t>(command - 1);
    const int rc = ble_gattc_write_flat(handle, remoteCommandHandle.load(),
                                        &value, 1, nullptr, nullptr);
    if (rc != 0) Serial.printf("AMS: command failed rc=%d\n", rc);
  }
  const auto at = retryAtMs.load();
  if (at && static_cast<int32_t>(millis() - at) >= 0 &&
      state.load() == LinkState::Connecting) {
    retryAtMs.store(0);
    static const ble_uuid128_t serviceUuid = uuid128(SERVICE_UUID);
    const int rc = ble_gattc_disc_svc_by_uuid(handle, &serviceUuid.u, onService, tag());
    if (rc != 0) fail(handle, "service discovery", rc);
  } else if (state.load() == LinkState::NeedsPairing) {
    advance();
  }
}

} // namespace

void configureSecurity() {
  NimBLEDevice::setSecurityAuth(false, false, false);
  NimBLEDevice::setSecurityIOCap(BLE_HS_IO_NO_INPUT_OUTPUT);
  ble_npl_event_init(&mediaEvent, tick, nullptr);
}

void configurePairRequest(PairRequest request) { pairRequest = request; }

void setWanted(bool value) {
  if (wanted.exchange(value) != value && value && generation.load()) post();
}

void updateLinks(const ble_link_snapshot::Link &media, bool mayPair, bool pairing) {
  canPair.store(mayPair);
  if (media.generation != generation.load() || media.handle != connection.load()) {
    generation.store(0);
    ++discoveryEpoch;
    discoveryEpoch &= 0x7fffffffU;
    resetDiscovery();
    queuedCommand.store(0);
    retryAtMs.store(0);
    clearTrack();
    connection.store(media.handle);
    generation.store(media.generation);
    setState(media.connected ? LinkState::NeedsPairing : LinkState::NoPhone);
    if (media.connected) advance();
  }
  if (!media.connected)
    setState(pairing ? LinkState::Pairing :
             mayPair ? LinkState::NeedsPairing : LinkState::NoPhone);
}

void linkClosed(ble_link_snapshot::Key link) {
  if (link.generation == generation.load() && link.handle == connection.load())
    updateLinks({}, false, false);
}

void onGapEvent(const ble_gap_event *event) {
  if (!event || !generation.load() || !wanted.load()) return;
  switch (event->type) {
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
  if (pairRequest && wanted.load() && canPair.load() &&
      state.load() == LinkState::NeedsPairing)
    pairRequest();
}

void poll(uint32_t nowMs) {
  const auto at = retryAtMs.load();
  if (at && wanted.load() && static_cast<int32_t>(nowMs - at) >= 0) post();
}

bool sendCommand(Command command) {
  const auto epoch = generation.load();
  if (!epoch || !wanted.load() || !remoteCommandHandle.load() ||
      state.load() != LinkState::Ready || queuedCommand.load())
    return false;
  queuedCommandGeneration.store(epoch);
  queuedCommand.store(static_cast<uint16_t>(command) + 1);
  post();
  return true;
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
void configurePairRequest(PairRequest) {}
void updateLinks(const ble_link_snapshot::Link &, bool, bool) {}
void linkClosed(ble_link_snapshot::Key) {}
void onGapEvent(const ble_gap_event *) {}
void requestPairing() {}
void poll(uint32_t) {}
bool sendCommand(Command) { return false; }
LinkState linkState() { return LinkState::NoPhone; }
NowPlaying nowPlaying() { return {}; }
} // namespace apple_media

#endif
