from __future__ import annotations

import hashlib
import json
import math
import re
from dataclasses import dataclass
from typing import Any

from .map_labels import renderer_format_version
from .map_buildings import BUILDING_PROFILE_VERSION, BUILDING_RENDERER_FORMAT_VERSION
from .topography_artifacts import TOPOGRAPHY_RENDERER_FORMAT_VERSION
from .topography_reuse import valid_input_identity
from .map_pois import request_has_contours
from .models import Bounds, GeometryMode, MapJob
from .preview import render_boundary_preview


MAP_BLOCK_SIZE_METERS = 1 << 12
MAP_FOLDER_BLOCKS = 1 << 4
# Version 5 separates durable-contract packs (signed compatibility marker)
# from earlier packs, so exact reuse never answers with an unmarked pack.
MAP_REUSE_SCHEMA_VERSION = 5
EARTH_RADIUS_METERS = 6_378_137
WEB_MERCATOR_LIMIT_METERS = math.pi * EARTH_RADIUS_METERS
_SHA256_RE = re.compile(r"[0-9a-f]{64}")
_IMAGE_DIGEST_RE = re.compile(r"sha256:[0-9a-f]{64}")
_BLOCK_PATH_RE = re.compile(
    r"VECTMAP/[^/]+/(?P<folder>[+-]\d{3,}[+-]\d{3,})/"
    r"(?P<block_x>\d{1,2})_(?P<block_y>\d{1,2})\.(?P<extension>fmb|fmp|fmd)"
)


def _legacy_building_identity() -> dict[str, Any]:
    body = {
        "schemaVersion": 1,
        "mode": "legacy_cell_expanded_request_calibration",
        "buildingProfileVersion": BUILDING_PROFILE_VERSION,
    }
    return {**body, "identitySha256": _document_sha256(body)}


@dataclass(frozen=True)
class MapReuseKeys:
    exact: str
    compatibility: str


@dataclass(frozen=True, order=True)
class MapBlock:
    x: int
    y: int

    @property
    def folder_x(self) -> int:
        return self.x >> 4

    @property
    def folder_y(self) -> int:
        return self.y >> 4

    @property
    def local_x(self) -> int:
        return self.x & (MAP_FOLDER_BLOCKS - 1)

    @property
    def local_y(self) -> int:
        return self.y & (MAP_FOLDER_BLOCKS - 1)

    @property
    def folder_name(self) -> str:
        return f"{self.folder_x:+04d}{self.folder_y:+04d}"

    @property
    def filename_stem(self) -> str:
        return f"{self.local_x}_{self.local_y}"


class SubsetReuseUnavailable(RuntimeError):
    """The candidate cannot be safely reused; the caller should build normally."""


def reuse_keys(
    job: MapJob,
    *,
    producer_build_sha256: str | None,
    producer_image_digest: str | None,
    source_snapshot_sha256: str | None = None,
    building_preprocessing_identity: dict[str, Any] | None = None,
    preview_sha256: str | None = None,
    topography_input_identity: dict[str, Any] | None = None,
) -> MapReuseKeys | None:
    """Return fail-closed cache identities for an immutable worker build."""
    format_version = renderer_format_version(job.request)
    if request_has_contours(job.request) and not valid_input_identity(topography_input_identity):
        return None
    if not _SHA256_RE.fullmatch(producer_build_sha256 or ""):
        return None
    if not _IMAGE_DIGEST_RE.fullmatch(producer_image_digest or ""):
        return None
    declared_checksum = job.source_region.checksum
    if declared_checksum is not None and not _SHA256_RE.fullmatch(declared_checksum):
        return None
    if (
        declared_checksum is not None
        and source_snapshot_sha256 is not None
        and source_snapshot_sha256 != declared_checksum
    ):
        return None
    snapshot_sha256 = declared_checksum or source_snapshot_sha256
    if not _SHA256_RE.fullmatch(snapshot_sha256 or ""):
        return None

    compatibility_document: dict[str, Any] = {
        "schemaVersion": MAP_REUSE_SCHEMA_VERSION,
        "producer": {
            "buildSha256": producer_build_sha256,
            "imageDigest": producer_image_digest,
        },
        "renderer": {
            "name": "esp32-fmb",
            "formatVersion": renderer_format_version(job.request),
            "blockSizeMeters": MAP_BLOCK_SIZE_METERS,
        },
        "source": {
            "provider": job.source_region.provider,
            "id": job.source_region.id,
            "url": job.source_region.url,
            "publishedAt": job.source_region.published_at,
            "checksum": job.source_region.checksum,
            "snapshotSha256": snapshot_sha256,
        },
        "target": job.request.get("target") or {},
        "labels": job.request.get("labels"),
    }
    if format_version in (BUILDING_RENDERER_FORMAT_VERSION, TOPOGRAPHY_RENDERER_FORMAT_VERSION, 5):
        building_identity = (
            building_preprocessing_identity or _legacy_building_identity()
        )
        if (
            not isinstance(building_identity, dict)
            or not _SHA256_RE.fullmatch(
                str(building_identity.get("identitySha256") or "")
            )
            or _document_sha256(
                {
                    key: value
                    for key, value in building_identity.items()
                    if key != "identitySha256"
                }
            )
            != building_identity.get("identitySha256")
        ):
            return None
        compatibility_identity = json.loads(json.dumps(building_identity))
        exact_building_identity_sha256 = compatibility_identity.pop(
            "identitySha256"
        )
        scope_identity = compatibility_identity.get("scope")
        if isinstance(scope_identity, dict):
            scope_identity.pop("scopePlanSha256", None)
        compatibility_document["buildingPreprocessing"] = compatibility_identity
    if request_has_contours(job.request):
        compatibility_document["topographyInputsSha256"] = topography_input_identity["identitySha256"]
    compatibility = _document_sha256(compatibility_document)
    if preview_sha256 is None:
        preview_sha256 = hashlib.sha256(
            render_boundary_preview(
                job.geometry.geometry,
                job.geometry.bounds,
            )
        ).hexdigest()
    if not _SHA256_RE.fullmatch(preview_sha256):
        return None
    exact_document = {
        "compatibilityKey": compatibility,
        "packDisplayName": job.artifact_display_name,
        "sourceManifest": {
            "name": job.source_region.name,
            "license": job.source_region.license,
        },
        "previewSha256": preview_sha256,
        "geometry": {
            "mode": job.geometry.mode.value,
            "bounds": job.geometry.bounds.to_list(),
            "geometry": job.geometry.geometry,
            "routePointCount": job.geometry.route_point_count,
            "corridorWidthM": job.geometry.corridor_width_m,
        },
    }
    if format_version in (BUILDING_RENDERER_FORMAT_VERSION, TOPOGRAPHY_RENDERER_FORMAT_VERSION, 5):
        exact_document["buildingPreprocessingIdentitySha256"] = (
            exact_building_identity_sha256
        )
    return MapReuseKeys(
        exact=_document_sha256(exact_document),
        compatibility=compatibility,
    )


