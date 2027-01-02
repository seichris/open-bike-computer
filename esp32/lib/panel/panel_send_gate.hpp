#pragma once

#include <atomic>

// True while a frame is on its way to a panel that gets it in strips. Each
// strip is read from PSRAM just before it is sent, so other work that keeps
// PSRAM busy makes the frame late, and the panel's scan crosses it. Background
// work that can wait a few milliseconds does. Never set on other panels.
namespace panel_send_gate {

inline std::atomic<bool> sending{false};

} // namespace panel_send_gate
