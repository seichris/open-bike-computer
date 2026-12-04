# Standalone Detailed Map gesture presenter — review record (2026-12-04)

Branch `fix/bicino-map-presenter`. The original implementation and device
evidence were prepared locally. The pull request records the published head
and the verification run against it.

## Source

- Implementation and simulator evidence base:
  `a29ef39668fa17256d4183dc4986f88ea1fcc132`.
- Tested emulator artifact: a dirty build on that base (`dirty-a29ef396`).
- Reported defect: on a 1.75-inch `WAVESHARE_AMOLED_175_REMOTE_DEBUG` build
  108 (`1323a7e2`) a two-finger spread commits zoom 3 to 2. The panel reaches
  2.035x, then one complete frame returns byte for byte to the original 1x
  picture, then the zoom-2 frame appears. `commitPinchZoom` put the old frame
  back at 1x on release and waited for the new raster.
- Change:
  - `esp32/lib/maps/src/mapViewPresenter.hpp` (new, host-testable, includes
    only `mapTransform.hpp`): one policy for pan, pinch, awaiting an eligible
    raster and easing. It keeps the requested camera, the accepted raster with
    its real projection, and the effective screen camera apart.
  - `maps.cpp`, `maps.hpp`: flat standalone gestures, the image transform, the
    rider marker and the route line read one presentation snapshot;
    publication asks the presenter before taking a ready frame and rebases in
    the same UI update as the buffer swap; a render failure during a wait is
    reported to it.
  - `mainScr.cpp`: the released pinch takes its zoom from the map view; the
    presentation is dropped when the tile is left.
  - `mapCameraAmoled.cpp`: the stable camera's 100 ms resubmission waits for
    the presenter's retry backoff.
  - `route_overlay.hpp/.cpp`: the route line takes the snapshot's scale.
  - Tests and tools: `esp32/tools/tests/test_map_view_presenter.cpp` (new),
    `test_map_guidance_integration.py` (wiring contract),
    `tools/development/checks.json` (registers the new host test),
    `esp32/tools/simulator_map_view_replay.py` (new, emulator replay).
  - Docs: `docs/map-stable-camera.md`,
    `docs/firmware-implicit-state-machines.md` (MAP-9a), this record.
- Outside the change: the recognizers, the render worker, the map engine, the
  two raster surfaces, Map + Navigation, perspective (3D Terrain) frames and
  e-paper. Those keep the older preview and settlement path.

## Risk

Medium. It changes what the flat standalone Map shows during and after a pan
or pinch on both AMOLED profiles (`MAP_STABLE_CAMERA=1`: 1.75-inch and
2.06-inch). There is no BLE, storage, map-format, partition or backend change
and nothing is persisted.

Recovery: revert the change. A board flashed with it needs the previous image
flashed again; no migration is involved.

## Review

Passes used: 3 of 3. Passes 1 and 2 were self-review by the implementing
agent. Pass 3 was an independent review of release wiring and publication
preparation.

- **Pass 1** (complete diff against the base, wiring read line by line, LVGL
  centre alignment checked against the library source): found VIEW-ZOOM-1.
- **Pass 2** (delta since pass 1, the whole presenter again, the publication,
  service and drag entry points, and the emulator results): clean for P0-P2.
  It added VIEW-PAN-1 as a documented limit.
- **Pass 3** (release wiring, recognizer ownership and affected contracts):
  verified VIEW-ZOOM-2 and its targeted host regression. The pending work
  remains runtime validation of the original two-contact reproduction.

| ID | Sev | Status |
| --- | --- | --- |
| VIEW-ZOOM-1 | P2 | Fixed and verified. The recognizer picks the released pinch's zoom from the requested zoom, while the preview starts from the picture on screen. A second pinch begun while an earlier one still waited or eased (or after a bounded zoom-out) would settle on a zoom the picture never showed. The presenter now derives the zoom from the displayed raster and scale (`pinchZoom`), `commitPinchZoom` returns it and `mainScr.cpp` assigns it. Covered by `testSecondPinchSettlesOnThePictureItLeftOnScreen`; mutant M3 is killed. |
| VIEW-ZOOM-2 | P2 | Fixed and verified. The recognizer could cancel an active release or clamp its ratio using the pending zoom before the presenter evaluated the visible scale. A presenter-owned pinch forwards the ratio and active release unchanged. The presenter preserves the previous camera for a same-zoom result. Covered by `testRecognizerDeliversSecondPinchWhenItsZoomWouldNotChange` and the main-screen integration contract. |
| VIEW-PAN-1 | P3 | Documented, not a defect. A raster has 64 spare pixels per side on the round panel, so a drag of up to 126 px per axis hands over without the picture moving. A longer one cannot be shown by either raster in between: the swap moves the picture by the excess and the rest is eased. Measured on the emulator (170 px drag: 63, then 107, then 170). Stated in `docs/map-stable-camera.md` and pinned by `testPanIsBoundedButKeepsItsFullIntent` and `testPanWithinTwiceTheSpareMarginHandsOverWithoutMoving`. |

