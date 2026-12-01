# shellcheck shell=bash
# shellcheck disable=SC2034  # the scripts that source this file use the variables
# Settings shared by the planet builder's scripts. Sourced, never run.
#
# Every path is absolute and derived from BICINO_SCRATCH. Run settings come
# from $BICINO_SCRATCH/builder.env, the file systemd also reads as the units'
# EnvironmentFile, so a stage behaves the same started by hand or by its unit.

BICINO_SCRATCH=${BICINO_SCRATCH:-/srv/bicino-routing-scratch}
case "$BICINO_SCRATCH" in
  /*) ;;
  *) echo "BICINO_SCRATCH must be an absolute path, got: $BICINO_SCRATCH" >&2; exit 64 ;;
esac
BICINO_SCRATCH=${BICINO_SCRATCH%/}

# builder.env holds plain KEY=value lines. Read it instead of sourcing it:
# systemd and bash then agree on every value, and it cannot run code.
bicino_load_env() {
  local file=$1 line key value
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    key=${line%%=*}
    value=${line#*=}
    if [[ "$line" != *=* || ! "$key" =~ ^BICINO_[A-Z0-9_]+$ || ! "$value" =~ ^[A-Za-z0-9_.:/@+,\ -]*$ ]]; then
      echo "$file: not a plain BICINO_KEY=value line: $line" >&2
      exit 64
    fi
    # The file wins over the caller's environment, as it does under systemd.
    printf -v "$key" '%s' "$value"
    # shellcheck disable=SC2163  # exports the variable named by $key
    export "$key"
  done < "$file"
}
bicino_load_env "$BICINO_SCRATCH/builder.env"

BICINO_REPO=$BICINO_SCRATCH/tools/repo
BICINO_ROUTING=$BICINO_REPO/map-platform/routing
BICINO_BUILDER=$BICINO_ROUTING/builder
BICINO_INPUT=$BICINO_SCRATCH/input
BICINO_BUILD=$BICINO_SCRATCH/build
BICINO_ELEVATION_RAW=$BICINO_SCRATCH/elevation-raw
# The graded build's tiles. With a terrain source these are the hybrid, and
# the opened Copernicus tiles and the terrain tiles it is made of lie beside it.
BICINO_ELEVATION=$BICINO_SCRATCH/elevation
BICINO_ELEVATION_OPENED=$BICINO_SCRATCH/elevation-opened
BICINO_ELEVATION_TERRAIN=$BICINO_SCRATCH/elevation-terrain
# Terrain sources' files that the elevation stage fetched from a bucket copy.
BICINO_ELEVATION_TERRAIN_FILES=$BICINO_SCRATCH/elevation-terrain-files
# The roads with every crossing over the terrain graded from its ends, which
# the graded build reads instead of the download (stages/crossings.sh).
BICINO_CROSSINGS=$BICINO_SCRATCH/crossings
BICINO_AUDIT=$BICINO_SCRATCH/audit
BICINO_WORK=$BICINO_SCRATCH/work
# The VPS pulls from export/ with a read-only identity: markers, logs,
# evidence and the finished archives all live below it.
BICINO_EXPORT=$BICINO_SCRATCH/export
BICINO_CHAIN=$BICINO_EXPORT/chain
BICINO_LOGS=$BICINO_EXPORT/logs
BICINO_EVIDENCE=$BICINO_EXPORT/evidence

# Several runs can share one Docker host, as rehearsals on a laptop do, and
# container and network names are the host's. So every name a stage gives ends
# in the cksum of its scratch path, 667907303 for the builder's default, and
# every container a stage starts and every network it creates carries the
# label bicino.stage=STAGE@SCRATCH. A stage removes a container or a network
# by that label, by such a name or, for a graph build, by the label of its
# work directory, and by nothing else.
BICINO_RUN_ID=$(printf '%s' "$BICINO_SCRATCH" | cksum)
BICINO_RUN_ID=${BICINO_RUN_ID%% *}

# The production API image of 2026-11-24. It supplies rasterio, Shapely and
# the backend's dependencies. Move it with BICINO_MAP_PLATFORM_IMAGE when the
# production image has moved; the result file records the one that ran.
BICINO_MAP_PLATFORM_IMAGE=${BICINO_MAP_PLATFORM_IMAGE:-ghcr.io/seichris/open-bike-computer-map-platform@sha256:249544826b4bc5e8733787bb5b03394240ed7d11e11fa073e3cacc86037d7ff7}
BICINO_PLATFORM=linux/amd64
BICINO_TOPOGRAPHY_POLICY=/app/map-platform/config/topography-source-policy-v2.json

# A c4-highmem-24-lssd has 24 vCPUs. The ungraded build starts while the
# elevation stage is still opening tiles, so it gets fewer threads.
BICINO_ELEVATION_JOBS=${BICINO_ELEVATION_JOBS:-20}
BICINO_UNGRADED_THREADS=${BICINO_UNGRADED_THREADS:-16}
BICINO_GRADED_THREADS=${BICINO_GRADED_THREADS:-20}
BICINO_ELEVATION_ATTEMPTS=${BICINO_ELEVATION_ATTEMPTS:-4}
# Blocks whose crossings are found at once. The densest stream networks take
# a few GB each; the stage then grades all of them in one process.
BICINO_CROSSING_JOBS=${BICINO_CROSSING_JOBS:-6}

# Empty builds only the ungraded planet, the graph production serves today.
BICINO_OPENING_RADIUS=${BICINO_OPENING_RADIUS:-}
# The terrain sources of elevation-sources.json to put over the opened tiles:
# every id of that list it does not hold back, in its order, joined by commas, such as
# usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020. Empty grades with opened Copernicus alone.
BICINO_TERRAIN=${BICINO_TERRAIN:-}
# A record under releases/ of elevation tiles kept in a bucket, such as
# elevation-cache-2026-11-26.json. The elevation stage restores the record's
# sets instead of building them, and builds a set it cannot restore. Empty
# builds every tile.
BICINO_ELEVATION_CACHE=${BICINO_ELEVATION_CACHE:-}
# Rehearsals only: this machine's stand-in for the bucket, instead of Google.
BICINO_ELEVATION_CACHE_ENDPOINT=${BICINO_ELEVATION_CACHE_ENDPOINT:-}
# Where a hybrid build fetches the files a terrain source keeps a copy of in a
# bucket: empty for the bucket the source list names, at Google, as the
# builder's service account; http://127.0.0.1:PORT for a rehearsal's stand-in,
# which gets no token; none to read every file from its source's origin, which
# a run with a source kept in the bucket alone (GSI, CEDD) may not.
BICINO_TERRAIN_MIRROR_ENDPOINT=${BICINO_TERRAIN_MIRROR_ENDPOINT:-}
BICINO_PLANET_DATE=${BICINO_PLANET_DATE:-}
BICINO_TOOLS_COMMIT=${BICINO_TOOLS_COMMIT:-}
# The experiment of 2026-12-01, for sample rehearsals only: a rule of
# road_steps.py, such as line:600, by which the crossings stage also grades
# stretches of public roads with an implausible profile from their ends.
# Empty, as on every planet build, leaves the roads to the crossings alone.
BICINO_ROAD_STEPS=${BICINO_ROAD_STEPS:-}

# A sample run rehearses the chain on one city of elevation-probes.json. It
# is never release evidence: the result file says so.
BICINO_SAMPLE_CITY=${BICINO_SAMPLE_CITY:-}
BICINO_SAMPLE_REGION_URL=${BICINO_SAMPLE_REGION_URL:-}

bicino_fail() {
  echo "error: $*" >&2
  exit 1
}

bicino_now() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

bicino_is_sample() {
  [ -n "$BICINO_SAMPLE_CITY" ]
}

bicino_is_graded() {
  [ -n "$BICINO_OPENING_RADIUS" ]
}

bicino_is_hybrid() {
  [ -n "$BICINO_TERRAIN" ]
}

bicino_uses_cache() {
  [ -n "$BICINO_ELEVATION_CACHE" ]
}

# The ids of the terrain sources of elevation-sources.json that builds use,
# those it does not hold back, joined by commas. Loading the list checks
# that each source, a held one too, is approved, with the catalog and the
# area it pins.
bicino_listed_terrain() {
  python3 - "$BICINO_ROUTING" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import build_elevation
sources = build_elevation.load_terrain_sources(Path(sys.argv[1]) / "elevation-sources.json")
print(",".join(source.id for source in sources))
PY
}

# The ids of the listed terrain sources kept as tiles in the bucket alone,
# which no origin serves, joined by commas.
bicino_kept_terrain() {
  python3 - "$BICINO_ROUTING" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import build_elevation
sources = build_elevation.load_terrain_sources(Path(sys.argv[1]) / "elevation-sources.json")
print(",".join(source.id for source in sources if source.adapter in build_elevation.KEPT_RULES))
PY
}

bicino_validate_run() {
  [ -d "$BICINO_ROUTING" ] || bicino_fail "no routing tools at $BICINO_ROUTING"
  [[ "$BICINO_RUN_ID" =~ ^[0-9]{1,10}$ ]] || bicino_fail "cksum gave no id for $BICINO_SCRATCH, got: $BICINO_RUN_ID"
  [[ "$BICINO_MAP_PLATFORM_IMAGE" =~ ^ghcr\.io/seichris/open-bike-computer-map-platform@sha256:[0-9a-f]{64}$ ]] \
    || bicino_fail "BICINO_MAP_PLATFORM_IMAGE must be pinned by digest"
  if [ -n "$BICINO_OPENING_RADIUS" ] && [[ ! "$BICINO_OPENING_RADIUS" =~ ^[0-9]{2,4}$ ]]; then
    bicino_fail "BICINO_OPENING_RADIUS must be whole metres or empty, got: $BICINO_OPENING_RADIUS"
  fi
  if bicino_is_hybrid; then
    [[ "$BICINO_TERRAIN" =~ ^[a-z][a-z0-9-]{2,63}(,[a-z][a-z0-9-]{2,63})*$ ]] \
      || bicino_fail "BICINO_TERRAIN must be terrain source ids joined by commas, or empty, got: $BICINO_TERRAIN"
    bicino_is_graded || bicino_fail "BICINO_TERRAIN needs BICINO_OPENING_RADIUS: the terrain lies over opened tiles"
    # The build uses every source of the list, so the run names exactly
    # those. Every stage and setup.sh check it here: found only by the
    # elevation stage, a wrong value would let the ungraded build run for
    # hours and then go stale when the value is corrected.
    local listed
    listed=$(bicino_listed_terrain) || bicino_fail "cannot read the terrain sources of $BICINO_ROUTING/elevation-sources.json"
    [ "$listed" = "$BICINO_TERRAIN" ] \
      || bicino_fail "elevation-sources.json holds $listed, not BICINO_TERRAIN=$BICINO_TERRAIN"
    if [ "$BICINO_TERRAIN_MIRROR_ENDPOINT" = none ]; then
      local kept
      kept=$(bicino_kept_terrain) || bicino_fail "cannot read the terrain sources of $BICINO_ROUTING/elevation-sources.json"
      [ -z "$kept" ] || bicino_fail "BICINO_TERRAIN_MIRROR_ENDPOINT=none cannot read $kept: their tiles are kept in the bucket alone"
    fi
  fi
  if bicino_uses_cache; then
    [[ "$BICINO_ELEVATION_CACHE" =~ ^elevation-cache-[a-z0-9-]+\.json$ ]] \
      || bicino_fail "BICINO_ELEVATION_CACHE must name a record under releases/, such as elevation-cache-2026-11-26.json, got: $BICINO_ELEVATION_CACHE"
    bicino_is_graded || bicino_fail "BICINO_ELEVATION_CACHE needs BICINO_OPENING_RADIUS: an ungraded build reads no elevation"
    [ -f "$BICINO_ROUTING/releases/$BICINO_ELEVATION_CACHE" ] \
      || bicino_fail "no record $BICINO_ROUTING/releases/$BICINO_ELEVATION_CACHE"
  fi
  if [ -n "$BICINO_ELEVATION_CACHE_ENDPOINT" ]; then
    # A planet build reads the bucket the record names, at Google, and nothing else.
    { bicino_is_sample && bicino_uses_cache; } \
      || bicino_fail "BICINO_ELEVATION_CACHE_ENDPOINT is for a sample rehearsal with BICINO_ELEVATION_CACHE"
    [[ "$BICINO_ELEVATION_CACHE_ENDPOINT" =~ ^http://127\.0\.0\.1:[0-9]{2,5}$ ]] \
      || bicino_fail "BICINO_ELEVATION_CACHE_ENDPOINT must be http://127.0.0.1:PORT, got: $BICINO_ELEVATION_CACHE_ENDPOINT"
  fi
  if [ -n "$BICINO_TERRAIN_MIRROR_ENDPOINT" ] && [ "$BICINO_TERRAIN_MIRROR_ENDPOINT" != none ]; then
    bicino_is_sample || bicino_fail "BICINO_TERRAIN_MIRROR_ENDPOINT is for a sample rehearsal, or none"
    [[ "$BICINO_TERRAIN_MIRROR_ENDPOINT" =~ ^http://127\.0\.0\.1:[0-9]{2,5}$ ]] \
      || bicino_fail "BICINO_TERRAIN_MIRROR_ENDPOINT must be http://127.0.0.1:PORT or none, got: $BICINO_TERRAIN_MIRROR_ENDPOINT"
  fi
  local name
  for name in BICINO_ELEVATION_JOBS BICINO_UNGRADED_THREADS BICINO_GRADED_THREADS BICINO_ELEVATION_ATTEMPTS \
    BICINO_CROSSING_JOBS; do
    [[ "${!name}" =~ ^[1-9][0-9]?$ ]] || bicino_fail "$name must be a number from 1 to 99, got: ${!name}"
  done
  if [ -n "$BICINO_ROAD_STEPS" ]; then
    bicino_is_sample || bicino_fail "BICINO_ROAD_STEPS is an experiment for sample rehearsals"
    bicino_is_hybrid || bicino_fail "BICINO_ROAD_STEPS needs BICINO_TERRAIN: it runs in the crossings stage"
    [[ "$BICINO_ROAD_STEPS" =~ ^(line|opened|both|either|wide):[0-9]{1,4}(:0\.[0-9]{1,2})?$ ]] \
      || bicino_fail "BICINO_ROAD_STEPS must be MODE:CAP or MODE:CAP:LINE, as in line:600, got: $BICINO_ROAD_STEPS"
  fi
  if bicino_is_sample; then
    [[ "$BICINO_SAMPLE_REGION_URL" =~ ^https://download\.geofabrik\.de/[a-z0-9/-]+\.osm\.pbf$ ]] \
      || bicino_fail "a sample needs BICINO_SAMPLE_REGION_URL, a Geofabrik extract"
  else
    [[ "$BICINO_PLANET_DATE" =~ ^[0-9]{6}$ ]] \
      || bicino_fail "BICINO_PLANET_DATE must be the planet snapshot's YYMMDD, got: $BICINO_PLANET_DATE"
  fi
}

# The OSM input every later stage reads, and where it came from.
bicino_source_url() {
  if bicino_is_sample; then
    echo "$BICINO_SAMPLE_REGION_URL"
  else
    echo "https://planet.openstreetmap.org/pbf/planet-$BICINO_PLANET_DATE.osm.pbf"
  fi
}

bicino_source_file() {
  local url
  url=$(bicino_source_url)
  echo "$BICINO_INPUT/${url##*/}"
}

