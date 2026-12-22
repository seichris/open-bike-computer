import hashlib
import shutil
import subprocess
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch

from shapely.geometry import box, mapping

from map_platform.admin_fulfillment import SourceOperationConflict, SourceOperations
from map_platform.jobs import JobStore, MapJobService
from map_platform.models import Bounds, SourceRegion
from map_platform.pipeline import MapBuildPipeline, PipelinePaths
from map_platform.source_cache import (
    CachedSource, SourceCache, SourceCacheCancelled, SourceCacheError,
    SourceCacheStorageError, SourceSizeHint, source_file_revision,
)
from map_platform.source_merge import UnsafeMerge
from map_platform.sources import SourceIndex, SourceResolutionError, select_source


def region(name, west, east, south=-1, north=1):
    bounds = Bounds(west, south, east, north)
    return SourceRegion(
        name, "geofabrik", name, f"https://download.geofabrik.de/{name}-latest.osm.pbf",
        bounds, f"backend/data/source-pbf/{name}.osm.pbf",
        preview_geometry=mapping(box(*bounds.to_list())),
    )


class CombinedSourceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.cache = SourceCache(self.root, data_root=self.root)
        self.parent = region("parent", -4, 4, -4, 4)
        self.west = region("west", -1, 0.16)
        self.east = region("east", 0.14, 1)
        self.bounds = Bounds(0.1, 0.1, 0.2, 0.2)
        self.index = SourceIndex([self.parent, self.west, self.east])
        self.store = JobStore(self.root / "jobs")
        self.service = MapJobService(self.index, self.store)
        self.request = {"mode": "custom_bbox", "bbox": self.bounds.to_list()}
        self.pipeline = MapBuildPipeline(
            PipelinePaths(self.root, self.root / "work", self.root / "packs"),
            source_cache=self.cache,
        )

    def claim(self):
        job = self.service.create_job(self.request)
        return self.store.claim(job.job_id, "owner")

    def test_three_way_cover_stable_across_order_and_job_roundtrip(self):
        west = region("west", -1, 0.15)
        north = region("north", 0.15, 1, 0.15, 1)
        south = region("south", 0.15, 1, -1, 0.15)
        self.service.source_index = SourceIndex([west, north, south, self.parent])
        job = self.claim()
        selected = job.source_region
        self.assertEqual([p.id for p in selected.parts], ["north", "south", "west"])
        self.assertEqual(selected.fallback.id, "parent")
        self.assertNotIn("parts", job.to_dict()["sourceRegion"])
        self.assertNotIn("fallback", job.to_dict()["sourceRegion"])
        self.assertEqual(SourceIndex([south, north, west]).resolve_for_bounds(selected.bounds).id, selected.id)
        self.assertNotEqual(self.service.source_index.resolve_for_bounds(self.bounds).id, selected.id)
        self.assertEqual(self.store.get(job.job_id).source_region, selected)

    def test_uncovered_sliver_and_over_budget_fail_closed(self):
        for regions in [
            [self.west, region("gap", 0.160001, 1)],
            [region(f"part{i}", 0.10 + i * 0.02 - 0.001, 0.121 + i * 0.02) for i in range(5)],
        ]:
            with self.assertRaises(SourceResolutionError):
                SourceIndex(regions).resolve_for_bounds(self.bounds)
            self.assertEqual(SourceIndex(regions + [self.parent]).resolve_for_bounds(self.bounds), self.parent)

    def test_no_incomplete_child_unverified_rectangle_or_mixed_provider(self):
        for invalid in [replace(self.east, preview_geometry=None), replace(self.east, provider="other")]:
            result = SourceIndex([self.west, invalid, self.parent]).resolve_for_bounds(self.bounds)
            self.assertEqual(result, self.parent)
        result = select_source(self.bounds, [self.parent], [self.east, self.west], {"east": "parent"})
        self.assertEqual(result, self.parent)

    def test_cheaper_singles_and_resident_parts(self):
        measured = {"parent": SourceSizeHint(100, True),
                    "west": SourceSizeHint(40, False), "east": SourceSizeHint(40, False)}
        with patch.object(self.cache, "selection_hints", return_value=measured):
            self.index.source_cache = self.cache
            self.assertEqual(self.index.resolve_for_bounds(self.bounds), self.parent)
            measured.update(west=SourceSizeHint(40, True), east=SourceSizeHint(40, True))
            self.assertEqual(len(self.index.resolve_for_bounds(self.bounds).parts), 2)
        local = region("local", 0, 0.3)
        self.assertEqual(SourceIndex([self.west, self.east, local]).resolve_for_bounds(self.bounds), local)

    def test_fallback_is_durable_and_requires_claim_before_reservation(self):
        job = self.claim()
        with self.assertRaises(RuntimeError):
            self.store.use_source_fallback(job.job_id, worker_id="other", reason="failure")
        with patch.object(self.cache, "ensure", side_effect=SourceCacheError("unavailable")):
            self.pipeline.prepare_combined_source(job, self.store, "owner", lambda: False)
        self.assertEqual(job.source_region.id, self.parent.id)
        self.assertEqual(self.store.get(job.job_id).source_region, job.source_region)
        self.assertIn("source unavailable", self.store.get(job.job_id).events[-1]["message"])
        self.assertFalse(self.cache.metadata()["sources"])

    def test_reservation_cancellation_and_low_disk_never_trigger_parent_download(self):
        job = self.claim()
        with self.assertRaises(SourceCacheCancelled):
            self.pipeline.prepare_combined_source(job, self.store, "owner", lambda: True)
        with patch.object(self.cache, "ensure", side_effect=SourceCacheStorageError("reserve")):
            from map_platform.building_scope import BuildingScopeError
            with self.assertRaises(BuildingScopeError):
                self.pipeline.prepare_combined_source(job, self.store, "owner", lambda: False)
        job.build_cache_key = "a" * 64
        self.store.save(job)
        with self.assertRaises(RuntimeError):
            self.store.use_source_fallback(job.job_id, worker_id="owner", reason="failure")
        self.assertTrue(self.store.get(job.job_id).source_region.parts)

    def seed(self, part, data):
        path = self.cache._target_path(part)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        self.cache._record(CachedSource(
            part.id, path, len(data), hashlib.sha256(data).hexdigest(),
            "2026-01-01T00:00:00Z", source_url=part.url,
        ))
        return path

    def test_admin_cannot_delete_a_part_in_use(self):
        self.claim()
        path = self.seed(self.west, b"example")
        with self.assertRaisesRegex(SourceOperationConflict, "in use"):
            SourceOperations(self.service, self.cache)._source(self.west.id, source_file_revision(path))

    def test_different_snapshots_never_publish_or_replace_a_good_merge(self):
        job = self.claim()
        for part in job.source_region.parts:
            self.seed(part, part.id.encode())
        def simulate(args, **kwargs):
            if args[1] == "fileinfo":
                return "2026-01-01T00:00:00Z" if "east" in args[-1] else "2026-01-02T00:00:00Z"
            self.fail(args)
        with patch.object(self.pipeline, "_run_command", side_effect=simulate):
            with self.assertRaises(UnsafeMerge):
                self.pipeline._ensure_source_cached(job)
        self.assertFalse(self.cache._target_path(job.source_region).exists())
        self.assertNotIn(job.source_region.id, self.cache.metadata()["sources"])

    def seed_pbf(self, part, records):
        result = subprocess.run(
            ["osmium", "cat", "-F", "opl", "-", "-f", "pbf",
             "--output-header", "osmosis_replication_timestamp=2026-01-01T00:00:00Z"],
            input=records.encode(), capture_output=True, check=True,
        )
        self.seed(part, result.stdout)

    @unittest.skipUnless(shutil.which("osmium"), "requires osmium-tool")
    def test_real_merge_deduplicates_intersection_reuses_and_revalidates_inputs(self):
        job = self.claim()
        shared = "n2 v1 x0.15 y0.15\n"
        self.seed_pbf(self.west, "n1 v1 x0.12 y0.12\n" + shared + "w10 v1 Thighway=cycleway Nn1,n2\n")
        self.seed_pbf(self.east, shared + "n3 v1 x0.18 y0.18\nw11 v1 Thighway=cycleway Nn2,n3\n")
        first = self.pipeline._ensure_source_cached(job)
        ids = subprocess.check_output(["osmium", "cat", first.path, "-f", "opl"], text=True)
        self.assertEqual([line.split()[0] for line in ids.splitlines()], ["n1", "n2", "n3", "w10", "w11"])
        with patch.object(self.cache, "ensure", side_effect=AssertionError):
            self.assertEqual(self.pipeline._ensure_source_cached(job).sha256, first.sha256)
        self.seed_pbf(self.east, "n2 v2 x0.15 y0.15\nn3 v1 x0.18 y0.18\nw11 v1 Nn2,n3\n")
        with self.assertRaises(UnsafeMerge):
            self.pipeline._ensure_source_cached(job)
        self.assertEqual(hashlib.sha256(first.path.read_bytes()).hexdigest(), first.sha256)

    @unittest.skipUnless(shutil.which("osmium"), "requires osmium-tool")
    def test_dangling_cross_border_references_are_rejected(self):
        job = self.claim()
        self.seed_pbf(self.east, "n3 v1 x0.18 y0.18\n")
        for missing in ("w10 v1 Nn1,n999\n",
                        "w10 v1 Nn1,n2\nr12 v1 Ttype=multipolygon Mw10@outer,w999@inner\n"):
            self.seed_pbf(self.west, "n1 v1 x0.12 y0.12\nn2 v1 x0.13 y0.12\n" + missing)
            with self.assertRaises(UnsafeMerge):
                self.pipeline._ensure_source_cached(job)
            self.assertFalse(self.cache._target_path(job.source_region).exists())
