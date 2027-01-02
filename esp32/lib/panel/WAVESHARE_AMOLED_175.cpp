#if defined(WAVESHARE_AMOLED_175) || defined(WAVESHARE_AMOLED_206)
#include "full_frame_allocation.hpp"
#include <cstdlib>
/**
 * @file WAVESHARE_AMOLED_175.cpp
 * @brief Waveshare AMOLED (CO5300) implementation for IceNav using Arduino_GFX.
 * Shared by the 1.75 and 2.06 variants.
 */

#include "WAVESHARE_AMOLED_175.hpp"
#if defined(WAVESHARE_AMOLED_175) && !defined(WAVESHARE_DISPLAY_TEST) && \
    !defined(WAVESHARE_DISPLAY_PROBE)
#include "early_boot_logo.hpp"
#include "../images/src/bicino_logo.h"
#endif
#include "../device_debug/device_debug_frame_store.hpp"
#include "../device_debug/device_debug_input.hpp"
#include "../device_debug/panel_video.hpp"
#include "panel_arrow_window.hpp"
#include "panel_strip_sender.hpp"
#if AUTOMATIC_LIGHT_SLEEP_EXPERIMENT && defined(WAVESHARE_AMOLED_206)
#include "../power_management/active_low_wake_interrupt_gate.hpp"
#endif
#include "../power_management/power_management.hpp"
#include "../renderer_diagnostics/renderer_diagnostics.hpp"
#include "../ui_scheduler/ui_scheduler.hpp"
#include "../display_power/display_power.hpp"
#include <Arduino_GFX_Library.h>
#include <lvgl.h>
#include "../../utils/src/touchInterruptGate.hpp"


#include <cstring>
#include <esp_heap_caps.h>
#if AUTOMATIC_LIGHT_SLEEP_EXPERIMENT && defined(WAVESHARE_AMOLED_206)
#include <driver/gpio.h>
#endif

// Include HAL for pin definitions
#include "../../include/hal.hpp"
#include "display.hpp"
#include "i2c_bus.hpp"
#include "power_metrics.hpp"
#include "cst9217_touch_frame.hpp"
#include "touch.hpp"
#include "tca9554.hpp"
#include "touch_sampling_policy.hpp"
#include "waveshare_board.hpp"

extern void appDisplayFlushCompleted();
extern void appRemoteDebugPointerActivity();
extern bool appRemoteDebugPointerEnabled();
#if DEVICE_REMOTE_DEBUG
extern bool appMapGuidanceMarkerArea(lv_area_t &area);
#endif

// ============================================================================
// DISPLAY CONFIGURATION (Arduino_GFX)
// ============================================================================

// The 1.75-inch panel is mounted a quarter turn from the UI. Its frames are
// turned on the way out, in strips that have their own device on the bus.
static constexpr bool kSentInStrips =
    waveshare_board::display::DEFAULT_ROTATION ==
    waveshare_board::display::ROTATION_90;

// QSPI Bus for CO5300.
Arduino_ESP32QSPI *bus = new Arduino_ESP32QSPI(TFT_QSPI_CS,  // CS
                                               TFT_QSPI_CLK, // SCK
                                               TFT_QSPI_D0,  // D0
                                               TFT_QSPI_D1,  // D1
                                               TFT_QSPI_D2,  // D2
                                               TFT_QSPI_D3,  // D3
                                               kSentInStrips // shared bus
);

// CO5300 Display Driver. Match the vendor dimensions and panel gap for the
// selected Waveshare AMOLED variant.
Arduino_CO5300 *gfx = new Arduino_CO5300(bus,
                                         TFT_QSPI_RST, // RST
                                         0,  // Rotation
                                         waveshare_board::display::
                                             LOGICAL_WIDTH,
                                         waveshare_board::display::
                                             LOGICAL_HEIGHT,
                                         waveshare_board::display::
                                             ARDUINO_CO5300_COL_OFFSET1,
                                         waveshare_board::display::
                                             ARDUINO_CO5300_ROW_OFFSET1,
                                         waveshare_board::display::
                                             ARDUINO_CO5300_COL_OFFSET2,
                                         waveshare_board::display::
                                             ARDUINO_CO5300_ROW_OFFSET2);

// ============================================================================
// LVGL 9 DISPLAY BUFFER
// ============================================================================

extern lv_display_t *display;
static lv_color_t *disp_draw_buf = NULL;
static lv_color_t *disp_rotation_buf = NULL;
static bool full_screen_rgb565_buffer_ready = false;
static uint8_t displayRotation = waveshare_board::display::DEFAULT_ROTATION;
static uint8_t touchCoordinateRotation() {
#ifdef WAVESHARE_AMOLED_175
  return waveshare_board::touch::cst9217CalibratedRotation(displayRotation);
#else
  return displayRotation;
#endif
}
volatile uint32_t displayFlushCount = 0;
volatile uint32_t lastDisplayFlushMs = 0;
volatile uint32_t lastDisplayFlushDurationUs = 0;
volatile uint32_t maxDisplayFlushDurationUs = 0;

static uint8_t sanitizeDisplayRotation(uint8_t requestedRotation) {
  using namespace waveshare_board::display;

  if (requestedRotation > MAX_SUPPORTED_ROTATION) {
    Serial.printf("CO5300: unsupported display rotation %u, using 0\n",
                  requestedRotation);
    return ROTATION_0;
  }

  if (requestedRotation == ROTATION_90 && !ROTATION_90_ENABLED) {
    Serial.println("CO5300: 90-degree display rotation is only enabled for "
                   "the 1.75-inch target; using 0");
    return ROTATION_0;
  }

  return requestedRotation;
}

static void applyCo5300Rotation(uint8_t rotation) {
  using namespace waveshare_board::display;

  Serial.printf("CO5300: logical=%ux%u active=%ux%u constructorGap=(%u,%u,%u,%u) "
                "rotation=%u rotation90Enabled=%d method=%s\n",
                LOGICAL_WIDTH, LOGICAL_HEIGHT, ACTIVE_WIDTH, ACTIVE_HEIGHT,
                ARDUINO_CO5300_COL_OFFSET1, ARDUINO_CO5300_ROW_OFFSET1,
                ARDUINO_CO5300_COL_OFFSET2, ARDUINO_CO5300_ROW_OFFSET2,
                rotation, ROTATION_90_ENABLED ? 1 : 0,
                rotation == ROTATION_90 ? "LVGL software" : "native");

  // Keep the CO5300 in its vendor-verified native orientation. Raw MADCTL MV
  // rotation swaps the controller axes without swapping Arduino_GFX's hidden
  // 480x480 RAM offsets, exposing clipped pixels along two physical edges.
  // The 1.75-inch target is square, so rotate each LVGL flush in software while
  // retaining the known-good 466x466 window and 6 px column gap.
  gfx->setRotation(0);
}

#ifdef WAVESHARE_DISPLAY_TEST
static void drawVendorWindowMarker(uint8_t rotation, uint16_t fillColor,
                                   uint16_t borderColor) {
  using namespace waveshare_board::display;

  gfx->fillScreen(0x0000);
  gfx->fillRect(0, 0, ACTIVE_WIDTH, ACTIVE_HEIGHT, fillColor);
  gfx->drawRect(0, 0, ACTIVE_WIDTH, ACTIVE_HEIGHT, borderColor);
  gfx->drawRect(1, 1, ACTIVE_WIDTH - 2, ACTIVE_HEIGHT - 2, borderColor);
  gfx->drawFastHLine(0, ACTIVE_HEIGHT / 2, ACTIVE_WIDTH, 0x8410);
  gfx->drawFastVLine(ACTIVE_WIDTH / 2, 0, ACTIVE_HEIGHT, 0x8410);
  gfx->fillRect(0, 0, 24, 24, 0xF800);
  gfx->fillRect(ACTIVE_WIDTH - 24, 0, 24, 24, 0x07E0);
  gfx->fillRect(0, ACTIVE_HEIGHT - 24, 24, 24, 0x001F);
  gfx->fillRect(ACTIVE_WIDTH - 24, ACTIVE_HEIGHT - 24, 24, 24, 0xFFE0);
  Serial.printf("CO5300 display test: rotation=%u vendorGap=(%u,%u,%u,%u) "
                "active=%ux%u fill=0x%04X\n",
                rotation, ARDUINO_CO5300_COL_OFFSET1,
                ARDUINO_CO5300_ROW_OFFSET1, ARDUINO_CO5300_COL_OFFSET2,
                ARDUINO_CO5300_ROW_OFFSET2, ACTIVE_WIDTH, ACTIVE_HEIGHT,
                fillColor);
}

