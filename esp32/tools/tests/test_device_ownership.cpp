#include "../../lib/ble_navigation/device_ownership.hpp"
#include "../../lib/ble_navigation/device_language_setting.hpp"
#include "../../lib/ble_navigation/authenticated_workout_telemetry.hpp"
#include "../../lib/ble_navigation/ble_connection_policy.hpp"
#include "../../lib/ble_navigation/disconnected_shutdown_policy.hpp"
#include "../../lib/ble_navigation/ownership_button_policy.hpp"
#include "../../lib/ble_navigation/ownership_ui_dispatch_policy.hpp"
#include "../../lib/apple_media/music_bond_policy.hpp"
#include "../../lib/gui/src/preConnectionPresentation.hpp"
#include "host_stubs/Preferences.h"

#include <array>
#include <cassert>
#include <cctype>
#include <cstring>
#include <fstream>
#include <iostream>
#include <iterator>
#include <mbedtls/gcm.h>
#include <string>
#include <vector>

using namespace device_ownership;

static std::string sharedFixtureValue(const std::string &key) {
  std::ifstream fixture("../docs/device-ownership-test-vectors.json");
  assert(fixture.good());
  const std::string json((std::istreambuf_iterator<char>(fixture)),
                         std::istreambuf_iterator<char>());
  const std::string prefix = "\"" + key + "\": \"";
  const size_t start = json.find(prefix);
  assert(start != std::string::npos);
  const size_t valueStart = start + prefix.size();
  const size_t end = json.find('"', valueStart);
  assert(end != std::string::npos);
  return json.substr(valueStart, end - valueStart);
}

static std::vector<std::string> split(const std::string &value) {
  std::vector<std::string> parts;
  size_t start = 0;
  while (start <= value.size()) {
    const size_t end = value.find('|', start);
    parts.push_back(value.substr(start, end - start));
    if (end == std::string::npos) break;
    start = end + 1;
  }
  return parts;
}

static std::string proof(const OwnerKey &key, const std::string &message) {
  std::array<uint8_t, 32> digest{};
  assert(hmacSha256(key.data(), key.size(),
                    reinterpret_cast<const uint8_t *>(message.data()),
                    message.size(), digest.data()));
  return hexEncode(digest.data(), digest.size());
}

static std::string binary(const std::string &hex) {
  std::string result(hex.size() / 2, '\0');
  assert(hexDecode(hex, reinterpret_cast<uint8_t *>(result.data()),
                   result.size()));
  return result;
}

static OwnerKey keyFromHex(const std::string &hex) {
  OwnerKey result{};
  assert(hexDecode(hex, result.data(), result.size()));
  return result;
}

static OwnerKey sessionKey(const OwnerKey &ownerKey, const char *label,
                           const std::string &context) {
  OwnerKey result{};
  const std::string message = std::string(label) + "|" + context;
  assert(hmacSha256(ownerKey.data(), ownerKey.size(),
                    reinterpret_cast<const uint8_t *>(message.data()),
                    message.size(), result.data()));
  return result;
}

static std::string writeFrame(const OwnerKey &writeKey,
                              AuthenticatedChannel channel, uint32_t sequence,
                              const std::string &plaintext) {
  const uint8_t channelByte = static_cast<uint8_t>(channel);
  const uint8_t sequenceBytes[4] = {
      static_cast<uint8_t>(sequence >> 24),
      static_cast<uint8_t>(sequence >> 16),
      static_cast<uint8_t>(sequence >> 8), static_cast<uint8_t>(sequence)};
  const std::array<uint8_t, 12> nonce = {
      channelByte, 0, 0, 0, 0, 0, 0, 0, sequenceBytes[0], sequenceBytes[1],
      sequenceBytes[2], sequenceBytes[3]};
  std::string aad = "write2|";
  aad.push_back(static_cast<char>(channelByte));
  aad.append(reinterpret_cast<const char *>(sequenceBytes), 4);
  std::string ciphertext(plaintext.size(), '\0');
  std::array<uint8_t, 16> tag{};
  mbedtls_gcm_context context;
  mbedtls_gcm_init(&context);
  assert(mbedtls_gcm_setkey(&context, MBEDTLS_CIPHER_ID_AES, writeKey.data(),
                            256) == 0);
  assert(mbedtls_gcm_crypt_and_tag(
             &context, MBEDTLS_GCM_ENCRYPT, plaintext.size(), nonce.data(),
             nonce.size(), reinterpret_cast<const uint8_t *>(aad.data()),
             aad.size(), reinterpret_cast<const uint8_t *>(plaintext.data()),
             reinterpret_cast<uint8_t *>(ciphertext.data()), tag.size(),
             tag.data()) == 0);
  mbedtls_gcm_free(&context);
  std::string frame = "S2";
  frame.append(reinterpret_cast<const char *>(sequenceBytes), 4);
  frame.append(ciphertext);
  frame.append(reinterpret_cast<const char *>(tag.data()), tag.size());
  return frame;
}

struct AppPairing {
  PairingKeyAgreement agreement;
  OwnerId ownerId{};
  PublicKey publicKey{};

  explicit AppPairing(uint8_t privateTail) {
    uint8_t privateKey[32]{};
    privateKey[31] = privateTail;
    assert(agreement.setPrivateKeyForTesting(privateKey));
    assert(agreement.publicKey(publicKey));
    for (size_t index = 0; index < ownerId.size(); index++)
      ownerId[index] = static_cast<uint8_t>(0xA0 + index);
  }

  std::string command() const {
    return "PAIR|" + hexEncode(ownerId.data(), ownerId.size()) + "|" +
           hexEncode(publicKey.data(), publicKey.size());
  }

  PairingMaterial material(const CommandResult &response) {
    const auto parts = split(response.response);
    assert(parts.size() == 3 && parts[0] == "PAIRING");
    DeviceId deviceId{};
    PublicKey devicePublic{};
    assert(hexDecode(parts[1], deviceId.data(), deviceId.size()));
    assert(hexDecode(parts[2], devicePublic.data(), devicePublic.size()));
    PairingMaterial result{};
    assert(agreement.derive(devicePublic, deviceId, ownerId, publicKey,
                            devicePublic, result));
    return result;
  }

  std::string confirm(const PairingMaterial &material,
                      const std::string &name) const {
    std::array<uint8_t, 32> digest{};
    std::array<uint8_t, 6 + TRANSCRIPT_HASH_SIZE> message{};
    std::memcpy(message.data(), "claim|", 6);
    std::memcpy(message.data() + 6, material.transcriptHash.data(),
                material.transcriptHash.size());
    assert(hmacSha256(material.ownerKey.data(), material.ownerKey.size(),
                      message.data(), message.size(), digest.data()));
    return "CONFIRM|" + hexEncode(ownerId.data(), ownerId.size()) + "|" +
           hexEncode(digest.data(), digest.size()) + "|" +
           hexEncode(reinterpret_cast<const uint8_t *>(name.data()),
                     name.size());
  }
};

static void assertMatchedFailureQueuesClearedUiSnapshot(
    const CommandResult &result, const DeviceOwnership &ownership) {
  assert(result.matched);
  assert(result.event == Event::None);

  ownership_button_policy::ComparisonRenderGate renderGate;
  renderGate.request(41);
  renderGate.displayFlushed();
  assert(renderGate.renderedGeneration() == 41);

  int eventDispatches = 0;
  int queuedSnapshots = 0;
  pre_connection_presentation::Phase presentedPhase =
      pre_connection_presentation::Phase::PairingConfirmed;
  const bool handled = ownership_ui_dispatch_policy::dispatchMatchedCommand(
      result.matched, result.event,
      [&](Event event) {
        eventDispatches++;
        assert(event == Event::None);
      },
      [&] {
        queuedSnapshots++;
        const bool pairingActive = ownership.hasPairingCode();
        const pre_connection_presentation::Snapshot snapshot{
            ownership.isClaimed(), true, false, pairingActive,
            ownership.isPairingConfirmedOnDevice(),
            pairingActive ? ownership.pairingCode() : 0};
        pre_connection_presentation::presentThenUpdateComparisonGate(
            snapshot,
            pairingActive ? ownership.pairingGeneration() : 0,
            [&](const pre_connection_presentation::Snapshot &,
                pre_connection_presentation::Phase phase) {
              presentedPhase = phase;
            },
            [&](uint32_t generation) { renderGate.request(generation); },
            [&] { renderGate.cancel(); });
      });

  assert(handled);
  assert(eventDispatches == 1);
  assert(queuedSnapshots == 1);
  assert(presentedPhase !=
         pre_connection_presentation::Phase::PairingComparison);
  assert(presentedPhase != pre_connection_presentation::Phase::PairingConfirmed);
  assert(renderGate.renderedGeneration() == 0);
}

// An unauthenticated client keeps the link for 120 s while a pairing code is
// open, otherwise 12 s, counted from the link's acceptance or from ownership
// registration on it. Counting from the connection cut a new owner off before
// OWNER/PROOF whenever the physical confirmation came more than 12 s in.
static void testUnauthenticatedDeadline() {
  using ble_connection_policy::unauthenticatedDeadlinePassed;
  const uint32_t connectedMs = 1000;
  assert(!unauthenticatedDeadlinePassed(connectedMs + 12000, connectedMs, false));
  assert(unauthenticatedDeadlinePassed(connectedMs + 12001, connectedMs, false));
  assert(!unauthenticatedDeadlinePassed(connectedMs + 120000, connectedMs, true));
  assert(unauthenticatedDeadlinePassed(connectedMs + 120001, connectedMs, true));
  // Confirmed and registered 15 s in: the connection anchor has run out; the
  // restarted window covers authentication, and only for 12 s.
  const uint32_t registeredMs = connectedMs + 15000;
  assert(unauthenticatedDeadlinePassed(registeredMs + 100, connectedMs, false));
  assert(!unauthenticatedDeadlinePassed(registeredMs + 100, registeredMs, false));
  assert(!unauthenticatedDeadlinePassed(registeredMs + 12000, registeredMs, false));
  assert(unauthenticatedDeadlinePassed(registeredMs + 12001, registeredMs, false));
  // A registration late in the comparison still gets 12 s, not the 120 s.
  const uint32_t lateRegistrationMs = connectedMs + 110000;
  assert(unauthenticatedDeadlinePassed(lateRegistrationMs + 12001,
                                       lateRegistrationMs, false));
  // A restart stored by another task after `now` was read is a window that
  // just began, not one that expired 49 days ago.
  assert(!unauthenticatedDeadlinePassed(registeredMs, registeredMs + 5, false));
  assert(!unauthenticatedDeadlinePassed(registeredMs, registeredMs + 5, true));
  // millis() wraps after about 49.7 days.
  const uint32_t beforeWrapMs = 0xFFFFF000u;
  assert(!unauthenticatedDeadlinePassed(beforeWrapMs + 12000u, beforeWrapMs,
                                        false));
  assert(unauthenticatedDeadlinePassed(beforeWrapMs + 12001u, beforeWrapMs,
                                       false));
}

