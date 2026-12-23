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
    BUILDING_PAGE_TARGET_BYTES,
    BUILDING_PAGE_TARGET_POINTS,
    BUILDING_PAGE_TARGET_RECORDS,
    coalesce_touching_building_records,
    encoded_building_record_bytes,
    fit_block_building_records,
    page_building_records,
)
from map_format import (  # noqa: E402
    MAX_BLOCK_BUILDINGS,
    MAX_BUILDING_PAGES,
    MAX_BUILDING_POINTS,
    MAX_BUILDING_RINGS,
    MAX_DENSE_BLOCK_BUILDINGS,
    MapFormatError,
    MapFormatLimitError,
    building_pages_metadata,
    encode_building_pages,
    encode_building_section,
)
import map_format  # noqa: E402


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
        fitted, fitted_stats, report, pages = fit_block_building_records(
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

        fitted, fitted_stats, report, pages = fit_block_building_records(
            records, stats, allow_dense=False, min_x=-4096, min_y=6664192
        )

        self.assertLessEqual(len(fitted), MAX_BLOCK_BUILDINGS)
        self.assertEqual(report["recordsBefore"], MAX_BLOCK_BUILDINGS + 712)
        self.assertEqual(report["recordsAfter"], len(fitted))
        self.assertEqual(report["blockMinX"], -4096)
        self.assertEqual(report["blockMinY"], 6664192)
        self.assertEqual(report["tier"], "standard")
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


    def detached_block(self, count):
        # Detached houses with gaps, like southern Havana: nothing coalesces.
        return sorted_records(
            [
                record(10 + (index % 140) * 7, 10 + (index // 140) * 12, 5, 9, key=f"w{index:06d}")
                for index in range(count)
            ]
        )

    def test_dense_tier_keeps_every_original_record_when_permitted(self):
        records = self.detached_block(MAX_BLOCK_BUILDINGS + 500)
        stats = stats_for(records)
        fitted, fitted_stats, report, pages = fit_block_building_records(
            records, stats, allow_dense=True, min_x=-9170944, min_y=2637824
        )
        self.assertIs(fitted, records)
        self.assertEqual(fitted_stats, stats)
        self.assertIsNone(pages)
        self.assertEqual(report["tier"], "dense")
        self.assertEqual(report["recordsAfter"], MAX_BLOCK_BUILDINGS + 500)
        self.assertEqual(report["coalescedRecordCount"], 0)
        section, metadata = encode_building_section(fitted, allow_dense=True)
        self.assertEqual(metadata["buildings"], MAX_BLOCK_BUILDINGS + 500)
        with self.assertRaises(MapFormatLimitError):
            encode_building_section(fitted, allow_dense=False)

    def test_standard_tier_is_preferred_even_when_dense_is_permitted(self):
        # A terrace that coalesces under the standard limit stays readable by
        # every firmware instead of becoming a dense block.
        records = terrace_block(MAX_BLOCK_BUILDINGS + 712)
        fitted, fitted_stats, report, pages = fit_block_building_records(
            records, stats_for(records), allow_dense=True, min_x=0, min_y=0
        )
        self.assertEqual(report["tier"], "standard")
        self.assertLessEqual(len(fitted), MAX_BLOCK_BUILDINGS)
        self.assertGreater(fitted_stats["coalescedRecordCount"], 0)

    def test_dense_tier_falls_back_to_coalesced_records(self):
        # Over the dense limit as mapped, but terraces bring it under it.
        terrace = terrace_block(9_000)
        detached = [
            record(400 + (index % 140) * 7, 1200 + (index // 140) * 12, 5, 9, key=f"d{index:06d}")
            for index in range(13_000)
        ]
        records = sorted_records(terrace + detached)
        self.assertGreater(len(records), MAX_DENSE_BLOCK_BUILDINGS)
        fitted, fitted_stats, report, pages = fit_block_building_records(
            records, stats_for(records), allow_dense=True, min_x=0, min_y=0
        )
        self.assertEqual(report["tier"], "dense")
        self.assertGreater(len(fitted), MAX_BLOCK_BUILDINGS)
        self.assertLessEqual(len(fitted), MAX_DENSE_BLOCK_BUILDINGS)
        self.assertEqual(report["coalescedSourceRecordCount"], 9_000)
        self.assertEqual(fitted_stats["coalescedSourceRecordCount"], 9_000)
        self.assertTrue(footprint(fitted).equals(footprint(records)))

    def test_block_over_the_dense_limit_reports_the_dense_limit(self):
        records = self.detached_block(MAX_DENSE_BLOCK_BUILDINGS + 1)
        with self.assertRaises(MapFormatLimitError) as raised:
            fit_block_building_records(
                records, stats_for(records), allow_dense=True, min_x=0, min_y=4096
            )
        self.assertEqual(
            raised.exception.diagnostic(),
            {
                "subtype": "building_records",
                "measured": MAX_DENSE_BLOCK_BUILDINGS + 1,
                "measuredBeforeCoalescing": MAX_DENSE_BLOCK_BUILDINGS + 1,
                "limit": MAX_DENSE_BLOCK_BUILDINGS,
                "block": [0, 4096],
            },
        )


def decode_pages(data):
    """Decode an FMD1 sidecar into (directory entries, record dicts per page)."""
    import struct

    magic, version, reserved, page_count, records, points = struct.unpack_from("<4sBBHII", data)
    entries = [
        struct.unpack_from("<IIIHHhhhh", data, 16 + index * 24) for index in range(page_count)
    ]
    pages = []
    for offset, length, _, record_count, _, *_ in entries:
        cursor = offset + 8
        page = []
        for _ in range(record_count):
            fixed = struct.unpack_from("<BBBBHHhhhhH", data, cursor)
            cursor += 18
            rings = []
            for _ in range(fixed[10]):
                count, flags, _ = struct.unpack_from("<HBB", data, cursor)
                cursor += 4
                ring_points = [
                    struct.unpack_from("<hh", data, cursor + index * 4) for index in range(count)
                ]
                cursor += 4 * count + (count + 7) // 8
                rings.append(ring_points)
            page.append({"bbox": tuple(fixed[6:10]), "height_dm": fixed[4], "rings": rings})
        assert cursor == offset + length
        pages.append(page)
    return entries, pages


def record_identity(item):
    rings = item["rings"]
    if rings and isinstance(rings[0], dict):
        rings = [ring["points"] for ring in rings]
    return (tuple(item["bbox"]), item["height_dm"], tuple(tuple(map(tuple, ring)) for ring in rings))


def grid_block(count, *, per_row=140):
    """Detached houses on a grid with gaps, so nothing coalesces."""
    return sorted_records(
        [
            record(10 + (index % per_row) * 7, 10 + (index // per_row) * 12, 5, 9, key=f"g{index:06d}")
            for index in range(count)
        ]
    )


def scattered_block(count, *, seed=7, size=(5, 9), extent=4000):
    """Deterministic detached houses spread unevenly over one block."""
    import random

    generator = random.Random(seed)
    records = []
    for index in range(count):
        # Two dense clusters plus a sparse background, like a city edge.
        if index % 3 == 0:
            x0 = generator.randrange(50, extent - 20)
            y0 = generator.randrange(50, extent - 20)
        else:
            centre = (900, 1100) if index % 3 == 1 else (2900, 3000)
            x0 = max(1, min(extent - 20, int(generator.gauss(centre[0], 260))))
            y0 = max(1, min(extent - 20, int(generator.gauss(centre[1], 260))))
        records.append(record(x0, y0, size[0], size[1], key=f"s{index:06d}"))
    return sorted_records(records)


def many_point_record(x0, y0, points, *, key):
    """A detached building outline with many vertices (a circle)."""
    radius = 30
    ring = []
    for index in range(points):
        angle = 2 * math.pi * index / points
        ring.append((int(round(x0 + radius + radius * math.cos(angle))) * 1, int(round(y0 + radius + radius * math.sin(angle)))))
    deduplicated = []
    for point in ring:
        if not deduplicated or deduplicated[-1] != point:
            deduplicated.append(point)
    if deduplicated[0] == deduplicated[-1]:
        deduplicated.pop()
    xs = [point[0] for point in deduplicated]
    ys = [point[1] for point in deduplicated]
    return {
        "type_id": 100,
        "flags": 0,
        "provenance": int(HeightProvenance.CLASS_DEFAULT),
        "height_dm": 85,
        "minimum_height_dm": 0,
        "bbox": (min(xs), min(ys), max(xs), max(ys)),
        "rings": [{"flags": 0, "points": deduplicated, "walls": [True] * len(deduplicated)}],
        "source_key": key,
    }


class BuildingPagesTests(unittest.TestCase):
    """FMD1 building pages: the scalable tier beyond every per-block limit."""

    def assert_valid_pages(self, records, pages, data):
        metadata = building_pages_metadata(data)
        self.assertEqual(metadata["buildings"], len(records))
        self.assertEqual(metadata["buildingPages"], len(pages))
        entries, decoded = decode_pages(data)
        # Every record is stored exactly once, unchanged.
        self.assertEqual(
            sorted(record_identity(item) for page in decoded for item in page),
            sorted(record_identity(item) for item in records),
        )
        for entry, page in zip(entries, decoded):
            self.assertLessEqual(len(page), MAX_BLOCK_BUILDINGS)
            self.assertEqual(
                tuple(entry[5:9]),
                (
                    min(item["bbox"][0] for item in page),
                    min(item["bbox"][1] for item in page),
                    max(item["bbox"][2] for item in page),
                    max(item["bbox"][3] for item in page),
                ),
            )
        return entries, decoded

    def test_block_beyond_the_dense_limit_is_paged_without_loss(self):
        records = scattered_block(MAX_DENSE_BLOCK_BUILDINGS + 9_520)
        stats = stats_for(records)
        fitted, fitted_stats, report, pages = fit_block_building_records(
            records, stats, allow_pages=True, min_x=4096, min_y=-4096
        )
        self.assertIs(fitted, records)
        self.assertEqual(report["tier"], "paged")
        self.assertEqual(report["recordsAfter"], len(records))
        self.assertEqual(report["pageCount"], len(pages))
        self.assertEqual(fitted_stats["buildingPageCount"], len(pages))
        self.assertEqual(fitted_stats["recordCount"], len(records))
        data, metadata = encode_building_pages(pages)
        self.assertEqual(metadata["buildingPages"], len(pages))
        self.assert_valid_pages(records, pages, data)
        for page in pages:
            # Splitting stops at the targets unless a minimum cell is reached.
            self.assertLessEqual(len(page), BUILDING_PAGE_TARGET_RECORDS * 4)

    def test_paging_is_deterministic_and_independent_of_input_order(self):
        records = scattered_block(25_000, seed=11)
        first = page_building_records(records, min_x=0, min_y=0)
        second = page_building_records(list(records), min_x=0, min_y=0)
        self.assertEqual(encode_building_pages(first)[0], encode_building_pages(second)[0])

    def test_pages_follow_density(self):
        records = scattered_block(40_000, seed=3)
        pages = page_building_records(records, min_x=0, min_y=0)
        sizes = sorted(len(page) for page in pages)
        self.assertGreater(len(pages), 40)
        self.assertLessEqual(sizes[-1], BUILDING_PAGE_TARGET_RECORDS)
        for page in pages:
            points = building_record_point_count(page)
            encoded = 8 + sum(encoded_building_record_bytes(item) for item in page)
            self.assertLessEqual(points, BUILDING_PAGE_TARGET_POINTS)
            self.assertLessEqual(encoded, BUILDING_PAGE_TARGET_BYTES)

    def test_point_limit_block_is_paged(self):
        # Few records, but more outline points than one block may hold.
        records = sorted_records(
            [
                many_point_record(40 + (index % 40) * 90, 40 + (index // 40) * 90, 720, key=f"c{index:04d}")
                for index in range(1_600)
            ]
        )
        self.assertLess(len(records), MAX_BLOCK_BUILDINGS)
        self.assertGreater(building_record_point_count(records), MAX_BUILDING_POINTS)
        with self.assertRaises(MapFormatLimitError) as raised:
            fit_block_building_records(records, stats_for(records), min_x=0, min_y=0)
        self.assertEqual(raised.exception.subtype, "building_points")
        _, _, report, pages = fit_block_building_records(
            records, stats_for(records), allow_pages=True, min_x=0, min_y=0
        )
        self.assertEqual(report["tier"], "paged")
        data, _ = encode_building_pages(pages)
        self.assert_valid_pages(records, pages, data)
        for page in pages:
            self.assertLessEqual(building_record_point_count(page), BUILDING_PAGE_TARGET_POINTS)

    def test_standard_and_coalesced_tiers_win_over_pages(self):
        records = terrace_block(120)
        fitted, stats, report, pages = fit_block_building_records(
            records, stats_for(records), allow_pages=True, min_x=0, min_y=0
        )
        self.assertIsNone(report)
        self.assertIsNone(pages)
        terrace = terrace_block(MAX_BLOCK_BUILDINGS + 712)
        _, _, report, pages = fit_block_building_records(
            terrace, stats_for(terrace), allow_pages=True, allow_dense=True, min_x=0, min_y=0
        )
        self.assertEqual(report["tier"], "standard")
        self.assertIsNone(pages)

    def test_pages_take_precedence_over_the_dense_tier(self):
        records = grid_block(MAX_BLOCK_BUILDINGS + 500)
        _, _, report, pages = fit_block_building_records(
            records, stats_for(records), allow_pages=True, allow_dense=True, min_x=0, min_y=0
        )
        self.assertEqual(report["tier"], "paged")
        self.assertIsNotNone(pages)

    def test_unsplittable_cell_over_the_standard_limit_fails_typed(self):
        # 12,289 records whose centres share one point cannot be subdivided.
        # (Paging is called directly: coalescing identical overlapping
        # outlines is quadratic and irrelevant to the paging limit.)
        records = [record(100, 100, 5, 9, key=f"p{index:05d}") for index in range(MAX_BLOCK_BUILDINGS + 1)]
        with self.assertRaises(MapFormatLimitError) as raised:
            page_building_records(records, min_x=8192, min_y=0)
        self.assertEqual(
            raised.exception.diagnostic(),
            {
                "subtype": "building_records",
                "measured": MAX_BLOCK_BUILDINGS + 1,
                "limit": MAX_BLOCK_BUILDINGS,
                "block": [8192, 0],
            },
        )

    def test_page_count_limit_is_typed(self):
        original = map_format.MAX_BUILDING_PAGES
        try:
            pages = [[record(10 + index * 7, 10, 5, 9)] for index in range(3)]
            map_format.MAX_BUILDING_PAGES = 2
            with self.assertRaises(MapFormatLimitError) as raised:
                encode_building_pages(pages)
        finally:
            map_format.MAX_BUILDING_PAGES = original
        self.assertEqual(raised.exception.subtype, "building_pages")
        self.assertEqual(MAX_BUILDING_PAGES, 1024)

    def test_page_file_byte_limit_is_typed(self):
        original = map_format.MAX_BUILDING_PAGE_FILE_BYTES
        try:
            records = scattered_block(4_000)
            pages = page_building_records(records, min_x=0, min_y=0)
            size = len(encode_building_pages(pages)[0])
            map_format.MAX_BUILDING_PAGE_FILE_BYTES = size - 1
            with self.assertRaises(MapFormatLimitError) as raised:
                encode_building_pages(pages)
        finally:
            map_format.MAX_BUILDING_PAGE_FILE_BYTES = original
        self.assertEqual(
            (raised.exception.subtype, raised.exception.measured, raised.exception.limit),
            ("block_bytes", size, size - 1),
        )

    def test_corrupt_pages_are_rejected(self):
        records = scattered_block(3_000)
        data, _ = encode_building_pages(page_building_records(records, min_x=0, min_y=0))
        for mutate in (
            lambda value: value[:-1],
            lambda value: value[:20] + bytes([value[20] ^ 1]) + value[21:],
            lambda value: value[:-5] + bytes([value[-5] ^ 0x40]) + value[-4:],
            lambda value: b"FMD2" + value[4:],
        ):
            with self.assertRaises(MapFormatError):
                building_pages_metadata(mutate(data))

    def test_cache_accepts_only_consistent_page_entries(self):
        from building_block_cache import BuildingBlockCache, BuildingBlockCacheError

        records = grid_block(MAX_BLOCK_BUILDINGS + 10)
        _, stats, _, pages = fit_block_building_records(
            records, stats_for(records), allow_pages=True, min_x=0, min_y=0
        )
        data, _ = encode_building_pages(pages)
        stats = {**stats, "sectionBytes": len(data)}
        BuildingBlockCache._validate_paging(data, BuildingBlockCache._validate_stats(stats, len(data)))
        with self.assertRaises(BuildingBlockCacheError):
            BuildingBlockCache._validate_paging(
                data, {**stats, "buildingPageCount": stats["buildingPageCount"] + 1}
            )
        with self.assertRaises(BuildingBlockCacheError):
            BuildingBlockCache._validate_paging(data[:-1], stats)
        with self.assertRaises(BuildingBlockCacheError):
            BuildingBlockCache._validate_stats(
                {**stats, "coalescedRecordCount": 1, "coalescedSourceRecordCount": 2},
                len(data),
            )


def empty_building_section(data):
    """True when a base-feature-free FMB v4 block has an empty building section."""
    import struct

    if data[:8] != b"FMB\x04\0\0\0\0" or data[8:12] != b"EXT4":
        return False
    for index in range(data[12]):
        section_type, _, _, offset, length, _ = struct.unpack_from(
            "<BBHIII", data, 16 + index * 16
        )
        if section_type == 4:
            return length == 8 and struct.unpack_from("<H", data, offset)[0] == 0
    return False


class DenseBlockExtractionCLITests(unittest.TestCase):
    """Run extract_features.py end to end on one synthetic dense block."""

    HOST_FONTS = (
        pathlib.Path("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"),
        pathlib.Path("/System/Library/Fonts/Supplemental/Arial Unicode.ttf"),
    )
    EARTH_RADIUS_METERS = 6_378_137

    def write_block_features(self, root, *, gap_meters, count=12_400, per_row=60):
        features = []
        for index in range(count):
            row, column = divmod(index, per_row)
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

    def extract(self, root, output, *extra, max_block_bytes=None):
        font = next((path for path in self.HOST_FONTS if path.is_file()), None)
        if font is None:
            self.skipTest("host font fixture is unavailable")
        radius = self.EARTH_RADIUS_METERS

        def latitude(y):
            return math.degrees(2 * math.atan(math.exp(y / radius)) - math.pi / 2)

        script = str(ROOT / "scripts" / "extract_features.py")
        launcher = [sys.executable, script]
        if max_block_bytes is not None:
            # write_fmb reads the module limit at call time, so a smaller
            # limit exercises the real block-byte path without 2 MiB inputs.
            launcher = [
                sys.executable,
                "-c",
                "import runpy, sys, map_format; "
                f"map_format.MAX_BLOCK_BYTES = {int(max_block_bytes)}; "
                "sys.argv = sys.argv[1:]; "
                "runpy.run_path(sys.argv[0], run_name='__main__')",
                script,
            ]
        result = subprocess.run(
            [
                *launcher,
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
                "BUILDING_BLOCK_FIT",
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
            report = markers["BUILDING_BLOCK_FIT"]
            self.assertEqual(report["blockMinX"], 0)
            self.assertEqual(report["blockMinY"], 0)
            self.assertEqual(report["recordsBefore"], 12_400)
            self.assertEqual(report["coalescedSourceRecordCount"], 12_400)
            self.assertLessEqual(report["recordsAfter"], 12_288)
            self.assert_coalesced_stats(markers["BUILDING_STATS"], report)
            self.assertEqual(markers["BUILDING_STATS"]["denseBlockCount"], 0)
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
            self.assertNotIn("BUILDING_BLOCK_FIT", markers)
            self.assertEqual(blocks, [])

    def test_detached_block_is_paged_when_pages_are_permitted(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            self.write_block_features(
                root, gap_meters=2, count=MAX_DENSE_BLOCK_BUILDINGS + 3_000, per_row=120
            )
            result, markers, blocks = self.extract(root, root / "map", "--building-pages")
            self.assertEqual(
                result.returncode, 0, result.stdout[-2000:] + result.stderr[-2000:]
            )
            report = markers["BUILDING_BLOCK_FIT"]
            self.assertEqual(report["tier"], "paged")
            self.assertEqual(report["recordsAfter"], MAX_DENSE_BLOCK_BUILDINGS + 3_000)
            stats = markers["BUILDING_STATS"]
            self.assertEqual(stats["recordCount"], MAX_DENSE_BLOCK_BUILDINGS + 3_000)
            self.assertEqual(stats["pagedBlockCount"], 1)
            self.assertEqual(stats["denseBlockCount"], 0)
            self.assertEqual(stats["buildingPageCount"], report["pageCount"])
            self.assertEqual(len(blocks), 1)
            sidecars = sorted((root / "map").rglob("*.fmd"))
            self.assertEqual([path.with_suffix(".fmb") for path in sidecars], blocks)
            metadata = building_pages_metadata(sidecars[0].read_bytes())
            self.assertEqual(metadata["buildings"], MAX_DENSE_BLOCK_BUILDINGS + 3_000)
            self.assertEqual(stats["buildingPageBytes"], metadata["buildingBytes"])
            self.assertTrue(empty_building_section(blocks[0].read_bytes()))

    def test_block_over_the_byte_limit_moves_its_buildings_into_pages(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            count = self.write_block_features(root, gap_meters=2, count=2_000)
            result, markers, blocks = self.extract(root, root / "inline", "--building-pages")
            self.assertEqual(result.returncode, 0, result.stderr[-2000:])
            inline_bytes = blocks[0].stat().st_size
            limit = inline_bytes - 1

            result, markers, blocks = self.extract(
                root, root / "refused", max_block_bytes=limit
            )
            self.assertEqual(result.returncode, 2, result.stdout[-2000:])
            diagnostic = markers["BUILDING_PREPROCESS_FAILURE"]["diagnostic"]
            self.assertEqual(
                (diagnostic["subtype"], diagnostic["measured"], diagnostic["limit"]),
                ("block_bytes", inline_bytes, limit),
            )

            result, markers, blocks = self.extract(
                root, root / "paged", "--building-pages", max_block_bytes=limit
            )
            self.assertEqual(
                result.returncode, 0, result.stdout[-2000:] + result.stderr[-2000:]
            )
            report = markers["BUILDING_BLOCK_FIT"]
            self.assertEqual((report["tier"], report["reason"]), ("paged", "block_bytes"))
            self.assertEqual(report["recordsAfter"], count)
            stats = markers["BUILDING_STATS"]
            self.assertEqual(stats["recordCount"], count)
            self.assertEqual(stats["pagedBlockCount"], 1)
            self.assertEqual(stats["buildingPageCount"], report["pageCount"])
            sidecars = sorted((root / "paged").rglob("*.fmd"))
            self.assertEqual([path.with_suffix(".fmb") for path in sidecars], blocks)
            self.assertEqual(building_pages_metadata(sidecars[0].read_bytes())["buildings"], count)
            self.assertTrue(empty_building_section(blocks[0].read_bytes()))
            self.assertLessEqual(blocks[0].stat().st_size, limit)

    def test_block_within_limits_never_gets_pages(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            self.write_block_features(root, gap_meters=2, count=2_000)
            result, markers, blocks = self.extract(root, root / "map", "--building-pages")
            self.assertEqual(result.returncode, 0, result.stderr[-2000:])
            self.assertNotIn("BUILDING_BLOCK_FIT", markers)
            self.assertEqual(markers["BUILDING_STATS"]["pagedBlockCount"], 0)
            self.assertEqual(sorted((root / "map").rglob("*.fmd")), [])

    def test_detached_block_uses_the_dense_tier_when_permitted(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            self.write_block_features(root, gap_meters=2)
            result, markers, blocks = self.extract(
                root, root / "map", "--allow-dense-building-blocks"
            )
            self.assertEqual(
                result.returncode, 0, result.stdout[-2000:] + result.stderr[-2000:]
            )
            report = markers["BUILDING_BLOCK_FIT"]
            self.assertEqual(report["tier"], "dense")
            self.assertEqual(report["recordsAfter"], 12_400)
            self.assertEqual(report["coalescedRecordCount"], 0)
            stats = markers["BUILDING_STATS"]
            self.assertEqual(stats["recordCount"], 12_400)
            self.assertEqual(stats["denseBlockCount"], 1)
            self.assertEqual(stats["coalescedBlockCount"], 0)
            self.assertEqual([block.read_bytes()[:4] for block in blocks], [b"FMB\x04"])

    def test_block_cache_hit_still_reports_the_coalescing(self):
        """The production path: scoped build into the block cache, then a hit."""
        cold_markers, cold_files, warm_markers, warm_files = self.cache_round_trip(
            gap_meters=0
        )
        report = cold_markers["BUILDING_BLOCK_FIT"]
        self.assertEqual(cold_markers["BUILDING_STATS"]["blockCache"]["builtCount"], 1)
        self.assert_coalesced_stats(cold_markers["BUILDING_STATS"], report)
        warm_stats = warm_markers["BUILDING_STATS"]
        self.assertEqual(warm_stats["blockCache"]["initialHitCount"], 1)
        self.assertEqual(warm_stats["blockCache"]["builtCount"], 0)
        self.assertNotIn("BUILDING_BLOCK_FIT", warm_markers)
        self.assert_coalesced_stats(warm_stats, report)
        self.assertEqual(cold_files, warm_files)
        self.assertEqual([name[-4:] for name in cold_files], [".fmb"])

    def test_block_cache_hit_reassembles_the_same_building_pages(self):
        cold_markers, cold_files, warm_markers, warm_files = self.cache_round_trip(
            gap_meters=2, extra=("--building-pages",)
        )
        report = cold_markers["BUILDING_BLOCK_FIT"]
        self.assertEqual(report["tier"], "paged")
        for stats in (cold_markers["BUILDING_STATS"], warm_markers["BUILDING_STATS"]):
            self.assertEqual(stats["recordCount"], 12_400)
            self.assertEqual(stats["pagedBlockCount"], 1)
            self.assertEqual(stats["buildingPageCount"], report["pageCount"])
        self.assertEqual(warm_markers["BUILDING_STATS"]["blockCache"]["builtCount"], 0)
        self.assertEqual(cold_files, warm_files)
        self.assertEqual(sorted(name[-4:] for name in cold_files), [".fmb", ".fmd"])
        sidecar = next(data for name, data in cold_files.items() if name.endswith(".fmd"))
        block = next(data for name, data in cold_files.items() if name.endswith(".fmb"))
        self.assertEqual(building_pages_metadata(sidecar)["buildings"], 12_400)
        self.assertTrue(empty_building_section(block))

    def cache_round_trip(self, *, gap_meters, extra=()):
        from building_calibration_cache import (
            CalibrationCache,
            CalibrationIdentity,
            canonical_json,
        )
        from building_pipeline import load_rules
        from test_target3_cli import write_block_cache_identity

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            count = self.write_block_features(root, gap_meters=gap_meters)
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
                *extra,
            )
            cold, cold_markers, cold_blocks = self.extract(root, root / "cold", *scoped)
            self.assertEqual(cold.returncode, 0, cold.stdout[-2000:] + cold.stderr[-2000:])
            warm, warm_markers, warm_blocks = self.extract(root, root / "warm", *scoped)
            self.assertEqual(warm.returncode, 0, warm.stdout[-2000:] + warm.stderr[-2000:])
            # Read the files before the temporary directory goes away.
            return (
                cold_markers,
                {path.relative_to(root / "cold").as_posix(): path.read_bytes()
                 for path in sorted((root / "cold").rglob("*.fm[bd]"))},
                warm_markers,
                {path.relative_to(root / "warm").as_posix(): path.read_bytes()
                 for path in sorted((root / "warm").rglob("*.fm[bd]"))},
            )


if __name__ == "__main__":
    unittest.main()
