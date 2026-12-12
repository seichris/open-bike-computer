# Two-link probe findings (Stage 0)

Findings of Stage 0 of the [two-link plan](two-link-ble-plan.md), run on
2026-12-11 and 2026-12-12 on the 1.75-inch board. All clock times are local
(UTC+4) on 2026-12-12 unless a date is given. "I" is the agent session that
ran the probe; "the maintainer" is the person who handled the devices.

## Gate result

**The gate does not pass. Stage 1 does not start.**

No stop criterion failed. Five of the six were not measured as written: H1
to H4 need an Apple Watch that is paired with the test iPhone, and the Watch
on the desk is paired with another iPhone; H5 asks for the Watch as the
second link and for a hotspot transfer. The maintainer decided on 2026-12-12
to run the Watch scenarios later with that other iPhone. The plan says the
gate does not pass without H1 to H6, so it stays closed until those runs
exist.

What the runs without the Watch show:

- iOS reconnects to the Bicino, encrypts the link and brings Music up with no
  app session, in 20 of 20 cold boots (S1 passes) and after every reconnect
  case that was run (S3; one of its cases was not reached).
- An iPhone that had forgotten the Bicino showed a pairing alert when the
  Bicino asked for encryption. S4 fails as written. The plan names what
  follows: the Bicino never asks on its own, and pairing starts only from the
  rider's tap. S4 is not a stop criterion.
- With the Bicino's bond erased, the app gets an error it recognises (S5
  passes).
- A second central can take the second handle and be dropped without any
  effect on the iPhone link, and memory with two links matched the one-link
  baseline in the scenarios that could be compared. The second central was a
  Mac test tool standing in for the Watch, so this is supporting evidence and
  not H2 or H5.
- This is probe evidence only. It does not count toward the production
  handoff gate, and PR 1079 stays a draft.

## Criteria

| ID | Result | Basis |
| --- | --- | --- |
| H1 | Not measured | M5 and M6 need the Watch. Owner: maintainer, with the iPhone the Watch is paired with |
| H2 | Not measured | M5 to M8 need the Watch. Stand-in evidence only: an unknown second link connected 10 times beside the iPhone link and was dropped by the Bicino 8 times; 0 iPhone-link drops ("Second link stand-in") |
| H3 | Not measured | M7 and B2 need the Watch. Same owner |
| H4 | Not measured | M8 and M9 need the Watch. Same owner |
| H5 | Not measured as written | M11 asks for the Watch as the second link and for a hotspot transfer. Measured with the Mac stand-in at boot, idle, map render and LAN transfer: no send failed for lack of buffers, the guard never rejected, at least 5 of 12 blocks stayed free, and every comparable minimum was at or above 95% of B1. The hotspot transfer was not measured, and the two boot windows were taken with different maps active (see M11) |
| H6 | Pass for the runs done, with two gaps | No watchdog reset, assertion or unrequested restart in any captured run: every boot in the logs is one of the restarts I pulsed over USB, the flashes, or a power cycle done by hand, and no boot recorded a failure (`BOOT_FAILURE ... recorded=0 count=0`). Gaps: the USB log was silent from 14:14:19 to 14:21:25 and from the flash at 15:47 to 15:51:20, so those two windows have no evidence ("USB log gaps") |
| S1 | Pass | M1: iOS connected in 10 of 10 cold boots with the iPhone unlocked and 10 of 10 locked, at most 1.2 s after advertising started |
| S2 | Partly measured, not judged | Encryption came up with no app session in 20 of 20 boots. iOS started it itself in at least 12 of them; in the 8 where the Bicino's request came first the timing was the same, so the request's part is not shown (M1). 11 of 11 commands worked. Track changes arrived, 5 of 5 stamped ones within 2.3 s. Open: Apple Music (the phone has no Apple Music content; the player was a third-party app) |
| S3 | Pass in the cases run; one case not reached | M4: the link and Music came back with no app session after a Bicino restart (20 of 20, at most 1.2 s after advertising started), iPhone Bluetooth off for 30 s (34.0 s after the link ended), 2 minutes out of range (2 min 20 s after the loss) and an iPhone restart (27.3 s, before the first unlock). The case "after iOS has stopped retrying" was not reached: with the Bicino off for 11 and for 15.5 minutes, iOS connected within 0.1 s of the first advertisement. In the first of those two runs an app process that iOS had started signed in, so only the second is a run without the app. Two cases had a second link that kept the Bicino awake. Whether this is enough for S3 is the maintainer's call |
| S4 | Fail | M13: the iPhone had forgotten the Bicino and the Bicino still held its bond. The Bicino's request for encryption brought up "Bluetooth Pairing Request" on the iPhone, with nobody asking for it. The plan's consequence applies: the Bicino never asks on its own; pairing starts only from the rider's tap |
| S5 | Pass | M13: with the Bicino's bond erased, each of the app's 12 connection attempts failed with "Peer removed pairing information" (CoreBluetooth error 14), and the app logged its lost-pairing state |
| S6 | Not measured | No power meter. M12 and B3 are open. Owner: maintainer |

No criterion number was changed.

## Values the plan asks for

None of the four can be fixed from these runs, because each is derived from
Watch measurements.

| Value | Status | What exists |
| --- | --- | --- |
| Advertising interval with one link up | Not chosen | It is the slowest candidate that meets H3 and H4. Only the fast range (100 to 200 ms) was exercised; the iPhone and the Mac both connected at that setting |
| Fast window after an unexpected loss | Not chosen | Needs M8 |
| Second-slot deadline | Not chosen | It is twice the slowest connect-to-first-write time of a legitimate client in M5, M7, M8 and M10. M10 alone gives 1076 ms for the app in front and 1029 ms relaunched in the background; the one run where the Mac connected during the phone's sign-in gave 1556 ms. Twice the slowest iPhone figure is 3.1 s. The Watch figures are missing, so this is an input and not the value |
| Reservation length | Not chosen | Proposed as 120 s in the plan and fixed from M8, which was not run |

## What was run

### Builds

| Role | Commit | Environment | Notes |
| --- | --- | --- | --- |
| One-link baseline | `c5695a10` | `WAVESHARE_AMOLED_175` | `claude/music-production` (`84395158`) plus the probe's log lines and serial commands. `PROBE boot ... build=one_link capacity=1` |
| Two-link probe | `d4ab2a3a` | `WAVESHARE_AMOLED_175_TWO_LINK_PROBE` | The same sources with `BLE_TWO_LINK_PROBE=1`. `PROBE boot ... build=two_link capacity=2`. 12 buffer blocks, 24 subscriptions, 3 bonds, as in production. Used for M1 to M3, M10, M11 |
| Two-link probe, bond edges | `28b4562e` | `WAVESHARE_AMOLED_175_TWO_LINK_PROBE` | `d4ab2a3a` plus one serial command that erases the Bicino's bonds. Flashed at 15:47, used for M4 and M13 |
| Restored | `84395158` | `WAVESHARE_AMOLED_175` | The head of `claude/music-production`, no probe code. Flashed at 17:15 ("Board restored") |

