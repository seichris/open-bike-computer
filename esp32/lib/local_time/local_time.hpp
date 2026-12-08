#pragma once

#include <cstdint>

// Local wall-clock time for presentation. The system clock and the RTC stay in
// UTC; the iPhone supplies its UTC offset and 12/24-hour preference through
// map setting 41 because the device has no time-zone database of its own.
namespace local_time {

inline constexpr uint8_t SETTING_ID = 41;
inline constexpr int32_t MIN_UTC_OFFSET_MINUTES = -12 * 60;
inline constexpr int32_t MAX_UTC_OFFSET_MINUTES = 14 * 60;
inline constexpr int32_t OFFSET_MASK = 0xFFFF;
inline constexpr int32_t TWELVE_HOUR_FLAG = 1L << 16;
// Sentinel for "no phone has supplied local time yet". It is never a valid
// wire value, so it doubles as the NVS default.
inline constexpr int32_t UNKNOWN = INT32_MIN;
// Anything earlier means the RTC lost power and was never set.
inline constexpr int64_t MIN_VALID_UNIX_SECONDS = 1704067200; // 2024-01-01

struct Zone {
  bool known = false;
  int16_t utcOffsetMinutes = 0;
  bool twelveHour = false;
};

constexpr int32_t encodeSetting(int16_t utcOffsetMinutes, bool twelveHour) {
  return static_cast<int32_t>(static_cast<uint16_t>(utcOffsetMinutes)) |
         (twelveHour ? TWELVE_HOUR_FLAG : 0);
}

constexpr bool isValidSetting(int32_t value) {
  if ((value & ~(OFFSET_MASK | TWELVE_HOUR_FLAG)) != 0)
    return false;
  const int16_t offset =
      static_cast<int16_t>(static_cast<uint16_t>(value & OFFSET_MASK));
  return offset >= MIN_UTC_OFFSET_MINUTES && offset <= MAX_UTC_OFFSET_MINUTES;
}

constexpr Zone decodeSetting(int32_t value) {
  if (!isValidSetting(value))
    return {};
  return {true,
          static_cast<int16_t>(static_cast<uint16_t>(value & OFFSET_MASK)),
          (value & TWELVE_HOUR_FLAG) != 0};
}

struct CivilTime {
  int32_t year = 1970;
  uint8_t month = 1;      // 1...12
  uint8_t day = 1;        // 1...31
  uint8_t weekday = 4;    // 0 = Sunday
  uint8_t hour = 0;
  uint8_t minute = 0;
  uint8_t second = 0;
  uint16_t dayOfYear = 1; // 1...366
  int32_t epochDay = 0;   // local calendar date, days since 1970-01-01
};

constexpr bool isLeapYear(int32_t year) {
  return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
}

// Proleptic Gregorian conversion (days-from-civil inverse); no libc time zone
// state is read or written, so the BLE and LVGL tasks cannot race on TZ.
constexpr CivilTime civilFromUnix(int64_t unixSeconds, int32_t offsetMinutes) {
  const int64_t local = unixSeconds + static_cast<int64_t>(offsetMinutes) * 60;
  int64_t days = local / 86400;
  int64_t secondOfDay = local % 86400;
  if (secondOfDay < 0) {
    secondOfDay += 86400;
    --days;
  }
  CivilTime civil{};
  civil.epochDay = static_cast<int32_t>(days);
  civil.hour = static_cast<uint8_t>(secondOfDay / 3600);
  civil.minute = static_cast<uint8_t>((secondOfDay % 3600) / 60);
  civil.second = static_cast<uint8_t>(secondOfDay % 60);
  const int64_t weekday = (days % 7 + 11) % 7; // 1970-01-01 was a Thursday
  civil.weekday = static_cast<uint8_t>(weekday);

  const int64_t shifted = days + 719468;
  const int64_t era = (shifted >= 0 ? shifted : shifted - 146096) / 146097;
  const int64_t dayOfEra = shifted - era * 146097;
  const int64_t yearOfEra =
      (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146096) / 365;
  const int64_t marchDayOfYear =
      dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100);
  const int64_t marchMonth = (5 * marchDayOfYear + 2) / 153;
  civil.day = static_cast<uint8_t>(marchDayOfYear - (153 * marchMonth + 2) / 5 + 1);
  civil.month = static_cast<uint8_t>(marchMonth < 10 ? marchMonth + 3 : marchMonth - 9);
  civil.year = static_cast<int32_t>(yearOfEra + era * 400 + (civil.month <= 2 ? 1 : 0));

  constexpr uint16_t daysBeforeMonth[] = {0,   31,  59,  90,  120, 151,
                                          181, 212, 243, 273, 304, 334};
  civil.dayOfYear = static_cast<uint16_t>(
      daysBeforeMonth[civil.month - 1] + civil.day +
      (civil.month > 2 && isLeapYear(civil.year) ? 1 : 0));
  return civil;
}

} // namespace local_time
