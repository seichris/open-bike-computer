#!/usr/bin/env python3
"""Render the device's screens on the host and compare them with the baseline.

Builds the firmware's own screen files against the pinned LVGL source, the
production esp32/lib/lvgl/lv_conf.h and the firmware's generated fonts, once
per panel (466 x 466 round for the 1.75 and its GNSS variant, 410 x 502 for
the 2.06, 480 x 800 for the e-paper), and renders every screen in a list of
states (esp32/tools/device_screen_render/scenes_*.cpp). Screen files that
reach for Arduino, BLE, GPS or storage are compiled from a mirror of
esp32/lib in which a few headers are replaced by host stand-ins
(device_screen_render/shadow/); the screen code itself is the production file.

Every frame gets four checks:

- outside-circle: on the round panel, no lit pixel outside the 466 px circle;
- overflow: no label whose text is larger than the label (a word wider than a
  wrapping label, text taller than a fixed-height label, a one-line label cut
  with dots, text cut off by the label's parent);
- overlap: no two labels whose drawn text overlaps (their text boxes meet
  where the frame is not plain background);
- hidden: no shown label that its parents or the panel clip away entirely
  (a label hidden on purpose with LV_OBJ_FLAG_HIDDEN is not reported).

A self-check frame (render-self-check) with labels pushed out of view must be
flagged on every run, so the checks cannot silently stop seeing them.

Violations in today's English are recorded with a reason in
esp32/i18n/renders/known-violations.json; any other violation fails, and so
does a recorded one that no longer happens. The SHA-256 of every frame's
pixels is compared with esp32/i18n/renders/baseline.json, so a font or
layout change shows exactly which frames change. ``--update`` rewrites the
baseline after an intended change; ``--sheets DIR`` writes each frame as a
PNG and one contact sheet per panel (needs Pillow).
"""
from __future__ import annotations

import argparse
import collections
import hashlib
import json
import math
import os
import shutil
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

ESP32_ROOT = Path(__file__).resolve().parents[1]
ROOT = ESP32_ROOT.parent
HARNESS = ESP32_ROOT / "tools/device_screen_render"
RENDERS = ESP32_ROOT / "i18n/renders"
KNOWN_VIOLATIONS = RENDERS / "known-violations.json"
sys.path.insert(0, str(ESP32_ROOT / "tools"))
sys.path.insert(0, str(ROOT / "tools"))
import generate_montserrat_fonts as montserrat  # noqa: E402
from generate_ride_stats_preview import LVGL_COMMIT, lvgl_source_digest  # noqa: E402

LANGUAGES = json.loads((ESP32_ROOT / "i18n/device-strings.json").read_text())["languages"]


def languages(panel: str) -> list[str]:
    return [lang for lang in LANGUAGES if panel != "epaper480x800" or not lang.startswith("zh-")]


# Panel name -> board macro, size, round glass.
PANELS = {
    "round466": ("WAVESHARE_AMOLED_175", 466, 466, True),
    "rect410x502": ("WAVESHARE_AMOLED_206", 410, 502, False),
    "epaper480x800": ("WAVESHARE_EPAPER_397", 480, 800, False),
}