All four were built and flashed with `tools/build_firmware.py` and
`--device-serial`. The branch `probe/two-link-stage0` is local, was never
pushed and is not merged.

### Devices

- Bicino: the 1.75-inch board "My Bicino", firmware 0.3.7 build 111.
- iPhone 13 Pro, iOS 26.7.3, bonded to that Bicino, running a Debug build of
  Bicino Dev 1.11 (33) made from `84395158`. The phone's music player was a
  third-party app, not Apple Music.
- Apple Watch Series 8, watchOS 26.6.1: present but paired with another
  iPhone, so it never enrolled with the test phone. No Watch run was made.
- Second link: a small CoreBluetooth central on the capture Mac
  (`ProbeMacCentral`). It scans for the Bicino's service, connects, discovers,
  optionally subscribes, and never writes to the sign-in characteristic. To
  the probe it is an *unknown* link.

### Method

- The Bicino's serial port was read by a passive capture that stamps each
  line with the Mac's clock and issues no modem-line request while reading.
  Notes and commands were appended to one file and appear in the log as
  `# host:` lines.
- Board times (`sinceAdvMs`, `sinceConnectMs`, `dtMs`, `t=`) come from the
  Bicino's own clock. Host times are the capture's stamps.
- Deliberate warm restarts were one RTS pulse through the capture, logged as
  `deliberate restart`. Cold boots were PMU power cycles done by hand (hold
  PWR until dark, press PWR), which the log shows as `reset=power_on`.
- Memory windows open with `P z` (reset the sampled minimums) and close with
  `P s`. The figures quoted are the `...MinS` fields of the closing
  `PROBE mem why=status` line.
- No run was discarded. Runs that went wrong are listed where they happened.

### Departures from the plan

- No Watch (see above), no power meter.
- The second link in M11 was the Mac tool, not the Watch.
- The hotspot map transfer could not be started from the app on the one-link
  build ("Open items") and was not tried again on the probe, so the hotspot
  rows of B1 and M11 are missing.
- The LAN transfer in B1 and M11 was a device-log download by the phone's
  session, not a map transfer.
- The active map was changed between the baseline's boots and the probe's
  boots, so that the map-render load had blocks to draw. This moved the
  boot-time heap figures; a check at the end separates the map from the build
  ("Boot memory and the active map").
- M10's restarts were USB resets (`reset=usb`), not cold boots.
- In two M4 cases and in M13 a second link kept the Bicino awake (see M4).
- M4's case "after iOS has stopped retrying" was run as the Bicino switched
  off for more than 10 minutes. The plan does not say how to reach that state,
  and the runs did not reach it (see M4).
- M4 and M13 ran on `28b4562e`, one serial command away from the build the
  other measurements used.

## Baselines

### B1: memory with one link (`c5695a10`)

| Scenario | Window | heapMinS | heapLargestMinS | dmaMinS | dmaLargestMinS | msysMinS | Held by reserve | alloc / nomem | Queue drops |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Boot (cold, 13:23:54) to 4.7 s after sign-in | 13:23:56 to 13:24:03 | 4318736 | 4063220 | 50723 | 49140 | 10 | 0 | 0 / 0 | 3 |
| Idle, app signed in, 2 h 57 min (2026-12-11) | 18:54:44 to 21:52:01 | 4563076 | 4063220 | 64307 | 47092 | 5 | 294789 | 0 / 0 | 36 |
| Idle, 100 s, after a map render | 13:57:41 to 13:59:21 | 1844196 | 1605620 | 66543 | 47092 | 5 | 13029 | 0 / 0 | 1 |
| Map render, navigation, 180 s | 13:52:42 to 13:55:45 | 1633680 | 1572852 | 67695 | 49140 | 11 | 0 | 0 / 0 | 15 |
| LAN transfer (device-log download, 95 s) | 13:59:22 to 14:01:03 | 1791380 | 1605620 | 50879 | 38900 | 5 | 0 | 0 / 0 | 1 |
| Hotspot transfer | Not measured | | | | | | | | |

- At the boot line itself, before any link: `heapFree=7094328
  heapLargest=6946804 dmaFree=80487 dmaLargest=49140 msysFree=12`.
- "Held by reserve" is `notifyFail[lowBuffers]`: a send that the firmware's
  own free-block check held back and retried. "alloc / nomem" are the sends
  that failed to get a buffer. "Queue drops" is the deferred-notification
  queue's overflow counter. The guard counters (`headroomRejections`,
  `operationFailures`) were 0 in every line of both builds.
- The total heap depends on what the map renderer has cached: about 4.59 MB
  is free before any block is drawn and about 1.84 MB after the render run.
  Rows are comparable only with the same map state.
- A first render run (13:27:19 to 13:30:19) drew no map, because the active
  map had no block files for the route's area (`mapFound=0 mapBlocks=0` in all
  40 status lines). It is kept in the log and not used as the render baseline.
  The render rows above use a map that covers the route (`mapFound=1
  mapBlocks=2` in all 36 status lines; LVGL average 262 ms, maximum 315 ms).

### B2 and B3

Not measured: B2 needs the Watch, B3 a power meter.

## Measurements

### M1: cold boot beside the bonded iPhone, app force-quit

The maintainer force-quit Bicino Dev by swiping it away (14:43). Each run is
one PMU power cycle by hand; `reset=power_on` in all 20.

iPhone unlocked (`passcodeRequired=false` at each run):

| Run | Power cycle prompted | Connect (host) | Advertising to connect ms | Connect to encrypted ms | Bicino's encryption request before that |
| --- | --- | --- | --- | --- | --- |
| 1 | 14:44:05.340 | 14:45:33.328 | 70 | 488 | none |
| 2 | 14:45:55.209 | 14:46:10.450 | 194 | 535 | none |
| 3 | 14:46:31.182 | 14:46:44.789 | 3 | 516 | none |
| 4 | 14:47:45.739 | 14:47:59.412 | 610 | 503 | at 172 ms, accepted |
| 5 | 14:48:20.204 | 14:48:57.970 | 524 | 503 | at 264 ms, accepted |
| 6 | 14:49:18.934 | 14:49:35.747 | 4 | 526 | none |
| 7 | 14:50:36.432 | 14:50:52.763 | 71 | 519 | none |
| 8 | 14:51:53.305 | 14:52:06.648 | 842 | 525 | at 2 ms, accepted |
| 9 | 14:52:27.353 | 14:53:24.558 | 126 | 493 | none |
| 10 | 14:53:45.205 | 14:54:00.199 | 526 | 492 | at 260 ms, accepted |

