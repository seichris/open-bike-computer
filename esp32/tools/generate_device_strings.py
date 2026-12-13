#!/usr/bin/env python3
"""Generate the firmware's device-string tables from esp32/i18n/device-strings.json.

The JSON file is the single source of every text the Bicino draws itself.
Each entry has a stable UpperCamelCase name, the English text, a note for
translators, a ``format`` when the text is a printf format, and either the
``label`` it is drawn in (whose font and box per board live in ``labels``) or
``partOf``, the pattern entry it is drawn inside, and ``knownOverflow``
(board -> reason) where the English text already overflows its box there
(checked by esp32/tools/measure_device_strings.py). ``languages`` lists the
languages built into the firmware; every entry needs a translation for each
of them in ``translations`` unless it is ``englishOnly``.

The file's ``instructionTemplates`` section holds the sentence forms the
iPhone and Watch write turn instructions and spoken directions from, in every
app language. They are not compiled into the firmware: the phone writes the
sentence and sends it (docs/firmware-localization-plan.md, section 4).

Outputs (run from anywhere; ``--check`` fails when an output is stale):

- ``esp32/lib/i18n/device_strings.generated.hpp``: ``i18n::Text`` and
  ``i18n::Language`` and one string table per language, read through
  ``i18n::tr()`` in ``esp32/lib/i18n/i18n.hpp``.
- ``esp32/i18n/generated/glyphs.json``: for each Montserrat size, the
  characters the strings drawn at that size need.
- ``ios-app/BikeComputer/RideShared/InstructionTemplates.generated.swift``:
  the instruction templates as a Swift table, shared by the iPhone and the
  Watch (read through ``NavigationInstructionWriterV1``).

See docs/device-strings.md for how to add or change device text.
"""

from __future__ import annotations

import argparse
import itertools
import json
import re
import sys
from pathlib import Path

ESP32_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ESP32_ROOT / "tools"))
import generate_montserrat_fonts as montserrat  # noqa: E402

SOURCE = ESP32_ROOT / "i18n" / "device-strings.json"
HEADER_OUTPUT = ESP32_ROOT / "lib" / "i18n" / "device_strings.generated.hpp"
GLYPHS_OUTPUT = ESP32_ROOT / "i18n" / "generated" / "glyphs.json"
SWIFT_TEMPLATES_OUTPUT = (ESP32_ROOT.parent / "ios-app" / "BikeComputer" / "RideShared"
                          / "InstructionTemplates.generated.swift")
GENERATOR = "esp32/tools/generate_device_strings.py"

# Languages the firmware may carry, in the order of the app's catalog. The
# enum names are stable C++ identifiers; adding a language to the JSON's
# "languages" is then only data.
LANGUAGE_IDENTIFIERS = {
    "en": "English",
    "de": "German",
    "es": "Spanish",
    "fr": "French",
    "it": "Italian",
    "zh-Hans": "ChineseSimplified",
    "zh-Hant": "ChineseTraditional",
}
BOARDS = ("round466", "rect410x502", "epaper480x800")
FORMATS = ("c", "lvgl")
NAME_PATTERN = re.compile(r"^[A-Z][A-Za-z0-9]*$")
# printf conversion specifications as the C library and lv_snprintf accept them.
CONVERSION = re.compile(
    r"%(?P<flags>[-+ #0]*)(?P<width>\*|\d+)?(?:\.(?P<precision>\*|\d+))?"
    r"(?P<length>hh|h|ll|l|z|j|t|L)?(?P<kind>[diouxXeEfFgGaAcsp%])"
)
FLOAT_KINDS = frozenset("eEfFgGaA")
ALIGNMENTS = ("left", "center", "right")
REFERENCE = re.compile(r"@([A-Z][A-Za-z0-9]*)")


class StringTableError(ValueError):
    pass