# Firmware sources each panel's renderer compiles, relative to esp32/.
# Fonts and images are added below.
COMMON_SOURCES = (
    "lib/gui/src/rideGaugeScr.cpp",
    "lib/gui/src/clockFaceScr.cpp",
    "lib/gui/src/musicScr.cpp",
    "lib/gui/src/navScr.cpp",
    "lib/gui/src/mapGuidanceOverlay.cpp",
    "lib/gui/src/destinationPicker.cpp",
    "lib/gui/src/waitingScr.cpp",
    "lib/gui/src/preConnectionIcons.cpp",
    "lib/gui/src/rideTelemetryScr.cpp",
    "lib/gui/src/rideStatsAmoled.cpp",
    "lib/gui/src/rideStatsEpaper.cpp",
    "lib/gui/src/bikeIcon.cpp",
    "lib/gui/src/epaper_ui.cpp",
    "lib/gui/src/elevationScr.cpp",
    "lib/gui/src/batteryStatusScr.cpp",
    "lib/social_riders/social_riders_view.cpp",
    "lib/images/src/navup.c",
    "lib/images/src/bicino_app_qr.c",
    "lib/images/src/bicino_logo.c",
)
HARNESS_SOURCES = (
    "tools/device_screen_render/render_core.cpp",
    "tools/device_screen_render/runtime_stubs.cpp",
    "tools/device_screen_render/scenes_simple.cpp",
    "tools/device_screen_render/scenes_navigation.cpp",
    "tools/device_screen_render/scenes_waiting.cpp",
    "tools/device_screen_render/scenes_ride_stats.cpp",
    "tools/device_screen_render/scenes_epaper.cpp",
    "tools/device_screen_render/scenes_elevation.cpp",
    "tools/device_screen_render/scenes_misc.cpp",
    "tools/device_screen_render/scenes_self_check.cpp",
)
# Project include and library folders the firmware's build puts on the include
# path (PlatformIO's include/ and library finder), relative to esp32/. The
# harness's include/ stays first so its host stand-ins (such as hal.hpp) take
# precedence. lib/maps/src is left out on purpose: its maps.hpp is replaced by
# the harness's include/maps.hpp.
INCLUDE_FOLDERS = (
    "tools/device_screen_render/include",
    "include",
    "lib/gui/src",
    "lib/images/src",
    "lib/ble_navigation",
    "lib/gps",
    "lib/battery",
    "lib/epaper_display",
    "lib/social_riders",
)
# Screens and states the host cannot render yet, with how they are covered.
# Also listed in docs/device-strings.md ("Screens the render check does not
# draw"); keep the two in step.
NOT_RENDERED: list[dict] = [
    {
        "screen": "map",
        "states": "map tiles, route geometry, rider arrow, POI and street labels",
        "reason": "drawn by lib/maps (tile reader, canvas renderer, SD card and "
                  "PSRAM caches), not by LVGL widgets; the host has no map file "
                  "system. The map-navigation and friends frames draw their "
                  "overlays over a black map.",
        "coveredBy": "esp32sim with a preloaded virtual microSD image, and the "
                     "per-board map check",
    },
    {
        "screen": "main screen composition",
        "states": "tile order, swipes, the tile indicator, screen transitions, "
                  "the notification bar (notifyBar.cpp)",
        "reason": "mainScr.cpp needs the whole runtime (tasks, map scheduler, "
                  "BLE callbacks, Wi-Fi); the scenes call the same screen "
                  "builders on a full-panel tile instead. The notification bar "
                  "reads Wi-Fi, SD and GNSS status.",
        "coveredBy": "esp32sim boot and navigation runs, and the per-board check",
    },
    {
        "screen": "world-radio",
        "states": "all",
        "reason": "developer image only (English only, not localized); it needs "
                  "the globe renderer and the radio runtime",
        "coveredBy": "esp32sim and the developer-image board check",
    },
    {
        "screen": "boot, firmware update, map transfer and power-off panels",
        "states": "except map activation progress and the deferred shutdown notice",
        "reason": "drawn from src/main.cpp and the update/transfer owners, which "
                  "depend on the boot sequence, OTA and the Wi-Fi server",
        "coveredBy": "esp32sim boot runs and the per-board update and map "
                     "transfer checks",
    },
    {
        "screen": "all (e-paper)",
        "states": "the panel's 1-bit image",
        "reason": "frames are LVGL's RGB565 output after epaper_ui's black-on-"
                  "white pass; the driver's threshold to 1 bit and partial "
                  "refresh (lib/epaper_display) are not applied",
        "coveredBy": "the e-paper board check",
    },
    {
        "screen": "all (1.75 GNSS variant)",
        "states": "all",
        "reason": "same 466 x 466 panel and screen code as the 1.75; the "
                  "round466 frames stand for it",
        "coveredBy": "round466 frames",
    },
]

# A pixel is lit when any channel is above this (out of 255).
LIT_THRESHOLD = 0

