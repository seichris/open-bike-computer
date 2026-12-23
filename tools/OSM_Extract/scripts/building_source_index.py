"""Immutable SQLite index of source-snapshot building geometry and relations."""

from __future__ import annotations

import hashlib
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import stat
import tempfile
from typing import Any, Callable, Iterable
import uuid

from building_calibration_cache import (
    CalibrationCacheError,
    _CacheLock,
    atomic_write_json,
    canonical_json,
)
from incomplete_relations import drawable_members


SOURCE_INDEX_SCHEMA_VERSION = 1
SOURCE_INDEX_ALGORITHM_VERSION = 3
SOURCE_INDEX_CREATION_TOOL = "open-bike-building-source-index"
SOURCE_INDEX_MAX_RELATION_DEPTH = 256
SOURCE_INDEX_VERIFICATION_SCHEMA_VERSION = 1
_SOURCE_INDEX_TABLES = frozenset(
    {"metadata", "nodes", "ways", "relations", "relation_members"}
)
# Present only when the source itself lacks members of a building relation. The
# index of a complete source is therefore unchanged, and since such a source
# could never be indexed before, no sealed index or cache needs a new version.
_INCOMPLETE_RELATIONS_TABLE = "incomplete_relations"
MAX_REPORTED_INCOMPLETE_RELATIONS = 8
_MEMBER_TABLES = {"n": "nodes", "w": "ways", "r": "relations"}
SOURCE_INDEX_VERIFICATION_TOOL = "open-bike-building-source-index-verification"
_SHA256 = re.compile(r"[0-9a-f]{64}")
_OBJECT_KEY = re.compile(r"[nwr][0-9]+")
_EARTH_RADIUS_METERS = 6_378_137
_NON_BUILDING_MULTIPOLYGON_FEATURE_KEYS = frozenset({
    "aeroway", "amenity", "boundary", "geological", "golf", "highway",
    "landuse", "leisure", "man_made", "military", "natural", "place",
    "power", "railway", "route", "sport", "tourism", "water", "waterway",
})


class BuildingSourceIndexError(RuntimeError):
    def __init__(self, code: str, message: str):
        self.code = code
        super().__init__(message)


def _building_tags(tags: dict[str, str]) -> bool:
    return (
        tags.get("type") == "building"
        or tags.get("building") not in (None, "", "no")
        or tags.get("building:part") not in (None, "", "no")
    )


def _eligible_building_parent(tags: dict[str, str]) -> bool:
    if _building_tags(tags):
        return True
    if tags.get("type") != "multipolygon":
        return False
    # An outer building way can also be a member of a multipolygon for a
    # different feature (for example, a power plant). That relation is not a
    # building parent, even when its other members are missing from an extract.
    return not any(
        tags.get(key) not in (None, "", "no")
        for key in _NON_BUILDING_MULTIPOLYGON_FEATURE_KEYS
    )


def _bounds_intersect_any(bounds, rectangles) -> bool:
    return any(
        bounds[0] <= rectangle[2]
        and bounds[2] >= rectangle[0]
        and bounds[1] <= rectangle[3]
        and bounds[3] >= rectangle[1]
        for rectangle in rectangles
    )


def _lon_e7_to_x(value: int) -> float:
    return math.radians(value / 10_000_000) * _EARTH_RADIUS_METERS


def _lat_e7_to_y(value: int) -> float:
    latitude = max(-85.05112878, min(85.05112878, value / 10_000_000))
    return (
        math.log(math.tan(math.radians(latitude) / 2 + math.pi / 4))
        * _EARTH_RADIUS_METERS
    )


