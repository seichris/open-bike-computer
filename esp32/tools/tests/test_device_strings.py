"""The device-string table: one source for every text the Bicino draws.

esp32/i18n/device-strings.json is read by esp32/tools/generate_device_strings.py,
which writes esp32/lib/i18n/device_strings.generated.hpp (read through
i18n::tr()) and esp32/i18n/generated/glyphs.json. See docs/device-strings.md.
"""
from __future__ import annotations

import copy
import json
import re
import sys
import tempfile
import unittest
from pathlib import Path

ESP32_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ESP32_ROOT / "tools"))
sys.path.insert(0, str(ESP32_ROOT / "tools" / "tests"))

import generate_device_strings as generator  # noqa: E402
import generate_montserrat_fonts as montserrat  # noqa: E402
from test_lvgl_format_strings import without_comments  # noqa: E402

ENGLISH_FIXTURE = ESP32_ROOT / "tools" / "tests" / "fixtures" / "device-strings-english-2fa04a5f.json"
# Fixture entries no screen draws any more: name -> why.
REMOVED_SINCE_FIXTURE = {
    "NavigationInstructionOnto": "the phone sends the action and the street as two parts "
                                 "(plan step 2); the device inserts no word between them",
}

SCANNED = ("lib", "src", "include")
NOT_SCANNED = {"lvgl", "fonts", "i18n"}

# Where device text is written. Every string literal in these places is
# checked, wherever it appears (a setter, a wrapper, a return, an initialiser,
# an assignment, an snprintf), so text cannot reach the screen by a path the
# guard does not know.
DISPLAY_DIRECTORIES = ("lib/gui/src",)
DISPLAY_FILES = ("lib/social_riders/social_riders_view.cpp", "lib/maps/src/mapNearbyLayout.hpp")
# Files that mix display text with protocol or diagnostics code: only these
# function bodies are display code.
DISPLAY_FUNCTIONS = {
    "lib/maps/src/maps.cpp": ("void Maps::showNoMap",),
    "src/main.cpp": ("static void updateMapActivationProgressOverlay",
                     "static void prepareShutdownDeferredNotice"),
    "lib/ble_navigation/ble_navigation.cpp": ("static bool handleDestinationPickerPayload",),
}
# Calls whose arguments are device text wherever they appear in these files.
DISPLAY_CALLS = {
    "lib/ble_navigation/ble_navigation.cpp": ("setDestinationPickerStatus",),
}
# Arguments of these calls are diagnostics or compile-time checks, not text on
# the screen. snprintf is not here: it often builds text that is drawn.
DIAGNOSTIC_CALL = re.compile(
    r"\b(?:log_[a-z]|Serial\s*\.\s*\w+|ESP_(?:DRAM_)?LOG[A-Z]|ets_printf|printf|"
    r"static_assert|assert|LV_LOG_\w+|LV_ASSERT\w*)\s*\(")
PREPROCESSOR_PATH = re.compile(r"(?m)^[ \t]*#[ \t]*(?:include|pragma|error|warning)\b.*$")
STRING_LITERAL = re.compile(r'"((?:[^"\\]|\\.)*)"')
ESCAPE = re.compile(r"\\(?:x[0-9A-Fa-f]+|[0-7]{1,3}|.)")
# A printf conversion is not a word ("%u", "%d%%", "%s", "%lu").
CONVERSION = re.compile(r"%[-+ #0]*(?:\d+|\*)?(?:\.(?:\d+|\*))?(?:hh|h|ll|l|z|j|t|L)?[a-zA-Z%]")
WORD = re.compile(r"[A-Za-z]{2,}")
# Words that stay as they are in every language (docs/device-strings.md).
ALLOWED_WORDS = {
    "km": "unit", "bpm": "unit", "rpm": "unit", "kcal": "unit",
    "UTC": "time zone label", "AM": "12-hour clock", "PM": "12-hour clock",
    "DGPS": "GPS fix code", "PPS": "GPS fix code", "RTK": "GPS fix code",
    "TIME": "GPS fix code", "EST": "GPS fix code (estimated)",
}
# Literals in display files that are not drawn text: (file, pattern) -> reason.
ALLOWED_LITERALS = {
    ("lib/gui/src/mainScreenRegistry.hpp",
     r"map guidance|ride telemetry|power and cadence|speed|elevation|map|nearby|"
     r"navigation|world radio|battery status|clock|music"):
        "screen names for logs and diagnostics, never drawn",
    ("lib/gui/src/mapSchedulerEpaper.cpp",
     r"foreground|base|coalesced|duplicate|invalid|stale|deadband|incompatible|none"):
        "disposition names for FIRMWARE_DIAGNOSTICS logs",
    ("lib/ble_navigation/ble_navigation.cpp", r"DLST|DNST"):
        "BLE payload tags",
}


