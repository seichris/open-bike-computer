#pragma once

#include <cstddef>
#include <cstdint>

// How stored map areas (parks, water, land use) are picked and ordered for
// drawing. Kept free of the renderer so host tests cover the exact rules.
namespace map_area_drawing {

// True if the block's edge may have cut the area. Such a piece says nothing
// about the size of the lake or park it belongs to.
constexpr bool reachesBlockEdge(int32_t minX, int32_t minY, int32_t maxX,
                                int32_t maxY, int32_t blockSize) {
  // Older packages stop one unit short of the east edge.
  return minX <= 0 || minY <= 0 || maxX >= blockSize - 1 ||
         maxY >= blockSize - 1;
}

// The detail level's size limit, for whole areas only.
constexpr bool tooSmallToDraw(int32_t width, int32_t height,
                              uint8_t minimumSize, bool cutByBlockEdge) {
  return minimumSize != 0 && !cutByBlockEdge &&
         int64_t(width) * height < int32_t(minimumSize) * minimumSize;
}

// Calls draw(index) for every area listed in the visible grid cells, in stored
// order. Producers store an area after everything it must cover, so walking the
// cells directly would let a park paint over a lake that starts outside it.
// `reached` needs `areaCount` zeroed entries. Stops when draw returns false.
template <typename Grid, typename Reached, typename Draw>
bool drawVisibleAreas(const Grid &grid, int gridSize, int minCellX,
                      int maxCellX, int minCellY, int maxCellY,
                      size_t areaCount, Reached &reached, Draw &&draw) {
  for (int cellY = minCellY; cellY <= maxCellY; ++cellY) {
    for (int cellX = minCellX; cellX <= maxCellX; ++cellX) {
      const size_t cell = size_t(cellY) * gridSize + cellX;
      if (cell >= grid.size())
        continue;
      for (const uint16_t index : grid[cell]) {
        if (index < areaCount)
          reached[index] = 1;
      }
    }
  }
  for (size_t index = 0; index < areaCount; ++index) {
    if (reached[index] && !draw(index))
      return false;
  }
  return true;
}

} // namespace map_area_drawing
