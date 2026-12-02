#include "../../lib/gui/src/navigationContentMode.hpp"
#include "../../lib/maps/src/mapContourLabels.hpp"
#include "../../lib/maps/src/mapTerrain.hpp"
#include "../../lib/maps/src/mapTerrainLines.hpp"
#include "../../lib/maps/src/mapTerrainSurface.hpp"
#include <cassert>
#include <vector>
static void checkVisibleTerrainStrokes() {
  using namespace map_terrain;
  constexpr int width = 128, height = 64;
  std::array<uint16_t, width * height> pixels{}, owners{};
  map_surface::Rgb565Surface surface{pixels.data(), width, height, width};
  Grid grid{};
  map_projection::Config config{};
  config.zoom = 2; // One pixel per world unit.
  config.anchorY = height;
  const map_projection::Projection projection(config);
  LineSurface lines(surface, owners.data(), projection, 0, 1);
  const auto neverCancel = [] { return false; };
  // The distant cell covers the image except for sky at the top and a hole
  // at the right. A nearer ridge then overpaints its central strip.
  const auto face = [&](int16_t left, int16_t right, int cellX) {
    const SurfacePolygon poly{
        {{{left, 8}, {right, 8}, {right, height}, {left, height}}}, 4};
    const auto cell = LineSurface::cellId(0, cellX, 0);
    lines.admit(cell, poly, grid);
    assert(drawTintedFace(surface, poly, grid, nullptr, cellX, 0, 8, height,
                          neverCancel, nullptr, owners.data(), cell));
  };
  face(0, 112, 0);
  face(52, 80, 12);
  const auto before = pixels;
  int road = 1, otherRoad = 2;
  constexpr uint16_t ink = 0xffff;
  assert(
      lines.segment(0, grid, {0, 32}, {128, 32}, ink, 3, &road, neverCancel));
  for (int y = 0; y < height; ++y)
    for (int x = 0; x < width; ++x) {
      const bool visible =
          x < 112 && (x < 52 || x >= 80) && std::abs(y - 32) <= 1;
      const int i = y * width + x;
      assert(pixels[i] == (visible ? ink : before[i]));
    }
  assert(lines.label(grid, &road, {2, 32}, {48, 32}, 24, true).valid);
  // A candidate owned by this block may start across its western edge.
  assert(lines.label(grid, &road, {-20, 32}, {48, 32}, 24, true).valid);
  assert(!lines.label(grid, &road, {0, 32}, {128, 32}, 24, true).valid);
  assert(!lines.label(grid, &otherRoad, {2, 32}, {48, 32}, 24, false).valid);
  assert(lines.segment(0, grid, {0, 32}, {49, 32}, ink, 3, &otherRoad,
                       neverCancel));
  assert(!lines.label(grid, &road, {2, 32}, {48, 32}, 24, true).valid);
  // Missing or budget-dropped cells cannot paint even at the same screen
  // coordinates as an admitted face in another block.
  const auto labeled = pixels;
  assert(
      lines.segment(1, grid, {0, 32}, {128, 32}, 123, 6, nullptr, neverCancel));
  assert(
      lines.segment(0, grid, {0, 60}, {128, 60}, 123, 1, nullptr, neverCancel));
  assert(!lines.segment(0, grid, {0, 32}, {128, 32}, 123, 3, nullptr,
                        [] { return true; }));
  assert(pixels == labeled);
  // At a real Mercator magnitude a clipped endpoint can round 2e-10 px
  // behind the near plane. It still terminates the visible road piece.
  grid.bx = -3330;
  grid.by = 1110;
  config.worldOrigin = {grid.bx * 4096. + 2048, grid.by * 4096. + 1300};
  config.viewportWidth = config.viewportHeight = 594;
  config.anchorX = 297;
  config.anchorY = 324;
  config.mode = map_projection::Mode::Horizontal;
  config.horizontalHorizonY = 138.56;
  config.rotationRad = .04;
  const map_projection::Projection rotated(config);
  const map_transform::WorldPoint start = config.worldOrigin;
  const map_transform::WorldPoint end{start.x + 110, start.y + 120};
  const auto flat = [&](auto w) { return rotated.projectWorld(w); };
  int strokes = 0;
  const auto count = [&](auto, auto) { ++strokes; };
  drapeCellSegment(start, end, flat(start), flat(end), flat, count);
  assert(strokes == 1);
  const auto saddle = [&](auto w) {
    const double t = (w.y - start.y) / 120;
    return projectHeight(flat(w), 80 * t * (1 - t));
  };
  strokes = 0;
  drapeCellSegment(start, end, saddle(start), saddle(end), saddle, count);
  assert(strokes > 1 && strokes <= 16);
  auto near = rotated.groundForWorld(
      {config.worldOrigin.x, config.worldOrigin.y - 380});
  auto far = rotated.groundForWorld(config.worldOrigin);
  assert(rotated.clipSegmentToNearPlane(near, far));
  LineSurface nearLines(surface, owners.data(), rotated, 0, 1);
  assert(nearLines.project(grid, rotated.worldForGround(near)).valid);
  near.forward -= .01;
  assert(!nearLines.project(grid, rotated.worldForGround(near)).valid);
}