class BuildingSourceIndex:
    def __init__(self, root: str | Path, source_snapshot_sha256: str):
        if not _SHA256.fullmatch(str(source_snapshot_sha256 or "")):
            raise BuildingSourceIndexError("building_source_snapshot_changed", "source index snapshot identity is invalid")
        self.root = Path(root)
        self.source_snapshot_sha256 = source_snapshot_sha256
        self.identity = {
            "schemaVersion": SOURCE_INDEX_SCHEMA_VERSION,
            "algorithmVersion": SOURCE_INDEX_ALGORITHM_VERSION,
            "creationTool": SOURCE_INDEX_CREATION_TOOL,
            "sourceSnapshotSha256": source_snapshot_sha256,
        }
        self.index_key = hashlib.sha256(canonical_json(self.identity)).hexdigest()
        self.index_root = (
            self.root
            / f"building-source-index-v{SOURCE_INDEX_SCHEMA_VERSION}"
            / source_snapshot_sha256
            / self.index_key
        )
        self.database_path = self.index_root / "index.sqlite"
        self.manifest_path = self.index_root / "manifest.json"
        self.verification_path = self.index_root / "verification.json"
        self._verified_database_identity: dict[str, int] | None = None

    @classmethod
    def from_manifest(
        cls,
        path: str | Path,
        *,
        validate_database: bool = True,
    ) -> "BuildingSourceIndex":
        path = Path(path)
        try:
            raw = json.loads(path.read_bytes())
            value = dict(raw)
            digest = value.pop("manifestSha256")
            source_sha256 = value["sourceSnapshotSha256"]
        except (AttributeError, OSError, TypeError, ValueError, KeyError) as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source index manifest is unavailable"
            ) from exc
        index = cls(path.parent, source_sha256)
        index.index_root = path.parent
        index.database_path = path.parent / "index.sqlite"
        index.manifest_path = path
        index.verification_path = path.parent / "verification.json"
        if value.get("indexKey") != index.index_key:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source index manifest key is invalid"
            )
        index._validate_manifest_document(value, digest)
        if validate_database:
            index.validate()
        else:
            index.validate_verified_database()
        return index

    def _validate_manifest_document(self, manifest, digest: str) -> None:
        expected_manifest_keys = set(self.identity) | {
            "indexKey",
            "databaseSha256",
            "nodeCount",
            "wayCount",
            "relationCount",
            "relationMemberCount",
        }
        if (
            set(manifest) != expected_manifest_keys
            or not _SHA256.fullmatch(str(digest))
            or hashlib.sha256(canonical_json(manifest)).hexdigest() != digest
            or any(manifest.get(key) != value for key, value in self.identity.items())
            or manifest.get("indexKey") != self.index_key
            or not _SHA256.fullmatch(str(manifest.get("databaseSha256") or ""))
            or any(
                isinstance(manifest.get(key), bool)
                or not isinstance(manifest.get(key), int)
                or manifest.get(key) < 0
                for key in (
                    "nodeCount",
                    "wayCount",
                    "relationCount",
                    "relationMemberCount",
                )
            )
        ):
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source index manifest is invalid"
            )

    def _read_validated_manifest(self) -> dict[str, Any]:
        try:
            manifest = json.loads(self.manifest_path.read_bytes())
            digest = manifest.pop("manifestSha256")
        except (AttributeError, OSError, TypeError, ValueError, KeyError) as exc:
            raise BuildingSourceIndexError("building_relation_incomplete", "source index manifest is unavailable") from exc
        self._validate_manifest_document(manifest, digest)
        return {**manifest, "manifestSha256": digest}

    def _database_file_identity(self) -> dict[str, int]:
        try:
            value = os.stat(self.database_path, follow_symlinks=False)
        except OSError as exc:
            raise BuildingSourceIndexError("building_relation_incomplete", "source index database is unavailable") from exc
        if not stat.S_ISREG(value.st_mode) or value.st_nlink != 1:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source index database file identity is invalid"
            )
        return {
            "device": value.st_dev,
            "inode": value.st_ino,
            "mode": value.st_mode,
            "ownerUserId": value.st_uid,
            "ownerGroupId": value.st_gid,
            "size": value.st_size,
            "modifiedTimeNs": value.st_mtime_ns,
            "changedTimeNs": value.st_ctime_ns,
        }

    def _validate_database_sha256(self, manifest: dict[str, Any]) -> dict[str, int]:
        identity_before = self._database_file_identity()
        try:
            database_sha256 = file_sha256(self.database_path)
        except OSError as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source index database is unavailable"
            ) from exc
        identity_after = self._database_file_identity()
        if identity_after != identity_before:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source index database changed during validation"
            )
        if manifest.get("databaseSha256") != database_sha256:
            raise BuildingSourceIndexError("building_relation_incomplete", "source index identity is invalid")
        return identity_after

    def validate_database_identity(self) -> dict[str, Any]:
        """Bind the exact published database bytes without a semantic rescan."""

        manifest = self._read_validated_manifest()
        self._verified_database_identity = self._validate_database_sha256(manifest)
        return manifest

    def validate(self) -> dict[str, Any]:
        manifest = self._read_validated_manifest()
        verified_identity = self._validate_database_sha256(manifest)
        try:
            connection = sqlite3.connect(
                f"file:{self.database_path}?mode=ro&immutable=1", uri=True
            )
            metadata = dict(connection.execute("SELECT key, value FROM metadata"))
            counts = verify_source_index_database(
                connection, repair_relation_bounds=False
            )
        except BuildingSourceIndexError:
            raise
        except (AttributeError, OSError, sqlite3.Error, TypeError, ValueError) as exc:
            raise BuildingSourceIndexError("building_relation_incomplete", "source index database is invalid") from exc
        finally:
            if "connection" in locals():
                connection.close()
        if self._database_file_identity() != verified_identity:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source index database changed during validation"
            )
        if any(manifest.get(key) != value for key, value in counts.items()):
            raise BuildingSourceIndexError("building_relation_incomplete", "source index has incomplete relation members")
        expected_metadata = {
            "sourceSnapshotSha256": self.source_snapshot_sha256,
            "indexKey": self.index_key,
            "schemaVersion": str(SOURCE_INDEX_SCHEMA_VERSION),
            "algorithmVersion": str(SOURCE_INDEX_ALGORITHM_VERSION),
        }
        if metadata != expected_metadata:
            raise BuildingSourceIndexError("building_relation_incomplete", "source index metadata is invalid")
        self._verified_database_identity = verified_identity
        return manifest

    def _write_verification_receipt_locked(self, manifest: dict[str, Any]) -> None:
        identity = self._verified_database_identity
        if identity is None or self._database_file_identity() != identity:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source index database is not verified"
            )
        receipt = {
            "schemaVersion": SOURCE_INDEX_VERIFICATION_SCHEMA_VERSION,
            "creationTool": SOURCE_INDEX_VERIFICATION_TOOL,
            "indexKey": self.index_key,
            "manifestSha256": manifest["manifestSha256"],
            "databaseSha256": manifest["databaseSha256"],
            "databaseFileIdentity": identity,
        }
        receipt["verificationSha256"] = hashlib.sha256(
            canonical_json(receipt)
        ).hexdigest()
        atomic_write_json(self.verification_path, receipt)

    def validate_verified_database(self) -> dict[str, Any]:
        """Validate a prior full-byte verification receipt without rehashing SQLite."""

        manifest = self._read_validated_manifest()
        try:
            receipt = json.loads(self.verification_path.read_bytes())
            digest = receipt.pop("verificationSha256")
        except (AttributeError, OSError, TypeError, ValueError, KeyError) as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source index verification is unavailable"
            ) from exc
        expected_keys = {
            "schemaVersion",
            "creationTool",
            "indexKey",
            "manifestSha256",
            "databaseSha256",
            "databaseFileIdentity",
        }
        file_identity = receipt.get("databaseFileIdentity")
        identity_keys = {
            "device",
            "inode",
            "mode",
            "ownerUserId",
            "ownerGroupId",
            "size",
            "modifiedTimeNs",
            "changedTimeNs",
        }
        if (
            set(receipt) != expected_keys
            or not _SHA256.fullmatch(str(digest or ""))
            or hashlib.sha256(canonical_json(receipt)).hexdigest() != digest
            or receipt.get("schemaVersion") != SOURCE_INDEX_VERIFICATION_SCHEMA_VERSION
            or receipt.get("creationTool") != SOURCE_INDEX_VERIFICATION_TOOL
            or receipt.get("indexKey") != self.index_key
            or receipt.get("manifestSha256") != manifest["manifestSha256"]
            or receipt.get("databaseSha256") != manifest["databaseSha256"]
            or not isinstance(file_identity, dict)
            or set(file_identity) != identity_keys
            or any(
                isinstance(value, bool) or not isinstance(value, int) or value < 0
                for value in file_identity.values()
            )
        ):
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source index verification is invalid"
            )
        current_identity = self._database_file_identity()
        if current_identity != file_identity:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source index database changed after verification"
            )
        self._verified_database_identity = current_identity
        return manifest

    def verify_database_unchanged(self) -> None:
        if (
            self._verified_database_identity is None
            or self._database_file_identity() != self._verified_database_identity
        ):
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source index database changed after verification"
            )

    def connect_verified_database(self) -> sqlite3.Connection:
        self.verify_database_unchanged()
        try:
            connection = sqlite3.connect(
                f"file:{self.database_path}?mode=ro&immutable=1", uri=True
            )
        except sqlite3.Error as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "source index database is invalid"
            ) from exc
        try:
            self.verify_database_unchanged()
        except BuildingSourceIndexError:
            connection.close()
            raise
        return connection

    def validate_manifest_only(self) -> dict[str, Any]:
        """Compatibility alias for the verified warm-reader boundary."""

        return self.validate_verified_database()

    def build(
        self,
        *,
        nodes: Iterable[dict[str, Any]],
        ways: Iterable[dict[str, Any]],
        relations: Iterable[dict[str, Any]],
        lock_timeout_seconds: float | None = None,
    ) -> dict[str, Any]:
        try:
            self.index_root.mkdir(parents=True, exist_ok=True)
            with _CacheLock(self.index_root / ".write.lock", timeout_seconds=lock_timeout_seconds):
                existing = self._validate_or_quarantine_locked()
                if existing is not None:
                    return existing
                return self._build_locked(nodes=nodes, ways=ways, relations=relations)
        except BuildingSourceIndexError:
            raise
        except CalibrationCacheError as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "timed out waiting for source index lock"
            ) from exc
        except (OSError, sqlite3.Error, ValueError, TypeError) as exc:
            raise BuildingSourceIndexError("building_relation_incomplete", "source index build failed") from exc

    def repaired_relations(self) -> dict[str, dict[str, list[dict[str, str]]]]:
        """Relations drawn without some members, with their source members."""

        connection = self.connect_verified_database()
        try:
            return {
                key: {
                    "sourceMembers": json.loads(source_json),
                    "members": json.loads(members_json),
                }
                for key, source_json, members_json in (
                    connection.execute(
                        """
                        SELECT incomplete.relation_key, incomplete.members_json,
                               relations.members_json
                        FROM incomplete_relations incomplete
                        JOIN relations
                          ON relations.object_key = incomplete.relation_key
                        ORDER BY incomplete.relation_key
                        """
                    )
                    if _has_incomplete_relations(connection)
                    else ()
                )
            }
        except (json.JSONDecodeError, sqlite3.Error, TypeError, ValueError) as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "incomplete relation query failed"
            ) from exc
        finally:
            connection.close()
            self.verify_database_unchanged()

    def incomplete_relation_report(
        self, bounds_e7: Iterable[tuple[int, int, int, int]]
    ) -> dict[str, Any]:
        """Building relations in these bounds whose members the source lacks."""

        rectangles = tuple(bounds_e7)
        connection = self.connect_verified_database()
        try:
            rows = [
                (key, left_out)
                for key, bounds_json, left_out in (
                    connection.execute(
                        """
                        SELECT incomplete.relation_key, incomplete.bounds_e7_json,
                               relations.object_key IS NULL
                        FROM incomplete_relations incomplete
                        LEFT JOIN relations
                          ON relations.object_key = incomplete.relation_key
                        ORDER BY incomplete.relation_key
                        """
                    )
                    if _has_incomplete_relations(connection)
                    else ()
                )
                if (bounds := json.loads(bounds_json)) is not None
                and _bounds_intersect_any(bounds, rectangles)
            ]
        except (json.JSONDecodeError, sqlite3.Error, TypeError, ValueError) as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "incomplete relation query failed"
            ) from exc
        finally:
            connection.close()
            self.verify_database_unchanged()
        return {
            "relationCount": len(rows),
            "leftOutCount": sum(left_out for _, left_out in rows),
            "relationKeys": [
                key for key, _ in rows[:MAX_REPORTED_INCOMPLETE_RELATIONS]
            ],
        }

    def closure_for_bounds(
        self,
        bounds_e7: Iterable[tuple[int, int, int, int]],
        *,
        maximum_objects: int,
        calibration_cell_size_meters: int,
        calibration_halo_cells: int,
    ) -> dict[str, Any]:
        rectangles = tuple(sorted(set(bounds_e7)))
        if (
            not rectangles
            or isinstance(maximum_objects, bool)
            or not isinstance(maximum_objects, int)
            or maximum_objects <= 0
            or calibration_cell_size_meters <= 0
            or not 0 <= calibration_halo_cells <= 8
        ):
            raise BuildingSourceIndexError(
                "building_scope_policy_invalid", "building closure policy is invalid"
            )
        for rectangle in rectangles:
            if (
                len(rectangle) != 4
                or any(isinstance(value, bool) or not isinstance(value, int) for value in rectangle)
                or rectangle[2] < rectangle[0]
                or rectangle[3] < rectangle[1]
            ):
                raise BuildingSourceIndexError(
                    "building_scope_policy_invalid", "building closure bounds are invalid"
                )
        connection = self.connect_verified_database()
        try:
            spatial_clause = " OR ".join(
                """(
                    CAST(json_extract(bounds_e7_json, '$[0]') AS INTEGER) <= ?
                    AND CAST(json_extract(bounds_e7_json, '$[2]') AS INTEGER) >= ?
                    AND CAST(json_extract(bounds_e7_json, '$[1]') AS INTEGER) <= ?
                    AND CAST(json_extract(bounds_e7_json, '$[3]') AS INTEGER) >= ?
                )"""
                for _ in rectangles
            )
            spatial_parameters = tuple(
                value
                for min_lon, min_lat, max_lon, max_lat in rectangles
                for value in (max_lon, min_lon, max_lat, min_lat)
            )
            building_clause = """(
                json_extract(tags_json, '$.type') = 'building'
                OR COALESCE(json_extract(tags_json, '$.building'), '') NOT IN ('', 'no')
                OR COALESCE(json_extract(tags_json, '$."building:part"'), '') NOT IN ('', 'no')
            )"""
            seed_ways = {
                key
                for key, in connection.execute(
                    f"SELECT object_key FROM ways WHERE {building_clause} AND ({spatial_clause}) ORDER BY object_key",
                    spatial_parameters,
                )
            }
            seed_relations = {
                key
                for key, in connection.execute(
                    f"SELECT object_key FROM relations WHERE {building_clause} AND ({spatial_clause}) ORDER BY object_key",
                    spatial_parameters,
                )
            }
            required_relations = set(seed_relations)
            required_ways = set(seed_ways)
            required_nodes: set[str] = set()
            pending_objects = list(sorted(seed_ways | seed_relations))
            visited_parents: set[str] = set()
            while pending_objects:
                batch: list[str] = []
                while pending_objects and len(batch) < 400:
                    member_key = pending_objects.pop()
                    if member_key in visited_parents:
                        continue
                    visited_parents.add(member_key)
                    batch.append(member_key)
                if not batch:
                    continue
                placeholders = ",".join("?" for _ in batch)
                parent_rows = connection.execute(
                    f"""
                    SELECT relation_members.member_key,
                           relation_members.relation_key,
                           relations.tags_json
                    FROM relation_members
                    JOIN relations
                      ON relations.object_key = relation_members.relation_key
                    WHERE relation_members.member_key IN ({placeholders})
                    ORDER BY relation_members.member_key,
                             relation_members.relation_key
                    """,
                    tuple(batch),
                )
                for member_key, parent_key, tags_json in parent_rows:
                    if not _eligible_building_parent(json.loads(tags_json)):
                        continue
                    if parent_key not in required_relations:
                        required_relations.add(parent_key)
                        pending_objects.append(parent_key)

                relation_keys = [key for key in batch if key.startswith("r")]
                if relation_keys:
                    relation_placeholders = ",".join(
                        "?" for _ in relation_keys
                    )
                    relation_rows = {
                        key: members_json
                        for key, members_json in connection.execute(
                            f"""
                            SELECT object_key, members_json
                            FROM relations
                            WHERE object_key IN ({relation_placeholders})
                            ORDER BY object_key
                            """,
                            tuple(relation_keys),
                        )
                    }
                    for member_key in sorted(relation_keys):
                        members_json = relation_rows.get(member_key)
                        if members_json is None:
                            raise BuildingSourceIndexError(
                                "building_relation_incomplete",
                                f"source relation {member_key} is unavailable",
                            )
                        for member in json.loads(members_json):
                            key = member["key"]
                            if member["type"] == "r" and key not in required_relations:
                                required_relations.add(key)
                                pending_objects.append(key)
                            elif member["type"] == "w" and key not in required_ways:
                                required_ways.add(key)
                                pending_objects.append(key)
                            elif member["type"] == "n":
                                required_nodes.add(key)
                if len(required_relations) + len(required_ways) + len(required_nodes) > maximum_objects:
                    raise BuildingSourceIndexError(
                        "building_object_limit_exceeded", "building closure exceeds the job object limit"
                    )

            way_keys = sorted(required_ways)
            for offset in range(0, len(way_keys), 400):
                way_batch = way_keys[offset : offset + 400]
                placeholders = ",".join("?" for _ in way_batch)
                way_rows = {
                    key: nodes_json
                    for key, nodes_json in connection.execute(
                        f"""
                        SELECT object_key, nodes_json
                        FROM ways
                        WHERE object_key IN ({placeholders})
                        ORDER BY object_key
                        """,
                        tuple(way_batch),
                    )
                }
                for way_key in way_batch:
                    nodes_json = way_rows.get(way_key)
                    if nodes_json is None:
                        raise BuildingSourceIndexError(
                            "building_relation_incomplete",
                            f"source way {way_key} is unavailable",
                        )
                    required_nodes.update(
                        node["key"] for node in json.loads(nodes_json)
                    )
                    if len(required_relations) + len(required_ways) + len(required_nodes) > maximum_objects:
                        raise BuildingSourceIndexError(
                            "building_object_limit_exceeded", "building closure exceeds the job object limit"
                        )

            target_cells = set()
            for key in sorted(seed_ways | seed_relations):
                table = "ways" if key.startswith("w") else "relations"
                row = connection.execute(
                    f"SELECT bounds_e7_json FROM {table} WHERE object_key = ?", (key,)
                ).fetchone()
                if row is None:
                    continue
                bounds = json.loads(row[0])
                min_x = _lon_e7_to_x(bounds[0])
                min_y = _lat_e7_to_y(bounds[1])
                max_x = _lon_e7_to_x(bounds[2])
                max_y = _lat_e7_to_y(bounds[3])
                target_cells.add(
                    (
                        math.floor(((min_x + max_x) / 2) / calibration_cell_size_meters),
                        math.floor(((min_y + max_y) / 2) / calibration_cell_size_meters),
                    )
                )
            sample_cells = {
                (cell_x + dx, cell_y + dy)
                for cell_x, cell_y in target_cells
                for dx in range(-calibration_halo_cells, calibration_halo_cells + 1)
                for dy in range(-calibration_halo_cells, calibration_halo_cells + 1)
            }
            return {
                "sourceIndexKey": self.index_key,
                "sourceSnapshotSha256": self.source_snapshot_sha256,
                "candidateKeys": sorted(seed_ways | seed_relations),
                "requiredRelationKeys": sorted(required_relations),
                "requiredWayKeys": sorted(required_ways),
                "requiredNodeKeys": sorted(required_nodes),
                "calibrationTargetCells": [list(cell) for cell in sorted(target_cells)],
                "calibrationSampleCells": [list(cell) for cell in sorted(sample_cells)],
            }
        except BuildingSourceIndexError:
            raise
        except (json.JSONDecodeError, sqlite3.Error, TypeError, ValueError) as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "building closure query failed"
            ) from exc
        finally:
            connection.close()
            self.verify_database_unchanged()

    def workload_for_bounds(
        self,
        bounds_e7: Iterable[tuple[int, int, int, int]],
        *,
        maximum_objects: int,
        calibration_cell_size_meters: int,
        calibration_halo_cells: int,
    ) -> dict[str, Any]:
        """Return exact closure counters without decoding source geometry.

        The closure ID sets are still materialized because they are the
        correctness receipt used by execution.  Geometry payloads are not
        decoded; the additional counters come from indexed JSON lengths and
        tags, making this operation suitable for planner admission.
        """

        closure = self.closure_for_bounds(
            bounds_e7,
            maximum_objects=maximum_objects,
            calibration_cell_size_meters=calibration_cell_size_meters,
            calibration_halo_cells=calibration_halo_cells,
        )
        relation_keys = tuple(closure["requiredRelationKeys"])
        way_keys = tuple(closure["requiredWayKeys"])
        node_keys = tuple(closure["requiredNodeKeys"])
        connection = self.connect_verified_database()
        try:
            connection.execute(
                "CREATE TEMP TABLE workload_relation_keys(object_key TEXT PRIMARY KEY)"
            )
            connection.executemany(
                "INSERT INTO workload_relation_keys(object_key) VALUES (?)",
                ((key,) for key in relation_keys),
            )
            connection.execute(
                "CREATE TEMP TABLE workload_way_keys(object_key TEXT PRIMARY KEY)"
            )
            connection.executemany(
                "INSERT INTO workload_way_keys(object_key) VALUES (?)",
                ((key,) for key in way_keys),
            )
            relation_members = 0
            if relation_keys:
                relation_members = int(
                    connection.execute(
                        """
                        SELECT COUNT(*)
                        FROM relation_members members
                        JOIN workload_relation_keys selected
                          ON selected.object_key = members.relation_key
                        """
                    ).fetchone()[0]
                )
            way_node_references = 0
            vertex_count = 0
            part_count = 0
            outline_count = 0
            if way_keys:
                rows = connection.execute(
                    """
                    SELECT ways.tags_json, ways.nodes_json
                    FROM ways
                    JOIN workload_way_keys selected
                      ON selected.object_key = ways.object_key
                    ORDER BY ways.object_key
                    """
                )
                for tags_json, nodes_json in rows:
                    tags = json.loads(tags_json)
                    nodes = json.loads(nodes_json)
                    references = len(nodes)
                    way_node_references += references
                    vertex_count += references
                    if tags.get("building:part") not in (None, "", "no"):
                        part_count += 1
                    elif _building_tags(tags):
                        outline_count += 1
            closure_body = {
                "schemaVersion": SOURCE_INDEX_SCHEMA_VERSION,
                "sourceIndexKey": self.index_key,
                "sourceSnapshotSha256": self.source_snapshot_sha256,
                "candidateKeys": closure["candidateKeys"],
                "requiredRelationKeys": relation_keys,
                "requiredWayKeys": way_keys,
                "requiredNodeKeys": node_keys,
            }
            closure_plan_sha256 = hashlib.sha256(
                canonical_json(closure_body)
            ).hexdigest()
            return {
                **closure,
                "closurePlanSha256": closure_plan_sha256,
                "relationCount": len(relation_keys),
                "wayCount": len(way_keys),
                "nodeCount": len(node_keys),
                "totalObjectCount": len(relation_keys) + len(way_keys) + len(node_keys),
                "storedRelationMemberCount": relation_members,
                "wayNodeReferenceCount": way_node_references,
                "vertexCount": vertex_count,
                "candidateOutlineCount": outline_count,
                "candidatePartCount": part_count,
                "ringCount": None,
                "holeCount": None,
            }
        except (json.JSONDecodeError, sqlite3.Error, TypeError, ValueError) as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "building workload query failed"
            ) from exc
        finally:
            connection.close()
            self.verify_database_unchanged()

    def build_with_scanner(self, scanner, *, lock_timeout_seconds: float | None = None):
        """Run the expensive source scan once, while holding the artifact lock."""
        try:
            self.index_root.mkdir(parents=True, exist_ok=True)
            with _CacheLock(self.index_root / ".write.lock", timeout_seconds=lock_timeout_seconds):
                self._cleanup_unpublished_scans_locked()
                existing = self._validate_or_quarantine_locked(
                    validate_database=False
                )
                if existing is not None:
                    return existing
                descriptor, temporary_name = tempfile.mkstemp(
                    prefix=".scan.", suffix=".sqlite", dir=self.index_root
                )
                os.close(descriptor)
                temporary = Path(temporary_name)
                temporary.unlink()
                try:
                    scanner(temporary)
                    return self._finalize_database_locked(temporary)
                finally:
                    temporary.unlink(missing_ok=True)
        except BuildingSourceIndexError:
            raise
        except CalibrationCacheError as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", "timed out waiting for source index lock"
            ) from exc
        except RuntimeError as exc:
            code = (
                "building_source_snapshot_changed"
                if str(exc).startswith("building_source_snapshot_changed")
                else "building_relation_incomplete"
            )
            raise BuildingSourceIndexError(code, str(exc)) from exc
        except (OSError, sqlite3.Error, ValueError, TypeError) as exc:
            raise BuildingSourceIndexError("building_relation_incomplete", "source index build failed") from exc

    def validate_ready(self, *, lock_timeout_seconds: float | None = None) -> dict[str, Any]:
        """Accept only an existing sealed index, without starting a source scan."""
        self.index_root.mkdir(parents=True, exist_ok=True)
        with _CacheLock(self.index_root / ".write.lock", timeout_seconds=lock_timeout_seconds):
            try:
                return self.validate_verified_database()
            except BuildingSourceIndexError:
                # A restored database has a new inode. Rehash and validate it
                # once, then bind subsequent lookups to this local file.
                manifest = self.validate()
                self._write_verification_receipt_locked(manifest)
                return manifest

    def cleanup_unpublished_scans(
        self, *, lock_timeout_seconds: float | None = None
    ) -> None:
        """Delete scan work products that were never atomically published."""
        try:
            self.index_root.mkdir(parents=True, exist_ok=True)
            with _CacheLock(
                self.index_root / ".write.lock",
                timeout_seconds=lock_timeout_seconds,
            ):
                self._cleanup_unpublished_scans_locked()
        except CalibrationCacheError as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete",
                "timed out waiting for source index cleanup lock",
            ) from exc
        except OSError as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete",
                "source index cleanup failed",
            ) from exc

    def _cleanup_unpublished_scans_locked(self) -> None:
        for path in self.index_root.glob(".scan.*"):
            if path.is_file() or path.is_symlink():
                path.unlink(missing_ok=True)

    def _validate_or_quarantine_locked(self, *, validate_database: bool = True):
        artifacts = (self.database_path, self.manifest_path)
        if not any(path.exists() for path in artifacts):
            return None
        if all(path.is_file() for path in artifacts):
            try:
                if validate_database:
                    manifest = self.validate()
                else:
                    try:
                        manifest = self.validate_verified_database()
                    except BuildingSourceIndexError:
                        manifest = self.validate_database_identity()
                self._write_verification_receipt_locked(manifest)
                return manifest
            except BuildingSourceIndexError:
                pass
        quarantine_id = uuid.uuid4().hex
        for path in (*artifacts, self.verification_path):
            if path.exists():
                os.replace(path, path.with_name(f"{path.name}.corrupt-{quarantine_id}"))
        return None

    def _build_locked(self, *, nodes, ways, relations):
        normalized_nodes = sorted((_normalize_node(value) for value in nodes), key=lambda value: value["objectKey"])
        normalized_ways = sorted((_normalize_way(value) for value in ways), key=lambda value: value["objectKey"])
        normalized_relations = sorted((_normalize_relation(value) for value in relations), key=lambda value: value["objectKey"])
        _require_unique(normalized_nodes)
        _require_unique(normalized_ways)
        _require_unique(normalized_relations)
        node_by_key = {value["objectKey"]: value for value in normalized_nodes}
        node_keys = set(node_by_key)
        way_keys = {value["objectKey"] for value in normalized_ways}
        relation_keys = {value["objectKey"] for value in normalized_relations}
        for way in normalized_ways:
            if any(node["key"] not in node_keys for node in way["nodes"]):
                raise BuildingSourceIndexError("building_relation_incomplete", f"source way {way['objectKey']} has a missing node")
            if any(
                (node["lonE7"], node["latE7"])
                != (node_by_key[node["key"]]["lonE7"], node_by_key[node["key"]]["latE7"])
                for node in way["nodes"]
            ):
                raise BuildingSourceIndexError(
                    "building_relation_incomplete",
                    f"source way {way['objectKey']} has inconsistent node geometry",
                )
        for relation in normalized_relations:
            for member in relation["members"]:
                available = {"n": node_keys, "w": way_keys, "r": relation_keys}[member["type"]]
                if member["key"] not in available:
                    raise BuildingSourceIndexError("building_relation_incomplete", f"source relation {relation['objectKey']} has a missing member")
        bounds_by_key = {
            **{value["objectKey"]: [value["lonE7"], value["latE7"], value["lonE7"], value["latE7"]] for value in normalized_nodes},
            **{value["objectKey"]: value["boundsE7"] for value in normalized_ways},
        }
        unresolved = {
            value["objectKey"]: value for value in normalized_relations
        }
        for _depth in range(SOURCE_INDEX_MAX_RELATION_DEPTH + 1):
            resolved = []
            for key, relation in unresolved.items():
                if not relation["members"]:
                    raise BuildingSourceIndexError(
                        "building_relation_incomplete",
                        f"source relation {key} has no geometry members",
                    )
                if all(member["key"] in bounds_by_key for member in relation["members"]):
                    member_bounds = [
                        bounds_by_key[member["key"]] for member in relation["members"]
                    ]
                    bounds = [
                        min(value[0] for value in member_bounds),
                        min(value[1] for value in member_bounds),
                        max(value[2] for value in member_bounds),
                        max(value[3] for value in member_bounds),
                    ]
                    relation["boundsE7"] = bounds
                    bounds_by_key[key] = bounds
                    resolved.append(key)
            for key in resolved:
                del unresolved[key]
            if not unresolved:
                break
            if not resolved:
                raise BuildingSourceIndexError(
                    "building_relation_incomplete",
                    "source relation membership contains a cycle or unresolved geometry",
                )
        if unresolved:
            raise BuildingSourceIndexError(
                "building_relation_incomplete",
                f"source relation nesting exceeds {SOURCE_INDEX_MAX_RELATION_DEPTH}",
            )

        descriptor, temporary_name = tempfile.mkstemp(prefix=".index.", suffix=".sqlite", dir=self.index_root)
        os.close(descriptor)
        temporary = Path(temporary_name)
        connection = None
        try:
            connection = sqlite3.connect(temporary)
            initialize_source_index_database(connection)
            connection.executemany(
                "INSERT INTO metadata(key, value) VALUES (?, ?)",
                sorted({
                    "sourceSnapshotSha256": self.source_snapshot_sha256,
                    "indexKey": self.index_key,
                    "schemaVersion": str(SOURCE_INDEX_SCHEMA_VERSION),
                    "algorithmVersion": str(SOURCE_INDEX_ALGORITHM_VERSION),
                }.items()),
            )
            connection.executemany(
                "INSERT INTO nodes VALUES (?, ?, ?)",
                ((value["objectKey"], value["lonE7"], value["latE7"]) for value in normalized_nodes),
            )
            connection.executemany(
                "INSERT INTO ways VALUES (?, ?, ?, ?)",
                ((value["objectKey"], _text(value["tags"]), _text(value["nodes"]), _text(value["boundsE7"])) for value in normalized_ways),
            )
            connection.executemany(
                "INSERT INTO relations VALUES (?, ?, ?, ?)",
                ((value["objectKey"], _text(value["tags"]), _text(value["members"]), _text(value["boundsE7"])) for value in normalized_relations),
            )
            connection.executemany(
                "INSERT INTO relation_members VALUES (?, ?, ?, ?, ?)",
                (
                    (relation["objectKey"], index, member["type"], member["key"], member["role"])
                    for relation in normalized_relations
                    for index, member in enumerate(relation["members"])
                ),
            )
            connection.commit()
            connection.close()
            connection = None
            return self._finalize_database_locked(temporary)
        finally:
            if connection is not None:
                connection.close()
            temporary.unlink(missing_ok=True)

    def _finalize_database_locked(self, temporary: Path) -> dict[str, Any]:
        connection = sqlite3.connect(temporary)
        try:
            counts = verify_source_index_database(connection, repair_relation_bounds=True)
            connection.executemany(
                "INSERT OR REPLACE INTO metadata(key, value) VALUES (?, ?)",
                sorted(
                    {
                        "sourceSnapshotSha256": self.source_snapshot_sha256,
                        "indexKey": self.index_key,
                        "schemaVersion": str(SOURCE_INDEX_SCHEMA_VERSION),
                        "algorithmVersion": str(SOURCE_INDEX_ALGORITHM_VERSION),
                    }.items()
                ),
            )
            connection.commit()
            connection.execute("VACUUM")
        finally:
            connection.close()
        with temporary.open("rb") as source:
            os.fsync(source.fileno())
        os.replace(temporary, self.database_path)
        directory = os.open(self.index_root, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
        manifest = {
            **self.identity,
            "indexKey": self.index_key,
            "databaseSha256": file_sha256(self.database_path),
            **counts,
        }
        manifest["manifestSha256"] = hashlib.sha256(canonical_json(manifest)).hexdigest()
        atomic_write_json(self.manifest_path, manifest)
        validated = self.validate()
        self._write_verification_receipt_locked(validated)
        return validated


def _normalize_node(value):
    result = {"objectKey": str(value["objectKey"]), "lonE7": value["lonE7"], "latE7": value["latE7"]}
    if (
        not re.fullmatch(r"n[0-9]+", result["objectKey"])
        or any(
            isinstance(result[key], bool) or not isinstance(result[key], int)
            for key in ("lonE7", "latE7")
        )
        or not -1_800_000_000 <= result["lonE7"] <= 1_800_000_000
        or not -850_511_288 <= result["latE7"] <= 850_511_288
    ):
        raise ValueError("source node is invalid")
    return result


def _normalize_way(value):
    key = str(value["objectKey"])
    nodes = [{"key": str(node["key"]), "lonE7": node["lonE7"], "latE7": node["latE7"]} for node in value["nodes"]]
    if (
        not re.fullmatch(r"w[0-9]+", key)
        or len(nodes) < 2
        or any(not re.fullmatch(r"n[0-9]+", node["key"]) for node in nodes)
        or any(
            isinstance(node[axis], bool) or not isinstance(node[axis], int)
            for node in nodes
            for axis in ("lonE7", "latE7")
        )
        or any(
            not -1_800_000_000 <= node["lonE7"] <= 1_800_000_000
            or not -850_511_288 <= node["latE7"] <= 850_511_288
            for node in nodes
        )
    ):
        raise ValueError("source way is invalid")
    bounds = [min(node[axis] for node in nodes) for axis in ("lonE7", "latE7")] + [max(node[axis] for node in nodes) for axis in ("lonE7", "latE7")]
    return {"objectKey": key, "tags": dict(sorted(value.get("tags", {}).items())), "nodes": nodes, "boundsE7": bounds}


def _normalize_relation(value):
    key = str(value["objectKey"])
    members = [{"type": member["type"], "key": str(member["key"]), "role": str(member.get("role", ""))} for member in value["members"]]
    if not re.fullmatch(r"r[0-9]+", key) or any(
        member["type"] not in {"n", "w", "r"}
        or not _OBJECT_KEY.fullmatch(member["key"])
        or not member["key"].startswith(member["type"])
        for member in members
    ):
        raise ValueError("source relation is invalid")
    return {"objectKey": key, "tags": dict(sorted(value.get("tags", {}).items())), "members": members}


def initialize_source_index_database(connection: sqlite3.Connection) -> None:
    connection.executescript(
        """
        PRAGMA journal_mode=DELETE;
        PRAGMA synchronous=FULL;
        CREATE TABLE metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE nodes (
            object_key TEXT PRIMARY KEY,
            lon_e7 INTEGER NOT NULL,
            lat_e7 INTEGER NOT NULL
        );
        CREATE TABLE ways (
            object_key TEXT PRIMARY KEY,
            tags_json TEXT NOT NULL,
            nodes_json TEXT NOT NULL,
            bounds_e7_json TEXT NOT NULL
        );
        CREATE TABLE relations (
            object_key TEXT PRIMARY KEY,
            tags_json TEXT NOT NULL,
            members_json TEXT NOT NULL,
            bounds_e7_json TEXT NOT NULL
        );
        CREATE TABLE relation_members (
            relation_key TEXT NOT NULL,
            member_index INTEGER NOT NULL,
            member_type TEXT NOT NULL,
            member_key TEXT NOT NULL,
            role TEXT NOT NULL,
            PRIMARY KEY (relation_key, member_index)
        );
        CREATE INDEX relation_member_lookup
            ON relation_members(member_type, member_key);
        CREATE INDEX way_min_lon_lookup
            ON ways(CAST(json_extract(bounds_e7_json, '$[0]') AS INTEGER));
        CREATE INDEX way_max_lon_lookup
            ON ways(CAST(json_extract(bounds_e7_json, '$[2]') AS INTEGER));
        CREATE INDEX relation_min_lon_lookup
            ON relations(CAST(json_extract(bounds_e7_json, '$[0]') AS INTEGER));
        CREATE INDEX relation_max_lon_lookup
            ON relations(CAST(json_extract(bounds_e7_json, '$[2]') AS INTEGER));
        """
    )


def _has_incomplete_relations(connection: sqlite3.Connection) -> bool:
    return (
        connection.execute(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
            (_INCOMPLETE_RELATIONS_TABLE,),
        ).fetchone()
        is not None
    )


def set_aside_incomplete_relations(
    connection: sqlite3.Connection,
    source_contains: Callable[[set[str]], set[str]],
) -> None:
    """Reduce relations the source holds only in part to what may be drawn.

    ``source_contains`` reads the source again, independently of the scan, and
    returns which of the given object keys it does hold. Any such key was lost
    by the scan, which stays an error.
    """

    absent = connection.execute(
        """
        SELECT member.member_key, MIN(member.relation_key)
        FROM relation_members member
        WHERE NOT EXISTS (SELECT 1 FROM nodes WHERE object_key = member.member_key)
          AND NOT EXISTS (SELECT 1 FROM ways WHERE object_key = member.member_key)
          AND NOT EXISTS (SELECT 1 FROM relations WHERE object_key = member.member_key)
        GROUP BY member.member_key
        ORDER BY member.member_key
        """
    ).fetchall()
    if not absent:
        return
    missing = {key for key, _ in absent}
    lost = source_contains(set(missing))
    for key, relation_key in absent:
        if key in lost:
            raise BuildingSourceIndexError(
                "building_relation_incomplete",
                f"source relation {relation_key} member {key} is in the source "
                "but was not indexed",
            )

    connection.execute(
        """
        CREATE TABLE incomplete_relations (
            relation_key TEXT PRIMARY KEY,
            tags_json TEXT NOT NULL,
            members_json TEXT NOT NULL,
            missing_json TEXT NOT NULL,
            bounds_e7_json TEXT NOT NULL
        )
        """
    )
    # A relation that is left out is missing for the relations around it.
    unavailable = set(missing)
    parents_of = """
        SELECT relation_key FROM relation_members
        WHERE member_type = substr(?1, 1, 1) AND member_key = ?1
        UNION
        SELECT relation_key FROM incomplete_relations, json_each(members_json)
        WHERE json_extract(json_each.value, '$.key') = ?1
    """
    pending = [
        key
        for member_key in sorted(missing)
        for key, in connection.execute(parents_of, (member_key,))
    ]
    while pending:
        relation_key = pending.pop()
        if relation_key in unavailable:
            continue
        connection.execute(
            """
            INSERT OR IGNORE INTO incomplete_relations
            SELECT object_key, tags_json, members_json, '[]', 'null'
            FROM relations WHERE object_key = ?
            """,
            (relation_key,),
        )
        tags, members = (
            json.loads(value)
            for value in connection.execute(
                "SELECT tags_json, members_json FROM incomplete_relations "
                "WHERE relation_key = ?",
                (relation_key,),
            ).fetchone()
        )
        kept = drawable_members(
            tags, members, unavailable, _member_way_ends(connection, members)
        )
        connection.execute(
            "DELETE FROM relation_members WHERE relation_key = ?", (relation_key,)
        )
        if kept is None:
            connection.execute(
                "DELETE FROM relations WHERE object_key = ?", (relation_key,)
            )
            unavailable.add(relation_key)
            pending.extend(
                key
                for key, in connection.execute(parents_of, (relation_key,))
            )
            continue
        connection.execute(
            "UPDATE relations SET members_json = ? WHERE object_key = ?",
            (_text(kept), relation_key),
        )
        connection.executemany(
            "INSERT INTO relation_members VALUES (?, ?, ?, ?, ?)",
            (
                (relation_key, index, member["type"], member["key"], member["role"])
                for index, member in enumerate(kept)
            ),
        )
    # Only now is every relation that is left out known.
    for relation_key, members_json in connection.execute(
        "SELECT relation_key, members_json FROM incomplete_relations"
    ).fetchall():
        listed = {member["key"] for member in json.loads(members_json)}
        connection.execute(
            "UPDATE incomplete_relations SET missing_json = ? WHERE relation_key = ?",
            (_text(sorted(listed & unavailable)), relation_key),
        )


def _member_way_ends(
    connection: sqlite3.Connection, members: Iterable[dict[str, str]]
) -> dict[str, tuple[str, str]]:
    ends = {}
    for key in {member["key"] for member in members if member["type"] == "w"}:
        row = connection.execute(
            "SELECT nodes_json FROM ways WHERE object_key = ?", (key,)
        ).fetchone()
        if row is not None:
            nodes = json.loads(row[0])
            ends[key] = (nodes[0]["key"], nodes[-1]["key"])
    return ends


def _verify_incomplete_relations(
    connection: sqlite3.Connection, *, repair_bounds: bool
) -> None:
    """Prove that each incomplete relation was reduced by the shared rule only."""

    rows = connection.execute(
        "SELECT relation_key, tags_json, members_json, missing_json, bounds_e7_json "
        "FROM incomplete_relations ORDER BY relation_key"
    ).fetchall()
    if not rows:
        raise BuildingSourceIndexError(
            "building_relation_incomplete", "source index database schema is invalid"
        )
    for relation_key, tags_json, members_json, missing_json, bounds_json in rows:
        try:
            normalized = _normalize_relation(
                {
                    "objectKey": relation_key,
                    "tags": json.loads(tags_json),
                    "members": json.loads(members_json),
                }
            )
            missing = json.loads(missing_json)
            bounds = json.loads(bounds_json)
        except (KeyError, TypeError, ValueError, json.JSONDecodeError) as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete",
                f"incomplete source relation {relation_key} is invalid",
            ) from exc
        members = normalized["members"]
        absent = sorted(
            {
                member["key"]
                for member in members
                if connection.execute(
                    f"SELECT 1 FROM {_MEMBER_TABLES[member['type']]} "
                    "WHERE object_key = ?",
                    (member["key"],),
                ).fetchone()
                is None
            }
        )
        kept = (
            drawable_members(
                normalized["tags"],
                members,
                set(absent),
                _member_way_ends(connection, members),
            )
            if absent
            else None
        )
        stored = connection.execute(
            "SELECT tags_json, members_json FROM relations WHERE object_key = ?",
            (relation_key,),
        ).fetchone()
        if (
            _text(normalized["tags"]) != tags_json
            or _text(members) != members_json
            or not absent
            or missing != absent
            or stored != (None if kept is None else (tags_json, _text(kept)))
        ):
            raise BuildingSourceIndexError(
                "building_relation_incomplete",
                f"incomplete source relation {relation_key} is invalid",
            )
        # Where the relation is, from whatever the source still has of it.
        member_bounds = [
            row
            for member in members
            if (
                row := connection.execute(
                    "SELECT min_lon_e7, min_lat_e7, max_lon_e7, max_lat_e7 "
                    "FROM resolved_bounds WHERE object_key = ?",
                    (member["key"],),
                ).fetchone()
            )
        ]
        computed = (
            [
                min(value[0] for value in member_bounds),
                min(value[1] for value in member_bounds),
                max(value[2] for value in member_bounds),
                max(value[3] for value in member_bounds),
            ]
            if member_bounds
            else None
        )
        if repair_bounds:
            connection.execute(
                "UPDATE incomplete_relations SET bounds_e7_json = ? "
                "WHERE relation_key = ?",
                (_text(computed), relation_key),
            )
        elif bounds != computed:
            raise BuildingSourceIndexError(
                "building_relation_incomplete",
                f"incomplete source relation {relation_key} bounds are invalid",
            )


