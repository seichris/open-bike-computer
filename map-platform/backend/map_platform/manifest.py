from __future__ import annotations

import base64
import hashlib
import json
import re
import zipfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .building_scope import nearby_output_blocks
from .map_artifact_validation import (
    building_page_paths,
    summarize_fmb_buildings,
    validate_fmd1,
    validate_fmb5,
    validate_fmb6,
    summarize_fmb6_pois,
    validate_renderer_artifacts,
)
from .map_buildings import (
    BUILDING_PROFILE_VERSION,
    manifest_building_summary,
)
from .map_labels import renderer_format_version
from .map_pois import (
    POI_PROFILE_VERSION, POI_INDEX_PROFILE_VERSION, manifest_poi_summary,
    requested_poi_features, request_has_contours,
)
from .models import MapJob
from .preview import (
    DEFAULT_PREVIEW_HEIGHT,
    DEFAULT_PREVIEW_PATH,
    DEFAULT_PREVIEW_TYPE,
    DEFAULT_PREVIEW_WIDTH,
    render_boundary_preview,
)
from .reuse import MAP_BLOCK_SIZE_METERS, block_from_pack_path
from .topography_artifacts import (
    TOPOGRAPHY_PROFILE_VERSION,
    TOPOGRAPHY_RENDERER_FORMAT_VERSION,
    renderer_has_buildings,
    renderer_has_labels,
)

ALLOWED_PACK_FILE_RE = re.compile(
    r"VECTMAP/[A-Za-z0-9._-]+/(?:"
    r"[A-Za-z0-9+._-]+/[A-Za-z0-9+._-]+\.fm[bpehd]|"
    r"assets/(?:street-labels\.fma|nearby-pois\.fpi))"
)
DENSE_BUILDING_MIN_FIRMWARE = (0, 3, 5)
# First firmware with the FMD1 building-page reader. The building-pages
# reader feature (derived from the .fmd files) is the precise install gate;
# the floor keeps older firmware from even being offered such a map.
BUILDING_PAGES_MIN_FIRMWARE = (0, 3, 8)
MAX_PACK_MAP_ID_BYTES = 64
MAX_PACK_PATH_COMPONENT_BYTES = 64
MAX_PACK_RELATIVE_PATH_BYTES = 202


@dataclass(frozen=True)
class PipelineMetadata:
    osmium_version: str = "unknown"
    osm_extract_revision: str = "unknown"
    config_revision: str = "unknown"
    image_digest: str = "unknown"


def stable_map_id(job: MapJob) -> str:
    slug = (
        re.sub(r"[^a-zA-Z0-9]+", "-", job.artifact_display_name)
        .strip("-")
        .lower()
        or "offline-map"
    )
    source = json.dumps(
        {
            "mode": job.geometry.mode.value,
            "bounds": job.geometry.bounds.to_list(),
            "geometry": job.geometry.geometry,
            "routePointCount": job.geometry.route_point_count,
            "corridorWidthM": job.geometry.corridor_width_m,
            "sourceRegion": job.source_region.id,
        },
        sort_keys=True,
        separators=(",", ":"),
    )
    digest = hashlib.sha256(source.encode("utf-8")).hexdigest()[:10]
    maximum_slug_bytes = MAX_PACK_MAP_ID_BYTES - len(digest) - 1
    slug = slug[:maximum_slug_bytes].rstrip("-") or "offline-map"
    return f"{slug}-{digest}"


def hash_file(path: Path) -> str:
    sha = hashlib.sha256()
    with path.open("rb") as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            sha.update(chunk)
    return sha.hexdigest()


