#pragma once

#include "../../local_time/local_time.hpp"
#include "../../local_time/solar_times.hpp"
#include "../../i18n/format.hpp"

#include <cstddef>
#include <cstdint>
#include <cstdio>

// Pure presentation model for the clock face: no LVGL, clock or sensor access,
// so the wall-clock, date and sun-time rules are host-testable.
namespace clock_face {

struct Input {
  int64_t unixSeconds = 0;
  int32_t zoneSetting = local_time::UNKNOWN; // map setting 41 or UNKNOWN
  bool positionKnown = false;
  double latitudeDeg = 0.0;
  double longitudeDeg = 0.0;
};

struct Model {
  bool timeValid = false;
  bool zoneKnown = false; // false: the face shows UTC and says so
  bool twelveHour = false;
  uint8_t hour = 0; // 0...23 local
  uint8_t minute = 0;
  uint8_t weekday = 0; // 0 = Sunday
  uint8_t day = 1;
  uint8_t month = 1;
  bool sunAvailable = false;
  int16_t sunriseMinute = 0; // local minute of day
  int16_t sunsetMinute = 0;

  constexpr bool operator==(const Model &other) const {
    return timeValid == other.timeValid && zoneKnown == other.zoneKnown &&
           twelveHour == other.twelveHour && hour == other.hour &&
           minute == other.minute && weekday == other.weekday &&
           day == other.day && month == other.month &&
           sunAvailable == other.sunAvailable &&
           sunriseMinute == other.sunriseMinute &&
           sunsetMinute == other.sunsetMinute;
  }
  constexpr bool operator!=(const Model &other) const {
    return !(*this == other);
  }
};

inline Model present(const Input &input) {
  Model model{};
  if (input.unixSeconds < local_time::MIN_VALID_UNIX_SECONDS)
    return model;
  const local_time::Zone zone = local_time::decodeSetting(input.zoneSetting);
  const local_time::CivilTime civil =
      local_time::civilFromUnix(input.unixSeconds, zone.utcOffsetMinutes);
  model.timeValid = true;
  model.zoneKnown = zone.known;
  model.twelveHour = zone.twelveHour;
  model.hour = civil.hour;
  model.minute = civil.minute;
  model.weekday = civil.weekday;
  model.day = civil.day;
  model.month = civil.month;
  // Sun times are local events: without the offset they would be shown
  // against the wrong day and in the wrong zone.
  if (!zone.known || !input.positionKnown)
    return model;
  const solar_times::Result sun =
      solar_times::compute(civil.epochDay, input.latitudeDeg,
                           input.longitudeDeg);
  if (!sun.available)
    return model;
  model.sunAvailable = true;
  model.sunriseMinute = static_cast<int16_t>(solar_times::wrapMinuteOfDay(
      sun.sunriseUtcMinutes + zone.utcOffsetMinutes));
  model.sunsetMinute = static_cast<int16_t>(solar_times::wrapMinuteOfDay(
      sun.sunsetUtcMinutes + zone.utcOffsetMinutes));
  return model;
}

constexpr uint8_t displayHour(uint8_t hour, bool twelveHour) {
  if (!twelveHour)
    return hour;
  const uint8_t wrapped = static_cast<uint8_t>(hour % 12);
  return wrapped == 0 ? 12 : wrapped;
}

// Hours and minutes are separate labels so the face can use the digit-only
// hero font and draw its own colon.
inline void formatHour(const Model &model, char *out, std::size_t size) {
  if (!model.timeValid) {
    std::snprintf(out, size, "--");
    return;
  }
  std::snprintf(out, size, model.twelveHour ? "%u" : "%02u",
                static_cast<unsigned>(displayHour(model.hour, model.twelveHour)));
}

inline void formatMinute(const Model &model, char *out, std::size_t size) {
  if (!model.timeValid) {
    std::snprintf(out, size, "--");
    return;
  }
  std::snprintf(out, size, "%02u", static_cast<unsigned>(model.minute));
}

// "AM"/"PM" on a 12-hour face, "UTC" until a phone has supplied the zone.
inline const char *suffix(const Model &model) {
  if (!model.timeValid)
    return "";
  if (!model.zoneKnown)
    return "UTC";
  if (!model.twelveHour)
    return "";
  return model.hour < 12 ? "AM" : "PM";
}

inline void formatDate(const Model &model, char *out, std::size_t size) {
  using i18n::Text;
  static constexpr Text weekdays[] = {
      Text::ClockWeekdaySun, Text::ClockWeekdayMon, Text::ClockWeekdayTue,
      Text::ClockWeekdayWed, Text::ClockWeekdayThu, Text::ClockWeekdayFri,
      Text::ClockWeekdaySat};
  static constexpr Text months[] = {
      Text::ClockMonthJan, Text::ClockMonthFeb, Text::ClockMonthMar,
      Text::ClockMonthApr, Text::ClockMonthMay, Text::ClockMonthJun,
      Text::ClockMonthJul, Text::ClockMonthAug, Text::ClockMonthSep,
      Text::ClockMonthOct, Text::ClockMonthNov, Text::ClockMonthDec};
  if (!model.timeValid || model.weekday > 6 || model.month < 1 ||
      model.month > 12) {
    std::snprintf(out, size, "%s", i18n::tr(Text::ClockWaitingForTime));
    return;
  }
  const auto language = i18n::activeLanguage();
  const char *weekday = i18n::tr(weekdays[model.weekday], language);
  const char *month = i18n::tr(months[model.month - 1], language);
  const bool monthFirst = i18n::chinese(language);
  std::snprintf(out, size, i18n::tr(Text::ClockDate, language),
                monthFirst ? month : weekday, static_cast<unsigned>(model.day),
                monthFirst ? weekday : month);
}

inline void formatSunTime(const Model &model, bool sunrise, char *out,
                          std::size_t size) {
  if (!model.sunAvailable) {
    std::snprintf(out, size, "--:--");
    return;
  }
  const int minuteOfDay = sunrise ? model.sunriseMinute : model.sunsetMinute;
  const auto hour = static_cast<uint8_t>(minuteOfDay / 60);
  std::snprintf(out, size, model.twelveHour ? "%u:%02u" : "%02u:%02u",
                static_cast<unsigned>(displayHour(hour, model.twelveHour)),
                static_cast<unsigned>(minuteOfDay % 60));
}

} // namespace clock_face
