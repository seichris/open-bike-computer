#!/usr/bin/env python
"""Copy the area ways GDAL may hide behind relations into their own PBF.

``extract_building_relations.py`` lists every closed area way that is an outer
of a multipolygon or boundary relation as ``relationOuterWays``. This helper
copies exactly those ways, with their tags and every referenced node present in
the source, into a relation-free PBF. ``pbf_to_geojson.sh`` converts it with
the same GDAL options, so each candidate has the geometry, projection and
attribute shape of any other closed way, and ``extract_features.py`` keeps what
GDAL's own output lost (see ``relation_outers.py``). Nodes missing from a
clipped source are left out exactly as GDAL leaves them out of the original
conversion. No output is written when there are no candidates.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import osmium

from relation_outers import relation_outer_ways


def candidate_way_ids(relations_path: Path) -> set[int]:
    value = json.loads(relations_path.read_text(encoding="utf-8"))
    return {int(key[1:]) for key in relation_outer_ways(value)}


def copy_ways(source_pbf: Path, relations_path: Path, output_pbf: Path) -> int:
    wanted = candidate_way_ids(relations_path)
    output_pbf.unlink(missing_ok=True)
    if not wanted:
        return 0
    ways = []
    for way in osmium.FileProcessor(str(source_pbf), osmium.osm.WAY):
        if way.id in wanted:
            ways.append(
                osmium.osm.mutable.Way(
                    id=way.id,
                    version=way.version,
                    nodes=[node.ref for node in way.nodes],
                    tags={tag.k: tag.v for tag in way.tags},
                )
            )
    if {way.id for way in ways} != wanted:
        raise ValueError("a relation outer way is missing from the source")
    referenced = {ref for way in ways for ref in way.nodes}
    nodes = []
    for node in osmium.FileProcessor(str(source_pbf), osmium.osm.NODE):
        if node.id in referenced:
            nodes.append(
                osmium.osm.mutable.Node(
                    id=node.id, version=node.version, location=node.location
                )
            )
    writer = osmium.SimpleWriter(str(output_pbf))
    try:
        # PBF consumers expect nodes before ways, each in ascending order.
        for node in sorted(nodes, key=lambda item: item.id):
            writer.add_node(node)
        for way in sorted(ways, key=lambda item: item.id):
            writer.add_way(way)
    finally:
        writer.close()
    return len(ways)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("source_pbf", type=Path)
    parser.add_argument("relations", type=Path)
    parser.add_argument("output_pbf", type=Path)
    args = parser.parse_args()
    converted = copy_ways(args.source_pbf, args.relations, args.output_pbf)
    if converted:
        print(f"Copied {converted} relation outer area candidates", flush=True)


if __name__ == "__main__":
    main()
