/**
 * @file map_projection.hpp
 * @brief Shared, host-testable flat and bird's-eye map projection.
 */

#pragma once

#include "mapTransform.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

namespace map_projection {

enum class Mode : uint8_t { Flat = 0, BirdsEye = 1, Horizontal = 2, Parallel = 3 };

// Sine and cosine of the fixed downward viewing angle.
constexpr double kParallelGroundScale = 0.8;
constexpr double kParallelHeightScale = 0.6;

constexpr double kHorizontalSceneRadius = 1728.0;
// The terrain mesh draws only cells whose four corners lie in the scene
// square, so the drawn ground is certain to cover the square shrunk by one
// FME1 cell (map_terrain::STEP). Overlays on that ground stay inside it.
constexpr double kHorizontalOverlayInset = 128.0;

enum class BirdsEyePerspective : uint8_t {
  Gentle = 0,
  Standard = 1,
  Strong = 2,
  VeryStrong = 3,
  Maximum = 4,
  // Internal terrain camera. Screen profiles still store values 0 through 4.
  Horizontal = 5,
};

inline constexpr BirdsEyePerspective birdsEyePerspectiveForValue(uint8_t value) {
  switch (value) {
  case static_cast<uint8_t>(BirdsEyePerspective::Gentle):
    return BirdsEyePerspective::Gentle;
  case static_cast<uint8_t>(BirdsEyePerspective::Strong):
    return BirdsEyePerspective::Strong;
  case static_cast<uint8_t>(BirdsEyePerspective::VeryStrong):
    return BirdsEyePerspective::VeryStrong;
  case static_cast<uint8_t>(BirdsEyePerspective::Maximum):
    return BirdsEyePerspective::Maximum;
  default:
    return BirdsEyePerspective::Standard;
  }
}

// 3D Terrain always renders with the horizontal camera, on Map and Map +
// Navigation alike. The saved bird's-eye perspective (0 through 4) is kept
// unchanged and applies again once 3D Terrain is turned off.
constexpr uint8_t perspectiveForScreen(bool terrainHeight,
                                       uint8_t savedPerspective) {
  return terrainHeight ? static_cast<uint8_t>(BirdsEyePerspective::Horizontal)
                       : savedPerspective;
}

constexpr Mode modeForScreen(bool birdsEye, bool fixedAngleGuidance,
                             uint8_t perspective) {
  if (!birdsEye)
    return Mode::Flat;
  if (perspective == static_cast<uint8_t>(BirdsEyePerspective::Horizontal))
    return Mode::Horizontal;
  if (fixedAngleGuidance &&
      birdsEyePerspectiveForValue(perspective) == BirdsEyePerspective::Standard)
    return Mode::Parallel;
  return Mode::BirdsEye;
}

inline double birdsEyeTopEdgeScale(BirdsEyePerspective perspective) {
  switch (perspective) {
  case BirdsEyePerspective::Gentle:
    return 0.75;
  case BirdsEyePerspective::Strong:
    return 0.48;
  case BirdsEyePerspective::VeryStrong:
    return 0.36;
  case BirdsEyePerspective::Maximum:
    return 0.24;
  case BirdsEyePerspective::Horizontal:
  case BirdsEyePerspective::Standard:
  default:
    return 0.60;
  }
}

struct Config {
  uint16_t viewportWidth = 0;
  uint16_t viewportHeight = 0;
  map_transform::WorldPoint worldOrigin{};
  uint8_t zoom = map_transform::kMinimumRuntimeZoom;
  double rotationRad = 0.0;
  double anchorX = 0.0;
  double anchorY = 0.0;
  map_transform::PixelOffset rasterCellOffset{};
  Mode mode = Mode::Flat;
  double topEdgeScale =
      birdsEyeTopEdgeScale(BirdsEyePerspective::Standard);
  double maximumDepthScale = 1.35;
  double nearPlaneMarginPixels = 8.0;
  // Keep the inverse-projected viewport narrower than one 4096-coordinate map
  // block per axis so the existing four-block cache remains sufficient.
  double maximumWorldSpan = 4095.0;
  double worldBoundsMarginPixels = 4.0;
  double horizontalHorizonY = 0.0;
};

struct GroundPoint {
  double lateral = 0.0;
  double forward = 0.0;
};

struct ProjectedPoint {
  double x = 0.0;
  double y = 0.0;
  double depthScale = 1.0;
  bool valid = false;
};

inline double birdsEyeAnchorY(uint16_t viewportHeight) {
  return std::floor((static_cast<double>(viewportHeight) * 56.0) / 100.0);
}

inline double mercatorScaleForLatitude(double latitudeDegrees) {
  constexpr double kMaximumWebMercatorLatitude = 85.05112878;
  constexpr double kDegreesToRadians =
      3.14159265358979323846 / 180.0;
  const double latitude = std::max(
      -kMaximumWebMercatorLatitude,
      std::min(kMaximumWebMercatorLatitude, latitudeDegrees));
  return 1.0 / std::cos(latitude * kDegreesToRadians);
}

class Projection {
public:
  Projection() : Projection(Config{}) {}
  explicit Projection(const Config &config)
      : config_(config),
        worldToScreenScale_(
            map_transform::worldToScreenScale(config.zoom)),
        screenToWorldScale_(
            map_transform::screenToWorldScale(config.zoom)),
        rotationCosine_(std::cos(config.rotationRad)),
        rotationSine_(std::sin(config.rotationRad)) {
    if (isParallel()) {
      // A whole-pixel displacement at a fixed bearing keeps independently
      // drawn rasters on the same pixel grid when the camera advances.
      const auto origin = config_.worldOrigin;
      const double x = (origin.x * rotationCosine_ + origin.y * rotationSine_) *
                       worldToScreenScale_;
      const double y = (origin.x * rotationSine_ - origin.y * rotationCosine_) *
                       worldToScreenScale_ * kParallelGroundScale;
      const double dx = std::floor(x + 0.5) - x;
      const double dy = (std::floor(y + 0.5) - y) / kParallelGroundScale;
      config_.worldOrigin.x += (dx * rotationCosine_ + dy * rotationSine_) *
                               screenToWorldScale_;
      config_.worldOrigin.y += (dx * rotationSine_ - dy * rotationCosine_) *
                               screenToWorldScale_;
      nearPlaneForward_ = inverseForward(config_.viewportHeight +
                                         config_.nearPlaneMarginPixels);
      return;
    }
    const auto applyTopScale = [this](double topScale) {
      config_.topEdgeScale = topScale;
      focalDistance_ = config_.anchorY / (1.0 - topScale);
      if (!(focalDistance_ > config_.anchorY)) {
        focalDistance_ = std::max(1.0, config_.viewportHeight * 1.4);
      }
    };
    const double requestedTopScale =
        std::max(0.05, std::min(0.95, config_.topEdgeScale));
    applyTopScale(requestedTopScale);
    if (isHorizontal()) {
      focalDistance_ = std::max(1.0, config_.anchorY - config_.horizontalHorizonY);
    } else if (isBirdsEye() && config_.maximumWorldSpan > 0.0) {
      const auto worldSpanFits = [this]() {
        const auto bounds = worldBounds(config_.worldBoundsMarginPixels);
        return bounds.max.x - bounds.min.x <= config_.maximumWorldSpan &&
               bounds.max.y - bounds.min.y <= config_.maximumWorldSpan;
      };
      if (!worldSpanFits()) {
        double unsafeTopScale = requestedTopScale;
        double safeTopScale = 0.95;
        applyTopScale(safeTopScale);
        for (uint8_t iteration = 0; iteration < 32; ++iteration) {
          const double candidate = (unsafeTopScale + safeTopScale) / 2.0;
          applyTopScale(candidate);
          if (worldSpanFits())
            safeTopScale = candidate;
          else
            unsafeTopScale = candidate;
        }
        applyTopScale(safeTopScale);
      }
    }
    nearPlaneForward_ =
        inverseForward(config_.viewportHeight + config_.nearPlaneMarginPixels);
    if (isHorizontal())
      nearPlaneForward_ = std::max(nearPlaneForward_, 1.0 - focalDistance_);
  }

