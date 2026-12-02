#!/usr/bin/env python3
"""Cut one city of elevation-probes.json out of a regional extract.

A city sample is a small graph of one city's box, built in minutes on a
laptop, on which an elevation source can be judged before a planet is graded.
This writes the inputs `build_graph.py --sample` needs:

- `roads.osm.pbf`: the city's `bbox`, cut with complete ways;
- `admin.osm.pbf`: the administrative boundaries of the whole extract.
  Valhalla keeps only whole country and state polygons, and the box cuts
  them, so `build_graph.py` takes them from here (`--admin-source`). The
  extract itself can cut them too, and the city then lists what to fetch
  from the OpenStreetMap API and merge in:
  - `adminWays`: members the state's boundary lacks. New York State lacks
    one and Illinois five. Valhalla's build log names them one at a time
    ("Illinois (122586) is missing way member 814758098"), and with no
    boundary at all the build fails;
  - `adminRelations`: the country's relation, complete, where the extract
    is a part of the country. Without it Valhalla writes no `admin_access`
    row, the country's default access rules, and the sample takes other
    ungraded routes than a planet graph (see the refresh history, "A sample
    needs the country relation");
- `probes.json`: the city's legs as smoke probes for `probe_graph.py`;
- `sample.json`: what was cut from what, and `elevationBounds`, the
  whole-degree bounds to pass to `build_elevation.py --bounds`.

The city names its Geofabrik extract as `extract`, for example
`north-america/us/illinois`. A city without one is `planetOnly`: nobody has
built it as a sample yet.

    python prepare_sample.py --city Chicago --region illinois-latest.osm.pbf \\
        --region-url https://download.geofabrik.de/north-america/us/illinois-latest.osm.pbf \\
        --out "$scratch/chicago"

`--as-of YYMMDD` cuts the sample from the map as it was when that planet
was dumped, so that it can give the planet's gate rows exactly: a latest
extract carries the edits made since, and they move some routes by metres.
The moment is the planet file's own replication timestamp, read from its
first block (planet-261116 holds the map of 2026-11-16T01:00:05Z). The
region is then Geofabrik's extract of the first of the month before
(`monthly_date`), with the region's daily changes that end by that moment.
A daily change that ends later keeps only each object's last version of the
day and writes deletions with the old version, so it cannot be cut; the
hours after the last daily change come from OpenStreetMap's minute changes
instead, which carry every version and deletion. Those cover the world, so
the result is cut back to the region's boundary as Geofabrik cuts it
(`osmium extract --strategy smart` with the region's `.poly`, which must cut
the monthly extract back to itself). Nodes its
ways still name and it lacks are restored from their history on the
OpenStreetMap API. Anything that does not line up exactly stops the run.
The boundaries fetched from the API (`adminWays`, `adminRelations`) are
today's, as they are without `--as-of`.
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import http.client
import json
import math
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
import xml.etree.ElementTree as ElementTree
from pathlib import Path

SCHEMA = "bicino-routing-sample-v1"
GEOFABRIK = "https://download.geofabrik.de/"
OSM_API = "https://api.openstreetmap.org/api/0.6/{}/{}/full"
NODE_HISTORY = "https://api.openstreetmap.org/api/0.6/node/{}/history"
PLANET = "https://planet.openstreetmap.org/pbf/planet-{}.osm.pbf"
MINUTES = "https://planet.openstreetmap.org/replication/minute/"
# The planet file's header block is the first of the file.
PLANET_HEAD_BYTES = 256 << 10
# A monthly extract is at most about 31 days older than the snapshot.
MAX_CHANGES = 40
# Geofabrik writes a daily change each evening, so the minutes after the last
# one are under a day (Berlin's rewind to planet-261116 took 214). One osmium
# process holds them all, and they cover the world, so more than 30 hours of
# them, as when Geofabrik is behind, stops the run.
MAX_MINUTES = 30 * 60
# Berlin's rewind to 2026-11-16 lost 27 nodes and Greater London's 146.
MAX_RESTORED_NODES = 2000


def file_identity(path):
    with path.open("rb") as stream:
        sha256 = hashlib.file_digest(stream, "sha256").hexdigest()
    return {"bytes": path.stat().st_size, "sha256": sha256}


def find_city(cities, name):
    city = next((city for city in cities if city["city"] == name), None)
    if city is None:
        raise ValueError(f"Unknown city: {name}")
    if not city.get("extract"):
        raise ValueError(f"{name} names no Geofabrik extract: it has not been built as a sample")
    return city


def region_url(city, date=None):
    """The city's extract on Geofabrik: the latest, or the one of a YYMMDD date.

    Geofabrik keeps `illinois-latest.osm.pbf` beside the region's folder and
    the dated files inside it: the last six days, the first of each of the
    last three months and the first of each year (as seen on 2026-12-02).
    """
    extract = city["extract"]
    if date is None:
        return f"{GEOFABRIK}{extract}-latest.osm.pbf"
    return f"{GEOFABRIK}{extract}/{extract.rsplit('/', 1)[-1]}-{date}.osm.pbf"


def check_region_url(city, url):
    extract = city["extract"]
    name = re.escape(extract.rsplit("/", 1)[-1])
    pattern = re.escape(GEOFABRIK + extract) + rf"(-latest|/{name}-(latest|[0-9]{{6}}))\.osm\.pbf"
    if not re.fullmatch(pattern, url):
        raise ValueError(f"{city['city']} is cut from {extract}, not from {url}")


def planet_day(planet_date):
    if not re.fullmatch(r"[0-9]{6}", planet_date or ""):
        raise ValueError(f"a planet date is YYMMDD, not {planet_date!r}")
    try:
        return datetime.date(2000 + int(planet_date[:2]), int(planet_date[2:4]), int(planet_date[4:]))
    except ValueError:
        raise ValueError(f"{planet_date} is no date") from None


def planet_snapshot(planet_date, work, head, output):
    """The moment planet-YYMMDD holds the map of: its header's replication timestamp."""
    day = planet_day(planet_date)
    path = work / f"planet-{planet_date}-head.osm.pbf"
    path.write_bytes(head(PLANET.format(planet_date), PLANET_HEAD_BYTES))
    moment = header_option(path, "osmosis_replication_timestamp", output)
    path.unlink()
    if not re.fullmatch(TIMESTAMP, moment):
        raise ValueError(f"planet-{planet_date}'s header names no replication timestamp, so its moment is unknown")
    # A dump starts around midnight of its date; planet-261116 records 01:00:05Z.
    start = datetime.datetime.combine(day, datetime.time(), datetime.timezone.utc)
    if not start - datetime.timedelta(hours=12) <= moment_of(moment) < start + datetime.timedelta(days=1):
        raise ValueError(f"planet-{planet_date} holds the map of {moment}, not of around {day.isoformat()}")
    return moment


