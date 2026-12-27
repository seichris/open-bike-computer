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
    # BLE and transfer-only edits do not change the rider-badge rasterizer.
    inputs = product_inputs(paths)
    return not inputs or any(not p.startswith(('esp32/lib/ble_navigation/',
        'esp32/lib/map_transfer/', 'esp32/lib/device_transfer/')) for p in inputs)


def zone_contracts_required(paths, *, ios, firmware_host):
    if not (ios or firmware_host):
        return False
    narrow = shared_fast_checks(paths)
    # The zone fixture has Swift and both-board wire/display consumers. The
    # release-history and boot-evidence Python tools have none of those inputs.
    return narrow is None or 'ios-navigation-workout' in narrow


def map_scopes(paths, *, selected):
    result = dict.fromkeys(MAP_SCOPES, False)
    if not selected:
        return result
    if paths and set(paths) <= COMPOSE_LOCKS:
        result['map_deploy'] = True
    elif paths and set(paths) <= NATIVE_READER_INPUTS:
        result['map_readers'] = True
    elif paths and all(p.startswith('map-platform/catalog/') for p in paths):
        result['map_catalog'] = True
    else:
        # Backend/config/workflow changes can affect every deployed consumer.
        result = dict.fromkeys(MAP_SCOPES, True)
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


# The experimental GNSS 1.75 variant, in changed_components.FIRMWARE_TARGETS
# order. Diagnostics on and off, and both partition layouts: together they
# enter every arm of the receiver code and the plain 1.75 arms it shares.
GNSS_PROFILE_SUFFIXES = ('', '_REMOTE_DEBUG', '_PRODUCTION')
GNSS_SHARED_SUFFIXES = ('', '_PRODUCTION')


def gnss_firmware_targets(suffixes=GNSS_PROFILE_SUFFIXES):
    return tuple('WAVESHARE_AMOLED_175_GNSS' + s for s in suffixes)


def is_gnss_variant_path(path):
    # Only the variant's board file names it. The receiver implementation in
    # lib/position_source compiles into every image (as stubs elsewhere), so
    # it routes like shared firmware, not like a variant-only source.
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
        else:
            boards.update(PWR_WAKE_TEST_BOARDS)
    return tuple(target for board, target in zip(PWR_WAKE_TEST_BOARDS, PWR_WAKE_TEST_TARGETS)
                 if board in boards)


def firmware_targets(paths, full_targets):
    """Automatic pull-request and merge-group firmware selection.

    Manual, release and core-warm runs pass no paths and keep exactly the
    requested matrix. Automatic selection also builds the experimental e-paper
    board, which no release ships, whenever a change can reach its image.
    """
    if not paths:
        return full_targets
    inputs = product_inputs(paths)
    epaper = [p for p in inputs if is_epaper_path(p)]
    gnss = [p for p in inputs if is_gnss_variant_path(p)]
    regular_inputs = [p for p in inputs if p not in epaper and p not in gnss]
    # A diff confined to experimental boards needs only those boards' matrices.
    amoled = amoled_firmware_targets(regular_inputs, full_targets) if regular_inputs or not inputs else ()
    shared = any(not (p.startswith('esp32/') and '206' in p) for p in regular_inputs)
    if epaper:
        added = epaper_firmware_targets()
    elif shared:
        # Shared firmware, build and CI inputs; 206-named sources never reach it.
        added = epaper_firmware_targets(EPAPER_SHARED_SUFFIXES)
    else:
        added = ()
    if gnss:
        added += gnss_firmware_targets()
    elif shared:
        added += gnss_firmware_targets(GNSS_SHARED_SUFFIXES)
    added += pwr_wake_test_targets(inputs)
    return amoled + tuple(t for t in added if t not in amoled)


def amoled_firmware_targets(paths, full_targets):
    paths = product_inputs(paths)
    relevant = [p for p in paths if p.startswith('esp32/')]
    if not relevant:
        return full_targets
    if all('206' in p for p in relevant):
        return board_firmware_targets(('206',))
    # Never let a second library edit drop a board that needs all its
    # profiles. Experimental-only paths were separated by firmware_targets.
    board_inputs = ('esp32/lib/board/', 'esp32/lib/board_startup/',
                    'esp32/lib/waveshare_board/', 'esp32/lib/panel/',
                    'esp32/lib/power/', 'esp32/lib/display/')
    if any('206' in path or not path.startswith('esp32/lib/') or
           path.startswith(board_inputs) for path in relevant):
        return board_firmware_targets(('175', '206'))
    if len(relevant) != len(paths):
        # CI/runner inputs exercise the requested hardware family. Resolve
        # board/runtime changes first so a mixed diff cannot hide their board.
        return full_targets
    production_libraries = ('map_transfer', 'device_transfer', 'ble_navigation', 'maps', 'gui', 'device_debug', 'world_radio')
    if any(p.split('/')[2] not in production_libraries for p in relevant):
        return full_targets
    profiles = {'_PRODUCTION'}
    for path in relevant:
        if path.startswith(('esp32/lib/ble_navigation/', 'esp32/lib/map_transfer/')):
            # Remote-debug inherits ordinary diagnostics and adds debug/trust
            # branches; production exercises their disabled branches. The POI
            # budget profile is the only diagnostics-off, production-slot image of
            # their nearby-POI code. Neither library contains the lifecycle-only
            # adapter implementation.
            profiles.update(('_REMOTE_DEBUG', '_POI_LIFECYCLE_QUALIFICATION'))
        else:
            profiles.update(('_LIFECYCLE_QUALIFICATION', '_POI_LIFECYCLE_QUALIFICATION'))
            if path.startswith(('esp32/lib/device_debug/', 'esp32/lib/gui/', 'esp32/lib/maps/')):
                profiles.add('_REMOTE_DEBUG')
            if path.startswith(('esp32/lib/world_radio/', 'esp32/lib/gui/')):
                profiles.update(('', '_REMOTE_DEBUG'))
    # Match exact suffixes: '_LIFECYCLE_QUALIFICATION' is also a POI suffix tail.
    return tuple(t for t in full_targets if re.fullmatch(r'WAVESHARE_AMOLED_\d{3}(.*)', t)[1] in profiles)


def ios_scopes(paths, *, native, selected):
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
    simulator = native and (not paths or any(not p.endswith('.swift') or p.startswith(shared) or Path(p).name in simulator_names for p in paths))
    release = native and (not paths or any(not p.endswith('.swift') or '/BuildIdentity' in p or '/AppIdentity' in p for p in paths))
    watch_check = 'ios-fast-type-check-the-complete-watch-source-graph'
    if not full and paths and all(p.endswith('.swift') and not p.startswith(shared) for p in paths):
        selected_checks.remove(watch_check)
    return {'ios_checks': selected_checks, 'ios_simulator': simulator, 'ios_release': release}