static void checkLongTerrainLabel() {
  using namespace map_terrain;
  constexpr int size = 594;
  std::vector<uint16_t> pixels(size * size), owners(size * size);
  map_surface::Rgb565Surface surface{pixels.data(), size, size, size};
  Grid grid{};
  map_projection::Config config{};
  config.zoom = 2;
  config.viewportWidth = config.viewportHeight = size;
  config.anchorX = 297;
  config.anchorY = 324;
  config.horizontalHorizonY = 138.56;
  config.worldOrigin = {2048, 2048};
  config.mode = map_projection::Mode::Horizontal;
  const map_projection::Projection camera(config);
  LineSurface lines(surface, owners.data(), camera, 0, 1);
  // Paint the flat cells traversed by a long street that crosses the
  // horizontal camera's depth-scale limit behind the rider.
  for (unsigned y = 14; y <= 18; ++y) {
    const auto id = LineSurface::cellId(0, 16, y);
    SurfacePolygon poly{};
    poly.count = 4;
    const int dx[] = {0, 1, 1, 0}, dy[] = {0, 0, 1, 1};
    for (int i = 0; i < 4; ++i) {
      auto ground = camera.groundForWorld(
          {double((16 + dx[i]) * STEP), double((y + dy[i]) * STEP)});
      ground.forward = std::max(ground.forward, camera.nearPlaneForward());
      const auto corner = camera.projectGround(ground);
      poly.vertices[i] = {int16_t(std::round(corner.x)),
                          int16_t(std::round(corner.y))};
    }
    lines.admit(id, poly, grid);
    assert(drawTintedFace(
        surface, poly, grid, nullptr, 16, y, 0, size, [] { return false; },
        nullptr, owners.data(), id));
  }
  // A long list of index contours behind the camera must never consume the
  // 128 admission slots needed by a visible foreground record.
  assert(!lines.visibleBounds(0, grid, 2100, 1700, 2200, 1800));
  assert(lines.visibleBounds(0, grid, 2100, 2100, 2200, 2200));
  assert(!lines.visibleBounds(0, grid, 4000, 2100, 4096, 2200));
  const auto a = camera.worldForGround({100, -170});
  const auto b = camera.worldForGround({100, 330});
  int road = 1;
  assert(lines.segment(0, grid, a, b, 0xffff, 3, &road, [] { return false; }));
  assert(lines.label(grid, &road, a, b, 80, true).valid);
}

