#pragma once

#include "apple_media_protocol.hpp"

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
// The owner-authenticated session on `connHandle` is up.
void onSessionAuthenticated(uint16_t connHandle);
// The link dropped, or its session stopped speaking for the owner.
void onDisconnected();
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
