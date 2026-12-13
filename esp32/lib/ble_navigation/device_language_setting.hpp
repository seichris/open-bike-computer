#pragma once

// Map setting 42: the language the device draws its own text in, one
// i18n::LanguageId (docs/ble-protocol.md, "Device language"). The phone sends
// it after the capability exchange and whenever the app's language or the
// rider's "Bicino language" choice changes. A value the protocol does not
// know, or a language this image has no table for, is English. The device
// stores the language it applied in NVS and applies it again at boot; removing
// the owner sets it back to English.

#include "../i18n/i18n.hpp"
#include "ride_ble_protocol.generated.hpp"

#include <cstdint>

namespace device_language_setting {

constexpr uint8_t SETTING_ID =
    ride_ble_protocol_generated::DEVICE_LANGUAGE_SETTING_ID;
// The "mapSettings" NVS namespace, beside the other map settings.
constexpr char NVS_NAMESPACE[] = "mapSettings";
constexpr char NVS_KEY[] = "language";

static_assert(i18n::kLanguageIdCount ==
                  ride_ble_protocol_generated::DEVICE_LANGUAGE_COUNT,
              "i18n::LanguageId and the BLE contract list the same languages");
static_assert(static_cast<uint8_t>(i18n::LanguageId::ChineseTraditional) ==
                  static_cast<uint8_t>(
                      ride_ble_protocol_generated::DeviceLanguage::ZhHant),
              "LanguageId numbers are the contract's");

// The LanguageId a setting value or stored byte names; English when unknown.
constexpr i18n::LanguageId languageFromValue(int32_t value) {
  return value >= 0 && value < i18n::kLanguageIdCount
             ? static_cast<i18n::LanguageId>(value)
             : i18n::LanguageId::English;
}

// The language the device draws for `value`: the named one when this image
// has its table, else English.
constexpr i18n::LanguageId appliedLanguage(int32_t value) {
  const i18n::LanguageId requested = languageFromValue(value);
  return i18n::tableForLanguageId(requested, nullptr)
             ? requested
             : i18n::LanguageId::English;
}

// The CAP2 record 7 payload's values for the active language.
struct Record {
  uint16_t availableLanguages;
  uint8_t activeLanguage;
  uint8_t letterSet;
};

inline Record currentRecord() {
  return {i18n::availableLanguageMask(),
          static_cast<uint8_t>(i18n::activeLanguageId()), i18n::kFontLetterSet};
}

// NVS. Implemented in device_language_store.cpp; the firmware only.
// Reads the stored language and makes it the active one. Call once at boot,
// before the first screen is built.
void loadAndApply();
// Applies `value` (map setting 42) and stores the applied language. Returns
// true when the active language changed.
bool applyAndStore(int32_t value);
// Back to English, in NVS and on screen: the owner was removed.
bool resetToEnglish();

} // namespace device_language_setting