def collect_map_files(map_root: Path, map_id: str) -> list[dict[str, Any]]:
    files: list[dict[str, Any]] = []
    vectmap_root = map_root / "VECTMAP" / map_id
    for path in sorted(vectmap_root.rglob("*")):
        if not path.is_file():
            continue
        relative = path.relative_to(map_root).as_posix()
        if not is_pack_map_file(relative):
            continue
        validate_pack_path(relative)
        files.append({"path": relative, "bytes": path.stat().st_size, "sha256": hash_file(path)})
    if not files:
        raise ValueError("map pack contains no .fmb or .fmp files")
    return files


def is_pack_map_file(relative_path: str) -> bool:
    return bool(ALLOWED_PACK_FILE_RE.fullmatch(relative_path))


def validate_pack_path(relative_path: str) -> None:
    if ".." in Path(relative_path).parts or relative_path.startswith("/"):
        raise ValueError(f"unsafe map pack path: {relative_path}")
    if not is_pack_map_file(relative_path):
        raise ValueError(f"unexpected map pack file path: {relative_path}")
    components = relative_path.split("/")
    if (
        len(relative_path.encode("ascii")) > MAX_PACK_RELATIVE_PATH_BYTES
        or any(
            not 0 < len(component.encode("ascii")) <= MAX_PACK_PATH_COMPONENT_BYTES
            for component in components[1:]
        )
    ):
        raise ValueError(f"map pack path is too long: {relative_path}")


def build_identity_manifest(
    job: MapJob,
    building_preprocessing: dict[str, Any] | None = None,
) -> dict[str, Any] | None:
    """Return and validate the immutable build identity stored in a map pack."""
    if job.build_cache_key is None and job.build_compatibility_key is None:
        return None
    if (
        not isinstance(job.build_cache_key, str)
        or not re.fullmatch(r"[0-9a-f]{64}", job.build_cache_key)
        or not isinstance(job.build_compatibility_key, str)
        or not re.fullmatch(r"[0-9a-f]{64}", job.build_compatibility_key)
    ):
        raise ValueError("map build identity is invalid")
    identity: dict[str, Any] = {
        "exactKey": job.build_cache_key,
        "compatibilityKey": job.build_compatibility_key,
    }
    aliases = job.build_cache_aliases
    derivation = job.build_identity_derivation
    if aliases or derivation is not None:
        if (
            not isinstance(aliases, list)
            or len(aliases) != 1
            or not re.fullmatch(r"[0-9a-f]{64}", aliases[0])
            or not isinstance(derivation, dict)
            or derivation.get("baseExactKey") != aliases[0]
            or hashlib.sha256(
                json.dumps(
                    derivation,
                    sort_keys=True,
                    separators=(",", ":"),
                    ensure_ascii=False,
                    allow_nan=False,
                ).encode("utf-8")
            ).hexdigest()
            != job.build_cache_key
            or derivation.get("strategy")
            not in {"subset", "bounded_relation_retry"}
        ):
            raise ValueError("derived map build identity is invalid")
        if (
            derivation["strategy"] == "bounded_relation_retry"
            and (
                not isinstance(building_preprocessing, dict)
                or derivation.get("attemptScope")
                != building_preprocessing.get("attemptScope")
            )
        ):
            raise ValueError("retry build identity does not match preprocessing")
        if derivation["strategy"] == "subset" and (
            not isinstance(derivation.get("parentIdentitySha256"), str)
            or not re.fullmatch(
                r"[0-9a-f]{64}", derivation["parentIdentitySha256"]
            )
            or not isinstance(derivation.get("parentZipSha256"), str)
            or not re.fullmatch(r"[0-9a-f]{64}", derivation["parentZipSha256"])
        ):
            raise ValueError("subset build identity is invalid")
        identity["aliases"] = aliases
        identity["derivation"] = derivation
    return identity


