/**
 * @file gpsMath.hpp
 * @author Jordi Gauchía (jgauchia@jgauchia.com)
 * @brief  Geodesy helpers
 * @version 0.2.2
 * @date 2025-05
 */

#pragma once

#include <Arduino.h>
#include <stdint.h>

#define EARTH_RADIUS 6378137 // Earth Radius

#define DEG2RAD(a) ((a) / (180 / M_PI)) // Convert degrees to radians

double calcCourse(double lat1, double lon1, double lat2, double lon2);
