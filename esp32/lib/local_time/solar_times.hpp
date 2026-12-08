#pragma once

#include <cmath>
#include <cstdint>

// Sunrise and sunset from the NOAA solar calculator equations (Meeus, low
// precision). The result is within about a minute outside the polar regions,
// which is what a clock face needs; it runs once a minute at most, so double
// precision on the soft-float path is not a concern.
namespace solar_times {

struct Result {
  bool available = false;       // false during polar day and polar night
  int32_t sunriseUtcMinutes = 0; // minutes after 00:00 UTC of the given date;
  int32_t sunsetUtcMinutes = 0;  // may fall outside 0...1439 far from Greenwich
};

constexpr int32_t wrapMinuteOfDay(int32_t minutes) {
  const int32_t wrapped = minutes % 1440;
  return wrapped < 0 ? wrapped + 1440 : wrapped;
}

// `epochDay` is the local calendar date as whole days since 1970-01-01.
inline Result compute(int32_t epochDay, double latitudeDeg,
                      double longitudeDeg) {
  constexpr double pi = 3.14159265358979323846;
  constexpr double radians = pi / 180.0;
  // Refraction and the solar radius put the centre 0.833 degrees below the
  // horizon at the moment the upper limb appears.
  constexpr double zenith = 90.833 * radians;
  if (!(latitudeDeg >= -90.0) || !(latitudeDeg <= 90.0) ||
      !(longitudeDeg >= -180.0) || !(longitudeDeg <= 180.0))
    return {};

  const double latitude = latitudeDeg * radians;
  // Evaluate each event near its own instant: declination moves up to 0.4
  // degrees a day around the equinoxes, minutes of sunrise at high latitude.
  const auto event = [&](bool rising, double &utcMinutes) {
    const double utcHour = (rising ? 6.0 : 18.0) - longitudeDeg / 15.0;
    const double julianDay = 2440587.5 + epochDay + utcHour / 24.0;
    const double t = (julianDay - 2451545.0) / 36525.0;
    const double meanLongitude =
        std::fmod(280.46646 + t * (36000.76983 + 0.0003032 * t), 360.0) *
        radians;
    const double meanAnomaly =
        (357.52911 + t * (35999.05029 - 0.0001537 * t)) * radians;
    const double eccentricity =
        0.016708634 - t * (0.000042037 + 0.0000001267 * t);
    const double centre =
        std::sin(meanAnomaly) * (1.914602 - t * (0.004817 + 0.000014 * t)) +
        std::sin(2 * meanAnomaly) * (0.019993 - 0.000101 * t) +
        std::sin(3 * meanAnomaly) * 0.000289;
    const double node = (125.04 - 1934.136 * t) * radians;
    const double apparentLongitude =
        meanLongitude + (centre - 0.00569 - 0.00478 * std::sin(node)) * radians;
    const double obliquity =
        (23.0 +
         (26.0 + (21.448 - t * (46.815 + t * (0.00059 - t * 0.001813))) / 60.0) /
             60.0 +
         0.00256 * std::cos(node)) *
        radians;
    const double declination =
        std::asin(std::sin(obliquity) * std::sin(apparentLongitude));
    const double y = std::tan(obliquity / 2) * std::tan(obliquity / 2);
    const double equationOfTime =
        4.0 / radians *
        (y * std::sin(2 * meanLongitude) -
         2 * eccentricity * std::sin(meanAnomaly) +
         4 * eccentricity * y * std::sin(meanAnomaly) *
             std::cos(2 * meanLongitude) -
         0.5 * y * y * std::sin(4 * meanLongitude) -
         1.25 * eccentricity * eccentricity * std::sin(2 * meanAnomaly));
    const double cosHourAngle =
        std::cos(zenith) / (std::cos(latitude) * std::cos(declination)) -
        std::tan(latitude) * std::tan(declination);
    if (!(cosHourAngle >= -1.0) || !(cosHourAngle <= 1.0))
      return false;
    const double hourAngleDeg = std::acos(cosHourAngle) / radians;
    utcMinutes = 720.0 -
                 4.0 * (longitudeDeg + (rising ? hourAngleDeg : -hourAngleDeg)) -
                 equationOfTime;
    return true;
  };

  double sunrise = 0.0, sunset = 0.0;
  if (!event(true, sunrise) || !event(false, sunset))
    return {};
  return {true, static_cast<int32_t>(std::lround(sunrise)),
          static_cast<int32_t>(std::lround(sunset))};
}

} // namespace solar_times
