#!/usr/bin/env python3
"""Build one Valhalla bicycle archive from a checksum-verified OSM snapshot.

`worldwide-gap` clips the planet to the coverage mask (the places Apple Maps
has no cycling directions, plus border bands). `planet` keeps the whole planet
for Create a Route's Road, Gravel and Everyday routes everywhere.
"""

import argparse
import hashlib
import json
import os
import re
import sqlite3
import struct
import subprocess
import tarfile
from pathlib import Path

import graph_lua


IMAGE = "ghcr.io/valhalla/valhalla-scripted@sha256:b523b803483d1b0e5f3cd506e8b55b010d0477e614a152c1f833c4451ede8228"
PLATFORM = "linux/amd64"
ARCHIVE_NAME = "valhalla_tiles.tar"
INDEX_ENTRY = struct.Struct("<QLL")
TILE_PATH = re.compile(r"([0-2])/([0-9]{3}(?:/[0-9]{3}){1,2})\.gph")
ROUTING_RELATIONS = ("r/type=restriction,restriction:bicycle", "r/route=ferry,bicycle")
COVERAGES = ("worldwide-gap", "planet")
PLANET_URL = re.compile(r"https://planet\.openstreetmap\.org/pbf/planet-[0-9]{6}\.osm\.pbf")


def file_identity(path):
    with path.open("rb") as stream:
        sha256 = hashlib.file_digest(stream, "sha256").hexdigest()
    return {"bytes": path.stat().st_size, "sha256": sha256}


def archive_tile_count(path):
    archive_size = path.stat().st_size
    with tarfile.open(path, "r:") as archive:
        index = archive.next()
        if (
            index is None or not index.isfile() or index.name != "index.bin"
            or index.offset_data != tarfile.BLOCKSIZE
            or index.size == 0 or index.size >= archive_size or index.size % INDEX_ENTRY.size
        ):
            raise ValueError("Archive must start with a nonempty Valhalla index")
        records = archive.extractfile(index).read()
        locations = {}
        tile_ids = set()
        for member in archive:
            if member is index:
                continue
            match = TILE_PATH.fullmatch(member.name)
            if not member.isfile() or not match or not member.size:
                raise ValueError(f"Unexpected Valhalla archive member: {member.name}")
            level, tile = match.groups()
            tile_id = (int(tile.replace("/", "")) << 3) | int(level)
            if tile_id in tile_ids or member.offset_data + member.size > archive_size:
                raise ValueError(f"Duplicate or truncated Valhalla tile: {member.name}")
            locations[member.offset_data] = (tile_id, member.size)
            tile_ids.add(tile_id)
        for offset, tile_id, size in INDEX_ENTRY.iter_unpack(records):
            if locations.pop(offset, None) != (tile_id, size):
                raise ValueError(f"Invalid Valhalla index at tile {tile_id}")
        if locations:
            raise ValueError("Valhalla index does not cover every tile")
        return len(tile_ids)


def run(*command):
    print(f"+ {' '.join(map(str, command))}", flush=True)
    subprocess.run(command, check=True)


def work_directory(path):
    """The build directory as the caller named it, only made absolute.

    The planet builder finds a killed build's container by the label that
    holds this path, and it looks for the path it passed. A symbolic link in
    it is therefore kept; Docker follows it when it mounts the directory.
    """
    return path if path.is_absolute() else Path(os.path.abspath(path))


NO_ELEVATION = re.compile(r"Elevation storage directory does not exist")


def run_valhalla(work, script, threads, log_name, volumes):
    """Run Valhalla tools in the pinned image with only local inputs mounted."""
    log_path = work / log_name
    mounts = [argument for source, target in volumes for argument in ("--volume", f"{source}:{target}:ro")]
    # The container has no network or cloud credentials.
    with log_path.open("w") as log:
        subprocess.run(
            [
                "docker", "run", "--rm", "--network", "none", "--platform", PLATFORM,
                "--user", f"{os.getuid()}:{os.getgid()}",
                # The builder finds and removes a killed build's container by this.
                "--label", f"bicino.work={work}",
                "--volume", f"{work}:/work", *mounts,
                "--entrypoint", "/bin/bash", IMAGE, "-euc", script, "_", str(threads),
            ],
            check=True, stdout=log, stderr=subprocess.STDOUT,
        )
    return log_path, log_path.read_text(errors="replace")


GRAPH_LUA = "graph.lua"


