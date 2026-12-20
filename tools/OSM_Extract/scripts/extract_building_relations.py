#!/usr/bin/env python
"""Index explicit OSM type=building outline/part relationships."""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import sqlite3

import osmium

from building_calibration_cache import canonical_json
from building_source_index import BuildingSourceIndex, BuildingSourceIndexError
from build_building_closure import output_bounds_e7


# Relation types GDAL assembles into the multipolygons layer.
AREA_RELATION_TYPES = frozenset({"multipolygon", "boundary"})


def member_key(member) -> str:
    return f"{member.type}{member.ref}"


class BuildingRelationHandler(osmium.SimpleHandler):
    def __init__(self, *, expected_closure: dict | None = None) -> None:
        super().__init__()
        self.audit_enabled = expected_closure is not None
        self.required_relations = set((expected_closure or {}).get("requiredRelationKeys", ()))
        self.required_ways = set((expected_closure or {}).get("requiredWayKeys", ()))
        self.required_nodes = set((expected_closure or {}).get("requiredNodeKeys", ()))
        self.part_parents: dict[str, str] = {}
        self.parent_tags: dict[str, dict[str, str]] = {}
        self.relations = 0
        self.ambiguous_parts = 0
        self.seen_nodes: set[str] = set()
        self.way_nodes: dict[str, list[str]] = {}
        self.building_ways: set[str] = set()
        self.relation_members: dict[str, list[dict[str, str]]] = {}
        self.building_relations: set[str] = set()
        self.way_tags: dict[str, dict[str, str]] = {}
        self.part_parent_candidates: dict[str, set[str]] = {}
        self.part_parent_relations: dict[str, set[str]] = {}
        self._single_outline_groups: dict[tuple, dict[str, frozenset]] = {}
        self.deferred_part_parent_candidates: dict[str, tuple[str, ...]] = {}
        self.parent_geometry_source_candidates: dict[str, set[str]] = {}
        self.parent_geometry_sources: dict[str, str] = {}
        self._ambiguous_parent_keys: set[str] = set()
        self.parts_without_outline: set[str] = set()
        # Keep the relation identity alongside the legacy part set. The set is
        # used for closure intersection; this detail map makes a fail-closed
        # source diagnostic actionable without dumping a whole relation/PBF.
        self.incomplete_relation_parts: dict[str, tuple[str, ...]] = {}
        self.standalone_part_keys: set[str] = set()
        self.single_part_wrappers: set[str] = set()
        self.exact_part_geometry_sources: set[str] = set()
        self.redundant_part_sources: set[str] = set()
        # GDAL's OSM driver never emits a closed way on its own when it is an
        # "outer" member of an assembled multipolygon or boundary relation;
        # only the relation geometry is reported. That is correct when the
        # relation carries the building, but a building drawn as one outer of
        # a campus, hospital or estate multipolygon disappears entirely. Track
        # closed building ways and their area-relation outer memberships
        # (independent of the closure audit, by integer id to stay small on
        # large extracts). Relations tagged as buildings carry their outers;
        # every other membership is listed so conversion can restore the way
        # unless GDAL's own output shows the relation carrying a building
        # (an old-style multipolygon takes tags from one of its outers).
        self.closed_building_way_ids: set[int] = set()
        self.area_outer_relations: dict[int, list[str]] = {}
        self.building_carrier_outer_ids: set[int] = set()
        self.relation_outer_building_ways: dict[str, list[str]] = {}
        self.old_style_geometry_source_candidates: dict[str, set[str]] = {}

    def node(self, node) -> None:
        key = f"n{node.id}"
        if self.audit_enabled and key in self.required_nodes:
            self.seen_nodes.add(key)

    def way(self, way) -> None:
        key = f"w{way.id}"
        if (
            way.tags.get("building") not in (None, "", "no")
            or way.tags.get("building:part") not in (None, "", "no")
        ) and len(way.nodes) >= 4 and way.nodes[0].ref == way.nodes[-1].ref:
            self.closed_building_way_ids.add(way.id)
        if not self.audit_enabled:
            return
        if key not in self.required_ways:
            return
        self.way_nodes[key] = [f"n{node.ref}" for node in way.nodes]
        self.way_tags[key] = dict(sorted((tag.k, tag.v) for tag in way.tags))
        if (
            way.tags.get("building") not in (None, "", "no")
            or way.tags.get("building:part") not in (None, "", "no")
        ):
            self.building_ways.add(key)

    def relation(self, relation) -> None:
        relation_key = f"r{relation.id}"
        relation_tags = {tag.k: tag.v for tag in relation.tags}
        old_style = is_old_style_multipolygon(relation_tags)
        if relation_tags.get("type") in AREA_RELATION_TYPES:
            carries_building = is_building_relation(relation_tags)
            for member in relation.members:
                if member.type != "w" or member.role != "outer":
                    continue
                if carries_building:
                    self.building_carrier_outer_ids.add(member.ref)
                else:
                    self.area_outer_relations.setdefault(member.ref, []).append(
                        relation_key
                    )
        if self.audit_enabled:
            if relation_key not in self.required_relations:
                return
            self.relation_members[relation_key] = [
                {"type": member.type, "key": member_key(member), "role": member.role}
                for member in relation.members
                if member.type in {"n", "w", "r"}
            ]
            if is_building_relation(relation_tags):
                self.building_relations.add(relation_key)
            outer_members = [
                member_key(member)
                for member in relation.members
                if member.role == "outer" and member.type == "w"
            ]
            # GDAL emits a building multipolygon as the relation geometry and
            # can suppress its sole closed outer way even with
            # report_all_ways=yes. Remember that exact one-ring geometry
            # provider so an explicit type=building outline can be restored
            # under its own way identity after conversion. Multi-outer
            # relations remain fail-closed because no one relation geometry
            # can safely stand in for an individual outer member.
            # An old-style multipolygon (only type=multipolygon) takes its
            # sole outer's tags and geometry in GDAL, so it hides that way
            # exactly like a tagged building multipolygon does. It is only a
            # fallback provider: a tagged building multipolygon keeps
            # precedence so no existing association becomes ambiguous.
            if (
                old_style
                and not is_building_relation(relation_tags)
                and len(outer_members) == 1
            ):
                self.old_style_geometry_source_candidates.setdefault(
                    outer_members[0], set()
                ).add(relation_key)
            if (
                relation_tags.get("type") == "multipolygon"
                and is_building_relation(relation_tags)
                and len(outer_members) == 1
            ):
                self.parent_geometry_source_candidates.setdefault(
                    outer_members[0], set()
                ).add(relation_key)
                if (
                    len(relation.members) == 1
                    and relation_tags.get("building:part") not in (None, "", "no")
                ):
                    self.exact_part_geometry_sources.add(relation_key)
        if relation.tags.get("type") != "building":
            return
        outlines = sorted(
            member_key(member)
            for member in relation.members
            if member.role == "outline" and member.type in {"w", "r"}
        )
        if not outlines:
            outer_aliases = sorted(
                member_key(member)
                for member in relation.members
                if member.role == "outer" and member.type in {"w", "r"}
            )
            # Some real-world type=building relations use multipolygon-style
            # roles. A single outer is an unambiguous outline alias; multiple
            # outers may be ring fragments or separate outlines and must keep
            # failing closed instead of selecting an arbitrary parent.
            if len(outer_aliases) == 1:
                outlines = outer_aliases
        parts = sorted(
            member_key(member)
            for member in relation.members
            if member.role in {"part", "building:part"}
            and member.type in {"w", "r"}
        )
        if not outlines or not parts:
            if self.audit_enabled and parts and not outlines:
                self.parts_without_outline.update(parts)
                self.incomplete_relation_parts[relation_key] = tuple(parts)
                if len(relation.members) == 1 and relation_tags == {"type": "building"}:
                    self.single_part_wrappers.add(relation_key)
            return
        self.relations += 1
        canonical_parent_tags = dict(sorted(relation_tags.items()))
        if self.audit_enabled and len(outlines) == 1 and len(parts) == len(set(parts)):
            part_members = frozenset(
                (member.type, member_key(member), member.role)
                for member in relation.members
                if member.type in {"w", "r"} and member.role in {"part", "building:part"}
            )
            other_members = tuple(sorted(
                (member.type, member_key(member), member.role)
                for member in relation.members
                if (member.type, member_key(member), member.role) not in part_members
            ))
            group = (tuple(canonical_parent_tags.items()), other_members)
            self._single_outline_groups.setdefault(group, {})[relation_key] = part_members
        for parent in outlines:
            existing_parent_tags = self.parent_tags.get(parent)
            if (
                existing_parent_tags is not None
                and existing_parent_tags != canonical_parent_tags
            ):
                self._ambiguous_parent_keys.add(parent)
            else:
                self.parent_tags[parent] = canonical_parent_tags
        for part in parts:
            if self.audit_enabled:
                self.part_parent_candidates.setdefault(part, set()).update(outlines)
                self.part_parent_relations.setdefault(part, set()).add(
                    relation_key
                )
            if len(outlines) == 1 or not self.audit_enabled:
                parent = outlines[0]
                existing = self.part_parents.get(part)
                if existing is not None and existing != parent:
                    self.ambiguous_parts += 1
                self.part_parents[part] = (
                    min(existing, parent) if existing is not None else parent
                )

    def _coalesce_duplicate_part_memberships(self) -> None:
        groups = [group for group in self._single_outline_groups.values() if len(group) > 1]
        if not groups:
            return
        referenced_relations = {
            member["key"]
            for members in self.relation_members.values()
            for member in members
            if member["type"] == "r"
        }
        canonical_ids: dict[str, str] = {}
        for group in groups:
            if referenced_relations.intersection(group):
                continue
            canonical = min(group, key=lambda key: (-len(group[key]), key))
            # A duplicate can omit parts from the same outline. Only merge
            # when one original relation accounts for every exact membership.
            if all(parts <= group[canonical] for parts in group.values()):
                canonical_ids.update((key, canonical) for key in group)
        if canonical_ids:
            self.part_parent_relations = {
                part: {canonical_ids.get(relation, relation) for relation in relations}
                for part, relations in self.part_parent_relations.items()
            }

    def finalize(self) -> None:
        """Resolve explicit, standalone and redundant parts after all ways arrive.

        OSM objects are normally delivered ways before relations, but the
        result must be independent of callback order. Standalone parts need
        their own building tags. Redundant wrappers need an exact tagged
        source for their sole member and no other explicit associations.
        """

        # A building way that is an outer of a tagged building multipolygon
        # is represented by that relation's geometry (and, as a type=building
        # outline, by parentGeometrySources).
        self.relation_outer_building_ways = {
            f"w{way_id}": sorted(set(self.area_outer_relations[way_id]))
            for way_id in self.closed_building_way_ids
            if way_id in self.area_outer_relations
            and way_id not in self.building_carrier_outer_ids
        }
        for parent, sources in self.old_style_geometry_source_candidates.items():
            self.parent_geometry_source_candidates.setdefault(parent, sources)

        if self.audit_enabled:
            self._coalesce_duplicate_part_memberships()
            self.part_parents = {
                part: next(iter(parents))
                for part, parents in self.part_parent_candidates.items()
                if len(parents) == 1
                and len(self.part_parent_relations.get(part, ())) == 1
            }
            self.deferred_part_parent_candidates = {
                part: tuple(sorted(parents))
                for part, parents in self.part_parent_candidates.items()
                if len(parents) > 1
                and len(self.part_parent_relations.get(part, ())) == 1
            }
            for parent, tags in self.parent_tags.items():
                if parent.startswith("w"):
                    self.parent_tags[parent] = {
                        **tags,
                        **self.way_tags.get(parent, {}),
                    }
            self.parent_geometry_sources = {
                parent: next(iter(sources))
                for parent, sources in self.parent_geometry_source_candidates.items()
                if parent in self.parent_tags and len(sources) == 1
            }
            self._ambiguous_parent_keys.update(
                parent
                for parent, sources in self.parent_geometry_source_candidates.items()
                if parent in self.parent_tags and len(sources) != 1
            )
            self.ambiguous_parts = len(self._ambiguous_parent_keys) + sum(
                len(relations) != 1
                for relations in self.part_parent_relations.values()
            )

        qualified_relations = {
            relation_key
            for relation_key, parts in self.incomplete_relation_parts.items()
            if parts
            and all(
                part.startswith("w")
                and (
                    self.way_tags.get(part, {}).get("building")
                    not in (None, "", "no")
                    or self.way_tags.get(part, {}).get("building:part")
                    not in (None, "", "no")
                )
                for part in parts
            )
        }
        relation_part_counts: dict[str, int] = {}
        for parts in self.incomplete_relation_parts.values():
            for part in parts:
                relation_part_counts[part] = relation_part_counts.get(part, 0) + 1
        unsafe_parts = {
            part
            for relation_key, parts in self.incomplete_relation_parts.items()
            if relation_key not in qualified_relations
            for part in parts
        }
        unsafe_parts.update(
            part
            for part, count in relation_part_counts.items()
            if count != 1
            or part in self.part_parent_candidates
            or part in self.parent_tags
        )
        safe_relations = {
            relation_key
            for relation_key in qualified_relations
            if all(
                part not in unsafe_parts
                for part in self.incomplete_relation_parts[relation_key]
            )
        }
        # A relation without an outline is safe to normalize only when every
        # direct way is an explicit building/part feature and none of its
        # members participates in another relation association. This keeps
        # malformed or ambiguous nesting fail-closed while accepting common
        # OSM building relations whose parts collectively are the footprint.
        self.standalone_part_keys = {
            part
            for relation_key in safe_relations
            for part in self.incomplete_relation_parts[relation_key]
            if part not in unsafe_parts
        }
        self.parts_without_outline.difference_update(self.standalone_part_keys)
        # An untagged wrapper contributes no building information if its only
        # member is the complete ring of an explicitly tagged part multipolygon.
        # Keep that source's identity and require its geometry after conversion.
        for wrapper in self.single_part_wrappers:
            (part,) = self.incomplete_relation_parts[wrapper]
            if (
                relation_part_counts[part] != 1
                or part in self.part_parent_candidates
                or part in self.parent_tags
                or wrapper in self.part_parent_candidates
                or wrapper in self.parent_tags
                or self.way_tags.get(part) != {}
            ):
                continue
            nodes = self.way_nodes[part]
            if len(nodes) < 4 or nodes[0] != nodes[-1]:
                continue
            geometry_sources = self.parent_geometry_source_candidates.get(part, ())
            if len(geometry_sources) != 1:
                continue
            (source,) = geometry_sources
            if source in self.exact_part_geometry_sources:
                self.parts_without_outline.remove(part)
                self.redundant_part_sources.add(source)