iPhone locked (`passcodeRequired=true` at each run):

| Run | Power cycle prompted | Connect (host) | Advertising to connect ms | Connect to encrypted ms | Bicino's encryption request before that |
| --- | --- | --- | --- | --- | --- |
| 1 | 14:55:51.989 | 14:56:04.708 | 3 | 500 | none |
| 2 | 14:56:26.262 | 14:56:48.780 | 192 | 503 | none |
| 3 | 14:57:09.639 | 14:57:23.560 | 70 | 523 | none |
| 4 | 14:57:44.274 | 14:57:58.423 | 395 | 490 | at 380 ms, already under way (`rc=2`) |
| 5 | 14:58:19.265 | 14:58:41.631 | 193 | 213 | none |
| 6 | 14:59:02.352 | 14:59:15.719 | 1179 | 533 | at 2 ms, accepted |
| 7 | 14:59:36.633 | 14:59:50.328 | 528 | 546 | at 233 ms, accepted |
| 8 | 15:00:11.170 | 15:00:26.036 | 571 | 505 | at 186 ms, accepted |
| 9 | 15:00:46.998 | 15:01:24.332 | 315 | 499 | at 431 ms, already under way (`rc=2`) |
| 10 | 15:01:45.300 | 15:02:13.560 | 706 | 532 | at 23 ms, accepted |

- The time between the prompt and the connect is the hand's time on the
  button plus the boot. "Advertising to connect" is `sinceAdvMs` of the
  `PROBE connect` line.
- In every run the link came up encrypted and bonded (`PROBE enc ...
  status=0 encrypted=1 bonded=1`) and the media service reached state 4
  (ready) about 1.2 s after connect. No run has a `signin_write`: no app
  session was opened.
- **Who started the encryption.** The probe sends its request from the main
  loop, which starts about 6.2 s after power-on. In 10 runs the iPhone had
  connected earlier and the link was encrypted before the Bicino asked: iOS
  started it. In 2 runs the request was answered "already under way". In 8
  runs the request was accepted first and encryption followed 232 to 531 ms
  later. Counted from the connect, encryption arrived after 492 to 546 ms in
  those 8 runs and after 213 to 535 ms in the 10 runs with no request. So
  these runs show that encryption comes up with no app, and they do not show
  that the Bicino's request is what brings it.
- The `enc` lines of unlocked run 5 and locked run 10 are cut short in the
  capture (serial text lost during the boot burst). Their times above are
  from the line's own `t=` stamp against the connect line.
- The prompt script wrongly noted "NO connect within 60 s" for unlocked runs
  3, 6 and 7. It had skipped a connect line that arrived in the same read as
  the boot line. The connect lines are in the log; a correction note follows
  the runs.
- **A Bicino Dev process was present on the phone during these runs.** The
  process list showed none at 14:43:44, right after the force-quit, and one
  (pid 8329) at 14:54 and at every locked run. It was not started from the
  Mac. It wrote nothing to the Bicino in any of the 20 runs. What relaunched
  it is not known. So "app force-quit" holds as "swiped away by the user, no
  app session", not as "no app process".

### M2: Music on that link, no app session

Commands from the Bicino (15:03:34 to 15:04:24, iPhone locked, the
third-party player), sent with the probe's `P c` command 5 s apart:

| # | Sent (host) | Command | Send result | Write status | Write answered ms | First update after ms |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | 15:03:34.377 | play/pause | 0 | 0 | 53 | 713 |
| 2 | 15:03:39.377 | next | 0 | 0 | 33 | 123 |
| 3 | 15:03:44.377 | play/pause | 0 | 0 | 44 | 374 |
| 4 | 15:03:49.262 | play/pause | 0 | 0 | 49 | 139 |
| 5 | 15:03:54.268 | next | 0 | 0 | 53 | 113 |
| 6 | 15:03:59.273 | play/pause | 0 | 0 | 58 | 358 |
| 7 | 15:04:04.281 | play/pause | 0 | 0 | 59 | 149 |
| 8 | 15:04:09.284 | next | 0 | 0 | 36 | 97 |
| 9 | 15:04:14.285 | next | 0 | 0 | 46 | 106 |
| 10 | 15:04:19.289 | next | 0 | 0 | 52 | 112 |
| 11 | 15:04:24.289 | play/pause | 0 | 0 | 32 | 362 |

All 11 were accepted (6 play/pause, 5 next). After each "next" the new
title arrived at most 0.75 s after the command.

Track changes made on the phone, in that player, with a UI driver tapping "Next"
on the Now Playing screen. The tap happens between "command started" and
"returned":

| # | Tap command started | Returned | New title on the Bicino (host) | After start ms | After return ms |
| --- | --- | --- | --- | --- | --- |
| 1 | 15:14:52.961 | 15:14:54.652 | 15:14:55.227 | 2266 | 575 |
| 2 | 15:15:08.284 | 15:15:09.459 | 15:15:09.927 | 1643 | 468 |
| 3 | 15:15:15.493 | 15:15:16.706 | 15:15:17.186 | 1693 | 480 |
| 4 | 15:15:22.738 | 15:15:24.076 | 15:15:24.506 | 1768 | 430 |
| 5 | 15:15:30.107 | 15:15:31.409 | 15:15:31.856 | 1749 | 447 |

- Before that the maintainer changed tracks in the player by hand, twice. 4 new
  titles arrived between 15:10:44 and 15:10:49 and 5 between 15:12:06 and
  15:12:20. Those taps have no time stamp, so they show arrival and not
  delay.
- Five tap commands from 15:13:55 to 15:14:20 did not tap (the driver was
  busy) and changed nothing; they are noted in the log.
- Time to encryption and to the first update with no app: see M1. The first
  update followed the connect by 1.1 to 1.3 s when a track was loaded.
- **Not measured:** Apple Music. The phone has no Apple Music content. The
  "one other player" of the plan is therefore the only player measured.
- **A mistake of mine at 15:06:04:** the UI driver was still bound to Bicino
  Dev and brought it to the front. The app signed in on the existing link at
  15:06:07.97. The maintainer force-quit it again at about 15:06:50, and the
  process list showed no Bicino Dev process at 15:07:03 and at 15:15:35. The
  Bicino kept that session marked as signed in, with no subscriptions
  ("Observations"). The driver-tapped changes above were made in that state.

### M3: the link left alone for 30 minutes

15:16:18 to 15:46:22. App force-quit, the player paused, no second link, the
iPhone unlocked at the start and left to lock by itself (locked at the end).

- The link stayed for the whole time: the same link at the start (`upMs=844745`)
  and at the end (`upMs=2649251`), no `PROBE disconnect`.
