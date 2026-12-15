#pragma once

#include "device_ownership_crypto.hpp"
#include "device_ownership_crypto_resource.hpp"
#include "ride_controller_lease.hpp"
#include "ble_link_snapshot.hpp"

#include <array>
#include <cstdint>
#include <string>
#include <vector>

#include "ride_ble_protocol.generated.hpp"

class Preferences;

namespace device_ownership {

constexpr uint8_t PROTOCOL_VERSION = 2;
constexpr size_t MAX_DEVICE_NAME_BYTES = 24;
constexpr uint32_t PAIRING_SESSION_TIMEOUT_MS = 120000;
constexpr size_t AUTHENTICATED_FRAME_OVERHEAD =
    ride_ble_protocol_generated::PROTECTED_FRAME_OVERHEAD;

using AuthenticatedChannel = ride_ble_protocol_generated::ProtectedChannel;

enum class Event {
  None,
  PairingStarted,
  Paired,
  Authenticated,
  Renamed,
  Unpaired,
  WatchControllerStaged,
  WatchControllerCommitted,
  WatchControllerRevoked,
  LeaseReleased,
  SessionEnded,
};

using SessionRole = ride_ble_protocol_generated::ControllerRole;

struct CommandResult {
  bool matched = false;
  Event event = Event::None;
  std::string response;
  bool receiptQueued = false;
};

// Read-only immutable physical identity, using the exact ownership derivation.
// This does not load/create credentials or authorize a BLE session. Boot storage
// recovery uses it before BLE starts; failures return false/an empty string.
bool deriveHardwareDeviceId(DeviceId &deviceId);
std::string hardwareDeviceIdHex();

using LinkKey = ble_link_snapshot::Key;
enum class WriteKind : uint8_t {
  RideState, MapPosition, RidePosition, OwnerControl, OwnerOperation, Capabilities
};

// Runtime ownership stays under the same lock as the credentials. Every
// access to a session requires its physical link generation.
class DeviceOwnership {
public:
  using ReceiptSink = void (*)(LinkKey, const std::string &);
  void setReceiptSink(ReceiptSink sink) { receiptSink_ = sink; }
  bool begin();
  void configureLeaseProtocol(bool enabled, bool allowWatch,
                              uint32_t watchReservationMs) {
    explicitLeaseProtocol_ = enabled;
    allowWatch_ = allowWatch;
    rideLease_.setReservationDuration(enabled ? watchReservationMs : 0);
  }

  bool openLink(LinkKey link);
  void closeLink(LinkKey link, uint32_t nowMs);
  void process(uint32_t nowMs);