  const Config &config() const { return config_; }

  // Rebase a centered crop without rebuilding the optics or near plane.
  // The same world point moves by the crop inset in raster coordinates.
  Projection insetRaster(uint16_t pixels) const {
    if (pixels * 2U >= config_.viewportWidth || pixels * 2U >= config_.viewportHeight)
      return *this;
    Projection cropped = *this;
    cropped.config_.viewportWidth -= pixels * 2U;
    cropped.config_.viewportHeight -= pixels * 2U;
    cropped.config_.anchorX -= pixels;
    cropped.config_.anchorY -= pixels;
    cropped.config_.horizontalHorizonY -= pixels;
    return cropped;
  }

  Mode mode() const { return config_.mode; }
  bool isBirdsEye() const { return config_.mode != Mode::Flat; }
  bool isHorizontal() const { return config_.mode == Mode::Horizontal; }
  bool isParallel() const { return config_.mode == Mode::Parallel; }
  double anchorX() const { return config_.anchorX; }
  double anchorY() const { return config_.anchorY; }
  double nearPlaneForward() const { return nearPlaneForward_; }

  GroundPoint groundForWorld(map_transform::WorldPoint world) const {
    // Zoom and rotation are immutable for a render request. Applying their
    // cached coefficients here avoids two software trigonometric calls for
    // every polygon, road, label, and building point in a frame.
    const double unrotatedX =
        (world.x - config_.worldOrigin.x) * worldToScreenScale_;
    const double unrotatedY =
        -(world.y - config_.worldOrigin.y) * worldToScreenScale_;
    const double rotatedX =
        unrotatedX * rotationCosine_ - unrotatedY * rotationSine_;
    const double rotatedY =
        unrotatedX * rotationSine_ + unrotatedY * rotationCosine_;
    return {rotatedX - config_.rasterCellOffset.x,
            -rotatedY + config_.rasterCellOffset.y};
  }

