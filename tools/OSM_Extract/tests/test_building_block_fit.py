"""Adaptive fitting of one block's building records to the FMB v4 limits.

The fixtures are representative boundary cases, not the production England or
Cuba sources: a London-like terrace block (many touching row houses with the
same estimated height) just over the 12,288 record limit, and a block of
detached buildings that cannot be coalesced.
"""

import hashlib
import json
import math
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

from shapely.geometry import Polygon
from shapely.ops import unary_union


ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
# The block-cache CLI test borrows a helper from a sibling test module.
sys.path.insert(0, str(ROOT / "tests"))

from building_height import HeightProvenance  # noqa: E402
from building_pipeline import (  # noqa: E402
    BUILDING_FLAG_FLAT_BASE,
    COALESCED_BUILDING_MAXIMUM_POINTS,
    FIRMWARE_RENDERED_BUILDING_MAXIMUM_POINTS,
    building_block_stats,
    building_record_point_count,
    coalesce_touching_building_records,
    fit_block_building_records,
)
from map_format import (  # noqa: E402
    MAX_BLOCK_BUILDINGS,
    MAX_BUILDING_RINGS,
    MapFormatLimitError,
    encode_building_section,
)


def record(
    x0,
    y0,
    width,
    depth,
    *,
    height_dm=85,
    provenance=HeightProvenance.CLASS_DEFAULT,
    flags=0,
    walls=None,
    key=None,
):
    points = [(x0, y0), (x0 + width, y0), (x0 + width, y0 + depth), (x0, y0 + depth)]
    return {
        "type_id": 100,
        "flags": flags,
        "provenance": int(provenance),
        "height_dm": height_dm,
        "minimum_height_dm": 0,
        "bbox": (x0, y0, x0 + width, y0 + depth),
        "rings": [
            {
                "flags": 0,
                "points": points,
                "walls": list(walls) if walls is not None else (
                    [False] * 4 if flags & BUILDING_FLAG_FLAT_BASE else [True] * 4
                ),
            }
        ],
        "source_key": key or f"w{x0}_{y0}",
    }


def sorted_records(records):
    return sorted(
        records,
        key=lambda item: (item["bbox"], item["height_dm"], item["source_key"], item["flags"]),
    )


def terrace_block(houses, *, house_width=5, depth=9, street=6, houses_per_row=60):
    """Rows of touching houses separated by streets, like a London terrace."""
    records = []
    for index in range(houses):
        row, column = divmod(index, houses_per_row)
        x0 = 10 + column * house_width
        y0 = 10 + row * (depth + street)
        records.append(record(x0, y0, house_width, depth, key=f"w{index:06d}"))
    return sorted_records(records)


def stats_for(records):
    return building_block_stats(records, dropped_hole_count=0)


def footprint(records):
    return unary_union(
        [
            Polygon(
                item["rings"][0]["points"],
                [ring["points"] for ring in item["rings"][1:]],
            )
            for item in records
        ]
    )


