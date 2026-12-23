# Two BLE links, one ride writer (follow-up plan)

PR #1127 introduced two-link development firmware and #1140 added bond
migration. The production candidate enables Music on the standard 1.75-inch
and 2.06-inch AMOLED targets. Both Stage 6 hardware records remain open.
The original design and single-link baseline below date from 2026-12-11.

Decision (maintainer, 2026-12-11): Music stays out of production until three
things land: two links, the sleep rule and the bond lifecycle. Music then
ships on top of them, per board.

Decision (maintainer, 2026-12-23): the production candidate may merge on
green CI with Music and two links enabled in both standard AMOLED production
profiles, 1.75-inch and 2.06-inch. The maintainer accepts the remaining
hardware risk for that merge and defers the physical tests. Each board's
Stage 6 checks stay open and still gate its release.

Two evidence gates are separate, and neither stands in for the other:

- **Probe gate (Stage 0).** A throwaway development build shows how iOS and
  watchOS behave with two links. It decides whether the refactoring starts
  and fixes the design's timing values.
- **Production handoff gate (Stage 6).** The Watch-direct handoff passes on
  the target production build of each board, with a Music-bonded iPhone
  nearby, and the result is recorded in the production candidate PR.

Open items for the maintainer are under "Open decisions". Findings that are
deferred, and why, are under "Deferred findings".

## Why

The firmware allows one BLE connection (`CONFIG_BT_NIMBLE_MAX_CONNECTIONS=1`
in `include/nimble_connection_config.h`, enforced by an `#error` in
`ble_navigation.cpp`). Music needs the iPhone bonded with the Bicino, because
the Apple Media Service (AMS) is the only way to see and control what any app
is playing, and iOS offers it only to a bonded accessory. iOS then treats the
Bicino as its own accessory:

- iOS keeps the link after Bicino Dev closes or lets go.
- After the Bicino ends a link, iOS reconnects on its own within about a
  second and sends nothing. On iOS 26 it stopped after four tries.

With one slot, iOS and the app or Watch compete for it. PR 1079 manages that
competition (owner-proof takeover, `LINK_END`, dropping silent reconnects).
Two links remove it: the iPhone's link stays up for Music, and the second
slot is free for the Watch.

## What is known and what is not

Seen on the 1.75 board with an iPhone 13 Pro (iOS 26):

- iOS keeps a link after the app process ends. Music was already running on
  it.
- After the Bicino drops a link, iOS reconnects about four times, then stops.
- Ending the link with reason "remote device powering off" changes nothing.

Not yet seen, and the design depends on it:

- iOS connecting on its own after a Bicino boot, with the app force-quit.
- Encryption and Music coming up on a link no app is using.
- What brings the link back after iOS has stopped trying.
- A Watch connecting to the second slot while the iPhone holds the first.

Stage 0 answers these before any refactoring starts.