  CommandResult handle(const std::string &payload, uint32_t nowMs,
                       LinkKey link, bool ownerBusy = false);
  bool armPairingConfirmation(uint32_t pairingGeneration);
  bool confirmPairingOnDevice();
  bool cancelPairingOnDevice() {
    if (!pairingActive_) return false;
    clearPairing();
    return true;
  }
  bool clearOwner();
  bool unwrapAuthenticatedPayload(AuthenticatedChannel channel,
                                  const std::string &frame,
                                  std::string &payload, LinkKey link);
  bool protectAuthenticatedPayload(AuthenticatedChannel channel,
                                   const std::string &payload,
                                   std::string &frame, LinkKey link);
  bool authorizeRideWrite(AuthenticatedChannel channel, uint32_t nowMs,
                          LinkKey link, WriteKind kind = WriteKind::RideState);
  uint32_t authenticatedRideLeaseGeneration(uint32_t nowMs, LinkKey link);
  uint32_t rideLeaseGeneration(uint32_t nowMs) {
    return rideLease_.isActive(nowMs) ? rideLease_.generation() : 0;
  }
  LinkKey rideWriter(uint32_t nowMs);
  LinkKey linkFor(SessionRole role) const;
  bool watchLeads(uint32_t nowMs) { return rideLease_.watchLeads(nowMs); }
  void declareExplicitLease(LinkKey link);
  bool isExplicit(LinkKey link) const;
  SessionRole sessionRole(LinkKey link) const;
  uint64_t sessionId(LinkKey link) const;
  bool isOwnerSession(LinkKey link) const {
    return sessionRole(link) == SessionRole::Owner;
  }
  bool isWatchRideSession(LinkKey link) const {
    return sessionRole(link) == SessionRole::WatchRide;
  }
  bool isSessionAuthenticated(LinkKey link) const { return sessionId(link) != 0; }
  uint64_t authenticatedOwnerSessionId() const {
    return sessionId(linkFor(SessionRole::Owner));
  }
  bool hasWatchController() const { return watchControllerActive_; }
  bool watchControllerSubsystemReady() const {
    return watchControllerStorageValid_;
  }
#ifdef DEVICE_OWNERSHIP_HOST_TEST
  // The original single-link wire vectors have no simulated GAP layer.
  static constexpr LinkKey testLink{0, 1};
  DeviceOwnership() { openLink(testLink); }
  void resetConnection() {
    closeLink(testLink, 0);
    openLink(testLink);
  }
  CommandResult handle(const std::string &payload, uint32_t nowMs) {
    return handle(payload, nowMs, testLink);
  }
  bool unwrapAuthenticatedPayload(AuthenticatedChannel c, const std::string &f,
                                  std::string &p) {
    return unwrapAuthenticatedPayload(c, f, p, testLink);
  }
  bool protectAuthenticatedPayload(AuthenticatedChannel c, const std::string &p,
                                   std::string &f) {
    return protectAuthenticatedPayload(c, p, f, testLink);
  }
  bool authorizeRideWrite(AuthenticatedChannel c, uint32_t nowMs) {
    return authorizeRideWrite(c, nowMs, testLink);
  }
  uint32_t authenticatedRideLeaseGeneration(uint32_t nowMs) {
    return authenticatedRideLeaseGeneration(nowMs, testLink);
  }
  bool isSessionAuthenticated() const { return isSessionAuthenticated(testLink); }
  bool isOwnerSession() const { return isOwnerSession(testLink); }
  bool isWatchRideSession() const { return isWatchRideSession(testLink); }
  SessionRole sessionRole() const { return sessionRole(testLink); }
  void setAuthenticatedSessionKeysForTesting(const OwnerKey &writeKey,
                                             const OwnerKey &notifyKey) {
    auto &session = connection(testLink)->session;
    session = {};
    session.writeKey = writeKey;
    session.notifyKey = notifyKey;
    session.role = SessionRole::Owner;
    session.controllerId[0] = 1;
    session.id = 1;
    rideLease_.claim(session.identity(), 0);
  }
#endif

  bool isClaimed() const { return claimed_; }
  bool hasValidOwnerRecord() const {
    return initialized_ && deviceIdIntegrityValid_ && claimed_ &&
           ownerRecordValid_;
  }
  // Returns false whenever ownership storage is uninitialized, corrupt, or
  // locked so callers fail closed instead of treating raw NVS keys as
  // authority or wiping bonds during storage faults.
  bool validOwnerState(OwnerId &ownerId) const {
    ownerId.fill(0);
    if (!initialized_ || !deviceIdIntegrityValid_) return false;
    if (!claimed_) return !ownerRecordValid_;
    if (!ownerRecordValid_) return false;
    ownerId = ownerId_;
    return true;
  }
  bool allowsLegacyAuthentication() const {
    return legacyAuthenticationAllowed_;
  }
  const DeviceId &deviceId() const { return deviceId_; }
  const std::string &deviceName() const { return deviceName_; }
  std::string deviceIdHex() const;
  std::string advertisedName() const;
  std::vector<uint8_t> advertisementManufacturerData() const;

