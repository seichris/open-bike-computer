#!/usr/bin/env python3
"""Measure every device string in its box with the firmware's own fonts.

Builds a host program against the pinned LVGL source, the production
esp32/lib/lvgl/lv_conf.h and the firmware's Montserrat fonts, and asks
lv_text_get_size() for the size of every string, in every language, on every
board, in the smallest font its label draws in (see "labels" in
esp32/i18n/device-strings.json). A text fits when:

- it wraps into no more than the box's lines at the box's width; a one-line
  box also takes the text's unwrapped width;
- on the round 1.75-inch panel, the drawn text stays inside the circle on its
  first and last pixel row.

An entry may record ``knownOverflow``: {board: reason} for text that already
overflows in English. The test fails on any other overflow, and on a recorded
overflow that no longer happens, so the record stays true. With --report the
widths go to a JSON file for translators and reviewers.
"""
from __future__ import annotations

import argparse
import json
import math
import subprocess
import sys
import tempfile
from pathlib import Path

ESP32_ROOT = Path(__file__).resolve().parents[1]
ROOT = ESP32_ROOT.parent
sys.path.insert(0, str(ESP32_ROOT / "tools"))
sys.path.insert(0, str(ROOT / "tools"))
import generate_device_strings as strings  # noqa: E402
import generate_montserrat_fonts as montserrat  # noqa: E402
from generate_ride_stats_preview import lvgl_source_digest  # noqa: E402

# Host stand-in for ESP-IDF heap capabilities (the production lv_conf.h pool
# branch allocates through heap_caps_aligned_alloc).
HEAP_CAPS_STUB = """#pragma once
#include <stdint.h>
#include <stdlib.h>
#define MALLOC_CAP_SPIRAM 1
#define MALLOC_CAP_8BIT 2
static inline void *heap_caps_malloc(size_t size, unsigned caps) { (void)caps; return malloc(size); }
static inline void heap_caps_free(void *memory) { free(memory); }
static inline void *heap_caps_aligned_alloc(size_t alignment, size_t size, unsigned caps) {
    (void)caps; (void)alignment;
    return malloc(size);
}
"""

# Reads "size maxWidth lineSpace hexText" lines; prints "width height lineHeight".
MEASURE_PROGRAM = r"""
#include <lvgl.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>

#define FONTS(X) X(8) X(10) X(12) X(14) X(16) X(18) X(24) X(32) X(38) X(48)
#define DECLARE(size) LV_FONT_DECLARE(lv_font_montserrat_##size);
FONTS(DECLARE)

static const lv_font_t *font(int size) {
#define CASE(value) case value: return &lv_font_montserrat_##value;
  switch (size) { FONTS(CASE) default: return nullptr; }
#undef CASE
}

int main() {
  lv_init();
  char line[8192];
  while (std::fgets(line, sizeof(line), stdin)) {
    int size = 0, maxWidth = 0, lineSpace = 0, consumed = 0;
    if (std::sscanf(line, "%d %d %d %n", &size, &maxWidth, &lineSpace, &consumed) != 3)
      return 2;
    const lv_font_t *selected = font(size);
    if (!selected) return 3;
    std::string text;
    for (const char *hex = line + consumed; hex[0] && hex[1] && hex[0] != '\n'; hex += 2) {
      char pair[3] = {hex[0], hex[1], 0};
      text.push_back(static_cast<char>(std::strtol(pair, nullptr, 16)));
    }
    lv_point_t result;
    lv_text_get_size(&result, text.c_str(), selected, 0, lineSpace,
                     maxWidth > 0 ? maxWidth : LV_COORD_MAX, LV_TEXT_FLAG_NONE);
    std::printf("%d %d %d\n", static_cast<int>(result.x), static_cast<int>(result.y),
                static_cast<int>(lv_font_get_line_height(selected)));
  }
  return 0;
}
"""


