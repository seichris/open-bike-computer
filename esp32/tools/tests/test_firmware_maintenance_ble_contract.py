import pathlib
import re
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parents[3]
BLE_CPP = REPO_ROOT / "esp32/lib/ble_navigation/ble_navigation.cpp"
BLE_HPP = REPO_ROOT / "esp32/lib/ble_navigation/ble_navigation.hpp"
MAIN_CPP = REPO_ROOT / "esp32/src/main.cpp"
# The maintenance mode is the AMOLED family's startup part.
STARTUP_CPP = REPO_ROOT / "esp32/lib/board_startup/amoled.cpp"
EPAPER_STARTUP_CPP = REPO_ROOT / "esp32/lib/board_startup/epaper.cpp"


class FirmwareMaintenanceBleContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ble_cpp = BLE_CPP.read_text(encoding="utf-8")
        cls.ble_hpp = BLE_HPP.read_text(encoding="utf-8")
        cls.main_cpp = MAIN_CPP.read_text(encoding="utf-8")
        cls.startup_cpp = STARTUP_CPP.read_text(encoding="utf-8")

    def test_authentication_timeout_uses_live_ble_state(self):
        self.assertIn("bool isAuthenticated() const;", self.ble_hpp)
        self.assertRegex(
            self.startup_cpp,
            r"authenticationTimedOut\(\s*maintenanceElapsed,\s*"
            r"bleNavServer\.isAuthenticated\(\)\)",
        )
        self.assertNotRegex(
            self.startup_cpp,
            r"authenticationTimedOut\(\s*maintenanceElapsed,\s*false\)",
        )
        self.assertRegex(
            self.startup_cpp,
            r"!commitOwnsReboot\s*&&\s*!transferStatus\.enabled\s*&&\s*"
            r"firmware_maintenance::policy::authenticationTimedOut",
        )

    def test_maintenance_mode_is_hosted_by_the_amoled_family_only(self):
        # setup() and loop() defer to the family; the e-paper never enters the
        # mode, matching its firmware_maintenance_unsupported BLE answer.
        self.assertIn("if (board::startup::beginFirmwareMaintenance()) {", self.main_cpp)
        self.assertIn("if (board::startup::processFirmwareMaintenance()) {", self.main_cpp)
        self.assertNotIn("firmware_maintenance::policy", self.main_cpp)
        self.assertIn("if (!firmware_maintenance::active()) {", self.startup_cpp)
        epaper = EPAPER_STARTUP_CPP.read_text(encoding="utf-8")
        self.assertIn("bool beginFirmwareMaintenance() { return false; }", epaper)
        self.assertIn("bool processFirmwareMaintenance() { return false; }", epaper)
        self.assertIn('"firmware_maintenance_unsupported"', self.ble_cpp)

    def test_maintenance_drains_exit_status_on_normal_ticks_after_reap(self):
        loop = self.startup_cpp.split("void processFirmwareMaintenanceMode() {", 1)[1]
        loop = loop.split("\n}", 1)[0]
        self.assertLess(loop.index("deviceTransferHttp.process();"),
                        loop.index("bleNavServer.process();"))
        exit_path = loop.split("if (disabled && deviceTransferHttp.pollWorkerStopped())", 1)[1]
        self.assertLess(exit_path.index("drainStartedMs = millis()"),
                        exit_path.index("millis() - drainStartedMs >= 250U"))
        self.assertLess(exit_path.index("millis() - drainStartedMs >= 250U"),
                        exit_path.index("::power.deviceRestart()"))
        self.assertNotIn("delay(250)", exit_path)
        http = (REPO_ROOT / "esp32/lib/device_transfer/device_transfer_http.cpp").read_text()
        self.assertIn("enabled && firmware_maintenance::active() && firmware_maintenance::exitRequested()", http)

    def test_maintenance_button_requires_a_fresh_release_and_records_exit(self):
        self.assertIn("bootButtonExitRequested(", self.startup_cpp)
        self.assertIn("exit_boot_button", self.startup_cpp)
        self.assertIn("exit_ble_command", self.ble_cpp)

    def test_native_and_fallback_channels_share_maintenance_dispatch(self):
        self.assertEqual(
            self.ble_cpp.count("handleFirmwareMaintenancePayload("),
            3,
            "the helper definition plus Navigation and Settings callsites are required",
        )
        settings_start = self.ble_cpp.index("class MySettingsCharacteristicCallbacks")
        settings_end = self.ble_cpp.index(
            "class MyAuthCharacteristicCallbacks", settings_start
        )
        settings_callback = self.ble_cpp[settings_start:settings_end]
        maintenance_dispatch = settings_callback.index(
            "handleFirmwareMaintenancePayload("
        )
        normal_settings_dispatch = settings_callback.index(
            "ride_automation_protocol::FALLBACK_PREFIX_SIZE"
        )
        self.assertLess(maintenance_dispatch, normal_settings_dispatch)

    def test_maintenance_preserves_gatt_prefix_through_settings(self):
        init_start = self.ble_cpp.index("void BLENavigationServer::init(")
        service_start = self.ble_cpp.index(
            "NimBLEService *pService = pServer->createService", init_start
        )
        normal_only_start = self.ble_cpp.index(
            "if (!maintenanceBoot) {\n    // Workout frames", service_start
        )
        stable_prefix = self.ble_cpp[service_start:normal_only_start]

        ordered_uuids = [
            "NAV_CHAR_UUID",
            "AUTH_CHAR_UUID",
            "ROUTE_CHAR_UUID",
            "GPS_CHAR_UUID",
            "SETTINGS_CHAR_UUID",
        ]
        positions = [stable_prefix.index(uuid) for uuid in ordered_uuids]
        self.assertEqual(positions, sorted(positions))
        self.assertIn("MyMaintenanceRejectedCharacteristicCallbacks", stable_prefix)
        self.assertIn("new MySettingsCharacteristicCallbacks()", stable_prefix)

    def test_firmware_transfer_survives_wifi_startup_ble_reconnect(self):
        disconnect_start = self.ble_cpp.index("static void endOwnerTransport(bool requested) {")
        disconnect_end = self.ble_cpp.index(
            "static void resetOwnerCapabilities() {", disconnect_start
        )
        disconnect = self.ble_cpp[disconnect_start:disconnect_end]
        callback = self.ble_cpp[self.ble_cpp.index(
            "void onDisconnect(NimBLEServer *, ble_gap_conn_desc *desc) override {"
        ):self.ble_cpp.index("class MyNavCharacteristicCallbacks")]
        self.assertIn("LinkRole::Owner", callback)
        self.assertIn("endOwnerTransport(link.localCause != 0)", callback)
        self.assertIn("suspendFirmwareAuthenticatedBleSession()", disconnect)
        self.assertIn("!suspendedFirmwareTransfer", disconnect)
        self.assertIn("maintenance_ble_detached", disconnect)
        self.assertIn("clearAuthenticatedBleSession()", disconnect)
        self.assertIn("DisableOnBleDisconnect", disconnect)
        self.assertNotIn("firmware_maintenance::requestExit();", disconnect)

        maintenance_start = self.ble_cpp.index(
            "static bool handleFirmwareMaintenancePayload("
        )
        maintenance_end = self.ble_cpp.index(
            "class MyMaintenanceRejectedCharacteristicCallbacks",
            maintenance_start,
        )
        maintenance = self.ble_cpp[maintenance_start:maintenance_end]
        self.assertIn("bindAuthenticatedBleSession(", maintenance)
        self.assertIn("currentAuthenticatedTransferSessionId()", maintenance)
        self.assertLess(
            maintenance.index("bindAuthenticatedBleSession("),
            maintenance.index("queueTransferControl(ble_transfer::Action::None"),
        )


if __name__ == "__main__":
    unittest.main()
