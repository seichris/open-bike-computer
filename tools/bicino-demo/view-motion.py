from pathlib import Path
import importlib.util
import json
import statistics
import sys

import numpy as np

spec = importlib.util.spec_from_file_location("encoder", Path(__file__).with_name("encode-panel.py"))
encoder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(encoder)


def measure(take):
    start, end = encoder.ride_times(take / "progress.txt")
    offset = min(json.loads((take / "clock.json").read_text()))
    frames = {}
    map_changes = []
    marker_samples = []
    previous = None
    for _, seq, shown, base, payload in encoder.packets(take / "panel.bcv"):
        decoded = encoder.decode(payload, frames.get(base))
        frames[seq] = decoded
        if not start - offset <= shown <= end - offset:
            continue
        view = np.rot90(np.frombuffer(decoded, dtype="<u2").reshape(466, 466))
        background = np.concatenate((view[45:195,55:168], view[50:200,303:416]), axis=1)
        if previous is not None and not np.array_equal(previous, background):
            map_changes.append(shown)
        previous = background
        # The arrow's two tails are solid route blue. The line itself is thin
        # and doesn't extend below them in this specific straight replay.
        mask = view[230:308, 165:307] == 0x045f
        yy, xx = np.nonzero(mask)
        if yy.size:
            last_row = yy.max()
            tails = xx[yy >= last_row - 6]
            if int(tails.max()) - int(tails.min()) > 30:
                marker_samples.append((int(tails.max()+tails.min()) / 2 + 165, int(last_row) + 230))
    main_frames = [time for time in map_changes if 0 < time + offset - start < end - start]
    longest = max(((b-a, a, b) for a,b in zip(main_frames,main_frames[1:])), default=None)
    return dict(
        longest_hold_start_s=(longest[1]+offset-start)/1000 if longest else None,
        longest_hold_end_s=(longest[2]+offset-start)/1000 if longest else None,
        map_patch_changes=len(main_frames),
        map_patch_updates_per_second=len(main_frames) / ((end - start) / 1000),
        longest_map_patch_hold_ms=max((b-a for a,b in zip(main_frames,main_frames[1:])),default=None),
        number_of_marker_measurements=len(marker_samples),
        marker_tails_x_range=[min(s[0] for s in marker_samples),max(s[0] for s in marker_samples)] if marker_samples else None,
        marker_tails_y_range=[min(s[1] for s in marker_samples),max(s[1] for s in marker_samples)] if marker_samples else None,
    )


for argument in sys.argv[1:]:
    print(argument, json.dumps(measure(Path(argument)),indent=2))
