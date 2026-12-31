"""Prove reduced profiles still enter every conditional arm in scoped libraries.

This is preprocessor coverage, not a firmware build or hardware qualification.
Keep it independent of the router's profile choices and use the actual inherited
PlatformIO definitions and source, so new ordinary/lifecycle-only branches fail
before CI can omit the profile that needs to compile them.
"""
import atexit
import configparser
from functools import lru_cache
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
ESP32_ROOT = ROOT / 'esp32'
sys.path.insert(0, str(ROOT / '.github/scripts'))
import changed_components
import ci_scopes


@lru_cache(maxsize=1)
def _platformio_config():
    config = configparser.ConfigParser(interpolation=None)
    config.read(ESP32_ROOT / 'platformio.ini')
    return config


@lru_cache(maxsize=None)
def preprocessor_flags(target):
    """Extract target preprocessor flags (-D/-U/-I/-include/-imacros) from platformio.ini."""
    config = _platformio_config()

    def expand(section, key):
        return re.sub(
            r'\$\{([^}]+)\}',
            lambda m: str(ESP32_ROOT) if m[1] == 'PROJECT_DIR' else expand(*m[1].rsplit('.', 1)),
            config[section][key],
        )

    def resolve_path(raw):
        path = Path(raw)
        return str(path if path.is_absolute() else (ESP32_ROOT / path).resolve())

    args = []
    tokens = iter(shlex.split(expand('env:' + target, 'build_flags')))
    for token in tokens:
        if token in ('-D', '-U'):
            args.append(token + next(tokens))
        elif token.startswith(('-D', '-U')):
            args.append(token)
        elif token == '-I':
            args.extend(('-I', resolve_path(next(tokens))))
        elif token.startswith('-I') and len(token) > 2:
            args.extend(('-I', resolve_path(token[2:])))
        elif token in ('-include', '-imacros'):
            resolved = resolve_path(next(tokens))
            if not Path(resolved).is_file():
                raise FileNotFoundError(f'{target}: missing preincluded header {resolved}')
            args.extend((token, resolved))
        elif token.startswith(('-include=', '-imacros=')):
            flag, raw = token.split('=', 1)
            resolved = resolve_path(raw)
            if not Path(resolved).is_file():
                raise FileNotFoundError(f'{target}: missing preincluded header {resolved}')
            args.extend((flag, resolved))
    return tuple(args)


def flags(target):
    return [arg for arg in preprocessor_flags(target) if arg.startswith('-D')]


PLATFORM_DEFINES = ('ARDUINO=10812', 'ARDUINO_ARCH_ESP32', 'ESP_PLATFORM',
                    'BOARD_HAS_PSRAM', 'MBEDTLS_VERSION_NUMBER=0x03000000',
                    'MBEDTLS_VERSION_MAJOR=3')
# Minimal ESP32-S3 Arduino sdkconfig.h baseline shared by every regular profile.
# Target preincludes (for example include/nimble_connection_config.h) override
# CONFIG_BT_NIMBLE_MAX_CONNECTIONS and derive feature switches per target.
SDKCONFIG_STUB = """\
#pragma once
#define CONFIG_BT_NIMBLE_MAX_CONNECTIONS 3
#define CONFIG_FREERTOS_GENERATE_RUN_TIME_STATS 1
#define CONFIG_FREERTOS_RUN_TIME_STATS_USING_ESP_TIMER 1
"""
# Separate host/diagnostic experiments and the isolated, manually built POI
# qualification signer, absent from every regular CI profile.
UNDEFINED_IN_REGULAR_PROFILES = {'DEVICE_OWNERSHIP_HOST_TEST', 'BLE_DEV_RANDOM_IDENTITY',
    'BLE_RADIO_CHARACTERIZATION', 'DISPLAY_POWER_DIAGNOSTICS', 'POWER_METRICS',
    'MAP_STREAM_QUALIFICATION_TRUST'}

MACRO_DEFINE_RE = re.compile(r'^#define ([A-Za-z_][A-Za-z_0-9]*)(?:\([^)]*\))?(?: (.*))?$')


@lru_cache(maxsize=1)
def _sdkconfig_include_dir():
    directory = tempfile.mkdtemp(prefix='bicino-profile-coverage-')
    atexit.register(shutil.rmtree, directory, ignore_errors=True)
    (Path(directory) / 'sdkconfig.h').write_text(SDKCONFIG_STUB)
    return directory


def _parse_dM_macros(output):
    macros = {}
    for line in output.splitlines():
        match = MACRO_DEFINE_RE.match(line)
        if match:
            macros[match[1]] = '' if match[2] is None else match[2]
    return macros


@lru_cache(maxsize=1)
def _compiler_builtin_macros():
    result = subprocess.run(
        ['g++', '-E', '-dM', '-x', 'c++', '-std=c++17', '-'],
        input='', text=True, capture_output=True, check=True,
    )
    return _parse_dM_macros(result.stdout)


