from __future__ import annotations

import json
import re
from pathlib import Path
from typing import Protocol

from shapely.errors import ShapelyError
from shapely.geometry import box, shape

from .geometry import bbox_area_km2
from .models import Bounds, SourceRegion
from .source_cache import SourceCache


class SourceResolutionError(ValueError):
    """Raised when no configured OSM source can cover a requested area."""


class SourceProvider(Protocol):
    source_fallbacks: dict[str, str]

    def source_regions(self) -> list[SourceRegion]:
        ...


class SourceIndex:
    def __init__(
        self, regions: list[SourceRegion], fallback_provider: SourceProvider | None = None,
        *, source_cache: SourceCache | None = None,
    ):
        if not regions:
            raise SourceResolutionError("source index must contain at least one region")
        self.regions = regions
        self.fallback_provider = fallback_provider
        self.source_cache = source_cache

    @classmethod
    def from_json(
        cls, path: str | Path, fallback_provider: SourceProvider | None = None,
        *, source_cache: SourceCache | None = None,
    ) -> "SourceIndex":
        data = json.loads(Path(path).read_text())
        return cls(
            [SourceRegion.from_dict(region) for region in data["regions"]],
            fallback_provider=fallback_provider, source_cache=source_cache,
        )

    def to_dict(self, *, include_dynamic: bool = False) -> dict[str, object]:
        return {"regions": [region.to_dict() for region in self.all_regions(include_dynamic=include_dynamic)]}

    def all_regions(self, *, include_dynamic: bool = False) -> list[SourceRegion]:
        regions = list(self.regions)
        if include_dynamic and self.fallback_provider is not None:
            seen = {region.id for region in regions}
            regions.extend(region for region in self.fallback_provider.source_regions() if region.id not in seen)
        return regions

    def resolve_for_bounds(self, bounds: Bounds) -> SourceRegion:
        catalog = []
        overrides = {}
        if self.fallback_provider is not None:
            try:
                catalog = self.fallback_provider.source_regions()
            except SourceResolutionError:
                # The catalog has its own TTL and failure cooldown. Offline pins
                # remain usable without ever trusting a Geofabrik envelope alone.
                pass
            overrides = self.fallback_provider.source_fallbacks
        return select_source(bounds, self.regions, catalog, overrides, self.source_cache)


def extract_key(region: SourceRegion) -> tuple[str, str]:
    # The catalog can add a directory repeating the slug of a configured
    # Geofabrik extract. Preserve the full parent path when matching aliases.
    url = region.url
    if region.provider == "geofabrik" and url.startswith("https://download.geofabrik.de/"):
        url = re.sub(r"/([a-z0-9_-]+)/\1-latest\.osm\.pbf$", r"/\1-latest.osm.pbf", url)
    return region.provider, url


def select_source(
    bounds: Bounds, configured: list[SourceRegion], catalog: list[SourceRegion],
    overrides: dict[str, str], cache: SourceCache | None = None,
) -> SourceRegion:
    pins = {extract_key(region): region for region in configured}
    configured_ids = {region.id for region in configured}
    catalog_keys = {extract_key(region) for region in catalog}
    candidates: dict[str, SourceRegion] = {}
    aliases: dict[str, str] = {}
    for region in configured:
        # A current catalog polygon can narrow the coverage of a moving
        # extract since the offline polygon was recorded.
        if region.provider == "geofabrik" and not region.checksum and extract_key(region) in catalog_keys:
            continue
        if not contains_bounds(region.bounds, bounds):
            continue
        if region.preview_geometry is not None:
            if not geometry_covers(region.preview_geometry, bounds):
                continue
        elif region.provider == "geofabrik":
            continue
        candidates[region.id] = region

    for region in catalog:
        if not contains_bounds(region.bounds, bounds) or not geometry_covers(region.preview_geometry, bounds):
            continue
        pinned = pins.get(extract_key(region))
        if pinned is not None:
            # Keep configured identity, checksum and storage location. Never
            # extend configured coverage using a different snapshot.
            if contains_bounds(pinned.bounds, bounds) and (
                pinned.preview_geometry is None or geometry_covers(pinned.preview_geometry, bounds)
            ):
                candidates[pinned.id] = pinned
            aliases[region.id] = pinned.id
        elif region.id not in configured_ids:
            candidates[region.id] = region

    if not candidates:
        if sum(intersects_bounds(r.bounds, bounds) for r in configured) > 1:
            raise SourceResolutionError(
                "requested area crosses configured source regions; add a parent source or merge support"
            )
        raise SourceResolutionError("no configured source region covers the requested area")

    def geographic_key(region: SourceRegion):
        return bbox_area_km2(region.bounds), region.id

    choices = sorted(candidates.values(), key=geographic_key)
    selected = choices[0]
    if cache is not None and len(choices) > 1:
        hints = cache.selection_hints(choices)
        # Compare byte counts only against a measured baseline. A known
        # country file must never crowd out an unmeasured smaller region.
        if selected.id in hints:
            def io_cost(region: SourceRegion):
                hint = hints[region.id]
                # Every PBF must be scanned. Budget one additional transfer
                # when the snapshot is absent or due for revalidation.
                return (hint.bytes if hint.fresh else 2 * hint.bytes, hint.bytes, geographic_key(region))

            selected = min((r for r in choices if r.id in hints), key=io_cost)

    # Known incomplete extracts require their explicitly qualified parent.
    for child, parent in overrides.items():
        if aliases.get(child, child) == selected.id:
            replacement = candidates.get(aliases.get(parent, parent))
            if replacement is None:
                raise SourceResolutionError(
                    f"configured fallback for {child} does not cover the requested area"
                )
            return replacement
    return selected


def geometry_covers(geometry: dict, bounds: Bounds) -> bool:
    if not isinstance(geometry, dict) or geometry.get("type") not in ("Polygon", "MultiPolygon"):
        return False
    try:
        footprint = shape(geometry)
        return footprint.is_valid and footprint.covers(box(*bounds.to_list()))
    except (ShapelyError, KeyError, TypeError, ValueError, IndexError):
        return False


def contains_bounds(container: Bounds, child: Bounds) -> bool:
    return (
        container.min_lon <= child.min_lon
        and container.min_lat <= child.min_lat
        and container.max_lon >= child.max_lon
        and container.max_lat >= child.max_lat
    )


def intersects_bounds(a: Bounds, b: Bounds) -> bool:
    return not (
        a.max_lon <= b.min_lon
        or a.min_lon >= b.max_lon
        or a.max_lat <= b.min_lat
        or a.min_lat >= b.max_lat
    )
