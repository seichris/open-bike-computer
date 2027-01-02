# Map visual styles and A/B builds

The AMOLED renderer can draw the same map in five styles. The style
is a compile-time choice, `MAP_VISUAL_DETAIL`, that is independent of remote
debugging, map-signing trust, route replay and the building quotas.

| Value | Style | What it draws |
| --- | --- | --- |
| `0` | Classic | Colors stored in the map pack and wall shading relative to the screen. |
| `1` | Enhanced | One palette for land, parks, water, streets and buildings, four building tones by height, distance fog, and wall shading fixed to the map. |
| `3` | Balanced | Enhanced colors, windows on eligible walls and solid street widths based on road class. The route stays in the foreground. |
| `4` (AMOLED default) | Balanced with depth and trees | Balanced with a smooth route behind buildings and mapped trees along Orchard Road in Singapore. |
| `2` | Full | Enhanced, plus facade windows, outlined streets, a smooth route that passes behind buildings, the mapped Orchard Road trees, and denser label defaults. |

The numbers are build IDs. Ordinary and production AMOLED builds use
`4`, including the GNSS variant. This keeps the solid road strokes,
window patterns and label defaults of Balanced. The choice does not change
saved settings or require an app update. The tree data is local to Orchard
Road, so maps outside that area show no added trees.

On supported firmware, open a Map or Map + Navigation screen in the app
and choose **Map Content → 3D Map Details**. It starts on for new and existing
screens. Each screen keeps its own choice, including duplicate screens.
Turning it off skips mapped trees and the building coverage mask, and draws
the route in the foreground. On production AMOLED this gives the Balanced
look. Windows, road widths, label settings, building limits and the separate
3D Buildings control stay as they were. Full also keeps its road outlines.
Nearby and e-paper screens do not offer the switch.

## Day and night colors

Every style except Classic has a dark palette for night and a light one for
daylight. The rider chooses in the app with **Map Colors**, in **Settings →
Bicino & Bike Sensors** or in the settings of any map screen. The choice covers all map screens of
that Bicino, is stored on the device and starts as Night. It changes colors
only: widths, windows, trees, labels and building limits stay the same. See
map setting `43` and CAP2 TLV type `8` in `ble-protocol.md`.
E-paper and Classic images have one palette and do not offer the choice.

An explicit `MAP_VISUAL_DETAIL` overrides the board default. A Remote Debug
image starts with the rider's palette. Replay profiles that name a palette keep
it, and all of them keep Full. E-paper keeps its monochrome drawing. Styles
that require a route mask cannot be built for monochrome panels.

## Compare the styles on a board

Use images from one commit. Each comparison profile is the production profile
of that board plus the style flags, so nothing else differs. It has no remote
debug service, development signer, replay or POI search.

| Style | 1.75-inch profile | 2.06-inch profile |
| --- | --- | --- |
| Balanced with depth and trees | `WAVESHARE_AMOLED_175_PRODUCTION` | `WAVESHARE_AMOLED_206_PRODUCTION` |
| Classic | `WAVESHARE_AMOLED_175_MAP_CLASSIC` | `WAVESHARE_AMOLED_206_MAP_CLASSIC` |
| Enhanced | `WAVESHARE_AMOLED_175_MAP_ENHANCED` | `WAVESHARE_AMOLED_206_MAP_ENHANCED` |
| Balanced | `WAVESHARE_AMOLED_175_MAP_BALANCED` | `WAVESHARE_AMOLED_206_MAP_BALANCED` |
| Full | `WAVESHARE_AMOLED_175_MAP_FULL` | `WAVESHARE_AMOLED_206_MAP_FULL` |

```sh
cd esp32
python3 tools/build_firmware.py WAVESHARE_AMOLED_175_MAP_BALANCED
```

Identify the connected board before a build or upload, as `AGENTS.md`
describes. Keep the same installed map, position, zoom, tilt, route and label
settings for every image. Compare all five styles at night with navigation labels off. Check Full
separately at its default density. Then switch **Map Colors** to Day on the same
image; no separate build is needed.
Include both a dense center and a quieter area. Check that minor streets remain
distinct from major roads and the route stays readable through turns.

Production profiles have no serial log and no renderer timing, so these images
show appearance, smoothness and stability. To measure stages, add the same
`-DMAP_VISUAL_DETAIL` value to a local copy of the board's
`*_MAPIO_DIAGNOSTICS` profile and to its Classic counterpart.

Only the `*_MAP_*` comparison profiles are for testing. CI and release
workflows continue to build the standard production images.

## What each style costs

Enhanced reads colors from tables that the compiler fills in. Per building it
adds one table lookup by height and depth, and per wall one integer comparison
in place of the screen-space one. It adds no pass, geometry, allocation or
per-pixel work.

Balanced draws windows on eligible walls and streets in one solid pass with
Enhanced’s colors. It uses Full’s street widths and extends the same adjustment
to tagged tracks and paths so that narrow paths stay in proportion. Solid
lines round directly from the projected coordinates, including at raster cell
boundaries. Balanced keeps Enhanced’s label defaults and live foreground route.

The AMOLED default adds tree drawing and a building coverage mask in PSRAM.
On eligible guidance frames, the renderer draws the route into the map.
If it cannot allocate coverage it keeps the live route. Reference tracks
and terrain use live composition. Styles with route depth skip preparing
a hidden map to avoid retaining another mask, so switching to the map can
take longer. Both smooth and opaque live routes can reuse a painted layer
when the ordered strokes, frame, viewport and style stay unchanged. Terrain,
reference tracks and active gestures still draw directly.

Full also adds a second street pass for smooth outlines and denser default
labels. All styles keep the same building quotas, point and pixel limits,
extrusion threshold, map format and camera.

## Behavior to know

- Fog applies to buildings and trees, which already have one depth each. Areas,
  streets, water and the route stay clear at every distance. A flat map has no
  fog.
- Light comes from the west-northwest of the map. A wall keeps its shade while
  the map turns, for either ring winding and inside courtyards.
- A color that the palette does not know, for example from another map build,
  is drawn as stored.
- Rail lines are black in the map pack and so invisible on Classic.
  Enhanced, both Balanced variants and Full show them.
- Label density 3 is only a default in Full. A choice made in the app wins.

## Code and tests

- `esp32/lib/renderer_tuning/map_visual_style.hpp`: the choice and its features.
- `esp32/lib/maps/src/mapVisualPalette.hpp`: both palettes, tones and fog.
- `esp32/lib/maps/src/mapBuildingRenderer.hpp`: `wallSurfaceForMapEdge`.
- `esp32/tools/tests/test_map_visual_style.cpp`: compiled once per style.
- `esp32/tools/tests/test_map_building_renderer.cpp`: shading while turning.
- `esp32/tools/tests/test_firmware_profile_config.py`: the comparison profiles
  add only the style flags, and no other profile carries them.
