#!/usr/bin/env python3
"""Generate explicitly synthetic captures and a runnable manifest in a chosen directory."""
import json
from pathlib import Path
import sys

out = Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=True)
base = 'WAVESHARE_AMOLED_175'
blocks = []
for block in range(3):
    runs = []
    for pos in range(3):
        index = block * 3 + pos
        name = f'synthetic-{index}.csv'
        with (out / name).open('w') as f:
            f.write('time_s,current_mA\n')
            for i in range(10001):
                # Synthetic 1 ms pulse each 100 ms; arbitrary units and drift.
                current = 0.08 + index * 0.001 + (0.4 if pos == 1 and i % 1000 < 10 else 0)
                f.write(f'{i / 10000:.4f},{current:.6f}\n')
        runs.append({'profile': base + ('_PWR_WAKE_TEST' if pos == 1 else '_BOOT_ONLY'),
                     'binary_sha256': ('b' if pos == 1 else 'a') * 64,
                     'midpoint': f'2026-01-01T00:{index:02}:00Z', 'trace': name,
                     'sleep_confirmed': True, 'boot_wake_passed': True,
                     'poll_healthy': True, 'pwr_wake_passed': True,
                     'control_evidence': 'SYNTHETIC: no device or measurement'})
    blocks.append(runs)
manifest = {'synthetic': True, 'board': 'standard non-GNSS Waveshare AMOLED 1.75',
            'board_id': 'SYNTHETIC', 'setup_notes': 'SYNTHETIC',
            'instrument_notes': 'SYNTHETIC', 'firmware_sha': '0' * 40,
            'supply_voltage_v': 4.0, 'window_start_s': 0, 'window_end_s': 1,
            'blocks': blocks}
(out / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
print(out / 'manifest.json')