- iOS chose interval 24 (30 ms), latency 0, timeout 72 (720 ms) at connect and
  never changed them: there is no `PROBE params` line in the window, and the
  status lines at both ends read `itvl=24 lat=0 tmo=72`. The same three values
  appear on every one of the 112 connects in the four logs up to M13, whoever
  connected (the iPhone, the Mac tool, and a second iPhone that is described
  under "An outside central"). The only parameter changes anywhere are the
  two around each LAN transfer (to interval 40, timeout 600, then timeout
  400).
- The media service stayed ready (`amsState=4`). No update arrived, which fits
  a paused player.
- A Bicino Dev process appeared on the phone during the window (none at
  15:15:35, pid 8362 at 15:27:16), not started from the Mac. It wrote nothing
  to the Bicino.

### M4: reconnect recovery, app still force-quit

One run per case, two for the last. From 15:47 the board ran `28b4562e`
(see "Builds"). Except in the first "Bicino off" run there was no sign-in
write: no app session took part.

| Case | Link ended | Link back | Encrypted | Music ready | What brought it back |
| --- | --- | --- | --- | --- | --- |
| Bicino restart | 20 cold boots (M1) | 3 to 1179 ms after advertising started | 213 to 546 ms after connect | about 1.2 s after connect | iOS, by itself |
| iPhone Bluetooth off for 30 s (Settings switch, counted by hand) | 15:53:50.92, `reason=531` | 15:54:24.94, 34.0 s after it ended | +511 ms | +1.14 s | iOS, by itself, when Bluetooth came back |
| iPhone out of range for 2 minutes | 16:01:54.34, `reason=520` (timeout) | 16:04:14.21, 2 min 20 s after it was lost | +552 ms | +1.24 s | iOS, by itself, as the phone came back |
| iPhone restart, before the first unlock | 16:07:09.60, `reason=531` | 16:07:36.93, 27.3 s after it ended | +570 ms | +1.2 s | iOS, by itself, while still locked |
| iPhone restart, after the first unlock (16:10:22) | The link from 16:07:36 was still up | No change at the unlock | | | Nothing was needed |
| Bicino off for 11 min 3 s (first run) | 16:17:22, switched off by hand | Advertising again at 16:28:25.18, connect 66 ms later | +485 ms | +1.29 s | iOS, by itself. Not a run without the app: an app process that iOS had started signed in 968 ms after the connect |
| Bicino off for 15 min 34 s (second run, app force-quit again) | 16:32:26, switched off by hand | Advertising again at 16:48:00.85, connect 71 ms later | +485 ms | +1.27 s | iOS, by itself. No sign-in write |

- **Bluetooth off.** The off time was counted by hand and has no time stamp.
  If it was 30 s, the link came back about 4 s after Bluetooth was switched
  on. With no link the Bicino advertised in its default mode and printed
  "app not connected; shutdown in 120 seconds if still disconnected".
- **Out of range.** The phone was carried away by hand; when it was back in
  range has no time stamp. The connect came about 6 s after the maintainer
  reported being back at the desk. On the way out or back there was one
  marginal link (16:02:19.44) that failed to encrypt (`status=7`) and was lost
  after 1.39 s.
- **iPhone restart.** The restart was issued from the Mac at 16:07:07.7. The
  link came back while the phone could not yet be reached by the Mac's device
  tools; the maintainer reported the lock screen at 16:09:34 and unlocked at
  16:10:22. A play/pause command from the Bicino was accepted before the
  unlock (16:09:56, status 0, 41 ms) and after it (16:10:52, status 0, 68 ms).
  No track information arrived until a song was started by hand in the player
  (16:16:17: player, state, artist, album, title, duration); the pause sent
  from the Bicino then worked (status 0, update 384 ms later). After the
  restart the phone had a Bicino Dev process (pid 439) that nobody launched.
  It did not sign in while this link was up; it did after the next power-on
  of the Bicino (the first "Bicino off" run).
- **The Bicino was kept awake by a second link in two cases.** The firmware
  switches the board off after 120 s without any link. An absence of two
  minutes, or an iPhone restart with a wait before the unlock, sits at that
  edge, and a board that has switched itself off cannot be reconnected to. So
  for the out-of-range and restart cases the Mac tool held the second handle
  (limit off, `P d 0`). The phone's own behaviour is what these two rows show;
  what a rider sees after a longer absence is the "Bicino off" row. In the
  out-of-range case the 120 s would have run out at about 16:04:21 without
  the second link, 6 s after the connect.
- **Bicino off, for "after iOS has stopped retrying".** The plan does not
  say how to get iOS to stop, so I had the Bicino switched off for more than
  10 minutes. In both runs iOS connected within 0.1 s of the first
  advertisement and encrypted the link before the Bicino asked. So these runs
  do not show a state in which iOS had stopped; that case stays open.
  In the first run an app process took part. iOS had started Bicino Dev by
  itself after the iPhone restart (pid 439; nobody launched it), and that
  process signed in 968 ms after the connect. Encryption came before its
  sign-in write, and Music was ready 0.3 s after it. The maintainer then
  force-quit the app again (no process at 16:29:48) and the case was repeated.
  During the second off period a Bicino Dev process appeared once more (none
  at 16:33:08, pid 627 at 16:42:31), not started from the Mac. It wrote
  nothing to the Bicino in the second run. A host note in the log gives the
  first off time as 10 min 57 s; the stamps give 11 min 3 s.

### M10: iPhone app, connect to first sign-in write

Each run: one USB restart of the Bicino, the phone reconnects.

App in front (14:05:43 to 14:08:51):

| Run | Restart (host) | Advertising to connect ms | To encrypted ms | To sign-in write ms | To signed in ms | To first ride write ms |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | 14:05:43.152 | 71 | 533 | 1015 | 1196 | 1825 (gps) |
| 2 | 14:06:03.217 | 2 | 487 | 970 | 1240 | 2528 (route) |
| 3 | 14:06:23.424 | 3 | 499 | 982 | 1223 | 2572 (route) |
| 4 | 14:06:43.611 | 3 | 531 | 1013 | 1224 | 2454 (route) |
| 5 | 14:07:03.790 | 69 | 594 | 1076 | 1229 | 1856 (gps) |
| 6 | 14:07:23.966 | 71 | 518 | 1000 | 1211 | 1869 (gps) |
| 7 | 14:07:44.219 | 3 | 515 | 999 | 1299 | 2528 (route) |
| 8 | 14:08:04.417 | 5 | 529 | 1011 | 1223 | 2482 (route) |
| 9 | 14:08:24.567 | 70 | 515 | 1027 | 1209 | 2467 (route) |
| 10 | 14:08:44.645 | 67 | 493 | 975 | 1186 | 2355 (route) |

Sign-in write after connect: minimum 970, median 1005, maximum 1076 ms.

App relaunched in the background (14:08:57 to 14:18:01). Before each restart
the app process was terminated with `devicectl` (not a user force-quit), so
iOS relaunched it on reconnect:

| Run | Restart (host) | Advertising to connect ms | To encrypted ms | To sign-in write ms | To signed in ms | To first ride write ms |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | 14:09:01.838 | 5 | 490 | 973 | 1244 | 2473 (route) |
| 2 | 14:09:30.823 | 141 | 509 | 991 | 1113 | 2581 (route) |
| 3 | 14:09:59.995 | 4 | 508 | 1020 | 1201 (derived) | 2849 (route) |
| 4 | 14:11:53.424 | 4 | 535 | 1017 | 1199 | 2607 (route) |
| 5 | 14:12:22.796 | 5 | 489 | 972 | 1213 | 2621 (route) |
| 6 | 14:12:51.830 | 3 | 489 | 1002 | 1183 | 2531 (route) |
| 7 | 14:13:21.109 | 4 | 499 | 1012 | 1193 | 2361 (route) |
| 8 | 14:13:50.137 | 3 | 517 | 1029 | 1211 | 2499 (route) |
| 9 | 14:14:19.453 | no log | | | | |
| 10 | 14:16:13.179 | no log | | | | |

Sign-in write after connect, 8 runs: minimum 972, median 1007, maximum
1029 ms.

- Run 3's `signed_in` line is missing from the capture. Its first accepted
  write carries `sinceSignedInMs=148` at `sinceConnectMs=1349`, which puts the
  sign-in at 1201 ms. The run script waited 90 s for the missing line.
- Runs 9 and 10 have no Bicino lines ("USB log gap"). The first connect
  after the power cycle that brought the log back (14:21:32, cold boot, app
  process in the background) had its sign-in write 999 ms after connect.
- For comparison, the one-link baseline: sign-in write 1029 ms after connect
  on a warm restart (13:07) and 995 ms on a cold boot (13:23).
- With the Mac connecting at the same moment as the phone (14:40:06, one
  run), the phone's sign-in write came 1556 ms after its connect.

### M11: memory with two links (Mac stand-in)

iPhone signed in with the app in front, plus the Mac link held with its
subscriptions (`P d 0` switches the 12 s limit off so it stays).

| Scenario | Window | heapMinS | heapLargestMinS | dmaMinS | dmaLargestMinS | msysMinS | Held by reserve | alloc / nomem | Queue drops |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Boot (USB restart, both links arrive) to 4.0 s after sign-in | 14:40:06 to 14:40:13 | 4160188 | 4063220 | 48899 | 47092 | 5 | 2553 | 0 / 0 | 3 |
| Idle, 300 s | 14:23:27 to 14:28:25 | 4586680 | 4063220 | 68027 | 47092 | 5 | 29678 | 0 / 0 | 2 |
| Map render, navigation, 180 s | 14:29:03 to 14:32:03 | 1635064 | 1572852 | 68291 | 47092 | 11 | 0 | 0 / 0 | 14 |
| LAN transfer (device-log download, 52 s) | 14:38:55 to 14:39:50 | 1790804 | 1736692 | 56191 | 40948 | 6 | 162 | 0 / 0 | 0 |
| Hotspot transfer | Not measured | | | | | | | | |

Against B1:

| Scenario | Heap minimum | Largest heap block | DMA minimum | Largest DMA block | Blocks free at worst |
| --- | --- | --- | --- | --- | --- |
| Boot, after sign-in | 96.3% | 100% | 96.4% | 95.8% | 5 (B1: 10) |
| Idle (B1: the 2 h 57 min row) | 100.5% | 100% | 105.8% | 100% | 5 (B1: 5) |
| Map render | 100.1% | 100% | 100.9% | 95.8% | 11 (B1: 11) |
| LAN transfer | 100.0% | 108.2% | 110.4% | 105.3% | 6 (B1: 5) |

- Map render with two links: `mapFound=1 mapBlocks=2` in all 36 status lines;
  LVGL average 262 ms, maximum 338 ms (B1: 262 and 315 ms).
- The two-link LAN transfer was shorter than the baseline's (42 accepted
  connections in 52 s against 63 in 95 s), because the first download had
  already collected the older logs.
- No link dropped in any of the windows.
- **Boot line: the map, not the build.** At the `PROBE boot` line, before
  any link, the probe build showed `heapLargest=5767156` where the baseline
  showed 6946804 (83%). Between the two sets of boots the active map had been
  changed, and the map is activated before this line. With the baseline's map
  active again, the probe build's boot line reads 6946804, the baseline's
  figure ("Boot memory and the active map" below). The "Boot, after sign-in"
  row above compares windows taken with different maps and was not repeated
  with the same one.
- **Held by reserve.** This counter grows while the board is idle with the
  app signed in: 130 a second on one link (13029 in 100 s), 100 a second on
  two (29678 in 298 s), both with the app in front, and 28 a second averaged
  over the 2 h 57 min baseline. It does not move during navigation. It is a
  retry, not a lost send. It is reported because H5's first clause reads "no
  notification send fails for lack of buffers": no send failed to get a
  buffer (`alloc=0 nomem=0` everywhere), while sends were held back and
  retried at this rate in both builds. Whether a held-back send counts is the
  maintainer's call.
- **Queue drops.** The deferred-notification queue overflowed in both builds
  at about the same rate (render: 15 with one link, 14 with two).

### Boot memory and the active map

A check made at the end (17:09 to 17:13, probe `28b4562e`, one USB restart
per row), to find out why the boot line differed between the builds. The map
packs are named by letter; A is the pack that was active for the baseline.

| Build | Active map pack | `heapFree` at the boot line | `heapLargest` |
| --- | --- | --- | --- |
| One-link `c5695a10`, 13:23:56 | A (map format 5) | 7094328 | 6946804 |
| Probe, all 44 boots from 14:04 to 16:48 | B (another region, format 4) | 7089844 to 7090488 | 5767156 |
| Probe, 17:10:03 | C (the region of A, another pack, format 5) | 7081892 | 6946804 |
| Probe, 17:11:46 | D (the region of A, format 4) | 7077528 | 6029300 |
| Probe, 17:12:55 | A again | 7094724 | 6946804 |

With the same map the two builds give the same boot line: the largest free
block is identical and the free heap differs by 396 bytes. The difference
seen earlier follows the map pack.

### Second link stand-in (not H2, not M9)

With the 12 s limit on and the Mac tool reconnecting each time
(14:21:55 to 14:23:05, and again 14:40:07 to 14:40:57):

- The Mac took the second handle 9 times with the limit on (`PROBE connect
  ... h=2 role=unknown bond=0`). The probe dropped it 8 times at the limit
  (`PROBE deadline_drop ... limitMs=12000`), with the link up for 12057,
  12245, 12085, 12053, 12167, 12126, 12285 and 12075 ms. The ninth ended
  when the tool was stopped (reason 531). A tenth link, with the limit off,
  was held from 14:23:20 until the restart at 14:40:00.
