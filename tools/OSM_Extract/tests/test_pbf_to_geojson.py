import os
import subprocess
import tempfile
import unittest
from pathlib import Path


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

    def _convert_with_ogr_messages(self, root, messages):
        bin_dir = root / "bin"
        bin_dir.mkdir()
        (root / "messages").write_text(messages, encoding="utf-8")
        for name, body in (
            ("ogr2ogr", f'cat "{root / "messages"}" >&2'),
            ("python", ":"),
        ):
            tool = bin_dir / name
            tool.write_text(f"#!/bin/sh\n{body}\nexit 0\n", encoding="utf-8")
            tool.chmod(0o755)
        environment = dict(os.environ)
        environment["PATH"] = f"{bin_dir}{os.pathsep}{environment['PATH']}"
        return subprocess.run(
            ["bash", str(SCRIPT), "0", "0", "1", "1",
             str(root / "source.osm.pbf"), str(root / "features")],
            env=environment,
            capture_output=True,
            text=True,
        )

    def test_an_error_gdal_reports_as_success_fails_the_conversion(self):
        spill = "ERROR 1: Cannot copy /vsimem/osm_importer/nodes to ./osm_tmp_nodes_6_1\n"
        geometry = "ERROR 1: TopologyException: side location conflict at 1 2\n"
        for messages in (spill, geometry + spill, spill * 20000):
            with self.subTest(size=len(messages)), tempfile.TemporaryDirectory() as tmp:
                result = self._convert_with_ogr_messages(Path(tmp), messages)
                self.assertEqual(result.returncode, 1)
                self.assertIn("refusing an incomplete layer", result.stderr)
                self.assertIn("Cannot copy", result.stderr)

    def test_warnings_and_single_geometry_errors_do_not_fail_the_conversion(self):
        messages = (
            "Warning 1: something harmless\n"
            "ERROR 1: TopologyException: side location conflict at 1 2\n"
            "ERROR 1: IllegalArgumentException: Invalid number of points\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            result = self._convert_with_ogr_messages(Path(tmp), messages)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse((Path(tmp) / "features_ogr_messages.txt").exists())


if __name__ == "__main__":
    unittest.main()
