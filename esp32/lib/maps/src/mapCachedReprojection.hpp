#pragma once

#include "map_projection.hpp"
#include <cstddef>
#include <cstring>

namespace map_cached_reprojection {

struct Row {
  double left = 0;
  double right = 0;
  double y = 0;
  bool valid = false;
};

// Both cameras have the same bearing and optics. A ground row in the current
// view therefore maps to one old row, with a constant horizontal step.
inline Row sourceRow(const map_projection::Projection &source,
                     const map_projection::Projection &current,
                     map_projection::GroundPoint motion, int y) {
  auto ground = current.groundForScreen(0, y);
  const auto farEdge = current.groundForScreen(
      current.config().viewportWidth - 1, y);
  ground.forward += motion.forward;
  ground.lateral += motion.lateral;
  const auto left = source.projectGround(ground);
  ground.lateral = farEdge.lateral + motion.lateral;
  const auto right = source.projectGround(ground);
  return {left.x, right.x, left.y, left.valid && right.valid};
}

// Fill the existing RGB565 scratch surface. Nearest-neighbor sampling avoids
// filtering and keeps all baked route, label, and building pixels together.
inline bool draw(const map_projection::Projection &source,
                 const map_projection::Projection &current,
                 const uint16_t *raster, std::size_t sourceStride,
                 uint16_t *output, std::size_t outputStride, int safety) {
  const int width = current.config().viewportWidth;
  if (width < 2 || !current.config().viewportHeight)
    return false;
  safety = std::max(safety, 1);
  const auto motion = source.groundForWorld(current.config().worldOrigin);
  constexpr int32_t unit = 1 << 16;
  for (int y = 0; y < current.config().viewportHeight; ++y) {
    const auto row = sourceRow(source, current, motion, y);
    if (!row.valid || row.left < safety ||
        row.right >= source.config().viewportWidth - safety ||
        row.y < safety || row.y >= source.config().viewportHeight - safety)
      return false;
    const uint16_t *input = raster + std::lround(row.y) * sourceStride;
    uint16_t *destination = output + y * outputStride;
    int32_t x = std::lround(row.left * unit) + unit / 2;
    const int32_t step = std::lround((row.right - row.left) * unit / (width - 1));
    const int32_t drift = step - unit;
    // The two cameras are close, so most adjacent samples are adjacent
    // source pixels. Bulk-copy each run up to the next repeat or skip.
    for (int remaining = width; remaining > 0;) {
      const int32_t fraction = x & (unit - 1);
      int32_t run = remaining;
      if (drift > 0)
        run = std::min(run, (unit - fraction - 1) / drift + 1);
      else if (drift < 0)
        run = std::min(run, fraction / -drift + 1);
      std::memcpy(destination, input + (x >> 16), run * sizeof(uint16_t));
      x += run * step;
      destination += run;
      remaining -= run;
    }
  }
  return true;
}

} // namespace map_cached_reprojection
