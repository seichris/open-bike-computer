# Two BLE links, one control session (follow-up plan)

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

- **Up to two physical links.** One can be the bonded media peer (the iPhone
  that AMS uses). The other, or the first when no media peer is connected, is
  the control link. Raise the NimBLE limit to 2 and replace the `#error` with
  the new invariant.
- **One authenticated control session.** Only one link at a time carries an
  owner or scoped-Watch session (`DeviceOwnership`). The existing session,
  replay and takeover rules apply to that link only.
- **One ride writer.** Use the existing exclusive ride lease (`LEASE_CLAIM`,
  `LEASE_RENEW`, `LEASE_HEARTBEAT`, `LEASE_RELEASE`; 15 s) to decide which
  controller writes ride state. Don't add a second arbitration mechanism.
- **Advertise while a control slot is free.** Advertising stops only when both
  links are in use, or when the one link in use is an unbonded control
  client. A connected media peer with no control session must not keep the
  Bicino hidden.

## Firmware work

1. **Per-link state.** Replace the single `activeConnHandle`,
   `radioConnectionHandle` and the `ble_link_snapshot::Registry` record with a
   two-entry table. Each entry has a handle, a generation, a peer identity
   address, a bonded flag, a role (unknown, media, control) and its own
   unauthenticated window. Every GATT callback looks up the entry by the
   connection handle in its `ble_gap_conn_desc`, never by a global "current"
   link. Disconnect cleanup runs for the entry whose handle *and* generation
   match the event, so a late event for a reused handle cannot tear down its
   successor. PR 1079's stale-deadline fix and `test_ble_link_snapshot.cpp`
   are the starting point.
2. **Admitting the media peer.** A bonded peer whose identity address matches
   the owner's Music bond is admitted as the media peer. AMS runs on that
   entry only. It does not need a control session and is exempt from the
   unauthenticated deadline while it is the media peer. A second bonded link
   from the same identity is refused. A media peer that later signs in
   (Bicino Dev on that iPhone) becomes the control link too, on the same
   physical link.
3. **Control admission.** An unbonded or second link must sign in within the
   existing deadline (12 s, or 120 s while pairing). Only one link can be
   signed in. A new owner proof on the other link takes over the session,
   using the same rules as the held-link takeover in PR 1079. The old link
   loses the session; it is disconnected unless it is the media peer.
4. **Stale phone session recovery.** When Bicino Dev restarts while iOS holds
   the media link, the app signs in again on that link (as it does now) or
   opens the control link. Either path must end the stale session, release
   its ride lease, and must not disconnect the media link.
5. **Watch without iPhone cooperation.** The Watch connects to the free control
   slot even when the iPhone app is closed or unresponsive and the media link
   is up. The ride lease decides who writes. Once the old controller's lease
   expires, the Watch can claim it. `LINK_END`, the released-peer drop and the
   app's yield remain as optional fast paths. Watch-direct rides must not
   depend on them.
6. **Notifications.** Ride, status and transfer notifications go to the
   control link only. AMS traffic stays on the media link. Check the
   subscription bookkeeping (`rideNotificationSubscriptions`, CCCD state),
   which is global today, per entry.
7. **Transfers and maintenance.** Map, diagnostics and firmware transfers bind
   to the control session's link generation. The transfer link-grace window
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

- Bicino Dev: prefer the control slot when the Bicino advertises, even with a
  held media link; keep the held-link sign-in as a fallback. `LINK_END` stays
  as the explicit release.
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
  - App restart while the media link is held.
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

- More than one simultaneous control session.
- Bonding without Music (bonding stays tied to the Music screen).
- Changes to the ownership credential model.
