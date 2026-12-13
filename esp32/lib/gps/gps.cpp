/**
 * @file gps.cpp
 * @author Jordi Gauchía (jgauchia@jgauchia.com)
 * @brief  GPS definition and functions
 * @version 0.2.2
 * @date 2025-05
 */

#include "gps.hpp"

Gps gps;
bool isGpsFixed = false;
gps_fix fix;
NMEAGPS GPS;
static portMUX_TYPE gpsRideObservationMux = portMUX_INITIALIZER_UNLOCKED;
static GpsRideObservation hardwareRideObservation;
static GpsRideObservation authenticatedBleRideObservation;
static RidePositionSource selectedRidePositionSource = RidePositionSource::None;

static const char* TAG PROGMEM = "GPS";

Gps::Gps() {}

/**
 * @brief return latitude from GPS or sys env pre-built variable
 * 
 * @return latitude or 0.0 if not defined
 */
double Gps::getLat()
{
  {
    if (fix.valid.location)
      return fix.latitude();
    else
    {
#ifdef DEFAULT_LAT
      return DEFAULT_LAT;
#else
      return 0.0;
#endif
    }
  }
}

/**
 * @brief return longitude from GPS or sys env pre-built variable
 * 
 * @return longitude or 0.0 if not defined
 */
double Gps::getLon()
{
  if (fix.valid.location)
    return fix.longitude();
  else
  {
#ifdef DEFAULT_LON
    return DEFAULT_LON;
#else
    return 0.0;
#endif
  }
}

/**
 * @brief Apply the parsed fix and an interval's satellite table to gpsData
 *
 */
void Gps::getGPSData(const GpsSatelliteSnapshot &satellites,
                     uint32_t capturedAtMs)
{
  GpsRideObservation ride;
  ride.source = RidePositionSource::HardwareNmea;
  ride.capturedAtMs = capturedAtMs;
  ride.fixAvailable = true;
  // NeoGPS orders statuses by increasing accuracy. Estimated and time-only
  // reports are not spatial fixes and must never satisfy the detector's
  // 2D/3D-quality gate.
  ride.fixValid = fix.status >= gps_fix::STATUS_STD;
  presentationSample = {ride.fixValid && static_cast<bool>(fix.valid.location),
                        ride.fixValid && static_cast<bool>(fix.valid.speed),
                        capturedAtMs, RidePositionSource::HardwareNmea};

  // GPS Fix
  if (fix.status != gps_fix::STATUS_NONE)
    isGpsFixed = true;

  // GPS Not fixed
  if (fix.status == gps_fix::STATUS_NONE)
    isGpsFixed = false;

  // Satellite Count
  gpsData.satellites = fix.satellites;

  // Fix Mode
  gpsData.fixMode = fix.status;

  // Altitude
  if (fix.valid.altitude)
    gpsData.altitude = fix.alt.whole;

  // Speed
  if (fix.valid.speed)
  {
    gpsData.speed = (uint16_t)fix.speed_kph();
    presentationSample.speedTenthsKmh = static_cast<uint16_t>(fix.speed_kph() * 10.0F + 0.5F);
    ride.speedAvailable = true;
    ride.speedMetersPerSecond = static_cast<float>(fix.speed_kph()) / 3.6F;
  }

  // Latitude and Longitude
  if (fix.valid.location)
  {
    gpsData.latitude = getLat();
    gpsData.longitude = getLon();
    ride.locationAvailable = true;
    ride.latitude = gpsData.latitude;
    ride.longitude = gpsData.longitude;
  }

  // Heading validity is explicit. A missing/invalid course must never be
  // interpreted as zero/north by navigation presentation.
  gpsData.headingValid = fix.valid.heading;
  if (gpsData.headingValid)
    gpsData.heading = static_cast<uint16_t>(fix.heading()) % 360U;

  // HDOP , PDOP , VDOP
#ifdef GPS_FIX_HDOP
  if (fix.valid.hdop)
  {
    gpsData.hdop = (float)fix.hdop / 1000;
    ride.horizontalUncertaintyAvailable = gpsData.hdop > 0.0F;
    ride.horizontalUncertaintyMeters = gpsData.hdop * 5.0F;
  }
#endif
#ifdef GPS_FIX_PDOP
  if (fix.valid.pdop)
    gpsData.pdop = (float)fix.pdop / 1000;
#endif
#ifdef GPS_FIX_VDOP
  if (fix.valid.vdop)
    gpsData.vdop = (float)fix.vdop / 1000;
#endif

  // Satellite info
#ifdef NMEAGPS_PARSE_SATELLITES
  gpsData.satInView = satellites.count;
#else
  gpsData.satInView = 0;
#endif

  publishHardwareGpsRideObservation(ride);
}

void publishHardwareGpsRideObservation(
    const GpsRideObservation &observation) {
  portENTER_CRITICAL(&gpsRideObservationMux);
  hardwareRideObservation = observation;
  portEXIT_CRITICAL(&gpsRideObservationMux);
}

void publishAuthenticatedBleGpsRideObservation(
    const GpsRideObservation &observation) {
  portENTER_CRITICAL(&gpsRideObservationMux);
  if (gpsRideObservationIsNewerOrEqual(observation,
                                       authenticatedBleRideObservation)) {
    authenticatedBleRideObservation = observation;
  }
  portEXIT_CRITICAL(&gpsRideObservationMux);
}

void clearAuthenticatedBleGpsRideObservation() {
  portENTER_CRITICAL(&gpsRideObservationMux);
  authenticatedBleRideObservation = {};
  if (selectedRidePositionSource == RidePositionSource::AuthenticatedBle)
    selectedRidePositionSource = RidePositionSource::None;
  portEXIT_CRITICAL(&gpsRideObservationMux);
}

GpsRideObservation currentGpsRideObservation(uint32_t nowMs,
                                             uint32_t maximumAgeMs) {
  portENTER_CRITICAL(&gpsRideObservationMux);
  const GpsRideObservation hardware = hardwareRideObservation;
  const GpsRideObservation ble = authenticatedBleRideObservation;
  const RidePositionSource preferred = selectedRidePositionSource;
  portEXIT_CRITICAL(&gpsRideObservationMux);

  const GpsRideObservation selected = selectGpsRideObservation(
      hardware, ble, nowMs, maximumAgeMs, preferred);
  portENTER_CRITICAL(&gpsRideObservationMux);
  selectedRidePositionSource = selected.source;
  portEXIT_CRITICAL(&gpsRideObservationMux);
  return selected;
}
