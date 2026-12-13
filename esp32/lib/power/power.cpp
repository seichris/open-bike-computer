/**
 * @file power.cpp
 * @author Jordi Gauchía (jgauchia@jgauchia.com)
 * @brief  ESP32 Power Management functions
 * @version 0.2.2
 * @date 2025-05
 */

#include "power.hpp"
#include <SPI.h>
#include <WiFi.h>
#include "../waveshare_board/i2c_bus.hpp"
#include <driver/rtc_io.h>
#include <esp_attr.h>
#include <esp_bt.h>
#ifndef CONFIG_BT_NIMBLE_ENABLED
#include <esp_bt_main.h>
#endif
#include <esp_system.h>
#include <esp_wifi.h>
#include "../gui/src/globalGuiDef.h"
#include "lvgl.h"
#include "../tft/tft.hpp"
#include "pwr_key_wake.hpp"
#include "../board/board.hpp"
#include "../waveshare_board/qmi8658.hpp"
#include "sleep_audit.hpp"
#include "sleep_audit_policy.hpp"
#include "../ride_diagnostics/ride_diagnostics.hpp"
#include "../display_power/display_power.hpp"
#include "power_metrics.hpp"
#include <Arduino_GFX_Library.h>

#include "hal.hpp"
#include "../ble_navigation/ble_navigation.hpp"
#include "../speaker/speaker.hpp"

void Power::begin() {
  if (esp_reset_reason() != ESP_RST_SW) {
    shutdown_barrier::resetBusRecoveryState(retainedBusRecovery_);
  }
  sleep_audit::begin();
  // Radio shutdown touches Arduino/IDF subsystems and must not run from the
  // global Power object's constructor before framework initialization.
  WiFi.disconnect(true);
  WiFi.mode(WIFI_OFF);
  btStop();
  esp_bt_controller_disable();
  esp_wifi_stop();
}

/**
 * @brief Deep Sleep Mode
 *
 */
void Power::powerDeepSleep() {
  if (!shutdownBarrier_.permit()) return;
  int32_t bluedroidStopResult = sleep_audit::policy::kNotAttempted;
  int32_t bluetoothStopResult = sleep_audit::policy::kNotAttempted;
#ifndef CONFIG_BT_NIMBLE_ENABLED
  bluedroidStopResult = esp_bluedroid_disable();
#endif
  bluetoothStopResult = esp_bt_controller_disable();
  // The internal network owner has already stopped Wi-Fi and drained before
  // the permit was issued. Never touch its driver from this UI stack.
  const int32_t wifiStopResult = sleep_audit::policy::kNotAttempted;
  esp_deep_sleep_disable_rom_logging();
  delay(10);


  const int32_t wakeConfigResult = esp_sleep_enable_ext1_wakeup(
      1ull << BOARD_BOOT_PIN, ESP_EXT1_WAKEUP_ANY_LOW);
  // BOOT is configured first and on its own: the PWR-key wake only adds to it
  // and leaves it as the wake input whenever its own setup fails. The I2C bus
  // was released in powerOffPeripherals(), so its pins are free to lend.
  const uint64_t powerKeyWakeMask = pwr_key_wake::armAfterBusRelease();
  sleep_audit::entering(wifiStopResult, bluetoothStopResult, bluedroidStopResult,
                         wakeConfigResult,
                         (1ull << BOARD_BOOT_PIN) | powerKeyWakeMask,
                         static_cast<uint8_t>(digitalRead(BOARD_BOOT_PIN)));
  esp_deep_sleep_start();
}

/**
 * @brief Sleep Mode Timer
 *
 * @param millis
 */
void Power::powerLightSleepTimer(int millis) {
  if (!shutdownBarrier_.permit()) return;
  esp_sleep_enable_timer_wakeup(millis * 1000);
  esp_light_sleep_start();
}

/**
 * @brief Sleep Mode
 *
 */
void Power::powerLightSleep() {
  if (!shutdownBarrier_.permit()) return;
  esp_sleep_enable_ext1_wakeup(1ull << BOARD_BOOT_PIN, ESP_EXT1_WAKEUP_ANY_LOW);
  esp_light_sleep_start();
}

/**
 * @brief Power off peripherals devices
 */
void Power::powerOffPeripherals() {
  displayPowerManager.requestState(display_power::State::Off);
  const bool panelChangeApplied = displayPowerManager.applyPendingPanelChange();
  sleep_audit::panelRequested(panelChangeApplied);
  SPI.end();
#if defined(WAVESHARE_IMU_DIAGNOSTICS) || defined(RIDE_AUTOMATION_SHADOW)
  if constexpr (board::power::qualifiedPowerControl) {
    // All readers have drained. A missing or unresponsive sensor must not
    // strand the whole board awake. Retain the verified outcome across sleep.
    sleep_audit::imuStandby(
        static_cast<uint8_t>(waveshare_board::imu::prepareForSleep()));
  }
#endif
  // Last use of the PMIC before the bus goes away: only a PWR press from here
  // on may wake the board.
  pwr_key_wake::prepareBeforeBusRelease();
  bool busReleased = false;
  for (uint8_t attempt = 0; attempt < shutdown_barrier::kBusReleaseAttempts;
       ++attempt) {
    if (waveshare_board::i2c::closeForShutdown()) {
      busReleased = true;
      break;
    }
    if (attempt + 1U < shutdown_barrier::kBusReleaseAttempts) {
      delay(shutdown_barrier::kBusReleaseRetryDelayMs);
    }
  }
  if (!busReleased) {
    shutdownBarrier_.failBusRelease();
    Serial.println("POWER_BARRIER: bus release failed, sleep inhibited");
    return;
  }
  shutdown_barrier::resetBusRecoveryState(retainedBusRecovery_);
  sleep_audit::peripheralsReturned();
}

