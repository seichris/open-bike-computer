#pragma once

struct ble_gap_event;

// Tells bonded phones when this boot's attribute table differs from the one
// they cached. No-ops in profiles without the Music screen, which keep no
// bonds (APPLE_MEDIA_CLIENT_ENABLED in include/nimble_connection_config.h).
namespace apple_media {

// Call once per boot, after the GATT server has started and before
// advertising, so that no phone is connected while the store is rewritten.
void announceGattTableChange();
// From the NimBLE GAP listener (host task): records that a phone has
// acknowledged its indication.
void onGattTableGapEvent(const ble_gap_event *event);

} // namespace apple_media
