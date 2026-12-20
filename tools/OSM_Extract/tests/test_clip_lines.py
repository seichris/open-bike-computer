import json
import math
import os
import pathlib
import random
import struct
import subprocess
import sys
import tempfile
import unittest
from collections import Counter

from shapely import LineString, box, intersection


ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

from funcs import clip_lines, merge_geometry_diagnostics  # noqa: E402


EARTH_RADIUS_METERS = 6_378_137
HOST_FONT_CANDIDATES = (
    pathlib.Path("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"),
    pathlib.Path("/System/Library/Fonts/Supplemental/Arial Unicode.ttf"),
)
# Enters block (4096, 4096) from the left, leaves through its bottom edge and
# then touches that edge again only at (4296, 4096).
TOUCHING_ROAD = [
    (4086, 4196), (4196, 4196), (4196, 4086),
    (4296, 4086), (4296, 4096), (4396, 4086),
]
# Inside block (0, 0) and one ULP long: GEOS reduces its block intersection
# to an empty line.
ULP_SHORT_ROAD = [
    (2815.860862137019, 3797.2024186666486),
    (2815.8608621370204, 3797.2024186666486),
]
# Crosses the corner of block (4096, 4096) within a nanometre: GEOS returns
# the corner point as the whole intersection.
CORNER_CONTACT_ROAD = [
    (4096.000000001, 4095.999999999),
    (4095.999999999, 4096.000000001),
]


def block_box(min_x, min_y):
    # The exact block geometry extract_features.py clips with.
    return box(min_x, min_y, min_x + 4095, min_y + 4096)


def expected_line_parts(line, block):
    """Line parts the clip must emit: the whole result when it is a line or
    multiline, otherwise only the LineString components, in GEOS order."""
    if not block.intersects(line) or block.touches(line):
        return []
    result = intersection(line, block)
    if not result.is_valid:
        return []
    parts = [result] if result.geom_type == "LineString" else [
        part for part in result.geoms if part.geom_type == "LineString"
    ]
    return [part.wkb for part in parts if part.is_valid and not part.is_empty]


