#include "../../lib/device_transfer/device_transfer_network_protocol.hpp"
#include "../../lib/device_transfer/device_transfer_network_owner.hpp"

#include <cassert>
#include <cstdint>
#include <iostream>
#include <string>
#include <vector>

using device_transfer::LanCommandParseResult;
using device_transfer::LanCredentials;

static std::vector<uint8_t> command(const std::string &ssid,
                                    const std::string &password,
                                    const std::string &prefix =
                                        device_transfer::kRemoteDebugLanCommandPrefix) {
  std::vector<uint8_t> payload(prefix.begin(), prefix.end());
  payload.push_back(static_cast<uint8_t>(ssid.size()));
  payload.push_back(static_cast<uint8_t>(password.size()));
  payload.insert(payload.end(), ssid.begin(), ssid.end());
  payload.insert(payload.end(), password.begin(), password.end());
  return payload;
}

int main() {
  // The transfer network carries the device's name and fits an SSID.
  assert(std::string(device_transfer::kTransferAccessPointSsid) ==
         "Bicino-Transfer");
  assert(sizeof(device_transfer::kTransferAccessPointSsid) - 1 <=
         device_transfer::kMaxLanSsidBytes);
  const device_transfer::NetworkMemorySnapshot observedFailure{
      42811, 14836, 35179, 14836};
  assert(!device_transfer::wifiStartupMemoryAboveObservedFailure(
      observedFailure));
  // Physical 175 observation after a first Wi-Fi cycle: ample total free
  // memory does not make a fragmented internal/DMA heap safe to initialize.
  const device_transfer::NetworkMemorySnapshot fragmentedAfterCycle{
      85443, 22516, 77703, 22516};
  assert(!device_transfer::wifiStartupMemoryAboveObservedFailure(
      fragmentedAfterCycle));
  const device_transfer::NetworkMemorySnapshot admitted{
      60U * 1024U, 32U * 1024U, 48U * 1024U, 32U * 1024U};
  assert(device_transfer::wifiStartupMemoryAboveObservedFailure(admitted));
  // A resident driver's radio start keeps the total headroom a floor-passing
  // first use would have left, but not the first-use largest-block clauses.
  const device_transfer::NetworkMemorySnapshot residentDriver{21000, 0, 21000, 0};
  const device_transfer::NetworkMemorySnapshot residentAfterWalk{
      46923, 29684, 39291, 29684};
  assert(device_transfer::wifiRadioStartMemoryAboveObservedFailure(
      residentAfterWalk, residentDriver));
  const device_transfer::NetworkMemorySnapshot afterLowMemoryInit{
      42811 - 21000, 14836, 35179 - 21000, 14836};
  assert(!device_transfer::wifiRadioStartMemoryAboveObservedFailure(
      afterLowMemoryInit, residentDriver));
  // Without a measured allocation the full total floor applies.
  assert(!device_transfer::wifiRadioStartMemoryAboveObservedFailure(
      residentAfterWalk, {}));
  assert(device_transfer::wifiRadioStartMemoryAboveObservedFailure(
      {admitted.internalFree, 0, admitted.dmaFree, 0}, {}));
  assert(!device_transfer::wifiRadioStartMemoryAboveObservedFailure(
      {admitted.internalFree - 1, 0, admitted.dmaFree, 0}, {}));
  assert(!device_transfer::wifiRadioStartMemoryAboveObservedFailure(
      {admitted.internalFree, 0, admitted.dmaFree - 1, 0}, {}));
  assert(std::string(device_transfer::networkStartCode(
             device_transfer::NetworkStartStep::Memory)) == "wifi_memory");

  LanCredentials credentials;
  const auto valid = command("Home Wi-Fi", "correct horse battery staple");
  assert(device_transfer::parseRemoteDebugLanCommand(
             valid.data(), valid.size(), credentials) ==
         LanCommandParseResult::Valid);
  assert(credentials.ssid == "Home Wi-Fi");
  assert(credentials.password == "correct horse battery staple");

  const auto open = command("Developer Lab", "");
  assert(device_transfer::parseRemoteDebugLanCommand(
             open.data(), open.size(), credentials) ==
         LanCommandParseResult::Valid);
  assert(credentials.password.empty());

  device_transfer::LanSessionMode mode =
      device_transfer::LanSessionMode::Debug;
  const auto diagnostics = command(
      "Developer Lab", "diagnostic-password",
      device_transfer::kDiagnosticsLanCommandPrefix);
  assert(device_transfer::parseTransferLanCommand(
             diagnostics.data(), diagnostics.size(), mode, credentials) ==
         LanCommandParseResult::Valid);
  assert(mode == device_transfer::LanSessionMode::Diagnostics);

  const std::string ordinary = "enter|debug";
  assert(device_transfer::parseRemoteDebugLanCommand(
             reinterpret_cast<const uint8_t *>(ordinary.data()),
             ordinary.size(), credentials) ==
         LanCommandParseResult::NotLanCommand);

  assert(std::string(device_transfer::lanFallbackReasonForStatus(1, 1, 2)) ==
         "ssid_unavailable");
  assert(std::string(device_transfer::lanFallbackReasonForStatus(2, 1, 2)) ==
         "authentication_failed");
  assert(std::string(device_transfer::lanFallbackReasonForStatus(3, 1, 2)) ==
         "association_timeout");

  auto truncated = valid;
  truncated.pop_back();
  assert(device_transfer::parseRemoteDebugLanCommand(
             truncated.data(), truncated.size(), credentials) ==
         LanCommandParseResult::Invalid);

  const auto shortPassword = command("Home Wi-Fi", "short");
  assert(device_transfer::parseRemoteDebugLanCommand(
             shortPassword.data(), shortPassword.size(), credentials) ==
         LanCommandParseResult::Invalid);

  const auto longSsid = command(std::string(33, 's'), "password");
  assert(device_transfer::parseRemoteDebugLanCommand(
             longSsid.data(), longSsid.size(), credentials) ==
         LanCommandParseResult::Invalid);

  std::cout << "device transfer network protocol tests passed\n";
  return 0;
}
