// Runs the ULP-FSM program of lib/power/pmu_key_poll_program.hpp, the exact
// words the 1.75 loads into RTC memory, on a small model of the coprocessor,
// the two open-drain bus lines and an I2C register device.
//
// The program is encoded with shifts (lib/power/ulp_fsm_encoding.hpp); this
// file decodes it with bit-fields laid out like `union ulp_insn` of ESP-IDF's
// ulp_fsm/include/esp32s3/ulp.h, so a wrong shift does not go unnoticed.

#include <cassert>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <utility>
#include <vector>

#include "../../lib/power/pmu_key_poll_program.hpp"

namespace {

// ---- Instruction layouts (first-declared field in the low bits) ----------

union Instruction {
  struct {
    uint32_t cycles : 16;
    uint32_t unused : 12;
    uint32_t opcode : 4;
  } delay;
  struct {
    uint32_t dreg : 2;
    uint32_t sreg : 2;
    uint32_t label : 2;
    uint32_t upper : 1;
    uint32_t wr_way : 2;
    uint32_t unused1 : 1;
    uint32_t offset : 11;
    uint32_t unused2 : 4;
    uint32_t sub_opcode : 3;
    uint32_t opcode : 4;
  } st;
  struct {
    uint32_t dreg : 2;
    uint32_t sreg : 2;
    uint32_t unused1 : 6;
    uint32_t offset : 11;
    uint32_t unused2 : 6;
    uint32_t rd_upper : 1;
    uint32_t opcode : 4;
  } ld;
  struct {
    uint32_t dreg : 2;
    uint32_t addr : 11;
    uint32_t unused1 : 8;
    uint32_t reg : 1;
    uint32_t type : 3;
    uint32_t unused2 : 1;
    uint32_t sub_opcode : 2;
    uint32_t opcode : 4;
  } bx;
  struct {
    uint32_t imm : 16;
    uint32_t cmp : 2;
    uint32_t offset : 7;
    uint32_t sign : 1;
    uint32_t sub_opcode : 2;
    uint32_t opcode : 4;
  } b;
  struct {
    uint32_t dreg : 2;
    uint32_t sreg : 2;
    uint32_t treg : 2;
    uint32_t unused1 : 15;
    uint32_t sel : 4;
    uint32_t unused2 : 1;
    uint32_t sub_opcode : 2;
    uint32_t opcode : 4;
  } alu_reg;
  struct {
    uint32_t dreg : 2;
    uint32_t sreg : 2;
    uint32_t imm : 16;
    uint32_t unused1 : 1;
    uint32_t sel : 4;
    uint32_t unused2 : 1;
    uint32_t sub_opcode : 2;
    uint32_t opcode : 4;
  } alu_imm;
  struct {
    uint32_t unused1 : 4;
    uint32_t imm : 8;
    uint32_t unused2 : 9;
    uint32_t sel : 4;
    uint32_t unused3 : 1;
    uint32_t sub_opcode : 2;
    uint32_t opcode : 4;
  } alu_cnt;
  struct {
    uint32_t addr : 8;
    uint32_t periph_sel : 2;
    uint32_t data : 8;
    uint32_t low : 5;
    uint32_t high : 5;
    uint32_t opcode : 4;
  } wr_reg;
  struct {
    uint32_t addr : 8;
    uint32_t periph_sel : 2;
    uint32_t unused : 8;
    uint32_t low : 5;
    uint32_t high : 5;
    uint32_t opcode : 4;
  } rd_reg;
  struct {
    uint32_t wakeup : 1;
    uint32_t unused : 25;
    uint32_t sub_opcode : 2;
    uint32_t opcode : 4;
  } end;
};
static_assert(sizeof(Instruction) == sizeof(uint32_t));

[[noreturn]] void fail(const char *what, uint32_t word, unsigned address) {
  std::fprintf(stderr, "%s: %08X at word %u\n", what,
               static_cast<unsigned>(word), address);
  std::abort();
}

Instruction decode(uint32_t word) {
  Instruction instruction;
  std::memcpy(&instruction, &word, sizeof(word));
  return instruction;
}

// ---- I2C register device --------------------------------------------------

// A plain I2C slave with an 8-bit register pointer. It samples SDA on rising
// SCL, changes its own SDA only on falling SCL, and treats any SDA edge while
// SCL is high as START or STOP, which also makes it a glitch detector.
struct RegisterDevice {
  uint8_t address = 0x34;
  bool present = true;
  bool rejectRegister = false;
  bool rejectRead = false;
  bool requirePointerStop = false;
  uint8_t registers[256] = {};

  bool pullsSdaLow = false;
  unsigned starts = 0;
  unsigned stops = 0;
  unsigned addressedForWrite = 0;
  unsigned addressedForRead = 0;
  unsigned bytesRead = 0;
  unsigned masterAcknowledges = 0;
  std::vector<uint8_t> pointersSet;
  // Register data written by the master. The program must never cause one.
  std::vector<std::pair<uint8_t, uint8_t>> dataWrites;

  void onChange(bool previousScl, bool previousSda, bool scl, bool sda) {
    if (previousScl && scl && previousSda != sda) {
      if (!sda) {
        ++starts;
        mode_ = Mode::Receive;
        frame_ = Frame::Address;
        rises_ = 0;
        shift_ = 0;
      } else {
        ++stops;
        pointerCommitted_ = true;
        mode_ = Mode::Idle;
      }
      pullsSdaLow = false;
      return;
    }
    if (!previousScl && scl) onRisingClock(sda);
    if (previousScl && !scl) onFallingClock();
  }

 private:
  enum class Mode { Idle, Receive, Transmit };
  enum class Frame { Address, Pointer, Data };

  void onRisingClock(bool sda) {
    if (mode_ == Mode::Idle) return;
    ++rises_;
    if (mode_ == Mode::Receive && rises_ <= 8) {
      shift_ = static_cast<uint8_t>((shift_ << 1) | (sda ? 1 : 0));
    }
    if (mode_ == Mode::Transmit && rises_ == 9) masterAcknowledged_ = !sda;
  }

  void driveBit(unsigned bit) {
    pullsSdaLow = ((current_ >> bit) & 1) == 0;
  }