def conversions(text: str) -> list[str]:
    """The printf conversions of `text` in order, without "%%" escapes.

    Flags and widths are part of a conversion's meaning ("%02u"), so the
    whole specification is compared, not only its kind letter.
    """
    result = []
    position = 0
    while True:
        start = text.find("%", position)
        if start < 0:
            return result
        match = CONVERSION.match(text, start)
        if not match:
            raise StringTableError(f"invalid printf conversion at {text[start:start + 6]!r}")
        if match.group("kind") != "%":
            result.append(match.group(0))
        position = match.end()


def load(path: Path = SOURCE) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def text_for(entry: dict, language: str) -> str:
    if language == "en" or entry.get("englishOnly"):
        return entry["en"]
    return entry["translations"][language]


def label_boxes(document: dict, entry: dict) -> dict[str, list[dict]]:
    """Board -> boxes the entry is drawn in (a pattern part uses its pattern's)."""
    if "partOf" in entry:
        entry = entries_by_name(document)[entry["partOf"]]
    boxes = document["labels"][entry["label"]]
    return {board: value if isinstance(value, list) else [value]
            for board, value in boxes.items()}


def entries_by_name(document: dict) -> dict[str, dict]:
    return {entry["name"]: entry for entry in document["strings"]}


def box_fonts(box: dict) -> list[int]:
    """Every Montserrat size a label may draw in: the code tries the
    preferred size first and shrinks to `font` before it cuts text."""
    smallest = box["font"]
    largest = box.get("preferredFont", smallest)
    return [size for size in montserrat.SIZES if smallest <= size <= largest]


def validate(document: dict) -> None:
    if document.get("schema_version") != 1:
        raise StringTableError("unsupported device-string schema")
    languages = document.get("languages")
    if not isinstance(languages, list) or not languages or languages[0] != "en":
        raise StringTableError("languages must be a list starting with en")
    if len(set(languages)) != len(languages):
        raise StringTableError("languages must be unique")
    unknown = [code for code in languages if code not in LANGUAGE_IDENTIFIERS]
    if unknown:
        raise StringTableError(f"languages without an enum name: {unknown}")
    if set(document.get("boards", {})) != set(BOARDS):
        raise StringTableError(f"boards must be {BOARDS}")
    labels = document.get("labels", {})
    for label, boards in labels.items():
        if not NAME_PATTERN.match(label):
            raise StringTableError(f"label name {label!r} is not UpperCamelCase")
        if not boards or set(boards) - set(BOARDS):
            raise StringTableError(f"label {label} must name known boards")
        for board, value in boards.items():
            for box in value if isinstance(value, list) else [value]:
                for key in ("font", "x", "y", "width", "lines", "align"):
                    if key not in box:
                        raise StringTableError(f"label {label} {board} lacks {key}")
                if box["font"] not in montserrat.SIZES or \
                        box.get("preferredFont", box["font"]) not in montserrat.SIZES:
                    raise StringTableError(f"label {label} {board} uses a font that is not generated")
                if box["align"] not in ALIGNMENTS or box["width"] <= 0 or box["lines"] < 1:
                    raise StringTableError(f"label {label} {board} has an invalid box")
    entries = document.get("strings")
    if not isinstance(entries, list) or not entries:
        raise StringTableError("strings must be a nonempty list")
    names = [entry.get("name", "") for entry in entries]
    for name in names:
        if not NAME_PATTERN.match(name) or name == "Count":
            raise StringTableError(f"string name {name!r} is not a stable UpperCamelCase name")
    duplicates = sorted({name for name in names if names.count(name) > 1})
    if duplicates:
        raise StringTableError(f"duplicate string names: {duplicates}")
    by_name = entries_by_name(document)
    used_labels = set()
    for entry in entries:
        name = entry["name"]
        if not entry.get("en"):
            raise StringTableError(f"{name}: English text is empty")
        if not entry.get("note"):
            raise StringTableError(f"{name}: a note for translators is required")
        kind = entry.get("format")
        if kind is not None and kind not in FORMATS:
            raise StringTableError(f"{name}: format must be one of {FORMATS}")
        translations = entry.get("translations")
        if not isinstance(translations, dict):
            raise StringTableError(f"{name}: translations must be an object")
        extra = set(translations) - set(LANGUAGE_IDENTIFIERS) - {"en"}
        if extra or "en" in translations:
            raise StringTableError(f"{name}: unknown translation keys {sorted(extra | ({'en'} & set(translations)))}")
        if entry.get("englishOnly") and translations:
            raise StringTableError(f"{name}: an englishOnly string has no translations")
        english = conversions(entry["en"])
        if kind is None and "%" in entry["en"]:
            raise StringTableError(f"{name}: '%' in plain text; set format if it is a printf format")
        if kind is not None and not english:
            raise StringTableError(f"{name}: format strings need a conversion")
        if kind == "lvgl" and any(spec[-1] in FLOAT_KINDS for spec in english):
            raise StringTableError(f"{name}: LVGL printf has no float support (LV_USE_FLOAT 0)")
        for language in languages[1:]:
            if entry.get("englishOnly"):
                continue
            text = translations.get(language)
            if not text:
                raise StringTableError(f"{name}: missing {language} translation")
            if kind is None and "%" in text:
                raise StringTableError(f"{name}: '%' in a plain {language} translation")
            if kind is not None and conversions(text) != english:
                raise StringTableError(
                    f"{name}: {language} placeholders {conversions(text)} differ from English {english}")
        if ("label" in entry) == ("partOf" in entry):
            raise StringTableError(f"{name}: needs exactly one of label or partOf")
        if "label" in entry:
            if entry["label"] not in labels:
                raise StringTableError(f"{name}: unknown label {entry['label']}")
            used_labels.add(entry["label"])
        else:
            parent = by_name.get(entry["partOf"])
            if parent is None or "label" not in parent or not parent.get("format"):
                raise StringTableError(f"{name}: partOf must name a drawn format entry")
        for text in measured_texts(document, entry, "en"):
            pass  # resolves every @reference or raises
        overflow = entry.get("knownOverflow", {})
        if not isinstance(overflow, dict) or any(
                board not in BOARDS or not isinstance(reason, str) or not reason
                for board, reason in overflow.items()):
            raise StringTableError(f"{name}: knownOverflow maps a board to the reason")
    unused = sorted(set(labels) - used_labels)
    if unused:
        raise StringTableError(f"labels no string uses: {unused}")
    validate_instruction_templates(document)