def load_scope_policy(path: Path) -> dict:
    try:
        value = json.loads(path.read_bytes())
        digest = value.pop("scopePlanSha256")
    except (OSError, TypeError, ValueError, KeyError) as exc:
        raise BuildingSourceIndexError(
            "building_scope_policy_invalid", "scope plan is unavailable"
        ) from exc
    if (
        hashlib.sha256(canonical_json(value)).hexdigest() != digest
        or value.get("schemaVersion") != 1
        or value.get("policy", {}).get("relationClosureMode")
        != "source_snapshot_index"
    ):
        raise BuildingSourceIndexError(
            "building_scope_policy_invalid", "scope plan identity is invalid"
        )
    maximum = value["policy"].get("maxRelationObjectsPerJob")
    if isinstance(maximum, bool) or not isinstance(maximum, int) or maximum <= 0:
        raise BuildingSourceIndexError(
            "building_scope_policy_invalid", "scope relation limit is invalid"
        )
    calibration = value.get("calibration", {})
    return {
        "scopePlanSha256": digest,
        "maximumObjects": maximum,
        "outputBoundsE7": output_bounds_e7(value),
        "calibrationCellSizeMeters": calibration.get("cellSizeMeters"),
        "calibrationHaloCells": calibration.get("haloCells"),
    }


