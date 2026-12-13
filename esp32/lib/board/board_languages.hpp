#pragma once

// Also used by the portable presenters with no hardware target selected.
// E-paper is qualified only for Latin text at the panel's 1-bit threshold.
namespace board::languages {
#if defined(WAVESHARE_EPAPER_397)
inline constexpr bool chinese = false;
#else
inline constexpr bool chinese = true;
#endif
} // namespace board::languages
