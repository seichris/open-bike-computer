import configparser
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from funcs import parse_tags  # noqa: E402
from relation_outers import (  # noqa: E402
    AREA_KEYS,
    feature_key,
    lost_relation_outers,
    relation_outer_ways,
)


def feature(**properties):
    return {"type": "Feature", "properties": properties, "geometry": None}


def keys(features):
    return [feature_key(item["properties"]) for item in features]


class RelationOuterTests(unittest.TestCase):
    def test_area_keys_cover_everything_the_map_selects_areas_by(self):
        ini = configparser.ConfigParser(interpolation=None)
        ini.read_string(
            "[top]\n"
            + (ROOT / "conf" / "osmconf-selected-building-closure.ini").read_text()
        )
        gdal = {
            item.split("=")[0]
            for item in ini["top"]["closed_ways_are_polygons"].split(",")
        }
        extract = yaml.safe_load((ROOT / "conf" / "conf_extract.yaml").read_text())
        pois = yaml.safe_load((ROOT / "conf" / "poi_categories.yaml").read_text())
        self.assertLessEqual(gdal, AREA_KEYS)
        self.assertLessEqual(set(extract["polygons"]["feature_types"]), AREA_KEYS)
        for category in pois["categories"]:
            for match in category.get("matchAny") or [category["match"]]:
                self.assertLessEqual(set(match), AREA_KEYS)

    def test_restores_only_what_the_output_lost(self):
        converted = [
            feature(osm_id="900", building="yes"),
            feature(osm_id="901", amenity="university", leisure="park"),
            feature(osm_id="902", other_tags='"building:part"=>"yes"'),
            feature(osm_way_id="12", building="yes"),
        ]
        candidates = [
            feature(osm_way_id="11", building="yes"),
            feature(osm_way_id="12", building="yes"),  # GDAL kept the way
            feature(osm_way_id="13", building="retail"),  # the relation is it
            feature(osm_way_id="14", building="yes"),  # so is a part relation
            feature(osm_way_id="15", leisure="park"),  # repeated by r901
            feature(osm_way_id="16", leisure="park", landuse="grass"),
            feature(osm_way_id="17", leisure="garden"),  # same key, other value
            feature(osm_way_id="18", building="yes", amenity="cafe"),
            feature(osm_way_id="19", amenity="school"),
            feature(osm_way_id="20", building="yes"),  # r999 was never emitted
        ]
        restored = lost_relation_outers(
            converted,
            candidates,
            {
                "w11": ["r901"],
                "w12": ["r901"],
                "w13": ["r900", "r901"],
                "w14": ["r902"],
                "w15": ["r901"],
                "w16": ["r901"],
                "w17": ["r901"],
                "w18": ["r900"],
                "w19": ["r900"],
                "w20": ["r999"],
            },
        )
        self.assertEqual(keys(restored.areas), ["w11", "w16", "w17", "w20"])
        self.assertEqual(keys(restored.not_building), ["w19"])
        self.assertEqual(keys(restored.poi_only), ["w18"])
        self.assertEqual(
            restored.areas[1]["properties"], {"osm_way_id": "16", "landuse": "grass"}
        )
        self.assertEqual(
            restored.poi_only[0]["properties"], {"osm_way_id": "18", "amenity": "cafe"}
        )
        self.assertEqual(candidates[5]["properties"]["leisure"], "park")

    def test_repeated_tags_leave_other_tags_intact(self):
        relation = feature(osm_id="1", other_tags='"healthcare"=>"clinic"')
        for other, expected in (
            ('"healthcare"=>"clinic","name:en"=>"A, B"', {"name:en": "A, B"}),
            ('"name:en"=>"A","healthcare"=>"clinic"', {"name:en": "A"}),
            ('"healthcare"=>"clinic"', {}),
        ):
            restored = lost_relation_outers(
                [relation],
                [feature(osm_way_id="2", amenity="clinic", other_tags=other)],
                {"w2": ["r1"]},
            )
            properties = restored.areas[0]["properties"]
            self.assertEqual(parse_tags(properties.get("other_tags")), expected)

    def test_rejects_unlisted_areas_and_invalid_lists(self):
        with self.assertRaises(ValueError):
            lost_relation_outers([], [feature(osm_way_id="3", building="yes")], {})
        for invalid in (["w1"], {"w1": []}, {"w1": ["r2", "r1"]}, {"r1": ["r2"]}):
            with self.assertRaises(ValueError):
                relation_outer_ways({"relationOuterWays": invalid})
        self.assertEqual(relation_outer_ways({}), {})

    @unittest.skipIf(shutil.which("ogr2ogr") is None, "GDAL ogr2ogr is unavailable")
    def test_real_gdal_output_keeps_every_area(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            environment = dict(os.environ)
            environment["PATH"] = os.pathsep.join(
                (str(Path(sys.executable).parent), environment.get("PATH", ""))
            )
            subprocess.run(
                ["bash", str(ROOT / "scripts" / "pbf_to_geojson.sh"),
                 "0", "0", "0.01", "0.01",
                 str(ROOT / "tests" / "fixtures" / "relation_outer_areas.osm"),
                 str(root / "features")],
                check=True,
                env=environment,
                capture_output=True,
                text=True,
            )

            def layer(name):
                return json.loads((root / f"features_{name}.geojson").read_text())[
                    "features"
                ]

            # Pins the GDAL behaviour this relies on: the outers are gone, and
            # the old-style relation r300 speaks for one of them.
            polygons = layer("polygons")
            self.assertEqual(
                sorted(keys(polygons)),
                ["r200", "r300", "r400", "r500", "r600", "r700", "w95"],
            )
            self.assertEqual(layer("lines"), [])
            old_style = polygons[keys(polygons).index("r300")]["properties"]
            self.assertEqual(old_style["building"], "yes")

            index = json.loads((root / "features_building_relations.json").read_text())
            restored = lost_relation_outers(
                polygons, layer("relation_outers"), relation_outer_ways(index)
            )
            self.assertEqual(keys(restored.areas), ["w10", "w30", "w50", "w60"])
            self.assertEqual(keys(restored.not_building), ["w90"])
            self.assertEqual(keys(restored.poi_only), ["w80"])
            grass = restored.areas[1]["properties"]
            self.assertEqual(grass["landuse"], "grass")
            self.assertNotIn("leisure", grass)
            self.assertFalse((root / "features_relation_outers.osm.pbf").exists())


if __name__ == "__main__":
    unittest.main()