  void onFallingClock() {
    if (mode_ == Mode::Receive) {
      if (rises_ == 8) {
        if ((frame_ == Frame::Address &&
             (!present || (shift_ >> 1) != address ||
              ((shift_ & 1) && (rejectRead || (requirePointerStop && !pointerCommitted_))))) ||
            (frame_ == Frame::Pointer && rejectRegister)) {
          mode_ = Mode::Idle;
          return;
        }
        pullsSdaLow = true;  // acknowledge
      } else if (rises_ == 9) {
        pullsSdaLow = false;
        rises_ = 0;
        if (frame_ == Frame::Address) {
          if (shift_ & 1) {
            ++addressedForRead;
            mode_ = Mode::Transmit;
            current_ = registers[pointer_];
            ++bytesRead;
            driveBit(7);
          } else {
            ++addressedForWrite;
            frame_ = Frame::Pointer;
          }
        } else if (frame_ == Frame::Pointer) {
          pointer_ = shift_;
          pointerCommitted_ = false;
          pointersSet.push_back(pointer_);
          frame_ = Frame::Data;
        } else {
          dataWrites.emplace_back(pointer_, shift_);
          registers[pointer_] = shift_;
          ++pointer_;
        }
        shift_ = 0;
      }
    } else if (mode_ == Mode::Transmit) {
      if (rises_ < 8) {
        driveBit(7 - rises_);
      } else if (rises_ == 8) {
        pullsSdaLow = false;  // the master's acknowledge bit
      } else {
        rises_ = 0;
        if (masterAcknowledged_) {
          ++masterAcknowledges;
          ++pointer_;
          current_ = registers[pointer_];
          ++bytesRead;
          driveBit(7);
        } else {
          mode_ = Mode::Idle;
          pullsSdaLow = false;
        }
      }
    }
  }

  Mode mode_ = Mode::Idle;
  Frame frame_ = Frame::Address;
  unsigned rises_ = 0;
  uint8_t shift_ = 0;
  uint8_t pointer_ = 0;
  bool pointerCommitted_ = false;
  uint8_t current_ = 0;
  bool masterAcknowledged_ = false;
};

// ---- The coprocessor and the bus -----------------------------------------

struct Machine {
  explicit Machine(const pmu_key_poll::Program &program,
                   const pmu_key_poll::Config &config)
      : program(program), config(config) {
    assert(program.valid);
    // What ulp_load_binary() does with the header.
    assert(program.binary[0] == pmu_key_poll::kBinaryMagic);
    const uint32_t textOffset = program.binary[1] & 0xFFFF;
    const uint32_t textBytes = program.binary[1] >> 16;
    const uint32_t dataBytes = program.binary[2] & 0xFFFF;
    const uint32_t bssBytes = program.binary[2] >> 16;
    assert(textOffset == pmu_key_poll::kHeaderWords * 4);
    assert(bssBytes == 0);
    assert(textOffset + textBytes + dataBytes == program.binaryWords * 4u);
    assert(textBytes == program.codeWords * 4u);
    memory.assign(program.binary.begin() + pmu_key_poll::kHeaderWords,
                  program.binary.begin() + program.binaryWords);
  }

  pmu_key_poll::Program program;
  pmu_key_poll::Config config;
  std::vector<uint32_t> memory;  // RTC slow memory from word 0

  // Coprocessor state. Registers are deliberately dirty between runs.
  uint16_t r[4] = {0xDEAD, 0xBEEF, 0xFACE, 0xF00D};
  uint8_t stage = 0xAA;
  bool timerEnabled = true;
  uint64_t cycles = 0;
  uint64_t lastSclSink = 0;
  uint64_t lastSclRelease = 0;

  // The world.
  bool mainAsleep = true;
  bool wakeAfterStop = false;
  bool blockAfterStop = false;
  uint64_t shortestBusFree = UINT64_MAX;
  uint64_t lastStop = 0;
  bool sdaReleased = true;  // output latches of the two open-drain pads
  bool sclReleased = true;
  bool sdaHeldLow = false;  // a misbehaving device
  bool sclHeldLow = false;
  bool sdaCannotSink = false;
  bool sclCannotSink = false;
  unsigned holdClockAfterPulses = 0;
  // The firmware lends both pads to the RTC domain before it starts the
  // program; MUX_SEL = 0 hands a pad back to the digital GPIO.
  bool sdaRoutedToRtc = true;
  bool sclRoutedToRtc = true;
  std::vector<RegisterDevice *> devices;

  // Observations.
  unsigned wakeRequests = 0;
  unsigned wakeInstructions = 0;
  unsigned masterTransitions = 0;
  uint64_t shortestClockLow = UINT64_MAX;
  uint64_t shortestClockHigh = UINT64_MAX;
  uint64_t shortestStartHold = UINT64_MAX;   // SDA falls, then SCL falls
  uint64_t shortestStartSetup = UINT64_MAX;  // SCL rises, then SDA falls
  uint64_t shortestStopSetup = UINT64_MAX;   // SCL rises, then SDA rises
  unsigned clockPulses = 0;

  bool sda() const {
    if ((!sdaReleased && !sdaCannotSink) || sdaHeldLow) return false;
    for (const RegisterDevice *device : devices)
      if (device->pullsSdaLow) return false;
    return true;
  }
  bool scl() const { return (sclReleased || sclCannotSink) && !sclHeldLow; }

  uint16_t word(uint16_t address) const {
    return static_cast<uint16_t>(memory.at(address) & 0xFFFF);
  }
  uint16_t strikes() const { return word(program.strikesWord); }
  uint16_t lastReason() const { return program.reason(word(program.lastReasonWord)); }
  const char *lastBusFault() const {
    return program.faultName(word(program.lastBusFaultWord));
  }
  uint16_t lastStatus() const { return word(program.lastStatusWord); }
  uint16_t busFaults() const { return word(program.busFaultsWord); }