HEAP_CAPS_STUB = """#pragma once
#include <stdint.h>
#include <stdlib.h>
#define MALLOC_CAP_SPIRAM 1
#define MALLOC_CAP_8BIT 2
#define MALLOC_CAP_INTERNAL 4
#define MALLOC_CAP_DEFAULT 8
static inline void *heap_caps_malloc(size_t size, unsigned caps) { (void)caps; return malloc(size); }
static inline void *heap_caps_calloc(size_t count, size_t size, unsigned caps) { (void)caps; return calloc(count, size); }
static inline void heap_caps_free(void *memory) { free(memory); }
static inline void *heap_caps_aligned_alloc(size_t alignment, size_t size, unsigned caps) {
    (void)caps; (void)alignment;
    return malloc(size);
}
"""


def mirror(destination: Path) -> None:
    """esp32/include, esp32/lib and the harness, as real folders of file links,
    with the harness's shadow headers in place of the files they stand in for."""
    shadow = HARNESS / "shadow"
    for top in ("include", "lib", "tools/device_screen_render"):
        source_root = ESP32_ROOT / top
        for directory, folders, files in os.walk(source_root):
            folders[:] = sorted(f for f in folders if Path(directory, f) != shadow)
            relative = Path(directory).relative_to(ESP32_ROOT)
            (destination / relative).mkdir(parents=True, exist_ok=True)
            for name in files:
                (destination / relative / name).symlink_to(Path(directory) / name)
    for directory, _, files in os.walk(shadow):
        relative = Path(directory).relative_to(shadow)
        for name in files:
            target = destination / relative / name
            target.parent.mkdir(parents=True, exist_ok=True)
            if target.is_symlink() or target.exists():
                target.unlink()
            target.symlink_to(Path(directory) / name)


def font_sources() -> list[str]:
    fonts = sorted((ESP32_ROOT / "lib/gui/src/fonts").glob("lv_font_montserrat_*.c"))
    if len(fonts) != len(montserrat.SIZES):
        raise SystemExit("expected one generated font per Montserrat size")
    extra = ["lib/gui/src/rideValueFont56.c", "lib/gui/src/rideValueFont64.c",
             "lib/gui/src/rideSpeedFont84.c"]
    return [str(path.relative_to(ESP32_ROOT)) for path in fonts] + extra


def navigation_samples() -> str:
    """Give the host the phone's actual maneuver templates and Latin street data."""
    templates = json.loads((ESP32_ROOT / "i18n/device-strings.json").read_text())["instructionTemplates"]
    by_name = {item["name"]: item for item in templates["templates"]}
    rows = []
    for language in LANGUAGES:
        cells = []
        for name in ("Continue", "TurnRight", "TurnLeft", "RoundaboutTakeExit", "UTurn", "Arrive"):
            entry = by_name[name]
            text = entry["en"] if language == "en" else entry["translations"][language]
            text = text.replace("{exit}", templates["exitOrdinals"][language][1])
            cells.append(json.dumps(text, ensure_ascii=False))
        rows.append("{" + ", ".join(cells) + "}")
    return "constexpr const char *actions[][6] = {\n" + ",\n".join(rows) + "\n};\n"


