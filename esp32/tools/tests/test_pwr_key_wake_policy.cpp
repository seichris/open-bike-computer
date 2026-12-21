// Portable decisions of the PWR-key deep-sleep wake, plus the real board
// definition of each target so a wrong pin or route cannot hide behind a test
// fixture. Compiled once per board; see tools/development/checks.json.

// Only a profile that defines the flag to a non-zero value builds the feature.
#if defined(PWR_KEY_DEEP_SLEEP_WAKE) && PWR_KEY_DEEP_SLEEP_WAKE
#define TEST_EXPECTS_FEATURE_BUILD 1
#else
#define TEST_EXPECTS_FEATURE_BUILD 0
#endif

#include <cassert>
#include <cstdint>
#include <cstring>

#include "../../include/hal.hpp"
#include "../../lib/power/pmu_key_poll_program.hpp"
#include "../../lib/power/pwr_key_wake.hpp"
#include "../../lib/waveshare_board/axp2101_register_policy.hpp"

namespace {

using board::PowerKeyWake;
using pwr_key_wake::policy::ArmResult;
using pwr_key_wake::policy::WakePressGate;
using State = WakePressGate::State;
namespace policy = pwr_key_wake::policy;
namespace pmu = waveshare_board::axp2101::register_policy;

// ---- The build gate -------------------------------------------------------

// A profile that does not ask for the feature gets none of it.
static_assert(policy::kBuildEnabled == (TEST_EXPECTS_FEATURE_BUILD != 0));
static_assert(pwr_key_wake::kBuildEnabled == policy::kBuildEnabled);
static_assert(policy::effectiveSource(PowerKeyWake::LevelGpio, false) ==
              PowerKeyWake::None);
static_assert(policy::effectiveSource(PowerKeyWake::PmuEventPoll, false) ==
              PowerKeyWake::None);
static_assert(policy::effectiveSource(PowerKeyWake::LevelGpio, true) ==
              PowerKeyWake::LevelGpio);
static_assert(policy::effectiveSource(PowerKeyWake::PmuEventPoll, true) ==
              PowerKeyWake::PmuEventPoll);
static_assert(policy::effectiveSource(PowerKeyWake::None, true) ==
              PowerKeyWake::None);

#if !TEST_EXPECTS_FEATURE_BUILD
void testDisabledBuildDoesNothing() {
  pwr_key_wake::reclaimPinsAtBoot();
  pwr_key_wake::reportBoot();
  pwr_key_wake::prepareBeforeBusRelease();
  // No wake input is added to the BOOT mask and no boot counts as a key wake.
  assert(pwr_key_wake::armAfterBusRelease() == 0);
  assert(!pwr_key_wake::bootWokenByPowerKey());
}
#endif

// ---- Which wake cause belongs to the key ----------------------------------

// BOOT is EXT1 on every board and must never read as a key wake, or a BOOT
// wake would swallow the rider's next PWR press.
constexpr bool neverAKeyWake(uint32_t cause) {
  return !policy::wokenByPowerKey(PowerKeyWake::None, cause) &&
         (cause == policy::kWakeCauseExt0 ||
          !policy::wokenByPowerKey(PowerKeyWake::LevelGpio, cause)) &&
         (cause == policy::kWakeCauseUlp ||
          !policy::wokenByPowerKey(PowerKeyWake::PmuEventPoll, cause));
}
constexpr bool noOtherCauseIsAKeyWake() {
  for (uint32_t cause = 0; cause < 32; ++cause) {
    if (!neverAKeyWake(cause)) return false;
  }
  return true;
}
static_assert(noOtherCauseIsAKeyWake());
static_assert(policy::wokenByPowerKey(PowerKeyWake::LevelGpio,
                                      policy::kWakeCauseExt0));
static_assert(policy::wokenByPowerKey(PowerKeyWake::PmuEventPoll,
                                      policy::kWakeCauseUlp));
static_assert(!policy::wokenByPowerKey(PowerKeyWake::LevelGpio,
                                       policy::kWakeCauseExt1));
static_assert(!policy::wokenByPowerKey(PowerKeyWake::PmuEventPoll,
                                       policy::kWakeCauseExt1));
// A power-on or reset boot reports cause 0.
static_assert(!policy::wokenByPowerKey(PowerKeyWake::LevelGpio, 0));
static_assert(!policy::wokenByPowerKey(PowerKeyWake::PmuEventPoll, 0));

// A level wake is armed only on an idle key net: active-high SYS_OUT must be
// low, and an active-low net would have to be high.
static_assert(policy::levelKeyIdle(false, true));
static_assert(!policy::levelKeyIdle(true, true));
static_assert(policy::levelKeyIdle(true, false));
static_assert(!policy::levelKeyIdle(false, false));

// ---- The wake press stays silent ------------------------------------------

void testOrdinaryBootNeverDropsAKeyEvent() {
  // Power-on, reset or a BOOT wake: whatever the PMU has latched.
  for (int latched = 0; latched < 8; ++latched) {
    WakePressGate gate;
    gate.begin(false, (latched & 4) != 0, (latched & 2) != 0,
               (latched & 1) != 0, 1000);
    assert(gate.state() == State::Idle);
    for (uint32_t t = 1000; t < 12000; t += 37) {
      assert(!gate.swallow(false, false, t));
      assert(!gate.swallow(false, true, t));
    }
  }
  // A gate that begin() was never called on is also open.
  WakePressGate untouched;
  assert(!untouched.swallow(false, true, 0));
}

void testKeyStillHeldAsBootStarts() {
  WakePressGate gate;
  // Press latched, no release yet.
  gate.begin(true, true, true, false, 900);
  assert(gate.state() == State::AwaitingRelease);
  // Held for another 1.5 s: every batch is dropped, also the empty ones.
  for (uint32_t t = 900; t < 2400; t += 10) assert(gate.swallow(false, false, t));
  // The release arrives. The PMU reports the short press with it or just
  // after, and both belong to the wake press.
  assert(gate.swallow(false, true, 2400));
  assert(gate.state() == State::Settling);
  assert(gate.swallow(false, false, 2410));
  assert(gate.swallow(false, true, 2400 + WakePressGate::kSettleMs - 1));
  // Then the gate is out of the way: the next press is the rider's.
  assert(!gate.swallow(false, false, 2400 + WakePressGate::kSettleMs));
  assert(gate.state() == State::Idle);
  assert(!gate.swallow(false, true, 2400 + WakePressGate::kSettleMs + 1));
  assert(!gate.swallow(false, true, 60000));
}

void testKeyReleasedBeforeEventReadingStarts() {
  WakePressGate gate;
  // A quick tap: press and release are both latched by the time the firmware
  // reads them, and reading cleared them.
  gate.begin(true, true, true, true, 700);
  assert(gate.state() == State::Settling);
  assert(gate.swallow(false, false, 700));
  assert(gate.swallow(false, false, 700 + WakePressGate::kSettleMs - 1));
  assert(!gate.swallow(false, false, 700 + WakePressGate::kSettleMs));
  // A deliberate press a moment later is delivered whole.
  assert(!gate.swallow(true, false, 1200));
  assert(!gate.swallow(false, true, 1400));

  // A release without a visible press edge is the same case.
  WakePressGate releaseOnly;
  releaseOnly.begin(true, true, false, true, 700);
  assert(releaseOnly.state() == State::Settling);
}

void testNextPressDuringSettleIsDelivered() {
  for (bool wakeReleasedBeforeBoot : {false, true}) {
    WakePressGate gate;
    gate.begin(true, true, true, wakeReleasedBeforeBoot, 700);
    if (!wakeReleasedBeforeBoot) {
      assert(gate.swallow(false, true, 710));
    }
    assert(gate.state() == State::Settling);
    assert(!gate.swallow(true, false, 750));
    assert(gate.state() == State::Idle);
    assert(!gate.swallow(false, true, 850));
  }
}

void testKeyWakeWithNothingLatched() {
  // The wake press was already acknowledged, or the wake was a false one: no
  // press is in progress, so nothing may be dropped.
  WakePressGate gate;
  gate.begin(true, true, false, false, 500);
  assert(gate.state() == State::Idle);
  assert(!gate.swallow(false, false, 500));
  assert(!gate.swallow(false, true, 501));
}

void testUnreadableEventsAreBounded() {
  WakePressGate gate;
  gate.begin(true, false, false, false, 100);
  assert(gate.state() == State::AwaitingRelease);
  assert(gate.swallow(false, false, 100));
  assert(gate.swallow(false, false, 100 + WakePressGate::kMaxHoldMs - 1));
  // A release edge that never shows up cannot close the gate for good.
  assert(!gate.swallow(false, false, 100 + WakePressGate::kMaxHoldMs));
  assert(gate.state() == State::Idle);
  assert(!gate.swallow(false, true, 100 + WakePressGate::kMaxHoldMs + 1));
}

void testGateOutlastsAnyPossibleHold() {
  // The PMU cuts power at kHardOffHoldMs, so no wake press is still down
  // after it; the bound has to cover that and stay small enough that a lost
  // edge costs the rider one press at most.
  static_assert(WakePressGate::kMaxHoldMs > policy::kHardOffHoldMs);
  static_assert(WakePressGate::kMaxHoldMs <= policy::kHardOffHoldMs + 5000);
  static_assert(WakePressGate::kSettleMs >= 100);
  static_assert(WakePressGate::kSettleMs <= 500);

  WakePressGate gate;
  gate.begin(true, true, true, false, 0);
  // Released just before the PMU would cut power.
  assert(gate.swallow(false, false, policy::kHardOffHoldMs - 100));
  assert(gate.swallow(false, true, policy::kHardOffHoldMs - 50));
  assert(gate.state() == State::Settling);
}

void testMillisecondCounterWrap() {
  const uint32_t start = UINT32_MAX - 100;
  WakePressGate gate;
  gate.begin(true, true, true, false, start);
  assert(gate.swallow(false, false, start + 50));
  assert(gate.swallow(false, false, start + 150));  // wrapped to 49
  assert(gate.swallow(false, true, start + 300));
  assert(gate.state() == State::Settling);
  assert(gate.swallow(false, false, start + 300 + WakePressGate::kSettleMs - 1));
  assert(!gate.swallow(false, false, start + 300 + WakePressGate::kSettleMs));

  WakePressGate bounded;
  bounded.begin(true, false, false, false, start);
  assert(bounded.swallow(false, false, start + WakePressGate::kMaxHoldMs - 1));
  assert(!bounded.swallow(false, false, start + WakePressGate::kMaxHoldMs));
}

void testSecondBeginReplacesTheFirst() {
  WakePressGate gate;
  gate.begin(true, true, true, false, 0);
  assert(gate.state() == State::AwaitingRelease);
  gate.begin(false, true, true, false, 10);
  assert(gate.state() == State::Idle);
  assert(!gate.swallow(false, false, 20));
}

void testArmResultNamesAreDistinct() {
  const ArmResult all[] = {
      ArmResult::NotAttempted,           ArmResult::Armed,
      ArmResult::PmuEventsUnavailable,   ArmResult::BusNotIdle,
      ArmResult::ProgramRejected,        ArmResult::WakeSourceRejected,
      ArmResult::CoprocessorStartFailed, ArmResult::KeyActiveAtSleep,
  };
  for (const ArmResult a : all) {
    assert(std::strcmp(policy::armResultName(a), "unknown") != 0);
    for (const ArmResult b : all) {
      if (a != b) {
        assert(std::strcmp(policy::armResultName(a),
                           policy::armResultName(b)) != 0);
      }
    }
  }
  // Retained across deep sleep as a byte; an out-of-range value from a
  // different image must not be mistaken for a result.
  assert(std::strcmp(policy::armResultName(static_cast<ArmResult>(200)),
                     "unknown") == 0);
  static_assert(static_cast<uint8_t>(ArmResult::NotAttempted) == 0);
  static_assert(static_cast<uint8_t>(ArmResult::Armed) == 1);
}

// ---- The PMU events the feature relies on ---------------------------------

// AXP2101 IRQ enable 1 / IRQ status 1: bit 3 short press, bit 1 PWRON falling
// edge (key down), bit 0 PWRON rising edge (key up). The two registers are the
// only ones the firmware may write, and the coprocessor reads the status only.
static_assert(pmu::DEVICE_ADDRESS == 0x34);
static_assert(pmu::INTERRUPT_ENABLE_1 == 0x41);
static_assert(pmu::INTERRUPT_STATUS_1 == 0x49);
static_assert(pmu::POWER_BUTTON_SHORT_PRESS_EVENT == 0x08);
static_assert(pmu::POWER_BUTTON_PRESS_EDGE_EVENT == 0x02);
static_assert(pmu::POWER_BUTTON_RELEASE_EDGE_EVENT == 0x01);
static_assert(pmu::POWER_BUTTON_EVENT_MASK == 0x0B);
static_assert(pmu::isWriteAllowed(pmu::INTERRUPT_ENABLE_1));
static_assert(pmu::isWriteAllowed(pmu::INTERRUPT_STATUS_1));
static_assert(!pmu::isWriteAllowed(pmu::POWER_BUTTON_CONFIG_REGISTER));

// ---- The board under test --------------------------------------------------

constexpr uint8_t kLastRtcGpio = 21;  // ESP32-S3: GPIO0..21 are RTC IOs

// BOOT stays the active-low EXT1 wake input on GPIO0 on every board.
static_assert(board::buttons::boot == 0);
static_assert(BOARD_BOOT_PIN == board::buttons::boot);
static_assert(board::buttons::boot <= kLastRtcGpio);

#if defined(WAVESHARE_AMOLED_175)
// Plain 1.75 and its GNSS variant: retained vendor schematic, PWR reaches
// AXP2101 PWRON only; SYS_OUT and the PMU interrupt end at the TCA9554
// (EXIO4, EXIO5), whose own interrupt is not routed to the SoC.
static_assert(board::buttons::powerKeyWake == PowerKeyWake::PmuEventPoll);
static_assert(board::buttons::powerKeyLevel == board::noPin);
// ESP_SDA=GPIO15, ESP_SCL=GPIO14, both RTC IOs the coprocessor can drive.
static_assert(board::i2c::sda == 15);
static_assert(board::i2c::scl == 14);
static_assert(board::i2c::sda <= kLastRtcGpio);
static_assert(board::i2c::scl <= kLastRtcGpio);
static_assert(board::i2c::sda != board::buttons::boot);
static_assert(board::i2c::scl != board::buttons::boot);
// The image the firmware loads: built from the same constants.
constexpr pmu_key_poll::Program kProgram = pmu_key_poll::build(
    {board::i2c::sda, board::i2c::scl, pmu::DEVICE_ADDRESS,
     pmu::INTERRUPT_STATUS_1, pmu::POWER_BUTTON_PRESS_EDGE_EVENT});
static_assert(kProgram.valid);
static_assert(kProgram.binaryWords * sizeof(uint32_t) <=
              pmu_key_poll::kReservedBytes);
// Waking on the press edge, not on the short-press event the PMU reports at
// release: the board wakes while the key goes down.
static_assert((pmu::POWER_BUTTON_PRESS_EDGE_EVENT &
               pmu::POWER_BUTTON_SHORT_PRESS_EVENT) == 0);
#if defined(WAVESHARE_AMOLED_175_GNSS)
// The receiver hangs off the same two wires; the route is unchanged.
static_assert(board::gnss::fitted);
#endif
#elif defined(WAVESHARE_AMOLED_206)
// Retained vendor schematic: SYS_OUT (PWRON inverted by a BSS138, 10 k to
// 3V3) on GPIO10; the vendor ButtonTest reads it active-high.
static_assert(board::buttons::powerKeyWake == PowerKeyWake::LevelGpio);
static_assert(board::buttons::powerKeyLevel == 10);
static_assert(board::buttons::powerKeyLevelActiveHigh);
// EXT0 needs an RTC IO, and it must not be the active-low BOOT input or a
// pin another function of this board owns.
static_assert(board::buttons::powerKeyLevel <= kLastRtcGpio);
static_assert(board::buttons::powerKeyLevel != board::buttons::boot);
static_assert(board::buttons::powerKeyLevel != board::i2c::sda);
static_assert(board::buttons::powerKeyLevel != board::i2c::scl);
static_assert(board::buttons::powerKeyLevel != board::touch::interrupt);
static_assert(board::buttons::powerKeyLevel != board::touch::reset);
static_assert(board::buttons::powerKeyLevel != TFT_QSPI_CLK);
#elif defined(WAVESHARE_EPAPER_397)
// No route has been examined for this board: BOOT and its side keys only.
static_assert(board::buttons::powerKeyWake == PowerKeyWake::None);
static_assert(board::buttons::powerKeyLevel == board::noPin);
#else
#error Select the board under test
#endif

// A level route names its pin; every other route names none.
static_assert((board::buttons::powerKeyWake == PowerKeyWake::LevelGpio) ==
              (board::buttons::powerKeyLevel != board::noPin));

}  // namespace

