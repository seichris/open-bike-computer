# Device map library

Completed maps stay in their existing `/VECTMAP/.maps/<session>` folders.
Installing Chengdu no longer prunes a completed Shanghai installation. Abandoned
upload staging remains recoverable or reclaimable through the existing protocol.

## App behavior

Settings uses one **Saved Maps** list for iPhone, catalog, active-device and
retained SD versions. Inactive installed maps use the same upload icon as maps
on the phone; the action reuses the installed exact version. Tapping a thumbnail
opens its high-resolution preview directly, with a compact saved-to-Bicino or
iPhone-only status immediately below the image. Topography details and source
attribution follow without a full-height image spacer. Swiping an inactive map
exposes **Remove from Bicino**, with confirmation bound to the phone connection
and device identity. iPhone files and cloud references remain separate from SD
removal. Damaged copies stay visible with repair instructions. A library
download (an update or a claimed share) replaces the iPhone copies it
supersedes: once it is verified and saved, every other iPhone copy attached to
the same library entry, such as the original direct-job file, is removed with
its contour companion. Nothing is removed while a transfer runs. A copy that a
transfer without a settled result, a paused upload, an unfinished device
operation or a pending device install still uses is kept as a separate row until
it is removed by hand or a later library download finds it unused. SD
installations are unaffected.

When the upload action finds an exact verified signed version in a fresh device
inventory, it selects that installation over authenticated BLE. No map payload
or Wi-Fi session is sent. A different manifest/signature is a different version
and follows the normal validated installation path. A missing library capability
preserves compatibility with older firmware. Unresolved uploads still require
their own durable reconciliation; inventory is not a new upload receipt.

One case has no other answer: the Bicino restarted (or the app did) while a
legacy, non-operation install ran, so its terminal activation status can no
longer be bound to the attempt. The app then treats the map as installed when a
complete inventory lists exactly that signed receipt and map ID as available and
names it as `selectedSessionID`. The inventory holds completed installations
only, and the firmware reports a selected session only after this boot loaded it
in the renderer, so this is more than the map pointer, which moves before that.
While the inventory is still being read the app waits; if it does not prove the
installation, the result stays unknown and the row offers **Retry**. The
attempt's journal record stays unresolved either way, and durable operations
always need their own receipt.

The upload action waits for that inventory after every connection. Before it is
complete, the app cannot tell a new map from one the card already holds, and a
wrong guess sends a whole map again over Wi-Fi. While it waits, Saved Maps says
**Checking the maps on your Bicino…**. A map's preview calls it saved to the
Bicino only once its files are checked (`filesChecked`).

## Location-based switch prompts

GPS updates never silently switch maps. While following GPS, the device checks
current coverage and searches completed installations on the storage worker at
five-second intervals. It checks actual renderer blocks, so a route corridor's
bounding rectangle cannot claim an empty interior as coverage. One probe per
4096 m Mercator block and declared-bounds membership is cached until refresh or selection; temporary failures
back off and do not report a false absence of installed coverage.

The authenticated inventory includes a coverage result bound to its current
renderer selection and GPS block. The foreground landing page waits for a fresh,
complete inventory and a usable matching GPS fix. When the current map does not
cover the location and another installed map does, **Switch Bicino map?** offers
**Cancel** or **Open Saved Maps**. The latter opens Settings scrolled to Saved
Maps; it does not select anything. Cancel suppresses that prompt for the same
connection, selection, suggested map and GPS block. Prompts wait during rides,
navigation, other sheets and map operations.

If no installed map covers the location, the existing **Download Map** /
**Choose Area** onboarding remains. An unknown or busy coverage probe cannot
trigger that download prompt. Older firmware without a map library keeps the
existing download flow. Pan/browse mode does not probe the user's current GPS.
There is no automatic network request or download when coverage is missing.

The old `automatic` field and policy commands remain for protocol compatibility;
the current firmware GPS loop only queues a read-only suggestion. The app no
longer exposes an automatic-selection setting.

