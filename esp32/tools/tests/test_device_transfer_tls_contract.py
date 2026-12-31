from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).parents[2]
TLS_HEADER = (
    ROOT / "lib/device_transfer/device_transfer_tls.hpp"
).read_text(encoding="utf-8")
TLS_SOURCE = (
    ROOT / "lib/device_transfer/device_transfer_tls.cpp"
).read_text(encoding="utf-8")
HTTP_SOURCE = (
    ROOT / "lib/device_transfer/device_transfer_http.cpp"
).read_text(encoding="utf-8")
HTTP_HEADER = (
    ROOT / "lib/device_transfer/device_transfer_http.hpp"
).read_text(encoding="utf-8")
HTTP_LIMITS_HEADER = (
    ROOT / "lib/device_transfer/device_transfer_http_limits.hpp"
).read_text(encoding="utf-8")
DEBUG_HTTP_SOURCE = (
    ROOT / "lib/device_debug/device_debug_http.cpp"
).read_text(encoding="utf-8")
BLE_SOURCE = (
    ROOT / "lib/ble_navigation/ble_navigation.cpp"
).read_text(encoding="utf-8")


class DeviceTransferTLSContractTests(unittest.TestCase):
    def test_generic_status_resumes_when_notification_queue_is_full(self):
        notify = BLE_SOURCE[
            BLE_SOURCE.index("static void sendGenericTransferStatus(") :
            BLE_SOURCE.index("static void notifyRendererDiagnosticsStatus(")
        ]
        pump = notify[
            notify.index("static void sendPendingDeviceTransferStatusChunks(") :
        ]
        self.assertIn("pendingDeviceTransferStatusChunks.active()", notify)
        self.assertIn(
            "map_transfer_status_protocol::chunkPayloadBytes(peerMtu)",
            notify,
        )
        self.assertIn("pendingDeviceTransferStatusChunks.beginStable(", notify)
        self.assertIn(
            "pendingDeviceTransferStatusContinuation.store(true", notify
        )
        self.assertIn("deferredNotificationAvailableCapacity()", pump)
        self.assertIn('nextFrame("DSTC")', pump)
        self.assertIn("pendingDeviceTransferStatusChunks.advance()", pump)
        self.assertNotIn("delay(2)", notify)

        # The sender and the deferred handler both have forward declarations.
        start = BLE_SOURCE.index(
            "static void deferredNotificationEventHandler(struct ble_npl_event *event) {"
        )
        deferred_handler = BLE_SOURCE[start:BLE_SOURCE.index("\n}", start)]
        self.assertIn(
            "pendingDeviceTransferStatusContinuation.load(", deferred_handler
        )
        process_loop = BLE_SOURCE[
            BLE_SOURCE.index("void BLENavigationServer::process()") :
            BLE_SOURCE.index("void BLENavigationServer::noteUserWake()")
        ]
        self.assertIn("pumpPendingDeviceTransferStatusChunks();", process_loop)

    def test_busy_diagnostics_entry_returns_a_generic_status(self):
        process = BLE_SOURCE[
            BLE_SOURCE.index("static void processPendingTransferControl()") :
            BLE_SOURCE.index("static void notifyDeviceCapabilities(")
        ]
        self.assertIn("request.disconnectCleanup ||", process)
        self.assertIn("resetPendingDeviceTransferStatusChunks();", process)
        busy = process[
            process.index("diagnosticsSessionStartInProgress.load(") :
            process.index("switch (request.action)")
        ]
        self.assertIn("notifyGenericTransferStatus(", busy)

    def test_tls_handshake_precedes_http_parsing(self):
        worker = HTTP_SOURCE[
            HTTP_SOURCE.index("void HttpTransferServer::runWorker()") :
            HTTP_SOURCE.index("void HttpTransferServer::workerTaskThunk")
        ]
        self.assertLess(
            worker.index("client.begin("),
            worker.index("handleClient(client, requestIndex)"),
        )
        begin = TLS_SOURCE[
            TLS_SOURCE.index("bool TransferClient::begin") :
            TLS_SOURCE.index("int TransferClient::available")
        ]
        self.assertLess(
            begin.index("socketOwner_ = accepted"),
            begin.index("accepted = WiFiClient()"),
        )
        self.assertLess(
            begin.index("accepted = WiFiClient()"),
            begin.index("esp_tls_server_session_create"),
        )
        self.assertNotIn("::dup", begin)
        self.assertNotIn("accepted.stop()", begin)
        self.assertIn("WiFiClient socketOwner_;", TLS_HEADER)
        self.assertIn("TransferClient &client", HTTP_HEADER)

    def test_tls_handshake_failures_preserve_safe_error_and_heap_evidence(self):
        begin = TLS_SOURCE[
            TLS_SOURCE.index("bool TransferClient::begin") :
            TLS_SOURCE.index("int TransferClient::available")
        ]
        self.assertIn("esp_tls_get_error_handle", begin)
        self.assertIn("esp_tls_get_and_clear_last_error", begin)
        self.assertLess(
            begin.index("esp_tls_get_and_clear_last_error"),
            begin.index("esp_tls_server_session_delete"),
        )
        self.assertIn("heap_caps_get_free_size(kInternalCaps)", TLS_SOURCE)
        self.assertIn("heap_caps_get_largest_free_block(kInternalCaps)", TLS_SOURCE)
        self.assertIn("heap_caps_get_free_size(MALLOC_CAP_DMA)", TLS_SOURCE)
        self.assertIn("heap_caps_get_largest_free_block(MALLOC_CAP_DMA)", TLS_SOURCE)
        self.assertIn("heap_caps_get_free_size(MALLOC_CAP_SPIRAM)", TLS_SOURCE)
        self.assertIn(
            "heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM)", TLS_SOURCE
        )
        for code in (
            "tls_context_allocation_failed",
            "tls_setup_allocation_failed",
            "tls_setup_failed",
            "tls_handshake_timeout",
            "tls_handshake_allocation_failed",
            "tls_handshake_failed",
        ):
            self.assertIn(code, TLS_SOURCE)
        self.assertIn("ESP_ERR_MBEDTLS_SSL_SETUP_FAILED", begin)
        self.assertLess(
            begin.index("esp_tls_get_and_clear_last_error"),
            begin.index("ESP_ERR_MBEDTLS_SSL_SETUP_FAILED"),
        )
        worker = HTTP_SOURCE[
            HTTP_SOURCE.index("void HttpTransferServer::runWorker()") :
            HTTP_SOURCE.index("void HttpTransferServer::workerTaskThunk")
        ]
        self.assertIn("client.handshakeDiagnostics()", worker)
        self.assertIn("setLastError(transferTlsFailureCode(diagnostics), message)", worker)
        for field in (
            "psramBefore=",
            "psramLargestBefore=",
            "psramAfter=",
            "psramLargestAfter=",
        ):
            self.assertIn(field, worker)
        self.assertNotIn("reserveRestored=", worker)
        for forbidden in (
            "certificatePem",
            "privateKeyPem",
            "sessionToken",
            "apPassphrase",
        ):
            diagnostic_block = worker[
                worker.index("const TransferTlsHandshakeDiagnostics") :
                worker.index("vTaskDelay(pdMS_TO_TICKS(2))")
            ]
            self.assertNotIn(forbidden, diagnostic_block)

        status_snapshot = HTTP_SOURCE[
            HTTP_SOURCE.index(
                "HttpTransferStatus HttpTransferServer::status() const"
            ) :
            HTTP_SOURCE.index("bool HttpTransferServer::isRequestAuthorized")
        ]
        self.assertIn("result.errorSequence = errorSequence", status_snapshot)

        ble_source = (
            ROOT / "lib/ble_navigation/ble_navigation.cpp"
        ).read_text(encoding="utf-8")
        transfer_status = ble_source[
            ble_source.index("static std::string genericTransferStatusJson()") :
            ble_source.index("static void notifyMapTransferStatus")
        ]
        self.assertIn(
            'appendUnsignedField(body, "sequence", transferStatus.errorSequence)',
            transfer_status,
        )
        self.assertIn("transferStatus.errorSequence", transfer_status)

    def test_tls_does_not_claim_a_psram_hole_that_cannot_fix_internal_crypto(self):
        self.assertNotIn("TLS_HANDSHAKE_PSRAM_RESERVE_BYTES", TLS_HEADER)
        self.assertNotIn("tlsHandshakePsramReserve_", HTTP_HEADER)
        self.assertNotIn("ensureTlsHandshakeReserve", HTTP_SOURCE)

    def test_leaf_fingerprint_is_sha256_over_certificate_der(self):
        fingerprint = TLS_SOURCE[
            TLS_SOURCE.index("bool certificateFingerprint") :
            TLS_SOURCE.index("bool keyMatchesCertificate")
        ]
        self.assertIn("certificate.raw.p", fingerprint)
        self.assertIn("certificate.raw.len", fingerprint)
        self.assertIn("mbedtls_sha256(", fingerprint)
        self.assertIn("mbedtls_pk_check_pair", TLS_SOURCE)

    def test_identity_selector_is_one_atomic_nvs_value(self):
        self.assertIn('constexpr char kSelectorKey[] = "selector";', TLS_SOURCE)
        self.assertIn("putUShort(kSelectorKey, encodeSelector(0)) == 2", TLS_SOURCE)
        self.assertIn("putUShort(kSelectorKey, encodeSelector(nextSlot)) == 2", TLS_SOURCE)
        self.assertNotIn("kSchemaKey", TLS_SOURCE)
        self.assertNotIn("kActiveSlotKey", TLS_SOURCE)

    def test_identity_corruption_fails_closed(self):
        load = TLS_SOURCE[
            TLS_SOURCE.index("bool TransferTlsIdentityStore::load()") :
            TLS_SOURCE.index("bool TransferTlsIdentityStore::generate")
        ]
        self.assertIn("namespaceContainsIdentityState", load)
        self.assertIn("selector == 0xffff && validSlots[0] && !validSlots[1]", load)
        self.assertIn('lastError_ = "tls_identity_invalid";', load)
        self.assertNotIn("generate(1, generated)", load[load.index("if (schema !="):])

    def test_rotation_is_two_phase_and_fingerprint_bound(self):
        self.assertIn("prepareRotation()", TLS_HEADER)
        self.assertIn("commitRotation(", TLS_HEADER)
        commit = TLS_SOURCE[
            TLS_SOURCE.index("bool TransferTlsIdentityStore::commitRotation") :
            TLS_SOURCE.index("bool TransferTlsIdentityStore::cancelRotation")
        ]
        self.assertIn("expectedCertificateSha256 != pending_.certificateSha256", commit)
        self.assertLess(commit.index("putUShort(kSelectorKey"), commit.index("clearSlot(oldSlot)"))

    def test_tls_close_notify_is_the_response_completion_boundary(self):
        finish = TLS_SOURCE[
            TLS_SOURCE.index("bool TransferClient::finishResponse") :
            TLS_SOURCE.index("void TransferClient::stop")
        ]
        self.assertIn("mbedtls_ssl_close_notify", finish)
        self.assertIn("esp_tls_conn_read", finish)
        self.assertIn("client.finishResponse(timeoutMs)", HTTP_SOURCE)

    def test_remote_debug_reuses_only_bounded_authenticated_tls_connections(self):
        worker = HTTP_SOURCE[
            HTTP_SOURCE.index("void HttpTransferServer::runWorker()") :
            HTTP_SOURCE.index("void HttpTransferServer::workerTaskThunk")
        ]
        self.assertIn("HTTP_MAX_REQUESTS_PER_TLS_CONNECTION", worker)
        self.assertIn("client.resetHttpResponsePolicy(", worker)
        self.assertIn("activeClient_ = &client;", worker)
        self.assertIn("activeClient_ = nullptr;", worker)
        self.assertIn("client.httpResponseKeepAlive()", HTTP_SOURCE)
        self.assertIn("client.httpResponseConnectionValue()", HTTP_SOURCE)
        self.assertIn("client.requestHttpResponseKeepAlive();", DEBUG_HTTP_SOURCE)
        self.assertIn("request.connectionReuseRequested", DEBUG_HTTP_SOURCE)
        self.assertIn("x-bikecomputer-connection-reuse", HTTP_LIMITS_HEADER)
        self.assertIn("server_->isRequestAuthorized(request)", DEBUG_HTTP_SOURCE)
        exit_policy = DEBUG_HTTP_SOURCE[
            DEBUG_HTTP_SOURCE.index("// Every request remains independently") :
            DEBUG_HTTP_SOURCE.index(
                'if (request.method == "GET" && request.path == "/device-debug/v1/info")'
            )
        ]
        self.assertIn('/device-debug/v1/session/exit', exit_policy)

    def test_partial_http_response_forces_close_without_a_second_status(self):
        handle_client = HTTP_SOURCE[
            HTTP_SOURCE.index("bool HttpTransferServer::handleClient") :
            HTTP_SOURCE.index("HttpRequestHandler *\nHttpTransferServer::handlerForPath")
        ]
        self.assertIn("client.httpResponseWriteFailed()", handle_client)
        self.assertIn("client.httpResponseWriteStarted() && !handled", handle_client)
        abort = handle_client.index("handler->responseDidAbort(request)")
        not_found = handle_client.index(
            'sendError(client, 404, "not_found"', abort
        )
        self.assertLess(abort, not_found)
        self.assertIn("noteHttpResponseWriteFailed", HTTP_SOURCE)
        self.assertIn("responseWriteFailed_ = true", TLS_HEADER)
        self.assertIn("responseKeepAlive_ = false", TLS_HEADER)
        self.assertIn("responseDidAbort", HTTP_HEADER)
        self.assertIn("handler != nullptr && !client.connected()", handle_client)
        stop = TLS_SOURCE[
            TLS_SOURCE.index("void TransferClient::stop") :
            TLS_SOURCE.index("} // namespace device_transfer")
        ]
        self.assertNotIn("responseWriteStarted_ = false", stop)
        self.assertNotIn("responseWriteFailed_ = false", stop)
        reset = TLS_SOURCE[
            TLS_SOURCE.index("void TransferClient::resetHttpResponsePolicy") :
            TLS_SOURCE.index("void TransferClient::requestHttpResponseKeepAlive")
        ]
        self.assertIn("responseWriteStarted_ = false", reset)
        self.assertIn("responseWriteFailed_ = false", reset)

    def test_json_response_streams_body_without_rebuilding_it(self):
        send_json = HTTP_SOURCE[
            HTTP_SOURCE.index("bool sendHttpJson") :
            HTTP_SOURCE.index("bool sendHttpError")
        ]
        self.assertIn("sendHttpHead(client, status, body.size()", send_json)
        self.assertIn("writeHttpBytes(client", send_json)
        self.assertNotIn("+ body", send_json)
        self.assertLess(
            send_json.index("sendHttpHead(client"),
            send_json.index("writeHttpBytes(client"),
        )

    def test_idle_reused_connection_cannot_starve_a_new_pinned_client(self):
        handle_client = HTTP_SOURCE[
            HTTP_SOURCE.index("bool HttpTransferServer::handleClient") :
            HTTP_SOURCE.index("HttpRequestHandler *\nHttpTransferServer::handlerForPath")
        ]
        self.assertIn("httpRequestLineTimeoutMs(requestIndex)", handle_client)
        self.assertIn(
            "requestLineResult == ReadLineResult::Disconnected &&",
            handle_client,
        )
        self.assertIn("headerBudget.totalBytes == 0", handle_client)
        timeout_block = handle_client[
            handle_client.index("requestLineResult == ReadLineResult::Timeout") :
            handle_client.index("requestLineResult == ReadLineResult::TooLarge")
        ]
        self.assertIn("headerBudget.totalBytes != 0", timeout_block)
        self.assertNotIn("requestIndex == 0", timeout_block)
        self.assertLess(
            handle_client.index("headerBudget.totalBytes == 0"),
            handle_client.index('sendError(client, 400, "bad_request"'),
        )

    def test_ble_and_mode_revocation_interrupt_the_active_tls_socket(self):
        clear_ble = HTTP_SOURCE[
            HTTP_SOURCE.index("void HttpTransferServer::clearAuthenticatedBleSession") :
            HTTP_SOURCE.index("bool HttpTransferServer::prepareTlsIdentityRotation")
        ]
        suspend_ble = HTTP_SOURCE[
            HTTP_SOURCE.index(
                "bool HttpTransferServer::suspendFirmwareAuthenticatedBleSession"
            ) :
            HTTP_SOURCE.index("void HttpTransferServer::clearAuthenticatedBleSession")
        ]
        disable = HTTP_SOURCE[
            HTTP_SOURCE.index("bool HttpTransferServer::setEnabled(bool enabled, std::string mode)") :
            HTTP_SOURCE.index("void HttpTransferServer::setLastError")
        ]
        self.assertIn("interruptActiveClientLocked();", clear_ble)
        self.assertIn("sessionToken_.clear();", suspend_ble)
        self.assertIn("interruptActiveClientLocked();", suspend_ble)
        self.assertNotIn("server_.stop();", suspend_ble)
        self.assertIn("interruptActiveClientLocked();", disable)
        self.assertIn("interruptLease_.interrupt(", TLS_SOURCE)
        self.assertIn("::shutdown(fd, SHUT_RDWR);", TLS_SOURCE)
        self.assertIn("activeClient_->interruptSocket();", HTTP_SOURCE)

    def test_retiring_worker_preserves_next_entries_network_settings(self):
        disable = HTTP_SOURCE.split("if (!enabled && wasEnabled) {", 1)[1]
        revoke, repeated = disable.split("if (enabled || !wasEnabled) {", 1)
        repeated = repeated.split("if (transferBoundary)", 1)[0].rsplit("} else {", 1)[1]
        start, stop = HTTP_SOURCE.split("bool HttpTransferServer::startNetwork() {", 1)[1].split(
            "void HttpTransferServer::stopNetwork() {", 1)
        stop = stop.split("void HttpTransferServer::runWorker()", 1)[0]
        disconnect = HTTP_SOURCE.split("void HttpTransferServer::clearAuthenticatedBleSession()", 1)[1]
        disconnect = disconnect.split("bool HttpTransferServer::prepareTlsIdentityRotation", 1)[0]
        for clear in ("preferredNetwork_ = {};", "requestedHotspotFallbackReason_.clear();"):
            self.assertIn(clear, revoke)
            self.assertIn(clear, disconnect)
            self.assertNotIn(clear, repeated)
            self.assertNotIn(clear, stop)
            self.assertLess(start.index("if (!enabled_)"), start.index(clear))

    def test_all_hotspots_are_protected_and_status_advertises_https(self):
        self.assertIn("apPassphrase_ = generateSessionToken().substr(0, 24);", HTTP_SOURCE)
        self.assertIn(
            "networkOwner->startAccessPointDetailed(apSsid, apPassphrase)", HTTP_SOURCE
        )
        flash_owner = (
            ROOT / "lib/firmware_update/device_operation_owner.cpp"
        ).read_text(encoding="utf-8")
        self.assertIn("wifi_.start(", flash_owner)
        runtime = (ROOT / "lib/firmware_update/device_wifi_runtime.cpp").read_text()
        self.assertIn("config.ap.authmode = WIFI_AUTH_WPA2_PSK", runtime)
        self.assertIn("passwordLength < 8", runtime)
        self.assertIn('std::string("https://")', HTTP_SOURCE)

    def test_ble_reconnect_extends_active_transfer_link_grace_within_cap(self):
        on_connect_start = BLE_SOURCE.index(
            "void onConnect(NimBLEServer *stack, ble_gap_conn_desc *desc) override {"
        )
        on_connect = BLE_SOURCE[
            on_connect_start : BLE_SOURCE.index("void onMTUChange(", on_connect_start)
        ]
        self.assertLess(
            on_connect.index("if (!link.connected)"),
            on_connect.index("extendTransferLinkGraceForConnect("),
        )
        self.assertLess(
            on_connect.index("extendTransferLinkGraceForConnect("),
            on_connect.index("refreshLinkAdvertising()"),
        )

        begin_marker = "// BEGIN transfer link grace connect extension"
        end_marker = "// END transfer link grace connect extension"
        first = BLE_SOURCE.index(begin_marker)
        connect_extension = BLE_SOURCE[
            first : BLE_SOURCE.index(end_marker, first) + len(end_marker)
        ]
        compiler = shutil.which("c++")
        self.assertIsNotNone(compiler, "a host C++ compiler is required")
        fixture = r'''
#include <cassert>
#include <cstdint>
#include <string>
#include <utility>
#include <vector>

#include "ble_navigation/ble_link_snapshot.hpp"
#include "device_transfer/transfer_link_grace_policy.hpp"

using Link = ble_link_snapshot::Link;
using LinkRole = ble_link_snapshot::Role;
static ble_link_snapshot::Registry links;
static Link ownerLink() { return links.byRole(LinkRole::Owner); }
static std::vector<std::pair<std::string, uint32_t>> graceRecords;
static void recordTransferLinkGrace(const char *phase, uint32_t durationMs) {
  graceRecords.emplace_back(phase, durationMs);
}

struct TransferServerStub {
  bool graceActive = false;
  uint32_t lossMs = 0;
  uint32_t deadlineMs = 0;
  int extendCalls = 0;

  void startGrace(uint32_t nowMs) {
    graceActive = true;
    lossMs = nowMs;
    deadlineMs = nowMs + transfer_link_grace_policy::graceMs;
  }

  uint32_t extendBleLinkGraceForLink(uint32_t nowMs) {
    ++extendCalls;
    uint32_t remainingMs = 0;
    if (graceActive &&
        !transfer_link_grace_policy::graceExpired(nowMs, deadlineMs)) {
      deadlineMs = transfer_link_grace_policy::extendedDeadlineMs(
          nowMs, lossMs, deadlineMs);
      remainingMs = transfer_link_grace_policy::isAfter(deadlineMs, nowMs)
                        ? deadlineMs - nowMs
                        : 0;
    }
    return remainingMs;
  }
} deviceTransferHttp;
''' + connect_extension + r'''
int main() {
  // Inactive grace: arriving link is a clean no-op with no diagnostic record.
  extendTransferLinkGraceForConnect(1000);
  assert(graceRecords.empty());

  // Single-link supervision loss at t=1000: slow reconnects extend past 15 s
  // up to the 45 s cap, recording each extension.
  deviceTransferHttp.startGrace(1000);
  assert(deviceTransferHttp.deadlineMs == 16000);
  extendTransferLinkGraceForConnect(11000);
  assert(deviceTransferHttp.deadlineMs == 26000);
  assert(graceRecords.size() == 1 && graceRecords.back().first == "extended" &&
         graceRecords.back().second == 15000);
  extendTransferLinkGraceForConnect(23000);
  assert(deviceTransferHttp.deadlineMs == 38000);
  assert(graceRecords.size() == 2 && graceRecords.back().second == 15000);
  extendTransferLinkGraceForConnect(35000);
  assert(deviceTransferHttp.deadlineMs == 46000);
  assert(graceRecords.size() == 3 && graceRecords.back().second == 11000);

  // An arriving link at or after expiry never revives the window.
  extendTransferLinkGraceForConnect(46000);
  extendTransferLinkGraceForConnect(47000);
  assert(deviceTransferHttp.deadlineMs == 46000);
  assert(graceRecords.size() == 3);

  // Two-link interaction: Watch connected while Owner is disconnected still
  // allows Owner's arriving reconnect link to extend grace.
  links = {};
  graceRecords.clear();
  deviceTransferHttp = {};
  const auto watch = links.admit(2, 100, 200, true);
  assert(links.setSession(watch, LinkRole::Watch, 50, 101));
  deviceTransferHttp.startGrace(2000);
  extendTransferLinkGraceForConnect(12000);
  assert(deviceTransferHttp.deadlineMs == 27000);
  assert(graceRecords.size() == 1 && graceRecords.back().first == "extended");

  // Once an authenticated Owner is present, a second link arriving must not
  // extend transfer link grace.
  const auto owner = links.admit(1, 13000, 100, true);
  assert(links.setSession(owner, LinkRole::Owner, 51, 13001));
  const int callsBeforeOwnerPresent = deviceTransferHttp.extendCalls;
  extendTransferLinkGraceForConnect(20000);
  assert(deviceTransferHttp.extendCalls == callsBeforeOwnerPresent);
  assert(deviceTransferHttp.deadlineMs == 27000);
  assert(graceRecords.size() == 1);
  return 0;
}
'''
        with tempfile.TemporaryDirectory(prefix="transfer-link-grace-") as directory:
            unit = Path(directory) / "grace_connect.cpp"
            binary = Path(directory) / "grace_connect"
            unit.write_text(fixture, encoding="utf-8")
            subprocess.run(
                [
                    compiler,
                    "-std=c++17",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-fsanitize=address,undefined",
                    "-fno-sanitize-recover=all",
                    "-I",
                    str(ROOT / "lib"),
                    str(unit),
                    "-o",
                    str(binary),
                ],
                check=True,
            )
            result = subprocess.run(
                [str(binary)], capture_output=True, text=True, timeout=30
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
