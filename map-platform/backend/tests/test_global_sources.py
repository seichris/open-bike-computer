import json
import os
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch

from shapely.geometry import box, mapping

from map_platform.geofabrik_sources import GeofabrikSourceProvider
from map_platform.jobs import JobStore, MapJobService
from map_platform.models import Bounds, SourceRegion
from map_platform.source_cache import SourceCache
from map_platform.sources import SourceIndex, SourceResolutionError


def extract(name, bounds, *, url=None):
    return SourceRegion(
        id=f"geofabrik-{name}", name=name, provider="geofabrik",
        url=url or f"https://download.geofabrik.de/{name}-latest.osm.pbf",
        bounds=Bounds(*bounds), local_path=f"backend/data/source-pbf/{name}.osm.pbf",
        preview_geometry=mapping(box(*bounds)),
    )


class GlobalSourceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.config = Path(__file__).resolve().parents[1] / "config/source-regions.json"
        self.outer = extract("parent", [-5, -5, 5, 5])
        self.inner = extract("child", [-1, -1, 1, 1])
        self.bounds = Bounds(0.1, 0.1, 0.2, 0.2)

    def provider(self, *regions, **kwargs):
        path = self.root / "catalog.json"
        path.write_text(json.dumps({"features": [
            {"properties": {"id": r.name, "name": r.name, "urls": {"pbf": r.url}},
             "geometry": r.preview_geometry} for r in regions
        ]}))
        return GeofabrikSourceProvider(cache_path=path, **kwargs)

    def test_smaller_catalog_sources_under_pinned_regions_across_countries(self):
        regions = [
            extract("brandenburg", [12, 52, 14, 53]),
            extract("berlin", [13.1, 52.4, 13.7, 52.65]),
            extract("oberbayern", [11, 47.8, 12, 48.5]),
            extract("taipei", [121.3, 24.9, 121.8, 25.3]),
        ]
        index = SourceIndex.from_json(self.config, fallback_provider=self.provider(*regions))
        service = MapJobService(index, JobStore(self.root / "jobs"))
        for name, bounds in [
            ("brandenburg", [12.93, 52.30, 13.79, 52.72]),
            ("berlin", [13.3, 52.45, 13.5, 52.58]),
            ("oberbayern", [11.45, 48.05, 11.75, 48.23]),
            ("taipei", [121.46, 25.0, 121.60, 25.1]),
        ]:
            with self.subTest(name=name):
                job = service.create_job({"mode": "custom_bbox", "bbox": bounds})
                self.assertEqual(service.store.get(job.job_id).source_region.id, "geofabrik-" + name)
                self.assertEqual(job.geometry.bounds.to_list(), bounds)

    def test_cross_border_and_polygon_hole_require_a_covering_parent(self):
        west = extract("west", [-1, -1, 0.12, 1])
        east = extract("east", [0.15, -1, 1, 1])
        hole = replace(self.inner, preview_geometry=mapping(
            box(-1, -1, 1, 1).difference(box(0.12, 0.12, 0.13, 0.13))))
        fallback = self.provider(west, east, hole)
        self.assertEqual(SourceIndex([self.outer], fallback).resolve_for_bounds(self.bounds), self.outer)
        with self.assertRaises(SourceResolutionError):
            SourceIndex([west, east], fallback).resolve_for_bounds(self.bounds)

    def test_canonical_url_keeps_pinned_identity_path_and_checksum(self):
        pinned = replace(self.outer, url="https://download.geofabrik.de/asia/parent-latest.osm.pbf",
                         checksum="a" * 64)
        alias = extract("alias", [-2, -2, 2, 2],
                        url="https://download.geofabrik.de/asia/parent/parent-latest.osm.pbf")
        index = SourceIndex([pinned], self.provider(alias))
        self.assertEqual(index.resolve_for_bounds(self.bounds), pinned)

    def test_moving_extract_respects_current_catalog_holes_and_offline_pin(self):
        changed = replace(self.inner, preview_geometry=mapping(
            box(-1, -1, 1, 1).difference(box(0.12, 0.12, 0.13, 0.13))))
        index = SourceIndex([self.inner], self.provider(changed, self.outer))
        self.assertEqual(index.resolve_for_bounds(self.bounds).id, self.outer.id)
        self.assertEqual(SourceIndex([self.inner]).resolve_for_bounds(self.bounds), self.inner)

    def test_catalog_preview_matches_an_unpinned_configured_url_alias(self):
        alias = replace(self.inner, url="https://download.geofabrik.de/child/child-latest.osm.pbf")
        provider = self.provider(alias)
        configured = replace(self.inner, preview_geometry=None)
        selected = SourceIndex([configured], provider).resolve_for_bounds(self.bounds)
        self.assertEqual(selected, configured)
        self.assertEqual(provider.preview_geometry_for_source(selected), provider.source_regions()[0].preview_geometry)

    def test_required_parent_override_cannot_be_undone_by_an_incomplete_child(self):
        provider = self.provider(self.inner, self.outer,
                                 source_fallbacks={self.inner.id: self.outer.id})
        self.assertEqual(SourceIndex([self.inner], provider).resolve_for_bounds(self.bounds).id,
                         self.outer.id)

    def test_complete_block_and_building_buffer_must_fit(self):
        for version, mode, edge in [(2, "chunked", 0.20), (3, "chunked", 0.225),
                                    (3, "legacy", 0.23), (3, "shadow", 0.23)]:
            child = extract("tight", [-1, -1, edge, 1])
            service = MapJobService(SourceIndex([child, self.outer]), JobStore(self.root / "jobs"),
                                    label_target2_enabled=True, building_target3_enabled=True)
            with self.subTest(version=version, mode=mode), patch.dict(
                os.environ, MAP_PLATFORM_BUILDING_PREPROCESSING_SCOPE_MODE=mode
            ):
                job = service.create_job({
                    "mode": "custom_bbox", "bbox": self.bounds.to_list(),
                    "target": {"renderer": "esp32-fmb", "rendererFormatVersion": version},
                    "labels": {"profileVersion": 1, "preferredLanguages": ["en"], "internationalFallback": "en"},
                })
                self.assertEqual(job.source_region.id, self.outer.id)
                self.assertEqual(job.geometry.bounds, self.bounds)

    def test_measured_download_sizes_and_cache_ties_do_not_mask_unknown_small_extracts(self):
        cache = SourceCache(self.root, data_root=self.root / "data")
        index = SourceIndex([self.outer], self.provider(self.inner), source_cache=cache)
        child = index.resolve_for_bounds(self.bounds)
        self.assertEqual(child.id, self.inner.id)
        sizes = {}

        def record(region, size, *, resident=True):
            path = cache._target_path(region)
            if resident:
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"x" * size)
            sizes[region.id] = {"path": str(path), "bytes": size, "sourceUrl": region.url}
            cache.metadata_path.write_text(json.dumps({"sources": sizes}))

        record(self.outer, 100)
        self.assertEqual(index.resolve_for_bounds(self.bounds), child)
        record(child, 120, resident=False)
        self.assertEqual(index.resolve_for_bounds(self.bounds), self.outer)
        record(child, 80, resident=False)
        self.assertEqual(index.resolve_for_bounds(self.bounds), self.outer)
        record(child, 20, resident=False)
        self.assertEqual(index.resolve_for_bounds(self.bounds), child)
        record(child, 100)
        self.assertEqual(index.resolve_for_bounds(self.bounds), child)
        record(child, 120)
        sizes[child.id]["sourceUrl"] += ".old"
        cache.metadata_path.write_text(json.dumps({"sources": sizes}))
        self.assertEqual(index.resolve_for_bounds(self.bounds), child)
        cache.metadata_path.write_text("invalid")
        self.assertEqual(index.resolve_for_bounds(self.bounds), child)

    def test_unchanged_idempotent_request_keeps_selected_snapshot_after_discovery_changes(self):
        provider = self.provider(self.outer)
        service = MapJobService(SourceIndex([self.outer], provider), JobStore(self.root / "jobs"))
        payload = {"mode": "custom_bbox", "bbox": self.bounds.to_list(),
                   "clientInstallationId": "install-a", "clientRequestId": "ride-trip-a"}
        first = service.create_job(dict(payload))
        service.source_index = SourceIndex([self.outer], self.provider(self.inner))
        retry = service.create_job(dict(payload))
        self.assertEqual(retry.job_id, first.job_id)
        self.assertEqual(retry.source_region.id, self.outer.id)
        other = service.create_job({**payload, "clientRequestId": "ride-trip-b"})
        self.assertEqual(other.source_region.id, self.inner.id)
