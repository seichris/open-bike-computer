# Two BLE links, one ride writer (follow-up plan)

Status: accepted, not started. Follow-up to the Music production work in
PR 1079, which keeps the firmware's single BLE connection and works around it.
Implement this in its own change. Do not add it to PR 1079 or to its
stale-deadline fix.

Decision (maintainer, 2026-12-11): Music stays out of production (PR 1079 on
hold) until this lands, together with "Auto-sleep follows the app" and
"Removing Music removes the bond" below. Music then ships on top of it.

## Why

The firmware allows one BLE connection (`CONFIG_BT_NIMBLE_MAX_CONNECTIONS=1`,
enforced by an `#error` in `ble_navigation.cpp`). Music needs the iPhone
bonded with the Bicino, so iOS treats the Bicino as its own accessory:

- iOS keeps the link after Bicino Dev closes or lets go, and the Bicino keeps
  using it for the Apple Media Service (AMS).
- After the Bicino ends a link, iOS reconnects on its own within about a
  second and sends nothing. On iOS 26 it gave up after four tries. PR 1079
  drops those silent reconnects for a minute after `LINK_END`, which cut the
  time until the Bicino was free and advertising to about 14 s in one run on
  the 1.75 board. Watch readiness and the retry pattern on other runs have not
  been measured.

Each workaround (held-link takeover with owner proof, `LINK_END`, the
released-peer drop) treats one slot as shared by two owners: iOS's Music link
and the app or Watch control session. Two physical links remove that
conflict. The Music link can stay up the whole ride, and the control slot
stays free for the app or the Watch.

## Target model

- **Up to two physical links.** Raise the NimBLE limit to 2 and replace the
  `#error` with the invariants below.
- **The bonded iPhone has one link.** CoreBluetooth keeps one LE link per
  peripheral, and Bicino Dev's `connect` attaches to the system's existing
  link. So on the bonded iPhone, the Music link and Bicino Dev's control
  session are the same physical link. The second slot is for the Watch, or
  for another phone.
- **Roles per link.** A link starts as *unknown*, under the normal sign-in
  deadline. It becomes *media* only once it is encrypted with the stored
  owner bond. It gains a *session* when it signs in. A link can be both.
- **Sessions.** At most one owner session and one scoped-Watch session, each
  on its own link. A new owner proof takes over the owner session, as in
  PR 1079: on the same link it replaces the session, and on the other link
  it ends the old one. A Watch sign-in never ends the owner session. Both can
  be signed in at once.
- **One ride writer.** The existing exclusive ride lease (`LEASE_CLAIM`,
  `LEASE_RENEW`, `LEASE_HEARTBEAT`, `LEASE_RELEASE`; 15 s) is the only thing
  that decides who writes ride state. A signed-in controller without the
  lease can read but not write ride state. Don't add a second arbitration
  mechanism. Keep owner-only commands (settings, maps, firmware) owner-only,
  whichever link carries them.
- **Advertise while a slot is free, and keep room for Music.** Advertise
  whenever fewer than two links exist. If one link is up and it isn't the
  media peer, keep advertising so the bonded iPhone can come back. Without
  this, a Watch that connected first (after a Bicino boot, or after the media
  link dropped mid-ride) would keep Music off for the rest of the ride. A
  second unknown link that neither encrypts with the bond nor signs in is
  dropped at the normal deadline. Accept-list advertising for the bonded
  identity, once one slot is taken, is an option to evaluate; it needs
  controller privacy (IRK resolution) for the iPhone's resolvable address.

## Firmware work

1. **Per-link state.** Replace the single `activeConnHandle`,
   `radioConnectionHandle` and the `ble_link_snapshot::Registry` record with a
   two-entry table. Each entry has a handle, a generation, a peer identity
   address, its security state, a role (unknown, media, with or without a
   session) and its own sign-in window. Every GATT callback looks up the
   entry by the connection handle in its `ble_gap_conn_desc`, never by a
   global "current" link. Disconnect cleanup runs for the entry whose handle
   *and* generation match the event, so a late event for a reused handle
   cannot tear down its successor. PR 1079's stale-deadline fix and
   `test_ble_link_snapshot.cpp` are the starting point.
2. **Admitting the media peer.** A matching identity address alone is not
   proof: NimBLE resolves it before encryption, and a resolvable private
   address can be replayed. So:
   - When a link's identity matches the owner's Music bond, the Bicino starts
     encryption at once (`ble_gap_security_initiate`).
   - The link gets the media role only when `BLE_GAP_EVENT_ENC_CHANGE`
     succeeds with the stored bond: bonded and encrypted.
   - Until then it stays unknown, under the normal deadline.
   - A failed encryption leaves it unknown. The Bicino records the lost bond
     for the app to explain, as `BLEBondLossPolicy` does today.

   AMS runs on the media link only. That link is exempt from the sign-in
   deadline while it is media. A second link that encrypts with the same
   bond replaces the first; there is only one.
3. **Control admission.** Any link that isn't media must sign in within the
   existing deadline (12 s, or 120 s while pairing). The session rules are in
   the target model: one owner session and one Watch session. An owner proof
   on the other link takes over the owner session; that old link is
   disconnected unless it is the media link.
