#!/usr/bin/env python3
"""Analyze paired battery-only sleep-audit exports; never estimates electrical current."""
import argparse
from datetime import datetime
import hashlib
import json
from pathlib import Path
import re
import statistics
import sys
from sleep_audit_summary import summarize

BASE = 'WAVESHARE_AMOLED_175_BOOT_ONLY'
TEST = 'WAVESHARE_AMOLED_175_PWR_WAKE_TEST'


def parse_time(s):
    t = datetime.fromisoformat(s.replace('Z', '+00:00'))
    if t.utcoffset() is None:
        raise ValueError('times require a time zone')
    return t.timestamp()


def check_poll(state):
    """Match the 1.75 BOOT-wake criteria in hardware/README.md section 9."""
    if (state.get('source') != 'pmu_event_poll' or state.get('armed') != 'armed'
            or state.get('poll_state_read') != '1' or state.get('wake_cause') != '3'
            or state.get('bus_faults') != '0'
            or state.get('last_bus_fault', 'none') != 'none'
            or state.get('nack_shift', '0x0000') != '0x0000'):
        raise ValueError('missing or unhealthy PWR polling evidence')
    status = state.get('last_status') or ''
    if not re.fullmatch(r'0x00[0-9A-F]{2}', status) or int(status, 16) & 0x02:
        raise ValueError('no valid PMU read or a PWR press during the BOOT control')
    strikes = state.get('strikes') or ''
    timer = state.get('coprocessor_timer')
    if not re.fullmatch(r'[0-9]{1,2}', strikes) or int(strikes) > 32:
        raise ValueError('invalid PWR poll strike count')
    # 32 consecutive main-awake strikes can retire the timer during a slow boot.
    if (state.get('last_reason') not in ('0', '1')
            or (int(strikes) and state.get('last_reason') != '1')
            or timer not in ('0', '1') or (timer == '0' and int(strikes) != 32)):
        raise ValueError('PWR polling stopped or reported an unexpected strike')


def audit(path, attempt, profile, *, pilot=False):
    raw = path.read_bytes()
    # Parse the same bytes that are hashed; reject malformed/ambiguous exports.
    records = []
    for line in raw.decode('utf-8').splitlines():
        if line.strip():
            item = json.loads(line)
            if not isinstance(item, dict): raise ValueError('JSONL record must be an object')
            records.append(item)
    attempts = [a for a in summarize(records) if a['attemptId'] == attempt]
    if len(attempts) != 1 or attempts[0]['classification'] != 'confirmed_deep_sleep':
        raise ValueError('missing or unconfirmed sleep attempt')
    a = attempts[0]
    duration = a['entryToEarlyBootMs']
    if duration is None or duration <= 0:
        raise ValueError('missing or invalid sleep interval')
    if not pilot and duration < 4 * 3600 * 1000:
        raise ValueError('valid on-device sleep interval must be at least four hours')
    boots = set()
    def one(phase, domain):
        found = [o for o in a['observations'] if o['phase'] == phase and o['domain'] == domain]
        if len(found) != 1 or found[0]['available'] is not True:
            raise ValueError(f'missing, duplicated or unavailable {phase} {domain}')
        boot = found[0]['bootSequence']
        if type(boot) is not int or boot < 0:
            raise ValueError('missing wake boot sequence')
        boots.add(boot)
        return found[0]['state']
    resume = one('wake', 'resume')
    if (resume.get('interval_kind') != 'entry_to_early_boot'
            or resume.get('wake_cause') != '3' or resume.get('reset_code') != '8'
            or resume.get('wake_pins') != '0000000000000001'):
        raise ValueError('interval or BOOT wake evidence invalid')
    before, after = one('retained_request', 'battery'), one('early_boot', 'battery')
    poll = None
    if profile == TEST:
        poll = one('wake', 'pwr_key')
        check_poll(poll)
    elif profile != BASE or any(o['domain'] == 'pwr_key' for o in a['observations']):
        raise ValueError('unexpected PWR polling evidence on baseline')
    if len(boots) != 1:
        raise ValueError('observations span multiple wake boots')
    values = []
    for state in (before, after):
        if state.get('vbus') != '0' or state.get('present') != '1':
            raise ValueError('battery absent or USB/VBUS present or unknown')
        pct = state.get('percent')
        if pct is None or not pct.isdigit() or not 0 <= int(pct) <= 100:
            raise ValueError('missing or invalid battery percentage')
        values.append(int(pct))
    if values[1] > values[0]:
        raise ValueError('gauge increased; charging or gauge drift makes this interval unsuitable')
    return {'boot_sequence': boots.pop(), 'poll': poll, 'duration_hours': duration / 3600000, 'percent_before': values[0],
            'percent_after': values[1], 'voltage_before_mV': before.get('voltage_mV'),
            'voltage_after_mV': after.get('voltage_mV'), 'raw_sha256': hashlib.sha256(raw).hexdigest()}


