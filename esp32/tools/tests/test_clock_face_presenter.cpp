// Local time, date and sun times for the clock face, without LVGL or a clock.
#include "../../lib/ble_navigation/ride_ble_protocol.generated.hpp"
#include "../../lib/gui/src/clockFacePresenter.hpp"

#include <cassert>
#include <cstdlib>
#include <cstring>

namespace {
using clock_face::Input;
using clock_face::Model;
using local_time::civilFromUnix;
using local_time::decodeSetting;
using local_time::encodeSetting;

bool text(const char *actual, const char *expected) {
  return std::strcmp(actual, expected) == 0;
}

// Reference times are from api.sunrise-sunset.org for the same date and
// coordinates, converted to the local zone and rounded to the minute.
void expectSun(int64_t unixSeconds, int16_t offsetMinutes, double latitude,
               double longitude, int sunrise, int sunset) {
  const Model model = clock_face::present(
      {unixSeconds, encodeSetting(offsetMinutes, false), true, latitude,
       longitude});
  assert(model.timeValid && model.zoneKnown && model.sunAvailable);
  assert(std::abs(model.sunriseMinute - sunrise) <= 1);
  assert(std::abs(model.sunsetMinute - sunset) <= 1);
}

constexpr int at(int hour, int minute) { return hour * 60 + minute; }
} // namespace