class ClipLinesTests(unittest.TestCase):
    def test_boundary_touch_points_are_dropped_beside_line_parts(self):
        block = block_box(0, 0)
        line = LineString(
            [(-10, 100), (100, 100), (100, -10), (200, -10), (200, 0), (300, -10)]
        )
        self.assertEqual(intersection(line, block).geom_type, "GeometryCollection")
        diagnostics = {}
        clipped = clip_lines(
            [
                {
                    "id": 1,
                    "geom": line,
                    "label_tags": {"name": "Spike Road"},
                    "label_candidates": [
                        {"midpoint": (50.0, 100.0)},
                        {"midpoint": (200.0, 0.0)},
                    ],
                }
            ],
            block,
            label_diagnostics=diagnostics,
        )
        self.assertEqual(
            [feature["geom"].wkt for feature in clipped],
            ["LINESTRING (0 100, 100 100, 100 0)"],
        )
        self.assertEqual(clipped[0]["bbox"], (0.0, 0.0, 100.0, 100.0))
        # The touch point owns no label: its candidate is rejected, not drawn.
        self.assertEqual(clipped[0]["label_candidates"], [{"midpoint": (50.0, 100.0)}])
        self.assertEqual(
            diagnostics,
            {
                "namedRoadsClipped": 1,
                "clippedCandidates": 1,
                "candidatesRejectedByBlockOwnership": 1,
            },
        )

    def test_a_line_one_ulp_long_is_counted_instead_of_drawn(self):
        block = block_box(0, 0)
        line = LineString(ULP_SHORT_ROAD)
        self.assertTrue(block.intersects(line) and not block.touches(line))
        self.assertTrue(intersection(line, block).is_empty)
        diagnostics = {}
        self.assertEqual(
            clip_lines([{"geom": line}], block, geometry_diagnostics=diagnostics), []
        )
        self.assertEqual(
            diagnostics,
            {"lineClipsWithoutLength": 1, "lineClipsWithoutLengthByResult": {"empty": 1}},
        )

    def test_a_corner_contact_point_is_counted_instead_of_drawn(self):
        block = block_box(4096, 4096)
        line = LineString(CORNER_CONTACT_ROAD)
        self.assertTrue(block.intersects(line) and not block.touches(line))
        self.assertEqual(intersection(line, block).geom_type, "Point")
        diagnostics = {}
        self.assertEqual(
            clip_lines([{"geom": line}], block, geometry_diagnostics=diagnostics), []
        )
        self.assertEqual(
            diagnostics,
            {"lineClipsWithoutLength": 1, "lineClipsWithoutLengthByResult": {"Point": 1}},
        )
        # Callers without a diagnostics mapping get the same output.
        self.assertEqual(clip_lines([{"geom": line}], block), [])

    def test_merge_geometry_diagnostics_adds_counts_and_breakdowns(self):
        target = {
            "lineClipsWithoutLength": 1,
            "lineClipsWithoutLengthByResult": {"empty": 1},
        }
        merge_geometry_diagnostics(
            target,
            {
                "lineClipsWithoutLength": 2,
                "lineClipsWithoutLengthByResult": {"empty": 1, "Point": 1},
                "droppedByCode": {"invalid_block_polygon": 3},
            },
        )
        self.assertEqual(
            target,
            {
                "lineClipsWithoutLength": 3,
                "lineClipsWithoutLengthByResult": {"empty": 2, "Point": 1},
                "droppedByCode": {"invalid_block_polygon": 3},
            },
        )
        merge_geometry_diagnostics(target, {})
        self.assertEqual(target["lineClipsWithoutLength"], 3)

    def test_every_line_result_keeps_its_line_parts_in_order(self):
        # Integer coordinates on a coarse grid make exact boundary contacts
        # common, so every GEOS result shape is exercised.
        random_source = random.Random(20261030)
        block = box(0, 0, 100, 101)
        shapes = Counter()
        for _ in range(4_000):
            line = LineString(
                [
                    (random_source.randint(-8, 28) * 5, random_source.randint(-8, 28) * 5)
                    for _ in range(random_source.randint(2, 7))
                ]
            )
            if line.is_empty or not line.is_valid:
                continue
            if block.intersects(line) and not block.touches(line):
                shapes[intersection(line, block).geom_type] += 1
            with self.subTest(line=line.wkt):
                self.assertEqual(
                    [feature["geom"].wkb for feature in clip_lines([{"geom": line}], block)],
                    expected_line_parts(line, block),
                )
        for shape in ("LineString", "MultiLineString", "GeometryCollection"):
            self.assertGreater(shapes[shape], 10, shape)

    def test_dedicated_cycleway_survives_extraction_across_blocks(self):
        font = next(path for path in HOST_FONT_CANDIDATES if path.is_file())
        # Keep a painted lane on its parent street. Only the separately
        # mapped cycleway crosses the block boundary at x = 4096 metres.
        features = [
            {
                "type": "Feature",
                "properties": {"osm_id": 1, "highway": "cycleway", "name": "Vía Verde"},
                "geometry": {"type": "LineString", "coordinates": [[100, 100], [5000, 100]]},
            },
            {
                "type": "Feature",
                "properties": {
                    "osm_id": 2, "highway": "residential", "other_tags": '"cycleway"=>"lane"',
                },
                "geometry": {"type": "LineString", "coordinates": [[100, 200], [500, 200]]},
            },
        ]
        line_header = struct.Struct("<HBxB8xH")  # Skip max zoom and bounding box.
        for target in (2, 3):
            with self.subTest(target=target), tempfile.TemporaryDirectory() as tmp:
                root = pathlib.Path(tmp)
                for layer, items in (("lines", features), ("polygons", [])):
                    (root / f"features_{layer}.geojson").write_text(
                        json.dumps({"type": "FeatureCollection", "features": items}),
                        encoding="utf-8",
                    )
                result = subprocess.run(
                    [
                        sys.executable, "extract_features.py", "0", "0", "0.05", "0.01",
                        str(root / "features"), str(root / "map"),
                        "--renderer-format", str(target), "--preferred-language", "es",
                    ],
                    cwd=ROOT / "scripts",
                    env=dict(os.environ, OBC_LABEL_LATIN_FONT=str(font), OBC_LABEL_CJK_FONT=str(font)),
                    text=True, capture_output=True,
                )
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                for x, expected in ((0, [7, 51]), (1, [51])):
                    block = (root / "map" / "+000+000" / f"{x}_0.fmb").read_bytes()
                    version, polygons, lines = struct.unpack_from("<BHH", block, 3)
                    self.assertEqual((version, polygons, lines), (target + 1, 0, len(expected)))
                    offset = 8
                    types = []
                    for _ in range(lines):
                        color, width, type_id, points = line_header.unpack_from(block, offset)
                        types.append(type_id)
                        if type_id == 51:
                            self.assertEqual((color, width), (0x042E, 3))
                        offset += line_header.size + points * 4
                    self.assertCountEqual(types, expected)

    def test_extract_features_keeps_an_edge_touching_road_and_counts_a_ulp_short_one(self):
        host_font = next(
            (path for path in HOST_FONT_CANDIDATES if path.is_file()),
            None,
        )
        self.assertIsNotNone(host_font, "host font fixture is unavailable")
        self.assertEqual(
            intersection(LineString(TOUCHING_ROAD), block_box(4096, 4096)).geom_type,
            "GeometryCollection",
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "features_lines.geojson").write_text(
                json.dumps(
                    {
                        "type": "FeatureCollection",
                        "features": [
                            {
                                "type": "Feature",
                                "properties": {
                                    "osm_id": 1,
                                    "highway": "residential",
                                    "name": "Edge Road",
                                },
                                "geometry": {
                                    "type": "LineString",
                                    "coordinates": [list(point) for point in TOUCHING_ROAD],
                                },
                            },
                            {
                                "type": "Feature",
                                "properties": {"osm_id": 2, "highway": "residential"},
                                "geometry": {
                                    "type": "LineString",
                                    "coordinates": [list(point) for point in ULP_SHORT_ROAD],
                                },
                            },
                        ],
                    }
                ),
                encoding="utf-8",
            )
            # Feature coordinates are EPSG:3857 metres, like ogr2ogr's output.
            # A building 0.5 m wide across the x = 4096 block edge: 0.3 m of
            # it lie in block (0, 0) and 0.2 m in block (1, 0), and both clips
            # round away, so it is counted twice and drawn nowhere.
            (root / "features_polygons.geojson").write_text(
                json.dumps(
                    {
                        "type": "FeatureCollection",
                        "features": [
                            {
                                "type": "Feature",
                                "properties": {
                                    "osm_way_id": 7,
                                    "building": "yes",
                                    "other_tags": '"height"=>"12"',
                                },
                                "geometry": {
                                    "type": "Polygon",
                                    "coordinates": [[
                                        [4095.7, 1000],
                                        [4096.2, 1000],
                                        [4096.2, 1030],
                                        [4095.7, 1030],
                                        [4095.7, 1000],
                                    ]],
                                },
                            }
                        ],
                    }
                ),
                encoding="utf-8",
            )
            environment = os.environ.copy()
            environment.update(
                {
                    "OBC_LABEL_LATIN_FONT": str(host_font),
                    "OBC_LABEL_CJK_FONT": str(host_font),
                }
            )
            result = subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "scripts" / "extract_features.py"),
                    str(math.degrees(100 / EARTH_RADIUS_METERS)),
                    str(mercator_latitude(100)),
                    str(math.degrees(8_000 / EARTH_RADIUS_METERS)),
                    str(mercator_latitude(8_000)),
                    str(root / "features"),
                    str(root / "map"),
                    "--renderer-format",
                    "3",
                    "--preferred-language",
                    "en",
                ],
                cwd=ROOT / "scripts",
                env=environment,
                check=False,
                text=True,
                capture_output=True,
            )
            self.assertEqual(
                result.returncode,
                0,
                f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}",
            )
            # Block (1, 1) holds the clipped road beside the touch point.
            self.assertTrue((root / "map" / "+000+000" / "1_1.fmb").is_file())
            # The one-ULP road in block (0, 0) is counted, not written.
            diagnostics = json.loads(
                next(
                    line[len("GEOMETRY_DIAGNOSTICS:"):]
                    for line in result.stdout.splitlines()
                    if line.startswith("GEOMETRY_DIAGNOSTICS:")
                )
            )
            self.assertEqual(diagnostics.get("lineClipsWithoutLength"), 1)
            self.assertEqual(diagnostics.get("lineClipsWithoutLengthByResult"), {"empty": 1})
            # The sliver building is counted in both blocks it reaches.
            self.assertEqual(diagnostics.get("buildingClipsWithoutRecord"), 2)
            self.assertEqual(
                diagnostics.get("buildingClipsWithoutRecordByResult"), {"degenerate": 2}
            )
            building_stats = json.loads(
                next(
                    line[len("BUILDING_STATS:"):]
                    for line in result.stdout.splitlines()
                    if line.startswith("BUILDING_STATS:")
                )
            )
            self.assertEqual(building_stats["recordCount"], 0)
            self.assertEqual(building_stats["geometryDiagnostics"], diagnostics)


def mercator_latitude(y):
    return math.degrees(2 * math.atan(math.exp(y / EARTH_RADIUS_METERS)) - math.pi / 2)


if __name__ == "__main__":
    unittest.main()