  void setLine(bool isSda, bool released) {
    assert(sdaRoutedToRtc && sclRoutedToRtc);
    const bool previousScl = scl();
    const bool previousSda = sda();
    if (!isSda) {
      if (released) lastSclRelease = cycles;
      else lastSclSink = cycles;
    } else if (released && !sdaReleased && sclCannotSink) {
      // Give a late falling edge time to settle before the abort STOP.
      assert(cycles - lastSclRelease >= pmu_key_poll::kHalfBitCycles);
    }
    bool &latch = isSda ? sdaReleased : sclReleased;
    if (latch != released) ++masterTransitions;
    latch = released;
    const bool nowScl = scl();
    const bool nowSda = sda();
    if (previousScl != nowScl) {
      const uint64_t duration = cycles - lastClockEdge_;
      if (clockRunning_) {
        if (nowScl) {
          if (duration < shortestClockLow) shortestClockLow = duration;
        } else {
          if (duration < shortestClockHigh) shortestClockHigh = duration;
          ++clockPulses;
        }
      }
      if (!nowScl && startPending_) {
        const uint64_t hold = cycles - lastStart_;
        if (hold < shortestStartHold) shortestStartHold = hold;
        startPending_ = false;
      }
      clockRunning_ = true;
      lastClockEdge_ = cycles;
    }
    if (previousScl && nowScl && previousSda != nowSda) {
      // START or STOP. Within a transfer the clock rose a known time ago.
      if (clockRunning_) {
        const uint64_t setup = cycles - lastClockEdge_;
        uint64_t &shortest = nowSda ? shortestStopSetup : shortestStartSetup;
        if (setup < shortest) shortest = setup;
      }
      if (nowSda) {
        lastStop = cycles;
        if (wakeAfterStop) mainAsleep = false;
        if (blockAfterStop) sdaHeldLow = true;
      } else {
        if (lastStop && cycles - lastStop < shortestBusFree)
          shortestBusFree = cycles - lastStop;
        startPending_ = true;
        lastStart_ = cycles;
      }
    }
    for (RegisterDevice *device : devices)
      device->onChange(previousScl, previousSda, nowScl, nowSda);
    if (!isSda && !released && holdClockAfterPulses != 0 &&
        clockPulses == holdClockAfterPulses) {
      sclHeldLow = true;
    }
  }

  void writeRegister(uint32_t peripheral, uint32_t address, uint32_t low,
                     uint32_t high, uint32_t data) {
    namespace reg = pmu_key_poll::rtc_register;
    assert(low == high);  // the program only ever writes single bits
    if (peripheral == reg::ulpTimer.peripheral &&
        address == reg::ulpTimer.word) {
      assert(low == reg::kUlpTimerEnableBit && data == 0);
      // Retiring: both pins went back to the digital domain first, released.
      assert(!sdaRoutedToRtc && !sclRoutedToRtc);
      timerEnabled = false;
      return;
    }
    assert(peripheral == ulp_fsm::peripheral::rtcIo);
    if (address == reg::padConfig(config.sdaRtcIo).word ||
        address == reg::padConfig(config.sclRtcIo).word) {
      // Only ever MUX_SEL, only ever to hand the pad back, and only with
      // both lines released.
      assert(low == reg::kPadMuxSelectBit && data == 0);
      assert(sdaReleased && sclReleased);
      (address == reg::padConfig(config.sdaRtcIo).word ? sdaRoutedToRtc
                                                       : sclRoutedToRtc) =
          false;
      return;
    }
    assert(address == reg::gpioOut.word && data <= 1);
    const bool release = data == 1;
    const uint32_t sdaBit = reg::kGpioBitBase + config.sdaRtcIo;
    const uint32_t sclBit = reg::kGpioBitBase + config.sclRtcIo;
    assert(low == sdaBit || low == sclBit);  // no other pad is touched
    setLine(low == sdaBit, release);
  }

  uint16_t readRegister(uint32_t peripheral, uint32_t address, uint32_t low,
                        uint32_t high) const {
    namespace reg = pmu_key_poll::rtc_register;
    assert(low == high);
    if (peripheral == reg::lowPowerState.peripheral &&
        address == reg::lowPowerState.word) {
      assert(low == reg::kReadyForWakeupBit);
      return mainAsleep ? 1 : 0;
    }
    assert(peripheral == reg::gpioIn.peripheral &&
           address == reg::gpioIn.word);
    if (low == static_cast<uint32_t>(reg::kGpioBitBase + config.sdaRtcIo))
      return sda() ? 1 : 0;
    assert(low == static_cast<uint32_t>(reg::kGpioBitBase + config.sclRtcIo));
    if (!sclReleased)
      assert(cycles - lastSclSink >= pmu_key_poll::kHalfBitCycles);
    return scl() ? 1 : 0;
  }

