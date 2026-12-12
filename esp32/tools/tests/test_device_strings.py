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
import unittest
from pathlib import Path

ESP32_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ESP32_ROOT / "tools"))
sys.path.insert(0, str(ESP32_ROOT / "tools" / "tests"))

import generate_device_strings as generator  # noqa: E402
import generate_montserrat_fonts as montserrat  # noqa: E402
from test_lvgl_format_strings import arguments, without_comments  # noqa: E402

ENGLISH_FIXTURE = ESP32_ROOT / "tools" / "tests" / "fixtures" / "device-strings-english-2fa04a5f.json"

# Functions that put text on the display, and which arguments are text. LVGL
# setters take the object first; the local wrappers are the screens' own
# helpers around them.
TEXT_SETTERS = {
    "lv_label_set_text": (1,),
    "lv_label_set_text_static": (1,),
    "lv_label_set_text_fmt": (1,),
    "lv_textarea_set_text": (1,),
    "lv_textarea_set_placeholder_text": (1,),
    "lv_checkbox_set_text": (1,),
    "lv_checkbox_set_text_static": (1,),
    "lv_dropdown_set_options": (1,),
    "lv_dropdown_set_options_static": (1,),
    "lv_dropdown_set_text": (1,),
    "lv_roller_set_options": (1,),
    "lv_table_set_cell_value": (3,),
    "lv_table_set_cell_value_fmt": (3,),
    "lv_span_set_text": (1,),
    "lv_span_set_text_static": (1,),
    "lv_list_add_text": (1,),
    "lv_list_add_button": (2,),
    "lv_msgbox_add_title": (1,),
    "lv_msgbox_add_text": (1,),
    # Local wrappers (every argument is checked).
    "setLabelIfChanged": None,
    "setLabelTextIfChanged": None,
    "setMetricTitleIfChanged": None,
    "setMetricValueIfChanged": None,
    "applyMetricText": None,
    "setText": None,
    "setPlaceText": None,
    "setNavigationInstruction": None,
    "setNavigationDistanceLabel": None,
    "label": None,          # rideGaugeScr.cpp
    "makeButton": None,     # worldRadioScr.cpp
    "createMetric": None,
    "createMetricTitle": None,
    "createAutomationAction": None,
    "createLabel": None,    # waitingScr.cpp
}
SETTER_CALL = re.compile(r"\b(%s)\s*\(" % "|".join(TEXT_SETTERS))
DRAW_LABEL_TEXT = re.compile(r"\b\w+(?:\.|->)text\s*=\s*([^;]*);")
STRING_LITERAL = re.compile(r'"((?:[^"\\]|\\.)*)"')
# Literal text that may be drawn: units, symbols and formats without words.
# Units are not translated (docs/firmware-localization-plan.md).
ALLOWED_LITERALS = {"W", "rpm", "km/h"}
WORD = re.compile(r"[A-Za-z]")
# A printf conversion is not a word ("%u", "%d%%", "%s").
CONVERSION = re.compile(r"%[-+ #0]*(?:\d+|\*)?(?:\.(?:\d+|\*))?(?:hh|h|ll|l|z|j|t|L)?[a-zA-Z%]")
SCANNED = ("lib", "src", "include")
NOT_SCANNED = {"lvgl", "fonts", "i18n"}


def source_files():
    for directory in SCANNED:
        for path in sorted((ESP32_ROOT / directory).rglob("*")):
            if path.suffix not in {".c", ".cpp", ".h", ".hpp"}:
                continue
            if NOT_SCANNED & set(path.relative_to(ESP32_ROOT).parts):
                continue
            yield path


def drawn_literals():
    """(location, function, literal) for string literals with words in text arguments."""
    for path in source_files():
        text = without_comments(path.read_text(errors="replace"))
        relative = path.relative_to(ESP32_ROOT)
        for match in SETTER_CALL.finditer(text):
            try:
                found = arguments(text, match.end() - 1)
            except (AssertionError, IndexError):
                continue
            positions = TEXT_SETTERS[match.group(1)]
            selected = found if positions is None else [
                found[index] for index in positions if index < len(found)]
            line = text.count("\n", 0, match.start()) + 1
            for argument in selected:
                for literal in STRING_LITERAL.findall(argument):
                    yield "%s:%d" % (relative, line), match.group(1), literal
        for match in DRAW_LABEL_TEXT.finditer(text):
            line = text.count("\n", 0, match.start()) + 1
            for literal in STRING_LITERAL.findall(match.group(1)):
                yield "%s:%d" % (relative, line), "lv_draw_label_dsc_t.text", literal


def has_words(literal: str) -> bool:
    return bool(WORD.search(CONVERSION.sub("", literal.replace("\\n", " "))))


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

    def test_every_character_is_in_its_font(self):
        glyphs = generator.glyphs(self.document)
        self.assertTrue(glyphs)
        for size, characters in glyphs.items():
            missing = sorted({ch for ch in characters if ord(ch) not in montserrat.BASE_CODE_POINTS})
            self.assertEqual(missing, [], "Montserrat %d lacks %r" % (size, missing))
        # The measured texts include every character pattern arguments add.
        for entry in self.document["strings"]:
            for language in self.document["languages"]:
                for text in generator.measured_texts(self.document, entry, language):
                    missing = sorted({ch for ch in text if ch != "\n"
                                      and ord(ch) not in montserrat.BASE_CODE_POINTS})
                    self.assertEqual(missing, [], "%s (%s): %r" % (entry["name"], language, missing))

    def test_english_is_the_text_drawn_before_the_table(self):
        # Literals as they stood in the source at 2fa04a5f, before the move.
        fixture = json.loads(ENGLISH_FIXTURE.read_text(encoding="utf-8"))["strings"]
        for name, text in fixture.items():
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
        instruction = "Turn left onto Main Street"
        self.assertEqual(
            generator.printf(self.entries["NavigationInstructionOnto"]["en"],
                             [instruction.index(" onto "), instruction, "Main Street"]),
            "Turn left\nonto\nMain Street")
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

    def test_no_literal_text_reaches_a_text_setter(self):
        drawn = list(drawn_literals())
        # Not vacuous: units are among the literals found.
        self.assertTrue(any(literal == "km/h" for _, _, literal in drawn))
        offending = ["%s: %s(%r)" % item for item in drawn
                     if has_words(item[2]) and item[2] not in ALLOWED_LITERALS]
        self.assertEqual(offending, [], "\nmove these into esp32/i18n/device-strings.json:\n"
                         + "\n".join(offending))

    def test_literal_scan_finds_words(self):
        self.assertTrue(has_words("Close"))
        self.assertTrue(has_words("No map\\nhere"))
        self.assertFalse(has_words("%u%%"))
        self.assertFalse(has_words("%s  %s"))
        self.assertFalse(has_words("--"))

    def test_generated_header_is_dependency_free(self):
        header = generator.HEADER_OUTPUT.read_text(encoding="utf-8")
        includes = re.findall(r'#include\s+[<"]([^>"]+)[>"]', header)
        self.assertEqual(sorted(includes), ["cstddef", "cstdint"])
        handwritten = (generator.HEADER_OUTPUT.parent / "i18n.hpp").read_text(encoding="utf-8")
        includes = re.findall(r'#include\s+[<"]([^>"]+)[>"]', handwritten)
        self.assertTrue(set(includes) <= {"device_strings.generated.hpp", "cstddef", "cstdint"},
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