Active findings: 0 at P0-P2.

Design decisions a reviewer should know:

- A gesture begun during a wait or an ease starts from the picture on screen.
  The part of an earlier drag that the bounded preview could not show is
  dropped (same as the older path, which also restarted from the visible
  centre). Within one gesture the full drag or zoom is what gets requested.
- A raster for the requested camera is always shown. A current job rendered
  for an earlier camera is shown only if it covers the held view; otherwise it
  is rejected as stale and the wanted camera is requested again.
- A failed render during a wait backs off (250 ms doubling to 2 s). Three
  failures, or 8 s without a raster, log one warning; the held frame, the
  requested zoom and touch stay.

## Commands and results

All executed locally on this Mac on 2026-12-04; nothing was reused, published
or uploaded, and no device command was run.

- **Presenter host test**, from `esp32/`:
  `g++ -std=c++17 -Wall -Wextra -Werror tools/tests/test_map_view_presenter.cpp`
  and the binary: `map view presenter tests passed` (21 tests). The same with
  `-O2 -fsanitize=address,undefined` also passed. Coverage by requirement:
  - publication continuity with an off-centre focal point:
    `testPinchPublicationKeepsAnOffCentreFocalPoint`;
  - a same-semantic result with another centre:
    `testCompatibleEarlierJobIsRebasedOnItsOwnCamera`,
    `testEarlierJobThatCannotCoverIsDeferred`;
  - interrupted gestures and easing:
    `testGestureDuringEasingStartsFromWhatIsDisplayed`,
    `testGestureDuringWaitStartsFromWhatIsDisplayed`,
    `testSecondPinchSettlesOnThePictureItLeftOnScreen`,
    `testCancelledGestureEasesBackWithoutAJump`,
    `testPanHandsOverToPinchAtTheVisiblePicture`,
    `testPublicationIsWithheldWhileAFingerIsDown`;
  - stale, failed and retried targets:
    `testStaleFailureRetryAndExhaustion`,
    `testAwaitDeadlineExhaustsWithoutLosingTheView`;
  - coverage clamping: `testPanIsBoundedButKeepsItsFullIntent`,
    `testPanWithinTwiceTheSpareMarginHandsOverWithoutMoving`,
    `testZoomOutIsBoundedAndHandsOffWhenTheWiderRasterArrives`,
    `testRectangularPanelAndUndersizedRaster`;
  - lifecycle: `testLifecycleReset`,
    `testLeavingTheMapKeepsTheRasterAndDropsTheGesture`;
  - projection and whole-pixel placement:
    `testRasterAgreesWithTheRenderersProjection`, `testRestIsTheIdentityCrop`,
    `testFollowingPinchKeepsFollowingTheRider`,
    `testImageTransformDrawsThePlacementOnWholePixels`.
- **Mutation check** (13 single-line mutants of `mapViewPresenter.hpp`, each
  compiled against the host test): all 13 killed. They cover no rebase on
  accept, presenting any earlier job, zoom from the requested scale, an
  unbounded preview, a gesture starting from rest, no failure exhaustion, no
  await deadline, scale not converted between zooms, pan intent lost on
  release, no easing, no retry backoff, the raster forgotten on leaving the
  map, and the new raster's own centre ignored.
- **Wiring contract**, from `esp32/`:
  `../tools/dev-env python tools/tests/test_map_guidance_integration.py`:
  `Ran 39 tests ... OK`.
- **Firmware build**, from `esp32/`:
  `env -u LD_LIBRARY_PATH ../tools/dev-env python3 tools/build_firmware.py WAVESHARE_AMOLED_175`:
  exit 0. `FIRMWARE_BUILD_PROVENANCE ... git=dirty-a29ef396... uploadEligible=0`.
  `firmware.bin` is 2,873,136 bytes, SHA-256
  `b15a9378b58fa98dd47722a5c9a00f65401fce44de46d1a4d1180efc01ad5db9`. No
  firmware source file is newer than that binary. The only warnings in project
  code are two narrowing warnings at `maps.cpp:2611-2612`, outside this change.