def source_files(root=ESP32_ROOT):
    for directory in SCANNED:
        for path in sorted((root / directory).rglob("*")):
            if path.suffix not in {".c", ".cpp", ".h", ".hpp"}:
                continue
            if NOT_SCANNED & set(path.relative_to(root).parts):
                continue
            yield path


def blanked(text, start, end):
    return text[:start] + "".join(c if c == "\n" else " " for c in text[start:end]) + text[end:]


def matching(text, opening):
    """Index just past the bracket that closes text[opening]."""
    pairs = {"(": ")", "{": "}"}
    close = pairs[text[opening]]
    depth = 0
    quote = None
    index = opening
    while index < len(text):
        char = text[index]
        if quote:
            if char == "\\":
                index += 2
                continue
            if char == quote:
                quote = None
        elif char in "\"'":
            quote = char
        elif char == text[opening]:
            depth += 1
        elif char == close:
            depth -= 1
            if depth == 0:
                return index + 1
        index += 1
    raise AssertionError("unbalanced %r at offset %d" % (text[opening], opening))


def display_text(text):
    """Source without comments, preprocessor paths and diagnostic call arguments."""
    text = PREPROCESSOR_PATH.sub(lambda match: " " * len(match.group(0)), without_comments(text))
    position = 0
    while True:
        match = DIAGNOSTIC_CALL.search(text, position)
        if not match:
            return text
        end = matching(text, match.end() - 1)
        text = blanked(text, match.end(), end - 1)
        position = end


def display_regions(root=ESP32_ROOT):
    """(relative path, text with only display code left) for every display place."""
    files = [path for directory in DISPLAY_DIRECTORIES
             for path in sorted((root / directory).rglob("*"))
             if path.suffix in {".c", ".cpp", ".h", ".hpp"} and "fonts" not in path.parts]
    files += [root / name for name in DISPLAY_FILES]
    for path in files:
        yield path.relative_to(root).as_posix(), display_text(path.read_text(errors="replace"))
    for name in sorted(set(DISPLAY_FUNCTIONS) | set(DISPLAY_CALLS)):
        text = display_text((root / name).read_text(errors="replace"))
        keep = []
        for signature in DISPLAY_FUNCTIONS.get(name, ()):
            start = text.find(signature)
            if start < 0:
                raise AssertionError("%s: display function %r not found" % (name, signature))
            keep.append((start, matching(text, text.index("{", start))))
        for call in DISPLAY_CALLS.get(name, ()):
            for match in re.finditer(r"\b%s\s*\(" % call, text):
                keep.append((match.end() - 1, matching(text, match.end() - 1)))
        kept = [" "] * len(text)
        for start, end in keep:
            kept[start:end] = text[start:end]
        yield name, "".join(c if c == "\n" else kept[i] for i, c in enumerate(text))


def has_words(literal: str) -> bool:
    plain = CONVERSION.sub(" ", ESCAPE.sub(" ", literal))
    return any(word not in ALLOWED_WORDS for word in WORD.findall(plain))


def allowed(path: str, literal: str) -> bool:
    return any(path == file and re.fullmatch(pattern, literal)
               for (file, pattern) in ALLOWED_LITERALS)


def drawn_literals(root=ESP32_ROOT):
    """(location, literal) for literals with words in display code, outside the allowlist."""
    for path, text in display_regions(root):
        for match in STRING_LITERAL.finditer(text):
            literal = match.group(1)
            if has_words(literal) and not allowed(path, literal):
                yield "%s:%d" % (path, text.count("\n", 0, match.start()) + 1), literal


class DeviceStringTableTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = generator.load()
        cls.entries = generator.entries_by_name(cls.document)

    def test_table_is_valid(self):
        generator.validate(self.document)

    def test_generated_files_are_fresh(self):
        for path, content in generator.outputs(self.document):
            self.assertTrue(path.exists(), path)
            self.assertEqual(
                path.read_text(encoding="utf-8"), content,
                "%s is stale: run python3 esp32/tools/generate_device_strings.py"
                % path.relative_to(ESP32_ROOT.parent))

    def test_every_language_has_every_string(self):
        languages = self.document["languages"]
        self.assertEqual(languages[0], "en")
        for entry in self.document["strings"]:
            for language in languages:
                text = generator.text_for(entry, language)
                self.assertTrue(text, "%s: empty %s text" % (entry["name"], language))
            if entry.get("englishOnly"):
                self.assertEqual(entry["translations"], {}, entry["name"])
            else:
                self.assertEqual(set(entry["translations"]), set(languages[1:]), entry["name"])

    def test_placeholders_match_english_in_kind_and_order(self):
        for entry in self.document["strings"]:
            english = generator.conversions(entry["en"])
            self.assertEqual(bool(entry.get("format")), bool(english), entry["name"])
            for language in self.document["languages"][1:]:
                if entry.get("englishOnly"):
                    continue
                self.assertEqual(generator.conversions(entry["translations"][language]),
                                 english, "%s (%s)" % (entry["name"], language))

    def test_validation_rejects_mismatched_placeholders(self):
        document = copy.deepcopy(self.document)
        document["languages"] = ["en", "de"]
        for entry in document["strings"]:
            if not entry.get("englishOnly"):
                entry["translations"]["de"] = entry["en"]
        generator.validate(document)  # the copy itself is valid
        target = next(entry for entry in document["strings"]
                      if entry["name"] == "NearbyAbsentCategories")
        target["translations"]["de"] = "Keine %s im Umkreis von %u km"  # %.0f -> %u
        with self.assertRaisesRegex(generator.StringTableError, "placeholders"):
            generator.validate(document)
        target["translations"]["de"] = "Im Umkreis von %.0f km keine %s"  # order
        with self.assertRaisesRegex(generator.StringTableError, "placeholders"):
            generator.validate(document)
        target["translations"]["de"] = ""
        with self.assertRaisesRegex(generator.StringTableError, "missing de"):
            generator.validate(document)

    def test_validation_rejects_float_conversions_in_lvgl_formats(self):
        document = copy.deepcopy(self.document)
        target = next(entry for entry in document["strings"] if entry.get("format") == "lvgl")
        target["en"] = target["en"] + " %.1f"
        with self.assertRaisesRegex(generator.StringTableError, "LV_USE_FLOAT"):
            generator.validate(document)

    def test_catalog_and_glossary_match(self):
        catalog = json.loads((ESP32_ROOT.parent /
            "ios-app/BikeComputer/BikeComputer/Localizable.xcstrings").read_text())["strings"]
        glossary = self.document["glossary"]
        languages = self.document["languages"][1:]
        self.assertEqual(languages, ["de", "es", "fr", "it", "zh-Hans", "zh-Hant"])
        for term, translations in glossary.items():
            self.assertEqual(set(translations), set(languages))
            if term != "Saved Destination":  # The app only has Destination on its own.
                for code in languages:
                    self.assertEqual(translations[code],
                        catalog[term]["localizations"][code]["stringUnit"]["value"])
        for entry in self.document["strings"]:
            if entry.get("englishOnly"):
                continue
            key = entry["en"]
            short = entry.get("shortForms", {})
            self.assertFalse(set(short) - set(languages))
            for code, text in entry["translations"].items():
                context = (entry["name"], code, text)
                if code in short:
                    self.assertTrue(short[code].strip(), context)
                    continue
                if key in catalog:
                    unit = catalog[key]["localizations"][code]["stringUnit"]
                    self.assertEqual(text, unit["value"], context)
                for term, translations in glossary.items():
                    if re.search(r"\b" + re.escape(term) + r"s?\b", key, re.I):
                        # This prompt uses the plural in the four Latin languages.
                        expected = translations[code]
                        if term == "Saved Destination":
                            expected = {"de": "Gespeicherte Ziele", "es": "Destinos guardados",
                                        "fr": "Destinations enregistrées",
                                        "it": "Destinazioni salvate"}.get(code, expected)
                        self.assertIn(expected.casefold(), text.casefold(), context)

    def test_every_character_is_in_its_font(self):
        glyphs = generator.glyphs(self.document)
        self.assertTrue(glyphs)
        coverage = {size: montserrat.BASE_CODE_POINTS | montserrat.chinese_points(size)
                    for size in montserrat.SIZES}
        for size, characters in glyphs.items():
            missing = sorted({ch for ch in characters if ord(ch) not in coverage[size]})
            self.assertEqual(missing, [], "Montserrat %d lacks %r" % (size, missing))
        for entry in self.document["strings"]:
            sizes = {size for boxes in generator.label_boxes(self.document, entry).values()
                     for box in boxes for size in generator.box_fonts(box)}
            for language in self.document["languages"]:
                texts = generator.measured_texts(self.document, entry, language)
                for size in sizes:
                    actual = max(16, size) if language.startswith("zh-") else size
                    missing = {ch for text in texts for ch in text if ch != "\n"
                               and ord(ch) not in coverage[actual]}
                    self.assertFalse(missing, (entry["name"], language, actual, missing))

    def test_english_is_the_text_drawn_before_the_table(self):
        # Literals as they stood in the source at 2fa04a5f, before the move.
        fixture = json.loads(ENGLISH_FIXTURE.read_text(encoding="utf-8"))["strings"]
        # These five captions clipped in the original English UI.
        fixture.update({
            "RideStatusGpsStale": "GPS unavailable",
            "NavigationNoSavedDestinations": "Save destinations in the app",
            "NearbyCategoryRestaurants": "Dining\n& Cafes",
            "NearbyCategoryToilets": "Toilets",
            "NearbyCategoryGasStations": "Fuel",
        })
        for name, text in fixture.items():
            if name in REMOVED_SINCE_FIXTURE:
                self.assertNotIn(name, self.entries, name)
                continue
            self.assertIn(name, self.entries, name)
            self.assertEqual(self.entries[name]["en"], text, name)
        # Entries the move added; each is pinned to the output it replaces.
        added = sorted(set(self.entries) - set(fixture))
        self.assertEqual(added, ["NearbyAbsentCategories", "RideZoneStripLabel",
                                 "RideZoneStripLabelShort"])
        self.assertEqual(generator.printf(self.entries["RideZoneStripLabel"]["en"], [3]), "ZONE 3")
        self.assertEqual(generator.printf(self.entries["RideZoneStripLabelShort"]["en"], [3]), "Z3")
        self.assertEqual(
            generator.printf(self.entries["NearbyAbsentCategories"]["en"], ["shops, toilets", 10.0]),
            "No shops, toilets within 10 km")
        # Patterns that replaced composed literals give the same output.
        self.assertEqual(generator.printf(self.entries["ClockDate"]["en"], ["WED", 7, "MAY"]),
                         "WED 7 MAY")
        self.assertEqual(generator.printf(self.entries["RideTileTitleWithUnit"]["en"],
                                          ["Speed", "km/h"]), "Speed km/h")

    def test_every_string_is_used_and_every_reference_exists(self):
        used = set()
        for path in source_files():
            used |= set(re.findall(r"\bText::(\w+)", path.read_text(errors="replace")))
        used.discard("Count")
        self.assertEqual(sorted(set(self.entries) - used), [], "strings no code draws")
        self.assertEqual(sorted(used - set(self.entries)), [], "names the table lacks")

    def test_no_literal_text_in_display_code(self):
        offending = ["%s: %r" % item for item in drawn_literals()]
        self.assertEqual(offending, [], "\nmove these into esp32/i18n/device-strings.json "
                         "(or, if never drawn, add them to ALLOWED_LITERALS with a reason):\n"
                         + "\n".join(offending))

    def test_literal_scan_finds_text_on_every_path(self):
        # Each way device text has been written in this code base, with words.
        samples = {
            "lib/gui/src/elevationScr.cpp": '(void)makeMetric(root, 1, "NEW ENGLISH TITLE", 2);',
            "lib/gui/src/musicPresenter.hpp": 'copyText(model.subtitle, "Hold on a moment");',
            "lib/gui/src/rideTelemetryPresenter.hpp": 'inline const char *f() { return "Paused"; }',
            "lib/gui/src/preConnectionPresentation.hpp": 'constexpr Copy c{Group::Welcome, "Title", "Body"};',
            "lib/gui/src/clockFacePresenter.hpp": 'void f(M &x) { x.title = "Waiting"; }',
            "lib/gui/src/epaper_ui.cpp": 'const char *t = ok ? "Ready" : "Not ready";',
            "lib/gui/src/nearbyScr.cpp": 'const char *names[] = {"Shops", "Cafes"};',
            "lib/gui/src/rideTelemetryScr.cpp": 'snprintf(buffer, size, "%u laps", n);',
            "lib/social_riders/social_riders_view.cpp": 'lv_label_set_text(x, "Friends");',
        }
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        for name in {name for name in DISPLAY_FILES} | set(DISPLAY_FUNCTIONS) | set(DISPLAY_CALLS):
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_text((ESP32_ROOT / name).read_text(errors="replace"))
        for directory in DISPLAY_DIRECTORIES:
            (root / directory).mkdir(parents=True, exist_ok=True)
        for name, line in samples.items():
            path = root / name
            original = (ESP32_ROOT / name).read_text(errors="replace")
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(original + "\n" + line + "\n")
        found = {literal for _, literal in drawn_literals(root)}
        for line in samples.values():
            for literal in STRING_LITERAL.findall(line):
                if WORD.search(literal):
                    self.assertIn(literal, found, line)
        # A DNST status message and the no-map canvas text in mixed files.
        ble = root / "lib/ble_navigation/ble_navigation.cpp"
        ble.write_text(ble.read_text() + '\nvoid g() { setDestinationPickerStatus(a, b, c, "Route ready"); }\n')
        maps = root / "lib/maps/src/maps.cpp"
        maps.write_text(maps.read_text().replace(
            "void Maps::showNoMap(lv_obj_t *canvas, bool sdPresent) {",
            'void Maps::showNoMap(lv_obj_t *canvas, bool sdPresent) {\n  hint = "Map missing";', 1))
        found = {literal for _, literal in drawn_literals(root)}
        self.assertIn("Route ready", found)
        self.assertIn("Map missing", found)
        # Diagnostics stay out of it.
        self.assertNotIn("BLE Destination: rejected catalog chunk", found)

    def test_literal_scan_flags_every_table_text(self):
        # Put back as a literal, every English string with a word is caught;
        # only these word-less patterns would pass unnoticed.
        exempt = sorted(entry["name"] for entry in self.document["strings"]
                        if not has_words(entry["en"].replace("\n", " ")))
        self.assertEqual(exempt, ["ClockDate", "NearbyAbsentListSeparator", "NearbyChooserRow",
                                  "RideTileTitleWithUnit", "RideZoneStripLabelShort"])

    def test_literal_scan_finds_words(self):
        self.assertTrue(has_words("Close"))
        self.assertTrue(has_words("No map\\nhere"))
        self.assertTrue(has_words("%u places - %u km"))
        self.assertTrue(has_words("\\xC2\\xB0 Off"))
        self.assertFalse(has_words("%u%%"))
        self.assertFalse(has_words("%s  %s"))
        self.assertFalse(has_words("%lu.%lu km"))
        self.assertFalse(has_words("--"))
        self.assertFalse(has_words("W"))
        self.assertFalse(has_words("\\xC2\\xB0"))

    def test_generated_header_is_dependency_free(self):
        header = generator.HEADER_OUTPUT.read_text(encoding="utf-8")
        includes = re.findall(r'#include\s+[<"]([^>"]+)[>"]', header)
        self.assertEqual(sorted(includes), ["cstddef", "cstdint"])
        handwritten = (generator.HEADER_OUTPUT.parent / "i18n.hpp").read_text(encoding="utf-8")
        includes = re.findall(r'#include\s+[<"]([^>"]+)[>"]', handwritten)
        self.assertTrue(set(includes) <= {"device_strings.generated.hpp", "font_letter_set.generated.hpp",
                                             "../board/board_languages.hpp", "atomic", "cstddef", "cstdint"},
                        includes)


