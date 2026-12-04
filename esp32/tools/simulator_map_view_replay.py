#!/usr/bin/env python3
"""Standalone Detailed Map pan replay on the 1.75-inch emulator.

Loads an ordinary WAVESHARE_AMOLED_175 build into a sibling seichris/esp32sim
checkout, pairs and starts navigation with that checkout's own scenario, goes
to the standalone Map tile and replays single-finger pans. From the panel's
pixels it checks that the picture is held where the finger left it while the
next raster renders, is never put back, and ends on the camera that was asked
for. The rider arrow (overlay) and the road under it (base raster) are tracked
separately: a frame in which they disagree is a frame in which the marker and
the map were placed apart.

Not part of dev-check. It needs the esp32sim checkout (built emulator, ROM and
an SD image with a map at --position), numpy and cryptography:

    python3 esp32/tools/simulator_map_view_replay.py \\
        --sim ../esp32sim \\
        --firmware-dir esp32/.pio/build/WAVESHARE_AMOLED_175 \\
        --sd-image ../esp32sim/.local/bicino/sd/golden-gate-t3.img \\
        --out /tmp/map-view-replay

What it cannot show: the emulator models one touch contact, so the two-finger
pinch is not replayed; an ordinary build cannot delay or fail a render on
request; and frames are the emulator's panel-memory snapshots (about 50 per
emulated second), not exact flush boundaries. A snapshot taken while the panel
is being written is recognised by the arrow's pixel count and left unmeasured.

Everything is written to --out. Nothing is written into either checkout.
"""
import sys
sys.dont_write_bytecode = True

import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import time

import numpy as np

PANEL = 466
ROM_NAME = "esp32s3_rev0_rom.elf"
FILES = ("bootloader.bin", "partitions.bin", "firmware.bin", "firmware.elf")
STATUS_ROWS = 34  # status bar: fixed UI, not map picture
COVERAGE = 63     # spare raster pixels per side (64) less the presenter's 1 px margin


def log(*parts):
    print(*parts, flush=True)


def features(frame):
    """Where the rider arrow (overlay), the road line and the label (base raster) are."""
    pixels = np.frombuffer(frame, dtype="<u2", count=PANEL * PANEL, offset=5).reshape(PANEL, PANEL).astype(np.int32)
    red, green, blue = (pixels >> 11) * 255 // 31, ((pixels >> 5) & 63) * 255 // 63, (pixels & 31) * 255 // 31
    found = {}
    ys, xs = np.nonzero((blue > 200) & (red < 80) & (green > 90) & (green < 190))
    if len(xs) >= 200:
        found["marker"] = {"x": round(float(xs.mean()), 1), "y": round(float(ys.mean()), 1), "n": int(len(xs)),
                           "whole": bool(xs.min() > 0 and xs.max() < PANEL - 1 and ys.min() > 0 and ys.max() < PANEL - 1)}
    white = (red > 200) & (green > 200) & (blue > 200)
    white[:STATUS_ROWS, :] = False
    ys, xs = np.nonzero(white)
    if len(xs) >= 100:
        found["label"] = {"x": round(float(xs.mean()), 1), "y": round(float(ys.mean()), 1), "n": int(len(xs)),
                          "whole": bool(xs.min() > 0 and xs.max() < PANEL - 1
                                        and ys.min() > STATUS_ROWS and ys.max() < PANEL - 1)}
    ys, xs = np.nonzero((red > 200) & (green > 110) & (green < 200) & (blue < 80))
    if len(xs) >= 200 and ys.max() - ys.min() >= 120:
        slope, intercept = np.polyfit(ys, xs, 1)
        found["line"] = {"a": round(float(intercept), 2), "b": round(float(slope), 4), "n": int(len(xs))}
    return found


def point_shift(base, now, key, whole_count=None):
    """Shift of one feature. A snapshot taken while the panel was being written shows the
    feature partly in its old and partly in its new place; its pixel count gives that away."""
    a, b = base.get(key), now.get(key)
    if not a or not b or not a["whole"] or not b["whole"]:
        return None
    if whole_count is not None and b["n"] != whole_count and b["n"] != a["n"]:
        return None
    if abs(a["n"] - b["n"]) > 0.06 * a["n"]:
        return None
    return [round(b["x"] - a["x"], 1), round(b["y"] - a["y"], 1)]