- **Emulator replay** (`esp32/tools/simulator_map_view_replay.py`, ordinary
  `WAVESHARE_AMOLED_175` build above, `seichris/esp32sim` at `216fc363`, its
  `golden-gate-t3.img` SD image): exit 0, 40 of 40 checks. Boot reports
  `target=WAVESHARE_AMOLED_175 build=110 git=dirty-a29ef396 fingerprint=526985B3`.
  The harness's pairing and navigation scenario passed, one boot, no panic,
  no view-exhaustion warning. Shifts are the rider arrow's movement in panel
  pixels against the first frame of each phase; the road under it (base
  raster) agreed within 1.1 px in every measured frame.

  | Phase | Drag | Held on release | After release | Final |
  | --- | --- | --- | --- | --- |
  | Pan inside the spare pixels | (-48, -24) | (-49, -23) | one frame, same place | (-49, -23) |
  | Pan past the raster's edge | (170, -130) | (63, -63) | (107, -67), (153, -113), (168, -128) | (170, -130) |
  | Second pan 0.05 s after the first | (-50, 0) then (0, 45) | (-50, 45) | no panel change | (-50, 45) |
  | Probe after that | (-40, 40) | (-40, 40) | no panel change | (-40, 40) |
  | Second pan with the picture at the edge | (-110, 90) then (-32, 0) | (-63, 63) | (-85, 63), (-94, 63) | (-95, 63) |
  | The same, mirrored | (110, -90) then (32, 0) | (63, -63) | (86, -63), (94, -63) | (95, -63) |

  The probe shows the interrupted pan received its raster: on the earlier
  raster that drag would have stopped at (-13, 18). No frame in any phase
  moved back toward the start. Three earlier runs of the same binary agree
  with it (the first with other drag paths). That first run's correlation
  estimate was misled by a picture with one straight road, which is why the
  script tracks features instead.
- **Check runner:** `tools/dev-env tools/dev-check` (automatic fast selection,
  45 checks). See "Check runner results" below.

## Check runner results

- First run, before the last host assertions, the emulator script and the
  docs were added: 43 passed, 2 failed. Both failures were the shared Mac's
  disk filling up during the run (848 MiB free): "GUI layout host tests"
  (`core cache entry needs about 0.3 GiB free ..., 0.2 GiB available`) and
  "Map stream format host tests" (the compiler aborted). Both passed when
  re-run alone with 12 GiB free
  (`--check esp32-host-map-stream-format-host-tests`,
  `--check esp32-host-gui-layout-host-tests`).
- Final implementation run before PR preparation: 45 of 45 passed, exit 0.
  The CI selection and gate policy was re-run after recording that result.
  The pull request lists the separate checks performed after VIEW-ZOOM-2.

Dirty-tree results are never published as reusable receipts.

## Not verified

- The reported two-finger pinch on a panel. The replay used the standard
  single-contact emulator input, so the pinch handoff is covered only by host
  tests. The local adapter used for the original two-contact reproduction was
  not used on the patched firmware. No hardware was used.
- A failed or exhausted target in the running firmware. An ordinary build has
  no way to fail or delay a render on request; the emulator shows the natural
  delay only (about 0.35 s between release and the new raster).
- A gesture begun inside the 160 ms ease in the running firmware. The ease is
  about three UI updates there and the first one is the earliest the harness
  can react to; a finger resting on the map beforehand holds the render
  request back (existing touch gating), so the ease starts only after it
  lifts. Host tests cover it.
- Sequence, zoom, scale and anchor values from the running firmware. The
  `MAPIO` trace is compiled only into the diagnostics profiles, which were not
  built. The emulator evidence is panel pixels and `SYS:` status lines.
- Exact flush boundaries. Emulator frames are panel-memory snapshots about 50
  times per emulated second; snapshots taken mid-write are left unmeasured
  (13 of 76 in the final run).
- `WAVESHARE_AMOLED_175_SIMULATOR`, `WAVESHARE_AMOLED_175_REMOTE_DEBUG`, the
  production profile, `WAVESHARE_AMOLED_206` and e-paper builds. Only the
  ordinary 1.75 profile was built, as `AGENTS.md` names it for the emulator;
  disk space did not allow a second environment.
- Physical acceptance on either panel.

## State

Draft pending hosted checks and a two-finger acceptance run on the patched
1.75-inch firmware.
