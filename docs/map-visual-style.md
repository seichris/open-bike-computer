# Map visual styles and A/B builds

The AMOLED renderer can draw the same map in three levels of detail. The level
is a compile-time choice, `MAP_VISUAL_DETAIL`, that is independent of remote
debugging, map-signing trust, route replay and the building quotas.

| Value | Style | What it draws |
| --- | --- | --- |
| `0` (default) | Classic | Colors stored in the map pack and wall shading relative to the screen. |
| `1` | Enhanced | One palette for land, parks, water, streets and buildings, four building tones by height, distance fog, and wall shading fixed to the map. |
| `2` | Full | Enhanced, plus facade windows, outlined streets, a smooth route that passes behind buildings, the mapped Orchard Road trees, and denser label defaults. |

`MAP_VISUAL_DAY=1` selects the day palette for Enhanced and Full; night is the
default. Classic has no day palette, so that combination does not compile.

Every ordinary and production build stays Classic until Enhanced and Full have
been timed on both boards. Two exceptions keep their own choice:

- The design profiles of `WAVESHARE_AMOLED_175_REMOTE_DEBUG` (`design-night`,
  `design-day` and their variants) are always Full.
- E-paper has its own monochrome drawing and ignores the style. A Full build
  for a monochrome panel does not compile.

## Compare the styles on a board

Use images from one commit. Each comparison profile is the production profile
of that board plus the style flags, so nothing else differs. It has no remote
debug service, development signer, replay or POI search.

| Style | 1.75-inch profile | 2.06-inch profile |
| --- | --- | --- |
| Classic | `WAVESHARE_AMOLED_175_PRODUCTION` | `WAVESHARE_AMOLED_206_PRODUCTION` |
| Enhanced | `WAVESHARE_AMOLED_175_MAP_ENHANCED` | `WAVESHARE_AMOLED_206_MAP_ENHANCED` |
| Enhanced, day | `WAVESHARE_AMOLED_175_MAP_ENHANCED_DAY` | `WAVESHARE_AMOLED_206_MAP_ENHANCED_DAY` |
| Full | `WAVESHARE_AMOLED_175_MAP_FULL` | `WAVESHARE_AMOLED_206_MAP_FULL` |
| Full, day | `WAVESHARE_AMOLED_175_MAP_FULL_DAY` | `WAVESHARE_AMOLED_206_MAP_FULL_DAY` |

```sh
cd esp32
python3 tools/build_firmware.py WAVESHARE_AMOLED_175_MAP_ENHANCED
```

Identify the connected board before a build or upload, as `AGENTS.md`
describes. Keep the same installed map, position, zoom, tilt, route and label
settings for every image. Good places are a dense center with towers and
courtyards, a river with bridges, a large park, and a low-rise area.

Production profiles have no serial log and no renderer timing, so these images
show appearance, smoothness and stability. To measure stages, add the same
`-DMAP_VISUAL_DETAIL` value to a local copy of the board's
`*_MAPIO_DIAGNOSTICS` profile and to its Classic counterpart.

The comparison profiles are for testing only. CI does not build them, and
release workflows do not select them.

## What each level costs

Enhanced reads colors from tables that the compiler fills in. Per building it
adds one table lookup by height and depth, and per wall one integer comparison
in place of the screen-space one. It adds no pass, geometry, allocation or
per-pixel work.

Full adds real work, which has to be measured on the boards:

- a second pass over the streets for their outlines, with smooth edges;
- window marks on visible walls;
- a building coverage mask kept in PSRAM with the visible map, for the route;
- no hidden preparation of the map screen, because that would hold a second
  mask. Switching to the map can therefore show it later than Classic does.

Neither level changes the building quotas, the point and pixel limits, the
extrusion threshold, the map format or the camera.

## Behavior to know

- Fog applies to buildings and trees, which already have one depth each. Areas,
  streets, water and the route stay clear at every distance. A flat map has no
  fog.
- Light comes from the west-northwest of the map. A wall keeps its shade while
  the map turns, for either ring winding and inside courtyards.
- A color that the palette does not know, for example from another map build,
  is drawn as stored.
- Rail lines are black in the map pack and so invisible on Classic. Enhanced
  and Full show them.
- Label density 3 is only a default in Full. A choice made in the app wins.

## Code and tests

- `esp32/lib/renderer_tuning/map_visual_style.hpp`: the choice and its features.
- `esp32/lib/maps/src/mapVisualPalette.hpp`: both palettes, tones and fog.
- `esp32/lib/maps/src/mapBuildingRenderer.hpp`: `wallSurfaceForMapEdge`.
- `esp32/tools/tests/test_map_visual_style.cpp`: compiled once per style.
- `esp32/tools/tests/test_map_building_renderer.cpp`: shading while turning.
- `esp32/tools/tests/test_firmware_profile_config.py`: the comparison profiles
  add only the style flags, and no other profile carries them.