def aligned_processing_bounds(
    job: MapJob,
    *,
    complete_blocks: bool = False,
    output_blocks: tuple[MapBlock, ...] = (),
    buffer_meters: int = 0,
) -> Bounds:
    """Expand builds that require complete fixed Web Mercator blocks.

    ``output_blocks`` are canonical selection blocks that must be extracted in
    full. A route corridor's physical buffer can reach one block past the
    request bounds, which expand by the centre latitude's metre scale.
    """
    if (
        not complete_blocks
        and not output_blocks
        and job.geometry.mode != GeometryMode.CUSTOM_BBOX
    ):
        return job.geometry.bounds
    min_x, min_y, max_x, max_y = aligned_projected_extent(job.geometry.bounds)
    if output_blocks:
        min_x = min(min_x, min(block.x for block in output_blocks) * MAP_BLOCK_SIZE_METERS)
        min_y = min(min_y, min(block.y for block in output_blocks) * MAP_BLOCK_SIZE_METERS)
        max_x = max(max_x, (max(block.x for block in output_blocks) + 1) * MAP_BLOCK_SIZE_METERS)
        max_y = max(max_y, (max(block.y for block in output_blocks) + 1) * MAP_BLOCK_SIZE_METERS)
    if buffer_meters:
        min_x = max(-WEB_MERCATOR_LIMIT_METERS, min_x - buffer_meters)
        min_y = max(-WEB_MERCATOR_LIMIT_METERS, min_y - buffer_meters)
        max_x = min(WEB_MERCATOR_LIMIT_METERS, max_x + buffer_meters)
        max_y = min(WEB_MERCATOR_LIMIT_METERS, max_y + buffer_meters)
    return Bounds(
        _x_to_lon(min_x),
        _y_to_lat(min_y),
        _x_to_lon(max_x),
        _y_to_lat(max_y),
    )


def expanded_building_source_bounds(
    bounds: Bounds,
    *,
    cell_size_meters: int,
    halo_cells: int,
) -> Bounds:
    """Cover complete calibration cells and their halo around final blocks."""
    if (
        isinstance(cell_size_meters, bool)
        or not isinstance(cell_size_meters, int)
        or cell_size_meters <= 0
        or isinstance(halo_cells, bool)
        or not isinstance(halo_cells, int)
        or not 0 <= halo_cells <= 8
    ):
        raise ValueError("building calibration window is invalid")
    cell = cell_size_meters
    halo = halo_cells
    min_x = (_floor_grid_index(_lon_to_x(bounds.min_lon), cell) - halo) * cell
    min_y = (_floor_grid_index(_lat_to_y(bounds.min_lat), cell) - halo) * cell
    max_x = (_ceil_grid_index(_lon_to_x(bounds.max_lon), cell) + halo) * cell
    max_y = (_ceil_grid_index(_lat_to_y(bounds.max_lat), cell) + halo) * cell
    min_x = max(-WEB_MERCATOR_LIMIT_METERS, min_x)
    min_y = max(-WEB_MERCATOR_LIMIT_METERS, min_y)
    max_x = min(WEB_MERCATOR_LIMIT_METERS, max_x)
    max_y = min(WEB_MERCATOR_LIMIT_METERS, max_y)
    return Bounds(
        _x_to_lon(min_x),
        _y_to_lat(min_y),
        _x_to_lon(max_x),
        _y_to_lat(max_y),
    )