def build(lvgl: Path, directory: Path) -> dict[str, Path]:
    tree = directory / "esp32"
    if tree.exists():
        shutil.rmtree(tree)
    mirror(tree)
    config = (ESP32_ROOT / "lib/lvgl/lv_conf.h").read_text(encoding="utf-8-sig")
    (directory / "config").mkdir(exist_ok=True)
    (directory / "config/lv_conf.h").write_text(config)
    (directory / "config/esp_heap_caps.h").write_text(HEAP_CAPS_STUB)
    (directory / "config/actions.inc").write_text(navigation_samples())
    fonts = font_sources()
    lines = [
        "cmake_minimum_required(VERSION 3.16)",
        "project(device_screen_render LANGUAGES C CXX ASM)",
        "set(CMAKE_CXX_STANDARD 17)",
        "set(CMAKE_CXX_STANDARD_REQUIRED ON)",
        # The production lv_conf.h selects the PSRAM pool branch like every
        # AMOLED and e-paper image.
        "add_compile_definitions(BOARD_HAS_PSRAM)",
        f'include_directories(BEFORE "{directory}/config")',
        f'set(LV_CONF_PATH "{directory}/config/lv_conf.h" CACHE STRING "" FORCE)',
        'set(LV_CONF_BUILD_DISABLE_EXAMPLES ON CACHE BOOL "" FORCE)',
        'set(LV_CONF_BUILD_DISABLE_DEMOS ON CACHE BOOL "" FORCE)',
        'set(LV_CONF_BUILD_DISABLE_THORVG_INTERNAL ON CACHE BOOL "" FORCE)',
        f'add_subdirectory("{lvgl}" lvgl)',
    ]
    for panel, (board, _, _, _) in PANELS.items():
        sources = list(HARNESS_SOURCES) + list(COMMON_SOURCES) + fonts
        definitions = board
        if board != "WAVESHARE_EPAPER_397":
            # These development images use the same AMOLED panels. The
            # map index is simulated, the Nearby UI and callbacks are real.
            definitions += " MAP_POIS_RUNTIME_ENABLED=1"
            sources.append("tools/device_screen_render/scenes_nearby.cpp")
        joined = " ".join(f'"{tree / source}"' for source in sources)
        lines += [
            f"add_executable(render_{panel} {joined})",
            f"target_compile_definitions(render_{panel} PRIVATE {definitions})",
            f'target_include_directories(render_{panel} PRIVATE "{directory}/config" '
            + " ".join(f'"{tree / folder}"' for folder in INCLUDE_FOLDERS)
            + f' "{lvgl}/src")',
            f"target_link_libraries(render_{panel} PRIVATE lvgl m)",
        ]
    (directory / "CMakeLists.txt").write_text("\n".join(lines) + "\n")
    quiet = {"stdout": subprocess.DEVNULL}
    subprocess.run(["cmake", "-S", str(directory), "-B", str(directory / "out"),
                    "-DCMAKE_BUILD_TYPE=Release"], check=True, **quiet)
    jobs = str(max(2, min(8, os.cpu_count() or 2)))
    subprocess.run(["cmake", "--build", str(directory / "out"), "-j", jobs],
                   check=True, **quiet)
    return {panel: directory / "out" / f"render_{panel}" for panel in PANELS}


def render(programs: dict[str, Path], output: Path) -> dict[str, dict]:
    """Run every panel's renderer; return frame id -> frame."""
    frames = {}
    for panel, program in programs.items():
        for language in languages(panel):
            folder = output / panel / language
            folder.mkdir(parents=True, exist_ok=True)
            subprocess.run([str(program), str(folder), language], check=True, timeout=600,
                           stdout=subprocess.DEVNULL)
            _, width, height, _ = PANELS[panel]
            for pixels in sorted(folder.glob("*.rgb")):
                screen, state = pixels.stem.split(".", 1)
                data = pixels.read_bytes()
                # Keep at most one language of raw output on disk. The
                # frame dictionary already owns this temporary RGB data.
                pixels.unlink()
                if len(data) != width * height * 3:
                    raise SystemExit(f"{pixels}: unexpected frame size")
                labels = json.loads(pixels.with_suffix(".json").read_text(encoding="utf-8"))
                identifier = f"{screen}/{state}@{panel}/{language}"
                frames[identifier] = {
                    "screen": screen, "state": state, "panel": panel,
                    "language": language, "pixels": data, "labels": labels,
                    "sha256": hashlib.sha256(
                        f"{width}x{height}\n".encode() + data).hexdigest(),
                }
    return frames


def outside_circle_offsets(width: int, height: int) -> list[int]:
    radius = width / 2
    offsets = []
    for y in range(height):
        dy = y + 0.5 - height / 2
        for x in range(width):
            dx = x + 0.5 - width / 2
            if dx * dx + dy * dy > radius * radius:
                offsets.append((y * width + x) * 3)
    return offsets


