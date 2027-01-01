// Host replay. The projection is held fixed for one observation.
// Each observation has a new route revision and a centered map at its first
// fix. No LVGL, BLE, physical display or task-scheduling timings are inferred.
#include <array>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>
#include <chrono>
#include "gui/src/guiLayout.hpp"
#include "maps/src/mapPresentation.hpp"
#include "maps/src/mapRouteGeometry.hpp"
#if __has_include("maps/src/mapDetailRaster.hpp")
#include "maps/src/mapDetailRaster.hpp"
#else
#include "maps/src/mapDesignReplay.hpp"
#endif
#include "maps/src/map_projection.hpp"
#include "route_overlay/navigation_visual_style.hpp"
#include "utils/src/line_rasterizer.hpp"
static uint64_t conversions = 0;
#include "extracted.hpp"

using Mode = map_projection::Mode;
void replay(unsigned interval, bool shift, Mode mode, uint16_t window,
            uint8_t zoom = 3, bool smooth = false, bool covered = false) {
  constexpr int w = board::display::width, h = board::display::height;
  constexpr int gutter = board::display::round ? 64 : 96;
  constexpr size_t n = std::size(locations);
  std::vector<uint16_t> color(w * h);
  std::vector<uint8_t> alpha(w * h);
  map_surface::Rgb565A8Surface surface{color.data(), alpha.data(), w, h, w, w};
  map_presentation::Presenter presenter;
  uint64_t elapsed = 0, calls = 0, cleared = 0;
  size_t draws = 0, samples = 0;
#ifdef HAVE_ROUTE_CACHE
  LiveRouteCache cache;
#endif
  std::vector<uint16_t> trialColor(w * h);
  std::vector<uint8_t> trialAlpha(w * h);
  map_surface::Rgb565A8Surface trial{
      trialColor.data(), trialAlpha.data(), w, h, w, w};
  // A building edge intersects the live route as the viewport moves.
  map_building_coverage::Mask<> mask({0, 0, w + 2 * gutter, h + 2 * gutter});
  const int center = w / 2 + gutter;
  if (covered)
    for (int y = 0; y < h + 2 * gutter; ++y)
      mask.paintSpan(y, center - 50, center, true);
#if defined(HAVE_SMOOTH_ROUTE_CACHE)
  const bool useCache = true;
#elif defined(HAVE_ROUTE_CACHE)
  const bool useCache = !smooth;
#else
  const bool useCache = false;
#endif
  for (size_t i = 0; i < n; ++i) {
    RouteSnapshot route;
    route.count = window;
    route.revision = i + 1;
    for (size_t j = 0; j < route.count; ++j)
      route.points[j] = locations[(i + j) % n];
    const auto origin = routeWorldPoint(route.points[0]);
    const auto p = route.points[0], q = route.points[1];
    const auto heading = std::round(
        calcCourse(p.lat / 1e6, p.lon / 1e6, q.lat / 1e6, q.lon / 1e6));
    const auto start = static_cast<uint32_t>(i * 1000);
    map_presentation::Fix fix;
    fix.position = {origin.x, origin.y};
    fix.headingDegrees = heading;
    fix.headingValid = true;
    fix.timestampMs = start;
    fix.speedMetersPerSecond = speed;
    fix.worldUnitsPerMeter =
        map_projection::mercatorScaleForLatitude(p.lat / 1e6);
    presenter.observe(fix, start);
    map_projection::Config cfg;
    cfg.viewportWidth = w + 2 * gutter;
    cfg.viewportHeight = h + 2 * gutter;
    cfg.worldOrigin = origin;
    cfg.zoom = zoom;
    cfg.anchorX = gutter + gui_layout::mapAnchorX(w);
    cfg.anchorY =
        gutter + (mode != Mode::Flat ? map_projection::birdsEyeAnchorY(h)
                                     : gui_layout::mapAnchorY(h));
    cfg.rotationRad = -heading * map_presentation::kPi / 180.0;
    cfg.mode = mode;
    map_projection::Projection projection(cfg);
    map_transform::WorldPoint previous{};
    map_presentation::ScreenPoint priorShift{};
    bool hadDraw = false;
    for (uint32_t t = (interval - start % interval) % interval; t < 1000;
         t += interval) {
      const auto pose = presenter.present(start + t);
      const map_transform::WorldPoint rider{pose.position.x, pose.position.y};
      const auto screen = projection.projectWorld(rider);
      assert(screen.valid);
      using map_transform::quantizePixel;
      const auto offset = shift
                              ? map_presentation::boundedViewportShift(
                                    cfg.viewportWidth, cfg.viewportHeight, w, h,
                                    {double(quantizePixel(cfg.anchorX) -
                                            quantizePixel(screen.x)),
                                     double(quantizePixel(cfg.anchorY) -
                                            quantizePixel(screen.y))},
                                    16, board::display::round)
                              : map_presentation::ScreenPoint{};
      // All signature inputs except pose and integer shift stay fixed for this
      // second.
      const bool moved = offset.x != priorShift.x || offset.y != priorShift.y;
      if (hadDraw && !moved && rider.x == previous.x && rider.y == previous.y)
        continue;
      ++samples;
      RoutePresentationTransform transform;
      transform.inputPivotX = cfg.anchorX;
      transform.inputPivotY = cfg.anchorY;
      transform.outputPivotX = cfg.anchorX - gutter + offset.x;
      transform.outputPivotY = cfg.anchorY - gutter + offset.y;
      map_building_coverage::RouteOcclusion occlusion{};
      if (covered)
        occlusion = {mask.view(), gutter, int(offset.x), int(offset.y)};
      conversions = 0;
      const auto begin = std::chrono::steady_clock::now();
#ifdef HAVE_ROUTE_CACHE
      if (useCache) {
        const auto action = cache.prepare(route, projection, 15, rider, transform,
                                          route.revision, hadDraw && !moved);
        assert(action != LiveRouteCache::Action::Direct);
        if (!hadDraw || moved)
          assert(action == LiveRouteCache::Action::Paint);
        if (action == LiveRouteCache::Action::Paint) {
          ++draws;
#ifdef HAVE_BOUNDED_CLEAR
          cleared += cache.clearPreviousAlpha(surface);
#else
          surface.clearAlpha();
          cleared += w * h;
#endif
#ifdef HAVE_SMOOTH_ROUTE_CACHE
          cache.draw(surface, smooth, occlusion);
#else
          cache.draw(surface);
#endif
        }
      } else
#endif
      {
        ++draws;
        surface.clearAlpha();
        cleared += w * h;
        drawSnapshot(route, surface, projection, 15, &rider, &transform, smooth,
                     occlusion);
      }
      elapsed += std::chrono::duration_cast<std::chrono::nanoseconds>(
                     std::chrono::steady_clock::now() - begin)
                     .count();
      calls += conversions;
      trial.clearAlpha();
      drawSnapshot(route, trial, projection, 15, &rider, &transform, smooth, occlusion);
      assert(color == trialColor && alpha == trialAlpha);
      assert(std::find(alpha.begin(), alpha.end(), 255) != alpha.end());
      previous = rider;
      priorShift = offset;
      hadDraw = true;
    }
  }
  if (useCache) {
    assert(calls == window * n);
    if (zoom == 3 && interval == 30)
      assert(draws < samples / 3);
  } else {
    assert(draws == samples);
  }
  if (smooth)
    printf("smooth mask=%d ", covered);
  printf("%s %s %s points=%u zoom=%u interval_ms=%u samples=%zu draws=%zu "
         "conversions=%llu clear_bytes=%llu host_us=%llu\n",
         board::identity::target,
         mode == Mode::Parallel
             ? "parallel"
             : (mode == Mode::BirdsEye ? "birds-eye" : "flat"),
         shift ? "moving" : "fixed", window, zoom, interval, samples, draws,
         (unsigned long long)calls, (unsigned long long)cleared,
         (unsigned long long)(elapsed / 1000));
}

