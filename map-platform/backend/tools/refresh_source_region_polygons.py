#!/usr/bin/env python3
"""Refresh pinned offline Geofabrik polygons in config/source-regions.json.

Reads an already-downloaded local Geofabrik index-v1.json file (never performs
network I/O), extracts only the configured Geofabrik regions by exact feature
id, verifies URL correspondence (including repeated-slug subdirectory PBF
paths), retains existing config IDs/URLs/local paths, and writes compact
single-line previewGeometry entries plus catalog SHA-256 provenance.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path
from typing import Any

from shapely.errors import ShapelyError
from shapely.geometry import shape

BACKEND_ROOT = Path(__file__).resolve().parents[1]
if str(BACKEND_ROOT) not in sys.path:
    sys.path.insert(0, str(BACKEND_ROOT))

from map_platform.geofabrik_sources import (  # noqa: E402
    DEFAULT_GEOFABRIK_INDEX_URL,
    MAX_CATALOG_BYTES,
    _bounds_for_geojson_geometry,
)
from map_platform.source_http import validate_geofabrik_url  # noqa: E402

DEFAULT_CONFIG_PATH = BACKEND_ROOT / "config" / "source-regions.json"

# Exact configured region id -> exact Geofabrik catalog properties.id.
CONFIG_TO_GEOFABRIK_ID: dict[str, str] = {
    "geofabrik-asia-malaysia-singapore-brunei": "malaysia-singapore-brunei",
    "geofabrik-europe-germany": "germany",
    "geofabrik-asia-taiwan": "taiwan",
}

_FLAT_PBF_URL_RE = re.compile(
    r"^https://download\.geofabrik\.de/(?P<parent>[a-z0-9-]+)/(?P<slug>[a-z0-9-]+)-latest\.osm\.pbf$"
)


def _validate_geometry(geometry: Any, feature_id: str) -> dict[str, Any]:
    if not isinstance(geometry, dict) or geometry.get("type") not in {"Polygon", "MultiPolygon"}:
        raise ValueError(f"catalog feature {feature_id!r} must have Polygon or MultiPolygon geometry")
    try:
        footprint = shape(geometry)
    except (ShapelyError, KeyError, TypeError, ValueError, IndexError) as exc:
        raise ValueError(f"catalog feature {feature_id!r} has unreadable geometry: {exc}") from exc
    if footprint.is_empty or not footprint.is_valid:
        raise ValueError(f"catalog feature {feature_id!r} geometry is invalid or empty")
    return geometry


def _verify_pbf_mapping(config_region: dict[str, Any], feature_props: dict[str, Any], catalog_id: str) -> str:
    config_url = str(config_region["url"])
    match = _FLAT_PBF_URL_RE.fullmatch(config_url)
    if match is None:
        raise ValueError(f"configured Geofabrik URL is unexpected for {config_region['id']!r}: {config_url}")
    parent = match.group("parent")
    slug = match.group("slug")
    if slug != catalog_id:
        raise ValueError(
            f"configured URL slug {slug!r} does not match expected catalog id {catalog_id!r}"
        )
    feature_parent = feature_props.get("parent")
    if feature_parent is not None and feature_parent != parent:
        raise ValueError(
            f"catalog feature {catalog_id!r} parent {feature_parent!r} does not match configured parent {parent!r}"
        )
    urls = feature_props.get("urls")
    catalog_pbf = urls.get("pbf") if isinstance(urls, dict) else None
    if not isinstance(catalog_pbf, str) or not catalog_pbf:
        raise ValueError(f"catalog feature {catalog_id!r} has no pbf URL")
    validate_geofabrik_url(catalog_pbf)
    allowed_pbf_urls = {
        config_url,
        f"https://download.geofabrik.de/{parent}/{slug}/{slug}-latest.osm.pbf",
    }
    if catalog_pbf not in allowed_pbf_urls:
        raise ValueError(
            f"catalog feature {catalog_id!r} pbf URL {catalog_pbf!r} does not map to {config_url!r}"
        )
    return catalog_pbf


def _extract_features_by_exact_id(catalog_bytes: bytes, target_ids: set[str]) -> dict[str, dict[str, Any]]:
    if len(catalog_bytes) > MAX_CATALOG_BYTES:
        raise ValueError(f"catalog exceeds {MAX_CATALOG_BYTES} bytes")
    catalog = json.loads(catalog_bytes)
    features = catalog.get("features") if isinstance(catalog, dict) else None
    if not isinstance(features, list):
        raise ValueError("catalog has no features list")
    matched: dict[str, dict[str, Any]] = {}
    for feature in features:
        if not isinstance(feature, dict):
            continue
        props = feature.get("properties")
        if not isinstance(props, dict):
            continue
        feature_id = props.get("id")
        if not isinstance(feature_id, str) or feature_id not in target_ids:
            continue
        if feature_id in matched:
            raise ValueError(f"catalog contains duplicate feature id {feature_id!r}")
        matched[feature_id] = feature
    missing = sorted(target_ids - set(matched))
    if missing:
        raise ValueError(f"catalog is missing required feature ids: {', '.join(missing)}")
    return matched


def build_refreshed_config(
    config: dict[str, Any],
    catalog_bytes: bytes,
    *,
    catalog_url: str = DEFAULT_GEOFABRIK_INDEX_URL,
) -> dict[str, Any]:
    regions = config.get("regions")
    if not isinstance(regions, list) or not regions:
        raise ValueError("source-regions config must contain a non-empty regions list")

    geofabrik_ids: set[str] = set()
    for region in regions:
        if region.get("provider") != "geofabrik":
            continue
        region_id = region.get("id")
        if region_id not in CONFIG_TO_GEOFABRIK_ID:
            raise ValueError(f"unmapped configured Geofabrik region id: {region_id!r}")
        geofabrik_ids.add(CONFIG_TO_GEOFABRIK_ID[region_id])

    features = _extract_features_by_exact_id(catalog_bytes, geofabrik_ids)
    catalog_sha256 = hashlib.sha256(catalog_bytes).hexdigest()

    updated_regions: list[dict[str, Any]] = []
    provenance_regions: dict[str, dict[str, str]] = {}
    for region in regions:
        updated = dict(region)
        if region.get("provider") == "geofabrik":
            region_id = str(region["id"])
            catalog_id = CONFIG_TO_GEOFABRIK_ID[region_id]
            feature = features[catalog_id]
            props = feature["properties"]
            catalog_pbf = _verify_pbf_mapping(region, props, catalog_id)
            geometry = _validate_geometry(feature.get("geometry"), catalog_id)
            updated["bounds"] = _bounds_for_geojson_geometry(geometry).to_list()
            updated["previewGeometry"] = geometry
            provenance_regions[region_id] = {
                "catalogFeatureId": catalog_id,
                "catalogPbfUrl": catalog_pbf,
            }
        updated_regions.append(updated)

    return {
        "previewGeometryProvenance": {
            "catalogUrl": catalog_url,
            "catalogSha256": catalog_sha256,
            "regions": provenance_regions,
        },
        "regions": updated_regions,
    }


def format_source_regions_json(document: dict[str, Any]) -> str:
    """Serialize with compact single-line bounds and previewGeometry to avoid diff churn."""
    lines: list[str] = ["{"]
    provenance = document.get("previewGeometryProvenance")
    if provenance is not None:
        prov_lines = json.dumps(provenance, indent=2, ensure_ascii=False).splitlines()
        lines.append(f'  "previewGeometryProvenance": {prov_lines[0]}')
        for prov_line in prov_lines[1:-1]:
            lines.append(f"  {prov_line}")
        lines.append(f"  {prov_lines[-1]},")

    lines.append('  "regions": [')
    regions = document["regions"]
    for region_idx, region in enumerate(regions):
        lines.append("    {")
        items = list(region.items())
        for key_idx, (key, value) in enumerate(items):
            comma = "," if key_idx + 1 < len(items) else ""
            if key == "bounds":
                rendered = "[" + ", ".join(json.dumps(v) for v in value) + "]"
            elif key == "previewGeometry":
                rendered = json.dumps(value, separators=(",", ":"), ensure_ascii=False)
            else:
                rendered = json.dumps(value, ensure_ascii=False)
            lines.append(f"      {json.dumps(key)}: {rendered}{comma}")
        region_comma = "," if region_idx + 1 < len(regions) else ""
        lines.append(f"    }}{region_comma}")
    lines.append("  ]")
    lines.append("}")
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Pin official Geofabrik polygons into map-platform/backend/config/source-regions.json."
    )
    parser.add_argument(
        "--catalog",
        type=Path,
        required=True,
        help="Path to a local downloaded Geofabrik index-v1.json file.",
    )
    parser.add_argument(
        "--config",
        type=Path,
        default=DEFAULT_CONFIG_PATH,
        help="Path to source-regions.json (default: %(default)s).",
    )
    parser.add_argument(
        "--catalog-url",
        default=DEFAULT_GEOFABRIK_INDEX_URL,
        help="Canonical catalog URL to record in provenance metadata.",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Verify config matches the catalog without modifying the file.",
    )
    args = parser.parse_args(argv)

    config_text = args.config.read_text(encoding="utf-8")
    config = json.loads(config_text)
    catalog_bytes = args.catalog.read_bytes()
    refreshed = build_refreshed_config(
        config,
        catalog_bytes,
        catalog_url=args.catalog_url,
    )
    rendered = format_source_regions_json(refreshed)

    if args.check:
        if config_text != rendered:
            print(f"{args.config} is out of date with {args.catalog}", file=sys.stderr)
            return 1
        print(f"{args.config} matches {args.catalog} ({refreshed['previewGeometryProvenance']['catalogSha256']})")
        return 0

    args.config.write_text(rendered, encoding="utf-8")
    print(f"Updated {args.config} from {args.catalog} ({refreshed['previewGeometryProvenance']['catalogSha256']})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
