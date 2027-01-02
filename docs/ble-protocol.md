# BLE Protocol

Remote-debug renderer metrics may additionally expose schema-1 `deliveryTiming`
records; see [delivery-stage timing](renderer-benchmark.md#completed-results-and-delivery-stage-timing).
These payload-free, device-clock diagnostic fields do not change BLE framing,
authentication, UUIDs, capability negotiation, or ATT/application-ACK semantics.
Ordinary and production profiles omit them; clients must accept their absence.

The ESP32 advertises BLE service UUID
`9D7B3F30-3F6A-4D1C-9F6D-1FBF0E8B1800` under its user-assigned device name.
An unregistered device uses `Bicino XXYY`, where `XXYY` is derived from
its stable hardware-derived device ID. Earlier firmware used
`BikeComputer XXYY`; the app shows that name as `Bicino XXYY` too. Devices are
found by the service UUID, never by name.

The advertisement carries an eight-byte manufacturer payload:

```text
FF FF | ProtocolVersion: UInt8 | Flags: UInt8 | DeviceID suffix: 4 bytes
```

Protocol version is currently `2`; flag bit `0` means the device already has an
owner and the remaining flag bits are reserved. The suffix lets the app and
device show the same short identifier when
several Bike Computers are nearby without advertising the complete identity.

All navigation/map writes require the authenticated session established through
the auth characteristic. The iOS app completes auth before it marks the device as
navigation-ready.

## Characteristics

| UUID | Direction | Format | Purpose |
| --- | --- | --- | --- |
| `2A6E` | bidirectional | Navigation text plus framed control packets | Current maneuver for the instruction view and device-originated destination requests. |
| `9D7B3F30-3F6A-4D1C-9F6D-1FBF0E8B1002` | bidirectional | UTF-8 auth messages | Local pairing/auth handshake. |
| `2A6F` | iOS -> ESP32 | Binary route geometry | Upcoming route polyline for the device map view. |
| `2A72` | iOS -> ESP32 | Binary GPS position | Current device position and heading for the map view. |
| `2A73` | iOS -> ESP32 | Binary setting packet | Runtime map-renderer, device-screen, and phone-status values. |
| `9D7B3F30-3F6A-4D1C-9F6D-1FBF0E8B1003` | iOS/Watch -> ESP32 | Fixed 16-byte core/extended/Watch-motion or 28-byte origin workout frame | Watch-owned workout state, optional live metrics/provenance, and capability-gated raw Watch GPS motion evidence. |
| `9D7B3F30-3F6A-4D1C-9F6D-1FBF0E8B1004` | bidirectional | Fixed 52-byte `RAUT` v2 frame | Internal, feature-gated ride-detection decisions, configuration, prompt responses, cancellations, acknowledgements, confirmations, and resynchronization. |
| `9D7B3F30-3F6A-4D1C-9F6D-1FBF0E8B1005` | bidirectional | Chunked binary screen-configuration document | Owner-only atomic read/write of ordered, duplicate-capable screen instances and per-instance settings. |

`DistanceMeters` is an unsigned 16-bit decimal value (`0...65535`). The iOS
sender saturates larger maneuver distances at `65535` instead of allowing the
firmware field to wrap.

The letters the firmware's fonts hold are its letter set, reported in CAP2
record 7 (see [Device language](#device-language)): `0` ASCII with the degree
sign and the bullet, `1` Western European (adds `¡ « » ¿`, U+00C0-U+00FF and
`Œ œ Ÿ`), `2` Central European (adds U+0100-U+017F, `Ș ș Ț ț`, the en and em
dash and the typographic quotes). iOS and the Watch spell every text they send
for the Bicino's screen to that set before they cut it to its byte limit: the
two parts of the maneuver instruction (120 bytes each), the favorite labels
(64 bytes). A letter in the set stays as written ("Rua António" and "Straße"
with set `1`); any other is spelled: Latin letters lose their marks ("Rua
Antonio", "Strasse" with set `0`), Cyrillic is spelled the way English texts
write Russian ("Тверская улица" becomes "Tverskaya ulitsa", "Пушкинъ"
"Pushkin"), other scripts are spelled in Latin letters with the system's
transliteration, and a character with no spelling, such as an emoji, is left
out. The Cyrillic table knows no languages: a Ukrainian "и" or "г" comes out as
the Russian letter does. A name written in Han characters is spelled as
Chinese is read, in Japan too. A device that reports no letter set has the
ASCII set. The phone's own screens and spoken directions keep the text as it
was.

### Navigation instruction

The maneuver packet on `2A6E` is `IconID|DistanceMeters|Action`, followed by the
separator byte `0x1F` and the street when the turn names one:

```text
2|120|Links abbiegen<0x1F>Kurfürstendamm
1|0|Arrive at Alexanderplatz
1|50|At the roundabout, take the second exit<0x1F>Ring Road
```

Both parts hold at most 120 bytes of UTF-8 each (`maximum_instruction_part_bytes`),
cut between whole characters. A packet without the separator is an action
with an empty street, drawn whole: arrivals and unnamed roundabouts use that
form, and so does a client from before the two parts. The firmware ends a
part at any other control byte and never draws the separator. The idle packet
`1|0|Navigation idle` is unchanged.

The phone and Watch write the action from structured turn data using the
active language in TLV 7. Only names are transliterated. Wording from the
templates, including Chinese, has its own glyphs on the device. The street
travels separately, so the device never has to find an English preposition.

A packet is at most 256 bytes (the two parts, the separator and the prefix);
the characteristic takes 512. iOS writes it with response, which CoreBluetooth
carries as a long write when it exceeds the ATT MTU, so its limit is the
negotiated write length less the 22-byte protected frame (about 490 bytes).
The action takes priority. The encoder drops optional sign text and shortens
names before cutting a maneuver. It omits the separator if no complete street
character fits. The Watch also reserves room for the
application envelope. Firmware without the device language reads a one-part
packet of up to 63 bytes. The app keeps no writer for it: iOS sends such
firmware no turns and asks for the firmware update, and the Watch sends it
only the navigation clear.

On the Bicino's Navigation screen the instruction (the action, and the street
on its own line below it) sits above the distance and the arrow, which keep their place and size. It is drawn in the largest of four
font sizes (Montserrat 48, 38, 32 and 24) whose wrapped text ends above the
distance, and is centred in the space between y 72 and the distance, so a
one-line instruction sits just above the distance rather than at the top. On
the round 1.75-inch panel every line must also lie inside the circle, so a
wide first line is wrapped narrower or drawn smaller; lower down the circle is
wider, so a short centred instruction keeps a larger size. An instruction too
long for the smallest size starts at the top and is cut after its last whole
line.

Map + Navigation shows the arrow and the distance across the bottom of the
map, with a line above them naming the street: the street part, or the whole
action when the packet has none, without a full stop at the end. `Turn
left<0x1F>Kurfürstendamm` shows "Kurfürstendamm" and "Continue on Unter den
Linden" shows all of it. The line
is centred halfway between the overlay's top edge and the top of the arrow as
it is turned, so there is black above it. It is drawn in the larger of two
fonts that shows it whole on one line (Montserrat 32 and 24 at the largest
size), else cut in the smaller one and ended with "...". On the round 1.75-inch
panel the line is as wide as the circle at its height. The line grows the
overlay upward, so the arrow and the distance keep their place and the rider's
marker in the middle of the map stays clear. Each Map + Navigation screen has a
Show Street Name setting (on by default; the 20th byte of its profile in the
screen document, below). Turned off, the overlay has no street line and its
height without it, so more of the map shows.

Each Map + Navigation screen also has a Turn Panel Size from 1 to 6 (the 21st
byte of its profile; 5 by default). Size 6 is the overlay described above, a
third of the screen high plus the street line. Smaller sizes shrink the black
area, the arrow and the fonts together, towards the middle of the screen.
Size 5 is the default because at size 6 the panel with the street line covers
the bottom of the rider's arrow while it moves (on the 1.75-inch screen the
arrow reaches row 306 and that panel begins at row 279; at size 5 it begins at
row 312):

| Size | Height and arrow | Distance font | Street fonts |
|---|---|---|---|
| 1 | 40% | Montserrat 16 | 14, else 12 |
| 2 | 48% | Montserrat 18 | 16, else 14 |
| 3 | 58% | Montserrat 24 | 18, else 16 |
| 4 | 70% | Montserrat 32 | 24, else 18 |
| 5 | 84% | Montserrat 38 | 24, else 18 |
| 6 | 100% | Montserrat 48 | 32, else 24 |

If iOS has cached an older GATT table and does not discover `2A6F`, `2A72`,
`2A73`, or the workout characteristic, the app falls back to framed binary
writes over authenticated `2A6E`. Current firmware exposes acknowledged and
unacknowledged workout writes, and iOS prefers the acknowledged native route.
For earlier firmware whose workout characteristic is unacknowledged, iOS uses
acknowledged `WTLM` whenever `2A6E` supports responses. Native
write-without-response remains the compatibility route when the command
transport is also unacknowledged.
Fallback frame prefixes:

| Prefix | Payload |
| --- | --- |
| `MAPR` | route geometry packet |
| `GPSP` | GPS position packet |
| `MSET` | map setting packet |
| `WTLM` | one fixed 16-byte core/extended/Watch-motion or 28-byte origin workout frame; prefix plus payload is exactly 20 or 32 plaintext bytes before the protected session envelope described below |
| `RAUT` | one fixed 52-byte ride-automation frame; prefix plus payload is exactly 56 plaintext bytes before ownership-v2 protection |

## Device ownership and authentication

Every ownership-capable ESP32 derives its stable 128-bit device ID as the first
16 bytes of `SHA-256("BikeComputer device ID v2" || eFuseBaseMAC)` and caches it
in NVS. A missing/corrupt cached ID is recreated only when no owner artifacts
exist; otherwise firmware remains physically recoverable but fail-locked rather
than binding an existing credential to a new identity. The iOS installation
similarly creates a random 128-bit
owner ID and stores it in the Keychain. iOS may register multiple Bike
Computers, but maintains one current BLE connection at a time. Automatic
reconnect targets only the current device; changing devices is explicit in
Settings.

### Initial registration

Registration is allowed only while the device is unclaimed. The two sides use
ephemeral P-256 ECDH, HKDF-SHA256, and a comparison code shown independently on
the iPhone and Bike Computer. The derived 256-bit owner key is never sent over
BLE.

All binary fields below are lowercase hex. `AppPublicKey` and
`DevicePublicKey` are 65-byte uncompressed X9.63 P-256 keys.

1. iOS writes `INFO` after the user selects the nearby Bike Computer and taps
   Continue. No device-button press is required yet.
2. ESP32 notifies
   `DEVICE|2|<DeviceID>|<Claimed 0-or-1>|<UTF8NameHex>`.
3. iOS writes `PAIR|<OwnerID>|<AppPublicKey>`. Firmware accepts at most one
   valid `PAIR` request per BLE connection, limiting unattended clients to one
   expensive P-256 operation before they must reconnect.
4. ESP32 derives the owner key and notifies
   `PAIRING|<DeviceID>|<DevicePublicKey>`.
5. Both sides hash `"BikeComputer ownership v2" || DeviceID || OwnerID ||
   AppPublicKey || DevicePublicKey`, then derive the owner key with that hash as
   HKDF salt and `BikeComputer owner key v2` as HKDF info.
6. Both show the six-digit big-endian value from the first four bytes of
   `HMAC-SHA256(OwnerKey, "compare|" || TranscriptHash)`, modulo `1,000,000`.
7. After verifying that the displays match, the user presses either button on
   the Bike Computer. ESP32 arms confirmation only after the comparison screen
   has been rendered, discards older BOOT/PWR events, and requires a fresh
   press for the active pairing generation before notifying
   `PAIR_READY|<DeviceID>`. This physical action is required so a nearby client
   cannot silently claim an unattended device.
8. The user also taps the matching-code confirmation on iPhone. Replacing a
   stale credential uses a separate destructive “Replace Registration” action.
   iOS then writes
   `CONFIRM|<OwnerID>|<HMAC-SHA256(OwnerKey, "claim|" || TranscriptHash)>|<UTF8NameHex>`.
9. ESP32 persists the owner ID, owner key, and name, then notifies
   `PAIRED|<DeviceID>|<UTF8NameHex>`.

iOS keeps the derived key in a provisional Keychain entry through these steps.
`PAIRED` is not itself trusted: the app promotes the key and mutates the device
registry only after the subsequent owner-session handshake proves the hardware
committed that same key. Automatic promotion never overwrites a different final
credential; the explicit replacement action is persisted so recovery remains
possible if the final notification is lost.

Pairing expires after 120 seconds. Until its owner session authenticates, a
client may hold the single link for 120 seconds from connecting while a pairing
code is open and 12 seconds otherwise; ESP32 then disconnects it. Registration
(`PAIRED`) restarts the 12-second window, because the human confirmation may
have taken longer than that, and the owner-session handshake below has to
follow within it. Names are non-empty UTF-8, exclude control
characters and `|`, and are limited to 24 bytes. The app starts with the
privacy-safe editable suggestion `My bike`; iOS does not expose the Apple ID
owner name to apps.

### Owner session authentication

Every BLE connection performs a fresh mutual challenge using independent
random 16-byte nonces from iOS and the ESP32. The device-generated nonce makes
a captured handshake unusable on a later connection. No navigation, map,
settings, workout, rename, or deregistration command is accepted before this
completes.

CoreBluetooth can restore a connected physical link after the iPhone app process
exits. The new process does not retain the prior session's ephemeral keys or
counters. After Bluetooth becomes powered on, iOS retires that restored link,
waits for local disconnection through the bounded recovery lifecycle, then scans
for a fresh bike advertisement before connecting and authenticating a new session.
CoreBluetooth's local disconnect callback alone does not prove physical teardown;
this firmware stops advertising while connected and restarts only after resetting
the secure session. A cached or manual reconnect cannot bypass that advertisement
barrier. The trusted scan stays active in the background without a pairing timeout.
The app does not send a plaintext
handshake on the retained authenticated link or weaken firmware frame checks.
Restoration follows this table once Bluetooth is powered on. The same connection
deadline policy applies when an attempt moves between foreground and background.

| Restored state | iPhone action |
| --- | --- |
| Connected | Retire the old session, await disconnection, then require a fresh advertisement. |
| Connecting | Adopt the system attempt. Interactive pairing and foreground trusted reconnects have an eight-second connection deadline. Background trusted reconnects stay pending. |
| Disconnecting | Wait for a real boundary under the five-second cancellation warning policy. |
| Disconnected | Require a fresh advertisement before connecting. |

When cancelling a pending attempt, the deadline alone never proves a disconnect.
After the cancellation deadline, a never-connected attempt with no ATT writes
or authenticated session may settle if the peripheral is disconnected and any
retrieved handle agrees. A late connection revokes that eligibility. A previously
connected or disconnecting restored link still needs a real teardown.

An iPhone can hold an adopted pending request in `.disconnecting` indefinitely.
If both handles report this state at the deadline, the app can retire the
Bluetooth manager once for a restored attempt that never connected. This requires
the same trusted target, automatic reconnect, and no pairing, device operation
or Watch handoff. The old delegates detach and the app ignores their callbacks.
The new manager waits for powered-on readiness, then uses normal trusted
reconnection and owner authentication. During trusted scanning, a bounded
periodic check also covers a bonded peer that iOS connects without an
advertisement. It can only request a connection to the selected identifier.
Discovery still requires a connection callback from the current manager.

1. iOS writes `OWNER|<OwnerID>|<ClientNonce>`.
2. ESP32 notifies
   `SERVER2|<DeviceID>|<ClientNonce>|<ServerNonce>|<HMAC-SHA256(OwnerKey, "server2|<DeviceID>|<OwnerID>|<ClientNonce>|<ServerNonce>")>`.
3. iOS verifies the server proof, then writes
   `PROOF|<OwnerID>|<ClientNonce>|<ServerNonce>|<HMAC-SHA256(OwnerKey, "client2|<DeviceID>|<OwnerID>|<ClientNonce>|<ServerNonce>")>`.
4. ESP32 verifies the owner and both nonces, then notifies
   `OK2|<DeviceID>|<ClientNonce>|<ServerNonce>` and opens the authenticated session.

iOS accepts a `DEVICE` identity reply only while waiting for `INFO`. It drops
unsent retries and ignores duplicate replies once the exchange advances.
A delayed reply must not replace a pending owner nonce or restart pairing.

### Protected session frames

After `OK2`, all app-to-device writes on the auth, navigation, route, GPS,
settings, workout, ride-automation, and screen-configuration characteristics
use AES-256-GCM. Auth replies and every
device-to-app navigation notification—including destination requests,
capabilities, acknowledgements, and transfer status—use the reverse protected
direction. Plaintext notifications are rejected while a v2 session exists. The
two directional keys are:

```text
WriteKey  = HMAC-SHA256(OwnerKey, "session2-write|<DeviceID>|<ClientNonce>|<ServerNonce>")
NotifyKey = HMAC-SHA256(OwnerKey, "session2-notify|<DeviceID>|<ClientNonce>|<ServerNonce>")
```

App-to-device frame (`S2`) and device-to-app notification (`R2`):

```text
Magic: 2 bytes (ASCII S2 or R2)
Sequence: UInt32 big-endian
Ciphertext: 0 or more bytes
Tag: 16-byte AES-GCM tag
```

Channels are `1=auth`, `2=navigation`, `3=route`, `4=GPS`, `5=settings`,
`6=workout`, `7=ride automation`, and `8=screen configuration`. Channel `8`
is owner-only; a scoped Watch controller cannot read or change screen layouts.
Each direction has an independent strictly increasing sequence per channel.
Receivers reject zero, replayed, out-of-order, wrong-channel, or invalid-tag
frames. Sequence gaps are accepted; this lets a newer replaceable-state frame
remain valid if an earlier frame was dropped after its sequence was assigned.
The 12-byte nonce is `Channel || 7 zero bytes || Sequence`. Additional
authenticated data is ASCII `write2|` for `S2` or `notify2|` for `R2`, followed
by the one-byte channel and four-byte sequence. The frame adds 22 bytes, so iOS
subtracts that overhead before packet sizing.

Ownership setup messages are each at most 182 bytes and require an ATT MTU of
at least 185. Firmware checks the negotiated MTU before notifying. Swift and
mbedTLS tests share exact `S2` and `R2` golden vectors to prevent wire-format
drift.

An owned device replies `OWNED|<DeviceID>` or `DENIED|<DeviceID>` to an
unauthorized client and does not fall back to the global legacy key.

### Scoped Apple Watch controller

An authenticated owner can grant one Apple Watch a random 128-bit controller
ID and independent 256-bit ride key. The key is generated by iOS, transferred
to the paired Watch with interactive WatchConnectivity, and stored on Watch in
the non-synchronizing, device-only data-protection Keychain. It is never an
owner key. The Watch role can write only navigation, route geometry, GPS,
workout, and the feature-gated ride-automation channel; it cannot use Settings,
rename, read/change the owner name, transfer maps or firmware, or deregister the
device.

Enrollment is proof-before-commit:

1. In a protected owner Auth frame, iOS writes
   `WCTRL_STAGE|<ControllerID>|<ControllerKey>`.
2. Firmware persists the candidate and random 16-byte challenge, then returns
   `WCTRL_STAGED|<ControllerID>|<Challenge>`.
3. Watch stores the candidate as pending and returns
   `HMAC-SHA256(ControllerKey, "watch-enroll1|<DeviceID>|<ControllerID>|<Challenge>")`
   to iOS.
4. iOS writes
   `WCTRL_COMMIT|<ControllerID>|<Challenge>|<WatchProof>`.
5. Firmware verifies the exact staged record and commits it with two NVS slots:
   slot contents and marker first, active-slot pointer last. It returns
   `WCTRL_COMMITTED|<ControllerID>` only after the pointer is durable.
6. iOS asks Watch to promote that exact pending key. On a later reconnect,
   protected `WCTRL_STATUS` returns `WCTRL_STATUS|none` or
   `WCTRL_STATUS|<ControllerID>` so an interrupted Watch promotion can be
   repaired idempotently.

Each iPhone enrollment phase has a 15-second deadline. A missing firmware
stage, commit or revoke reply retires that connection and requires a fresh
authenticated status check. A Watch proof or promotion timeout ends the
operation locally. After two consecutive firmware timeouts on the same device,
automatic enrollment waits for renewed Watch availability or a confirmed
controller. An ATT response alone never establishes a committed controller.

An owner revokes with protected `WCTRL_REVOKE|<ControllerID>`. Firmware removes
the sole active-slot pointer first and returns
`WCTRL_REVOKED|<ControllerID>`. iOS then queues exact Keychain deletion to the
Watch; reachability is not required for deletion. Owner deregistration and the
physical owner-reset path also remove every active, inactive, and staged Watch
record. Failed/corrupt active storage disables capability bit 14 and fails
Watch authentication closed while preserving owner authentication for
recovery.

Every Watch BLE connection performs a fresh mutual challenge:

```text
WATCH|<ControllerID>|<ClientNonce>
WS2|<ControllerID>|<ClientNonce>|<ServerNonce>|<ServerProof>
WATCH_PROOF|<ControllerID>|<ClientNonce>|<ServerNonce>|<ClientProof>
WOK2|<ClientNonce>|<ServerNonce>

ServerProof = HMAC-SHA256(
  ControllerKey,
  "watch-server1|<DeviceID>|<ControllerID>|<ClientNonce>|<ServerNonce>"
)
ClientProof = HMAC-SHA256(
  ControllerKey,
  "watch-client1|<DeviceID>|<ControllerID>|<ClientNonce>|<ServerNonce>"
)
```

The compact `WS2` response binds the already-known DeviceID inside its HMAC and
stays below the 182-byte Auth value limit. After `WOK2`, Watch uses the same
`S2`/`R2` framing and channel numbers with independently derived keys:

```text
WriteKey = HMAC-SHA256(
  ControllerKey,
  "watch-session-write|<DeviceID>|<ControllerID>|<ClientNonce>|<ServerNonce>"
)
NotifyKey = HMAC-SHA256(
  ControllerKey,
  "watch-session-notify|<DeviceID>|<ControllerID>|<ClientNonce>|<ServerNonce>"
)
```

Watch must then send protected `LEASE_CLAIM`. `LEASE_RENEW` and
`LEASE_HEARTBEAT` refresh the 15-second exclusive writer lease;
`LEASE_RELEASE` gives it up. The holder identity includes the full controller
ID, a fresh non-zero authentication-session ID, and role. Every accepted ride
write refreshes the lease. Disconnect, revocation, or timeout releases it.
On profiles without explicit leases, owner sessions claim during authentication
and may reclaim an expired lease on their first ride write for compatibility
with iPhone versions predating the lease commands. A scoped Watch never receives that compatibility bypass.

#### Explicit leases and Music

These extensions are gated by the build and the client version. Keep the
[physical acceptance gates](plans/two-link-ble-plan.md) open until measured.
They reuse the existing authenticated channels and add no characteristic.

| Client version | CAP2 extended bit | Meaning |
| --- | --- | --- |
| 41+ | 12 | Explicit owner leases and protected `SESSION_END` |
| 42+ | 13 | Music pairing lifecycle on a compatible board |

In this profile sign-in creates a control session. A new owner sends `CAPS`
with its client version first. The owner mode becomes explicit on that
request. Its ride queue waits for a valid reply and `LEASE_OK`. Old owners
can take a free, unreserved lease with their first ride write. Position
alone moves the map only when no other writer or reservation exists. In
extended position packets an absent distance, elapsed time and Route Left
are each encoded as little-endian `0xffffffff`. Only a writer supplies
ride totals. Watch sessions always require a claim.

The phone claims on ride demand, renews while leading and releases when
drained. On unexpected Watch loss the reservation lasts a provisional 120 s.
A new Watch attempt can reclaim it. An ordinary owner claim receives
`ERROR|lease_reserved`. Only a rider choosing Continue on iPhone authorizes
`LEASE_CLAIM|handback`. A live writer still wins with `ERROR|lease_busy`.
A Watch receives `ERROR|owner_busy` during an incompatible owner operation.
Settings remain available while yielded. Disruptive changes return
`ERROR|ride_active`. `SESSION_END` releases only the caller and allows
an independently encrypted media connection to remain.

Each owner session reads a protected `LINK_STATUS|<nonce>` and repeats it
before accepting a Watch prepare. A nonce is 1–16 lowercase hexadecimal
characters. A prepare uses a leading `f` to request fast advertising.
The protected reply is
`LINK_STATUS|<nonce>|<connectedYield>|<bond>|<encrypted>|<watchLeads>`.
Flags use 0 or 1. Bond states are `none`, `stored`, `encrypted`, `retiring`.
A fresh positive status and a compatible Watch request allow connected
yield. The phone stays silent for ride, position and renewal until release.
A stale reply or timeout falls back to ending the session. Legacy peers use
CoreBluetooth cancellation. WatchConnectivity carries optional
`supportsConnectedYield` and `connectedYield` booleans, so older versions
can omit both.

Only a rider-initiated Pair opens the Music pairing window. `BOND_RETIRE`
stops Music and keeps keys through restarts. The rider forgets the matching
entry in iOS Bluetooth settings. `BOND_ERASE` removes keys only after
encryption has ended. `BOND_CANCEL` resumes normal operation. Successful
changes reply using the same status layout with `bond` in place of a nonce.
A still-encrypted or failed change returns `ERROR|bond_encrypted` or
`ERROR|bond_change_failed`.

Two-link firmware stores Music bond state in `bleOwner/amsBondV2` and migrates
existing `amsBondV1` records. On a claimed board with no record of either
version, it preserves existing NimBLE peers as `Legacy` for the current owner.
This lets iOS restore encryption before the app signs in. Deleting the board's
keys during upgrade can prevent reconnection with CoreBluetooth error 14
(`Peer removed pairing information`).

Restored `Legacy` and `LegacyRetiring` links carry encrypted traffic. The
client still has 12 seconds to authenticate. Encryption alone grants no
ownership, reserved slot, ride control or Music access. The device rejects
fresh pairing outside an authorized window.

- With one historical peer, tapping Pair on the device promotes that peer to
  `Active` only when the authenticated owner link proves it restored the
  same key. An unencrypted owner link can start fresh pairing.
- With several historical peers, direct Pair is unavailable. Use
  `BOND_RETIRE`, forget the accessory in iOS and complete `BOND_ERASE`.
  Cancelling retirement returns `LegacyRetiring` to `Legacy`.
- `LINK_STATUS` reports `Legacy` as `encrypted` on the restored owner link
  and `stored` otherwise. Both `LegacyRetiring` and `Erasing` report
  `retiring`. Any connected link using an active or historical key blocks
  `BOND_ERASE`.

The board saves `Active` before pruning replaced keys. Guided erasure saves
`Erasing` before deleting keys and writes an explicit `None` on completion.
This distinguishes interrupted cleanup from a first upgrade. A failed read
disables pairing until storage can be reconciled.

#### Watch selection and reconciliation

The iPhone publishes the active ownership-v2 DeviceID to Watch in a versioned
`applicationContext` field. Watch filters its device-local Keychain credentials
to that exact DeviceID; if the field has not arrived, only a single
unambiguous credential may be used. Changing or clearing the iPhone selection
disconnects any different direct session before another credential is tried.

The Watch echoes its retained selection, including an explicit clear, in
`watchAcceptedBikeComputerV1` in its application context. The phone uses this
only to advance its revision if behind or in conflict at the same revision.
It republishes its own selection above both counters. A matching receipt or
older duplicate is stable. A distinct mismatch gets one fresh Watch reply
even if the previous outgoing context already contained the receipt. A
`watchSelectionReplayV1` nonce distinguishes this delivery. Repeated stale
contexts from an old phone do not trigger a reply loop. A first explicit
clear retires a legacy single-credential session. This repairs divergent counters after restoration
without accepting stale phone messages, importing Watch choices or changing
credentials. Older peers can omit or ignore the receipt.

With a matching active credential, Watch requests a direct ride over interactive
WatchConnectivity. The request binds a random preparation ID, the selected
DeviceID, and `prepare` or `release`. Each attempt has its own request ID. Only
the outstanding attempt may change the handoff on reply, failure or timeout.
Loss of eligibility releases the exact preparation even when terminal frames
cannot drain. Live ride demand may resume when enrollment is available.

Watch defers restoration until Bluetooth is powered on, adopts a matching
pending connection and retires old connected sessions. On this single-link
firmware a retained session must end before a fresh advertisement can start a
new handshake. A failed cached connection also falls back to discovery.
Only authenticated readiness updates the saved peripheral identifier.

An idle iPhone disables reconnect and yields its BLE connection. Active iPhone
navigation, map/device transfer, pairing, or ownership administration rejects
the request. Release is also queued durably; iPhone resumes only when DeviceID
and preparation ID both match, so a delayed release from an older ride cannot
cancel a newer preparation. This coordination does not grant write authority:
the authenticated firmware lease remains final. A persisted iPhone yield
expires after 24 hours if its release never arrives.

iPhone navigation that starts after the phone yielded must not stay invisible.
iPhone queues a phone-to-Watch reconciliation request with purpose
`phoneNavigation` for the exact yielded DeviceID and preparation ID, durably and
interactively. Watch keeps its ride demand, drains admitted groups, releases its
lease, disconnects and releases that preparation, so iPhone reconnects, relays
the Watch workout and sends navigation. Watch then requests a fresh preparation,
which iPhone rejects while it navigates, and neither scans nor connects while it
holds for iPhone. It asks again on the preparation retry backoff (1 s, doubling
to 30 s) rather than after every workout snapshot, so taking the Bicino back
after navigation ends can take up to about 30 s.

The handback ends when iPhone accepts a later preparation, when ride demand ends
or when the selected Bicino changes. It survives a Watch app relaunch; restoring
no ride demand clears it. A preparation request that cannot be delivered, a
failed reply or an unreachable iPhone suspends the hold so the ride is not
stranded. One five-second response timeout retries. Two unanswered submissions
in the same preparation suspend the hold on the retry backoff. A matching
answer resets that count. Watch must still authenticate and obtain the writer
lease. A Watch session still activating waits for activation, and a reachability
change asks at once.
Before ride restoration a relaunched Watch keeps a newly authenticated link it
already holds because iPhone may be answering for its own workout recovery. iPhone's next
`phone_navigation_active` answer during the same handback restores the hold and
returns a link won in the meantime. Outside a handback, a
`phone_navigation_active` rejection never makes an established Watch link stop:
iPhone also uses that code while its own workout recording, recovery or storage
failure blocks a handoff.

That rejection also carries an optional `phoneActivity`: `navigation` while
iPhone navigation holds the Bicino, `recording` while iPhone's own recording,
recovery or storage failure does. Navigation wins when both hold. The code stays
`phone_navigation_active` for every build: earlier Watch builds ignore the key,
and a rejection without it, or with an activity the Watch does not know, reads
as navigation as before. Watch uses the activity only for its message, "Bicino
is recording a ride on iPhone" for `recording`. A `recording` answer during a
handback restores the hold exactly like a `navigation` answer, because iPhone
keeps the link for that ride.

Both peers order duplicate requests for one handoff. In iPhone's outbox a newer
request for the same handoff replaces an older one, an older request requeued
after its transfer was lost cannot replace a newer one, and a failed transfer is
resent only while it is still recorded in flight. Watch keeps a pending
`phoneNavigation` request when a `releaseWhenIdle` copy for the same handoff
arrives later. Watch applies requests only after ride restoration; restoration
that is reported during a graceful stop completes when that stop finishes. A
request without a purpose, and every request seen by an earlier Watch build,
keeps the release-when-idle meaning.

### Application-confirmed critical ride delivery

Client version `20` requests capability bit `22` (`0x00400000`). When that bit
is present, an authenticated owner iPhone or scoped Watch wraps critical ride
state in a version-1 logical command envelope. This distinguishes physical ATT
acceptance from firmware acceptance. Peers without bit `22` continue to use the
existing unwrapped compatibility path.

The machine-readable source for these constants is
`protocol/ride-ble-contract-v1.json`. Running
`tools/generate_ride_ble_contract.py` produces the checked-in Swift and C++
constants; `tools/generate_ride_ble_contract.py --check` is a CI drift gate.
The lifecycle and compatibility rules in this document remain authoritative
human-readable protocol text.

An `RCM1` command member has this binary layout:

```text
Offset  Size  Field
0       4     ASCII "RCM1"
4       1     Version = 1
5       1     CommandType
6       1     MemberIndex, zero based
7       1     MemberCount, 1...8
8       16    CommandID, UUID bytes in network/display order
24      4     StateGeneration, UInt32 little-endian, non-zero
28      ...   Existing characteristic payload for this member
```

Command type `1` is `navigationClear`; type `2` is `workoutState`. A navigation
clear is two members on both iPhone and Watch (empty route plus
the canonical `1|0|Navigation idle` maneuver). Firmware treats that exact
maneuver, grouped or not, as clearing navigation data rather than as a live
maneuver, so the clear holds whichever member is applied first and an idle
Map + Navigation screen is not held in course-up guidance. A workout group
contains the canonical core, extended, and optional origin frames in their
existing order.
Only terminal/idle workout state and explicit navigation clear require this
application acknowledgement; replaceable GPS, route windows, maneuvers, and
ordinary live workout snapshots retain latest-state resynchronization semantics.

Firmware validates and admits each member under the same authenticated role,
lease, command ID, state generation, type, and member count before mutating
that member's retained state. The tracker serializes one group at a time;
completed duplicates, in-flight duplicates, and interleaved groups are rejected
or replayed at admission, so a member cannot apply state a second time. Members
can become visible one by one while a group is arriving, but an interrupted
group remains pending and the controller retries or resynchronizes the complete
logical state. Firmware emits no success acknowledgement for a partial group.
It revalidates the authoritative controller lease immediately before a queued
route is retained. When the complete operation has been validated and retained
by the corresponding firmware state owner, it
notifies the controller on protected navigation channel `2` with exactly 32
bytes:

```text
Offset  Size  Field
0       4     ASCII "RAK1"
4       1     Version = 1
5       1     CommandType
6       1     Result
7       1     Reserved = 0
8       16    CommandID
24      4     StateGeneration, UInt32 little-endian
28      4     Current lease generation, UInt32 little-endian, non-zero
```

Results are `0=success`, `1=stale`, `2=busy`, `3=unauthorized`,
`4=malformed`, and `5=resource-rejected`. `success` and an exactly matching
`stale` result complete the logical command. Other results are typed failures;
in particular `resource-rejected` is not reported as a radio timeout. Clients
match type, command ID, state generation, their local connection generation,
and a non-zero firmware lease proof before completing a command. The numeric
lease generation is firmware-owned: current authentication and lease responses
do not expose that generation to clients for an equality comparison. Protected
notification sequencing plus command and connection identity prevent delayed,
duplicate, or old-connection acknowledgements from completing newer work.

Firmware retains the eight most recent completed command results and replays
the matching `RAK1` for a duplicate command ID without applying the state
twice. A client may retry one application-ack timeout with the same command ID
and state generation, but it creates a new protected `S2` frame and sequence.
Disconnect discards encrypted transport bytes; the controller reconnects,
reauthenticates, reacquires its lease, and regenerates a complete latest-state
resynchronization from logical state. Each client admits a critical group to its
outbound queue atomically, and replaceable telemetry cannot evict it; firmware
then serializes and tracks its individual members through completion.

Active phone and Watch recovery uses a separate five-second cancellation
deadline after a writer/application failure. If CoreBluetooth never reports the
disconnect, the controller displays a recovery-blocked instruction to turn
Bluetooth off and on in Settings. This is not a successful reconnect. The
connection stays fenced until an actual disconnect/failure/radio boundary;
timeout alone never permits reuse of unidentified ATT callbacks. Watch demand
and its exact phone preparation identity remain retained. A retired timer cannot
change a successor connection. On iPhone the warning appears in My Bike Computers.

Watch route snapshots compare plaintext geometry against the last submitted
route in the current connection. Unchanged replaceable geometry is skipped;
critical clears and reconnect resynchronization always dispatch. Protection is
constructed only once the selected write mode is writable. These changes do not
alter queue capacity, critical ACK requirements, or acknowledged-write preference.

Golden vectors (command payload bytes `aa bb`):

```text
RCM1 workout member 1/3, command 00112233-4455-6677-8899-aabbccddeeff,
state generation 0x12345678:
52 43 4d 31 01 02 01 03 00 11 22 33 44 55 66 77
88 99 aa bb cc dd ee ff 78 56 34 12 aa bb

RAK1 success for the same command/state, lease generation 9:
52 41 4b 31 01 02 00 00 00 11 22 33 44 55 66 77
88 99 aa bb cc dd ee ff 78 56 34 12 09 00 00 00
```

### Rename, deregistration, and recovery

Inside protected `S2` frames, iOS can rename with `NAME|<UTF8NameHex>`; ESP32
persists the name and returns a protected `NAME_OK|<UTF8NameHex>`. `UNPAIR`
first persists a signed revocation tombstone, removes the owner ID, owner key,
and name, then returns protected
`UNPAIRED2|<DeviceID>|<ReceiptNonce>|<ReceiptProof>`, where:

```text
ReceiptProof = HMAC-SHA256(
  OwnerKey,
  "revoked2|<DeviceID>|<OwnerID>|<ReceiptNonce>"
)
```

After every owner authentication, iOS sends protected `GET_NAME`; ESP32 returns
protected `NAME_INFO|<UTF8NameHex>`. Registry name changes are committed only
from this authenticated response (or `NAME_OK`), so a dropped rename response
reconciles on reconnect without trusting plaintext `INFO` metadata.

iOS verifies this receipt with its stored credential before deleting that
credential. If the notification is dropped, the device retains and exposes the
same compact receipt on subsequent `INFO` responses as
`DEVICE|2|<DeviceID>|<Claimed>||<ReceiptNonce>|<ReceiptProof>`, including after
a new owner registers. This lets the prior iPhone reconcile a missed handoff
without retaining the old secret on the device. Both receipt forms fit the
supported notification value limit. A disconnected Settings entry also offers
an explicit local Forget action for devices that were reset, transferred more
than once, lost, or destroyed.

The device does not end the link in the step that answers `UNPAIR`. A
disconnect requested behind a queued notification can overtake it in the
controller, and the receipt is then lost with the link. The secure session ends
with the `UNPAIRED2` answer (owner commands are refused and the transfer
session is revoked at once), but the firmware leaves the link itself up for up
to 500 ms so that the receipt crosses it; the unauthenticated-client deadline
does not apply to a link held this way. iOS ends the link when the receipt
verifies. The firmware restarts 500 ms after the deregistration in either case
and advertises unregistered afterwards. Every other ownership invalidation
still ends the link at once, and so does a deregistration during a firmware
maintenance boot, which does not restart for it.

A link that ends while iOS waits for the receipt is therefore not a failed
deregistration. iOS keeps the credential, reconnects to the device and settles
the outcome from what it answers:

| Answer after the reconnect | Outcome on iOS |
| --- | --- |
| `INFO` carries a receipt that verifies under the stored credential | Deregistration completes: credential deleted, saved device removed |
| Owner authentication succeeds | The device is still registered; iOS says so and the user can deregister again |
| No answer within 30 seconds | The change is reported as unconfirmed; the saved device and credential stay |

At boot, firmware distinguishes an interrupted `UNPAIR` from an older handoff
receipt by verifying the tombstone with the currently committed owner key. If
it matches, firmware completes owner-record cleanup before advertising. If the
same iPhone later re-pairs with a different per-device key, the old receipt no
longer validates under the current credential and remains available to
reconcile the earlier handoff. A receipt from any historical owner never makes
an invalid current-owner record appear unclaimed; current-record corruption
always fails locked until the eight-second physical recovery action.

If the owner iPhone is lost, holding the ESP32 BOOT button for eight seconds
clears ownership locally and makes the device available for registration again.
The stable device ID remains unchanged.

### Hardware security boundary

This ownership layer prevents remote/nearby phones from controlling or
impersonating a registered Bike Computer. Physical possession of the hardware
is intentionally a recovery authority through the BOOT action; the current
development firmware does not claim resistance to invasive flash extraction or
malicious reflashing. Its per-device owner key is stored in ordinary NVS.

A production SKU whose threat model includes stolen-hardware key extraction
must add a separately provisioned hardware-security profile: NVS encryption,
flash encryption, Secure Boot, protected signing/encryption keys, disabled or
controlled debug/download paths, and a tested OTA/recovery ceremony. Those
eFuse and key-management operations are manufacturing decisions and are not
enabled implicitly by this application protocol.

### Legacy compatibility

Only genuinely older firmware accepts the v1 shared-key handshake. Protocol-v2
firmware never accepts the app-wide key, including when pristine, reset, or
unclaimed; unreadable or partial ownership storage also fails closed. iOS keeps
the legacy client path solely for a previously known legacy peripheral that
does not expose v2 identity information.

The legacy shared local key is `BikeComputer BLE v1 local pairing key`:

1. iOS writes `HELLO|<nonce>`.
2. ESP32 notifies `SERVER|<nonce>|<hmac_sha256_hex("server|<nonce>")>`.
3. iOS writes `CLIENT|<nonce>|<hmac_sha256_hex("client|<nonce>")>`.
4. ESP32 notifies `OK|<nonce>` and accepts navigation/map writes.

## Route Geometry (`2A6F`)

Little-endian binary packet:

```text
StartLat: Int32 microdegrees
StartLon: Int32 microdegrees
DeltaLat: Int16 microdegrees
DeltaLon: Int16 microdegrees
...
```

Coordinates are WGS-84. The iOS app converts Apple Maps route coordinates in
mainland China from GCJ-02 to WGS-84 before writing route geometry so it aligns
with OSM map blocks; see [Apple Maps coordinates in mainland
China](mapkit-china-coordinates.md).
The first point is the rider's exact projection onto the route, followed only
by forward route vertices. The retained packet never contains a rider-to-route
connector: firmware prepends its current `PresentedPose` while drawing, so the
blue head stays attached to the arrow without leaving a stale closest segment.
The app's epoch-scoped bounded matcher sends a new forward window when its
matched segment changes, subject to a two-second rate limit. This prevents
loops or self-intersections from making firmware reacquire an older segment;
ordinary window revisions update the live foreground and do not cancel a 3D
base render.

Nonempty route packets must contain the complete eight-byte start point and
complete four-byte delta pairs. Every decoded coordinate must be within WGS-84
latitude/longitude bounds. Malformed packets and allocation failures retain the
previous route, map position, and screen-entry state.

A zero-length route geometry packet clears the route overlay on the ESP32. The
iOS app sends this when navigation stops so stale route geometry is not used for
route-overlay rendering or Course Up rotation.

## Route reference track (`RTK1`)

While the iPhone guides a temporary bicycle detour on a saved route (see
[Saved-route detours](saved-route-detours.md)), the anchored route window on
`2A6F` carries the detour. A device that advertises CAP2 extended bit `7`
(`route_reference_track_v1`, client version `37`) also receives the saved
route around the detour and draws it as a second, unanchored line in a muted
style under the guidance line: a desaturated blue (`0x7A9CC6`) on the AMOLED
boards, a thin black line under the guidance line's white halo on the e-paper
board.

Frames travel on the protected navigation characteristic (`2A6E`), owner
session only; scoped Watch sessions are rejected and keep the single line.
All fields are little endian:

| Field | Bytes | Meaning |
| --- | --- | --- |
| magic | 4 | `RTK1` |
| version | 1 | `1`; another version is ignored |
| operation | 1 | `0` clear (nothing follows), `1` set |
| start | 8 | set only: latitude, longitude as Int32 microdegrees (WGS-84) |
| deltas | 4 each | set only: Int16 latitude, longitude deltas per further point |

A set frame holds 2–48 points (at most 202 bytes). The iPhone takes the saved
route from 150 m behind the last confirmed progress to 300 m past the rejoin
point, simplifies it (Douglas–Peucker) until it fits the session's protected
write limit, and splits any segment whose delta would not fit an Int16. It
never clamps. Firmware validates the whole frame before replacing the stored
track; a malformed frame keeps the previous track.

The track is replaceable state without an acknowledgement. The iPhone sends a
set frame when a detour starts and a clear frame at rejoin, when the detour is
dropped and when navigation stops; it resends the current track after every
navigation readiness and when bit `7` is negotiated. Firmware clears the track
when the route window is cleared (zero-length `2A6F`), on disconnect and
whenever the authenticated owner session ends. It advertises bit `7` only with
an ATT MTU of at least 100.

Until a physical board check, firmware advertises bit `7` and decodes `RTK1`
only in development profiles (`FIRMWARE_DIAGNOSTICS=1`). Production firmware,
older firmware (release 15 and earlier) and every Watch-owned ride use the
compatible single line: the detour window replaces the route window during the
detour and the original window returns at rejoin.

`protocol/fixtures/route-reference-track-v1/frames-v1.txt` holds golden set,
clear and rejected frames; the Swift encoder and the C++ parser are both
checked against them.

## GPS Position (`2A72`)

Little-endian binary packet:

```text
Lat: Int32 microdegrees
Lon: Int32 microdegrees
Heading: UInt16 degrees, 0...359; 0xFFFF invalid when CAP2 bit 13 is negotiated
UnixTime: UInt32 current sender time at dispatch, seconds since 1970-01-01T00:00:00Z (optional)
Speed: UInt16 centimeters/second, 0xFFFF invalid (optional)
Altitude: Int16 meters (optional)
DistanceTraveled: UInt32 meters (optional)
ElapsedTime: UInt32 seconds (optional)
RouteRemaining: UInt32 meters, 0xFFFFFFFF invalid (optional)
QualitySchema: UInt8, value 1 (optional; requires complete quality tail)
QualityFlags: UInt8, bit 0 fix valid, bit 1 horizontal accuracy available
HorizontalAccuracy: UInt16 decimeters, 0xFFFF unavailable
SampleAge: UInt16 milliseconds, 0xFFFF unavailable
```

All GPS packet versions reject latitude outside -90...90 degrees or longitude
outside -180...180 degrees before updating map state or arrival freshness.

`DistanceTraveled`, `ElapsedTime` and `RouteRemaining` apply whichever source
owns the position: the phone or Watch is their only source, including while a
GNSS board's own receiver holds the position. Firmware keeps their freshness
apart from position freshness (`phone_ride_totals.hpp`). They are live only
within the current authenticated ride session, and only while it stays alive.
That means a packet within the last 10 seconds, or a ride-lease renewal
(`LEASE_OK`, for example to a Watch's five-second `LEASE_HEARTBEAT`) after the
packet within the last 10 seconds. A Watch waiting at a light therefore keeps
its totals and Route Left. When the link or controller lease ends, the totals
are withdrawn at once.
Ride Stats then shows Distance and Elapsed as unavailable, and Route Left
disappears. A reconnect does not revive them; the next packet replaces them,
so a navigation stopped while disconnected never returns. Workout telemetry
keeps its own freshness and is unaffected.

Live CoreLocation coordinates are sent as WGS-84. Simulated positions follow
the route's WGS-84 geometry and are sent unchanged. Firmware accepts legacy
payloads that end on a complete field. Accepted lengths are 8 bytes
(coordinates), 10 (heading), 14 (Unix time), 16 (speed), 18 (altitude),
22 (distance), 26 (elapsed time) and 30 (route remaining). A client that
negotiated CAP2 bit `17` appends the six-byte quality-v1 tail for a 36-byte
payload. Firmware rejects all other lengths before updating map state or
arrival freshness. The quality tail carries the original Core Location
horizontal accuracy and sample age. It never fabricates HDOP. The device
subtracts `SampleAge` from the BLE arrival timestamp before ride
detection and map presentation evaluate source freshness. UI/mailbox delay adds
to this age; packet arrival/cadence remains a separate transport diagnostic.
The Waveshare firmware uses the optional Unix time to sync the onboard PCF85063
RTC. Both controllers refresh UnixTime and SampleAge at the final writable
plaintext dispatch boundary, before protection. Source age is anchored when the
source is first retained and advances with monotonic time, including queue wait
and reconnect replay. A repeated timestamp retains its anchor; changed coordinates
are not required for a genuinely new stationary observation. Ages saturate at
65534 ms; 65535 means unknown. A future-invalid or unknown age cannot claim a
valid fix. Older Watch builds that used capture time as UnixTime need an app
update; firmware cannot safely infer or compensate for that older clock meaning.

Map prediction retains its 1.5-second full-speed and 2.5-second maximum windows,
measured from source capture. Expired repeats at the same position do not restart
convergence. A stale or unknown-source marker remains visible at reduced opacity;
legacy Ride Stats shows GPS stale/unavailable and withholds measured speed rather
than inventing zero. Independent workout telemetry retains its own freshness and
terminal-summary rules. Legacy packets without quality still move the marker,
but cannot establish source freshness or enable velocity prediction.

Quality-v1 is accepted only as a complete 36-byte payload. Unknown schemas,
reserved flag bits, truncated or oversized extensions, mismatched accuracy
availability/sentinels, invalid coordinates, and a valid-fix claim without
measured speed, accuracy, and sample age reject the entire packet before map or
detector state changes. Legacy packets continue to update navigation/map state
but cannot refresh ride-detection evidence. Authenticated BLE evidence is
cleared when the session or owner lease ends.

Example quality tail for a valid fix with 7.3 m accuracy and 1234 ms age:

```text
01 03 49 00 d2 04
```

Client version `11` and CAP2 feature bit `13` negotiate the explicit invalid
heading sentinel. Without that bit, the app preserves the legacy missing-course
value `0`; version-11 firmware knows version-10 clients are ambiguous and uses
the live route bearing before that zero during guidance. Thus new app/old
firmware, old app/new firmware, and new app/new firmware remain interoperable.

The iOS sender treats GPS as replaceable state, not an ordered history. At most
one unsent native or `GPSP` position is retained; a newer position replaces only
that pending position and never route, settings, transfer, destination, auth, or
workout traffic. A complete maneuver snapshot uses the bounded priority lane so
it is delivered ahead of a GPS backlog. Native `2A72` prefers acknowledged
delivery when the characteristic advertises it and the protected payload fits
CoreBluetooth's current maximum. This prevents a missing write-without-response
readiness callback from head-of-line blocking the GPS state that opens the map.
Firmware that exposes only write-without-response still uses that native path
with CoreBluetooth flow control. If no native write fits, iOS uses the
authenticated navigation fallback. Route and catalog batches remain atomic and
ordered.

## Watch Workout Telemetry (`9D7B3F30-3F6A-4D1C-9F6D-1FBF0E8B1003`)

Workout telemetry is iOS/Watch-to-device, RAM-only, and accepted only after the
existing local authentication handshake. The logical native payload is exactly
16 bytes for core/extended/Watch-motion frames or 28 bytes for the optional origin frame. In
an ownership-v2 session it is carried in an `S2` frame on protected channel `6`,
for a 38- or 50-byte native wire write. Current firmware exposes the
native characteristic with both write properties, so iOS uses acknowledged
delivery. The bounded queue admits each correlated core-plus-extended pair
atomically, preserves pair ordering, coalesces obsolete state, and retries until
the latest state converges. Earlier firmware with only an unacknowledged native
workout characteristic uses this fallback whenever the navigation
characteristic supports acknowledged writes:

```text
"WTLM" | 16-byte core/extended/Watch-motion or 28-byte origin workout frame
```

The fallback plaintext is exactly 20 or 32 bytes before ownership-v2 protection
and the protected fallback wire write is 42 or 54 bytes. Native and fallback
payloads use the same parser after their authenticated channel is unwrapped.
The ownership handshake already requires an ATT MTU large enough for either
protected write.
iOS prefers an acknowledged native workout characteristic when available, then
acknowledged `WTLM`, and uses native write-without-response only when no
acknowledged route is available. Persistent no-response backpressure triggers a
bounded reconnect instead of indefinitely blocking GPS, settings, and workout
state in the shared queue.
iOS sends no workout frames unless capability bit `7` is present, so older
firmware continues using the existing GPS ride fields unchanged.

### Core frame, kind `1`

| Offset | Size | Field |
| ---: | ---: | --- |
| `0` | 1 | frame kind `1` |
| `1` | 1 | session state |
| `2` | 2 | session token, `UInt16LE` |
| `4` | 4 | elapsed seconds, `UInt32LE` |
| `8` | 4 | distance meters, `UInt32LE` |
| `12` | 2 | speed centimeters/second, `UInt16LE` |
| `14` | 2 | current heart rate BPM, `UInt16LE` |

For the current relay contract, bits `6...7` of the core state byte carry a
non-zero pair generation (`1...3`); the session state remains in the low six
bits. Generation zero is the immediately preceding relay contract.

Session states are `0` idle/clear, `1` starting, `2` running, `3` paused, `4`
ending, `5` ended/final summary, and `6` failed. Idle requires token zero; every
other state requires a non-zero token. A native iPhone session-ended callback
does not produce state `5` until the final authoritative Watch snapshot arrives;
the interim `ending` frame carries unavailable numeric sentinels rather than
heartbeat-replaying a frozen snapshot.

When firmware has no retained core state, any valid non-idle generation-zero
core may seed the RAM snapshot so authentication or device-reboot
resynchronization can restore an ending, ended, or failed presentation. Once a
generation-zero session is retained, only an active starting/running/paused
core may replace it with a different token. A complete correlated current-pair
publication may replace a retained token in any non-idle state, including a
newer terminal snapshot that was published as the latest batched state.

### Extended frame, kind `2`

| Offset | Size | Field |
| ---: | ---: | --- |
| `0` | 1 | frame kind `2` |
| `1` | 1 | source/availability flags |
| `2` | 2 | session token, `UInt16LE` |
| `4` | 2 | average heart rate BPM, `UInt16LE` |
| `6` | 2 | active energy in tenths of a kilocalorie, `UInt16LE` |
| `8` | 2 | cycling power watts, `UInt16LE` |
| `10` | 2 | cycling cadence in tenths of an RPM, `UInt16LE` |
| `12` | 1 | current one-based heart-rate zone; zero unavailable |
| `13` | 2 | altitude meters, `Int16LE` |
| `15` | 1 | zone count; zero unavailable |

Source flag bit `0` means paired cycling-speed sensor, bit `1` Watch GPS speed,
bit `2` HealthKit cycling distance, bit `3` valid Watch altitude, and bit `4`
live heart-rate zone data. Bit `5` means the iPhone's mirrored snapshot is
current, even when every individual metric is unavailable. Bits `6...7` carry
the same pair generation (`1...3`) as the core state byte. Generation zero is
the legacy relay contract. A valid iPhone location fallback may supply altitude
without setting bit `3`. For compatibility with the immediately preceding
relay contract, firmware also treats a generation-zero active extended frame
without bit `5` as current when its preceding core was populated, and uses its
heartbeat to refresh the retained core. The predecessor contract encoded a
current-all-unavailable snapshot and transport loss with identical
generation-zero bytes. Firmware handles that ambiguous all-unavailable pair as
current-but-unavailable for one 10-second grace window, clears values instead
of presenting retained speed as live, and does not let later empty
extended-only heartbeats refresh core freshness. A later populated core or
extended frame proves recovery.

For unsigned 16-bit metric fields, `0xFFFF` means unavailable. For elapsed and
distance, `0xFFFFFFFF` means unavailable. Altitude uses `Int16.min` (`0x8000`)
as unavailable. Valid values saturate one step below their sentinel rather than
wrapping; valid altitude saturates to `-32767...32767`. Non-finite and negative
unsigned metrics are unavailable. Heart rate must be positive; zero remains a
valid speed, energy, power, or cadence value. Active energy therefore ranges
from `0` through `6553.4` kcal.

### Origin/timing frame, kind `3`

Kind `3` is capability-gated and optional so preceding firmware continues to
consume only the core/extended pair. It preserves core `elapsedSeconds` as
HealthKit active/moving time.

| Offset | Size | Field |
| ---: | ---: | --- |
| `0` | 1 | frame kind `3` |
| `1` | 1 | pause origin: `0` none/confirmation pending, `1` manual, `2` automatic, `3` system, `4` unknown |
| `2` | 2 | session token, `UInt16LE` |
| `4` | 4 | wall elapsed seconds, `UInt32LE`; `0xFFFFFFFF` unavailable |
| `8` | 16 | authoritative Watch session UUID in RFC 4122 byte order; all zero unavailable |
| `24` | 2 | ride-detector profile version, `UInt16LE`; zero unavailable |
| `26` | 1 | last confirmed transition origin using the same origin enum |
| `27` | 1 | reserved, exactly zero |

Pause origin may be non-zero only for a paused session. A paused snapshot may
temporarily use zero while Watch-side provenance is being durably confirmed;
consumers must treat none, system, and unknown conservatively and never
auto-resume from them. Only an explicit user action is manual. An uncorroborated
HealthKit/session callback is unknown, and a system-attributed callback is
system. Any automatic origin requires a non-zero detector profile version.
Origin/timing frames
must match the retained session token and never create a workout on their own.
iOS queues core, extended, and origin atomically for initial publication,
state/origin changes, and authenticated reconnect. Ordinary metric heartbeats
continue to coalesce the core/extended pair; the origin frame has its own
coalescing identity and is resent when its values change. Firmware retains the
last valid origin frame in RAM and marks it stale with the associated workout.

### Watch motion frame, kind `4`

This frame is accepted only after CAP2 bit `24` is negotiated. It transports
raw Watch workout-location speed rather than the presentation-selected speed.

| Offset | Size | Field |
| ---: | ---: | --- |
| `0` | 1 | frame kind `4` |
| `1` | 1 | flags: bit 0 valid fix, bit 1 speed available, bit 2 accuracy available, bit 3 current source sample, bit 4 automatically-paused phase; bits 5...7 zero |
| `2` | 2 | active workout session token, `UInt16LE` |
| `4` | 4 | producer sample sequence, nonzero `UInt32LE` |
| `8` | 2 | speed in centimetres/second, `UInt16LE` |
| `10` | 2 | horizontal accuracy in decimetres, `UInt16LE` |
| `12` | 2 | sample age at send time in milliseconds, `UInt16LE` |
| `14` | 2 | persisted producer epoch, nonzero `UInt16LE` |

The token and confirmed running/automatically-paused phase must match retained
workout state. Duplicate or regressing sequences, old epochs, malformed flags,
and unauthenticated frames do not mutate evidence. Lifecycle changes clear the
retained motion sample. Firmware qualifies the source at three-second freshness
and `12.5 m` maximum horizontal uncertainty; candidate time comes from distinct
sample capture times, with a three-second maximum gap. No coordinates are
included.

The direct Watch writer compares the token, producer epoch and sample sequence
against its last submitted motion frame before each ATT write. Repeated workout
heartbeats cannot resend the same sample just because its flags or age changed;
older sequences and epochs are also skipped using the firmware's wrapping serial
order. Queue admission, replacement and expiry do not advance this baseline.
Resetting the connection clears it so an authenticated reconnect can resynchronize
the latest retained sample, subject to the normal freshness check. Finishing a
workout also clears it and discards that workout's pending motion: firmware treats
`Starting` after a finished session as a new session even when the random token
collides, so the next workout's serially older random epoch remains deliverable.

iOS coalesces numeric changes to at most one update per second and sends
state/token and fresh-to-stale transitions immediately. Every new-contract
publication contains a core and extended frame stamped with the same cycling
generation; changes and heartbeats are therefore applied as one coherent pair.
The pair is sent at least every five seconds, including while paused or stale.
Both latest frames are resent after an authenticated reconnect. Current live
sessions set source flag bit `5`; an `ending` state that is currently awaiting
its authoritative final Watch snapshot also sets bit `5` while keeping numeric
fields unavailable.
Stale or disconnected live sessions preserve their state and token but send
unavailable numeric fields with all source flags, including bit `5`, clear.
Authoritative ended summaries retain final numeric values until an explicit
idle frame, a newer session, or device reboot.

Firmware decodes native and `WTLM` frames through one authenticated parser and
keeps the resulting workout state in RAM, separate from legacy `2A72` GPS
telemetry. For correlated generation `1...3` publications, malformed,
mismatched, partial, or wrong-generation frames leave the last coherent workout
state unchanged. A generation `1...3` core is staged and
becomes visible only after a valid extended frame with the same token and
generation arrives. This also lets a complete authenticated pair for a newer
terminal session replace an older retained session without exposing partial
state. Same-token state changes follow the shared workout transition matrix;
ending, ended, and failed cannot regress to a live state. A starting core after
an ended or failed snapshot is treated as an explicit new-session boundary so
a valid 16-bit token collision cannot hide the newer workout. If authentication
resynchronizes a colliding newer workout after it has crossed any transition
that would otherwise be invalid from a retained ending/ended/failed state,
firmware also accepts the complete correlated pair as a replacement, but only
when extended bit `5` proves that the resynchronized snapshot is current. This
includes active, ending, and cross-terminal outcomes. Partial or stale
same-token pairs leave the retained terminal snapshot unchanged. A live core
becomes stale after 10 seconds without a confirmed current
pair; Ride Stats then marks the Watch link lost and suppresses stale speed while
retaining the last received non-speed values. An all-unavailable active core is
held without refreshing freshness until its matching extended frame arrives.
Extended bit `5` set means the current snapshot genuinely has no available
metrics, so firmware clears the old values without marking the link stale. Bit
`5` clear on a correlated pair with every field unavailable marks upstream
transport loss immediately and retains the last snapshot. Explicit idle clears
the workout state. Ended summaries remain visible until idle, a new session, or
reboot. Successful local authentication
starts a transactional resynchronization: firmware keeps displaying the prior
RAM snapshot until a complete valid replacement core/extended pair arrives,
then swaps the pair atomically. A missing, malformed, partial, or disconnected
resynchronization therefore cannot erase the retained snapshot. GPS updates
continue to populate the legacy ride fields and cannot clear or overwrite Watch
workout state.

Ride Stats uses the Watch workout state whenever a non-idle core frame has been
accepted, otherwise it displays the legacy GPS ride fields. Its single page
shows speed, current heart rate and zone, distance, and elapsed time. The bottom
row shows altitude and route remaining when neither power nor cadence is
available. One available power or cadence metric replaces altitude; when both
are available, power and cadence replace altitude and route remaining.
Unavailable non-adaptive values display as `--`. Existing short-tap and hardware
screen cycling remain unchanged.

## Ride Automation (`9D7B3F30-3F6A-4D1C-9F6D-1FBF0E8B1004`)

Ride automation is enabled in the production profiles, while the physical
false-start, recovery, and board-stability gates in
[the historical implementation plan](https://github.com/seichris/open-bike-computer/blob/d43ef487db3a85691d186067fb78f1d0952ca877/docs/plans/automatic-ride-detection-implementation-plan.md) remain open.
Production advertises CAP2 bit `15` and runs the bounded control path. Manual
`WREQ` and workout telemetry remain available.

The native characteristic carries authenticated notifications and writes on
ownership-v2 channel `7`. A cached GATT table uses:

```text
"RAUT" | 52-byte RAUT frame
```

The native protected wire frame is 74 bytes; the protected fallback is 78
bytes. Native and fallback paths unwrap authentication before entering the same
strict parser. Feature-channel decoding always requires both the transport and
ownership sessions to be authenticated; only the ownership handshake entry point
admits plaintext. This includes navigation and settings multiplexing.

Queue admission is provisional. Every automation frame carries the admission
session and lease generations. The runtime revalidates them under the ownership
mutex immediately before applying the command, serializing application against
release, expiry, disconnect, and revocation. Configuration becomes durable only
after this check and successful persistence. Flash writes (configuration and
start suppression) run after the ownership mutex is released, because BLE host
callbacks wait at most 100 ms for it; the single runtime consumer finishes them
before it dequeues the next command, so command order is unchanged. A disconnect
before application invalidates configuration and live controls alike; the
controller retries or resynchronizes on the new lease. Responses are generated
by that consumer, the configuration acknowledgement after persistence, and sent
after unlocking, still fenced to its original session/lease.

Notifications select a subscribed channel before encryption: native RAUT first,
otherwise navigation fallback, only if the cached peer MTU fits the protected
frame. Host callbacks maintain subscription snapshots; producers do not query
NimBLE. No subscribed channel, insufficient MTU, or a full queue causes failure
for protocol retry. Queue admission is not delivery or application confirmation.

Frames use little-endian numeric fields:

| Offset | Size | Field |
| ---: | ---: | --- |
| `0` | 1 | protocol version, exactly `2` |
| `1` | 1 | message kind |
| `2` | 1 | transition: `0` none, `1` start, `2` pause, `3` resume |
| `3` | 1 | origin: `0` unknown, `1` manual, `2` automatic |
| `4` | 1 | result |
| `5` | 1 | start mode: `0` off, `1` ask, `2` automatic |
| `6` | 1 | Auto-Pause, exactly `0` or `1` |
| `7` | 1 | alert mode: `0` sound+haptic, `1` haptic only, `2` visual only |
| `8` | 4 | non-zero device ride generation, `UInt32LE` |
| `12` | 4 | decision sequence, `UInt32LE` |
| `16` | 2 | normalized evidence mask, `UInt16LE` |
| `18` | 2 | non-zero detector profile version, `UInt16LE` |
| `20` | 16 | Watch session UUID in RFC 4122 byte order; all zero when no session exists |
| `36` | 4 | decision watermark or configuration generation, by kind |
| `40` | 4 | boot-local seconds when the transition candidate began |
| `44` | 4 | sender boot-local seconds when the frame was emitted |
| `48` | 2 | source-health mask: bit 0 wheel, bit 1 cadence, bit 2 GPS, bit 3 IMU |
| `50` | 1 | acknowledged kind for kind `2`; otherwise zero |
| `51` | 1 | reserved, exactly zero |

Kinds are `1=decision`, `2=acknowledgement`, `3=confirmation`,
`4=configuration`, `5=configurationAck`, `6=resynchronize`,
`7=promptResponse`, and `8=cancellation`. Decision, acknowledgement,
confirmation, prompt response, and cancellation require a non-zero decision
sequence. Acknowledgements set offset `50` to `1` for a decision or `7` for a
prompt response, preventing one retry stream from acknowledging the other.
Results are `0=none`,
`1=accepted`, `2=rejected`, `3=Watch unavailable`, `4=stale`, and `5=session
mismatch`. Unknown enums, invalid booleans, zero generations/profile versions,
non-zero reserved bytes, or a wrong frame length reject the whole frame.

### Decision and confirmation lifecycle

The ESP32 is the evidence authority but never treats a notification as proof
that HealthKit changed state:

1. It emits one automatic decision identified by device ID, ride generation,
   and decision sequence, retaining only that current unconfirmed decision.
2. iPhone deduplicates the identity and sends an acknowledgement after
   admission. Ask mode shows the same prompt on iPhone and the bike computer.
3. A response from either prompt surface uses kind `7` with the original
   identity and result `accepted` or `rejected`. The receiving peer ACKs that
   response before iPhone launches or dismisses the Watch flow. A device-side
   **Not Now** already recorded for the identity rejects a delayed iPhone
   acceptance, so rejection cannot be crossed by the launch handshake.
4. iPhone sends a later confirmation only after the authoritative Watch
   snapshot reports the requested state and automatic origin. A detected start
   is annotated with a durable Watch recovery record before it is confirmed.
5. If fresh evidence contradicts an admitted decision before confirmation, the
   device sends kind `8` with result `stale`. The phone stops the pending flow,
   but never ends or discards a workout that may already have started.

Workout telemetry contradicts an unconfirmed pause or resume decision only
when it describes the requested change itself:

- a terminal or idle session, or an origin frame naming a different Watch
  session;
- the requested state, or the paused state a resume started from, with a
  `manual` or `system` origin;
- the session returning to the state the decision started from after the
  device has seen it reach the requested state, whatever the origin; or
- an origin that is still `unknown` five seconds after the device first saw it
  for that state.

The origin of the running state a pause decision started from is not evidence:
it describes an older transition, such as the rider's manual start. Watch
reports `unknown` while it durably writes the marker for an automatic
transition it has been asked to apply, and a state change clears the origin
until its frame arrives. The device treats a paused session with an absent or
`unknown` origin as confirmation pending for five seconds from when it first
sees that state, and restarts that wait once, when the origin first reads
`unknown`, because the origin frame can arrive late. It keeps
its previous confirmed lifecycle, so the window is read neither as the rider's
pause nor as a state to resume from. An absent origin never contradicts on its
own; the 30-second decision deadline bounds that wait. A start decision is
contradicted by any confirmed `manual`, `system`, or `unknown` start.

The device retries its current decision or prompt response at bounded
exponential intervals. A matching ACK stops transport retry but retains the
logical decision until confirmation. A matching rejection or retry exhaustion
clears it and applies detector suppression. A contradiction clears it; when
the confirmed lifecycle did not change, it also applies that suppression so
the detector does not keep waiting on a decision nobody is delivering. An
automatic resume is accepted only for an automatically paused matching Watch
session; a manual pause cannot be crossed.

### Configuration and reconnect

Configuration uses offset `36` as an RFC 1982-style 32-bit serial generation.
Firmware normalizes and persists start mode, Auto-Pause, and alert mode in NVS,
then returns kind `5` with the stored values and generation. Stale generations
cannot replace newer settings. An authenticated newer edit made on the bike
computer is adopted by iPhone; an iPhone edit advances the same serial and is
then synchronized back to both the device and Watch.

After authentication or app relaunch, both peers exchange kind `6`. The device
reports its current ride generation and outstanding decision sequence at
offset `36`; the current lease holder reports its decision watermark and full
Watch session UUID. Replayed or out-of-order decision identities cannot control a
newer Watch session. Candidate evidence and raw IMU/location samples remain
RAM-only; configuration and confirmed origin metadata are the only durable
device automation state.

## Map Settings (`2A73`)

Little-endian binary packet:

```text
SettingID: UInt8
Value: Int32
```

Current setting IDs:

| ID | Meaning | Range |
| --- | --- | --- |
| `1` | Map minimum polygon size | `0...50` |
| `2` | Map detail level | `0` low, `1` medium, `2` high |
| `3` | Map route line width | `2...48` |
| `4` | Legacy display rotation | Ignored. Rotation is fixed by firmware target: 90° on the 1.75-inch device and 0° on the 2.06-inch device. |
| `6` | Map rotation mode | `0` north-up, `1` course-up |
| `7` | Map zoom level | `0...5`; firmware renders `1...5` and draws a stored `0` at `1`, so the app offers `1...5` |
| `8` | Map visibility and global navigation-overlay mask | bit 0 buildings, bit 1 parks/green space, bit 2 paths/footways, bit 3 major roads, bit 4 residential/other local roads, bit 5 water, bit 6 railways, bit 7 other areas, bit 8 route overlay, bit 9 current position marker, bit 10 service roads, bit 11 tracks, bit 12 extended-mask marker, bit 13 topographic contours, bits 18-22 shops, restaurants/cafes, public toilets, gas stations, and bicycle shops/repair respectively |
| `9` | Map street width | Absolute rendered width is `1...24` px. The wire value remains `width - 4` (`-3...20`) so older apps that send a boost remain compatible. |
| `10` | Map current-position marker scale | `1...5`; default is `2`, so the map position marker renders at twice its original size. The firmware shows a route-blue dot when no route is loaded and a route-blue arrow while navigating. Both shapes are rendered at their final display resolution. |
| `11` | Tap to switch screens | `0` disabled, `1` enabled. When enabled, a short tap cycles the device through the enabled main screens. Map drags and long presses are ignored by this shortcut. |
| `12` | Device brightness | Whole-number percent. Firmware clamps the signed value to `5...100`, saves the normalized value in NVS, and applies it from the display task. First boot defaults to `100`; the saved value is restored across reboot and display sleep/wake. |
| `13` | Enabled main screens mask | bit 0 Map, bit 1 Navigation, bit 2 Ride Stats, bit 3 Map + Navigation, bit 4 Battery Status; optional bit 5 World Radio, bit 6 Elevation and bit 7 Nearby only in qualifying firmware. Invalid or empty masks fall back to the five ordinary screens, not the opt-in screens. Existing four-screen configurations enable Battery Status once during migration, after which it remains user-toggleable. |
| `14` | Default main screen | `0` Map, `1` Navigation, `2` Ride Stats, `3` Map + Navigation, `4` Battery Status; optional `5` World Radio, `6` Elevation and `7` Nearby. Invalid or disabled defaults prefer Map + Navigation, then the first enabled fallback screen. |
| `15` | Automatic sleep timeout | Idle seconds before deep sleep. Values are `60`, `120` (default), `300`, `600` and `0` (Never). Unclaimed devices get at least 600 seconds unless set to Never. A connection alone no longer prevents sleep. Older firmware counts only disconnected time. See [whole-device sleep](firmware-power-management.md#automatic-sleep). |
| `16` | Map + Navigation minimum polygon size | `0...50` |
| `17` | Map + Navigation detail level | `0` low, `1` medium, `2` high |
| `18` | Map + Navigation route line width | `2...48` |
| `19` | Map + Navigation zoom level | Same values as ID `7` |
| `20` | Map + Navigation feature visibility mask | feature bits and the extended-mask marker use the same meanings as ID `8`; navigation overlay bits remain global via ID `8` |
| `21` | Map + Navigation street width | Absolute rendered width is `1...24` px, encoded as `width - 4` (`-3...20`) for compatibility. |
| `22` | Map + Navigation current-position marker scale | `1...5` |
| `23` | Connected phone battery level | transient whole-number percentage `0...100`; iOS sends it after authentication and whenever the phone battery level changes. Firmware clears it on disconnect. |
| `24` | Connected phone charging state | transient `0` not charging, `1` charging; iOS sends it after authentication and whenever the public battery state changes. Firmware clears it on disconnect. |
| `25` | Map + Navigation bird's-eye view | `0` disabled, `1` enabled; defaults to enabled and is persisted as `navBirdEye`. The projection is effective whenever Map + Navigation is visible, including before a route starts. |
| `26` | Map + Navigation bird's-eye perspective | `0` Gentle, `1` Standard, `2` Strong, `3` Very Strong, `4` Maximum; defaults to Standard and is persisted as `navBirdTilt`. This changes the shared projection strength for the map, route, and position marker. At extreme zoom/viewport combinations, firmware eases the requested strength only as much as needed to stay within the four-block renderer budget. |
| `27` | Map street-label density | `0` off, `1` major roads, `2` balanced, `3` all roads; defaults to balanced |
| `28` | Map street-label language | `0` local, `1` preferred, `2` local + preferred; defaults to local + preferred |
| `29` | Map street-label size | `0` small (18 px), `1` standard (22 px), `2` large (26 px); defaults to small |
| `30` | Map street-label orientation | `0` follow roads, `1` keep upright; defaults to keep upright |
| `31` | Map + Navigation street-label density | Same values as ID `27` |
| `32` | Map + Navigation street-label language | Same values as ID `28` |
| `33` | Map + Navigation street-label size | Same values as ID `29` |
| `34` | Map + Navigation street-label orientation | Same values as ID `30` |
| `35` | Map + Navigation 3D buildings | `0` flat footprints, `1` LoD1 walls and roofs in the bird's-eye Map + Navigation view; defaults to enabled and is persisted as `nav3DBuild` |
| `36` | Automatic display off | `0` disabled, `1` enabled; defaults to enabled and is persisted as `autoDisplayOff`. When enabled, the connected display uses the configured inactivity timeouts (15 seconds before dimming and 45 seconds before panel off by default), except for navigation, workout, transfer, or attention holds. |
| `37` | Map + Navigation rotation | `0` North Up, `1` Course Up; defaults to Course Up and is persisted as `navRotation`. |
| `38` | Display inactivity timeouts | Atomic `Int32LE` pair: low 16 bits are seconds before dimming and high 16 bits are seconds before panel off. Defaults are `15` and `45`. Firmware accepts dim `5...600`, off `10...3600`, and requires off to be at least five seconds later than dim. The pair is persisted as one NVS value. |
| `39` | Friend marker size | Percent of the normal friend marker, clamped to `100...300`; defaults to `100` and is persisted as `friendScale`. One global value for every map screen (Map, Map + Navigation and terrain/topographic Map instances); portraits, initials, distances and grouped counts scale together around the rider. The iPhone offers `100`, `125`, `150`, `200`, `250` and `300`, uses the same value for its own map, and sends it only after extended capability bit `1`. |
| `40` | Map + Navigation battery saving | See the CAP2 TLV type `6` description below: `0` keeps the rider arrow fixed over a moving map, `1` moves the arrow over a map held between redraws. |
| `42` | Device language | The language the device draws its own text in, one `LanguageId`: `0` English, `1` German, `2` Spanish, `3` French, `4` Italian, `5` Simplified Chinese, `6` Traditional Chinese (`device_language.languages` in the contract; numbers never change, new languages are appended). An unknown value, or a language this image has no table for, is English. Firmware stores the language it applied as `language` in the `mapSettings` namespace (written only when it changes), applies it at boot before the first screen, and sets it back to English when the owner is removed. iOS sends it to firmware with extended bit `14` after capability negotiation and again when the app's language or the rider's Bicino language choice changes; the Bicino language picker stores an override per paired device. The default follows the app. Unsupported choices resolve to English. A change refreshes live labels and the stored destination status on the UI task. |
| `41` | Local time | The phone's local wall-clock rule for the Clock screen, as one `Int32LE`: bits 0-15 are the signed UTC offset in minutes (`-720...840`, daylight saving included) and bit 16 selects a 12-hour face; any other bit set, or an offset outside the range, is rejected. Persisted as `localTime` so the face is right before the phone reconnects; the RTC and system clock stay UTC. iOS sends it after capability negotiation to firmware that advertises screen type `10`, and again when the phone's time zone, daylight-saving offset or 12/24-hour style changes. Firmware without the Clock screen ignores it and stores nothing. A device that stays disconnected across a daylight-saving change is one hour off until the next connection. |
| `43` | Map colors | `0` Night (dark), `1` Day (light); any other value is ignored. One global value for every map screen, persisted as `mapTheme`; a missing or damaged value is Night. Firmware that accepts it reports the current value in CAP2 TLV type `8`, described below. Firmware without that record ignores the setting. |

iOS resends a state setting whose acknowledged write fails at the ATT layer:
at most three attempts in total, one second apart, with the same value and
only on the connection whose write failed. A newer value for
the same ID supersedes the retry. The legacy reboot command (ID `5`) is
never resent.

In a dense scene, firmware reserves its bounded extrusion workspace from the
nearest eligible buildings outward, preserves global back-to-front drawing,
and renders overflow records as flat roofs. One oversized viewport therefore
does not flatten every otherwise-visible building.

The app presents label visibility as a separate switch from density. It keeps
the selected `1...3` density in the screen profile and sends density `0` while
that switch is off. Map defaults to labels on; Map + Navigation defaults to
labels off while retaining balanced density, local + preferred language, small
text, and keep-upright orientation for use if labels are enabled later.

The settings list and the device's tap/PWR-button cycle use this screen order:
Map + Navigation, Ride Stats, Map, Navigation, then Battery Status.

Setting ID `12` has no application-level acknowledgement or readback packet.
An acknowledged GATT write confirms transport delivery only, not persistence or
panel application. The app retains the normalized value locally and sends it
again after every authenticated reconnect. Brightness updates do not invalidate
or rerender the map.

Feature visibility toggles are authoritative for their classes. Detail level
controls small-area density without overriding the visibility mask: high uses
the explicit Min Polygon Size, medium applies at least a 12px floor, and low
applies at least a 24px floor. For example, the Buildings toggle can show or
hide buildings at any detail level. IDs `1`, `2`, `3`, `7`, `8`, `9`, and `10`
form the Map screen profile. IDs `16...22` form the independent Map +
Navigation profile. On firmware upgrade, missing Map + Navigation values inherit
the persisted Map values. Map rotation mode remains Map-only; Map + Navigation
automatically uses course-up while navigating. Route and current-position
overlay visibility remains shared by both profiles.

Setting ID `25` is separately capability-gated and does not change the
`16...22` independent-profile range. The ordinary Map screen and Map +
Navigation with bird's-eye disabled remain flat. When bird's-eye is enabled,
Map + Navigation uses one projection snapshot before and during guidance for
vector features, route geometry, and the current-position marker so all three
layers stay aligned.

Fresh Map profiles default to high detail, zoom level `3`, a `4` px route line,
`4` px streets, and a `2x` position marker. Fresh Map + Navigation profiles
default to low detail, zoom level `3`, a `15` px route line, `4` px streets, a
`2x` position marker, and only Major Roads, Residential & Local Roads, and
Water, and Buildings visible. Existing customized profiles keep their saved values; profiles
that still exactly match the former recommendations migrate once.

Apps that support the extended visibility classes set marker bit `12`. Without
that marker, firmware preserves the legacy behavior by applying bit `4` to both
local and service roads and bit `2` to both paths and tracks.
Legacy v1 map blocks do not contain feature type IDs, so the renderer also
combines Local with Service and Paths with Tracks for those blocks. Downloading
a current v2 map is required for independent road-class visibility.
POI visibility bits `18...22` are sent only after authenticated CAP2 extended bit `3`
negotiation. Fresh Map profiles enable all five; fresh Map + Navigation profiles
disable all five. Older firmware receives no POI bits and saved choices remain
available for a later capable connection. Nearby uses an independent transient
category selection and never rewrites either saved visibility mask.

Visibility bit `13` controls FMB5 topographic contours independently for Map
and Map + Navigation. It remains off in fresh profiles. iOS exposes and sends
the bit only when CAP2 bit `30`, an active contour-containing renderer target
`4` or `5`, topography profile `1`, and a healthy active contour section all agree. Firmware preserves the bit
through configurable-screen round trips and ignores it for older blocks. This
source contract does not by itself enable production generation or establish
physical performance qualification.

## Configurable screen instances

Clients at version `24` can negotiate CAP2 feature bit `26` and TLV type `2`.
The feature is advertised only after the firmware configuration store and the
dedicated characteristic both initialize. The 14-byte TLV value is:

```text
Schema: UInt8 (=1)
MaximumInstances: UInt8 (=16)
MaximumNameBytes: UInt8 (=24)
RideStatsSlotCount: UInt8 (=7)
SupportedScreenTypes: UInt32LE
SupportedRideStatsWidgets: UInt32LE
MaximumDocumentBytes: UInt16LE (=4096)
```

Screen types are `0=Map`, `1=Navigation`, `2=Ride Stats`, `3=Map +
Navigation`, `4=Battery Status`, optional `5=World Radio`, `6=Elevation`,
`7=Nearby`, `8=Speed`, `9=Power & Cadence`, `10=Clock`, and `11=Music`. Every firmware profile, production
included, advertises the two gauge screens as opt-in instances with
version-only payloads. Legacy settings 13 and 14 cannot select them. Speed displays the current and average speed in km/h. Power &
Cadence displays current watts and rpm, elapsed time, and the mean of the
cadence readings received by the device while running (one per workout second
with data, including zero). Gauge ranges are 50 km/h, 600 W, and 140 rpm.
Above those ranges the ring stays full while the number continues to update.
Missing live metrics show a dash and an empty ring.

Clock (`10`) is enabled in new configurations with a version-only payload,
advertised by every profile like the gauges; legacy settings 13 and 14 cannot
select it. The face shows the local time, the weekday and date, and today's
sunrise and sunset. Local time is the UTC system clock plus the offset from map
setting `41`; until a phone has sent one the face shows UTC and labels it. An
RTC that was never set shows `--:--` and "Waiting for time". Sunrise and sunset
are computed on the device (NOAA solar equations, within about a minute) for
the local date at the last position received from the phone or the receiver
since boot. They show `--:--` before any position or UTC offset is known and
during polar day and night. The position is not stored across a restart.

Music (`11`) is enabled in new configurations with a version-only payload,
offered to authenticated owners using client version 42 or later outside
maintenance mode. The standard 1.75-inch and 2.06-inch AMOLED development
and production profiles enable two links and Music. The 1.75-inch GNSS
variant enables Music only in development. E-paper and random-identity
profiles exclude it. Legacy settings 13 and 14 cannot select it.
It is the one feature that uses the Bluetooth
Security Manager. The screen shows the player, track title and artist, a
position bar with elapsed and total time, and previous, play/pause and next
buttons. None of this passes through the Bicino app or the services in this
document: the device is a GATT client of the iPhone's own Apple Media Service
(`89D3502B-0F36-433A-8EF4-C502AD55F8DC`) on the existing connection.

- iOS offers that service only to a bonded accessory. No attribute of this
  device requires encryption, so pairing never starts on its own, and bonding
  stays switched off except between a Security Request this firmware sends on
  the owner's authenticated session and its result. A central that asks to
  pair at any other time gets an unbonded pairing that stores nothing, exactly
  as in firmware without the screen. A scoped Apple Watch ride session never
  starts the media link.
- While a Music instance is enabled and the owner's session is up, a phone
  with a stored bond is asked to encrypt silently. Without a bond the screen
  shows a Pair button; only a tap on it sends the Security Request that makes
  iOS show its Bluetooth Pairing Request (Just Works, LE Secure Connections).
  Declining leaves the button. A phone that has forgotten the Bicino in
  Settings > Bluetooth while the device still holds the bond is asked to pair
  again on its next owner session.
- Once encrypted, the device finds the service, subscribes to Remote Command
  and Entity Update, and requests Player (name, playback info) and Track
  (artist, album, title, duration). It retries a missing service three times,
  two seconds apart. Commands are written to Remote Command.
- The service carries no artwork. The UI fonts are ASCII: accented Latin
  letters are folded to their base letter and other scripts cannot be drawn
  (a title with nothing drawable shows "Now playing").
- Bond lifetime. iOS encrypts every later connection to a bonded accessory
  and refuses to connect ("Peer removed pairing information") once the
  accessory's half is missing. Older one-link Music firmware kept bonds
  across restarts. Two-link firmware migrates them as described above.
  Profiles without Music, including older one-link production firmware,
  clear bonds at boot. After switching to such a profile, forget the
  corresponding accessory in iOS Settings > Bluetooth to reconnect. Erasing
  settings also removes the advertised identity, so iOS sees a new accessory.
- Changed attribute table. iOS keeps the attribute table of a bonded accessory
  between connections and reads it again only after a Service Changed
  indication (`2A05` in the Generic Attribute service, which the stack
  registers ahead of the navigation service). After its GATT server starts
  and before it advertises, Music firmware fingerprints the registered table
  (every service's handle range and the order, properties and descriptors of
  its characteristics) and compares it with the value stored in NVS
  (`gattTable/print`). When they differ (a build with a different table was
  flashed, the first boot of this firmware, or a maintenance boot, which
  leaves out three characteristics) it deletes the stored subscriptions other
  than those to Service Changed, because they name handles of the previous
  table, and owes every bonded phone an indication over the whole handle
  range. The stack sends it once that phone's link is encrypted. The phones
  still owed one are listed in NVS (`gattTable/owed`) until each acknowledges
  it, so a phone that stays away over several boots still gets it, and a boot
  with an unchanged table indicates only to the phones on the list. The list,
  not the stack's stored record, decides: it is saved before any Service
  Changed record is changed, every boot makes the records agree with it, and
  an owed phone without a record (it never subscribed, or a write failed)
  gets one written. A flash write that fails or is cut off by a power loss is
  therefore repaired on a later boot, and the new fingerprint is stored only
  once the old subscriptions are gone and the list is saved, so a boot that
  could not finish is repeated. (The stack's own store keeps the record's
  flag in RAM only; the firmware rewrites the record to store it, and on the
  acknowledgement rewrites that phone's record to clear it.) A phone without
  a bond discovers the table on every connection and gets no indication.
- App. On `peripheral(_:didModifyServices:)` the app ends the connection, and
  the ordinary reconnect discovers the new table and subscribes again. It
  does so whichever services iOS lists as invalidated, because the device
  only ever indicates its whole table. A callback for a link the app is
  already ending is ignored, and so is an authentication failure reported by
  a link the app is replacing. A session with no ordinary reconnect (for
  example a Bicino being added) connects to the same Bicino again itself, and
  a registration starts over on the new connection: a comparison code already
  on screen is withdrawn and the Bicino issues a new one. A repeated
  indication is rate-limited, not stopped: after two such reconnects within
  30 seconds the app keeps the connection when iOS lists no invalidated
  service, and otherwise waits until the oldest of the two is 31 seconds old
  and reconnects then. It asks iOS for background time for that wait and
  reconnects early if iOS ends the background time first. Each
  table change therefore costs a bonded phone one extra reconnect. On
  dual-slot production firmware, budget for one reconnect on entry to the
  single-link maintenance boot and another on return to normal operation.
  Single-slot developer firmware changes its table only when flashed.
  For a bonded phone the stack also restores stored subscriptions when the
  link is encrypted, before the app writes them again.
- Checked on a 1.75-inch board with an iPhone 13 Pro (2026-12-10): the Pair
  button and the iOS pairing dialog, Music after a restart without a new
  dialog, and two table changes (an extra characteristic flashed in and out).
  Each time iOS already had a Service Changed subscription, encrypted the
  link by itself without the Music screen open, acknowledged the indication,
  and the app reconnected once and rediscovered the table. Not yet checked:
  what the app can still write to cached handles in the moment before the
  indication arrives (the device rejects frames that fail its checks), a
  table change while a Bicino is being added, and the 2.06-inch board. Until
  then treat a phone paired for Music as experimental; forgetting the Bicino
  on the iPhone clears its cache.

Nearby is advertised in `SupportedScreenTypes` only by the
POI-enabled development firmware; production keeps it hidden pending hardware
acceptance. Multiple instances may use the same type.
Each instance has a nonzero stable `UInt32` ID, an independent enabled flag and
name, and type-specific payload. The ordered enabled instances define the
device's tap/PWR-button cycle; `DefaultInstanceID` must identify an enabled
instance.

The schema-1 document is CRC-protected and bounded to 4096 bytes:

```text
"SCV1" | Schema: UInt8 | InstanceCount: UInt8 | DefaultInstanceID: UInt32LE
repeat InstanceCount times:
  InstanceID: UInt32LE | Type: UInt8 | Flags: UInt8
  NameLength: UInt8 | PayloadLength: UInt16LE | UTF8Name | Payload
DocumentCRC32: UInt32LE
```

In SCV1 Map and Map + Navigation profiles, visibility bit `23` **disables**
3D Map Details for that screen. Existing profiles have the bit clear and keep
the firmware default. This flag is independent of 3D Buildings and terrain.
Nearby and legacy global map settings do not use it. Profile lengths stay
unchanged. Only send the bit when CAP2 extended bit `15` was negotiated.

Firmware omits the bit from snapshots for older clients and computes the CRC
over the bytes sent. When those clients save, firmware preserves the setting
by instance ID and type, including across reorder. A new ID starts with details
on. The acknowledgement and retry check use the uploaded CRC. Storage uses
the CRC of the restored document. Before downgrading firmware to a version
that rejects bit `23`, turn details on for all screens and save. Otherwise
the old firmware may fall back to an earlier configuration or legacy defaults.

Flag bit `0` means enabled; other flag bits are invalid. Navigation and Battery
Status payloads contain only payload version `1`. Map, Nearby, and Map + Navigation
payloads carry the complete independent map profile (detail, widths, zoom,
visibility, labels, rotation, and the type-specific bird's-eye fields). Map +
Navigation appends its independent rotation byte (`0` north-up, `1` course-up)
after the 3D-buildings flag, then its Show Street Name flag (`0` off, `1` on)
and its Turn Panel Size (`1` to `6`), for a 21-byte payload. A pre-integration
18-byte payload is accepted with the legacy course-up default, an 18- or
19-byte payload shows the street name, and an 18-, 19- or 20-byte payload has
the default size `5`. Firmware that reads the street-name flag advertises CAP2 extended bit
`10` (`map_navigation_street_name`, client version `39`); firmware that also
reads the size advertises bit `11` (`map_navigation_guidance_size`, client
version `40`) and always returns 21 bytes. iOS sends the 20th byte only when
bit `10` is advertised and the 21st only when bit `11` is, since older firmware
accepts only 19 or 20 bytes. The returned layout is not tailored to the client
version, so an app before client version `40` cannot read it from such
firmware; older apps are not supported. Firmware moved back to a version
before the size cannot read a stored 21-byte layout either, and builds a new
one from its map settings as on a first start. The orientation control
is effective only when the device also advertises bit `24`; production retains
its existing hardware-qualification gate. Ride
Stats uses payload version `1`, layout kind `1`, slot count `7`, then seven
widget IDs. Widget IDs are `0=Empty`, `1=Speed`, `2=Heart Rate`, `3=Heart-Rate
Zone`, `4=Distance`, `5=Moving Time`, `6=Elapsed Time`, `7=Altitude`, `8=Route
Remaining`, `9=Power`, `10=Cadence`, `11=Average Speed`, `12=Maximum Speed`,
`13=Calories`, `14=Average Heart Rate`, and `15...16=Smart Metric 1...2`.
At least one Ride Stats slot and one screen instance must be visible.

All transfer messages use protected channel `8`. iOS uses acknowledged GATT
writes and queues every upload batch atomically. Chunk count is at most 160 and
in-order reassembly expires after five seconds:

```text
Read:     "SCRQ" | RequestID: UInt32LE
Upload:   "SCUP" | RequestID: UInt32LE | BaseRevision: UInt32LE |
          ChunkIndex: UInt8 | ChunkCount: UInt8 | Bytes...
Download: "SCDN" | RequestID: UInt32LE | Revision: UInt32LE |
          ChunkIndex: UInt8 | ChunkCount: UInt8 | Bytes...
Ack:      "SCAK" | RequestID: UInt32LE | Result: UInt8 |
          Revision: UInt32LE | DocumentCRC32: UInt32LE
```

Acknowledgement results are `0=Applied`, `1=Conflict`, `2=Malformed`,
`3=Unsupported`, `4=Persistence Failed`, `5=Busy`, and `6=Unauthorized`.
Applied acknowledgements echo the committed document CRC and the new nonzero
revision. Firmware rejects stale `BaseRevision` values without partial changes,
and remembers a bounded set of completed request IDs so a repeated transfer is
idempotent.

Persistence uses CRC-checked A/B document slots, an active-head record written
after the inactive slot verifies, and a mirror-transaction marker for the
legacy settings projection. On first boot it migrates the five legacy screen
types in their existing order and enables Clock and, on supported two-link
profiles, Music. Pairing still requires tapping Pair. Existing documents keep
their saved instances and toggles. The app lists missing supported screens as
off without writing a new document just to display them.
Older apps continue to read and write setting
IDs `13` and `14`; those values project to the primary instance of each type
and are imported back into the schema-1 document after a short debounce. New
apps keep an acknowledged per-device cache, always request a fresh snapshot on
connect, preserve unsaved same-device edits across a transient reconnect, and
offer an explicit choice after a revision conflict.

### Screen activation

Clients at version `36` can negotiate CAP2 extended feature bit `6`
(`screen_activation_v1`). Firmware advertises it only beside bit `26`, because
activation selects configured instances and uses the same owner-only protected
channel `8` and characteristic. It shows a screen immediately and never edits
the document, its revision or the default screen. The iPhone uses it for Siri
and Shortcuts actions such as "Open Map screen" and "Next screen". Every
firmware profile advertises bit `6` and decodes `SCSW`. Before 2026-11-22 only
development profiles (`FIRMWARE_DIAGNOSTICS=1`) did. Older production firmware
keeps the bit clear and ignores `SCSW` frames, so its screens change only by
button or tap, and the iPhone answers that the firmware can't switch screens
from Siri yet.

Physical board checks:

- 1.75-inch developer profile: passed on 2026-11-22 on `waveshare-175-b`,
  running the `WAVESHARE_AMOLED_175` developer profile from `381e07c8`
  (attested flash). `BOOT_META` was not captured, so the running image's
  identity was not confirmed independently. Siri on an iPhone with Bicino Dev
  `8a001ed6` switched the board's screen with "Open Map screen" or "Next
  screen". This qualifies only that developer image.
- 1.75-inch production profile: open. No production image with activation has
  run on a board yet. The maintainer chose to enable it on the strength of the
  developer-profile check. Repeat the check on a production image before the
  next 1.75 factory image.
- 2.06-inch and ePaper 3.97: not checked on any profile. On 2026-11-22 the
  maintainer accepted the residual risk of enabling it in their production
  profiles before that check, so it does not block their images. Repeat the
  check on each board when it is next on the bench.

```text
Request: "SCSW" | RequestID: UInt32LE | Action: UInt8 | TypeCount: UInt8 |
         ScreenType: UInt8 x TypeCount
Result:  "SCSR" | RequestID: UInt32LE | Result: UInt8 |
         ActiveInstanceID: UInt32LE | ActiveScreenType: UInt8
```

Actions are `0=Show Types`, `1=Next` and `2=Previous`. Show Types carries one
to four screen types in preference order; Next and Previous carry none and
follow the BOOT and PWR buttons exactly, including Nearby's map-to-picker step.
For Show Types, a visible enabled instance whose type is in the list is kept;
otherwise each type in order is searched from the visible instance onward in
cycle order, and the first enabled match is shown. The iPhone asks for Map
with `[Map, Map + Navigation]` and for Navigation with
`[Navigation, Map + Navigation]`, so a rider with only the combined screen
still gets a map or guidance.

Results are `0=Switched`, `1=Already Active`, `2=No Matching Screen`,
`3=Unavailable` (the main screens are not showing, for example during pairing,
in device settings or before the configuration store is ready), `4=Malformed`
and `5=Busy` (a previous activation has not been applied yet). The result
reports the instance and type visible after the request, or `0` and `255` when
none applies. Switched and Already Active count as display activity, so a
dimmed or switched-off display wakes to show the requested screen. A request ID
that could be read is always answered, including Malformed and Busy; a frame
without one is ignored. Firmware applies one activation per UI pass, keeps its
result slot separate from `SCAK`, and drops a staged request or unsent result
when the link resets.

Golden frames: Show Types `[Map, Map + Navigation]` for request `0x01020304` is
`53 43 53 57 04 03 02 01 00 02 00 03`; Switched to Ride Stats instance
`0x0A0B0C0D` is `53 43 53 52 04 03 02 01 00 0D 0C 0B 0A 02`.

## Device Sound Playback

The authenticated command channel accepts a sound-play frame on either the
settings characteristic (`2A73`) or the navigation fallback characteristic
(`2A6E`):

```text
"SNDP" | SoundID: UInt8 | VolumePercent: UInt8
```

Supported sound IDs on `WAVESHARE_AMOLED_175` and `WAVESHARE_AMOLED_206`:

| ID | Sound |
| ---: | --- |
| `1` | Bell ding |

Sound IDs `2` (plastic bicycle horn) and `5` (squeeze horn) were the removed
horn recordings, and `3` the retired rotating-bell recording. All three remain
reserved: new firmware rejects them rather than reassigning them to a different
sound. Bicino continues to decode legacy device state containing them, does not
offer them in the current sound picker, and migrates a persisted selection to
the bell ding.

`VolumePercent` must be in the inclusive range `0...100`. For compatibility,
the firmware also accepts the older frame containing only `SoundID` and uses
the default volume of `70`. The 1.75 hardware profile maps `70%` to 0 dB DAC
gain and caps `100%` at +6 dB; the established 2.06 curve is unchanged.

Playback requests are queued by the firmware and run outside the BLE callback.
Unsupported IDs, invalid volumes, and sound commands received before
authentication are rejected.

The app configures the Waveshare PWR button as a local honk control with another
authenticated frame on the same command routes:

```text
"SNDH" | Enabled: UInt8 | SoundID: UInt8 | VolumePercent: UInt8
```

`Enabled` is `0` or `1`. The sound and volume use the same ranges as `SNDP`.
This legacy frame remains the one-shot format for firmware without capability
bit `2`. ACK-capable firmware uses a tracked frame:

```text
"SNDH" | RequestID: UInt32LE | Enabled: UInt8 | SoundID: UInt8 | VolumePercent: UInt8
```

Firmware persists the complete configuration and queues the configured sound
after an AXP2101 short-press event, so the button works without an active app
connection. Firmware configures the AXP2101's hard power-off threshold to four
seconds; this remains independent of the short-press honk behavior.

Independently of hard power-off, connected firmware dims after the selected
delay (15 seconds by default) and turns the panel off after the selected later
delay (45 seconds by default) without meaningful activity when no
navigation is active. GPS and workout telemetry alone do not keep the panel
awake. A
changed maneuver instruction/icon, a closer maneuver-distance threshold,
route, screen/input event, connection/authentication event, ownership
comparison, active sound, or transfer wakes or holds it as appropriate. BLE
advertising/connection processing continues with the panel off, and wake
restores the saved brightness with one synchronized full-screen refresh.
Incoming BLE callbacks publish their latest state and notify the firmware's UI
owner task. The UI task applies those mailboxes and LVGL changes immediately;
callbacks do not mutate LVGL objects directly.
Firmware echoes the request ID when acknowledging tracked requests on the
navigation notification characteristic:

```text
"SNHA" | RequestID: UInt32LE | Applied: UInt8 | Enabled: UInt8 | SoundID: UInt8 | VolumePercent: UInt8
```

`Applied` is `1` only after the PMU setting and complete persisted configuration
have both succeeded. The request ID prevents a delayed acknowledgement for an
older identical configuration from completing the current request. iOS retries
a failed or missing acknowledgement up to three total attempts. Legacy requests
receive the same status frame without `RequestID` for protocol compatibility.

Capability discovery uses a bounded authenticated frame on either command
route so it fits every supported BLE MTU:

```text
iOS -> ESP32: "CAPS" | Version: UInt8
ESP32 -> iOS: "CAPS" | Flags: UInt8
```

If initial discovery times out, iOS uses baseline settings and keeps workout
telemetry disabled. It retries discovery on that connection after 2, 4, 8,
16 and then every 30 seconds, skipping firmware maintenance. A valid reply
ends recovery, even when it reports no workout support. If support is
confirmed, the relay resends the current workout without requiring a reconnect.

Version `1` asks ACK-capable firmware to append its persisted PWR-button
configuration:

```text
"CAPS" | Flags: UInt8 | Enabled: UInt8 | SoundID: UInt8 | VolumePercent: UInt8
```

Version `2` advertises that the client understands independent Map and Map +
Navigation profiles. Version `3` also requests the extended map visibility
classes. Version `4` advertises that the client understands Battery Status
screen settings so the device can distinguish a current screen mask from one
sent by an older four-screen app. Unmarked masks preserve Battery Status,
World Radio, Elevation and Nearby preferences. Version `5` advertises
destination-catalog and device-originated route-request support. Version `6`
advertises support for dedicated Watch-workout telemetry. Version `7`
asks firmware to append an extended capability byte after the optional
PWR-button configuration:

```text
"CAPS" | Flags: UInt8 | ExtendedFlags: UInt8
"CAPS" | Flags: UInt8 | Enabled: UInt8 | SoundID: UInt8 | VolumePercent: UInt8 | ExtendedFlags: UInt8
```

Extended flag bit `0` reports support for the Map + Navigation bird's-eye
projection and setting ID `25`. iOS keeps the switch disabled and never sends
ID `25` when this bit is absent. Version `8` additionally requests bit `1`,
which reports support for the Gentle, Standard, and Strong perspective presets
and setting ID `26`. Version `9` additionally requests bit `2`, which reports
support for the Very Strong and Maximum values. iOS hides the perspective
picker when bit `1` is absent and limits it to the first three presets when bit
`2` is absent. Values `3` and `4` are clamped to Strong before being sent to
older perspective-capable firmware. Version `7` clients receive only bit `0`;
firmware appends the extended byte for versions `7...9`, while older clients
continue receiving the exact legacy five- or eight-byte response.

Receiving a `CAPS` request alone does not switch the firmware's
setting semantics: a session switches to independent profiles only after the
first setting ID in `16...22` is received. This keeps legacy IDs shared when a
capability response is dropped.

Legacy four-byte requests and five-byte responses remain supported. This lets
new apps treat the device as the source of truth after reconnecting, while new
apps still interoperate with older firmware and older apps still receive the
original response. When the device reports PWR honk disabled, the app restores
the toggle without replacing its app-local map-button sound and volume.

Flag bit `0` reports runtime device-sound availability after the speaker queue
and task start successfully. Flag bit `1` reports PWR-button honk support. Flag
bit `2` reports `SNHA` acknowledgement support; iOS only retries PWR
configuration when this bit is set, preserving one-shot writes for older
firmware. Flag bit `3` reports independent map profiles. Apps send IDs `16...22`
only after this bit is received; otherwise they send the legacy Map profile and
the firmware mirrors it to Map + Navigation. Flag bit `4` reports separate
service-road and track visibility. The app retries discovery after each
connection, ignores retry timers from older BLE sessions, uses the sound-related
bits to enable sound controls, and restores the device-persisted PWR
configuration from versioned responses. Flag bit `5` reports firmware support
for the Battery Status screen and phone-battery telemetry. The app waits for
capability negotiation before sending screen IDs `13`/`14` or phone-battery IDs
`23`/`24`; when bit `5` is absent, it sends only the legacy four-screen mask and
never selects Battery Status as the device default. An authoritative
current-protocol value for setting ID `13` sets bit `30` as a version marker.
The firmware removes that marker before persistence. Unmarked masks from older
apps or capability-fallback paths ignore incoming extension bits and preserve
the existing Battery Status (bit `4`), World Radio (bit `5`), Elevation
(bit `6`), and Nearby (bit `7`) bits. This also keeps those preferences intact
when a `CAPS` response is lost.

Flag bit `6` reports firmware support for the destination picker described
below. iOS does not send destination data until this bit is present, so older
firmware and other board targets continue to use the existing navigation UI.

Flag bit `7` reports complete workout-telemetry support: the dedicated
characteristic, authenticated native and `WTLM` parsers, RAM-only state, and
Ride Stats presentation must all be available before firmware sets this bit.
iOS sends no workout health metrics when the bit is absent. A reconnect or a
later valid capability response that enables bit `7` triggers one full
core-plus-extended resynchronization.

Client version `10` switches the response envelope to the extensible `CAP2`
frame:

```text
"CAP2" | Schema: UInt8 | FeatureFlags: UInt32LE | TLVs...
TLV = Type: UInt8 | Length: UInt8 | Value: Length bytes
```

Schema `1` assigns feature bit `8` to street-label profiles, bit `9` to the
bird's-eye projection, bit `10` to its first three perspective presets, bit
`11` to the Very Strong and Maximum presets, bit `12` to OSM 3D buildings
and renderer target 3, bit `13` to the explicit invalid GPS-heading sentinel,
bit `14` to scoped Watch control, bit `15` to the complete RAUT v2
characteristic/fallback, persistence, and UI/control path, and bit `16` to the
session-scoped real-device browser-debug service. Bit `17` negotiates the
GPS-position quality-v1 tail used by ride detection. Bit `18` reports bounded
renderer diagnostics. Bit `19` reports
connected-display automatic inactivity control (setting ID `36`), and bit `20`
negotiates persistent, privacy-bounded ride diagnostics and the authenticated
device-log transfer mode. Bit `21` reports support for the optional detailed
one-Hz ride-automation trace. Bit `22` reports the application-confirmed
critical ride-delivery contract described above. Bit `23` reports the atomic
renderer replay sample described below. Bit `24` reports independent map navigation
orientation. Bit `25` reports the Watch GPS
motion-evidence frame and is advertised only with internal ride control. Bit `26`
reports the complete configurable-screen store, characteristic, codec, and runtime
path described above. Bit `27` reports World Radio. Bit `28` reports the
atomic configurable display-inactivity timeout pair (setting ID `38`). Bit
`29` reports versioned workout zones. Bit `30` reports the complete renderer
format 4/FMB5 contour decode, installation, status, and visibility path. Bit
`31` reports diagnostic terrain experiments. Extended bit `3` reports the
target-5/FMB6 POI reader, independent visibility controls and indexed Nearby
screen; it is not part of this primary word. Client version `11` requests
bit `13`, version `12` requests
bit `14`, version `13` requests bit `15`, and version `14` requests bit `16`;
version `15` requests bit `17`. Version `10` remains a valid CAP2 client
without the newer features. Client version `16` requests bits `18` and `19`,
including the authenticated renderer-diagnostics contract and the already
released automatic-display setting. Version `18` requests bit `20`, version
`19` requests bit `21`, version `20` requests bit `22`, and version `21`
requests bit `23`. Version `22` requests bit `24`, independent Map + Navigation
orientation (setting ID `37`). Firmware advertises bit `24` only with
`MAP_STABLE_CAMERA=1`; both Waveshare production profiles now set it, while
physical qualification remains tracked separately for each panel. This
capability is independent of label orientation.
Version `23` requests bit `25`, Watch GPS motion evidence.
Version `24` requests bit `26` plus TLV type `2`, configurable screen instances.
Version `25` requests bit `27`, World Radio. Version `26` requests bit `28`,
configurable display inactivity timeouts. Version `27` requests bit `29`,
versioned workout zones. Version `28` requests bit `30`, topographic contours.
Version `29` requests bit `31`, diagnostic terrain experiments. Version `30`
requests the extended feature word (TLV type `3`), with bit `0` for group riders.
Version `31` requests extended bit `1`, the shared friend-marker size (setting
ID `39`). Version `32` requests extended bit `2`, route elevation profiles
(`ELV1`, see [Route elevation profiles](#route-elevation-profiles-elv1-v1)).
Version `33` requests extended bit `3`, map POIs and Nearby. Versions `31` and
`32` retain their released friend-marker sizing and route elevation meanings
and cannot negotiate POIs. Version `34` requests extended bit `4`, board
display/input metadata (TLV type `4`, below). Version `35` requests extended
bit `5`, the position-source record (TLV type `5`, below). Version `36`
requests extended bit `6`, screen activation (see
[Screen activation](#screen-activation)). Version `37` requests extended bit
`7`, the two-line detour display (see
[Route reference track](#route-reference-track-rtk1)). Version `38` requests
extended bits `8` and `9`, fine hillshade and 3D Terrain on Map + Navigation
(see the terrain notes below). Version `39` requests extended bit `10`, the
Map + Navigation Show Street Name setting, and version `40` extended bit `11`,
its Turn Panel Size; firmware with screen configuration advertises both.
Version `41` requests extended bit `12`, explicit owner leases, and version
`42` extended bit `13`, the Music pairing lifecycle (see
[Explicit leases and Music](#explicit-leases-and-music)).
Version `43` requires extended bit `14`, the device language (see
[Device language](#device-language)).
Version `44` requests optional extended bit `15` for per-screen 3D Map Details.
A device advertises it when screen configuration and the selected AMOLED
style support mapped trees and route occlusion. The current iPhone client
negotiates version `44`. Older direct Watch clients
remain valid at version `23`. Bit `23` remains the
renderer replay capability and must never be interpreted as World Radio.

### Device language

Extended bit `14`, `device_language_v1`, covers three parts that ship
together: CAP2 TLV type `7` below, map setting `42` (see
[Map Settings](#map-settings-2a73)) and the two-part turn instruction (see
[Navigation instruction](#navigation-instruction)). Every firmware with it
sends bit `14` and TLV `7` to every CAP2 client (client version `10` and
later), like TLV `6`: a client that does not know them skips them, and the
Watch reads the letter set at its own client version and, like the iPhone,
sends turns only to firmware with bit `14`. An iPhone app at client
version `43` or later does not navigate a Bicino without bit `14`: it sends no
turns, shows "Update your Bicino's firmware to see turn directions on it." when
navigation starts, and offers the update through the usual firmware-update
check. The navigation clear still goes out.

TLV `7` is five bytes:

| Byte | Field |
| --- | --- |
| 0 | Version, `1` |
| 1-2 | Available languages, `UInt16LE`, bit `1 << LanguageId` for each language this image has a table for. Bit `0`, English, is always set. |
| 3 | Active `LanguageId` (the setting-42 numbers), always one of the available languages |
| 4 | Letter set its fonts hold: `0` ASCII, `1` Western European, `2` Central European |

Bit `14` without TLV `7`, or TLV `7` without bit `14`, rejects the capability
response, as does a record without English or with an active language that is
not available. A letter set this app does not know is read as the largest it
knows: each set holds every letter of the sets before it. The firmware's
`i18n::LanguageId` numbers equal these, and the image's fonts declare their set
in `font_letter_set.generated.hpp` (`i18n::kFontLetterSet`, `0` when absent).
Example, an image with English and German, German active, Western European
fonts: `07 05 01 03 00 01 01`.

On a supported 1.75-inch AMOLED firmware, optional CAP2 TLV type `6` reports
the Map + Navigation Battery Saving preference. Its single payload byte is
`0` for a fixed rider arrow over a moving map and `1` for a moving rider arrow
over a map held between redraws. The owner app writes the same values through
Map Settings ID `40`. The device stores the preference for all Map + Navigation
screens, and absent preferences default to `0`. Clients that do not handle
this TLV can skip it, and other boards omit it.

Optional CAP2 TLV type `8`, length `1`, reports the palette of the device's map
screens: `0` Night, `1` Day (`map_theme` in the contract). The device holds the
value and the owner app writes it through Map Settings ID `43`. Every firmware
with both palettes sends the record to every CAP2 client, like TLV `6`, as the
last record. Monochrome boards and images built with the Classic map style have
one palette and omit it, and the app then shows no choice. The app also hides
the choice for a value it does not know, without rejecting the response. A
record of any other length invalidates it.

Firmware sets extended bit `3` only when `MAP_POIS_RUNTIME_ENABLED=1` and the
configurable-screen store and characteristic are ready. The opt-in
`*_REMOTE_DEBUG` and `*_POI_LIFECYCLE_QUALIFICATION` profiles (including the
1.75-inch isolated qualification variant) currently enable it for physical
qualification; ordinary and production profiles keep it clear.
World Radio is an optional, default-off screen (screen ID `5`, mask bit `5`).
Firmware advertises it only with `FIRMWARE_DIAGNOSTICS=1`; production
omits both the screen and capability pending physical interaction qualification.
Its owner-authenticated `WRQ1` requests and `WRS1` status use the existing
navigation characteristic; stream discovery and playback run on the iPhone.
See [World Radio](world-radio.md) and the bounded codecs in
`esp32/lib/world_radio/world_radio_protocol.hpp` and
`ios-app/BikeComputer/BikeComputer/Models/WorldRadioProtocol.swift`.

Version `34` requests extended bit `4`, board display/input metadata. Two
earlier experimental e-paper allocations are retired and must not be aliased:
bit `28`/version `26` (now display inactivity timeouts) and bit `31`/version
`29` with TLV type `3` (now terrain experiments and the extended feature word).
Update experimental e-paper firmware and its companion together.

Extended bit `4` requires exactly one TLV type `4`, length `8`:

| Value offset | Encoding | Meaning |
| --- | --- | --- |
| 0 | UInt8, `1` | Metadata version |
| 1 | UInt8 | `1` color display, `2` monochrome e-paper |
| 2 | UInt8 bitmask | bit 0 physical buttons, bit 1 touch |
| 3–4 | UInt16LE | Logical display width |
| 5–6 | UInt16LE | Logical display height |
| 7 | UInt8 bitmask | bit 0 brightness, 1 display rotation, 2 tap-to-cycle, 3 continuous camera, 4 automatic sleep (setting 15, including older disconnect-only firmware) |

The 3.97 board sends kind `2`, buttons `1`, dimensions `480 × 800`, settings
`0`. AMOLED boards send kind `1`, buttons/touch `3`, their existing dimensions,
and settings `29`. Older clients receive their existing CAPS/CAP2 shape without
this record. Firmware appends the record after every other TLV except the
position-source record, so responses without it keep their previous bytes. The
encoder's maximum response is 62 bytes including the optional PWR
configuration, screen configuration, extended feature, display,
position-source, device-language and map-colors records (65 with the Battery
Saving record). A record without its extended bit, a bit without
its record, unknown metadata version, invalid dimensions, duplicate or
truncated records invalidate negotiation. Unknown unrelated TLV types remain
skippable. Existing UUIDs and route/GPS/ride payloads are unchanged.

Extended bit `5` requires exactly one TLV type `5`, length `4`, the
position-source record:

| Value offset | Encoding | Meaning |
| --- | --- | --- |
| 0 | UInt8, `1` | Record version |
| 1 | UInt8 bitmask | bit 0 phone positions over BLE, bit 1 an onboard GNSS receiver |
| 2 | UInt8 | Receiver module: `0` none, `1` Quectel LC76G |
| 3 | UInt8, `0` | Reserved |

Every board sends bit 0. A board whose data declares a fitted receiver also
sends bit 1 and its module code; on such a board a valid receiver fix
populates the shared position for 3 s after each fix, while the phone's
positions keep feeding ride automation and apply again once the fix is stale.
The app keeps sending positions either way; the record lets it name the
source. Firmware appends this record last, after the display record, so
responses without it keep their previous bytes. A record whose version is
not `1`, whose flags clear bit 0 or set reserved bits, or whose module is
unknown invalidates negotiation, as does a bit without its record or a record
without its bit.

E-paper firmware normalizes or rejects unsupported brightness, touch,
automatic sleep, course-up, bird's-eye and 3D settings even when written by an
older companion. It never sets bird's-eye bits `9`-`11`, orientation bit `24`,
display-off bits `19`/`28`, terrain bit `31` or extended POI bit `3`. Bits `8`,
`12` and `30` keep their reader meaning on this board: it installs renderer
targets 1-4, matching its `mapReader` report, and draws street labels and flat
building footprints, so durable production maps remain installable. It has no LoD1 walls or roofs (setting
`35` is ignored and the bird's-eye view is never offered) and does not draw
contour lines, because a one-bit threshold would turn index contours into
road-like strokes. A companion toggle therefore never establishes e-paper 3D
or contour support. Current iOS hides those controls and names the board from
metadata or its exact canonical firmware target. The authenticated `DSTS`
response additionally reports display queue/transmit/presented generations,
completion time, full/partial counts, discarded frames, failures and busy/fault
state. SPI/LVGL flush completion alone never establishes pairing visibility.
Production builds now advertise bit `15` because the RAUT control path is
enabled; physical ride-detection gates remain outstanding. Firmware sets bit
`16` only in
`DEVICE_REMOTE_DEBUG=1` builds after the debug HTTP/input service initializes.
Firmware sets bit `18` only when `FIRMWARE_DIAGNOSTICS=1`; production builds
therefore expose neither the snapshot nor experimental profile control. GFX
firmware advertises bit `19` for client version `16` and newer; iOS enables the
toggle and sends ID `36` only after this bit is received, so legacy firmware
with the generic settings characteristic never receives an unsupported setting.
GFX firmware advertises bit `28` for client version `26` and newer. iOS shows
the two timeout pickers and sends ID `38` only after this bit is received.
The bounded persistent recorder may advertise bit `20` in ordinary and
production profiles; it never enables USB serial diagnostics or the
remote-debug service.
Firmware advertises bit `21` only when detailed ride diagnostics are compiled.
Development profiles include both detailed diagnostics and the normalized
ride-automation trace producer; production keeps the control path but omits
both to stay within the dual-OTA image budget. Detailed capture binding is
therefore unavailable in production.
Bits `0...7` retain their legacy meanings above. TLV type `1` carries the
persisted PWR honk configuration as
exactly three bytes (`Enabled`, `SoundID`, `VolumePercent`). TLV type `2`
carries the 14-byte screen-configuration limits and support masks. TLV type `3`
carries exactly four bytes of little-endian extended feature flags, independently
numbered from the first word. Its bit `0` is `group_riders_v1`, bit `1` is
`friend_marker_scale_v1`, bit `2` is `route_elevation_v1`, bit `3` is
`map_pois`, bit `4` is `board_display_metadata`, bit `5` is
`position_source_metadata`, bit `6` is `screen_activation_v1`, and bit `7` is
`route_reference_track_v1`; absent means zero. Firmware sets bit `1` whenever it
can draw friends (`FIRMWARE_DIAGNOSTICS=1` with its portrait memory ready),
independent of this session's group-rider relay, so a stored size can be
changed before friends appear. Firmware without bit `1` ignores setting `39`.
Because extended bits restart at zero, generated constants for this word carry
their own prefix (`EXTENDED_GROUP_RIDERS_V1_FEATURE` in C++,
`extendedGroupRidersV1Feature` in Swift) so they cannot be mistaken for the
first word's same-valued bit.
Firmware includes this extension only when at least one extended feature is
available to the negotiated client. Bit `31` of the first word remains terrain;
it never enables social packets. Older clients skip the new TLV, and version-29
firmware remains usable without group riders. TLV type `4` carries the
eight-byte display/input metadata described above, and TLV type `5` the
four-byte position-source record. Types are unique;
malformed, duplicate, or overrun TLVs invalidate the complete response. Unknown
well-formed types are skipped. Firmware sends legacy `CAPS` to clients below
version `10`, preserving the version `7...9` extended-byte contract, and current
clients accept either envelope.

Golden vectors:

```text
CAP2 schema 1, flags 0x00003fff, PWR enabled/sound 4/volume 80 (version 11):
43 41 50 32 01 ff 3f 00 00 01 03 01 04 50

CAP2 schema 1, flags 0x00007fff, PWR enabled/sound 4/volume 80 (version 12):
43 41 50 32 01 ff 7f 00 00 01 03 01 04 50

CAP2 schema 1, flags 0x0000ffff, PWR enabled/sound 4/volume 80 (version 13):
43 41 50 32 01 ff ff 00 00 01 03 01 04 50

CAP2 schema 1, flags 0, no TLVs:
43 41 50 32 01 00 00 00 00

Internal RAUT v2 build, CAP2 schema 1, only feature bit 15:
43 41 50 32 01 00 80 00 00

GPS quality v1, CAP2 schema 1, only feature bit 17:
43 41 50 32 01 00 00 02 00

Renderer diagnostics, CAP2 schema 1, only feature bit 18:
43 41 50 32 01 00 00 04 00

Automatic display off, CAP2 schema 1, only feature bit 19:
43 41 50 32 01 00 00 08 00

Persistent ride diagnostics, CAP2 schema 1, only feature bit 20:
43 41 50 32 01 00 00 10 00

Detailed ride diagnostics, CAP2 schema 1, only feature bit 21:
43 41 50 32 01 00 00 20 00

Application-confirmed ride delivery, CAP2 schema 1, only feature bit 22:
43 41 50 32 01 00 00 40 00

Configurable screens, CAP2 schema 1, feature bit 26 and TLV type 2:
43 41 50 32 01 00 00 00 04 02 0e 01 10 18 07 1f 00 00 00 ff ff 01 00 00 10

Monochrome e-paper, 480 x 800 portrait, buttons only, extended bit 4 and TLV type 4:
43 41 50 32 01 00 00 00 00 03 04 10 00 00 00 04 08 01 02 01 e0 01 20 03 00

Atomic renderer replay sample, CAP2 schema 1, only feature bit 23:
43 41 50 32 01 00 00 80 00

Watch GPS motion evidence, CAP2 schema 1, only feature bit 25:
43 41 50 32 01 00 00 00 02

World Radio, CAP2 schema 1, only feature bit 27:
43 41 50 32 01 00 00 00 08

Display inactivity timeouts, CAP2 schema 1, only feature bit 28:
43 41 50 32 01 00 00 00 10

Topographic contours, CAP2 schema 1, only feature bit 30:
43 41 50 32 01 00 00 00 40

Diagnostic terrain experiments, CAP2 schema 1, only primary feature bit 31:
43 41 50 32 01 00 00 00 80

Friend-marker sizing, CAP2 schema 1, extended feature bit 1 (TLV type 3):
43 41 50 32 01 00 00 00 00 03 04 02 00 00 00

Route elevation profiles, CAP2 schema 1, extended feature bit 2 (TLV type 3):
43 41 50 32 01 00 00 00 00 03 04 04 00 00 00

Map POIs and Nearby, CAP2 schema 1, extended feature bit 3 (TLV type 3):
43 41 50 32 01 00 00 00 00 03 04 08 00 00 00
This isolates the feature bit; usable POIs also require the map prerequisites.

Position source, phone and Quectel LC76G receiver, extended bit 5 and TLV type 5:
43 41 50 32 01 00 00 00 00 03 04 20 00 00 00 05 04 01 03 01 00

Position source, phone only (every board without a receiver), extended bit 5:
43 41 50 32 01 00 00 00 00 03 04 20 00 00 00 05 04 01 01 00 00

Screen activation, CAP2 schema 1, extended feature bit 6 (TLV type 3):
43 41 50 32 01 00 00 00 00 03 04 40 00 00 00
This isolates the feature bit; firmware advertises it only beside bit 26.
```

Bit `14` (`0x00004000`) reports the complete scoped Watch-controller and
exclusive writer-lease contract below. Firmware keeps it clear if the durable
controller store does not boot cleanly. Merely compiling the lease state
machine is not sufficient to advertise support.

Bit `16` (`0x00010000`) reports the real-device browser-debug service. Firmware
keeps it clear outside dedicated `DEVICE_REMOTE_DEBUG=1` profiles and when the
debug frame/input service does not initialize.

Bit `18` (`0x00040000`) reports the complete bounded renderer-diagnostics
contract. It is independent of bit `16`: remote-debug diagnostic builds support
HTTP plus BLE, ordinary diagnostic builds support BLE only, and production
builds support neither.

## Renderer diagnostics and benchmark fixture

After authentication and CAP2 bit `18` negotiation, iOS can request the same
schema-1 snapshot used by the remote-debug HTTP runner:

```text
iOS -> ESP32: "RDMS"
ESP32 -> iOS: "RDMT" | JSON
ESP32 -> iOS: "RDMC" | TransferID: UInt8 | ChunkIndex: UInt8 |
              ChunkCount: UInt8 | JSON chunk
```

The direct form is used only when it fits the negotiated MTU. Otherwise the
JSON is split into at most 255 indexed chunks and reassembled to at most 32768
bytes by iOS. Requests are limited to one per second and notifications use the
existing authenticated navigation envelope. Missing authentication, missing
capability negotiation, malformed frames, duplicate/oversized chunks, and
production builds fail closed.

The snapshot is generated from one fixed-size state object: no per-render trace
is retained on the device. It includes build/boot identity, measurement-window
identity, active profile and immutable tuning values, internal RAM,
DMA-capable internal RAM, and PSRAM, bounded timing histograms, building
selection/reach and limiter counters,
render-job outcomes, UI/display/GPS gaps, prediction state, fixture-marker
freshness, and remote-debug overhead. It intentionally contains no route
coordinates, network credentials, or transfer token.

Diagnostic firmware also includes a session-scoped `replayTransport` object.
Its bounded counters distinguish authenticated GPS envelope acceptance,
RBS1 detection and decoding, GPS-mailbox admission, and marker acceptance or
rejection (`invalid`, `no_active_window`, `active_fixture_unavailable`, or
`fixture_mismatch`). Last-event state contains only monotonic timestamps,
window/sample/loop identifiers, and four-byte fixture-hash tags. It is reset at
diagnostics-session end, is not reset by a new measurement window, and contains
no owner key, ciphertext, plaintext GPS payload, network credential, transfer
token, certificate, or pin.
The DMA-crypto rejection and operation-failure fields are deltas from the
counter baseline captured at the start of the active measurement window; the
DMA object identifies that contract as `cryptoCountersScope: "window"`. The
separate authenticated device-status diagnostics retain their lifetime scope.

Each diagnostic DMA region also includes
`windowMinimumFreeAttribution` and
`windowMinimumLargestBlockAttribution`. Both bounded objects contain `phase`,
`observedAtMs`, `value`, and `frameTransferActive`. The allowed phase values are
`unknown`, `session_start`, `session_end`, `window_start`, `periodic`,
`render_complete`, and `metrics_snapshot`. Attribution changes only when a
strictly lower window minimum is observed, so equal allocator readings retain
the first phase. The frame field is only a correlation bit; no frame bytes,
HTTP authorization material, token, certificate, pin, SSID, or password is
retained.

The checked-in benchmark replay marks every exact 1 Hz GPS sample with:

```text
"RBM1" | RouteFixtureSHA256: 32 bytes |
         SampleIndex: UInt16LE | SampleCount: UInt16LE | Loop: UInt32LE
```

The frame is exactly 44 bytes. `SampleCount` is non-zero and `SampleIndex` must
be smaller than it. iOS serializes each GPS write before its corresponding
marker. Firmware accepts a marker only when its hash matches the active
measurement window. This prevents an otherwise plausible GPS stream from being
attributed to the pinned fixture and lets a later checkpoint frame be tied to
the intended position sample.

Client version `21` and CAP2 feature bit `23` replace the two-write replay pair
with one GPS-characteristic payload:

```text
"RBS1" | GPSLength: UInt8 | GPSPosition: GPSLength bytes |
         RendererMarker: complete 44-byte RBM1 frame
```

`GPSLength` must be one of the canonical GPS packet lengths (`8`, `10`, `14`,
`30`, or `36`), and the complete unprotected frame is at most 85 bytes. The
frame uses the existing authenticated GPS channel and a native write that fits
together with its protected-frame overhead. Like ordinary GPS, iOS prefers
acknowledged writes when advertised and fitting, retaining native
write-without-response with CoreBluetooth flow control for compatibility.
There is no navigation-characteristic fallback. Both native ATT write modes
already enter the firmware's same authenticated GPS callback. Firmware
validates both members, queues the GPS state first, and accepts the marker only
if that queue operation succeeded. iOS retains at most one unsent complete
sample, so coalescing cannot split, reorder, or mismatch GPS and marker state.
This uses one atomic payload per one-Hz tick and prevents the marker from
being stranded behind the GPS half of the same logical sample. An ATT response
only confirms transport completion; benchmark acceptance still requires a
matching marker in the active firmware measurement window.

The iOS secure sweep waits for setup writes and their acknowledgements to
settle, opens and verifies the HTTPS measurement window and fixture identities,
then acquires the replay GPS lease. Atomic samples use the existing shared
writer and a single coalescing key; they do not bypass authentication, ATT, or
application-acknowledgement ordering. Releasing the lease discards any unsent
sample. A secure sweep requires both renderer diagnostics and atomic-sample
capabilities; it never falls back to the legacy two-write pair.

For confirmation on an ordinary diagnostic build, iOS starts a session-scoped
measurement window with:

```text
"RBW1" | Schema: UInt8 (= 1) | Profile: UInt8 |
         Repeat: UInt16LE | RunNonce: UInt64LE |
         RouteFixtureSHA256: 32 bytes | RouteIDLength: UInt8 |
         RouteFixtureID: RouteIDLength UTF-8 bytes
```

Profile values are `0` flat, `1` current, `2` medium, and `3` high. `Repeat` and
`RunNonce` are non-zero. The route ID is 1–48 bytes and restricted to ASCII
letters, digits, `.`, `-`, `_`, and `:`; the complete frame is at most 97
bytes. Window requests are limited to one per second, copied into bounded
storage, and consumed on the UI task. One immediate `current` cleanup is allowed
only when the last accepted request selected a non-current profile, so a quick
stop cannot strand an experimental profile while repeated cleanup traffic
remains rate-limited. Firmware obtains the active map ID and canonical manifest
receipt itself rather than trusting values supplied by the phone, and labels
the route mode `ordinary-ble-1hz`.

Experimental profile selection is RAM-only and scoped to the authenticated BLE
session. A disconnect, authentication reset, remote-debug transition, or
session end clears the pending window and restores `current`; no NVS setting is
written. The iPhone requests snapshots every five seconds during ordinary
replay and exports at most 128 snapshots for offline validation. The complete
procedure and rejection gates are in
[Renderer building benchmark](renderer-benchmark.md).

IDs `27...34` are sent only after a valid `CAP2` response advertises bit `8`.
Older sessions therefore never receive label-only setting IDs. Missing NVS
values migrate to balanced density, local language, standard text, and Follow
roads independently for Map and Map + Navigation.

ID `35` is sent only after a valid `CAP2` response advertises bit `12`.
Firmware without that bit is never offered renderer target 3 and never receives
the new setting. The setting has no effect unless Buildings is visible, Map +
Navigation is using bird's-eye projection, and an FMB v4 block supplies
building records.

ID `36` is sent only after a valid `CAP2` response advertises bit `19`.
Firmware without that bit is never offered the Automatic Display Off toggle;
the setting remains app-local until a compatible connected display is
negotiated.

ID `38` is sent only after a valid `CAP2` response advertises bit `28`. The app
presents separate Dim After and Turn Off After pickers but sends both values in
one atomic setting. Older firmware retains the fixed 15/45-second policy and is
not offered the timeout pickers.

### Independent navigation orientation setting

ID `37` selects Map + Navigation rotation: `0` North Up, `1` Course Up.
Other values normalize to Course Up. Firmware rejects this ID unless the
authenticated session negotiated client version 22 or newer and the stable
camera implementation is enabled. iOS sends it only with CAP2 bit 24 and
independent-profile support; missing support keeps the preference app-local.
A newly advertised capability resynchronizes the retained preference.

The firmware NVS key is `mapSettings/navRotMode`, default `1`; the app key is
`mapPlusNavigationSettings.rotationMode`, default `1`. Neither migration nor
writes modify Map's existing rotation setting. Idle guidance is North Up;
active guidance uses the selected mode. Legacy/production firmware retains
its existing forced Course Up behavior while navigating.

Keep Upright / Follow Roads remains the separate label setting ID `34`.
See [stable camera implementation and qualification](map-stable-camera.md).

## Destination Picker

The idle Navigation screen mirrors up to three favorites from the companion
app. Recent searches are not sent or displayed. Labels are non-empty UTF-8
strings of at most 64 bytes, spelled in the characters the firmware's fonts
hold (see [Characteristics](#characteristics)). A favorite whose name
has no such spelling, such as an emoji alone, is listed as "Favorite" and its
position among the phone's favorites ("Favorite 2"); one with an empty name
is left out. An empty catalog is valid.

The picker fills the dedicated Navigation screen with large, transparent
destination rows and a small yellow star before each label. Map + Navigation
does not present the catalog: it always opens directly to its configured map,
with no bottom overlay while idle and the one-third maneuver strip only while
guidance is active.

The logical catalog is versioned JSON:

```json
{"version":1,"generation":17,"items":[{"token":1,"kind":"favorite","label":"Home"},{"token":2,"kind":"favorite","label":"Work"}]}
```

`generation` is a non-zero `UInt32`. iOS starts each process from a randomized
non-zero generation and advances it after each queued catalog, preventing a
retained device catalog from aliasing a different token map after app relaunch.
Each item has a unique non-zero `UInt16` token and uses `kind: favorite`. For
schema-v1 compatibility, firmware still
accepts correctly ordered `recent` items from older apps but does not render
them. Coordinates and search queries remain private to the app; iOS keeps the
token-to-`SavedDestination` mapping so an exact saved coordinate is used when
available.

iOS chunks the JSON over either authenticated command route:

```text
"DLST" | TransferID: UInt8 | ChunkIndex: UInt8 | ChunkCount: UInt8 | JSON bytes
```

Chunks are zero-indexed, sequential, individually bounded by the negotiated
write length, and use at most 160 chunks / 4096 reassembled bytes. The firmware
commits a catalog only after every chunk arrives in order and the complete JSON
passes schema, ordering, count, token, and label validation. An interrupted,
oversized, malformed, out-of-order, or five-second-stale transfer is discarded
without replacing the last committed catalog.

When a row is tapped, firmware notifies iOS on `2A6E`:

```text
"DREQ" | Generation: UInt32LE | Token: UInt16LE
```

The device immediately displays an animated white spinner with
`Starting navigation...` and suppresses repeat requests while one is pending.
iPhone-owner sessions receive the request normally. A scoped Watch ride
session does not support the device favorite picker, so firmware fails the tap
locally with `Open iPhone to start navigation` and emits no `DREQ`. If the
session role cannot be read safely, firmware applies the same fail-closed
behavior.
iOS accepts the request only when generation and token match its active catalog,
the device is authenticated, navigation is idle, and a fresh, reasonably
accurate current location is available. It calculates a cycling route from that
location to the exact saved endpoint and replies on either command route. When
the authenticated picker becomes available, iOS may request Always location
permission while the app is active, but it does not run continuous GPS merely
because the device is connected. A row tap starts a request-scoped location
session and holds it through the complete MapKit route-start outcome. With only
When In Use permission, that session must start while the app is active; an
unsupported background start fails instead of pretending the route is pending:

```text
"DNST" | Generation: UInt32LE | Token: UInt16LE | State: UInt8 | Message: UTF-8
```

State `1` is calculating, `2` started, `3` failed, and `4` stale. Messages are
at most 64 UTF-8 bytes. Firmware with the device language (extended bit `14`)
ignores the message: it shows its own sentence for the state in its own
language (`Starting navigation...`, `Navigation started`, `Could not start
navigation`, `Destination list changed`) and stores the status as that text's
key, so a language change (map setting `42`) draws a status still on screen
again in the new language. The phone still sends its English sentence for
older firmware. iOS cancels location/search/directions work at 13 seconds
so its terminal response has time to arrive before firmware's 15-second pending
request timeout. A disconnect also cancels any device-originated route before
it can start on the phone alone. Terminal status returns the overlay to the
picker after five seconds. Active maneuver data always takes precedence over
the picker. The last valid catalog remains in RAM across disconnects, while
tapping it without an authenticated app connection shows
`Open app to start navigation`.

iOS republishes the catalog after authenticated capability negotiation, any
favorite change, reconnect, and navigation stop. The logical catalog is queued
atomically on iOS so write-queue pressure cannot expose a partial new
generation. A failed acknowledged catalog chunk schedules a forced full-catalog
retry with a new generation. DNST control responses use a separate bounded
priority lane so even a bulk queue filled entirely by protected catalog chunks
cannot starve the device's pending request. An acknowledged DNST write failure
retries the latest status up to two times; a newer status supersedes stale
retries.

### Device workout start request

When Ride Stats has no active workout, an authenticated owner session shows an
enabled **Start Workout** button and notifies the iPhone app on `2A6E`:

```text
"WREQ"
```

The request is ownership-v2 protected on the navigation channel. Firmware
emits it only for a role it can read as owner. A scoped Watch session instead
shows disabled **Start on Apple Watch** guidance and emits no `WREQ`; an
unreadable or unavailable role fails closed with a disabled control. Watch
also treats an exact legacy `WREQ` as a harmless ignored owner notification so
a cached/older firmware behavior cannot tear down Watch navigation, while
malformed or unknown notification data still fails closed.

iOS accepts only the exact four-byte payload after the BLE session is authenticated, then
uses the same Watch-owned outdoor-cycling launch flow as the app's Start Workout
controls. Older apps safely ignore the unknown notification. `WREQ` remains the
manual button fallback when either peer does not advertise RAUT; detected ride
decisions never masquerade as `WREQ`.

## OSM Map Blocks

The ESP32 renderer reads binary `.fmb` files generated by `OSM_Extract`.
Legacy/manual SD layout:

```text
/VECTMAP/<folder>/<blockX>_<blockY>.fmb
```

Maps installed by the companion app use immutable, content-derived versions:

```text
/VECTMAP/.maps/<sessionId>/<folder>/<blockX>_<blockY>.fmb
```

`/VECTMAP/active-map.json` selects the renderer root. The firmware continues to
accept `/VECTMAP` as the root for cards populated manually or by older builds.

The renderer also checks `/maps/<folder>/<blockX>_<blockY>.fmb` and
`/<folder>/<blockX>_<blockY>.fmb` for bring-up convenience.

Folder/block naming follows the OSM extract pipeline:

- Web Mercator meters
- `4096 x 4096` meter blocks
- `16 x 16` block folders
- folder name format like `+0032+0008`

## Map Transfer Control

Bulk map packs are transferred over Wi-Fi/HTTPS, not BLE. BLE is the control and
status channel used by the iOS app to ask the device to enter transfer mode and
to inspect the installed map state.

The authenticated `2A6E` framed command channel carries these control commands:

| Command | Direction | Payload | Meaning |
| --- | --- | --- | --- |
| `MTRN` | iOS -> ESP32 | `enter` | Enable short-lived map-transfer mode. |
| `MTRN` | iOS -> ESP32 | `exit` | Disable map-transfer mode. |
| `MTRN` | iOS -> ESP32 | `library` | Refresh the completed SD-map inventory without enabling Wi-Fi. |
| `MTRN` | iOS -> ESP32 | `library-page\|offset` | Read four cached entries at offsets 0, 4, 8, ... without filesystem access. |
| `MTRN` | iOS -> ESP32 | `library-auto` / `library-manual` | Legacy automatic/manual policy commands; current GPS updates only suggest maps. |
| `MTRN` | iOS -> ESP32 | `library-select\|sessionID\|manifestReceipt` | Select an exact completed installation after checking its receipts and file sizes; disables automatic selection. |
| `MTRN` | iOS -> ESP32 | `library-remove\|sessionID\|manifestReceipt` | Remove an exact unselected installation. A map kept for recovery needs the selected map proven first. |
| `MSTS` | iOS -> ESP32 | empty | Request current map-transfer status. |
| `MSTC` | ESP32 -> iOS | Framed UTF-8 JSON chunk | Current map-transfer status notification. |
| `DTRN` | iOS -> ESP32 | `enter\|map` | Preferred atomic map-mode entry; publishes the compact `DRDY` session message once the listener is up, then map status and generic device-transfer status. |
| `DTRN` | iOS -> ESP32 | `prepare\|firmware` | Validate OTA eligibility, write a one-shot maintenance request, acknowledge `reboot_pending`, then reboot. |
| `DTRN` | iOS -> ESP32 | `enter\|firmware` | Enter firmware-update transfer mode after reconnecting and authenticating in maintenance boot. Normal boot rejects this command. |
| `DTRN` | iOS -> ESP32 | `enter\|debug` | Enter opt-in real-device browser-debug mode when CAP2 bit `16` is present. |
| `DTRN` | iOS -> ESP32 | `enter\|debug\|lan1\|` plus bounded binary credentials | Enter browser-debug mode by trying a normal LAN first, with device-hotspot fallback. |
| `DTRN` | iOS -> ESP32 | `enter\|debug\|h1\|e` | Force the hotspot after authenticated LAN endpoint verification fails; `e` records `endpoint_unreachable`. |
| `DTRN` | iOS -> ESP32 | `enter\|diagnostics` | Enter the authenticated, read-only device-log transfer mode when CAP2 bit `20` is negotiated. |
| `DTRN` | iOS -> ESP32 | `enter\|diagnostics\|lan1\|` plus bounded binary credentials | Enter diagnostics mode by trying the configured trusted LAN first, with protected-hotspot fallback. |
| `DTRN` | iOS -> ESP32 | `enter\|diagnostics\|h1\|e` | Re-enter diagnostics on the protected hotspot after the iPhone confirms that the advertised LAN endpoint is unreachable. |
| `DTRN` | iOS -> ESP32 | `capture\|1\|<standard-or-detailed>\|<uuid>` | Bind the current random iPhone capture UUID and capture level; idempotent on reconnect. Detailed mode is sent only with CAP2 bit `21` and is rejected by firmware without the read-only ride-automation shadow producer. |
| `DTRN` | iOS -> ESP32 | `mark\|1\|<sequence>\|<code>` | Persist one predefined issue marker. Sequence is positive and strictly increasing for the bound capture; replayed or out-of-order markers are rejected. |
| `DTRN` | iOS -> ESP32 | `mark\|2\|<sequence>\|<code>\|<incident-uuid>` | Registry-v2 marker carrying the phone's shared lowercase incident UUID. `mark\|1` sequence rules apply, except for the explicitly advertised latest-marker replay contract below; the command is at most 100 bytes. iOS sends it only when `DSTS.diagnosticsPolicy.schemaDigest` matches its registry, otherwise `mark\|1`. |
| `DTRN` | iOS -> ESP32 | `policy\|2\|<capture-uuid>\|<generation>\|<mask>\|<minimumLevel>\|<durationSeconds>\|<budgetBytes>\|<registrySha256>` | Install a bounded debug/trace lease for the bound capture. Sent after `capture\|1` and only when the registry digest matches. The lowercase UUID must equal the bound capture; generation is positive; mask is nonzero and within `supportedMask`; level is `0`-`5` (trace-fatal); duration is `1`-`14400` seconds; budget is `1024` bytes to 32 MiB; the command is at most 240 bytes. A same-generation retry must be identical and never renews the lease or budget; a lower generation is rejected. Failure records `diagnostics_policy_rejected`. |
| `DTRN` | iOS -> ESP32 | `live\|2\|<boot>\|<after>` | Request one live-tail page in the next `DSTS` as `diagnosticsLive`. Cursor fields are unsigned 32-bit decimals; boot `0` returns the newest events. Malformed requests, and more than one request per second, are ignored. |
| `DTRN` | iOS -> ESP32 | `capture_end` | End the active detailed capture binding. |
| `DTRN` | iOS -> ESP32 | `tls\|prepare` | Generate and durably stage the next device-local TLS identity while no transfer is active. |
| `DTRN` | iOS -> ESP32 | `tls\|commit\|<sha256>` | Atomically select the staged identity only when the exact lowercase leaf-certificate SHA-256 matches. |
| `DTRN` | iOS -> ESP32 | `tls\|cancel` | Delete a staged identity without changing the active identity. |
| `DTRN` | iOS -> ESP32 | `exit` | Exit the active map, firmware, debug, or diagnostics transfer mode. |
| `DSTS` | iOS -> ESP32 | empty | Request generic device-transfer status and the current HTTPS credential/pin. |
| `DSTS` | ESP32 -> iOS | UTF-8 JSON | Complete generic device-transfer status when it fits one authenticated notification. |
| `DSTC` | ESP32 -> iOS | Framed UTF-8 JSON chunk | Chunked generic device-transfer status. |
| `DRDY` | ESP32 -> iOS | Binary, one frame | Compact map-transfer session: what the phone needs to join and authenticate, sent ahead of the statuses. |

With persistent ride diagnostics, `DSTS` includes `diagnosticsPolicy`, the
device's observed effective policy, not an acknowledgement of a queued write:
`schema` `2`, `schemaDigest`, `supportedMask`, `generation`, `mask`,
`minimumLevel`, `active`, `captureId`, `remainingBytes`, `filteredCount`,
`deadlineUptimeMs`, `baselineMinimumLevel` `2` and `rawPayloads` `false`. After
an accepted `live|2` request, the next status may include `diagnosticsLive`:
`schema` `2`, `available`, `bootSequence`, `firstSequence`, `lastSequence`,
`nextSequence`, `gap`, `more`, `durability` `enqueued_not_durable` and at most
two `events` from a 16-entry RAM ring. It is omitted while the recorder is busy
and never proves durable storage.

Upgraded firmware additionally advertises `diagnosticsPolicy.markerReplaySafe`
`true`. It retains one bounded RAM receipt for the **latest accepted v2 marker**
(sequence, code, incident UUID), including through capture end/rebinding. An
exact replay succeeds as a no-op; a conflicting reuse of that incident is
rejected. The receipt is replaced by the next accepted marker, and is not a
durable SD acknowledgement. V1 sequence semantics remain unchanged. iOS retries
only incident-bearing v2 markers when this explicit field is true and the
registry matches; an absent/false field keeps legacy one-shot delivery. Retry
attempts are bounded by the existing policy, fenced to the same authenticated
link, latest marker, local capture and binding generation, and revalidated at
queue dispatch. Capture change/end invalidates queued retries. No queued retry
is migrated to a new capture or link; ATT success still only means sent.

`marker_rejected` may still be published for a genuinely rejected first marker
application (for example, a busy recorder). It belongs to marker delivery, not
diagnostics session entry. The iOS diagnostics-entry waiter leaves this shared
error intact but does not treat it as entry rejection, including at its deadline.
Only validated secure readiness completes entry; genuine fresh entry failures
(including unknown future codes) still fail it, and absent readiness still times out.

The device preserves a detailed binding through short BLE gaps. If the last
confirmed workout lifecycle was active and workout telemetry remains stale for
five minutes, firmware ends detailed sampling conservatively because it can no
longer observe the phone-side ride-end transition. The independent four-hour
deadline remains the final fail-safe.

When the settings characteristic advertises acknowledged writes, iOS uses them
for transfer control and status requests. These commands establish or inspect a
session and must not depend on a later write-without-response readiness callback
to leave the shared command queue. Firmware exposing only
write-without-response remains supported through CoreBluetooth flow control.

For an accessory AP session (`baseUrl` host `192.168.4.1`), iOS first asks
which configurations the app has saved. A saved one for the advertised `apSsid`,
or no answer within a second, is removed and given 0.5 seconds to settle; with
none saved the app applies at once. It then applies one persistent
background-transfer configuration and verifies the token-authenticated,
certificate-pinned HTTPS status endpoint. Only transient NetworkExtension errors
and an accepted configuration that did not join receive one bounded retry, after
their settle delay.

iOS can accept a configuration almost at once, without asking the rider, and
never join, for example while the iPhone shares its Personal Hotspot. An
acceptance within 1.5 seconds without the Join message gets six seconds to
appear on the network, then three probes over about three seconds, instead of
the normal 12 and 20 seconds. The one retry follows the same rule. A phone that
was asked, or that iOS answered later, keeps the full windows.

A failed or unreachable join removes the configuration and exits transfer mode.
When the phone was never on the network and had no route to it, the app reports
a failed join and what to check, not a server failure. The error domain and code
stay in the transfer diagnostics; bulk upload never starts on an unverified
network path.

Map stream app-build attestation remains fail closed. A transport-only app
update may resume an already downloaded stream only when its complete prior
identity tuple (bundle build, Git SHA, and component SHA-256) appears in the
reviewed predecessor allowlist. Matching only a build number or Git revision is
insufficient. Unsigned ZIP artifacts are preview-only and must be regenerated
as a signed stream before device installation.

When the protected `MSTS{...}` response fits both the negotiated ATT payload
and the 256-byte notification buffer, firmware sends it directly. Otherwise
each chunk begins with ASCII `MSTC`, a one-byte transfer id, a zero-based
chunk index and a chunk count. After the 3-byte ATT header, 22-byte
authenticated envelope and 7-byte chunk header, the JSON payload is limited
to `min(128, MTU - 32)` bytes. Chunking requires an MTU above 32. The app
reassembles chunks by transfer id and accepts both forms.

Map, device, screen and renderer snapshots pause when two or fewer slots
remain in the eight-entry per-link notification queue. This leaves room for a
capability reply (`CAP2`, including the active language) and a ride
acknowledgement (`RAK1`). Each producer resumes at its next unsent chunk as
the queue drains. All frames stay in FIFO order so protected sequence numbers
remain ordered. Other control replies can still occupy the reserved slots;
see the [acknowledgement retry diagnostics](diagnostics-v2.md) for that case.

Generic device-transfer status uses the equivalent `DSTS{...}` direct response
or `DSTC` chunk header. Firmware keeps an incomplete `DSTC` snapshot on the
owner task and resumes it only as the bounded authenticated-notification queue
drains. A status request or policy update received during that transmission
coalesces one follow-up response after the current snapshot finishes; the
follow-up reads the latest state without requiring another client request.
Polling does not restart an incomplete stream. A changed body uses a new
transfer id, so chunks from different snapshots cannot be combined. Mode
transitions and BLE authorization boundaries discard the incomplete stream and
its pending follow-up before publishing status for the new state.

### Compact map session message

A full `DSTS` takes about twenty notifications, and a map status about as many.
`DRDY` carries only the session, in one authenticated notification, so the phone
can ask iOS to join Bicino's Wi-Fi while the statuses are still on their way.
It uses the same encrypted channel, owner checks and per-session secrets as
`DSTS`, and neither side writes its contents to a log.

| Offset | Bytes | Field |
| --- | --- | --- |
| 0 | 4 | ASCII `DRDY` |
| 4 | 1 | Version, `1` |
| 5 | 1 | Mode, `1` (map) |
| 6 | 1 | Transport: `1` hotspot, `2` LAN |
| 7 | 1 | Flags: bit 0 `secureTransferV1`, bit 1 `signedMapStreamV1`, bit 2 legacy archives disabled |
| 8 | 4 | `transferGeneration`, nonzero |
| 12 | 4 | TLS `identityVersion`, nonzero |
| 16 | 4 | IPv4 address octets, in order |
| 20 | 2 | Port |
| 22 | 32 | SHA-256 of the leaf certificate |
| 54 | 16 | Session token; its lowercase hexadecimal form is `sessionToken` |
| 70 | 1 | Network name length, 1-32 (`0` for LAN) |
| 71 | n | Network name, UTF-8 |
| 71 + n | 1 | Password length, 8-63 (`0` for LAN) |
| 72 + n | m | Password, UTF-8 |

Integers are little-endian and the frame ends exactly after the password. With
the name `Bicino-Transfer` and the 24-character session password it is 111
bytes, or 136 with the 22-byte protection and the 3-byte ATT header. Pairing
already requires an MTU of 185.

After `DTRNenter|map` succeeds, firmware holds the map and device statuses until
`DRDY` is queued or the network start fails, for at most two seconds. Composed
earlier they have no address and only fill the queue. Both statuses then follow
and remain the only source of everything else. If the frame cannot be sent, the
full `DSTS` still opens the session. Only the owner session that entered map
mode receives `DRDY`; a mode change, a disconnect or a new owner session drops
it. Firmware, debug and diagnostics entry do not use it.

iOS accepts a `DRDY` received after its enter request, applies the same checks
as to `DSTS`, and starts joining. It ignores any other version, mode or length
and waits for the full status. A `DRDY` never counts as a fresh device status:
cleanup, recovery and error reports still wait for `DSTS`.

Firmware-update clients require `capabilities.firmwareMaintenanceV1`. Before
downloading or rebooting, iOS checks `firmware.otaEligible`,
`firmware.eligibilityCode`, `firmware.inactivePartition`, and
`firmware.maxImageBytes`. `maxImageBytes` is the inactive OTA slot of the
installed partition table: 3,145,728 on dual-3-MiB devices and 4,194,304 on
dual-4-MiB devices. OTA never changes that table, so iOS selects its release
channel and accepts an image only from this fresh value, with the 64 KiB reserve
([partition layouts](partition-layout-migration.md)); single-slot developer
layouts report `otaEligible: false` and their running slot, which iOS ignores.
Preparation publishes a `maintenance` object with
`active: false`, stage `reboot_pending`, and a non-zero correlation. After the
expected disconnect, iOS reconnects to the same device identity, authenticates
again, and requires `maintenance.active: true` with the same correlation before
sending `enter|firmware`. The first status request after that reconnect, and all
transfer control while maintenance is active, use the authenticated Navigation
fallback. This also lets the app upgrade older maintenance firmware whose
cached Settings handle can acknowledge a write without delivering it.

Maintenance stages are `awaiting_authentication`, `network_starting`, `ready`,
`receiving`, `verifying`, `committing`, `rebooting`, `cancelling`, and `failed`.
The status also carries non-secret `resources` counters for current and minimum
internal/DMA free space, largest blocks, worker stack high-water bytes, and the
measurement phase. The nested `firmware.flashOwnerStackHighWaterBytes` field
separately reports the internal flash owner's worst remaining stack margin when
that owner has started. Transfer tokens, hotspot passwords, and TLS private keys
are never retained in resource evidence.

Before creating the firmware worker and again before accepting HTTPS clients,
maintenance firmware applies named internal-heap and DMA-heap admission floors.
It fails closed with a `maintenance_*_low` error when any free-space or
largest-block floor is missed. The initial floors are conservative candidates;
the per-target production qualification report records observed minima and may
raise them. It must not lower them below the authenticated-control reserve.
Waiting for owner authentication is bounded to two minutes, inactivity after
transfer entry is bounded to 90 seconds, and the existing ten-minute overall
maintenance deadline remains authoritative. Commit and reboot own their terminal
path once the serialized commit boundary has been crossed.

`DSTS.bootCheckpoint` is the SD-independent boot acceptance record. Schema 1
contains `target`, `profile`, full `gitSha`, `version`, `build`, `bootSequence`,
`bootFingerprint`, `normalReady`, `maintenance`, and `otaState`. The nested
`firmware` object also reports `runningPartition`, `profile`, and `otaState`.
iOS completes a pending update only when the exact requested image identity is
reported with `normalReady: true` and `maintenance: false`. A matching active
maintenance correlation resumes reconciliation; an old normal-ready image after
commit is reported as rollback, while missing or contradictory evidence remains
unresolved. The app runs this reconciliation after every fresh authenticated
device-transfer status, including the first status after an app relaunch.
Optional navigation and telemetry writes are suppressed while
maintenance is active, but authentication and transfer status/control remain
available. The maintenance GATT database preserves the normal characteristic
order and properties from Navigation through Settings (`2A6E`, Auth, `2A6F`,
`2A72`, `2A73`). This keeps cached CoreBluetooth handles valid across the
intentional reboot. Route and GPS are inert placeholders in maintenance;
Settings accepts only owner-authenticated `DTRN`, `DSTS`, and capabilities
traffic, with responses emitted on Navigation. All other Settings payloads are
rejected before normal riding or renderer state can be touched.

The HTTPS credential is not part of the map-status payload. Current iOS clients
send `DTRNenter|map`, which applies map mode and publishes a fresh generic
device-transfer response in one application-level handshake. There is no
unsigned or legacy transfer fallback. iOS requires a new authenticated response
whose `mode` is `map`, whose `baseUrl` is HTTPS, whose `sessionToken` is
exactly 32 lowercase hexadecimal characters, whose `transferGeneration` is
nonzero, and whose `tls` and
`capabilities` objects advertise a valid certificate fingerprint,
`secureTransferV1`, `signedMapStreamV1`, and `legacyArchivePolicy: "disabled"`.
The compact `DRDY` message meets the same requirements, with its flags in place
of the `capabilities` object. A status or message cached before the enter
request is not sufficient. The app pins the
exact leaf certificate from that response and sends the token as
`X-BikeComputer-Transfer-Token` on every local HTTPS request.

Remote-debug entry has no legacy protocol fallback. The plain
`DTRNenter|debug` form starts the device hotspot directly. The compact
`DTRNenter|debug|h1|e` form starts it after endpoint verification fails and
persists that fallback reason. The LAN-first form
starts with ASCII `DTRNenter|debug|lan1|`, followed by one unsigned SSID length
byte, one unsigned password length byte, then the exact SSID and password bytes.
The SSID is 1-32 UTF-8 bytes; the password is empty for an open network or 8-63
UTF-8 bytes. The frame has no delimiters after the two lengths, so spaces and
`|` characters are preserved. It is accepted only through the existing
authenticated command channel. The iPhone stores the credentials in its
device-only Keychain; firmware consumes them for that session and does not
persist, publish, or log the password.

The firmware attempts station association for six seconds without blocking the
UI task. Failure starts `Bicino-Transfer` with a fresh per-session WPA2
password and reports a hotspot fallback. Earlier firmware called this network
`BikeComputer-Transfer`; a client joins whatever name `apSsid` reports and
never assumes one.
`DSTS` reports `networkTransport` (`starting`, `connecting`, `lan`, or
`hotspot`), `networkSsid`, `hotspotFallback`, `hotspotFallbackReason`, and (only
for an active hotspot) `apPassphrase`; `baseUrl` remains empty until the
selected listener is ready. Stable fallback reasons are `ssid_unavailable`,
`authentication_failed`, `association_timeout`, and `endpoint_unreachable`.
On failed hotspot startup, authenticated `DSTS.lastError.code` identifies
`wifi_owner_create`, `wifi_owner_dispatch`, `wifi_memory`, `wifi_mode`,
`wifi_ram_storage`, or `wifi_softap`. Optional `wifiStartFailure` contains
`step`, numeric `espError` when available, and `before`/`after` internal and
DMA free and largest blocks at the failing substep. The status persists after
the listener fails, is cleared at the next admitted session, and contains no
SSID, password, bearer token, TLS secret, or map data. Older firmware omits it.
When AP setup reaches the internal owner, optional `wifiStartupPhases` retains
before/after internal and DMA blocks for the attempted `mode`, `ramStorage`,
and `accessPoint` transitions, including successful transitions before a later
failure. Missing phases were not attempted.

`DSTS` also includes a top-level `storage` object. `storage.backend` is one of
`sdmmc`, `legacy_spi_migration`, `spi`, `ffat`, or `unavailable`, and
`storage.powerCycleRequired` is `true` only while a Waveshare card is mounted
through the HSPI migration compatibility path. The object is optional for
older firmware. iOS persists a warning per stable device identity when it sees
`legacy_spi_migration`; missing fields, FFat, an unavailable card, or another
device cannot clear that warning. It clears only after the same device reports
`backend: "sdmmc"` and `powerCycleRequired: false` on a later boot.

`DSTS` also includes a top-level `positionSource` object. `active` is `none`,
`phone` or `gnss`: which input populates the device's position record now (a
fitted receiver holds it for three seconds after each valid fix, the phone's
positions apply otherwise); `uptimeMs` is the device's uptime when the report
was built. `gnssFitted` says whether the firmware carries an
onboard receiver; for one, the object adds `module` (`lc76g`), `transport`
(`uart` or `i2c`), `present` (the receiver answered its latest poll or opened
its port), `readerStarted` (reader task created), `startFailures` (task
creation failures since boot), `locked` (checksum-valid sentences arrived), `fixValid`,
`satellites` (used in the fix), `fixes` (parser intervals delivered),
`sentences` and `invalid` (checksum-valid and invalid sentence counts),
`lastFixAgeMs` (present only after a valid fix) and `resetPulses`. The object
is diagnostic, carries no coordinate, and is optional for older firmware; the
app shows it in Developer Settings and refreshes it by polling `DSTS`.

The normal LAN password is never returned. The app verifies a LAN result
against the token-authenticated, certificate-pinned `/device-debug/v1/info`
endpoint. If association succeeded
but the endpoint is unreachable, it exits that session over BLE and sends a
compact endpoint-fallback debug-enter form to force the hotspot while retaining
the reason in firmware status.

iOS requires authenticated navigation readiness, CAP2 bit `16`, and a fresh
`DSTS` response whose `mode` is exactly `debug`, whose `baseUrl` is present,
whose `sessionToken` is exactly 32 lowercase hexadecimal characters, and whose
secure TLS metadata validates. The
app joins the accessory AP when needed and opens the console only in an
ephemeral in-app `WKWebView`. The page URL is
`<baseUrl>/device-debug/` and never contains the token. After the exact page and
pinned certificate load, iOS injects the 32-character token directly into page
memory; API requests carry it only in the transfer-token header. Main-frame
navigation, redirects, and certificate changes are rejected. Debug, map,
firmware, and diagnostics modes are mutually exclusive.

The hotspot password is delivered only through authenticated BLE and is never
part of an HTTPS response or copied session diagnostics. Every transfer mode,
including trusted-LAN debug, uses TLS with an exact BLE-delivered leaf pin, so
nearby hotspot clients and LAN observers cannot read or alter the bearer token.

Firmware creates a device-local P-256 self-signed transfer identity on first
boot and stores its certificate/private key in a versioned dual-slot NVS
record. The active selector is one atomic NVS value. Once identity state exists,
invalid selector, certificate, key, fingerprint, or key-pair data fails closed;
firmware never silently replaces a previously pinnable identity. Rotation is
two phase through the `DTRNtls` commands above. `DSTS.pendingTls` exposes only
the staged version and fingerprint so the authenticated controller can verify
the exact candidate before commit. No private-key material crosses BLE or
appears in status/log output.

If the device rejects a connection before secure HTTP parsing, it retains a
non-secret `DSTS.lastError` classification. Stable codes distinguish TLS
context allocation, handshake allocation, handshake timeout, other handshake
failure, and pre-handshake setup failure. Its monotonic `sequence` lets the app
distinguish a newly observed failure from a retained error belonging to an
earlier transfer. The message contains only numeric ESP-TLS/mbedTLS results,
before/after internal, DMA, and PSRAM heap totals/largest blocks; it never
includes certificate or key bytes, the bearer token, the hotspot password,
request headers, or request payload. This status is intended to diagnose a
failed pinned-HTTPS session over the already authenticated BLE channel without
requiring a serial connection or weakening TLS.

### Device diagnostics transfer

When `DTRN enter|diagnostics` is accepted, the same session-scoped transfer
server uses a fresh WPA2 hotspot password (or the configured trusted LAN) and
the existing bearer token. The read-only API is:

| Method | Path | Meaning |
| --- | --- | --- |
| `GET` | `/device-diagnostics/v1/status` | Constant-size authenticated liveness and storage status; does not enumerate or hash chunks. |
| `GET` | `/device-diagnostics/v1/index` | Bounded list of closed firmware JSONL chunks, byte sizes, SHA-256 hashes, boot sequence, and recorder counters. |
| `GET` | `/device-diagnostics/v1/chunks/{boot}/{chunk}` | Download one immutable closed chunk; path components are strict unsigned integers. |
| `GET` | `/device-diagnostics/v1/active-tail` | Returns `404`; the initial contract does not expose an active mutable tail. |
| `POST` | `/device-diagnostics/v1/session/exit` | Revoke the transfer session after the response completes; request bodies are rejected. |

Every route requires the authenticated transfer token and an active
`diagnostics` mode. The device never accepts an arbitrary filesystem path or a
remote-delete request. Before enabling the HTTP session, the firmware writer
acquires the bounded transfer snapshot lease, performs a fresh directory and
write/flush/close/remove probe, drains all earlier queue entries, and seals its
current chunk; short, normal rides are therefore included without exposing a
mutable tail. Acquiring the lease before the seal keeps retention enumeration
out of the seal deadline. Because the writer serializes pruning and sealing,
seal completion also proves that any prune which began before the lease has
finished. The firmware pins the storage backend mounted at boot, so the
recorder root is stable for the complete boot. When removable SD was mounted at
boot, diagnostics uses that mount without unmounting it beneath map/font
readers. When the boot is already using the bounded internal FFat fallback,
which never holds maps, diagnostics exports FFat and does not switch to a newly
inserted removable card while recorder file
handles may still be open; adopting removable storage requires a reboot. FFat
is internal flash: reading it disables the flash cache, which ESP-IDF allows
only on an internal-RAM task stack. The TLS worker's stack stays in PSRAM, so
FFat index scans and chunk reads run on the transfer's internal operation
owner; removable-SD exports read directly on the worker. FFat
uses a 1 MiB diagnostics retention ceiling and preserves 2 MiB of free space,
while removable SD retains the original 32 MiB ceiling and 8 MiB reserve. See
[Ride diagnostics format](ride-diagnostics-format.md#device-storage-retention).

The diagnostics-entry `DSTS.lastError` codes are stable and stage-specific:

| Code | Failed stage |
| --- | --- |
| `diagnostics_mount_failed` | Diagnostics storage was not mounted as a directory. |
| `diagnostics_card_missing` | A mounted removable backend no longer reported a card. |
| `diagnostics_writable_probe_failed` | The fresh write/flush/close/remove probe failed. |
| `diagnostics_flush_failed` | Flushing the sealed active chunk failed. |
| `diagnostics_close_failed` | Closing the sealed active chunk failed. |
| `diagnostics_seal_timeout` | The recorder did not drain to the requested cutoff before the bounded deadline. |
| `diagnostics_seal_failed` | Recorder initialization or another seal invariant failed. |

iOS treats a fresh rejection as authoritative during every handshake polling
iteration, surfaces the code immediately, and records entry failures even when
no HTTP session was opened. Chunk GET resolves one strict canonical path and
never re-hashes the complete index. Zero-byte closed files are ignored as empty
crash artifacts. A non-empty file that cannot be stated, bounded, opened, read,
or hashed makes the index fail closed with HTTP error code
`diagnostics_index_unreadable`; it is never silently omitted. A non-empty
checksum-verified chunk with one truncated final JSON record remains evidence:
iOS imports its original bytes, ignores only the incomplete tail while
validating records, and rejects any later non-empty chunk for the same boot.
iOS downloads one bounded chunk at a time, rejects oversized responses while
streaming, verifies length, SHA-256, JSONL schema/source, per-field types, and
sequence ordering within and across chunks, then atomically
retains it under its local diagnostics root. Repeating a download skips an
already-imported chunk with the same hash.
Diagnostics entry starts a bounded transfer snapshot lease before the recorder
seal. Retention pruning cannot delete the sealed or indexed closed chunks while
that authenticated session is active; index creation and each non-exit request
refresh the lease, while setup failure, disconnect, timeout, or session exit
releases it.

The browser API and binary RGB565 frame contract are documented in
[Remote device debugging](remote-device-debugging.md). BLE exit, browser exit,
authenticated BLE disconnect, the transfer inactivity timeout, and setup
failure all use the same
mode-aware teardown path so the token is revoked, synthetic input is cancelled,
the HTTP worker stops, and the session-scoped PSRAM snapshot is freed in that
order.

Status responses should include:

- `sdPresent`: whether firmware initialized the microSD storage used for maps.
- `mapStateKnown`: `true` only after the renderer has published a frame for the
  current location. Clients must not treat `mapFound: false` as an
  out-of-coverage result until this is true.
- `mapFound`: whether the active map contains data for the current rendered
  location.
- `mapBlocks`: number of map blocks currently held by the renderer cache.
- `activeMapId`: map id from `/sdcard/VECTMAP/active-map.json`, if present.
- `activeSessionId`: durable content-derived session selected by
  `active-map.json`, when installed by transfer-capable firmware. This
  distinguishes regenerated packs that intentionally reuse a stable map ID.
- `activeManifestReceipt`: SHA-256 identity of the exact installed manifest;
  the app binds the following label-health fields to this receipt.
- `activeMapDisplayName`: optional, bounded UTF-8 display name read from the
  installed manifest. Invalid or missing presentation metadata is omitted and
  does not invalidate an otherwise usable map.
- `activeMapBoundsE7`: optional four-integer array in
  `[minLongitude, minLatitude, maxLongitude, maxLatitude]` order, with each
  coordinate scaled by `10^7`. Firmware normalizes legacy decimal `bounds`
  manifests to this representation. The app validates these bounds and uses
  them to generate a local preview; preview image bytes are never sent over
  BLE.
- `activeRendererFormat`: the installed renderer target format (`1` legacy,
  `2` FMB v3 + FMA1 street labels, `3` FMB v4 + FMA1 + OSM buildings, `4`
  FMB v5 + FMA1 + OSM buildings + contours).
- `labelProfileVersion`: `1` for the current target-2/3/4 label profile, otherwise
  `0`.
- `labelLanguages`: the bounded ordered BCP-47 language tags embedded in the
  active pack.
- `fontAssetHealthy`: `true` only when the target-2/3/4 FMA1 asset passed activation
  validation and the active renderer can open it. The app uses these fields to
  distinguish unsupported firmware, a legacy map that needs regeneration, and
  an unhealthy label asset.
- `topographyProfileVersion`: `1` for the renderer-format-4 contour profile,
  otherwise `0`.
- `topographyQualityMode`, `contourMinorIntervalM`, and
  `contourIndexIntervalM`: the signed active manifest's quality label and fixed
  contour interval pair.
- `contourNoDataMillionths` and `containsContours`: signed source-gap summary
  and whether the installed sections contain any contour records.
- `topographySourcePolicyReceiptPrefix`: the first 12 lowercase hexadecimal
  characters of the signed source-policy receipt, for bounded diagnostics.
- `topographySectionHealthy`: `true` only when renderer format 4 metadata and
  every installed FMB5 contour section passed activation validation. The app
  requires this field before it enables contour visibility.
- `enabled`: whether Wi-Fi/HTTPS upload mode is enabled.
- `firmwareVersion`, `firmwareBuild`, and `firmwareGitSha`: the exact running
  firmware identity. The git identity must be the full 40-character lowercase
  SHA from a clean source tree; dirty or unidentified builds fail closed and do
  not advertise protocol v2. Promoted stream artifacts outside the durable
  contract name the approved values and iOS rejects their installation when any
  field differs. Durable maps never depend on these fields; see `mapReader`.
- `protocols`: supported map-install protocol versions. Version `2` is present
  only when SD storage is initialized and at least one production stream
  verification key is compiled into firmware. Version `1` is never advertised.
- `streamFormatVersions`: accepted device-native stream versions when protocol
  v2 is available.
- `mapReader`: present with protocol v2. The reader capabilities this firmware
  installs and draws, in the same schema the app sends to the catalog:
  `schemaVersion` 1, `streamFormats` (format plus manifest schema versions) and
  `renderers` (`esp32-fmb` format versions and features). Every profile reports
  targets 1-4 with `3d-buildings`, `contours` and `street-labels`; profiles with
  the POI reader add target 5 and `map-pois`. The exact bytes are pinned in
  `protocol/fixtures/map-reader-capabilities-v1.txt`. iOS installs a
  [durable map](map-compatibility-contract.md) when these capabilities and
  `streamTrust` cover it, and falls back to the renderer capability bits for
  firmware without the field. A malformed value is ignored rather than rejecting
  the status. Schema 1 may gain optional fields; a changed meaning needs a new
  `schemaVersion`, which older apps ignore in favour of the capability bits.
- `streamTrust`: exact verification capabilities compiled into the running
  profile, each encoded as `keyId=SHA256(X9.63 public key)`. Ordinary and
  production firmware advertise only the production registry. Opt-in
  `*_REMOTE_DEBUG` profiles additionally advertise the Bicino Dev public signer
  so development-signed streams can be tested on dedicated hardware; release
  workflows never build those profiles. iOS selects v2 only when the artifact's
  key identity matches one of these entries; a device with an older or
  rotated-out trust set rejects installation until firmware or the artifact is
  updated. iOS also uses these entries to choose a shared-library copy. Among
  the copies the app itself could download (its own signers and delivery
  tiers), it considers only those signed by a listed entry whenever there is
  one, and keeps its tier preference among them. A saved copy outside that
  choice is offered as an update. Each saved copy records the entries it was
  chosen for, and the app uses them while no bike reports its own.
- `baseUrl`: temporary HTTPS base URL when transfer mode is enabled.
- `transferGeneration`: nonzero boot-local authorization generation. Exit,
  mode replacement, and a BLE disconnect outside the grace window below
  increment it so in-flight requests from the old session fail authorization.
  A map or diagnostics transfer survives a loss of the owner's BLE link for
  a bounded grace window (15 seconds from the loss, moved to 15 seconds from
  each BLE link that appears while the window is open, never later than 45
  seconds after the loss): the token, the generation, the listener and any
  in-flight request stay valid while the same owner re-authenticates (only the
  owner credential can); the generation increments and the session tears down when
  that window expires without a rebind. The window opens only when the lost
  link was the authenticated owner's and the firmware did not request the
  disconnect (the unauthenticated deadline, an ownership revocation and a
  maintenance teardown are not link losses); a later disconnect inside an
  open window neither extends nor restarts it. Physical owner recovery and
  deregistration revoke the session immediately as before; a deregistration
  revokes it with the `UNPAIRED2` answer, before the link it keeps for the
  receipt ends. Firmware maintenance and debug sessions keep their immediate
  revocation.
- `tls`: active `identityVersion` and exact lowercase DER leaf-certificate
  `certificateSha256` used by iOS for pinning.
- `pendingTls`: optional staged identity version/fingerprint during two-phase
  rotation.
- `capabilities`: `secureTransferV1`, `signedMapStreamV1`, and
  `legacyArchivePolicy`. Current map installation requires both booleans and
  the exact policy value `disabled`.
- `activation`: the latest activation `status`, `sequence`, `sessionId`,
  optional `mapId`, numbered `step`, total `steps`, integer `progress`
  percentage, and structured `error`, when present. Status is `idle`,
  `receiving`, `paused`, `finalizing`, `prepared`, `ready`, `activating`,
  `recovering`, `failed`, or `installed`. `sequence` is not one counter:
  `receiving`, `paused`, `finalizing`, and `ready` carry the upload's own
  counter, which starts again for each new upload, continues from its
  checkpoint when resumed, and advances through finalization; `activating`,
  `recovering`, and `installed` carry the boot-local activation counter, which
  advances with every attempt, including each device retry; `idle`,
  `prepared`, and `failed` can carry either. A legacy upload's first attempt
  starts above the upload's last stream sequence, so the value rises within
  one upload, but a new upload can report a lower value than an earlier
  activation. BLE uses a compact form
  that omits error messages and duplicate `lastError`; HTTPS retains the full
  diagnostic text. Optional `ownerRecoveryCode` retains the first internal-owner
  activation failure across same-session recovery retries; `terminalCode` retains
  the final failure code (or `installed`). Both are bounded to 63 bytes, appear in
  compact BLE and HTTPS status, and reset for a new session or a new attempt
  after a terminal result. They are boot-local diagnostic context, not receipts.
  The `transfer.map_activation_result` diagnostic event retains the exact
  operation ID, terminal phase/code and first owner code (`reason`). Status
  remains available when recording loses an event; neither survives a reboot
  as new durable receipt authority.
- `lastError`: last installer/upload error code, when present. HTTPS also includes
  the diagnostic message.
- `activeError`: active-map metadata error code, when no active map is installed.
  HTTPS also includes the diagnostic message.

The ESP32 map installer validates staged packs before activation:

- manifest schema version must be `1`.
- `mapId` and session ids may contain only letters, numbers, `.`, `_`, and `-`.
- files must live under `VECTMAP/` and be `.fmb`/legacy `.fmp` blocks, or the
  exact target-2 asset path `VECTMAP/<mapId>/assets/street-labels.fma`.
- path traversal and absolute paths are rejected.
- declared byte size and SHA-256 must match the staged file. New uploads are
  hashed while streaming to SD and receive a verification receipt, avoiding a
  second full read during activation.
- activation moves verified files into `.maps/<sessionId>` using same-volume
  renames, then switches `/sdcard/VECTMAP/active-map.json` to that immutable
  root. Each installed root retains a hidden manifest and verification receipt,
  so an idempotent same-session activation checks metadata without rereading all
  map bytes. It does not copy the full map again.

Active-map metadata is written through a temporary file and atomic rename. A
backup is retained during the embedded FAT fallback. A hidden activation
journal tracks publishing and the pointer switch. Boot recovery removes an
incomplete new version when the pointer was not switched. If the new root is
already selected, the exceptional recovery path verifies its retained manifest,
receipt, sizes, and hashes before completing cleanup; otherwise it restores the
previous root or clears an unrecoverable first-install selection so a fresh
transfer can proceed. The previous selected root remains
available for rollback until the next transfer begins; at that point only the
current version is retained before the replacement uploads.

When transfer mode is enabled, the ESP32 exposes a short-lived HTTPS service for
bulk upload:

| Method | Path | Meaning |
| --- | --- | --- |
| `GET` | `/map-transfer/status` | Read transfer status and active map metadata. |
| `PUT` | `/map-transfer/sessions/{sessionId}/install-stream` | Stream one signed v2 artifact into an inactive root. Legacy requests implicitly grant commit; operation-aware requests return only prepared staging. |
| `POST` | `/map-transfer/operations/{operationID}/commit` | Explicitly accept an authenticated, exact prepared operation; requires `mapOperationsV1`. |
| `POST` | `/map-transfer/operations/{operationID}/cancel` | Durably cancel receiving/prepared work; an already accepted commit is too late to cancel. |
| `GET` | `/map-transfer/operations/{operationID}` | Query the exact device-bound durable result, including after a lost response. |

Every former `pack.zip`, per-file, manifest, and explicit-activation route
returns `426 signed_stream_required`. Firmware also discards any pending
unsigned archive marker/staging directory found during boot recovery; it never
parses or activates that artifact.

The v2 stream route requires
`Content-Type: application/vnd.openbikecomputer.map-stream`, an exact
`Content-Length`, and the same short-lived transfer token as every other map
endpoint. It does not retain the request artifact. Arbitrary network chunks are
fed into the transport-independent signed-stream receiver, which validates
every `.fmb` or legacy `.fmp` block while writing and hashing each new payload
byte once into the inactive root. For legacy requests without operation headers,
HTTP 200 `status: ready` follows the implicit authorization-to-commit grant and
ready/pending writes; accepted work remains device-owned after response loss or
BLE revocation. Operation-aware uploads instead return HTTP 200 `status: prepared`
and an exact prepared receipt, with only `.operation-prepared` metadata. They do
not acquire a commit grant or write a ready/pending marker. Only the separate
commit request may persist accepted intent and promote that staging. A truncated
request remains paused at its checkpoint for an exact matching retry. File
synchronization/readback is subject to the separately documented SD power-loss
qualification; HTTP success is not a hardware durability attestation.
Renderer validation also enforces a 2 MiB encoded block limit, at most 16,384
features, at most 262,144 points, and at most 262,144 decoded polygon-grid
entries per block. ASCII input is normalized for CRLF, must end with a physical
newline, and uses the renderer's lowercase `0x` color and signed 16-bit
coordinate grammar.

All transfer requests use HTTP/1.1 inside the pinned TLS session, with a
five-second request-wide header
deadline, at most 512 bytes per line, 8 KiB of request-line/header bytes, and 64
lines. Over-limit or incomplete headers are rejected explicitly. Duplicate
`Content-Length`, `Content-Type`, or transfer-token headers fail closed, and
`Transfer-Encoding` is not accepted. The listener processes the body on one
dedicated bounded worker so the device UI, BLE service, controls, and progress
overlay remain responsive during a long upload. Disabling or switching the BLE
transfer session invalidates an in-flight request generation; an incomplete v2
body becomes paused and cannot queue activation after authorization is revoked.

Protocol v2 is advertised only while the SD map namespace is mounted and
accessible. Entering map-transfer mode and accepting a v2 body also require a
successful writable probe. A blank mounted card creates the map namespace
during that probe.

Map data lives only on removable SD: blocks, terrain, map fonts, Nearby/POI
indexes and the catalog, activation and rollback journals. When no card mounts
at boot, the internal FFat fallback keeps diagnostics and other device files
but is never searched for maps or used for map operations; guidance and the
device UI continue with a "No microSD card" map state. The storage backend
chosen at boot stays mounted until shutdown. An enter request only validates
that card: it never unmounts, remounts or falls back to FFat. A missing,
failed, removed or replaced card therefore returns `sd_unavailable` with a
restart hint and is treated as absent for map transfers and diagnostics until
the device restarts; a card inserted after boot is likewise used only after a
restart. A card that validates but whose map namespace cannot be written
returns `sd_unwritable` and stays in use, so a later request probes it again.

After the active pointer transaction, the final step remains nonterminal until
the main loop locates and parses a renderer block from the new root. Blocks
were structurally validated during their write/hash pass, but activation of a
label-aware map reads every `.fmb` block once more to check its label, building,
POI and contour sections against the font asset and the manifest counts. That
pass fills the first third of the final step's `progress`, so a large map
visibly advances instead of staying at 0%. Only the renderer acknowledgement
emits `installed` and closes
transfer mode.

Accepted work whose activation fails is retried by the device, not by the app.
Each retry waits longer (5, then 10 seconds; work that keeps retrying doubles
the wait up to one minute) and reports `activating` from the final step again;
between attempts status is `recovering`. Each retry also takes the next
activation `sequence`, so the app treats a later sequence of the same session as
the same accepted work and keeps waiting through `recovering` instead of
uploading again. When the app has no accepted `sequence` for an upload it
observed in the current connection, for example one it joined mid-way, it
adopts the first `activating` or `recovering` that the device reports for that
session. It never adopts a terminal status, which can be an earlier attempt's
result. After three failed attempts and one more wait (20 seconds) the device
discards the unselected root, records a Failed receipt for
operation-backed work, reports `failed` with `activation_retry_limit`, and
releases the commit so the app can upload again.
A root that is still selected is never deleted: a completed version that the
attempt reused is kept, and stays in Saved Maps, while only the attempt fails.
A new operation-backed version that the pointer already names keeps retrying
until its renderer handoff. Legacy work has no receipt to hold, so its last
attempt fails and the root is kept either way.
A legacy upload resumed at boot gets the same bounded retries, so `recovering`
always has a retry coming. While accepted work is pending, a new upload gets 409
`activation_busy`. A ready marker that a failed consumed-marker write leaves on
the installed selected map, or on the previous map once another map is chosen,
is not pending work: boot does not resume it and it never refuses another upload
with `stream_ready_pending`. Boot, each upload, and each library selection or
refresh retry that cleanup for both maps, including a pending-activation file
that still names one of them. Settling returns the map to Saved Maps before a
selection can push it out of the pointer, where an unsettled marker would
count as pending work again. While the previous map's cleanup keeps failing, a
library selection of any other map fails with `stream_settle_previous` and
leaves the pointer as it was, and a new upload gets 503
`stream_settle_previous` ahead of the pending-upload checks; each later attempt
retries the cleanup. A selection of the selected map or of the previous map
keeps both in the pointer and goes ahead; switching back lets uploads resume. A failed cleanup
of the selected map refuses neither, because that map stays in the pointer as
the previous map. Boot has no request to refuse, so a pending upload that it
resumes can still push an unsettled previous map out of the pointer. The internal operation
owner waits for map work in ten-minute slices while that work reports verified
storage progress; only a slice without progress is a timeout that poisons the
owner for the rest of the boot. A rejected renderer root restores the previous valid selection
and emits `renderer_reload`. Revocation before a commit grant prevents
boot-eligible writes. Once a grant is accepted, clean response completion,
response abort, lost close acknowledgement, and BLE revocation cannot revoke
that accepted work. Both response completion paths dispatch the same accepted
activation; uncertain finalization is reconciled on the serialized storage owner.
For operation-backed maps the journal, pending intent and previous-root evidence
remain through renderer ACK and terminal receipt persistence. Only then may
consumed/checkpoint/journal cleanup run.

Legacy successful upload returns HTTPS 200 `ready`; there is no manifest-HEAD
recovery or unsigned explicit-activation endpoint. New operation commit returns
HTTPS 200 with the exact accepted receipt, or its retained terminal receipt on
an idempotent retry. The app queries the exact device/operation/artifact after a
lost response; a timeout does not establish cancellation, failure or success.
Boot-local activation sequence alone is not a durable operation receipt.

The HTTPS service is configured by firmware at boot but remains disabled until
BLE transfer control binds it to an authenticated owner session. BLE disconnect
synchronously clears the token, hotspot secret, binding, and request generation,
stops the listener, and schedules mode-specific cleanup, except that a map or
diagnostics transfer first keeps everything for the bounded grace window (15
seconds, moved by each new BLE link, at most 45 seconds after the loss; see
`transferGeneration`): the same owner re-authenticating inside it continues the
session on the new link, and the window expiring runs that teardown. While a
transfer session is enabled, firmware also requests the transfer BLE connection
profile (30-50 ms interval, latency 0, six-second supervision timeout) on the
authenticated owner link, never on a link that has yet to authenticate, and
restores the navigation profile on the same link when the session ends. The
app keeps its side of a kept session as well: an in-flight device-log download
is not tied to the BLE link, and when the link that authorized the session is
replaced, the app rebinds its operation lease to the replacing link once a
fresh `DSTS` on it shows the same mode, session token and `transferGeneration`,
waiting only as long as the firmware keeps the session (15 seconds from the
loss, moved to 15 seconds from each link that came back, at most 45 seconds
after the loss, all counted from the loss itself), so the session exit is sent
over the new link instead of failing as a stale owner.

### World Radio reuse invariants

The World Radio reuse/lifecycle follow-up does not change WRQ1/WRS1 bytes,
CAP2 bit 27, client version 25, or screen type 5. Stable screen identifiers now
come from `screen_types` in `protocol/ride-ble-contract-v1.json`; generated
Swift/C++ adapters preserve legacy masks and configurable-screen payload IDs.
The common request/status fixtures in `protocol/fixtures/world-radio-v1.txt`
are consumed by firmware and phone host tests. See `docs/world-radio.md` for
playback intent, item/search generation, and vector-Earth coordinate selection.

### Native HealthKit zones and legacy workout frames

Workout mirror schema 1.7 adds optional `snapshot.nativeZones` for iPhone/Watch. It carries separate heart-rate and cycling-power groups, exact thresholds,
configuration provenance, native durations, observation timestamps and an
explicit final/saved distinction. The property-list addition is distinct from the versioned device sidecar below. Unknown legacy phone projection strips
this optional payload; known schema-1.6 peers may ignore its unknown key.

`WEXT` and its five-band Bicino heart-rate model remain byte-for-byte unchanged.
Never copy a native ordinal (including a five-zone native ordinal with different
thresholds) into that legacy field. Native power zones do not replace watts.
Native zones on the ESP32 use the separately versioned kind-5 sidecar; they do
not change WEXT, watts, cadence, or the old source-flag meanings.

### Versioned workout zone device sidecars

Client version 27 requests CAP2 bit 29 (`workout_zones_v1`). Updated iOS 26 and
older supported Watch systems retain the explicitly labelled Bicino HR fallback.
Native HealthKit groups require the SDK/runtime-gated Watch API; power zones are
unavailable rather than estimated without it. Firmware advertises this feature
and new widget IDs 17–21 only in diagnostic/development profiles pending physical
qualification. Older peers, production firmware and insufficient-MTU connections
continue the original legacy telemetry path.

Kind 5 uses a 32-byte header, exact binary64 thresholds, a full workout UUID,
ordered sequence, per-metric source age and bounded millisecond durations, for
3–9 zones and at most 132 bytes. HR and power packets are self-contained rather
than referring to an unacknowledged configuration cache. Capability-negotiated
critical workout ACK groups have exactly five members (core, extended, origin,
HR zones, power zones); existing 1–3-member groups remain valid. Both relays use
the shared encoder and age queued samples immediately before encryption/retry.

See [Workout zone device protocol](workout-zone-device-protocol.md) for the
normative offsets, validation, replay/expiry and compatibility matrix. The JSON
contract generates Swift/C++ constants and append-only widget IDs. Golden
packets are in `protocol/fixtures/workout-zones-v1.json` and tested independently
by both languages.

### Experimental terrain map presets (client 29)

CAP2 bit 31 (`terrain_experiments`) is advertised only by diagnostics firmware.
It enables presets of existing configurable `Map` screen instances: Hillshade,
Tint & Slope, and 3D Terrain. There are no new screen IDs or larger legacy masks.
The instance's UInt32 visibility field uses bits 14 hillshade, 15 elevation tint,
16 slope shading, and 17 terrain height exploration. Tint combines bits 14+15;
slope uses bit 16 independently. Ordinary Map and Map+Navigation defaults do not
change. Terrain bits are valid on Map instances. Bit 17 alone is also valid on
Map+Navigation when the firmware advertises extended bit 9
(`navigation_terrain_3d`, client 38). Extended bit 8 (`fine_hillshade`, client
38) announces FMH1 support. Both require bit 31. The device returns its stored
layout unchanged, so a layout with bit 17 on Map+Navigation needs a client 38
app; older apps are not supported. Incoming production
commands reject terrain bits. Loading a local diagnostics-era layout on production
masks these bits while preserving the revision, instances, and other settings.
Signed FME1 sidecars remain accepted and fully validated on production so
saved maps and activation recovery work across a firmware change. Production
does not load or render the terrain grids. The phone still requires the
terrain capability before transferring a terrain-bearing saved artifact, since
older contour-capable firmware cannot accept FME1. This check uses the verified
signed manifest, including for saved maps without terrain metadata. Custom
cutouts require an explicit terrain opt-in instead of assuming a diagnostics peer.

Contour numbers follow bit 13 in both existing map screens, independently of
street-label density. Firmware-owned numeric glyphs support existing font packs.
3D Terrain always renders with a horizontal camera, whatever the saved
bird's-eye setting; the saved setting applies again once 3D Terrain is off. It
draws ground within 1,728 map units of the camera origin. On Map, the route
and position overlays are suppressed. On Map+Navigation, the route, rider and
friends are raised onto the surface and kept one terrain cell inside that
ground; friends beyond it, or over a missing DEM cell, show as edge badges.
These screens must pass separate physical performance/readability gates before
any production enablement. Old maps without FME1 sidecars remain readable.

### Device operation lifecycle clarification

Signed-stream HTTP `ready` acknowledges validated/finalized staging, not an
installed map. Only fresh matching terminal renderer activation can establish
legacy success. The lifecycle extension's capability, operation IDs, authenticated
`MOPQ` query, receipt fields, `.operation-ready` migration and qualification gate
are specified in [Wi-Fi device operation lifecycle](wifi-device-operation-lifecycle.md).
The extension is disabled by default pending its explicit release gates. It
preserves the existing authenticated/chunked `MSTS` channel and introduces no
new characteristic or unsigned map route.

## Experimental device-bound map operations (qualification-gated)

The implementation recognizes an opt-in map operation envelope, separate from
signed map content identity. `MAP_OPERATIONS_V1_ENABLED` defaults to **0**; no
production profile enables it. The existing signed stream, authentication,
HTTPS leaf pin, bearer-token generation, and unsigned-archive rejection remain
unchanged. `capabilities.mapOperationsV1` in authenticated MSTS/DSTS and
`mapOperationsV1` in HTTP map status are true only when this experiment is
compiled in, ownership identity is available, and stream storage is available.
Do not infer support from the firmware version or the presence of a map pointer.

An opt-in PUT to the existing
`/map-transfer/sessions/<content-session>/install-stream` endpoint supplies both
`X-Map-Operation-ID` (32 lowercase hexadecimal characters, random per attempt)
and `X-Map-Stream-SHA256` (64 lowercase hexadecimal characters, SHA-256 of the
**entire HTTP entity**, including the signed-stream footer). It also supplies
the saved `X-Map-Operation-Admission-Epoch` and decimal
`X-Map-Operation-Admission-Revision` from the new-only admission preflight below. Duplicate headers,
partial header pairs and malformed values fail closed; they never downgrade to
a legacy upload. The device verifies the body hash, length and existing signed
manifest before accepting the operation. Reusing an operation ID with another
hash, length or content session is a conflict. A retry of an accepted/terminal
operation returns its retained result rather than rewriting selected content.

The operation-aware protocol separates preparation from commit. Once the signed
manifest is verified, the receiver persists the exact `receiving` identity.
Completed body validation writes only `.operation-prepared` and persists
`prepared`; upload returns HTTP 200 `{ok:true,status:"prepared",operation:receipt}`.
No grant, `.operation-ready`, pending marker, or autonomous boot activation exists
at this point. Legacy uploads without operation headers retain the P2 implicit
grant and HTTP 200 `ready` behavior.

The owner POSTs `/map-transfer/operations/<id>/commit` with an empty body and
`X-Map-Operation-ID` matching the path plus the exact saved `X-Map-Stream-SHA256`.
The firmware checks device-bound prepared metadata, takes the unique grant,
persists `accepted`, then promotes ready/pending metadata. It returns HTTP 200
with the direct accepted receipt; a retry returns the same accepted/installed
result. A cancelled/failed operation returns HTTP 409 with its retained receipt;
a conflicting digest is HTTP 409 `operation_conflict`. A crash after accepted
intent but before promotion resumes promotion and activation on the storage owner.
A lost response always requires exact-ID reconciliation, not a new attempt.

The same empty-body/header format at `/map-transfer/operations/<id>/cancel`
returns HTTP 200 with a direct cancelled receipt for receiving/prepared work
(and repeated cancellation). Accepted/installed work returns HTTP 409 with its
unchanged receipt. Cancellation before manifest admission additionally supplies
`X-Map-Content-Session`, `X-Map-Map-ID`, `X-Map-Manifest-Receipt`,
`X-Map-Signed-Manifest-Receipt`, `X-Map-Stream-Bytes`, and the original admission
epoch/revision. The firmware consumes that creation token into a full-identity
cancelled record, preventing the stopped original upload from later creating
prepared state. Stale/unknown admission returns `result_unavailable`; it never
refreshes the old attempt or claims a proved cancellation. Transport revocation
alone is not a durable cancelled receipt.

The companion may separately retire an unavailable **precommit** attempt as local
unknown history. It requires an exact fresh pinned-HTTP `result_unavailable`
response, a fresh `GET /map-transfer/operations/admission` response for the same
device with a different boot epoch, saved cancellation intent, no commit intent
or accepted/terminal receipt, completed OS uploads and fresh verified empty
transfer status after cleanup in the same authenticated connection. These reads
do not refresh the original upload's token or create a device outcome. The client
persists the fence and cleanup proof before allowing a new operation ID to send
the map again. A same-epoch revision change alone is insufficient, and a context,
cleanup or persistence failure leaves admission blocked.

Authenticated `GET /map-transfer/operations/<operationID>` returns a bounded
JSON receipt. Owner-authenticated `MOPQ|<operationID>` queues the same query on
the storage-control worker and returns a full ordinary MSTS response with an
optional `operation` object, using existing MSTC framing when needed. The BLE
reader must match the returned ID and fresh connection epoch. Cached operation
objects in unrelated status notifications do not by themselves answer a query.
A receipt uses these names:

```json
{"schemaVersion":1,"deviceID":"32 lowercase hex","operationID":"32 lowercase hex","sessionID":"content session","mapID":"logical map","manifestReceipt":"64 lowercase hex","signedManifestReceipt":"64 lowercase hex","streamSHA256":"64 lowercase hex","streamBytes":123,"phase":"accepted","revision":3}
```

`streamBytes` and `revision` are unsigned 64-bit values. Phases are `receiving`,
`prepared`, `accepted`, `installed`, `failed`, and `cancelled`. Only `installed`
is renderer-confirmed success. A query without a retained result returns
`{schemaVersion:1,deviceID,operationID,status:"result_unavailable"}`; an unreadable,
corrupt or foreign-device ledger reports `storage_unavailable`. Neither is a
success or permission to implicitly replay an unknown attempt. The device writes
an `installed` receipt on the storage worker **after** the exact renderer ACK,
then publishes installed status and releases the grant. Receipt-write failure
keeps the result pending and prevents unsafe shutdown or another installation.

### Storage, migration and explicit unfinished gates

- The bounded ledger has four records and two checksummed generation slots.
  Unresolved records are never automatically evicted. A new-only authenticated
  GET `/map-transfer/operations/admission` returns schemaVersion, deviceID,
  admissionEpoch (32 hex) and admissionRevision (UInt64). Persist both with the
  new intent and never refresh them for a retry. Known IDs retain their exact
  binding across boot. An absent ID requires this exact current creation token;
  a fresh random 128-bit boot epoch and serialized RAM revision high-water
  reject old-card, prior-boot and same-boot snapshot rollback replay. Once the
  app has atomically saved a terminal result, POST
  `/map-transfer/operations/<id>/acknowledge` with an empty body to replace it
  with a tombstone and permit a later new admission to reuse its slot. It rejects
  unresolved operations. Tombstoned/evicted queries return result_unavailable;
  stale creation tokens cannot resurrect them. At capacity, unacknowledged
  results block admission rather than losing evidence
- New ready metadata is named `.operation-ready`, not legacy `.ready`, and
  carries the operation ID. Activation and transaction recovery require an
  accepted/installed ledger record bound to the authenticated ownership device
  ID and exact content receipts. Early boot binds the installer to the same
  read-only eFuse-derived identity used by ownership before recovery or renderer
  selection; this does not create credentials or initialize BLE. Identity
  derivation failure fails closed. A fresh post-boot renderer ACK reconstructs a terminal result
  for a previously accepted selection; pointer presence alone never does so
- A copied SD card may still contain legitimate signed map content. Its copied
  operation ledger is foreign and cannot confirm installation for this device
- Legacy `.ready` and pending records retain their existing recovery behavior.
  They have unknown historical operation authorization and are never upgraded
  into a device-bound receipt. Older firmware does not recognize the new ready
  filename, but firmware downgrade still requires draining accepted operations
  and an explicit metadata compatibility check
- The SD adapter uses file sync, close and checksummed readback. These establish
  the host/VFS ordering model, **not** guaranteed SD-controller power durability.
  Per-board/card power-cut qualification remains mandatory. The checksum detects
  accidental corruption; it is not authentication against a malicious card
- OTA operation receipts are not implemented by this SD ledger. OTA requires an
  independent internal persistent adapter and its own boot-acceptance contract
- Hardware build/flash, iPhone background/relaunch behavior, and production
  rollout are separate gates; portable tests do not establish those outcomes

#### Firmware operation receipt capability (gated)

`FIRMWARE_OPERATIONS_V1_ENABLED=0` is the default. DSTS includes
`firmwareOperation.protocolVersion: 0` when disabled. When enabled,
`firmwareOperation` is an owner-authenticated object with `protocolVersion: 1`,
`result` (`unavailable`, `accepted`, `installed`, `failed`, `acknowledged`), and
optional `operationId` (32 lowercase hex), `imageSha256` (64 lowercase hex),
`admissionRevision` (uint32), `admissionEpoch` (32 lowercase hex). Absence of an
identity or admission fields never proves completion or an empty usable store.
A readable empty local store reports unavailable with revision 0 and its fresh
per-boot epoch. Omitted/disabled objects clear previous phone receipt evidence.

The same object is returned in firmware HTTPS status. Gated begin adds
`operationId`, `admissionRevision`, and `admissionEpoch` to the existing signed
manifest body; no signature input changes. POST
`/firmware-update/operation/acknowledge` takes JSON `operationId` and
`imageSha256`, requires current authenticated firmware mode, and acknowledges
only the exact retained terminal result. No BLE authority, session token, or
SD journal is reused as OTA operation identity. See
[OTA lifecycle contract](wifi-device-operation-lifecycle.md#sd-independent-ota-operation-receipts-qualification-gate)
for durable acceptance, replay/retention and qualification behavior.

### Signed OTA metadata-reader compatibility

A release may add `mapMetadataReaderVersion` and `mapMetadataReaderSignature` to
the existing schema-1 firmware manifest and `/firmware-update/begin` JSON. The
secondary P-256 signature covers canonical schema version 2 with the same exact
image fields and an additional final `mapMetadataReaderVersion=<n>\n` line. The
primary schema-1 signature remains unchanged for old updater compatibility.
New firmware never trusts an unsigned capability, and no build number or
`allowDowngrade` value overrides its SD-independent monotonic NVS reader floor.
Reader incompatibility returns `metadata_reader_incompatible` before writing an
OTA image and is checked again before selecting the boot partition. See the
[lifecycle compatibility contract](wifi-device-operation-lifecycle.md) for the
internal-owner persistence and existing/foreign-card latching requirements.

### Current map selection health

`MSTS` and authenticated HTTP map status also carry `activeRoot` and a separate
`selectionHealth` object. This is live renderer evidence, not an operation
receipt. All keys are present: `schemaVersion: 1`, `bootID` (32 lowercase hex),
`revision` (boot-scoped increasing integer), `state`, `root`, `operationID`,
`mapID`, `sessionID`, and `affectedOperationID`. Identity strings may be empty
for missing/legacy selections; roots are installer roots without `/sdcard`.
States are `unknown`, `ready`, `degraded`, `rolling_back`, and `rollback_failed`.
Only a boot renderer probe or matching renderer ACK can establish `ready`.
Storage rollback alone leaves the restored root `unknown` until renderer ACK.

A runtime failure preserves its original operation in `affectedOperationID`,
including after a previous map has been restored. The installed operation
receipt remains historical success and is never rewritten by this health
channel. The status retains at most one current selection and one affected
operation; no runtime-event history is accumulated. Health updates are pushed
through the existing authenticated, chunked map-status notification path.

Clients fence boot/revision freshness within their authenticated connection,
match `root`, `mapID`, and `sessionID` to the independently reported active
selection, and suppress current-use presence for anything other than `ready`.

The iPhone also uses `bootID` as the device's boot identity for legacy
(non-operation) installs. Their result binds to the activation sequence, which
restarts on reboot, so the app normally binds it to the BLE connection that
observed the upload. After a reconnect, in the same app process, it keeps that
binding only when the new connection's `selectionHealth.bootID` equals the
value reported when the upload was observed. A changed or malformed `bootID`,
or firmware without `selectionHealth`, keeps the connection-only rule.
Admission of a new transfer stays per connection.
A live install additionally requires its exact durable Installed receipt: a
renderer ACK with failed receipt persistence cannot confer operation success.



## Companion delivery lifetime

Fresh and CoreBluetooth-restored iPhone connections use the generation and
deadline policy in [Owner session authentication](#owner-session-authentication).
Only a fresh connection can start discovery and a new handshake.
Neither an authentication callback nor elapsed time revives a retiring attempt.
Rejected Watch phone preparation uses the same cancellation boundary.

A critical application command owns all its members. Before first dispatch,
supersession invalidates every unsent member. After first dispatch, finish the
group and its receipt or retire the transport before sending successor state.
Repeated iPhone clears coalesce. New explicit route or maneuver state supersedes
the logical clear intent, even while the started group drains ahead of it.

iPhone retains an unconfirmed clear for the selected peripheral across reconnect
and resends a complete group after capability negotiation. Only a matching
application acknowledgement settles a capable peer’s clear. During capability
silence the compatibility empty route is best effort and preserves the intent
and same-device screen draft. A confirmed legacy reply permits best-effort
settlement.

HealthKit send completion and authoritative workout confirmation have independent
deadlines. iPhone retires a missing framework completion after eight seconds and
allows queued controls to progress, preserving monotonic control sequences and
terminal-choice uncertainty. A late callback cannot finish a successor attempt.
Watch bounds both mirroring startup and live sends at ten seconds and retries
through its recovery owner with the newest buffered snapshot. A timed-out attempt
cannot complete a successor, and debug checkpoints retain the recovery reason.
Terminal delivery keeps its separate shutdown bound.

WatchConnectivity route schema 2 adds `bicino.route.operationGeneration` (a
positive UInt64 encoded as decimal text) and `bicino.route.operationID` (UUID).
The content identity remains route UUID, revision, and hash. iPhone persists an
operation before submitting either immediate or file delivery; both carry the
same token. Retries retain it; a deliberate new install or delete advances it.
The Watch writes an operation journal before touching bytes and marks successful
application before acknowledging the exact token. Startup finishes journaled
deletions before making routes available. Completed deletion fences survive
archive removal, so delayed files cannot resurrect deleted content. An active
route may finish after a durable delete receipt, but cannot start again. A newer
install may intentionally supersede deletion. Conflicting or stale operations,
corrupt journals, and persistence failures fail closed.

Watch advertises `bicino.route.supportedSchema = 2` in application context.
The phone requires this before new transfers and shows an update instruction for
older Watch apps. Schema-1 messages remain readable for upgrade recovery, but cannot overwrite a
schema-2 fence or reinstall a legacy-deleted identity. New transfers require both
apps to support schema 2; a receipt without the submitted token cannot mark them
ready. Eviction and error receipts also identify their operation. The sender
cancels redundant file transfers after an exact ready receipt. The sender also
replays journaled deletion intent after a crash before UI bookkeeping, and
finishes local unlink after a crash following the receiver receipt. Rejection
keeps deletion pending for retry with 30-second to 30-minute backoff; a
`stale_operation` or `operation_conflict` rejection advances the deletion's
generation first, because resending the same token can never apply. When the
Watch is unavailable or predates schema 2, deleting a synced route removes the
iPhone copy immediately and delivers the journaled deletion once an updated
Watch is available, without waiting for reachability. Only a new explicit import
after completed cleanup can restore identical content.

Watch controller keychain cleanup uses a separate applied receipt containing the
exact validated revoke request and its response (`watchControllerRevocationReceiptV1`).
No owner key or controller credential is included. The phone retains its persisted
outbox until an accepted matching receipt arrives, including after restart.
Watch builds that send receipts advertise `bicino.controller.revocationReceipt = 1`
in application context; for them, WatchConnectivity enqueue/didFinish never
settles cleanup. A Watch without that flag predates receipts, so a successful
didFinish for the exact request is its strongest confirmation and settles it,
instead of retrying forever. Outstanding system
transfers are deduplicated, and absent/rejected receipts retry with 30–300 second
backoff when activated. Repeated keychain deletion is idempotent and scoped to the
same DeviceID and ControllerID; an old receipt cannot revoke a successor key.
Bike settings expose pending cleanup until it settles.

## Group rider portraits (GRUP v1, diagnostic rollout)

CAP2 extended feature word (TLV type `3`) bit `0` (`group_riders_v1`) requires
client version `30`, owner-authenticated
navigation writes, at least ATT MTU 150, PSRAM allocation, and diagnostic firmware.
Scoped Watch sessions cannot send these packets. Production does not advertise
the feature until physical display/transport qualification is recorded.

All fields are little endian. Packets use the existing protected navigation
characteristic, not a new characteristic. The 10-byte header is `GRUP`, version
`1` (u8), operation (u8), and a nonzero per-session epoch (u32). Phone resets the
epoch on connection, account, or ride change; disconnect/auth reset erases state
and pixel caches. An identical state retransmission is acknowledged as applied,
but never renews its position age; a reused sequence with different fields is stale.
The UI compares each badge presentation before touching LVGL and copies portrait
pixels only when its committed hash changes. Off-screen placement uses the ray
from the viewport center to the camera-projected rider, including near-plane
clipping; colliding badges retain the nearest rider. Up to eight stable local slots represent the nearest riders;
no Firebase UID, public ID, URL, or account token reaches firmware. Slot changes
are incremental within a session: an unchanged rider keeps its slot and committed
portrait, a rider who leaves or stops sharing before expiry is removed with
operation `2` at once, and a slot is cleared before reuse only when a nearer
rider replaces its occupant. A rider whose position expired stays parked in its
slot (firmware already hides it after 60 seconds), so a return resumes with the
same portrait hash and no transfer. The phone starts a new epoch (operation `0`)
only for a new BLE session, account, room or hardware capability, or when the
device answers a state or remove with result `1` because it no longer knows the
session.

| Operation | Bytes after header | Meaning |
| --- | --- | --- |
| 0 reset | none | Start epoch; repeated same-epoch reset is idempotent |
| 1 state | slot:u8, sequence:u32, lat:i32 E6, lon:i32 E6, age:u16 seconds, accuracy:u16 meters, course:u16 degrees or 65535, UTF-8 initials:4, pixel SHA256:32 | Exactly 65 bytes; WGS-84; reject invalid coordinates, age >=60, accuracy >100, or old sequence |
| 2 remove | slot:u8 | Immediately clear this slot and matching staging transfer |
| 3 image begin | slot:u8, SHA256:32 | One shared staging image; hash must match the current rider reference |
| 4 image chunk | slot:u8, offset:u16, 1–112 pixel bytes | Contiguous byte offsets; identical repeated chunks are safe |
| 5 image commit | slot:u8 | Exactly 3200 bytes of 40×40 RGB565 little endian; SHA256 verified before atomic publication |

Each accepted protocol attempt returns protected `GACK` (17 bytes): magic:4,
epoch:u32, slot:u8 (255 for reset), next image offset:u16, result:u8,
operation:u8, current rider sequence:u32. Result 0=applied, 1=stale/session or
offset mismatch, 2=malformed, 3=image hash mismatch. The phone permits only one
outstanding operation, checks epoch/slot/operation/sequence/offset, and retries at
most three times with a two-second ACK timeout. Navigation retains queue priority.
Initials use up to four whole UTF-8 bytes, padded with zeroes. Clients use ASCII with legacy firmware and may retain Latin accents with CAP2 record 7.
Image errors leave an initials fallback and never publish partial pixels.

Age includes server-reported capture age plus monotonic elapsed time; retries
cannot refresh an old fix. Rider markers fade at 15 seconds and expire at 60.
The complete portrait/distance footprint is constrained to the round screen (or
a rectangular safe boundary for 2.06-inch). Setting `39` scales that footprint
(64×62 px at normal size, up to 192×186 px at 300%) together with the portrait,
which firmware resamples bilinearly from the 40×40 transfer image into a fixed
120×120 PSRAM buffer per slot, and with the label fonts. The fit test, edge
placement and overlap grouping all use the scaled footprint, so the transfer
format is unchanged. Offscreen bearing is derived from
fresh own GPS through the same visible map projection; its distance is straight
line distance, distinct from the phone's confident same-route progress gap.
Overlapping footprints show a count badge. Pan/zoom gestures hide the layer until
the published projection is stable. The existing full-buffer/full-refresh display
strategy is unchanged.

## Persistent SD map library

See [Device map library](device-map-library.md) for lifecycle, limits, migration,
and physical qualification. No BLE characteristic or UUID changes.

Authenticated `MSTS` and `GET /map-transfer/status` include `mapLibrary`:

```json
{
  "schemaVersion": 1,
  "known": true,
  "automatic": true,
  "filesChecked": true,
  "busy": false,
  "revision": 1,
  "error": "",
  "selectedSessionID": "installed-session",
  "commandID": "<32 lowercase hex characters of the last explicit command, or empty>",
  "commandError": "",
  "coverage": {
    "known": true,
    "currentCovered": false,
    "blockX": 3299,
    "blockY": 890,
    "boundsMask": 1,
    "selectedSessionID": "installed-session",
    "suggestedSessionID": "another-installed-session"
  },
  "offset": 0,
  "total": 1,
  "maps": [{
    "sessionID": "installed-session",
    "mapID": "shanghai-map",
    "manifestReceipt": "<64 lowercase hex characters>",
    "signedManifestReceipt": "<64 lowercase hex characters, or empty for a legacy archive>",
    "displayName": "Shanghai",
    "payloadBytes": 1350000,
    "available": true,
    "boundsE7": [1210000000, 310000000, 1220000000, 320000000]
  }]
}
```

`coverage` is optional for backwards compatibility. It is a read-only storage-worker
result, never a selection request or upload receipt. `known:false`, a busy/partial
inventory, a changed `selectedSessionID`, or a different current GPS block makes
the result unusable for prompting. `blockX` and `blockY` are signed Web Mercator
meter coordinates truncated to int32 then shifted right by 12, matching renderer
block addressing. `boundsMask` is a uint32 bitmap in assembled inventory order:
bit i is set when the checked coordinate lies within map i's declared bounds.
Clients recompute it for the current GPS fix, and the firmware re-probes when
this membership changes even inside the same block. A known empty `suggestedSessionID` with `currentCovered:false`
means no completed usable installation has a renderer block at that location;
bounds alone cannot establish coverage. Pages must agree on the complete coverage
object as well as revision. The GPS loop queues suggestions only and never moves
the canonical selection. The landing-page confirmation opens Saved Maps; selecting
there remains a separate explicit authenticated action.

`automatic` is a legacy policy value; the app no longer exposes its toggle.
`automatic` is false while a manual **Use** journal is unsettled, because that
journal already pins the manual choice. `selectedSessionID` names only the root
the renderer acknowledged; after a failed library switch it keeps naming the
renderer's previous live map.

`filesChecked` is false while the device still compares the payload file sizes of
the listed maps with their manifests. The list is complete and usable meanwhile:
`busy` stays false, pages and commands are served, and every selection checks
the map's receipts and file sizes again before the pointer moves. Until the check
reaches a map, its `available` is the last known verdict, or `true` after a
restart unless the card records the map as damaged; it is not proof that the
files are intact. The end of the check changes `filesChecked` without a
new `revision`, so clients take it from the latest page and never page again for
it. A map that turns out damaged, replaced or gone publishes a new `revision`. A
missing field means that the files are checked. An explicit `library` refresh
starts the check again for every map.

`boundsE7` is optional. `payloadBytes` sums installed manifest payloads, excluding
archive framing and filesystem allocation overhead. Inventory is boot/connection
scoped, bounded to 32 maps, and not persistent evidence of a completed new upload.
Unknown, busy, malformed, duplicate-session, or future-schema inventory cannot
authorize app-side reuse. Exact signed reuse matches map ID, manifest receipt,
and signed manifest receipt. Version changes require installation.

Library commands require the existing owner-authenticated BLE envelope. Callbacks
only enqueue bounded work; the storage worker dispatches filesystem work through
the internal operation owner. Commands wait for map/firmware transfer mode to
exit and reject unresolved durable map operations with `library_operation_pending`,
except that removal may proceed while a *different* map's upload is Receiving or
Prepared (removal frees space for it); that upload's own map and any Accepted
activation still block it. Selection retains the prior
map, checks receipts and file sizes, and uses the existing canonical
pointer/readback/recovery mechanism. It does not read the files in full when the
previous map can be restored; without one it does, and refuses a damaged map with
`library_integrity`. The renderer must acknowledge the new root
before `selectedSessionID` identifies it as in use. The device then reads the map
in full in the background with `busy:false`; no field reports that progress. If
the contents are damaged, a new `revision` lists the map with `available:false`
and `error` `library_integrity`. Where possible the device then switches back to
the previous map by itself: `busy` is true until the renderer acknowledges it,
and `selectedSessionID` then names that map (see
[Device map library](device-map-library.md#switching-and-the-full-read)). This can
be over before a client has read a complete list. A client that waits for its
`library-select` therefore ends the wait as failed when a complete list with its
`commandID` names another `selectedSessionID` and the requested map is
`available:false`. Selection does not issue or
rewrite an upload operation's Installed receipt. Removal cannot delete
selected, transaction or live-renderer roots. A root that is only kept as the
rollback or in a selection anchor can be removed while the renderer shows the
selected map and that map's files are complete: firmware rewrites the anchors and
the pointer without it before deleting its files (see
[Device map library](device-map-library.md)). Otherwise the command returns
`library_in_use` and changes nothing. Selection anchors
and the operation ledger are bound to the device that wrote them. On a card moved
from another Bike Computer, that board's anchors protect no root and block no
selection. This board's anchors replace them one slot at a time and are
numbered above every anchor on the card, so recovery uses this board's anchor
from its first selection on. Its ledger does not gate library
actions, which therefore do not return `library_operation_storage` or
`library_operation_pending` for it. Recovery never restores another board's
anchor and refuses (`selection_anchor_device`) while one is the newest, such as
before this board's first selection.

A durable `PUT /map-transfer/sessions/<session>/install-stream` refused before it writes payload, such
as `stream_sd_full` (507) or `stream_storage_unavailable` (503) for a fresh
attempt, resolves its own Receiving operation as `failed` and returns that receipt
beside the error: `{"ok":false,"error":{"code":"stream_sd_full","message":"..."},
"operation":{...,"phase":"failed",...}}`. Interrupted uploads with durable progress
stay resumable, except for a full card. Reinstalling a damaged copy of the same
signed version returns 409 `stream_repair_requires_removal`; a protected root or a
different version in the same slot returns 409 `stream_session_conflict`. Neither
overwrites the existing copy.


BLE library inventory is paginated in four-map pages inside the existing MSTS
chunk stream. `offset` and `total` describe the immutable cached inventory at
`revision`; HTTPS returns the complete inventory at offset zero. The app requests
subsequent cached pages only after assembling the current one, and restarts at
zero if a revision, selection, policy, count, or ordering changes. Duplicate
sessions or malformed pages are rejected. A partial or connection-stale inventory
cannot drive reuse or removal. This keeps a full SD library from exceeding the
255-chunk status limit at reduced ATT MTUs. Busy pages are never assembled: while
the device is busy or the next snapshot pages, the app keeps showing the last
complete inventory from this connection (or none), never one page as the whole card.

Library follow-up semantics: `library-select|session|receipt|requestID` and
`library-remove|session|receipt|requestID` accept an optional 32-lowercase-hex client
request ID. `mapLibrary.commandID` / `commandError` echo only explicit command
results; coverage probes do not overwrite them. Pages must also agree on these
fields. `available:false` keeps a completed version with missing, truncated or
damaged payload files
visible for removal while disabling reuse. Busy rejections and owner failures
publish a revision and the exact request result. BLE status requests received
while a chunk stream is active schedule a fresh snapshot after it finishes.

Library work runs on the card this boot mounted. A Bike Computer whose card was
missing or failed at startup, or was lost since, has none until it restarts, so
it answers every queued library action at once with `known:false`, `busy:false`,
an empty inventory and `error` (and, for an explicit command, `commandError`)
`library_storage_unavailable`. It never leaves such a list busy. A card that is
mounted but failed a write check (`sd_unwritable`, `stream_storage_unavailable`)
still lists, and its library commands still run: removal is the remedy for a
full card, and a command that cannot write reports its own error.

## Route elevation profiles (ELV1 v1)

CAP2 extended feature word (TLV type `3`) bit `2` (`route_elevation_v1`)
requires client version `32`, an owner-authenticated session, ATT MTU of at
least 100 and the PSRAM session state. Firmware compiles the transport and the
optional Elevation screen (screen type `6`, legacy mask bit `6`) only where
`ROUTE_ELEVATION_SCREEN_ENABLED` is set: both the 1.75-inch and 2.06-inch
Waveshare development and production profiles enable it by default. An explicit
`ROUTE_ELEVATION_SCREEN=0` build override disables both the capability and the
screen. The screen is default-off in the user's screen selection and follows Ride
Stats in the cycle. Scoped Watch sessions are rejected. See
[Route elevation](route-elevation-profile.md) for the profile contract.

The phone owns retrieval, processing, statistics and route matching. Firmware
stages, validates and atomically activates a compact display profile, places
the marker from the phone's along-route progress and shows phone-computed
values; it never derives ascent or grade itself.

All fields are little endian. Frames use the protected navigation
characteristic; every frame starts with `ELV1`, version `1` (u8) and an
operation (u8).

| Op | Bytes after header | Meaning |
| --- | --- | --- |
| 1 state | token:u32, revision:u16, state:u8, reason:u8 | `0` cleared (token/revision may be 0), `1` loading, `2` unavailable, `3` failed. A non-ready state replaces any active profile. Reasons: `0` unspecified, `1` phone offline, `2` source not permitted, `3` service unavailable, `4` quota exhausted, `5` no coverage, `6` transfer failed, `7` route too long |
| 2 begin | token:u32, revision:u16, transfer:u16, bodyLength:u16, chunkCount:u8, reserved:u8=0, crc32:u32 | Starts staging; a new token/revision binding shows loading |
| 3 chunk | transfer:u16, index:u8, bytes | Strictly ordered, contiguous body bytes |
| 4 commit | transfer:u16 | Validates length, chunk count, CRC-32 (IEEE), body and binding, then activates |
| 5 progress | token:u32, revision:u16, sequence:u16, progress:u32 m (`0xFFFFFFFF` unknown), flags:u8, reserved:u8=0, elevation:i16 m, grade:i16 0.1 %, ascentRemaining:u16 m | Ignored unless it matches the active profile; repeated sequence ignored; progress clamps to the route length. Flags: on route, elevation valid, elevation estimated, grade valid, grade estimated, remaining valid, remaining is a lower bound |

The body is a 32-byte header — version `1`, flags (stats complete, includes
estimated, partial, ambiguous structures, ascent valid, range valid), source
(`1` GPX, `2` hosted terrain, `3` internal DEM), point count (2–192), token,
revision, coverage (per mille), route length (m), total ascent and descent (m),
minimum and maximum elevation (i16 m), estimated distance (per mille) and a
reserved zero u16 — followed by 7-byte points: distance:u32 m (non-decreasing,
within the route length), elevation:i16 m (`-32768` unknown, otherwise
−500…9000) and flags (grade band in bits 0–2, estimated bit 3, structure level
unknown bit 4, bridge or tunnel bit 5). The largest body is 1,376 bytes in at
most 64 chunks. The phone sends at most 160 points: min/max per bucket keeps
peaks, valleys and gap boundaries, while totals always come from the canonical
profile.

Each BEGIN and COMMIT returns a protected 16-byte `EAK1`: magic:4, version:u8,
op:u8, result:u8 (`0` applied, `1` stale, `2` malformed, `3` CRC mismatch,
`4` incomplete, `5` unsupported), reserved:u8, token:u32, revision:u16,
transfer:u16. A malformed BEGIN or COMMIT is acknowledged so the phone stops
waiting; an unknown frame version answers op `1` with `unsupported`. A staged
transfer expires after 10 seconds.

The iPhone sends a STATE or a complete BEGIN…COMMIT batch atomically, uses a
fresh random token per route and BLE session, takes a new nonzero revision for
every content change, waits up to 6 seconds for COMMIT, retries at most three
times with a new transfer ID and then sends `failed`/`transfer failed`.
Progress follows only after an applied COMMIT, at most once per second when it
changes and every 15 seconds otherwise. Stopping navigation sends `cleared`.
Disconnect, authentication changes and ownership reset clear the device state.

`protocol/fixtures/route-elevation-v1/transfer-v1.txt` holds golden bodies,
frames, progress, state and acknowledgement bytes; the Swift encoder and the
C++ decoder are both checked against them.