# Instruction templates: `{name}` placeholders, filled by the app's writer.
TEMPLATE_PLACEHOLDER = re.compile(r"\{([a-z]+)\}")
EXIT_ORDINAL_COUNT = 10
# north, northeast, east, southeast, south, southwest, west, northwest
COMPASS_HEADING_COUNT = 8


def template_placeholders(text: str) -> list[str]:
    """The placeholder names of a template in order; braces must form placeholders."""
    if "%" in text:
        raise StringTableError(f"{text!r}: templates use {{name}} placeholders, not printf")
    names = TEMPLATE_PLACEHOLDER.findall(text)
    if TEMPLATE_PLACEHOLDER.sub("", text).count("{") or TEMPLATE_PLACEHOLDER.sub("", text).count("}"):
        raise StringTableError(f"{text!r}: a brace outside a {{name}} placeholder")
    return names


def instruction_templates(document: dict) -> dict:
    section = document.get("instructionTemplates")
    if not isinstance(section, dict):
        raise StringTableError("instructionTemplates must be an object")
    return section


def template_text(template: dict, language: str) -> str:
    return template["en"] if language == "en" else template["translations"][language]


def validate_instruction_templates(document: dict) -> None:
    section = instruction_templates(document)
    languages = section.get("languages")
    # Every app language: the phone and Watch show and speak instructions in
    # the app's language whatever the firmware carries.
    if not isinstance(languages, list) or languages[:1] != ["en"] or \
            sorted(languages) != sorted(LANGUAGE_IDENTIFIERS):
        raise StringTableError(f"instructionTemplates.languages must be en first, then {sorted(LANGUAGE_IDENTIFIERS)}")
    if not section.get("note"):
        raise StringTableError("instructionTemplates needs a note")
    templates = section.get("templates")
    if not isinstance(templates, list) or not templates:
        raise StringTableError("instructionTemplates.templates must be a nonempty list")
    names = [template.get("name", "") for template in templates]
    for name in names:
        if not NAME_PATTERN.match(name):
            raise StringTableError(f"template name {name!r} is not UpperCamelCase")
    duplicates = sorted({name for name in names if names.count(name) > 1})
    if duplicates:
        raise StringTableError(f"duplicate template names: {duplicates}")
    for template in templates:
        name = template["name"]
        if not template.get("en") or not template.get("note"):
            raise StringTableError(f"template {name}: English text and a note are required")
        translations = template.get("translations")
        if not isinstance(translations, dict) or set(translations) != set(languages[1:]):
            raise StringTableError(f"template {name}: translations must be exactly {languages[1:]}")
        english = template_placeholders(template["en"])
        if len(set(english)) != len(english):
            raise StringTableError(f"template {name}: a placeholder appears twice")
        for language in languages:
            text = template_text(template, language)
            if not isinstance(text, str) or not text or text != text.strip():
                raise StringTableError(f"template {name}: {language} is empty or has outer spaces")
            # Named placeholders may move within the sentence; each appears once.
            if sorted(template_placeholders(text)) != sorted(english):
                raise StringTableError(
                    f"template {name}: {language} placeholders {template_placeholders(text)} "
                    f"differ from English {english}")
    ordinals = section.get("exitOrdinals")
    if not isinstance(ordinals, dict) or set(ordinals) != set(languages):
        raise StringTableError("instructionTemplates.exitOrdinals needs every language")
    for language, words in ordinals.items():
        if not isinstance(words, list) or len(words) != EXIT_ORDINAL_COUNT or \
                any(not isinstance(word, str) or not word or word != word.strip() or "{" in word
                    for word in words):
            raise StringTableError(f"exitOrdinals.{language} must be {EXIT_ORDINAL_COUNT} nonempty words")
    headings = section.get("compassHeadings")
    if not isinstance(headings, dict) or set(headings) != set(languages):
        raise StringTableError("instructionTemplates.compassHeadings needs every language")
    for language, words in headings.items():
        if not isinstance(words, list) or len(words) != COMPASS_HEADING_COUNT or \
                any(not isinstance(word, str) or not word or word != word.strip() or "{" in word
                    for word in words) or len(set(words)) != len(words):
            raise StringTableError(
                f"compassHeadings.{language} must be {COMPASS_HEADING_COUNT} distinct nonempty words")


