/**
 * @file mapDragPreview.hpp
 * @brief Pure drag-preview accumulation and deferred-settlement state.
 */

#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace map_drag_preview {

constexpr int16_t kDragStartThresholdPx = 14;
constexpr int16_t kSampleThresholdPx = 2;
constexpr uint32_t kSettlementDelayMs = 180;

struct CanvasExtent {
  uint16_t width;
  uint16_t height;
};

struct Offset {
  int32_t x = 0;
  int32_t y = 0;
};

// Limits on motion of the visible viewport in the axes of the front image.
// A default-constructed frame has no spare pixels.
struct FrontFrameDrag {
  double cosine = 1, sine = 0;
  double minX = 0, maxX = 0, minY = 0, maxY = 0;

  Offset lastInput{};

  // Track the finger independently so reversal at an edge responds to the
  // next sample, however far the preceding drag exceeded the image margin.
  Offset move(Offset input, Offset shown) {
    const Offset desired{shown.x + input.x - lastInput.x,
                         shown.y + input.y - lastInput.y};
    lastInput = input;
    return limit(desired);
  }

  bool contains(Offset offset) const {
    const double x = cosine * offset.x + sine * offset.y;
    const double y = -sine * offset.x + cosine * offset.y;
    return x >= minX && x <= maxX && y >= minY && y <= maxY;
  }

  Offset limit(Offset requested) const {
    if (contains(requested)) return requested;
    if (!contains({})) return {};
    const double x = std::clamp(cosine * requested.x + sine * requested.y, minX, maxX);
    const double y = std::clamp(-sine * requested.x + cosine * requested.y, minY, maxY);
    const double screenX = cosine * x - sine * y;
    const double screenY = sine * x + cosine * y;
    // LVGL translates by whole pixels. Rounding a point on a rotated edge
    // can step outside the image, so choose the nearest covered neighbor.
    const auto left = static_cast<int32_t>(std::floor(screenX));
    const auto top = static_cast<int32_t>(std::floor(screenY));
    Offset best{};
    double bestDistance = screenX * screenX + screenY * screenY;
    for (int32_t px = left; px <= left + 1; ++px) {
      for (int32_t py = top; py <= top + 1; ++py) {
        const double dx = px - screenX, dy = py - screenY;
        const double distance = dx * dx + dy * dy;
        if (distance < bestDistance && contains({px, py})) {
          best = {px, py};
          bestDistance = distance;
        }
      }
    }
    return best;
  }
};

inline FrontFrameDrag frontFrameCoverage(CanvasExtent image, CanvasExtent viewport,
                                        Offset imagePivot, double centerDx, double centerDy,
                                        double rotation, double scaleX, double scaleY,
                                        bool roundPanel) {
  if (!image.width || !image.height || !viewport.width || !viewport.height ||
      scaleX <= 0 || scaleY <= 0) return {};
  const double c = std::cos(rotation), s = std::sin(rotation);
  const double radius = std::max(viewport.width, viewport.height) * 0.5;
  const double halfX = roundPanel ? radius :
      (std::abs(c) * viewport.width + std::abs(s) * viewport.height) * 0.5;
  const double halfY = roundPanel ? radius :
      (std::abs(s) * viewport.width + std::abs(c) * viewport.height) * 0.5;
  const double cx = imagePivot.x * scaleX + c * centerDx + s * centerDy;
  const double cy = imagePivot.y * scaleY - s * centerDx + c * centerDy;
  return {c, s, halfX - cx, image.width * scaleX - halfX - cx,
                halfY - cy, image.height * scaleY - halfY - cy};
}

class Controller {
public:
  bool begin() {
    if (active_)
      return false;
    active_ = true;
    sessionBase_ = committed_;
    return true;
  }

  Offset preview(int16_t sessionDx, int16_t sessionDy) const {
    if (!active_)
      return committed_;
    return {sessionBase_.x + sessionDx, sessionBase_.y + sessionDy};
  }

  Offset commit(int16_t sessionDx, int16_t sessionDy, uint32_t nowMs) {
    if (!active_)
      return committed_;
    committed_ = preview(sessionDx, sessionDy);
    active_ = false;
    settlementPending_ = true;
    committedAtMs_ = nowMs;
    return committed_;
  }

  // Keep the accumulated controller state aligned with a bounded visual
  // presentation. This is used when the rolling raster window clamps a drag at
  // its prepared edge so a following drag can reverse immediately instead of
  // first paying back an invisible overshoot.
  void replaceCommittedOffset(Offset offset) {
    committed_ = offset;
    sessionBase_ = offset;
  }

  bool blocksRender(uint32_t nowMs,
                    uint32_t settlementDelayMs = kSettlementDelayMs) const {
    return active_ ||
           (settlementPending_ &&
            static_cast<uint32_t>(nowMs - committedAtMs_) <
                settlementDelayMs);
  }

  void reset() {
    active_ = false;
    settlementPending_ = false;
    sessionBase_ = {};
    committed_ = {};
    committedAtMs_ = 0;
  }

  bool active() const { return active_; }
  bool settlementPending() const { return settlementPending_; }
  Offset committedOffset() const { return committed_; }

private:
  bool active_ = false;
  bool settlementPending_ = false;
  Offset sessionBase_ = {};
  Offset committed_ = {};
  uint32_t committedAtMs_ = 0;
};

} // namespace map_drag_preview