  bool hasPairingCode() const { return pairingActive_; }
  bool isPairingConfirmedOnDevice() const {
    return pairingActive_ && pairingConfirmedOnDevice_;
  }
  uint32_t pairingCode() const { return pendingPairing_.comparisonCode; }
  uint32_t pairingGeneration() const { return pairingGeneration_; }

private:
  ReceiptSink receiptSink_ = nullptr;
  bool loadOrCreateDeviceId();
  bool loadOwner();
  bool persistOwner();
  bool loadWatchController();
  bool persistStagedWatchController();
  bool commitStagedWatchController();
  bool revokeWatchController(const std::array<uint8_t, 16> &controllerId);
  bool clearWatchControllerStorage(Preferences &preferences);
  void clearStagedWatchControllerMemory();
  void clearActiveWatchControllerMemory();
  struct Session {
    OwnerKey writeKey{};
    OwnerKey notifyKey{};
    SessionRole role = SessionRole::None;
    std::array<uint8_t, 16> controllerId{};
    uint64_t id = 0;
    bool explicitLease = false;
    std::array<uint32_t, 9> inbound{};
    std::array<uint32_t, 9> outbound{};
    ride_controller_lease::ControllerIdentity identity() const;
  };
  struct Challenge {
    SessionRole role = SessionRole::None;
    std::array<uint8_t, 16> controllerId{};
    char clientNonce[33]{};
    char serverNonce[33]{};
  };
  struct Connection {
    LinkKey link{};
    Session session{};
    Challenge pending{};
  };
  std::array<Connection, ble_link_snapshot::kMaxLinks> connections_{};
  Connection *connection(LinkKey link);
  const Connection *connection(LinkKey link) const;
  bool explicitLeaseProtocol_ = false;
  bool allowWatch_ = true;
  void endSession(Connection &c, uint32_t nowMs, bool requested);
  void clearSessions();
  bool beginAuthenticatedSession(Connection &c, SessionRole role,
                                 const std::array<uint8_t, 16> &controllerId,
                                 const OwnerKey &credentialKey,
                                 const char *writeLabel,
                                 const char *notifyLabel,
                                 const std::string &sessionContext,
                                 bool claimOwnerLease,
                                 uint32_t nowMs);
  bool clearOwnerStorage(bool preserveSession, bool preserveRevocationReceipt);
  void lockOwnerState();
  bool persistRevocationReceipt(const OwnerId &ownerId,
                                const std::array<uint8_t, 16> &nonce,
                                const std::array<uint8_t, 32> &proof);
  bool clearRevocationReceipt(Preferences &preferences);
  void clearPairing();
  std::string defaultDeviceName() const;
  bool setDeviceName(const std::string &name);

  DeviceId deviceId_{};
  OwnerId ownerId_{};
  OwnerKey ownerKey_{};
  std::string deviceName_;
  bool initialized_ = false;
  bool claimed_ = false;
  bool ownerRecordValid_ = false;
  bool legacyAuthenticationAllowed_ = false;
  bool deviceIdIntegrityValid_ = true;

  std::array<uint8_t, 16> watchControllerId_{};
  OwnerKey watchControllerKey_{};
  std::array<uint8_t, 16> stagedWatchControllerId_{};
  OwnerKey stagedWatchControllerKey_{};
  std::array<uint8_t, 16> stagedWatchChallenge_{};
  bool watchControllerActive_ = false;
  bool stagedWatchControllerValid_ = false;
  bool watchControllerStorageValid_ = true;
  uint8_t activeWatchControllerSlot_ = 0;
  ride_controller_lease::RideControllerLease rideLease_{};

  PairingKeyAgreement pairingKey_;
  PairingMaterial pendingPairing_{};
  OwnerId pendingOwnerId_{};
  PublicKey pendingAppPublicKey_{};
  PublicKey pendingDevicePublicKey_{};
  std::string pendingDeviceName_;
  uint32_t pairingStartedMs_ = 0;
  uint32_t pairingGeneration_ = 0;
  uint32_t armedPairingGeneration_ = 0;
  bool pairingActive_ = false;
  bool pairingConfirmedOnDevice_ = false;
  bool pairingAttemptedOnConnection_ = false;

  OwnerId revokedOwnerId_{};
  std::array<uint8_t, 16> revocationNonce_{};
  std::array<uint8_t, 32> revocationProof_{};
  bool revocationReceiptValid_ = false;

};

std::string hexEncode(const uint8_t *data, size_t length);
bool hexDecode(const std::string &hex, uint8_t *out, size_t length);
bool isValidDeviceName(const std::string &name);

} // namespace device_ownership
