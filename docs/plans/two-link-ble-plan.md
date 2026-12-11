# Two BLE links, one ride writer (follow-up plan)

Status: direction accepted; revised after a code review on 2026-12-11; not
started. Follow-up to the Music production work in PR 1079.

Decision (maintainer, 2026-12-11): Music stays out of production until this
lands, together with the sleep rule and the bond lifecycle below. Music then
ships on top of it.

Three items are still open for the maintainer; see "Open decisions".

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

- Two session slots: one owner session and one Watch session, each bound to
  its own link.
- A Watch sign-in never touches the owner session. An owner sign-in never
  touches the Watch session.
- A new owner proof replaces the owner session, on the same link (the app
  restarted) or from the other link.
- There is no idle expiry. A stale owner session (the app died on a link iOS
  keeps) holds no lease after 15 s and is replaced when the app signs in
  again. It does not keep the Bicino awake: under either sleep rule in "Open
  decisions", a link counts only while its signed-in controller is still
  being heard from.

**One ride writer: the lease, with new rules**

The exclusive ride lease stays the only arbiter, but three rules in today's
code assume one link and change:

1. **Sign-in never claims the lease and never fails because it is busy.**
   Today an owner sign-in fails when the claim is refused
   (`beginAuthenticatedSession`).
2. **Only `LEASE_CLAIM` takes the lease, for apps that say they claim.**
   Today an owner's first ride write takes a free lease
   (`authorizeRideWrite`), and the iPhone app relies on that: only the Watch
   app sends lease commands. With two links that rule would let a connected
   phone take the ride from a Watch whose link dropped for more than 15 s.
   The rule stays only for owner sessions whose declared client version
   predates explicit claims. Those apps have no Music and yield by
   disconnecting, so they are never connected during a Watch ride.
3. **The lease gates ride state only:** navigation, route, GPS, workout and
   ride automation. Settings, screen configuration, maps, transfers, firmware
   and ownership commands need the owner session and no lease. Today the
   lease also gates settings, so a phone could not change a setting during a
   Watch ride.

The lease ends on `LEASE_RELEASE`, when its session or link ends, or after
15 s without activity from its holder.

**Who claims**

- The phone app claims when it controls the ride. While it has yielded to the
  Watch, it stays connected and signed in, sends no ride writes and does not
  claim.
- The Watch claims at the start of a Watch-direct ride and again after a link
  loss.
- A live phone app still has to agree to yield: the existing prepare and
  release requests over WatchConnectivity stay, without the disconnect.
- The Watch needs no cooperation when the phone app is dead or the phone is
  away: that lease lapses in 15 s.

**Ending a session: `SESSION_END`**

A protected command that ends the caller's session and its lease. The Bicino
then drops the link unless it is the media link. It replaces PR 1079's
`LINK_END`. PR 1079's drop of silent reconnects is not carried over: in this
model the bonded iPhone's link is wanted, and dropping it would stop Music.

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
- A second link that neither signs in nor encrypts with the bond is dropped
  at a short deadline, set from Stage 0 for the slowest legitimate client.
  The iPhone app writes its first message about 1.2 s after connecting; the
  Watch has not been measured. This limits how long a stranger can hold the
  slot. The 120 s pairing window applies only to an unclaimed
  Bicino, which has one link.

## Stages

Each stage is its own pull request and can ship alone. Stages 1 to 4 keep
one link.

### Stage 0: probe (throwaway build, not merged)

A development build with the limit raised to 2 and no session changes. It
measures:

1. Bicino boot beside the bonded iPhone with Bicino Dev force-quit: does iOS
   connect, and how fast?
2. On that link, does a security request from the Bicino produce encryption
   with the stored bond, and do track updates and play/pause work?
3. Left alone, how long does iOS keep the link, and at what connection
   interval? What happens after walking out of range and back?
4. After iOS stops reconnecting, what brings it back?
5. With the iPhone on one slot, does the Watch connect on the other? Time to
   connect at each candidate advertising interval. The same with the Watch
   first.
6. Time from connect to the first sign-in write, for the Watch (app in front,
   and wrist down or in the background) and for the iPhone app (in front, and
   relaunched in the background). The second-slot deadline is set from the
   slowest of these, with margin.
7. Current draw: one link plus advertising at each interval, and two links.
8. Free notification buffers and heap with two links
   (`CONFIG_BT_NIMBLE_MSYS_1_BLOCK_COUNT` is 12).
9. What a security request does on an iPhone that has forgotten the Bicino.

If 1 to 3 fail, Music works only while the app is alive. The model still
holds, but "Music without the app" is not promised. If 5 fails, stop and
rethink.

### Stage 1: split link and session state, still one link

No protocol change and no intended behaviour change.

