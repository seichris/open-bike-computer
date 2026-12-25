#if BLUETOOTH_RESTORATION_ADAPTER_TESTING
import Foundation
import CoreBluetooth

extension NavigationProtocolTests {
    // The API double drops commands before poweredOn. These tests invoke the
    // production delegate methods, adoption, reducer and discovery calls.
    // They do not qualify Apple's framework or a physical radio.
    static func testBluetoothRestorationAdapter() {
        func fixture(_ state: CBPeripheralState = .connected) -> (
            BLEManager, BLEScanDriverForTesting, CBCentralManager, CBPeripheral, CBPeripheral
        ) {
            let manager = BLEManager()
            let driver = BLEScanDriverForTesting()
            driver.isPoweredOn = false
            let central = CBCentralManager(delegate: manager, queue: nil, options: nil)
            let trusted = CBPeripheral()
            trusted.central = central
            trusted.state = state
            let extra = CBPeripheral()
            extra.central = central
            extra.state = .connected
            central.knownPeripherals = [trusted, extra]
            manager.installScanDriverForTesting(driver, trustedPeripheralIdentifier: trusted.identifier,
                                                shouldAutoReconnect: true)
            manager.installCentralManagerForTesting(central)
            return (manager, driver, central, trusted, extra)
        }
        func restore(_ manager: BLEManager, _ central: CBCentralManager,
                     _ peripherals: [CBPeripheral]) {
            manager.centralManager(central, willRestoreState: [
                CBCentralManagerRestoredStatePeripheralsKey: peripherals
            ])
        }
        func powerOn(_ manager: BLEManager, _ driver: BLEScanDriverForTesting,
                     _ central: CBCentralManager) {
            driver.isPoweredOn = true
            central.state = .poweredOn
            manager.centralManagerDidUpdateState(central)
        }
        func advertise(_ manager: BLEManager, _ central: CBCentralManager,
                       _ peripheral: CBPeripheral) {
            for _ in 0..<20 where !central.isScanning {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            assert(central.isScanning, "fresh trusted scan remains active while awaiting physical teardown")
            manager.centralManager(central, didDiscover: peripheral,
                                   advertisementData: [:], rssi: -50)
        }
        for successor in ["clear", "route", "maneuver", "maneuver then clear"] {
            let (manager, _, central, trusted, _) = fixture()
            central.state = .poweredOn
            _ = manager.installAdapterLinkForTesting(trusted)
            var writes: [Data] = []
            manager.configureNavigationClearForTesting(.init(
                maximumWriteLength: 185, expectsWriteResponse: true, canSend: { true },
                write: { writes.append($0) }))
            manager.clearRouteGeometry()
            if successor == "route" {
                assert(manager.sendRouteGeometry(Data(repeating: 1, count: 8)), "route admitted")
            } else if successor.hasPrefix("maneuver") {
                assert(manager.sendNavigationData("2|120|Turn left"), "new maneuver admitted")
            }
            if successor.hasSuffix("clear") { manager.clearRouteGeometry() }
            manager.completeNavigationWriteForTesting(error: nil)
            manager.completeNavigationWriteForTesting(error: nil)
            let frames = writes.compactMap { RideBLEApplicationCommandEnvelopeV1.decode($0) }
            assert(frames.count == 2 && frames.map({ $0.memberIndex }) == [0,1] &&
                   frames[0].commandID == frames[1].commandID, "finish original clear before successor")
            assert(trusted.writes.isEmpty && writes.count == 2, "wait for application receipt")
            manager.handleRideApplicationAcknowledgementForTesting(.init(
                commandType: .navigationClear, result: .success, commandID: frames[0].commandID,
                stateGeneration: frames[0].stateGeneration, leaseGeneration: 1))
            assert(!manager.pendingNavigationClearForTesting, "only current clear intent settles")
            assertEqual(trusted.writes.count, successor == "route" ? 1 : 0, "route follows receipt")
            assertEqual(writes.count, successor == "maneuver" ? 3 : 2, "latest guidance wins")
            manager.clearConnectionStateForTesting()
        }
        for confirmedLegacy in [false, true] {
            let (manager, _, central, trusted, _) = fixture()
            central.state = .poweredOn
            _ = manager.installAdapterLinkForTesting(trusted)
            let screens = manager.deviceScreenConfigurationController
            screens.connect(deviceID: manager.connectedDeviceID!,
                            generation: manager.rideConnectionGenerationForTesting,
                            capabilities: .v1, maximumPlaintextWriteBytes: 185,
                            sendFrames: { _, _, _ in true })
            screens.draft = .legacyDefault
            screens.disconnect(deviceID: manager.connectedDeviceID, generation: manager.rideConnectionGenerationForTesting)
            manager.clearRouteGeometry()
            manager.useDeviceCapabilitiesFallback()
            assert(manager.pendingNavigationClearForTesting, "silence cannot settle the clear")
            assert(screens.draft == .legacyDefault, "silence preserves the same-device screen draft")
            manager.completeNavigationWriteForTesting(error: NSError(domain: "ATT", code: 1))
            if confirmedLegacy {
                manager.handleDeviceCapabilitiesNotification(Data(DeviceBLEProtocol.deviceCapabilitiesPrefix.utf8) + Data([0]))
                assert(!manager.pendingNavigationClearForTesting, "confirmed legacy clear stays best effort")
            } else {
                var packet = Data("CAP2".utf8) + Data([1])
                var mask = DeviceBLEProtocol.rideDeliveryAcknowledgementCapabilityMask.littleEndian
                withUnsafeBytes(of: &mask) { packet.append(contentsOf: $0) }
                manager.handleDeviceCapabilitiesNotification(packet)
                for _ in 0..<20 { manager.completeNavigationWriteForTesting(error: nil) }
                let frames = trusted.writes.compactMap { RideBLEApplicationCommandEnvelopeV1.decode($0.data) }
                assert(frames.map({ $0.memberIndex }) == [0,1] && manager.pendingNavigationClearForTesting,
                       "late CAP2 retries both members and waits for matching receipt")
            }
            manager.clearConnectionStateForTesting()
        }
        final class WatchTransport: PhoneWatchControllerTransporting {
            var requests: [WatchControllerRequestV1] = []
            var completions: [@Sendable (Result<WatchControllerResponseV1, PhoneWatchControllerTransportError>) -> Void] = []
            func sendWatchControllerRequest(
                _ request: WatchControllerRequestV1,
                completion: @escaping @Sendable (Result<WatchControllerResponseV1, PhoneWatchControllerTransportError>) -> Void
            ) {
                requests.append(request)
                completions.append(completion)
            }
            func queueWatchControllerRevocation(_ request: WatchControllerRequestV1) {}
            func queueWatchDirectRideReconciliation(_ request: WatchDirectRideReconciliationRequestV1) {}
        }
        for commit in [false, true] {
            let (manager, _, central, trusted, _) = fixture()
            central.state = .poweredOn
            let auth = manager.installAdapterLinkForTesting(trusted)
            let deadline = manager.beginWatchMutationForTesting(commit: commit)
            manager.peripheral(trusted, didWriteValueFor: auth, error: nil)
            assert(manager.watchMutationPendingForTesting && deadline.isValid, "ATT success still awaits receipt")
            deadline.fire()
            assert(!manager.watchMutationPendingForTesting && manager.watchControllerOperationError != nil,
                   "missing stage or commit reply no longer blocks administration")
            assert(manager.rideTransportPhase == .recovering && central.cancellations == [trusted.identifier],
                   "reconcile uncertain state on a fresh link")
            auth.value = Data(("WCTRL_COMMITTED|" + String(repeating: "01", count: 16)).utf8)
            manager.peripheral(trusted, didUpdateValueFor: auth, error: nil)
            assert(manager.watchControllerIDHex == nil, "late receipt cannot promote a controller")
            manager.clearConnectionStateForTesting()
            if commit {
                let key = manager.watchControllerIDsKeyForTesting
                let saved = UserDefaults.standard.object(forKey: key)
                defer { UserDefaults.standard.set(saved, forKey: key) }
                let peer = WatchTransport()
                manager.bindWatchConnectivityCoordinator(peer)
                manager.updateWatchConnectivityState(.init(isSupported: true, isActivated: true,
                    isPaired: true, isWatchAppInstalled: true, isReachable: true))
                let freshAuth = manager.installAdapterLinkForTesting(trusted)
                freshAuth.value = Data(("WCTRL_STATUS|" + String(repeating: "01", count: 16)).utf8)
                for _ in 0..<2 { manager.peripheral(trusted, didUpdateValueFor: freshAuth, error: nil) }
                assert(peer.requests.count == 1 && peer.requests.first?.operation == .promote,
                       "confirmed active controller promotes once, without staging a replacement")
                manager.clearConnectionStateForTesting()
            }
        }
        // Firmware ERROR| replies during WatchConnectivity-only phases must settle
        // overlapping rename/deregister operations instead of aborting Watch work.
        for deregister in [false, true] {
            let (manager, _, central, trusted, _) = fixture()
            let key = manager.watchControllerIDsKeyForTesting
            let saved = UserDefaults.standard.object(forKey: key)
            defer { UserDefaults.standard.set(saved, forKey: key) }
            central.state = .poweredOn
            let peer = WatchTransport()
            manager.bindWatchConnectivityCoordinator(peer)
            manager.updateWatchConnectivityState(.init(
                isSupported: true, isActivated: true,
                isPaired: true, isWatchAppInstalled: true, isReachable: true))
            let auth = manager.installAdapterLinkForTesting(trusted)
            let device = KnownBikeComputerDevice(
                deviceID: manager.connectedDeviceID!,
                peripheralIdentifier: trusted.identifier,
                name: "Bicino",
                lastConnectedAt: Date(),
                isLegacy: false)
            auth.value = Data(("WCTRL_STATUS|" + String(repeating: "01", count: 16)).utf8)
            manager.peripheral(trusted, didUpdateValueFor: auth, error: nil)
            assert(peer.requests.count == 1 && peer.requests.first?.operation == .promote &&
                   manager.watchMutationPendingForTesting,
                   "confirmed active controller enters Watch-only promotion")
            if deregister {
                manager.deregister(device: device)
                assert(!manager.autoReconnectEnabledForTesting,
                       "deregister suspends auto-reconnect while awaiting UNPAIRED2")
                auth.value = Data("ERROR|unpair_rejected".utf8)
            } else {
                manager.rename(device: device, to: "Commuter")
                auth.value = Data("ERROR|rename_rejected".utf8)
            }
            assertEqual(manager.deviceOperationDeviceID, device.deviceID,
                        "device operation starts while Watch promotion is in flight")
            manager.peripheral(trusted, didUpdateValueFor: auth, error: nil)
            assert(manager.deviceOperationDeviceID == nil && manager.pairingStatusMessage == nil,
                   "firmware ERROR settles rename or deregister instead of waiting for timeout")
            assertEqual(manager.pairingError,
                        deregister
                            ? "Could not deregister your Bicino: unpair rejected."
                            : "Could not rename your Bicino: rename rejected.",
                        "firmware rejection reports the device operation error")
            if deregister {
                assert(manager.autoReconnectEnabledForTesting,
                       "failed deregister restores auto-reconnect")
            }
            assert(manager.watchMutationPendingForTesting && manager.watchControllerOperationError == nil,
                   "Watch-only promotion remains pending while device operation fails")
            let requestID = peer.requests[0].requestID
            peer.completions[0](.success(WatchControllerResponseV1(requestID: requestID, accepted: true)))
            assert(waitForMainLoop(timeout: 1) { !manager.watchMutationPendingForTesting },
                   "pending Watch promotion still settles when WatchConnectivity replies")
            assert(manager.watchControllerOperationError == nil,
                   "Watch promotion completes without error")
            manager.clearConnectionStateForTesting()
        }
        do {
            let (manager, _, central, trusted, _) = fixture()
            central.state = .poweredOn
            let peer = WatchTransport()
            manager.bindWatchConnectivityCoordinator(peer)
            let auth = manager.installAdapterLinkForTesting(trusted)
            let device = KnownBikeComputerDevice(
                deviceID: manager.connectedDeviceID!,
                peripheralIdentifier: trusted.identifier,
                name: "Bicino",
                lastConnectedAt: Date(),
                isLegacy: false)
            _ = manager.beginWatchMutationForTesting(commit: false)
            auth.value = Data(("WCTRL_STAGED|" + String(repeating: "01", count: 16) + "|" + String(repeating: "02", count: 16)).utf8)
            manager.peripheral(trusted, didUpdateValueFor: auth, error: nil)
            assert(peer.requests.count == 1 && peer.requests.first?.operation == .proveEnrollment &&
                   manager.watchMutationPendingForTesting,
                   "staged challenge enters Watch-only proof request")
            manager.rename(device: device, to: "Commuter")
            auth.value = Data("ERROR|rename_rejected".utf8)
            manager.peripheral(trusted, didUpdateValueFor: auth, error: nil)
            assert(manager.deviceOperationDeviceID == nil && manager.pairingStatusMessage == nil,
                   "firmware ERROR settles rename during Watch-only proof request")
            assertEqual(manager.pairingError, "Could not rename your Bicino: rename rejected.",
                        "rename rejection is reported during Watch-only proof request")
            assert(manager.watchMutationPendingForTesting && manager.watchControllerOperationError == nil,
                   "Watch-only proof request remains pending")
            manager.clearConnectionStateForTesting()
        }
        for (phase, detail) in [
            ("staging", "watch_controller_stage_rejected"),
            ("committing", "watch_controller_commit_rejected"),
            ("revoking", "watch_controller_revoke_rejected"),
        ] {
            let (manager, _, central, trusted, _) = fixture()
            let key = manager.watchControllerIDsKeyForTesting
            let saved = UserDefaults.standard.object(forKey: key)
            defer { UserDefaults.standard.set(saved, forKey: key) }
            central.state = .poweredOn
            let auth = manager.installAdapterLinkForTesting(trusted)
            let device = KnownBikeComputerDevice(
                deviceID: manager.connectedDeviceID!,
                peripheralIdentifier: trusted.identifier,
                name: "Bicino",
                lastConnectedAt: Date(),
                isLegacy: false)
            switch phase {
            case "staging":
                _ = manager.beginWatchMutationForTesting(commit: false)
            case "committing":
                _ = manager.beginWatchMutationForTesting(commit: true)
            default:
                auth.value = Data(("WCTRL_STATUS|" + String(repeating: "01", count: 16)).utf8)
                manager.peripheral(trusted, didUpdateValueFor: auth, error: nil)
                manager.revokeWatchController(for: device)
            }
            assert(manager.watchMutationPendingForTesting,
                   "firmware-facing Watch phase is active before ERROR|")
            auth.value = Data("ERROR|\(detail)".utf8)
            manager.peripheral(trusted, didUpdateValueFor: auth, error: nil)
            assert(!manager.watchMutationPendingForTesting,
                   "firmware ERROR settles firmware-facing Watch phase")
            assertEqual(manager.watchControllerOperationError,
                        "Your Bicino rejected the Apple Watch change: \(detail.replacingOccurrences(of: "_", with: " ")).",
                        "firmware rejection is reported on firmware-facing Watch phases")
            assert(manager.pairingError == nil,
                   "firmware-facing Watch error does not leak into pairingError")
            manager.clearConnectionStateForTesting()
        }
        for ready in [false, true] {
            let (manager, _, central, trusted, _) = fixture()
            central.state = .poweredOn
            manager.installRideRecoveryDeadlineForTesting(timeout: 0.03)
            let auth = manager.installAdapterLinkForTesting(trusted, ready: ready)
            if ready {
                manager.requestNameForTesting()
                manager.peripheral(trusted, didWriteValueFor: auth, error: NSError(domain: "ATT", code: 1))
            } else {
                manager.fireAuthenticationTimeoutForTesting()
                manager.finishAuthenticationForTesting(trusted)
            }
            let count = trusted.writes.count
            manager.peripheral(trusted, didWriteValueFor: auth, error: nil)
            manager.requestNameForTesting()
            assert(!manager.sendRouteGeometry(Data(repeating: 1, count: 8)), "retired writer closed")
            assertEqual(trusted.writes.count, count, "late callbacks cannot issue writes")
            assert(!manager.isNavigationReady && manager.rideTransportPhase == .recovering,
                   "timeout and post-login AUTH error retire the generation")
            assertEqual(central.cancellations, [trusted.identifier], "one cancellation")
            assert(waitForMainLoop(timeout: 1) { manager.rideRecoveryMessage != nil },
                   "missing boundary warns the rider")
            manager.clearConnectionStateForTesting()
        }
        func recordedDiagnosticEvents(
            under root: URL,
            recorder: RideDiagnosticsRecorder
        ) -> [RideDiagnosticEvent] {
            recorder.flush()
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.allObjects as! [URL]
            return files.filter { $0.pathExtension == "jsonl" }.flatMap { file in
                (try! Data(contentsOf: file)).split(separator: 0x0a).compactMap {
                    try? JSONDecoder().decode(RideDiagnosticEvent.self, from: Data($0))
                }
            }
        }
        // Non-pairing Watch enrollment deadline timeouts retire the link and
        // fence writers without leaking into pairingError or authentication_failed.
        for phase in ["staging", "committing", "revoking"] {
            let (manager, _, central, trusted, _) = fixture()
            let key = manager.watchControllerIDsKeyForTesting
            let saved = UserDefaults.standard.object(forKey: key)
            defer { UserDefaults.standard.set(saved, forKey: key) }
            central.state = .poweredOn
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let recorder = RideDiagnosticsRecorder(rootURL: root)
            manager.diagnosticsRecorder = recorder
            let auth = manager.installAdapterLinkForTesting(trusted)
            let device = KnownBikeComputerDevice(
                deviceID: manager.connectedDeviceID!,
                peripheralIdentifier: trusted.identifier,
                name: "Bicino",
                lastConnectedAt: Date(),
                isLegacy: false)
            switch phase {
            case "staging":
                _ = manager.beginWatchMutationForTesting(commit: false)
            case "committing":
                _ = manager.beginWatchMutationForTesting(commit: true)
            default:
                auth.value = Data(("WCTRL_STATUS|" + String(repeating: "01", count: 16)).utf8)
                manager.peripheral(trusted, didUpdateValueFor: auth, error: nil)
                manager.revokeWatchController(for: device)
            }
            manager.peripheral(trusted, didWriteValueFor: auth, error: nil)
            assert(manager.watchMutationPendingForTesting,
                   "firmware-facing Watch phase waits for firmware reply before timeout")
            manager.fireWatchControllerDeadlineForTesting()
            assert(!manager.watchMutationPendingForTesting,
                   "Watch enrollment deadline clears pending Watch mutation")
            assertEqual(manager.watchControllerOperationError,
                        "Keep the unlocked Apple Watch nearby, open its Bicino app, and try again.",
                        "Watch enrollment timeout reports Watch-specific guidance")
            assert(manager.pairingError == nil,
                   "Watch enrollment timeout must not leak into pairingError")
            assert(!manager.isNavigationReady && manager.rideTransportPhase == .recovering,
                   "Watch enrollment timeout retires the physical link generation")
            assertEqual(manager.rideTransportFailureReason, .applicationTimeout,
                        "Watch enrollment timeout records applicationTimeout failure reason")
            assertEqual(central.cancellations, [trusted.identifier],
                        "Watch enrollment timeout cancels the retiring link once")
            let writesBefore = trusted.writes.count
            manager.requestNameForTesting()
            assert(!manager.sendRouteGeometry(Data(repeating: 1, count: 8)),
                   "retired Watch timeout link closes ride writer")
            assertEqual(trusted.writes.count, writesBefore,
                        "retired Watch timeout link fences AUTH writes")
            let events = recordedDiagnosticEvents(under: root, recorder: recorder)
            let timeoutEvent = events.last { $0.event == "watch_enrollment_timeout" }
            assert(timeoutEvent?.level == .warning && timeoutEvent?.category == .ble,
                   "Watch enrollment timeout records a warning BLE diagnostic")
            assertEqual(timeoutEvent?.fields["reason"], "watch_enrollment_timeout",
                        "Watch enrollment timeout carries watch_enrollment_timeout reason")
            assertEqual(timeoutEvent?.fields["phase"], phase,
                        "Watch enrollment timeout identifies the timed-out Watch phase")
            assert(!events.contains { $0.event == "authentication_failed" || $0.event == "trusted_handshake_timeout" },
                   "Watch enrollment timeout is not classified as authentication_failed or trusted_handshake_timeout")
            trusted.state = .disconnected
            manager.centralManager(central, didDisconnectPeripheral: trusted, error: nil)
            assert(manager.pairingError == nil,
                   "disconnect after Watch enrollment timeout keeps pairingError clear")
            assert(central.isScanning && manager.currentScanPurpose == .trustedReconnect(trusted.identifier),
                   "Watch enrollment timeout preserves trusted reconnect policy")
            manager.clearConnectionStateForTesting()
        }
        // A trusted-session handshake timeout retires the link and resumes
        // trusted reconnect without leaking pairingError or authentication_failed.
        do {
            let (manager, _, central, trusted, _) = fixture()
            central.state = .poweredOn
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let recorder = RideDiagnosticsRecorder(rootURL: root)
            manager.diagnosticsRecorder = recorder
            _ = manager.installAdapterLinkForTesting(trusted, ready: false)
            manager.fireAuthenticationTimeoutForTesting()
            manager.finishAuthenticationForTesting(trusted)
            assert(manager.pairingError == nil && manager.watchControllerOperationError == nil,
                   "trusted handshake timeout must not leak into pairing or Watch UI errors")
            assert(!manager.isNavigationReady && manager.rideTransportPhase == .recovering,
                   "trusted handshake timeout retires the physical link generation")
            assertEqual(manager.rideTransportFailureReason, .connectionFailed,
                        "trusted handshake timeout records connectionFailed failure reason")
            assertEqual(central.cancellations, [trusted.identifier],
                        "trusted handshake timeout cancels the stalled link once")
            let writesBefore = trusted.writes.count
            manager.requestNameForTesting()
            assert(!manager.sendRouteGeometry(Data(repeating: 1, count: 8)),
                   "retired trusted handshake link closes ride writer")
            assertEqual(trusted.writes.count, writesBefore,
                        "retired trusted handshake link fences AUTH writes")
            let events = recordedDiagnosticEvents(under: root, recorder: recorder)
            let timeoutEvent = events.last { $0.event == "trusted_handshake_timeout" }
            assert(timeoutEvent?.level == .warning && timeoutEvent?.category == .ble,
                   "trusted handshake timeout records a warning BLE diagnostic")
            assertEqual(timeoutEvent?.fields["reason"], "trusted_handshake_timeout",
                        "trusted handshake timeout carries trusted_handshake_timeout reason")
            assertEqual(timeoutEvent?.fields["phase"], "authenticating",
                        "trusted handshake timeout records the authenticating phase")
            assert(!events.contains { $0.event == "authentication_failed" || $0.event == "watch_enrollment_timeout" },
                   "trusted handshake timeout is not classified as authentication_failed or watch_enrollment_timeout")
            trusted.state = .disconnected
            manager.centralManager(central, didDisconnectPeripheral: trusted, error: nil)
            assert(manager.pairingError == nil,
                   "disconnect after trusted handshake timeout keeps pairingError clear")
            assert(central.isScanning && manager.currentScanPurpose == .trustedReconnect(trusted.identifier),
                   "trusted handshake timeout preserves trusted reconnect policy")
            manager.clearConnectionStateForTesting()
        }
        // A genuine pairing timeout retains user-visible pairingError,
        // authentication_failed diagnostics, writer fencing, and reconnect suppression.
        do {
            let (manager, _, central, _, extra) = fixture(.disconnected)
            extra.state = .disconnected
            central.state = .poweredOn
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let recorder = RideDiagnosticsRecorder(rootURL: root)
            manager.diagnosticsRecorder = recorder
            let candidate = DiscoveredBikeComputerDevice(
                peripheralIdentifier: extra.identifier,
                advertisedName: "Bicino",
                shortIdentifier: "1234",
                identitySuffix: nil,
                isClaimed: false,
                rssi: -50,
                lastSeenAt: Date()
            )
            manager.pair(with: candidate, name: "New Bicino")
            extra.state = .connected
            manager.centralManager(central, didConnect: extra)
            let navigation = CBCharacteristic(
                DeviceBLEProtocol.navigationCharacteristicUUIDString,
                properties: [.write, .notify])
            let auth = CBCharacteristic(
                DeviceBLEProtocol.authCharacteristicUUIDString,
                properties: [.write, .notify])
            let service = CBService(
                DeviceBLEProtocol.serviceUUIDString,
                characteristics: [navigation, auth])
            extra.services = [service]
            manager.peripheral(extra, didDiscoverServices: nil)
            manager.peripheral(extra, didDiscoverCharacteristicsFor: service, error: nil)
            manager.peripheral(extra, didUpdateNotificationStateFor: auth, error: nil)
            manager.fireAuthenticationTimeoutForTesting()
            manager.finishAuthenticationForTesting(extra)
            assertEqual(manager.pairingError,
                        "Pairing timed out. Bring the Bicino closer and try again.",
                        "genuine pairing timeout surfaces the pairing error to the user")
            assert(manager.pairingStatusMessage == nil && manager.watchControllerOperationError == nil,
                   "genuine pairing timeout clears pairing status without touching Watch error")
            assert(!manager.isNavigationReady && manager.rideTransportPhase == .recovering,
                   "genuine pairing timeout retires the physical link generation")
            assertEqual(manager.rideTransportFailureReason, .authenticationFailed,
                        "genuine pairing timeout records authenticationFailed failure reason")
            assertEqual(central.cancellations, [extra.identifier],
                        "genuine pairing timeout cancels the pairing link once")
            let writesBefore = extra.writes.count
            manager.requestNameForTesting()
            assert(!manager.sendRouteGeometry(Data(repeating: 1, count: 8)),
                   "retired pairing link closes ride writer")
            assertEqual(extra.writes.count, writesBefore,
                        "retired pairing link fences AUTH writes")
            let events = recordedDiagnosticEvents(under: root, recorder: recorder)
            let authFailed = events.last { $0.event == "authentication_failed" }
            assert(authFailed?.level == .warning && authFailed?.category == .ble,
                   "genuine pairing timeout records a warning authentication_failed diagnostic")
            assertEqual(authFailed?.fields["reason"], "authentication_failed",
                        "genuine pairing timeout preserves authentication_failed reason")
            assert(!events.contains { $0.event == "trusted_handshake_timeout" || $0.event == "watch_enrollment_timeout" },
                   "genuine pairing timeout does not emit non-pairing timeout diagnostics")
            extra.state = .disconnected
            manager.centralManager(central, didDisconnectPeripheral: extra, error: nil)
            assertEqual(manager.pairingError,
                        "Pairing timed out. Bring the Bicino closer and try again.",
                        "disconnect after genuine pairing timeout preserves the timeout message")
            assert(!central.isScanning,
                   "genuine pairing timeout suppresses automatic reconnect")
            manager.cancelPairing()
            manager.clearConnectionStateForTesting()
        }
        do {
            let (manager, _, central, trusted, _) = fixture()
            central.state = .poweredOn
            _ = manager.installAdapterLinkForTesting(trusted)
            let screens = manager.deviceScreenConfigurationController
            screens.connect(deviceID: manager.connectedDeviceID!,
                            generation: manager.rideConnectionGenerationForTesting,
                            capabilities: .v1, maximumPlaintextWriteBytes: 185,
                            sendFrames: { _, _, _ in true })
            assertEqual(screens.state, .loading, "snapshot waiting for final dispatch")
            manager.centralManager(central, didDisconnectPeripheral: trusted, error: nil)
            if case .failed = screens.state {} else { assert(false, "disconnect settles queued snapshot") }
            manager.clearConnectionStateForTesting()
        }
        do {
            let (manager, driver, central, trusted, extra) = fixture(.connecting)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            assert(central.cancellations.isEmpty,
                   "a pending background reconnect stays with CoreBluetooth")
            manager.setApplicationActive(true)
            assert(waitForMainLoop(timeout: 10) {
                central.cancellations == [trusted.identifier]
            }, "foregrounding cancels a stalled trusted connect after its deadline")
            assert(central.connections.isEmpty && !central.isScanning,
                   "recovery waits for CoreBluetooth to finish cancelling the old attempt")
            trusted.state = .disconnected
            manager.centralManager(central, didFailToConnect: trusted, error: nil)
            advertise(manager, central, extra)
            assert(central.connections.isEmpty,
                   "recovery does not connect to another advertised Bike Computer")
            advertise(manager, central, trusted)
            assertEqual(central.connections, [trusted.identifier],
                        "the saved Bike Computer reconnects from a fresh advertisement")
            manager.clearConnectionStateForTesting()
        }
        for (yieldingToWatch, error, reason) in [
            (false, nil, "connection_ended"),
            (true, nil, "watch_direct_handoff"),
            (true, NSError(domain: "HostTransport", code: 1), "transport_error"),
        ] as [(Bool, NSError?, String)] {
            let (manager, driver, central, trusted, _) = fixture(.connecting)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            trusted.state = .connected
            manager.centralManager(central, didConnect: trusted)
            manager.installScanDriverForTesting(driver,
                trustedPeripheralIdentifier: trusted.identifier,
                isExclusiveOperationActive: yieldingToWatch)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let recorder = RideDiagnosticsRecorder(rootURL: root)
            manager.diagnosticsRecorder = recorder
            manager.centralManager(central, didDisconnectPeripheral: trusted, error: error)
            recorder.flush()
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.allObjects as! [URL]
            let records = files.filter { $0.pathExtension == "jsonl" }.flatMap { file in
                (try! Data(contentsOf: file)).split(separator: 0x0a).compactMap {
                    try? JSONDecoder().decode(RideDiagnosticEvent.self, from: Data($0))
                }
            }
            let disconnect = records.last { $0.event == "transport_disconnected" }
            assertEqual(disconnect?.fields["reason"], reason,
                        "diagnostics distinguish a Watch handoff from an unattributed close or transport error")
            assertEqual(disconnect?.level, error == nil ? .info : .warning,
                        "a Watch handoff must not hide a real transport error")
            manager.clearConnectionStateForTesting()
        }
        // Production yield: the adapter cancels a late phone link during
        // Watch-direct preparation. The Watch release may be processed before
        // CoreBluetooth reports that cancelled link's disconnect.
        for releaseFirst in [false, true] {
            let (manager, driver, central, trusted, _) = fixture(.connecting)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            let known = KnownBikeComputerDevice(
                deviceID: "00112233445566778899aabbfa85158d",
                peripheralIdentifier: trusted.identifier,
                name: "Known Bicino",
                lastConnectedAt: Date(),
                isLegacy: false
            )
            manager.installScanDriverForTesting(driver, knownDevices: [known],
                trustedPeripheralIdentifier: trusted.identifier,
                isExclusiveOperationActive: true)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let recorder = RideDiagnosticsRecorder(rootURL: root)
            manager.diagnosticsRecorder = recorder
            func disconnectReasons() -> [String?] {
                recorder.flush()
                let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.allObjects as! [URL]
                return files.filter { $0.pathExtension == "jsonl" }.flatMap { file in
                    (try! Data(contentsOf: file)).split(separator: 0x0a).compactMap {
                        try? JSONDecoder().decode(RideDiagnosticEvent.self, from: Data($0))
                    }
                }.filter { $0.event == "transport_disconnected" }.map { $0.fields["reason"] }
            }
            trusted.state = .connected
            manager.centralManager(central, didConnect: trusted)
            assert(central.cancellations.contains(trusted.identifier),
                   "the adapter yields a late phone link to the Watch")
            if releaseFirst {
                let release = try! WatchDirectRidePreparationRequestV1(
                    preparationID: UUID(uuidString: "DDDDDDDD-EEEE-FFFF-AAAA-BBBBBBBBBBBB")!,
                    operation: .release,
                    deviceID: known.deviceID
                )
                assert(manager.handleWatchDirectRidePreparationRequest(
                    release, phoneNavigationActive: false).accepted,
                       "the matching Watch release ends preparation")
            }
            manager.centralManager(central, didDisconnectPeripheral: trusted, error: nil)
            assertEqual(disconnectReasons(), ["watch_direct_handoff"],
                        "the yielded link is a Watch handoff even if release was processed first")
            if releaseFirst {
                // The handoff attribution belongs to that one cancelled link.
                restore(manager, central, [trusted])
                manager.centralManager(central, didDisconnectPeripheral: trusted, error: nil)
                assertEqual(disconnectReasons(), ["watch_direct_handoff", "connection_ended"],
                            "a later error-free close is not attributed to an old handoff")
            }
            manager.clearConnectionStateForTesting()
        }
        for state in [CBPeripheralState.connected, .connecting, .disconnected, .disconnecting] {
            let (manager, driver, central, trusted, extra) = fixture(state)
            restore(manager, central, [trusted, extra])
            assert(central.commands.isEmpty && central.droppedCommands.isEmpty,
                   "willRestoreState must not issue platform commands before poweredOn")
            assertEqual(manager.rideTransportPhase, .idle,
                        "restoration cannot start authentication before readiness")
            assert(manager.hasActiveTransportSession,
                   "pending restoration reserves the connection against competing reconnects")
            manager.reconnectToLastDevice()
            manager.centralManagerDidUpdateState(central) // Initial unknown is not radio loss.
            powerOn(manager, driver, central)
            assertEqual(central.droppedCommands.count, 0, "no platform operation was lost")
            assertEqual(central.cancellations.filter { $0 == extra.identifier }.count, 1,
                        "rejected restored links are cancelled when the radio is ready")
            switch state {
            case .connected:
                assertEqual(trusted.serviceDiscoveries, 0, "old secure session cannot accept a fresh plaintext handshake")
                assertEqual(central.cancellations.filter { $0 == trusted.identifier }.count, 1,
                            "retained secure link is retired once at readiness")
                assertEqual(manager.rideTransportPhase, .recovering, "wait for confirmed teardown")
                let generation = manager.rideConnectionGenerationForTesting
                powerOn(manager, driver, central)
                restore(manager, central, [trusted])
                assertEqual(central.cancellations.filter { $0 == trusted.identifier }.count, 1,
                            "duplicate readiness/restoration cannot restart cancellation")
                assert(central.connections.isEmpty, "never reconnect before the disconnect callback")
                trusted.state = .disconnected
                manager.centralManager(central, didDisconnectPeripheral: trusted, error: nil)
                assert(central.connections.isEmpty, "local disconnect does not prove physical teardown")
                manager.reconnectToLastDevice()
                manager.reconnect()
                assert(central.connections.isEmpty && trusted.serviceDiscoveries == 0,
                       "cached and manual reconnect cannot bypass the physical advertisement barrier")
                advertise(manager, central, trusted)
                assertEqual(central.connections, [trusted.identifier], "fresh advertisement admits the new connection")
                assert(manager.rideConnectionGenerationForTesting > generation,
                       "fresh session uses a new generation")
                trusted.state = .connected
                manager.centralManager(central, didConnect: trusted)
                assertEqual(manager.rideTransportPhase, .authenticating, "real new connection starts authentication")
                let freshGeneration = manager.rideConnectionGenerationForTesting
                manager.centralManager(central, didConnect: trusted)
                assertEqual(trusted.serviceDiscoveries, 1, "duplicate callbacks cannot restart discovery")
                assertEqual(manager.rideConnectionGenerationForTesting, freshGeneration,
                            "duplicate restoration cannot replace the active generation")
            case .connecting:
                assert(central.connections.isEmpty, "keep the OS-owned pending connect")
                assertEqual(trusted.serviceDiscoveries, 0, "connecting waits for the real connection callback")
                trusted.state = .connected
                manager.centralManager(central, didConnect: trusted)
                assertEqual(trusted.serviceDiscoveries, 1, "real connect resumes discovery")
            case .disconnected:
                assert(central.connections.isEmpty, "disconnected restoration does not assume cached link is fresh")
                advertise(manager, central, trusted)
                assertEqual(central.connections, [trusted.identifier], "advertising disconnected restoration connects once")
                trusted.state = .connected
                manager.centralManager(central, didConnect: trusted)
                assertEqual(trusted.serviceDiscoveries, 1, "new connection discovers once")
            case .disconnecting:
                assertEqual(central.cancellations.filter { $0 == trusted.identifier }.count, 1,
                            "disconnecting restoration retires through bounded recovery")
            }
            manager.clearConnectionStateForTesting()
        }

        do {
            let (manager, driver, central, trusted, _) = fixture(.connecting)
            restore(manager, central, [trusted])
            trusted.state = .connected
            manager.centralManager(central, didConnect: trusted)
            assert(central.commands.isEmpty && central.droppedCommands.isEmpty,
                   "early restored didConnect cannot cancel or discover before readiness")
            powerOn(manager, driver, central)
            assertEqual(trusted.serviceDiscoveries, 0, "replay observes and retires the retained secure link")
            assertEqual(central.cancellations, [trusted.identifier], "early callback is retired only after readiness")
            manager.clearConnectionStateForTesting()
        }

        for invalidatingState in [CBManagerState.poweredOff, .resetting, .unauthorized, .unsupported] {
            let (manager, driver, central, trusted, _) = fixture()
            restore(manager, central, [trusted])
            central.state = invalidatingState
            manager.centralManagerDidUpdateState(central)
            powerOn(manager, driver, central)
            assertEqual(trusted.serviceDiscoveries, 0, "radio invalidation retires the old snapshot")
            assert(central.connections.isEmpty && central.cancellations.isEmpty && central.droppedCommands.isEmpty,
                   "invalidated peripherals receive no later operations")
            manager.clearConnectionStateForTesting()
        }
        do {
            let (manager, driver, central, trusted, _) = fixture()
            restore(manager, central, [trusted])
            manager.clearConnectionStateForTesting()
            powerOn(manager, driver, central)
            assertEqual(trusted.serviceDiscoveries, 0, "explicit cleanup retires deferred restoration")
        }
        for watchOwnsConnection in [false, true] {
            let (manager, driver, central, trusted, extra) = fixture()
            restore(manager, central, [trusted, extra])
            manager.installScanDriverForTesting(driver,
                trustedPeripheralIdentifier: watchOwnsConnection ? trusted.identifier : UUID(),
                isExclusiveOperationActive: watchOwnsConnection)
            powerOn(manager, driver, central)
            assertEqual(Set(central.cancellations), Set([trusted.identifier, extra.identifier]),
                        "current trust and Watch ownership are checked when replay executes")
            assertEqual(trusted.serviceDiscoveries, 0, "an ineligible restored link never discovers")
            assert(central.connections.isEmpty && central.droppedCommands.isEmpty,
                   "rejected links cannot start a phone connection")
            manager.clearConnectionStateForTesting()
        }
        do {
            let (manager, driver, central, trusted, _) = fixture()
            driver.isPoweredOn = true
            central.state = .poweredOn
            restore(manager, central, [trusted])
            assertEqual(central.cancellations, [trusted.identifier], "already-powered-on restoration retires immediately")
            assertEqual(trusted.serviceDiscoveries, 0, "no plaintext handshake on a retained session")
            manager.clearConnectionStateForTesting()
        }
        // A restored pending connect may stay in .disconnecting even after
        // the device wakes. A new callback source must isolate the old one.
        do {
            let (manager, driver, old, trusted, _) = fixture(.connecting)
            manager.setConnectionTimeoutForTesting(0.02)
            manager.installRideRecoveryDeadlineForTesting(timeout: 0.04)
            restore(manager, old, [trusted])
            powerOn(manager, driver, old)
            manager.setApplicationActive(true)
            assert(waitForMainLoop(timeout: 1) {
                old.cancellations == [trusted.identifier]
            }, "cancel a stalled restored connect first")
            trusted.state = .disconnecting
            assert(waitForMainLoop(timeout: 1) {
                manager.currentCentralForTesting !== old
            }, "retire a never-connected callback source stuck disconnecting")
            let fresh = manager.currentCentralForTesting
            assert(old.delegate == nil && trusted.delegate == nil &&
                   fresh.commands.isEmpty && fresh.droppedCommands.isEmpty,
                   "old delegates detached and no commands before powered on")
            trusted.central = fresh
            trusted.state = .disconnected
            fresh.knownPeripherals = [trusted]
            powerOn(manager, driver, fresh)
            advertise(manager, fresh, trusted)
            assertEqual(fresh.connections, [trusted.identifier], "new manager connects once")
            let generation = manager.rideConnectionGenerationForTesting
            old.state = .poweredOff
            manager.centralManagerDidUpdateState(old)
            restore(manager, old, [trusted])
            manager.centralManager(old, didFailToConnect: trusted, error: nil)
            manager.centralManager(old, didDisconnectPeripheral: trusted, error: nil)
            trusted.state = .connected
            manager.centralManager(old, didConnect: trusted)
            assert(manager.rideConnectionGenerationForTesting == generation &&
                   manager.rideTransportPhase == .connecting &&
                   trusted.serviceDiscoveries == 0 && trusted.writes.isEmpty,
                   "late old callbacks cannot tear down or authenticate the replacement")
            manager.centralManager(fresh, didConnect: trusted)
            assertEqual(trusted.serviceDiscoveries, 1, "new callback starts discovery")
            manager.clearConnectionStateForTesting()
        }
        // Restored .connecting peripheral while board is asleep: foreground
        // timeout cancels it, CoreBluetooth transitions state to .disconnected
        // without delivering didFailToConnect/didDisconnectPeripheral, trusted
        // scan resumes, periodic held-link checks retry while asleep, and a
        // later wake held by iOS is adopted and enters authentication cleanly.
        do {
            let (manager, driver, central, trusted, extra) = fixture(.connecting)
            manager.setConnectionTimeoutForTesting(0.02)
            manager.installRideRecoveryDeadlineForTesting(timeout: 0.02)
            manager.setSystemHeldLinkCheckIntervalForTesting(0.02)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            manager.setApplicationActive(true)
            assert(waitForMainLoop(timeout: 1) {
                central.cancellations == [trusted.identifier]
            }, "foreground timeout cancels a stalled restored connecting attempt")
            assertEqual(manager.rideTransportPhase, .recovering,
                        "cancelled pending attempt enters bounded recovery")
            trusted.state = .disconnected
            assert(waitForMainLoop(timeout: 1) {
                manager.rideTransportPhase == .idle && central.isScanning
            }, "CoreBluetooth disconnected state without delegate callback settles never-connected recovery")
            assert(manager.rideRecoveryMessage == nil && !manager.hasActiveTransportSession,
                   "confirmed silent pending-connect cancel does not wedge recovery")
            assertEqual(manager.currentScanPurpose, .trustedReconnect(trusted.identifier),
                        "settled pending-connect cancel resumes trusted reconnect scan")
            assert(central.connections.isEmpty && central.scans == 1,
                   "resumed trusted scan does not spin scans or connect while board is asleep")

            central.systemConnectedPeripherals = [extra]
            assert(waitForMainLoop(timeout: 1) {
                central.systemConnectedQueries >= 3
            }, "system held-link check retries on a bounded cadence while scanning")
            assert(central.connections.isEmpty,
                   "untrusted system-held peripherals are never adopted")
            assertEqual(central.scans, 1,
                        "repeated held-link checks do not restart the BLE scan")

            // Only the stalled attempt needs the short timeout. A slow host
            // could otherwise cancel this one before its didConnect below.
            manager.setConnectionTimeoutForTesting(5)
            central.systemConnectedPeripherals = [extra, trusted]
            assert(waitForMainLoop(timeout: 1) {
                central.connections == [trusted.identifier]
            }, "waking bonded Bicino held by iOS is adopted by the periodic check")
            assert(!central.isScanning,
                   "adopting the system-held link stops scanning")
            assert(trusted.serviceDiscoveries == 0 && trusted.writes.isEmpty,
                   "no discovery or writes occur before didConnect and authentication")
            trusted.state = .connected
            manager.centralManager(central, didConnect: trusted)
            assertEqual(trusted.serviceDiscoveries, 1,
                        "connected system-held link begins service discovery")
            assertEqual(manager.rideTransportPhase, .authenticating,
                        "connected system-held link enters authentication")
            assert(trusted.writes.isEmpty,
                   "no writes are issued before authentication characteristics are ready")
            manager.clearConnectionStateForTesting()
        }
        // Fail-closed: mere timer expiry is never cancellation evidence while
        // CoreBluetooth still reports .connecting. Once CoreBluetooth later
        // reports .disconnected, a real foreground boundary unblocks recovery.
        do {
            let (manager, driver, central, trusted, _) = fixture(.connecting)
            manager.setConnectionTimeoutForTesting(0.02)
            manager.installRideRecoveryDeadlineForTesting(timeout: 0.02)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            manager.setApplicationActive(true)
            assert(waitForMainLoop(timeout: 1) {
                central.cancellations == [trusted.identifier]
            }, "timeout issues one cancellation")
            assert(waitForMainLoop(timeout: 1) {
                manager.rideRecoveryMessage != nil
            }, "still-connecting peripheral remains blocked after cancellation deadline")
            assertEqual(manager.rideTransportPhase, .recovering,
                        "mere timer expiry never advances recovery out of .recovering")
            assert(!central.isScanning && central.connections.isEmpty,
                   "blocked recovery does not scan or reconnect")

            trusted.state = .disconnected
            manager.setApplicationActive(false)
            manager.setApplicationActive(true)
            assert(manager.rideRecoveryMessage == nil && manager.rideTransportPhase == .idle,
                   "foregrounding after CoreBluetooth confirms .disconnected unblocks recovery")
            assert(central.isScanning && manager.currentScanPurpose == .trustedReconnect(trusted.identifier),
                   "unblocked recovery resumes trusted reconnect scanning")
            manager.clearConnectionStateForTesting()
        }
        // Fail-closed: an active connected link (isLinkConnected == true) must
        // never bypass didDisconnectPeripheral even if peripheral.state flips
        // to .disconnected, preserving the stale-ATT-callback fence.
        do {
            let (manager, _, central, trusted, _) = fixture()
            central.state = .poweredOn
            manager.installRideRecoveryDeadlineForTesting(timeout: 0.02)
            let auth = manager.installAdapterLinkForTesting(trusted, ready: true)
            manager.requestNameForTesting()
            manager.peripheral(trusted, didWriteValueFor: auth, error: NSError(domain: "ATT", code: 1))
            assertEqual(manager.rideTransportPhase, .recovering,
                        "ATT write error retires the active generation")
            trusted.state = .disconnected
            assert(waitForMainLoop(timeout: 1) {
                manager.rideRecoveryMessage != nil
            }, "active connected link still requires a real disconnect callback or radio boundary")
            assertEqual(manager.rideTransportPhase, .recovering,
                        "connected link never settles from peripheral.state alone")
            manager.setApplicationActive(true)
            manager.reconnectToLastDevice()
            assertEqual(manager.rideTransportPhase, .recovering,
                        "foreground and reconnect calls preserve the stale-ATT fence")
            assert(central.connections.isEmpty && !central.isScanning,
                   "fenced active link cannot start a competing connection")
            manager.clearConnectionStateForTesting()
        }
        // Fail-closed: a racing didConnect arriving during .recovering is
        // cancelled and never discovers services or opens auth.
        do {
            let (manager, driver, central, trusted, _) = fixture(.connecting)
            manager.setConnectionTimeoutForTesting(0.02)
            manager.installRideRecoveryDeadlineForTesting(timeout: 5.0)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            manager.setApplicationActive(true)
            assert(waitForMainLoop(timeout: 1) {
                central.cancellations == [trusted.identifier]
            }, "timeout enters recovering and cancels")
            trusted.state = .connected
            manager.centralManager(central, didConnect: trusted)
            assertEqual(trusted.serviceDiscoveries, 0,
                        "racing didConnect on a recovering generation never discovers services")
            assertEqual(manager.rideTransportPhase, .recovering,
                        "racing didConnect cannot promote a recovering generation")
            assertEqual(central.cancellations, [trusted.identifier, trusted.identifier],
                        "racing didConnect on a recovering generation is cancelled")
            manager.clearConnectionStateForTesting()
        }
        // Fail-closed: explicit disconnect while .connecting without callback
        // settles cleanly without auto-reconnecting or adopting a held link.
        do {
            let (manager, driver, central, trusted, _) = fixture(.connecting)
            manager.installRideRecoveryDeadlineForTesting(timeout: 0.02)
            manager.setSystemHeldLinkCheckIntervalForTesting(0.02)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            manager.disconnect()
            trusted.state = .disconnected
            central.systemConnectedPeripherals = [trusted]
            assert(waitForMainLoop(timeout: 1) {
                manager.rideTransportPhase == .idle
            }, "explicit disconnect of pending attempt settles once CoreBluetooth reports disconnected")
            assert(!manager.hasActiveTransportSession && manager.rideRecoveryMessage == nil,
                   "explicit disconnect leaves no active session or blocked warning")
            _ = waitForMainLoop(timeout: 0.08) { !central.connections.isEmpty || central.isScanning }
            assert(central.connections.isEmpty && !central.isScanning,
                   "explicit disconnect prevents trusted scanning and held-link adoption")
            manager.clearConnectionStateForTesting()
        }
        // Fail-closed: deliberate Watch handoff while .connecting without
        // callback suppresses phone reconnect/held-link checks until Watch release.
        do {
            let (manager, driver, central, trusted, _) = fixture(.connecting)
            let known = KnownBikeComputerDevice(
                deviceID: "00112233445566778899aabbfa85159a",
                peripheralIdentifier: trusted.identifier,
                name: "Watch Handoff Bicino",
                lastConnectedAt: Date(),
                isLegacy: false
            )
            assert(manager.installOwnedDeviceForTesting(
                known, ownerKey: Data(repeating: 0x42, count: 32)
            ) != nil, "install owned device for Watch handoff test")
            defer {
                manager.forgetLocally(device: known)
                manager.clearConnectionStateForTesting()
            }
            manager.clearConnectionStateForTesting()
            manager.installScanDriverForTesting(
                driver, knownDevices: [known],
                trustedPeripheralIdentifier: trusted.identifier,
                shouldAutoReconnect: true
            )
            manager.installRideRecoveryDeadlineForTesting(timeout: 0.02)
            manager.setSystemHeldLinkCheckIntervalForTesting(0.02)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            let prepID = UUID()
            let prepare = try! WatchDirectRidePreparationRequestV1(
                preparationID: prepID,
                operation: .prepare,
                deviceID: known.deviceID
            )
            assert(manager.handleWatchDirectRidePreparationRequest(
                prepare, flow: .disconnect, phoneNavigationActive: false
            ).accepted, "Watch handoff preparation is accepted")
            trusted.state = .disconnected
            central.systemConnectedPeripherals = [trusted]
            assert(waitForMainLoop(timeout: 1) {
                manager.rideTransportPhase == .idle
            }, "cancelled pending phone connect settles during Watch handoff")
            _ = waitForMainLoop(timeout: 0.08) { !central.connections.isEmpty || central.isScanning }
            assert(central.connections.isEmpty && !central.isScanning,
                   "deliberate Watch handoff suppresses phone reconnect and held-link adoption")
            let release = try! WatchDirectRidePreparationRequestV1(
                preparationID: prepID,
                operation: .release,
                deviceID: known.deviceID
            )
            assert(manager.handleWatchDirectRidePreparationRequest(
                release, flow: .disconnect, phoneNavigationActive: false
            ).accepted, "Watch handoff release is accepted")
            assert(waitForMainLoop(timeout: 1) {
                central.connections == [trusted.identifier]
            }, "releasing Watch handoff resumes trusted reconnect and adopts system-held link")
        }
        // Foregrounding after background suspension while scanning .trustedReconnect
        // past the grace period adopts a newly system-held Bicino without relaunch.
        do {
            let (manager, driver, central, trusted, _) = fixture(.disconnected)
            manager.setSystemHeldLinkCheckIntervalForTesting(0.02)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            manager.setApplicationActive(true)
            assert(waitForMainLoop(timeout: 1) {
                central.systemConnectedQueries >= 1
            }, "initial held-link check runs while board is asleep")
            assert(central.connections.isEmpty && central.scans == 1,
                   "asleep board leaves trusted scan steady without connecting")
            manager.setApplicationActive(false)
            central.systemConnectedPeripherals = [trusted]
            Thread.sleep(forTimeInterval: 0.03)
            manager.setApplicationActive(true)
            assertEqual(central.connections, [trusted.identifier],
                        "foregrounding after suspension adopts a newly system-held trusted Bicino")
            assertEqual(central.scans, 1,
                        "foregrounding into an active trusted scan does not spin scans")
            manager.clearConnectionStateForTesting()
        }
        // F1 policy gates: callback-free settlement requires both an explicitly
        // tracked never-connected attempt and an elapsed cancellation deadline.
        assert(!BLEConnectionPersistence.confirmsDisconnectedWithoutCallback(
            isRecovering: true,
            hasCancellationStarted: true,
            isLinkConnected: false,
            isBluetoothPoweredOn: true,
            peripheralState: .disconnected,
            retrievedPeripheralState: .disconnected,
            hasPendingATTWrite: false,
            hasAuthenticatedSession: false,
            originatedFromNeverConnectedAttempt: false,
            hasCancellationDeadlineElapsed: true
        ), "retired non-pending links never settle without a real disconnect callback")
        assert(!BLEConnectionPersistence.confirmsDisconnectedWithoutCallback(
            isRecovering: true,
            hasCancellationStarted: true,
            isLinkConnected: false,
            isBluetoothPoweredOn: true,
            peripheralState: .disconnected,
            retrievedPeripheralState: .disconnected,
            hasPendingATTWrite: false,
            hasAuthenticatedSession: false,
            originatedFromNeverConnectedAttempt: true,
            hasCancellationDeadlineElapsed: false
        ), "never-connected attempts do not settle before the cancellation deadline elapses")
        // F1a: during .cancelling before the cancellation deadline, non-deadline
        // callers must not settle eagerly even if peripheral.state is .disconnected,
        // so queued CoreBluetooth callbacks (such as bond loss) still reach this
        // generation instead of racing a successor connection.
        do {
            let (manager, driver, central, trusted, _) = fixture(.connecting)
            let known = KnownBikeComputerDevice(
                deviceID: "00112233445566778899aabbfa85159b",
                peripheralIdentifier: trusted.identifier,
                name: "Cancelling Bicino",
                lastConnectedAt: Date(),
                isLegacy: false
            )
            assert(manager.installOwnedDeviceForTesting(
                known, ownerKey: Data(repeating: 0x43, count: 32)
            ) != nil, "install owned device for F1a test")
            defer {
                manager.clearConnectionStateForTesting()
                manager.forgetLocally(device: known)
                manager.clearConnectionStateForTesting()
            }
            manager.clearConnectionStateForTesting()
            manager.installScanDriverForTesting(
                driver, knownDevices: [known],
                trustedPeripheralIdentifier: trusted.identifier,
                shouldAutoReconnect: true
            )
            manager.setConnectionTimeoutForTesting(0.02)
            manager.installRideRecoveryDeadlineForTesting(timeout: 5.0)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            manager.setApplicationActive(true)
            assert(waitForMainLoop(timeout: 1) {
                central.cancellations == [trusted.identifier]
            }, "foreground timeout enters .cancelling before deadline")
            trusted.state = .disconnected
            manager.setApplicationActive(true)
            manager.reconnectToLastDevice()
            manager.reconnect()
            powerOn(manager, driver, central)
            assertEqual(manager.rideTransportPhase, .recovering,
                        "non-deadline callers cannot settle .cancelling before the deadline")
            assert(manager.hasActiveTransportSession && !central.isScanning && central.connections.isEmpty,
                   "queued callback window stays fenced without scanning or reconnecting")
            let bondLoss = NSError(
                domain: BLEBondLossPolicy.coreBluetoothErrorDomain,
                code: BLEBondLossPolicy.peerRemovedPairingInformationCode
            )
            manager.centralManager(central, didFailToConnect: trusted, error: bondLoss)
            assertEqual(manager.rideTransportPhase, .idle,
                        "queued didFailToConnect settles the retiring generation")
            assertEqual(manager.bluetoothPairingLostDeviceID, known.deviceID,
                        "queued bond-loss error is preserved instead of dropped")
        }
        // F1b: restored .connected and .disconnecting links retired through
        // retireRestoredConnection must never settle without didDisconnectPeripheral,
        // even when peripheral.state flips to .disconnected and the deadline elapses.
        for restoredState in [CBPeripheralState.connected, .disconnecting] {
            let (manager, driver, central, trusted, _) = fixture(restoredState)
            manager.installRideRecoveryDeadlineForTesting(timeout: 0.02)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            trusted.state = .disconnected
            powerOn(manager, driver, central)
            manager.setApplicationActive(true)
            assertEqual(manager.rideTransportPhase, .recovering,
                        "retired restored link does not settle on readiness or foregrounding")
            assert(waitForMainLoop(timeout: 1) {
                manager.rideRecoveryMessage != nil
            }, "retired restored link enters blocked recovery when deadline elapses without callback")
            manager.setApplicationActive(true)
            manager.reconnectToLastDevice()
            manager.reconnect()
            manager.disconnect()
            assertEqual(manager.rideTransportPhase, .recovering,
                        "retired restored link never bypasses didDisconnectPeripheral")
            assert(manager.hasActiveTransportSession && central.connections.isEmpty && !central.isScanning,
                   "fenced restored link cannot start competing scans or connections")
            manager.centralManager(central, didDisconnectPeripheral: trusted, error: nil)
            assertEqual(manager.rideTransportPhase, .idle,
                        "real didDisconnectPeripheral settles the retired restored link")
            manager.clearConnectionStateForTesting()
        }
        // F1c: a late real didConnect arriving during .recovering revokes
        // never-connected settlement so the link stays fenced until didDisconnectPeripheral.
        do {
            let (manager, driver, central, trusted, _) = fixture(.connecting)
            manager.setConnectionTimeoutForTesting(0.02)
            manager.installRideRecoveryDeadlineForTesting(timeout: 0.05)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            manager.setApplicationActive(true)
            assert(waitForMainLoop(timeout: 1) {
                central.cancellations == [trusted.identifier]
            }, "timeout enters recovering before late didConnect")
            trusted.state = .connected
            manager.centralManager(central, didConnect: trusted)
            trusted.state = .disconnected
            assert(waitForMainLoop(timeout: 1) {
                manager.rideRecoveryMessage != nil
            }, "late didConnect during recovering blocks callback-free settlement at deadline")
            manager.setApplicationActive(true)
            manager.reconnectToLastDevice()
            manager.disconnect()
            assertEqual(manager.rideTransportPhase, .recovering,
                        "late didConnect keeps generation fenced until real disconnect")
            assert(central.connections.isEmpty && !central.isScanning,
                   "fenced late-connected link does not scan or reconnect")
            manager.centralManager(central, didDisconnectPeripheral: trusted, error: nil)
            assertEqual(manager.rideTransportPhase, .idle,
                        "real didDisconnectPeripheral settles the late-connected link")
            manager.clearConnectionStateForTesting()
        }
        // F2a: switching devices with connect(to:) while .connecting enters
        // bounded recovery, preserves the handoff across reconnect(), and
        // hands off to device B after silent cancellation at the deadline.
        do {
            let (manager, driver, central, trusted, extra) = fixture(.connecting)
            extra.state = .disconnected
            let deviceA = KnownBikeComputerDevice(
                deviceID: "00112233445566778899aabbfa85159c",
                peripheralIdentifier: trusted.identifier,
                name: "Bicino A",
                lastConnectedAt: Date(),
                isLegacy: false
            )
            let deviceB = KnownBikeComputerDevice(
                deviceID: "00112233445566778899aabbfa85159d",
                peripheralIdentifier: extra.identifier,
                name: "Bicino B",
                lastConnectedAt: Date(),
                isLegacy: false
            )
            assert(manager.installOwnedDeviceForTesting(
                deviceB, ownerKey: Data(repeating: 0x44, count: 32)
            ) != nil, "install device B for F2a test")
            assert(manager.installOwnedDeviceForTesting(
                deviceA, ownerKey: Data(repeating: 0x45, count: 32)
            ) != nil, "install device A for F2a test")
            defer {
                manager.clearConnectionStateForTesting()
                manager.forgetLocally(device: deviceA)
                manager.forgetLocally(device: deviceB)
                manager.clearConnectionStateForTesting()
            }
            manager.clearConnectionStateForTesting()
            manager.installScanDriverForTesting(
                driver, knownDevices: [deviceA, deviceB],
                trustedPeripheralIdentifier: trusted.identifier,
                shouldAutoReconnect: true
            )
            manager.installRideRecoveryDeadlineForTesting(timeout: 0.04)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            manager.setApplicationActive(true)
            manager.connect(to: deviceB)
            assertEqual(manager.rideTransportPhase, .recovering,
                        "connect(to:) on a connecting peripheral enters bounded recovery")
            assertEqual(central.cancellations, [trusted.identifier],
                        "connect(to:) cancels the pending peripheral")
            trusted.state = .disconnected
            manager.reconnect()
            assertEqual(manager.rideTransportPhase, .recovering,
                        "manual reconnect before deadline does not settle early")
            assert(waitForMainLoop(timeout: 1) {
                manager.rideTransportPhase == .idle && central.isScanning
            }, "device switch settles on silent cancellation deadline and starts scanning")
            assertEqual(manager.currentScanPurpose, .trustedReconnect(extra.identifier),
                        "device switch hands off to device B without reverting to device A")
            assert(central.connections.isEmpty,
                   "foreground device switch waits for a fresh advertisement from device B")
        }
        // F2b: forgetLocally(device:) on a .connecting peripheral enters
        // bounded recovery and settles cleanly on silent cancellation.
        do {
            let (manager, driver, central, trusted, _) = fixture(.connecting)
            let known = KnownBikeComputerDevice(
                deviceID: "00112233445566778899aabbfa85159e",
                peripheralIdentifier: trusted.identifier,
                name: "Forgotten Bicino",
                lastConnectedAt: Date(),
                isLegacy: false
            )
            assert(manager.installOwnedDeviceForTesting(
                known, ownerKey: Data(repeating: 0x46, count: 32)
            ) != nil, "install owned device for F2b test")
            defer {
                manager.clearConnectionStateForTesting()
                manager.forgetLocally(device: known)
                manager.clearConnectionStateForTesting()
            }
            manager.clearConnectionStateForTesting()
            manager.installScanDriverForTesting(
                driver, knownDevices: [known],
                trustedPeripheralIdentifier: trusted.identifier,
                shouldAutoReconnect: true
            )
            manager.installRideRecoveryDeadlineForTesting(timeout: 0.02)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            manager.forgetLocally(device: known)
            assertEqual(manager.rideTransportPhase, .recovering,
                        "forgetLocally on a connecting peripheral enters bounded recovery")
            assertEqual(central.cancellations, [trusted.identifier],
                        "forgetLocally cancels the pending peripheral")
            trusted.state = .disconnected
            assert(waitForMainLoop(timeout: 1) {
                manager.rideTransportPhase == .idle
            }, "forgetLocally settles cleanly on silent cancellation deadline")
            assert(!manager.hasActiveTransportSession && manager.rideRecoveryMessage == nil &&
                   !central.isScanning && central.connections.isEmpty,
                   "settled local forget leaves no active session, scan, or reconnect")
        }
        // F2c: pair(with:name:) handoff and cancelPairing() while .connecting
        // enter bounded recovery and settle cleanly on silent cancellation.
        do {
            let (manager, driver, central, trusted, extra) = fixture(.connecting)
            extra.state = .disconnected
            manager.installRideRecoveryDeadlineForTesting(timeout: 0.02)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            manager.setApplicationActive(true)
            let candidate = DiscoveredBikeComputerDevice(
                peripheralIdentifier: extra.identifier,
                advertisedName: "New Bicino",
                shortIdentifier: "5678",
                identitySuffix: nil,
                isClaimed: false,
                rssi: -50,
                lastSeenAt: Date()
            )
            manager.pair(with: candidate, name: "New Bicino")
            assertEqual(manager.rideTransportPhase, .recovering,
                        "pairing handoff from a connecting peripheral enters bounded recovery")
            assertEqual(central.cancellations, [trusted.identifier],
                        "pairing handoff cancels the pending peripheral")
            trusted.state = .disconnected
            assert(waitForMainLoop(timeout: 1) {
                central.connections == [extra.identifier]
            }, "pairing handoff connects to the candidate after silent cancellation deadline")
            extra.state = .connecting
            manager.cancelPairing()
            assertEqual(manager.rideTransportPhase, .recovering,
                        "cancelPairing on a connecting candidate enters bounded recovery")
            assertEqual(central.cancellations, [trusted.identifier, extra.identifier],
                        "cancelPairing cancels the pending candidate")
            extra.state = .disconnected
            assert(waitForMainLoop(timeout: 1) {
                manager.rideTransportPhase == .idle
            }, "cancelPairing settles cleanly on silent cancellation deadline")
            assert(!manager.hasActiveTransportSession && manager.rideRecoveryMessage == nil,
                   "settled cancelPairing leaves no wedged transport session")
            manager.clearConnectionStateForTesting()
        }
        // F2d: explicit disconnect() during .cancellationTimedOut reconciles a
        // confirmed-disconnected never-connected attempt immediately without reconnecting.
        do {
            let (manager, driver, central, trusted, _) = fixture(.connecting)
            manager.setConnectionTimeoutForTesting(0.02)
            manager.installRideRecoveryDeadlineForTesting(timeout: 0.02)
            restore(manager, central, [trusted])
            powerOn(manager, driver, central)
            manager.setApplicationActive(true)
            assert(waitForMainLoop(timeout: 1) {
                manager.rideRecoveryMessage != nil
            }, "still-connecting peripheral reaches .cancellationTimedOut")
            trusted.state = .disconnected
            manager.disconnect()
            assertEqual(manager.rideTransportPhase, .idle,
                        "explicit disconnect settles confirmed-disconnected .cancellationTimedOut immediately")
            assert(!manager.hasActiveTransportSession && manager.rideRecoveryMessage == nil &&
                   !central.isScanning && central.connections.isEmpty,
                   "explicit disconnect clears recovery banner without scanning or reconnecting")
            assertEqual(central.cancellations, [trusted.identifier],
                        "reconciled explicit disconnect does not re-cancel an already-disconnected peripheral")
            manager.clearConnectionStateForTesting()
        }
    }

    // A Bicino ends the link itself once it has deregistered, and its receipt
    // can be lost with that link. The outcome is then on the device, which
    // repeats the receipt in every later INFO answer: the adapter reconnects
    // and reads it instead of reporting a failed deregistration.
    static let deregistrationFixtureDeviceIDPrefix = "00112233445566778899aabb"

    // The host registry keeps saved devices in the test binary's defaults, so
    // a run that failed part-way would hand its Bicinos to the next run.
    static func removeDeregistrationFixtureDevices() {
        let manager = BLEManager()
        for device in manager.knownDevices
        where device.deviceID.hasPrefix(deregistrationFixtureDeviceIDPrefix) {
            manager.forgetLocally(device: device)
        }
        assert(!manager.knownDevices.contains {
            $0.deviceID.hasPrefix(deregistrationFixtureDeviceIDPrefix)
        }, "no deregistration fixture is left in the host registry")
    }

    static func testDeregistrationOutcomeAfterLinkLoss() {
        removeDeregistrationFixtureDevices()
        let ownerKey = Data(repeating: 0x5C, count: DeviceOwnershipProtocol.ownerKeyLength)
        struct Fixture {
            let manager: BLEManager
            let central: CBCentralManager
            let peripheral: CBPeripheral
            let device: KnownBikeComputerDevice
            let ownerID: Data
        }
        func advertise(_ fixture: Fixture) {
            assert(waitForMainLoop(timeout: 2) { fixture.central.isScanning },
                   "the saved Bicino is searched for while it is not connected")
            fixture.manager.centralManager(
                fixture.central, didDiscover: fixture.peripheral,
                advertisementData: [:], rssi: -50)
        }
        func connect(_ fixture: Fixture) {
            fixture.peripheral.state = .connected
            fixture.manager.centralManager(fixture.central, didConnect: fixture.peripheral)
        }
        // A saved Bicino on the link that owner authentication would adopt.
        func ownedFixture(deviceIDSuffix: String) -> Fixture {
            let manager = BLEManager()
            let driver = BLEScanDriverForTesting()
            let central = CBCentralManager(delegate: manager, queue: nil, options: nil)
            let peripheral = CBPeripheral()
            peripheral.central = central
            central.knownPeripherals = [peripheral]
            manager.installScanDriverForTesting(
                driver, trustedPeripheralIdentifier: peripheral.identifier,
                shouldAutoReconnect: true)
            manager.installCentralManagerForTesting(central)
            central.state = .poweredOn
            manager.centralManagerDidUpdateState(central)
            let device = KnownBikeComputerDevice(
                deviceID: deregistrationFixtureDeviceIDPrefix + deviceIDSuffix,
                peripheralIdentifier: peripheral.identifier,
                name: "Test Bicino",
                lastConnectedAt: Date(),
                isLegacy: false
            )
            var fixture = Fixture(manager: manager, central: central,
                                  peripheral: peripheral, device: device,
                                  ownerID: Data())
            advertise(fixture)
            connect(fixture)
            guard let ownerID = manager.installOwnedDeviceForTesting(
                device, ownerKey: ownerKey
            ) else {
                fatalError("the host registry stores an owner credential")
            }
            fixture = Fixture(manager: manager, central: central,
                              peripheral: peripheral, device: device,
                              ownerID: ownerID)
            assert(manager.knownDevices.contains(device), "the Bicino is saved")
            return fixture
        }
        func deregisteringFixture(deviceIDSuffix: String) -> Fixture {
            let fixture = ownedFixture(deviceIDSuffix: deviceIDSuffix)
            fixture.manager.deregister(device: fixture.device)
            assertEqual(fixture.manager.deviceOperationDeviceID, fixture.device.deviceID,
                        "the deregistration waits for the Bicino's answer")
            return fixture
        }
        func loseLink(_ fixture: Fixture) {
            fixture.peripheral.state = .disconnected
            fixture.manager.centralManager(
                fixture.central, didDisconnectPeripheral: fixture.peripheral, error: nil)
        }
        func assertConfirming(_ fixture: Fixture) {
            let manager = fixture.manager
            assert(manager.pairingError == nil,
                   "a link that ends during a deregistration is not reported as a failure")
            assertEqual(manager.pairingStatusMessage,
                        BLEDeregistrationConfirmationPolicy.statusMessage,
                        "the app says that it is confirming the deregistration")
            assertEqual(manager.deviceFeedbackDeviceID, fixture.device.deviceID,
                        "the wait is shown on the Bicino that was being deregistered")
            assert(manager.deviceOperationDeviceID == nil,
                   "the pending operation no longer blocks the reconnect")
            assert(manager.knownDevices.contains(fixture.device),
                   "the credential stays until the receipt is verified")
        }
        // The identity exchange of a new connection, answered by `info`.
        @discardableResult
        func answerIdentity(_ fixture: Fixture, with info: String) -> CBCharacteristic {
            let navigation = CBCharacteristic(
                DeviceBLEProtocol.navigationCharacteristicUUIDString,
                properties: [.write, .notify])
            let auth = CBCharacteristic(
                DeviceBLEProtocol.authCharacteristicUUIDString,
                properties: [.write, .notify])
            let service = CBService(
                DeviceBLEProtocol.serviceUUIDString,
                characteristics: [navigation, auth])
            fixture.peripheral.services = [service]
            let manager = fixture.manager
            manager.peripheral(fixture.peripheral, didDiscoverServices: nil)
            manager.peripheral(fixture.peripheral, didDiscoverCharacteristicsFor: service, error: nil)
            manager.peripheral(fixture.peripheral, didUpdateNotificationStateFor: auth, error: nil)
            assertEqual(fixture.peripheral.writes.last.map { String(decoding: $0.data, as: UTF8.self) },
                        "INFO", "the new connection asks the Bicino for its identity")
            answer(fixture, on: auth, with: info)
            return auth
        }
        // The Bicino acknowledges the last ownership write and answers it.
        func answer(_ fixture: Fixture, on auth: CBCharacteristic, with message: String) {
            fixture.manager.peripheral(fixture.peripheral, didWriteValueFor: auth, error: nil)
            auth.value = Data(message.utf8)
            fixture.manager.peripheral(fixture.peripheral, didUpdateValueFor: auth, error: nil)
        }
        func lastAuthWrite(_ fixture: Fixture) -> [String] {
            let text = fixture.peripheral.writes.last.map {
                String(decoding: $0.data, as: UTF8.self)
            } ?? ""
            return text.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        }
        func receiptInfo(_ fixture: Fixture, key: Data) -> String {
            let nonce = Data(repeating: 0xA7, count: 16).ownershipHex
            let proof = DeviceOwnerAuthenticator.proof(
                key: key,
                message: DeviceOwnerAuthenticator.revocationMessage(
                    deviceID: fixture.device.deviceID,
                    ownerID: fixture.ownerID,
                    nonce: nonce
                )
            )
            // What an unregistered Bicino that holds a receipt answers to INFO.
            return "DEVICE|2|\(fixture.device.deviceID)|0||\(nonce)|\(proof)"
        }

        // The reported case: the Bicino deregistered and ended the link, and
        // the receipt did not arrive first.
        do {
            let fixture = deregisteringFixture(deviceIDSuffix: "fa85158d")
            let manager = fixture.manager
            loseLink(fixture)
            assertConfirming(fixture)
            let connectionsBefore = fixture.central.connections.count
            advertise(fixture)
            assertEqual(fixture.central.connections.count, connectionsBefore + 1,
                        "the app reconnects by itself to read the outcome")
            connect(fixture)
            assertConfirming(fixture)
            let cancellationsBefore = fixture.central.cancellations.count
            answerIdentity(fixture, with: receiptInfo(fixture, key: ownerKey))
            assert(!manager.knownDevices.contains { $0.deviceID == fixture.device.deviceID },
                   "the verified receipt removes the saved Bicino")
            assert(manager.pairingError == nil,
                   "a deregistration confirmed after a reconnect ends without an error")
            assertEqual(manager.pairingStatusMessage, "Bicino deregistered.",
                        "the confirmed deregistration is reported as done")
            assertEqual(fixture.central.cancellations.count, cancellationsBefore + 1,
                        "the app leaves the unregistered Bicino")
            fixture.peripheral.state = .disconnected
            manager.centralManager(
                fixture.central, didDisconnectPeripheral: fixture.peripheral, error: nil)
            assert(manager.pairingError == nil && manager.pairingStatusMessage == "Bicino deregistered.",
                   "the link that ends afterwards changes nothing")
            manager.clearConnectionStateForTesting()
        }

        // A receipt that this iPhone's credential did not sign proves nothing.
        do {
            let fixture = deregisteringFixture(deviceIDSuffix: "fa85158e")
            let manager = fixture.manager
            loseLink(fixture)
            advertise(fixture)
            connect(fixture)
            let forgedKey = Data(repeating: 0x11, count: DeviceOwnershipProtocol.ownerKeyLength)
            answerIdentity(fixture, with: receiptInfo(fixture, key: forgedKey))
            assert(manager.knownDevices.contains(fixture.device),
                   "a receipt signed with another key does not remove the saved Bicino")
            assert(manager.pairingStatusMessage != "Bicino deregistered.",
                   "an unverified receipt is not reported as a deregistration")
            manager.forgetLocally(device: fixture.device)
            manager.clearConnectionStateForTesting()
        }

        // The Bicino is not reached again in time: the outcome stays unknown
        // and the app says so, as it used to at once.
        do {
            let fixture = deregisteringFixture(deviceIDSuffix: "fa85158f")
            let manager = fixture.manager
            manager.setDeregistrationConfirmationTimeoutForTesting(0.05)
            loseLink(fixture)
            assertConfirming(fixture)
            assert(waitForMainLoop(timeout: 2) { manager.pairingError != nil },
                   "the wait for the Bicino is bounded")
            assertEqual(manager.pairingError,
                        BLEDeregistrationConfirmationPolicy.unconfirmedMessage,
                        "an outcome that could not be read is reported as unconfirmed")
            assert(manager.pairingStatusMessage == nil, "the wait is over")
            assert(manager.knownDevices.contains(fixture.device),
                   "an unconfirmed deregistration keeps the saved Bicino")
            manager.forgetLocally(device: fixture.device)
            manager.clearConnectionStateForTesting()
        }

        do {
            let fixture = ownedFixture(deviceIDSuffix: "fa851590")
            let manager = fixture.manager
            let deviceID = fixture.device.deviceID
            loseLink(fixture)
            advertise(fixture)
            connect(fixture)
            let name = Data("Test Bicino".utf8).ownershipHex
            let auth = answerIdentity(fixture, with: "DEVICE|2|\(deviceID)|1|\(name)")
            // A delayed INFO retry answers while the first OWNER write is
            // still in flight. The first valid challenge must remain usable.
            manager.peripheral(fixture.peripheral, didUpdateValueFor: auth, error: nil)
            let owner = lastAuthWrite(fixture)
            assert(owner.count == 3 && owner[0] == "OWNER",
                   "a registered Bicino is asked for its owner proof")
            let clientNonce = owner[2]
            let serverNonce = Data(repeating: 0x3D, count: 16).ownershipHex
            let serverProof = DeviceOwnerAuthenticator.proof(
                key: ownerKey,
                message: DeviceOwnerAuthenticator.serverMessage(
                    deviceID: deviceID, ownerID: fixture.ownerID,
                    clientNonce: clientNonce, serverNonce: serverNonce))
            answer(fixture, on: auth,
                   with: "SERVER2|\(deviceID)|\(clientNonce)|\(serverNonce)|\(serverProof)")
            assertEqual(lastAuthWrite(fixture).first, "PROOF",
                        "the iPhone proves its credential to the Bicino")
            answer(fixture, on: auth,
                   with: "OK2|\(deviceID)|\(clientNonce)|\(serverNonce)")
            assert(manager.isNavigationReady && manager.pairingError == nil,
                   "a duplicate identity response cannot invalidate the first exchange")
            assertEqual(fixture.central.cancellations.count, 0,
                        "a confirmed owner link stays connected")
            manager.clearConnectionStateForTesting()
            removeDeregistrationFixtureDevices()
        }

        // The UNPAIR never reached the Bicino: its owner credential still
        // authenticates after the reconnect, so nothing was deregistered.
        do {
            let fixture = deregisteringFixture(deviceIDSuffix: "fa851590")
            let manager = fixture.manager
            let deviceID = fixture.device.deviceID
            loseLink(fixture)
            advertise(fixture)
            connect(fixture)
            let name = Data("Test Bicino".utf8).ownershipHex
            let auth = answerIdentity(fixture, with: "DEVICE|2|\(deviceID)|1|\(name)")
            let owner = lastAuthWrite(fixture)
            assert(owner.count == 3 && owner[0] == "OWNER",
                   "a registered Bicino is asked for its owner proof")
            let clientNonce = owner[2]
            let serverNonce = Data(repeating: 0x3D, count: 16).ownershipHex
            let serverProof = DeviceOwnerAuthenticator.proof(
                key: ownerKey,
                message: DeviceOwnerAuthenticator.serverMessage(
                    deviceID: deviceID, ownerID: fixture.ownerID,
                    clientNonce: clientNonce, serverNonce: serverNonce))
            answer(fixture, on: auth,
                   with: "SERVER2|\(deviceID)|\(clientNonce)|\(serverNonce)|\(serverProof)")
            assertEqual(lastAuthWrite(fixture).first, "PROOF",
                        "the iPhone proves its credential to the Bicino")
            answer(fixture, on: auth,
                   with: "OK2|\(deviceID)|\(clientNonce)|\(serverNonce)")
            assertEqual(manager.pairingError,
                        BLEDeregistrationConfirmationPolicy.stillRegisteredMessage,
                        "a Bicino that still accepts the credential is reported as registered")
            assert(manager.pairingStatusMessage == nil, "the wait is over")
            assert(manager.knownDevices.contains { $0.deviceID == deviceID },
                   "a Bicino that is still registered stays saved")
            manager.setDeregistrationConfirmationTimeoutForTesting(0.05)
            assert(!waitForMainLoop(timeout: 0.3) {
                manager.pairingError != BLEDeregistrationConfirmationPolicy.stillRegisteredMessage
            }, "the settled outcome is not replaced by the timeout")
            manager.clearConnectionStateForTesting()
            removeDeregistrationFixtureDevices()
        }

        // The same wait starts when the app itself drops the link state.
        do {
            let fixture = deregisteringFixture(deviceIDSuffix: "fa851591")
            fixture.manager.clearConnectionStateForTesting()
            assertConfirming(fixture)
            fixture.manager.forgetLocally(device: fixture.device)
            fixture.manager.clearConnectionStateForTesting()
        }

        // A rename that loses its link is unchanged: it is reported, and the
        // name is reconciled from the authenticated answer after reconnecting.
        do {
            let fixture = ownedFixture(deviceIDSuffix: "fa851592")
            let manager = fixture.manager
            manager.rename(device: fixture.device, to: "Commuter")
            assertEqual(manager.deviceOperationDeviceID, fixture.device.deviceID,
                        "the rename waits for the Bicino's answer")
            loseLink(fixture)
            assertEqual(manager.pairingError,
                        BLEDeregistrationConfirmationPolicy.unconfirmedMessage,
                        "a rename whose answer is lost is still reported")
            assert(manager.pairingStatusMessage == nil && manager.deviceOperationDeviceID == nil,
                   "the lost rename no longer blocks the Bicino")
            manager.forgetLocally(device: fixture.device)
            manager.clearConnectionStateForTesting()
        }

        assertEqual(
            BLEDeviceOperationLinkLossPolicy.outcome(
                pendingRenameDeviceID: nil, pendingDeregistrationDeviceID: nil),
            .none, "a link that ends with nothing pending needs no follow-up")
        assertEqual(
            BLEDeviceOperationLinkLossPolicy.outcome(
                pendingRenameDeviceID: "a", pendingDeregistrationDeviceID: nil),
            .reportUnconfirmed, "a lost rename answer is reported")
        assertEqual(
            BLEDeviceOperationLinkLossPolicy.outcome(
                pendingRenameDeviceID: nil, pendingDeregistrationDeviceID: "b"),
            .confirmDeregistration(deviceID: "b"),
            "a lost deregistration answer is read from the Bicino")
        assertEqual(BLEDeregistrationConfirmationPolicy.resolution(completedPairing: false),
                    .stillRegistered,
                    "an owner credential that still authenticates means nothing was deregistered")
        assertEqual(BLEDeregistrationConfirmationPolicy.resolution(completedPairing: true),
                    .deregistered, "a fresh pairing follows a completed deregistration")
        assert(BLEDeregistrationConfirmationPolicy.errorMessage(for: .deregistered) == nil,
               "a confirmed deregistration is not an error")
        assertEqual(BLEDeregistrationConfirmationPolicy.errorMessage(for: .stillRegistered),
                    BLEDeregistrationConfirmationPolicy.stillRegisteredMessage,
                    "a deregistration that never applied is named as such")
        assert(!BLEDeregistrationConfirmationPolicy.statusMessage.contains("deregistered"),
               "Settings shows a spinner beside every message except the completed one")
        removeDeregistrationFixtureDevices()
    }
}
#endif