int main() {
#if TEST_EXPECTS_FEATURE_BUILD
  pwr_key_wake::BootSnapshot snapshot{};
  snapshot.armed = ArmResult::Armed;
  snapshot.wakeCause = 3;
  snapshot.coprocessorTimerWasEnabled = true;
  snapshot.pollStateRead = true;
  snapshot.strikes = 2;
  snapshot.lastBusFault = "none";
  snapshot.lastReason = 1;
  snapshot.lastStatus = 0x80;
  char state[256] = {};
  assert(!snapshot.formatPollAudit(state, 16));
  assert(snapshot.formatPollAudit(state, sizeof(state)));
  assert(std::strcmp(state,
      "source=pmu_event_poll;armed=armed;wake_cause=3;coprocessor_timer=1;"
      "poll_state_read=1;strikes=2;last_reason=1;last_status=0x0080;bus_faults=0;"
      "last_bus_fault=none;nack_shift=0x0000") == 0);
  snapshot.busFaults = 65535;
  snapshot.lastBusFault = "write_addr_nack";
  snapshot.lastStatus = 0xFFFF;
  snapshot.nackShift = 0xD100;
  assert(snapshot.formatPollAudit(state, sizeof(state)));
  assert(std::strstr(state, "last_status=0xFFFF;bus_faults=65535;"
                            "last_bus_fault=write_addr_nack;nack_shift=0xD100") != nullptr);
  // The longest record still fits the buffer sleep_audit.cpp formats it into.
  snapshot.armed = ArmResult::CoprocessorStartFailed;
  snapshot.wakeCause = 0xFFFFFFFFu;
  snapshot.strikes = snapshot.lastReason = snapshot.nackShift = 0xFFFF;
  assert(snapshot.formatPollAudit(state, sizeof(state)));
  assert(std::strstr(state, ";nack_shift=0xFFFF") ==
         state + std::strlen(state) - 18);
#endif
#if !TEST_EXPECTS_FEATURE_BUILD
  testDisabledBuildDoesNothing();
#endif
  testOrdinaryBootNeverDropsAKeyEvent();
  testKeyStillHeldAsBootStarts();
  testKeyReleasedBeforeEventReadingStarts();
  testNextPressDuringSettleIsDelivered();
  testKeyWakeWithNothingLatched();
  testUnreadableEventsAreBounded();
  testGateOutlastsAnyPossibleHold();
  testMillisecondCounterWrap();
  testSecondBeginReplacesTheFirst();
  testArmResultNamesAreDistinct();
  return 0;
}