def _target_cpp_command(target, extra_args):
    return [
        'g++', '-E', *extra_args, '-x', 'c++', '-std=c++17',
        '-isystem', _sdkconfig_include_dir(),
        *('-D' + definition for definition in PLATFORM_DEFINES),
        *preprocessor_flags(target),
        '-',
    ]


@lru_cache(maxsize=None)
def effective_macros(target):
    """Return effective non-builtin preprocessor macros for a PlatformIO target."""
    result = subprocess.run(
        _target_cpp_command(target, ('-dM',)),
        input='', text=True, capture_output=True, check=True,
    )
    builtins = _compiler_builtin_macros()
    return {name: value for name, value in _parse_dM_macros(result.stdout).items()
            if name not in builtins}


@lru_cache(maxsize=1)
def known_condition_inputs():
    # E-paper profiles define their board macro; each board's coverage below
    # evaluates only that board's profiles.
    known = set(UNDEFINED_IN_REGULAR_PROFILES)
    for hardware in ('all', '397', '175_gnss'):
        for profile in changed_components.select_firmware_targets(hardware):
            known.update(effective_macros(profile))
    return frozenset(known)


def check_condition_inputs(source):
    """Do not silently treat an unknown include-derived feature as zero."""
    logical = re.sub(r'\\\n', ' ', source)

    def names(expression):
        expression = re.sub(r'/\*.*?\*/|//[^\n]*|"(?:\\.|[^"\\])*"', '', expression, flags=re.S)
        return set(re.findall(r'\b[A-Za-z_][A-Za-z_0-9]*\b', expression)) - {'defined', 'true', 'false'}

    known = known_condition_inputs()
    local = {}
    for name, parameters, body in re.findall(r'^\s*#\s*define\s+([A-Za-z_][A-Za-z_0-9]*)(\([^\n]*?\))?([^\n]*)', logical, re.M):
        local[name] = names(body) - names(parameters)
    pending = names('\n'.join(re.findall(r'^\s*#\s*(?:if|elif|ifdef|ifndef)\b([^\n]*)', logical, re.M)))
    visited, missing = set(), set()
    while pending:
        name = pending.pop()
        if name in visited:
            continue
        visited.add(name)
        if name in local:
            pending.update(local[name])
        elif name not in known:
            missing.add(name)
    if missing:
        raise ValueError('unmodeled preprocessor inputs: ' + ', '.join(sorted(missing)))


def active_lines(source, target):
    check_condition_inputs(source)
    lines = []
    continued = False
    for index, line in enumerate(source.splitlines(), 1):
        directive = line.lstrip().startswith('#') or continued
        if re.match(r'\s*#\s*include\b', line):
            lines.append('')
        else:
            lines.append(line)
            if not directive and not line.rstrip().endswith('\\'):
                lines.append(f'__CI_LINE_{index}__')
        continued = line.rstrip().endswith('\\')
    result = subprocess.run(
        _target_cpp_command(target, ('-P',)),
        input='\n'.join(lines), text=True, capture_output=True, check=True,
    )
    return set(re.findall(r'__CI_LINE_(\d+)__', result.stdout))


# Conservative: an else branch, negation or disjunction never counts as e-paper-only.
EPAPER_ONLY_BRANCH = re.compile(r'#\s*(?:ifdef\s+WAVESHARE_EPAPER_397|(?:el)?if\s+(?=[^\n]*\bdefined\s*\(?\s*WAVESHARE_EPAPER_397\b)[\w\s()&]+)$')


def lines_outside_epaper_branches(source):
    """Return line numbers of code and includes that an AMOLED build can compile."""
    source = re.sub(r'/\*.*?\*/', lambda m: '\n' * m[0].count('\n'), source, flags=re.S)
    branches, outside = [], []
    for number, line in enumerate(source.splitlines(), 1):
        line = re.sub(r'//.*', '', line).strip()
        if re.match(r'#\s*(?:if|ifdef|ifndef)\b', line):
            branches.append(bool(EPAPER_ONLY_BRANCH.match(line)))
        elif re.match(r'#\s*elif\b', line):
            branches[-1] = bool(EPAPER_ONLY_BRANCH.match(line))
        elif re.match(r'#\s*else\b', line):
            branches[-1] = False
        elif re.match(r'#\s*endif\b', line):
            branches.pop()
        elif line and (not line.startswith('#') or re.match(r'#\s*include\b', line)) and not any(branches):
            outside.append(number)
    return outside


