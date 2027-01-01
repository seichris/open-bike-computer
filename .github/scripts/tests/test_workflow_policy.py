from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[3]
WORKFLOW_ROOT = REPO_ROOT / ".github" / "workflows"
WORKFLOW_SCRIPTS_ROOT = REPO_ROOT / ".github" / "scripts"
sys.path.insert(0, str(WORKFLOW_SCRIPTS_ROOT))
import workflow_policy  # noqa: E402
CACHE_ACTION_SHA = "55cc8345863c7cc4c66a329aec7e433d2d1c52a9"
CORE_FIRMWARE_TARGETS = {
    "WAVESHARE_AMOLED_175",
    "WAVESHARE_AMOLED_175_PRODUCTION",
    "WAVESHARE_AMOLED_206",
    "WAVESHARE_AMOLED_206_PRODUCTION",
}
REMOTE_DEBUG_FIRMWARE_TARGETS = {
    "WAVESHARE_AMOLED_175_REMOTE_DEBUG",
    "WAVESHARE_AMOLED_206_REMOTE_DEBUG",
    # The experimental GNSS 1.75 variant's remote-debug profile.
    "WAVESHARE_AMOLED_175_GNSS_REMOTE_DEBUG",
}
DIAGNOSTIC_FIRMWARE_TARGETS = {
    *REMOTE_DEBUG_FIRMWARE_TARGETS,
    "WAVESHARE_AMOLED_175_MAPIO_DIAGNOSTICS",
    "WAVESHARE_AMOLED_175_DISPLAY_TEST",
    "WAVESHARE_AMOLED_175_POWER_METRICS",
    "WAVESHARE_AMOLED_175_LIGHT_SLEEP",
    "WAVESHARE_AMOLED_206_MAPIO_DIAGNOSTICS",
    "WAVESHARE_AMOLED_206_DISPLAY_TEST",
    "WAVESHARE_AMOLED_206_POWER_METRICS",
    "WAVESHARE_AMOLED_206_LIGHT_SLEEP",
}
JOB_KEY_PATTERN = re.compile(
    r'(?:"(?P<double>[A-Za-z_][A-Za-z0-9_-]*)"|'
    r"'(?P<single>[A-Za-z_][A-Za-z0-9_-]*)'|"
    r"(?P<plain>[A-Za-z_][A-Za-z0-9_-]*)):"
    r"\s*(?:&[A-Za-z_][A-Za-z0-9_-]*\s*)?(?:#.*)?"
)
CLEAN_BUILDER_PATTERN = re.compile(
    r"(?:run:\s*)?env -u LD_LIBRARY_PATH(?:\s+[A-Z_]+=\S*)* "
    r"python3? tools/build_firmware\.py\s+.+"
)


def workflow_source(filename: str) -> str:
    return (WORKFLOW_ROOT / filename).read_text(encoding="utf-8")


def workflow_paths(root: Path = WORKFLOW_ROOT) -> tuple[Path, ...]:
    return tuple(sorted((*root.glob("*.yml"), *root.glob("*.yaml"))))


def workflow_sources(root: Path = WORKFLOW_ROOT) -> tuple[tuple[str, str], ...]:
    return tuple(
        (path.name, path.read_text(encoding="utf-8"))
        for path in workflow_paths(root)
    )


def firmware_builder_lines(source: str) -> tuple[str, ...]:
    return tuple(
        line.strip()
        for line in source.splitlines()
        if re.search(r"\bpython3?\s+tools/build_firmware\.py\b", line)
        and not line.lstrip().startswith("#")
    )


def mapping_block(source: str, key: str, *, indent: int) -> str:
    lines = source.splitlines()
    marker = f"{' ' * indent}{key}:"
    try:
        start = lines.index(marker)
    except ValueError as error:
        raise AssertionError(f"missing YAML mapping key: {key}") from error

    end = len(lines)
    for index in range(start + 1, len(lines)):
        line = lines[index]
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        line_indent = len(line) - len(line.lstrip())
        if line_indent <= indent:
            end = index
            break
    return "\n".join(lines[start:end])


def child_mapping_blocks(
    source: str, parent_key: str, *, indent: int
) -> tuple[tuple[str, str], ...]:
    parent_lines = mapping_block(source, parent_key, indent=indent).splitlines()
    child_indent = indent + 2
    children: list[tuple[str, int]] = []
    for index, line in enumerate(parent_lines[1:], start=1):
        line_indent = len(line) - len(line.lstrip())
        match = JOB_KEY_PATTERN.fullmatch(line.strip())
        if line_indent == child_indent and match:
            children.append((next(group for group in match.groups() if group), index))

    blocks = []
    for child_index, (key, start) in enumerate(children):
        end = (
            children[child_index + 1][1]
            if child_index + 1 < len(children)
            else len(parent_lines)
        )
        blocks.append((key, "\n".join(parent_lines[start:end])))
    return tuple(blocks)


def sequence_mapping_blocks(
    source: str, parent_key: str, *, indent: int
) -> tuple[str, ...]:
    parent_lines = mapping_block(source, parent_key, indent=indent).splitlines()
    item_indent = indent + 2
    item_starts = []
    for index, line in enumerate(parent_lines[1:], start=1):
        line_indent = len(line) - len(line.lstrip())
        if line_indent == item_indent and line.lstrip().startswith("-"):
            item_starts.append(index)

    blocks = []
    property_indent = item_indent + 2
    for item_index, start in enumerate(item_starts):
        end = (
            item_starts[item_index + 1]
            if item_index + 1 < len(item_starts)
            else len(parent_lines)
        )
        raw_lines = parent_lines[start:end]
        first_match = re.fullmatch(rf"\s{{{item_indent}}}-\s*(.*)", raw_lines[0])
        if not first_match:
            continue
        normalized = [first_match.group(1)]
        for line in raw_lines[1:]:
            normalized.append(
                line[property_indent:]
                if line.startswith(" " * property_indent)
                else line
            )
        blocks.append("\n".join(normalized))
    return tuple(blocks)


def is_verified_download_cache_step(step: str) -> bool:
    if not re.search(
        rf"(?m)^uses:\s*actions/cache@(?:v6|{CACHE_ACTION_SHA})\s*(?:#.*)?$",
        step,
    ):
        return False
    if re.search(r"(?m)^if:", step):
        return False
    try:
        with_block = mapping_block(step, "with", indent=0)
    except AssertionError:
        return False
    return bool(
        re.search(
            r"(?m)^\s{2}path:\s*(?:esp32/)?\.pio/open-bike-build/downloads"
            r"\s*(?:#.*)?$",
            with_block,
        )
    )


def firmware_builder_jobs(source: str) -> tuple[tuple[str, str], ...]:
    return tuple(
        (job, block)
        for job, block in child_mapping_blocks(source, "jobs", indent=0)
        if firmware_builder_lines(block)
    )


def firmware_builder_steps(job_block: str) -> tuple[str, ...]:
    return tuple(
        step
        for step in sequence_mapping_blocks(job_block, "steps", indent=4)
        if firmware_builder_lines(step)
    )


def matrix_targets(source: str) -> set[str]:
    return set(
        re.findall(r"^\s+- (WAVESHARE_AMOLED_[A-Z0-9_]+)$", source, re.MULTILINE)
    )


