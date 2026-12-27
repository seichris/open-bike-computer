#include "../../lib/maps/src/mapBuildingRenderer.hpp"
#include "../../lib/maps/src/mapScanline.hpp"

#include <algorithm>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <random>
#include <utility>
#include <vector>

namespace {

void assertScanlineCrossingsMatch() {
  std::mt19937 generator(42);
  std::uniform_int_distribution<int32_t> coordinates(INT16_MIN, INT16_MAX);
  const auto check = [](int16_t x0, int16_t y0, int16_t x1, int16_t y1,
                        int16_t row) {
    const auto reference = static_cast<int16_t>(
        x0 + double(row - y0) / double(y1 - y0) * double(x1 - x0));
    assert(map_scanline::crossingX(x0, y0, x1, y1, row) == reference);
  };
  for (int i = 0; i < 200000; ++i) {
    const int16_t x0 = coordinates(generator);
    const int16_t x1 = coordinates(generator);
    const int16_t y0 = coordinates(generator);
    const int16_t y1 = coordinates(generator);
    if (y0 == y1)
      continue;
    const int16_t row = std::uniform_int_distribution<int32_t>(
        std::min(y0, y1), std::max(y0, y1))(generator);
    check(x0, y0, x1, y1, row);
    check(x1, y1, x0, y0, row);
  }
  for (int16_t row = 0; row <= 50; ++row) {
    check(0, 0, 50, 50, row);
    check(-50, 0, 0, 50, row);
    check(INT16_MIN, 0, INT16_MIN, 50, row);
  }
}

using map_building_renderer::ScreenPoint;
using map_building_renderer::Surface;

struct Command {
  Surface surface;
  std::vector<ScreenPoint> points;
};

bool isWall(Surface surface) {
  return surface == Surface::WallLight ||
         surface == Surface::WallMiddle || surface == Surface::WallDark;
}

bool samePoint(const ScreenPoint &left, const ScreenPoint &right) {
  return left.x == right.x && left.y == right.y;
}

bool samePoints(const std::vector<ScreenPoint> &left,
                const std::vector<ScreenPoint> &right) {
  return left.size() == right.size() &&
         std::equal(left.begin(), left.end(), right.begin(), samePoint);
}

map_projection::Projection makeProjection(uint16_t width, uint16_t height,
                                          map_projection::Mode mode,
                                          uint8_t zoom = 3,
                                          double rotationRad = 0.0,
                                          map_projection::BirdsEyePerspective
                                              perspective =
                                                  map_projection::
                                                      BirdsEyePerspective::
                                                          Standard) {
  map_projection::Config config;
  config.viewportWidth = width;
  config.viewportHeight = height;
  config.worldOrigin = {100000.0, 200000.0};
  config.zoom = zoom;
  config.rotationRad = rotationRad;
  config.anchorX = width / 2;
  config.anchorY = mode == map_projection::Mode::BirdsEye
                       ? map_projection::birdsEyeAnchorY(height)
                       : height / 2;
  config.mode = mode;
  config.topEdgeScale = map_projection::birdsEyeTopEdgeScale(perspective);
  return map_projection::Projection(config);
}

map_building_block::Building buildingWithCourtyard() {
  map_building_block::Building building;
  building.heightDm = 120;
  building.minimumHeightDm = 20;
  building.minX = -40;
  building.minY = -40;
  building.maxX = 40;
  building.maxY = 40;

  map_building_block::Ring outer;
  outer.points = {{-40, -40}, {40, -40}, {40, 40}, {-40, 40}};
  outer.walls = {1, 0, 1, 0};
  building.rings.push_back(outer);

  map_building_block::Ring courtyard;
  courtyard.hole = true;
  courtyard.points = {{-12, -12}, {-12, 12}, {12, 12}, {12, -12}};
  courtyard.walls = {0, 0, 0, 0};
  building.rings.push_back(courtyard);
  return building;
}

std::vector<Command> render(const map_building_block::Building &building,
                            uint16_t width, uint16_t height,
                            map_projection::Mode mode,
                            bool extrusionRequested,
                            double blockMercatorScale = 1.0) {
  const auto projection = makeProjection(width, height, mode);
  std::vector<Command> commands;
  const bool completed = map_building_renderer::renderSurfaces(
      building, 100000, 200000, blockMercatorScale, projection,
      extrusionRequested,
      [&](Surface surface, const auto &points) {
        commands.push_back({surface, {points.begin(), points.end()}});
        return true;
      });
  assert(completed);
  return commands;
}

void assertOSMHeightsChangeProjectedSurfaces() {
  const auto building = buildingWithCourtyard();
  const auto original = render(building, 466, 366,
                               map_projection::Mode::BirdsEye, true);

  auto groundLevel = building;
  groundLevel.minimumHeightDm = 0;
  const auto groundLevelCommands = render(
      groundLevel, 466, 366, map_projection::Mode::BirdsEye, true);
  assert(!samePoint(original[0].points[0], groundLevelCommands[0].points[0]));
  assert(samePoint(original[0].points[2], groundLevelCommands[0].points[2]));

  auto lowerRoof = building;
  lowerRoof.heightDm = 60;
  const auto lowerRoofCommands = render(
      lowerRoof, 466, 366, map_projection::Mode::BirdsEye, true);
  assert(samePoint(original[0].points[0], lowerRoofCommands[0].points[0]));
  assert(!samePoint(original[0].points[2], lowerRoofCommands[0].points[2]));
  assert(original[2].surface == Surface::Roof);
  assert(lowerRoofCommands[2].surface == Surface::Roof);
  assert(!samePoints(original[2].points, lowerRoofCommands[2].points));

  const auto scaled = render(building, 466, 366,
                             map_projection::Mode::BirdsEye, true, 2.0);
  assert(!samePoint(original[0].points[0], scaled[0].points[0]));
  assert(!samePoint(original[0].points[2], scaled[0].points[2]));
  assert(!samePoints(original[3].points, scaled[3].points));
}

void assertExtrudedCourtyard(uint16_t width, uint16_t height) {
  const auto commands = render(buildingWithCourtyard(), width, height,
                               map_projection::Mode::BirdsEye, true);
  assert(commands.size() == 4);
  assert(isWall(commands[0].surface));
  assert(commands[1].surface == Surface::CourtyardCapture);
  assert(commands[2].surface == Surface::Roof);
  assert(commands[3].surface == Surface::Courtyard);
  assert(commands[0].points.size() == 4);
  assert(commands[1].points.size() >= 3);
  assert(commands[2].points.size() >= 3);
  assert(commands[3].points.size() >= 3);
}

void assertFarWallIsHiddenRegardlessOfRingOrder() {
  auto building = buildingWithCourtyard();
  for (auto &ring : building.rings)
    std::fill(ring.walls.begin(), ring.walls.end(), 1);
  const auto capture = [&]() {
    return render(building, 466, 466, map_projection::Mode::BirdsEye, true);
  };
  const auto visible = capture();
  assert(std::count_if(visible.begin(), visible.end(),
                       [](const Command &command) {
                         return isWall(command.surface);
                       }) == 4);
  assert(visible[0].points[0].y > visible[1].points[0].y);
  for (auto &ring : building.rings) {
    std::reverse(ring.points.begin(), ring.points.end());
    std::rotate(ring.points.begin(), ring.points.begin() + 1, ring.points.end());
  }
  const auto reversed = capture();
  assert(visible.size() == reversed.size());
  for (const auto &wall : visible) {
    if (!isWall(wall.surface))
      continue;
    assert(std::any_of(reversed.begin(), reversed.end(), [&](const Command &face) {
      return face.surface == wall.surface && std::is_permutation(
          wall.points.begin(), wall.points.end(), face.points.begin(),
          face.points.end(), samePoint);
    }));
  }
}

void assertFlatFallbacks() {
  auto building = buildingWithCourtyard();
  auto commands = render(building, 466, 466, map_projection::Mode::Flat,
                         false);
  assert(commands.size() == 3);
  assert(commands[0].surface == Surface::CourtyardCapture);
  assert(commands[1].surface == Surface::Roof);
  assert(commands[2].surface == Surface::Courtyard);

  building.flags = map_building_renderer::kBuildingFlagFlatBase;
  commands = render(building, 466, 466, map_projection::Mode::BirdsEye, true);
  assert(commands.size() == 3);
  assert(commands[0].surface == Surface::CourtyardCapture);
  assert(commands[1].surface == Surface::Roof);
  assert(commands[2].surface == Surface::Courtyard);
}

void assertOrderingAndBudget() {
  using map_building_renderer::OrderKey;
  using Admission = map_building_renderer::ExtrusionBudget::Admission;
  std::vector<OrderKey> keys = {
      {20.0, 10, 10, 1}, {30.0, 50, 50, 2}, {20.0, 5, 10, 3},
      {20.0, 5, 9, 4},   {20.0, 5, 9, 1},
  };
  std::sort(keys.begin(), keys.end(), map_building_renderer::rendersBefore);
  assert(keys[0].depth == 30.0);
  assert(keys[1].blockY == 9 && keys[1].blockX == 5 &&
         keys[1].recordIndex == 1);
  assert(keys[2].blockY == 9 && keys[2].blockX == 5 &&
         keys[2].recordIndex == 4);
  assert(keys[3].blockY == 10 && keys[3].blockX == 5);
  assert(keys[4].blockY == 10 && keys[4].blockX == 10);

  map_building_renderer::ExtrusionBudget budget;
  assert(budget.reserve(0, 12) == Admission::Selected);
  assert(budget.records == 1 && budget.points == 12);
  assert(budget.reserve(map_building_renderer::kBuildingFlagFlatBase, 12) ==
         Admission::IneligibleFlatBase);
  assert(budget.records == 1 && budget.points == 12);
  assert(budget.reserve(
             0, map_building_renderer::kMaximumExtrudedBuildingPoints) ==
         Admission::PointLimit);
  assert(!map_building_renderer::eligibleExtrusionZoom(0));
  assert(map_building_renderer::eligibleExtrusionZoom(1));
  assert(map_building_renderer::eligibleExtrusionZoom(4));
  assert(!map_building_renderer::eligibleExtrusionZoom(5));

  map_building_renderer::ExtrusionBudget recordBudget;
  for (size_t index = 0;
       index < map_building_renderer::kMaximumExtrudedBuildingRecords;
       ++index) {
    assert(recordBudget.reserve(0, 1) == Admission::Selected);
  }
  assert(recordBudget.reserve(0, 1) == Admission::RecordLimit);

  struct Candidate {
    OrderKey key;
    size_t pointCount;
    bool render = true;
    bool extrude = false;

    uint8_t buildingFlags() const { return 0; }
    bool eligibleForExtrusion() const { return true; }
  };
  std::vector<Candidate> dense = {
      {{40.0, 0, 0, 0}, 8192, true, false},
      {{30.0, 0, 0, 1}, 8192, true, false},
      {{20.0, 0, 0, 2}, 8192, true, false},
      {{10.0, 0, 0, 3}, 8192, true, false},
  };
  std::sort(dense.begin(), dense.end(), [](const Candidate &left,
                                            const Candidate &right) {
    return map_building_renderer::rendersBefore(left.key, right.key);
  });
  const auto selection = map_building_renderer::selectNearestForExtrusion(
      dense.rbegin(), dense.rend());
  assert(!dense[0].extrude);
  assert(dense[1].extrude && dense[2].extrude && dense[3].extrude);
  assert(selection.eligibleRecords == 4);
  assert(selection.selectedRecords == 3);
  assert(selection.selectedPoints ==
         map_building_renderer::kMaximumExtrudedBuildingPoints);
  assert(selection.flatOverflow() == 1);
  assert(selection.recordLimitOverflow == 0);
  assert(selection.pointLimitOverflow == 1);

  std::vector<Candidate> recordDense;
  recordDense.reserve(
      map_building_renderer::kMaximumExtrudedBuildingRecords + 2);
  for (size_t index = 0;
       index < map_building_renderer::kMaximumExtrudedBuildingRecords + 2;
       ++index) {
    recordDense.push_back(
        {{static_cast<double>(index), 0, 0,
          static_cast<uint16_t>(index)},
         1, true, false});
  }
  const auto recordSelection =
      map_building_renderer::selectNearestForExtrusion(
          recordDense.rbegin(), recordDense.rend());
  assert(recordSelection.selectedRecords ==
         map_building_renderer::kMaximumExtrudedBuildingRecords);
  assert(recordSelection.recordLimitOverflow == 2);
  assert(recordSelection.pointLimitOverflow == 0);

  std::vector<Candidate> renderDense = {
      {{40.0, 0, 0, 0}, 16384, true, false},
      {{30.0, 0, 0, 1}, 16384, true, false},
      {{20.0, 0, 0, 2}, 16384, true, false},
      {{10.0, 0, 0, 3}, 16384, true, false},
  };
  const auto renderSelection =
      map_building_renderer::selectNearestForRendering(
          renderDense.rbegin(), renderDense.rend());
  assert(!renderDense[0].render);
  assert(renderDense[1].render && renderDense[2].render &&
         renderDense[3].render);
  assert(renderSelection.selectedRecords == 3);
  assert(renderSelection.selectedPoints ==
         map_building_renderer::kMaximumRenderedBuildingPoints);
  assert(renderSelection.pointLimitOverflow == 1);

  std::vector<Candidate> retained;
  for (const auto &candidate :
       {Candidate{{50.0, 0, 0, 0}, 1, true, false},
        Candidate{{10.0, 0, 0, 1}, 1, true, false},
        Candidate{{40.0, 0, 0, 2}, 1, true, false},
        Candidate{{20.0, 0, 0, 3}, 1, true, false},
        Candidate{{30.0, 0, 0, 4}, 1, true, false}}) {
    map_building_renderer::retainNearestCandidate(
        retained, candidate, 3,
        [](const Candidate &left, const Candidate &right) {
          return map_building_renderer::rendersBefore(left.key, right.key);
        });
  }
  std::sort(retained.begin(), retained.end(),
            [](const Candidate &left, const Candidate &right) {
              return map_building_renderer::rendersBefore(left.key, right.key);
            });
  assert(retained.size() == 3);
  assert(retained[0].key.depth == 30.0);
  assert(retained[1].key.depth == 20.0);
  assert(retained[2].key.depth == 10.0);
}

map_building_block::Building buildingCrossingNearPlane(
    const map_projection::Projection &projection, int32_t blockX,
    int32_t blockY, double lateralOffset = 0.0) {
  map_building_block::Building building;
  building.heightDm = 300;
  building.minimumHeightDm = 30;
  map_building_block::Ring ring;
  const double near = projection.nearPlaneForward();
  for (const auto &ground :
       {map_projection::GroundPoint{-45.0, near - 105.0},
        map_projection::GroundPoint{45.0, near - 105.0},
        map_projection::GroundPoint{45.0, near + 45.0},
        map_projection::GroundPoint{-45.0, near + 45.0}}) {
    const auto world = projection.worldForGround(
        {ground.lateral + lateralOffset, ground.forward});
    ring.points.push_back(
        {static_cast<int16_t>(
             map_transform::quantizePixel(world.x - blockX)),
         static_cast<int16_t>(
             map_transform::quantizePixel(world.y - blockY))});
  }
  ring.walls = {1, 1, 1, 1};
  building.rings.push_back(ring);
  building.minX = building.maxX = ring.points.front().x;
  building.minY = building.maxY = ring.points.front().y;
  for (const auto &point : ring.points) {
    building.minX = std::min(building.minX, point.x);
    building.minY = std::min(building.minY, point.y);
    building.maxX = std::max(building.maxX, point.x);
    building.maxY = std::max(building.maxY, point.y);
  }
  return building;
}

// Which side of the map a wall faces, from the two ring points it joins.
enum class Facing { West, North, East, South };

struct ShadedWall {
  size_t ring;
  Facing facing;
  Surface surface;
};

// Renders the walls one at a time so that each command has a known source.
std::vector<ShadedWall>
visibleWalls(const map_building_block::Building &source,
             const map_projection::Projection &projection,
             map_building_renderer::WallLighting lighting) {
  std::vector<ShadedWall> result;
  for (size_t ringIndex = 0; ringIndex < source.rings.size(); ++ringIndex) {
    const auto &points = source.rings[ringIndex].points;
    for (size_t index = 0; index < points.size(); ++index) {
      auto building = source;
      for (auto &ring : building.rings)
        ring.walls.assign(ring.points.size(), 0);
      building.rings[ringIndex].walls[index] = 1;
      const auto &a = points[index];
      const auto &b = points[(index + 1) % points.size()];
      Facing facing;
      if (a.x == b.x)
        facing = a.x < 0 ? Facing::West : Facing::East;
      else
        facing = a.y < 0 ? Facing::South : Facing::North;
      // A courtyard wall faces the middle of the building.
      if (source.rings[ringIndex].hole)
        facing = static_cast<Facing>((static_cast<int>(facing) + 2) % 4);
      const bool completed = map_building_renderer::renderSurfaces(
          building, 100000, 200000, 1.0, projection, true,
          [&](Surface surface, const auto &) {
            if (isWall(surface))
              result.push_back({ringIndex, facing, surface});
            return true;
          },
          nullptr, {}, nullptr, lighting);
      assert(completed);
    }
  }
  return result;
}

void assertMapLightingStaysWithTheMap() {
  using map_building_renderer::WallLighting;
  constexpr double pi = 3.14159265358979323846;
  auto building = buildingWithCourtyard();
  for (auto &ring : building.rings)
    std::fill(ring.walls.begin(), ring.walls.end(), 1);
  auto reversed = building;
  for (auto &ring : reversed.rings)
    std::reverse(ring.points.begin(), ring.points.end());

  size_t outerFacings[4] = {}, courtyardFacings[4] = {}, dark = 0;
  for (const auto mode :
       {map_projection::Mode::BirdsEye, map_projection::Mode::Parallel}) {
    for (int step = 0; step < 24; ++step) {
      const auto projection =
          makeProjection(466, 466, mode, 3, step * pi / 12.0 + 0.01);
      // Older packs carry either winding, with the same shades.
      for (const auto *source : {&building, &reversed}) {
        const auto walls = visibleWalls(*source, projection, WallLighting::Map);
        size_t visible[2] = {};
        for (const auto &wall : walls)
          ++visible[wall.ring];
        // One or two sides of a square, and as many of its courtyard, face
        // the rider.
        assert(visible[0] >= 1 && visible[0] <= 2);
        assert(visible[1] >= 1 && visible[1] <= 2);
        for (const auto &wall : walls) {
          const Surface expected =
              wall.facing == Facing::West   ? Surface::WallLight
              : wall.facing == Facing::East ? Surface::WallDark
                                            : Surface::WallMiddle;
          assert(wall.surface == expected);
          ++(wall.ring == 0 ? outerFacings
                            : courtyardFacings)[static_cast<int>(wall.facing)];
          dark += wall.surface == Surface::WallDark;
        }
        // The two sides of a visible corner never merge into one shade.
        for (size_t index = 1; index < walls.size(); ++index)
          assert(walls[index - 1].ring != walls[index].ring ||
                 walls[index - 1].surface != walls[index].surface);
      }
      // Screen shading keeps its result: the camera only sees two shades.
      for (const auto &wall :
           visibleWalls(building, projection, WallLighting::Screen))
        assert(wall.surface != Surface::WallDark);
    }
  }
  assert(dark != 0);
  for (int facing = 0; facing < 4; ++facing)
    assert(outerFacings[facing] != 0 && courtyardFacings[facing] != 0);
}

void assertMapLightingSectors() {
  using map_building_renderer::wallSurfaceForMapEdge;
  // Opposite edges, and one edge seen from its other side, swap light and dark.
  const auto swapped = [](Surface surface) {
    return surface == Surface::WallLight  ? Surface::WallDark
           : surface == Surface::WallDark ? Surface::WallLight
                                          : surface;
  };
  for (int x = -40; x <= 40; ++x) {
    for (int y = -40; y <= 40; ++y) {
      if (x == 0 && y == 0)
        continue;
      const Surface surface = wallSurfaceForMapEdge(x, y, 1);
      assert(wallSurfaceForMapEdge(-x, -y, 1) == swapped(surface));
      assert(wallSurfaceForMapEdge(x, y, -1) == swapped(surface));
      // A quarter turn never keeps the shade, except on a sector limit.
      if (std::abs(-2 * y - x) != std::abs(y - 2 * x))
        assert(wallSurfaceForMapEdge(-y, x, 1) != surface);
    }
  }
  // The whole range of block coordinates stays inside 32 bits.
  assert(wallSurfaceForMapEdge(-65535, -65535, 1) == Surface::WallLight);
  assert(wallSurfaceForMapEdge(65535, 65535, 1) == Surface::WallDark);
}

void assertMapLightingChangesNothingButShades() {
  using map_building_renderer::WallLighting;
  auto building = buildingWithCourtyard();
  for (auto &ring : building.rings)
    std::fill(ring.walls.begin(), ring.walls.end(), 1);
  const auto projection =
      makeProjection(466, 366, map_projection::Mode::BirdsEye, 3, 1.1);
  const auto capture = [&](WallLighting lighting) {
    std::vector<Command> commands;
    assert(map_building_renderer::renderSurfaces(
        building, 100000, 200000, 1.0, projection, true,
        [&](Surface surface, const auto &points) {
          commands.push_back({surface, {points.begin(), points.end()}});
          return true;
        },
        nullptr, {}, nullptr, lighting));
    return commands;
  };
  const auto screen = capture(WallLighting::Screen);
  const auto map = capture(WallLighting::Map);
  assert(screen.size() == map.size());
  for (size_t index = 0; index < screen.size(); ++index) {
    assert(samePoints(screen[index].points, map[index].points));
    assert(isWall(screen[index].surface) == isWall(map[index].surface));
    if (!isWall(screen[index].surface))
      assert(screen[index].surface == map[index].surface);
  }
}

void assertNearPlaneMatrix() {
  constexpr double pi = 3.14159265358979323846;
  const map_projection::BirdsEyePerspective perspectives[] = {
      map_projection::BirdsEyePerspective::Gentle,
      map_projection::BirdsEyePerspective::Standard,
      map_projection::BirdsEyePerspective::Strong,
      map_projection::BirdsEyePerspective::VeryStrong,
      map_projection::BirdsEyePerspective::Maximum,
  };
  for (const auto &[width, height] :
       {std::pair<uint16_t, uint16_t>{466, 366}, {410, 430}}) {
    for (uint8_t zoom = map_transform::kMinimumRuntimeZoom;
         zoom <= map_transform::kMaximumRuntimeZoom; ++zoom) {
      for (double heading : {0.0, pi / 4.0, pi / 2.0, pi, 3.0 * pi / 2.0}) {
        for (const auto perspective : perspectives) {
          const auto projection = makeProjection(
              width, height, map_projection::Mode::BirdsEye, zoom, heading,
              perspective);
          const auto building =
              buildingCrossingNearPlane(projection, 100000, 200000);
          const map_transform::WorldPoint center{
              100000.0 +
                  (static_cast<double>(building.minX) + building.maxX) / 2.0,
              200000.0 +
                  (static_cast<double>(building.minY) + building.maxY) / 2.0};
          assert(!projection.projectGround(projection.groundForWorld(center))
                      .valid);
          std::vector<map_projection::GroundPoint> ground;
          std::vector<map_projection::GroundPoint> clipped;
          const double projectedArea =
              map_building_renderer::projectedFootprintAreaPixels(
                  building, 100000, 200000, projection, ground, clipped);
          assert(projectedArea >= map_building_renderer::
                                      kMinimumBuildingExtrusionAreaPixels);
          std::vector<Command> commands;
          const bool completed = map_building_renderer::renderSurfaces(
              building, 100000, 200000, 1.0, projection, true,
              [&](Surface surface, const auto &points) {
                commands.push_back({surface, {points.begin(), points.end()}});
                return true;
              });
          assert(completed);
          assert(!commands.empty());
          assert(std::any_of(commands.begin(), commands.end(),
                             [](const Command &command) {
                               return command.surface == Surface::Roof;
                             }));
          const auto wallCount = std::count_if(
              commands.begin(), commands.end(),
              [](const Command &command) { return isWall(command.surface); });
          // The near face is clipped, the far face points away, and a side
          // can collapse to an edge at the depth-scale clamp.
          assert(wallCount <= 2);
          for (const auto &command : commands) {
            assert(command.points.size() >= 3);
            for (const auto &point : command.points) {
              assert(std::abs(point.x) <= static_cast<int32_t>(width) * 8);
              assert(std::abs(point.y) <= static_cast<int32_t>(height) * 8);
            }
          }
        }
      }
    }
  }
}

void assertClippedFacingWallSurvives() {
  constexpr int32_t blockX = 100000;
  constexpr int32_t blockY = 200000;
  for (const auto &[width, height] :
       {std::pair<uint16_t, uint16_t>{466, 366}, {410, 430}}) {
    const auto projection = makeProjection(
        width, height, map_projection::Mode::BirdsEye);
    for (double lateralOffset : {-60.0, 60.0}) {
      // Moving the footprint to either side exposes one wall that crosses
      // the near plane. The opposite wall and rear face remain culled.
      const auto building = buildingCrossingNearPlane(
          projection, blockX, blockY, lateralOffset);
      size_t wallCount = 0;
      size_t roofCount = 0;
      const bool completed = map_building_renderer::renderSurfaces(
          building, blockX, blockY, 1.0, projection, true,
          [&](Surface surface, const auto &) {
            wallCount += isWall(surface);
            roofCount += surface == Surface::Roof;
            return true;
          });
      assert(completed);
      assert(wallCount == 1);
      assert(roofCount == 1);
    }
  }
}

void assertCourtyardRestoresRealUnderlay() {
  constexpr int32_t width = 8;
  constexpr int32_t height = 8;
  std::vector<uint16_t> underlay(width * height);
  for (size_t index = 0; index < underlay.size(); ++index)
    underlay[index] = static_cast<uint16_t>(index + 1);
  std::vector<uint16_t> canvas(width * height, 0xFFFF);
  const std::vector<ScreenPoint> courtyard = {
      {2, 2}, {6, 2}, {6, 6}, {2, 6},
  };
  std::vector<int32_t> nodes(courtyard.size());
  const bool restored = map_building_renderer::restoreCourtyardUnderlay(
      courtyard, canvas.data(), width, height, width, underlay.data(),
      underlay.size(), nodes, []() { return false; });
  assert(restored);
  assert(canvas[3 * width + 3] == underlay[3 * width + 3]);
  assert(canvas[5 * width + 5] == underlay[5 * width + 5]);
  assert(canvas[0] == 0xFFFF);
  assert(canvas[7 * width + 7] == 0xFFFF);
}

void assertInterruptionPropagates() {
  const auto building = buildingWithCourtyard();
  const auto projection =
      makeProjection(466, 466, map_projection::Mode::BirdsEye);
  size_t emitted = 0;
  const bool completed = map_building_renderer::renderSurfaces(
      building, 100000, 200000, 1.0, projection, true,
      [&](Surface, const auto &) {
        ++emitted;
        return false;
      });
  assert(!completed);
  assert(emitted == 1);

  size_t cancellationChecks = 0;
  const bool cancelled = map_building_renderer::renderSurfaces(
      building, 100000, 200000, 1.0, projection, true,
      [](Surface, const auto &) { return true; }, nullptr,
      [&]() { return ++cancellationChecks >= 2; });
  assert(!cancelled);
  assert(cancellationChecks >= 2);
}

void assertAllocationFailureFailsClosed() {
  bool allocationFailureObserved = false;
  const bool completed = map_building_renderer::runAllocationSafe(
      []() -> bool { throw std::bad_alloc(); },
      [&]() { allocationFailureObserved = true; });
  assert(!completed);
  assert(allocationFailureObserved);

  allocationFailureObserved = false;
  const bool successful = map_building_renderer::runAllocationSafe(
      []() { return true; }, [&]() { allocationFailureObserved = true; });
  assert(successful);
  assert(!allocationFailureObserved);

}

void assertFailureRetryCooldown() {
  map_building_renderer::FailureRetryCooldown cooldown;
  constexpr uint64_t denseContext = 0x1234ULL;
  constexpr uint64_t changedContext = 0x5678ULL;
  constexpr map_building_renderer::RenderRegion denseRegion{0, 0, 100, 100};
  constexpr map_building_renderer::RenderRegion nearbyRegion{8, 0, 108, 100};
  constexpr map_building_renderer::RenderRegion disjointRegion{200, 0, 300,
                                                                100};

  assert(!cooldown.shouldSuppress(1000, denseContext, denseRegion));
  cooldown.recordFailure(1000, denseContext, denseRegion);
  assert(cooldown.shouldSuppress(1000, denseContext, denseRegion));
  assert(cooldown.shouldSuppress(1008, denseContext, nearbyRegion));
  assert(cooldown.shouldSuppress(
      1000 + map_building_renderer::kBuildingFailureRetryCooldownMs - 1,
      denseContext, denseRegion));
  assert(!cooldown.shouldSuppress(
      1000 + map_building_renderer::kBuildingFailureRetryCooldownMs,
      denseContext, denseRegion));

  cooldown.recordFailure(UINT32_MAX - 10U, denseContext, denseRegion);
  assert(cooldown.shouldSuppress(5, denseContext, denseRegion));
  assert(!cooldown.shouldSuppress(5, changedContext, denseRegion));
  assert(!cooldown.shouldSuppress(6, denseContext, denseRegion));

  cooldown.recordFailure(2000, denseContext, denseRegion);
  assert(!cooldown.shouldSuppress(2001, denseContext, disjointRegion));
  assert(!cooldown.shouldSuppress(2002, denseContext, denseRegion));
}

} // namespace

int main() {
  assertScanlineCrossingsMatch();
  // Native render extents for the 1.75-inch and 2.06-inch layouts.
  assertExtrudedCourtyard(466, 366);
  assertExtrudedCourtyard(410, 430);
  assertFarWallIsHiddenRegardlessOfRingOrder();
  assertOSMHeightsChangeProjectedSurfaces();
  assertFlatFallbacks();
  assertOrderingAndBudget();
  assertMapLightingStaysWithTheMap();
  assertMapLightingSectors();
  assertMapLightingChangesNothingButShades();
  assertNearPlaneMatrix();
  assertClippedFacingWallSurvives();
  assertCourtyardRestoresRealUnderlay();
  assertInterruptionPropagates();
  assertAllocationFailureFailsClosed();
  assertFailureRetryCooldown();
  return 0;
}
