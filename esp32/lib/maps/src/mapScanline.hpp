#pragma once

#include <cstdint>

namespace map_scanline {

// Call only for a row crossing a non-horizontal edge. Interpolate with
// integer weights for non-integral intersections. For int16 coordinates the
// weighted sum fits in int32, and a non-integral result is far enough from an
// integer for the original floating-point truncation to agree.
inline int16_t crossingX(int16_t startX, int16_t startY, int16_t endX,
                        int16_t endY, int16_t row) {
  if (startX == endX || row == startY)
    return startX;
  if (row == endY)
    return endX;

  const int32_t deltaY = int32_t(endY) - startY;
  const int32_t fromStart = int32_t(row) - startY;
  const int32_t edgeHeight = deltaY < 0 ? -deltaY : deltaY;
  const int32_t endWeight = deltaY < 0 ? -fromStart : fromStart;
  const int32_t numerator =
      startX * (edgeHeight - endWeight) + endX * endWeight;
  const int32_t crossing = numerator / edgeHeight;
  if (numerator != crossing * edgeHeight)
    return static_cast<int16_t>(crossing);

  // The old expression can round an exact integer slightly toward zero.
  // Keep that convention at these ties so overlapping faces cover the same
  // pixels and the route mask follows the same building boundary.
  return static_cast<int16_t>(
      startX + double(fromStart) / deltaY * (int32_t(endX) - startX));
}

} // namespace map_scanline