class WorkflowPolicyTests(unittest.TestCase):
    def assert_firmware_builders_clear_library_overrides(
        self, root: Path = WORKFLOW_ROOT
    ) -> None:
        builder_count = 0
        violations = []
        for workflow, source in workflow_sources(root):
            jobs = firmware_builder_jobs(source)
            all_commands = firmware_builder_lines(source)
            job_commands = tuple(
                command
                for _, block in jobs
                for command in firmware_builder_lines(block)
            )
            builder_count += len(all_commands)
            if sorted(all_commands) != sorted(job_commands):
                violations.append(
                    f"{workflow}: builder command exists outside a recognized job"
                )
            for job, block in jobs:
                steps = firmware_builder_steps(block)
                block_commands = firmware_builder_lines(block)
                step_commands = tuple(
                    command for step in steps for command in firmware_builder_lines(step)
                )
                if sorted(block_commands) != sorted(step_commands):
                    violations.append(
                        f"{workflow}:{job}: builder command exists outside a run step"
                    )
                for step in steps:
                    if re.search(r"(?m)^if:", step):
                        violations.append(
                            f"{workflow}:{job}: builder step is conditional"
                        )
                    for command in firmware_builder_lines(step):
                        if not CLEAN_BUILDER_PATTERN.fullmatch(command):
                            violations.append(
                                f"{workflow}:{job}: unsafe builder command: {command}"
                            )
        self.assertGreater(builder_count, 0)
        self.assertEqual((), tuple(violations))

    def assert_firmware_builders_reuse_verified_downloads(
        self, root: Path = WORKFLOW_ROOT
    ) -> None:
        builder_jobs = tuple(
            (workflow, job, block)
            for workflow, source in workflow_sources(root)
            if workflow
            not in {
                "firmware-runtime-refresh.yml",
                "firmware-runtime-performance.yml",
            }
            for job, block in firmware_builder_jobs(source)
        )
        self.assertTrue(builder_jobs)
        violations = []
        for workflow, job, block in builder_jobs:
            steps = sequence_mapping_blocks(block, "steps", indent=4)
            cache_indices = tuple(
                index
                for index, step in enumerate(steps)
                if is_verified_download_cache_step(step)
            )
            builder_indices = tuple(
                index
                for index, step in enumerate(steps)
                if firmware_builder_lines(step)
            )
            if not builder_indices or not all(
                any(cache_index < builder_index for cache_index in cache_indices)
                for builder_index in builder_indices
            ):
                violations.append(
                    f"{workflow}:{job}: missing active verified-download cache "
                    "before builder step"
                )
        self.assertEqual((), tuple(violations))

    def test_default_and_diagnostic_firmware_matrices_stay_separate(self) -> None:
        general_ci = workflow_source("ci.yml")
        router = (REPO_ROOT / ".github/scripts/changed_components.py").read_text(
            encoding="utf-8"
        )
        diagnostic_targets = matrix_targets(
            workflow_source("firmware-diagnostics.yml")
        )

        self.assertEqual(set(), matrix_targets(general_ci))
        self.assertIn(
            "target: ${{ fromJSON(needs.changes.outputs.firmware_targets) }}",
            general_ci,
        )
        for target in CORE_FIRMWARE_TARGETS | REMOTE_DEBUG_FIRMWARE_TARGETS:
            with self.subTest(target=target):
                self.assertIn(f'"{target}"', router)
        self.assertEqual(DIAGNOSTIC_FIRMWARE_TARGETS, diagnostic_targets)

    def test_pull_request_remote_debug_builds_verify_metrics_routes(self) -> None:
        general_ci = workflow_source("ci.yml")

        self.assertIn(
            "Verify remote-debug artifacts include renderer metrics routes",
            general_ci,
        )
        self.assertIn("if: contains(matrix.target, '_REMOTE_DEBUG')", general_ci)
        self.assertIn('"/device-debug/v1/metrics"', general_ci)
        self.assertIn('"/device-debug/v1/metrics/window"', general_ci)
        self.assertIn('route.encode("utf-8") + b"\\0"', general_ci)

    def test_radio_artifact_gate_distinguishes_the_206_display_probe(self) -> None:
        step = workflow_source("ci.yml").split(
            "      - name: Verify World Radio preview artifact gate", 1
        )[1].split("      - name:", 1)[0]
        script = textwrap.dedent(step.split("run: |", 1)[1])
        radio = b"World Radio preview artifact v1"
        probe = b"Waveshare 2.06 display probe complete; holding before RTC/IMU/SD/LVGL/BLE/touch init"
        self.assertIn(probe, (REPO_ROOT / "esp32/src/main.cpp").read_bytes())
        with tempfile.TemporaryDirectory() as work:
            for profile, expected in (
                ("WAVESHARE_AMOLED_206_DISPLAY_TEST", probe),
                ("WAVESHARE_AMOLED_175_DISPLAY_TEST", radio),
                ("WAVESHARE_AMOLED_206", radio),
                ("WAVESHARE_AMOLED_206_PRODUCTION", None),
                ("WAVESHARE_AMOLED_206_LIFECYCLE_QUALIFICATION", None),
            ):
                artifact = Path(work) / ".pio/build" / profile / "firmware.bin"
                artifact.parent.mkdir(parents=True)
                for data in (b"", radio, probe, radio + probe):
                    with self.subTest(profile=profile, data=data):
                        artifact.write_bytes(data)
                        result = subprocess.run(
                            ["bash", "-e", "-c", script], cwd=work,
                            env={**os.environ, "BUILD_ENVIRONMENT": profile},
                        )
                        if expected == probe:
                            allowed = probe in data and radio not in data
                        elif expected == radio:
                            allowed = radio in data
                        else:
                            allowed = radio not in data
                        self.assertEqual(result.returncode == 0, allowed)

    def test_pull_request_ordinary_builds_verify_persistent_diagnostics_routes(self) -> None:
        general_ci = workflow_source("ci.yml")

        self.assertIn(
            "Verify ordinary artifacts include persistent diagnostics capability",
            general_ci,
        )
        self.assertIn('"/device-diagnostics/v1/"', general_ci)
        self.assertIn('"storage_gap"', general_ci)
        self.assertIn(
            "if: ${{ !contains(matrix.target, '_REMOTE_DEBUG') }}",
            general_ci,
        )

    def test_ios_workout_suite_does_not_repeat_ride_diagnostics_xctest(self) -> None:
        general_ci = workflow_source("ci.yml")

        self.assertNotIn("Run ride diagnostics XCTest target", general_ci)
        self.assertNotIn("run-ride-diagnostics-xctest.sh", general_ci)
        self.assertIn("--check ios-simulator", general_ci)
        registry = json.loads((REPO_ROOT / "tools/development/checks.json").read_text())
        simulator = next(c for c in registry["checks"] if c["id"] == "ios-simulator")
        self.assertIn("./scripts/run-workout-platform-tests.sh ios", simulator["command"])
        self.assertIn("./scripts/run-workout-platform-tests.sh watchos", simulator["command"])

    def test_release_container_owns_watch_build_validation(self) -> None:
        general_ci = workflow_source("ci.yml")

        self.assertNotIn("Build watch app", general_ci)
        self.assertNotIn("-target BikeComputerWatch", general_ci)
        self.assertIn("--check ios-build-containers", general_ci)
        registry = json.loads((REPO_ROOT / "tools/development/checks.json").read_text())
        containers = next(c for c in registry["checks"] if c["id"] == "ios-build-containers")
        self.assertIn("ios_build.py", containers["command"])
        helper = (REPO_ROOT / "tools/development/ios_build.py").read_text()
        self.assertIn('("Debug", "Release")', helper)
        self.assertIn("verify-release-container.sh", helper)
        self.assertIn("verify-development-container.sh", helper)

    def test_ios_platform_tests_share_only_job_scoped_derived_data(self) -> None:
        general_ci = workflow_source("ci.yml")
        ios = mapping_block(general_ci, "ios-platform", indent=2)

        self.assertIn(
            'CI_DERIVED_DATA_PATH=$RUNNER_TEMP/BikeComputerDerivedData',
            ios,
        )
        self.assertIn('>> "$GITHUB_ENV"', ios)
        self.assertNotIn("actions/cache", ios)

    def test_general_ci_does_not_repeat_after_merge(self) -> None:
        general_ci = workflow_source("ci.yml")

        self.assertNotRegex(general_ci, r"(?m)^  push:")
        self.assertIn("  pull_request:\n", general_ci)
        self.assertIn("  workflow_call:\n", general_ci)
        self.assertIn("  workflow_dispatch:\n", general_ci)
        self.assertIn("  cancel-in-progress: true\n", general_ci)

    def test_ready_prs_and_merge_groups_restore_full_ci(self) -> None:
        general_ci = workflow_source("ci.yml")
        pull_request = mapping_block(general_ci, "pull_request", indent=2)
        merge_group = mapping_block(general_ci, "merge_group", indent=2)
        changes = mapping_block(general_ci, "changes", indent=2)

        for event_type in ("opened", "synchronize", "reopened", "ready_for_review"):
            with self.subTest(event_type=event_type):
                self.assertIn(f"      - {event_type}", pull_request)
        self.assertIn("      - checks_requested", merge_group)
        self.assertIn("heavy_ci: ${{ steps.policy.outputs.heavy_ci }}", changes)
        self.assertIn("PULL_REQUEST_DRAFT", changes)
        self.assertIn("github.event.merge_group.base_sha", changes)
        self.assertIn("github.event.merge_group.head_sha", changes)

    def test_cache_workflow_selects_one_macos_job_or_all_eight_profiles(self) -> None:
        source = workflow_source("firmware-cache-qualification.yml")
        axes = {}
        for axis in ("runner", "environment"):
            expression = re.search(rf"(?m)^        {axis}: (.+)$", source)
            self.assertIsNotNone(expression)
            branches = re.fullmatch(
                r"\$\{\{ fromJSON\(inputs\.qualification == 'macos' && '(.*?)' \|\| '(.*?)'\) \}\}",
                expression.group(1),
            )
            self.assertIsNotNone(branches)
            axes[axis] = tuple(json.loads(branch) for branch in branches.groups())
        self.assertEqual(["macos-15"], axes["runner"][0])
        self.assertEqual(["WAVESHARE_AMOLED_175"], axes["environment"][0])
        self.assertEqual({"ubuntu-24.04", "macos-15"}, set(axes["runner"][1]))
        self.assertEqual(CORE_FIRMWARE_TARGETS, set(axes["environment"][1]))
        self.assertIn("default: full", mapping_block(source, "workflow_dispatch", indent=2))
        self.assertIn("benchmark_firmware_cache.py", source)
        self.assertIn("if: always()", source)

    def test_ci_comparison_is_opt_in_and_covers_both_shipping_families(self) -> None:
        source = workflow_source("firmware-cache-qualification.yml")
        self.assertIn("if: inputs.qualification != 'compare-ci'", mapping_block(source, "qualify", indent=2))
        targets = mapping_block(source, "targets", indent=2)
        self.assertIn("if: inputs.qualification == 'compare-ci'", targets)
        self.assertIn('select_firmware_targets("all")', targets)
        compare = mapping_block(source, "compare", indent=2)
        self.assertIn("fromJSON(needs.targets.outputs.profiles)", compare)
        self.assertIn("--compare-ci", compare)
        self.assertIn("max-parallel: 10", compare)
        self.assertIn("if: always()", compare)

    def test_cache_benchmarks_are_manual_only_and_pr_ci_keeps_fast_tests(self) -> None:
        benchmark_names = ("firmware-cache-qualification.yml", "firmware-runtime-performance.yml")
        for filename in benchmark_names:
            trigger = mapping_block(workflow_source(filename), "on", indent=0)
            self.assertEqual(["  workflow_dispatch:"], re.findall(r"(?m)^  [a-z_]+:$", trigger))
            for caller, source in workflow_sources():
                with self.subTest(benchmark=filename, caller=caller):
                    self.assertNotIn(f"uses: ./.github/workflows/{filename}", source)
        source = workflow_source("ci.yml")
        self.assertNotIn("firmware-cache", source)
        self.assertNotIn("FIRMWARE_CACHE_QUALIFICATION", source)
        self.assertNotIn("CACHE_RESULT", source)
        host = mapping_block(source, "esp32-host", indent=2)
        self.assertIn("--check esp32-host-firmware-manifest-tests", host)
        registry = json.loads((REPO_ROOT / "tools/development/checks.json").read_text())
        check = next(c for c in registry["checks"] if c["id"] == "esp32-host-firmware-manifest-tests")
        self.assertEqual("python3 -m unittest discover -s tools/tests", check["command"])
        self.assertEqual(".", check["cwd"])
        self.assertIn("--check esp32-host-gui-layout-host-tests", host)
        cache_check = next(c for c in registry["checks"] if c["id"] == "esp32-host-gui-layout-host-tests")
        self.assertEqual("esp32", cache_check["cwd"])
        for suite in ("test_shared_firmware_cache", "test_firmware_compile_cache", "test_firmware_download_cache"):
            self.assertIn(f"tools.tests.{suite}", cache_check["command"])
        esp32 = mapping_block(source, "esp32", indent=2)
        self.assertIn("uses: ./.github/actions/firmware-build-cache", esp32)
        self.assertIn("tools/build_firmware.py", esp32)

    def test_regular_firmware_failures_still_block_ci_gate(self) -> None:
        gate = mapping_block(workflow_source("ci.yml"), "gate", indent=2)
        script = textwrap.dedent(gate.split("        run: |\n", 1)[1])
        environment = {
            **os.environ, "CHANGES_RESULT": "success", "FIRMWARE_BUILD_CHANGED": "true",
            "FIRMWARE_HOST_CHANGED": "true", "HEAVY_CI": "true", "IOS_CHANGED": "false", "IOS_NATIVE_CHANGED": "false", "IOS_SIMULATOR_CHANGED": "false", "ZONE_CHANGED": "true", "ZONE_RESULT": "success",
            "MAP_BACKEND_CHANGED": "false", "OSM_CHANGED": "false",
            "ESP32_RESULT": "success", "HOST_RESULT": "success",
            **{name: "skipped" for name in ("IOS_FAST_RESULT", "IOS_RESULT", "IOS_PLATFORM_RESULT", "MAP_RESULT")},
        }
        for component in ("ESP32_RESULT", "HOST_RESULT"):
            for result in ("success", "failure", "cancelled", "skipped"):
                with self.subTest(component=component, result=result):
                    completed = subprocess.run(
                        ["bash", "-c", script], capture_output=True, text=True,
                        env={**environment, component: result},
                    )
                    self.assertEqual(
                        0 if result == "success" else 1, completed.returncode,
                        completed.stdout + completed.stderr,
                    )

    def test_every_registered_firmware_host_check_is_reachable_in_ci(self):
        host = mapping_block(workflow_source("ci.yml"), "esp32-host", indent=2)
        registry = json.loads((REPO_ROOT / "tools/development/checks.json").read_text())["checks"]
        expected = {c["id"] for c in registry if c["component"] == "firmware_host"}
        invoked = set(re.findall(r"--check ([a-z0-9-]+)", host))
        self.assertEqual(expected - invoked, set(), "Registered firmware checks omitted by CI")
        for step in sequence_mapping_blocks(host, 'steps', indent=4):
            match = re.search(r'--check ([a-z0-9-]+)', step)
            if match:
                self.assertIn("if: contains(fromJSON(needs.changes.outputs.firmware_host_checks), '" + match[1] + "')", step)

    def test_host_scope_validation_rejects_empty_unknown_or_malformed_selection(self):
        host = mapping_block(workflow_source('ci.yml'), 'esp32-host', indent=2)
        step = next(s for s in sequence_mapping_blocks(host, 'steps', indent=4)
                    if s.startswith('name: Validate selected host checks\n'))
        script = textwrap.dedent(step.split('run: |\n', 1)[1])
        for value, expected in ((['esp32-host-usb-recovery-status'], 0), ([], 1),
                                (['unknown'], 1), (['esp32-host-usb-recovery-status'] * 2, 1),
                                ('esp32-host-usb-recovery-status', 1), ([None], 1)):
            result = subprocess.run(['bash', '-euo', 'pipefail', '-c', script], cwd=REPO_ROOT,
                env={**os.environ, 'FIRMWARE_HOST_CHECKS': json.dumps(value)}, capture_output=True)
            self.assertEqual(result.returncode == 0, expected == 0, result.stderr)

    def test_all_selected_gate_inputs_reject_missing_failed_cancelled_or_skipped_results(self):
        gate = mapping_block(workflow_source("ci.yml"), "gate", indent=2)
        script = textwrap.dedent(gate.split("        run: |\n", 1)[1])
        selections = ("FIRMWARE_BUILD_CHANGED", "FIRMWARE_HOST_CHANGED", "HEAVY_CI", "IOS_CHANGED",
                      "IOS_NATIVE_CHANGED", "IOS_SIMULATOR_CHANGED", "MAP_BACKEND_CHANGED", "OSM_CHANGED", "ZONE_CHANGED")
        results = ("CHANGES_RESULT", "ESP32_RESULT", "HOST_RESULT", "IOS_FAST_RESULT", "IOS_RESULT",
                   "IOS_PLATFORM_RESULT", "MAP_RESULT", "ZONE_RESULT")
        environment = {**os.environ, **dict.fromkeys(selections, "true"), **dict.fromkeys(results, "success")}
        def run(overrides):
            return subprocess.run(["bash", "-euo", "pipefail", "-c", script],
                                  env={**environment, **overrides}, capture_output=True).returncode
        self.assertEqual(run({}), 0)
        for key in results:
            for value in ("", "failure", "cancelled", "skipped"):
                with self.subTest(key=key, value=value):
                    self.assertNotEqual(run({key: value}), 0)
        for key in selections:
            with self.subTest(selection=key):
                self.assertNotEqual(run({key: ""}), 0)
        # A release-tool-only host selection does not require the wire/display
        # contracts, but the gate still requires that unselected job to skip.
        host_only = {**dict.fromkeys(selections, 'false'), 'FIRMWARE_HOST_CHANGED': 'true', 'HEAVY_CI': 'true',
                     **dict.fromkeys(results, 'skipped'), 'CHANGES_RESULT': 'success', 'HOST_RESULT': 'success'}
        self.assertEqual(run(host_only), 0)
        self.assertNotEqual(run({**host_only, 'ZONE_RESULT': 'success'}), 0)

    def test_each_ios_job_failure_blocks_the_gate(self):
        gate = mapping_block(workflow_source("ci.yml"), "gate", indent=2)
        self.assertIn("- ios-platform", gate)
        script = textwrap.dedent(gate.split("        run: |\n", 1)[1])
        environment = {**os.environ, "CHANGES_RESULT": "success", "FIRMWARE_BUILD_CHANGED": "false",
            "FIRMWARE_HOST_CHANGED": "false", "HEAVY_CI": "true", "IOS_CHANGED": "true", "IOS_NATIVE_CHANGED": "true", "IOS_SIMULATOR_CHANGED": "true", "ZONE_CHANGED": "true", "ZONE_RESULT": "success",
            "MAP_BACKEND_CHANGED": "false", "OSM_CHANGED": "false",
            "ESP32_RESULT": "skipped", "HOST_RESULT": "skipped",
            "MAP_RESULT": "skipped", "IOS_FAST_RESULT": "success", "IOS_RESULT": "success", "IOS_PLATFORM_RESULT": "success"}
        self.assertEqual(subprocess.run(["bash", "-c", script], env=environment, capture_output=True).returncode, 0)
        for key in ("IOS_RESULT", "IOS_PLATFORM_RESULT"):
            for value in ("failure", "cancelled", "skipped"):
                with self.subTest(key=key, value=value):
                    self.assertNotEqual(subprocess.run(["bash", "-c", script],
                        env={**environment, key: value}, capture_output=True).returncode, 0)
        fast_only = {**environment, "IOS_NATIVE_CHANGED":"false", "IOS_SIMULATOR_CHANGED":"false", "IOS_RESULT":"skipped", "IOS_PLATFORM_RESULT":"skipped"}
        self.assertEqual(subprocess.run(["bash", "-c", script],env=fast_only,capture_output=True).returncode,0)
        for key in ("IOS_RESULT","IOS_PLATFORM_RESULT"):
            self.assertNotEqual(subprocess.run(["bash", "-c", script],env={**fast_only,key:"success"},capture_output=True).returncode,0)

    def test_native_build_ci_still_requires_fresh_exact_evidence(self):
        ci = workflow_source("ci.yml")
        app = mapping_block(ci,"ios",indent=2)
        simulator = mapping_block(ci,"ios-platform",indent=2)
        self.assertIn("--fresh --evidence",app)
        self.assertIn('BICINO_REQUIRE_BUILD_EVIDENCE: "1"',app)
        self.assertIn("needs.changes.outputs.ios_native == 'true'", app)
        self.assertIn("needs.changes.outputs.ios_simulator == 'true'", simulator)

    def test_draft_prs_keep_fast_checks_and_skip_heavy_jobs(self) -> None:
        general_ci = workflow_source("ci.yml")
        esp32 = mapping_block(general_ci, "esp32", indent=2)
        ios_fast = mapping_block(general_ci, "ios-fast", indent=2)
        ios = mapping_block(general_ci, "ios", indent=2)
        host = mapping_block(general_ci, "esp32-host", indent=2)
        gate = mapping_block(general_ci, "gate", indent=2)

        self.assertIn("needs.changes.outputs.heavy_ci == 'true'", esp32)
        self.assertIn("if: needs.changes.outputs.ios == 'true'", ios_fast)
        self.assertNotIn("needs.changes.outputs.heavy_ci", ios_fast)
        self.assertIn("needs.changes.outputs.heavy_ci == 'true'", ios)
        self.assertNotIn("needs.changes.outputs.heavy_ci", host)
        self.assertIn("- ios-fast", gate)
        self.assertIn("HEAVY_CI", gate)
        self.assertIn("IOS_FAST_RESULT", gate)
        self.assertIn("fromJSON(needs.changes.outputs.ios_shards)", ios_fast)
        self.assertIn("fail-fast: false", ios_fast)
        self.assertIn("toJSON(matrix.shard.checks)", ios_fast)
        self.assertIn("ios-fast-evidence-${{ matrix.shard.id }}", ios_fast)
        self.assertIn("--reuse-local", ios_fast)
        self.assertIn(
            'test "$FIRMWARE_BUILD_CHANGED" = true && test "$HEAVY_CI" = true',
            gate,
        )
        self.assertIn(
            'test "$IOS_NATIVE_CHANGED" = true && test "$HEAVY_CI" = true',
            gate,
        )

    def test_concurrency_separates_events_and_manual_scopes(self) -> None:
        general_ci = workflow_source("ci.yml")

        self.assertIn("github.event_name", general_ci)
        self.assertIn("inputs.scope || 'auto'", general_ci)
        self.assertIn("inputs.firmware_hardware || '175'", general_ci)

    def test_firmware_build_and_host_routing_stay_independent(self) -> None:
        general_ci = workflow_source("ci.yml")
        changes = mapping_block(general_ci, "changes", indent=2)
        esp32 = mapping_block(general_ci, "esp32", indent=2)
        host = mapping_block(general_ci, "esp32-host", indent=2)
        gate = mapping_block(general_ci, "gate", indent=2)

        self.assertIn(
            "firmware_build: ${{ steps.components.outputs.firmware_build }}",
            changes,
        )
        self.assertIn(
            "firmware_host: ${{ steps.components.outputs.firmware_host }}",
            changes,
        )
        self.assertIn(
            "firmware_targets: ${{ steps.components.outputs.firmware_targets }}",
            changes,
        )
        self.assertIn("needs.changes.outputs.firmware_build == 'true'", esp32)
        self.assertIn("needs.changes.outputs.heavy_ci == 'true'", esp32)
        self.assertIn(
            "if: needs.changes.outputs.firmware_host == 'true'",
            host,
        )
        self.assertIn("FIRMWARE_BUILD_CHANGED", gate)
        self.assertIn("FIRMWARE_HOST_CHANGED", gate)

    def test_206_firmware_ci_is_explicitly_dispatched(self) -> None:
        general_ci = workflow_source("ci.yml")
        instructions = (REPO_ROOT / "AGENTS.md").read_text(encoding="utf-8")

        self.assertEqual(2, general_ci.count('default: "175"'))
        self.assertIn('          - "206"', general_ci)
        self.assertIn("--firmware-hardware \"$FIRMWARE_HARDWARE\"", general_ci)
        self.assertIn("gh workflow run ci.yml", instructions)
        self.assertIn("firmware_hardware=206", instructions)
        self.assertIn("previous_run_id", instructions)
        self.assertIn("gh run watch", instructions)

    def test_partial_manual_runs_do_not_publish_the_protected_gate(self) -> None:
        general_ci = workflow_source("ci.yml")

        self.assertIn("Manual CI Gate", general_ci)
        self.assertIn("refs/heads/deploy/map-platform-production", general_ci)
        self.assertIn("refs/heads/deploy/map-platform-development", general_ci)
        self.assertIn("Validate the protected partial gate scope", general_ci)
        self.assertIn('":(exclude)${deployment_lock}"', general_ci)
        self.assertIn(
            "deployment_lock=map-platform/deploy/compose.yaml",
            general_ci,
        )
        self.assertIn(
            "deployment_lock=map-platform/deploy/compose.development.yaml",
            general_ci,
        )

    def test_release_tags_use_one_gated_validation_orchestrator(self) -> None:
        general_ci = workflow_source("ci.yml")
        diagnostic_ci = workflow_source("firmware-diagnostics.yml")
        candidate = workflow_source("firmware-release-candidate.yml")
        release = workflow_source("firmware-release.yml")

        self.assertIn("  workflow_call:\n", general_ci)
        self.assertIn("github.ref_type == 'tag'", general_ci)
        self.assertNotIn('      - "v*"', general_ci)
        self.assertIn("  workflow_call:\n", diagnostic_ci)
        self.assertNotIn('      - "v*"', diagnostic_ci)
        self.assertIn('      - "v*"', candidate)
        self.assertNotIn('      - "v*"', release)
        self.assertIn("uses: ./.github/workflows/ci.yml", candidate)
        self.assertIn("firmware_hardware: all", candidate)
        self.assertIn(
            "uses: ./.github/workflows/firmware-diagnostics.yml", candidate
        )
        self.assertIn(
            "      - build\n      - diagnostics\n      - validate\n", candidate
        )
        candidate_permissions = mapping_block(candidate, "permissions", indent=0)
        self.assertIn("  attestations: read", candidate_permissions)
        self.assertIn("  contents: read", candidate_permissions)
        self.assertIn("  packages: read", candidate_permissions)
        self.assertNotIn("write", candidate_permissions)
        self.assertNotIn("secrets.", candidate)
        self.assertNotRegex(candidate, r"(?m)^    environment:")

        self.assertIn("  workflow_run:\n", release)
        self.assertIn("      - Firmware Release Candidate", release)
        gate_job = mapping_block(release, "gate", indent=2)
        self.assertIn("firmware_release_gate.py", gate_job)
        self.assertIn("run_attempt", (
            REPO_ROOT / ".github" / "scripts" / "firmware_release_gate.py"
        ).read_text(encoding="utf-8"))
        self.assertIn("git merge-base --is-ancestor", gate_job)
        self.assertIn('"${RELEASE_TAG}^{commit}"', gate_job)
        self.assertIn("ref: ${{ github.sha }}", gate_job)
        publish_job = mapping_block(release, "publish", indent=2)
        self.assertIn("needs: gate", publish_job)
        self.assertIn("environment: firmware-release", publish_job)
        self.assertIn("contents: write", publish_job)
        self.assertNotIn("pages: write", publish_job)
        self.assertNotIn(
            "    env:\n      GH_TOKEN: ${{ github.token }}\n      FIRMWARE_MANIFEST_SIGNING_PRIVATE_KEY",
            publish_job,
        )
        signing_step = next(
            block
            for block in sequence_mapping_blocks(publish_job, "steps", indent=4)
            if "name: Generate signed manifests" in block
        )
        self.assertIn("FIRMWARE_MANIFEST_SIGNING_PRIVATE_KEY", signing_step)
        self.assertIn("Re-resolve the protected branch and release tag", publish_job)
        deploy_job = mapping_block(release, "deploy-pages", indent=2)
        self.assertIn("pages: write", deploy_job)
        self.assertNotIn("FIRMWARE_MANIFEST_SIGNING_PRIVATE_KEY", deploy_job)

    def test_release_publishes_signed_factory_flash_bundles(self) -> None:
        candidate = workflow_source("firmware-release-candidate.yml")
        release = workflow_source("firmware-release.yml")
        immutable_preflight = (
            REPO_ROOT
            / ".github"
            / "actions"
            / "require-immutable-releases"
            / "action.yml"
        ).read_text(encoding="utf-8")

        self.assertIn("name: verified-production-${{ matrix.environment }}", candidate)
        self.assertNotIn("tools/build_firmware.py", candidate)
        self.assertIn("--factory-output-dir", workflow_source("ci.yml"))
        self.assertIn("firmware_release_candidate.py record", candidate)
        self.assertNotIn("tools/package_factory_firmware.py", candidate)
        self.assertNotIn("FIRMWARE_MANIFEST_SIGNING_PRIVATE_KEY", candidate)
        self.assertIn("firmware_release_candidate.py verify", release)
        self.assertIn("firmware_release_candidate.py extract", release)
        self.assertIn("actions/artifacts/${artifact_id}/zip", release)
        self.assertIn("sha256sum", release)
        self.assertIn("${target}.factory.tar.gz", release)
        self.assertIn("${target}.factory-bundle.json", release)
        self.assertIn("tools/factory_release_manifest.py", release)
        self.assertIn(
            '--output "${release_assets}/${target}.factory-release.json"',
            release,
        )
        self.assertNotIn("find dist -name '*.bin'", release)
        self.assertNotIn("--clobber", release)
        self.assertIn("--draft", release)
        self.assertIn("tools/verify_github_release_assets.py", release)
        self.assertIn("already exists; refusing to replace assets", release)
        self.assertIn('"repos/${GITHUB_REPOSITORY}/releases/${release_id}"', release)
        self.assertIn("expected exactly one matching draft release", release)
        self.assertIn(
            "uses: ./.github/actions/require-immutable-releases", release
        )
        self.assertIn("--require-immutable", release)
        self.assertIn("X-GitHub-Api-Version: 2026-03-10", release)
        self.assertIn(
            "actions/create-github-app-token@bcd2ba49218906704ab6c1aa796996da409d3eb1",
            immutable_preflight,
        )
        self.assertIn("permission-administration: read", immutable_preflight)
        self.assertIn(
            "repositories: ${{ github.event.repository.name }}", immutable_preflight
        )
        self.assertIn("/immutable-releases", immutable_preflight)
        self.assertIn("--require-hashes --only-binary=:all: --no-deps", release)
        self.assertIn("tools/firmware-signing-requirements.txt", release)
        self.assertNotIn("pip install --upgrade cryptography", release)

    def test_release_and_recovery_pin_pages_upload(self) -> None:
        release = workflow_source("firmware-release.yml")
        expected = "uses: actions/upload-pages-artifact@184611a949513b20f61dfa428290541c8711cfdf # v5.0.1"
        for job in ("publish", "recover-pages"):
            with self.subTest(job=job):
                block = mapping_block(release, job, indent=2)
                uploads = [
                    line
                    for step in sequence_mapping_blocks(block, "steps", indent=4)
                    for line in step.splitlines()
                    if line.startswith("uses: actions/upload-pages-artifact@")
                ]
                self.assertEqual(uploads, [expected])

    def test_release_pages_recovery_accepts_only_attested_immutable_assets(self) -> None:
        release = workflow_source("firmware-release.yml")
        recovery = mapping_block(release, "recover-pages", indent=2)

        self.assertIn("  workflow_dispatch:\n", release)
        self.assertIn("if: github.event_name == 'workflow_dispatch'", recovery)
        self.assertIn("attestations: read", recovery)
        self.assertIn("contents: read", recovery)
        self.assertNotIn("contents: write", recovery)
        self.assertIn("must run from the default branch", recovery)
        self.assertIn("ref: ${{ github.event.repository.default_branch }}", recovery)
        self.assertNotIn("ref: ${{ inputs.release_tag }}", recovery)
        self.assertIn("--require-immutable", recovery)
        self.assertIn('gh release verify "${RELEASE_TAG}"', recovery)
        self.assertIn('gh release verify-asset "${RELEASE_TAG}"', recovery)
        self.assertIn(
            "actions/deploy-pages@368f82528645a54fb793d4d04e342629a3f51346 # v5.0.1",
            recovery,
        )
        self.assertNotIn("FIRMWARE_MANIFEST_SIGNING_PRIVATE_KEY", recovery)

    def test_release_and_recovery_stage_layout_ota_channels(self) -> None:
        release = workflow_source("firmware-release.yml")
        publish_job = mapping_block(release, "publish", indent=2)
        recovery = mapping_block(release, "recover-pages", indent=2)
        signing_step = next(
            block
            for block in sequence_mapping_blocks(publish_job, "steps", indent=4)
            if "name: Generate signed manifests" in block
        )
        # Both jobs stage the legacy and dual-4-MiB channels through one tool;
        # neither may copy a single latest manifest over the legacy path.
        for block in (signing_step, recovery):
            self.assertIn("tools/firmware_ota_channels.py", block)
            self.assertIn("--public-dir public/firmware", block)
            self.assertNotIn('"public/firmware/${target}/manifest.json"', block)
        self.assertIn('--output "${release_assets}/${target}.manifest.json"', signing_step)
        self.assertLess(signing_step.index("tools/web_flasher_manifest.py"),
                        signing_step.index("tools/firmware_ota_channels.py"))
        self.assertIn("exactly four OTA channel manifests", recovery)

    def test_production_ci_extracts_and_checks_factory_bundles(self) -> None:
        general_ci = workflow_source("ci.yml")

        self.assertIn("Verify production factory bundle packaging", general_ci)
        self.assertIn("if: endsWith(matrix.target, '_PRODUCTION')", general_ci)
        self.assertIn("--factory-output-dir", general_ci)
        self.assertNotIn("tools/package_factory_firmware.py", general_ci)
        self.assertIn("tar -xzf", general_ci)
        self.assertIn("sha256sum --check SHA256SUMS", general_ci)
        # E-paper production is compile/size qualification only; never package it.
        self.assertIn('"${BUILD_ENVIRONMENT}" == WAVESHARE_AMOLED_*_PRODUCTION', general_ci)
        self.assertIn("startsWith(matrix.target, 'WAVESHARE_AMOLED_')", general_ci)
        self.assertIn('          - "397"', general_ci)
        self.assertIn('          - "175_gnss"', general_ci)
        # The experimental GNSS variant is never packaged as a factory bundle.
        self.assertIn('"${BUILD_ENVIRONMENT}" != *_GNSS_PRODUCTION', general_ci)
        self.assertIn("!contains(matrix.target, '_GNSS')", general_ci)

    def test_promotion_contract_requires_the_aggregate_gate(self) -> None:
        agent_instructions = (REPO_ROOT / "AGENTS.md").read_text(encoding="utf-8")

        self.assertIn("Merge only after **CI Gate**", agent_instructions)
        self.assertNotIn("Merge only after **Map Backend**", agent_instructions)

    def test_host_tests_keep_a_clean_firmware_build_environment(self) -> None:
        general_ci = workflow_source("ci.yml")
        host_job = mapping_block(general_ci, "esp32-host", indent=2)

        self.assertNotIn("actions/setup-python", host_job)
        self.assertIn("python3-cryptography", host_job)
        self.assertIn("--check esp32-host-firmware-manifest-tests", host_job)
        registry = json.loads((REPO_ROOT / "tools/development/checks.json").read_text())
        check = next(c for c in registry["checks"] if c["id"] == "esp32-host-firmware-manifest-tests")
        self.assertEqual(check["command"], "python3 -m unittest discover -s tools/tests")
        self.assertEqual(check["cwd"], ".")

    def test_runtime_refresh_reads_the_wrapped_candidate_contract(self) -> None:
        runtime_refresh = workflow_source("firmware-runtime-refresh.yml")

        self.assertRegex(runtime_refresh, r"(?m)^on:\n  workflow_dispatch:\n")
        self.assertNotRegex(runtime_refresh, r"(?m)^  pull_request:")
        self.assertEqual(
            runtime_refresh.count(
                'test -z "$(git status --porcelain=v1 --untracked-files=all)"'
            ),
            2,
        )
        self.assertIn("set -o pipefail", runtime_refresh)
        self.assertIn(
            'json.load(open(sys.argv[1]))["target"]["bundle"]["sha256"]',
            runtime_refresh,
        )
        self.assertNotIn(
            'json.load(open(sys.argv[1]))["bundle"]["sha256"]',
            runtime_refresh,
        )
        self.assertIn("tools/firmware_runtime_publication.py identity", runtime_refresh)
        self.assertIn("--factory-output-dir", runtime_refresh)
        self.assertIn("firmware-runtime-review-summary", runtime_refresh)

    def test_runtime_publication_is_manual_approval_gated_and_create_only(self) -> None:
        publication = workflow_source("firmware-runtime-publish.yml")
        validate = mapping_block(publication, "validate", indent=2)
        publish = mapping_block(publication, "publish", indent=2)

        self.assertRegex(publication, r"(?m)^on:\n  workflow_dispatch:\n")
        self.assertNotRegex(publication, r"(?m)^  (?:push|pull_request|schedule):")
        self.assertIn("  contents: read", publication)
        self.assertNotIn("contents: write", validate)
        self.assertIn("environment: firmware-runtime-publication", publish)
        self.assertIn("contents: write", publish)
        self.assertIn("candidate run does not match", validate)
        self.assertIn("requires human reviewers", validate)
        self.assertIn("verify-staged", publish)
        self.assertIn("tools/verify_github_release_assets.py", publish)
        self.assertIn("already exists; refusing to replace it", publish)
        self.assertIn(
            "uses: ./.github/actions/require-immutable-releases", publish
        )
        self.assertIn("--require-immutable", publish)
        self.assertIn("Runtime tag ${release_tag} already exists", publish)
        self.assertIn("runtime release tag does not bind", publish)
        self.assertIn("X-GitHub-Api-Version: 2026-03-10", publish)
        self.assertNotIn("--clobber", publication)

    def test_runtime_performance_gate_uses_five_native_samples(self) -> None:
        performance = workflow_source("firmware-runtime-performance.yml")

        self.assertIn("linux-x86_64-cp313", performance)
        self.assertIn("macos-arm64-cp313", performance)
        self.assertIn("for sample_index in 1 2 3 4 5", performance)
        self.assertIn("--runtime-check-only", performance)
        self.assertIn("check_firmware_runtime_performance.py", performance)

    def test_runtime_documentation_does_not_restore_the_removed_resolver_boundary(self) -> None:
        sources = "\n".join(
            (REPO_ROOT / path).read_text(encoding="utf-8")
            for path in ("AGENTS.md", "CONTRIBUTING.md", "esp32/README.md")
        )

        self.assertNotIn("first-run online Python dependency resolver", sources)
        self.assertNotIn("initial Python standard library", sources)
        self.assertIn("complete initial caller", sources)

    def test_host_job_mapping_stops_at_the_next_peer(self) -> None:
        source = (
            "jobs:\n"
            "  esp32-host:\n"
            "    steps:\n"
            "      - run: python3 -m unittest\n"
            "  unrelated:\n"
            "    uses: actions/setup-python@v7\n"
        )

        host_job = mapping_block(source, "esp32-host", indent=2)

        self.assertIn("python3 -m unittest", host_job)
        self.assertNotIn("actions/setup-python", host_job)

    def test_builder_scanner_includes_block_scalar_commands(self) -> None:
        source = (
            "steps:\n"
            "  - run: |\n"
            "      python tools/build_firmware.py WAVESHARE_AMOLED_175\n"
        )

        self.assertEqual(
            ("python tools/build_firmware.py WAVESHARE_AMOLED_175",),
            firmware_builder_lines(source),
        )

    def test_workflow_discovery_includes_yml_and_yaml(self) -> None:
        with tempfile.TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            for filename in ("builder.yml", "release.yaml", "ignored.txt"):
                (root / filename).write_text("name: test\n", encoding="utf-8")

            self.assertEqual(
                ("builder.yml", "release.yaml"),
                tuple(path.name for path in workflow_paths(root)),
            )

    def test_builder_cache_association_stays_job_scoped(self) -> None:
        source = (
            "jobs:\n"
            "  cached-non-builder:\n"
            "    steps:\n"
            "      - uses: actions/cache@v6\n"
            "  uncached-builder:\n"
            "    steps:\n"
            "      - run: env -u LD_LIBRARY_PATH python tools/build_firmware.py TEST\n"
        )

        self.assertEqual(
            (("uncached-builder", mapping_block(source, "uncached-builder", indent=2)),),
            firmware_builder_jobs(source),
        )
        self.assertNotIn("actions/cache", firmware_builder_jobs(source)[0][1])

    def test_quoted_and_commented_job_keys_cannot_hide_unsafe_builders(self) -> None:
        with tempfile.TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            (root / "safe.yml").write_text(
                "jobs:\n"
                "  safe:\n"
                "    steps:\n"
                "      - run: env -u LD_LIBRARY_PATH python tools/build_firmware.py SAFE\n",
                encoding="utf-8",
            )
            (root / "fifth.yaml").write_text(
                "jobs:\n"
                '  "fifth-builder": # valid YAML comment\n'
                "    steps:\n"
                "      - run: python tools/build_firmware.py UNSAFE\n",
                encoding="utf-8",
            )

            with self.assertRaises(AssertionError):
                self.assert_firmware_builders_clear_library_overrides(root)

    def test_commented_peer_keys_cannot_lend_cache_to_builder(self) -> None:
        with tempfile.TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            (root / "builder.yaml").write_text(
                "jobs:\n"
                "  uncached-builder:\n"
                "    steps:\n"
                "      - run: env -u LD_LIBRARY_PATH python tools/build_firmware.py TEST\n"
                "  unrelated: # valid YAML comment\n"
                "    steps:\n"
                "      - uses: actions/cache@v6\n"
                "        with:\n"
                "          path: .pio/open-bike-build/downloads\n",
                encoding="utf-8",
            )

            with self.assertRaises(AssertionError):
                self.assert_firmware_builders_reuse_verified_downloads(root)

    def test_anchored_job_keys_cannot_hide_unsafe_builders(self) -> None:
        with tempfile.TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            (root / "builder.yml").write_text(
                "jobs:\n"
                "  anchored-builder: &firmware_job\n"
                "    steps:\n"
                "      - run: python tools/build_firmware.py UNSAFE\n",
                encoding="utf-8",
            )

            with self.assertRaises(AssertionError):
                self.assert_firmware_builders_clear_library_overrides(root)

    def test_commented_cache_lines_cannot_satisfy_builder_policy(self) -> None:
        with tempfile.TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            (root / "builder.yml").write_text(
                "jobs:\n"
                "  uncached-builder:\n"
                "    steps:\n"
                "      # - uses: actions/cache@v6\n"
                "      #   with:\n"
                "      #     path: .pio/open-bike-build/downloads\n"
                "      - run: env -u LD_LIBRARY_PATH python tools/build_firmware.py TEST\n",
                encoding="utf-8",
            )

            with self.assertRaises(AssertionError):
                self.assert_firmware_builders_reuse_verified_downloads(root)

    def test_unrelated_yaml_fields_cannot_satisfy_builder_cache_policy(self) -> None:
        mutations = {
            "job-env.yml": (
                "jobs:\n"
                "  builder:\n"
                "    env:\n"
                "      uses: actions/cache@v6\n"
                "      path: .pio/open-bike-build/downloads\n"
                "    steps:\n"
                "      - run: env -u LD_LIBRARY_PATH python tools/build_firmware.py TEST\n"
            ),
            "disabled-cache.yml": (
                "jobs:\n"
                "  builder:\n"
                "    steps:\n"
                "      - uses: actions/cache@v6\n"
                "        if: ${{ false }}\n"
                "        with:\n"
                "          path: .pio/open-bike-build/downloads\n"
                "      - run: env -u LD_LIBRARY_PATH python tools/build_firmware.py TEST\n"
            ),
            "split-cache.yml": (
                "jobs:\n"
                "  builder:\n"
                "    steps:\n"
                "      - uses: actions/cache@v6\n"
                "        with:\n"
                "          path: /tmp/unrelated\n"
                "      - run: env -u LD_LIBRARY_PATH python tools/build_firmware.py TEST\n"
                "        env:\n"
                "          path: .pio/open-bike-build/downloads\n"
            ),
            "block-scalar.yml": (
                "jobs:\n"
                "  builder:\n"
                "    steps:\n"
                "      - run: |\n"
                "          echo 'uses: actions/cache@v6'\n"
                "          echo 'path: .pio/open-bike-build/downloads'\n"
                "          env -u LD_LIBRARY_PATH python tools/build_firmware.py TEST\n"
            ),
            "late-cache.yml": (
                "jobs:\n"
                "  builder:\n"
                "    steps:\n"
                "      - run: env -u LD_LIBRARY_PATH python tools/build_firmware.py TEST\n"
                "      - uses: actions/cache@v6\n"
                "        with:\n"
                "          path: .pio/open-bike-build/downloads\n"
            ),
        }
        for filename, source in mutations.items():
            with self.subTest(filename=filename):
                with tempfile.TemporaryDirectory() as temporary_directory:
                    root = Path(temporary_directory)
                    (root / filename).write_text(source, encoding="utf-8")

                    with self.assertRaises(AssertionError):
                        self.assert_firmware_builders_reuse_verified_downloads(root)

    def test_builder_policy_requires_an_active_exact_run_command(self) -> None:
        mutations = {
            "job-env.yml": (
                "jobs:\n"
                "  builder:\n"
                "    env:\n"
                "      NOTE: env -u LD_LIBRARY_PATH python tools/build_firmware.py TEST\n"
                "    steps:\n"
                "      - uses: actions/cache@v6\n"
                "        with:\n"
                "          path: .pio/open-bike-build/downloads\n"
            ),
            "echo.yml": (
                "jobs:\n"
                "  builder:\n"
                "    steps:\n"
                "      - run: echo env -u LD_LIBRARY_PATH python tools/build_firmware.py TEST\n"
            ),
            "disabled.yml": (
                "jobs:\n"
                "  builder:\n"
                "    steps:\n"
                "      - run: env -u LD_LIBRARY_PATH python tools/build_firmware.py TEST\n"
                "        if: ${{ false }}\n"
            ),
        }
        for filename, source in mutations.items():
            with self.subTest(filename=filename):
                with tempfile.TemporaryDirectory() as temporary_directory:
                    root = Path(temporary_directory)
                    (root / filename).write_text(source, encoding="utf-8")

                    with self.assertRaises(AssertionError):
                        self.assert_firmware_builders_clear_library_overrides(root)

    def test_block_scalar_builder_is_bound_to_its_run_step(self) -> None:
        with tempfile.TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            (root / "builder.yml").write_text(
                "jobs:\n"
                "  builder:\n"
                "    steps:\n"
                "      - run: |\n"
                "          env -u LD_LIBRARY_PATH python tools/build_firmware.py TEST\n",
                encoding="utf-8",
            )

            self.assert_firmware_builders_clear_library_overrides(root)

    def test_every_firmware_builder_clears_library_overrides(self) -> None:
        self.assert_firmware_builders_clear_library_overrides()

    def test_every_firmware_builder_reuses_verified_downloads(self) -> None:
        self.assert_firmware_builders_reuse_verified_downloads()


