import json
from pathlib import Path
from statistics import median
import sys

for item in sys.argv[1:]:
    take = Path(item)
    records = json.loads((take / "frame-registration.json").read_text())
    stats = json.loads((take / "video-stats.json").read_text())
    filt = [r for r in records if 0 <= r["ride_s"] <= 24.1]
    def peak(data, key):
        best = max(data, key=lambda r: abs(r[key]))
        return dict(time_s=best["ride_s"], value=abs(best[key]), events=best["events"])
    idle = [r for r in filt if 1 < r["ride_s"] < 15 and not r["events"] and r["tracks"] > 80]
    mid = [r for r in filt if 12 <= r["ride_s"] <= 17]
    bend = [r for r in filt if 19 <= r["ride_s"] <= 24.1]
    print(take, json.dumps(dict(
        straight_mid=peak(mid, "scale_pct"),
        bend_rotation=peak(bend, "yaw_deg"),
        bend_scale=peak(bend, "scale_pct"),
        peak_scale=peak(filt, "scale_pct"),
        typical_nonrigid_landmark_shift_px=median(r["local_displacement_p90"] for r in idle),
        native_updates_per_second=stats["native_capture_fps"],
        max_frame_gap_ms=stats["max_native_frame_interval_ms"],
        dropped_frames=stats["missed_flushes_within_clip"],
    ), indent=2))
