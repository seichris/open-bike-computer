#pragma once

// The device's own text, looked up by name. Every string the firmware draws
// lives in esp32/i18n/device-strings.json; tools/generate_device_strings.py
// turns it into device_strings.generated.hpp. Header-only and free of
// Arduino and LVGL, so presenters that call tr() still build on the host.
// See docs/device-strings.md.

#include "device_strings.generated.hpp"

#include <cstddef>

namespace i18n {

constexpr std::size_t kTextCount = static_cast<std::size_t>(Text::Count);
constexpr std::size_t kLanguageCount = static_cast<std::size_t>(Language::Count);

// The language screens draw in. English is the only language in this image;
// the language setting will select another one here without changing any
// tr() call site.
inline Language activeLanguage() { return Language::English; }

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