Read in the code at `84395158` (PR 1079's head), and relied on below:

- **One link is assumed in three places, not one.** The `#error` rejects any
  limit but 1. `onConnect` admits a link through
  `ble_connection_policy::beginSession(activeConnHandle, …)`, which refuses a
  second handle, and the callback then disconnects it. The Music client
  starts only in `completeBleSessionAuthentication`, for an owner session.
- **One session.** `DeviceOwnership` holds one set of keys, counters, role
  and session ID. The pending handshake values exist once too.
- **A handshake start ends the live session.** `OWNER` and `WATCH` call
  `clearAuthenticatedSession(true)` before any proof is checked.
- **The lease is tied to sign-in.** An owner sign-in claims the lease and
  fails when the claim is refused. An owner's ride write claims a free
  lease. Every accepted ride write renews it, position included, and the app
  sends position whenever it has a fix. Only the Watch app sends lease
  commands.
- **The app's version arrives after sign-in**, as one byte on the capability
  request (`CAPS`). The app sends `GET_NAME`, then `CAPS`, before its first
  settings; the app at the v0.3.7 tag does the same, and it sends no lease
  command. A maintenance reconnect sends no `CAPS`.
- **One notification queue.** Eight entries, retried from the head, for all
  recipients.
- **Any disconnect resets the Music client** (`bleGapEventListener`).
- **Transfers follow the owner session.** They bind to the session ID, pause
  on a link loss and bind again after the next sign-in
  (`rebindTransferAfterLinkGrace`).
- **The phone's yield is already stored.** The app persists the Watch's
  preparation and its release, and the yield expires after 24 hours.
- **Firmware without Music erases every bond at startup**
  (`NimBLEDevice::deleteAllBonds()`), and so does the released v0.3.7.
  Deregistration (`UNPAIR`) does not touch bonds today.

## Target model

**Links**

- A claimed Bicino allows two physical links. An unclaimed Bicino allows
  one, for pairing.
- The bonded iPhone has exactly one link. CoreBluetooth keeps one LE link per
  peripheral, and the app's `connect` attaches to the link iOS already holds.
  So on that iPhone, Music and the app's session share one physical link.
- The second slot is for the owner's Watch. No other controller exists: the
  owner key lives in one iPhone's Keychain.
- A phone that isn't bonded (the rider never set up Music) uses its link the
  same way, without the media role. The Watch flow is the same either way.

**Roles per link**

- A link starts as *unknown*, under a sign-in deadline.
- It becomes *media* only once it is encrypted with the stored owner bond,
  and only while the Music screen is configured.
- It gains a *session* when it signs in. A link can be media and hold the
  owner session.

**Sessions**

- Two role slots: one owner session and one Watch session, each bound to its
  own link and that link's generation.
- **Handshake state belongs to the link.** Nonces, the pending role and the
  pending controller ID are kept per physical link and generation, and go
  when that link goes. Starting a handshake changes nothing else.
- **A role slot changes only after a validated proof.** Then, in one step
  under the ownership lock:
  - the old session of that role ends and its keys are cleared;
  - its lease ends at once, without waiting 15 s;
  - work queued for it is dropped (see Stage 1);
  - the new session is bound to the link that proved itself.
- This holds for the owner, on the same link (the app restarted) or from the
  other link. It holds for the Watch too: a Watch that restarted its app, or
  reconnected before the Bicino noticed the old link had died, replaces the
  stale Watch session with a new proof.
- If the replaced session's link has no other role, the Bicino drops it. A
  media link is kept.
- A failed proof clears that link's pending values and nothing else.
- A Watch sign-in or disconnect never touches the owner session, the owner's
  transfer or Music. An owner sign-in never touches the Watch session.
- There is no idle expiry. A stale owner session (the app died on a link iOS
  keeps) holds no lease after 15 s and is replaced when the app signs in
  again. An open session alone does not keep the Bicino awake (Stage 3).

**One ride writer: the lease, with new rules**

The exclusive ride lease stays the only arbiter. *Ride state* below means the
navigation, route, workout and ride-automation channels.

1. **Sign-in never claims the lease and never fails because it is busy.**
2. **A claim is explicit.** `LEASE_CLAIM` takes a free, unreserved lease,
   from the owner or the Watch. A ride-state write from a session that does
   not hold the lease is refused.
3. **Older apps keep one exception.** An owner session from an app that
   predates explicit claims takes a free, unreserved lease with its first
   write that belongs to a ride it leads: a ride-state write, or a position
   that carries ride totals (distance, elapsed time or Route Left, which are
   optional fields of the position packet). A plain position never claims.
   See "When the lease mode is set".
4. **Position without a lease moves the map and nothing else.** The owner's
   position is accepted while nobody holds or has reserved the lease. It
   never claims or renews. Ride totals and Route Left come only from the
   lease holder. So an idle phone still drives the map, and cannot hold a
   lease the Watch needs. Position from the lease holder renews the lease,
   as today.
5. **The lease gates ride state and ride position only.** Settings, screen
   configuration, maps, transfers, firmware and ownership commands need the
   owner session and no lease. Today the lease also gates settings. Some of
   these wait during a Watch ride for other reasons; see "Owner operations
   during a Watch ride".
6. **A Watch-led ride is reserved after an unexpected loss.** When a Watch's
   lease ends without `LEASE_RELEASE` or `SESSION_END` (timeout, link loss or
   replacement), the lease is reserved for that Watch for a bounded time.
   While it is reserved:
   - the Watch's `LEASE_CLAIM` is granted at once;
   - the owner's ordinary `LEASE_CLAIM` is refused with `lease_reserved`. The
     app sends that claim on its own when it resumes a ride, so it must not
     end a reservation;
   - the owner's handback claim, `LEASE_CLAIM|handback`, is granted and ends
     the reservation. The app sends it only when the rider chooses Continue
     on iPhone. It never takes a live lease: that is refused with
     `lease_busy`, and the app asks the Watch to release, as today;
   - a ride-state write from an older app does not claim;
   - position without a lease is refused.

   The reservation lives in memory, so a restart clears it. It also ends
   when the Watch is revoked or the Bicino is deregistered. Its length is
   proposed as 120 s and fixed from Stage 0 (M8).

The lease ends on `LEASE_RELEASE`, on `SESSION_END`, when its session or link
ends, or after 15 s without activity from its holder.

**When the lease mode is set**

- An owner session starts in legacy mode. It becomes explicit when a
  capability request with a new client version
  (`EXPLICIT_LEASE_CLIENT_VERSION`) arrives, and stays explicit.
- So the firmware never refuses an older app's write for arriving early. The
  released app's order of writes after a reconnect in the middle of a ride
  has not been established, and the rule must not depend on it.
- The new app sends that request first after sign-in and holds its
  ride-state writes until the answer, so its sessions are explicit before
  their first ride-state write. An app test pins this.
- Protecting the Watch's ride does not depend on the mode. In legacy mode a
  write claims only a free, unreserved lease, and a plain position never
  claims. The mode decides one thing: whether a free lease can be taken
  without `LEASE_CLAIM`.
- `LEASE_CLAIM` works in every mode. A Watch session is always explicit.
- A maintenance reconnect sends no capability request and needs none: no
  ride runs in maintenance.

**Who claims**

- The phone app claims when it starts or resumes a ride it leads (a workout,
  navigation or route it runs), and when the Watch's exact release has
  arrived. It does not claim because it signed in. An idle phone holds no
  lease.
- A refused claim (`lease_busy` or `lease_reserved`) means the Watch leads.
  The app then behaves as yielded: it stops sending ride state and position
  and offers Continue on iPhone. This covers an app that restarts and
  restores a ride it led earlier, with no stored yield, while the Watch's
  ride is live or reserved.
- Only the rider's Continue on iPhone sends the handback claim.
- While the phone has yielded to the Watch it stays connected and signed in,
  and sends no ride state, no position and no lease command. The yield is
  the preparation the app already stores, so it survives an app restart: the
  restarted app signs in again and stays yielded.
- The Watch claims at the start of a Watch-direct ride and again after a link
  loss.
- A live phone app still has to agree to yield: the existing prepare and
  release requests over WatchConnectivity stay.
- The Watch needs no cooperation when the phone app is dead or the phone is
  away. A dead app's lease lapses in 15 s, and an idle app holds none.

**Ending a session: `SESSION_END`**

A protected command that ends the caller's session and its lease. The Bicino
then drops the link unless it is the media link. It replaces PR 1079's
`LINK_END`. PR 1079's drop of silent reconnects is not carried over: in this
model the bonded iPhone's link is wanted, and dropping it would stop Music.

**Two capabilities, not one**

- **Protocol support (`explicitLease`).** The firmware follows the lease
  rules above and understands `SESSION_END`. It is fixed for a build and
  reported in the capability answer. One-link builds from Stage 2b have it.
- **Effective ability (`connectedYield`).** The phone can stay connected
  while the Watch leads. It is true only where a second link can be admitted
  for the Watch right now: a two-link build, in normal riding mode, on a
  claimed Bicino. It is false in a maintenance boot and on every one-link
  build. It is reported in device status, and the app reads it each session
  and again before it answers a Watch's prepare request.

How they are used:

- `connectedYield` true: the phone yields with `LEASE_RELEASE` and stays
  connected.
- `connectedYield` false, `explicitLease` true (Stage 2b one-link builds,
  maintenance, a one-link rollback): the phone yields by `SESSION_END`, and
  the Bicino drops the link. This is today's disconnect flow.
- Neither (v0.3.7 and earlier): the phone cancels the connection, as today.
- The phone tells the Watch which flow it chose in its answer to the prepare
  request. The Watch needs neither capability when the phone app is
  unreachable: it connects if a slot is free.
- **Music is offered only where `connectedYield` can be true**, and only to
  an app that declares two-link support. A one-link build has no Music.

**Owner operations during a Watch ride**

"During a Watch ride" means the Watch holds the lease or has it reserved.

| Operation from the phone | During a Watch ride |
| --- | --- |
| Ordinary settings: brightness, units, sounds, display timeouts, map options, name | Applied at once |
| Reading status, capabilities and diagnostics | Allowed |
| Screen configuration: adding, removing or reordering screens | Refused with `ride_active` |
| Starting a map transfer, install or delete | Refused with `ride_active` |
| Firmware update, maintenance boot, any restart | Refused with `ride_active` |
| Opening the Music pairing window | Refused with `ride_active` |
| Revoking the Watch; deregistration | Always allowed; they end the Watch session, its lease and the reservation |

- The app says the change waits until the ride ends. Nothing is queued on
  the Bicino.
- The reverse holds for a ride that is starting. While the owner has a
  transfer, a firmware update, a pairing or an ownership change in progress,
  including a transfer's link-grace time, a Watch's claim on a free,
  unreserved lease is refused with `owner_busy`. The phone app already
  rejects the Watch's prepare request in those cases.
- **A reserved Watch's claim always wins.** It is never refused with
  `owner_busy`. The two should not meet, because each of those owner
  operations is refused during a Watch ride, but the order is fixed here so
  that recovery never waits on the phone.
- A ride the phone leads is unchanged from today.
- Refusing every screen-configuration change is the simple rule. Allowing
  the ones that leave the shown screen alone is deferred (D5).

**Advertising**

- Advertise only when a slot is free and something could use it:
  - no link at all;
  - the only link is the owner's phone, and the Bicino has a registered
    Watch;
  - the only link is not the owner's phone. The phone must always be able to
    come back, with or without Music: for settings during a Watch ride, for
    the handback, and for Music.
- A rider with no Watch and the phone connected sees no change: no
  advertising, as today.
- Advertise slowly while one link is up. The interval comes from Stage 0
  (Watch connect time against current draw). The app may ask for a short fast
  window when a Watch ride is being prepared.
- **Fast after an unexpected loss.** When the lease holder's link drops
  without a requested disconnect, the Bicino advertises at the existing fast
  interval (100 to 200 ms) for a bounded window, proposed as the existing
  30 s, then returns to the slow interval. Stage 0 (M8, M9) fixes the
  window.
- A second link that neither signs in nor encrypts with the bond is dropped
  at a short deadline, set from Stage 0 for the slowest legitimate client.
  The iPhone app writes its first message about 1.2 s after connecting; the
  Watch has not been measured. This limits how long a stranger can hold the
  slot. The 120 s pairing window applies only to an unclaimed
  Bicino, which has one link.

## Stages

Each stage is its own pull request and can ship alone. Stages 1 to 4 keep
one link. Stage 1 starts only after the probe gate passes; Stage 3 does not
depend on it.

### Stage 0: probe (throwaway build, not merged)

**Purpose.** Measure how iOS and watchOS behave when the Bicino holds two
links, before anything is refactored. Only a findings document merges.

**Why a limit edit is not enough.** Raising the connection limit alone fails
to compile, because of the `#error`. With that relaxed, `onConnect` still
refuses and disconnects the second handle, and Music still starts only after
the owner app signs in. So the probe is a small, disposable two-handle build.

**Build**

- A throwaway branch cut from `claude/music-production` (`84395158`), with a
  named probe environment in `platformio.ini`, for example
  `WAVESHARE_AMOLED_175_TWO_LINK_PROBE`, that sets `BLE_TWO_LINK_PROBE=1`.
  No release workflow selects it, and the branch is never merged.
- First on the 1.75 board. The 2.06 board is measured at Stage 5 and 6;
  iOS's behaviour does not depend on the board, memory and current do.
- Buffer and bond settings stay at their production values for the first
  pass (12 buffer blocks, 24 subscriptions, 3 bonds), so headroom is
  measured as it would ship.

**What the probe build does**

1. **Limit and guard.** The limit is 2 under the flag, and the `#error`
   accepts 2 only with the flag.
2. **A table of two handles**, beside the existing single-link state. Each
   entry records: handle, generation, peer identity address, role
   (*unknown*, *media*, *session*), connection parameters at connect and at
   every update, MTU, and the time of each event below.
3. **Admission by table.** `onConnect` admits a handle when an entry is
   free. The existing single session path is bound to one handle at a time:
   the first link that writes to the sign-in characteristic takes it. The
   other link never reaches session code; any write from it is logged with
   its handle and ignored.
4. **Advertising with slot one occupied.** Advertising restarts after a
   connect while an entry is free, at an interval chosen at run time from
   the candidates, and stops when both are taken.
5. **Music without a Bicino session.** When Music is configured and a link's
   identity address matches the stored bond, the probe asks for encryption
   on that handle itself. If encryption completes with the stored key, the
   link becomes *media* and the Music client starts on that handle. Bonding
   stays off outside a window the rider opened, so this can never create a
   new pairing. No sign-in is involved.
6. **Separate teardown.** A disconnect clears only its own entry. The Music
   client is reset only for the media handle. The session path is torn down
   only for the session handle.
7. **Deadlines.** An *unknown* link is dropped at the existing 12 s limit. A
   *media* link is exempt. PR 1079's drop of silent reconnects is off. The
   limit can be switched off at run time, so that a link without a session
   can be held for the memory and current runs.
8. **Log lines**, each with handle, generation, role and time:
   - connect, encryption change, first sign-in write, signed in, first
     accepted ride write, disconnect with its reason;
   - connection interval, latency and supervision timeout;
   - free heap, its minimum and largest block; DMA-capable free and largest
     block; free buffer blocks (`os_msys_num_free()`) and their minimum;
   - failed notification sends by error, and the sign-in memory guard's
     counters (`headroomRejections`, `operationFailures`);
   - each Music update and the result of each play/pause or skip command.

**What the probe cannot show.** It has one session path. A live phone app
and a Watch both signed in, sealed notifications to two recipients, and a
transfer beside a Watch session need Stage 5. They are checked there and at
the production handoff gate.

**Method**

- Devices: the 1.75 board "My Bicino", a bonded iPhone and an Apple Watch
  running the Bicino Dev Watch app. Record the iOS and watchOS versions.
- Baselines first, on a one-link build of the same commit: memory in the
  same scenarios (B1), today's Watch handoff time with the phone yielding by
  disconnect (B2), and current with one link idle and one link riding (B3).
- Each timed scenario runs 10 times unless a number is given. No run is
  discarded.
- Times come from the Bicino log, the app console and the Watch log, matched
  on the capture host's clock. The serial port is read without toggling
  RTS/DTR.
- Current is measured in separate runs on battery, following
  `docs/firmware-battery-life-hardware-validation.md`. USB power invalidates
  a current measurement.

**Measurements**

| ID | Scenario | Record |
| --- | --- | --- |
| M1 | Cold boot beside the bonded iPhone, app force-quit. iPhone unlocked, then locked. | Whether iOS connects; time from advertising to connect |
| M2 | On that link, no app running: change track five times in Apple Music and in one other player; play/pause and skip from the Bicino five times. | Time to encryption and to the first update; delay of each update; result and delay of each command |
| M3 | Leave the link alone for 30 minutes. | Whether it stays; the interval, latency and timeout iOS picks, and every change |
| M4 | Reconnect recovery, app still force-quit: out of range for 2 minutes; iPhone Bluetooth off for 30 s; iPhone restart, before and after the first unlock; Bicino restart; and after iOS has stopped retrying. | For each: whether the link and Music return without the app, after how long, and what brought them back |
| M5 | Arrival order A: iPhone media link up and playing, then the Watch connects and signs in on the second handle. At each candidate advertising interval. | Scan to connect; connect to first sign-in write; to signed in |
| M6 | Arrival order B: the Watch connected and signed in first, then the iPhone's Bluetooth is turned on. | Whether iOS takes the second handle, encrypts and brings Music up; the times |
| M7 | Watch ride start while Music plays: iPhone unlocked; iPhone locked; wrist lowered right after Start. One track change during each run. | Time from Start on the Watch to the first accepted ride update; whether the track change arrived |
| M8 | Unexpected Watch loss mid-ride: Watch Bluetooth off for 20 s (10 runs) and 45 s (5 runs); Watch out of range (5 runs). | Time from the Watch's return to the first accepted ride update; the disconnect reason; whether Music was disturbed |
| M9 | M8's 20 s case while a second phone with a generic BLE tool takes the free slot and reconnects each time it is dropped. | The Watch's recovery time; when each unknown link was dropped |
| M10 | iPhone app: connect to first sign-in write, in front and relaunched in the background. | The times |
| M11 | Memory with two links: at boot, idle, during a map render, and during a map transfer by the phone's session with the Watch connected. Hotspot and LAN. | The counters in item 8, against B1 |
| M12 | Current: one link idle; one link plus advertising at each candidate interval; two links idle; two links riding with Music updating. | Average and p95, at least three traces each, against B3 |
| M13 | Bond edges: the iPhone has forgotten the Bicino and the Bicino asks for encryption; the Bicino's bond is erased and the iPhone still has its own. | What iOS shows, the error the app gets, and how iOS retries |

Candidate advertising intervals with one link up: the existing fast range
(100 to 200 ms), the existing slow range (900 to 1100 ms), and one or two
between them taken from the intervals Apple's accessory design guidelines
recommend.

**Stop criteria.** If any of these fails, no refactoring starts and the
model is rethought.

| ID | Criterion | From |
| --- | --- | --- |
| H1 | With the iPhone link encrypted and Music updating, the Watch connects and signs in on the second handle in 10 of 10 runs. In the other order, iOS takes the second handle and Music comes up in 10 of 10. | M5, M6 |
| H2 | The links are independent. No connect, sign-in or drop on one link drops the other. A track change within 5 s of the Watch signing in arrives, and play/pause still works. | M5 to M8 |
| H3 | Watch ride start, with Music playing: the first accepted ride update comes within 10 s in at least 9 of 10 runs and within 20 s in all, for each of the three conditions. The median is no more than 2 s slower than B2. | M7 |
| H4 | After an unexpected Watch loss of 20 s, the first accepted ride update comes within 15 s of the Watch's return in at least 9 of 10 runs, alone and under slot contention. | M8, M9 |
| H5 | Memory with two links: no notification send fails for lack of buffers; the sign-in memory guard never rejects (its floor is 4096 bytes of DMA-capable memory free and a 1024-byte block); at least 3 of the 12 buffer blocks stay free at the worst moment; minimum free heap and largest free block stay at or above 90% of B1 in the same scenario. | M11 |
| H6 | No restart, watchdog reset or assertion in any run. | all |

**Promise criteria.** If one of these fails, the model holds and the promise
or a setting changes as stated.

| ID | Criterion | If it fails |
| --- | --- | --- |
| S1 | After a cold boot with the app force-quit, iOS connects within 30 s in at least 9 of 10 runs, unlocked and locked. | "Music without the app" is not promised |
| S2 | Encryption comes up from the Bicino's request with no app, each track change arrives within 5 s, and every command works. | The same |
| S3 | In every M4 case the link and Music return within 60 s without the app. | The cases that need the app are listed for riders; Music may need the app after them |
| S4 | A request for encryption on an iPhone that has forgotten the Bicino shows no pairing prompt. | The Bicino never asks on its own; pairing starts only from the rider's tap |
| S5 | With the Bicino's bond erased, the app gets an error it can recognise. | The lost-pairing message needs another signal; decide before Stage 4 |
| S6 | Two links riding draw at most 10% more than B3's riding baseline. One link plus advertising at the chosen interval draws at most 5% more than one link idle. | Choose a slower interval or a shorter fast window; if no candidate meets both this and H3, the maintainer decides which gives |

- These numbers are the plan's criteria. Changing one after the data is in
  is a maintainer decision, recorded in the findings document.
- The chosen advertising interval is the slowest candidate that meets H3
  and H4.
- The second-slot deadline is the slowest connect-to-first-write time seen
  for a legitimate client (M5, M7, M8, M10), doubled.
- An item that could not be measured (no Watch, no power meter) stays open
  with a named owner. The gate does not pass without H1 to H6.

**Result.** `docs/plans/two-link-probe-findings.md`, in a docs-only pull
request: each measurement with its runs, timestamps and the log lines its
numbers come from; each criterion as pass, fail or not measured; and the
values chosen for the advertising interval, the fast window, the second-slot
deadline and the reservation. Raw logs are attached to that pull request.
The board is put back on a normal build afterwards.

### Stage 1: split link and session state, still one link

No protocol change. One intended change in behaviour: work queued for a
session that has ended is dropped instead of sent. It was sealed with that
session's key before it was queued, so no client could have read it.

- **Two role slots in `DeviceOwnership`.** Today it has one set of write
  and notify keys, sequence counters, role, controller ID and session ID.
  Each slot gets its own copy and is bound to a link.
- **Handshake state per link and generation.** The pending nonces, role and
  controller ID, and the takeover nonces, move into the link's entry.
- **Sign-in behaves as today.** A handshake that starts on a link still ends
  the session on that link. The rule that a slot changes only after a
  validated proof changes the sign-in contract, so it comes with Stage 2b.
- **A link table** replaces `activeConnHandle`, `radioConnectionHandle` and
  the single `ble_link_snapshot::Registry` record: handle, generation, peer
  identity, security state, role, sign-in window, MTU, subscriptions. Only
  one entry is admitted in this stage.
- **Every callback finds its link by connection handle.** The eight write
  callbacks use the overload without the connection today. Frames are
  decoded with the slot of the link they arrived on.
- **Inventory of per-connection state.** About 15 `bleSession*` capability
  flags and the state reset in `acceptConnection` and `disconnectActive`
  exist once: route session, screen-configuration transfer, catalog
  reassembler, ride delivery tracking, renderer requests, phone battery,
  group riders. Each is assigned to a link, a session, or the lease holder,
  so that a Watch arriving or leaving resets only its own. Record the result
  in `docs/firmware-implicit-state-machines.md`.
- **Queued work names its recipient.** Every queued reply, deferred
  notification and asynchronous completion carries the link handle, the link
  generation and the session ID. It is checked when it is sent or applied,
  and dropped and counted on a mismatch. The session ID matters because a
  same-link owner takeover keeps the handle and generation: only the session
  ID tells the old app's work from the new one's.
- **One queue per link.** Today one eight-entry queue is retried from the
  head, so a link that cannot take a notification would hold up the other
  link's. Each link gets its own queue, retry state and drop counter.
- **Transfers belong to the owner role.** A transfer binds to the current
  owner session. When the owner's link is lost it enters the existing link
  grace. A validated owner session within that time binds it again, on any
  link and so on a new link generation; a same-link takeover does the same.
  A Watch sign-in, a Watch disconnect and a media-link event do not pause,
  rebind or cancel it.
- **Music belongs to the media link.** Its client is reset only by that
  link's disconnect or loss of encryption.
- Disconnect cleanup runs for the entry whose handle and generation match
  the event. PR 1079's `ble_link_snapshot` and its test are the starting
  point.

### Stage 2: lease, channel and session-end rules (BLE contract change)

Two parts, in this order.

**2a, app first.** It works with released firmware and goes out in an App
Store release before any firmware with 2b.

- The iPhone app claims when it starts or resumes a ride it leads and after
  the Watch's release, renews while it leads, and releases when its ride
  ends and when it yields. It does not claim after sign-in.
- Continue on iPhone sends the handback claim where `explicitLease` is
  reported, and an ordinary claim on released firmware.
- It handles a refused claim: it shows that the Watch leads, behaves as
  yielded and offers Continue on iPhone. It does not retry in a loop.
- The stored yield governs after an app restart: while yielded, no ride
  state, no position and no lease command.
- It sends the capability request first after sign-in, with the new client
  version, and holds ride-state writes until the answer.
- On released firmware nothing visible changes: that firmware claims at
  sign-in by itself and treats the app's commands as renewals.

**2b, firmware, with the matching app, Watch, tests and
`docs/ble-protocol.md`.**

- The six lease rules, the lease mode, the reservation and the handback
  claim. The 2a app already carries the handback claim and uses it only
  where `explicitLease` is reported.
- **A role slot changes only after a validated proof** (the Sessions rules
  above). Today a started handshake ends the session, so this changes the
  sign-in contract between firmware, app and Watch: `docs/ble-protocol.md`
  and the Swift contract tests change with it.
- `SESSION_END`.
- The two capabilities, `explicitLease` and `connectedYield`. On a one-link
  build `connectedYield` is always false, so the phone still yields by
  disconnecting.
- The `ride_active` and `owner_busy` refusals.
- The app's yielded-but-connected state, used only where `connectedYield` is
  true: no ride writes, no claim, settings still work.
- Same-link owner takeover with owner proof, from PR 1079.

### Stage 3: sleep rule

Independent of the two-link gate. The maintainer chose idle sleep even
with a connected app sending routine traffic. A parked board sleeps after
the configured timeout. An active workout, navigation, fresh movement,
pairing, transfers, updates and rider input protect use. Replaying unchanged
settings or reporting battery status does not restart the timer.
See [automatic sleep](../firmware-power-management.md#automatic-sleep) for
the firmware rule and legacy compatibility.

### Stage 4: bond lifecycle (profiles with Music)

- **One bond: the owner's iPhone.** The store holds three today, and
  `hasBond` accepts any of them. Keep one, record its identity with the owner
  record, and replace it on a new pairing.
- **The pairing window belongs to one link.** `allowBonding` is a global
  switch. A bond is kept only if its pairing completed on the link whose
  owner session asked for it. Any other is deleted and its link dropped.
- **No unsolicited security requests.** The [S4 probe result](two-link-probe-findings.md#criteria)
  showed an iOS pairing alert on a forgotten phone. The board initiates
  security only after the rider taps Pair, during the authorized pairing
  window for that link. A returning phone can still initiate encryption
  with the stored key while Music is active.
- **No silent re-pairing.** If the iPhone has forgotten the Bicino, an
  encryption attempt must not turn into a new pairing outside a window the
  rider opened. The Music screen shows that pairing is needed.
- **The Bicino reports its bond state** in a status the app reads:
  none, stored, encrypted on this link, or retiring. CoreBluetooth does not
  expose it.
- A rider who never sets up Music stays as before Music: bonding is off and
  a pairing stores nothing.

**Removing Music: a stored retirement state**

The app cannot remove an iOS bond, and a Bicino that erases first leaves the
iPhone failing every connection. So removal is guided, and it must survive
being interrupted. The Bicino stores one of three states: *none*, *active*,
*retiring*.

1. **Start.** The rider removes Music. The owner session sends a retire
   command and the Bicino stores *retiring* before it answers. From then on
   Music is stopped, the Bicino sends no security request, and no pairing
   window opens. The keys are kept, so the Bicino can still tell whether a
   link is encrypted with them.
2. **Forget.** The app shows how to forget the Bicino in Bluetooth settings.
3. **Erase.** Once the Bicino reports that the link is no longer encrypted
   with the bond, the app sends the protected erase command. The Bicino
   refuses it while any link is still encrypted with that bond. On success
   it deletes the keys, then stores *none*.

- **Resumable.** The state is stored, so the app reads *retiring* at its
  next sign-in and continues at the right step after a cancel, an app
  restart or a Bicino restart. The erase command stays available to the
  owner for as long as the state is *retiring*.
- **Cancel.** The owner can return to *active*. If the iPhone had already
  forgotten the Bicino, the Music screen shows that pairing is needed and
  the next pairing replaces the bond.
- **Never finished.** A rider who never forgets the Bicino leaves it in
  *retiring*. That is harmless: no Music and no requests. The iPhone may
  still hold its link, which the sleep rule and the second slot cover.
- **Start-up check.** The stored state is compared with the key store.
  *Active* or *retiring* without keys becomes *none*. That is the state
  after a downgrade to firmware without Music and a later upgrade.
- **Deregistration erases at once**, in this order:
  1. The receipt is sealed with the caller's session and queued for the
     caller's link, before any key is cleared. As a final message it is
     bound to that link's handle and generation only, and is exempt from the
     ended-session check in Stage 1.
  2. Both sessions and every pending handshake end, with the lease and its
     reservation, the Watch's registration, the bond and the retirement
     state.
  3. Both links are dropped once the receipt has been sent, or after the
     existing delay.

  It cannot wait for the iPhone. The app then shows the Forget step, and a
  phone that keeps its bond gets the lost-pairing message.

### Stage 5: two links, development profiles only

Behind a compile-time switch, as Music was.

- Admit the second link under the model above.
- **Media admission.** A matching identity address is not proof: it is
  resolved before encryption and can be replayed. A matching link stays
  unknown under the deadline until the phone proves the recorded bond
  through encryption or signs in as a controller. Only encryption with the
  recorded bond grants media access while Music is active. The board never
  asks for encryption just because an address matches. A second link that
  proves the same bond replaces the first. Repeat the no-app reconnect
  cases under this passive policy before making a Music promise.
- AMS runs on the media link, with or without a session.
- The advertising rules above, with the values from Stage 0.
- Each signed-in recipient gets its own sealed notification. Transfer status
  goes to the session that owns the transfer.
- The maintenance boot stays single-link and owner-only. `connectedYield` is
  false there, Music is stopped, and the bond is kept.
- App: sign in on the link iOS holds (`BLESystemHeldLinkPolicy`); yield with
  `LEASE_RELEASE` where `connectedYield` is true. Watch: connect while the
  phone is connected, claim, and handle `lease_busy` and `owner_busy`.

### Stage 6: production, per board

Music and two links are released on a board after three things pass on that
board: the budgets and the behaviour checks under "Checks before
production", and the production handoff gate below. The 2026-12-23 decision
above lets both standard AMOLED production profiles enable them on `main`
first. It does not pass these checks. 1.75 and 2.06 are separate targets.
E-paper and the 1.75 GNSS variant need their own build and gate decision.

**Production handoff gate**

- **Build.** The exact production image that would be released: Git SHA,
  profile and artifact hashes recorded. Production has no serial
  `BOOT_META`, so the running image is confirmed through the
  owner-authenticated `boot/acceptance` checkpoint. The iPhone and Watch
  apps are the builds that would ship.
- **Evidence.** Times come from the app and Watch logs and a retained
  diagnostics capture. Results from the probe or from a development profile
  do not count here.
- **Cases**, each with a Music-bonded iPhone nearby and Music playing:
  1. Watch-direct ride start with the iPhone unlocked and locked, and with
     the phone app in front, in the background and force-quit. Time from
     Start on the Watch to the first accepted ride update, against H3.
  2. The same with the wrist lowered right after Start.
  3. A brief Watch link loss mid-ride: the ride continues and nothing takes
     it over.
  4. A Watch loss longer than 15 s: the phone does not take the ride, and
     the Watch has it back within H4's time.
  5. Handback: the phone claims, its ride updates are accepted, and Music
     works.
  6. The first yield right after Music pairing, with the release queued
     behind another write.
  7. A track change and a play/pause during every case.
  8. The released apps on this build: a Watch-direct ride with the phone
     yielding by disconnect.
- **Record.** The result goes into that board's hardware gate record and
  into the production candidate PR. Record every failed case.

## What happens to PR 1079

PR #1079 was closed unmerged. The production candidate follows the
two-link implementation on `main`. A passing probe or development build
cannot qualify the production handoff.

The design keeps held-link sign-in, owner-proof takeover, the lost-pairing
message and `ble_link_snapshot`. It replaces `LINK_END` with `SESSION_END`
and drops the silent-reconnect disconnection that would interrupt Music.

## Compatibility and recovery

Three app generations and four firmware generations can meet, because the
update manifest has no minimum app version and an App Store app cannot be
rolled back.

- Apps: *released* (today's App Store pair), *2a* (explicit claims), and
  *two-link* (connected yield, `SESSION_END`, held-link sign-in, bond
  screens, with the matching Watch app).
- Firmware: *v0.3.7* and earlier, *2b one-link*, *two-link*, and a
  *one-link rollback* cut after a two-link release.

| Apps | Firmware | Lease | Watch handoff | Music |
| --- | --- | --- | --- | --- |
| Released | v0.3.7 | Firmware claims at sign-in | Phone disconnects | None |
| Released | 2b one-link | Legacy mode; the reservation applies | Phone disconnects | None |
| Released | Two-link | Legacy mode; the reservation applies | Phone disconnects. The Bicino advertises during the Watch ride; a phone that reconnects is refused ride state | Not offered |
| Released | One-link rollback | As 2b one-link | Phone disconnects | None |
| 2a | v0.3.7 | The app's claims act as renewals | Phone disconnects | None |
| 2a | 2b one-link | Explicit | Phone disconnects (it predates `SESSION_END`) | None |
| 2a | Two-link | Explicit | Phone disconnects | Not offered |
| 2a | One-link rollback | Explicit | Phone disconnects | None |
| Two-link | v0.3.7 | The app's claims act as renewals | Phone disconnects | None |
| Two-link | 2b one-link | Explicit | `SESSION_END`; the Bicino drops the link | None |
| Two-link | Two-link | Explicit | `LEASE_RELEASE`; the phone stays connected. In maintenance: one link, no Watch ride | Yes |
| Two-link | One-link rollback | Explicit | `SESSION_END`; the Bicino drops the link | None; see below |
| Two-link phone, older Watch app | Two-link | Explicit | The phone uses the connected flow only if the Watch's prepare request says it supports it. Otherwise `SESSION_END`; a media link stays and the Watch takes the second slot | Yes |

**One-link fallback and the bond**

- **Maintenance boot of a two-link build.** One link, owner only. Music is
  stopped and `connectedYield` is false. The bond and its state are kept,
  and no security request is sent. Normal mode restores everything.
- **A one-link release after a two-link release.** It is built without
  Music, so it erases the bond at its first start, as v0.3.7 does. The
  stored Music screen is not shown. Each bonded iPhone still holds its own
  bond and fails to connect until the rider forgets the Bicino once; the app
  explains this when iOS reports the lost pairing. That message ships with
  the two-link app, so it is out before any firmware that can create a bond.
- **Back to two links later.** The start-up check finds no keys and stores
  *none*. Music shows that pairing is needed. An iPhone that never forgot
  the Bicino must forget it before it can pair again.

**Order and recovery**

- App releases go out before the firmware that needs them: 2a before 2b,
  and the two-link apps before Stage 6.
- New firmware keeps working with released apps. This is checked on a board
  with the released apps before each firmware release.
- The number of links is a compile-time setting, so a release can be cut
  with one link if two misbehave. A board returns to earlier firmware
  through the app or over USB. Nothing on a server can roll back a flashed
  board or an installed app.

## Tests

Host tests, added with the stage that introduces the behaviour.

**Links and sessions (Stage 1)**

- Link table: admission, generations and handle reuse, role changes, a
  deadline per link.
- A handshake on one link leaves the other link's session alone.
- A frame sealed for the other slot is rejected; sequence windows are
  independent.
- Notifications: one link cannot take a notification and the other link's
  still goes out; an entry for a link generation that has gone is dropped;
  an entry for a replaced session is dropped.
- Transfers: the owner's link is lost and a new owner session on a new link
  generation resumes the transfer within the grace time; grace expiry ends
  it; a Watch sign-in and a Watch disconnect during a transfer leave it
  running.
- Music: a Watch disconnect leaves its state; the media link's disconnect
  resets it.

**Sign-in and lease (Stage 2)**

- A session survives a handshake that starts, fails or is abandoned, on its
  own link and on the other.
- Owner replacement on the same link and from the other link: the old keys
  are rejected, the old lease ends at once, and work queued for the old
  session is dropped.
- Replacement of a stale Watch session by a new proof.
- Deregistration: the receipt reaches the caller although its session has
  ended, and nothing else queued for that session is sent.
- No claim at sign-in, and a sign-in while the lease is busy succeeds.
- A session starts in legacy mode, becomes explicit at a capability request
  with the new client version, and stays legacy after one with an older
  version.
- Explicit mode: a ride-state write without the lease is refused.
- Legacy mode: the first ride-state write claims a free lease, and so does
  a position that carries ride totals. Both are refused while a Watch holds
  or has reserved it. A plain position does not claim.
- Position without a lease: accepted while the lease is free, never claims
  or renews, refused while another controller holds or has reserved it. An
  idle phone sending position does not delay a Watch's claim.
- Reservation: created by a Watch timeout, link loss and replacement, not
  by a release; the Watch reclaims at once; the owner's ordinary claim is
  refused with `lease_reserved`; the handback claim ends it; the handback
  claim does not take a live lease; it expires.
- Settings without the lease. `ride_active` for each operation in the
  table, pairing included. `owner_busy` for a Watch claim on a free lease
  during an owner transfer, and a reserved Watch's claim granted in the same
  state.
- `connectedYield` is false on a one-link build and in maintenance.

**Other stages**

- Sleep rule as a policy test.
- Bond rules, and the retirement state through every step with a restart
  at each one, the cancel path and the start-up check.
- App, with the CoreBluetooth double: claims only for a ride it leads or
  after the Watch's release; the handback claim only from Continue on
  iPhone; an app restart while yielded sends no ride state and no lease
  command; a restored ride whose claim is refused leaves the app yielded;
  no ride-state write before the capability answer; the flow follows the
  two capabilities; `SESSION_END`.
- Watch: `lease_busy`, `owner_busy` and the reconnect after a loss.

## Checks before production

Per board, on a development build first and then as part of Stage 6.

**Budgets**

| Area | Budget |
| --- | --- |
| Watch ride start | H3, measured on this board |
| Watch recovery after a loss | H4, measured on this board |
| Memory with two links, at boot, during a map render and during a map transfer | H5, against this board's one-link baseline |
| Current, two links riding | At most 10% above this board's one-link riding baseline |
| Current, one link plus advertising | At most 5% above this board's one-link idle baseline |
| Map transfer with both links up, hotspot and LAN | Throughput at least 80% of the one-link baseline; no BLE supervision timeout on either link in three transfers |
| Firmware update with both links up before it starts | Completes; the maintenance boot holds one link |

Current follows the battery-life validation procedure, with at least three
traces per state and the connection intervals iOS picks recorded.

**Behaviour**

- Music play/pause during a ride with the Watch as the controller.
- App restart on the held link: takeover, Music not interrupted.
- App force-quit: its lease lapses, the Watch claims, Music stays up.
- An idle phone app in the background sending position: the Watch's claim
  is granted at once.
- Watch ride with a live phone app: yield without a disconnect, settings
  still change from the phone, and each `ride_active` operation is refused
  with its message.
- App restart while yielded: it signs in and stays yielded.
- Watch link loss for more than 15 s mid-ride: the phone does not take the
  ride, and the Watch claims again. The same with the phone app relaunched
  during the loss: the released app, and the two-link app restoring a ride
  it led earlier, whose claim is refused.
- Continue on iPhone inside a reservation: the two-link app takes the ride
  with the handback claim, and the released app waits until it ends.
- Watch gone for longer than the reservation, then Continue on iPhone, with
  the two-link app and with the released app.
- A Watch claim during a map transfer is refused, and the transfer finishes.
- Handback: the phone claims, and Music works.
- A Watch connected first, then the iPhone: Music comes up. The same after
  the media link drops mid-ride.
- Media admission: a link that matches the bond's identity but does not
  encrypt is dropped at the deadline.
- A stranger connecting to the second slot repeatedly: the Watch still
  gets in.
- Without Music: the phone's link drops during a Watch ride and comes
  back while the Watch stays connected.
- The released apps on this firmware: sign-in, a ride, navigation, a
  reconnect in the middle of navigation and of a workout with ride state
  resuming, and a Watch-direct ride with the phone yielding by disconnect.
- A pairing attempt on the other link during the pairing window stores
  nothing.
- Removing Music: guided Forget, bond erased on both sides, then the same
  behaviour as a Bicino that never had Music.
- Removing Music, interrupted at each step by a cancel, an app restart and
  a Bicino restart: the guide resumes at the right step.
- Downgrade to firmware without Music and back: the state reads *none*,
  Music asks for pairing, and the iPhone connects again after Forget. Note
  what iOS does in between.
- Deregister with the media link up, then the old phone nearby.
- The sleep rule: phone nearby with the app force-quit (with and without
  Music), in the background, and during a stop mid-ride.
- Switching to another saved Bicino: the app sends `SESSION_END` first.

## Open decisions

1. **Values from Stage 0.** The advertising interval with one link up, the
   fast window after an unexpected loss, the second-slot deadline and the
   reservation length. The plan says how each is derived; the findings
   document records the values.

   Interim decision (maintainer, 2026-12-23): both standard AMOLED
   production profiles, 1.75-inch and 2.06-inch, keep the provisional values
   in `ble_session_policy.hpp`:

   | Value | Setting |
   | --- | --- |
   | Advertising interval with one link up | 900 to 1100 ms |
   | Fast window | 30 s |
   | Second-slot deadline | 12 s |
   | Watch reservation | 120 s |

   The firmware enforces the deadline through `unauthenticatedLimitMs` in
   `ble_connection_policy.hpp`, which holds the same 12 s.

   These are accepted settings, not measured results. The derivation stays
   open, and each board's Stage 6 checks decide whether a value must change
   before that board's release.
2. **Whether Stage 0 changes the promise.** If S1 to S3 fail, Music works
   only while the app is alive.

## Deferred findings

Each came up in review, or while answering it, and is not settled by this
plan.

| ID | Finding | Why it waits | Where it is picked up |
| --- | --- | --- | --- |
| D1 | Per-board budgets as absolute current and memory values | No baseline exists yet. The budgets are set relative to a one-link baseline until then | Stage 0 baselines; each board at Stage 6 |
| D2 | Bench checks of an interrupted Forget, a downgrade and upgrade, and iOS's reconnects after an erase | They need Stage 4's build. M13 gives the first data on iOS's side | Stage 4; "Checks before production" |
| D3 | A live phone app and the Watch both signed in: connected yield end to end, two notification recipients, a transfer beside a Watch session | The probe has one session path | Stage 5; the production handoff gate |
| D4 | The released app's Continue on iPhone waits out a reservation | It has no handback claim, so the firmware cannot tell a rider's choice from a relaunched app. Protecting the Watch's ride wins | Checked with the released apps; closed when 2a is the oldest app in use |
| D5 | Screen configuration changes during a Watch ride that leave the shown screen alone | It needs a comparison against the shown screen. Refusing all is no worse than today, when the phone is disconnected | After Stage 6, if riders ask |
| D6 | Probe numbers for the 2.06 board | The 2.06 unit is in use by other work, and iOS's behaviour does not depend on the board | Stage 5 and 6 on that board |
| D7 | A reservation that survives a Bicino restart | It would add a stored write on every Watch lapse. After a restart the Watch claims when it reconnects | Revisit if a restart mid-ride proves common |
| D8 | Erasing the bond while the iPhone still uses it | Erasing first breaks the owner's own link. *Retiring* is harmless, and deregistration erases | Not planned |

Cases from the earlier reviews of PR 1079, and where they went:

- A Watch sign-in clears the short reconnect window, leaving mid-ride
  recovery to the 12 s limit. Replaced by a deadline per link, the
  reservation and the fast window; checked by H4 and gate case 4.
- The first release right after Music pairing, queued behind another write.
  Gate case 6.
- Switching to another saved Bicino used a local cancel without `LINK_END`.
  The app sends `SESSION_END` first; it is in the behaviour checks.

## Out of scope

- More than one owner session, or more than one Watch session.
- Bonding without Music.
- Changes to the ownership credential model.