def load_source_index_manifest(path: str | Path) -> BuildingSourceIndex:
    """Open a verified source index without rescanning its database.

    The source-index builder binds the database hash to a stable-file receipt.
    Chunk workers verify that receipt and current file identity; calling
    ``validate()`` here would hash and audit the multi-gigabyte SQLite database
    once per chunk.
    """

    return BuildingSourceIndex.from_manifest(path, validate_database=False)


def load_closure_plan(
    path: str | Path,
    *,
    index: BuildingSourceIndex,
    scope_policy: dict,
) -> dict:
    """Load a coordinator-issued closure receipt without rescanning SQLite."""

    try:
        document = json.loads(Path(path).read_bytes())
        digest = document.pop("closurePlanSha256")
    except (OSError, TypeError, ValueError, KeyError) as exc:
        raise BuildingSourceIndexError(
            "building_relation_incomplete", "closure plan is unavailable"
        ) from exc
    if (
        not isinstance(digest, str)
        or hashlib.sha256(canonical_json(document)).hexdigest() != digest
        or document.get("schemaVersion") != 1
        or document.get("scopePlanSha256") != scope_policy["scopePlanSha256"]
        or document.get("sourceIndexKey") != index.index_key
        or document.get("sourceSnapshotSha256") != index.source_snapshot_sha256
    ):
        raise BuildingSourceIndexError(
            "building_relation_incomplete", "closure plan identity is invalid"
        )
    return {**document, "closurePlanSha256": digest}