  // One timer period: from the entry point to HALT. Cycle costs are the ones
  // of the ULP-FSM instruction set reference (execute plus fetch).
  void run() {
    assert(timerEnabled);
    clockRunning_ = false;
    startPending_ = false;
    uint16_t pc = program.entry;
    unsigned instructions = 0;
    for (;;) {
      // A program that could loop forever would be caught here.
      assert(++instructions <= 4000);
      assert(pc < program.codeWords);  // never executes its data
      const uint32_t raw = memory[pc];
      const Instruction i = decode(raw);
      uint16_t next = static_cast<uint16_t>(pc + 1);
      switch (i.delay.opcode) {
        case ulp_fsm::opcode::delay:
          assert(i.delay.unused == 0);
          cycles += i.delay.cycles + 4;
          break;
        case ulp_fsm::opcode::halt:
          cycles += 2;
          return;
        case ulp_fsm::opcode::writeRegister:
          cycles += 12;
          writeRegister(i.wr_reg.periph_sel, i.wr_reg.addr, i.wr_reg.low,
                        i.wr_reg.high, i.wr_reg.data);
          break;
        case ulp_fsm::opcode::readRegister:
          assert(i.rd_reg.unused == 0);
          cycles += 8;
          r[0] = readRegister(i.rd_reg.periph_sel, i.rd_reg.addr, i.rd_reg.low,
                              i.rd_reg.high);
          break;
        case ulp_fsm::opcode::end:
          assert(i.end.sub_opcode == 0 && i.end.wakeup == 1 &&
                 i.end.unused == 0);
          cycles += 6;
          ++wakeInstructions;
          if (mainAsleep) ++wakeRequests;
          break;
        case ulp_fsm::opcode::store: {
          // Manual store of the low half-word without a label: I_ST().
          assert(i.st.sub_opcode == 4 && i.st.wr_way == 3 && i.st.upper == 0 &&
                 i.st.label == 0 && i.st.unused1 == 0 && i.st.unused2 == 0);
          cycles += 8;
          const uint32_t address = r[i.st.sreg] + i.st.offset;
          assert(address >= program.codeWords && address < memory.size());
          memory[address] = (memory[address] & 0xFFFF0000u) | r[i.st.dreg];
          break;
        }
        case ulp_fsm::opcode::load: {
          assert(i.ld.rd_upper == 0 && i.ld.unused1 == 0 && i.ld.unused2 == 0);
          cycles += 8;
          const uint32_t address = r[i.ld.sreg] + i.ld.offset;
          assert(address >= program.codeWords && address < memory.size());
          r[i.ld.dreg] = static_cast<uint16_t>(memory[address] & 0xFFFF);
          break;
        }
        case ulp_fsm::opcode::alu:
          cycles += 6;
          if (i.alu_cnt.sub_opcode == ulp_fsm::alu::stageCount) {
            assert(i.alu_cnt.unused1 == 0 && i.alu_cnt.unused2 == 0 &&
                   i.alu_cnt.unused3 == 0);
            if (i.alu_cnt.sel == ulp_fsm::alu::stageReset) {
              stage = 0;
            } else if (i.alu_cnt.sel == ulp_fsm::alu::stageIncrement) {
              stage = static_cast<uint8_t>(stage + i.alu_cnt.imm);
            } else {
              assert(i.alu_cnt.sel == ulp_fsm::alu::stageDecrement);
              stage = static_cast<uint8_t>(stage - i.alu_cnt.imm);
            }
          } else {
            uint16_t left = 0, right = 0;
            uint32_t sel = 0, dest = 0;
            if (i.alu_imm.sub_opcode == ulp_fsm::alu::immediate) {
              assert(i.alu_imm.unused1 == 0 && i.alu_imm.unused2 == 0);
              left = r[i.alu_imm.sreg];
              right = static_cast<uint16_t>(i.alu_imm.imm);
              sel = i.alu_imm.sel;
              dest = i.alu_imm.dreg;
            } else {
              assert(i.alu_reg.sub_opcode == ulp_fsm::alu::registers &&
                     i.alu_reg.unused1 == 0 && i.alu_reg.unused2 == 0);
              left = r[i.alu_reg.sreg];
              right = r[i.alu_reg.treg];
              sel = i.alu_reg.sel;
              dest = i.alu_reg.dreg;
              // A register move reads only its source.
              if (sel == ulp_fsm::alu::move) right = left;
            }
            switch (sel) {
              case ulp_fsm::alu::add:
                r[dest] = static_cast<uint16_t>(left + right);
                break;
              case ulp_fsm::alu::sub:
                r[dest] = static_cast<uint16_t>(left - right);
                break;
              case ulp_fsm::alu::bitAnd:
                r[dest] = left & right;
                break;
              case ulp_fsm::alu::bitOr:
                r[dest] = left | right;
                break;
              case ulp_fsm::alu::move:
                r[dest] = right;
                break;
              case ulp_fsm::alu::shiftLeft:
                r[dest] = static_cast<uint16_t>(left << (right & 0xF));
                break;
              case ulp_fsm::alu::shiftRight:
                r[dest] = static_cast<uint16_t>(left >> (right & 0xF));
                break;
              default:
                fail("unknown ALU operation", raw, pc);
            }
          }
          break;
        case ulp_fsm::opcode::branch:
          cycles += 4;
          if (i.bx.sub_opcode == ulp_fsm::branch::absolute) {
            assert(i.bx.type == ulp_fsm::branch::always && i.bx.unused1 == 0 &&
                   i.bx.unused2 == 0);
            next = i.bx.reg ? r[i.bx.dreg] : static_cast<uint16_t>(i.bx.addr);
          } else {
            bool taken = false;
            if (i.b.sub_opcode == ulp_fsm::branch::relativeOnR0) {
              // Compared values stay small, so signedness cannot matter.
              assert(r[0] < 0x8000 && i.b.imm < 0x8000);
              if (i.b.cmp == ulp_fsm::branch::r0Less) {
                taken = r[0] < i.b.imm;
              } else if (i.b.cmp == ulp_fsm::branch::r0Greater) {
                taken = r[0] > i.b.imm;
              } else {
                assert(i.b.cmp == ulp_fsm::branch::r0Equal);
                taken = r[0] == i.b.imm;
              }
            } else {
              assert(i.b.sub_opcode == ulp_fsm::branch::relativeOnStage);
              if (i.b.cmp == ulp_fsm::branch::stageLess) {
                taken = stage < i.b.imm;
              } else if (i.b.cmp == ulp_fsm::branch::stageGreaterOrEqual) {
                taken = stage >= i.b.imm;
              } else {
                assert(i.b.cmp == ulp_fsm::branch::stageLessOrEqual);
                taken = stage <= i.b.imm;
              }
            }
            if (taken) {
              const int target = static_cast<int>(pc) +
                                 (i.b.sign ? -static_cast<int>(i.b.offset)
                                           : static_cast<int>(i.b.offset));
              assert(target >= 0);
              next = static_cast<uint16_t>(target);
            }
          }
          break;
        default:
          fail("unexpected instruction", raw, pc);
      }
      pc = next;
    }
  }

