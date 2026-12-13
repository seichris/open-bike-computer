import importlib.util
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch


PROFILE = Path(__file__).resolve().parents[1] / "strava-compatibility"
spec = importlib.util.spec_from_file_location("strava_history", PROFILE / "history.py")
history = importlib.util.module_from_spec(spec)
spec.loader.exec_module(history)


class StravaHistoryTests(unittest.TestCase):
    def test_retired_profile_cannot_fall_through_to_standard_publication(self):
        workflow = (history.ROOT / ".github/workflows/map-platform-image.yml").read_text()
        self.assertNotIn("production-strava-compatibility", workflow)
        guard = workflow.split('case "$PROFILE" in', 1)[1].split("esac", 1)[0]
        self.assertIn("*)", guard)
        self.assertIn("exit 1", guard)
        self.assertLess(workflow.index(guard), workflow.index("docker/login-action"))

    def test_missing_history_never_uses_current_sources(self):
        with patch.object(subprocess, "check_output", side_effect=subprocess.CalledProcessError(1, "git")) as read:
            with self.assertRaises(subprocess.CalledProcessError):
                history.historical_files()
        self.assertEqual(read.call_count, 1)
        self.assertTrue(read.call_args.args[0][-1].startswith("a41c1b395a803a8f929a71daa626be379459838b:"))

    def test_overlay_drift_fails_even_with_unchanged_guard(self):
        files = {name: b"changed" for name in history.FILES}
        files[history.MANIFEST] = (PROFILE / "overlay.sha256").read_bytes()
        path = history.OVERLAY["/opt/bicino-strava/role_guard.py"]
        files[path] = (history.ROOT / path).read_bytes()
        with self.assertRaisesRegex(ValueError, "checksum"):
            history.verify(files)
