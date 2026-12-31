#pragma once

// Map profiles are also compiled by portable tools without a selected board.
// In firmware the board definition owns the display capability.
#if defined(WAVESHARE_AMOLED_175) || defined(WAVESHARE_AMOLED_206) || defined(WAVESHARE_EPAPER_397)
#include "board.hpp"
namespace board::maps {
inline constexpr bool colorDisplay = !board::display::monochrome;
}
#else
namespace board::maps {
inline constexpr bool colorDisplay = false;
}
#endif
