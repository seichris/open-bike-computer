#pragma once

#include <cstdint>

// ESP32-S3 ULP-FSM instruction words, built at compile time by the ordinary
// C++ compiler. The firmware runtime pins neither the ULP assembler nor a
// RISC-V compiler, and the Arduino core is built with CONFIG_ULP_COPROC_TYPE_FSM,
// so a program is assembled here instead of in a separate ULP build step.
//
// Every instruction is one little-endian 32-bit word. The words are the ones
// Espressif's own assembler emits for this chip (esp32ulp-elf-as
// --mcpu=esp32s3, binutils 2.38_20240113). For this subset, the ESP-IDF v5.5
// instruction definitions in
// components/ulp/ulp_fsm/include/esp32s3/ulp.h agree with it for everything
// offered here except a register move (see moveRegister()).
//
// Deliberately not offered: the stage counter and its branch (JUMPS).
// The SDK's I_BSL/I_BSGE/I_BSLE macros and the ESP32-S3 reference manual
// (v1.8, 2.5.2.6) describe a 2-bit condition in bits 17:16. The assembler
// writes a 3-bit selector into bits 17:15 (LT 1, GT 3, EQ 4, LE 5, GE 7), so
// the macro's "less than" is selector 0, which the assembler never produces.
// The 1.75 reported a write-address NACK. In simulation a branch that
// falls through after the first bit reproduces that symptom. Avoid the
// disputed encoding on both paths by counting with a marker bit in a
// general register and branching on R0.
//
// lib/power/pwr_key_wake.cpp checks the opcode and register constants against
// the SDK header when it is compiled for the target, and
// tools/tests/test_pmu_key_poll_program.cpp pins the assembler's words and
// runs the program on the host.
//
// Names stay lower-case on purpose: the SDK header defines R0..R3 and I_*
// as macros.
namespace ulp_fsm {

// General-purpose 16-bit registers.
constexpr uint8_t r0 = 0;
constexpr uint8_t r1 = 1;
constexpr uint8_t r2 = 2;
constexpr uint8_t r3 = 3;

namespace opcode {
constexpr uint32_t writeRegister = 1;
constexpr uint32_t readRegister = 2;
constexpr uint32_t delay = 4;
constexpr uint32_t store = 6;
constexpr uint32_t alu = 7;
constexpr uint32_t branch = 8;
constexpr uint32_t end = 9;
constexpr uint32_t halt = 11;
constexpr uint32_t load = 13;
}  // namespace opcode

namespace alu {
// sub_opcode
constexpr uint32_t registers = 0;
constexpr uint32_t immediate = 1;
// sel
constexpr uint32_t add = 0;
constexpr uint32_t sub = 1;
constexpr uint32_t bitAnd = 2;
constexpr uint32_t bitOr = 3;
constexpr uint32_t move = 4;
constexpr uint32_t shiftLeft = 5;
constexpr uint32_t shiftRight = 6;
}  // namespace alu

namespace branch {
// sub_opcode
constexpr uint32_t relativeOnR0 = 0;
constexpr uint32_t absolute = 1;
// cmp for relativeOnR0
constexpr uint32_t r0Less = 0;
constexpr uint32_t r0Greater = 1;
constexpr uint32_t r0Equal = 2;
// type for absolute
constexpr uint32_t always = 0;
}  // namespace branch

// periph_sel of the register instructions.
namespace peripheral {
constexpr uint32_t rtcCntl = 0;
constexpr uint32_t rtcIo = 1;
}  // namespace peripheral

// Manual store, low half-word without a label: I_ST().
constexpr uint32_t kStoreManual = 4;
constexpr uint32_t kStoreWithoutLabel = 3;

// A register as the ULP addresses it: the peripheral and the word offset
// inside it.
struct PeripheralRegister {
  uint32_t peripheral;
  uint32_t word;
};

// ---- Instructions --------------------------------------------------------

// Wait for the given number of RTC_FAST_CLK cycles.
constexpr uint32_t waitCycles(uint16_t cycles) {
  return (opcode::delay << 28) | cycles;
}

// Stop this run. The ULP timer starts the program again if it is enabled.
constexpr uint32_t halt() { return opcode::halt << 28; }

// reg[high:low] = value (at most 8 bits).
constexpr uint32_t writeRegister(PeripheralRegister reg, uint8_t low,
                                 uint8_t high, uint8_t value) {
  return (opcode::writeRegister << 28) |
         (static_cast<uint32_t>(high & 0x1F) << 23) |
         (static_cast<uint32_t>(low & 0x1F) << 18) |
         (static_cast<uint32_t>(value) << 10) | ((reg.peripheral & 0x3) << 8) |
         (reg.word & 0xFF);
}

// r0 = reg[high:low] (at most 16 bits).
constexpr uint32_t readRegister(PeripheralRegister reg, uint8_t low,
                                uint8_t high) {
  return (opcode::readRegister << 28) |
         (static_cast<uint32_t>(high & 0x1F) << 23) |
         (static_cast<uint32_t>(low & 0x1F) << 18) |
         ((reg.peripheral & 0x3) << 8) | (reg.word & 0xFF);
}

// Ask the RTC controller to wake the main processor.
constexpr uint32_t wake() { return (opcode::end << 28) | 1u; }

// RTC_SLOW_MEM[address + offset] low half-word = value.
constexpr uint32_t store(uint8_t valueReg, uint8_t addressReg,
                         uint16_t offset) {
  return (opcode::store << 28) | (kStoreManual << 25) |
         (static_cast<uint32_t>(offset & 0x7FF) << 10) |
         (kStoreWithoutLabel << 7) | (static_cast<uint32_t>(addressReg & 0x3) << 2) |
         (valueReg & 0x3u);
}

// dest = RTC_SLOW_MEM[address + offset] low half-word.
constexpr uint32_t load(uint8_t destReg, uint8_t addressReg, uint16_t offset) {
  return (opcode::load << 28) | (static_cast<uint32_t>(offset & 0x7FF) << 10) |
         (static_cast<uint32_t>(addressReg & 0x3) << 2) | (destReg & 0x3u);
}

constexpr uint32_t aluImmediate(uint32_t sel, uint8_t destReg, uint8_t srcReg,
                                uint16_t value) {
  return (opcode::alu << 28) | (alu::immediate << 26) | (sel << 21) |
         (static_cast<uint32_t>(value) << 4) |
         (static_cast<uint32_t>(srcReg & 0x3) << 2) | (destReg & 0x3u);
}

constexpr uint32_t aluRegisters(uint32_t sel, uint8_t destReg, uint8_t srcReg,
                                uint8_t otherReg) {
  return (opcode::alu << 28) | (alu::registers << 26) | (sel << 21) |
         (static_cast<uint32_t>(otherReg & 0x3) << 4) |
         (static_cast<uint32_t>(srcReg & 0x3) << 2) | (destReg & 0x3u);
}

constexpr uint32_t moveImmediate(uint8_t destReg, uint16_t value) {
  return aluImmediate(alu::move, destReg, 0, value);
}
// The source goes into both operand fields, as the assembler writes it. The
// SDK's I_MOVR() leaves the second field at R0. Duplicating the source
// makes the result independent of which operand the chip reads.
constexpr uint32_t moveRegister(uint8_t destReg, uint8_t srcReg) {
  return aluRegisters(alu::move, destReg, srcReg, srcReg);
}
constexpr uint32_t addImmediate(uint8_t destReg, uint8_t srcReg,
                                uint16_t value) {
  return aluImmediate(alu::add, destReg, srcReg, value);
}
constexpr uint32_t andImmediate(uint8_t destReg, uint8_t srcReg,
                                uint16_t value) {
  return aluImmediate(alu::bitAnd, destReg, srcReg, value);
}
constexpr uint32_t shiftLeftImmediate(uint8_t destReg, uint8_t srcReg,
                                      uint16_t bits) {
  return aluImmediate(alu::shiftLeft, destReg, srcReg, bits);
}
constexpr uint32_t orRegisters(uint8_t destReg, uint8_t srcReg,
                               uint8_t otherReg) {
  return aluRegisters(alu::bitOr, destReg, srcReg, otherReg);
}

// Jump to an absolute word address.
constexpr uint32_t jump(uint16_t address) {
  return (opcode::branch << 28) | (branch::absolute << 26) |
         (branch::always << 22) | (static_cast<uint32_t>(address & 0x7FF) << 2);
}

// Jump to the word address held in a register.
constexpr uint32_t jumpRegister(uint8_t addressReg) {
  return (opcode::branch << 28) | (branch::absolute << 26) |
         (branch::always << 22) | (1u << 21) | (addressReg & 0x3u);
}

// Relative jumps are a sign bit and a 7-bit distance in words.
constexpr bool relativeReachable(int offset) {
  return offset >= -127 && offset <= 127;
}

constexpr uint32_t relative(uint32_t subOpcode, uint32_t compare, int offset,
                            uint16_t threshold) {
  return (opcode::branch << 28) | (subOpcode << 26) |
         ((offset < 0 ? 1u : 0u) << 25) |
         (static_cast<uint32_t>(offset < 0 ? -offset : offset) << 18) |
         (compare << 16) | threshold;
}

// Jump by `offset` words when r0 < threshold.
constexpr uint32_t jumpIfR0Less(int offset, uint16_t threshold) {
  return relative(branch::relativeOnR0, branch::r0Less, offset, threshold);
}
// Jump by `offset` words when r0 > threshold.
constexpr uint32_t jumpIfR0Greater(int offset, uint16_t threshold) {
  return relative(branch::relativeOnR0, branch::r0Greater, offset, threshold);
}
}  // namespace ulp_fsm
