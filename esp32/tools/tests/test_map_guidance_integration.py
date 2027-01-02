import json
from pathlib import Path
import re
import subprocess
import sys
import unittest


ESP32_ROOT = Path(__file__).resolve().parents[2]
MAIN_SCREEN_SOURCE = (
    ESP32_ROOT / "lib" / "gui" / "src" / "mainScr.cpp"
).read_text(encoding="utf-8")
MAP_RENDERER_SOURCE = (
    ESP32_ROOT / "lib" / "maps" / "src" / "maps.cpp"
).read_text(encoding="utf-8")
MAP_SCHEDULER_AMOLED_SOURCE = (
    ESP32_ROOT / "lib" / "gui" / "src" / "mapSchedulerAmoled.cpp"
).read_text(encoding="utf-8")
MAP_SCHEDULER_EPAPER_SOURCE = (
    ESP32_ROOT / "lib" / "gui" / "src" / "mapSchedulerEpaper.cpp"
).read_text(encoding="utf-8")
MAP_CAMERA_AMOLED_SOURCE = (
    ESP32_ROOT / "lib" / "maps" / "src" / "mapCameraAmoled.cpp"
).read_text(encoding="utf-8")
MAP_CAMERA_EPAPER_SOURCE = (
    ESP32_ROOT / "lib" / "maps" / "src" / "mapCameraEpaper.cpp"
).read_text(encoding="utf-8")
MAP_HEADER_SOURCE = (
    ESP32_ROOT / "lib" / "maps" / "src" / "maps.hpp"
).read_text(encoding="utf-8")
EPAPER_UI_SOURCE = (
    ESP32_ROOT / "lib" / "gui" / "src" / "epaper_ui.cpp"
).read_text(encoding="utf-8")
EPAPER_DISPLAY_SOURCE = (
    ESP32_ROOT / "lib" / "epaper_display" / "epaper_display.cpp"
).read_text(encoding="utf-8")
MAP_PRESENTATION_SOURCE = (
    ESP32_ROOT / "lib" / "maps" / "src" / "mapPresentation.hpp"
).read_text(encoding="utf-8")
MAP_POSE_INPUT_POLICY_SOURCE = (
    ESP32_ROOT / "lib" / "maps" / "src" / "mapPoseInputPolicy.hpp"
).read_text(encoding="utf-8")
BLE_SOURCE = (
    ESP32_ROOT / "lib" / "ble_navigation" / "ble_navigation.cpp"
).read_text(encoding="utf-8")
BLE_HEADER_SOURCE = (
    ESP32_ROOT / "lib" / "ble_navigation" / "ble_navigation.hpp"
).read_text(encoding="utf-8")
GPS_FRESHNESS_SOURCE = (
    ESP32_ROOT / "lib" / "ble_navigation" / "gps_input_freshness.hpp"
).read_text(encoding="utf-8")
BUILDING_ADMISSION_SOURCE = (
    ESP32_ROOT / "lib" / "maps" / "src" / "mapBuildingAdmission.hpp"
).read_text(encoding="utf-8")
ROUTE_SOURCE = (
    ESP32_ROOT / "lib" / "route_overlay" / "route_overlay.cpp"
).read_text(encoding="utf-8")
LVGL_SETUP_SOURCE = (
    ESP32_ROOT / "lib" / "lvgl" / "src" / "lvglSetup.cpp"
).read_text(encoding="utf-8")
LVGL_CONFIG_SOURCE = (
    ESP32_ROOT / "lib" / "lvgl" / "lv_conf.h"
).read_text(encoding="utf-8")
LVGL_CONFIG_TEMPLATE_SOURCE = (
    ESP32_ROOT / "tools" / "lv_conf_template.h"
).read_text(encoding="utf-8")
MAIN_SOURCE = (ESP32_ROOT / "src" / "main.cpp").read_text(encoding="utf-8")
WAITING_SCREEN_SOURCE = (
    ESP32_ROOT / "lib" / "gui" / "src" / "waitingScr.cpp"
).read_text(encoding="utf-8")
SCHEDULER_DOC = (
    ESP32_ROOT.parent / "docs" / "firmware-map-render-scheduler.md"
).read_text(encoding="utf-8")
PSRAM_DOC = (
    ESP32_ROOT.parent / "docs" / "firmware-map-rendering-psram.md"
).read_text(encoding="utf-8")


