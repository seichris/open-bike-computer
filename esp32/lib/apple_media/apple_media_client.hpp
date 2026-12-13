#pragma once

#include "apple_media_protocol.hpp"
#include "../ble_navigation/ble_link_snapshot.hpp"

#include <cstdint>

struct ble_gap_event;

// GATT client for the iPhone's Apple Media Service on the existing BLE link.
// Compiled as no-ops in profiles without the Music screen
// (APPLE_MEDIA_CLIENT_ENABLED in include/nimble_connection_config.h).
namespace apple_media {

enum class LinkState : uint8_t {
  NoPhone,      // no authenticated iPhone session
  NeedsPairing, // iOS only offers the service to a bonded accessory
  Pairing,      // the iPhone is showing its pairing request
  Connecting,   // encrypted; discovering and subscribing
  Ready,
  Unavailable,  // encrypted, but the service was not offered
};

// Enables bonding and keeps stored bonds. Call once after NimBLE is
// initialised, in place of the bond-free default.
void configureSecurity();
// True while a Music screen exists in the screen configuration. Nothing is
// asked of the phone otherwise.
void setWanted(bool wanted);
// Host task. Only a connection that proved the stored bond may run AMS.
// Owner authorization is separate and is only used for an explicit Pair.
using PairRequest = void (*)();
void configurePairRequest(PairRequest request);
void updateLinks(const ble_link_snapshot::Link &media, bool mayPair, bool pairing);
void linkClosed(ble_link_snapshot::Key link);
// From the NimBLE GAP listener (host task).
void onGapEvent(const ble_gap_event *event);
// The rider tapped Pair: ask iOS to show its pairing request.
void requestPairing();
// Retries a discovery that found no service yet. Any task, about once a second.
void poll(uint32_t nowMs);
bool sendCommand(Command command);
LinkState linkState();
NowPlaying nowPlaying();

} // namespace apple_media