def valhalla_build(work, admin_input, roads, threads, elevation=None, all_bridges=False):
    """Build and pack the tiles; `elevation` grades edges for `use_hills`.

    Elevation must be there when the tiles are built. Running Valhalla's
    elevation stage on finished tiles (alone or followed by validate) does
    not give the same graph: on 2026-11-24 such a graph answered some
    /locate calls with HTTP 500.

    Every build uses the image's tagging rules as graph_lua.py changes them
    for a bicycle graph: a way or barrier is private by the tags that apply
    to a bicycle. `all_bridges` also makes every `bridge` value but `no`,
    `false` and `0` a bridge. A graph graded with a terrain model needs it;
    its ungraded twin needs it too, so that the two differ in elevation
    alone.
    """
    volumes = [(admin_input, "/input/admin.osm.pbf"), (roads, "/input/roads.osm.pbf"),
               (Path(graph_lua.__file__).resolve(), "/tools/graph_lua.py")]
    flag = " --all-bridges" if all_bridges else ""
    script = f"""python3 /tools/graph_lua.py /usr/local/bin/valhalla_build_tiles /work/{GRAPH_LUA}{flag}
valhalla_build_config --mjolnir-tile-dir /work/tiles \\
  --mjolnir-tile-extract /work/valhalla_tiles.tar --mjolnir-admin /work/admin.sqlite \\
  --mjolnir-concurrency "$1" --additional-data-elevation /elevation \\
  --mjolnir-graph-lua-name /work/{GRAPH_LUA} > /work/valhalla.json
valhalla_build_admins -c /work/valhalla.json /input/admin.osm.pbf
test -s /work/admin.sqlite
valhalla_build_tiles -c /work/valhalla.json -j "$1" /input/roads.osm.pbf
valhalla_build_extract -c /work/valhalla.json
"""
    if elevation is not None:
        volumes.append((elevation, "/elevation"))
    log_path, log = run_valhalla(work, script, threads, "valhalla-build.log", volumes)
    if f"Using LUA script: /work/{GRAPH_LUA}" not in log or not (work / GRAPH_LUA).is_file():
        raise ValueError(f"Valhalla did not build with the changed tagging rules: {log_path}")
    if re.search(r"Admin db.*not found|Not saving admin information", log, re.IGNORECASE):
        raise ValueError(f"Valhalla did not use the administrative database: {log_path}")
    if elevation is not None and NO_ELEVATION.search(log):
        raise ValueError(f"Valhalla did not use the elevation tiles: {log_path}")
    with sqlite3.connect(f"file:{work / 'admin.sqlite'}?mode=ro", uri=True) as database:
        count = database.execute("SELECT count(*) FROM admins").fetchone()[0]
    if count == 0:
        raise ValueError("Valhalla administrative database contains no boundaries")


def graph_lua_identity(work, all_bridges=False):
    """What the manifest records about the tagging rules: the changes made to the image's own, and the result."""
    return {"rules": graph_lua.rules(all_bridges), "baseSha256": graph_lua.GRAPH_LUA_SHA256,
            **file_identity(work / GRAPH_LUA)}


def needs_all_bridges(elevation_record):
    """A terrain model holds the ground under a deck, so its graph needs every bridge marked as one."""
    method = (elevation_record or {}).get("method") or {}
    return method.get("name") == "terrain-over-opening"


def elevation_identity(elevation, sample=False):
    """The elevation manifest's identity; only a sample may use a partial run.

    `method` is how the posts were processed after resampling: null for raw
    Copernicus posts, or the opening and the raw tiles it read.
    """
    path = elevation / "elevation-manifest.json"
    manifest = json.loads(path.read_text())
    if manifest.get("schema") != "bicino-valhalla-elevation-v1" or not manifest.get("cells"):
        raise ValueError(f"Not a Valhalla elevation manifest: {path}")
    if not sample and (manifest.get("bounds") is not None or manifest.get("catalogCells") != manifest["cells"]):
        raise ValueError(f"Elevation tiles cover only part of the source catalog: {path}")
    return {
        "manifest": file_identity(path),
        "cells": manifest["cells"],
        "cellListSha256": manifest["cellListSha256"],
        "sources": [source["id"] for source in manifest["sources"] if source["cells"]],
        "method": manifest.get("method"),
    }


CROSSINGS_SCHEMA = "bicino-crossing-split-v1"
CROSSINGS_RECORD = "crossings.json"


