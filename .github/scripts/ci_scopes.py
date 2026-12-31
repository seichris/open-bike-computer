"""Conservative sub-scopes for the component gate (shared with local checks)."""
from __future__ import annotations

import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools/development'))
from swift_compile import sources

MAP_SCOPES = ('map_source', 'map_catalog', 'map_social', 'map_readers', 'map_deploy')
SWIFT_GROUPS = json.loads((ROOT / 'tools/development/swift-sources.json').read_text())['groups']
# These inputs live outside the map backend but are compiled by its macOS job.
NATIVE_READER_INPUTS = {
    'tools/development/swift_compile.py',
    'tools/development/swift-sources.json',
    *(path for path in sources('topography-native-reader', SWIFT_GROUPS) if not path.startswith('map-platform/')),
}
COMPOSE_LOCKS = {'map-platform/deploy/compose.yaml', 'map-platform/deploy/compose.development.yaml'}

# Inputs consumed only by existing fast checks. Keep one mapping for local and
# hosted selection; adding an input here must identify its executable consumers.
SHARED_FAST_CHECKS = {
    'protocol/fixtures/renderer-tuning-v1.txt': (
        'ios-navigation-map',
        'esp32-host-render-ahead-map-architecture-host-tests',
        'esp32-host-remote-device-debug-host-tests',
    ),
    'protocol/fixtures/workout-zones-v1.json': ('ios-navigation-workout',),
    'tools/firmware_ota_channels.py': ('esp32-host-firmware-manifest-tests',),
    'tools/firmware_release_history.py': ('esp32-host-firmware-manifest-tests',),
    'tools/verify_firmware_boot_acceptance.py': ('esp32-host-firmware-manifest-tests',),
}


def registry_checks():
    return json.loads((ROOT / 'tools/development/checks.json').read_text())['checks']


# These files affect the always-run selection job or repository configuration.
# They have no product consumers, even alongside a firmware or iOS change.
SELECTION_ONLY_PATHS = {'.github/scripts/workflow_policy.py', '.github/dependabot.yml', 'tools/social-demo'}


def product_inputs(paths):
    # CI/development unit tests already run in the selection job.
    return [p for p in paths or () if p not in SELECTION_ONLY_PATHS and not p.endswith('.md') and not p.startswith(
        ('.github/scripts/tests/', 'tools/development/tests/'))]


def shared_fast_checks(paths):
    """Return exact checks only when every executable input is explicitly mapped."""
    inputs = product_inputs(paths)
    if not inputs or any(p not in SHARED_FAST_CHECKS for p in inputs):
        return None
    selected = {check for p in inputs for check in SHARED_FAST_CHECKS[p]}
    known = {c['id'] for c in registry_checks()}
    if selected - known:
        raise ValueError('shared input references unknown checks: ' + ', '.join(sorted(selected - known)))
    return selected


def firmware_host_checks(paths, *, selected):
    checks = [c['id'] for c in registry_checks() if c['component'] == 'firmware_host']
    narrow = shared_fast_checks(paths)
    result = [c for c in checks if narrow is None or c in narrow] if selected else []
    if selected and not result:
        raise ValueError('selected firmware host component has no checks')
    return result


def firmware_renderer_required(paths):
    return not paths or any(not p.startswith('esp32/lib/') or
        p.split('/')[2] in HARDWARE_LIBS | {'gui', 'maps', 'device_debug', 'images',
            'social_riders', 'renderer_tuning', 'renderer_diagnostics'}
        for p in firmware_inputs(paths))


def zone_contracts_required(paths, *, ios, firmware_host):
    if not (ios or firmware_host):
        return False
    narrow = shared_fast_checks(paths)
    # The zone fixture has Swift and both-board wire/display consumers. The
    # release-history and boot-evidence Python tools have none of those inputs.
    if narrow is not None:
        return 'ios-navigation-workout' in narrow
    # Retain conservative coverage for new UI, device and protocol consumers.
    return not paths or any(not p.startswith(('esp32/lib/map_transfer/', 'esp32/lib/map_transfer_http/',
        'esp32/lib/storage/', 'esp32/lib/firmware_update/', 'esp32/lib/position_source/',
        'esp32/lib/maps/', 'esp32/lib/device_transfer/', 'map-platform/'))
        for p in product_inputs(paths))


