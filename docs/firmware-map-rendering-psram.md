# Firmware map rendering and PSRAM budget

This is the source of truth for the ESP32 map renderer's memory and timing
budget. Values are tied to a Git revision and board profile; estimates are not
device measurements.

## Waveshare 1.75-inch budget

The 1.75-inch device has 8 MiB PSRAM. Guidance uses a 466 x 466 visible
viewport and a 96-pixel overscan on each edge, producing a maximum 658 x 658
RGB565 base frame. At the current LVGL-aligned stride:

| Frame / surface | Bytes |
| --- | ---: |
| One 658 x 658 RGB565 base frame | 865,928 |
| Two base frames (front + worker back) | 1,731,856 |
| 466 x 466 RGB565+A8 live foreground | 651,468 |
| Persistent surface total | 2,383,324 (2.27 MiB) |

The foreground formula is `466 * 466 * (2 RGB565 + 1 alpha)`; overscan applies
only to the two base frames. These are static sizes from PR #207 rebased on
`origin/main` `1e189980`, for `WAVESHARE_AMOLED_175`; they are not a runtime or
external measurement and use no map/navigation fixture. Free PSRAM,
largest-contiguous PSRAM, map-block cache, temporary
building workspace, and SD latency remain runtime concerns. No battery claim is
derived from these sizes.

## Activating a map while another is shown

A new map is checked and selected while the renderer still holds the shown one.
A dense city leaves about 1.3 MB of PSRAM free, less than one dense block and
its decoded records need, so an activation must not load a block:

- `MapTransferInstaller::validateLabelContracts` streams every block, building
  page, font and index through one workspace of about 43 KB. The workspace holds a
  16 KiB read buffer and the 24 KiB table of label runs, and does not grow with
  a block. Beside it are a building-page directory (at most 49 KiB while it is
  parsed), 32 bytes per block with places, 8 bytes per font bitmap, and the
  parsed manifest, which grows with the number of files.
- The renderer frees its own block and glyph caches before it reads the new
  map; see [Map activation work](firmware-startup-sequence.md#map-activation-work).

`tools/tests/test_map_activation_memory.cpp` holds an activation to 96 KiB with
blocks and pages close to the format limits.

## Rendering ownership and cadence

The LVGL task owns visible objects, the front RGB565 frame, the live route
foreground, and the arrow. A low-priority worker owns map-block IO, geometry,
building admission, and raw RGB565 rasterization into the hidden frame. It never
calls LVGL. A completed frame is published by a short UI-side pointer swap.

Each request carries a monotonic sequence plus diagnostic route revision and
navigation, style, map, and projection epochs. GPS movement and route-window
requests are coalesced: an active render
may finish and publish when those frame semantics still match, even if newer
position sequences exist. This prevents a long 3D render from being cancelled
continuously by the 750 ms intake cadence. Route geometry is a live foreground
input; navigation-session, style, map-root, projection, and screen
invalidations cancel at the next cooperative checkpoint.

The request center is led toward the rider's expected position using speed and
the most recent render duration. The 1.75-inch round viewport chooses a
64-96-pixel overscan from that measured demand; square viewports retain the
96-pixel gutter. The 16-pixel safety margin remains reserved. Immediately
before publication, the physical viewport is inverse-transformed into the
candidate frame. A frame that no longer covers the translated and rotated
viewport is rejected and replaced;
an already-uncovered candidate is never newly published. If later presentation
motion exhausts a visible frame's margin, it immediately schedules a
replacement while retaining the last complete frame.

While presentation is changing, the visible frame is translated and rotated at
UI cadence using one `PresentedPose`. The live route head, route line, and arrow
use the same pivot, anchor, and rotation delta. Pose/frame/route/style
signatures make stable ticks no-ops: they do not invalidate the base image or
clear and redraw the full foreground alpha plane. Test and real navigation use
the same 1 Hz device-pose heartbeat. Dead reckoning remains at full speed for
1.5 seconds, then linearly decelerates to a hard stop at 2.5 seconds, with a
distance cap of 70 metres. That cap is derived from the integrated horizon and
the supported 35 m/s input clamp, so it cannot end the missed-heartbeat bridge
early at a valid speed. This bridges one missed heartbeat without allowing
unbounded motion, and all visible layers stop from the same pose when the
horizon is exhausted. Heading-only route updates can rotate presentation but
do not redefine the positional path or interrupt convergence; each new phone
fix converges from the shared pose.

The full-speed window (1.5 seconds), hard horizon (2.5 seconds), and distance
cap (70 metres) are static defaults in `mapPresentation.hpp`. The distance cap
equals 35 m/s multiplied by the curve's 2.0 seconds of integrated motion at
the hard horizon. These static values were implemented in commit
`3d12fefdb8f13544cc697c0108a3d6f805052103`, based on `origin/main`
`836030c1bc3cf972a79e73f84e3500fd5a7f9b6a`. They apply to both
`WAVESHARE_AMOLED_175` and `WAVESHARE_AMOLED_206` and have no map/navigation
fixture; they are not runtime or externally measured values. Device validation
of the timing policy remains part of the physical gate below.

Authenticated GPS arrival time is captured before the NimBLE-to-UI mailbox.
The mailbox keeps the newest position but retains the count, last gap, and
maximum gap for valid packets coalesced during a UI stall. Presentation age and
diagnostics therefore remain tied to BLE transport rather than the later UI
drain.

The overscanned base canvas remains LVGL center-aligned; its position is an
offset from the resolved centered origin. Presentation converts the desired
parent-space pivot target to that aligned offset exactly once, so the 96-pixel
overscan crop cannot become a heading-relative base/route displacement.

## 3D-building admission

FMB v4 records are considered across all loaded in-view blocks and selected by
stable rider-distance and block/record identity. The default 8 MiB quotas are:

| Resource | Total | Extruded |
| --- | ---: | ---: |
| Records | 384 | 192 |
| Source points | 20,000 | 12,000 |
| Projected pixels | 650,000 | 360,000 |

Nearest records retain 3D; farther admitted records render flat roofs; records
outside the quota are deferred. Courtyard snapshots are clipped to the raw
surface and capped at 180,000 pixels. A building whose courtyard exceeds that
workspace remains rendered with its walls and a deterministic solid roof; only
the courtyard underlay restoration is deferred. A genuine allocation failure retries with
a smaller deterministic flat-footprint set. A timing checkpoint or GPS update
does not turn a healthy frame into a flat fallback.

The guidance-screen flag is deliberately separate from route/maneuver
availability. Bird's-eye and configured 3D buildings therefore remain active on
the Map + Navigation screen before a route starts. If course-up has no heading
yet, that idle first frame may be north-up; active guidance still requires a
measured course, route bearing, or prior valid guidance frame.

## Validation boundary

The focused host contracts cover worker ownership, semantic invalidation,
position-only coalescing, shared presentation transforms, heading fallback and
epoch reset, callback-arrival timing across mailbox coalescing,
one-missed-heartbeat prediction through the supported speed range,
heading-only updates after exhaustion, finite transport-loss stopping,
pre-publication overscan coverage, deterministic building
admission, solid-roof courtyard overflow, asynchronous runtime map activation,
and cross-version heading protocol behavior. The required physical gate is an exact
`WAVESHARE_AMOLED_175` build followed by device navigation with an FMB v4 pack in
idle guidance, test navigation, and real navigation. Record UI maximum gap,
display flush interval, render diagnostics, building counts, and free/largest
PSRAM. Until that run is completed, this document does not claim runtime
success.
