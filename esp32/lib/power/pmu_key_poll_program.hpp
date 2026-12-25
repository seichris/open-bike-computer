#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

#include "ulp_fsm_encoding.hpp"

// The ULP-FSM program that watches the PMU's latched PWR-key event while the
// main cores are in deep sleep. It is the only wake path on a board whose key
// reaches nothing but the PMU (board::PowerKeyWake::PmuEventPoll).
//
// Each timer period it reads one status register of one I2C device by
// bit-banging the two bus pins as RTC GPIOs, and asks the RTC controller to
// wake the main processor when the press bit is latched. What it never does:
//  - write a device register. The only bytes it sends are the device address
//    and the register number of a read, so the PMIC write allowlist in
//    hardware/README.md is untouched and the latched event stays for the
//    booting firmware to read and acknowledge.
//  - touch the bus while the main processor is awake, or when either line is
//    not idle-high at the start of a period.
//  - clock a stuck bus, retry inside a period, or wait in an unbounded loop.
//    Every loop has a fixed count.
//  - use the stage counter or its branch. ulp_fsm_encoding.hpp says why and
//    has no encoder for either; the loops below count with a marker bit in a
//    general register instead.
// A period that cannot finish a clean read is a strike. kStrikeLimit strikes
// in a row end polling until the firmware arms it again: the program returns
// both pins to the digital domain and stops the ULP timer. An image that
// knows nothing about this program (one flashed from download mode straight
// out of deep sleep, say) therefore finds its I2C pins as it expects them.
// The EXT1 BOOT wake does not depend on any of this.
//
// The whole image is a constant expression, so the words the host test runs
// are the words the target loads.
namespace pmu_key_poll {

// ESP32-S3 RTC registers as the ULP addresses them. lib/power/pwr_key_wake.cpp
// checks each against the SDK's register headers.
namespace rtc_register {
// REG_WR updates one field of a readable register. Use RTC_GPIO_OUT_REG
// directly instead of doing a field update on a write-only W1TS/W1TC alias.
// Both pads are open-drain: 1 releases the line, 0 sinks it.
constexpr ulp_fsm::PeripheralRegister gpioOut{ulp_fsm::peripheral::rtcIo, 0};
// RTC_GPIO_IN_REG.
constexpr ulp_fsm::PeripheralRegister gpioIn{ulp_fsm::peripheral::rtcIo, 9};
// RTC IO n is bit (kGpioBitBase + n) of both registers.
constexpr uint8_t kGpioBitBase = 10;
// RTC_CNTL_LOW_POWER_ST_REG, RTC_CNTL_RDY_FOR_WAKEUP: set only while the main
// processor sleeps and a wake request would be honoured.
constexpr ulp_fsm::PeripheralRegister lowPowerState{
    ulp_fsm::peripheral::rtcCntl, 0x34};
constexpr uint8_t kReadyForWakeupBit = 19;
// RTC_CNTL_ULP_CP_TIMER_REG, RTC_CNTL_ULP_CP_SLP_TIMER_EN.
constexpr ulp_fsm::PeripheralRegister ulpTimer{ulp_fsm::peripheral::rtcCntl,
                                               0x3F};
constexpr uint8_t kUlpTimerEnableBit = 31;
// The ESP32-S3 has RTC IO 0..21, numbered like the GPIOs.
constexpr uint8_t kLastRtcIo = 21;
// The pad register of RTC IO n (RTC_IO_TOUCH_PAD0_REG .. RTC_IO_RTC_PAD21_REG
// are consecutive) and its MUX_SEL bit: 1 routes the pad to the RTC domain,
// 0 returns it to the digital GPIO, which is all rtc_gpio_deinit() does to it.
constexpr uint8_t kFirstPadConfigWord = 0x21;
constexpr uint8_t kPadMuxSelectBit = 19;
constexpr ulp_fsm::PeripheralRegister padConfig(uint8_t rtcIo) {
  return {ulp_fsm::peripheral::rtcIo,
          static_cast<uint32_t>(kFirstPadConfigWord + rtcIo)};
}
}  // namespace rtc_register

struct Config {
  uint8_t sdaRtcIo;
  uint8_t sclRtcIo;
  uint8_t deviceAddress;   // 7-bit
  uint8_t statusRegister;  // read, never written
  uint8_t wakeMask;        // bits of the status that mean "key pressed"
};

// Half an I2C clock period in RTC_FAST_CLK cycles. The clock is the 17.5 MHz
// RC oscillator, so 128 cycles are about 7.3 us: slower than standard mode
// (4.7 us low, 4.0 us high) even if the oscillator runs a quarter fast.
constexpr uint16_t kHalfBitCycles = 128;

// How often the program runs.
constexpr uint32_t kPollPeriodUs = 100000;

// Consecutive periods without a clean read before polling stops itself:
// about 3 s. Long enough to cover the handover into deep sleep and out of
// it, short enough that an awake or foreign firmware is left alone quickly.
constexpr uint16_t kStrikeLimit = 32;

// Why the last strike happened (lastReason).
constexpr uint16_t kReasonNone = 0;
constexpr uint16_t kReasonMainAwake = 1;
constexpr uint16_t kReasonBusNotIdle = 2;
constexpr uint16_t kReasonNoAcknowledge = 3;
constexpr uint16_t kReasonClockHeldLow = 4;
constexpr uint16_t kReasonSdaNotDriven = 5;
constexpr uint16_t kReasonSclNotDriven = 6;

// lastStatus until the first clean read.
constexpr uint16_t kStatusNeverRead = 0xFFFF;

// The two byte loops count with a marker bit that travels through a general
// register, one place per clock.
//
// A byte to send sits in bits 8..1 of its frame above the marker in bit 0.
// The bit to put on SDA is always bit 8; after each clock the frame moves
// left, and the byte is out once nothing is left below bit 8, which the
// marker reaches with the eighth shift.
constexpr uint8_t kBitsPerByte = 8;
constexpr uint16_t kFrameSendBit = 0x100;
constexpr uint16_t kFramePendingMask = 0xFF;
constexpr uint16_t transmitFrame(uint8_t byte) {
  return static_cast<uint16_t>((byte << 1) | 1);
}
// What is left of a frame in its 16-bit register once all eight bits went
// out. On a missing acknowledgement, lastNackShift records this register
// to check the shift count independently of the physical bus.
constexpr uint16_t completeShift(uint8_t byte) {
  return static_cast<uint16_t>(transmitFrame(byte) << kBitsPerByte);
}
// A received byte is shifted in behind this marker, which reaches bit 8 with
// the eighth data bit.
constexpr uint16_t kReceiveMarker = 1;
constexpr uint16_t kReceiveComplete = 0x100;

// lastNackShift until the first unacknowledged byte.
constexpr uint16_t kNoNackShift = 0;

// busFaults counts the polls that failed on the bus itself (a line low, no
// acknowledge) since the program was loaded, and stops counting here. Unlike
// the strikes it is never reset, so one failed poll in a long sleep stays
// visible to the next boot.
constexpr uint16_t kBusFaultLimit = 0x7FFF;

// ulp_load_binary() takes this header in front of the program; with it the
// image has to fit CONFIG_ULP_COPROC_RESERVE_MEM, 512 bytes in the Arduino
// core this firmware is built on.
constexpr uint32_t kBinaryMagic = 0x00706C75;  // "ulp\0"
constexpr std::size_t kHeaderWords = 3;
constexpr std::size_t kReservedBytes = 512;
constexpr std::size_t kMaxBinaryWords = kReservedBytes / sizeof(uint32_t);
constexpr std::size_t kMaxProgramWords = kMaxBinaryWords - kHeaderWords;

struct Program {
  // Header, then code, then data; binaryWords of it are used.
  std::array<uint32_t, kMaxBinaryWords> binary{};
  uint16_t binaryWords = 0;
  uint16_t codeWords = 0;
  // Word addresses in RTC slow memory once loaded at address 0. Each value is
  // in the low half-word.
  uint16_t entry = 0;
  uint16_t strikesWord = 0;
  uint16_t lastReasonWord = 0;
  uint16_t lastStatusWord = 0;
  uint16_t busFaultsWord = 0;
  uint16_t lastBusFaultWord = 0;
  uint16_t lastNackShiftWord = 0;
  // A failed transmit leaves its return PC in the reason word. Translate
  // with the labels of this exact image. PCs never enter the wire format.
  uint16_t afterAddressWrite = 0;
  uint16_t afterRegister = 0;
  uint16_t afterAddressRead = 0;