def function_body(source: str, signature: str) -> str:
    start = source.index(signature)
    opening = source.index("{", start)
    depth = 0
    for index in range(opening, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[opening + 1 : index]
    raise AssertionError(f"unterminated function: {signature}")


class MapGuidanceIntegrationTests(unittest.TestCase):
    """Supplemental wiring guards; behavioral contracts live in C++ tests."""

    def test_overlay_fonts_have_the_line_heights_the_layout_test_uses(self):
        # test_gui_layout checks the street band, the street line's rows and
        # the round panel's widths with these line heights; the firmware reads
        # them from the fonts at run time. Every size's fonts are built in.
        layout = (
            ESP32_ROOT / "lib" / "gui" / "src" / "mapGuidanceLayout.hpp"
        ).read_text(encoding="utf-8")
        self.assertIn(
            "kDistanceFontPixels[kSizeCount] = {16, 18, 24, 32, 38, 48};", layout
        )
        self.assertIn(
            "kStreetFontPixels[kSizeCount] = {14, 16, 18, 24, 24, 32};", layout
        )
        self.assertIn(
            "kSmallStreetFontPixels[kSizeCount] = {12, 14, 16, 18, 18,\n"
            "                                                        24};",
            layout,
        )
        layout_test = (
            ESP32_ROOT / "tools" / "tests" / "test_gui_layout.cpp"
        ).read_text(encoding="utf-8")
        self.assertIn("guide::streetBandHeight(35) == 32", layout_test)
        overlay = (
            ESP32_ROOT / "lib" / "gui" / "src" / "mapGuidanceOverlay.cpp"
        ).read_text(encoding="utf-8")
        declared = (ESP32_ROOT / "lib" / "lvgl" / "lv_conf.h").read_text(
            encoding="utf-8"
        )
        for size, line_height in (
            (12, 15), (14, 16), (16, 18), (18, 21), (24, 27), (32, 35)
        ):
            self.assertIn(f"case {size}: return {line_height};", layout_test)
            font = (
                ESP32_ROOT / "lib" / "gui" / "src" / "fonts"
                / f"lv_font_montserrat_{size}.c"
            ).read_text(encoding="utf-8")
            self.assertIn(f".line_height = {line_height},", font)
        for size in (12, 14, 16, 18, 24, 32, 38, 48):
            self.assertIn(f"&lv_font_montserrat_{size};", overlay)
            self.assertIn(f"LV_FONT_DECLARE(lv_font_montserrat_{size})", declared)

    def test_arrow_extent_matches_the_drawn_pixels_of_navup(self):
        # The street line is centred above the arrow's top as turned; the
        # layout's constants are the rows and columns the image draws at half
        # opacity or more (a few fainter edge pixels lie outside).
        image = (ESP32_ROOT / "lib" / "images" / "src" / "navup.c").read_text(
            encoding="utf-8"
        )
        body = image[image.index("navup_map"):]
        body = body[body.index("{") + 1 : body.index("};")]
        alpha = [int(value, 16) for value in re.findall(r"0x[0-9a-fA-F]{2}", body)]
        self.assertEqual(len(alpha), 100 * 100)
        drawn = [(row, column) for row in range(100) for column in range(100)
                 if alpha[row * 100 + column] >= 128]
        rows = [row for row, _ in drawn]
        columns = [column for _, column in drawn]
        layout = (
            ESP32_ROOT / "lib" / "gui" / "src" / "mapGuidanceLayout.hpp"
        ).read_text(encoding="utf-8")
        self.assertIn(f"kArrowFirstRow = {min(rows)};", layout)
        self.assertIn(f"kArrowLastRow = {max(rows)};", layout)
        self.assertIn(f"kArrowFirstColumn = {min(columns)};", layout)
        self.assertIn(f"kArrowLastColumn = {max(columns)};", layout)

    def test_street_line_follows_the_arrow_angle(self):
        update = function_body(
            MAIN_SCREEN_SOURCE, "static void updateMapGuidanceOverlay() {"
        )
        self.assertIn(
            "const int16_t arrowAngle = navigationArrowAngle(navData.iconID);",
            update,
        )
        self.assertIn(
            "setMapGuidanceStreet(mapGuidanceParts(), navData.action, "
            "navData.street,\n                       arrowAngle);",
            update,
        )
        self.assertIn("setImageAngleIfChanged(mapGuidanceArrow, arrowAngle);",
                      update)
        profile = function_body(
            MAIN_SCREEN_SOURCE, "static void applyMapInstanceProfile"
        )
        self.assertIn(
            "applyMapGuidanceLayout(source.streetNameShown, "
            "source.guidanceSize);",
            profile,
        )

    def test_screen_entry_draws_a_frame_without_a_course(self):
        # A screen switch hides the map until a frame for the new screen is
        # published; during guidance without a course or route bearing that
        # frame used to wait for the rider to move, leaving the screen and its
        # turn arrow blank.
        show = function_body(MAIN_SCREEN_SOURCE, "static void showMainTile")
        self.assertLess(
            show.index("mapTileTransition.begin();"),
            show.index("mapView.setScreenEntryPending(true);"),
        )
        self.assertLess(
            show.index("mapView.setScreenEntryPending(true);"),
            show.index("requestMapRender(map_render_policy::Reason::Screen)"),
        )
        self.assertLess(
            show.index("mapTileTransition.cancel();"),
            show.index("mapView.setScreenEntryPending(false);"),
        )
        reveal = function_body(
            MAIN_SCREEN_SOURCE, "static void revealPendingMapTileIfReady() {"
        )
        self.assertLess(
            reveal.index("mapTileTransition.complete();"),
            reveal.index("mapView.setScreenEntryPending(false);"),
        )
        request = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::buildRenderRequestForScreen"
        )
        self.assertLess(
            request.index("else if (!request.context.navigationSessionActive)"),
            request.index("else if (screenEntryPending_)"),
        )
        self.assertLess(
            request.index("else if (screenEntryPending_)"),
            request.index("Course-up frame deferred"),
        )
        self.assertIn(
            "lastCourseUpRotationValid_ ? lastCourseUpRotationRad_ : 0.0",
            request,
        )
        self.assertEqual(request.count("lastCourseUpRotationValid_ = true;"), 2)

    def test_panel_handoff_acknowledgement_runs_without_remote_debug(self):
        callback = function_body(MAIN_SOURCE, "void appDisplayFlushCompleted()")
        self.assertLess(callback.index("mapView.noteMapPanelPresented()"),
                        callback.index("#if DEVICE_REMOTE_DEBUG"))
        handoff = function_body(MAP_RENDERER_SOURCE, "void Maps::noteMapPanelPresented()")
        self.assertIn("isMapGuidanceScreenActive()", handoff)
        self.assertIn("forwardHandoff_.presented(", handoff)

    def test_buttons_and_touch_share_one_screen_cycling_implementation(self):
        for direction in ("Next", "Previous"):
            signature = f"void show{direction}MainScreen() {{"
            self.assertEqual(MAIN_SCREEN_SOURCE.count(signature), 1)
        previous = function_body(MAIN_SCREEN_SOURCE, "void showPreviousMainScreen()")
        self.assertIn("previousEnabledInstanceIndex", previous)
        self.assertIn("previousEnabledTile", previous)
        self.assertIn("showPreviousMainScreen();", EPAPER_UI_SOURCE)

    def test_pois_share_the_stable_camera_visible_crop_with_labels(self):
        raster = function_body(MAP_RENDERER_SOURCE, "bool Maps::readVectorMap(")
        self.assertIn("poiGutter = context.labelGutter", raster)
        self.assertIn("poiSurface.width = context.labelViewportWidth", raster)
        self.assertIn("poiSurface.height = context.labelViewportHeight", raster)
        self.assertIn("projected.x - poiGutter", raster)
        self.assertIn("projected.y - poiGutter", raster)
        self.assertIn("projectedMarker.x - poiGutter", raster)
        self.assertIn("projectedMarker.y - poiGutter", raster)
        self.assertIn("map_poi_icon::draw(poiSurface", raster)
        labels = function_body(MAP_RENDERER_SOURCE, "bool Maps::drawStreetLabels(")
        self.assertIn("poiReservedRegions", labels)

    def test_ui_submission_path_contains_no_storage_or_raster_work(self):
        generate = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::generateVectorMap"
        )
        self.assertIn("buildRenderRequest", generate)
        self.assertIn("submitRenderRequest", generate)
        for forbidden in (
            "getMapBlocks",
            "readVectorMap",
            "readMapBlock",
            "fillPolygon",
            "renderSurfaces",
            "lv_canvas_set_buffer",
        ):
            self.assertNotIn(forbidden, generate)

        ui_tick = function_body(MAIN_SCREEN_SOURCE, "static bool prepareVisibleMapUpdate")
        self.assertIn("serviceRenderPipeline", ui_tick)
        self.assertIn("updatePositionOverlay", ui_tick)
        self.assertNotIn("readVectorMap", ui_tick)
        self.assertNotIn("getMapBlocks", ui_tick)

    def test_worker_owns_block_io_and_raw_back_buffer_only(self):
        worker = function_body(MAP_RENDERER_SOURCE, "void Maps::renderWorkerLoop")
        self.assertIn("prepareMapScene", worker)
        preparation = function_body(MAP_RENDERER_SOURCE, "bool Maps::prepareMapScene")
        self.assertIn("getMapBlocks", preparation)
        # A reused scene covers whole blocks, but only the buildings near its
        # last view are resident.
        reuse = preparation[preparation.index("preparedScene.covers("):
                            preparation.index("getMapBlocks(")]
        self.assertIn("return refreshBuildingPages(bounds, memCache);", reuse)
        self.assertIn("preparedScene.covers", preparation)
        self.assertNotIn("lv_", preparation)
        self.assertIn("readVectorMap", worker)
        self.assertIn("map_surface::Rgb565Surface target", worker)
        self.assertIn("bufMapTemp", worker)
        self.assertIn("shouldCancelMapRenderWork", worker)
        self.assertNotIn("lv_canvas_set_buffer", worker)
        self.assertNotIn("lv_obj_", worker)
        self.assertNotIn("lv_img_", worker)

    def test_stable_camera_uses_accepted_projection_without_bitmap_rotation(self):
        transform = function_body(MAP_RENDERER_SOURCE, "void Maps::updatePresentedFrameTransform")
        stable = transform.split("if (map_profile_protocol::STABLE_CAMERA_ENABLED)", 1)[1].split("return;", 1)[0]
        self.assertIn("lv_img_set_angle(canvasMap, 0)", stable)
        self.assertIn("lv_obj_clear_flag(canvasMap, LV_OBJ_FLAG_HIDDEN)", stable)
        self.assertNotIn("lv_obj_add_flag(canvasMap, LV_OBJ_FLAG_HIDDEN)", stable)
        self.assertNotIn("desiredRotation", stable)
        presenter = function_body(MAP_CAMERA_AMOLED_SOURCE, "void Maps::serviceStableCamera")
        self.assertIn("cameraLag.observe(required, nowMs)", presenter)
        self.assertIn("sample.hidden = false", presenter)
        self.assertIn("visibleRenderResult.labelOrientation", presenter)
        self.assertNotIn("Updating map...", MAP_RENDERER_SOURCE)
        self.assertNotIn("cameraStatusLabel", MAP_RENDERER_SOURCE)
        marker = function_body(MAP_RENDERER_SOURCE, "void Maps::updatePositionOverlay")
        self.assertIn("map_camera::markerAngle(visibleProjection, rider", marker)
        self.assertIn("projectVisibleRider(rider)", marker)
        rider_projection = function_body(
            MAP_RENDERER_SOURCE, "Maps::projectVisibleRider"
        )
        self.assertIn("visibleProjection.projectWorld(rider)", rider_projection)
        self.assertIn("visibleRenderResult.navigationTerrain", rider_projection)

    def test_epaper_services_publication_and_foreground_without_blanket_gate(self):
        prepare = function_body(
            MAIN_SCREEN_SOURCE, "static bool prepareVisibleMapUpdate"
        )
        self.assertNotIn("lastPresentationMs", prepare)
        self.assertNotIn("nowMs - lastPresentationMs < 4000", prepare)
        # The family scheduler is evaluated after the pipeline and the overlay.
        self.assertLess(
            prepare.index("mapView.serviceRenderPipeline(nowMs)"),
            prepare.index("map_scheduler::evaluate"),
        )
        self.assertLess(
            prepare.index("mapView.updatePositionOverlay()"),
            prepare.index("map_scheduler::evaluate"),
        )
        evaluate = function_body(MAP_SCHEDULER_EPAPER_SOURCE,
                                 "Decision evaluate(uint32_t nowMs, bool followPosition, bool courseUp)")
        self.assertIn("epaperNavigationScheduler.evaluate", evaluate)
        self.assertIn("mapView.takeFramePublication(publication)", MAP_SCHEDULER_EPAPER_SOURCE)
        self.assertIn("publication.capturedFixSequence", MAP_SCHEDULER_EPAPER_SOURCE)

    def test_epaper_camera_keeps_compatible_base_and_has_one_submitter(self):
        epaper_branch = function_body(MAP_CAMERA_EPAPER_SOURCE, "void Maps::serviceStableCamera")
        self.assertNotIn("cameraLag.expired", epaper_branch)
        self.assertNotIn("submitRenderRequest", epaper_branch)
        self.assertNotIn("lv_label_set_text", epaper_branch)
        self.assertNotIn('"Recentering - current map remains visible"', EPAPER_UI_SOURCE)
        self.assertIn("baseCompatible", epaper_branch)
        self.assertIn("epaperArmedRenderReasons", MAP_SCHEDULER_EPAPER_SOURCE)
        self.assertNotIn("epaperNavigationScheduler", MAIN_SCREEN_SOURCE)

    def test_epaper_route_windows_are_soft_and_hard_invalidations_recompose(self):
        process = function_body(EPAPER_UI_SOURCE, "void process()")
        self.assertNotIn("routeOverlay.revision()", process)
        self.assertIn("routeActive != lastRouteActive", process)
        self.assertIn("maneuverChanged", process)
        invalidate = function_body(EPAPER_DISPLAY_SOURCE, "void invalidateContext()")
        poll = function_body(EPAPER_DISPLAY_SOURCE, "void poll()")
        self.assertIn("contextCompositionPending.store", invalidate)
        self.assertIn("contextCompositionPending.exchange", poll)
        self.assertIn("lv_obj_invalidate(screen)", poll)

    def test_epaper_provenance_reaches_successful_panel_completion(self):
        worker = function_body(EPAPER_DISPLAY_SOURCE, "void displayWorker(void *)")
        submit = function_body(EPAPER_DISPLAY_SOURCE, "bool submit(const uint16_t *rgb)")
        self.assertIn("frame.provenance", worker)
        self.assertIn("snapshot.acceptedGpsSequence", worker)
        self.assertIn("currentAcceptedGpsSequence.load", submit)
        self.assertIn("currentBaseCameraSequence.load", submit)
        self.assertIn("epaper::setFrameProvenance(", MAP_SCHEDULER_EPAPER_SOURCE)
        self.assertIn("map_scheduler::captureFrameProvenance()", MAIN_SCREEN_SOURCE)
        self.assertNotIn('#include "mainScr.hpp"', EPAPER_DISPLAY_SOURCE)
        self.assertLess(
            worker.index("mailbox.finish(true)"),
            worker.index("snapshot.acceptedGpsSequence"),
        )

    def test_frame_capture_uses_narrow_gui_owner_interface(self):
        capture = (ESP32_ROOT / "lib/device_debug/device_debug_frame_store.cpp").read_text()
        self.assertNotIn("mainScr.hpp", capture)
        self.assertIn("captureMapCameraForPanelFrame()", capture)
        self.assertIn("device_debug::captureMapCameraForPanelFrame()", MAIN_SCREEN_SOURCE)
        self.assertLess(MAIN_SCREEN_SOURCE.index("Maps mapView;"),
                        MAIN_SCREEN_SOURCE.index("device_debug::captureMapCameraForPanelFrame()"))

        raw_map = function_body(MAP_RENDERER_SOURCE, "bool Maps::readVectorMap")
        raw_labels = function_body(MAP_RENDERER_SOURCE, "bool Maps::drawStreetLabels")
        for raw_path in (raw_map, raw_labels):
            self.assertNotIn("lv_", raw_path)
            self.assertNotIn("canvas", raw_path.lower())

    def test_render_worker_stack_uses_psram_to_preserve_wifi_headroom(self):
        start = function_body(MAP_RENDERER_SOURCE, "bool Maps::startRenderWorker")
        thunk = function_body(
            MAP_RENDERER_SOURCE, "void Maps::renderWorkerTaskThunk"
        )
        self.assertIn("xTaskCreatePinnedToCoreWithCaps", start)
        self.assertIn("MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT", start)
        self.assertNotIn("xTaskCreatePinnedToCore(", start)
        self.assertIn("vTaskSuspend(nullptr)", thunk)
        reclaim = function_body(MAP_RENDERER_SOURCE, "bool Maps::reclaimRenderWorker")
        self.assertIn("vTaskDeleteWithCaps(worker)", reclaim)
        self.assertNotIn("vTaskDeleteWithCaps(nullptr)", thunk)
        self.assertNotIn("vTaskDelete(nullptr)", thunk)

    def test_round_panel_sizes_overscan_without_spending_coverage_margin(self):
        request = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::buildRenderRequestForScreen"
        )
        # The round 1.75 panel keeps the 64-pixel floor; rectangular panels render
        # the full overscan. Both read the board definition.
        self.assertIn("MAP_RENDER_ROUND_VIEWPORT = board::display::round", MAP_HEADER_SOURCE)
        self.assertIn("board::display::round ? 64 : MAP_RENDER_OVERSCAN_PIXELS", MAP_HEADER_SOURCE)
        self.assertIn("MAP_RENDER_ROUND_VIEWPORT", request)
        self.assertIn("map_presentation::refreshLeadPixels", request)
        self.assertIn("MAP_RENDER_SAFETY_PIXELS + 8U", request)
        self.assertIn("request.overscanPixels - MAP_RENDER_SAFETY_PIXELS", request)
        self.assertIn("request.viewportWidth + request.overscanPixels * 2U", request)

    def test_amoled_lvgl_pool_uses_psram_to_preserve_wifi_headroom(self):
        # Every board has PSRAM; host builds without the flag keep the
        # internal-RAM fallback.
        gate = "#if defined(BOARD_HAS_PSRAM)"
        allocator = (
            "heap_caps_aligned_alloc(16, (size), "
            "MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT)"
        )
        for config in (LVGL_CONFIG_SOURCE, LVGL_CONFIG_TEMPLATE_SOURCE):
            # The enlarged pool is PSRAM-only; boards whose pool is a static
            # internal-RAM array keep the previous size.
            size_gate = config.index(gate)
            size_fallback = config.index("#else", size_gate)
            size_end = config.index("#endif", size_fallback)
            self.assertIn("#define LV_MEM_SIZE (192 * 1024U)", config[size_gate:size_fallback])
            self.assertIn("#define LV_MEM_SIZE (96 * 1024U)", config[size_fallback:size_end])
            self.assertEqual(config.count("#define LV_MEM_SIZE"), 2)
            pool_gate = config.index(gate, size_end)
            self.assertIn(
                "#define LV_MEM_POOL_INCLUDE <esp_heap_caps.h>", config[pool_gate:]
            )
            self.assertIn(allocator, config[pool_gate:])
            fallback = config.index("#else", pool_gate)
            self.assertIn("#undef LV_MEM_POOL_ALLOC", config[fallback:])

    def test_lvgl_assertions_reset_through_the_panic_handler(self):
        for config in (LVGL_CONFIG_SOURCE, LVGL_CONFIG_TEMPLATE_SOURCE):
            self.assertIn("#define LV_ASSERT_HANDLER_INCLUDE <stdlib.h>", config)
            self.assertIn("#define LV_ASSERT_HANDLER abort();", config)
            self.assertNotIn("#define LV_ASSERT_HANDLER while(1);", config)

    def test_publication_rejects_stale_frame_then_swaps_complete_buffers(self):
        publish = function_body(MAP_RENDERER_SOURCE, "bool Maps::publishReadyFrame")
        self.assertLess(
            publish.index("renderResultStillCurrent"),
            publish.index("std::swap(bufMapScreen, bufMapTemp)"),
        )
        self.assertIn("rejectReadyAsStale", publish)
        current = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::renderRequestStillCurrent"
        )
        self.assertIn("request.version.navigationEpoch == navigationEpoch", current)
        self.assertIn("request.version.styleEpoch == styleEpoch", current)
        self.assertIn("request.version.projectionEpoch == projectionEpoch", current)
        self.assertIn("std::swap(bufMapScreenSize, bufMapTempSize)", publish)
        self.assertIn("lv_canvas_set_buffer(canvasMap, bufMapScreen", publish)
        self.assertIn("lv_obj_clear_flag(canvasMap, LV_OBJ_FLAG_HIDDEN)", publish)
        # The coverage rule is the family's (readyFrameCovered); both keep the
        # viewport-coverage proof ahead of the buffer swap.
        self.assertLess(
            publish.index("readyFrameCovered("),
            publish.index("std::swap(bufMapScreen, bufMapTemp)"),
        )
        for family in (MAP_CAMERA_AMOLED_SOURCE, MAP_CAMERA_EPAPER_SOURCE):
            covered = function_body(family, "bool Maps::readyFrameCovered")
            self.assertIn("map_camera::cropCovered", covered)
            self.assertIn("map_presentation::frameCoversViewport", covered)

    def test_live_route_reuse_is_pixel_exact(self):
        foreground = function_body(MAP_RENDERER_SOURCE, "void Maps::renderLiveForeground")
        self.assertLess(foreground.index("Action::Reuse"), foreground.index("bindMapForegroundCanvas"))
        subprocess.run(
            [sys.executable, str(ESP32_ROOT / "tools/benchmarks/route_foreground.py")],
            check=True,
        )

    def test_live_route_reuse_includes_smooth_style_and_coverage(self):
        foreground = function_body(MAP_RENDERER_SOURCE, "void Maps::renderLiveForeground")
        scene = foreground[:foreground.index("const uint64_t scene =")]
        self.assertIn("fnvMix64(presentationSignature, smooth)", scene)
        self.assertIn("visibleRenderResult.version.sequence", scene)
        for axis in ("x", "y"):
            self.assertIn(f"doubleBits(stableViewportShift.{axis})", scene)
        policy = foreground[foreground.index("auto action ="):foreground.index("cache.prepare(")]
        self.assertNotIn("!smooth", policy)
        self.assertIn("cache.draw(surface, smooth, occlusion)", foreground)

    def test_live_route_reuse_depends_on_loaded_reference_track(self):
        foreground = function_body(MAP_RENDERER_SOURCE, "void Maps::renderLiveForeground")
        self.assertEqual(foreground.count("routeReferenceTrack.state()"), 1)
        self.assertIn("fnvMix64(presentationSignature, reference.revision)", foreground)
        policy = foreground[foreground.index("auto action ="):foreground.index("if (action == LiveRouteCache::Action::Reuse")]
        self.assertIn("canvasValid, reference.hasTrack", policy)
        self.assertNotIn("RouteReferenceTrack::ENABLED", policy)
        self.assertRegex(foreground, r"if \(reference.hasTrack\)\s+RouteReferenceTrack::drawSnapshot")
        self.assertIn("cache.invalidate();", foreground)

    def test_live_route_and_marker_share_presented_frame_transform(self):
        foreground = function_body(MAP_RENDERER_SOURCE, "void Maps::renderLiveForeground")
        marker = function_body(MAP_RENDERER_SOURCE, "void Maps::updatePositionOverlay")
        frame = function_body(
            MAP_RENDERER_SOURCE, "void Maps::updatePresentedFrameTransform"
        )
        self.assertIn("RoutePresentationTransform presentation", foreground)
        self.assertIn("visibleRenderResult.overscanPixels", foreground)
        self.assertIn("presentedPose", foreground)
        self.assertLess(
            foreground.index("!route.hasRoute()"),
            foreground.index("surface.clearAlpha()"),
        )
        self.assertLess(
            foreground.index(
                "presentationSignature == lastForegroundPresentationSignature"
            ),
            foreground.index("surface.clearAlpha()"),
        )
        self.assertLess(
            frame.index("presentationSignature == lastFramePresentationSignature"),
            frame.index("lv_image_set_pivot"),
        )
        self.assertIn("transformAlreadyApplied", frame)
        self.assertIn("presentFramePoint", marker)
        self.assertIn("visibleRenderResult.overscanPixels", marker)
        self.assertIn("lv_image_set_pivot", frame)
        self.assertIn("screenAnchorX", frame)
        self.assertIn("rotationDelta", frame)
        self.assertGreaterEqual(frame.count("frameCoversViewport"), 2)
        self.assertIn("visibleCoversPose", frame)
        self.assertIn("latestCoversPose", frame)
        self.assertNotIn("latestDx < available", frame)
        self.assertIn("map_presentation::presentFramePoint", ROUTE_SOURCE)
        self.assertIn("markerRotationDegrees", marker)
        self.assertIn("navigationActive &&", marker)
        self.assertIn("!presentedPose.headingValid", marker)
        navigation_marker = function_body(
            MAP_RENDERER_SOURCE, "static void drawNavigationMarker"
        )
        self.assertIn("rotatedMarkerPoint", navigation_marker)

    def test_overscan_canvas_position_uses_center_aligned_offset(self):
        frame = function_body(
            MAP_RENDERER_SOURCE, "void Maps::updatePresentedFrameTransform"
        )
        self.assertIn("centerAlignedOffsetForPoint", frame)
        self.assertNotIn(
            "const int16_t targetX = viewportOriginX + screenAnchorX - pivotX",
            frame,
        )
        self.assertNotIn(
            "const int16_t targetY = viewportOriginY + screenAnchorY - pivotY",
            frame,
        )

    def test_guidance_session_accepts_route_or_maneuver_packets(self):
        navigation_signature = function_body(
            MAP_RENDERER_SOURCE, "Maps::navigationSignatureForScreen"
        )
        pose = function_body(
            MAP_RENDERER_SOURCE, "void Maps::updatePresentedPoseForScreen"
        )
        self.assertIn("routeOverlay.hasRoute() || hasCurrentNavigationData()", navigation_signature)
        self.assertIn("routeActive || maneuverActive", pose)
        self.assertIn("headingResolver.resolve", pose)
        self.assertIn("gps.gpsData.heading < 360U", pose)
        semantics = function_body(
            MAP_RENDERER_SOURCE, "void Maps::invalidateRenderSemanticsForScreen"
        )
        self.assertNotIn("routeOverlay.revision()", semantics)
        self.assertIn("posePresenter.resetHeading(nowMs)", semantics)

    def test_prediction_grace_is_bounded_and_reports_transport_freshness(self):
        self.assertIn("fullSpeedPredictionMs = 1500", MAP_PRESENTATION_SOURCE)
        self.assertIn("maximumPredictionMs = 2500", MAP_PRESENTATION_SOURCE)
        self.assertIn("maximumPredictionMeters = 70.0", MAP_PRESENTATION_SOURCE)
        self.assertIn("graceElapsedMs * graceElapsedMs", MAP_PRESENTATION_SOURCE)
        self.assertIn("predictionExhausted", MAP_PRESENTATION_SOURCE)

        pose = function_body(
            MAP_RENDERER_SOURCE, "void Maps::updatePresentedPoseForScreen"
        )
        self.assertIn("bleStats.lastGpsPacketMs", pose)
        self.assertIn("bleStats.gpsPacketCount", pose)
        self.assertIn("fix.timestampMs", pose)
        self.assertIn("poseInputTracker.classify", pose)
        self.assertIn("posePresenter.updateHeading", pose)
        self.assertIn("Action::ObservePhysicalFix", pose)
        self.assertIn(
            "positionSignature != lastPositionSignature_",
            MAP_POSE_INPUT_POLICY_SOURCE,
        )
        self.assertIn('"MAPIO: presentation gpsAgeMs=%lu lastGpsGapMs=%lu "', pose)
        self.assertIn('"predictionExhausted=%u exhaustionCount=%lu "', pose)

        queue = function_body(BLE_SOURCE, "static bool queueMapInput")
        gps_handler = function_body(BLE_SOURCE, "static void handleGpsPayload")
        self.assertIn("lastGpsPacketGapMs", BLE_HEADER_SOURCE)
        self.assertIn("maximumGpsPacketGapMs", BLE_HEADER_SOURCE)
        self.assertIn("gps_input_freshness::acceptsPayload", queue)
        self.assertIn("gpsReceivedAtMs = millis()", queue)
        self.assertIn("input.gpsArrivals.observe(gpsReceivedAtMs)", queue)
        self.assertIn("gpsFreshnessState.accept(arrivals)", gps_handler)
        self.assertIn("batch.firstPacketMs - lastPacketMs", GPS_FRESHNESS_SOURCE)

        self.assertIn(
            '"pose[gpsAgeMs=%lu predictionAgeMs=%lu grace=%d "',
            MAIN_SOURCE,
        )
        self.assertIn(
            '"exhausted=%d exhaustions=%lu lastExhaustedMs=%lu] "',
            MAIN_SOURCE,
        )
        self.assertIn('"gpsGapMs=%lu/%lu] "', MAIN_SOURCE)

        for documentation in (SCHEDULER_DOC, PSRAM_DOC):
            for term in (
                "1 Hz",
                "1.5",
                "2.5",
                "70 metres",
                "missed heartbeat",
            ):
                self.assertIn(term, documentation)

    def test_live_presentation_does_not_overwrite_gesture_transforms(self):
        service = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::serviceRenderPipeline"
        )
        marker = function_body(
            MAP_RENDERER_SOURCE, "void Maps::updatePositionOverlay"
        )
        drag = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::beginDragPreview"
        )
        pinch = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::beginPinchPreview"
        )
        self.assertIn("gestureActive ? false : publishReadyFrame", service)
        self.assertIn("settlementPending && !published", service)
        self.assertIn("presentationGestureOwnsTransforms", marker)
        self.assertIn("LV_OBJ_FLAG_HIDDEN", drag)
        self.assertIn("LV_OBJ_FLAG_HIDDEN", pinch)
        drag_reset = function_body(
            MAP_RENDERER_SOURCE, "void Maps::resetDragPresentationVisuals"
        )
        pinch_reset = function_body(
            MAP_RENDERER_SOURCE, "void Maps::resetPinchPresentationVisuals"
        )
        for reset in (drag_reset, pinch_reset):
            self.assertIn("lastFramePresentationSignature = 0", reset)
            self.assertIn("lastForegroundPresentationSignature = 0", reset)
        pinch_completion = function_body(
            MAP_RENDERER_SOURCE,
            "static void completePinchCanvasSettlement",
        )
        self.assertIn("lv_image_set_scale", pinch_completion)
        self.assertNotIn("lv_image_set_pivot", pinch_completion)

    def test_flat_standalone_gestures_share_one_view_presenter(self):
        # Behaviour is covered by test_map_view_presenter.cpp. These guards
        # only keep every writer of the flat gesture transform on that policy.
        def presenter_branch(signature, phase):
            body = function_body(MAP_RENDERER_SOURCE, signature)
            guard = f"viewPresenter.phase() == map_view_presenter::Phase::{phase}"
            self.assertIn(guard, body)
            return function_body(body, guard)

        release = presenter_branch("uint8_t Maps::commitPinchZoom", "Pinching")
        # Release keeps the scaled frame; nothing puts the old zoom back at 1x.
        self.assertIn("viewPresenter.endPinch(", release)
        self.assertIn("applyViewPresentation();", release)
        # The zoom asked for comes from the picture on screen, and the screen
        # code takes it from the map view rather than from the recognizer.
        self.assertIn("return requested.zoom;", release)
        self.assertNotIn("targetZoom", release)
        self.assertIn(
            "zoom = mapView.commitPinchZoom(decision.targetZoom,",
            MAIN_SCREEN_SOURCE,
        )
        self.assertNotIn("zoom = decision.targetZoom;", MAIN_SCREEN_SOURCE)
        pinch_input = function_body(MAIN_SCREEN_SOURCE, "static void processMapPinchZoom")
        self.assertIn("const bool viewPinch = mapView.isViewPinchActive();", pinch_input)
        self.assertRegex(pinch_input, r"mapPinchController\.update\([^;]+zoom, viewPinch\)")
        self.assertNotIn("resetPinchPresentationVisuals", release)
        self.assertNotIn("settlementPending", release)
        self.assertNotIn("lv_anim", release)
        for signature, phase, call in (
            ("void Maps::updatePinchPreview", "Pinching", "updatePinch("),
            ("void Maps::cancelPinchPreview", "Pinching", "cancelGesture("),
            ("void Maps::updateDragPreview", "Panning", "updatePan("),
            ("void Maps::commitDragPreview", "Panning", "endPan("),
            ("void Maps::handoffDragPreviewToPinch", "Panning",
             "handPanToPinch("),
            ("void Maps::cancelDragPreview", "Panning", "cancelGesture("),
        ):
            branch = presenter_branch(signature, phase)
            self.assertIn(f"viewPresenter.{call}", branch)
            self.assertIn("applyViewPresentation();", branch)
        for signature, call in (
            ("bool Maps::beginDragPreview", "viewPresenter.beginPan("),
            ("bool Maps::beginPinchPreview", "viewPresenter.beginPinch("),
        ):
            begin = function_body(MAP_RENDERER_SOURCE, signature)
            self.assertIn("viewPresenterEligible()", begin)
            self.assertIn(call, begin)

        # The image, the marker and the route read one snapshot, and no
        # animation callback can write the canvas behind it.
        apply = function_body(
            MAP_RENDERER_SOURCE, "void Maps::applyViewPresentation"
        )
        self.assertIn("viewPresenter.snapshot()", apply)
        self.assertIn("map_view_presenter::imageTransformFor", apply)
        self.assertIn("updatePositionOverlay();", apply)
        self.assertNotIn("lv_anim", apply)
        marker = function_body(
            MAP_RENDERER_SOURCE, "void Maps::updatePositionOverlay"
        )
        self.assertIn("viewPresenter.snapshot()", marker)
        self.assertIn("view.placement.toScreen(", marker)
        foreground = function_body(
            MAP_RENDERER_SOURCE, "void Maps::renderLiveForeground"
        )
        self.assertIn("viewPresenter.snapshot()", foreground)
        self.assertIn("presentation.scale = view.placement.scale", foreground)
        self.assertIn("presentation->scale", ROUTE_SOURCE)

        # A raster is judged against the held view before it is taken, and
        # rebased on its own camera in the update that swaps it in.
        publish = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::publishReadyFrame"
        )
        evaluate = publish.index("viewPresenter.evaluate(")
        take = publish.index("renderJobs.takeReady(")
        swap = publish.index("std::swap(bufMapScreen, bufMapTemp)")
        accept = publish.index("viewPresenter.accept(viewRaster(result)")
        self.assertLess(evaluate, take)
        self.assertLess(take, swap)
        self.assertLess(swap, accept)
        self.assertLess(accept, publish.index("applyViewPresentation();", accept))
        self.assertLess(accept, publish.index("renderLiveForeground();", accept))
        raster = function_body(
            MAP_RENDERER_SOURCE, "Maps::viewRaster(const RenderResult &result)"
        )
        self.assertIn("result.projection.config()", raster)
        self.assertNotIn("Maps::point", raster)
        self.assertNotIn("zoomLevel", raster)

        service = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::serviceRenderPipeline"
        )
        self.assertIn("viewPresenter.sample(nowMs)", service)
        self.assertIn("viewPresenter.fingerDown()", service)
        self.assertIn("!viewPresenterEligible()", service)
        # Waiting and easing keep the stable camera's retry path running.
        early_return = service.index("settlementPending && !published")
        stable_camera = service.index("serviceStableCamera(nowMs);")
        self.assertLess(early_return, stable_camera)
        self.assertNotIn("viewPresenter", service[early_return:stable_camera])
        self.assertIn("viewPresenter.retryDue(nowMs)", MAP_CAMERA_AMOLED_SOURCE)
        self.assertIn("viewPresenter.retryDue(nowMs)", MAP_HEADER_SOURCE)
        failure = function_body(MAP_RENDERER_SOURCE, "bool Maps::takeRenderFailure")
        self.assertIn("noteViewRenderFailure(", failure)

        # Lifecycle: the presenter's raster dies with the map objects, and a
        # held view never follows the rider to another tile.
        for signature in (
            "void Maps::deleteMapScrSprites",
            "void Maps::createMapScrSprites",
        ):
            self.assertIn(
                "viewPresenter.reset();",
                function_body(MAP_RENDERER_SOURCE, signature),
            )
        show_tile = function_body(
            MAIN_SCREEN_SOURCE, "static void showMainTile(tileName tile)"
        )
        self.assertIn("mapView.resetViewPresentation();", show_tile)

    def test_route_heading_scan_counts_and_decisions(self):
        import subprocess
        import sys
        replay = ESP32_ROOT / "tools/benchmarks/route_heading.py"
        subprocess.run([sys.executable, str(replay)], check=True)

    def test_course_up_scheduler_honors_legacy_heading_negotiation(self):
        heading = function_body(
            MAIN_SCREEN_SOURCE,
            "static bool currentCourseUpHeading(uint16_t &headingDegrees) {",
        )
        prepare = function_body(
            MAIN_SCREEN_SOURCE, "static bool prepareVisibleMapUpdate"
        )
        self.assertIn("supportsExplicitInvalidGpsHeading", heading)
        self.assertIn("routeOverlay.headingNear", heading)
        self.assertLess(
            heading.index("supportsExplicitInvalidGpsHeading"),
            heading.index("gps.gpsData.headingValid"),
        )
        self.assertIn(
            "uiChangeTracker.take(ui_update_policy::Source::Route)", prepare
        )
        self.assertIn("map_scheduler::observe(nowMs, gpsChanged, routeChanged, currentMapFix)", prepare)
        observe = function_body(MAP_SCHEDULER_AMOLED_SOURCE, "void observe(uint32_t, bool gpsChanged, bool routeChanged")
        self.assertIn("if (gpsChanged || routeChanged)", observe)
        self.assertIn("mapRenderScheduler.observe(course())", observe)

    def test_idle_guidance_screen_keeps_birdseye_3d_enabled(self):
        capture = function_body(
            MAP_RENDERER_SOURCE,
            "Maps::RenderContext Maps::captureRenderContextForScreen",
        )
        render = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::readVectorMap"
        )
        request = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::buildRenderRequestForScreen"
        )
        self.assertIn(
            "context.guidanceScreenActive = guidanceScreenActive",
            capture,
        )
        self.assertIn(
            "buildingsVisible, context.guidanceScreenActive",
            render,
        )
        self.assertIn("navigationSessionActive", capture)
        self.assertIn(
            "else if (!request.context.navigationSessionActive)", request
        )
        self.assertIn(
            "visibleRenderResult.version.navigationEpoch ==",
            request,
        )
        self.assertLess(
            request.index("!request.context.navigationSessionActive"),
            request.index("Course-up frame deferred"),
        )

    def test_render_semantics_key_on_the_zoom_actually_rendered(self):
        # A screen profile may store zoom 0 while the renderer clamps to 1.
        # Keying the per-tick projection check on the raw value but the request
        # on the clamped one flipped the signature every tick, cancelling each
        # render so the screen never published a frame.
        clamp = "requestedZoom = map_transform::clampRuntimeZoom(requestedZoom)"
        semantics = function_body(
            MAP_RENDERER_SOURCE, "void Maps::invalidateRenderSemanticsForScreen"
        )
        request = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::buildRenderRequestForScreen"
        )
        self.assertIn(clamp, semantics)
        self.assertLess(semantics.index(clamp),
                        semantics.index("projectionSignature("))
        self.assertIn(clamp, request)
        self.assertLess(request.index(clamp),
                        request.index("request.zoom = requestedZoom"))

    def test_position_only_requests_do_not_cancel_active_render(self):
        job = (ESP32_ROOT / "lib" / "maps" / "src" / "mapRenderJob.hpp").read_text(
            encoding="utf-8"
        )
        self.assertIn("Version::sameFrame(active_, latest_)", job)
        self.assertIn("state_ == State::Ready", job)
        self.assertIn("requestCancellation", job)
        self.assertIn("gMapRenderCancellationGeneration", MAP_RENDERER_SOURCE)
        take = function_body(MAP_RENDERER_SOURCE, "bool Maps::takeWorkerRequest")
        worker = function_body(MAP_RENDERER_SOURCE, "void Maps::renderWorkerLoop")
        self.assertIn("request.cancellationGeneration", take)
        self.assertIn("request.cancellationGeneration", worker)
        current = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::renderRequestStillCurrent"
        )
        self.assertNotIn("routeRevision", current)

    def test_a_real_turn_replaces_the_frame_that_faces_the_old_street(self):
        request = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::buildRenderRequestForScreen"
        )
        self.assertIn("-posePresenter.settledHeading()", request)
        self.assertIn(
            "renderer_tuning::preparesTurns(request.context.tuning.profile, movingGuidance)",
            request,
        )
        submit = function_body(MAP_RENDERER_SOURCE, "bool Maps::submitRenderRequest")
        stop = submit.index("turnedAwayStop_.take(")
        # The stop also lets an already queued prepared turn start sooner.
        self.assertLess(stop, submit.index("kTurnQueueLimitMs"))
        self.assertLess(stop, submit.index("renderJobs.submit(request.version)"))
        self.assertIn("Source::Measured", submit[:stop])
        self.assertIn("!cameraHeadingValid_", submit[:stop])
        take = function_body(MAP_RENDERER_SOURCE, "bool Maps::takeWorkerRequest")
        recorded = take[take.index("activeCourseBearing_.reset();") :]
        recorded = recorded[: recorded.index("activeCourseBearing_ = request.rotationRad;")]
        self.assertIn("!request.cameraTurn", recorded)
        self.assertIn("RenderDetail::Full", recorded)
        self.assertIn("RenderDetail::UpgradeStreetPreview", recorded)
        publish = function_body(MAP_RENDERER_SOURCE, "bool Maps::publishReadyFrame")
        self.assertRegex(
            publish,
            r"if \(!isStreetsOnly\(result\.detail\)\)\s+turnedAwayStop_\.completeMapShown\(\);",
        )

    def test_a_turn_without_a_prepared_view_shows_its_streets_first(self):
        request = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::buildRenderRequestForScreen"
        )
        left = request[request.index("const bool leftShownStreet") :]
        left = left[: left.index(";")]
        for condition in (
            "movingGuidance",
            "Source::Measured",
            "publishedMapFound",
            "renderResultStillCurrent(visibleRenderResult)",
            "facesAnotherStreet(visibleRenderResult.rotationRad",
        ):
            self.assertIn(condition, left)
        # A later corner waits until the map faces the street being ridden.
        self.assertLess(
            request.index("!leftShownStreet && guidanceScreenActive"),
            request.index("map_camera::upcomingCameraTurn("),
        )
        submit = function_body(MAP_RENDERER_SOURCE, "bool Maps::submitRenderRequest")
        queue = submit[submit.index("kTurnQueueLimitMs = ") :]
        self.assertIn(
            "request.detail != RenderDetail::TryTurnPreview",
            queue[: queue.index("return true;")],
        )
        worker = function_body(MAP_RENDERER_SOURCE, "void Maps::renderWorkerLoop")
        # Streets in memory are drawn without card access. A turn beyond the
        # loaded blocks reads them first and still shows its streets early.
        covered = worker.index("bool streetsLoaded = turnedStreets && preparedScene.covers(")
        loads = worker.index("streetsLoaded = prepareMapScene(request, result);")
        streets = worker.index("if (streetsLoaded && !shouldCancelMapRenderWork())")
        self.assertIn(
            "} else if (request.detail == RenderDetail::TryTurnPreview",
            worker[covered:loads],
        )
        self.assertLess(covered, loads)
        self.assertLess(loads, streets)
        self.assertLess(
            streets, worker.index("const bool blocksLoaded = prepareMapScene(")
        )
        # A route refresh may not reject the view: the route is drawn live.
        pair = MAP_HEADER_SOURCE[MAP_HEADER_SOURCE.index("static bool isExitPreviewPair") :]
        self.assertNotIn("TryTurnPreview", pair[: pair.index("}")])

    def test_building_admission_is_spatial_bounded_and_allocation_only_fallback(self):
        render = function_body(MAP_RENDERER_SOURCE, "bool Maps::readVectorMap")
        self.assertIn("map_building_admission::retainNearest", render)
        self.assertIn("map_building_admission::select", render)
        self.assertIn(
            "const map_building_admission::Quotas &quotas = context.tuning.buildings",
            render,
        )
        self.assertIn("maximumExtrudedRecords", BUILDING_ADMISSION_SOURCE)
        self.assertIn("admissionDiagnostics.flat", render)
        self.assertIn("buildingAllocationFailed", render)
        self.assertIn('failure=allocation fallback=bounded-flat', render)
        self.assertIn('fallbackDiagnostics.allocationFallback = true', render)
        self.assertIn("throw std::bad_alloc()", render)
        self.assertIn("drewFootprint", render)
        self.assertEqual(
            render.count("++renderedBuildings;"),
            2,
            "normal and bounded-flat passes both report rendered buildings",
        )
        self.assertNotIn("deadline", render.lower())
        self.assertNotIn("kMaximumBuildingRenderTimeMs", MAP_HEADER_SOURCE)
        self.assertIn("CourtyardPolicy::SolidRoofFallback", render)
        self.assertIn("const bool preserveCourtyards", render)
        self.assertNotIn("++courtyardDeferred;\n          continue;", render)
        self.assertNotIn(
            "admissionDiagnostics.deferred + metadataDeferredBuildings +\n"
            "        courtyardDeferred",
            render,
        )

    def test_late_worker_exit_has_an_explicit_restart_handoff(self):
        stop = function_body(MAP_RENDERER_SOURCE, "bool Maps::stopRenderWorker")
        recover = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::recoverRenderWorkerIfNeeded"
        )
        service = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::serviceRenderPipeline"
        )
        self.assertIn("renderWorkerRestartAfterExit.store(true", stop)
        self.assertIn("renderWorkerExited.load", recover)
        self.assertIn("startRenderWorker()", recover)
        self.assertIn("recoverRenderWorkerIfNeeded", service)

        activation = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::requestVectorMapFolderActivation"
        )
        self.assertIn("renderWorkerRestartAfterExit.load", activation)
        self.assertIn("recoverRenderWorkerIfNeeded", activation)

    def test_runtime_map_probe_and_switch_are_worker_control_jobs(self):
        loop = function_body(MAIN_SOURCE, "void loop()")
        self.assertIn("requestVectorMapFolderActivation", loop)
        self.assertIn("takeVectorMapFolderActivationResult", loop)
        self.assertNotIn("probeVectorMapFolder(", loop)
        self.assertNotIn("setVectorMapFolder(", loop)

        control = function_body(
            MAP_RENDERER_SOURCE,
            "bool Maps::processPendingVectorMapActivation",
        )
        self.assertIn("activateVectorMapFolderOnStorageOwner(request.folder)",
                      control)
        self.assertIn("map_probe_diagnostics::Code::ResourceRejected", control)
        boot = function_body(MAIN_SOURCE, "void setup()")
        self.assertLess(boot.index("probeDeferred = true"),
                        boot.index("mapInstaller.rollbackActiveMap("))
        self.assertIn("if (!probeDeferred)", boot)
        # Boot and runtime share one probe-then-switch path that validates the
        # label font once and keeps the old root when the switch fails.
        activate = function_body(
            MAP_RENDERER_SOURCE,
            "Maps::activateVectorMapFolderOnStorageOwner",
        )
        probe = activate.index(
            "probeVectorMapFolderOnStorageOwner(folder, &validatedFont)")
        switch = activate.index("switchVectorMapFolderOnStorageOwner(")
        self.assertIn("folder, &validatedFont, result.formatVersion)", activate[switch:])
        self.assertLess(probe, switch)
        self.assertLess(activate.index("if (result.loaded())"), switch)
        self.assertIn("map_probe_diagnostics::Code::RootSwitchFailed", activate)
        boot = function_body(
            MAP_RENDERER_SOURCE, "Maps::activateVectorMapFolderDetailed"
        )
        self.assertIn("activateVectorMapFolderOnStorageOwner(folder)", boot)
        self.assertIn("finalizeVectorMapFolderSwitchOnUi()", boot)
        self.assertIn("gMapRenderControlOperation.store(true", control)
        self.assertIn("gMapRenderControlOperation.store(false", control)
        self.assertIn("WakeReason::Transfer", control)

        cancellation = function_body(
            MAP_RENDERER_SOURCE, "bool shouldCancelMapRenderWork"
        )
        self.assertIn("shouldCancelWorkerOperation", cancellation)

        result = function_body(
            MAP_RENDERER_SOURCE,
            "bool Maps::takeVectorMapFolderActivationResult",
        )
        self.assertIn("if (result.loaded)", result)
        self.assertIn("result.probe = completedVectorMapActivation.probe", result)
        self.assertIn("isPosMoved = true", result)
        self.assertIn("redrawMap = true", result)

    def test_runtime_map_activation_retries_transient_enqueue_failures(self):
        loop = function_body(MAIN_SOURCE, "void loop()")
        self.assertEqual(loop.count("requestVectorMapFolderActivation"), 1)
        self.assertIn("pendingMapRendererActivation.rendererQueued = true", loop)
        self.assertIn("kMapRendererActivationQueueTimeoutMs", loop)
        self.assertIn("queueAttemptStartedMs", MAIN_SOURCE)
        self.assertNotIn(
            "acknowledgeActivatedMapRoot(activatedMapRoot, false)", loop
        )

    def test_map_recovery_and_availability_are_persisted_to_sd_diagnostics(self):
        setup = function_body(MAIN_SOURCE, "void setup()")
        loop = function_body(MAIN_SOURCE, "void loop()")
        for event in (
            '"recovery_checked"',
            '"active_selection"',
            '"renderer_probe"',
            '"rollback_completed"',
            '"boot_selection_final"',
        ):
            self.assertIn(event, setup)
        self.assertIn("activateVectorMapFolderDetailed", setup)
        self.assertIn('recordHealth("ready")', setup)
        self.assertIn("takeMapAvailabilityTransition", loop)
        self.assertIn("bleNavServer.noteMapAvailabilityChanged()", loop)
        self.assertIn('"runtime_map_unavailable"', loop)
        self.assertIn('"map_data_not_found"', loop)

        publish = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::publishReadyFrame"
        )
        self.assertIn(
            "!mapAvailabilityKnown || "
            "mapAvailabilityAvailable != result.mapFound",
            publish,
        )

        ble_source = (
            ESP32_ROOT / "lib" / "ble_navigation" / "ble_navigation.cpp"
        ).read_text(encoding="utf-8")
        self.assertIn("mapStateKnown", ble_source)
        self.assertIn("mapView.hasPublishedMapFrame()", ble_source)

    def test_missing_map_notice_refreshes_on_the_ui_task_above_the_route(self):
        # Rendering the text into a cached base map leaves it in the previous
        # language at rest, and the route drawn on top can cross the words.
        publish = function_body(MAP_RENDERER_SOURCE, "bool Maps::publishReadyFrame")
        overlay = function_body(MAP_RENDERER_SOURCE, "void Maps::updatePositionOverlay")
        destroy = function_body(MAP_RENDERER_SOURCE, "void Maps::deleteMapScrSprites")
        self.assertNotIn("showNoMap(", publish)
        self.assertIn("mapMessage.update(positionOverlay", overlay)
        self.assertIn("publishedMapFrame && !publishedMapFound", overlay)
        self.assertIn("mapMessage = {}", destroy)
        self.assertNotIn("generateVectorMap(", overlay)

        # Both notices use the same component in the device and host render.
        message = (ESP32_ROOT / "lib/gui/src/mapAvailabilityMessage.hpp").read_text()
        self.assertIn("i18n::activeLanguage()", message)
        self.assertIn("LV_OPA_COVER", message)
        self.assertIn("LV_OBJ_FLAG_HIDDEN", message)
        strings = {
            entry["name"]: entry["en"]
            for entry in json.loads(
                (ESP32_ROOT / "i18n" / "device-strings.json").read_text(
                    encoding="utf-8"))["strings"]
        }
        for name, text in (
            ("MapNoMapForArea", "No map for this area"),
            ("MapDownloadHint", "Download a map\nin the Bicino app"),
            ("MapNoSdCard", "No microSD card"),
            # One line: a second line would sit under the rider position marker.
            ("MapInsertSdHint", "Insert a microSD card and restart"),
        ):
            self.assertIn("i18n::Text::" + name, message)
            self.assertEqual(strings[name], text)

    def test_initial_map_canvas_allocation_does_not_stop_control_worker(self):
        create = function_body(MAP_RENDERER_SOURCE, "void Maps::createMapScrSprites")
        self.assertIn("workerCanOwnFrameStorage", create)
        self.assertIn("frameStorageMustMove && workerCanOwnFrameStorage", create)

    def test_route_is_not_baked_into_worker_base_frame(self):
        render = function_body(MAP_RENDERER_SOURCE, "bool Maps::readVectorMap")
        worker = function_body(MAP_RENDERER_SOURCE, "void Maps::renderWorkerLoop")
        foreground = function_body(MAP_RENDERER_SOURCE, "void Maps::renderLiveForeground")
        route_handler = function_body(
            (ESP32_ROOT / "lib" / "ble_navigation" / "ble_navigation.cpp").read_text(
                encoding="utf-8"
            ),
            "static void handleRouteGeometryPayload",
        )
        self.assertNotIn("drawRoute", render)
        self.assertNotIn("drawSnapshot", worker)
        self.assertIn("RouteOverlay::drawSnapshot", foreground)
        self.assertIn("hadRoute != routeOverlay.hasRoute()", route_handler)

    def test_main_screen_entry_defers_first_render_to_configured_screen(self):
        load = function_body(LVGL_SETUP_SOURCE, "void loadMainScreen")
        self.assertEqual(load.count("main_screen_entry_policy::enter("), 1)
        self.assertEqual(load.count("showConfiguredDefaultMainScreen()"), 1)
        self.assertNotIn("generateVectorMap", load)
        self.assertNotIn("displayMap", load)

    def test_post_pairing_navigation_can_reenter_map(self):
        route_handler = function_body(
            BLE_SOURCE, "static void handleRouteGeometryPayload"
        )
        gps_handler = function_body(BLE_SOURCE, "static void handleGpsPayload")
        ownership_update = function_body(
            WAITING_SCREEN_SOURCE, "void updateWaitingOwnershipStatus"
        )
        pending_transition = function_body(
            WAITING_SCREEN_SOURCE, "void checkPendingMapTransition"
        )

        self.assertEqual(route_handler.count("noteNavigationInputForMapEntry()"), 1)
        self.assertEqual(gps_handler.count("noteNavigationInputForMapEntry()"), 1)
        self.assertLess(
            route_handler.index("noteNavigationInputForMapEntry()"),
            route_handler.index("if (routeUnchanged)"),
        )
        self.assertIn("mapReentryPolicy.updatePhase(phase)", ownership_update)
        self.assertIn("pendingTransitionToMap = false", ownership_update)
        self.assertIn("mapReentryPolicy.allowsPendingMapEntry()", pending_transition)
        ble_process = function_body(BLE_SOURCE, "void BLENavigationServer::process()")
        self.assertLess(
            ble_process.index("applyPendingOwnershipUiUpdate();"),
            ble_process.index("processPendingMapInputs();"),
        )

    def test_matched_ownership_commands_always_queue_ui_snapshot(self):
        auth_handler = function_body(BLE_SOURCE, "static void handleAuthPayload")
        self.assertEqual(
            auth_handler.count(
                "ownership_ui_dispatch_policy::dispatchMatchedCommand("
            ),
            1,
        )
        self.assertEqual(auth_handler.count("queueOwnershipUiUpdate();"), 1)

    def test_map_profile_transition_waits_for_new_frame_publication(self):
        show = function_body(MAIN_SCREEN_SOURCE, "static void showMainTile")
        self.assertNotIn("mapWasVisible", show)
        self.assertLess(
            show.index("lv_obj_add_flag(mapTile, LV_OBJ_FLAG_HIDDEN)"),
            show.index("mapTileTransition.begin()"),
        )

        prepare = function_body(
            MAIN_SCREEN_SOURCE, "static bool prepareVisibleMapUpdate"
        )
        self.assertIn("acceptPublishedMapFrame(nowMs)", prepare)
        accept = function_body(
            MAIN_SCREEN_SOURCE, "static void acceptPublishedMapFrame"
        )
        self.assertIn("mapTileTransition.noteFramePublished()", accept)
        self.assertLess(
            accept.index("mapTileTransition.noteFramePublished()"),
            accept.index("revealPendingMapTileIfReady()"),
        )

    def test_non_map_screens_render_ahead_without_overwriting_ready_frame(self):
        show = function_body(MAIN_SCREEN_SOURCE, "static void showMainTile")
        self.assertIn("prepareNextMapScreenRenderAhead(tile);", show)
        # Stats -> Speed -> Map with 3D details off keeps the same pending job.
        self.assertLess(
            show.index("const bool leavingMap = isMapBackedTile(activeTile) && !isMapBackedTile(tile)"),
            show.index("activeTile = tile;"),
        )
        self.assertRegex(show, r"if \(leavingMap\) \{\s*mapView.releaseRouteCoverageOnScreenExit\(\);\s*mapRenderAheadPending = false;")
        self.assertEqual(show.count("releaseRouteCoverageOnScreenExit()"), 1)
        self.assertLess(
            show.index("mapView.serviceRenderPipeline(nowMs)"),
            show.index("requestMapRender(map_render_policy::Reason::Screen)"),
        )
        self.assertIn("mapView.hasPendingRenderForCurrentScreen()", show)

        render_ahead = function_body(
            MAIN_SCREEN_SOURCE, "static void prepareNextMapScreenRenderAhead"
        )
        self.assertIn("mapView.prepareVectorMapForScreen", render_ahead)
        self.assertIn("mapView.isPosMoved = false", render_ahead)
        self.assertIn("mapView.redrawMap = false", render_ahead)

        renderer_prepare = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::prepareVectorMapForScreen"
        )
        self.assertIn("buildRenderRequestForScreen", renderer_prepare)
        self.assertIn("submitRenderRequest(request)", renderer_prepare)
        for forbidden in (
            "heap_caps_malloc",
            "ensureMapScreenBuffer",
            "ensureMapTempBuffer",
            "readVectorMap",
            "lv_canvas_set_buffer",
        ):
            self.assertNotIn(forbidden, renderer_prepare)

        pending = function_body(
            MAP_RENDERER_SOURCE,
            "bool Maps::hasPendingRenderForCurrentScreen",
        )
        self.assertIn("renderRequestStillCurrent(latestRenderRequest)", pending)

    def test_render_ahead_captures_destination_profile_semantics(self):
        build = function_body(
            MAP_RENDERER_SOURCE, "bool Maps::buildRenderRequestForScreen"
        )
        self.assertIn("guidanceScreenActive", build)
        self.assertIn("captureRenderContextForScreen", build)
        self.assertIn("navigationSignatureForScreen", build)
        self.assertIn("request.birdsEye", build)

    def test_map_transition_logs_render_ahead_latency(self):
        reveal = function_body(
            MAIN_SCREEN_SOURCE, "static void revealPendingMapTileIfReady() {"
        )
        self.assertIn("map transition visible after %lu ms", reveal)
        self.assertIn("mapTileTransitionUsedRenderAhead", reveal)


if __name__ == "__main__":
    unittest.main()
