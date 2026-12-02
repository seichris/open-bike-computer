"""Tests for the planet builder's chain, its status command and its scripts."""

import contextlib
import datetime
import fcntl
import functools
import gzip
import hashlib
import http.server
import io
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from unittest.mock import patch

ROUTING = Path(__file__).resolve().parent
BUILDER = ROUTING / "builder"
sys.path.insert(0, str(BUILDER))

import build_graph  # noqa: E402
import builder_status  # noqa: E402
import chain_state  # noqa: E402
import elevation_cache  # noqa: E402
import prepare_sample  # noqa: E402
import qualification  # noqa: E402
import rehearse  # noqa: E402
import run_stage  # noqa: E402
import watch_serial  # noqa: E402

SHELL_SCRIPTS = sorted(BUILDER.glob("*.sh")) + sorted((BUILDER / "stages").glob("*.sh"))
GRADED_ENV = "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\n"
# Every terrain source of the list in its order, as a run with terrain must name them.
# The terrain sources a build uses: those of the list it does not hold back.
TERRAIN_IDS = ",".join(source["id"] for source in json.loads((ROUTING / "elevation-sources.json").read_text())["terrain"]
                       if "heldBack" not in source)
TERRAIN_ENV = GRADED_ENV + f"BICINO_TERRAIN={TERRAIN_IDS}\n"


