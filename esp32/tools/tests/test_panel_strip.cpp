#include "../../lib/panel/panel_strip.hpp"

#include <algorithm>
#include <cassert>
#include <cstdint>
#include <initializer_list>
#include <vector>

using namespace panel_strip;

namespace {

constexpr int kSide = 466;
constexpr uint32_t kPeriodUs = 16650;
constexpr uint32_t kPauseUs = 616;

uint16_t swapped(uint16_t pixel) {
  return static_cast<uint16_t>(pixel << 8 | pixel >> 8);
}

void checkTurn(int width, int height) {
  std::vector<uint32_t> storage(static_cast<size_t>(width) * height / 2);
  auto *logical = reinterpret_cast<uint16_t *>(storage.data());
  for (int i = 0; i < width * height; ++i)
    logical[i] = static_cast<uint16_t>(i * 40503U + 7U);

  constexpr uint16_t kGuard = 0xA55A;
  std::vector<uint32_t> stripStorage(
      static_cast<size_t>(height) * kRowsPerStrip / 2 + 1);
  auto *strip = reinterpret_cast<uint16_t *>(stripStorage.data());
  int covered = 0;
  for (int index = 0; index < stripCount(width); ++index) {
    const int firstRow = index * kRowsPerStrip;
    const int rows = rowsInStrip(index, width);
    strip[height * rows] = kGuard;
    turnStrip(logical, width, height, firstRow, rows, strip);
    for (int row = 0; row < rows; ++row)
      for (int x = 0; x < height; ++x)
        // The turn my_disp_flush() makes: logical (x, y) lands on panel
        // (height - 1 - y, x).
        assert(strip[row * height + x] ==
               swapped(logical[(height - 1 - x) * width + firstRow + row]));
    assert(strip[height * rows] == kGuard);
    // While memory is short, a strip goes out in pieces of two rows.
    std::vector<uint32_t> pieceStorage(height);
    auto *piece = reinterpret_cast<uint16_t *>(pieceStorage.data());
    for (int row = 0; row < rows; row += 2) {
      turnStrip(logical, width, height, firstRow + row, 2, piece);
      assert(std::equal(piece, piece + 2 * height, strip + row * height));
    }
    covered += rows;
  }
  assert(covered == width);
}

ScanTiming steadyScan(uint32_t firstRiseUs = 1000000) {
  ScanSignal signal;
  for (uint32_t i = 0; i < 3; ++i) {
    signal.edge(true, firstRiseUs + i * kPeriodUs);
    signal.edge(false, firstRiseUs + i * kPeriodUs + kPauseUs);
  }
  return signal.timing();
}

void checkSignal() {
  ScanTiming timing = steadyScan();
  assert(timing.count == 3 && timing.glitches == 0);
  assert(timing.periodUs == kPeriodUs && timing.pauseUs == kPauseUs);
  assert(timing.usable(timing.riseUs + kPeriodUs));
  // A silent line stops being usable instead of being waited on.
  assert(!timing.usable(timing.riseUs + 5 * kPeriodUs));
  assert(!ScanTiming{}.usable(10));

  ScanSignal signal;
  signal.edge(false, 5); // a fall before any rise says nothing
  assert(signal.timing().pauseUs == ScanTiming{}.pauseUs);
  signal.edge(true, 1000);
  signal.edge(true, 1300); // noise right after a rise
  assert(signal.timing().glitches == 1 && signal.timing().periodUs == 0);
  signal.edge(true, 1000 + kPeriodUs);
  assert(signal.timing().periodUs == kPeriodUs);
  signal.edge(true, 1000 + kPeriodUs + 900000); // the panel slept
  assert(signal.timing().periodUs == kPeriodUs);
  assert(signal.timing().riseUs == 1000 + kPeriodUs + 900000);

  // A rise noted late makes one gap long and the next one short. Both move the
  // phase, and neither changes the period.
  const uint32_t steadyUs = 1000 + kPeriodUs + 900000;
  signal.edge(true, steadyUs + kPeriodUs + 5000);
  assert(signal.timing().periodUs == kPeriodUs);
  signal.edge(true, steadyUs + 2 * kPeriodUs);
  assert(signal.timing().periodUs == kPeriodUs);
  assert(signal.timing().riseUs == steadyUs + 2 * kPeriodUs);
  assert(signal.timing().glitches == 1);

  // The microsecond clock wraps after 71 minutes.
  timing = steadyScan(UINT32_MAX - kPeriodUs - 100);
  assert(timing.periodUs == kPeriodUs && timing.glitches == 0);
}

std::vector<StripTimes> steadyFrame(uint32_t startUs, uint32_t stripUs) {
  std::vector<StripTimes> strips(stripCount(kSide));
  for (size_t i = 0; i < strips.size(); ++i)
    strips[i] = {startUs + static_cast<uint32_t>(i) * stripUs,
                 startUs + static_cast<uint32_t>(i + 1) * stripUs};
  return strips;
}

void checkPlan(uint32_t stripUs, uint32_t worstWaitUs, uint32_t firstRiseUs) {
  const ScanTiming timing = steadyScan(firstRiseUs);
  uint32_t longestWaitUs = 0;
  for (uint32_t offset = 0; offset < 2 * kPeriodUs; offset += 37) {
    const uint32_t nowUs = timing.riseUs + offset;
    const StartPlan plan = planStart(timing, nowUs, kSide, stripUs);
    assert(plan.aligned);
    const uint32_t waitUs = plan.startUs - nowUs;
    if (waitUs > longestWaitUs)
      longestWaitUs = waitUs;
    // Every planned start is clean, and stays clean when it slips a little.
    for (uint32_t slipUs : {0U, 450U})
      assert(frameIsWhole(timing,
                          steadyFrame(plan.startUs + slipUs, stripUs).data(),
                          kSide));
  }
  assert(longestWaitUs > 0 && longestWaitUs <= worstWaitUs);

  // Free-running frames do tear, or the check would prove nothing.
  int torn = 0;
  for (uint32_t offset = 0; offset < kPeriodUs; offset += 37)
    torn += !frameIsWhole(timing,
                          steadyFrame(timing.riseUs + offset, stripUs).data(),
                          kSide);
  assert(torn > 0);
}

} // namespace