def near(a, b, tolerance):
    return a is not None and abs(a[0] - b[0]) <= tolerance and abs(a[1] - b[1]) <= tolerance


class Session:
    def __init__(self, out, port, child, websocket):
        self.out, self.port, self.child = out, port, child
        self.ws = websocket(port, timeout=30)
        self.guest_time = 0.0
        self.display_frames = 0
        self.frames = []  # (index, guest_time, display_frames, bytes)
        self.last_hash = None
        self.latest = None
        self.recording = False
        self.serial_offset = 0
        self.down_index = None

    def close(self):
        self.ws.close()

    def serial(self):
        return (self.out / "serial.log").read_text(errors="replace")

    def new_serial(self):
        text = self.serial()
        fresh = text[self.serial_offset:]
        self.serial_offset = len(text)
        return fresh

    def receive(self):
        if self.child.poll() is not None:
            raise EOFError("emulator exited")
        kind, data = self.ws.receive()
        if kind == 1:
            message = json.loads(data)
            if message.get("t") == "stat":
                self.guest_time = message["time"]
                self.display_frames = message.get("frames", 0)
            return "text", message
        if data[:1] == b"\1" and len(data) == 5 + PANEL * PANEL * 2:
            digest = hashlib.blake2b(data, digest_size=12).digest()
            if digest != self.last_hash:
                self.last_hash = digest
                self.latest = data
                if self.recording:
                    self.frames.append((len(self.frames), self.guest_time, self.display_frames, data))
            return "frame", data
        return "binary", data

    def advance(self, seconds, wall_limit=None):
        """Pump the socket until the guest clock has moved by `seconds`."""
        start = None
        deadline = time.monotonic() + (wall_limit or (60 + 20 * seconds))
        while time.monotonic() < deadline:
            kind, _ = self.receive()
            if kind == "text":
                if start is None:
                    start = self.guest_time
                elif self.guest_time - start >= seconds:
                    return
        raise TimeoutError("guest clock did not advance")

    def wait_serial(self, pattern, seconds=60):
        offset = len(self.serial())
        start = self.guest_time
        deadline = time.monotonic() + 60 + 20 * seconds
        while time.monotonic() < deadline:
            found = re.search(pattern, self.serial()[offset:])
            if found:
                return found
            self.receive()
            if start and self.guest_time - start > seconds:
                return None
        return None

    def touch(self, x, y, down):
        self.ws.send({"t": "touch", "x": int(x), "y": int(y), "down": 1 if down else 0})

    def boot_press(self):
        self.ws.send({"t": "btn", "pin": 0, "v": 1})
        self.advance(0.15)
        self.ws.send({"t": "btn", "pin": 0, "v": 0})

    def status(self, seconds=8):
        """The next SYS status line (one every five guest seconds)."""
        found = self.wait_serial(
            r"SYS: [^\n]*screen=(\w+) tile=(\w+)[^\n]*"
            r"mapFlags\[pos=(\d) redraw=(\d) follow=(\d) vector=(\d) zoom=(\d+)\][^\n]*\n", seconds)
        if not found:
            return None
        return {"screen": found[1], "tile": found[2], "pos": int(found[3]), "redraw": int(found[4]),
                "follow": int(found[5]), "vector": int(found[6]), "zoom": int(found[7]), "line": found[0].strip()}

    def settle(self, quiet=1.5, limit=40):
        """Wait until the panel has not changed for `quiet` guest seconds."""
        start = self.guest_time
        last_change = self.guest_time
        seen = self.last_hash
        deadline = time.monotonic() + 60 + 20 * limit
        while time.monotonic() < deadline:
            self.receive()
            if self.last_hash != seen:
                seen = self.last_hash
                last_change = self.guest_time
            if self.guest_time - last_change >= quiet:
                return True
            if self.guest_time - start > limit:
                return False
        return False

    def drag(self, start, steps, step_wall=0.06, hold=0.25, lead=0.12, press=True):
        x, y = start
        if press:
            self.touch(x, y, True)
            self.down_index = len(self.frames) - 1
            if lead:
                self.advance(lead)
        for dx, dy in steps:
            x += dx
            y += dy
            self.touch(x, y, True)
            pause = time.monotonic() + step_wall
            while time.monotonic() < pause:
                self.receive()
        self.advance(hold)
        held_index = len(self.frames) - 1
        release_time = self.guest_time
        self.touch(x, y, False)
        return (x - start[0], y - start[1]), held_index, release_time