#ifdef HAVE_ROUTE_CACHE
void checkInvalidation() {
  using Action = LiveRouteCache::Action;
  LiveRouteCache cache;
  RouteSnapshot route;
  route.count = route.points.size();
  for (size_t i = 0; i < route.count; ++i)
    route.points[i] = locations[i % std::size(locations)];
  map_projection::Config cfg;
  cfg.viewportWidth = cfg.viewportHeight = 128;
  cfg.anchorX = cfg.anchorY = 64;
  cfg.worldOrigin = routeWorldPoint(route.points[0]);
  map_projection::Projection projection(cfg);
  // Off-route rider and maximum window exercise the extra anchor.
  auto rider = cfg.worldOrigin;
  rider.x += 0.1;
  RoutePresentationTransform transform;
  std::array<uint16_t, 128 * 128> rgb{};
  std::array<uint8_t, 128 * 128> alpha{};
  map_surface::Rgb565A8Surface layer{rgb.data(), alpha.data(), 128,
                                     128,        128,          128};
  const auto update = [&](uint64_t scene, bool valid, bool hasTrack = false) {
    const auto action =
        cache.prepare(route, projection, 15, rider, transform, scene, valid, hasTrack);
    if (action == Action::Paint) {
#ifdef HAVE_BOUNDED_CLEAR
      cache.clearPreviousAlpha(layer);
#else
      layer.clearAlpha();
#endif
#ifdef HAVE_SMOOTH_ROUTE_CACHE
      cache.draw(layer, false, {});
#else
      cache.draw(layer);
#endif
    }
    return action;
  };
  assert(update(1, true) == Action::Paint);
  assert(update(1, true) == Action::Reuse);
#ifdef HAVE_BOUNDED_CLEAR
  auto replacement = layer;
  auto other = alpha;
  other.fill(123);
  replacement.alpha = other.data();
  assert(cache.clearPreviousAlpha(replacement) == other.size());
  assert(std::all_of(other.begin(), other.end(), [](auto a) { return a == 0; }));
  alpha.fill(123);
  assert(update(1, false) == Action::Paint);
  assert(std::find(alpha.begin(), alpha.end(), 123) == alpha.end());
#endif
  // An RTK1 detour must invalidate even an otherwise identical scene. After
  // clearing the track the first paint erases it before reuse can resume.
  assert(update(1, true, true) == Action::Direct);
  assert(update(1, true) == Action::Paint);
  assert(update(1, true) == Action::Reuse);
  assert(update(1, false) == Action::Paint);
  assert(update(2, true) == Action::Paint);
  ++route.revision;
  assert(update(2, true) == Action::Paint);
  transform.raiseForElevation = [](const void *, map_transform::WorldPoint,
                                   map_projection::ProjectedPoint point) {
    return point;
  };
  assert(update(2, true) == Action::Direct);
  transform.raiseForElevation = nullptr;
  assert(update(2, true) == Action::Paint);
  cache.invalidate();
  assert(update(2, true) == Action::Paint);
}
#endif

int main(int argc, char **) {
#ifdef HAVE_ROUTE_CACHE
  checkInvalidation();
#endif
  for (bool covered : {false, true})
    replay(30, board::display::navigationMapMotion, Mode::Flat, 30, 3, true,
           covered);
  if (argc == 1) {
    replay(30, false, Mode::Flat, 30);
    return 0;
  }
  for (auto window : {30u, 40u})
    for (auto interval : {30u, 60u, 120u}) {
      replay(interval, false, Mode::Flat, window);
      if constexpr (board::display::navigationMapMotion) {
        replay(interval, true, Mode::Flat, window);
        replay(interval, true, Mode::Parallel, window);
      } else
        replay(interval, false, Mode::BirdsEye, window);
    }
  for (auto zoom : {1u, 2u, 4u, 5u}) {
    replay(30, false, Mode::Flat, 30, zoom);
    if constexpr (board::display::navigationMapMotion)
      replay(30, true, Mode::Parallel, 30, zoom);
    else
      replay(30, false, Mode::BirdsEye, 30, zoom);
  }
}