int main() {
  int unmatchedCallbacks = 0;
  assert(!ownership_ui_dispatch_policy::dispatchMatchedCommand(
      false, Event::None, [&](Event) { unmatchedCallbacks++; },
      [&] { unmatchedCallbacks++; }));
  assert(unmatchedCallbacks == 0);

  assert(disconnected_shutdown_policy::effectiveTimeoutSeconds(120, true) ==
         120);
  assert(disconnected_shutdown_policy::effectiveTimeoutSeconds(120, false) ==
         600);
  assert(disconnected_shutdown_policy::effectiveTimeoutSeconds(600, false) ==
         600);
  assert(disconnected_shutdown_policy::effectiveTimeoutSeconds(0, false) ==
         0);
  disconnected_shutdown_policy::Tracker shutdownTracker;
  auto shutdownResult = shutdownTracker.update(100, false, 120, false);
  assert(shutdownResult.action ==
         disconnected_shutdown_policy::Action::CountdownStarted);
  assert(shutdownResult.timeoutSeconds == 600);
  assert(shutdownResult.waitingForRegistration);
  shutdownResult = shutdownTracker.update(600099, false, 120, false);
  assert(shutdownResult.action == disconnected_shutdown_policy::Action::None);
  shutdownResult = shutdownTracker.update(600100, false, 120, false);
  assert(shutdownResult.action ==
         disconnected_shutdown_policy::Action::ShutdownDue);
  shutdownResult = shutdownTracker.update(600101, false, 120, false);
  assert(shutdownResult.action ==
         disconnected_shutdown_policy::Action::ShutdownRetry);

  shutdownResult = shutdownTracker.update(700000, true, 120, false);
  assert(shutdownResult.action == disconnected_shutdown_policy::Action::None);
  shutdownResult = shutdownTracker.update(700001, false, 120, true);
  assert(shutdownResult.action ==
         disconnected_shutdown_policy::Action::CountdownStarted);
  assert(shutdownResult.timeoutSeconds == 120);
  assert(!shutdownResult.waitingForRegistration);
  shutdownResult = shutdownTracker.update(800001, false, 0, true);
  assert(shutdownResult.action == disconnected_shutdown_policy::Action::None);
  shutdownResult = shutdownTracker.update(900001, false, 120, true);
  assert(shutdownResult.action ==
         disconnected_shutdown_policy::Action::CountdownStarted);
  shutdownResult = shutdownTracker.update(950001, false, 300, true);
  assert(shutdownResult.action ==
         disconnected_shutdown_policy::Action::CountdownStarted);
  shutdownResult = shutdownTracker.update(1250001, false, 300, true);
  assert(shutdownResult.action ==
         disconnected_shutdown_policy::Action::ShutdownDue);
  shutdownResult = shutdownTracker.update(1300000, false, 600, false);
  assert(shutdownResult.action ==
         disconnected_shutdown_policy::Action::CountdownStarted);
  shutdownResult = shutdownTracker.update(1400000, false, 600, true);
  assert(shutdownResult.action ==
         disconnected_shutdown_policy::Action::CountdownStarted);
  assert(ble_connection_policy::accepts(
      ble_connection_policy::noConnection, 7));
  assert(ble_connection_policy::accepts(7, 7));
  assert(!ble_connection_policy::accepts(7, 8));
  assert(ble_connection_policy::tearsDownSession(7, 7));
  assert(!ble_connection_policy::tearsDownSession(7, 8));
  uint16_t activeHandle = ble_connection_policy::noConnection;
  int sessionResets = 0;
  assert(ble_connection_policy::beginSession(
      activeHandle, 7, [&] {
        sessionResets++;
        return true;
      }));
  assert(activeHandle == 7 && sessionResets == 1);
  assert(!ble_connection_policy::beginSession(
      activeHandle, 8, [&] {
        sessionResets++;
        return true;
      }));
  assert(activeHandle == 7 && sessionResets == 1);
  assert(!ble_connection_policy::endSession(
      activeHandle, 8, [&] {
        sessionResets++;
        return true;
      }));
  assert(activeHandle == 7 && sessionResets == 1);
  assert(ble_connection_policy::endSession(
      activeHandle, 7, [&] {
        sessionResets++;
        return true;
      }));
  assert(activeHandle == ble_connection_policy::noConnection &&
         sessionResets == 2);
  testUnauthenticatedDeadline();
  int bootConfirmations = 0;
  int bootFallbacks = 0;
  assert(ownership_button_policy::handleShortPress(
      [&] {
        bootConfirmations++;
        return true;
      },
      [&] { bootFallbacks++; }));
  assert(bootConfirmations == 1 && bootFallbacks == 0);
  int powerConfirmations = 0;
  int powerFallbacks = 0;
  assert(ownership_button_policy::handleShortPress(
      [&] {
        powerConfirmations++;
        return true;
      },
      [&] { powerFallbacks++; }));
  assert(powerConfirmations == 1 && powerFallbacks == 0);
  assert(!ownership_button_policy::handleShortPress(
      [] { return false; }, [&] { powerFallbacks++; }));
  assert(powerFallbacks == 1);
  assert(!ownership_button_policy::shouldRecoverOwner(7999, false));
  assert(ownership_button_policy::shouldRecoverOwner(8000, false));
  assert(!ownership_button_policy::shouldRecoverOwner(9000, true));

  ownership_button_policy::ComparisonRenderGate renderGate;
  renderGate.request(7);
  assert(renderGate.renderedGeneration() == 0);
  assert(!renderGate.consumeRendered(7));
  renderGate.displayFlushed();
  assert(renderGate.renderedGeneration() == 7);
  // A duplicate UI snapshot must not revoke an already-rendered comparison.
  renderGate.request(7);
  assert(renderGate.renderedGeneration() == 7);
  assert(!renderGate.consumeRendered(8));
  assert(renderGate.consumeRendered(7));
  assert(renderGate.renderedGeneration() == 0);

  ownership_button_policy::FreshBootButtonGate bootGate;
  bootGate.arm();
  assert(bootGate.blocksInput(true, 100, 50));
  assert(bootGate.blocksInput(false, 110, 50));
  assert(bootGate.blocksInput(false, 159, 50));
  assert(bootGate.blocksInput(false, 160, 50));
  // After the stale press is released and debounced, the very next fresh
  // press passes the gate and can confirm pairing.
  assert(!bootGate.blocksInput(true, 200, 50));

  ownership_button_policy::FreshPowerButtonGate powerGate;
  powerGate.arm(7);
  // Releasing a button held before arming must not confirm pairing.
  assert(!powerGate.acceptEvents(7, false, true, true));
  assert(!powerGate.acceptEvents(8, true, true, true));
  assert(!powerGate.acceptEvents(7, true, false, false));
  assert(powerGate.acceptEvents(7, false, true, true));
  assert(!powerGate.acceptEvents(7, false, true, true));
  assert(powerGate.acceptEvents(7, true, true, true));
  powerGate.arm(8);
  // A complete fresh tap can be reported in one PMU status read.
  assert(powerGate.acceptEvents(8, true, true, true));

  assert(isValidDeviceName("Chris' bike"));
  assert(isValidDeviceName("Chris' \xF0\x9F\x9A\xB2"));
  assert(!isValidDeviceName(std::string("\xC0\xAF", 2)));
  assert(!isValidDeviceName(std::string("\xED\xA0\x80", 3)));
  preferences_test::reset();
  DeviceOwnership device;
  assert(device.begin());
  assert(!device.isClaimed());
  assert(!device.allowsLegacyAuthentication());
  assert(!device.confirmPairingOnDevice());
  const auto unclaimedAdvertisement = device.advertisementManufacturerData();
  assert(unclaimedAdvertisement.size() == 8);
  assert(hexEncode(unclaimedAdvertisement.data(),
                   unclaimedAdvertisement.size()) ==
         sharedFixtureValue("advertisementUnclaimed"));
  const std::string stableId = device.deviceIdHex();
  assert(stableId == sharedFixtureValue("deviceID"));
  // Without an owner the device advertises "Bicino" and the last four digits
  // of its ID, the same four the app shows as "Device 158D".
  std::string unregisteredName = "Bicino ";
  for (const char digit : stableId.substr(stableId.size() - 4)) {
    unregisteredName += static_cast<char>(
        std::toupper(static_cast<unsigned char>(digit)));
  }
  assert(unregisteredName == "Bicino 158D");
  assert(device.advertisedName() == unregisteredName);
  assert(device.deviceName() == unregisteredName);

  AppPairing firstApp(1);
  assert(device.handle("PAIR|bad|bad", 9).response ==
         "ERROR|invalid_pairing_request");
  const auto firstPair = device.handle(firstApp.command(), 10);
  assert(firstPair.event == Event::PairingStarted);
  assert(device.hasPairingCode());
  assert(!device.isPairingConfirmedOnDevice());
  const uint32_t firstPairingGeneration = device.pairingGeneration();
  assert(firstPairingGeneration != 0);

  // A BOOT/PWR event latched before the comparison is rendered cannot confirm
  // the new pairing generation. Only a fresh post-render press can do so.
  assert(!device.confirmPairingOnDevice());
  assert(!device.armPairingConfirmation(firstPairingGeneration + 1));
  assert(!device.confirmPairingOnDevice());

  AppPairing replacement(2);
  const auto replacementPair = device.handle(replacement.command(), 20);
  assert(replacementPair.response == "ERROR|pairing_attempt_already_used");
  const auto firstMaterial = firstApp.material(firstPair);
  const auto premature =
      device.handle(firstApp.confirm(firstMaterial, "Cargo bike"), 21);
  assert(premature.response == "ERROR|physical_confirmation_required");

  assert(device.armPairingConfirmation(firstPairingGeneration));
  assert(device.confirmPairingOnDevice());
  assert(device.isPairingConfirmedOnDevice());
  assert(!device.confirmPairingOnDevice());
  const auto paired =
      device.handle(firstApp.confirm(firstMaterial, "Cargo bike"), 22);
  assert(paired.event == Event::Paired);
  assert(!device.hasPairingCode());
  assert(!device.isPairingConfirmedOnDevice());
  assert(device.isClaimed());
  assert(!device.allowsLegacyAuthentication());
  const auto claimedAdvertisement = device.advertisementManufacturerData();
  assert(hexEncode(claimedAdvertisement.data(),
                   claimedAdvertisement.size()) ==
         sharedFixtureValue("advertisementClaimed"));

  const std::string ownerHex =
      hexEncode(firstApp.ownerId.data(), firstApp.ownerId.size());
  const std::string clientNonce = "00112233445566778899aabbccddeeff";
  const auto server =
      device.handle("OWNER|" + ownerHex + "|" + clientNonce, 30);
  const auto serverParts = split(server.response);
  assert(serverParts.size() == 5 && serverParts[0] == "SERVER2");
  const std::string serverMessage = "server2|" + stableId + "|" + ownerHex +
                                    "|" + clientNonce + "|" + serverParts[3];
  assert(serverParts[4] == proof(firstMaterial.ownerKey, serverMessage));
  const std::string clientMessage = "client2|" + stableId + "|" + ownerHex +
                                    "|" + clientNonce + "|" + serverParts[3];
  const std::string oldProof = "PROOF|" + ownerHex + "|" + clientNonce + "|" +
                               serverParts[3] + "|" +
                               proof(firstMaterial.ownerKey, clientMessage);
  assert(device.handle(oldProof, 31).event == Event::Authenticated);

  device.resetConnection();
  const auto freshServer =
      device.handle("OWNER|" + ownerHex + "|" + clientNonce, 40);
  assert(split(freshServer.response)[3] != serverParts[3]);
  assert(device.handle(oldProof, 41).response == "DENIED|" + stableId);

  DeviceOwnership rebooted;
  assert(rebooted.begin());
  assert(rebooted.deviceIdHex() == stableId);
  assert(rebooted.isClaimed());
  assert(!rebooted.allowsLegacyAuthentication());

  const auto rebootServer =
      rebooted.handle("OWNER|" + ownerHex + "|" + clientNonce, 50);
  const auto rebootServerParts = split(rebootServer.response);
  assert(rebootServerParts.size() == 5);
  const std::string rebootContext =
      stableId + "|" + clientNonce + "|" + rebootServerParts[3];
  const std::string rebootClientMessage =
      "client2|" + stableId + "|" + ownerHex + "|" + clientNonce + "|" +
      rebootServerParts[3];
  assert(rebooted
             .handle("PROOF|" + ownerHex + "|" + clientNonce + "|" +
                         rebootServerParts[3] + "|" +
                         proof(firstMaterial.ownerKey, rebootClientMessage),
                     51)
             .event == Event::Authenticated);
  const OwnerKey rebootWriteKey =
      sessionKey(firstMaterial.ownerKey, "session2-write", rebootContext);
  std::string command;
  assert(rebooted.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth,
      writeFrame(rebootWriteKey, AuthenticatedChannel::Auth, 1,
                 "NAME|526f61642062696b65"),
      command));
  const auto renamed = rebooted.handle(command, 52);
  assert(renamed.event == Event::Renamed);
  assert(renamed.response.size() <= 182);

  assert(rebooted.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth,
      writeFrame(rebootWriteKey, AuthenticatedChannel::Auth, 2, "GET_NAME"),
      command));
  const auto currentName = rebooted.handle(command, 53);
  assert(currentName.matched && currentName.event == Event::None &&
         currentName.response.size() >= AUTHENTICATED_FRAME_OVERHEAD &&
         currentName.response[0] == 'R' && currentName.response[1] == '2');
  assert(rebooted.deviceName() == "Road bike");

  const std::string watchControllerId =
      "102132435465768798a9bacbdcedfe0f";
  const OwnerKey watchControllerKey = keyFromHex(
      "a00fa10ea20da30ca40ba50aa609a708b807c906ca05da04ea03fa02ba01ca00");
  const std::string watchControllerKeyHex =
      hexEncode(watchControllerKey.data(), watchControllerKey.size());
  assert(rebooted.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth,
      writeFrame(rebootWriteKey, AuthenticatedChannel::Auth, 3,
                 "WCTRL_STAGE|" + watchControllerId + "|" +
                     watchControllerKeyHex),
      command));
  const auto stagedController = rebooted.handle(command, 54);
  const auto stagedControllerParts = split(stagedController.response);
  assert(stagedController.event == Event::WatchControllerStaged);
  assert(stagedControllerParts.size() == 3 &&
         stagedControllerParts[0] == "WCTRL_STAGED" &&
         stagedControllerParts[1] == watchControllerId &&
         stagedControllerParts[2].size() == 32);
  const std::string enrollmentMessage =
      "watch-enroll1|" + stableId + "|" + watchControllerId + "|" +
      stagedControllerParts[2];
  const std::string commitCommand =
      "WCTRL_COMMIT|" + watchControllerId + "|" +
      stagedControllerParts[2] + "|" +
      proof(watchControllerKey, enrollmentMessage);

  // A reset at the active-pointer write boundary must not activate a partially
  // committed scoped controller. The staged transaction remains retryable.
  preferences_test::failPutKey = "wcAct";
  assert(rebooted.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth,
      writeFrame(rebootWriteKey, AuthenticatedChannel::Auth, 4, commitCommand),
      command));
  assert(rebooted.handle(command, 55).response ==
         "ERROR|watch_controller_commit_persistence_failed");
  preferences_test::failPutKey.clear();
  DeviceOwnership beforeControllerCommit;
  assert(beforeControllerCommit.begin());
  assert(!beforeControllerCommit.hasWatchController());

  assert(rebooted.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth,
      writeFrame(rebootWriteKey, AuthenticatedChannel::Auth, 5, commitCommand),
      command));
  const auto committedController = rebooted.handle(command, 56);
  assert(committedController.event == Event::WatchControllerCommitted);
  assert(committedController.response ==
         "WCTRL_COMMITTED|" + watchControllerId);
  assert(rebooted.hasWatchController());
  assert(rebooted.handle("WCTRL_STATUS", 56).response ==
         "WCTRL_STATUS|" + watchControllerId);

  const auto committedControllerStore = preferences_test::stores;
  preferences_test::put("bleOwner", "wcAct", {3});
  DeviceOwnership corruptControllerPointer;
  assert(corruptControllerPointer.begin());
  assert(!corruptControllerPointer.watchControllerSubsystemReady());
  assert(!corruptControllerPointer.hasWatchController());
  preferences_test::stores = committedControllerStore;

  // A controller orphaned without any owner authority is purged so a new
  // physical owner can pair and enroll cleanly.
  auto orphanedControllerStore = committedControllerStore;
  orphanedControllerStore["bleOwner"].erase("version");
  orphanedControllerStore["bleOwner"].erase("ownerId");
  orphanedControllerStore["bleOwner"].erase("ownerKey");
  orphanedControllerStore["bleOwner"].erase("name");
  preferences_test::stores = orphanedControllerStore;
  DeviceOwnership orphanedController;
  assert(orphanedController.begin());
  assert(!orphanedController.isClaimed());
  assert(!orphanedController.hasWatchController());
  assert(preferences_test::stores["bleOwner"].count("wcAct") == 0);
  preferences_test::stores = committedControllerStore;

  {
    DeviceOwnership dual;
    dual.configureLeaseProtocol(true, true, 120000);
    assert(dual.begin());
    const LinkKey phone = DeviceOwnership::testLink;
    const LinkKey watch{2, 2};
    assert(dual.openLink(watch));
    assert(!dual.openLink({3, 3}));
    assert(!dual.openLink({2, 4}));

    const auto start = [&](LinkKey key, bool wrist) {
      const auto &id = wrist ? watchControllerId : ownerHex;
      const auto server = split(dual.handle(
          (wrist ? "WATCH|" : "OWNER|") + id + "|" + clientNonce,
          100, key).response);
      assert(server.size() == 5);
      return server[3];
    };
    const auto finish = [&](LinkKey key, bool wrist, const std::string &nonce,
                            uint32_t now) {
      const auto &id = wrist ? watchControllerId : ownerHex;
      const auto fields = id + "|" + clientNonce + "|" + nonce;
      const auto message = (wrist ? "watch-client1|" : "client2|") +
                           stableId + "|" + fields;
      return dual.handle((wrist ? "WATCH_PROOF|" : "PROOF|") + fields + "|" +
                         proof(wrist ? watchControllerKey : firstMaterial.ownerKey,
                               message), now, key).event;
    };
    const auto a = start(phone, false);
    const auto b = start(watch, true);
    assert(finish(watch, true, b, 101) == Event::Authenticated);
    assert(dual.handle("LEASE_CLAIM", 102, watch, true).response ==
           "ERROR|owner_busy");
    assert(dual.handle("LEASE_CLAIM", 103, watch).response == "LEASE_OK");
    const auto lease = dual.rideLeaseGeneration(104);
    assert(lease && dual.rideWriter(104) == watch);
    assert(finish(phone, false, a, 105) == Event::Authenticated);
    assert(dual.rideLeaseGeneration(105) == lease);
    assert(dual.isOwnerSession(phone) && dual.isWatchRideSession(watch));

    const auto phoneKey = sessionKey(firstMaterial.ownerKey, "session2-write",
        stableId + "|" + clientNonce + "|" + a);
    const auto watchKey = sessionKey(watchControllerKey, "watch-session-write",
        stableId + "|" + watchControllerId + "|" + clientNonce + "|" + b);
    const auto channel = AuthenticatedChannel::Auth;
    const auto frame = writeFrame(phoneKey, channel, 1, "GET_NAME");
    assert(!dual.unwrapAuthenticatedPayload(channel, frame, command, watch));
    assert(dual.unwrapAuthenticatedPayload(channel, frame, command, phone));
    assert(!dual.unwrapAuthenticatedPayload(channel, frame, command, phone));
    assert(dual.unwrapAuthenticatedPayload(channel,
        writeFrame(watchKey, channel, 1, "LEASE_HEARTBEAT"), command, watch));
    std::string sealed;
    assert(dual.protectAuthenticatedPayload(channel, "LEASE_OK", sealed, watch));
    const auto first = sealed;
    assert(dual.protectAuthenticatedPayload(channel, "LEASE_OK", sealed, phone));
    assert(first != sealed);

    const auto oldSession = dual.sessionId(phone);
    start(phone, false);
    assert(finish(phone, false, a, 106) != Event::Authenticated);
    assert(dual.sessionId(phone) == oldSession);
    assert(finish(phone, true, start(phone, true), 107) != Event::Authenticated);
    assert(dual.sessionId(phone) == oldSession);
    assert(dual.rideWriter(108) == watch);
    assert(dual.authorizeRideWrite(AuthenticatedChannel::Settings, 109, phone));
    assert(!dual.authorizeRideWrite(AuthenticatedChannel::Settings, 109, watch));
    assert(!dual.authorizeRideWrite(AuthenticatedChannel::ScreenConfiguration, 110, phone));
    assert(!dual.authorizeRideWrite(AuthenticatedChannel::Gps, 110, phone,
                                    WriteKind::MapPosition));
    assert(!dual.authorizeRideWrite(AuthenticatedChannel::Workout, 110, phone));
    assert(dual.handle("LEASE_CLAIM|handback", 111, phone).response ==
           "ERROR|lease_busy");
    assert(dual.handle("WCTRL_STAGE|" + watchControllerId + "|" +
                       watchControllerKeyHex, 111, phone).response ==
           "ERROR|ride_active");
    dual.closeLink(watch, 112);
    assert(!dual.sessionId(watch));
    assert(dual.watchLeads(113));
    assert(dual.handle("LEASE_CLAIM", 114, phone).response == "ERROR|lease_reserved");
    assert(!dual.authorizeRideWrite(AuthenticatedChannel::Gps, 115, phone,
                                    WriteKind::RidePosition));
    const LinkKey next{2, 3};
    assert(dual.openLink(next));
    assert(finish(next, true, start(next, true), 116) == Event::Authenticated);
    dual.closeLink(watch, 117);
    assert(!dual.handle("LEASE_CLAIM", 118, watch).matched);
    assert(dual.handle("LEASE_CLAIM", 119, next, true).response == "LEASE_OK");
    assert(dual.rideLeaseGeneration(119) != lease);
    assert(dual.handle("SESSION_END", 120, next).event == Event::SessionEnded);
    assert(!dual.watchLeads(121));
    assert(dual.authorizeRideWrite(AuthenticatedChannel::Gps, 122, phone,
                                   WriteKind::MapPosition));
    assert(!dual.rideLeaseGeneration(123));
    assert(dual.authorizeRideWrite(AuthenticatedChannel::Gps, 124, phone,
                                   WriteKind::RidePosition));
    assert(dual.rideWriter(125) == phone);
    dual.declareExplicitLease(phone);
    assert(dual.handle("LEASE_RELEASE", 126, phone).event == Event::LeaseReleased);
    assert(!dual.authorizeRideWrite(AuthenticatedChannel::Workout, 127, phone));
    assert(dual.handle("LEASE_CLAIM", 128, phone).response == "LEASE_OK");
    // A replacement on another link has no rights until its proof succeeds.
    const auto last = start(next, false);
    assert(dual.rideWriter(129) == phone);
    assert(finish(next, false, last, 130) == Event::Authenticated);
    assert(!dual.sessionId(phone) && dual.isOwnerSession(next));
    assert(!dual.rideLeaseGeneration(131));
    assert(!dual.unwrapAuthenticatedPayload(channel, frame, command, next));
    assert(!dual.protectAuthenticatedPayload(channel, "GET_NAME", sealed, phone));
    assert(dual.handle("SESSION_END", 132, next).event == Event::SessionEnded);
  }

  DeviceOwnership watchDevice;
  assert(watchDevice.begin());
  assert(watchDevice.hasWatchController());
  const std::string watchNonce = "ffeeddccbbaa99887766554433221100";
  const auto watchServer = watchDevice.handle(
      "WATCH|" + watchControllerId + "|" + watchNonce, 57);
  const auto watchServerParts = split(watchServer.response);
  assert(watchServerParts.size() == 5 && watchServerParts[0] == "WS2" &&
         watchServerParts[1] == watchControllerId &&
         watchServerParts[2] == watchNonce &&
         watchServer.response.size() <= 182);
  assert(watchServerParts[4] ==
         proof(watchControllerKey,
               "watch-server1|" + stableId + "|" + watchControllerId +
                   "|" + watchNonce + "|" + watchServerParts[3]));
  const std::string watchClientProof =
      proof(watchControllerKey,
            "watch-client1|" + stableId + "|" + watchControllerId + "|" +
                watchNonce + "|" + watchServerParts[3]);
  const auto watchAuthenticated = watchDevice.handle(
      "WATCH_PROOF|" + watchControllerId + "|" + watchNonce + "|" +
          watchServerParts[3] + "|" + watchClientProof,
      58);
  assert(watchAuthenticated.event == Event::Authenticated);
  assert(watchAuthenticated.response.size() <= 182);
  assert(watchDevice.isWatchRideSession());
  assert(!watchDevice.authorizeRideWrite(AuthenticatedChannel::Navigation,
                                         59));
  assert(watchDevice.handle("LEASE_CLAIM", 60).response == "LEASE_OK");
  assert(watchDevice.authorizeRideWrite(AuthenticatedChannel::Navigation,
                                        61));
  assert(watchDevice.authorizeRideWrite(AuthenticatedChannel::Route, 62));
  assert(watchDevice.authorizeRideWrite(AuthenticatedChannel::Gps, 63));
  assert(watchDevice.authorizeRideWrite(AuthenticatedChannel::Workout, 64));
  assert(watchDevice.authorizeRideWrite(
      AuthenticatedChannel::RideAutomation, 65));
  assert(!watchDevice.authorizeRideWrite(AuthenticatedChannel::Settings, 66));
  assert(!watchDevice.authorizeRideWrite(
      AuthenticatedChannel::ScreenConfiguration, 66));
  assert(watchDevice.handle("NAME|5761746368", 66).response ==
         "ERROR|rename_rejected");
  assert(watchDevice.handle("UNPAIR", 67).response ==
         "ERROR|unpair_rejected");
  assert(watchDevice
             .handle("WCTRL_STAGE|" + watchControllerId + "|" +
                         watchControllerKeyHex,
                     68)
             .response == "ERROR|watch_controller_stage_rejected");
  const auto leaseReleased = watchDevice.handle("LEASE_RELEASE", 69);
  assert(leaseReleased.response == "LEASE_RELEASED");
  assert(leaseReleased.event == Event::LeaseReleased);
  assert(!watchDevice.authorizeRideWrite(AuthenticatedChannel::Navigation,
                                         70));
  watchDevice.resetConnection();

  preferences_test::failRemoveKey = "wcAct";
  assert(rebooted.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth,
      writeFrame(rebootWriteKey, AuthenticatedChannel::Auth, 6,
                 "WCTRL_REVOKE|" + watchControllerId),
      command));
  assert(rebooted.handle(command, 71).response ==
         "ERROR|watch_controller_revoke_persistence_failed");
  assert(rebooted.hasWatchController());
  DeviceOwnership afterFailedControllerRevocation;
  assert(afterFailedControllerRevocation.begin());
  assert(afterFailedControllerRevocation.hasWatchController());
  preferences_test::failRemoveKey.clear();
  assert(rebooted.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth,
      writeFrame(rebootWriteKey, AuthenticatedChannel::Auth, 7,
                 "WCTRL_REVOKE|" + watchControllerId),
      command));
  const auto revokedController = rebooted.handle(command, 72);
  assert(revokedController.event == Event::WatchControllerRevoked);
  assert(!rebooted.hasWatchController());
  assert(rebooted.handle("WCTRL_STATUS", 73).response ==
         "WCTRL_STATUS|none");
  DeviceOwnership afterControllerRevocation;
  assert(afterControllerRevocation.begin());
  assert(!afterControllerRevocation.hasWatchController());
  assert(afterControllerRevocation
             .handle("WATCH|" + watchControllerId + "|" + watchNonce, 74)
             .response == "DENIED|" + stableId);

  assert(rebooted.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth,
      writeFrame(rebootWriteKey, AuthenticatedChannel::Auth, 8, "UNPAIR"),
      command));
  assert(device_language_setting::applyAndStore(1));
  i18n::setActiveLanguage(i18n::LanguageId::English);
  device_language_setting::loadAndApply();
  assert(i18n::activeLanguageId() == i18n::LanguageId::German);
  const auto unpaired = rebooted.handle(command, 75);
  assert(i18n::activeLanguageId() == i18n::LanguageId::English);
  device_language_setting::loadAndApply();
  assert(i18n::activeLanguageId() == i18n::LanguageId::English);
  assert(unpaired.event == Event::Unpaired);
  assert(unpaired.response.size() <= 182);
  assert(!rebooted.isClaimed());
  assert(!rebooted.allowsLegacyAuthentication());

  assert(rebooted.advertisedName() == unregisteredName);

  DeviceOwnership afterUnpair;
  assert(afterUnpair.begin());
  assert(afterUnpair.advertisedName() == unregisteredName);
  const auto receiptInfo = split(afterUnpair.handle("INFO", 55).response);
  assert(receiptInfo.size() == 7 && receiptInfo[3] == "0" &&
         receiptInfo[4].empty());
  assert(receiptInfo[5].size() == 32 && receiptInfo[6].size() == 64);
  const std::string receiptMessage =
      "revoked2|" + stableId + "|" + ownerHex + "|" + receiptInfo[5];
  assert(receiptInfo[6] == proof(firstMaterial.ownerKey, receiptMessage));

  const auto receiptStore = preferences_test::stores;
  const auto assertReceiptSurvives = [&](uint32_t nowMs) {
    DeviceOwnership recovered;
    assert(recovered.begin());
    assert(!recovered.isClaimed());
    const auto recoveredInfo = split(recovered.handle("INFO", nowMs).response);
    assert(recoveredInfo.size() == 7 && recoveredInfo[3] == "0");
    assert(recoveredInfo[5].size() == 32 &&
           recoveredInfo[6] ==
               proof(firstMaterial.ownerKey,
                     "revoked2|" + stableId + "|" + ownerHex + "|" +
                         recoveredInfo[5]));
  };

  // Model reset after the UNPAIR tombstone commits but before owner cleanup.
  // Because the current key signed this receipt, boot must finish revocation
  // before exposing any claimed state to the iPhone.
  preferences_test::stores = receiptStore;
  preferences_test::put("bleOwner", "version", {2});
  preferences_test::put(
      "bleOwner", "ownerId",
      preferences_test::Bytes(firstApp.ownerId.begin(), firstApp.ownerId.end()));
  preferences_test::put(
      "bleOwner", "ownerKey",
      preferences_test::Bytes(firstMaterial.ownerKey.begin(),
                              firstMaterial.ownerKey.end()));
  preferences_test::put("bleOwner", "name", {'C', 'a', 'r', 'g', 'o'});
  const auto interruptedUnpairStore = preferences_test::stores;
  preferences_test::failRemoveKey = "ownerKey";
  DeviceOwnership blockedInterruptedUnpair;
  assert(blockedInterruptedUnpair.begin());
  assert(blockedInterruptedUnpair.isClaimed());
  assert(split(blockedInterruptedUnpair.handle("INFO", 899).response).size() ==
         5);
  assert(!blockedInterruptedUnpair.allowsLegacyAuthentication());
  preferences_test::failRemoveKey.clear();
  preferences_test::stores = interruptedUnpairStore;
  assertReceiptSurvives(900);

  // Every failed owner-record write must roll back without deleting the prior
  // owner's durable deregistration acknowledgement.
  const std::array<const char *, 4> ownerWriteKeys = {
      "ownerId", "ownerKey", "name", "version"};
  for (size_t index = 0; index < ownerWriteKeys.size(); index++) {
    preferences_test::stores = receiptStore;
    preferences_test::failPutKey.clear();
    preferences_test::failRemoveKey.clear();
    DeviceOwnership retry;
    assert(retry.begin());
    AppPairing retryApp(static_cast<uint8_t>(10 + index));
    const auto retryPair = retry.handle(
        retryApp.command(), 1001 + static_cast<uint32_t>(index * 10));
    const auto retryMaterial = retryApp.material(retryPair);
    assert(retry.armPairingConfirmation(retry.pairingGeneration()));
    assert(retry.confirmPairingOnDevice());
    preferences_test::failPutKey = ownerWriteKeys[index];
    assert(retry
               .handle(retryApp.confirm(retryMaterial, "Retry bike"),
                       1002 + static_cast<uint32_t>(index * 10))
               .response == "ERROR|pairing_persistence_failed");
    preferences_test::failPutKey.clear();
    assertReceiptSurvives(1003 + static_cast<uint32_t>(index * 10));
  }

  // Without a transaction marker bound to the replacement credential, a
  // historical receipt cannot distinguish these partial writes from arbitrary
  // corruption of a later owner. Every partial owner record must fail locked.
  for (size_t completedWrites = 1; completedWrites <= 3; completedWrites++) {
    preferences_test::stores = receiptStore;
    preferences_test::put(
        "bleOwner", "ownerId",
        preferences_test::Bytes(firstApp.ownerId.begin(),
                                firstApp.ownerId.end()));
    if (completedWrites >= 2) {
      preferences_test::put(
          "bleOwner", "ownerKey",
          preferences_test::Bytes(firstMaterial.ownerKey.begin(),
                                  firstMaterial.ownerKey.end()));
    }
    if (completedWrites >= 3) {
      preferences_test::put("bleOwner", "name",
                            {'R', 'e', 't', 'r', 'y', ' ', 'b', 'i', 'k', 'e'});
    }
    DeviceOwnership interruptedReplacement;
    assert(interruptedReplacement.begin());
    assert(interruptedReplacement.isClaimed());
    assert(interruptedReplacement
               .handle(firstApp.command(),
                       1100 + static_cast<uint32_t>(completedWrites))
               .response == "OWNED|" + interruptedReplacement.deviceIdHex());
  }

  // A committed replacement owner keeps exposing the prior signed receipt so
  // the old iPhone can converge even when its direct UNPAIRED2 was lost.
  preferences_test::stores = receiptStore;
  preferences_test::failPutKey.clear();
  preferences_test::failRemoveKey.clear();
  DeviceOwnership committedRetry;
  assert(committedRetry.begin());
  AppPairing committedApp(20);
  const auto committedPair = committedRetry.handle(committedApp.command(), 1201);
  const auto committedMaterial = committedApp.material(committedPair);
  assert(committedRetry.armPairingConfirmation(
      committedRetry.pairingGeneration()));
  assert(committedRetry.confirmPairingOnDevice());
  const auto committed = committedRetry.handle(
      committedApp.confirm(committedMaterial, "Committed bike"), 1202);
  assert(committed.event == Event::Paired);
  DeviceOwnership committedReboot;
  assert(committedReboot.begin());
  assert(committedReboot.isClaimed());
  const auto claimedReceipt =
      split(committedReboot.handle("INFO", 1203).response);
  assert(claimedReceipt.size() == 7 && claimedReceipt[3] == "1" &&
         claimedReceipt[4].empty());
  assert(claimedReceipt[6] ==
         proof(firstMaterial.ownerKey,
               "revoked2|" + stableId + "|" + ownerHex + "|" +
                   claimedReceipt[5]));
  const auto committedOwnerStore = preferences_test::stores;
  preferences_test::put("bleOwner", "name", {0xFF});
  DeviceOwnership corruptedReplacement;
  assert(corruptedReplacement.begin());
  assert(corruptedReplacement.isClaimed());
  assert(corruptedReplacement
             .handle(committedApp.command(), 1203)
             .response == "OWNED|" + corruptedReplacement.deviceIdHex());
  preferences_test::stores = committedOwnerStore;
  const auto committedServer = committedReboot.handle(
      "OWNER|" + ownerHex + "|00112233445566778899aabbccddeeff",
      1204);
  const auto committedServerParts = split(committedServer.response);
  assert(committedServerParts.size() == 5 &&
         committedServerParts[0] == "SERVER2");
  const std::string committedClientMessage =
      "client2|" + stableId + "|" + ownerHex +
      "|00112233445566778899aabbccddeeff|" + committedServerParts[3];
  assert(committedReboot
             .handle("PROOF|" + ownerHex +
                         "|00112233445566778899aabbccddeeff|" +
                         committedServerParts[3] + "|" +
                         proof(committedMaterial.ownerKey,
                               committedClientMessage),
                     1205)
             .event == Event::Authenticated);
  const OwnerKey committedWriteKey = sessionKey(
      committedMaterial.ownerKey, "session2-write",
      stableId + "|00112233445566778899aabbccddeeff|" +
          committedServerParts[3]);
  assert(committedReboot.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth,
      writeFrame(committedWriteKey, AuthenticatedChannel::Auth, 1, "UNPAIR"),
      command));
  preferences_test::failRemoveKey = "revVersion";
  assert(committedReboot.handle(command, 1206).response ==
         "ERROR|unpair_persistence_failed");
  assert(committedReboot.isClaimed() &&
         committedReboot.isSessionAuthenticated());
  preferences_test::failRemoveKey.clear();

  preferences_test::reset();
  preferences_test::put("bleOwner", "version", {2});
  DeviceOwnership corrupt;
  assert(corrupt.begin());
  assert(corrupt.isClaimed());
  assert(!corrupt.allowsLegacyAuthentication());

  preferences_test::reset();
  preferences_test::failBegin = true;
  DeviceOwnership unavailable;
  assert(!unavailable.begin());
  assert(!unavailable.allowsLegacyAuthentication());

  preferences_test::reset();
  DeviceOwnership expiring;
  assert(expiring.begin());
  const auto expiringPair = expiring.handle(firstApp.command(), 100);
  const auto expiringMaterial = firstApp.material(expiringPair);
  assert(expiring.armPairingConfirmation(expiring.pairingGeneration()));
  assert(expiring.confirmPairingOnDevice());
  assert(expiring.isPairingConfirmedOnDevice());
  expiring.process(100 + PAIRING_SESSION_TIMEOUT_MS + 1);
  assert(!expiring.hasPairingCode());
  assert(!expiring.isPairingConfirmedOnDevice());
  assert(expiring.handle(firstApp.confirm(expiringMaterial, "Bike"),
                         100 + PAIRING_SESSION_TIMEOUT_MS + 2)
             .response == "ERROR|pairing_confirmation_failed");
  assert(expiring
             .handle(firstApp.command(),
                     100 + PAIRING_SESSION_TIMEOUT_MS + 3)
             .response == "ERROR|pairing_attempt_already_used");
  expiring.resetConnection();
  assert(expiring
             .handle(firstApp.command(),
                     100 + PAIRING_SESSION_TIMEOUT_MS + 4)
             .event == Event::PairingStarted);

  preferences_test::reset();
  DeviceOwnership persistFailure;
  assert(persistFailure.begin());
  AppPairing failingApp(3);
  const auto failingPair = persistFailure.handle(failingApp.command(), 201);
  const auto failingMaterial = failingApp.material(failingPair);
  assert(persistFailure.armPairingConfirmation(
      persistFailure.pairingGeneration()));
  assert(persistFailure.confirmPairingOnDevice());
  preferences_test::failPutKey = "ownerKey";
  const auto persistFailureResult =
      persistFailure.handle(failingApp.confirm(failingMaterial, "Bike"), 202);
  assert(persistFailureResult.response == "ERROR|pairing_persistence_failed");
  assert(!persistFailure.hasPairingCode());
  assert(!persistFailure.isPairingConfirmedOnDevice());
  assert(!persistFailure.isClaimed());
  assert(!persistFailure.allowsLegacyAuthentication());
  assertMatchedFailureQueuesClearedUiSnapshot(persistFailureResult,
                                              persistFailure);

  preferences_test::reset();
  DeviceOwnership invalidConfirmation;
  assert(invalidConfirmation.begin());
  AppPairing invalidConfirmationApp(4);
  const auto invalidPair = invalidConfirmation.handle(
      invalidConfirmationApp.command(), 210);
  const auto invalidMaterial = invalidConfirmationApp.material(invalidPair);
  assert(invalidConfirmation.armPairingConfirmation(
      invalidConfirmation.pairingGeneration()));
  assert(invalidConfirmation.confirmPairingOnDevice());
  std::string invalidCommand =
      invalidConfirmationApp.confirm(invalidMaterial, "Bike");
  const size_t ownerSeparator = invalidCommand.find('|');
  const size_t proofSeparator = invalidCommand.find('|', ownerSeparator + 1);
  assert(ownerSeparator != std::string::npos &&
         proofSeparator != std::string::npos);
  invalidCommand[proofSeparator + 1] =
      invalidCommand[proofSeparator + 1] == '0' ? '1' : '0';
  const auto invalidResult = invalidConfirmation.handle(invalidCommand, 211);
  assert(invalidResult.matched);
  assert(invalidResult.event == Event::None);
  assert(invalidResult.response == "ERROR|pairing_confirmation_failed");
  assert(!invalidConfirmation.hasPairingCode());
  assert(!invalidConfirmation.isPairingConfirmedOnDevice());
  assertMatchedFailureQueuesClearedUiSnapshot(invalidResult,
                                              invalidConfirmation);

  preferences_test::reset();
  preferences_test::put("bleOwner", "version", {2});
  preferences_test::put(
      "bleOwner", "ownerId",
      preferences_test::Bytes(firstApp.ownerId.begin(), firstApp.ownerId.end()));
  preferences_test::put(
      "bleOwner", "ownerKey",
      preferences_test::Bytes(firstMaterial.ownerKey.begin(),
                              firstMaterial.ownerKey.end()));
  preferences_test::put("bleOwner", "name", {'B', 'i', 'k', 'e'});
  DeviceOwnership missingIdentity;
  assert(missingIdentity.begin());
  assert(missingIdentity.isClaimed());
  assert(!missingIdentity.allowsLegacyAuthentication());
  assert(missingIdentity.handle(
             "OWNER|" + ownerHex + "|" + clientNonce, 205).response ==
         "DENIED|" + missingIdentity.deviceIdHex());
  assert(missingIdentity.clearOwner());
  DeviceOwnership recoveredIdentity;
  assert(recoveredIdentity.begin());
  assert(!recoveredIdentity.isClaimed());
  assert(recoveredIdentity.deviceIdHex() == missingIdentity.deviceIdHex());

  preferences_test::reset();
  DeviceOwnership identitySeed;
  assert(identitySeed.begin());
  preferences_test::put("bleOwner", "version", {2});
  preferences_test::put(
      "bleOwner", "ownerId",
      preferences_test::Bytes(firstApp.ownerId.begin(), firstApp.ownerId.end()));
  preferences_test::put(
      "bleOwner", "ownerKey",
      preferences_test::Bytes(firstMaterial.ownerKey.begin(),
                              firstMaterial.ownerKey.end()));
  preferences_test::put("bleOwner", "name", {'B', 'i', 'k', 'e'});
  const auto deterministicOwnerStore = preferences_test::stores;
  const std::string deterministicIdentity = identitySeed.deviceIdHex();
  const auto beforeReadOnlyIdentity = preferences_test::stores;
  assert(device_ownership::hardwareDeviceIdHex() == deterministicIdentity);
  device_ownership::DeviceId bootIdentity{};
  assert(device_ownership::deriveHardwareDeviceId(bootIdentity));
  assert(bootIdentity == identitySeed.deviceId());
  assert(preferences_test::stores == beforeReadOnlyIdentity);
  preferences_test::put("bleOwner", "deviceId",
                        preferences_test::Bytes(16, 0xA5));
  DeviceOwnership sameLengthCorruptIdentity;
  assert(sameLengthCorruptIdentity.begin());
  assert(sameLengthCorruptIdentity.isClaimed());
  assert(sameLengthCorruptIdentity.deviceIdHex() == deterministicIdentity);
  assert(sameLengthCorruptIdentity
             .handle("OWNER|" + ownerHex + "|" + clientNonce, 209)
             .response == "DENIED|" + deterministicIdentity);
  preferences_test::stores = deterministicOwnerStore;
  DeviceOwnership storageFailure;
  assert(storageFailure.begin() && storageFailure.isClaimed());
  const std::string storageId = storageFailure.deviceIdHex();
  const auto storageServer =
      storageFailure.handle("OWNER|" + ownerHex + "|" + clientNonce, 210);
  const auto storageServerParts = split(storageServer.response);
  const std::string storageClientMessage =
      "client2|" + storageId + "|" + ownerHex + "|" + clientNonce + "|" +
      storageServerParts[3];
  assert(storageFailure
             .handle("PROOF|" + ownerHex + "|" + clientNonce + "|" +
                         storageServerParts[3] + "|" +
                         proof(firstMaterial.ownerKey, storageClientMessage),
                     211)
             .event == Event::Authenticated);
  const OwnerKey storageWriteKey = sessionKey(
      firstMaterial.ownerKey, "session2-write",
      storageId + "|" + clientNonce + "|" + storageServerParts[3]);
  preferences_test::failPutKey = "name";
  assert(storageFailure.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth,
      writeFrame(storageWriteKey, AuthenticatedChannel::Auth, 1,
                 "NAME|4e6577206e616d65"),
      command));
  assert(storageFailure.handle(command, 212).response ==
         "ERROR|rename_rejected");
  assert(storageFailure.isSessionAuthenticated());
  preferences_test::failPutKey = "revProof";
  assert(storageFailure.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth,
      writeFrame(storageWriteKey, AuthenticatedChannel::Auth, 2, "UNPAIR"),
      command));
  assert(storageFailure.handle(command, 213).response ==
         "ERROR|unpair_persistence_failed");
  assert(storageFailure.isClaimed() &&
         storageFailure.isSessionAuthenticated());
  preferences_test::failPutKey.clear();
  preferences_test::failRemoveKey = "ownerKey";
  assert(storageFailure.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth,
      writeFrame(storageWriteKey, AuthenticatedChannel::Auth, 3, "UNPAIR"),
      command));
  assert(storageFailure.handle(command, 214).response ==
         "ERROR|unpair_persistence_failed");
  OwnerId revokedMusicOwner{1};
  assert(!storageFailure.validOwnerState(revokedMusicOwner));
  assert(revokedMusicOwner == OwnerId{});
  assert(storageFailure.isClaimed());
  assert(!storageFailure.isSessionAuthenticated());
  assert(!storageFailure.allowsLegacyAuthentication());

  const OwnerKey goldenWriteKey = keyFromHex(
      "fc52403d7ec42e7b3b7ecf64e6e496655930b1d175249e3447c670f59147304d");
  const OwnerKey goldenNotifyKey = keyFromHex(
      "54a70b224da51f29d318ddaa4e9d3cddb5b5fde0ee1a9da5361debc26f7bdc06");
  const std::string goldenWriteFrame = binary(
      "533200000001c486d6a2464da1600aab2af46a3ae0e00442af910dcdc23c8164d0336842cfaa426b31");
  const std::string goldenNotifyFrame = binary(
      "523200000001f19f6c8cd9263269e34a54aa910f37738270d42cb7d8632c8f0e20bfa6a4588d369304ab9662");

  static_assert(hasCryptoDmaHeadroom(
      {kMinimumCryptoDmaFreeBytes, kMinimumCryptoDmaLargestBlockBytes}));
  static_assert(!hasCryptoDmaHeadroom(
      {kMinimumCryptoDmaFreeBytes - 1,
       kMinimumCryptoDmaLargestBlockBytes}));
  static_assert(!hasCryptoDmaHeadroom(
      {kMinimumCryptoDmaFreeBytes,
       kMinimumCryptoDmaLargestBlockBytes - 1}));
  resetCryptoResourceDiagnosticsForTesting();
  setCryptoResourceSnapshotForTesting(
      {kMinimumCryptoDmaFreeBytes - 1,
       kMinimumCryptoDmaLargestBlockBytes});
  DeviceOwnership constrainedWire;
  constrainedWire.setAuthenticatedSessionKeysForTesting(goldenWriteKey,
                                                         goldenNotifyKey);
  std::string constrainedPlaintext;
  assert(!constrainedWire.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth, goldenWriteFrame, constrainedPlaintext));
  CryptoResourceDiagnostics constrainedDiagnostics =
      cryptoResourceDiagnostics();
  assert(constrainedDiagnostics.headroomRejections == 1);
  assert(constrainedDiagnostics.operationFailures == 0);
  setCryptoResourceSnapshotForTesting(
      {kMinimumCryptoDmaFreeBytes, kMinimumCryptoDmaLargestBlockBytes});
  assert(constrainedWire.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Auth, goldenWriteFrame, constrainedPlaintext));
  assert(constrainedPlaintext == "NAME|4d792062696b65");
  clearCryptoResourceSnapshotForTesting();
  resetCryptoResourceDiagnosticsForTesting();

  DeviceOwnership wire;
  wire.setAuthenticatedSessionKeysForTesting(goldenWriteKey, goldenNotifyKey);
  std::string plaintext;
  assert(wire.unwrapAuthenticatedPayload(AuthenticatedChannel::Auth,
                                         goldenWriteFrame, plaintext));
  assert(plaintext == "NAME|4d792062696b65");
  assert(!wire.unwrapAuthenticatedPayload(AuthenticatedChannel::Auth,
                                          goldenWriteFrame, plaintext));

  DeviceOwnership gappedGPSWire;
  gappedGPSWire.setAuthenticatedSessionKeysForTesting(goldenWriteKey,
                                                       goldenNotifyKey);
  assert(gappedGPSWire.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Gps,
      writeFrame(goldenWriteKey, AuthenticatedChannel::Gps, 1, "gps-one"),
      plaintext));
  assert(plaintext == "gps-one");
  assert(gappedGPSWire.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Gps,
      writeFrame(goldenWriteKey, AuthenticatedChannel::Gps, 3, "gps-three"),
      plaintext));
  assert(plaintext == "gps-three");
  assert(!gappedGPSWire.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Gps,
      writeFrame(goldenWriteKey, AuthenticatedChannel::Gps, 2, "gps-two"),
      plaintext));

  DeviceOwnership tamperedWire;
  tamperedWire.setAuthenticatedSessionKeysForTesting(goldenWriteKey,
                                                      goldenNotifyKey);
  std::string tampered = goldenWriteFrame;
  tampered.back() ^= 0x01;
  assert(!tamperedWire.unwrapAuthenticatedPayload(AuthenticatedChannel::Auth,
                                                  tampered, plaintext));
  const CryptoResourceDiagnostics tamperedDiagnostics =
      cryptoResourceDiagnostics();
  assert(tamperedDiagnostics.headroomRejections == 0);
  assert(tamperedDiagnostics.operationFailures == 0);
  assert(tamperedWire.unwrapAuthenticatedPayload(AuthenticatedChannel::Auth,
                                                  goldenWriteFrame,
                                                  plaintext));

  DeviceOwnership wrongChannel;
  wrongChannel.setAuthenticatedSessionKeysForTesting(goldenWriteKey,
                                                      goldenNotifyKey);
  assert(!wrongChannel.unwrapAuthenticatedPayload(AuthenticatedChannel::Route,
                                                   goldenWriteFrame,
                                                   plaintext));

  DeviceOwnership emptyRoute;
  emptyRoute.setAuthenticatedSessionKeysForTesting(goldenWriteKey,
                                                   goldenNotifyKey);
  assert(emptyRoute.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Route,
      binary("533200000001c981669fdeb1b029019459478ef19ff6"),
      plaintext));
  assert(plaintext.empty());

  const std::string workoutPayload =
      binary("0102030405060708090a0b0c0d0e0f10");
  const std::string goldenWorkoutFrame = binary(
      "53320000000127d330a9033a32ec8bf92a85e20f859fa7efe9559f559083f8f9e48720130a16");
  DeviceOwnership workoutWire;
  workoutWire.setAuthenticatedSessionKeysForTesting(goldenWriteKey,
                                                     goldenNotifyKey);
  bool workoutHandled = false;
  assert(workout_telemetry_transport::dispatchAuthenticatedNativeFrame(
      goldenWorkoutFrame,
      [&workoutWire](const std::string &frame, std::string &payload) {
        return workoutWire.unwrapAuthenticatedPayload(
            AuthenticatedChannel::Workout, frame, payload);
      },
      [&workoutHandled, &workoutPayload](const uint8_t *bytes,
                                        std::size_t length) {
        assert(std::string(reinterpret_cast<const char *>(bytes), length) ==
               workoutPayload);
        workoutHandled = true;
      }));
  assert(workoutHandled);
  workoutHandled = false;
  assert(!workout_telemetry_transport::dispatchAuthenticatedNativeFrame(
      goldenWorkoutFrame,
      [&workoutWire](const std::string &frame, std::string &payload) {
        return workoutWire.unwrapAuthenticatedPayload(
            AuthenticatedChannel::Workout, frame, payload);
      },
      [&workoutHandled](const uint8_t *, std::size_t) {
        workoutHandled = true;
      }));
  assert(!workoutHandled);
  DeviceOwnership workoutWrongChannel;
  workoutWrongChannel.setAuthenticatedSessionKeysForTesting(goldenWriteKey,
                                                             goldenNotifyKey);
  assert(!workoutWrongChannel.unwrapAuthenticatedPayload(
      AuthenticatedChannel::Navigation, goldenWorkoutFrame, plaintext));

  DeviceOwnership notifier;
  notifier.setAuthenticatedSessionKeysForTesting(goldenWriteKey,
                                                  goldenNotifyKey);
  std::string notification;
  assert(notifier.protectAuthenticatedPayload(
      AuthenticatedChannel::Auth, "NAME_OK|4d792062696b65", notification));
  assert(notification == goldenNotifyFrame);

  DeviceOwnership navigationNotifier;
  navigationNotifier.setAuthenticatedSessionKeysForTesting(goldenWriteKey,
                                                            goldenNotifyKey);
  const std::string destinationRequest("DREQ\x01\x00\x00\x00\x02\x00", 10);
  assert(navigationNotifier.protectAuthenticatedPayload(
      AuthenticatedChannel::Navigation, destinationRequest, notification));
  assert(notification == binary(
      "523200000001a0d24a5355c7de1683c4a586dd2fb19a8c19b6a6c0afe3b4f62e"));

  DeviceOwnership rideAutomationNotifier;
  rideAutomationNotifier.setAuthenticatedSessionKeysForTesting(
      goldenWriteKey, goldenNotifyKey);
  const std::string rideDecision(32, '\x01');
  assert(rideAutomationNotifier.protectAuthenticatedPayload(
      AuthenticatedChannel::RideAutomation, rideDecision, notification));
  assert(notification.size() ==
         rideDecision.size() + AUTHENTICATED_FRAME_OVERHEAD);
  assert(static_cast<uint8_t>(notification[0]) == 'R');
  assert(static_cast<uint8_t>(notification[1]) == '2');

  // MU-R1 regression: music_bond::configure must consume DeviceOwnership's
  // validated owner state instead of raw bleOwner/ownerId. Locked, corrupt,
  // device-ID-mismatched, or failed-unpair boards must fail closed without
  // granting autonomous media or wiping NimBLE bond keys.
  {
    struct BondTestStore {
      bool hasV2 = false;
      std::array<uint8_t, music_bond::kRecordV2Size> v2{};
      uint64_t keyPeer = 0;

      music_bond::LoadStatus load(music_bond::Record &out) {
        out = {};
        if (!hasV2) return music_bond::LoadStatus::NotFound;
        return music_bond::decodeV2(v2.data(), v2.size(), out)
                   ? music_bond::LoadStatus::Found
                   : music_bond::LoadStatus::Error;
      }
      bool save(const music_bond::Record &record) {
        if (!music_bond::encodeV2(record, v2)) return false;
        hasV2 = true;
        return true;
      }
      bool readKeys(uint64_t peer, bool &present) const {
        present = music_bond::validPeer(peer) && peer == keyPeer;
        return true;
      }
      bool hasKeys(uint64_t peer) const {
        bool present = false;
        return readKeys(peer, present) && present;
      }
      bool listBondedPeers(music_bond::PeerSet &out) const {
        out = {};
        if (music_bond::validPeer(keyPeer)) assert(out.add(keyPeer));
        return true;
      }
      bool keepOnly(const music_bond::PeerSet &keep) {
        if (!keep.contains(keyPeer)) keyPeer = 0;
        return true;
      }
    };

    constexpr uint64_t kBondedPeer = 0x100000000901ULL;
    const auto makeActiveStore = [&](const OwnerId &owner) {
      BondTestStore s;
      s.keyPeer = kBondedPeer;
      assert(s.save(music_bond::Record::active(owner, kBondedPeer)));
      return s;
    };
    const auto makeLink = [&]() {
      ble_link_snapshot::Registry reg;
      const auto key = reg.admit(1, 0, kBondedPeer, true);
      return reg.find(key);
    };

    // Uninitialized and begin()-failed ownership fail closed.
    preferences_test::reset();
    OwnerId outOwner{};
    DeviceOwnership uninitialized;
    assert(!uninitialized.validOwnerState(outOwner) && outOwner == OwnerId{});
    assert(!uninitialized.hasValidOwnerRecord());
    preferences_test::failBegin = true;
    DeviceOwnership beginFailed;
    assert(!beginFailed.begin());
    assert(!beginFailed.validOwnerState(outOwner) && outOwner == OwnerId{});
    preferences_test::failBegin = false;

    // Valid unclaimed board returns valid=true, Owner{} and wipes stray bonds.
    preferences_test::reset();
    DeviceOwnership unclaimed;
    assert(unclaimed.begin());
    assert(!unclaimed.isClaimed() && !unclaimed.hasValidOwnerRecord());
    assert(unclaimed.validOwnerState(outOwner) && outOwner == OwnerId{});
    {
      BondTestStore s;
      s.keyPeer = kBondedPeer;
      music_bond::Admission admission;
      assert(admission.configure(s, true, outOwner, false));
      assert(admission.state() == music_bond::State::None && s.keyPeer == 0);
    }

    // Valid claimed board returns valid=true, ownerId and restores Active bond.
    AppPairing bondApp(33);
    const auto pairRes = unclaimed.handle(bondApp.command(), 5000);
    const auto pairMat = bondApp.material(pairRes);
    assert(unclaimed.armPairingConfirmation(unclaimed.pairingGeneration()));
    assert(unclaimed.confirmPairingOnDevice());
    assert(unclaimed.handle(bondApp.confirm(pairMat, "Music Bike"), 5001).event ==
           Event::Paired);
    const auto validClaimedStore = preferences_test::stores;

    DeviceOwnership claimed;
    assert(claimed.begin());
    assert(claimed.isClaimed() && claimed.hasValidOwnerRecord());
    assert(claimed.validOwnerState(outOwner) && outOwner == bondApp.ownerId);
    {
      auto s = makeActiveStore(bondApp.ownerId);
      music_bond::Admission admission;
      assert(admission.configure(s, true, outOwner, false));
      assert(admission.state() == music_bond::State::Active);
      auto link = makeLink();
      admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
      assert(admission.observe(s, link, true, kBondedPeer, 10, true) ==
             music_bond::Proof::Restored);
      admission.exitEncEvent();
    }

    // Corrupt partial owner WITH ownerId still in NVS: begin() returns true
    // (locked), validOwnerState() returns false, no autonomous media, keys kept.
    preferences_test::stores = validClaimedStore;
    preferences_test::stores["bleOwner"].erase("ownerKey");
    assert(preferences_test::stores["bleOwner"].count("ownerId") == 1);
    DeviceOwnership corruptWithOwnerId;
    assert(corruptWithOwnerId.begin());
    assert(corruptWithOwnerId.isClaimed() &&
           !corruptWithOwnerId.hasValidOwnerRecord());
    const bool corruptWithIdValid = corruptWithOwnerId.validOwnerState(outOwner);
    assert(!corruptWithIdValid && outOwner == OwnerId{});
    {
      auto s = makeActiveStore(bondApp.ownerId);
      music_bond::Admission admission;
      assert(!admission.configure(s, corruptWithIdValid, outOwner, false));
      assert(!admission.enabled() &&
             admission.state() == music_bond::State::None);
      assert(s.keyPeer == kBondedPeer);
      auto link = makeLink();
      admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
      assert(admission.observe(s, link, true, kBondedPeer, 10, true) ==
             music_bond::Proof::Reject);
      admission.exitEncEvent();
    }

    // Corrupt partial owner WITHOUT ownerId while other owner keys exist:
    // validOwnerState() returns false so NimBLE bonds are NOT wiped.
    preferences_test::stores = validClaimedStore;
    preferences_test::stores["bleOwner"].erase("ownerId");
    DeviceOwnership corruptWithoutOwnerId;
    assert(corruptWithoutOwnerId.begin());
    assert(corruptWithoutOwnerId.isClaimed() &&
           !corruptWithoutOwnerId.hasValidOwnerRecord());
    const bool corruptNoIdValid =
        corruptWithoutOwnerId.validOwnerState(outOwner);
    assert(!corruptNoIdValid && outOwner == OwnerId{});
    {
      auto s = makeActiveStore(bondApp.ownerId);
      music_bond::Admission admission;
      assert(!admission.configure(s, corruptNoIdValid, outOwner, false));
      assert(!admission.enabled() && s.keyPeer == kBondedPeer);
    }

    // deviceIdIntegrityValid_ == false with valid owner keys + ownerId present:
    // validOwnerState() returns false, no media granted, keys preserved.
    preferences_test::stores = validClaimedStore;
    preferences_test::put("bleOwner", "deviceId",
                          preferences_test::Bytes(16, 0xEE));
    DeviceOwnership badDeviceId;
    assert(badDeviceId.begin());
    assert(badDeviceId.isClaimed() && !badDeviceId.hasValidOwnerRecord());
    const bool badDeviceIdValid = badDeviceId.validOwnerState(outOwner);
    assert(!badDeviceIdValid && outOwner == OwnerId{});
    {
      auto s = makeActiveStore(bondApp.ownerId);
      music_bond::Admission admission;
      assert(!admission.configure(s, badDeviceIdValid, outOwner, false));
      assert(!admission.enabled() && s.keyPeer == kBondedPeer);
      auto link = makeLink();
      admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
      assert(admission.observe(s, link, true, kBondedPeer, 10, true) ==
             music_bond::Proof::Reject);
      admission.exitEncEvent();
    }

    // Interrupted UNPAIR tombstone: while cleanup fails, validOwnerState()
    // returns false even though ownerId remains in NVS (no autonomous media).
    // Once cleanup succeeds, validOwnerState() returns valid unclaimed and
    // music_bond wipes the revoked owner's NimBLE bond.
    // Reuse the signed receipt from the real UNPAIR exchange above.
    preferences_test::stores = interruptedUnpairStore;
    preferences_test::failRemoveKey = "ownerKey";
    DeviceOwnership tombstoneBlocked;
    assert(tombstoneBlocked.begin());
    assert(tombstoneBlocked.isClaimed() &&
           !tombstoneBlocked.hasValidOwnerRecord());
    const bool tombstoneBlockedValid =
        tombstoneBlocked.validOwnerState(outOwner);
    assert(!tombstoneBlockedValid && outOwner == OwnerId{});
    {
      auto s = makeActiveStore(firstApp.ownerId);
      music_bond::Admission admission;
      assert(!admission.configure(s, tombstoneBlockedValid, outOwner, false));
      assert(!admission.enabled() && s.keyPeer == kBondedPeer);
      auto link = makeLink();
      admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
      assert(admission.observe(s, link, true, kBondedPeer, 10, true) ==
             music_bond::Proof::Reject);
      admission.exitEncEvent();
    }

    preferences_test::failRemoveKey.clear();
    preferences_test::stores = interruptedUnpairStore;
    DeviceOwnership tombstoneCleared;
    assert(tombstoneCleared.begin());
    assert(!tombstoneCleared.isClaimed());
    const bool tombstoneClearedValid =
        tombstoneCleared.validOwnerState(outOwner);
    assert(tombstoneClearedValid && outOwner == OwnerId{});
    {
      auto s = makeActiveStore(firstApp.ownerId);
      music_bond::Admission admission;
      assert(admission.configure(s, tombstoneClearedValid, outOwner, false));
      assert(admission.state() == music_bond::State::None && s.keyPeer == 0);
    }

    // CONFIRM persistence failure: failed rollback leaves ownerId in NVS and
    // locks (validOwnerState=false); clean rollback restores valid unclaimed.
    preferences_test::reset();
    DeviceOwnership rollbackFail;
    assert(rollbackFail.begin());
    AppPairing failApp(34);
    const auto failPair = rollbackFail.handle(failApp.command(), 7000);
    const auto failMat = failApp.material(failPair);
    assert(rollbackFail.armPairingConfirmation(rollbackFail.pairingGeneration()));
    assert(rollbackFail.confirmPairingOnDevice());
    preferences_test::failPutKey = "ownerKey";
    preferences_test::failRemoveKey = "ownerId";
    assert(rollbackFail.handle(failApp.confirm(failMat, "Fail Bike"), 7001)
               .response == "ERROR|pairing_persistence_failed");
    assert(preferences_test::stores["bleOwner"].count("ownerId") == 1);
    assert(!rollbackFail.validOwnerState(outOwner) && outOwner == OwnerId{});

    preferences_test::reset();
    DeviceOwnership rollbackOk;
    assert(rollbackOk.begin());
    const auto okPair = rollbackOk.handle(failApp.command(), 7100);
    const auto okMat = failApp.material(okPair);
    assert(rollbackOk.armPairingConfirmation(rollbackOk.pairingGeneration()));
    assert(rollbackOk.confirmPairingOnDevice());
    preferences_test::failPutKey = "ownerKey";
    assert(rollbackOk.handle(failApp.confirm(okMat, "Rollback Bike"), 7101)
               .response == "ERROR|pairing_persistence_failed");
    preferences_test::failPutKey.clear();
    assert(rollbackOk.validOwnerState(outOwner) && outOwner == OwnerId{});

    // MU-R5 regression: post-boot failed UNPAIR (after committed revocation
    // tombstone, including Preferences.begin() or protectAuthenticatedPayload
    // failure) and mid-removal physical clearOwner() must fail closed
    // immediately: invalidate sessions/leases, keep receipt-first behavior,
    // shut off live media and future restores/pairing, and preserve stored
    // NimBLE keys on uncertain storage failure, while uncommitted persistence
    // failures remain retryable and healthy controls remain unaffected.
    const auto signInOwner = [&](DeviceOwnership &dev, const AppPairing &app,
                                 const OwnerKey &key, uint32_t nowMs,
                                 OwnerKey &outWriteKey) {
      const std::string idHex = dev.deviceIdHex();
      const std::string appOwnerHex =
          hexEncode(app.ownerId.data(), app.ownerId.size());
      const std::string nonce = "11223344556677889900aabbccddeeff";
      const auto srv =
          dev.handle("OWNER|" + appOwnerHex + "|" + nonce, nowMs);
      const auto srvParts = split(srv.response);
      assert(srvParts.size() == 5 && srvParts[0] == "SERVER2");
      const std::string msg = "client2|" + idHex + "|" + appOwnerHex + "|" +
                              nonce + "|" + srvParts[3];
      assert(dev.handle("PROOF|" + appOwnerHex + "|" + nonce + "|" +
                            srvParts[3] + "|" + proof(key, msg),
                        nowMs + 1)
                 .event == Event::Authenticated);
      assert(dev.isSessionAuthenticated());
      assert(dev.rideLeaseGeneration(nowMs + 2) != 0);
      outWriteKey = sessionKey(key, "session2-write",
                               idHex + "|" + nonce + "|" + srvParts[3]);
    };

    static std::string capturedReceipt;
    static LinkKey capturedReceiptLink{};
    static bool failBeginInReceiptSink = false;
    const auto resetReceiptCapture = [&]() {
      capturedReceipt.clear();
      capturedReceiptLink = {};
      failBeginInReceiptSink = false;
    };
    const DeviceOwnership::ReceiptSink testReceiptSink =
        [](LinkKey key, const std::string &receipt) {
          capturedReceiptLink = key;
          capturedReceipt = receipt;
          if (failBeginInReceiptSink) preferences_test::failBegin = true;
        };

    // Healthy control: active bond works on signed-in and media-only links,
    // and clean UNPAIR queues receipt first, clears owner, and forgets keys.
    {
      preferences_test::stores = validClaimedStore;
      preferences_test::failBegin = false;
      preferences_test::failPutKey.clear();
      preferences_test::failRemoveKey.clear();
      resetReceiptCapture();
      DeviceOwnership healthy;
      healthy.setReceiptSink(testReceiptSink);
      assert(healthy.begin());
      assert(healthy.validOwnerState(outOwner) && outOwner == bondApp.ownerId);
      auto s = makeActiveStore(bondApp.ownerId);
      music_bond::Admission admission;
      assert(admission.configure(s, true, outOwner, false));
      assert(admission.state() == music_bond::State::Active);
      auto link = makeLink();
      admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
      assert(admission.observe(s, link, true, kBondedPeer, 10, true) ==
             music_bond::Proof::Restored);
      admission.exitEncEvent();

      OwnerKey writeKey{};
      signInOwner(healthy, bondApp, pairMat.ownerKey, 7200, writeKey);
      std::string unpairCmd;
      assert(healthy.unwrapAuthenticatedPayload(
          AuthenticatedChannel::Auth,
          writeFrame(writeKey, AuthenticatedChannel::Auth, 1, "UNPAIR"),
          unpairCmd));
      const auto res = healthy.handle(unpairCmd, 7205);
      assert(res.event == Event::Unpaired && res.receiptQueued);
      assert(capturedReceiptLink == DeviceOwnership::testLink);
      assert(capturedReceipt == res.response &&
             capturedReceipt.compare(0, 2, "R2") == 0);
      assert(!healthy.isClaimed() && !healthy.isSessionAuthenticated());
      assert(healthy.rideLeaseGeneration(7206) == 0);
      assert(healthy.validOwnerState(outOwner) && outOwner == OwnerId{});
      admission.forget(s);
      assert(admission.state() == music_bond::State::None && s.keyPeer == 0);
    }

    // Uncommitted UNPAIR persistence failures (revProof / begin before commit)
    // remain retryable: owner, session, lease, and live Active media survive.
    {
      preferences_test::stores = validClaimedStore;
      preferences_test::failBegin = false;
      preferences_test::failPutKey.clear();
      preferences_test::failRemoveKey.clear();
      resetReceiptCapture();
      DeviceOwnership retryable;
      retryable.setReceiptSink(testReceiptSink);
      assert(retryable.begin());
      assert(retryable.validOwnerState(outOwner) && outOwner == bondApp.ownerId);
      auto s = makeActiveStore(bondApp.ownerId);
      music_bond::Admission admission;
      assert(admission.configure(s, true, outOwner, false));
      OwnerKey writeKey{};
      signInOwner(retryable, bondApp, pairMat.ownerKey, 7300, writeKey);

      std::string unpairCmd;
      assert(retryable.unwrapAuthenticatedPayload(
          AuthenticatedChannel::Auth,
          writeFrame(writeKey, AuthenticatedChannel::Auth, 1, "UNPAIR"),
          unpairCmd));
      preferences_test::failPutKey = "revProof";
      const auto failPut = retryable.handle(unpairCmd, 7305);
      preferences_test::failPutKey.clear();
      assert(failPut.event == Event::None && !failPut.receiptQueued &&
             failPut.response == "ERROR|unpair_persistence_failed");
      assert(capturedReceipt.empty());
      assert(retryable.validOwnerState(outOwner) && outOwner == bondApp.ownerId);
      assert(retryable.isSessionAuthenticated() &&
             retryable.rideLeaseGeneration(7306) != 0);
      auto link = makeLink();
      admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
      assert(admission.observe(s, link, true, kBondedPeer, 20, true) ==
             music_bond::Proof::Restored);
      admission.exitEncEvent();

      assert(retryable.unwrapAuthenticatedPayload(
          AuthenticatedChannel::Auth,
          writeFrame(writeKey, AuthenticatedChannel::Auth, 2, "UNPAIR"),
          unpairCmd));
      preferences_test::failBegin = true;
      const auto failStart = retryable.handle(unpairCmd, 7307);
      preferences_test::failBegin = false;
      assert(failStart.event == Event::None && !failStart.receiptQueued &&
             failStart.response == "ERROR|unpair_persistence_failed");
      assert(capturedReceipt.empty());
      assert(retryable.validOwnerState(outOwner) && outOwner == bondApp.ownerId);
      assert(retryable.isSessionAuthenticated() &&
             retryable.rideLeaseGeneration(7308) != 0);

      assert(retryable.unwrapAuthenticatedPayload(
          AuthenticatedChannel::Auth,
          writeFrame(writeKey, AuthenticatedChannel::Auth, 3, "UNPAIR"),
          unpairCmd));
      const auto retried = retryable.handle(unpairCmd, 7309);
      assert(retried.event == Event::Unpaired && retried.receiptQueued &&
             !capturedReceipt.empty());
    }

    // Committed UNPAIR -> Preferences.begin() fails in clearOwnerStorage():
    // sealed UNPAIRED2 receipt is queued first, owner locks immediately,
    // sessions/leases clear, music_bond shuts off live and reconnected media
    // without deleting stored keys, and reboot completes tombstone cleanup.
    {
      preferences_test::stores = validClaimedStore;
      preferences_test::failBegin = false;
      preferences_test::failPutKey.clear();
      preferences_test::failRemoveKey.clear();
      resetReceiptCapture();
      failBeginInReceiptSink = true;
      DeviceOwnership beginFailUnpair;
      beginFailUnpair.setReceiptSink(testReceiptSink);
      assert(beginFailUnpair.begin());
      assert(beginFailUnpair.validOwnerState(outOwner) &&
             outOwner == bondApp.ownerId);
      auto s = makeActiveStore(bondApp.ownerId);
      music_bond::Admission admission;
      assert(admission.configure(s, true, outOwner, false));
      assert(admission.state() == music_bond::State::Active);
      OwnerKey writeKey{};
      signInOwner(beginFailUnpair, bondApp, pairMat.ownerKey, 7400, writeKey);

      std::string unpairCmd;
      assert(beginFailUnpair.unwrapAuthenticatedPayload(
          AuthenticatedChannel::Auth,
          writeFrame(writeKey, AuthenticatedChannel::Auth, 1, "UNPAIR"),
          unpairCmd));
      const auto res = beginFailUnpair.handle(unpairCmd, 7405);
      preferences_test::failBegin = false;
      failBeginInReceiptSink = false;
      assert(res.event == Event::None && res.receiptQueued &&
             res.response == "ERROR|unpair_persistence_failed");
      assert(capturedReceiptLink == DeviceOwnership::testLink &&
             capturedReceipt.compare(0, 2, "R2") == 0);
      const bool validAfter = beginFailUnpair.validOwnerState(outOwner);
      assert(!validAfter && outOwner == OwnerId{});
      assert(beginFailUnpair.isClaimed() &&
             !beginFailUnpair.hasValidOwnerRecord());
      assert(!beginFailUnpair.isSessionAuthenticated());
      assert(beginFailUnpair.rideLeaseGeneration(7406) == 0);
      assert(beginFailUnpair.authenticatedRideLeaseGeneration(7406) == 0);
      assert(split(beginFailUnpair.handle("INFO", 7407).response).size() == 5);

      auto link = makeLink();
      admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
      assert(admission.observe(s, link, true, kBondedPeer, 30, validAfter) ==
             music_bond::Proof::Reject);
      admission.exitEncEvent();
      assert(!admission.enabled() &&
             admission.state() == music_bond::State::None);
      assert(s.keyPeer == kBondedPeer);
      // Future reconnects stay rejected and pairing stays closed.
      admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
      assert(admission.observe(s, link, true, kBondedPeer, 31, true) ==
             music_bond::Proof::Reject);
      admission.exitEncEvent();
      assert(!admission.canPair(link) && !admission.begin(link, false, 32));
      assert(s.keyPeer == kBondedPeer);

      // Reboot finishes cleanup from the committed signed tombstone and
      // music_bond then wipes the revoked owner's stored keys.
      DeviceOwnership rebooted;
      assert(rebooted.begin() && !rebooted.isClaimed());
      assert(split(rebooted.handle("INFO", 7410).response).size() == 7);
      assert(rebooted.validOwnerState(outOwner) && outOwner == OwnerId{});
      music_bond::Admission afterReboot;
      assert(afterReboot.configure(s, true, outOwner, false));
      assert(afterReboot.state() == music_bond::State::None && s.keyPeer == 0);
    }

    // Committed UNPAIR -> mid-removal failure (ownerKey) locks immediately,
    // preserves queued receipt and stored keys, and shuts off media.
    {
      preferences_test::stores = validClaimedStore;
      preferences_test::failBegin = false;
      preferences_test::failPutKey.clear();
      preferences_test::failRemoveKey.clear();
      resetReceiptCapture();
      DeviceOwnership midFailUnpair;
      midFailUnpair.setReceiptSink(testReceiptSink);
      assert(midFailUnpair.begin());
      assert(midFailUnpair.validOwnerState(outOwner) &&
             outOwner == bondApp.ownerId);
      auto s = makeActiveStore(bondApp.ownerId);
      music_bond::Admission admission;
      assert(admission.configure(s, true, outOwner, false));
      OwnerKey writeKey{};
      signInOwner(midFailUnpair, bondApp, pairMat.ownerKey, 7500, writeKey);

      std::string unpairCmd;
      assert(midFailUnpair.unwrapAuthenticatedPayload(
          AuthenticatedChannel::Auth,
          writeFrame(writeKey, AuthenticatedChannel::Auth, 1, "UNPAIR"),
          unpairCmd));
      preferences_test::failRemoveKey = "ownerKey";
      const auto res = midFailUnpair.handle(unpairCmd, 7505);
      preferences_test::failRemoveKey.clear();
      assert(res.event == Event::None && res.receiptQueued &&
             res.response == "ERROR|unpair_persistence_failed");
      assert(capturedReceipt.compare(0, 2, "R2") == 0);
      const bool validAfter = midFailUnpair.validOwnerState(outOwner);
      assert(!validAfter && outOwner == OwnerId{});
      assert(midFailUnpair.isClaimed() && !midFailUnpair.isSessionAuthenticated());
      assert(midFailUnpair.rideLeaseGeneration(7506) == 0);
      admission.disable();
      assert(!admission.enabled() &&
             admission.state() == music_bond::State::None &&
             s.keyPeer == kBondedPeer);
      auto link = makeLink();
      admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
      assert(admission.observe(s, link, true, kBondedPeer, 40, validAfter) ==
             music_bond::Proof::Reject);
      admission.exitEncEvent();
      assert(s.keyPeer == kBondedPeer);
    }

    // Committed UNPAIR -> protectAuthenticatedPayload() fails (low DMA headroom)
    // after tombstone persisted: no receipt queued, immediate fail-closed lock.
    {
      preferences_test::stores = validClaimedStore;
      preferences_test::failBegin = false;
      preferences_test::failPutKey.clear();
      preferences_test::failRemoveKey.clear();
      resetReceiptCapture();
      DeviceOwnership sealFailUnpair;
      sealFailUnpair.setReceiptSink(testReceiptSink);
      assert(sealFailUnpair.begin());
      assert(sealFailUnpair.validOwnerState(outOwner) &&
             outOwner == bondApp.ownerId);
      auto s = makeActiveStore(bondApp.ownerId);
      music_bond::Admission admission;
      assert(admission.configure(s, true, outOwner, false));
      OwnerKey writeKey{};
      signInOwner(sealFailUnpair, bondApp, pairMat.ownerKey, 7600, writeKey);

      std::string unpairCmd;
      assert(sealFailUnpair.unwrapAuthenticatedPayload(
          AuthenticatedChannel::Auth,
          writeFrame(writeKey, AuthenticatedChannel::Auth, 1, "UNPAIR"),
          unpairCmd));
      setCryptoResourceSnapshotForTesting(
          {kMinimumCryptoDmaFreeBytes - 1,
           kMinimumCryptoDmaLargestBlockBytes});
      const auto res = sealFailUnpair.handle(unpairCmd, 7605);
      clearCryptoResourceSnapshotForTesting();
      assert(res.event == Event::None && !res.receiptQueued &&
             res.response == "ERROR|unpair_persistence_failed");
      assert(capturedReceipt.empty());
      const bool validAfter = sealFailUnpair.validOwnerState(outOwner);
      assert(!validAfter && outOwner == OwnerId{});
      assert(sealFailUnpair.isClaimed() &&
             !sealFailUnpair.hasValidOwnerRecord());
      assert(!sealFailUnpair.isSessionAuthenticated());
      assert(sealFailUnpair.rideLeaseGeneration(7606) == 0);
      auto link = makeLink();
      admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
      assert(admission.observe(s, link, true, kBondedPeer, 50, validAfter) ==
             music_bond::Proof::Reject);
      admission.exitEncEvent();
      assert(!admission.enabled() && s.keyPeer == kBondedPeer);

      // Reboot completes cleanup from the committed signed tombstone.
      DeviceOwnership rebooted;
      assert(rebooted.begin() && !rebooted.isClaimed());
      assert(rebooted.validOwnerState(outOwner) && outOwner == OwnerId{});
    }

    // Physical clearOwner(): Preferences.begin() failure leaves valid owner,
    // session, lease, and Active media intact (retryable); mid-removal failure
    // locks immediately and disables media without deleting stored keys.
    {
      preferences_test::stores = validClaimedStore;
      preferences_test::failBegin = false;
      preferences_test::failPutKey.clear();
      preferences_test::failRemoveKey.clear();
      DeviceOwnership physicalClear;
      assert(physicalClear.begin());
      assert(physicalClear.validOwnerState(outOwner) &&
             outOwner == bondApp.ownerId);
      auto s = makeActiveStore(bondApp.ownerId);
      music_bond::Admission admission;
      assert(admission.configure(s, true, outOwner, false));
      OwnerKey writeKey{};
      signInOwner(physicalClear, bondApp, pairMat.ownerKey, 7700, writeKey);

      preferences_test::failBegin = true;
      assert(!physicalClear.clearOwner());
      preferences_test::failBegin = false;
      assert(physicalClear.validOwnerState(outOwner) &&
             outOwner == bondApp.ownerId);
      assert(physicalClear.isSessionAuthenticated() &&
             physicalClear.rideLeaseGeneration(7705) != 0);
      auto link = makeLink();
      admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
      assert(admission.observe(s, link, true, kBondedPeer, 60, true) ==
             music_bond::Proof::Restored);
      admission.exitEncEvent();

      preferences_test::failRemoveKey = "ownerKey";
      assert(!physicalClear.clearOwner());
      preferences_test::failRemoveKey.clear();
      const bool validAfter = physicalClear.validOwnerState(outOwner);
      assert(!validAfter && outOwner == OwnerId{});
      assert(physicalClear.isClaimed() && !physicalClear.hasValidOwnerRecord());
      assert(!physicalClear.isSessionAuthenticated());
      assert(physicalClear.rideLeaseGeneration(7706) == 0);
      admission.disable();
      assert(!admission.enabled() &&
             admission.state() == music_bond::State::None &&
             s.keyPeer == kBondedPeer);
      admission.enterEncEvent({link.handle, 0, true, true, true, true, true});
      assert(admission.observe(s, link, true, kBondedPeer, 61, validAfter) ==
             music_bond::Proof::Reject);
      admission.exitEncEvent();
      assert(s.keyPeer == kBondedPeer);

      // Retry physical clear once storage recovers succeeds cleanly.
      assert(physicalClear.clearOwner());
      assert(!physicalClear.isClaimed());
      assert(physicalClear.validOwnerState(outOwner) && outOwner == OwnerId{});
    }
  }

  std::cout << "device ownership state tests passed\n";
  return 0;
}
