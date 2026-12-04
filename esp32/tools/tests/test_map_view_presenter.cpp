#include "../../lib/maps/src/mapViewPresenter.hpp"
#include "../../lib/maps/src/map_projection.hpp"
#include "../../lib/utils/src/mapPinchZoom.hpp"

#include <cassert>
#include <cmath>
#include <cstdio>
#include <initializer_list>

using namespace map_view_presenter;
using map_transform::WorldPoint;

namespace {

// The 1.75-inch round panel: a 466 px tile and a full-height map viewport.
constexpr double kTile = 466.0;
constexpr double kViewAnchorX = 233.0;
constexpr double kViewAnchorY = 261.0; // off-centre on purpose

void assertNear(double actual, double expected, double tolerance) {
  if (std::fabs(actual - expected) > tolerance) {
    std::fprintf(stderr, "expected %.6f, got %.6f (tolerance %.6f)\n",
                 expected, actual, tolerance);
    assert(false);
  }
}

Raster makeRaster(uint32_t sequence, WorldPoint center, uint8_t zoom,
                  bool follow, double overscan = 64.0, double rotation = 0.0) {
  Raster raster;
  raster.sequence = sequence;
  raster.center = center;
  raster.zoom = zoom;
  raster.rotationRad = rotation;
  raster.width = kTile + 2.0 * overscan;
  raster.height = kTile + 2.0 * overscan;
  raster.anchor = {overscan + kViewAnchorX, overscan + kViewAnchorY};
  raster.rest = {-overscan, -overscan};
  raster.follow = follow;
  return raster;
}

Presenter makePresenter(const Raster &raster, const Camera &requested) {
  Presenter presenter;
  presenter.setPanel(panelFor(kTile, kTile, true));
  assert(presenter.evaluate(raster, requested) == Verdict::Present);
  presenter.accept(raster, requested, 0);
  return presenter;
}

// Where a world point is on the tile, through the one snapshot everything
// drawn over the map reads.
ScreenPoint onScreen(const Presenter &presenter, WorldPoint world) {
  const Snapshot view = presenter.snapshot();
  return view.placement.toScreen(presenter.raster().project(world));
}

WorldPoint worldUnder(const Presenter &presenter, ScreenPoint screen) {
  const Snapshot view = presenter.snapshot();
  return presenter.raster().unproject(view.placement.toRaster(screen));
}

bool panelCovered(const Presenter &presenter) {
  return covers(presenter.snapshot().placement, presenter.raster(),
                panelFor(kTile, kTile, true));
}

void testRasterAgreesWithTheRenderersProjection() {
  for (uint8_t zoom = 1; zoom <= 5; ++zoom) {
    for (double rotation : {0.0, 0.7, -2.1}) {
      const Raster raster =
          makeRaster(1, {120000.0, -45000.0}, zoom, false, 96.0, rotation);
      map_projection::Config config;
      config.viewportWidth = static_cast<uint16_t>(raster.width);
      config.viewportHeight = static_cast<uint16_t>(raster.height);
      config.worldOrigin = raster.center;
      config.zoom = zoom;
      config.rotationRad = rotation;
      config.anchorX = raster.anchor.x;
      config.anchorY = raster.anchor.y;
      config.mode = map_projection::Mode::Flat;
      const map_projection::Projection projection(config);
      for (const WorldPoint world :
           {WorldPoint{120000.0, -45000.0}, WorldPoint{120350.5, -45210.25},
            WorldPoint{119420.0, -44100.0}}) {
        const auto expected = projection.projectWorld(world);
        const ScreenPoint actual = raster.project(world);
        assert(expected.valid);
        assertNear(actual.x, expected.x, 1e-6);
        assertNear(actual.y, expected.y, 1e-6);
        const WorldPoint back = raster.unproject(actual);
        assertNear(back.x, world.x, 1e-6);
        assertNear(back.y, world.y, 1e-6);
      }
    }
  }
}

void testRestIsTheIdentityCrop() {
  const Raster raster = makeRaster(7, {5000.0, 9000.0}, 3, true);
  Presenter presenter = makePresenter(raster, {{}, 3, true});
  const Snapshot view = presenter.sample(1000);
  assert(view.phase == Phase::Rest && view.identity && view.hasRaster);
  assert(!presenter.engaged() && !presenter.fingerDown());
  assertNear(view.placement.scale, 1.0, 0.0);
  assertNear(view.placement.offset.x, -64.0, 0.0);
  assertNear(view.placement.offset.y, -64.0, 0.0);
  assertNear(view.effectiveScale, 0.5, 1e-12);
  assert(view.rasterSequence == 7 && view.rasterZoom == 3);

  // A newer stable-camera frame at rest is simply shown as rendered.
  const Raster next = makeRaster(8, {5040.0, 9010.0}, 3, true, 80.0);
  assert(presenter.evaluate(next, {{}, 3, true}) == Verdict::Present);
  presenter.accept(next, {{}, 3, true}, 1100);
  const Snapshot after = presenter.snapshot();
  assert(after.identity && after.rasterSequence == 8);
  assertNear(after.placement.offset.x, -80.0, 0.0);
  const ImageTransform image =
      imageTransformFor(after.placement, presenter.raster(), after.focal);
  assert(image.scale == 256 && image.left == -80 && image.top == -80);
}

// The reported fault: a spread from zoom 3 commits zoom 2. The old frame
// must stay at the released scale until the zoom 2 raster replaces it, and
// that swap must not move the picture.
void testPinchPublicationKeepsAnOffCentreFocalPoint() {
  const Raster old = makeRaster(10, {40000.0, 70000.0}, 3, false);
  Presenter presenter = makePresenter(old, {old.center, 3, false});

  const ScreenPoint firstTouch{150.0, 320.0};
  const ScreenPoint release{170.0, 300.0};
  const WorldPoint marker{40180.0, 70090.0};
  const WorldPoint touched = worldUnder(presenter, firstTouch);

  assert(presenter.beginPinch(firstTouch, false, 100));
  assert(presenter.fingerDown());
  // Beginning a gesture moves nothing.
  assertNear(presenter.snapshot().placement.scale, 1.0, 0.0);
  presenter.updatePinch(1.4, {160.0, 310.0});
  presenter.updatePinch(2.035, release);
  // The touched world point follows the fingers.
  const ScreenPoint underFingers = onScreen(presenter, touched);
  assertNear(underFingers.x, release.x, 1e-6);
  assertNear(underFingers.y, release.y, 1e-6);

  const Snapshot atRelease = presenter.snapshot();
  const ScreenPoint markerAtRelease = onScreen(presenter, marker);
  assertNear(atRelease.effectiveScale, 0.5 * 2.035, 0.5 * (0.5 / 256.0) + 1e-9);

  const Camera requested = presenter.endPinch(2.035, release, 400);
  assert(requested.zoom == 2 && !requested.follow);
  assert(presenter.phase() == Phase::Awaiting);

  // Release keeps the picture: no return to 1x at the old zoom, at release
  // or at any tick while the zoom 2 raster is still being rendered.
  for (uint32_t now = 400; now <= 2400; now += 30) {
    const Snapshot waiting = presenter.sample(now);
    assert(waiting.phase == Phase::Awaiting && !waiting.identity);
    assert(waiting.rasterSequence == 10 && waiting.rasterZoom == 3);
    assertNear(waiting.placement.scale, atRelease.placement.scale, 0.0);
    assertNear(waiting.placement.offset.x, atRelease.placement.offset.x, 0.0);
    assertNear(waiting.placement.offset.y, atRelease.placement.offset.y, 0.0);
    assert(waiting.effectiveScale > 1.0);
    assert(panelCovered(presenter));
  }

  // The zoom 2 raster arrives, rendered around the requested centre.
  const Raster fresh = makeRaster(11, requested.center, 2, false);
  assert(presenter.evaluate(fresh, requested) == Verdict::Present);
  presenter.accept(fresh, requested, 2430);
  const Snapshot swapped = presenter.snapshot();
  assert(swapped.rasterSequence == 11 && swapped.rasterZoom == 2);
  assert(swapped.phase == Phase::Easing && !swapped.identity);
  // Same effective scale (to one 1/256 image-scale step) ...
  assertNear(swapped.effectiveScale / atRelease.effectiveScale, 1.0, 0.004);
  // ... the same world point under the fingers ...
  const ScreenPoint heldAfterSwap = onScreen(presenter, touched);
  assertNear(heldAfterSwap.x, release.x, 1e-6);
  assertNear(heldAfterSwap.y, release.y, 1e-6);
  // ... and the rider marker where it was, in the same update.
  const ScreenPoint markerAfterSwap = onScreen(presenter, marker);
  assertNear(markerAfterSwap.x, markerAtRelease.x, 1.0);
  assertNear(markerAfterSwap.y, markerAtRelease.y, 1.0);
  assert(panelCovered(presenter));

  // Then the residual eases out: scale only falls, and ends at identity.
  double previousScale = swapped.placement.scale;
  for (uint32_t now = 2460; now < 2430 + kEaseDurationMs; now += 30) {
    const Snapshot easing = presenter.sample(now);
    assert(easing.phase == Phase::Easing);
    assert(easing.placement.scale <= previousScale + 1e-12);
    assert(easing.placement.scale >= 1.0);
    assert(panelCovered(presenter));
    const ScreenPoint held = onScreen(presenter, touched);
    assertNear(held.x, release.x, 1.5);
    assertNear(held.y, release.y, 1.5);
    previousScale = easing.placement.scale;
  }
  const Snapshot settled = presenter.sample(2430 + kEaseDurationMs);
  assert(settled.phase == Phase::Rest && settled.identity);
  assertNear(settled.effectiveScale, 1.0, 1e-12);
  const ScreenPoint finalTouch = onScreen(presenter, touched);
  assertNear(finalTouch.x, release.x, 1.0);
  assertNear(finalTouch.y, release.y, 1.0);
}

// A job submitted before the gesture can finish after it. It is at the
// requested zoom and semantically current, but drawn around another centre.
void testCompatibleEarlierJobIsRebasedOnItsOwnCamera() {
  const Raster shown = makeRaster(20, {10000.0, 20000.0}, 2, true);
  Presenter presenter = makePresenter(shown, {{}, 2, true});

  assert(presenter.beginPan(0));
  presenter.updatePan({40.0, -12.0});
  const Camera requested = presenter.endPan({40.0, -12.0}, 2, 50);
  assert(!requested.follow && requested.zoom == 2);
  assertNear(requested.center.x, 10040.0, 0.5);
  assertNear(requested.center.y, 20012.0, 0.5);
  assert(presenter.phase() == Phase::Awaiting);
  const WorldPoint centreOfPanel = worldUnder(presenter, {233.0, 233.0});

  // The follow job from before the pan: 5 px further along the ride.
  const Raster earlier = makeRaster(21, {10005.0, 20003.0}, 2, true);
  assert(!matches(earlier, requested));
  assert(presenter.evaluate(earlier, requested) == Verdict::Present);
  presenter.accept(earlier, requested, 80);
  // It is on screen, drawn from its own centre, and nothing moved or began
  // gliding back toward the camera it was rendered for.
  assert(presenter.snapshot().rasterSequence == 21);
  assert(presenter.phase() == Phase::Awaiting);
  for (uint32_t now = 80; now <= 600; now += 40) {
    (void)presenter.sample(now);
    const WorldPoint still = worldUnder(presenter, {233.0, 233.0});
    assertNear(still.x, centreOfPanel.x, 1e-6);
    assertNear(still.y, centreOfPanel.y, 1e-6);
    assert(panelCovered(presenter));
  }

  // The raster for the panned camera needs no residual at all.
  const Raster panned = makeRaster(22, requested.center, 2, false);
  assert(presenter.evaluate(panned, requested) == Verdict::Present);
  presenter.accept(panned, requested, 640);
  const Snapshot settled = presenter.snapshot();
  assert(settled.phase == Phase::Rest && settled.identity);
  const WorldPoint finalCentre = worldUnder(presenter, {233.0, 233.0});
  assertNear(finalCentre.x, centreOfPanel.x, 0.5);
  assertNear(finalCentre.y, centreOfPanel.y, 0.5);
}

void testEarlierJobThatCannotCoverIsDeferred() {
  const Raster shown = makeRaster(30, {10000.0, 20000.0}, 2, true);
  Presenter presenter = makePresenter(shown, {{}, 2, true});
  assert(presenter.beginPan(0));
  const Camera requested = presenter.endPan({60.0, 0.0}, 2, 50);
  const Snapshot held = presenter.snapshot();

  // Rendered 30 px the other way: 90 px from the held view, more than its
  // 64 px of spare raster. Showing it would uncover the panel's edge.
  const Raster behind = makeRaster(31, {9970.0, 20000.0}, 2, true);
  assert(presenter.evaluate(behind, requested) == Verdict::Defer);
  const Snapshot after = presenter.sample(90);
  assert(after.rasterSequence == 30 && after.phase == Phase::Awaiting);
  assertNear(after.placement.offset.x, held.placement.offset.x, 0.0);

  // The raster for the requested camera is always eligible.
  const Raster wanted = makeRaster(32, requested.center, 2, false);
  assert(presenter.evaluate(wanted, requested) == Verdict::Present);
}

void testPanIsBoundedButKeepsItsFullIntent() {
  const Raster shown = makeRaster(40, {10000.0, 20000.0}, 2, false);
  Presenter presenter = makePresenter(shown, {shown.center, 2, false});
  const Panel panel = panelFor(kTile, kTile, true);

  assert(presenter.beginPan(0));
  for (double drag = 20.0; drag <= 200.0; drag += 20.0) {
    presenter.updatePan({drag, 0.0});
    assert(panelCovered(presenter));
  }
  // 64 px of spare raster, less the one-pixel margin.
  const Snapshot atEdge = presenter.snapshot();
  assertNear(atEdge.placement.offset.x, -64.0 - 63.0, 1e-9);
  assert(covers(atEdge.placement, presenter.raster(), panel,
                kCoverageMarginPixels));

  // Reversing at the edge answers the next sample rather than first paying
  // back 137 px of drag the picture never showed.
  presenter.updatePan({190.0, 0.0});
  assertNear(presenter.snapshot().placement.offset.x, -64.0 - 53.0, 1e-9);

  // The camera asked for is the whole drag.
  const Camera requested = presenter.endPan({200.0, 30.0}, 2, 300);
  assertNear(requested.center.x, 10200.0, 0.5);
  assertNear(requested.center.y, 19970.0, 0.5);
  assert(presenter.phase() == Phase::Awaiting);

  // Its raster cannot continue the held picture (it lacks those pixels), so
  // it is shown at its own nearest covered position and eases the rest.
  const ScreenPoint held = onScreen(presenter, shown.center);
  assertNear(held.x, kViewAnchorX - 63.0, 1e-6);
  assertNear(held.y, kViewAnchorY - 30.0, 1e-6);
  const Raster wanted = makeRaster(41, requested.center, 2, false);
  assert(presenter.evaluate(wanted, requested) == Verdict::Present);
  presenter.accept(wanted, requested, 700);
  assert(presenter.phase() == Phase::Easing);
  assert(panelCovered(presenter));
  // 200 px asked for: 63 were shown and the new raster reaches 63 back from
  // its own rest, so the swap moves the picture by the other 74 and no more.
  const ScreenPoint swapped = onScreen(presenter, shown.center);
  assertNear(swapped.x - held.x, -(200.0 - 2.0 * 63.0), 1e-6);
  assertNear(swapped.y - held.y, 0.0, 1e-6);
  double previous = swapped.x;
  for (uint32_t now = 700; now < 700 + kEaseDurationMs; now += 20) {
    (void)presenter.sample(now);
    assert(panelCovered(presenter));
    const double x = onScreen(presenter, shown.center).x;
    assert(x <= previous + 1e-6);
    previous = x;
  }
  assert(presenter.sample(700 + kEaseDurationMs).identity);
  const ScreenPoint rested = onScreen(presenter, shown.center);
  assertNear(rested.x, kViewAnchorX - 200.0, 0.5);
  assertNear(rested.y, kViewAnchorY - 30.0, 0.5);
}

void testPanWithinTwiceTheSpareMarginHandsOverWithoutMoving() {
  const Raster shown = makeRaster(42, {10000.0, 20000.0}, 2, false);
  Presenter presenter = makePresenter(shown, {shown.center, 2, false});

  // Past the 63 px the raster can show on both axes, within 126.
  assert(presenter.beginPan(0));
  presenter.updatePan({55.0, -45.0});
  const Camera requested = presenter.endPan({110.0, -90.0}, 2, 200);
  assertNear(requested.center.x, 10110.0, 0.5);
  assertNear(requested.center.y, 20090.0, 0.5);
  const ScreenPoint held = onScreen(presenter, shown.center);
  assertNear(held.x, kViewAnchorX - 63.0, 1e-6);
  assertNear(held.y, kViewAnchorY + 63.0, 1e-6);

  // The raster for the full drag still has the held view's pixels: nothing
  // on the panel moves in the update that swaps it in.
  const Raster wanted = makeRaster(43, requested.center, 2, false);
  assert(presenter.evaluate(wanted, requested) == Verdict::Present);
  presenter.accept(wanted, requested, 900);
  assert(presenter.phase() == Phase::Easing);
  const ScreenPoint swapped = onScreen(presenter, shown.center);
  assertNear(swapped.x, held.x, 1e-6);
  assertNear(swapped.y, held.y, 1e-6);
  assertNear(presenter.snapshot().effectiveScale, shown.worldScale(), 1e-9);

  // The rest of the drag is eased, always onward.
  ScreenPoint previous = swapped;
  for (uint32_t now = 900; now < 900 + kEaseDurationMs; now += 10) {
    (void)presenter.sample(now);
    assert(panelCovered(presenter));
    const ScreenPoint here = onScreen(presenter, shown.center);
    assert(here.x <= previous.x + 1e-6);
    assert(here.y >= previous.y - 1e-6);
    previous = here;
  }
  assert(presenter.sample(900 + kEaseDurationMs).identity);
  const ScreenPoint rested = onScreen(presenter, shown.center);
  assertNear(rested.x, kViewAnchorX - 110.0, 0.5);
  assertNear(rested.y, kViewAnchorY + 90.0, 0.5);
}

void testZoomOutIsBoundedAndHandsOffWhenTheWiderRasterArrives() {
  const Raster shown = makeRaster(50, {10000.0, 20000.0}, 2, false);
  Presenter presenter = makePresenter(shown, {shown.center, 2, false});
  const Panel panel = panelFor(kTile, kTile, true);
  const ScreenPoint focal{120.0, 380.0}; // near the rim

  assert(presenter.beginPinch(focal, false, 0));
  double smallest = 1.0;
  for (double ratio = 0.95; ratio >= 0.45; ratio -= 0.05) {
    presenter.updatePinch(ratio, focal);
    assert(panelCovered(presenter));
    smallest = std::min(smallest, presenter.snapshot().placement.scale);
  }
  // 594 px of raster cannot shrink past the 466 px panel plus its margin.
  const double floorScale = minimumCoveringScale(presenter.raster(), panel);
  assertNear(smallest, floorScale, 0.0);
  assert(floorScale * 594.0 >= 468.0 && floorScale < 0.80);
  assertNear(floorScale * 256.0, std::round(floorScale * 256.0), 1e-9);

  // The fingers asked for half scale; zoom 3 is what gets requested.
  const Camera requested = presenter.endPinch(0.5, focal, 500);
  assert(requested.zoom == 3 && presenter.phase() == Phase::Awaiting);
  const Snapshot held = presenter.snapshot();
  assertNear(held.placement.scale, floorScale, 0.0);

  const Raster wide = makeRaster(51, requested.center, 3, false);
  assert(presenter.evaluate(wide, requested) == Verdict::Present);
  presenter.accept(wide, requested, 900);
  const Snapshot swapped = presenter.snapshot();
  // Same effective scale as the bounded preview, now with room to shrink.
  assertNear(swapped.effectiveScale / held.effectiveScale, 1.0, 0.004);
  assert(swapped.placement.scale > 1.5 && panelCovered(presenter));
  double previous = swapped.placement.scale;
  for (uint32_t now = 920; now < 900 + kEaseDurationMs; now += 20) {
    const Snapshot easing = presenter.sample(now);
    assert(easing.placement.scale <= previous + 1e-12);
    assert(panelCovered(presenter));
    previous = easing.placement.scale;
  }
  const Snapshot settled = presenter.sample(900 + kEaseDurationMs);
  assert(settled.identity);
  assertNear(settled.effectiveScale, 0.5, 1e-12);
}

void testSecondPinchSettlesOnThePictureItLeftOnScreen() {
  // A zoom-out from zoom 2 towards zoom 4 that the raster can only show down
  // to its covering scale, then a second pinch before zoom 4 has arrived.
  const Raster shown = makeRaster(55, {10000.0, 20000.0}, 2, false);
  Presenter presenter = makePresenter(shown, {shown.center, 2, false});
  const ScreenPoint focal{233.0, 233.0};
  assert(presenter.beginPinch(focal, false, 0));
  presenter.updatePinch(1.0 / 3.0, focal);
  // The whole pinch is the intent, shown or not.
  assert(presenter.pinchZoom() == 4);
  const Camera first = presenter.endPinch(1.0 / 3.0, focal, 300);
  assert(first.zoom == 4 && presenter.phase() == Phase::Awaiting);
  const double heldScale = presenter.snapshot().effectiveScale;
  assert(heldScale > 0.78 && heldScale < 0.80);

  // The second pinch starts from the frame on screen, not from zoom 4.
  assert(presenter.beginPinch(focal, false, 400));
  assertNear(presenter.snapshot().effectiveScale, heldScale, 1e-12);
  presenter.updatePinch(1.3, focal);
  assertNear(presenter.snapshot().effectiveScale, heldScale * 1.3, 0.004);
  // A recognizer that knows only the requested zoom reports zoom 3 here
  // (a third, times 1.3). The picture under the fingers is at zoom 2's scale.
  assert(map_transform::nearestRuntimeZoom((1.0 / 3.0) * 1.3) == 3);
  const Camera second = presenter.endPinch(1.3, focal, 700);
  assert(second.zoom == 2);

  // Zoom 2 is the raster already on screen: nothing to wait for, and only the
  // few percent the fingers were off by are eased out.
  assert(matches(presenter.raster(), second));
  assert(presenter.phase() == Phase::Easing);
  double previous = presenter.sample(700).placement.scale;
  assertNear(previous * 1.0, heldScale * 1.3, 0.004);
  for (uint32_t now = 720; now < 700 + kEaseDurationMs; now += 20) {
    const Snapshot easing = presenter.sample(now);
    assert(easing.placement.scale <= previous + 1e-12);
    assert(easing.placement.scale >= 1.0 && panelCovered(presenter));
    previous = easing.placement.scale;
  }
  const Snapshot settled = presenter.sample(700 + kEaseDurationMs);
  assert(settled.identity && settled.rasterSequence == 55);
  assertNear(settled.effectiveScale, 1.0, 1e-12);

  // Before any raster exists there is no picture to measure.
  Presenter empty;
  assert(empty.pinchZoom() == map_transform::kMinimumRuntimeZoom);
  assert(empty.endPinch(2.0, focal, 0).zoom ==
         map_transform::kMinimumRuntimeZoom);
  assert(!empty.engaged());
}

void testRecognizerDeliversSecondPinchWhenItsZoomWouldNotChange() {
  using map_pinch_zoom::Action;
  using map_pinch_zoom::Controller;
  using map_pinch_zoom::Frame;
  const Raster shown = makeRaster(55, {10000.0, 20000.0}, 2, false);
  Presenter presenter = makePresenter(shown, {shown.center, 2, false});
  const ScreenPoint focal{233.0, 233.0};
  assert(presenter.beginPinch(focal, false, 0));
  const Camera pending = presenter.endPinch(1.0 / 3.0, focal, 300);
  assert(pending.zoom == 4 && presenter.phase() == Phase::Awaiting);

  const Frame down{1, 2, {{1, 183, 233}, {2, 283, 233}}};
  const Frame spread{2, 2, {{1, 173, 233}, {2, 293, 233}}};
  const Frame up{3, 0, {}};
  Controller legacy;
  assert(legacy.update(down, pending.zoom).action == Action::Begin);
  assert(legacy.update(spread, pending.zoom).action == Action::Update);
  assert(legacy.update(up, pending.zoom).action == Action::Cancel);

  Controller controller;
  assert(controller.update(down, pending.zoom, false).action == Action::Begin);
  assert(presenter.beginPinch(focal, false, 400));
  const auto preview = controller.update(spread, pending.zoom, true);
  assert(preview.action == Action::Update);
  presenter.updatePinch(preview.previewRatio, focal);
  const auto release = controller.update(up, pending.zoom, true);
  assert(release.action == Action::Commit);
  const Camera requested =
      presenter.endPinch(release.previewRatio, focal, 700, &pending);
  assert(requested.zoom == 2 && presenter.phase() == Phase::Easing);

  // The recognizer must also pass through growth when the pending zoom is
  // already at the closest limit. Only the presenter can clamp visible scale.
  assert(controller.update(down, 1, false).action == Action::Begin);
  assertNear(controller.update(spread, 1, true).previewRatio, 1.2, 1e-12);
  assert(controller.update(up, 1, true).action == Action::Commit);

  // An ordinary small pinch at the requested zoom retains the prior camera.
  assert(presenter.beginPinch(focal, false, 1000));
  const Camera same =
      presenter.endPinch(1.05, {240.0, 240.0}, 1100, &requested);
  assert(same.zoom == requested.zoom);
  assertNear(same.center.x, requested.center.x, 1e-12);
  assertNear(same.center.y, requested.center.y, 1e-12);
}

void testGestureDuringEasingStartsFromWhatIsDisplayed() {
  const Raster old = makeRaster(60, {40000.0, 70000.0}, 3, false);
  Presenter presenter = makePresenter(old, {old.center, 3, false});
  assert(presenter.beginPinch({233.0, 233.0}, false, 0));
  Camera requested = presenter.endPinch(2.2, {233.0, 233.0}, 100);
  const Raster fresh = makeRaster(61, requested.center, 2, false);
  presenter.accept(fresh, requested, 300);
  assert(presenter.phase() == Phase::Easing);

  // 60 ms into the 160 ms ease a finger lands.
  const Snapshot midEase = presenter.sample(360);
  assert(midEase.phase == Phase::Easing);
  assert(midEase.placement.scale > 1.0 && midEase.placement.scale < 1.1);
  assert(presenter.beginPan(360));
  const Snapshot grabbed = presenter.snapshot();
  assert(grabbed.phase == Phase::Panning);
  assertNear(grabbed.placement.scale, midEase.placement.scale, 0.0);
  assertNear(grabbed.placement.offset.x, midEase.placement.offset.x, 0.0);
  assertNear(grabbed.placement.offset.y, midEase.placement.offset.y, 0.0);

  // The abandoned ease can no longer move the picture.
  const Snapshot later = presenter.sample(360 + kEaseDurationMs * 2);
  assert(later.phase == Phase::Panning);
  assertNear(later.placement.scale, grabbed.placement.scale, 0.0);
  assertNear(later.placement.offset.x, grabbed.placement.offset.x, 0.0);

  presenter.updatePan({25.0, 10.0});
  assertNear(presenter.snapshot().placement.offset.x,
             grabbed.placement.offset.x - 25.0, 1e-9);
  const WorldPoint centre = worldUnder(presenter, {233.0, 233.0});
  requested = presenter.endPan({25.0, 10.0}, 2, 700);
  assert(presenter.phase() == Phase::Awaiting);
  assertNear(presenter.snapshot().placement.scale, grabbed.placement.scale,
             0.0);

  // Retarget: the raster for the new camera continues from that picture.
  const Raster retargeted = makeRaster(62, requested.center, 2, false);
  assert(presenter.evaluate(retargeted, requested) == Verdict::Present);
  presenter.accept(retargeted, requested, 900);
  const WorldPoint after = worldUnder(presenter, {233.0, 233.0});
  assertNear(after.x, centre.x, 1.0);
  assertNear(after.y, centre.y, 1.0);
  assert(presenter.sample(900 + kEaseDurationMs).identity);
}

void testGestureDuringWaitStartsFromWhatIsDisplayed() {
  const Raster old = makeRaster(70, {40000.0, 70000.0}, 3, false);
  Presenter presenter = makePresenter(old, {old.center, 3, false});
  assert(presenter.beginPinch({200.0, 200.0}, false, 0));
  Camera requested = presenter.endPinch(2.0, {200.0, 200.0}, 100);
  assert(presenter.phase() == Phase::Awaiting);
  const Snapshot waiting = presenter.snapshot();

  // A second pinch before any zoom 2 raster exists is accepted, begins from
  // the scaled zoom 3 picture, and at ratio 1 changes nothing.
  assert(presenter.beginPinch({260.0, 240.0}, false, 200));
  presenter.updatePinch(1.0, {260.0, 240.0});
  const Snapshot regrabbed = presenter.snapshot();
  assertNear(regrabbed.placement.scale, waiting.placement.scale, 0.0);
  assertNear(regrabbed.placement.offset.x, waiting.placement.offset.x, 1e-9);
  assertNear(regrabbed.placement.offset.y, waiting.placement.offset.y, 1e-9);

  // Pinching back in: the fingers return to zoom 3, which is on screen. The
  // touched point differs from the old centre, so its raster is awaited.
  const WorldPoint touched = worldUnder(presenter, {260.0, 240.0});
  presenter.updatePinch(0.5, {260.0, 240.0});
  requested = presenter.endPinch(0.5, {260.0, 240.0}, 500);
  assert(requested.zoom == 3);
  assertNear(presenter.snapshot().effectiveScale, 0.5, 0.01);
  const Raster back = makeRaster(71, requested.center, 3, false);
  assert(presenter.evaluate(back, requested) == Verdict::Present);
  presenter.accept(back, requested, 800);
  const Snapshot settled = presenter.sample(800 + kEaseDurationMs);
  assert(settled.identity);
  const ScreenPoint finalTouch = onScreen(presenter, touched);
  assertNear(finalTouch.x, 260.0, 2.0);
  assertNear(finalTouch.y, 240.0, 2.0);
}

void testCancelledGestureEasesBackWithoutAJump() {
  const Raster shown = makeRaster(80, {10000.0, 20000.0}, 2, true);
  const Camera requested{{}, 2, true};
  Presenter presenter = makePresenter(shown, requested);
  assert(presenter.beginPinch({300.0, 150.0}, true, 0));
  presenter.updatePinch(1.6, {310.0, 140.0});
  const Snapshot pinched = presenter.snapshot();
  // A following map scales about the rider anchor and ignores finger drift.
  const ScreenPoint anchor = presenter.raster().anchorOnScreen();
  const ScreenPoint riderOnScreen = onScreen(presenter, shown.center);
  assertNear(riderOnScreen.x, anchor.x, 1e-6);
  assertNear(riderOnScreen.y, anchor.y, 1e-6);

  presenter.cancelGesture(requested, 200);
  const Snapshot cancelled = presenter.snapshot();
  assert(cancelled.phase == Phase::Easing);
  assertNear(cancelled.placement.scale, pinched.placement.scale, 0.0);
  assertNear(cancelled.placement.offset.x, pinched.placement.offset.x, 0.0);
  double previous = cancelled.placement.scale;
  for (uint32_t now = 220; now < 200 + kEaseDurationMs; now += 20) {
    const Snapshot easing = presenter.sample(now);
    assert(easing.placement.scale <= previous + 1e-12);
    previous = easing.placement.scale;
  }
  assert(presenter.sample(200 + kEaseDurationMs).identity);
}

void testFollowingPinchKeepsFollowingTheRider() {
  const Raster old = makeRaster(90, {10000.0, 20000.0}, 3, true);
  Presenter presenter = makePresenter(old, {{}, 3, true});
  assert(presenter.beginPinch({100.0, 100.0}, true, 0));
  const Camera requested = presenter.endPinch(2.0, {140.0, 90.0}, 300);
  assert(requested.follow && requested.zoom == 2);
  assert(presenter.phase() == Phase::Awaiting);
  const ScreenPoint anchor = presenter.raster().anchorOnScreen();

  // The rider moved 6 px (at zoom 2) while the zoom 2 raster was rendered.
  const Raster fresh = makeRaster(91, {10006.0, 20000.0}, 2, true);
  assert(matches(fresh, requested));
  presenter.accept(fresh, requested, 700);
  // The old centre is still under the anchor at the swap ...
  const ScreenPoint oldCentre = onScreen(presenter, old.center);
  assertNear(oldCentre.x, anchor.x, 1e-6);
  assertNear(oldCentre.y, anchor.y, 1e-6);
  // ... and the ease ends on the new, rider-centred frame.
  assert(presenter.sample(700 + kEaseDurationMs).identity);

  // A pinch that settles on the zoom already shown needs no new raster.
  assert(presenter.beginPinch({100.0, 100.0}, true, 2000));
  presenter.updatePinch(1.2, {100.0, 100.0});
  const Camera same = presenter.endPinch(1.2, {100.0, 100.0}, 2200);
  assert(same.zoom == 2 && same.follow);
  assert(presenter.phase() == Phase::Easing);
  assert(presenter.sample(2200 + kEaseDurationMs).identity);
}

void testStaleFailureRetryAndExhaustion() {
  const Raster old = makeRaster(100, {40000.0, 70000.0}, 3, false);
  Presenter presenter = makePresenter(old, {old.center, 3, false});
  assert(presenter.beginPinch({233.0, 233.0}, false, 0));
  Camera requested = presenter.endPinch(2.0, {233.0, 233.0}, 1000);
  const Snapshot held = presenter.snapshot();
  assert(presenter.retryDue(1000));

  const auto assertHeld = [&](uint32_t now) {
    const Snapshot view = presenter.sample(now);
    assert(view.phase == Phase::Awaiting && view.rasterSequence == 100);
    assertNear(view.placement.scale, held.placement.scale, 0.0);
    assertNear(view.placement.offset.x, held.placement.offset.x, 0.0);
    assertNear(view.placement.offset.y, held.placement.offset.y, 0.0);
    // The valid scaled view stays; nothing resets to 1x at zoom 3.
    assert(view.effectiveScale > 0.99);
  };

  // A stale result (deferred, or rejected before it reaches here) changes
  // nothing and does not count against the wait.
  const Raster stale = makeRaster(101, {39000.0, 70000.0}, 2, false);
  assert(presenter.evaluate(stale, requested) == Verdict::Defer);
  assertHeld(1100);
  assert(presenter.failures() == 0 && presenter.retryDue(1100));

  // Failures back off: 250 ms, 500 ms, then exhausted at the third.
  presenter.noteFailure(1200);
  assert(!presenter.retryDue(1200) && !presenter.retryDue(1449));
  assert(presenter.retryDue(1450) && !presenter.exhausted());
  assertHeld(1450);
  presenter.noteFailure(1500);
  assert(!presenter.retryDue(1999) && presenter.retryDue(2000));
  presenter.noteFailure(2100);
  assert(presenter.exhausted() && presenter.snapshot().exhausted);
  assert(!presenter.retryDue(3099) && presenter.retryDue(3100));
  // Exhausted: retries continue, no faster than every two seconds.
  presenter.noteFailure(3200);
  assert(!presenter.retryDue(5199) && presenter.retryDue(5200));
  assertHeld(5200);

  // Touch still works, starts from the held picture, and re-arms the wait.
  assert(presenter.beginPan(5300));
  assertNear(presenter.snapshot().placement.scale, held.placement.scale, 0.0);
  presenter.updatePan({10.0, 0.0});
  requested = presenter.endPan({10.0, 0.0}, 2, 5400);
  assert(requested.zoom == 2);
  assert(presenter.phase() == Phase::Awaiting && !presenter.exhausted());
  assert(presenter.failures() == 0 && presenter.retryDue(5400));

  // A retry that succeeds hands off as usual.
  const Raster recovered = makeRaster(102, requested.center, 2, false);
  assert(presenter.evaluate(recovered, requested) == Verdict::Present);
  presenter.accept(recovered, requested, 6000);
  const Snapshot settled = presenter.sample(6000 + kEaseDurationMs);
  assert(settled.identity && !settled.exhausted);
  assertNear(settled.effectiveScale, 1.0, 1e-12);

  // A failure at rest is not this policy's business.
  presenter.noteFailure(7000);
  assert(presenter.retryDue(7000) && presenter.failures() == 0);
}

void testAwaitDeadlineExhaustsWithoutLosingTheView() {
  const Raster old = makeRaster(110, {40000.0, 70000.0}, 3, false);
  Presenter presenter = makePresenter(old, {old.center, 3, false});
  assert(presenter.beginPinch({233.0, 233.0}, false, 0));
  const Camera requested = presenter.endPinch(2.0, {233.0, 233.0}, 1000);
  const Snapshot held = presenter.snapshot();
  assert(!presenter.sample(1000 + kAwaitDeadlineMs - 1).exhausted);
  const Snapshot late = presenter.sample(1000 + kAwaitDeadlineMs);
  assert(late.exhausted && late.phase == Phase::Awaiting);
  assertNear(late.placement.scale, held.placement.scale, 0.0);
  assert(presenter.retryDue(1000 + kAwaitDeadlineMs));
  const Raster fresh = makeRaster(111, requested.center, 2, false);
  presenter.accept(fresh, requested, 1000 + kAwaitDeadlineMs + 50);
  assert(!presenter.snapshot().exhausted);
}

void testPublicationIsWithheldWhileAFingerIsDown() {
  const Raster shown = makeRaster(120, {10000.0, 20000.0}, 2, true);
  const Camera requested{{}, 2, true};
  Presenter presenter = makePresenter(shown, requested);
  assert(presenter.beginPan(0));
  presenter.updatePan({20.0, 5.0});
  const Raster next = makeRaster(121, {10004.0, 20000.0}, 2, true);
  assert(presenter.evaluate(next, requested) == Verdict::Defer);

  // Should a caller swap anyway, the drag carries on from the same picture.
  const WorldPoint centre = worldUnder(presenter, {233.0, 233.0});
  presenter.accept(next, requested, 40);
  assert(presenter.phase() == Phase::Panning);
  const WorldPoint after = worldUnder(presenter, {233.0, 233.0});
  assertNear(after.x, centre.x, 1e-6);
  assertNear(after.y, centre.y, 1e-6);
  presenter.updatePan({30.0, 5.0});
  const WorldPoint moved = worldUnder(presenter, {233.0, 233.0});
  assertNear(moved.x, centre.x + 10.0, 1e-6);
}

void testPanHandsOverToPinchAtTheVisiblePicture() {
  const Raster shown = makeRaster(130, {10000.0, 20000.0}, 2, true);
  Presenter presenter = makePresenter(shown, {{}, 2, true});
  assert(presenter.beginPan(0));
  presenter.updatePan({150.0, 0.0}); // bounded at 63 px
  const WorldPoint visibleAnchor =
      worldUnder(presenter, presenter.raster().anchorOnScreen());
  const Snapshot dragged = presenter.snapshot();
  const Camera requested = presenter.handPanToPinch(2, 100);
  assert(!requested.follow);
  assertNear(requested.center.x, visibleAnchor.x, 0.5);
  assertNear(requested.center.x, 10063.0, 0.5);
  assert(presenter.phase() == Phase::Awaiting);
  assert(presenter.beginPinch({200.0, 250.0}, false, 100));
  assertNear(presenter.snapshot().placement.offset.x,
             dragged.placement.offset.x, 0.0);
  // The drag recognizer's later samples belong to no gesture.
  presenter.updatePan({160.0, 0.0});
  assertNear(presenter.snapshot().placement.offset.x,
             dragged.placement.offset.x, 0.0);
}

void testLifecycleReset() {
  const Raster old = makeRaster(140, {40000.0, 70000.0}, 3, false);
  Presenter presenter = makePresenter(old, {old.center, 3, false});
  assert(presenter.beginPinch({233.0, 233.0}, false, 0));
  (void)presenter.endPinch(2.0, {233.0, 233.0}, 100);
  presenter.noteFailure(200);
  assert(presenter.engaged() && !presenter.retryDue(200));

  presenter.reset();
  const Snapshot cleared = presenter.sample(300);
  assert(cleared.phase == Phase::Rest && cleared.identity);
  assert(!cleared.hasRaster && !presenter.engaged());
  assert(presenter.retryDue(300) && presenter.failures() == 0);
  // No raster, no gesture: the recognizers fall back until a frame exists.
  assert(!presenter.beginPan(300));
  assert(!presenter.beginPinch({233.0, 233.0}, false, 300));

  presenter.setPanel(panelFor(kTile, kTile, true));
  const Raster fresh = makeRaster(141, {1.0, 2.0}, 2, true);
  assert(presenter.evaluate(fresh, {{}, 2, true}) == Verdict::Present);
  presenter.accept(fresh, {{}, 2, true}, 400);
  assert(presenter.snapshot().identity);
  assert(presenter.beginPan(500));
}

void testLeavingTheMapKeepsTheRasterAndDropsTheGesture() {
  const Raster old = makeRaster(145, {40000.0, 70000.0}, 3, false);
  Presenter presenter = makePresenter(old, {old.center, 3, false});
  assert(presenter.beginPinch({120.0, 300.0}, false, 0));
  (void)presenter.endPinch(2.0, {120.0, 300.0}, 100);
  presenter.noteFailure(200);
  presenter.noteFailure(600);
  presenter.noteFailure(1200);
  assert(presenter.phase() == Phase::Awaiting && presenter.exhausted());

  // Another tile was shown: the frame is still valid, the wait is not.
  presenter.abandon();
  const Snapshot left = presenter.sample(1300);
  assert(left.phase == Phase::Rest && left.identity && left.hasRaster);
  assert(left.rasterSequence == 145 && !left.exhausted);
  assertNear(left.placement.scale, 1.0, 1e-12);
  assertNear(left.placement.offset.x, old.rest.x, 1e-12);
  assertNear(left.placement.offset.y, old.rest.y, 1e-12);
  assert(presenter.retryDue(1300) && presenter.failures() == 0);
  assert(presenter.beginPan(1400));

  // With a finger still down the gesture is dropped as well.
  presenter.abandon();
  assert(!presenter.fingerDown() && presenter.snapshot().identity);

  Presenter empty;
  empty.abandon();
  assert(!empty.hasRaster() && !empty.engaged());
}

void testImageTransformDrawsThePlacementOnWholePixels() {
  const Raster raster = makeRaster(150, {0.0, 0.0}, 2, false, 96.0);
  const Panel panel = panelFor(kTile, kTile, true);
  for (double scale : {0.72, 0.79, 1.0, 1.0175, 1.37, 2.035, 6.0}) {
    for (const ScreenPoint focal :
         {ScreenPoint{233.0, 233.0}, ScreenPoint{40.5, 410.25}}) {
      Placement placement =
          scaledAbout(raster.restPlacement(), quantizeScale(scale), focal);
      placement.offset.x += 17.3;
      placement.offset.y -= 9.8;
      placement = clampToCoverage(placement, raster, panel, focal);
      const ImageTransform image =
          imageTransformFor(placement, raster, focal);
      assertNear(image.scale / 256.0, placement.scale, 1e-12);
      for (const ScreenPoint corner :
           {ScreenPoint{0.0, 0.0}, ScreenPoint{raster.width, raster.height},
            ScreenPoint{raster.width, 0.0}, ScreenPoint{300.0, 420.0}}) {
        const ScreenPoint drawn = image.toScreen(corner);
        const ScreenPoint wanted = placement.toScreen(corner);
        assertNear(drawn.x, wanted.x, 0.5 + 1e-9);
        assertNear(drawn.y, wanted.y, 0.5 + 1e-9);
      }
      // Half a pixel of placement error stays inside the coverage margin.
      const Placement drawnPlacement{
          image.scale / 256.0,
          {image.toScreen({0.0, 0.0}).x, image.toScreen({0.0, 0.0}).y}};
      assert(covers(drawnPlacement, raster, panel));
    }
  }
}

void testRectangularPanelAndUndersizedRaster() {
  // The 2.06-inch panel is a 410 x 502 rectangle.
  const Panel panel = panelFor(410.0, 502.0, false);
  Raster raster;
  raster.sequence = 1;
  raster.zoom = 2;
  raster.width = 410.0 + 128.0;
  raster.height = 502.0 + 128.0;
  raster.anchor = {64.0 + 205.0, 64.0 + 251.0};
  raster.rest = {-64.0, -64.0};
  Presenter presenter;
  presenter.setPanel(panel);
  presenter.accept(raster, {raster.center, 2, false}, 0);
  assert(presenter.beginPan(0));
  presenter.updatePan({-500.0, 500.0});
  const Snapshot view = presenter.snapshot();
  assertNear(view.placement.offset.x, -1.0, 1e-9);
  assertNear(view.placement.offset.y, -64.0 - 63.0, 1e-9);
  assert(covers(view.placement, raster, panel));

  // A raster with no spare pixels is shown as rendered, never magnified.
  Raster exact = raster;
  exact.width = 410.0;
  exact.height = 502.0;
  exact.rest = {0.0, 0.0};
  assertNear(minimumCoveringScale(exact, panel), 1.0, 0.0);
  const Placement pushed = clampToCoverage({1.0, {30.0, -12.0}}, exact, panel,
                                           panel.center);
  assertNear(pushed.offset.x, 0.0, 1e-9);
  assertNear(pushed.offset.y, 0.0, 1e-9);
}

} // namespace

