#pragma once

#include "mapPresentation.hpp"
#include "map_projection.hpp"

namespace map_handoff {

struct Adjustment {
  double scale = 1.0;
  double angle = 0.0;
};

// Match nearby ground points around the live rider. Rotating and scaling the
// new raster about that pivot keeps the arrow still and moves all its baked
// pixels (including the route) together. Elevated geometry is approximate.
inline Adjustment registerFrame(const map_projection::Projection &previous,
                                const map_projection::Projection &next,
                                map_transform::WorldPoint rider) {
  const auto before = previous.projectWorld(rider);
  const auto after = next.projectWorld(rider);
  if (!before.valid || !after.valid)
    return {};

  constexpr map_presentation::ScreenPoint samples[]{
      {-110, -24}, {110, -24}, {-104, -120},
      {104, -120}, {0, -170}, {0, 55}};
  double dot = 0.0;
  double cross = 0.0;
  double squared = 0.0;
  for (const auto sample : samples) {
    const auto ground = next.groundForScreen(after.x + sample.x, after.y + sample.y);
    const auto old = previous.projectWorld(next.worldForGround(ground));
    if (!old.valid)
      return {};
    const double x = old.x - before.x;
    const double y = old.y - before.y;
    dot += sample.x * x + sample.y * y;
    cross += sample.x * y - sample.y * x;
    squared += sample.x * sample.x + sample.y * sample.y;
  }
  const double scale = std::clamp(std::hypot(dot, cross) / squared, 0.96, 1.04);
  constexpr double kAngleLimit = 9.0 * map_presentation::kPi / 180.0;
  return {scale, std::clamp(std::atan2(cross, dot), -kAngleLimit, kAngleLimit)};
}

inline map_presentation::ScreenPoint transformPoint(
    map_presentation::ScreenPoint point, map_presentation::ScreenPoint pivot,
    Adjustment adjustment) {
  const auto rotated =
      map_presentation::presentFramePoint(point, pivot, {}, adjustment.angle);
  return {pivot.x + rotated.x * adjustment.scale,
          pivot.y + rotated.y * adjustment.scale};
}

// In a round viewport the inverse of the image transform is another circle.
// Check the sampled frame before applying the correction to the LVGL canvas.
inline bool coversRoundViewport(double renderWidth, double renderHeight,
                                double viewportWidth, double viewportHeight,
                                map_presentation::ScreenPoint pivot,
                                map_presentation::ScreenPoint shift,
                                Adjustment adjustment, double safety) {
  const auto center = transformPoint(
      {renderWidth * 0.5 - shift.x, renderHeight * 0.5 - shift.y}, pivot,
      {1.0 / adjustment.scale, -adjustment.angle});
  const double radius = std::max(viewportWidth, viewportHeight) * 0.5 /
                        adjustment.scale;
  return center.x - radius >= safety && center.y - radius >= safety &&
         center.x + radius <= renderWidth - safety &&
         center.y + radius <= renderHeight - safety;
}

struct Transition {
  static constexpr uint8_t kSteps = 3;
  static constexpr uint32_t kMaximumMs = 1050;
  Adjustment initial{};
  uint32_t startedAt = 0;
  uint8_t shown = kSteps;

  bool active(uint32_t now) const {
    return shown < kSteps && now - startedAt <= kMaximumMs;
  }

  Adjustment current(uint32_t now) const {
    if (!active(now))
      return {};
    const double t = double(shown) / kSteps;
    const double remaining = 1.0 - t * t * (3.0 - 2.0 * t);
    return {1.0 + (initial.scale - 1.0) * remaining,
            initial.angle * remaining};
  }

  void notePanelFlush() {
    if (shown < kSteps)
      ++shown;
  }
};

} // namespace map_handoff