static void checkContinuousTerrainSeams() {
  using namespace map_terrain;
  constexpr int width = 128, height = 64;
  std::vector<uint16_t> rgb(width * height), owners(width * height);
  map_surface::Rgb565Surface surface{rgb.data(), width, height, width};
  map_projection::Config config{};
  config.zoom = 3;
  config.anchorX = .9;
  config.anchorY = 64;
  config.worldOrigin = {3968, 0};
  map_projection::Projection camera(config);
  LineSurface lines(surface, owners.data(), camera, 0, 1);
  Grid west{}, east{};
  east.bx = 1;
  const auto drawCell = [&](unsigned bi, Grid &grid, int cx, int x0, int x1,
                            bool flip) {
    SurfacePolygon poly{{{{int16_t(x0), 0},
                          {int16_t(x1), 0},
                          {int16_t(x1), height},
                          {int16_t(x0), height}}},
                        4};
    if (flip)
      std::reverse(poly.vertices.begin(), poly.vertices.begin() + 4);
    const auto id = LineSurface::cellId(bi, cx, 0);
    lines.admit(id, poly, grid);
    assert(drawTintedFace(
        surface, poly, grid, nullptr, cx, 0, 0, height, [] { return false; },
        nullptr, owners.data(), id));
  };
  drawCell(0, west, 31, 0, 64, false);
  drawCell(1, east, 0, 64, 128, false);
  constexpr uint16_t ink = 0x4321;
  const auto cancel = [] { return false; };
  int road = 1;
  assert(lines.segment(1, east, {4096.4, 15}, {4096.4, 100}, ink, 6, &road,
                       cancel));
  auto row = surface.row(32);
  assert(std::count(row, row + width, ink) == 6);
  // On this side the projected point is 64.7, while the rasterized shared
  // edge truncates to 64. A one-pixel contour still has a surface.
  assert(lines.segment(0, west, {4095.6, 15}, {4095.6, 100}, 0x1234, 1, nullptr,
                       cancel));
  assert(row[65] == 0x1234);
  assert(lines.supportsLabel(64, 32, 30, 12, 0));
  owners[32 * width + 55] = 0;
  assert(!lines.supportsLabel(64, 32, 30, 12, 0));
  owners[32 * width + 55] = LineSurface::cellId(0, 31, 0);
  // A fold changes the polygon winding: the upright name and the road's
  // shoulder must not spill onto the face on the other side.
  drawCell(1, east, 0, 64, 128, true);
  assert(!lines.supportsLabel(64, 32, 30, 12, 0));
  assert(lines.segment(0, west, {4095, 15}, {4095, 100}, 0xabcd, 6, nullptr,
                       cancel));
  assert(row[63] == 0xabcd && row[65] != 0xabcd);
}

static void checkRoundTerrainCrop() {
  using namespace map_terrain;
  constexpr int width = 55, height = 37;
  std::array<uint16_t, width * height> pixels{}, owners{};
  map_surface::Rgb565Surface surface{pixels.data(), width, height, width};
  Grid grid{};
  grid.nodes[0] = {-100, 20, 0};
  grid.nodes[1] = {2450, 250, 0};
  grid.nodes[SIDE] = {1680, 145, 0};
  grid.nodes[SIDE + 1] = {205, 70, 0};
  const SurfacePolygon poly{{{{1, -2, 1, 0, 0}, {54, 0, 1, 1, 0},
                              {51, 35, .8f, 1, 1}, {3, 36, .8f, 0, 1}}}, 4};
  const auto neverCancel = [] { return false; };
  size_t originalFill = 0, croppedFill = 0;
  assert(drawTintedFace(surface, poly, grid, nullptr, 0, 0, -2, height,
                        neverCancel, &originalFill, owners.data(), 17));
  const auto fullPixels = pixels, fullOwners = owners;
  pixels.fill(0);
  owners.fill(0);
  const RoundTerrainCrop circle{27, 18, 14};
  assert(drawTintedFace(surface, poly, grid, nullptr, 0, 0, -2, height,
                        neverCancel, &croppedFill, owners.data(), 17, &circle));
  assert(croppedFill > 0 && croppedFill < originalFill && owners == fullOwners);
  assert(originalFill == faceFillPixels(poly, width, height));
  for (int y = 0; y < height; ++y)
    for (int x = 0; x < width; ++x) {
      const int dx = x - circle.centerX, dy = y - circle.centerY;
      if (dx * dx + dy * dy <= circle.radius * circle.radius)
        assert(pixels[y * width + x] == fullPixels[y * width + x]);
    }

  // An exact boundary, a fractional boundary, and a disjoint negative block.
  assert(sceneCellRange(-4096 + 128, -4096 + 384, -1) == std::make_pair(1, 3));
  assert(sceneCellRange(-4096 + 127.9, -4096 + 384.1, -1) == std::make_pair(0, 4));
  assert(sceneCellRange(0, 120, -2) == std::make_pair(32, 32));
}

