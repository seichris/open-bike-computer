# Bicino v0.3.8 build 112 candidate

The previous release is v0.3.7 build 111 (`b8ed75ee3`). This candidate starts at
`de3edc89778e79dbca44fe53d9f497c9c115ebc3` after #1174, #1176, #1180 and #1164. The release change bumps the shared
revision in `esp32/platformio.ini` and records qualification here. The production
targets are `WAVESHARE_AMOLED_175_PRODUCTION` and
`WAVESHARE_AMOLED_206_PRODUCTION`.

## Changes for riders

- Add Music controls for a paired iPhone and keep its Bluetooth connection
  during supported Watch rides. Bring Speed, Power & Cadence and Clock to
  the production screen list (#1055, #1078, #1140, #1167).
- Use the language sent by the companion for screen text and navigation
  instructions on supported versions (#1120, #1124, #1137, #1138).
- Keep route progress and workout information current through phone and
  Watch handoffs. Improve recovery after a disconnect or interrupted workout
  (#1127, #1130, #1131, #1135, #1143).
- List installed maps sooner after restart and include maps installed during
  a ride. Allow removal of a recently used map. Check map activation with a
  fixed memory budget and avoid rereading an entire map on selection
  (#1132, #1141, #1168, #1170, #1172, #1174, #1181).
- Draw dense maps faster, show the Wi-Fi prompt earlier and receive map
  data faster (#1165, #1169, #1177). Keep production FMD1 building pages
  disabled per [the rollout gates](../fmd-building-pages.md#rollout-gates).
- Improve recovery from memory pressure and guard sleep, wake and ownership
  reset (#1128, #1134).
- Enable Clock and Music when creating a screen layout on supported boards.
  Reopening a saved layout preserves the rider's screen choices (#1192).
- Wake a standard 1.75-inch board with a short PWR press or with BOOT
  (#1164, #1192). The GNSS and 2.06-inch production defaults are unchanged.

## Integration and companion

This revision incorporates main at `f04a80887f43eb5669095d6ebbb9882d4c21f08b`
after #1193. The maintainer accepted the outstanding standby drain risk for
integration on the standard 1.75-inch board. The
[paired comparison](../pwr-wake-battery-test.md) and extended sleep
checks remain open for release. No battery savings are claimed.

Apple released Bicino 1.21 (47) on December 26. It supports the Music
screen and uses BLE client version 43. Use the latest app for qualification.
The screen editor changes in #1192 came after 1.21. Confirm the shipping
phone and Watch pair against the previous release and this candidate.

## Earlier hardware evidence

These observations were made on a standard 1.75-inch board on December 26.
Use the commit and binary digest to distinguish them from the new candidate.

- At `df9767594`, build 112 passed flash readback and authenticated boot.
  The operator verified screen fit, Music controls and the Watch timer with
  the phone locked mid-ride, recovery after Bluetooth interruptions and Music
  after the ride. Automatic diagnostics failed during handback and a manual
  retry succeeded. Retest automatic collection after handback.
  Firmware SHA-256 `5e89e83ba681f86b6966de9d120f4b7041f4ae7e6d2d0a0178d665e1551606dd`.
- At `88082c8dd`, a separate 0.3.8 build 111 passed PWR wake on USB and
  both PWR and BOOT wake on battery. This was a local production-profile
  build, distinct from public v0.3.7 build 111.
  Firmware SHA-256 `315beb8602c1e06937f5d5307046a54738e031e3744c85658e0130a0b42b998f`.
- The production map request from the development app failed App Attest
  environment validation before transfer. Use the released app for the
  signed local map test and verify activation on the board.

## December 27 follow-up on the standard 1.75-inch board

The tested production image came from `0c8212bc2a8b505361d43a20f7a23dfd456c3767`.
Its application SHA-256 was
`d571df3ac94c141fa6711484488d88f23439f11d37d5694681215c1490935222`.
The sync with #1193 changed two ESP32 tests and no firmware runtime source.
Rebuilds embed their own commit identity. Keep these results tied to the
tested image. The phone ran Bicino Dev 1.11 (33) with its Dev Watch companion.

- The earlier `3bda556d1` image dropped three events after a PWR wake
  and one after a BOOT wake. Reserve 32 ordinary recorder slots instead
  of 24, keeping eight critical slots. Both battery wakes now retain
  authentication. Queue depth reached 26 with no reported drops or storage
  errors. A short PWR wake stayed on the starting screen and the following
  press moved back one screen. BOOT also woke the display.
- With no further interaction, transfer exit to controlled shutdown took
  120.103 s on USB and 120.307 s on battery. Earlier button use restarted
  the two-minute timer. The timeout policy is unchanged.
- Distinguish missing blocks from read or decode errors. The operator saw
  streets at a simulated location inside the installed map. The firmware
  reported available there and missing blocks again after real location
  resumed outside coverage. A signed map transfer remains a separate test.
- The Watch ride timer, Music pause, resume and next worked, including
  with the phone locked during the ride. Music continued after discard.
  The foreground phone automatically started collection 1.37 s after
  workout end. iOS presented a Wi-Fi join prompt. All 49 firmware chunks
  and 11 phone files verified, including the matching ride capture.
  The previous failure during handback did not recur in this run.

## December 27 App Store checks on the standard 1.75-inch board

The tested image was `be84f0e92d0e006c8937bd4271ecf5fba28964ec`,
SHA-256 `ae085f1f9971f43d0aa7608858840876e3c0f3e12bc6d3ebbcb0ddebe925c20d`.
USB readback and owner-authenticated boot passed. Both companions ran
Bicino 1.21 (47) from the App Store.

- The operator cleared a stale Music bond on the phone after deregistration
  from Dev, then paired the board in regular Bicino. The operator reported
  working Watch timer and Music through the phone lock check and recovery
  after two Watch Bluetooth interruptions. The samples did not establish
  a locked interval or either disconnect duration. Keep the timed cases open.
- Automatic foreground collection after discard verified 45 firmware chunks
  and four phone files. The 53 current-boot records through that cutoff
  were consecutive with zero reported drops or storage errors.
- A production map installed over Wi-Fi and rendered without fallback.
  Streets, labels, pan and pinch worked on the standalone Map.
  Map + Navigation follows the rider and disables these gestures.
- The separate installation capture verified 45 firmware chunks and six
  phone files, with one missing firmware event at network readiness.
  The recorder reported `queue_busy` and zero storage errors. Retest the
  admission change under transfer load on a newly identified build.

## Qualification

**Blocked for publication on both boards.** Earlier development tests and
merge decisions are retained on the linked PRs. Record serial, exact commit,
profile, artifact SHA-256, flash plan, boot receipt, app builds, measurements
and any failures separately for each board.

| Production evidence | 1.75 inch | 2.06 inch |
| --- | --- | --- |
| Factory and OTA hashes, size reserve and wrapper linkage | Pending | Pending |
| Identity, flash readback and owner-authenticated boot/acceptance | Pending | Pending |
| Music pairing, migration, reboot, bond retirement, erase and recovery (#1140, #1167) | Pending | Pending |
| Two-link handoff cases 1–8, phone lock, Watch loss, reconnect and handback (#1130, #1143, #1167) | Pending | Pending |
| Sleep, wake, current, memory under map transfer and bonded single-link OTA (#1128, #1134, #1167) | Pending | Pending |
| Workout recovery, stale display, route progress and single save (#1131, #1135, #1143) | Pending | Pending |
| Language, round/rectangular layout, gauges and Clock (#1078, #1123, #1137) | Pending | Pending |
| Dense map pan, zoom, labels, frame timing and memory (#1107, #1165) | Pending | Pending |
| Production-signed map over Wi-Fi and BLE, interrupted upload and retry (#1132, #1169, #1172, #1177) | Pending | Pending |
| Real SD restart, power loss, list during ride, switching, removal and rollback (#1141, #1168, #1170, #1174, #1181) | Pending | Pending |

Follow the [production budget and handoff protocol](../plans/two-link-ble-plan.md#stage-6-production-per-board)
and [factory release procedure](../firmware-factory-release.md).
The maintainer waived the 2.06-inch physical session for this round. Leave
that target unqualified. The release workflow packages both boards, so the
waiver is not a hardware pass or permission to publish an untested image.
Use a test card for interruption and corruption tests. Keep the rider's
saved data and recovery files intact.

## Publication and recovery

Hold the tag and public OTA channel until both hardware records pass.
Check the merged source, exact production builds and signing receipts.
Verify the published artifacts and channel against the accepted bytes.
If a check fails, keep build 111 available, preserve the flash and card
records, and diagnose before another attempt. After rollout, stop further
delivery and use a compatible recovery build with a new revision. A
single-link rollback may require forgetting the Music bond and pairing
again. Retain the matching companion apps, previous artifacts and symbols.