def make_tile_set(directory, cells, method=None, seed=b""):
    """A finished tile set as build_elevation.py leaves it, with small tiles."""
    listing = ""
    (directory / "receipts").mkdir(parents=True)
    for cell in sorted(cells):
        payload = (cell.encode() + seed) * 512
        digest = hashlib.sha256(payload).hexdigest()
        tile = directory / cell[:3] / f"{cell}.hgt.gz"
        tile.parent.mkdir(exist_ok=True)
        tile.write_bytes(gzip.compress(payload, mtime=0))
        (directory / "receipts" / f"{cell}.json").write_text(json.dumps({"cell": cell, "hgtSha256": digest}) + "\n")
        listing += f"{cell} {digest}\n"
    (directory / "cells.txt").write_text(listing)
    manifest = {"schema": "bicino-valhalla-elevation-v1", "method": method, "cells": len(cells),
                "cellListSha256": hashlib.sha256(listing.encode()).hexdigest(), "fileBytes": 1,
                "sources": [{"id": "copernicus-test", "indexSha256": "0" * 64, "cells": len(cells)}],
                "policy": {"sha256": "1" * 64}, "runtime": {"rasterio": "1.4.4"}}
    (directory / "elevation-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    if method is None:
        (directory / "index").mkdir()
        (directory / "index" / "copernicus-test.tileList.txt").write_text("the source's own list\n")


def files_of(directory):
    return {str(path.relative_to(directory)): path.read_bytes() for path in sorted(directory.rglob("*")) if path.is_file()}


class FakeDocker:
    """The containers and networks of one Docker host; stands in for `subprocess.run`.

    Like Docker, `--filter label=KEY=VALUE` finds one only by the whole value.
    """

    def __init__(self, containers, networks=()):
        self.containers = dict(containers)
        self.networks = dict(networks)
        self.calls = []

    def __call__(self, command, **_kwargs):
        self.calls.append(command)
        found = ""
        for listing, removal, held in ((["docker", "ps", "-aq"], ["docker", "rm", "-f"], self.containers),
                                       (["docker", "network", "ls", "-q"], ["docker", "network", "rm"], self.networks)):
            if command[:len(listing) + 1] == [*listing, "--filter"]:
                key, _, value = command[-1].removeprefix("label=").partition("=")
                found = "".join(f"{name}\n" for name, labels in held.items() if labels.get(key) == value)
            elif command[:len(removal)] == removal:
                for name in command[len(removal):]:
                    del held[name]
        return subprocess.CompletedProcess(command, 0, stdout=found, stderr="")


def docker_values(calls, flag):
    """Every value a stand-in Docker's calls give for a flag."""
    words = calls.split()
    return {words[index + 1] for index, word in enumerate(words) if word == flag}


class Clock:
    def __init__(self, start=1_795_000_000):
        self.now = start

    def __call__(self):
        return self.now


class ScratchCase(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        (self.root / "builder.env").write_text(GRADED_ENV)
        self.chain = self.root / "export" / "chain"
        self.clock = Clock()

    def finish(self, *stages, state="done"):
        for stage in stages:
            chain_state.mark(self.root, stage, "running", clock=self.clock)
            self.clock.now += 60
            chain_state.mark(self.root, stage, state, exit_status=0 if state == "done" else 1, clock=self.clock)

    def states(self):
        return {entry["stage"]: entry["state"] for entry in chain_state.stage_states(self.root)}

    def hold_lock(self, stage):
        """Stand in for a live wrapper."""
        self.chain.mkdir(parents=True, exist_ok=True)
        lock = (self.chain / f"{stage}.lock").open("ab")
        fcntl.flock(lock, fcntl.LOCK_EX)
        self.addCleanup(lock.close)
        return lock

    def write_gate_summary(self, failures):
        gate = self.root / "export" / "evidence" / "gate"
        gate.mkdir(parents=True, exist_ok=True)
        (gate / "gate-summary.json").write_text(json.dumps({"table": [], "failures": failures}))


class ChainStateTests(ScratchCase):
    def test_a_marker_records_attempts_times_and_the_exit_status(self):
        started = chain_state.mark(self.root, "download", "running", clock=self.clock)
        self.assertEqual((started["attempt"], started["finishedAt"], started["exitStatus"]), (1, None, None))
        self.clock.now += 2100
        done = chain_state.mark(self.root, "download", "done", exit_status=0, clock=self.clock)
        self.assertEqual((done["state"], done["attempt"], done["seconds"], done["exitStatus"]), ("done", 1, 2100, 0))
        self.assertEqual(done["startedAt"], started["startedAt"])
        self.assertEqual(chain_state.read_marker(self.chain, "download"), done)

    def test_a_failure_keeps_the_reason_and_the_end_of_the_log(self):
        logs = self.root / "export" / "logs"
        logs.mkdir(parents=True)
        (logs / "elevation.log").write_text("".join(f"line {number}\n" for number in range(100)))
        chain_state.mark(self.root, "elevation", "running", clock=self.clock)
        failed = chain_state.mark(self.root, "elevation", "failed", exit_status=1, reason="exited 1", clock=self.clock)
        self.assertEqual(failed["logTail"][-1], "line 99")
        self.assertEqual(len(failed["logTail"]), chain_state.LOG_TAIL_LINES)
        again = chain_state.mark(self.root, "elevation", "running", clock=self.clock)
        self.assertEqual((again["attempt"], again["reason"]), (2, None))
        self.assertNotIn("logTail", again)

    def test_a_failed_stage_blocks_only_what_needs_it(self):
        self.finish("images", "download", "inputs", "build-ungraded")
        self.finish("elevation", state="failed")
        states = self.states()
        self.assertEqual(states["elevation"], "failed")
        self.assertEqual({states[stage] for stage in ("build-graded", "qualify-graded", "gate")}, {"blocked"})
        self.assertEqual(states["qualify-ungraded"], "waiting")
        status, _ = chain_state.chain_status(self.root, self.clock)
        self.assertEqual(status["state"], "failed")
        blocked = next(entry for entry in status["stages"] if entry["stage"] == "gate")
        self.assertEqual(blocked["blockedBy"], ["qualify-graded"])

    def test_running_needs_a_live_wrapper(self):
        chain_state.mark(self.root, "download", "running", clock=self.clock)
        self.assertEqual(self.states()["download"], "interrupted")
        status, _ = chain_state.chain_status(self.root, self.clock)
        self.assertEqual(status["state"], "failed")
        self.hold_lock("download")
        self.assertEqual(self.states()["download"], "running")
        self.assertEqual(chain_state.chain_status(self.root, self.clock)[0]["state"], "running")

    def test_a_chain_nobody_drives_is_stalled_not_running(self):
        self.assertEqual(chain_state.chain_status(self.root, self.clock)[0]["state"], "not-started")
        self.finish("images", "download")
        # systemd starts the next stage within a moment.
        self.clock.now += chain_state.STALL_SECONDS - 1
        self.assertEqual(chain_state.chain_status(self.root, self.clock)[0]["state"], "running")
        self.clock.now += 2
        self.assertEqual(chain_state.chain_status(self.root, self.clock)[0]["state"], "stalled")

    def test_a_complete_chain_reports_the_gate(self):
        self.finish(*chain_state.STAGES)
        status, summary = chain_state.chain_status(self.root, self.clock)
        # A gate stage that left no summary is never a pass.
        self.assertEqual((status["state"], status["verdict"]), ("complete", "missed"))
        self.write_gate_summary({"opened-400": [], "ungraded": []})
        self.assertEqual(chain_state.chain_status(self.root, self.clock)[0]["verdict"], "met")
        self.write_gate_summary({"opened-400": ["a flat leg is +28.2% longer"]})
        status, summary = chain_state.chain_status(self.root, self.clock)
        self.assertEqual(status["verdict"], "missed")
        self.assertEqual(summary["failures"]["opened-400"], ["a flat leg is +28.2% longer"])
        self.assertIsNotNone(status["finishedAt"])

    def test_an_ungraded_run_completes_without_a_gate(self):
        self.finish("images", "download", "inputs", "build-ungraded", "qualify-ungraded")
        for stage in run_stage.GRADED_ONLY:
            chain_state.mark(self.root, stage, "skipped", note="no opening radius", clock=self.clock)
        status, _ = chain_state.chain_status(self.root, self.clock)
        self.assertEqual((status["state"], status["verdict"]), ("complete", "not-run"))

    def test_the_result_holds_manifests_and_links_the_archives(self):
        self.finish(*chain_state.STAGES)
        self.write_gate_summary({"opened-400": []})
        for label in ("ungraded", "graded"):
            build = self.root / "build" / f"planet-{label}"
            build.mkdir(parents=True)
            (build / "manifest.json").write_text(json.dumps({"archive": {"sha256": label}}))
            (build / "valhalla_tiles.tar").write_bytes(label.encode())
        (self.root / "elevation").mkdir()
        (self.root / "elevation" / "elevation-manifest.json").write_text('{"cells": 26475}')
        (self.root / "elevation" / "cells.txt").write_text("N52E013 abc\n")
        result = chain_state.write_result(self.root, final=True, clock=self.clock)
        export = self.root / "export"
        self.assertEqual(json.loads((export / "result.json").read_text()), result)
        self.assertEqual((result["schema"], result["state"], result["verdict"], result["final"]),
                         (chain_state.SCHEMA, "complete", "met", True))
        self.assertEqual(result["archives"]["graded"], {"archive": {"sha256": "graded"}})
        self.assertEqual(result["elevation"]["opened"], {"cells": 26475})
        self.assertEqual(result["run"]["openingRadiusMetres"], "400")
        self.assertTrue((export / "graded" / "valhalla_tiles.tar").samefile(
            self.root / "build" / "planet-graded" / "valhalla_tiles.tar"))
        self.assertEqual((export / "evidence" / "elevation-opened" / "cells.txt").read_text(), "N52E013 abc\n")
        # A second collection keeps the links.
        chain_state.write_result(self.root, final=True, clock=self.clock)
        self.assertEqual((export / "ungraded" / "valhalla_tiles.tar").stat().st_nlink, 2)

    def test_the_terrain_scan_reports_once_done_and_a_failed_scan_keeps_the_gates_verdict(self):
        (self.root / "builder.env").write_text(TERRAIN_ENV)
        scan = self.root / "export" / "evidence" / "terrain-scan"
        scan.mkdir(parents=True)
        (scan / "terrain-report.json").write_text('{"headline": "3 artifact candidates; 1 public-road way with a false step"}')
        self.finish(*[stage for stage in chain_state.STAGES if stage != "terrain-scan"])
        self.write_gate_summary({"opened-400": []})
        # A report left by an earlier run is not this run's.
        chain_state.mark(self.root, "terrain-scan", "running", clock=self.clock)
        self.hold_lock("terrain-scan")
        status, _ = chain_state.chain_status(self.root, self.clock)
        self.assertEqual((status["state"], status["verdict"], status["terrainScan"]), ("running", None, None))
        self.clock.now += 60
        chain_state.mark(self.root, "terrain-scan", "failed", exit_status=1, clock=self.clock)
        status, _ = chain_state.chain_status(self.root, self.clock)
        # The gate does not wait for the scan, so its answer stands.
        self.assertEqual((status["state"], status["verdict"], status["terrainScan"]), ("failed", "met", None))
        self.assertTrue(chain_state.describe(status).startswith("chain: failed, gate met"))
        chain_state.mark(self.root, "terrain-scan", "running", clock=self.clock)
        chain_state.mark(self.root, "terrain-scan", "done", exit_status=0, clock=self.clock)
        status, _ = chain_state.chain_status(self.root, self.clock)
        self.assertEqual((status["state"], status["verdict"]), ("complete", "met"))
        self.assertEqual(status["terrainScan"]["headline"], "3 artifact candidates; 1 public-road way with a false step")
        self.assertIn("  terrain scan: 3 artifact candidates; 1 public-road way with a false step", chain_state.describe(status))
        # A gate that failed is no verdict, whatever else failed.
        chain_state.mark(self.root, "gate", "running", clock=self.clock)
        chain_state.mark(self.root, "gate", "failed", exit_status=1, clock=self.clock)
        self.assertIsNone(chain_state.chain_status(self.root, self.clock)[0]["verdict"])

    def test_the_text_names_the_failure(self):
        self.finish("images", "download")
        self.finish("elevation", state="failed")
        text = chain_state.describe(chain_state.chain_status(self.root, self.clock)[0])
        self.assertTrue(text.startswith("chain: failed"), text)
        self.assertRegex(text, r"elevation\s+failed\s+\S+, 60 s, exit 1")
        self.assertRegex(text, r"build-graded\s+blocked\s+needs elevation")

    def test_a_marker_records_the_settings_its_stage_depends_on(self):
        (self.root / "builder.env").write_text(GRADED_ENV + "BICINO_TOOLS_COMMIT=abc123\nBICINO_UNGRADED_THREADS=8\n")
        self.finish("images", "download", "elevation", "build-graded")
        markers = {stage: chain_state.read_marker(self.chain, stage) for stage in ("download", "elevation", "build-graded")}
        self.assertEqual(markers["download"]["settings"], {"BICINO_PLANET_DATE": "261116", "BICINO_SAMPLE_CITY": "",
                                                           "BICINO_SAMPLE_REGION_URL": ""})
        # A terrain source changes the tagging rules of both graphs, so the ungraded build depends on it too.
        self.assertEqual(chain_state.stage_settings("build-ungraded", {}),
                         {**dict.fromkeys(markers["download"]["settings"], ""), "BICINO_TERRAIN": ""})
        self.assertEqual(markers["elevation"]["settings"], {"BICINO_MAP_PLATFORM_IMAGE": "", "BICINO_OPENING_RADIUS": "400",
                                                            "BICINO_TERRAIN": "", "BICINO_SAMPLE_CITY": ""})
        # A graph build depends on everything the stages it needs depend on.
        self.assertEqual(set(markers["build-graded"]["settings"]),
                         set(markers["download"]["settings"]) | set(markers["elevation"]["settings"]))
        self.assertEqual({marker["toolsCommit"] for marker in markers.values()}, {"abc123"})

    def test_a_terrain_source_makes_both_graph_builds_and_the_elevation_stale(self):
        self.finish("images", "download", "inputs", "elevation", "build-ungraded", "build-graded")
        (self.root / "builder.env").write_text(GRADED_ENV + "BICINO_TERRAIN=usgs-3dep-13\n")
        states = self.states()
        self.assertEqual({states[stage] for stage in ("elevation", "build-ungraded", "build-graded")}, {"stale"})
        self.assertEqual({states[stage] for stage in ("images", "download", "inputs")}, {"done"})
        status = chain_state.chain_status(self.root, self.clock)[0]
        self.assertEqual(status["run"]["terrainSource"], "usgs-3dep-13")
        stale = next(entry for entry in status["stages"] if entry["stage"] == "build-ungraded")
        self.assertEqual(stale["reason"], "done under other settings: BICINO_TERRAIN was '', is now 'usgs-3dep-13'")

    def test_a_hybrid_run_records_every_tile_set(self):
        (self.root / "builder.env").write_text(GRADED_ENV + "BICINO_TERRAIN=usgs-3dep-13\n")
        self.finish(*chain_state.STAGES)
        self.write_gate_summary({"usgs-3dep-13-over-opened-400": []})
        sets = {"elevation-raw": "elevation-manifest.json", "elevation-opened": "elevation-manifest.json",
                "elevation-terrain": "terrain-manifest.json", "elevation": "elevation-manifest.json"}
        for directory, manifest in sets.items():
            (self.root / directory).mkdir()
            (self.root / directory / manifest).write_text(json.dumps({"set": directory}))
            (self.root / directory / "cells.txt").write_text(f"{directory}\n")
        result = chain_state.write_result(self.root, final=True, clock=self.clock)
        self.assertEqual(result["elevation"], {"raw": {"set": "elevation-raw"}, "opened": {"set": "elevation-opened"},
                                               "terrain": {"set": "elevation-terrain"}, "hybrid": {"set": "elevation"}})
        evidence = self.root / "export" / "evidence"
        self.assertEqual({kind: (evidence / f"elevation-{kind}" / "cells.txt").read_text().strip()
                          for kind in ("raw", "opened", "terrain", "hybrid")},
                         {"raw": "elevation-raw", "opened": "elevation-opened", "terrain": "elevation-terrain",
                          "hybrid": "elevation"})
        self.assertEqual(json.loads((evidence / "elevation-terrain" / "terrain-manifest.json").read_text()),
                         {"set": "elevation-terrain"})
        # The next run on this scratch has no terrain source. The earlier run's directories are still
        # there, but `elevation/` now holds the opened tiles its graph is graded with, and nothing else counts.
        (self.root / "builder.env").write_text(GRADED_ENV)
        (self.root / "elevation" / "elevation-manifest.json").write_text('{"set": "opened again"}')
        for marker in self.chain.glob("*.json"):
            marker.unlink()
        self.finish(*chain_state.STAGES)
        result = chain_state.write_result(self.root, final=True, clock=self.clock)
        self.assertEqual(result["elevation"], {"raw": {"set": "elevation-raw"}, "opened": {"set": "opened again"}})
        self.assertEqual(sorted(path.name for path in evidence.glob("elevation-*")), ["elevation-opened", "elevation-raw"])
        self.assertEqual(json.loads((evidence / "elevation-opened" / "elevation-manifest.json").read_text()),
                         {"set": "opened again"})

    def test_work_done_under_other_settings_is_stale_not_reused(self):
        self.finish("images", "download", "inputs", "elevation", "build-ungraded", "build-graded")
        (self.root / "builder.env").write_text("BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=300\n")
        states = self.states()
        # The download and the ungraded build do not depend on the radius.
        self.assertEqual((states["download"], states["build-ungraded"], states["inputs"]), ("done", "done", "done"))
        self.assertEqual((states["elevation"], states["build-graded"]), ("stale", "stale"))
        self.assertEqual((states["qualify-ungraded"], states["qualify-graded"], states["gate"]), ("waiting", "blocked", "blocked"))
        status, _ = chain_state.chain_status(self.root, self.clock)
        self.assertEqual(status["state"], "failed")
        stale = next(entry for entry in status["stages"] if entry["stage"] == "elevation")
        self.assertEqual(stale["reason"], "done under other settings: BICINO_OPENING_RADIUS was '400', is now '300'")
        self.assertRegex(chain_state.describe(status), r"elevation\s+stale\s+done under other settings")
        # The settings it ran under are still in its marker, and restoring them restores it.
        self.assertEqual(chain_state.read_marker(self.chain, "elevation")["settings"]["BICINO_OPENING_RADIUS"], "400")
        (self.root / "builder.env").write_text(GRADED_ENV)
        self.assertEqual(self.states()["elevation"], "done")
        # Another planet snapshot keeps what does not read the planet.
        (self.root / "builder.env").write_text("BICINO_PLANET_DATE=261123\nBICINO_OPENING_RADIUS=400\n")
        self.assertEqual([stage for stage, state in self.states().items() if state == "done"], ["images", "inputs", "elevation"])
        # Another map-platform image keeps the download and the graph it did not touch.
        (self.root / "builder.env").write_text(GRADED_ENV + "BICINO_MAP_PLATFORM_IMAGE=ghcr.io/x@sha256:1\n")
        self.assertEqual([stage for stage, state in self.states().items() if state == "done"], ["download", "build-ungraded"])
        self.assertEqual({self.states()[stage] for stage in ("images", "inputs", "elevation", "build-graded")}, {"stale"})

    def test_newer_tools_keep_finished_work_and_the_result_says_so(self):
        (self.root / "builder.env").write_text(GRADED_ENV + "BICINO_TOOLS_COMMIT=" + "a" * 40 + "\n")
        self.finish("images", "download")
        (self.root / "builder.env").write_text(GRADED_ENV + "BICINO_TOOLS_COMMIT=" + "b" * 40 + "\n")
        self.finish("elevation")
        self.assertEqual({self.states()[stage] for stage in ("images", "download", "elevation")}, {"done"})
        status, _ = chain_state.chain_status(self.root, self.clock)
        commits = {entry["stage"]: entry.get("toolsCommit") for entry in status["stages"]}
        self.assertEqual((commits["download"], commits["elevation"], status["run"]["toolsCommit"]),
                         ("a" * 40, "b" * 40, "b" * 40))
        self.assertIn("NOTE: the stages ran with different tools: aaaaaaaaaaaa (images, download); bbbbbbbbbbbb (elevation)",
                      chain_state.describe(status))

    def test_the_status_says_what_was_restored_and_a_record_makes_no_work_stale(self):
        self.finish("images", "download", "inputs", "elevation", "build-ungraded", "build-graded")
        record = "elevation-cache-2026-11-26.json"
        report = self.root / "export" / "evidence" / "elevation-cache.json"
        chain_state.write_json(report, {"record": record, "sets": {
            "raw": {"restored": True, "seconds": 412, "tilesAsRecorded": True},
            "opened-400": {"restored": False, "kept": True, "reason": "may not read N0.tar (HTTP 403)"},
            "opened-200": {"restored": False, "kept": False, "reason": "holds no set"}}})
        # Without the setting, the report is an earlier run's.
        self.assertIsNone(chain_state.chain_status(self.root, self.clock)[0]["elevationRestore"])
        (self.root / "builder.env").write_text(GRADED_ENV + f"BICINO_ELEVATION_CACHE={record}\n")
        status, _ = chain_state.chain_status(self.root, self.clock)
        # The tiles are the same tiles however they arrived: the finished stages stand.
        self.assertEqual(self.states()["elevation"], "done")
        self.assertEqual(self.states()["build-graded"], "done")
        self.assertEqual(status["run"]["elevationCache"], record)
        self.assertEqual(status["elevationRestore"]["sets"]["raw"]["seconds"], 412)
        self.assertIn(f"  kept tiles of {record}: raw restored in 412 s; opened-400 NOT restored and built instead "
                      "(may not read N0.tar (HTTP 403)); opened-200 not kept, built", chain_state.describe(status))
        self.assertEqual(chain_state.build_result(self.root, clock=self.clock)["elevationRestore"]["record"], record)
        (self.root / "builder.env").write_text(GRADED_ENV + "BICINO_ELEVATION_CACHE=elevation-cache-2027-01-01.json\n")
        self.assertIsNone(chain_state.chain_status(self.root, self.clock)[0]["elevationRestore"])

    def test_a_marker_without_settings_is_never_trusted(self):
        self.finish("download")
        marker = json.loads((self.chain / "download.json").read_text())
        del marker["settings"]
        (self.chain / "download.json").write_text(json.dumps(marker))
        self.assertEqual(self.states()["download"], "stale")

    def test_a_samples_record_goes_into_the_evidence(self):
        (self.root / "input" / "sample").mkdir(parents=True)
        (self.root / "input" / "sample" / "sample.json").write_text('{"asOf": {"planetDate": "261116"}}')
        chain_state.collect_evidence(self.root)
        kept = self.root / "export" / "evidence" / "input" / "sample.json"
        self.assertEqual(json.loads(kept.read_text()), {"asOf": {"planetDate": "261116"}})

    def test_a_sample_run_is_marked_as_one(self):
        (self.root / "builder.env").write_text("BICINO_SAMPLE_CITY=New York\nBICINO_OPENING_RADIUS=200\n")
        status, _ = chain_state.chain_status(self.root, self.clock)
        self.assertEqual((status["sample"], status["run"]["sampleCity"]), (True, "New York"))
        self.assertIn("SAMPLE REHEARSAL", chain_state.describe(status))


class RunStageTests(ScratchCase):
    def setUp(self):
        super().setUp()
        self.stages = self.root / "stub-stages"
        self.stages.mkdir()
        self.ran = self.root / "ran.txt"
        self.script("exit 0")

    def script(self, body, names=("images.sh", "download.sh", "inputs.sh", "elevation.sh", "build.sh", "qualify.sh", "gate.sh")):
        for name in names:
            path = self.stages / name
            path.write_text(f'#!/bin/bash\necho "$BICINO_STAGE $*" >> "{self.ran}"\necho "output of $BICINO_STAGE"\n{body}\n')
            path.chmod(0o755)

    def run_stage(self, stage):
        self.said = io.StringIO()
        with patch.object(run_stage.shutil, "which", return_value=None), \
                contextlib.redirect_stdout(self.said), contextlib.redirect_stderr(self.said):
            return run_stage.run(self.root, stage, self.stages)

    def ran_stages(self):
        return self.ran.read_text().splitlines() if self.ran.exists() else []

    def test_a_stage_is_logged_marked_done_and_never_run_twice(self):
        self.assertEqual(self.run_stage("download"), 0)
        marker = chain_state.read_marker(self.chain, "download")
        self.assertEqual((marker["state"], marker["exitStatus"], marker["attempt"]), ("done", 0, 1))
        log = (self.root / "export" / "logs" / "download.log").read_text()
        self.assertIn("output of download", log)
        self.assertRegex(log, r"== download end=\S+ exit=0")
        # A restarted unit finds the marker and leaves the finished work alone.
        self.assertEqual(self.run_stage("download"), 0)
        self.assertEqual(self.ran_stages(), ["download "])
        self.assertEqual(json.loads((self.root / "export" / "result.json").read_text())["state"], "running")

    def test_a_failure_is_marked_with_its_status_and_can_be_retried(self):
        self.script("echo broken >&2; exit 3", names=("download.sh",))
        self.assertEqual(self.run_stage("download"), 3)
        marker = chain_state.read_marker(self.chain, "download")
        self.assertEqual((marker["state"], marker["exitStatus"]), ("failed", 3))
        self.assertIn("status 3", marker["reason"])
        self.assertIn("broken", marker["logTail"])
        self.script("exit 0", names=("download.sh",))
        self.assertEqual(self.run_stage("download"), 0)
        self.assertEqual(chain_state.read_marker(self.chain, "download")["attempt"], 2)

    def test_a_stage_does_not_start_before_what_it_needs(self):
        self.assertEqual(self.run_stage("build-graded"), run_stage.BLOCKED)
        self.assertIsNone(chain_state.read_marker(self.chain, "build-graded"))
        self.assertEqual(self.ran_stages(), [])
        self.finish("images", "download")
        self.finish("elevation", state="failed")
        self.assertEqual(self.run_stage("build-graded"), run_stage.BLOCKED)
        self.assertIn("build-graded: not started, it needs elevation (failed)", self.said.getvalue())
        self.assertEqual(self.states()["build-graded"], "blocked")
        self.assertEqual(self.run_stage("build-ungraded"), 0)
        self.assertEqual(self.ran_stages(), ["build-ungraded ungraded"])

    def test_graded_stages_are_skipped_without_an_opening_radius(self):
        (self.root / "builder.env").write_text("BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=\n")
        for stage in run_stage.GRADED_ONLY:
            self.assertEqual(self.run_stage(stage), 0)
            self.assertEqual(chain_state.read_marker(self.chain, stage)["state"], "skipped")
        self.assertEqual(self.ran_stages(), [])
        self.assertIsNone(run_stage.skip_reason("build-ungraded", {}))
        self.assertIsNone(run_stage.skip_reason("inputs", {"BICINO_OPENING_RADIUS": "400"}))
        self.assertIn("sample", run_stage.skip_reason("inputs", {"BICINO_SAMPLE_CITY": "Berlin"}))

    def test_the_terrain_scan_is_skipped_without_a_terrain_source(self):
        self.script("exit 0", names=("terrain-scan.sh",))
        self.finish("images", "download", "elevation", "build-graded")
        self.assertEqual(self.run_stage("terrain-scan"), 0)
        marker = chain_state.read_marker(self.chain, "terrain-scan")
        self.assertEqual(marker["state"], "skipped")
        self.assertIn("no terrain source", marker["note"])
        self.assertEqual(self.ran_stages(), [])
        self.assertIsNone(run_stage.skip_reason("terrain-scan", {"BICINO_OPENING_RADIUS": "400",
                                                                 "BICINO_TERRAIN": TERRAIN_IDS}))

    def test_the_crossings_are_skipped_without_a_terrain_source(self):
        self.script("exit 0", names=("crossings.sh",))
        self.finish("images", "download", "elevation")
        self.assertEqual(self.run_stage("crossings"), 0)
        marker = chain_state.read_marker(self.chain, "crossings")
        self.assertEqual(marker["state"], "skipped")
        self.assertIn("no terrain source", marker["note"])
        self.assertEqual(self.ran_stages(), [])
        # A skipped stage is finished: the graded build of a run without terrain does not wait for it.
        self.assertIn("crossings", chain_state.STAGES["build-graded"])
        self.assertIsNone(run_stage.skip_reason("crossings", {"BICINO_OPENING_RADIUS": "400",
                                                              "BICINO_TERRAIN": TERRAIN_IDS}))

    def test_stale_work_is_neither_reused_nor_run_over(self):
        self.finish("images", "download")
        self.assertEqual(self.run_stage("elevation"), 0)
        (self.root / "builder.env").write_text("BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=300\n")
        self.assertEqual(self.run_stage("elevation"), run_stage.STALE)
        self.assertIn("BICINO_OPENING_RADIUS was '400', is now '300'", self.said.getvalue())
        self.assertIn("delete", self.said.getvalue())
        # The script did not run again, and the marker still tells what the tiles are.
        self.assertEqual(self.ran_stages(), ["elevation "])
        marker = chain_state.read_marker(self.chain, "elevation")
        self.assertEqual((marker["state"], marker["settings"]["BICINO_OPENING_RADIUS"]), ("done", "400"))
        self.assertEqual(self.run_stage("build-graded"), run_stage.BLOCKED)
        # With its marker deleted the stage runs under the new settings.
        (self.chain / "elevation.json").unlink()
        self.assertEqual(self.run_stage("elevation"), 0)
        self.assertEqual(chain_state.read_marker(self.chain, "elevation")["settings"]["BICINO_OPENING_RADIUS"], "300")

    def test_a_stage_skipped_under_other_settings_runs_when_they_ask_for_it(self):
        self.finish("images", "download")
        (self.root / "builder.env").write_text("BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=\n")
        self.assertEqual(self.run_stage("elevation"), 0)
        self.assertEqual(chain_state.read_marker(self.chain, "elevation")["state"], "skipped")
        (self.root / "builder.env").write_text(GRADED_ENV)
        self.assertEqual(self.states()["elevation"], "stale")
        self.assertEqual(self.run_stage("elevation"), 0)
        self.assertEqual((chain_state.read_marker(self.chain, "elevation")["state"], self.ran_stages()), ("done", ["elevation "]))

    def test_a_second_wrapper_for_a_running_stage_refuses(self):
        self.hold_lock("download")
        with patch.object(run_stage, "LOCK_WAIT_SECONDS", 0.3):
            self.assertEqual(run_stage.take_lock(self.chain / "download.lock", 0.3), None)
            self.assertEqual(self.run_stage("download"), run_stage.ALREADY_RUNNING)
        self.assertEqual(self.ran_stages(), [])

    def test_the_stage_does_not_inherit_the_wrappers_lock(self):
        self.script(f'sleep 30 &\necho $! > "{self.root}/orphan.pid"\nexit 0', names=("download.sh",))
        self.assertEqual(self.run_stage("download"), 0)
        self.addCleanup(lambda: os.kill(int((self.root / "orphan.pid").read_text()), signal.SIGKILL))
        # The orphan is alive, yet nothing holds the lock that means "running".
        self.assertFalse(chain_state.lock_is_held(self.chain, "download"))

    def test_a_stopped_stage_is_recorded_as_stopped(self):
        self.script("sleep 30", names=("download.sh",))
        timer = threading.Timer(0.5, os.kill, (os.getpid(), signal.SIGTERM))
        timer.start()
        self.addCleanup(timer.cancel)
        self.assertEqual(self.run_stage("download"), 128 + signal.SIGTERM)
        marker = chain_state.read_marker(self.chain, "download")
        self.assertEqual((marker["state"], marker["reason"]), ("failed", "stopped by SIGTERM"))

    def test_finalize_records_a_wrapper_that_was_killed(self):
        chain_state.mark(self.root, "elevation", "running", clock=self.clock)
        with patch.object(run_stage.shutil, "which", return_value=None):
            run_stage.finalize(self.root, "elevation",
                               {"SERVICE_RESULT": "timeout", "EXIT_CODE": "killed", "EXIT_STATUS": "KILL"})
        marker = chain_state.read_marker(self.chain, "elevation")
        self.assertEqual((marker["state"], marker["exitStatus"]), ("failed", None))
        self.assertEqual(marker["reason"], "systemd ended the stage: timeout (killed KILL)")
        # A stage that recorded its own result is left as it is.
        self.finish("download")
        with patch.object(run_stage.shutil, "which", return_value=None):
            run_stage.finalize(self.root, "download", {"SERVICE_RESULT": "success"})
        self.assertEqual(chain_state.read_marker(self.chain, "download")["state"], "done")

    def test_finalize_leaves_a_stage_alone_while_its_wrapper_lives(self):
        # systemd runs ExecStopPost after every stop of the unit, also after a wrapper that only
        # found the stage running under another wrapper and left with status 75.
        chain_state.mark(self.root, "gate", "running", clock=self.clock)
        lock = self.hold_lock("gate")
        mine = {"bicino.stage": f"gate@{self.root}"}
        docker = FakeDocker({"service": mine}, {"network": mine})
        said = io.StringIO()
        with patch.object(run_stage.shutil, "which", return_value="/usr/bin/docker"), \
                patch.object(run_stage.subprocess, "run", docker), patch.object(run_stage, "LOCK_WAIT_SECONDS", 0.3), \
                contextlib.redirect_stdout(said):
            left = run_stage.finalize(self.root, "gate",
                                      {"SERVICE_RESULT": "exit-code", "EXIT_CODE": "exited", "EXIT_STATUS": "75"})
            self.assertEqual((left, docker.calls), (0, []))
            self.assertEqual((docker.containers, docker.networks), ({"service": mine}, {"network": mine}))
            self.assertEqual(chain_state.read_marker(self.chain, "gate")["state"], "running")
            self.assertIn("gate is running under another wrapper", said.getvalue())
            # Once that wrapper is gone and left no result, the same call removes what it started and records the stage.
            lock.close()
            run_stage.finalize(self.root, "gate", {"SERVICE_RESULT": "timeout", "EXIT_CODE": "killed", "EXIT_STATUS": "KILL"})
        self.assertEqual((docker.containers, docker.networks), ({}, {}))
        marker = chain_state.read_marker(self.chain, "gate")
        self.assertEqual((marker["state"], marker["reason"]), ("failed", "systemd ended the stage: timeout (killed KILL)"))
        # The lock is free again for the next attempt.
        self.assertFalse(chain_state.lock_is_held(self.chain, "gate"))

    def test_leftover_containers_are_removed_by_their_label(self):
        # Another run on the same Docker host, in a directory whose path begins with this run's.
        other = Path(f"{self.root}-2")
        theirs = {"their-gate": {"bicino.stage": f"gate@{other}"},
                  "their-elevation": {"bicino.stage": f"elevation@{other}"},
                  "their-build": {"bicino.work": f"{other}/build/planet-graded"},
                  # A checkout from before the label named the scratch root started this one: whose is it?
                  "unnamed-gate": {"bicino.stage": "gate"}}
        their_networks = {"their-gate-network": {"bicino.stage": f"gate@{other}"}, "bridge": {}}
        docker = FakeDocker({"gate-1": {"bicino.stage": f"gate@{self.root}"},
                             "gate-2": {"bicino.stage": f"gate@{self.root}"},
                             "elevation": {"bicino.stage": f"elevation@{self.root}"},
                             "build": {"bicino.work": f"{self.root}/build/planet-graded"}, **theirs},
                            {"gate-network": {"bicino.stage": f"gate@{self.root}"}, **their_networks})
        mine = f"label=bicino.stage=gate@{self.root}"
        with patch.object(run_stage.shutil, "which", return_value="/usr/bin/docker"), \
                patch.object(run_stage.subprocess, "run", docker), (self.root / "log").open("w") as log:
            run_stage.remove_leftovers(self.root, "gate", log)
            # The containers first: Docker keeps a network that a container is still on.
            self.assertEqual(docker.calls, [["docker", "ps", "-aq", "--filter", mine],
                                            ["docker", "rm", "-f", "gate-1", "gate-2"],
                                            ["docker", "network", "ls", "-q", "--filter", mine],
                                            ["docker", "network", "rm", "gate-network"]])
            self.assertEqual(sorted(docker.containers), sorted(["elevation", "build", *theirs]))
            self.assertEqual(docker.networks, their_networks)
            # A killed graph build leaves build_graph.py's container, labelled with its work directory.
            del docker.calls[:]
            run_stage.remove_leftovers(self.root, "build-graded", log)
            self.assertEqual([call[-1] for call in docker.calls[:2]],
                             [f"label=bicino.stage=build-graded@{self.root}",
                              f"label=bicino.work={self.root}/build/planet-graded"])
            self.assertEqual(docker.calls[2], ["docker", "rm", "-f", "build"])
            self.assertEqual([call[:3] for call in docker.calls[3:]], [["docker", "network", "ls"]] * 2)
            # What systemd runs after it had to end a stage finds that stage's container, and only it.
            chain_state.mark(self.root, "elevation", "running", clock=self.clock)
            run_stage.finalize(self.root, "elevation", {"SERVICE_RESULT": "timeout", "EXIT_CODE": "killed", "EXIT_STATUS": "KILL"})
        self.assertEqual(chain_state.read_marker(self.chain, "elevation")["state"], "failed")
        self.assertEqual((docker.containers, docker.networks), (theirs, their_networks))

    def test_two_scratch_roots_never_share_a_label(self):
        roots = (Path("/srv/bicino-routing-scratch"), Path("/srv/bicino-routing-scratch-2"), self.root)
        labels = [set(run_stage.container_labels(root, stage)) for root in roots for stage in run_stage.SCRIPTS]
        self.assertEqual(sum(map(len, labels)), len(set().union(*labels)))
        self.assertEqual(run_stage.container_labels(roots[0], "build-graded"),
                         ["bicino.stage=build-graded@/srv/bicino-routing-scratch",
                          "bicino.work=/srv/bicino-routing-scratch/build/planet-graded"])


class UnitFileTests(unittest.TestCase):
    UNITS = rehearse.load_units(BUILDER / "units")
    RUN = "/usr/bin/python3 /srv/bicino-routing-scratch/tools/repo/map-platform/routing/builder/"

    def test_every_stage_has_a_unit_that_follows_what_it_needs(self):
        stage_units = {name for name in self.UNITS if name not in (rehearse.RESULT, rehearse.SAMPLER)}
        self.assertEqual(stage_units, {f"bicino-planet-{stage}.service" for stage in chain_state.STAGES})
        for stage, needs in chain_state.STAGES.items():
            unit = self.UNITS[f"bicino-planet-{stage}.service"]
            needed = [f"bicino-planet-{need}.service" for need in needs]
            for key in ("Wants", "After"):
                ours = [name for name in unit[key][0].split() if name.startswith("bicino-planet-")]
                self.assertEqual(ours, needed, f"{stage} {key}")
            # Requires= would stop a running stage when a unit it needs is restarted.
            self.assertNotIn("Requires", unit, stage)
            self.assertEqual(unit["ExecStart"], [f"{self.RUN}run_stage.py {stage}"])
            self.assertEqual(unit["ExecStopPost"], [f"{self.RUN}run_stage.py --finalize {stage}"])
            self.assertEqual((unit["Type"], unit["RemainAfterExit"], unit["User"]), (["oneshot"], ["yes"], ["bicino"]))
            self.assertEqual(unit["EnvironmentFile"], ["/srv/bicino-routing-scratch/builder.env"])
            self.assertRegex(unit["TimeoutStartSec"][0], r"^[0-9]+(min|h)$")

    def test_the_result_unit_runs_after_every_stage_whatever_happened(self):
        unit = self.UNITS[rehearse.RESULT]
        stages = [f"bicino-planet-{stage}.service" for stage in chain_state.STAGES]
        self.assertEqual(unit["After"][0].split(), stages)
        self.assertEqual(unit["Wants"][0].split(), [rehearse.SAMPLER, *stages])
        self.assertNotIn("Requires", unit)
        self.assertEqual(unit["ExecStart"], [f"{self.RUN}chain_state.py result --final"])
        order = rehearse.ordered(self.UNITS)
        self.assertEqual(order[-1], rehearse.RESULT)
        # The rehearsal runs a stage ahead of those it does not wait for, so a
        # stage that reads the download's output without waiting for it fails there.
        self.assertLess(order.index("bicino-planet-elevation.service"), order.index("bicino-planet-download.service"))
        for stage, needs in chain_state.STAGES.items():
            for need in needs:
                self.assertLess(order.index(f"bicino-planet-{need}.service"), order.index(f"bicino-planet-{stage}.service"))

    def test_every_stage_has_an_executable_script(self):
        self.assertEqual(set(run_stage.SCRIPTS), set(chain_state.STAGES))
        for script, *_ in run_stage.SCRIPTS.values():
            self.assertTrue(os.access(BUILDER / "stages" / script, os.X_OK), script)
        for stage in run_stage.GRADED_ONLY:
            self.assertIn(stage, chain_state.STAGES)


class ChainRehearsalTests(unittest.TestCase):
    """The checked-in units, run in order as systemd would, over stub stages."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.builder = self.root / "tools" / "repo" / "map-platform" / "routing" / "builder"
        (self.builder / "stages").mkdir(parents=True)
        for name in ("chain_state.py", "run_stage.py"):
            shutil.copy(BUILDER / name, self.builder / name)
        shutil.copytree(BUILDER / "units", self.builder / "units")
        (self.root / "builder.env").write_text(GRADED_ENV)
        self.ran = self.root / "ran.txt"
        for script in {script for script, *_ in run_stage.SCRIPTS.values()}:
            self.stub(script)
        self.messages = []
        # A stand-in Docker with no containers, wherever the tests run.
        self.tools = self.root / "bin"
        self.tools.mkdir()
        (self.tools / "docker").write_text(f'#!/bin/bash\necho "$*" >> "{self.root}/docker.txt"\n')
        (self.tools / "docker").chmod(0o755)

    def stub(self, script, body="exit 0"):
        path = self.builder / "stages" / script
        path.write_text(f'#!/bin/bash\necho "$BICINO_STAGE" >> "{self.ran}"\n{body}\n')
        path.chmod(0o755)

    def start(self, **options):
        with patch.dict(os.environ, {"PATH": f"{self.tools}:/usr/bin:/bin"}):
            return rehearse.start_chain(self.root, self.builder / "units", out=self.messages.append,
                                        interpreter=sys.executable, output=subprocess.DEVNULL, **options)

    def result(self):
        return json.loads((self.root / "export" / "result.json").read_text())

    def test_the_chain_runs_every_stage_in_order_and_writes_the_result(self):
        (self.root / "builder.env").write_text(TERRAIN_ENV)
        (self.root / "export" / "evidence" / "gate").mkdir(parents=True)
        (self.root / "export" / "evidence" / "gate" / "gate-summary.json").write_text('{"failures": {"opened-400": []}}')
        self.stub("terrain-scan.sh", 'mkdir -p "$BICINO_SCRATCH/export/evidence/terrain-scan"\n'
                                     'echo \'{"headline": "0 artifact candidates"}\' > '
                                     '"$BICINO_SCRATCH/export/evidence/terrain-scan/terrain-report.json"')
        self.assertEqual(self.start(), 0)
        ran = self.ran.read_text().split()
        self.assertEqual(sorted(ran), sorted(chain_state.STAGES))
        for stage, needs in chain_state.STAGES.items():
            for need in needs:
                self.assertLess(ran.index(need), ran.index(stage))
        result = self.result()
        self.assertEqual((result["state"], result["verdict"], result["final"]), ("complete", "met", True))
        self.assertEqual({entry["state"] for entry in result["stages"]}, {"done"})
        self.assertEqual(result["terrainScan"], {"headline": "0 artifact candidates"})

    def test_a_failed_terrain_scan_holds_up_nothing_and_a_restart_runs_it_alone(self):
        (self.root / "builder.env").write_text(TERRAIN_ENV)
        (self.root / "export" / "evidence" / "gate").mkdir(parents=True)
        (self.root / "export" / "evidence" / "gate" / "gate-summary.json").write_text('{"failures": {"opened-400": []}}')
        self.stub("terrain-scan.sh", "echo '/locate failed 4 times'; exit 1")
        self.assertEqual(self.start(), 1)
        result = self.result()
        states = {entry["stage"]: entry["state"] for entry in result["stages"]}
        self.assertEqual((result["state"], result["verdict"]), ("failed", "met"))
        self.assertEqual((states["terrain-scan"], states["gate"]), ("failed", "done"))
        first = self.ran.read_text().split()
        self.stub("terrain-scan.sh")
        self.assertEqual(self.start(), 0)
        self.assertEqual(self.ran.read_text().split()[len(first):], ["terrain-scan"])
        self.assertEqual((self.result()["state"], self.result()["verdict"]), ("complete", "met"))

    def test_a_failed_stage_stops_what_needs_it_and_a_restart_resumes(self):
        self.stub("elevation.sh", "echo 'third round lost a worker'; exit 1")
        self.assertEqual(self.start(), 1)
        result = self.result()
        states = {entry["stage"]: entry["state"] for entry in result["stages"]}
        self.assertEqual(result["state"], "failed")
        self.assertEqual(states["elevation"], "failed")
        self.assertEqual({states[stage] for stage in ("build-graded", "qualify-graded", "gate")}, {"blocked"})
        # The branch that does not need elevation finished its own work.
        self.assertEqual((states["build-ungraded"], states["qualify-ungraded"]), ("done", "done"))
        failed = next(entry for entry in result["stages"] if entry["stage"] == "elevation")
        self.assertEqual((failed["exitStatus"], failed["logTail"][-2]), (1, "third round lost a worker"))
        first = self.ran.read_text().split()
        self.assertNotIn("build-graded", first)

        self.stub("elevation.sh")
        (self.root / "export" / "evidence" / "gate").mkdir(parents=True)
        (self.root / "export" / "evidence" / "gate" / "gate-summary.json").write_text('{"failures": {"x": ["missed"]}}')
        self.assertEqual(self.start(), 0)
        second = self.ran.read_text().split()[len(first):]
        self.assertEqual(second, ["elevation", "build-graded", "qualify-graded", "gate"])
        self.assertEqual((self.result()["state"], self.result()["verdict"]), ("complete", "missed"))

    def test_a_killed_stage_is_recorded_and_a_restart_finishes(self):
        beat = self.root / "beat.txt"
        self.stub("download.sh", f'( while true; do date +%s%N > "{beat}"; sleep 0.1; done ) &\nsleep 30')
        self.assertEqual(self.start(kill_stage="download", kill_after=1.5), 1)
        # Like a unit's control group, the kill takes the stage script and what it started.
        last = beat.read_text()
        time.sleep(0.5)
        self.assertEqual(beat.read_text(), last)
        failed = next(entry for entry in self.result()["stages"] if entry["stage"] == "download")
        self.assertEqual((failed["state"], failed["reason"]),
                         ("failed", "systemd ended the stage: timeout (killed KILL)"))
        # The wrapper looked for leftover containers before the stage; it was
        # killed before it could look again, so ExecStopPost did.
        looked = (self.root / "docker.txt").read_text().splitlines()
        self.assertEqual(looked.count(f"ps -aq --filter label=bicino.stage=download@{self.root}"), 2)
        self.stub("download.sh")
        self.assertEqual(self.start(), 0)
        self.assertEqual(self.result()["state"], "complete")

    def test_a_second_start_of_a_running_stage_leaves_what_it_started(self):
        # The stand-in Docker holds a container as a file with its label in it. The stage
        # starts one, runs until the test lets it go, and needs the container to its end.
        host = self.root / "docker-host"
        host.mkdir()
        (self.tools / "docker").write_text(f'''#!/bin/bash
echo "$*" >> "{self.root}/docker.txt"
if [ "$1 $2 $3" = "ps -aq --filter" ]; then
  for file in "{host}"/*; do
    if [ -f "$file" ] && [ "label=$(cat "$file")" = "$4" ]; then basename "$file"; fi
  done
fi
if [ "$1" = rm ]; then
  shift
  for name in "$@"; do rm -f "{host}/$name"; done
fi
''')
        release = self.root / "release"
        self.stub("download.sh", f'''echo "bicino.stage=$BICINO_STAGE@$BICINO_SCRATCH" > "{host}/service"
for tick in $(seq 1 600); do
  [ ! -e "{release}" ] || break
  sleep 0.1
done
[ -e "{release}" ] || {{ echo "nobody let the stage go"; exit 4; }}
[ -f "{host}/service" ] || {{ echo "the container is gone"; exit 3; }}
rm "{host}/service"''')
        # The wrapper as checked in, with a shorter wait for the lock.
        wrapper = self.builder / "run_stage.py"
        patient = wrapper.read_text()
        self.assertIn("\nLOCK_WAIT_SECONDS = 15\n", patient)
        wrapper.write_text(patient.replace("\nLOCK_WAIT_SECONDS = 15\n", "\nLOCK_WAIT_SECONDS = 0.5\n"))
        path = f"{self.tools}:/usr/bin:/bin"
        first = subprocess.Popen([sys.executable, str(wrapper), "download"], stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL, env={**os.environ, "PATH": path, "BICINO_SCRATCH": str(self.root)})
        self.addCleanup(first.wait)
        self.addCleanup(first.kill)
        deadline = time.monotonic() + 10
        while not (host / "service").exists():
            self.assertLess(time.monotonic(), deadline, "the stage did not start")
            time.sleep(0.05)
        # The unit is started a second time, by hand or by a second rehearsal on the same root:
        # its wrapper finds the stage running and leaves, and ExecStopPost follows.
        units = rehearse.load_units(self.builder / "units")
        with patch.dict(os.environ, {"PATH": path}):
            second = rehearse.start_unit("bicino-planet-download.service", units["bicino-planet-download.service"], self.root,
                                         out=self.messages.append, interpreter=sys.executable, output=subprocess.DEVNULL)
        self.assertEqual(second, run_stage.ALREADY_RUNNING)
        self.assertTrue((host / "service").exists())
        release.touch()
        self.assertEqual(first.wait(timeout=30), 0)
        marker = chain_state.read_marker(self.root / "export" / "chain", "download")
        self.assertEqual((marker["state"], marker["attempt"]), ("done", 1))
        # Only the stage's own wrapper looked for leftovers: before the stage and after it.
        looked = (self.root / "docker.txt").read_text().splitlines()
        self.assertEqual(looked.count(f"ps -aq --filter label=bicino.stage=download@{self.root}"), 2)


def status_report(state="running", verdict=None, **extra):
    report = {"schema": builder_status.SCHEMA, "state": state, "verdict": verdict, "host": "builder",
              "now": "2026-11-26T12:00:00Z", "text": f"chain: {state}",
              "stages": [{"stage": "download", "state": "done"}, {"stage": "elevation", "state": state}]}
    return dict(report, **extra)


class FakeSsh:
    """Answers each call with the next reply: a report, text, an exit status or a timeout."""

    def __init__(self, *replies):
        self.replies = list(replies)
        self.commands = []

    def __call__(self, command, **options):
        self.commands.append(command)
        self.options = options
        reply = self.replies.pop(0)
        if isinstance(reply, subprocess.TimeoutExpired):
            raise reply
        if isinstance(reply, dict):
            reply = (0, json.dumps(reply), "")
        return subprocess.CompletedProcess(command, *reply)


class StatusCommandTests(unittest.TestCase):
    ARGUMENTS = ["--ssh-config", "/root/.ssh/job.d/config"]

    def status(self, *replies, arguments=()):
        ssh = FakeSsh(*replies)
        out, err = [], []
        def fake_print(*parts, file=None, flush=False):
            (err if file is sys.stderr else out).append(" ".join(map(str, parts)))

        with patch("builtins.print", fake_print):
            code = builder_status.main([*self.ARGUMENTS, *arguments], runner=ssh, sleep=lambda _seconds: None)
        return code, "\n".join(out), "\n".join(err), ssh

    def test_each_state_has_its_own_exit_status(self):
        cases = [(status_report("running"), builder_status.EXIT_RUNNING),
                 (status_report("complete", "met"), builder_status.EXIT_PASSED),
                 (status_report("complete", "not-run"), builder_status.EXIT_PASSED),
                 (status_report("complete", "missed"), builder_status.EXIT_MISSED),
                 (status_report("failed"), builder_status.EXIT_FAILED),
                 (status_report("stalled"), builder_status.EXIT_FAILED),
                 (status_report("not-started"), builder_status.EXIT_NOT_STARTED)]
        for report, expected in cases:
            with self.subTest(state=report["state"], verdict=report["verdict"]):
                code, out, err, _ = self.status(report)
                self.assertEqual((code, out, err), (expected, f"chain: {report['state']}", ""))
        self.assertEqual(len({code for _, code in cases} | {builder_status.EXIT_UNREACHABLE}), 6)

    def test_no_usable_answer_is_never_read_as_running(self):
        tailscale = "# Tailscale SSH requires an additional check.\n# To authenticate, visit: https://login.tailscale.com/a/1"
        silent = [
            ((255, "", "ssh: connect to host 100.64.0.1 port 22: Operation timed out"), "ssh exited with status 255"),
            ((0, "", ""), "returned nothing"),
            ((0, "  \n", "Warning: Permanently added"), "returned nothing"),
            ((0, "Welcome to Ubuntu 24.04\n", ""), "not a status report"),
            ((0, json.dumps({"schema": "something-else", "state": "running"}), ""), "not a bicino-planet-builder-result-v1"),
            ((0, json.dumps(status_report(text=None)), ""), "not a bicino-planet-builder-result-v1"),
            ((1, json.dumps(status_report()), ""), "ssh exited with status 1"),
            (subprocess.TimeoutExpired("ssh", 60, output=tailscale.encode()), "no answer within 60 s"),
            (subprocess.TimeoutExpired("ssh", 60), "no answer within 60 s"),
        ]
        for reply, expected in silent:
            with self.subTest(expected=expected):
                code, out, err, _ = self.status(reply)
                self.assertEqual((code, out), (builder_status.EXIT_UNREACHABLE, ""))
                self.assertIn("UNREACHABLE, not known to be running", err)
                self.assertIn(expected, err)
        self.assertIn("login.tailscale.com", self.status(silent[-2][0])[2])
        # A state this version does not know is not running either.
        self.assertEqual(self.status(status_report("paused"))[0], builder_status.EXIT_UNREACHABLE)

    def test_ssh_is_asked_once_with_no_prompt_and_a_deadline(self):
        code, _, _, ssh = self.status(status_report(), arguments=["--timeout", "45"])
        remote = f"/usr/bin/python3 {builder_status.REMOTE} status --json"
        self.assertEqual(ssh.commands, [["ssh", "-F", "/root/.ssh/job.d/config", "-o", "BatchMode=yes",
                                         "-o", "ConnectTimeout=20", "builder", remote]])
        self.assertEqual(ssh.options["timeout"], 45)
        self.assertEqual(ssh.options["stdin"], subprocess.DEVNULL)

    def test_a_laptop_asks_through_the_vps(self):
        _, _, _, ssh = self.status(status_report(), arguments=["--via", "root@vps"])
        command = ssh.commands[0]
        self.assertEqual(command[:6], ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", "root@vps"])
        # The VPS's shell must see the builder's command as one argument again.
        inner = subprocess.run(["sh", "-c", f"printf '%s\\n' {command[6]}"], capture_output=True, text=True).stdout
        self.assertEqual(inner.splitlines()[-1], f"/usr/bin/python3 {builder_status.REMOTE} status --json")

    def test_waiting_stops_at_the_first_answer_that_is_not_running(self):
        later = status_report(stages=[{"stage": "download", "state": "done"}, {"stage": "elevation", "state": "done"}])
        code, out, err, ssh = self.status(status_report(), status_report(), later, (255, "", "Connection refused"),
                                          status_report("complete", "met"), arguments=["--wait"])
        self.assertEqual(code, builder_status.EXIT_UNREACHABLE)
        self.assertEqual(len(ssh.commands), 4)
        # One line per change, none for the poll that changed nothing.
        self.assertEqual(len(out.splitlines()), 2)
        self.assertIn("Connection refused", err)
        code, out, _, _ = self.status(status_report(), status_report("complete", "missed"), arguments=["--wait"])
        self.assertEqual((code, out.splitlines()[-1]), (builder_status.EXIT_MISSED, "chain: complete"))

    def test_an_old_heartbeat_is_called_out(self):
        report = status_report(sampler={"sampledAt": "2026-11-26T11:50:00Z"})
        self.assertIn("WARNING: the sampler has written nothing for 600 s", self.status(report)[1])
        self.assertNotIn("WARNING", self.status(status_report(sampler={"sampledAt": "2026-11-26T11:59:40Z"}))[1])

    def test_the_builders_own_report_is_accepted(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            chain_state.mark(root, "images", "running")
            chain_state.mark(root, "images", "failed", exit_status=1, reason="no network")
            with patch.dict(os.environ, {"BICINO_SCRATCH": str(root)}):
                reply = subprocess.run([sys.executable, str(BUILDER / "chain_state.py"), "status", "--json"],
                                       capture_output=True, text=True, check=True)
        code, out, _, _ = self.status((0, reply.stdout, ""))
        self.assertEqual(code, builder_status.EXIT_FAILED)
        self.assertRegex(out, r"images\s+failed\s+.*no network")


# What gcloud printed of the serial console of bicino-valhalla-x8-261116 on 2026-12-01: the line of every unit of
# the chain, and some of what stood between them. Each line ended in "\r\n".
X8_CONSOLE = """\
\r                                                   \r2026-12-01T06:16:02.156797+00:00 bicino-valhalla-x8-261116 systemd[1]: systemd-fsckd.service: Deactivated successfully.
2026-12-01T06:16:18.379472+00:00 bicino-valhalla-x8-261116 systemd[1]: apt-daily.timer: Failed with result 'resources'.
2026-12-01T06:16:40.606109+00:00 bicino-valhalla-x8-261116 systemd[1]: Started bicino-planet-sampler.service - Bicino planet builder: sample scratch and memory use.
2026-12-01T06:16:40.674060+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting bicino-planet-download.service - Bicino planet builder: download and verify the OSM snapshot...
2026-12-01T06:16:40.674728+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting bicino-planet-images.service - Bicino planet builder: pull the pinned images...
2026-12-01T06:16:40.729208+00:00 bicino-valhalla-x8-261116 systemd[1]: session-3.scope: Deactivated successfully.
2026-12-01T06:16:40.729316+00:00 bicino-valhalla-x8-261116 systemd[1]: session-3.scope: Consumed 12.489s CPU time, 873.1M memory peak, 0B memory swap peak.
2026-12-01T06:17:07.903743+00:00 bicino-valhalla-x8-261116 systemd[1]: Finished bicino-planet-images.service - Bicino planet builder: pull the pinned images.
2026-12-01T06:17:07.921116+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting bicino-planet-elevation.service - Bicino planet builder: write and open the elevation tiles...
2026-12-01T06:17:07.921985+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting bicino-planet-inputs.service - Bicino planet builder: write the territory audit's inventory...
2026-12-01T06:17:23.479142+00:00 bicino-valhalla-x8-261116 systemd[1]: docker-8a04ccd1aeb77c96bd05b203b41a44488ab347cc927221ffd431bf678ded6ad5.scope: Consumed 4.600s CPU time.
2026-12-01T06:17:23.588825+00:00 bicino-valhalla-x8-261116 systemd[1]: Finished bicino-planet-inputs.service - Bicino planet builder: write the territory audit's inventory.
2026-12-01T06:41:33.349651+00:00 bicino-valhalla-x8-261116 systemd[1]: Finished bicino-planet-download.service - Bicino planet builder: download and verify the OSM snapshot.
2026-12-01T06:41:33.371193+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting bicino-planet-build-ungraded.service - Bicino planet builder: build the graph without elevation...
2026-12-01T06:45:38.721414+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting gce-workload-cert-refresh.service - GCE Workload Certificate refresh...
2026-12-01T07:42:05.560705+00:00 bicino-valhalla-x8-261116 systemd[1]: Finished bicino-planet-elevation.service - Bicino planet builder: write and open the elevation tiles.
2026-12-01T07:42:05.573232+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting bicino-planet-crossings.service - Bicino planet builder: grade the roads over crossings from their ends...
2026-12-01T10:40:27.798803+00:00 bicino-valhalla-x8-261116 systemd[1]: Finished bicino-planet-crossings.service - Bicino planet builder: grade the roads over crossings from their ends.
2026-12-01T10:40:27.819199+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting bicino-planet-build-graded.service - Bicino planet builder: build the graph with elevation...
2026-12-01T10:53:33.163705+00:00 bicino-valhalla-x8-261116 systemd[1]: Finished bicino-planet-build-ungraded.service - Bicino planet builder: build the graph without elevation.
2026-12-01T10:53:33.186221+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting bicino-planet-qualify-ungraded.service - Bicino planet builder: probe the ungraded archive...
2026-12-01T10:53:39.206958+00:00 bicino-valhalla-x8-261116 systemd[1]: Finished bicino-planet-qualify-ungraded.service - Bicino planet builder: probe the ungraded archive.
2026-12-01T15:07:29.145411+00:00 bicino-valhalla-x8-261116 systemd[1]: Finished bicino-planet-build-graded.service - Bicino planet builder: build the graph with elevation.
2026-12-01T15:07:29.155160+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting bicino-planet-qualify-graded.service - Bicino planet builder: probe the graded archive...
2026-12-01T15:07:29.155977+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting bicino-planet-terrain-scan.service - Bicino planet builder: scan the graded build's terrain for artifacts and the roads they touch...
2026-12-01T15:07:39.448287+00:00 bicino-valhalla-x8-261116 systemd[1]: Finished bicino-planet-qualify-graded.service - Bicino planet builder: probe the graded archive.
2026-12-01T15:07:39.468778+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting bicino-planet-gate.service - Bicino planet builder: compare the graded with the ungraded graph...
2026-12-01T15:08:30.484340+00:00 bicino-valhalla-x8-261116 systemd[1]: Finished bicino-planet-gate.service - Bicino planet builder: compare the graded with the ungraded graph.
2026-12-01T15:36:16.724196+00:00 bicino-valhalla-x8-261116 systemd[1]: Finished bicino-planet-terrain-scan.service - Bicino planet builder: scan the graded build's terrain for artifacts and the roads they touch.
2026-12-01T15:36:16.740139+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting bicino-planet-result.service - Bicino planet builder: write the result of the chain...
2026-12-01T15:36:16.808553+00:00 bicino-valhalla-x8-261116 python3[111066]: chain: complete, gate met  [bicino-valhalla-x8-261116.europe-west4-b.c.chiho-prod.internal at 2026-12-01T15:36:16Z]
2026-12-01T15:36:16.808748+00:00 bicino-valhalla-x8-261116 python3[111066]: Result: /srv/bicino-routing-scratch/export/result.json
2026-12-01T15:36:16.812213+00:00 bicino-valhalla-x8-261116 systemd[1]: bicino-planet-result.service: Deactivated successfully.
2026-12-01T15:36:16.812258+00:00 bicino-valhalla-x8-261116 systemd[1]: Finished bicino-planet-result.service - Bicino planet builder: write the result of the chain.
2026-12-01T15:40:13.915475+00:00 bicino-valhalla-x8-261116 systemd[1]: Starting sysstat-collect.service - system activity accounting tool...
""".replace("\n", "\r\n")


def console_parts(*ends):
    """X8_CONSOLE, cut after each line that holds one of `ends`."""
    parts, start = [], 0
    for end in ends:
        stop = X8_CONSOLE.index("\r\n", X8_CONSOLE.index(end)) + 2
        parts.append(X8_CONSOLE[start:stop])
        start = stop
    return [*parts, X8_CONSOLE[start:]]


def journal(text, at="2026-12-01T07:10:00"):
    """A line of systemd's, as that console carried the journal."""
    return f"{at}.000000+00:00 bicino-valhalla-x8-261116 systemd[1]: {text}\r\n"


def unit_says(verb, stage, clock):
    """systemd's line when it starts, finishes, stops or fails to start a unit of the chain, on 2026-12-01."""
    description = re.search(r"^Description=(.*)$", (BUILDER / "units" / f"bicino-planet-{stage}.service").read_text(),
                            re.MULTILINE).group(1)
    return journal(f"{verb} bicino-planet-{stage}.service - {description}{'...' if verb == 'Starting' else '.'}",
                   at=f"2026-12-01T{clock}")


def unit_fails(stage, clock, status="1/FAILURE"):
    """systemd's three lines for a unit whose wrapper exits with that status."""
    unit = f"bicino-planet-{stage}.service"
    return (journal(f"{unit}: Main process exited, code=exited, status={status}", at=f"2026-12-01T{clock}")
            + journal(f"{unit}: Failed with result 'exit-code'.", at=f"2026-12-01T{clock}")
            + unit_says("Failed to start", stage, clock))


def failed_chain():
    """Three parts of a console on which the elevation stage fails and the chain is started again.

    No console of a chain that was started again has been captured. These
    are the lines systemd is expected to write for what the units and
    install-chain.sh do:

    - the run that failed, to its end: the stages that need the elevation
      find it missing when their turn comes, the others go on, and the
      result unit fails with the chain;
    - install-chain.sh --start: it stops the units of the finished stages,
      and the result unit starts every unit that is not running, each behind
      the units it follows. The finished stages are done at once, and the
      elevation runs again;
    - the rest of that run, to a result.
    """
    blocked = f"{run_stage.BLOCKED}/UNAVAILABLE"
    before = console_parts("Finished bicino-planet-inputs.service")[0]
    first = before + unit_fails("elevation", "06:20:00")
    first += unit_says("Finished", "download", "06:41:33") + unit_says("Starting", "build-ungraded", "06:41:33")
    for second, stage in enumerate(("crossings", "build-graded", "qualify-graded", "terrain-scan"), start=34):
        first += unit_says("Starting", stage, f"06:41:{second}") + unit_fails(stage, f"06:41:{second}", blocked)
    first += unit_says("Finished", "build-ungraded", "10:53:33") + unit_says("Starting", "qualify-ungraded", "10:53:33")
    first += unit_says("Finished", "qualify-ungraded", "10:53:39")
    first += unit_says("Starting", "gate", "10:53:39") + unit_fails("gate", "10:53:40", blocked)
    first += unit_says("Starting", "result", "10:53:40") + unit_fails("result", "10:53:41")
    done = ("images", "download", "inputs", "build-ungraded", "qualify-ungraded")
    restart = "".join(unit_says("Stopped", stage, "11:30:00") for stage in done)
    restart += unit_says("Starting", "images", "11:30:01") + unit_says("Starting", "download", "11:30:01")
    restart += unit_says("Finished", "images", "11:30:01") + unit_says("Starting", "inputs", "11:30:01")
    restart += unit_says("Starting", "elevation", "11:30:02") + unit_says("Finished", "download", "11:30:02")
    restart += unit_says("Starting", "build-ungraded", "11:30:02") + unit_says("Finished", "inputs", "11:30:02")
    restart += unit_says("Finished", "build-ungraded", "11:30:03") + unit_says("Starting", "qualify-ungraded", "11:30:03")
    restart += unit_says("Finished", "qualify-ungraded", "11:30:03")
    finish = unit_says("Finished", "elevation", "13:40:00")
    for stage, started, finished in (("crossings", "13:40:00", "16:40:00"), ("build-graded", "16:40:00", "21:00:00"),
                                     ("qualify-graded", "21:00:00", "21:00:10"), ("terrain-scan", "21:00:00", "21:29:00"),
                                     ("gate", "21:00:10", "21:01:00"), ("result", "21:29:00", "21:29:01")):
        finish += unit_says("Starting", stage, started) + unit_says("Finished", stage, finished)
    return first, restart, finish


class FakeGcloud:
    """A builder's serial console and its status; stands in for `subprocess.run`.

    Each read of the console takes the next step: the text the console has
    grown by, a reply as (status, stdout, stderr), or an exception. A read
    is answered as gcloud 594 answers it: the console from the byte asked
    for and a newline on stdout, the next offset on stderr.
    """

    NEXT = ("\nSpecify --start={} in the next get-serial-port-output invocation to get only the new output "
            "starting from here.\n")
    LOST = ("WARNING: Some serial port output was lost due to a limited buffer. The oldest byte of output returned "
            "was at offset {}.\n")
    # gcloud's two answers for bicino-valhalla-x8-261116 on 2026-12-02, the day after it was deleted.
    NO_CONSOLE = ("ERROR: (gcloud.compute.instances.get-serial-port-output) Could not fetch serial port output: The "
                  "resource 'projects/chiho-prod/zones/europe-west4-b/instances/bicino-valhalla-x8-261116' was not "
                  "found\n")
    NO_VM = ("ERROR: (gcloud.compute.instances.describe) Could not fetch resource:\n - The resource "
             "'projects/chiho-prod/zones/europe-west4-b/instances/bicino-valhalla-x8-261116' was not found\n\n")

    def __init__(self, *steps, console="", first=0, statuses=()):
        self.steps = list(steps)
        # The console the VM still keeps, and the offset of its first byte.
        self.console = console
        self.first = first
        self.statuses = list(statuses)
        self.commands = []

    def __call__(self, command, **options):
        self.commands.append(command)
        self.options = options
        if "describe" in command:
            reply = self.statuses.pop(0) if self.statuses else "RUNNING"
            if isinstance(reply, str):
                reply = (0, f"{reply}\n", "")
        else:
            if not self.steps:
                raise AssertionError("the watcher read the console more often than the test expects")
            reply = self.steps.pop(0)
            if callable(reply):
                reply = reply()
            if isinstance(reply, str):
                self.console += reply
                asked = int(command[-1].split("=")[1])
                oldest = max(asked, self.first)
                reply = (0, self.console[oldest - self.first:] + "\n",
                         (self.LOST.format(oldest) if oldest != asked else "")
                         + self.NEXT.format(self.first + len(self.console)))
        if isinstance(reply, BaseException):
            raise reply
        status, out, err = reply
        # Bytes, as subprocess.run gives them when it is not asked for text.
        return subprocess.CompletedProcess(command, status, out.encode(), err.encode())


class SerialWatchTests(unittest.TestCase):
    VM = "bicino-valhalla-x8-261116"
    FAILED = "bicino-planet-elevation.service: Failed with result 'exit-code'."

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name) / "x8-261116" / "state.json"
        self.log = self.state.with_name("watch.log")
        self.clock = Clock(watch_serial.parse_time("2026-12-01T06:17:00Z"))
        # The console when the first four units have started and one has finished.
        self.early = console_parts("Starting bicino-planet-inputs.service")[0]

    def watch(self, gcloud, *arguments, job=("--job", "x8-261116")):
        """Run the watcher on the stand-in, each sleep moving the clock; returns its exit status."""
        def sleep(seconds):
            self.clock.now += seconds

        said = io.StringIO()
        with contextlib.redirect_stderr(said):
            code = watch_serial.main([*job, "--log", str(self.log), "--state", str(self.state), *arguments],
                                     runner=gcloud, sleep=sleep, clock=self.clock)
        self.said = said.getvalue()
        return code

    def show(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = watch_serial.main(["--state", str(self.state), "--show"], clock=self.clock)
        return code, out.getvalue(), err.getvalue()

    def saved(self):
        return json.loads(self.state.read_text())

    def logged(self):
        return self.log.read_text().splitlines()

    @staticmethod
    def reads(gcloud):
        return [command[-1] for command in gcloud.commands if "get-serial-port-output" in command]

    def test_a_real_console_is_read_as_systemd_wrote_it(self):
        gcloud = FakeGcloud(X8_CONSOLE)
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_FINISHED)
        self.assertEqual(gcloud.commands, [["gcloud", "compute", "instances", "get-serial-port-output", self.VM,
                                            "--zone", "europe-west4-b", "--project", "chiho-prod", "--start=0"]])
        self.assertEqual((gcloud.options["timeout"], gcloud.options["stdin"]), (120, subprocess.DEVNULL))
        state = self.saved()
        self.assertEqual((state["verdict"], state["exitStatus"], state["offset"]), ("finished", 0, len(X8_CONSOLE)))
        self.assertEqual((state["lastReadAt"], state["deadline"]), ("2026-12-01T06:17:00Z", "2026-12-02T06:17:00Z"))
        units = state["units"]
        # Every unit file of the chain was seen under its name, and only the sampler goes on.
        self.assertEqual({name: unit["state"] for name, unit in units.items()},
                         {path.stem: "running" if path.stem == watch_serial.SAMPLER_UNIT else "finished"
                          for path in (BUILDER / "units").glob("*.service")})
        self.assertEqual(len(units), len(chain_state.STAGES) + 2)
        self.assertEqual(units["bicino-planet-build-graded"],
                         {"state": "finished", "startedAt": "2026-12-01T10:40:27Z", "finishedAt": "2026-12-01T15:07:29Z",
                          "failedAt": None, "failure": None, "run": 1})
        self.assertEqual((state["run"], state["restartedAt"]), (1, None))
        # That builder's own result said "crossings done 2026-12-01T10:40:27Z, 10702 s".
        crossings = units["bicino-planet-crossings"]
        self.assertEqual(watch_serial.parse_time(crossings["finishedAt"])
                         - watch_serial.parse_time(crossings["startedAt"]), 10702)
        log = self.logged()
        self.assertIn("2026-12-01T06:17:00Z bicino-planet-terrain-scan finished at 2026-12-01T15:36:16Z", log)
        self.assertEqual(log[-1], "2026-12-01T06:17:00Z finished, exit 0: bicino-planet-result finished at "
                                  "2026-12-01T15:36:16Z")
        # The timer that failed on that console is none of the chain's.
        self.assertNotIn("FAILED", self.log.read_text())

    def test_a_line_is_an_event_only_when_systemd_says_it_of_a_chain_unit(self):
        line = journal("Finished bicino-planet-gate.service - Bicino planet builder: compare the graded with the "
                       "ungraded graph.", at="2026-12-01T15:08:30")
        event = ("bicino-planet-gate", "finished", "2026-12-01T15:08:30Z", None)
        self.assertEqual(watch_serial.parse_line(line), event)
        # The stamp is the journal's, wherever it stands in the line and whatever its zone.
        self.assertEqual(watch_serial.parse_line(" " * 51 + line), event)
        self.assertEqual(watch_serial.parse_line(line.replace("15:08:30.000000+00:00", "17:08:30.5+02:00")), event)
        self.assertEqual(watch_serial.parse_line(line.replace("15:08:30.000000+00:00", "09:38:30.000000-05:30")), event)
        # Without a stamp the event still counts; the watcher gives it the time of the read.
        self.assertEqual(watch_serial.parse_line("[   41.250113] systemd[1]: Starting bicino-planet-images.service - x..."),
                         ("bicino-planet-images", "started", None, None))
        for text in ("Starting sysstat-collect.service - system activity accounting tool...",
                     "apt-daily.timer: Failed with result 'resources'.",
                     "bicino-planet-result.service: Deactivated successfully.",
                     "bicino-planet-build-graded.service: Consumed 1d 5h 40min 33.339s CPU time.",
                     "bicino-planet-elevation.service: Main process exited, code=exited, status=0/SUCCESS",
                     "Stopping bicino-planet-images.service - Bicino planet builder: pull the pinned images...",
                     "Reloading requested from client PID 3673 ('systemctl') (unit bicino-planet-x.service)..."):
            self.assertIsNone(watch_serial.parse_line(journal(text)), text)
        # What a stage prints reaches the journal too, and is not systemd's word.
        said = journal(self.FAILED).replace("systemd[1]: ", "python3[111066]: ")
        self.assertIsNone(watch_serial.parse_line(said))
        self.assertIsNone(watch_serial.parse_line(journal(self.FAILED).replace("systemd[1]", "systemd[2050]")))

    def test_every_poll_is_a_line_and_reads_on_from_the_last(self):
        early, middle, late = console_parts("Finished bicino-planet-images.service",
                                            "Starting bicino-planet-build-ungraded.service")
        between = []

        def peek():
            between.append(self.saved())
            return middle

        gcloud = FakeGcloud(early, "", peek, late)
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_FINISHED)
        self.assertEqual(self.reads(gcloud), ["--start=0", f"--start={len(early)}", f"--start={len(early)}",
                                              f"--start={len(early + middle)}"])
        # The VM's status is asked after every read that does not end the watch.
        self.assertEqual(len(gcloud.commands), 4 + 3)
        self.assertEqual([line for line in self.logged() if " polled, " in line], [
            f"2026-12-01T06:17:00Z polled, offset {len(early)}; running bicino-planet-download; 1 finished",
            f"2026-12-01T06:19:00Z polled, offset {len(early)}; running bicino-planet-download; 1 finished",
            f"2026-12-01T06:21:00Z polled, offset {len(early + middle)}; running bicino-planet-build-ungraded, "
            f"bicino-planet-elevation; 3 finished"])
        self.assertEqual(self.logged()[0], f"2026-12-01T06:17:00Z watching {self.VM} in europe-west4-b of chiho-prod "
                                           f"from offset 0 until 2026-12-02T06:17:00Z, every 120 s")
        # Between two polls the state file says where the build stands and who watches.
        state, = between
        self.assertEqual((state["verdict"], state["exitStatus"], state["offset"], state["failedReads"]),
                         ("running", None, len(early), 0))
        self.assertEqual((state["lastReadAt"], state["lastOutputAt"]), ("2026-12-01T06:19:00Z", "2026-12-01T06:17:00Z"))
        self.assertEqual(state["summary"], "running bicino-planet-download; 1 finished")
        self.assertEqual(state["units"]["bicino-planet-download"]["state"], "running")
        self.assertEqual(state["watcher"], {"pid": os.getpid(), "startedAt": "2026-12-01T06:17:00Z",
                                            "intervalSeconds": 120, "timeoutSeconds": 120})
        self.assertEqual(state["updatedAt"], "2026-12-01T06:19:00Z")
        self.assertEqual([path.name for path in self.state.parent.iterdir() if "partial" in path.name], [])

    def test_a_line_cut_by_a_read_is_whole_with_the_next(self):
        self.assertEqual(self.watch(FakeGcloud(X8_CONSOLE)), watch_serial.EXIT_FINISHED)
        whole = self.saved()["units"]
        line = X8_CONSOLE.index("Finished bicino-planet-result.service")
        # In the stamp, in the word, in the unit's name, and between the "\r" and the "\n" of the line before.
        for cut in (line - 60, line + 4, line + 30, X8_CONSOLE.rindex("\r\n", 0, line) + 1):
            with self.subTest(cut=X8_CONSOLE[cut - 6:cut + 6]):
                gcloud = FakeGcloud(X8_CONSOLE[:cut], X8_CONSOLE[cut:])
                self.assertEqual(self.watch(gcloud, "--start", "0"), watch_serial.EXIT_FINISHED)
                self.assertEqual((gcloud.steps, self.saved()["units"]), ([], whole))
        # The capture's first line holds two "\r" of its own; they end a line as well.
        self.assertEqual(X8_CONSOLE.count("\r"), X8_CONSOLE.count("\r\n") + 2)

    def test_a_failed_unit_ends_the_watch_and_is_named(self):
        unit = "bicino-planet-elevation"
        started = f"Failed to start {unit}.service - Bicino planet builder: write and open the elevation tiles."
        # systemd 255's words for a oneshot unit; no chain unit has failed on a watched console yet.
        cases = [
            ([f"{unit}.service: Main process exited, code=exited, status=1/FAILURE", self.FAILED, started],
             "Main process exited, code=exited, status=1/FAILURE; Failed with result 'exit-code'; Failed to start"),
            ([f"{unit}.service: start operation timed out. Terminating.",
              f"{unit}.service: Main process exited, code=killed, status=15/TERM",
              f"{unit}.service: Failed with result 'timeout'.", started],
             "start operation timed out. Terminating; Main process exited, code=killed, status=15/TERM; "
             "Failed with result 'timeout'; Failed to start"),
            ([f"{unit}.service: A process of this unit has been killed by the OOM killer.",
              f"{unit}.service: Main process exited, code=killed, status=9/KILL",
              f"{unit}.service: Failed with result 'oom-kill'."],
             "Main process exited, code=killed, status=9/KILL; Failed with result 'oom-kill'"),
            ([self.FAILED], "Failed with result 'exit-code'"),
            ([f"Dependency failed for {unit}.service - Bicino planet builder: write and open the elevation tiles."],
             "Dependency failed"),
        ]
        for lines, failure in cases:
            with self.subTest(failure=failure):
                gcloud = FakeGcloud(self.early, "".join(map(journal, lines)))
                self.assertEqual(self.watch(gcloud, "--start", "0"), watch_serial.EXIT_FAILED)
                state = self.saved()
                self.assertEqual((state["verdict"], state["exitStatus"]), ("failed", 5))
                self.assertEqual(state["summary"], f"{unit} failed at 2026-12-01T07:10:00Z: {failure}")
                self.assertEqual(state["units"][unit], {"state": "failed", "startedAt": "2026-12-01T06:17:07Z",
                                                        "finishedAt": None, "failedAt": "2026-12-01T07:10:00Z",
                                                        "failure": failure, "run": 1})
                self.assertEqual(self.logged()[-1].split(" ", 1)[1], f"failed, exit 5: {state['summary']}")
                self.assertIn(f"{unit} FAILED at 2026-12-01T07:10:00Z: {failure.split('; ')[0]}",
                              self.log.read_text())
        # The result unit fails with the chain, and every failed unit is named.
        end = journal(self.FAILED) + journal("bicino-planet-result.service: Failed with result 'exit-code'.",
                                             at="2026-12-01T07:10:02")
        self.assertEqual(self.watch(FakeGcloud(self.early + end), "--start", "0"), watch_serial.EXIT_FAILED)
        self.assertEqual(self.saved()["summary"],
                         "bicino-planet-elevation failed at 2026-12-01T07:10:00Z: Failed with result 'exit-code'; "
                         "bicino-planet-result failed at 2026-12-01T07:10:02Z: Failed with result 'exit-code'")

    def test_the_sampler_and_other_units_decide_nothing(self):
        sampler = "bicino-planet-sampler.service"
        noise = "".join(map(journal, [
            f"{sampler}: Main process exited, code=exited, status=1/FAILURE",
            f"{sampler}: Failed with result 'exit-code'.",
            f"{sampler}: Scheduled restart job, restart counter is at 1.",
            "docker-8a04ccd1aeb7.scope: Failed with result 'exit-code'.",
            "bicino-planet-images.service: Deactivated successfully.",
            "Stopped bicino-planet-images.service - Bicino planet builder: pull the pinned images.",
            "bicino-planet-elevation.service: Main process exited, code=exited, status=0/SUCCESS"]))
        gcloud = FakeGcloud(self.early + noise, "", X8_CONSOLE[len(self.early):])
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_FINISHED)
        log = self.logged()
        self.assertIn("2026-12-01T06:17:00Z bicino-planet-sampler FAILED at 2026-12-01T07:10:00Z: "
                      "Failed with result 'exit-code'", log)
        self.assertIn("2026-12-01T06:17:00Z bicino-planet-images stopped at 2026-12-01T07:10:00Z", log)
        # A sampler that stays failed is said in every poll, and still decides nothing.
        self.assertIn(f"2026-12-01T06:19:00Z polled, offset {len(self.early + noise)}; failed bicino-planet-sampler; "
                      f"running bicino-planet-download, bicino-planet-elevation, bicino-planet-inputs; 1 finished", log)
        self.assertEqual(self.saved()["units"]["bicino-planet-images"]["state"], "finished")

    def test_a_unit_that_starts_again_is_no_longer_failed(self):
        failed = self.early + journal(self.FAILED)
        again = journal("Stopped bicino-planet-images.service - Bicino planet builder: pull the pinned images.",
                        at="2026-12-01T07:30:00")
        again += journal("Starting bicino-planet-elevation.service - Bicino planet builder: write and open the "
                         "elevation tiles...", at="2026-12-01T07:30:01")
        rest = X8_CONSOLE[len(self.early):]
        # A watcher that starts after install-chain.sh --start reads the failure and the new start at once.
        self.assertEqual(self.watch(FakeGcloud(failed + again, rest)), watch_serial.EXIT_FINISHED)
        self.assertIn("2026-12-01T06:17:00Z bicino-planet-elevation FAILED at 2026-12-01T07:10:00Z: "
                      "Failed with result 'exit-code'", self.logged())
        # One that saw the failure says so again for as long as the unit has not started again,
        self.assertEqual(self.watch(FakeGcloud(failed), "--start", "0"), watch_serial.EXIT_FAILED)
        still = FakeGcloud("", console=failed)
        self.assertEqual(self.watch(still), watch_serial.EXIT_FAILED)
        self.assertEqual(self.reads(still), [f"--start={len(failed)}"])
        # and then follows the chain to its end.
        self.assertEqual(self.watch(FakeGcloud(again, rest, console=failed)), watch_serial.EXIT_FINISHED)
        elevation = self.saved()["units"]["bicino-planet-elevation"]
        self.assertEqual((elevation["state"], elevation["failedAt"], elevation["failure"]), ("finished", None, None))

    def test_a_chain_started_again_no_longer_counts_the_failures_before_it(self):
        first, restart, finish = failed_chain()
        seen = first.index("\r\n", first.index("Failed to start bicino-planet-elevation.service")) + 2
        failed = ["bicino-planet-build-graded", "bicino-planet-crossings", "bicino-planet-elevation", "bicino-planet-gate",
                  "bicino-planet-qualify-graded", "bicino-planet-result", "bicino-planet-terrain-scan"]
        # The watcher saw the stage fail and ended. Started again before the chain is, it reads that the units
        # which need the stage, and the result unit, failed with it.
        self.assertEqual(self.watch(FakeGcloud(first[:seen])), watch_serial.EXIT_FAILED)
        self.assertEqual(self.watch(FakeGcloud(first[seen:], console=first[:seen])), watch_serial.EXIT_FAILED)
        state = self.saved()
        self.assertEqual(sorted(name for name, unit in state["units"].items() if unit["state"] == "failed"), failed)
        self.assertEqual(state["summary"].count(" failed at "), 7)
        # After install-chain.sh --start only the repaired stage starts at once. The units behind it and the
        # result unit start hours later, and their failures are those of the run before.
        between = []

        def peek():
            between.append(self.saved())
            return ""

        gcloud = FakeGcloud(restart, peek, finish, console=first)
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_FINISHED)
        self.assertEqual(gcloud.steps, [])
        waiting = [name for name in failed if name != "bicino-planet-elevation"]
        log = [line.split(" ", 1)[1] for line in self.logged()]
        self.assertIn(f"the chain was started again at 2026-12-01T11:30:01Z: bicino-planet-images starts again after "
                      f"it finished. The failures before it no longer count: {', '.join(failed)}", log)
        self.assertIn(f"polled, offset {len(first + restart)}; running bicino-planet-elevation; "
                      f"waiting {', '.join(waiting)}; 5 finished", log)
        state, = between
        self.assertEqual((state["verdict"], state["run"], state["restartedAt"]), ("running", 2, "2026-12-01T11:30:01Z"))
        self.assertEqual(state["units"]["bicino-planet-crossings"],
                         {"state": "waiting", "startedAt": "2026-12-01T06:41:34Z", "finishedAt": None,
                          "failedAt": "2026-12-01T06:41:34Z", "run": 1,
                          "failure": "Main process exited, code=exited, status=69/UNAVAILABLE; Failed with result "
                                     "'exit-code'; Failed to start"})
        self.assertRegex(watch_serial.describe(state),
                         r"\n  bicino-planet-result +waiting +to start again, since the chain was started again at "
                         r"2026-12-01T11:30:01Z; it failed at 2026-12-01T10:53:41Z: Main process exited")
        state = self.saved()
        self.assertEqual({unit["state"] for name, unit in state["units"].items() if name != watch_serial.SAMPLER_UNIT},
                         {"finished"})
        self.assertEqual((state["units"]["bicino-planet-result"]["finishedAt"], state["run"]), ("2026-12-01T21:29:01Z", 2))
        # A watcher that reads the old failures again, from the console's first byte, ends the same way: in one
        # read, in two, and when a read ends between the first unit that starts again and the repaired stage.
        whole = first + restart + finish
        inside = whole.index("\r\n", whole.index("Starting bicino-planet-images.service", len(first))) + 2
        for cut in (len(whole), len(first + restart), inside):
            with self.subTest(cut=cut):
                gcloud = FakeGcloud(*filter(None, (whole[:cut], whole[cut:])))
                self.assertEqual(self.watch(gcloud, "--start", "0"), watch_serial.EXIT_FINISHED)
                self.assertEqual((gcloud.steps, self.saved()["units"]), ([], state["units"]))

    def test_a_unit_that_fails_after_the_chain_started_again_ends_the_watch(self):
        first, restart, _ = failed_chain()
        started = restart.index("\r\n", restart.index("Starting bicino-planet-elevation.service")) + 2
        # The repaired stage fails once more, and then a unit of the run before starts for the first time in this one.
        again = restart[:started] + unit_fails("elevation", "11:30:03") + restart[started:]
        self.assertIn("Starting bicino-planet-build-ungraded.service", restart[started:])
        failure = ("bicino-planet-elevation failed at 2026-12-01T11:30:03Z: Main process exited, code=exited, "
                   "status=1/FAILURE; Failed with result 'exit-code'; Failed to start")
        self.assertEqual(self.watch(FakeGcloud(first)), watch_serial.EXIT_FAILED)
        for gcloud, arguments in ((FakeGcloud(again, console=first), ()), (FakeGcloud(first + again), ("--start", "0"))):
            with self.subTest(arguments=arguments):
                self.assertEqual(self.watch(gcloud, *arguments), watch_serial.EXIT_FAILED)
                state = self.saved()
                # Only the failure of this run counts and is named.
                self.assertEqual((state["summary"], state["run"]), (failure, 2))
                self.assertEqual(state["units"]["bicino-planet-elevation"]["startedAt"], "2026-12-01T11:30:02Z")
                self.assertEqual({unit["state"] for unit in state["units"].values()},
                                 {"failed", "waiting", "finished", "running"})
        # The units behind it fail with it again, one of them without a line that it started, and the result
        # unit fails with the chain.
        behind = unit_says("Starting", "crossings", "11:30:04") + unit_fails("crossings", "11:30:04", "69/UNAVAILABLE")
        behind += unit_says("Dependency failed for", "build-graded", "11:30:05")
        behind += unit_says("Starting", "result", "11:30:09") + unit_fails("result", "11:30:09")
        self.assertEqual(self.watch(FakeGcloud(behind, console=first + again)), watch_serial.EXIT_FAILED)
        state = self.saved()
        self.assertEqual([part.split(" failed at ")[0] for part in state["summary"].split("; bicino-")],
                         ["bicino-planet-build-graded", "planet-crossings", "planet-elevation", "planet-result"])
        self.assertEqual(state["units"]["bicino-planet-crossings"]["failedAt"], "2026-12-01T11:30:04Z")
        # Its failure is this run's alone, not added to the one of the run before.
        graded = state["units"]["bicino-planet-build-graded"]
        self.assertEqual((graded["failedAt"], graded["failure"]), ("2026-12-01T11:30:05Z", "Dependency failed"))

    def test_a_stage_that_starts_after_another_failed_does_not_start_the_chain_again(self):
        first, _, _ = failed_chain()
        seen = first.index("\r\n", first.index("Failed to start bicino-planet-elevation.service")) + 2
        # One read holds the failure and all that followed in the same run: the build without elevation and its
        # probes went on, the sampler restarted itself, and the result unit started last. A unit that systemd
        # calls started while it runs has not started twice either.
        sampler = journal("bicino-planet-sampler.service: Failed with result 'exit-code'.", at="2026-12-01T06:30:00")
        console = first[:seen] + sampler + unit_says("Started", "sampler", "06:30:10") + first[seen:]
        running = unit_says("Starting", "build-ungraded", "06:41:33")
        console = console.replace(running, running + unit_says("Started", "build-ungraded", "06:41:33"))
        self.assertEqual(self.watch(FakeGcloud(console)), watch_serial.EXIT_FAILED)
        state = self.saved()
        self.assertEqual((state["run"], state["restartedAt"]), (1, None))
        self.assertEqual(state["units"]["bicino-planet-elevation"]["failedAt"], "2026-12-01T06:20:00Z")
        self.assertTrue(state["summary"].startswith("bicino-planet-build-graded failed at 2026-12-01T06:41:35Z"))
        self.assertIn("bicino-planet-elevation failed at 2026-12-01T06:20:00Z", state["summary"])
        self.assertNotIn("started again", self.log.read_text())
        self.assertEqual(state["units"]["bicino-planet-qualify-ungraded"]["state"], "finished")

    def test_a_unit_that_starts_a_second_time_begins_another_run(self):
        # The download fails while the elevation runs, and the build that needs it finds it missing at once.
        before = console_parts("Finished bicino-planet-inputs.service")[0]
        failed = before + unit_fails("download", "06:20:00") + unit_says("Starting", "build-ungraded", "06:20:00")
        failed += unit_fails("build-ungraded", "06:20:01", "69/UNAVAILABLE")
        self.assertEqual(self.watch(FakeGcloud(failed)), watch_serial.EXIT_FAILED)
        # install-chain.sh --start while the elevation still runs: the result unit has not started in either run,
        # the download starts at once, and the build waits for it. From there the real console goes on.
        restart = unit_says("Stopped", "images", "06:25:00") + unit_says("Stopped", "inputs", "06:25:00")
        restart += unit_says("Starting", "images", "06:25:01") + unit_says("Starting", "download", "06:25:01")
        restart += unit_says("Finished", "images", "06:25:01") + unit_says("Starting", "inputs", "06:25:01")
        restart += unit_says("Finished", "inputs", "06:25:02")
        rest = X8_CONSOLE[len(before):]
        gcloud = FakeGcloud(restart, rest, console=failed)
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_FINISHED)
        self.assertEqual(gcloud.steps, [])
        log = [line.split(" ", 1)[1] for line in self.logged()]
        self.assertIn("the chain was started again at 2026-12-01T06:25:01Z: bicino-planet-images starts again after it "
                      "finished. The failures before it no longer count: bicino-planet-build-ungraded, "
                      "bicino-planet-download", log)
        self.assertIn(f"polled, offset {len(failed + restart)}; running bicino-planet-download, bicino-planet-elevation; "
                      f"waiting bicino-planet-build-ungraded; 2 finished", log)
        units = self.saved()["units"]
        # The elevation ran through both runs; the download and the build are those of the second.
        self.assertEqual([(units[f"bicino-planet-{stage}"]["startedAt"], units[f"bicino-planet-{stage}"]["run"])
                          for stage in ("elevation", "download", "build-ungraded")],
                         [("2026-12-01T06:17:07Z", 2), ("2026-12-01T06:25:01Z", 2), ("2026-12-01T06:41:33Z", 2)])
        # A read that ends right after the first unit's second start already knows the new run.
        whole = failed + restart + rest
        cut = whole.index("\r\n", whole.index("Starting bicino-planet-images.service", len(failed))) + 2
        gcloud = FakeGcloud(whole[:cut], whole[cut:])
        self.assertEqual(self.watch(gcloud, "--start", "0"), watch_serial.EXIT_FINISHED)
        self.assertEqual((gcloud.steps, self.saved()["units"]), ([], units))

    def test_a_stage_that_starts_after_the_result_unit_begins_another_run(self):
        first, restart, finish = failed_chain()
        # A watcher that began late saw nothing of the run that failed but its result unit.
        late = first.index(unit_says("Starting", "result", "10:53:40"))
        self.assertEqual(self.watch(FakeGcloud("", console=first), "--start", str(late)), watch_serial.EXIT_FAILED)
        self.assertEqual(sorted(self.saved()["units"]), ["bicino-planet-result"])
        gcloud = FakeGcloud(restart, finish, console=first)
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_FINISHED)
        self.assertEqual(gcloud.steps, [])
        self.assertIn("the chain was started again at 2026-12-01T11:30:01Z: bicino-planet-images starts after "
                      "bicino-planet-result did. The failures before it no longer count: bicino-planet-result",
                      [line.split(" ", 1)[1] for line in self.logged()])
        # A chain that had finished, and is started again to run one stage once more, has no result until that run ends.
        self.assertEqual(self.watch(FakeGcloud(X8_CONSOLE), "--start", "0"), watch_serial.EXIT_FINISHED)
        rerun = unit_says("Stopped", "gate", "18:00:00") + unit_says("Starting", "images", "18:00:01")
        rerun += unit_says("Finished", "images", "18:00:01") + unit_says("Starting", "gate", "18:00:02")
        end = unit_says("Finished", "gate", "18:01:00") + unit_says("Starting", "result", "18:01:00")
        end += unit_says("Finished", "result", "18:01:01")
        gcloud = FakeGcloud(rerun, end, console=X8_CONSOLE)
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_FINISHED)
        self.assertEqual(gcloud.steps, [])
        log = [line.split(" ", 1)[1] for line in self.logged()]
        self.assertIn("the chain was started again at 2026-12-01T18:00:01Z: bicino-planet-images starts again after it "
                      "finished. No unit was failed", log)
        self.assertIn(f"polled, offset {len(X8_CONSOLE + rerun)}; running bicino-planet-gate; "
                      f"waiting bicino-planet-result; 10 finished", log)
        self.assertEqual(log[-1], "finished, exit 0: bicino-planet-result finished at 2026-12-01T18:01:01Z")

    def test_a_watcher_started_again_goes_on_from_its_state_file(self):
        # The session that ran the first watcher ends it in the middle of a line.
        cut = X8_CONSOLE.index("Finished bicino-planet-download.service") + 4
        self.assertEqual(self.watch(FakeGcloud(X8_CONSOLE[:cut], KeyboardInterrupt())), 130)
        left = self.saved()
        self.assertEqual((left["verdict"], left["offset"], left["lastReadAt"]), ("running", cut, "2026-12-01T06:17:00Z"))
        self.assertTrue(left["pending"].endswith("systemd[1]: Fini"), left["pending"])
        self.assertEqual(left["units"]["bicino-planet-download"]["state"], "running")
        self.assertEqual(self.logged()[-1], "2026-12-01T06:19:00Z stopped by hand: the build is no longer watched")
        self.clock.now += 3 * 3600
        again = FakeGcloud(X8_CONSOLE[cut:], console=X8_CONSOLE[:cut])
        self.assertEqual(self.watch(again), watch_serial.EXIT_FINISHED)
        self.assertEqual(self.reads(again), [f"--start={cut}"])
        self.assertIn(f"2026-12-01T09:19:00Z watching {self.VM} again from offset {cut}, where its state file "
                      f"stopped as running until 2026-12-02T06:17:00Z, every 120 s", self.logged())
        state = self.saved()
        # What the first watcher saw is kept, and the line it read half of is whole.
        self.assertEqual(state["units"]["bicino-planet-download"],
                         {"state": "finished", "startedAt": "2026-12-01T06:16:40Z", "finishedAt": "2026-12-01T06:41:33Z",
                          "failedAt": None, "failure": None, "run": 1})
        self.assertEqual((state["watchingSince"], state["watcher"]["startedAt"]),
                         ("2026-12-01T06:17:00Z", "2026-12-01T09:19:00Z"))
        # A watch that has ended ends the same way when it is started again, after one read.
        ended = FakeGcloud("", console=X8_CONSOLE)
        self.assertEqual(self.watch(ended), watch_serial.EXIT_FINISHED)
        self.assertEqual(self.reads(ended), [f"--start={len(X8_CONSOLE)}"])
        # --start reads from that byte and forgets the units seen before it.
        late = X8_CONSOLE.index("\r\n", X8_CONSOLE.index("Finished bicino-planet-gate.service")) + 2
        fresh = FakeGcloud("", console=X8_CONSOLE)
        self.assertEqual(self.watch(fresh, "--start", str(late)), watch_serial.EXIT_FINISHED)
        self.assertEqual(self.reads(fresh), [f"--start={late}"])
        self.assertEqual(sorted(self.saved()["units"]), ["bicino-planet-result", "bicino-planet-terrain-scan"])
        self.assertEqual(self.saved()["units"]["bicino-planet-terrain-scan"]["startedAt"], None)

    def test_a_state_file_is_never_taken_over(self):
        self.assertEqual(self.watch(FakeGcloud(X8_CONSOLE)), watch_serial.EXIT_FINISHED)
        kept = self.state.read_text()
        gcloud = FakeGcloud()
        for job in (("--job", "x9-261116"), ("--job", "x8-261116", "--zone", "europe-west4-a"),
                    ("--instance", "bicino-valhalla-x8-261116", "--project", "elsewhere")):
            self.assertEqual(self.watch(gcloud, job=job), watch_serial.EXIT_USAGE)
            self.assertIn(f"holds the watch of {self.VM} in europe-west4-b of chiho-prod", self.said)
        self.assertEqual(self.state.read_text(), kept)
        # Two watchers never write one file.
        held = watch_serial.take_lock(self.state)
        self.addCleanup(held.close)
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_USAGE)
        self.assertIn("another watcher is writing", self.said)
        held.close()
        for other in ("{}", "not JSON", json.dumps({**json.loads(kept), "schema": "bicino-planet-builder-result-v1"})):
            self.state.write_text(other)
            self.assertEqual(self.watch(gcloud), watch_serial.EXIT_USAGE)
            self.assertIn("Move it away or name another --state", self.said)
            self.assertEqual(self.state.read_text(), other)
        self.assertEqual(gcloud.commands, [])

    def test_a_console_that_cannot_be_read_is_never_progress(self):
        signed_out = ("ERROR: (gcloud.compute.instances.get-serial-port-output) There was a problem refreshing your "
                      "current auth tokens: Reauthentication failed.\nPlease run:\n\n  $ gcloud auth login\n\n"
                      "to obtain new credentials.\n")
        silent = [((1, "", signed_out), "gcloud exited with status 1: ERROR: ", "$ gcloud auth login | to obtain"),
                  (subprocess.TimeoutExpired("gcloud", 120, stderr=b"still asking"), "no answer within 120 s: still asking"),
                  (FileNotFoundError(2, "No such file or directory: 'gcloud'"), "could not run gcloud"),
                  ((0, "a console, but from where?\n", ""), "gcloud named no next offset"),
                  ((1, "", ""), "gcloud exited with status 1: it printed nothing")]
        gcloud = FakeGcloud(self.early, *(reply for reply, *_ in silent))
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_UNREADABLE)
        failed = [line for line in self.logged() if " read failed " in line]
        self.assertEqual(len(failed), 5)
        for number, (line, (_, *words)) in enumerate(zip(failed, silent), start=1):
            self.assertIn(f"read failed ({number} of 5 in a row): ", line)
            for word in words:
                self.assertIn(word, line)
        state = self.saved()
        self.assertEqual((state["verdict"], state["exitStatus"], state["failedReads"]), ("unreadable", 7, 5))
        # The last read that worked was the first, ten minutes before.
        self.assertEqual((state["lastReadAt"], watch_serial.stamp(self.clock.now)),
                         ("2026-12-01T06:17:00Z", "2026-12-01T06:27:00Z"))
        self.assertIn("5 reads in a row failed", state["summary"])
        self.assertIn("Not known to be running. Last read 2026-12-01T06:17:00Z: running bicino-planet-download",
                      state["summary"])
        self.assertTrue(state["lastReadError"].startswith("2026-12-01T06:27:00Z gcloud exited with status 1"))
        self.assertEqual(self.reads(gcloud), ["--start=0"] + [f"--start={len(self.early)}"] * 5)

        # A read that works starts the count again.
        broken = (1, "", "ERROR: (gcloud.compute.instances.get-serial-port-output) HTTPSConnectionPool: timed out\n")
        gcloud = FakeGcloud(*[broken] * 4, self.early, *[broken] * 4, X8_CONSOLE[len(self.early):])
        self.assertEqual(self.watch(gcloud, "--start", "0"), watch_serial.EXIT_FINISHED)
        self.assertEqual(self.saved()["failedReads"], 0)
        self.assertIn("read failed (4 of 5 in a row)", self.log.read_text())
        # A console that was never read says so.
        self.assertEqual(self.watch(FakeGcloud(broken, broken), "--start", "0", "--max-failed-reads", "2"),
                         watch_serial.EXIT_UNREADABLE)
        self.assertIn("Last read never: no unit of the chain seen yet", self.saved()["summary"])
        # The VM's status belongs to the read: without it nobody knows that the VM still runs.
        for status in ((1, "", "ERROR: (gcloud.compute.instances.describe) HTTPSConnectionPool: timed out\n"), (0, "\n", "")):
            gcloud = FakeGcloud(self.early, "", statuses=[status] * 2)
            self.assertEqual(self.watch(gcloud, "--start", "0", "--max-failed-reads", "2"), watch_serial.EXIT_UNREADABLE)
            self.assertIn("status", self.saved()["lastReadError"])
            self.assertEqual(self.saved()["lastReadAt"], watch_serial.stamp(self.clock.now))

    def test_a_vm_that_is_gone_is_an_outcome_of_its_own(self):
        gcloud = FakeGcloud(self.early, (1, "", FakeGcloud.NO_CONSOLE))
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_GONE)
        state = self.saved()
        self.assertEqual((state["verdict"], state["exitStatus"], state["failedReads"]), ("vm-gone", 8, 0))
        self.assertTrue(state["summary"].startswith(f"{self.VM} does not exist in europe-west4-b of chiho-prod: "
                                                    f"deleted, past its 24 h limit, or never created"), state["summary"])
        self.assertIn("Seen before: running bicino-planet-download, bicino-planet-elevation, bicino-planet-inputs; "
                      "1 finished. gcloud: ERROR: (gcloud.compute.instances.get-serial-port-output)", state["summary"])
        # Asked once, not until the reads run out.
        self.assertEqual(len(self.reads(gcloud)), 2)
        self.assertNotIn("read failed", self.log.read_text())
        self.assertEqual(self.logged()[-1].split(" ", 1)[1], f"vm-gone, exit 8: {state['summary']}")
        # Deleted between the read of its console and of its status.
        self.assertEqual(self.watch(FakeGcloud(self.early, statuses=[(1, "", FakeGcloud.NO_VM)]), "--start", "0"),
                         watch_serial.EXIT_GONE)
        self.assertEqual(self.saved()["verdict"], "vm-gone")
        # Something else that is not found is a read that failed.
        zone = FakeGcloud.NO_CONSOLE.replace(f"/instances/{self.VM}", "")
        self.assertEqual(self.watch(FakeGcloud(*[(1, "", zone)] * 5), "--start", "0"), watch_serial.EXIT_UNREADABLE)
        # A VM that exists and no longer runs builds nothing either.
        for status in ("TERMINATED", "STOPPING", "SUSPENDED"):
            self.assertEqual(self.watch(FakeGcloud(self.early, statuses=[status]), "--start", "0"), watch_serial.EXIT_GONE)
            state = self.saved()
            self.assertEqual(state["verdict"], "vm-stopped")
            self.assertTrue(state["summary"].startswith(f"{self.VM} is {status}, not running. Seen before: running"))
        # One that is still being created is watched.
        self.assertEqual(self.watch(FakeGcloud("", X8_CONSOLE, statuses=["STAGING"]), "--start", "0"),
                         watch_serial.EXIT_FINISHED)

    def test_the_deadline_ends_a_watch_that_has_no_result(self):
        for deadline in (("--deadline", "2026-12-01T06:21:00Z"), ("--deadline", "2026-12-01 10:21+04:00"),
                         ("--max-hours", "0.05")):
            with self.subTest(deadline=deadline):
                self.clock.now = watch_serial.parse_time("2026-12-01T06:17:00Z")
                gcloud = FakeGcloud(self.early, "", "")
                self.assertEqual(self.watch(gcloud, "--start", "0", *deadline), watch_serial.EXIT_DEADLINE)
                state = self.saved()
                expected = "2026-12-01T06:20:00Z" if deadline[0] == "--max-hours" else "2026-12-01T06:21:00Z"
                self.assertEqual((state["verdict"], state["exitStatus"], state["deadline"]), ("deadline", 6, expected))
                self.assertEqual(state["summary"], f"no result by {expected}: running bicino-planet-download, "
                                                   f"bicino-planet-elevation, bicino-planet-inputs; 1 finished")
                self.assertEqual(watch_serial.stamp(self.clock.now), "2026-12-01T06:21:00Z")
        # --max-hours counts from the first start, so a watcher that is started again does not move the deadline.
        self.clock.now += 3600
        late = FakeGcloud("", console=self.early)
        self.assertEqual(self.watch(late, "--max-hours", "0.05"), watch_serial.EXIT_DEADLINE)
        self.assertEqual((len(self.reads(late)), self.saved()["deadline"]), (1, "2026-12-01T06:20:00Z"))
        # A result that the last read brings still counts.
        done = FakeGcloud(X8_CONSOLE[len(self.early):], console=self.early)
        self.assertEqual(self.watch(done, "--max-hours", "0.05"), watch_serial.EXIT_FINISHED)

    def test_offsets_are_gclouds_and_lost_output_is_said(self):
        # A console that has dropped its first 250,000 bytes, as it does beyond 1 MB.
        gcloud = FakeGcloud(X8_CONSOLE, first=250_000)
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_FINISHED)
        state = self.saved()
        self.assertEqual(state["offset"], 250_000 + len(X8_CONSOLE))
        self.assertEqual(state["gaps"], [{"from": 0, "to": 250_000, "seenAt": "2026-12-01T06:17:00Z"}])
        self.assertIn("2026-12-01T06:17:00Z the console no longer keeps bytes 0 to 250000: what the units did in "
                      "them was not seen", self.logged())
        # Output lost between two reads is named by its bytes, and what it held stays unknown.
        cut = X8_CONSOLE.index("Finished bicino-planet-images.service") + 4
        self.assertEqual(self.watch(FakeGcloud(X8_CONSOLE[:cut], KeyboardInterrupt()), "--start", "0"), 130)
        rest = X8_CONSOLE[X8_CONSOLE.index("\r\n", cut) + 2:]
        gcloud = FakeGcloud("", console=rest, first=len(X8_CONSOLE) - len(rest))
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_FINISHED)
        state = self.saved()
        self.assertEqual(state["gaps"], [{"from": cut, "to": len(X8_CONSOLE) - len(rest), "seenAt": "2026-12-01T06:19:00Z"}])
        self.assertEqual(state["units"]["bicino-planet-images"]["state"], "running")
        # A console that ends before the byte already read began again, with another VM under the name.
        gcloud = FakeGcloud((0, "\n", FakeGcloud.NEXT.format(1200)), X8_CONSOLE)
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_FINISHED)
        self.assertEqual(self.reads(gcloud), [f"--start={len(X8_CONSOLE)}", "--start=0"])
        self.assertIn(f"the console ends at offset 1200, before the {len(X8_CONSOLE)} already read: it began again. "
                      f"The units seen so far are dropped and the next read starts at 0",
                      [line.split(" ", 1)[1] for line in self.logged()])
        self.assertEqual(self.saved()["units"]["bicino-planet-images"]["state"], "finished")

    def test_show_tells_a_watch_that_runs_from_one_nobody_holds(self):
        code, out, err = self.show()
        self.assertEqual((code, out), (watch_serial.EXIT_UNREADABLE, ""))
        self.assertIn("no usable state: cannot read", err)
        # A watcher that was stopped leaves a file that says "running".
        self.assertEqual(self.watch(FakeGcloud(self.early, KeyboardInterrupt())), 130)
        code, out, err = self.show()
        self.assertEqual(code, watch_serial.EXIT_UNREADABLE)
        self.assertIn(f"NOT WATCHED: {self.state} says running, but no watcher holds it (the last was process "
                      f"{os.getpid()}). The build is not known to be running.", err)
        self.assertEqual(out.splitlines()[:2], [
            f"{self.VM}: running. running bicino-planet-download, bicino-planet-elevation, bicino-planet-inputs; "
            f"1 finished",
            f"  console read 2026-12-01T06:17:00Z up to offset {len(self.early)}, its last new output "
            f"2026-12-01T06:17:00Z; deadline 2026-12-02T06:17:00Z"])
        self.assertRegex(out, r"\n  bicino-planet-images +finished +2026-12-01T06:17:07Z, started 2026-12-01T06:16:40Z\n")
        self.assertRegex(out, r"\n  bicino-planet-elevation +running +since 2026-12-01T06:17:07Z\n")
        # While a watcher holds the file, the watch runs.
        held = watch_serial.take_lock(self.state)
        self.addCleanup(held.close)
        code, out, err = self.show()
        self.assertEqual((code, err), (watch_serial.EXIT_RUNNING, ""))
        self.assertEqual(out.splitlines()[-1], f"  watcher {os.getpid()} is polling every 120 s, the last time at "
                                               f"2026-12-01T06:17:00Z")
        # A watcher that holds the file and has stopped writing it watches nothing: its Mac sleeps.
        self.clock.now += 120 + 2 * 120 + 31
        code, out, err = self.show()
        self.assertEqual(code, watch_serial.EXIT_UNREADABLE)
        self.assertIn(f"NOT POLLING: watcher {os.getpid()} holds {self.state} but last wrote it at "
                      f"2026-12-01T06:17:00Z. The build is not known to be running.", err)
        held.close()
        # A watch that ended keeps its exit status and its reason, whoever asks and whenever.
        unreadable = (1, "", "ERROR: (gcloud.compute.instances.get-serial-port-output) HTTPSConnectionPool: timed out\n")
        endings = [(FakeGcloud(journal(self.FAILED), console=self.early), watch_serial.EXIT_FAILED,
                    r"\n  bicino-planet-elevation +failed +2026-12-01T07:10:00Z: Failed with result 'exit-code'\n"),
                   (FakeGcloud(*[unreadable] * 5), watch_serial.EXIT_UNREADABLE,
                    r"\n  5 failed reads in a row, the last: 2026-12-01T\S+ gcloud exited with status 1: ERROR: "),
                   (FakeGcloud((1, "", FakeGcloud.NO_CONSOLE)), watch_serial.EXIT_GONE, rf"^{self.VM}: vm-gone\. "),
                   (FakeGcloud(X8_CONSOLE), watch_serial.EXIT_FINISHED,
                    rf"^{self.VM}: finished\. bicino-planet-result finished at 2026-12-01T15:36:16Z\n")]
        for gcloud, status, text in endings:
            arguments = () if status == watch_serial.EXIT_FAILED else ("--start", "0")
            self.assertEqual(self.watch(gcloud, *arguments), status)
            code, out, err = self.show()
            self.assertEqual((code, err), (status, ""))
            self.assertRegex(out, text)

    def test_the_vm_is_named_and_found_as_provision_names_it(self):
        provision = (BUILDER / "provision.sh").read_text()
        self.assertIn("name=bicino-valhalla-$job\n", provision)
        defaults = dict(re.findall(r"^(project|zone)=(\S+)$", provision, re.MULTILINE))
        gcloud = FakeGcloud(X8_CONSOLE)
        self.assertEqual(self.watch(gcloud), watch_serial.EXIT_FINISHED)
        self.assertEqual(gcloud.commands[0][4:9], [self.VM, "--zone", defaults["zone"], "--project", defaults["project"]])
        # Another VM, with no files: the lines are printed.
        gcloud = FakeGcloud("", X8_CONSOLE)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = watch_serial.main(["--instance", "some-builder", "--zone", "us-central1-a", "--project", "elsewhere",
                                      "--interval", "30", "--timeout", "45"],
                                     runner=gcloud, sleep=lambda _seconds: None, clock=self.clock)
        self.assertEqual((code, gcloud.options["timeout"]), (watch_serial.EXIT_FINISHED, 45))
        self.assertEqual(gcloud.commands[1], ["gcloud", "compute", "instances", "describe", "some-builder", "--zone",
                                              "us-central1-a", "--project", "elsewhere", "--format=value(status)"])
        self.assertEqual(out.getvalue().splitlines()[0], "2026-12-01T06:17:00Z watching some-builder in us-central1-a "
                         "of elsewhere from offset 0 until 2026-12-02T06:17:00Z, every 30 s")
        self.assertEqual(len(out.getvalue().splitlines()), 1 + 1 + 25 + 1)
        asked = len(gcloud.commands)
        for arguments in (["--job", "X8"], ["--job", "x8 --zone=elsewhere"], ["--job", "x8", "--instance", "other"], [],
                          ["--job", "x8", "--interval", "1"], ["--job", "x8", "--max-failed-reads", "0"],
                          ["--job", "x8", "--start", "-200"], ["--job", "x8", "--max-hours", "0"],
                          ["--job", "x8", "--deadline", "2026-12-01T19:30"], ["--job", "x8", "--deadline", "tonight"],
                          ["--job", "x8", "--deadline", "2026-12-01T19:30:00Z", "--max-hours", "3"], ["--show"]):
            with self.subTest(arguments=arguments), contextlib.redirect_stderr(io.StringIO()), \
                    self.assertRaises(SystemExit) as refused:
                watch_serial.main(arguments, runner=gcloud)
            self.assertEqual(refused.exception.code, 2)
        self.assertEqual(len(gcloud.commands), asked)


class QualificationTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        units = [{"code": f"U{number:02}", "state": "routed"} for number in range(281)]
        units += [{"code": code, "state": "needs-review"} for code in qualification.KNOWN_AUDIT_EXCEPTIONS]
        self.write("smoke", {"probes": [{"name": "Dubai", "passed": True}] * 17}, 0)
        self.write("cross-border", {"probes": [{"name": "Berg", "passed": True}] * 4}, 0)
        self.write("audit", {"units": units}, 2)
        self.write("profiles", {"probes": [{}] * 5, "failures": []}, 0)

    def write(self, name, report, code):
        if report is not None:
            (self.directory / f"{name}.json").write_text(json.dumps(report))
        codes = self.directory / "exit-codes.txt"
        kept = [line for line in (codes.read_text().splitlines() if codes.exists() else []) if not line.startswith(name + " ")]
        codes.write_text("\n".join([*kept, f"{name} {code}"]) + "\n")

    def test_the_known_planet_exceptions_qualify(self):
        self.assertEqual(len(qualification.KNOWN_AUDIT_EXCEPTIONS), 17)
        summary = qualification.summarize(self.directory, "ungraded")
        self.assertTrue(summary["passed"])
        self.assertEqual((summary["checks"]["audit"]["routed"], summary["checks"]["audit"]["units"]), (281, 298))
        self.assertEqual((summary["checks"]["smoke"]["routed"], summary["checks"]["cross-border"]["probes"]), (17, 4))
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(qualification.main(["--dir", str(self.directory), "--label", "ungraded"]), 0)
        self.assertEqual(json.loads((self.directory / "summary.json").read_text()), summary)

    def test_a_unit_that_stops_routing_fails_the_audit(self):
        units = json.loads((self.directory / "audit.json").read_text())["units"]
        units[0]["state"] = "needs-review"
        units[-1]["state"] = "routed"
        self.write("audit", {"units": units}, 2)
        audit = qualification.summarize(self.directory, "graded")["checks"]["audit"]
        self.assertEqual((audit["passed"], audit["unexpected"]), (False, ["U00"]))
        self.assertEqual(audit["knownExceptionsNowRouting"], [units[-1]["code"]])
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(qualification.main(["--dir", str(self.directory), "--label", "graded"]), 1)

    def test_failed_missing_and_crashed_checks_do_not_qualify(self):
        self.write("smoke", {"probes": [{"name": "Dubai", "passed": True}, {"name": "Hatta", "passed": False}]}, 1)
        self.assertEqual(qualification.summarize(self.directory, "ungraded")["checks"]["smoke"]["failed"], ["Hatta"])
        self.write("smoke", {"probes": [{"name": "Dubai", "passed": True}]}, 125)
        self.assertFalse(qualification.summarize(self.directory, "ungraded")["checks"]["smoke"]["passed"])
        (self.directory / "profiles.json").write_text("")
        profiles = qualification.summarize(self.directory, "ungraded")["checks"]["profiles"]
        self.assertEqual((profiles["passed"], profiles["error"]), (False, "the check left no report"))
        self.write("profiles", {"probes": [{}], "failures": ["no pair produced different road and gravel geometry"]}, 1)
        self.assertFalse(qualification.summarize(self.directory, "ungraded")["checks"]["profiles"]["passed"])
        self.write("audit", {"units": []}, 0)
        self.assertFalse(qualification.summarize(self.directory, "ungraded")["checks"]["audit"]["passed"])

    def test_a_sample_runs_only_the_smoke_probes(self):
        for name in ("cross-border", "audit", "profiles"):
            (self.directory / f"{name}.json").unlink()
        (self.directory / "exit-codes.txt").write_text("smoke 0\n")
        summary = qualification.summarize(self.directory, "graded", sample=True)
        self.assertTrue(summary["passed"] and summary["sample"])
        self.assertEqual(summary["checks"]["audit"], {"skipped": "not run on a city sample"})
        self.assertFalse(qualification.summarize(self.directory, "graded")["passed"])


