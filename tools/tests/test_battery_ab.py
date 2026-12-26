import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('battery_ab', ROOT / 'tools/battery_ab.py')
ab = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ab)

class BatteryABTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.path = Path(cls.temp.name) / 'manifest.json'
        subprocess.run([sys.executable, str(ROOT / 'tools/battery_ab_example/generate.py'), cls.temp.name], check=True, capture_output=True)
        cls.original = json.loads(cls.path.read_text())

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def setUp(self):
        self.data = copy.deepcopy(self.original)

    def run_data(self):
        self.path.write_text(json.dumps(self.data))
        return ab.analyze(self.path)

    def test_ordinary_dev_build_cannot_be_the_boot_only_control(self):
        self.data['blocks'][0][0]['profile'] = 'WAVESHARE_AMOLED_175'
        with self.assertRaises(ValueError):
            self.run_data()

    def test_examples_cannot_be_reported_as_real_data(self):
        del self.data['synthetic']
        with self.assertRaisesRegex(ValueError, 'synthetic'):
            self.run_data()
        self.data['synthetic'] = False
        with self.assertRaisesRegex(ValueError, 'synthetic'):
            self.run_data()

    def test_real_flag_reaches_window_validation_but_placeholders_do_not(self):
        self.data.update(synthetic=False, firmware_sha='1' * 40,
                         board_id='board-1', setup_notes='indoor', instrument_notes='meter')
        for block in self.data['blocks']:
            for run in block:
                run.update(trace=run['trace'].removeprefix('synthetic-'),
                           control_evidence='bench log')
        # The one-second fixture is too short for a real capture.
        with self.assertRaisesRegex(ValueError, 'at least 10 seconds'):
            self.run_data()
        self.data['blocks'][-1][-1]['control_evidence'] = 'Synthetic example'
        with self.assertRaisesRegex(ValueError, 'synthetic'):
            self.run_data()

    def test_synthetic_pulses_and_drift(self):
        result = self.run_data()
        self.assertTrue(result['synthetic'])
        self.assertAlmostEqual(result['delta_mA_mean'], 0.004, delta=0.0001)
        self.assertAlmostEqual(result['blocks'][0]['baseline_drift_mA'], 0.002, places=6)
        self.assertAlmostEqual(result['blocks'][0]['delta_charge_mAh_per_day'], 0.096, delta=0.003)

    def test_failed_controls_rejected(self):
        for field in ('sleep_confirmed', 'boot_wake_passed', 'poll_healthy', 'pwr_wake_passed'):
            with self.subTest(field=field):
                self.data = copy.deepcopy(self.original)
                self.data['blocks'][0][1][field] = False
                with self.assertRaises(ValueError): self.run_data()

    def test_reject_wrong_profile_duplicate_and_uncovered_window(self):
        self.data['blocks'][0][1]['profile'] = ab.BASE
        with self.assertRaises(ValueError): self.run_data()
        self.data = copy.deepcopy(self.original)
        self.data['blocks'][0][1]['trace'] = self.data['blocks'][0][0]['trace']
        with self.assertRaises(ValueError): self.run_data()
        self.data = copy.deepcopy(self.original)
        self.data['window_end_s'] = 2
        with self.assertRaises(ValueError): self.run_data()

    def test_reject_changed_binary_and_reversed_times(self):
        self.data['blocks'][1][1]['binary_sha256'] = 'c' * 64
        with self.assertRaises(ValueError): self.run_data()
        self.data = copy.deepcopy(self.original)
        self.data['blocks'][0][1]['midpoint'] = self.data['blocks'][0][0]['midpoint']
        with self.assertRaises(ValueError): self.run_data()

if __name__ == '__main__': unittest.main()
