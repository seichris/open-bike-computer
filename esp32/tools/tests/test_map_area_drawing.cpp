#include "../../lib/maps/src/mapAreaDrawing.hpp"
#include "../../lib/maps/src/mapScanline.hpp"

#include <cassert>
#include <cmath>
#include <cstdint>
#include <random>
#include <vector>

namespace {

struct Point {
  int16_t x;
  int16_t y;
};
using Ring = std::vector<Point>;

constexpr int kSize = 160;
constexpr uint8_t kNone = 0;
constexpr uint8_t kPark = 1;
constexpr uint8_t kWater = 2;
using Canvas = std::vector<uint8_t>;

// The renderer's fill, on the crossings it uses.
void fill(Canvas &canvas, const Ring &ring, uint8_t color) {
  std::vector<int16_t> nodes(ring.size());
  for (int16_t row = 0; row < kSize; ++row) {
    const size_t count = map_scanline::sortedCrossings(ring, row, nodes);
    assert(count % 2 == 0);
    for (size_t index = 0; index + 1 < count; index += 2)
      for (int x = std::max<int>(0, nodes[index]);
           x < std::min<int>(kSize, nodes[index + 1]); ++x)
        canvas[row * kSize + x] = color;
  }
}

Ring transformed(const Ring &ring, double angle, double scale) {
  Ring result;
  for (const auto point : ring) {
    const double x = point.x - 80, y = point.y - 80;
    result.push_back(
        {int16_t(std::floor(80 + scale * (x * std::cos(angle) - y * std::sin(angle)) + 0.5)),
         int16_t(std::floor(80 + scale * (x * std::sin(angle) + y * std::cos(angle)) + 0.5))});
  }
  return result;
}

// A lake whose ring walks out to two islands and back, as producers store it.
const Ring kShore{{20, 60}, {60, 40}, {110, 45}, {140, 80}, {105, 115}, {50, 110}, {20, 60}};
const Ring kFirst{{50, 70}, {62, 70}, {62, 84}, {50, 84}, {50, 70}};
const Ring kSecond{{90, 66}, {104, 74}, {92, 90}, {90, 66}};

Ring joinedLake() {
  Ring lake{kShore[0]};
  lake.insert(lake.end(), kFirst.begin(), kFirst.end() - 1);
  // The second island hangs off the first one.
  lake.push_back(kFirst[0]);
  lake.insert(lake.end(), kSecond.begin(), kSecond.end());
  lake.push_back(kFirst[0]);
  lake.insert(lake.end(), kShore.begin(), kShore.end());
  return lake;
}

void testBridgesNeverShow() {
  for (int step = 0; step < 720; ++step) {
    const double angle = step * 0.0087266, scale = 0.3 + (step % 11) * 0.12;
    const Ring lake = transformed(joinedLake(), angle, scale);
    Canvas joined(kSize * kSize, kPark), layered(kSize * kSize, kPark);
    fill(joined, lake, kWater);
    // Even-odd by hand: shore minus islands, with no bridge anywhere.
    Canvas shore(kSize * kSize, kNone), islands(kSize * kSize, kNone);
    fill(shore, transformed(kShore, angle, scale), 1);
    fill(islands, transformed(kFirst, angle, scale), 1);
    fill(islands, transformed(kSecond, angle, scale), 1);
    for (size_t pixel = 0; pixel < joined.size(); ++pixel)
      if (shore[pixel] && !islands[pixel])
        layered[pixel] = kWater;
    assert(joined == layered);
  }
}

void testCrossingsIgnoreEdgeDirection() {
  std::mt19937 generator(7);
  std::uniform_int_distribution<int> coordinate(-700, 1400);
  int directional = 0;
  for (int i = 0; i < 200000; ++i) {
    const int16_t x0 = coordinate(generator), y0 = coordinate(generator);
    const int16_t x1 = coordinate(generator), y1 = coordinate(generator);
    if (y0 == y1)
      continue;
    const int16_t row = std::uniform_int_distribution<int>(
        std::min(y0, y1) + 1, std::max(y0, y1))(generator);
    assert(map_scanline::edgeCrossingX(x0, y0, x1, y1, row) ==
           map_scanline::edgeCrossingX(x1, y1, x0, y0, row));
    directional += map_scanline::crossingX(x0, y0, x1, y1, row) !=
                   map_scanline::crossingX(x1, y1, x0, y0, row);
  }
  // The plain formula does depend on direction, so the wrapper matters.
  assert(directional > 0);
}

void testStoredOrderDecidesWhatCoversWhat() {
  // The park (0) is stored first. The lake (1) starts in an earlier grid cell
  // than the park, so walking the cells would draw it first and lose it.
  std::vector<std::vector<uint16_t>> grid(16 * 16);
  grid[0] = {1};
  grid[1] = {1, 0};
  grid[16] = {1, 0};
  grid[17] = {0, 2};
  grid[200] = {3, 1};
  std::vector<uint16_t> drawn;
  std::vector<uint8_t> reached(4, 0);
  assert(map_area_drawing::drawVisibleAreas(
      grid, 16, 0, 1, 0, 1, 4, reached, [&](size_t index) {
        drawn.push_back(uint16_t(index));
        return true;
      }));
  assert((drawn == std::vector<uint16_t>{0, 1, 2}));

  drawn.clear();
  std::vector<uint8_t> again(4, 0);
  assert(!map_area_drawing::drawVisibleAreas(
      grid, 16, 0, 1, 0, 1, 4, again, [&](size_t index) {
        drawn.push_back(uint16_t(index));
        return index != 1;
      }));
  assert((drawn == std::vector<uint16_t>{0, 1}));

  // Corrupt indices and cells outside the grid are ignored.
  grid[0] = {9};
  std::vector<uint8_t> small(2, 0);
  assert(map_area_drawing::drawVisibleAreas(
      grid, 16, 0, 20, 0, 20, 2, small, [](size_t) { return true; }));
}

void testOnlyWholeAreasAreJudgedBySize() {
  using namespace map_area_drawing;
  constexpr int32_t block = 4096;
  assert(!reachesBlockEdge(1, 1, 4094, 4094, block));
  assert(reachesBlockEdge(0, 900, 40, 940, block));
  assert(reachesBlockEdge(900, 0, 940, 40, block));
  assert(reachesBlockEdge(4000, 900, 4096, 940, block));
  assert(reachesBlockEdge(4000, 900, 4095, 940, block));
  assert(reachesBlockEdge(900, 4000, 940, 4096, block));

  assert(tooSmallToDraw(23, 24, 24, false));
  assert(!tooSmallToDraw(24, 24, 24, false));
  assert(!tooSmallToDraw(4, 200, 24, false));
  assert(!tooSmallToDraw(2, 2, 24, true));
  assert(!tooSmallToDraw(1, 1, 0, false));
  // Close to the camera an area can span the whole projected range.
  assert(!tooSmallToDraw(65535, 65535, 24, false));
}

} // namespace

int main() {
  testBridgesNeverShow();
  testCrossingsIgnoreEdgeDirection();
  testStoredOrderDecidesWhatCoversWhat();
  testOnlyWholeAreasAreJudgedBySize();
  return 0;
}
