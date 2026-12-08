#pragma once

// PlatformIO preincludes this file before NimBLE-Arduino and application
// sources. Including sdkconfig.h first consumes its generated definition; the
// project-wide replacement below therefore remains authoritative for the rest
// of each translation unit.
#include <sdkconfig.h>

#ifdef CONFIG_BT_NIMBLE_MAX_CONNECTIONS
#undef CONFIG_BT_NIMBLE_MAX_CONNECTIONS
#endif
#define CONFIG_BT_NIMBLE_MAX_CONNECTIONS 1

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
#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS && \
    !defined(BLE_DEV_RANDOM_IDENTITY)
#define APPLE_MEDIA_CLIENT_ENABLED 1
#define MYNEWT_VAL_BLE_GATT_DISC_SVC_UUID (1)
#define MYNEWT_VAL_BLE_GATT_DISC_ALL_CHRS (1)
#define MYNEWT_VAL_BLE_GATT_DISC_ALL_DSCS (1)
#define MYNEWT_VAL_BLE_GATT_WRITE (1)
// These profiles keep bonds, and the stack stores one record for every
// characteristic a bonded phone subscribes to: up to six here (five of the
// navigation service and Service Changed). The generated limit of eight is
// used up by the second phone, and the stack then deletes the oldest bond to
// make room. Eight records for each of the three bonds keeps the bond limit
// the only one a rider can reach.
#ifdef CONFIG_BT_NIMBLE_MAX_CCCDS
#undef CONFIG_BT_NIMBLE_MAX_CCCDS
#endif
#define CONFIG_BT_NIMBLE_MAX_CCCDS 24
#else
#define APPLE_MEDIA_CLIENT_ENABLED 0
#endif