def analyse(name, frames, held_index, release_time, drag, out, expect, write_png):
    """Measure every recorded frame against the phase's first one and keep the frames."""
    seen = [features(frame[3]) for frame in frames]
    counts = [here["marker"]["n"] for here in seen if "marker" in here and here["marker"]["whole"]]
    whole_count = max(set(counts), key=counts.count) if counts else None
    rows = []
    for (index, guest, flushes, _), here in zip(frames, seen):
        row = {"frame": index, "t": round(guest, 2), "flushes": flushes, "after_release": index > held_index,
               "marker": point_shift(seen[0], here, "marker", whole_count),
               "label": point_shift(seen[0], here, "label"), "line": None}
        if "line" in seen[0] and "line" in here:
            row["line"] = round(here["line"]["a"] - seen[0]["line"]["a"], 2)
            if row["marker"]:
                # A picture moved by (dx, dy) moves the line x = a + b*y by dx - b*dy.
                row["line_vs_marker"] = round(
                    row["line"] - (row["marker"][0] - seen[0]["line"]["b"] * row["marker"][1]), 2)
        row["shown"] = row["marker"]
        rows.append(row)
    held = next((row for row in rows if row["frame"] == held_index), rows[-1])
    directory = out / name
    directory.mkdir(parents=True, exist_ok=True)
    for index, guest, _, data in frames:
        write_png(directory / f"frame-{index:04d}-t{guest:.2f}.png", data)
    return {"name": name, "drag_px": list(drag), "release_guest_s": round(release_time, 2),
            "frames": len(frames), "held": held, "final": rows[-1],
            "frames_after_release": sum(1 for row in rows if row["after_release"]),
            "expect": expect, "baseline_features": seen[0], "marker_pixels": whole_count, "rows": rows}