**Use** pins a manual map and persists automatic selection off. It first journals
its exact target (`/VECTMAP/.library-selection-intent.json`), then moves the
canonical pointer. The manual policy is written only once the renderer has
acknowledged that pointer, or when a reboot finds it durable. A crash between
the pointer and policy writes is settled from the journal at the next library
task. A Use that is refused, fails, or is rolled back after a renderer failure
drops the journal and leaves automatic selection as it was. While the journal is
unsettled the inventory reports `automatic: false` and no automatic switch runs.
A failed library switch leaves the renderer on its previous root, so **In use** and
live-renderer removal protection keep naming that map; the version that never
loaded can be removed. If the pointer cannot follow the renderer back, health
reports `rollback_failed` and both maps stay protected. Choosing another map in Saved Maps selects that version explicitly. Invalid automatic candidates are excluded
from repeated selection until an explicit library command/refresh or a reboot.
Temporary upload/storage-busy conditions remain eligible for a later retry.
Label/font contract failures are candidate verdicts and are not probed again
until then. Renderer acknowledgements and rollback invalidate the position
cache so another covering version can be tried after a failed switch.

## Listing after a restart

Reading every map's metadata and comparing the size of every payload file took 13
to 15 s of card time on a 1.75 test card full of dense maps (2026-12-24), and
drawing the map comes first. On a moving dense
map the worker gets the card for only a few files every few seconds, so the
list used to appear after 40 to 100 s. Listing and checking are therefore
separate:

1. **List.** `/VECTMAP/.library-index.jsonl` holds the metadata of the last
   published list, with a SHA-256 over its content. A refresh reads the folder
   names under `/VECTMAP/.maps` and takes the metadata of a known folder from the
   index. Folders that are gone are dropped, and a folder the index does not know
   has its manifest and markers read. The list is then published with
   `filesChecked: false`.
2. **Check.** Afterwards the storage worker reads each listed map's manifest and
   markers again and compares the size of every payload file, in slices of
   about 250 ms at most that end as soon as a map frame waits. Commands, transfers and
   page requests do not wait for the check; it continues after them. A refresh,
   a selection, a removal and a transfer drop what the check has read of its
   current map, so that map starts over and its manifest does not take memory
   from them. An upload into the folder of a listed map has that map checked
   again. Only a difference publishes a new revision.

The index only spares reads; it is never evidence. Selection and removal read the
map on the card, not the index: selection reads its metadata, receipts, markers
and file sizes again, removal still refuses the selected map and the
recovery maps, and a reinstall still inspects the existing copy. A missing,
damaged or outdated index costs time, not correctness: the refresh reads the
metadata from the card and writes a new index. The index is replaced atomically
and only when the set of installations changed. It does not store the file
verdict, so every restart checks the files again.

## Switching and the full read

A switch used to read three maps in full before the pointer moved: the chosen
one (twice, once for its checksums and once for its label contract), the one
being left and the one before it. On a 1.75 with about 16 maps that took
1 min 35 s to 2 min 42 s (2026-12-24). Installation has already read the same
bytes in full, so what a switch can find is damage since then. That does not
have to be known before the map is shown.

**Before the pointer moves** the firmware checks that no activation is
interrupted, that the manifest matches its receipts, that the install finished,
and that every payload file has its full size. It then writes the marker
`.contents-check` with `pending` into the map's folder. The renderer still
opens the map with its own probe (one block, the label font, the reader
profile) before it accepts the switch, and rolls back if that fails.

**Afterwards** the storage worker reads the shown map in full and compares each
file with the SHA-256 in the manifest. This starts once the renderer shows the
map and the file sizes of the listed maps are checked. It runs in the same
slices of about 250 ms at most as the file check, so map frames, commands,
transfers and shutdown go first. It continues at the same byte, and after a
command or a transfer at the start of the current file. The list stays usable
and `busy` stays false.

- **Everything matches:** the marker is removed. The map is not read again
  after further switches until the next restart.
