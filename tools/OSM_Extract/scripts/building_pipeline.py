"""Typed OSM building normalization, height resolution, and seam-safe clipping."""

from __future__ import annotations

from collections import defaultdict
from dataclasses import dataclass, replace
import hashlib
import json
import math
from pathlib import Path
import statistics
from typing import Any, Iterable, Mapping

import yaml
from shapely.geometry import (
    GeometryCollection,
    LineString,
    MultiLineString,
    MultiPolygon,
    Polygon,
    mapping,
    shape,
)
from shapely.geometry.base import BaseGeometry
from shapely.geometry.polygon import orient
from shapely.ops import transform, unary_union
from shapely.prepared import prep
from shapely.strtree import STRtree

from building_height import (
    HeightProvenance,
    HeightRules,
    PROVENANCE_NAMES,
    ResolvedHeight,
    direct_height,
    normalized_building_class,
    resolve_height,
)
from building_calibration_cache import (
    CalibrationCache,
    CalibrationCacheError,
    calibration_cell_for_bounds,
)
from feature_types import get_type_id
from funcs import parse_tags
from map_format import (
    LIMIT_SUBTYPE_BUILDING_PAGES,
    LIMIT_SUBTYPE_BUILDING_POINTS,
    LIMIT_SUBTYPE_BUILDING_RECORDS,
    MAX_BLOCK_BUILDINGS,
    MAX_BUILDING_PAGES,
    MAX_BUILDING_POINTS,
    MAX_BUILDING_RINGS,
    MAX_DENSE_BLOCK_BUILDINGS,
    MAX_DENSE_BUILDING_POINTS,
    MapFormatLimitError,
)


BUILDING_PROFILE_VERSION = 1
BUILDING_FLAG_PART = 1 << 0
BUILDING_FLAG_FLAT_BASE = 1 << 1
RELATION_PARENT_TOLERANCE_METERS = 0.25
RING_FLAG_HOLE = 1 << 0
EARTH_RADIUS_METERS = 6_378_137
MAX_BUILDING_COMPLEXITY_PRODUCT = 9_000_000_000_000_000
# A coalesced record stays far below the firmware's per-record render bound
# (kMaximumRenderedBuildingPointsPerRecord = 1024, which skips larger records)
# so every coalesced building is still drawn and extruded on the device.
COALESCED_BUILDING_MAXIMUM_POINTS = 256
FIRMWARE_RENDERED_BUILDING_MAXIMUM_POINTS = 1024


@dataclass(frozen=True)
class SourceBuilding:
    object_key: str
    building_class: str
    is_part: bool
    geometry: Polygon | MultiPolygon
    tags: dict[str, str]
    resolved: ResolvedHeight | None = None
    association: str = "none"
    parent_key: str | None = None
    extrude: bool = True
    flat_base: bool = False
    wall_boundary: BaseGeometry | None = None


class OutlineSpatialIndex:
    """Deterministic, lazy containment lookup for building parts.

    STRtree only removes outlines whose envelopes cannot possibly contain a
    part. The exact legacy predicates and tie-breaking remain authoritative,
    so replacing the previous all-outlines scan cannot change associations.
    Prepared buffers are materialized only for envelope candidates and
    retained for the rest of the request. Ordinary inferred containment keeps
    the legacy exact envelope predicate and 5 cm geometry buffer; explicit
    relation candidates allow 25 cm of envelope and geometry tolerance for
    small source-boundary drift.
    """

    def __init__(self, outlines: Iterable[SourceBuilding]):
        self.outlines = tuple(outlines)
        self.envelopes = tuple(outline.geometry.envelope for outline in self.outlines)
        self.tree = STRtree(self.envelopes) if self.envelopes else None
        self._indices_by_geometry_id = {
            id(geometry): index for index, geometry in enumerate(self.envelopes)
        }
        self._indices_by_geometry_wkb: dict[bytes, list[int]] = defaultdict(list)
        for index, geometry in enumerate(self.envelopes):
            self._indices_by_geometry_wkb[geometry.wkb].append(index)
        self._prepared: dict[tuple[int, float], Any] = {}
        self.query_count = 0
        self.spatial_candidate_count = 0
        self.envelope_candidate_count = 0

    def _query_indices(self, geometry: BaseGeometry) -> list[int]:
        if self.tree is None:
            return []
        matches = self.tree.query(geometry)
        if len(matches) == 0:
            return []
        first = matches[0]
        if hasattr(first, "item"):
            first = first.item()
        if isinstance(first, int):
            return [int(value) for value in matches]
        indices = set()
        for candidate in matches:
            index = self._indices_by_geometry_id.get(id(candidate))
            if index is not None:
                indices.add(index)
                continue
            # Shapely 1.x normally returns the original geometry objects. Keep
            # every equal envelope if an alternate build returns copies; using
            # only the first would break object-key tie ordering.
            indices.update(self._indices_by_geometry_wkb.get(candidate.wkb, ()))
        return sorted(indices)

    def containment_parent(
        self,
        part: SourceBuilding,
        *,
        allowed_keys: set[str] | None = None,
        tolerance_meters: float = 0.05,
        envelope_tolerance_meters: float = 0.0,
    ) -> str | None:
        self.query_count += 1
        part_envelope = part.geometry.envelope
        query_envelope = (
            part_envelope.buffer(envelope_tolerance_meters)
            if envelope_tolerance_meters
            else part_envelope
        )
        indices = self._query_indices(query_envelope)
        self.spatial_candidate_count += len(indices)
        candidates: list[SourceBuilding] = []
        for index in indices:
            outline = self.outlines[index]
            if allowed_keys is not None and outline.object_key not in allowed_keys:
                continue
            min_x, min_y, max_x, max_y = self.envelopes[index].bounds
            part_min_x, part_min_y, part_max_x, part_max_y = part_envelope.bounds
            if (
                part_min_x < min_x - envelope_tolerance_meters
                or part_min_y < min_y - envelope_tolerance_meters
                or part_max_x > max_x + envelope_tolerance_meters
                or part_max_y > max_y + envelope_tolerance_meters
            ):
                continue
            self.envelope_candidate_count += 1
            prepared_key = (index, tolerance_meters)
            prepared = self._prepared.get(prepared_key)
            if prepared is None:
                prepared = prep(outline.geometry.buffer(tolerance_meters))
                self._prepared[prepared_key] = prepared
            if prepared.covers(part.geometry):
                candidates.append(outline)
        if not candidates:
            return None
        return min(
            candidates,
            key=lambda item: (item.geometry.area, item.object_key),
        ).object_key

    def metrics(self) -> dict[str, int]:
        return {
            "containmentQueryCount": self.query_count,
            "containmentSpatialCandidateCount": self.spatial_candidate_count,
            "containmentEnvelopeCandidateCount": self.envelope_candidate_count,
            "containmentPreparedOutlineCount": len(
                {index for index, _tolerance in self._prepared}
            ),
        }


def load_rules(path: str | Path) -> tuple[HeightRules, str]:
    path = Path(path)
    raw = path.read_bytes()
    rules = HeightRules.from_mapping(yaml.safe_load(raw))
    return rules, hashlib.sha256(raw).hexdigest()