- After each of the 7 drops that it followed with a reconnect, the Mac was
  connected again 0.8 to 3.3 s after advertising restarted (`sinceAdvMs` 829,
  1439, 1664, 2264, 2278, 2679, 3292). Advertising was on the fast range.
- The iPhone link (`h=1`) had no disconnect and no parameter change during
  these periods, and Music stayed ready. In the second period the app signed
  in on it 1.9 s after its connect, while the Mac was connecting.
- Advertising stops while both handles are used (`adv=0`) and restarts on
  the drop (`PROBE adv ... state=on links=1 ... reason=disconnect`).

### An outside central on the second handle

Not a planned run. Between 16:31:06 and 16:32:20 a central that was not part
of this session connected to the second handle four times (random address;
neither the Mac tool nor the test iPhone). Each time it negotiated an MTU of
512, wrote 4 bytes to the sign-in characteristic three times, and left by
itself after 4.1 to 4.2 s (`reason=531`). A second session, working in the
same room with another iPhone and another board, reports that these were its
iPhone's pairing attempts: the production app had picked this Bicino from a
changing list of nearby devices.

- The probe ignored all 12 writes (`PROBE ignored_write ... char=auth`): the
  one session path was still bound to the iPhone's link, which carried the
  stale session of the force-quit app (`signedIn=1 subs=0`).
- The iPhone link was not disturbed, and advertising restarted after each of
  the four.
- This matters for the design: after a force-quit, the session path stays
  bound to a link with no app behind it, and a second client's sign-in is
  ignored for as long as that lasts. The probe has one session path, so this
  is its own limit and says nothing yet about the lease model; a Watch arriving
  while the phone's app has been force-quit is a case to run in M5.

### M13: bond edges

Run on `28b4562e`. In both parts the Mac tool held the second handle (limit
off), so that the Bicino did not switch itself off while the iPhone had no
link.

**Part 1: the Bicino's bond erased, the iPhone keeps its own.** Bicino Dev
had been force-quit by the maintainer; an app process started by iOS was
present (pid 627).

| Time | Event |
| --- | --- |
| 16:48:38.14 | Bonds erased on the Bicino by serial command (`PROBE bonds_erased ... before=1 after=0`) |
| 16:48:40.13 | The iPhone link dropped from the Bicino by command |
| 16:48:40.34 | iOS connects, 211 ms after advertising restarted. The Bicino has no bond for it (`bond=0`) and sends no request for encryption |
| 16:48:40.85 | The iPhone ends the link itself after 507 ms (`reason=531`). No encryption event on the Bicino |
| 16:48:41 to 16:51:11 | No link from the iPhone for 2 min 30 s. The iPhone shows its Home Screen with no alert |
| 16:51:11 | Bicino Dev launched in front (scripted) |
| 16:51:23.66 to 16:51:35.21 | 12 links, 0.9 to 1.3 s apart. The iPhone ended each after 486 to 599 ms (median 512). None was encrypted and none carried a sign-in write |
| 16:51:36 to 16:54:41 | No link for 3 min 6 s, although the app kept asking |

- **What iOS shows:** nothing, with or without the app.
- **The error the app gets:** each of the 12 attempts ended with "Failed to
  connect" and "Connection error: Peer removed pairing information"
  (CoreBluetooth error 14). At the first one the app logged "Bicino lost its
  Bluetooth pairing with this iPhone; Forget This Device is needed". Its map
  screen showed the Bicino as not connected. I did not open the screen that
  carries the app's lost-pairing message.
- **How iOS retries:** by itself, once, right after the drop; then not again
  in the 2 min 30 s that were watched. With the app in front the attempts are
  the app's: 12 in 12 s. After that the app kept asking ("Connecting to",
  then "BLE connection timed out", 20 times in the 3 min 6 s), and none of
  those reached the Bicino as a link.
- **Recovery:** the maintainer chose Forget This Device in the iPhone's
  Bluetooth settings. The app's next attempt connected (16:54:42.06) and
  signed in 2.8 s after the connect, on a link with no encryption and no
  Music. Pairing from the Bicino's Music screen (the rider's tap there, then
  Pair on the iPhone) brought Music to ready at 16:56:31.

**Part 2: the iPhone has forgotten the Bicino, the Bicino still holds its
bond.** Bicino Dev running.

| Time | Event |
| --- | --- |
| 16:58:11.12 | The iPhone ends the link (`reason=531`): the maintainer chose Forget This Device again |
| 16:58:16.47 | The iPhone connects again, 5.4 s later. The Bicino holds a bond for it (`bond=1`) and asks for encryption 2 ms after the connect (`PROBE enc_request ... rc=0`) |
| 16:58:18.89 | The app signs in on that link, 2.4 s after the connect |
| By 16:58:32 | The iPhone shows an alert: "Bluetooth Pairing Request", the Bicino's name "would like to pair with your iPhone", Cancel and Pair. Nobody had asked for pairing on either device |
| 16:58:47.42 | Nobody tapped the alert. The pairing timed out on the Bicino 31.0 s after the connect (`PROBE enc ... status=13 encrypted=0`), and the alert left the screen by itself |
| 16:59:26.79 | The link dropped from the Bicino by command, to see a second connect |
| 16:59:29.49 | The iPhone connects again. The Bicino no longer holds a bond for it (`bond=0`) and sends no request; the iPhone shows no alert. The app signs in 2.4 s after the connect |
| 17:01:55 to 17:01:58 | Paired again from the Bicino's Music screen: encrypted and bonded at 17:01:56.95, Music ready at 17:01:58.06 |

- **What iOS shows:** the pairing alert, once. This is the S4 result.
- The probe sends its request only to an address it holds a bond for. The
  alert is the iPhone's answer to that request when its own half of the bond
  is gone.
- The ride session did not depend on any of it: the app signed in and stayed
  signed in on the unencrypted link while the alert was up and after it timed
  out.
- After the timed-out pairing the Bicino held no bond for the iPhone and did
  not ask again. What a tap on Pair or on Cancel does was not tested.

### M5 to M9, M12

Not measured: M5 to M9 need the Watch, M12 a power meter.

## Session ends, link ends and app launches

Two different things end an app session in these logs, and they must not be
read as one:

- a **physical drop**: the link itself ends (`PROBE disconnect`);
- an **unbind**: the session ends and the link stays (`PROBE session_unbound
  ... why=requested`). Only the two-link build has this.