class ScriptTests(unittest.TestCase):
    def test_every_script_parses_and_is_executable(self):
        self.assertGreaterEqual(len(SHELL_SCRIPTS), 14)
        for script in SHELL_SCRIPTS:
            with self.subTest(script=script.name):
                subprocess.run(["bash", "-n", str(script)], check=True)
                if script.name != "config.sh":
                    self.assertTrue(script.stat().st_mode & stat.S_IXUSR, script.name)
        for tool in ("chain_state.py", "run_stage.py", "builder_status.py", "qualification.py", "rehearse.py",
                     "elevation_cache.py", "watch_serial.py"):
            self.assertTrue((BUILDER / tool).stat().st_mode & stat.S_IXUSR, tool)

    @unittest.skipUnless(shutil.which("shellcheck") or os.environ.get("BICINO_REQUIRE_SHELLCHECK"),
                         "shellcheck is not installed")
    def test_shellcheck_finds_nothing(self):
        checked = subprocess.run(["shellcheck", "--external-sources", "--source-path", str(BUILDER),
                                  *map(str, SHELL_SCRIPTS)], capture_output=True, text=True)
        self.assertEqual(checked.returncode, 0, checked.stdout + checked.stderr)

    def test_docker_only_ever_mounts_absolute_paths(self):
        # On 2026-11-25 Docker took build/planet/valhalla_tiles.tar for a volume name.
        absolute = re.compile(r'"\$(BICINO_[A-Z_]+|archive|out|elevation)[/:"]')
        mounts = 0
        for script in SHELL_SCRIPTS:
            for source in re.findall(r"(?<!printf )(?:-v|--volume)\s+(\"\S+)", script.read_text()):
                # rehearse.sh takes only absolute paths for its root and its directory of packed tiles.
                if source.startswith("/var/run/docker.sock") or source in ('"$root:$root"', '"$directory:$directory")'):
                    continue
                mounts += 1
                self.assertRegex(source, absolute, f"{script.name}: {source}")
        self.assertGreaterEqual(mounts, 12)
        for script in sorted((BUILDER / "stages").glob("*.sh")):
            text = script.read_text()
            self.assertNotRegex(text, r"(?m)^\s*cd [^\"$(]", script.name)
            self.assertIn('. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/config.sh"', text, script.name)
            self.assertIn("set -euo pipefail", text, script.name)

    def source_config(self, command, **environment):
        return subprocess.run(["bash", "-c", f'. "{BUILDER}/config.sh"; {command}'], capture_output=True, text=True,
                              env={"PATH": os.environ["PATH"], **environment})

    def test_the_scratch_path_must_be_absolute(self):
        relative = self.source_config("echo unreachable", BICINO_SCRATCH="scratch")
        self.assertEqual((relative.returncode, relative.stdout), (64, ""))
        self.assertIn("absolute", relative.stderr)
        default = self.source_config('echo "$BICINO_CHAIN $BICINO_LOGS"')
        self.assertEqual(default.stdout.split(), ["/srv/bicino-routing-scratch/export/chain",
                                                  "/srv/bicino-routing-scratch/export/logs"])

    def test_the_env_file_is_read_not_run(self):
        with tempfile.TemporaryDirectory() as directory:
            env = Path(directory) / "builder.env"
            env.write_text("# a run\nBICINO_SAMPLE_CITY=New York\nBICINO_OPENING_RADIUS=400\n")
            loaded = self.source_config('echo "$BICINO_SAMPLE_CITY|$BICINO_OPENING_RADIUS|$(bicino_graded_name)"',
                                        BICINO_SCRATCH=directory, BICINO_OPENING_RADIUS="200")
            self.assertEqual(loaded.stdout.strip(), "New York|400|opened-400")
            env.write_text("BICINO_OPENING_RADIUS=400\nBICINO_TERRAIN=usgs-3dep-13,nrcan-mrdem-30\n")
            hybrid = self.source_config('echo "$(bicino_graded_name)|$BICINO_ELEVATION|$BICINO_ELEVATION_OPENED|'
                                        '$BICINO_ELEVATION_TERRAIN"; bicino_is_hybrid', BICINO_SCRATCH=directory)
            self.assertEqual((hybrid.returncode, hybrid.stdout.strip()),
                             (0, f"usgs-3dep-13+nrcan-mrdem-30-over-opened-400|{directory}/elevation|"
                                 f"{directory}/elevation-opened|{directory}/elevation-terrain"))
            for line in ("BICINO_PLANET_DATE=$(touch pwned)", "PATH=/tmp", "BICINO_X='quoted'", "echo hello"):
                env.write_text(line + "\n")
                rejected = self.source_config("echo unreachable", BICINO_SCRATCH=directory)
                self.assertEqual((rejected.returncode, rejected.stdout), (64, ""), line)
            self.assertFalse((Path(directory) / "pwned").exists())

    def test_a_run_is_validated_before_any_stage_works(self):
        with tempfile.TemporaryDirectory() as directory:
            routing = Path(directory) / "tools" / "repo" / "map-platform" / "routing"
            (routing / "releases").mkdir(parents=True)
            (routing / "releases" / "elevation-cache-2026-11-26.json").write_text("{}")
            # The terrain sources a run names are checked against this checkout's list.
            listed = json.loads((ROUTING / "elevation-sources.json").read_text())["terrain"]
            for name in ["build_elevation.py", "elevation-sources.json",
                         *(source[kind] for source in listed for kind in ("catalog", "area"))]:
                (routing / name).symlink_to(ROUTING / name)
            kept = "BICINO_OPENING_RADIUS=400\nBICINO_ELEVATION_CACHE=elevation-cache-2026-11-26.json\n"
            sample = ("BICINO_SAMPLE_CITY=Berlin\n"
                      "BICINO_SAMPLE_REGION_URL=https://download.geofabrik.de/europe/germany/berlin-latest.osm.pbf\n")
            cases = {"BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\n": 0,
                     # Kept tiles: a record of this checkout, for a graded run; only a rehearsal asks elsewhere than Google.
                     "BICINO_PLANET_DATE=261116\n" + kept: 0,
                     "BICINO_PLANET_DATE=261116\nBICINO_ELEVATION_CACHE=elevation-cache-2026-11-26.json\n": 1,
                     "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_ELEVATION_CACHE=elevation-cache-2099.json\n": 1,
                     "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_ELEVATION_CACHE=../builder.env\n": 1,
                     "BICINO_PLANET_DATE=261116\n" + kept + "BICINO_ELEVATION_CACHE_ENDPOINT=http://127.0.0.1:8123\n": 1,
                     sample + kept + "BICINO_ELEVATION_CACHE_ENDPOINT=http://127.0.0.1:8123\n": 0,
                     sample + kept + "BICINO_ELEVATION_CACHE_ENDPOINT=http://tiles.example:8123\n": 1,
                     sample + "BICINO_OPENING_RADIUS=400\nBICINO_ELEVATION_CACHE_ENDPOINT=http://127.0.0.1:8123\n": 1,
                     # Terrain files come from the bucket the list names, a rehearsal's stand-in, or the origins.
                     sample + "BICINO_OPENING_RADIUS=400\nBICINO_TERRAIN_MIRROR_ENDPOINT=http://127.0.0.1:8123\n": 0,
                     sample + "BICINO_OPENING_RADIUS=400\nBICINO_TERRAIN_MIRROR_ENDPOINT=http://mirror.example:8123\n": 1,
                     "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN_MIRROR_ENDPOINT=http://127.0.0.1:8123\n": 1,
                     "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN_MIRROR_ENDPOINT=none\n": 0,
                     "BICINO_PLANET_DATE=261116\n": 0,
                     "BICINO_PLANET_DATE=2026-11-16\n": 1,
                     "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=4e2\n": 1,
                     # Terrain: every source of the list, in its order, over opened tiles.
                     "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN=usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127\n": 0,
                     "BICINO_PLANET_DATE=261116\nBICINO_TERRAIN=usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127\n": 1,
                     "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN=usgs-3dep-13\n": 1,
                     "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN=usgs-3dep-13,nrcan-mrdem-30\n": 1,
                     "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN=nrcan-mrdem-30,usgs-3dep-13\n": 1,
                     "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN=other-dtm\n": 1,
                     "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN=USGS 3DEP\n": 1,
                     "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN=usgs-3dep-13,\n": 1,
                     "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN=usgs-3dep-13 nrcan-mrdem-30\n": 1,
                     "BICINO_PLANET_DATE=261116\nBICINO_MAP_PLATFORM_IMAGE=ghcr.io/seichris/open-bike-computer-map-platform:latest\n": 1,
                     "BICINO_SAMPLE_CITY=Berlin\n": 1,
                     "BICINO_SAMPLE_CITY=Berlin\nBICINO_SAMPLE_REGION_URL=https://download.geofabrik.de/europe/germany/berlin-latest.osm.pbf\n": 0,
                     # A sample as of a planet snapshot names it as the planet date.
                     "BICINO_SAMPLE_CITY=Berlin\nBICINO_SAMPLE_REGION_URL=https://download.geofabrik.de/europe/germany/berlin/berlin-261101.osm.pbf\nBICINO_PLANET_DATE=261116\n": 0,
                     "BICINO_SAMPLE_CITY=Berlin\nBICINO_SAMPLE_REGION_URL=https://download.geofabrik.de/europe/germany/berlin/berlin-261101.osm.pbf\nBICINO_PLANET_DATE=2026-11-16\n": 1}
            for env, expected in cases.items():
                (Path(directory) / "builder.env").write_text(env)
                checked = self.source_config("bicino_validate_run", BICINO_SCRATCH=directory)
                self.assertEqual(checked.returncode, expected, env + checked.stderr)
            # setup.sh and every stage validate the run, so a wrong terrain value stops before any stage works.
            (Path(directory) / "builder.env").write_text(
                "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN=usgs-3dep-13\n")
            wrong = self.source_config("bicino_validate_run", BICINO_SCRATCH=directory)
            self.assertIn("elevation-sources.json holds usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127, not BICINO_TERRAIN=usgs-3dep-13",
                          wrong.stderr)
            setup = (BUILDER / "setup.sh").read_text()
            self.assertLess(setup.index('(. "$builder/config.sh" && bicino_validate_run)'),
                            setup.index('sudo "$builder/install-chain.sh"'))
            for stage in sorted((BUILDER / "stages").glob("*.sh")):
                self.assertIn("\nbicino_validate_run\n", stage.read_text(), stage.name)
            # A source the list holds back is left out of the run: it names the others, and one that names
            # the held source too never starts. The checked-in list holds none back since 2026-12-01.
            held = json.loads((ROUTING / "elevation-sources.json").read_text())
            held["terrain"][-1]["heldBack"] = "test"
            (routing / "elevation-sources.json").unlink()
            (routing / "elevation-sources.json").write_text(json.dumps(held))
            others = ",".join(source["id"] for source in held["terrain"][:-1])
            for named, expected in ((others, 0), (TERRAIN_IDS, 1)):
                (Path(directory) / "builder.env").write_text(
                    f"BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN={named}\n")
                checked = self.source_config("bicino_validate_run", BICINO_SCRATCH=directory)
                self.assertEqual(checked.returncode, expected, named + checked.stderr)
            self.assertIn(f"elevation-sources.json holds {others}, not BICINO_TERRAIN={TERRAIN_IDS}", checked.stderr)
            # A list that cannot be read stops the run too.
            (routing / "elevation-sources.json").unlink()
            unread = self.source_config("bicino_validate_run", BICINO_SCRATCH=directory)
            self.assertEqual(unread.returncode, 1)
            self.assertIn("cannot read the terrain sources", unread.stderr)
            # Without an id every run would give its containers the same names.
            (Path(directory) / "builder.env").write_text("BICINO_PLANET_DATE=261116\n")
            (Path(directory) / "bin").mkdir()
            (Path(directory) / "bin" / "bash").symlink_to(shutil.which("bash"))
            no_cksum = self.source_config("bicino_validate_run", BICINO_SCRATCH=directory, PATH=f"{directory}/bin")
            self.assertEqual(no_cksum.returncode, 1, no_cksum.stderr)
            self.assertIn("cksum gave no id", no_cksum.stderr)

    def run_stage_script(self, directory, env, stage, script, *arguments):
        """Run a real stage script with stand-ins for Docker and the GNU tools; returns it and Docker's calls.

        The stand-in Docker's host holds a container as a file of its name in
        ROOT/docker-host, with the container's label in it.
        """
        root = Path(directory)
        (root / "tools" / "repo" / "map-platform").mkdir(parents=True, exist_ok=True)
        routing = root / "tools" / "repo" / "map-platform" / "routing"
        if not routing.exists():
            routing.symlink_to(ROUTING)
        (root / "builder.env").write_text(env)
        tools = root / "bin"
        tools.mkdir(exist_ok=True)
        (root / "docker-host").mkdir(exist_ok=True)
        calls = root / "docker.txt"
        calls.write_text("")
        # The stand-in Docker lists its containers by their whole label and removes those it is
        # told to. It writes the manifest of every tile set it is given a directory for, and a
        # gate summary that meets the targets.
        (tools / "docker").write_text(f'''#!/bin/bash
echo "$*" >> "{calls}"
if [ "$1 $2 $3" = "ps -aq --filter" ]; then
  for file in "{root}/docker-host"/*; do
    if [ -f "$file" ] && [ "label=$(cat "$file")" = "$4" ]; then basename "$file"; fi
  done
fi
if [ "$1" = rm ]; then
  shift
  for name in "$@"; do rm -f "{root}/docker-host/$name"; done
fi
[ "$1" = run ] || exit 0
while [ $# -gt 0 ]; do
  if [ "$1" = -v ]; then
    case "$2" in
      *:/terrain) echo '{{}}' > "${{2%%:*}}/terrain-manifest.json" ;;
      */export/evidence/gate:/out) echo '{{"failures": {{}}}}' > "${{2%%:*}}/gate-summary.json" ;;
      */export/evidence/terrain-scan:/out) echo '# Terrain scan' > "${{2%%:*}}/terrain-report.md" ;;
      *:/crossings) echo '{{"fixedSites": 2, "waysChanged": 1, "piecesGradedFromEnds": 3, "stage": {{"terrainCells": 1, "blocks": 1, "sitesFound": {{"untagged": 2}}}}}}' > "${{2%%:*}}/crossings.json"; : > "${{2%%:*}}/fixed-sites.json.gz" ;;
      *:/raw|*:/out|*:/opened) echo '{{}}' > "${{2%%:*}}/elevation-manifest.json" ;;
    esac
  fi
  shift
done
''')
        for name in ("sha256sum", "du"):
            (tools / name).write_text('#!/bin/bash\necho "$0 $*"\n')
        for tool in tools.iterdir():
            tool.chmod(0o755)
        ran = subprocess.run(["bash", str(BUILDER / "stages" / script), *arguments], capture_output=True, text=True,
                             env={"PATH": f"{tools}:{os.environ['PATH']}", "BICINO_SCRATCH": str(root),
                                  "BICINO_STAGE": stage})
        return ran, calls.read_text()

    def run_elevation_stage(self, directory, env):
        """Run the real elevation stage; returns it and the containers the stand-in Docker was told to run."""
        ran, calls = self.run_stage_script(directory, env, "elevation", "elevation.sh")
        return ran, [line for line in calls.splitlines() if line.startswith("run ")]

    def run_id(self, root):
        return self.source_config('echo "$BICINO_RUN_ID"', BICINO_SCRATCH=str(root)).stdout.strip()

    def test_the_run_id_is_the_checksum_of_the_scratch_path(self):
        # The builder's own. cksum is POSIX, so a laptop gives the same.
        self.assertEqual(self.source_config('echo "$BICINO_RUN_ID"').stdout.strip(), "667907303")
        self.assertEqual(self.run_id("/srv/bicino-routing-scratch/"), "667907303")
        others = [self.run_id(root) for root in ("/srv/bicino-routing-scratch-2", "/srv/scratch/a", "/srv/scratch/b",
                                                 "/srv/scratch/a b")]
        self.assertEqual(len({"667907303", *others}), 5)
        for run_id in others:
            # Fit for the end of a container's name, a network's and a host name.
            self.assertRegex(run_id, r"^[0-9]{1,10}$")

    def test_every_container_and_network_of_a_stage_names_its_scratch_root(self):
        label = '--label "bicino.stage=$BICINO_STAGE@$BICINO_SCRATCH"'
        labelled, naming = 0, set()
        for script in [BUILDER / "config.sh", *sorted((BUILDER / "stages").glob("*.sh"))]:
            text = script.read_text()
            # A command with the lines it continues on.
            for command in text.replace("\\\n", " ").splitlines():
                if re.search(r"\bdocker (run|network create)\b", command) and not command.lstrip().startswith("#"):
                    self.assertIn(label, command, f"{script.name}: {command.strip()[:70]}")
                    labelled += 1
            if "--name " in text or "docker network create" in text:
                naming.add(script.name)
        # Twelve containers and the networks of the gate, the profile probe and the terrain scan.
        self.assertEqual(labelled, 14)
        # test_two_scratch_roots_share_no_container_name_network_or_label runs each of these.
        self.assertEqual(naming, {script for _, script, *_ in self.NAMING_STAGES})

    NAMING_STAGES = (("elevation", "elevation.sh"), ("qualify-graded", "qualify.sh", "graded"), ("gate", "gate.sh"),
                     ("terrain-scan", "terrain-scan.sh"))

    def built_scratch(self, directory):
        """A scratch root that holds what the gate and the terrain scan ask of the builds before them."""
        root = Path(directory).resolve()
        for label in ("ungraded", "graded"):
            (root / "build" / f"planet-{label}").mkdir(parents=True)
            (root / "build" / f"planet-{label}" / "manifest.json").write_text('{"builder": {}}')
        for name, manifest in (("elevation-terrain", "terrain-manifest.json"), ("elevation-opened", "elevation-manifest.json"),
                               ("elevation", "elevation-manifest.json")):
            (root / name).mkdir(exist_ok=True)
            (root / name / manifest).write_text("{}")
        (root / "elevation-terrain" / "cells.txt").write_text(f"N40W080 {'0' * 64}\n")
        return root

    def test_two_scratch_roots_share_no_container_name_network_or_label(self):
        seen = []
        with tempfile.TemporaryDirectory() as first, tempfile.TemporaryDirectory() as second:
            for directory in (first, second):
                root = self.built_scratch(directory)
                run_id = self.run_id(root)
                calls = ""
                for stage, script, *arguments in self.NAMING_STAGES:
                    env = TERRAIN_ENV if stage == "terrain-scan" else GRADED_ENV
                    ran, called = self.run_stage_script(root, env, stage, script, *arguments)
                    calls += called
                    if script == "qualify.sh":
                        # The planet's checks, the profile probe last. The stand-in probes
                        # reported nothing, so qualification.py then fails the stage.
                        self.assertIn("== profiles exit=0", ran.stdout, ran.stdout + ran.stderr)
                    else:
                        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
                lines = calls.splitlines()
                names = docker_values(calls, "--name")
                self.assertEqual(names, {f"bicino-elevation-{run_id}", f"bicino-profiles-graded-{run_id}",
                                         f"bicino-gate-ungraded-{run_id}", f"bicino-gate-graded-{run_id}",
                                         f"bicino-scan-graded-{run_id}"})
                networks = docker_values(calls, "--network") - {"none"}
                self.assertEqual(networks, {f"bicino-profiles-graded-{run_id}", f"bicino-gate-{run_id}",
                                            f"bicino-scan-{run_id}"})
                # Nothing is created or removed by a name that is not the run's own.
                self.assertEqual({line.split()[-1] for line in lines if line.startswith("network ")}, networks)
                removed = {name for line in lines if line.startswith("rm -f ") for name in line.split()[2:]}
                self.assertEqual(removed, {f"bicino-elevation-{run_id}", f"bicino-profiles-graded-{run_id}"})
                # Every container says which stage of which scratch root it is, and only such are looked for.
                labels = docker_values(calls, "--label")
                self.assertEqual(labels, {f"bicino.stage={stage}@{root}" for stage, *_ in self.NAMING_STAGES})
                self.assertEqual(calls.split().count("--label"),
                                 sum(line.startswith(("run ", "network create ")) for line in lines))
                filters = docker_values(calls, "--filter")
                self.assertEqual(filters, {f"label=bicino.stage=gate@{root}", f"label=bicino.stage=terrain-scan@{root}"})
                # On its run's own network a service answers to the same name in every run.
                self.assertEqual(docker_values(calls, "--network-alias"),
                                 {"bicino-gate-ungraded", "bicino-gate-graded", "bicino-profiles-graded",
                                  "bicino-scan-graded"})
                self.assertIn("/routing/terrain_artifacts.py roads --dir /out --url http://bicino-scan-graded:8002", calls)
                self.assertIn("--ungraded http://bicino-gate-ungraded:8002 --graded opened-400=http://bicino-gate-graded:8002",
                              calls)
                self.assertIn("/mp/routing/probe_profiles.py --origin http://bicino-profiles-graded:8002", calls)
                seen.append(names | networks | labels | filters)
        self.assertEqual(seen[0] & seen[1], set())

    def test_only_a_sample_scans_terrain_tiles_that_list_no_cell(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.built_scratch(directory)
            (root / "elevation-terrain" / "cells.txt").write_text("")
            planet, _ = self.run_stage_script(root, TERRAIN_ENV, "terrain-scan", "terrain-scan.sh")
            self.assertEqual(planet.returncode, 1)
            self.assertIn("cells.txt lists no cell", planet.stderr)
            sample = ("BICINO_SAMPLE_CITY=Buenos Aires\nBICINO_SAMPLE_REGION_URL="
                      "https://download.geofabrik.de/south-america/argentina-latest.osm.pbf\n"
                      f"BICINO_OPENING_RADIUS=400\nBICINO_TERRAIN={TERRAIN_IDS}\n")
            ran, calls = self.run_stage_script(root, sample, "terrain-scan", "terrain-scan.sh")
            self.assertNotIn("lists no cell", ran.stderr)
            self.assertIn("/routing/terrain_artifacts.py scan --terrain /terrain", calls)
            (root / "elevation-terrain" / "cells.txt").unlink()
            missing, _ = self.run_stage_script(root, sample, "terrain-scan", "terrain-scan.sh")
            self.assertEqual(missing.returncode, 1)
            self.assertIn("no cells.txt", missing.stderr)

    def test_the_gate_removes_no_container_but_its_own(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.built_scratch(directory)
            # Services a killed gate of this run left, another run's on the same Docker host, in
            # a directory whose path begins with this run's, and one that a checkout from before
            # the label named the scratch root started.
            (root / "docker-host").mkdir()
            for name, label in (("mine-1", f"gate@{root}"), ("mine-2", f"gate@{root}"), ("theirs", f"gate@{root}-2"),
                                ("unnamed", "gate"), ("my-elevation", f"elevation@{root}")):
                (root / "docker-host" / name).write_text(f"bicino.stage={label}")
            ran, calls = self.run_stage_script(root, GRADED_ENV, "gate", "gate.sh")
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertIn("rm -f mine-1 mine-2\n", calls)
            self.assertEqual(sorted(path.name for path in (root / "docker-host").iterdir()),
                             ["my-elevation", "theirs", "unnamed"])

    def test_the_elevation_stage_removes_no_container_but_its_own(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            mine, theirs = self.run_id(root), self.run_id(f"{root}-2")
            # What a killed attempt of this run left, another run's container on the same
            # Docker host, and one that a checkout from before the names had an id started.
            (root / "docker-host").mkdir()
            for name in (f"bicino-elevation-{mine}", f"bicino-elevation-{theirs}", "bicino-elevation"):
                (root / "docker-host" / name).touch()
            ran, runs = self.run_elevation_stage(root, GRADED_ENV)
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertEqual(sorted(path.name for path in (root / "docker-host").iterdir()),
                             sorted(["bicino-elevation", f"bicino-elevation-{theirs}"]))
            self.assertIn(f" --name bicino-elevation-{mine} ", runs[0])
            self.assertIn(f" --label bicino.stage=elevation@{root} ", runs[0])

    def test_the_elevation_stage_builds_the_hybrid_only_for_a_terrain_source(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            plain, runs = self.run_elevation_stage(root, "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\n")
            self.assertEqual(plain.returncode, 0, plain.stdout + plain.stderr)
            self.assertEqual(len(runs), 1)
            self.assertNotIn("terrain", runs[0])
            self.assertFalse((root / "elevation-terrain").exists())
            # Hong Kong's tiles are kept in the bucket alone, so a run may not read every file from its origin.
            told, runs = self.run_elevation_stage(
                root, "BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN=usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127\n"
                      "BICINO_TERRAIN_MIRROR_ENDPOINT=none\n")
            self.assertEqual((told.returncode, runs), (1, []))
            self.assertIn("BICINO_TERRAIN_MIRROR_ENDPOINT=none cannot read cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127: their tiles are "
                          "kept in the bucket alone", told.stderr)
            # A sample reads a stand-in for the bucket, which holds none of Berlin's files.
            (root / "bucket").mkdir()
            server, endpoint = rehearse.serve_bucket(root / "bucket", "bicino-routing-elevation")
            self.addCleanup(server.server_close)
            self.addCleanup(server.shutdown)
            hybrid, runs = self.run_elevation_stage(root, self.BERLIN + f"BICINO_TERRAIN=usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127\n"
                                                    f"BICINO_TERRAIN_MIRROR_ENDPOINT={endpoint}\n")
            self.assertEqual(hybrid.returncode, 0, hybrid.stdout + hybrid.stderr)
            self.assertIn("terrain source usgs-3dep-13: 955 cells", hybrid.stdout)
            self.assertIn("terrain source nrcan-mrdem-30: 2480 cells", hybrid.stdout)
            self.assertIn("terrain source sonny-dtm-europe-1s-v25: 848 cells", hybrid.stdout)
            self.assertIn("terrain source linz-nz-lidar-1m-dem: 60 cells", hybrid.stdout)
            self.assertIn("terrain source cedd-hk-lidar-dtm-2020: 2 cells", hybrid.stdout)
            self.assertIn("terrain source gsi-japan-dem5a-dem10b-20261127: 122 cells", hybrid.stdout)
            self.assertIn(f"-v {root}/elevation-opened:/opened -v {root}/elevation-terrain:/terrain", runs[0])
            self.assertIn("/routing/build_elevation.py --raw /raw --out /out --opening-radius 400 "
                          "--terrain-sources /routing/elevation-sources.json --terrain /terrain --opened /opened "
                          "--terrain-files /terrain-files --jobs 20", runs[0])
            for manifest in ("elevation-raw/elevation-manifest.json", "elevation/elevation-manifest.json",
                             "elevation-opened/elevation-manifest.json", "elevation-terrain/terrain-manifest.json"):
                self.assertIn(f"sha256sum {root}/{manifest}", hybrid.stdout)
            # The build uses every source of the list. A run that names another one, only some of them or
            # another order stops before anything is built.
            for named in ("other-dtm", "usgs-3dep-13", "usgs-3dep-13,nrcan-mrdem-30", "usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25",
                          "nrcan-mrdem-30,usgs-3dep-13,sonny-dtm-europe-1s-v25"):
                unknown, runs = self.run_elevation_stage(
                    root, f"BICINO_PLANET_DATE=261116\nBICINO_OPENING_RADIUS=400\nBICINO_TERRAIN={named}\n")
                self.assertEqual((unknown.returncode, runs), (1, []), named)
                self.assertIn(f"elevation-sources.json holds usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127, not BICINO_TERRAIN={named}",
                              unknown.stderr)

    def test_the_elevation_stage_fetches_terrain_files_from_their_bucket_copy_first(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            # The stand-in bucket holds none of Sonny's files: each is left to the build to read from Drive.
            (root / "bucket").mkdir()
            server, endpoint = rehearse.serve_bucket(root / "bucket", "bicino-routing-elevation")
            self.addCleanup(server.server_close)
            self.addCleanup(server.shutdown)
            ran, runs = self.run_elevation_stage(
                root, self.BERLIN + f"BICINO_TERRAIN=usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127\nBICINO_TERRAIN_MIRROR_ENDPOINT={endpoint}\n")
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            # Berlin's cells and the ring the blend reads, all Sonny's.
            self.assertIn("terrain files: 9 in the bucket copies, 0 here already, 9 to fetch", ran.stdout)
            self.assertIn("the bucket holds no terrain-sources/sonny-dtm-europe-1s-v25/N52E013.zip", ran.stdout)
            self.assertLess(ran.stdout.index("terrain files: fetch exit=3"), ran.stdout.index("attempt=1 start="))
            self.assertIn(f"-v {root}/elevation-terrain-files:/terrain-files:ro ", runs[0])
            self.assertIn("--terrain /terrain --opened /opened --terrain-files /terrain-files --jobs 20", runs[0])
            # Hong Kong's tiles are kept in the bucket alone: when they cannot be fetched, the stage stops before
            # the build, which would fail their cells after every other.
            stopped, runs = self.run_elevation_stage(
                root, "BICINO_SAMPLE_CITY=Hong Kong\n"
                      "BICINO_SAMPLE_REGION_URL=https://download.geofabrik.de/asia/china/hong-kong-latest.osm.pbf\n"
                      f"BICINO_OPENING_RADIUS=400\nBICINO_TERRAIN=usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127\nBICINO_TERRAIN_MIRROR_ENDPOINT={endpoint}\n")
            self.assertEqual((stopped.returncode, runs), (1, []), stopped.stdout + stopped.stderr)
            self.assertIn("2 kept terrain tiles were not fetched, and no build can read them from anywhere else: "
                          "N22E113.hgt.gz N22E114.hgt.gz", stopped.stderr)
            self.assertIn("terrain tiles kept only in gs://bicino-routing-elevation were not fetched", stopped.stderr)

    BERLIN = ("BICINO_SAMPLE_CITY=Berlin\n"
              "BICINO_SAMPLE_REGION_URL=https://download.geofabrik.de/europe/germany/berlin-latest.osm.pbf\n"
              "BICINO_OPENING_RADIUS=400\n")

    def kept_tiles_scratch(self, directory, bucket="rehearsal-elevation"):
        """A scratch root whose tools hold a record of two small kept sets; returns it and the bucket's address."""
        root = Path(directory).resolve()
        routing = root / "tools" / "repo" / "map-platform" / "routing"
        (routing / "releases").mkdir(parents=True)
        for entry in ROUTING.iterdir():
            if entry.name != "releases":
                (routing / entry.name).symlink_to(entry)
        make_tile_set(root / "built" / "raw", ("N52E013", "N52E014"))
        make_tile_set(root / "built" / "opened", ("N52E013",), {"name": "grey-opening", "radiusMetres": 400.0}, b"opened")
        elevation_cache.pack(routing / "releases" / "elevation-cache-rehearsal.json", root / "bucket",
                             "rehearsal-elevation", "rehearsal",
                             [("raw", root / "built" / "raw"), ("opened-400", root / "built" / "opened")])
        server, endpoint = rehearse.serve_bucket(root / "bucket", bucket)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return root, endpoint

    KEPT_ENV = ("BICINO_SAMPLE_CITY=Berlin\n"
                "BICINO_SAMPLE_REGION_URL=https://download.geofabrik.de/europe/germany/berlin-latest.osm.pbf\n"
                "BICINO_OPENING_RADIUS=400\nBICINO_ELEVATION_CACHE=elevation-cache-rehearsal.json\n")

    def test_the_elevation_stage_restores_kept_tiles_before_it_builds(self):
        with tempfile.TemporaryDirectory() as directory:
            root, endpoint = self.kept_tiles_scratch(directory)
            ran, runs = self.run_elevation_stage(root, self.KEPT_ENV + f"BICINO_ELEVATION_CACHE_ENDPOINT={endpoint}\n")
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertLess(ran.stdout.index("cache: every kept set is restored"), ran.stdout.index("attempt=1 start="))
            # build_elevation.py still runs: it finds a receipt for every restored cell.
            self.assertEqual(len(runs), 1)
            report = json.loads((root / "export" / "evidence" / "elevation-cache.json").read_text())
            self.assertEqual({name: (entry["restored"], entry["directory"]) for name, entry in report["sets"].items()},
                             {"raw": (True, f"{root}/elevation-raw"), "opened-400": (True, f"{root}/elevation")})
            self.assertEqual(files_of(root / "elevation-raw" / "N52"), files_of(root / "built" / "raw" / "N52"))
            # The stand-in build wrote the manifests again and left the tiles alone.
            self.assertIn("raw: the tiles are the recorded ones; the build wrote the manifest again", ran.stdout)
            self.assertEqual((report["sets"]["raw"]["tilesAsRecorded"], report["sets"]["raw"]["manifestAsRecorded"]),
                             (True, False))
            # A run without a record keeps neither an earlier run's report nor what a killed restore left.
            for name in ("elevation-raw", "elevation", "elevation-opened"):
                (root / f"{name}.restoring" / "N52").mkdir(parents=True)
            plain, _ = self.run_elevation_stage(root, self.KEPT_ENV.replace("BICINO_ELEVATION_CACHE=elevation-cache-rehearsal.json\n", ""))
            self.assertEqual(plain.returncode, 0, plain.stdout + plain.stderr)
            self.assertNotIn("cache:", plain.stdout)
            self.assertFalse((root / "export" / "evidence" / "elevation-cache.json").exists())
            self.assertEqual(sorted(path.name for path in root.glob("*.restoring")), [])
        with tempfile.TemporaryDirectory() as directory:
            # Under a terrain source the opened tiles lie beside the hybrid, which is always built.
            root, endpoint = self.kept_tiles_scratch(directory)
            ran, runs = self.run_elevation_stage(root, self.KEPT_ENV + "BICINO_TERRAIN=usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127\n"
                                                 f"BICINO_ELEVATION_CACHE_ENDPOINT={endpoint}\n")
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertTrue((root / "elevation-opened" / "N52" / "N52E013.hgt.gz").exists())
            self.assertFalse((root / "elevation" / "N52").exists())
            # What a restore for a run without the terrain source left beside elevation/ is not this run's.
            (root / "elevation.restoring" / "N52").mkdir(parents=True)
            (root / "elevation-opened.restoring").mkdir()
            again, _ = self.run_elevation_stage(root, self.KEPT_ENV + "BICINO_TERRAIN=usgs-3dep-13,nrcan-mrdem-30,sonny-dtm-europe-1s-v25,linz-nz-lidar-1m-dem,cedd-hk-lidar-dtm-2020,gsi-japan-dem5a-dem10b-20261127\n"
                                                f"BICINO_ELEVATION_CACHE_ENDPOINT={endpoint}\n")
            self.assertEqual(again.returncode, 0, again.stdout + again.stderr)
            self.assertFalse((root / "elevation.restoring").exists())
            self.assertFalse((root / "elevation" / "restore.json").exists())

    def test_the_elevation_stage_builds_the_tiles_it_cannot_restore(self):
        with tempfile.TemporaryDirectory() as directory:
            # The address serves another bucket: every object is missing.
            root, endpoint = self.kept_tiles_scratch(directory, bucket="another-bucket")
            env = self.KEPT_ENV + f"BICINO_ELEVATION_CACHE_ENDPOINT={endpoint}\n"
            ran, runs = self.run_elevation_stage(root, env)
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            self.assertIn("cache: restore exit=3; building the tiles that were not restored", ran.stdout)
            self.assertEqual(len(runs), 1)
            report_path = root / "export" / "evidence" / "elevation-cache.json"
            report = json.loads(report_path.read_text())
            self.assertEqual([entry["restored"] for entry in report["sets"].values()], [False, False])
            self.assertIn("the bucket holds no rehearsal/raw-", report["sets"]["raw"]["reason"])
            # Nothing of the record reached the directories the build then wrote to.
            for name in ("elevation-raw", "elevation"):
                self.assertEqual(sorted(path.name for path in (root / name).iterdir()), ["elevation-manifest.json"])
                self.assertFalse((root / f"{name}.restoring").exists())
            # A second attempt finds the built tiles, leaves them alone and keeps why they were built.
            server, good = rehearse.serve_bucket(root / "bucket", "rehearsal-elevation")
            self.addCleanup(server.server_close)
            self.addCleanup(server.shutdown)
            again, _ = self.run_elevation_stage(root, env.replace(endpoint, good))
            self.assertEqual(again.returncode, 0, again.stdout + again.stderr)
            self.assertIn("the bucket holds no rehearsal/raw-", json.loads(report_path.read_text())["sets"]["raw"]["reason"])
            self.assertEqual(sorted(path.name for path in (root / "elevation-raw").iterdir()), ["elevation-manifest.json"])

    def test_the_crossings_stage_rewrites_the_download_offline_and_keeps_its_record(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            (root / "input").mkdir()
            (root / "input" / "planet-261116.osm.pbf").write_bytes(b"planet")
            (root / "input" / "planet-261116.osm.pbf.sha256").write_text(f"{'a' * 64}  planet-261116.osm.pbf\n")
            for name, manifest in (("elevation", "elevation-manifest.json"),
                                   ("elevation-terrain", "terrain-manifest.json")):
                (root / name).mkdir()
                (root / name / manifest).write_text("{}")
            (root / "elevation-terrain" / "cells.txt").write_text(f"N40W080 {'0' * 64}\n")
            # What a killed attempt left is removed first.
            (root / "crossings").mkdir()
            (root / "crossings" / "roads-crossings.osm.pbf").write_bytes(b"partial")
            ran, calls = self.run_stage_script(root, TERRAIN_ENV, "crossings", "crossings.sh")
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            run = next(line for line in calls.splitlines() if line.startswith("run "))
            self.assertIn("--network none", run)
            self.assertIn(f"-v {root}/input:/input:ro", run)
            self.assertIn(f"-v {root}/crossings:/crossings", run)
            self.assertIn(f"--source /input/planet-261116.osm.pbf --source-sha256 {'a' * 64}", run)
            self.assertIn("--sources /routing/elevation-sources.json", run)
            self.assertIn("--jobs 6", run)
            self.assertFalse((root / "crossings" / "roads-crossings.osm.pbf").exists())
            self.assertTrue((root / "export" / "evidence" / "crossings" / "crossings.json").exists())
            self.assertIn("crossings: 1 terrain cells, 1 blocks, found {'untagged': 2}; 2 sites fixed", ran.stdout)
            # Without the terrain tiles' cell list there is nothing to look in.
            (root / "elevation-terrain" / "cells.txt").unlink()
            missing, _ = self.run_stage_script(root, TERRAIN_ENV, "crossings", "crossings.sh")
            self.assertEqual(missing.returncode, 1)
            self.assertIn("no cells.txt", missing.stderr)
            # A planet always has terrain cells; an empty list means its terrain went missing.
            (root / "elevation-terrain" / "cells.txt").write_text("")
            empty, _ = self.run_stage_script(root, TERRAIN_ENV, "crossings", "crossings.sh")
            self.assertEqual(empty.returncode, 1)
            self.assertIn("cells.txt lists no cell", empty.stderr)
            # A city sample that no terrain source covers, such as Buenos Aires, has none and runs on.
            (root / "input" / "argentina-latest.osm.pbf").write_bytes(b"region")
            (root / "input" / "argentina-latest.osm.pbf.sha256").write_text(f"{'b' * 64}  argentina-latest.osm.pbf\n")
            (root / "input" / "sample").mkdir()
            (root / "input" / "sample" / "roads.osm.pbf").write_bytes(b"box")
            sample = ("BICINO_SAMPLE_CITY=Buenos Aires\nBICINO_SAMPLE_REGION_URL="
                      "https://download.geofabrik.de/south-america/argentina-latest.osm.pbf\n"
                      f"BICINO_OPENING_RADIUS=400\nBICINO_TERRAIN={TERRAIN_IDS}\n")
            ran, calls = self.run_stage_script(root, sample, "crossings", "crossings.sh")
            self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
            run = next(line for line in calls.splitlines() if line.startswith("run "))
            self.assertIn("--source /input/sample/roads.osm.pbf --source-sha256 ", run)

    def test_only_a_graded_build_over_terrain_reads_the_crossings(self):
        build = (BUILDER / "stages" / "build.sh").read_text()
        graded = build[build.index("  graded)\n"):build.index('  *) bicino_fail "usage: build.sh ungraded|graded" ;;')]
        self.assertIn('arguments+=(--crossings-from "$BICINO_CROSSINGS")', graded)
        self.assertLess(graded.index("if bicino_is_hybrid; then"), graded.index("--crossings-from"))
        self.assertEqual(build.count("--crossings-from"), 1)

    def test_a_terrain_source_marks_every_bridge_in_both_builds_and_the_gate_checks_it(self):
        build = (BUILDER / "stages" / "build.sh").read_text()
        rule = build.index("if bicino_is_hybrid; then\n  arguments+=(--all-bridges)\nfi")
        # After the label's own arguments, for ungraded and graded alike, and before the build runs.
        self.assertLess(build.index('*) bicino_fail "usage: build.sh ungraded|graded" ;;'), rule)
        self.assertLess(rule, build.index('python3 "$BICINO_ROUTING/build_graph.py"'))
        gate = (BUILDER / "stages" / "gate.sh").read_text()
        check = gate[gate.index("python3 - \"$BICINO_BUILD/planet-ungraded/manifest.json\""):gate.index("mkdir -p \"$out\"")]
        script = check[check.index("<<'PY'\n") + 6:check.index("\nPY\n")]
        with tempfile.TemporaryDirectory() as directory:
            manifests = []
            for name, rules in (("plain", None), ("bridges", {"sha256": "abc"}), ("bridges-too", {"sha256": "abc"})):
                path = Path(directory) / f"{name}.json"
                path.write_text(json.dumps({"builder": {"graphLua": rules}}))
                manifests.append(str(path))
            same = subprocess.run([sys.executable, "-", manifests[1], manifests[2]], input=script, capture_output=True, text=True)
            self.assertEqual(same.returncode, 0, same.stderr)
            mixed = subprocess.run([sys.executable, "-", manifests[0], manifests[1]], input=script, capture_output=True, text=True)
            self.assertNotEqual(mixed.returncode, 0)
            self.assertIn("different tagging rules", mixed.stderr)

    def test_setup_and_the_rehearsal_pass_the_terrain_source_on(self):
        setup = (BUILDER / "setup.sh").read_text()
        self.assertIn('--terrain) terrain=${2:-}; shift 2 ;;', setup)
        self.assertIn('[[ -z "$terrain" || -n "$opening_radius" ]] || fail "--terrain needs --opening-radius"', setup)
        self.assertIn('echo "BICINO_TERRAIN=$terrain"', setup)
        self.assertIn('--elevation-cache) cache=${2:-}; shift 2 ;;', setup)
        self.assertIn('[[ -z "$cache" || -n "$opening_radius" ]] || fail "--elevation-cache needs --opening-radius"', setup)
        self.assertIn('echo "BICINO_ELEVATION_CACHE=$cache"', setup)
        with tempfile.TemporaryDirectory() as directory:
            rehearse.write_env(Path(directory), "Chicago", "https://example/illinois.osm.pbf", 400, None, 4, 4,
                               "usgs-3dep-13,nrcan-mrdem-30")
            self.assertIn("BICINO_TERRAIN=usgs-3dep-13,nrcan-mrdem-30\n", (Path(directory) / "builder.env").read_text())
            rehearse.write_env(Path(directory), "Berlin", "https://example/berlin.osm.pbf", 200, None, 4, 4)
            self.assertIn("BICINO_TERRAIN=\nBICINO_ELEVATION_CACHE=\nBICINO_ELEVATION_CACHE_ENDPOINT=\n",
                          (Path(directory) / "builder.env").read_text())
            self.assertIn("BICINO_PLANET_DATE=\n", (Path(directory) / "builder.env").read_text())
            # --as-of: the sample is the map as of a planet snapshot, rewound by the download stage.
            rehearse.write_env(Path(directory), "Berlin", "https://example/berlin-261101.osm.pbf", 400, None, 4, 4,
                               planet_date="261116")
            self.assertIn("BICINO_PLANET_DATE=261116\n", (Path(directory) / "builder.env").read_text())
            download = (BUILDER / "stages" / "download.sh").read_text()
            self.assertIn('--out "$BICINO_INPUT/sample" ${BICINO_PLANET_DATE:+--as-of "$BICINO_PLANET_DATE"}', download)
            self.assertIn('"download": ("BICINO_PLANET_DATE", "BICINO_SAMPLE_CITY", "BICINO_SAMPLE_REGION_URL")',
                          (BUILDER / "chain_state.py").read_text())
            rehearse.write_env(Path(directory), "Berlin", "https://example/berlin.osm.pbf", 200, None, 4, 4,
                               cache="elevation-cache-rehearsal.json", endpoint="http://127.0.0.1:8123")
            self.assertIn("BICINO_ELEVATION_CACHE=elevation-cache-rehearsal.json\n"
                          "BICINO_ELEVATION_CACHE_ENDPOINT=http://127.0.0.1:8123\n",
                          (Path(directory) / "builder.env").read_text())

    def test_setup_masks_package_upgrades_before_it_installs_anything(self):
        setup = (BUILDER / "setup.sh").read_text()
        mask = setup.index("systemctl mask --now apt-daily.timer apt-daily-upgrade.timer")
        self.assertLess(mask, setup.index("apt-get"))
        self.assertLess(mask, setup.index("install-chain.sh"))
        self.assertIn("apt-daily.service apt-daily-upgrade.service unattended-upgrades.service", setup)
        self.assertIn("$nrconf{restart} = 'l';", setup)
        self.assertIn("is not masked", (BUILDER / "install-chain.sh").read_text())


class CloudScriptTests(unittest.TestCase):
    """provision.sh and teardown.sh against a gcloud that only records its calls."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.directory = Path(directory.name)
        self.calls = self.directory / "calls.txt"
        gcloud = self.directory / "gcloud"
        gcloud.write_text(f'#!/bin/bash\necho "$*" >> "{self.calls}"\n'
                          f'case "$*" in *" list "*) cat "{self.directory}/left" 2>/dev/null; exit "${{LIST_STATUS:-0}}";;\n'
                          f'  *"service-accounts describe"*) exit "${{ACCOUNT_MISSING:-1}}";;\n'
                          f'  *add-iam-policy-binding*) exit "${{GRANT_STATUS:-0}}";; esac\n')
        gcloud.chmod(0o755)
        self.key = self.directory / "job.pub"
        self.key.write_text("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHh6X2Lu1ulBCwpzdwyYyqDhKH0LWrDbC6i7LmmQVY8m job\n")

    def run_script(self, script, *arguments, **environment):
        return subprocess.run([str(BUILDER / script), *arguments], capture_output=True, text=True,
                              env={"PATH": f"{self.directory}:/usr/bin:/bin", **environment})

    def gcloud_calls(self):
        return self.calls.read_text().splitlines() if self.calls.exists() else []

    def test_the_plan_creates_nothing(self):
        planned = self.run_script("provision.sh", "--job", "r400-261116", "--ssh-source", "203.0.113.7/32",
                                  "--ssh-key", str(self.key))
        self.assertEqual(planned.returncode, 0, planned.stderr)
        self.assertEqual(self.gcloud_calls(), [])
        self.assertIn("plan only: nothing was created", planned.stdout)
        self.assertEqual(planned.stdout.count("+ gcloud compute"), 4)
        deleted = self.run_script("teardown.sh", "--job", "r400-261116")
        self.assertEqual((deleted.returncode, self.gcloud_calls()), (0, []))
        self.assertIn("plan only: nothing was deleted", deleted.stdout)

    def test_the_builder_is_alone_short_lived_and_holds_no_credentials(self):
        created = self.run_script("provision.sh", "--job", "r400-261116", "--ssh-source", "203.0.113.7/32",
                                  "--ssh-key", str(self.key), "--create")
        self.assertEqual(created.returncode, 0, created.stderr)
        network, subnet, firewall, instance, _describe = self.gcloud_calls()
        name = "bicino-valhalla-r400-261116"
        self.assertTrue(network.startswith(f"compute networks create {name} "))
        self.assertIn(f"--network={name}", subnet)
        self.assertIn("--allow=tcp:22 --source-ranges=203.0.113.7/32", firewall)
        for flag in (f"--subnet={name}", "--machine-type=c4-highmem-24-lssd", "--max-run-duration=24h",
                     "--instance-termination-action=DELETE", "--no-service-account", "--no-scopes",
                     "--image-family=ubuntu-2404-lts-amd64", "--metadata=ssh-keys=bicino:ssh-ed25519 "):
            self.assertIn(flag, instance)

    def test_a_builder_that_restores_kept_tiles_may_read_storage_and_nothing_else(self):
        reader = "bicino-routing-builder@chiho-prod.iam.gserviceaccount.com"
        created = self.run_script("provision.sh", "--job", "r400-261116", "--ssh-source", "203.0.113.7/32",
                                  "--ssh-key", str(self.key), "--cache-reader", reader, "--create")
        self.assertEqual(created.returncode, 0, created.stderr)
        instance = self.gcloud_calls()[3]
        self.assertIn(f"--service-account={reader} --scopes=https://www.googleapis.com/auth/devstorage.read_only ", instance)
        self.assertNotIn("--no-service-account", instance)
        self.assertEqual(instance.count("--scopes"), 1)
        self.calls.unlink()
        for bad in ("default", "someone@gmail.com", f"{reader} --scopes=cloud-platform"):
            refused = self.run_script("provision.sh", "--job", "r400", "--ssh-source", "203.0.113.7/32",
                                      "--ssh-key", str(self.key), "--cache-reader", bad, "--create")
            self.assertEqual(refused.returncode, 1, bad)
        self.assertEqual(self.gcloud_calls(), [])

    def test_bucket_access_is_one_keyless_account_that_reads_one_bucket(self):
        planned = self.run_script("cache-access.sh")
        self.assertEqual((planned.returncode, self.gcloud_calls()), (0, []))
        self.assertIn("plan only: nothing was created", planned.stdout)
        created = self.run_script("cache-access.sh", "--create")
        self.assertEqual(created.returncode, 0, created.stderr)
        asked, account, grant = self.gcloud_calls()
        self.assertTrue(asked.startswith("iam service-accounts describe bicino-routing-builder@chiho-prod.iam.gserviceaccount.com "))
        self.assertTrue(account.startswith("iam service-accounts create bicino-routing-builder --project chiho-prod "))
        self.assertTrue(grant.startswith("storage buckets add-iam-policy-binding gs://bicino-routing-elevation "))
        self.assertIn("--member=serviceAccount:bicino-routing-builder@chiho-prod.iam.gserviceaccount.com "
                      "--role=roles/storage.objectViewer", grant)
        text = (BUILDER / "cache-access.sh").read_text()
        for never in ("keys create", "projects add-iam-policy-binding", "objectAdmin", "objectCreator"):
            self.assertNotIn(never, text)
        self.assertIn("--cache-reader bicino-routing-builder@chiho-prod.iam.gserviceaccount.com", created.stdout)
        # A grant that fails says to run it again, and a second run keeps the account and makes the grant.
        self.calls.unlink()
        failed = self.run_script("cache-access.sh", "--create", GRANT_STATUS="1")
        self.assertEqual(failed.returncode, 1)
        self.assertIn("run cache-access.sh --create again", failed.stderr)
        self.calls.unlink()
        again = self.run_script("cache-access.sh", "--create", ACCOUNT_MISSING="0")
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertEqual([call.split(" --project")[0].split(" gs://")[0] for call in self.gcloud_calls()],
                         ["iam service-accounts describe bicino-routing-builder@chiho-prod.iam.gserviceaccount.com",
                          "storage buckets add-iam-policy-binding"])
        self.assertIn("exists already", again.stdout)
        self.calls.unlink()
        self.assertEqual(self.run_script("cache-access.sh", "--account", "x", "--create").returncode, 1)
        self.assertEqual(self.gcloud_calls(), [])

    def test_bad_arguments_stop_before_gcloud(self):
        cases = [["--job", "R400", "--ssh-source", "203.0.113.7/32", "--ssh-key", str(self.key)],
                 ["--job", "r400", "--ssh-source", "0.0.0.0/0", "--ssh-key", str(self.key)],
                 ["--job", "r400", "--ssh-source", "203.0.113.7/32", "--ssh-key", str(self.directory / "missing")]]
        (self.directory / "rsa.pub").write_text("ssh-rsa AAAA job\n")
        cases.append(["--job", "r400", "--ssh-source", "203.0.113.7/32", "--ssh-key", str(self.directory / "rsa.pub")])
        for arguments in cases:
            self.assertEqual(self.run_script("provision.sh", *arguments, "--create").returncode, 1, arguments)
        self.assertEqual(self.gcloud_calls(), [])

    def test_teardown_deletes_in_order_and_fails_while_anything_is_left(self):
        gone = self.run_script("teardown.sh", "--job", "r400-261116", "--delete")
        self.assertEqual(gone.returncode, 0, gone.stderr)
        deletes = [call.split(" --project")[0] for call in self.gcloud_calls() if " delete " in call]
        name = "bicino-valhalla-r400-261116"
        self.assertEqual(deletes, [f"compute instances delete {name}", f"compute firewall-rules delete {name}-ssh",
                                   f"compute networks subnets delete {name}", f"compute networks delete {name}"])
        (self.directory / "left").write_text(f"{name}\n")
        left = self.run_script("teardown.sh", "--job", "r400-261116", "--delete")
        self.assertEqual(left.returncode, 1)
        self.assertIn(f"instance {name}", left.stderr)
        # A listing that fails proves nothing.
        (self.directory / "left").unlink()
        unknown = self.run_script("teardown.sh", "--job", "r400-261116", "--delete", LIST_STATUS="1")
        self.assertEqual(unknown.returncode, 1)
        self.assertIn("could not list", unknown.stderr)
        self.assertNotIn("are gone", unknown.stdout)


class SampleTests(unittest.TestCase):
    CITIES = json.loads((ROUTING / "elevation-probes.json").read_text())

    def city(self, name):
        return next(city for city in self.CITIES if city["city"] == name)

    def test_bounds_hold_every_cell_the_box_touches(self):
        self.assertEqual(prepare_sample.elevation_bounds(self.city("Berlin")["bbox"]), [13, 52, 14, 53])
        self.assertEqual(prepare_sample.elevation_bounds(self.city("Buenos Aires")["bbox"]), [-59, -35, -58, -34])
        self.assertEqual(prepare_sample.elevation_bounds(self.city("New York")["bbox"]), [-75, 40, -73, 41])
        self.assertEqual(prepare_sample.elevation_bounds([4.0, 52.0, 5.0, 53.0]), [4, 52, 6, 54])

    def test_a_city_is_cut_only_from_its_own_extract(self):
        chicago = {"city": "Chicago", "extract": "north-america/us/illinois"}
        latest = "https://download.geofabrik.de/north-america/us/illinois-latest.osm.pbf"
        dated = "https://download.geofabrik.de/north-america/us/illinois/illinois-261124.osm.pbf"
        self.assertEqual((prepare_sample.region_url(chicago), prepare_sample.region_url(chicago, "261124")), (latest, dated))
        for url in (latest, dated, dated.replace("261124", "latest")):
            prepare_sample.check_region_url(chicago, url)
        for url in (latest.replace("illinois", "indiana"), latest.replace("https://download.geofabrik.de", "http://example.org"),
                    dated.replace("261124", "2611"), latest + ".md5"):
            with self.subTest(url=url), self.assertRaises(ValueError):
                prepare_sample.check_region_url(chicago, url)

    def test_a_city_without_an_extract_is_not_a_sample(self):
        with self.assertRaisesRegex(ValueError, "not been built as a sample"):
            prepare_sample.find_city([{"city": "Tokyo", "planetOnly": True}], "Tokyo")
        with self.assertRaisesRegex(ValueError, "Unknown city"):
            prepare_sample.find_city(self.CITIES, "Atlantis")

    def test_the_sample_is_the_box_with_the_regions_boundaries(self):
        with tempfile.TemporaryDirectory() as directory:
            out = Path(directory) / "sample"
            region = Path(directory) / "new-york-latest.osm.pbf"
            region.write_bytes(b"region")
            commands = []

            def fake_run(*command):
                commands.append([str(part) for part in command])
                Path(command[command.index("-o") + 1]).write_bytes(command[1].encode())

            city = self.city("New York")
            url = prepare_sample.region_url(city)
            sample = prepare_sample.prepare(city, region, url, out, run=fake_run, fetch=lambda url: url.encode())
            self.assertEqual(commands[0][:6], ["osmium", "extract", "-b", "-74.05,40.65,-73.9,40.8", "--strategy", "complete_ways"])
            self.assertEqual(commands[1][:4], ["osmium", "tags-filter", str(region), "r/boundary=administrative"])
            # The extract lacks one way of New York State's boundary and cuts
            # the United States relation. Both come from the API, sorted.
            api = "https://api.openstreetmap.org/api/0.6/"
            self.assertEqual((out / "way-29307896.osm").read_bytes(), f"{api}way/29307896/full".encode())
            self.assertEqual((out / "relation-148838.osm").read_bytes(), f"{api}relation/148838/full".encode())
            fetched = [str(out / "way-29307896.osm.pbf"), str(out / "relation-148838.osm.pbf")]
            self.assertEqual([command[:2] + command[3:5] for command in commands[2:4]],
                             [["osmium", "sort", "-o", name] for name in fetched])
            patch, kept = str(out / "admin-patch.osm.pbf"), str(out / "admin-kept.osm.pbf")
            self.assertEqual(commands[4], ["osmium", "merge", *fetched, "-o", patch, "--overwrite"])
            # The extract's older copies of those objects go, then the two are merged.
            self.assertEqual(commands[5], ["osmium", "removeid", str(out / "admin-region.osm.pbf"), "-I", patch,
                                           "-o", kept, "--overwrite"])
            self.assertEqual(commands[6], ["osmium", "merge", kept, patch, "-o", str(out / "admin.osm.pbf"), "--overwrite"])
            self.assertEqual(json.loads((out / "sample.json").read_text()), sample)
            self.assertEqual((sample["elevationBounds"], sample["region"]["url"]), ([-75, 40, -73, 41], url))
            self.assertEqual((sample["adminWays"], sample["adminRelations"]), ([29307896], [148838]))
            probes = json.loads((out / "probes.json").read_text())
            self.assertEqual(len(probes), len(city["legs"]))
            self.assertEqual(probes[0]["points"], [city["legs"][0]["origin"], city["legs"][0]["destination"]])
            with self.assertRaises(ValueError):
                prepare_sample.prepare(city, region, url.replace("new-york", "new-jersey"), out, run=fake_run)
            # A city whose extract holds its whole country needs nothing from the API.
            del commands[:]
            whole = dict(self.city("Singapore"))
            prepare_sample.prepare(whole, region, prepare_sample.region_url(whole), out, run=fake_run, fetch=self.fail)
            self.assertEqual([command[1] for command in commands], ["extract", "tags-filter"])
            self.assertEqual(commands[1][commands[1].index("-o") + 1], str(out / "admin.osm.pbf"))

    def test_a_fetch_retries_a_dropped_connection_and_not_a_missing_file(self):
        class Response(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

        answers, slept = [], []

        def urlopen(request, timeout):
            answer = answers.pop(0)
            if isinstance(answer, Exception):
                raise answer
            return Response(answer)

        with patch.object(prepare_sample.urllib.request, "urlopen", urlopen), contextlib.redirect_stdout(io.StringIO()):
            answers[:] = [urllib.error.URLError("EOF occurred in violation of protocol"),
                          urllib.error.HTTPError("https://x", 503, "Busy", {}, io.BytesIO()), b"body"]
            self.assertEqual(prepare_sample.fetch("https://x", sleep=slept.append), b"body")
            self.assertEqual(slept, [2, 4])
            answers[:] = [b"0123456789"]
            self.assertEqual(prepare_sample.fetch("https://x", size=4, sleep=slept.append), b"0123")
            answers[:] = [urllib.error.HTTPError("https://x", 404, "Not Found", {}, io.BytesIO())]
            with self.assertRaises(urllib.error.HTTPError):
                prepare_sample.fetch("https://x", sleep=self.fail)
            answers[:] = [ConnectionResetError()] * 4
            with self.assertRaises(ConnectionResetError):
                prepare_sample.fetch("https://x", sleep=slept.append)
            self.assertEqual(answers, [])

    def test_a_planet_names_the_monthly_extract_made_before_it(self):
        # Geofabrik writes the extract of the first that evening, after a planet of that day.
        self.assertEqual([prepare_sample.monthly_date(day) for day in ("261116", "261102", "261101", "260101")],
                         ["261101", "261101", "261001", "251201"])
        for wrong in ("2611161", "26-11-16", "261132", "", None):
            with self.subTest(wrong=wrong), self.assertRaises(ValueError):
                prepare_sample.monthly_date(wrong)
        self.assertEqual(prepare_sample.replication_path(4951), "000/004/951")
        self.assertEqual(prepare_sample.replication_path(12_345_678), "012/345/678")
        self.assertEqual(prepare_sample.parse_state("#x\nsequenceNumber=4966\ntimestamp=2026-11-16T21\\:22\\:36Z\n"),
                         (4966, "2026-11-16T21:22:36Z"))
        for text in ("sequenceNumber=4966\n", "sequenceNumber=x\ntimestamp=2026-11-16T21\\:22\\:36Z\n", "<html>"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                prepare_sample.parse_state(text)

    BERLIN_UPDATES = "https://download.geofabrik.de/europe/germany/berlin/updates/000/004/"
    MINUTES = "https://planet.openstreetmap.org/replication/minute/"
    # In the fakes Berlin's daily change 4965 ends at minute 7374291 and the planet at minute 7374505,
    # as on 2026-11-16; the minutes are 60 s apart.
    FIRST_MINUTE = (7374291, "2026-11-15T21:22:28Z")

    @classmethod
    def minute_time(cls, sequence, skew=0):
        start = datetime.datetime.fromisoformat(cls.FIRST_MINUTE[1].replace("Z", "+00:00"))
        moment = start + datetime.timedelta(minutes=sequence - cls.FIRST_MINUTE[0], seconds=skew)
        return moment.strftime("%Y-%m-%dT%H:%M:%SZ")

    def rewind_fakes(self, made="2026-11-01T21:21:36Z", sequence="4951", ends=None, histories=None, lost=(4, 5),
                     still=(), refs_status=None, stream="https://download.geofabrik.de/europe/germany/berlin-updates",
                     planet=None, minute=None, daily_missing=(), boundary_differs=False):
        """Fakes for a rewind of Berlin: headers, Geofabrik's and the planet's changes, the API's node histories."""
        planet = self.minute_time(7374505) if planet is None else planet
        minute = minute or (lambda number: (number, self.minute_time(number)))
        ends = ends or (lambda number: f"2026-11-{number - 4950:02d}T21\\:22\\:28Z")
        histories = histories if histories is not None else {
            4: [("1", "2026-10-01T00:00:00Z", "true", "1.0"), ("2", "2026-11-10T00:00:00Z", "true", "2.0"),
                ("3", "2026-11-20T00:00:00Z", "true", "3.0")],
            5: [("1", "2026-11-15T23:59:59Z", "true", "5.0")],
        }
        commands, fetched = [], []

        def run(*command):
            commands.append([str(part) for part in command])
            Path(command[command.index("-o") + 1]).write_bytes(b"made")

        def output(*command):
            command = [str(part) for part in command]
            commands.append(command)
            if command[1] == "fileinfo":
                if command[-1].endswith("-head.osm.pbf"):
                    value = {"header.option.osmosis_replication_timestamp": planet}[command[3]]
                else:
                    value = {"header.option.osmosis_replication_timestamp": made,
                             "header.option.osmosis_replication_sequence_number": sequence,
                             "header.option.osmosis_replication_base_url": stream}[command[3]]
                return subprocess.CompletedProcess(command, 0, value + "\n", "")
            if command[1] == "diff":
                return subprocess.CompletedProcess(command, 1 if boundary_differs else 0, "", "")
            missing = lost if command[-1].endswith("/trimmed.osm.pbf") else still
            status = refs_status if refs_status is not None else (1 if missing else 0)
            return subprocess.CompletedProcess(command, status, "".join(f"n{node} in w9\n" for node in missing),
                                               f"Nodes in ways missing: {len(missing)}\n")

        def fetch(url):
            fetched.append(url)
            if url.startswith(self.MINUTES):
                path = url[len(self.MINUTES):]
                if path == "state.txt":
                    number = 7400000
                else:
                    number = int(path.split(".")[0].replace("/", ""))
                if path.endswith(".osc.gz"):
                    return b"minute"
                state, stamp = minute(number)
                return f"#\nsequenceNumber={state}\ntimestamp={stamp.replace(':', chr(92) + ':')}\n".encode()
            if url.endswith(".state.txt"):
                number = int(url.rsplit("/", 1)[-1].split(".")[0]) + 4000
                if number in daily_missing:
                    raise urllib.error.HTTPError(url, 404, "Not Found", {}, io.BytesIO())
                return f"#\nsequenceNumber={number}\ntimestamp={ends(number)}\n".encode()
            if url.endswith(".osc.gz"):
                return b"daily"
            if url.endswith(".poly"):
                return b"berlin\n1\n 13.0 52.3\nEND\nEND\n"
            if "/node/" not in url:
                return url.encode()
            node = int(url.split("/node/")[1].split("/")[0])
            versions = "".join(f'<node id="{node}" visible="{visible}" version="{version}" timestamp="{stamp}" '
                               f'lat="{lat}" lon="13.4"><tag k="v" v="{version}"/></node>'
                               for version, stamp, visible, lat in histories[node])
            return f'<osm version="0.6">{versions}</osm>'.encode()

        def head(url, size):
            fetched.append(f"head {url} {size}")
            return b"head"

        return run, fetch, output, head, commands, fetched

    def rewind(self, directory, **options):
        out, region = Path(directory) / "sample", Path(directory) / "berlin-261101.osm.pbf"
        region.write_bytes(b"region")
        run, fetch, output, head, commands, fetched = self.rewind_fakes(**options)
        result = prepare_sample.rewind(self.city("Berlin"), region, "261116", out, run, fetch, output, head)
        return result, out, region, commands, fetched

    def test_a_region_is_rewound_to_the_planets_moment_through_daily_then_minute_changes(self):
        with tempfile.TemporaryDirectory() as directory:
            (rewound, record), out, region, commands, fetched = self.rewind(directory)
            self.assertEqual(rewound, out / "berlin-as-of-261116.osm.pbf")
            planet = self.minute_time(7374505)
            # The planet's moment comes from its own header, read with a range request.
            self.assertEqual(fetched[0], f"head https://planet.openstreetmap.org/pbf/planet-261116.osm.pbf {256 << 10}")
            # Daily changes 4952 to 4965 end before the planet; 4966 ends after it and is not applied.
            daily_states = [url for url in fetched if url.startswith(self.BERLIN_UPDATES) and url.endswith(".state.txt")]
            self.assertEqual((daily_states[0], daily_states[-1]),
                             (self.BERLIN_UPDATES + "952.state.txt", self.BERLIN_UPDATES + "966.state.txt"))
            self.assertNotIn(self.BERLIN_UPDATES + "966.osc.gz", fetched)
            # The minutes from the last daily change's end, 7374291, to the planet's, 7374505.
            minutes = [url for url in fetched if url.startswith(self.MINUTES) and url.endswith(".osc.gz")]
            self.assertEqual((minutes[0], minutes[-1], len(minutes)),
                             (self.MINUTES + "007/374/292.osc.gz", self.MINUTES + "007/374/505.osc.gz", 214))
            work = out / "rewind"
            applied = next(command for command in commands if command[1] == "apply-changes")
            self.assertEqual(applied[:4], ["osmium", "apply-changes", "--with-history", str(region)])
            self.assertEqual(applied[4:-3], [str(work / f"daily-{number}.osc.gz") for number in range(4952, 4966)]
                             + [str(work / f"minute-{number}.osc.gz") for number in range(7374292, 7374506)])
            self.assertIn(["osmium", "time-filter", str(work / "history.osh.pbf"), planet,
                           "-o", str(work / "cut.osm.pbf"), "--overwrite"], commands)
            # Cut back to the region as Geofabrik cuts it.
            self.assertIn("https://download.geofabrik.de/europe/germany/berlin/berlin.poly", fetched)
            self.assertIn(["osmium", "extract", "-p", str(work / "region.poly"), "--strategy", "smart",
                           str(work / "cut.osm.pbf"), "-o", str(work / "trimmed.osm.pbf"), "--overwrite"], commands)
            # Today's boundary must first cut the monthly extract back to itself.
            itself = str(work / "region-trimmed.osm.pbf")
            self.assertLess(commands.index(["osmium", "extract", "-p", str(work / "region.poly"), "--strategy", "smart",
                                            str(region), "-o", itself, "--overwrite"]),
                            commands.index(["osmium", "diff", "--quiet", str(region), itself]))
            self.assertEqual(record["snapshot"], planet)
            self.assertEqual(record["changes"], {"url": "https://download.geofabrik.de/europe/germany/berlin/updates/",
                                                 "first": 4952, "count": 14, "lastEnds": "2026-11-15T21:22:28Z"})
            self.assertEqual(record["minutes"], {"url": self.MINUTES, "first": 7374292, "last": 7374505})
            self.assertEqual((record["regionTimestamp"], record["restoredNodes"]), ("2026-11-01T21:21:36Z", [4, 5]))
            self.assertEqual(record["boundary"]["url"], "https://download.geofabrik.de/europe/germany/berlin/berlin.poly")
            # Each lost node as it was at the moment: node 4's second version, not its third.
            restored = (work / "restored-nodes.osm").read_text()
            self.assertIn('<node id="4" version="2" timestamp="2026-11-10T00:00:00Z" lat="2.0" lon="13.4">'
                          '<tag k="v" v="2" /></node>', restored)
            self.assertIn('<node id="5" version="1"', restored)
            self.assertIn(["osmium", "merge", str(work / "trimmed.osm.pbf"), str(work / "restored-nodes.pbf"),
                           "-o", str(rewound), "--overwrite"], commands)
            # The rewound file is checked again; the bulky intermediates go.
            self.assertEqual(commands[-1], ["osmium", "check-refs", "--show-ids", str(rewound)])
            self.assertEqual(sorted(path.name for path in work.iterdir()),
                             ["region.poly", "restored-nodes.osm", "restored-nodes.pbf"])

    def test_a_planet_may_record_a_moment_late_on_the_evening_before(self):
        with tempfile.TemporaryDirectory() as directory:
            evening = self.minute_time(7374291 + 120)  # 2026-11-15T23:22:28Z
            (_, record), _, _, _, _ = self.rewind(directory, planet=evening, lost=())
            self.assertEqual((record["snapshot"], record["minutes"]["last"]), (evening, 7374411))

    def test_minutes_that_repeat_a_timestamp_join_at_the_last_of_them(self):
        def repeated(number):
            # An outage: 7374291 and 7374292 both end at the daily change's end, 7374505 and 7374506 at the planet's.
            shift = 1 if number in (7374292, 7374506) else 0
            return number, self.minute_time(number - shift - (1 if number > 7374292 else 0))
        with tempfile.TemporaryDirectory() as directory:
            (_, record), _, _, _, fetched = self.rewind(directory, minute=repeated, lost=(),
                                                         planet=self.minute_time(7374504))
            self.assertEqual(record["minutes"], {"url": self.MINUTES, "first": 7374293, "last": 7374506})

    def test_a_daily_change_not_published_yet_leaves_the_rest_to_the_minutes(self):
        with tempfile.TemporaryDirectory() as directory:
            (rewound, record), _, _, _, fetched = self.rewind(directory, daily_missing={4965}, lost=())
            self.assertEqual((record["changes"]["count"], record["changes"]["lastEnds"]), (13, "2026-11-14T21:22:28Z"))
            self.assertEqual(record["minutes"], {"url": self.MINUTES, "first": 7374291 - 24 * 60 + 1, "last": 7374505})
            self.assertEqual((rewound.read_bytes(), record["restoredNodes"]), (b"made", []))
            self.assertFalse(any("/node/" in url for url in fetched))

    def test_a_rewind_stops_on_anything_that_does_not_line_up(self):
        def skewed(number):
            # Minutes a few seconds off the daily change's end: they cannot be joined exactly.
            return number, self.minute_time(number, skew=3)

        cases = {
            "after the planet's moment": {"made": "2026-11-16T09:00:00Z"},
            "records no replication state": {"made": ""},
            "names the change stream": {"stream": "https://download.geofabrik.de/europe/germany-updates"},
            "names no replication timestamp": {"planet": ""},
            "holds the map of 2026-11-17T01:00:05Z, not of around 2026-11-16": {"planet": "2026-11-17T01:00:05Z"},
            "holds the map of 2026-11-15T11:00:00Z": {"planet": "2026-11-15T11:00:00Z"},
            "no minute change ends at": {"minute": skewed},
            "minute state 7374300 names itself 7374299": {
                "minute": lambda number: (number - 1 if number == 7374300 else number, self.minute_time(number))},
            "did not exist at": {"histories": {4: [("1", "2026-11-20T00:00:00Z", "true", "1.0")], 5: []}},
            "was deleted at": {"histories": {4: [("2", "2026-11-10T00:00:00Z", "false", "2.0")], 5: []}},
            "still lacks 1 nodes": {"still": (6,)},
            "check-refs failed": {"refs_status": 2},
            "do not reach the planet's moment": {
                "ends": lambda number: self.minute_time(7374291 - 1000 + number - 4952).replace(":", "\\:")},
            "ends at 2026-11-02T21:22:28Z, not after": {"ends": lambda number: "2026-11-02T21\\:22\\:28Z"},
            "more than 1800": {"daily_missing": {4952}, "made": self.minute_time(7374291 - 20000)},
            "is not the one its extract was cut with": {"boundary_differs": True},
            "minute change 7374300 ends at .*, before": {
                "minute": lambda number: (number, self.minute_time(number - 5 if number == 7374300 else number))},
        }
        for message, options in cases.items():
            with self.subTest(message=message), tempfile.TemporaryDirectory() as directory:
                with self.assertRaisesRegex(ValueError, message):
                    self.rewind(directory, **options)

    def test_a_sample_as_of_a_planet_is_cut_from_the_rewound_map(self):
        with tempfile.TemporaryDirectory() as directory:
            out, region = Path(directory) / "sample", Path(directory) / "berlin-261101.osm.pbf"
            region.write_bytes(b"region")
            run, fetch, output, head, commands, _ = self.rewind_fakes()
            city = self.city("Berlin")
            monthly = prepare_sample.region_url(city, "261101")
            # Only the monthly extract before the planet can be rewound to it.
            for url in (prepare_sample.region_url(city), prepare_sample.region_url(city, "261001")):
                with self.subTest(url=url), self.assertRaisesRegex(ValueError, "is rewound from .*berlin-261101"):
                    prepare_sample.prepare(city, region, url, out, run, fetch, output, planet_date="261116", head=head)
            sample = prepare_sample.prepare(city, region, monthly, out, run, fetch, output, planet_date="261116",
                                            head=head)
            rewound = str(out / "berlin-as-of-261116.osm.pbf")
            cut = next(command for command in commands if command[1] == "extract" and "-b" in command)
            self.assertEqual(cut[6], rewound)
            self.assertEqual(next(command for command in commands if command[1] == "tags-filter")[2], rewound)
            self.assertEqual(sample["region"], {"url": monthly, **prepare_sample.file_identity(region)})
            self.assertEqual((sample["asOf"]["snapshot"], sample["asOf"]["restoredNodes"]),
                             (self.minute_time(7374505), [4, 5]))
            self.assertEqual(sample["asOf"]["rewound"], prepare_sample.file_identity(Path(rewound)))
            self.assertEqual(json.loads((out / "sample.json").read_text()), sample)
            # Without a planet date nothing is rewound and the record says nothing of it.
            del commands[:]
            plain = prepare_sample.prepare(city, region, monthly, out, run, fetch, output)
            self.assertNotIn("asOf", plain)
            self.assertEqual([command[1] for command in commands][:2], ["extract", "tags-filter"])
            self.assertEqual(commands[0][6], str(region))

    def test_every_city_is_a_sample_or_planet_only(self):
        for city in self.CITIES:
            self.assertNotEqual(bool(city.get("planetOnly")), bool(city.get("extract")), city["city"])
            if city.get("extract"):
                self.assertRegex(city["extract"], r"^[a-z-]+(/[a-z-]+)+$")
                prepare_sample.check_region_url(city, prepare_sample.region_url(city))
                self.assertEqual(len(prepare_sample.smoke_probes(city)), len(city["legs"]))
            for key in ("adminWays", "adminRelations"):
                self.assertTrue(all(isinstance(number, int) for number in city.get(key, [])))
                self.assertTrue(city.get("extract") or key not in city, city["city"])
            # builder.env takes plain values only; a city's name goes into it as it is.
            self.assertRegex(city["city"], r"^[A-Za-z0-9_.:/@+, -]+$")

    # The admin_level 2 relation of each country whose extract is cut into regions, and the
    # extracts that hold their countries whole.
    COUNTRY_RELATIONS = {
        "north-america/us": 148838, "north-america/canada": 1428125, "south-america/brazil": 59470,
        "asia/china": 270056, "asia/japan": 382313, "europe/france": 2202162, "europe/germany": 51477,
        "europe/netherlands": 2323309, "europe/united-kingdom": 62149, "europe/spain": 1311341,
        "africa/canary-islands": 1311341,
    }
    WHOLE_COUNTRIES = {
        "south-america/argentina", "europe/portugal", "europe/switzerland", "europe/denmark",
        "australia-oceania/new-zealand", "asia/gcc-states", "asia/malaysia-singapore-brunei",
    }

    def test_a_sample_cut_from_part_of_a_country_merges_the_country(self):
        # Without the country relation Valhalla writes no admin_access row, and the sample takes
        # other ungraded routes than the planet (refresh history, "A sample needs the country relation").
        for city in self.CITIES:
            if not city.get("extract"):
                continue
            country = next((folder for folder in self.COUNTRY_RELATIONS
                            if city["extract"] == folder or city["extract"].startswith(folder + "/")), None)
            if country:
                self.assertEqual(city.get("adminRelations"), [self.COUNTRY_RELATIONS[country]], city["city"])
            else:
                self.assertIn(city["extract"], self.WHOLE_COUNTRIES, city["city"])
                self.assertNotIn("adminRelations", city, city["city"])

    def test_a_sample_build_takes_boundaries_from_the_region_and_skips_the_relation_check(self):
        commands = []
        with patch.object(build_graph, "run", lambda *command: commands.append([str(part) for part in command])):
            build_graph.prepare_inputs(Path("/in/box.osm.pbf"), Path("/work"), None, Path("/in/region.osm.pbf"), sample=True)
            sample, commands[:] = list(commands), []
            build_graph.prepare_inputs(Path("/in/planet.osm.pbf"), Path("/work"), None)
        self.assertEqual(sample[0][:3], ["osmium", "tags-filter", "/in/region.osm.pbf"])
        self.assertIn(["osmium", "check-refs", "/in/box.osm.pbf"], sample)
        self.assertFalse(any("--check-relations" in command for command in sample))
        self.assertEqual(commands[0][:3], ["osmium", "tags-filter", "/in/planet.osm.pbf"])
        self.assertTrue(any("--check-relations" in command for command in commands))

    def test_the_build_container_is_labelled_with_its_work_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            with patch.object(build_graph.subprocess, "run") as run:
                build_graph.run_valhalla(work, "true", 4, "valhalla-build.log", [])
            command = run.call_args.args[0]
            self.assertEqual(command[command.index("--label") + 1], f"bicino.work={work}")
            # A scratch directory reached through a symbolic link. The label holds the path
            # the builder passes and then looks for, not the one the link leads to.
            (work / "disk").mkdir()
            (work / "scratch").symlink_to(work / "disk")
            named = work / "scratch" / "build" / "planet-graded"
            self.assertEqual(build_graph.work_directory(named), named)
            self.assertEqual(run_stage.container_labels(work / "scratch", "build-graded")[1],
                             f"bicino.work={build_graph.work_directory(named)}")
            self.assertTrue(build_graph.work_directory(Path("build/planet-graded")).is_absolute())
        # build_graph.py labels with that path, and build.sh looks for the path it hands over.
        self.assertIn("    work = work_directory(args.work)\n", (ROUTING / "build_graph.py").read_text())
        build = (BUILDER / "stages" / "build.sh").read_text()
        self.assertIn('bicino_remove_containers "bicino.work=$work"', build)
        self.assertIn('--work "$work"', build)


class ElevationCacheTests(unittest.TestCase):
    """Restoring kept elevation tiles, from a stand-in for the bucket."""

    CELLS = ("N52E013", "N52E014", "N53E013", "S01W001", "S10E120")
    BUCKET = "test-elevation"

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.built = {"raw": self.root / "built" / "raw", "opened-400": self.root / "built" / "opened"}
        make_tile_set(self.built["raw"], self.CELLS)
        make_tile_set(self.built["opened-400"], self.CELLS, {"name": "grey-opening", "radiusMetres": 400.0}, b"opened")
        self.bucket = self.root / "bucket"
        self.record = self.root / "elevation-cache-test.json"
        elevation_cache.pack(self.record, self.bucket, self.BUCKET, "family", list(self.built.items()))
        self.raw = self.root / "scratch" / "elevation-raw"
        self.opened = self.root / "scratch" / "elevation"
        self.report = self.root / "scratch" / "export" / "evidence" / "elevation-cache.json"
        # What the stand-in was asked: (set/tar, Range, Authorization). `refuse` and `cut` make it misbehave.
        self.requests, self.refuse, self.cut, self.lines = [], {}, {}, []
        test = self

        class Bucket(rehearse.BucketHandler):
            def key(self):
                name = urllib.parse.unquote(urllib.parse.urlsplit(self.path).path)
                return f"{name.split('/')[-2].rpartition('-')[0]}/{name.split('/')[-1]}"

            def do_GET(self):
                test.requests.append((self.key(), self.headers.get("Range"), self.headers.get("Authorization")))
                if self.key() in test.refuse:
                    self.send_error(test.refuse[self.key()])
                else:
                    super().do_GET()

            def send_body(self, stream):
                # Send only the first bytes once, as a connection that drops.
                self.wfile.write(stream.read(test.cut.pop(self.key()))) if self.key() in test.cut else super().send_body(stream)

        server, self.endpoint = rehearse.serve_bucket(self.bucket, self.BUCKET, Bucket)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        pause = patch.object(elevation_cache.time, "sleep", lambda seconds: None)
        pause.start()
        self.addCleanup(pause.stop)

    def restore(self, wanted=None, jobs=1):
        return elevation_cache.restore(self.record, wanted or [("raw", self.raw, True)], self.report,
                                       endpoint=self.endpoint, jobs=jobs, log=self.lines.append)

    def reason(self, name="raw", directory=None):
        """Why the set was not restored; nothing of it may be left on disk."""
        directory = directory or self.raw
        report = self.restore([(name, directory, True)])
        self.assertFalse(report["sets"][name]["restored"])
        self.assertEqual(elevation_cache.failed_sets(report), [name])
        self.assertFalse(directory.exists() and any(directory.iterdir()))
        self.assertFalse(elevation_cache.staging_of(directory).exists())
        return report["sets"][name]["reason"]

    def tar_path(self, set_name, shard):
        return self.bucket / json.loads(self.record.read_text())["sets"][set_name]["prefix"] / shard

    def repack(self, set_name, shard, change, count=False):
        """Rewrite one tar in the bucket and pin the record to the new bytes, as a bucket that lies would hold it."""
        path = self.tar_path(set_name, shard)
        with tarfile.open(path) as archive:
            members = {member.name: archive.extractfile(member).read() for member in archive}
        others = change(members) or []
        with tarfile.open(path, "w", format=tarfile.GNU_FORMAT) as archive:
            for name, data in members.items():
                info = tarfile.TarInfo(name)
                info.size = len(data)
                archive.addfile(info, io.BytesIO(data))
            for info in others:
                archive.addfile(info)
        record = json.loads(self.record.read_text())
        entry = next(entry for entry in record["sets"][set_name]["shards"] if entry["name"] == shard)
        entry.update(bytes=path.stat().st_size, sha256=hashlib.sha256(path.read_bytes()).hexdigest())
        if count:
            entry["files"] = len(members)
        self.record.write_text(json.dumps(record))

    def test_a_restored_set_is_the_built_set_file_for_file(self):
        report = self.restore([("raw", self.raw, True), ("opened-400", self.opened, False),
                               ("opened-200", self.root / "scratch" / "other", False)], jobs=2)
        self.assertEqual(elevation_cache.failed_sets(report), [])
        for name, directory in (("raw", self.raw), ("opened-400", self.opened)):
            restored = files_of(directory)
            receipt = json.loads(restored.pop("restore.json"))
            self.assertEqual(restored, files_of(self.built[name]))
            self.assertFalse(elevation_cache.staging_of(directory).exists())
            entry = json.loads(self.record.read_text())["sets"][name]
            self.assertEqual((receipt["manifestSha256"], receipt["cellListSha256"], receipt["cells"], receipt["record"]),
                             (entry["manifestSha256"], entry["cellListSha256"], 5, "elevation-cache-test.json"))
            self.assertEqual(report["sets"][name]["directory"], str(directory))
        # A set the record does not keep is no failure: it is built.
        self.assertEqual((report["sets"]["opened-200"]["restored"], report["sets"]["opened-200"]["kept"]), (False, False))
        self.assertFalse((self.root / "scratch" / "other").exists())
        self.assertEqual(json.loads(self.report.read_text()), report)
        # Four tars a set: its bands and meta.tar. The stand-in is not Google and got no token.
        self.assertEqual(sorted(key for key, _, _ in self.requests),
                         sorted(f"{name}/{tar}" for name in ("raw", "opened-400")
                                for tar in ("N5.tar", "S0.tar", "S1.tar", "meta.tar")))
        self.assertEqual({token for _, _, token in self.requests}, {None})
        # A second run finds the receipts and asks the bucket for nothing.
        self.requests.clear()
        again = self.restore([("raw", self.raw, True), ("opened-400", self.opened, False)])
        self.assertEqual(([entry["restored"] for entry in again["sets"].values()], self.requests), ([True, True], []))

    def test_a_tar_that_is_not_the_pinned_file_is_refused(self):
        path = self.tar_path("raw", "N5.tar")
        data = bytearray(path.read_bytes())
        data[700] ^= 1
        path.write_bytes(data)
        self.assertRegex(self.reason(), r"N5\.tar is not the pinned file: SHA-256 [0-9a-f]{64}, the record has")
        path.write_bytes(bytes(data) + b"\0" * 512)
        self.assertIn("N5.tar is longer than its pinned", self.reason())
        path.write_bytes(bytes(data)[:-1024])
        self.assertIn("N5.tar: the transfer ended at byte", self.reason())

    def test_a_tile_is_checked_against_the_cell_list_whatever_its_tar_claims(self):
        other = gzip.compress(b"heights of somewhere else", mtime=0)
        self.repack("raw", "N5.tar", lambda members: members.update({"N52/N52E014.hgt.gz": other}))
        self.assertIn("N5.tar: the tile N52E014 does not match its line in cells.txt", self.reason())
        self.repack("raw", "N5.tar", lambda members: members.update({"N52/N52E014.hgt.gz": b"not gzip at all"}))
        self.assertIn("N52E014 is not a gzipped tile", self.reason())
        twice = gzip.compress(b"x", mtime=0) * 2
        self.repack("raw", "N5.tar", lambda members: members.update({"N52/N52E014.hgt.gz": twice}))
        self.assertIn("N52E014 is not one gzipped tile", self.reason())

    def test_a_band_holds_its_own_tiles_once_and_nothing_else(self):
        tile = self.built["raw"] / "S01" / "S01W001.hgt.gz"
        link = tarfile.TarInfo("N52/N52E015.hgt.gz")
        link.type, link.linkname = tarfile.SYMTYPE, "/etc/passwd"
        cases = {
            "'N52/notes.txt' is not a tile of this band": lambda members: members.update({"N52/notes.txt": b"x"}),
            "'../N52E013.hgt.gz' is not a tile": lambda members: members.update({"../N52E013.hgt.gz": b"x"}),
            "'/tmp/N52/N52E013.hgt.gz' is not a tile": lambda members: members.update({"/tmp/N52/N52E013.hgt.gz": b"x"}),
            "'S01/S01W001.hgt.gz' is not a tile of this band": lambda members: members.update({"S01/S01W001.hgt.gz": tile.read_bytes()}),
            "'N52/N52E015.hgt.gz' is not a plain file": lambda members: [link],
            "N5.tar holds 2 tiles; the record has 3": lambda members: members.pop("N53/N53E013.hgt.gz") and None,
        }
        pristine = (self.tar_path("raw", "N5.tar").read_bytes(), self.record.read_text())
        for expected, change in cases.items():
            with self.subTest(expected=expected):
                self.tar_path("raw", "N5.tar").write_bytes(pristine[0])
                self.record.write_text(pristine[1])
                self.repack("raw", "N5.tar", change)
                self.assertIn(expected, self.reason())
        self.assertFalse((self.root / "scratch" / "N52E013.hgt.gz").exists())

    def test_the_manifest_the_cell_list_and_the_receipts_must_be_the_pinned_ones(self):
        pristine = (self.tar_path("raw", "meta.tar").read_bytes(), self.record.read_text())
        listing = (self.built["raw"] / "cells.txt").read_text()
        moved = listing.replace("N52E013 ", "N51E013 ")
        receipt = json.dumps({"cell": "N52E013", "hgtSha256": "0" * 64}).encode()
        cases = {
            "elevation-manifest.json is not the manifest the record pins":
                lambda members: members.update({"elevation-manifest.json": members["elevation-manifest.json"] + b" "}),
            "cells.txt does not hash to the cellListSha256": lambda members: members.update({"cells.txt": moved.encode()}),
            "the receipt of N52E013 does not name the tile cells.txt names":
                lambda members: members.update({"receipts/N52E013.json": receipt}),
            "1 cells have a receipt or a line in cells.txt, not both": lambda members: members.pop("receipts/S10E120.json") and None,
            "unexpected member 'receipts/../../escape.json'": lambda members: members.update({"receipts/../../escape.json": b"{}"}),
            "meta.tar holds no cells.txt": lambda members: members.pop("cells.txt") and None,
        }
        for expected, change in cases.items():
            with self.subTest(expected=expected):
                self.tar_path("raw", "meta.tar").write_bytes(pristine[0])
                self.record.write_text(pristine[1])
                self.repack("raw", "meta.tar", change, count=True)
                self.assertIn(expected, self.reason())
        # The record's word is what counts: a manifest that is whole but another one is refused.
        self.tar_path("raw", "meta.tar").write_bytes(pristine[0])
        record = json.loads(pristine[1])
        record["sets"]["raw"]["manifestSha256"] = "0" * 64
        self.record.write_text(json.dumps(record))
        self.assertIn("is not the manifest the record pins", self.reason())
        self.assertFalse((self.root / "escape.json").exists() or (self.root / "scratch" / "escape.json").exists())

    def test_a_transfer_that_drops_is_taken_up_where_it_stopped(self):
        self.cut["raw/N5.tar"] = 1000
        report = self.restore()
        self.assertTrue(report["sets"]["raw"]["restored"], self.lines)
        self.assertEqual([(key, wanted) for key, wanted, _ in self.requests if key == "raw/N5.tar"],
                         [("raw/N5.tar", None), ("raw/N5.tar", "bytes=1000-")])
        restored = files_of(self.raw)
        del restored["restore.json"]
        self.assertEqual(restored, files_of(self.built["raw"]))

    def test_a_bucket_that_refuses_says_what_the_builder_lacks(self):
        self.refuse["raw/meta.tar"] = 403
        self.assertIn("may not read family/raw-", self.reason())
        self.assertIn("roles/storage.objectViewer on the bucket", self.reason())
        self.refuse["raw/meta.tar"] = 404
        self.assertIn("the bucket holds no family/raw-", self.reason())
        # A server in trouble is asked again, six times in all, and then given up on.
        self.requests.clear()
        self.refuse["raw/meta.tar"] = 503
        self.assertIn("meta.tar: HTTP 503, after 6 attempts", self.reason())
        self.assertEqual(len(self.requests), 6)
        # The first request of a restore tells: nothing else was asked for.
        self.assertEqual({key for key, _, _ in self.requests}, {"raw/meta.tar"})

    def test_the_token_is_the_builders_own_and_goes_only_to_google(self):
        asked = []

        class Metadata(http.server.BaseHTTPRequestHandler):
            answer = (200, {"access_token": "t0ken", "expires_in": 3599, "token_type": "Bearer"})

            def do_GET(self):
                asked.append(self.headers.get("Metadata-Flavor"))
                status, body = type(self).answer
                data = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *arguments):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Metadata)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        metadata = f"http://127.0.0.1:{server.server_address[1]}/token"
        token = elevation_cache.Token(metadata=metadata)
        self.assertEqual((token.header(), token.header()), ({"Authorization": "Bearer t0ken"},) * 2)
        self.assertEqual(asked, ["Google"])
        token.header(refresh=True)
        self.assertEqual(len(asked), 2)
        saved = self.root / "token"
        saved.write_text("from-a-laptop\n")
        self.assertEqual(elevation_cache.Token(token_file=saved).header(), {"Authorization": "Bearer from-a-laptop"})
        # Any other address gets no token, whatever this machine could give.
        self.assertEqual(elevation_cache.Token(self.endpoint, metadata=metadata).header(), {})
        self.assertEqual(elevation_cache.Token(self.endpoint, token_file=saved).header(), {})
        # A builder without a service account says how to get one.
        Metadata.answer = (404, {})
        with self.assertRaisesRegex(elevation_cache.CacheError, r"no service account.*provision\.sh --cache-reader"):
            elevation_cache.Token(metadata=metadata).header()
        with self.assertRaisesRegex(elevation_cache.CacheError, "gave no token"):
            elevation_cache.Token(metadata="http://127.0.0.1:9/token").header()

    def mirrored_source_list(self, files, kept=None):
        """A source list of one Sonny source whose catalog pins `files`, {cell: bytes}, and whose copy is in the bucket.

        With `kept`, {cell: bytes}, a source kept as tiles in the bucket alone follows it.
        """
        sys.path.insert(0, str(ROUTING))
        import build_elevation

        lists = self.root / "lists"
        lists.mkdir()
        tiles = {cell: ("1" * 33, "20240101", len(data), hashlib.sha256(data).hexdigest()) for cell, data in files.items()}
        catalog = build_elevation.format_sonny_catalog(tiles).encode()
        (lists / "catalog.txt").write_bytes(catalog)
        (lists / "area.geojson.gz").write_bytes(b"area")
        entry = next(value for value in json.loads((ROUTING / "elevation-sources.json").read_text())["terrain"]
                     if value["adapter"] == build_elevation.SONNY_ADAPTER)
        entry.update(catalog="catalog.txt", catalogBytes=len(catalog), catalogSha256=hashlib.sha256(catalog).hexdigest(),
                     tileCount=len(tiles), area="area.geojson.gz", areaBytes=4, areaSha256=hashlib.sha256(b"area").hexdigest(),
                     mirror=f"gs://{self.BUCKET}/terrain/sonny/")
        terrain = [entry]
        if kept:
            text = build_elevation.format_kept_catalog(
                {cell: ("0" * 64, "20261127", len(data), hashlib.sha256(data).hexdigest()) for cell, data in kept.items()})
            (lists / "kept.txt").write_text(text)
            value = next(value for value in json.loads((ROUTING / "elevation-sources.json").read_text())["terrain"]
                         if value["adapter"] in build_elevation.KEPT_RULES)
            value.update(catalog="kept.txt", catalogBytes=len(text), catalogSha256=hashlib.sha256(text.encode()).hexdigest(),
                         tileCount=len(kept), area="area.geojson.gz", areaBytes=4,
                         areaSha256=hashlib.sha256(b"area").hexdigest(), mirror=f"gs://{self.BUCKET}/terrain/kept/")
            terrain.append(value)
        (lists / "sources.json").write_text(json.dumps({"schemaVersion": 2, "terrain": terrain}))
        return lists / "sources.json"

    def test_terrain_files_are_fetched_from_the_bucket_copy_as_pinned_or_left_to_the_origin(self):
        files = {(8, 47): b"zurich", (9, 47): b"st-gallen", (13, 52): b"berlin", (14, 52): b"frankfurt-oder"}
        sources = self.mirrored_source_list(files)
        copy = self.bucket / "terrain" / "sonny"
        copy.mkdir(parents=True)
        (copy / "N47E008.zip").write_bytes(b"zurich")
        (copy / "N47E009.zip").write_bytes(b"st-galleN")
        (copy / "N52E013.zip").write_bytes(b"berlin")
        into = self.root / "terrain-files"
        fetch = functools.partial(elevation_cache.fetch_terrain, sources, into, endpoint=self.endpoint, jobs=2,
                                  log=self.lines.append)
        # A file the bucket does not hold, or not as pinned, is left to the build to read from Drive.
        self.assertEqual(fetch(), (2, []))
        held = into / "sonny-dtm-europe-1s-v25"
        self.assertEqual(sorted(path.name for path in held.iterdir()), ["N47E008.zip", "N52E013.zip"])
        self.assertEqual((held / "N52E013.zip").read_bytes(), b"berlin")
        self.assertIn("terrain files: 4 in the bucket copies, 0 here already, 4 to fetch", self.lines)
        self.assertIn("terrain files: fetched 2; the build reads 2 files from their origins", self.lines)
        self.assertTrue(any("the bucket holds no terrain/sonny/N52E014.zip" in line for line in self.lines))
        self.assertTrue(any("terrain/sonny/N47E009.zip is not the pinned file" in line for line in self.lines))
        # The next run asks only for what is missing; a copy that changed on disk is fetched again.
        (held / "N47E008.zip").write_bytes(b"zurich!")
        self.requests.clear()
        self.lines.clear()
        self.assertEqual(fetch(), (2, []))
        self.assertIn("terrain files: 4 in the bucket copies, 1 here already, 3 to fetch", self.lines)
        self.assertEqual(sorted(request[0].rpartition("/")[2] for request in self.requests),
                         ["N47E008.zip", "N47E009.zip", "N52E014.zip"])
        self.assertEqual((held / "N47E008.zip").read_bytes(), b"zurich")
        # A bounded build reads the cells one beyond its bounds.
        self.lines.clear()
        self.assertEqual(fetch(bounds=[13, 52, 14, 53]), (1, []))
        self.assertIn("terrain files: 2 in the bucket copies, 1 here already, 1 to fetch", self.lines)
        # Nothing to fetch needs no token.
        (copy / "N52E014.zip").write_bytes(b"frankfurt-oder")
        self.assertEqual(fetch(bounds=[13, 52, 14, 53]), (0, []))
        self.lines.clear()
        self.assertEqual(elevation_cache.fetch_terrain(sources, into, bounds=[13, 52, 14, 53],
                                                       token_file=self.root / "no-token", log=self.lines.append), (0, []))
        self.assertEqual(self.lines, ["terrain files: 2 in the bucket copies, 2 here already, 0 to fetch"])
        self.assertEqual(list(held.glob(".*")), [])

    def test_a_kept_tile_that_is_not_fetched_is_named_since_no_origin_serves_it(self):
        sources = self.mirrored_source_list({(8, 47): b"zurich"}, kept={(113, 22): b"lantau", (114, 22): b"kowloon"})
        (self.bucket / "terrain" / "kept").mkdir(parents=True)
        (self.bucket / "terrain" / "kept" / "N22E113.hgt.gz").write_bytes(b"lantau")
        into = self.root / "terrain-files"
        self.assertEqual(elevation_cache.fetch_terrain(sources, into, endpoint=self.endpoint, jobs=1,
                                                       log=self.lines.append), (2, ["N22E114.hgt.gz"]))
        self.assertEqual((into / "cedd-hk-lidar-dtm-2020" / "N22E113.hgt.gz").read_bytes(), b"lantau")
        self.assertIn("terrain files: fetched 1; the build reads 1 files from their origins, and 1 kept tiles, which "
                      "have no other source, are missing: N22E114.hgt.gz", self.lines)
        # Without a token every kept tile is missing, and the command exits so that the stage stops.
        self.assertEqual(elevation_cache.fetch_terrain(sources, into, token_file=self.root / "no-token",
                                                       log=self.lines.append), (2, ["N22E114.hgt.gz"]))
        self.assertEqual(elevation_cache.main(["fetch-terrain", "--sources", str(sources), "--into", str(into),
                                               "--endpoint", self.endpoint]), elevation_cache.KEPT_NOT_FETCHED)
        (self.bucket / "terrain" / "kept" / "N22E114.hgt.gz").write_bytes(b"kowloon")
        self.assertEqual(elevation_cache.main(["fetch-terrain", "--sources", str(sources), "--into", str(into),
                                               "--endpoint", self.endpoint]), elevation_cache.NOT_RESTORED)

    def test_terrain_files_are_not_asked_for_once_the_bucket_cannot_be_read(self):
        files = {(8, 47): b"zurich", (9, 47): b"st-gallen", (13, 52): b"berlin"}
        sources = self.mirrored_source_list(files)
        into = self.root / "terrain-files"
        # No token: nothing is asked, and the build reads every file from its origin.
        self.assertEqual(elevation_cache.fetch_terrain(sources, into, token_file=self.root / "no-token",
                                                       log=self.lines.append), (3, []))
        self.assertTrue(self.lines[-1].startswith("terrain files: cannot read the bucket (cannot read the token file"))
        self.assertTrue(self.lines[-1].endswith("; the build reads 3 files from their origins"))
        # Refused: the first refusal stops the rest.
        self.refuse["/N47E008.zip"] = 403
        self.lines.clear()
        self.assertEqual(elevation_cache.fetch_terrain(sources, into, endpoint=self.endpoint, jobs=1,
                                                       log=self.lines.append), (3, []))
        self.assertEqual(len(self.requests), 1)
        self.assertTrue(any("may not read terrain/sonny/N47E008.zip (HTTP 403)" in line for line in self.lines))
        # A source list whose catalog is not the pinned one stops before anything is fetched.
        (sources.parent / "catalog.txt").write_text("")
        with self.assertRaisesRegex(elevation_cache.CacheError, "cannot read the terrain sources: catalog.txt is not"):
            elevation_cache.fetch_terrain(sources, into, endpoint=self.endpoint, log=self.lines.append)
        self.assertEqual(elevation_cache.main(["fetch-terrain", "--sources", str(sources), "--into", str(into),
                                               "--endpoint", self.endpoint]), 1)

    def test_a_redirect_is_an_error_not_a_second_address(self):
        elsewhere = []

        class Redirect(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path.startswith("/storage/"):
                    self.send_response(302)
                    self.send_header("Location", f"http://127.0.0.1:{self.server.server_address[1]}/elsewhere")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                else:
                    elsewhere.append(self.path)
                    self.send_error(500)

            def log_message(self, *arguments):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Redirect)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        url = elevation_cache.object_url(f"http://127.0.0.1:{server.server_address[1]}", self.BUCKET, "family/meta.tar")
        with self.assertRaisesRegex(elevation_cache.CacheError, "family/meta.tar: HTTP 302"):
            elevation_cache.fetch_object(url, elevation_cache.Token(self.endpoint), self.root / "download", 10, "0" * 64)
        self.assertEqual(elsewhere, [])

    def test_a_directory_that_holds_other_files_is_left_alone(self):
        self.raw.mkdir(parents=True)
        (self.raw / "N52").mkdir()
        (self.raw / "N52" / "N52E013.hgt.gz").write_bytes(b"a tile this build wrote")
        report = self.restore()
        self.assertIn("holds files that were not restored from this set; it is left alone", report["sets"]["raw"]["reason"])
        self.assertEqual(files_of(self.raw), {"N52/N52E013.hgt.gz": b"a tile this build wrote"})
        self.assertEqual(self.requests, [])
        # An empty directory, as setup.sh leaves it, is fine.
        self.opened.mkdir(parents=True)
        self.assertTrue(self.restore([("opened-400", self.opened, True)])["sets"]["opened-400"]["restored"])

    def test_restored_tiles_a_later_build_wrote_over_are_not_called_restored(self):
        self.assertTrue(self.restore()["sets"]["raw"]["restored"])
        # A build under other settings wrote its own tiles and cell list into the directory,
        # and its run reported on other sets.
        (self.raw / "cells.txt").write_text("N52E013 " + "0" * 64 + "\n")
        self.restore([("opened-400", self.opened, False)])
        self.requests.clear()
        report = self.restore()
        self.assertFalse(report["sets"]["raw"]["restored"])
        self.assertIn("holds files that were not restored from this set", report["sets"]["raw"]["reason"])
        self.assertEqual(self.requests, [])
        self.assertTrue((self.raw / "restore.json").exists())

    def test_a_second_attempt_keeps_that_the_set_was_restored_when_the_build_wrote_cells_again(self):
        first = self.restore()["sets"]["raw"]
        # A source had moved: this run's build wrote a cell again, and the stage is then run a second time.
        (self.raw / "cells.txt").write_text((self.raw / "cells.txt").read_text().replace("N52E013 ", "N52E013 0")[:-2] + "\n")
        elevation_cache.compare(self.report, log=self.lines.append)
        self.requests.clear()
        again = self.restore()["sets"]["raw"]
        self.assertEqual((again["restored"], again["restoredAt"], again["tilesAsRecorded"]), (True, first["restoredAt"], False))
        self.assertEqual(self.requests, [])
        self.assertIn("raw: restored by an earlier attempt; the build has written cells again since", self.lines)
        self.assertEqual(elevation_cache.failed_sets(self.restore()), [])
        # Tiles that were never restored there are not called restored on the word of an old report.
        (self.raw / "restore.json").unlink()
        self.assertFalse(self.restore()["sets"]["raw"]["restored"])

    def test_every_failure_is_reported_and_leaves_nothing_behind(self):
        # A fault of the tool itself is no reason to stop the build, and no secret either.
        with patch.object(elevation_cache, "restore_meta", side_effect=RuntimeError("a bug")), \
                contextlib.redirect_stderr(io.StringIO()) as errors:
            self.assertIn("the restore tool failed: RuntimeError: a bug", self.reason())
        self.assertIn("Traceback", errors.getvalue())
        # A record that cannot be used: every set says so, and the bucket is not asked.
        self.requests.clear()
        usable = self.record.read_text()
        self.record.write_text(usable.replace("bicino-routing-elevation-cache-v1", "v0"))
        report = self.restore([("raw", self.raw, True), ("opened-400", self.opened, False)])
        self.assertEqual(elevation_cache.failed_sets(report), ["raw", "opened-400"])
        self.assertIn("is not a usable record: its schema is not", report["sets"]["opened-400"]["reason"])
        self.assertEqual(json.loads(self.report.read_text()), report)
        self.assertEqual(self.requests, [])
        # What an attempt at a set the record no longer keeps left beside its directory is removed.
        self.record.write_text(usable)
        left = elevation_cache.staging_of(self.opened)
        (left / "N52").mkdir(parents=True)
        report = self.restore([("opened-200", self.opened, False)])
        self.assertEqual((report["sets"]["opened-200"]["kept"], left.exists()), (False, False))

    def test_a_proxy_named_by_the_environment_is_not_used(self):
        # urllib reads the proxies when the tool starts, so this needs a process of its own.
        # Through this proxy nothing would arrive.
        environment = {key: value for key, value in os.environ.items() if key.lower() != "no_proxy"}
        environment.update(http_proxy="http://127.0.0.1:9", HTTP_PROXY="http://127.0.0.1:9", all_proxy="http://127.0.0.1:9")
        ran = subprocess.run([sys.executable, str(BUILDER / "elevation_cache.py"), "verify", "--record", str(self.record),
                              "--set", "raw", "--band", "S0.tar", "--work", str(self.root / "work"),
                              "--endpoint", self.endpoint], capture_output=True, text=True, env=environment, timeout=60)
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        self.assertIn("meta.tar, S0.tar of gs://test-elevation/family/raw-", ran.stdout)

    def test_a_killed_restore_keeps_its_finished_bands_and_no_others(self):
        record = elevation_cache.load_record(self.record)
        self.refuse["raw/S1.tar"] = 403
        with self.assertRaises(elevation_cache.CacheError):
            # restore_set alone leaves what it assembled, as a kill does.
            elevation_cache.restore_set(record, "raw", self.raw, endpoint=self.endpoint, jobs=1, log=self.lines.append)
        staging = elevation_cache.staging_of(self.raw)
        self.assertTrue((staging / "N52" / "N52E013.hgt.gz").exists())
        (staging / "S10").mkdir()
        (staging / "S10" / "S10E120.hgt.gz.partial").write_bytes(b"half a tile")
        self.assertFalse(self.raw.exists())
        self.refuse.clear()
        self.requests.clear()
        self.assertTrue(self.restore()["sets"]["raw"]["restored"])
        self.assertEqual([key for key, _, _ in self.requests], ["raw/meta.tar", "raw/S1.tar"])
        restored = files_of(self.raw)
        del restored["restore.json"]
        self.assertEqual(restored, files_of(self.built["raw"]))
        # A finished band that has since lost a tile is not moved into place.
        with self.assertRaises(elevation_cache.CacheError):
            self.refuse["opened-400/S1.tar"] = 403
            elevation_cache.restore_set(record, "opened-400", self.opened, endpoint=self.endpoint, jobs=1,
                                        log=self.lines.append)
        self.refuse.clear()
        (elevation_cache.staging_of(self.opened) / "N52" / "N52E014.hgt.gz").unlink()
        report = self.restore([("opened-400", self.opened, True)])
        self.assertIn("opened-400: 1 cells are missing and 0 are extra", report["sets"]["opened-400"]["reason"])
        self.assertFalse(self.opened.exists() or elevation_cache.staging_of(self.opened).exists())
        # What an attempt at another set left is not built on.
        other = self.root / "scratch" / "other"
        left = elevation_cache.staging_of(other) / ".shards"
        left.mkdir(parents=True)
        (left / "state.json").write_text(json.dumps({"set": "raw", "manifestSha256": "0" * 64, "cellListSha256": "0" * 64}))
        (left / "N5.tar.done").write_text(json.dumps({"sha256": record.sets["raw"]["shards"][0]["sha256"]}))
        self.requests.clear()
        self.assertTrue(self.restore([("raw", other, True)])["sets"]["raw"]["restored"])
        self.assertEqual(len(self.requests), 4)

    def test_after_the_build_the_report_says_whether_the_tiles_are_still_the_recorded_ones(self):
        self.restore()
        entry = elevation_cache.compare(self.report, log=self.lines.append)["sets"]["raw"]
        self.assertEqual((entry["tilesAsRecorded"], entry["manifestAsRecorded"]), (True, True))
        # The build writes the manifest again; with another runtime it is other bytes over the same tiles.
        manifest = self.raw / "elevation-manifest.json"
        manifest.write_text(manifest.read_text().replace("1.4.4", "1.5.0"))
        entry = elevation_cache.compare(self.report, log=self.lines.append)["sets"]["raw"]
        self.assertEqual((entry["tilesAsRecorded"], entry["manifestAsRecorded"]), (True, False))
        self.assertIn("raw: the tiles are the recorded ones; the build wrote the manifest again", self.lines[-1])
        # A source that moved makes the build write cells again.
        (self.raw / "cells.txt").write_text("N52E013 " + "0" * 64 + "\n")
        entry = elevation_cache.compare(self.report, log=self.lines.append)["sets"]["raw"]
        self.assertIs(entry["tilesAsRecorded"], False)
        self.assertIn("the tiles are no longer the ones elevation-cache-test.json pins", self.lines[-1])
        self.assertIs(json.loads(self.report.read_text())["sets"]["raw"]["tilesAsRecorded"], False)

    def test_verify_checks_the_bucket_and_keeps_nothing(self):
        work = self.root / "work"
        elevation_cache.verify(self.record, "raw", work, endpoint=self.endpoint, jobs=1, log=self.lines.append)
        self.assertIn("every tar of gs://test-elevation/family/raw-", self.lines[-1])
        elevation_cache.verify(self.record, "raw", work, only=["S0.tar"], endpoint=self.endpoint, log=self.lines.append)
        self.assertEqual([key for key, _, _ in self.requests[-2:]], ["raw/meta.tar", "raw/S0.tar"])
        self.assertEqual(list(work.iterdir()), [])
        with self.assertRaisesRegex(elevation_cache.CacheError, "no band tar N9.tar"):
            elevation_cache.verify(self.record, "raw", work, only=["N9.tar"], endpoint=self.endpoint, log=self.lines.append)
        path = self.tar_path("raw", "S0.tar")
        path.write_bytes(path.read_bytes()[:-1] + b"x")
        with self.assertRaisesRegex(elevation_cache.CacheError, "S0.tar is not the pinned file"):
            elevation_cache.verify(self.record, "raw", work, endpoint=self.endpoint, jobs=1, log=self.lines.append)
        self.assertEqual(list(work.iterdir()), [])

    def test_a_record_must_be_whole_to_be_used(self):
        pristine = json.loads(self.record.read_text())
        self.assertEqual(elevation_cache.record_problems(pristine), [])

        def broken(change):
            record = json.loads(json.dumps(pristine))
            change(record)
            self.record.write_text(json.dumps(record))
            with self.assertRaises(elevation_cache.CacheError) as raised:
                elevation_cache.load_record(self.record)
            return str(raised.exception)

        raw = lambda record: record["sets"]["raw"]  # noqa: E731
        self.assertIn("schema", broken(lambda record: record.update(schema="other")))
        self.assertIn("bucket", broken(lambda record: record.update(bucket="gs://Bucket/")))
        self.assertIn("holds no sets", broken(lambda record: record.update(sets={})))
        self.assertIn("prefix", broken(lambda record: raw(record).update(prefix="../other")))
        self.assertIn("manifestSha256", broken(lambda record: raw(record).pop("manifestSha256")))
        self.assertIn("one meta.tar", broken(lambda record: raw(record)["shards"].pop()))
        self.assertIn("neither meta.tar nor a band", broken(lambda record: raw(record)["shards"][0].update(name="../N5.tar")))
        self.assertIn("has no SHA-256", broken(lambda record: raw(record)["shards"][0].update(sha256="abc")))
        self.assertIn("the bands hold 4 tiles for 5 cells", broken(lambda record: raw(record)["shards"].pop(1)))
        self.record.write_text("not json")
        with self.assertRaisesRegex(elevation_cache.CacheError, "cannot read the record"):
            elevation_cache.load_record(self.record)

    def test_only_a_finished_set_is_packed_and_the_same_bytes_every_time(self):
        first = json.loads(self.record.read_text())
        self.assertEqual([shard["name"] for shard in first["sets"]["raw"]["shards"]],
                         ["N5.tar", "S0.tar", "S1.tar", "meta.tar"])
        self.assertEqual([shard["files"] for shard in first["sets"]["raw"]["shards"]], [3, 1, 1, 8])
        self.assertTrue(first["sets"]["opened-400"]["prefix"].startswith("family/opened-400-"))
        again = elevation_cache.pack(self.root / "again.json", self.root / "again", self.BUCKET, "family",
                                     list(self.built.items()))
        self.assertEqual(again["sets"], first["sets"])
        (self.built["raw"] / "S10" / "S10E120.hgt.gz").unlink()
        with self.assertRaisesRegex(elevation_cache.CacheError, "the tiles on disk are not the cells of cells.txt"):
            elevation_cache.pack(self.root / "bad.json", self.root / "bad", self.BUCKET, "family", [("raw", self.built["raw"])])

    def test_the_command_tells_restored_from_not_restored(self):
        arguments = ["restore", "--record", str(self.record), "--report", str(self.report), "--jobs", "1",
                     "--endpoint", self.endpoint + "/", "--set", "raw", str(self.raw)]
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(elevation_cache.main([*arguments, "--set-if-kept", "opened-200", str(self.opened)]), 0)
            self.assertIn("raw: restored 5 cells into", output.getvalue())
            self.refuse["opened-400/meta.tar"] = 403
            self.assertEqual(elevation_cache.main([*arguments, "--set-if-kept", "opened-400", str(self.opened)]),
                             elevation_cache.NOT_RESTORED)
            # A set that must be there and is not kept is a failure too.
            self.assertEqual(elevation_cache.main([*arguments, "--set", "opened-200", str(self.opened)]),
                             elevation_cache.NOT_RESTORED)
            self.assertEqual(elevation_cache.main(["compare", "--report", str(self.report)]), 0)
            self.assertEqual(elevation_cache.main(["check", "--record", str(self.record)]), 0)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            elevation_cache.main(["restore", "--record", str(self.record), "--set", "raw", "relative/dir"])

    def test_the_script_restores_several_bands_in_processes_of_their_own(self):
        # As the stage runs it: the file itself, with more than one tar to take at once.
        ran = subprocess.run([sys.executable, str(BUILDER / "elevation_cache.py"), "restore", "--record", str(self.record),
                              "--report", str(self.report), "--jobs", "3", "--endpoint", self.endpoint,
                              "--set", "raw", str(self.raw), "--set-if-kept", "opened-400", str(self.opened)],
                             capture_output=True, text=True, timeout=120)
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        for tar in ("N5.tar", "S0.tar", "S1.tar"):
            self.assertRegex(ran.stdout, rf"raw: {tar} \d+ bytes, \d tiles checked")
        restored = files_of(self.raw)
        del restored["restore.json"]
        self.assertEqual(restored, files_of(self.built["raw"]))
        # A worker's refusal comes back to the report as the bucket's, not as a fault of the tool.
        shutil.rmtree(self.opened)
        self.refuse["opened-400/S1.tar"] = 403
        ran = subprocess.run([sys.executable, str(BUILDER / "elevation_cache.py"), "restore", "--record", str(self.record),
                              "--report", str(self.report), "--jobs", "3", "--endpoint", self.endpoint,
                              "--set", "opened-400", str(self.opened)], capture_output=True, text=True, timeout=120)
        self.assertEqual(ran.returncode, elevation_cache.NOT_RESTORED, ran.stdout + ran.stderr)
        reason = json.loads(self.report.read_text())["sets"]["opened-400"]["reason"]
        self.assertIn("may not read family/opened-400-", reason)
        self.assertNotIn("the restore tool failed", reason)
        self.assertFalse(self.opened.exists() or elevation_cache.staging_of(self.opened).exists())

    def test_the_stand_in_serves_only_the_buckets_own_files(self):
        (self.root / "secret").write_text("outside the bucket")
        for path in (f"/storage/v1/b/{self.BUCKET}/o/..%2Fsecret?alt=media",
                     f"/storage/v1/b/other/o/{urllib.parse.quote(str(self.tar_path('raw', 'S0.tar').relative_to(self.bucket)), safe='')}?alt=media",
                     "/secret"):
            with self.assertRaises(urllib.error.HTTPError) as refused:
                urllib.request.urlopen(self.endpoint + path)
            refused.exception.close()
            self.assertEqual(refused.exception.code, 404, path)


class ElevationCacheRecordTests(unittest.TestCase):
    """The pinned record of the tiles kept in the bucket must stay checkable."""

    RECORD = json.loads((ROUTING / "releases" / "elevation-cache-2026-11-26.json").read_text())
    BANDS = [f"N{band}.tar" for band in range(9)] + [f"S{band}.tar" for band in range(10)] + ["meta.tar"]

    def test_every_shard_of_both_sets_is_pinned(self):
        self.assertEqual((self.RECORD["schema"], self.RECORD["bucket"]),
                         ("bicino-routing-elevation-cache-v1", "bicino-routing-elevation"))
        self.assertEqual(set(self.RECORD["sets"]), {"raw", "opened-400"})
        for name, tiles in self.RECORD["sets"].items():
            with self.subTest(set=name):
                self.assertEqual([shard["name"] for shard in tiles["shards"]], self.BANDS)
                self.assertEqual(sum(shard["bytes"] for shard in tiles["shards"]), tiles["shardBytes"])
                # One file per cell in the bands; the receipts are in meta.tar.
                self.assertEqual(sum(shard["files"] for shard in tiles["shards"][:-1]), tiles["cells"])
                self.assertEqual(tiles["cells"], 26475)
                self.assertGreater(tiles["shardBytes"], tiles["tileBytes"])
                for shard in tiles["shards"]:
                    self.assertRegex(shard["sha256"], r"^[0-9a-f]{64}$")
                    self.assertRegex(shard["md5"], r"^[A-Za-z0-9+/]{22}==$")
                # The prefix names the set by its manifest.
                self.assertTrue(tiles["prefix"].endswith(f"-{tiles['manifestSha256'][:12]}/"), tiles["prefix"])
                self.assertRegex(tiles["cellListSha256"], r"^[0-9a-f]{64}$")

    def test_the_restore_tool_accepts_the_record(self):
        record = elevation_cache.load_record(ROUTING / "releases" / "elevation-cache-2026-11-26.json")
        self.assertEqual((record.bucket, sorted(record.sets)), ("bicino-routing-elevation", ["opened-400", "raw"]))
        self.assertEqual(elevation_cache.object_url(elevation_cache.GOOGLE, record.bucket,
                                                    record.sets["raw"]["prefix"] + "N0.tar"),
                         "https://storage.googleapis.com/storage/v1/b/bicino-routing-elevation/o/"
                         "copernicus-2021%2Fraw-d53d9beb3206%2FN0.tar?alt=media")

    def test_the_opened_set_names_the_raw_set_it_was_opened_from(self):
        raw, opened = self.RECORD["sets"]["raw"], self.RECORD["sets"]["opened-400"]
        self.assertIsNone(raw["method"])
        self.assertEqual((opened["method"]["name"], opened["method"]["radiusMetres"]), ("grey-opening", 400.0))
        self.assertEqual(opened["method"]["input"],
                         {"manifestSha256": raw["manifestSha256"], "cellListSha256": raw["cellListSha256"]})


if __name__ == "__main__":
    unittest.main()