  map_transform::WorldPoint worldForGround(GroundPoint ground) const {
    const double screenX = ground.lateral + config_.rasterCellOffset.x;
    const double screenY = -ground.forward + config_.rasterCellOffset.y;
    const double unrotatedX =
        screenX * rotationCosine_ + screenY * rotationSine_;
    const double unrotatedY =
        -screenX * rotationSine_ + screenY * rotationCosine_;
    return {config_.worldOrigin.x + unrotatedX * screenToWorldScale_,
            config_.worldOrigin.y - unrotatedY * screenToWorldScale_};
  }

  ProjectedPoint projectGround(GroundPoint ground) const {
    if (!isBirdsEye()) {
      return {config_.anchorX + ground.lateral,
              config_.anchorY - ground.forward, 1.0, true};
    }
    if (ground.forward < nearPlaneForward_) {
      return {};
    }
    if (isParallel()) {
      return {config_.anchorX + ground.lateral,
              config_.anchorY - ground.forward * kParallelGroundScale, 1.0, true};
    }
    const double denominator = focalDistance_ + ground.forward;
    if (!(denominator > 0.0)) {
      return {};
    }
    const double depthScale = std::min(
        effectiveMaximumDepthScale(), focalDistance_ / denominator);
    return {config_.anchorX + ground.lateral * depthScale,
            config_.anchorY - ground.forward * depthScale, depthScale, true};
  }

  ProjectedPoint projectElevatedGround(
      GroundPoint ground, double physicalHeightMeters,
      double blockMercatorScale = 1.0) const {
    return elevateProjectedPoint(projectGround(ground), physicalHeightMeters,
                                 blockMercatorScale);
  }

  ProjectedPoint elevateProjectedPoint(ProjectedPoint projected,
                                       double physicalHeightMeters,
                                       double blockMercatorScale) const {
    if (!projected.valid || !(physicalHeightMeters > 0.0))
      return projected;
    const double correctedHeight =
        physicalHeightMeters * std::max(1.0, blockMercatorScale);
    projected.y -= correctedHeight * worldToScreenScale_ *
                   (isParallel() ? kParallelHeightScale : projected.depthScale);
    return projected;
  }