def monthly_date(planet_date):
    """The YYMMDD of the newest monthly extract made before the snapshot.

    Geofabrik writes the extract of the first of a month that evening, after
    a snapshot of that day, so a snapshot on the first takes the month before.
    """
    return (planet_day(planet_date) - datetime.timedelta(days=1)).strftime("%y%m01")


TIMESTAMP = r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"


def replication_path(sequence):
    """Where Geofabrik keeps a daily change: 4951 is 000/004/951."""
    return f"{sequence // 1_000_000:03d}/{sequence // 1000 % 1000:03d}/{sequence % 1000:03d}"


def parse_state(text):
    """A replication state file's sequence number and timestamp."""
    values = dict(line.split("=", 1) for line in text.splitlines() if "=" in line and not line.startswith("#"))
    timestamp = values.get("timestamp", "").replace("\\:", ":")
    if not values.get("sequenceNumber", "").isdigit() or not re.fullmatch(TIMESTAMP, timestamp):
        raise ValueError(f"not a replication state: {text[:80]!r}")
    return int(values["sequenceNumber"]), timestamp


def elevation_bounds(bbox):
    """Whole-degree bounds holding every one-degree cell the box touches."""
    west, south, east, north = bbox
    return [math.floor(west), math.floor(south), math.floor(east) + 1, math.floor(north) + 1]


