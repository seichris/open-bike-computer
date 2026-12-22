from __future__ import annotations

import hashlib
import json
import re
from dataclasses import replace
from pathlib import Path
from typing import Protocol

from shapely.errors import ShapelyError
from shapely.geometry import box, shape
from shapely.geometry.base import BaseGeometry

from .geometry import bbox_area_km2
from .models import Bounds, SourceRegion
from .source_cache import SourceCache, SourceSizeHint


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


# Bound work on the request path even for deeply nested catalogs.
MAX_PARTS = 4
MAX_PARTIAL_CANDIDATES = 16


def _combined_region(
    bounds: Bounds, parts: tuple[SourceRegion, ...], fallback: SourceRegion | None,
) -> SourceRegion:
    parts = tuple(sorted(parts, key=lambda r: r.id))
    identity = json.dumps(
        ["combined-v1", bounds.to_list(), [part.to_dict() for part in parts]],
        sort_keys=True, separators=(",", ":"), allow_nan=False,
    )
    key = hashlib.sha256(identity.encode()).hexdigest()
    return SourceRegion(
        id=f"combined-{key}", name=" + ".join(part.name for part in parts)[:256],
        provider="geofabrik", url="https://download.geofabrik.de/", bounds=bounds,
        local_path=f"backend/data/source-pbf/combined/{key}.osm.pbf",
        parts=tuple(replace(r, preview_geometry=None) for r in parts),
        fallback=replace(fallback, preview_geometry=None) if fallback else None,
    )


def _coverage(region: SourceRegion, bounds: Bounds, window: BaseGeometry) -> BaseGeometry | None:
    if not intersects_bounds(region.bounds, bounds):
        return None
    geometry = region.preview_geometry
    if not isinstance(geometry, dict) or geometry.get("type") not in ("Polygon", "MultiPolygon"):
        return None
    footprint = shape(geometry)
    if not footprint.is_valid or footprint.is_empty:
        return None
    if contains_bounds(region.bounds, bounds):
        return window if footprint.covers(window) else footprint.intersection(window)
    return footprint.intersection(window).intersection(box(*region.bounds.to_list()))


def _cost(
    regions: tuple[SourceRegion, ...], hints: dict[str, SourceSizeHint], *, measured: bool,
):
    # A local snapshot still costs one scan. Missing or stale data
    # also costs a transfer. Never add byte counts to geographic areas.
    sizes = [(hints[r.id].bytes if measured else bbox_area_km2(r.bounds)) for r in regions]
    return (
        sum(size if r.id in hints and hints[r.id].fresh else 2 * size
            for r, size in zip(regions, sizes)),
        sum(sizes), len(regions), tuple(sorted(r.id for r in regions)),
    )


def _find_cover(
    window: BaseGeometry, partial: dict[str, tuple[SourceRegion, BaseGeometry]],
    selected: SourceRegion | None, hints: dict[str, SourceSizeHint],
) -> tuple[SourceRegion, ...]:
    # Every valid cover must contain the next uncovered point. Branch only
    # on those polygons and prove coverage of the entire rectangle at the end.
    measured = all(key in hints for key in partial) and (not selected or selected.id in hints)
    remaining = sorted(
        partial.values(), key=lambda p: _cost((p[0],), hints, measured=measured),
    )[:MAX_PARTIAL_CANDIDATES]
    best = _cost((selected,), hints, measured=measured) if selected else None
    winner = ()
    seen = set()

    def search(uncovered, parts):
        nonlocal best, winner
        point = uncovered.representative_point()
        for region, footprint in remaining:
            if (any(p.id == region.id or p.local_path == region.local_path for p in parts)
                    or not footprint.covers(point)):
                continue
            group = (*parts, region)
            score = _cost(group, hints, measured=measured)
            if score in seen or (best is not None and score >= best):
                continue
            seen.add(score)
            gap = uncovered.difference(footprint)
            if gap.is_empty:
                best, winner = score, group
            elif len(group) < MAX_PARTS:
                search(gap, group)

    try:
        search(window, ())
    except ShapelyError:
        winner = ()
    return winner


def select_source(
    bounds: Bounds, configured: list[SourceRegion], catalog: list[SourceRegion],
    overrides: dict[str, str], cache: SourceCache | None = None,
) -> SourceRegion:
    window = box(*bounds.to_list())
    pins = {extract_key(region): region for region in configured}
    configured_ids = {region.id for region in configured}
    catalog_keys = {extract_key(region) for region in catalog}
    candidates = {}
    partial = {}
    aliases = {}

    def add(region, current=None):
        if not intersects_bounds(region.bounds, bounds):
            return
        if region.preview_geometry is None and region.provider != "geofabrik":
            if contains_bounds(region.bounds, bounds):
                candidates[region.id] = region
            return
        try:
            if current is None or (region.checksum and region.preview_geometry is not None):
                covered = _coverage(region, bounds, window)
            else:
                covered = _coverage(current, bounds, window)
                if covered is not None:
                    if region.preview_geometry is not None:
                        pinned = _coverage(region, bounds, window)
                        if pinned is None:
                            return
                        covered = covered.intersection(pinned)
                    else:
                        covered = covered.intersection(box(*region.bounds.to_list()))
            if covered is None or covered.is_empty:
                return
            if covered.covers(window):
                candidates[region.id] = region
            elif (region.provider == "geofabrik" and region.local_path and covered.area > 0
                  and region.url.startswith("https://download.geofabrik.de/")
                  and region.license == "ODbL-1.0"):
                partial[region.id] = (region, covered)
        except (ShapelyError, KeyError, TypeError, ValueError, IndexError):
            return

    for region in configured:
        if region.provider != "geofabrik" or extract_key(region) not in catalog_keys:
            add(region)
    for region in catalog:
        pinned = pins.get(extract_key(region))
        if pinned is not None:
            aliases[region.id] = pinned.id
            add(pinned, region)
        elif region.id not in configured_ids:
            add(region)

    def geographic_key(region):
        return bbox_area_km2(region.bounds), region.id

    choices = sorted(candidates.values(), key=geographic_key)
    selected = choices[0] if choices else None
    all_regions = choices + [r for r, _ in partial.values()]
    hints = cache.selection_hints(all_regions) if cache and len(all_regions) > 1 else {}

    if selected and selected.id in hints:
        selected = min(
            (r for r in choices if r.id in hints),
            key=lambda r: (_cost((r,), hints, measured=True)[:2], geographic_key(r)),
        )

    for child, parent in overrides.items():
        child_id = aliases.get(child, child)
        partial.pop(child_id, None)
        if selected and child_id == selected.id:
            replacement = candidates.get(aliases.get(parent, parent))
            if replacement is None:
                raise SourceResolutionError(
                    f"configured fallback for {child} does not cover the requested area"
                )
            return replacement

    if len(partial) >= 2:
        winner = _find_cover(window, partial, selected, hints)
        if winner:
            return _combined_region(bounds, winner, selected)
    if selected:
        return selected
    if sum(intersects_bounds(r.bounds, bounds) for r in configured) > 1:
        raise SourceResolutionError("requested area crosses configured source regions without complete coverage")
    raise SourceResolutionError("no configured source region covers the requested area")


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
