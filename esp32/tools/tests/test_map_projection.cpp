#include "../../lib/maps/src/map_projection.hpp"
#include "../../lib/maps/src/mapCamera.hpp"

#include <cassert>
#include <cmath>
#include <cstdint>
#include <utility>

namespace {

constexpr double kPi = 3.14159265358979323846;

map_projection::Projection makeProjection(
    map_projection::Mode mode, uint16_t width = 466,
    uint16_t height = 466, uint8_t zoom = 3, double rotation = 0.0,
    map_projection::BirdsEyePerspective perspective =
        map_projection::BirdsEyePerspective::Standard) {
  map_projection::Config config;
  config.viewportWidth = width;
  config.viewportHeight = height;
  config.worldOrigin = {100000.0, 200000.0};
  config.zoom = zoom;
  config.rotationRad = rotation;
  config.anchorX = width / 2;
  config.anchorY = mode == map_projection::Mode::BirdsEye
                       ? map_projection::birdsEyeAnchorY(height)
                       : height / 2;
  config.mode = mode;
  config.topEdgeScale = map_projection::birdsEyeTopEdgeScale(perspective);
  return map_projection::Projection(config);
}

void assertNear(double actual, double expected, double tolerance = 1e-8) {
  assert(std::fabs(actual - expected) <= tolerance);
}

void assertFlatParity() {
  for (uint8_t zoom = 0; zoom <= 5; ++zoom) {
    for (const double rotation : {0.0, -0.7, 1.2}) {
      auto projection = makeProjection(map_projection::Mode::Flat, 466, 366,
                                       zoom, rotation);
      for (const map_transform::WorldPoint point : {
               map_transform::WorldPoint{100000.0, 200000.0},
               map_transform::WorldPoint{100123.0, 199944.0},
               map_transform::WorldPoint{99831.0, 200412.0}}) {
        const auto expectedDelta = map_transform::worldToScreen(
            {point.x - 100000.0, point.y - 200000.0}, zoom, rotation);
        const auto projected = projection.projectWorld(point);
        assert(projected.valid);
        assert(map_transform::quantizePixel(projected.x) ==
               233 + map_transform::quantizePixel(expectedDelta.x));
        assert(map_transform::quantizePixel(projected.y) ==
               183 + map_transform::quantizePixel(expectedDelta.y));
        assertNear(projected.depthScale, 1.0);
      }
    }
  }
}

void assertProjectionModeForScreen() {
  using map_projection::BirdsEyePerspective;
  using map_projection::Mode;
  using map_projection::modeForScreen;
  constexpr auto standard = static_cast<uint8_t>(BirdsEyePerspective::Standard);
  constexpr auto strong = static_cast<uint8_t>(BirdsEyePerspective::Strong);
  constexpr auto horizontal = static_cast<uint8_t>(BirdsEyePerspective::Horizontal);
  assert(modeForScreen(true, true, standard) == Mode::Parallel);
  assert(modeForScreen(true, false, standard) == Mode::BirdsEye);
  assert(modeForScreen(true, true, strong) == Mode::BirdsEye);
  assert(modeForScreen(true, true, horizontal) == Mode::Horizontal);
  assert(modeForScreen(false, true, horizontal) == Mode::Flat);
}

void assertParallelTranslation() {
  const auto base = makeProjection(map_projection::Mode::Parallel, 562, 562,
                                   1, 0.73);
  auto request = base.config();
  request.worldOrigin.x += 4.73;
  request.worldOrigin.y -= 2.26;
  const map_projection::Projection moved(request);
  const auto center = base.projectWorld(base.config().worldOrigin);
  const auto nextCenter = moved.projectWorld(base.config().worldOrigin);
  const double dx = nextCenter.x - center.x;
  const double dy = nextCenter.y - center.y;
  assertNear(dx, std::round(dx));
  assertNear(dy, std::round(dy));

  for (const map_transform::WorldPoint point : {
           map_transform::WorldPoint{99990.2, 200081.0},
           map_transform::WorldPoint{100050.0, 200014.9}}) {
    const auto before = base.projectWorld(point);
    const auto after = moved.projectWorld(point);
    assert(before.valid && after.valid);
    assertNear(after.x - before.x, dx);
    assertNear(after.y - before.y, dy);
    assertNear(after.depthScale, 1.0);
    const auto roundTrip = moved.worldForGround(
        moved.groundForScreen(after.x, after.y));
    assertNear(roundTrip.x, point.x);
    assertNear(roundTrip.y, point.y);

    const auto roofBefore = base.elevateProjectedPoint(before, 24.0, 1.0);
    const auto roofAfter = moved.elevateProjectedPoint(after, 24.0, 1.0);
    assertNear(roofAfter.y - roofBefore.y, dy);
    assertNear(after.y - roofAfter.y,
               24.0 * map_transform::worldToScreenScale(1) *
                   map_projection::kParallelHeightScale);
    const auto crop = moved.insetRaster(16).projectWorld(point);
    assertNear(crop.x, after.x - 16.0);
    assertNear(crop.y, after.y - 16.0);
  }
}

void assertPerspectiveBehavior() {
  const auto projection = makeProjection(map_projection::Mode::BirdsEye);
  const auto center = projection.projectWorld({100000.0, 200000.0});
  assert(center.valid);
  assertNear(center.x, projection.anchorX());
  assertNear(center.y, projection.anchorY());

  const auto near = projection.projectGround({100.0, 20.0});
  const auto far = projection.projectGround({100.0, 200.0});
  assert(near.valid && far.valid);
  assert(far.y < near.y);
  assert(std::fabs(far.x - projection.anchorX()) <
         std::fabs(near.x - projection.anchorX()));
  assert(far.depthScale < near.depthScale);

  const auto behind = projection.projectGround({0.0, -100.0});
  assert(behind.valid);
  assert(behind.depthScale > 1.0);
  assert(behind.depthScale <= 1.35);
  const auto invalid = projection.projectGround(
      {0.0, projection.nearPlaneForward() - 1.0});
  assert(!invalid.valid);
}

void assertPhysicalHeightProjection() {
  const auto projection = makeProjection(map_projection::Mode::BirdsEye);
  const map_projection::GroundPoint ground{40.0, 120.0};
  const auto base = projection.projectGround(ground);
  const auto zero = projection.projectElevatedGround(
      ground, 0.0, map_projection::mercatorScaleForLatitude(60.0));
  assertNear(zero.x, base.x);
  assertNear(zero.y, base.y);
  assertNear(zero.depthScale, base.depthScale);

  assertNear(map_projection::mercatorScaleForLatitude(0.0), 1.0);
  assertNear(map_projection::mercatorScaleForLatitude(60.0), 2.0);
  assertNear(map_projection::mercatorScaleForLatitude(90.0),
             map_projection::mercatorScaleForLatitude(85.05112878));
  const auto equator = projection.projectElevatedGround(
      ground, 10.0, map_projection::mercatorScaleForLatitude(0.0));
  const auto latitude60 = projection.projectElevatedGround(
      ground, 10.0, map_projection::mercatorScaleForLatitude(60.0));
  assert(equator.valid && latitude60.valid);
  assertNear(base.y - latitude60.y, 2.0 * (base.y - equator.y));
}

void assertRecoveryCropKeepsFullDetailProjection() {
  // Fixed 2.06-inch guidance keeps only the rectangular safety margin.
  for (const auto mode : {map_projection::Mode::Flat, map_projection::Mode::BirdsEye}) {
    const auto full = makeProjection(mode, 602, 694, 3, 0.7);
    const auto crop = full.insetRaster(80);
    assert(map_camera::cropCovered(crop.config().viewportWidth,
        crop.config().viewportHeight, 410, 502, 16, 16, false));
    assert(!map_camera::cropCovered(440, 532, 410, 502, 15, 16, false));
    for (double elevation : {0.0, 35.0}) {
      const auto a = full.projectElevatedGround({25, -40}, elevation);
      const auto b = crop.projectElevatedGround({25, -40}, elevation);
      assert(a.valid && b.valid);
      assertNear(a.x, b.x + 80);
      assertNear(a.y, b.y + 80);
    }
  }

  constexpr uint16_t inset = 48;
  for (const uint8_t zoom : {2, 3}) {
    for (const uint16_t viewHeight : {466, 410}) {
      const uint16_t gutter = map_presentation::minimumRoundViewportOverscan(
          466, viewHeight, 16, 16);
      const auto full = makeProjection(map_projection::Mode::BirdsEye,
          466 + 2 * (gutter + inset), viewHeight + 2 * (gutter + inset),
          zoom, -327.1 * kPi / 180.0);
      const auto cropped = full.insetRaster(inset);
      assert(map_camera::cropCovered(cropped.config().viewportWidth,
          cropped.config().viewportHeight, 466, viewHeight, gutter, 16, true));
      assertNear(cropped.nearPlaneForward(), full.nearPlaneForward());
      assertNear(cropped.config().topEdgeScale, full.config().topEdgeScale);
      for (const auto ground : {map_projection::GroundPoint{0, 0},
                                map_projection::GroundPoint{-80, 200},
                                map_projection::GroundPoint{90, -80}}) {
        for (const double height : {0.0, 35.0}) {
          const auto a = full.projectElevatedGround(ground, height);
          const auto b = cropped.projectElevatedGround(ground, height);
          assert(a.valid && b.valid);
          assertNear(a.x, b.x + inset);
          assertNear(a.y, b.y + inset);
          assertNear(a.depthScale, b.depthScale);
        }
      }
      const auto source = full.groundForScreen(250, 200);
      const auto target = cropped.groundForScreen(250 - inset, 200 - inset);
      assertNear(source.lateral, target.lateral);
      assertNear(source.forward, target.forward);
    }
  }
}

void assertPerspectivePresets() {
  using map_projection::BirdsEyePerspective;
  assertNear(map_projection::birdsEyeTopEdgeScale(
                 BirdsEyePerspective::Gentle),
             0.75);
  assertNear(map_projection::birdsEyeTopEdgeScale(
                 BirdsEyePerspective::Standard),
             0.60);
  assertNear(map_projection::birdsEyeTopEdgeScale(
                 BirdsEyePerspective::Strong),
             0.48);
  assertNear(map_projection::birdsEyeTopEdgeScale(
                 BirdsEyePerspective::VeryStrong),
             0.36);
  assertNear(map_projection::birdsEyeTopEdgeScale(
                 BirdsEyePerspective::Maximum),
             0.24);
  assert(map_projection::birdsEyePerspectiveForValue(0) ==
         BirdsEyePerspective::Gentle);
  assert(map_projection::birdsEyePerspectiveForValue(1) ==
         BirdsEyePerspective::Standard);
  assert(map_projection::birdsEyePerspectiveForValue(2) ==
         BirdsEyePerspective::Strong);
  assert(map_projection::birdsEyePerspectiveForValue(3) ==
         BirdsEyePerspective::VeryStrong);
  assert(map_projection::birdsEyePerspectiveForValue(4) ==
         BirdsEyePerspective::Maximum);
  assert(map_projection::birdsEyePerspectiveForValue(5) ==
         BirdsEyePerspective::Standard);

  const auto gentle = makeProjection(map_projection::Mode::BirdsEye, 466, 466,
                                     3, 0.0,
                                     BirdsEyePerspective::Gentle);
  const auto standard = makeProjection(map_projection::Mode::BirdsEye);
  const auto strong = makeProjection(map_projection::Mode::BirdsEye, 466, 466,
                                     3, 0.0,
                                     BirdsEyePerspective::Strong);
  const auto veryStrong = makeProjection(
      map_projection::Mode::BirdsEye, 466, 466, 3, 0.0,
      BirdsEyePerspective::VeryStrong);
  const auto maximum = makeProjection(map_projection::Mode::BirdsEye, 466,
                                      466, 3, 0.0,
                                      BirdsEyePerspective::Maximum);
  const auto gentleFar = gentle.projectGround({100.0, 200.0});
  const auto standardFar = standard.projectGround({100.0, 200.0});
  const auto strongFar = strong.projectGround({100.0, 200.0});
  const auto veryStrongFar = veryStrong.projectGround({100.0, 200.0});
  const auto maximumFar = maximum.projectGround({100.0, 200.0});
  assert(gentleFar.valid && standardFar.valid && strongFar.valid &&
         veryStrongFar.valid && maximumFar.valid);
  assert(gentleFar.depthScale > standardFar.depthScale);
  assert(standardFar.depthScale > strongFar.depthScale);
  assert(strongFar.depthScale > veryStrongFar.depthScale);
  assert(veryStrongFar.depthScale > maximumFar.depthScale);

  const auto constrainedMaximum = makeProjection(
      map_projection::Mode::BirdsEye, 466, 366, 5, 0.0,
      BirdsEyePerspective::Maximum);
  assert(constrainedMaximum.config().topEdgeScale >
         map_projection::birdsEyeTopEdgeScale(BirdsEyePerspective::Maximum));
  const auto unconstrainedMaximum = makeProjection(
      map_projection::Mode::BirdsEye, 466, 366, 2, 0.0,
      BirdsEyePerspective::Maximum);
  assertNear(unconstrainedMaximum.config().topEdgeScale,
             map_projection::birdsEyeTopEdgeScale(
                 BirdsEyePerspective::Maximum));
}

void assertClippingAndInverseBounds() {
  const auto projection = makeProjection(map_projection::Mode::BirdsEye);
  map_projection::GroundPoint start{30.0,
                                    projection.nearPlaneForward() - 100.0};
  map_projection::GroundPoint end{50.0,
                                  projection.nearPlaneForward() + 100.0};
  assert(projection.clipSegmentToNearPlane(start, end));
  assertNear(start.forward, projection.nearPlaneForward());
  assertNear(start.lateral, 40.0);
  assert(projection.projectGround(start).valid);

  map_projection::GroundPoint rejectedStart{
      0.0, projection.nearPlaneForward() - 2.0};
  map_projection::GroundPoint rejectedEnd{
      1.0, projection.nearPlaneForward() - 1.0};
  assert(!projection.clipSegmentToNearPlane(rejectedStart, rejectedEnd));

  const std::vector<map_projection::GroundPoint> polygon = {
      {-20.0, projection.nearPlaneForward() - 20.0},
      {20.0, projection.nearPlaneForward() - 20.0},
      {20.0, projection.nearPlaneForward() + 20.0},
      {-20.0, projection.nearPlaneForward() + 20.0}};
  std::vector<map_projection::GroundPoint> clippedPolygon;
  map_projection::clipPolygonToNearPlane(projection, polygon,
                                         clippedPolygon);
  assert(clippedPolygon.size() == 4);
  for (const auto &point : clippedPolygon)
    assert(point.forward >= projection.nearPlaneForward());

  const auto bounds = projection.worldBounds(4.0);
  for (const double x : {0.0, 466.0}) {
    for (const double y : {0.0, 466.0}) {
      const auto world = projection.worldForGround(
          projection.groundForScreen(x, y));
      assert(world.x >= bounds.min.x && world.x <= bounds.max.x);
      assert(world.y >= bounds.min.y && world.y <= bounds.max.y);
    }
  }
}

void assertCappedInverseRoundTrip() {
  using map_projection::BirdsEyePerspective;
  for (const auto perspective : {
           BirdsEyePerspective::Gentle, BirdsEyePerspective::Standard,
           BirdsEyePerspective::Strong, BirdsEyePerspective::VeryStrong,
           BirdsEyePerspective::Maximum}) {
    const auto projection = makeProjection(map_projection::Mode::BirdsEye,
                                           466, 466, 3, 0.0, perspective);
    const double margin = projection.config().nearPlaneMarginPixels;
    const double minX = -margin;
    const double maxX = projection.config().viewportWidth + margin;
    const double minY = -margin;
    const double maxY = projection.config().viewportHeight + margin;
    for (const double x : {minX, maxX}) {
      for (const double y : {minY, maxY}) {
        const auto ground = projection.groundForScreen(x, y);
        const auto projected = projection.projectGround(ground);
        assert(projected.valid);
        assertNear(projected.x, x, 1e-7);
        assertNear(projected.y, y, 1e-7);
      }
    }

    const auto clippedBottom = projection.projectGround(
        {0.0, projection.nearPlaneForward()});
    assert(clippedBottom.valid);
    assertNear(clippedBottom.y, maxY, 1e-7);
  }
}

void assertRotationAndBlockBudget() {
  for (const auto &dimensions : {
           std::pair<uint16_t, uint16_t>{466, 366},
           std::pair<uint16_t, uint16_t>{466, 466},
           std::pair<uint16_t, uint16_t>{410, 430},
           std::pair<uint16_t, uint16_t>{410, 502}}) {
    for (uint8_t zoom = 1; zoom <= 5; ++zoom) {
      for (const auto perspective : {
               map_projection::BirdsEyePerspective::Gentle,
               map_projection::BirdsEyePerspective::Standard,
               map_projection::BirdsEyePerspective::Strong,
               map_projection::BirdsEyePerspective::VeryStrong,
               map_projection::BirdsEyePerspective::Maximum}) {
        for (int heading = 0; heading < 360; heading += 5) {
          const auto projection = makeProjection(
              map_projection::Mode::BirdsEye, dimensions.first,
              dimensions.second, zoom, -heading * kPi / 180.0,
              perspective);
          const auto bounds = projection.worldBounds(4.0);
          assert(bounds.max.x - bounds.min.x < 4096.0);
          assert(bounds.max.y - bounds.min.y < 4096.0);
        }
      }
    }
  }

  const auto rotated = makeProjection(map_projection::Mode::BirdsEye, 466,
                                      466, 3, -kPi / 2.0);
  const auto ahead = rotated.projectWorld({100000.0, 200100.0});
  assert(ahead.valid);
  assert(ahead.x < rotated.anchorX());
}

void assertLineWidthScaling() {
  const auto projection = makeProjection(map_projection::Mode::BirdsEye);
  assert(projection.scaledLineWidth(15, 0.6, 48) == 9);
  assert(projection.scaledLineWidth(1, 0.1, 48) == 1);
  assert(projection.scaledLineWidth(48, 1.35, 48) == 48);
}

map_projection::Projection makeHorizontalProjection(double rotation = 0.0,
                                                    uint8_t zoom = 3) {
  // 1.75-inch render surface: 466 px viewport plus 64 px overscan per side.
  map_projection::Config config;
  config.viewportWidth = config.viewportHeight = 594;
  config.worldOrigin = {100000.0, 200000.0};
  config.zoom = zoom;
  config.rotationRad = rotation;
  config.anchorX = 297;
  config.anchorY = 64 + map_projection::birdsEyeAnchorY(466);
  config.horizontalHorizonY = 64 + 466 * .16;
  config.mode = map_projection::Mode::Horizontal;
  return map_projection::Projection(config);
}

void assertHorizontalSceneLimit() {
  using map_projection::kHorizontalOverlayInset;
  using map_projection::kHorizontalSceneRadius;
  using map_transform::WorldPoint;
  const auto scene = makeHorizontalProjection();
  const WorldPoint origin = scene.config().worldOrigin;
  const double inner = kHorizontalSceneRadius - kHorizontalOverlayInset;

  assert(scene.sceneContains(origin));
  assert(scene.sceneContains({origin.x + kHorizontalSceneRadius,
                              origin.y - kHorizontalSceneRadius}));
  assert(!scene.sceneContains({origin.x + kHorizontalSceneRadius + 1, origin.y}));
  assert(scene.sceneContains({origin.x + inner, origin.y}, kHorizontalOverlayInset));
  assert(!scene.sceneContains({origin.x + inner + 1, origin.y},
                              kHorizontalOverlayInset));

  // Flat and bird's-eye frames draw the whole viewport: nothing is clipped.
  for (const auto mode :
       {map_projection::Mode::Flat, map_projection::Mode::BirdsEye}) {
    const auto other = makeProjection(mode);
    WorldPoint start{-1e9, 0}, end{1e9, 5};
    assert(other.sceneContains({1e9, -1e9}, kHorizontalOverlayInset));
    assert(other.clipWorldSegmentToScene(start, end, kHorizontalOverlayInset));
    assert(start.x == -1e9 && end.x == 1e9 && end.y == 5);
  }

  const auto clip = [&](WorldPoint start, WorldPoint end) {
    WorldPoint a{origin.x + start.x, origin.y + start.y};
    WorldPoint b{origin.x + end.x, origin.y + end.y};
    const bool inside =
        scene.clipWorldSegmentToScene(a, b, kHorizontalOverlayInset);
    return std::make_pair(inside, std::make_pair(
        WorldPoint{a.x - origin.x, a.y - origin.y},
        WorldPoint{b.x - origin.x, b.y - origin.y}));
  };
  // Fully inside: unchanged.
  auto result = clip({-10, 0}, {10, 5});
  assert(result.first);
  assertNear(result.second.first.x, -10);
  assertNear(result.second.second.y, 5);
  // A route leaving straight ahead ends on the inset scene edge.
  result = clip({0, 0}, {0, 2500});
  assert(result.first);
  assertNear(result.second.first.y, 0);
  assertNear(result.second.second.x, 0);
  assertNear(result.second.second.y, inner);
  // Crossing two opposite edges, and the diagonal through two corners.
  result = clip({-5000, 100}, {5000, 100});
  assert(result.first);
  assertNear(result.second.first.x, -inner);
  assertNear(result.second.second.x, inner);
  result = clip({3000, 3000}, {-3000, -3000});
  assert(result.first);
  assertNear(result.second.first.x, inner);
  assertNear(result.second.second.y, -inner);
  // Passing outside: beside an edge, and across the corner region.
  assert(!clip({inner + 1, -5000}, {inner + 1, 5000}).first);
  assert(!clip({1500, 1800}, {1800, 1500}).first);

  // Review probe (HT-002): unclipped, a route point 2,500 units ahead drew
  // above the farthest terrain row. Clipped, it stays on drawn ground at every
  // zoom and heading.
  for (const uint8_t zoom : {2, 3, 5}) {
    for (const double heading : {0.0, 30.0, 45.0}) {
      const double rotation = heading * kPi / 180.0;
      const auto camera = makeHorizontalProjection(rotation, zoom);
      const double ahead = 2500;
      // Straight ahead on screen for this map rotation.
      const WorldPoint direction{-std::sin(rotation), std::cos(rotation)};
      assertNear(camera.groundForWorld({origin.x + direction.x, origin.y + direction.y})
                     .lateral,
                 0, 1e-9);
      WorldPoint start = origin;
      WorldPoint end{origin.x + direction.x * ahead, origin.y + direction.y * ahead};
      const auto unclipped = camera.projectWorld(end);
      assert(camera.clipWorldSegmentToScene(start, end, kHorizontalOverlayInset));
      // The farthest ground the mesh can draw along this direction.
      const double edgeDistance =
          kHorizontalSceneRadius /
          std::max(std::fabs(direction.x), std::fabs(direction.y));
      const auto edge = camera.projectWorld(
          {origin.x + direction.x * edgeDistance,
           origin.y + direction.y * edgeDistance});
      const auto clipped = camera.projectWorld(end);
      assert(unclipped.valid && edge.valid && clipped.valid);
      assert(unclipped.y < edge.y);
      assert(clipped.y > edge.y);
    }
  }
}

} // namespace

int main() {
  assertFlatParity();
  assertProjectionModeForScreen();
  assertParallelTranslation();
  assertPerspectiveBehavior();
  assertPhysicalHeightProjection();
  assertRecoveryCropKeepsFullDetailProjection();
  assertPerspectivePresets();
  assertClippingAndInverseBounds();
  assertCappedInverseRoundTrip();
  assertRotationAndBlockBudget();
  assertLineWidthScaling();
  assertHorizontalSceneLimit();
  return 0;
}