def smoke_probes(city):
    """The city's legs as probe_graph.py fixtures."""
    return [{"name": f"{city['city']}: {leg['name']}", "points": [leg["origin"], leg["destination"]],
             "route": True, "pushAllowed": True} for leg in city["legs"]]


def run(*command):
    print(f"+ {' '.join(map(str, command))}", flush=True)
    subprocess.run(command, check=True)


# A rewind makes some 450 requests; a dropped connection or a server error is retried.
FETCH_ATTEMPTS = 4


def fetch(url, headers=None, size=None, attempts=FETCH_ATTEMPTS, sleep=time.sleep):
    """The body at `url`, or its first `size` bytes. A missing file (4xx) fails at once."""
    request = urllib.request.Request(url, headers={"User-Agent": "osm-sample-prep/1", **(headers or {})})
    for attempt in range(1, attempts + 1):
        try:
            with urllib.request.urlopen(request, timeout=300) as response:
                return response.read() if size is None else response.read(size)
        except urllib.error.HTTPError as error:
            if error.code < 500 or attempt == attempts:
                raise
            error.close()
        except (urllib.error.URLError, http.client.HTTPException, OSError):
            if attempt == attempts:
                raise
        print(f"retrying {url} (attempt {attempt} of {attempts} failed)", flush=True)
        sleep(2 ** attempt)


def output(*command):
    """Run a command and keep what it printed, whatever its exit status."""
    print(f"+ {' '.join(map(str, command))}", flush=True)
    return subprocess.run(command, capture_output=True, text=True)


def header_option(path, key, output=output):
    result = output("osmium", "fileinfo", "-g", f"header.option.{key}", path)
    if result.returncode != 0:
        raise ValueError(f"osmium fileinfo failed on {path}: {result.stderr.strip()[-200:]}")
    return result.stdout.strip()


def missing_nodes(path, output=output):
    """The ids of the nodes the file's ways name and it lacks."""
    result = output("osmium", "check-refs", "--show-ids", path)
    ids = sorted({int(number) for number in re.findall(r"^n([0-9]+) in w[0-9]+$", result.stdout, re.M)})
    # check-refs exits 1 when it finds a gap, and with another status when it fails.
    if (result.returncode, bool(ids)) not in ((0, False), (1, True)):
        raise ValueError(f"osmium check-refs failed on {path}: {result.stderr.strip()[-200:]}")
    return ids


def node_at(number, snapshot, fetch=fetch):
    """The node as it was at the snapshot, from its history on the OpenStreetMap API."""
    versions = [node for node in ElementTree.fromstring(fetch(NODE_HISTORY.format(number))).findall("node")
                if node.get("id") == str(number) and node.get("timestamp", "") <= snapshot]
    if not versions:
        raise ValueError(f"node {number} did not exist at {snapshot}")
    node = max(versions, key=lambda version: int(version.get("version", 0)))
    if node.get("visible") == "false" or node.get("lat") is None or node.get("lon") is None:
        raise ValueError(f"node {number} was deleted at {snapshot}, yet a way of the map then names it")
    kept = ElementTree.Element("node", {key: node.get(key) for key in ("id", "version", "timestamp", "lat", "lon")})
    for tag in node.findall("tag"):
        ElementTree.SubElement(kept, "tag", {"k": tag.get("k"), "v": tag.get("v")})
    return kept