4. **Stale phone session.** When Bicino Dev's process ends, its owner session
   stays signed in on the media link, and iOS sends nothing. Two things end
   it, neither of which disconnects the media link:
   - Bicino Dev restarts and signs in again on the same link: the PR 1079
     owner-proof takeover, kept. On the bonded iPhone this is the only path,
     because there is no second link from it.
   - Idle expiry: an owner session with no protected command, heartbeat or
     ride write for a set time (to be chosen, longer than the 15 s lease and
     than iOS's background gaps) is cleared. Its lease has already lapsed by
     then.
5. **Watch without iPhone cooperation.** The Watch connects to the free slot
   and signs in with its scoped credential. That works even when the
   iPhone's owner session is stale or Bicino Dev is closed, because a Watch
   sign-in does not need the owner session to end. It then sends
   `LEASE_CLAIM`. If a live iPhone holds the lease, the claim is refused
   until the iPhone releases it or it lapses (15 s without renewal). A stale
   session has stopped renewing, so its lease lapses on its own. `LINK_END`,
   the released-peer drop and the app's yield remain optional fast paths.
   Watch-direct rides must not depend on them.
6. **Notifications.** Ride and status notifications go to each signed-in
   link that is subscribed and allowed to see them. Transfer status goes to
   the session that owns the transfer. AMS traffic stays on the media link.
   The subscription bookkeeping (`rideNotificationSubscriptions`, CCCD state)
   is global today; make it per entry.
7. **Transfers and maintenance.** Map, diagnostics and firmware transfers bind
   to the owner session's link generation. The transfer link-grace window
   applies to that link only. The maintenance boot stays single-link unless
   there is a reason to change it.

8. **Auto-sleep follows the app, not the radio link.** "Disconnected Sleep
   After" (`processDisconnectedShutdown()` in `main.cpp`) counts down only
   while `bleNavServer.isConnected()` is false, so any physical link keeps the
   Bicino awake. With a Music bond, iOS keeps or retakes the link even when
   Bicino Dev isn't running. A Bicino parked near the phone could then never
   sleep (not yet measured). Count the timeout from the last signed-in
   control session or ride-lease activity instead. A bonded media link alone
   must not hold the Bicino awake. This also changes the behaviour without
   Music: today a backgrounded app that holds the link keeps the Bicino
   awake too. Decide what an idle signed-in app should count as (for example
   no ride and no transfer), and keep the GNSS motion hold.
9. **Removing Music removes the bond.** Today, removing the Music screen only
   stops the media client (`apple_media::setWanted(false)`). The bond stays
   on both sides, so the link behaviour stays with none of the benefit.
   Erasing the Bicino's bond alone leaves the iPhone failing every connection
   with `peerRemovedPairingInformation`, and the app cannot remove an iOS
   bond. So the order is:
   1. When the rider removes Music, the app shows how to forget the Bicino in
      Bluetooth settings.
   2. The app waits until the link comes back unencrypted.
   3. The app sends a protected command, and the Bicino deletes the owner's
      bond.
   Deregistration erases the bond the same way. A rider who never sets up
   Music stays as before Music: bonding is off, and pairing stores nothing.

## iOS and Watch work

- Bicino Dev on the bonded iPhone: sign in on the link iOS holds
  (`BLESystemHeldLinkPolicy`, already in PR 1079). That is its only path.
  Send `LEASE_RELEASE`, not `LINK_END`, when handing the ride to the Watch,
  so Music stays up. `LINK_END` stays for Disconnect and for switching
  Bicinos.
- Another phone (not bonded) uses the free slot like the Watch.
- Watch: stop treating "Bicino not advertising" as "busy" when the phone holds
  only the media link.
- Update `docs/ble-protocol.md`, `BLEManager.swift`, `NavigationProtocol.swift`
  and the Swift and host tests in the same change (BLE contract rule).

## Checks before production

Per board (1.75 and 2.06 are separate qualification targets; e-paper and the
1.75 GNSS variant need their own build and gate decision):

- **Memory.** Measure the controller and host memory for the second connection
  (ACL buffers, GATT client state for AMS, the per-link table) against
  internal RAM and DMA headroom at boot, during a map render, and during a map
  transfer. Use the `Device transfer resources` samples and the firmware size
  evidence from CI.
- **Power.** Measure average current with a media link plus a control link,
  against today's single link, using the battery-life validation procedure.
  Check the connection intervals the iPhone picks for each link.
- **Wi-Fi coexistence.** Map transfer over the Bicino's hotspot and over LAN,
  and a firmware update, each with both links up. Watch for BLE supervision
  timeouts (the `-1005` transfer deaths) and for transfer throughput.
- **Behaviour.**
  - Music play/pause during a ride with the Watch as the controller.
  - App restart while the media link is held: takeover on the same link,
    Music not interrupted.
  - A stale owner session on the media link (app force-quit): idle expiry
    clears it, and the media link stays up.
  - Media admission: a link whose identity matches the bond but doesn't
    encrypt stays unknown and is dropped at the deadline.
  - A Watch connected first, then the iPhone: Music comes up on the second
    slot. The same check with the media link dropped mid-ride.
  - Watch acquisition with the iPhone app closed, phone unlocked and locked.
  - Time from starting the Watch ride to the first accepted ride update.
  - Brief Watch link loss mid-ride, then recovery.
  - iPhone sign-in and Music after handback.
  - Switching to another saved Bicino.
  - Deregister with the media link up.
  - Auto-sleep with the phone nearby: app force-quit, app in the background,
    Music screen on and removed. Compare with firmware before Music.
  - Removing the Music screen: guided Forget, bond erased on both sides, then
    the same behaviour as a Bicino that never had Music.

## Out of scope

- More than one owner session, or more than one Watch session.
- Bonding without Music (bonding stays tied to the Music screen).
- Changes to the ownership credential model.