A new app process that finds iOS still holding the link asks the Bicino to
end the old session. The one-link build answers by ending the link ("Owner
proof from a new app on a signed-in link; ending the old session and the
link", then `reason=534 local=3`). The probe build keeps the link and unbinds.

"Scripted" below means a launch or a process kill I issued from the Mac with
`devicectl`. "Not from the Mac" means no such command preceded the event; a
second session that recorded the iPhone at the time reports a new app process
started by iOS before each of them.

| Log | Event | Count | What preceded it |
| --- | --- | --- | --- |
| One-link, 2026-12-11 18:54 to 21:52 | Physical drop, `local=3` | 11 | Not from the Mac: nothing was launched during this idle run (19:36 to 21:32) |
| Same | Physical drop, `local=1` (12 s limit, link never signed in) | 2 | Each follows a `local=3` drop by 12 s (20:17:59, 21:30:36) |
| One-link, 2026-12-12 | Physical drop, `local=3` | 4 | Scripted launch 6 to 7 s earlier (13:25:18, 13:27:09, 13:32:03, 13:52:31) |
| Same | Physical drop, `local=3` | 2 | Not from the Mac (13:30:28, 13:55:50). Each comes 6 to 7 s after my render script ended and killed the app's console session |
| Same | Physical drop, `local=1` | 5 | The stall after 13:55:50, below |
| Same | Physical drop, `reason=531` (ended by the phone) | 2 | 08:48:56 and 12:58:15, before the app build was replaced |
| Probe | Unbind | 7 | Scripted process kill 1.5 to 2.6 s earlier (M10 background runs 1, 2, 3, 5, 6, 7, 9). The process list showed a new app process id in every run, none started by me |
| Same | Unbind | 1 | Scripted launch 6.4 s earlier (14:28:36) |
| Same | Unbind | 1 | Not from the Mac (14:32:11), 6.4 s after the render script ended |
| Same | Physical drop of the iPhone link | 0 | Apart from the restarts and power cycles of the Bicino itself |

**The stall at 13:55:50 (one-link build).** The render script ended at
13:55:43. A process started by iOS took the link over at 13:55:50.447
(physical drop, new link 74 ms later). My scripted launch, which kills the
running process first, was issued at 13:55:50.955 and so hit that process
about a second into its takeover. The newly launched app logged "Ride
recovery cancellation timed out; waiting for a real disconnect or radio
boundary" and did not sign in. The Bicino dropped five unsigned links at 12 s
each (13:56:02 to 13:56:51); after the fifth, iOS made no further link for
29 s. I then launched the app again (13:57:20) and it signed in. Because of
that launch these runs do not show whether the app would have recovered by
itself.

**Trying to repeat the stall (17:17 to 17:24, restored build `84395158`).**
Launch A takes the held link over; launch B follows right after the Bicino
reports the takeover and kills process A, as at 13:55.

| Try | What was done | Result |
| --- | --- | --- |
| 1 | Console session ended at 17:17:19.78, which terminates the app. Nothing launched | iOS started an app process by itself 2 min 22 s later. It took the link over at 17:19:42.19 and signed in |
| 2 | Launch A at 17:19:50.14 | Takeover at 17:19:56.98, signed in. My trigger missed the takeover line (the USB log had dropped its first half), so launch B was not sent |
| 3 | Launch A at 17:21:50.88. Launch B at 17:21:57.77, 0.38 s after the takeover line | Process B signed in on the link iOS had made again at 17:21:57.50. Music ready 6.8 s after launch B |
| 4 | Launch A at 17:22:51.50. Launch B at 17:22:58.20, 0.39 s after the takeover line | Signed in. Music ready 6.9 s after launch B |
| 5 | Launch A at 17:23:41.25. Launch B at 17:23:48.65, 1.12 s after the takeover line | Signed in. Music ready 6.8 s after launch B |

No link stayed unsigned and the Bicino dropped none at its 12 s limit. The
stall did not come back in three tries of its shape, so whether the app
recovers from it by itself is still not known. Differences from 13:55: both
launches were scripted (at 13:55 the first process had been started by iOS),
no navigation was running, and the build has no probe log lines. In try 1
iOS took 2 min 22 s to start the app by itself; after the three render runs
earlier in the day it took 6 to 7 s.

## Observations outside the criteria

- **A force-quit leaves the session marked signed in.** After the user
  swiped the app away, the Bicino still showed `role=media+session
  signedIn=1 subs=0` on the link iOS kept. The app had no chance to send its
  link-end message, and no new app process came to end the session. When
  the process is killed with a signal instead, iOS starts a new one within
  about 2 s, and that one ends the old session (the unbinds above).
- **The app onto a link the Bicino kept.** When the app was started again
  while the probe held the phone's media link, it signed in on that link
  with no new connection, 23.3 s (14:28:30), 6.8 s (14:38:19) and 3.9 s
  (15:06:04, process already running) after it was started. On the one-link
  baseline the same app takes the link over by having the Bicino end the old
  session: signed in 7.6 to 8.4 s after launch in four relaunches (13:25:11,
  13:27:03, 13:31:56, 13:52:25).
- **The earlier Bicino Dev build on the phone** (commit unknown) did not
  sign in on a link iOS had kept, in three relaunches on the morning of
  2026-12-12 (08:35:38, 08:38:13, 08:49:41). It signed in only on a new link,
  after the phone had ended the old one (`reason=531` at 08:48:56 and
  12:58:15). The
  build from `84395158` logs "iOS still holds the link ...; connecting so it
  ends the old session" and recovers.
- **iOS starts the app by itself.** After the maintainer had force-quit
  Bicino Dev, a new Bicino Dev process appeared three times without anyone
  launching it (pid 8329 during M1, pid 8362 during M3, pid 627 during the
  second "Bicino off" wait), and once after the iPhone restart (pid 439).
  Three of them wrote nothing to the Bicino while they were watched. The
  fourth, pid 439, signed in when the Bicino came back after 11 minutes off.
  So "force-quit" did not keep the app away for long on this phone, and a
  process that iOS starts can open a ride session with nobody touching the
  phone.
- **Baseline idle is not steady.** In the 2 h 57 min idle baseline the
  Bicino ended the link 13 times, each time for a new app process (table
  above). The phone connected again each time. That evening's app build was
  the earlier one (commit unknown).

## Runs by another session (not Stage 0 evidence)

A second session ran its own checks on 2026-12-12 with the other 1.75-inch
board, another iPhone (iOS 27.2.1) and the Watch (Series 8, watchOS 26.6.1),
on a local merge of probe `28b4562e` with main. It reports the following.
None of it was run or checked here, each figure is a single run, and that
session makes no gate claim. Its notes are on the capture Mac.

- One Watch ride start on the one-link build with no Music bond: 3398 ms from
  the phone giving up its session to the first accepted workout write.
- One Watch ride start on the two-link build, phone locked and bonded for
  Music, fast advertising: 3279 ms. The phone's handle kept its encrypted
  media link for the 71.9 s the Watch was connected on the second handle, and
  the phone signed in again on its own link 2209 ms after the Watch left. The
  rider reported that skipping a track worked; the serial log shows only
  player-state updates during the overlap.
- Its recorder on the test iPhone, which starts at 13:30:22, shows a new app
  process launching before each of the four one-link `local=3` drops and each
  of the nine unbinds in that period. It does not cover the 11 drops of the
  idle run on 2026-12-11.
- One try at the stall on its devices (a second launch 490 ms after a
  one-link takeover): the app was ready 7.6 s after the second launch. No
  stall.

## Board restored

- 17:14:52 to 17:16:03: `WAVESHARE_AMOLED_175` at `84395158` flashed with
  `tools/build_firmware.py --upload-only --device-serial`
  (`FIRMWARE_UPLOAD_PROVENANCE ... git=84395158... uploadEligible=1`,
  `upload rc=0`).
- 17:16:07.92: `BOOT_META ... profile=WAVESHARE_AMOLED_175 version=0.3.7
  build=111 git=84395158bdd010175dc134a05dfd9e0583a48e6c`.
- The app read the same value back over Bluetooth after it signed in:
  "Device transfer resources: ... build=111
  git=84395158bdd010175dc134a05dfd9e0583a48e6c" in the app's console.
- The map pack that was active before the runs is active again
  (`MAP_TRANSFER: activeMapId` at that boot), the media service reached ready
  3.3 s after the boot line, and the two test routes were deleted from the
  app.

Left different from before the runs: the Bluetooth pairing between the test
iPhone and the Bicino was removed and made again twice in M13, so it is a new
bond; the iPhone was restarted once; Bicino Dev on the iPhone and its Watch
app were replaced by builds of `84395158`; two test route files remain in
the app's documents folder.

## USB log gaps

**14:14:19 to 14:21:25.** After the USB restart of M10 background run 9 (14:14:19) the Bicino printed
the ROM banner and then nothing more. Two later RTS pulses produced no
banner, and a status command got no answer, also after the capture was
restarted. Over Bluetooth the Bicino was alive: the app connected and got
answers at 14:18:42. A power cycle by hand at 14:21 brought the log back
(`reset=power_on`). There is no Bicino log between 14:14:19 and 14:21:25,
and the retained boot history was cleared by the power cycle, so an
unrequested restart inside that window cannot be ruled out from the log. The
20 USB restarts before it, and one after it, behaved normally. The cause is
not known.

**15:47 to 15:51:20.** The flash of `28b4562e` ends with a reset over RTS.
After it the Bicino printed nothing either; one more RTS pulse at 15:49:06
changed nothing. A power cycle by hand brought the log back at 15:51:20
(`reset=power_on`), and again it cleared the retained boot history. There is
no Bicino log for this window.

Later restarts behaved normally: three USB restarts from 17:09 to 17:12 and
the flash of `84395158` at 17:15 were each followed by a full boot log. The
local board registry carries a note of the same symptom on another 1.75-inch
board from 2026-11-21 ("USB console silent after first boot").

## Open items

| Item | Owner |
| --- | --- |
| H1, H3, H4 and the Watch half of H2: M5 to M9 and B2, with the iPhone the Watch is paired with | Maintainer |
| H5 as written: M11 with the Watch as the second link, and B1 and M11 with a hotspot map transfer | Maintainer |
| S6: M12 and B3 with a power meter, on battery | Maintainer |
| S2 for Apple Music | Maintainer |
| The four values (advertising interval, fast window, second-slot deadline, reservation) | Maintainer, after the Watch runs |
| Hotspot map install did not start: with Bicino Dev from `84395158`, pressing "Install ... on your Bicino" for a map held only on the phone produced no transfer request on the Bicino, twice (13:49, 13:57), on the one-link build. Cause not established | Maintainer |
| S3's case "after iOS has stopped retrying": how to reach that state, and what happens in it | Maintainer |
| S4 failed: decide whether the Bicino may ask for encryption on its own at all. What a tap on Pair or Cancel in the unasked alert does was not tested | Maintainer |
| The stall after 13:55:50 was not repeated in three tries; whether the app recovers from it by itself is not known | Maintainer |
| After a force-quit the probe's one session path stays bound to the phone's link, and a second client's sign-in is ignored ("An outside central"). To be run with the Watch in M5 | Maintainer |
| The two USB log gaps above | Maintainer |
| Bicino Dev processes that iOS starts by itself after a force-quit and after an iPhone restart: what starts them, and what it means for "Music without the app" | Maintainer |
| The SD card stopped answering overnight on the one-link build (read errors from before 08:33, no mount after a warm restart at 13:07); a power cycle fixed it. Seen before the probe was flashed | Maintainer |

## Evidence

The logs are published as filtered copies in
[`two-link-probe-stage0/`](https://github.com/seichris/open-bike-computer/tree/85104efad68a5f435d62cdceac3b0df157985a86/two-link-probe-stage0)
on the branch `pr-assets/two-link-probe-stage0` (commit `85104efa`). The
repository is public, so the filter keeps the line kinds this document
quotes and all host notes, drops the rest, and replaces addresses, device
identifiers, place and map names. A peer's address tag is replaced by an
alias: `p1` is the test iPhone, `p2` the Mac tool, `p3` the outside central.
The filter script and a description are beside the files. The unfiltered
originals stay on the capture Mac.

| File | Content |
| --- | --- |
| `serial-01-baseline.log` | One-link baseline, 2026-12-11 18:54 to 21:52 |
| `serial-02-baseline.log` | One-link baseline, 2026-12-12 08:33 to 14:03 (B1) |
| `serial-03-probe.log` | Two-link probe `d4ab2a3a`, 2026-12-12 14:04 to 15:46 (M1, M2, M3, M10, M11, stand-in) |
| `serial-04-probe-bond.log` | Two-link probe `28b4562e`, 2026-12-12 15:48 to 17:14 (M4, M13, boot memory check) |
| `serial-05-restored.log` | Restored build `84395158`, 2026-12-12 17:16 to 17:24 (restore, stall tries) |
| `mac-central-*.log` | The Mac tool's own lines |
| `upload-*.log` | The four flashes, with `FIRMWARE_UPLOAD_PROVENANCE` |

The app's console logs are not attached, because they carry the phone's
position. The app lines quoted in this document are copied from them.

Lines the numbers come from:

- Times: `PROBE connect` (`sinceAdvMs`), `PROBE enc`, `PROBE signin_write`,
  `PROBE signed_in`, `PROBE first_write` (`sinceConnectMs`).
- Memory: `PROBE mem why=status` at the end of each window, `why=boot`,
  `why=tick`.
- Music: `PROBE ams_cmd`, `PROBE ams_cmd_result` (`dtMs`), `PROBE
  ams_update` (entity 2 attribute 2 is the title).
- Second link: `PROBE deadline_drop`, `PROBE disconnect`, `PROBE adv`, and
  the tool's `MAC connected` and `MAC disconnected` lines.
- Runs: the `# host:` notes that name each run.
