#include "pwr_key_wake.hpp"

#if PWR_KEY_DEEP_SLEEP_WAKE
/**
 * @file pwr_key_wake.cpp
 * @brief Deep-sleep wake on the PMIC PWR key, per the board's route.
 *
 * LevelGpio (2.06): SYS_OUT is on an RTC GPIO, so EXT0 wakes on its level
 * while EXT1 keeps watching BOOT. The two sources need opposite levels, and
 * the ESP32-S3 has one EXT1 mode for all its pins, which is why the key gets
 * EXT0 instead of a second EXT1 pin.
 *
 * PmuEventPoll (1.75 and its GNSS variant): the key reaches only the PMU.
 * The ULP-FSM program of pmu_key_poll_program.hpp reads the PMU's latched
 * key event over the I2C pins, which this file lends to the RTC domain for
 * the time the main cores sleep and takes back first thing at boot.
 */

#include <Arduino.h>
#include <driver/rtc_io.h>
#include <esp_attr.h>
#include <esp_rom_sys.h>
#include <esp_sleep.h>
#include <sdkconfig.h>
#include <soc/reg_base.h>
#include <soc/rtc_cntl_reg.h>
#include <soc/rtc_io_reg.h>
#include <soc/soc.h>
#include <soc/soc_caps.h>

#include "../board/board.hpp"
#include "../waveshare_board/axp2101.hpp"
#include "../waveshare_board/axp2101_register_policy.hpp"
#include "pmu_key_poll_program.hpp"

// Last: the SDK header defines R0..R3 and its instruction names as macros.
#include <esp32s3/ulp.h>
#include <ulp_common.h>

#if !CONFIG_ULP_COPROC_ENABLED || !CONFIG_ULP_COPROC_TYPE_FSM
#error "PWR_KEY_DEEP_SLEEP_WAKE needs the ULP-FSM coprocessor of the Arduino core"
#endif