def audit_closure(
    handler: BuildingRelationHandler,
    index: BuildingSourceIndex,
    scope_policy: dict,
    relation_retry_count: int,
    expected: dict | None = None,
) -> dict[str, int | str]:
    connection = index.connect_verified_database()
    try:
        expected = expected or index.closure_for_bounds(
                scope_policy["outputBoundsE7"],
                maximum_objects=scope_policy["maximumObjects"],
                calibration_cell_size_meters=scope_policy["calibrationCellSizeMeters"],
                calibration_halo_cells=scope_policy["calibrationHaloCells"],
            )
        required_relations = set(expected["requiredRelationKeys"])
        required_ways = set(expected["requiredWayKeys"])
        required_nodes = set(expected["requiredNodeKeys"])
        ambiguous_parts = {
            part
            for part, relations in handler.part_parent_relations.items()
            if len(relations) != 1 and part in required_ways | required_relations
        }
        missing_parent_parts = handler.parts_without_outline.intersection(
            required_ways | required_relations
        )
        if ambiguous_parts or missing_parent_parts:
            offending_parts = ambiguous_parts | missing_parent_parts
            incomplete_relations = [
                (relation_key, handler.incomplete_relation_parts[relation_key])
                for relation_key in sorted(handler.incomplete_relation_parts)
                if set(handler.incomplete_relation_parts[relation_key])
                & offending_parts
            ]
            if incomplete_relations:
                relation_key, parts = incomplete_relations[0]
                detail = (
                    f"source relation {relation_key} has part members but no outline"
                )
                if parts:
                    detail += f" ({','.join(parts[:8])}"
                    if len(parts) > 8:
                        detail += ",..."
                    detail += ")"
                    detail += "; " + _incomplete_part_diagnostics(
                        handler,
                        connection,
                        parts,
                    )
                raise BuildingSourceIndexError(
                    "building_relation_incomplete",
                    detail,
                )
            if ambiguous_parts:
                values = []
                for part in sorted(ambiguous_parts)[:8]:
                    parents = sorted(handler.part_parent_candidates.get(part, ()))
                    relations = sorted(handler.part_parent_relations.get(part, ()))
                    values.append(
                        f"{part}[parents={','.join(parents)};"
                        f"relations={','.join(relations)}]"
                    )
                suffix = ",..." if len(ambiguous_parts) > 8 else ""
                raise BuildingSourceIndexError(
                    "building_relation_incomplete",
                    "output building parts belong to multiple building relations "
                    f"({','.join(values)}{suffix})",
                )
            raise BuildingSourceIndexError(
                "building_relation_incomplete",
                "output building relation has ambiguous or missing explicit parents",
            )
        for relation_key, members_json in _closure_rows(
            connection,
            table="relations",
            value_column="members_json",
            keys=required_relations,
        ):
            if members_json is None:
                raise BuildingSourceIndexError(
                    "building_relation_incomplete", f"source relation {relation_key} is unavailable"
                )
            source_members = json.loads(members_json)
            if handler.relation_members.get(relation_key) != source_members:
                raise BuildingSourceIndexError(
                    "building_relation_incomplete", f"source relation {relation_key} is incomplete"
                )

        for way_key, nodes_json in _closure_rows(
            connection,
            table="ways",
            value_column="nodes_json",
            keys=required_ways,
        ):
            if nodes_json is None:
                raise BuildingSourceIndexError(
                    "building_relation_incomplete", f"source way {way_key} is unavailable"
                )
            source_nodes = [node["key"] for node in json.loads(nodes_json)]
            if handler.way_nodes.get(way_key) != source_nodes:
                raise BuildingSourceIndexError(
                    "building_relation_incomplete", f"source way {way_key} is incomplete"
                )
            if not set(source_nodes).issubset(required_nodes):
                raise BuildingSourceIndexError(
                    "building_relation_incomplete", f"source way {way_key} node closure is invalid"
                )
        missing_nodes = required_nodes.difference(handler.seen_nodes)
        if missing_nodes:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source closure has missing nodes"
            )
        return {
            "closureRelationCount": len(required_relations),
            "closureWayCount": len(required_ways),
            "closureNodeCount": len(required_nodes),
            "relationRetryCount": relation_retry_count,
            "candidateCount": len(expected["candidateKeys"]),
            "sourceIndexKey": index.index_key,
            "sourceSnapshotSha256": index.source_snapshot_sha256,
            "scopePlanSha256": scope_policy["scopePlanSha256"],
        }
    finally:
        connection.close()
        index.verify_database_unchanged()


