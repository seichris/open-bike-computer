#include "../../lib/maps/src/mapLabelRasterizer.hpp"
#include "../../lib/maps/src/mapDetailRaster.hpp"
#include "../../lib/maps/src/mapRoadRaster.hpp"

#include <array>
#include <cassert>
#include <cstdint>
#include <iostream>
#include <random>

namespace {

uint32_t fnv1a(const uint16_t *pixels, size_t count) {
  uint32_t value = 2166136261U;
  for (size_t index = 0; index < count; ++index) {
    value ^= pixels[index] & 0xffU;
    value *= 16777619U;
    value ^= pixels[index] >> 8U;
    value *= 16777619U;
  }
  return value;
}

void checkClippedStrokes() {
  constexpr int width = 74;
  constexpr int height = 59;
  constexpr int stride = 79;
  std::array<uint16_t, stride * height> reference{};
  std::array<uint16_t, stride * height> fast{};
  for (size_t index = 0; index < reference.size(); ++index)
    reference[index] = fast[index] = uint16_t(index * 107U);
  const map_surface::Rgb565Surface surface{fast.data(), width, height, stride};
  const auto check = [&](float x0, float y0, float x1, float y1, float diameter,
                         uint16_t color) {
    map_detail_raster::stroke(width, height, x0, y0, x1, y1, diameter,
                              [&](int x, int y, uint8_t alpha) {
      auto &pixel = reference[y * stride + x];
      pixel = map_label_rasterizer::blendRgb565(pixel, color, alpha);
    });
    map_detail_raster::smoothLine(surface, x0, y0, x1, y1, diameter, color);
    assert(reference == fast);
  };

  // Caps near the screen edge, crossing the whole raster, and long segments
  // that miss a corner even though their unpadded bounds overlap.
  check(-4.1f, 23.5f, -4.1f, 23.5f, 9.f, 0x2222);
  check(-20.f, 60.f, 71.f, 60.f, 6.6f, 0xf3ff);
  check(32.f, -8192.f, 46.f, 8192.f, 19.f, 0x591f);
  check(-16000.f, -500.f, 250.f, 70.f, 26.6f, 0x711f);
  check(-65.3f, 100.f, 26.f, -94.3f, 4.4f, 0x177f);
  check(2.f, 0.f, 42.f, 1.e-40f, 12.f, 0xb7bf);

  std::mt19937 generator(27291);
  std::uniform_real_distribution<float> coordinate(-160.f, 225.f);
  std::uniform_real_distribution<float> longCoordinate(-8000.f, 8000.f);
  std::uniform_real_distribution<float> diameter(0.75f, 26.6f);
  for (unsigned index = 0; index < 12000; ++index) {
    float x0 = coordinate(generator);
    float y0 = coordinate(generator);
    float x1 = coordinate(generator);
    float y1 = coordinate(generator);
    switch (index & 7U) {
    case 0: x1 = x0; break;
    case 1: y1 = y0; break;
    case 2: x1 = x0; y1 = y0; break;
    case 3:
      x0 = longCoordinate(generator);
      x1 = longCoordinate(generator);
      y0 = longCoordinate(generator);
      y1 = longCoordinate(generator);
      break;
    }
    check(x0, y0, x1, y1, diameter(generator), uint16_t(generator()));
  }
}

void checkTightStreetBounds() {
  constexpr int width = 74;
  constexpr int height = 59;
  constexpr int stride = 79;
  constexpr uint16_t color = 0x5a63;
  constexpr std::array<std::array<float, 4>, 8> segments{{
      {{10.3f, -40.7f, 90.1f, 120.9f}},
      {{90.f, 70.f, -30.f, -10.f}},
      {{0.f, 0.f, 64.f, 16.f}},
      {{0.f, 0.f, 16.f, 64.f}},
      {{0.f, 0.f, 64.001f, 16.f}},
      {{0.f, 0.f, 15.999f, 64.f}},
      {{-8192.f, -8192.f, 8192.f, 8192.f}},
      {{8000.f, -8192.f, -8000.f, 8000.f}},
  }};
  std::array<uint16_t, stride * height> reference{};
  std::array<uint16_t, stride * height> tightened{};
  const map_surface::Rgb565Surface original{reference.data(), width, height, stride};
  const map_surface::Rgb565Surface candidate{tightened.data(), width, height, stride};
  for (const auto &segment : segments) {
    const auto [x0, y0, x1, y1] = segment;
    for (uint8_t fillWidth = 1; fillWidth <= 24; ++fillWidth) {
      for (bool casing : {false, true}) {
        for (size_t index = 0; index < reference.size(); ++index)
          reference[index] = tightened[index] = uint16_t(index * 107U);
        map_detail_raster::smoothLine(original, x0, y0, x1, y1,
                                     fillWidth + (casing ? 2.6f : 0.f), color);
        map_road_raster::drawStreet(candidate, x0, y0, x1, y1, fillWidth, color, casing);
        assert(tightened == reference);
      }
    }
  }
}

void checkLargerFacadeWindows() {
  constexpr int width = 40;
  constexpr int height = 32;
  constexpr uint16_t wallColor = 0xB596;
  std::array<uint16_t, width * height> pixels;
  pixels.fill(wallColor);
  const map_surface::Rgb565Surface surface{pixels.data(), width, height, width};
  struct Point { int x, y; };
  std::array<Point, 4> wall{{{8, 24}, {32, 24}, {32, 8}, {8, 8}}};
  const uint16_t shade = map_label_rasterizer::blendRgb565(wallColor, 0, 3);

  assert(map_detail_raster::drawWindows(surface, wall, wallColor) == 3);
  assert(std::count(pixels.begin(), pixels.end(), shade) == 3 * 5 * 6);

  // An adjacent face can have exactly the same color. Its pixels still
  // cannot receive a window from this sloped face, in either winding.
  wall = {{{8, 24}, {32, 16}, {32, 8}, {8, 16}}};
  for (int winding = 0; winding < 2; ++winding) {
    pixels.fill(wallColor);
    assert(map_detail_raster::drawWindows(surface, wall, wallColor) == 3);
    for (int y = 0; y < height; ++y) {
      for (int x = 0; x < width; ++x) {
        if (surface.row(y)[x] == shade)
          assert(x >= 8 && x <= 32 && 56 <= 3 * y + x && 3 * y + x <= 80);
      }
    }
    std::swap(wall[0], wall[1]);
    std::swap(wall[2], wall[3]);
  }
}

void checkRouteOcclusion() {
  constexpr int width = 32;
  constexpr int height = 24;
  constexpr int y = 12;
  constexpr uint16_t blue = 0x041f;
  std::array<uint16_t, width * height> color{};
  std::array<uint8_t, width * height> opacity{};
  const map_surface::Rgb565A8Surface surface{
      color.data(), opacity.data(), width, height, width, width};
  map_building_coverage::Mask<> mask({0, 0, width, height});
  mask.paintSpan(y, 12, 19, true);
  map_detail_raster::smoothRoute(surface, 4.f, float(y), 28.f, float(y),
                                14.f, blue, {mask.view(), 0});
  assert(opacity[y * width + 8] == 255 && color[y * width + 8] == blue);
  assert(opacity[y * width + 15] == 51 && color[y * width + 15] == blue);
  assert(opacity[y * width + 24] == 255 && color[y * width + 24] == blue);

  constexpr int shiftX = 5;
  constexpr int shiftY = -3;
  constexpr int shiftedY = y + shiftY;
  surface.clearAlpha();
  map_detail_raster::smoothRoute(
      surface, 4.f, float(shiftedY), 28.f, float(shiftedY), 14.f, blue,
      {mask.view(), 0, shiftX, shiftY});
  assert(opacity[shiftedY * width + 14] == 255);
  assert(opacity[shiftedY * width + 20] == 51);
  assert(opacity[shiftedY * width + 25] == 255);

  // A street letter and its outline both occlude the route, as do buildings.
  constexpr uint8_t fill[] = {15, 0};
  constexpr uint8_t halo[] = {0, 3};
  const map_label_rasterizer::GlyphCoverage glyphCoverage{
      &mask, [](void *state, int32_t x, int32_t row) {
        static_cast<map_building_coverage::Mask<> *>(state)->paintSpan(row, x, x + 1, true);
      }};
  for (uint8_t pass = 0; pass < 2; ++pass)
    assert(map_label_rasterizer::drawGlyphPass(
        color.data(), width, height, width, fill, halo, 2, 1, 0, 0, {24, y},
        pass, 0xffff, 0, nullptr, glyphCoverage));

  std::array<uint8_t, width * height / 2> ink{};
  std::array<map_detail_raster::RouteInkRow, height> rows{};
  for (int segment = 0; segment < 2; ++segment)
    map_detail_raster::accumulateRouteInk(ink.data(), width, height, 4, y, 28, y, 14, rows.data());
  const auto base = color;
  std::array<uint16_t, width * height> underlay{};
  map_detail_raster::compositeRouteInk(
      {color.data(), width, height, width}, ink.data(), blue, {mask.view()}, rows.data(),
      [&](size_t index, uint16_t original) { underlay[index] = original; });
  for (int x : {15, 24, 25}) {
    const size_t index = y * width + x;
    assert(color[index] == map_label_rasterizer::blendRgb565(base[index], blue, 3));
    assert(underlay[index] == base[index]);
  }
  assert(color[y * width + 8] == blue);
}

} // namespace