def aligned_projected_extent(bounds: Bounds) -> tuple[int, int, int, int]:
    min_x = _floor_grid_index(
        _lon_to_x(bounds.min_lon), MAP_BLOCK_SIZE_METERS
    ) * MAP_BLOCK_SIZE_METERS
    min_y = _floor_grid_index(
        _lat_to_y(bounds.min_lat), MAP_BLOCK_SIZE_METERS
    ) * MAP_BLOCK_SIZE_METERS
    max_x = _ceil_grid_index(
        _lon_to_x(bounds.max_lon), MAP_BLOCK_SIZE_METERS
    ) * MAP_BLOCK_SIZE_METERS
    max_y = _ceil_grid_index(
        _lat_to_y(bounds.max_lat), MAP_BLOCK_SIZE_METERS
    ) * MAP_BLOCK_SIZE_METERS
    if max_x <= min_x or max_y <= min_y:
        raise ValueError("map bounds do not cover a complete map block")
    return min_x, min_y, max_x, max_y


def required_blocks(bounds: Bounds) -> set[MapBlock]:
    min_x, min_y, max_x, max_y = aligned_projected_extent(bounds)
    return {
        MapBlock(x, y)
        for x in range(min_x // MAP_BLOCK_SIZE_METERS, max_x // MAP_BLOCK_SIZE_METERS)
        for y in range(min_y // MAP_BLOCK_SIZE_METERS, max_y // MAP_BLOCK_SIZE_METERS)
    }


def parent_contains_child_blocks(parent: MapJob, child: MapJob) -> bool:
    # This envelope check is only candidate discovery. The subset staging path
    # derives the selected target-3 block set and requires every semantic block
    # before accepting sparse polygon or route artifacts.
    parent_min_x, parent_min_y, parent_max_x, parent_max_y = aligned_projected_extent(
        parent.geometry.bounds
    )
    child_min_x, child_min_y, child_max_x, child_max_y = aligned_projected_extent(
        child.geometry.bounds
    )
    return (
        parent_min_x <= child_min_x
        and parent_min_y <= child_min_y
        and parent_max_x >= child_max_x
        and parent_max_y >= child_max_y
        and (
            parent_min_x < child_min_x
            or parent_min_y < child_min_y
            or parent_max_x > child_max_x
            or parent_max_y > child_max_y
        )
    )


def block_from_pack_path(path: str) -> MapBlock | None:
    match = _BLOCK_PATH_RE.fullmatch(path)
    if match is None:
        return None
    folder = match.group("folder")
    # Folder names concatenate two signed, at-least-four-character integers.
    split = next(
        (index for index in range(1, len(folder)) if folder[index] in "+-"),
        None,
    )
    if split is None:
        return None
    try:
        folder_x = int(folder[:split])
        folder_y = int(folder[split:])
        local_x = int(match.group("block_x"))
        local_y = int(match.group("block_y"))
    except ValueError:
        return None
    if not 0 <= local_x < MAP_FOLDER_BLOCKS or not 0 <= local_y < MAP_FOLDER_BLOCKS:
        return None
    return MapBlock(
        (folder_x << 4) + local_x,
        (folder_y << 4) + local_y,
    )


def child_pack_path(map_id: str, block: MapBlock, extension: str) -> str:
    if extension not in {"fmb", "fmp", "fmd"}:
        raise ValueError("unsupported map block extension")
    return (
        f"VECTMAP/{map_id}/{block.folder_name}/"
        f"{block.filename_stem}.{extension}"
    )


def _document_sha256(document: dict[str, Any]) -> str:
    encoded = json.dumps(
        document,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=False,
    ).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def _grid_ratio(value: float, cell_size: int) -> float:
    ratio = value / cell_size
    nearest = round(ratio)
    return (
        float(nearest)
        if math.isclose(ratio, nearest, rel_tol=0.0, abs_tol=1e-9)
        else ratio
    )


def _floor_grid_index(value: float, cell_size: int) -> int:
    return math.floor(_grid_ratio(value, cell_size))


def _ceil_grid_index(value: float, cell_size: int) -> int:
    return math.ceil(_grid_ratio(value, cell_size))


def _lon_to_x(lon: float) -> float:
    return math.radians(lon) * EARTH_RADIUS_METERS


def _lat_to_y(lat: float) -> float:
    return (
        math.log(math.tan(math.radians(lat) / 2 + math.pi / 4))
        * EARTH_RADIUS_METERS
    )


def _x_to_lon(x: float) -> float:
    return math.degrees(x / EARTH_RADIUS_METERS)


def _y_to_lat(y: float) -> float:
    return math.degrees(2 * math.atan(math.exp(y / EARTH_RADIUS_METERS)) - math.pi / 2)
