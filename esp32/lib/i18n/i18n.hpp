#pragma once

// The device's own text, looked up by name. Every string the firmware draws
// lives in esp32/i18n/device-strings.json; tools/generate_device_strings.py
// turns it into device_strings.generated.hpp. Header-only and free of
// Arduino and LVGL, so presenters that call tr() still build on the host.
// See docs/device-strings.md.

#include "device_strings.generated.hpp"
#include "../board/board_languages.hpp"

#include "font_letter_set.generated.hpp"

#include <atomic>
#include <cstddef>
#include <cstdint>

namespace i18n {

constexpr std::size_t kTextCount = static_cast<std::size_t>(Text::Count);
constexpr std::size_t kLanguageCount = static_cast<std::size_t>(Language::Count);

// Every language the device protocol knows, whether or not this image has a
// table for it. The numbers travel over Bluetooth (map setting 42 and CAP2
// record 7) and are stored in NVS, so they never change; new languages are
// appended. `Language` is different: it numbers the tables compiled into
// this image, English first.
enum class LanguageId : uint8_t {
  English = 0,
  German = 1,
  Spanish = 2,
  French = 3,
  Italian = 4,
  ChineseSimplified = 5,
  ChineseTraditional = 6,
};
constexpr uint8_t kLanguageIdCount = 7;

namespace detail {

inline constexpr const char *kLanguageIdCodes[kLanguageIdCount] = {
    "en", "de", "es", "fr", "it", "zh-Hans", "zh-Hant"};

constexpr bool sameCode(const char *left, const char *right) {
  if (left == nullptr || right == nullptr) return false;
  while (*left != '\0' && *left == *right) {
    ++left;
    ++right;
  }
  return *left == *right;
}

// The generated table's code, wherever the generator declares the list
// (`i18n::kLanguageCodes` or `i18n::generated::kLanguageCodes`).
namespace lookup {
using namespace ::i18n::generated;
constexpr const char *tableCode(std::size_t table) {
  return table < kLanguageCount ? kLanguageCodes[table] : nullptr;
}
} // namespace lookup

// LanguageId in the low byte, its table in the high byte, so the two are
// always read together.
constexpr uint16_t packActive(uint8_t id, uint8_t table) {
  return static_cast<uint16_t>(id | (table << 8));
}
inline std::atomic<uint16_t> active{packActive(0, 0)};

} // namespace detail

// "en", "de", "es", "fr", "it", "zh-Hans" or "zh-Hant".
constexpr bool languageIdFromCode(const char *code, LanguageId *out) {
  for (uint8_t id = 0; id < kLanguageIdCount; ++id) {
    if (detail::sameCode(code, detail::kLanguageIdCodes[id])) {
      if (out != nullptr) *out = static_cast<LanguageId>(id);
      return true;
    }
  }
  return false;
}

// The compiled table that draws `id`; false when this image has none.
constexpr bool tableForLanguageId(LanguageId id, Language *out) {
  const auto index = static_cast<uint8_t>(id);
  if (index >= kLanguageIdCount) return false;
  if (!board::languages::chinese &&
      (id == LanguageId::ChineseSimplified || id == LanguageId::ChineseTraditional))
    return false;
  for (std::size_t table = 0; table < kLanguageCount; ++table) {
    if (detail::sameCode(detail::lookup::tableCode(table),
                         detail::kLanguageIdCodes[index])) {
      if (out != nullptr) *out = static_cast<Language>(table);
      return true;
    }
  }
  return false;
}

// Bit (1u << LanguageId) for every language this image can draw. English is
// always there: it is the fallback for everything else.
constexpr uint16_t availableLanguageMask() {
  uint16_t mask = 1u;
  for (uint8_t id = 0; id < kLanguageIdCount; ++id) {
    if (tableForLanguageId(static_cast<LanguageId>(id), nullptr)) {
      mask = static_cast<uint16_t>(mask | (1u << id));
    }
  }
  return mask;
}

static_assert(detail::sameCode(detail::lookup::tableCode(0), "en"),
              "table 0 is English, the fallback of every language");

// The language screens draw in, as a LanguageId and as its compiled table.
// English until setActiveLanguage() chooses another; the firmware applies
// the stored map setting 42 at boot (docs/ble-protocol.md).
inline LanguageId activeLanguageId() {
  return static_cast<LanguageId>(
      detail::active.load(std::memory_order_acquire) & 0xFFu);
}

inline Language activeLanguage() {
  return static_cast<Language>(detail::active.load(std::memory_order_acquire) >>
                               8);
}

// Draws every later tr() in `id`. False, and English, when this image has no
// table for it.
inline bool setActiveLanguage(LanguageId id) {
  Language table = static_cast<Language>(0);
  const bool available = tableForLanguageId(id, &table);
  if (!available) id = LanguageId::English;
  detail::active.store(detail::packActive(static_cast<uint8_t>(id),
                                          static_cast<uint8_t>(table)),
                       std::memory_order_release);
  return available;
}

// The text of `text` in `language`. Strings live in flash for the life of the
// program, so the result may be given to lv_label_set_text_static().
inline const char *tr(Text text, Language language) {
  const auto index = static_cast<std::size_t>(text);
  const auto table = static_cast<std::size_t>(language);
  if (index >= kTextCount || table >= kLanguageCount) return "";
  const generated::Table &strings = generated::kTables[table];
  return strings.text + strings.offsets[index];
}

inline const char *tr(Text text) { return tr(text, activeLanguage()); }

} // namespace i18n