class InstructionTemplateTests(unittest.TestCase):
    """Turn instructions as templates, written by the app in any language."""

    @classmethod
    def setUpClass(cls):
        cls.document = generator.load()
        cls.section = generator.instruction_templates(cls.document)
        cls.templates = {entry["name"]: entry for entry in cls.section["templates"]}

    def test_every_language_has_every_template(self):
        languages = self.section["languages"]
        self.assertEqual(languages, ["en", "de", "es", "fr", "it", "zh-Hans", "zh-Hant"])
        for name, entry in self.templates.items():
            self.assertTrue(entry["note"].strip(), name)
            english = sorted(generator.template_placeholders(entry["en"]))
            for language in languages:
                text = generator.template_text(entry, language)
                with self.subTest(template=name, language=language):
                    self.assertTrue(text)
                    self.assertEqual(sorted(generator.template_placeholders(text)), english)
        for language, words in self.section["exitOrdinals"].items():
            self.assertEqual(len(words), 10, language)
        for language, words in self.section["compassHeadings"].items():
            self.assertEqual(len(set(words)), 8, language)

    def test_every_turn_has_a_form_with_and_without_a_street(self):
        turns = [name for name in self.templates if name + "Onto" in self.templates]
        self.assertGreaterEqual(len(turns), 18)
        for name in turns:
            self.assertEqual(generator.template_placeholders(self.templates[name + "Onto"]["en"]),
                             generator.template_placeholders(self.templates[name]["en"]) + ["street"]
                             if name != "RoundaboutTakeExit" else ["exit", "street"], name)
        for name in ("Depart", "Continue", "TurnLeft", "TurnRight", "BearLeft", "SharpRight", "UTurn",
                     "KeepLeft", "Merge", "RoundaboutEnter", "RoundaboutTakeExit", "ExitRoundabout", "Ferry"):
            self.assertIn(name + "Onto", self.templates, name)

    def test_english_keeps_the_wording_riders_know(self):
        # The sentences the Bicino showed before the templates, where they
        # do not change: docs/device-strings.md lists the ones that do.
        expected = {
            "TurnLeftOnto": "Turn left onto {street}",
            "ContinueOnto": "Continue onto {street}",
            "RoundaboutTakeExitOnto": "At the roundabout, take the {exit} exit onto {street}",
            "RoundaboutEnterOnto": "At the roundabout, exit onto {street}",
            "Arrive": "Arrive at the destination",
            "ArriveAt": "Arrive at {place}",
            "ContinueTo": "Continue to {place}",
            "FollowGPXRoute": "Follow imported GPX route",
            "FollowStravaRoute": "Follow Strava route",
            "RejoinRoute": "Rejoin saved route",
            "OffRoute": "Off route \u2014 return to saved route",
            "SpeechArrived": "You have arrived.",
        }
        for name, text in expected.items():
            self.assertEqual(self.templates[name]["en"], text, name)

    def test_chinese_street_names_stay_as_given(self):
        # The app sets a Latin name off with a space; the template has none.
        self.assertEqual(self.templates["TurnRightOnto"]["translations"]["zh-Hans"], "右转进入{street}")

    def test_validation_rejects_broken_templates(self):
        def broken(change, message):
            document = copy.deepcopy(self.document)
            change(document["instructionTemplates"])
            with self.assertRaisesRegex(generator.StringTableError, message):
                generator.validate(document)

        def entry(section, name):
            return next(item for item in section["templates"] if item["name"] == name)

        generator.validate(copy.deepcopy(self.document))
        broken(lambda s: entry(s, "TurnLeftOnto")["translations"].__setitem__("de", "Links abbiegen"),
               "placeholders")
        broken(lambda s: entry(s, "TurnLeftOnto")["translations"].__setitem__("fr", "{street} {street}"),
               "placeholders")
        broken(lambda s: entry(s, "TurnLeftOnto")["translations"].__setitem__("it", "Gira %s"), "printf")
        broken(lambda s: entry(s, "TurnLeftOnto")["translations"].__setitem__("es", "Gira {calle}"),
               "placeholders")
        broken(lambda s: entry(s, "TurnLeft")["translations"].__setitem__("es", "Gira {"), "brace")
        broken(lambda s: entry(s, "TurnLeft")["translations"].pop("zh-Hant"), "translations")
        broken(lambda s: entry(s, "TurnLeft").__setitem__("note", ""), "note")
        broken(lambda s: s["templates"].append(copy.deepcopy(entry(s, "TurnLeft"))), "duplicate")
        broken(lambda s: s["exitOrdinals"]["de"].pop(), "exitOrdinals")
        broken(lambda s: s["compassHeadings"]["fr"].pop(), "compassHeadings")
        broken(lambda s: s["compassHeadings"]["it"].__setitem__(1, "nord"), "compassHeadings")

    def test_swift_table_has_every_template_and_language(self):
        swift = generator.SWIFT_TEMPLATES_OUTPUT.read_text(encoding="utf-8")
        for name in self.templates:
            self.assertIn('= "%s"' % name, swift, name)
        for language in self.section["languages"]:
            self.assertIn('"%s"' % language, swift, language)
        self.assertIn("nonisolated enum NavigationInstructionTemplatesV1", swift)


if __name__ == "__main__":
    unittest.main()
