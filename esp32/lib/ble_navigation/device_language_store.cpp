#include "device_language_setting.hpp"

#include <Preferences.h>

namespace device_language_setting {

void loadAndApply() {
  Preferences preferences;
  uint8_t stored = static_cast<uint8_t>(i18n::LanguageId::English);
  if (preferences.begin(NVS_NAMESPACE, true)) {
    stored = preferences.getUChar(NVS_KEY, stored);
    preferences.end();
  }
  i18n::setActiveLanguage(appliedLanguage(stored));
}

bool applyAndStore(int32_t value) {
  const i18n::LanguageId applied = appliedLanguage(value);
  const bool changed = applied != i18n::activeLanguageId();
  i18n::setActiveLanguage(applied);
  Preferences preferences;
  if (!preferences.begin(NVS_NAMESPACE, false)) {
    return changed;
  }
  // The phone sends this on every connection; only a change reaches flash.
  const uint8_t byte = static_cast<uint8_t>(applied);
  if (!preferences.isKey(NVS_KEY) || preferences.getUChar(NVS_KEY, 0) != byte) {
    preferences.putUChar(NVS_KEY, byte);
  }
  preferences.end();
  return changed;
}

bool resetToEnglish() {
  i18n::setActiveLanguage(i18n::LanguageId::English);
  Preferences preferences;
  if (!preferences.begin(NVS_NAMESPACE, false)) {
    return false;
  }
  const bool removed = !preferences.isKey(NVS_KEY) || preferences.remove(NVS_KEY);
  preferences.end();
  return removed;
}

} // namespace device_language_setting