def verify_source_index_database(
    connection: sqlite3.Connection,
    *,
    repair_relation_bounds: bool,
) -> dict[str, int]:
    tables = {
        row[0]
        for row in connection.execute(
            "SELECT name FROM sqlite_master WHERE type = 'table'"
        )
    }
    has_incomplete_relations = _INCOMPLETE_RELATIONS_TABLE in tables
    if tables - {_INCOMPLETE_RELATIONS_TABLE} != _SOURCE_INDEX_TABLES:
        raise BuildingSourceIndexError(
            "building_relation_incomplete", "source index database schema is invalid"
        )
    indexes = {
        row[0]
        for row in connection.execute(
            "SELECT name FROM sqlite_master WHERE type = 'index'"
        )
    }
    if not {
        "relation_member_lookup",
        "way_min_lon_lookup",
        "way_max_lon_lookup",
        "relation_min_lon_lookup",
        "relation_max_lon_lookup",
    }.issubset(indexes):
        raise BuildingSourceIndexError(
            "building_relation_incomplete", "source index lookup schema is invalid"
        )
    quick_check = connection.execute("PRAGMA quick_check").fetchone()[0]
    if quick_check != "ok":
        raise BuildingSourceIndexError(
            "building_relation_incomplete", "source index database integrity check failed"
        )
    invalid_node = connection.execute(
        """
        SELECT 1 FROM nodes
        WHERE object_key NOT GLOB 'n[0-9]*'
           OR length(object_key) < 2
           OR substr(object_key, 2) GLOB '*[^0-9]*'
           OR lon_e7 < -1800000000 OR lon_e7 > 1800000000
           OR lat_e7 < -850511288 OR lat_e7 > 850511288
        LIMIT 1
        """
    ).fetchone()
    if invalid_node:
        raise BuildingSourceIndexError(
            "building_relation_incomplete", "source index contains an invalid node"
        )

    connection.execute("DROP TABLE IF EXISTS temp.resolved_bounds")
    connection.execute(
        """
        CREATE TEMP TABLE resolved_bounds (
            object_key TEXT PRIMARY KEY,
            min_lon_e7 INTEGER NOT NULL,
            min_lat_e7 INTEGER NOT NULL,
            max_lon_e7 INTEGER NOT NULL,
            max_lat_e7 INTEGER NOT NULL
        )
        """
    )
    connection.execute(
        """
        INSERT INTO resolved_bounds
        SELECT object_key, lon_e7, lat_e7, lon_e7, lat_e7 FROM nodes
        """
    )
    for object_key, tags_json, nodes_json, stored_bounds_json in connection.execute(
        "SELECT object_key, tags_json, nodes_json, bounds_e7_json FROM ways ORDER BY object_key"
    ):
        try:
            normalized = _normalize_way(
                {
                    "objectKey": object_key,
                    "tags": json.loads(tags_json),
                    "nodes": json.loads(nodes_json),
                }
            )
            stored_bounds = json.loads(stored_bounds_json)
        except (KeyError, TypeError, ValueError, json.JSONDecodeError) as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", f"source way {object_key} is invalid"
            ) from exc
        if (
            _text(normalized["tags"]) != tags_json
            or _text(normalized["nodes"]) != nodes_json
            or stored_bounds != normalized["boundsE7"]
        ):
            raise BuildingSourceIndexError(
                "building_relation_incomplete", f"source way {object_key} bounds are invalid"
            )
        connection.execute(
            "INSERT INTO resolved_bounds VALUES (?, ?, ?, ?, ?)",
            (object_key, *normalized["boundsE7"]),
        )
    inconsistent_way_node = connection.execute(
        """
        SELECT way.object_key
        FROM ways way, json_each(way.nodes_json) embedded
        LEFT JOIN nodes node
          ON node.object_key = json_extract(embedded.value, '$.key')
        WHERE node.object_key IS NULL
           OR node.lon_e7 != json_extract(embedded.value, '$.lonE7')
           OR node.lat_e7 != json_extract(embedded.value, '$.latE7')
        LIMIT 1
        """
    ).fetchone()
    if inconsistent_way_node:
        raise BuildingSourceIndexError(
            "building_relation_incomplete",
            f"source way {inconsistent_way_node[0]} has inconsistent node geometry",
        )

    relation_count = connection.execute("SELECT COUNT(*) FROM relations").fetchone()[0]
    orphan_member = connection.execute(
        """
        SELECT member.relation_key
        FROM relation_members member
        LEFT JOIN relations relation ON relation.object_key = member.relation_key
        WHERE relation.object_key IS NULL
        LIMIT 1
        """
    ).fetchone()
    if orphan_member:
        raise BuildingSourceIndexError(
            "building_relation_incomplete", "source index contains an orphan relation member"
        )
    for relation_key, tags_json, members_json in connection.execute(
        "SELECT object_key, tags_json, members_json FROM relations ORDER BY object_key"
    ):
        try:
            normalized = _normalize_relation(
                {
                    "objectKey": relation_key,
                    "tags": json.loads(tags_json),
                    "members": json.loads(members_json),
                }
            )
        except (KeyError, TypeError, ValueError, json.JSONDecodeError) as exc:
            raise BuildingSourceIndexError(
                "building_relation_incomplete", f"source relation {relation_key} is invalid"
            ) from exc
        indexed_members = [
            {"type": member_type, "key": member_key, "role": role}
            for member_type, member_key, role in connection.execute(
                """
                SELECT member_type, member_key, role
                FROM relation_members
                WHERE relation_key = ?
                ORDER BY member_index
                """,
                (relation_key,),
            )
        ]
        if (
            _text(normalized["tags"]) != tags_json
            or _text(normalized["members"]) != members_json
            or normalized["members"] != indexed_members
            or not normalized["members"]
        ):
            raise BuildingSourceIndexError(
                "building_relation_incomplete",
                f"source relation {relation_key} membership is invalid",
            )

    for _depth in range(SOURCE_INDEX_MAX_RELATION_DEPTH + 1):
        before = connection.total_changes
        connection.execute(
            """
            INSERT OR IGNORE INTO resolved_bounds
            SELECT relation.object_key,
                   MIN(member_bounds.min_lon_e7),
                   MIN(member_bounds.min_lat_e7),
                   MAX(member_bounds.max_lon_e7),
                   MAX(member_bounds.max_lat_e7)
            FROM relations relation
            JOIN relation_members member ON member.relation_key = relation.object_key
            JOIN resolved_bounds member_bounds ON member_bounds.object_key = member.member_key
            WHERE NOT EXISTS (
                SELECT 1
                FROM relation_members required
                LEFT JOIN resolved_bounds available
                    ON available.object_key = required.member_key
                WHERE required.relation_key = relation.object_key
                  AND available.object_key IS NULL
            )
            GROUP BY relation.object_key
            """
        )
        if connection.total_changes == before:
            break
    resolved_relations = connection.execute(
        """
        SELECT COUNT(*)
        FROM relations relation
        JOIN resolved_bounds bounds ON bounds.object_key = relation.object_key
        """
    ).fetchone()[0]
    if resolved_relations != relation_count:
        raise BuildingSourceIndexError(
            "building_relation_incomplete",
            f"source relation closure is cyclic, incomplete, or deeper than {SOURCE_INDEX_MAX_RELATION_DEPTH}",
        )
    relation_bounds = connection.execute(
        """
        SELECT relation.object_key, relation.bounds_e7_json,
               bounds.min_lon_e7, bounds.min_lat_e7,
               bounds.max_lon_e7, bounds.max_lat_e7
        FROM relations relation
        JOIN resolved_bounds bounds ON bounds.object_key = relation.object_key
        ORDER BY relation.object_key
        """
    ).fetchall()
    for relation_key, stored_json, *computed in relation_bounds:
        if repair_relation_bounds:
            connection.execute(
                "UPDATE relations SET bounds_e7_json = ? WHERE object_key = ?",
                (_text(computed), relation_key),
            )
        else:
            try:
                stored = json.loads(stored_json)
            except (TypeError, ValueError) as exc:
                raise BuildingSourceIndexError(
                    "building_relation_incomplete",
                    f"source relation {relation_key} bounds are invalid",
                ) from exc
            if stored != computed:
                raise BuildingSourceIndexError(
                    "building_relation_incomplete",
                    f"source relation {relation_key} bounds are invalid",
                )
    if has_incomplete_relations:
        _verify_incomplete_relations(
            connection, repair_bounds=repair_relation_bounds
        )

    return {
        "nodeCount": connection.execute("SELECT COUNT(*) FROM nodes").fetchone()[0],
        "wayCount": connection.execute("SELECT COUNT(*) FROM ways").fetchone()[0],
        "relationCount": relation_count,
        "relationMemberCount": connection.execute(
            "SELECT COUNT(*) FROM relation_members"
        ).fetchone()[0],
    }


def _require_unique(values):
    keys = [value["objectKey"] for value in values]
    if len(keys) != len(set(keys)):
        raise ValueError("source index contains duplicate object identities")


def _text(value) -> str:
    return canonical_json(value).decode()


def file_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()
