// Host stand-in for NeoGPS's <NMEAGPS.h> (render harness): gps.hpp names the
// parser types; no screen parses NMEA. NMEAGPS_PARSE_SATELLITES stays unset.
#pragma once
struct gps_fix {};
class NMEAGPS {};