static void drawDisplayTestPatterns(uint8_t appliedRotation) {
  // Direct Arduino_GFX diagnostics intentionally remain in the native panel
  // orientation. The requested target rotation is applied later to LVGL flushes.
  applyCo5300Rotation(appliedRotation);
  const uint16_t fills[] = {0x0000, 0xFFFF, 0xF800, 0x07E0, 0x001F};
  for (uint16_t fill : fills) {
    drawVendorWindowMarker(waveshare_board::display::ROTATION_0, fill, 0xFFFF);
    delay(2500);
  }
#ifdef WAVESHARE_DISPLAY_PROBE
  drawVendorWindowMarker(waveshare_board::display::ROTATION_0, 0x001F,
                         0xFFFF);
#else
  gfx->fillScreen(0x0000);
#endif
}
#endif

// ============================================================================
// LVGL 9 DISPLAY FLUSH CALLBACK
// Using low-level methods for proper partial update handling
// ============================================================================

#if DEVICE_REMOTE_DEBUG
namespace {
constexpr int kArrowWindowSide = 128;

struct ArrowTransfer {
  panel_arrow_window::Result result = panel_arrow_window::Result::Full;
  panel_arrow_window::Rect area;
  uint16_t *pixels = nullptr;
};

ArrowTransfer prepareArrowTransfer(const uint16_t *logical, int width, int height,
                                   bool fullRotatedFrame, bool displayActive) {
  using namespace panel_arrow_window;
  static uint16_t *history = nullptr;
  static bool matchedPrevious = false;
  static bool triedAllocation = false;
  static uint32_t epoch = 0;
  static Rect previousMarker;
  if (!panel_video::useArrowWindows()) {
    heap_caps_free(history);
    history = nullptr;
    matchedPrevious = false;
    triedAllocation = false;
    return {};
  }
  const uint32_t currentEpoch = panel_video::arrowWindowEpoch();
  if (currentEpoch != epoch) {
    epoch = currentEpoch;
    matchedPrevious = false;
  }
  lv_area_t bounds;
  if (!fullRotatedFrame || !displayActive || !appMapGuidanceMarkerArea(bounds)) {
    matchedPrevious = false;
    return {};
  }
  const size_t framePixels = size_t(width) * height;
  if (!triedAllocation) {
    triedAllocation = true;
    history = static_cast<uint16_t *>(heap_caps_aligned_alloc(
        16, (framePixels + kArrowWindowSide * kArrowWindowSide) * sizeof(uint16_t),
        MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
  }
  if (!history)
    return {};

  constexpr int kAntialiasPadding = 3;
  const Rect currentMarker{bounds.x1 - kAntialiasPadding, bounds.y1 - kAntialiasPadding,
                           bounds.x2 + 1 + kAntialiasPadding,
                           bounds.y2 + 1 + kAntialiasPadding};
  Rect dirty;
  const Result result = matchedPrevious
      ? find(logical, history, width, height, unite(previousMarker, currentMarker), dirty)
      : Result::Full;
  matchedPrevious = true;
  previousMarker = currentMarker;
  if (result == Result::Unchanged)
    return {Result::Unchanged, {}, nullptr};
  if (result == Result::Full || dirty.width() > kArrowWindowSide ||
      dirty.height() > kArrowWindowSide) {
    std::memcpy(history, logical, framePixels * sizeof(uint16_t));
    return {};
  }

  uint16_t *patch = history + framePixels;
  const int offset = dirty.top * width + dirty.left;
  const Rect panel = clockwise(dirty, height);
  lv_draw_sw_rotate(logical + offset, patch, dirty.width(), dirty.height(),
                    width * sizeof(uint16_t), panel.width() * sizeof(uint16_t),
                    LV_DISPLAY_ROTATION_270, LV_COLOR_FORMAT_RGB565);
  copyPatch(logical + offset, width, history + offset, width,
            dirty.width(), dirty.height());
  auto *shadow = reinterpret_cast<uint16_t *>(disp_rotation_buf);
  copyPatch(patch, panel.width(), shadow + panel.top * height + panel.left,
            height, panel.width(), panel.height());
  return {Result::Window, panel, patch};
}
} // namespace
#endif

void my_disp_flush(lv_display_t *disp, const lv_area_t *area, uint8_t *px_map) {
  // LVGL may have queued a refresh just before the inactivity transition. The
  // logical frame remains dirty for the synchronized full refresh on wake, but
  // no QSPI traffic should reach a panel that is intentionally off.
  if (displayPowerManager.state() == display_power::State::Off) {
    lv_display_flush_ready(disp);
    return;
  }

  power_management::ScopedLock powerLock(
      power_management::LockDomain::Display);

  uint32_t startUs = micros();
#if POWER_METRICS
  power_metrics::pulseBegin(power_metrics::Pulse::DisplayFlush);
  uint32_t rotationUs = 0;
#endif
  // LV_DISPLAY_RENDER_MODE_FULL: the area is always the whole screen.
  const uint32_t w = (area->x2 - area->x1 + 1);
  const uint32_t h = (area->y2 - area->y1 + 1);
  uint16_t *pixels = reinterpret_cast<uint16_t *>(px_map);
  const auto writeWindow = [](int x, int y, int width, int height,
                              uint16_t *data) {
    gfx->startWrite();
    gfx->writeAddrWindow(x, y, width, height);
    gfx->writePixels(data, width * height);
    gfx->endWrite();
  };

#if DEVICE_REMOTE_DEBUG
  const ArrowTransfer arrowTransfer = prepareArrowTransfer(
      pixels, w, h, kSentInStrips,
      displayPowerManager.state() == display_power::State::Active);
  const bool wholeFrame =
      arrowTransfer.result == panel_arrow_window::Result::Full;
#else
  constexpr bool wholeFrame = true;
#endif

#if DEVICE_REMOTE_DEBUG || POWER_METRICS
  const uint32_t transferStartUs = micros();
#endif
  if (wholeFrame) {
    if constexpr (kSentInStrips) {
      [[maybe_unused]] const panel_strip_sender::FrameTimes times =
          panel_strip_sender::sendFrame(pixels);
#if POWER_METRICS
      rotationUs = times.turnUs; // overlaps the transfer
#endif
    } else {
      writeWindow(area->x1, area->y1, w, h, pixels);
    }
  }
#if DEVICE_REMOTE_DEBUG
  uint32_t writtenPixels = wholeFrame ? w * h : 0;
  if (arrowTransfer.result == panel_arrow_window::Result::Window) {
    const auto &changed = arrowTransfer.area;
    writtenPixels = changed.width() * changed.height();
    writeWindow(changed.left, changed.top, changed.width(), changed.height(),
                arrowTransfer.pixels);
  }
  const uint32_t transferUs = micros() - transferStartUs;
#endif

#if defined(WAVESHARE_AMOLED_175) && FIRMWARE_DIAGNOSTICS
  if (displayFlushCount == 0) {
    Serial.printf("BOOT_VISUAL schema=1 milestone=first_ui uptimeMs=%lu\n",
                  static_cast<unsigned long>(millis()));
  }
#endif

#ifdef WAVESHARE_AMOLED_206
  // The 2.06-inch CO5300 presents the completed frame after a following window
  // write. Rewriting the first framebuffer pixel commits it without changing
  // the rendered image and leaves Arduino_GFX ready to resend the full window.
  gfx->fillRect(area->x1, area->y1, 1, 1,
                reinterpret_cast<uint16_t *>(px_map)[0]);
#endif
#if POWER_METRICS
  const uint32_t qspiUs = micros() - transferStartUs;
#endif

  // Notify application policy only after the physical panel write (including
  // the 2.06-inch commit write) has completed.
  appDisplayFlushCompleted();

  // Remote debugging captures the exact panel-oriented bytes only while its
  // opt-in session is active. The producer never waits for a network reader.
#if DEVICE_REMOTE_DEBUG
  // The strips never hold the turned frame as a whole, so it is turned once
  // more, only while somebody reads. An arrow window is in the buffer already.
  if (device_debug::frameStore().captureWanted() || panel_video::capturing()) {
    if constexpr (kSentInStrips) {
      if (wholeFrame)
        lv_draw_sw_rotate(px_map, disp_rotation_buf, w, h, w * sizeof(uint16_t),
                          h * sizeof(uint16_t), LV_DISPLAY_ROTATION_270,
                          LV_COLOR_FORMAT_RGB565);
      pixels = reinterpret_cast<uint16_t *>(disp_rotation_buf);
    }
    const uint32_t panelW = kSentInStrips ? h : w;
    const uint32_t panelH = kSentInStrips ? w : h;
    device_debug::frameStore().offerPanelFrame(
        pixels, static_cast<uint16_t>(panelW), static_cast<uint16_t>(panelH),
        static_cast<uint16_t>(panelW * sizeof(uint16_t)), millis());
    panel_video::offer(pixels, panelW, panelH, millis(), writtenPixels,
                       transferUs);
  }
#endif

  // Inform LVGL 9 that flushing is complete
  lv_display_flush_ready(disp);
  uint32_t durationUs = micros() - startUs;
#if FIRMWARE_DIAGNOSTICS
  renderer_diagnostics::noteDisplayFlushUs(durationUs);
#endif
#if POWER_METRICS
  power_metrics::noteDisplayFlush(rotationUs, qspiUs, durationUs);
  power_metrics::pulseEnd(power_metrics::Pulse::DisplayFlush);
#endif
  displayFlushCount++;
  lastDisplayFlushMs = millis();
  lastDisplayFlushDurationUs = durationUs;
  if (durationUs > maxDisplayFlushDurationUs) {
    maxDisplayFlushDurationUs = durationUs;
  }
}

// ============================================================================
// TOUCH DRIVER
// 1.75: CST9217 reset through TCA9554. 2.06: FT3168 direct reset GPIO.
// ============================================================================

bool touchPressed = false;
uint16_t touchX = 0, touchY = 0;
static waveshare_board::touch::TouchFrame latestTouchFrame;
static uint32_t touchFrameSequence = 0;
static uint32_t touchActivityGeneration = 0;
static bool suppressPrimaryTouchUntilRelease = false;
static waveshare_board::touch_sampling_policy::ReadWindow touchReadWindow;
// UI task only. Keep display wake separate from ordinary two-finger ownership.
static bool displayTouchInactive = false;
static bool consumingWakeTouch = false;
static bool wakeReleaseAcknowledged = false;
static MultiTouchSuppressionPolicy multiTouchSuppressionPolicy = nullptr;
static volatile uint32_t touchInterruptGeneration = 0;
static uint32_t attemptedTouchInterruptGeneration = 0;
#if AUTOMATIC_LIGHT_SLEEP_EXPERIMENT && defined(WAVESHARE_AMOLED_206)
static constexpr uint8_t touchWakeInterruptPin =
    waveshare_board::touch::FT3168_INT_PIN;
static power_management::ActiveLowWakeInterruptGate touchWakeInterruptGate;
#endif

static void IRAM_ATTR latchTouchInterrupt() {
#if AUTOMATIC_LIGHT_SLEEP_EXPERIMENT && defined(WAVESHARE_AMOLED_206)
  if (!touchWakeInterruptGate.latch()) {
    return;
  }
  gpio_intr_disable(static_cast<gpio_num_t>(touchWakeInterruptPin));
#endif
  touchInterruptGeneration = touchInterruptGeneration + 1;
  ui_scheduler::notifyFromIsr(ui_scheduler::WakeReason::Touch);
}

#if !AUTOMATIC_LIGHT_SLEEP_EXPERIMENT || defined(WAVESHARE_AMOLED_175)
static void latchTouchInterruptFromTask() {
  touchInterruptGeneration = touchInterruptGeneration + 1;
  ui_scheduler::notify(ui_scheduler::WakeReason::Touch);
}
#endif

static void rearmTouchWakeInterruptIfInactive(bool sourceActive) {
#if AUTOMATIC_LIGHT_SLEEP_EXPERIMENT && defined(WAVESHARE_AMOLED_206)
  if (touchWakeInterruptGate.rearmIfInactive(sourceActive)) {
    gpio_intr_enable(static_cast<gpio_num_t>(touchWakeInterruptPin));
  }
#else
  (void)sourceActive;
#endif
}

waveshare_board::touch::TouchFrame getTouchFrameSnapshot() {
  auto frame = latestTouchFrame;
  if (consumingWakeTouch) frame.count = 0;
  return frame;
}

uint32_t getTouchActivityGeneration() { return touchActivityGeneration; }

bool isPrimaryTouchSuppressed() {
  return consumingWakeTouch || suppressPrimaryTouchUntilRelease;
}

void setDisplayTouchInactive(bool inactive) {
  // The FT3168 may have no decoded frame until LVGL resumes. Only an
  // unattempted interrupt can still belong to this wake. An already
  // acknowledged release must never arm suppression again.
  if (displayTouchInactive && !inactive && !wakeReleaseAcknowledged &&
      hasUnattemptedTouchInterrupt()) {
    consumingWakeTouch = true;
  }
  wakeReleaseAcknowledged = false;
  displayTouchInactive = inactive;
}

static void beginTouchAttempt(bool pending, bool hint, uint32_t now) {
  if (displayTouchInactive && (pending || hint)) {
    consumingWakeTouch = true;
  } else if (consumingWakeTouch && !pending && !hint && !touchPressed &&
             !touchReadWindow.active(now)) {
    // An unreadable pulse ran out of retries with an idle controller.
    consumingWakeTouch = false;
  }
}

static void confirmTouchRelease() {
  touchReadWindow.confirmRelease();
  // A newer IRQ between the release ACK and the UI's mode update belongs
  // to the next gesture. Leave it pending without suppressing its contact.
  wakeReleaseAcknowledged = displayTouchInactive && consumingWakeTouch;
  consumingWakeTouch = false;
}

void setMultiTouchSuppressionPolicy(MultiTouchSuppressionPolicy policy) {
  multiTouchSuppressionPolicy = policy;
}

bool hasUnattemptedTouchInterrupt() {
  return touch_interrupt_gate::hasUnattemptedGeneration(
      touchInterruptGeneration, attemptedTouchInterruptGeneration);
}

static void publishTouchFrame(
    const waveshare_board::touch::TouchFrame &rawFrame, uint32_t now) {
  latestTouchFrame = rawFrame;
  latestTouchFrame.sequence = ++touchFrameSequence;
  latestTouchFrame.sampledAtMs = now;
  if (latestTouchFrame.count != 0) {
    if (displayTouchInactive) consumingWakeTouch = true;
    touchActivityGeneration = touchActivityGeneration + 1;
  }
  for (uint8_t index = 0; index < latestTouchFrame.count; ++index) {
    latestTouchFrame.contacts[index] =
        waveshare_board::touch::rotateTouchContact(
            rawFrame.contacts[index], touchCoordinateRotation(),
            waveshare_board::touch::MAX_X, waveshare_board::touch::MAX_Y);
  }
  if (latestTouchFrame.count >= 2 && multiTouchSuppressionPolicy != nullptr &&
      multiTouchSuppressionPolicy()) {
    suppressPrimaryTouchUntilRelease = true;
  } else if (latestTouchFrame.count == 0) {
    suppressPrimaryTouchUntilRelease = false;
  }
}

#ifdef WAVESHARE_AMOLED_206

static bool touchInitialized = false;
static bool touchHintConfigured = false;
static uint32_t lastTouchInitAttemptMs = 0;
static uint32_t lastTouchReadMs = 0;
static uint32_t touchBackoffUntilMs = 0;
static uint32_t lastTouchErrorLogMs = 0;
static uint32_t lastTouchDebugLogMs = 0;
static uint32_t lastValidTouchMs = 0;
static bool lastTouchHintActive = false;
static bool touchHintStateKnown = false;
static uint8_t consecutiveTouchReadFailures = 0;

static bool isValidTouchCoordinate(uint16_t x, uint16_t y) {
  return x < waveshare_board::touch::ACTIVE_WIDTH &&
         y < waveshare_board::touch::ACTIVE_HEIGHT;
}

static void setTouchPressed(bool pressed) {
  if (pressed != touchPressed) {
    if (pressed) {
      Serial.printf("Touch: press x=%u y=%u\n", touchX, touchY);
    } else {
      Serial.println("Touch: release");
    }
  }
  touchPressed = pressed;
}

void configureTouchWakeInterrupt() {
  if (touchHintConfigured) {
    return;
  }
  pinMode(waveshare_board::touch::FT3168_INT_PIN, INPUT_PULLUP);
#if AUTOMATIC_LIGHT_SLEEP_EXPERIMENT
  constexpr int touchInterruptMode = ONLOW;
#else
  constexpr int touchInterruptMode = FALLING;
#endif
  attachInterrupt(digitalPinToInterrupt(waveshare_board::touch::FT3168_INT_PIN),
                  latchTouchInterrupt, touchInterruptMode);
#if AUTOMATIC_LIGHT_SLEEP_EXPERIMENT
  power_management::configureActiveLowGpioWakeup(
      waveshare_board::touch::FT3168_INT_PIN);
#endif
#if !AUTOMATIC_LIGHT_SLEEP_EXPERIMENT
  if (digitalRead(waveshare_board::touch::FT3168_INT_PIN) == LOW) {
    latchTouchInterruptFromTask();
  }
#endif
  touchHintConfigured = true;
}

static bool isTouchHintActive() {
  configureTouchWakeInterrupt();
  return digitalRead(waveshare_board::touch::FT3168_INT_PIN) == LOW;
}

static void updateTouchHintState(bool active, uint32_t now) {
  bool changed = !touchHintStateKnown || active != lastTouchHintActive;
  bool heartbeat = now - lastTouchDebugLogMs > 10000;
  if (changed || heartbeat) {
    Serial.printf("Touch debug: init=%d ft3168_int=%s pressed=%d\n",
                  touchInitialized, active ? "LOW(active)" : "HIGH(idle)",
                  touchPressed);
    lastTouchDebugLogMs = now;
  }
  lastTouchHintActive = active;
  touchHintStateKnown = true;
  if (changed && active) {
    touchReadWindow.arm(now, waveshare_board::touch::HINT_FAST_POLL_WINDOW_MS);
  }
}

static uint32_t touchReadInterval(bool hintActive, uint32_t now) {
  if (hintActive) {
    return waveshare_board::touch::HINT_ACTIVE_READ_INTERVAL_MS;
  }
  if (touchPressed) {
    return waveshare_board::touch::ACTIVE_READ_INTERVAL_MS;
  }
  if (touchReadWindow.active(now)) {
    return waveshare_board::touch::FAST_FALLBACK_READ_INTERVAL_MS;
  }
  return waveshare_board::touch::IDLE_FALLBACK_READ_INTERVAL_MS;
}

static void noteTouchReadFailure(const char *reason, uint32_t now) {
  consecutiveTouchReadFailures++;
  if (now - lastTouchErrorLogMs > 5000) {
    Serial.printf("Touch read failed: %s (failures=%u)\n", reason,
                  consecutiveTouchReadFailures);
    lastTouchErrorLogMs = now;
  }
  if (touchPressed &&
      now - lastValidTouchMs < waveshare_board::touch::ACTIVE_FAILURE_GRACE_MS) {
    touchBackoffUntilMs =
        now + waveshare_board::touch::ACTIVE_READ_INTERVAL_MS;
    return;
  }
  setTouchPressed(false);
  touchBackoffUntilMs = now + 250;
  if (consecutiveTouchReadFailures >= 5) {
    touchInitialized = false;
    touchBackoffUntilMs = now + waveshare_board::touch::REINIT_BACKOFF_MS;
    consecutiveTouchReadFailures = 0;
  }
}

void initTouchController() {
  if (touchInitialized) {
    return;
  }

  uint32_t now = millis();
  if (lastTouchInitAttemptMs != 0 && now - lastTouchInitAttemptMs < 5000) {
    return;
  }
  lastTouchInitAttemptMs = now;
  configureTouchWakeInterrupt();

  pinMode(waveshare_board::touch::FT3168_RST_PIN, OUTPUT);
  digitalWrite(waveshare_board::touch::FT3168_RST_PIN, HIGH);
  delay(1);
  digitalWrite(waveshare_board::touch::FT3168_RST_PIN, LOW);
  delay(20);
  digitalWrite(waveshare_board::touch::FT3168_RST_PIN, HIGH);
  delay(50);

  if (!waveshare_board::i2c::probe(waveshare_board::touch::FT3168_ADDR,
                                   "FT3168", 3)) {
    Serial.println("FT3168: not found");
    return;
  }

  uint8_t deviceId = 0;
  if (waveshare_board::i2c::readRegister8(
          waveshare_board::touch::FT3168_ADDR,
          waveshare_board::touch::FT3168_DEVICE_ID_REG, deviceId, "FT3168")) {
    Serial.printf("FT3168: found deviceId=0x%02X\n", deviceId);
  } else {
    Serial.println("FT3168: found");
  }

  waveshare_board::i2c::writeRegister8(
      waveshare_board::touch::FT3168_ADDR,
      waveshare_board::touch::FT3168_POWER_MODE_REG,
      waveshare_board::touch::FT3168_MONITOR_MODE, "FT3168 power", 3);
  touchInitialized = true;
}

void readTouch() {
  uint32_t now = millis();
  bool touchHintActive = isTouchHintActive();
  rearmTouchWakeInterruptIfInactive(touchHintActive);
  const uint32_t interruptGenerationBeforeAttempt = touchInterruptGeneration;
  const bool interruptPending =
      touch_interrupt_gate::hasUnattemptedGeneration(
          interruptGenerationBeforeAttempt,
          attemptedTouchInterruptGeneration);
  beginTouchAttempt(interruptPending, touchHintActive, now);
  if (interruptPending) {
    // A new edge receives exactly one throttle-bypassing attempt, including
    // controller initialization. If initialization or the read fails, normal
    // retry cadence applies until a newer edge arrives.
    attemptedTouchInterruptGeneration = interruptGenerationBeforeAttempt;
    touchReadWindow.arm(now, waveshare_board::touch::HINT_FAST_POLL_WINDOW_MS);
  }
  updateTouchHintState(touchHintActive, now);

  if (now < touchBackoffUntilMs && !interruptPending) {
    if (touchPressed && now - lastValidTouchMs <
                            waveshare_board::touch::ACTIVE_FAILURE_GRACE_MS) {
      return;
    }
    setTouchPressed(false);
    return;
  }

  if (!touchInitialized) {
    initTouchController();
    if (!touchInitialized) {
      setTouchPressed(false);
      return;
    }
  }

  if (!touchReadWindow.shouldAttemptRead(
          touchHintActive, touchPressed, interruptPending, now)) {
    setTouchPressed(false);
    return;
  }

  if (!interruptPending &&
      now - lastTouchReadMs < touchReadInterval(touchHintActive, now)) {
    return;
  }
  lastTouchReadMs = now;

  uint8_t data[waveshare_board::touch::FT3168_TOUCH_DATA_LENGTH] = {0};
  if (!waveshare_board::i2c::readRegisterBlock8(
          waveshare_board::touch::FT3168_ADDR,
          waveshare_board::touch::FT3168_FINGER_REG, data, sizeof(data),
          "FT3168 touch")) {
    noteTouchReadFailure("data read", now);
    return;
  }
  consecutiveTouchReadFailures = 0;

  uint8_t points = data[0] & 0x0F;
  if (points == 0) {
    // A transient zero can occur mid-contact. Keep a wake press hidden
    // until the same release boundary used by ordinary FT3168 presses.
    if (touchPressed && now - lastValidTouchMs <
                            waveshare_board::touch::ACTIVE_FAILURE_GRACE_MS) {
      touchBackoffUntilMs =
          now + waveshare_board::touch::ACTIVE_READ_INTERVAL_MS;
      return;
    }
    if (consumingWakeTouch) {
      confirmTouchRelease();
    }
    setTouchPressed(false);
    return;
  }

  uint16_t rawX = ((data[1] & 0x0F) << 8) | data[2];
  uint16_t rawY = ((data[3] & 0x0F) << 8) | data[4];
  if (!isValidTouchCoordinate(rawX, rawY)) {
    Serial.printf("Touch raw: ignored-invalid raw=(%u,%u) bytes=%02X %02X "
                  "%02X %02X %02X\n",
                  rawX, rawY, data[0], data[1], data[2], data[3], data[4]);
    setTouchPressed(false);
    return;
  }

  touchX = rawX;
  touchY = rawY;
  lastValidTouchMs = now;
  touchReadWindow.arm(now, waveshare_board::touch::TOUCH_FAST_POLL_WINDOW_MS);
  setTouchPressed(true);
}

#else

static bool touchInitialized = false;
static bool touchHintConfigured = false;
static uint32_t lastTouchInitAttemptMs = 0;
static uint32_t lastTouchReadMs = 0;
static uint32_t touchBackoffUntilMs = 0;
static uint32_t lastTouchErrorLogMs = 0;
static uint32_t lastTouchDebugLogMs = 0;
static uint32_t lastTouchRawLogMs = 0;
#if DEVICE_REMOTE_DEBUG
static uint32_t touchReadAttempts = 0;
static uint32_t lastTouchReleaseMs = 0;
static uint32_t touchIoFailedCalls = 0;
static uint8_t touchIoTraceRecords = 0;
#endif
static uint32_t lastValidTouchMs = 0;
static uint32_t lastTouchHintActiveMs = 0;
static uint32_t lastTouchHintChangeMs = 0;
static uint8_t consecutiveTouchReadFailures = 0;
static bool lastTouchHintActive = false;
static bool touchHintStateKnown = false;
static waveshare_board::touch::TouchFrame previousRawTouchFrame;
static uint8_t primaryTouchId = UINT8_MAX;
#ifdef WAVESHARE_TOUCH_DIAGNOSTICS
static uint32_t lastTouchDiagnosticLogMs = 0;
static uint32_t previousDiagnosticSampleMs = 0;
#endif

static bool readCst9217Register(
    uint16_t reg, uint8_t *data, uint8_t len,
    waveshare_board::i2c::TransactionTrace *trace = nullptr) {
  return waveshare_board::i2c::readRegister16(
      waveshare_board::touch::CST9217_ADDR, reg, data, len, "CST9217", 3, trace);
}

static bool acknowledgeCst9217Frame(
    waveshare_board::i2c::TransactionTrace *trace = nullptr) {
  return waveshare_board::i2c::writeRegister16(
      waveshare_board::touch::CST9217_ADDR,
      waveshare_board::touch::CST9217_DATA_REG,
      waveshare_board::touch::CST9217_ACK, "CST9217", 2, trace);
}

#if DEVICE_REMOTE_DEBUG
struct TouchIoContext {
  uint32_t startedMs;
  uint32_t irq;
  uint32_t validAgeMs;
  uint32_t releaseAgeMs;
  bool hintActive;
  bool pending;
  bool pressed;
  bool window;
};

// At most 32 detailed failed/recovered calls per boot. Successful calls remain
// silent. Per-call traces cannot attribute another I2C user's failures to touch;
// the timing heartbeat exposes truncation via both counts.
static void logTouchIo(const char *operation, bool ok,
                       const waveshare_board::i2c::TransactionTrace &trace,
                       const TouchIoContext &context,
                       int decoded = -1, unsigned contacts = 0) {
  if (trace.failedAttempts == 0) return;
  if (touchIoFailedCalls != UINT32_MAX) ++touchIoFailedCalls;
  if (touchIoTraceRecords >= 32) return;
  ++touchIoTraceRecords;
  Serial.printf(
      "TOUCH_IO schema=1 sample=%lu tMs=%lu operation=%s ok=%u "
      "attempts=%u failures=%u firstPhase=%u firstStatus=%u "
      "lastPhase=%u lastStatus=%u elapsedMs=%lu "
      "hint=%u pending=%u pressed=%u window=%u irqStart=%lu irqObserved=%lu "
      "validAgeMs=%lu releaseAgeMs=%lu decoded=%d contacts=%u "
      "record=%u limit=32\n",
      static_cast<unsigned long>(touchReadAttempts),
      static_cast<unsigned long>(context.startedMs), operation, ok ? 1U : 0U,
      static_cast<unsigned>(trace.attempts),
      static_cast<unsigned>(trace.failedAttempts),
      static_cast<unsigned>(trace.firstPhase),
      static_cast<unsigned>(trace.firstStatus),
      static_cast<unsigned>(trace.lastPhase),
      static_cast<unsigned>(trace.lastStatus),
      static_cast<unsigned long>(trace.elapsedMs),
      context.hintActive ? 1U : 0U, context.pending ? 1U : 0U,
      context.pressed ? 1U : 0U, context.window ? 1U : 0U,
      static_cast<unsigned long>(context.irq),
      static_cast<unsigned long>(touchInterruptGeneration),
      static_cast<unsigned long>(context.validAgeMs),
      static_cast<unsigned long>(context.releaseAgeMs), decoded, contacts,
      static_cast<unsigned>(touchIoTraceRecords));
}
#endif

static void logTouchPacket(const char *label, const uint8_t *data,
                           uint8_t length, uint16_t rawX, uint16_t rawY,
                           bool interruptActive, uint32_t now) {
  bool isPoint = strncmp(label, "point", 5) == 0;
  uint32_t minInterval = isPoint ? 1000 : 10000;
  if (now - lastTouchRawLogMs <= minInterval) {
    return;
  }

  Serial.printf("Touch raw: %s raw=(%u,%u) int=%s bytes=", label, rawX, rawY,
                interruptActive ? "LOW(active)" : "HIGH(idle)");
  for (uint8_t i = 0; i < length && i < 7; i++) {
    Serial.printf("%02X", data[i]);
    if (i + 1 < length && i < 6) {
      Serial.print(" ");
    }
  }
  Serial.println();
  lastTouchRawLogMs = now;
}

static void setTouchPressed(bool pressed) {
  if (pressed != touchPressed) {
    if (pressed) {
      Serial.printf("Touch: press x=%u y=%u\n", touchX, touchY);
    } else {
      Serial.println("Touch: release");
    }
  }
  touchPressed = pressed;
}

static void releaseAllTouches(uint32_t now) {
  if (previousRawTouchFrame.count != 0 || latestTouchFrame.count != 0 ||
      touchPressed) {
#if DEVICE_REMOTE_DEBUG
    lastTouchReleaseMs = now;
#endif
    waveshare_board::touch::TouchFrame released;
    publishTouchFrame(released, now);
  }
  previousRawTouchFrame = {};
  primaryTouchId = UINT8_MAX;
  setTouchPressed(false);
}

static void updatePrimaryTouch(
    const waveshare_board::touch::TouchFrame &rawFrame) {
  const waveshare_board::touch::TouchContact *primary = nullptr;
  for (uint8_t index = 0; index < rawFrame.count; ++index) {
    if (rawFrame.contacts[index].id == primaryTouchId) {
      primary = &rawFrame.contacts[index];
      break;
    }
  }
  if (primary == nullptr && rawFrame.count != 0) {
    primary = &rawFrame.contacts[0];
    primaryTouchId = primary->id;
  }
  if (primary != nullptr) {
    touchX = primary->x;
    touchY = primary->y;
  }
}

#ifdef WAVESHARE_TOUCH_DIAGNOSTICS
static void logTouchDiagnostics(uint32_t now) {
  const uint32_t sampleInterval = previousDiagnosticSampleMs == 0
                                      ? 0
                                      : now - previousDiagnosticSampleMs;
  previousDiagnosticSampleMs = now;
  if (now - lastTouchDiagnosticLogMs <
      waveshare_board::touch::DIAGNOSTIC_LOG_INTERVAL_MS) {
    return;
  }
  lastTouchDiagnosticLogMs = now;
  const auto &stats = waveshare_board::i2c::stats();
  Serial.printf("Touch diagnostic: seq=%lu count=%u sample_ms=%lu",
                static_cast<unsigned long>(latestTouchFrame.sequence),
                latestTouchFrame.count,
                static_cast<unsigned long>(sampleInterval));
  for (uint8_t index = 0; index < latestTouchFrame.count; ++index) {
    const auto &contact = latestTouchFrame.contacts[index];
    Serial.printf(" p%u[id=%u x=%u y=%u status=0x%02X]", index,
                  contact.id, contact.x, contact.y, contact.status);
  }
  Serial.printf(" i2c_failed=%lu recovered=%lu recovery_attempts=%lu\n",
                static_cast<unsigned long>(stats.failedTransactions),
                static_cast<unsigned long>(stats.recoveredTransactions),
                static_cast<unsigned long>(stats.recoveryAttempts));
}
#endif

void configureTouchWakeInterrupt() {
  if (touchHintConfigured) {
    return;
  }

  pinMode(waveshare_board::touch::CST9217_INT_PIN, INPUT_PULLUP);
  attachInterrupt(digitalPinToInterrupt(waveshare_board::touch::CST9217_INT_PIN),
                  latchTouchInterrupt, FALLING);
  if (digitalRead(waveshare_board::touch::CST9217_INT_PIN) == LOW) {
    latchTouchInterruptFromTask();
  }
  touchHintConfigured = true;
}

static bool isTouchHintActive() {
  configureTouchWakeInterrupt();
  return digitalRead(waveshare_board::touch::CST9217_INT_PIN) == LOW;
}

static bool updateTouchHintState(bool active, uint32_t now) {
  bool changed = !touchHintStateKnown || active != lastTouchHintActive;
  bool heartbeat = now - lastTouchDebugLogMs > 10000;

  if (active) {
    lastTouchHintActiveMs = now;
  }
  if (changed) {
    lastTouchHintChangeMs = now;
    if (active) {
      touchReadWindow.arm(
          now, waveshare_board::touch::HINT_FAST_POLL_WINDOW_MS);
    }
  }

  if (changed || heartbeat) {
    uint32_t msSinceHintChange =
        lastTouchHintChangeMs == 0 ? 0 : now - lastTouchHintChangeMs;
    Serial.printf("Touch debug: init=%d int=%s pressed=%d hint_age_ms=%lu\n",
                  touchInitialized, active ? "LOW(active)" : "HIGH(idle)",
                  touchPressed, static_cast<unsigned long>(msSinceHintChange));
#if DEVICE_REMOTE_DEBUG
    Serial.printf("TOUCH_TIMING schema=1 pin=%u irq=%lu attemptedIrq=%lu reads=%lu window=%u ioFailedCalls=%lu ioTraceRecords=%u\n",
                  static_cast<unsigned>(waveshare_board::touch::CST9217_INT_PIN),
                  static_cast<unsigned long>(touchInterruptGeneration),
                  static_cast<unsigned long>(attemptedTouchInterruptGeneration),
                  static_cast<unsigned long>(touchReadAttempts),
                  touchReadWindow.active(now) ? 1U : 0U,
                  static_cast<unsigned long>(touchIoFailedCalls),
                  static_cast<unsigned>(touchIoTraceRecords));
#endif
    lastTouchDebugLogMs = now;
    lastTouchHintActive = active;
    touchHintStateKnown = true;
  }

  return changed;
}

static uint32_t idleFailureRetryMs() {
  uint32_t retryMs = waveshare_board::touch::IDLE_FAILURE_BASE_RETRY_MS;
  if (consecutiveTouchReadFailures > 1) {
    retryMs += static_cast<uint32_t>(consecutiveTouchReadFailures - 1) * 75;
  }
  if (retryMs > waveshare_board::touch::IDLE_FAILURE_MAX_RETRY_MS) {
    retryMs = waveshare_board::touch::IDLE_FAILURE_MAX_RETRY_MS;
  }
  return retryMs;
}

static uint32_t touchReadInterval(bool hintActive, bool hintChanged,
                                  uint32_t now) {
  if (hintChanged && hintActive) {
    return 0;
  }
  if (hintActive) {
    return waveshare_board::touch::HINT_ACTIVE_READ_INTERVAL_MS;
  }
  if (touchPressed) {
    return waveshare_board::touch::ACTIVE_READ_INTERVAL_MS;
  }
  if (lastTouchHintActiveMs != 0 &&
      now - lastTouchHintActiveMs <
          waveshare_board::touch::HINT_FAST_POLL_WINDOW_MS) {
    return waveshare_board::touch::RECENT_HINT_READ_INTERVAL_MS;
  }
  if (touchReadWindow.active(now)) {
    return waveshare_board::touch::FAST_FALLBACK_READ_INTERVAL_MS;
  }
  return waveshare_board::touch::IDLE_FALLBACK_READ_INTERVAL_MS;
}

static void noteTouchReadFailure(const char *reason, uint32_t now) {
  consecutiveTouchReadFailures++;

  if (now - lastTouchErrorLogMs > 5000) {
    Serial.printf("Touch read failed: %s (failures=%u)\n", reason,
                  consecutiveTouchReadFailures);
    lastTouchErrorLogMs = now;
  }

  if (touchPressed &&
      now - lastValidTouchMs < waveshare_board::touch::ACTIVE_FAILURE_GRACE_MS) {
    touchBackoffUntilMs =
        now + waveshare_board::touch::ACTIVE_READ_INTERVAL_MS;
    return;
  }

  if (!touchPressed) {
    touchBackoffUntilMs = now + idleFailureRetryMs();
    if (consecutiveTouchReadFailures > 20) {
      consecutiveTouchReadFailures = 0;
    }
    return;
  }

  releaseAllTouches(now);
  touchBackoffUntilMs = now + 250;
  if (consecutiveTouchReadFailures >= 5) {
    touchInitialized = false;
    touchBackoffUntilMs = now + waveshare_board::touch::REINIT_BACKOFF_MS;
    consecutiveTouchReadFailures = 0;
  }
}

void initTouchController() {
  if (touchInitialized)
    return;

  uint32_t now = millis();
  if (lastTouchInitAttemptMs != 0 && now - lastTouchInitAttemptMs < 5000) {
    return;
  }
  lastTouchInitAttemptMs = now;
  configureTouchWakeInterrupt();

  // Check for TCA9554 and reset touch controller
  if (waveshare_board::tca9554::present()) {
    Serial.println("✓ TCA9554 found - resetting touch controller");
    bool resetOk =
        waveshare_board::tca9554::configureOutput(waveshare_board::touch::TCA9554_TOUCH_RST_BIT);
    resetOk =
        waveshare_board::tca9554::setPin(waveshare_board::touch::TCA9554_TOUCH_RST_BIT, false) &&
        resetOk; // RST low
    delay(20);
    resetOk =
        waveshare_board::tca9554::setPin(waveshare_board::touch::TCA9554_TOUCH_RST_BIT, true) &&
        resetOk; // RST high
    delay(100); // Wait for touch controller to boot
    touchInitialized = resetOk;
    if (!resetOk) {
      Serial.println("Touch reset failed through TCA9554");
    }
  } else {
    Serial.println("✗ TCA9554 not found - touch may not work");
  }
}

void readTouch() {
  uint32_t now = millis();
  bool touchHintActive = isTouchHintActive();
  rearmTouchWakeInterruptIfInactive(touchHintActive);
  const uint32_t interruptGenerationBeforeAttempt = touchInterruptGeneration;
  const bool interruptPending =
      touch_interrupt_gate::hasUnattemptedGeneration(
          interruptGenerationBeforeAttempt,
          attemptedTouchInterruptGeneration);
  beginTouchAttempt(interruptPending, touchHintActive, now);
  if (interruptPending) {
    // Consume the one immediate attempt before initialization so an init
    // failure cannot leave the map renderer permanently interrupted.
    attemptedTouchInterruptGeneration = interruptGenerationBeforeAttempt;
    // A latched pulse may already be HIGH by the time this task runs. Keep
    // retries possible after that first attempt without polling forever idle.
    touchReadWindow.arm(
        now, waveshare_board::touch::HINT_FAST_POLL_WINDOW_MS);
  }
  bool touchHintChanged = updateTouchHintState(touchHintActive, now);

  if (now < touchBackoffUntilMs && !interruptPending &&
      !(touchHintChanged && touchHintActive)) {
    if (touchPressed && now - lastValidTouchMs <
                            waveshare_board::touch::ACTIVE_FAILURE_GRACE_MS) {
      return;
    }
    releaseAllTouches(now);
    return;
  }

  // Initialize touch on first read
  if (!touchInitialized) {
    initTouchController();
    if (!touchInitialized) {
      releaseAllTouches(now);
      return;
    }
  }

  // Read after a latched edge, while a contact is active, or during the
  // bounded follow-up window. TP_INT need not remain LOW. Do not issue idle
  // register-pointer writes when there has been no touch activity.
  if (!touchReadWindow.shouldAttemptRead(
          touchHintActive, touchPressed, interruptPending, now)) {
    return;
  }

  uint32_t readInterval =
      touchReadInterval(touchHintActive, touchHintChanged, now);
  if (!interruptPending && now - lastTouchReadMs < readInterval) {
    return;
  }
  lastTouchReadMs = now;
#if DEVICE_REMOTE_DEBUG
  ++touchReadAttempts;
  const TouchIoContext ioContext{
      now, interruptGenerationBeforeAttempt,
      lastValidTouchMs == 0 ? UINT32_MAX : now - lastValidTouchMs,
      lastTouchReleaseMs == 0 ? UINT32_MAX : now - lastTouchReleaseMs,
      touchHintActive, interruptPending, touchPressed,
      touchReadWindow.active(now)};
  waveshare_board::i2c::TransactionTrace readTrace;
  waveshare_board::i2c::TransactionTrace ackTrace;
  auto *readTracePtr = &readTrace;
  auto *ackTracePtr = &ackTrace;
#else
  waveshare_board::i2c::TransactionTrace *readTracePtr = nullptr;
  waveshare_board::i2c::TransactionTrace *ackTracePtr = nullptr;
#endif

  uint8_t data[waveshare_board::touch::CST9217_DATA_LENGTH] = {0};
  if (!readCst9217Register(waveshare_board::touch::CST9217_DATA_REG, data,
                           sizeof(data), readTracePtr)) {
#if DEVICE_REMOTE_DEBUG
    logTouchIo("read", false, readTrace, ioContext);
#endif
    noteTouchReadFailure("data read", now);
    return;
  }
  consecutiveTouchReadFailures = 0;

  waveshare_board::touch::TouchFrame decodedFrame;
  const auto decodeStatus = waveshare_board::touch::decodeCst9217Frame(
      data, sizeof(data), waveshare_board::touch::ACTIVE_WIDTH,
      waveshare_board::touch::ACTIVE_HEIGHT, decodedFrame);
  if (decodeStatus ==
      waveshare_board::touch::Cst9217DecodeStatus::InvalidAcknowledgement) {
#if DEVICE_REMOTE_DEBUG
    logTouchIo("read", true, readTrace, ioContext,
               static_cast<int>(decodeStatus), decodedFrame.count);
#endif
    // An idle speculative read can return bytes without the controller's 0xAB
    // ready marker. There is no frame to consume in that case, and writing the
    // host ACK makes the CST9217 NACK often enough to exercise an ESP-IDF I2C
    // INVALID_STATE bug. Only acknowledge packets the controller marked ready.
    logTouchPacket("idle-no-frame", data, sizeof(data), 0, 0,
                   touchHintActive, now);
    if (touchPressed && now - lastValidTouchMs <
                            waveshare_board::touch::ACTIVE_FAILURE_GRACE_MS) {
      touchBackoffUntilMs =
          now + waveshare_board::touch::ACTIVE_READ_INTERVAL_MS;
      return;
    }
    releaseAllTouches(now);
    return;
  }
  const bool acknowledged = acknowledgeCst9217Frame(ackTracePtr);
#if DEVICE_REMOTE_DEBUG
  // Keep new serial output after the ACK, so tracing a recovered read does not
  // introduce an extra delay between receiving a frame and acknowledging it.
  logTouchIo("read", true, readTrace, ioContext,
             static_cast<int>(decodeStatus), decodedFrame.count);
  logTouchIo("ack", acknowledged, ackTrace, ioContext,
             static_cast<int>(decodeStatus), decodedFrame.count);
#endif
  if (!acknowledged) {
    noteTouchReadFailure("frame acknowledgement", now);
    return;
  }
  if (decodeStatus != waveshare_board::touch::Cst9217DecodeStatus::Ok) {
    logTouchPacket("ignored-invalid", data, sizeof(data), 0, 0,
                   touchHintActive, now);
    if (touchPressed && now - lastValidTouchMs <
                            waveshare_board::touch::ACTIVE_FAILURE_GRACE_MS) {
      touchBackoffUntilMs =
          now + waveshare_board::touch::ACTIVE_READ_INTERVAL_MS;
      return;
    }
    releaseAllTouches(now);
    return;
  }

  if (decodedFrame.count == 0) {
    // Only a valid, acknowledged release ends follow-up sampling. Keep failed
    // first reads and no-frame packets eligible for their bounded retries.
    confirmTouchRelease();
    releaseAllTouches(now);
    return;
  }

  // CST9217 status 0x00 is a release event, not continued movement. Keeping
  // it pressed lets a fast lift/re-touch collapse into one LVGL gesture and
  // makes the next Map drag reuse the previous finger-down origin.
  const auto activeFrame =
      waveshare_board::touch::activeCst9217Contacts(decodedFrame);
  if (activeFrame.count == 0) {
    confirmTouchRelease();
    releaseAllTouches(now);
    return;
  }

  lastValidTouchMs = now;
  touchReadWindow.arm(
      now, waveshare_board::touch::TOUCH_FAST_POLL_WINDOW_MS);
  updatePrimaryTouch(activeFrame);
  previousRawTouchFrame = activeFrame;
  publishTouchFrame(activeFrame, now);
  logTouchPacket("point", data, sizeof(data), touchX, touchY,
                 touchHintActive, now);
#ifdef WAVESHARE_TOUCH_DIAGNOSTICS
  logTouchDiagnostics(now);
#endif

  setTouchPressed(true);
}

#endif // WAVESHARE_AMOLED_206

bool isTouchWakeSourceActive() { return isTouchHintActive(); }

void my_touchpad_read(lv_indev_t *indev_driver, lv_indev_data_t *data) {
  readTouch();

#ifdef WAVESHARE_AMOLED_206
  waveshare_board::touch::TouchFrame singleContactFrame;
  if (touchPressed) {
    singleContactFrame.count = 1;
    singleContactFrame.contacts[0] = {
        0, touchX, touchY, waveshare_board::touch::CST9217_STATUS_PRESSED};
  }
  publishTouchFrame(singleContactFrame, millis());
#endif

  device_debug::PointerSample remotePointer{};
#if DEVICE_REMOTE_DEBUG
  if (appRemoteDebugPointerEnabled())
    remotePointer = device_debug::pointerInput().sample(touchPressed, millis());
  if (remotePointer.changed)
    appRemoteDebugPointerActivity();
#endif

  if (touchPressed && !isPrimaryTouchSuppressed()) {
    data->state = LV_INDEV_STATE_PRESSED;
    const device_debug::TargetGeometry physicalGeometry{
        waveshare_board::display::ACTIVE_WIDTH,
        waveshare_board::display::ACTIVE_HEIGHT, touchCoordinateRotation()};
    const device_debug::Point rotated =
        device_debug::panelToLvgl(physicalGeometry, {touchX, touchY});
    data->point.x = rotated.x;
    data->point.y = rotated.y;
  } else if (!touchPressed && remotePointer.pressed) {
    data->state = LV_INDEV_STATE_PRESSED;
    data->point.x = remotePointer.point.x;
    data->point.y = remotePointer.point.y;
  } else {
    data->state = LV_INDEV_STATE_RELEASED;
    if (!touchPressed && remotePointer.changed) {
      // Preserve the final panel coordinate carried by up/cancel even though
      // the sample is released; LVGL gesture recognition observes this point.
      data->point.x = remotePointer.point.x;
      data->point.y = remotePointer.point.y;
    }
  }
}

bool hasFullScreenRgb565Buffer() {
  return display != nullptr && disp_draw_buf != nullptr &&
         (!kSentInStrips || disp_rotation_buf != nullptr) &&
         lv_display_get_color_format(display) == LV_COLOR_FORMAT_RGB565 &&
         full_screen_rgb565_buffer_ready;
}

// ============================================================================
// DISPLAY SETUP FUNCTIONS
// ============================================================================

[[noreturn]] static void failDisplayInitialization(const char *reason) {
  Serial.printf("DISPLAY_INIT_FAILED reason=%s recovery=restart\n", reason);
  // Panic/reset preserves the unfinished boot stage. The existing retained
  // early-failure policy enters safe mode after repeated failed boots.
  std::abort();
}

void setupDisplay() {
  Serial.println("Initializing Arduino_GFX display...");

  // Initialize display
  gfx->begin();
  delay(100); // Let display stabilize

  // Rotation is a hardware-target choice. The square 1.75-inch device boots
  // at 90 degrees; the rectangular 2.06-inch device remains at 0 degrees.
  // Ignore legacy NVS values written by older versions of the iOS app.
  uint8_t rotation = sanitizeDisplayRotation(
      waveshare_board::display::DEFAULT_ROTATION);
  displayRotation = rotation; // Store globally for touch coordinate rotation
  Serial.printf("Loaded target display rotation: %u\n", rotation);

  // ============================================================================
  // DISPLAY ROTATION
  // ============================================================================
  // Arduino_GFX's CO5300 driver does not support axis-swapping rotation. Keep
  // the controller at the vendor-verified native orientation and rotate the
  // 1.75-inch target's LVGL framebuffer during flush instead. The rectangular
  // 2.06-inch target remains native.
  applyCo5300Rotation(rotation);

  // DisplayPowerManager loads the saved percentage before panel init and owns
  // every later brightness/off/restore transition.
  Serial.println("Turning on display and setting brightness...");
  if (!displayPowerManager.initializePanel()) {
    Serial.println("DisplayPower: panel state tracking unavailable");
  }
  delay(50);
  if constexpr (kSentInStrips) {
    if (!panel_strip_sender::begin())
      failDisplayInitialization("strip_sender");
  }

#ifdef WAVESHARE_DISPLAY_TEST
  drawDisplayTestPatterns(rotation);
#endif

  // Establish the background before the first UI frame.
  gfx->fillScreen(0x0000); // BLACK
#if defined(WAVESHARE_AMOLED_175) && !defined(WAVESHARE_DISPLAY_TEST) && \
    !defined(WAVESHARE_DISPLAY_PROBE)
  // Give immediate visual feedback while storage/map recovery and application
  // services initialize. Reuse the canonical wordmark, with native-panel
  // rotation and alpha composited onto black. LVGL later replaces this image
  // through its unchanged full-screen flush; boot readiness is unchanged.
  const uint32_t logoStartUs = micros();
  const early_boot_logo::Image logo{
      bicino_logo.data, bicino_logo.data_size,
      static_cast<uint16_t>(bicino_logo.header.w),
      static_cast<uint16_t>(bicino_logo.header.h),
      static_cast<uint16_t>(bicino_logo.header.stride)};
  const bool logoDrawn =
      bicino_logo.header.cf == LV_COLOR_FORMAT_RGB565A8 &&
      early_boot_logo::drawCentered(
          logo, SCREEN_WIDTH, SCREEN_HEIGHT,
          rotation == waveshare_board::display::ROTATION_90,
          [](uint16_t x, uint16_t y, uint16_t *pixels, uint16_t width) {
            gfx->draw16bitRGBBitmap(x, y, pixels, width, 1);
          });
  Serial.printf("BOOT_VISUAL schema=1 milestone=logo drawn=%u uptimeMs=%lu "
                "drawUs=%lu\n", logoDrawn ? 1U : 0U,
                static_cast<unsigned long>(millis()),
                static_cast<unsigned long>(micros() - logoStartUs));
#endif
  Serial.println("Arduino_GFX display ready");
}

void setupLVGLforArduinoGFX() {
  Serial.println("Initializing LVGL 9 with Arduino_GFX...");

  full_screen_rgb565_buffer_ready = false;

  lv_init();

  // Create display using LVGL 9 API
  display = lv_display_create(SCREEN_WIDTH, SCREEN_HEIGHT);
  if (display == NULL) {
    Serial.println("ERROR: LVGL display creation failed!");
    failDisplayInitialization("display_object");
  }

  // Set flush callback
  lv_display_set_flush_cb(display, my_disp_flush);

  const size_t bufSize = static_cast<size_t>(SCREEN_WIDTH) * SCREEN_HEIGHT;
  const auto buffers = full_frame_allocation::reserve(
      bufSize, kSentInStrips && DEVICE_REMOTE_DEBUG,
      [](size_t bytes) { return heap_caps_aligned_alloc(
          16, bytes, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT); },
      [](void *buffer) { heap_caps_free(buffer); });
  if (!buffers.ready())
    failDisplayInitialization("full_frame_buffers");
  disp_draw_buf = static_cast<lv_color_t *>(buffers.draw);
  disp_rotation_buf = static_cast<lv_color_t *>(buffers.rotation);

  // FORCE Display Color Format to RGB565
  lv_display_set_color_format(display, LV_COLOR_FORMAT_RGB565);
  Serial.printf("Display Color Format set to: %d (RGB565=%d)\n",
                lv_display_get_color_format(display), LV_COLOR_FORMAT_RGB565);

  // Set display buffers using LVGL 9 API - FULL mode to avoid stripe artifacts
  lv_display_set_buffers(display, disp_draw_buf, NULL,
                         bufSize * sizeof(uint16_t), // RGB565 = 2 bytes
                         LV_DISPLAY_RENDER_MODE_FULL);
  full_screen_rgb565_buffer_ready =
      bufSize == static_cast<uint32_t>(SCREEN_WIDTH * SCREEN_HEIGHT);

  Serial.println("✓ LVGL 9 Display registered");

  // Initialize touch driver using LVGL 9 API
  lv_indev_t *indev_drv = lv_indev_create();
  lv_indev_set_type(indev_drv, LV_INDEV_TYPE_POINTER);
  lv_indev_set_read_cb(indev_drv, my_touchpad_read);

  Serial.println("✓ LVGL 9 Touch driver registered");
  Serial.println("LVGL 9 initialized with Arduino_GFX");
}

#endif  // WAVESHARE_AMOLED_175 || WAVESHARE_AMOLED_206