class FitBlockBuildingRecordsTests(unittest.TestCase):
    def test_block_within_limits_is_returned_unchanged(self):
        records = terrace_block(120)
        stats = stats_for(records)
        fitted, fitted_stats, report = fit_block_building_records(
            records, stats, allow_dense=False, min_x=0, min_y=0
        )
        self.assertIs(fitted, records)
        self.assertIs(fitted_stats, stats)
        self.assertIsNone(report)

    def test_dense_terrace_block_is_coalesced_without_losing_footprint(self):
        records = terrace_block(MAX_BLOCK_BUILDINGS + 712)
        stats = stats_for(records)
        with self.assertRaises(MapFormatLimitError):
            encode_building_section(records)

        fitted, fitted_stats, report = fit_block_building_records(
            records, stats, allow_dense=False, min_x=-4096, min_y=6664192
        )

        self.assertLessEqual(len(fitted), MAX_BLOCK_BUILDINGS)
        self.assertEqual(report["recordsBefore"], MAX_BLOCK_BUILDINGS + 712)
        self.assertEqual(report["recordsAfter"], len(fitted))
        self.assertEqual(report["blockMinX"], -4096)
        self.assertEqual(report["blockMinY"], 6664192)
        self.assertGreater(report["coalescedRecordCount"], 0)
        self.assertLess(report["pointsAfter"], report["pointsBefore"])
        # Same footprint, same heights: nothing dropped or simplified.
        self.assertTrue(footprint(fitted).equals(footprint(records)))
        self.assertAlmostEqual(footprint(fitted).area, footprint(records).area)
        self.assertEqual({item["height_dm"] for item in fitted}, {85})
        # Every record stays drawable on the device.
        for item in fitted:
            points = sum(len(ring["points"]) for ring in item["rings"])
            self.assertLessEqual(points, COALESCED_BUILDING_MAXIMUM_POINTS)
            self.assertLess(points, FIRMWARE_RENDERED_BUILDING_MAXIMUM_POINTS)
            self.assertLessEqual(len(item["rings"]), MAX_BUILDING_RINGS)
            # Terrace outlines are all facades: every remaining edge is a wall.
            self.assertTrue(all(all(ring["walls"]) for ring in item["rings"]))
        # Statistics match the records, and provenance still sums to records.
        # The block keeps its coalescing counters so a cache hit reports them.
        self.assertEqual(
            fitted_stats,
            {
                **stats_for(fitted),
                "coalescedRecordCount": report["coalescedRecordCount"],
                "coalescedSourceRecordCount": report["coalescedSourceRecordCount"],
            },
        )
        self.assertEqual(fitted_stats["classDefaultHeightCount"], len(fitted))
        section, metadata = encode_building_section(fitted)
        self.assertEqual(metadata["buildings"], len(fitted))
        self.assertEqual(metadata["buildingPoints"], building_record_point_count(fitted))
        self.assertGreater(len(section), 0)

    def test_coalescing_is_deterministic(self):
        records = terrace_block(900)
        first = coalesce_touching_building_records(records)
        second = coalesce_touching_building_records(list(reversed(records))[::-1])
        self.assertEqual(first, second)

    def test_only_identical_heights_and_metadata_are_merged(self):
        left = record(0, 0, 5, 9, height_dm=85, key="w1")
        taller = record(5, 0, 5, 9, height_dm=120, key="w2")
        other_provenance = record(10, 0, 5, 9, provenance=HeightProvenance.LEVELS, key="w3")
        part = record(15, 0, 5, 9, flags=1, key="w4")
        same = record(20, 0, 5, 9, key="w5")
        detached_same = record(40, 0, 5, 9, key="w6")
        records = sorted_records([left, taller, other_provenance, part, same, detached_same])
        merged, merged_records, merged_sources = coalesce_touching_building_records(records)
        self.assertEqual((merged_records, merged_sources), (0, 0))
        self.assertEqual(merged, records)

    def test_overlapping_buildings_are_not_merged(self):
        records = sorted_records([record(0, 0, 10, 10, key="w1"), record(5, 0, 10, 10, key="w2")])
        merged, merged_records, _ = coalesce_touching_building_records(records)
        self.assertEqual(merged_records, 0)
        self.assertEqual(merged, records)

    def test_a_building_overlapping_an_earlier_member_is_not_merged(self):
        # w3 lies inside w1 and shares a wall with w2. Once w1 and w2 merge,
        # w3 overlaps the merged footprint, so it must stay a separate record.
        records = sorted_records(
            [
                record(0, 0, 10, 10, key="w1"),
                record(10, 0, 10, 10, key="w2"),
                record(5, 2, 5, 6, key="w3"),
            ]
        )
        merged, merged_records, merged_sources = coalesce_touching_building_records(records)
        self.assertEqual((merged_records, merged_sources), (1, 2))
        self.assertEqual(sorted(item["source_key"] for item in merged), ["w1+1", "w3"])

    def test_cache_accepts_consistent_coalescing_counters_only(self):
        from building_block_cache import BuildingBlockCache, BuildingBlockCacheError

        records = terrace_block(120)
        plain = {**stats_for(records), "sectionBytes": 64}
        self.assertEqual(BuildingBlockCache._validate_stats(plain, 64), plain)
        coalesced = {**plain, "coalescedRecordCount": 2, "coalescedSourceRecordCount": 120}
        self.assertEqual(BuildingBlockCache._validate_stats(coalesced, 64), coalesced)
        for invalid in (
            {**plain, "coalescedRecordCount": 2},
            {**plain, "coalescedRecordCount": 0, "coalescedSourceRecordCount": 0},
            {**plain, "coalescedRecordCount": 2, "coalescedSourceRecordCount": 3},
            {**plain, "coalescedRecordCount": 121, "coalescedSourceRecordCount": 300},
            {**plain, "somethingElse": 1},
        ):
            with self.assertRaises(BuildingBlockCacheError):
                BuildingBlockCache._validate_stats(invalid, 64)

    def test_wall_flags_follow_the_source_edges(self):
        # The second house is cut by the block edge on its right: that clip
        # edge has no wall and must keep none after coalescing.
        left = record(0, 0, 5, 9, key="w1")
        right = record(5, 0, 5, 9, walls=[True, False, True, True], key="w2")
        merged, merged_records, merged_sources = coalesce_touching_building_records(
            sorted_records([left, right])
        )
        self.assertEqual((merged_records, merged_sources), (1, 2))
        ring = merged[0]["rings"][0]
        self.assertEqual(ring["points"], [(0, 0), (10, 0), (10, 9), (0, 9)])
        self.assertEqual(ring["walls"], [True, False, True, True])
        self.assertEqual(merged[0]["source_key"], "w1+1")

    def test_courtyard_becomes_a_hole_ring(self):
        records = sorted_records(
            [
                record(0, 0, 30, 10, key="south"),
                record(0, 20, 30, 10, key="north"),
                record(0, 10, 10, 10, key="west"),
                record(20, 10, 10, 10, key="east"),
            ]
        )
        merged, merged_records, _ = coalesce_touching_building_records(records)
        self.assertEqual(merged_records, 1)
        rings = merged[0]["rings"]
        self.assertEqual([ring["flags"] for ring in rings], [0, 1])
        self.assertTrue(footprint(merged).equals(footprint(records)))
        encode_building_section(merged)

    def test_flat_base_outlines_keep_no_walls(self):
        records = sorted_records(
            [
                record(0, 0, 5, 9, flags=BUILDING_FLAG_FLAT_BASE, key="w1"),
                record(5, 0, 5, 9, flags=BUILDING_FLAG_FLAT_BASE, key="w2"),
            ]
        )
        merged, merged_records, _ = coalesce_touching_building_records(records)
        self.assertEqual(merged_records, 1)
        self.assertFalse(any(merged[0]["rings"][0]["walls"]))
        encode_building_section(merged)

    def test_merged_records_respect_the_point_cap(self):
        # A long row of sawtooth houses: each adds points, so the row is
        # split into several records instead of one oversized record.
        records = []
        for index in range(200):
            x0 = index * 4
            points = [(x0, 0), (x0 + 4, 0), (x0 + 4, 9), (x0 + 2, 12), (x0, 9)]
            records.append(
                {
                    **record(x0, 0, 4, 9, key=f"w{index:04d}"),
                    "bbox": (x0, 0, x0 + 4, 12),
                    "rings": [{"flags": 0, "points": points, "walls": [True] * 5}],
                }
            )
        merged, merged_records, merged_sources = coalesce_touching_building_records(
            sorted_records(records), maximum_record_points=64
        )
        self.assertGreater(merged_records, 1)
        self.assertEqual(merged_sources, 200)
        for item in merged:
            self.assertLessEqual(sum(len(ring["points"]) for ring in item["rings"]), 64)
        self.assertTrue(footprint(merged).equals(footprint(records)))
        with self.assertRaises(ValueError):
            coalesce_touching_building_records(
                records, maximum_record_points=FIRMWARE_RENDERED_BUILDING_MAXIMUM_POINTS
            )

    def test_block_still_over_the_limit_fails_with_a_typed_diagnostic(self):
        # Detached houses with gaps cannot be coalesced.
        records = sorted_records(
            [
                record(10 + (index % 110) * 7, 10 + (index // 110) * 12, 5, 9, key=f"w{index:06d}")
                for index in range(MAX_BLOCK_BUILDINGS + 3)
            ]
        )
        with self.assertRaises(MapFormatLimitError) as raised:
            fit_block_building_records(
                records, stats_for(records), allow_dense=False, min_x=-8192, min_y=4096
            )
        self.assertEqual(raised.exception.code, "building_artifact_too_large")
        self.assertEqual(
            raised.exception.diagnostic(),
            {
                "subtype": "building_records",
                "measured": MAX_BLOCK_BUILDINGS + 3,
                "measuredBeforeCoalescing": MAX_BLOCK_BUILDINGS + 3,
                "limit": MAX_BLOCK_BUILDINGS,
                "block": [-8192, 4096],
            },
        )


class DenseBlockExtractionCLITests(unittest.TestCase):
    """Run extract_features.py end to end on one synthetic dense block."""

    HOST_FONTS = (
        pathlib.Path("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"),
        pathlib.Path("/System/Library/Fonts/Supplemental/Arial Unicode.ttf"),
    )
    EARTH_RADIUS_METERS = 6_378_137

    def write_block_features(self, root, *, gap_meters, count=12_400):
        features = []
        for index in range(count):
            row, column = divmod(index, 60)
            x0 = 100 + column * (5 + gap_meters)
            y0 = 100 + row * 15
            ring = [[x0, y0], [x0 + 5, y0], [x0 + 5, y0 + 9], [x0, y0 + 9], [x0, y0]]
            features.append(
                {
                    "type": "Feature",
                    "properties": {
                        "osm_way_id": 1000 + index,
                        "building": "house",
                        "other_tags": '"height"=>"8"',
                    },
                    "geometry": {"type": "MultiPolygon", "coordinates": [[ring]]},
                }
            )
        (root / "f_polygons.geojson").write_text(
            json.dumps({"type": "FeatureCollection", "features": features})
        )
        (root / "f_lines.geojson").write_text(
            json.dumps({"type": "FeatureCollection", "features": []})
        )
        self.write_relations(root, None)
        return count

    @staticmethod
    def write_relations(root, closure_audit):
        value = {
            "schemaVersion": 1,
            "partParents": {},
            "relations": 0,
            "ambiguousParts": 0,
        }
        if closure_audit is not None:
            value["closureAudit"] = closure_audit
        (root / "f_building_relations.json").write_text(json.dumps(value))

    def extract(self, root, output, *extra):
        font = next((path for path in self.HOST_FONTS if path.is_file()), None)
        if font is None:
            self.skipTest("host font fixture is unavailable")
        radius = self.EARTH_RADIUS_METERS

        def latitude(y):
            return math.degrees(2 * math.atan(math.exp(y / radius)) - math.pi / 2)

        result = subprocess.run(
            [
                sys.executable,
                str(ROOT / "scripts" / "extract_features.py"),
                str(math.degrees(50 / radius)),
                str(latitude(50)),
                str(math.degrees(4000 / radius)),
                str(latitude(3900)),
                str(root / "f"),
                str(output),
                "--renderer-format",
                "3",
                "--preferred-language",
                "en",
                *extra,
            ],
            cwd=ROOT / "scripts",
            env=dict(
                os.environ,
                OBC_LABEL_LATIN_FONT=str(font),
                OBC_LABEL_CJK_FONT=str(font),
            ),
            text=True,
            capture_output=True,
            check=False,
        )
        markers = {}
        for line in result.stdout.splitlines():
            name, separator, value = line.partition(":")
            if separator and name in {
                "BUILDING_BLOCK_COALESCED",
                "BUILDING_PREPROCESS_FAILURE",
                "BUILDING_STATS",
            }:
                markers[name] = json.loads(value)
        blocks = sorted(output.rglob("*.fmb"))
        return result, markers, blocks

    def assert_coalesced_stats(self, stats, report):
        self.assertEqual(stats["recordCount"], report["recordsAfter"])
        self.assertEqual(stats["coalescedBlockCount"], 1)
        self.assertEqual(stats["coalescedRecordCount"], report["coalescedRecordCount"])
        self.assertEqual(
            stats["coalescedSourceRecordCount"], report["coalescedSourceRecordCount"]
        )
        # The backend manifest requires provenance counts to sum to records.
        self.assertEqual(
            sum(
                stats[key]
                for key in (
                    "explicitHeightCount",
                    "levelsHeightCount",
                    "inheritedHeightCount",
                    "localMedianHeightCount",
                    "classDefaultHeightCount",
                )
            ),
            stats["recordCount"],
        )

    def test_dense_terrace_block_is_published_with_a_coalescing_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            self.write_block_features(root, gap_meters=0)
            result, markers, blocks = self.extract(root, root / "map")
            self.assertEqual(
                result.returncode, 0, result.stdout[-2000:] + result.stderr[-2000:]
            )
            report = markers["BUILDING_BLOCK_COALESCED"]
            self.assertEqual(report["blockMinX"], 0)
            self.assertEqual(report["blockMinY"], 0)
            self.assertEqual(report["recordsBefore"], 12_400)
            self.assertEqual(report["coalescedSourceRecordCount"], 12_400)
            self.assertLessEqual(report["recordsAfter"], 12_288)
            self.assert_coalesced_stats(markers["BUILDING_STATS"], report)
            self.assertEqual([block.read_bytes()[:4] for block in blocks], [b"FMB\x04"])

    def test_detached_block_over_the_limit_fails_with_the_block_diagnostic(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            self.write_block_features(root, gap_meters=2)
            result, markers, blocks = self.extract(root, root / "map")
            self.assertEqual(
                result.returncode, 2, result.stdout[-2000:] + result.stderr[-2000:]
            )
            self.assertEqual(
                markers["BUILDING_PREPROCESS_FAILURE"],
                {
                    "code": "building_artifact_too_large",
                    "message": "building record count exceeds FMB v4 limits",
                    "diagnostic": {
                        "subtype": "building_records",
                        "measured": 12_400,
                        "limit": 12_288,
                        "measuredBeforeCoalescing": 12_400,
                        "block": [0, 0],
                    },
                },
            )
            self.assertNotIn("BUILDING_BLOCK_COALESCED", markers)
            self.assertEqual(blocks, [])

    def test_block_cache_hit_still_reports_the_coalescing(self):
        """The production path: scoped build into the block cache, then a hit."""
        from building_calibration_cache import (
            CalibrationCache,
            CalibrationIdentity,
            canonical_json,
        )
        from building_pipeline import load_rules
        from test_target3_cli import write_block_cache_identity

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            count = self.write_block_features(root, gap_meters=0)
            rules, rules_sha = load_rules(ROOT / "conf" / "building_height_rules.yaml")
            source_sha = "1" * 64
            calibration = CalibrationCache(
                root / "calibration",
                CalibrationIdentity(
                    source_snapshot_sha256=source_sha,
                    rules_sha256=rules_sha,
                    building_profile_version=1,
                    cell_size_meters=rules.cell_size_meters,
                    halo_cells=rules.halo_cells,
                    minimum_samples=rules.minimum_samples,
                ),
            )
            sample_cells = [(x, y) for x in range(-1, 2) for y in range(-1, 2)]
            calibration.materialize_cells(sample_cells, {})
            cache_identity = write_block_cache_identity(
                root,
                source_sha,
                rules_sha,
                calibration.key,
                calibration.key_root / "manifest.json",
            )
            scope = {
                "schemaVersion": 1,
                "policy": {
                    "policyVersion": 5,
                    "blockGridVersion": 1,
                    "blockSizeMeters": 4096,
                    "selectionSemantics": "complete_blocks_no_selection_edge_clipping",
                    "geometryBufferMeters": 256,
                    "relationRetryBufferMeters": 512,
                    "maxGeometryBufferMeters": 2048,
                },
                "outputBlocks": [{"x": 0, "y": 0, "boundsMeters": [0, 0, 4096, 4096]}],
                "calibration": {
                    "cellSizeMeters": rules.cell_size_meters,
                    "haloCells": rules.halo_cells,
                    "minimumSamples": rules.minimum_samples,
                    "sampleCells": [list(cell) for cell in sample_cells],
                },
            }
            scope_sha = hashlib.sha256(canonical_json(scope)).hexdigest()
            scope_path = root / "scope-plan.json"
            scope_path.write_bytes(
                canonical_json({**scope, "scopePlanSha256": scope_sha}) + b"\n"
            )
            self.write_relations(
                root,
                {
                    "closureRelationCount": 0,
                    "closureWayCount": count,
                    "closureNodeCount": 5 * count,
                    "relationRetryCount": 0,
                    "candidateCount": count,
                    "sourceIndexKey": "2" * 64,
                    "sourceSnapshotSha256": source_sha,
                    "scopePlanSha256": scope_sha,
                },
            )
            selection = root / "selection.geojson"
            radius = self.EARTH_RADIUS_METERS
            west = math.degrees(400 / radius)
            east = math.degrees(600 / radius)
            selection.write_text(
                json.dumps(
                    {
                        "type": "Polygon",
                        "coordinates": [[
                            [west, 0.0005], [east, 0.0005], [east, 0.0010],
                            [west, 0.0010], [west, 0.0005],
                        ]],
                    }
                )
            )
            scoped = (
                "--scope-plan", str(scope_path),
                "--selection-geometry", str(selection),
                "--calibration-manifest", str(calibration.key_root / "manifest.json"),
                "--calibration-source-sha256", source_sha,
                "--building-block-cache-root", str(root / "block-cache"),
                "--building-block-cache-identity", str(cache_identity),
            )
            cold, cold_markers, cold_blocks = self.extract(root, root / "cold", *scoped)
            self.assertEqual(cold.returncode, 0, cold.stdout[-2000:] + cold.stderr[-2000:])
            report = cold_markers["BUILDING_BLOCK_COALESCED"]
            self.assertEqual(cold_markers["BUILDING_STATS"]["blockCache"]["builtCount"], 1)
            self.assert_coalesced_stats(cold_markers["BUILDING_STATS"], report)

            warm, warm_markers, warm_blocks = self.extract(root, root / "warm", *scoped)
            self.assertEqual(warm.returncode, 0, warm.stdout[-2000:] + warm.stderr[-2000:])
            warm_stats = warm_markers["BUILDING_STATS"]
            self.assertEqual(warm_stats["blockCache"]["initialHitCount"], 1)
            self.assertEqual(warm_stats["blockCache"]["builtCount"], 0)
            self.assertNotIn("BUILDING_BLOCK_COALESCED", warm_markers)
            self.assert_coalesced_stats(warm_stats, report)
            self.assertEqual(
                [block.read_bytes() for block in cold_blocks],
                [block.read_bytes() for block in warm_blocks],
            )


if __name__ == "__main__":
    unittest.main()