def background(data: bytes) -> bytes:
    counts = collections.Counter(data[i:i + 3] for i in range(0, len(data), 3))
    return counts.most_common(1)[0][0]


def intersect(a, b):
    box = (max(a[0], b[0]), max(a[1], b[1]), min(a[2], b[2]), min(a[3], b[3]))
    return box if box[0] <= box[2] and box[1] <= box[3] else None


def has_ink(data: bytes, width: int, box, paper: bytes) -> bool:
    for y in range(box[1], box[3] + 1):
        row = data[(y * width + box[0]) * 3:(y * width + box[2] + 1) * 3]
        for i in range(0, len(row), 3):
            if row[i:i + 3] != paper:
                return True
    return False


LONG_SCROLL = (2, 3)  # LV_LABEL_LONG_SCROLL, LV_LABEL_LONG_SCROLL_CIRCULAR


def label_problems(label: dict) -> list[str]:
    if label["hidden"]:
        return ["fully hidden: its parents or the panel show none of it"]
    content = label["content"]
    width = content[2] - content[0] + 1
    height = content[3] - content[1] + 1
    text_width, text_height = label["textSize"]
    problems = []
    if label["dotted"]:
        problems.append("cut with dots")
    if label["longMode"] in LONG_SCROLL:
        if text_width > width:
            problems.append(f"scrolls: {text_width} px in {width} px")
    elif label["singleLine"]:
        # CLIP labels and content-sized labels never wrap.
        if text_width > width:
            problems.append(f"{text_width} px wide in {width} px")
    elif label["widestWord"] > width:
        problems.append(f"word {label['widestWord']} px in {width} px")
    if text_height > height and not label["dotted"]:
        problems.append(f"{text_height} px tall in {height} px")
    box, clip = label["textBox"], label["clip"]
    visible = intersect(box, clip)
    if visible != tuple(box) and not label["dotted"] and label["longMode"] not in LONG_SCROLL:
        problems.append("cut off by its parent")
    return problems


def check_frame(frame: dict, circle: dict[str, list[int]]) -> list[str]:
    """Violation keys for one frame (without the frame id)."""
    panel = frame["panel"]
    _, width, _, round_glass = PANELS[panel]
    data = frame["pixels"]
    violations = []
    if round_glass:
        lit = sum(1 for offset in circle[panel]
                  if max(data[offset], data[offset + 1], data[offset + 2]) > LIT_THRESHOLD)
        if lit:
            violations.append("outside-circle")
    for label in frame["labels"]:
        if label["occluded"]:
            continue
        problems = label_problems(label)
        if problems:
            kind = "hidden" if label["hidden"] else "overflow"
            violations.append(f"{kind}: {label['text']!r}")
    shown = [label for label in frame["labels"]
             if not label["occluded"] and not label["hidden"]]
    paper = None
    for index, first in enumerate(shown):
        first_box = intersect(first["textBox"], first["clip"])
        for second in shown[index + 1:]:
            second_box = intersect(second["textBox"], second["clip"])
            if first_box is None or second_box is None:
                continue
            overlap = intersect(first_box, second_box)
            if overlap and paper is None:
                paper = background(data)
            if overlap and has_ink(data, width, overlap, paper):
                violations.append(f"overlap: {first['text']!r} / {second['text']!r}")
    return violations


# The render-self-check scene (scenes_self_check.cpp): a frame the checks
# must flag. Taken out of the frames before anything is compared or stored.
SELF_CHECK = "render-self-check"
SELF_CHECK_EXPECTED = [
    "hidden: 'Pushed out of its box'",
    "hidden: 'Pushed off the panel'",
]


