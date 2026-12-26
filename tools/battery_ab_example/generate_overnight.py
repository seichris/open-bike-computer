#!/usr/bin/env python3
"""Generate invented sleep-audit JSONL and an overnight example manifest."""
import json
from pathlib import Path
import sys

out = Path(sys.argv[1]); out.mkdir(parents=True, exist_ok=True)
base = 'WAVESHARE_AMOLED_175_BOOT_ONLY'
test = 'WAVESHARE_AMOLED_175_PWR_WAKE_TEST'
pairs = []
for pair in range(3):
    runs = []
    for n, profile in enumerate(([base, test] if pair % 2 == 0 else [test, base])):
        index = pair * 2 + n
        attempt = f'{index + 1:016X}'
        name = f'SYNTHETIC-audit-{index}.jsonl'
        states = [('wake', 'resume', 'classification=confirmed_deep_sleep;reset_code=8;wake_cause=3;wake_pins=0000000000000001;interval_kind=entry_to_early_boot;interval_valid=1;interval_ms=28800000'),
                  ('retained_request', 'battery', 'present=1;percent=70;voltage_mV=3900;vbus=0;sample_age=unknown;current_mA=unsupported'),
                  ('early_boot', 'battery', f'present=1;percent={69 if profile == test else 70};voltage_mV=3890;vbus=0;sample_age=unknown;current_mA=unsupported')]
        if profile == test:
            states.append(('wake', 'pwr_key',
                           'source=pmu_event_poll;armed=armed;wake_cause=3;coprocessor_timer=1;'
                           'poll_state_read=1;strikes=2;last_reason=1;last_status=0x0080;bus_faults=0'))
        records = [{'source':'firmware', 'category':'power', 'event':'sleep_audit', 'sequence': i,
                    'fields': {'schemaVersion':1, 'bootSequence':index + 1, 'phase': phase, 'domain': domain,
                               'attemptId':attempt, 'state':state, 'available':True}}
                   for i, (phase, domain, state) in enumerate(states)]
        (out / name).write_text(''.join(json.dumps(r) + '\n' for r in records))
        day = index + 1
        runs.append({'profile':profile, 'binary_sha256':('b' if profile == test else 'a') * 64,
                     'start':f'2026-01-{day:02}T00:00:00Z', 'end':f'2026-01-{day:02}T08:00:00Z',
                     'audit_file':name, 'attempt_id':attempt, 'usb_disconnected_throughout':True,
                     'no_charging':True, 'boot_wake_passed':True, 'poll_healthy':True,
                     'pwr_wake_passed':True, 'control_evidence':'SYNTHETIC'})
    pairs.append(runs)
manifest = {'synthetic':True, 'firmware_sha':'0' * 40, 'board':'standard non-GNSS Waveshare AMOLED 1.75',
            'board_id':'SYNTHETIC', 'battery_id':'SYNTHETIC', 'setup_notes':'SYNTHETIC', 'pairs':pairs}
(out / 'overnight-manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
print(out / 'overnight-manifest.json')