def load_relation_index(
    path: str | Path,
    *,
    require_closure: bool = False,
) -> dict[str, Any]:
    path = Path(path)
    if not path.is_file():
        if require_closure:
            raise ValueError("building relation closure audit is required")
        return {
            "schemaVersion": 1,
            "partParents": {},
            "parentTags": {},
            "relations": 0,
            "ambiguousParts": 0,
        }
    value = json.loads(path.read_text(encoding="utf-8"))
    standalone_part_keys = value.get("standalonePartKeys", [])
    redundant_part_sources = value.get("redundantPartSources", [])
    part_parent_candidates = value.get("partParentCandidates", {})
    parent_geometry_sources = value.get("parentGeometrySources", {})
    closure = value.get("closureAudit")
    closure_count_fields = {
        "closureRelationCount",
        "closureWayCount",
        "closureNodeCount",
        "relationRetryCount",
        "candidateCount",
    }
    closure_identity_fields = {
        "sourceIndexKey",
        "sourceSnapshotSha256",
        "scopePlanSha256",
    }
    valid_closure = closure is None or (
        isinstance(closure, dict)
        and set(closure) == closure_count_fields | closure_identity_fields
        and all(
            isinstance(closure[field], int)
            and not isinstance(closure[field], bool)
            and closure[field] >= 0
            for field in closure_count_fields
        )
        and all(
            isinstance(closure[field], str)
            and len(closure[field]) == 64
            and all(character in "0123456789abcdef" for character in closure[field])
            for field in closure_identity_fields
        )
    )
    if (
        not isinstance(value, dict)
        or value.get("schemaVersion") != 1
        or not isinstance(value.get("partParents"), dict)
        or not isinstance(part_parent_candidates, dict)
        or not isinstance(parent_geometry_sources, dict)
        or not isinstance(standalone_part_keys, list)
        or not isinstance(redundant_part_sources, list)
        or any(
            not isinstance(key, str) or not key.startswith("r")
            for key in redundant_part_sources
        )
        or redundant_part_sources != sorted(set(redundant_part_sources))
        or any(
            not isinstance(key, str)
            or not key.startswith("w")
            or key in value.get("partParents", {})
            for key in standalone_part_keys
        )
        or any(
            not isinstance(child, str)
            or not child.startswith(("w", "r"))
            or not isinstance(parent, str)
            or not parent.startswith(("w", "r"))
            for child, parent in value.get("partParents", {}).items()
        )
        or any(
            not isinstance(child, str)
            or not child.startswith(("w", "r"))
            or child in value.get("partParents", {})
            or child in standalone_part_keys
            or not isinstance(parents, list)
            or len(parents) < 2
            or parents != sorted(set(parents))
            or any(
                not isinstance(parent, str)
                or not parent.startswith(("w", "r"))
                for parent in parents
            )
            for child, parents in part_parent_candidates.items()
        )
        or any(
            not isinstance(parent, str)
            or not parent.startswith("w")
            or parent not in {
                *value.get("partParents", {}).values(),
                *(
                    candidate
                    for candidates in part_parent_candidates.values()
                    for candidate in candidates
                ),
            }
            or not isinstance(source, str)
            or not source.startswith("r")
            for parent, source in parent_geometry_sources.items()
        )
        or len(set(parent_geometry_sources.values()))
        != len(parent_geometry_sources)
        or not isinstance(value.get("parentTags", {}), dict)
        or any(
            not isinstance(parent, str)
            or not parent.startswith(("w", "r"))
            or not isinstance(tags, dict)
            or any(
                not isinstance(key, str) or not isinstance(tag_value, str)
                for key, tag_value in tags.items()
            )
            for parent, tags in value.get("parentTags", {}).items()
        )
        or any(
            isinstance(value.get(field), bool)
            or not isinstance(value.get(field), int)
            or value[field] < 0
            for field in ("relations", "ambiguousParts")
        )
        or not valid_closure
        or (require_closure and closure is None)
    ):
        raise ValueError("building relation index is invalid")
    return value


def collect_building_features(
    polygon_features: Iterable[Mapping[str, Any]],
    line_features: Iterable[Mapping[str, Any]],
    relation_index: Mapping[str, Any] | None = None,
) -> list[Mapping[str, Any]]:
    """Return polygon buildings plus required closed ways from GDAL's line layer.

    GDAL's OSM driver classifies a closed way tagged only with
    ``building:part`` as a line. It can do the same for an untagged outline or
    part whose building semantics come from a ``type=building`` relation.
    Convert those required closed rings back to polygons before the normal
    building validation and relation association pass.
    """
    collected = list(polygon_features)
    part_parents = dict((relation_index or {}).get("partParents", {}))
    part_parent_candidates = dict(
        (relation_index or {}).get("partParentCandidates", {})
    )
    parent_geometry_sources = dict(
        (relation_index or {}).get("parentGeometrySources", {})
    )
    standalone_part_keys = set(
        (relation_index or {}).get("standalonePartKeys", ())
    )
    required_relation_ways = {
        key
        for key in {
            *part_parents,
            *part_parents.values(),
            *part_parent_candidates,
            *(
                parent
                for parents in part_parent_candidates.values()
                for parent in parents
            ),
            *standalone_part_keys,
        }
        if key.startswith("w")
    }
    known_keys = {
        source_object_key(properties)
        for feature in collected
        if isinstance((properties := feature.get("properties")), Mapping)
    }
    for feature in line_features:
        properties = feature.get("properties")
        if not isinstance(properties, Mapping):
            continue
        normalized_properties = dict(properties)
        if (
            normalized_properties.get("osm_way_id") in (None, "")
            and normalized_properties.get("osm_id") not in (None, "")
        ):
            # The GDAL OSM lines layer stores way IDs in osm_id, while the
            # multipolygons layer exposes closed-way IDs as osm_way_id.
            normalized_properties["osm_way_id"] = normalized_properties["osm_id"]
        tags = _building_tags(properties)
        object_key = source_object_key(normalized_properties)
        if (
            tags.get("building:part") in (None, "", "no")
            and object_key not in required_relation_ways
        ):
            continue
        if not object_key or object_key in known_keys:
            continue
        try:
            geometry = shape(feature.get("geometry"))
        except (TypeError, ValueError):
            continue
        rings = (
            [geometry]
            if isinstance(geometry, LineString)
            else list(geometry.geoms)
            if isinstance(geometry, MultiLineString)
            else []
        )
        polygons = [
            Polygon(ring.coords)
            for ring in rings
            if len(ring.coords) >= 4 and ring.is_ring
        ]
        converted = _polygonal_geometry(unary_union(polygons)) if polygons else None
        if converted is None or not converted.is_valid:
            continue
        collected.append(
            {
                **feature,
                "properties": normalized_properties,
                "geometry": mapping(converted),
            }
        )
        known_keys.add(object_key)

    features_by_key = {
        source_object_key(properties): feature
        for feature in collected
        if isinstance((properties := feature.get("properties")), Mapping)
    }
    required_relationship_keys = {
        *part_parents,
        *part_parents.values(),
        *part_parent_candidates,
        *(
            parent
            for parents in part_parent_candidates.values()
            for parent in parents
        ),
        *standalone_part_keys,
    }
    replaced_geometry_sources: set[str] = set()
    for parent, geometry_source in sorted(parent_geometry_sources.items()):
        if geometry_source not in features_by_key:
            continue
        if parent in features_by_key:
            if geometry_source not in required_relationship_keys:
                replaced_geometry_sources.add(geometry_source)
            continue
        source_feature = features_by_key[geometry_source]
        cloned = {
            **source_feature,
            # Use only the restored way identity. The extractor supplies the
            # target outline's exact tags via parentTags; retaining the
            # multipolygon provider's tags could incorrectly turn the clone
            # into a building part.
            "properties": {"osm_way_id": parent[1:]},
        }
        collected.append(cloned)
        features_by_key[parent] = cloned
        if geometry_source not in required_relationship_keys:
            replaced_geometry_sources.add(geometry_source)
    if replaced_geometry_sources:
        collected = [
            feature
            for feature in collected
            if not (
                isinstance((properties := feature.get("properties")), Mapping)
                and source_object_key(properties) in replaced_geometry_sources
            )
        ]
    return collected


