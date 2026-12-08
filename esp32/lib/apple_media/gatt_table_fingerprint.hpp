#pragma once

#include <cstddef>
#include <cstdint>

// A bonded iPhone keeps this device's attribute table from one connection to
// the next and reads it again only after a Service Changed indication. The
// fingerprint tells a boot whose table differs from the one the phone last saw
// (another boot mode, a firmware update) from a boot that kept it.
namespace apple_media {

// Order-sensitive digest of the registered table. The handles of every
// attribute follow from each service's handle range and the order, properties
// and descriptors of its characteristics, so those are what is fed in.
class GattTableFingerprint {
public:
  void addService(const uint8_t *uuid, size_t uuidLength, uint16_t handle,
                  uint16_t endGroupHandle) {
    addByte(kService);
    addUuid(uuid, uuidLength);
    addU16(handle);
    addU16(endGroupHandle);
  }

  void addIncludedService(const uint8_t *uuid, size_t uuidLength) {
    addByte(kInclude);
    addUuid(uuid, uuidLength);
  }

  void addCharacteristic(const uint8_t *uuid, size_t uuidLength,
                         uint16_t flags) {
    addByte(kCharacteristic);
    addUuid(uuid, uuidLength);
    addU16(flags);
  }

  void addDescriptor(const uint8_t *uuid, size_t uuidLength, uint8_t flags) {
    addByte(kDescriptor);
    addUuid(uuid, uuidLength);
    addByte(flags);
  }

  uint64_t value() const { return hash; }

private:
  enum : uint8_t {
    kService = 1,
    kInclude = 2,
    kCharacteristic = 3,
    kDescriptor = 4
  };

  void addByte(uint8_t byte) {
    hash ^= byte;
    hash *= 0x100000001b3ULL; // FNV-1a, 64 bit
  }

  void addU16(uint16_t value) {
    addByte(static_cast<uint8_t>(value & 0xff));
    addByte(static_cast<uint8_t>(value >> 8));
  }

  void addUuid(const uint8_t *uuid, size_t length) {
    addByte(static_cast<uint8_t>(length));
    for (size_t i = 0; uuid != nullptr && i < length; ++i)
      addByte(uuid[i]);
  }

  uint64_t hash = 0xcbf29ce484222325ULL;
};

struct GattTableChangePlan {
  // Queue a Service Changed indication for every bonded phone.
  bool indicate = false;
  // Stored subscriptions name handles of the previous table: drop them.
  bool dropStoredSubscriptions = false;
  // Remember the current fingerprint once the steps above are done.
  bool store = false;
};

// `indicationPending`: a bonded phone has not yet received an indication that
// an earlier boot queued. The handle range of that indication lives in RAM
// only, so it has to be set again on every boot until the phone has it.
constexpr GattTableChangePlan planGattTableChange(bool hasStored,
                                                  uint64_t stored,
                                                  uint64_t current,
                                                  bool indicationPending) {
  const bool changed = !hasStored || stored != current;
  return GattTableChangePlan{changed || indicationPending, changed, changed};
}

} // namespace apple_media