def fetch_head(url, size):
    """The first `size` bytes of a file, by an HTTP range request."""
    return fetch(url, headers={"Range": f"bytes=0-{size - 1}"}, size=size)


def moment_of(timestamp):
    return datetime.datetime.fromisoformat(timestamp.replace("Z", "+00:00"))


def minute_state(sequence, fetch=fetch):
    state, ends = parse_state(fetch(f"{MINUTES}{replication_path(sequence)}.state.txt").decode())
    if state != sequence:
        raise ValueError(f"minute state {sequence} names itself {state}")
    return ends


def minute_ending_at(moment, fetch=fetch):
    """The sequence of the minute change that ends exactly at `moment`.

    Geofabrik's daily changes and the planet dumps end where a minute change
    ends: planet-261116 at minute 7374505, Berlin's change 4965 at 7374291.
    """
    state, ends = parse_state(fetch(f"{MINUTES}state.txt").decode())
    target = moment_of(moment)
    for _ in range(30):
        step = int((target - moment_of(ends)).total_seconds() // 60)
        if step == 0:
            break
        state = max(state + step, 1)
        ends = minute_state(state, fetch)
    for sequence in (state, state - 1, state + 1, state - 2, state + 2):
        if minute_state(sequence, fetch) == moment:
            # An empty minute during an outage can repeat a timestamp; take the last one.
            for _ in range(60):
                if minute_state(sequence + 1, fetch) != moment:
                    return sequence
                sequence += 1
            raise ValueError(f"more than 60 minute changes end at {moment}")
    raise ValueError(f"no minute change ends at {moment}, so the minutes after it cannot be joined exactly")


def rewind(city, region, planet_date, out, run=run, fetch=fetch, output=output, head=fetch_head):
    """The region as it was in planet-YYMMDD, and a record of how it was made.

    `region` is an extract older than the planet. Its daily changes on
    Geofabrik that end by the planet's moment are applied, then the minute
    changes from the last of them to that moment; the history is cut at the
    moment and trimmed to the region's boundary. A node can leave the region
    while a way that still names it stays, so the trimmed map can lack nodes;
    each is restored as it was at the moment.
    """
    work = out / "rewind"
    work.mkdir(parents=True, exist_ok=True)
    snapshot = planet_snapshot(planet_date, work, head, output)
    made = header_option(region, "osmosis_replication_timestamp", output)
    sequence = header_option(region, "osmosis_replication_sequence_number", output)
    if not re.fullmatch(TIMESTAMP, made) or not sequence.isdigit():
        raise ValueError(f"{region.name} records no replication state, so its daily changes cannot be found")
    if made > snapshot:
        raise ValueError(f"{region.name} is of {made}, after the planet's moment {snapshot}")
    # The sequence numbers count the region's own change stream, which its header names.
    stream = header_option(region, "osmosis_replication_base_url", output).rstrip("/")
    if stream not in (f"{GEOFABRIK}{city['extract']}-updates", f"{GEOFABRIK}{city['extract']}/updates"):
        raise ValueError(f"{region.name} names the change stream {stream!r}, not {city['extract']}'s")
    updates = f"{GEOFABRIK}{city['extract']}/updates/"
    first, daily, last_end = int(sequence) + 1, [], made
    for number in range(first, first + MAX_CHANGES):
        path = replication_path(number)
        try:
            state, ends = parse_state(fetch(f"{updates}{path}.state.txt").decode())
        except urllib.error.HTTPError as error:
            if error.code != 404:
                raise ValueError(f"daily change {number} of {city['extract']}: HTTP {error.code}") from None
            break  # Not published yet: the minutes cover the rest.
        if state != number:
            raise ValueError(f"{updates}{path}.state.txt is of change {state}, not {number}")
        if ends <= last_end:
            raise ValueError(f"daily change {number} ends at {ends}, not after {last_end}")
        if ends > snapshot:
            break
        change = work / f"daily-{number}.osc.gz"
        change.write_bytes(fetch(f"{updates}{path}.osc.gz"))
        daily.append(change)
        last_end = ends
    else:
        raise ValueError(f"{MAX_CHANGES} daily changes after {made} do not reach the planet's moment {snapshot}")
    start = minute_ending_at(last_end, fetch)
    stop = start if last_end == snapshot else minute_ending_at(snapshot, fetch)
    if stop - start > MAX_MINUTES:
        raise ValueError(f"{stop - start} minute changes from {last_end} to {snapshot}, more than {MAX_MINUTES}")
    minutes, previous = [], last_end
    for number in range(start + 1, stop + 1):
        ends = minute_state(number, fetch)
        if ends < previous:
            raise ValueError(f"minute change {number} ends at {ends}, before {previous}")
        change = work / f"minute-{number}.osc.gz"
        change.write_bytes(fetch(f"{MINUTES}{replication_path(number)}.osc.gz"))
        minutes.append(change)
        previous = ends
    if previous != snapshot:
        raise ValueError(f"the minute changes end at {previous}, not at the planet's moment {snapshot}")
    history, cut, trimmed = work / "history.osh.pbf", work / "cut.osm.pbf", work / "trimmed.osm.pbf"
    run("osmium", "apply-changes", "--with-history", region, *daily, *minutes, "-o", history, "--overwrite")
    run("osmium", "time-filter", history, snapshot, "-o", cut, "--overwrite")
    # The minute changes cover the world; keep what Geofabrik's extract of the region would hold.
    boundary = work / "region.poly"
    name = city["extract"].rsplit("/", 1)[-1]
    boundary.write_bytes(fetch(f"{GEOFABRIK}{city['extract']}/{name}.poly"))
    # The boundary is today's; it must still cut the region's own extract back to itself.
    itself = work / "region-trimmed.osm.pbf"
    run("osmium", "extract", "-p", boundary, "--strategy", "smart", region, "-o", itself, "--overwrite")
    same = output("osmium", "diff", "--quiet", region, itself)
    itself.unlink(missing_ok=True)
    if same.returncode != 0:
        raise ValueError(f"{name}.poly does not cut {region.name} back to itself (osmium diff exit "
                         f"{same.returncode}): the region's boundary is not the one its extract was cut with")
    run("osmium", "extract", "-p", boundary, "--strategy", "smart", cut, "-o", trimmed, "--overwrite")
    lost = missing_nodes(trimmed, output)
    if len(lost) > MAX_RESTORED_NODES:
        raise ValueError(f"the map at {snapshot} lacks {len(lost)} nodes, more than {MAX_RESTORED_NODES} to restore")
    rewound = out / f"{name}-as-of-{planet_date}.osm.pbf"
    if lost:
        restored = work / "restored-nodes.osm"
        root = ElementTree.Element("osm", {"version": "0.6", "generator": "prepare_sample.py"})
        # A list first: Element.extend turns an error raised inside a generator into a TypeError.
        root.extend([node_at(number, snapshot, fetch) for number in lost])
        ElementTree.ElementTree(root).write(restored, encoding="utf-8", xml_declaration=True)
        run("osmium", "sort", restored, "-o", restored.with_suffix(".pbf"), "--overwrite")
        run("osmium", "merge", trimmed, restored.with_suffix(".pbf"), "-o", rewound, "--overwrite")
    else:
        trimmed.replace(rewound)
    still = missing_nodes(rewound, output)
    if still:
        raise ValueError(f"{rewound.name} still lacks {len(still)} nodes, such as n{still[0]}")
    for path in (*daily, *minutes, history, cut, trimmed):
        path.unlink(missing_ok=True)
    return rewound, {
        "planetDate": planet_date,
        "snapshot": snapshot,
        "regionTimestamp": made,
        "changes": {"url": updates, "first": first, "count": len(daily), "lastEnds": last_end},
        "minutes": {"url": MINUTES, "first": start + 1, "last": stop},
        "boundary": {"url": f"{GEOFABRIK}{city['extract']}/{name}.poly", **file_identity(boundary)},
        "restoredNodes": lost,
    }


def prepare(city, region, url, out, run=run, fetch=fetch, output=output, planet_date=None, head=fetch_head):
    check_region_url(city, url)
    if planet_date is not None and url != region_url(city, monthly_date(planet_date)):
        raise ValueError(f"the map as of {planet_date} is rewound from "
                         f"{region_url(city, monthly_date(planet_date))}, not from {url}")
    out.mkdir(parents=True, exist_ok=True)
    source, as_of = region, None
    if planet_date is not None:
        source, as_of = rewind(city, region, planet_date, out, run, fetch, output, head)
    west, south, east, north = city["bbox"]
    roads, admin = out / "roads.osm.pbf", out / "admin.osm.pbf"
    run("osmium", "extract", "-b", f"{west},{south},{east},{north}", "--strategy", "complete_ways",
        source, "-o", roads, "--overwrite")
    wanted = [("way", way) for way in city.get("adminWays", [])]
    wanted += [("relation", relation) for relation in city.get("adminRelations", [])]
    boundaries = out / "admin-region.osm.pbf" if wanted else admin
    run("osmium", "tags-filter", source, "r/boundary=administrative", "-o", boundaries, "--overwrite")
    if wanted:
        fetched = []
        for kind, number in wanted:
            answer = out / f"{kind}-{number}.osm"
            answer.write_bytes(fetch(OSM_API.format(kind, number)))
            # The API does not order its answer the way osmium merge needs it.
            run("osmium", "sort", answer, "-o", answer.with_suffix(".osm.pbf"), "--overwrite")
            fetched.append(answer.with_suffix(".osm.pbf"))
        patch, kept = out / "admin-patch.osm.pbf", out / "admin-kept.osm.pbf"
        run("osmium", "merge", *fetched, "-o", patch, "--overwrite")
        # The API's objects are newer than the extract's. Drop the extract's
        # copies so that no object is in the input twice.
        run("osmium", "removeid", boundaries, "-I", patch, "-o", kept, "--overwrite")
        run("osmium", "merge", kept, patch, "-o", admin, "--overwrite")
    (out / "probes.json").write_text(json.dumps(smoke_probes(city), indent=1) + "\n")
    sample = {
        "schema": SCHEMA,
        "city": city["city"],
        "bbox": city["bbox"],
        "elevationBounds": elevation_bounds(city["bbox"]),
        "region": {"url": url, **file_identity(region)},
        "roads": file_identity(roads),
        "admin": file_identity(admin),
        "adminWays": city.get("adminWays", []),
        "adminRelations": city.get("adminRelations", []),
    }
    if as_of:
        sample["asOf"] = {**as_of, "rewound": file_identity(source)}
    (out / "sample.json").write_text(json.dumps(sample, indent=1) + "\n")
    return sample


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--city", required=True)
    parser.add_argument("--region", required=True, type=Path, help="The city's Geofabrik extract")
    parser.add_argument("--region-url", required=True, help="Where the extract was downloaded from")
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--probes", type=Path, default=Path(__file__).with_name("elevation-probes.json"))
    parser.add_argument("--as-of", metavar="YYMMDD",
                        help="Rewind the region, the monthly extract before it, to this planet snapshot")
    args = parser.parse_args(argv)
    try:
        city = find_city(json.loads(args.probes.read_text()), args.city)
        sample = prepare(city, args.region.resolve(strict=True), args.region_url, args.out.resolve(),
                         planet_date=args.as_of)
    except ValueError as error:
        parser.error(str(error))
    print(f"Sample inputs: {args.out.resolve()} (elevation bounds {' '.join(map(str, sample['elevationBounds']))})")


if __name__ == "__main__":
    sys.exit(main())
