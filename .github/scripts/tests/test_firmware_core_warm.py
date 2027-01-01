"""Matrix selection before restoring downloads or allocating a build runner."""
import contextlib
import datetime as dt
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import firmware_core_warm as warm

PRIMARY = warm.FIRMWARE_TARGETS['175']
SUPPORTED = warm.select_firmware_targets('all')
BLE = ['esp32/lib/ble_navigation/ble_navigation.cpp']


class WarmTests(unittest.TestCase):
    def test_unknown_diff_never_skips_qualification(self):
        with patch.object(warm, 'ensure_baseline', return_value=False):
            self.assertEqual(warm.select_targets('schedule', '', '', 'HEAD', lambda _: True), SUPPORTED)
            self.assertEqual(warm.select_targets('push', '', '', 'HEAD', lambda _: True),
                             sum(warm.FIRMWARE_TARGETS.values(), ()))
        with patch.object(warm, 'ensure_baseline', return_value=True), \
                patch.object(warm, 'changed_paths', side_effect=subprocess.CalledProcessError(1, 'git')):
            self.assertEqual(warm.select_targets('push', '', 'a'*40, 'HEAD', lambda _: True),
                             sum(warm.FIRMWARE_TARGETS.values(), ()))

    def test_manual_dispatch_needs_no_history(self):
        with patch.object(warm, 'ensure_baseline', side_effect=AssertionError):
            self.assertEqual(warm.select_targets('workflow_dispatch', '175', '', 'HEAD', lambda _: True), PRIMARY)

    def test_pushes_consider_only_primary_and_affected_families(self):
        def cold(paths):
            return warm.plan('push', '', paths, False, lambda _: False)

        self.assertEqual(cold(BLE), PRIMARY)
        self.assertEqual(cold(['esp32/tools/tests/test_map_transfer.cpp']), PRIMARY)
        self.assertEqual(cold(['esp32/lib/board/boards/waveshare_amoled_206.hpp']), SUPPORTED)
        self.assertCountEqual(cold(['esp32/lib/epaper_display/epaper_display.cpp']),
                              PRIMARY + warm.FIRMWARE_TARGETS['397'])
        self.assertCountEqual(cold(['esp32/lib/position_source/gnss_receiver.cpp']),
                              PRIMARY + warm.FIRMWARE_TARGETS['175_gnss'])
        self.assertEqual(warm.plan('push', '', BLE, False, lambda _: True), ())

    def test_weekly_qualification_and_explicit_repair_ignore_cache_hits(self):
        self.assertEqual(warm.plan('schedule', '', None, True, lambda _: True), SUPPORTED)
        self.assertEqual(warm.plan('schedule', '', None, False, lambda t: t != PRIMARY[2]), (PRIMARY[2],))
        for family, expected in warm.FIRMWARE_TARGETS.items():
            self.assertEqual(warm.plan('workflow_dispatch', family, None, False, lambda _: True), expected)
        every = warm.plan('workflow_dispatch', 'every', None, False, lambda _: True)
        self.assertEqual(len(every), len(set(every)))
        self.assertCountEqual(every, sum(warm.FIRMWARE_TARGETS.values(), ()))
        with self.assertRaises(ValueError):
            warm.plan('pull_request', '', None, False, lambda _: True)

    def test_only_exact_fresh_main_artifact_skips_a_runner(self):
        def artifacts(repo, name):
            self.assertEqual(repo, 'owner/project')
            self.assertTrue(name.startswith('firmware-core-Linux-X64-'))
            self.assertTrue(name.endswith('-' + 'a' * 64))
            target = name[len('firmware-core-Linux-X64-'):-65]
            if target == PRIMARY[4]:
                raise subprocess.CalledProcessError(1, 'gh')
            created = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=8 if target == PRIMARY[1] else 1)
            return [{'id': 42, 'expired': False, 'created_at': created.isoformat(),
                     'expires_at': (created + dt.timedelta(days=14)).isoformat(),
                     'name': 'other-key' if target == PRIMARY[2] else name,
                     'workflow_run': {'id': 1, 'head_branch': 'main', 'repository_id': 7,
                                      'head_repository_id': 8 if target == PRIMARY[3] else 7}}]

        output = io.StringIO()
        with patch.dict(os.environ, GITHUB_REF='refs/heads/main', GITHUB_EVENT_NAME='push',
                        GITHUB_REPOSITORY='owner/project', REPOSITORY_ID='7', RUNNER_OS='Linux',
                        RUNNER_ARCH='X64', CORE_HASH='a' * 64, HARDWARE='', BEFORE='a'*40, GITHUB_SHA='b'*40), \
                patch.object(warm, 'ensure_baseline', return_value=True), \
                patch.object(warm, 'changed_paths', return_value=BLE), \
                patch.object(warm, 'list_artifacts', side_effect=artifacts), contextlib.redirect_stdout(output):
            warm.main()
            os.environ['GITHUB_REF'] = 'refs/heads/topic'
            with self.assertRaises(SystemExit):
                warm.main()
        self.assertEqual(json.loads(output.getvalue().split('=', 1)[1]), list(PRIMARY[1:]))
