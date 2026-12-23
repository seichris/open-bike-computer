#pragma once

#include "ble_link_snapshot.hpp"
#include "device_ownership.hpp"
#include "gps_position_protocol.hpp"
#include "ride_delivery_protocol.hpp"
#if FIRMWARE_DIAGNOSTICS
#include "renderer_diagnostics_ble_protocol.hpp"
#endif
#include "scoped_watch_payload_policy.hpp"
#include <cstring>
#include <string>

namespace ble_session_policy {
using namespace ble_link_snapshot;
using device_ownership::AuthenticatedChannel;
using device_ownership::WriteKind;

// Provisional values, not derived from completed Stage 0 measurements. On
// 2026-12-23 the maintainer accepted them for the standard 1.75-inch and
// 2.06-inch AMOLED production profiles. Each board's Stage 6 checks still
// gate its release (docs/plans/two-link-ble-plan.md, "Open decisions").
// BLE advertising units are 0.625 ms.
constexpr uint32_t kWatchReservationMs = 120000;
constexpr uint32_t kFastRecoveryMs = 30000;
constexpr uint32_t kUnprovenLinkMs = 12000;
constexpr uint16_t kSlowMin = 1440;
constexpr uint16_t kSlowMax = 1760;

enum class Advertising : uint8_t { Off, Fast, Slow };

inline Advertising advertising(const Registry &links, bool admitsTwo,
                               bool watchRegistered, bool fast) {
  if (links.count() == 0) return Advertising::Fast;
  if (!admitsTwo || links.count() == kMaxLinks) return Advertising::Off;
  const auto sole = links.current();
  if (sole.closing ||
      ((sole.role == Role::Owner || sole.media) && !watchRegistered))
    return Advertising::Off;
  return fast ? Advertising::Fast : Advertising::Slow;
}

struct Admission {
  AuthenticatedChannel effective;
  WriteKind kind;
  bool valid;
};

inline Admission classify(AuthenticatedChannel channel, const std::string &value,
                          bool watch) {
  using Channel = AuthenticatedChannel;
  const auto *bytes = reinterpret_cast<const uint8_t *>(value.data());
  const bool nav = channel == Channel::Navigation;
  const bool settings = channel == Channel::Settings;
  const Admission denied{channel, WriteKind::RideState, false};
  // NavigationClear envelopes are validated against the exact command,
  // member, size and scoped payload again after unwrapping.
  if (watch && nav && value.size() >= 4 &&
      !std::memcmp(bytes, ride_delivery_protocol::COMMAND_PREFIX, 4)) {
    ride_delivery_protocol::CommandMember member{};
    return {channel, WriteKind::RideState,
            ride_delivery_protocol::decodeCommand(bytes, value.size(), member) &&
            member.type == ride_delivery_protocol::CommandType::NavigationClear};
  }
  if (watch && (settings || (nav &&
      !scoped_watch_payload_policy::allowsNavigationPayload(bytes, value.size()))))
    return denied;
  const auto prefix = [&value](const char *name) {
    return value.compare(0, std::strlen(name), name) == 0;
  };
#if FIRMWARE_DIAGNOSTICS
  if (!watch && channel == Channel::Gps &&
      renderer_diagnostics_ble_protocol::hasReplaySamplePrefix(bytes, value.size())) {
    renderer_diagnostics_ble_protocol::ReplaySample sample{};
    if (!renderer_diagnostics_ble_protocol::decodeReplaySample(bytes, value.size(), sample))
      return denied;
    return {channel, WriteKind::OwnerOperation, true};
  }
#endif
  if (channel == Channel::Gps || (nav && prefix("GPSP"))) {
    const size_t offset = nav ? 4 : 0;
    gps_position_protocol::Packet packet{};
    if (!gps_position_protocol::decode(bytes + offset, value.size() - offset, packet))
      return denied;
    const bool ride = packet.hasDistance || packet.hasElapsed || packet.hasRouteRemaining;
    return {Channel::Gps, ride ? WriteKind::RidePosition : WriteKind::MapPosition, true};
  }
  if (channel == Channel::ScreenConfiguration)
    return {channel, WriteKind::OwnerOperation, !watch};
  if (!settings && !nav) return {channel, WriteKind::RideState, true};
  if (prefix("RAUT")) return {Channel::RideAutomation, WriteKind::RideState, true};
  if (prefix("MTRN") || prefix("DTRN"))
    return {channel, WriteKind::OwnerOperation, !watch};
  if (prefix("CAPS"))
    return {channel, WriteKind::Capabilities, !watch || value.size() == 5};
  if (settings || prefix("MSET") || prefix("MOPQ|") || prefix("MSTS") ||
      prefix("DSTS") || prefix("DLST") || prefix("DNST") || prefix("SNDP") ||
      prefix("SNDH") || prefix("WRS1") || prefix("RDMS") || prefix("RBM1") ||
      prefix("RBW1") || prefix("GRUP"))
    return {channel, WriteKind::OwnerControl, !watch};
  // Unknown navigation bytes must never reach the navigation parser via
  // the owner-only path. Route data and ride-delivery envelopes need a lease.
  return {channel, WriteKind::RideState, true};
}

} // namespace ble_session_policy
