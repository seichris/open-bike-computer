/**
 * @file gps.hpp
 * @author Jordi Gauchía (jgauchia@jgauchia.com)
 * @brief  GPS definition and functions
 * @version 0.2.2
 * @date 2025-05
 */

#pragma once

#include "gps_ride_observation.hpp"
#include "gps_sample_timing.hpp"
#include <NMEAGPS.h>
#include <Streamers.h>
#include <hal.hpp>

#define DEBUG_PORT Serial
extern gps_fix fix;
extern NMEAGPS GPS;

extern bool isGpsFixed;

/**
 * @brief The parser's satellite table as of one completed interval
 *
 * Copied by the task that parses NMEA, so the task that owns gpsData can
 * apply it without reading the parser while it runs.
 */
struct GpsSatelliteSnapshot {
#ifdef NMEAGPS_PARSE_SATELLITES
  uint8_t count = 0;
  NMEAGPS::satellite_view_t views[NMEAGPS_MAX_SATELLITES];
#endif
};

class Gps {
public:
  Gps();
  double getLat();
  double getLon();
  // Applies the parser's `fix` global and an interval's satellite count to
  // gpsData. Call it only from the task that owns gpsData (the main loop).
  void getGPSData(const GpsSatelliteSnapshot &satellites, uint32_t capturedAtMs);

  struct GPSDATA {
    uint8_t satellites;
    uint8_t fixMode;
    int16_t altitude;
    uint16_t speed;
    uint32_t distanceTraveled;
    uint32_t elapsedSeconds;
    uint32_t routeRemaining;
    bool hasRouteRemaining;
    double latitude;
    double longitude;
    uint16_t heading;
    bool headingValid;
    float hdop;
    float pdop;
    float vdop;
    uint8_t satInView;
  } gpsData{};
  GpsSampleTiming presentationSample{};
};
