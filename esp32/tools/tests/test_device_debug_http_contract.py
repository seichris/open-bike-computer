from pathlib import Path
import unittest
import json
import subprocess
import tempfile


ROOT = Path(__file__).parents[2]
HTTP = (ROOT / "lib/device_debug/device_debug_http.cpp").read_text(
    encoding="utf-8"
)
PANEL = (ROOT / "lib/panel/WAVESHARE_AMOLED_175.cpp").read_text(
    encoding="utf-8"
)
BLE = (ROOT / "lib/ble_navigation/ble_navigation.cpp").read_text(
    encoding="utf-8"
)
INPUT = (ROOT / "lib/device_debug/device_debug_input.cpp").read_text(
    encoding="utf-8"
)
MAIN = (ROOT / "src/main.cpp").read_text(encoding="utf-8")
MAIN_SCREEN = (ROOT / "lib/gui/src/mainScr.cpp").read_text(encoding="utf-8")
JSON_BUILDER = (ROOT / "lib/status_json/json_builder.hpp").read_text(encoding="utf-8")
RENDERER_DIAGNOSTICS = (
    ROOT / "lib/renderer_diagnostics/renderer_diagnostics.cpp"
).read_text(encoding="utf-8")
TRANSFER_HTTP = (
    ROOT / "lib/device_transfer/device_transfer_http.cpp"
).read_text(encoding="utf-8")
IOS_TRANSFER_MANAGER = (
    ROOT.parent
    / "ios-app/BikeComputer/BikeComputer/Managers/DeviceTransferManager.swift"
).read_text(encoding="utf-8")
IOS_SETTINGS = (
    ROOT.parent / "ios-app/BikeComputer/BikeComputer/Views/SettingsView.swift"
).read_text(encoding="utf-8")
IOS_SECURE_BENCHMARK = (
    ROOT.parent
    / "ios-app/BikeComputer/BikeComputer/Managers/SecureRendererBenchmarkController.swift"
).read_text(encoding="utf-8")
IOS_BENCHMARK_GATES = (
    ROOT.parent
    / "ios-app/BikeComputer/BikeComputer/Resources/renderer-benchmark-gates-v1.json"
).read_bytes()
FIRMWARE_BENCHMARK_GATES = (
    ROOT / "tools/renderer_benchmark_gates.json"
).read_bytes()
RENDERER_BENCHMARK_DOC = (
    ROOT.parent / "docs/renderer-benchmark.md"
).read_text(encoding="utf-8")
LV_CONFIG = (ROOT / "lib/lvgl/lv_conf.h").read_text(encoding="utf-8")
LV_CONFIG_TEMPLATE = (ROOT / "tools/lv_conf_template.h").read_text(
    encoding="utf-8"
)