def build(lvgl: Path, directory: Path) -> Path:
    config = (ESP32_ROOT / "lib/lvgl/lv_conf.h").read_text(encoding="utf-8-sig")
    fonts = sorted((ESP32_ROOT / "lib/gui/src/fonts").glob("lv_font_montserrat_*.c"))
    if len(fonts) != len(montserrat.SIZES):
        raise SystemExit("expected one generated font per Montserrat size")
    (directory / "lv_conf.h").write_text(config)
    (directory / "esp_heap_caps.h").write_text(HEAP_CAPS_STUB)
    (directory / "measure.cpp").write_text(MEASURE_PROGRAM)
    font_sources = " ".join(f'"{path}"' for path in fonts)
    (directory / "CMakeLists.txt").write_text(f"""cmake_minimum_required(VERSION 3.16)
project(device_strings_measure LANGUAGES C CXX ASM)
set(CMAKE_CXX_STANDARD 17)
add_compile_definitions(BOARD_HAS_PSRAM WAVESHARE_AMOLED_175)
include_directories("{directory}")
set(LV_CONF_PATH "{directory}/lv_conf.h" CACHE STRING "" FORCE)
set(LV_CONF_BUILD_DISABLE_EXAMPLES ON CACHE BOOL "" FORCE)
set(LV_CONF_BUILD_DISABLE_DEMOS ON CACHE BOOL "" FORCE)
set(LV_CONF_BUILD_DISABLE_THORVG_INTERNAL ON CACHE BOOL "" FORCE)
add_subdirectory("{lvgl}" lvgl)
add_executable(measure "{directory}/measure.cpp" {font_sources})
target_include_directories(measure PRIVATE "{directory}")
target_link_libraries(measure PRIVATE lvgl m)
""")
    quiet = {"stdout": subprocess.DEVNULL}
    subprocess.run(["cmake", "-S", str(directory), "-B", str(directory / "out"),
                    "-DCMAKE_BUILD_TYPE=Release"], check=True, **quiet)
    subprocess.run(["cmake", "--build", str(directory / "out"), "-j", "4"], check=True, **quiet)
    return directory / "out" / "measure"


def jobs(document: dict):
    """(entry, language, board, box index, box, text) for every drawn text."""
    for entry in document["strings"]:
        if "partOf" in entry:
            continue  # measured inside its pattern
        for language in document["languages"]:
            texts = strings.measured_texts(document, entry, language)
            for board, boxes in strings.label_boxes(document, entry).items():
                if board == "epaper480x800" and language.startswith("zh-"):
                    continue
                for index, box in enumerate(boxes):
                    if language.startswith("zh-"):
                        box = dict(box, font=max(16, box["font"]))
                    for text in texts:
                        yield entry, language, board, index, box, text


def measure(program: Path, requests: list[tuple[int, int, int, str]]) -> list[tuple[int, int, int]]:
    payload = "".join(f"{size} {width} {space} {text.encode('utf-8').hex()}\n"
                      for size, width, space, text in requests)
    output = subprocess.run([str(program)], input=payload, capture_output=True,
                            text=True, check=True, timeout=300).stdout.split("\n")
    return [tuple(int(value) for value in row.split()) for row in output if row]


def half_chord(board: dict, row: int) -> float:
    radius = board["width"] / 2
    offset = row + 0.5 - radius
    return math.sqrt(max(0.0, radius * radius - offset * offset))


def horizontal_extent(box: dict, width: int) -> tuple[float, float]:
    if box["align"] == "center":
        centre = box.get("centerX", box["x"] + box["width"] / 2)
        return centre - width / 2, centre + width / 2
    if box["align"] == "right":
        return box["x"] + box["width"] - width, box["x"] + box["width"]
    return box["x"], box["x"] + width


