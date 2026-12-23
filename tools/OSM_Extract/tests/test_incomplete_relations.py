from pathlib import Path
import json
import sqlite3
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import build_building_source_index  # noqa: E402
from build_building_source_index import scan_source  # noqa: E402
from building_source_index import (  # noqa: E402
    BuildingSourceIndex,
    BuildingSourceIndexError,
    initialize_source_index_database,
    verify_source_index_database,
)
from incomplete_relations import drawable_members  # noqa: E402

FIXTURE = ROOT / "tests" / "fixtures" / "incomplete_building_relations.osm"
BUILDING = {"type": "building"}
AREA = {"type": "multipolygon", "building": "yes"}
EVERYWHERE = [(-1_800_000_000, -850_000_000, 1_800_000_000, 850_000_000)]


def members(*values):
    return [
        {"type": key[0], "key": key, "role": role} for key, role in values
    ]


class DrawableMembersTests(unittest.TestCase):
    def keys(self, tags, listed, missing, way_ends=None):
        ends = {key: ("n1", "n1") for key, _ in listed if key.startswith("w")}
        kept = drawable_members(
            tags, members(*listed), missing, {**ends, **(way_ends or {})}
        )
        return None if kept is None else [member["key"] for member in kept]

    def test_a_lost_hole_leaves_the_outline_and_the_other_holes(self):
        self.assertEqual(
            self.keys(AREA, [("w1", "outer"), ("w2", "inner"), ("w3", "inner")], {"w2"}),
            ["w1", "w3"],
        )

    def test_the_remaining_pieces_of_a_lost_hole_go_with_it(self):
        listed = [("w1", "outer"), *((f"w{key}", "inner") for key in range(2, 8))]
        ends = {
            # w2, w3 and the lost w4 were one hole; w5 and w6 are a whole one.
            "w2": ("n10", "n11"), "w3": ("n11", "n12"),
            "w5": ("n20", "n21"), "w6": ("n21", "n20"),
        }
        self.assertEqual(self.keys(AREA, listed, {"w4"}, ends), ["w1", "w5", "w6", "w7"])

    def test_a_lost_piece_of_the_outline_leaves_the_area_out(self):
        for role in ("outer", "", "unknown"):
            with self.subTest(role=role):
                self.assertIsNone(
                    self.keys(AREA, [("w1", "outer"), ("w2", role)], {"w2"})
                )

    def test_holes_without_any_outline_are_not_drawn(self):
        self.assertIsNone(self.keys(AREA, [("w1", "inner"), ("w2", "inner")], {"w2"}))

    def test_members_gdal_does_not_need_are_dropped(self):
        listed = [("w1", "outer"), ("n2", "label"), ("w3", "subarea")]
        self.assertEqual(self.keys(AREA, listed, {"n2", "w3"}), ["w1"])

    def test_building_relation_needs_its_outline_only(self):
        listed = [("w1", "outline"), ("w2", "part"), ("w3", "part"), ("n4", "entrance")]
        self.assertEqual(self.keys(BUILDING, listed, {"w2", "n4"}), ["w1", "w3"])
        self.assertIsNone(self.keys(BUILDING, listed, {"w1"}))
        self.assertIsNone(
            self.keys(BUILDING, [("w1", "outer"), ("w2", "outer"), ("w3", "part")], {"w2"})
        )

    def test_nothing_left_is_left_out(self):
        self.assertIsNone(self.keys(BUILDING, [("w1", "part")], {"w1"}))


class IncompleteSourceIndexTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.index = BuildingSourceIndex(temporary.name, "1" * 64)

    def build(self):
        self.index.build_with_scanner(lambda path: scan_source(FIXTURE, path))

    def lose(self, table, key):
        """Make the scan itself lose one object that the source has."""

        def initialize(connection):
            initialize_source_index_database(connection)
            connection.execute(
                f"CREATE TRIGGER lose BEFORE INSERT ON {table} "
                f"WHEN NEW.object_key = '{key}' BEGIN SELECT RAISE(IGNORE); END"
            )

        return patch.object(
            build_building_source_index, "initialize_source_index_database", initialize
        )

    def test_missing_members_reduce_or_remove_only_their_relation(self):
        self.build()
        connection = sqlite3.connect(self.index.database_path)
        self.addCleanup(connection.close)
        relations = {
            key: [member["key"] for member in json.loads(value)]
            for key, value in connection.execute(
                "SELECT object_key, members_json FROM relations"
            )
        }
        self.assertEqual(relations, {"r100": ["w10", "w11"], "r102": ["w30", "w31"]})
        self.assertEqual(
            {
                key: json.loads(value)
                for key, value in connection.execute(
                    "SELECT relation_key, missing_json FROM incomplete_relations"
                )
            },
            {
                "r100": ["w91", "w92"], "r101": ["w93"], "r102": ["w94"],
                "r103": ["w95"], "r104": ["r101"],
            },
        )
        self.assertEqual(self.index.validate()["relationCount"], 2)
        self.assertEqual(list(self.index.repaired_relations()), ["r100", "r102"])

    def test_left_out_relation_with_a_left_out_member_keeps_the_source_usable(self):
        # Both lose their outline, in either order of the missing ways.
        for parent_way, child_way in ((96, 97), (97, 96)):
            with self.subTest(parent_way=parent_way), tempfile.TemporaryDirectory() as temp:
                source = Path(temp) / "source.osm"
                source.write_text(FIXTURE.read_text().replace("</osm>", f"""
  <relation id="105" version="1">
    <member type="way" ref="{parent_way}" role="outline"/>
    <member type="relation" ref="106" role="outline"/>
    <member type="way" ref="40" role="part"/>
    <tag k="type" v="building"/>
    <tag k="building" v="yes"/>
  </relation>
  <relation id="106" version="1">
    <member type="way" ref="{child_way}" role="outer"/>
    <member type="way" ref="20" role="outer"/>
    <tag k="type" v="multipolygon"/>
    <tag k="building" v="yes"/>
  </relation>
</osm>"""))
                index = BuildingSourceIndex(temp, "1" * 64)
                index.build_with_scanner(lambda path: scan_source(source, path))
                report = index.incomplete_relation_report(EVERYWHERE)
                self.assertEqual(report["leftOutCount"], 5)
                self.assertLessEqual({"r105", "r106"}, set(report["relationKeys"]))

    def test_report_is_limited_to_the_requested_area(self):
        self.build()
        self.assertEqual(
            self.index.incomplete_relation_report(EVERYWHERE),
            {
                "relationCount": 5,
                "leftOutCount": 3,
                "relationKeys": ["r100", "r101", "r102", "r103", "r104"],
            },
        )
        self.assertEqual(
            self.index.incomplete_relation_report([(20_000, 20_000, 40_000, 40_000)]),
            {"relationCount": 1, "leftOutCount": 0, "relationKeys": ["r100"]},
        )
        self.assertEqual(
            self.index.incomplete_relation_report([(500_000, 0, 600_000, 1)]),
            {"relationCount": 0, "leftOutCount": 0, "relationKeys": []},
        )

    def test_member_lost_by_the_scan_still_fails(self):
        for table, key, relation in (
            ("ways", "w10", "r100"),
            ("ways", "w11", "r100"),
            ("ways", "w31", "r102"),
            ("relations", "r101", "r104"),
        ):
            with self.subTest(key=key), self.lose(table, key):
                with self.assertRaisesRegex(
                    BuildingSourceIndexError,
                    f"{relation} member {key} is in the source but was not indexed",
                ) as raised:
                    self.build()
                self.assertEqual(raised.exception.code, "building_relation_incomplete")
                self.assertFalse(self.index.database_path.exists())

    def test_reduction_the_rule_does_not_explain_is_rejected(self):
        self.build()
        for statement in (
            "UPDATE incomplete_relations SET missing_json = '[\"w91\"]' "
            "WHERE relation_key = 'r100'",
            "UPDATE incomplete_relations SET bounds_e7_json = 'null' "
            "WHERE relation_key = 'r101'",
            "DELETE FROM incomplete_relations",
            # Losing the hole that the source has is not covered by the record.
            "UPDATE relations SET members_json = "
            "'[{\"key\":\"w10\",\"role\":\"outer\",\"type\":\"w\"}]' "
            "WHERE object_key = 'r100'",
        ):
            with self.subTest(statement=statement):
                connection = sqlite3.connect(self.index.database_path)
                try:
                    connection.execute(statement)
                    if "UPDATE relations" in statement:
                        connection.execute(
                            "DELETE FROM relation_members "
                            "WHERE relation_key = 'r100' AND member_key = 'w11'"
                        )
                    with self.assertRaises(BuildingSourceIndexError):
                        verify_source_index_database(
                            connection, repair_relation_bounds=False
                        )
                finally:
                    connection.rollback()
                    connection.close()

    def test_complete_source_keeps_the_index_schema(self):
        source = ROOT / "tests" / "fixtures" / "calibration_source.osm"
        self.index.build_with_scanner(lambda path: scan_source(source, path))
        connection = sqlite3.connect(self.index.database_path)
        self.addCleanup(connection.close)
        self.assertEqual(
            {
                name
                for name, in connection.execute(
                    "SELECT name FROM sqlite_master WHERE type = 'table'"
                )
            },
            {"metadata", "nodes", "ways", "relations", "relation_members"},
        )
        self.assertEqual(self.index.repaired_relations(), {})


class RepairIncompleteRelationsTests(unittest.TestCase):
    def test_only_the_reduced_relations_change(self):
        import osmium

        from repair_incomplete_relations import repair_relations

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            index = BuildingSourceIndex(root / "cache", "1" * 64)
            index.build_with_scanner(lambda path: scan_source(FIXTURE, path))
            output = root / "repaired.osm.pbf"
            self.assertEqual(
                repair_relations(FIXTURE, index.manifest_path, output),
                ["r100", "r102"],
            )

            def objects(path):
                return {
                    (item.type_str(), item.id): (
                        dict((tag.k, tag.v) for tag in item.tags),
                        [node.ref for node in item.nodes] if item.is_way() else None,
                        [(m.type, m.ref, m.role) for m in item.members]
                        if item.is_relation() else None,
                    )
                    for item in osmium.FileProcessor(str(path))
                }

            before, after = objects(FIXTURE), objects(output)
            self.assertEqual(before.keys(), after.keys())
            self.assertEqual(
                {key for key in before if before[key] != after[key]},
                {("r", 100), ("r", 102)},
            )
            self.assertEqual(
                after[("r", 100)][2], [("w", 10, "outer"), ("w", 11, "inner")]
            )
            # An already reduced relation needs no second copy.
            self.assertEqual(
                repair_relations(output, index.manifest_path, root / "again.osm.pbf"),
                [],
            )
            self.assertFalse((root / "again.osm.pbf").exists())

            changed = root / "changed.osm"
            changed.write_text(
                FIXTURE.read_text(encoding="utf-8").replace(
                    '    <member type="way" ref="11" role="inner"/>\n', ""
                ),
                encoding="utf-8",
            )
            with self.assertRaisesRegex(
                BuildingSourceIndexError, "source relation r100 is incomplete"
            ):
                repair_relations(changed, index.manifest_path, output)


if __name__ == "__main__":
    unittest.main()