int main() {
  checkRoundTerrainCrop();
  // Dense mountain packs keep entire high-priority contours and spend the
  // remaining segments on records that fit. A maximum-size record fits alone.
  std::array<unsigned, 5> contours{200, 100, 50, 5, 1};
  assert(map_terrain::retainContourRecords(contours.data(), contours.size(),
                                           [](unsigned n) { return n; }) == 3);
  assert(contours[0] == 200 && contours[1] == 50 && contours[2] == 5);
  contours = {255, 1, 2, 3, 4};
  assert(map_terrain::retainContourRecords(contours.data(), contours.size(),
                                           [](unsigned n) { return n; }) == 1);

  checkVisibleTerrainStrokes();
  checkLongTerrainLabel();
  checkContinuousTerrainSeams();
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
  assert(firstFaceWithinBudget(farFirst, 100, 100, 250, admitted, neverCancel) == 2u);
  assert(admitted == 200 && farFirst[2].id == 4 && farFirst[3].id == 5);
  assert(firstFaceWithinBudget(farFirst, 100, 100, 400, admitted, neverCancel) == 0u);
  assert(admitted == 400);
  // Off-surface parts of a face do not count against the budget.
  std::vector<BudgetFace> edge{square(-5, 0, 10, 0), square(95, 10, 10, 1),
                               square(200, 20, 10, 2)};
  assert(firstFaceWithinBudget(edge, 100, 100, 100, admitted, neverCancel) == 0u);
  assert(admitted == 100);

  // The budget counts exactly the pixels drawTintedFace fills: a diamond (a
  // cell seen on a diagonal heading) covers about half of its bounding box, a
  // cell folded over itself on steep relief fills both lobes, and faces off
  // or at the edge of the surface count only their visible spans.
  std::vector<uint16_t> budgetPixels(594 * 594);
  map_surface::Rgb565Surface budgetSurface{budgetPixels.data(), 594, 594, 594};
  const Grid flatGrid{};
  const auto filledByDraw = [&](const SurfacePolygon &polygon, int width) {
    map_surface::Rgb565Surface narrow = budgetSurface;
    narrow.width = uint16_t(width);
    const auto box = screenBox(polygon);
    size_t drawn = 0;
    assert(drawTintedFace(narrow, polygon, flatGrid, nullptr, 0, 0, box.minY,
                          box.maxY, neverCancel, &drawn));
    return drawn;
  };
  BudgetFace diamond;
  diamond.polygon.count = 4;
  diamond.polygon.vertices[0] = {50, 0, 1, 0, 0};
  diamond.polygon.vertices[1] = {100, 50, 1, 1, 0};
  diamond.polygon.vertices[2] = {50, 100, 1, 1, 1};
  diamond.polygon.vertices[3] = {0, 50, 1, 0, 1};
  const size_t diamondFill = faceFillPixels(diamond.polygon, 200, 200);
  assert(diamondFill == filledByDraw(diamond.polygon, 200));
  assert(diamondFill > 4800 && diamondFill < 5200);
  assert(faceFillPixels(diamond.polygon, 60, 200) == filledByDraw(diamond.polygon, 60));
  assert(faceFillPixels(diamond.polygon, 60, 200) < diamondFill);
  // A bow tie: the edges cross, so a signed area cancels to nothing while the
  // scanlines fill both triangles.
  BudgetFace folded;
  folded.polygon.count = 4;
  folded.polygon.vertices[0] = {0, 0, 1, 0, 0};
  folded.polygon.vertices[1] = {100, 100, 1, 1, 0};
  folded.polygon.vertices[2] = {100, 0, 1, 1, 1};
  folded.polygon.vertices[3] = {0, 100, 1, 0, 1};
  const size_t foldedFill = faceFillPixels(folded.polygon, 200, 200);
  assert(foldedFill == filledByDraw(folded.polygon, 200));
  assert(foldedFill > 4800 && foldedFill < 5200);
  BudgetFace outside = square(300, 300, 10, 9);
  assert(faceFillPixels(outside.polygon, 200, 200) == 0);
  BudgetFace sliver;
  sliver.polygon.count = 3;
  sliver.polygon.vertices[0] = {10, 10, 1, 0, 0};
  sliver.polygon.vertices[1] = {20, 20, 1, 0, 0};
  sliver.polygon.vertices[2] = {30, 30, 1, 0, 0};
  assert(faceFillPixels(sliver.polygon, 200, 200) == 0);
  std::vector<BudgetFace> diagonal{diamond, diamond};
  assert(firstFaceWithinBudget(diagonal, 200, 200, 2 * diamondFill, admitted, neverCancel) == 0u);
  assert(admitted == 2 * diamondFill);
  // The prepass is the render worker's checkpoint too (review 3DT-005): it
  // checks before every face and inside long spans, and stops when asked.
  {
    size_t checks = 0;
    const auto counting = [&] { ++checks; return false; };
    assert(firstFaceWithinBudget(farFirst, 100, 100, 400, admitted, counting) == 0u);
    assert(checks >= farFirst.size());
    const auto stopNow = [] { return true; };
    assert(!firstFaceWithinBudget(farFirst, 100, 100, 400, admitted, stopNow));
    // A tall face is interrupted inside its spans, not only between faces.
    BudgetFace tall = square(0, 0, 90, 0);
    tall.polygon.vertices[2].y = tall.polygon.vertices[3].y = 500;
    std::vector<BudgetFace> one{tall};
    size_t calls = 0;
    const auto secondCall = [&] { return ++calls >= 2; };
    assert(!firstFaceWithinBudget(one, 600, 600, 1000000, admitted, secondCall));
  }
  // Review probe (3DT-004): every projected horizontal-camera cell near the
  // rider at zoom 1, including folded ones, counts what it fills. The cell
  // with relative corner heights 0, 0, -80, +10 m was counted as 3 pixels by
  // a polygon area while filling 303.
  {
    map_projection::Config probeConfig;
    probeConfig.viewportWidth = probeConfig.viewportHeight = 594;
    probeConfig.anchorX = 297;
    probeConfig.anchorY = 64 + map_projection::birdsEyeAnchorY(466);
    probeConfig.horizontalHorizonY = 64 + .16 * 466;
    probeConfig.zoom = 1;
    probeConfig.mode = map_projection::Mode::Horizontal;
    const map_projection::Projection probe(probeConfig);
    const double pixelsPerMeter = .76 * map_transform::worldToScreenScale(1);
    size_t reviewCell = 0;
    for (int y = 0; y <= 768; y += 128)
      for (int x = -128; x <= 128; x += 128)
        for (int h1 = -80; h1 <= 80; h1 += 10)
          for (int h2 = -80; h2 <= 80; h2 += 10) {
            const int dx[] = {0, 128, 128, 0}, dy[] = {0, 0, 128, 128};
            const int heights[] = {0, 0, h1, h2};
            std::array<TerrainGroundVertex, 4> corners{};
            for (int k = 0; k < 4; ++k)
              corners[k] = {probe.groundForWorld({double(x + dx[k]), double(y + dy[k])}),
                            heights[k] * pixelsPerMeter, float(dx[k] / 128),
                            float(dy[k] / 128)};
            const auto polygon = projectCell(probe, corners);
            if (polygon.count == 0)
              continue;
            const size_t counted = faceFillPixels(polygon, 594, 594);
            assert(counted == filledByDraw(polygon, 594));
            if (x == 128 && y == 256 && h1 == -80 && h2 == 10)
              reviewCell = counted;
          }
    assert(reviewCell == 303);
  }

  // Heights count only where the mesh draws a face: a cell with all four
  // corners. Review case (HT-005): with only the x = 0 column nodes of rows 10
  // and 11 valid, sample() interpolates along that edge although no cell
  // around it is drawn.
  {
    Grid holes{};
    for (auto &node : holes.nodes)
      node.height = NO_DATA;
    holes.nodes[10 * SIDE].height = holes.nodes[11 * SIDE].height = 25;
    for (int x : {5, 6})
      for (int y : {10, 11})
        holes.nodes[y * SIDE + x].height = 25;
    Node value{};
    assert(holes.sample(0, 1345.9, value) && !holes.drawnAt(0, 1345.9));
    // Inside, on every edge and on a corner of the one drawn cell (5, 10).
    assert(holes.drawnAt(5.5 * STEP, 10.5 * STEP));
    assert(holes.drawnAt(5 * STEP, 10.5 * STEP) && holes.drawnAt(6 * STEP, 10.5 * STEP));
    assert(holes.drawnAt(5.5 * STEP, 10 * STEP) && holes.drawnAt(5.5 * STEP, 11 * STEP));
    assert(holes.drawnAt(6 * STEP, 11 * STEP));
    // Next to it, and outside the block.
    assert(!holes.drawnAt(6.5 * STEP, 10.5 * STEP) && !holes.drawnAt(4.5 * STEP, 10.5 * STEP));
    assert(!holes.drawnAt(-1, 10.5 * STEP) && !holes.drawnAt(4097, 10.5 * STEP));
    // A full grid is drawn everywhere, including its far edges.
    const Grid full{};
    assert(full.drawnAt(0, 0) && full.drawnAt(4096, 4096) && full.drawnAt(2048.5, 77));
  }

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