class DeviceDebugHttpContractTests(unittest.TestCase):
    def test_panel_recorder_retires_its_storage_before_shutdown_drains(self):
        video = (ROOT / "lib/device_debug/panel_video.cpp").read_text()
        shutdown = MAIN[MAIN.index("power.configureShutdown("):]
        self.assertLess(shutdown.index("panel_video::beginShutdown()"),
                        shutdown.index("panel_video::pollShutdownQuiescence()"))
        self.assertLess(shutdown.index("panel_video::pollShutdownQuiescence()"),
                        shutdown.index("storage.pollShutdownQuiescence()"))
        stop = video[video.index("void beginShutdown() {"):video.index("void poll(uint32_t now)")]
        self.assertIn("shuttingDown.store(true)", stop)
        self.assertIn("active.store(false)", stop)
        self.assertIn("!finished.load()", stop)
        startup = video[video.index("void recordFrames(void *)"):video.index("void exportFrames(void *)")]
        self.assertLess(startup.index("active.store(descriptor >= 0)"),
                        startup.index("if (shuttingDown.load())"))
        export = video[video.index("void exportFrames(void *)"):video.index("bool isRecordingName(")]
        self.assertIn("while (healthy && !shuttingDown.load())", export)
        self.assertLess(export.index("storage.closeDescriptor(descriptor)"),
                        export.index("finished.store(true)"))

    def test_shared_json_builder_preserves_wire_values(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "json-builder"
            subprocess.run(["g++", "-std=c++17", "-Wall", "-Wextra", "-Werror",
                str(ROOT / "tools/tests/json_builder_harness.cpp"),
                "-o", str(executable)], check=True)
            result = subprocess.run([str(executable)], check=True,
                                    capture_output=True, text=True)
        decoded = json.loads(result.stdout)
        self.assertEqual(decoded["unsigned"], 18446744073709551615)
        self.assertEqual(decoded["signed"], -9223372036854775808)
        self.assertEqual(decoded["byte"], 255)
        self.assertEqual(decoded["text"], '"\\\b\f\n\r\t' + chr(1) + "é")
        self.assertEqual(decoded["nullText"], "")
        self.assertEqual(decoded["view"], "prefix")
        self.assertEqual(decoded["requestId"], 4294967295)

    def test_ios_secure_benchmark_keeps_session_credentials_in_memory(self):
        self.assertTrue(IOS_SECURE_BENCHMARK.startswith("#if DEBUG\n"))
        for contract in (
            "DeviceTransferPinnedSessionFactory.make",
            'private static let tokenHeader = "X-BikeComputer-Transfer-Token"',
            "URLSessionConfiguration.ephemeral",
            "configuration.connectionProxyDictionary = [:]",
            "MapStreamAppBuildIdentity.current",
            'deviceStorageBackend == "sdmmc"',
            "deviceStoragePowerCycleRequired == false",
            "UIApplication.shared.isIdleTimerDisabled",
            "RendererBenchmarkEvidenceSecurityPolicy.isSecretFree",
            "RideDiagnosticsStoredZipWriter.write",
            "checksums.sha256",
        ):
            self.assertIn(contract, IOS_SECURE_BENCHMARK)
        self.assertNotIn("UIPasteboard", IOS_SECURE_BENCHMARK)
        self.assertNotIn("http://", IOS_SECURE_BENCHMARK)
        self.assertNotIn("session-file", IOS_SECURE_BENCHMARK)
        # The CLI has a separately authorized external session path. Its
        # documentation must not imply that the in-app console exports secrets.
        self.assertIn(
            "ordinary iOS console intentionally does not export this file",
            RENDERER_BENCHMARK_DOC,
        )

    def test_ios_and_firmware_benchmark_gates_are_identical(self):
        self.assertEqual(IOS_BENCHMARK_GATES, FIRMWARE_BENCHMARK_GATES)

    def test_http_consumers_declare_direct_wifi_dependency_in_every_profile(self):
        # PlatformIO deep LDF only copies a circular dependency's own include
        # directory. HTTP public types embed WiFiServer/WiFiClient, so relying
        # on the circular device_transfer edge drops WiFi/Network include dirs.
        for relative in (
            "device_debug/device_debug_http.hpp",
            "firmware_update/firmware_update_http.hpp",
            "map_transfer_http/map_transfer_http.hpp",
            "ride_diagnostics/ride_diagnostics_http.hpp",
        ):
            header = (ROOT / "lib" / relative).read_text(encoding="utf-8")
            direct = header.index("#include <WiFi.h>")
            transport = header.index('#include "../device_transfer/device_transfer_http.hpp"')
            self.assertLess(direct, transport, relative)
            # Include must remain unconditional for ordinary/production stubs,
            # not just the remote-debug or diagnostics profiles.
            self.assertNotIn("#if", header[:direct], relative)

    def test_ordinary_builds_compile_only_route_free_debug_stubs(self):
        real_implementation = HTTP.index("#if DEVICE_REMOTE_DEBUG")
        route_registration = HTTP.index(
            'server_->registerHandler("/device-debug/", this)'
        )
        stub_branch = HTTP.rindex("#else")
        self.assertLess(real_implementation, route_registration)
        self.assertLess(route_registration, stub_branch)
        self.assertIn("bool DeviceDebugHttp::takeWakeRequest() { return false; }", HTTP)

    def test_shell_is_mode_gated_but_secret_free(self):
        handler = HTTP[
            HTTP.index("bool DeviceDebugHttp::handleRequest") :
            HTTP.index(
                "bool DeviceDebugHttp::allowShortUnauthenticatedResponseCompletion"
            )
        ]
        mode_gate = handler.index("requireMode(client)")
        shell = handler.index('request.path == "/device-debug/"')
        authorization = handler.index("authorize(request, client)")
        self.assertLess(mode_gate, shell)
        self.assertLess(shell, authorization)

    def test_pointer_rechecks_revocation_after_bounded_body_read(self):
        pointer = HTTP[
            HTTP.index("bool DeviceDebugHttp::handlePointer") :
            HTTP.index("bool DeviceDebugHttp::handleWake")
        ]
        self.assertLess(
            pointer.index("validatePointerEnvelope"),
            pointer.index("readHttpBody"),
        )
        self.assertLess(
            pointer.index("readHttpBody"),
            pointer.index("server_->isRequestAuthorized(request)"),
        )
        self.assertLess(
            pointer.index("server_->isRequestAuthorized(request)"),
            pointer.index(
                "displayPowerManager.state()",
                pointer.index("server_->isRequestAuthorized(request)"),
            ),
        )
        self.assertLess(
            pointer.index("displayPowerManager.state()", pointer.index("readHttpBody")),
            pointer.index("deserializeJson"),
        )

    def test_renderer_metrics_are_authenticated_bounded_and_rate_limited(self):
        handler = HTTP[
            HTTP.index("bool DeviceDebugHttp::handleRequest") :
            HTTP.index(
                "bool DeviceDebugHttp::allowShortUnauthenticatedResponseCompletion"
            )
        ]
        authorization = handler.index("authorize(request, client)")
        metrics_route = handler.index('"/device-debug/v1/metrics"')
        window_route = handler.index('"/device-debug/v1/metrics/window"')
        self.assertLess(authorization, metrics_route)
        self.assertLess(authorization, window_route)

        metrics = HTTP[
            HTTP.index("bool DeviceDebugHttp::handleRendererMetrics") :
            HTTP.index("bool DeviceDebugHttp::handleRendererWindow")
        ]
        self.assertIn("kMetricsResponseMinimumIntervalMs", metrics)
        self.assertIn("metrics_rate_limited", metrics)
        self.assertIn("metrics_memory", metrics)
        self.assertIn("body.empty()", metrics)

        window = HTTP[
            HTTP.index("bool DeviceDebugHttp::handleRendererWindow") :
            HTTP.index("bool DeviceDebugHttp::handleFrame")
        ]
        self.assertIn("kRendererWindowMinimumIntervalMs", window)
        self.assertIn("renderer_window_rate_limited", window)
        self.assertIn("kRendererWindowBodyMaximumBytes", window)
        self.assertLess(
            window.index("readHttpBody"),
            window.index("server_->isRequestAuthorized(request)"),
        )
        self.assertLess(
            window.index("server_->isRequestAuthorized(request)"),
            window.index("xQueueOverwrite"),
        )

    def test_renderer_snapshot_timestamp_is_captured_with_marker_state(self):
        snapshot = RENDERER_DIAGNOSTICS[
            RENDERER_DIAGNOSTICS.index("Snapshot snapshot()") :
            RENDERER_DIAGNOSTICS.index("std::string toJson")
        ]
        self.assertLess(snapshot.index("portENTER_CRITICAL"), snapshot.index("millis()"))
        self.assertLess(snapshot.index("millis()"), snapshot.index("diagnosticsState->snapshot"))
        metrics = HTTP[
            HTTP.index("bool DeviceDebugHttp::handleRendererMetrics") :
            HTTP.index("bool DeviceDebugHttp::handleRendererWindow")
        ]
        self.assertIn("renderer_diagnostics::snapshot()", metrics)

    def test_renderer_metrics_expose_non_secret_crypto_resource_counters(self):
        for field in (
            r'\"cryptoCountersScope\":\"window\"',
            r'\"cryptoHeadroomRejections\"',
            r'\"cryptoOperationFailures\"',
        ):
            self.assertIn(field, RENDERER_DIAGNOSTICS)
        self.assertNotIn("sessionToken", RENDERER_DIAGNOSTICS)
        self.assertNotIn("apPassphrase", RENDERER_DIAGNOSTICS)

    def test_renderer_dma_minima_include_bounded_phase_attribution(self):
        for field in (
            r'\"windowMinimumFreeAttribution\"',
            r'\"windowMinimumLargestBlockAttribution\"',
            r'\"phase\"',
            r'\"observedAtMs\"',
            r'\"value\"',
            r'\"frameTransferActive\"',
        ):
            self.assertIn(field, RENDERER_DIAGNOSTICS)
        for phase in (
            "SessionStart",
            "SessionEnd",
            "WindowStart",
            "Periodic",
            "RenderComplete",
            "MetricsSnapshot",
        ):
            self.assertIn(
                f"MemoryObservationPhase::{phase}", RENDERER_DIAGNOSTICS
            )

    def test_frame_transfer_overlap_scope_excludes_empty_and_stale_responses(self):
        frame = HTTP[
            HTTP.index("bool DeviceDebugHttp::handleFrame") :
            HTTP.index("bool DeviceDebugHttp::handlePointer")
        ]
        scope = frame.index("RendererFrameTransferScope frameTransferScope;")
        stale = frame.index("!timestampAtOrAfter")
        response = frame.index("const uint32_t responseStartedMs")
        release = frame.index("frameStore().releaseSnapshot()", scope)
        self.assertLess(stale, scope)
        self.assertLess(scope, response)
        self.assertLess(response, release)
        self.assertIn("setFrameTransferActive(true)", HTTP)
        self.assertIn("setFrameTransferActive(false)", HTTP)

    def test_renderer_metrics_serialize_without_small_internal_stream_buffers(self):
        self.assertIn("using status_json::JsonBuilder;", RENDERER_DIAGNOSTICS)
        self.assertIn("status_json::JsonBuilder body;", HTTP)
        self.assertIn("class JsonBuilder", JSON_BUILDER)
        self.assertIn("body_.reserve(4096);", JSON_BUILDER)
        self.assertIn("std::to_chars", JSON_BUILDER)
        self.assertIn("struct EscapedText", JSON_BUILDER)
        self.assertNotIn("std::string jsonEscape", RENDERER_DIAGNOSTICS)
        self.assertNotIn("std::ostringstream", RENDERER_DIAGNOSTICS)

    def test_checkpoint_frame_floor_skips_stale_pixels_before_transfer(self):
        frame = HTTP[
            HTTP.index("bool DeviceDebugHttp::handleFrame") :
            HTTP.index("bool DeviceDebugHttp::handlePointer")
        ]
        self.assertIn("parseFrameRequestPath", frame)
        self.assertIn("query.hasCapturedAtOrAfter", frame)
        self.assertIn("timestampAtOrAfter", frame)
        stale_check = frame.index("!timestampAtOrAfter")
        release = frame.index("frameStore().releaseSnapshot()", stale_check)
        no_content = frame.index("sendHttpHead(client, 204, 0)", release)
        payload = frame.index("snapshot.payloadBytes", no_content)
        self.assertLess(stale_check, release)
        self.assertLess(release, no_content)
        self.assertLess(no_content, payload)

    def test_checkpoint_frame_stream_yields_between_bounded_tls_writes(self):
        frame = HTTP[
            HTTP.index("bool DeviceDebugHttp::handleFrame") :
            HTTP.index("bool DeviceDebugHttp::handlePointer")
        ]
        writer = TRANSFER_HTTP[
            TRANSFER_HTTP.index("bool writeHttpBytes") :
            TRANSFER_HTTP.index("bool sendHttpJson")
        ]
        self.assertIn("kFrameResponseChunkBytes = 2048", HTTP)
        self.assertIn("kFrameResponseInterChunkDelayMs = 1", HTTP)
        self.assertIn("kFrameResponseChunkBytes,", frame)
        self.assertIn("kFrameResponseInterChunkDelayMs", frame)
        self.assertIn("response_write_policy::budget(", writer)
        self.assertIn("vTaskDelay(pdMS_TO_TICKS(budget.delayMs))", writer)

    def test_non_secret_benchmark_state_uses_forced_psram(self):
        self.assertIn("State *diagnosticsState = nullptr;", RENDERER_DIAGNOSTICS)
        self.assertIn("MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT", RENDERER_DIAGNOSTICS)
        self.assertIn("transfer credentials never enter it", RENDERER_DIAGNOSTICS)
        self.assertIn("PendingMapInput *pendingSettingInputs = nullptr;", BLE)
        self.assertIn("ensurePendingSettingInputs()", BLE)
        init = BLE[
            BLE.index("void BLENavigationServer::init") :
            BLE.index("void BLENavigationServer::process")
        ]
        allocation_failure = init.index("!ensurePendingSettingInputs()")
        self.assertLess(allocation_failure, init.index("return;", allocation_failure))
        self.assertLess(
            allocation_failure,
            init.index("initBleIdentityAndSecurity"),
        )

    def test_renderer_windows_bind_the_active_map_before_profile_change(self):
        active_identity = MAIN[
            MAIN.index("static bool readActiveRendererMap") :
            MAIN.index("void appRemoteDebugPointerActivity")
        ]
        self.assertIn("readActiveMapContentReceipt", active_identity)
        renderer_loop = MAIN[
            MAIN.index("device_debug::RendererRunRequest rendererRunRequest") :
            MAIN.index("constexpr uint32_t kStaticHousekeepingPeriodMs")
        ]
        self.assertLess(
            renderer_loop.index("rendererRequestMatchesActiveMap"),
            renderer_loop.index("beginWindow"),
        )
        self.assertLess(
            renderer_loop.index("beginWindow"),
            renderer_loop.index(
                "setRendererTuningProfile(rendererRunRequest.profile"
            ),
        )
        self.assertIn("rendererTransferStatus.enabled", renderer_loop)
        self.assertIn('rendererTransferStatus.mode == "debug"', renderer_loop)
        self.assertIn(
            "rejected window restored default profile", renderer_loop
        )

    def test_generic_status_exposes_network_selection_without_password(self):
        status = BLE[
            BLE.index("static std::string genericTransferStatusJson") :
            BLE.index("static void notifyMapTransferStatus")
        ]
        for field in (
            '\\"apPassphrase\\"',
            '\\"networkTransport\\"',
            '\\"networkSsid\\"',
            '\\"hotspotFallback\\"',
            '\\"hotspotFallbackReason\\"',
        ):
            self.assertIn(field, status)
        self.assertNotIn("password", status.lower())

    def test_debug_hotspot_uses_ephemeral_wpa2_secret(self):
        transfer = (ROOT / "lib/device_transfer/device_transfer_http.cpp").read_text(
            encoding="utf-8"
        )
        flash_owner = (
            ROOT / "lib/firmware_update/device_operation_owner.cpp"
        ).read_text(encoding="utf-8")
        self.assertIn(
            "apPassphrase_ = generateSessionToken().substr(0, 24);",
            transfer,
        )
        self.assertIn(
            "networkOwner->startAccessPointDetailed(apSsid, apPassphrase)", transfer
        )
        owner_call = flash_owner[
            flash_owner.index("bool DeviceOperationOwner::startAccessPoint") :
            flash_owner.index("bool DeviceOperationOwner::stopAccessPoint")
        ]
        self.assertIn("startAccessPointDetailed(ssid, passphrase).ok()", owner_call)
        ap_operation = flash_owner[
            flash_owner.index("case Operation::StartAccessPoint:") :
            flash_owner.index("case Operation::StopAccessPoint:")
        ]
        self.assertIn("wifi_.start(command.operation == Operation::StartStation,", ap_operation)
        runtime = (ROOT / "lib/firmware_update/device_wifi_runtime.cpp").read_text()
        self.assertIn("esp_wifi_set_storage(WIFI_STORAGE_RAM)", runtime)
        self.assertIn("config.ap.authmode = WIFI_AUTH_WPA2_PSK", runtime)
        self.assertIn("passwordLength < 8", runtime)
        self.assertIn("std::memcpy(config.ap.password, password, passwordLength)", runtime)
        info = HTTP[
            HTTP.index("bool DeviceDebugHttp::handleInfo") :
            HTTP.index("bool DeviceDebugHttp::handleFrame")
        ]
        self.assertNotIn("apPassphrase", info)

    def test_fallback_reasons_are_firmware_owned_and_distinct(self):
        transfer = (ROOT / "lib/device_transfer/device_transfer_http.cpp").read_text(
            encoding="utf-8"
        )
        network_protocol = (
            ROOT / "lib/device_transfer/device_transfer_network_protocol.hpp"
        ).read_text(encoding="utf-8")
        for reason in (
            "ssid_unavailable",
            "authentication_failed",
            "association_timeout",
        ):
            self.assertIn(reason, network_protocol)
        self.assertIn("endpoint_unreachable", transfer)
        self.assertIn('command == "enter|debug|h1|e"', BLE)
        self.assertIn("forceHotspotFallbackAfterEndpointFailure", BLE)
        self.assertNotIn("markDeviceTransferHotspotFallback", IOS_TRANSFER_MANAGER)

    def test_lan_credentials_are_device_only_and_entry_failure_compensates(self):
        self.assertIn(
            "kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly",
            IOS_TRANSFER_MANAGER,
        )
        self.assertIn("kSecAttrSynchronizable as String: false", IOS_TRANSFER_MANAGER)
        entry = IOS_TRANSFER_MANAGER[
            IOS_TRANSFER_MANAGER.index("func enterRemoteDebug(") :
            IOS_TRANSFER_MANAGER.index("private func waitForRemoteDebugSession")
        ]
        self.assertIn("if enterWasQueued", entry)
        self.assertIn("try? await exitRemoteDebug", entry)

    def test_hotspot_password_can_be_revealed_without_clipboard_handoff(self):
        self.assertIn('"Show Hotspot Password"', IOS_SETTINGS)
        self.assertIn("if revealsHotspotPassphrase", IOS_SETTINGS)
        revealed = IOS_SETTINGS[
            IOS_SETTINGS.index("if revealsHotspotPassphrase") :
            IOS_SETTINGS.index("Button(action: copyHotspotPassphrase)")
        ]
        self.assertIn("Text(passphrase)", revealed)
        self.assertIn(".textSelection(.enabled)", revealed)
        self.assertIn('title: "Fallback Reason"', IOS_SETTINGS)
        self.assertIn('case "endpoint_unreachable"', IOS_SETTINGS)

    def test_debug_exit_requires_fresh_empty_status(self):
        exit_method = IOS_TRANSFER_MANAGER[
            IOS_TRANSFER_MANAGER.index("func exitRemoteDebug(") :
            IOS_TRANSFER_MANAGER.index("private func joinDeviceNetworkIfNeeded")
        ]
        self.assertIn("guard operationLease != nil", exit_method)
        self.assertIn("await cleanupOperation(bleManager: bleManager)", exit_method)
        self.assertIn("Failure.cleanupUnresolved", exit_method)
        cleanup = IOS_TRANSFER_MANAGER[
            IOS_TRANSFER_MANAGER.index("private func cleanupOperation") :
            IOS_TRANSFER_MANAGER.index("func releaseFirmwareAfterReboot")
        ]
        self.assertIn("DeviceOperationCleanupTask.start", cleanup)
        self.assertIn("self.ownsConnection(bleManager)", cleanup)
        self.assertIn("deviceTransferStatusRevision != revision", cleanup)
        self.assertIn("deviceTransferMode.isEmpty", cleanup)
        self.assertIn("deviceTransferSessionToken?.isEmpty != false", cleanup)
        self.assertIn("self.coordinator.finish(lease, remoteClear: clear)", cleanup)
        self.assertLess(cleanup.index("requestDeviceTransferExit()"),
                        cleanup.index("deviceTransferStatusRevision != revision"))

    def test_disconnect_and_owner_recovery_revoke_debug_sessions(self):
        disconnect = BLE[
            BLE.index("static void endOwnerTransport(bool requested) {") :
            BLE.index("static void resetOwnerCapabilities() {")
        ]
        owner_reset = BLE[
            BLE.index("bool BLENavigationServer::forgetOwner()") :
            BLE.index("void BLENavigationServer::noteOwnershipDisplayFlushCompleted")
        ]
        self.assertIn("DisableOnBleDisconnect", disconnect)
        self.assertLess(
            disconnect.index("clearAuthenticatedBleSession()"),
            disconnect.index("DisableOnBleDisconnect"),
        )
        self.assertIn("stopActiveDeviceTransfer();", owner_reset)

    def test_debug_transport_does_not_hold_display_on(self):
        policy = MAIN[
            MAIN.index("display_inactivity::Context context;") :
            MAIN.index("displayInactivityPolicy.update")
        ]
        self.assertIn('signals.transferMode != "debug"', policy)

    def test_boot_short_press_is_authenticated_bounded_and_session_scoped(self):
        boot = HTTP[
            HTTP.index("bool DeviceDebugHttp::handleBootPress") :
            HTTP.index("bool DeviceDebugHttp::handleExit")
        ]
        self.assertLess(
            boot.index("server_->isRequestAuthorized(request)"),
            boot.index("bootPressRequested_.request()"),
        )
        self.assertIn("boot_press_pending", boot)
        self.assertIn("bootPressRequested_.clear()", HTTP)

    def test_revoked_debug_input_is_ignored_before_the_worker_parks(self):
        for name in ("takeWakeRequest", "bootPressRequested", "takeBootPressRequest",
                     "takeAutomaticExitRequest"):
            body = HTTP.split(f"bool DeviceDebugHttp::{name}()", 1)[1].split("}", 1)[0]
            self.assertIn("server_->isSessionEnabled()", body)
        self.assertIn("pointerInput().active() && deviceTransferHttp.isSessionEnabled()", MAIN)
        self.assertRegex(PANEL, r"if \(appRemoteDebugPointerEnabled\(\)\)\s+"
                                r"remotePointer = device_debug::pointerInput\(\).sample")

    def test_teardown_clears_late_session_actions_after_worker_stops(self):
        cancel = HTTP[
            HTTP.index("void DeviceDebugHttp::cancelSession()") :
            HTTP.index("void DeviceDebugHttp::finishSessionTeardown()")
        ]
        for action in (
            "pointerInput().cancelSession()",
            "wakeRequested_.store(false",
            "bootPressRequested_.clear()",
            "exitRequested_.store(false",
            "exitResponsePending_.store(false",
        ):
            self.assertIn(action, cancel)

        stop = MAIN[
            MAIN.index("bool stopActiveDeviceTransfer()") :
            MAIN.index("void appRemoteDebugPointerActivity()")
        ]
        self.assertIn("deviceDebugHttp.cancelSession()", stop)
        self.assertNotIn("finishSessionTeardown()", stop)
        reap = MAIN.index("deviceTransferHttp.process()",
                          MAIN.index("deviceDebugHttp.takeAutomaticExitRequest()"))
        worker_stopped = MAIN.index("deviceTransferHttp.pollWorkerStopped()", reap)
        final_cancel = MAIN.index("deviceDebugHttp.cancelSession()", worker_stopped)
        finish = MAIN.index("deviceDebugHttp.finishSessionTeardown()", worker_stopped)
        self.assertLess(worker_stopped, final_cancel)
        self.assertLess(final_cancel, finish)
        self.assertLess(finish, MAIN.index("bleNavServer.process()", reap))

    def test_diagnostics_exit_defers_reentry_without_sleeping(self):
        stop = MAIN[MAIN.index("bool stopActiveDeviceTransfer()") :
                    MAIN.index("void appRemoteDebugPointerActivity()")]
        diagnostics = stop[stop.index('if (status.mode == "diagnostics")') :
                           stop.index('if (status.mode == "map")')]
        self.assertIn("deviceTransferHttp.setEnabled(false)", diagnostics)
        self.assertNotIn("waitUntilStopped", diagnostics)
        for source in (MAIN, BLE, TRANSFER_HTTP):
            self.assertNotIn("waitUntilStopped(", source)
        control = BLE[BLE.index("static void processPendingTransferControl() {"):]
        self.assertLess(control.index("deviceTransferHttp.workerRetiring()"),
                        control.index("pendingTransferControl.take()"))
        self.assertLess(control.index("pendingTransferControl.defer(request)"),
                        control.index("deviceTransferHttp.bindAuthenticatedBleSession("))
        exit_action = control[control.index("case ble_transfer::Action::DisableAll:"):]
        self.assertLess(exit_action.index("pendingTransferControl.defer("),
                        exit_action.index("notifyGenericTransferStatus("))
        self.assertIn("!pollWorkerStopped()", TRANSFER_HTTP)

    def test_remote_boot_uses_existing_waveshare_button_path(self):
        button = MAIN[
            MAIN.index("static bool processWaveshareBootButton") :
            MAIN.index("static bool processWavesharePowerButton")
        ]
        self.assertIn("takeWaveshareBootScreenCycle()", button)
        self.assertIn("deviceDebugHttp.takeBootPressRequest()", button)
        self.assertIn("const bool latchedPress =", button)
        self.assertIn("toggleNavigationScreen();", button)
        self.assertIn("confirmOwnershipPairing();", button)

    def test_power_button_reverse_navigation_uses_main_screen_guard(self):
        button = MAIN[
            MAIN.index("static bool processWavesharePowerButton") :
            MAIN.index("static void armOwnershipPairingAfterRenderedComparison")
        ]
        self.assertIn("togglePreviousNavigationScreen();", button)

        toggle_start = MAIN_SCREEN.index("void togglePreviousNavigationScreen()")
        toggle = MAIN_SCREEN[toggle_start : MAIN_SCREEN.index("/**", toggle_start)]
        self.assertIn("!isMainScreen", toggle)
        self.assertIn("showPreviousMainScreen();", toggle)

    def test_shell_security_headers_are_present(self):
        for header in (
            "Cache-Control",
            "Referrer-Policy",
            "X-Content-Type-Options",
            "Content-Security-Policy",
            "frame-ancestors 'none'",
        ):
            self.assertIn(header, HTTP)

    def test_capability_is_macro_and_runtime_gated(self):
        capability = BLE[
            BLE.index("#if DEVICE_REMOTE_DEBUG", BLE.index("featureFlags")) :
            BLE.index("responseSize =", BLE.index("featureFlags"))
        ]
        self.assertIn("deviceDebugHttp.initialized()", capability)
        self.assertIn("REMOTE_DEVICE_DEBUG_FEATURE", capability)

    def test_info_exposes_exact_firmware_identity(self):
        info = HTTP[
            HTTP.index("bool DeviceDebugHttp::handleInfo") :
            HTTP.index("bool DeviceDebugHttp::handleFrame")
        ]
        for identity_field in (
            "firmware_metadata::buildProfile()",
            "firmware_metadata::json()",
            '\\"uptimeMs\\"',
        ):
            self.assertIn(identity_field, info)

    def test_full_frame_readiness_includes_software_rotation_buffer(self):
        readiness = PANEL[
            PANEL.index("bool hasFullScreenRgb565Buffer") :
            PANEL.index("void setupDisplay")
        ]
        self.assertIn("disp_rotation_buf != nullptr", readiness)

    def test_strips_turn_a_whole_frame_only_for_a_reader(self):
        flush = PANEL[
            PANEL.index("void my_disp_flush") :
            PANEL.index("// TOUCH DRIVER")
        ]
        gate = flush.index("captureWanted() || panel_video::capturing()")
        # Nothing may be offered that was not turned first.
        self.assertLess(gate, flush.index("lv_draw_sw_rotate("))
        self.assertLess(flush.index("lv_draw_sw_rotate("),
                        flush.index("offerPanelFrame("))
        self.assertEqual(flush.count("offerPanelFrame("), 1)
        self.assertEqual(flush.count("panel_video::offer("), 1)
        # Other images do not spend a second full frame of PSRAM on it.
        self.assertIn("bufSize, kSentInStrips && DEVICE_REMOTE_DEBUG,", PANEL)

    def test_physical_override_survives_pointer_mutex_contention(self):
        sample = INPUT[
            INPUT.index("PointerSample PointerInputRuntime::sample") :
            INPUT.index("PointerCounters PointerInputRuntime::counters")
        ]
        self.assertIn("physicalOverridePending_.store(true", sample)
        self.assertIn("controller_.sample(true, nowMs)", sample)

    def test_amoled_profiles_move_fixed_lvgl_pool_to_psram(self):
        # Every board has PSRAM, so the pool placement keys on that flag alone
        # and host builds without it keep the internal-RAM fallback.
        psram_gate = "#if defined(BOARD_HAS_PSRAM)"
        for config in (LV_CONFIG, LV_CONFIG_TEMPLATE):
            self.assertIn(psram_gate, config)
            self.assertIn(
                "#define LV_MEM_POOL_INCLUDE <esp_heap_caps.h>", config
            )
            self.assertIn(
                "heap_caps_aligned_alloc(16, (size), "
                "MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT)",
                config,
            )
            profile_gate = config.index(psram_gate)
            fallback = config.index("#else", profile_gate)
            self.assertIn(
                "#undef LV_MEM_POOL_ALLOC", config[fallback:]
            )


if __name__ == "__main__":
    unittest.main()