def prepare_buildings(
    features: Iterable[Mapping[str, Any]],
    rules: HeightRules,
    relation_index: Mapping[str, Any] | None = None,
    selection_geometry: Polygon | MultiPolygon | None = None,
    calibration_cache: CalibrationCache | None = None,
    calibration_rules_sha256: str | None = None,
    calibration_source_sha256: str | None = None,
    strict_relations: bool = False,
    on_complexity=None,
    on_association_progress=None,
) -> tuple[list[SourceBuilding], dict[str, Any], set[str]]:
    if calibration_cache is not None and (
        calibration_cache.identity.rules_sha256 != calibration_rules_sha256
        or calibration_cache.identity.source_snapshot_sha256 != calibration_source_sha256
        or calibration_cache.identity.building_profile_version != BUILDING_PROFILE_VERSION
        or calibration_cache.identity.cell_size_meters != rules.cell_size_meters
        or calibration_cache.identity.halo_cells != rules.halo_cells
        or calibration_cache.identity.minimum_samples != rules.minimum_samples
    ):
        raise CalibrationCacheError(
            "building_calibration_unavailable",
            "building calibration cache identity does not match extraction inputs",
        )
    diagnostics: dict[str, int] = {}
    part_parents = dict((relation_index or {}).get("partParents", {}))
    part_parent_candidates = {
        child: tuple(parents)
        for child, parents in (relation_index or {})
        .get("partParentCandidates", {})
        .items()
    }
    standalone_part_keys = set(
        (relation_index or {}).get("standalonePartKeys", ())
    )
    parent_tags = dict((relation_index or {}).get("parentTags", {}))
    explicit_parent_keys = set(part_parents.values()) | {
        parent
        for parents in part_parent_candidates.values()
        for parent in parents
    }
    sources: list[SourceBuilding] = []
    for feature in features:
        properties = feature.get("properties")
        object_key = (
            source_object_key(properties)
            if isinstance(properties, Mapping)
            else ""
        )
        source = _source_building(
            feature,
            rules,
            diagnostics,
            explicit_part=(
                object_key in part_parents
                or object_key in part_parent_candidates
                or object_key in standalone_part_keys
            ),
            explicit_parent=object_key in explicit_parent_keys,
            explicit_parent_tags=parent_tags.get(object_key),
        )
        if source is not None:
            sources.append(source)
    sources.sort(key=lambda item: item.object_key)
    by_key = {source.object_key: source for source in sources}
    if strict_relations and int((relation_index or {}).get("ambiguousParts", 0)):
        raise CalibrationCacheError(
            "building_relation_incomplete",
            "output building relations contain ambiguous explicit parents",
        )
    if strict_relations and any(
        key not in by_key or not by_key[key].is_part
        for key in (relation_index or {}).get("redundantPartSources", ())
    ):
        raise CalibrationCacheError(
            "building_relation_incomplete",
            "a tagged building part is missing from converted geometry",
        )

    if on_complexity is not None:
        on_complexity(
            building_complexity_snapshot(
                sources,
                part_parents=part_parents,
                diagnostics=diagnostics,
            )
        )

    outlines = [source for source in sources if not source.is_part]
    unresolved_parts = sum(
        source.is_part
        and source.object_key not in standalone_part_keys
        and part_parents.get(source.object_key) is None
        for source in sources
    )
    containment_index = OutlineSpatialIndex(outlines)
    associated: list[SourceBuilding] = []
    associated_unresolved_parts = 0
    progress_interval = max(1, (unresolved_parts + 99) // 100)
    if on_association_progress is not None and unresolved_parts:
        on_association_progress(0, unresolved_parts)
    for source in sources:
        if not source.is_part:
            associated.append(source)
            continue
        if source.object_key in standalone_part_keys:
            associated.append(replace(source, association="standalone"))
            continue
        parent_key = part_parents.get(source.object_key)
        association = "relation" if parent_key in by_key else "none"
        used_containment = False
        if parent_key is not None and association == "none" and strict_relations:
            raise CalibrationCacheError(
                "building_relation_incomplete",
                "an explicit building parent is missing from converted geometry",
            )
        candidate_keys = part_parent_candidates.get(source.object_key)
        if candidate_keys is not None:
            available_candidates = {
                key
                for key in candidate_keys
                if key in by_key and not by_key[key].is_part
            }
            if strict_relations and len(available_candidates) != len(candidate_keys):
                raise CalibrationCacheError(
                    "building_relation_incomplete",
                    "a declared building parent candidate is missing from converted geometry",
                )
            parent_key = containment_index.containment_parent(
                source,
                allowed_keys=available_candidates,
                tolerance_meters=RELATION_PARENT_TOLERANCE_METERS,
                envelope_tolerance_meters=RELATION_PARENT_TOLERANCE_METERS,
            )
            association = "relation" if parent_key is not None else "none"
            if strict_relations and parent_key is None:
                raise CalibrationCacheError(
                    "building_relation_incomplete",
                    "a building part is not contained by any declared parent candidate",
                )
            associated_unresolved_parts += 1
            used_containment = True
        elif parent_key is None:
            parent_key = containment_index.containment_parent(source)
            association = "containment" if parent_key is not None else "none"
            associated_unresolved_parts += 1
            used_containment = True
        if (
            used_containment
            and on_association_progress is not None
            and (
                associated_unresolved_parts == unresolved_parts
                or associated_unresolved_parts % progress_interval == 0
            )
        ):
            on_association_progress(
                associated_unresolved_parts,
                unresolved_parts,
            )
        associated.append(replace(source, parent_key=parent_key, association=association))
    sources = associated
    by_key = {source.object_key: source for source in sources}

    direct: dict[str, ResolvedHeight] = {}
    calibration: dict[tuple[int, int, str], list[float]] = defaultdict(list)
    for source in sources:
        # The first pass only identifies eligible calibration samples and direct
        # parents. Rejection diagnostics belong to the single resolving pass
        # below, otherwise malformed tags are counted two or three times.
        candidate = direct_height(source.tags, rules)
        if candidate is None:
            continue
        resolved = resolve_height(source.tags, rules)
        direct[source.object_key] = resolved
        if calibration_cache is None:
            cell_x, cell_y = _calibration_cell(source.geometry, rules.cell_size_meters)
            calibration[(cell_x, cell_y, source.building_class)].append(candidate[0])

    resolved_sources: list[SourceBuilding] = []
    for source in sources:
        parent = direct.get(source.parent_key or "")
        cell = _calibration_cell(
            source.geometry,
            rules.cell_size_meters,
            bounds_midpoint=calibration_cache is not None,
        )
        local_median = (
            calibration_cache.local_median_meters(cell, source.building_class)
            if calibration_cache is not None
            else _local_median(source, calibration, rules)
        )
        resolved = resolve_height(
            source.tags,
            rules,
            parent=parent,
            local_median=local_median,
            diagnostics=diagnostics,
        )
        resolved_sources.append(replace(source, resolved=resolved))

    parts_by_parent: dict[str, list[SourceBuilding]] = defaultdict(list)
    for source in resolved_sources:
        if source.is_part and source.parent_key is not None:
            parts_by_parent[source.parent_key].append(source)
    covered_outline_keys = {
        source.object_key
        for source in resolved_sources
        if not source.is_part
        and _parts_cover_outline(source, parts_by_parent.get(source.object_key, ()))
    }
    rendered_sources: list[SourceBuilding] = []
    for source in resolved_sources:
        if source.is_part:
            rendered_sources.append(source)
            continue
        if source.object_key in covered_outline_keys:
            rendered_sources.append(replace(source, extrude=False, flat_base=True))
            continue
        parts = parts_by_parent.get(source.object_key, ())
        if not parts:
            rendered_sources.append(source)
            continue
        remainder = _polygonal_geometry(
            source.geometry.difference(unary_union([part.geometry for part in parts]))
        )
        if remainder is None:
            # Numerical edge cases that leave no outline area are equivalent to
            # complete part coverage and retain the outline only as a base.
            rendered_sources.append(replace(source, extrude=False, flat_base=True))
            covered_outline_keys.add(source.object_key)
            continue
        rendered_sources.append(
            replace(
                source,
                geometry=remainder,
                wall_boundary=source.geometry.boundary,
            )
        )
    resolved_sources = rendered_sources
    if selection_geometry is not None:
        resolved_sources = [
            source
            for source in resolved_sources
            if source.geometry.intersects(selection_geometry)
        ]
    flat_outline_keys = {
        source.object_key for source in resolved_sources if source.flat_base
    }

    provenance_counts = {name + "Count": 0 for name in PROVENANCE_NAMES.values()}
    holes = 0
    for source in resolved_sources:
        if (source.extrude or source.flat_base) and source.resolved is not None:
            provenance_counts[
                PROVENANCE_NAMES[source.resolved.provenance] + "Count"
            ] += 1
        holes += sum(len(polygon.interiors) for polygon in _polygons(source.geometry))
    report = {
        "profileVersion": BUILDING_PROFILE_VERSION,
        "sourceCount": len(resolved_sources),
        "outlineCount": sum(not source.is_part for source in resolved_sources),
        "partCount": sum(source.is_part for source in resolved_sources),
        "extrudedSourceCount": sum(source.extrude for source in resolved_sources),
        "flatOutlineCount": len(flat_outline_keys),
        "holeCount": holes,
        "relationAssociationCount": sum(source.association == "relation" for source in resolved_sources),
        "standaloneRelationPartCount": sum(
            source.association == "standalone" for source in resolved_sources
        ),
        "containmentAssociationCount": sum(source.association == "containment" for source in resolved_sources),
        "unassociatedPartCount": sum(source.is_part and source.parent_key is None for source in resolved_sources),
        "relationCount": int((relation_index or {}).get("relations", 0)),
        "ambiguousRelationPartCount": int(
            (relation_index or {}).get("ambiguousParts", 0)
        ),
        "relationClosure": (relation_index or {}).get("closureAudit"),
        "rejectedTags": dict(sorted(diagnostics.items())),
        "calibrationSource": (
            "sourceSnapshotCache" if calibration_cache is not None else "requestCandidates"
        ),
        "calibrationKey": calibration_cache.key if calibration_cache is not None else None,
        "calibrationLookup": (
            calibration_cache.lookup_diagnostics()
            if calibration_cache is not None
            else None
        ),
        **containment_index.metrics(),
        **provenance_counts,
    }
    return resolved_sources, report, flat_outline_keys


def building_complexity_snapshot(
    sources: Iterable[SourceBuilding],
    *,
    part_parents: Mapping[str, str],
    diagnostics: Mapping[str, int],
) -> dict[str, int]:
    """Return bounded counters from the already materialized building list."""
    materialized = list(sources)
    known_keys = {source.object_key for source in materialized}
    outlines = [source for source in materialized if not source.is_part]
    parts = [source for source in materialized if source.is_part]
    explicit = sum(
        part_parents.get(source.object_key) in known_keys for source in parts
    )
    unresolved = len(parts) - explicit
    product = min(
        MAX_BUILDING_COMPLEXITY_PRODUCT,
        unresolved * len(outlines),
    )
    polygons = 0
    rings = 0
    holes = 0
    coordinates = 0
    maximum_coordinates = 0
    for source in materialized:
        object_coordinates = 0
        for polygon in _polygons(source.geometry):
            polygons += 1
            polygon_rings = [polygon.exterior, *polygon.interiors]
            rings += len(polygon_rings)
            holes += len(polygon.interiors)
            for ring in polygon_rings:
                count = len(ring.coords)
                coordinates += count
                object_coordinates += count
        maximum_coordinates = max(maximum_coordinates, object_coordinates)
    return {
        "schemaVersion": 1,
        "sourceCount": len(materialized),
        "outlineCount": len(outlines),
        "partCount": len(parts),
        "explicitParentCount": explicit,
        "unresolvedPartCount": unresolved,
        "containmentCandidateProduct": product,
        "polygonCount": polygons,
        "ringCount": rings,
        "holeCount": holes,
        "sourceVertexCount": coordinates,
        "maximumVerticesPerObject": maximum_coordinates,
        "preparationRejectedCount": sum(
            value
            for value in diagnostics.values()
            if isinstance(value, int)
            and not isinstance(value, bool)
            and value >= 0
        ),
    }


def clip_buildings(
    buildings: Iterable[SourceBuilding],
    block: Polygon,
    min_x: int,
    min_y: int,
    *,
    tolerance: float = 0.05,
    geometry_diagnostics=None,
) -> tuple[list[dict[str, Any]], dict[str, int]]:
    """Clip the buildings to a block and encode their rings.

    A building that passes the block test but leaves no record, because its
    clip is not a polygon or its rings round to fewer than three points, is
    counted in geometry_diagnostics. The returned statistics keep the block
    cache contract, so the count never enters a cached block.
    """
    records: list[dict[str, Any]] = []
    suppressed_walls = 0
    emitted_walls = 0
    points = 0
    dropped_holes = 0
    provenance_counts = {name + "Count": 0 for name in PROVENANCE_NAMES.values()}
    for source in buildings:
        if (not source.extrude and not source.flat_base) or source.resolved is None:
            continue
        if not source.geometry.intersects(block) or source.geometry.touches(block):
            continue
        clipped = source.geometry.intersection(block)
        original_boundary = (
            source.wall_boundary
            if source.wall_boundary is not None
            else source.geometry.boundary
        )
        prepared_wall_region = (
            None
            if source.flat_base
            else prep(
                original_boundary.buffer(
                    tolerance, cap_style=2, join_style=2
                )
            )
        )
        fragments = _polygons(clipped)
        records_before = len(records)
        for fragment in fragments:
            if fragment.is_empty or not fragment.is_valid:
                continue
            oriented = orient(fragment, sign=1.0)
            ring_candidates: list[tuple[float, dict[str, Any], int, int]] = []
            for ring_index, ring in enumerate([oriented.exterior, *oriented.interiors]):
                coordinates = list(ring.coords)
                if len(coordinates) > 1 and coordinates[0] == coordinates[-1]:
                    coordinates.pop()
                local, walls = _rounded_ring_with_walls(
                    coordinates,
                    min_x,
                    min_y,
                    prepared_wall_region,
                )
                if len(local) < 3:
                    continue
                local, rotation = _canonical_rotation(local)
                walls = walls[rotation:] + walls[:rotation]
                ring_emitted_walls = sum(walls)
                ring_suppressed_walls = len(walls) - ring_emitted_walls
                ring_record = {
                        "flags": RING_FLAG_HOLE if ring_index > 0 else 0,
                        "points": local,
                        "walls": walls,
                    }
                ring_candidates.append(
                    (
                        abs(Polygon(ring).area),
                        ring_record,
                        ring_emitted_walls,
                        ring_suppressed_walls,
                    )
                )
            if not ring_candidates or ring_candidates[0][1]["flags"] != 0:
                continue
            outer = ring_candidates[0]
            holes = sorted(
                ring_candidates[1:],
                key=lambda item: (-item[0], tuple(item[1]["points"])),
            )
            selected = [outer, *holes[: MAX_BUILDING_RINGS - 1]]
            dropped_holes += max(0, len(holes) - (MAX_BUILDING_RINGS - 1))
            rings = [item[1] for item in selected]
            emitted_walls += sum(item[2] for item in selected)
            suppressed_walls += sum(item[3] for item in selected)
            points += sum(len(item[1]["points"]) for item in selected)
            if not rings or rings[0]["flags"] != 0:
                continue
            bounds = [coordinate for ring in rings for coordinate in ring["points"]]
            records.append(
                {
                    "type_id": get_type_id(f"building.{source.building_class}"),
                    "flags": (
                        (BUILDING_FLAG_PART if source.is_part else 0)
                        | (BUILDING_FLAG_FLAT_BASE if source.flat_base else 0)
                    ),
                    "provenance": int(source.resolved.provenance),
                    "height_dm": source.resolved.height_dm,
                    "minimum_height_dm": source.resolved.minimum_height_dm,
                    "bbox": (
                        min(point[0] for point in bounds),
                        min(point[1] for point in bounds),
                        max(point[0] for point in bounds),
                        max(point[1] for point in bounds),
                    ),
                    "rings": rings,
                    "source_key": source.object_key,
                }
            )
            provenance_counts[
                PROVENANCE_NAMES[source.resolved.provenance] + "Count"
            ] += 1
        if len(records) == records_before:
            _record_building_clip_without_record(
                geometry_diagnostics, clipped, len(fragments)
            )
    records.sort(
        key=lambda item: (
            item["bbox"], item["height_dm"], item["source_key"], item["flags"]
        )
    )
    return records, {
        "recordCount": len(records),
        "pointCount": points,
        "emittedWallCount": emitted_walls,
        "suppressedWallCount": suppressed_walls,
        "droppedHoleCount": dropped_holes,
        **provenance_counts,
    }


def relation_outer_building_ways(value: dict) -> dict[str, list[str]]:
    """Validated ``relationOuterBuildingWays`` of a relation index document."""

    ways = value.get("relationOuterBuildingWays", {})
    if not isinstance(ways, dict) or any(
        not isinstance(key, str)
        or not key.startswith("w")
        or not key[1:].isdigit()
        or not isinstance(relations, list)
        or not relations
        or relations != sorted(set(relations))
        or any(
            not isinstance(relation, str)
            or not relation.startswith("r")
            or not relation[1:].isdigit()
            for relation in relations
        )
        for key, relations in ways.items()
    ):
        raise ValueError("relationOuterBuildingWays is invalid")
    return ways


def merge_relation_suppressed_buildings(
    polygon_features: list[dict[str, Any]],
    candidate_features: list[dict[str, Any]],
    outer_relations: Mapping[str, list[str]],
) -> list[dict[str, Any]]:
    """Restore buildings GDAL reported only through a relation's geometry.

    A candidate is a closed building way that is an outer of a non-building
    multipolygon or boundary relation, converted on its own. It joins the
    polygon layer only when GDAL's output really lost it: the way itself is
    absent (a relation GDAL could not assemble, for example one cut by
    clipping, leaves its ways in place) and none of its relations was emitted
    as a building (an old-style multipolygon takes one outer's tags, so its
    geometry already carries the footprint).
    """

    present = {
        source_object_key(feature.get("properties") or {})
        for feature in polygon_features
    }
    carriers = set()
    for feature in polygon_features:
        properties = feature.get("properties") or {}
        key = source_object_key(properties)
        if key.startswith("r"):
            tags = _building_tags(properties)
            if (
                tags.get("building") not in (None, "", "no")
                or tags.get("building:part") not in (None, "", "no")
            ):
                carriers.add(key)
    merged = list(polygon_features)
    for feature in candidate_features:
        key = source_object_key(feature.get("properties") or {})
        if key not in outer_relations:
            raise ValueError("restored building candidate is not a listed outer way")
        if key in present or carriers.intersection(outer_relations[key]):
            continue
        merged.append(feature)
        present.add(key)
    return merged


def source_object_key(properties: Mapping[str, Any]) -> str:
    if properties.get("osm_way_id") not in (None, ""):
        return f"w{properties['osm_way_id']}"
    raw = properties.get("osm_id")
    if raw in (None, ""):
        return ""
    # GDAL uses osm_id for assembled multipolygon relations and osm_way_id for
    # closed ways in the multipolygons layer.
    return f"r{raw}"


def _source_building(
    feature: Mapping[str, Any],
    rules: HeightRules,
    diagnostics: dict[str, int],
    *,
    explicit_part: bool = False,
    explicit_parent: bool = False,
    explicit_parent_tags: Mapping[str, str] | None = None,
) -> SourceBuilding | None:
    properties = feature.get("properties")
    if not isinstance(properties, Mapping):
        return None
    tags = _building_tags(properties)
    if explicit_parent_tags:
        tags = {**explicit_parent_tags, **tags}
    if (
        explicit_parent
        and tags.get("building") in (None, "", "no")
        and tags.get("building:part") in (None, "", "no")
    ):
        tags["building"] = "yes"
    if (
        explicit_part
        and tags.get("building") in (None, "", "no")
        and tags.get("building:part") in (None, "", "no")
    ):
        tags["building:part"] = "yes"
    if tags.get("building") in (None, "no") and tags.get("building:part") in (None, "no"):
        return None
    object_key = source_object_key(properties)
    if not object_key:
        diagnostics["missingObjectIdentity"] = diagnostics.get("missingObjectIdentity", 0) + 1
        return None
    try:
        geometry = shape(feature.get("geometry"))
    except (TypeError, ValueError):
        diagnostics["invalidGeometry"] = diagnostics.get("invalidGeometry", 0) + 1
        return None
    if not isinstance(geometry, (Polygon, MultiPolygon)) or geometry.is_empty or not geometry.is_valid:
        diagnostics["invalidGeometry"] = diagnostics.get("invalidGeometry", 0) + 1
        return None
    return SourceBuilding(
        object_key=object_key,
        building_class=normalized_building_class(tags, rules),
        is_part=(
            explicit_part
            or tags.get("building:part") not in (None, "", "no")
        ),
        geometry=geometry,
        tags=dict(sorted(tags.items())),
    )


def _building_tags(properties: Mapping[str, Any]) -> dict[str, str]:
    tags = parse_tags(properties.get("other_tags"))
    for key in (
        "building", "building:part", "height", "min_height",
        "building:levels", "building:min_level", "roof:height", "roof:levels",
    ):
        if properties.get(key) not in (None, ""):
            tags[key] = str(properties[key])
    return tags


def _containment_parent(part: SourceBuilding, outlines) -> str | None:
    candidates = [
        outline
        for outline, prepared in outlines
        if outline.geometry.envelope.covers(part.geometry.envelope)
        and prepared.covers(part.geometry)
    ]
    if not candidates:
        return None
    return min(candidates, key=lambda item: (item.geometry.area, item.object_key)).object_key


def _parts_cover_outline(
    outline: SourceBuilding,
    parts: Iterable[SourceBuilding],
    tolerance: float = 0.05,
) -> bool:
    part_geometries = [part.geometry for part in parts]
    if not part_geometries:
        return False
    target = outline.geometry.buffer(-tolerance)
    if target.is_empty:
        target = outline.geometry
    coverage = unary_union(part_geometries).buffer(tolerance)
    return prep(coverage).covers(target)


def _polygonal_geometry(geometry: BaseGeometry) -> Polygon | MultiPolygon | None:
    if isinstance(geometry, Polygon):
        return geometry if not geometry.is_empty else None
    if isinstance(geometry, MultiPolygon):
        return geometry if not geometry.is_empty else None
    polygons = [
        item
        for item in getattr(geometry, "geoms", ())
        if isinstance(item, Polygon) and not item.is_empty
    ]
    if not polygons:
        return None
    merged = unary_union(polygons)
    return merged if isinstance(merged, (Polygon, MultiPolygon)) else None


def projected_selection_geometry(
    value: Mapping[str, Any],
    *,
    buffer_meters: float = 0.0,
) -> Polygon | MultiPolygon:
    """Project a normalized WGS84 selection into the extractor's Mercator CRS."""
    if not math.isfinite(buffer_meters) or buffer_meters < 0:
        raise ValueError("selection buffer is invalid")
    geometry = shape(value)
    if geometry.is_empty or not geometry.is_valid:
        raise ValueError("selection geometry is invalid")

    def project(lon: float, lat: float, altitude=None):
        del altitude
        latitude = max(-85.05112878, min(85.05112878, lat))
        return (
            math.radians(lon) * EARTH_RADIUS_METERS,
            math.log(math.tan(math.radians(latitude) / 2 + math.pi / 4))
            * EARTH_RADIUS_METERS,
        )

    projected = transform(project, geometry)
    if buffer_meters > 0:
        projected = projected.buffer(buffer_meters)
    if not isinstance(projected, (Polygon, MultiPolygon)) or projected.is_empty:
        raise ValueError("selection geometry does not produce an area")
    return projected


def _calibration_cell(
    geometry: Polygon | MultiPolygon,
    size: int,
    *,
    bounds_midpoint: bool = False,
) -> tuple[int, int]:
    if bounds_midpoint:
        return calibration_cell_for_bounds(geometry.bounds, size)
    point = geometry.representative_point()
    return math.floor(point.x / size), math.floor(point.y / size)


def _local_median(
    source: SourceBuilding,
    calibration: Mapping[tuple[int, int, str], list[float]],
    rules: HeightRules,
) -> float | None:
    cell_x, cell_y = _calibration_cell(source.geometry, rules.cell_size_meters)
    samples: list[float] = []
    for x in range(cell_x - rules.halo_cells, cell_x + rules.halo_cells + 1):
        for y in range(cell_y - rules.halo_cells, cell_y + rules.halo_cells + 1):
            samples.extend(calibration.get((x, y, source.building_class), ()))
    return statistics.median(sorted(samples)) if len(samples) >= rules.minimum_samples else None


def _record_building_clip_without_record(diagnostics, clipped, fragment_count):
    """Count a building that passed the block test but left no record."""
    if diagnostics is None:
        return
    diagnostics["buildingClipsWithoutRecord"] = (
        diagnostics.get("buildingClipsWithoutRecord", 0) + 1
    )
    by_result = diagnostics.setdefault("buildingClipsWithoutRecordByResult", {})
    if clipped.is_empty:
        code = "empty"
    elif fragment_count:
        # Polygon fragments that encode no ring: empty, invalid, or rounding
        # to fewer than three points.
        code = "degenerate"
    else:
        code = clipped.geom_type
    by_result[code] = by_result.get(code, 0) + 1


def _polygons(geometry) -> list[Polygon]:
    """Return the polygon members of a geometry, in GEOS order.

    A building whose other lobe touches the block boundary from outside
    clips to a GeometryCollection holding the polygon beside that line or
    point contact; only the polygons are building fragments.
    """
    if isinstance(geometry, Polygon):
        return [geometry]
    if isinstance(geometry, (MultiPolygon, GeometryCollection)):
        polygons = []
        for member in geometry.geoms:
            polygons.extend(_polygons(member))
        return polygons
    return []


def _rounded_ring_with_walls(
    coordinates: list[tuple[float, float]],
    min_x: int,
    min_y: int,
    prepared_wall_region,
) -> tuple[list[tuple[int, int]], list[bool]]:
    """Quantize a ring while retaining pre-quantization edge provenance.

    Testing rounded segments against the source boundary loses ordinary OSM
    facades whenever Mercator coordinates are more than the wall tolerance
    from an integer meter. Evaluate each clipped edge first, then discard only
    edges whose endpoints collapse to the same encoded point.
    """
    points: list[tuple[int, int]] = []
    walls: list[bool] = []
    for index, start in enumerate(coordinates):
        end = coordinates[(index + 1) % len(coordinates)]
        rounded_start = (
            int(math.floor(start[0] - min_x + 0.5)),
            int(math.floor(start[1] - min_y + 0.5)),
        )
        rounded_end = (
            int(math.floor(end[0] - min_x + 0.5)),
            int(math.floor(end[1] - min_y + 0.5)),
        )
        if rounded_start == rounded_end:
            continue
        points.append(rounded_start)
        walls.append(
            False
            if prepared_wall_region is None
            else bool(prepared_wall_region.covers(LineString((start, end))))
        )
    if any(not -32768 <= value <= 32767 for point in points for value in point):
        raise ValueError("building coordinate exceeds int16")
    return points, walls


def _canonical_rotation(
    points: list[tuple[int, int]],
) -> tuple[list[tuple[int, int]], int]:
    rotation = min(range(len(points)), key=lambda index: (points[index], points[(index + 1) % len(points)]))
    return points[rotation:] + points[:rotation], rotation


def block_building_limits(*, allow_dense: bool) -> tuple[int, int]:
    """Return the FMB v4 per-block (record, point) limits the reader enforces."""
    if allow_dense:
        return MAX_DENSE_BLOCK_BUILDINGS, MAX_DENSE_BUILDING_POINTS
    return MAX_BLOCK_BUILDINGS, MAX_BUILDING_POINTS


def building_record_point_count(records: Iterable[Mapping[str, Any]]) -> int:
    return sum(len(ring["points"]) for record in records for ring in record["rings"])


def building_block_stats(
    records: list[dict[str, Any]],
    *,
    dropped_hole_count: int,
) -> dict[str, int]:
    """Recompute clip_buildings' block statistics from final records."""
    provenance_counts = {name + "Count": 0 for name in PROVENANCE_NAMES.values()}
    emitted = 0
    suppressed = 0
    for record in records:
        provenance_counts[
            PROVENANCE_NAMES[HeightProvenance(int(record["provenance"]))] + "Count"
        ] += 1
        for ring in record["rings"]:
            walls = sum(1 for wall in ring["walls"] if wall)
            emitted += walls
            suppressed += len(ring["walls"]) - walls
    return {
        "recordCount": len(records),
        "pointCount": building_record_point_count(records),
        "emittedWallCount": emitted,
        "suppressedWallCount": suppressed,
        "droppedHoleCount": dropped_hole_count,
        **provenance_counts,
    }


# Building pages split a crowded block into spatial pages (FMD1). A page is
# split while it exceeds any of these targets and its cell is larger than the
# minimum, so a reader can keep only the pages near the rider resident. The
# targets bound residency granularity; the hard page limits are the standard
# per-block building limits every FMB v4 reader already enforces.
BUILDING_PAGE_TARGET_RECORDS = 1024
BUILDING_PAGE_TARGET_POINTS = 16384
BUILDING_PAGE_TARGET_BYTES = 64 * 1024
BUILDING_PAGE_MINIMUM_CELL_METERS = 64
_BLOCK_METERS = 4096


def encoded_building_record_bytes(record: Mapping[str, Any]) -> int:
    """Return the FMB v4 encoded size of one building record."""
    return 18 + sum(
        4 + 4 * len(ring["points"]) + (len(ring["points"]) + 7) // 8
        for ring in record["rings"]
    )


def page_building_records(
    records: list[dict[str, Any]],
    *,
    min_x: int,
    min_y: int,
) -> list[list[dict[str, Any]]]:
    """Split one block's records into spatial pages by an adaptive quadtree.

    Each record belongs to exactly one page: the leaf cell containing the
    centre of its bounds, the point readers measure distance from. A cell is
    split into quadrants while its records exceed a page target and the cell
    is larger than the minimum, so sparse parts of a block stay in one page
    and dense parts get small pages. The order is deterministic: quadrants
    are visited south-west, south-east, north-west, north-east, and records
    keep their original order inside a page. Nothing is dropped or changed.

    A leaf that still exceeds a standard per-block building limit (only
    possible for a single minimum cell or a single record) raises the typed
    limit error, as does a block needing more pages than readers accept.
    """
    if not records:
        return []
    # Doubled coordinates keep bounds centres integral.
    centres = []
    for index, record in enumerate(records):
        bbox = tuple(int(value) for value in record["bbox"])
        x = min(max(bbox[0] + bbox[2], 0), 2 * _BLOCK_METERS - 1)
        y = min(max(bbox[1] + bbox[3], 0), 2 * _BLOCK_METERS - 1)
        centres.append((x, y, index))
    record_points = [building_record_point_count((record,)) for record in records]
    record_bytes = [encoded_building_record_bytes(record) for record in records]
    leaves: list[list[int]] = []
    minimum_cell = 2 * BUILDING_PAGE_MINIMUM_CELL_METERS

    def visit(cell_x: int, cell_y: int, size: int, members: list[tuple[int, int, int]]):
        indexes = [member[2] for member in members]
        points = sum(record_points[index] for index in indexes)
        encoded = 8 + sum(record_bytes[index] for index in indexes)
        if (
            len(indexes) == 1
            or size <= minimum_cell
            or (
                len(indexes) <= BUILDING_PAGE_TARGET_RECORDS
                and points <= BUILDING_PAGE_TARGET_POINTS
                and encoded <= BUILDING_PAGE_TARGET_BYTES
            )
        ):
            if len(indexes) > MAX_BLOCK_BUILDINGS:
                raise MapFormatLimitError(
                    "building page record count exceeds FMB v4 limits",
                    subtype=LIMIT_SUBTYPE_BUILDING_RECORDS,
                    measured=len(indexes),
                    limit=MAX_BLOCK_BUILDINGS,
                    block=(min_x, min_y),
                )
            if points > MAX_BUILDING_POINTS:
                raise MapFormatLimitError(
                    "building page point count exceeds FMB v4 limits",
                    subtype=LIMIT_SUBTYPE_BUILDING_POINTS,
                    measured=points,
                    limit=MAX_BUILDING_POINTS,
                    block=(min_x, min_y),
                )
            leaves.append(sorted(indexes))
            return
        half = size // 2
        mid_x = cell_x + half
        mid_y = cell_y + half
        quadrants: list[list[tuple[int, int, int]]] = [[], [], [], []]
        for member in members:
            quadrants[(1 if member[0] >= mid_x else 0) + (2 if member[1] >= mid_y else 0)].append(member)
        for quadrant, (origin_x, origin_y) in enumerate(
            ((cell_x, cell_y), (mid_x, cell_y), (cell_x, mid_y), (mid_x, mid_y))
        ):
            if quadrants[quadrant]:
                visit(origin_x, origin_y, half, quadrants[quadrant])

    visit(0, 0, 2 * _BLOCK_METERS, centres)
    if len(leaves) > MAX_BUILDING_PAGES:
        raise MapFormatLimitError(
            "building page count exceeds FMD1 limits",
            subtype=LIMIT_SUBTYPE_BUILDING_PAGES,
            measured=len(leaves),
            limit=MAX_BUILDING_PAGES,
            block=(min_x, min_y),
        )
    return [[records[index] for index in leaf] for leaf in leaves]


def fit_block_building_records(
    records: list[dict[str, Any]],
    stats: dict[str, int],
    *,
    allow_pages: bool = False,
    allow_dense: bool = False,
    min_x: int,
    min_y: int,
) -> tuple[
    list[dict[str, Any]],
    dict[str, int],
    dict[str, Any] | None,
    list[list[dict[str, Any]]] | None,
]:
    """Choose how one block's building records are stored, by reader tier.

    Returns ``(records, stats, report, pages)``. Tiers are tried in order of
    reader compatibility, never by dropping, simplifying or re-heighting a
    building:

    1. A block within the standard limits is returned unchanged, byte for
       byte, so every existing block and cache entry keeps its content.
    2. Otherwise touching buildings with the same class, flags, height
       provenance and heights become one record with the same footprint and
       height (only hidden shared walls between equal-height neighbours
       disappear). If that fits the standard limits, every reader accepts it.
    3. Building pages (``allow_pages``): the original records, split into
       FMD1 spatial pages by ``page_building_records``. The block's own
       building section is then empty and readers that report the
       ``building-pages`` feature keep only nearby pages resident, so this
       tier scales with density instead of moving a fixed limit.
    4. The legacy dense tier (``allow_dense``), kept for producers that do
       not page: the original or coalesced records within the dense limits.

    A block that fits no permitted tier raises a typed, deterministic
    MapFormatLimitError carrying the subtype, block origin, measured value
    and the limit of the highest permitted tier.
    """
    standard_records, standard_points = block_building_limits(allow_dense=False)
    points_before = building_record_point_count(records)
    if len(records) <= standard_records and points_before <= standard_points:
        return records, stats, None, None
    coalesced, merged_records, merged_sources = coalesce_touching_building_records(
        records
    )
    points_after = building_record_point_count(coalesced)

    def result(chosen, tier, pages=None):
        chosen_is_coalesced = chosen is coalesced and merged_records > 0
        report = {
            "blockMinX": int(min_x),
            "blockMinY": int(min_y),
            "tier": tier,
            "recordsBefore": len(records),
            "recordsAfter": len(chosen),
            "pointsBefore": points_before,
            "pointsAfter": building_record_point_count(chosen),
            "coalescedRecordCount": merged_records if chosen_is_coalesced else 0,
            "coalescedSourceRecordCount": (
                merged_sources if chosen_is_coalesced else 0
            ),
            "pageCount": len(pages) if pages is not None else 0,
        }
        if chosen is records:
            chosen_stats = dict(stats)
        else:
            chosen_stats = building_block_stats(
                chosen,
                dropped_hole_count=int(stats.get("droppedHoleCount", 0)),
            )
        if chosen_is_coalesced:
            # Carried with the block (and its cache entry) so every later
            # assembly of this block still reports the coalescing.
            chosen_stats["coalescedRecordCount"] = merged_records
            chosen_stats["coalescedSourceRecordCount"] = merged_sources
        if pages is not None:
            chosen_stats["buildingPageCount"] = len(pages)
        return chosen, chosen_stats, report, pages

    if len(coalesced) <= standard_records and points_after <= standard_points:
        return result(coalesced, "standard")
    if allow_pages:
        return result(
            records, "paged", page_building_records(records, min_x=min_x, min_y=min_y)
        )
    if allow_dense:
        dense_records, dense_points = block_building_limits(allow_dense=True)
        if len(records) <= dense_records and points_before <= dense_points:
            return result(records, "dense")
        if len(coalesced) <= dense_records and points_after <= dense_points:
            return result(coalesced, "dense")
        maximum_records, maximum_points = dense_records, dense_points
    else:
        maximum_records, maximum_points = standard_records, standard_points
    if len(coalesced) > maximum_records:
        raise MapFormatLimitError(
            "building record count exceeds FMB v4 limits",
            subtype=LIMIT_SUBTYPE_BUILDING_RECORDS,
            measured=len(coalesced),
            limit=maximum_records,
            block=(min_x, min_y),
            measured_before_coalescing=len(records),
        )
    raise MapFormatLimitError(
        "building point count exceeds FMB v4 limits",
        subtype=LIMIT_SUBTYPE_BUILDING_POINTS,
        measured=points_after,
        limit=maximum_points,
        block=(min_x, min_y),
        measured_before_coalescing=points_before,
    )


def coalesce_touching_building_records(
    records: list[dict[str, Any]],
    *,
    maximum_record_points: int = COALESCED_BUILDING_MAXIMUM_POINTS,
) -> tuple[list[dict[str, Any]], int, int]:
    """Merge edge-sharing records with identical metadata, deterministically.

    Returns the new record list, the number of coalesced records and the
    number of source records they replace. A candidate is merged only when
    the union is one valid polygon on the same integer grid, keeps at most
    MAX_BUILDING_RINGS rings and maximum_record_points points, and every
    resulting edge inherits a wall flag from a source edge; otherwise the
    source records are kept unchanged.
    """
    if maximum_record_points >= FIRMWARE_RENDERED_BUILDING_MAXIMUM_POINTS:
        raise ValueError("coalesced records must stay renderable on the device")
    polygons = [_record_polygon(record) for record in records]
    groups: dict[tuple[int, ...], list[int]] = defaultdict(list)
    for index, record in enumerate(records):
        if polygons[index] is None:
            continue
        groups[
            (
                int(record["type_id"]),
                int(record["flags"]),
                int(record["provenance"]),
                int(record["height_dm"]),
                int(record["minimum_height_dm"]),
            )
        ].append(index)
    consumed = [False] * len(records)
    output: list[dict[str, Any]] = []
    merged_records = 0
    merged_sources = 0
    for key in sorted(groups):
        members = groups[key]
        if len(members) < 2:
            continue
        tree = STRtree([polygons[index] for index in members])
        for index in members:
            if consumed[index]:
                continue
            consumed[index] = True
            component = [index]
            merged = polygons[index]
            frontier = [index]
            while frontier:
                current = frontier.pop(0)
                current_polygon = polygons[current]
                for position in sorted(int(value) for value in tree.query(current_polygon)):
                    candidate = members[position]
                    if consumed[candidate]:
                        continue
                    candidate_polygon = polygons[candidate]
                    if not _shares_edge(
                        current_polygon, candidate_polygon
                    ) or not merged.touches(candidate_polygon):
                        continue
                    trial = _integer_union(merged, candidate_polygon)
                    if (
                        trial is None
                        or len(trial.interiors) + 1 > MAX_BUILDING_RINGS
                        or _polygon_point_count(trial) > maximum_record_points
                    ):
                        continue
                    merged = trial
                    consumed[candidate] = True
                    component.append(candidate)
                    frontier.append(candidate)
            if len(component) == 1:
                consumed[index] = False
                continue
            record = _coalesced_record(
                [records[item] for item in component],
                merged,
                maximum_record_points=maximum_record_points,
            )
            if record is None:
                for item in component:
                    consumed[item] = False
                continue
            output.append(record)
            merged_records += 1
            merged_sources += len(component)
            for item in component:
                consumed[item] = True
    output.extend(record for index, record in enumerate(records) if not consumed[index])
    output.sort(
        key=lambda item: (
            item["bbox"], item["height_dm"], item["source_key"], item["flags"]
        )
    )
    return output, merged_records, merged_sources


def _record_polygon(record: Mapping[str, Any]) -> Polygon | None:
    rings = record.get("rings") or []
    if not rings or int(rings[0].get("flags", 0)) != 0:
        return None
    try:
        polygon = Polygon(
            [tuple(point) for point in rings[0]["points"]],
            [[tuple(point) for point in ring["points"]] for ring in rings[1:]],
        )
    except (TypeError, ValueError):
        return None
    if polygon.is_empty or not polygon.is_valid or polygon.area <= 0:
        return None
    return polygon


def _shares_edge(first: Polygon, second: Polygon) -> bool:
    """True when the footprints meet along a wall without overlapping."""
    if not first.touches(second):
        return False
    return first.boundary.intersection(second.boundary).length > 0


def _integer_union(first: Polygon, second: Polygon) -> Polygon | None:
    union = unary_union([first, second])
    if not isinstance(union, Polygon) or union.is_empty or not union.is_valid:
        return None
    for ring in (union.exterior, *union.interiors):
        for x, y in ring.coords:
            if not float(x).is_integer() or not float(y).is_integer():
                return None
    return union


def _polygon_point_count(polygon: Polygon) -> int:
    return sum(
        len(ring.coords) - 1 for ring in (polygon.exterior, *polygon.interiors)
    )


def _coalesced_record(
    members: list[dict[str, Any]],
    polygon: Polygon,
    *,
    maximum_record_points: int,
) -> dict[str, Any] | None:
    exact_walls: dict[tuple[tuple[int, int], tuple[int, int]], bool] = {}
    source_edges: list[tuple[tuple[int, int], tuple[int, int], bool]] = []
    for member in members:
        for ring in member["rings"]:
            points = [(int(x), int(y)) for x, y in ring["points"]]
            for index, start in enumerate(points):
                end = points[(index + 1) % len(points)]
                wall = bool(ring["walls"][index])
                for edge in ((start, end), (end, start)):
                    exact_walls[edge] = exact_walls.get(edge, False) or wall
                source_edges.append((start, end, wall))
    oriented = orient(polygon, sign=1.0)
    rings: list[tuple[float, dict[str, Any]]] = []
    for ring_index, ring in enumerate((oriented.exterior, *oriented.interiors)):
        coordinates = [(int(x), int(y)) for x, y in ring.coords]
        if len(coordinates) > 1 and coordinates[0] == coordinates[-1]:
            coordinates.pop()
        walls: list[bool] = []
        for index, start in enumerate(coordinates):
            end = coordinates[(index + 1) % len(coordinates)]
            wall = exact_walls.get((start, end))
            if wall is None:
                wall = _wall_from_containing_edge(start, end, source_edges)
            if wall is None:
                return None
            walls.append(wall)
        coordinates, walls = _without_collinear_vertices(coordinates, walls)
        if len(coordinates) < 3 or len(coordinates) > 65535:
            return None
        coordinates, rotation = _canonical_rotation(coordinates)
        walls = walls[rotation:] + walls[:rotation]
        rings.append(
            (
                abs(Polygon(ring).area),
                {
                    "flags": RING_FLAG_HOLE if ring_index > 0 else 0,
                    "points": coordinates,
                    "walls": walls,
                },
            )
        )
    outer, holes = rings[0], rings[1:]
    holes.sort(key=lambda item: (-item[0], tuple(item[1]["points"])))
    selected = [outer[1], *(item[1] for item in holes)]
    if len(selected) > MAX_BUILDING_RINGS:
        return None
    if sum(len(ring["points"]) for ring in selected) > maximum_record_points:
        return None
    first = members[0]
    if int(first["flags"]) & BUILDING_FLAG_FLAT_BASE and any(
        wall for ring in selected for wall in ring["walls"]
    ):
        return None
    bounds = [point for ring in selected for point in ring["points"]]
    return {
        "type_id": first["type_id"],
        "flags": first["flags"],
        "provenance": first["provenance"],
        "height_dm": first["height_dm"],
        "minimum_height_dm": first["minimum_height_dm"],
        "bbox": (
            min(point[0] for point in bounds),
            min(point[1] for point in bounds),
            max(point[0] for point in bounds),
            max(point[1] for point in bounds),
        ),
        "rings": selected,
        "source_key": (
            min(str(member["source_key"]) for member in members)
            + f"+{len(members) - 1}"
        ),
    }


def _wall_from_containing_edge(
    start: tuple[int, int],
    end: tuple[int, int],
    source_edges: list[tuple[tuple[int, int], tuple[int, int], bool]],
) -> bool | None:
    """Return the wall flag of the source edge that contains a split edge."""
    found = None
    for source_start, source_end, wall in source_edges:
        if _point_on_segment(start, source_start, source_end) and _point_on_segment(
            end, source_start, source_end
        ):
            if found is not None and found != wall:
                return None
            found = wall
    return found


def _point_on_segment(
    point: tuple[int, int],
    start: tuple[int, int],
    end: tuple[int, int],
) -> bool:
    cross = (end[0] - start[0]) * (point[1] - start[1]) - (
        end[1] - start[1]
    ) * (point[0] - start[0])
    if cross != 0:
        return False
    return (
        min(start[0], end[0]) <= point[0] <= max(start[0], end[0])
        and min(start[1], end[1]) <= point[1] <= max(start[1], end[1])
    )


def _without_collinear_vertices(
    points: list[tuple[int, int]],
    walls: list[bool],
) -> tuple[list[tuple[int, int]], list[bool]]:
    """Drop a vertex between two collinear edges that share a wall flag.

    The footprint and every emitted wall stay identical; only the vertex left
    behind where a shared wall used to meet the facade disappears.
    """
    changed = True
    while changed and len(points) > 3:
        changed = False
        for index in range(len(points)):
            previous = points[index - 1]
            current = points[index]
            following = points[(index + 1) % len(points)]
            cross = (current[0] - previous[0]) * (following[1] - current[1]) - (
                current[1] - previous[1]
            ) * (following[0] - current[0])
            same_direction = (
                (current[0] - previous[0]) * (following[0] - current[0])
                + (current[1] - previous[1]) * (following[1] - current[1])
            ) > 0
            if cross == 0 and same_direction and walls[index - 1] == walls[index]:
                del points[index]
                del walls[index]
                # walls[index - 1] already covers previous -> following.
                changed = True
                break
    return points, walls
