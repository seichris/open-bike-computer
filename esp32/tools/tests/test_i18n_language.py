"""Check real AMOLED and e-paper language sets plus a reordered partial image."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ESP32_ROOT = Path(__file__).resolve().parents[2]
I18N = ESP32_ROOT / "lib" / "i18n"
CONTRACT_HEADER = ESP32_ROOT / "lib" / "ble_navigation" / "ride_ble_protocol.generated.hpp"
LANGUAGE_SETTING = ESP32_ROOT / "lib" / "ble_navigation" / "device_language_setting.hpp"

SHIPPED = r'''
#include "i18n.hpp"
#include <cassert>
#include <cstring>
#include <thread>

using i18n::LanguageId;

static_assert(i18n::kLanguageIdCount == 7);
static_assert(static_cast<int>(LanguageId::ChineseTraditional) == 6);
static_assert(i18n::availableLanguageMask() == (board::languages::chinese ? 0x007f : 0x001f));
static_assert(i18n::kFontLetterSet == 2);
static_assert(i18n::tableForLanguageId(LanguageId::English, nullptr));
static_assert(i18n::tableForLanguageId(LanguageId::German, nullptr));
constexpr LanguageId parsed(const char *code) {
  LanguageId id = LanguageId::English;
  return i18n::languageIdFromCode(code, &id) ? id : static_cast<LanguageId>(99);
}
static_assert(parsed("en") == LanguageId::English);
static_assert(parsed("de") == LanguageId::German);
static_assert(parsed("es") == LanguageId::Spanish);
static_assert(parsed("fr") == LanguageId::French);
static_assert(parsed("it") == LanguageId::Italian);
static_assert(parsed("zh-Hans") == LanguageId::ChineseSimplified);
static_assert(parsed("zh-Hant") == LanguageId::ChineseTraditional);
static_assert(parsed("zh") == static_cast<LanguageId>(99));
static_assert(parsed("EN") == static_cast<LanguageId>(99));
static_assert(parsed("") == static_cast<LanguageId>(99));
static_assert(!i18n::languageIdFromCode(nullptr, nullptr));

int main() {
  const char *welcome = i18n::tr(i18n::Text::PairingWelcomeTitle);
  assert(std::strcmp(welcome, "Welcome") == 0);
  assert(i18n::activeLanguageId() == LanguageId::English);
  assert(i18n::setActiveLanguage(LanguageId::German));
  assert(std::strcmp(i18n::tr(i18n::Text::PairingWelcomeTitle), "Willkommen") == 0);
  assert(i18n::setActiveLanguage(LanguageId::ChineseTraditional) == board::languages::chinese);
  assert(i18n::activeLanguageId() == (board::languages::chinese
      ? LanguageId::ChineseTraditional : LanguageId::English));
  assert(!i18n::setActiveLanguage(static_cast<LanguageId>(42)));
  assert(i18n::activeLanguageId() == LanguageId::English);
  assert(i18n::setActiveLanguage(LanguageId::English));
  assert(i18n::tr(i18n::Text::PairingWelcomeTitle) == welcome);
}
'''

# Three tables, as the string generator will write them; the codes sit in
# i18n::generated here to prove the header finds them in either namespace.
SIMULATED_STRINGS = r'''
#pragma once
#include <cstddef>
#include <cstdint>
namespace i18n {
enum class Language : uint8_t { English, German, ChineseTraditional, Count };
enum class Text : uint16_t { Hello, Bye, Count };
namespace generated {
inline constexpr const char *kLanguageCodes[] = {"en", "de", "zh-Hant"};
inline constexpr char kEnglishText[] = "Hello" "\0" "Bye" "\0";
inline constexpr uint16_t kEnglishOffsets[] = {0, 6};
inline constexpr char kGermanText[] = "Hallo" "\0" "Tsch\xC3\xBCss" "\0";
inline constexpr uint16_t kGermanOffsets[] = {0, 6};
inline constexpr char kTraditionalText[] = "\xE4\xBD\xA0\xE5\xA5\xBD" "\0" "Bye" "\0";
inline constexpr uint16_t kTraditionalOffsets[] = {0, 7};
struct Table {
  const char *text;
  const uint16_t *offsets;
};
inline constexpr Table kTables[] = {
    {kEnglishText, kEnglishOffsets},
    {kGermanText, kGermanOffsets},
    {kTraditionalText, kTraditionalOffsets},
};
} // namespace generated
} // namespace i18n
'''

SIMULATED_LETTER_SET = r'''
#pragma once
#include <cstdint>
namespace i18n {
inline constexpr uint8_t kFontLetterSet = 2;
}
'''

SIMULATED = r'''
#include "i18n.hpp"
#include "device_language_setting.hpp"
#include <atomic>
#include <cassert>
#include <cstring>
#include <thread>

using i18n::LanguageId;
namespace setting = device_language_setting;

static_assert(i18n::kFontLetterSet == 2);
static_assert(i18n::availableLanguageMask() == ((1u << 0) | (1u << 1) | (1u << 6)));
constexpr i18n::Language table(LanguageId id) {
  i18n::Language out = i18n::Language::Count;
  return i18n::tableForLanguageId(id, &out) ? out : i18n::Language::Count;
}
static_assert(table(LanguageId::English) == i18n::Language::English);
static_assert(table(LanguageId::German) == i18n::Language::German);
static_assert(table(LanguageId::ChineseTraditional) == i18n::Language::ChineseTraditional);
static_assert(table(LanguageId::ChineseSimplified) == i18n::Language::Count);
static_assert(table(LanguageId::French) == i18n::Language::Count);
static_assert(table(static_cast<LanguageId>(7)) == i18n::Language::Count);

// Map setting 42: unknown values and languages without a table are English.
static_assert(setting::SETTING_ID == 42);
static_assert(setting::appliedLanguage(1) == LanguageId::German);
static_assert(setting::appliedLanguage(6) == LanguageId::ChineseTraditional);
static_assert(setting::appliedLanguage(3) == LanguageId::English);
static_assert(setting::appliedLanguage(7) == LanguageId::English);
static_assert(setting::appliedLanguage(-1) == LanguageId::English);
static_assert(setting::appliedLanguage(256 + 1) == LanguageId::English);

int main() {
  assert(std::strcmp(i18n::tr(i18n::Text::Hello), "Hello") == 0);
  assert(i18n::setActiveLanguage(LanguageId::German));
  assert(i18n::activeLanguageId() == LanguageId::German);
  assert(i18n::activeLanguage() == i18n::Language::German);
  assert(std::strcmp(i18n::tr(i18n::Text::Bye), "Tsch\xC3\xBCss") == 0);
  // Missing languages fall back to English, never to the last language.
  assert(!i18n::setActiveLanguage(LanguageId::French));
  assert(i18n::activeLanguageId() == LanguageId::English);
  assert(std::strcmp(i18n::tr(i18n::Text::Bye), "Bye") == 0);
  assert(i18n::setActiveLanguage(LanguageId::ChineseTraditional));
  assert(std::strcmp(i18n::tr(i18n::Text::Hello), "\xE4\xBD\xA0\xE5\xA5\xBD") == 0);
  // An explicit table is independent of the active language.
  assert(std::strcmp(i18n::tr(i18n::Text::Hello, i18n::Language::English), "Hello") == 0);
  assert(i18n::tr(static_cast<i18n::Text>(9)) == std::string_view(""));
  assert(i18n::tr(i18n::Text::Hello, i18n::Language::Count) == std::string_view(""));

  // CAP2 record 7 values for the active language.
  const setting::Record record = setting::currentRecord();
  assert(record.availableLanguages == 0x0043);
  assert(record.activeLanguage == 6);
  assert(record.letterSet == 2);

  // The UI task reads while the host task switches: an id and its table are
  // always read together.
  std::atomic<bool> stop{false};
  std::thread writer([&] {
    for (int i = 0; i < 20000; ++i) {
      i18n::setActiveLanguage(i % 2 ? LanguageId::German : LanguageId::ChineseTraditional);
    }
    stop = true;
  });
  while (!stop) {
    const uint16_t packed = i18n::detail::active.load();
    const auto id = static_cast<LanguageId>(packed & 0xFF);
    const auto language = static_cast<i18n::Language>(packed >> 8);
    assert(table(id) == language);
  }
  writer.join();
}
'''


def compile_and_run(source: str, directory: Path, include_dirs: list[Path]) -> None:
    compiler = shutil.which("c++") or shutil.which("g++")
    if compiler is None:
        raise unittest.SkipTest("no C++ compiler")
    (directory / "test.cpp").write_text(source, encoding="utf-8")
    command = [compiler, "-std=c++17", "-Wall", "-Wextra", "-Werror", "-pthread"]
    for include in include_dirs:
        command += ["-I", str(include)]
    command += [str(directory / "test.cpp"), "-o", str(directory / "test")]
    subprocess.run(command, check=True)
    subprocess.run([str(directory / "test")], check=True)


class LanguageApiTests(unittest.TestCase):
    def test_shipped_images(self):
        with tempfile.TemporaryDirectory(prefix="i18n-language-") as temporary:
            path = Path(temporary)
            for target in ("WAVESHARE_AMOLED_175", "WAVESHARE_AMOLED_206", "WAVESHARE_EPAPER_397"):
                compile_and_run(f"#define {target} 1\n" + SHIPPED, path, [I18N])

    def test_simulated_multi_language_image(self):
        with tempfile.TemporaryDirectory(prefix="i18n-language-") as temporary:
            path = Path(temporary)
            (path / "i18n").mkdir()
            (path / "board").mkdir()
            shutil.copy(I18N.parent / "board/board_languages.hpp", path / "board")
            (path / "ble_navigation").mkdir()
            shutil.copy(I18N / "i18n.hpp", path / "i18n" / "i18n.hpp")
            (path / "i18n" / "device_strings.generated.hpp").write_text(
                SIMULATED_STRINGS, encoding="utf-8")
            (path / "i18n" / "font_letter_set.generated.hpp").write_text(
                SIMULATED_LETTER_SET, encoding="utf-8")
            shutil.copy(CONTRACT_HEADER, path / "ble_navigation" / CONTRACT_HEADER.name)
            shutil.copy(LANGUAGE_SETTING, path / "ble_navigation" / LANGUAGE_SETTING.name)
            compile_and_run("#include <string_view>\n" + SIMULATED, path,
                            [path / "i18n", path / "ble_navigation"])

    def test_language_numbers_match_the_ble_contract(self):
        import json
        contract = json.loads((ESP32_ROOT.parent / "protocol" / "ride-ble-contract-v1.json")
                              .read_text(encoding="utf-8"))["device_language"]
        header = (I18N / "i18n.hpp").read_text(encoding="utf-8")
        codes = header[header.index("kLanguageIdCodes[kLanguageIdCount] = {"):]
        codes = codes[codes.index("{") + 1:codes.index("}")]
        listed = [code.strip().strip('"') for code in codes.replace("\n", " ").split(",")]
        self.assertEqual(listed, sorted(contract["languages"], key=contract["languages"].get))


if __name__ == "__main__":
    unittest.main()
