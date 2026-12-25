#if defined(WAVESHARE_AMOLED_175)
#include "panel_strip_sender.hpp"

#include "../board/board.hpp"
#include "WAVESHARE_AMOLED_175.hpp"
#include "panel_send_gate.hpp"
#include "panel_strip.hpp"

#include <Arduino.h>
#include <Arduino_GFX_Library.h>
#include <algorithm>
#include <driver/spi_master.h>
#include <esp_heap_caps.h>
#include <esp_pm.h>
#include <esp_timer.h>
#include <hal/spi_ll.h>
#include <soc/gpio_reg.h>

namespace panel_strip_sender {
namespace {

constexpr int kSide = board::display::width;
static_assert(board::display::width == board::display::height &&
                  kSide % 2 == 0,
              "the strips turn a square, even-sided picture");
static_assert(board::display::cs < 32 && board::display::tearingEffect < 32,
              "both pins are reached through the first GPIO register");

constexpr int kStrips = panel_strip::stripCount(kSide);
constexpr size_t kRowBytes = static_cast<size_t>(kSide) * sizeof(uint16_t);
constexpr size_t kStripBytes = kRowBytes * panel_strip::kRowsPerStrip;

// The strips take turns in the buffers of one block that stays allocated.
struct Layout {
  size_t offset;
  int buffers;
  int rows; // a strip goes out in pieces of this many rows
};
constexpr Layout kWhole = {0, 2, panel_strip::kRowsPerStrip};
constexpr Layout kWhileLent = {kLendableBytes, 3, 2};
constexpr int kMostBuffers = 3;
constexpr size_t kBlockBytes = kWhole.buffers * kStripBytes;
static_assert(kWhileLent.offset + kWhileLent.buffers * kWhileLent.rows *
                                      kRowBytes <=
              kBlockBytes);

// The panel's rated clock, four data lines, 16 bits per pixel.
constexpr int kClockHz = 40 * 1000 * 1000;
constexpr uint32_t kStripWireUs = kStripBytes * 2 / (kClockHz / 1000000);

// "Write memory continue" on four data lines, as the display library sends it.
constexpr uint16_t kPixelCommand = 0x32;
constexpr uint64_t kPixelAddress = 0x003C00;
constexpr uint8_t kTearingEffectOn = 0x35;

constexpr uint32_t kSignalWaitMs = 60;
constexpr uint32_t kSignalRetryMs = 30000;
constexpr int kMostResends = 4;

spi_device_handle_t device = nullptr;
// The loop task sleeps between strips. Without this lock the CPU drops to
// 80 MHz each time, and the changes back cost more than the strip has to spare.
esp_pm_lock_handle_t fullSpeed = nullptr;
uint8_t *block = nullptr;
// Held while a frame goes out, so the block is only lent between two frames.
SemaphoreHandle_t blockMutex = nullptr;
bool lent = false;
spi_transaction_t transactions[kMostBuffers];
uint32_t stripUs = kStripWireUs;

portMUX_TYPE scanMux = portMUX_INITIALIZER_UNLOCKED;
panel_strip::ScanSignal scanSignal;
bool signalMissing = false;
uint32_t signalRetryAtMs = 0;

// Written by the SPI interrupt, read after the frame's last strip.
panel_strip::StripTimes stripTimes[kStrips];
volatile bool stripStarved[kStrips];
// In a transaction's user value, beside the strip: not the strip's first piece.
constexpr uintptr_t kLaterPiece = 0x100;
static_assert(kStrips <= 0x100);

inline uint32_t IRAM_ATTR nowUs() {
  return static_cast<uint32_t>(esp_timer_get_time());
}

void IRAM_ATTR onTearingEffect(void *) {
  const bool high =
      (REG_READ(GPIO_IN_REG) >> board::display::tearingEffect) & 1U;
  const uint32_t at = nowUs();
  portENTER_CRITICAL_ISR(&scanMux);
  scanSignal.edge(high, at);
  portEXIT_CRITICAL_ISR(&scanMux);
}

panel_strip::ScanTiming scanTiming() {
  portENTER_CRITICAL(&scanMux);
  const panel_strip::ScanTiming timing = scanSignal.timing();
  portEXIT_CRITICAL(&scanMux);
  return timing;
}

// The library's device drives chip select by hand, so this one does too.
void IRAM_ATTR stripStarting(spi_transaction_t *transaction) {
  const auto piece = reinterpret_cast<uintptr_t>(transaction->user);
  if ((piece & kLaterPiece) == 0) {
    stripTimes[piece].startUs = nowUs();
    stripStarved[piece] = false;
  }
  spi_ll_outfifo_empty_clr(&GPSPI2);
  REG_WRITE(GPIO_OUT_W1TC_REG, 1U << board::display::cs);
}

void IRAM_ATTR stripSent(spi_transaction_t *transaction) {
  REG_WRITE(GPIO_OUT_W1TS_REG, 1U << board::display::cs);
  const auto strip =
      reinterpret_cast<uintptr_t>(transaction->user) & ~kLaterPiece;
  stripTimes[strip].endUs = nowUs();
  // Set when DMA fell behind the bus: the panel got the right number of
  // pixels, but not all of them ours.
  if (GPSPI2.dma_int_raw.outfifo_empty_err)
    stripStarved[strip] = true;
}

void __attribute__((noinline, optimize("O3")))
turnStrip(const uint16_t *logical, int firstRow, int rows, uint16_t *out) {
  panel_strip::turnStrip(logical, kSide, kSide, firstRow, rows, out);
}

void enableTearingEffect() {
  bus->beginWrite();
  bus->writeC8D8(kTearingEffectOn, 0x00);
  bus->endWrite();
}

// The panel forgets the setting while it sleeps, so ask again when the line
// went quiet. A panel that never answers costs one wait per retry and is
// otherwise written without waiting for its scan.
bool scanSignalUsable() {
  if (scanTiming().usable(nowUs())) {
    signalMissing = false;
    return true;
  }
  if (signalMissing && static_cast<int32_t>(millis() - signalRetryAtMs) < 0)
    return false;
  enableTearingEffect();
  for (uint32_t waited = 0; waited < kSignalWaitMs; ++waited) {
    delay(1);
    if (scanTiming().usable(nowUs())) {
      signalMissing = false;
      return true;
    }
  }
  signalMissing = true;
  signalRetryAtMs = millis() + kSignalRetryMs;
  Serial.println("CO5300: no tearing-effect signal; frames are not aligned");
  return false;
}

void waitForScan() {
  // Read the signal before the clock: a pulse between the two would otherwise
  // lie in the future and look like a line that went quiet.
  const panel_strip::ScanTiming timing = scanTiming();
  const uint32_t beganUs = nowUs();
  const panel_strip::StartPlan plan =
      panel_strip::planStart(timing, beganUs, kSide, stripUs);
  if (!plan.aligned)
    return;
  const int32_t remainingUs = static_cast<int32_t>(plan.startUs - beganUs);
  if (remainingUs > 2000)
    vTaskDelay(pdMS_TO_TICKS((remainingUs - 1000) / 1000));
  // Early enough for the map renderer to reach its next checkpoint.
  panel_send_gate::sending.store(true, std::memory_order_release);
  while (static_cast<int32_t>(plan.startUs - nowUs()) > 0) {
  }
}

void collectStrip() {
  spi_transaction_t *finished = nullptr;
  ESP_ERROR_CHECK(
      spi_device_get_trans_result(device, &finished, portMAX_DELAY));
}

// Returns the time spent turning.
uint32_t sendStrips(const uint16_t *logical, int first, int end, bool synced) {
  const int firstRow = first * panel_strip::kRowsPerStrip;
  const int endRow = std::min(end * panel_strip::kRowsPerStrip, kSide);
  const Layout layout = lent ? kWhileLent : kWhole;
  gfx->startWrite();
  gfx->writeAddrWindow(0, firstRow, kSide, endRow - firstRow);
  gfx->endWrite();

  uint32_t turnUs = 0;
  ESP_ERROR_CHECK(spi_device_acquire_bus(device, portMAX_DELAY));
  int inFlight = 0;
  int slot = 0;
  for (int row = firstRow; row < endRow;) {
    if (inFlight == layout.buffers) {
      collectStrip();
      --inFlight;
    }
    const int strip = row / panel_strip::kRowsPerStrip;
    const int stripRow = strip * panel_strip::kRowsPerStrip;
    const int rows = std::min(
        layout.rows, stripRow + panel_strip::rowsInStrip(strip, kSide) - row);
    auto *buffer = reinterpret_cast<uint16_t *>(
        block + layout.offset + slot * layout.rows * kRowBytes);
    const uint32_t turningUs = nowUs();
    turnStrip(logical, row, rows, buffer);
    turnUs += nowUs() - turningUs;
    if (row == firstRow) {
      if (synced)
        waitForScan();
      panel_send_gate::sending.store(true, std::memory_order_release);
      ESP_ERROR_CHECK(esp_pm_lock_acquire(fullSpeed));
    }

    spi_transaction_t &transaction = transactions[slot];
    transaction = {};
    transaction.flags = SPI_TRANS_MODE_QIO;
    transaction.cmd = kPixelCommand;
    transaction.addr = kPixelAddress;
    transaction.length = kRowBytes * rows * 8;
    transaction.tx_buffer = buffer;
    transaction.user = reinterpret_cast<void *>(
        static_cast<uintptr_t>(strip) | (row == stripRow ? 0 : kLaterPiece));
    ESP_ERROR_CHECK(
        spi_device_queue_trans(device, &transaction, portMAX_DELAY));
    ++inFlight;
    slot = (slot + 1) % layout.buffers;
    row += rows;
  }
  while (inFlight-- > 0)
    collectStrip();
  ESP_ERROR_CHECK(esp_pm_lock_release(fullSpeed));
  panel_send_gate::sending.store(false, std::memory_order_release);
  spi_device_release_bus(device);
  return turnUs;
}

#if FIRMWARE_DIAGNOSTICS
void report(const FrameTimes &times, int starved) {
  constexpr uint32_t kReportMs = 30000;
  static uint32_t frames = 0, torn = 0, starvedStrips = 0, lastMs = 0;
  static uint32_t lentFrames = 0;
  static uint64_t turnUs = 0, sendUs = 0;
  const panel_strip::ScanTiming timing = scanTiming();
  ++frames;
  // Without the signal nothing is known, so nothing is counted.
  torn += timing.usable(nowUs()) &&
          !panel_strip::frameIsWhole(timing, stripTimes, kSide);
  starvedStrips += starved;
  lentFrames += lent;
  turnUs += times.turnUs;
  sendUs += times.sendUs;
  if (millis() - lastMs < kReportMs)
    return;
  lastMs = millis();
  Serial.printf("DISPLAY_STRIPS schema=1 frames=%lu lent=%lu torn=%lu "
                "starved=%lu turnUs=%lu sendUs=%lu signal=%s periodUs=%lu glitches=%lu\n",
                static_cast<unsigned long>(frames),
                static_cast<unsigned long>(lentFrames),
                static_cast<unsigned long>(torn),
                static_cast<unsigned long>(starvedStrips),
                static_cast<unsigned long>(turnUs / frames),
                static_cast<unsigned long>(sendUs / frames),
                timing.usable(nowUs()) ? "present" : "quiet",
                static_cast<unsigned long>(timing.periodUs),
                static_cast<unsigned long>(timing.glitches));
  frames = torn = starvedStrips = lentFrames = 0;
  turnUs = sendUs = 0;
}
#endif

} // namespace

bool begin() {
  blockMutex = xSemaphoreCreateMutex();
  block = static_cast<uint8_t *>(heap_caps_aligned_alloc(
      16, kBlockBytes, MALLOC_CAP_DMA | MALLOC_CAP_INTERNAL));
  if (blockMutex == nullptr || block == nullptr)
    return false;
  if (esp_pm_lock_create(ESP_PM_CPU_FREQ_MAX, 0, "strips", &fullSpeed) !=
      ESP_OK)
    return false;
  spi_device_interface_config_t config{};
  config.command_bits = 8;
  config.address_bits = 24;
  config.mode = 0;
  config.clock_source = SPI_CLK_SRC_DEFAULT;
  config.clock_speed_hz = kClockHz;
  config.spics_io_num = -1;
  config.flags = SPI_DEVICE_HALFDUPLEX;
  config.queue_size = kMostBuffers;
  config.pre_cb = stripStarting;
  config.post_cb = stripSent;
  if (spi_bus_add_device(ESP32QSPI_SPI_HOST, &config, &device) != ESP_OK)
    return false;

  pinMode(board::display::tearingEffect, INPUT_PULLDOWN);
  attachInterruptArg(board::display::tearingEffect, onTearingEffect, nullptr,
                     CHANGE);
  enableTearingEffect();
  return true;
}

uint8_t *lendMemory() {
  if (block == nullptr)
    return nullptr;
  xSemaphoreTake(blockMutex, portMAX_DELAY);
  const bool free = !lent;
  lent = true;
  xSemaphoreGive(blockMutex);
  return free ? block : nullptr;
}

void takeMemoryBack() {
  xSemaphoreTake(blockMutex, portMAX_DELAY);
  lent = false;
  xSemaphoreGive(blockMutex);
}

FrameTimes sendFrame(const uint16_t *logical) {
  xSemaphoreTake(blockMutex, portMAX_DELAY);
  FrameTimes times;
  times.turnUs = sendStrips(logical, 0, kStrips, scanSignalUsable());
  times.sendUs = stripTimes[kStrips - 1].endUs - stripTimes[0].startUs;
  // The last strip is short, so the pace comes from the full ones. One frame
  // held up by a flash write says nothing about the next.
  const uint32_t fullStripsUs =
      stripTimes[kStrips - 2].endUs - stripTimes[0].startUs;
  stripUs = std::clamp<uint32_t>(
      (fullStripsUs + (kStrips - 1) / 2) / (kStrips - 1), kStripWireUs,
      kStripWireUs * 5 / 4);

  int starved = 0;
  for (int strip = 0; strip < kStrips; ++strip)
    starved += stripStarved[strip];
#if FIRMWARE_DIAGNOSTICS
  report(times, starved);
#endif
  if (starved <= kMostResends) {
    for (int strip = 0; starved > 0 && strip < kStrips; ++strip) {
      if (!stripStarved[strip])
        continue;
      sendStrips(logical, strip, strip + 1, false);
      --starved;
    }
  }
  xSemaphoreGive(blockMutex);
  return times;
}

} // namespace panel_strip_sender

#endif // WAVESHARE_AMOLED_175