def substitute(document: dict, value, language: str):
    """Resolve one measure argument: "@Name" references, nested patterns."""
    by_name = entries_by_name(document)
    if isinstance(value, dict):
        pattern = substitute(document, value["format"], language)
        return printf(pattern, [substitute(document, arg, language) for arg in value["args"]])
    if isinstance(value, str):
        def replace(match):
            if match.group(1) not in by_name:
                raise StringTableError(f"unknown reference @{match.group(1)}")
            return text_for(by_name[match.group(1)], language)
        return REFERENCE.sub(replace, value)
    return value


def printf(pattern: str, args: list) -> str:
    # Python's % operator follows C for the conversions the table allows
    # (%s, %u, %.0f, %.5g, %.*s); %u maps to %d.
    python = re.sub(r"%([-+ #0]*(?:\*|\d+)?(?:\.(?:\*|\d+))?)(?:hh|h|ll|l|z|j|t|L)?u", r"%\1d", pattern)
    try:
        return python % tuple(args)
    except (TypeError, ValueError) as error:
        raise StringTableError(f"measure arguments do not fit {pattern!r}: {error}") from error


def measured_texts(document: dict, entry: dict, language: str) -> list[str]:
    """The texts as drawn: plain text as is, a format with its sample arguments."""
    text = text_for(entry, language)
    if not entry.get("format"):
        return [text]
    measure = entry.get("measure")
    if "partOf" in entry:
        return []
    if not measure:
        raise StringTableError(f"{entry['name']}: a drawn format needs measure arguments")
    if "product" in measure:
        argument_sets = [list(item) for item in itertools.product(*measure["product"])]
    else:
        argument_sets = measure["args"]
    if entry["name"] == "ClockDate" and language.startswith("zh-"):
        argument_sets = [args[::-1] for args in argument_sets]
    return [printf(text, [substitute(document, arg, language) for arg in args])
            for args in argument_sets]