def _closure_rows(
    connection: sqlite3.Connection,
    *,
    table: str,
    value_column: str,
    keys: set[str],
    batch_size: int = 500,
):
    """Yield closure rows using bounded ``IN`` queries instead of N+1 reads."""

    if (table, value_column) not in {
        ("relations", "members_json"),
        ("ways", "nodes_json"),
        ("ways", "tags_json"),
    }:
        raise ValueError("invalid closure row selector")
    ordered_keys = tuple(sorted(keys))
    for offset in range(0, len(ordered_keys), batch_size):
        batch = ordered_keys[offset : offset + batch_size]
        placeholders = ",".join("?" for _ in batch)
        rows = connection.execute(
            f"SELECT object_key, {value_column} FROM {table} "
            f"WHERE object_key IN ({placeholders}) ORDER BY object_key",
            batch,
        ).fetchall()
        values = {row[0]: row[1] for row in rows}
        for key in batch:
            yield key, values.get(key)


def _incomplete_part_diagnostics(
    handler: BuildingRelationHandler,
    connection: sqlite3.Connection,
    parts: tuple[str, ...],
) -> str:
    """Compare bounded source-index and runtime tag evidence for failed parts."""

    source_tags = {}
    for part, tags_json in _closure_rows(
        connection,
        table="ways",
        value_column="tags_json",
        keys={part for part in parts[:8] if part.startswith("w")},
    ):
        source_tags[part] = json.loads(tags_json) if tags_json is not None else None
    incomplete_parent_counts: dict[str, int] = {}
    for relation_parts in handler.incomplete_relation_parts.values():
        for part in relation_parts:
            incomplete_parent_counts[part] = (
                incomplete_parent_counts.get(part, 0) + 1
            )
    values = []
    for part in parts[:8]:
        runtime = handler.way_tags.get(part)
        source = source_tags.get(part)
        values.append(
            f"{part}[r={int(runtime is not None)},"
            f"b={_building_tag_state(runtime, 'building')},"
            f"bp={_building_tag_state(runtime, 'building:part')};"
            f"s={int(source is not None)},"
            f"b={_building_tag_state(source, 'building')},"
            f"bp={_building_tag_state(source, 'building:part')};"
            f"inc={incomplete_parent_counts.get(part, 0)},"
            f"parents={len(handler.part_parent_candidates.get(part, ()))},"
            f"outline={int(part in handler.parent_tags)}]"
        )
    suffix = ",..." if len(parts) > 8 else ""
    return (
        "partDiagnostics(r/s=runtime/source loaded; "
        "b/bp -=missing,0=empty-or-no,1=explicit):"
        + ",".join(values)
        + suffix
    )


