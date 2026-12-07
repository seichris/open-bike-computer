"""Measure adjacent panel frames using moving landmarks at known screen positions."""
import importlib.util
import json
from pathlib import Path
import re
import sys

import cv2
import numpy as np

spec = importlib.util.spec_from_file_location("encoder", Path(__file__).with_name("encode-panel.py"))
encoder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(encoder)

cv2.setNumThreads(1)

N = 466
x, y = np.meshgrid(np.arange(N), np.arange(N))
# Exclude the navigation banner and rider marker, and avoid the viewport edge.
mask = (((x - 232.5)**2 + (y - 232.5)**2 < 202**2) &
        (y < 318) & ((x - 232.5)**2 + (y - 236)**2 > 60**2)).astype("uint8")

def read_images(take):
    start, end = encoder.ride_times(take / "progress.txt")
    offset = min(json.loads((take / "clock.json").read_text()))
    stored = {}
    images = []
    for _, order, shown, base, payload in encoder.packets(take / "panel.bcv"):
        decoded = encoder.decode(payload, stored.get(base))
        stored[order] = decoded
        if start - offset - 600 <= shown <= end - offset:
            rgb = np.frombuffer(decoded, dtype="<u2").reshape(N, N)
            gray = cv2.cvtColor(rgb.view("uint8").reshape(N, N, 2), cv2.COLOR_BGR5652GRAY)
            images.append((order, shown, (shown + offset - start) / 1000,
                           np.ascontiguousarray(np.rot90(gray))))
    return images

def flow(prev, curr):
    if np.array_equal(prev, curr):
        return None
    started = cv2.goodFeaturesToTrack(prev, maxCorners=200, qualityLevel=.015,
                                      minDistance=12, mask=mask, blockSize=5)
    settings = dict(winSize=(19, 19), maxLevel=2)
    tracked, ok, err = cv2.calcOpticalFlowPyrLK(prev, curr, started, None, **settings)
    returned, back, _ = cv2.calcOpticalFlowPyrLK(curr, prev, tracked, None, **settings)
    delta = np.linalg.norm(started - returned, axis=2).ravel()
    valid = (ok.ravel() == 1) & (back.ravel() == 1) & (delta < .8) & (err.ravel() < 22)
    p, q = np.squeeze(started[valid], axis=1), np.squeeze(tracked[valid], axis=1)
    if len(p) < 20:
        return None
    weights = np.ones(len(p), dtype=np.float64)
    # Robust fit. Retain both the radial scale (zoom-like) and yaw terms,
    # plus raw local displacement after removing the common translation.
    raw = q - p
    center = np.array([232.5, 236])
    xx, yy = (p - center).T
    design = np.vstack((np.array([xx, -yy, np.ones_like(xx), np.zeros_like(xx)]).T,
                        np.array([yy, xx, np.zeros_like(xx), np.ones_like(xx)]).T))
    values = np.concatenate((raw[:, 0], raw[:, 1]))
    for _ in range(6):
        w = np.sqrt(np.tile(weights, 2))
        fit = np.linalg.lstsq(design * w[:, None], values * w, rcond=None)[0]
        residual = (design @ fit - values).reshape(2, -1)
        residual = np.linalg.norm(residual, axis=0)
        weights = 1 / np.maximum(1, residual / 2)
    deformed = np.linalg.norm(raw - np.median(raw, axis=0), axis=1)
    magnification = 100 * (np.linalg.norm([1 + fit[0], fit[1]]) - 1)
    yaw = np.rad2deg(np.arctan2(fit[1], 1 + fit[0]))
    return dict(scale_pct=round(float(magnification), 3), yaw_deg=round(float(yaw), 3),
                local_displacement_p90=round(float(np.quantile(deformed, .9)), 3),
                local_fit_residual_p90=round(float(np.quantile(residual, .9)), 3),
                tracks=len(p))

for name in sys.argv[1:]:
    take = Path(name)
    img = read_images(take)
    joins = {}
    with (take / "device.log").open(errors="replace") as f:
        for row in f:
            if m := re.match(r"^FOLLOW(JOIN|BAKE) frame=(\d+) t=(\d+)", row):
                joins.setdefault((int(m[2]), int(m[3])), []).append(m[1])
    report = []
    for a, b in zip(img, img[1:]):
        score = flow(a[3], b[3])
        if score is None or b[2] < 0:
            continue
        events = [(seq, "+".join(name)) for (seq, ms), name in joins.items() if a[1] < ms <= b[1]]
        report.append(dict(order=b[0], shown_ms=b[1], ride_s=round(b[2], 3), events=events, **score))
    (take / "frame-registration.json").write_text(json.dumps(report, indent=2) + "\n")
    print(take)
    for d in sorted(report, key=lambda d: abs(d["scale_pct"]), reverse=True)[:15]:
        print(d)
