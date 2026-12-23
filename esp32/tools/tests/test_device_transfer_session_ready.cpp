#include "../../lib/ble_navigation/map_transfer_status_chunk_session.hpp"
#include "../../lib/device_transfer/device_transfer_session_ready.hpp"

#include <cassert>
#include <cstdio>
#include <string>

using device_transfer::SessionReady;
using device_transfer::SessionTransport;
using device_transfer::session_ready_protocol::encodeMapSession;

static std::string hex(const std::string &bytes) {
  std::string result;
  char digits[3];
  for (const char byte : bytes) {
    std::snprintf(digits, sizeof(digits), "%02x",
                  static_cast<unsigned>(static_cast<unsigned char>(byte)));
    result += digits;
  }
  return result;
}

static SessionReady hotspot() {
  SessionReady session;
  session.secureTransferV1 = true;
  session.signedMapStreamV1 = true;
  session.legacyArchiveDisabled = true;
  session.transferGeneration = 0x01020304;
  session.tlsIdentityVersion = 9;
  session.address = {192, 168, 4, 1};
  session.port = 8080;
  session.tlsCertificateSha256 =
      "202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f";
  session.sessionToken = "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf";
  session.ssid = "Bicino-Transfer";
  session.passphrase = "0123456789abcdefghijkLMN";
  return session;
}

template <typename Change> static bool refused(Change change) {
  SessionReady session = hotspot();
  change(session);
  return encodeMapSession(session).empty();
}

int main() {
  // The same frame as `sessionReadyFrame` in the Swift tests.
  const std::string frame = encodeMapSession(hotspot());
  assert(hex(frame) ==
      "44524459010101070403020109000000c0a80401901f20212223242526272829"
      "2a2b2c2d2e2f303132333435363738393a3b3c3d3e3fa0a1a2a3a4a5a6a7a8a9"
      "aaabacadaeaf0f426963696e6f2d5472616e7366657218303132333435363738"
      "396162636465666768696a6b4c4d4e");
  assert(frame.size() == 111);
  // One protected notification at the pairing MTU of 185, and at the smallest
  // MTU that carries it: 111 bytes, 22 of protection and the 3-byte header.
  using map_transfer_status_protocol::fitsAuthenticatedNotification;
  assert(fitsAuthenticatedNotification(frame.size(), 185, 256));
  assert(fitsAuthenticatedNotification(frame.size(), 136, 256));
  assert(!fitsAuthenticatedNotification(frame.size(), 135, 256));

  // The longest network name and password need an MTU of 192. On a link with
  // the pairing minimum the full status carries such a session instead.
  SessionReady longest = hotspot();
  longest.ssid.assign(32, 's');
  longest.passphrase.assign(63, 'p');
  assert(encodeMapSession(longest).size() == 167);
  assert(fitsAuthenticatedNotification(167, 192, 256));
  assert(!fitsAuthenticatedNotification(167, 185, 256));

  SessionReady lan = hotspot();
  lan.transport = SessionTransport::Lan;
  assert(encodeMapSession(lan).empty()); // no hotspot credentials over LAN
  lan.ssid.clear();
  lan.passphrase.clear();
  assert(encodeMapSession(lan).size() == 72);

  assert(refused([](SessionReady &s) { s.ssid.clear(); }));
  assert(refused([](SessionReady &s) { s.ssid.assign(33, 's'); }));
  assert(refused([](SessionReady &s) { s.passphrase = "1234567"; }));
  assert(refused([](SessionReady &s) { s.passphrase.assign(64, 'p'); }));
  assert(refused([](SessionReady &s) { s.transferGeneration = 0; }));
  assert(refused([](SessionReady &s) { s.tlsIdentityVersion = 0; }));
  assert(refused([](SessionReady &s) { s.port = 0; }));
  assert(refused([](SessionReady &s) { s.address = {}; }));
  assert(refused([](SessionReady &s) { s.sessionToken.pop_back(); }));
  assert(refused([](SessionReady &s) { s.sessionToken[0] = 'G'; }));
  assert(refused([](SessionReady &s) { s.tlsCertificateSha256.clear(); }));
  return 0;
}
