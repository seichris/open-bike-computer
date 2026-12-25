"""Contracts for the app's String Catalogs.

The InfoPlist catalogs carry an explicit English value for every permission
text. Without it the build writes the key itself (for example
"NSBluetoothAlwaysUsageDescription") into en.lproj/InfoPlist.strings, and that
is what English and unsupported-language riders would see. The English value
must stay identical to Info.plist, which remains the source.
"""

import json
import plistlib
import re
import unittest
from pathlib import Path

APP_ROOT = Path(__file__).resolve().parents[2] / "BikeComputer"
LANGUAGES = {"en", "es", "fr", "de", "it", "zh-Hans", "zh-Hant"}
INFO_PLIST_CATALOGS = {
    "BikeComputer": "BikeComputer/Info.plist",
    "BikeComputerWatch": "BikeComputerWatch/Info.plist",
}
LOCALIZABLE_CATALOGS = (
    "BikeComputer",
    "BikeComputerWatch",
    "BikeComputerLiveActivity",
    "BikeComputerWatchComplications",
)


def info_plist_value(info, key):
    if key in info:
        return info[key]
    return info.get("NSLocationTemporaryUsageDescriptionDictionary", {}).get(key)


class InfoPlistCatalogTests(unittest.TestCase):
    def test_english_values_match_info_plist(self):
        for target, plist_path in INFO_PLIST_CATALOGS.items():
            info = plistlib.loads((APP_ROOT / plist_path).read_bytes())
            catalog = json.loads(
                (APP_ROOT / target / "InfoPlist.xcstrings").read_text(encoding="utf-8")
            )
            self.assertEqual(catalog["sourceLanguage"], "en")
            for key, entry in catalog["strings"].items():
                with self.subTest(target=target, key=key):
                    source = info_plist_value(info, key)
                    self.assertIsNotNone(source, "catalog key is not in Info.plist")
                    localizations = entry.get("localizations", {})
                    self.assertEqual(set(localizations), LANGUAGES)
                    english = localizations["en"]["stringUnit"]["value"]
                    self.assertEqual(english, source)

    def test_every_permission_text_is_in_the_catalog(self):
        for target, plist_path in INFO_PLIST_CATALOGS.items():
            info = plistlib.loads((APP_ROOT / plist_path).read_bytes())
            catalog = json.loads(
                (APP_ROOT / target / "InfoPlist.xcstrings").read_text(encoding="utf-8")
            )
            texts = {k for k in info if k.endswith("UsageDescription")}
            texts |= set(info.get("NSLocationTemporaryUsageDescriptionDictionary", {}))
            with self.subTest(target=target):
                self.assertEqual(texts - set(catalog["strings"]), set())


class LocalizableCatalogTests(unittest.TestCase):
    def test_every_string_is_translated_into_every_language(self):
        for target in LOCALIZABLE_CATALOGS:
            catalog = json.loads(
                (APP_ROOT / target / "Localizable.xcstrings").read_text(encoding="utf-8")
            )
            for key, entry in catalog["strings"].items():
                if entry.get("shouldTranslate") is False or not key.strip():
                    continue
                with self.subTest(target=target, key=key):
                    translated = set(entry.get("localizations", {})) - {"en"}
                    self.assertEqual(translated, LANGUAGES - {"en"})
                    for language in translated:
                        value = entry["localizations"][language]["stringUnit"]["value"]
                        self.assertTrue(value.strip())

    def test_strava_consent_texts_are_translated_where_they_are_asked(self):
        app = APP_ROOT / "BikeComputer"
        strings = json.loads((app / "Localizable.xcstrings").read_text(encoding="utf-8"))["strings"]
        ledger = (app / "Services/StravaRideUploadLedger.swift").read_text(encoding="utf-8")
        question = ledger.split("struct StravaRideSendQuestion", 1)[1].split("\n}\n", 1)[0]
        texts = re.findall(r'String\(localized: "([^"]+)"\)', question)
        self.assertTrue(any("duplicate activity" in text for text in texts))
        # The question about every held ride warns on the screen itself.
        view = (app / "Views/StravaRidesSection.swift").read_text(encoding="utf-8")
        held = view.split("if uploads.heldRideCount > 0", 1)[1].split("uploads.answerHeldRides(send: true)", 1)[0]
        warnings = [text for text in re.findall(r'Text\("([^"]+)"\)', held) if "twice" in text]
        self.assertEqual(len(warnings), 1)
        for text in texts + warnings:
            with self.subTest(text=text):
                self.assertIn(text, strings)
                for language in LANGUAGES - {"en"}:
                    value = strings[text]["localizations"][language]["stringUnit"]["value"]
                    self.assertNotEqual(value, text)


if __name__ == "__main__":
    unittest.main()
