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

The experimental 1.75-inch PWR wake fix in #1164 is included in source.
Production keeps BOOT-only wake. The short battery wake checks passed on a
test image. The paired battery comparison and longer hardware checks remain
open under [the test protocol](../pwr-wake-battery-test.md). Their completion
was explicitly deferred for the merge. No battery savings are claimed.

The companion work in #1176 and #1180 does not change board firmware.
Bicino 1.21 (47) is the intended companion for this candidate. Confirm the
shipping phone and Watch pair against build 111 and build 112. Verify
availability of the compatible app before publishing the firmware.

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
The 1.75-inch combined map checks on December 24–25 used a different build.
The 2.06-inch target requires its own live run, including #1165 and #1174.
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