int main() {
  // Setting 41: signed minutes in the low word, bit 16 selects a 12-hour face.
  static_assert(local_time::SETTING_ID == 41);
  static_assert(local_time::SETTING_ID !=
                ride_ble_protocol_generated::NAVIGATION_BATTERY_SAVING_SETTING_ID);
  static_assert(encodeSetting(240, false) == 240);
  static_assert(encodeSetting(-480, true) == (0x10000 | 0xFE20));
  static_assert(decodeSetting(encodeSetting(-480, true)).known);
  static_assert(decodeSetting(encodeSetting(-480, true)).utcOffsetMinutes == -480);
  static_assert(decodeSetting(encodeSetting(-480, true)).twelveHour);
  static_assert(decodeSetting(encodeSetting(345, false)).utcOffsetMinutes == 345);
  static_assert(local_time::isValidSetting(encodeSetting(-720, false)));
  static_assert(local_time::isValidSetting(encodeSetting(840, true)));
  static_assert(!local_time::isValidSetting(encodeSetting(-721, false)));
  static_assert(!local_time::isValidSetting(encodeSetting(841, false)));
  static_assert(!local_time::isValidSetting(1L << 17));
  static_assert(!local_time::isValidSetting(-1));
  static_assert(!local_time::isValidSetting(local_time::UNKNOWN));
  static_assert(!decodeSetting(local_time::UNKNOWN).known);

  // Civil time without libc time-zone state.
  static_assert(civilFromUnix(0, 0).year == 1970 && civilFromUnix(0, 0).weekday == 4);
  static_assert(civilFromUnix(-1, 0).year == 1969 && civilFromUnix(-1, 0).month == 12 &&
                civilFromUnix(-1, 0).day == 31 && civilFromUnix(-1, 0).hour == 23 &&
                civilFromUnix(-1, 0).weekday == 3);
  constexpr auto leapDay = civilFromUnix(1709251199, 0); // 2024-02-29 23:59:59
  static_assert(leapDay.year == 2024 && leapDay.month == 2 && leapDay.day == 29 &&
                leapDay.hour == 23 && leapDay.minute == 59 && leapDay.second == 59 &&
                leapDay.weekday == 4 && leapDay.dayOfYear == 60);
  constexpr auto centuryLeap = civilFromUnix(951868800, 0); // 2000-03-01
  static_assert(centuryLeap.month == 3 && centuryLeap.day == 1 &&
                centuryLeap.weekday == 3 && centuryLeap.dayOfYear == 61);
  // 2026-12-31 20:30 UTC is already New Year's Day in Dubai (+04:00) and still
  // the morning of the 31st in San Francisco (-08:00).
  constexpr auto dubai = civilFromUnix(1798749000, 240);
  static_assert(dubai.year == 2027 && dubai.month == 1 && dubai.day == 1 &&
                dubai.hour == 0 && dubai.minute == 30 && dubai.weekday == 5 &&
                dubai.dayOfYear == 1);
  constexpr auto pacific = civilFromUnix(1798749000, -480);
  static_assert(pacific.year == 2026 && pacific.month == 12 && pacific.day == 31 &&
                pacific.hour == 12 && pacific.weekday == 4 && pacific.dayOfYear == 365);
  static_assert(solar_times::wrapMinuteOfDay(-20) == 1420);
  static_assert(solar_times::wrapMinuteOfDay(1500) == 60);

  expectSun(1796716800, 240, 25.2048, 55.2708, at(6, 52), at(17, 29));   // Dubai
  expectSun(1782036000, 120, 52.52, 13.405, at(4, 43), at(21, 33));      // Berlin
  expectSun(1797814800, 660, -33.8688, 151.2093, at(5, 41), at(20, 5));  // Sydney
  expectSun(1774033200, -420, 37.7749, -122.4194, at(7, 12), at(19, 22)); // San Francisco
  expectSun(1774008000, 0, 0.0, 0.0, at(6, 4), at(18, 11));              // equator
  expectSun(1789473600, 0, 64.1466, -21.9426, at(6, 51), at(19, 55));    // Reykjavik

  char out[24];
  // Polar night in Tromso: the clock still works, the sun times are dashes.
  Model polar = clock_face::present(
      {1797850800, encodeSetting(60, false), true, 69.6492, 18.9553});
  assert(polar.timeValid && !polar.sunAvailable && polar.hour == 12);
  clock_face::formatSunTime(polar, true, out, sizeof(out));
  assert(text(out, "--:--"));
  // Midnight sun at the same place in June.
  assert(!clock_face::present(
              {1782036000, encodeSetting(120, false), true, 69.6492, 18.9553})
              .sunAvailable);

  // 24-hour face.
  Model day = clock_face::present(
      {1796716800, encodeSetting(240, false), true, 25.2048, 55.2708});
  assert(day.hour == 12 && day.minute == 0 && day.weekday == 2 && day.day == 8 &&
         day.month == 12);
  clock_face::formatHour(day, out, sizeof(out));
  assert(text(out, "12"));
  clock_face::formatMinute(day, out, sizeof(out));
  assert(text(out, "00"));
  clock_face::formatDate(day, out, sizeof(out));
  assert(text(out, "Tue 8 Dec"));
  using i18n::LanguageId;
  assert(i18n::setActiveLanguage(LanguageId::German));
  clock_face::formatDate(day, out, sizeof(out));
  assert(text(out, "Di 8. Dez"));
  if (board::languages::chinese) {
    assert(i18n::setActiveLanguage(LanguageId::ChineseSimplified));
    clock_face::formatDate(day, out, sizeof(out));
    assert(text(out, "12月8日 周二"));
    assert(i18n::setActiveLanguage(LanguageId::ChineseTraditional));
    clock_face::formatDate(day, out, sizeof(out));
    assert(text(out, "12月8日 週二"));
  }
  assert(i18n::setActiveLanguage(LanguageId::English));
  assert(text(clock_face::suffix(day), ""));
  clock_face::formatSunTime(day, true, out, sizeof(out));
  assert(out[0] == '0' && out[1] == '6' && out[2] == ':');
  clock_face::formatSunTime(day, false, out, sizeof(out));
  assert(out[0] == '1' && out[1] == '7' && out[2] == ':');

  // 12-hour face: no leading zero, midnight and noon read 12.
  Model evening = clock_face::present(
      {1796716800 + 9 * 3600 + 5 * 60, encodeSetting(240, true), true, 25.2048,
       55.2708});
  clock_face::formatHour(evening, out, sizeof(out));
  assert(text(out, "9"));
  clock_face::formatMinute(evening, out, sizeof(out));
  assert(text(out, "05"));
  assert(text(clock_face::suffix(evening), "PM"));
  clock_face::formatSunTime(evening, false, out, sizeof(out));
  assert(out[0] == '5' && out[1] == ':');
  static_assert(clock_face::displayHour(0, true) == 12);
  static_assert(clock_face::displayHour(12, true) == 12);
  static_assert(clock_face::displayHour(13, true) == 1);
  static_assert(clock_face::displayHour(0, false) == 0);
  Model midnight = clock_face::present(
      {1796716800 + 12 * 3600, encodeSetting(240, true), false, 0.0, 0.0});
  assert(midnight.hour == 0 && text(clock_face::suffix(midnight), "AM"));
  assert(midnight.day == 9 && !midnight.sunAvailable);

  // No zone from a phone yet: UTC, labelled, and no sun times even with a fix.
  Model utc = clock_face::present(
      {1796716800, local_time::UNKNOWN, true, 25.2048, 55.2708});
  assert(utc.timeValid && !utc.zoneKnown && utc.hour == 8 && !utc.sunAvailable);
  assert(text(clock_face::suffix(utc), "UTC"));
  // A rejected setting value behaves the same way.
  assert(!clock_face::present({1796716800, 1L << 20, true, 25.2, 55.2}).zoneKnown);

  // An RTC that was never set shows placeholders rather than 1970.
  Model unset = clock_face::present({86400, encodeSetting(240, false), true, 25.2, 55.2});
  assert(!unset.timeValid && !unset.sunAvailable);
  clock_face::formatHour(unset, out, sizeof(out));
  assert(text(out, "--"));
  clock_face::formatMinute(unset, out, sizeof(out));
  assert(text(out, "--"));
  clock_face::formatDate(unset, out, sizeof(out));
  assert(text(out, "Waiting for time"));
  assert(text(clock_face::suffix(unset), ""));

  // Models compare by value so an unchanged minute redraws nothing.
  assert(day == clock_face::present(
                    {1796716800 + 59, encodeSetting(240, false), true, 25.2048,
                     55.2708}));
  assert(day != evening);
  return 0;
}
