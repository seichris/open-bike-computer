#pragma once

#include <cstddef>
#include <cstdint>

// Sending a full frame as strips of panel rows, and timing it against the
// panel's own scan. Hardware-free: panel_strip_sender.cpp drives it, and
// test_panel_strip.cpp checks it on the host.
namespace panel_strip {

// Internal memory is the scarce part, and 16 rows were no faster. 4 rows leave
// too little slack for the other work on the live map: some frames were crossed.
// The picture is turned while it is copied, so one 32-byte cache line of a
// logical row holds pixels of 16 panel rows: neighbouring strips share it.
constexpr int kRowsPerStrip = 8;

constexpr int stripCount(int panelRows) {
  return (panelRows + kRowsPerStrip - 1) / kRowsPerStrip;
}

constexpr int rowsInStrip(int strip, int panelRows) {
  const int left = panelRows - strip * kRowsPerStrip;
  return left < kRowsPerStrip ? left : kRowsPerStrip;
}

typedef uint32_t __attribute__((may_alias)) PixelPair;

// The panel takes the high byte of each RGB565 pixel first. Forced inline like
// turnStrip(): a call per pixel pair out of internal memory costs more than the
// copy itself.
__attribute__((always_inline)) inline constexpr uint32_t
swapPairBytes(uint32_t pair) {
  return ((pair & 0x00FF00FFU) << 8) | ((pair >> 8) & 0x00FF00FFU);
}

// Copies panel rows [firstRow, firstRow + rows) of a logical width x height
// picture turned 90 degrees clockwise: panel(x, y) = logical(y, height - 1 - x).
// The strip is `height` pixels wide and ready for the wire. width, height,
// firstRow and rows are even and both buffers are 4-byte aligned.
inline __attribute__((always_inline)) void
turnStrip(const uint16_t *logical, int width, int height, int firstRow,
          int rows, uint16_t *strip) {
  const int pairStride = width / 2;
  for (int y = 0; y < height; y += 2) {
    const auto *upper =
        reinterpret_cast<const PixelPair *>(logical + y * width + firstRow);
    const PixelPair *lower = upper + pairStride;
    uint16_t *out = strip + (height - 2 - y);
    for (int row = 0; row < rows; row += 2) {
      const uint32_t right = swapPairBytes(*upper++);
      const uint32_t left = swapPairBytes(*lower++);
      *reinterpret_cast<PixelPair *>(out) = (left & 0xFFFFU) | (right << 16);
      *reinterpret_cast<PixelPair *>(out + height) =
          (left >> 16) | (right & 0xFFFF0000U);
      out += 2 * height;
    }
  }
}

// The panel raises its tearing-effect (TE) line in the pause between two scans
// and lowers it when the next scan starts.
struct ScanTiming {
  uint32_t riseUs = 0;   // start of the latest pause
  uint32_t periodUs = 0; // 0 until two consecutive rises were seen
  uint32_t pauseUs = 616;
  uint32_t count = 0;
  uint32_t glitches = 0;

  bool usable(uint32_t nowUs) const {
    return periodUs != 0 && nowUs - riseUs < 4 * periodUs;
  }
};

class ScanSignal {
public:
  // Rises closer together than half a scan are noise on the line.
  static constexpr uint32_t kMinimumGapUs = 8000;
  // The CO5300 scans at 60 Hz. A gap outside this range is a rise that was
  // noted late, because a flash write held interrupts back, or a panel that
  // slept. Neither says how long a scan takes.
  static constexpr uint32_t kMinimumPeriodUs = 15000;
  static constexpr uint32_t kMaximumPeriodUs = 18500;
  static constexpr uint32_t kMaximumPauseUs = 4000;

  inline __attribute__((always_inline)) void edge(bool high, uint32_t nowUs) {
    const uint32_t sinceRiseUs = nowUs - timing_.riseUs;
    if (!high) {
      if (timing_.count != 0 && sinceRiseUs < kMaximumPauseUs)
        timing_.pauseUs = sinceRiseUs;
      return;
    }
    if (timing_.count != 0 && sinceRiseUs < kMinimumGapUs) {
      ++timing_.glitches;
      return;
    }
    if (timing_.count != 0 && sinceRiseUs >= kMinimumPeriodUs &&
        sinceRiseUs <= kMaximumPeriodUs)
      timing_.periodUs = sinceRiseUs;
    timing_.riseUs = nowUs;
    ++timing_.count;
  }

