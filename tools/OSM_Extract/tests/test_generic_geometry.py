import json
import math
import pathlib
import random
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from PIL import Image
from shapely import LineString, Point, Polygon, box, set_precision
from shapely.ops import polygonize, unary_union


ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

from funcs import (  # noqa: E402
    BACKGROUND_COLOR,
    GenericGeometryError,
    GenericGeometryLimitError,
    _validate_joined_ring,
    clip_polygons,
    clip_polygons_to_tile_budget,
    fit_polygons_to_feature_budget,
    get_geoms,
    render_map,
)
import funcs  # noqa: E402
from map_format import MAX_BLOCK_FEATURES, MapFormatLimitError, write_fmb  # noqa: E402


def styled_feature(geometry, identifier="source"):
    return {
        "id": identifier,
        "type": "landuse.grass",
        "geom_type": "polygon",
        "color": "0x07E0",
        "width": None,
        "maxzoom": "",
        "bbox": geometry.bounds,
        "geom": geometry,
        "_source_geometry_key": identifier,
    }


def filled_area(features):
    """The area an even-odd fill of each stored ring covers, as the firmware."""
    faces = []
    for feature in features:
        assert not feature["geom"].interiors
        ring = list(feature["geom"].exterior.coords)
        edges = list(zip(ring, ring[1:]))
        for face in polygonize(unary_union([LineString(edge) for edge in edges])):
            x, y = face.representative_point().coords[0]
            crossings = sum(
                (y0 < y) != (y1 < y) and x < x0 + (y - y0) / (y1 - y0) * (x1 - x0)
                for (x0, y0), (x1, y1) in edges
            )
            if crossings % 2:
                faces.append(face)
    return unary_union(faces)