def self_check(frames: dict[str, dict]) -> list[str]:
    """Remove the self-check frames; error unless each is flagged as expected."""
    circle = {panel: outside_circle_offsets(width, height)
              for panel, (_, width, height, round_glass) in PANELS.items() if round_glass}
    errors = []
    checked = [identifier for identifier in frames
               if frames[identifier]["screen"] == SELF_CHECK]
    expected = {(panel, lang) for panel in PANELS for lang in languages(panel)}
    observed = {(frames[key]["panel"], frames[key]["language"]) for key in checked}
    if len(checked) != len(expected) or observed != expected:
        errors.append(f"self-check: expected one {SELF_CHECK} frame per supported panel and language")
    for identifier in sorted(checked):
        frame = frames.pop(identifier)
        found = check_frame(frame, circle)
        if found != SELF_CHECK_EXPECTED:
            errors.append(f"self-check {identifier}: expected {SELF_CHECK_EXPECTED}, got {found}")
    return errors


def check(frames: dict[str, dict], known: dict[str, str]) -> tuple[list[str], dict[str, list[str]]]:
    circle = {panel: outside_circle_offsets(width, height)
              for panel, (_, width, height, round_glass) in PANELS.items() if round_glass}
    found: dict[str, list[str]] = {}
    errors = []
    for identifier, frame in sorted(frames.items()):
        for violation in check_frame(frame, circle):
            key = f"{identifier}: {violation}"
            found.setdefault(identifier, []).append(violation)
            if key not in known:
                details = ""
                if violation.startswith(("overflow: ", "hidden: ")):
                    text = violation.split(": ", 1)[1]
                    for label in frame["labels"]:
                        if repr(label["text"]) == text:
                            details = " (" + "; ".join(label_problems(label)) + ")"
                errors.append(f"new violation: {key}{details}")
    happening = {f"{identifier}: {v}" for identifier, items in found.items() for v in items}
    for key, reason in known.items():
        if not reason:
            errors.append(f"known violation without a reason: {key}")
        if key not in happening:
            errors.append(f"recorded violation no longer happens: {key}")
    return errors, found


def manifest(frames: dict[str, dict], found: dict[str, list[str]], lvgl_digest: str) -> dict:
    return {
        "note": "Generated by esp32/tools/render_device_screens.py --update; do not edit.",
        "lvglCommit": LVGL_COMMIT,
        "lvglSourceTreeSha256": lvgl_digest,
        "languages": LANGUAGES,
        "panels": {panel: {"board": board, "width": width, "height": height, "round": round_glass}
                   for panel, (board, width, height, round_glass) in PANELS.items()},
        "frameCount": len(frames),
        "frames": [
            {"screen": frame["screen"], "state": frame["state"], "panel": frame["panel"],
             "language": frame["language"], "sha256": frame["sha256"],
             "violations": found.get(identifier, [])}
            for identifier, frame in sorted(frames.items())
        ],
        "notRendered": NOT_RENDERED,
    }


def compare(baseline: dict, current: dict) -> list[str]:
    def frame_map(document):
        return {f"{f['screen']}/{f['state']}@{f['panel']}/{f['language']}": f["sha256"]
                for f in document["frames"]}
    old, new = frame_map(baseline), frame_map(current)
    errors = [f"frame changed: {key}" for key in sorted(old.keys() & new.keys())
              if old[key] != new[key]]
    errors += [f"frame no longer rendered: {key}" for key in sorted(old.keys() - new.keys())]
    errors += [f"new frame: {key}" for key in sorted(new.keys() - old.keys())]
    for field in ("lvglCommit", "panels", "notRendered"):
        if baseline.get(field) != current.get(field):
            errors.append(f"baseline {field} differs; rerun with --update")
    return errors


def png(width: int, height: int, rgb: bytes) -> bytes:
    raw = b"".join(b"\0" + rgb[y * width * 3:(y + 1) * width * 3] for y in range(height))
    def chunk(kind: bytes, body: bytes) -> bytes:
        return (len(body).to_bytes(4, "big") + kind + body
                + zlib.crc32(kind + body).to_bytes(4, "big"))
    header = width.to_bytes(4, "big") + height.to_bytes(4, "big") + bytes([8, 2, 0, 0, 0])
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))


