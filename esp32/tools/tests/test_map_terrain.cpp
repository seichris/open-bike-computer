#include "../../lib/gui/src/navigationContentMode.hpp"
#include "../../lib/maps/src/mapContourLabels.hpp"
#include "../../lib/maps/src/mapTerrain.hpp"
#include "../../lib/maps/src/mapTerrainSurface.hpp"
#include <cassert>
#include <vector>
int main() {
  using namespace map_terrain;
  // Relief must remain visible over the normal black, unfilled map background.
  const auto shadow = color({100, 0, 0}, HILLSHADE, 0);
  const auto light = color({100, 255, 0}, HILLSHADE, 0);
  assert(shadow != 0 && light != shadow);
  assert(color({100, 0, 0}, 0, 0) == 0);
  assert(color({100, 255, 0}, HILLSHADE, 0xffff) == 0xffff);
  std::vector<uint8_t> data(BYTES, 0);
  memcpy(data.data(), "FME1", 4);
  for (size_t p = 16; p < BYTES; p += 4) {
    data[p] = 100;
    data[p + 2] = 180;
  }
  uint32_t crc = 0xffffffff;
  for (size_t i = 16; i < BYTES; ++i) {
    crc ^= data[i];
    for (int b = 0; b < 8; ++b)
      crc = (crc >> 1) ^ (0xedb88320u & (0u - (crc & 1)));
  }
  crc ^= 0xffffffff;
  for (int i = 0; i < 4; ++i)
    data[12 + i] = uint8_t(crc >> (i * 8));
  Grid grid;
  assert(grid.decode(data.data(), data.size()));
  Node n{};
  assert(grid.sample(64, 64, n) && n.height == 100 && n.shade == 180);
  assert(!grid.sample(-1, 0, n));
  assert(grid.sample(4096, 4096, n));
  grid.nodes[0].height = NO_DATA;
  assert(!grid.sample(64, 64, n));
  assert(grid.sample(128, 128, n));
  StreamValidator stream;
  for (uint8_t b : data)
    assert(stream.feed(&b, 1));
  assert(stream.finish());
  for (int cancelAt : {1, 3, 6, 7}) {
    std::vector<uint8_t> buffer(BYTES);
    size_t offset = 0;
    int checks = 0;
    const auto result = loadGrid(buffer.data(), grid,
        [&](uint8_t *out, size_t count) {
          const auto n = std::min(count, size_t(1000));
          memcpy(out, data.data() + offset, n);
          offset += n;
          return int(n);
        }, [&] { return ++checks >= cancelAt; });
    assert(result == LoadResult::Cancelled);
  }
  std::vector<uint8_t> buffer(BYTES);
  assert(loadGrid(buffer.data(), grid, [&](uint8_t *out, size_t count) {
    memcpy(out, data.data(), count); return int(count);
  }, [] { return false; }) == LoadResult::Complete);
  data.back() = 91;
  assert(!grid.decode(data.data(), data.size()));
  // Fine data is independent of the mesh and only replaces a valid shade.
  std::vector<uint8_t> fine(ShadeGrid::wireBytes, 0);
  std::memcpy(fine.data(), "FMH1", 4);
  fine[17] = 254;
  fine[16 + ShadeGrid::side + 1] = ShadeGrid::missing;
  uint32_t fineCrc = 0xffffffffu;
  for (size_t i = 16; i < fine.size(); ++i) {
    fineCrc ^= fine[i];
    for (int b = 0; b < 8; ++b)
      fineCrc = (fineCrc >> 1) ^ (0xedb88320u & (0u - (fineCrc & 1u)));
  }
  for (int i = 0; i < 4; ++i)
    fine[12 + i] = uint8_t((fineCrc ^ 0xffffffffu) >> (i * 8));
  StreamValidator shadeStream(true);
  for (uint8_t byte : fine)
    assert(shadeStream.feed(&byte, 1));
  assert(shadeStream.finish());
  ShadeGrid highResolution;
  assert(highResolution.decode(fine.data(), fine.size()));
  uint8_t shade = 17;
  assert(highResolution.sample(16, 0, shade) && shade == 128);
  assert(!highResolution.sample(16, 16, shade) && shade == 128);
  assert(highResolution.sample(4096, 4096, shade) && shade == 0);
  assert(!highResolution.sample(4097, 0, shade));
  fine.back() ^= 1;
  StreamValidator corruptShadeStream(true);
  assert(!corruptShadeStream.feed(fine.data(), fine.size()) ||
         !corruptShadeStream.finish());
  assert(!highResolution.decode(fine.data(), fine.size()));
  assert(!highResolution.decode(fine.data(), fine.size() - 1));

  // Draw adjacent projected height cells with the same sloping edge.
  // Fine lighting must vary within a cell without introducing blank pixels.
  constexpr int width = 24, height = 17;
  std::array<uint16_t, width * height> relief{};
  map_surface::Rgb565Surface surface{relief.data(), width, height, width};
  const SurfacePolygon west{{{
      {0, 16}, {10, 16, 1, 1, 0}, {16, 0, .7f, 1, 1},
      {0, 0, .7f, 0, 1}}}, 4};
  const SurfacePolygon east{{{
      {10, 16}, {width, 16, 1, 1, 0}, {width, 0, .7f, 1, 1},
      {16, 0, .7f, 0, 1}}}, 4};
  highResolution.shades.fill(254);
  for (size_t pos = 0; pos < highResolution.shades.size(); ++pos)
    if (pos % ShadeGrid::side < 2)
      highResolution.shades[pos] = 0;
  const auto neverCancel = [] { return false; };
  assert(drawTintedFace(surface, west, grid, &highResolution, 0, 0, 0, 16, neverCancel));
  assert(drawTintedFace(surface, east, grid, &highResolution, 1, 0, 0, 16, neverCancel));
  assert(relief[width] < relief[width + 8]);
  assert(std::all_of(relief.begin() + width, relief.end(), [](auto color) { return color != 0; }));

  const auto lit = relief;
  highResolution.shades.fill(ShadeGrid::missing);
  surface.clear(0);
  assert(drawTintedFace(surface, west, grid, &highResolution, 0, 0, 0, 16, neverCancel));
  assert(drawTintedFace(surface, east, grid, &highResolution, 1, 0, 0, 16, neverCancel));
  assert(relief != lit);
  const auto fallback = relief;
  surface.clear(0);
  assert(drawTintedFace(surface, west, grid, nullptr, 0, 0, 0, 16, neverCancel));
  assert(drawTintedFace(surface, east, grid, nullptr, 1, 0, 0, 16, neverCancel));
  assert(relief == fallback);
  assert(!drawTintedFace(surface, west, grid, nullptr, 0, 0, 0, 16, [] { return true; }));
  size_t filled = 0;
  assert(drawTintedFace(surface, west, grid, nullptr, 0, 0, 0, 16, neverCancel, &filled));
  assert(filled > 0 && filled <= size_t(surface.width) * surface.height);

  // Budgets give way at the far end. Depth is the mean screen row, so a
  // smaller depth is farther and is painted first.
  struct BudgetFace {
    SurfacePolygon polygon;
    int id = 0;
  };
  const auto square = [](int left, int top, int size, int id) {
    BudgetFace face;
    face.polygon.count = 4;
    face.polygon.vertices[0] = {int16_t(left), int16_t(top), 1, 0, 0};
    face.polygon.vertices[1] = {int16_t(left + size), int16_t(top), 1, 1, 0};
    face.polygon.vertices[2] = {int16_t(left + size), int16_t(top + size), 1, 1, 1};
    face.polygon.vertices[3] = {int16_t(left), int16_t(top + size), 1, 0, 1};
    face.polygon.depth = top + size / 2.f;
    face.id = id;
    return face;
  };
  const auto heldIds = [](std::vector<BudgetFace> faces) {
    std::vector<int> ids;
    for (const auto &face : faces)
      ids.push_back(face.id);
    std::sort(ids.begin(), ids.end());
    return ids;
  };
  // Whatever order cells arrive in, a full cap keeps the nearest faces.
  std::vector<BudgetFace> farFirst, nearFirst;
  for (int id = 0; id < 6; ++id)
    assert(keepNearestFace(farFirst, square(0, id * 10, 10, id), 4) == (id < 4));
  for (int id = 5; id >= 0; --id)
    assert(keepNearestFace(nearFirst, square(0, id * 10, 10, id), 4) == (id > 1));
  assert((heldIds(farFirst) == std::vector<int>{2, 3, 4, 5}));
  assert((heldIds(nearFirst) == std::vector<int>{2, 3, 4, 5}));
  // The pixel budget keeps the nearest faces that fit and drops farther ones.
  std::sort(farFirst.begin(), farFirst.end(),
            [](const BudgetFace &a, const BudgetFace &b) {
              return a.polygon.depth < b.polygon.depth;
            });
  size_t admitted = 0;
  assert(firstFaceWithinBudget(farFirst, 100, 100, 250, admitted) == 2);
  assert(admitted == 200 && farFirst[2].id == 4 && farFirst[3].id == 5);
  assert(firstFaceWithinBudget(farFirst, 100, 100, 400, admitted) == 0);
  assert(admitted == 400);
  // Off-surface parts of a face do not count against the budget.
  std::vector<BudgetFace> edge{square(-5, 0, 10, 0), square(95, 10, 10, 1),
                               square(200, 20, 10, 2)};
  assert(firstFaceWithinBudget(edge, 100, 100, 100, admitted) == 0);
  assert(admitted == 100);

  // The budget counts the area a face actually covers. A diamond (a cell seen
  // on a diagonal heading) covers half of its bounding box; the old box
  // measure counted it twice and dropped most of a diagonal view on a device.
  BudgetFace diamond;
  diamond.polygon.count = 4;
  diamond.polygon.vertices[0] = {50, 0, 1, 0, 0};
  diamond.polygon.vertices[1] = {100, 50, 1, 1, 0};
  diamond.polygon.vertices[2] = {50, 100, 1, 1, 1};
  diamond.polygon.vertices[3] = {0, 50, 1, 0, 1};
  assert(clippedFacePixels(diamond.polygon, 200, 200) == 5000);
  // Clipped to a 60-pixel-wide surface: the left part of the diamond only.
  // x in [0, 60]: 2500 for the left half plus the 10-pixel strip past the
  // centre, 10 * (100 - 10) = 900.
  assert(clippedFacePixels(diamond.polygon, 60, 200) == 3400);
  // Wholly off the surface, and a degenerate sliver, cover nothing.
  BudgetFace outside = square(300, 300, 10, 9);
  assert(clippedFacePixels(outside.polygon, 200, 200) == 0);
  BudgetFace sliver;
  sliver.polygon.count = 3;
  sliver.polygon.vertices[0] = {10, 10, 1, 0, 0};
  sliver.polygon.vertices[1] = {20, 20, 1, 0, 0};
  sliver.polygon.vertices[2] = {30, 30, 1, 0, 0};
  assert(clippedFacePixels(sliver.polygon, 200, 200) == 0);
  std::vector<BudgetFace> diagonal{diamond, diamond};
  assert(firstFaceWithinBudget(diagonal, 200, 200, 10000, admitted) == 0);
  assert(admitted == 10000);

  // 3D Terrain always uses the horizontal camera; every saved perspective is
  // kept for when 3D Terrain is turned off again.
  using map_projection::BirdsEyePerspective;
  constexpr auto horizontalValue =
      static_cast<uint8_t>(BirdsEyePerspective::Horizontal);
  for (uint8_t saved = 0; saved <= 4; ++saved) {
    assert(map_projection::perspectiveForScreen(true, saved) == horizontalValue);
    assert(map_projection::perspectiveForScreen(false, saved) == saved);
  }

  map_projection::Config horizonConfig;
  horizonConfig.viewportWidth = horizonConfig.viewportHeight = 594;
  horizonConfig.anchorX = 297;
  horizonConfig.anchorY = 324;
  horizonConfig.horizontalHorizonY = 138;
  horizonConfig.mode = map_projection::Mode::Horizontal;
  const map_projection::Projection horizon(horizonConfig);
  assert(horizon.isBirdsEye());
  assert(horizon.projectGround({0, 0}).y == horizonConfig.anchorY);
  const auto distant = horizon.projectGround({0, 1e8});
  assert(distant.y > 138 && distant.y < 138.01);
  const auto sky = horizon.groundForScreen(297, 0);
  assert(std::isfinite(sky.forward) && sky.forward > 0);
  const auto scene = horizon.worldBounds();
  assert(scene.max.x - scene.min.x < horizonConfig.maximumWorldSpan);
  const double nearPlane = horizon.nearPlaneForward();
  const std::array<TerrainGroundVertex, 4> partlyBehind{{
      {{-20, nearPlane - 20}, 20, 0, 0},
      {{20, nearPlane - 20}, 20, 1, 0},
      {{20, nearPlane + 20}, 0, 1, 1},
      {{-20, nearPlane + 20}, 0, 0, 1},
  }};
  const auto clipped = projectCell(horizon, partlyBehind);
  assert(clipped.count == 4);
  assert(clipped.vertices[0].u == 0 && clipped.vertices[0].v == .5f);
  assert(clipped.vertices[1].u == 1 && clipped.vertices[1].v == .5f);
  const auto boundary = projectHeight(horizon.projectGround({-20, nearPlane}), 10);
  assert(clipped.vertices[0].y == int16_t(boundary.y));

  // Terrain selects the 3D camera on both screens, even with Bird's-Eye View
  // off on Map + Navigation; without terrain only that preference does.
  using navigation_content_mode::usesMapBirdsEye;
  static_assert(!usesMapBirdsEye(false, true, false));
  static_assert(usesMapBirdsEye(false, false, true));
  static_assert(usesMapBirdsEye(true, false, true));
  static_assert(usesMapBirdsEye(true, true, true));
  static_assert(usesMapBirdsEye(true, true, false));
  static_assert(!usesMapBirdsEye(true, false, false));
  const map_projection::ProjectedPoint near{100, 80, 1.0, true};
  const map_projection::ProjectedPoint far{100, 30, 0.5, true};
  assert(projectHeight(near, -20).y == 100);
  assert(projectHeight(far, 20).y == 20);
  assert(!projectHeight({}, 20).valid);

  using namespace map_contour_labels;
  // A short visible contour between the old 256 m grid lines got no label
  // candidate. The screen-scaled lattice supplies opportunities at close zoom.
  std::vector<double> anchors;
  visitAnchors(100, 50, 200, 50, 1, [&](double x, double y) {
    assert(y == 50);
    anchors.push_back(x);
    return true;
  });
  assert((anchors == std::vector<double>{128, 192}));
  for (uint8_t zoom = 1; zoom <= map_transform::kMaximumRuntimeZoom; ++zoom)
    assert(std::abs(anchorSpacing(zoom) *
                    map_transform::worldToScreenScale(zoom) - 96) < 0.001);
  // Splitting at a block boundary must not duplicate or shift world anchors,
  // including negative coordinates and reversed contour records.
  std::vector<double> whole, split;
  auto collect = [&](std::vector<double> &out, double ax, double bx) {
    visitAnchors(ax, 50, bx, 50, 1, [&](double x, double) {
      out.push_back(x);
      return true;
    });
  };
  collect(whole, -200, 200);
  collect(split, 0, -200);
  collect(split, 200, 0);
  assert(whole == split);
  size_t visits = 0;
  visitAnchors(0, -200, 0, 200, 1, [&](double, double) {
    ++visits;
    return false; // Placement/candidate budgets stop enumeration immediately.
  });
  assert(visits == 1);
  assert(segmentHits({50, 50, 20, 10}, 0, 50, 100, 50, 2));
  assert(!segmentHits({50, 50, 20, 10}, 0, 10, 100, 10, 2));
  assert(segmentHits({50, 50, 20, 10}, 50, 50, 50, 50, 2));
  std::vector<uint16_t> pixels(10000, 0);
  std::vector<uint8_t> alpha(10000, 0);
  draw({{pixels.data(), 100, 100, 100}, alpha.data(), 100}, 50, 50, -250);
  bool painted = false;
  for (auto a : alpha)
    painted |= a == 255;
  assert(painted);
}