class GenericGeometryTests(unittest.TestCase):
    def test_overfull_tile_keeps_lines_and_complete_polygon_components(self):
        small_building = {
            **styled_feature(box(0, 0, 2, 2), "small"), "type": "building.yes",
        }
        large_building = {
            **styled_feature(box(10, 0, 20, 10), "large"), "type": "building.yes",
        }
        park_halves = [
            styled_feature(box(20, 0, 50, 30), "park"),
            styled_feature(box(50, 0, 80, 30), "park"),
        ]
        polygons = [small_building, park_halves[0], large_building, park_halves[1]]
        self.assertIs(fit_polygons_to_feature_budget(polygons, 2, 6), polygons)
        self.assertEqual(
            fit_polygons_to_feature_budget(polygons, 2, 5),
            [park_halves[0], large_building, park_halves[1]],
        )
        self.assertEqual(fit_polygons_to_feature_budget(polygons, 2, 3), [large_building])
        with self.assertRaisesRegex(GenericGeometryLimitError, "tile has 4 lines"):
            fit_polygons_to_feature_budget(polygons, 4, 3)

    def test_aggregate_piece_limit_prioritizes_areas_before_buildings(self):
        block = box(0, 0, 80, 80)
        buildings = [
            {**styled_feature(geom, name), "type": "building.yes"}
            for name, geom in (
                ("small", box(0, 0, 3, 3)),
                ("large", box(10, 10, 30, 30)),
                ("medium", box(0, 10, 5, 15)),
            )
        ]
        park = styled_feature(box(0, 40, 4, 42), "park")
        water = styled_feature(box(0, 50, 4, 54), "water")
        features = [*buildings, park, water]
        diagnostics = {}
        with self.assertRaises(GenericGeometryLimitError):
            clip_polygons(features, block, max_pieces_per_block=4)
        selected = clip_polygons_to_tile_budget(
            features, block, 5, 8,
            max_pieces_per_block=4, geometry_diagnostics=diagnostics,
        )
        self.assertEqual([feat["id"] for feat in selected], ["large", "park", "water"])
        self.assertEqual(diagnostics["tileFeatureBudget"]["overfullTiles"], 1)
        self.assertEqual(diagnostics["tileFeatureBudget"]["omittedComponents"], 2)

    def test_aggregate_piece_limit_never_writes_part_of_a_component(self):
        block = box(0, 0, 80, 30)
        # The block cuts this U shape into its two arms.
        large_park = styled_feature(
            Polygon([(0, 0), (20, 0), (20, 40), (30, 40), (30, 0), (50, 0),
                     (50, 60), (0, 60), (0, 0)]),
            "large park",
        )
        small_park = styled_feature(box(60, 0, 65, 5), "small park")
        self.assertEqual(len(clip_polygons([large_park], block)), 2)
        selected = clip_polygons_to_tile_budget(
            [large_park, small_park], block, 5, 6, max_pieces_per_block=2,
        )
        self.assertEqual([feat["id"] for feat in selected], ["small park"])

    def test_tile_budget_does_not_duplicate_invalid_geometry_samples(self):
        feature = styled_feature(Point(5, 5), "invalid")
        for block_limit in (2, 5):
            with self.subTest(block_limit=block_limit):
                diagnostics = {}
                selected = clip_polygons_to_tile_budget(
                    [
                        feature,
                        styled_feature(box(1, 10, 2, 13), "first"),
                        styled_feature(box(5, 10, 8, 13), "second"),
                        styled_feature(box(10, 10, 12, 13), "third"),
                    ],
                    box(0, 0, 30, 30), 1, 2,
                    max_pieces_per_block=block_limit, geometry_diagnostics=diagnostics,
                )
                self.assertEqual([feat["id"] for feat in selected], ["second"])
                self.assertEqual(diagnostics["droppedGeometryCount"], 1)
                self.assertEqual(len(diagnostics["droppedGeometrySamples"]), 1)

    def test_writer_rejects_combined_count_over_firmware_limit(self):
        polygon = styled_feature(box(0, 0, 2, 2))
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "oversized.fmb"
            with self.assertRaisesRegex(MapFormatLimitError, "tile feature limit"):
                write_fmb(path, [polygon] * MAX_BLOCK_FEATURES, [None], 0, 0, renderer_target=1)
            self.assertFalse(path.exists())

    def test_an_area_is_never_painted_over_by_the_one_around_it(self):
        lake = styled_feature(box(3000, 3000, 6000, 6000), "lake")
        # The block keeps a piece of the park that is smaller than the lake, so
        # only the size of the whole source area orders them safely.
        park = styled_feature(
            Polygon(
                box(100, 100, 8000, 8000).exterior.coords,
                [box(150, 2000, 7900, 4200).exterior.coords],
            ),
            "park",
        )
        pond = styled_feature(box(200, 200, 300, 300), "pond")
        same = [styled_feature(box(200, 200, 300, 300), name) for name in "ab"]
        ordered = funcs.order_areas_for_drawing([pond, *same, lake, park])
        self.assertEqual(
            [feature["_source_geometry_key"] for feature in ordered],
            ["park", "lake", "pond", "a", "b"],
        )
        written = funcs.clip_polygons_to_tile_budget(
            ordered, box(0, 0, 4096, 4096), 0, MAX_BLOCK_FEATURES
        )
        names = [feature["_source_geometry_key"] for feature in written]
        self.assertEqual(names, ["park", "lake", "pond", "a", "b"])

    def test_polygon_and_multipolygon_preserve_holes_and_all_components(self):
        polygon = get_geoms(
            {
                "type": "Polygon",
                "coordinates": [
                    [[0, 0], [20, 0], [20, 20], [0, 20], [0, 0]],
                    [[5, 5], [5, 15], [15, 15], [15, 5], [5, 5]],
                ],
            }
        )
        self.assertEqual(len(polygon), 1)
        self.assertEqual(len(polygon[0].interiors), 1)
        self.assertEqual(polygon[0].area, 300)

        multipolygon = get_geoms(
            {
                "type": "MultiPolygon",
                "coordinates": [
                    [[[30, 0], [40, 0], [40, 10], [30, 10], [30, 0]]],
                    [
                        [[0, 0], [20, 0], [20, 20], [0, 20], [0, 0]],
                        [[5, 5], [5, 15], [15, 15], [15, 5], [5, 5]],
                    ],
                ],
            }
        )
        self.assertEqual(len(multipolygon), 2)
        self.assertEqual([part.bounds[0] for part in multipolygon], [0, 30])
        self.assertEqual(sum(part.area for part in multipolygon), 400)

    def test_invalid_and_nonfinite_components_emit_typed_drop_diagnostics(self):
        diagnostics = {}
        geometries = get_geoms(
            {
                "type": "MultiPolygon",
                "coordinates": [
                    [[[0, 0], [10, 0], [10, 10], [0, 0]]],
                    [[[0, 0], [float("nan"), 0], [0, 10], [0, 0]]],
                    [[[0, 0], [1, 1], [0, 0]]],
                ],
            },
            geometry_diagnostics=diagnostics,
        )
        self.assertEqual(len(geometries), 1)
        self.assertEqual(
            diagnostics,
            {
                "droppedGeometryCount": 2,
                "droppedByCode": {"invalid_polygon_component": 2},
            },
        )

    def test_an_area_with_holes_stays_one_record(self):
        source = Polygon(
            [(0, 0), (30, 0), (30, 30), (0, 30), (0, 0)],
            [
                [(4, 4), (12, 4), (12, 12), (4, 12), (4, 4)],
                [(18, 16), (28, 16), (28, 26), (18, 26), (18, 16)],
            ],
        )
        for block in (box(0, 0, 24, 24), box(0, 0, 40, 40)):
            with self.subTest(block=block.bounds):
                expected = source.intersection(block)
                pieces = clip_polygons([styled_feature(source)], block)
                self.assertEqual(len(pieces), 1)
                self.assertEqual(pieces[0]["bbox"], expected.bounds)
                self.assertAlmostEqual(pieces[0]["geom"].area, expected.area)
                self.assertLess(expected.symmetric_difference(filled_area(pieces)).area, 1e-3)

    def test_a_lake_with_islands_is_never_cut_into_pieces(self):
        # A long lake with a chain of islands, as in many city parks. Cut into
        # triangles, most pieces fall below the size navigation still draws.
        shore = Polygon([
            (100, 100), (260, 60), (520, 90), (800, 70), (1000, 130), (980, 190),
            (760, 170), (540, 200), (300, 160), (130, 190), (100, 100),
        ])
        islands = [Point(x, 125).buffer(size, quad_segs=6) for x, size in
                   ((200, 14), (330, 6), (420, 20), (610, 11), (700, 5), (900, 18))]
        lake = Polygon(shore.exterior, [island.exterior for island in islands])
        pieces = clip_polygons([styled_feature(lake, "lake")], box(0, 0, 4096, 4096))
        expected = set_precision(lake, 1.0, mode="valid_output")
        self.assertEqual(len(pieces), 1)
        self.assertEqual(pieces[0]["bbox"], expected.bounds)
        filled = filled_area(pieces)
        self.assertLess(expected.symmetric_difference(filled).area, 1e-2)
        for island in expected.interiors:
            self.assertFalse(filled.covers(Polygon(island).representative_point()))

    def test_holes_that_touch_are_joined_without_gaps(self):
        touching = {
            # Corner to corner with the shell, and with each other.
            "shell vertex": Polygon(
                [(0, 0), (40, 0), (40, 40), (0, 40), (0, 0)],
                [[(0, 0), (10, 5), (5, 10), (0, 0)]],
            ),
            "chain": Polygon(
                [(0, 0), (40, 0), (40, 40), (0, 40), (0, 0)],
                [box(5, 5, 10, 10).exterior, box(10, 10, 15, 15).exterior,
                 box(15, 15, 20, 20).exterior],
            ),
            "island in a bay": Polygon(
                [(0, 0), (60, 0), (60, 60), (40, 60), (40, 20), (20, 20), (20, 60),
                 (0, 60), (0, 0)],
                [box(5, 50, 8, 55).exterior, box(45, 50, 48, 55).exterior],
            ),
        }
        for name, source in touching.items():
            with self.subTest(name=name):
                self.assertTrue(source.is_valid)
                pieces = clip_polygons([styled_feature(source)], box(0, 0, 80, 80))
                self.assertEqual(len(pieces), 1)
                self.assertLess(source.symmetric_difference(filled_area(pieces)).area, 1e-3)

    def test_neighbouring_blocks_share_their_edge(self):
        # A one-unit gap showed as a black line across lakes at close zooms.
        lake = styled_feature(box(3000, 3000, 6000, 6000), "lake")
        blocks = [box(x, y, x + 4096, y + 4096) for x in (0, 4096) for y in (0, 4096)]
        source = (ROOT / "scripts" / "extract_features.py").read_text(encoding="utf-8")
        self.assertIn("mapblock_bbox = box(min_x, min_y, min_x + 4096, min_y + 4096)", source)
        pieces = [piece for block in blocks for piece in clip_polygons([lake], block)]
        self.assertEqual(sum(piece["geom"].area for piece in pieces), 3000 * 3000)

    def test_water_stays_visible_under_marinas(self):
        def area(kind, geometry):
            return {**styled_feature(geometry, kind), "type": kind}

        park = area("leisure.park", box(0, 0, 1000, 1000))
        dock = area("natural.water", box(100, 100, 400, 400))
        marina = area("leisure.marina", box(90, 90, 300, 300))
        swimming = area("leisure.swimming_area", box(150, 150, 200, 200))
        dry_marina = area("leisure.marina", box(600, 600, 700, 700))
        island = area("landuse.grass", box(200, 200, 260, 260))
        ordered = [item["id"] for item in funcs.order_areas_for_drawing(
            [swimming, island, marina, dry_marina, dock, park]
        )]
        self.assertEqual(ordered[0], "leisure.park")
        water = ordered.index("natural.water")
        self.assertLess(ordered.index("leisure.swimming_area"), water)
        self.assertEqual(ordered[1:water].count("leisure.marina"), 1)
        self.assertLess(water, ordered.index("landuse.grass"))
        # A marina on dry land keeps the place its size gives it.
        self.assertEqual(ordered[water + 1:].count("leisure.marina"), 1)

    def test_one_bad_point_does_not_lose_a_lake(self):
        # As GDAL writes a very large lake: a spur that crosses the shore, an
        # island outline that reaches past the shore, and one without any area.
        shore = [(0, 0), (1000, 0), (1000, 600), (1002, 601), (1000, 601),
                 (1002, 599), (1000, 1000), (0, 1000), (0, 0)]
        islands = [
            [(200, 200), (300, 200), (300, 300), (200, 300), (200, 200)],
            [(-50, 700), (100, 700), (100, 800), (-50, 800), (-50, 700)],
            [(500, 500), (500, 500), (501, 500), (500, 500)],
        ]
        lake = {"type": "MultiPolygon", "coordinates": [[shore, *islands]]}
        self.assertFalse(Polygon(shore).is_valid)

        diagnostics = {}
        self.assertEqual(get_geoms(lake, diagnostics), [])
        self.assertEqual(diagnostics["droppedByCode"], {"invalid_polygon_component": 1})

        def extract(**properties):
            conf = {"feature_types": {"building": [], "natural": ["water"]}}
            diagnostics = {}
            found = funcs.process_features(
                [{"properties": {"osm_id": "1", **properties}, "geometry": lake}],
                conf, geometry_diagnostics=diagnostics,
            )
            return found, diagnostics

        found, diagnostics = extract(natural="water")
        self.assertEqual(diagnostics, {})
        self.assertTrue(all(item["geom"].is_valid for item in found))
        whole = unary_union([item["geom"] for item in found])
        # The shore bulges by a 401 m long, 2 m wide triangle.
        self.assertAlmostEqual(whole.area, 1_000_000 + 401 - 10_000 - 10_000, delta=3)
        self.assertTrue(whole.contains(Point(500, 500)))
        self.assertFalse(whole.intersects(Point(250, 250)))
        self.assertFalse(whole.intersects(Point(-20, 750)))
        # The building pipeline keeps deciding about outlines on its own.
        self.assertEqual(extract(building="yes")[0], [])

    def test_a_microscopic_crossing_does_not_lose_a_lake(self):
        # Real map coordinates: the area of a tiny leftover once rounded to
        # nothing, and that dropped everything.
        def ring_with_spur(seed, size=0.01, count=200):
            source = random.Random(seed)
            shore = [
                (560_000 + (7000 + source.uniform(-300, 300)) * math.cos(math.tau * i / count),
                 6_870_000 + (7000 + source.uniform(-300, 300)) * math.sin(math.tau * i / count))
                for i in range(count)
            ]
            at = source.randrange(1, count)
            (x0, y0), (x1, y1) = shore[at - 1], shore[at]
            along = source.random()
            x, y = x0 + (x1 - x0) * along, y0 + (y1 - y0) * along
            spur = [
                (x + source.uniform(-size, size), y + source.uniform(-size, size))
                for _ in range(source.randint(3, 6))
            ]
            ring = shore[:at] + spur + shore[at:]
            return Polygon(shore), [*ring, ring[0]]

        invalid = 0
        for seed in range(400):
            shore, ring = ring_with_spur(seed)
            if not shore.is_valid or Polygon(ring).is_valid:
                continue
            invalid += 1
            found = get_geoms(
                {"type": "Polygon", "coordinates": [ring]}, repair_areas=True)
            with self.subTest(seed=seed):
                self.assertAlmostEqual(
                    sum(item.area for item in found), shore.area, delta=1000)
        self.assertGreater(invalid, 5)

    def test_a_scribble_is_dropped_instead_of_stopping_the_map(self):
        # 400 chords of a circle, almost all of them crossing each other.
        scribble = [
            (1000 * math.cos(index * 2.39996), 1000 * math.sin(index * 2.39996))
            for index in range(400)
        ]
        scribble.append(scribble[0])
        diagnostics = {}
        self.assertEqual(get_geoms(
            {"type": "Polygon", "coordinates": [scribble]}, diagnostics,
            repair_areas=True,
        ), [])
        self.assertEqual(diagnostics["droppedByCode"], {"invalid_polygon_component": 1})

    def test_a_nature_reserve_never_hides_what_it_protects(self):
        def area(kind, geometry):
            return {**styled_feature(geometry, kind), "type": kind}

        ordered = [item["id"] for item in funcs.order_areas_for_drawing([
            area("natural.water", box(0, 0, 1000, 1000)),
            area("natural.wood", box(1000, 0, 1900, 1000)),
            # Smaller than the river and the wood it partly covers.
            area("leisure.nature_reserve", box(800, 0, 1200, 500)),
            area("leisure.park", box(0, 0, 3000, 3000)),
        ])]
        self.assertEqual(ordered, [
            "leisure.nature_reserve", "leisure.park", "natural.water", "natural.wood",
        ])

    def test_the_tag_that_names_the_ground_decides_the_type(self):
        def extract(**properties):
            conf = {"feature_types": {
                "building": [], "leisure": [], "natural": ["water", "wood"],
                "landuse": ["meadow"],
            }}
            return [item["type"] for item in funcs.process_features([{
                "properties": {"osm_way_id": "1", **properties},
                "geometry": {"type": "Polygon", "coordinates": [
                    [[0, 0], [9, 0], [9, 9], [0, 9], [0, 0]]]},
            }], conf)]

        self.assertEqual(extract(leisure="fishing", natural="water"), ["natural.water"])
        self.assertEqual(extract(leisure="park", natural="wood"), ["leisure.park"])
        self.assertEqual(extract(building="yes", natural="water"), ["building.yes"])
        reserve = "nature_reserve"
        self.assertEqual(extract(leisure=reserve, natural="wood"), ["natural.wood"])
        self.assertEqual(extract(leisure=reserve, landuse="meadow"), ["landuse.meadow"])
        self.assertEqual(extract(leisure=reserve, natural="cliff", landuse="port"),
                         ["leisure.nature_reserve"])
        self.assertEqual(extract(leisure=reserve), ["leisure.nature_reserve"])
        self.assertEqual(extract(natural="wood"), ["natural.wood"])

    def test_an_area_beyond_the_reader_workspace_is_halved(self):
        shell = Point(2048, 2048).buffer(1900, quad_segs=600)
        holes = [Point(x, y).buffer(20, quad_segs=8).exterior
                 for x in range(900, 3200, 100) for y in range(900, 3200, 100)]
        source = Polygon(shell.exterior, holes)
        with patch("funcs.MAX_AREA_POINTS", 4000):
            pieces = clip_polygons([styled_feature(source)], box(0, 0, 4096, 4096))
        self.assertGreater(len(pieces), 1)
        self.assertLess(len(pieces), 12)
        self.assertTrue(all(len(item["geom"].exterior.coords) <= 4002 for item in pieces))
        expected = set_precision(source, 1.0, mode="valid_output")
        # Cutting rounds each crossing point to the grid once.
        self.assertLess(abs(sum(item["geom"].area for item in pieces) - expected.area), 60)

    def test_joining_is_stable_and_writes_identical_fmb_bytes(self):
        source = Polygon(
            [(0, 0), (30, 0), (30, 30), (0, 30), (0, 0)],
            [[(5, 5), (25, 5), (25, 25), (5, 25), (5, 5)]],
        )
        clipping_box = box(0, 0, 30, 30)
        first = clip_polygons([styled_feature(source)], clipping_box)
        second = clip_polygons([styled_feature(source)], clipping_box)
        self.assertEqual(
            [geometry["geom"].wkb for geometry in first],
            [geometry["geom"].wkb for geometry in second],
        )

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            write_fmb(root / "first.fmb", first, [], 0, 0, renderer_target=1)
            write_fmb(root / "second.fmb", second, [], 0, 0, renderer_target=1)
            self.assertEqual(
                (root / "first.fmb").read_bytes(),
                (root / "second.fmb").read_bytes(),
            )

    def test_fmb_precision_preserves_representable_real_world_hole(self):
        # Reduced EPSG:3857 coordinates from an ordinary parking relation that
        # previously failed after its pieces were rounded to FMB.
        source = Polygon(
            [
                (552.031362, 2224.15555),
                (613.379533, 2240.867527),
                (622.38528, 2209.812423),
                (613.969526, 2207.378518),
                (625.902976, 2166.236491),
                (620.748883, 2164.73971),
                (610.407303, 2200.376164),
                (564.076131, 2186.94415),
                (560.847865, 2196.835942),
                (558.220725, 2204.931599),
                (552.031362, 2224.15555),
            ],
            [[
                (575.219212, 2194.558226),
                (606.711496, 2204.319869),
                (606.56678, 2209.278786),
                (608.615059, 2213.365664),
                (604.96378, 2223.569851),
                (601.178917, 2224.74125),
                (569.820216, 2215.552275),
                (575.219212, 2194.558226),
            ]],
        )
        expected = set_precision(source, 1.0, mode="valid_output")
        pieces = clip_polygons(
            [styled_feature(source)],
            box(0, 0, 4096, 4096),
        )
        filled = filled_area(pieces)

        self.assertEqual(len(pieces), 1)
        self.assertLess(expected.symmetric_difference(filled).area, 1e-3)
        self.assertGreater(expected.area, 1_700)
        hole = Polygon(expected.interiors[0])
        self.assertFalse(filled.covers(hole.representative_point()))

    def test_fmb_precision_repairs_boundary_and_submetre_slivers(self):
        sources = (
            Polygon(
                [
                    (256.833672, 84.313821),
                    (315.064898, 124.343063),
                    (373.10688, 39.910804),
                    (314.875655, -0.118164),
                    (256.833672, 84.313821),
                ]
            ),
            Polygon(
                [
                    (1430.786758, 158.878966),
                    (1430.931474, 157.941692),
                    (1440.059672, 158.644647),
                    (1449.032023, 152.955915),
                    (1449.321453, 153.424552),
                    (1440.004012, 159.347603),
                    (1430.786758, 158.878966),
                ]
            ),
        )

        for index, source in enumerate(sources):
            with self.subTest(index=index):
                pieces = clip_polygons(
                    [styled_feature(source, f"precision-{index}")],
                    box(0, 0, 4096, 4096),
                )
                self.assertTrue(pieces)
                self.assertTrue(all(item["geom"].is_valid for item in pieces))

    def test_a_ring_that_fills_or_moves_a_hole_is_rejected(self):
        shell = [(0, 0), (100, 0), (100, 100), (0, 100), (0, 0)]
        hole = [(35, 35), (35, 65), (65, 65), (65, 35), (35, 35)]
        source = Polygon(shell, [hole])
        joined = [(0, 0), *hole, *shell]
        _validate_joined_ring(source, joined)
        for name, walk in {
            "filled": shell,
            "one-way bridge": [*shell[:-1], *hole, (0, 0)],
            "moved": [(0, 0), *[(x + 1, y) for x, y in hole], *shell],
            "open": joined[:-1],
        }.items():
            with self.subTest(name=name), self.assertRaises(GenericGeometryError):
                _validate_joined_ring(source, walk)

    def test_invalid_block_polygon_is_dropped_with_bounded_diagnostics(self):
        invalid = styled_feature(
            Polygon([(0, 0), (10, 0), (10, 10), (0, 0)]),
            "w123",
        )
        invalid["_source_geometry_component"] = 2
        valid = styled_feature(
            Polygon([(20, 0), (30, 0), (30, 10), (20, 0)]),
            "w456",
        )
        diagnostics = {}
        snap_to_fmb_precision = funcs._snap_to_fmb_precision

        def fail_one_source(polygon):
            if polygon.bounds[0] < 20:
                raise GenericGeometryError(
                    "generic polygon becomes invalid at FMB coordinate precision"
                )
            return snap_to_fmb_precision(polygon)

        with patch(
            "funcs._snap_to_fmb_precision",
            side_effect=fail_one_source,
        ):
            pieces = clip_polygons(
                [invalid, valid],
                box(0, 0, 40, 40),
                geometry_diagnostics=diagnostics,
            )

        self.assertEqual([item["id"] for item in pieces], ["w456"])
        self.assertEqual(diagnostics["droppedGeometryCount"], 1)
        self.assertEqual(
            diagnostics["droppedByCode"],
            {"invalid_block_polygon": 1},
        )
        self.assertEqual(
            diagnostics["droppedGeometrySamples"],
            [
                {
                    "blockOrigin": [0, 0],
                    "component": 2,
                    "reason": (
                        "generic polygon becomes invalid at FMB coordinate precision"
                    ),
                    "sourceGeometryKey": "w123",
                }
            ],
        )

    def test_piece_limits_fail_closed(self):
        comb = Polygon(
            [(0, 0), (90, 0), (90, 50), (80, 50), (80, 10), (60, 10), (60, 50),
             (50, 50), (50, 10), (30, 10), (30, 50), (0, 50), (0, 0)]
        )
        block = box(0, 20, 100, 60)
        self.assertEqual(len(clip_polygons([styled_feature(comb)], block)), 3)
        with self.assertRaises(GenericGeometryLimitError) as raised:
            clip_polygons([styled_feature(comb)], block, max_pieces_per_source=2)
        self.assertEqual(raised.exception.code, "generic_geometry_amplification_limit")
        with self.assertRaises(GenericGeometryLimitError):
            clip_polygons(
                [styled_feature(comb), styled_feature(box(92, 20, 99, 30), "second")],
                block, max_pieces_per_block=3,
            )

    def test_detailed_area_with_a_hole_encodes_one_small_record(self):
        # Triangles once needed over 2,048 records for this area.
        shell = Point(2048, 2048).buffer(1600, quad_segs=600)
        source = Polygon(shell.exterior, [box(2000, 2000, 2100, 2100).exterior])
        pieces = clip_polygons(
            [styled_feature(source)], box(0, 0, 4096, 4096), max_pieces_per_source=1,
        )
        self.assertEqual(len(pieces), 1)
        expected = set_precision(source, 1.0, mode="valid_output")
        self.assertAlmostEqual(pieces[0]["geom"].area, expected.area)
        with tempfile.TemporaryDirectory() as tmp:
            output = pathlib.Path(tmp) / "dense.fmb"
            write_fmb(output, pieces, [], 0, 0, renderer_target=1)
            self.assertLess(output.stat().st_size, 16 * 1024)

    def test_explicit_debug_render_keeps_hole_transparent(self):
        source = Polygon(
            [(8, 8), (56, 8), (56, 56), (8, 56), (8, 8)],
            [[(24, 24), (40, 24), (40, 40), (24, 40), (24, 24)]],
        )
        with tempfile.TemporaryDirectory() as tmp:
            output = pathlib.Path(tmp) / "debug.png"
            render_map(
                clip_polygons([styled_feature(source)], box(0, 0, 64, 64)),
                output,
                min_x=0,
                min_y=0,
                image_size=(64, 64),
            )
            with Image.open(output) as rendered:
                background = (
                    (BACKGROUND_COLOR >> 16) & 0xFF,
                    (BACKGROUND_COLOR >> 8) & 0xFF,
                    BACKGROUND_COLOR & 0xFF,
                )
                self.assertEqual(rendered.getpixel((32, 32)), background)
                self.assertNotEqual(rendered.getpixel((16, 32)), background)

    def test_cli_defaults_to_no_debug_artifacts_and_rejects_output_subdirectory(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            prefix = root / "features"
            output = root / "map"
            (root / "features_lines.geojson").write_text(
                json.dumps({"type": "FeatureCollection", "features": []}),
                encoding="utf-8",
            )
            (root / "features_polygons.geojson").write_text(
                json.dumps(
                    {
                        "type": "FeatureCollection",
                        "features": [
                            {
                                "type": "Feature",
                                "properties": {
                                    "osm_way_id": 1,
                                    "landuse": "grass",
                                },
                                "geometry": {
                                    "type": "Polygon",
                                    "coordinates": [
                                        [[0, 0], [100, 0], [100, 100], [0, 100], [0, 0]]
                                    ],
                                },
                            }
                        ],
                    }
                ),
                encoding="utf-8",
            )
            command = [
                sys.executable,
                str(ROOT / "scripts" / "extract_features.py"),
                "0",
                "0",
                "0.01",
                "0.01",
                str(prefix),
                str(output),
            ]
            result = subprocess.run(
                command,
                cwd=ROOT / "scripts",
                text=True,
                capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(list(output.rglob("*.fmb")))
            self.assertFalse((output / "test_imgs").exists())
            self.assertFalse(list(output.rglob("*.png")))

            rejected = subprocess.run(
                command
                + [
                    "--debug-image-dir",
                    str(output / "debug"),
                    "--debug-image-limit",
                    "1",
                ],
                cwd=ROOT / "scripts",
                text=True,
                capture_output=True,
            )
            self.assertEqual(rejected.returncode, 2)
            self.assertIn(
                "--debug-image-dir must be outside the map output",
                rejected.stderr,
            )


if __name__ == "__main__":
    unittest.main()