def analyze(path):
    m = json.loads(path.read_text())
    if type(m.get('synthetic')) is not bool:
        raise ValueError('explicit boolean synthetic flag required')
    if not m['synthetic'] and (m['firmware_sha'] == '0' * 40
            or 'synthetic' in json.dumps({k: v for k, v in m.items() if k != 'synthetic'}).lower()):
        raise ValueError('replace all synthetic examples before analyzing measurements')
    if m['board'] != 'standard non-GNSS Waveshare AMOLED 1.75' or not m['board_id'] or not m['battery_id'] or not m['setup_notes']:
        raise ValueError('standard board, battery and setup identity required')
    if not re.fullmatch(r'[0-9a-f]{40}', m['firmware_sha']): raise ValueError('invalid firmware SHA')
    pairs = m['pairs']
    if len(pairs) < 3: raise ValueError('at least three pairs required')
    prior = float('-inf')
    seen, attempts, binary = set(), set(), {}
    output = []
    for index, pair in enumerate(pairs):
        expected = [BASE, TEST] if index % 2 == 0 else [TEST, BASE]
        if len(pair) != 2 or [r['profile'] for r in pair] != expected:
            raise ValueError('pairs must alternate AB, BA, AB')
        runs = []
        for run in pair:
            start, end = parse_time(run['start']), parse_time(run['end'])
            if start <= prior or end <= start: raise ValueError('runs must be chronological and non-overlapping')
            prior = end
            if any(run.get(key) is not True for key in ('usb_disconnected_throughout', 'no_charging', 'boot_wake_passed')):
                raise ValueError('USB, charging and BOOT controls must pass')
            if not run['control_evidence'].strip(): raise ValueError('control evidence reference required')
            if run['profile'] == TEST and (run.get('poll_healthy') is not True or run.get('pwr_wake_passed') is not True):
                raise ValueError('test profile requires healthy poll and separate PWR wake control')
            h = run['binary_sha256']
            if not re.fullmatch(r'[0-9a-f]{64}', h) or (run['profile'] in binary and binary[run['profile']] != h):
                raise ValueError('missing or changed profile binary identity')
            binary[run['profile']] = h
            result = audit(path.parent / run['audit_file'], run['attempt_id'], run['profile'])
            if result['raw_sha256'] in seen: raise ValueError('duplicate export')
            seen.add(result['raw_sha256'])
            if run['attempt_id'] in attempts:
                raise ValueError('reused sleep attempt')
            attempts.add(run['attempt_id'])
            wall = (end - start) / 3600
            if abs(wall - result['duration_hours']) > max(0.25, wall * 0.05):
                raise ValueError('wall time and retained sleep duration do not agree')
            result.update({'profile': run['profile'], 'attempt_id': run['attempt_id'],
                           'estimated_percentage_points_per_day': (result['percent_before'] - result['percent_after']) * 24 / result['duration_hours']})
            runs.append(result)
        if abs(runs[0]['duration_hours'] - runs[1]['duration_hours']) > 0.2 * max(x['duration_hours'] for x in runs):
            raise ValueError('paired durations differ by more than 20%')
        if abs(runs[0]['percent_before'] - runs[1]['percent_before']) > 5:
            raise ValueError('paired starting percentages differ by more than five points')
        by_profile = {r['profile']: r for r in runs}
        delta = by_profile[TEST]['estimated_percentage_points_per_day'] - by_profile[BASE]['estimated_percentage_points_per_day']
        output.append({'runs': runs, 'estimated_delta_percentage_points_per_day': delta})
    if binary[BASE] == binary[TEST]: raise ValueError('profile binary hashes must differ')
    deltas = [p['estimated_delta_percentage_points_per_day'] for p in output]
    return {'synthetic': m['synthetic'], 'firmware_sha': m['firmware_sha'], 'pairs': output,
            'estimated_delta_range_percentage_points_per_day': [min(deltas), max(deltas)],
            'estimated_delta_mean_percentage_points_per_day': statistics.mean(deltas),
            'interpretation': 'Gauge estimates, not current. Differences at or below gauge resolution or run variability are inconclusive, not zero cost. Unknown sample age and charging/USB between measured boundaries require operator controls.'}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('path', type=Path, help='campaign manifest, or a single boot JSONL for --pilot')
    p.add_argument('--pilot', choices=['A', 'B'], help='check a short unplugged BOOT wake without estimating drain')
    p.add_argument('--attempt', help='sleep attempt ID for --pilot')
    args = p.parse_args()
    if bool(args.pilot) != bool(args.attempt):
        p.error('--pilot and --attempt are required together')
    try:
        if args.pilot:
            result = audit(args.path, args.attempt, TEST if args.pilot == 'B' else BASE, pilot=True)
            result['pilot_only'] = True
        else:
            result = analyze(args.path)
        print(json.dumps(result, indent=2, allow_nan=False))
    except (ValueError, KeyError, OSError, TypeError, AttributeError) as e:
        print(f'overnight battery comparison: {e}', file=sys.stderr); return 1
    return 0

if __name__ == '__main__': raise SystemExit(main())