  const ScanTiming &timing() const { return timing_; }

private:
  ScanTiming timing_{};
};

// Everything below is relative to `scan`, the moment a scan reads row 0. Scan k
// reads row r at scan + k * period + r * row. A frame shows no tear when scan k
// has left every strip before that strip is written, and scan k + 1 reaches
// every strip after it was written.
struct ScanModel {
  int32_t periodUs = 0;
  float rowUs = 0;
  uint32_t scanUs = 0;

  ScanModel(const ScanTiming &timing, int panelRows)
      : periodUs(static_cast<int32_t>(timing.periodUs)),
        rowUs(static_cast<float>(timing.periodUs - timing.pauseUs) / panelRows),
        scanUs(timing.riseUs + timing.pauseUs) {}
};

struct StartPlan {
  bool aligned = false; // false: no start avoids the scan, begin at once
  uint32_t startUs = 0;
};

// The first moment from nowUs on at which a frame whose strips take stripUs
// each can start without the scan crossing it. Works for a bus slower than the
// scan (the scan runs ahead) and for a faster one (the write chases it).
// The margin covers a frame that takes a little longer than the one before it,
// which stripUs comes from. With 150 us, about 1 frame in 1000 was crossed.
inline StartPlan planStart(const ScanTiming &timing, uint32_t nowUs,
                           int panelRows, uint32_t stripUs,
                           int32_t marginUs = 500) {
  if (!timing.usable(nowUs) || timing.pauseUs >= timing.periodUs)
    return {false, nowUs};
  const ScanModel model(timing, panelRows);
  const int count = stripCount(panelRows);
  int32_t earliest = INT32_MIN;
  int32_t latest = INT32_MAX;
  for (int strip = 0; strip < count; ++strip) {
    const int firstRow = strip * kRowsPerStrip;
    const int endRow = firstRow + rowsInStrip(strip, panelRows);
    const int32_t writeStart = static_cast<int32_t>(strip * stripUs);
    const int32_t low = static_cast<int32_t>(endRow * model.rowUs) -
                        writeStart + marginUs;
    const int32_t high = model.periodUs +
                         static_cast<int32_t>(firstRow * model.rowUs) -
                         writeStart - static_cast<int32_t>(stripUs) - marginUs;
    if (low > earliest)
      earliest = low;
    if (high < latest)
      latest = high;
  }
  if (earliest > latest)
    return {false, nowUs};
  // The window may already be open for the scan before the latest pause.
  int32_t sinceScan = static_cast<int32_t>(nowUs - model.scanUs) +
                      model.periodUs;
  uint32_t scanUs = model.scanUs - model.periodUs;
  while (sinceScan > latest) {
    sinceScan -= model.periodUs;
    scanUs += model.periodUs;
  }
  return {true, sinceScan > earliest ? nowUs : scanUs + earliest};
}

struct StripTimes {
  uint32_t startUs = 0;
  uint32_t endUs = 0;
};

// Whether one complete scan separates the old picture from the new one, from
// the times at which the strips really went out.
inline bool frameIsWhole(const ScanTiming &timing, const StripTimes *strips,
                         int panelRows) {
  if (timing.periodUs == 0 || timing.pauseUs >= timing.periodUs)
    return false;
  const ScanModel model(timing, panelRows);
  const auto floorDivide = [](int32_t value, int32_t by) {
    const int32_t quotient = value / by;
    return value % by < 0 ? quotient - 1 : quotient;
  };
  const int count = stripCount(panelRows);
  int32_t scan = 0;
  for (int strip = 0; strip < count; ++strip) {
    const int firstRow = strip * kRowsPerStrip;
    const int endRow = firstRow + rowsInStrip(strip, panelRows);
    const int32_t start =
        static_cast<int32_t>(strips[strip].startUs - model.scanUs) -
        static_cast<int32_t>(endRow * model.rowUs);
    const int32_t end =
        static_cast<int32_t>(strips[strip].endUs - model.scanUs) -
        static_cast<int32_t>(firstRow * model.rowUs);
    const int32_t before = floorDivide(start, model.periodUs);
    if (strip == 0)
      scan = before;
    if (before != scan || end > (scan + 1) * model.periodUs)
      return false;
  }
  return true;
}

} // namespace panel_strip