def _building_tag_state(tags: dict[str, str] | None, key: str) -> str:
    if tags is None or key not in tags:
        return "-"
    return "0" if tags.get(key) in (None, "", "no") else "1"


def is_old_style_multipolygon(tags: dict[str, str]) -> bool:
    """Whether GDAL 3.4 tags this multipolygon from one of its tagged outers.

    Probed against the pinned worker GDAL: only ``type`` and ``created_by``
    leave a relation untagged; any other key (even ``source`` or ``note``)
    makes GDAL keep the relation's own tags.
    """

    return tags.get("type") == "multipolygon" and set(tags) <= {
        "type",
        "created_by",
    }


def is_building_relation(tags: dict[str, str]) -> bool:
    return (
        tags.get("type") == "building"
        or tags.get("building") not in (None, "", "no")
        or tags.get("building:part") not in (None, "", "no")
    )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("pbf")
    parser.add_argument("output")
    parser.add_argument("--source-index-manifest")
    parser.add_argument("--scope-plan")
    parser.add_argument("--closure-plan")
    parser.add_argument("--relation-retry-count", type=int, default=0)
    args = parser.parse_args()
    closure_audit = None
    if bool(args.source_index_manifest) != bool(args.scope_plan):
        raise BuildingSourceIndexError(
            "building_scope_policy_invalid",
            "source index manifest and scope plan must be supplied together",
        )
    if args.closure_plan and not args.source_index_manifest:
        raise BuildingSourceIndexError(
            "building_scope_policy_invalid",
            "closure plan requires source index manifest and scope plan",
        )
    if args.relation_retry_count < 0 or (
        args.relation_retry_count and not args.source_index_manifest
    ):
        raise BuildingSourceIndexError(
            "building_scope_policy_invalid", "relation retry count is invalid"
        )
    index = None
    scope_policy = None
    expected = None
    if args.source_index_manifest:
        index = load_source_index_manifest(args.source_index_manifest)
        scope_policy = load_scope_policy(Path(args.scope_plan))
        expected = (
            load_closure_plan(
                args.closure_plan,
                index=index,
                scope_policy=scope_policy,
            )
            if args.closure_plan
            else index.closure_for_bounds(
                scope_policy["outputBoundsE7"],
                maximum_objects=scope_policy["maximumObjects"],
                calibration_cell_size_meters=scope_policy["calibrationCellSizeMeters"],
                calibration_halo_cells=scope_policy["calibrationHaloCells"],
            )
        )
    handler = BuildingRelationHandler(expected_closure=expected)
    handler.apply_file(args.pbf, locations=False)
    handler.finalize()
    if index is not None:
        closure_audit = audit_closure(
            handler,
            index,
            scope_policy,
            args.relation_retry_count,
            expected,
        )
    result = {
        "schemaVersion": 1,
        "partParents": dict(sorted(handler.part_parents.items())),
        "parentTags": dict(sorted(handler.parent_tags.items())),
        "relations": handler.relations,
        "ambiguousParts": handler.ambiguous_parts,
    }
    if handler.standalone_part_keys:
        result["standalonePartKeys"] = sorted(handler.standalone_part_keys)
    if handler.redundant_part_sources:
        result["redundantPartSources"] = sorted(handler.redundant_part_sources)
    if handler.deferred_part_parent_candidates:
        result["partParentCandidates"] = dict(
            sorted(handler.deferred_part_parent_candidates.items())
        )
    if handler.parent_geometry_sources:
        result["parentGeometrySources"] = dict(
            sorted(handler.parent_geometry_sources.items())
        )
    if handler.relation_outer_building_ways:
        result["relationOuterBuildingWays"] = dict(
            sorted(handler.relation_outer_building_ways.items())
        )
    if closure_audit is not None:
        result["closureAudit"] = closure_audit
    Path(args.output).write_text(
        json.dumps(result, sort_keys=True, separators=(",", ":")) + "\n",
        encoding="utf-8",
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
