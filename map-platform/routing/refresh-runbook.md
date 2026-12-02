# Refresh the worldwide bicycle graph

Production serves one Valhalla archive of the whole planet, graded with
elevation, for Create a Route and for saved-route detours. The iPhone still
tries MapKit first for each detour. Follow the [build procedure](README.md)
for what each tool does, and use this runbook to repeat the build, the
transfer and the deployment that the last refresh went through.

This page is the procedure. The experiments behind its rules and the record
of every planet build and switch are in the
[refresh history](refresh-history.md).

## Current state

As of 2026-12-02. The pull request that moves the production lock to a new
graph updates this block.

- **Graph.** Production and development serve the graded planet graph
  `060311aa…`, built on 2026-12-01 from planet-261116: development since
  17:30Z that day and production since 17:46Z (see
  [Planet build of 2026-12-01](refresh-history.md#planet-build-of-2026-12-01)).
  The [production lock](../deploy/compose.yaml) binds it and names its
  elevation sources, and
  [releases/2026-12-01.json](releases/2026-12-01.json) is its manifest. It
  is the only archive on the VPS (see
  [Rollback and cleanup](#rollback-and-cleanup)).
- **Recipe.** A graded build takes each post from the first terrain model of
  [elevation-sources.json](elevation-sources.json) that has data there, and
  from Copernicus opened at 400 m elsewhere. Both graphs are built with
  every bridge graded as a bridge, and the `crossings` stage grades the road
  beside a bridge or over a culvert or stream from its ends. The serving
  graph has five terrain models: `usgs-3dep-13`, `nrcan-mrdem-30`,
  `sonny-dtm-europe-1s-v25`, `linz-nz-lidar-1m-dem` and
  `cedd-hk-lidar-dtm-2020`. The evidence is under
  [Opening radius](refresh-history.md#opening-radius-on-city-samples),
  [USGS 3DEP](refresh-history.md#usgs-3dep-for-the-united-states-on-city-samples),
  [MRDEM-30](refresh-history.md#mrdem-30-for-canada),
  [Regional terrain models](refresh-history.md#regional-terrain-models) and
  [False steps at crossings](refresh-history.md#false-steps-at-crossings).
  A change to the recipe passes the tower-city samples before a planet is
  built with it (see
  [Tower-city samples](refresh-history.md#tower-city-samples)).
- **Next build.** The list holds six terrain sources and holds none back:
  the five above and `gsi-japan-dem5a-dem10b-20261127`, GSI's tiles of
  Japan, back in the list since 2026-12-01 (see
  [GSI against opened Copernicus alone](refresh-history.md#gsi-against-opened-copernicus-alone)).
  A build names every source the list does not hold back, in the list's
  order, so the next one runs with
  `--terrain usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127`.
  It is also the first build that reads private access from the tags that
  apply to a bicycle, so that a street closed to private cars is no longer
  avoided like a private road; the serving graph still has Valhalla's own
  rule (see
  [Streets closed to private cars](refresh-history.md#streets-closed-to-private-cars)).
- **History.** The [refresh history](refresh-history.md) holds the dated
  records, the newest at the end: the source experiments on city samples,
  the planet gates, and each planet build with its development and
  production switch.

## When to refresh

Since the 2026-12-01 build the terrain recipe is frozen: the sources, the
400 m opening, the crossings stage and the lists of known defects change
only through reviewed pull requests, and a merged change waits for the next
refresh. A finding from a terrain scan or from a ride goes on the list in
[elevation sources](elevation-sources.md) or into an issue, not into a build
of its own. Seven planet builds in eight days ended with a build that
cleared seven roads at one spot; the review of 2026-12-01 counted about 13
hours from a fix to production for each.

Refresh about once a month, from the newest OpenStreetMap planet snapshot,
with whatever has been merged since the last build. Every build up to
2026-12-01 used planet-261116, so the next refresh is also the first that
brings newer roads. A refresh costs about ten hours of builder time and two
hours of transfer, so the owner starts it.

Build out of turn only for a fault riders meet: routes that go wrong in a
city, or a wall stored on a road people ride.

## Build on an ephemeral VM

A planet build runs from the scripts in [builder/](builder/README.md): one
command sets the builder up and starts a chain of systemd units that
downloads the planet, builds the elevation tiles, builds the graph with and
without elevation, probes both archives and runs the elevation gate. Nobody
has to watch it. Run the commands below from a checkout at the commit whose
tools should build; that commit must be on GitHub. `JOB` names the run, for
example `r400-261116`, and `VPS` is the Coolify VPS.

The chain has run four planet builds: on 2026-11-27, 2026-11-28, 2026-11-30
and 2026-12-01 (see the [refresh history](refresh-history.md#contents)). The
builder's page lists
[what a real builder had to show](builder/README.md#what-a-real-builder-had-to-show).

1. Confirm the intended Google Cloud project, linked billing account, available
   credits, and quota. See [Cloud Billing Reports](https://console.cloud.google.com/billing)
   and check promotional credit eligibility before creating the machine.
   Creating it needs Chris's go-ahead for that build.
2. Generate the job's SSH key on the VPS and keep its public half:

   ```sh
   ssh root@VPS "ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/bicino-valhalla-JOB \
     -C bicino-valhalla-JOB && cat /root/.ssh/bicino-valhalla-JOB.pub" > job.pub
   ```

3. Print the plan, then create the builder:

   ```sh
   map-platform/routing/builder/provision.sh --job JOB --ssh-source VPS_PUBLIC_ADDRESS/32 --ssh-key job.pub
   map-platform/routing/builder/provision.sh --job JOB --ssh-source VPS_PUBLIC_ADDRESS/32 --ssh-key job.pub --create
   ```

   It creates a VPC, subnet and SSH firewall rule for this job alone, with
   SSH allowed from the VPS only, and an on-demand `c4-highmem-24-lssd` in
   `europe-west4-b` with Ubuntu 24.04 amd64, no service account, an
   auto-deleting boot disk and a 24-hour lifetime after which it deletes
   itself. For a graded build add
   `--cache-reader bicino-routing-builder@chiho-prod.iam.gserviceaccount.com`
   to both commands: the builder then runs as that account, which can read
   the tile bucket and nothing else. Step 5 needs it for the
   [kept elevation tiles](builder/README.md#kept-elevation-tiles) and for
   the terrain sources' files in the same bucket. The account exists since
   2026-11-27; `builder/cache-access.sh --show` prints who may read the
   bucket.
4. Read the builder's Ed25519 host key through the authenticated Compute
   Engine serial console, before the first connection:

   ```sh
   map-platform/routing/builder/provision.sh --job JOB --host-key
   ```

   It prints `ADDRESS ssh-ed25519 KEY`. On the VPS, put that line in
   `/root/.ssh/bicino-valhalla-JOB.d/known_hosts` and write
   `/root/.ssh/bicino-valhalla-JOB.d/config`:

   ```text
   Host builder
     HostName ADDRESS
     User bicino
     IdentityFile /root/.ssh/bicino-valhalla-JOB
     IdentitiesOnly yes
     UserKnownHostsFile /root/.ssh/bicino-valhalla-JOB.d/known_hosts
     StrictHostKeyChecking yes
     ServerAliveInterval 30
   ```

5. Set the builder up and start the chain, in one command. `YYMMDD` is the
   newest snapshot under <https://planet.openstreetmap.org/pbf/>, and
   `--terrain` is the list under [Current state](#current-state):

   ```sh
   ssh root@VPS "ssh -F /root/.ssh/bicino-valhalla-JOB.d/config builder \
     'bash -s -- --commit $(git rev-parse HEAD) --planet-date YYMMDD --opening-radius 400 \
       --terrain usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127 \
       --elevation-cache elevation-cache-2026-11-26.json --start'" \
     < map-platform/routing/builder/setup.sh
   ```

   `setup.sh` first masks Ubuntu's package upgrades, which restarted a
   running build on 2026-11-26. It then installs Docker, Osmium, mdadm, rsync,
   curl, GNU time and Git, checks that the four 375 GiB Local SSDs are
   distinct, unmounted and blank, stripes only those with mdadm RAID 0 and
   mounts the ext4 scratch volume at `/srv/bicino-routing-scratch`. It checks
   the tools out at the commit, writes the run's settings and starts the
   chain.

   `--terrain` grades with the hybrid: each terrain source of
   `elevation-sources.json` where it has data, and Copernicus opened at
   400 m elsewhere. It names every source the list does not hold back, in
   the list's order, and `setup.sh` refuses any other value before the
   chain starts. The elevation stage then reads the terrain sources and
   blends them in, both graphs are built with every bridge marked as one,
   and the `crossings` stage and the terrain scan run (see
   [the builder's page](builder/README.md#the-chain)).

   `--elevation-cache elevation-cache-2026-11-26.json` restores the raw
   tiles and the tiles opened at 400 m from their bucket instead of building
   them for 2 hours 20 minutes. Every tar and every tile is checked against
   that record; a set that cannot be restored is built, and the status says
   so. Both flags read the bucket with the reader account of step 3. The
   kept tiles of CEDD and GSI have no other source, so without the account
   the elevation stage stops before it builds anything.

   Without `--opening-radius` the chain builds only an ungraded planet.
   Production has served a graded graph since 2026-11-28, so a refresh
   keeps all three flags.
6. Ask where the build stands whenever you like. Copy
   `builder/builder_status.py` to the VPS once, or run it from a laptop with
   `--via`:

   ```sh
   python3 map-platform/routing/builder/builder_status.py --via root@VPS \
     --ssh-config /root/.ssh/bicino-valhalla-JOB.d/config
   ```

   It exits 3 while the chain runs, 0 or 4 when it is complete (gate met or
   missed), 5 when a stage failed and 7 when it got no usable answer. Exit 7
   means unreachable, never running: fix the connection and ask again. With
   `--wait` it polls until the chain is no longer running. A graded build
   with the terrain sources and the crossings stage takes about ten hours
   (10 h 11 min on 2026-11-30, 9 h 20 min on 2026-12-01), an ungraded one
   about 4.

   When the VPS cannot be reached, the builder's serial console still shows
   the chain: `gcloud compute instances get-serial-port-output --start=N`
   lists each `bicino-planet-*` unit as it starts, finishes or fails (see
   [Planet build of 2026-11-30](refresh-history.md#planet-build-of-2026-11-30)).
   `builder/watch_serial.py --job JOB` follows it to the end and keeps
   running when the session that started it ends; start it detached as
   [Watch the serial console, without SSH](builder/README.md#watch-the-serial-console-without-ssh)
   shows, right after the chain starts.
7. When the chain is complete, pull the result, the logs and the evidence to
   the VPS. The archives stay on the builder until one is approved:

   ```sh
   ssh root@VPS "rsync -a --exclude valhalla_tiles.tar -e 'ssh -F /root/.ssh/bicino-valhalla-JOB.d/config' \
     builder:/srv/bicino-routing-scratch/export/ /root/bicino-routing-releases/builder-JOB/"
   ```

   `result.json` holds every stage's state and times, both archive
   manifests, both elevation manifests, each archive's qualification summary,
   the gate summary and the peak scratch and memory use. A build with
   terrain sources also holds the terrain scan's report: artifact candidates
   per source and the roads they give a false step, in
   `evidence/terrain-scan/terrain-report.md` (see
   [Terrain scan](builder/README.md#terrain-scan)). Record the build
   times and peaks in the [refresh history](refresh-history.md) for the next sizing decision.
8. If a stage failed, read its log, fix the cause and start the chain again
   (see [When a stage fails](builder/README.md#when-a-stage-fails)). Finished
   stages are kept. To build with another radius or snapshot on the same
   builder, run `setup.sh` again: stages whose settings changed are reported
   as stale and are neither reused nor deleted (see
   [Build again with other settings](builder/README.md#build-again-with-other-settings)).

A worldwide-gap build, the coverage of the first release, is not part of
the chain, and nothing serves that graph any more: production moved to the
planet graph, and the archive was deleted from the VPS on 2026-11-28. The
tools still build it. Run `setup.sh` without
`--start` and build by hand on the scratch volume, under a transient systemd
unit so it survives an SSH disconnect. Capture Apple's official Maps Cycling
list and review coverage differences with the versioned policy before building
the mask. Download the pinned Natural Earth inputs and use the GeoJSON Feature
from `coverage_mask.py`; Osmium 1.16 rejected bare geometry on Ubuntu. Run the
pinned Valhalla container offline with eight build threads, verify the
archive, and retain the manifest and exact mask bytes with the release. The
[first release manifest](releases/2026-11-23.json) and
[compressed mask](releases/2026-11-23-mask.geojson.gz) preserve the original
PBF identity, clipping input, and archive identity. For a recovery build,
decompress the mask with `gzip -dc` and verify the uncompressed bytes
against the manifest before building. Verify and qualify the rebuilt graph
before deploying it.

Build and verify off-host; the Coolify VPS serves the resulting archive.
Check the VPS for the candidate, the current graph, transfer parts and the
50 GB reserve before transferring. For sizing: the graded planet builds of
2026-11-30 and 2026-12-01 took 10 hours 11 minutes and 9 hours 20 minutes,
peaked at about 1,220 GB of scratch and 174 to 180 GB of memory, and each
wrote a graded archive of 107.6 GB (see
[Planet build of 2026-12-01](refresh-history.md#planet-build-of-2026-12-01)).
The hand-run builds of 2026-11-23 to 2026-11-25 are under
[Build times and sizes before the unattended chain](refresh-history.md#build-times-and-sizes-before-the-unattended-chain).

## Qualify before leaving the builder

The chain's `qualify-ungraded` and `qualify-graded` stages run the first two
checks below and the profile probe on each archive, and its `gate` stage the
third. Their summaries are in `result.json`. The audit passes when no unit
fails beyond the 17 known exceptions (`builder/qualification.py`); a new one
fails the stage and needs the investigation described here.

- Load the archive with no network in the pinned image. Run [smoke probes](probes.json)
  and [cross-border probes](cross-border-probes.json) with `probe_graph.py --probes`.
  Both directions across Austria–Slovakia and Mexico–Guatemala passed.
- Generate the country and territory inventory with `coverage_audit.py generate`
  and the pinned Natural Earth `ne_10m_populated_places_simple.geojson` from the
  same boundary release as the mask. Use `coverage_audit.py check` on the exact
  candidate. An exit code of 2 identifies units that need investigation. For a
  failed or missing fixture, inspect the exact merged OSM input near that unit
  and try a pair on mapped bicycle-accessible ways. Use the input snapshot to
  substantiate any reviewed exception. The first audit routed in 243 of 254
  units after targeting mapped roads in five small units. The other 11 had
  neither mapped highway ways nor bicycle or ferry relations in their source
  checks. These were ATC, BJN, BVT, CLP, CSI, FQI, HMD, HQI, KQI, SCR, and SER.
  Recheck those exceptions on every refresh. The 2026-11-24 planet audit
  (`generate --all-units`) routed in 281 of 298 units. Its 17 exceptions are
  those 11 plus ATF, IOT, KAS, PCN, TKL and VAT: remote islands and reefs, a
  glacier and Vatican City. Their fixture seeds lie at sea, give a
  zero-length route, or were never generated.
- Before shipping a graph built with elevation, serve it beside an ungraded
  build of the same snapshot. Check that `use_hills` changes routes in hilly
  cities and that flat cities keep theirs.
  Run `compare_elevation.py` against the two planet services as this check.
- The smoke probes also hold two answers that must stay as they are.
  Fairview, Oklahoma, in the Apple-listed interior, must route on a planet
  graph and must return no route on a worldwide-gap graph; a live MapKit
  request there can still succeed. Great Bear Lake in Canada must return no
  route on either graph, as in the first release, where neither provider
  found one.

### The elevation gate

`compare_elevation.py summary` fails a graded graph that misses a target.
In flat cities the median length change is at most 1%, the median 6%+ share
at most 5%, and no route is a detour. In hilly cities `use_hills` changes at
least half the legs and, over those, lowers the 6%+ share at the median. No
route or grade lookup may fail, and a city marked report-only is tabulated
and not judged. The targets were first applied to the
[city samples of 2026-11-25](refresh-history.md#elevation-sources-on-city-samples),
after the planet graded with raw Copernicus sent flat-city routes around
buildings (see
[The Copernicus-graded planet of 2026-11-24](refresh-history.md#the-copernicus-graded-planet-of-2026-11-24)).

A flat route more than 5% longer is a detour when more than 5% of its direct
route, the ungraded one, reads 6%+ on the graded graph, and a swap otherwise.
Any detour misses the gate; swaps miss it when one is more than 15% longer,
or when there is more than one and they are more than 3% of the flat routes.
Read the swaps listed under the table before a graph ships (see
[Detours and swaps](refresh-history.md#detours-and-swaps-how-a-longer-flat-route-is-judged)).

The terrain scan lists the public roads that store a false step. The
2026-12-01 build listed 126 such ways, seven fewer than the build before and
none new (see
[Planet build of 2026-12-01](refresh-history.md#planet-build-of-2026-12-01)).
The next build grades Japan from GSI's tiles and will list some 350 more
there, which is no regression against opened Copernicus (see
[GSI against opened Copernicus alone](refresh-history.md#gsi-against-opened-copernicus-alone)).

## Pull, assemble, and install on Coolify

Expose the approved immutable archive and receipt through a dedicated
read-only `rrsync` SSH identity on the builder. Generate its private key on
the VPS. Use a separate SSH config and pinned host key. Keep graph artifacts
on VPS disk and transfer them directly from the builder.

`authorize-export-key.sh` sets that identity up on a builder of
[builder/](builder/README.md). The chain has linked both archives into
`export/`, and the script gives the transfer key a user of its own,
`bicino-export`, that can only read that folder with rsync:

```sh
ssh -F "$job_config" builder "sudo /srv/bicino-routing-scratch/tools/repo/map-platform/routing/builder/authorize-export-key.sh" \
  < transfer-key.pub
```

The stager's source is then `bicino-export@HOST:graded/valhalla_tiles.tar`,
where `HOST` is the builder as the transfer key's SSH config names it, and
its manifest is `graded/manifest.json` of the export pulled in step 7 of the
build. A graph without elevation is under `ungraded/`.

Start with Zstandard-compressed rsync and keep the 50 GB free-space reserve in
`stage_graph.py`. The VPS holds the serving archive and nothing older (see
[Rollback and cleanup](#rollback-and-cleanup)), so check that the size of
the candidate's archive plus that reserve is free before the transfer; the
stager refuses to start otherwise. The last two archives were 107.6 GB. The
parallel tail procedure below needs room for its segments too. The VPS
stages in
`/var/lib/bicino-valhalla/graphs/.${sha}.incoming/valhalla_tiles.tar` and serves
archives only after verification and atomic placement under the digest path.

```sh
root=/var/lib/bicino-valhalla/graphs
python3 stage_graph.py --root "$root" --manifest "$manifest" \
  --expected-sha256 "$sha" --ssh-config "$ssh_config" \
  --source "bicino-export@$builder_host:graded/valhalla_tiles.tar" --compress-transfer
```

When one SSH stream stalls below the needed rate, use the parallel tail procedure
that finished the first transfer.

1. Pick an aligned prefix length reachable by the existing transfer. The
   first run used 30 GiB. On the builder, hash that prefix and split the
   remainder in three contiguous segments. Publish byte offsets, lengths,
   per-segment SHA-256 values, and the original archive manifest. Keep the
   original export available until VPS verification.
2. Pull the segments into a temporary VPS directory with three bounded
   `rsync -z --compress-choice=zstd` streams. The first run capped each
   segment stream at 4096 KiB/s. Verify every length and checksum and wait
   for the direct transfer to contain the selected prefix. Check the spare
   disk needed by the temporary segments.
3. Stop the installer that owns the incoming file before writing it. Verify
   the local prefix against the builder's prefix checksum. Write the segments
   at their declared offsets, check that they cover the remainder with no
   gaps or overlaps, and check the final byte count. If a segment or prefix
   fails verification, resume the original transfer while the builder is
   still available.
4. Finalize the assembled file locally. The stager rechecks the full
   SHA-256, tar index, tile count, and disk reserve before installing.
   `--verify-incoming` avoids sending the completed archive through rsync
   again. If verification fails, the assembled file remains in the incoming
   directory for repair. Delete the segment files after the installed archive
   passes the offline VPS probes.

```sh
python3 stage_graph.py --root "$root" --manifest "$manifest" \
  --expected-sha256 "$sha" --verify-incoming
```

## Switch development, then production

The record of each switch so far, with its transfer, sidecar checks, phone
replays, lock pull request and production checks, is under its build in the
[refresh history](refresh-history.md#contents). The latest are
[Development since 2026-12-01](refresh-history.md#development-since-2026-12-01)
and
[Production since 2026-12-01](refresh-history.md#production-since-2026-12-01).
The first rollout was
[#853](https://github.com/seichris/open-bike-computer/pull/853).

1. Repeat the archive smoke, coverage, and border checks from the exact staged
   mount. Route Buenos Aires and Dubai from the development API network.
   Switch the private development Valhalla sidecar to the candidate. The
   sidecar and archive it replaces stay, detached, until production serves
   the candidate, and are deleted then; nothing older is kept (see
   [Rollback and cleanup](#rollback-and-cleanup)). Verify the sidecar's
   mount and the real API container's route to it before the next step.
2. Replay saved routes on the phone when the app, the API or the costing
   options have changed since the last replay. On an enrolled Bicino Dev
   iPhone, replay in Buenos Aires and Dubai. Confirm MapKit-first fallback
   through the App Attest-protected API, both route lines, confirmed
   rejoin, and resumed GPX guidance. Check a MapKit-only success such as
   Amsterdam and run the shared Swift offline tests. Clear simulated
   location after the phone runs. A refresh that changes only the graph may
   ship on the API checks of steps 1 and 5, with development's detour
   answers for the three cities ready through the API, as the switch of
   2026-12-01 did.
3. Place the verified archive under
   `/var/lib/bicino-valhalla-production/graphs/${sha}/valhalla_tiles.tar`.
   On the same filesystem, hard-link the sealed archive and copy its manifest
   to a temporary directory under the production root. Verify the two paths
   refer to the same inode with `test file1 -ef file2`, verify mode 0444,
   and rename the directory to the digest path. This preserves an independent
   production path without allocating a second graph. Re-run offline smoke
   probes against that exact production path.
4. Change only the Valhalla archive bind source in the
   [production Compose lock](../deploy/compose.yaml), and for a graded graph
   set `MAP_PLATFORM_BICYCLE_ROUTING_ELEVATION_SOURCES` to the source IDs of
   its elevation manifest in the same change (a graph without elevation
   leaves it out). Run the lock render and required GitHub CI, then merge. Coolify watches the production Compose
   path on `main`. Wait for the matching merge commit to finish, then check the
   production API and Valhalla health and the exact read-only bind mount.
5. From the running production API container, instantiate
   `BicycleDetourService.from_environment()` and call `create_detour` for
   Buenos Aires and Dubai using the points in [probes.json](probes.json).
   The request uses `bicino-bicycle-detour-request-v1`, a fresh UUID,
   `routeSource: gpx`, and `origin` and `rejoin` with latitude and longitude
   multiplied by 1,000,000. Require `ready`, `bicycle`, the
   `bicino.valhalla` provider, and usable geometry and maneuvers.
   Check the public production `/healthz` and HTTP 401 for an
   unauthenticated request to `/v1/bicycle-detours`.

## Rollback and cleanup

While the feature has no users, the VPS keeps only the graph it serves
(Chris, 2026-12-01): the disk holds one planet archive and the transfer of
the next, not two archives and a transfer. So delete the previous graph and
its sidecar once production serves the new one, and expect no rollback
between refreshes. When riders depend on the routes, keep the immediate
previous verified graph again, which needs about 110 GB more disk. With a
previous graph on the VPS, roll back by restoring its digest path in the
production Compose lock and redeploying through Coolify. In that
case only, Coolify can redeploy the last known-good release at once for an
incident, followed by the Git revert so the declared and running states
agree. While only one graph is kept, do neither: the release before the
current one mounts an archive that is gone, so redeploying it starts Valhalla
without a graph and lengthens the outage. The recovery is then a new build.
The GCC archive was deleted on 2026-12-01, so there is no fallback to it.

After the verified archive and development server probes pass on Coolify,
delete the dedicated Compute Engine instance and confirm the auto-deleting
boot disk, Local SSD data, and external IP are gone. Remove the job's firewall
rule, subnet, and VPC. `builder/teardown.sh --job JOB` prints those deletions
and `--delete` runs them, then fails unless the instance, its disks, the
firewall rule, the subnet and the network are all gone. Deleting the builder
destroys everything on its scratch volume, so pull `export/` first. Its
elevation tiles go too. The bucket keeps three things (see
[what is kept](builder/elevation-cache-proposal.md#what-is-kept)): the raw
Copernicus tiles and those opened at 400 m of the 2026-11-26 builder, which
a build can [restore](builder/README.md#kept-elevation-tiles); the hybrid
and terrain tiles of the 2026-11-27 build, which no stage restores yet; and
the files of the terrain sources that have a copy there, Sonny's zips and
the kept tiles of CEDD and GSI, which the elevation stage fetches. No
record keeps the tiles of a later build. Revoke and
remove the one-time transfer keys and remove
transfer segments and unused development sample archives from the VPS. Keep
the active graph, the release manifest, and small test records.

## Change a terrain source

A build grades with the entries of
[elevation-sources.json](elevation-sources.json) that have no `heldBack`, in
the list's order; [elevation sources](elevation-sources.md) says how each
was judged and how the build reads it. A change waits for the next refresh
(see [When to refresh](#when-to-refresh)). GSI's tiles of Japan were held
back from 2026-11-29 to 2026-12-01 (see
[GSI against opened Copernicus alone](refresh-history.md#gsi-against-opened-copernicus-alone)).

- **Kept tiles** are made once and read from the bucket alone: CEDD's with
  `terrain_catalog.py cedd-cells`, GSI's with `gsi-cells`, then `kept-catalog` for the catalog and
  `mirror --source ID --from DIR` for the upload. A new survey needs a new
  source id and prefix; an object in the bucket is never replaced.
- **A new version of Sonny's tiles** needs a new catalog and area
  (`terrain_catalog.py sonny-tiles`), a new source id and a new `mirror`
  prefix in the source list, and then `terrain_catalog.py mirror --source
  ID`, signed in with gcloud as someone who may write to the bucket, before
  a build reads it.
- **To hold it back again**, give GSI's entry in
  [elevation-sources.json](elevation-sources.json) a `heldBack` reason and
  name five sources in `--terrain`; nothing else reads the field.
