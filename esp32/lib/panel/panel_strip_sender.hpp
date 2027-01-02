#pragma once

#include <cstddef>
#include <cstdint>

// Sends full frames to a panel that is mounted a quarter turn from the UI (the
// 1.75-inch). Each strip of panel rows is turned out of PSRAM into a small
// internal buffer while the strip before it is on its way, and the frame starts
// at a moment when the panel's own scan does not cross it. panel_strip.hpp
// holds the arithmetic. docs/display-transfer.md holds the measurements.
namespace panel_strip_sender {

struct FrameTimes {
  uint32_t turnUs = 0; // turning strips, mostly while others are being sent
  uint32_t sendUs = 0; // first pixel to last pixel
};

// Adds the strip device beside the display library's own one, which must share
// the bus. Call once, after the panel is on. False: out of memory.
bool begin();

// Sends one logical frame and returns when the panel has all of it. The caller
// holds the display power lock.
FrameTimes sendFrame(const uint16_t *logical);

// The strips keep 14.6 KiB of internal DMA memory for good. A map upload can
// borrow this much of it for its SD card writes; frames go out in smaller,
// slower pieces meanwhile. Freeing it instead would leave the heap in pieces.
constexpr size_t kLendableBytes = 8192;

// From any task. Null: nothing to lend. Waits for a frame on its way.
uint8_t *lendMemory();
void takeMemoryBack();

} // namespace panel_strip_sender
