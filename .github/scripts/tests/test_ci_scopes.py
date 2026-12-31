import contextlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(SCRIPTS))
import ci_scopes as scope
import changed_components as components
from dispatch_promotion_ci import eligible
from diagnostic_changes import changed


EPAPER_PAIR = ('WAVESHARE_EPAPER_397', 'WAVESHARE_EPAPER_397_PRODUCTION')
GNSS_PAIR = ('WAVESHARE_AMOLED_175_GNSS', 'WAVESHARE_AMOLED_175_GNSS_PRODUCTION')


class ScopeTests(unittest.TestCase):
    def test_promotion_and_mixed_diff(self):
        locks=list(scope.COMPOSE_LOCKS)
        self.assertEqual(scope.map_scopes(locks,selected=True),dict.fromkeys(scope.MAP_SCOPES,False)|{'map_deploy':True})
        for paths in ([],None,locks+['map-platform/backend/map_platform/api.py'], ['map-platform/deploy/new-policy.py']):
            self.assertTrue(all(scope.map_scopes(paths,selected=True).values()))
        self.assertFalse(any(scope.map_scopes(locks,selected=False).values()))

    def test_imageio_reader_inputs_select_the_macos_map_job(self):
        for path in (
            'ios-app/BikeComputer/BikeComputer/Models/TopographyCompanionStore.swift',
            'ios-app/BikeComputer/BikeComputer/Utilities/TopographyContourOverview.swift',
            'tools/development/swift_compile.py',
            'tools/development/swift-sources.json',
        ):
            with self.subTest(path=path):
                selected = components.classify_paths([path])
                self.assertTrue(selected['ios'])
                scopes = scope.map_scopes([path], selected=selected['map_backend'])
                self.assertEqual([name for name, enabled in scopes.items() if enabled], ['map_readers'])

    def test_catalog_does_not_pull_in_native_readers(self):
        self.assertEqual([k for k,v in scope.map_scopes(['map-platform/catalog/src/index.ts'],selected=True).items() if v],['map_catalog'])

    def test_board_requirements_survive_mixed_library_changes(self):
        default = components.select_firmware_targets('175')
        regular = set(components.select_firmware_targets('all'))
        board = 'esp32/lib/board/boards/waveshare_amoled_206.hpp'
        self.assertEqual(set(scope.firmware_targets([board], default)) & regular,
                         set(components.select_firmware_targets('206')))
        for paths in (['esp32/lib/board/board.hpp'], ['esp32/lib/board_startup/amoled.cpp'],
                      [board, 'esp32/lib/firmware_update/firmware_update_http.cpp'],
                      ['esp32/lib/ble_navigation/ble_navigation.cpp', board],
                      [board, 'esp32/lib/gui/gui.cpp', 'ios-app/Example.swift']):
            with self.subTest(paths=paths):
                selected = set(scope.firmware_targets(paths, default))
                if board not in paths:
                    self.assertTrue(regular <= selected)
                for path in paths:
                    if path.startswith('esp32/'):
                        self.assertTrue(set(scope.firmware_targets([path], default)) <= selected)

    def test_firmware_profiles_and_boards(self):
        full=components.select_firmware_targets('175')
        targets=scope.firmware_targets(['esp32/lib/device_transfer/durable_operation.cpp'],full)
        self.assertEqual(targets,(full[0], full[2], full[3], full[4]))
        self.assertIn('WAVESHARE_AMOLED_175_REMOTE_DEBUG',scope.firmware_targets(['esp32/lib/device_debug/device_debug_http.cpp'],full))
        for path in ('esp32/platformio.ini','esp32/tools/build_firmware.py','esp32/include/board.h'):
            wake_test = scope.PWR_WAKE_TEST_TARGETS if path == 'esp32/platformio.ini' else ()
            self.assertEqual(scope.firmware_targets([path],full),scope.board_firmware_targets(('175','206'))+EPAPER_PAIR+GNSS_PAIR+wake_test,path)
        for path in ('esp32/waveshare_206_hello.cpp','esp32/lib/panel/WAVESHARE_AMOLED_206.cpp'):
            self.assertTrue(all('206' in t for t in scope.firmware_targets([path],full)))
        self.assertEqual(scope.firmware_targets(None,full),full)
        # Hard-coded subsets must not drop a registered profile such as the POI
        # qualification builds that platformio.ini itself defines.
        self.assertEqual(scope.board_firmware_targets(('175','206')),components.select_firmware_targets('all'))
        self.assertIn('WAVESHARE_AMOLED_175_POI_LIFECYCLE_QUALIFICATION',scope.firmware_targets(['esp32/platformio.ini'],full))
        self.assertIn('WAVESHARE_AMOLED_206_POI_LIFECYCLE_QUALIFICATION',scope.firmware_targets(['esp32/lib/panel/WAVESHARE_AMOLED_206.cpp'],full))

    def test_power_key_wake_profiles_are_isolated_and_compiled_on_changes(self):
        full = components.select_firmware_targets('all')
        for path in ('esp32/lib/power/pmu_key_poll_program.hpp',
                     'esp32/lib/board_startup/amoled.cpp',
                     'esp32/platformio.ini'):
            self.assertTrue(set(scope.PWR_WAKE_TEST_TARGETS) <=
                            set(scope.firmware_targets([path], full)))
        for board in ("175_GNSS", "206"):
            path = f"esp32/lib/board/boards/waveshare_amoled_{board.lower()}.hpp"
            selected = scope.firmware_targets([path], full)
            self.assertEqual(tuple(t for t in selected if t in scope.PWR_WAKE_TEST_TARGETS),
                             (f"WAVESHARE_AMOLED_{board}_PWR_WAKE_TEST",))
        self.assertFalse(set(scope.PWR_WAKE_TEST_TARGETS) & set(full))

    def test_firmware_conditional_consumers_keep_the_profiles_that_compile_them(self):
        for board in ('175', '206', 'all'):
            full = components.select_firmware_targets(board)
            expected = tuple(t for t in full if not t.endswith(('175_LIFECYCLE_QUALIFICATION','206_LIFECYCLE_QUALIFICATION')))
            for path in ('esp32/lib/ble_navigation/ble_navigation.cpp',
                         'esp32/lib/ble_navigation/firmware_diagnostics_config.hpp',
                         'esp32/lib/ble_navigation/map_profile_protocol.hpp',
                         'esp32/lib/map_transfer/map_transfer.cpp',
                         'esp32/lib/map_transfer/map_stream_compiled_trust.cpp',
                         'esp32/lib/map_transfer/map_stream_development_compiled_key.generated.inc'):
                # Exact suffixes: plain lifecycle must not ride along with the POI image.
                self.assertEqual(scope.firmware_targets([path], full), expected, path)

    def test_docs_and_ci_inputs_keep_the_requested_amoled_family(self):
        full = components.select_firmware_targets('175')
        ble = 'esp32/lib/ble_navigation/ble_navigation.cpp'
        self.assertEqual(scope.firmware_targets([ble, 'docs/ble-protocol.md'], full),
                         scope.firmware_targets([ble], full))
        for path in ('.github/workflows/ci.yml', 'tools/dev_check.py'):
            self.assertEqual(scope.firmware_targets([path], full), full + EPAPER_PAIR + GNSS_PAIR)
        # Lifecycle adapter implementations and shared board/build inputs retain
        # broader qualification; manual/release scopes preserve the chosen matrix.
        for path in ('esp32/lib/firmware_update/firmware_update_http.cpp',
                     'esp32/lib/map_transfer_http/map_transfer_http.cpp'):
            self.assertIn('WAVESHARE_AMOLED_175_LIFECYCLE_QUALIFICATION',
                          scope.firmware_targets([path], full))
        self.assertEqual(scope.firmware_targets(None, components.select_firmware_targets('all')),
                         components.select_firmware_targets('all'))

    def test_automatic_selection_unions_direct_and_shared_board_edits(self):
        full = components.select_firmware_targets('175')
        epaper = components.select_firmware_targets('397')
        # E-paper-named sources, alone or with docs, select only their board.
        for paths in (['esp32/lib/epaper_display/epaper_display.cpp'],
                      ['esp32/lib/gui/src/epaperRideStats.hpp', 'docs/epaper-refresh-qualification.md'],
                      ['esp32/lib/panel/WAVESHARE_EPAPER_397.hpp', 'esp32/tools/tests/test_epaper_display.cpp']):
            self.assertEqual(scope.firmware_targets(paths, full), epaper, paths)
        ble = 'esp32/lib/ble_navigation/ble_navigation.cpp'
        self.assertEqual(scope.firmware_targets(['esp32/lib/epaper_display/ssd1677.hpp', ble], full),
                         scope.firmware_targets([ble], full) + epaper)
        for path in ('esp32/src/main.cpp', 'esp32/platformio.ini', 'esp32/lib/panel/panelSelect.hpp',
                     '.github/actions/firmware-build-cache/action.yml', 'tools/build_evidence.py'):
            targets = scope.firmware_targets([path], full)
            self.assertEqual(tuple(t for t in targets if 'EPAPER' in t), EPAPER_PAIR)
            self.assertEqual(tuple(t for t in targets if 'GNSS' in t and not t.endswith('PWR_WAKE_TEST')), GNSS_PAIR)
        # 206-named sources never reach the e-paper image; docs and tests alone add no e-paper build.
        for paths in (['esp32/lib/panel/WAVESHARE_AMOLED_206.cpp'], ['esp32/waveshare_206_hello.cpp', 'docs/x.md'],
                      ['docs/x.md', '.github/scripts/tests/test_ci_scopes.py']):
            self.assertFalse([t for t in scope.firmware_targets(paths, full) if 'EPAPER' in t], paths)
        # A CI edit beside a 206 change can still break the e-paper recipe.
        self.assertEqual(scope.firmware_targets(['esp32/lib/panel/WAVESHARE_AMOLED_206.cpp', '.github/workflows/ci.yml'], full),
                         scope.board_firmware_targets(('175','206')) + EPAPER_PAIR + GNSS_PAIR + ('WAVESHARE_AMOLED_206_DISPLAY_TEST',))
        # Manual, release and core-warm requests keep exactly their matrix.
        for hardware in ('175', '206', '397', '175_gnss', 'all'):
            requested = components.select_firmware_targets(hardware)
            self.assertEqual(scope.firmware_targets(None, requested), requested, hardware)

    def test_shared_fast_inputs_keep_only_their_consumers(self):
        fixture = ['protocol/fixtures/workout-zones-v1.json', 'docs/example.md']
        self.assertEqual(scope.ios_scopes(fixture, native=False, selected=True),
                         {'ios_checks': ['ios-navigation-workout'], 'ios_simulator': False, 'ios_release': False})
        tools = ['tools/firmware_release_history.py', 'tools/verify_firmware_boot_acceptance.py',
                 'tools/development/tests/test_development_checks.py']
        self.assertEqual(scope.firmware_host_checks(tools, selected=True),
                         ['esp32-host-firmware-manifest-tests'])
        mixed = tools + ['esp32/lib/power/power.cpp']
        self.assertIn('esp32-host-usb-recovery-status', scope.firmware_host_checks(mixed, selected=True))
        with self.assertRaisesRegex(ValueError, 'no checks'):
            scope.firmware_host_checks(fixture, selected=True)
        with patch.dict(scope.SHARED_FAST_CHECKS, {'tools/firmware_release_history.py': ('missing-check',)}):
            with self.assertRaisesRegex(ValueError, 'unknown checks'):
                scope.shared_fast_checks(tools)

    def test_renderer_cost_is_reserved_for_potential_render_changes(self):
        for path in ('esp32/lib/ble_navigation/ble_navigation.cpp',
                     'esp32/lib/map_transfer/map_stream_compiled_trust.cpp'):
            self.assertFalse(scope.firmware_renderer_required([path, 'docs/example.md']))
        for paths in (None, ['esp32/lib/maps/mapTiles.cpp'], ['.github/workflows/ci.yml'],
                      ['esp32/lib/device_debug/device_debug_http.cpp']):
            self.assertTrue(scope.firmware_renderer_required(paths))

    def test_ios_scopes_keep_consumers_and_unknown_fallback(self):
        select=lambda paths:scope.ios_scopes(paths,native=True,selected=True)
        radio=select(['ios-app/BikeComputerTests/WorldRadioTests.swift'])
        self.assertIn('ios-navigation-radio',radio['ios_checks'])
        self.assertNotIn('ios-navigation-map',radio['ios_checks'])
        self.assertFalse(radio['ios_simulator']);self.assertFalse(radio['ios_release'])
        shared=select(['ios-app/BikeComputer/WorkoutShared/WorkoutContract.swift'])
        self.assertTrue(shared['ios_simulator']);self.assertIn('ios-navigation-workout',shared['ios_checks'])
        self.assertIn('ios-navigation-map',shared['ios_checks'])
        for paths in (None,[],['tools/development/swift-sources.json'],['ios-app/BikeComputer/BikeComputer.xcodeproj/project.pbxproj']):
            self.assertTrue(select(paths)['ios_release']);self.assertTrue(select(paths)['ios_simulator'])
        unknown=select(['ios-app/BikeComputer/Unknown.swift'])
        self.assertTrue(all('ios-navigation-'+g in unknown['ios_checks'] for g in ('map','sensors','workout','radio')))
        self.assertIn('ios-fast-type-check-the-complete-watch-source-graph', unknown['ios_checks'])
        self.assertNotIn('ios-fast-type-check-the-complete-watch-source-graph', radio['ios_checks'])
        # Deleted/renamed inputs select both consumers, even when the source no longer exists.
        mixed=select(['ios-app/BikeComputerTests/WorldRadioTests.swift','ios-app/BikeComputerTests/CyclingSensorTests.swift'])
        self.assertIn('ios-navigation-radio',mixed['ios_checks']);self.assertIn('ios-navigation-sensors',mixed['ios_checks'])

    def test_promotion_run_reuse_is_head_and_event_bound(self):
        run={'head_sha':'a'*40,'event':'pull_request','status':'completed','conclusion':'success'}
        self.assertTrue(eligible(run,'a'*40));self.assertFalse(eligible(run,'b'*40))
        for result in ('failure','cancelled','action_required','skipped'):
            self.assertFalse(eligible(run|{'conclusion':result},'a'*40))
        self.assertFalse(eligible(run|{'event':'push'},'a'*40))

    def test_diagnostics_comparison_fails_open_to_validation(self):
        self.assertTrue(changed(''))
        with patch('diagnostic_changes.subprocess.run') as run:
            for status in (0,1,128):
                run.return_value.returncode=status
                self.assertEqual(changed('a'*40),status!=0)

    def test_weekly_firmware_ignores_isolated_map_backend_commits(self):
        with tempfile.TemporaryDirectory() as directory:
            def git(*args):
                return subprocess.check_output(['git', '-C', directory, *args], text=True).strip()
            git('init', '-q')
            def commit(path):
                target = Path(directory) / path
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text('fixture')
                git('add', path)
                git('-c', 'user.name=CI', '-c', 'user.email=ci@example.org', 'commit', '-qm', path)
                return git('rev-parse', 'HEAD')
            base = commit('README.md')
            commit('map-platform/backend/map_platform/api.py')
            with contextlib.chdir(directory):
                self.assertFalse(changed(base))
                commit('esp32/lib/maps/src/maps.cpp')
                self.assertTrue(changed(base))

    def test_release_configuration_rejects_typos(self):
        sys.path.insert(0,str(scope.ROOT/'tools/development'))
        from ios_build import configurations
        self.assertEqual(configurations('Debug,Release'),('Debug','Release'))
        for value in ('','release','Debug,Debug','Debug,'):
            with self.assertRaises(ValueError):configurations(value)

if __name__=='__main__': unittest.main()
