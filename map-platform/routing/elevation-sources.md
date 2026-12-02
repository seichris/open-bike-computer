# Regional terrain models for routing elevation

[elevation-sources.json](elevation-sources.json) lists the terrain sources
the build reads. This file is the survey of candidates behind it, and the
record of the four regional sources approved on 2026-11-27 and how far each
has got into the build.

The planet bicycle graph was ungraded until 2026-11-28 because every
worldwide elevation source tried until then reads buildings as hills
([refresh history](refresh-history.md#elevation-sources-on-city-samples)).
It is now graded with a hybrid: a bare-earth terrain model where an approved
one exists and Copernicus GLO-30 opened at 400 m elsewhere. USGS 3DEP for the
United States and MRDEM-30 for Canada were the first two in
`elevation-sources.json` (pull request 924). The runbook's
[current state](refresh-runbook.md#current-state) names the sources of the
graph that serves now and of the next build.

On 2026-11-27 the terrain models of other regions were surveyed from their
publishers' pages, and five of them were tried on city samples against
Copernicus opened at 400 m. The same day Chris approved the four sources
below for routing. Nothing in a build or in production changed.

## Approved

Chris approved these four for routing on 2026-11-27, after reading the
recommendation below with its caveats. A source joins
`elevation-sources.json` with its reader in `build_elevation.py`, its
catalog, its area and the approval fields, as 3DEP and MRDEM-30 did, and
passes city samples through that reader before a planet is built with it.
All four are in the list (see [Sonny's tiles](#sonnys-tiles-in-the-build),
[LINZ's lidar](#linzs-lidar-in-the-build),
[CEDD's lidar](#cedds-lidar-in-the-build) and
[GSI's tiles](#gsis-tiles-in-the-build)); builds held GSI's back from
2026-11-29 to 2026-12-01.

| Source | Approved area | Licence and credit | State |
|---|---|---|---|
| Sonny's LiDAR Digital Terrain Models of Europe, 1 arc-second, version 25 | The countries it builds wholly from national lidar or photogrammetry, each cut to its boundary: Austria, Belgium, Czechia, Denmark, Estonia, Finland, France, Germany, Latvia, Lithuania, Luxembourg, the Netherlands, Norway, Poland, Slovakia, Slovenia, Spain, Sweden, Switzerland, the United Kingdom; and mainland Portugal outside the SRTM patch around Porto | CC BY 4.0; credit Sonny with a link to sonny.4lima.de, and the national sources its `_Datasources.txt` names | Read by the build, from a copy in the elevation bucket |
| LINZ New Zealand LiDAR 1 m DEM | LINZ's capture area of the national mosaic | CC BY 4.0; "Sourced from LINZ. CC BY 4.0" | Read by the build |
| GSI elevation tiles of Japan | Japan: DEM5A where it has data, DEM10B elsewhere | Public Data License 1.0; credit the GSI tiles as processed | Read by the build, from tiles kept in the elevation bucket. GSI offers no bulk file without an account, so on 2026-11-27 Chris chose one slow crawl of its PNG tiles into HGT cells kept in the bucket, which builds read instead of GSI's server |
| CEDD LiDAR DTM 2020 of Hong Kong | The survey's coverage of Hong Kong | Government terms: reproduction and distribution, commercial use included, with the source named | Read by the build, from tiles kept in the elevation bucket. The terms list copying and distribution, not adaptation; Chris decided on 2026-11-27 to use it, on the reading that the build's processing is covered |

The [pits at shorelines](refresh-history.md#pits-at-shorelines) found in
MRDEM-30 apply to these too: a lidar model can hold slots a few pixels wide
on water that lower a road beside them. A reader needs a rule for them per
source before the source grades a planet.

## Sonny's tiles in the build

`build_elevation.py --terrain-sources` reads Sonny's tiles since 2026-11-27,
as the third source of the list after 3DEP and MRDEM-30.

- **Catalog.** [The catalog](sonny-dtm-europe-1s-v25-tiles-20261127.txt)
  names the 848 tiles of Sonny's Europe folder whose cells touch the area,
  4.11 GB of zips. Each was downloaded once to pin its size and SHA-256 and
  to check that it holds the cell's HGT file and nothing else. Drive gives
  no ETag, so a build compares every download's SHA-256 with the catalog.
  29 of the files were made before 2021 and are fetched with the resource
  key Drive gives them.
- **Area.** [The area](sonny-europe-osm-20261127.geojson.gz) is the union of
  the 21 countries' OpenStreetMap relations as of 2026-11-27, cut to 32° W
  to 45° E and 27° N to 82° N, which leaves out the overseas parts of
  France, the Netherlands and Norway, and Portugal cut to its mainland.
  Slovakia's relation could not be made into a polygon that day: an edit of
  its border with Hungary had split five ways without adding them to it.
  The area adds those five ways, which the file names.
- **Portugal's patch of SRTM.** Sonny's readme says version 25 brought
  lidar "for most of the country's area". Compared post by post with SRTM
  (Tilezen's copy on AWS), the rest shows plainly: in cell N41W009 92% of
  the land posts are exactly SRTM's, where elsewhere in Portugal 13 to 26%
  match by chance. The patch is 112,812 blocks of 10 by 10 posts, about
  8,000 km², from 40.86° to 42.08° N and 8.88° to 7.95° W, with Porto and
  Braga. The area leaves it out, widened by one block;
  `terrain_catalog.py srtm-fill` finds it again from the tiles.
- **Other countries.** The same comparison on 19 tiles in France, the
  United Kingdom, Austria, Poland, Lithuania, Estonia, Finland and
  Slovenia found no patch of SRTM inside the area. The widest stretch where
  Sonny and SRTM agree is the surface of Lake Annecy, 275 blocks. The
  Northern Ireland tile matches SRTM over 12,516 blocks, all of them in the
  Republic of Ireland, outside the area.
- **Borders.** Sonny keeps each country's height datum. Across 25 borders
  between approved countries, posts three apart on either side differ by a
  median of 0 m. Four differ by 1 to 3 m (France and Germany in cell
  N49E006, Czechia and Slovakia, Austria and Slovenia, France and Spain in
  N42E002), all in hilly cells where the spread is tens of metres. The flat
  borders show no step, Belgium and the Netherlands included.
- **Not ground.** 102 of the 848 tiles hold posts below −10 m, 183,446 posts
  with their margins: open-pit mines (Hambach at −299 m), quarries, and the
  harbour basins and fairways that the Belgian and Dutch models include
  (the Scheldt at Antwerp down to −24 m, the IJ at Amsterdam to −13 m).
  They are dropped and filled from opened Copernicus, as MRDEM-30's are. No
  post is above 7,000 m.
- **Holes.** The first planet build with Sonny's tiles, x6 of 2026-11-28,
  found holes inside those heights, left where a national model had no
  data: posts at 0 m, alone or in small patches, in ground 20 to 580 m
  high (a row across Limousin at 46.307° N, Auvergne, Brittany, Normandy,
  Porto, Ireland, Poland, the Baltic states), and posts hundreds
  of metres under flat ground within a post or two, the remains of a blend
  over no data (La Mancha, Valencia, Galicia). They stored 76% walls on D 44
  near Bellac, three more roads in Limousin and AB-5003 near Albacete.
  Since 2026-11-29 the reader drops a post as a hole when every post of a
  square ring around it, at most 8 posts out, stands 100 m higher, or 20 m
  higher where the post is 0 m, with the posts within two of it, and fills
  the dropped posts from the tile's posts around them: each takes the mean
  of the posts beside it, a thousand times over, so a hole takes the smooth
  surface its rim spans. A valley drains through its rings and is never
  closed in. Over the 848 tiles the rule finds 555 posts in 51 tiles, 337 of
  them at 0 m in 22 tiles, and fills 4,375 posts with their margins. It
  also fills a few real hollows that deep and that narrow, all off roads:
  the Albersweiler quarry in the Palatinate, the marble quarries of
  Estremoz, a high basin in the Écrins and a glacial trough in Jotunheimen.
  - The fill comes from Sonny's posts, not from opened Copernicus. The
    hybrid's blend carries the difference between the two surfaces in from
    each edge, and across a hole a few posts wide the differences from
    opposite edges meet in a step: 3 m over 30 m on D 44 in a first
    Limousin rehearsal, where the fill from Sonny's posts reads 3.4% at
    most.
  - Of the 98 public-road ways the x6 terrain scan found with a false step
    on Sonny's tiles, the rule fixes 9, the 8 over holes at 0 m and
    AB-5003, and 7 of the 16 that stored 40% or more. The rest are real
    landforms, as in North America (see the
    [hybrid planet gate](refresh-history.md#planet-gate-for-the-hybrid-of-2026-11-27)):
    barrancos on Tenerife, the Galamus gorge, river valleys in Catalonia
    and Ticino. One partly blended pit beside the road to Ciudad Real is
    99 m deep, just under the rule, and stays.
  - Two samples, marked report only, put legs along the roads that stored
    walls: `Limousin` (D 44 and three roads over the row at 46.307° N) and
    `Albacete hills` (AB-5003 both ways). Both ran through the build chain
    with the five built sources on 2026-11-29. The terrain scan found no
    public road with a false step in either cell, where x6 found five;
    every leg kept its ungraded route. D 44 has no 60 m section at 6% or
    more; AB-5003's steepest 60 m reads 8.1%, against 7.4% on opened
    Copernicus alone and 567% on the tile as Sonny made it.
- **Known defects.** Some defects look like real landforms. The worst false
  step on Sonny's tiles that x7 of 2026-11-30 left, 68% stored on the TF-28
  at Valle San Lorenzo, Tenerife, is one. Tile N28W017 holds a slot 40 to
  60 m deep and one to three posts wide under the road for 800 m, from
  28.0939° to 28.0869° N near 16.650° W. Copernicus and SRTM read the ground
  there within 10 m of the posts around it, and aerial imagery shows houses,
  a swimming pool, gardens and greenhouses where the slot's floor would be.
  Nor is it the barranco OpenStreetMap maps there: Barranco Oscuro passes
  under the road's junction in a culvert and runs off to the south-west,
  where the tile reads level ground. Since 2026-12-01 the reader's
  `SONNY_DEFECTS` names the slot's posts, with a post on each side for the
  walls it partly lowered, and fills them from the tile's posts around, as
  it fills holes. Only that cell's receipt pins them.
  - On the tile as filled, the TF-28 reads 15% at most over 30 m, against
    124% before and 14.5% on Copernicus, and Camino la Fuente 3% (123%). In
    the cell, the terrain scan's two hollows at the slot are gone and its
    other 528 steep hollows are unchanged. Calle Chindia still reads 27% over
    30 m where it crosses Barranco Oscuro's culvert, a dip of 6 to 10 m
    beside the slot, and the graph stores 16% there.
  - No rule was found. In the same cell, 231 groups of five or more of
    Sonny's posts lie 20 m or more under both Copernicus and SRTM; the three
    checked against imagery in smooth ground are real barrancos a few posts
    wide, which both 30 m surface models read too shallow. How far under
    Copernicus a hollow lies, how rough the ground around it is and how much
    of its depth Copernicus shows put the slot among them.
  - The sample `Valle San Lorenzo` (report only) routes the TF-28 both ways
    over the slot. Its rehearsal through the build chain with the five built
    sources on 2026-12-01 met the gate, both legs on their ungraded routes;
    the terrain scan found no public road with a false step in the sample. The
    graded sample stores 2 to 5% on the TF-28 over the slot (x7: 68%), 12%
    at most on its real climb south of it, 2% on Camino la Fuente (60%) and
    16% on Calle Chindia (60%).
  - The planet build of 2026-12-01 serves the fix: its graph stores 12% at
    most on the TF-28 and 10% on Calle Chindia, and its terrain scan lists
    no false step at the slot (see the
    [refresh history](refresh-history.md#planet-build-of-2026-12-01)).
  - A second defect is in the list since 2026-12-02: two posts of tile
    N38W001 in the middle of Xaló (Jalón), Alicante, at 38.7414° N
    0.0106° W and 38.7408° N 0.0097° W. They stand at 104 m and 137 m in
    ground at 184 to 187 m, and three posts beside the first are 4 to 7 m
    low. Aerial imagery shows terraced houses and streets on all five.
    Copernicus reads 189 to 191 m there, SRTM 189 to 194 m and the Spanish
    IGN's 5 m terrain model 184 to 186 m; at the other posts around, that
    model and the tile agree within 3 m. The planet build of 2026-12-01
    stores 28% up and 32% down on Carrer Sant Joaquim, 28% on Carrer Nou
    and 36% on Carrer del Canonge Pere Mauri. On the tile as filled the
    five posts read 184 to 186 m, and the three streets 2% at most over
    30 m, against 193%, 58% and 64%. No sample routes over them and no
    build has read the boxes yet.
  - Five more ways that build stores at 40% or more were checked the same
    way on 2026-12-02. None is a defect of the tiles, and no box was added:
    - Route de Galamus (D 7, 56%) is a ledge in the wall of the Agly's
      gorge. IGN's RGE ALTI reads the road at 374 to 390 m and the river
      at 318 m, 20 m west of it; the posts beside the road lie in the
      gorge.
    - Via Re (SS337, 56%) lies in Italy, outside the area, about 100 m
      from the Swiss border, which follows the Melezzo's gorge there.
      Sonny's own tile reads the road at 575 to 581 m and Copernicus at 579
      to 584 m. The hybrid reads 519 to 536 m: opened Copernicus with the
      blend from the area's edge in the gorge.
    - The C-13 (48%) crosses the Camarasa dam and enters a tunnel in the
      cliff at its end. Sonny, Copernicus and SRTM read the same step
      there: 67%, 65% and 76% over 30 m.
    - Carretera a Ciudad Real (44%) runs on a causeway between two flooded
      quarry pits at Urda, which OpenStreetMap maps with their cliffs. The
      Spanish IGN's 5 m model has both, within 6 m of the tile at every pit
      post: a level surface at 730 m in one, 45 m under the road, and one
      at 677 m in the other. It is a quarry, not the partly blended pit the
      holes above took it for.
    - Giebelstraße (40%) follows the rim of the Eisenbreche, the Ostrach's
      gorge above Hinterstein, one or two posts wide and 44 to 68 m under
      Copernicus in the tile. The Bavarian survey's relief of its own
      terrain model shows the gorge and the road on its rim.
- **A copy in the elevation bucket.** Drive is Sonny's only host, and the
  files can be replaced or withdrawn at any time. Drive also answers a file
  that has had too many downloads in a day with a page of its own, so a
  planet build's 848 downloads could fail cells until Drive served them
  again. On 2026-11-27 Chris chose to keep a copy: the 848 zips, 4.11 GB,
  each checked against the catalog, are in
  `gs://bicino-routing-elevation/terrain-sources/sonny-dtm-europe-1s-v25/`,
  which the source list names as the source's `mirror`. Before a hybrid
  build the elevation stage fetches them with the builder's read-only
  account (`builder/elevation_cache.py fetch-terrain`), and the reader takes
  that copy before Drive. A file the bucket does not hold as pinned is read
  from Drive, as is every file when the bucket cannot be read; either way
  the zip must have the catalog's SHA-256. Where a tile came from is in its
  receipt (`via`) and is not part of what it pins, so a tile read from Drive
  is not built again. `terrain_catalog.py mirror` fills the copy for a new
  catalog.
- **Rehearsals.** Five cities ran through the build chain on a laptop
  (`builder/rehearse.sh --radius 400 --terrain
  usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25`), each with Sonny's
  tiles under the city and around it:

  | City | Terrain tiles | Routes | Longest | 6%+ on direct routes | `use_hills` changed | Gate |
  |---|---|---|---|---|---|---|
  | Lisbon | 5 | 8 | +40.8% | 46% | 4 of 4 | met |
  | Zurich | 9 | 8 | +17.5% | 12% | 2 of 4 | met |
  | Stuttgart | 9 | 2 | 0.0% | 28% | 1 of 1 | missed: the hill-avoiding route reads 6 points more 6%+ |
  | Amsterdam | 7 | 10 | 0.0% | 0% | – | met, run by hand |
  | Berlin | 9 | 8 | 0.0% | 0% | – | met |

  The flat cities keep every route, with nothing read at 6%+ but 0.8% of
  the route through the Amsterdamse Bos. Lisbon's longest is the Everyday
  route from Baixa to Estrela, 2.49 km on the ungraded graph and 3.51 km
  graded, round a hill that the direct route climbs at 6%+ for 42% of its
  length. Stuttgart's one hilly leg misses the same target with opened
  Copernicus alone, by 15 points rather than 6: every way from the
  Hauptbahnhof up to Degerloch climbs about 250 m. Amsterdam's sample fails
  its smoke probe from Sloterdijk to the Amstel on both graphs, ungraded
  too, so the chain stops before the gate there; serving the two graphs
  and running `compare_elevation.py` by hand gave the row above. The
  planet ends that leg with a 135 m push too, which the route service
  refuses, and the leg ends on the Julianaplein cycleway since 2026-12-02
  (see
  [Every gate city as a sample](refresh-history.md#every-gate-city-as-a-sample)).
  Stuttgart's elevation stage took 180 s with the terrain and 80 s without.

## LINZ's lidar in the build

`build_elevation.py --terrain-sources` reads LINZ's New Zealand LiDAR 1m
DEM since 2026-11-27, as the fourth source of the list.

- **Catalog.** [The catalog](linz-nz-lidar-1m-dem-sheets-20261127.txt)
  names the 424 sheets of the national mosaic (377 GB at 1 m), each by
  the version the bucket held on 2026-11-27, its size and its ETag. It
  also lists, for each of the 60 cells that touch the capture area, the
  sheets under it: 14 for Wellington's cell. The bucket keeps every
  version, so a pinned version can be read even after LINZ replaces the
  sheet; Wellington's BQ31 has four versions since 2024.
- **Reading.** A cell reads its sheets' third overview, 8 m pixels, in
  HTTP ranges, after checking each version's size and ETag. The pixels go
  into one mosaic on NZTM2000, so that pixels that are not ground are
  dropped with their margin across a sheet's edge, and the posts are
  resampled from it onto NZGD2000. Wellington's cell read 605 MB of pixels
  in 87 s on a laptop and peaked at 2.2 GB of memory, more than a 3DEP
  worker.
- **Area.** [The area](linz-nz-lidar-capture-area-20260917.geojson.gz) is
  the capture area LINZ publishes with the mosaic: where it has lidar,
  about 90% of the mainland. The Chatham Islands are outside it.
- **Not ground.** Pixels below −10 m or above 4,000 m, Aoraki being
  3,724 m, are dropped with the pixels within 15 of them, 120 m as for
  MRDEM-30.
- **Rehearsal.** Wellington ran through the build chain with all four
  sources (`builder/rehearse.sh --radius 400 --terrain
  usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem`).
  Eight terrain tiles read 4.8 GB of pixels from LINZ's sheets, and the
  elevation stage took 251 s. The gate was met: 8 routes, 40% of the direct
  routes read 6%+ at the median, and `use_hills` changes 3 of 4 legs. The
  longest change is the Everyday route from the railway station to
  Hataitai, 4.64 km on the ungraded graph and 6.57 km graded: it leaves
  Mount Victoria for the shared path through the tunnel, as in the samples.

## CEDD's lidar in the build

`build_elevation.py --terrain-sources` reads CEDD's LiDAR DTM 2020 of Hong
Kong since 2026-11-27, as the fifth source of the list. Its terms let
anyone copy, distribute and reproduce the data, commercially too, with the
source named; they do not list adaptation. Chris decided the same day to
use it, on the reading that turning the heights into routing elevation
inside the build is covered.

- **Kept tiles.** CEDD publishes the model as 3,253 zips of one 0.5 m
  GeoTIFF each, 14.1 GB, which no build should download.
  `terrain_catalog.py cedd-cells` made Hong Kong's two cells from them once,
  in 49 minutes on a laptop: each zip averaged to 5 m, the 5 m pixels laid
  into one mosaic on HK1980 Grid, and the posts resampled from it onto the
  cells and cut to the area. The tiles, 1.8 MB, are kept in
  `gs://bicino-routing-elevation/terrain-sources/cedd-hk-lidar-dtm-2020/`,
  which the source list names as the source's `mirror`, and a build reads
  them from there alone (`elevation_cache.py fetch-terrain`). A tile that
  was not fetched stops its cell.
- **Catalog.** [The catalog](cedd-hk-lidar-dtm-2020-tiles-20261127.txt)
  pins each tile's size and SHA-256 and the SHA-256 of the provenance file
  beside it in the bucket, which names every zip the cell was made from
  with its size and SHA-256: 728 for N22E113 and 2,705 for N22E114.
- **The zips.** Every zip holds one GeoTIFF on HK1980 Grid with 0.5 m
  pixels. The ones checked mark pixels without data with −9,999, and
  14NE15A with 0; the maker refuses a file that marks none. 14NE15A also
  places its corner a fraction of a micrometre off the grid, which the
  maker takes as on it.
- **Area.** [The area](hong-kong-osm-r913110-v225.geojson.gz) is Hong
  Kong's OpenStreetMap relation 913110 as of 2026-11-27. The lidar has no
  data over water, so its coverage inside the area is Hong Kong's land;
  269 posts on the Shenzhen side of the border were cut.
- **Heights.** They stay in metres above Hong Kong Principal Datum, as
  Sonny's tiles keep each country's datum, and the blend takes up the step
  to Copernicus over its 16 posts. The kept tiles read Tai Mo Shan at
  955 m (957 m), Victoria Peak at 546 m (552 m) and Queen's Road Central at
  5 m.
- **Not ground.** Pixels below −10 m or above 1,000 m are dropped with the
  5 m pixels within 24 of them, 120 m as for MRDEM-30, when the tiles are
  made: 27,562 pixels, those from −30.6 to −10.0 m and the pixels around
  them. None is above 1,000 m.
- **Rehearsal.** Hong Kong ran through the build chain with all five
  sources (`builder/rehearse.sh --radius 400 --terrain
  usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020`),
  with the kept tiles fetched first with an operator's token. The
  elevation stage took 145 s and read the two kept tiles. Hong Kong is a
  report-only city, and the gate was met: 4 routes, none longer graded,
  none of the direct routes reads 6%+ (the survey's tram-corridor sample
  read up to 10% on opened Copernicus), and `use_hills` changes neither of
  the 2 hilly legs.

## GSI's tiles in the build

`build_elevation.py --terrain-sources` reads GSI's elevation tiles of Japan
since 2026-11-28, as the sixth source of the list: DEM5A, from airborne lidar,
where it has data, and DEM10B, from 1:25,000 contours, elsewhere, as Chris
approved. DEM5B and DEM5C, from photogrammetry, are not read.

- **Held back from 2026-11-29 to 2026-12-01.** The first planet build with
  GSI's tiles, x6 (graph `89dc6968…`), gave 352 public-road ways in Japan a
  false step: the fine ground beside a road in a narrow valley lies tens of
  metres under the road, and the bilinear lookup pulls the road down into
  it. These are real valleys, not faults in the data, and no rule that drops
  posts tells them from the ground they stand in. The source was therefore
  left out of the x7 and x8 builds with `heldBack`, and Japan was graded
  from opened Copernicus alone.
- **Back in the list since 2026-12-01.** The terrain scan counts false steps
  only where a terrain source lies under opened Copernicus, so the 352 were
  never compared with what Japan is graded with instead. On four mountain
  boxes, graded both ways, opened Copernicus alone stores a 60 m section of
  30% or more on 234, 900, 1,597 and 540 public paved roads, GSI on 31,
  326, 428 and 201 (see
  [GSI against opened Copernicus alone](refresh-history.md#gsi-against-opened-copernicus-alone)).
  GSI is the better of the two and not clean: the scan will again report
  some 350 false-step roads in Japan, and that is no regression. No planet
  has been built with it since x6: the graph of 2026-12-01 was built
  without it, and it takes effect with the next refresh.

- **Kept tiles.** GSI publishes the heights as a pyramid of PNG tiles
  (`cyberjapandata.gsi.go.jp/xyz/dem5a_png` and `dem_png`); a bulk file
  needs an account. On 2026-11-27 Chris chose one slow crawl into tiles
  kept in the elevation bucket over a crawl in every build.
  `terrain_catalog.py gsi-cells` made Japan's cells on 2026-11-27 from
  204,248 PNG tiles at zoom 14, about 8 m a pixel (107,367 of DEM10B and
  96,881 of DEM5A), asking GSI's server for at most 12 tiles a second, in
  9 hours on a laptop. Retries came on top of that crawl's 12; since PR
  944 a retry waits its turn too, a 429 holds every worker, and a receipt
  records the area and rules its cell was made with, so that a resumed run
  stops at a cell made otherwise. DEM10B is asked first: where it has no
  tile, the sea, nothing more is asked. Of the 151 cells that touch the
  area, 122 hold land; the other 29 are sea and have no tile. A cell's
  tiles go into one Web Mercator mosaic, and the posts are resampled from it
  and cut to the area. The tiles are kept in
  `gs://bicino-routing-elevation/terrain-sources/gsi-japan-dem5a-dem10b-20261127/`,
  and a build reads them from there alone.
- **Catalog.** [The catalog](gsi-japan-dem5a-dem10b-tiles-20261127.txt)
  pins each tile's size and SHA-256 and the SHA-256 of the provenance file
  beside it in the bucket, which names every PNG tile read with its layer
  and ETag: 213,429 lines, as a tile under the margin of two cells is read
  for both.
- **Area.** [The area](japan-osm-r382313-v408.geojson.gz) is Japan's
  OpenStreetMap relation 382313 as of 2026-11-27, with its territorial sea.
- **Heights.** GSI's tiles are on JGD2011, which differs from WGS 84 by
  less than a metre, in metres above Japan's height datum. The kept tiles
  read Mount Fuji at 3,767 m (3,776 m), Mount Takao at 596 m (599 m), Atago
  Hill at 22 m (26 m) and Tokyo Station at 4 m.
- **Not ground.** Pixels below −10 m or above 4,000 m, Mount Fuji being
  3,776 m, are dropped with the pixels within 15 of them, about 120 m, when
  the tiles are made: 301,694 pixels in 32 cells, those from −134.1 m to
  −10.0 m and the pixels around them. None is above 4,000 m.
- **Rehearsal.** Tokyo ran through the build chain with all six sources
  (`builder/rehearse.sh --radius 400 --terrain
  usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127`)
  on the Kanto extract, with the kept tiles fetched first with an
  operator's token. The elevation stage took 89 s and read 8 kept tiles,
  69 MB, Tokyo's cell and the 7 around it. Tokyo is a flat city, and the
  gate was met: 2 routes, the longer 1.4% longer graded, as the survey's
  DEM5A sample read, and none of the direct routes reads 6%+. The terrain
  scan found no artifact candidate and no road with a false step.

## Recommendation

A terrain model pays in two kinds of place, and nowhere else in the samples:

- **Cities with hills narrower than about 800 m.** The 400 m opening cuts
  them down. Lisbon gets 67% more climb back on the same routes and
  `use_hills` then changes all four legs instead of two. Wellington gets 35%
  back, Tokyo's short slopes 86%.
- **Tower districts on flat ground.** Along Hong Kong's tram corridor the
  opened tiles read up to 10% of the direct route as 6% or steeper, and the
  lidar terrain model reads none. That is two legs; Tokyo's flat legs were
  already quiet on the opened tiles.

It does not pay where the slopes are broad. Zurich's climb is the same on
swissALTI3D as on the opened tiles (822 m against 847 m) and Stuttgart's is
10% higher.

Sources put to Chris for approval, in this order (all four approved on
2026-11-27, see above):

1. **Sonny's LiDAR Digital Terrain Models of Europe, 1 arc-second, version
   25**, for the countries it builds wholly from national lidar or
   photogrammetry, cut to each country's boundary. It is the only candidate
   that covers many countries in the tile format the build already writes,
   and it carries Portugal's 2024 lidar, which Portugal's own data centre
   serves only to registered accounts. Two things to accept with it: it is one
   person's compilation of about forty national sources, each with its own
   credit line, and it fills gaps with SRTM without a per-post mask.
2. **LINZ New Zealand LiDAR 1 m DEM** (CC BY 4.0), where it has data.
3. **GSI elevation tiles of Japan**: DEM5A where it has data and DEM10B
   elsewhere (Public Data License 1.0, credit only).
4. **CEDD LiDAR DTM 2020 of Hong Kong**, once someone has read its terms for
   derived products: they list copying and distribution, not adaptation.

Do not approve: the Lands Department's 5 m "DTM" of Hong Kong (it keeps
vegetation and elevated roads), São Paulo's lidar terrain model (share-alike),
ANADEM (buildings kept), MERIT (non-commercial or share-alike) or a licensed
worldwide terrain model (list prices put global land above a billion euros).

Worth a sample before anyone asks: Geoscience Australia's 5 m lidar DEM
(Melbourne, Sydney), INEGI's terrain models of Mexico (Mexico City,
Monterrey), Taiwan's 20 m DTM (Taipei) and Italy inside Sonny's tiles
(Naples). South Korea, Singapore, the Gulf states, China, India and most of
Latin America have no open terrain model that this survey found; they stay on
opened Copernicus.

## How a source was judged

`compare_elevation.py` reports four things that matter here:

- **6%+ on the direct route.** The share of the ungraded route's length on
  edges whose steepest 60 m section is 6% or more, read from the graded
  graph (`ungradedRouteGrades.share`). On flat ground it is phantom
  steepness. In a hilly city it is how much of the real slope the source
  still shows.
- **Climb on the direct routes.** Metres climbed along the ungraded routes,
  from each graph's tiles every 20 m, counting a rise once it reaches 3 m.
  The routes are the same for every source, so the figure compares heights
  and not routing. Road and Everyday routes are summed.
- **`use_hills` changes.** Hilly legs where the Everyday route differs
  between `use_hills` 0 and 1.
- **Longest length change.** What the gate's rule for
  [detours and swaps](refresh-history.md#detours-and-swaps-how-a-longer-flat-route-is-judged)
  starts from.

The first two lead. They compare heights along the same routes, where a
longer route is often a near-tie that flipped, as that section shows. Its
survey of 252 tower downtowns on the 400 m planet also says where the opened
tiles read steep. Computed here from the survey's report, 67 of the 252
centres average 5% or more on their direct routes, 51 of them on ground the
survey itself labels as having some relief. Of the 165 it labels flat, the
highest are Tseung Kwan O (24% of route length), Sha Tin (22%), Busan Centum
City (16%), New York Midtown (14%) and Naples Centro Direzionale (10%). The
first two were sampled here, and their steepness is mostly real (see below).

## Sample results

Each city was built three or more times from the same box: ungraded, graded
with Copernicus opened at 400 m, and graded with each candidate. Flat and
tower legs first, then hilly legs.

| City (legs) | Source | Longest length change | 6%+ on direct routes: median, most | Climb on direct routes | `use_hills` changed |
|---|---|---|---|---|---|
| Hong Kong, tram corridor (2) | opened 400 m | 0.0% | 6%, 10% | 38 m | 0 of 2 |
| | CEDD lidar 2020 | 0.0% | **0%, 0%** | 6 m | 0 of 2 |
| | Lands Dept 5 m | 0.0% | 6%, 7% | 76 m | 0 of 2 |
| Sha Tin (8) | opened 400 m | +0.1% | 27%, 42% | 1,224 m | – |
| | CEDD lidar 2020 | +0.1% | 33%, 49% | 1,380 m | – |
| Tseung Kwan O (8) | opened 400 m | 0.0% | 23%, 53% | 1,283 m | – |
| | CEDD lidar 2020 | +0.9% | 19%, 37% | 1,253 m | – |
| Tokyo, flat (4) | opened 400 m | +2.9% | 0%, 3% | 94 m | – |
| | GSI DEM5A | +1.4% | 0%, 2% | 99 m | – |
| | GSI DEM10B | +1.4% | 0%, 0% | 48 m | – |
| Lisbon (4) | opened 400 m | +23.1% | 20%, 23% | 546 m | 2 of 4 |
| | Sonny (DGT lidar) | +6.3% | 42%, 43% | **913 m** | **4 of 4** |
| Wellington (4) | opened 400 m | +21.6% | 20%, 37% | 910 m | 2 of 4 |
| | LINZ lidar 1 m | +41.5% | 39%, 41% | **1,228 m** | 3 of 4 |
| | LINZ contour 8 m | +18.9% | 35%, 41% | 1,215 m | 2 of 4 |
| Zurich (4) | opened 400 m | +18.0% | 14%, 46% | 847 m | 3 of 4 |
| | swissALTI3D 2 m | +29.1% | 13%, 51% | 822 m | 2 of 4 |
| | Sonny (swissALTI3D) | +16.9% | 14%, 54% | 855 m | 2 of 4 |
| Stuttgart (1) | opened 400 m | 0.0% | 25%, 28% | 480 m | 1 of 1 |
| | Sonny (LGL lidar) | 0.0% | 30%, 31% | 526 m | 1 of 1 |
| Tokyo, hills (4) | opened 400 m | +0.4% | 1%, 11% | 121 m | 1 of 4 |
| | GSI DEM5A | +0.4% | 8%, 16% | **225 m** | 0 of 4 |
| | GSI DEM10B | +0.1% | 8%, 16% | 140 m | 2 of 4 |
| Hong Kong, hills (4) | opened 400 m | +0.5% | 32%, 45% | 1,098 m | 1 of 4 |
| | CEDD lidar 2020 | 0.0% | 24%, 40% | 848 m | 1 of 4 |
| | Lands Dept 5 m | +17.7% | 27%, 47% | 1,034 m | 1 of 4 |

No route, grade lookup or height lookup failed, and every ungraded graph gave
the same route for both `use_hills` values.

- **Lisbon is the case for a terrain model.** Cais do Sodré to Graça climbs
  59 m on the opened tiles and 118 m on the lidar; the 200 m opening read
  99 m. Castelo goes from 58 to 126 m and Estrela from 71 to 112 m. With the
  real slopes in the graph `use_hills` changes every leg, and the Everyday
  detour from Baixa to Estrela shrinks from 23.1% to 3.2%. In the city's box
  the opened tile lies a median 4 m below the lidar posts and 25 m below at
  the fifth percentile.
- **Wellington gets Mount Victoria back.** The railway station to Hataitai
  runs over the hill by Majoribanks Street and Alexandra Road, not through
  the tunnel. Road climbs 87 m on the opened tiles and 186 m on the lidar.
  With the lidar in the graph Everyday leaves the hill for the Mount
  Victoria Tunnel shared path and Moxham Avenue, 6.57 km in place of 4.64 km
  (+41.5%). On the opened graph it still climbs over.
- **The contour model is close to the lidar here.** LINZ's 8 m model,
  interpolated from 20 m contours, gives the same total climb as the lidar
  (1,215 m against 1,228 m) but differs leg by leg: 226 m against 186 m on
  the Hataitai Road route. LINZ calls it unsuitable for terrain analysis.
- **Zurich and Stuttgart gain little.** Their slopes are wider than the
  ellipse. Sonny's Zurich tile and swissALTI3D resampled here agree within
  2 m on 90% of the box's posts (median 0, largest difference 22 m), so the
  compilation carries the national model.
- **Tokyo's flat legs were already quiet.** Tokyo Station to Toranomon is
  2.9% longer on the opened graph, as on the planet, and unchanged on both
  GSI models, which make Shibuya to Shinjuku 1.4% longer instead. The gain is
  on the short slopes: Shibuya to Roppongi climbs 19 m on the opened tiles
  and 47 m on DEM5A. `use_hills` changes few legs on any source, because
  20 to 30 m of relief leaves few ways round.
- **Hong Kong shows both effects.** On the flat corridor the lidar removes
  the phantom steepness and all but 6 m of the 38 m of climb. On the hill
  legs the opened tiles read 29% more climb than the lidar (Admiralty to
  Kennedy Road 220 m against 149 m): towers standing on a slope survive the
  opening. Wan Chai to Happy Valley reads 11% at 6%+ on the opened tiles and
  none on the lidar.
- **The Lands Department's 5 m model is not a terrain model.** Its
  description says it includes elevated roads and shows vegetation by its
  height. It reads 76 m of climb on the flat corridor and sends Causeway Bay
  to Tai Hang Road 17.7% further.
- **Sha Tin and Tseung Kwan O are not flat.** The 252-downtown survey labels
  both as flat ground, and the opened tiles read 27% and 23% of their direct routes
  as 6%+. The lidar reads 33% and 19%. The towns lie in valleys, and legs
  2.4 km long run 3 to 9 km over the hillsides. The lidar lowers single legs
  where towers stand (Tseung Kwan O west to north, from 53% to 37%), but
  most of the steepness is real. A centre's direct routes count as phantom
  steepness only once a terrain model, or the map, says the ground is flat.

### How the samples were built

- **Graphs.** `prepare_sample.py` cut each box from a Geofabrik extract, and
  `build_graph.py --sample --all-bridges` built every graph, the ungraded
  ones too, as a hybrid planet would be built. Stuttgart, Tokyo and Hong
  Kong had their country's relation merged in (Germany 51477, Japan 382313,
  China 270056); the other extracts hold their whole country.
- **Opened tiles.** `build_elevation.py --opening-radius 400`, the production
  code path with neighbour margins. Lisbon, Zurich, Wellington and Stuttgart
  reuse the tiles of the
  [opening-radius samples](refresh-history.md#opening-radius-on-city-samples).
- **Candidate tiles.** A scratch script warped each source onto the cell's
  one arc-second posts with GDAL's bilinear kernel, which widens with the
  ratio of the grids. The cell is the candidate inside the city's box and a
  margin and the opened tile beyond. LINZ's lidar, GSI's tiles and the CEDD
  tiles hold no data over water, so they were joined to the opened tile with
  `blend_fill` over 16 posts, the production function. A first run without
  the blend gave the same figures within 2%. Sonny's tiles, swissALTI3D and
  the Lands Department grid have a height at every post of the box and were
  cut at its edge. Every leg lies inside the box. Heights stayed in each
  source's own datum.
- **Sources as read.** LINZ's lidar sheet BQ31 was read at its 8 m overview.
  The CEDD tiles were averaged from 0.5 m to 5 m first. GSI's tiles are zoom
  15 for DEM5A (414 tiles; the DEM5B and DEM5C fallbacks added no pixel) and
  zoom 14 for DEM10B (120 tiles). swissALTI3D was the 2 m product, 325 squares of 2026.
  Sonny's tiles were used as they are.
- **Legs.** The gate's legs for Lisbon, Zurich, Wellington, Stuttgart and
  Hong Kong. Added for the samples only, and not part of the gate: three
  flat Tokyo legs of the
  [downtown survey](refresh-history.md#toronto-a-tower-downtown-the-hybrid-does-not-fix),
  four Tokyo hill legs (Shibuya to Roppongi, Iidabashi to Waseda, Meguro to
  Nakameguro, Akasaka-mitsuke to Azabu-juban), four Hong Kong hill legs
  (Sheung Wan to Mid-Levels, Wan Chai to Happy Valley, Admiralty to Kennedy
  Road, Causeway Bay to Tai Hang Road), and the 252-downtown survey's eight
  legs each for Sha Tin and Tseung Kwan O.
- **Limits.** One to eight legs a city, on a laptop under amd64 emulation.
  The phantom-steepness result rests on two flat legs and one hill leg in
  Hong Kong. No leg crosses a seam between a candidate and the opened tiles,
  a border between two terrain sources, or a bridge split in mid-span.

| City | Extract (SHA-256 prefix) | Candidate files |
|---|---|---|
| Lisbon | `europe/portugal` 261124 (`4911a6ce24c4`) | Sonny `N38W010.zip`, 1,914,899 bytes (`c30fd24b6ae4`) |
| Zurich | `europe/switzerland` 261124 (`6c9b5e4d8f28`) | Sonny `N47E008.zip`, 10,188,486 bytes (`c78ea246e416`); 325 swissALTI3D tiles, 368,032,713 bytes |
| Stuttgart | `europe/germany/baden-wuerttemberg` 261124 (`bfe0f0225dca`) | Sonny `N48E009.zip`, 8,007,607 bytes (`859e65815ea4`) |
| Wellington | `australia-oceania/new-zealand` 261124 (`ca1e09b6801d`) | `new-zealand/new-zealand/dem_1m/2193/BQ31.tiff`, 509,806,020 bytes; `new-zealand/new-zealand-contour/dem_8m/2193/BQ31.tiff`, 10,165,297 bytes |
| Tokyo | `asia/japan/kanto` 261125 (`6cfdcac18ebc`) | 414 `dem5a_png` tiles, 23,964,486 bytes; 120 `dem_png` tiles, 4,666,809 bytes |
| Hong Kong | `asia/china/hong-kong` of 2026-11-27 (`0fa7e9c37b4a`) | `Whole_HK_DTM_5m.zip`, 28,706,079 bytes (`785718f462ae`); 264 CEDD zips, 1,320,394,485 bytes |

## Survey

Read on 2026-11-27 from each publisher's pages and metadata. "Not confirmed"
means the publisher's page did not say. Every licence named below allows
commercial use, asks for credit and has no share-alike clause, unless the
row says otherwise.

### Products that cover many countries

| Source | What it is | Licence and credit | Grid, projection, heights | Download and size | State here |
|---|---|---|---|---|---|
| [Sonny's LiDAR DTMs of Europe](https://sonny.4lima.de), 1″, v25 of 2025-08-08 | One person's compilation of national lidar and photogrammetry terrain models. Whole from such sources: Austria, Belgium, Czechia, Denmark, Estonia, Finland, France, Germany, Latvia, Lithuania, Luxembourg, the Netherlands, Norway, Poland, Slovakia, Slovenia, Spain, Sweden, Switzerland, the United Kingdom. Partly: Portugal (SRTM around Porto), Ireland (mostly SRTM), Italy (TINITALY in the gaps), Romania, Cyprus, Iceland. Croatia and Hungary list no lidar source. Gaps are filled with SRTM, AW3D30 or Viewfinder Panoramas, shown only on a picture | CC BY 4.0, "for any purpose, even commercially"; "Please mention my name (Sonny) and put a link to my Website (sonny.4lima.de)". `_Datasources.txt` names the national sources, some with terms of their own | SRTM-style HGT, 3601 × 3601 int16, whole metres, EPSG:4326; each country's own height system, not harmonised | Google Drive only, 1,056 one-degree zips, 4.8 GB. Single files download without an account; the anonymous "download all" went in 2026 | Sampled: Lisbon, Zurich, Stuttgart |
| [Mapterhorn](https://mapterhorn.com) 0.0.13 of 2026-09-11 | 151 sources: national lidar where open (much of Europe, Japan, Taiwan, New Zealand, Australia, Canada, the United States), Copernicus GLO-30 elsewhere | None of its own; each source's. It aims to leave out non-commercial and share-alike sources | Terrarium WebP tiles, 512 px, Web Mercator; height datum handling not confirmed | `planet.pmtiles` to zoom 12 is 355.6 GB, everything 9.93 TB | Not sampled. A surface model wherever no national source exists, and its source list is a good index of open ones |
| EuroGeographics EuroDEM | National terrain data of about 30 countries, MERIT elsewhere | Open licence, commercial use allowed | 2″ (about 60 m), 8 to 10 m vertical accuracy, ETRS89 and EVRS | One GeoTIFF, 2.3 GB | Too coarse |
| OpenGeoHub EU DTM 30 m v0.3 | Machine-learned ensemble of 2021, predecessor of GEDTM30 | CC BY 4.0 | 30 m, EPSG:3035, EGM2008 | 46 GB | Not sampled; GEDTM30 failed in cities |
| Tilezen terrain tiles | SRTM on most land; national models for a few countries | Per source | HGT and Terrarium | AWS Open Data | Mostly a surface model; unchanged since 2017 |
| EU-DEM v1.1, Copernicus EEA-10 | Surface models | – | – | EEA-10 is restricted to eligible users | No |
| ANADEM (South America) | Copernicus GLO-30 with the vegetation bias removed; "we did not apply bias corrections for urban areas" | CC BY 4.0 | 30 m, EPSG:4674, EGM2008 | By tile from OpenTopography, 66 GB | Buildings kept |
| MERIT DEM | Tree bias removed, buildings kept | CC BY-NC 4.0 or ODbL (share-alike) | 3″ only | Registration | No |
| DeltaDTM, TanDEM-X EDEM, AW3D30 | Coastal lowlands only; scientific-use surface model; surface model | – | – | – | No |

### Europe, national

| Country | Product | Licence and credit | Grid, projection, heights | Download and size |
|---|---|---|---|---|
| Portugal | DGT MDT-2m and MDT-50cm from the 2024–25 lidar, mainland; north-west still missing | CC BY 4.0 | GeoTIFF, EPSG:3763, Cascais datum | The catalogue is public (91,193 two-metre tiles). The files answer 403 without a registered account, checked here |
| Switzerland | swisstopo swissALTI3D, lidar below 2,000 m | Free geodata terms; "©swisstopo" | COG, 0.5 m and 2 m, EPSG:2056, LN02 | Open STAC, 44 GB at 2 m |
| Germany | No open nationwide model between 1 m and 200 m. BKG DGM200 is open; DGM1 nationwide costs 8,000 EUR; state DGM1 is open in at least NRW (dl-de/zero-2-0), Baden-Württemberg, Rheinland-Pfalz, Brandenburg, Hamburg and Sachsen-Anhalt (dl-de/by-2-0), each on its own portal. Bavaria's terms offer CC BY or CC BY-ND by product | As listed | GeoTIFF, UTM | Sixteen portals |
| France | IGN BD ALTI 25 m, kept up from RGE ALTI (1 m and 5 m) | Licence Ouverte 2.0 | ESRI ASCII per département, Lambert-93, NGF-IGN69 | Open ATOM feed |
| Spain | CNIG MDT25, second coverage (lidar 2015–2021), also 2 m and 5 m | "compatible con CC-BY 4.0"; "Obra derivada de MDT25-cob2 2015-2021 CC-BY 4.0 scne.es" | COG by map sheet, 4,287 files, ETRS89 UTM, orthometric | Web portal; 20 files without an account, then a login |
| Italy | INGV TINITALY 1.1, 10 m, merged regional models | CC BY 4.0; cite Tarquini et al. 2023 | GeoTIFF, UTM 32 | 193 zips, no login |
| England | Environment Agency LIDAR Composite DTM, 1 m, 2 m and 10 m, about 99% of England | Open Government Licence; "© Environment Agency copyright and/or database right 2022. All rights reserved." | One GeoTIFF at 10 m, EPSG:27700, Ordnance Datum Newlyn | Open; size not confirmed |
| Great Britain | OS Terrain 50, 50 m, photogrammetry | OGL; "Contains OS data © Crown copyright and database right" with the year | ASCII grid | One 162 MB zip. OS Terrain 5 is not open |
| Wales, Scotland, Northern Ireland | Wales: 1 m lidar mosaic. Scotland: partial lidar. Northern Ireland: 10 m and 50 m DTM | OGL | COG; S3 bucket `srsp-open-data`; zip | Open |
| Norway | Kartverket national height model, DTM at 1, 10 and 50 m | CC BY 4.0; "© Kartverket" | GeoTIFF, EPSG:25833 | Open WCS; a bulk 10 m download was not confirmed |
| Sweden | Lantmäteriet Markhöjdmodell, 1 m | CC BY 4.0; "©Lantmäteriet" | COG, SWEREF 99 TM, RH 2000 | Catalogue open; files need an account |
| Finland | NLS elevation model 10 m, from the 2 m lidar model where it exists | CC BY 4.0; name the NLS, the dataset and its date | GeoTIFF, EPSG:3067, N2000 | Free file service |
| Denmark | DHM/Terræn, 0.4 m lidar | CC BY 4.0 since 2024-05-16 | GeoTIFF | Needs an account and an API key |
| Austria | BEV ALS-DGM 1 m lidar; older DGM grid at 5 to 100 m | CC BY 4.0 | EPSG:3035 (lidar), EPSG:31287 (grid) | Whole-country COGs for the grid: 800 MB at 25 m |
| Netherlands | AHN DTM, 0.5 m and 5 m | CC0 | GeoTIFF, RD New, NAP | Open ATOM feed |
| Czechia, Poland, Ireland, Flanders | Open or free; details and licence texts not read | – | – | – |

### Asia and the Pacific

| Place | Product | Licence and credit | Grid, projection, heights | Download and size |
|---|---|---|---|---|
| New Zealand | LINZ "New Zealand LiDAR 1m DEM", 90% of the mainland, captured 2008–2026, updated 2026-09-17 | CC BY 4.0; "Sourced from LINZ. CC BY 4.0" | COG with overviews, float32, EPSG:2193, NZVD2016 | Public bucket `nz-elevation`, no account: 424 sheets, 376.6 GB, with a checksum per sheet in STAC. Checked here |
| New Zealand | LINZ "New Zealand Contour-Interpolated 8m DEM", from 20 m contours, whole country; "Not suitable for terrain analysis" | CC BY 4.0 | COG, EPSG:2193 | Same bucket: 449 sheets, 8.6 GB |
| Japan | GSI elevation tiles: DEM5A (lidar, about 5 m), DEM5B and DEM5C (photogrammetry), DEM10B (1:25,000 contours, whole country). GSI says the values do not reflect the height of structures | Public Data License 1.0, commercial use allowed; the tiles are listed as usable with a source credit alone | PNG tiles, 0.01 m steps, zoom 15 (5 m sets) and 14 (DEM10B); JGD2011, Tokyo Bay mean sea level | Tile server without a key; GSI may block heavy traffic. About 400,000 zoom-15 tiles for the country (an estimate). The file download needs an account and may need Survey Act approval |
| Australia | Geoscience Australia 5 m lidar DEM: 236 surveys of 2001–2015 over the populated coast and the cities, more than 245,000 km². The national 1″ DEM removes vegetation but "man-made structures … have not been treated" | CC BY 4.0; "© Commonwealth of Australia (Geoscience Australia)" with the year | GDA94 UTM by zone | Direct zips per UTM zone, about 10 GB each |
| Hong Kong | CEDD LiDAR DTM 2020 (and 2010), 0.5 m; "the definition of the ground under trees may be less accurate" | Government terms: copy, distribute and reproduce "for both commercial and non-commercial purposes", with the source named. Adaptation is not listed, and there is an indemnity clause | GeoTIFF, EPSG:2326, HKPD | 3,253 zips with direct links, about 16 GB (from 264 of them) |
| Hong Kong | Lands Department "Digital Terrain Model", 5 m, ±5 m, photogrammetry of 2014–15. Includes elevated roads and shows vegetation by its height | Same terms | ASCII grid, 12,751 × 9,601, whole metres, sea as 0 | One 28.7 MB zip |
| Taiwan | Ministry of the Interior 20 m DTM, photogrammetry; grids of 5 m or finer are restricted | Open Government Data License 1.0, compatible with CC BY 4.0 | TWD97 | Direct zips on tgos.tw, which refused this machine |
| South Korea | NGII lists a free public DEM; the download needs a login and the site refused this machine. Resolution, method and export rules not confirmed | – | – | – |
| Singapore, mainland China, India, Indonesia | No open terrain model confirmed | – | – | – |

### The Americas, the Gulf and Africa

| Place | Product | Licence and credit | Grid, projection, heights | Download and size |
|---|---|---|---|---|
| Mexico | INEGI lidar terrain model, 5 m, partial: central Mexico City and Monterrey from lidar, Guadalajara from photogrammetry | INEGI free-use terms, commercial use allowed; "Fuente: INEGI" with the product name; say what was changed | ASCII by 1:10,000 sheet, UTM, ITRF92 | Sheets of about 10 MB at fixed addresses, no account |
| Mexico | INEGI CEM 3.0 of 2013, 15 m, whole country, interpolated from map sources. CEM 4.0 of 2025 mixes in radar | Same | TIFF, geographic, ITRF92 | One 5.71 GB file |
| São Paulo | GeoSampa MDT 2020, lidar, 0.5 m, whole municipality | CC BY-SA 4.0: share-alike | EPSG:31983 | By map sheet |
| Rio de Janeiro | IPP terrain model from 2019 lidar, 5 m | CC BY 4.0 | – | Tile service only, no files |
| Pernambuco, Santa Catarina | State lidar terrain models | Free with credit; commercial use stated for Santa Catarina | – | Login required |
| Gulf states | None open. Dubai and Saudi Arabia supply data on request; Abu Dhabi shows elevation for viewing only | – | – | – |
| Argentina | IGN MDE-Ar 2.1, 30 m, from AW3D30 and SRTM: a surface model | – | – | – |
| Cape Town | City lidar terrain models of 2019 (5 m) and 2025 (2 m) | No explicit commercial grant | – | On request or as image services |

### A licensed worldwide terrain model

Public list prices only, read on resellers' pages on 2026-11-27. The totals
are arithmetic on those prices over 149 million km² of land, not quotes.

| Product | List price | Minimum | Global land at that price |
|---|---|---|---|
| Airbus WorldDEM Neo DTM, 5 m | 9.64 EUR/km² (UP42) | 1 km² | about 1.4 billion EUR |
| Intermap NEXTMap 6 DTM | 12.75 EUR/km² (UP42) | – | about 1.9 billion EUR |
| Vantor Vivid Terrain DTM, 0.5 m | 27.00 EUR/km² (UP42) | 10 km² | about 4.0 billion EUR |
| Airbus WorldDEM, 24 m (surface or terrain not stated) | 2.17 USD/km² (SkyWatch) | 10,000 km² | about 0.32 billion USD |
| Fathom FABDEM+ and FathomDEM+, NTT Data AW3D | Not published | – | – |

At the WorldDEM Neo DTM rate a million km² of built-up land is about
9.6 million EUR. No published price makes a worldwide licence a first step.

## Ranking

Benefit against effort, best first. Populations are round figures.

| Source | Riders it covers | What the sample showed | Effort | Friction |
|---|---|---|---|---|
| Sonny's Europe tiles | Most of the EU, the UK, Switzerland and Norway | Lisbon +67% climb and `use_hills` on every leg; Zurich and Stuttgart about the same as the opening | Lowest: already one arc-second HGT; a copy and a boundary cut per country | A private compilation; about forty national credits; SRTM fill without a mask; Google Drive as the only host |
| GSI tiles, Japan | About 124 million | Tokyo's short slopes +86% climb; flat tower legs already quiet | Medium: a tile decoder and a polite crawl of the country | Low for the tiles |
| LINZ lidar, New Zealand | About 5 million | Wellington +35% climb | Low: one bucket, one projection, checksums published | None |
| CEDD lidar, Hong Kong | About 7.5 million | Phantom steepness on flat tower streets gone; hill climb no longer overstated | Medium: 3,253 small files, no data over water | Terms need a reading for derived products |
| Geoscience Australia 5 m | About 27 million, cities and coast | Not sampled | Medium: 10 GB zips by UTM zone | None |
| INEGI, Mexico | About 130 million; lidar in three cities | Not sampled | Medium: per-sheet files | Must describe changes |
| Taiwan 20 m | About 23 million | Not sampled | Unknown: host refused this machine | None |
| National models of Europe, one by one | As Sonny, country by country | swissALTI3D: no gain in Zurich | High: a format and portal per country, accounts for Portugal, Sweden, Denmark and Spain | Clean per country |

## What a generic reader needs

When the survey was written, `build_elevation.py --terrain-sources` on
`main` (0b0f6356) took exactly one source and read it with code written for
3DEP. Pull request 924 since lets the list hold several sources, each inside
its own area with the first listed winning where two overlap, and adds a
second reader, for MRDEM-30's single raster, with a rule that drops its
pixels that are not ground. Each adapter in `TERRAIN_ADAPTERS` still names
one origin, one projection and one catalog format, so the rest of this
section stands.

The stage after it is already generic. The terrain stage writes plain
one-degree HGT tiles with no data where the source has none, and
`hybrid_cell` and `blend_fill` read only those. So a new region needs a way to
write such tiles, and data:

- **Several sources with an order.** Done by pull request 924: a list in
  order, each source inside its own area, the first listed winning a post
  two could give. Japan's DEM5A over DEM10B fits that as two entries.
- **A catalog of files, not of tiles.** One line per file with its address,
  size and SHA-256, and for each cell the files that touch it. That covers
  one file per country (MRDEM-30), a sheet per map square (LINZ, 424), small
  tiles (swissALTI3D, about 43,000; CEDD, 3,253) and a tile pyramid (GSI).
  An S3 ETag is not a checksum everywhere; where the publisher gives a hash
  (LINZ and swisstopo in STAC) pin that, and elsewhere hash at catalog time
  so a changed file stops the build.
- **One resampler.** A GDAL warp from the source's projection onto the
  cell's posts, with the kernel widened to the grid ratio, over a mosaic of
  the files around the cell so that no post is averaged from half a kernel
  at a file's edge. Read an overview or a coarse product where one exists:
  LINZ's 8 m overview holds a sixty-fourth of the pixels of its 377 GB. Pin
  GDAL and PROJ with the image and record the method in each receipt.
- **Per-source constants.** Projection where the file carries none (the
  Lands Department grid), unit scale (GSI's tiles are in centimetres), the
  no-data value, a plausible height range, and whether sea is data (0 in
  some grids) or no data.
- **Height datum.** Record it and leave the heights alone. A national height
  system differs from EGM2008 by a slowly varying offset of a couple of
  metres at most, and a constant offset makes no grade. What matters is the
  edge. There `blend_fill` carries the whole difference into the opened
  side, the datum and the opening's lowering together: a median of 4 m in
  Lisbon's box and 13.5 m in Wellington's. No leg here crosses such an edge;
  the [3DEP samples](refresh-history.md#the-seam-at-the-border) measured
  one. A source in ellipsoidal heights would need a geoid first; none here
  is.
- **An area.** The polygon the source is approved for, as today. For a
  source with partial coverage use the publisher's footprint (LINZ ships a
  capture area) and not the country. For Sonny the polygon is the only thing
  that keeps SRTM fill out, so approve it for the countries it covers whole.
- **Seams between two terrain sources.** `blend_fill` blends terrain into
  the opened tiles only. Two terrain sources meeting at a border in
  different height systems leave a step of a few decimetres, which nothing
  smooths today. Sonny's tiles have such steps inside them already.
- **Credit as data.** Each source's licence, credit line and a statement of
  what was changed, carried into the elevation manifest so that the app's
  credits can list exactly the sources a graph was graded with.
- **A sample mode.** `sample_elevation.py tiles` takes only a GeoTIFF in
  geographic coordinates, one per cell. The scratch `warp_cell.py` in the
  evidence does the warp for any projection and is the starting point for a
  `warp` mode, so that a candidate is sampled with the code that would build
  it.

With that in place Sonny's tiles need no reader at all, only the catalog and
the polygons. LINZ needs the catalog and its footprint. GSI and CEDD each
need a small fetcher in front of the same resampler: a PNG decoder for one,
an unzip step for the other.

## Evidence

On the map VPS in
`/root/bicino-routing-releases/regional-terrain-sources-20261127/`: the
comparison and climb reports, the probes with the added legs, the elevation
and graph manifests, the source files' sizes and hashes, the scratch scripts,
the run logs and the four survey reports with their links. The tiles and
graphs themselves were not kept.