namespace pwr_key_wake {
namespace {

using board::PowerKeyWake;
namespace register_policy = waveshare_board::axp2101::register_policy;

constexpr PowerKeyWake kSource = policy::effectiveSource(
    board::buttons::powerKeyWake, policy::kBuildEnabled);
constexpr gpio_num_t kBootPin = static_cast<gpio_num_t>(board::buttons::boot);
// Only a LevelGpio board routes the key level to a pin; the others carry
// board::noPin there, which is not a GPIO number.
constexpr gpio_num_t kKeyLevelPin = static_cast<gpio_num_t>(
    kSource == PowerKeyWake::LevelGpio ? board::buttons::powerKeyLevel
                                       : board::buttons::boot);
constexpr gpio_num_t kSdaPin = static_cast<gpio_num_t>(board::i2c::sda);
constexpr gpio_num_t kSclPin = static_cast<gpio_num_t>(board::i2c::scl);

static_assert(kSource != PowerKeyWake::LevelGpio ||
                  (board::buttons::powerKeyLevel <= SOC_RTCIO_PIN_COUNT - 1 &&
                   board::buttons::powerKeyLevel != board::buttons::boot),
              "the PWR-key level needs its own RTC GPIO");
static_assert(board::buttons::boot <= SOC_RTCIO_PIN_COUNT - 1,
              "BOOT is the EXT1 wake input");

// The PMU register and bit the coprocessor reads. It sends nothing else.
constexpr pmu_key_poll::Program kPollProgram = pmu_key_poll::build({
    board::i2c::sda,
    board::i2c::scl,
    register_policy::DEVICE_ADDRESS,
    register_policy::INTERRUPT_STATUS_1,
    register_policy::POWER_BUTTON_PRESS_EDGE_EVENT,
});
static_assert(kSource != PowerKeyWake::PmuEventPoll || kPollProgram.valid,
              "the PMU key poll program does not assemble for this board");
static_assert(kPollProgram.binaryWords * sizeof(uint32_t) <=
                  CONFIG_ULP_COPROC_RESERVE_MEM,
              "the PMU key poll program exceeds the reserved RTC memory");
static_assert(pmu_key_poll::kReservedBytes <= CONFIG_ULP_COPROC_RESERVE_MEM);
static_assert(pmu_key_poll::rtc_register::kLastRtcIo ==
              SOC_RTCIO_PIN_COUNT - 1);

// ulp_fsm_encoding.hpp and pmu_key_poll_program.hpp carry their own copy of
// the instruction and register numbers so that the host can run the program.
// These hold the copies to the SDK this image is built with.
static_assert(sizeof(ulp_insn_t) == sizeof(uint32_t));

// Compare complete words against the SDK initializers. Bit-cast the active
// 32-bit field struct rather than the enclosing union or an inactive member.
//
// Only where the SDK and Espressif's assembler produce the same word. The
// SDK's stage-counter branches (I_BSL, I_BSGE, I_BSLE) do not: they put a
// 2-bit condition where the assembler writes a 3-bit selector, and a poll
// program built on I_BSL did not work on the 1.75 (ulp_fsm_encoding.hpp).
// Neither the encoder nor the program has them; do not add them back from
// this header.
constexpr ulp_insn_t kSdkStore = I_ST(R2, R3, 7);
constexpr ulp_insn_t kSdkLoad = I_LD(R1, R3, 7);
constexpr ulp_insn_t kSdkOr = I_ORR(R1, R2, R3);
constexpr ulp_insn_t kSdkBranchLess = I_BL(-11, 8);
constexpr ulp_insn_t kSdkBranchGreater = I_BG(11, 255);
constexpr ulp_insn_t kSdkMove = I_MOVR(R2, R3);
static_assert(__builtin_bit_cast(uint32_t, kSdkStore.st) ==
              ulp_fsm::store(ulp_fsm::r2, ulp_fsm::r3, 7));
static_assert(__builtin_bit_cast(uint32_t, kSdkLoad.ld) ==
              ulp_fsm::load(ulp_fsm::r1, ulp_fsm::r3, 7));
static_assert(__builtin_bit_cast(uint32_t, kSdkOr.alu_reg) ==
              ulp_fsm::orRegisters(ulp_fsm::r1, ulp_fsm::r2, ulp_fsm::r3));
static_assert(__builtin_bit_cast(uint32_t, kSdkBranchLess.b) ==
              ulp_fsm::jumpIfR0Less(-11, 8));
static_assert(__builtin_bit_cast(uint32_t, kSdkBranchGreater.b) ==
              ulp_fsm::jumpIfR0Greater(11, 255));
// I_MOVR() leaves the second operand field at R0. The assembler repeats the
// source register there, and so does ulp_fsm::moveRegister().
static_assert((__builtin_bit_cast(uint32_t, kSdkMove.alu_reg) |
               (static_cast<uint32_t>(R3) << 4)) ==
              ulp_fsm::moveRegister(ulp_fsm::r2, ulp_fsm::r3));

static_assert(OPCODE_WR_REG == ulp_fsm::opcode::writeRegister &&
              OPCODE_RD_REG == ulp_fsm::opcode::readRegister &&
              OPCODE_DELAY == ulp_fsm::opcode::delay &&
              OPCODE_ST == ulp_fsm::opcode::store &&
              OPCODE_ALU == ulp_fsm::opcode::alu &&
              OPCODE_BRANCH == ulp_fsm::opcode::branch &&
              OPCODE_END == ulp_fsm::opcode::end &&
              OPCODE_HALT == ulp_fsm::opcode::halt &&
              OPCODE_LD == ulp_fsm::opcode::load);
static_assert(SUB_OPCODE_ST == ulp_fsm::kStoreManual && SUB_OPCODE_END == 0);
static_assert(SUB_OPCODE_ALU_REG == ulp_fsm::alu::registers &&
              SUB_OPCODE_ALU_IMM == ulp_fsm::alu::immediate);
static_assert(ALU_SEL_ADD == ulp_fsm::alu::add &&
              ALU_SEL_SUB == ulp_fsm::alu::sub &&
              ALU_SEL_AND == ulp_fsm::alu::bitAnd &&
              ALU_SEL_OR == ulp_fsm::alu::bitOr &&
              ALU_SEL_MOV == ulp_fsm::alu::move &&
              ALU_SEL_LSH == ulp_fsm::alu::shiftLeft &&
              ALU_SEL_RSH == ulp_fsm::alu::shiftRight);
static_assert(SUB_OPCODE_B == ulp_fsm::branch::relativeOnR0 &&
              SUB_OPCODE_BX == ulp_fsm::branch::absolute);
static_assert(B_CMP_L == ulp_fsm::branch::r0Less &&
              B_CMP_G == ulp_fsm::branch::r0Greater &&
              B_CMP_E == ulp_fsm::branch::r0Equal);
static_assert(BX_JUMP_TYPE_DIRECT == ulp_fsm::branch::always);
static_assert(RD_REG_PERIPH_RTC_CNTL == ulp_fsm::peripheral::rtcCntl &&
              RD_REG_PERIPH_RTC_IO == ulp_fsm::peripheral::rtcIo);

// The SDK's I_WR_REG()/I_RD_REG() address arithmetic.
constexpr bool sameRegister(uint32_t address, ulp_fsm::PeripheralRegister reg) {
  const uint32_t peripheral = address < DR_REG_RTCIO_BASE
                                  ? ulp_fsm::peripheral::rtcCntl
                                  : ulp_fsm::peripheral::rtcIo;
  return address >= DR_REG_RTCCNTL_BASE && address < DR_REG_SENS_BASE &&
         ((address / sizeof(uint32_t)) & 0xFF) == reg.word &&
         peripheral == reg.peripheral;
}
static_assert(sameRegister(RTC_GPIO_OUT_REG, pmu_key_poll::rtc_register::gpioOut));
static_assert(sameRegister(RTC_GPIO_IN_REG,
                           pmu_key_poll::rtc_register::gpioIn));
static_assert(sameRegister(RTC_CNTL_LOW_POWER_ST_REG,
                           pmu_key_poll::rtc_register::lowPowerState));
static_assert(sameRegister(RTC_CNTL_ULP_CP_TIMER_REG,
                           pmu_key_poll::rtc_register::ulpTimer));
static_assert(sameRegister(RTC_IO_TOUCH_PAD0_REG,
                           pmu_key_poll::rtc_register::padConfig(0)) &&
              sameRegister(RTC_IO_TOUCH_PAD14_REG,
                           pmu_key_poll::rtc_register::padConfig(14)) &&
              sameRegister(RTC_IO_XTAL_32P_PAD_REG,
                           pmu_key_poll::rtc_register::padConfig(15)) &&
              sameRegister(RTC_IO_XTAL_32N_PAD_REG,
                           pmu_key_poll::rtc_register::padConfig(16)) &&
              sameRegister(RTC_IO_RTC_PAD21_REG,
                           pmu_key_poll::rtc_register::padConfig(21)));
static_assert(RTC_IO_TOUCH_PAD14_MUX_SEL_S ==
                  pmu_key_poll::rtc_register::kPadMuxSelectBit &&
              RTC_IO_X32P_MUX_SEL_S ==
                  pmu_key_poll::rtc_register::kPadMuxSelectBit &&
              RTC_IO_PAD21_MUX_SEL_S ==
                  pmu_key_poll::rtc_register::kPadMuxSelectBit);
static_assert(RTC_GPIO_OUT_DATA_S == pmu_key_poll::rtc_register::kGpioBitBase &&
              RTC_GPIO_IN_NEXT_S == pmu_key_poll::rtc_register::kGpioBitBase);
static_assert(RTC_CNTL_RDY_FOR_WAKEUP_S ==
              pmu_key_poll::rtc_register::kReadyForWakeupBit);
static_assert(RTC_CNTL_ULP_CP_SLP_TIMER_EN_S ==
              pmu_key_poll::rtc_register::kUlpTimerEnableBit);
static_assert(static_cast<uint32_t>(ESP_SLEEP_WAKEUP_EXT0) ==
                  policy::kWakeCauseExt0 &&
              static_cast<uint32_t>(ESP_SLEEP_WAKEUP_EXT1) ==
                  policy::kWakeCauseExt1 &&
              static_cast<uint32_t>(ESP_SLEEP_WAKEUP_ULP) ==
                  policy::kWakeCauseUlp);

// A poll takes about a millisecond. Stopping the timer does not interrupt one
// that already started, so the boot waits this long before taking the pins.
constexpr uint32_t kPollSettleUs = 5000;

// How the last sleep entry ended, for the next boot's report. Initialised on
// every boot that is not a deep-sleep wake.
RTC_DATA_ATTR uint8_t retainedArmResult =
    static_cast<uint8_t>(policy::ArmResult::NotAttempted);

BootSnapshot bootSnapshot;

bool pmuEventsArmed = false;

const char *sourceName() {
  switch (kSource) {
    case PowerKeyWake::LevelGpio:
      return "level_gpio";
    case PowerKeyWake::PmuEventPoll:
      return "pmu_event_poll";
    case PowerKeyWake::None:
      break;
  }
  return "none";
}

uint16_t pollWord(uint16_t word) {
  const volatile uint32_t *slowMemory =
      reinterpret_cast<const volatile uint32_t *>(SOC_RTC_DATA_LOW);
  return static_cast<uint16_t>(slowMemory[word] & 0xFFFF);
}

void remember(policy::ArmResult result) {
  retainedArmResult = static_cast<uint8_t>(result);
}

// EXT1 keeps the pad in the RTC domain while the RTC peripherals stay
// powered, which both wake paths need. The pad's RTC pull-up then replaces
// the digital one that pinMode() configured.
void keepBootPulledUpInSleep() {
  (void)rtc_gpio_pullup_en(kBootPin);
  (void)rtc_gpio_pulldown_dis(kBootPin);
}

uint64_t armLevelGpio() {
  // The board drives SYS_OUT itself (pull-up and inverter); no internal pull.
  if (rtc_gpio_init(kKeyLevelPin) != ESP_OK ||
      rtc_gpio_set_direction(kKeyLevelPin, RTC_GPIO_MODE_INPUT_ONLY) !=
          ESP_OK ||
      rtc_gpio_pullup_dis(kKeyLevelPin) != ESP_OK ||
      rtc_gpio_pulldown_dis(kKeyLevelPin) != ESP_OK) {
    (void)rtc_gpio_deinit(kKeyLevelPin);
    remember(policy::ArmResult::WakeSourceRejected);
    return 0;
  }
  esp_rom_delay_us(50);
  if (!policy::levelKeyIdle(rtc_gpio_get_level(kKeyLevelPin) != 0,
                            board::buttons::powerKeyLevelActiveHigh)) {
    // Arming now would wake the board the moment it sleeps.
    (void)rtc_gpio_deinit(kKeyLevelPin);
    remember(policy::ArmResult::KeyActiveAtSleep);
    return 0;
  }
  if (esp_sleep_enable_ext0_wakeup(
          kKeyLevelPin, board::buttons::powerKeyLevelActiveHigh ? 1 : 0) !=
      ESP_OK) {
    (void)rtc_gpio_deinit(kKeyLevelPin);
    remember(policy::ArmResult::WakeSourceRejected);
    return 0;
  }
  keepBootPulledUpInSleep();
  remember(policy::ArmResult::Armed);
  return 1ULL << static_cast<unsigned>(kKeyLevelPin);
}

void releaseBusPins() {
  (void)rtc_gpio_deinit(kSdaPin);
  (void)rtc_gpio_deinit(kSclPin);
}

// Routes one bus pin to the RTC domain as a released open-drain line. The
// output latch is set before the output is enabled, so the line never dips.
// Keep the RTC open-drain configuration in control during sleep. Disable
// the sleep override so it cannot force output enable when the PMU drives ACK.
bool lendBusPin(gpio_num_t pin) {
  return rtc_io_number_get(pin) == static_cast<int>(pin) &&
         rtc_gpio_init(pin) == ESP_OK && rtc_gpio_set_level(pin, 1) == ESP_OK &&
         rtc_gpio_set_direction(pin, RTC_GPIO_MODE_INPUT_OUTPUT_OD) ==
             ESP_OK &&
         rtc_gpio_set_direction_in_sleep(pin, RTC_GPIO_MODE_DISABLED) ==
             ESP_OK &&
         rtc_gpio_pullup_dis(pin) == ESP_OK &&
         rtc_gpio_pulldown_dis(pin) == ESP_OK;
}

void armPmuEventPoll() {
  if (!lendBusPin(kSdaPin) || !lendBusPin(kSclPin)) {
    releaseBusPins();
    remember(policy::ArmResult::ProgramRejected);
    return;
  }
  // The board's pull-ups hold an idle bus high. Anything else means a device
  // is holding a line, and the coprocessor would only collect strikes.
  esp_rom_delay_us(50);
  if (rtc_gpio_get_level(kSdaPin) != 1 || rtc_gpio_get_level(kSclPin) != 1) {
    releaseBusPins();
    remember(policy::ArmResult::BusNotIdle);
    return;
  }
  if (ulp_load_binary(
          0, reinterpret_cast<const uint8_t *>(kPollProgram.binary.data()),
          kPollProgram.binaryWords) != ESP_OK ||
      ulp_set_wakeup_period(0, pmu_key_poll::kPollPeriodUs) != ESP_OK) {
    releaseBusPins();
    remember(policy::ArmResult::ProgramRejected);
    return;
  }
  if (esp_sleep_enable_ulp_wakeup() != ESP_OK) {
    releaseBusPins();
    remember(policy::ArmResult::WakeSourceRejected);
    return;
  }
  // The coprocessor drives RTC GPIOs, which needs the RTC peripherals powered;
  // left to itself the SDK powers them down when only EXT1 and the ULP wake.
  if (esp_sleep_pd_config(ESP_PD_DOMAIN_RTC_PERIPH, ESP_PD_OPTION_ON) !=
      ESP_OK) {
    (void)esp_sleep_disable_wakeup_source(ESP_SLEEP_WAKEUP_ULP);
    releaseBusPins();
    remember(policy::ArmResult::WakeSourceRejected);
    return;
  }
  keepBootPulledUpInSleep();
  if (ulp_run(kPollProgram.entry) != ESP_OK) {
    ulp_timer_stop();
    (void)esp_sleep_disable_wakeup_source(ESP_SLEEP_WAKEUP_ULP);
    (void)esp_sleep_pd_config(ESP_PD_DOMAIN_RTC_PERIPH, ESP_PD_OPTION_OFF);
    releaseBusPins();
    remember(policy::ArmResult::CoprocessorStartFailed);
    return;
  }
  remember(policy::ArmResult::Armed);
}

}  // namespace

void reclaimPinsAtBoot() {
  bootSnapshot.wakeCause = static_cast<uint32_t>(esp_sleep_get_wakeup_cause());
  bootSnapshot.armed = static_cast<policy::ArmResult>(retainedArmResult);
  remember(policy::ArmResult::NotAttempted);

  if constexpr (kSource == PowerKeyWake::PmuEventPoll) {
    bootSnapshot.coprocessorTimerWasEnabled =
        REG_GET_BIT(RTC_CNTL_ULP_CP_TIMER_REG, RTC_CNTL_ULP_CP_SLP_TIMER_EN) !=
        0;
    ulp_timer_stop();
    if (bootSnapshot.coprocessorTimerWasEnabled) {
      esp_rom_delay_us(kPollSettleUs);
    }
    if (bootSnapshot.armed == policy::ArmResult::Armed) {
      bootSnapshot.strikes = pollWord(kPollProgram.strikesWord);
      bootSnapshot.lastReason =
          kPollProgram.reason(pollWord(kPollProgram.lastReasonWord));
      bootSnapshot.lastBusFault =
          kPollProgram.faultName(pollWord(kPollProgram.lastBusFaultWord));
      bootSnapshot.lastStatus = pollWord(kPollProgram.lastStatusWord);
      bootSnapshot.busFaults = pollWord(kPollProgram.busFaultsWord);
      bootSnapshot.nackShift = pollWord(kPollProgram.lastNackShiftWord);
      bootSnapshot.pollStateRead = true;
    }
    releaseBusPins();
  }
  if constexpr (kSource == PowerKeyWake::LevelGpio) {
    (void)rtc_gpio_deinit(kKeyLevelPin);
  }
  if constexpr (kSource != PowerKeyWake::None) {
    (void)rtc_gpio_deinit(kBootPin);
  }
}

bool formatPollAudit(char *out, std::size_t size) {
  // Read only the boot snapshot. The I2C bus has already returned to the CPU.
  return kSource == PowerKeyWake::PmuEventPoll &&
         bootSnapshot.formatPollAudit(out, size);
}

void reportBoot() {
  if constexpr (kSource == PowerKeyWake::None) {
    return;
  }
  Serial.printf(
      "PWR_KEY_WAKE schema=1 source=%s wake_cause=%lu woken_by_key=%u "
      "armed=%s",
      sourceName(), static_cast<unsigned long>(bootSnapshot.wakeCause),
      bootWokenByPowerKey() ? 1U : 0U,
      policy::armResultName(bootSnapshot.armed));
  if constexpr (kSource == PowerKeyWake::PmuEventPoll) {
    Serial.printf(" coprocessor_timer=%u",
                  bootSnapshot.coprocessorTimerWasEnabled ? 1U : 0U);
    if (bootSnapshot.pollStateRead) {
      Serial.printf(
          " strikes=%u last_reason=%u last_status=0x%04X bus_faults=%u "
          "last_bus_fault=%s nack_shift=0x%04X",
          static_cast<unsigned>(bootSnapshot.strikes),
          static_cast<unsigned>(bootSnapshot.lastReason),
          static_cast<unsigned>(bootSnapshot.lastStatus),
          static_cast<unsigned>(bootSnapshot.busFaults),
          bootSnapshot.lastBusFault,
          static_cast<unsigned>(bootSnapshot.nackShift));
    }
  }
  Serial.println();
}

bool bootWokenByPowerKey() {
  return policy::wokenByPowerKey(
      kSource, static_cast<uint32_t>(esp_sleep_get_wakeup_cause()));
}

void prepareBeforeBusRelease() {
  pmuEventsArmed = false;
  if constexpr (kSource != PowerKeyWake::None) {
    pmuEventsArmed = waveshare_board::axp2101::armPowerButtonWakeEvents();
  }
}

uint64_t armAfterBusRelease() {
  // GPIO10 can wake the 2.06 without the PMU, but without a fresh event
  // latch the next boot cannot tell whether that same press is still held.
  if constexpr (kSource != PowerKeyWake::None) {
    if (!pmuEventsArmed) {
      remember(policy::ArmResult::PmuEventsUnavailable);
      return 0;
    }
  }
  if constexpr (kSource == PowerKeyWake::LevelGpio) {
    return armLevelGpio();
  }
  if constexpr (kSource == PowerKeyWake::PmuEventPoll) {
    armPmuEventPoll();
  }
  return 0;
}

}  // namespace pwr_key_wake
#endif  // PWR_KEY_DEEP_SLEEP_WAKE