class ImmutableActionPolicyTests(unittest.TestCase):
    def test_repository_external_actions_are_immutable(self) -> None:
        self.assertEqual(workflow_policy.validate_repository(REPO_ROOT), [])

    def test_mutable_action_tags_and_branches_are_rejected(self) -> None:
        for value in (
            "actions/checkout@v7",
            "owner/action@main",
            "owner/repository/.github/workflows/ci.yml@release",
            "docker://example/action:latest",
        ):
            with self.subTest(value=value):
                use = workflow_policy.WorkflowUse(
                    path=Path("workflow.yml"),
                    line=1,
                    value=value,
                    comment="version",
                )
                self.assertIsNotNone(
                    workflow_policy.validate_workflow_use(use)
                )

    def test_full_shas_digests_and_local_actions_are_allowed(self) -> None:
        values = (
            "./.github/actions/local",
            "./.github/workflows/reusable.yml",
            "actions/checkout@" + "a" * 40,
            "owner/repo/.github/workflows/ci.yml@" + "b" * 40,
            "docker://example/action@sha256:" + "c" * 64,
        )
        for value in values:
            with self.subTest(value=value):
                use = workflow_policy.WorkflowUse(
                    path=Path("workflow.yml"),
                    line=1,
                    value=value,
                    comment="v1",
                )
                self.assertIsNone(
                    workflow_policy.validate_workflow_use(use)
                )

    def test_yaml_scalar_scanner_handles_lists_quotes_and_comments(self) -> None:
        with tempfile.TemporaryDirectory() as temporary_directory:
            path = Path(temporary_directory) / "workflow.yml"
            path.write_text(
                """
# uses: ignored/comment@main
steps:
  - uses: \"actions/checkout@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\" # v7
  - name: Text is not a use
    run: echo 'uses: owner/action@main'
job:
  uses: ./.github/workflows/local.yml
""".lstrip(),
                encoding="utf-8",
            )
            uses = workflow_policy.collect_workflow_uses(path)

        self.assertEqual(
            [(item.value, item.comment) for item in uses],
            [
                (
                    "actions/checkout@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                    "v7",
                ),
                ("./.github/workflows/local.yml", None),
            ],
        )

    def test_noncanonical_uses_keys_cannot_bypass_the_policy(self) -> None:
        with tempfile.TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            workflow_root = root / ".github" / "workflows"
            workflow_root.mkdir(parents=True)
            (workflow_root / "workflow.yml").write_text(
                """
jobs:
  quoted:
    "uses": owner/repository/.github/workflows/ci.yml@main
  flow:
    steps: [{ uses: owner/action@main }]
  script:
    steps:
      - run: |
          printf '{ uses: documentation-only }\\n'
""".lstrip(),
                encoding="utf-8",
            )

            errors = workflow_policy.validate_repository(root)

        self.assertEqual(len(errors), 2)
        self.assertTrue(all("full commit SHA" in error for error in errors))

    def test_external_pin_requires_a_version_comment(self) -> None:
        use = workflow_policy.WorkflowUse(
            path=Path("workflow.yml"),
            line=1,
            value="actions/checkout@" + "a" * 40,
            comment=None,
        )
        self.assertIn(
            "version comment",
            workflow_policy.validate_workflow_use(use),
        )


