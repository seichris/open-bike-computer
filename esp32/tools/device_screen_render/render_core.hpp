// Host render harness core: one LVGL display at the board's panel size, a
// deterministic clock, and frame capture with the label geometry the checks
// in render_device_screens.py need.
#pragma once

#include <lvgl.h>

#include <cstdint>

namespace render {

// The board this executable was compiled for, e.g. "round466".
const char *panelName();
int32_t panelWidth();
int32_t panelHeight();

// The harness clock behind lv_tick and millis().
uint32_t nowMs();
// Advance the clock in 10 ms steps, running LVGL timers (animations settle).
void advance(uint32_t milliseconds);

// Replace the active screen with a fresh black one and return it. The old
// screen and everything on it is deleted.
lv_obj_t *freshScreen();

// Draw the whole display and write <screen>.<state>.rgb (RGB888) and
// <screen>.<state>.json (every label's geometry) to the output folder.
void capture(const char *screen, const char *state);

// A scene renders one screen in all its states. Each translation unit
// registers its scenes with RENDER_SCENE.
using SceneFunction = void (*)();
struct SceneRegistration {
  SceneRegistration(const char *name, SceneFunction function);
};

} // namespace render

#define RENDER_SCENE_JOIN2(a, b) a##b
#define RENDER_SCENE_JOIN(a, b) RENDER_SCENE_JOIN2(a, b)
#define RENDER_SCENE(name)                                                     \
  static void RENDER_SCENE_JOIN(renderScene_, __LINE__)();                     \
  static render::SceneRegistration RENDER_SCENE_JOIN(renderSceneRegistration_, \
                                                     __LINE__)(                \
      name, RENDER_SCENE_JOIN(renderScene_, __LINE__));                        \
  static void RENDER_SCENE_JOIN(renderScene_, __LINE__)()
