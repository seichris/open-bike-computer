#pragma once

#include <cstddef>
#include <cstdint>

namespace gps_position_protocol {

struct Packet {
  int32_t latitudeMicrodegrees = 0;
  int32_t longitudeMicrodegrees = 0;
  bool hasHeading = false;
  uint16_t headingDegrees = 0;
  bool hasUnixTime = false;
  uint32_t unixTime = 0;
  bool hasSpeed = false;
  uint16_t speedCentimetersPerSecond = 0;
  bool hasAltitude = false;
  int16_t altitudeMeters = 0;
  bool hasDistance = false;
  uint32_t distanceMeters = 0;
  bool hasElapsed = false;
  uint32_t elapsedSeconds = 0;
  bool hasRouteRemaining = false;
  uint32_t routeRemainingMeters = 0;
  bool hasRideDetectionQuality = false;
  bool fixValid = false;
  bool hasHorizontalAccuracy = false;
  uint16_t horizontalAccuracyDecimeters = 0;
  bool hasSampleAge = false;
  uint16_t sampleAgeMs = 0;
};

constexpr std::size_t LEGACY_PACKET_LENGTH = 30;
constexpr std::size_t QUALITY_V1_PACKET_LENGTH = 36;
constexpr uint8_t QUALITY_V1_SCHEMA = 1;
constexpr uint8_t QUALITY_FIX_VALID = 1U << 0;
constexpr uint8_t QUALITY_ACCURACY_AVAILABLE = 1U << 1;
constexpr uint8_t QUALITY_KNOWN_FLAGS =
    QUALITY_FIX_VALID | QUALITY_ACCURACY_AVAILABLE;

inline uint32_t capturedAtMs(uint32_t arrivalMs, uint16_t sampleAgeMs) {
  return arrivalMs - static_cast<uint32_t>(sampleAgeMs);
}

inline uint16_t readUInt16LE(const uint8_t *bytes, std::size_t offset) {
  return static_cast<uint16_t>(bytes[offset]) |
         (static_cast<uint16_t>(bytes[offset + 1]) << 8);
}

inline uint32_t readUInt32LE(const uint8_t *bytes, std::size_t offset) {
  return static_cast<uint32_t>(bytes[offset]) |
         (static_cast<uint32_t>(bytes[offset + 1]) << 8) |
         (static_cast<uint32_t>(bytes[offset + 2]) << 16) |
         (static_cast<uint32_t>(bytes[offset + 3]) << 24);
}

inline bool decode(const uint8_t *bytes, std::size_t length, Packet &packet) {
  if (bytes == nullptr) return false;
  // Legacy senders can omit whole trailing fields. A partial field must
  // never replace a complete fix or renew its arrival timestamp.
  switch (length) {
  case 8:  // coordinates
  case 10: // heading
  case 14: // Unix time
  case 16: // speed
  case 18: // altitude
  case 22: // distance
  case 26: // elapsed
  case LEGACY_PACKET_LENGTH: // route remaining
  case QUALITY_V1_PACKET_LENGTH:
    break;
  default:
    return false;
  }

  Packet decoded{};
  decoded.latitudeMicrodegrees =
      static_cast<int32_t>(readUInt32LE(bytes, 0));
  decoded.longitudeMicrodegrees =
      static_cast<int32_t>(readUInt32LE(bytes, 4));
  // Legacy and quality-v1 packets share the same WGS-84 coordinate domain.
  // Reject before mutating the map or recording mailbox arrival freshness.
  if (decoded.latitudeMicrodegrees < -90'000'000 ||
      decoded.latitudeMicrodegrees > 90'000'000 ||
      decoded.longitudeMicrodegrees < -180'000'000 ||
      decoded.longitudeMicrodegrees > 180'000'000) {
    return false;
  }
  if (length >= 10) {
    const uint16_t heading = readUInt16LE(bytes, 8);
    decoded.hasHeading = heading < 360U;
    decoded.headingDegrees = decoded.hasHeading ? heading : 0U;
  }
  if (length >= 14) {
    decoded.hasUnixTime = true;
    decoded.unixTime = readUInt32LE(bytes, 10);
  }
  if (length >= 16) {
    const uint16_t speed = readUInt16LE(bytes, 14);
    decoded.hasSpeed = speed != UINT16_MAX;
    decoded.speedCentimetersPerSecond = speed;
  }
  if (length >= 18) {
    decoded.hasAltitude = true;
    decoded.altitudeMeters =
        static_cast<int16_t>(readUInt16LE(bytes, 16));
  }
  if (length >= 22) {
    decoded.distanceMeters = readUInt32LE(bytes, 18);
    decoded.hasDistance = decoded.distanceMeters != UINT32_MAX;
  }
  if (length >= 26) {
    decoded.elapsedSeconds = readUInt32LE(bytes, 22);
    decoded.hasElapsed = decoded.elapsedSeconds != UINT32_MAX;
  }
  if (length >= 30) {
    const uint32_t remaining = readUInt32LE(bytes, 26);
    decoded.hasRouteRemaining = remaining != UINT32_MAX;
    decoded.routeRemainingMeters = remaining;
  }
  if (length == QUALITY_V1_PACKET_LENGTH) {
    const uint8_t schema = bytes[30];
    const uint8_t flags = bytes[31];
    const uint16_t accuracy = readUInt16LE(bytes, 32);
    const uint16_t sampleAge = readUInt16LE(bytes, 34);
    const bool accuracyAvailable =
        (flags & QUALITY_ACCURACY_AVAILABLE) != 0;
    const bool accuracySentinel = accuracy == UINT16_MAX;
    const bool sampleAgeAvailable = sampleAge != UINT16_MAX;
    if (schema != QUALITY_V1_SCHEMA || (flags & ~QUALITY_KNOWN_FLAGS) != 0 ||
        accuracyAvailable == accuracySentinel ||
        (((flags & QUALITY_FIX_VALID) != 0) &&
         (!decoded.hasSpeed || !accuracyAvailable || !sampleAgeAvailable))) {
      return false;
    }
    decoded.hasRideDetectionQuality = true;
    decoded.fixValid = (flags & QUALITY_FIX_VALID) != 0;
    decoded.hasHorizontalAccuracy = accuracyAvailable;
    decoded.horizontalAccuracyDecimeters =
        accuracyAvailable ? accuracy : 0U;
    decoded.hasSampleAge = sampleAgeAvailable;
    decoded.sampleAgeMs = sampleAgeAvailable ? sampleAge : 0U;
  }
  packet = decoded;
  return true;
}

// A phone or Watch packet carries two kinds of data. The position fields are
// what a board's own receiver also measures, so position_source may keep them
// from the receiver. The ride totals exist only on the phone or Watch, so they
// apply whichever source owns the position; otherwise a receiver fix would
// freeze distance, elapsed time and route remaining at the last phone value.
template <typename RideData>
inline void applyPosition(const Packet &packet, RideData &rideData) {
  rideData.latitude =
      static_cast<double>(packet.latitudeMicrodegrees) / 1000000.0;
  rideData.longitude =
      static_cast<double>(packet.longitudeMicrodegrees) / 1000000.0;
  rideData.fixMode = 3;
  rideData.satellites = 10;
  rideData.speed = 0;
  rideData.altitude = 0;
  rideData.headingValid = packet.hasHeading;
  if (packet.hasHeading) {
    rideData.heading = packet.headingDegrees;
  }
  if (packet.hasSpeed) {
    rideData.speed = static_cast<uint16_t>(
        (packet.speedCentimetersPerSecond * 36U + 500U) / 1000U);
  }
  if (packet.hasAltitude) {
    rideData.altitude = packet.altitudeMeters;
  }
}

template <typename RideData>
inline void applyRideTotals(const Packet &packet, RideData &rideData) {
  rideData.distanceTraveled = packet.hasDistance ? packet.distanceMeters : 0U;
  rideData.elapsedSeconds = packet.hasElapsed ? packet.elapsedSeconds : 0U;
  rideData.hasRouteRemaining = packet.hasRouteRemaining;
  rideData.routeRemaining =
      packet.hasRouteRemaining ? packet.routeRemainingMeters : 0U;
}

// appliesToPosition is false while the board's own receiver owns the position.
template <typename RideData>
inline void apply(const Packet &packet, bool appliesToPosition,
                  RideData &rideData) {
  if (appliesToPosition) {
    applyPosition(packet, rideData);
  }
  applyRideTotals(packet, rideData);
}

template <typename RideData>
inline bool decodeAndApply(const uint8_t *bytes, std::size_t length,
                           RideData &rideData,
                           Packet *decodedPacket = nullptr) {
  Packet packet{};
  if (!decode(bytes, length, packet)) {
    return false;
  }
  apply(packet, true, rideData);
  if (decodedPacket != nullptr) {
    *decodedPacket = packet;
  }
  return true;
}

} // namespace gps_position_protocol
