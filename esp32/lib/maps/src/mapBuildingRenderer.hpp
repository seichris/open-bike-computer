/**
 * @file mapBuildingRenderer.hpp
 * @brief Host-testable building surface composition for flat and bird's-eye maps.
 */

#pragma once

#include "mapBuildingBlock.hpp"
#include "map_projection.hpp"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <new>

namespace map_building_renderer {

constexpr uint8_t kBuildingFlagFlatBase = 1U << 1U;
constexpr size_t kMaximumExtrudedBuildingRecords = 1024;
constexpr size_t kMaximumExtrudedBuildingPoints = 24576;
constexpr size_t kMaximumRenderedBuildingRecords = 6144;
constexpr size_t kMaximumRenderedBuildingPoints = 49152;
constexpr size_t kMaximumRenderedBuildingPointsPerRecord = 1024;
constexpr uint8_t kMaximumBuildingExtrusionZoom = 4;
constexpr double kMinimumBuildingExtrusionAreaPixels = 6.0;
constexpr uint32_t kBuildingFailureRetryCooldownMs = 5U * 60U * 1000U;

struct RenderRegion {
  int32_t minX = 0;
  int32_t minY = 0;
  int32_t maxX = 0;
  int32_t maxY = 0;

  constexpr bool intersects(const RenderRegion &other) const {
    return minX <= other.maxX && maxX >= other.minX &&
           minY <= other.maxY && maxY >= other.minY;
  }
};

class FailureRetryCooldown {
public:
  constexpr void recordFailure(uint32_t nowMs, uint64_t contextSignature,
                               RenderRegion region) {
    failureStartedMs_ = nowMs;
    contextSignature_ = contextSignature;
    region_ = region;
    active_ = true;
  }

  constexpr bool shouldSuppress(uint32_t nowMs, uint64_t contextSignature,
                                RenderRegion region) {
    if (!active_)
      return false;
    if (contextSignature != contextSignature_ ||
        !region_.intersects(region) ||
        static_cast<uint32_t>(nowMs - failureStartedMs_) >=
            kBuildingFailureRetryCooldownMs) {
      clear();
      return false;
    }
    return true;
  }

  constexpr void clear() {
    active_ = false;
    failureStartedMs_ = 0;
    contextSignature_ = 0;
    region_ = {};
  }

private:
  uint32_t failureStartedMs_ = 0;
  uint64_t contextSignature_ = 0;
  RenderRegion region_;
  bool active_ = false;
};

struct NeverStop {
  constexpr bool operator()() const { return false; }
};

template <typename Work, typename OnAllocationFailure>
bool runAllocationSafe(Work work, OnAllocationFailure onAllocationFailure) {
  try {
    return work();
  } catch (const std::bad_alloc &) {
    onAllocationFailure();
    return false;
  }
}

constexpr bool eligibleExtrusionZoom(uint8_t zoom) {
  return zoom >= map_transform::kMinimumRuntimeZoom &&
         zoom <= kMaximumBuildingExtrusionZoom;
}


struct OrderKey {
  double depth = 0.0;
  int32_t blockX = 0;
  int32_t blockY = 0;
  // Record key within the block (map_building_pages::sourceKey): pages
  // follow the block's own records, which keep their plain index.
  uint32_t recordIndex = 0;
};

inline bool rendersBefore(const OrderKey &left, const OrderKey &right) {
  if (left.depth != right.depth)
    return left.depth > right.depth;
  if (left.blockY != right.blockY)
    return left.blockY < right.blockY;
  if (left.blockX != right.blockX)
    return left.blockX < right.blockX;
  return left.recordIndex < right.recordIndex;
}

constexpr bool usesExtrusion(bool requested, uint8_t buildingFlags) {
  return requested && (buildingFlags & kBuildingFlagFlatBase) == 0;
}

// Dense scenes are expected to contain more roofs than can be safely
// extruded in one frame. Reserve the bounded wall/roof workspace per eligible
// record so callers can keep the nearest buildings extruded while drawing
// overflow records as flat roofs. Flat-base outlines never consume the
// extrusion budget.
struct ExtrusionBudget {
  size_t records = 0;
  size_t points = 0;

