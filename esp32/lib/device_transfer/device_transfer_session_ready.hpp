#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <string>

namespace device_transfer {

enum class SessionTransport : uint8_t { Hotspot = 1, Lan = 2 };

// Everything a phone needs to join and authenticate one map-transfer session.
// Holds the per-session secrets: send it only to the authenticated owner and
// never log it.
struct SessionReady {
  SessionTransport transport = SessionTransport::Hotspot;
  bool secureTransferV1 = false;
  bool signedMapStreamV1 = false;
  bool legacyArchiveDisabled = false;
  uint32_t transferGeneration = 0;
  uint32_t tlsIdentityVersion = 0;
  std::array<uint8_t, 4> address{};
  uint16_t port = 0;
  std::string tlsCertificateSha256; // 64 hexadecimal characters
  std::string sessionToken;         // 32 hexadecimal characters
  std::string ssid;                 // hotspot only
  std::string passphrase;           // hotspot only
};

enum class SessionStart : uint8_t { Stopped, Starting, Ready };

namespace session_ready_protocol {

inline constexpr char kPrefix[] = "DRDY";
inline constexpr uint8_t kVersion = 1;
inline constexpr uint8_t kMapMode = 1;
inline constexpr uint8_t kSecureTransferV1 = 1U << 0;
inline constexpr uint8_t kSignedMapStreamV1 = 1U << 1;
inline constexpr uint8_t kLegacyArchiveDisabled = 1U << 2;
inline constexpr size_t kFixedBytes = 70;
inline constexpr size_t kMaxSsidBytes = 32;
inline constexpr size_t kMinPassphraseBytes = 8;
inline constexpr size_t kMaxPassphraseBytes = 63;

inline bool appendHex(std::string &frame, const std::string &hex,
                      size_t bytes) {
  if (hex.size() != bytes * 2)
    return false;
  const auto nibble = [](char value) -> int {
    if (value >= '0' && value <= '9')
      return value - '0';
    if (value >= 'a' && value <= 'f')
      return value - 'a' + 10;
    return -1;
  };
  for (size_t index = 0; index < hex.size(); index += 2) {
    const int high = nibble(hex[index]);
    const int low = nibble(hex[index + 1]);
    if (high < 0 || low < 0)
      return false;
    frame.push_back(static_cast<char>((high << 4) | low));
  }
  return true;
}

inline void appendUnsigned(std::string &frame, uint32_t value, size_t bytes) {
  for (size_t index = 0; index < bytes; ++index)
    frame.push_back(static_cast<char>((value >> (8 * index)) & 0xff));
}

// Returns an empty frame for a session a phone could not use. The layout is
// documented as `DRDY` in docs/ble-protocol.md.
inline std::string encodeMapSession(const SessionReady &session) {
  const bool hotspot = session.transport == SessionTransport::Hotspot;
  const bool networkValid =
      hotspot ? !session.ssid.empty() && session.ssid.size() <= kMaxSsidBytes &&
                    session.passphrase.size() >= kMinPassphraseBytes &&
                    session.passphrase.size() <= kMaxPassphraseBytes
              : session.ssid.empty() && session.passphrase.empty();
  if (!networkValid || session.transferGeneration == 0 ||
      session.tlsIdentityVersion == 0 || session.port == 0 ||
      session.address == std::array<uint8_t, 4>{})
    return {};
  std::string frame;
  frame.reserve(kFixedBytes + 2 + session.ssid.size() +
                session.passphrase.size());
  frame.append(kPrefix, 4);
  frame.push_back(static_cast<char>(kVersion));
  frame.push_back(static_cast<char>(kMapMode));
  frame.push_back(static_cast<char>(session.transport));
  frame.push_back(static_cast<char>(
      (session.secureTransferV1 ? kSecureTransferV1 : 0U) |
      (session.signedMapStreamV1 ? kSignedMapStreamV1 : 0U) |
      (session.legacyArchiveDisabled ? kLegacyArchiveDisabled : 0U)));
  appendUnsigned(frame, session.transferGeneration, 4);
  appendUnsigned(frame, session.tlsIdentityVersion, 4);
  for (const uint8_t octet : session.address)
    frame.push_back(static_cast<char>(octet));
  appendUnsigned(frame, session.port, 2);
  if (!appendHex(frame, session.tlsCertificateSha256, 32) ||
      !appendHex(frame, session.sessionToken, 16))
    return {};
  frame.push_back(static_cast<char>(session.ssid.size()));
  frame += session.ssid;
  frame.push_back(static_cast<char>(session.passphrase.size()));
  frame += session.passphrase;
  return frame;
}

} // namespace session_ready_protocol
} // namespace device_transfer