  ProjectedPoint projectWorld(map_transform::WorldPoint world) const {
    return projectGround(groundForWorld(world));
  }

  GroundPoint groundForScreen(double screenX, double screenY) const {
    if (!isBirdsEye()) {
      return {screenX - config_.anchorX, config_.anchorY - screenY};
    }
    double screenForward = config_.anchorY - screenY;
    if (isParallel())
      return {screenX - config_.anchorX, screenForward / kParallelGroundScale};
    if (isHorizontal()) {
      const double far = kHorizontalSceneRadius * worldToScreenScale_;
      screenForward = std::min(
          screenForward, far * focalDistance_ / (focalDistance_ + far));
    }
    const double maximumDepthScale = effectiveMaximumDepthScale();
    const double cappedScreenForward =
        focalDistance_ * (1.0 - maximumDepthScale);
    if (screenForward < cappedScreenForward) {
      return {(screenX - config_.anchorX) / maximumDepthScale,
              screenForward / maximumDepthScale};
    }
    const double denominator = focalDistance_ - screenForward;
    if (!(denominator > 0.0)) {
      return {0.0, nearPlaneForward_};
    }
    const double forward = screenForward * focalDistance_ / denominator;
    const double depthScale = focalDistance_ / (focalDistance_ + forward);
    return {(screenX - config_.anchorX) / depthScale, forward};
  }

  bool clipSegmentToNearPlane(GroundPoint &start, GroundPoint &end) const {
    if (!isBirdsEye())
      return true;
    const bool startInside = start.forward >= nearPlaneForward_;
    const bool endInside = end.forward >= nearPlaneForward_;
    if (!startInside && !endInside)
      return false;
    if (startInside && endInside)
      return true;
    const double delta = end.forward - start.forward;
    if (std::fabs(delta) < 1e-12)
      return false;
    const double t = (nearPlaneForward_ - start.forward) / delta;
    const GroundPoint intersection = {
        start.lateral + (end.lateral - start.lateral) * t,
        nearPlaneForward_};
    if (!startInside)
      start = intersection;
    else
      end = intersection;
    return true;
  }

  // The horizontal camera draws ground only inside the scene square around
  // the frame origin (worldBounds()). `inset` shrinks that square, so overlays
  // can stay on ground the terrain mesh is certain to cover. Other modes draw
  // the whole viewport and accept every point.
  bool sceneContains(map_transform::WorldPoint world, double inset = 0.0) const {
    if (!isHorizontal())
      return true;
    const double radius = kHorizontalSceneRadius - inset;
    return std::fabs(world.x - config_.worldOrigin.x) <= radius &&
           std::fabs(world.y - config_.worldOrigin.y) <= radius;
  }

  // Liang-Barsky clip of a world segment to the same (inset) scene square.
  // Returns false when no part of the segment lies inside it.
  bool clipWorldSegmentToScene(map_transform::WorldPoint &start,
                               map_transform::WorldPoint &end,
                               double inset = 0.0) const {
    if (!isHorizontal())
      return true;
    const double radius = kHorizontalSceneRadius - inset;
    if (!(radius > 0.0))
      return false;
    const double dx = end.x - start.x;
    const double dy = end.y - start.y;
    const double offsetX = start.x - config_.worldOrigin.x;
    const double offsetY = start.y - config_.worldOrigin.y;
    double enter = 0.0;
    double leave = 1.0;
    const auto clip = [&](double direction, double distance) {
      if (direction == 0.0)
        return distance >= 0.0;
      const double t = distance / direction;
      if (direction < 0.0) {
        if (t > leave)
          return false;
        enter = std::max(enter, t);
      } else {
        if (t < enter)
          return false;
        leave = std::min(leave, t);
      }
      return true;
    };
    if (!clip(-dx, offsetX + radius) || !clip(dx, radius - offsetX) ||
        !clip(-dy, offsetY + radius) || !clip(dy, radius - offsetY))
      return false;
    const map_transform::WorldPoint original = start;
    if (leave < 1.0)
      end = {original.x + dx * leave, original.y + dy * leave};
    if (enter > 0.0)
      start = {original.x + dx * enter, original.y + dy * enter};
    return true;
  }