  enum class Admission : uint8_t {
    Selected,
    IneligibleFlatBase,
    RecordLimit,
    PointLimit,
  };

  constexpr Admission reserve(uint8_t buildingFlags, size_t pointCount) {
    if (!usesExtrusion(true, buildingFlags))
      return Admission::IneligibleFlatBase;
    if (records >= kMaximumExtrudedBuildingRecords)
      return Admission::RecordLimit;
    if (pointCount > kMaximumExtrudedBuildingPoints - points)
      return Admission::PointLimit;
    ++records;
    points += pointCount;
    return Admission::Selected;
  }
};

struct ExtrusionSelection {
  size_t eligibleRecords = 0;
  size_t selectedRecords = 0;
  size_t selectedPoints = 0;
  size_t recordLimitOverflow = 0;
  size_t pointLimitOverflow = 0;

  constexpr size_t flatOverflow() const {
    return recordLimitOverflow + pointLimitOverflow;
  }

  constexpr bool usedFallback() const { return flatOverflow() != 0; }
};

// Candidates must already be in reverse painter order (nearest-to-farthest).
// The candidate contract is intentionally tiny so this exact production
// admission path stays host-testable: render, pointCount, extrude,
// buildingFlags(), and eligibleForExtrusion().
template <typename ReverseIterator, typename ShouldStop = NeverStop>
ExtrusionSelection selectNearestForExtrusion(ReverseIterator nearest,
                                             ReverseIterator farthest,
                                             ShouldStop shouldStop = {}) {
  ExtrusionBudget budget;
  ExtrusionSelection selection;
  for (auto item = nearest; item != farthest; ++item) {
    if (shouldStop())
      break;
    item->extrude = false;
    if (!item->render || !item->eligibleForExtrusion())
      continue;
    const auto admission =
        budget.reserve(item->buildingFlags(), item->pointCount);
    switch (admission) {
    case ExtrusionBudget::Admission::Selected:
      item->extrude = true;
      ++selection.eligibleRecords;
      break;
    case ExtrusionBudget::Admission::RecordLimit:
      ++selection.eligibleRecords;
      ++selection.recordLimitOverflow;
      break;
    case ExtrusionBudget::Admission::PointLimit:
      ++selection.eligibleRecords;
      ++selection.pointLimitOverflow;
      break;
    case ExtrusionBudget::Admission::IneligibleFlatBase:
      break;
    }
  }
  selection.selectedRecords = budget.records;
  selection.selectedPoints = budget.points;
  return selection;
}

struct RenderSelection {
  size_t selectedRecords = 0;
  size_t selectedPoints = 0;
  size_t pointLimitOverflow = 0;
};

// Keep a bounded heap whose root is the farthest retained candidate. A nearer
// candidate replaces that root, making the retained set independent of block
// cache/input traversal order while bounding sort workspace.
template <typename Container, typename RendersBefore>
bool retainNearestCandidate(
    Container &candidates, const typename Container::value_type &candidate,
    size_t maximumRecords, RendersBefore rendersBefore) {
  const auto nearerThan = [&](const auto &left, const auto &right) {
    return rendersBefore(right, left);
  };
  if (candidates.size() < maximumRecords) {
    candidates.push_back(candidate);
    std::push_heap(candidates.begin(), candidates.end(), nearerThan);
    return true;
  }
  if (candidates.empty() || !rendersBefore(candidates.front(), candidate))
    return false;
  std::pop_heap(candidates.begin(), candidates.end(), nearerThan);
  candidates.back() = candidate;
  std::push_heap(candidates.begin(), candidates.end(), nearerThan);
  return true;
}

// The record queue is already bounded and sorted far-to-near. Select its
// nearest records within the total source-point budget, then let the caller
// draw marked candidates in the unchanged far-to-near order.
template <typename ReverseIterator, typename ShouldStop = NeverStop>
RenderSelection selectNearestForRendering(ReverseIterator nearest,
                                          ReverseIterator farthest,
                                          ShouldStop shouldStop = {}) {
  RenderSelection selection;
  for (auto item = nearest; item != farthest; ++item) {
    if (shouldStop())
      break;
    item->render = false;
    if (item->pointCount >
        kMaximumRenderedBuildingPoints - selection.selectedPoints) {
      ++selection.pointLimitOverflow;
      continue;
    }
    item->render = true;
    ++selection.selectedRecords;
    selection.selectedPoints += item->pointCount;
  }
  return selection;
}

enum class Surface : uint8_t {
  WallLight,
  WallMiddle,
  WallDark,
  CourtyardCapture,
  Roof,
  Courtyard,
};

inline Surface wallSurfaceForEdge(double edgeX, double edgeY) {
  if (std::fabs(edgeX) <= std::fabs(edgeY))
    return Surface::WallMiddle;
  return edgeX > 0.0 ? Surface::WallLight : Surface::WallDark;
}

// Screen shades a wall by its slope on the screen, so it changes as the map
// turns. Map lights every wall from one side of the map, so a wall keeps its
// shade while the rider turns.
enum class WallLighting : uint8_t { Screen, Map };

// Light falls from the west-northwest, along (-2, 1) in map units (x east,
// y north). `solidSide` is wallFacingSign(): positive when the building lies
// to the left of the edge. Quarter-turn sectors around the light give the two
// visible walls of a square corner different shades. They are off the compass
// axes so that common street grids do not sit on a sector limit.
inline Surface wallSurfaceForMapEdge(int32_t edgeX, int32_t edgeY,
                                     int solidSide) {
  const int32_t alongLight = edgeY - 2 * edgeX;
  const int32_t towardLight = -2 * edgeY - edgeX;
  if (std::abs(towardLight) <= std::abs(alongLight))
    return Surface::WallMiddle;
  return (towardLight > 0) == (solidSide > 0) ? Surface::WallLight
                                              : Surface::WallDark;
}

// Older packs can carry either winding. Use ring orientation and the hole
// bit together so we consistently keep the wall facing the camera.
template <typename Ring>
inline int wallFacingSign(const Ring &ring) {
  int64_t area = 0;
  for (size_t i = 0; i < ring.points.size(); ++i) {
    const auto &a = ring.points[i];
    const auto &b = ring.points[(i + 1) % ring.points.size()];
    area += static_cast<int64_t>(a.x) * b.y - static_cast<int64_t>(b.x) * a.y;
  }
  if (area == 0)
    return 0;
  return (area > 0) != ring.hole ? 1 : -1;
}

struct ScreenPoint {
  int32_t x = 0;
  int32_t y = 0;
};

template <typename Building, typename GroundPoints, typename ClippedPoints,
          typename ShouldStop = NeverStop>
double projectedFootprintAreaPixels(
    const Building &building, int32_t blockOffsetX,
    int32_t blockOffsetY, const map_projection::Projection &projection,
    GroundPoints &ground, ClippedPoints &clipped,
    ShouldStop shouldStop = {}) {
  double area = 0.0;
  for (const auto &ring : building.rings) {
    if (shouldStop())
      return 0.0;
    ground.clear();
    ground.reserve(ring.points.size());
    for (size_t index = 0; index < ring.points.size(); ++index) {
      if ((index & 0x1FU) == 0 && shouldStop())
        return 0.0;
      const auto &point = ring.points[index];
      ground.push_back(projection.groundForWorld(
          {static_cast<double>(blockOffsetX + point.x),
           static_cast<double>(blockOffsetY + point.y)}));
    }
    const auto *footprint = &ground;
    if (projection.isBirdsEye()) {
      map_projection::clipPolygonToNearPlane(projection, ground, clipped);
      footprint = &clipped;
    }
    if (footprint->size() < 3)
      continue;

    auto previous = projection.projectGround(footprint->back());
    if (!previous.valid)
      continue;
    double twiceSignedArea = 0.0;
    bool valid = true;
    for (size_t index = 0; index < footprint->size(); ++index) {
      if ((index & 0x1FU) == 0 && shouldStop())
        return 0.0;
      const auto &point = (*footprint)[index];
      const auto projected = projection.projectGround(point);
      if (!projected.valid) {
        valid = false;
        break;
      }
      twiceSignedArea +=
          previous.x * projected.y - projected.x * previous.y;
      previous = projected;
    }
    if (!valid)
      continue;
    const double ringArea = std::fabs(twiceSignedArea) * 0.5;
    area += ring.hole ? -ringArea : ringArea;
  }
  return std::max(0.0, area);
}

struct SurfaceStats {
  size_t wallCandidates = 0;
  size_t generatedWallFaces = 0;
  size_t suppressedWallFaces = 0;
};

struct SurfaceWorkspace {
  struct Vertex {
    double x;
    double baseY;
    double topY;
    bool valid;
  };