def evaluate(document: dict, program: Path) -> list[dict]:
    work = list(jobs(document))
    requests = []
    for entry, language, board, index, box, text in work:
        space = box.get("lineSpace", 0)
        requests.append((box["font"], box["width"], space, text))      # wrapped
        requests.append((box["font"], 0, space, text))                 # unwrapped
    sizes = measure(program, requests)
    results = []
    for number, (entry, language, board, index, box, text) in enumerate(work):
        wrapped, natural = sizes[2 * number], sizes[2 * number + 1]
        line_height = wrapped[2]
        space = box.get("lineSpace", 0)
        lines = (wrapped[1] + space) // (line_height + space)
        width = min(natural[0], box["width"]) if box["lines"] > 1 else natural[0]
        problems = []
        if lines > box["lines"]:
            problems.append(f"{lines} lines in {box['lines']}")
        if box["lines"] == 1 and natural[0] > box["width"]:
            problems.append(f"{natural[0]} px in {box['width']} px")
        board_info = document["boards"][board]
        if board_info.get("round") and not problems:
            left, right = horizontal_extent(box, width)
            centre = board_info["width"] / 2
            drawn_lines = min(lines, box["lines"])
            bottom = box["y"] + drawn_lines * line_height + (drawn_lines - 1) * space - 1
            for row in (box["y"], bottom):
                chord = half_chord(board_info, row)
                if left < centre - chord - 0.5 or right > centre + chord + 0.5:
                    problems.append(f"outside the circle at row {row} ({left:.0f}-{right:.0f} px)")
                    break
        results.append({
            "name": entry["name"], "language": language, "board": board, "box": index,
            "font": box["font"], "text": text, "width": natural[0],
            "wrappedWidth": wrapped[0], "lines": lines, "boxWidth": box["width"],
            "boxLines": box["lines"], "problems": problems,
        })
    return results


def check(document: dict, results: list[dict]) -> list[str]:
    """Overflows not recorded in knownOverflow, and records that no longer hold."""
    entries = strings.entries_by_name(document)
    overflowing = {(r["name"], r["board"]) for r in results
                   if r["problems"] and r["language"] == "en"}
    errors = []
    for result in results:
        if not result["problems"]:
            continue
        recorded = entries[result["name"]].get("knownOverflow", {})
        if (result["language"] == "en" or entries[result["name"]].get("englishOnly")) and result["board"] in recorded:
            continue
        errors.append("%s (%s, %s box %d, %d px font): %r: %s" % (
            result["name"], result["language"], result["board"], result["box"],
            result["font"], result["text"], "; ".join(result["problems"])))
    for entry in document["strings"]:
        for board, reason in entry.get("knownOverflow", {}).items():
            if not reason:
                errors.append(f"{entry['name']}: knownOverflow {board} needs a reason")
            if (entry["name"], board) not in overflowing:
                errors.append(f"{entry['name']}: recorded overflow on {board} no longer happens")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--lvgl-source", required=True, type=Path)
    parser.add_argument("--report", type=Path, help="write every measurement as JSON")
    args = parser.parse_args()
    lvgl = args.lvgl_source.resolve()
    lock = json.loads((ROOT / "tools/ride_stats_preview/lvgl-source.lock.json").read_text())
    if lvgl_source_digest(lvgl) != lock["sourceTreeSha256"]:
        parser.error("LVGL source does not match the pinned firmware/preview source tree")
    document = strings.load()
    strings.validate(document)
    with tempfile.TemporaryDirectory(prefix="bicino-device-strings-") as temporary:
        program = build(lvgl, Path(temporary))
        results = evaluate(document, program)
    if args.report:
        args.report.write_text(json.dumps(results, indent=1, ensure_ascii=False) + "\n")
    errors = check(document, results)
    measured = len({(r["name"], r["language"], r["board"]) for r in results})
    print(f"measured {len(results)} texts ({measured} string/language/board pairs)")
    if errors:
        print("device strings that do not fit their boxes:\n  " + "\n  ".join(errors),
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
