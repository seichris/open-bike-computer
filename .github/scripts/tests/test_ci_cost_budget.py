"""Keep representative change scenarios within explicit CI work budgets."""
import contextlib
import io
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import changed_components as components
import ci_scopes as scopes

# Experimental e-paper builds that automatic selection adds to shared changes.
EPAPER_PAIR = ('WAVESHARE_EPAPER_397', 'WAVESHARE_EPAPER_397_PRODUCTION')
# Experimental GNSS 1.75 builds that ride with the e-paper pair on shared changes.
GNSS_PAIR = ('WAVESHARE_AMOLED_175_GNSS', 'WAVESHARE_AMOLED_175_GNSS_PRODUCTION')
EXPERIMENTAL = EPAPER_PAIR + GNSS_PAIR


class CiCostBudgetTests(unittest.TestCase):
    def test_shared_fixture_has_only_its_swift_and_wire_consumers(self):
        paths = ['protocol/fixtures/workout-zones-v1.json', '.github/scripts/tests/test_ci_cost_budget.py']
        selected = components.classify_paths(paths)
        self.assertEqual([key for key, value in selected.items() if value], ['ios'])
        native = components.native_ios_required(paths)
        self.assertFalse(native)
        self.assertEqual(scopes.ios_scopes(paths, native=native, selected=True),
                         {'ios_checks': ['ios-navigation-workout'], 'ios_simulator': False, 'ios_release': False})
        self.assertTrue(scopes.zone_contracts_required(paths, ios=True, firmware_host=False))

    def test_release_tools_do_not_run_unrelated_native_checks(self):
        for path in ('tools/firmware_release_history.py', 'tools/verify_firmware_boot_acceptance.py'):
            selected = components.classify_paths([path])
            self.assertEqual([key for key, value in selected.items() if value], ['firmware_host'])
            self.assertEqual(scopes.firmware_host_checks([path], selected=True), ['esp32-host-firmware-manifest-tests'])
            self.assertFalse(scopes.zone_contracts_required([path], ios=False, firmware_host=True))

    def test_recovery_pr_stays_within_five_175_profiles(self):
        full = components.select_firmware_targets('175')
        paths = ['esp32/lib/ble_navigation/ble_navigation.cpp', 'esp32/lib/gui/src/mainScr.cpp',
                 'esp32/lib/map_transfer/map_transfer.cpp', 'esp32/lib/map_transfer_http/map_transfer_http.cpp',
                 'esp32/tools/tests/test_map_transfer.cpp', 'esp32/tools/tests/test_firmware_runtime_boundaries.py',
                 'docs/ble-protocol.md']
        self.assertEqual(scopes.firmware_targets(paths, full), full)
        self.assertTrue(scopes.zone_contracts_required(paths, ios=False, firmware_host=True))
        self.assertTrue(scopes.firmware_renderer_required(paths))
        self.assertEqual(scopes.firmware_targets(paths[4:], full), ())
        self.assertFalse(components.classify_paths(paths[4:])['firmware_build'])
        for source in (paths[0], paths[2]):
            selected = scopes.firmware_targets([source], full)
            self.assertEqual(selected, (full[0], full[1], full[2], full[4]))
            self.assertEqual(scopes.firmware_targets([source, *paths[4:]], full), selected)
            self.assertFalse(scopes.firmware_renderer_required([source, *paths[4:]]))
        self.assertEqual(scopes.firmware_targets(['esp32/lib/time_format/time.cpp'], full), (full[0], full[2]))

    def test_shared_and_direct_hardware_preserve_family_specific_checks(self):
        full = components.select_firmware_targets('175')
        supported = components.select_firmware_targets('all')
        self.assertEqual(scopes.firmware_targets(['esp32/platformio.ini'], full),
                         supported + EXPERIMENTAL + scopes.PWR_WAKE_TEST_TARGETS)
        self.assertEqual(scopes.firmware_targets(['.github/workflows/ci.yml'], full), full + EXPERIMENTAL)
        panel = 'esp32/lib/panel/WAVESHARE_AMOLED_175.cpp'  # shared with 206
        self.assertEqual(scopes.firmware_targets([panel], full), supported + EXPERIMENTAL + (
            'WAVESHARE_AMOLED_175_DISPLAY_TEST', 'WAVESHARE_AMOLED_206_DISPLAY_TEST'))
        for source in ('esp32/lib/maps/src/mapCameraAmoled.cpp', 'esp32/lib/gui/src/rideStatsAmoled.cpp'):
            self.assertTrue(set(supported) <= set(scopes.firmware_targets([source], full)))
        for library in ('ble_navigation', 'storage', 'gui', 'map_transfer'):
            self.assertLessEqual(set(scopes.firmware_targets([f'esp32/lib/{library}/file.cpp'], full)), set(full))
        receiver = scopes.firmware_targets(['esp32/lib/position_source/gnss_receiver.cpp'], full)
        self.assertTrue(set(components.select_firmware_targets('175_gnss')) <= set(receiver))
        self.assertNotIn('WAVESHARE_AMOLED_206', receiver)

    def test_mixed_board_specific_changes_build_only_the_affected_boards(self):
        paths = {
            '397': 'esp32/lib/epaper_display/epaper_display.cpp',
            '175_gnss': 'esp32/lib/board/boards/waveshare_amoled_175_gnss.hpp',
            '206': 'esp32/lib/panel/WAVESHARE_AMOLED_206.cpp',
        }
        for boards in (('397', '175_gnss'), ('206', '397'), ('206', '175_gnss'), tuple(paths)):
            with self.subTest(boards=boards):
                inputs = [paths[b] for b in boards] + ['docs/example.md']
                expected = [t for b in boards for t in components.select_firmware_targets(b)]
                if '206' in boards:
                    expected.append('WAVESHARE_AMOLED_206_DISPLAY_TEST')
                if '175_gnss' in boards:
                    expected.append('WAVESHARE_AMOLED_175_GNSS_PWR_WAKE_TEST')
                self.assertCountEqual(scopes.firmware_targets(inputs, components.select_firmware_targets('175')), expected)

    def test_mixed_component_inputs_do_not_expand_other_matrices(self):
        def select(paths):
            output = io.StringIO()
            with patch('sys.argv', ['changed_components.py', '--event', 'pull_request']), \
                    patch.object(components, 'changed_paths', return_value=paths), contextlib.redirect_stdout(output):
                components.main()
            return dict(line.split('=', 1) for line in output.getvalue().splitlines())

        paths = ['map-platform/catalog/src/index.ts', 'map-platform/deploy/compose.yaml',
                 'esp32/lib/ble_navigation/ble_navigation.cpp', 'esp32/tools/tests/test_ble.cpp',
                 'ios-app/BikeComputerTests/WorldRadioTests.swift', 'docs/note.md']
        mixed = select(paths)
        self.assertEqual(mixed['firmware_targets'], select([paths[2]])['firmware_targets'])
        self.assertEqual(mixed['ios_shards'], select([paths[4]])['ios_shards'])
        self.assertEqual([k for k in scopes.MAP_SCOPES if mixed[k] == 'true'], ['map_catalog', 'map_deploy'])
        combined = select([paths[4], 'protocol/scenarios/reconnect.json'])
        self.assertEqual(combined['ios_native'], 'true')
        self.assertEqual(combined['ios_simulator'], 'false')
        self.assertEqual(combined['ios_release'], 'false')
        self.assertEqual(mixed['renderer_target'], '')
        self.assertEqual(select(['esp32/platformio.ini'])['renderer_target'], 'WAVESHARE_AMOLED_175_REMOTE_DEBUG')
        self.assertEqual(select([scopes.RENDER_TEST])['renderer_target'], 'WAVESHARE_AMOLED_175_REMOTE_DEBUG')

    def test_ios_shards_are_an_exact_partition(self):
        checks = scopes.ios_scopes(None, native=True, selected=True)['ios_checks']
        groups = scopes.ios_shards(checks)
        self.assertEqual([s['id'] for s in groups], ['map', 'presentation', 'contracts'])
        self.assertTrue(all(s['checks'] for s in groups))
        self.assertCountEqual([c for s in groups for c in s['checks']], checks)
        self.assertEqual(scopes.ios_shards([]), [])
        self.assertEqual(scopes.ios_shards(['ios-navigation-workout']),
                         [{'id': 'contracts', 'checks': ['ios-navigation-workout']}])

    def test_unmapped_input_stops_cli_without_product_selection_outputs(self):
        output, errors = io.StringIO(), io.StringIO()
        with patch('sys.argv', ['changed_components.py', '--event', 'pull_request']), \
             patch.object(components, 'changed_paths', return_value=['protocol/unmapped-input.json']), \
             contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors), \
             self.assertRaises(SystemExit) as result:
            components.main()
        self.assertNotEqual(result.exception.code, 0)
        self.assertEqual(output.getvalue(), '')
        self.assertIn('explicit consumer mapping', errors.getvalue())


if __name__ == '__main__':
    unittest.main()