- **Two session slots in `DeviceOwnership`.** Today it has one set of write
  and notify keys, sequence counters, role, controller ID, session ID and
  pending handshake values, and every sign-in begins by ending the current
  session. Each slot gets its own copy and is bound to a link. A sign-in
  clears only its own slot.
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
- **Notifications carry their recipient.** They are already sent to one
  connection handle (`ble_gatts_notify_custom`) and sealed with one session's
  notify key. Queue entries get the link generation, and an entry for a link
  that has gone is dropped.
- Disconnect cleanup runs for the entry whose handle and generation match
  the event. PR 1079's `ble_link_snapshot` and its test are the starting
  point.

### Stage 2: lease, channel and session-end rules (BLE contract change)

Two parts, in this order.

**2a, app first.** The iPhone app sends `LEASE_CLAIM` after sign-in and
whenever it takes the ride, keeps the lease alive, handles a refused claim,
and declares a client version that says so. Released firmware already
accepts lease commands from an owner session, so this app works with it. It
goes out in an App Store release before any firmware with 2b.

**2b, firmware, with the matching app, Watch, tests and
`docs/ble-protocol.md`.**

- The three lease rules above. Sessions from older clients keep the claim on
  their first ride write.
- `SESSION_END`.
- A capability the app and Watch can read before acting, saying whether the
  firmware keeps the phone connected during a Watch ride.
- The app's yielded-but-connected state: no ride writes, no claim, settings
  still work.
- Same-link owner takeover with owner proof, from PR 1079.

### Stage 3: sleep rule

Independent of the rest; can land at any point. See "Open decisions" for the
proposed rule. Today `processDisconnectedShutdown()` counts down only while
no link exists, so a link iOS holds would keep a parked Bicino awake.

### Stage 4: bond lifecycle (profiles with Music)

- **One bond: the owner's iPhone.** The store holds three today, and
  `hasBond` accepts any of them. Keep one, record its identity with the owner
  record, and replace it on a new pairing.
- **The pairing window belongs to one link.** `allowBonding` is a global
  switch. A bond is kept only if its pairing completed on the link whose
  owner session asked for it. Any other is deleted and its link dropped.
- **Security requests only while Music is configured**, and only for the
  recorded identity.
- **No silent re-pairing.** If the iPhone has forgotten the Bicino, an
  encryption attempt must not turn into a new pairing outside a window the
  rider opened. The Music screen shows that pairing is needed.
- **The Bicino reports its bond state** (none, stored, encrypted on this
  link) in a status the app reads. CoreBluetooth does not expose it.
- **Removing Music removes the bond**, in this order, because the app cannot
  remove an iOS bond and a Bicino that erases first leaves the iPhone failing
  every connection:
  1. The app shows how to forget the Bicino in Bluetooth settings.
  2. The Bicino reports that the link is no longer encrypted with the bond.
  3. The app sends a protected erase command. The Bicino refuses it while the
     link is still encrypted with that bond.
- **Deregistration erases the bond at once.** It cannot wait. The app then
  shows the Forget step. A phone that keeps its bond fails to connect and
  gets the existing lost-pairing message.
- A rider who never sets up Music stays as before Music: bonding is off and
  a pairing stores nothing.

### Stage 5: two links, development profiles only

Behind a compile-time switch, as Music was.

- Admit the second link under the model above.
- **Media admission.** A matching identity address is not proof: it is
  resolved before encryption and can be replayed. When a link's identity
  matches the recorded bond and Music is configured, the Bicino asks for
  encryption at once. The link becomes media only when encryption with the
  stored bond succeeds. Until then it is unknown, under the deadline. A
  second link that encrypts with the same bond replaces the first.
- AMS runs on the media link, with or without a session.
- The advertising rules above.
- Each signed-in recipient gets its own sealed notification. Transfer status
  goes to the session that owns the transfer.
- Transfers bind to the owner session's link generation. The link-grace
  window applies to that link only.
- The maintenance boot stays single-link and owner-only.
- App: sign in on the link iOS holds (`BLESystemHeldLinkPolicy`); yield with
  `LEASE_RELEASE`. Watch: connect while the phone is connected, claim, and
  handle a refused claim.

### Stage 6: production, per board

Music and two links are enabled for production after the checks below pass
on that board. 1.75 and 2.06 are separate targets. E-paper and the 1.75 GNSS
variant need their own build and gate decision.

## What happens to PR 1079

It does not merge as it is. From it:

- Carried over: the held-link sign-in in the app, the same-link takeover
  with owner proof, the lost-pairing message, `ble_link_snapshot`, and
  enabling Music in production profiles (Stage 6).
- Replaced: `LINK_END` by `SESSION_END`.
- Dropped: the silent-reconnect drop after `LINK_END`.

## Compatibility and recovery

