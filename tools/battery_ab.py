#!/usr/bin/env python3
"""Compare bracketed deep-sleep current captures; see docs/pwr-wake-battery-test.md."""
from __future__ import annotations

import argparse
from dataclasses import asdict
from datetime import datetime
import json
import math
from pathlib import Path
import re
import statistics
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'esp32' / 'tools'))
from power_trace_summary import TraceConfiguration, analyze_trace

BASE = 'WAVESHARE_AMOLED_175_BOOT_ONLY'
TEST = 'WAVESHARE_AMOLED_175_PWR_WAKE_TEST'


def instant(value):
    t = datetime.fromisoformat(value.replace('Z', '+00:00'))
    if t.utcoffset() is None:
        raise ValueError('capture midpoint must include a time zone')
    return t.timestamp()


def analyze(path):
    campaign = json.loads(path.read_text())
    if type(campaign.get('synthetic')) is not bool:
        raise ValueError('explicit boolean synthetic flag required')
    if not campaign['synthetic'] and (campaign['firmware_sha'] == '0' * 40
            or 'synthetic' in json.dumps({k: v for k, v in campaign.items() if k != 'synthetic'}).lower()):
        raise ValueError('replace all synthetic examples before analyzing measurements')
    if not re.fullmatch(r'[0-9a-f]{40}', campaign['firmware_sha']):
        raise ValueError('firmware_sha must be a full lowercase SHA')
    if campaign['board'] != 'standard non-GNSS Waveshare AMOLED 1.75':
        raise ValueError('this protocol is only for the standard non-GNSS 1.75')
    if not campaign['board_id'] or not campaign['setup_notes'] or not campaign['instrument_notes']:
        raise ValueError('board, setup and instrument notes required')
    voltage = campaign['supply_voltage_v']
    start, end = campaign['window_start_s'], campaign['window_end_s']
    minimum = 1 if campaign['synthetic'] else 10
    if end - start < minimum:
        raise ValueError(f'window must span at least {minimum} seconds')
    config = TraceConfiguration(supply_voltage_v=voltage, window_start_s=start,
                                window_end_s=end, minimum_sample_rate_hz=10000,
                                maximum_gap_factor=2)
    config.validate()
    blocks = campaign['blocks']
    if len(blocks) < 3:
        raise ValueError('at least three ABA blocks are required')
    results, previous, seen = [], -math.inf, set()
    hashes = {}
    for block in blocks:
        if len(block) != 3 or [r['profile'] for r in block] != [BASE, TEST, BASE]:
            raise ValueError('each block must have baseline, test, baseline in order')
        analyzed, times = [], []
        for run in block:
            t = instant(run['midpoint'])
            if t <= previous:
                raise ValueError('capture midpoints must be strictly increasing')
            previous = t
            times.append(t)
            if (run['sleep_confirmed'] is not True or run['boot_wake_passed'] is not True
                    or run['control_evidence'].strip() == ''):
                raise ValueError('each run needs confirmed sleep, successful BOOT wake and evidence')
            if run['profile'] == TEST and (run['poll_healthy'] is not True or run['pwr_wake_passed'] is not True):
                raise ValueError('test runs require healthy polling and a successful PWR wake control')
            binary = run['binary_sha256']
            if not re.fullmatch(r'[0-9a-f]{64}', binary):
                raise ValueError('each binary_sha256 must be a full lowercase hash')
            if run['profile'] in hashes and hashes[run['profile']] != binary:
                raise ValueError('binary hash changed within profile')
            hashes[run['profile']] = binary
            trace = (path.parent / run['trace']).resolve()
            summary = analyze_trace(trace, config)
            if summary.raw_sha256 in seen:
                raise ValueError('duplicate raw trace content')
            seen.add(summary.raw_sha256)
            analyzed.append(asdict(summary))
        fraction = (times[1] - times[0]) / (times[2] - times[0])
        a0, b, a1 = (x['average_current_mA'] for x in analyzed)
        baseline = a0 + fraction * (a1 - a0)
        delta = b - baseline
        results.append({'runs': analyzed, 'baseline_interpolated_mA': baseline,
                        'baseline_drift_mA': a1 - a0, 'delta_mA': delta,
                        'delta_charge_mAh_per_day': delta * 24,
                        'delta_energy_mWh_per_day_at_fixed_voltage': delta * voltage * 24})
    if hashes[BASE] == hashes[TEST]:
        raise ValueError('baseline and test binary hashes must differ')
    deltas = [b['delta_mA'] for b in results]
    return {'synthetic': campaign['synthetic'], 'firmware_sha': campaign['firmware_sha'],
            'profiles_binary_sha256': hashes, 'blocks': results,
            'delta_mA_mean': statistics.mean(deltas),
            'delta_mA_range': [min(deltas), max(deltas)],
            'delta_mA_sample_sd': statistics.stdev(deltas),
            'interpretation': 'Descriptive only: compare variation and drift with independently characterized instrument uncertainty; no significance or battery-runtime claim.'}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('manifest', type=Path)
    args = p.parse_args()
    try:
        print(json.dumps(analyze(args.manifest), indent=2, allow_nan=False))
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        print(f'battery A/B: {error}', file=sys.stderr)
        return 1
    return 0

if __name__ == '__main__':
    raise SystemExit(main())
