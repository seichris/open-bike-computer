#pragma once

// Experimental branch. A production image never opts in through an inherited
// flag. A one-link diagnostic build exercises explicit leases and rollback.
#if defined(FIRMWARE_DIAGNOSTICS) && FIRMWARE_DIAGNOSTICS
#define BICINO_EXPLICIT_LEASE 1
#else
#define BICINO_EXPLICIT_LEASE 0
#endif

#ifndef BICINO_TWO_LINK
#if BICINO_EXPLICIT_LEASE && !defined(BLE_DEV_RANDOM_IDENTITY) && \
    (defined(WAVESHARE_AMOLED_175) || defined(WAVESHARE_AMOLED_206))
#define BICINO_TWO_LINK 1
#else
#define BICINO_TWO_LINK 0
#endif
#endif
#if BICINO_TWO_LINK && (!BICINO_EXPLICIT_LEASE || defined(BLE_DEV_RANDOM_IDENTITY) || \
    !(defined(WAVESHARE_AMOLED_175) || defined(WAVESHARE_AMOLED_206)))
#error "Two links require a stable-identity diagnostic AMOLED target"
#endif