- **A file differs twice in a row,** and the card can still read the map's
  manifest: the marker becomes `damaged`. The map is listed as **Files need
  repair**, `error` is `library_integrity`, and it cannot be selected any more.
  The board then switches back to the previous map, like any other library
  switch, with renderer acknowledgement and rollback. The damaged map can then
  be removed and installed again.
- **The card cannot be read:** no verdict. The check tries again later with
  growing pauses.

The marker records what is *owed*, never that a map is good: a stored "good"
could not notice later damage or a card changed in a computer. Therefore:

| Event | Effect |
| --- | --- |
| Power loss after a switch | `pending` is still there, so the full read starts over after the restart. |
| Power loss after damage was found | `damaged` is still there; the switch back follows after the restart. |
| Installing the same version again | Installation reads all files and removes the marker. |
| Removing the map | The marker goes with the folder. |
| Card changed in a computer | File sizes are checked after every restart, contents with the next switch to that map. |
| Upload into the folder of a listed map | Drops this boot's knowledge that the map was read. |

**Going back needs a map to go back to.** If there is no complete previous map
that is free of known damage, for example because nothing is selected, the
switch reads the chosen map in full first and refuses it with
`library_integrity` when it is damaged. This takes as long as it did before.
If the previous map is removed or damaged only after the switch, a damaged
map stays selected. The renderer leaves out blocks whose own checksum fails.
The rider has to select or install another map before the damaged one can be
removed.

What the renderer notices by itself while drawing:

| Data | Check while drawing |
| --- | --- |
| Blocks (`.fmb`) version 3 and later | CRC-32 per section; a bad block is not drawn |
| Blocks version 1 and 2, text blocks (`.fmp`) | Structure only, so changed coordinates or colours are drawn |
| Building pages, terrain, nearby places | CRC-32 |
| Street label font (`street-labels.fma`) | Structure only; repeated glyph failures roll the map back |

The full read therefore remains the only complete check, in particular for old
blocks and the label font.

There is no progress percentage. The steps of a switch are too few and too short
to measure one honestly, and progress of the background read would suggest that
the rider has to wait for it. An indicator in the row of the chosen map while
`busy` is true is enough.

## Storage and recovery

