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

`--as-of YYMMDD` cuts the sample from the map as it was at that planet
snapshot, so that it can give the planet's gate rows exactly: a latest
extract carries the edits made since, and they move some routes by metres.
The region is then Geofabrik's extract of the first of the month before the
snapshot (`monthly_date`). Its daily changes are applied up to the first one
past the snapshot and the history is cut at the snapshot; the nodes the cut
loses, which the region's ways still name, are restored from their history
on the OpenStreetMap API. Anything that does not check out stops the run.
The boundaries fetched from the API (`adminWays`, `adminRelations`) are
today's, as they are without `--as-of`.
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import math
import re
import subprocess
import sys
import urllib.error
import urllib.request
import xml.etree.ElementTree as ElementTree
from pathlib import Path

SCHEMA = "bicino-routing-sample-v1"
GEOFABRIK = "https://download.geofabrik.de/"
OSM_API = "https://api.openstreetmap.org/api/0.6/{}/{}/full"
NODE_HISTORY = "https://api.openstreetmap.org/api/0.6/node/{}/history"
# A monthly extract is at most about 31 days older than the snapshot.
MAX_CHANGES = 40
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


def snapshot_time(planet_date):
    """The cut-off of planet-YYMMDD: the start of that day, UTC.

    A sample rewound to it gave the gate rows of the planet of 2026-11-16 to
    the metre (refresh history, "Every gate city as a sample").
    """
    return f"{planet_day(planet_date).isoformat()}T00:00:00Z"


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


def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": "osm-sample-prep/1"})
    with urllib.request.urlopen(request, timeout=300) as response:
        return response.read()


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


def rewind(city, region, planet_date, out, run=run, fetch=fetch, output=output):
    """The region as it was at planet-YYMMDD's snapshot, and a record of how it was made.

    `region` is an extract older than the snapshot. Its daily changes on
    Geofabrik are applied up to the first one that ends after the snapshot,
    and the history is cut at the snapshot. A node can leave the region's
    area in those changes while a way that still names it stays, so the cut
    can lack nodes; each is restored as it was at the snapshot.
    """
    snapshot = snapshot_time(planet_date)
    made = header_option(region, "osmosis_replication_timestamp", output)
    sequence = header_option(region, "osmosis_replication_sequence_number", output)
    if not re.fullmatch(TIMESTAMP, made) or not sequence.isdigit():
        raise ValueError(f"{region.name} records no replication state, so its daily changes cannot be found")
    if made > snapshot:
        raise ValueError(f"{region.name} is of {made}, after the snapshot {snapshot}")
    # The sequence numbers count the region's own change stream, which its header names.
    stream = header_option(region, "osmosis_replication_base_url", output).rstrip("/")
    if stream not in (f"{GEOFABRIK}{city['extract']}-updates", f"{GEOFABRIK}{city['extract']}/updates"):
        raise ValueError(f"{region.name} names the change stream {stream!r}, not {city['extract']}'s")
    updates = f"{GEOFABRIK}{city['extract']}/updates/"
    work = out / "rewind"
    work.mkdir(parents=True, exist_ok=True)
    first, changes = int(sequence) + 1, []
    for number in range(first, first + MAX_CHANGES):
        path = replication_path(number)
        try:
            state, ends = parse_state(fetch(f"{updates}{path}.state.txt").decode())
        except urllib.error.HTTPError as error:
            raise ValueError(f"{city['extract']} has no daily change {number} yet (HTTP {error.code}): "
                             f"the map after {snapshot} is not published") from None
        if state != number:
            raise ValueError(f"{updates}{path}.state.txt is of change {state}, not {number}")
        change = work / f"{number}.osc.gz"
        change.write_bytes(fetch(f"{updates}{path}.osc.gz"))
        changes.append(change)
        if ends > snapshot:
            break
    else:
        raise ValueError(f"{MAX_CHANGES} daily changes after {made} do not reach the snapshot {snapshot}")
    history, cut = work / "history.osh.pbf", work / "cut.osm.pbf"
    run("osmium", "apply-changes", "--with-history", region, *changes, "-o", history, "--overwrite")
    run("osmium", "time-filter", history, snapshot, "-o", cut, "--overwrite")
    lost = missing_nodes(cut, output)
    if len(lost) > MAX_RESTORED_NODES:
        raise ValueError(f"the cut at {snapshot} lacks {len(lost)} nodes, more than {MAX_RESTORED_NODES} to restore")
    rewound = out / f"{city['extract'].rsplit('/', 1)[-1]}-as-of-{planet_date}.osm.pbf"
    if lost:
        restored = work / "restored-nodes.osm"
        root = ElementTree.Element("osm", {"version": "0.6", "generator": "prepare_sample.py"})
        # A list first: Element.extend turns an error raised inside a generator into a TypeError.
        root.extend([node_at(number, snapshot, fetch) for number in lost])
        ElementTree.ElementTree(root).write(restored, encoding="utf-8", xml_declaration=True)
        run("osmium", "sort", restored, "-o", restored.with_suffix(".pbf"), "--overwrite")
        run("osmium", "merge", cut, restored.with_suffix(".pbf"), "-o", rewound, "--overwrite")
    else:
        cut.replace(rewound)
    still = missing_nodes(rewound, output)
    if still:
        raise ValueError(f"{rewound.name} still lacks {len(still)} nodes, such as n{still[0]}")
    for path in (*changes, history, cut):
        path.unlink(missing_ok=True)
    return rewound, {
        "planetDate": planet_date,
        "snapshot": snapshot,
        "regionTimestamp": made,
        "changes": {"url": updates, "first": first, "last": first + len(changes) - 1, "lastEnds": ends},
        "restoredNodes": lost,
    }


def prepare(city, region, url, out, run=run, fetch=fetch, output=output, planet_date=None):
    check_region_url(city, url)
    if planet_date is not None and url != region_url(city, monthly_date(planet_date)):
        raise ValueError(f"the map as of {planet_date} is rewound from "
                         f"{region_url(city, monthly_date(planet_date))}, not from {url}")
    out.mkdir(parents=True, exist_ok=True)
    source, as_of = region, None
    if planet_date is not None:
        source, as_of = rewind(city, region, planet_date, out, run, fetch, output)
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
