#pragma once

#include "i18n.hpp"

namespace i18n {

inline bool chinese(Language language = activeLanguage()) {
  return language == Language::ChineseSimplified ||
         language == Language::ChineseTraditional;
}

inline char decimalPoint(Language language = activeLanguage()) {
  switch (language) {
  case Language::German:
  case Language::Spanish:
  case Language::French:
  case Language::Italian:
    return ',';
  default:
    return '.';
  }
}

// Only for formatted numeric labels. Do not change the process locale,
// protocol payloads, names or logged coordinates.
inline void localizeNumber(char *text) {
  if (!text || decimalPoint() == '.') return;
  for (char *c = text; *c; ++c) {
    if (*c == '.' && c != text && c[-1] >= '0' && c[-1] <= '9' &&
        c[1] >= '0' && c[1] <= '9')
      *c = ',';
  }
}

} // namespace i18n
