#pragma once

// PlatformIO preincludes this file before NimBLE-Arduino and application
// sources. Including sdkconfig.h first consumes its generated definition; the
// project-wide replacement below therefore remains authoritative for the rest
// of each translation unit.
#include <sdkconfig.h>
#include "ble_profile.h"
#if BICINO_TWO_LINK && !defined(BICINO_MEDIA_HOOKS)
#error "Two-link builds require the pinned NimBLE media hooks"
#endif

#ifdef CONFIG_BT_NIMBLE_MAX_CONNECTIONS
#undef CONFIG_BT_NIMBLE_MAX_CONNECTIONS
#endif
#if BICINO_TWO_LINK
#define CONFIG_BT_NIMBLE_MAX_CONNECTIONS 2
#else
#define CONFIG_BT_NIMBLE_MAX_CONNECTIONS 1
#endif

// The device is a BLE peripheral and broadcaster only: it never scans for or
// connects to other devices. Compiling the central and observer roles out of
// NimBLE-Arduino drops the GATT client, scan and remote-attribute code from
// every image. The generated sdkconfig enables both roles and also carries
// the legacy CONFIG_NIMBLE_ROLE_* aliases, which nimconfig_rename.h would turn
// back into the current names, so both spellings are consumed here and
// nimconfig.h is told not to re-enable the roles through its *_DISABLED
// switches. The port then derives MYNEWT_VAL_BLE_ROLE_CENTRAL/OBSERVER as 0.
#undef CONFIG_BT_NIMBLE_ROLE_CENTRAL
#undef CONFIG_NIMBLE_ROLE_CENTRAL
#define CONFIG_BT_NIMBLE_ROLE_CENTRAL_DISABLED 1

#undef CONFIG_BT_NIMBLE_ROLE_OBSERVER
#undef CONFIG_NIMBLE_ROLE_OBSERVER
#define CONFIG_BT_NIMBLE_ROLE_OBSERVER_DISABLED 1

// The Music screen reads the iPhone's Apple Media Service over the existing
// link, so the profiles that draw it (the same condition as
// screen_configuration_protocol::MUSIC_SCREEN_ENABLED) compile the four GATT
// client procedures that needs. The central and observer roles stay out:
// the device still never scans or initiates a connection.
#if BICINO_TWO_LINK
#define APPLE_MEDIA_CLIENT_ENABLED 1
#define MYNEWT_VAL_BLE_GATT_DISC_SVC_UUID (1)
#define MYNEWT_VAL_BLE_GATT_DISC_ALL_CHRS (1)
#define MYNEWT_VAL_BLE_GATT_DISC_ALL_DSCS (1)
#define MYNEWT_VAL_BLE_GATT_WRITE (1)
// Keep space for the old and replacement keys until the new owner record
// is durable. music_bond::Store removes every non-current bond on commit
// and on boot. The original eight CCCDs suffice for one authorized phone.
#else
#define APPLE_MEDIA_CLIENT_ENABLED 0
#endif