class FirmwareProfileCoverageTests(unittest.TestCase):
    def test_unknown_include_derived_conditions_fail_instead_of_looking_covered(self):
        for source in ('#if UNMODELED_FEATURE\nint hidden;\n#endif',
                       '#define ALIAS UNMODELED_FEATURE\n#if ALIAS\nint hidden;\n#endif',
                       '#if ARDUINO // known\n#endif\n#if UNMODELED_FEATURE\nint hidden;\n#endif',
                       '#define FIRMWARE_DIAGNOSTICS UNMODELED_FEATURE\n#if FIRMWARE_DIAGNOSTICS\nint hidden;\n#endif'):
            with self.assertRaisesRegex(ValueError, 'unmodeled preprocessor inputs: UNMODELED_FEATURE'):
                active_lines(source, 'WAVESHARE_AMOLED_175_PRODUCTION')

    def test_header_derived_macros_match_two_link_and_connection_profiles(self):
        probe = (
            '#if !defined(CONFIG_BT_NIMBLE_MAX_CONNECTIONS) || '
            'CONFIG_BT_NIMBLE_MAX_CONNECTIONS != (1 + BICINO_TWO_LINK)\n'
            '#error "connection profile mismatch"\n'
            '#endif\n'
            '#if BICINO_TWO_LINK\n'
            'int two_link_arm;\n'
            '#else\n'
            'int one_link_arm;\n'
            '#endif\n'
            '#if CONFIG_BT_NIMBLE_MAX_CONNECTIONS == 2\n'
            'int two_connections_arm;\n'
            '#elif CONFIG_BT_NIMBLE_MAX_CONNECTIONS == 1\n'
            'int one_connection_arm;\n'
            '#endif\n'
        )
        all_profiles = [
            profile
            for hardware in ('all', '397', '175_gnss')
            for profile in changed_components.select_firmware_targets(hardware)
        ]
        saw_two_link = set()
        saw_one_link = set()
        for profile in all_profiles:
            macros = effective_macros(profile)
            two_link = macros.get('BICINO_TWO_LINK')
            self.assertIn(two_link, ('0', '1'), profile)
            expected_connections = '2' if two_link == '1' else '1'
            self.assertEqual(
                macros.get('CONFIG_BT_NIMBLE_MAX_CONNECTIONS'),
                expected_connections,
                profile,
            )
            self.assertEqual(macros.get('APPLE_MEDIA_CLIENT_ENABLED'), two_link, profile)
            lines = active_lines(probe, profile)
            self.assertEqual(lines, {'5', '10'} if two_link == '1' else {'7', '12'}, profile)
            (saw_two_link if two_link == '1' else saw_one_link).add(profile)

        # Standard AMOLED production uses the same media transport as development.
        # GNSS and e-paper production still require separate qualification.
        self.assertIn('WAVESHARE_AMOLED_175', saw_two_link)
        self.assertIn('WAVESHARE_AMOLED_175_REMOTE_DEBUG', saw_two_link)
        self.assertIn('WAVESHARE_AMOLED_206', saw_two_link)
        for board in ('175', '206'):
            production = f'WAVESHARE_AMOLED_{board}_PRODUCTION'
            self.assertIn(production, saw_two_link)
            self.assertEqual(effective_macros(production)['FIRMWARE_DIAGNOSTICS'], '0')
        for profile in saw_two_link:
            self.assertEqual(effective_macros(profile)['BICINO_EXPLICIT_LEASE'], '1', profile)
        self.assertIn('WAVESHARE_AMOLED_175_GNSS', saw_two_link)
        for profile in ('WAVESHARE_AMOLED_175_GNSS_PRODUCTION', 'WAVESHARE_EPAPER_397_PRODUCTION'):
            self.assertIn(profile, saw_one_link)
            self.assertEqual(effective_macros(profile)['BICINO_EXPLICIT_LEASE'], '0', profile)
        self.assertIn('WAVESHARE_EPAPER_397', saw_one_link)
        self.assertEqual(effective_macros('WAVESHARE_EPAPER_397').get('BICINO_EXPLICIT_LEASE'), '1')

    def test_guard_detects_a_new_ordinary_or_lifecycle_only_branch(self):
        profiles = changed_components.select_firmware_targets('175')
        selected = ci_scopes.firmware_targets(['esp32/lib/ble_navigation/ble_navigation.cpp'], profiles)
        # Simulate the omission of ordinary that the coverage guard should catch.
        self.assertIn(profiles[0], selected)
        selected = set(selected) - {profiles[0]}
        for expression in ('FIRMWARE_DIAGNOSTICS && !DEVICE_REMOTE_DEBUG',
                           'BICINO_TWO_LINK && FIRMWARE_DIAGNOSTICS && !DEVICE_REMOTE_DEBUG',
                           'FIRMWARE_OPERATIONS_V1_ENABLED && !MAP_POIS_RUNTIME_ENABLED'):
            source = f'#if {expression}\nint requires_another_profile;\n#endif\n'
            all_lines = set().union(*(active_lines(source, p) for p in profiles))
            # Per board: an e-paper build compiling the arm does not cover AMOLED.
            selected_lines = set().union(*(active_lines(source, p) for p in selected if p in profiles))
            self.assertTrue(all_lines - selected_lines, expression)

    def test_transfer_libraries_keep_the_production_slot_poi_image(self):
        # Line coverage cannot see slot fit or diagnostics-off interactions of
        # nearby-POI code; remote-debug compiles it in a larger development slot.
        config = configparser.ConfigParser(interpolation=None)
        config.read(ROOT / 'esp32/platformio.ini')

        def option(section, key):
            while key not in config[section]:
                section = config[section]['extends'].strip()
            return config[section][key].strip()

        for board in ('175', '206'):
            profiles = changed_components.select_firmware_targets(board)
            production_slot = option(f'env:WAVESHARE_AMOLED_{board}_PRODUCTION', 'board_build.partitions')
            budget = {p for p in profiles if '-DMAP_POIS_RUNTIME_ENABLED=1' in flags(p)
                      and option('env:' + p, 'board_build.partitions') == production_slot}
            self.assertEqual(budget, {f'WAVESHARE_AMOLED_{board}_POI_LIFECYCLE_QUALIFICATION'})
            for library in ('ble_navigation', 'map_transfer'):
                selected = ci_scopes.firmware_targets([f'esp32/lib/{library}/example.cpp'], profiles)
                self.assertLessEqual(budget, set(selected), library)

    def test_selected_profiles_cover_existing_library_conditional_arms(self):
        for board in ('175', '206'):
            profiles = changed_components.select_firmware_targets(board)
            self.assert_board_coverage(profiles, profiles)
        # Exercise the reduced experimental pair used on shared hardware changes.
        self.assert_board_coverage(changed_components.select_firmware_targets('397'),
                                   changed_components.select_firmware_targets('175'), ['esp32/platformio.ini'])

    def test_epaper_named_sources_never_reach_amoled_images(self):
        # The router lets e-paper-named sources select only the e-paper board.
        self.assertEqual(lines_outside_epaper_branches(
            '#include "a.hpp"\n#ifdef WAVESHARE_EPAPER_397\n#include "epaper.hpp"\n#else\nint amoled;\n#endif\n'
            '#if defined(WAVESHARE_AMOLED_175) || defined(WAVESHARE_EPAPER_397)\nint both;\n#endif\n'
            '#if !defined(WAVESHARE_EPAPER_397)\nint not_epaper;\n#elif defined(WAVESHARE_EPAPER_397) && FOO\nint epaper;\n#endif\n'),
            [1, 5, 8, 11])
        sources = [p for directory in ('src', 'lib', 'include') for p in sorted((ROOT / 'esp32' / directory).rglob('*'))
                   if p.suffix in ('.c', '.cpp', '.h', '.hpp', '.inc')]
        named = [p for p in sources if ci_scopes.is_epaper_path(str(p.relative_to(ROOT)))]
        self.assertTrue(any(p.suffix == '.cpp' for p in named))
        for path in sources:
            source = path.read_text(errors='replace')
            outside = lines_outside_epaper_branches(source)
            if path not in named:
                lines = source.splitlines()
                leaks = [n for n in outside if re.match(r'\s*#\s*include\s*[<"][^>"]*epaper', lines[n - 1], re.I)]
                self.assertFalse(leaks, f'{path.relative_to(ROOT)}: e-paper include outside its board guard')
            elif path.suffix in ('.c', '.cpp'):
                self.assertFalse(outside, f'{path.relative_to(ROOT)}: e-paper translation unit compiles elsewhere')
            # E-paper-named headers are reachable only through the includes checked above.

    def assert_board_coverage(self, profiles, requested, extra=()):
        profile_set = set(profiles)
        for library in ('ble_navigation', 'map_transfer'):
            for path in sorted((ROOT / 'esp32/lib' / library).glob('*')):
                if path.suffix not in ('.cpp', '.hpp', '.h', '.inc'):
                    continue
                source = path.read_text()
                if not re.search(r'^\s*#\s*(?:if|elif)', source, re.M):
                    continue
                selected = [p for p in ci_scopes.firmware_targets([str(path.relative_to(ROOT)), *extra], requested)
                            if p in profile_set]
                try:
                    coverage = {p: active_lines(source, p) for p in profiles}
                except subprocess.CalledProcessError as error:
                    self.fail(f'{path.relative_to(ROOT)}: {error.stderr}')
                missing = set().union(*coverage.values()) - set().union(*(coverage[p] for p in selected))
                self.assertFalse(missing, f'{path.relative_to(ROOT)}: uncovered lines {sorted(missing, key=int)}')


if __name__ == '__main__':
    unittest.main()