def literal_text(entry: dict, language: str) -> str:
    """Characters a string itself contributes: its text minus conversions."""
    text = text_for(entry, language)
    if entry.get("format"):
        text = CONVERSION.sub(lambda match: "%" if match.group("kind") == "%" else "", text)
    return text


def glyphs(document: dict) -> dict[int, str]:
    by_size: dict[int, set[str]] = {size: set() for size in montserrat.SIZES}
    for entry in document["strings"]:
        sizes = {size for boxes in label_boxes(document, entry).values()
                 for box in boxes for size in box_fonts(box)}
        for language in document["languages"]:
            characters = {ch for ch in literal_text(entry, language) if ord(ch) >= 0x20}
            for size in sizes:
                target = max(16, size) if language.startswith("zh-") else size
                by_size[target] |= characters
    # Navigation selects its font after the packet arrives. Include the closed
    # vocabulary at every candidate size. Names use the Latin repertoire.
    templates = document.get("instructionTemplates", {})
    for item in templates.get("templates", []):
        if item["name"].startswith(("Speech", "Distance")):
            continue
        for code in ("zh-Hans", "zh-Hant"):
            for size in (16, 18, 24, 32, 38, 48):
                by_size[size].update(ch for ch in item["translations"][code] if ord(ch) >= 0x3000)
    for headings in [*templates["compassHeadings"].values(), *templates["exitOrdinals"].values()]:
        for size in (16, 18, 24, 32, 38, 48):
            by_size[size].update(ch for ch in "".join(headings) if ord(ch) >= 0x3000)
    return {size: "".join(sorted(chars)) for size, chars in by_size.items() if chars}


def c_string(text: str) -> str:
    out = []
    for byte in text.encode("utf-8"):
        character = chr(byte)
        if character in '"\\':
            out.append("\\" + character)
        elif 0x20 <= byte < 0x7F:
            out.append(character)
        elif character == "\n":
            out.append("\\n")
        else:
            out.append(f"\\{byte:03o}")
    return '"' + "".join(out) + '"'