/**
 * @brief Core light suspend and TFT off
 */
void Power::deviceSuspend() {
  // Explicit suspend has no reversible storage/recorder barrier yet. Automatic
  // IDF light sleep remains managed by the existing domain locks.
  Serial.println("POWER_BARRIER: explicit suspend deferred (no resume barrier)");
}

/**
 * @brief Power off peripherals and deep sleep
 *
 */
void Power::deviceShutdown() {
  shutdownRequested_.store(true, std::memory_order_release);
}

void Power::deviceRestart() {
  restartRequested_.store(true, std::memory_order_release);
  deviceShutdown();
}

void Power::deviceStartupAbortRestart() {
  startupAbortRestart_.store(true, std::memory_order_release);
  deviceRestart();
}

void Power::configureShutdown(bool (*begin)(), bool (*drain)(),
                              bool (*renderer)(), bool (*accepted)(),
                              bool (*storage)(), uint64_t (*progress)()) {
  beginShutdown_ = begin;
  drainShutdown_ = drain;
  stopRenderer_ = renderer;
  acceptedWork_ = accepted;
  stopStorage_ = storage;
  progress_ = progress;
}

#if defined(ESP_PLATFORM)
RTC_NOINIT_ATTR
#endif
shutdown_barrier::BusRecoveryState Power::retainedBusRecovery_;

bool Power::processShutdown() {
  if (!shutdownRequested_.load(std::memory_order_acquire)) return false;
  using shutdown_barrier::Stage;
  if (shutdownBarrier_.stage() == Stage::Idle) {
    shutdownBarrier_.request(millis());
#if defined(WAVESHARE_AMOLED_175) || defined(WAVESHARE_AMOLED_206)
    sleep_audit::RequestContext context;
    context.configuredTimeoutSeconds = mapRenderSettings.disconnectedSleepTimeoutSeconds;
    context.connected = bleNavServer.isConnected();
    context.displayState = static_cast<uint8_t>(displayPowerManager.state());
    context.audioPlaying = waveshare_board::speaker::isPlaying();
    sleep_audit::requested(context);
#endif
    // No callbacks, no permit. Early/partial startup safely stays awake.
    if (beginShutdown_ != nullptr) beginShutdown_();
    if (progress_ != nullptr) lastProgress_ = progress_();
  }
  const Stage stage = shutdownBarrier_.stage();
  bool drained = false, renderer = false, sealed = false, storageStopped = false;
  if (stage == Stage::Drain && progress_ != nullptr) {
    const uint64_t progress = progress_();
    if (progress != lastProgress_) {
      lastProgress_ = progress;
      shutdownBarrier_.noteProgress(millis());
    }
  }
  if ((stage == Stage::Drain ||
       (stage == Stage::Deferred && shutdownBarrier_.failedStage() == Stage::Drain)) &&
      drainShutdown_ != nullptr)
    drained = drainShutdown_();
  if (stage == Stage::Renderer && stopRenderer_ != nullptr)
    renderer = stopRenderer_();
  if (stage == Stage::Diagnostics)
    sealed = ride_diagnostics::pollShutdownQuiescence();
  if (stage == Stage::Storage && stopStorage_ != nullptr)
    storageStopped = stopStorage_();
  const bool accepted = acceptedWork_ != nullptr && acceptedWork_();
  const uint32_t now = millis();
  if (stage == Stage::Deferred &&
      shutdownBarrier_.failedStage() == Stage::Drain &&
      drained && !accepted &&
      startupAbortRestart_.load(std::memory_order_acquire)) {
    shutdownBarrier_.resumeDeferredDrain(now);
  }
  shutdownBarrier_.poll(now, drained, renderer, sealed, storageStopped,
                       accepted);
  if (shutdownBarrier_.stage() == Stage::Deferred && stage != Stage::Deferred) {
    ride_diagnostics::noteShutdownDeferred(
        static_cast<uint8_t>(shutdownBarrier_.failedStage()));
    Serial.printf("POWER_BARRIER: shutdown deferred stage=%u; no sleep permit\n",
                  static_cast<unsigned>(shutdownBarrier_.failedStage()));
    if (deferredNotice_ != nullptr)
      deferredNotice_(static_cast<uint8_t>(shutdownBarrier_.failedStage()));
  }
  if (shutdownBarrier_.permit()) {
    sleep_audit::recorderSealed(true);
    if (restartRequested_.load(std::memory_order_acquire)) ESP.restart();
    powerOffPeripherals();
    powerDeepSleep();
    if (shutdownBarrier_.takeBusReleaseRecoveryRestart()) {
      ride_diagnostics::noteShutdownDeferred(
          static_cast<uint8_t>(shutdownBarrier_.failedStage()));
      if (shutdown_barrier::allowBusRecoveryRestart(retainedBusRecovery_,
                                                    true)) {
        Serial.printf(
            "POWER_BARRIER: bus release failed after drain; controlled restart "
            "(%u/%u)\n",
            static_cast<unsigned>(retainedBusRecovery_.consecutiveRestarts),
            static_cast<unsigned>(
                shutdown_barrier::kMaxConsecutiveBusRecoveryRestarts));
        delay(shutdown_barrier::kBusRecoveryRestartDelayMs);
        ESP.restart();
      } else {
        Serial.println(
            "POWER_BARRIER: bus release restart limit reached; sleep "
            "inhibited");
      }
    }
  }
  // Drain must keep servicing renderer/rollback mailboxes. Once stopped, do
  // not let ordinary UI work start readers or new storage commands again.
  return shutdownBarrier_.stage() != Stage::Drain &&
      !(shutdownBarrier_.stage() == Stage::Deferred &&
        shutdownBarrier_.failedStage() == Stage::Drain);
}
