from pathlib import Path
import unittest
import subprocess
import tempfile


BLE_SOURCE = (
    Path(__file__).resolve().parents[2]
    / "lib"
    / "ble_navigation"
    / "ble_navigation.cpp"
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


class BLENotificationDispatchTests(unittest.TestCase):
    def test_every_automation_entry_uses_the_mandatory_protected_boundary(self):
        # This adapter-wiring check complements executable authentication/lease
        # policy tests: it catches a forgotten guard in either fallback callback.
        for callback in (
            "class MyNavCharacteristicCallbacks",
            "class MySettingsCharacteristicCallbacks",
            "class MyRideAutomationCharacteristicCallbacks",
        ):
            body = function_body(BLE_SOURCE, callback)
            self.assertIn("decodeProtectedCommand(", body)
            self.assertLess(body.index("decodeProtectedCommand("),
                            body.index("admitRideAutomationFrame("))
            self.assertNotIn("decodeOwnershipHandshake(", body)
            self.assertNotIn("ingestTransportFrame(", body)
        protected = function_body(BLE_SOURCE, "static bool decodeProtectedCommand(")
        self.assertIn("false, scopedWatch", protected)
        decode = function_body(BLE_SOURCE, "static bool decodeSessionPayload(")
        self.assertIn("ride_command_admission::mayDecode", decode)
        self.assertIn("deviceOwnership.authorizeRideWrite", decode)

    def test_deferred_command_application_is_fenced_under_ownership_lock(self):
        apply = function_body(BLE_SOURCE, "bool BLENavigationServer::applyAuthorizedRideCommand(")
        self.assertLess(apply.index("xSemaphoreTake"), apply.index("ride_command_admission::mayApply"))
        self.assertLess(apply.index("ride_command_admission::mayApply"), apply.index("apply(context)"))
        self.assertLess(apply.index("apply(context)"), apply.index("xSemaphoreGive"))
        runtime = (Path(__file__).resolve().parents[2] / "lib" / "ride_automation" /
                   "ride_automation_runtime.cpp").read_text(encoding="utf-8")
        drain = function_body(runtime, "void processFirmwareShadow(uint32_t nowMs)")
        self.assertLess(drain.index("applyAuthorizedRideCommand"),
                        drain.index("processInboundTransportFrame"))
        self.assertIn("inbound.authorization", drain)
        # BLE host callbacks wait at most 100 ms for the ownership lock, so NVS
        # writes happen only after the locked apply returns.
        locked_apply = function_body(runtime, "bool processInboundTransportFrame(")
        for flash_write in ("persistConfiguration(", "persistStartSuppression(",
                            "snoozeStartAndPersist("):
            self.assertNotIn(flash_write, locked_apply)
        self.assertLess(drain.index("applyAuthorizedRideCommand"),
                        drain.index("commitDeferredConfiguration"))
        self.assertLess(drain.index("commitDeferredConfiguration"),
                        drain.index("sendTransportFrame"))

    def test_producers_queue_and_host_task_owns_transport_apis(self):
        enqueue = function_body(
            BLE_SOURCE, "static bool enqueueDeferredNotification"
        )
        self.assertIn("ui_scheduler::notify", enqueue)
        self.assertNotIn("ble_npl_eventq_put", enqueue)
        self.assertIn("deferredNotificationEventPending", enqueue)

        schedule = function_body(
            BLE_SOURCE, "static void scheduleDeferredNotificationEvent() {"
        )
        self.assertIn("ble_npl_eventq_put", schedule)
        self.assertIn("deferredNotificationEventScheduled", schedule)
        self.assertIn("compare_exchange_strong", schedule)

        send = function_body(
            BLE_SOURCE,
            "sendWireNotification(NimBLECharacteristic *characteristic",
        )
        self.assertIn("server->getPeerMTU", send)
        self.assertIn("ble_gatts_notify_custom", send)
        self.assertIn("BLE_HS_ENOMEM", send)
        self.assertIn("TransportResult::Retry", send)
        self.assertNotIn("characteristic->notify()", send)

        for producer in (
            function_body(BLE_SOURCE, "static void notifyMapTransferStatus"),
            function_body(
                BLE_SOURCE, "static void notifyRendererDiagnosticsStatus"
            ),
        ):
            self.assertNotIn("getPeerMTU", producer)
            self.assertIn("ownerLink().mtu", producer)
            self.assertIn("fitsAuthenticatedNotification(", producer)
            self.assertIn("peerMtu, kDeferredNotificationBytes", producer)

    def test_arduino_loop_does_not_drain_deferred_transport(self):
        drain = function_body(
            BLE_SOURCE, "static void processDeferredNotifications() {"
        )
        self.assertNotIn("while (true)", drain)
        self.assertIn("decideAfterAttempt", drain)
        self.assertIn("decision.consumeHead", drain)
        self.assertIn("deferredNotificationEventPending.store(true", drain)

        process = function_body(BLE_SOURCE, "void BLENavigationServer::process()")
        self.assertNotIn("processDeferredNotifications()", process)
        self.assertIn("scheduleDeferredNotificationEvent()", process)
        event_handler = function_body(
            BLE_SOURCE,
            "static void deferredNotificationEventHandler(struct ble_npl_event *event) {",
        )
        self.assertIn("processDeferredNotifications()", event_handler)
        self.assertIn(
            "deferredNotificationEventScheduled.store(false",
            event_handler,
        )
        self.assertIn("deferredNotificationEventPending.load", event_handler)
        self.assertLess(
            event_handler.index("deferredNotificationEventPending.store(false"),
            event_handler.index("processDeferredNotifications()"),
        )
        self.assertLess(
            event_handler.index("processDeferredNotifications()"),
            event_handler.index("deferredNotificationEventScheduled.store(false"),
        )
        init = function_body(
            BLE_SOURCE, "void BLENavigationServer::init(const char *deviceName)"
        )
        self.assertIn("deferredNotificationEventScheduled.store(false", init)

    def test_deregistration_keeps_the_link_for_its_receipt(self):
        owner = (Path(__file__).resolve().parents[2] / "lib" /
                 "ble_navigation" / "device_ownership.cpp").read_text()
        unpair = owner[owner.index('if (parts[0] == "UNPAIR"'):]
        self.assertLess(unpair.index("protectAuthenticatedPayload("),
                        unpair.index("receiptSink_(link, protectedResponse)"))
        self.assertLess(unpair.index("receiptSink_(link, protectedResponse)"),
                        unpair.index("clearOwnerStorage(false, true)"))
        self.assertIn("notifyAuthResponse(lookupLink(key), receipt, true)", BLE_SOURCE)
        publish = function_body(BLE_SOURCE, "static void publishSessionsLocked(")
        self.assertIn("ownership_disconnect_policy::holdMs(", publish)
        self.assertIn("slot.closeAt = now + hold", publish)
        self.assertIn("deregistered || (ended && !s.media)", publish)
        process = function_body(BLE_SOURCE, "void BLENavigationServer::process() {")
        self.assertEqual(process.count("superviseLinks(deadlineStateRead"), 2)
        self.assertIn("ownership_disconnect_policy::restartDue(", process)
        supervisor = function_body(BLE_SOURCE, "static void superviseLinks(")
        self.assertLess(supervisor.index("if (slot.closing)"),
                        supervisor.index("unauthenticatedDeadlinePassed("))
        self.assertIn("slot.signedIn() || slot.media", supervisor)
        drop = function_body(BLE_SOURCE, "static void applyLinkPolicy(")
        self.assertIn("now - link.closeAt", drop)
        self.assertLess(drop.index("ble_link_snapshot::Scope::Session"),
                        drop.index("server->disconnect(link.handle)"))
        # Revoke transfer authorization on the owner boundary even while
        # the caller link remains available to deliver the sealed receipt.
        auth = function_body(BLE_SOURCE, "static void handleAuthPayload(")
        self.assertLess(auth.index("endOwnerTransport(!nextOwner.signedIn())"),
                        auth.index("ownershipRestartRequested.store(true)"))
        end = function_body(BLE_SOURCE, "static void endOwnerTransport(bool requested) {")
        self.assertIn("clearAuthenticatedBleSession()", end)
        self.assertIn("DisableOnBleDisconnect", end)

    def test_failed_unpair_and_physical_clear_fail_closed_without_recursive_lock(self):
        owner = (Path(__file__).resolve().parents[2] / "lib" /
                 "ble_navigation" / "device_ownership.cpp").read_text()
        unpair = owner[owner.index('if (parts[0] == "UNPAIR"'):]
        unpair = unpair[:unpair.index("return result;\n  }\n")]
        self.assertIn("result.receiptQueued = true;", unpair)
        self.assertEqual(unpair.count("lockOwnerState();"), 2)
        self.assertLess(unpair.index("protectAuthenticatedPayload("),
                        unpair.index("lockOwnerState();"))
        self.assertLess(unpair.index("clearOwnerStorage(false, true)"),
                        unpair.rindex("lockOwnerState();"))

        publish = function_body(BLE_SOURCE, "static void publishSessionsLocked(")
        self.assertIn("ownershipStateValidSnapshot.store(ownershipValid", publish)
        self.assertIn("deregistered || holdForReceipt", publish)
        self.assertIn("ownership_disconnect_policy::acceptsRequest(slot.closing)", publish)
        self.assertIn(
            "(!ownershipValid &&\n           (ended || s.media || s.bondProven || s.legacyBond))",
            publish,
        )

        # publishMedia() runs under deviceOwnershipMutex from ownerLinkCommand();
        # it must remain lock-free so BLE host callbacks cannot lock recursively.
        media = function_body(BLE_SOURCE, "static void publishMedia() {")
        self.assertIn("syncMusicBondInvalidation();", media)
        self.assertIn("ownershipStateValidSnapshot.load(", media)
        for forbidden in ("takeOwnershipMutex", "xSemaphoreTake", "readValidatedMusicOwner"):
            self.assertNotIn(forbidden, media)

        sec = function_body(BLE_SOURCE, "static void updateLinkSecurity(ble_gap_event *event) {")
        self.assertIn("syncMusicBondInvalidation();", sec)
        self.assertIn("ownershipStateValidSnapshot.load(", sec)

        auth = function_body(BLE_SOURCE, "static void handleAuthPayload(")
        self.assertIn("holdForReceipt = deregistered || ownershipResult.receiptQueued", auth)
        self.assertIn("if (!ownershipValid && !deregistered)", auth)
        self.assertLess(auth.index("xSemaphoreGive(deviceOwnershipMutex);"),
                        auth.index("music_bond::disable();"))

        forget = function_body(BLE_SOURCE, "bool BLENavigationServer::forgetOwner() {")
        self.assertIn("disableMusicPending.store(true", forget)
        self.assertNotIn("music_bond::", forget)
        self.assertEqual(forget.count("xSemaphoreTake("), 1)
        self.assertEqual(forget.count("xSemaphoreGive("), 1)
        self.assertLess(forget.index("disableMusicPending.store(true"),
                        forget.index("xSemaphoreGive(deviceOwnershipMutex);"))
        self.assertLess(forget.index("if (!cleared) {"),
                        forget.index("ownershipRestartRequested.store(true);"))

    def test_session_and_cccd_checked_on_recipient_before_transport(self):
        send = function_body(BLE_SOURCE, "sendWireNotification(NimBLECharacteristic *characteristic")
        self.assertIn("target.subscriptions & subscription", send)
        self.assertLess(send.index("lookupLink(recipient.link).owns(recipient)"),
                        send.index("ble_gatts_notify_custom("))
        self.assertNotIn("getSubscribedCount()", send)
        self.assertNotIn("characteristic->setValue(", send)
        self.assertEqual(BLE_SOURCE.count(
            "void onWrite(NimBLECharacteristic *pChar, ble_gap_conn_desc *desc) override"), 8)
        self.assertEqual(BLE_SOURCE.count(
            "const Link source = callbackLink(desc->conn_handle)"), 8)

    def test_host_callback_refreshes_peer_mtu_before_deferring_work(self):
        callback = function_body(BLE_SOURCE, "explicit ScopedNimbleCallback(ble_gap_conn_desc *desc) {")
        self.assertIn("NimBLEDevice::getServer()", callback)
        self.assertIn("server->getPeerMTU(connectionHandle)", callback)
        self.assertIn("s.mtu = peerMtu", callback)
        self.assertLess(
            callback.index("server->getPeerMTU(connectionHandle)"),
            callback.index("s.mtu = peerMtu"),
        )

    def test_host_liveness_probes_cover_callbacks_and_transport(self):
        # Every characteristic write callback and the connect/disconnect
        # callbacks mark the host task's activity before any other work, so a
        # heartbeat stall names the site that held the host task and a slow
        # callback is recorded with its site.
        for signature in (
            "  void onWrite(NimBLECharacteristic *pChar, ble_gap_conn_desc *desc) override {",
            "  void onWrite(NimBLECharacteristic *) override {",
            "  void onConnect(NimBLEServer *stack, ble_gap_conn_desc *desc) override {",
            "  void onDisconnect(NimBLEServer *, ble_gap_conn_desc *desc) override {",
        ):
            start = 0
            found = 0
            while True:
                index = BLE_SOURCE.find(signature, start)
                if index == -1:
                    break
                found += 1
                body = BLE_SOURCE[index + len(signature):index + len(signature) + 120]
                self.assertTrue(
                    body.lstrip().startswith("HostActivityScope activity("),
                    signature,
                )
                start = index + 1
            self.assertGreater(found, 0, signature)
        self.assertEqual(BLE_SOURCE.count("  void onWrite(NimBLECharacteristic"), 9)
        send = function_body(
            BLE_SOURCE, "sendWireNotification(NimBLECharacteristic *characteristic"
        )
        self.assertLess(
            send.index('HostActivityScope activity("notify")'),
            send.index("ble_gatts_notify_custom"),
        )
        # The heartbeat is posted by the esp_timer task and handled only by
        # the host task; its post time is published before the event.
        timer = function_body(BLE_SOURCE, "static void hostHeartbeatTimerHandler(")
        self.assertIn(
            "ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &hostHeartbeatEvent)",
            timer,
        )
        self.assertLess(
            timer.index("hostHeartbeatPostedMs.store("),
            timer.index("ble_npl_eventq_put"),
        )
        handler = function_body(BLE_SOURCE, "static void hostHeartbeatEventHandler(")
        self.assertIn("nimbleHostTask.store(xTaskGetCurrentTaskHandle()", handler)
        self.assertIn("hostHeartbeatPostedMs.store(0", handler)
        # A once-per-boot proof of life makes later silence a measurement, and
        # every transfer session ends with a summary of its worst host latency.
        self.assertIn("hostHeartbeatStartedRecorded.exchange(true", handler)
        self.assertIn('recordHostHeartbeat("started"', handler)
        self.assertIn("transferWindowMaxBeatMs.store(latencyMs", handler)
        sync = function_body(BLE_SOURCE, "void BLENavigationServer::syncTransferConnectionProfile() {")
        self.assertLess(sync.index("observeTransferWindow(sessionEnabled)"),
                        sync.index("#if !BLE_RADIO_CHARACTERIZATION"))
        window = function_body(BLE_SOURCE, "static void observeTransferWindow(bool sessionEnabled) {")
        self.assertIn('\\"phase\\":\\"transfer_summary\\"', window)
        init = function_body(
            BLE_SOURCE, "void BLENavigationServer::init(const char *deviceName)"
        )
        self.assertLess(
            init.index("ble_npl_event_init(&deferredNotificationEvent"),
            init.index("startHostHeartbeat()"),
        )
        # The transfer-status write callback takes the transfer server's state
        # lock on the host task: the wait, the holder and the holder's call
        # site are recorded, and the record never runs under the lock.
        http = (
            Path(__file__).resolve().parents[2]
            / "lib"
            / "device_transfer"
            / "device_transfer_http.cpp"
        ).read_text(encoding="utf-8")
        lock = function_body(
            http, "__attribute__((noinline)) void HttpTransferServer::lockState() const"
        )
        self.assertNotIn("xSemaphoreGetMutexHolder", lock)
        self.assertIn("previous = stateOwner_", lock)
        self.assertIn("pcTaskGetName(nullptr)", lock)
        self.assertIn("__builtin_return_address(0)", lock)
        self.assertNotIn("recordStateLock(", lock)
        self.assertNotIn("ride_diagnostics::record(", lock)
        unlock = function_body(
            http,
            "__attribute__((noinline)) void HttpTransferServer::unlockState(bool report) const",
        )
        self.assertLess(
            unlock.index("xSemaphoreGive(stateMutex_)"),
            unlock.index("recordStateLock(false"),
        )
        self.assertLess(
            unlock.index("xSemaphoreGive(stateMutex_)"),
            unlock.index("recordStateLock(true"),
        )
        # Probe records are queued where they happen and written only by the
        # loop task: nothing enters the recorder on the host task, on the
        # esp_timer task or under a mutex.
        for signature in (
            "static void recordHostActivity(",
            "static void recordLockWait(",
            "static void recordHostHeartbeat(",
            "static void hostHeartbeatTimerHandler(",
            "static void hostHeartbeatEventHandler(",
        ):
            body = function_body(BLE_SOURCE, signature)
            self.assertNotIn("ride_diagnostics::record(", body, signature)
        for signature in (
            "static void recordHostActivity(",
            "static void recordLockWait(",
            "static void recordHostHeartbeat(",
        ):
            self.assertIn("queueProbeRecord(", function_body(BLE_SOURCE, signature))
        drain = function_body(BLE_SOURCE, "static void drainProbeRecords() {")
        self.assertIn("ride_diagnostics::record(", drain)
        process = function_body(BLE_SOURCE, "void BLENavigationServer::process()")
        self.assertIn("drainProbeRecords()", process)
        scope = BLE_SOURCE.split("class HostActivityScope {", 1)[1].split("\nclass ", 1)[0]
        self.assertIn("onNimbleHostTask()", scope)

    def test_all_resumable_bursts_leave_room_for_control_replies(self):
        pump = function_body(
            BLE_SOURCE, "static void pumpPendingDeviceTransferStatusChunks() {"
        )
        self.assertIn("sendPendingDeviceTransferStatusChunks();", pump)
        self.assertNotIn(".nextFrame(", pump)
        for name in ("pumpPendingMapTransferStatusChunks",
                     "sendPendingDeviceTransferStatusChunks",
                     "pumpPendingRendererDiagnosticsChunks",
                     "pumpScreenConfigurationNotifications"):
            with self.subTest(producer=name):
                body = function_body(BLE_SOURCE, f"static void {name}() {{")
                check = body.index("ble_notification_dispatch_policy::canQueueChunk(")
                if name == "pumpScreenConfigurationNotifications":
                    self.assertLess(body.index("screenConfigurationAckPending"), check)
                    self.assertLess(check, body.index("encodeChunk("))
                else:
                    self.assertLess(body.index("for ("), check)
                    self.assertLess(check, body.index(".nextFrame("))

    def test_chunked_map_status_resumes_after_each_host_drain(self):
        notify = function_body(
            BLE_SOURCE, "static void notifyMapTransferStatus"
        )
        self.assertIn("pendingMapTransferStatusChunks.begin", notify)
        self.assertIn("pumpPendingMapTransferStatusChunks()", notify)

        pump = function_body(
            BLE_SOURCE, "static void pumpPendingMapTransferStatusChunks() {"
        )
        self.assertIn("deferredNotificationAvailableCapacity()", pump)
        self.assertIn("notifyAuthenticatedNavigation", pump)
        self.assertIn("pendingMapTransferStatusChunks.advance()", pump)
        self.assertLess(
            pump.index("notifyAuthenticatedNavigation"),
            pump.index("pendingMapTransferStatusChunks.advance()"),
        )

        event_handler = function_body(
            BLE_SOURCE,
            "static void deferredNotificationEventHandler(struct ble_npl_event *event) {",
        )
        self.assertIn("pendingMapTransferStatusContinuation.load", event_handler)
        self.assertIn("ui_scheduler::notify(ui_scheduler::WakeReason::Ble)", event_handler)

        process = function_body(BLE_SOURCE, "void BLENavigationServer::process()")
        self.assertIn("pumpPendingMapTransferStatusChunks()", process)


class DeferredEpochTests(unittest.TestCase):
    def test_reused_handle_and_retired_head(self):
        library = Path(__file__).resolve().parents[2] / "lib/ble_navigation"
        source = (library / "ble_navigation.cpp").read_text()

        def extract(start, end):
            offset = source.index(start)
            return source[offset:source.index(end, offset)]

        unit = r"""
#include <atomic>
#include <cassert>
#include <cstring>
#include <cstdint>
#include "ble_link_outbox.hpp"
#include "deferred_notification_dispatch_policy.hpp"
#define portENTER_CRITICAL(x) ((void)0)
#define portEXIT_CRITICAL(x) ((void)0)
#define portMUX_TYPE int
#define portMUX_INITIALIZER_UNLOCKED 0
#define CONFIG_BT_NIMBLE_MAX_CONNECTIONS 2
template<class T> struct StartupConstructed { T value{}; };
struct { void printf(const char *, ...) {} } Serial;
namespace ui_scheduler { enum class WakeReason { Ble }; void notify(WakeReason) {} }
struct NimBLECharacteristic {};
using Link = ble_link_snapshot::Link;
using LinkKey = ble_link_snapshot::Key;
using Recipient = ble_link_snapshot::Recipient;
constexpr uint16_t kAuthSubscription = 1;
constexpr uint16_t kNavigationSubscription = 2;
constexpr uint16_t kScreenSubscription = 4;
constexpr uint16_t kAutomationSubscription = 8;
NimBLECharacteristic authCh, *authCharacteristic = &authCh;
NimBLECharacteristic *mapTransferStatusCharacteristic = nullptr;
NimBLECharacteristic *screenConfigurationCharacteristic = nullptr;
ble_link_snapshot::Registry registry;
Link ownerLink() { return registry.byRole(ble_link_snapshot::Role::Owner); }
std::atomic<bool> deferredNotificationEventReady{true}, deferredNotificationEventPending{false};
std::atomic<uint32_t> deferredNotificationDrops{0};
""" + extract("// BEGIN deferred notification queue", "static struct ble_npl_event deferredNotificationEvent;") + extract(
            "// BEGIN deferred notification enqueue", "// END deferred notification enqueue"
        ) + r"""
using ble_notification_dispatch_policy::TransportResult;
uint8_t fresh = 42;
int calls = 0;
Link activeLink{};
TransportResult sendWireNotification(NimBLECharacteristic *, Recipient recipient,
                  uint16_t, const uint8_t *data, size_t, const char *) {
  assert(recipient.link.handle == 7 && registry.owns(recipient));
  if (++calls == 1) return TransportResult::Retry;
  assert(*data == fresh);
  if (calls == 2) {
    // Even a disconnect/retire and handle reuse between dispatch and complete
    // must preserve the replacement link's new head.
    registry.remove(activeLink);
    retireLinkNotifications(activeLink);
    activeLink = registry.admit(7, 3, 100, true);
    assert(registry.setSession(activeLink, ble_link_snapshot::Role::Owner, 30, 3));
    activeLink = registry.find(activeLink);
    assert(enqueueDeferredNotification(&authCh, activeLink, &fresh, 1));
  }
  return TransportResult::Sent;
}
""" + extract("static void processDeferredNotifications() {", "static void deferredNotificationEventHandler(") + r"""
int main() {
  uint8_t old = 1;
  activeLink = registry.admit(7, 1, 100, true);
  assert(registry.setSession(activeLink, ble_link_snapshot::Role::Owner, 10, 1));
  activeLink = registry.find(activeLink);
  for (int i = 0; i < ble_link_outbox::capacity; ++i) {
    assert(enqueueDeferredNotification(&authCh, activeLink, &old, 1));
  }
  processDeferredNotifications();
  assert(deferredNotificationDepth() == ble_link_outbox::capacity);
  const Link retired = activeLink;
  registry.remove(retired);
  retireLinkNotifications(retired);
  assert(deferredNotificationDepth() == 0);
  processDeferredNotifications();
  assert(calls == 1);
  activeLink = registry.admit(7, 2, 100, true);
  assert(retired != activeLink && !activeLink.owns(retired.recipient()));
  assert(registry.setSession(activeLink, ble_link_snapshot::Role::Owner, 20, 2));
  activeLink = registry.find(activeLink);
  assert(enqueueDeferredNotification(&authCh, activeLink, &fresh, 1));
  processDeferredNotifications();
  assert(deferredNotificationDepth() == 1);
  processDeferredNotifications();
  assert(calls == 3 && deferredNotificationDepth() == 0);
}
"""
        disconnect = function_body(
            source,
            "void onDisconnect(NimBLEServer *, ble_gap_conn_desc *desc) override {",
        )
        self.assertLess(
            disconnect.index("deviceOwnership.closeLink(link, now);"),
            disconnect.index("retireLinkNotifications(link);"),
        )
        self.assertLess(
            disconnect.index("retireLinkNotifications(link);"),
            disconnect.index("xSemaphoreGive(deviceOwnershipMutex);"),
        )
        confirm = function_body(
            source, "bool BLENavigationServer::confirmOwnershipPairing() {"
        )
        self.assertLess(
            confirm.index("notifyAuthResponse("),
            confirm.index("xSemaphoreGive(deviceOwnershipMutex);"),
        )
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "epoch"
            subprocess.run(["c++", "-std=c++17", "-I", str(library), "-x", "c++",
                            "-", "-o", str(binary)], input=unit, text=True, check=True)
            subprocess.run([binary], check=True)


if __name__ == "__main__":
    unittest.main()