def precomputed_crossings(directory, source_identity, elevation_record):
    """The roads crossing_stage.py rewrote, and their record, if they were made of this build's inputs.

    The record names the OSM file the crossings were found in, the elevation tiles they were graded
    against and the rewritten roads, each by its SHA-256. Anything else is refused: a stale result
    would put another planet's roads, or bridges graded on other tiles, into this graph. Only the
    standard library is used, as the builder runs this file with its host's Python.
    """
    record = json.loads((directory / CROSSINGS_RECORD).read_text())
    if record.get("schema") != CROSSINGS_SCHEMA:
        raise ValueError(f"{directory / CROSSINGS_RECORD} is not a {CROSSINGS_SCHEMA} record")
    if (record.get("roads") or {}).get("sha256") != source_identity["sha256"]:
        raise ValueError("the crossings were found in another OSM file than --source")
    if (record.get("elevation") or {}).get("sha256") != elevation_record["manifest"]["sha256"]:
        raise ValueError("the crossings were graded against other elevation tiles than --elevation")
    name = (record.get("out") or {}).get("file")
    if not isinstance(name, str) or Path(name).name != name or not name.endswith(".osm.pbf"):
        raise ValueError("the crossings record names no rewritten roads beside it")
    roads = directory / name
    found = file_identity(roads)
    if (found["bytes"], found["sha256"]) != (record["out"].get("bytes"), record["out"].get("sha256")):
        raise ValueError(f"{roads} is not the file the crossings record names")
    return roads, {key: value for key, value in record.items() if key != "fixed"}


def prepare_inputs(source, work, mask, admin_source=None, sample=False):
    """The admin and road inputs for Valhalla.

    A sample cut from a regional extract takes its boundaries from
    `admin_source`, the uncut extract: Valhalla keeps only whole country and
    state polygons, and a city's box cuts them. Its long routes always reach
    past the extract, so only a release build must have every relation member.
    """
    admin = work / "admin.osm.pbf"
    run("osmium", "tags-filter", admin_source or source, "r/boundary=administrative", "-o", admin)
    roads = source
    if mask is not None:
        clipped = work / "complete-ways.osm.pbf"
        relation_ids = work / "routing-relation-ids.osm.pbf"
        closure = work / "routing-relation-closure.osm.pbf"
        roads = work / "roads.osm.pbf"
        run(
            "osmium", "extract", "-p", mask, "--strategy", "complete_ways",
            source, "-o", clipped,
        )
        run("osmium", "tags-filter", "--omit-referenced", clipped, *ROUTING_RELATIONS, "-o", relation_ids)
        run("osmium", "getid", "--add-referenced", source, "-I", relation_ids, "-o", closure)
        # Both files came from the same immutable snapshot. Every copy of an
        # object therefore has the same version and tags.
        run("osmium", "merge", clipped, closure, "-o", roads)
    run("osmium", "check-refs", roads)
    relations = work / "routing-relations.osm.pbf"
    run("osmium", "tags-filter", roads, *ROUTING_RELATIONS, "-o", relations)
    if not sample:
        run("osmium", "check-refs", "--check-relations", relations)
    return admin, roads


