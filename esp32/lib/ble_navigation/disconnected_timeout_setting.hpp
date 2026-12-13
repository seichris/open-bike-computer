#pragma once

#include <cstdint>

namespace disconnected_timeout_setting {

constexpr const char *key = "discSleepSec";
constexpr uint32_t defaultSeconds = 120;

constexpr bool supported(int64_t seconds) {
  return seconds == 0 || seconds == 60 || seconds == 120 ||
         seconds == 300 || seconds == 600;
}

template <class Preferences>
uint32_t load(Preferences &prefs) {
  const auto stored = prefs.getUInt(key, defaultSeconds);
  return supported(stored) ? stored : defaultSeconds;
}

enum class Result { Invalid, Failed, Applied };

template <class Preferences>
Result apply(Preferences &prefs, int32_t seconds, uint32_t &current) {
  if (!supported(seconds)) return Result::Invalid;
  if (!prefs.begin("mapSettings", false)) return Result::Failed;
  const uint32_t requested = static_cast<uint32_t>(seconds);
  // Check the durable value on replay. The RAM default is not evidence of
  // an existing key, and a previous write may have failed.
  const bool saved = prefs.getUInt(key, UINT32_MAX) == requested ||
                     (prefs.putUInt(key, requested) == sizeof(requested) &&
                      prefs.getUInt(key, UINT32_MAX) == requested);
  prefs.end();
  if (!saved) return Result::Failed;
  current = requested;
  return Result::Applied;
}

} // namespace disconnected_timeout_setting
