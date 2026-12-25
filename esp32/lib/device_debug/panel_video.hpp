#pragma once

#include <cstdint>

namespace panel_video {

#if DEVICE_REMOTE_DEBUG
void beginShutdown();
bool pollShutdownQuiescence();
void poll(uint32_t now);
void offer(const uint16_t *pixels, uint16_t width, uint16_t height,
           uint32_t shownAt, uint32_t writtenPixels, uint32_t transferUs);
bool capturing();
bool useArrowWindows();
bool useFollowCamera();
uint32_t arrowWindowEpoch();
void invalidateArrowWindow();
#else
inline void beginShutdown() {}
inline bool pollShutdownQuiescence() { return true; }
inline void poll(uint32_t) {}
inline void offer(const uint16_t *, uint16_t, uint16_t, uint32_t, uint32_t,
                  uint32_t) {}
inline bool useArrowWindows() { return false; }
inline bool useFollowCamera() { return false; }
inline uint32_t arrowWindowEpoch() { return 0; }
inline void invalidateArrowWindow() {}
#endif

} // namespace panel_video
