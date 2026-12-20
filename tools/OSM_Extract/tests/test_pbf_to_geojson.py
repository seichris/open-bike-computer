import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from building_pipeline import (  # noqa: E402
    merge_relation_suppressed_buildings,
    relation_outer_building_ways,
    source_object_key,
)


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "pbf_to_geojson.sh"


class PbfToGeoJSONTests(unittest.TestCase):
    def test_target_five_adds_the_projected_points_layer(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            log_path = root / "ogr2ogr.log"

            ogr2ogr = bin_dir / "ogr2ogr"
            ogr2ogr.write_text(
                '#!/bin/sh\nprintf "%s\\n" "$*" >> "$OGR2OGR_LOG"\n',
                encoding="utf-8",
            )
            ogr2ogr.chmod(0o755)
            python = bin_dir / "python"
            python.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            python.chmod(0o755)

            env = dict(os.environ)
            env["PATH"] = f"{bin_dir}{os.pathsep}{env['PATH']}"
            env["OGR2OGR_LOG"] = str(log_path)
            subprocess.run(
                [
                    "bash",
                    str(SCRIPT),
                    "103.6",
                    "1.1",
                    "104.1",
                    "1.5",
                    str(root / "source.osm.pbf"),
                    str(root / "features"),
                    "--renderer-format",
                    "5",
                ],
                check=True,
                env=env,
                capture_output=True,
                text=True,
            )

            calls = log_path.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(calls), 3)
            self.assertTrue(calls[0].endswith(" lines"))
            self.assertTrue(calls[1].endswith(" multipolygons"))
            self.assertTrue(calls[2].endswith(" points"))
            self.assertIn("features_points.geojson", calls[2])

    def test_ogr_uses_interleaved_reading_for_osm_layers(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            log_path = root / "ogr2ogr.log"

            ogr2ogr = bin_dir / "ogr2ogr"
            ogr2ogr.write_text(
                '#!/bin/sh\nprintf "%s\\n" "$*" >> "$OGR2OGR_LOG"\n',
                encoding="utf-8",
            )
            ogr2ogr.chmod(0o755)

            python = bin_dir / "python"
            python.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            python.chmod(0o755)

            env = dict(os.environ)
            env["PATH"] = f"{bin_dir}{os.pathsep}{env['PATH']}"
            env["OGR2OGR_LOG"] = str(log_path)
            subprocess.run(
                [
                    "bash",
                    str(SCRIPT),
                    "103.6",
                    "1.1",
                    "104.1",
                    "1.5",
                    str(root / "source.osm.pbf"),
                    str(root / "features"),
                ],
                check=True,
                env=env,
                capture_output=True,
                text=True,
            )

            calls = log_path.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(calls), 2)
            for call in calls:
                self.assertIn("--config OGR_INTERLEAVED_READING YES", call)
                self.assertNotIn("OSM_CONFIG_FILE", call)

    def test_selected_mode_reports_all_bounded_closure_ways(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            log_path = root / "ogr2ogr.log"

            ogr2ogr = bin_dir / "ogr2ogr"
            ogr2ogr.write_text(
                '#!/bin/sh\nprintf "%s\\n" "$*" >> "$OGR2OGR_LOG"\n',
                encoding="utf-8",
            )
            ogr2ogr.chmod(0o755)

            python = bin_dir / "python"
            python.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            python.chmod(0o755)

            env = dict(os.environ)
            env["PATH"] = f"{bin_dir}{os.pathsep}{env['PATH']}"
            env["OGR2OGR_LOG"] = str(log_path)
            subprocess.run(
                [
                    "bash",
                    str(SCRIPT),
                    "103.6",
                    "1.1",
                    "104.1",
                    "1.5",
                    str(root / "source.osm.pbf"),
                    str(root / "features"),
                    str(root / "source-index-manifest.json"),
                    str(root / "scope-plan.json"),
                    "0",
                ],
                check=True,
                env=env,
                capture_output=True,
                text=True,
            )

            calls = log_path.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(calls), 2)
            expected_config = (
                ROOT / "conf" / "osmconf-selected-building-closure.ini"
            )
            for call in calls:
                self.assertIn("--config OGR_INTERLEAVED_READING YES", call)
                self.assertIn(
                    f"--config OSM_CONFIG_FILE {expected_config}",
                    call,
                )

    def test_selected_mode_passes_verified_closure_plan_to_relation_audit(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            python_log = root / "python.log"

            ogr2ogr = bin_dir / "ogr2ogr"
            ogr2ogr.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            ogr2ogr.chmod(0o755)

            python = bin_dir / "python"
            python.write_text(
                '#!/bin/sh\nprintf "%s\\n" "$*" >> "$PYTHON_LOG"\n',
                encoding="utf-8",
            )
            python.chmod(0o755)

            env = dict(os.environ)
            env["PATH"] = f"{bin_dir}{os.pathsep}{env['PATH']}"
            env["PYTHON_LOG"] = str(python_log)
            closure_plan = root / "closure-plan.json"
            subprocess.run(
                [
                    "bash",
                    str(SCRIPT),
                    "103.6",
                    "1.1",
                    "104.1",
                    "1.5",
                    str(root / "source.osm.pbf"),
                    str(root / "features"),
                    str(root / "source-index-manifest.json"),
                    str(root / "scope-plan.json"),
                    "0",
                    str(closure_plan),
                ],
                check=True,
                env=env,
                capture_output=True,
                text=True,
            )

            self.assertIn(
                f"--closure-plan {closure_plan}",
                python_log.read_text(encoding="utf-8"),
            )

    def test_gdal_hidden_relation_outers_are_restored_without_duplicates(self):
        # Pins the GDAL behaviour the restoration relies on: closed outers of
        # assembled area relations vanish from both layers, and an old-style
        # multipolygon is emitted carrying a building from its tagged outer.
        if shutil.which("ogr2ogr") is None:
            self.skipTest("GDAL ogr2ogr is unavailable")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            prefix = root / "features"
            environment = dict(os.environ)
            environment["PATH"] = os.pathsep.join(
                (str(Path(sys.executable).parent), environment.get("PATH", ""))
            )
            subprocess.run(
                [
                    "bash",
                    str(SCRIPT),
                    "0",
                    "0",
                    "0.01",
                    "0.01",
                    str(ROOT / "tests" / "fixtures" / "relation_outer_buildings.osm"),
                    str(prefix),
                ],
                check=True,
                env=environment,
                capture_output=True,
                text=True,
            )
            polygons = json.loads((root / "features_polygons.geojson").read_text())
            lines = json.loads((root / "features_lines.geojson").read_text())
            converted = {
                source_object_key(item["properties"]): item["properties"]
                for item in polygons["features"]
            }
            self.assertEqual(set(converted), {"r200", "r300", "r400"})
            self.assertEqual(converted["r300"]["building"], "yes")
            self.assertFalse(
                {"10", "30", "41", "50"}
                & {str(item["properties"].get("osm_id")) for item in lines["features"]}
            )
            outer_relations = relation_outer_building_ways(
                json.loads((root / "features_building_relations.json").read_text())
            )
            self.assertEqual(
                outer_relations,
                {"w10": ["r200"], "w30": ["r200"], "w41": ["r300"], "w50": ["r400"]},
            )
            candidates = json.loads(
                (root / "features_relation_buildings.geojson").read_text()
            )["features"]
            merged = merge_relation_suppressed_buildings(
                polygons["features"], candidates, outer_relations
            )
            self.assertEqual(
                sorted(source_object_key(item["properties"]) for item in merged),
                ["r200", "r300", "r400", "w10", "w30", "w50"],
            )
            self.assertFalse((root / "features_relation_buildings.osm.pbf").exists())


if __name__ == "__main__":
    unittest.main()
