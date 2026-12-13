"""The old route writer is a durable input, including in a shallow checkout."""
from __future__ import annotations

import contextlib
import importlib.util
import io
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "check-route-archive-compatibility.py"
spec = importlib.util.spec_from_file_location("route_archive_compatibility", SCRIPT)
assert spec and spec.loader
compat = importlib.util.module_from_spec(spec)
spec.loader.exec_module(compat)


class ArchiveSourceTests(unittest.TestCase):
    def setUp(self):
        self.sha = "a" * 40
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        fixtures = Path(directory.name)
        context = patch.multiple(compat, FIXTURES=fixtures, REPO=fixtures)
        context.start()
        self.addCleanup(context.stop)
        (fixtures / "SOURCE").write_text(f"main-*.json written by {self.sha}\n")

    def test_rejects_branches_and_truncated_commits(self):
        self.assertEqual(compat.pinned_source(), self.sha)
        for ref in ["origin/main", self.sha[:12], self.sha + " branch"]:
            with self.subTest(ref=ref), self.assertRaises(ValueError):
                (compat.FIXTURES / "SOURCE").write_text(f"main-*.json written by {ref}\n")
                compat.pinned_source()

    def test_shallow_checkout_only_fetches_the_pinned_commit(self):
        missing = subprocess.CompletedProcess([], 1)
        present = subprocess.CompletedProcess([], 0, self.sha + "\n")
        with patch.object(subprocess, "run", side_effect=[missing, present, present]) as run:
            self.assertEqual(compat.resolve(self.sha, fetch_pinned=True), self.sha)
            self.assertEqual(run.call_args_list[1].args[0],
                             ["git", "fetch", "--no-tags", "--no-write-fetch-head", "--depth=1", "origin", self.sha])
        with patch.object(subprocess, "run", return_value=missing) as run, self.assertRaises(ValueError):
            compat.resolve("origin/main", fetch_pinned=True)
        self.assertEqual(run.call_count, 1)

    def test_custom_comparison_cannot_refresh_fixtures(self):
        with patch.object(compat, "resolve", return_value="b" * 40), patch.object(compat, "extract") as extract:
            for args in (["--ref", "HEAD"], ["--new-ref", "HEAD"]):
                with self.subTest(args=args), patch("sys.argv", [str(SCRIPT), "--update-fixtures", *args]), \
                        contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
                    compat.main()
                self.assertEqual(error.exception.code, 2)
            extract.assert_not_called()

    def test_refresh_requires_both_readers_and_never_rewrites_legacy_bytes(self):
        fixtures = compat.FIXTURES

        def driver(command, **kwargs):
            if command[1] == "make":
                for name in compat.ARCHIVES:
                    (Path(command[-1]) / name).write_text(command[0])
            return subprocess.CompletedProcess(command, int(command[1] == "check" and command[0] == failing_reader))

        for name in compat.ARCHIVES:
            (fixtures / ("new-" + name)).write_text("old fixture")
        with patch.object(compat, "resolve", return_value=self.sha) as resolve, \
                patch.object(compat, "extract"), patch.object(compat, "build", side_effect=["old", "new"] * 4), \
                patch.object(subprocess, "run", side_effect=driver), \
                patch("sys.argv", [str(SCRIPT), "--update-fixtures"]), contextlib.redirect_stdout(io.StringIO()):
            for baseline, failing_reader in [("mismatch", None), ("old", "old"), ("old", "new"), ("old", None)]:
                with self.subTest(legacy=baseline, failing=failing_reader):
                    for name in compat.ARCHIVES:
                        (fixtures / ("main-" + name)).write_text(baseline)
                    success = baseline == "old" and not failing_reader
                    self.assertEqual(compat.main(), 0 if success else 1)
                    resolve.assert_called_with(self.sha, fetch_pinned=False)
                    self.assertEqual(compat.pinned_source(), self.sha)
                    for name in compat.ARCHIVES:
                        self.assertEqual((fixtures / ("main-" + name)).read_text(), baseline)
                        self.assertEqual((fixtures / ("new-" + name)).read_text(), "new" if success else "old fixture")