- Released production firmware (v0.3.7) has one link and no bonds. The app
  and Watch keep today's flow for it: the phone yields by disconnecting,
  which works without a bond. They choose the flow from the Stage 2
  capability.
- App releases go out before the firmware that needs them: explicit claims
  (2a) before 2b, and two-link support before Stage 6.
- Released app versions can still install any published firmware: the update
  manifest has no minimum app version, and an app already released could not
  honour one. So new firmware keeps working with them. They have no Music and
  no bond, they yield by disconnecting, and their sessions keep the claim on
  the first ride write. A flashed board cannot be rolled back from a server,
  so this is checked on a board with the released app before each firmware
  release.
- The number of links is a compile-time setting, so a release can be cut
  with one link if two misbehave. A board returns to earlier firmware
  through the app or over USB.
- A board that goes back to firmware without Music erases its bond. Each
  bonded iPhone must forget the Bicino once; the app explains this when iOS
  reports the lost pairing.

## Tests

Host tests, added with the stage that introduces the behaviour:

- Link table: admission, generations and handle reuse, role changes, a
  deadline per link.
- Ownership with two slots: a Watch sign-in keeps the owner session, owner
  takeover, a frame sealed for the other slot is rejected, sequence windows
  are independent.
- Lease: no claim at sign-in, no implicit reclaim, settings without the
  lease, a refused claim while a live holder renews, lapse and re-claim after
  a Watch link loss.
- Sleep rule and bond rules as policy tests.
- App: the CoreBluetooth double for yielded-but-connected, `SESSION_END`
  and the capability. Watch: a refused claim and the reconnect.

## Checks before production

Per board:

- **Memory.** Heap, DMA headroom and free notification buffers with two links
  at boot, during a map render and during a map transfer.
- **Power.** Average current in three states: one link, one link plus
  advertising, two links. Use the battery-life validation procedure, and
  record the connection intervals iOS picks.
- **Wi-Fi coexistence.** Map transfer over the Bicino's hotspot and over LAN,
  and a firmware update, each with both links up. Watch for BLE supervision
  timeouts (the `-1005` transfer deaths) and for throughput.
- **Behaviour.**
  - Music play/pause during a ride with the Watch as the controller.
  - App restart on the held link: takeover, Music not interrupted.
  - App force-quit: its lease lapses, the Watch claims, Music stays up.
  - Watch ride with a live phone app: yield without a disconnect, settings
    still change from the phone.
  - Time from starting the Watch ride to the first accepted ride update,
    with the iPhone unlocked and locked.
  - Watch link loss for more than 15 s mid-ride: the phone does not take the
    ride, and the Watch claims again.
  - Handback: the phone claims, and Music works.
  - A Watch connected first, then the iPhone: Music comes up. The same after
    the media link drops mid-ride.
  - Media admission: a link that matches the bond's identity but does not
    encrypt is dropped at the deadline.
  - A stranger connecting to the second slot repeatedly: the Watch still
    gets in.
  - Without Music: the phone's link drops during a Watch ride and comes
    back while the Watch stays connected.
  - The released app on this firmware: sign-in, a ride, navigation, and a
    Watch-direct ride with the phone yielding by disconnect.
  - A pairing attempt on the other link during the pairing window stores
    nothing.
  - Removing Music: guided Forget, bond erased on both sides, then the same
    behaviour as a Bicino that never had Music.
  - Deregister with the media link up, then the old phone nearby.
  - The sleep rule: phone nearby with the app force-quit (with and without
    Music), in the background, and during a stop mid-ride.
  - Switching to another saved Bicino.

## Open decisions

1. **The sleep rule (maintainer).** It changes behaviour for every rider,
   not only with Music. Proposed: the Bicino sleeps after the configured
   time without *use*, whatever is connected. Use is any of:
   - a ride, workout, navigation, transfer, firmware update or pairing in
     progress;
   - a ride, navigation or settings message from a signed-in controller
     (keep-alive messages don't count);
   - the rider touching the screen or a button;
   - movement (GNSS, or speed from the phone's GPS).

   The fallback keeps today's rule with one change: a link holds the board
   awake only while its signed-in controller has sent a message within the
   configured time, or while a ride, navigation or transfer is in progress.
   A media-only link, or a link whose session has gone quiet, does not. This
   covers a force-quit app on a link iOS keeps. A board beside a phone with a
   live app in the background stays awake, as today. The app cannot wake a
   sleeping board either way.
2. **Advertising interval with one link up, and the second-slot deadline.**
   Set from Stage 0.
3. **Whether Stage 0 changes the promise.** If iOS will not hold a link
   without the app, Music works only while the app is alive.

## Out of scope

- More than one owner session, or more than one Watch session.
- Bonding without Music.
- Changes to the ownership credential model.