int main() {
  checkClippedStrokes();
  checkTightStreetBounds();
  checkLargerFacadeWindows();
  checkRouteOcclusion();
  // Odd width, clipped caps, repeated joins and separate intervals. The
  // unused high nibble at the right edge must never produce a saved pixel.
  {
    constexpr int width = 73, height = 37, stride = (width + 1) / 2;
    std::array<uint8_t, height * stride> ink{};
    std::array<map_detail_raster::RouteInkRow, height> rows{};
    for (int x : {-2, 70, 0})
      map_detail_raster::accumulateRouteInk(ink.data(), width, height,
                                           x, 12, x + 5, 15, 5, rows.data());
    assert(rows[0].end == 0 && rows[12].begin == 0 && rows[12].end == stride);
    std::array<uint16_t, width * height> pixels{};
    std::array<bool, width * height> saved{};
    map_detail_raster::compositeRouteInk(
        {pixels.data(), width, height, width}, ink.data(), 0xffff, {}, rows.data(),
        [&](size_t i, uint16_t) {
          assert(i < saved.size() && !saved[i]);
          saved[i] = true;
        });
    for (int y = 0; y < height; ++y)
      for (int x = 0; x < width; ++x)
        assert(saved[y * width + x] ==
               (((ink[y * stride + x / 2] >> (4 * (x % 2))) & 15) != 0));
  }
  using namespace map_label_rasterizer;
  assert(blendRgb565(0x0000, 0xffff, 0) == 0x0000);
  assert(blendRgb565(0x0000, 0xffff, 15) == 0xffff);
  assert(project26_6(64, -128, {}).x == 1);
  assert(project26_6(64, -128, {}).y == -2);

  std::array<uint16_t, 81> pixels{};
  pixels.fill(0x4208);
  const std::array<uint8_t, 9> fill = {0, 0, 0, 0, 15, 0, 0, 0, 0};
  const std::array<uint8_t, 9> distance = {3, 3, 3, 3, 0, 3, 3, 3, 3};
  const TransformQ15 identity{4, 4, kQ15One, 0};
  assert(drawGlyphPass(pixels.data(), 9, 9, 9, fill.data(), distance.data(),
                       3, 3, -64, -64, identity, 0, 0xffff, 0x0000));
  assert(drawGlyphPass(pixels.data(), 9, 9, 9, fill.data(), distance.data(),
                       3, 3, -64, -64, identity, 1, 0xffff, 0x0000));
  for (int y = 3; y <= 5; ++y) {
    for (int x = 3; x <= 5; ++x)
      assert(pixels[y * 9 + x] == (x == 4 && y == 4 ? 0xffff : 0x0000));
  }
  const uint32_t checksum = fnv1a(pixels.data(), pixels.size());
  std::cout << "label raster checksum=" << checksum << "\n";
  assert(checksum == 2180876963U);

  uint16_t transparentBlendColor = 0;
  uint8_t transparentBlendAlpha = 0;
  blendRgb565A8(transparentBlendColor, transparentBlendAlpha, 0xffff, 8);
  assert(transparentBlendColor == 0xffff);
  assert(transparentBlendAlpha == 136);
  uint16_t opaqueBlendColor = 0x001f;
  const uint16_t expectedOpaqueBlend =
      blendRgb565(opaqueBlendColor, 0xffff, 8);
  uint8_t opaqueBlendAlpha = 255;
  blendRgb565A8(opaqueBlendColor, opaqueBlendAlpha, 0xffff, 8);
  assert(opaqueBlendColor == expectedOpaqueBlend);
  assert(opaqueBlendAlpha == 255);

  std::array<uint16_t, 81> overlayColors{};
  std::array<uint8_t, 81> overlayAlpha{};
  assert(drawGlyphPassRgb565A8(
      overlayColors.data(), overlayAlpha.data(), 9, 9, 9, 9, fill.data(),
      distance.data(), 3, 3, -64, -64, identity, 0, 0x0000, 0xffff));
  assert(drawGlyphPassRgb565A8(
      overlayColors.data(), overlayAlpha.data(), 9, 9, 9, 9, fill.data(),
      distance.data(), 3, 3, -64, -64, identity, 1, 0x0000, 0xffff));
  for (int y = 3; y <= 5; ++y) {
    for (int x = 3; x <= 5; ++x) {
      const size_t index = static_cast<size_t>(y) * 9 + x;
      assert(overlayAlpha[index] == 255);
      assert(overlayColors[index] ==
             (x == 4 && y == 4 ? 0x0000 : 0xffff));
    }
  }
  overlayColors[0] = 0x1234;
  overlayColors[1] = 0x4321;
  overlayColors[2] = 0x1234;
  overlayAlpha[0] = 0;
  overlayAlpha[1] = 7;
  overlayAlpha[2] = 12;
  assert(makeColorOpaque(overlayColors.data(), overlayAlpha.data(), 3, 1, 3,
                         3, 0x1234) == 2);
  assert(overlayAlpha[0] == 255);
  assert(overlayAlpha[1] == 7);
  assert(overlayAlpha[2] == 255);
  return 0;
}