def render_header(document: dict) -> str:
    entries = document["strings"]
    languages = document["languages"]
    lines = [
        f"// Generated by {GENERATOR} from esp32/i18n/device-strings.json. Do not edit.",
        "#pragma once",
        "",
        "#include <cstddef>",
        "#include <cstdint>",
        "",
        "namespace i18n {",
        "",
        "enum class Language : uint8_t {",
    ]
    lines += [f"  {LANGUAGE_IDENTIFIERS[code]}," for code in languages]
    lines += ["  Count,", "};", "", "inline constexpr const char *kLanguageCodes[] = {"]
    lines += [f'    "{code}",' for code in languages]
    lines += ["};", "", "enum class Text : uint16_t {"]
    lines += [f"  {entry['name']}," for entry in entries]
    lines += ["  Count,", "};", "", "namespace generated {", ""]
    for code in languages:
        identifier = LANGUAGE_IDENTIFIERS[code]
        offsets = []
        offset = 0
        body = []
        for entry in entries:
            text = text_for(entry, code)
            offsets.append(offset)
            offset += len(text.encode("utf-8")) + 1
            body.append(f"    {c_string(text)} \"\\0\"  // {entry['name']}")
        if offset > 0xFFFF:
            raise StringTableError(f"{code} table exceeds 64 KiB of offsets")
        lines.append(f"// {code}: {len(entries)} strings, {offset} bytes.")
        lines.append(f"inline constexpr char k{identifier}Text[] =")
        lines += body
        lines[-1] = lines[-1].replace(' "\\0"  //', ';  //', 1)
        lines.append(f"inline constexpr uint16_t k{identifier}Offsets[] = {{")
        for start in range(0, len(offsets), 12):
            lines.append("    " + ", ".join(str(value) for value in offsets[start:start + 12]) + ",")
        lines += ["};", ""]
    lines += [
        "struct Table {",
        "  const char *text;",
        "  const uint16_t *offsets;",
        "};",
        "",
        "inline constexpr Table kTables[] = {",
    ]
    lines += [f"    {{k{LANGUAGE_IDENTIFIERS[code]}Text, k{LANGUAGE_IDENTIFIERS[code]}Offsets}},"
              for code in languages]
    lines += [
        "};",
        "static_assert(sizeof(kTables) / sizeof(kTables[0]) ==",
        "              static_cast<std::size_t>(Language::Count));",
        "",
        "} // namespace generated",
        "} // namespace i18n",
        "",
    ]
    return "\n".join(lines)


def render_glyphs(document: dict) -> str:
    content = {
        "generatedBy": GENERATOR,
        "source": "esp32/i18n/device-strings.json",
        "note": "Characters the device strings need per Montserrat size, all languages together. "
                "Digits and phone-supplied text are not included.",
        "montserrat": {str(size): chars for size, chars in sorted(glyphs(document).items())},
    }
    return json.dumps(content, indent=2, ensure_ascii=False) + "\n"


SWIFT_KEYWORDS = frozenset({
    "associatedtype", "break", "case", "catch", "class", "continue", "default", "defer", "deinit",
    "do", "else", "enum", "extension", "fallthrough", "false", "fileprivate", "for", "func", "guard",
    "if", "import", "in", "init", "inout", "internal", "is", "let", "nil", "operator", "private",
    "protocol", "public", "repeat", "rethrows", "return", "self", "static", "struct", "subscript",
    "super", "switch", "throw", "throws", "true", "try", "typealias", "var", "where", "while",
})


def swift_identifier(name: str) -> str:
    """UpperCamelCase JSON name -> lowerCamelCase Swift case ("UTurnOnto" -> "uTurnOnto")."""
    identifier = name[0].lower() + name[1:]
    return f"`{identifier}`" if identifier in SWIFT_KEYWORDS else identifier


def swift_string(text: str) -> str:
    escaped = text.replace("\\", "\\\\").replace('"', '\\"')
    if any(ord(character) < 0x20 for character in escaped):
        raise StringTableError(f"{text!r}: control characters are not allowed in templates")
    return '"' + escaped + '"'


SWIFT_LANGUAGE_CASES = {code: swift_identifier(identifier) for code, identifier in LANGUAGE_IDENTIFIERS.items()}


