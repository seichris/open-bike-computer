#!/usr/bin/env python
"""Give GDAL the drawable part of relations the source holds only in part.

GDAL ignores a multipolygon completely when one of its ways is missing. The
source index records which building relations can still be drawn without their
missing members (see ``incomplete_relations.py``). This helper copies the
clipped PBF with exactly those relations reduced; everything else is copied
unchanged. No output is written when the clip contains none of them.

A clipped relation that lists neither its source members nor the reduced ones
was changed by our own tools, which fails the job.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import osmium

from building_source_index import BuildingSourceIndex, BuildingSourceIndexError


def _members(relation) -> list[dict[str, str]]:
    return [
        {"type": member.type, "key": f"{member.type}{member.ref}", "role": member.role}
        for member in relation.members
    ]


def _only(pbf: Path, relation_keys, entities=osmium.osm.ALL):
    ids = osmium.filter.IdFilter([int(key[1:]) for key in relation_keys])
    return (
        osmium.FileProcessor(str(pbf), entities)
        .with_filter(osmium.filter.EntityFilter(osmium.osm.RELATION))
        .with_filter(ids.enable_for(osmium.osm.RELATION))
    )


def repair_relations(source_pbf: Path, manifest: Path, output_pbf: Path) -> list[str]:
    output_pbf.unlink(missing_ok=True)
    index = BuildingSourceIndex.from_manifest(manifest, validate_database=False)
    repairs = index.repaired_relations()
    if not repairs:
        return []
    affected = []
    for relation in _only(source_pbf, repairs, osmium.osm.RELATION):
        key = f"r{relation.id}"
        members = _members(relation)
        if members == repairs[key]["members"]:
            continue
        if members != repairs[key]["sourceMembers"]:
            raise BuildingSourceIndexError(
                "building_relation_incomplete",
                f"source relation {key} is incomplete",
            )
        affected.append(key)
    if not affected:
        return []
    copied = _only(source_pbf, affected)
    writer = osmium.SimpleWriter(str(output_pbf), header=copied.header)
    try:
        # Everything the filters reject is copied without passing Python.
        for relation in copied.handler_for_filtered(writer):
            writer.add_relation(
                relation.replace(
                    members=[
                        (member["type"], int(member["key"][1:]), member["role"])
                        for member in repairs[f"r{relation.id}"]["members"]
                    ]
                )
            )
    finally:
        writer.close()
    return affected


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source_pbf", type=Path)
    parser.add_argument("source_index_manifest", type=Path)
    parser.add_argument("output_pbf", type=Path)
    args = parser.parse_args()
    repaired = repair_relations(
        args.source_pbf, args.source_index_manifest, args.output_pbf
    )
    if repaired:
        print(
            f"Drawing {len(repaired)} relation(s) without members the source lacks: "
            + ",".join(repaired[:8]),
            flush=True,
        )


if __name__ == "__main__":
    try:
        main()
    except BuildingSourceIndexError as exc:
        print(
            "BUILDING_PREPROCESS_FAILURE:"
            + json.dumps(
                {"code": exc.code, "message": str(exc)},
                sort_keys=True,
                separators=(",", ":"),
            ),
            flush=True,
        )
        raise SystemExit(2) from exc
