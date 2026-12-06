#pragma once

#include <cstdint>

namespace panel_video {

#if DEVICE_REMOTE_DEBUG
void poll(uint32_t now);
void offer(const uint16_t *pixels, uint16_t width, uint16_t height,
           uint32_t shownAt);
#else
inline void poll(uint32_t) {}
inline void offer(const uint16_t *, uint16_t, uint16_t, uint32_t) {}
#endif

} // namespace panel_video