  MapBuildingVector<ScreenPoint> screenRing;
  MapBuildingVector<map_projection::GroundPoint> ground;
  MapBuildingVector<map_projection::GroundPoint> clipped;

  MapBuildingVector<Vertex> vertices;
};

// Restore the pixels under a projected courtyard after the outer roof has
// been filled. The snapshot is captured after wall drawing but before roofs,
// so land use, roads, farther buildings, and courtyard walls remain visible
// through the opening instead of being replaced by a fixed background color.
template <typename Points, typename Nodes, typename ShouldInterrupt>
bool restoreCourtyardUnderlay(const Points &points, uint16_t *canvas,
                              int32_t width, int32_t height,
                              size_t stridePixels, const uint16_t *underlay,
                              size_t underlayPixels, Nodes &nodes,
                              ShouldInterrupt &&shouldInterrupt) {
  if (points.size() < 3)
    return true;
  if (canvas == nullptr || underlay == nullptr || width <= 0 || height <= 0 ||
      stridePixels < static_cast<size_t>(width) ||
      underlayPixels < stridePixels * static_cast<size_t>(height) ||
      nodes.size() < points.size()) {
    return false;
  }

  int32_t minY = points.front().y;
  int32_t maxY = points.front().y;
  for (const auto &point : points) {
    minY = std::min<int32_t>(minY, point.y);
    maxY = std::max<int32_t>(maxY, point.y);
  }
  minY = std::max<int32_t>(0, minY);
  maxY = std::min<int32_t>(height - 1, maxY);
  if (minY > maxY)
    return true;

  for (int32_t y = minY; y <= maxY; ++y) {
    if ((y & 0x0F) == 0 && shouldInterrupt())
      return false;
    size_t count = 0;
    for (size_t index = 0; index < points.size(); ++index) {
      const auto &start = points[index];
      const auto &end = points[(index + 1U) % points.size()];
      if ((start.y < y && end.y >= y) ||
          (start.y >= y && end.y < y)) {
        nodes[count++] = static_cast<int32_t>(
            start.x + static_cast<double>(y - start.y) /
                          static_cast<double>(end.y - start.y) *
                          static_cast<double>(end.x - start.x));
      }
    }
    std::sort(nodes.begin(), nodes.begin() + count);
    for (size_t index = 0; index + 1U < count; index += 2U) {
      const int32_t startX = std::max<int32_t>(0, nodes[index]);
      const int32_t endX = std::min<int32_t>(width, nodes[index + 1U]);
      if (startX >= endX)
        continue;
      const size_t offset = static_cast<size_t>(y) * stridePixels + startX;
      std::memcpy(canvas + offset, underlay + offset,
                  static_cast<size_t>(endX - startX) * sizeof(uint16_t));
    }
  }
  return true;
}

// Emits walls first, then roof/courtyard rings. The callback returns false to
// interrupt rendering, matching the firmware polygon-fill contract.
template <typename Building, typename DrawSurface, typename ShouldStop = NeverStop>
bool renderSurfaces(const Building &building,
                    int32_t blockOffsetX, int32_t blockOffsetY,
                    double blockMercatorScale,
                    const map_projection::Projection &projection,
                    bool extrusionRequested, DrawSurface &&drawSurface,
                    SurfaceStats *stats = nullptr,
                    ShouldStop shouldStop = {},
                    SurfaceWorkspace *workspace = nullptr,
                    WallLighting lighting = WallLighting::Screen) {
  const bool extrude = usesExtrusion(extrusionRequested, building.flags);
  const double minimumHeight =
      extrude ? building.minimumHeightDm / 10.0 : 0.0;
  const double height = extrude ? building.heightDm / 10.0 : 0.0;
  SurfaceWorkspace localWorkspace;
  // Do not pin a dense outlier's temporary rings for the rest of the pass.
  // Drop retained storage first to avoid stacking it on top of that peak.
  constexpr size_t kRetainedRingPoints = 128;
  bool reuse = workspace != nullptr;
  if (reuse) {
    for (const auto &ring : building.rings) {
      if (ring.points.size() <= kRetainedRingPoints) continue;
      decltype(workspace->screenRing){}.swap(workspace->screenRing);
      decltype(workspace->ground){}.swap(workspace->ground);
      decltype(workspace->clipped){}.swap(workspace->clipped);
      reuse = false;
      break;
    }
  }
  auto &scratch = reuse ? *workspace : localWorkspace;
  auto &screenRing = scratch.screenRing;
  auto &ground = scratch.ground;
  auto &clipped = scratch.clipped;
  auto &vertices = (workspace != nullptr ? *workspace : localWorkspace).vertices;
  vertices.clear();
  const auto groundForPoint = [&](const auto &point) {
    return projection.groundForWorld(
        {static_cast<double>(blockOffsetX + point.x),
         static_cast<double>(blockOffsetY + point.y)});
  };
  const auto projectVertex = [&](map_projection::GroundPoint point) {
    const auto projected = projection.projectGround(point);
    const auto base = projection.elevateProjectedPoint(
        projected, minimumHeight, blockMercatorScale);
    const auto top = projection.elevateProjectedPoint(
        projected, height, blockMercatorScale);
    return SurfaceWorkspace::Vertex{projected.x, base.y, top.y, projected.valid};
  };

  if (extrude) {
    size_t vertexCount = 0;
    for (const auto &ring : building.rings) {
      if (shouldStop())
        return false;
      vertexCount += ring.points.size();
    }
    if (vertexCount <= kMaximumRenderedBuildingPointsPerRecord) {
      try {
        vertices.reserve(vertexCount);
      } catch (const std::bad_alloc &) {
        // Recompute the vertices if the optional scratch buffer cannot grow.
      }
      if (vertices.capacity() >= vertexCount) {
        for (const auto &ring : building.rings) {
          for (size_t index = 0; index < ring.points.size(); ++index) {
            if ((index & 0x1FU) == 0 && shouldStop())
              return false;
            vertices.push_back(projectVertex(groundForPoint(ring.points[index])));
          }
        }
      }
    }

    size_t ringStart = 0;
    for (const auto &ring : building.rings) {
      const int facing = projection.isBirdsEye() ? wallFacingSign(ring) : 0;
      for (size_t index = 0; index < ring.points.size(); ++index) {
        if ((index & 0x1FU) == 0 && shouldStop())
          return false;
        if (stats != nullptr)
          ++stats->wallCandidates;
        if (index >= ring.walls.size() || ring.walls[index] == 0) {
          if (stats != nullptr)
            ++stats->suppressedWallFaces;
          continue;
        }
        const size_t next = (index + 1U) % ring.points.size();
        SurfaceWorkspace::Vertex start{}, end{};
        if (!vertices.empty()) {
          start = vertices[ringStart + index];
          end = vertices[ringStart + next];
        }
        if (!start.valid || !end.valid) {
          auto startGround = groundForPoint(ring.points[index]);
          auto endGround = groundForPoint(ring.points[next]);
          if (projection.clipSegmentToNearPlane(startGround, endGround)) {
            start = projectVertex(startGround);
            end = projectVertex(endGround);
          }
        }
        if (!start.valid || !end.valid) {
          if (stats != nullptr)
            ++stats->suppressedWallFaces;
          continue;
        }
        // Height changes screen Y only. The X span of the clipped base
        // gives the projected wall winding without rasterizing the quad.
        const double horizontalSpan = end.x - start.x;
        if (facing != 0 && horizontalSpan * facing <= 0.0) {
          if (stats != nullptr)
            ++stats->suppressedWallFaces;
          continue;
        }
        screenRing = {
            {map_transform::quantizePixel(start.x),
             map_transform::quantizePixel(start.baseY)},
            {map_transform::quantizePixel(end.x),
             map_transform::quantizePixel(end.baseY)},
            {map_transform::quantizePixel(end.x),
             map_transform::quantizePixel(end.topY)},
            {map_transform::quantizePixel(start.x),
             map_transform::quantizePixel(start.topY)},
        };
        Surface surface;
        if (lighting == WallLighting::Map) {
          // Ring points are already in map units, so this needs no
          // projection. A ring without a winding shows its near side.
          const auto from = ring.points[index];
          const auto to = ring.points[next];
          surface = wallSurfaceForMapEdge(
              int32_t(to.x) - from.x, int32_t(to.y) - from.y,
              facing != 0 ? facing : (horizontalSpan < 0.0 ? -1 : 1));
        } else {
          const int shadeDirection = facing < 0 ? -1 : 1;
          surface = wallSurfaceForEdge(
              shadeDirection * horizontalSpan,
              shadeDirection * (end.baseY - start.baseY));
        }
        if (!drawSurface(surface, screenRing))
          return false;
        if (stats != nullptr)
          ++stats->generatedWallFaces;
      }
      ringStart += ring.points.size();
    }
  }

  const auto emitRoofRing = [&](const auto &ring, size_t ringStart,
                                Surface surface) {
    screenRing.clear();
    if (!vertices.empty()) {
      const auto first = vertices.begin() + ringStart;
      const auto last = first + ring.points.size();
      if (std::all_of(first, last, [](const auto &point) { return point.valid; })) {
        for (auto point = first; point != last; ++point) {
          if (((point - first) & 0x1F) == 0 && shouldStop())
            return false;
          screenRing.push_back({map_transform::quantizePixel(point->x),
                                map_transform::quantizePixel(point->topY)});
        }
        return drawSurface(surface, screenRing);
      }
    }

    // Only the original vertices are cached. A ring crossing the near plane
    // still uses polygon clipping to emit the same intersection vertices.
    ground.clear();
    ground.reserve(ring.points.size());
    for (size_t index = 0; index < ring.points.size(); ++index) {
      if ((index & 0x1FU) == 0 && shouldStop())
        return false;
      ground.push_back(groundForPoint(ring.points[index]));
    }
    const auto *roof = &ground;
    if (projection.isBirdsEye()) {
      map_projection::clipPolygonToNearPlane(projection, ground, clipped);
      roof = &clipped;
    }
    for (const auto &point : *roof) {
      const auto projected = projection.projectElevatedGround(
          point, height, blockMercatorScale);
      if (projected.valid)
        screenRing.push_back({map_transform::quantizePixel(projected.x),
                              map_transform::quantizePixel(projected.y)});
    }
    return drawSurface(surface, screenRing);
  };
  // Let the compositor preserve real underlay pixels before the outer roof is
  // drawn. Restore the holes after painting the outer roof.
  size_t ringStart = 0;
  for (const auto &ring : building.rings) {
    if (shouldStop())
      return false;
    if (ring.hole && !emitRoofRing(ring, ringStart, Surface::CourtyardCapture))
      return false;
    ringStart += ring.points.size();
  }
  ringStart = 0;
  for (const auto &ring : building.rings) {
    if (shouldStop())
      return false;
    if (!emitRoofRing(ring, ringStart,
                      ring.hole ? Surface::Courtyard : Surface::Roof))
      return false;
    ringStart += ring.points.size();
  }
  return true;
}

} // namespace map_building_renderer
