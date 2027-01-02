# Stable map camera: implementation and qualification

## Scope and rollout

The implementation follows [the orientation plan](https://github.com/seichris/open-bike-computer/blob/d43ef487db3a85691d186067fb78f1d0952ca877/docs/map-orientation-implementation-plan.md)
on GitHub main `e10aa7fa341366dd3b8e3ed74c0e069d414b8f0d`.
`MAP_STABLE_CAMERA=1` selects the new path in ordinary and production Waveshare
1.75-inch and 2.06-inch profiles (including derived diagnostic profiles). The
macro default remains off for unrelated targets. Production now advertises the
orientation capability; no map-format, backend, extrusion-quota, or benchmark-
ranking threshold changes with that rollout.

| Target | Source path | Physical acceptance | Production activation |
| --- | --- | --- | --- |
| WAVESHARE_AMOLED_175 | Implemented | Pending | Enabled |
| WAVESHARE_AMOLED_206 | Implemented | Pending | Enabled |

Do not treat host tests, a firmware build, or green CI as physical acceptance.
Production activation records explicit maintainer acceptance of the residual
risk; the gates below remain required before calling either panel physically
qualified.

## Display contract

- Course Up rotates geographic roads and building footprints together. Roof
  extrusion is recomputed in the camera and stays screen-vertical; it is not
  counter-rotated geographic geometry. Visible faces can change through turns.
- North Up fixes the map bearing and lets the position arrow rotate.
- Keep Upright rasterizes horizontal, unwarped text at projected road anchors.
  Follow Roads uses the perspective-projected segment tangent, normalized to a
  readable half-turn. Label language, density, text size, collision checks, and
  marker/UI reservations remain in force.
- Completed camera frames are cropped, never rotated to impersonate a new
  perspective. While a replacement runs, live route and position are projected
  against the accepted camera. A Course Up arrow is upright at the camera's
  accepted pose; it can move off-center and acquire a small residual angle as
  newer motion arrives. Forcing it upright during that interval would lie about
  its relationship to the displayed roads.
- The worker is asked for a replacement at most every 100 ms when displacement
  exceeds one projected pixel or bearing differs by at least 0.5 degrees.
  Outstanding lag remains measured, but the last complete camera, live route,
  and any in-bounds position marker remain visible until a replacement frame is
  accepted. Navigation never replaces an available map with a loading label.
  Static views do not expire merely because time passes. Gesture ownership is
  explicitly excluded from camera screenshot evidence.
- Map + Navigation prepares planned turns wherever the map moves with the rider
  (1.75-inch, bird's-eye, Battery Saving and 3D Terrain off). Within the time a
  frame needs, and at most 25 m before a corner of 25 to 135 degrees, the worker
  draws the view along the next street. That frame waits in the back buffer until
  a measured fix confirms the exit (`turnPublication` in `mapCameraTurn.hpp`). A
  missed turn, a wrong fork or a new route discards it. A refreshed route window
  that still takes the same corner and exit keeps it, and so does a rider who
  brakes and reaches the corner up to three seconds later than allowed for.
  Short legs that round a corner in the map data count as part of it: the turn
  begins where they begin, and the view faces the street 8 to 20 m behind them.
  Within 3 m of the corner a position cannot tell the two streets apart, so the
  course alone decides at 3 m/s or faster. Two fixes that agree with the movement
  between them also settle the turn: along the exit they show the view of a rider
  who cuts the corner, along neither street they discard it. After a stop, the
  stricter check on the exit still applies.
- A Course Up frame aims at the measured course, not at the rider arrow's 350 ms
  blend toward it. When the course leaves the frame being drawn by 30 degrees or
  more, the worker drops that frame and starts the new view. The number of drops
  between two complete maps is limited (`TurnedAwayStop` in `mapCamera.hpp`), so
  an erratic course cannot stop the map.
- On the same 1.75-inch view, a turn without a prepared view shows its streets
  and the live route first. The complete map follows from the newest camera. Map
  blocks that only the new direction needs are loaded before the streets. This
  applies when the measured course differs by 30 degrees or more from the shown
  map at 2 m/s or faster.
- On the flat standalone Map, pan and pinch share one presentation policy,
  `mapViewPresenter.hpp`. It keeps three cameras apart: the requested camera,
  the accepted raster with the projection it was rendered with, and the
  effective screen camera (that raster seen through a scale and offset). The
  base image, rider marker and route line read one snapshot of it. Releasing a
  gesture keeps the frame exactly as the fingers left it; it is not put back at
  1x for the old zoom. When a raster is accepted, the placement is rebased on
  that raster's own camera in the same UI update, so the world point under the
  fingers and the effective scale do not move, and only then is the residual
  eased out on the UI tick. A current job rendered for an earlier camera is
  shown if it covers the held view and otherwise skipped. The preview is
  bounded to the raster's pixels while the full drag or zoom is still what
  gets requested. With `m` spare raster pixels per side (64 at rest on the
  round 1.75-inch panel) a drag of up to `2m - 2` px per axis hands over
  without the picture moving. A longer one cannot be shown by either raster
  in between: the swap moves the picture by the excess and the rest is eased.
  A new gesture is accepted while waiting or easing and starts
  from the picture on screen; a released pinch asks for the runtime zoom
  nearest to that picture. A failed render backs off (250 ms doubling to
  2 s) and after three failures or 8 s reports exhaustion; the held frame,
  the requested zoom and touch all stay. At rest the placement is the identity
  crop described above. Perspective frames (3D Terrain), Map + Navigation and
  e-paper keep the older preview/settlement path.

## Ownership and memory

`mapCamera.hpp` holds pure projection, lag, coverage and scene-lease policies.
The existing single map worker owns decoded blocks and rasterizes into the
existing back buffer. `prepareMapScene` reuses a complete, epoch-bound block
rectangle when it covers a new camera's bounds. It invalidates that lease
before any block loader/evictor mutates it; incomplete coverage is retried,
not cached as complete. A scene generation identifies each prepared set. The
rectangle covers whole blocks; buildings are resident only
[near a view](fmd-building-pages.md#how-the-renderer-holds-buildings), so a
reused scene still refreshes them.

This is a separation of decoded-scene preparation from camera rasterization,
not a second geometry cache or four full-screen layers. The existing front,
back and route-overlay surfaces remain unchanged. Scene metadata is at most
32 bytes and each camera sample at most 40 bytes, enforced by static assertions.
Additional fixed metadata lives in request/result, diagnostics and frame-store
objects; one small LVGL status label is owned by the map screen. JSON export
has additive camera fields and may grow its existing bounded response buffer.
Measure peak memory and largest allocations with remote capture enabled.

Camera-specific label cache keys include the complete projection signature.
Candidates are laid out and rasterized in the visible crop rather than spending
label admission on overscan. Existing worker checkpoints, cancellation tokens,
semantic epochs, diagnostic-window admission, building quotas and recovery
remain authoritative. Camera requests coalesce without resetting outstanding
lag; publication advances reflected progress only to the accepted request time.

## Evidence schema

Renderer metrics add optional `camera` schema 1 with frame/scene identity,
request and observation timestamps, outstanding lag, displayed/target bearing,
marker angle, effective perspective, requested/effective rotation, label policy,
hidden/update-required flags, scene reuse, lag timing summary and maximum
Course Up marker residual. Samples are admitted only to their exact active
diagnostic window; a new window clears camera history. Idle observations do
not pad the lag histogram with zeroes. Bearings/marker angles use tenths of a
degree; top-edge scale uses thousandths. Times are wrapping firmware millis.

The remote frame endpoint keeps its RGB565 body unchanged and adds the bounded
`X-BikeComputer-Map-Camera` header. Its 18 comma-separated integers are:

```text
schema,enabled,frameSequence,sceneGeneration,requestedAtMs,observedAtMs,lagMs,
displayedBearingTenths,targetBearingTenths,markerAngleTenths,
effectiveTopScalePermille,requestedMode,effectiveMode,labelDensity,
labelOrientation,hidden,updateRequired,sceneReused
```

The header sample is copied with the pixels at the full-panel flush boundary
under the frame-store lock, not sampled when the HTTP request is answered.
`frameSequence` is the map-render sequence; the binary frame's sequence is the
separate panel-capture sequence. `enabled=0` means the capture cannot attest an
active stable camera (including other screens and gesture previews). Requested
mode is current intent; effective mode and labels belong to the accepted frame.
The iOS secure benchmark client validates the header and includes it in each
screenshot's evidence. Legacy missing headers and metrics without `camera`
remain readable; malformed present headers fail closed.

## Reproducible qualification

1. Run generated-contract verification, host camera tests with the feature both
   on and off, existing projection/building/label/presentation/job tests,
   capability/persistence tests, guidance/debug integration tests and Swift
   navigation tests. Build iOS through its repository wrapper. Build both
   firmware families through the locked helper or explicit both-target CI.
   `esp32/tools/simulator_map_view_replay.py` replays standalone Map pans on
   the 1.75-inch emulator and checks the held picture, the handoff and the
   marker from panel pixels. It is not part of dev-check, and the emulator's
   single touch contact rules out the pinch.
2. Confirm the connected model and stable USB serial, exact clean commit and
   remote-debug profile. Obtain fresh flash authorization and retain post-flash
   identity/ready evidence under `AGENTS.md`. Use a signed FMB v4 fixture with
   asymmetric roads, labeled streets and buildings. Record map/route hashes.
3. Run a separate bounded orientation capture, not the ranking sweep: hold
   headings 0, 90, 180, 270, 359 and 1 degrees for five seconds each, retaining
   transition and settled frame samples. Repeat North Up/Course Up, Keep
   Upright/Follow Roads, flat and all five perspective presets, full-screen and
   toolbar viewports. The debug transport's capture latency means it is not a
   high-frame-rate proof; use external video for every visible transition.
4. Exercise controlled delayed publication in a dedicated test build, heading-
   only input, invalid course, stops/prediction exhaustion, reroutes, changed
   settings/windows, pan/pinch settlement, map activation and screen teardown.
   Require horizontal Keep Upright text, vertical extrusion, footprint/road and
   marker/route agreement in every accepted frame; delayed views must retain the
   last complete map. Verify latest requests do not starve publication.
5. Measure moving-camera lag p95 <=250 ms and maximum <=500 ms, plus existing
   memory, UI/flush, SD, watchdog, transport and benchmark gates unchanged.
   Prepared-scene reuse avoids block preparation but does not eliminate raster
   cost; these performance targets are not yet demonstrated. If missed, disable
   the production flag again and optimize the view pass, not the acceptance
   limits.
6. Repeat normal physical navigation with real course noise/BLE jitter. Record
   daylight readability, tearing, battery/thermal behavior and both targets
   independently. Commit sanitized evidence and qualification decisions before
   proposing production activation.

Rollback removes the production enable flag/capability without deleting either
stored rotation preference. The app falls back to its capability-absent state.