# The graph builds read the sample's box, a planet build the whole download.
bicino_roads_file() {
  if bicino_is_sample; then
    echo "$BICINO_INPUT/sample/roads.osm.pbf"
  else
    bicino_source_file
  fi
}

bicino_graded_name() {
  if bicino_is_hybrid; then
    echo "${BICINO_TERRAIN//,/+}-over-opened-$BICINO_OPENING_RADIUS"
  else
    echo "opened-$BICINO_OPENING_RADIUS"
  fi
}

# build_graph.py owns the Valhalla image pin; nothing here repeats it.
bicino_valhalla_image() {
  python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import build_graph; print(build_graph.IMAGE)' "$BICINO_ROUTING"
}

# Containers a killed stage left behind would block its next attempt. The
# label names the scratch root, so another run's containers are not found.
bicino_remove_containers() {
  local label=$1 ids
  ids=$(docker ps -aq --filter "label=$label")
  if [ -n "$ids" ]; then
    echo "removing containers labelled $label"
    # shellcheck disable=SC2086  # one id per word
    docker rm -f $ids >/dev/null
  fi
}

# Waits until a Valhalla service answers /status, and fails if it never does.
# Runs in the map-platform image so the serving networks can stay internal.
bicino_wait_for_valhalla() {
  local network=$1 seconds=$2
  shift 2
  docker run --rm --init --platform "$BICINO_PLATFORM" --network "$network" \
    --label "bicino.stage=$BICINO_STAGE@$BICINO_SCRATCH" --entrypoint python3 "$BICINO_MAP_PLATFORM_IMAGE" -c '
import sys, time, urllib.request
deadline = time.monotonic() + float(sys.argv[1])
for host in sys.argv[2:]:
    while True:
        try:
            urllib.request.urlopen(f"http://{host}:8002/status", timeout=5).read()
            print(f"{host} answers /status", flush=True)
            break
        except OSError as error:
            if time.monotonic() >= deadline:
                sys.exit(f"{host} did not answer /status within {sys.argv[1]} s: {error}")
            time.sleep(1)
' "$seconds" "$@"
}