int main() {
  testRasterAgreesWithTheRenderersProjection();
  testRestIsTheIdentityCrop();
  testPinchPublicationKeepsAnOffCentreFocalPoint();
  testCompatibleEarlierJobIsRebasedOnItsOwnCamera();
  testEarlierJobThatCannotCoverIsDeferred();
  testPanIsBoundedButKeepsItsFullIntent();
  testPanWithinTwiceTheSpareMarginHandsOverWithoutMoving();
  testZoomOutIsBoundedAndHandsOffWhenTheWiderRasterArrives();
  testSecondPinchSettlesOnThePictureItLeftOnScreen();
  testRecognizerDeliversSecondPinchWhenItsZoomWouldNotChange();
  testGestureDuringEasingStartsFromWhatIsDisplayed();
  testGestureDuringWaitStartsFromWhatIsDisplayed();
  testCancelledGestureEasesBackWithoutAJump();
  testFollowingPinchKeepsFollowingTheRider();
  testStaleFailureRetryAndExhaustion();
  testAwaitDeadlineExhaustsWithoutLosingTheView();
  testPublicationIsWithheldWhileAFingerIsDown();
  testPanHandsOverToPinchAtTheVisiblePicture();
  testLifecycleReset();
  testLeavingTheMapKeepsTheRasterAndDropsTheGesture();
  testImageTransformDrawsThePlacementOnWholePixels();
  testRectangularPanelAndUndersizedRaster();
  std::puts("map view presenter tests passed");
  return 0;
}
