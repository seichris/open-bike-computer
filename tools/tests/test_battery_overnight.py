import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
spec = importlib.util.spec_from_file_location('battery_overnight', ROOT / 'tools/battery_overnight.py')
mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)

class OvernightTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        subprocess.run([sys.executable, str(ROOT / 'tools/battery_ab_example/generate_overnight.py'), self.temp.name], check=True, capture_output=True)
        self.path = Path(self.temp.name) / 'overnight-manifest.json'
        self.data = json.loads(self.path.read_text())

    def run_data(self):
        self.path.write_text(json.dumps(self.data)); return mod.analyze(self.path)

    def test_ordinary_dev_build_cannot_be_the_boot_only_control(self):
        self.data['pairs'][0][0]['profile'] = 'WAVESHARE_AMOLED_175'
        with self.assertRaises(ValueError):
            self.run_data()

    def test_examples_cannot_be_reported_as_real_data(self):
        del self.data['synthetic']
        with self.assertRaisesRegex(ValueError, 'synthetic'):
            self.run_data()
        self.data['synthetic'] = False
        with self.assertRaisesRegex(ValueError, 'synthetic'):
            self.run_data()

    def test_real_mode_checks_examples_without_matching_its_own_flag(self):
        # Exercise the real-mode guard with temporary fixtures only.
        self.data.update(synthetic=False, firmware_sha='1' * 40,
                         board_id='board-1', battery_id='cell-1', setup_notes='indoor')
        for pair in self.data['pairs']:
            for run in pair:
                old = self.path.parent / run['audit_file']
                new = old.with_name(old.name.removeprefix('SYNTHETIC-'))
                old.rename(new)
                run.update(audit_file=new.name, control_evidence='bench log')
        self.assertFalse(self.run_data()['synthetic'])
        self.data['pairs'][-1][-1]['control_evidence'] = 'Synthetic example'
        with self.assertRaisesRegex(ValueError, 'synthetic'):
            self.run_data()

    def test_paired_synthetic(self):
        result = self.run_data()
        self.assertTrue(result['synthetic'])
        self.assertEqual(result['estimated_delta_mean_percentage_points_per_day'], 3)
        self.assertIn('not zero cost', result['interpretation'])

    def test_usb_charging_and_controls_fail(self):
        for key in ('usb_disconnected_throughout', 'no_charging', 'boot_wake_passed', 'poll_healthy', 'pwr_wake_passed'):
            with self.subTest(key=key):
                saved = copy.deepcopy(self.data)
                self.data['pairs'][0][1][key] = False
                with self.assertRaises(ValueError): self.run_data()
                self.data = saved

    def test_bad_audit_evidence_fails(self):
        f = Path(self.temp.name) / self.data['pairs'][0][0]['audit_file']
        original = f.read_text()
        for find, replacement in [('vbus=0', 'vbus=1'), ('interval_valid=1', 'interval_valid=0'),
                                  ('confirmed_deep_sleep', 'no_retained_request'), ('wake_cause=3', 'wake_cause=6'),
                                  ('percent=70', 'percent=unknown')]:
            with self.subTest(find=find):
                f.write_text(original.replace(find, replacement))
                with self.assertRaises(ValueError): self.run_data()
        f.write_text(original)

    def test_no_assumption_of_polling_from_operator_or_profile(self):
        run = self.data['pairs'][0][1]
        f = self.path.parent / run['audit_file']
        original = f.read_text()
        lines = original.splitlines(keepends=True)
        for variant in (lines[:-1], lines + lines[-1:]):
            f.write_text(''.join(variant))
            with self.assertRaises(ValueError):
                self.run_data()
        for key, value in [('bootSequence', 100), ('available', False),
                           ('attemptId', '0000000000000000')]:
            record = json.loads(lines[-1])
            record['fields'][key] = value
            f.write_text(''.join(lines[:-1]) + json.dumps(record))
            with self.assertRaises(ValueError):
                self.run_data()
        for item, replacement in [('armed=armed', 'armed=program_rejected'),
                                  ('poll_state_read=1', 'poll_state_read=0'),
                                  ('0x0080', '0xFFFF'), ('0x0080', '0x0002'),
                                  ('bus_faults=0', 'bus_faults=1'),
                                  ('last_reason=1', 'last_reason=2'),
                                  ('coprocessor_timer=1', 'coprocessor_timer=0'),
                                  ('wake_pins=0000000000000001', 'wake_pins=0000000000000000')]:
            with self.subTest(replacement=replacement):
                f.write_text(original.replace(item, replacement))
                with self.assertRaises(ValueError):
                    self.run_data()
        f.write_text(original.replace('coprocessor_timer=1', 'coprocessor_timer=0')
                     .replace('strikes=2', 'strikes=32'))
        self.run_data()  # delayed CPU startup can legitimately stop the timer
        with self.assertRaises(ValueError):
            mod.audit(f, run['attempt_id'], mod.BASE)

    def test_sticky_fault_must_be_clear_when_reported(self):
        run = self.data['pairs'][0][1]
        f = self.path.parent / run['audit_file']
        original = f.read_text()
        self.run_data()  # Legacy firmware has only a fault count.
        for fault in ('none', 'unknown', 'read_addr_nack', ''):
            with self.subTest(fault=fault):
                f.write_text(original.replace('bus_faults=0',
                                              f'bus_faults=0;last_bus_fault={fault}'))
                if fault == 'none':
                    self.run_data()
                else:
                    with self.assertRaises(ValueError):
                        self.run_data()

    def test_unanswered_byte_must_be_absent_when_reported(self):
        run = self.data['pairs'][0][1]
        f = self.path.parent / run['audit_file']
        original = f.read_text()
        for shift in ('0x0000', '0xD100', '0x01A2', '0', ''):
            with self.subTest(shift=shift):
                f.write_text(original.replace(
                    'bus_faults=0',
                    f'bus_faults=0;last_bus_fault=none;nack_shift={shift}'))
                if shift == '0x0000':
                    self.run_data()
                else:
                    with self.assertRaises(ValueError):
                        self.run_data()

    def test_short_pilot_never_counts_as_an_overnight_result(self):
        run = self.data['pairs'][0][1]
        f = self.path.parent / run['audit_file']
        f.write_text(f.read_text().replace('28800000', '120000'))
        check = mod.audit(f, run['attempt_id'], mod.TEST, pilot=True)
        self.assertEqual(check['poll']['armed'], 'armed')
        with self.assertRaisesRegex(ValueError, 'four hours'):
            self.run_data()

    def test_repackaging_a_run_does_not_create_an_independent_attempt(self):
        run = self.data['pairs'][1][0]
        f = self.path.parent / run['audit_file']
        earlier = self.data['pairs'][0][1]['attempt_id']
        f.write_text(f.read_text().replace(run['attempt_id'], earlier))
        run['attempt_id'] = earlier
        with self.assertRaisesRegex(ValueError, 'reused sleep attempt'):
            self.run_data()

    def test_mixed_conditions_and_wrong_order_fail(self):
        self.data['pairs'][0][1]['start'] = '2026-01-02T02:00:00Z'
        with self.assertRaises(ValueError): self.run_data()
        self.data['pairs'][0].reverse()
        with self.assertRaises(ValueError): self.run_data()

if __name__ == '__main__': unittest.main()
