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


class StravaRideUploadReasonTests(unittest.TestCase):
    """The upload record stores its reasons as English sentences, and the
    Strava screen looks each one up in the catalog when it shows it. Xcode
    cannot see that use, so a new or reworded reason would stay English."""

    SOURCES = (
        "BikeComputer/Services/StravaRideUploadLedger.swift",
        "BikeComputer/Services/StravaRideUploadRunner.swift",
    )

    def test_every_reason_the_record_can_carry_is_translated(self):
        catalog = json.loads(
            (APP_ROOT / "BikeComputer" / "Localizable.xcstrings").read_text(encoding="utf-8")
        )["strings"]
        reasons = set()
        for source in self.SOURCES:
            for line in (APP_ROOT / source).read_text(encoding="utf-8").splitlines():
                if line.lstrip().startswith("//"):
                    continue
                # A sentence: starts with a capital letter, ends with a full stop.
                reasons.update(re.findall(r'"([A-Z][^"\\]*\.)"', line))
        self.assertGreaterEqual(len(reasons), 10)
        for reason in sorted(reasons):
            with self.subTest(reason=reason):
                entry = catalog.get(reason)
                self.assertIsNotNone(entry, "not in the catalog")
                self.assertEqual(entry.get("extractionState"), "manual")
                self.assertEqual(set(entry["localizations"]), LANGUAGES - {"en"})


if __name__ == "__main__":
    unittest.main()