  constexpr uint16_t reason(uint16_t raw) const {
    return raw == afterAddressWrite || raw == afterRegister ||
                   raw == afterAddressRead ? kReasonNoAcknowledge : raw;
  }

  constexpr const char *faultName(uint16_t raw) const {
    if (raw == afterAddressWrite) return "write_addr_nack";
    if (raw == afterRegister) return "register_nack";
    if (raw == afterAddressRead) return "read_addr_nack";
    switch (raw) {
      case kReasonNone: return "none";
      case kReasonBusNotIdle: return "bus_busy";
      case kReasonClockHeldLow: return "scl_low";
      case kReasonSdaNotDriven: return "sda_high";
      case kReasonSclNotDriven: return "scl_high";
      default: return "unknown";
    }
  }
  // False when the program does not fit, a pin is not an RTC IO or a relative
  // jump is out of range. Checked with static_assert where it is built.
  bool valid = false;
};

namespace detail {

enum Label : uint8_t {
  kStart,
  kStartRead,
  kAddressRead,
  kAfterAddressWrite,
  kAfterRegister,
  kAfterAddressRead,
  kReceiveBit,
  kReceiveDone,
  kStop,
  kClockHeldLow,
  kReleaseBus,
  kDone,
  kStrike,
  kCountStrike,
  kTransmit,
  kTransmitLow,
  kTransmitClock,
  kTransmitAcknowledged,
  kData,
  kLabelCount,
};

using Labels = std::array<uint16_t, kLabelCount>;

constexpr uint16_t kStrikesOffset = 0;
constexpr uint16_t kLastReasonOffset = 1;
constexpr uint16_t kLastStatusOffset = 2;
constexpr uint16_t kBusFaultsOffset = 3;
constexpr uint16_t kLastBusFaultOffset = 4;
constexpr uint16_t kLastNackShiftOffset = 5;
constexpr uint16_t kDataWords = 6;

struct Assembly {
  std::array<uint32_t, kMaxProgramWords> words{};
  Labels labels{};
  uint16_t size = 0;
  uint16_t dataStart = 0;
  bool fits = true;
  bool reachable = true;
};

// One pass over the program. Label addresses come from the previous pass, so
// two passes resolve forward references: every instruction is one word, which
// means the addresses found by the first pass do not move.
class Assembler {
 public:
  constexpr explicit Assembler(const Labels &resolved) : resolved_(resolved) {}