 private:
  bool clockRunning_ = false;
  uint64_t lastClockEdge_ = 0;
  bool startPending_ = false;
  uint64_t lastStart_ = 0;
};

// Standard-mode I2C needs SCL low for 4.7 us and high for 4.0 us, and the
// same two times around START and STOP. RTC_FAST_CLK is an RC oscillator of
// nominally 17.5 MHz; these are the cycle counts that still meet the times
// if it runs a quarter fast.
constexpr uint64_t kCyclesFor4700ns = 103;
constexpr uint64_t kCyclesFor4000ns = 88;
static_assert(kCyclesFor4700ns * 1000 >= 4700 * 17.5 * 1.25);
static_assert(kCyclesFor4000ns * 1000 >= 4000 * 17.5 * 1.25);

constexpr pmu_key_poll::Config kBoard175{15, 14, 0x34, 0x49, 0x02};
constexpr pmu_key_poll::Program kProgram = pmu_key_poll::build(kBoard175);
static_assert(kProgram.valid);
static_assert(kProgram.binaryWords * sizeof(uint32_t) <=
              pmu_key_poll::kReservedBytes);

void expectBusIdle(const Machine &machine) {
  assert(machine.sdaReleased && machine.sclReleased);
}

// Still polling: the pads stay with the RTC domain.
void expectStillPolling(const Machine &machine) {
  assert(machine.timerEnabled);
  assert(machine.sdaRoutedToRtc && machine.sclRoutedToRtc);
}

// Retired for good: timer off and both pads back with the digital GPIO, as
// an image that never heard of this program expects them.
void expectRetired(const Machine &machine) {
  assert(!machine.timerEnabled);
  assert(!machine.sdaRoutedToRtc && !machine.sclRoutedToRtc);
  assert(machine.sdaReleased && machine.sclReleased);
}

void testEncodingMatchesTheReferenceLayout() {
  // Host bit-fields are laid out like the target's.
  Instruction probe{};
  probe.delay.cycles = 0x1234;
  probe.delay.opcode = 4;
  uint32_t raw = 0;
  std::memcpy(&raw, &probe, sizeof(raw));
  assert(raw == 0x40001234u);

  // Words checked by hand against the SDK macros.
  namespace reg = pmu_key_poll::rtc_register;
  assert(ulp_fsm::halt() == 0xB0000000u);                    // I_HALT()
  assert(ulp_fsm::wake() == 0x90000001u);                    // I_WAKE()
  assert(ulp_fsm::waitCycles(128) == 0x40000080u);           // I_DELAY(128)
  assert(ulp_fsm::moveImmediate(ulp_fsm::r2, 1) == 0x74800012u);
  // I_RD_REG(RTC_CNTL_LOW_POWER_ST_REG, 19, 19)
  assert(ulp_fsm::readRegister(reg::lowPowerState, 19, 19) == 0x29CC0034u);
  // I_END(): I_WR_REG_BIT(RTC_CNTL_ULP_CP_TIMER_REG, 31, 0)
  assert(ulp_fsm::writeRegister(reg::ulpTimer, 31, 31, 0) == 0x1FFC003Fu);
  // I_WR_REG(RTC_GPIO_OUT_REG, 25, 25, 0/1): SDA low or released
  assert(pmu_key_poll::detail::pullLow(15) == 0x1CE40100u);
  assert(pmu_key_poll::detail::release(15) == 0x1CE40500u);
  // I_WR_REG_BIT(RTC_IO_XTAL_32P_PAD_REG, RTC_IO_X32P_MUX_SEL_S, 0) and
  // I_WR_REG_BIT(RTC_IO_TOUCH_PAD14_REG, RTC_IO_TOUCH_PAD14_MUX_SEL_S, 0):
  // GPIO15 and GPIO14 back to the digital domain.
  assert(ulp_fsm::writeRegister(reg::padConfig(15), 19, 19, 0) == 0x19CC0130u);
  assert(ulp_fsm::writeRegister(reg::padConfig(14), 19, 19, 0) == 0x19CC012Fu);

  // Every field of every encoder lands where the layout says.
  Instruction i = decode(ulp_fsm::writeRegister({1, 0xA5}, 7, 29, 0x5A));
  assert(i.wr_reg.opcode == 1 && i.wr_reg.high == 29 && i.wr_reg.low == 7 &&
         i.wr_reg.data == 0x5A && i.wr_reg.periph_sel == 1 &&
         i.wr_reg.addr == 0xA5);
  i = decode(ulp_fsm::readRegister({1, 0x09}, 24, 25));
  assert(i.rd_reg.opcode == 2 && i.rd_reg.high == 25 && i.rd_reg.low == 24 &&
         i.rd_reg.periph_sel == 1 && i.rd_reg.addr == 9 &&
         i.rd_reg.unused == 0);
  i = decode(ulp_fsm::store(ulp_fsm::r1, ulp_fsm::r3, 0x2AB));
  assert(i.st.opcode == 6 && i.st.sub_opcode == 4 && i.st.wr_way == 3 &&
         i.st.upper == 0 && i.st.label == 0 && i.st.offset == 0x2AB &&
         i.st.sreg == 3 && i.st.dreg == 1);
  i = decode(ulp_fsm::load(ulp_fsm::r2, ulp_fsm::r1, 0x155));
  assert(i.ld.opcode == 13 && i.ld.rd_upper == 0 && i.ld.offset == 0x155 &&
         i.ld.sreg == 1 && i.ld.dreg == 2);
  i = decode(ulp_fsm::andImmediate(ulp_fsm::r1, ulp_fsm::r2, 0xBEEF));
  assert(i.alu_imm.opcode == 7 && i.alu_imm.sub_opcode == 1 &&
         i.alu_imm.sel == 2 && i.alu_imm.imm == 0xBEEF &&
         i.alu_imm.sreg == 2 && i.alu_imm.dreg == 1);
  i = decode(ulp_fsm::orRegisters(ulp_fsm::r3, ulp_fsm::r2, ulp_fsm::r1));
  assert(i.alu_reg.opcode == 7 && i.alu_reg.sub_opcode == 0 &&
         i.alu_reg.sel == 3 && i.alu_reg.treg == 1 && i.alu_reg.sreg == 2 &&
         i.alu_reg.dreg == 3);
  i = decode(ulp_fsm::stageIncrement(0xC3));
  assert(i.alu_cnt.opcode == 7 && i.alu_cnt.sub_opcode == 2 &&
         i.alu_cnt.sel == 0 && i.alu_cnt.imm == 0xC3);
  i = decode(ulp_fsm::stageReset());
  assert(i.alu_cnt.sub_opcode == 2 && i.alu_cnt.sel == 2);
  i = decode(ulp_fsm::jump(0x5A5));
  assert(i.bx.opcode == 8 && i.bx.sub_opcode == 1 && i.bx.type == 0 &&
         i.bx.reg == 0 && i.bx.addr == 0x5A5);
  i = decode(ulp_fsm::jumpRegister(ulp_fsm::r3));
  assert(i.bx.opcode == 8 && i.bx.sub_opcode == 1 && i.bx.reg == 1 &&
         i.bx.dreg == 3 && i.bx.addr == 0);
  i = decode(ulp_fsm::jumpIfR0Less(-100, 0x1234));
  assert(i.b.opcode == 8 && i.b.sub_opcode == 0 && i.b.sign == 1 &&
         i.b.offset == 100 && i.b.cmp == 0 && i.b.imm == 0x1234);
  i = decode(ulp_fsm::jumpIfR0Greater(100, 7));
  assert(i.b.sub_opcode == 0 && i.b.sign == 0 && i.b.offset == 100 &&
         i.b.cmp == 1 && i.b.imm == 7);
  i = decode(ulp_fsm::jumpIfStageLess(-9, 8));
  assert(i.b.sub_opcode == 2 && i.b.sign == 1 && i.b.offset == 9 &&
         i.b.cmp == 0 && i.b.imm == 8);
  assert(ulp_fsm::relativeReachable(127) && ulp_fsm::relativeReachable(-127));
  assert(!ulp_fsm::relativeReachable(128) &&
         !ulp_fsm::relativeReachable(-128));
}

void testImageFitsTheReservedMemory() {
  assert(kProgram.entry == 0);
  assert(kProgram.codeWords + 5 + pmu_key_poll::kHeaderWords ==
         kProgram.binaryWords);
  Machine machine(kProgram, kBoard175);
  assert(machine.strikes() == 0);
  assert(machine.busFaults() == 0);
  assert(machine.lastReason() == pmu_key_poll::kReasonNone);
  assert(std::strcmp(machine.lastBusFault(), "none") == 0);
  assert(machine.lastStatus() == pmu_key_poll::kStatusNeverRead);
  // The data words do not decode as anything the model would execute by
  // accident, and nothing after them belongs to the image.
  for (std::size_t i = kProgram.binaryWords; i < kProgram.binary.size(); ++i)
    assert(kProgram.binary[i] == 0);
}

void testCleanPollWithoutPressStaysAsleep() {
  Machine machine(kProgram, kBoard175);
  RegisterDevice pmu;
  pmu.requirePointerStop = true;
  pmu.registers[0x49] = 0x00;
  machine.devices.push_back(&pmu);
  const uint64_t start = machine.cycles;
  machine.run();

  assert(machine.wakeInstructions == 0);
  expectStillPolling(machine);
  assert(machine.strikes() == 0);
  assert(machine.busFaults() == 0);
  assert(machine.lastStatus() == 0x00);
  expectBusIdle(machine);
  // One register read: START, address+W, register, STOP, START,
  // address+R, one byte the master does not acknowledge, STOP.
  assert(pmu.starts == 2 && pmu.stops == 2);
  assert(pmu.addressedForWrite == 1 && pmu.addressedForRead == 1);
  assert(pmu.pointersSet.size() == 1 && pmu.pointersSet[0] == 0x49);
  assert(pmu.bytesRead == 1 && pmu.masterAcknowledges == 0);
  assert(pmu.dataWrites.empty());
  assert(!pmu.pullsSdaLow);
  // 4 bytes of 9 clocks plus the clock-high phase of the first STOP, at
  // standard-mode timing even on a fast oscillator.
  assert(machine.clockPulses == 4 * 9 + 1);
  assert(machine.shortestClockLow >= kCyclesFor4700ns);
  assert(machine.shortestClockHigh >= kCyclesFor4000ns);
  assert(machine.shortestStartHold >= kCyclesFor4000ns);
  assert(machine.shortestStartSetup >= kCyclesFor4700ns);
  assert(machine.shortestBusFree != UINT64_MAX &&
         machine.shortestBusFree >= kCyclesFor4700ns);
  assert(machine.shortestStopSetup >= kCyclesFor4000ns);
  assert(machine.shortestStartHold != UINT64_MAX &&
         machine.shortestStartSetup != UINT64_MAX &&
         machine.shortestStopSetup != UINT64_MAX);
  // A whole poll stays near a millisecond at 17.5 MHz.
  assert(machine.cycles - start < 20000);
}

void testLatchedPressWakesAndIsLeftLatched() {
  Machine machine(kProgram, kBoard175);
  RegisterDevice pmu;
  pmu.registers[0x49] = 0x02;
  machine.devices.push_back(&pmu);
  machine.run();
  assert(machine.wakeRequests == 1);
  assert(machine.lastStatus() == 0x02);
  assert(machine.strikes() == 0);
  expectStillPolling(machine);  // the booting firmware stops the timer
  assert(pmu.dataWrites.empty());
  assert(pmu.registers[0x49] == 0x02);  // the firmware acknowledges it
  expectBusIdle(machine);
  // A request that did not take is repeated by the next period.
  machine.run();
  assert(machine.wakeRequests == 2);
  assert(pmu.dataWrites.empty());
}

void testOnlyThePressBitWakes() {
  for (unsigned status = 0; status < 256; ++status) {
    Machine machine(kProgram, kBoard175);
    RegisterDevice pmu;
    pmu.registers[0x49] = static_cast<uint8_t>(status);
    // Neighbouring registers must not leak into the decision.
    pmu.registers[0x48] = 0xFF;
    pmu.registers[0x4A] = 0xFF;
    machine.devices.push_back(&pmu);
    machine.run();
    assert(machine.lastStatus() == status);
    assert(machine.wakeRequests == ((status & 0x02) ? 1u : 0u));
    assert(pmu.dataWrites.empty());
    expectBusIdle(machine);
  }
}

void testAwakeMainProcessorIsLeftAlone() {
  Machine machine(kProgram, kBoard175);
  RegisterDevice pmu;
  pmu.registers[0x49] = 0x02;  // even with a press latched
  machine.devices.push_back(&pmu);
  machine.mainAsleep = false;
  for (unsigned poll = 1; poll <= pmu_key_poll::kStrikeLimit; ++poll) {
    expectStillPolling(machine);
    machine.run();
    assert(machine.strikes() == poll);
    assert(machine.lastReason() == pmu_key_poll::kReasonMainAwake);
  }
  // The bus was never touched and polling ended itself, pins handed back.
  assert(machine.masterTransitions == 0);
  assert(pmu.starts == 0);
  assert(machine.wakeInstructions == 0);
  expectRetired(machine);
  assert(machine.lastStatus() == pmu_key_poll::kStatusNeverRead);
  // Expected around every sleep, so not a bus fault.
  assert(machine.busFaults() == 0);
}

void testHeldLineIsNeverClocked() {
  for (int line = 0; line < 2; ++line) {
    Machine machine(kProgram, kBoard175);
    RegisterDevice pmu;
    pmu.registers[0x49] = 0x02;
    machine.devices.push_back(&pmu);
    (line == 0 ? machine.sdaHeldLow : machine.sclHeldLow) = true;
    machine.run();
    assert(machine.masterTransitions == 0);
    assert(machine.strikes() == 1);
    assert(machine.lastReason() == pmu_key_poll::kReasonBusNotIdle);
    assert(machine.wakeInstructions == 0);
    expectBusIdle(machine);
    assert(machine.busFaults() == 1);
    // The line clears: polling resumes and the strikes reset, but the failed
    // poll stays on record for the next boot.
    machine.sdaHeldLow = machine.sclHeldLow = false;
    machine.run();
    assert(machine.strikes() == 0);
    assert(machine.busFaults() == 1);
    assert(machine.wakeRequests == 1);
  }
}

void testClockGoingLowMidReadCannotWake() {
  Machine machine(kProgram, kBoard175);
  RegisterDevice pmu;
  pmu.registers[0x49] = 0x80; // First data bit high, PWR event clear.
  machine.devices.push_back(&pmu);
  machine.holdClockAfterPulses = 28; // Address and register, STOP/START, read address.
  machine.run();
  assert(machine.sclHeldLow && machine.clockPulses == 28);
  assert(machine.lastStatus() == pmu_key_poll::kStatusNeverRead);
  assert(machine.lastReason() == pmu_key_poll::kReasonClockHeldLow);
  assert(machine.strikes() == 1 && machine.busFaults() == 1);
  assert(machine.wakeRequests == 0);
  expectBusIdle(machine);
}

void testMissingDeviceEndsWithStopAndGivesUp() {
  Machine machine(kProgram, kBoard175);
  RegisterDevice pmu;
  pmu.present = false;
  machine.devices.push_back(&pmu);
  for (unsigned poll = 1; poll <= pmu_key_poll::kStrikeLimit; ++poll) {
    expectStillPolling(machine);
    const unsigned pulsesBefore = machine.clockPulses;
    machine.run();
    assert(machine.strikes() == poll);
    assert(machine.lastReason() == pmu_key_poll::kReasonNoAcknowledge);
    // One address byte, then a proper STOP: nothing is retried or clocked on.
    assert(machine.clockPulses - pulsesBefore == 9);
    assert(pmu.starts == poll && pmu.stops == poll);
    expectBusIdle(machine);
  }
  expectRetired(machine);
  assert(machine.wakeInstructions == 0);
  assert(machine.busFaults() == pmu_key_poll::kStrikeLimit);
}

void testUndrivenPadsAreDetectedBeforeSendingAnAddress() {
  for (bool sda : {true, false}) {
    Machine machine(kProgram, kBoard175);
    RegisterDevice pmu;
    machine.devices.push_back(&pmu);
    machine.sdaCannotSink = sda;
    machine.sclCannotSink = !sda;
    for (unsigned n = 0; n < pmu_key_poll::kStrikeLimit; ++n) {
      machine.run();
      assert(machine.lastReason() == (sda ? pmu_key_poll::kReasonSdaNotDriven
                                          : pmu_key_poll::kReasonSclNotDriven));
      assert(std::strcmp(machine.lastBusFault(), sda ? "sda_high" : "scl_high") == 0);
      assert(machine.busFaults() == n + 1);
      expectBusIdle(machine);
    }
    assert(machine.wakeInstructions == 0 && machine.clockPulses == 0);
    assert(pmu.starts == pmu.stops && pmu.addressedForWrite == 0);
    expectRetired(machine);
  }
}

void testOwnershipCheckedAgainAfterPointerStop() {
  for (bool wake : {false, true}) {
    Machine machine(kProgram, kBoard175);
    RegisterDevice pmu;
    machine.devices.push_back(&pmu);
    machine.wakeAfterStop = wake;
    machine.blockAfterStop = !wake;
    machine.run();
    assert(machine.lastReason() == (wake ? pmu_key_poll::kReasonMainAwake
                                         : pmu_key_poll::kReasonBusNotIdle));
    assert(machine.busFaults() == (wake ? 0 : 1));
    assert(pmu.starts == 1 && pmu.stops == 1 && pmu.bytesRead == 0);
    assert(pmu.pointersSet.size() == 1 && pmu.dataWrites.empty());
    assert(machine.wakeInstructions == 0);
    expectBusIdle(machine);
  }
}

void testNackPhaseSurvivesRecoveryAndCpuWake() {
  for (int phase = 0; phase < 3; ++phase) {
    Machine machine(kProgram, kBoard175);
    RegisterDevice pmu;
    machine.devices.push_back(&pmu);
    pmu.present = phase != 0;
    pmu.rejectRegister = phase == 1;
    pmu.rejectRead = phase == 2;
    pmu.registers[0x49] = 2;
    machine.run();
    assert(machine.lastReason() == pmu_key_poll::kReasonNoAcknowledge);
    const char *expected[] = {"write_addr_nack", "register_nack", "read_addr_nack"};
    assert(std::strcmp(machine.lastBusFault(), expected[phase]) == 0);
    assert(machine.wakeInstructions == 0 && pmu.bytesRead == 0);
    assert(machine.lastStatus() == pmu_key_poll::kStatusNeverRead);
    assert(pmu.dataWrites.empty() && pmu.stops > 0);
    expectBusIdle(machine);
    pmu.present = true;
    pmu.rejectRead = pmu.rejectRegister = false;
    machine.run();
    assert(machine.strikes() == 0 && machine.wakeRequests == 1);
    machine.mainAsleep = false;
    machine.run();
    assert(machine.lastReason() == pmu_key_poll::kReasonMainAwake);
    assert(machine.busFaults() == 1);
    assert(std::strcmp(machine.lastBusFault(), expected[phase]) == 0);
    assert(pmu.dataWrites.empty());
  }
}

void testD754Retirement() {
  Machine machine(kProgram, kBoard175);
  RegisterDevice pmu;
  pmu.present = false;
  machine.devices.push_back(&pmu);
  machine.mainAsleep = false;
  machine.run();
  machine.mainAsleep = true;
  for (unsigned n = 1; n < pmu_key_poll::kStrikeLimit; ++n) machine.run();
  expectRetired(machine);
  assert(machine.strikes() == 32 && machine.busFaults() == 31);
  assert(machine.lastStatus() == 0xFFFF && machine.lastReason() == 3);
  assert(std::strcmp(machine.lastBusFault(), "write_addr_nack") == 0);
}

void testStrikesAreConsecutive() {
  Machine machine(kProgram, kBoard175);
  RegisterDevice pmu;
  machine.devices.push_back(&pmu);
  for (unsigned round = 0; round < 3; ++round) {
    pmu.present = false;
    for (unsigned poll = 0; poll + 1 < pmu_key_poll::kStrikeLimit; ++poll)
      machine.run();
    assert(machine.strikes() == pmu_key_poll::kStrikeLimit - 1);
    expectStillPolling(machine);
    pmu.present = true;
    machine.run();
    assert(machine.strikes() == 0);
    expectStillPolling(machine);
    assert(machine.busFaults() ==
           (round + 1) * (pmu_key_poll::kStrikeLimit - 1));
  }
}

void testBusFaultCountSaturates() {
  Machine machine(kProgram, kBoard175);
  RegisterDevice pmu;
  pmu.present = false;
  machine.devices.push_back(&pmu);
  machine.memory[kProgram.busFaultsWord] = pmu_key_poll::kBusFaultLimit - 1;
  machine.run();
  assert(machine.busFaults() == pmu_key_poll::kBusFaultLimit);
  machine.run();
  machine.run();
  assert(machine.busFaults() == pmu_key_poll::kBusFaultLimit);
  assert(machine.strikes() == 3);
}

void testDeviceThatLocksTheBusIsNotFought() {
  // A device that starts holding SDA low in the middle of the transfer.
  Machine machine(kProgram, kBoard175);
  RegisterDevice pmu;
  pmu.registers[0x49] = 0xFF;
  machine.devices.push_back(&pmu);
  machine.run();
  assert(machine.lastStatus() == 0xFF);
  machine.sdaHeldLow = true;
  const unsigned transitionsBefore = machine.masterTransitions;
  for (unsigned poll = 1; poll <= 5; ++poll) {
    machine.run();
    assert(machine.lastReason() == pmu_key_poll::kReasonBusNotIdle);
    assert(machine.strikes() == poll);
  }
  assert(machine.masterTransitions == transitionsBefore);
}

void testOtherDevicesAreNotAddressed() {
  Machine machine(kProgram, kBoard175);
  RegisterDevice pmu;
  RegisterDevice expander;
  expander.address = 0x20;
  RegisterDevice receiver;  // the GNSS variant's extra device
  receiver.address = 0x50;
  pmu.registers[0x49] = 0x02;
  expander.registers[0x49] = 0x00;
  machine.devices = {&expander, &pmu, &receiver};
  machine.run();
  assert(machine.wakeRequests == 1);
  for (const RegisterDevice *other : {&expander, &receiver}) {
    assert(other->addressedForWrite == 0 && other->addressedForRead == 0);
    assert(other->dataWrites.empty() && other->pointersSet.empty());
    assert(!other->pullsSdaLow);
    assert(other->starts == 2 && other->stops == 2);
  }
}

void testProgramFollowsItsConfiguration() {
  constexpr pmu_key_poll::Config other{3, 2, 0x51, 0x10, 0x80};
  constexpr pmu_key_poll::Program program = pmu_key_poll::build(other);
  static_assert(program.valid);
  Machine machine(program, other);
  RegisterDevice device;
  device.address = 0x51;
  device.registers[0x10] = 0x80;
  device.registers[0x49] = 0x02;
  machine.devices.push_back(&device);
  machine.run();
  assert(machine.wakeRequests == 1);
  assert(device.pointersSet.size() == 1 && device.pointersSet[0] == 0x10);
  device.registers[0x10] = 0x7F;
  machine.run();
  assert(machine.wakeRequests == 1);

  // Pins that are not RTC IOs, a shared pin, a general-call style address or
  // an empty wake mask do not assemble.
  static_assert(!pmu_key_poll::build({22, 14, 0x34, 0x49, 0x02}).valid);
  static_assert(!pmu_key_poll::build({15, 38, 0x34, 0x49, 0x02}).valid);
  static_assert(!pmu_key_poll::build({15, 15, 0x34, 0x49, 0x02}).valid);
  static_assert(!pmu_key_poll::build({15, 14, 0x80, 0x49, 0x02}).valid);
  static_assert(!pmu_key_poll::build({15, 14, 0x34, 0x49, 0x00}).valid);
}

}  // namespace

int main() {
  testEncodingMatchesTheReferenceLayout();
  testImageFitsTheReservedMemory();
  testCleanPollWithoutPressStaysAsleep();
  testLatchedPressWakesAndIsLeftLatched();
  testOnlyThePressBitWakes();
  testAwakeMainProcessorIsLeftAlone();
  testHeldLineIsNeverClocked();
  testClockGoingLowMidReadCannotWake();
  testMissingDeviceEndsWithStopAndGivesUp();
  testUndrivenPadsAreDetectedBeforeSendingAnAddress();
  testOwnershipCheckedAgainAfterPointerStop();
  testNackPhaseSurvivesRecoveryAndCpuWake();
  testD754Retirement();
  testStrikesAreConsecutive();
  testBusFaultCountSaturates();
  testDeviceThatLocksTheBusIsNotFought();
  testOtherDevicesAreNotAddressed();
  testProgramFollowsItsConfiguration();
  std::puts("PMU key poll program tests passed");
  return 0;
}