def map_scopes(paths, *, selected):
    result = dict.fromkeys(MAP_SCOPES, False)
    if not selected:
        return result
    if not paths:
        return dict.fromkeys(MAP_SCOPES, True)
    for path in paths:
        if path in COMPOSE_LOCKS:
            result['map_deploy'] = True
        elif path in NATIVE_READER_INPUTS:
            result['map_readers'] = True
        elif path.startswith('map-platform/catalog/'):
            result['map_catalog'] = True
        else:
            return dict.fromkeys(MAP_SCOPES, True)
    return result


# Profile suffixes of changed_components.FIRMWARE_TARGETS, in registry order.
FIRMWARE_PROFILE_SUFFIXES = ('', '_REMOTE_DEBUG', '_PRODUCTION', '_LIFECYCLE_QUALIFICATION',
                             '_POI_LIFECYCLE_QUALIFICATION')


def board_firmware_targets(boards):
    return tuple('WAVESHARE_AMOLED_'+b+s for b in boards for s in FIRMWARE_PROFILE_SUFFIXES)


# The experimental e-paper family, in changed_components.FIRMWARE_TARGETS order.
EPAPER_PROFILE_SUFFIXES = ('', '_DISPLAY_TEST', '_POWER_METRICS', '_IMU_DIAGNOSTICS',
                           '_LIGHT_SLEEP', '_PRODUCTION')
# Diagnostics on and off, and both partition layouts including the 3 MiB
# production slot: together they enter every e-paper arm of the scoped libraries.
EPAPER_SHARED_SUFFIXES = ('', '_PRODUCTION')


def epaper_firmware_targets(suffixes=EPAPER_PROFILE_SUFFIXES):
    return tuple('WAVESHARE_EPAPER_397' + s for s in suffixes)


def is_epaper_path(path):
    # A coverage test keeps e-paper-named firmware sources out of AMOLED images.
    return path.startswith('esp32/') and 'epaper' in path.lower()


# The experimental GNSS variant uses both partition layouts on shared inputs.
GNSS_PROFILE_SUFFIXES = ('', '_REMOTE_DEBUG', '_PRODUCTION')
GNSS_SHARED_SUFFIXES = ('', '_PRODUCTION')


def gnss_firmware_targets(suffixes=GNSS_PROFILE_SUFFIXES):
    return tuple('WAVESHARE_AMOLED_175_GNSS' + s for s in suffixes)


def is_gnss_variant_path(path):
    # Receiver code also compiles as stubs in the primary image.
    return path.startswith('esp32/') and '175_gnss' in path.lower()


# Compile the isolated hardware experiment when its implementation or board
# integration changes. Manual and release matrices do not pick up these images.
PWR_WAKE_TEST_BOARDS = ("175", "175_GNSS", "206")
PWR_WAKE_TEST_TARGETS = tuple(
    f"WAVESHARE_AMOLED_{board}_PWR_WAKE_TEST" for board in PWR_WAKE_TEST_BOARDS
)
PWR_WAKE_SHARED_INPUTS = {"esp32/platformio.ini", "esp32/src/main.cpp"}
PWR_WAKE_INPUT_PREFIXES = (
    "esp32/lib/board/", "esp32/lib/board_startup/amoled.cpp",
    "esp32/lib/power/", "esp32/lib/waveshare_board/",
)


def pwr_wake_test_targets(inputs):
    boards = set()
    for path in inputs:
        if is_epaper_path(path):
            continue
        if path not in PWR_WAKE_SHARED_INPUTS and not path.startswith(PWR_WAKE_INPUT_PREFIXES):
            continue
        if is_gnss_variant_path(path):
            boards.add("175_GNSS")
        elif "206" in path:
            boards.add("206")
        elif "175" in path:
            boards.add("175")
            if "175_common" in path:
                boards.add("175_GNSS")
        else:
            boards.update(PWR_WAKE_TEST_BOARDS)
    return tuple(target for board, target in zip(PWR_WAKE_TEST_BOARDS, PWR_WAKE_TEST_TARGETS)
                 if board in boards)