def build_manifest(
    job: MapJob,
    map_root: Path,
    pipeline: PipelineMetadata,
    *,
    building_stats: dict[str, Any] | None = None,
    building_preprocessing: dict[str, Any] | None = None,
    poi_stats: dict[str, Any] | None = None,
    topography: dict[str, Any] | None = None,
    compatibility: dict[str, int] | None = None,
    allow_dense_buildings: bool = False,
    allow_building_pages: bool = False,
) -> dict[str, Any]:
    map_id = job.map_id or stable_map_id(job)
    files = collect_map_files(map_root, map_id)
    preview_bytes = render_boundary_preview(
        job.geometry.geometry,
        job.geometry.bounds,
    )
    preview_path = map_root / DEFAULT_PREVIEW_PATH
    preview_path.parent.mkdir(parents=True, exist_ok=True)
    preview_path.write_bytes(preview_bytes)
    format_version = renderer_format_version(job.request)
    font_asset_path = f"VECTMAP/{map_id}/assets/street-labels.fma"
    file_paths = {entry["path"] for entry in files}
    shade_paths = {path for path in file_paths if path.endswith(".fmh")}
    if job.request.get("target", {}).get("terrainProfileVersion") == 2:
        # Profile 2 shades every terrain block. A map with no valid terrain
        # node has neither file and declares no fine-hillshade requirement.
        if shade_paths != {path[:-4] + ".fmh" for path in file_paths if path.endswith(".fme")}:
            raise ValueError("fine hillshade files do not match the terrain files")
    elif shade_paths:
        raise ValueError("fine hillshade files require terrain profile 2")
    if renderer_has_labels(format_version):
        if font_asset_path not in file_paths:
            raise ValueError(
                f"renderer target {format_version} map pack is missing street-labels.fma"
            )
        if any(entry["path"].endswith(".fmp") for entry in files):
            raise ValueError(
                f"renderer target {format_version} map pack contains legacy text blocks"
            )
    elif font_asset_path in file_paths:
        raise ValueError("renderer target 1 map pack contains a label font asset")
    dense_buildings = validate_renderer_artifacts(
        map_root, map_id, files, format_version,
        allow_dense_buildings=allow_dense_buildings,
        allow_building_pages=allow_building_pages,
    )
    building_pages = bool(building_page_paths(file_paths))
    firmware_version = str(job.request.get("target", {}).get("firmwareVersion", "0.0.0"))
    reader_floor = max(
        [
            floor
            for floor, required in (
                (DENSE_BUILDING_MIN_FIRMWARE, dense_buildings),
                (BUILDING_PAGES_MIN_FIRMWARE, building_pages),
            )
            if required
        ],
        default=None,
    )
    if reader_floor is not None:
        # Older readers reject a dense block or building pages. Require the
        # new reader before upload.
        version_parts = reader_floor
        if re.fullmatch(r"(0|[1-9][0-9]{0,9})(\.(0|[1-9][0-9]{0,9})){2}", firmware_version):
            requested_parts = tuple(int(part) for part in firmware_version.split("."))
            if all(part <= 0xFFFFFFFF for part in requested_parts):
                version_parts = max(version_parts, requested_parts)
        firmware_version = ".".join(str(part) for part in version_parts)
    manifest = {
        "schemaVersion": 1,
        "mapId": map_id,
        "displayName": job.artifact_display_name,
        "geometryType": job.geometry.mode.value,
        "bounds": job.geometry.bounds.to_list(),
        "createdAt": (
            job.source_region.published_at or "1970-01-01T00:00:00Z"
            if building_preprocessing is not None
            else job.created_at
        ),
        "target": {
            "renderer": "esp32-fmb",
            "formatVersion": format_version,
            "minFirmwareVersion": firmware_version,
        },
        "source": {
            "provider": job.source_region.provider,
            "region": job.source_region.id,
            "name": job.source_region.name,
            "publishedAt": job.source_region.published_at,
            "license": job.source_region.license,
            "url": job.source_region.url,
            "checksum": job.source_region.checksum,
        },
        "pipeline": {
            "osmiumVersion": pipeline.osmium_version,
            "osmExtractRevision": pipeline.osm_extract_revision,
            "configRevision": pipeline.config_revision,
            "imageDigest": pipeline.image_digest,
        },
        "preview": {
            "type": DEFAULT_PREVIEW_TYPE,
            "path": DEFAULT_PREVIEW_PATH,
            "bytes": len(preview_bytes),
            "sha256": hashlib.sha256(preview_bytes).hexdigest(),
            "width": DEFAULT_PREVIEW_WIDTH,
            "height": DEFAULT_PREVIEW_HEIGHT,
            "background": "transparent",
            "dataBase64": base64.b64encode(preview_bytes).decode("ascii"),
        },
        "files": files,
    }
    build_identity = build_identity_manifest(job, building_preprocessing)
    if build_identity is not None:
        manifest["buildIdentity"] = build_identity
    if compatibility is not None and not dense_buildings and not building_pages:
        # Signed with the content, so every copy and reader sees the same
        # durable-contract classification; see map_compatibility.py.
        manifest["compatibility"] = dict(compatibility)
    if renderer_has_labels(format_version):
        labels = job.request["labels"]
        manifest["target"]["labelProfileVersion"] = labels["profileVersion"]
        manifest["target"]["labelLanguages"] = labels["preferredLanguages"]
        manifest["target"]["internationalFallback"] = labels["internationalFallback"]
    if renderer_has_buildings(format_version):
        manifest["target"]["buildingProfileVersion"] = BUILDING_PROFILE_VERSION
        artifact_summary = summarize_fmb_buildings(
            [
                map_root / entry["path"]
                for entry in files
                if entry["path"].endswith((".fmb", ".fmd"))
            ],
            format_version,
            allow_dense_buildings=allow_dense_buildings,
        )
        if building_stats is not None:
            reported_summary = manifest_building_summary(building_stats)
            if reported_summary != artifact_summary:
                raise ValueError("building statistics do not match FMB v4 artifacts")
        manifest["buildings"] = artifact_summary
        if building_preprocessing is not None:
            manifest["buildingPreprocessing"] = building_preprocessing
    elif building_stats is not None:
        raise ValueError("building statistics require renderer target 3 or 4")
    elif building_preprocessing is not None:
        raise ValueError("building preprocessing metadata requires renderer target 3 or 4")
    if format_version == 5:
        coverage_blocks = nearby_output_blocks(job)
        coverage_set = set(coverage_blocks)
        for entry in files:
            if entry["path"].endswith(".fmb") and block_from_pack_path(entry["path"]) not in coverage_set:
                raise ValueError("rendered block is outside the selected Nearby coverage")
        manifest["nearbyCoverage"] = {
            "profileVersion": 1,
            "blockSizeMeters": MAP_BLOCK_SIZE_METERS,
            "blocks": [[block.x, block.y] for block in coverage_blocks],
        }
        manifest["target"]["poiProfileVersion"] = POI_PROFILE_VERSION
        manifest["target"]["poiIndexProfileVersion"] = POI_INDEX_PROFILE_VERSION
        manifest["target"]["requestedFeatures"] = list(requested_poi_features(job.request))
        contours_included = request_has_contours(job.request)
        manifest["layers"] = {"contours": "included" if contours_included else "not-included"}
        blocks = [map_root / entry["path"] for entry in files if entry["path"].endswith(".fmb")]
        artifact_pois = summarize_fmb6_pois(blocks)
        if poi_stats is not None and manifest_poi_summary(poi_stats) != artifact_pois:
            raise ValueError("POI statistics do not match FMB v6 artifacts")
        manifest["pois"] = artifact_pois
        if not contours_included:
            for path in blocks:
                metadata = validate_fmb6(path)
                if (metadata.contour_records or metadata.contour_points
                        or metadata.contour_intervals != (20, 100)):
                    raise ValueError("map without elevation contains noncanonical contours")
    elif poi_stats is not None:
        raise ValueError("POI statistics require renderer target 5")
    if request_has_contours(job.request):
        if not isinstance(topography, dict):
            raise ValueError("renderer target 4 is missing topography metadata")
        required = {
            "profileVersion",
            "qualityMode",
            "minorIntervalM",
            "indexIntervalM",
            "recordCount",
            "pointCount",
            "noDataMillionths",
            "sourcePolicySha256",
            "intermediateSha256",
            "attributionSha256",
            "sources",
            "inputs",
            "sourcePixels",
            "surfaceModel",
            "horizontalCrs",
            "verticalDatum",
            "buildingCount",
        }
        if not required.issubset(topography):
            raise ValueError("renderer target 4 topography metadata is incomplete")
        if (
            topography["profileVersion"] != TOPOGRAPHY_PROFILE_VERSION
            or topography["surfaceModel"] != "dsm"
            or topography["horizontalCrs"] != "EPSG:4326"
            or topography["verticalDatum"] != "EPSG:3855"
            or topography["qualityMode"]
            not in {"standard-20m-v1", "coarse-50m-v1"}
            or (topography["minorIntervalM"], topography["indexIntervalM"])
            not in {(20, 100), (50, 250)}
            or any(
                not isinstance(topography[key], str)
                or re.fullmatch(r"[0-9a-f]{64}", topography[key]) is None
                for key in (
                    "sourcePolicySha256",
                    "intermediateSha256",
                    "attributionSha256",
                )
            )
        ):
            raise ValueError("renderer target 4 topography identity is invalid")
        block_metadata = [
            (validate_fmb6 if format_version == 5 else validate_fmb5)(map_root / entry["path"])
            for entry in files
            if entry["path"].endswith(".fmb")
        ]
        paged_building_records = sum(
            validate_fmd1((map_root / entry["path"]).read_bytes()).building_records
            for entry in files
            if entry["path"].endswith(".fmd")
        )
        if (
            sum(value.contour_records for value in block_metadata)
            != topography["recordCount"]
            or sum(value.contour_points for value in block_metadata)
            != topography["pointCount"]
            or sum(value.building_records for value in block_metadata)
            + paged_building_records
            != topography["buildingCount"]
            or any(
                value.contour_intervals
                != (topography["minorIntervalM"], topography["indexIntervalM"])
                for value in block_metadata
            )
        ):
            raise ValueError("renderer target 4 summary differs from FMB v5 artifacts")
        source_pixels = topography["sourcePixels"]
        sources = topography["sources"]
        inputs = topography["inputs"]
        if (
            not isinstance(source_pixels, dict)
            or not isinstance(sources, list)
            or not sources
            or not isinstance(inputs, list)
            or any(not isinstance(entry, dict) for entry in inputs)
            or any(
                not isinstance(source, dict)
                or not isinstance(source.get("sourceId"), str)
                for source in sources
            )
        ):
            raise ValueError("renderer target 4 source provenance is invalid")
        total_source_pixels = sum(source_pixels.values())
        if (
            any(type(value) is not int or value <= 0 for value in source_pixels.values())
            or total_source_pixels <= 0
        ):
            raise ValueError("renderer target 4 source coverage is invalid")
        manifest_sources = []
        for source in sources:
            source_id = source["sourceId"]
            source_inputs = sorted(
                (entry for entry in inputs if entry.get("sourceId") == source_id),
                key=lambda entry: (entry.get("cell"), entry.get("sha256")),
            )
            if source_id not in source_pixels or not source_inputs:
                raise ValueError("renderer target 4 source receipt is incomplete")
            receipt_sha256 = hashlib.sha256(
                (json.dumps(source_inputs, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")
            ).hexdigest()
            manifest_sources.append(
                {
                    "id": source_id,
                    "release": source["datasetRelease"],
                    "coverageMillionths": round(
                        source_pixels[source_id] * 1_000_000 / total_source_pixels
                    ),
                    "surfaceModel": topography["surfaceModel"],
                    "horizontalCrs": topography["horizontalCrs"],
                    "verticalDatum": topography["verticalDatum"],
                    "datasetReceiptSha256": receipt_sha256,
                    "termsUrl": source["termsUrl"],
                    "attributionUrl": source["attributionUrl"],
                    "accessReviewedAt": source["accessReviewedAt"],
                }
            )
        manifest["target"]["topographyProfileVersion"] = TOPOGRAPHY_PROFILE_VERSION
        manifest["topography"] = {
            "profileVersion": TOPOGRAPHY_PROFILE_VERSION,
            "qualityMode": topography["qualityMode"],
            "minorIntervalM": topography["minorIntervalM"],
            "indexIntervalM": topography["indexIntervalM"],
            "recordCount": topography["recordCount"],
            "pointCount": topography["pointCount"],
            "noDataMillionths": topography["noDataMillionths"],
            "sourcePolicySha256": topography["sourcePolicySha256"],
            "intermediateSha256": topography["intermediateSha256"],
            "attributionSha256": topography["attributionSha256"],
            "sources": manifest_sources,
        }
    elif topography is not None:
        raise ValueError("topography metadata requires explicitly requested contours")
    return manifest


def write_pack_archive(map_root: Path, manifest: dict[str, Any], archive_path: Path) -> Path:
    archive_path.parent.mkdir(parents=True, exist_ok=True)
    archive_manifest = dict(manifest)
    preview = manifest.get("preview")
    if isinstance(preview, dict):
        archive_manifest["preview"] = {
            key: value for key, value in preview.items() if key != "dataBase64"
        }
    manifest_path = map_root / "manifest.json"
    manifest_path.write_text(json.dumps(archive_manifest, indent=2, sort_keys=True) + "\n")
    attribution_path = map_root / "ATTRIBUTION.txt"
    attribution_text = (
        "Map data from OpenStreetMap contributors. OpenStreetMap data is available under the ODbL.\n"
    )
    license_dir = map_root / "LICENSES"
    license_dir.mkdir(exist_ok=True)
    (license_dir / "OpenStreetMap-ODbL.txt").write_text(
        "OpenStreetMap data is licensed under the Open Data Commons Open Database License (ODbL).\n"
    )
    elevation_license = license_dir / "Elevation-Sources.txt"
    if "topography" in manifest:
        if not elevation_license.is_file():
            raise ValueError("topographic map is missing elevation source notices")
        elevation_notice = elevation_license.read_bytes()
        if hashlib.sha256(elevation_notice).hexdigest() != manifest["topography"]["attributionSha256"]:
            raise ValueError("elevation source notices differ from the manifest")
        attribution_text += "\n" + elevation_notice.decode("utf-8")
    elif elevation_license.exists():
        raise ValueError("non-topographic map contains elevation source notices")
    attribution_path.write_text(attribution_text)

    archived_paths = {
        "manifest.json",
        "ATTRIBUTION.txt",
        "LICENSES/OpenStreetMap-ODbL.txt",
        *(file["path"] for file in manifest["files"]),
    }
    if "topography" in manifest:
        archived_paths.add("LICENSES/Elevation-Sources.txt")
    if isinstance(preview, dict) and preview.get("path") == DEFAULT_PREVIEW_PATH:
        archived_paths.add(DEFAULT_PREVIEW_PATH)
    with zipfile.ZipFile(archive_path, "w", compression=zipfile.ZIP_STORED) as archive:
        for relative in sorted(archived_paths):
            path = map_root / relative
            info = zipfile.ZipInfo(relative, date_time=(1980, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_STORED
            info.create_system = 3
            info.external_attr = 0o100644 << 16
            info.file_size = path.stat().st_size
            with path.open("rb") as source, archive.open(info, "w") as destination:
                for chunk in iter(lambda: source.read(1024 * 1024), b""):
                    destination.write(chunk)
    return archive_path