def argument_error(coverage, sample, mask, source_url):
    """Why this combination cannot build a release, or None."""
    if sample:
        return None
    if not PLANET_URL.fullmatch(source_url):
        return "Release builds require a dated OpenStreetMap planet snapshot"
    if coverage == "worldwide-gap" and mask is None:
        return "Worldwide-gap builds require a mask"
    if coverage == "planet" and mask is not None:
        return "Planet builds keep the whole planet and take no mask"
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True, type=Path)
    parser.add_argument("--source-sha256", required=True)
    parser.add_argument("--source-url", required=True, help="Dated source or source receipt")
    parser.add_argument("--work", required=True, type=Path, help="A new build directory on scratch")
    parser.add_argument("--threads", type=int, default=8)
    parser.add_argument("--mask", type=Path, help="Inclusion mask")
    parser.add_argument("--coverage", choices=COVERAGES, default="worldwide-gap")
    parser.add_argument("--sample", action="store_true",
                        help="Build a development sample; relations may miss members")
    parser.add_argument("--admin-source", type=Path,
                        help="With --sample: take administrative boundaries from this uncut extract")
    parser.add_argument("--policy", type=Path, default=Path(__file__).with_name("coverage.json"))
    parser.add_argument("--elevation", type=Path, help="HGT tiles written by build_elevation.py")
    parser.add_argument("--all-bridges", action="store_true",
                        help="Mark every bridge value that does not say no as a bridge; for terrain-graded graphs "
                             "and their twins")
    parser.add_argument("--crossings", type=Path, nargs="+", metavar="SITES",
                        help="Site files of crossing_steps.py: grade the road over every crossing whose terrain "
                             "reads a false step from its ends, as a bridge (crossing_split.py); needs --elevation")
    parser.add_argument("--crossings-from", type=Path, metavar="DIR",
                        help="The same, done already by crossing_stage.py: its crossings.json and the roads it "
                             "rewrote, which must have been made from --source and --elevation")
    args = parser.parse_args()
    if not 1 <= args.threads <= 64:
        parser.error("--threads must be between 1 and 64")
    elevation = args.elevation.resolve(strict=True) if args.elevation else None
    error = argument_error(args.coverage, args.sample, args.mask, args.source_url)
    if error:
        parser.error(error)
    if args.admin_source and not args.sample:
        parser.error("--admin-source is for samples; a release takes its boundaries from --source")
    admin_source = args.admin_source.resolve(strict=True) if args.admin_source else None
    source = args.source.resolve(strict=True)
    source_identity = file_identity(source)
    if source_identity["sha256"] != args.source_sha256:
        parser.error("Source SHA-256 does not match")
    work = work_directory(args.work)
    mask = args.mask.resolve(strict=True) if args.mask else None
    mask_identity = file_identity(mask) if mask else None
    policy_identity = file_identity(args.policy) if mask else None
    elevation_record = elevation_identity(elevation, args.sample) if elevation else None
    if needs_all_bridges(elevation_record) and not args.all_bridges:
        parser.error("--elevation holds a terrain model: pass --all-bridges, and to the ungraded build it is "
                     "compared with")
    if args.crossings and elevation is None:
        parser.error("--crossings reads the road's heights from --elevation")
    if args.crossings_from and args.crossings:
        parser.error("--crossings-from takes crossings found already; do not pass --crossings as well")
    if args.crossings_from and elevation is None:
        parser.error("--crossings-from belongs to a graded build: pass its --elevation")
    if args.crossings_from and mask is not None:
        parser.error("--crossings-from rewrote the whole --source; a masked build builds from other roads")
    crossings_from = args.crossings_from.resolve(strict=True) if args.crossings_from else None
    crossing_sites = [path.resolve(strict=True) for path in args.crossings or []]
    work.mkdir(mode=0o700)
    admin, roads = prepare_inputs(source, work, mask, admin_source, args.sample)
    crossings = None
    if crossing_sites:
        import crossing_split

        crossings, _ = crossing_split.run(roads, crossing_sites, elevation, work / "roads-crossings.osm.pbf",
                                          work=work)
        roads = work / "roads-crossings.osm.pbf"
        run("osmium", "check-refs", roads)
    elif crossings_from:
        roads, crossings = precomputed_crossings(crossings_from, source_identity, elevation_record)
        run("osmium", "check-refs", roads)
    print(f"Building Valhalla graph. Log: {work / 'valhalla-build.log'}", flush=True)
    valhalla_build(work, admin, roads, args.threads, elevation, args.all_bridges)
    archive = work / ARCHIVE_NAME
    manifest = {
        "schema": "bicino-valhalla-graph-v1",
        "coverage": "development-sample" if args.sample else args.coverage,
        "source": {"url": args.source_url, **source_identity},
        "mask": mask_identity,
        "policy": policy_identity,
        "builder": {"image": IMAGE, "platform": PLATFORM, "threads": args.threads,
                    "graphLua": graph_lua_identity(work, args.all_bridges)},
        "configuration": file_identity(work / "valhalla.json"),
        "admin": file_identity(work / "admin.sqlite"),
        **({"adminSource": file_identity(admin_source)} if admin_source else {}),
        "elevation": elevation_record,
        "crossings": crossings,
        "maskedInputBytes": roads.stat().st_size,
        "archive": {"name": ARCHIVE_NAME, "tiles": archive_tile_count(archive), **file_identity(archive)},
    }
    report = work / "manifest.json"
    with report.open("x") as stream:
        json.dump(manifest, stream, indent=2)
        stream.write("\n")
    print(f"Verified archive manifest: {report}", flush=True)


if __name__ == "__main__":
    main()
