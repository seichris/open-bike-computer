#pragma once

// PlatformIO opts in per profile with the complete NimBLE media hook set.
// Random identities cannot retain a bond. Keep the one-link rollback override.
#ifndef BICINO_TWO_LINK
#if defined(BICINO_MEDIA_HOOKS) && BICINO_MEDIA_HOOKS && !defined(BLE_DEV_RANDOM_IDENTITY)
#define BICINO_TWO_LINK 1
#else
#define BICINO_TWO_LINK 0
#endif
#endif
#if BICINO_TWO_LINK && (defined(BLE_DEV_RANDOM_IDENTITY) || \
    !defined(BICINO_MEDIA_HOOKS) || !BICINO_MEDIA_HOOKS)
#error "Two links require a stable identity and the NimBLE media hooks"
#endif

// Two links share one ride writer. One-link diagnostic profiles also exercise
// explicit leases, including when testing a rollback.
#if BICINO_TWO_LINK || (defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS)
#define BICINO_EXPLICIT_LEASE 1
#else
#define BICINO_EXPLICIT_LEASE 0
#endif