  constexpr void emit(uint32_t word) {
    if (out_.size < kMaxProgramWords) {
      out_.words[out_.size] = word;
    } else {
      out_.fits = false;
    }
    ++out_.size;
  }
  constexpr void bind(Label label) { out_.labels[label] = out_.size; }
  constexpr uint16_t address(Label label) const { return resolved_[label]; }
  // Distance from the instruction about to be emitted.
  constexpr int offsetTo(Label label) {
    const int offset = static_cast<int>(resolved_[label]) -
                       static_cast<int>(out_.size);
    if (!ulp_fsm::relativeReachable(offset)) out_.reachable = false;
    return offset;
  }
  constexpr void markDataStart() { out_.dataStart = out_.size; }
  constexpr const Assembly &result() const { return out_; }

 private:
  Labels resolved_;
  Assembly out_{};
};

constexpr uint8_t lineBit(uint8_t rtcIo) {
  return static_cast<uint8_t>(rtc_register::kGpioBitBase + rtcIo);
}
constexpr uint32_t release(uint8_t rtcIo) {
  return ulp_fsm::writeRegister(rtc_register::gpioOut, lineBit(rtcIo),
                                lineBit(rtcIo), 1);
}
constexpr uint32_t pullLow(uint8_t rtcIo) {
  return ulp_fsm::writeRegister(rtc_register::gpioOut, lineBit(rtcIo),
                                lineBit(rtcIo), 0);
}
// r0 = 1 when the line is high.
constexpr uint32_t sample(uint8_t rtcIo) {
  return ulp_fsm::readRegister(rtc_register::gpioIn, lineBit(rtcIo),
                               lineBit(rtcIo));
}

constexpr Assembly assemble(const Config &config, const Labels &resolved) {
  namespace fsm = ulp_fsm;
  using fsm::r0;
  using fsm::r1;
  using fsm::r2;
  using fsm::r3;
  Assembler a(resolved);
  const uint8_t sda = config.sdaRtcIo;
  const uint8_t scl = config.sclRtcIo;
  const uint32_t halfBit = fsm::waitCycles(kHalfBitCycles);
  const auto call = [&a](uint8_t byte, Label returnTo) {
    a.emit(fsm::moveImmediate(r2, transmitFrame(byte)));
    a.emit(fsm::moveImmediate(r3, a.address(returnTo)));
    a.emit(fsm::jump(a.address(kTransmit)));
    a.bind(returnTo);
  };
  // Releasing an open-drain clock does not mean the wire went high. Treat
  // stretching beyond this phase or a line fault as a failed poll.
  const auto releaseAndCheckClock = [&a, scl] {
    a.emit(release(scl));
    a.emit(halfBit);
    a.emit(sample(scl));
    a.emit(fsm::jumpIfR0Less(a.offsetTo(kClockHeldLow), 1));
  };

  // Match the awake AXP2101 readRegister8 path: write the pointer,
  // STOP, wait for the bus to be free, then START the read. Both transfers
  // pass the same main-asleep, idle and pad checks. r1 selects the transfer
  // until it becomes the receive buffer. STOP does not use r1, and transmit
  // only on its way to a strike.
  constexpr uint16_t kReadNext = 1;
  a.emit(fsm::moveImmediate(r1, 0));
  a.bind(kStart);
  a.emit(fsm::readRegister(rtc_register::lowPowerState,
                      rtc_register::kReadyForWakeupBit,
                      rtc_register::kReadyForWakeupBit));
  a.emit(fsm::moveImmediate(r2, kReasonMainAwake));
  a.emit(fsm::jumpIfR0Less(a.offsetTo(kStrike), 1));
  // Both lines must be idle-high. A line held low is never clocked free.
  a.emit(sample(scl));
  a.emit(fsm::moveImmediate(r2, kReasonBusNotIdle));
  a.emit(fsm::jumpIfR0Less(a.offsetTo(kStrike), 1));
  a.emit(sample(sda));
  a.emit(fsm::jumpIfR0Less(a.offsetTo(kStrike), 1));

  // Verify that the RTC pads can sink both lines. Idle and clock-high
  // checks alone also succeed on disconnected or input-only pads. Read
  // back SCL before changing SDA for the first bit of the address.
  a.emit(pullLow(sda));
  a.emit(halfBit);
  a.emit(fsm::moveImmediate(r2, kReasonSdaNotDriven));
  a.emit(sample(sda));
  a.emit(fsm::jumpIfR0Greater(a.offsetTo(kReleaseBus), 0));
  a.emit(pullLow(scl));
  a.emit(halfBit);
  a.emit(fsm::moveImmediate(r2, kReasonSclNotDriven));
  a.emit(sample(scl));
  a.emit(fsm::jumpIfR0Greater(a.offsetTo(kReleaseBus), 0));
  a.emit(fsm::moveRegister(r0, r1));
  a.emit(fsm::jumpIfR0Greater(a.offsetTo(kAddressRead), 0));
  call(static_cast<uint8_t>(config.deviceAddress << 1), kAfterAddressWrite);
  call(config.statusRegister, kAfterRegister);

  a.emit(fsm::moveImmediate(r2, kReadNext));
  a.emit(fsm::jump(a.address(kStop)));

  a.bind(kStartRead);
  a.emit(halfBit);  // STOP to START bus-free time
  a.emit(fsm::moveImmediate(r1, kReadNext));
  a.emit(fsm::jump(a.address(kStart)));

  a.bind(kAddressRead);
  call(static_cast<uint8_t>((config.deviceAddress << 1) | 1),
       kAfterAddressRead);

  // Nine clocks with SDA released. The first eight shift a data bit into r1
  // behind the marker, most significant first. The marker in bit 8 then makes
  // the ninth the master's "no acknowledge": this was the only byte.
  a.emit(fsm::moveImmediate(r1, kReceiveMarker));
  a.bind(kReceiveBit);
  a.emit(halfBit);
  releaseAndCheckClock();
  a.emit(fsm::moveRegister(r0, r1));
  a.emit(fsm::jumpIfR0Greater(a.offsetTo(kReceiveDone), kReceiveComplete - 1));
  a.emit(sample(sda));
  a.emit(pullLow(scl));
  a.emit(fsm::shiftLeftImmediate(r1, r1, 1));
  a.emit(fsm::orRegisters(r1, r1, r0));
  a.emit(fsm::jump(a.address(kReceiveBit)));
  a.bind(kReceiveDone);
  a.emit(pullLow(scl));
  a.emit(fsm::andImmediate(r1, r1, 0xFF));
  a.emit(fsm::moveImmediate(r2, kReasonNone));

  // r2 selects the continuation after STOP: 0 = success, 1 = read next,
  // or a transmit return PC (> 1) = NACK. Never read after a failed write.
  a.bind(kStop);
  a.emit(pullLow(sda));
  a.emit(halfBit);
  releaseAndCheckClock();
  a.emit(release(sda));
  a.emit(fsm::moveRegister(r0, r2));
  a.emit(fsm::jumpIfR0Greater(a.offsetTo(kStrike), kReadNext));
  a.emit(fsm::jumpIfR0Greater(a.offsetTo(kStartRead), kReasonNone));

  // Clean read: record it, clear the strikes, wake on a latched press.
  a.emit(fsm::moveImmediate(r3, a.address(kData)));
  a.emit(fsm::store(r1, r3, kLastStatusOffset));
  // The successful STOP path already has kReasonNone (zero) in r2.
  a.emit(fsm::store(r2, r3, kStrikesOffset));
  a.emit(fsm::andImmediate(r0, r1, config.wakeMask));
  a.emit(fsm::jumpIfR0Less(a.offsetTo(kDone), 1));
  // The event stays latched in the device. Should this request not take, the
  // next period reads the same bit and asks again.
  a.emit(fsm::wake());
  a.bind(kDone);
  a.emit(fsm::halt());

  a.bind(kClockHeldLow);
  // SCL is already released. Leave both wires released and do not use the
  // partial byte as a wake event or try to clock a held line free.
  a.emit(fsm::moveImmediate(r2, kReasonClockHeldLow));
  a.bind(kReleaseBus);
  a.emit(release(scl));
  a.emit(halfBit);
  a.emit(release(sda));

  // A period without a clean read; the reason is in r2.
  a.bind(kStrike);
  a.emit(fsm::moveImmediate(r3, a.address(kData)));
  a.emit(fsm::store(r2, r3, kLastReasonOffset));
  // An awake main processor is expected around every sleep; a bus that could
  // not be read is not, and is counted for the whole sleep.
  a.emit(fsm::moveRegister(r0, r2));
  a.emit(fsm::jumpIfR0Less(a.offsetTo(kCountStrike), kReasonBusNotIdle));
  // Preserve the last bus fault across successful polls and CPU wake
  // strikes. Only a new bus fault or a new sleep replaces this detail.
  a.emit(fsm::store(r2, r3, kLastBusFaultOffset));
  a.emit(fsm::load(r0, r3, kBusFaultsOffset));
  a.emit(fsm::jumpIfR0Greater(a.offsetTo(kCountStrike), kBusFaultLimit - 1));
  a.emit(fsm::addImmediate(r0, r0, 1));
  a.emit(fsm::store(r0, r3, kBusFaultsOffset));
  a.bind(kCountStrike);
  a.emit(fsm::load(r0, r3, kStrikesOffset));
  a.emit(fsm::addImmediate(r0, r0, 1));
  a.emit(fsm::store(r0, r3, kStrikesOffset));
  a.emit(fsm::jumpIfR0Less(a.offsetTo(kDone), kStrikeLimit));
  // Retire: hand the pins back, then stop the timer that runs this program.
  a.emit(fsm::writeRegister(rtc_register::padConfig(sda),
                            rtc_register::kPadMuxSelectBit,
                            rtc_register::kPadMuxSelectBit, 0));
  a.emit(fsm::writeRegister(rtc_register::padConfig(scl),
                            rtc_register::kPadMuxSelectBit,
                            rtc_register::kPadMuxSelectBit, 0));
  a.emit(fsm::writeRegister(rtc_register::ulpTimer,
                            rtc_register::kUlpTimerEnableBit,
                            rtc_register::kUlpTimerEnableBit, 0));
  a.emit(fsm::halt());

  // Send the frame in r2 (transmitFrame), most significant bit of its byte
  // first, and take the acknowledge bit. Returns to the address in r3 with
  // SCL low and SDA released; an unacknowledged byte ends the transfer
  // instead. The acknowledge slot is its own straight-line clock with SDA
  // released so the master never drives the acknowledgement itself.
  a.bind(kTransmit);
  a.emit(fsm::andImmediate(r0, r2, kFrameSendBit));
  a.emit(fsm::jumpIfR0Less(a.offsetTo(kTransmitLow), 1));
  a.emit(release(sda));
  a.emit(fsm::jump(a.address(kTransmitClock)));
  a.bind(kTransmitLow);
  a.emit(pullLow(sda));
  a.bind(kTransmitClock);
  a.emit(halfBit);
  releaseAndCheckClock();
  a.emit(pullLow(scl));
  a.emit(fsm::shiftLeftImmediate(r2, r2, 1));
  a.emit(fsm::andImmediate(r0, r2, kFramePendingMask));
  a.emit(fsm::jumpIfR0Greater(a.offsetTo(kTransmit), 0));
  a.emit(release(sda));
  a.emit(halfBit);
  releaseAndCheckClock();
  a.emit(sample(sda));
  a.emit(pullLow(scl));
  a.emit(fsm::jumpIfR0Less(a.offsetTo(kTransmitAcknowledged), 1));
  // NACK. Keep what is left of the frame: completeShift() of the byte when
  // all eight bits went out, anything else when the loop above did not run
  // as the host model says it does. Then keep the failing call site.
  a.emit(fsm::moveImmediate(r1, a.address(kData)));
  a.emit(fsm::store(r2, r1, kLastNackShiftOffset));
  a.emit(fsm::moveRegister(r2, r3));
  a.emit(fsm::jump(a.address(kStop)));
  a.bind(kTransmitAcknowledged);
  a.emit(fsm::jumpRegister(r3));

  a.markDataStart();
  a.bind(kData);
  a.emit(0);                 // strikes
  a.emit(kReasonNone);       // lastReason
  a.emit(kStatusNeverRead);  // lastStatus
  a.emit(0);                 // busFaults
  a.emit(kReasonNone);       // lastBusFault
  a.emit(kNoNackShift);      // lastNackShift
  return a.result();
}

}  // namespace detail

constexpr Program build(const Config &config) {
  const detail::Assembly first = detail::assemble(config, detail::Labels{});
  const detail::Assembly second = detail::assemble(config, first.labels);

  Program program;
  bool stable = second.size == first.size;
  for (std::size_t i = 0; i < detail::kLabelCount; ++i) {
    stable = stable && second.labels[i] == first.labels[i];
  }
  const uint16_t dataStart = second.dataStart;
  program.afterAddressWrite = second.labels[detail::kAfterAddressWrite];
  program.afterRegister = second.labels[detail::kAfterRegister];
  program.afterAddressRead = second.labels[detail::kAfterAddressRead];
  program.valid = stable && second.fits && second.reachable &&
                  program.afterAddressWrite > kReasonSclNotDriven &&
                  program.afterRegister > program.afterAddressWrite &&
                  program.afterAddressRead > program.afterRegister &&
                  second.size == dataStart + detail::kDataWords &&
                  config.sdaRtcIo <= rtc_register::kLastRtcIo &&
                  config.sclRtcIo <= rtc_register::kLastRtcIo &&
                  config.sdaRtcIo != config.sclRtcIo &&
                  config.deviceAddress < 0x80 && config.wakeMask != 0;
  if (!second.fits) return program;

  program.codeWords = dataStart;
  program.binaryWords = static_cast<uint16_t>(kHeaderWords + second.size);
  program.entry = 0;
  program.strikesWord =
      static_cast<uint16_t>(dataStart + detail::kStrikesOffset);
  program.lastReasonWord =
      static_cast<uint16_t>(dataStart + detail::kLastReasonOffset);
  program.lastStatusWord =
      static_cast<uint16_t>(dataStart + detail::kLastStatusOffset);
  program.lastBusFaultWord =
      static_cast<uint16_t>(dataStart + detail::kLastBusFaultOffset);
  program.lastNackShiftWord =
      static_cast<uint16_t>(dataStart + detail::kLastNackShiftOffset);
  program.busFaultsWord =
      static_cast<uint16_t>(dataStart + detail::kBusFaultsOffset);

  // ulp_binary_header_t: magic, then text_offset and text_size, then
  // data_size and bss_size, as little-endian half-words.
  const uint32_t headerBytes = kHeaderWords * sizeof(uint32_t);
  const uint32_t textBytes = dataStart * sizeof(uint32_t);
  const uint32_t dataBytes = detail::kDataWords * sizeof(uint32_t);
  program.binary[0] = kBinaryMagic;
  program.binary[1] = headerBytes | (textBytes << 16);
  program.binary[2] = dataBytes;
  for (std::size_t i = 0; i < second.size; ++i) {
    program.binary[kHeaderWords + i] = second.words[i];
  }
  return program;
}

}  // namespace pmu_key_poll