def judge(result, expect, first_release_index, down_index):
    rows = result["rows"]
    checks = {}
    held, final = result["held"]["shown"], result["final"]["shown"]
    after = [row for row in rows if row["after_release"]]
    tolerance = expect.get("tolerance", 3)
    if "held" in expect:
        checks["held_where_expected"] = near(held, expect["held"], tolerance)
    if "final" in expect:
        checks["final_at_requested_centre"] = near(final, expect["final"], tolerance)
    if expect.get("steady"):
        checks["picture_did_not_move_after_release"] = held is not None and all(
            near(row["shown"], held, 1) for row in after if row["shown"] is not None)
    goal = expect.get("final") or final
    if held is not None and goal is not None:
        limit = float(np.hypot(held[0] - goal[0], held[1] - goal[1])) + 2.0
        checks["never_moved_back_toward_start"] = all(
            float(np.hypot(row["shown"][0] - goal[0], row["shown"][1] - goal[1])) <= limit
            for row in after if row["shown"] is not None)
    residuals = [abs(row["line_vs_marker"]) for row in rows if row.get("line_vs_marker") is not None]
    checks["marker_and_road_moved_together"] = bool(residuals) and max(residuals) <= 2.0
    result["line_vs_marker_max_px"] = max(residuals) if residuals else None
    result["frames_unmeasured"] = sum(1 for row in rows if row["shown"] is None)
    if first_release_index is not None:
        result["shown_at_first_release"] = next(
            (row["shown"] for row in rows if row["frame"] == first_release_index), None)
        if "first_held" in expect:
            checks["first_pan_held_where_expected"] = near(
                result["shown_at_first_release"], expect["first_held"], tolerance)
    if expect.get("forward"):
        # From the (first) release on, every measured frame moves on toward where the
        # picture ends up: nothing snaps back and nothing overshoots and returns.
        begin = first_release_index if first_release_index is not None else result["held"]["frame"]
        sequence = [row["shown"] for row in rows if row["frame"] >= begin and row["shown"] is not None]
        steps = [(b[0] - a[0], b[1] - a[1]) for a, b in zip(sequence, sequence[1:])]
        result["largest_step_px"] = round(max((float(np.hypot(*step)) for step in steps), default=0.0), 1)
        if sequence:
            heading = (sequence[-1][0] - sequence[0][0], sequence[-1][1] - sequence[0][1])
            checks["moved_only_forward"] = all(
                (step[axis] * (1 if heading[axis] >= 0 else -1)) >= -1.5 for step in steps for axis in (0, 1))
    result["first_release_frame"] = first_release_index
    result["second_touch_frame"] = down_index
    result["checks"] = checks
    return checks


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sim", type=Path, required=True, help="sibling esp32sim checkout (only read)")
    parser.add_argument("--firmware-dir", type=Path, required=True,
                        help="PlatformIO build directory of an ordinary WAVESHARE_AMOLED_175 build")
    parser.add_argument("--sd-image", type=Path, required=True, help="SD image with a map at --position")
    parser.add_argument("--position", default="37.8199,-122.4783")
    parser.add_argument("--port", type=int, default=17561)
    parser.add_argument("--out", type=Path, required=True, help="new directory for every artifact")
    args = parser.parse_args()

    sim = args.sim.resolve()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=False)
    sys.path.insert(0, str(sim / "tools"))
    import bicino as capture
    import bicino_ble
    import bicino_live
    import bicino_scenario

    source = args.firmware_dir.resolve()
    firmware = out / "firmware"
    firmware.mkdir()
    extras = capture.flash_extras(source)
    paths = {name: source / name for name in FILES} | {name: path for name, (path, _) in extras.items()}
    hashes = {}
    for name, path in paths.items():
        if subprocess.run(["/bin/cp", "-c", str(path), str(firmware / name)], capture_output=True).returncode:
            shutil.copyfile(path, firmware / name)
        hashes[name] = capture.sha(firmware / name)
    rom = sim / ".local" / "roms" / ROM_NAME
    emulator = sim / "target" / "release" / "esp32sim"

    class StorageArgs:
        sd_image = args.sd_image
        full_storage_probe = False
    storage = capture.storage_for(StorageArgs)

    command = [str(emulator), "--board", "waveshare-amoled175", "--boot", "rom", "--rom", str(rom),
               "--flash-mb", "16", "--psram-mb", "8",
               "--bootloader", str(firmware / "bootloader.bin"), "--ptable", str(firmware / "partitions.bin"),
               "--app", str(firmware / "firmware.bin"), "--elf", str(firmware / "firmware.elf"), "--ble",
               "--console", "usb", "--no-dump",
               "--tft-png", str(out / "screen.png"), "--gram-png", str(out / "native-gram.png")]
    for name, (_, offset) in extras.items():
        command += ["--flash-at", f"{offset}={firmware / name}"]
    command += ["--sd", storage["image"], "--debug", "sdmmc", "--web", str(args.port), "--web-dir", str(sim / "web")]
    (out / "command.json").write_text(json.dumps(command, indent=1) + "\n")
    manifest = {"firmware": {"source_directory": str(source), "sha256": hashes,
                             "source_git_commit": capture.git("rev-parse", "HEAD", directory=source),
                             "source_git_dirty": bool(capture.git("status", "--porcelain", directory=source))},
                "emulator_commit": capture.git("rev-parse", "HEAD", directory=sim),
                "emulator_binary_sha256": capture.sha(emulator),
                "storage": storage, "limitations": [capture.STORAGE["sd-card"]] + capture.LIMITATIONS[1:]}
    (out / "manifest.json").write_text(json.dumps(manifest, indent=1) + "\n")

    report = {"schema": 2, "out": str(out), "checks": {}, "phases": []}
    serial_file = (out / "serial.log").open("wb")
    emulator_file = (out / "emulator.log").open("wb")
    child = subprocess.Popen(command, cwd=out, stdout=serial_file, stderr=emulator_file)
    session = None
    try:
        # Boot readiness, as the harness's own start does.
        deadline = time.monotonic() + 180
        while time.monotonic() < deadline:
            if child.poll() is not None:
                raise ValueError(f"emulator exited with {child.returncode}; see {out / 'emulator.log'}")
            boot = (out / "serial.log").read_text(errors="replace")
            if re.search(r"BOOT_STAGE .*event=ready .*name=ready", boot) and "BLE: Server started, advertising" in boot:
                break
            time.sleep(0.2)
        else:
            raise TimeoutError("boot did not reach ready")
        boot = (out / "serial.log").read_text(errors="replace")
        meta = re.search(r"^BOOT_META .*$", boot, re.MULTILINE)
        report["boot_metadata"] = meta[0] if meta else None
        report["checks"]["correct_target"] = bool(re.search(r"BOOT_META .*target=WAVESHARE_AMOLED_175(?: |$)", boot))
        log("booted:", report["boot_metadata"])

        # The harness's own pairing/navigation replay, pointed at this emulator.
        state = {"schema": 1, "id": out.name, "pid": os.getpid(), "output": str(out), "port": args.port,
                 "url": f"http://127.0.0.1:{args.port}/", "started_at": time.time(), "emulator_pid": child.pid}
        bicino_ble.session = lambda: state
        bicino_ble.is_running = lambda _state: child.poll() is None
        bicino_live.session = lambda: state
        argv = sys.argv
        sys.argv = ["bicino_scenario.py", "--position", args.position]
        try:
            scenario_code = bicino_scenario.main()
        finally:
            sys.argv = argv
        scenario = json.loads((out / "scenario-result.json").read_text())
        report["scenario"] = {"passed": scenario["passed"], "checks": scenario["checks"]}
        report["checks"]["pairing_and_navigation_replay"] = scenario_code == 0 and scenario["passed"]
        if not report["checks"]["pairing_and_navigation_replay"]:
            raise ValueError("pairing/navigation replay failed")

        session = Session(out, args.port, child, bicino_live.WebSocket)
        session.advance(0.5)

        # Reach the standalone map tile with the BOOT button.
        tiles = []
        current = session.status(12)
        for _ in range(12):
            if current is None:
                break
            tiles.append(current["tile"])
            log("tile:", current["tile"], "zoom", current["zoom"], "follow", current["follow"])
            if current["tile"] == "MAP" and current["screen"] == "main":
                break
            session.boot_press()
            session.advance(0.6)
            current = session.status(12)
        report["tile_cycle"] = tiles
        report["checks"]["standalone_map_tile_reached"] = bool(current and current["tile"] == "MAP")
        if not report["checks"]["standalone_map_tile_reached"]:
            raise ValueError(f"MAP tile not reached: {tiles}")
        session.settle(quiet=2.0, limit=40)
        report["status_before"] = session.status(12)
        log("before:", report["status_before"])

        def phase(name, start, steps, record=6.0, second=None, expect=None):
            session.settle(quiet=1.5, limit=30)
            session.recording = True
            first = len(session.frames)
            session.frames.append((first, session.guest_time, session.display_frames, session.latest))
            session.new_serial()
            drag, held_index, release_time = session.drag(start, steps)
            first_release_index, down_index = None, None
            extra = {}
            if second:
                first_release_index = held_index
                if second.get("when") == "resting":
                    # Rest a finger on the panel first (under the 14 px drag threshold, well
                    # short of the 1.8 s long press). A finger on the map holds the render
                    # request back, so the first target is still awaited when it moves.
                    session.advance(0.10)
                    session.touch(*second["start"], True)
                    session.down_index = len(session.frames) - 1
                    count, waited = len(session.frames), session.guest_time
                    while len(session.frames) == count and session.guest_time - waited < 1.0:
                        session.receive()
                    extra["panel_changes_under_resting_finger"] = len(session.frames) - count
                    drag2, held_index, release_time = session.drag(
                        second["start"], second["steps"], step_wall=0.15, press=False)
                else:
                    # A new gesture while the first target is still being waited for.
                    session.advance(second.get("after", 0.05))
                    drag2, held_index, release_time = session.drag(second["start"], second["steps"])
                down_index = session.down_index
                drag = (drag[0] + drag2[0], drag[1] + drag2[1])
            session.advance(record)
            session.settle(quiet=1.5, limit=20)
            session.recording = False
            result = analyse(name, session.frames[first:], held_index, release_time, drag, out, expect or {},
                             bicino_live.write_png)
            result.update(extra)
            checks = judge(result, expect or {}, first_release_index, down_index)
            result["status_after"] = session.status(12)
            result["serial"] = [line for line in session.new_serial().splitlines()
                                if re.search(r"Map view|assert|panic|Guru|MAPIO: view|\]\[W\]", line)]
            (out / name / "analysis.json").write_text(json.dumps(result, indent=1) + "\n")
            report["phases"].append({key: value for key, value in result.items() if key != "rows"})
            for key, value in checks.items():
                report["checks"][f"{name}: {key}"] = bool(value)
            log(name, "drag", result["drag_px"], "held", result["held"]["shown"], "final", result["final"]["shown"],
                "frames after release", result["frames_after_release"], "checks", checks)
            for row in result["rows"]:
                log("   f%-4d t=%-7.2f shown=%s label=%s line=%s vs_marker=%s %s" % (
                    row["frame"], row["t"], row["shown"], row["label"], row["line"], row.get("line_vs_marker"),
                    "AFTER" if row["after_release"] else ""))
            return result

        # 1. A pan inside the raster's spare pixels: the held picture must stay where the
        #    finger left it while the new centre renders, and must not move when it arrives.
        phase("pan-inside-coverage", (233, 250), [(-8, -4)] * 6,
              expect={"held": [-48, -24], "final": [-48, -24], "steady": True})
        # 2. A pan well past the raster's edge: the preview stops at the covered region, the
        #    full drag is what gets requested, and the handoff only ever moves onward.
        phase("pan-beyond-coverage", (150, 330), [(17, -13)] * 10, record=8.0,
              expect={"held": [COVERAGE, -COVERAGE], "final": [170, -130], "forward": True})
        # 3. A second pan begun while the first target is still awaited.
        phase("pan-interrupted", (300, 250), [(-10, 0)] * 5,
              second={"start": (233, 200), "steps": [(0, 9)] * 5, "after": 0.05},
              expect={"first_held": [-50, 0], "held": [-50, 45], "final": [-50, 45], "steady": True,
                      "forward": True})
        # 4. Probe: the raster the interrupted pan asked for must be the one on screen now.
        #    On the earlier raster this drag would stop 13 px left and 18 px down.
        phase("probe-after-interrupted", (280, 200), [(-8, 8)] * 5,
              expect={"held": [-40, 40], "final": [-40, 40], "steady": True})
        # 5 and 6. A second pan begun while the picture is stopped at the raster's edge and its
        #    first target is still awaited. The preview has no pixels to move onto, the camera
        #    asked for is the picture on screen plus the new drag, and its raster eases in.
        phase("second-pan-at-the-edge-a", (330, 150), [(-11, 9)] * 10, record=8.0,
              second={"start": (300, 300), "steps": [(-16, 0), (-8, 0), (-8, 0)], "when": "resting"},
              expect={"first_held": [-COVERAGE, COVERAGE], "held": [-COVERAGE, COVERAGE],
                      "final": [-COVERAGE - 32, COVERAGE], "forward": True})
        phase("second-pan-at-the-edge-b", (120, 330), [(11, -9)] * 10, record=8.0,
              second={"start": (200, 200), "steps": [(16, 0), (8, 0), (8, 0)], "when": "resting"},
              expect={"first_held": [COVERAGE, -COVERAGE], "held": [COVERAGE, -COVERAGE],
                      "final": [COVERAGE + 32, -COVERAGE], "forward": True})

        serial = (out / "serial.log").read_text(errors="replace")
        report["checks"]["no_guest_panic"] = not re.search(
            r"assert failed:|Guru Meditation|panic'ed|abort\(\) was called|Stack smashing|event=safe_mode", serial)
        report["checks"]["single_boot"] = serial.count("BOOT_META ") == 1
        report["checks"]["no_view_exhaustion_warning"] = "Map view still waiting" not in serial
        report["status_after"] = session.status(12)
        report["passed_checks"] = all(report["checks"].values())
    except Exception as error:  # noqa: BLE001 - the report must say what stopped the replay
        report["error"] = f"{type(error).__name__}: {error}"
        log("replay stopped:", report["error"])
    finally:
        if session is not None:
            if session.latest:
                with contextlib.suppress(Exception):
                    bicino_live.write_png(out / "final-screen.png", session.latest)
            session.close()
        child.terminate()
        try:
            child.wait(timeout=6)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()
        serial_file.close()
        emulator_file.close()
        (out / "replay-result.json").write_text(json.dumps(report, indent=1) + "\n")
        log("result:", out / "replay-result.json")
        for key, value in report["checks"].items():
            log("  ", "PASS" if value else "FAIL", key)
    return 0 if report.get("passed_checks") and "error" not in report else 1


if __name__ == "__main__":
    sys.exit(main())
