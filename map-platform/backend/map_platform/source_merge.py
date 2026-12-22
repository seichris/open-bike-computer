"""Build one clipped, verified OSM snapshot from adjacent Geofabrik extracts."""
from __future__ import annotations

import re
import subprocess
from pathlib import Path
from typing import Callable

from .models import Bounds


class UnsafeMerge(RuntimeError):
    """The available extracts cannot safely be used as one snapshot."""


def merge_extracts(
    paths: list[Path], bounds: Bounds, target: Path, *,
    run: Callable[[list[str]], str], check_capacity: Callable[[], None],
) -> str:
    """All subprocesses share the worker's cancellation and resource policy."""
    def osmium(*args):
        check_capacity()
        try:
            return run(["osmium", *map(str, args)]).strip()
        except subprocess.CalledProcessError as exc:
            check_capacity()
            raise UnsafeMerge(f"osmium {args[0]} failed for combined source") from exc

    # Geofabrik sequence numbers are per extract. The replication instant
    # identifies the common OSM state, even across different update streams.
    timestamps = {
        osmium("fileinfo", "-g", "header.option.osmosis_replication_timestamp", path)
        for path in paths
    }
    stamp = timestamps.pop()
    if timestamps or not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", stamp):
        raise UnsafeMerge("missing or inconsistent replication timestamps")

    bbox = ",".join(map(str, bounds.to_list()))
    clips = []
    for index, path in enumerate(paths):
        clip = target.parent / f"part-{index}.osm.pbf"
        osmium("extract", "--bbox", bbox, "--strategy=smart",
               "--option=types=multipolygon,building", path, "-o", clip)
        clips.append(clip)
    # Merge removes identical type/id/version overlaps. Reject multiple
    # versions of one object, incomplete ways and broken renderable relations.
    osmium("merge", *clips, "--output-header", f"osmosis_replication_timestamp={stamp}",
           "-o", target)
    if osmium("fileinfo", "-e", "-g", "data.multiple_versions", target) != "no":
        raise UnsafeMerge("conflicting object versions in combined source")
    osmium("check-refs", target)
    relations = target.parent / "relations.osm.pbf"
    osmium("tags-filter", target, "r/type=multipolygon,building", "-o", relations)
    osmium("check-refs", "-r", relations)
    return stamp