def render_swift_templates(document: dict) -> str:
    section = instruction_templates(document)
    languages = section["languages"]
    templates = section["templates"]
    lines = [
        f"// Generated by {GENERATOR} from esp32/i18n/device-strings.json. Do not edit.",
        "// Turn instruction and spoken-direction templates; see docs/device-strings.md.",
        "",
        "/// A language turn instructions and spoken directions can be written in.",
        "nonisolated enum NavigationInstructionLanguageV1: String, CaseIterable, Codable, Hashable, Sendable {",
    ]
    lines += [f'    case {SWIFT_LANGUAGE_CASES[code]} = "{code}"' for code in languages]
    lines += [
        "}",
        "",
        "/// One sentence form. `NavigationInstructionWriterV1` fills its `{name}`",
        "/// placeholders; the note for translators is in device-strings.json.",
        "nonisolated enum NavigationInstructionTemplateV1: String, CaseIterable, Hashable, Sendable {",
    ]
    lines += [f'    case {swift_identifier(t["name"])} = "{t["name"]}"' for t in templates]
    lines += ["", "    /// The placeholders the template fills, in English order.",
              "    var placeholders: [String] {", "        switch self {"]
    by_placeholders: dict[tuple, list[str]] = {}
    for template in templates:
        key = tuple(template_placeholders(template["en"]))
        by_placeholders.setdefault(key, []).append(swift_identifier(template["name"]))
    for key, cases in sorted(by_placeholders.items()):
        lines.append("        case " + ",\n             ".join("." + case for case in cases) + ":")
        lines.append("            return [" + ", ".join(f'"{name}"' for name in key) + "]")
    lines += ["        }", "    }", "}", "",
              "nonisolated enum NavigationInstructionTemplatesV1 {",
              "    static func text(",
              "        _ template: NavigationInstructionTemplateV1,",
              "        in language: NavigationInstructionLanguageV1",
              "    ) -> String {",
              "        switch language {"]
    lines += [f"        case .{SWIFT_LANGUAGE_CASES[code]}: return {SWIFT_LANGUAGE_CASES[code]}(template)"
              for code in languages]
    lines += ["        }", "    }", "",
              f"    /// The word for roundabout exit 1 to {EXIT_ORDINAL_COUNT} that `RoundaboutTakeExit` names.",
              "    static func exitOrdinal(_ exit: Int, in language: NavigationInstructionLanguageV1) -> String? {",
              f"        guard (1...{EXIT_ORDINAL_COUNT}).contains(exit) else {{ return nil }}",
              "        let words: [String]",
              "        switch language {"]
    for code in languages:
        words = ", ".join(swift_string(word) for word in section["exitOrdinals"][code])
        lines.append(f"        case .{SWIFT_LANGUAGE_CASES[code]}: words = [{words}]")
    lines += ["        }", "        return words[exit - 1]", "    }", "",
              "    /// The word for a compass heading that `DepartHeading` and `WalkHeading` name.",
              "    static func compassHeading(",
              "        _ heading: NavigationCompassHeadingV1,",
              "        in language: NavigationInstructionLanguageV1",
              "    ) -> String {",
              "        let words: [String]",
              "        switch language {"]
    for code in languages:
        words = ", ".join(swift_string(word) for word in section["compassHeadings"][code])
        lines.append(f"        case .{SWIFT_LANGUAGE_CASES[code]}: words = [{words}]")
    lines += ["        }", "        return words[heading.rawValue]", "    }"]
    for code in languages:
        lines += ["", f"    private static func {SWIFT_LANGUAGE_CASES[code]}(",
                  "        _ template: NavigationInstructionTemplateV1", "    ) -> String {",
                  "        switch template {"]
        lines += [f"        case .{swift_identifier(t['name'])}: return {swift_string(template_text(t, code))}"
                  for t in templates]
        lines += ["        }", "    }"]
    lines += ["}", ""]
    return "\n".join(lines)


def outputs(document: dict) -> list[tuple[Path, str]]:
    return [(HEADER_OUTPUT, render_header(document)), (GLYPHS_OUTPUT, render_glyphs(document)),
            (SWIFT_TEMPLATES_OUTPUT, render_swift_templates(document))]


def update(path: Path, content: str, check: bool) -> bool:
    existing = path.read_text(encoding="utf-8") if path.exists() else None
    if existing == content:
        return True
    relative = path.relative_to(ESP32_ROOT.parent)
    if check:
        print(f"generated device strings are stale: {relative}")
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    print(f"generated {relative}")
    return True


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--check", action="store_true", help="fail if an output is stale")
    args = parser.parse_args()
    document = load()
    try:
        validate(document)
        rendered = outputs(document)
    except StringTableError as error:
        print(f"device-strings.json: {error}", file=sys.stderr)
        return 1
    results = [update(path, content, args.check) for path, content in rendered]
    return 0 if all(results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