# Both ordinary and production are required even if a diagnostic profile
# happens to cover the same preprocessor arms today.
BASE = {'', '_PRODUCTION'}
DEBUG = '_REMOTE_DEBUG'
LIFECYCLE = '_LIFECYCLE_QUALIFICATION'
POI = '_POI_LIFECYCLE_QUALIFICATION'
PROFILE_EXTRAS = {
    'ble_navigation': {DEBUG, POI},
    'map_transfer': {DEBUG, POI},
    'map_transfer_http': {DEBUG, LIFECYCLE, POI},
    'device_transfer': {LIFECYCLE, POI},
    'firmware_update': {LIFECYCLE, DEBUG},
    'firmware_maintenance': {LIFECYCLE},
    'storage': {LIFECYCLE, POI},
    'device_debug': {DEBUG, LIFECYCLE, POI},
    'maps': {DEBUG, LIFECYCLE, POI},
    'gui': {DEBUG, LIFECYCLE, POI},
    'world_radio': {DEBUG, LIFECYCLE, POI},
    'social_riders': {DEBUG},
    'renderer_tuning': {DEBUG},
    'renderer_diagnostics': {DEBUG},
    'ride_diagnostics': {DEBUG},
    'position_source': {DEBUG},
    'apple_media': set(), 'battery': set(), 'gps': set(), 'i18n': set(),
    'local_time': set(), 'ride_automation': set(), 'route_elevation': set(),
    'time_format': set(), 'utils': set(),
}
HARDWARE_LIBS = {'board', 'board_input', 'board_startup', 'waveshare_board', 'panel',
                 'power', 'power_management', 'power_metrics', 'display', 'display_power',
                 'tft', 'lvgl', 'bicino_style'}
# Shared AMOLED geometry can regress independently on the rectangular panel.
SHARED_LAYOUTS = {'rideStatsAmoled.cpp', 'mapSchedulerAmoled.cpp', 'mapCameraAmoled.cpp'}
RENDER_TEST = 'esp32/tools/tests/test_social_riders_render.cpp'


def firmware_inputs(paths):
    return [p for p in product_inputs(paths) if p == RENDER_TEST or not p.startswith(
        ('esp32/tools/tests/', 'ios-app/', 'map-platform/', 'tools/tests/'))]


def diagnostic_targets(inputs):
    """Compile the affected experiments on PRs, independently of release selection."""
    targets = set()
    for path in inputs:
        if is_epaper_path(path) or is_gnss_variant_path(path):
            continue
        profiles = set()
        if path.startswith(('esp32/lib/panel/', 'esp32/lib/display_power/', 'esp32/lib/board_startup/')):
            profiles.add('DISPLAY_TEST')
        if path.startswith(('esp32/lib/power_metrics/', 'esp32/lib/power_management/', 'esp32/lib/power/')):
            profiles.update(('POWER_METRICS', 'LIGHT_SLEEP'))
        if path == 'esp32/lib/maps/src/maps.cpp':
            profiles.add('MAPIO_DIAGNOSTICS')
        if path.startswith('esp32/lib/board/boards/'):
            profiles.update(('DISPLAY_TEST', 'POWER_METRICS', 'LIGHT_SLEEP'))
        boards = ('206',) if '206' in path else ('175',) if '175' in path and '/panel/' not in path else ('175', '206')
        targets.update(f'WAVESHARE_AMOLED_{b}_{p}' for b in boards for p in profiles)
    return tuple(sorted(targets))


def firmware_targets(paths, full_targets):
    """Union independent path requirements. Explicit hardware requests stay exact."""
    if not paths:
        return full_targets
    inputs = firmware_inputs(paths)
    selected = set()
    requested = [b for b in ('175', '206') if f'WAVESHARE_AMOLED_{b}' in full_targets]
    for path in inputs:
        if is_epaper_path(path):
            selected.update(epaper_firmware_targets())
            continue
        if is_gnss_variant_path(path):
            selected.update(gnss_firmware_targets())
            continue
        if path.startswith('esp32/') and re.search(r'(?<![0-9])206(?![0-9])', path):
            selected.update(board_firmware_targets(('206',)))
            continue
        if path.startswith('esp32/lib/board/boards/') and '175' in path:
            selected.update(board_firmware_targets(('175',)))
            if '175_common' in path:
                selected.update(gnss_firmware_targets(GNSS_SHARED_SUFFIXES))
            continue
        if path == RENDER_TEST or path.startswith(('tools/ride_stats_preview/',
                'tools/generate_ride_stats_preview.py', 'esp32/tools/run_social_riders_render_test.py')):
            selected.add('WAVESHARE_AMOLED_175_REMOTE_DEBUG')
            continue
        library = path.split('/')[2] if path.startswith('esp32/lib/') else None
        if library == 'position_source':
            selected.update(gnss_firmware_targets())
        if library in HARDWARE_LIBS or (path.startswith('esp32/') and library is None):
            selected.update(board_firmware_targets(('175', '206')))
            selected.update(epaper_firmware_targets(EPAPER_SHARED_SUFFIXES))
            selected.update(gnss_firmware_targets(GNSS_SHARED_SUFFIXES))
        elif library is None:
            # CI and development tooling exercise all four build recipes.
            selected.update(full_targets)
            selected.update(epaper_firmware_targets(EPAPER_SHARED_SUFFIXES))
            selected.update(gnss_firmware_targets(GNSS_SHARED_SUFFIXES))
        else:
            if Path(path).name in SHARED_LAYOUTS or 'layout' in path.lower():
                selected.update(board_firmware_targets(('206',)))
            profiles = BASE | PROFILE_EXTRAS.get(library, set(FIRMWARE_PROFILE_SUFFIXES))
            selected.update(f'WAVESHARE_AMOLED_{b}{suffix}' for b in requested for suffix in profiles)
    ordered = board_firmware_targets(('175', '206')) + epaper_firmware_targets() + gnss_firmware_targets()
    return tuple(t for t in ordered if t in selected) + pwr_wake_test_targets(inputs) + diagnostic_targets(inputs)


