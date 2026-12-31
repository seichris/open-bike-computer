from __future__ import annotations

import importlib.util
import io
import unittest
from contextlib import redirect_stdout
import json
from pathlib import Path
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / "changed_components.py"
SPEC = importlib.util.spec_from_file_location("changed_components", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
changed_components = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(changed_components)


class ChangedComponentsTests(unittest.TestCase):
    def test_instruction_template_edit_checks_device_string_freshness_and_ios(self):
        paths = ["ios-app/BikeComputer/RideShared/InstructionTemplates.generated.swift"]
        selected = changed_components.classify_paths(paths)
        self.assertTrue(selected["ios"])
        self.assertTrue(changed_components.native_ios_required(paths))
        self.assertFalse(selected["firmware_build"])
        scopes = changed_components.ci_scopes
        checks = scopes.firmware_host_checks(paths, selected=selected["firmware_host"])
        self.assertTrue(any(check["id"] in checks and "tools.tests.test_device_strings" in check["command"]
                            for check in scopes.registry_checks()))

    def test_pinned_social_renderer_inputs_select_its_build_job(self):
        for path in changed_components.FIRMWARE_RENDER_TEST_PATHS:
            with self.subTest(path=path):
                selected = changed_components.classify_paths([path])
                self.assertTrue(selected["firmware_build"])
                self.assertTrue(selected["firmware_host"])
                self.assertFalse(selected["ios"])

    def test_diagnostics_registry_selects_all_producers_and_consumers(self) -> None:
        for path in ("protocol/diagnostics/registry-v2.json",
                     "tools/generate_diagnostics_contract.py"):
            with self.subTest(path=path):
                self.assertEqual(changed_components.classify_paths([path]), {
                    "firmware_build": True, "firmware_host": True, "ios": True,
                    "map_backend": False, "osm": False,
                })

    def test_diagnostics_cli_and_broker_select_host_tests(self) -> None:
        for path in ("tools/bicino", "tools/bicino_diagnostics/broker.py"):
            with self.subTest(path=path):
                self.assertEqual(changed_components.classify_paths([path]), {
                    "firmware_build": False, "firmware_host": True, "ios": False,
                    "map_backend": False, "osm": False,
                })

    def test_evidence_and_scenario_tools_select_their_consumers(self):
        for path in ("tools/build_evidence.py", "tools/build-and-record-firmware"):
            result = changed_components.classify_paths([path])
            self.assertTrue(result["firmware_build"])
            self.assertTrue(result["firmware_host"])
            self.assertEqual(result["ios"], path == "tools/build_evidence.py")
        for path in ("protocol/scenarios/reconnect.json", "tools/replay_scenario.py"):
            result = changed_components.classify_paths([path])
            self.assertTrue(result["ios"])
            self.assertTrue(result["firmware_host"])
        self.assertTrue(changed_components.classify_paths(["tools/incident_bundle.py"])["firmware_host"])

    def test_host_scenarios_and_source_lists_skip_native_builds(self):
        for path in (*changed_components.IOS_FAST_ONLY_PATHS, "protocol/scenarios/reconnect.json", "ios-app/scripts/tests/test_xcodebuild_evidence_mode.py"):
            with self.subTest(path=path):
                self.assertTrue(changed_components.classify_paths([path])["ios"])
                self.assertFalse(changed_components.native_ios_required([path]))
        for path in ("ios-app/BikeComputer/App.swift", "tools/development/simulator_session.py",
                     "tools/development/ios_build.py", "tools/build_evidence.py"):
            self.assertTrue(changed_components.native_ios_required([path]), path)
        self.assertTrue(changed_components.native_ios_required(["protocol/scenarios/reconnect.json", "ios-app/BikeComputer/App.swift"]))

    def test_registry_changes_scope_old_and_new_consumers(self):
        before = {"schema":1, "checks":[{"id":"host", "component":"ios", "command":"old"},
                                       {"id":"native", "component":"ios_native", "command":"build"}]}
        after = json.loads(json.dumps(before)); after["checks"][0]["command"] = "new"
        affected = changed_components.registry_affected_components(json.dumps(before),json.dumps(after))
        self.assertEqual(affected, {"ios"})
        paths = [changed_components.CHECK_REGISTRY]
        selected = changed_components.classify_paths(paths, registry_components=affected)
        self.assertEqual({key for key,value in selected.items() if value}, {"ios"})
        self.assertFalse(changed_components.native_ios_required(paths, registry_components=affected))
        after["checks"][0]["component"] = "firmware_host"
        self.assertEqual(changed_components.registry_affected_components(json.dumps(before),json.dumps(after)), {"ios","firmware_host"})
        after["checks"] = []
        affected = changed_components.registry_affected_components(json.dumps(before),json.dumps(after))
        self.assertEqual(affected,{"ios","ios_native"})
        self.assertTrue(changed_components.native_ios_required(paths, registry_components=affected))

    def test_registry_unknown_inputs_fall_back_to_all_consumers(self):
        valid = json.dumps({"schema":1,"checks":[]})
        for value in ('invalid', '{"schema":2,"checks":[]}',
                      '{"schema":1,"checks":[{"id":"a","component":"unknown"}]}'):
            self.assertIsNone(changed_components.registry_affected_components(valid,value))
        self.assertTrue(all(changed_components.classify_paths([changed_components.CHECK_REGISTRY]).values()))
        self.assertTrue(changed_components.native_ios_required([changed_components.CHECK_REGISTRY]))

    def test_development_environment_entry_points_select_all_components(self):
        for path in ("tools/dev-setup", "tools/dev-env", "tools/development/environment.py"):
            with self.subTest(path=path):
                self.assertTrue(all(changed_components.classify_paths([path]).values()))
                self.assertTrue(changed_components.native_ios_required([path]))

    def test_development_unit_tests_do_not_select_product_builds(self):
        self.assertFalse(any(changed_components.classify_paths(["tools/development/tests/test_development_checks.py"]).values()))
        self.assertFalse(changed_components.native_ios_required(["tools/development/tests/test_development_checks.py"]))

    def test_github_configuration_and_policy_checker_have_no_product_jobs(self):
        for path in ('.github/dependabot.yml', '.github/scripts/workflow_policy.py'):
            with self.subTest(path=path):
                self.assertFalse(any(changed_components.classify_paths([path]).values()))
                fixture = 'protocol/fixtures/workout-zones-v1.json'
                self.assertEqual(changed_components.ci_scopes.shared_fast_checks([fixture, path]),
                                 {'ios-navigation-workout'})

    def test_social_demo_operator_is_covered_without_product_builds(self):
        paths = ['tools/social-demo', 'tools/development/tests/test_social_demo.py', 'docs/social-demo-riders.md']
        self.assertFalse(any(changed_components.classify_paths(paths).values()))
        self.assertFalse(changed_components.native_ios_required(paths))

    def test_unclassified_shared_inputs_stop_before_product_jobs(self):
        for path in ('protocol/new-contract.json', 'tools/new-validator.py',
                     '.github/workflows/new-validation.yml'):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, 'explicit consumer mapping'):
                changed_components.classify_paths([path])
        for path in ('.github/scripts/tests/test_ci_scopes.py', 'tools/README.md'):
            self.assertFalse(any(changed_components.classify_paths([path]).values()))

    def test_known_shared_inputs_select_only_executable_consumers(self):
        for path in ('tools/firmware_release_history.py', 'tools/verify_firmware_boot_acceptance.py'):
            selection = changed_components.classify_paths([path])
            self.assertEqual([c for c, enabled in selection.items() if enabled], ['firmware_host'])
            self.assertFalse(changed_components.native_ios_required([path]))
        path = 'protocol/fixtures/workout-zones-v1.json'
        self.assertEqual([c for c, v in changed_components.classify_paths([path]).items() if v], ['ios'])
        self.assertFalse(changed_components.native_ios_required([path]))
        selection = changed_components.classify_paths(['tools/ride_stats_preview/emit_preview.cpp'])
        self.assertEqual([c for c, v in selection.items() if v], ['firmware_build', 'firmware_host'])

    def test_cache_and_core_changes_keep_regular_builds_and_fast_tests(self):
        for path in (
            "esp32/tools/shared_firmware_cache.py", "esp32/tools/firmware_compile_cache.py",
            "esp32/tools/build_firmware.py", "esp32/tools/firmware_runtime.py",
            "esp32/platformio.ini", "esp32/tools/firmware-runtime/lock-v1.json",
            ".github/actions/firmware-build-cache/action.yml",
            ".github/actions/free-runner-disk/action.yml",
        ):
            with self.subTest(path=path):
                selected = changed_components.classify_paths([path])
                self.assertTrue(selected["firmware_build"])
                self.assertTrue(selected["firmware_host"])

    def test_cli_emits_only_regular_ci_components_and_targets(self):
        for scope, paths, native_ios in (
            ("auto", ["esp32/tools/shared_firmware_cache.py"], False),
            ("auto", ["esp32/platformio.ini"], False),
            ("auto", ["esp32/src/main.cpp"], False), ("auto", None, True),
            ("auto", ["ios-app/BikeComputer/App.swift"], True),
            ("auto", ["ios-app/scripts/tests/test_xcodebuild_evidence_mode.py"], False),
            ("firmware", [], False), ("all", [], True), ("ios", [], True), ("map", [], False),
        ):
            with self.subTest(scope=scope, paths=paths):
                output = io.StringIO()
                with patch("sys.argv", [str(SCRIPT), "--event", "workflow_dispatch", "--scope", scope]), patch.object(
                    changed_components, "changed_paths", return_value=paths
                ), redirect_stdout(output):
                    self.assertEqual(0, changed_components.main())
                selected = dict(line.split("=", 1) for line in output.getvalue().splitlines())
                self.assertEqual({*changed_components.COMPONENTS, "firmware_targets", "firmware_host_checks", "firmware_renderer", "renderer_target", "ios_shards", "zone_contracts", "ios_native", "ios_checks", "ios_simulator", "ios_release", *changed_components.ci_scopes.MAP_SCOPES}, set(selected))
                self.assertEqual("true" if native_ios else "false", selected["ios_native"])

    def test_docs_only_change_skips_product_jobs(self) -> None:
        self.assertEqual(
            {
                "firmware_build": False,
                "firmware_host": False,
                "ios": False,
                "map_backend": False,
                "osm": False,
            },
            changed_components.classify_paths(["README.md", "docs/README.md"]),
        )

    def test_each_product_tree_selects_its_jobs(self) -> None:
        firmware = changed_components.classify_paths(["esp32/src/main.cpp"])
        ios = changed_components.classify_paths(["ios-app/BikeComputer/App.swift"])
        backend = changed_components.classify_paths(
            ["map-platform/backend/map_platform/api.py"]
        )

        self.assertTrue(firmware["firmware_build"])
        self.assertTrue(firmware["firmware_host"])
        self.assertFalse(firmware["ios"])
        self.assertTrue(ios["ios"])
        self.assertFalse(ios["firmware_build"])
        self.assertFalse(ios["firmware_host"])
        self.assertTrue(backend["map_backend"])
        self.assertFalse(backend["osm"])

    def test_firmware_host_only_inputs_skip_board_builds(self) -> None:
        for path in (
            "esp32/README.md",
            "esp32/tools/tests/test_build_firmware.py",
            "tools/tests/test_future_release_tool.py",
            ".github/actions/require-immutable-releases/action.yml",
            ".github/actions/require-firmware-release-controls/action.yml",
            ".github/firmware-release-authority.json",
            ".github/scripts/firmware_key_migration.py",
            ".github/scripts/firmware_release_controls.py",
            ".github/workflows/firmware-key-migration.yml",
            ".github/workflows/firmware-release-candidate.yml",
            ".github/workflows/firmware-release.yml",
            "docs/firmware-build-provenance.md",
        ):
            with self.subTest(path=path):
                selected = changed_components.classify_paths([path])
                self.assertFalse(selected["firmware_build"])
                self.assertTrue(selected["firmware_host"])

    def test_osm_changes_also_validate_the_backend_image(self) -> None:
        selected = changed_components.classify_paths(
            ["tools/OSM_Extract/scripts/extract_features.py"]
        )

        self.assertTrue(selected["osm"])
        self.assertTrue(selected["map_backend"])

    def test_source_shard_changes_require_native_poi_equivalence(self) -> None:
        for path in (
            "map-platform/backend/map_platform/source_shards.py",
            "map-platform/backend/map_platform/__init__.py",
            "map-platform/backend/tests/test_source_shards.py",
        ):
            with self.subTest(path=path):
                selected = changed_components.classify_paths([path])
                self.assertTrue(selected["map_backend"])
                self.assertTrue(selected["osm"])
                self.assertFalse(selected["firmware_build"])
                self.assertFalse(selected["ios"])

    def test_shared_fmb_fixture_selects_every_consumer(self) -> None:
        selected = changed_components.classify_paths(
            ["tools/tests/fixtures/fmb/golden_blocks.txt"]
        )

        self.assertEqual(
            {
                "firmware_build": False,
                "firmware_host": True,
                "ios": False,
                "map_backend": True,
                "osm": True,
            },
            selected,
        )

    def test_shared_ownership_fixture_selects_firmware_and_ios(self) -> None:
        selected = changed_components.classify_paths(
            ["docs/device-ownership-test-vectors.json"]
        )

        self.assertEqual(
            {
                "firmware_build": False,
                "firmware_host": True,
                "ios": True,
                "map_backend": False,
                "osm": False,
            },
            selected,
        )

    def test_shared_map_stream_fixture_selects_every_consumer(self) -> None:
        selected = changed_components.classify_paths(
            ["map-platform/backend/tests/fixtures/map_stream_v1_golden.txt"]
        )

        self.assertEqual(
            {
                "firmware_build": False,
                "firmware_host": True,
                "ios": True,
                "map_backend": True,
                "osm": False,
            },
            selected,
        )

    def test_contour_companion_fixture_selects_backend_and_ios(self) -> None:
        selected = changed_components.classify_paths(
            ["map-platform/backend/tests/fixtures/map_contour_companion_v1.txt"]
        )

        self.assertEqual(
            {
                "firmware_build": False,
                "firmware_host": False,
                "ios": True,
                "map_backend": True,
                "osm": False,
            },
            selected,
        )

    def test_map_compatibility_inputs_select_their_readers(self) -> None:
        cases = {
            # Backend, catalog, iPhone and firmware read the frozen corpus.
            "map-platform/backend/tests/fixtures/map-compatibility-v1/corpus.json":
                (True, True, True),
            "map-platform/backend/tests/fixtures/map-compatibility-v2/new.bmap":
                (True, True, True),
            # The worker and the iPhone reader test load the contract.
            "map-platform/config/map-compatibility-contract-v1.json": (False, True, True),
            # Only the backend tests read the durable signer registry.
            "map-platform/config/map-compatibility-signers-v1.json": (False, False, True),
            # Firmware reports the capability bytes the iPhone decodes.
            "protocol/fixtures/map-reader-capabilities-v1.txt": (True, True, False),
        }
        for path, (firmware_host, ios, map_backend) in cases.items():
            with self.subTest(path=path):
                self.assertEqual(
                    {
                        "firmware_build": False,
                        "firmware_host": firmware_host,
                        "ios": ios,
                        "map_backend": map_backend,
                        "osm": False,
                    },
                    changed_components.classify_paths([path]),
                )

    def test_map_stream_client_trust_selects_the_backend_trust_checks(self) -> None:
        # The backend keeps generated client trust in sync with the registry
        # and every durable map signer trusted (test_map_compatibility_contract).
        for path, component in (
            ("esp32/lib/map_transfer/map_stream_compiled_keys.generated.inc", "firmware_host"),
            ("esp32/lib/map_transfer/map_stream_development_compiled_key.generated.inc",
             "firmware_host"),
            ("ios-app/BikeComputer/BikeComputer/Models/BikeMapStreamProductionTrust.generated.swift",
             "ios"),
            ("ios-app/BikeComputer/Configuration/Development.xcconfig", "ios"),
        ):
            with self.subTest(path=path):
                selected = changed_components.classify_paths([path])
                self.assertTrue(selected["map_backend"])
                self.assertTrue(selected[component])

    def test_strava_upload_outcome_answers_select_the_app_and_the_map_server(self) -> None:
        selected = changed_components.classify_paths(
            ["protocol/fixtures/strava-upload-outcomes-v1.json"]
        )
        self.assertTrue(selected["ios"])
        self.assertTrue(selected["map_backend"])
        self.assertFalse(selected["firmware_build"])

    def test_route_archive_fixtures_select_the_app_and_the_map_server(self) -> None:
        for path in (
            "protocol/fixtures/route-archive-v1/main-saved-route.json",
            "protocol/fixtures/route-archive-v1/SOURCE",
        ):
            with self.subTest(path=path):
                selected = changed_components.classify_paths([path])
                self.assertTrue(selected["ios"])
                self.assertTrue(selected["map_backend"])
                self.assertFalse(selected["firmware_build"])

    def test_route_elevation_fixtures_select_every_consumer(self) -> None:
        for path in (
            "protocol/fixtures/route-elevation-v1/transfer-v1.txt",
            "protocol/fixtures/route-elevation-v1/processing.json",
            "protocol/fixtures/route-elevation-v1/service-response-v1.json",
            "tools/generate_route_elevation_fixtures.py",
        ):
            with self.subTest(path=path):
                self.assertEqual(
                    {
                        "firmware_build": False,
                        "firmware_host": True,
                        "ios": True,
                        "map_backend": True,
                        "osm": False,
                    },
                    changed_components.classify_paths([path]),
                )

    def test_route_reference_track_fixtures_select_encoder_and_decoder(self) -> None:
        self.assertEqual(
            {
                "firmware_build": False,
                "firmware_host": True,
                "ios": True,
                "map_backend": False,
                "osm": False,
            },
            changed_components.classify_paths(
                ["protocol/fixtures/route-reference-track-v1/frames-v1.txt"]
            ),
        )

    def test_contract_documents_select_their_consumers(self) -> None:
        firmware_contracts = (
            "docs/firmware-battery-life-hardware-validation.md",
            "docs/firmware-build-provenance.md",
            "docs/firmware-factory-release.md",
            "docs/firmware-map-memory-diagnostics.md",
            "docs/firmware-map-render-scheduler.md",
            "docs/firmware-map-rendering-psram.md",
            "docs/firmware-runtime-maintenance.md",
        )
        ios_contracts = (
            "docs/app-store-privacy-disclosures.md",
            "docs/releases/watchos-workout-companion.md",
        )

        for path in firmware_contracts:
            with self.subTest(path=path):
                selected = changed_components.classify_paths([path])
                self.assertFalse(selected["firmware_build"])
                self.assertTrue(selected["firmware_host"])
                self.assertFalse(selected["ios"])
        for path in ios_contracts:
            with self.subTest(path=path):
                selected = changed_components.classify_paths([path])
                self.assertTrue(selected["ios"])
                self.assertFalse(selected["firmware_build"])
                self.assertFalse(selected["firmware_host"])

    def test_firmware_manifest_generator_and_tests_select_both_consumers(self) -> None:
        for path in (
            "tools/firmware_manifest.py",
            "tools/tests/test_firmware_manifest.py",
            "ios-app/BikeComputer/BikeComputer/Managers/FirmwareUpdateManager.swift",
        ):
            with self.subTest(path=path):
                self.assertEqual(
                    {
                        "firmware_build": False,
                        "firmware_host": True,
                        "ios": True,
                        "map_backend": False,
                        "osm": False,
                    },
                    changed_components.classify_paths([path]),
                )

    def test_release_tools_select_firmware_only(self) -> None:
        for path in (
            ".github/scripts/firmware_release_gate.py",
            "tools/factory_release_manifest.py",
            "tools/firmware_release_candidate.py",
            "tools/firmware-signing-requirements.txt",
            "tools/verify_github_release_assets.py",
            "tools/web_flasher_manifest.py",
            "tools/web-flasher/identity-test-vector.json",
            "tools/web-flasher/migration-test-vector.json",
            "tools/web-flasher/rescue-test-vector.json",
        ):
            with self.subTest(path=path):
                self.assertEqual(
                    {
                        "firmware_build": False,
                        "firmware_host": True,
                        "ios": False,
                        "map_backend": False,
                        "osm": False,
                    },
                    changed_components.classify_paths([path]),
                )

    def test_runtime_workflows_select_firmware_only(self) -> None:
        for path in (
            ".github/workflows/firmware-runtime-performance.yml",
            ".github/workflows/firmware-runtime-publish.yml",
            ".github/workflows/firmware-runtime-refresh.yml",
        ):
            with self.subTest(path=path):
                selected = changed_components.classify_paths([path])
                self.assertFalse(selected["firmware_build"])
                self.assertTrue(selected["firmware_host"])
                self.assertFalse(selected["ios"])

    def test_future_root_tool_tests_select_the_firmware_host_job(self) -> None:
        for path in (
            "tools/tests/test_future_release_tool.py",
            "tools/tests/helpers.py",
            "tools/tests/fixtures/manifest.json",
        ):
            with self.subTest(path=path):
                self.assertEqual(
                    {
                        "firmware_build": False,
                        "firmware_host": True,
                        "ios": False,
                        "map_backend": False,
                        "osm": False,
                    },
                    changed_components.classify_paths([path]),
                )

    def test_ride_diagnostics_tool_selects_its_host_test_job(self) -> None:
        selected = changed_components.classify_paths([
            "tools/ride_diagnostics.py"
        ])
        self.assertFalse(selected["firmware_build"])
        self.assertTrue(selected["firmware_host"])
        self.assertFalse(selected["ios"])

    def test_shared_ride_ble_contract_selects_both_platforms(self) -> None:
        selected = changed_components.classify_paths([
            "protocol/ride-ble-contract-v1.json"
        ])
        self.assertTrue(selected["firmware_build"])
        self.assertTrue(selected["firmware_host"])
        self.assertTrue(selected["ios"])

    def test_ci_router_change_runs_every_component(self) -> None:
        selected = changed_components.classify_paths(
            [".github/scripts/changed_components.py"]
        )

        self.assertTrue(all(selected.values()))

    def test_ci_policy_test_change_runs_in_the_selector_only(self) -> None:
        selected = changed_components.classify_paths(
            [".github/scripts/tests/test_workflow_policy.py"]
        )

        self.assertFalse(any(selected.values()))

    def test_manual_dispatch_runs_every_component(self) -> None:
        selected = changed_components.classify_paths([], run_all=True)

        self.assertTrue(all(selected.values()))

    def test_firmware_hardware_selection_is_explicit(self) -> None:
        targets_175 = (
            "WAVESHARE_AMOLED_175",
            "WAVESHARE_AMOLED_175_REMOTE_DEBUG",
            "WAVESHARE_AMOLED_175_PRODUCTION",
            "WAVESHARE_AMOLED_175_LIFECYCLE_QUALIFICATION",
            "WAVESHARE_AMOLED_175_POI_LIFECYCLE_QUALIFICATION",
        )
        targets_206 = (
            "WAVESHARE_AMOLED_206",
            "WAVESHARE_AMOLED_206_REMOTE_DEBUG",
            "WAVESHARE_AMOLED_206_PRODUCTION",
            "WAVESHARE_AMOLED_206_LIFECYCLE_QUALIFICATION",
            "WAVESHARE_AMOLED_206_POI_LIFECYCLE_QUALIFICATION",
        )

        self.assertEqual(
            targets_175,
            changed_components.select_firmware_targets("175"),
        )
        self.assertEqual(
            targets_206,
            changed_components.select_firmware_targets("206"),
        )
        self.assertEqual(
            (
                "WAVESHARE_EPAPER_397",
                "WAVESHARE_EPAPER_397_DISPLAY_TEST",
                "WAVESHARE_EPAPER_397_POWER_METRICS",
                "WAVESHARE_EPAPER_397_IMU_DIAGNOSTICS",
                "WAVESHARE_EPAPER_397_LIGHT_SLEEP",
                "WAVESHARE_EPAPER_397_PRODUCTION",
            ),
            changed_components.select_firmware_targets("397"),
        )
        self.assertEqual(
            (
                "WAVESHARE_AMOLED_175_GNSS",
                "WAVESHARE_AMOLED_175_GNSS_REMOTE_DEBUG",
                "WAVESHARE_AMOLED_175_GNSS_PRODUCTION",
            ),
            changed_components.select_firmware_targets("175_gnss"),
        )
        # Release and "all" selections remain the AMOLED families.
        self.assertEqual(
            targets_175 + targets_206,
            changed_components.select_firmware_targets("all"),
        )
        with self.assertRaisesRegex(ValueError, "unsupported firmware hardware"):
            changed_components.select_firmware_targets("unknown")

    def test_map_scope_runs_only_map_components(self) -> None:
        selected = changed_components.select_scope("map")

        self.assertIsNotNone(selected)
        assert selected is not None
        self.assertFalse(selected["firmware_build"])
        self.assertFalse(selected["firmware_host"])
        self.assertFalse(selected["ios"])
        self.assertTrue(selected["map_backend"])
        self.assertTrue(selected["osm"])

    def test_every_explicit_scope_has_the_expected_components(self) -> None:
        self.assertIsNone(changed_components.select_scope("auto"))
        self.assertEqual(
            {component: True for component in changed_components.COMPONENTS},
            changed_components.select_scope("all"),
        )
        firmware = changed_components.select_scope("firmware")
        assert firmware is not None
        self.assertTrue(firmware["firmware_build"])
        self.assertTrue(firmware["firmware_host"])
        self.assertEqual(2, sum(firmware.values()))

        ios = changed_components.select_scope("ios")
        assert ios is not None
        self.assertTrue(ios["ios"])
        self.assertEqual(1, sum(ios.values()))
        with self.assertRaisesRegex(ValueError, "unsupported CI scope"):
            changed_components.select_scope("unknown")

    def test_pull_request_uses_merge_base_diff(self) -> None:
        base = "a" * 40
        head = "b" * 40

        self.assertEqual(
            (
                "git",
                "diff",
                "--no-renames",
                "--name-only",
                "-z",
                f"{base}...{head}",
                "--",
            ),
            changed_components.git_diff_command("pull_request", base, head),
        )

    def test_merge_group_uses_exact_queue_diff(self) -> None:
        base = "a" * 40
        head = "b" * 40

        self.assertEqual(
            (
                "git",
                "diff",
                "--no-renames",
                "--name-only",
                "-z",
                f"{base}..{head}",
                "--",
            ),
            changed_components.git_diff_command("merge_group", base, head),
        )

    def test_new_ref_push_uses_root_diff(self) -> None:
        head = "b" * 40

        self.assertEqual(
            (
                "git",
                "diff-tree",
                "--no-renames",
                "--root",
                "--no-commit-id",
                "--name-only",
                "-r",
                "-z",
                head,
                "--",
            ),
            changed_components.git_diff_command(
                "push", changed_components.ZERO_SHA, head
            ),
        )

    def test_normal_push_uses_two_dot_diff(self) -> None:
        base = "a" * 40
        head = "b" * 40

        self.assertEqual(
            (
                "git",
                "diff",
                "--no-renames",
                "--name-only",
                "-z",
                f"{base}..{head}",
                "--",
            ),
            changed_components.git_diff_command("push", base, head),
        )

    def test_manual_dispatch_does_not_compute_a_git_diff(self) -> None:
        self.assertIsNone(
            changed_components.git_diff_command(
                "workflow_dispatch", "not-needed", "not-needed"
            )
        )

    def test_unsupported_event_is_rejected(self) -> None:
        with self.assertRaisesRegex(ValueError, "unsupported GitHub event"):
            changed_components.git_diff_command("schedule", "a" * 40, "b" * 40)

    def test_workflow_and_docker_inputs_select_their_components(self) -> None:
        firmware = changed_components.classify_paths(
            [".github/workflows/firmware-release.yml"]
        )
        map_workflow = changed_components.classify_paths(
            [".github/workflows/map-platform-image.yml"]
        )
        docker = changed_components.classify_paths([".dockerignore"])

        self.assertEqual(
            {
                "firmware_build": False,
                "firmware_host": True,
                "ios": False,
                "map_backend": False,
                "osm": False,
            },
            firmware,
        )
        self.assertTrue(map_workflow["map_backend"])
        self.assertTrue(map_workflow["osm"])
        self.assertEqual(map_workflow, changed_components.classify_paths(
            [".github/workflows/map-platform-deploy.yml"]
        ))
        self.assertTrue(docker["map_backend"])
        self.assertEqual(1, sum(docker.values()))

    def test_invalid_revision_is_rejected(self) -> None:
        with self.assertRaisesRegex(ValueError, "base must be"):
            changed_components.git_diff_command("push", "main", "b" * 40)


if __name__ == "__main__":
    unittest.main()
