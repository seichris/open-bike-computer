# v0.3.7 build 111 candidate

## Contents

v0.3.7 contains the firmware merged after v0.3.6 build 110 (`6d0b4efe`, #973)
up to `3cf36e3a` (#1074), plus this record and the version change. Build 111 targets `WAVESHARE_AMOLED_175_PRODUCTION`
and `WAVESHARE_AMOLED_206_PRODUCTION`. The protected GitHub workflow builds and
signs both images from the exact release commit.

What riders see:

- **Navigation screen:** a long turn instruction stays above the distance and
  fits the round screen, short street names are not split, and every
  instruction is centred above the distance (#1068, #1069).
- **Map + Navigation:**
  - The street of the next turn is shown above the arrow, with a Show Street
    Name setting that is on by default (#1070, #1071).
  - Turn Panel Size 1 to 6 shrinks the black panel, the arrow and the text
    together. Size 6 is the panel of v0.3.6 plus the street line. Size 5 is
    the default, also for a layout saved by build 110, so the panel stays
    below the moving rider arrow (#1072, #1074).
  - The street name sits halfway between the top of the panel and the arrow.
  - The map and arrow now show right after switching to this screen while
    stopped (#1072).
- **Plain 1.75-inch Navigation:** a fixed rider arrow with the map moving under
  it, an optional Battery Saving setting (off by default), and a 15 px route
  line in new map profiles (#1031).
- **Maps:**
  - The Detailed Map stays steady during pan and pinch (#1026), and long drags
    no longer show a black edge (#987).
  - Map blocks are validated once (#989), and friend markers and labels layer
    correctly (#1033).
  - Without a usable microSD card, Saved Maps says so instead of waiting, and
    removing a map works after a failed write check (#1025).
  - Signed maps carrying fine hillshade are accepted. Production does not draw
    the hillshade (#967).
- **Bluetooth and transfers:**
  - A Bicino without an owner advertises as "Bicino 1A2B" (#1058).
  - The transfer Wi-Fi is called "Bicino-Transfer" (#1059).
  - Deregistering confirms reliably, including after a lost link (#1060).
- **Auto-pause:** a wheel that reports rolling stops a pause, fresh movement
  cancels a pending pause, and turning Auto-Pause off cancels pending requests
  (detector profile 6, #985).

Built only into development images, not into build 111: 3D Terrain and
fine-hillshade drawing (#967, #978, #979, #982, #983), the Speed and Power &
Cadence screens (#1003), the Clock screen (#1053), SD panel recording and the
design-replay profiles (#1031), and PWR-key wake from deep sleep (#1034).

## App and protocol

- Show Street Name needs app client version 39, and Turn Panel Size needs 40
  (`docs/ble-protocol.md`). No App Store build has either yet: the store has
  app 1.17, and the newest uploaded build (43, December 8) predates #1070.
- An app older than client version 39 cannot read the Map + Navigation screen
  settings this firmware returns. This was accepted in #1071 under the
  newest-app policy. The app with client version 40 should therefore reach the
  App Store before this firmware is published (release step 5).
- A layout saved by this firmware cannot be read by older firmware. A Bicino
  moved back to build 110 builds a fresh screen list.
- Production map stream rollout still pins firmware build 107 (`/healthz`).
  v0.3.6 did not move it. The planned check that a production map installs
  on the signed build 111 was skipped; see "Publication".

## Hardware evidence

| PR | Change | 1.75-inch | 2.06-inch |
| --- | --- | --- | --- |
| #985 | Auto-pause while rolling | Ride check not run; hold lifted December 10 | Ride check not run; hold lifted December 10 |
| #987 | Map edge during long drags | Scripted check on a USB qualification build; production risk accepted December 10 | Not run; risk accepted |
| #989, #1025, #1026, #1033 | Maps | No board observation recorded; risk accepted December 10 | Not run; risk accepted |
| #1031 | Navigation motion, Battery Saving | Physical replay and reconnect not run; risk accepted December 10 | Plain 1.75 only |
| #1058 | Unowned name | Passed December 9 | Not run |
| #1059 | Transfer Wi-Fi name | Update over the new name passed; after publication, a local production build of tag `v0.3.6` (build 110) updated to the signed build 111 over the old name and a map transfer reached the board over the new name (see "Publication") | Not run; risk accepted December 10 |
| #1060 | Deregistration receipt | Not run; risk accepted December 10 | Not run; risk accepted December 10 |
| #1068, #1069 | Navigation instruction layout | Passed December 10, production image | Not run |
| #1070, #1071 | Street name, Show Street Name | Covered by the #1072 checks below; boxes not ticked | Not run |
| #1072 | Turn Panel Size, screen-switch fix | Passed December 10, production image | Risk accepted |
| #1074 | Size 5 by default | Passed December 10, developer image; size 5 itself passed on the production image in #1072 | Risk accepted |

On December 10 the bench 1.75-inch board (developer image from `55b65283`) was
captured at every Turn Panel Size, with Show Street Name on and off, over a
signed map of Singapore. With a moving position, the rider arrow spans rows 217
to 298 of the 466-row screen. At size 6 with the street name on, the default,
the panel starts at row 279 and covers the bottom 20 rows of the arrow. Every
other combination leaves it clear (size 6 with the street name off starts at
row 311, size 5 with it on at row 312). #1070 measured the clearance against
the still position dot, which ends at row 272. At 7 m/s, when the arrow turns a
little against the map, it reaches row 306.

#1074 made size 5 the default. On the bench board with the developer image
from #1074, a Map + Navigation profile sent without the street-name and size
bytes, as build 110 stores it, was read back as size 5 with the street name on.
With the rider moving, the panel started at row 312 and the whole arrow showed.
The board was then set back to size 6.

## Open before tagging

All six items were settled on December 10, as recorded below.

1. **Rider arrow at the default size: resolved.** The maintainer chose
   "Default to size 5" on December 10; #1074 made it so.
2. **#985: hold lifted.** The condition was "Public firmware stays at v0.3.6
   build 110 until the maintainer tests these fixes on My bike 2". On December
   10 the maintainer chose "Lift #985's hold" instead of riding first. Profile 6
   ships without a ride check on either board. A wrong pause or resume shows up
   as recorded workout time; recovery is a newer signed build (a revert of #985
   through a PR) or USB recovery. Recorded on #985.
3. **#1059: risk accepted.** The update across the rename (a board on build
   110 takes this firmware from the phone over `BikeComputer-Transfer`, then
   installs a map over `Bicino-Transfer`) cannot run before publication: a
   device accepts only a release-signed image, and every publication moves the
   riders' update channel. On December 10 the maintainer chose "Accept #1059
   risk", so it runs on the bench 1.75-inch right after publication (release
   steps 4 and 6). If it fails, riders on build 110 could be left unable to take maps
   or firmware from the phone; stop distribution with the recovery workflow at
   once. Recorded on #1059's hardware gate.
4. **#1060: risk accepted.** Deregistration was not run on a board. On
   December 10 the maintainer chose "Accept #1060 risk" over running it on the
   production 1.75-inch. The 2.06-inch line follows the "skip the 206 and eink
   tests" decision (item 6). Both are recorded on #1060's hardware gate.
   Recovery for a board that misbehaves is unchanged: hold BOOT for eight
   seconds, or flash the previous image.
5. **Production paths with no board observation: risk accepted.** On December
   10 the maintainer chose "Accept all six" for #987, #989, #1025, #1026, #1031
   and #1033. They ship without a production board observation. None of these
   pull requests has a hardware gate of its own; this record is where the
   acceptance lives.
6. **2.06-inch:** no 2.06-inch board is on the bench. On December 10 the
   maintainer said "skip the 206 and eink tests". That is recorded on #1072,
   and this candidate applies it to every 2.06-inch line above.

## Release steps

1. Clear the items above and record each decision here.
2. Archive the app from `main` (`3cf36e3a`), upload it and submit it for
   review. Done December 10: Bicino 1.18 (44), see "App release" below.
3. Before merging, check that `main` is still `3cf36e3a`, or that nothing it
   gained since changes `esp32/`. A firmware change not listed here must not
   enter the tag. Then merge this pull request and push the annotated tag
   `v0.3.7` on the merge commit. The candidate workflow builds and verifies
   both targets; publication waits for the environment approval.
4. Before approving, put the bench 1.75-inch on v0.3.6 build 110 with the old
   transfer network name. The board runs production firmware from `main`
   (`3cf36e3a`, already renamed) since December 10. Once publication moves the
   update channel to build 111, the app can no longer install build 110, so
   do it first: through the app while the channel still serves v0.3.6, or by
   USB with `WAVESHARE_AMOLED_175_PRODUCTION` built from tag `v0.3.6`.
5. Approve the `firmware-release` environment only once Bicino 1.18 is
   approved on the App Store. App 1.17 cannot read the screen layout build
   111 returns, so its Device Screens settings would fail to load until
   riders have 1.18. The publisher signs both images and updates the OTA
   manifests.
6. Right after publication, update the bench 1.75-inch from build 110 to
   build 111 through the app. This is #1059's crossing check; if the update or
   the following map install over `Bicino-Transfer` fails, stop distribution
   through the recovery workflow. Then install a production map on it and
   record the boot identity here.

## App release

Bicino 1.18 (build 44) was archived on December 10 from `main` `3cf36e3a`
(Release, `MARKETING_VERSION=1.18`, `CURRENT_PROJECT_VERSION=44`) and exported
for App Store Connect. All four bundles report 1.18 (44), the app's map stream
build identity names `3cf36e3a`, and the signature verifies. IPA SHA-256
`71e29f756b9f0bebae73b1344cc13c9fccdfd169f2521edaf84cd70c01d403b3`. Version
1.18 copies 1.17's store text in all seven languages, with new What's New
text. App Store validation: 0 errors, 0 warnings. Submitted for review at
14:00 UTC; it is released when approved.

## Publication

Published on December 10, 2026, after Bicino 1.18 (44) went on sale on the App
Store at 15:17 UTC (release step 5).

- Tag `v0.3.7` (annotated) on the merge commit `b8ed75ee` of #1073. `main` was
  still `3cf36e3a` when #1073 merged, so the tag adds only this record and the
  version change to #1074. Candidate run 48569496658 passed.
- Firmware Release run 48574145161: the `firmware-release` environment was
  approved at 16:56 UTC and the release was published at 16:57 UTC. The GitHub
  release is immutable, with 24 assets, and the publication job's asset
  checks passed.
  - `WAVESHARE_AMOLED_175.bin`: 2,684,784 bytes, SHA-256 `548d7d2a…`.
  - `WAVESHARE_AMOLED_206.bin`: 2,662,368 bytes, SHA-256 `02e75b53…`.
- All four Pages channel manifests serve 0.3.7 build 111 at `b8ed75ee`. Each
  is byte-identical to the release's signed manifest: both boards, on both the
  legacy and the `dual4m` channels.
- `/api/firmware/identities` on bicino.com lists the v0.3.7 OTA manifest and
  image identity of both boards, each identical to its release asset.
- Production `/healthz` still requires firmware build 107 (`5f76f445`) for the
  map stream rollout, with promotion `msr-20261202-worker-86cbbdea`. This
  release did not change it.

### #1059 crossing check (release steps 4 and 6)

Bench 1.75-inch board, with the phone app Bicino Dev built from `main`
`3cf36e3a`, the same source as Bicino 1.18.

1. Before approval, the board (My Bicino, USB serial `28:84:85:3A:D7:54`)
   was put on build 110 over USB. The image is a local build, not the signed
   release asset: `WAVESHARE_AMOLED_175_PRODUCTION` built from tag `v0.3.6`
   (`6d0b4efe`) with `tools/build_firmware.py`, provenance
   `uploadEligible=1`, `firmware.bin` SHA-256 `8489ee3e15b347cee152bad44bf5b6bb290018aa498ee4534f9427975e78c7b9`,
   written with `--upload-only --device-serial 28:84:85:3A:D7:54`. Every
   write hash verified. The pairing was kept, and the app read build 110 at
   `6d0b4efe`. A rider's build 110 is the signed release image of the same
   source; this check does not prove byte equality with it.
2. After publication, the app offered "0.3.7 (111)". Install Update downloaded
   the release image, and the phone was asked to join `BikeComputer-Transfer`,
   the name build 110 opens. Join was tapped. iOS reported "Unable to join the
   network" while the board was still rebooting into firmware maintenance.
   The app retried by itself: two probes found no network, the third found it
   ready, and the pinned endpoint verified. The board then went through
   `ota_begin` and `image_verified`, rebooted, and reported build 111 at
   `b8ed75ee` about two minutes after the tap. The app showed no update
   afterwards, and the Bicino Screens settings loaded from build 111.
3. Map transfer over the new name: the phone was asked to join
   `Bicino-Transfer`, joined it, verified the board's pinned TLS endpoint, and
   started the map transfer. The board refused the map with "does not trust
   this map's signing key". This is expected for this map: it came from the
   development map server (`map-dev-2026-08` key), and production firmware
   trusts only production-signed maps. Bicino Dev cannot download production
   maps; the production server answers 401
   `app_attest_wrong_environment`.

Result: the update from build 110 (the local build of tag `v0.3.6`) across
the rename passed. The rename's own
risk (riders on build 110 left unable to reach the board) did not occur: the
phone reached build 110 over the old name and build 111 over the new one.

**Production map on build 111: skipped, risk accepted.** No production-signed
map was installed on the signed build 111. That needs the App Store app paired
with the board. On December 10 the maintainer chose "Accept, skip it". Two
things stay unobserved: a full map install over `Bicino-Transfer`, and whether
the production map platform's build 107 requirement affects boards on build
111. If riders report maps that do not install on build 111, check
`/healthz` and the map stream rollout first.
