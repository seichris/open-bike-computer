// Host stand-in for <Arduino.h>: only what the rendered screen files use.
// The render harness drives time itself (render::nowMs), so millis() is the
// harness clock, not wall time.
#pragma once

#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#ifndef PROGMEM
#define PROGMEM
#endif
#ifndef IRAM_ATTR
#define IRAM_ATTR
#endif
#ifndef EXT_RAM_BSS_ATTR
#define EXT_RAM_BSS_ATTR
#endif

uint32_t millis();
inline uint32_t micros() { return millis() * 1000U; }
inline void delay(uint32_t) {}

#define log_v(...) ((void)0)
#define log_d(...) ((void)0)
#define log_i(...) ((void)0)
#define log_w(...) ((void)0)
#define log_e(...) ((void)0)

struct HostSerial {
  template <typename... Args> int printf(const char *, Args...) { return 0; }
  template <typename T> size_t print(T) { return 0; }
  template <typename T> size_t println(T) { return 0; }
  size_t println() { return 0; }
};
inline HostSerial Serial;