class FirmwareCoreWarmPolicyTests(unittest.TestCase):
    def test_main_pushes_plan_one_build_only_warm_matrix(self) -> None:
        warm = workflow_source("firmware-core-warm.yml")
        trigger = mapping_block(warm, "on", indent=0)
        self.assertEqual(["  push:", "  schedule:", "  workflow_dispatch:"], re.findall(r"(?m)^  [a-z_]+:$", trigger))
        push = mapping_block(warm, "push", indent=2)
        self.assertIn("      - main\n", push)
        self.assertIn('      - "esp32/**"\n', push)
        self.assertIn('      - ".github/actions/firmware-build-cache/**"\n', push)
        self.assertNotIn("uses: ./.github/workflows/", warm)
        self.assertIn("firmware_core_warm.py", warm)
        self.assertIn("if: github.ref == 'refs/heads/main' && needs.plan.outputs.targets != '[]'", warm)
        self.assertIn("target: ${{ fromJSON(needs.plan.outputs.targets) }}", warm)
        self.assertIn("max-parallel: ${{ github.event_name == 'schedule' && 10 || 5 }}", warm)
        self.assertIn("fail-fast: false", warm)
        action = (REPO_ROOT / ".github/actions/firmware-build-cache/action.yml").read_text()
        self.assertEqual(re.search(r"CORE_HASH: (.+)", action)[1], re.search(r"CORE_HASH: (.+)", warm)[1])
        dispatch = mapping_block(warm, "workflow_dispatch", indent=2)
        for family in ("every", '"175"', '"206"', '"397"', '"175_gnss"'):
            self.assertIn(f"          - {family}\n", dispatch)
        permissions = mapping_block(warm, "permissions", indent=0)
        self.assertIn("  actions: read", permissions)
        self.assertIn("  contents: read", permissions)
        self.assertNotIn("write", permissions)
        self.assertNotIn("secrets.", warm)
        self.assertIn("cancel-in-progress: false", warm)
        # The protected workflow remains independent of main cache publication.
        self.assertNotRegex(workflow_source("ci.yml"), r"(?m)^  push:")
        import changed_components
        selected = changed_components.classify_paths([".github/workflows/firmware-core-warm.yml"])
        self.assertEqual(["firmware_host"], [key for key, value in selected.items() if value])
        selected = changed_components.classify_paths([".github/scripts/firmware_core_artifact.py"])
        self.assertEqual(["firmware_build", "firmware_host"], [key for key, value in selected.items() if value])

    def test_partial_called_scopes_do_not_publish_the_protected_gate(self) -> None:
        gate = mapping_block(workflow_source("ci.yml"), "gate", indent=2)
        self.assertIn("(!inputs.scope || inputs.scope == 'all' ||", gate)
        self.assertIn("format('Manual CI Gate ({0})', inputs.scope)", gate)
        self.assertIn("format('Partial CI Gate ({0})', inputs.scope)", gate)
        promotion = (WORKFLOW_SCRIPTS_ROOT / "dispatch_promotion_ci.py").read_text(encoding="utf-8")
        self.assertIn("run.get('event') in ('pull_request', 'workflow_dispatch')", promotion)

    def test_firmware_core_builds_free_the_runner_disk_first(self) -> None:
        # A cold core key keeps the 6.4 GB verified store, a 5.8 GB entry and a
        # 1.9 GB transport copy side by side; every Linux job that builds a core
        # removes the image's unused SDKs before it restores anything.
        for workflow, job in (
            ("ci.yml", "esp32"),
            ("firmware-core-warm.yml", "warm"),
            ("firmware-diagnostics.yml", "esp32-diagnostics"),
            ("speaker-firmware.yml", "esp32-speaker"),
            ("firmware-runtime-refresh.yml", "firmware-build-validation"),
        ):
            with self.subTest(workflow=workflow):
                block = mapping_block(workflow_source(workflow), job, indent=2)
                steps = sequence_mapping_blocks(block, "steps", indent=4)
                free = [index for index, step in enumerate(steps) if "uses: ./.github/actions/free-runner-disk" in step]
                restore = [index for index, step in enumerate(steps) if "uses: ./.github/actions/firmware-build-cache" in step]
                builds = [index for index, step in enumerate(steps) if "tools/build_firmware.py" in step]
                self.assertEqual(1, len(free), workflow)
                self.assertTrue(builds, workflow)
                self.assertLess(free[0], min(restore + builds), workflow)
        action = (REPO_ROOT / ".github/actions/free-runner-disk/action.yml").read_text(encoding="utf-8")
        self.assertIn("FIRMWARE_RUNNER_DISK schema=1 status=freed", action)
        self.assertIn('if [[ "${RUNNER_OS:-}" != "Linux" ]]', action)

    def test_runner_disk_cleanup_only_when_headroom_is_low(self):
        action = (REPO_ROOT / ".github/actions/free-runner-disk/action.yml").read_text()
        # Run the actual shell guard, replacing all filesystem operations with stubs.
        script = textwrap.dedent(action.split("      run: |\n", 1)[1])
        for free, status in ((32, "skipped"), (31, "freed")):
            stubs = f'RUNNER_OS=Linux\ndf() {{ echo {free * 1024**3}; }}\nsudo() {{ :; }}\n'
            result = subprocess.run(["bash", "-c", stubs + script], check=True, text=True, capture_output=True)
            self.assertIn("status=" + status, result.stdout)

    def test_core_entries_publish_only_from_main_and_restore_read_only(self) -> None:
        esp32 = mapping_block(workflow_source("ci.yml"), "esp32", indent=2)
        self.assertIn("    permissions:\n      actions: read\n      contents: read\n", esp32)
        steps = sequence_mapping_blocks(esp32, "steps", indent=4)
        restore = [step for step in steps if "uses: ./.github/actions/firmware-build-cache" in step]
        self.assertEqual(1, len(restore))
        self.assertIn("id: cache", restore[0])
        self.assertIn("github-token: ${{ github.token }}", restore[0])
        self.assertNotIn("firmware_core_artifact.py pack", esp32)
        warm = mapping_block(workflow_source("firmware-core-warm.yml"), "warm", indent=2)
        self.assertIn("github-token: ${{ github.token }}", warm)
        steps = sequence_mapping_blocks(warm, "steps", indent=4)
        publish = [step for step in steps if "name: ${{ steps.cache.outputs.core-artifact-name }}" in step]
        self.assertEqual(1, len(publish))
        main_only = "if: github.ref == 'refs/heads/main'"
        self.assertIn(main_only, publish[0])
        self.assertIn("compression-level: 0", publish[0])
        self.assertIn("retention-days: 14", publish[0])
        pack = [step for step in steps if "firmware_core_artifact.py pack" in step]
        self.assertEqual(1, len(pack))
        self.assertIn(main_only, pack[0])
        for step in (pack[0], publish[0]):
            self.assertIn("&& steps.core_identity.outputs.publish == 'true'", step)
        self.assertIn("steps.cache.outputs.restored-core-key", warm)
        self.assertIn("steps.cache.outputs.core-artifact-fresh", warm)
        self.assertIn("inputs.force_refresh", warm)
        self.assertIn("firmware_core_artifact.py identity", "\n".join(steps))
        action = (REPO_ROOT / ".github/actions/firmware-build-cache/action.yml").read_text(encoding="utf-8")
        self.assertIn("actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333 # v8.0.2", action)
        self.assertIn("run-id: ${{ steps.lookup.outputs.run-id }}", action)
        self.assertIn('--branch "$PUBLICATION_BRANCH"', action)
        self.assertIn("firmware_core_artifact.py install", action)
        self.assertIn("firmware_core_artifact.py download", action)
        self.assertIn("steps.lookup.outputs.sha256", action)
        self.assertIn("steps.ranges.outputs.ready == 'false'", action)
        self.assertIn("steps.ranges.outputs.ready == 'true' || steps.download.outcome == 'success'", action)
        self.assertIn("if: inputs.github-token != ''\n", action)
        self.assertEqual(2, action.count("continue-on-error: true"))
        self.assertIn("steps.download.outcome == 'success'", action)
        self.assertNotIn("steps.core.", action)
        self.assertNotIn("cores-v1/", "\n".join(line for line in action.splitlines() if "path:" in line))
        self.assertEqual(2, action.count("uses: actions/cache@"))
        self.assertIn("steps.keys.outputs.runtime-key", action)
        self.assertIn("steps.keys.outputs.objects-key", action)
        self.assertIn("OPEN_BIKE_FIRMWARE_EPHEMERAL=1", action)
        for workflow in ("firmware-diagnostics.yml", "speaker-firmware.yml"):
            with self.subTest(workflow=workflow):
                self.assertIn("github-token: ${{ github.token }}", workflow_source(workflow))
                self.assertIn("actions: read", workflow_source(workflow))


if __name__ == "__main__":
    unittest.main()