int main() {
  static_assert(kRowsPerStrip == 8); // the times below are for 8 rows
  static_assert(stripCount(466) == 59 && rowsInStrip(58, 466) == 2);
  static_assert(rowsInStrip(0, 466) == 8 && stripCount(16) == 2);
  static_assert(swapPairBytes(0x11223344U) == 0x22114433U);
  checkTurn(kSide, kSide);
  checkTurn(34, 20); // unequal sides catch swapped strides
  checkSignal();

  // 8 rows of 466 pixels need 373 us at 40 MHz. The board took 400. A faster
  // bus chases the scan instead of running ahead of it.
  for (const uint32_t firstRiseUs : {1000000U, UINT32_MAX - 3 * kPeriodUs}) {
    checkPlan(373, 8000, firstRiseUs);
    checkPlan(400, 11000, firstRiseUs);
    checkPlan(466, 14000, firstRiseUs);
    checkPlan(187, 7000, firstRiseUs);
  }

  const ScanTiming timing = steadyScan();
  // No start is clean when a frame lasts longer than two scans.
  const StartPlan slow = planStart(timing, timing.riseUs + 10, kSide, 600);
  assert(!slow.aligned && slow.startUs == timing.riseUs + 10);
  // Nor is one planned without a signal.
  assert(!planStart(ScanTiming{}, 77, kSide, 373).aligned);
  assert(!planStart(timing, timing.riseUs + 5 * kPeriodUs, kSide, 373).aligned);

  // One strip delayed until the scan has passed it twice is a tear.
  auto strips = steadyFrame(
      planStart(timing, timing.riseUs, kSide, 373).startUs, 373);
  assert(frameIsWhole(timing, strips.data(), kSide));
  strips[24].endUs += kPeriodUs;
  assert(!frameIsWhole(timing, strips.data(), kSide));
  assert(!frameIsWhole(ScanTiming{}, strips.data(), kSide));
}
