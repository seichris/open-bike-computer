import json
import pathlib
import sys
import tempfile
import unittest
from dataclasses import replace
from unittest.mock import patch

from shapely.geometry import box, LineString, mapping, MultiPolygon, Point, Polygon
from shapely.ops import unary_union
from shapely.prepared import prep
import yaml


ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

from building_height import HeightProvenance, HeightRules
from building_calibration_cache import CalibrationCacheError
from building_pipeline import (
    BUILDING_FLAG_FLAT_BASE,
    OutlineSpatialIndex,
    _containment_parent,
    _calibration_cell,
    clip_buildings,
    collect_building_features,
    load_relation_index,
    merge_relation_suppressed_buildings,
    relation_outer_building_ways,
    prepare_buildings,
    projected_selection_geometry,
    source_object_key,
)
from building_pipeline import _record_building_clip_without_record  # noqa: E402
from map_format import MAX_BUILDING_RINGS, _building_section


def feature(identifier, geometry, other_tags, *, building="yes", relation=False):
    return {
        "type": "Feature",
        "properties": {
            "osm_id" if relation else "osm_way_id": identifier,
            "building": building,
            "other_tags": other_tags,
        },
        "geometry": mapping(geometry),
    }


class BuildingPipelineTests(unittest.TestCase):
    def test_restored_relation_buildings_join_only_when_gdal_lost_them(self):
        def feature(**properties):
            return {"type": "Feature", "properties": properties, "geometry": None}

        converted = [
            feature(osm_id="900", building="yes"),  # old-style carrier
            feature(osm_id="901", other_tags='"landuse"=>"grass"'),
            feature(osm_id="902", other_tags='"building:part"=>"yes"'),
            feature(osm_way_id="12"),
        ]
        candidates = [
            feature(osm_way_id="11"),  # only a campus: restored
            feature(osm_way_id="12"),  # GDAL kept the way itself
            feature(osm_way_id="13"),  # carried by the old-style r900
            feature(osm_way_id="14"),  # carried by a part relation
        ]
        outer_relations = {
            "w11": ["r901"],
            "w12": ["r901"],
            "w13": ["r900", "r901"],
            "w14": ["r902"],
        }
        merged = merge_relation_suppressed_buildings(
            converted, candidates, outer_relations
        )
        self.assertEqual(
            [source_object_key(item["properties"]) for item in merged],
            ["r900", "r901", "r902", "w12", "w11"],
        )
        self.assertEqual(len(converted), 4)
        with self.assertRaises(ValueError):
            merge_relation_suppressed_buildings(
                converted, [feature(osm_way_id="15")], outer_relations
            )
        for invalid in (
            {"relationOuterBuildingWays": {"w1": []}},
            {"relationOuterBuildingWays": {"w1": ["r2", "r1"]}},
            {"relationOuterBuildingWays": {"r1": ["r2"]}},
            {"relationOuterBuildingWays": ["w1"]},
        ):
            with self.assertRaises(ValueError):
                relation_outer_building_ways(invalid)
        self.assertEqual(relation_outer_building_ways({}), {})

    @classmethod
    def setUpClass(cls):
        raw = yaml.safe_load((ROOT / "conf" / "building_height_rules.yaml").read_text())
        cls.rules = HeightRules.from_mapping(raw)

    def test_load_relation_index_accepts_multi_outline_candidates(self):
        value = {
            "schemaVersion": 1,
            "partParents": {},
            "partParentCandidates": {"w30": ["w10", "w20"]},
            "parentGeometrySources": {"w10": "r190"},
            "parentTags": {},
            "relations": 1,
            "ambiguousParts": 0,
        }
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "relations.json"
            path.write_text(json.dumps(value), encoding="utf-8")

            self.assertEqual(load_relation_index(path), value)

    def test_redundant_wrapper_requires_the_tagged_part_to_survive_conversion(self):
        geometry = box(0, 0, 20, 20)
        tagged_part = feature(
            190, geometry, '"building:part"=>"yes","height"=>"65"', relation=True,
        )
        untagged_way = feature(10, geometry, "", building=None)
        relation_index = {"redundantPartSources": ["r190"]}

        buildings, _report, _flat = prepare_buildings(
            [tagged_part, untagged_way], self.rules, relation_index,
            strict_relations=True,
        )
        self.assertEqual([building.object_key for building in buildings], ["r190"])
        self.assertEqual(buildings[0].resolved.height_dm, 650)

        with self.assertRaisesRegex(CalibrationCacheError, "tagged building part is missing"):
            prepare_buildings(
                [untagged_way], self.rules, relation_index, strict_relations=True,
            )

    def test_load_relation_index_rejects_overlapping_parent_encodings(self):
        value = {
            "schemaVersion": 1,
            "partParents": {"w30": "w10"},
            "partParentCandidates": {"w30": ["w10", "w20"]},
            "parentTags": {},
            "relations": 1,
            "ambiguousParts": 0,
        }
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "relations.json"
            path.write_text(json.dumps(value), encoding="utf-8")

            with self.assertRaisesRegex(ValueError, "relation index is invalid"):
                load_relation_index(path)

    def test_legacy_calibration_keeps_representative_point_anchor(self):
        geometry = Polygon(
            [(7000, 0), (9400, 0), (9400, 500), (8000, 500),
             (8000, 2500), (7000, 2500), (7000, 0)]
        )
        self.assertEqual(_calibration_cell(geometry, 8192), (0, 0))
        self.assertEqual(
            _calibration_cell(geometry, 8192, bounds_midpoint=True),
            (1, 0),
        )

    def test_preserves_holes_and_suppresses_only_clip_edges(self):
        geometry = Polygon(
            [(-10, 10), (60, 10), (60, 70), (-10, 70), (-10, 10)],
            [[(10, 20), (30, 20), (30, 40), (10, 40), (10, 20)]],
        )
        buildings, report, _flat = prepare_buildings(
            [feature(1, geometry, '"height"=>"12","building"=>"apartments"')],
            self.rules,
        )
        records, stats = clip_buildings(buildings, box(0, 0, 100, 100), 0, 0)
        self.assertEqual(report["holeCount"], 1)
        self.assertEqual(len(records), 1)
        self.assertEqual(len(records[0]["rings"]), 2)
        self.assertEqual(records[0]["rings"][1]["flags"], 1)
        outer = records[0]["rings"][0]
        seam_edges = []
        for index, point in enumerate(outer["points"]):
            end = outer["points"][(index + 1) % len(outer["points"])]
            if point[0] == 0 and end[0] == 0:
                seam_edges.append(outer["walls"][index])
        self.assertEqual(seam_edges, [False])
        self.assertGreater(stats["emittedWallCount"], 0)
        self.assertGreater(stats["suppressedWallCount"], 0)

    def test_keeps_the_lobe_inside_a_block_when_another_lobe_touches_its_edge(self):
        # Each building has a lobe inside block (0, 0) and another lobe that
        # touches the block boundary from outside, so GEOS returns the clip
        # as a GeometryCollection holding the polygon beside the contact.
        cases = {
            "relation outers sharing a segment with the right edge": feature(
                300,
                MultiPolygon([box(10, 10, 30, 30), box(100, 10, 130, 30)]),
                '"height"=>"12"',
                building="commercial",
                relation=True,
            ),
            "relation outers meeting the top edge at a point": feature(
                301,
                MultiPolygon(
                    [box(10, 10, 30, 30), Polygon([(50, 100), (40, 120), (60, 120)])]
                ),
                '"height"=>"12"',
                building="commercial",
                relation=True,
            ),
            "one outline folding back onto the right edge": feature(
                302,
                Polygon(
                    [
                        (10, 10), (40, 10), (40, 120), (100, 120),
                        (100, 30), (130, 30), (130, 140), (10, 140),
                    ]
                ),
                '"height"=>"12"',
                building="commercial",
            ),
        }
        block = box(0, 0, 100, 100)
        for name, source in cases.items():
            with self.subTest(case=name):
                buildings, _report, _flat = prepare_buildings([source], self.rules)
                self.assertEqual(len(buildings), 1)
                clipped = buildings[0].geometry.intersection(block)
                self.assertEqual(clipped.geom_type, "GeometryCollection")
                records, stats = clip_buildings(buildings, block, 0, 0)
                self.assertEqual(stats["recordCount"], 1)
                roofs = unary_union(
                    [
                        Polygon(ring["points"])
                        for record in records
                        for ring in record["rings"]
                        if ring["flags"] == 0
                    ]
                )
                self.assertAlmostEqual(roofs.area, clipped.area)
                self.assertGreater(clipped.area, 0)

    def test_counts_a_building_whose_clip_leaves_no_record(self):
        # 0.3 m of the sliver lie inside the block: its clip is a real
        # polygon, but the ring rounds to two points and nothing is encoded.
        sliver = feature(
            310, box(99.7, 10, 100.5, 40), '"height"=>"12"', building="commercial"
        )
        control = feature(
            311, box(10, 10, 30, 30), '"height"=>"12"', building="commercial"
        )
        block = box(0, 0, 100, 100)
        buildings, _report, _flat = prepare_buildings([sliver, control], self.rules)
        self.assertEqual(len(buildings), 2)
        diagnostics = {}
        records, stats = clip_buildings(
            buildings, block, 0, 0, geometry_diagnostics=diagnostics
        )
        self.assertEqual(stats["recordCount"], 1)
        self.assertEqual(
            diagnostics,
            {
                "buildingClipsWithoutRecord": 1,
                "buildingClipsWithoutRecordByResult": {"degenerate": 1},
            },
        )
        # The statistics keep the block cache contract, and callers without
        # a diagnostics mapping get the same output.
        self.assertNotIn("buildingClipsWithoutRecord", stats)
        self.assertEqual(clip_buildings(buildings, block, 0, 0), (records, stats))

    def test_building_clip_without_record_is_coded_by_its_result(self):
        diagnostics = {}
        for clipped, fragment_count in (
            (LineString([(0, 0), (1, 1)]), 0),
            (Point(0, 0), 0),
            (Polygon(), 0),
            (box(0, 0, 1, 1), 1),
        ):
            _record_building_clip_without_record(diagnostics, clipped, fragment_count)
        self.assertEqual(
            diagnostics,
            {
                "buildingClipsWithoutRecord": 4,
                "buildingClipsWithoutRecordByResult": {
                    "LineString": 1, "Point": 1, "empty": 1, "degenerate": 1,
                },
            },
        )
        _record_building_clip_without_record(None, Polygon(), 0)

    def test_collects_closed_building_parts_from_the_gdal_line_layer(self):
        outline = feature(
            1,
            box(0, 0, 100, 100),
            '"height"=>"20","building"=>"yes"',
        )
        closed_part = feature(
            2,
            LineString([(10, 10), (90, 10), (90, 90), (10, 10)]),
            '"building:part"=>"yes","height"=>"12"',
            building=None,
        )
        closed_part["properties"]["osm_id"] = closed_part["properties"].pop(
            "osm_way_id"
        )
        open_part = feature(
            3,
            LineString([(20, 20), (30, 30), (40, 20)]),
            '"building:part"=>"yes"',
            building=None,
        )
        open_part["properties"]["osm_id"] = open_part["properties"].pop(
            "osm_way_id"
        )

        collected = collect_building_features(
            [outline],
            [closed_part, open_part],
        )
        buildings, report, _flat = prepare_buildings(
            collected,
            self.rules,
            {"partParents": {"w2": "w1"}},
        )

        self.assertEqual([item.object_key for item in buildings], ["w1", "w2"])
        self.assertEqual(report["partCount"], 1)
        self.assertEqual(report["relationAssociationCount"], 1)

    def test_restores_suppressed_outline_from_multipolygon_geometry(self):
        provider = feature(
            190,
            box(0, 0, 100, 100),
            '"building"=>"commercial"',
            relation=True,
        )
        part = feature(
            30,
            box(10, 10, 90, 90),
            '"building:part"=>"yes","height"=>"15"',
            building=None,
        )
        relation_index = {
            "partParents": {"w30": "w10"},
            "parentGeometrySources": {"w10": "r190"},
            "parentTags": {"w10": {"building": "office", "height": "40"}},
        }

        collected = collect_building_features(
            [provider, part],
            [],
            relation_index,
        )
        buildings, report, _flat = prepare_buildings(
            collected,
            self.rules,
            relation_index,
            strict_relations=True,
        )

        by_key = {building.object_key: building for building in buildings}
        self.assertEqual(set(by_key), {"w10", "w30"})
        self.assertEqual(by_key["w30"].parent_key, "w10")
        self.assertEqual(by_key["w30"].resolved.height_dm, 150)
        self.assertEqual(report["relationAssociationCount"], 1)

    def test_retains_geometry_provider_when_it_is_also_a_relation_part(self):
        provider_part = feature(
            190,
            box(0, 0, 100, 100),
            '"building:part"=>"yes","height"=>"30"',
            building=None,
            relation=True,
        )
        second_part = feature(
            30,
            box(10, 10, 30, 30),
            '"building:part"=>"yes","height"=>"15"',
            building=None,
        )
        relation_index = {
            "partParents": {"r190": "w10", "w30": "w10"},
            "parentGeometrySources": {"w10": "r190"},
            "parentTags": {"w10": {"building": "office", "height": "40"}},
        }

        collected = collect_building_features(
            [provider_part, second_part],
            [],
            relation_index,
        )
        buildings, report, _flat = prepare_buildings(
            collected,
            self.rules,
            relation_index,
            strict_relations=True,
        )

        by_key = {building.object_key: building for building in buildings}
        self.assertEqual(set(by_key), {"r190", "w10", "w30"})
        self.assertEqual(by_key["r190"].parent_key, "w10")
        self.assertEqual(by_key["w30"].parent_key, "w10")
        self.assertEqual(report["relationAssociationCount"], 2)

    def test_suppresses_unused_provider_when_outline_is_already_converted(self):
        outline = feature(10, box(0, 0, 100, 100), '"building"=>"office"')
        provider = feature(
            190,
            box(0, 0, 100, 100),
            '"building"=>"commercial"',
            relation=True,
        )
        part = feature(
            30,
            box(10, 10, 90, 90),
            '"building:part"=>"yes"',
            building=None,
        )
        relation_index = {
            "partParents": {"w30": "w10"},
            "parentGeometrySources": {"w10": "r190"},
        }

        collected = collect_building_features(
            [outline, provider, part],
            [],
            relation_index,
        )

        keys = {
            source_object_key(feature["properties"])
            for feature in collected
        }
        self.assertEqual(keys, {"w10", "w30"})

    def test_multi_outline_relation_uses_only_declared_containment_candidates(self):
        unrelated = feature(
            1,
            box(205, 5, 225, 25),
            '"building"=>"yes","height"=>"5"',
        )
        first_outline = feature(
            10,
            box(0, 0, 100, 100),
            '"building"=>"retail","height"=>"20"',
        )
        second_outline = feature(
            20,
            box(200, 0, 300, 100),
            '"building"=>"office","height"=>"40"',
        )
        part = feature(
            30,
            box(210, 10, 220, 20),
            '"building:part"=>"yes","height"=>"15"',
            building=None,
        )

        buildings, report, _flat = prepare_buildings(
            [unrelated, first_outline, second_outline, part],
            self.rules,
            {"partParentCandidates": {"w30": ["w10", "w20"]}},
            strict_relations=True,
        )

        selected_part = next(
            building for building in buildings if building.object_key == "w30"
        )
        self.assertEqual(selected_part.parent_key, "w20")
        self.assertEqual(selected_part.association, "relation")
        self.assertEqual(report["relationAssociationCount"], 1)
        self.assertEqual(report["containmentAssociationCount"], 0)

    def test_multi_outline_relation_fails_when_no_candidate_contains_part(self):
        first_outline = feature(10, box(0, 0, 100, 100), '"building"=>"yes"')
        second_outline = feature(
            20,
            box(200, 0, 300, 100),
            '"building"=>"yes"',
        )
        part = feature(
            30,
            box(400, 10, 410, 20),
            '"building:part"=>"yes"',
            building=None,
        )

        with self.assertRaisesRegex(
            CalibrationCacheError,
            "not contained by any declared parent candidate",
        ):
            prepare_buildings(
                [first_outline, second_outline, part],
                self.rules,
                {"partParentCandidates": {"w30": ["w10", "w20"]}},
                strict_relations=True,
            )

    def test_multi_outline_relation_allows_small_declared_boundary_drift(self):
        outline = feature(10, box(0, 0, 100, 100), '"building"=>"yes"')
        other_outline = feature(
            20,
            box(200, 0, 300, 100),
            '"building"=>"yes"',
        )
        part = feature(
            30,
            box(-0.2, 10, 20, 20),
            '"building:part"=>"yes"',
            building=None,
        )

        buildings, _report, _flat = prepare_buildings(
            [outline, other_outline, part],
            self.rules,
            {"partParentCandidates": {"w30": ["w10", "w20"]}},
            strict_relations=True,
        )

        selected_part = next(
            building for building in buildings if building.object_key == "w30"
        )
        self.assertEqual(selected_part.parent_key, "w10")
        self.assertEqual(selected_part.association, "relation")

    def test_retains_a_safe_single_part_relation_without_containment(self):
        standalone = feature(
            2,
            box(10, 10, 90, 90),
            '"height"=>"12"',
            building="yes",
        )

        buildings, report, _flat = prepare_buildings(
            [standalone],
            self.rules,
            {"standalonePartKeys": ["w2"]},
            strict_relations=True,
        )

        self.assertEqual(len(buildings), 1)
        self.assertTrue(buildings[0].is_part)
        self.assertIsNone(buildings[0].parent_key)
        self.assertEqual(buildings[0].association, "standalone")
        self.assertEqual(report["standaloneRelationPartCount"], 1)
        self.assertEqual(report["containmentAssociationCount"], 0)

    def test_singapore_relation_parts_emit_five_target3_buildings(self):
        members = [
            feature(
                1_077_928_781 + index,
                box(100 + index * 40, 100, 130 + index * 40, 130),
                '"building:part"=>"yes","building:levels"=>"5"',
                building=None,
            )
            for index in range(5)
        ]
        standalone_keys = [
            f"w{1_077_928_781 + index}" for index in range(5)
        ]

        buildings, report, _flat = prepare_buildings(
            members,
            self.rules,
            {"standalonePartKeys": standalone_keys},
            strict_relations=True,
        )
        records, stats = clip_buildings(
            buildings,
            box(0, 0, 400, 400),
            0,
            0,
        )
        section, metadata = _building_section(records)

        self.assertEqual(len(buildings), 5)
        self.assertEqual(report["standaloneRelationPartCount"], 5)
        self.assertEqual(len(records), 5)
        self.assertEqual(metadata["buildings"], 5)
        self.assertGreater(metadata["buildingPoints"], 0)
        self.assertGreater(metadata["buildingBytes"], 16)
        self.assertEqual(metadata["buildingBytes"], len(section))
        self.assertGreater(stats["emittedWallCount"], 0)

    def test_complexity_snapshot_precedes_containment_and_is_bounded(self):
        outline = feature(1, box(0, 0, 100, 100), '"building"=>"yes"')
        part = feature(
            2,
            box(10, 10, 20, 20),
            '"building:part"=>"yes"',
            building=None,
        )
        snapshots = []

        def containment(source):
            self.assertTrue(snapshots, "complexity must publish before containment")
            return None

        with patch(
            "building_pipeline.OutlineSpatialIndex.containment_parent",
            side_effect=containment,
        ):
            prepare_buildings(
                [outline, part],
                self.rules,
                on_complexity=snapshots.append,
            )

        self.assertEqual(len(snapshots), 1)
        self.assertEqual(snapshots[0]["schemaVersion"], 1)
        self.assertEqual(snapshots[0]["outlineCount"], 1)
        self.assertEqual(snapshots[0]["partCount"], 1)
        self.assertEqual(snapshots[0]["unresolvedPartCount"], 1)
        self.assertEqual(snapshots[0]["containmentCandidateProduct"], 1)
        self.assertGreater(snapshots[0]["sourceVertexCount"], 0)

    def test_spatial_containment_matches_legacy_predicates_and_tie_breaking(self):
        outlines = [
            prepare_buildings(
                [feature(10, box(0, 0, 100, 100), '"building"=>"yes"')],
                self.rules,
            )[0][0],
            prepare_buildings(
                [feature(11, box(20, 20, 80, 80), '"building"=>"yes"')],
                self.rules,
            )[0][0],
            prepare_buildings(
                [feature(12, box(20, 20, 80, 80), '"building"=>"yes"')],
                self.rules,
            )[0][0],
        ]
        parts = prepare_buildings(
            [
                feature(
                    20,
                    box(30, 30, 40, 40),
                    '"building:part"=>"yes"',
                    building=None,
                ),
                feature(
                    21,
                    box(200, 200, 210, 210),
                    '"building:part"=>"yes"',
                    building=None,
                ),
            ],
            self.rules,
        )[0]
        legacy = [
            (outline, prep(outline.geometry.buffer(0.05)))
            for outline in outlines
        ]
        index = OutlineSpatialIndex(outlines)

        self.assertEqual(
            [index.containment_parent(part) for part in parts],
            [_containment_parent(part, legacy) for part in parts],
        )
        self.assertEqual(index.containment_parent(parts[0]), "w11")
        self.assertEqual(index.metrics()["containmentQueryCount"], 3)
        self.assertLess(
            index.metrics()["containmentPreparedOutlineCount"],
            len(outlines) + 1,
        )

    def test_part_association_progress_is_bounded_and_finishes(self):
        progress = []
        inputs = [feature(1, box(0, 0, 100, 100), '"building"=>"yes"')]
        inputs.extend(
            feature(
                identifier,
                box(identifier, identifier, identifier + 1, identifier + 1),
                '"building:part"=>"yes"',
                building=None,
            )
            for identifier in range(2, 207)
        )

        _buildings, report, _flat = prepare_buildings(
            inputs,
            self.rules,
            on_association_progress=lambda completed, total: progress.append(
                (completed, total)
            ),
        )

        self.assertEqual(progress[0], (0, 205))
        self.assertEqual(progress[-1], (205, 205))
        self.assertLessEqual(len(progress), 105)
        self.assertEqual(report["containmentQueryCount"], 205)
        self.assertEqual(report["containmentPreparedOutlineCount"], 1)

    def test_explicit_relation_promotes_untagged_parent_and_tagged_parts(self):
        outline = feature(
            40,
            box(0, 0, 100, 100),
            '"shop"=>"mall"',
            building=None,
        )
        part = feature(
            41,
            box(10, 10, 90, 90),
            "",
            building="yes",
        )

        buildings, report, _flat = prepare_buildings(
            [outline, part],
            self.rules,
            {
                "partParents": {"w41": "w40"},
                "parentTags": {
                    "w40": {"type": "building", "height": "30"}
                },
            },
            strict_relations=True,
        )

        by_key = {item.object_key: item for item in buildings}
        self.assertEqual(set(by_key), {"w40", "w41"})
        self.assertTrue(by_key["w41"].is_part)
        self.assertEqual(by_key["w41"].parent_key, "w40")
        self.assertEqual(by_key["w41"].resolved.height_dm, 300)
        self.assertEqual(
            by_key["w41"].resolved.provenance,
            HeightProvenance.PARENT_INHERITANCE,
        )
        self.assertEqual(report["relationAssociationCount"], 1)

    def test_collects_untagged_explicit_parent_from_gdal_line_layer(self):
        outline = feature(
            50,
            LineString(
                [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0)]
            ),
            "",
            building=None,
        )
        outline["properties"]["osm_id"] = outline["properties"].pop(
            "osm_way_id"
        )
        part = feature(
            51,
            box(10, 10, 90, 90),
            '"height"=>"12"',
            building="yes",
        )
        relation_index = {
            "partParents": {"w51": "w50"},
            "parentTags": {
                "w50": {"type": "building", "height": "20"}
            },
        }

        collected = collect_building_features(
            [part],
            [outline],
            relation_index,
        )
        buildings, report, _flat = prepare_buildings(
            collected,
            self.rules,
            relation_index,
            strict_relations=True,
        )

        by_key = {item.object_key: item for item in buildings}
        self.assertEqual(set(by_key), {"w50", "w51"})
        self.assertEqual(by_key["w51"].parent_key, "w50")
        self.assertEqual(report["relationAssociationCount"], 1)

    def test_fractional_mercator_coordinates_preserve_facade_walls(self):
        geometry = box(10.051, 10.051, 20.051, 20.051)
        buildings, _report, _flat = prepare_buildings(
            [feature(2, geometry, '"height"=>"12"')],
            self.rules,
        )

        records, stats = clip_buildings(
            buildings, box(0, 0, 100, 100), 0, 0
        )

        self.assertEqual(len(records), 1)
        self.assertEqual(records[0]["rings"][0]["walls"], [True] * 4)
        self.assertEqual(stats["emittedWallCount"], 4)
        self.assertEqual(stats["suppressedWallCount"], 0)

    def test_partial_parts_do_not_flatten_the_remaining_outline(self):
        outline = feature(
            10,
            box(0, 0, 100, 100),
            '"height"=>"24","building"=>"apartments"',
        )
        part = feature(
            11,
            box(10, 10, 90, 90),
            '"building:part"=>"apartments"',
        )
        buildings, report, flat = prepare_buildings(
            [outline, part],
            self.rules,
            {"partParents": {"w11": "w10"}},
        )
        by_key = {building.object_key: building for building in buildings}
        self.assertTrue(by_key["w10"].extrude)
        self.assertTrue(by_key["w11"].extrude)
        self.assertEqual(by_key["w11"].resolved.height_dm, 240)
        self.assertEqual(by_key["w10"].geometry.area, 3_600)
        self.assertIsNotNone(by_key["w10"].wall_boundary)
        self.assertEqual(flat, set())
        self.assertEqual(report["relationAssociationCount"], 1)

        records, _stats = clip_buildings(buildings, box(0, 0, 100, 100), 0, 0)
        outline_record = next(record for record in records if record["source_key"] == "w10")
        self.assertEqual(len(outline_record["rings"]), 2)
        self.assertFalse(any(outline_record["rings"][1]["walls"]))

    def test_complete_parts_keep_a_ring_preserving_flat_outline(self):
        geometry = Polygon(
            [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0)],
            [[(30, 30), (70, 30), (70, 70), (30, 70), (30, 30)]],
        )
        outline = feature(
            20, geometry, '"height"=>"24","building"=>"apartments"'
        )
        part = feature(
            21,
            geometry,
            '"height"=>"18","building:part"=>"apartments"',
        )
        buildings, _report, flat = prepare_buildings(
            [outline, part], self.rules, {"partParents": {"w21": "w20"}}
        )
        self.assertEqual(flat, {"w20"})
        records, _stats = clip_buildings(buildings, box(0, 0, 100, 100), 0, 0)
        flat_record = next(
            record for record in records if record["flags"] & BUILDING_FLAG_FLAT_BASE
        )
        self.assertEqual(len(flat_record["rings"]), 2)
        self.assertFalse(any(any(ring["walls"]) for ring in flat_record["rings"]))

    def test_rejection_diagnostics_count_each_source_once(self):
        _buildings, report, _flat = prepare_buildings(
            [feature(30, box(0, 0, 10, 10), '"height"=>"unknown"')],
            self.rules,
        )
        self.assertEqual(report["rejectedTags"]["heightMalformed"], 1)

    def test_local_median_uses_direct_same_class_cell_halo_samples_only(self):
        rules = replace(
            self.rules,
            cell_size_meters=100,
            halo_cells=1,
            minimum_samples=3,
        )
        two_direct_and_fallbacks = [
            feature(100, box(10, 10, 20, 20), '"height"=>"10"', building="office"),
            feature(101, box(30, 10, 40, 20), '"height"=>"20"', building="office"),
            feature(102, box(50, 10, 60, 20), "", building="office"),
            feature(103, box(70, 10, 80, 20), "", building="office"),
            # A different class never calibrates office buildings.
            feature(104, box(20, 30, 30, 40), '"height"=>"200"', building="commercial"),
        ]
        buildings, _report, _flat = prepare_buildings(
            two_direct_and_fallbacks, rules
        )
        by_key = {item.object_key: item for item in buildings}
        self.assertEqual(
            by_key["w102"].resolved.provenance,
            HeightProvenance.CLASS_DEFAULT,
        )

        # The third direct office sample sits across a cell boundary but inside
        # the one-cell halo, meeting the threshold with median 20 m.
        calibrated_input = [
            *two_direct_and_fallbacks,
            feature(105, box(140, 10, 150, 20), '"height"=>"30"', building="office"),
            # Cell 2 is beyond the cell-0 target's halo and cannot affect it.
            feature(106, box(240, 10, 250, 20), '"height"=>"90"', building="office"),
            feature(107, box(250, 30, 260, 40), "", building="office"),
        ]
        first, first_report, _flat = prepare_buildings(calibrated_input, rules)
        shuffled, shuffled_report, _flat = prepare_buildings(
            list(reversed(calibrated_input)), rules
        )
        first_snapshot = [
            (item.object_key, item.resolved.height_dm, item.resolved.provenance)
            for item in first
        ]
        shuffled_snapshot = [
            (item.object_key, item.resolved.height_dm, item.resolved.provenance)
            for item in shuffled
        ]
        self.assertEqual(first_snapshot, shuffled_snapshot)
        self.assertEqual(first_report, shuffled_report)
        calibrated = {item.object_key: item for item in first}
        self.assertEqual(calibrated["w102"].resolved.height_dm, 200)
        self.assertEqual(
            calibrated["w102"].resolved.provenance,
            HeightProvenance.LOCAL_OSM_MEDIAN,
        )
        self.assertEqual(
            calibrated["w107"].resolved.provenance,
            HeightProvenance.CLASS_DEFAULT,
        )

    def test_cross_block_seams_multiple_outers_and_bytes_are_deterministic(self):
        crossing = feature(
            200,
            box(50, 50, 150, 150),
            '"height"=>"24"',
            building="apartments",
        )
        multiple_outers = feature(
            201,
            MultiPolygon([box(10, 10, 30, 30), box(160, 160, 190, 190)]),
            '"height"=>"12"',
            building="commercial",
            relation=True,
        )
        inputs = [crossing, multiple_outers]
        buildings, _report, _flat = prepare_buildings(inputs, self.rules)
        shuffled, _shuffled_report, _flat = prepare_buildings(
            list(reversed(inputs)), self.rules
        )

        reconstructed = []
        encoded = []
        shuffled_encoded = []
        for min_x, min_y in ((0, 0), (100, 0), (0, 100), (100, 100)):
            block = box(min_x, min_y, min_x + 100, min_y + 100)
            records, _stats = clip_buildings(buildings, block, min_x, min_y)
            shuffled_records, _stats = clip_buildings(
                shuffled, block, min_x, min_y
            )
            encoded.append(_building_section(records)[0])
            shuffled_encoded.append(_building_section(shuffled_records)[0])
            for record in records:
                for ring in record["rings"]:
                    global_points = [
                        (x + min_x, y + min_y) for x, y in ring["points"]
                    ]
                    if ring["flags"] == 0:
                        reconstructed.append(Polygon(global_points))
                    for index, start in enumerate(global_points):
                        end = global_points[(index + 1) % len(global_points)]
                        if (
                            (start[0] == end[0] == 100)
                            or (start[1] == end[1] == 100)
                        ):
                            self.assertFalse(ring["walls"][index])

        self.assertEqual(encoded, shuffled_encoded)
        crossing_roofs = [
            polygon
            for polygon in reconstructed
            if polygon.intersection(box(50, 50, 150, 150)).area > 0
        ]
        self.assertAlmostEqual(
            unary_union(crossing_roofs).intersection(box(50, 50, 150, 150)).area,
            10_000,
        )
        relation_records = sum(
            1
            for min_x, min_y in ((0, 0), (100, 0), (0, 100), (100, 100))
            for record in clip_buildings(
                buildings, box(min_x, min_y, min_x + 100, min_y + 100), min_x, min_y
            )[0]
            if record["source_key"] == "r201"
        )
        self.assertEqual(relation_records, 2)

    def test_ring_winding_and_start_vertex_encode_canonically(self):
        outer = [(0, 0), (80, 0), (80, 80), (0, 80)]
        hole = [(20, 20), (20, 60), (60, 60), (60, 20)]

        def closed_variant(points, rotation, reverse):
            values = list(reversed(points)) if reverse else list(points)
            values = values[rotation:] + values[:rotation]
            return [*values, values[0]]

        canonical = Polygon(
            closed_variant(outer, 0, False),
            [closed_variant(hole, 0, False)],
        )
        equivalent = Polygon(
            closed_variant(outer, 2, True),
            [closed_variant(hole, 1, True)],
        )

        encoded = []
        records_by_variant = []
        for geometry in (canonical, equivalent):
            buildings, _report, _flat = prepare_buildings(
                [feature(250, geometry, '"height"=>"18"')], self.rules
            )
            records, _stats = clip_buildings(
                buildings, box(0, 0, 100, 100), 0, 0
            )
            records_by_variant.append(records)
            encoded.append(_building_section(records)[0])

        self.assertEqual(encoded[0], encoded[1])
        self.assertEqual(records_by_variant[0], records_by_variant[1])

        def signed_area(points):
            return sum(
                start[0] * end[1] - end[0] * start[1]
                for start, end in zip(points, [*points[1:], points[0]])
            )

        rings = records_by_variant[0][0]["rings"]
        self.assertGreater(signed_area(rings[0]["points"]), 0)
        self.assertLess(signed_area(rings[1]["points"]), 0)

    def test_excess_holes_are_bounded_deterministically(self):
        holes = []
        for index in range(MAX_BUILDING_RINGS + 8):
            x = 10 + (index % 8) * 20
            y = 10 + (index // 8) * 20
            size = 4 + (index % 3)
            holes.append(list(box(x, y, x + size, y + size).exterior.coords))
        geometry = Polygon(list(box(0, 0, 200, 200).exterior.coords), holes)
        buildings, _report, _flat = prepare_buildings(
            [feature(35, geometry, '"height"=>"20"')],
            self.rules,
        )

        records, stats = clip_buildings(buildings, box(0, 0, 200, 200), 0, 0)

        self.assertEqual(len(records), 1)
        self.assertEqual(len(records[0]["rings"]), MAX_BUILDING_RINGS)
        self.assertEqual(stats["droppedHoleCount"], 9)
        self.assertTrue(all(ring["flags"] == 1 for ring in records[0]["rings"][1:]))

    def test_selection_excludes_halo_buildings_from_output(self):
        buildings, report, _flat = prepare_buildings(
            [
                feature(40, box(0, 0, 10, 10), '"height"=>"10"'),
                feature(41, box(100, 100, 110, 110), '"height"=>"20"'),
            ],
            self.rules,
            selection_geometry=box(-1, -1, 20, 20),
        )
        self.assertEqual([building.object_key for building in buildings], ["w40"])
        self.assertEqual(report["sourceCount"], 1)

    def test_projects_polygon_and_buffers_route_selection(self):
        polygon = projected_selection_geometry(mapping(box(0, 0, 0.01, 0.01)))
        self.assertGreater(polygon.area, 1_000_000)

        route = projected_selection_geometry(
            mapping(LineString([(0, 0), (0.01, 0)])), buffer_meters=50
        )
        self.assertGreater(route.area, 100_000)
        self.assertLess(route.bounds[1], 0)
        self.assertGreater(route.bounds[3], 0)
        with self.assertRaisesRegex(ValueError, "buffer is invalid"):
            projected_selection_geometry(
                mapping(LineString([(0, 0), (0.01, 0)])),
                buffer_meters=float("nan"),
            )


if __name__ == "__main__":
    unittest.main()