def write_sheets(frames: dict[str, dict], folder: Path) -> list[Path]:
    from PIL import Image, ImageDraw
    folder.mkdir(parents=True, exist_ok=True)
    written = []
    for panel, (_, width, height, _) in PANELS.items():
        for language in languages(panel):
            selected = [frame for _, frame in sorted(frames.items()) if frame["panel"] == panel and frame["language"] == language]
            if not selected:
                continue
            (folder / panel).mkdir(exist_ok=True)
            for frame in selected:
                name = f"{frame['screen']}.{frame['state']}.{frame['language']}.png"
                (folder / panel / name).write_bytes(png(width, height, frame["pixels"]))
            scale = 2
            cell_w, cell_h = width // scale, height // scale + 28
            columns = 8
            rows = math.ceil(len(selected) / columns)
            sheet = Image.new("RGB", (columns * (cell_w + 8) + 8, rows * (cell_h + 8) + 8), (60, 60, 60))
            draw = ImageDraw.Draw(sheet)
            for index, frame in enumerate(selected):
                x = 8 + (index % columns) * (cell_w + 8)
                y = 8 + (index // columns) * (cell_h + 8)
                image = Image.frombytes("RGB", (width, height), frame["pixels"])
                sheet.paste(image.resize((cell_w, height // scale), Image.LANCZOS), (x, y))
                draw.text((x, y + height // scale + 2), frame["screen"], fill=(255, 255, 255))
                draw.text((x, y + height // scale + 14), frame["state"], fill=(200, 200, 200))
            path = folder / f"sheet-{panel}-{language}.png"
            sheet.save(path)
            written.append(path)
    return written


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--lvgl-source", required=True, type=Path)
    parser.add_argument("--baseline", type=Path, default=RENDERS / "baseline.json")
    parser.add_argument("--update", action="store_true",
                        help="rewrite the baseline from this render")
    parser.add_argument("--sheets", type=Path, help="write frames and contact sheets here")
    parser.add_argument("--build-dir", type=Path, help="reuse this build folder")
    args = parser.parse_args()
    lvgl = args.lvgl_source.resolve()
    lock = json.loads((ROOT / "tools/ride_stats_preview/lvgl-source.lock.json").read_text())
    digest = lvgl_source_digest(lvgl)
    if digest != lock["sourceTreeSha256"]:
        parser.error("LVGL source does not match the pinned firmware/preview source tree")
    known = json.loads(KNOWN_VIOLATIONS.read_text(encoding="utf-8"))["violations"]
    with tempfile.TemporaryDirectory(prefix="bicino-screen-render-") as temporary:
        build_dir = args.build_dir.resolve() if args.build_dir else Path(temporary) / "build"
        build_dir.mkdir(parents=True, exist_ok=True)
        programs = build(lvgl, build_dir)
        frames = render(programs, Path(temporary) / "frames")
    known = {key.replace("/en:", f"/{language}:"): reason
             for key, reason in known.items()
             for language in languages(key.split("@")[1].split("/")[0])}
    checks_work = self_check(frames)
    errors, found = check(frames, known)
    errors = checks_work + errors
    current = manifest(frames, found, digest)
    counts = collections.Counter(frame["panel"] for frame in frames.values())
    print("rendered %d frames (%s)" % (len(frames), ", ".join(
        f"{panel} {counts[panel]}" for panel in PANELS)))
    if args.sheets:
        for path in write_sheets(frames, args.sheets.resolve()):
            print(f"contact sheet: {path}")
    if args.update:
        if errors:
            print("not updating the baseline:\n  " + "\n  ".join(errors), file=sys.stderr)
            return 1
        args.baseline.parent.mkdir(parents=True, exist_ok=True)
        args.baseline.write_text(json.dumps(current, indent=1, ensure_ascii=False) + "\n",
                                 encoding="utf-8")
        print(f"baseline written: {args.baseline}")
        return 0
    if not args.baseline.is_file():
        errors.append(f"no baseline at {args.baseline}; run with --update")
    else:
        errors += compare(json.loads(args.baseline.read_text(encoding="utf-8")), current)
    if errors:
        print("device screen renders differ from the baseline:\n  " + "\n  ".join(errors),
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
