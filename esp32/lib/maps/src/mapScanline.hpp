#pragma once

#include <algorithm>
#include <cstddef>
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

// The same crossing for either direction of the edge. An area walks the bridge
// to each of its holes once in each direction (docs/fmb-v3.md), and the two
// passes have to cancel to the pixel.
inline int16_t edgeCrossingX(int16_t startX, int16_t startY, int16_t endX,
                             int16_t endY, int16_t row) {
  return startY < endY ? crossingX(startX, startY, endX, endY, row)
                       : crossingX(endX, endY, startX, startY, row);
}

// Collects the row's crossings of a closed ring in ascending order. Spans
// between crossings 0-1, 2-3 and so on are inside (even-odd rule). `nodes`
// needs room for one crossing per ring edge.
template <typename Points, typename Nodes>
inline size_t sortedCrossings(const Points &points, int16_t row, Nodes &nodes) {
  size_t count = 0;
  for (size_t index = 0; index + 1 < points.size(); ++index) {
    const auto &start = points[index];
    const auto &end = points[index + 1];
    if ((start.y < row) != (end.y < row))
      nodes[count++] = edgeCrossingX(start.x, start.y, end.x, end.y, row);
  }
  std::sort(nodes.begin(), nodes.begin() + count);
  return count;
}

} // namespace map_scanline