Inventory admits only completed signed streams with matching consumed markers and
manifest receipts, or existing verified archive installations. The file check
behind the list then compares the payload file sizes.
Prepared and uncommitted roots are excluded. A selected or previous map whose
consumed-marker write failed is completed all the same: boot, uploads, and each
library selection or refresh retry the missing marker, which returns it to the
inventory. While the previous map's cleanup keeps failing, a selection of any
other map fails with `stream_settle_previous` without moving the pointer and an
upload is refused with 503 `stream_settle_previous`; either would push that map
out of the pointer, where its marker counts as pending work. Selecting the
selected map or switching back to the previous one keeps both in the pointer
and is allowed, and switching back lets uploads resume. Refresh still lists the
library. Completed versions with missing or
truncated payloads remain visible as **Files need repair**; they can be removed
but cannot authorize reuse or automatic selection. Cancelled
retransmissions preserve a previously completed version even after it has aged
out of the active/rollback selections, and a mismatched stream cannot overwrite
a completed slot in place. Versions whose contents were found damaged are
listed the same way. [A selection](#switching-and-the-full-read) checks
receipts and sizes and leaves the full read to the background. Reuse
switches the recoverable canonical pointer and clears/reloads the renderer's
existing cache through its established activation mailbox. It copies no map
payloads and creates no new upload or terminal operation receipt. Reuse waits
for the exact client request ID and renderer acknowledgement; unrelated automatic
errors cannot complete or fail that waiter. Physical acceptance must measure the
switch and the background read with real city packs before a release.

An identical signed re-upload of a completed version keeps that version's
completion evidence (`.library-retained`) while the new operation owns the root.
If the operation fails (for example after a renderer rejection), the version is
restored as completed instead of being discarded as staging. An upload never
overwrites a damaged copy. Reinstalling the same version returns 409
`stream_repair_requires_removal`, and Settings offers an explicit **Remove**
for **Files need repair** entries before a fresh install. Protected roots and
other versions in the same slot return 409 `stream_session_conflict`.

Removal renames a verified version, once nothing protects it, to a deletion
tombstone.
Boot and refresh cleanup reclaim tombstones after an interrupted recursive delete.
A bounded first 32-entry inventory remains removable even if external SD changes
have added more versions.

The previous selection, independent selection anchors, and interrupted
transactions remain protected from every automatic cleanup. An explicit removal
may still take a map that is only kept for recovery (the previous selection or a
map that a selection anchor names). The firmware first proves the selected map:

- no activation is interrupted and no operation is waiting for its commit;
- the renderer shows the selected map (`ready`), with no acknowledgement open
  and no read error since;
- the selected map's receipts match and all its files are present in full size;
- both selection anchors are readable by this firmware.

If one of these fails, removal returns `library_in_use` (`library_busy` for an
interrupted activation) and changes nothing. Otherwise it rewrites the recovery
records, one at a time and each with a readback, and only then removes the files:

1. The older anchor slot becomes the newest anchor. It names only the selected
   map. The next switch keeps this record as it is.
2. The other slot names only the newest map that is still kept, or the selected
   map again if there is none. A record counts only while every map it names is
   intact, so with one map per record, damage to one map cannot take the way
   back to the other.
3. The pointer is rewritten if the removed map was its previous selection. The
   map from step 2 becomes the previous selection.
4. The map directory is renamed to its tombstone and deleted.

A power cut before step 4 leaves every map installed, and after any step the
same map stays selected: if the pointer is lost, the anchor of step 1 restores
the same map. Maps that no record names any more stay installed; the rider can
select or remove them. A kept map with missing files is skipped as a fallback,
because recovery could not use it.
What the rider gives up is the way back to the removed map. After the last kept
map is removed, a selected map that is damaged later has no replacement until
another map is installed or selected.

The checks compare receipts and file sizes. They do not read the maps in full,
which would take minutes for a large city. The background read may still be
going on for the selected map; removing its previous map then gives up the way
back in case damage is found. A selected map that is already known to be damaged
is no replacement, and removal returns `library_in_use`.

Recovery reads a map in full before it restores one. A new recovery record is
written after checking receipts and sizes. It does not name a map that is known
to be damaged. A map that still owes its full read does not replace the older
record of this board either, so that several quick switches leave both records
on maps that were read.

If every map that the anchors name is damaged, the card has no selection
(`selection_anchor_unusable`). That does not block installing or selecting
another map. The damaged map can be removed, even while nothing is selected.
That rewrites the records in the same way for any recorded map that is left, or
deletes them, so that the same map can be installed again. The first write then
replaces a record that names the removed map, so a record for another map stays
readable until the new one is written.

The selected map itself is never removable. Completed
versions persist until explicitly removed; an update does not destroy its older
version. Invalid/staging state still uses the existing bounded recovery rules.

Selection anchors and the operation ledger record the device that wrote them.
A card moved from another Bike Computer keeps both, but they are not this
board's evidence:
- That board's anchors protect no map from removal and never block a selection.
  This board's anchors replace them one slot at a time and are numbered above
  every anchor on the card. From this board's first selection on, its own
  anchor recovers a lost pointer.
- Its ledger does not gate Use, Remove or automatic selection. Its operations
  cannot progress here.
- Recovery never restores another board's anchor. It refuses
  (`selection_anchor_device`) while one is the newest anchor on the card, such
  as before this board's first selection. If the pointer is lost then, the
  rider selects a map again.

Before this rule, a moved card refused every install and Use on the new board
with `stream_active_write`.

The authenticated inventory supports **32 completed maps**, delivered in four-map
BLE pages and assembled within one connection and snapshot revision. Installation
refuses a 33rd map before receiving its payload and asks for an explicit removal;
it never silently evicts a city. Payload sizes exclude filesystem allocation,
metadata and archive overhead. Space availability remains enforced by the
manifest preflight: remaining payload bytes, conservative FAT cluster slack and
metadata reserve are checked before the first payload file. A full card or a
33rd-map attempt directs the app to **Saved Maps** for removal.
A durable upload refused before it writes payload resolves its own operation as
Failed and returns that receipt with the error. Neither the device nor the phone
then keeps a pending installation that would block the removal. Removal also
proceeds while a different map's upload is paused or prepared; that upload's own
map and committed activations stay protected. **Use** and the automatic toggle
still ask the rider to resume or cancel a pending installation first.

Existing verified version folders are discovered in place. Original flat
`/VECTMAP` files are preserved as migration evidence; folders without an installed
manifest/receipt cannot be treated as an identified library version. They need
one verified installation to become selectable library entries. No migration
renames or deletes those files.

## Qualification

Host coverage includes retained-map cleanup, exact version matching, selection
without file moves, damaged contents, failed pointer writes, restart recovery,
protected removal, pending-stream exclusion, deterministic overlap selection,
and malformed/duplicate/future-schema inventory, paginated snapshot fencing,
cancellation of retransmissions to retained versions, production controller
execution with empty/partial/pending operation ledgers, automatic negative coverage
caching, allocation-failure handoff recovery, owner dispatch rejection, SD-space
preflight, interrupted removal, failed-renderer fallback in the same block,
label-contract rejection caching, paused-upload/current-coverage behavior,
allocation recovery and maximal BLE inventory page size. Review follow-ups add:

- full-card rejection resolving only its own operation, with removal still permitted;
- retention of an identical, aged-out version through failed re-activation and reboot discard;
- damaged-copy and protected-copy reinstall refusals, and removal-then-reinstall repair;
- removal of kept maps: refusal while the selected map is unproven, promotion of the next fallback, skipped
  damaged fallbacks, a moved card, and a power cut at every write step with two and with four maps;
- bounded owner-dispatch backoff without revision churn;
- renderer health after failed manual and automatic switches, including rollback failure;
- the manual-Use journal at every pointer/policy crash boundary, policy-write failure and renderer rollback;
- listing from the saved index, a damaged index, a power cut at every index write step, and the background
  file check giving way to commands and transfers, starting over after them and correcting the list;
- a switch that reads no payload, the full read afterwards giving way to the renderer, commands, transfers and
  shutdown, a file damaged without a size change, a power cut at every write of the switch, the verdict and the
  switch back, no map to go back to, a failing card, and a renderer that refuses the switch back.

Physical acceptance remains required separately for the 1.75 and 2.06 boards:

1. Install two disjoint signed maps and verify both remain in inventory after a
   further installation and a full power cycle.
2. Select the older map from Saved Maps, confirm zero payload upload and a fresh rendered frame.
3. Drive the test GPS between covered locations and an uncovered location;
   verify switch/download prompt routing, Cancel, route-corridor holes and explicit selection.
4. Interrupt an update and selection, then cold boot and verify recovery without
   admitting uncommitted content or losing another completed map.
5. Remove a recently used map right after switching away from it, then the last
   other map. Confirm that the shown map stays on screen, cannot be removed itself
   and is still selected after a full power cut during a removal, and that
   iPhone/cloud copies remain available.
6. Restart with many dense maps, once standing still and once with a moving map.
   Measure the time from the connection until the upload arrows are active, and
   confirm that the first map and the moving map draw as fast as before.
7. Switch between a small map and a dense city, both directions. Measure the time
   from **Use** until the row says **In use** and the map is drawn. Then ride
   with the dense map moving during the background read: compare frame times and
   free memory with an idle board, and note how long the read takes.
8. During the background read, switch again, refresh, remove another map, start a
   transfer and cut the power. Confirm that each starts without a noticeable wait
   and that the read continues afterwards.
9. On a test card, change bytes in one file of a map without changing its size.
   Select the map and confirm that the board returns to the previous map by
   itself, that the row says **Files need repair**, and that removing and
   installing the map again works. Repeat without another map on the card, and with
   a power cut between the finding and the switch back.

Build and host checks are not SD durability, radio, or physical display proof.
This change must not be merged into production or released before both target
gates pass or the maintainer explicitly accepts the remaining hardware risk.
