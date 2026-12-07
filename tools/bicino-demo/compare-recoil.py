"""Measure backward motion independently of frame scaling and redraw labels."""
import json
from pathlib import Path
import re
import sys

import numpy as np

here = Path(__file__).parent
source = (here / "frame-registration.py").read_text().split("for name in sys.argv[1:]:")[0]
source = source.replace("return dict(scale_pct=", """return dict(
        all_y=float(np.median(raw[:,1])),
        far_y=float(np.median(raw[p[:,1]<155,1])) if np.count_nonzero(p[:,1]<155) >= 12 else None,
        near_y=float(np.median(raw[p[:,1]>195,1])) if np.count_nonzero(p[:,1]>195) >= 12 else None,
        scale_pct=""")
functions = {"__file__": str(here / "frame-registration.py")}
exec(compile(source, str(here / "frame-registration.py"), "exec"), functions)

for name in sys.argv[1:]:
    take = Path(name)
    markers = {}
    log = (take / "device.log").read_text(errors="replace")
    for event in re.finditer(r"^FOLLOW(BAKE|OFFSET) frame=(\d+) t=(\d+)(?: y=(\d+))?", log, re.M):
        markers.setdefault(int(event[3]), {})[event[1]] = (int(event[2]), event[4])
    images = functions["read_images"](take)
    tracks = []
    for old, new in zip(images, images[1:]):
        if not 1 <= new[2] <= 19.3:
            continue
        flow = functions["flow"](old[3], new[3])
        if flow is None or flow["far_y"] is None:
            continue
        events = [tag for time, tag in markers.items() if old[1] < time <= new[1]]
        tracks.append(dict(seq=new[0], seconds=round(new[2], 3), **flow, events=events))
    (take / "recoil-tracks.json").write_text(json.dumps(tracks, indent=2) + "\n")
    compact = [(t["seconds"], round(t["far_y"], 2), t["events"]) for t in sorted(tracks, key=lambda t: t["far_y"])[:12]]
    ordinary = [t for t in tracks if not t["events"] and abs(t["scale_pct"]) < .3]
    video = json.loads((take / "video-stats.json").read_text())
    print(take.name, json.dumps(dict(
        tracked_straight_steps=len(tracks),
        upper_reverse_over_075=sum(t["far_y"] < -.75 for t in tracks),
        median_ordinary_residual_px=float(np.median([t["local_displacement_p90"] for t in ordinary])),
        median_ordinary_upper_y=float(np.median([t["far_y"] for t in ordinary])),
        smallest_upper_y_steps=compact,
        native_fps=video["native_capture_fps"],
        native_max_interval_ms=video["max_native_frame_interval_ms"],
    ), indent=2))