def ios_shards(checks):
    """Keep the two long Swift suites off each other's critical path."""
    groups = {'map': [], 'presentation': [], 'contracts': []}
    for check in checks:
        group = {'ios-navigation-map': 'map', 'ios-navigation-presentation': 'presentation'}.get(check, 'contracts')
        groups[group].append(check)
    return [{'id': key, 'checks': values} for key, values in groups.items() if values]


def ios_scopes(paths, *, native, selected, native_inputs=None):
    checks = registry_checks()
    fast = [c for c in checks if c['component'] == 'ios']
    if not selected:
        return {'ios_checks': [], 'ios_simulator': False, 'ios_release': False}
    narrow = shared_fast_checks(paths)
    if narrow is not None:
        return {'ios_checks': [c['id'] for c in fast if c['id'] in narrow],
                'ios_simulator': False, 'ios_release': False}
    full = not paths or any(not p.endswith('.swift') for p in paths)
    nav = [c for c in fast if 'ciInputs' in c]
    inputs = {}
    for c in nav:
        metadata = c['ciInputs']
        inputs[c['id']] = set(metadata.get('inputs', []))
        for g in metadata.get('swiftGroups', []):
            inputs[c['id']].update(sources(g, SWIFT_GROUPS))
    def matches(check, path):
        return path in inputs[check['id']] or path.startswith(tuple(check['ciInputs'].get('inputPrefixes', [])))
    # An unknown or deleted source is never evidence that a helper is irrelevant.
    full = full or any(not any(matches(c, p) for c in nav) for p in paths or [])
    selected_checks = [c['id'] for c in fast if 'ciInputs' not in c or full or any(matches(c,p) for p in paths)]
    shared = ('ios-app/BikeComputer/WorkoutShared/', 'ios-app/BikeComputer/RideShared/', 'ios-app/BikeComputer/BikeComputerWatch/', 'ios-app/BikeComputer/BikeComputerLiveActivity/')
    project = (ROOT / 'ios-app/BikeComputer/BikeComputer.xcodeproj/project.pbxproj').read_text()
    # These dedicated targets explicitly enumerate their production and test files.
    phases = project[project.index('/* Begin PBXSourcesBuildPhase section */'):project.index('/* End PBXSourcesBuildPhase section */')]
    simulator_names = set(re.findall(r'/\* ([^/]+\.swift) in Sources \*/', phases))
    # Fast-only fixtures next to an app edit must not trigger a Release build.
    app = paths if native_inputs is None else native_inputs
    simulator = native and (not app or any(not p.endswith('.swift') or p.startswith(shared)
                                           or Path(p).name in simulator_names for p in app))
    release = native and (not app or any(not p.endswith('.swift') or '/BuildIdentity' in p
                                         or '/AppIdentity' in p for p in app))
    watch_check = 'ios-fast-type-check-the-complete-watch-source-graph'
    if not full and paths and all(p.endswith('.swift') and not p.startswith(shared) for p in paths):
        selected_checks.remove(watch_check)
    return {'ios_checks': selected_checks, 'ios_simulator': simulator, 'ios_release': release}
