# Refresh history of the worldwide bicycle graph

This file holds the dated records behind the
[refresh runbook](refresh-runbook.md): the elevation sources tried on city
samples, the planet gates, and each planet build with the development and
production switch that followed. Each record says what was true on its
date, so a step described here is current only where the runbook repeats
it. The records keep the order they had in the runbook, which is nearly the
order of their dates, with the newest at the end. The runbook's
[current state](refresh-runbook.md#current-state) names the graph that
serves now and the sources of the next build.

## Contents

| Date | Record |
|---|---|
| 2026-11-23 to 2026-11-25 | [Build times and sizes before the unattended chain](#build-times-and-sizes-before-the-unattended-chain) |
| 2026-11-24 | [The Copernicus-graded planet of 2026-11-24](#the-copernicus-graded-planet-of-2026-11-24) |
| 2026-11-25 | [Elevation sources on city samples](#elevation-sources-on-city-samples) |
| 2026-11-25 | [Planet gate for Copernicus opened at 200 m](#planet-gate-for-copernicus-opened-at-200-m) |
| 2026-11-26 | [Opening radius on city samples](#opening-radius-on-city-samples) |
| 2026-11-26 | [USGS 3DEP for the United States on city samples](#usgs-3dep-for-the-united-states-on-city-samples), with the gate of the planet opened at 400 m, [the seam at the border](#the-seam-at-the-border) and [Toronto](#toronto-a-tower-downtown-the-hybrid-does-not-fix) |
| 2026-11-26 | [Tower-city samples](#tower-city-samples) |
| 2026-11-27 | [MRDEM-30 for Canada](#mrdem-30-for-canada), with [pits at shorelines](#pits-at-shorelines) |
| 2026-11-27 | [Detours and swaps: how a longer flat route is judged](#detours-and-swaps-how-a-longer-flat-route-is-judged) |
| 2026-11-27 | [Switching elevation off in tower zones](#switching-elevation-off-in-tower-zones) |
| 2026-11-27 to 2026-11-28 | [A membrane in place of no data](#a-membrane-in-place-of-no-data), with [the guard](#a-guard-for-zones-on-a-hillside) and [the 252-downtown survey](#the-252-downtown-survey) |
| 2026-11-27 | [Regional terrain models](#regional-terrain-models) |
| 2026-11-27 | [Planet gate for the hybrid of 2026-11-27](#planet-gate-for-the-hybrid-of-2026-11-27), then [development](#development-since-2026-11-28) and [production](#production-since-2026-11-28) since 2026-11-28 |
| 2026-11-27 | [False steps at crossings](#false-steps-at-crossings) |
| 2026-11-30 | [Planet build of 2026-11-30](#planet-build-of-2026-11-30), with the unshipped build of 2026-11-28, then [development](#development-since-2026-11-30) and [production](#production-since-2026-11-30) |
| 2026-12-01 | [Planet build of 2026-12-01](#planet-build-of-2026-12-01), then [development](#development-since-2026-12-01) and [production](#production-since-2026-12-01) |
| 2026-12-01 | [GSI against opened Copernicus alone](#gsi-against-opened-copernicus-alone) |
| 2026-12-02 | [Every gate city as a sample](#every-gate-city-as-a-sample) |
| 2026-12-02 | [Streets closed to private cars](#streets-closed-to-private-cars) |
| 2026-12-09 | [English street names](#english-street-names) |

## Build times and sizes before the unattended chain

*These two paragraphs stood under "Build on an ephemeral VM" in the runbook,
after the steps for a worldwide-gap build. The second is about the first
release, the worldwide-gap graph of 2026-11-23.*

A planet build (`--coverage planet`, no mask) uses the same builder. The
2026-11-24 planet release has no elevation. It took 3 hours 25 minutes,
peaked at 535 GB of scratch and 39 GB of memory, and wrote 209,979 tiles in
104.6 GB. It was built before `build_graph.py` gained `--elevation`, so its
manifest has no `elevation` field. A build graded with the Copernicus DEM was made alongside it and
not shipped (see the elevation check below). Converting the DEM read 589 GB
in about 95 minutes with 16 jobs and wrote 160 GB of tiles. The graded build
took 4 hours 39 minutes, 67 of them in Valhalla's elevation stage, peaked at
41.6 GB of memory and 803 GB of scratch, and wrote 107.6 GB. On 2026-11-25
an ungraded and an opened-Copernicus build ran side by side on one builder
in about 7 hours from the download to both archives, peaking at 1,225 GB of
scratch (see [Planet gate](#planet-gate-for-copernicus-opened-at-200-m)).
Check the VPS for the candidate, the current graph, transfer parts and the
50 GB reserve before transferring.

The first successful attempt took 3 hours 9 minutes from build start through
archive verification. Observed builder scratch use reached about 499 GB before
packaging, so leave margin for a retry and temporary transfer parts. The approved
archive held 165,327 tiles and occupied 66.3 GB before transport compression.
Build and verify off-host. The Coolify VPS serves the resulting archive.

## The Copernicus-graded planet of 2026-11-24

*This check stood under "Qualify before leaving the builder" in the runbook,
which keeps its instruction.*

- Before shipping a graph built with elevation, serve it beside an ungraded
  build of the same snapshot. Check that `use_hills` changes routes in hilly
  cities and that flat cities keep theirs. On 2026-11-24 the
  Copernicus-graded planet passed the first check: with `use_hills` 0 and 1,
  all 7 city pairs (two in San Francisco, and Lisbon, Stuttgart, Zurich,
  Wellington and Amsterdam) changed, and none changed ungraded. It failed
  the second. Across 40 Road and Everyday legs in 20 cities its routes were
  2.1% longer at the median and 11 were more than 5% longer. Everyday legs
  grew 21% in Buenos Aires, 17% in New York, 15% in Amsterdam, 12% in Tokyo
  and 11% in Houston. The DEM is a surface model, so buildings and trees
  read as terrain. It put 53–64% of a Buenos Aires leg on grades of 6% or
  more, and 13–37% of legs in Amsterdam, Houston and Berlin. Production
  stayed ungraded. City samples on 2026-11-25 found a source that passes
  both checks (see [Elevation sources on city samples](#elevation-sources-on-city-samples)),
  but the planet graded with it lengthened a Midtown Manhattan leg by 5.9%
  and stayed unshipped too (see [Planet gate](#planet-gate-for-copernicus-opened-at-200-m)).
  A planet opened at 400 m then lengthened one leg each in New York and
  Chicago, which a lidar terrain model kept on samples (see
  [USGS 3DEP](#usgs-3dep-for-the-united-states-on-city-samples)).
  Run `compare_elevation.py` against the two planet services as this check.

## Elevation sources on city samples

On 2026-11-25 five elevation sources were compared on sample graphs of eight
cities, following [Compare elevation sources](README.md#compare-elevation-sources-on-city-samples).
Each city was built six times from the same box: ungraded, and graded with
each source. Then `compare_elevation.py` routed its legs with the backend's
Road and Everyday bodies.

- **Copernicus**: the production-approved GLO-30 tiles from
  `build_elevation.py`, as on the 2026-11-24 planet.
- **GEDTM30**: GEDTM30 v1.2.0 (OpenGeoHub), a 30 m bare-earth model.
- **Copernicus opened 100 m / 200 m**: the Copernicus tiles after a
  grey-scale morphological opening (`sample_elevation.py opening`) over an
  ellipse of 100 m or 200 m radius. The opening removes anything raised that
  is narrower than the ellipse, such as buildings and rows of trees.
- **GEDTM30 opened 200 m**: GEDTM30 after the same opening.

The flat cities were Buenos Aires, Amsterdam, Houston and Berlin. Each had
four street legs, and Amsterdam and Houston also had a leg through a wood
(the Amsterdamse Bos and Memorial Park). The hilly cities were Lisbon,
San Francisco, Zurich and Wellington, with four legs each.

The samples reproduce the planet failure. On the Copernicus sample, Buenos
Aires Everyday legs grew by up to 20.6% (21% on the planet), and 55% of the
ungraded routes' length read as 6%+ grade (53–64% on the planet).

| Source | Flat cities: median length change | Longest | Routes >5% longer | Median 6%+ share | Hilly legs changed by `use_hills` | Median 6%+ share removed by avoiding hills | Targets |
|---|---|---|---|---|---|---|---|
| Copernicus | +1.1% | +31.5% | 10 of 36 | 21% | 15 of 16 | 3 pts | missed |
| GEDTM30 | +0.6% | +15.4% | 8 of 36 | 14% | 15 of 16 | 5 pts | missed |
| Copernicus opened 100 m | 0.0% | +14.3% | 1 of 36 | 3% | 14 of 16 | 3 pts | missed |
| **Copernicus opened 200 m** | **0.0%** | **+1.1%** | **0 of 36** | **2%** | **12 of 16** | **4 pts** | **met** |
| GEDTM30 opened 200 m | 0.0% | +6.4% | 1 of 36 | 1% | 12 of 16 | 4 pts | missed |

"6%+ share" is the share of a route's length on edges whose steepest 60 m
section is 6% or more, as the graph itself reports. The last column judges
the hilly legs on the mean of every graded graph's heights, so no source
grades itself. The result holds with Copernicus, GEDTM30 or opened Copernicus
as the only referee. Using `use_hills` 0 instead of 1 rarely saved total climb
(median −1 to +1 m for every source). Valhalla penalises grade, not ascent, so
hill-avoiding routes often climb the same height more gently. The ungraded
graphs gave identical routes for both `use_hills` values on all 16 hilly
legs, and no route or `/trace_attributes` call failed.

Flat cities, by source (median length change, longest, median 6%+ share):

| City | Copernicus | GEDTM30 | Copernicus opened 200 m |
|---|---|---|---|
| Buenos Aires | +7.3%, +20.6%, 39% | +5.7%, +9.2%, 40% | 0.0%, +0.3%, 5% |
| Amsterdam | +3.5%, +31.5%, 24% | +0.9%, +15.4%, 10% | 0.0%, 0.0%, 0% |
| Houston | +0.2%, +1.1%, 11% | +0.2%, +5.8%, 5% | 0.0%, +0.4%, 1% |
| Berlin | +1.1%, +5.1%, 16% | 0.0%, +4.7%, 14% | 0.0%, +1.1%, 1% |

- **GEDTM30 does not remove the buildings of dense cities.** Along Avenida
  Rivadavia in Buenos Aires, a street at about 20–25 m, GEDTM30 ranges from
  18 to 47 m, as Copernicus does (19–49 m). The opened Copernicus ranges from
  16 to 26 m. GEDTM30 also left 17–20% of the forest legs on 6%+ grades.
- **The wood legs were the opening's expected weak point, and it held.**
  Through the Amsterdamse Bos, Copernicus made the route 31.5% longer and put
  29% of it on 6%+ grades. The opened Copernicus kept the route, with 3.5% on
  6%+ grades. Through Memorial Park it cut the 6%+ share from 39% to 1%.
- **The opening also lowers ridges and hilltops narrower than 400 m.** So
  `use_hills` changed fewer hilly legs (12 of 16, against 15 with
  Copernicus): Lisbon 4, San Francisco 3, Zurich 3 and Wellington 2. Where it
  acts, it removes as much steep riding as Copernicus does. Every source had
  one or two hilly legs where the hill-avoiding route had more than 2 points
  more 6%+ share; for the opened Copernicus these were −3 and −4 points.
- **Everyday detours can be long in steep cities.** In Lisbon, Baixa to
  Estrela grew from 2.5 to 3.7 km (+49%) with the opened Copernicus. Its
  6%+ share fell from 36% to 11%. That comes from Everyday's `use_hills`
  0.25, not from noise. Revisit the value once a graded graph ships.

GEDTM30's terms would allow production use, but it lost on the routes, so
its terms are moot for now:

- It is CC BY 4.0, so commercial use is allowed with attribution. Credit
  "GEDTM30 (Ho, Hengl et al., OpenGeoHub), CC BY 4.0". Its authors also
  credit the modified Copernicus DEM (© DLR e.V. 2010–2014 and © Airbus
  Defence and Space GmbH 2014–2018, provided under COPERNICUS by the European
  Union and ESA) and JAXA's AW3D30.
- The authors left FABDEM and FathomDEM out for licence reasons. Zenodo
  record 18887460 calls v1.2.0 a first release "for testing purposes only".
- The 30 m data is not archived on Zenodo, which holds only 240 m versions.
  It is one 432,407,644,715-byte COG on `s3.opengeohub.org` (ETag
  `8bf9b35f45e9befaa9b91d877bf230d7-3107`, modified 2026-09-23). A
  production build would need its own copy.

**Recommendation: grade the next planet build with Copernicus opened at
200 m. Do not use GEDTM30 or raw Copernicus.** The opening uses only the
production-approved Copernicus sources, so the topography source policy does
not change. It does change the production elevation, so it needed Chris's
approval. **Chris approved it on 2026-11-25.** The planet built that way
missed the gate in Midtown Manhattan and was not shipped (see
[Planet gate](#planet-gate-for-copernicus-opened-at-200-m)). The steps were:

1. Done: `build_elevation.py --opening-radius 200 --raw DIR` opens every
   cell with margins from its neighbours' raw tiles and records the method,
   radius and raw manifest in the elevation manifest and in each receipt;
   `build_graph.py` carries the method into the graph manifest (see
   [Build and release](README.md#build-and-release) for its cost). On the
   Buenos Aires cell S35W059 it gave the same tile as
   `sample_elevation.py opening --radius 200` run over the cell's 3 x 3
   neighbourhood. Against the single-cell tile these samples were graded
   with, 11,116 posts differ, all within 14 posts (430 m) of the cell's
   edge, where the sample repeated its edge posts instead of reading the
   neighbours: up to 8 m, median 1 m. Every Buenos Aires leg lies more than
   0.3° inside the cell.
2. Done: build the planet graded and ungraded from the same snapshot.
3. Done, missed: run `compare_elevation.py` against both planet services,
   with no `--city`, as the release gate. `elevation-probes.json` then held
   these eight cities and, marked `planetOnly`, the cities of the 2026-11-24
   planet check that they lack: Copenhagen, Paris, London, Munich, New York,
   Tokyo, Dubai and Stuttgart (16 cities, 45 legs). That check had 27 legs
   over the same 16 cities: 20 city legs and 7 hill legs. All 27 are in the
   file with the same coordinates, some under other names.

The samples used the pinned Valhalla image under amd64 emulation on a
laptop. One elevation-stage build segfaulted there and passed on a retry. The
OSM data was dated Geofabrik extracts of 2026-11-24 (SHA-256 prefixes):

- Argentina `692465776c6e`, used for Buenos Aires
- Noord-Holland `bca771baeede`, used for Amsterdam
- Texas `ed9e06b79ef6`, used for Houston
- Berlin `a9de543c5348`
- Portugal `4911a6ce24c4`, used for Lisbon
- California `7dc35f58ac74`, used for San Francisco. NorCal cuts the state
  boundary and leaves Valhalla's admin database empty.
- Switzerland `6c9b5e4d8f28`, used for Zurich
- New Zealand `ca1e09b6801d`, used for Wellington

### Planet gate for Copernicus opened at 200 m

On 2026-11-25 the planet was built twice from `planet-261116` (SHA-256
`297f73cc…`, the snapshot production serves): once graded with Copernicus
opened at 200 m, once without elevation. Both archives passed the smoke
(17 of 17), cross-border (4 of 4) and profile probes. The coverage audit
routed 281 of 298 units on each, with the same 17 exceptions as the
2026-11-24 planet. `compare_elevation.py run` then routed every city against
both services on the builder, with no `--city`. It missed one target:

| Check | Target | Result |
|---|---|---|
| Flat routes, median length change | at most 1% | 0.0% (56 routes in 11 cities) |
| Flat routes, longest | no route more than 5% longer | **+5.9%** (New York, Everyday): missed |
| Flat routes, median 6%+ share | at most 5% | 2% |
| Hilly legs that `use_hills` changes | at least half | 12 of 17 |
| 6%+ share of the hill-avoiding route | lower at the median | 6 points lower |
| Routes and grade lookups that failed | none | none |

| City | Routes | Median length change | Longest | Median 6%+ share | `use_hills` changed |
|---|---|---|---|---|---|
| Buenos Aires | 8 | 0.0% | +0.3% | 5% | – |
| Amsterdam | 10 | 0.0% | 0.0% | 0% | – |
| Houston | 10 | 0.0% | +0.4% | 1% | – |
| Berlin | 8 | 0.0% | +0.3% | 1% | – |
| Copenhagen | 4 | 0.0% | 0.0% | 0% | – |
| Paris | 4 | 0.0% | +0.4% | 3% | – |
| London | 4 | 0.0% | 0.0% | 1% | – |
| Munich | 2 | 0.0% | 0.0% | 0% | – |
| New York | 2 | +5.1% | **+5.9%** | 8% | – |
| Tokyo | 2 | 0.0% | 0.0% | 9% | – |
| Dubai | 2 | 0.0% | 0.0% | 0% | – |
| Lisbon | 8 | +1.6% | +48.8% | 25% | 4 of 4 |
| San Francisco | 8 | +0.8% | +13.1% | 18% | 2 of 4 |
| Zurich | 8 | +1.6% | +29.0% | 11% | 3 of 4 |
| Wellington | 8 | +3.3% | +21.6% | 28% | 2 of 4 |
| Stuttgart | 2 | −0.9% | +0.4% | 29% | 1 of 1 |

- **Midtown Manhattan keeps phantom hills.** Midtown to Brooklyn became
  4.3% longer on Road (9.00 to 9.40 km) and 5.9% longer on Everyday (8.87 to
  9.40 km). The ungraded routes take 5th Avenue or Broadway. On the opened
  graph these streets have 60 m sections of 13% to 32% on ground that
  barely slopes, so the graded routes take 7th Avenue, which has fewer. It
  seems that within 200 m of these streets, among the towers, Copernicus has
  no post at street level, so the opening cannot reach the ground. The other
  54 flat routes grew by at most 0.5%. Copenhagen's Everyday leg became 5.5%
  shorter, and Tokyo's Shibuya to Shinjuku leg did not change.
- **Hills work much as on the samples.** `use_hills` changed 11 of the 16
  hilly legs of the sample cities, one San Francisco leg fewer than on the
  city samples, and Stuttgart's one leg. Two hill-avoiding routes have more of their length on 6%+ grades than
  the direct ones: Lisbon, Rossio to Campo de Ourique (9 points more), and
  Stuttgart, Hauptbahnhof to Degerloch (7 points more). With one graded
  graph, routes are judged on its own heights. Without elevation, every
  hilly leg gave the same route for both `use_hills` values.
- **Chris rejected the candidate on 2026-11-26.** Production stays ungraded
  (`abe5e72e`). A wider ellipse reaches more street posts but also flattens
  more real ridges; the samples below test 300 m and 400 m (see
  [Opening radius](#opening-radius-on-city-samples)).

Build facts, on a `c4-highmem-24-lssd`:

- Raw tiles: 72 minutes with 20 jobs, reading 589.25 GB and writing
  160.40 GB, the same cells as on 2026-11-24. Four cells ran past the
  15-minute deadline; each built in seconds when retried. Because the fourth
  broke the third and last round, the run stopped, and running the same
  command again resumed from the receipts.
- Opening: 67 minutes with 20 jobs beside the ungraded Valhalla build, about
  3 s per cell per worker. It wrote 104.1 GB (65% of the raw tiles), and a
  worker peaked at 0.92 GB.
- Graphs: 4 hours 51 minutes each, ungraded with 16 threads and graded with
  20, overlapping for 3 hours. The graded build spent 57 minutes in
  Valhalla's elevation stage. Both together peaked at 1,225 GB of scratch,
  with both tile sets and the PBF on disk, and 49 GB of memory.
- Archives: ungraded 209,979 tiles, 104,563,353,600 bytes, `b9421752…` (the
  same tile count and size as production's `abe5e72e`). Graded 209,979
  tiles, 107,554,304,000 bytes, `ce870e0f…`, whose manifest records
  `grey-opening` with `radiusMetres` 200, elevation manifest `31e23896…` and
  raw manifest `d53d9beb…`.
- The logs, manifests and gate report are on the map VPS in
  `/root/bicino-routing-releases/builder-g261116/evidence.tgz`. The builder,
  its network and its keys were deleted on 2026-11-26.
- After the builds the builder sat idle for about 8 hours. A wait loop read
  an unreachable SSH hop as "still running". A loop that waits on the
  builder must stop and report when its check gets no answer.

### Opening radius on city samples

On 2026-11-26 the opening was repeated at 300 m and 400 m on city samples,
to see whether a wider ellipse reaches the street posts between Midtown's
towers. The samples were the eight cities above plus New York and Stuttgart,
built from Geofabrik extracts of 2026-11-24 (New York `0537ef31d952`,
Baden-Württemberg `bfe0f0225dca`). Each city's tiles were opened at 200, 300
and 400 m by `build_elevation.py --opening-radius R --raw RAW --bounds ...`,
the production code path with neighbour margins. Each city was then built
ungraded and once per radius from the same box. `compare_elevation.py`
judged hill avoidance on the mean of the three graded graphs' heights.

| Radius | Flat routes: longest | Flat routes: median 6%+ share | New York Everyday | Hilly legs `use_hills` changes | Median 6%+ share saved | Climb on the same 17 hilly routes | Targets |
|---|---|---|---|---|---|---|---|
| 200 m | +5.9% | 2% | +5.9% | 13 of 17 | 3 pts | 2,102 m | missed |
| 300 m | +5.9% | 0.5% | +5.9% | 15 of 17 | 0 pts | 1,900 m | missed |
| **400 m** | **+0.4%** | **0%** | **0.0%** | **12 of 17** | **4 pts** | **1,762 m** | **met** |

The flat columns cover 38 routes in Buenos Aires, Amsterdam, Houston, Berlin
and New York; the median length change was 0.0% at every radius. No route or
grade lookup failed, and the ungraded graphs gave the same route for both
`use_hills` values on all 17 hilly legs. 400 m also meets the targets when
the hilly legs are judged on the 200 m or on the 400 m heights alone.

- **The 200 m sample reproduces the planet's New York result.** Everyday
  went from 8.87 to 9.40 km (+5.9%), as on the planet. The sample's
  ungraded Road route already takes 7th Avenue, unlike the planet's, so its
  Road leg does not show the detour.
- **300 m is not enough.** It cuts the 6%+ share of the direct New York
  route from 12% to 3%, but Everyday still takes the 7th Avenue detour. It
  also made one Amsterdam Everyday leg 2.7% longer.
- **400 m keeps every flat route and still avoids hills, but flattens
  narrow ones.** The opening removes anything narrower than about twice the
  radius, and some real hills are that narrow. On the same 17 routes, the
  400 m tiles report 16% less climb than the 200 m tiles. The losses fall
  on short, steep hills: Cais do Sodré to Graça in Lisbon (99 to 59 m),
  North Beach to Pacific Heights over Russian Hill in San Francisco (96 to
  54 m), and the railway station to Hataitai over Mount Victoria in
  Wellington (154 to 77 m). `use_hills` changes 2 of Lisbon's 4 legs at
  400 m, against 4 at 200 m. The broad slopes of Zurich and Stuttgart lose
  at most 5% of their climb, while the Ferry Building to Twin Peaks loses
  21% (277 to 218 m).

**Recommendation: if a graded planet is still wanted, grade it with
Copernicus opened at 400 m.** It is the first radius that passes the gate on
the samples. Riders in cities with short, steep hills such as Lisbon get
weaker hill avoidance than 200 m would give. Today's ungraded graph gives
them none, and in dense high-rise cores like Midtown 400 m does not invent
hills. The samples hold one high-rise core, New York. The planet gate covers
Tokyo and Dubai as well, but none of São Paulo, Hong Kong, Singapore or
Chicago. A planet build at 400 m (about 7.5 hours on the builder, then
the gate) needs Chris's approval.

The New York state extract lacks one member of the New York State boundary
relation (r61320): way 29307896, the NY/VT/MA tri-state marker, last edited
in 2022. Without it Valhalla builds no admin polygon. For the sample, that way
was fetched from the OpenStreetMap API and merged into the admin input. The
reports, tile and graph manifests, and the merged admin input are on the
map VPS in
`/root/bicino-routing-releases/opening-radius-samples-20261126/samples-evidence.tgz`.

That planet was built on 2026-11-26 and missed the gate on two legs, both in
the United States (see [USGS 3DEP](#usgs-3dep-for-the-united-states-on-city-samples)).

### USGS 3DEP for the United States on city samples

The planet graded with Copernicus opened at 400 m (2026-11-26, archive
`33ec2c77…`) met every target except "no flat leg more than 5% longer". Two
Road legs missed it. New York, Port Authority to the United Nations, went
from 2.09 to 2.68 km (+28.2%). Chicago, Magnificent Mile to the South Loop,
went from 2.71 to 2.97 km (+9.5%). Every other flat leg stayed within +0.4%.
A wider ellipse is not an option, because 400 m already removes 16% of the
real climb on hilly routes. Both cities are in the United States, where the
USGS publishes 3DEP, a terrain model made from lidar with buildings and
trees removed. On 2026-11-26 it was tried on samples of New York, Chicago,
San Francisco and Houston, and at seven border crossings.

**3DEP fixes both legs, and a hybrid elevation set is worth a planet build:
3DEP where it has data, Copernicus opened at 400 m elsewhere.** Chris
approved 3DEP as an elevation source for routing on 2026-11-26, and
`build_elevation.py` now writes the hybrid (see the recommendation below).
No planet has been built with it. Nothing in production, in development or
in the topography source policy changed.

The source:

- **Product.** USGS 3D Elevation Program, 1/3 arc-second seamless DEM: one
  GeoTIFF per degree, named by its north-west corner, 10,812 pixels square
  with six pixels of overlap, float32 metres, no data as −999999. Heights
  are bare earth, with water flattened.
- **Where.** `https://prd-tnm.s3.amazonaws.com/StagedProducts/Elevation/13/TIFF/`
  has each tile under `current/` and every dated version under
  `historical/`. The tiles change as new lidar arrives, so a build must name
  dated files. On 2026-11-26 `current/` held 1,449 tiles and 494 GB: 968
  tiles in the conterminous United States, 442 in Alaska and 39 in Hawaii,
  Puerto Rico and the territories.
- **Licence.** Public domain. The USGS asks for an acknowledgement and that
  anyone who modifies the data describes the changes, without implying its
  endorsement. A build resamples the tiles and blends their edge.
- **Coverage.** The newest tiles hold no data beyond the border. In the
  tiles of the crossings tested here, dated 2019 to 2026, Tijuana, Ciudad
  Juárez and Windsor are all no data, as is the open sea. Older tiles are
  different: they carry fill for Mexico and Canada from other sources. The
  2013 tile of cell N30W107 lies wholly in Chihuahua and has a height at
  every post, and so do the Mexican parts of the tiles beside El Paso's.
  Nobody tested or approved that fill, so a build cuts every tile to the
  United States (see the recommendation). The review of the build change
  caught this; the samples of this section lie in cells without such fill.
- **Datums.** NAD 83 and, in the conterminous states, NAVD 88. Copernicus
  uses WGS 84 and EGM2008. NAD 83 differs from WGS 84 by a metre or two on
  the ground, far less than the 30 m between posts. The height datums differ
  by a slowly varying offset: in seven border windows raw Copernicus read
  0 to 1 m above 3DEP at the median. A constant offset makes no grade, so
  the datum matters only where the two sources meet, and there it is the
  smaller part of the step (see the seam below).
- **Resampling.** `sample_elevation.py tiles` writes each cell from its own
  tile with the bilinear resampling the other tiles use. A 1 arc-second post
  lies on the corner of four 1/3 arc-second pixels. GDAL widens the kernel
  by the ratio of the grids, so each post is a weighted mean of the six by
  six pixels around it, not a point sample.

| HGT cell | Tile (`historical/`) | Bytes | SHA-256 |
|---|---|---|---|
| N40W074 (New York) | `USGS_13_n41w074_20260917.tif` | 165,776,270 | `76c761bf69dd` |
| N40W075 (New York) | `USGS_13_n41w075_20261028.tif` | 496,124,434 | `063663abd575` |
| N41W088 (Chicago) | `USGS_13_n42w088_20260902.tif` | 348,304,242 | `a9839a5e6fe3` |
| N37W123 (San Francisco) | `USGS_13_n38w123_20250826.tif` | 222,936,410 | `73c9935d3b75` |
| N29W096 (Houston) | `USGS_13_n30w096_20260623.tif` | 487,781,914 | `33a986ecb9ab` |
| N32W118 (San Ysidro) | `USGS_13_n33w118_20260915.tif` | 58,516,034 | `f75008dd2e97` |
| N32W117 (Otay Mesa) | `USGS_13_n33w117_20260915.tif` | 202,223,291 | `4926f045b973` |
| N31W107 (El Paso) | `USGS_13_n32w107_20240416.tif` | 126,302,566 | `359942a09209` |
| N42W084 (Detroit) | `USGS_13_n43w084_20190412.tif` | 422,168,827 | `5db0e3989b66` |
| N31W111 (Nogales) | `USGS_13_n32w111_20240401.tif` | 279,886,312 | `df2c30b25f0a` |
| N32W116 (Calexico) | `USGS_13_n33w116_20240327.tif` | 172,746,979 | `3ae2c0f1121e` |
| N45W073 (Derby Line) | `USGS_13_n46w073_20260331.tif` | 9,834,031 | `e26d02871d3f` |

#### A sample needs the country relation

The first Chicago sample did not reproduce the planet. Its opened-400 graph
made the Road leg 1.5% longer, not 9.5%, because its ungraded route was
already another one: 2.729 km by Wabash Avenue, where the planet's is
2.711 km down State Street.

- **It was not the map data.** The sample used the Geofabrik extract of
  2026-11-24 and the planet a snapshot of 2026-11-16. No way of either
  route had changed since 2026-09-26, and no node of the streets where the
  routes differ since 2026-11-15.
- **It was not the size of the box.** A box of half a degree gave the same
  route.
- **It was the admin input.** A state extract cuts the country relation, so
  Valhalla builds the state polygon alone and writes no `admin_access` row.
  That row holds a country's default access rules. The United States row
  gives bicycles pedestrian streets, bridleways and paths, and a sample
  without it falls back to Valhalla's own defaults for them.

With the complete United States relation (r148838, from the OpenStreetMap
API's `relation/148838/full`) merged into the admin input, the samples match
the planet's gate report. Of the 28 Road and Everyday routes of the four
cities, 22 have the planet's ungraded and opened-400 lengths to the metre,
and the six San Francisco routes are within 1 m with the same change. The
samples of 2026-11-25 and 2026-11-26 above were built without the relation.
Their graded and ungraded graphs share that fault, so each comparison is
still like for like, but their routes are not always the planet's. Every figure below
comes from samples with the relation, built from the extracts above and
Illinois `b5fe99c6154b` (2026-11-24), whose state relation also lacked five
ways.

#### Routes

Each city was built ungraded, graded with Copernicus opened at 400 m by
`build_elevation.py`, and graded with 3DEP. San Francisco also has the 200 m
opening.

| City | Source | Routes | Longest leg change | Routes over 5% longer | 6%+ share of the ungraded routes | `use_hills` changed | Climb on the ungraded routes |
|---|---|---|---|---|---|---|---|
| New York | Copernicus opened 400 m | 6 | **+28.2%** | 1 | 11% | – | 134 m |
| New York | **3DEP** | 6 | **0.0%** | 0 | 0% | – | 103 m |
| Chicago | Copernicus opened 400 m | 4 | **+9.5%** | 1 | 9% | – | 102 m |
| Chicago | **3DEP** | 4 | **0.0%** | 0 | 3% | – | 50 m |
| Houston | Copernicus opened 400 m | 10 | +0.4% | 0 | 0% | – | 109 m |
| Houston | **3DEP** | 10 | +0.2% | 0 | 0% | – | 161 m |
| San Francisco | Copernicus opened 200 m | 8 | +13.1% | – | 18% | 2 of 4 | 893 m |
| San Francisco | Copernicus opened 400 m | 8 | +2.7% | – | 13% | 4 of 4 | 709 m |
| San Francisco | **3DEP** | 8 | +3.4% | – | 25% | 2 of 4 | 912 m |

The shares are medians. Over the 20 flat routes 3DEP changed lengths by 0.0%
at the median and by +0.2% at most, with a median 6%+ share of 0%, and
`compare_elevation.py summary` reports that it meets every target. No route
or grade lookup failed, and the ungraded graphs gave the same route for both
`use_hills` values.

- **Both failed legs keep their route.** Along 42nd Street, 3DEP reads 13 m
  at 8th Avenue, 22 m at the crest and 15 m at 1st Avenue, and its steepest
  60 m section is 3.3%. The opened tiles read 20, 46 and 26 m, with a
  section of 11.6%: a plateau of towers that the 400 m ellipse cannot reach
  under. State Street is level at 181 m on 3DEP. On the opened tiles it
  runs from 174 to 198 m and back, over the same four edges of 8% to 13% as
  on the planet.
- **Houston holds as the flat control.** 3DEP reports more climb there than
  the opened tiles, because it keeps small real relief that the opening
  removes. One example is a 9 m rise on the West Lawn path in Memorial
  Park, which the opened tiles lack; it is most likely the land bridge over
  Memorial Drive, which is newer than Copernicus's 2011–2015 radar. It puts
  7% of that leg on 6%+ grades and moved no route.
- **San Francisco gets its hills back.** On the same eight routes 3DEP reads
  912 m of climb. The 400 m opening reads 709 m, 22% less, and half the
  6%+ share. `use_hills` changes two legs on 3DEP. The Wiggle falls from 25%
  to 6% of its length on 6%+ grades for 24 m more, and the leg to Twin Peaks
  becomes 3% longer for the same climb. The other two legs keep their
  route. On the opened-400 graph all four legs change, but three by 2 m of
  length. Judged on 3DEP's heights, its hill-avoiding route from North Beach
  to Pacific Heights climbs 21 m more than its direct one and has 7 points
  more of its length on 6%+ grades. With 3DEP as `--referee`, avoiding hills
  saves 9 points of 6%+ share at the median on the 3DEP graph, 1 point on
  the 200 m graph and none on the 400 m graph.
- **A terrain model reads the water under a bridge that Valhalla does not
  know is one.** Valhalla grades a bridge from its two ends, but the sample
  graphs mark only some `bridge` values as bridges. Michigan Avenue crosses
  the Chicago River on a bascule bridge tagged `bridge=movable`. Its 101 m
  edge is not marked, and on 3DEP it reads 12% down and up with a weighted
  grade of 8.3%, against 5% and 3.3% on the opened tiles, which hold the
  deck. Both Magnificent Mile routes cross it, which is where Chicago's 3%
  comes from, and neither moved. Of the highway bridges in the four samples,
  7% in New York, 15% in Chicago, 4% in San Francisco and 1% in Houston
  carry a value other than `yes`: `movable`, `covered`, `viaduct`,
  `boardwalk` or `pier`.

#### The seam at the border

Because 3DEP, cut to the United States, stops at the border, a hybrid is
made per post, not per cell:
3DEP where it has data, opened Copernicus elsewhere. `sample_elevation.py
tiles --fill` writes such a cell, and the seam runs along the border line.
The two sources were compared in a window around each crossing: over the
United States side, and at every post on the seam, where their difference
is the false part of the step a street would meet:

| Crossing | 3DEP above opened Copernicus on the US side: median (10th to 90th percentile) | Difference at the seam: median, 90th percentile, largest |
|---|---|---|
| San Ysidro, San Diego to Tijuana | 2 m (0 to 16) | 1, 18, 42 m |
| Otay Mesa, San Diego to Tijuana | 2 m (0 to 6) | 2, 5, 10 m |
| El Paso to Ciudad Juárez | 1 m (0 to 5) | 1, 2, 4 m |
| Detroit to Windsor | 2 m (0 to 6) | 5, 5, 5 m (in the river) |
| Nogales to Nogales | 8 m (0 to 27) | 9, 37, 72 m |
| Calexico to Mexicali | 1 m (0 to 2) | 1, 2, 4 m |
| Derby Line to Stanstead | 2 m (−3 to 15) | 3, 19, 31 m |

- **The step comes from the opening, not from the datum.** Raw Copernicus
  agrees with 3DEP to within a metre at the median. The opening never raises
  a post, so the opened surface lies under the ground: by a metre or two on
  flat land, and by 8 m at the median in the hills of Nogales, where it cuts
  ridges down.
- **On streets it makes a false grade, a small one.** Sample graphs of six
  crossings were graded with the hybrid and with opened Copernicus alone,
  and 33 car, bicycle and walking routes were sent across in both
  directions. Where the streets cross, 3DEP lies between 3 m below and 4 m
  above the opened tiles, and the hybrid turns that into a step over one
  post. At Calexico the edges at the crossing read a steepest grade of up
  to 6% and a weighted grade of up to 3.3%, where opened Copernicus alone
  gives 2% and 0%. At San Ysidro the steepest grade was 4% against 2%, at
  Otay Mesa 5% against 4%, and on El Paso's bridges, which Valhalla grades
  from their ends, 3% against 1%. Nogales and Derby Line read the same
  either way. Detroit and Windsor are joined by one bridge and one tunnel;
  the seam lies in the river, where 3DEP's water surface is 2 to 5 m above
  Copernicus's.
- **It does not steer routes today, but it should not ship as it is.** Every
  route across a border meets the seam once, so no crossing is favoured.
  The streets that cross lie in valleys, where the opening changes little.
  A street across a hillside would meet the larger steps of the table.
- **The build lifts the Copernicus side to meet 3DEP.** A first scratch
  test ramped 3DEP down to the opened surface over the 16 posts inside its
  own edge. That removed the step, but it also pulled real ground down: the
  Calexico crossing stands on the bank of the New River's valley, which
  3DEP and raw Copernicus both show about 10 m deep, and the opening had flattened
  the bank. `build_elevation.py --terrain-sources` therefore leaves 3DEP's
  posts alone. It lifts the opened posts within 16 posts (about 500 m) of
  3DEP's data by the difference at the edge, fading to nothing. On the
  Calexico cell built that way, 3DEP's 4,355,711 posts are unchanged and
  the opened posts beside them are lifted. The difference between the two
  sides of the edge fell from 2 m at the median, 5 m at the 90th percentile
  and 164 m at the most to 0 m, 0 m and 13 m. The 164 m was a 528 m summit
  in the mountains at the west end of the cell, which raw Copernicus also
  reads as 528 m and the opening had cut to 365 m. In Valhalla the outbound
  crossing edge reads 2% in place of 4%, and the inbound one 4% in place of
  6%, where opened Copernicus alone reads 1% and 2%. What is left is the
  valley's bank.

#### Recommendation

**Build a hybrid planet, if Chris approves 3DEP as a source.** On the gate's
legs it turns the two missed legs into 0.0%. If the other legs repeat the
400 m planet's results, no flat leg is then more than 0.4% longer and
`use_hills` changes 10 of 17 hilly legs (San Francisco two instead of
four), which still meets the target of half. Riders in the United States
also get real hills in place of the opened ones. Before a planet build:

1. **Chris approves USGS 3DEP 1/3 arc-second as an elevation source for
   routing.** Done on 2026-11-26. The approval is recorded in
   [elevation-sources.json](elevation-sources.json), a source list for
   routing alone, and not in `config/topography-source-policy-v2.json`.
   That file's loader accepts only the Copernicus tiles
   (`copernicus-cog-v1`, a surface model on EGM2008), and it is an input of
   the map-platform image and of the offline-map worker's build identity,
   so a change to it would rebuild the image and move the signed worker.
   The list covers the conterminous United States, where the samples
   tested 3DEP. It pins the area, OpenStreetMap's boundary of the country
   with its territorial sea, and
   [a catalog](usgs-3dep-13-tiles-20261126.txt) of the 955 dated tiles
   (364 GB) whose cells touch it; 13 more tiles of the bucket lie wholly in
   Mexico or Canada. Alaska's tiles come from
   radar, and Hawaii and the territories use other height datums; they stay
   on opened Copernicus until someone tests them.
2. **`build_elevation.py` learns the hybrid.** Done:
   `--terrain-sources` downloads the catalog's tiles, checks each against
   its size and ETag, cuts it to the area, and writes 3DEP's posts over the
   opened Copernicus tiles, lifting the Copernicus side at 3DEP's edge (see
   [Build and release](README.md#build-and-release)). The Calexico and El
   Paso cells were built that way on a laptop, each with the tiles around
   it: about 11 minutes a cell, most of it downloading six or seven 3DEP
   tiles. In both, the terrain tile equals the one `sample_elevation.py
   tiles` wrote wherever it keeps data, and the hybrid equals 3DEP at every
   post 3DEP has. The cut matters at El Paso. Its own tile, of 2024, held
   10,271 posts just beyond the boundary, and the tiles west and south-east
   of it held 10.2 and 11.7 million posts of fill for Mexico. With those
   dropped, the difference across 3DEP's edge fell from 1 m at the median,
   3 m at the 90th percentile and 38 m at the most to 0, 1 and 2 m.
   Calexico's figures are with the seam above. One catalog tile, N34W076
   in the Atlantic off North Carolina, has no Copernicus cell and is left
   out.
3. **Every bridge is graded as a bridge.** Done: Valhalla's tagging rules
   call a way a bridge only when `bridge` is `yes` or `1`.
   `build_graph.py --all-bridges` builds with those rules changed in one
   line, so that every value but `no`, `false` and `0` is a bridge (see
   [graph_lua.py](graph_lua.py)). On the Chicago sample the Michigan Avenue
   edge then reads 0% up and 1% down on 3DEP, with a weighted grade of 0.0,
   where it read 12% both ways. The 6%+ share of the Magnificent Mile Road
   route fell from 8% to 4%; what is left is Upper Wacker Drive, a deck that
   OpenStreetMap does not tag as a bridge. All four Chicago routes kept
   their length on 3DEP, the opened-400 graph still made the Road leg 9.5%
   longer, and the ungraded routes have the same lengths with and without
   the rule. Build the ungraded twin with it too, so that the gate compares
   graphs that differ in elevation alone. `build_graph.py` refuses a
   terrain-graded elevation set without the flag.

   A bridge mapped in several pieces is still graded piece by piece, so a
   node over water takes the water's height. El Paso's Santa Fe bridge is
   split at the border, and its 116 m piece reads 3% on 3DEP, from a levee
   at 1,132 m down to the river at 1,128 m; opened Copernicus, which
   flattens the levees, reads 1%. On six bridges in New York (Brooklyn,
   Manhattan, Williamsburg, Queensboro, Pulaski and Roosevelt Island) no
   bridge edge reads 5% or more on either source, and all six routes are
   the ungraded ones. A bridge split in mid-span over a deep gorge should
   read far worse on either source; no leg tests one.
4. **Build the planet and run the gate.** Reading 3DEP adds up to 494 GB of
   downloads to the elevation stage, and MRDEM-30 the reads of 2,338 cells
   from one object.

What a hybrid does not fix: high-rise cores outside its terrain models stay
on Copernicus opened at 400 m. The gate's Singapore, Shanghai, Dubai and
Tokyo legs kept their routes on the 400 m planet, and a survey of 36 more
downtowns found one that did not, Toronto (see
[below](#toronto-a-tower-downtown-the-hybrid-does-not-fix)). Canada has
since got a terrain model of its own (see
[MRDEM-30 for Canada](#mrdem-30-for-canada)). Hill avoidance outside the
United States and Canada stays as weak as the 400 m opening leaves it.

The reports, tile and graph manifests and the scratch scripts were not
copied to the map VPS, because this work was not to touch the hosts. They
are in the sessions' notes folder on Chris's Mac, under
`usgs-3dep-samples-20261126/`.

#### Toronto: a tower downtown the hybrid does not fix

On 2026-11-26 another session routed 58 legs in 36 tower downtowns outside
the United States on the 400 m planet's two gate services, with New York
and Chicago as controls. Its report and scripts are on the map VPS in
`/root/bicino-routing-releases/opened-400-downtown-survey-20261126/`. Of
92 routes in flat cities one breaks the 5% rule: Toronto, Rogers Centre to St Lawrence Market, Everyday
from 2.006 to 2.710 km (+35.1%), leaving Front Street West for Adelaide
Street. Union Station to Yonge-Dundas Square is 2.8% longer on Road, and 22%
of it reads 6% or more. Melbourne's Collins Street (Road +7.5%) and Seoul's
Teheran-ro (Everyday +8.2%) change on real slopes and were not judged; no
other leg is more than 2.9% longer.

Both Toronto legs are now in `elevation-probes.json` as a flat city, so a
planet gate sees them. **A hybrid planet built as approved grades Toronto
with the same opened tiles and would miss the gate on the first leg.**

A city sample shows the same, and that a terrain model repairs it. Toronto's
box was cut from Geofabrik's `ontario-261125.osm.pbf` (1,016,225,213 bytes,
SHA-256 `0edd1904…`, MD5 as published) by `prepare_sample.py`, with Canada's
relation 1428125 merged in; Ontario's boundary is whole in the extract.
Three sample graphs were built from it with `build_graph.py`'s build, none
with `--all-bridges`: ungraded, graded with the cell opened at 400 m by
`build_elevation.py`, and graded with MRDEM-30's terrain model read over
the cell on 2026-11-26 (bilinear, onto the cell's own posts, heights left
in CGVD2013) and written by `sample_elevation.py tiles`.

| Leg, profile | Ungraded | Opened at 400 m | MRDEM-30 terrain |
|---|---|---|---|
| Rogers Centre to St Lawrence Market, Road | 2.006 km | 2.006 km, 20% at 6%+ | 2.006 km, 9% at 6%+ |
| Rogers Centre to St Lawrence Market, Everyday | 2.006 km | **2.710 km (+35.1%)**, other streets | 2.006 km, 9% at 6%+ |
| Union Station to Yonge-Dundas Square, Road | 1.416 km | 1.455 km (+2.8%), other streets | 1.416 km, 0% at 6%+ |
| Union Station to Yonge-Dundas Square, Everyday | 1.455 km | 1.455 km, 16% at 6%+ | 1.455 km, 0% at 6%+ |

The opened sample gives the survey's numbers, 2.006 to 2.710 km on the
first leg and +2.8% on the second, so the sample stands for the planet here
as it does in New York and Chicago. On MRDEM-30 all four routes are the
ungraded ones. 9% of the first leg still reads 6% or more; the terrain model
falls from 89 m at the Rogers Centre to 81 m at Simcoe Street, and which
edges read steep was not looked at. The sample went through the tools by
hand, not through `builder/rehearse.sh`.

The heights below were read on a laptop from four sources: the Copernicus
cell N43W080 built raw and opened at 400 m by `build_elevation.py`, the
3DEP tile the catalog pins for that cell
(`USGS_13_n44w080_20230227.tif`), and Canada's MRDEM-30 terrain model.
Metres, each in its own height datum; the lake shows how far those differ.

| Point | Copernicus raw | Opened at 400 m | USGS tile | MRDEM-30 terrain |
|---|---|---|---|---|
| Rogers Centre, Front Street West | 79 | 71 | 89.9 | 89.0 |
| Front Street at Simcoe | 87 | 65 | 79.8 | 81.3 |
| Union Station | 96 | 75 | 79.8 | 79.7 |
| Front Street at Bay | 82 | 75 | 79.8 | 79.6 |
| St Lawrence Market, Front Street East | 80 | 71 | 78.8 | 76.4 |
| King at Bay | 106 | 77 | 82.7 | 82.8 |
| Adelaide at Bay | 89 | 78 | 85.3 | 85.0 |
| Queen at Bay | 85 | 79 | 87.9 | 89.9 |
| Yonge-Dundas Square | 94 | 89 | 91.9 | 91.9 |
| Lake Ontario off the harbour | 75 | 74 | 75.8 | 75.1 |

- **The opening spreads pits.** In the downtown box (43.635° to 43.66° N,
  79.40° to 79.36° W, 13,195 posts) raw Copernicus has 202 posts below the
  lake's 74 m, the lowest at 53 m. Whether they are excavations open at
  the time of the radar survey or radar errors between the towers was not
  found out. Opened, 2,961 posts (22%) read below the lake. An opening gives a post the highest of
  the lowest heights within 400 m, so where pits lie closer together than
  that, every disk holds one and the ground between them sinks to the
  pits. On the straight line between the first leg's ends the opened tile
  reads 65 to 75 m, median 71 m, and both terrain models a median of 80 m:
  Front Street becomes a trench up to 9 m below the lake, under King,
  Adelaide and Queen Street at 77 to 79 m. This is the opposite of
  Midtown's humps, and a larger radius would spread it further.
- **3DEP holds heights there, and the build drops them on purpose.** The
  tile has a height at every post of the cell and reads Front Street at 79
  to 80 m. The footprint table published beside it
  (`USGS_13_n44w080_20230227.gpkg`) names two New York lidar projects of
  2019 and 2020 for the United States' shore, and for the rest only
  "Photogrammetric mass points and breaklines" or "Unknown", without dates.
  The approval covers lidar terrain inside the United States, and such fill
  exists only in the cells that touch it, so the cut at the border stays.
- **Canada publishes a terrain model that covers it.** MRDEM-30 of Natural
  Resources Canada (Open Government Licence - Canada, record
  `18752265-bda3-498c-a4ba-9dfe68cb98da` on open.canada.ca) is a 30 m
  terrain model of all of Canada: the lidar mosaic (HRDEM) resampled from
  1 m where it exists, and elsewhere Copernicus GLO-30 with a forest and a
  settlement removal model applied. It is one cloud-optimised GeoTIFF of
  83,854,027,098 bytes, last changed 2026-06-24, made to be read in ranges:
  `https://canelevation-dem.s3.ca-central-1.amazonaws.com/mrdem-30/mrdem-30-dtm.tif`,
  in Canada Atlas Lambert (EPSG:3979) with heights in CGVD2013. At the ten
  points it is within 2.4 m of the USGS tile. Its source layer reads 10 in
  downtown Toronto, Montreal, Vancouver, Calgary and Ottawa and 1 in
  Nunavut, northern Quebec, Yukon and on the Minnesota side of the border;
  that was read here as lidar and Copernicus, and the product
  specification, read afterwards, says the same. The part that comes from
  Copernicus carries the Copernicus notice.
- **MRDEM-30 was not an approved source then, and the build could not read
  it.** Chris approved it the next day; the reader, Canada's boundary, the
  seam with 3DEP and other Canadian downtowns are under
  [MRDEM-30 for Canada](#mrdem-30-for-canada).

The readings, the sample's report and manifests and the scripts are in the
sessions' notes folder on Chris's Mac, under
`usgs-3dep-samples-20261126/toronto/`.

### MRDEM-30 for Canada

On 2026-11-27 Chris approved MRDEM-30, Natural Resources Canada's terrain
model, as an elevation source for routing in Canada. The approval is
recorded in [elevation-sources.json](elevation-sources.json) beside 3DEP's,
and `build_elevation.py --terrain-sources` now reads both (see
[Build and release](README.md#build-and-release)). No planet has been built
with either.

- **What it is.** The Medium Resolution Digital Elevation Model of the
  CanElevation Series, under the Open Government Licence - Canada (record
  `18752265-bda3-498c-a4ba-9dfe68cb98da` on open.canada.ca; product
  specification edition 1.2 of 2025-06-20). Its terrain model is the lidar
  mosaic (HRDEM) resampled from 1 m to 30 m where Canada has lidar.
  Elsewhere it is Copernicus GLO-30 with a forest and a settlement removal
  model applied, and that part carries the Copernicus notice. A second
  raster names the source of every pixel: 10 for lidar, 1 for GLO-30, 5 for
  a strip where the two are blended. The specification gives the lidar part
  a root-mean-square error of 1.0 m on open ground and 2.6 m under
  vegetation against surveyed points, and the GLO-30 part 1.6 m and 5.0 m
  against lidar. The lidar dates from 2006 on, with 2018 the median year.
- **Cities are lidar.** In a 3 km box around the centre of 36 Canadian
  cities the source raster reads lidar at every pixel of 32, among them
  Toronto, Montreal, Vancouver, Calgary, Edmonton, Ottawa, Winnipeg, Quebec
  City, Hamilton, Halifax, Victoria, Saskatoon, Regina and St. John's.
  Kelowna reads 95% lidar, Niagara Falls 91% and Windsor 82%, the rest
  being water or the other bank. Iqaluit is GLO-30 throughout.
- **One object, read in parts.** The terrain model is one cloud-optimised
  GeoTIFF of 83,854,027,098 bytes on a 30 m grid in Canada Atlas Lambert
  (EPSG:3979), with heights in CGVD2013 and -32767 for no data. A cell
  reads the pixels under its posts and resamples them bilinearly onto the
  posts. The cells built here read 2,561 to 3,792 by 3,801 to 4,453 pixels,
  39 to 68 MB of them, in 41 to 84 seconds on a laptop, the time of the
  download.
- **Pinned by size and ETag.** There are no dated copies. The source list
  pins the object's size and ETag (`1bf05585…-9997`, last changed
  2026-06-24), a cell asks for both before and after its read, and the
  build stops when either differs. When NRCan replaces the object, someone
  has to look at the new one and pin it; the old one cannot be read again,
  so an earlier build cannot be repeated from the source.
- **Cut to Canada.** MRDEM-30 reaches into the United States along shared
  watersheds, as GLO-30 there. The build keeps its posts inside
  OpenStreetMap's boundary of Canada with its territorial sea (relation
  1428125, version 649). 2,480 cells touch that area and 2,338 of them
  have a Copernicus cell. 95 cells also touch the United States and read
  both sources.

#### The seam between 3DEP and MRDEM-30

The two terrain models meet at the border as they are; nothing is blended
between them. Six border cells were built on a laptop with both sources.
In each, every post is 3DEP's or MRDEM-30's according to the country it
lies in. Between 0 and 1,504 posts of a cell have neither, where 3DEP has
no data just inside the United States; the blend fills them from opened
Copernicus.

The table gives the height on Canada's side minus the height on the United
States' side for every pair of neighbouring posts with one in each country,
in metres (the tiles hold whole metres). The last column is the size of the
same difference between neighbouring posts inside each country, within
eight posts of the border: what the ground itself does over one post there.

| Cell | Border | Pairs | Mean | Median | Size: median, 90th percentile | Inside the US; inside Canada |
|---|---|---|---|---|---|---|
| N49W123 | British Columbia and Washington, on land | 3,457 | -1.8 | -2 | 2, 4 | 0, 2; 0, 3 |
| N49W098 | Manitoba and North Dakota, on land | 3,603 | -0.8 | -1 | 1, 1 | 0, 1; 0, 0 |
| N45W073 | Quebec and Vermont, on land | 3,682 | -0.2 | 0 | 1, 4 | 1, 4; 1, 4 |
| N47W070 | Quebec and Maine, on land | 6,032 | -0.3 | 0 | 1, 2 | 1, 3; 1, 3 |
| N43W080 | Niagara River and Lake Ontario | 3,798 | -0.3 | -1 | 1, 2 | 0, 1; 0, 1 |
| N42W084 | Detroit River and Lake Erie | 1,182 | -3.6 | -4 | 4, 5 | 0, 0; 0, 1 |

- **On land the step is a metre or two in the west and less than a metre in
  the east.** 3DEP's heights are in NAVD 88 and MRDEM-30's in CGVD2013.
  The step is read here as the difference of the two datums, which grows
  toward the Pacific; it was not checked against the geoid models. In
  Quebec the step is lost in the slope of the ground. On the flat border
  of Manitoba every second pair differs by a metre. In British Columbia
  the border crossings read 8 m against 9 m at the Peace Arch, 20 against
  22 on the Pacific Highway, 44 against 45 at Aldergrove and 12 against 13
  at Sumas, where the ground is level on both sides.
- **On the Detroit River and Lake Erie the step is 4 to 5 m, on water.**
  Copernicus holds 170 m for that water, and MRDEM-30 keeps Copernicus's
  value on the Great Lakes, where it has no lidar. 3DEP reads 174 to 175 m,
  which is the lake's level. The step lies in mid-river. A road crosses it
  only on a bridge or in the tunnel, which are graded from their ends when
  the graph is built with `--all-bridges`.
- **Why nothing is blended.** The blend at the terrain's edge lifts the
  Copernicus side by what the two surfaces differ at the edge. Between the
  two terrain models that would carry the water's 4 m onto the lidar
  heights of Windsor's shore and of the islands in the river. A road that
  crosses the land border meets a step of at most 2 m between two posts.
  One datum for both would remove it and needs the geoid models of both
  countries as further inputs; that was not done.

#### Canadian cities through the chain

On 2026-11-27 four cities ran through `builder/rehearse.sh` on a laptop
with `--radius 400 --terrain usgs-3dep-13,nrcan-mrdem-30`, each cut from
Geofabrik's province extract of 2026-11-25 with Canada's relation merged
in. Calgary, Vancouver and Montreal are new in `elevation-probes.json`;
Calgary's and Vancouver's legs are the downtown survey's, where both cities
kept their routes on Copernicus opened at 400 m. Each run built the hybrid
of the city's cell from the raw cells two out, nine opened cells and nine
terrain tiles, built both graphs with `--all-bridges`, and ran the gate
with the source `usgs-3dep-13+nrcan-mrdem-30-over-opened-400`.

| City | Extract | Terrain tiles: both sources, MRDEM-30 alone, 3DEP alone | Read for them | Routes | Longest | Run |
|---|---|---|---|---|---|---|
| Toronto | `ontario-261125`, 1,016,225,213 bytes | 5, 4, 0 | 1.70 GB | 4 | 0.0% | interrupted twice |
| Calgary | `alberta-261125`, 352,799,025 bytes | 0, 9, 0 | 0.50 GB | 4 | 0.0% | 9 min |
| Montreal (report only) | `quebec-261125`, 1,169,186,859 bytes | 5, 3, 1 | 1.92 GB | 4 | +5.3% | 16 min |
| Vancouver (report only) | `british-columbia-261125`, 1,248,798,415 bytes | 4, 4, 1 | 1.61 GB | 4 | 0.0% | 12 min |

- **Toronto meets the gate.** All four routes are the ungraded ones,
  among them Rogers Centre to St Lawrence Market on Everyday, 2.006 km,
  which opened Copernicus alone sends 35.1% further. As on the hand-made
  sample, 9% of that leg reads 6% or more and none of the other.
- **Calgary meets the gate.** All four routes are the ungraded ones and
  none of them reads 6% anywhere.
- **Vancouver keeps its routes.** Three are the ungraded ones and the
  fourth is 0.4% shorter. The peninsula has a ridge: 8% of Waterfront
  Station to Yaletown and 18% of Coal Harbour to English Bay on Road read
  6% or more.
- **Montreal changes one route on a real climb.** The routes from the Old
  Port to McGill climb 54 m, so the city is in the gate as a hilly one
  that is reported and not judged. Gare Centrale to Place des Arts keeps its route
  on both profiles; 12% of it reads 6% or more. Old Port to McGill is 1.1%
  shorter on Road and 5.3% longer on Everyday, 3.164 km for 3.006 km; the
  two Everyday routes read alike, 6% of each at 6% or more. `use_hills`
  changes that leg and not the other. Nobody looked at the two routes on a
  map.

In the three runs that were not interrupted the elevation stage took 7 to
11 minutes, most of it the downloads: up to six 3DEP tiles a city and the
nine MRDEM-30 reads. One of Vancouver's 25 raw cells is open sea and has no
Copernicus cell. The four gates were run again on the same graphs once the
gate had learned to tell detours from swaps (see
[below](#detours-and-swaps-how-a-longer-flat-route-is-judged)): Toronto,
Calgary and Vancouver have neither.

Another session was rehearsing on the same Docker host, and the chain's
container names do not carry the scratch directory (see
[the rehearsal](builder/README.md#rehearse-on-a-city-sample)): its runs
removed this one's elevation container twice in Toronto's first minutes.
The chain resumed from its receipts each time. The four runs above were
then made from a copy of the tools in which the elevation container, the
stage labels and the gate's network and services carry another name;
nothing else in the copy differs.

#### Pits at shorelines

The first planet build with MRDEM-30, on 2026-11-27, stopped in its terrain
stage on cell N50W129: the reader refused heights below -500 m. The raster
holds them. At Holberg Inlet on Vancouver Island (50.647° N, 127.993° W),
which the source raster marks as lidar, the heights fall from the sea's
-1 m to -694.5 m within ten pixels and climb back to the shore. NRCan's
specification says that lidar leaves artifacts on water where the gaps in
its returns were filled. The pit is one of about a hundred in that cell,
and other coasts have them too:

| Cell | Place | Valid pixels below -2 m | -5 m | -10 m | -20 m | Lowest |
|---|---|---|---|---|---|---|
| N50W129 | Holberg Inlet, Vancouver Island | 8,736 | 4,463 | 2,230 | 1,646 | -694.5 m |
| N49W124 | Vancouver | 88,453 | 1,002 | 341 | 11 | -55.9 m |
| N48W124 | Victoria | 18,392 | 8,154 | 2,174 | 10 | -23.3 m |
| N44W064 | Halifax | 1,240 | 1,143 | 994 | 656 | -46.8 m |
| N45W065 | Minas Basin, Bay of Fundy | 523,557 | 221,493 | 208 | 100 | -48.3 m |

- **The rule.** A pixel below -10 m or above 7,000 m cannot be ground. The
  reader drops it with the pixels within four of it, which are the walls of
  the pit, and counts them in the cell's receipt and in the terrain
  manifest (`rejectedPixels`). Their posts have no data, and the hybrid
  fills them from opened Copernicus like any other hole. The raster is
  pinned, so the same pixels come back on every read: stopping on them
  stopped the build for good.
- **Why -10 m.** The Bay of Fundy's flats fall dry at low tide and are real
  ground down to about 9 m under the datum: 221,493 pixels of the Minas
  Basin cell lie between -5 and -10 m, and 208 below. Ground lower than
  that can only be the bottom of an open-pit mine near the sea. It would be
  dropped too and filled from Copernicus.
- **What it leaves.** Pits that stay above -10 m. With the rule, N50W129
  drops 15,295 pixels and its tile's lowest post is -9 m, with 61 posts
  below -5 m beside a sea at -1 m. A spike or a pit inside the range, on
  land, is not found at all.
- **Inland the rule sees only the deepest pits.** A second cell stopped the
  same build, N50W089 in north-western Ontario. Its pits are trenches a few
  pixels wide on Lake Nipigon, which lies at 260 m: lidar again. The ones
  that reach -912 m are dropped, 4,781 pixels with their margins. Others
  bottom out between 17 and 222 m, never come near -10 m, and stay: 47
  pixels more than 20 m under the lake, 3 more than 200 m. They lie on
  water, so they matter where a road runs within a pixel of the shore.
- **Tiles built before the rule are built again.** A receipt names the rule
  its source was read under. MRDEM-30 tiles from before name none and are
  stale; 3DEP has no such rule, and its tiles keep their receipts.
- **A run names every failed cell.** The build reported the first failed
  cell it saw and said nothing of the others. It now builds every other
  cell and ends with the names of all that failed.
- **A read that hangs still costs fifteen minutes.** The first three
  attempts of that build each ended 16.5 to 17.5 minutes after they began,
  however many cells were left. A pool works through its whole queue after
  one cell fails, so they did not end on the bad cell: a cell got no answer
  a minute or two into each attempt, its worker was killed at the 15-minute
  cell deadline, and that broke the pool. The reader then gave an MRDEM-30
  read a limit of a minute without data (GDAL has no transfer timeout
  unless it is given one). It did not help: in the next run two rounds
  again ended with a dead worker, after 18 and 16 minutes, before the third
  built the last two cells. So the hang is not a transfer that GDAL's limit
  sees, and the log did not say what it is.
- **It is not the name lookup, the HEAD request or a small read.** A probe
  on the builder repeated those three steps of a cell 6,000 times each, 20
  at once, beside the blend: no stall, no error, the slowest answer 8
  seconds. The build had lost a worker about once in 500 to 2,300 cells.
  What the probe did not repeat is the read of a cell's whole window over
  one connection. A connection that turns slow without stopping would look
  the same as a hang, and the one-minute limit ends only a transfer under
  1 kB a second. That is a guess until a stack shows it.
- **A cell that hangs now says so.** Twenty seconds before its deadline it
  writes a notice and the stack of its worker, every line under the cell's
  name, which names the call it waits in. The worker still ends at the
  deadline and the round still starts again: this finds the cause, it does
  not remove it.

A check that does not depend on sea level is to compare with the opened
Copernicus surface, which no pit of the lidar is in. Counted on a laptop
after the rule, with `terrain_below_fill.py` from the notes folder:

| Cell | Terrain posts 20 to 50 m below the opened surface | 50 to 100 m | More than 100 m | More than 50 m below a flat opened surface |
|---|---|---|---|---|
| N50W089, Lake Nipigon, boreal forest | 149 | 44 | 24, to 202 m | 65 |
| N50W129, Holberg Inlet, coastal rainforest | 59,990 | 161 | 0 | 0 |
| N49W123, Coast Mountains north of the Fraser | 1,097,794 | 25,350 | 2,452, to 304 m | 6 |

- **Forest.** Real ground lies under the radar's surface by the height of
  the forest: 10 to 20 m for 35,016 posts of the Ontario cell, and 30 to
  50 m for 11,660 posts of the coastal one, up to 81 m.
- **Steep ground.** In the mountain cell correct lidar terrain lies up to
  304 m below the opened surface, because Copernicus is wrong on steep
  slopes. A check that dropped every terrain post far below the opened
  surface would put those errors back in place of the lidar, at any limit
  that still catches a pit.
- **Flat water.** The pits lie where the opened surface is flat: the
  heights of the seven by seven posts around a post differ by 2 m at most.
  Counted there, the Ontario cell keeps 65 of its 68 posts more than 50 m
  down, the mountain cell 6 of 27,802 and the forest cell none.

So a check would have to drop terrain far below a flat opened surface, not
far below any. It would change the blend for every cell and both terrain
sources. It is not in the build and is Chris's to decide; the same script
counts the posts on a builder's tiles, both ways.

The four rehearsals above were built before the rule. Vancouver's cell then
held 341 pixels below -10 m, and its routes were the ungraded ones.
Vancouver was rehearsed again with the rule, on the map-platform image the
builder pulls: its eight MRDEM-30 cells dropped 104,666 pixels, the lowest
at -279 m, the gate was met, and the four routes came out as before.

#### What is not known

- No builder has read MRDEM-30. The 2,338 reads go to one object in
  `ca-central-1`; how long they take from the builder's region, and whether
  20 workers reading it at once are slowed down, is not known.
- Nothing was built north of 53° N. The cells there are narrow in metres,
  and MRDEM-30 is GLO-30 over most of the north.
- A cell that reads MRDEM-30 alone now keeps the 15-minute cell deadline
  in place of the hour a 3DEP download gets. That was changed after the
  runs above and is covered by a unit test only.
- The samples cover four cities, all of them lidar. Roads along the Great
  Lakes' shores, where MRDEM-30's water lies up to 4 m under the lidar land
  beside it, were not looked at, and no sample lies where MRDEM-30 is
  GLO-30.
- The licence asks for its attribution statement in a product that uses
  the data, and the route API's `attribution` names OpenStreetMap alone.
  Answers from a graded graph now carry the elevation credits as
  `elevationAttribution` (see
  [bicycle routes](../../docs/bicycle-routes.md)); they are taken from
  `elevation-sources.json`.

The border cells' receipts, the seam's figures, the four runs' results,
gate reports, manifests and logs and the scratch scripts are in the
sessions' notes folder on Chris's Mac, under `mrdem-canada-20261127/`.

### Detours and swaps: how a longer flat route is judged

Until 2026-11-27 the gate missed whenever a flat route was more than 5%
longer on the graded graph. A survey that day showed that the rule also
catches routes that no phantom hill pushed anywhere. `compare_elevation.py
summary` now splits a flat route that is more than 5% longer by how its
direct route, the ungraded one, reads on the graded graph:

- **Detour.** More than 5% of the direct route's length is on 6%+ grades:
  the source reads hills on flat ground and the router went around them.
  Any detour misses the gate. A direct route whose grades could not be read
  counts as steep.
- **Swap.** The direct route does not read steep. Swaps are listed under
  the table. They miss the gate when one is more than 15% longer, or when
  there is more than one and they are more than 3% of the flat routes.

The survey used the two gate services of the planet opened at 400 m
(archive `33ec2c77…`) before their builder was deleted. It routed eight
generated legs of 1.7 to 2.4 km around the centre of each of 252 tower
downtowns, on Road and Everyday: 1,969 legs routed, 3,938 routes. The
probes, both graphs' route shapes and the analysis are on the map VPS in
`/root/bicino-routing-releases/opened-400-downtown-survey-wide-20261127/`.

- **Longer routes are about as common as shorter ones.** In the 165 centres
  labelled flat (2,572 routes) 90% of the routes were the same on both
  graphs, and the mean length change was +0.04%. 29 routes were more than 5%
  longer and 20 were more than 5% shorter.
- **19 of the 29 are swaps.** Their direct routes read 6%+ on 0% to 4.7% of
  their length. Four were compared edge by edge: along both alternatives
  the two graphs differ only in grade attributes, on 2 to 16 edges of a
  route. On the graded graph the direct route is still the faster one for
  17 of the 19,
  and 14 stay longer with `use_hills` 1.0. The profile costs the two routes
  about the same, a main road against quieter streets, and the small change
  tips it. Examples are Fukuoka (+8.1%, 0% steep), Gurgaon (+26.8%, 0%),
  Jakarta (+12.3%, 2%) and Berlin Alexanderplatz (+9.1%, 4%).
- **The other 10 read steep, and 9 of those are in centres with real
  slopes** that the survey wrongly labelled flat: Oslo, Belgrade, Busan,
  Calgary and Melbourne Southbank. The tenth is the Chicago control (+9.2%,
  12% steep), which the gate already knew.
- **Generated legs are no substitute for the gate's own.** They found
  neither known failure in New York Midtown (longest +2.5%) nor Toronto
  (0.0%). New York's direct routes still read 6%+ on a median 16% of their
  length, and Toronto's on 8%.

The limits come from these figures. The survey's swaps read at most 4.7%
steep and the gate's known detours 12% to 28%, so the split is at 5%, the
flat median target applied to one route. The survey's swap rate was 0.74% of
flat routes, and the allowance is about four times that. Two of the 19
swaps were more than 15% longer, 0.08% of the flat routes, so a swap that
large is rare enough for a person to look at before a graph ships.

Past reports, judged again:

| Report | Flat routes more than 5% longer (6%+ share of the direct route) | Old rule | New rule |
|---|---|---|---|
| Planet opened at 200 m | New York, Midtown to Brooklyn, Everyday +5.9% (12%) | missed | missed: 1 detour |
| Planet opened at 400 m | New York, Port Authority to the United Nations, Road +28.2% (28%); Chicago, Magnificent Mile to the South Loop, Road +9.5% (13%) | missed | missed: 2 detours |
| Radius samples, 200 m | New York, Midtown to Brooklyn, Everyday +5.9% (12%) | missed | missed: 1 detour |
| Radius samples, 300 m | New York, Midtown to Brooklyn, Everyday +5.9% (3%) | missed | met: 1 swap in 38 flat routes |
| Radius samples, 400 m | none | met | met |

Toronto's Rogers Centre to St Lawrence Market leg (+35.1%, 20% steep) is a
detour too. The 300 m samples now meet the targets, which fits what they
showed at the time: the sample's ungraded Road route already took 7th
Avenue where the planet's took 5th Avenue or Broadway, so these avenues
cost about the same.
That does not make 300 m a candidate. No planet was built at 300 m, and
at 400 m the planet still has detours in New York, Chicago and Toronto.

The rule has two known limits. A street can read steep and keep its route:
Toronto's Union Station to Yonge-Dundas Square leg is 2.8% longer with 22%
of it on 6%+ grades, and no target catches it. And a real detour whose
direct route reads steep on 5% or less of its length, such as one false
ramp on a few edges, passes as a swap when it is alone and at most 15%
longer, so read the list under the table.

### Tower-city samples

On 2026-11-26 the gate's seven high-rise cores were built as city samples
for the first time, to see whether a sample predicts the planet gate there.
Each was one run of `builder/rehearse.sh --city CITY --radius 400` on a
laptop: the city's box cut from its Geofabrik extract (files dated
2026-11-24 or 2026-11-25), the Copernicus cells around it opened at 400 m by
the production code path, an ungraded and a graded sample graph, and the gate
on that city. The planet rows are those of the 400 m planet's gate log (see
[USGS 3DEP](#usgs-3dep-for-the-united-states-on-city-samples)).

| City | Extract (SHA-256 prefix) | Sample: routes, longest, median 6%+ share | Planet gate | Sample run |
|---|---|---|---|---|
| Shanghai | `asia/china/shanghai` (`58bf1ece308b`) | 4, 0.0%, 0% | 4, 0.0%, 0% | 3 min |
| Hong Kong (report only) | `asia/china/hong-kong` (`0fa7e9c37b4a`) | 4, 0.0%, 6%; `use_hills` 0 of 2 | 4, 0.0%, 6%; 0 of 2 | 3 min |
| Singapore | `asia/malaysia-singapore-brunei` (`31b9cde91db4`) | 4, 0.0%, 2% | 4, 0.0%, 2% | 5 min |
| Dubai | `asia/gcc-states` (`8b0ac30242ee`) | 6, 0.0%, 0% | 6, 0.0%, 0% | 6 min |
| New York | `north-america/us/new-york` (`0537ef31d952`) | 6, **+28.2%**, 9% | 6, **+28.2%**, 9% | 9 min |
| Chicago | `north-america/us/illinois` (`b5fe99c6154b`) | 4, **+9.5%**, 7% | 4, **+9.5%**, 7% | 7 min |
| São Paulo (report only) | `south-america/brazil/sudeste` (`13205c5a3d00`) | 4, 0.0%, 15%; `use_hills` 1 of 2 | 4, 0.0%, 15%; 1 of 2 | 11 min |

- **All seven rows equal the planet's, in every column of the gate's
  table.** The two legs the planet missed are the two the samples miss:
  Port Authority to the United Nations in New York, Road from 2.09 to
  2.68 km (+28.2%), and the Magnificent Mile to the South Loop in Chicago,
  Road from 2.71 to 2.97 km (+9.5%). `compare_elevation.py summary` over the
  seven samples' reports reads "opened-400: misses: a flat leg is +28.2%
  longer", word for word the planet gate's. The samples took 44 minutes
  together; the planet build took about 7.5 hours to reach the same answer.
- **Only with the country relation.** The first runs used each extract's
  boundaries as they were. Chicago's worst route was then 1.5% longer, not
  9.5%, and São Paulo had a Road leg 6.8% longer that the planet lacks.
  New York still showed its +28.2%, with an Everyday change of +12.5% that
  the planet does not have. A box two and a half times as wide and three
  times as tall changed nothing in Chicago. With the complete relation of
  the United States, China and Brazil merged in (see
  [A sample needs the country relation](#a-sample-needs-the-country-relation)),
  every row matched. `prepare_sample.py` now does that for a city that
  lists the relation as `adminRelations`. Singapore's and Dubai's extracts
  hold their whole country.
- **State boundaries.** Illinois lacks five of the 349 ways of its state
  boundary in its extract, and New York State one. Without them Valhalla
  builds no admin polygon and the build stops, which is how the first
  Chicago run failed. Both cities list the ways as `adminWays`.
- **A sample run is mostly the download.** Geofabrik served 1 to 1.5 MB/s
  that day. With the extract on disk a city takes 2 to 3 minutes.
- **Judge all cities together.** One city's `summary` applies the pooled
  targets to that city alone: New York by itself also misses "flat median
  6%+ share" with 9%, which the pooled flat cities meet.

So an elevation method should pass the tower-city samples before a planet
is built with it. The 400 m opening would not have: the samples that chose
it on the morning of 2026-11-26 held only New York's first leg, which does
not change at 400 m. Copenhagen, Paris, London, Munich and Tokyo are still
planet-only, and Amsterdam, Berlin and Stuttgart do not list their country's
relation yet. Each run's result file, stage logs and gate report are in the
sessions' notes folder on Chris's Mac, in
`planet-builder-rehearsal-evidence-20261126.tgz`; the map VPS could not be
reached that day.

### Switching elevation off in tower zones

On 2026-11-27 another way to get past the towers was tried on city samples:
keep the 200 m opening, which keeps the hills, and write no data into the
tiles where tall buildings dominate, so that Valhalla grades those streets
as the graph without elevation does. [tower_mask.py](tower_mask.py) is that
step. It is a sample tool: its manifests record `bounds`, so `build_graph.py`
takes its tiles only for a `--sample` build.

**On these samples the masked tiles meet every gate target: all 14 routes of
the seven tower-city legs are the ungraded ones, and the hills keep 11% more
climb than at 400 m. They are not ready for a planet build, because a tower
zone on a real slope becomes a flat corridor; Wellington shows it** (see the
recommendation below). Nothing in production or development changed.

Eight cities were built four times each from the same box: ungraded, opened
at 400 m, opened at 200 m, and opened at 200 m with the mask. The boxes are
those of the earlier samples, cut by `prepare_sample.py` with the country
relation where the city lists one, from Geofabrik extracts of 2026-11-24
(Toronto's of 2026-11-25). The tiles were opened by `build_elevation.py
--opening-radius R --raw RAW --bounds ...`. The opened-400 sample rows equal
the 400 m planet's: New York +28.2%, Chicago +9.5%, Toronto +35.1% and +2.8%.

#### What Valhalla does with a post without data

Valhalla 3.9.2, the pinned image, was read and then tested. In its source,
the height of a point is the bilinear mean of the four posts around it,
leaving out those without data (`skadi/sample.cc`), an edge is sampled every
60 m, and a section with a sample without data gets the grade 0
(`skadi/util.cc`, `weighted_grade`). Bicycle costing reads only an edge's
weighted grade.

The test was a Chicago sample graded with a synthetic tile: a plane that
rises 4% to the east and 4% to the north, once whole and once with a
rectangle of no data over the Loop (4,745 posts). On a plane every street
has a known grade, so anything steeper is an artefact. 8,743 edge traversals
were read back from both graphs and from the ungraded one with
`/trace_attributes`:

| Where the edge lies | Edges read | On the graph with the hole |
|---|---|---|
| Inside the hole | 1,542 | Every one reads 0% up, 0% down and a weighted grade of 0, bridges and tunnels too |
| Outside | 6,943 | Every one reads what it reads on the whole plane |
| Across the boundary, streets | 225 | No cliff: the steepest section is 5%, against 7% on the whole plane. 15 traversals of edges up to 127 m long read 1 point steeper than on the plane |
| Across the boundary, bridges, tunnels and a ferry | 33 | 14 read a weighted grade of 3.3 and a steepest section of 3%, uphill out of the hole and downhill into it; 12 of them read something else on the plane |

- **A bridge, tunnel or ferry with one end in the hole is the one artefact.**
  Valhalla grades these from the heights of their two ends, takes the end
  without data as −32,768 m, and then clamps such edges to 3%. So the edge
  reads as a gentle slope, never as a cliff. On the masked sample graphs of
  this section, 0 such edges were found around New York's, Toronto's and
  Wellington's legs, 4 around Chicago's (0.34 km; 3 of them read 3%) and 2
  around San Francisco's (neither reads 3%).
- **`/height` answers `null` for such a point.** `compare_elevation.py`
  leaves those samples out of a route's climb. The backend never asks
  Valhalla for heights; its route profiles come from its own elevation
  providers.

#### The mask

- **Source.** GHS-BUILT-H R2023A of the European Commission's Joint
  Research Centre: the average net building height (ANBH) of 2018 on a
  3 arc-second grid in WGS 84, made from AW3D30, SRTM30 and Sentinel-2. Its
  pixel edges lie half an arc-second off whole arc-seconds, so every grid
  cell holds exactly three by three posts. A tile's edges lie 28.5
  arc-seconds west and 358.5 north of whole degrees, so a cell on a
  10-degree line needs two tiles; Stuttgart's N48E009 does. The tool
  refuses a cell whose posts or margin no file covers. It is published as
  10-degree tiles (up to about 80 MB each) and as one 5.5 GB archive under
  `https://jeodpp.jrc.ec.europa.eu/ftp/jrc-opendata/GHSL/GHS_BUILT_H_GLOBE_R2023A/GHS_BUILT_H_ANBH_E2018_GLOBE_R2023A_4326_3ss/V1-0/`.
- **Licence.** CC BY 4.0, © European Union (the `copyright.txt` beside the
  data): reuse is allowed with credit and a note of what was changed. It is
  not an approved input of any build. Using it for a planet needs Chris's
  approval and a place for the credit.
- **OpenStreetMap heights were not used.** A rule on them would mask by
  how well a city is mapped. Of the building ways in the eight boxes, 98%
  carry `height` or `building:levels` in New York and 85% in San
  Francisco, but 49% in Chicago, 19% in Toronto and 7% in Wellington
  (Lisbon and Stuttgart 29%, Zurich 26%).
- **Rule.** A post's building height is that of its grid cell. A post is in
  a tower zone when the mean of those heights over an ellipse of 150 m is
  30 m or more, and so is every post within 200 m of such a post. The mean
  leaves a single tower among low roofs alone; the margin covers the slope
  that the plateau's edge left in the opened tiles.
- **Why 30 m and 200 m.** Around each city's legs every edge of a grid of
  routes was read from the 200 m graph (66 to 192 km of streets a city),
  and each rule was scored by how much of the length that reads 6% or more
  it switches off. That steepness is phantom in the three tower cities and
  real in the five hilly ones:

  | Threshold, mean, margin | New York | Chicago | Toronto | Lisbon | San Francisco | Zurich | Wellington | Stuttgart |
  |---|---|---|---|---|---|---|---|---|
  | 25 m, 150 m, 200 m | 75% | 96% | 98% | 12% | 17% | 1% | 23% | 2% |
  | **30 m, 150 m, 200 m** | **62%** | **95%** | **98%** | **1%** | **9%** | **0%** | **12%** | **0%** |
  | 30 m, 150 m, 100 m | 48% | 92% | 94% | 1% | 7% | 0% | 7% | 0% |
  | 35 m, 150 m, 200 m | 35% | 94% | 93% | 0% | 7% | 0% | 5% | 0% |

  At 30 m and 200 m the direct routes of all seven tower-city legs lose
  their steep sections (at most 3% of a route is left, on Midtown to
  Brooklyn, which reads 2 to 4% at 400 m too). A margin of 100 m leaves 9% of
  Port Authority to the United Nations steep. At 25 m the whole of
  Wellington's CBD to Kelburn leg is masked; at 30 m, 38% of it. In New
  York the rule covers 89% of the length that reads 10% or more; the rest
  of the steep length lies among lower buildings.
- **What it masks.** Share of each city's box, and places checked by name:

  | City | Masked | Inside | Outside |
  |---|---|---|---|
  | New York | 20.4 of 211 km² (9.7%) | Times Square, 5th Avenue at 42nd Street, Port Authority, United Nations, Wall Street, City Hall, Upper East Side, Downtown Brooklyn | Central Park, Greenwich Village, Park Slope, Williamsburg |
  | Chicago | 11.0 of 65 km² (17.0%) | The Loop, Magnificent Mile, Union Station, South Loop, West Loop | Lincoln Park, Pilsen |
  | Toronto | 8.0 of 76 km² (10.5%) | Union Station, Rogers Centre, St Lawrence Market, Yonge-Dundas Square, King at Bay | Kensington Market, the Annex, Cabbagetown |
  | Lisbon | 2.4 of 197 km² (1.2%) | Saldanha | Baixa, Graça, Castelo, Estrela, Campo de Ourique, Amoreiras |
  | San Francisco | 4.8 of 204 km² (2.4%) | Financial District, Ferry Building, SoMa | Nob Hill, Russian Hill, Pacific Heights, Twin Peaks, Castro, the Wiggle |
  | Zurich | 0 of 181 km² | – | Hauptbahnhof, Hardbrücke, Fluntern, Oerlikon, Hönggerberg |
  | Wellington | 4.4 of 182 km² (2.4%) | Lambton Quay, The Terrace, Kelburn | Te Aro, Mount Victoria, Hataitai, the railway station, Brooklyn |
  | Stuttgart | 0 of 245 km² | – | Hauptbahnhof, Schlossplatz, Degerloch |

- **The grid overstates heights on a steep slope.** It reads 26 m at the
  houses of Kelburn and 27 to 31 m at Victoria University, on the hillside
  above Wellington's towers (44 to 48 m on Lambton Quay and The Terrace),
  and 3 m in the Botanic Garden beside them. That is why Kelburn is masked.
- **Cost.** The step took 1.5 s a cell on a laptop. The tile sets the
  graphs were built from were written before the tool checked its files;
  the reviewed tool writes the same eight sets, byte for byte.

#### Routes

`compare_elevation.py run` routed every leg of the eight cities against the
four services, and `summary` judged the reports together. The flat columns
cover the 14 routes of New York, Chicago and Toronto; the hilly ones the 17
legs of Lisbon, San Francisco, Zurich, Wellington and Stuttgart.

| Source | Flat routes: median length change | Longest | Routes over 5% longer | Median 6%+ share | 6%+ share of the direct routes: median, most | Hilly legs `use_hills` changes | Median 6%+ share saved | Targets |
|---|---|---|---|---|---|---|---|---|
| Opened at 400 m | 0.0% | +35.1% | 3, all detours | 9% | 13%, 28% | 12 of 17 | 2 pts | missed |
| Opened at 200 m | +2.3% | +62.0% | 5, all detours | 16% | 27%, 59% | 12 of 17 | 5 pts | missed |
| **Opened at 200 m, tower zones masked** | **0.0%** | **0.0%** | **0** | **0%** | **0%, 3%** | **11 of 17** | **6 pts** | **met** |

"Direct routes" are the ungraded routes measured on the graded graph: how
steep the source thinks the streets are that a rider would take. Every
longer flat route here is a detour in the sense of
[Detours and swaps](#detours-and-swaps-how-a-longer-flat-route-is-judged):
its direct route reads 6% or more on 12% to 59% of its length. None is a
swap, and the verdicts are the same under that rule and under the one
before it. No route or grade lookup failed, the ungraded graphs gave the
same route for both `use_hills` values on all 17 hilly legs, and the
verdicts are the same with any one source as `--referee`.

| Leg, profile | Ungraded | Opened at 400 m | Opened at 200 m | 200 m, masked |
|---|---|---|---|---|
| New York, Midtown to Brooklyn, Road | 9.01 km | 0.0% | +4.3% | 0.0% |
| New York, Midtown to Brooklyn, Everyday | 8.87 km | 0.0% | +5.9% | 0.0% |
| New York, Port Authority to the United Nations, Road | 2.09 km | **+28.2%** | **+62.0%** | 0.0% |
| New York, Port Authority to the United Nations, Everyday | 2.68 km | 0.0% | **+29.6%** | 0.0% |
| New York, City Hall to Bowling Green, both | 1.21 km | 0.0% | 0.0% | 0.0% |
| Chicago, Union Station to Michigan Avenue, Road | 2.56 km | 0.0% | −0.5% | 0.0% |
| Chicago, Union Station to Michigan Avenue, Everyday | 2.56 km | 0.0% | **+29.8%** | 0.0% |
| Chicago, Magnificent Mile to the South Loop, Road | 2.71 km | **+9.5%** | +1.9% | 0.0% |
| Chicago, Magnificent Mile to the South Loop, Everyday | 2.97 km | 0.0% | −7.0% | 0.0% |
| Toronto, Rogers Centre to St Lawrence Market, Road | 2.01 km | 0.0% | 0.0% | 0.0% |
| Toronto, Rogers Centre to St Lawrence Market, Everyday | 2.01 km | **+35.1%** | **+35.1%** | 0.0% |
| Toronto, Union Station to Yonge-Dundas Square, Road | 1.42 km | +2.8% | +2.8% | 0.0% |
| Toronto, Union Station to Yonge-Dundas Square, Everyday | 1.46 km | 0.0% | 0.0% | 0.0% |

- **Every tower-city route is the ungraded route again**, shape for shape.
  City Hall to Bowling Green shows why length alone is a poor judge: its
  route never moved, but 36% of it read 6% or more at 200 m and 13% at
  400 m. Masked, it reads 0%.
- **Around the legs the phantom steepness is gone, not only on them.** Of
  the streets read around New York's legs, 9.5 of 164 km had a section of
  6% or more on the 200 m graph and 3.5 km have one on the masked graph;
  around Chicago's, 5.3 of 98 km became 0.3 km; around Toronto's, 1.8 of
  66 km became none.
- **Lisbon, Zurich and Stuttgart are untouched.** Every route and every
  figure of theirs equals the 200 m graph's.
- **San Francisco keeps its routes.** All eight are within 2 m of the
  200 m graph's lengths, and `use_hills` changes the same two legs. The masked Financial
  District takes the lower end of Market Street out of the legs from the
  Ferry Building.
- **Wellington is worse than at 200 m.** `use_hills` changes one leg of
  four where it changed two, and the Everyday leg from the railway station
  to Hataitai is 6.62 km (+42.5%), where the 200 m graph gives 5.53 km
  (+19.1%) and the 400 m graph the direct 4.64 km. Its Road leg is 19.1%
  longer where the 200 m graph kept it. The longer route buys nothing:
  judged on the 200 m heights it climbs 175 m with 21% of its length on
  6%+ grades, against 158 m and 20% for the 200 m graph's route. From the
  CBD to Kelburn the masked graph gives one route for both `use_hills`
  values, and reads it as flat with no climb, where the 200 m tiles see
  97 m. The gate's targets do not judge any of this: Wellington is a hilly
  city, where only the count of changed legs and the pooled 6%+ share
  count.

#### Climb

Climb along the ungraded Everyday route of each hilly leg, from each tile
set's heights every 20 m, counting a rise once it reaches 3 m. For the
masked tiles only stretches with heights count, which is the climb Valhalla
still grades:

| Leg | Opened at 400 m | Opened at 200 m | 200 m, masked | Route without data |
|---|---|---|---|---|
| Lisbon, Cais do Sodré to Graça | 59 m | 99 m | 99 m | 0% |
| San Francisco, North Beach to Pacific Heights (Russian Hill) | 53 m | 92 m | 87 m | 8% |
| Wellington, railway station to Hataitai (Mount Victoria) | 73 m | 173 m | 172 m | 22% |
| Wellington, CBD to Kelburn | 82 m | 93 m | 79 m | 38% |
| Wellington, Thorndon to Karori | 170 m | 185 m | 102 m | 41% |
| San Francisco, Ferry Building to Castro | 62 m | 62 m | 38 m | 50% |
| All 17 hilly legs | 1,723 m | 2,070 m | 1,919 m | – |

The 400 m tiles report 17% less climb than the 200 m tiles, as on
2026-11-26. The masked tiles keep 93% of the 200 m climb, 11% more than
400 m, and 95% or more of it on the three hills the 400 m opening
flattened most. What they lose is in Wellington's masked hillside and on
Market Street.

#### Toronto's pits

The mask also covers the pits. In the downtown box of
[Toronto](#toronto-a-tower-downtown-the-hybrid-does-not-fix) (13,195 posts)
the 200 m tiles read 1,136 posts below the lake's 74 m, against 2,961 at
400 m and 202 raw: a smaller ellipse spreads the pits less. 891 of the
1,136 lie in the mask. Of the 245 outside, 143 are water or shore and 102
are land that the terrain model reads at 77 to 83 m and the tiles at 63 to
73 m. Measured against MRDEM-30, 1,844 posts read 5 m or more too low and
1,659 of them (90%) are masked; the rest lie west of the Rogers Centre and
east of the St Lawrence Market, outside the tower zone. Front Street is
masked from end to end, and no street read around the two legs keeps a
section of 6% or more. The pits need no rule of their own for these legs.
The ones outside the mask were not routed over.

#### Recommendation

**Do not build a planet with this mask as it is. Take the idea further.**

- **It does what it was meant to do.** On these samples 200 m with the mask
  meets every gate target, which neither radius does alone, and it keeps
  Lisbon's Graça at 99 m of climb against 59 m at 400 m, Russian Hill at
  87 m against 53 m and Mount Victoria at 172 m against 73 m.
- **A tower zone on a slope is the open problem.** Switching elevation off
  is right where the ground is flat and wrong where it climbs: the graph
  then prefers the masked streets because it cannot see their slope.
  Wellington's CBD is the one case in these samples. Hong Kong's Central
  and São Paulo's Avenida Paulista, both in the gate as report-only, were
  not run and are likely to be the same, and so is the hillside behind any
  tower core where the grid overstates heights.
- **Two ways to close it.** Fill a tower zone with a smooth surface spanned
  from the heights around it, instead of no data: the towers go and a
  slope across the zone stays, and the 3% on bridges goes too. That one
  was tested next (see
  [A membrane in place of no data](#a-membrane-in-place-of-no-data)). Or
  leave elevation on where the ground under the zone slopes; the
  broad slope of the 200 m tiles inside the masks does not separate the
  cases cleanly (Wellington's median is 6.8% over 300 m, but the plateaus
  of Chicago and New York reach 6 to 8% at their edges).
- **The rule was chosen on the cities it was judged on.** Three tower
  cities picked the threshold. Before a planet build, run the rule on the
  gate's other sample cities: Singapore, Shanghai, Dubai, Hong Kong and São
  Paulo for the towers, and Buenos Aires, Amsterdam, Houston and Berlin to
  see that it leaves low cities alone.
- **A planet build would also need:** Chris's approval of GHS-BUILT-H as an
  input and its credit; the step inside `build_elevation.py`, reading the
  5.5 GB grid per cell and recording it in the receipts; and a look at the
  grid's date. It describes 2018, and Copernicus was flown from 2011 to
  2015, so the grid should hold every tower the tiles hold.

The reports, summaries, tile and graph manifests, the mask pictures and the
scratch scripts are on the map VPS in
`/root/bicino-routing-releases/tower-mask-samples-20261127/`.

### A membrane in place of no data

On 2026-11-27 the first remedy was tried on the same eight samples.
`tower_mask.py --fill membrane` keeps the tower zones of the rule above but
gives their posts a surface instead of no data: the solution of Laplace's
equation with the heights around the zone held fixed, a membrane stretched
over the zone's edge. A slope across the zone stays, a plateau or a pit in
it goes, and the surface meets the heights outside without a step.
Distances are in metres: a neighbour east or west is closer than one north
or south by the cosine of the latitude and weighs more by its square. Posts
without data take no part. The membrane took 1 to 2 s a city on a laptop.

**At a threshold of 25 m the membrane meets every gate target on these
samples, puts every tower-city route back on the ungraded route or a
shorter one, and keeps Wellington's routes. No variant so far did all
three. It reads some hills lower than the 200 m tiles (Kelburn at half its
height), and the threshold was picked on the samples it was judged on.**
Nothing in production or development changed.

Three thresholds were tried, all with a mean over 150 m and a margin of
200 m: 30 m (the no-data rule's), 25 m and 20 m. They cover 25, 52 and
157 km² of New York's two sample cells, 15, 31 and 67 km² of Toronto's
cell and 4, 10 and 24 km² of Wellington's. At 25 m the zone also covers
Nob Hill and Russian Hill in San Francisco and Te Aro and the railway
station in Wellington; Lisbon's old town, Pacific Heights, Twin Peaks,
Mount Victoria and the centres of Zurich and Stuttgart stay outside it.

#### Against the terrain models

Inside the zones, each tile set was compared with a bare-earth terrain
model: 3DEP for New York, Chicago and San Francisco, MRDEM-30 for Toronto,
and LINZ's lidar DEM for Wellington (read at 8 m as in
[Regional terrain models](#regional-terrain-models)). All variants are
judged on the same posts, the 20 m zone, after the median difference
outside the zones is taken off as a datum offset. "Phantom" is the share of
posts that read a slope of 6% or more over 60 m where the terrain model
reads less than 3%; "lost" the share where it reads 6% or more and the
tiles less than 3%.

| City (terrain 6%+) | Tiles | Within 3 m | Phantom 6%+ | Lost 6%+ |
|---|---|---|---|---|
| New York (6%) | opened 400 m | 64% | 5.5% | 3.2% |
| | opened 200 m | 61% | 11.3% | 2.5% |
| | membrane 30 m | 66% | 6.5% | 2.5% |
| | **membrane 25 m** | **73%** | **4.1%** | **3.1%** |
| | membrane 20 m | 67% | 1.1% | 4.0% |
| Chicago (11%) | opened 200 m | 72% | 8.9% | 7.6% |
| | **membrane 25 m** | **85%** | **0.3%** | **10.4%** |
| Toronto (7%) | opened 200 m | 80% | 6.6% | 3.7% |
| | **membrane 25 m** | **89%** | **0.9%** | **5.1%** |
| San Francisco (47%) | opened 200 m | 60% | 5.2% | 11.2% |
| | **membrane 25 m** | **46%** | **1.8%** | **9.0%** |
| | membrane 20 m | 37% | 0.8% | 13.5% |
| Wellington (76%) | opened 400 m | 34% | 1.2% | 31.5% |
| | opened 200 m | 39% | 1.4% | 18.3% |
| | **membrane 25 m** | **28%** | **3.4%** | **13.4%** |

- **The membrane is only as good as the heights around the zone.** At
  30 m the edge of Midtown's zone runs through mid-rise blocks that the
  200 m opening leaves standing: of its 726 edge posts, 30% lie 10 m or
  more above 3DEP, and 81 stand on the river. The membrane spans those,
  and 42nd Street reads a crest of 57 m where 3DEP reads 19 to 21 m, with 18% of
  Port Authority to the United Nations on 6%+ grades. At 25 m the edge
  lies further out on lower ground, and the street reads no 6%+ section.
- **Where the ground is flat it fits the terrain model better than any
  opening.** In Chicago and Toronto 85% to 89% of the zone's posts lie
  within 3 m of it. Front Street reads 80 m near Simcoe Street and 76 m at
  the St Lawrence Market, as MRDEM-30 does (81 and 76 m).
- **On slopes it is smoother than the ground.** A membrane has no crest or
  hollow of its own, so it keeps a slope across a zone but not the shape
  of the hill under it. In Wellington it loses less steep ground than
  either opening; in San Francisco fewer of its posts lie within 3 m of
  3DEP than of the 200 m tiles' (46% against 60%).

#### Routes

The six graded tile sets were served together and judged in one report, so
hill avoidance is judged on the mean of all six. With any one of them as
`--referee` the 25 m membrane still meets every target. The 20 m membrane
does not with the 25 m heights as referee: avoiding hills then does not
lower the 6%+ share.

| Source | Flat routes: longest | Detours, swaps | 6%+ share of the direct routes: median, most | Hilly legs `use_hills` changes | Climb on the 17 hilly routes | Targets |
|---|---|---|---|---|---|---|
| Opened at 400 m | +35.1% | 3, 0 | 13%, 28% | 12 of 17 | 1,723 m | missed |
| Opened at 200 m | +62.0% | 5, 0 | 27%, 59% | 12 of 17 | 2,070 m | missed |
| 200 m, no data in zones (30 m) | 0.0% | 0, 0 | 0%, 3% | 11 of 17 | 1,919 m | met |
| 200 m, membrane at 30 m | +35.1% | 0, 1 | 0%, 18% | 14 of 17 | 2,050 m | missed: one swap |
| **200 m, membrane at 25 m** | **0.0%** | **0, 0** | **0%, 7%** | **14 of 17** | **2,017 m** | **met** |
| 200 m, membrane at 20 m | 0.0% | 0, 0 | 0%, 0% | 12 of 17 | 1,915 m | met |

Climb is along the ungraded Everyday routes, from each tile set's heights
every 20 m; for the no-data tiles it counts only the stretches with
heights.

- **The tower cities.** At 25 m, 13 of the 14 flat routes are the ungraded
  ones; the 14th, Port Authority to the United Nations on Everyday, is
  11.1% shorter. Their direct routes read 6% or more on at most 7% of
  their length (Midtown to Brooklyn on Road), against 59% at 200 m.
- **Toronto's Everyday leg is a near tie.** At 30 m the membrane reads
  Front Street as MRDEM-30 does, gently down to the east, and the
  Everyday route still takes Adelaide Street, 35.1% longer. The direct
  route reads no 6%+ grade, so the gate calls it a swap, and a swap more
  than 15% longer misses. Costed with the backend's Everyday body, the
  two routes are 0.3% apart on the ungraded graph (1,054.9 against
  1,057.7) and 0.1% apart the other way on the membrane (1,048.5 against
  1,047.0). The ungraded graph itself takes Adelaide Street when
  `use_hills` is 1. At 25 m the route stays on Front Street. A leg this
  close will flip again on another planet snapshot.
- **Wellington.** At 25 m every leg is within 0.3% of its 200 m length or
  back on the ungraded route: CBD to Kelburn is the direct 1.94 km again
  (+21.6% at 200 m and with no data), and the railway station to Hataitai
  is 5.52 km on Everyday (+18.9%), against 5.53 km at 200 m and 6.62 km
  with no data. `use_hills` changes two legs, as at 200 m and 400 m.
- **20 m masks too much.** It covers 28 km² of San Francisco and 34 km²
  of Lisbon, where avoiding hills then makes the 6%+ share worse on two
  legs each, and `use_hills` changes one Wellington leg.

Climb on the routes the task named, against the terrain models where there
is one:

| Leg | Opened at 400 m | Opened at 200 m | No data | Membrane at 25 m | Terrain model |
|---|---|---|---|---|---|
| Lisbon, Cais do Sodré to Graça | 59 m | 99 m | 99 m | 99 m | – |
| San Francisco, North Beach to Pacific Heights (Russian Hill) | 53 m | 92 m | 87 m | 80 m | 99 m (3DEP) |
| Wellington, railway station to Hataitai (Mount Victoria) | 73 m | 173 m | 172 m | 190 m | 188 m (LINZ) |
| Wellington, CBD to Kelburn | 82 m | 93 m | 79 m | 45 m | 88 m (LINZ) |
| Wellington, Thorndon to Karori | 170 m | 185 m | 102 m | 182 m | 216 m (LINZ) |
| New York, Port Authority to the United Nations | 17 m | 58 m | 0 m | 15 m | 22 m (3DEP) |
| Chicago, Magnificent Mile to the South Loop | 26 m | 77 m | 0 m | 3 m | 16 m (3DEP) |

#### Singapore, Shanghai, Dubai and São Paulo

The same day the membrane was run on the gate's four tower cores that no
approved terrain model covers. Each was cut from the dated Geofabrik extract
the [tower-city samples](#tower-city-samples) used (2026-11-25; SHA-256
prefixes `31b9cde91db4`, `58bf1ece308b`, `8b0ac30242ee` and `13205c5a3d00`),
with China's and Brazil's relations merged in, and built ungraded, opened at
400 m and at 200 m, with no data at 30 m, and with the membrane at its
default of 25 m. Their 400 m rows equal the tower-city samples' and the
planet gate's.

The 25 m zones cover 269 km² of Shanghai's cell (69% of its box), 132 km²
of São Paulo's (49%), 74 km² of Singapore's (36%) and 32 km² of Dubai's (2%).
The grid reads Dubai's towers low: along its legs, Downtown and the Marina
included, the mean building height is 10 to 13 m, so the zones touch them
only at the Marina, and every Dubai route has the 200 m graph's length
and grades.

| City | Opened at 400 m | Opened at 200 m | No data (30 m) | Membrane at 25 m |
|---|---|---|---|---|
| Shanghai, 4 routes | 0.0%, 0% | 0.0%, 0% | 0.0%, 0% | 0.0%, 0% |
| Singapore, 4 routes | 0.0%, 2% | +10.8% (a swap), 2% | 0.0%, 0% | 0.0%, 0% |
| Dubai, 6 routes | 0.0%, 0% | 0.0%, 2% | 0.0%, 2% | 0.0%, 2% |
| São Paulo, 4 routes (report only) | 0.0%, 15%; `use_hills` 1 of 2 | −6.0% to 0.0%, 11%; 0 of 2 | 0.0%, 0%; 0 of 2 | +6.2%, 0%; 0 of 2 |

Each cell gives the longest length change and the median 6%+ share of the
direct routes. On the three cities the targets judge, every source meets
them: the gate counts Singapore's +10.8% route at 200 m as a single swap
within its limits. São Paulo is report-only, so no target counts it, and it
is judged by hand below. With the eight cities above, the membrane and the
no-data tiles meet the targets on all twelve, and the openings miss as
before. No route or grade lookup failed.

- **Singapore.** At 200 m, Tanjong Pagar to Marina Bay Sands on Everyday is
  10.8% longer, a swap whose direct route reads 5% at 6%+; the gate lets
  one such swap pass. Masked or membrane, all four routes are the ungraded
  ones and read no 6%+ grade.
- **Shanghai is flat on every source.** Of the 67 km of streets read around
  its legs, at most 0.1 km has a 6%+ section on any graph.
- **São Paulo loses its ridge.** Avenida Paulista runs along a ridge, and
  both legs lie wholly in the zone. The membrane reads Paulista at 770 to
  783 m, 35 to 40 m below the 200 m tiles (809 to 819 m) and below the
  400 m tiles too (792 to 808 m). Around the legs 6% of the street length
  reads a 6%+ section, against 24% at 200 m and 18% at 400 m, and
  `use_hills` changes neither leg. The Road leg to Praça da República takes
  a route 6.2% longer, with 3% of it on 6%+ grades where the direct route
  reads none. No terrain model covers São Paulo, so the ground's height and
  how steep these streets are were not measured.

#### Hong Kong and Buenos Aires

The same evening the membrane was run on the two sample cities left: Hong
Kong, the gate's other hilly tower core, and Buenos Aires, the one low
flat city of the samples that no approved terrain model covers. The
hybrid build grades Hong Kong from CEDD's lidar since the same day (see
[Regional terrain models](#regional-terrain-models)), so here it tests
the rule against a terrain model rather than standing for a city the
membrane would grade. Hong Kong
was cut from Geofabrik's extract of 2026-11-25 (SHA-256 prefix
`0fa7e9c37b4a`), the file the tower-city samples and the
[regional terrain samples](elevation-sources.md#sample-results) used, with
China's relation merged in; Buenos Aires from Argentina's of the same day
(`62575bacd8f5`). Each was built the same five ways. Hong Kong's 400 m row
equals the tower-city sample's, and Buenos Aires' 200 m row equals the
[planet gate at 200 m](#planet-gate-for-copernicus-opened-at-200-m)'s.

Hong Kong was also run on the four hill legs of the regional samples
(Sheung Wan to Mid-Levels, Wan Chai to Happy Valley, Admiralty to Kennedy
Road, Causeway Bay to Tai Hang Road), which are not in the gate. Their
ungraded routes and the 400 m tiles give exactly the climb and 6%+ shares
those samples recorded, so the CEDD lidar's figures from them serve here
as the terrain model.

The 25 m zones cover 275 km² of Hong Kong's cell (about a third of its
box) and 52 km² of Buenos Aires' (a tenth of its box).

| City | Opened at 400 m | Opened at 200 m | No data (30 m) | Membrane at 25 m |
|---|---|---|---|---|
| Buenos Aires, 8 routes | +0.3%, 2% | +0.3%, 7% | +6.7% (a swap), 2% | +3.5%, 0% |
| Hong Kong, 4 routes (report only) | 0.0%, 6% | 0.0%, 14% | 0.0%, 0% | 0.0%, 16% |

Each cell gives the longest length change and the median 6%+ share of the
direct routes, as above. With the twelve cities above, the membrane and the
no-data tiles meet the targets on all fourteen; the gate lets the no-data
tiles' one swap pass, and no target counts Hong Kong.

Climb along each Hong Kong leg's direct Everyday route, and the share of it
on 6%+ grades:

| Leg | CEDD lidar | Opened at 400 m | Opened at 200 m | No data (30 m) | Membrane at 25 m |
|---|---|---|---|---|---|
| Central to Wan Chai | 3 m, 0% | 9 m, 10% | 27 m, 14% | –, 0% | 42 m, 17% |
| Admiralty to Causeway Bay | 0 m, 0% | 10 m, 3% | 36 m, 8% | –, 0% | 30 m, 10% |
| Sheung Wan to Mid-Levels | 151 m, 20% | 188 m, 25% | 210 m, 33% | 15 m, 7% | 203 m, 39% |
| Wan Chai to Happy Valley | 15 m, 0% | 33 m, 11% | 55 m, 17% | 4 m, 2% | 65 m, 29% |
| Admiralty to Kennedy Road | 149 m, 28% | 220 m, 45% | 187 m, 40% | 10 m, 2% | 182 m, 57% |
| Causeway Bay to Tai Hang Road | 109 m, 40% | 108 m, 39% | 127 m, 44% | 126 m, 35% | 118 m, 46% |

The no-data column counts climb only on the stretches with heights; the
first two routes have none.

- **In Hong Kong the membrane reads more steepness than any other
  source.** The north shore of Hong Kong Island, from Sheung Wan to
  Causeway Bay and Happy Valley, is one zone of about 14 km² that runs
  3.4 km from the harbour up the slopes below the Peak. The heights around
  it go from the harbour's 0 m to 335 m, 214 m at the 95th percentile. The
  membrane spans all of it as one surface, so the flat ground at the foot
  of the hill is lifted and tilted with the hillside: Central reads 81 m
  where the 200 m tile reads 21 m, and the end of the Happy Valley leg
  66 m against 32 m. The tram corridor, which climbs 3 m on the lidar,
  reads more 6%+ ground than on either opening, Wan Chai to Happy Valley
  reads 29% against none, and every hill leg reads more of its route steep
  than the lidar does. The four hill legs climb 568 m on it, against the
  lidar's 424 m and 549 m at 400 m. `use_hills` changes three of the four,
  and on two of them the hill-avoiding route has the higher 6%+ share,
  judged on the mean of the four tile sets' heights.
- **No data clears the corridor and loses the hills.** Both corridor
  routes read no grade. The hill legs keep their slope only outside the
  zone: 2% to 7% at 6%+, except Tai Hang Road, half of which lies outside
  it.
- **The 400 m opening stays closest to the lidar** on the hills (549 m of
  climb against 424 m) and reads 10% and 3% of the corridor at 6%+. On the
  200 m, no-data and membrane graphs Causeway Bay to Tai Hang Road takes a
  route 17.7% longer on both profiles, as the Lands Department's model did
  in the regional samples; the lidar keeps the direct route and 400 m
  stays within 0.5% of it. The hybrid build grades Hong Kong from the
  lidar, so none of these variants applies there; what it shows matters
  for tower districts on a shore below a hill outside the terrain models.
- **The membrane flattens Buenos Aires.** The heights around the zones its
  legs cross lie between 3 and 27 m (5th to 95th percentile). Along the
  legs the membrane lowers the 200 m tile by up to 26 m and raises it by at
  most 6 m. Three of the four legs' direct routes read no 6%+ grade; La
  Boca to Recoleta reads 5% and 4%, against 7% and 6% at 400 m. The longest
  change, Plaza de Mayo to Palermo on Road at +3.5%, takes a route with no
  steep reading, within 5%. The four Everyday routes climb 96 m, against
  121 m at 400 m and 201 m at 200 m. With no data in the zones, Belgrano to
  San Telmo on Everyday is 6.7% longer, a swap the gate lets pass. No
  terrain model covers Buenos Aires, so how much of the 96 m is real was
  not measured.
- **Zones that hold a hillside stand out by the heights around them.** Of
  the zones the gate legs cross in all fourteen cities, the heights on
  their edge span at most 78 m between the 5th and 95th percentiles,
  except two: Wellington's centre (0 to 149 m), where the membrane loses
  half of Kelburn's climb, and Hong Kong's north shore (0 to 214 m). The
  next are San Francisco's (0 to 78 m) and São Paulo's (726 to 794 m), so
  a limit on the span would not catch the Paulista ridge.

#### A guard for zones on a hillside

On 2026-11-28 that limit was added to `tower_mask.py` as `--edge-span` and
tried on all fourteen samples at 100 m. A zone part whose edge heights (the
posts around it on the 200 m tiles) span more than that between their 5th
and 95th percentiles gets no membrane. It takes the tiles of
`--edge-span-input` instead, raised by a membrane of the difference so that
it meets the 200 m tiles at its edge without a step. Two inputs were tried:
the 400 m opening, as proposed above, and the 200 m opening itself, which
leaves the part as the 200 m tiles have it.

The guard catches ten zone parts:

- six in Hong Kong, with edge spans of 104 to 221 m; the north shore spans
  the most;
- two in Wellington, spanning 125 and 172 m;
- one each in San Francisco (111 m) and São Paulo (101 m), both away from
  the gate's legs.

In the other ten cities no part reaches 100 m, so their tiles are the
membrane's post for post, and their routes and figures are the ones above.
Seven of the ten parts span less than 130 m, so the limit sits where a small
change moves parts in or out. São Paulo's ridge zone spans 68 m and
stays on the membrane, as expected.

| City | Opened at 400 m | Opened at 200 m | Membrane at 25 m | Guard, 400 m below | Guard, 200 m below |
|---|---|---|---|---|---|
| Hong Kong, 4 routes (report only) | 0.0%, 6% | 0.0%, 14% | 0.0%, 16% | 0.0%, 10% | 0.0%, 14% |
| Wellington, 8 routes | +21.6%, 20% | +21.6%, 33% | +18.9%, 36% | +21.6%, 31% | +21.6%, 33% |
| San Francisco, 8 routes | +2.7%, 13% | +13.1%, 18% | +13.1%, 18% | +13.1%, 18% | +13.1%, 18% |
| São Paulo, 4 routes (report only) | 0.0%, 15% | 0.0%, 11% | +6.2%, 0% | +6.2%, 0% | +6.2%, 0% |

Each cell gives the longest length change and the median 6%+ share of the
direct routes, as above. All five sources were judged in one report per
city. Every source meets the targets, and with the ten unchanged cities both
guards meet them on all fourteen. In San Francisco and São Paulo the guard
changes no route.

**Hong Kong: the guard removes the ramp.** With the 400 m opening below,
the north shore keeps the shape of the ground: Central reads 22 m (the
200 m tile 21 m, the membrane 81 m) and the end of the Happy Valley leg
36 m (32 m and 66 m).

| Leg | CEDD lidar | Opened at 400 m | Membrane at 25 m | Guard, 400 m below | Guard, 200 m below |
|---|---|---|---|---|---|
| Central to Wan Chai | 3 m, 0% | 9 m, 10% | 42 m, 17% | 16 m, 10% | 27 m, 14% |
| Admiralty to Causeway Bay | 0 m, 0% | 10 m, 3% | 30 m, 10% | 17 m, 9% | 36 m, 8% |
| Sheung Wan to Mid-Levels | 151 m, 20% | 188 m, 25% | 203 m, 39% | 192 m, 24% | 210 m, 33% |
| Wan Chai to Happy Valley | 15 m, 0% | 33 m, 11% | 65 m, 29% | 37 m, 14% | 55 m, 17% |
| Admiralty to Kennedy Road | 149 m, 28% | 220 m, 45% | 182 m, 57% | 218 m, 45% | 187 m, 40% |
| Causeway Bay to Tai Hang Road | 109 m, 40% | 108 m, 39% | 118 m, 46% | 128 m, 39% | 127 m, 44% |

Each cell gives the climb along the direct Everyday route, as in the table
above, and the share of it on 6%+ grades.

- On every leg the guard reads about the 400 m opening's 6%+ share, well
  below the membrane's.
- It still reads more than the lidar: the tram corridor is 10% and 9% at
  6%+ against none.
- The four hill legs climb 575 m, against 568 m on the membrane, 549 m at
  400 m and 424 m on the lidar. Tai Hang Road's upper half lies outside
  the zone, on the 200 m tiles.
- `use_hills` changes none of the hill legs. The 400 m opening changes one
  and the membrane three.
- Causeway Bay to Tai Hang Road keeps the 17.7% longer route, as on the
  200 m tiles and the membrane.

With the 200 m opening below, the corridor reads the 200 m tiles' 14%.

**Wellington: closer heights, the openings' detour.** Inside the two
guarded parts, against LINZ's lidar:

| Tiles in the guarded parts | Mean error | Within 3 m | Phantom 6%+ | Lost 6%+ |
|---|---|---|---|---|
| Opened at 400 m | 13.8 m | 25% | 3.0% | 21.0% |
| Opened at 200 m | 8.9 m | 25% | 3.1% | 16.3% |
| Membrane at 25 m | 20.0 m | 6% | 9.8% | 2.3% |
| Guard, 400 m below | 11.6 m | 20% | 3.6% | 15.9% |
| Guard, 200 m below | 8.9 m | 25% | 3.1% | 16.3% |

This compares 6,741 posts after the datum offset is taken off, as in
[Against the terrain models](#against-the-terrain-models). The mean error
is the mean of the absolute differences. On the lidar, 69% of these posts
slope 6% or more.

- **Kelburn gets its climb back.** CBD to Kelburn climbs 84 m with the
  400 m opening below, against 45 m on the membrane and 88 m on the lidar.
  The railway station to Hataitai keeps 172 m (lidar 188 m).
- **The route goes back to the openings' detour.** CBD to Kelburn takes
  the 2.36 km route of both openings, as before the membrane. To judge it,
  Wellington was run again with a graph graded from the lidar as a sixth
  source:
  - On the lidar's heights that detour is steeper than the direct route:
    35% at 6%+ against 28%, and 109 m of climb against 88 m.
  - The lidar's own graph takes a third route of 2.17 km, at 23%.
  - The membrane kept the direct route, which is better than the detour
    on the lidar's heights, but only because it read Kelburn at half its
    height.
- **Judged on the lidar's heights, the 400 m guard misses the hill target
  by a hair.** `use_hills` changes three legs:
  - Kelburn takes the steeper detour, 7 points worse.
  - Hataitai is 21 points better.
  - Thorndon to Karori moves 0.3 points the wrong way.

  The median is −0.3 points, so avoiding hills does not lower the 6%+
  share. Both openings and the 200 m guard change only Kelburn and
  Hataitai, the membrane only Hataitai and Karori, and all of them meet
  it. On the lidar graph itself the Everyday
  route from the railway station to Hataitai is 6.57 km (+41.5%), so a
  long detour there is not wrong in itself.

#### The 252-downtown survey

On 2026-11-28 all five tile sets were tried on the 252 downtowns of the
wide survey (see [Detours and swaps](#detours-and-swaps-how-a-longer-flat-route-is-judged)).
Only heights were measured, and no graph was built:

- **Routes.** The survey's 3,938 direct routes, the ungraded ones on Road
  and Everyday, were matched on the development graph with
  `/trace_attributes`. That gives each edge's shape, its bridge and tunnel
  flags and the graph's own grades. Both graphs come from the same
  planet-261116 extract.
- **Grades.** Each edge was graded from each tile set the way Valhalla
  3.9.2's elevation builder does it:
  - heights every 60 m, read bilinearly;
  - bridges and tunnels graded from their ends and clamped to 3%;
  - the stored grade rounded up to a whole percent, so 6%+ means a raw
    grade above 5%.

  A route's 6%+ share is taken over its interior edges, because the graph
  grades a route's first and last edges whole.
- **Tiles.** The tiles were built over whole 1° cells: 174 groups of
  downtowns, 192 cells, 6,174 km² of tower zones. The guard used
  `--edge-span 100`, as in the samples.
- **Check.** Outside the United States and Canada the development graph is
  graded from the 400 m opening, so it checks the emulation. On 3,794
  routes the two agree for 99.1% of them on whether a route reads more
  than 5% at 6%+, and their shares differ by 0.24 points on average.

**Against the terrain models.** 76 of the downtowns lie in the area of a
terrain model:

- In the United States and Canada the development graph's own grades come
  from 3DEP and MRDEM-30.
- In Europe, Japan and Hong Kong the routes were graded the same way from
  Sonny's, GSI's and CEDD's cells, copied from the elevation bucket.
- Left out: Auckland, and 24 routes in Tseung Kwan O, Kachidoki and Minato
  Mirai on which more than 5% of the samples have no data in the terrain
  model.

| Tiles | Routes over 5% at 6%+ | Phantom | Lost | Mean error | Everyday climb |
|---|---|---|---|---|---|
| Terrain models | 287 | | | | 9,448 m |
| Opened at 400 m | 297 | 131 | 121 | 3.2 pts | 6,876 m |
| Opened at 200 m | 417 | 199 | 69 | 4.0 pts | 9,614 m |
| Membrane at 25 m | 300 | 116 | 103 | 3.2 pts | 8,257 m |
| Guard, 400 m below | 296 | 114 | 105 | 3.0 pts | 8,264 m |
| Guard, 200 m below | 305 | 117 | 99 | 3.1 pts | 8,432 m |

- This covers 1,166 routes.
- A route is phantom when it reads more than 5% at 6%+ on the tiles but
  not on the terrain model. It is lost when the terrain model reads it
  that steep and the tiles do not.
- The mean error is the mean absolute difference in the 6%+ share.
- Climb is summed over the Everyday routes of Europe, Japan and Hong Kong.
  The graph gives no heights for the United States and Canada.

Findings:

- **The guard with the 400 m opening below reads closest.**
  - Its downtown medians lie 2.1 points from the terrain models' on
    average, against 2.3 with the 200 m opening below, 2.6 for the 400 m
    opening and the membrane, and 3.2 for the 200 m opening.
  - The membrane and both guards misclassify 216 to 219 routes, against
    252 and 268 for the two openings.
  - They keep 87% to 89% of the climb, against 73% at 400 m.
- **Flat tower cores are where the membrane wins.**
  - In the United States and Canada it reads 14 phantom routes, against 39
    at 400 m and 50 at 200 m.
  - New York Midtown's median reads 1% (terrain model 0%, 400 m 17%),
    Toronto's 0% (7% at 400 m) and Chicago's 0% (3%).
  - On the 413 routes that run at least half inside a zone, it reads 26
    phantoms, against 68 at 400 m and 95 at 200 m. A route is inside a
    zone wherever its membrane heights differ from the 200 m tiles' by
    more than 0.5 m, sampled every 20 m.
- **It loses gentle real slopes under large zones.**
  - On the same 413 routes it loses 52 steep routes, against 37 at 400 m.
  - Japan's zones are the largest. There it reads 6 of the 39 routes that
    GSI reads as steep (12 at 400 m, 22 at 200 m), and 574 m of GSI's
    1,080 m of climb.
  - Tokyo's Toranomon, 97% inside a zone, reads 0% against GSI's 9%.
    Montreal reads 1% against 7%, and La Défense 0% against 6%.
- **Hong Kong needs the guard.** Its mean error is 9.2 points on the
  membrane, 7.1 with the 400 m opening below, 7.7 with the 200 m opening
  below and 7.2 on either opening.
  - On the 70 routes that cross a guarded part, mostly in Hong Kong, the
    400 m opening alone reads closest (5.8 points, against 7.2 for the
    400 m guard).
  - The gap comes from two things: the raise that meets the 200 m tiles
    at each part's edge, and the rest of each route, which lies on the
    membrane or the 200 m tiles.
- **Where a route crosses no zone, the membrane is the 200 m opening.**
  - Europe's zones are small, and there the membrane misclassifies 140
    routes against the 400 m opening's 129.
  - Leeds, Stockholm and Paris Italie read a steep median on the membrane,
    but not on the terrain model or at 400 m.

**Outside the terrain models**, where the membrane would apply, 175
downtowns have nothing to judge against:

| Tiles | Flat: routes over 5% (of 1,782) | Some relief: routes over 5% (of 950) | Flat downtowns with a median over 5% | Everyday climb |
|---|---|---|---|---|
| Opened at 400 m | 189 | 507 | 2 | 19,507 m |
| Opened at 200 m | 299 | 639 | 10 | 26,317 m |
| Membrane at 25 m | 170 | 456 | 5 | 21,981 m |
| Guard, 400 m below | 170 | 458 | 5 | 22,161 m |
| Guard, 200 m below | 170 | 458 | 5 | 22,373 m |

- With the 400 m guard, 10% fewer routes read steep than on the 400 m
  opening, and the climb is 14% greater.
- **Five flat-labelled downtowns read a steep median on the membrane.**
  - Busan Centum City reads 24%, against 8% at 400 m.
  - Belgrade Waterfront, Fortaleza Meireles, Tashkent City and Parramatta
    read 5% to 7%.
  - Busan and Belgrade have real slopes (see
    [Detours and swaps](#detours-and-swaps-how-a-longer-flat-route-is-judged)),
    and no open terrain model covers Korea, so the labels do not settle
    these.
- **Where a zone covers a hill, the membrane reads less than the 400 m
  opening.** Examples:
  - São Paulo Paulista: 0%, against 13%.
  - Dalian: 0%, against 8%.
  - Kyiv Pechersk: 9%, against 15%.
  - Xiamen: 28%, against 37%.
  - Mecca: 25%, against 36%.

  It is not known how much of that is towers and how much is hill.
- **Where routes cross no zone, it follows the 200 m tiles.** Nairobi
  Westlands reads 13% against 5% at 400 m, and North Sydney 28% against
  20%.

**The guard catches 43 zone parts.**

| Area | Parts | Edge spans |
|---|---|---|
| Chongqing | 9 | 104 to 177 m |
| Busan | 7 | 101 to 170 m |
| Hong Kong | 6 | 104 to 221 m |
| Rio de Janeiro | 3 | 123 to 195 m |
| Mexico City, Baku, Kuala Lumpur | 2 each | 104 to 185 m |
| Lima, São Paulo, Monaco, Istanbul, Cairo, Mecca, Penang, Dalian, Seoul, Tokyo, Hiroshima | 1 each | 101 to 161 m |
| The cell west of Hong Kong's (113° to 114° E) | 1 | 130 m |

Groups that share a cell counted a part once per group, 55 in all; the
table counts each part once.

- Eight of the parts lie in the area of a terrain model: six in Hong Kong
  and one each in Tokyo and Hiroshima. The one in the cell west of Hong
  Kong's, which holds Tuen Mun, Lantau, Shenzhen's Nanshan and Macau, may
  lie on either side of the border. At least 34 lie outside the terrain
  models.
- Only one part spans more than 200 m: Hong Kong's north shore. 23 span
  less than 130 m, so the limit still sits where a small change moves
  parts in or out.
- Outside the terrain models the 400 m guard moves only three downtown
  medians by more than 2 points from the membrane's: Mecca, Chongqing and
  Monaco. The 200 m guard moves five, those three plus Mexico City Santa
  Fe and Busan Seomyeon:

  | Downtown | Membrane | 400 m guard | 200 m guard | Opened at 400 m | Opened at 200 m |
  |---|---|---|---|---|---|
  | Mecca | 25% | 41% | 41% | 36% | 42% |
  | Chongqing Jiefangbei | 28% | 36% | 42% | 33% | 41% |
  | Monaco | 49% | 42% | 46% | 45% | 43% |
  | Busan Seomyeon | 15% | 14% | 29% | 14% | 29% |
  | Mexico City Santa Fe | 37% | 38% | 42% | 41% | 42% |

- Busan Seomyeon's routes run 84% inside guarded parts, so each guard
  reads the median of the opening below it.

**Limits:**

- Only heights were measured. Route changes, detours and swaps, the gate's
  own legs and `use_hills` were not.
- The routes are one extract's direct routes, judged over their interior
  edges.
- The terrain models stand in for the truth. In Europe, Japan and Hong
  Kong their grades are emulated rather than built. The terrain models
  keep false steps at culverts (see
  [False steps at crossings](#false-steps-at-crossings)); bridges and
  tunnels are graded from their ends, as in the graph.
- Outside the terrain models the flat labels are the only check, and they
  are known to be unreliable.

#### Recommendation

**The membrane at 25 m, with zones whose edges span more than 100 m left on
the 400 m opening, is still the best candidate:**

- **On the 252-downtown survey it reads closest of the five tile sets** to
  the terrain models on the 76 downtowns they cover, and it removes most
  of the tower cores' phantom slope.
- **Its cost is gentle real slopes under large zones**, as in Japan and
  Montreal.
- **The guard catches 43 zone parts**, at least 34 of them outside the
  terrain models. Outside the models the 400 m guard moves only three
  downtowns' medians by more than 2 points.
- **In Wellington the guard gives Kelburn its height back** but sends one
  leg back onto the openings' detour, which the lidar reads as steeper.
- **Route changes have not been measured** beyond the samples.

- **It answers the no-data rule's open problem.** A tower zone on a slope
  keeps its slope, so Wellington keeps its routes, and no bridge reads the
  3% clamp because no post lacks data.
- **It keeps the hills the 400 m opening flattens:** 17% more climb on the
  17 hilly routes, and Graça, Russian Hill and Mount Victoria at 99, 80
  and 190 m against 59, 53 and 73 m.
- **It loses climb where a zone covers a hill.** Kelburn reads 45 m of
  88 m, and Russian Hill 80 m of 99 m, because the zone reaches over the
  hill and a membrane has no crest. São Paulo shows it at its largest:
  the zone covers the Paulista ridge, which drops about 35 m, and avoiding
  hills changes neither leg there.
- **It invents slope where a zone runs from a shore up a hill.** Hong
  Kong's north shore becomes one surface from the harbour to 335 m, and on
  every Hong Kong leg the membrane reads more 6%+ ground than the lidar
  and than either opening. The guard fixes that: with the 400 m opening
  below, every Hong Kong leg reads about the 400 m opening's 6%+ share.
- **25 m was chosen on these samples.** 30 m leaves Midtown's edge on
  mid-rise plateaus and 20 m masks too much of the hilly cities; the
  margin between them is small. Singapore, Shanghai, Dubai and Buenos
  Aires meet the targets with it too, and of the report-only cities São
  Paulo loses its ridge and Hong Kong gains phantom slope (see above).
  The 252-downtown survey has since judged it by the direct routes' 6%+
  share (see [The 252-downtown survey](#the-252-downtown-survey)). Route
  lengths were not part of that survey.
- **The guard: which opening goes below is a trade.** `--edge-span 100`
  catches ten parts in four cities and changes nothing in the other ten.
  - With the 400 m opening below, Hong Kong's corridor reads 10% at 6%+
    instead of 16%. Wellington's guarded parts lie 11.6 m from the lidar
    instead of 20.0 m.
  - With the 200 m opening below, Wellington comes closer still (8.9 m)
    and meets every target on the lidar's heights. Hong Kong's corridor
    then reads the 200 m tiles' 14%.
  - Towers on a hillside, as in Hong Kong, favour the 400 m opening. The
    grid's tall readings for hillside houses, as in Kelburn, favour the
    200 m tiles.
  - The hybrid build has lidar readers for both cities (LINZ and CEDD),
    so the choice matters only for hillside tower districts outside the
    terrain models.
  - The survey found at least 34 guarded parts outside the terrain models.
  - Against the terrain models the 400 m opening below reads a little
    closer: 2.1 against 2.3 points on downtown medians, and 7.1 against
    7.7 in Hong Kong.
  - Outside the terrain models the choice moves Chongqing (36% against
    42%), Monaco (42% against 46%) and Busan Seomyeon (14% against 29%).
  - The guard does not catch São Paulo's ridge (68 m). Seven of the
    samples' ten parts, and 23 of the survey's 43, span less than 130 m.
- **Where it would apply.** 3DEP and MRDEM-30 already grade the United
  States and Canada in the hybrid, and the four regional sources approved
  the same day cover New Zealand, Japan, Hong Kong and much of Europe
  (see [Regional terrain models](#regional-terrain-models)). All eight
  cities of these samples lie in the area of one of them, so once those
  have readers none is graded from opened Copernicus; Sonny's tiles,
  LINZ's lidar and CEDD's lidar already have theirs. The membrane matters
  for tower cores outside those areas: Singapore, Shanghai, Dubai, São
  Paulo and Buenos Aires in the gate (see above), and 175 of the survey's
  252 downtowns. Of the five, the
  membrane changed routes in Singapore and Buenos Aires, and São Paulo is
  where it costs most.
- **A planet build needs the step in `build_elevation.py`.** The sample
  tool solves the membrane over the cells of `--bounds` together. A planet
  build would solve it per cell with a margin of the neighbours' tiles, as
  the opening does, and must give two cells the same heights on their
  shared border; a zone wider than the margin would need its whole extent.
  With the guard it needs the 400 m opening's tiles too, and a part's edge
  span taken over the whole part.
  Chris's approval of GHS-BUILT-H is needed as before.

The reports, summaries, comparisons with the terrain models, the scratch
scripts and the manifests are on the map VPS in
`/root/bicino-routing-releases/tower-membrane-samples-20261127/`, those
of the four tower cities in `tower-membrane-four-cities-20261127/` beside it,
those of Hong Kong and Buenos Aires in
`tower-membrane-hong-kong-buenos-aires-20261127/`, those of the guard in
`tower-membrane-guard-20261128/`, and those of the 252-downtown survey in
`tower-membrane-survey-20261128/` (`tower-membrane-survey-20261128.tgz`,
SHA-256 `ae41b9df39e11684730b9da1ed89eea17190fa4bebb7602dc4e98484b6ed630a`;
the tiles were not kept).

### Regional terrain models

On 2026-11-27 the terrain models of regions outside the United States and
Canada were surveyed from their publishers' pages, and five were tried on
city samples against Copernicus opened at 400 m. The survey, the results and
what a reader for further sources needs are in
[Regional terrain models](elevation-sources.md). Chris approved four of the
sources for routing the same day (see the list below). Sonny's tiles of
Europe and LINZ's lidar of New Zealand have readers and are the third and
fourth sources of `elevation-sources.json`; six cities ran through the build
chain with them (see [Sonny's tiles](elevation-sources.md#sonnys-tiles-in-the-build)
and [LINZ's lidar](elevation-sources.md#linzs-lidar-in-the-build)).

- **A terrain model pays where hills are narrow.** On the same routes Lisbon
  climbs 546 m on the opened tiles and 913 m on Portugal's lidar (in Sonny's
  compiled Europe tiles), and `use_hills` then changes all four legs
  instead of two. Wellington goes from 910 to 1,228 m on LINZ's lidar, and
  Tokyo's short slopes from 121 to 225 m on GSI's DEM5A.
- **It does not where slopes are broad.** Zurich reads 847 m opened and
  822 m on swissALTI3D, Stuttgart 480 and 526 m.
- **On flat tower streets the lidar removes phantom steepness.** Along Hong
  Kong's tram corridor up to 10% of the direct route reads 6%+ on the opened
  tiles and none on the 2020 lidar. Sha Tin and Tseung Kwan O, which the
  252-downtown survey labels flat, are steep on the lidar too.
- **The samples are judged on the direct routes.** The share of the
  ungraded route that reads 6%+ and the climb along it compare heights, as
  [Detours and swaps](#detours-and-swaps-how-a-longer-flat-route-is-judged)
  does for the gate.
- **Approved on 2026-11-27:** Sonny's LiDAR DTMs of Europe (1 arc-second)
  for the countries it builds wholly from national data and mainland
  Portugal, LINZ's New Zealand lidar DEM, GSI's elevation tiles of Japan,
  and CEDD's 2020 lidar DTM of Hong Kong, whose terms list copying and
  distribution but not adaptation. Chris decided the same day to use
  CEDD's, on the reading that the build's processing is covered. Sonny's
  tiles, from a copy of them in the elevation bucket, LINZ's lidar, and
  CEDD's lidar and GSI's tiles, from tiles kept in the bucket, are read by
  the build.
- *The steps for kept tiles and for a new version of Sonny's tiles, which
  stood here, are in the runbook under
  [Change a terrain source](refresh-runbook.md#change-a-terrain-source).*

### Planet gate for the hybrid of 2026-11-27

**The first planet graded with the hybrid met every target of the gate.**
3DEP in the United States, MRDEM-30 in Canada and Copernicus opened at 400 m
elsewhere. New York, Chicago, Toronto and Calgary keep every route, and no
flat route anywhere is a detour or a swap. The build was approved on
2026-11-27. Development has served the graded archive since 2026-11-28
03:12Z (see [Development since 2026-11-28](#development-since-2026-11-28)),
and production since 10:50Z that day (see
[Production since 2026-11-28](#production-since-2026-11-28)).

The build ran on `bicino-valhalla-h400-261116` (c4-highmem-24-lssd,
europe-west4-b), from `planet-261116.osm.pbf`, with
`setup.sh --opening-radius 400 --terrain usgs-3dep-13,nrcan-mrdem-30
--elevation-cache elevation-cache-2026-11-26.json`. It was the first run of
the unattended chain on a real builder. The images, download, inputs and
ungraded build ran with tools `a1912b85`; the elevation stage onward with
`2a2dd797`, after PR 928.

| Archive | SHA-256 | Bytes | Tiles | Elevation manifest |
|---|---|---|---|---|
| Graded | `4e8a22e5817fefbaa7dc460aca5e49a5a1b1fb13d898ce6997eed4125dfb5480` | 107,553,546,240 | 209,979 | `9d183d96…` (hybrid) |
| Ungraded | `29148e0275c9f77d3a8258390ad0b6b60e8e8343b35c029ad31caf10a5bee854` | 104,563,353,600 | 209,979 | none |

Both graphs were built with `--all-bridges`, so the ungraded archive is not
production's `abe5e72e…`.

- **Qualification:** both archives passed smoke 17/17, cross-border 4/4,
  the audit 281/298 with the 17 known exceptions, and profiles 5/5.
- **Gate:** 25 cities. The longest flat routes are +0.3% (Buenos Aires)
  and +0.2% (Houston); every other judged flat city is 0.0%, with no
  detours and no swaps. `use_hills` changes 10 of the 17 hilly legs:
  Lisbon 2/4, San Francisco 2/4, Zurich 3/4, Wellington 2/4, Stuttgart 1/1.
  Montreal, a report-only city, has one route 5.3% longer.
- **Times:** the download 44 minutes. The elevation stage restored the kept
  Copernicus sets in 12 minutes (raw 430 s, 400 m 297 s). Its first run
  stopped on two MRDEM-30 cells with heights hundreds of metres below sea
  level (see [Pits at shorelines](#pits-at-shorelines)); with PR 928 the terrain round
  took 35 minutes, two of its rounds each losing a worker to the 15-minute
  cell deadline, and the blend of 26,475 cells 19.5 minutes. The ungraded
  build took 4 h 22 min and the graded one 4 h 50 min beside it; the
  qualification and the gate took under a minute. The chain took 7 hours
  from start to result, with peaks of 1,271 GB of scratch and 52 GB of
  memory.
- **Kept:** the hybrid tiles and the terrain tiles are in the tile bucket
  (see [what is kept](builder/elevation-cache-proposal.md#kept-since-2026-11-27)).

**Known false grades.** Lidar terrain models put pits and channels under
some roads that the gate's cities do not cross. Three read-only scans of the
builder's tiles and graphs looked for them:

- 63,989 narrow closed hollows lie at least 30 m deep, 20 m further under
  Copernicus than the ground around them, with a step of 20 m or more
  between two neighbouring posts; most are canyons, mines and quarries.
- 61 public-road ways (54 paved, 7 unpaved) read a false step: 30% or
  steeper over 30 m at the hollow, and 20% or less with it filled. Five are
  pit artifacts: Chemin de Radford in Quebec, a 47 m dip; the Alberni
  Highway and Van Horne Road near Coombs, BC; Pyramid Road in Georgia; and a
  residential road in Texas. Twenty-one are stream crossings (bridge
  approaches, culverts and unmapped crossings), where the lidar shows the
  channel under the road; two are at the tunnel of US 189 in Provo Canyon;
  33 are narrow valleys where the mapped road line lies partly over the
  drop. 58 of the 61 are in 3DEP. Besides them, 44 service roads, 69 tracks
  and 63 bike or foot ways read such a step.
- The graded graph stores the steps: at 204 of the 238 points the edge's
  steepest stored slope is 20% or more. The two US 189 ways are the
  exception: Valhalla grades a tunnel from its ends, and they store 2%. So
  at most 59 public-road ways (52 paved, 7 unpaved) carry a false step in
  the graph, and 53 of them store a slope of 20% or more; the five pit
  artifacts store 28% to 64% (Chemin de Radford 64%). On the public roads
  the edges' weighted grade, which bicycle costing reads, is 10% at the
  median and 15% at most; Valhalla stores no weighted grade above 15%, so
  only the stored maximum slope shows how large a step is.
- Open channels under bridges are not closed hollows, so these scans do not
  count them. They are counted in
  [False steps at crossings](#false-steps-at-crossings).

The chain's `terrain-scan` stage now runs these scans on every graded build
with terrain sources and writes the counts, by source and by road class,
with the worst roads and hollows and their coordinates, to
`export/evidence/terrain-scan/terrain-report.md` and to `result.json` (see
[Terrain scan](builder/README.md#terrain-scan)). It counts bridges and
tunnels apart, so on this build it would report at most 59 public-road ways.

The result, the gate report, the manifests, the logs and the scans are on
the map VPS in `/root/bicino-routing-releases/builder-h400-261116/`
(`diagnostics/` holds the scans). The road check's write-up and its list of
roads are in the sessions' notes folder on Chris's Mac, under
`mrdem-canada-20261127/pits/artifacts-20261127/road-check/`.

#### Development since 2026-11-28

The graded archive serves the development API since 2026-11-28 03:12Z.

- **Space:** the worldwide-gap graph `b1f74e96…` and its stopped sidecar
  were deleted from the VPS to make room. Production's rollback graphs
  (`abe5e72e…` and the GCC `a1911ad2…`) stay.
- **Transfer:** `stage_graph.py --compress-transfer` from the builder's
  `export/graded/` ran as a systemd unit, at about 15 MB/s, and installed
  `/var/lib/bicino-valhalla/graphs/4e8a22e5…/` after its checksum in
  2 hours 53 minutes.
- **Sidecar:** a second development Valhalla with the same image, 2 GiB
  limit, read-only root and read-only graph mount ran beside the old one
  under a temporary alias and passed smoke 17/17, cross-border 4/4 and the
  profile probe with no failures. The switch renamed the old sidecar to
  `bicino-valhalla-dev-ungraded-261125`, left it running but off the
  development network, and gave the graded one the name and alias
  `bicino-valhalla-dev-acceptance`; development routes were down for about
  ten seconds.
- **Through the API:** after the switch, the API container's own route
  service routed all 28 profile legs and the three detours, with the same
  checks passing again. The first 140 km Munich–Salzburg Road request after
  the sidecar started took longer than the API's 15 s limit; warm it took
  3.5 to 9 s, as the ungraded graph does (5.8 to 9 s in production that
  hour). App Attest still applies: an unattested request gets 401.
- **Builder:** pulled from, then deleted with `teardown.sh --delete` on
  2026-11-28. Its ungraded archive `29148e02…` was not kept.

Roll back development by moving the alias:

```sh
net=msvncw7r45jfrz8dbvh0yp7p
docker network disconnect "$net" bicino-valhalla-dev-acceptance
docker network connect --alias bicino-valhalla-dev-acceptance "$net" bicino-valhalla-dev-ungraded-261125
```

A lasting rollback also empties `MAP_PLATFORM_BICYCLE_ROUTING_ELEVATION_SOURCES`
in the [development lock](../deploy/compose.development.yaml), so answers stop
crediting elevation the graph no longer has.

The elevation credits (USGS 3DEP, NRCan MRDEM-30, Copernicus) are in the
route API since 2026-11-28: answers and capabilities list them as
`elevationAttribution` beside the unchanged OpenStreetMap `attribution`, and
the app lists them in Settings. Both locks name the graph's four sources.

#### Production since 2026-11-28

- **Phone test on development, 2026-11-28.** Bicino Dev built from
  `b435c63d` was installed on the iPhone (enrolled, App Attest required).
  Each saved GPX was started with `--saved-route-acceptance-gpx=` and a
  missed-turn trace was replayed with `devicectl device simulate location
  route` at 5 m/s. The trace follows the route, runs 150 m straight past a
  turn, then follows a development Valhalla route back to the saved route
  about 170 m further on.
  - **Dubai** (`dubai-detour-acceptance.gpx`): MapKit cycling
    `MKDirectionsErrorCode` 8 → `maps-dev.8o.vc` 200 → `bicino.valhalla`
    detour (6 steps, 384 m, "Rejoin saved route") → rejoin confirmed at
    1,276 m → saved guidance resumed.
  - **Buenos Aires** (a 3.3 km Palermo route from the development graph): the
    same chain, with a detour of 6 steps and 790 m and the rejoin confirmed at
    2,226 m.
  - **Amsterdam** (a 1.9 km route): Apple Maps answered every detour, no
    Bicino request; rejoin confirmed at 505 m and guidance resumed.
  - The detour answer's seven credit lines were stored in the app, and
    Settings showed them under "Elevation data for bike routes".
- **Staging.** The archive was hard-linked into the production root (same
  inode as development's copy, 2 links, mode 0444, manifest copied). A
  temporary Valhalla on that exact path passed smoke 17/17 and cross-border
  4/4.
- **Switch.** [#952](https://github.com/seichris/open-bike-computer/pull/952)
  (merge `8c1e4883`) moved the Valhalla bind to `4e8a22e5…` and set
  `MAP_PLATFORM_BICYCLE_ROUTING_ELEVATION_SOURCES`. Images, worker and
  promotion ID were unchanged; the API image `4eb9066a…` (source `c6b84d6b`)
  already had the credits code. Production answered 503 for about 1.5 min
  (10:48:31Z to about 10:50Z).
- **Checks on production.** Smoke 17/17, cross-border 4/4 and the profile
  probes (no failures) against the live sidecar. Inside the API container,
  `api_check.py` passed 31 of 31 (28 legs and 3 detours; the 140 km
  Munich–Salzburg Road leg took 6.5 s cold). A Dubai route and detour carry
  the seven credit lines with the OpenStreetMap provider unchanged.
  Unattested route and detour requests get 401. Valhalla uses 620 MiB of
  its 2 GiB.

Production served this graph until 2026-11-30 (see
[Production since 2026-11-30](#production-since-2026-11-30)); the ungraded
archive `abe5e72e…` it could roll back to was deleted for space on
2026-11-29.

### False steps at crossings

A lidar terrain model is bare earth. It holds the ground under a bridge's
deck, and OpenStreetMap often ends a bridge on the channel's bank, so the
road beside the bridge reads the bank. Where a stream runs through a culvert
the model may cut its channel through the road's fill. Valhalla grades a
bridge or tunnel edge from the terrain at its two ends and clamps it to 3%;
every other edge it samples every 60 m (Valhalla 3.9.2,
`src/mjolnir/elevationbuilder.cc`). A road beside a bridge's end or over a
culvert then reads a step it does not have. The road check of the first
hybrid planet found 21 such steps at closed pits; open channels under
bridges were beyond it.

On 2026-11-27 every crossing in the two terrain areas was counted, the
graph's stored grades were read on four city samples, and two fixes were
compared.

**Recommendation: build the next graded planet with
`build_graph.py --crossings`**, which grades the road over such a crossing
from its ends, as Valhalla grades a bridge. On Pittsburgh's sample it cut
the sites storing a slope of 20% or more from 16 to 3 and made none steeper,
and it put back the one gate leg the hybrid detoured; Chicago's and San
Francisco's gate rows did not change. Filling the terrain under the road
instead did less and made eight sites steeper. Since 2026-11-28 the
builder's `crossings` stage runs it on every graded build with terrain
sources; its cost on a builder is not measured yet (see
[What is not done](#what-is-not-done)).

#### The count

[crossing_steps.py](crossing_steps.py) `sites` reads an extract with
osmium and keeps every highway bikes may use: motorway to tertiary,
unclassified, residential, service and track, cycleway, path, bridleway and
pedestrian, and motorways and footways only where a tag lets bikes on; and
not where `access` is `no` or `private` without a bicycle tag that allows
them. A site is one of:

- `bridge-water` or `bridge-other`: a chain of bridge ways from one road end
  to the other (every `bridge` value but `no`, `false`, `0`, as
  `--all-bridges` has it), crossed by a mapped waterway or not;
- `tunnel`: a chain of tunnel ways, portal to portal;
- `culvert`: a road over a waterway line tagged as a culvert or covered;
- `untagged`: a road over a waterway line with no bridge or culvert mapped;
- `ford`: a road and a waterway that share a node; never counted.

Each site's profile is the road 150 m before and after it (or its bridge
or tunnel), followed onto the most nearly straight highway where a way ends,
every 5 m, with bilinear heights as Valhalla samples them and every bridge
or tunnel on the way a straight line between its ends. `measure` reads the
heights from single cells of the kept hybrid set, by byte range from its
tars, each checked against the set's cell list.

A **false step** is the road check's rule: within 60 m of the crossing or
of the bridge's or tunnel's ends the road reads 30% or more over 30 m, and
20% or less once the low point is bridged. Bridging replaces the profile
within 75 m by its upper convex hull, a straight line from solid ground on
one side to solid ground on the other that never runs below the road (for a
tunnel, the lower hull). Windows wholly on a bridge or in a tunnel are not
judged, because Valhalla clamps those edges. A **false grade** is the looser
measure that matters to routing: 10% or more over 60 m, Valhalla's
sampling interval, that is 5% or less bridged, at a dip of 3 m or more.

Inputs: the 62 Geofabrik extracts of 2026-11-26 for the 48 states, the
District of Columbia and the 13 provinces and territories, and the kept
hybrid tiles of 2026-11-27 (`terrain-2026-11-27/hybrid-400-9d183d968adb/`),
1,806 cells. A site counts only inside the area of 3DEP or MRDEM-30
(`--area`). Sites that two extracts both hold were counted once.

**11,136 sites read a false step, 2,973 of them on public roads (2,277
ways), and 77,251 read a false grade.** The road check's 61 public ways were
the ones beside deep closed pits; open channels at bridges and unmapped
stream crossings are the larger class, as it expected.

| Kind | Sites | Measured | False steps | on public roads | False grades | on public roads | Graded from ends by (b) |
|---|---|---|---|---|---|---|---|
| Bridge over water | 386,471 | 384,009 | 667 | 358 | 17,175 | 12,817 | 33,981 |
| Bridge over a road, railway or dry ground | 153,441 | 151,355 | 129 | 82 | 3,391 | 2,531 | 9,959 |
| Tunnel | 76,686 | 72,505 | 199 | 104 | 562 | 299 | – |
| Culvert | 803,795 | 796,825 | 450 | 151 | 18,233 | 12,850 | 4,042 |
| Stream crossing, nothing mapped | 1,190,758 | 1,189,296 | 9,691 | 2,278 | 37,890 | 17,384 | 26,579 |
| Ford | 127,567 | 127,249 | – | – | – | – | – |
| All | 2,738,718 | 2,721,239 | 11,136 | 2,973 | 77,251 | 45,881 | 74,561 |

Public roads are motorway to tertiary, unclassified and residential, as in
the road check. A site not measured had no height near the crossing or a
road too short to judge. The count was taken before two corrections to the
site finder: a stream crossing at the node where two ways of a road meet was
found once on each way, with its profile cut off at that node, and the walk
along the road did not go on past a way's end when it started there. That
left 4,166 duplicate sites at 3,824 such places; one more false step and one
more false grade than there are.

- **By terrain model:** 3DEP 9,244 false steps (0.42% of its measured
  sites) and 63,405 false grades (2.9%); MRDEM-30 1,892 (0.36%) and 13,846
  (2.7%).
- **By road:** tracks 5,598 false steps, minor roads 2,498, paths 2,152,
  main roads 475, service roads 413. Of the public roads' 2,973, 2,398 are
  paved and 575 unpaved; a road without a `surface` tag counts as paved,
  a track, path or bridleway as unpaved.
- **Where:** California 807 on public roads, Washington 782, Oregon 292,
  British Columbia 287, then Tennessee 94 and Colorado 88. Most are
  unmapped crossings of small streams on forest and rural roads in the
  West: the mapped line spans a ravine that the lidar shows 20 to 50 m
  deep, under a bridge nobody mapped, a fill the model cut, or a hollow the
  real road winds around. In each case the bridged line is closer to the
  road than the channel is. 582 of the unmapped crossings share a node with
  the stream without a ford tag; 16 lie within 50 m of a mapped bridge's
  end.
- **The road check's examples:** County Road 10 at the Blue River bridge
  reads 58% (4% bridged) and North Black River Road 37% (2%), both false
  steps; Klickitat River Road's culvert reads 21% on the road's line and is
  among the sites fix (b) grades from their ends.
- **Tunnels** are an upper bound: a window across a portal mixes the
  tunnel's straight line with the approach, which Valhalla grades as two
  edges. US 189 in Provo Canyon reads 24% here and, by the road check,
  stores 2%.

The worst public roads:

| Dip | Grade over 30 m (bridged) | Where | Road | Crossing |
|---|---|---|---|---|
| 64 m | 110% (5%) | 44.01240, -123.76857, Oregon | Highway 126, trunk | tunnel, 361 m |
| 43 m | 102% (5%) | 46.69141, -121.55883, Washington | US 12, trunk | bridge over water, 118 m |
| 52 m | 100% (8%) | 36.70315, -121.37241, California | Harlin Creek, residential | Harlan Creek, nothing mapped |
| 39 m | 90% (2%) | 47.68832, -124.08909, Washington | C-3000, unclassified | Solleks River, nothing mapped |
| 33 m | 86% (3%) | 36.36202, -106.43427, New Mexico | unnamed residential | Arroyo del Yeso, nothing mapped |
| 33 m | 85% (7%) | 43.44338, -108.16982, Wyoming | US 20 / WY 789, trunk | tunnel, 88 m |
| 20 m | 73% (13%) | 45.58965, -122.07554, Oregon | Historic Columbia River Highway, secondary | bridge over water, 14 m |
| 31 m | 71% (2%) | 40.84021, -122.01640, California | Fenders Ferry Road, unclassified | bridge over water, 77 m |
| 36 m | 65% (6%) | 39.10164, -79.72274, West Virginia | Corridor H, trunk | bridge over water |
| 28 m | 55% (7%) | 49.18995, -118.11255, British Columbia | Paulson Bridge, Highway 3, trunk | bridge over water, 304 m |
| 23 m | 58% (4%) | 39.92316, -106.34778, Colorado | County Road 10, tertiary | bridge over the Blue River |

The full results are in the notes folder (see [Evidence](#evidence-of-the-crossing-count)).

#### What the graph stores

[prepare_sample.py](prepare_sample.py) cut four river cities in 3DEP, and
each was built four ways from the same roads: without elevation, with the
kept hybrid cells (`crossing_steps.py restore`), and with each fix. All four
take `--all-bridges`. `crossing_steps.py stored` matched every site's road
with `/trace_attributes` and read the steepest slope Valhalla stores on the
edges within 60 m of the crossing:

| City | Sites | Hybrid: 10%+ | 15%+ | 20%+ | Fix (a): 20%+ | Steeper | Fix (b): 10%+ | 15%+ | 20%+ | Steeper |
|---|---|---|---|---|---|---|---|---|---|---|
| Pittsburgh | 270 | 49 | 17 | 16 | 13 | 8 | 28 | 5 | 3 | 0 |
| Portland | 145 | 6 | 0 | 0 | 0 | 0 | 3 | 0 | 0 | 0 |
| San Francisco | 371 | 30 | 14 | 12 | 11 | 2 | 25 | 13 | 11 | 0 |
| Chicago | 371 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

"Steeper" counts the sites whose stored slope grew by more than 2 points.

- **Pittsburgh** is where bridges cross hollows and streets. The hybrid
  stores 28% at both ends of the Panther Hollow Bridge in Schenley Park,
  24% at the ends of the East Sycamore Street and P J McArdle Roadway
  bridges below Mount Washington, and 20% at the Swindell Bridge; the edge
  beside the Panther Hollow Bridge has a weighted grade of 15%, the most
  Valhalla stores. On the Road profile a route across the Panther
  Hollow Bridge is 6.5% longer than without elevation, a detour. The three
  sites still at 20% or more after fix (b) are Shaler Street, the Fritz
  Street footway and the Turkey Run Trail, whose slopes stay steep once
  bridged (12% to 17%): real hillside ways, which the rule leaves alone.
- **Portland**'s Willamette bridges read clean: no site stores 15% or more,
  and no leg changes.
- **San Francisco**'s 12 sites at 20% or more are eight hillside streets
  over mapped culverts (seven in the Portola, Sanchez Street in Noe Valley),
  the Presidio's Ecology Trail, the two sidewalks at the Golden Gate
  Bridge's north end, and a footway. All but the footway stay steep once
  bridged, so fix (b) leaves them and fixes the footway (20% to 3%).
- **Chicago**'s river bridges are mostly movable bridges, which
  `--all-bridges` already grades from their ends; nothing stores 10%.

#### Two fixes

Both read the same sites and heights, and fix the same ones
(`crossing_steps.fix_reach`): every false step, and every other site whose
road reads at least 12% over 30 m near the crossing, at least 8 points less
once bridged and at most 20%; in both cases the line must lift the road by
at least 2 m. For a false step the line reaches 75 m, as in the count: no
road has 30%. Short of that, it reaches 75 m beyond a bridge's ends but only
45 m either side of a crossing without one, the width a channel cut through
a road's fill takes in posts one arc-second apart, so that a real valley is
not flattened.

- **(a) Fill the terrain under the road** in the elevation build: every
  post around the road's points is raised to the line's height at the
  nearest point. A post holds one height, and at a bridge's end the road
  passing under the bridge often lies within one post of the end: raising
  the post would give that road a hump. Such posts were left alone, so
  those ends kept their step (the Panther Hollow Bridge, which spans a road
  and trails in the hollow). Where no road was guarded, raised posts
  reached neighbouring paths and ramps: eight Pittsburgh sites and two in
  San Francisco stored a steeper slope than before, up to 28% on a footway
  that read 20%.
- **(b) Grade the road from its ends** in the graph build
  ([crossing_split.py](crossing_split.py), `build_graph.py --crossings`):
  the road is cut at new nodes where the line meets solid ground, and the
  stretch from there to the bridge's end, or across the crossing, is tagged
  `bridge=yes` and `bicino:interpolated=crossing`. Valhalla grades it from
  the terrain at its two ends and clamps it to 3%, and the nodes inside
  take the interpolated height. The terrain is unchanged, so the road under
  the bridge keeps its ground. Bicycle costing does not read the bridge
  flag (Valhalla 3.9.2 `src/sif`), and the route service does not report
  it. Pittsburgh's sample cut 93 ways and graded 163 pieces from their
  ends, with 82 new nodes, 99 new ways and 118 relations given the pieces.
  A bridge or tunnel way is never cut, and a crossing that dips on one side
  only is cut at the crossing itself. No cut falls on a turn restriction's
  via node or the end of its via way, and a via way is never cut, so a
  restriction keeps exactly one piece of its from and to ways: the one
  that meets its via.
- **(c) Change Valhalla's sampling**, for example to skip samples next to a
  bridge, is not needed: (b) uses Valhalla's own interpolation, and the
  pinned image and its `graph.lua` pin stay as they are.

| Gate | Hybrid | Fix (a) | Fix (b) |
|---|---|---|---|
| Pittsburgh, 4 legs | misses: Panther Hollow Bridge, road, +6.5%, a detour | the same detour | meets: longest +0.1%, 6%+ share 2% |
| Chicago, 2 legs | meets: 0.0% | 0.0% | 0.0% |
| San Francisco, 4 hilly legs | `use_hills` changes 2/4, climb saved 6 m, longest +3.4% | the same | the same |

San Francisco's identical row is the check that real climbs are kept: the
fix grades only stretches next to crossings that read far steeper than
their bridged line.

On the count's terms, fix (b) would change 74,561 sites in the two areas,
2.7% of them: 33,981 bridges over water and 9,959 other bridges, 4,042
culverts and 26,579 unmapped crossings, 41,398 of them on 39,194 public-road
ways. That is every false step outside tunnels and 22,488 of the 76,689
false grades there; the other false grades are wider dips at crossings
without a bridge, which the 45 m reach leaves alone.

#### Pittsburgh in the gate

Pittsburgh is added to [elevation-probes.json](elevation-probes.json) as a
flat sample city with the Panther Hollow leg and three flat river crossings
downtown (Allegheny, Monongahela and the Hot Metal Bridge), which keep its
median honest. With the leg alone the median 6%+ share is 15% on any
source: the park's own slopes. On the four legs the hybrid misses with the
detour and fix (b) meets every target. Portland showed no false step on
its bridges and is not added. Other Pittsburgh legs that the hybrid
lengthens run over Mount Washington's real hills.

#### What is not done

- **The planet's site files and the rewrite at planet size.** Since
  2026-11-28 the builder's `crossings` stage does both in the map-platform
  image (see the builder's [Crossings](builder/README.md#crossings)): it
  filters the planet, cuts the terrain cells into 4-degree blocks, finds
  their sites six at a time, rewrites the planet once with `osmium
  apply-changes`, and `build_graph.py --crossings-from` takes the result
  only for the same planet and tiles. Its time, memory and scratch at planet
  size are not measured: this laptop took about 40 minutes, two processes at
  a time, for the 62 extracts, and up to 10 GB of memory for British
  Columbia's 3 million waterways; the osmChange planet rewrite needs about
  80 GB of scratch and half an hour or more by its speed on extracts.
- **The other terrain sources.** The count and the samples covered 3DEP and
  MRDEM-30. The stage finds crossings inside every terrain source's area, so
  a build with Sonny's Europe, LINZ, CEDD and GSI fixes theirs by the same
  rule; how many it finds there is not known yet.
- **Tunnels** are counted, not fixed: a tunnel mapped beyond its portal
  puts the hill's height at the approach's end (Highway 126 in Oregon,
  110%). Fix (b) could grade the approach from the portal's solid ground
  the same way, with the lower hull; not tried.
- **Narrow valleys**, where the mapped road lies over the drop beside it,
  are not crossings; neither rule touches them unless a stream crosses
  there.
- **Fords** are real dips and stay.
- Valhalla's 60 m sampling may or may not land in a step; the stored values
  above are what it did on these graphs, and a rebuild with other edges can
  land differently.

#### Evidence of the crossing count

In the sessions' notes folder on Chris's Mac, under
`crossing-steps-20261127/`: the measured results of the eight groups of
extracts and their summary, the extracts' URLs and MD5s, the four samples'
stored grades, gate reports and graph manifests, Pittsburgh's osmChange
file, and the scripts that drove them, with the prototype of fix (a)
(`prototypes/`). The extracts, the site files (1.2 GB; the scripts write
them again in about 40 minutes) and the samples' graphs were not kept.


### Planet build of 2026-11-30

The first planet build with the `crossings` stage and the regional terrain
models (job `x6-261116`, 2026-11-28, tools `358231ca`, all six sources) met
the gate but was not shipped. Its terrain scan found 493 public-road ways
with a false step: 352 in Japan, where GSI's fine ground beside roads in
narrow valleys stands below the road, and 98 in Europe, among them Sonny's
nodata defects (posts of 0 m and isolated deep posts; D 44 in Limousin and
AB-5003 near Albacete stored 76%). [#966](https://github.com/seichris/open-bike-computer/pull/966)
drops and refills Sonny's holes from the posts around them and holds GSI back
from builds (see [elevation sources](elevation-sources.md)).

The next build (job `x7-261116`, tools `e909b485`, planet 261116, opening
radius 400 m, kept tiles of `elevation-cache-2026-11-26.json`, terrain
`usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020`)
ran on 2026-11-30 in 10 hours 11 minutes:

- **Gate met** in every city, with Limousin and Albacete (report only)
  exactly as on their rehearsals; qualification 17/17, 4/4, 281/298 and 5/5
  on both archives.
- **Graded archive** `045cb3e4d0c1eedec459b07ec3a0b8d86cdb244457c85e398629256c79e4730a`,
  107,642,808,320 bytes. The ungraded archive was not kept.
- **Terrain scan:** 133 public-road ways with a false step (x6: 493). By
  source: Sonny 89 (98), 3DEP 38 (38), LINZ 4 (4), MRDEM-30 3 (3), GSI none
  (352). Matched by where the dip lies (the crossing stage's way ids differ
  between builds), exactly the nine targeted Sonny ways are gone, the eight
  at posts of 0 m and AB-5003, and no new one appears. Nine of Sonny's still
  store 40% or more, the worst TF-28 on Tenerife (68%, a hollow 56 m deep and
  58 m wide); the scan reads them as ravines and valleys, not data defects.
  TF-28's is a defect, a slot under the road that Copernicus, SRTM and aerial
  imagery show is not there; the reader fills it since 2026-12-01 (see
  [known defects](elevation-sources.md)).
- **Times:** elevation 2 h 11 min, crossings 3 h 3 min, the ungraded build
  4 h 13 min, the graded build 4 h 28 min, the terrain scan 29 min. Scratch
  peaked at 1,217 GB and memory at 180 GB.

The first builder for this job idled 11 hours while the map VPS's Tailscale
SSH waited for a sign-in check; with 13 of its 24 hours left, too few for the
build and the transfer, it was deleted and created again. When the VPS can't
be reached, the builder's serial console still shows the chain: it carries
the journal, so `gcloud compute instances get-serial-port-output --start=N`
lists each `bicino-planet-*` unit as it starts, finishes or fails.

#### Development since 2026-11-30

- **Transfer:** x6's unserved graph was deleted for room;
  `stage_graph.py --compress-transfer` installed
  `/var/lib/bicino-valhalla/graphs/045cb3e4…/` after its checksum in 2 hours
  35 minutes (about 19 MB/s). The builder was deleted with
  `teardown.sh --delete` and its keys removed.
- **Sidecar:** a second development Valhalla on the archive, with the same
  image, limits and read-only mounts, passed smoke 17/17, cross-border 4/4
  and the profile probe with no failures, and the development API's own
  route service routed all 28 legs and the three detours through it. The
  switch at 17:24:18Z gave it the name and alias
  `bicino-valhalla-dev-acceptance`; the `4e8a22e5…` sidecar keeps running,
  off the network, as `bicino-valhalla-dev-h400-261127`. The same checks
  passed again through the live alias (the 140 km Munich–Salzburg Road leg
  10.4 s cold, 3.7 s warm). Valhalla uses about 1 GiB of its 2 GiB.
  Unauthenticated route and detour requests get 401.
- **Credits:** the [development lock](../deploy/compose.development.yaml)
  names the graph's seven sources, so answers carry twelve credit lines.

Until 2026-12-01 development could go back to `4e8a22e5…` by moving the
alias to `bicino-valhalla-dev-h400-261127`. That sidecar and its archive were
deleted that day (see
[Development since 2026-12-01](#development-since-2026-12-01)).

#### Production since 2026-11-30

- **Phone test on development.** Bicino Dev on the iPhone (enrolled, App
  Attest required) replayed the Dubai saved route with a missed turn on x7,
  with traces and connectors made again from x7: MapKit cycling
  `MKDirectionsErrorCode` 8 → `maps-dev.8o.vc` 200 → `bicino.valhalla`
  detour (6 steps, 384 m, "Rejoin saved route") → rejoin confirmed at
  1,276 m → saved guidance resumed. The phone then dropped off the Mac, so
  production shipped on the Dubai replay alone; development's detour
  answers for Buenos Aires and Amsterdam were ready through the API. The
  answers carry twelve credit lines (the app keeps up to 16) with the
  OpenStreetMap provider unchanged.
- **Remaining replays, 2026-12-01.** With the phone back, both owed
  replays passed on x7. Buenos Aires: MapKit code 8 → `maps-dev.8o.vc` 200
  → `bicino.valhalla` detour (6 steps, 790 m) → rejoin at 2,226 m → saved
  guidance resumed. Amsterdam: MapKit routed all three detours (160 m,
  415 m, 248 m, as on 2026-11-28, because the trace follows its own
  connector) → rejoin at 505 m → resumed. The app stored all twelve credit
  lines (longest 324 characters, under its 600-character limit), and the
  phone's simulated location was cleared afterwards.
- **Staging.** The archive was hard-linked into the production root (same
  inode as development's copy, 2 links, mode 0444, manifest copied). A
  temporary Valhalla on that exact path passed smoke 17/17 and cross-border
  4/4.
- **Switch.** [#969](https://github.com/seichris/open-bike-computer/pull/969)
  (merge `47be4a78`) moved the Valhalla bind to `045cb3e4…`, listed the
  graph's seven elevation sources and added
  [releases/2026-11-30.json](releases/2026-11-30.json), the graph's
  manifest. Images, worker and promotion ID were unchanged; the API image
  `626e3637…` already knew every source. Production answered 503 for about
  2.5 minutes (17:54:24Z to about 17:57Z).
- **Checks on production.** The live sidecar mounts the archive read-only
  and passed smoke 17/17, cross-border 4/4 and the profile probes (no
  failures). Inside the API container, `api_check.py` passed 31 of 31 (28
  legs and 3 detours; the 140 km Munich–Salzburg Road leg took 4.8 s), and
  `create_detour` for Dubai and Buenos Aires was ready with the
  `bicino.valhalla` provider and twelve credit lines. Unauthenticated route
  and detour requests get 401. Valhalla uses 458 MiB of its 2 GiB.

Until 2026-12-01 production could go back to `4e8a22e5…` and its four
sources ([releases/2026-11-27.json](releases/2026-11-27.json)). That archive
was deleted that day, and this graph went when production moved to the next
(see [Production since 2026-12-01](#production-since-2026-12-01)).

### Planet build of 2026-12-01

The 2026-11-30 graph built again with one change, the tools commit:
`9eb8aff1` has the [known defects](elevation-sources.md) of Sonny's tile
N28W017 ([#974](https://github.com/seichris/open-bike-computer/pull/974)),
which stored 68% on Tenerife's TF-28. Job `x8-261116` (planet 261116, opening
radius 400 m, kept tiles of `elevation-cache-2026-11-26.json`, the same five
terrain models) ran on 2026-12-01 in 9 hours 20 minutes:

- **Gate met.** The 28 cities of the 2026-11-30 gate have the same rows, and
  the new report-only sample Valle San Lorenzo keeps every ungraded route.
  Qualification 17/17, 4/4, 281/298 and 5/5 on both archives.
- **Graded archive** `060311aa1cb73b1296c2ab336c232192e342a44ffee4a1c1124dd11bb5780c5c`,
  107,642,808,320 bytes, the size of the 2026-11-30 archive. The ungraded
  archive was not kept.
- **Elevation:** the log reads `N28W017: dropped 210 posts of Sonny's tile
  in known defects and filled 210 from the posts around`. The crossings
  stage graded one piece fewer from its ends (585,374).
- **Terrain scan:** 126 public-road ways with a false step (x7: 133).
  Matched by where the dip lies, the seven that went are all at the defect
  (the TF-28 twice, Camino la Fuente twice, Calle Chindia, Calle Virtud and
  Callejón el Almendro) and no new one appears. Five of Sonny's ways still
  store 40% or more (x7: nine): Route de Galamus, Via Re, the C-13,
  Carretera a Ciudad Real and Giebelstraße.
- **Stored slopes at the defect,** read from both graphs with `/locate`
  (the steepest slope an edge stores):

  | Road | 2026-11-30 | 2026-12-01 |
  |---|---|---|
  | TF-28, its two ways | 68% and 68% | 12% and 8% |
  | Calle Chindia | 60% | 10% |
  | Camino Luciano (a service road) | 60% | 15% |
  | Calle Virtud | 52% | 14% |
  | Callejón el Almendro | 24% | 15% |

- **Times:** elevation 1 h 25 min, crossings 2 h 58 min, the ungraded build
  4 h 12 min, the graded build 4 h 27 min, the terrain scan 29 min. Scratch
  peaked at 1,220 GB and memory at 174 GB.

The chain was watched from the builder's serial console for the whole run.
The watcher ran as a child of the assistant session, stopped when that
session restarted and had to be started again from its offset; the build
itself was never touched.

#### Development since 2026-12-01

- **Room.** The server holds one graph and little more, and nobody uses the
  feature yet, so Chris decided on 2026-12-01 that no earlier graph is kept.
  `4e8a22e5…` (both roots), the GCC archive `a1911ad2…` and their two
  detached sidecars were deleted before the transfer; free space went from
  45 GB to 154 GB.
- **A reboot.** The server restarted for maintenance at 15:35:49Z, as the
  chain finished (a one-off `coolify-maintenance-reboot-20261201` timer set
  for another project). The map API was unreachable for about six minutes,
  in development and production. The development sidecar had restart policy
  `no`, so Docker did not bring it back; it was running again from
  15:41:40Z because something outside Docker started it.
- **Transfer:** `stage_graph.py --compress-transfer` installed
  `/var/lib/bicino-valhalla/graphs/060311aa…/` after its checksum in 1 hour
  41 minutes (the copy took 79 minutes, about 22 MB/s). The builder was
  deleted with `teardown.sh --delete` and its keys removed.
- **Sidecar:** a second development Valhalla on the archive passed smoke
  17/17, cross-border 4/4 and the profile probe with no failures, and the
  development API's own route service routed all 28 legs and the three
  detours through it. The switch at 17:30:17Z gave it the name and alias
  `bicino-valhalla-dev-acceptance`, now with restart policy
  `unless-stopped`. The same checks passed again through the live alias
  (the 140 km Munich–Salzburg Road leg 8.3 s cold, 3.7 s warm). Valhalla
  uses about 1 GiB of its 2 GiB.

Development has no graph to roll back to.

#### Production since 2026-12-01

- **No phone replay.** The app and the API are unchanged, and the graph
  differs from the one the three replays passed on by 210 posts of one tile
  on Tenerife. Development's detour answers for Dubai, Amsterdam and Buenos
  Aires were ready through the API.
- **Staging.** The archive was hard-linked into the production root (same
  inode as development's copy, 2 links, mode 0444, manifest copied). A
  temporary Valhalla on that exact path passed smoke 17/17 and cross-border
  4/4.
- **Switch.** [#984](https://github.com/seichris/open-bike-computer/pull/984)
  (merge `4485c75b`) moved the Valhalla bind to `060311aa…` and added
  [releases/2026-12-01.json](releases/2026-12-01.json), the graph's
  manifest. The elevation sources are the same seven. Coolify ran the
  deployment from 17:41:00Z to 17:46:17Z, and the new Valhalla was healthy
  at 17:46:41Z, after about a minute and a half without routing.
- **Checks on production.** The live sidecar mounts the archive read-only
  and passed smoke 17/17, cross-border 4/4 and the profile probes (no
  failures). Inside the API container, `api_check.py` passed 31 of 31 (28
  legs and 3 detours; the 140 km Munich–Salzburg Road leg took 6.0 s).
  Route and detour requests without attestation get 401. Valhalla uses
  453 MiB of its 2 GiB.
- **Cleanup.** The 2026-11-30 archive and its detached sidecar were deleted
  at 17:48Z; 229 GB are free.

Production has no graph to roll back to either: `060311aa…` is the only
archive on the server. If it fails there is nothing to revert to: the way
back is a new build, about 13 hours.

### GSI against opened Copernicus alone

GSI's tiles of Japan were held back on 2026-11-29 because the x6 terrain
scan found 352 public roads with a false step on them. The scan looks only
where a terrain source lies under opened Copernicus, so it could not say how
the same roads read on opened Copernicus alone, which is what Japan was
graded with instead. On 2026-12-01 four mountain boxes were built both ways
on a laptop and compared by what the graph stores, and GSI went back into
the list. The graph of 2026-12-01 was built without it; it takes effect with
the next refresh (see [When to refresh](refresh-runbook.md#when-to-refresh)).

- **Okutama**, west of Tokyo (138.90 to 139.21 E, 35.62 to 35.95 N, Kanto
  extract of 2026-11-24), where x6 found 12 false-step roads; and
  **Shimanto** (132.70 to 133.00 E, 33.20 to 33.50 N, Shikoku extract of
  2026-12-01), the 0.3 degree box of Shikoku with the most, 14. After the
  review asked for the two regions that were missing, the boxes with the
  most in Kyushu and on the Kii peninsula were added, 11 each: **Shiiba**
  (131.05 to 131.35 E, 32.40 to 32.70 N, Kyushu extract) and **Koya**
  (135.45 to 135.75 E, 34.05 to 34.35 N, Kansai extract). All four are
  report-only samples of [elevation-probes.json](elevation-probes.json) now.
- Each box was graded three ways from the same roads: on the opened tiles
  with `--all-bridges` and no crossing fix, which is what a hybrid planet
  gives an area without a terrain source; on the GSI hybrid without the
  crossing fix; and on the GSI hybrid through the chain
  (`builder/rehearse.sh`, six sources). Every public, paved road that is no
  bridge or tunnel was then traced on each graph with `/trace_attributes`.
  An edge counts whole when one 60 m section of it is steep, as in the gate.

| Public paved roads | Okutama: opened alone | GSI | GSI, crossing fix | Shimanto: opened alone | GSI | GSI, crossing fix |
|---|---|---|---|---|---|---|
| Roads | 1,945 | | | 5,567 | | |
| that read 30% over 30 m on the tiles | 550 | 226 | 202 | 1,815 | 1,331 | 1,297 |
| that store a 60 m section of 30% or more | 234 | 32 | 31 | 900 | 332 | 326 |
| of 20% or more | 659 | 408 | 363 | 2,120 | 1,817 | 1,769 |
| Edge length storing a section of 30% | 165.6 km, 26.8% | 27.5 km, 4.5% | 27.2 km, 4.6% | 745.8 km, 31.7% | 258.6 km, 11.0% | 250.0 km, 10.8% |
| Edge length with a weighted grade of 10% or more | 140.4 km, 22.7% | 100.7 km, 16.3% | 92.1 km, 15.7% | 462.2 km, 19.6% | 416.2 km, 17.7% | 408.2 km, 17.7% |
| False-step roads (terrain scan) | not counted | – | 8 | not counted | – | 14 |

| Public paved roads | Shiiba: opened alone | GSI | GSI, crossing fix | Koya: opened alone | GSI | GSI, crossing fix |
|---|---|---|---|---|---|---|
| Roads | 4,722 | | | 9,758 | | |
| that read 30% over 30 m on the tiles | 2,520 | 1,824 | 1,784 | 1,241 | 859 | 820 |
| that store a 60 m section of 30% or more | 1,597 | 430 | 428 | 540 | 205 | 201 |
| of 20% or more | 2,778 | 2,355 | 2,317 | 1,549 | 1,425 | 1,366 |
| Edge length storing a section of 30% | 1,293.6 km, 52.5% | 362.9 km, 14.7% | 361.1 km, 14.8% | 392.9 km, 15.8% | 163.3 km, 6.6% | 162.2 km, 6.7% |
| Edge length with a weighted grade of 10% or more | 769.5 km, 31.2% | 703.8 km, 28.6% | 696.3 km, 28.5% | 328.2 km, 13.2% | 373.3 km, 15.0% | 359.8 km, 14.8% |
| False-step roads (terrain scan) | not counted | – | 11 | not counted | – | 11 |

- **Opened Copernicus is far worse in all four boxes.** No public paved
  road has 30% over 60 m, so this needs no referee. Roads that store 30% on
  opened Copernicus and not on GSI, and the other way round: Okutama 215
  and 13, Shimanto 704 and 136, Shiiba 1,274 and 107, Koya 438 and 103.
- **It is the terrain, not the crossing fix**: GSI without the fix already
  stores 30% on 32, 332, 430 and 205 roads.
- **GSI is not clean.** In Shimanto a tenth and in Shiiba a seventh of the
  public road length still stores a 30% section. In Koya GSI gives more
  road a weighted grade of 10% or more than opened Copernicus does, 14.8%
  against 13.2%, the one measure in the four boxes on which it reads
  steeper. The next build's terrain scan will again list some 350
  false-step roads in Japan; against opened Copernicus that is no
  regression.
- **GSI's routes are longer**, each graph on its own heights, report only:

  | | Okutama: opened alone | GSI | Shimanto: opened alone | GSI |
  |---|---|---|---|---|
  | Routes, median / longest against ungraded | 8, 0.0% / +4.2% | 8, 0.0% / +11.7% | 8, +12.0% / +30.9% | 8, +20.2% / +50.4% |
  | 6%+ share of the routes | 72% | 67% | 78% | 79% |
  | Hill legs that change with `use_hills` | 3 of 4 | 2 of 4 | 4 of 4 | 4 of 4 |
  | Median climb the hill-avoiding route saves | -55 m | 474 m | 307 m | 583 m |
  | Climb of the direct routes | 4,974 m | 6,465 m | 6,871 m | 9,379 m |

  GSI reads 30 to 37% more climb on its direct routes, as other lidar models
  do against opened Copernicus, and the profiles go further around it.
  Whether those detours are right is not known: the legs are arbitrary
  points across ridges, and nothing here referees the two graphs. Central
  Tokyo's four hill legs read 117 m of climb with GSI and 59 to 65 m on
  opened Copernicus alone, with no false step and no road that reads 30%.
- **Limits:** four boxes of 0.3 degrees, each the worst of its region for
  GSI by the x6 scan. The opened-only gate rows were made for Okutama and
  Shimanto alone; with GSI, Shiiba's routes are 8.0% longer than ungraded
  at the median and 37.8% at the longest, Koya's 10.6% and 18.6%. The
  opened-only graphs of the tables were built with
  `build_graph.py --sample --all-bridges` directly; the chain's opened-only
  rehearsal, with the image's own bridge rules, gave the gate rows.
- *How to hold GSI back again, which stood here, is in the runbook under
  [Change a terrain source](refresh-runbook.md#change-a-terrain-source).*

The scripts and every run's gate report, terrain scan and stored grades are
in the sessions' notes folder on Chris's Mac under `road-steps-20261201/`.

### Every gate city as a sample

On 2026-12-02 the last four planet-only cities of the gate, Copenhagen,
Paris, London and Munich, got Geofabrik extracts, and every city cut from a
part of its country got the country's relation (`adminRelations`), so the
whole gate can be run from laptop samples. Each city was one run of
`builder/rehearse.sh --city CITY --radius 400 --terrain` with the six
sources of the next build, from the extracts of 2026-12-01. GSI's tiles have
no data in Europe, so the posts are those of the five sources that graded
x8, the graph that serves (`060311aa…`, planet-261116). The planet rows are
x8's gate report.

| City | Extract (SHA-256 prefix) | Relation added | Sample: routes, median, longest, median 6%+ share | x8 | Routes as x8's | Run |
|---|---|---|---|---|---|---|
| Copenhagen | `europe/denmark` (`ec6b7bb8d6eb`) | none, the whole country | 4, 0.0%, +0.0%, 0% | 4, 0.0%, +0.0%, 0% | all 4 | 42 min |
| Paris | `europe/france/ile-de-france` (`c1a6711ff324`) | France r2202162 | 4, +0.0%, +0.0%, 0% | 4, +0.0%, +0.0%, 0% | all 4 | 12 min |
| London | `europe/united-kingdom/england/greater-london` (`f9b77c638400`) | United Kingdom r62149 | 4, 0.0%, 0.0%, 0% | 4, 0.0%, 0.0%, 0% | all 4 | 11 min |
| Munich | `europe/germany/bayern/oberbayern` (`1df36c9dfe42`) | Germany r51477 | 2, 0.0%, 0.0%, 0% | 2, 0.0%, 0.0%, 0% | both | 10 min |
| Amsterdam | `europe/netherlands/noord-holland` (`01c405f3aff3`) | Netherlands r2323309 | 10, 0.0%, +0.2%, 0% | 10, 0.0%, +0.2%, 0% | graded all, the Amstel leg to its new end; ungraded within 1 m | 7 min |
| Berlin | `europe/germany/berlin` (`83908799bd9f`) | Germany r51477 | 8, 0.0%, **0.0%**, 0% | 8, 0.0%, **+0.3%**, 0% | graded all; three ungraded 13 to 29 m longer | 16 min |
| Berlin, map of 2026-11-16 | rewound from `berlin-261101` (`6f997c73a445`) | Germany r51477 | 8, 0.0%, +0.3%, 0% | 8, 0.0%, +0.3%, 0% | all 8, to the metre | 8 min |
| Berlin, `rehearse.sh --as-of 261116` | rewound from `berlin-261101` (`0b08447798c7`) | Germany r51477 | 8, 0.0%, +0.3%, 0% | 8, 0.0%, +0.3%, 0% | all 8, to the metre | 11 min |
| Stuttgart | `europe/germany/baden-wuerttemberg` (`2c210cf2e4cb`) | Germany r51477 | 2, -1.3%, 0.0%, 31% | 2, -1.3%, 0.0%, 31% | both; `use_hills` 1 of 1, climb saved 15 m, 6%+ share saved -3 points, as x8 | 25 min |
| Tokyo, GSI held back as on x8 | `asia/japan/kanto` (`9de3759cd783`) | Japan r382313, listed since 2026-11-26 | 2, 0.0%, 0.0%, 3% | 2, 0.0%, 0.0%, 3% | graded both, ungraded Everyday; ungraded Road the same 4.174 km, 10.5 min against 10.4 | 11 min |
| Shanghai | `asia/china/shanghai` (`da27a962971d`) | China r270056, listed since 2026-11-26 | 4, 0.0%, 0.0%, 0% | 4, 0.0%, 0.0%, 0% | all 4, to the metre | 3 min |
| Berlin, `--as-of 261116` with minute changes | rewound from `berlin-261101` (`ba2acdbe18c3`) | Germany r51477 | 8, 0.0%, +0.3%, 0% | 8, 0.0%, +0.3%, 0% | all 8, to the metre | 17 min |
| Tokyo, `--as-of 261116` with minute changes, GSI held back | rewound from `kanto-261101` (`eb1232b1f29e`) | Japan r382313 | 2, 0.0%, 0.0%, 3% | 2, 0.0%, 0.0%, 3% | both, in every field | 26 min |

- **Every sample has x8's verdict, and all but Berlin's from the latest
  extract have its numbers.** Copenhagen, Paris, London, Munich and
  Stuttgart give every route to the metre. Stuttgart's first run was stopped
  during its download when other sessions filled the Mac's disk; it ran
  again later that day, from the same extract of 2026-12-01 as the others.
- **Tokyo needs x8's recipe to be held against x8.** x8 graded Japan from
  opened Copernicus alone, because GSI's tiles were held back from
  2026-11-29 to 2026-12-01, and the chain now takes only the six-source
  list. Tokyo therefore ran from a scratch copy of the tools with GSI's
  entry held back again (`heldBack`) and the other five sources in
  `--terrain`. Its row is x8's: both graded routes and the ungraded
  Everyday route are x8's to the metre, and the ungraded Road route is the
  same 4.174 km, 0.1 minute slower, which a map edit made after the
  snapshot would explain; the run as of the snapshot stopped (below). With the six
  sources a Tokyo sample gives the next build's row instead: on 2026-11-27
  the longer route was 1.4% longer graded (see
  [Regional terrain models](elevation-sources.md)).
- **A sample under no terrain source could not run the hybrid chain.** That
  Tokyo run first stopped in the crossings stage. No terrain source covers
  its cells, so the terrain tiles' `cells.txt` lists none, and the
  crossings stage, `crossing_stage.py` and the terrain scan each refused
  such tiles. With the six sources Buenos Aires, Dubai, Singapore,
  Shanghai and the report-only São Paulo lie under no terrain source
  either, so none of them could have rehearsed the hybrid chain since the
  crossings stage was added on 2026-11-28. A sample whose list is empty now runs through: the crossings
  stage finds no crossing and hands the roads on unchanged, and the scan
  scans no cell. A planet whose list is empty still fails both stages.
  Shanghai then ran with the six sources, found 0 terrain cells and gave
  x8's four routes to the metre.
- **`--as-of` stopped on Kanto.** `rehearse.sh --city Tokyo --as-of 261116`
  stopped in the download stage: "node 3815617521 was deleted at
  2026-11-16T00:00:00Z, yet a way of the map then names it". A Geofabrik
  daily change holds only each object's last version of its day. Way
  24942971, the Fukaya-Higashimatsuyama Line in Saitama, was edited at
  22:32Z on 11-15, which removed that node and deleted it, and again at
  07:05Z on 11-16. Change 3490, the first to end after the snapshot,
  carries only the second edit, so the cut at the snapshot keeps the way's
  version of 2020, which still names the node. A change also writes a
  deleted object with its last version and timestamp, not the time of the
  deletion, so a way deleted after the snapshot within that change is
  missing from the rewound map too; change 3490 deletes 60 ways. Both
  errors lie in the last change only, and Berlin's rewind, which met
  neither, gave x8's routes to the metre. The rewind was fixed the same day
  (see the next point).
- **The rewind since then.** `--as-of` now takes the planet's moment from
  the planet file's header: planet-261116 holds the map of
  2026-11-16T01:00:05Z, not of midnight. It applies the daily changes that
  end by that moment and fills the hours after the last one with
  OpenStreetMap's minute changes, which carry every version and every
  deletion with its own time. Geofabrik's daily changes and the planet end
  exactly where a minute change ends (Berlin's change 4965 and Kanto's 3489
  at minute 7374291, the planet at 7374505), so the two join without a gap.
  The minute changes cover the world, and the result is trimmed to the
  region's `.poly` with `osmium extract --strategy smart`, which gives
  Berlin's extract of 2026-11-01 back object for object. Rewound so, Berlin
  needed no node restored, and its sample through the whole chain gave x8's
  row and all eight routes to the metre again; Kanto rewound with way
  24942971 at its edit of 22:32Z on 11-15, and Tokyo rewound so, with x8's
  recipe, gave x8's row and both routes in every field, where its sample
  from the latest extract had been 0.1 minute off on the ungraded Road
  route. The rows above made with the midnight cut met x8 because nothing
  on Berlin's routes changed in that hour.
- **Relations.** Each was checked on the OpenStreetMap API: its name and
  `admin_level` 2. The Netherlands' is the kingdom, r2323309; r47796 is the
  European part at `admin_level` 3.
- **Berlin's difference is the map's date.** Its graded routes are x8's,
  but three ungraded routes are 13 to 29 m longer, so the longest change
  reads 0.0% where x8 has +0.3%: Tempelhof to Prenzlauer Berg by Road is
  10.059 km ungraded in the sample and 10.030 km on the planet. Between the
  planet's snapshot and the extract, 1,943 of the 104,618 road ways around
  those routes changed. Built again from the map as it was at
  2026-11-16T00:00Z, the sample gives x8's row and all eight routes to the
  metre. Geofabrik keeps no extract of that day, so the map was rewound:
  the extract of 2026-11-01 with Geofabrik's daily changes up to the one
  after the snapshot (`osmium apply-changes -H`), cut at the snapshot
  (`osmium time-filter`), with the 27 nodes its ways named and it lacked
  restored from their history on the OpenStreetMap API. That run used a
  scratch copy of the download stage; `builder/rehearse.sh --as-of 261116`
  does the same since later that day, and its run through the whole chain
  restored the same 27 nodes and gave x8's row and routes again. Its file's
  hash differs from the first one's because the rehearsal image writes it
  with osmium 1.16 and the Mac with 1.18.
- **Amsterdam's Amstel leg ended on a push.** The chain had stopped before
  the gate in Amsterdam since 2026-11-27, because the smoke probe from
  Sloterdijk to the Amstel failed on both graphs. x8 fails it too: it ends
  that leg with a 135 m push over Julianaplein in front of the station,
  with the default costing and with the gate's Road and Everyday requests,
  and the route service refuses a push of more than 100 m. The planet's
  smoke probes are a fixed list, and the gate routes a leg without
  checking its pushes, so no planet run had caught it. Its
  destination moved 90 m east, from 52.3466, 4.9177 to the Julianaplein
  cycleway at 52.3469, 4.9190, which x8 reaches by bicycle alone: 9.367 km
  by Road and 9.248 km Everyday. The sample's graded routes there are
  9.366 and 9.248 km. Amsterdam's row equals x8's with the moved end, and
  its other four legs keep x8's graded routes; the next planet gate
  measures the new end.
- **A cut state is harmless with the country.** Greater London cuts
  England, Scotland, Wales and Northern Ireland, Upper Bavaria cuts
  Bavaria and the other German states, Noord-Holland the other provinces. Valhalla warns that
  each lacks members and drops its polygon, keeps the country's, and the
  routes are the planet's. A test now requires the country's relation of
  every extract below a country that Geofabrik splits into regions.
- **Disk.** Each run needs 1 to 2 GB below its root, besides the
  map-platform and Valhalla images (2.9 GB). The Mac is shared: other
  sessions' builds took its free space from 13 GB to 2 GB within an hour,
  and a guard stopped two runs at 2.5 GB.

The runs' result files, logs and gate reports, x8's gate report, the
route-by-route comparison and the rewind script are in the sessions' notes
folder on Chris's Mac under `gate-city-samples-20261202/`; Tokyo's, the
stopped `--as-of` run's with its change 3490, and Shanghai's under
`gate-city-samples-tokyo-20261202/`.

### Streets closed to private cars

On 2026-12-02 a phone check of Create a Route showed Lisbon's main route
climbing over Chiado, with the shorter line along the river only as an
alternative ([#1000](https://github.com/seichris/open-bike-computer/issues/1000),
finding 2). On the serving graph, x8, every mode took the same line from
Cais do Sodré to the Miradouro da Graça: 2,732 m with 120 m of climb, where
the line along Rua do Arsenal is 2,158 m with 79 m. `use_hills`, `use_roads`
and `avoid_bad_surfaces` did not move it; `destination_only_penalty` 60 or 0
moved all four modes
([#1010](https://github.com/seichris/open-bike-computer/issues/1010)).

- **The cause is one mark for every travel mode.** Largo do Corpo Santo and
  Rua do Arsenal are `motor_vehicle=private`, `psv=designated`: closed to
  private cars, with nothing said about bicycles. Valhalla's rules mark a
  way destination-only when `access`, `motor_vehicle`, `motorcar` or
  `vehicle` is `private`, `destination`, `customers`, `delivery`, `permit`
  or `residents`, and a gate or bollard private when `access` or
  `motor_vehicle` is. A second rule, no through traffic, sets the same mark
  from `access` alone, for every one of those values but `private`. Bicycle
  costing then charges 600 to enter the way and
  450 to pass the barrier. Priced edge by edge under Everyday's options the
  Arsenal line cost 2,466 against 2,313 for the line over Chiado, and 661 of
  that was the 70 m of Largo do Corpo Santo.
- **Lowering the penalty is not the fix.** The same 600 keeps routes off
  private roads and car parks. With it at 0 on x8, Dubai Mall to Kite Beach
  in Everyday grew from 13.1 to 15.1 km: it entered an `access=private`
  service road and a driveway to reach the Canal Walk cycleway.
- **The rule now follows the bicycle's tags.** [graph_lua.py](graph_lua.py)
  changes the three rules the same way, in every build: each mark comes
  from `bicycle` when the way or barrier has it, else from `vehicle`, else
  from `access`, the order Valhalla itself takes them in for bicycle access.
  `motor_vehicle` and `motorcar` no longer count, and `bicycle=yes` clears
  a way that `access` restricts. A driveway, a parking
  aisle and a drive-through keep the mark, because Valhalla sets it from
  the way's use and not from these rules. The truck's mark follows the same
  line; no truck is routed on this graph. The change is in no serving graph:
  it takes effect with the next refresh (see
  [When to refresh](refresh-runbook.md#when-to-refresh)).

The rule was first run on tags alone, through the LuaJIT the image's
Valhalla links, with the image's rules and with the changed ones:

| Tags of a way | Marked before | Marked after |
|---|---|---|
| `motor_vehicle=private`, `psv=designated` (Rua do Arsenal) | yes | no |
| `motor_vehicle=destination` | yes | no |
| `motorcar=permit` (a limited-traffic zone) | yes | no |
| `motor_vehicle=destination;permit` (Rue du Louvre, Paris) | yes | no |
| `motor_vehicle=permit`, `bicycle=yes` (Lungarno Torrigiani, Florence) | yes | no |
| `highway=pedestrian`, `motor_vehicle=destination`, `bicycle=yes` (Borgo San Iacopo, Florence) | yes | no |
| `access=no`, `motor_vehicle=private`, `bicycle=yes` | yes | no |
| `highway=pedestrian`, `access=permit`, `bicycle=yes` (Via della Ninna, Florence) | yes | no |
| `access=destination`, `bicycle=yes` | yes | no |
| `access=private`, `bicycle=yes` | yes | no |
| `vehicle=destination`, `bicycle=yes` | yes | no |
| `access=private` | yes | yes |
| `access=customers` | yes | yes |
| `access=destination` | yes | yes |
| `vehicle=destination` | yes | yes |
| `access=private`, `motor_vehicle=yes` | yes | yes |
| `bicycle=destination` | no | yes |
| `highway=path`, `bicycle=private` | no | yes |
| no access tag | no | no |

| Tags of a gate or bollard | Private before | Private after |
|---|---|---|
| `motor_vehicle=private` | yes | no |
| `motor_vehicle=permit`, `bicycle=yes` | yes | no |
| `access=private`, `bicycle=yes` | yes | no |
| `access=private` | yes | yes |
| `access=no`, `bicycle=yes`, `foot=yes` | no | no |
| `bicycle=private` | no | yes |

A way is marked when either of its two rules says so. `graph_lua.py` keeps
25 such questions as `CASES`, with six for the bridge rule, and asks them
the same way before it writes the rules of a build, so rules that answer
otherwise stop the build.

- **The second rule was found on a sample.** The first version changed the
  private rule alone. On the Florence sample one leg then came out 700 m
  longer than before: it went around Via della Ninna (`highway=pedestrian`,
  `access=permit`, `bicycle=yes`), which still cost 600 to enter through
  the no-through rule. The samples below were built again with all three
  rules changed.

Four cities were then built twice from the same roads, crossings and hybrid
tiles, on a laptop: with the changed rules through `builder/rehearse.sh
--radius 400 --terrain` and the six sources, and with x8's rules
(`graph.lua` `44e4060a…`) through `build_graph.py` of the main branch at
`b0970473` with the chain's own arguments. The extracts are Geofabrik's of
2026-12-01: Portugal (`74ace2b39e72`), Île-de-France (`c1a6711ff324`), the
GCC states (`99a8a9d02d20`) and, for Florence, central Italy
(`4ada33921933`). Florence is no gate city; it ran from a copy of the tools
whose probes list it (11.18 to 11.33 E, 43.73 to 43.82 N, with Italy's
relation r365331). Both graphs of a city were served with the hybrid tiles
and asked for the same legs.

| City | Leg, Everyday | x8's rules | Changed rules |
|---|---|---|---|
| Lisbon | Cais do Sodré to the Miradouro da Graça | 2,732 m, 120 m up, 11.2 min | 2,158 m, 79 m up, 9.3 min |
| Florence | 43.77513, 11.25505 to 43.77212, 11.23568 | 3,153 m, 11.4 min | 2,094 m, 7.6 min |
| Florence | 43.77787, 11.26219 to 43.76269, 11.23656 | 6,494 m, 25.0 min | 4,722 m, 18.3 min |
| Paris | 48.87264, 2.34867 to 48.86442, 2.32210 | 4,260 m, 15.1 min | 2,617 m, 9.1 min |
| Paris | 48.84687, 2.32670 to 48.87277, 2.33812 | 5,034 m, 18.4 min | 3,550 m, 12.8 min |
| Dubai | Dubai Mall to Kite Beach | 13,070 m, 45.0 min | the same line |
| Dubai | 25.12822, 55.30205 to 25.15985, 55.28064 | 8,315 m, 28.5 min | the same line |

The Florence, Paris and second Dubai legs are the largest cases of #1010's
survey. Lisbon's leg comes out the same in all four modes, on Largo do Corpo
Santo and Rua do Arsenal; Florence's and Paris's move in all four modes too,
by other amounts.

Then 30 random Everyday legs of 1.5 to 5 km in a box over each centre (seed
20261202), the same legs on both graphs:

| City | Take another line | Shorter by 20 m or more | Longer | Those legs together | Legs the two penalties still decide, before and after | Legs with over 100 m on foot, before and after |
|---|---|---|---|---|---|---|
| Lisbon | 6 | 6 | 0 | 6.6% shorter, 6.1% faster, 21% less climb | 9, 3 | 0, 0 |
| Florence | 20 | 20 | 0 | 24.7% shorter, 26.9% faster | 20, 1 | 2, 2 |
| Paris | 14 | 10 | 4 | 10.5% shorter, 10.9% faster | 14, 0 | 0, 0 |
| Dubai | 0 | | | | 4, 4 | the same routes |

- **The streets that lost the mark are the ones meant.** Along the routes:
  in Lisbon eight ways, `motor_vehicle=private` or `destination` and one
  `access=private`, `bicycle=yes`; in Florence 34, of which 31 are
  `motor_vehicle=permit` (25 of them with `bicycle=yes`) and two
  `access=permit`, `bicycle=yes`; in Paris 20, of which 15 are
  `motor_vehicle=destination;permit`. None gained it.
- **Private roads keep it.** Read from the built graphs with `/locate`, up to
  twelve ways of each kind per city: `access=private`, `access=customers`,
  `access=destination`, driveways and parking aisles are destination-only
  on both graphs; `motor_vehicle=private`, `motor_vehicle=destination`,
  and `access` restricted with `bicycle=yes` are destination-only on x8's
  rules and not on the changed ones. Dubai shows the other side: no leg
  moved, and Dubai Mall to Kite Beach does not take the 15.1 km line
  through the private service road that a penalty of 0 opened.
- **A leg can get longer.** Paris's four are 428 m, 93 m, 22 m and 10 m
  longer. The two largest now follow the separated cycleway of Rue de
  Rivoli, which the penalty on its side streets had cut off; Valhalla costs
  that line lower (932 against 975), so it is Everyday's own preference for
  cycleways.
- **Stretches on foot did not grow.** The route service refuses a route with
  more than 100 m on foot in one stretch, and Paris has several hundred
  `bicycle=dismount` streets that lost the mark. The surveys met no more
  such routes than before. One fixed leg did: the second Florence leg in
  Mountain is 6,715 m on x8's rules and 5,098 m with a 102 m push on the
  changed ones, which the service would refuse. Another Florence leg is
  refused for a 102 m push in all four modes on both graphs. Both lines
  cross the Ponte Vecchio, so the limit and that stretch want a look of
  their own
  ([#1000](https://github.com/seichris/open-bike-computer/issues/1000)).

What the rule changes in each sample's map, counted on tags:

| City | Highway ways | Marked on x8's rules | Marked on the changed rules | Lost | Gained | Gates and bollards: private before, after |
|---|---|---|---|---|---|---|
| Lisbon | 70,564 | 2,319 | 1,925 | 396 | 2 | 259, 211 of 2,540 |
| Florence | 35,216 | 2,912 | 2,137 | 780 | 5 | 232, 224 of 1,532 |
| Paris | 226,709 | 14,604 | 11,787 | 2,895 | 78 | 2,430, 2,230 of 17,153 |
| Dubai | 101,689 | 11,287 | 11,189 | 99 | 1 | 1,623, 641 of 7,663 |

Some of the ways that lost the mark are closed to bicycles anyway (134 in
Lisbon are `access=customers`, `bicycle=no`). The ways that gained it are
`bicycle=private`, `destination` or `customers`. Dubai's gates are 955
community gates tagged `access=private`, `motorcar=yes`, `bicycle=yes`; the
roads behind them stay private, and no leg moved.

The gate's own legs move too, so the gate was run with the changed rules
before any planet is built with them. A screen on x8 first asked for every
leg of [elevation-probes.json](elevation-probes.json), in both gate
profiles and for hilly cities with `use_hills` 0 and 1, as served and with
both penalties at 0: 50 of 284 routes took another line, an upper bound,
since the rule clears only some of the marks. Ten cities that count toward
a target had such a leg: Lisbon, San Francisco, Zurich and Stuttgart among
the hilly ones, and Amsterdam, Berlin, London, Munich, Calgary and Buenos
Aires. Each was one run of `builder/rehearse.sh --radius 400 --terrain`
with the six sources, from Geofabrik's extracts of 2026-12-01. Amsterdam's,
Berlin's, London's, Munich's, Stuttgart's and Paris's are the files that
gave x8's rows with x8's rules (see
[Every gate city as a sample](#every-gate-city-as-a-sample)). The last
column counts the routes whose length is not x8's. It mixes the rule with
the map edits made since x8's snapshot of 2026-11-16, which alone made
three of Berlin's routes 13 to 29 m longer.

| City | Changed rules: routes, median, longest, median 6%+ share | x8 | Routes that differ from x8's |
|---|---|---|---|
| Lisbon | 8, +2.0%, +27.2%, 24%; `use_hills` 2 of 4, climb saved 15 m, 6%+ share saved +15 points | 8, +1.6%, +40.8%, 42%; 2 of 4, 11.5 m, +16 points | 10 of 16 |
| San Francisco | 8, +0.8%, +3.5%, 21%; 2 of 4, 6.5 m, +9 points | 8, +0.8%, +3.4%, 20%; 2 of 4, 4.5 m, +9 points | 16 of 16 |
| Zurich | 8, +0.4%, +25.9%, 11%; 2 of 4, -2 m, +11 points | 8, +0.4%, +17.5%, 10%; 2 of 4, 1.5 m, +9 points | 5 of 16 |
| Stuttgart | 2, -0.9%, +1.7%, 31%; 1 of 1, 1 worse, -5 m, -6 points | 2, -1.3%, 0.0%, 31%; 1 of 1, 1 worse, 15 m, -3 points | 4 of 4 |
| Amsterdam | 10, 0.0%, +1.6%, 0% | 10, 0.0%, +0.2%, 0% | 11 of 20 |
| Berlin | 8, 0.0%, 0.0%, 0% | 8, 0.0%, +0.3%, 0% | 12 of 16 |
| London | 4, 0.0%, 0.0%, 0% | 4, 0.0%, 0.0%, 0% | 2 of 8 |
| Munich | 2, 0.0%, 0.0%, 0% | 2, 0.0%, 0.0%, 0% | 4 of 4 |
| Calgary | 4, 0.0%, 0.0%, 0% | 4, 0.0%, 0.0%, 0% | 8 of 8 |
| Buenos Aires | 8, 0.0%, +0.3%, 2% | 8, 0.0%, +0.3%, 2% | 7 of 16 |
| Paris | 4, 0.0%, 0.0%, 0% | 4, 0.0%, 0.0%, 0% | 0 of 8 |
| Dubai | 6, 0.0%, 0.0%, 0% | 6, 0.0%, 0.0%, 0% | 0 of 12 |

- **Every sample but Stuttgart's meets the targets by itself.** The flat
  cities' rows hardly move: a route moves on both graphs alike, and the
  longest graded route is 1.6% longer than its ungraded twin, in Amsterdam.
- **Hill avoidance holds.** The same legs change with `use_hills` as on x8:
  2 of 4 in Lisbon, San Francisco and Zurich and Stuttgart's one, so 10 of
  the gate's 17 hilly legs with Wellington's three, where no leg moved. Over
  those ten the hill-avoiding route has 7.2 points less of its length on
  6%+ grades at the median, as on x8. Stuttgart's leg reads worse, at -6.2
  points against -3.5, and Zurich's to ETH Hönggerberg goes from +3.3 to
  -0.2; Zurich's to Fluntern goes from +15.1 to +22.5, and the other seven
  stay within 2 points.
- **Stuttgart misses alone, as its x8 row would.** A sample is judged on its
  own legs, and Stuttgart has one hilly leg whose hill-avoiding route reads
  steeper; x8's -3 points would miss the same way. The planet gate takes the
  median over every hilly leg that changes.
- **The planet gate, projected, meets the targets.** x8's gate report with
  these twelve cities' rows in place of its own, summarised by
  `compare_elevation.py summary`, meets every target. It is a projection:
  the next planet has newer roads and grades Japan from GSI's tiles, and the
  report-only boxes Okutama, Shiiba and Koya, where the screen moved five
  routes by up to 0.6%, were not built again.
- **Both graphs of every run record the same rules.** The manifests name the
  two changes and the rules' SHA-256 `243863bd…`, 85,740 bytes, and each
  build's self-check asked its 31 questions.

The scripts, each city's gate report, survey, way tags, edge marks and
counts, x8's gate report and the projected one are on Chris's Mac under
`~/Library/Application Support/OpenBikeComputer/bicycle-private-access-20261202/`.
The first round, with the private rule alone, is not kept: its Lisbon rows
equal the final ones, and Florence's survey had 21 legs on another line, one
of them longer.

### English street names

On 2026-12-02 a phone check of Create a Route showed instructions in Dubai
naming streets in Arabic alone, which many riders there cannot read and the
Bicino, whose fonts hold ASCII, cannot draw
([#1000](https://github.com/seichris/open-bike-computer/issues/1000),
finding 9). In Tokyo and Riyadh the same request named every street twice,
"Turn left onto 外堀通り/Sotobori Street/405.".

- **The cause is the country's language list.** Valhalla reads a way's
  `name` and every `name:<language>`, and keeps the values whose language is
  on the list its administrative database holds for the country: `ja;en` in
  Japan, `ar;en` in Saudi Arabia, `ar` alone in the Emirates. A value of
  `name` itself carries no language and is always kept. So `name:en` is
  stored in Tokyo and dropped in Dubai, Moscow, Seoul and Athens.
- **Adding English to every list is not the fix.** A statement on the
  administrative database could do that, and it would also give a second
  name to every street of a Latin-script country whose `name:en` differs
  from its name, such as "Václavské náměstí/Wenceslas Square". Riders read
  those names as they stand.
- **The rule adds the English name to `name`, for names in another script
  alone.** [graph_lua.py](graph_lua.py) changes one rule, in every build:
  when a way's `name` holds a letter of another script and no Latin word, it
  gains the way's `name:en` as a second value, or else its `int_name`, when
  that one holds a Latin word and no letter of another script. Lua reads the
  name as bytes, so a script is told by the first byte of its letters in
  UTF-8, and a Latin word is two ASCII letters in a row: the G of "G15沈海高速"
  is none, and Vietnamese's and Czech's letters are Latin. Valhalla stores
  and prints both names, and the route service keeps the one the rider
  reads (see
  [Street names in the rider's script](../../docs/bicycle-routes.md#street-names-in-the-riders-script)).
  The change is in no serving graph: it takes effect with the next refresh
  (see [When to refresh](refresh-runbook.md#when-to-refresh)).

Which tag holds the readable name was counted first, on the named highway
ways of a box of about 4 km around the centre of 19 cities, from the
Overpass API on 2026-12-09:

| City | Named in another script alone | With `name:en` | Else with `int_name` | With neither |
|---|---|---|---|---|
| Abu Dhabi | 2,281 | 100% | 0% | 0% |
| Doha | 2,999 | 100% | 0% | 0% |
| Cairo | 4,061 | 100% | 0% | 0% |
| Tel Aviv | 2,556 | 99% | 0% | 1% |
| Sofia | 3,516 | 97% | 1% | 2% |
| Tbilisi | 1,271 | 96% | 0% | 4% |
| Kyiv | 1,148 | 95% | 0% | 5% |
| Shanghai | 1,777 | 95% | 0% | 5% |
| Bangkok | 2,360 | 91% | 0% | 9% |
| Seoul | 3,364 | 89% | 0% | 11% |
| Almaty | 1,077 | 87% | 0% | 13% |
| Moscow | 1,896 | 65% | 1% | 34% |
| Taipei | 3,805 | 59% | 0% | 41% |
| Beijing | 794 | 58% | 4% | 38% |
| Osaka | 1,930 | 50% | 0% | 50% |
| Tehran | 3,512 | 29% | 0% | 71% |
| Athens | 5,092 | 1% | 54% | 45% |
| Belgrade | 2,526 | 1% | 99% | 0% |

Delhi's streets are named in Latin script (1 of 846 is not). A transcription
tag such as `name:uk-Latn` or `name:ja-Latn` is common in Kyiv (93%) and
Osaka (38%), and nearly every street that has one has `name:en` too, so the
rule does not read it.

The rule was then run on tags alone, through the LuaJIT the image's Valhalla
links. `graph_lua.py` keeps 20 such questions as `CASES` and asks them
before it writes the rules of a build:

| Tags of a way | `name` after |
|---|---|
| `name=شارع اليمامة`, `name:en=Al Yamamah Street` | شارع اليمامة;Al Yamamah Street |
| `name=Ερμού`, `int_name=Ermou` | Ερμού;Ermou |
| `name=Тверская улица`, `name:en=Tverskaya Street`, `int_name=Tverskaya ulitsa` | Тверская улица;Tverskaya Street |
| `name=中山路`, `name:en=中山路`, `int_name=Zhongshan Road` | 中山路;Zhongshan Road |
| `name=G15沈海高速`, `name:en=G15 Shenhai Expressway` | G15沈海高速;G15 Shenhai Expressway |
| the same for Thai, Hangul, kana and Georgian names | both |
| `name=شارع اليمامة`, `name:ar=شارع اليمامة` | unchanged |
| `name=中山路`, `name:en=中山路 Zhongshan Road` | unchanged |
| `name=Václavské náměstí`, `name:en=Wenceslas Square` | unchanged |
| `name=Đường Nguyễn Huệ`, `name:en=Nguyen Hue Street` | unchanged |
| `name=海輝道 Hoi Fai Road`, `name:en=Hoi Fai Road` | unchanged |
| `name=Rue 12 زنقة`, `name:en=Street 12` | unchanged |

Three cities were then built twice from the same roads on a laptop, without
elevation, through `prepare_sample.py` and `build_graph.py --sample`: with
the rules of the main branch at `340c5de1` and with the changed ones. Both
graphs of a city were served and asked for the same 80 random Everyday legs
in a box over the city (seed 20261209), in `en-US`. The extracts are
Geofabrik's of 2026-12-08: the GCC states (`3826571a0ed2`), Kanto
(`dd4f7d64a2f3`) and Belarus (`12f5ad63b766`). Minsk is not one of the
sample cities of `elevation-probes.json`; its box, 27.42 to 27.70 east and
53.84 to 53.96 north, was passed with `--probes`. It was added after the
review of the change asked what a list of two languages without English
does.

| | Dubai (list: `ar`) | Tokyo (list: `ja;en`) | Minsk (list: `ru;be`) |
|---|---|---|---|
| Highway ways, of them named | 101,678, 18,186 | 124,245, 13,158 | 125,612, 10,208 |
| Named in another script alone | 16,089 | 12,275 | 10,186 |
| Of those, ways whose `name` gains a value | 16,031, all from `name:en` | 7,944, all from `name:en` | 9,897: 148 from `name:en`, 9,749 from `int_name` |
| Archive before and after | 41,000,960 and 41,216,000 bytes | 49,981,440 both | 47,431,680 and 47,564,800 bytes |
| Legs with a route on both graphs | 68 (12 on neither) | 80 | 80 |
| The same line and the same maneuvers | 68 | 80 | 80 |
| Maneuvers, of them listing street names | 1,129, 340 | 977, 311 | 1,733, 105 |
| Listing names in the local script alone, before and after | 220, 8 | 135, 135 | 105, 15 |
| Maneuvers that list a name twice | 0 | 0 | 0 |
| Instructions with a letter outside Latin as the service gives them to an `en-US` reader, before and after | 345, 7 | 101, 101 | 105, 17 |
| Instructions that differ for a reader of the local script | 5 for `ar` | 0 for `ja-JP` | 0 for `ru-RU` |

- **Dubai's streets get both names.** "Turn right onto شارع جميرا/D94."
  becomes "Turn right onto Jumeira Street/شارع جميرا/D94.", which the
  service gives an English or German reader as "Turn right onto Jumeira
  Street/D94." and an Arabic reader as before. Valhalla lists the English
  name first there. The seven instructions left are streets with no
  `name:en` ("شارع 24") and a sign that names its destinations in both
  scripts.
- **Where English is on the list nothing changes.** In Tokyo no maneuver
  gained, lost or repeated a name: Valhalla finds the added value among the
  names it keeps anyway. One instruction lists the same three names in
  another order. The 135 maneuvers with a Japanese name alone are streets
  with no `name:en`.
- **A list of two local languages keeps both names and gains the third.**
  Minsk's streets are named in Belarusian and in Russian, and their
  `int_name` is the Belarusian name in Latin letters. "Turn right onto
  вуліца Лазо/улица Лазо." becomes "Turn right onto vulica Lazo/вуліца
  Лазо/улица Лазо.": an English reader gets "vulica Lazo", and a Russian
  reader the same text as before in all 1,733 instructions. One maneuver
  along the ring road, whose ways are named by the kilometre ("МКАД, 40-ы
  кіламетр"), now lists the one name its ways share, "MKAD"; its
  instruction, an exit by its sign, is the same.
- **No route moved.** Names do not enter the cost of an edge, and all 228
  legs took the same line with the same maneuvers on both graphs.
- **Valhalla's own wording follows the names.** Of the five instructions
  that differ for an Arabic reader, one gains a "Continue on" because the
  street's ways do not all carry the same English name, one roundabout is
  no longer called by a name that is now also its exit's ("Enter Al Sohool
  Street and take the 3rd exit onto شارع السهول." becomes "Enter the
  roundabout and take the 3rd exit"), and two ramps name the sign's entries
  that match the road ahead ("Take the D77 (East)/Manama Street exit"
  becomes "Take the Manama Street exit"), as Valhalla does wherever a sign
  and a street share a name. One sign that printed both names of its street
  now shows the Arabic one alone.
- **Valhalla's spoken text names two names, and the added one is the first
  of them.** Where it said "Падлесная вуліца, Подлесная улица" it says
  "Padliesnaja vulica, Падлесная вуліца". The route service does not pass
  that text on: it returns the written instruction, with the names the
  rider reads.
- **A name written as two gets two.** Palm Jumeirah's fronds are named
  "شارع آل فارا - السعفة L", which Valhalla splits at " - " as it does a
  bilingual name. The English name "Al Fara - Frond L Street" is split the
  same way, and an English reader gets "Al Fara/Frond L Street".
- **What it does not reach.** A street with neither tag keeps one name, as
  half of Osaka's and most of Tehran's do; the app spells such a name in
  ASCII for the Bicino. Names of junctions and on signs come from nodes and
  from `destination` tags, which this rule does not read. The rule also
  does not see a name written only in letters whose UTF-8 form begins with
  the byte 226, which punctuation shares with Tifinagh, or with 238 and
  higher, which are compatibility forms and rare Han characters: of the
  535,541 named highway ways of the three extracts, none is such a name.
- **The planet graph grows by well under 1%.** Dubai's archive, where nine
  streets in ten gain a name, is 0.5% larger; the rule adds 221 kB of names
  there, 132 kB in Tokyo, where Valhalla already stored them, and 198 kB in
  Minsk, whose archive is 0.3% larger.
- **Both graphs of a city record their rules.** The manifests name the
  changes; the changed rules are 86,174 bytes, SHA-256 `d3e582cb…`, and
  86,255 bytes with `--all-bridges`, and each build's self-check asked its
  45 questions.

The scripts, the three cities' comparisons, counts, manifests and build logs,
the changed rules and the tag survey are on Chris's Mac under
`~/Library/Application Support/OpenBikeComputer/create-route-check-20261202/street-names-20261209/build-rule/`.
