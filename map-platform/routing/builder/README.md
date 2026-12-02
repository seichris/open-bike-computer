# Planet builder

These scripts build the whole-planet bicycle graph on a temporary Google Cloud
VM, from the download to the elevation gate, with nobody watching. The
[refresh runbook](../refresh-runbook.md#build-on-an-ephemeral-vm) has the
procedure. This page says what each piece does and how it fails.

The planet builds of 2026-11-24 to 2026-11-26 were run from scripts written
by hand on the builder and deleted with it. Each failure of those runs has a
guard here (see [Past failures](#past-failures-and-what-covers-them)).

## What runs where

| File | Runs on | What it does |
|---|---|---|
| `provision.sh` | where `gcloud` is signed in | Prints, and with `--create` runs, the commands for the job's network, firewall rule and VM. `--host-key` reads the VM's SSH host key from its serial console. `--cache-reader` lets the VM read kept elevation tiles. |
| `cache-access.sh` | the same place | Prints, and with `--create` runs, the commands for the one service account that may read the bucket of kept elevation tiles. |
| `teardown.sh` | the same place | Prints, and with `--delete` runs, the deletion, then fails unless nothing is left. |
| `setup.sh` | the builder, piped over SSH | Masks package upgrades, installs packages, stripes the local SSDs, checks out the tools at one commit, writes `builder.env`, installs the chain. |
| `install-chain.sh` | the builder | Installs the systemd units and, with `--start`, starts the chain. |
| `units/` | the builder | One unit per stage, the result unit and the sampler. |
| `run_stage.py` | the builder | Runs one stage and records its state. |
| `stages/` | the builder | The stage scripts. |
| `chain_state.py` | the builder | Reads the stages' markers, prints the chain's state, writes `export/result.json`. |
| `qualification.py` | the builder | Judges one archive's probes. |
| `elevation_cache.py` | the builder; `verify` and `pack` anywhere | Restores kept elevation tiles from their bucket and checks every tar and every tile against the pinned record. |
| `sampler.sh` | the builder | Scratch and memory use every 30 seconds, with their peaks. |
| `authorize-export-key.sh` | the builder | Lets one SSH key read `export/` with rsync and nothing else. |
| `builder_status.py` | the map VPS, or a laptop | Asks the builder for the chain's state. |
| `watch_serial.py` | where `gcloud` is signed in | Follows the chain's units on the builder's serial console, without SSH, and keeps a log and a state file. |
| `rehearse.sh`, `rehearse.py` | any machine with Docker | Runs the chain on one city sample, without systemd or a builder. |
| [`elevation-cache-proposal.md`](elevation-cache-proposal.md) | | The elevation tiles kept in a bucket since 2026-11-26: what is kept, what it costs and why. |

Every path on the builder is absolute and below `/srv/bicino-routing-scratch`:

- `builder.env`: the run's settings, read by systemd and by the scripts.
- `tools/repo/`: the tools, checked out at the run's commit.
- `input/`, `elevation-raw/`, `elevation/`, `audit/`, `build/planet-ungraded/`, `build/planet-graded/`: the work.
  `elevation/` holds the tiles the graded graph is built with. With
  terrain sources these are the hybrid, and `elevation-opened/` and
  `elevation-terrain/` hold the opened Copernicus tiles and the terrain
  tiles it is made of. `elevation-terrain-files/` holds the terrain
  sources' files fetched from their copy in the elevation bucket.
- `export/`: everything the VPS may read. `result.json`, `chain/` (markers), `logs/` (one log per stage and the sampler's series), `evidence/` (probe reports, the gate report, the [terrain scan](#terrain-scan), manifests), and `ungraded/` and `graded/` (each archive's manifest and a hard link to the archive).

## The chain

```text
images ──┬─ inputs ───────────────────────────────┬─ qualify-ungraded ─┐
         ├─ elevation ─┬─ crossings ─┐            │                    │
download ┼─────────────┴─────────────┴─ build-graded ─ qualify-graded ─┴─ gate ─┬─ result
         └─ build-ungraded ───────────────────────┘                             │
                                        build-graded ── terrain-scan ───────────┘
```

The crossings stage needs the download and the hybrid tiles, and the graded
build waits for it. The terrain scan needs only the graded build, and
nothing waits for it but the result.

| Stage | Work | Time on a `c4-highmem-24-lssd` |
|---|---|---|
| `images` | Pull the pinned Valhalla and map-platform images. | 1 min |
| `download` | Download the planet, check its published MD5, record its SHA-256. | 35 min |
| `inputs` | Download the pinned Natural Earth layers and write the audit's inventory. | 1 min |
| `elevation` | Write the raw Copernicus tiles, then open them. With `--terrain`, also read the terrain sources, write their tiles and the hybrid. Runs `build_elevation.py` up to four times: each run resumes from the receipts. With `--elevation-cache`, [kept tiles are restored first](#kept-elevation-tiles) and only the rest is built. | 2 h 20 min without a terrain source and without kept tiles |
| `build-ungraded` | `build_graph.py --coverage planet`, with `--all-bridges` when the run has a terrain source. | 3 h 25 min alone, 4 h 50 min beside the graded build |
| `crossings` | With terrain sources: find every crossing inside a terrain source's area and rewrite the planet so that Valhalla grades each false step at a crossing from its ends; see [Crossings](#crossings). | 3 h 3 min and 2 h 58 min on the builds of 2026-11-30 and 2026-12-01 |
| `build-graded` | The same with `--elevation`, and with terrain sources the crossings stage's roads (`--crossings-from`). | 4 h 50 min |
| `qualify-ungraded`, `qualify-graded` | Smoke probes, cross-border probes, the territory audit and the profile probe, with no network. | under 1 min each |
| `gate` | Serve both archives and run `compare_elevation.py` over every city. | 1 min |
| `terrain-scan` | With terrain sources: look for artifacts in the terrain tiles and measure the graded graph's edges beside them; write the [terrain report](#terrain-scan). | 29 min on both of those builds |
| `result` | Write `export/result.json` and link the archives into `export/`. | seconds |

The other times are from the 2026-11-25 and 2026-11-26 builds, which had no
terrain source: that chain took about 7.5 hours. With five terrain sources,
kept tiles and the crossings stage, the builds of 2026-11-30 and 2026-12-01
took 10 h 11 min and 9 h 20 min: `elevation` 2 h 11 min and 1 h 25 min,
`build-ungraded` 4 h 13 min and 4 h 12 min, `build-graded` 4 h 28 min and
4 h 27 min (see the
[refresh history](../refresh-history.md#planet-build-of-2026-11-30)). Without
`--opening-radius` the run builds only the ungraded planet: `elevation`,
`build-graded`, `qualify-graded`, `gate`, `crossings` and `terrain-scan` are
skipped, and it takes about 4 hours. Without `--terrain`, `crossings` and
`terrain-scan` are skipped.

`--terrain usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127` grades with the hybrid: the terrain
sources of [elevation-sources.json](../elevation-sources.json) where they
have data, the opened Copernicus tiles elsewhere (see
[Build and release](../README.md#build-and-release)). A build uses every
source of that list but those it holds back (`heldBack`; none since
2026-12-01), so `--terrain` names them all, in the list's order.
`setup.sh` and every stage check that before they do anything, with the
approval, the area and the catalog each source pins: a run that names
others, fewer or another order never starts. The run then differs in three
ways:

- **The elevation stage does more.** It writes 3,197 terrain tiles for
  North America: it downloads 3DEP's 954 tiles that have a Copernicus cell,
  364 GB, reads the part of the MRDEM-30 object under each of 2,338 cells,
  about 60 MB of pixels a cell, cuts both to their areas, and blends 26,475
  cells. Europe adds 848 of Sonny's tiles, 4.1 GB of zips, each cut to its
  countries, and New Zealand 60 cells read from LINZ's 424 sheets at their
  8 m overview. A LINZ worker holds a cell's mosaic of 8 m pixels: up to
  605 MB, with a peak of 2.2 GB in a laptop test of Wellington's cell.
  Hong Kong adds 2 cells and Japan 122, kept as HGT tiles in the
  elevation bucket, made once from CEDD's lidar and GSI's tiles. The stage first fetches Sonny's zips and the
  kept tiles from their copies in
  `gs://bicino-routing-elevation` into `elevation-terrain-files/`, with the
  same account and token as kept tiles (see below), and keeps each only
  with the size and SHA-256 its catalog pins. A zip it could not fetch, and
  every zip when the builder has no account, is downloaded from Google
  Drive instead; the log says how many (`terrain files: ...`). A kept tile
  has no other source: when one cannot be fetched the stage stops before
  the build starts, rather than fail Hong Kong's cells after hours of
  others. For the same reason `BICINO_TERRAIN_MIRROR_ENDPOINT=none`, which
  reads every file from its origin, is refused while the list holds a kept
  source; a rehearsal may name a local stand-in, `http://127.0.0.1:PORT`. A laptop has no
  service account, so a rehearsal of a kept source needs the tiles in
  `ROOT/elevation-terrain-files/` first: `elevation_cache.py fetch-terrain
  --token-file` with a token of your own fetches them. The North
  American part ran on a builder on 2026-11-27 (see the refresh history's
  [planet gate for the hybrid](../refresh-history.md#planet-gate-for-the-hybrid-of-2026-11-27)),
  and Sonny's, LINZ's and CEDD's on the builds of 2026-11-28, 2026-11-30
  and 2026-12-01; GSI's ran on 2026-11-28 only. MRDEM-30 is read from one object
  in `ca-central-1`; a build stops when its size or ETag is no longer the
  pinned one, or when a zip of Sonny's is not the one its catalog pins. A terrain worker holds a whole 3DEP tile: in the Chicago
  rehearsal the container with three workers peaked at 3.8 GiB, about
  1.3 GiB a worker, which is 26 GiB for 20 jobs. The stage keeps three more
  things on scratch: the opened tiles (84 GB at 400 m), the terrain tiles
  and up to 0.5 GB per job of downloads in flight. The 2026-11-25 run
  peaked at 1,225 GB of the 1,500 GiB.
- **Both graphs are built with `--all-bridges`**, the ungraded one too, so
  that the two differ in elevation alone. Every build also reads private
  access from the tags that apply to a bicycle (see
  [graph_lua.py](../graph_lua.py)). The gate stage first compares the
  tagging rules both manifests record and fails when they differ.
- **The gate's source is named**
  `usgs-3dep-13+nrcan-mrdem-30+sonny-dtm-europe-1s-v25+linz-nz-lidar-1m-dem+cedd-hk-lidar-dtm-2020+gsi-japan-dem5a-dem10b-20261127-over-opened-400`.

A stage starts when every stage it needs is done or skipped. systemd orders
the units and starts independent stages together; `run_stage.py` enforces the
rule itself, so it also holds when a unit is started by hand.

A stage's containers are not in its unit's control group. `run_stage.py`
removes them before and after the stage, and when systemd had to end it,
and then the networks the stage created. It finds them by their label,
`bicino.stage=STAGE@SCRATCH` with the scratch directory's path, or
`bicino.work=DIRECTORY` for a graph build, with the directory as the builder
names it: `build_graph.py` keeps a symbolic link in that path. So it finds
only what belongs to its own scratch directory, whatever else runs on the
same Docker host. A
container or a network that a stage names ends in the
run's id, the number `printf %s SCRATCH | cksum` prints first. On the builder
`docker ps` shows `bicino-elevation-667907303`,
`bicino-gate-graded-667907303` and `bicino-profiles-graded-667907303`.

Each stage's state is in `export/chain/STAGE.json`:

```json
{"stage": "elevation", "state": "failed", "attempt": 1,
 "startedAt": "2026-11-26T05:44:11Z", "finishedAt": "2026-11-26T06:21:38Z", "seconds": 2247,
 "exitStatus": 1, "reason": "the stage script exited with status 1",
 "log": "logs/elevation.log", "logTail": ["..."],
 "settings": {"BICINO_MAP_PLATFORM_IMAGE": "ghcr.io/...", "BICINO_OPENING_RADIUS": "400", "BICINO_SAMPLE_CITY": ""},
 "toolsCommit": "f3ec4e42..."}
```

`state` is `running`, `done`, `skipped` or `failed`. While a stage runs, its
wrapper holds a lock. A marker that says `running` without the lock is
reported as `interrupted`: the wrapper was killed, or the machine restarted.

A second wrapper for a running stage waits 15 seconds for the lock and then
leaves with status 75. That happens when a unit is started while a wrapper
that was started by hand runs its stage, or when a second rehearsal is
started on a scratch directory. systemd runs the unit's `ExecStopPost`,
`run_stage.py --finalize`, after that wrapper too, as after every stop of
the unit. So `--finalize` takes the lock before it removes anything. While
the stage's own wrapper holds it, `--finalize` leaves the stage and its
containers alone. Once that wrapper is gone without a result, the same call
removes what it left and records the stage as failed.

`settings` are the settings the stage's work depends on, its own and those of
the stages it needs: the planet snapshot, the opening radius, the terrain source, the sample
and, for the stages that run it, the map-platform image. A finished stage whose settings differ from
`builder.env` is reported as `stale` (see
[Build again with other settings](#build-again-with-other-settings)).

The chain's state is one of:

| State | Meaning |
|---|---|
| `not-started` | No stage has a marker. |
| `running` | A stage is running, or the next is about to start. |
| `failed` | A stage failed, was interrupted or is stale. Stages that need it are `blocked` and never start. A stage that does not need it and was already running finishes its own work, so that a retry has less to do. |
| `stalled` | Nothing is running, nothing failed, and stages are still waiting for more than two minutes. systemd is not driving the chain. |
| `complete` | Every stage is done or skipped. `verdict` is the gate's answer: `met`, `missed`, or `not-run` for an ungraded build. |

A gate that misses a target is a complete chain with the verdict `missed`,
not a failed stage. The gate stage fails only when the comparison could not
be made.

`export/result.json` is rewritten at every change, so it always holds the
current state. Once the chain ends it also holds both archive manifests, both
elevation manifests, each archive's qualification summary and the gate
summary, with `"final": true`.

## Crossings

A terrain model holds the ground under a bridge's deck and the channel a
stream cuts through a road's fill, so a road beside a bridge or over a
culvert reads a step it does not have. On 2026-11-27 that was 11,136 false
steps in the 3DEP and MRDEM-30 areas alone, and `build_graph.py
--crossings` was chosen to fix them (see
[False steps at crossings](../refresh-history.md#false-steps-at-crossings)).
The `crossings` stage does it for the planet, in the map-platform image,
which has the pyosmium, numpy and Shapely this host lacks, with no network
(`crossing_stage.py`):

1. `osmium tags-filter` keeps ways tagged highway or waterway and nodes
   tagged ford, the only objects `crossing_steps.py` reads.
2. The terrain tiles' `cells.txt` (the cells this build gave terrain posts)
   are grouped into 4-degree blocks; blocks that touch make a region.
   `osmium extract` cuts each region, then its blocks, 0.05 degrees wider on
   each side, with complete ways, so a site near a block's edge is found
   whole in both and taken once.
3. `crossing_steps.py sites` finds each block's sites, `BICINO_CROSSING_JOBS`
   (6) at a time, inside the terrain sources' areas.
4. `crossing_split.py` reads every site's profile from the hybrid tiles,
   cuts and tags the roads to grade, and writes the planet once more with
   `osmium apply-changes` into `crossings/roads-crossings.osm.pbf`.

`crossings/crossings.json` names the planet, the hybrid's manifest and the
rewritten roads by SHA-256, and counts the sites found and fixed.
`build_graph.py --crossings-from` refuses roads made of another planet or
other tiles, and the graded manifest carries the record as `crossings`. The
ungraded twin is built from the download as before: the cuts and the
`bridge=yes` stretches change no route, since bicycle costing does not read
the bridge flag. The record and `fixed-sites.json.gz` are copied to
`export/evidence/crossings/`, and the stage's last line says, for example:

    crossings: 1806 terrain cells, 140 blocks, found {...}; 74561 sites fixed, ...

The stage needs about 150 GB of scratch beyond the planet's: the filtered
planet, the extracts (deleted before the split) and the rewritten planet.

A city sample that no terrain source covers, such as Buenos Aires, Dubai,
Singapore or Shanghai, has terrain tiles whose `cells.txt` lists no cell.
The stage then finds no crossing and hands the sample's roads on unchanged,
with a record that says `0 terrain cells`, and the terrain scan scans no
cell. A planet whose list is empty fails both stages.

On 2026-11-28 Pittsburgh ran through the chain with all six terrain sources
at 400 m. Its 12 terrain cells made 4 blocks; the city lies on the block
edge at 80 degrees west, so two blocks found its sites (270 and 227), and
the split took each once. The stage took 7 seconds and fixed 50 sites: 93
ways cut, 163 pieces graded from their ends, 82 new nodes, 99 new ways and
118 relations given the pieces, the numbers of the sample cut by hand on
2026-11-27. The graded manifest's `crossings` names the sample's roads and
the hybrid's manifest, and the gate met its targets: 8 routes, the longest
0.1% longer, no detour, where the hybrid without the fix makes the Panther
Hollow Bridge leg a 6.5% detour. The first attempt failed in the image's
Python 3.10, which the laptop's tests did not catch; a test now parses the
stage's tools as Python 3.10.

## Terrain scan

Every lidar terrain model brings its own artifacts: MRDEM-30 has pits a few
pixels wide on lakes and farmland, 3DEP blocks of zero heights on a plain and
on a reservoir. The hybrid carries a terrain post unchanged wherever the
terrain has one, so the graded graph stores such a pit as a grade. On the
first hybrid planet (2026-11-27) they were found by hand, with scratch
scripts run on the builder and a laptop after the chain: 61 public-road ways
with a false step, 5 of them at pit artifacts (see
[Planet gate for the hybrid](../refresh-history.md#planet-gate-for-the-hybrid-of-2026-11-27)).
The `terrain-scan` stage now does the same on every graded build with
terrain sources. It runs [`terrain_artifacts.py`](../terrain_artifacts.py)
three times:

1. `scan`, with no network, over every cell that has a terrain, an opened
   and a hybrid tile. It counts the terrain posts more than 20, 50, 100 and
   200 m below opened Copernicus, everywhere and where that surface is flat,
   and lists the closed hollows: hybrid posts that are terrain posts and lie
   30 m or more under ground on all eight sides within about 370 m. A
   hollow that lies less than 20 m further under opened Copernicus than the
   ground around it is left out, because Copernicus shows it too: valleys,
   mines and quarries. A hollow is steep when two neighbouring posts of it
   differ by 20 m or more, and an **artifact candidate** when it is a steep,
   narrow hole in level ground: the ground around it spreads 25 m at most,
   and less than 1% of a box about 2.5 km across lies more than 30 m under
   the box's median. The pits found by hand lay in ground spread 3 to 22 m,
   canyons in 138 to 369 m; a lidar pit took under 1% of such a box, a mine
   or a quarry 2 to 45%. A floor at 0 m or below with ground 100 m higher
   around it is a candidate however wide: a block of zero heights, as 3DEP
   has on a plain in South Dakota.
2. `roads`, against the graded archive, which the stage serves on an
   internal network of its own. For every steep hollow it asks `/locate`
   with bicycle costing for the edges around it and reads the heights along
   each edge within 60 m of the hollow, as they are and with the hollow
   filled. A **false step** is a dip of 5 m or more that reads 30% or more
   over 30 m, and 20% or less filled. On the hand count's measurements this
   rule gives its 61 ways. Bridges and tunnels are counted apart, because
   Valhalla grades them from their ends, which leaves 59 of them.
3. `report`, which writes the short report.

The report is in three places:

- `export/evidence/terrain-scan/terrain-report.md`, for people: artifact
  candidates per source, ways with a false step by road class and paved or
  unpaved, the worst public roads with coordinates and the slopes the graph
  stores, and the deepest candidates with coordinates. `terrain-report.json`
  holds the same.
- `export/result.json` under `terrainScan`, once the stage is done.
- A line of the status, so `builder_status.py` shows it:

  ```text
    terrain scan: 1 artifact candidate (nrcan-mrdem-30 1); 1 public-road way with a false step (1 paved, 0 unpaved)
  ```

Beside the report, `scan.json` holds every cell's counts, `pits.jsonl.gz`
every steep hollow with the patch of the hybrid around it, and
`roads.json.gz` every edge measured, with the shape of each that has a false
step.

**The report informs.** What it finds never fails the stage or the chain.
The stage fails only when the scan could not be made: a tile set is
missing, the service does not answer, or a `/locate` lookup failed four
times. The report is still written then and names the lookups that failed.
The gate does not wait for the scan, so a chain whose scan failed is
`failed` and still says what the gate found (`chain: failed, gate met`). To
run the scan again, delete `export/chain/terrain-scan.json` and start the
chain.

**What it does not find:** a hollow within 12 posts of a tile's edge on
that side; most of a hollow wider than about 740 m, whose rim posts are
compared with more of the hollow and so read as shown by Copernicus;
hollows less than 30 m deep; and open channels: a river under a bridge
whose deck the lidar removed is not closed. A candidate is not a verdict
either: a sinkhole or a pond in level ground looks the same.

**Time.** The scan uses `BICINO_ELEVATION_JOBS` workers, 20 on the builder.
A cell took 2 seconds and 1.1 GB on a laptop, so 20 workers need about
22 GB. By hand on 2026-11-27 the same reads took about 25 and 5 minutes at
4 cores for the 3,197 terrain cells, and the lookups of 63,989 steep
hollows 286 seconds at 4 at once. On the builders of 2026-11-30 and
2026-12-01 the stage took 29 minutes; its unit allows 3 hours.

## Kept elevation tiles

The bucket also holds, since 2026-11-27, the hybrid tiles and the terrain
tiles of the first hybrid build, pinned by
[releases/elevation-cache-2026-11-27.json](../releases/elevation-cache-2026-11-27.json).
No stage restores those yet (see
[what is kept](elevation-cache-proposal.md#kept-since-2026-11-27)); what
follows is about the Copernicus sets.

The raw Copernicus tiles and the tiles opened at 400 m take 2 hours
20 minutes to make and come out the same on every build. Those of the
2026-11-26 builder are kept in `gs://bicino-routing-elevation`, pinned by
[releases/elevation-cache-2026-11-26.json](../releases/elevation-cache-2026-11-26.json)
(see [what is kept](elevation-cache-proposal.md#what-is-kept)). A build
restores them when it is asked to:

```sh
provision.sh ... --cache-reader bicino-routing-builder@chiho-prod.iam.gserviceaccount.com
setup.sh ... --opening-radius 400 --elevation-cache elevation-cache-2026-11-26.json
```

The `elevation` stage then restores the record's `raw` set into
`elevation-raw/` and, if the record keeps a set `opened-RADIUS` for the
run's radius, that set into `elevation/` (`elevation-opened/` under a terrain
source). `build_elevation.py` runs afterwards as always. It finds a receipt
for every restored cell, builds none of them and writes the manifests. With
a terrain source it still downloads the terrain tiles and blends the hybrid.
With a radius the record does not keep, it opens the restored raw tiles.

**What is checked.** Nothing is taken on the bucket's word:

- Every tar must have the size and SHA-256 the record pins.
- `elevation-manifest.json` must hash to the record's `manifestSha256`, and
  `cells.txt` to the `cellListSha256` of the record and of the manifest.
- Every tile is unpacked, hashed and compared with its line in `cells.txt`
  before it is written. Every cell must have a receipt that names the same
  tile. No cell may be missing or extra, and a tar may hold nothing but its
  own band's tiles.
- A set is assembled beside its directory, in `elevation-raw.restoring/`,
  and moved in only when all of it has passed. It is restored only into an
  empty directory: tiles a build already wrote there are left alone.

**When a set cannot be restored**, its directory stays empty and
`build_elevation.py` builds the tiles, as without a record. The stage does
not fail for it. The reason is in the stage's log, in
`export/evidence/elevation-cache.json`, in `result.json` under
`elevationRestore`, and in the status:

```text
  kept tiles of elevation-cache-2026-11-26.json: raw restored in 412 s; opened-400 NOT restored and built instead (may not read ... (HTTP 403): ...)
```

Both sets together are 244 GB. On 2026-11-27 a builder restored them in 12
minutes, the raw set in 430 seconds and the 400 m set in 297, in place of
2 hours 20 minutes. While a
set is restored it needs about twice its size on scratch, 320 GB for the raw
tiles, because each tar lies beside its tiles until it is checked.

A stage that is killed keeps the bands it had finished, and its next attempt
downloads only the others. After the build the stage records whether the
restored tiles are still the recorded ones (`tilesAsRecorded`): the build
writes a cell again when the source the policy picks for it has moved.

**Access.** The builder reads the bucket as a service account, with
short-lived tokens from its metadata server; there is no key file.
`cache-access.sh` prints, and with `--create` runs, the two commands: one
account without any role in the project, and `roles/storage.objectViewer`
for it on this one bucket. It is safe to run again. The builder's scope
allows storage reads only.
The token is sent to `storage.googleapis.com` and to no other address, and
a redirect is an error.

The account exists since 2026-11-27:
`bicino-routing-builder@chiho-prod.iam.gserviceaccount.com`, with that one
grant, no key and no role in the project (`cache-access.sh --show` prints
who may read the bucket). The grant failed on the first run, a moment after
the account was made, and the second run made it. A builder created without
`--cache-reader` still holds no credentials: with `--elevation-cache` it
reports `this machine has no service account` and builds its tiles.

**The record does not make finished work stale.** A restored tile is checked
against the cell list the build itself would write, so a record changes how
the tiles arrive and not which tiles they are. Adding or dropping
`--elevation-cache` on a builder leaves a finished `elevation` stage done.

Two more commands, for people:

```sh
# Is the bucket still what the record pins? Downloads and checks, keeps nothing.
python3 elevation_cache.py verify --record ../releases/elevation-cache-2026-11-26.json --set raw --work /srv/bicino-routing-scratch/work
# The same for one small band from a laptop, with a token of your own.
python3 elevation_cache.py verify --record ../releases/elevation-cache-2026-11-26.json --set opened-400 --band S9.tar --work /tmp/check --token-file TOKEN
```

`pack` writes the tars and the record of a finished tile set in the same
layout. Uploading them is not automated: on 2026-11-26 each tar went to an
upload session opened from a signed-in laptop, so the builder needed no
credential (see [how it got there](elevation-cache-proposal.md#what-is-kept)).

## Ask where a build stands

```sh
python3 builder_status.py --ssh-config /root/.ssh/bicino-valhalla-JOB.d/config
python3 builder_status.py --via root@VPS --ssh-config /root/.ssh/bicino-valhalla-JOB.d/config --wait
```

The first form runs on the VPS, the second on a laptop. It prints the chain's
state and one line per stage, and exits with:

| Exit | Meaning |
|---|---|
| 0 | Complete, and the gate met its targets or was not run. |
| 3 | Running. |
| 4 | Complete, and the gate missed a target. |
| 5 | A stage failed, or the chain stalled. |
| 6 | Not started. |
| 7 | No usable answer: SSH failed, timed out, or returned something else. |

The builder needs nobody watching, so a watcher only observes. It must never
take silence for progress: exit 7 prints `chain: UNREACHABLE, not known to be
running` and whatever SSH said, for example the link of a Tailscale
re-authentication. `--wait` polls while the chain is running and stops at the
first other answer, including exit 7. Run it again once the connection works.

### Watch the serial console, without SSH

`builder_status.py` reaches the builder by SSH, from a laptop through the
VPS, and that path has stopped for hours while Tailscale waited for a
sign-in. The builder's serial console needs none of it. It carries the
journal, so it shows systemd start, finish or fail every `bicino-planet-*`
unit, and `gcloud` reads it through the Compute Engine API.
`watch_serial.py` follows the chain there, from where `gcloud` is signed
in. On a Mac:

```sh
job=x8-261116
dir="$HOME/Library/Application Support/OpenBikeComputer/planet-builds/$job"
mkdir -p "$dir" && cp map-platform/routing/builder/watch_serial.py "$dir/"
nohup caffeinate -i python3 "$dir/watch_serial.py" --job "$job" --max-hours 14 \
  --log "$dir/watch.log" --state "$dir/state.json" >> "$dir/watch.out" 2>&1 &
```

`--job` names the VM as `provision.sh` does, `bicino-valhalla-JOB` in the
same zone and project; `--instance`, `--zone` and `--project` name another.
Every two minutes (`--interval`) it reads what the console has added and
asks for the VM's status. Each poll and each unit that starts, finishes or
fails is one line of the log. `--max-hours 14` leaves room: the 2026-12-01
chain took 9 hours 20 minutes from its start to its result. It stops with:

| Exit | Meaning |
|---|---|
| 0 | `bicino-planet-result` finished and no unit has failed. |
| 5 | A unit failed. The log and the state file name it. |
| 6 | The deadline passed first: `--deadline 2026-12-01T19:30:00Z`, or `--max-hours` after the watch first started. Without either it is 24 hours, the VM's own limit. |
| 7 | Five reads in a row failed (`--max-failed-reads`). Each is in the log with what `gcloud` said. |
| 8 | The VM does not exist any more, deleted or past its 24 hours, or it exists and no longer runs. |

A read that fails is counted and never taken for progress, and a VM that is
gone ends the watch at once instead of failing five reads.

**Run it detached.** The script this replaces ran as the child of a desktop
session and stopped with it, and the build went unwatched. So:

- Start it with `nohup … &` as above, or as a `launchd` job as below. Do
  not start it as a background task of an assistant session.
- Run a copy beside its log. The file needs nothing but Python, and a
  session's checkout can change or be removed during a build.
- `caffeinate -i` keeps the Mac from idle sleep while the watcher runs. A
  Mac that sleeps polls nothing; closing a laptop's lid still puts it to
  sleep.
- A watcher that stopped can be started again with the same command. It
  reads on from the offset in its state file, keeps the units it has seen
  and keeps its deadline. `--start 0` reads the console from its beginning
  and forgets them, which a builder created again under the same name needs.
- After a stage failed and was fixed, [start the chain again](#when-a-stage-fails)
  and then the watcher, with the same command. `install-chain.sh --start`
  forgets every failure and starts each unit that is not running again,
  behind the units it follows, so the units that needed the failed stage
  and the result unit start only hours later. The watcher knows the new
  start from the console: a unit that had finished or failed starts again,
  or a stage starts after the result unit has. From there the failures
  before it no longer count, those units are `waiting` until they start,
  and a unit that fails ends the watch again. A stage that starts for the
  first time after another failed is the same run going on, and changes
  nothing. Started before the chain is, the watcher ends with 5 again.

A `launchd` job belongs to no terminal or session at all:

```sh
cat > "$dir/watch.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.bicino.planet-watch.$job</string>
  <key>ProgramArguments</key><array>
    <string>/usr/bin/caffeinate</string><string>-i</string>
    <string>$(command -v python3)</string><string>$dir/watch_serial.py</string>
    <string>--job</string><string>$job</string><string>--max-hours</string><string>14</string>
    <string>--log</string><string>$dir/watch.log</string><string>--state</string><string>$dir/state.json</string>
  </array>
  <key>EnvironmentVariables</key><dict><key>PATH</key><string>$PATH</string></dict>
  <key>RunAtLoad</key><true/>
  <key>StandardErrorPath</key><string>$dir/watch.out</string>
</dict></plist>
EOF
launchctl bootstrap "gui/$(id -u)" "$dir/watch.plist"
```

It runs once: `launchd` does not start it again when it exits. When the
watch has ended, remove the job with
`launchctl bootout "gui/$(id -u)/com.bicino.planet-watch.$job"`.

**Read where it stands.** Anyone can, without the watcher's output:

```sh
python3 "$dir/watch_serial.py" --state "$dir/state.json" --show
```

For the console of the 2026-12-01 build as it stood at 10:55Z, it prints:

```text
bicino-valhalla-x8-261116: running. running bicino-planet-build-graded; 7 finished
  console read 2026-12-01T10:54:58Z up to offset 485748, its last new output 2026-12-01T10:54:58Z; deadline 2026-12-01T20:16:45Z
  bicino-planet-download          finished  2026-12-01T06:41:33Z, started 2026-12-01T06:16:40Z
  bicino-planet-images            finished  2026-12-01T06:17:07Z, started 2026-12-01T06:16:40Z
  …
  bicino-planet-build-graded      running   since 2026-12-01T10:40:27Z
  bicino-planet-qualify-ungraded  finished  2026-12-01T10:53:39Z, started 2026-12-01T10:53:33Z
  watcher 4242 is polling every 120 s, the last time at 2026-12-01T10:54:58Z
```

It exits with the watch's own status once the watch has ended and with 3
while a watcher is polling. When the file says `running` and no watcher
holds it, or one holds it and has stopped writing, it prints `NOT WATCHED`
or `NOT POLLING` and exits 7: the build is then not known to be running, so
start the watcher again.

`state.json` is rewritten in one step at every poll. It holds the `verdict`
(`running`, `finished`, `failed`, `deadline`, `unreadable`, `vm-gone` or
`vm-stopped`) with its `exitStatus` and a `summary`; the `offset` read up
to; `lastReadAt`, the last read that worked, and `lastOutputAt`, the last
that brought new output; `failedReads` and `lastReadError`; the `deadline`;
and under `units` each unit's `state` (`running`, `finished`, `failed`, or
`waiting` to start again) with `startedAt`, `finishedAt`, `failedAt` and
`failure` in the journal's times. `run` counts the starts of the chain the
watcher has seen, and `restartedAt` is the last of them. `gaps` lists bytes the
console had dropped before they were read. Compute Engine keeps the last
1 MB of a console; the 2026-12-01 build wrote 630 kB from boot to result.

**Which to ask.** The watcher is what runs for the whole build and says when
to look. It sees only what systemd says of the units:

- A unit also finishes when its stage was skipped, and the watcher knows
  nothing of `stale` or `blocked` stages, of the sampler's heartbeat or of
  disk and memory.
- Exit 0 says that the chain ran to its end. It does not say whether the
  gate met its targets.
- It ends at the first unit that fails, while stages that do not need that
  unit may still be running.

`builder_status.py` reads the stages' markers and the gate's verdict, so ask
it whenever SSH works, and always before a result is used. When SSH does
not work, the watcher is the one that still answers.

## When a stage fails

1. Read the stage's line in the status and its log, `export/logs/STAGE.log`.
2. Fix the cause.
3. Start the chain again:

   ```sh
   sudo /srv/bicino-routing-scratch/tools/repo/map-platform/routing/builder/install-chain.sh --start
   ```

That starts every stage's unit again, except one that is still running, and
each wrapper decides from its marker. Finished stages are not run again. The
failed stage and everything that was waiting for it run. The download
resumes, the elevation stage continues from its receipts, and a graph build
starts over after removing what the failed attempt left.

To run a finished stage again, delete its marker and start the chain:

```sh
rm /srv/bicino-routing-scratch/export/chain/gate.json
sudo /srv/bicino-routing-scratch/tools/repo/map-platform/routing/builder/install-chain.sh --start
```

Do not restart the unit of a stage while another stage that needs it is
running, and do not edit the tools under `tools/repo/`: the result names the
commit they came from.

### Build again with other settings

Run `setup.sh` again with the new settings and `--start`. It rewrites
`builder.env`, checks out the commit and starts the chain.

- **Another tools commit only**, for example after a fix to one stage:
  finished stages are kept. Each stage's marker and the result name the
  commit that stage ran with, and the status notes that they differ.
- **Another opening radius, other terrain sources, another planet snapshot,
  image or sample**: every finished stage that depends on the changed
  setting is `stale`. A new radius leaves the download and the ungraded
  build done and makes the elevation stage, the graded build and what
  follows stale. Another `--terrain` makes the ungraded build stale too,
  also when both runs have terrain sources and the tagging rules stay the
  same: the chain compares settings, not their effect. After the terrain
  sources are dropped,
  `elevation-opened/` and `elevation-terrain/` stay on scratch; the result
  and the evidence follow the run's setting and leave them out. A new map-platform image
  does the same, and makes the audit inventory and the probes stale too. A stale stage does not
  start, the stages that need it are `blocked`, and the chain is `failed`
  until someone decides. The old work is never reused under the new settings
  and never deleted for you. To build it again, delete the stage's marker
  and, for a graph build, its `build/planet-…` directory, then start the
  chain. The elevation stage keeps its raw tiles and opens them again.
- **Another record of kept tiles, or none**: nothing is stale (see
  [Kept elevation tiles](#kept-elevation-tiles)). A set is restored only
  into an empty directory, so tiles that are already there stay.

## Past failures and what covers them

| What happened | What covers it now |
|---|---|
| 2026-11-25: a laptop loop that waited for the builds threw away SSH's errors and read every empty reply as "still running". The VPS was asking for a Tailscale re-authentication. The builder sat idle for about 8 hours. | The builder runs every stage itself. `builder_status.py` exits 7 on anything but a well-formed answer. |
| A desktop session restart dropped every watcher in the middle of a build. | Nothing on the builder depends on a session. The gate and the result follow the builds without one. |
| 2026-11-30 and 2026-12-01: the script that watched the builder's serial console was written for each build, with the VM's name and the deadline in it, and ran as the child of a desktop session. It stopped when the session restarted, and the build went unwatched until someone noticed. | `watch_serial.py` takes the job and the deadline as arguments and [runs detached](#watch-the-serial-console-without-ssh). It keeps its place in a state file, a watcher started again reads on from there, and `--show` says when nobody is watching. |
| 2026-11-26: 38 minutes after boot, Ubuntu's `apt-daily-upgrade` upgraded packages and `needrestart` restarted the build units. The scripts ran again from their first lines: one build failed on its existing directory, and the elevation run collided with its own container. | `setup.sh` masks the apt timers and services before it installs anything, and `install-chain.sh` refuses to start otherwise. `needrestart` only lists services. A finished stage is never run again, and a stage removes its leftover containers and unfinished build before it starts. |
| 2026-11-25: `build_elevation.py` stopped when the third round of one run lost a worker to the 15-minute cell deadline, and waited for someone to run it again. | The elevation stage runs it up to four times. |
| 2026-11-25: Docker took `build/planet-no-elevation/valhalla_tiles.tar` for a volume name and refused it. | Every path comes from `config.sh`, which rejects a relative scratch path. A test checks every mount. |
| The hand-written qualification and gate scripts waited up to 180 seconds for Valhalla and then went on whether it answered or not. This never fired. | The wait fails the stage when Valhalla does not answer. |
| 2026-11-27: two rehearsals shared a laptop's Docker. Every run named its elevation container `bicino-elevation` and labelled it `bicino.stage=elevation`, so the elevation stage of one removed the other's container. | A stage's label holds its scratch directory and its names end in the run's id (see [The chain](#the-chain)). Two rehearsals now [run at the same time](#rehearse-on-a-city-sample). |
| Every run: the gate ran last, by hand, after about 7.5 hours. | The gate is a stage. On city samples it can run before a planet is built (see [Rehearse](#rehearse-on-a-city-sample)). |
| 2026-11-27: the first hybrid planet's terrain artifacts and the roads they touch were found only by hand, with scratch scripts on the builder and a laptop, after the chain had ended. | The `terrain-scan` stage runs those scans on every graded build with terrain sources and writes [its report](#terrain-scan) beside the gate's. |
| Every run: the elevation tiles were rebuilt, about 2 h 20 min, from data that does not change. | The raw and the 400 m tiles of 2026-11-26 are kept in a bucket, and `--elevation-cache` [restores them](#kept-elevation-tiles), checked tile by tile. The builds of 2026-11-27, 2026-11-30 and 2026-12-01 did. |

## Rehearse on a city sample

```sh
map-platform/routing/builder/rehearse.sh --root /absolute/scratch --city Berlin --radius 200
```

This runs the real chain on one city of `elevation-probes.json`: its
Geofabrik extract instead of the planet, the elevation cells around its box,
two sample graphs, the smoke probes on its own legs and the gate on that city.
`rehearse.py` stands in for systemd. It reads the unit files, orders them by
their `After=` lines and runs each `ExecStart` as written, one unit at a
time. Of the units that may start it runs the one that became startable last,
so the elevation stage runs before the download: a stage that reads another
stage's output without waiting for it fails in the rehearsal too.
`--kill-stage elevation` kills every process of that stage once, as a systemd
timeout kills a unit's control group, and starts the chain again.

On 2026-11-26 Berlin at 200 m took 6.5 minutes on a laptop and gave the
result of the 2026-11-25 Berlin sample: 8 routes, the longest 1.1% longer,
targets met. It used 0.7 GB below the scratch directory; a city with a larger
extract needs more. In a second run the graded build was killed after 45
seconds. The stage was recorded as failed, its Valhalla container was
removed, and the restarted chain rebuilt the graph and finished. A Shanghai
run killed the elevation stage after 40 seconds: no retry loop survived it,
the restarted stage built the six cells that were left of eight, and the
chain finished.

The same day the seven tower cities ran at 400 m, 3 to 11 minutes each,
most of it the download of the extract. Their rows equalled the planet
gate's, and the New York and Chicago samples missed the gate on the legs the
planet build missed it on (see
[Tower-city samples](../refresh-history.md#tower-city-samples)). A run
without `--radius` built only the ungraded sample and ended `complete` with
the gate `not-run`. A first Chicago run failed in both graph builds for want
of a state boundary: the chain ended `failed`, with the two qualification
stages and the gate `blocked`.

`--as-of YYMMDD` cuts the sample from the map as it was at that planet
snapshot, so that its gate row can be held against that planet's route by
route. A latest extract carries the edits made since, and on 2026-12-02 they
made three of Berlin's ungraded routes 13 to 29 m longer than the planet
graph of 2026-11-16 (see
[Every gate city as a sample](../refresh-history.md#every-gate-city-as-a-sample)).
The moment is the planet file's own: its header's replication timestamp,
read from the file's first 256 KB (planet-261116 holds the map of
2026-11-16T01:00:05Z, not of midnight). The download stage fetches
Geofabrik's extract of the first of the month before, and
`prepare_sample.py --as-of` applies the region's daily changes that end by
that moment. A daily change that ends later cannot be cut: it holds only
each object's last version of its day and writes a deletion with the
object's old version and time, so an object edited on both sides of the
moment keeps an older version and a way deleted after it vanishes (that
stopped Tokyo's first rewind, see
[Every gate city as a sample](../refresh-history.md#every-gate-city-as-a-sample)).
The hours from the last daily change to the moment come from
OpenStreetMap's minute changes instead, which carry every version and every
deletion with its own time. Geofabrik's daily changes and the planet dumps
both end exactly where a minute change ends (Berlin's change 4965 at minute
7374291, planet-261116 at minute 7374505), so the two join without a gap or
an overlap. The minute changes cover the world, so the cut history is
trimmed to the region's boundary as Geofabrik cuts its extracts
(`osmium extract --strategy smart` with the region's `.poly`). The `.poly`
is today's, so it must first cut the monthly extract back to itself, which
`osmium diff` checks; Berlin's and Kanto's did. Nodes the trimmed map's ways
still name and it lacks are restored from their history on the
OpenStreetMap API. Anything that does not line up exactly stops the stage:
a planet header without a timestamp, a daily or minute change that does not
end where the next begins, more than 30 hours of minutes (Geofabrik behind),
a boundary that no longer cuts the extract back to itself, a node that did
not exist or was deleted at the moment. An empty minute that repeats a
timestamp is joined at the last of its kind. Geofabrik keeps the monthly
extracts of the last three months, so an older planet cannot be rewound.
`export/evidence/input/sample.json` records the monthly file, the daily and
minute changes, the boundary, the restored nodes and the rewound file; the result names the snapshot as
`planetDate`. The boundaries fetched from the API for `adminWays` and
`adminRelations` are today's either way.

```sh
map-platform/routing/builder/rehearse.sh --root /absolute/scratch --city Berlin --radius 400 \
  --terrain usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127 \
  --as-of 261116
```

On 2026-12-02 Berlin's extract of 2026-11-01 rewound this way took daily
changes 4952 to 4965 and minutes 7374292 to 7374505, and no node had to be
restored; the first rewind of that day, which cut change 4966 at midnight,
had to restore 27. The whole chain ran in 17 minutes on a laptop, 8 of them
fetching some 430 small files, and the gate row and all eight routes equal
the planet's to the metre. Kanto, whose first rewind stopped on way
24942971, rewound with the same minutes: the way comes out as edited at
22:32Z on 2026-11-15, without the node that edit deleted. Tokyo, rewound
so and built with x8's own recipe (GSI held back in a scratch copy of the
tools, as x8 was graded), gave x8's row and both routes in every field,
where its sample from the latest extract had been 0.1 minute off on the
ungraded Road route.

With `--terrain` the rehearsal grades with the hybrid:

```sh
map-platform/routing/builder/rehearse.sh --root /absolute/scratch --city Toronto --radius 400 \
  --terrain usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127
```

On 2026-11-26 Chicago ran with 3DEP alone, the one source of the list
then, in 16 minutes on a laptop, 12 of them in the elevation stage: 25 raw
cells, 9 opened cells, 9 terrain tiles (3.1 GB of downloads) and the hybrid
of the city's one cell. Both graphs were built with `--all-bridges`, the
gate found the same tagging rules in both manifests, and its report names
the source `usgs-3dep-13-over-opened-400`: 4 routes, none longer, targets
met, where the opened tiles alone make one leg 9.5% longer. The result
lists four tile sets (`raw`, `opened`, `terrain`, `hybrid`), and their
manifests are in `export/evidence/`. That run was made before the tiles
were cut to the United States; Chicago's nine cells lie wholly inside it.

On 2026-11-27 Toronto, Calgary, Montreal and Vancouver ran with both
sources (see
[Canadian cities through the chain](../refresh-history.md#canadian-cities-through-the-chain)).
Calgary took 9 minutes, Vancouver 12 and Montreal 16. Of Toronto's nine
terrain tiles five read a 3DEP tile and MRDEM-30 and four MRDEM-30 alone,
1.7 GB in all. The gate's source was
`usgs-3dep-13+nrcan-mrdem-30-over-opened-400`.

On 2026-11-27 Toronto and Chicago ran again with the
[terrain scan](#terrain-scan), with the two sources the list held before
Sonny's tiles of Europe and LINZ's of New Zealand were added; no sample of
those has run through the scan. A sample scans its city's one hybrid cell,
N43W080 and N41W088; the eight cells around it have terrain tiles and no
hybrid, and the report counts them as skipped. The stage took 4 to 5
seconds and both gates were met.

- **Toronto** had no steep hollow. Its 19 closed groups are gorges and
  creek ravines (the Niagara Whirlpool, Spencer Gorge, Sixteen Mile Creek),
  which Copernicus shows or whose walls are gentle. Then a pit of 3 by 3
  posts, 40 m deep, was planted under Boston Avenue in Leslieville, in the
  terrain and the hybrid tile, and the graded sample was built again. The
  scan listed it as the one artifact candidate (MRDEM-30, 43.66611,
  -79.34083) and found three residential ways with a false step: Boston
  Avenue dips 40 m and reads 84% over 30 m, 3% with the pit filled, and the
  graph stores 44% down.
- **Chicago** had nine steep hollows and no candidate. The Elmhurst quarry
  is the case the width rule is for: Copernicus does not show its depth and
  the ground around it is level (spread 8 m), but it takes 2.5% of its box.
  McCook Reservoir, dug in the McCook quarry, and the Route 45 quarry lie in
  rugged ground. None is near the sample's roads.

`--pack-cache DIR` packs a run's raw and opened tiles as the bucket holds
them, with a record. `--elevation-cache DIR` then rehearses a build that
restores them: DIR is served on the same machine in the bucket's place, and
gets no token.

```sh
map-platform/routing/builder/rehearse.sh --root /absolute/a --city Berlin --radius 200 --pack-cache /absolute/kept
map-platform/routing/builder/rehearse.sh --root /absolute/b --city Berlin --radius 200 --elevation-cache /absolute/kept
```

On 2026-11-27 the first run's elevation stage took 93 seconds for 9 raw
cells and 1 opened cell. The second restored both sets and finished the
stage in 2 seconds: `build_elevation.py` reported `9 cells, 0 to build` and
`1 cells, 0 to open` and wrote the two manifests the record pins, byte for
byte. Both runs' graph manifests name the same elevation manifest, and their
gate tables are equal. (Both missed the gate that day: Mitte to
Charlottenburg on the everyday profile was 6.0% longer, 7.70 km against
7.26 km. The legs were those of 2026-11-26, when the longest was 1.1%
longer; the Berlin extract was a day newer.)

The rehearsal leaves out what needs a planet: the territory audit, the
cross-border probes and the profile probe. Its result file says
`"sample": true`. It is never release evidence.

- An extract already at `ROOT/input/` with the published size is not
  downloaded again.
- Several rehearsals can run at the same time on one Docker host, each with
  its own `--root`. A run removes only containers labelled with its own
  scratch directory, and its names end in its own id. On 2026-11-27 two
  Berlin runs at 200 m, started together, took 6 minutes each and ended as
  a run alone did that day: `complete`, with its two elevation manifests
  and its gate report byte for byte. In a second pair one run's elevation
  stage was killed after 30 seconds. Its `--finalize` removed its own
  container, the other run's stage finished in its first attempt, and both
  chains ended with that same gate report. Two gate stages started together
  held four services at once, and each removed its own two. The graph
  archives are no measure of this: Valhalla 3.9.2 gives a node tagged both
  `barrier=gate` and `amenity=parking` either type from one build to the
  next, in a build alone too.
- A rehearsal that is killed as a whole, not one stage of it, leaves the
  containers its running stage had started, and a gate's network: nothing
  ran the stage's `--finalize`. No other run removes them. Start it again
  with the same `--root`, spelled the same way, or remove them by the
  stage's label:
  `docker rm -f $(docker ps -aq --filter label=bicino.stage=gate@/absolute/scratch)`,
  then the same with `docker network rm` and `docker network ls -q`.
- A checkout from before 2026-11-27 still removes every container labelled
  `bicino.stage=STAGE`. Its rehearsals disturb each other, and no newer one.
- One rehearsal at a time on a `--root`: `rehearse.sh` first replaces the
  tools below it, which a rehearsal that is still running there reads. Its
  stages are safe from a second start, though. On 2026-11-27, while a
  Berlin run's elevation stage ran, that stage's `ExecStart` and
  `ExecStopPost` were run a second time on the same root. The wrapper left
  with status 75, `--finalize` found the lock held and removed nothing, and
  the stage finished in its first attempt. The same on the tools of that
  morning removed the running container: its first attempt ended with
  status 137, and the stage's second attempt built the tiles.
  In another run a graph build got the same second start: its container
  stayed, and the build finished in its first attempt. That run's elevation
  stage had been killed after 30 seconds, and `--finalize` removed its
  container and recorded the stage as failed, as before.
- Without `--map-platform-image` the pinned image is pulled, about 2 GB.

## What a real builder had to show

These scripts were written on 2026-11-26 without a builder. Since then the
chain has run four planet builds to a complete result: the hybrid of
2026-11-27, and the builds of 2026-11-28, 2026-11-30 and 2026-12-01 with the
regional terrain sources, the crossings stage and the terrain scan (see the
[refresh history](../refresh-history.md#contents)). Those builds ran the
chain as a whole. The items below were not checked off one by one, so an
item without a dated note has no record of its own.

When the scripts were written, the stage scripts,
the wrapper, the markers, the result file and the unit files' order had run in
the rehearsal, in Ubuntu 24.04 containers. What only a real builder could show:

- **systemd itself.** That `Wants=` and `After=` start independent stages
  together and the result unit last, that `ExecStopPost=` gets
  `SERVICE_RESULT` after a timeout, that `TimeoutStartSec=` values fit,
  that `install-chain.sh --start` stops the units of finished stages and no
  running one before it starts the chain again, and that a second
  `systemctl start` of a unit whose stage is running starts no second
  wrapper. The rehearsal ran a second wrapper and `--finalize` beside a
  running stage by hand.
- **`setup.sh`.** Masking the apt units on a fresh image, the wait for a
  running upgrade, the RAID 0 over the four local SSDs. Its commit checkout
  was tested against GitHub. The RAID commands are those of the 2026-11-26
  builder.
- **`provision.sh` and `teardown.sh` against Google Cloud.** Their commands
  are those that created and deleted the 2026-11-25 and 2026-11-26 builders.
  Tests ran them against a stand-in `gcloud`.
- **`authorize-export-key.sh`.** The `bicino-export` user, the path of
  `rrsync` on Ubuntu 24.04, and a pull through it by `stage_graph.py`.
- **`sampler.sh` and `inputs`, the qualification stage's cross-border, audit
  and profile checks at planet size**, and all planet-scale times, disk and
  memory. The sampler is not part of the rehearsal.
- **The stages' containers under the builder's own path.** Their names and
  labels ran on a laptop under other scratch paths. The profile probe's
  service and network ran there only by hand, on 2026-11-27, against two
  Berlin sample graphs at once. A test pins the builder's id, `667907303`.
- **Fetching terrain files with the builder's account.** The fetch ran
  against a stand-in bucket in tests and, with an operator's token from a
  laptop, against `gs://bicino-routing-elevation` for Lisbon's five zips.
- **The hybrid at planet size.** 955 downloads from the USGS bucket and the
  speed a builder gets from it, the blend of 26,475 cells, and a graph
  build with `--all-bridges`. The rehearsal ran them for one cell and two
  sample graphs. Shown on 2026-11-27: the terrain round took 35 minutes
  and the blend 19.5, and both graphs were built with the flag.
- **The crossings stage at planet size.** Its time, memory and scratch:
  the filter and extracts over the planet, `sites` on about 150 blocks of
  six terrain sources, profiles of several million sites in one process,
  and `osmium apply-changes` writing the planet again. It ran on city
  samples and in tests; the 2026-11-27 count took about 40 minutes for the
  62 US and Canadian extracts on a laptop, two at a time. Measured on
  2026-11-30 and 2026-12-01, with five terrain sources: 3 h 3 min and
  2 h 58 min, in chains whose memory peaked at 180 and 174 GB and whose
  scratch peaked at about 1,220 GB.
- **The terrain scan at planet size.** Its time and memory with 20
  workers over about 3,200 terrain cells, and some 64,000 `/locate`
  lookups against the planet graph. It ran on city samples only. Measured
  on 2026-11-30 and 2026-12-01: 29 minutes.
- **`builder_status.py` over real SSH**, through the VPS and with a Tailscale
  re-authentication pending. Tests fed it those replies.
- **`watch_serial.py` beside a build that runs.** Its reading was checked
  against what `gcloud` printed of the console of
  `bicino-valhalla-x8-261116` on 2026-12-01, the whole chain from the
  sampler to the result, and its answer for a VM that is gone against the
  same VM the day after it was deleted. It has not followed a build while
  it ran. No unit of the chain failed on that console, so the failure lines
  in the tests are systemd's wording and not captured ones. A VM that is
  stopped and not deleted, output the console dropped, and a console that
  begins again under the same name ran against a stand-in `gcloud` only.
  So did a chain that is started again after a failure: no console of one
  has been captured, and the tests use the lines systemd is expected to
  write for what `install-chain.sh --start` does.
  The `nohup` start ran on a Mac against that stand-in and outlived the
  shell that started it; the `launchd` job was not loaded, and neither was
  tried across the restart of a desktop session.
- **Restoring kept tiles on a builder.** Shown on 2026-11-27 by the first
  hybrid build, `bicino-valhalla-h400-261116`: created with
  `--cache-reader`, it read the bucket with the token from its metadata
  server and restored the raw set in 430 seconds and the 400 m set in 297,
  every tile checked, and `build_elevation.py` found all 26,475 receipts
  current (see
  [the planet gate](../refresh-history.md#planet-gate-for-the-hybrid-of-2026-11-27)).
  The other items in this list were not checked one by one; that build ran
  the whole chain to a complete result.

The advice for the first real build still holds for the first build after
the units or `setup.sh` change: start the chain and stay for the first ten
minutes. `images`, `download`, `inputs` and `elevation` should all be running
or done, and `systemctl list-jobs` should show the later stages waiting.