  map_transform::WorldBounds worldBounds(double strokeMarginPixels = 0.0) const {
    // Looking parallel to the ground makes the horizon's inverse projection
    // unbounded. Limit the scene to less than one block width per axis.
    if (isHorizontal()) {
      const auto origin = config_.worldOrigin;
      const double radius = kHorizontalSceneRadius;
      return {{origin.x - radius, origin.y - radius},
              {origin.x + radius, origin.y + radius}};
    }
    const double minX = -strokeMarginPixels;
    const double maxX = config_.viewportWidth + strokeMarginPixels;
    const double minY = -strokeMarginPixels;
    const double maxY = config_.viewportHeight + strokeMarginPixels;
    map_transform::WorldBounds bounds{};
    bool first = true;
    for (const double x : {minX, maxX}) {
      for (const double y : {minY, maxY}) {
        const map_transform::WorldPoint world =
            worldForGround(groundForScreen(x, y));
        if (first) {
          bounds.min = world;
          bounds.max = world;
          first = false;
        } else {
          bounds.min.x = std::min(bounds.min.x, world.x);
          bounds.min.y = std::min(bounds.min.y, world.y);
          bounds.max.x = std::max(bounds.max.x, world.x);
          bounds.max.y = std::max(bounds.max.y, world.y);
        }
      }
    }
    return bounds;
  }

  uint8_t scaledLineWidth(uint8_t baseWidth, double depthScale,
                          uint8_t maximumWidth) const {
    const double effectiveScale = isBirdsEye() ? depthScale : 1.0;
    const int32_t scaled = static_cast<int32_t>(
        std::floor(static_cast<double>(baseWidth) * effectiveScale + 0.5));
    return static_cast<uint8_t>(
        std::max<int32_t>(1, std::min<int32_t>(maximumWidth, scaled)));
  }

private:
  double effectiveMaximumDepthScale() const {
    return std::max(1.0, config_.maximumDepthScale);
  }

  double inverseForward(double screenY) const {
    const double screenForward = config_.anchorY - screenY;
    if (isParallel())
      return screenForward / kParallelGroundScale;
    const double maximumDepthScale = effectiveMaximumDepthScale();
    const double cappedScreenForward =
        focalDistance_ * (1.0 - maximumDepthScale);
    if (screenForward < cappedScreenForward)
      return screenForward / maximumDepthScale;
    const double denominator = focalDistance_ - screenForward;
    return denominator > 0.0
               ? screenForward * focalDistance_ / denominator
               : -focalDistance_;
  }

  Config config_{};
  double worldToScreenScale_ =
      map_transform::worldToScreenScale(config_.zoom);
  double screenToWorldScale_ =
      map_transform::screenToWorldScale(config_.zoom);
  double rotationCosine_ = 1.0;
  double rotationSine_ = 0.0;
  double focalDistance_ = 1.0;
  double nearPlaneForward_ = -1.0;
};

template <typename InputContainer, typename OutputContainer>
inline void clipPolygonToNearPlane(const Projection &projection,
                                   const InputContainer &input,
                                   OutputContainer &output) {
  output.clear();
  if (input.empty())
    return;
  if (!projection.isBirdsEye()) {
    output = input;
    return;
  }
  const double nearPlane = projection.nearPlaneForward();
  GroundPoint previous = input.back();
  bool previousInside = previous.forward >= nearPlane;
  for (const auto &current : input) {
    const bool currentInside = current.forward >= nearPlane;
    if (currentInside != previousInside) {
      const double delta = current.forward - previous.forward;
      if (std::fabs(delta) > 1e-12) {
        const double t = (nearPlane - previous.forward) / delta;
        output.push_back({
            previous.lateral + (current.lateral - previous.lateral) * t,
            nearPlane});
      }
    }
    if (currentInside)
      output.push_back(current);
    previous = current;
    previousInside = currentInside;
  }
}

} // namespace map_projection
