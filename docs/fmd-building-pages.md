# FMD1 building pages

A 4,096 m map block holds at most 12,288 buildings and 131,072 building points
in its FMB building section ([FMB v4](fmb-v4.md#type-4-buildings)), and the
whole block at most 2 MiB. Dense detached housing can exceed that, as in
Havana, where one block has 16,919 buildings. Raising the per-block limits only
moves the failure to a denser city. It also grows the memory the renderer must
hold for one block.

Building pages remove the per-block ceiling instead. A crowded block's
buildings move into a sidecar, `<x>_<y>.fmd`, next to `<x>_<y>.fmb`. The
sidecar splits them into spatial pages. Each page is an ordinary FMB v4
building section within the standard limits. The renderer keeps only the pages
near the view in memory. Its memory and per-frame work stay bounded however
many buildings the block holds, and every building is kept.

## When the producer uses pages

`fit_block_building_records` (`tools/OSM_Extract/scripts/building_pipeline.py`)
tries each step in order and stops at the first that fits:

1. The original records, when they fit the standard limits.
2. Touching footprints merged (adaptive coalescing), when that result fits the
   standard limits. Only buildings with identical height, base, type and
   provenance merge, and walls keep their flags, so the block draws the same
   apart from interior party walls and stays readable by every bike.
3. **Building pages** of the original records, when the job allows pages.
4. The legacy dense FMB v4 limits (20,480 records), when the job allows dense
   blocks and pages are not allowed.
5. A typed limit error (`building_records`, `building_points`, `block_bytes`
   or `building_pages`).

Pages also apply when the whole block would exceed 2 MiB (`block_bytes`). The
paged block keeps an empty building section, with 0 records, and all of its
buildings live only in the pages.

The decision depends only on measured counts and bytes against these limits.
Nothing in it is specific to a place, a coordinate or a job.

## Splitting into pages

`page_building_records` assigns each building to a quadtree cell by the centre
of its bounding box. A cell is split into quadrants (SW, SE, NW, NE) while it
holds more than 1,024 buildings, 16,384 points or 64 KiB, down to a smallest
cell of 64 m. Buildings keep their original order within a page. The result is
deterministic, so a cache hit reassembles identical bytes.

A smallest cell that still exceeds the standard limits fails with
`building_records` or `building_points`. A block that would need more than
1,024 pages fails with `building_pages`. Both limits are far beyond any
observed density. At 64 m a cell would need 12,289 separate buildings in
4,096 m².

## File layout

All integers are little-endian.

```text
magic                 4 bytes "FMD1"
version               u8 = 1
reserved              u8 = 0
pageCount             u16, 1...1024
recordCount           u32, the sum of every page's records
pointCount            u32, the sum of every page's declared points

pageCount directory entries, 24 bytes each:
  offset              u32, the first is 16 + 24 * pageCount
  length              u32, 8...2 MiB
  crc32               u32, CRC-32 (IEEE) of the page bytes
  records             u16, 1...12,288
  reserved            u16 = 0
  minX, minY          2 * i16, block-local
  maxX, maxY          2 * i16

pages                 back to back in directory order, with no gaps or trailing bytes
```

Each page is an FMB v4 building section (`<HHI>` header, then records) within
the standard record and point limits. The directory bounds are exactly the
union of the page's record bounds. The whole file is at most 16 MiB. A paged
`.fmb` must have 0 inline building records.

## Readers

| Reader | Behaviour |
| --- | --- |
| Producer cache (`building_block_cache.py`) | Stores the encoded pages; validates framing, CRC-32 and totals on write and on load. Cache identity algorithm version 6 keeps paged entries apart from standard, coalesced and dense entries. |
| Backend (`map_artifact_validation.validate_fmd1`) | Full validation of every page and record. Requires the sibling `.fmb` with 0 inline buildings. Counts page records into the signed `buildings` summary and the topography receipt. |
| Firmware install (`map_building_pages::StreamValidator`) | Validates every page completely while it streams past, without holding one. Accepts `.fmd` only directly after its `.fmb` and only when `MAP_BUILDING_PAGES_RUNTIME_ENABLED`. |
| Firmware activation (`map_transfer.cpp`) | Runs the same streamed validation again and adds page records and provenance to the totals checked against the signed manifest. |
| Firmware renderer (`Maps::refreshBuildingPages`) | Reads the directory with the block, then keeps the pages that reach the view (plus a quarter-view margin), nearest first, within 1 MiB and the free memory. Each page is CRC-checked and fully validated before indexing. A page that fails is skipped and logged. |
| iOS (`BikeMapStreamFormat`) | Admits `.fmd` up to 16 MiB beside its `.fmb`, checks the `FMD1` header, and derives the `building-pages` reader feature. |

Paged and inline buildings share the same [per-frame limits](renderer-benchmark.md#profiles-under-test).
The renderer retains up to 480 nearest candidates and admits up to 384 records. If the
pages that reach a view ever exceed the 1 MiB residency budget or the free
memory, the nearest pages are drawn and the farthest wait until the view moves closer; the map
never fails to draw. In the Havana regression the largest view needs 632 KB.
Buildings of an unpaged block keep their record number as key, whichever band
holds them, so their draw order and pixels are unchanged. Paged records use the key `(page + 1) << 15 | record`.

## How the renderer holds buildings

A view can touch four blocks at once, and an ordinary dense city block is about
1 MB. Holding whole files took up to 4.6 MB at a block corner in Central
London, more than a 1.75-inch board has left, so the map showed "Map memory
low" there. The renderer therefore never keeps a block file
(`mapBlockStream.hpp`). It reads each `.fmb` once from front to back, validates
every byte, and keeps:

- streets and areas, in segments of at most 32 KiB (or one larger record);
- the decoded labels, contours and POIs, whose file bytes are dropped after
  decoding;
- for the buildings only a directory of where they are.

This needs no change to maps: it applies to every installed `.fmb`, on every
firmware profile. Producers write building records in west-to-east order, so
the reader cuts the section into runs of about 24 KiB, each a narrow
north-south strip, and each run into four bands of 1,024 m. A band is loaded
and dropped like an FMD1 page, by the same code and under the same budget. Its
run is read again from the `.fmb` and must match the CRC-32 taken when the
block was validated. Another record order would only make the bands wider.

Pages and bands are detail the view can do without for a moment, so they give
way to everything else:

- 512 KiB of external memory stays free for drawing;
- cached blocks outside the view are dropped to make room for them;
- after that the farthest pages wait;
- when a visible block itself cannot be allocated, all of them are released
  first.

Moving within blocks that are already loaded refreshes them as well.

## Compatibility

- A paged map requires the reader feature `building-pages` and carries a signed
  minimum firmware of 0.3.8. The backend derives the feature from the presence
  of `.fmd` files; it is never declared by the request.
- Paged maps sit outside the [durable compatibility contract](map-compatibility-contract.md).
  They carry no compatibility marker, so existing firmware, the frozen corpus
  and every contract profile are untouched.
- The app sends a paged map only to a bike whose own authenticated
  `mapReader` report lists `building-pages`. Production firmware and firmware
  that predates the report refuse it with "This Bicino's firmware can't read
  this map's features" before any payload is sent. Firmware that is not
  enabled for pages also rejects `.fmd` paths in the manifest itself.
- Maps that fit the standard limits never get pages and stay byte-identical.

## Rollout gates

Pages are generated only on the development map channel
(`MapBuildPipeline._building_pages_enabled`). Catalog promotion never passes
`allow_building_pages`, so it refuses any paged artifact. Firmware advertises
and admits pages only under `MAP_BUILDING_PAGES_RUNTIME_ENABLED`, which
defaults to on with development map trust and off in production profiles.

Before production firmware enables the feature or production maps produce
pages, every item below must pass on **each** board (1.75-inch and 2.06-inch)
as a separate qualification target:

1. Install a development-signed paged map (for example, Havana) over the
   device Wi-Fi and BLE transfer paths. Confirm activation succeeds and the
   counted building records match the manifest.
2. Ride and pan across page boundaries and the block edge at every zoom, in
   north-up and course-up and with Birds-eye on. Confirm no buildings are
   missing or doubled at page seams.
3. Using the `MAPIO` diagnostics profile, record `building-pages` load,
   release and reject counts, render latency, and PSRAM free and largest-block
   values. Compare them with an unpaged dense city.
4. Remove power during installation and during page reads. Confirm recovery
   and that a corrupt page is skipped, not drawn.
5. Run the existing [renderer benchmark and physical acceptance
   matrix](renderer-benchmark.md#final-physical-matrix) with a paged map.

Then turn on `MAP_BUILDING_PAGES_RUNTIME_ENABLED` for the production profiles,
release that firmware, and only after release enable pages on the production
map channel and in catalog promotion. Recovery is a backend change: turning
production pages off again makes new crowded blocks fail with a typed error,
as they do today. Installed paged maps keep working on firmware that reads
them.
