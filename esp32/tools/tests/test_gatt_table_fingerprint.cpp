#include "../../lib/apple_media/gatt_table_fingerprint.hpp"

#include <cassert>
#include <cstdio>

using apple_media::GattTableFingerprint;
using apple_media::planGattTableChange;

namespace {

const uint8_t kGap[] = {0x00, 0x18};
const uint8_t kGatt[] = {0x01, 0x18};
const uint8_t kServiceChanged[] = {0x05, 0x2a};
const uint8_t kNavigation[16] = {0x9e, 0xca, 0xdc, 0x24, 0x0e, 0xe5, 0xa9, 0xe0,
                                 0x93, 0xf3, 0xa3, 0xb5, 0x01, 0x00, 0x40, 0x6e};
const uint8_t kInstruction[] = {0x6e, 0x2a};
const uint8_t kScreens[] = {0x70, 0x2a};
const uint8_t kUserDescription[] = {0x01, 0x29};

constexpr uint16_t kWrite = 0x0008, kNotify = 0x0010, kIndicate = 0x0020;

// The services the stack registers ahead of the application's.
void addStackServices(GattTableFingerprint &table) {
  table.addService(kGap, sizeof(kGap), 1, 5);
  table.addService(kGatt, sizeof(kGatt), 6, 9);
  table.addCharacteristic(kServiceChanged, sizeof(kServiceChanged), kIndicate);
}

uint64_t normalBoot() {
  GattTableFingerprint table;
  addStackServices(table);
  table.addService(kNavigation, sizeof(kNavigation), 10, 16);
  table.addCharacteristic(kInstruction, sizeof(kInstruction),
                          kWrite | kNotify);
  table.addCharacteristic(kScreens, sizeof(kScreens), kWrite | kNotify);
  return table.value();
}

void sameTableGivesSameFingerprint() {
  assert(normalBoot() == normalBoot());
  assert(normalBoot() != GattTableFingerprint().value());
}

void everyHandleMovingChangeIsSeen() {
  const uint64_t normal = normalBoot();

  // A boot that leaves a characteristic out, as a maintenance boot does.
  GattTableFingerprint fewer;
  addStackServices(fewer);
  fewer.addService(kNavigation, sizeof(kNavigation), 10, 13);
  fewer.addCharacteristic(kInstruction, sizeof(kInstruction),
                          kWrite | kNotify);
  assert(fewer.value() != normal);

  // The same characteristics in another order swap their handles.
  GattTableFingerprint swapped;
  addStackServices(swapped);
  swapped.addService(kNavigation, sizeof(kNavigation), 10, 16);
  swapped.addCharacteristic(kScreens, sizeof(kScreens), kWrite | kNotify);
  swapped.addCharacteristic(kInstruction, sizeof(kInstruction),
                            kWrite | kNotify);
  assert(swapped.value() != normal);

  // Dropping Notify removes that characteristic's subscription descriptor.
  GattTableFingerprint quieter;
  addStackServices(quieter);
  quieter.addService(kNavigation, sizeof(kNavigation), 10, 15);
  quieter.addCharacteristic(kInstruction, sizeof(kInstruction),
                            kWrite | kNotify);
  quieter.addCharacteristic(kScreens, sizeof(kScreens), kWrite);
  assert(quieter.value() != normal);

  // A descriptor added to the last characteristic.
  GattTableFingerprint described;
  addStackServices(described);
  described.addService(kNavigation, sizeof(kNavigation), 10, 17);
  described.addCharacteristic(kInstruction, sizeof(kInstruction),
                              kWrite | kNotify);
  described.addCharacteristic(kScreens, sizeof(kScreens), kWrite | kNotify);
  described.addDescriptor(kUserDescription, sizeof(kUserDescription), 0x01);
  assert(described.value() != normal);

  // The same service shifted by something registered ahead of it.
  GattTableFingerprint shifted;
  addStackServices(shifted);
  shifted.addService(kNavigation, sizeof(kNavigation), 12, 18);
  shifted.addCharacteristic(kInstruction, sizeof(kInstruction),
                            kWrite | kNotify);
  shifted.addCharacteristic(kScreens, sizeof(kScreens), kWrite | kNotify);
  assert(shifted.value() != normal);
}

void kindsAndLengthsDoNotRunTogether() {
  GattTableFingerprint asCharacteristic;
  asCharacteristic.addCharacteristic(kInstruction, sizeof(kInstruction), 0);
  GattTableFingerprint asInclude;
  asInclude.addIncludedService(kInstruction, sizeof(kInstruction));
  assert(asCharacteristic.value() != asInclude.value());

  // A missing UUID is a length of zero, not a crash.
  GattTableFingerprint unnamed;
  unnamed.addService(nullptr, 0, 1, 2);
  GattTableFingerprint named;
  named.addService(kGap, sizeof(kGap), 1, 2);
  assert(unnamed.value() != named.value());
}

void planFollowsTheStoredFingerprint() {
  // First boot of this firmware: nothing is known about what phones cached.
  auto plan = planGattTableChange(false, 0, 7, false);
  assert(plan.indicate && plan.dropStoredSubscriptions && plan.store);

  // The table of the previous boot: nothing to say, nothing to write.
  plan = planGattTableChange(true, 7, 7, false);
  assert(!plan.indicate && !plan.dropStoredSubscriptions && !plan.store);

  // Another table.
  plan = planGattTableChange(true, 7, 8, false);
  assert(plan.indicate && plan.dropStoredSubscriptions && plan.store);

  // Unchanged, but a phone has not been back since an earlier change: the
  // indication is queued again, and the subscriptions phones made on this
  // table since then are kept.
  plan = planGattTableChange(true, 7, 7, true);
  assert(plan.indicate && !plan.dropStoredSubscriptions && !plan.store);

  // A stored value of zero is still a stored value.
  plan = planGattTableChange(true, 0, 0, false);
  assert(!plan.indicate && !plan.store);
}

} // namespace

int main() {
  sameTableGivesSameFingerprint();
  everyHandleMovingChangeIsSeen();
  kindsAndLengthsDoNotRunTogether();
  planFollowsTheStoredFingerprint();
  std::puts("gatt table fingerprint: ok");
  return 0;
}
