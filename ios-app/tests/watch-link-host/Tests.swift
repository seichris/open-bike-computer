import Foundation
import CoreBluetooth

@MainActor
@main
enum Tests {
    static var failures = 0
    static var assertions = 0
    static var cases = 0
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) {
        assertions += 1
        if !value() { failures += 1; print("  FAIL: \(message)"); fflush(stdout) }
    }
    static func run(_ name: String, _ body: () async -> Void) async {
        cases += 1
        let before = failures
        await body()
        print("\(failures == before ? "PASS" : "FAIL") \(name)"); fflush(stdout)
    }
    @MainActor final class Fixture {
        let clock = ManualClock()
        let link: WatchDeviceLink
        let peer: CBPeripheral
        let id = UUID()
        var calls: [(WatchDirectRidePreparationOperationV1, UUID)] = []
        var submittedAttempts: [UUID] = []
        var disposition: WatchDirectRidePreparationSubmissionDispositionV1 = .submitted
        let defaults: UserDefaults
        let suite: String
        init(appACK: Bool = true) {
            suite = "WatchLinkHost-\(UUID())"
            defaults = UserDefaults(suiteName: suite)!
            #if FIXED_LIFECYCLE
            let clock = clock
            link = WatchDeviceLink(credentialStore: WatchControllerCredentialStore(), defaults: defaults, sleep: { try await clock.sleep($0) })
            #else
            link = WatchDeviceLink(credentialStore: WatchControllerCredentialStore(), defaults: defaults)
            #endif
            peer = link.testStartReady(preparationID: id, appACK: appACK)
            link.onDirectRidePreparationChange = { [weak self] op, _, id, requestID in
                guard let self else { return .transportUnavailable }
                self.calls.append((op, id))
                if op == .prepare { self.submittedAttempts.append(requestID) }
                return self.disposition
            }
        }
        func close() { link.testDispose(); clock.cancelAll(); defaults.removePersistentDomain(forName: suite) }
        var releases: [UUID] { calls.filter { $0.0 == .release }.map(\.1) }
        var prepares: [UUID] { calls.filter { $0.0 == .prepare }.map(\.1) }
        func stop() { link.setDemand(navigation: false, workout: false) }
    }
    static func settle() async { for _ in 0..<100 { await Task.yield() } }
    static func snapshot(_ marker: UInt8) -> NavigationSnapshotV1 {
        var result = NavigationSnapshotV1(); result.routeWindow = Data([marker]); result.instruction = "new-\(marker)"; return result
    }
    static var location: NavigationLocationSampleV1 { .init(coordinate: .init(latitude: 1, longitude: 2), horizontalAccuracyMeters: 3, courseDegrees: 4, speedMetersPerSecond: 5, altitudeMeters: 6, timestamp: Date(timeIntervalSince1970: 0)) }
    static let device = "00112233445566778899aabbccddeeff"
    static func prepare(_ id: UUID) -> WatchDirectRidePreparationRequestV1 {
        try! .init(preparationID: id, operation: .prepare, deviceID: device)
    }
    #if FIXED_LIFECYCLE
    static func handback(_ id: UUID) -> WatchDirectRideReconciliationRequestV1 {
        try! .init(preparationID: id, deviceID: device, purpose: .phoneNavigation)
    }
    /// Delivers the phone's navigation handback to a ready ride and lets its
    /// graceful stop finish by lease acknowledgement and disconnect.
    static func handBack(_ f: Fixture) {
        f.link.requestPhonePreparationReconciliation(handback(f.id))
        f.link.testAuth("LEASE_RELEASED", on: f.peer)
        f.link.testDrop(f.peer)
    }
    #endif
    static func motion(_ sequence: UInt32, epoch: UInt16 = 1, token: UInt16 = 1) -> Data {
        // Valid kind-4 wire fixture; age and phase flags are not sample identity.
        var frame = Data([4, 15, UInt8(truncatingIfNeeded: token), UInt8(token >> 8)])
        frame.appendUInt32LE(sequence)
        frame.append(contentsOf: [100, 0, 50, 0, 0, 0,
                                  UInt8(truncatingIfNeeded: epoch), UInt8(epoch >> 8)])
        return frame
    }
    static func motionWrites(_ peer: CBPeripheral) -> [Data] {
        peer.writes.filter {
            $0.characteristic.uuid.uuidString == WatchDirectBLEProtocolV1.workoutUUID &&
                $0.data.count == 16 && $0.data.first == 4
        }.map(\.data)
    }
    static func main() async {
        await run("a retained clear rejects a stale phone until selection reconciliation") {
            let f = Fixture(); defer { f.close() }
            @MainActor func deliver(_ revision: Int, _ id: String?) {
                let selection = WatchSelectedBikeComputerV1(revision: revision, deviceID: id)
                f.link.receiveApplicationContext([
                    WatchSelectedBikeComputerV1.applicationContextKey: try! JSONEncoder().encode(selection)
                ])
            }
            deliver(23, nil)
            deliver(11, device)
            f.link.setWorkoutDemand(true)
            expect(f.link.state == .notEnrolled && f.prepares.isEmpty,
                   "a retained clear blocks even a single stored credential")
            expect(f.link.selectedBikeComputerEnvelope?.revision == 23,
                   "receipt reports the retained clear, never the stale incoming revision")
            deliver(24, device)
            expect(f.prepares.count == 1 && f.link.testDemand.workoutActive,
                   "new selection resumes the original demand")
            deliver(23, nil)
            deliver(24, device)
            expect(f.prepares.count == 1 && f.link.selectedBikeComputerEnvelope?.deviceID == device,
                   "reordered and duplicate contexts cannot restart or undo the repair")
        }
        await run("a corrected same-bike selection restores navigation after a conflict") {
            let f = Fixture(); defer { f.close() }
            let key = WatchSelectedBikeComputerV1.applicationContextKey
            let conflict = WatchSelectedBikeComputerV1(revision: 1, deviceID: String(repeating: "0", count: 32))
            f.link.receiveApplicationContext([key: try! JSONEncoder().encode(conflict)])
            expect(f.releases == [f.id], "conflicting selection releases the direct writer")
            f.link.setNavigationDemand(true)
            expect(f.prepares.isEmpty, "repeated demand cannot bypass a conflict")
            let repaired = WatchSelectedBikeComputerV1(revision: 3, deviceID: device)
            f.link.receiveApplicationContext([key: try! JSONEncoder().encode(repaired)])
            expect(f.prepares.count == 1 && f.link.testDemand.navigationActive,
                   "same-device repair resumes navigation without a workout update")
        }
        await run("an explicit clear stops discovery of the legacy device") {
            let f = Fixture(); defer { f.close() }
            let link = WatchDeviceLink(credentialStore: WatchControllerCredentialStore(),
                                       defaults: f.defaults, sleep: { try await f.clock.sleep($0) })
            defer { link.testDispose() }
            link.setWorkoutDemand(true)
            expect(link.testCentral.isScanning, "legacy single credential can start a scan")
            let cleared = WatchSelectedBikeComputerV1(revision: 1, deviceID: nil)
            link.receiveApplicationContext([
                WatchSelectedBikeComputerV1.applicationContextKey: try! JSONEncoder().encode(cleared)
            ])
            expect(!link.testCentral.isScanning && link.state == .notEnrolled,
                   "clearing the selection also retires the active scan")
        }
        await run("a first explicit clear revokes the single-credential fallback") {
            let f = Fixture(); defer { f.close() }
            f.link.testUseLegacySelection()
            let cleared = WatchSelectedBikeComputerV1(revision: 1, deviceID: nil)
            f.link.receiveApplicationContext([
                WatchSelectedBikeComputerV1.applicationContextKey: try! JSONEncoder().encode(cleared)
            ])
            expect(f.link.testCentral.cancellations.contains(f.peer.identifier),
                   "an explicit clear disconnects the legacy writer")
            expect(f.releases == [f.id] && f.link.state == .notEnrolled && f.prepares.isEmpty,
                   "no implicit fallback survives an explicit clear")
        }
        await run("ineligible Watch never prepares and releases terminal demand locally") {
            for wrongDevice in [false, true] {
                let f = Fixture(); defer { f.close() }
                f.link.testStore.values = wrongDevice ? [.init(deviceID: String(repeating: "0", count: 32))] : []
                f.link.controllerCredentialsDidChange()
                expect(f.releases == [f.id] && f.link.testIntent == nil, "release exact revoked preparation")
                f.link.setWorkoutDemand(true)
                f.link.endWorkoutDemandAfterSending(.init(identity: .init(state: .ended)))
                f.link.endNavigationDemandAfterClearing()
                expect(!f.link.testDemand.requiresConnection && f.prepares.isEmpty, "no terminal-only handoff")
                f.link.setWorkoutDemand(true)
                expect(f.link.state == .notEnrolled && f.prepares.isEmpty, "no preparation without selected credential")
                f.link.testStore.values = [.init()]
                f.link.controllerCredentialsDidChange()
                expect(f.prepares.count == 1 && f.link.testDemand.workoutActive, "promotion resumes live demand")
            }
        }
        await run("ineligible Watch retries the exact durable release after demand ends") {
            let f = Fixture(); defer { f.close() }
            f.disposition = .transportUnavailable
            f.link.testStore.values = []
            f.link.controllerCredentialsDidChange()
            f.link.endNavigationDemandAfterClearing()
            expect(f.link.testIntent?.operation == .release, "release survives WC failure")
            f.disposition = .submitted
            await settle(); f.clock.advance(by: .seconds(2)); await settle()
            expect(f.link.testIntent == nil && Set(f.releases) == [f.id], "idle retry releases only the original bike")
        }
        await run("a late result cannot change a newer preparation attempt") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            handBack(f)
            let id = f.prepares[0]
            let first = f.link.testRequest(id)
            await settle(); f.clock.advance(by: .seconds(5)); await settle()
            f.clock.advance(by: .seconds(1)); await settle()
            let second = f.link.testRequest(id)
            expect(first.requestID != second.requestID && f.prepares == [id,id] &&
                   f.submittedAttempts == [first.requestID, second.requestID], "fresh request for same preparation")
            f.link.directRidePreparationDidRespond(request: first, response: .init(requestID: first.requestID, accepted: true))
            expect(!f.link.testPreparationAccepted, "expired acceptance ignored")
            f.link.directRidePreparationDidRespond(request: second, response: .init(requestID: second.requestID, accepted: true))
            let cancellations = f.link.testCentral.cancellations
            for stale in [first, second] {
                f.link.directRidePreparationDidRespond(request: stale, response: .init(
                    requestID: stale.requestID, accepted: false, errorCode: "phone_navigation_active"))
                f.link.directRidePreparationSubmissionDidFail(request: stale)
            }
            expect(f.link.testPreparationAccepted && f.link.testCentral.cancellations == cancellations,
                   "stale busy, failure and duplicates cannot cancel accepted link")
        }
        await run("Watch restoration waits for power and fences retained sessions") {
            for state: CBPeripheralState in [.connected, .disconnecting, .connecting, .disconnected] {
                let f = Fixture(); defer { f.close() }
                f.link.testRadio(.poweredOff)
                let central = f.link.testCentral
                central.state = .unknown
                let other = CBPeripheral()
                other.state = .connected
                f.peer.state = state
                f.link.centralManager(central, willRestoreState: [
                    CBCentralManagerRestoredStatePeripheralsKey: [other, f.peer]])
                expect(central.connections.isEmpty && central.cancellations.isEmpty, "wait for radio")
                f.link.testRadio(.poweredOn)
                expect(central.cancellations.contains(other.identifier), "cancel extra restored peripheral")
                expect(central.connections.isEmpty, "no duplicate or cached connect")
                if state == .connecting {
                    f.link.centralManager(central, didConnect: f.peer)
                    expect(f.peer.serviceDiscoveries == 1, "adopt pending attempt")
                } else {
                    if state != .disconnected {
                        expect(central.cancellations.contains(f.peer.identifier) == (state == .connected),
                               "cancel retained link once")
                        f.link.centralManager(central, didConnect: f.peer)
                        expect(f.peer.serviceDiscoveries == 0 && central.scans == 0, "ignore late connect")
                        f.link.testDrop(f.peer)
                        await settle(); f.clock.advance(by: .seconds(1)); await settle()
                    }
                    expect(central.isScanning && central.connections.isEmpty, "fresh advertisement required")
                }
            }
        }
        await run("an early restored connection waits for radio readiness before retirement") {
            let f = Fixture(); defer { f.close() }
            f.link.testRadio(.poweredOff)
            let central = f.link.testCentral
            central.state = .unknown
            f.peer.state = .connecting
            f.link.centralManager(central, willRestoreState: [CBCentralManagerRestoredStatePeripheralsKey: [f.peer]])
            f.peer.state = .connected
            f.link.centralManager(central, didConnect: f.peer)
            expect(central.cancellations.isEmpty && f.peer.serviceDiscoveries == 0, "no premature operation")
            f.link.testRadio(.poweredOn)
            expect(central.cancellations == [f.peer.identifier] && f.peer.serviceDiscoveries == 0,
                   "retire exactly once on radio readiness")
        }
        await run("cached connection failure falls back to discovery after a real boundary") {
            for timedOut in [false, true] {
                let f = Fixture(); defer { f.close() }
                f.link.testDrop(f.peer)
                let central = f.link.testCentral
                await settle(); f.clock.advance(by: .seconds(1)); await settle()
                if timedOut {
                    f.clock.advance(by: .seconds(20)); await settle()
                    expect(central.cancellations.count == 1 && central.scans == 0, "wait for cancellation")
                }
                f.link.centralManager(central, didFailToConnect: f.peer, error: nil)
                await settle(); f.clock.advance(by: .seconds(2)); await settle()
                expect(central.isScanning && central.connections == [f.peer.identifier], "scan after stale cache")
                let fresh = CBPeripheral()
                for suffix: UInt8 in [0, 255] {
                    f.link.centralManager(central, didDiscover: fresh,
                        advertisementData: [CBAdvertisementDataManufacturerDataKey:
                            Data([255,255,2,0,0xcc,0xdd,0xee,suffix])], rssi: 0)
                    expect(central.connections.contains(fresh.identifier) == (suffix == 255), "match selected suffix only")
                }
                let map = f.defaults.dictionary(forKey: "watchDeviceLink.peripheralByDeviceID.v1")
                expect(map?[device] as? String == f.peer.identifier.uuidString, "never trust a new ID before proof")
            }
        }
        await run("motion heartbeats submit each sample once and reject regressions") {
            let f = Fixture(); defer { f.close() }
            for _ in 0..<20 {
                f.link.testEnqueueMotion(motion(10))
                f.link.testDrainATT(on: f.peer)
            }
            var sameSample = motion(10)
            sameSample[1] |= 16
            sameSample[12] = 100
            for frame in [sameSample, motion(9), motion(11), motion(1, epoch: 2),
                          motion(12), motion(1, epoch: 2, token: 2)] {
                f.link.testEnqueueMotion(frame)
                f.link.testDrainATT(on: f.peer)
            }
            expect(motionWrites(f.peer).map { $0.uint32LE(at: 4) } == [10, 11, 1, 1],
                   "only new sequences, new epochs and new session tokens reach ATT")
        }
        await run("motion eviction and expiry do not consume unsent sample identity") {
            let f = Fixture(); defer { f.close() }
            f.link.updateNavigation(location: location, snapshot: snapshot(77))
            f.link.testEnqueueMotion(motion(1))
            f.link.testEvictQueuedMotion()
            f.link.testDrainATT(on: f.peer)
            expect(motionWrites(f.peer).isEmpty, "evicted motion never reached the writer")
            f.link.testEnqueueMotion(motion(1))
            f.link.testDrainATT(on: f.peer)
            f.link.testEnqueueMotion(motion(2), enqueuedUptime: ProcessInfo.processInfo.systemUptime - 4)
            f.link.testDrainATT(on: f.peer)
            expect(motionWrites(f.peer).count == 1, "expired queued motion is dropped")
            f.link.testEnqueueMotion(motion(2))
            f.link.testDrainATT(on: f.peer)
            expect(motionWrites(f.peer).map { $0.uint32LE(at: 4) } == [1, 2],
                   "a sample discarded before ATT remains eligible")
        }
        await run("motion serial order matches firmware at wrapping boundaries") {
            let f = Fixture(); defer { f.close() }
            for frame in [motion(.max - 1, epoch: .max), motion(.max, epoch: .max),
                          motion(1, epoch: .max), motion(0, epoch: .max),
                          motion(0x8000_0001, epoch: .max), motion(2, epoch: .max - 1),
                          motion(1), motion(2, epoch: .max), motion(2, epoch: 0x8001),
                          motion(2, epoch: 0), motion(2, token: 0)] {
                f.link.testEnqueueMotion(frame)
                f.link.testDrainATT(on: f.peer)
            }
            expect(motionWrites(f.peer).map { $0.uint32LE(at: 4) } == [.max - 1, .max, 1, 1],
                   "forward wrap is accepted; zero, older and half-range identities are rejected")
        }
        await run("motion backpressure filters both active and queued duplicates") {
            let f = Fixture(); defer { f.close() }
            let characteristic = f.peer.services![0].characteristics!.first {
                $0.uuid.uuidString == WatchDirectBLEProtocolV1.workoutUUID
            }!
            characteristic.properties = .writeWithoutResponse
            f.peer.canSendWriteWithoutResponse = false
            f.link.testEnqueueMotion(motion(1))
            f.link.testEnqueueMotion(motion(1))
            expect(motionWrites(f.peer).isEmpty, "blocked writer does not submit")
            f.peer.canSendWriteWithoutResponse = true
            f.link.peripheralIsReady(toSendWriteWithoutResponse: f.peer)
            expect(motionWrites(f.peer).count == 1,
                   "active and queued copies collapse when the writer resumes")
        }
        await run("motion identity resets after failed ATT and reconnect") {
            let f = Fixture(); defer { f.close() }
            f.link.testEnqueueMotion(motion(1))
            f.link.testATT(on: f.peer, error: NSError(domain: "test", code: 1))
            f.link.testDrop(f.peer); await settle()
            f.clock.advance(by: .seconds(1)); await settle()
            f.link.testFinishReconnect(f.peer)
            f.link.testEnqueueMotion(motion(1))
            f.link.testDrainATT(on: f.peer)
            expect(motionWrites(f.peer).count == 2,
                   "a new connection resynchronizes even the last submitted sample")
        }
        // Firmware treats Starting after a finished session as a new session even
        // when its random 16-bit token collides; the new random epoch may then be
        // serially older. Navigation keeps the same connection across workouts.
        await run("finished workout does not suppress a colliding next session") {
            let f = Fixture(); defer { f.close() }
            f.link.setWorkoutDemand(true)
            f.link.testEnqueueMotion(motion(50, epoch: 0x9000, token: 7))
            f.link.testDrainATT(on: f.peer)
            f.link.endWorkoutDemandAfterSending(.init(identity: .init(state: .ended)))
            if let terminal = f.link.testActiveGroup {
                f.link.testDrainATT(on: f.peer)
                f.link.testAcknowledge(terminal, on: f.peer)
            }
            expect(f.link.state.isReady, "navigation keeps the connection across workouts")
            f.link.setWorkoutDemand(true)
            f.link.testEnqueueMotion(motion(1, epoch: 0x1000, token: 7))
            f.link.testDrainATT(on: f.peer)
            expect(motionWrites(f.peer).map { $0.uint32LE(at: 4) } == [50, 1],
                   "the next session's first sample reaches ATT despite the colliding token")
        }
        await run("finished workout discards active and queued motion behind backpressure") {
            let f = Fixture(); defer { f.close() }
            let characteristic = f.peer.services![0].characteristics!.first {
                $0.uuid.uuidString == WatchDirectBLEProtocolV1.workoutUUID
            }!
            characteristic.properties = .writeWithoutResponse
            f.link.setWorkoutDemand(true)
            f.peer.canSendWriteWithoutResponse = false
            f.link.testEnqueueMotion(motion(60, epoch: 0x9000, token: 7))
            f.link.testEnqueueMotion(motion(61, epoch: 0x9000, token: 7))
            f.link.endWorkoutDemandAfterSending(.init(identity: .init(state: .ended)))
            f.peer.canSendWriteWithoutResponse = true
            f.link.peripheralIsReady(toSendWriteWithoutResponse: f.peer)
            if let terminal = f.link.testPendingACK {
                f.link.testAcknowledge(terminal, on: f.peer)
            }
            expect(motionWrites(f.peer).isEmpty,
                   "a finished workout's motion is not submitted after its terminal state")
            f.link.setWorkoutDemand(true)
            f.link.testEnqueueMotion(motion(1, epoch: 0x1000, token: 7))
            expect(motionWrites(f.peer).map { $0.uint32LE(at: 4) } == [1],
                   "an old blocked write cannot seed the next session's baseline")
        }
        await run("rejected preparation waits for a real cancellation boundary") {
            for finishBeforeRetry in [false, true] {
                let f = Fixture(); defer { f.close() }
                f.link.testStartPendingPreparation(f.peer)
                let request = f.link.testRequest(f.id)
                f.link.directRidePreparationDidRespond(request: request,
                    response: .init(requestID: request.requestID, accepted: false,
                                    errorCode: "phone_navigation_active"))
                expect(f.link.testCentral.cancellations.count == 1,
                       "rejection cancels the outstanding connection")
                if finishBeforeRetry { f.link.testFinishReconnect(f.peer) }
                await settle()
                f.clock.advance(by: .seconds(2)); await settle()
                expect(f.link.testCentral.connections.count == 1,
                       "no reconnect before disconnect callback")
                expect(!f.link.state.isReady,
                       "late setup callbacks cannot revive a retired attempt")
                f.link.testDrop(f.peer)
                await settle()
                f.clock.advance(by: .seconds(1)); await settle()
                expect(f.link.testCentral.connections.count == 2,
                       "real disconnect permits retry")
            }
        }

        await run("rejected preparation without a link leaves no busy disconnect marker") {
            let f = Fixture(); defer { f.close() }
            f.link.testStartPendingPreparationWithoutPeripheral()
            let request = f.link.testRequest(f.id)
            f.link.directRidePreparationDidRespond(request: request,
                response: .init(requestID: request.requestID, accepted: false,
                                errorCode: "phone_navigation_active"))
            expect(f.link.state == .busy, "rejection still reports the iPhone controller")
            expect(!f.link.testBusyLeaseDisconnectPending,
                   "no disconnect callback exists to consume a busy marker")
        }

        await run("a busy iPhone names what keeps the Bicino") {
            let cases: [(WatchDirectRidePhoneActivityV1?, String)] = [
                (.recording, "Bicino is recording a ride on iPhone"),
                (.navigation, "Bicino is controlled by iPhone navigation"),
                // An earlier iPhone build names nothing: today's message.
                (nil, "Bicino is controlled by iPhone navigation"),
            ]
            for (activity, message) in cases {
                let f = Fixture(); defer { f.close() }
                f.link.testStartPendingPreparationWithoutPeripheral()
                let request = f.link.testRequest(f.id)
                f.link.directRidePreparationDidRespond(request: request,
                    response: .init(requestID: request.requestID, accepted: false,
                                    errorCode: "phone_navigation_active",
                                    phoneActivity: activity))
                expect(f.link.state == .busy && f.link.lastError == message,
                       "\(activity?.rawValue ?? "an unnamed activity") reads \(message)")
            }
        }

        await run("unchanged route suppression preserves replacement and reconnect") {
            let f = Fixture(); defer { f.close() }
            for _ in 0..<20 {
                f.link.updateNavigation(location: location, snapshot: snapshot(77))
                f.link.testDrainATT(on: f.peer)
            }
            let routeID = WatchDirectBLEProtocolV1.routeUUID
            expect(f.peer.writes.filter { $0.characteristic.uuid.uuidString == routeID }.count == 1,
                   "20 unchanged snapshots submit one route instead of 20")
            // An in-flight workout blocks B, then the latest route returns to A.
            f.link.setWorkoutDemand(true)
            f.link.updateWorkout(.init(identity: .init(state: .running)), gps: nil, motion: nil)
            f.link.updateNavigation(location: location, snapshot: snapshot(88))
            f.link.updateNavigation(location: location, snapshot: snapshot(77))
            f.link.testDrainATT(on: f.peer)
            expect(!f.peer.writes.contains { $0.data == Data([88]) }, "unsent B cannot survive newer A")
            f.link.testWriterFailure(); f.link.testDrop(f.peer); await settle()
            f.clock.advance(by: .seconds(1)); await settle()
            f.link.testFinishReconnect(f.peer)
            expect(f.peer.writes.filter { $0.characteristic.uuid.uuidString == routeID }.count == 2,
                   "reconnect forces a fresh route submission")
        }
        await run("no maneuver reaches the Bicino before its capabilities") {
            // Released firmware would draw a two-part packet as one string;
            // only CAP2 says whether the firmware reads two parts.
            let f = Fixture(); defer { f.close() }
            let navigationID = WatchDirectBLEProtocolV1.navigationUUID
            func maneuvers() -> [Data] {
                f.peer.writes.filter { $0.characteristic.uuid.uuidString == navigationID }.map(\.data)
            }
            f.link.testWriterFailure(); f.link.testDrop(f.peer); await settle()
            f.clock.advance(by: .seconds(1)); await settle()
            f.link.testFinishReconnect(f.peer, capabilities: false)
            let before = maneuvers().count
            f.link.updateNavigation(location: location, snapshot: snapshot(66))
            f.link.testDrainATT(on: f.peer)
            expect(!f.link.state.isReady, "authenticated and leased, but CAP2 has not arrived")
            expect(maneuvers().count == before, "no maneuver is written before CAP2")
            f.link.testCapabilities(on: f.peer)
            f.link.testDrainATT(on: f.peer)
            expect(maneuvers().last == Data("new-66".utf8),
                   "CAP2 sends the current maneuver, encoded for the device's capabilities")
            expect(!maneuvers().contains { String(decoding: $0, as: UTF8.self).hasPrefix("before-capabilities-") },
                   "no maneuver encoded without capabilities reaches the wire")
        }
        await run("maneuver distance advances across small GPS increments") {
            let f = Fixture(); defer { f.close() }
            var current = snapshot(77)
            for distance in stride(from: 100.0, through: 0.0, by: -5.0) {
                current.distanceToManeuverMeters = distance
                f.link.updateNavigation(location: location, snapshot: current)
                f.link.testDrainATT(on: f.peer)
            }
            let maneuvers = f.peer.writes.filter {
                $0.characteristic.uuid.uuidString == WatchDirectBLEProtocolV1.navigationUUID
            }
            expect(maneuvers.count == 11,
                   "100 metres of 5-metre updates must send each accumulated 10-metre change")
        }
        await run("maneuver threshold follows the snapshot actually dispatched") {
            let f = Fixture(); defer { f.close() }
            var current = snapshot(77)
            current.distanceToManeuverMeters = 100
            f.link.updateNavigation(location: location, snapshot: current)
            f.link.testDrainATT(on: f.peer)
            f.link.setWorkoutDemand(true)
            f.link.updateWorkout(.init(identity: .init(state: .running)), gps: nil, motion: nil)
            // Several samples arrive while another characteristic owns ATT.
            // The queued 90-metre maneuver must be replaced by 85, then become
            // the baseline only when it reaches the transport.
            for distance in [95.0, 90.0, 85.0] {
                current.distanceToManeuverMeters = distance
                f.link.updateNavigation(location: location, snapshot: current)
            }
            f.link.testDrainATT(on: f.peer)
            current.distanceToManeuverMeters = 80
            f.link.updateNavigation(location: location, snapshot: current)
            f.link.testDrainATT(on: f.peer)
            expect(f.peer.writes.filter {
                $0.characteristic.uuid.uuidString == WatchDirectBLEProtocolV1.navigationUUID
            }.count == 2, "an unsent intermediate sample must not become the distance baseline")
            current.distanceToManeuverMeters = 75
            f.link.updateNavigation(location: location, snapshot: current)
            f.link.testDrainATT(on: f.peer)
            expect(f.peer.writes.filter {
                $0.characteristic.uuid.uuidString == WatchDirectBLEProtocolV1.navigationUUID
            }.count == 3, "the next accumulated 10 metres must update the maneuver")
        }
        for appACK in [false, true] {
            await run("navigation clear retires queued snapshots, app ACK \(appACK)") {
                let f = Fixture(appACK: appACK); defer { f.close() }
                f.link.setWorkoutDemand(true)
                // Hold the writer on a workout while older navigation waits.
                f.link.updateWorkout(.init(identity: .init(state: .running)), gps: nil, motion: nil)
                f.link.updateNavigation(location: location, snapshot: snapshot(77))
                f.link.endNavigationDemandAfterClearing()
                f.link.testDrainATT(on: f.peer)
                if appACK, let clear = f.link.testPendingACK {
                    expect(clear.applicationCommandType == .navigationClear, "clear must be the pending command")
                    f.link.testAcknowledge(clear, on: f.peer)
                    f.link.testDrainATT(on: f.peer)
                }
                expect(!f.peer.writes.contains { $0.data == Data([77]) },
                       "an obsolete queued route cannot be sent after its clear")
                expect(!f.peer.writes.contains { $0.data == Data("new-77".utf8) },
                       "an obsolete queued maneuver cannot resurrect navigation")
                expect(f.link.state.isReady && f.link.testDemand.workoutActive,
                       "the independent workout keeps its connection")
            }
        }
        await run("clear preserves a successor route and queued workout") {
            let f = Fixture(); defer { f.close() }
            f.link.setWorkoutDemand(true)
            f.link.updateNavigation(location: location, snapshot: snapshot(77))
            f.link.updateWorkout(.init(identity: .init(state: .running)), gps: nil, motion: nil)
            f.link.endNavigationDemandAfterClearing()
            f.link.setNavigationDemand(true)
            f.link.updateNavigation(location: location, snapshot: snapshot(88))
            f.link.testDrainATT(on: f.peer)
            guard let clear = f.link.testPendingACK else {
                expect(false, "old navigation clear must precede successor state")
                return
            }
            let clearEnd = f.peer.writes.count
            f.link.testAcknowledge(clear, on: f.peer)
            f.link.testDrainATT(on: f.peer)
            let successorWrites = f.peer.writes.dropFirst(clearEnd)
            expect(successorWrites.contains { $0.data == Data([88]) }, "successor route survives the clear")
            expect(successorWrites.contains { $0.data == Data("new-88".utf8) }, "successor maneuver follows the clear")
            expect(!successorWrites.contains { $0.data == Data([77]) || $0.data == Data("new-77".utf8) },
                   "retired navigation cannot return after the clear")
            expect(successorWrites.contains { $0.data == Data("workout-running-identity".utf8) },
                   "clearing navigation retains queued workout traffic")
        }
        await run("R1 disconnect releases exact preparation") {
            let f = Fixture(); defer { f.close() }
            f.stop(); f.link.testDrop(f.peer)
            expect(f.releases == [f.id], "disconnect must submit the captured release once")
            expect(f.link.testIntent == nil, "submitted release leaves no orphaned prepare")
            expect(!f.link.state.isReady, "shutdown cannot remain ready")
            f.link.testDrop(f.peer)
            expect(f.releases == [f.id], "duplicate disconnect must be inert")
        }
        await run("R1 unavailable WC persists release and retries") {
            let f = Fixture(); defer { f.close() }
            f.disposition = .activationPending
            f.stop(); f.link.testDrop(f.peer)
            expect(f.link.testIntent?.operation == .release, "persist release before WC submission succeeds")
            expect(f.link.testIntent?.preparationID == f.id, "persist exact old identity")
            f.disposition = .submitted
            f.link.directRidePreparationAvailabilityDidChange()
            expect(f.link.testIntent == nil, "availability submits retained release")
            expect(f.releases.allSatisfy { $0 == f.id } && f.releases.count >= 2, "retry must not change identity")
        }
        await run("R1 radio loss with no remaining demand") {
            let f = Fixture(); defer { f.close() }
            f.stop(); f.link.testRadio(.poweredOff)
            expect(f.releases == [f.id], "radio loss must finalize without a disconnect callback")
            expect(f.link.transportPhase == .idle, "radio loss ends stopped transport")
        }
        for completion in ["ack", "disconnect", "radio"] {
            for kind in ["navigation", "workout", "combined"] {
                await run("R2 successor \(kind) completed by \(completion)") {
                    let f = Fixture(); defer { f.close() }
                    f.stop()
                    let nav = kind != "workout", workout = kind != "navigation"
                    f.link.setDemand(navigation: nav, workout: workout)
                    if nav { f.link.updateNavigation(location: location, snapshot: snapshot(77)) }
                    if workout { f.link.updateWorkout(.init(identity: .init(state: .running)), gps: nil, motion: nil) }
                    expect(!f.link.state.isReady, "published readiness follows stopping phase")
                    expect(f.link.testQueued == 0, "successor snapshots cannot enter retiring queue")
                    expect(f.prepares.isEmpty, "no successor prepare before old session finishes")
                    if completion == "ack" {
                        f.link.testAuth("LEASE_RELEASED", on: f.peer)
                        expect(f.link.testCentral.connections.isEmpty, "wait for old cancellation before reconnect")
                        f.link.testDrop(f.peer)
                    } else if completion == "radio" {
                        f.link.testRadio(.poweredOff)
                        expect(f.link.testCentral.connections.isEmpty, "no connect while radio is off")
                        f.link.testRadio(.poweredOn)
                    } else { f.link.testDrop(f.peer) }
                    expect(f.releases == [f.id], "retire old identity once")
                    expect(f.link.testDemand.navigationActive == nav && f.link.testDemand.workoutActive == workout, "successor demand preserved")
                    expect(f.prepares.count == 1 && f.prepares[0] != f.id, "successor prepares with fresh identity")
                    expect(!f.link.testCentral.connections.isEmpty, "successor reconnect scheduled without another demand event")
                    if !f.link.testCentral.connections.isEmpty {
                        f.link.testFinishReconnect(f.peer)
                        expect(f.link.state.isReady, "successor completes authenticating/lease/capabilities")
                        if nav { expect(f.peer.writes.contains { $0.data == Data([77]) }, "latest route replayed") }
                        if workout { expect(f.peer.writes.contains { String(data: $0.data, encoding: .utf8)?.contains("running") == true }, "latest workout replayed") }
                    }
                }
            }
        }
        await run("R3 late capabilities/lease/writer during stop") {
            let f = Fixture(); defer { f.close() }
            f.stop()
            let writes = f.peer.writes.count
            f.link.testCapabilities(on: f.peer)
            f.link.testAuth("LEASE_OK", on: f.peer)
            f.link.peripheralIsReady(toSendWriteWithoutResponse: f.peer)
            expect(!f.link.state.isReady && f.link.transportPhase == .stopping, "callbacks must not revive stopped link")
            expect(!f.link.testHeartbeat && f.peer.writes.count == writes, "no heartbeat or replay from late CAP2")
        }
        await run("R3 late callbacks after writer recovery") {
            let f = Fixture(); defer { f.close() }
            f.link.testWriterFailure()
            let writes = f.peer.writes.count
            f.link.peripheralIsReady(toSendWriteWithoutResponse: f.peer)
            f.link.testCapabilities(on: f.peer)
            f.link.testAuth("LEASE_OK", on: f.peer)
            f.link.centralManager(f.link.testCentral, didConnect: f.peer)
            expect(f.link.transportPhase == .recovering && !f.link.state.isReady, "same-generation callbacks cannot leave recovery")
            expect(f.link.testWriter == .recovering(reason: .attTimeout), "late writer idle must not erase failure")
            expect(f.peer.writes.count == writes && f.peer.serviceDiscoveries == 0, "no new writes or discovery in recovery")
        }
        await run("duplicate CAP2 is side-effect free") {
            let f = Fixture(); defer { f.close() }
            let writes = f.peer.writes.count
            f.link.testCapabilities(on: f.peer)
            expect(f.link.state.isReady, "valid refresh stays ready")
            expect(f.peer.writes.count == writes, "duplicate capabilities must not start replay")
        }
        for appBeforeATT in [false, true] {
            await run("terminal workout and clear application ACK ordering \(appBeforeATT)") {
                let f = Fixture(); defer { f.close() }
                f.link.setWorkoutDemand(true)
                f.link.endWorkoutDemandAfterSending(.init(identity: .init(state: .ended)))
                let group = f.link.testActiveGroup!
                f.link.testATT(on: f.peer) // first member
                if appBeforeATT { f.link.testAcknowledge(group, on: f.peer) }
                f.link.testATT(on: f.peer) // final member
                if !appBeforeATT {
                    expect(f.link.testDemand.workoutReleasePending, "ATT alone does not complete workout release")
                    f.link.testAcknowledge(group, on: f.peer, generation: group.stateGeneration &+ 1)
                    expect(f.link.testDemand.workoutReleasePending, "wrong-generation app ACK ignored")
                    f.link.testAcknowledge(group, on: f.peer)
                }
                expect(f.link.testDemand.navigationActive && f.link.state.isReady, "navigation independently holds demand")
                expect(!f.link.testDemand.workoutReleasePending, "exact app ACK completes terminal workout")
                expect(!f.peer.writes.contains { $0.data == Data("LEASE_RELEASE".utf8) }, "no lease release while navigation remains")
                f.link.endNavigationDemandAfterClearing()
                guard let clear = f.link.testActiveGroup else { expect(false, "clear not active: phase=\(f.link.transportPhase) state=\(f.link.state) pendingACK=\(f.link.testPendingACK != nil)"); return }
                f.link.testDrainATT(on: f.peer)
                expect(f.link.testDemand.navigationReleasePending, "navigation clear also needs app acceptance")
                f.link.testAcknowledge(clear, on: f.peer)
                expect(f.peer.writes.last?.data == Data("LEASE_RELEASE".utf8), "lease follows terminal and clear acceptance")
            }
        }
        await run("finished workout releases without summary dismissal") {
            let f = Fixture(); defer { f.close() }
            f.link.setDemand(navigation: false, workout: true)
            f.link.endWorkoutDemandAfterSending(.init(identity: .init(state: .ended)))
            guard let terminal = f.link.testActiveGroup else {
                expect(false, "final workout state is submitted before handback")
                return
            }
            f.link.testDrainATT(on: f.peer)
            expect(f.link.testDemand.workoutReleasePending,
                   "transport writes alone cannot discard final-state delivery")
            expect(f.releases.isEmpty, "the phone reservation remains until the device accepts the terminal state")
            f.link.testAcknowledge(terminal, on: f.peer)
            expect(!f.link.testDemand.requiresConnection,
                   "accepting the terminal state releases workout demand without Done")
            expect(f.peer.writes.last?.data == Data("LEASE_RELEASE".utf8),
                   "controller release follows terminal-state acceptance")
            expect(f.releases.isEmpty, "device lease acknowledgement precedes phone handback")
            f.link.testAuth("LEASE_RELEASED", on: f.peer)
            expect(f.releases == [f.id], "the exact completed ride returns ownership to the phone")
            f.link.testDrop(f.peer)
            await settle()
            expect(f.link.transportPhase == .idle && !f.link.testDemand.requiresConnection,
                   "keeping the completed summary open cannot reconnect the Watch")
        }
        await run("workout independently retains demand after navigation clear") {
            let f = Fixture(); defer { f.close() }
            f.link.setWorkoutDemand(true)
            f.link.endNavigationDemandAfterClearing()
            let clear = f.link.testActiveGroup!
            f.link.testDrainATT(on: f.peer)
            expect(f.link.testDemand.navigationReleasePending, "ATT does not release navigation demand")
            f.link.testAcknowledge(clear, on: f.peer)
            expect(f.link.testDemand.workoutActive && f.link.state.isReady, "workout independently holds the connection")
            expect(!f.link.testDemand.navigationReleasePending, "accepted clear releases only navigation")
            expect(!f.peer.writes.contains { $0.data == Data("LEASE_RELEASE".utf8) }, "no lease release while workout remains")
        }
        await run("R1 write failure and duplicate ACK share finalization") {
            let f = Fixture(); defer { f.close() }
            f.stop()
            f.link.testATT(on: f.peer, error: NSError(domain: "test", code: 1))
            expect(f.releases == [f.id], "write failure releases exact old preparation")
            f.link.testAuth("LEASE_RELEASED", on: f.peer)
            f.link.testDrop(f.peer)
            f.link.testAuth("LEASE_RELEASED", on: f.peer)
            expect(f.releases == [f.id], "duplicate completion cannot release another handoff")
        }
        #if FIXED_LIFECYCLE
        for disposition in [WatchDirectRidePreparationSubmissionDispositionV1.activationPending,
                            .counterpartUnreachable, .transportUnavailable, .encodingFailed] {
            await run("R1 release survives relaunch: \(disposition)") {
                let f = Fixture(); defer { f.close() }
                f.disposition = disposition
                f.stop(); f.link.testDrop(f.peer)
                f.link.setNavigationDemand(true)
                expect(f.link.testIntent?.operation == .release && f.link.testIntent?.preparationID == f.id,
                       "successor cannot overwrite an unsent old release")
                f.link.testDispose()
                let restored = WatchDeviceLink(credentialStore: WatchControllerCredentialStore(), defaults: f.defaults,
                                              sleep: { try await f.clock.sleep($0) })
                defer { restored.testDispose() }
                var released: [UUID] = []
                restored.onDirectRidePreparationChange = { operation, _, id, _ in
                    if operation == .release { released.append(id) }
                    return .submitted
                }
                restored.completeInitialDemandRestoration()
                restored.directRidePreparationAvailabilityDidChange()
                expect(released == [f.id] && restored.testIntent == nil,
                       "relaunch without recovered demand releases the identity the phone still holds")
            }
        }
        for kind in ["navigation", "workout", "combined"] {
            await run("R2 successor \(kind) after release deadline") {
                let f = Fixture(); defer { f.close() }
                f.stop(); f.link.testDrainATT(on: f.peer)
                f.link.setDemand(navigation: kind != "workout", workout: kind != "navigation")
                if kind != "workout" { f.link.updateNavigation(location: location, snapshot: snapshot(88)) }
                if kind != "navigation" { f.link.updateWorkout(.init(identity: .init(state: .running)), gps: nil, motion: nil) }
                await settle(); f.clock.advance(by: .seconds(5)); await settle()
                expect(f.releases == [f.id] && f.link.testCentral.connections.isEmpty,
                       "deadline releases preparation but respects old connection cancellation")
                f.link.testDrop(f.peer)
                expect(f.link.testCentral.connections.count == 1, "timeout successor reconnects")
                f.link.testFinishReconnect(f.peer)
                expect(f.link.state.isReady, "timeout successor becomes ready")
                if kind != "workout" { expect(f.peer.writes.contains { $0.data == Data([88]) }, "latest timeout navigation replayed") }
            }
        }
        await run("R2 withdrawn successor does not restart") {
            let f = Fixture(); defer { f.close() }
            f.stop(); f.link.setNavigationDemand(true); f.link.setNavigationDemand(false)
            f.link.testAuth("LEASE_RELEASED", on: f.peer); f.link.testDrop(f.peer)
            expect(f.prepares.isEmpty && f.link.testCentral.connections.isEmpty, "withdrawn demand stays stopped")
        }
        await run("late restoration and setup callbacks cannot bypass stopping") {
            let f = Fixture(); defer { f.close() }
            f.stop(); f.link.setNavigationDemand(true)
            f.link.centralManager(f.link.testCentral, willRestoreState: [CBCentralManagerRestoredStatePeripheralsKey: [f.peer]])
            f.link.centralManager(f.link.testCentral, didConnect: f.peer)
            f.link.peripheral(f.peer, didDiscoverServices: nil)
            f.link.peripheral(f.peer, didDiscoverCharacteristicsFor: f.peer.services![0], error: NSError(domain: "late", code: 1))
            let characteristic = f.peer.services![0].characteristics![0]
            f.link.peripheral(f.peer, didUpdateNotificationStateFor: characteristic, error: NSError(domain: "late", code: 1))
            expect(f.link.transportPhase == .stopping && f.link.testCentral.connections.isEmpty,
                   "restore callback cannot reconnect a retiring peer")
            expect(f.peer.serviceDiscoveries == 0 && f.peer.characteristicDiscoveries == 0,
                   "late setup callbacks do not cause new setup")
        }
        await run("stop drains admitted application groups before release") {
            let f = Fixture(); defer { f.close() }
            f.link.updateWorkout(.init(identity: .init(state: .ended)), gps: nil, motion: nil)
            let group = f.link.testActiveGroup!
            f.stop()
            f.link.testAuth("LEASE_RELEASED", on: f.peer)
            expect(f.releases.isEmpty, "early release response cannot abandon admitted terminal state")
            f.link.testDrainATT(on: f.peer)
            expect(!f.peer.writes.contains { $0.data == Data("LEASE_RELEASE".utf8) }, "ATT completion still waits for application ACK while stopping")
            f.link.testAcknowledge(group, on: f.peer)
            expect(f.peer.writes.last?.data == Data("LEASE_RELEASE".utf8), "release follows admitted group acceptance")
        }
        await run("failed connection callback completes stopping") {
            let f = Fixture(); defer { f.close() }
            f.stop()
            f.link.centralManager(f.link.testCentral, didFailToConnect: f.peer, error: NSError(domain: "test", code: 1))
            expect(f.releases == [f.id] && f.link.transportPhase == .idle, "failed connection is a release-completing terminal callback")
        }
        await run("old release cannot clear phone successor preparation") {
            let old = try! WatchDirectRidePreparationRequestV1(preparationID: UUID(), operation: .release,
                         deviceID: "00112233445566778899aabbccddeeff")
            let successor = UUID()
            expect(!WatchDirectRidePreparationPolicyV1.releaseMatches(preparedDeviceID: old.deviceID,
                   preparedPreparationID: successor, request: old), "production phone policy rejects the old preparation identity")
        }
        await run("R1/R2 injected lease deadline and bounded missing disconnect") {
            let f = Fixture(); defer { f.close() }
            f.stop(); f.link.testDrainATT(on: f.peer)
            f.link.setNavigationDemand(true)
            await settle()
            expect(f.clock.pending > 0, "deadline registered")
            f.clock.advance(by: .seconds(5)); await settle()
            expect(f.releases == [f.id], "lease timeout releases phone even without ACK")
            expect(f.link.testCentral.cancellations.count == 1, "one cancellation requested")
            f.clock.advance(by: .seconds(5)); await settle()
            expect(f.link.lastError?.contains("Toggle Bluetooth") == true, "missing callback is actionable, not silently idle")
            expect(f.link.testCentral.connections.isEmpty, "no unsafe same-peer reconnect")
            f.link.testDrop(f.peer)
            expect(f.link.testCentral.connections.count == 1, "late disconnect safely resumes successor")
        }
        await run("active recovery cancellation has a bounded visible failure") {
            let f = Fixture(); defer { f.close() }
            f.link.testWriterFailure()
            await settle()
            expect(f.link.testRecoveryPhase == .cancelling, "cancellation is a reducer substate")
            f.clock.advance(by: .seconds(5)); await settle()
            expect(f.link.testRecoveryPhase == .cancellationTimedOut, "deadline marks recovery blocked")
            expect(f.link.lastError == RideBLERecoveryPolicyV1.blockedMessage, "blocked recovery is actionable")
            f.link.testWriterFailure()
            expect(f.link.lastError == RideBLERecoveryPolicyV1.blockedMessage, "repeated failure does not hide the blocked instruction")
            f.link.setNavigationDemand(true)
            f.link.updateNavigation(location: location, snapshot: snapshot(99))
            expect(f.link.testCentral.connections.isEmpty && f.peer.writes.isEmpty, "deadline must not reuse ambiguous callbacks")
            expect(f.link.testPreparationID == f.id, "active demand retains exact phone handoff")
            f.link.testRadio(.poweredOff)
            f.link.testRadio(.poweredOn)
            expect(f.link.testCentral.connections.count == 1, "real radio boundary permits reconnect")
            expect(f.link.testRecoveryPhase == nil, "successor clears recovery deadline state")
        }
        await run("disconnect before recovery deadline cannot fail successor") {
            let f = Fixture(); defer { f.close() }
            f.link.testWriterFailure(); await settle()
            f.link.testDrop(f.peer); await settle()
            f.clock.advance(by: .seconds(1)); await settle()
            f.link.testFinishReconnect(f.peer)
            f.clock.advance(by: .seconds(10)); await settle()
            expect(f.link.state.isReady, "cancelled old deadline cannot poison new connection")
        }
        await run("active ride disconnect retains preparation and retries") {
            let f = Fixture(); defer { f.close() }
            f.link.testDrop(f.peer)
            expect(f.releases.isEmpty && f.link.testIntent?.operation == .prepare, "active demand retains handoff")
            await settle(); f.clock.advance(by: .seconds(1)); await settle()
            expect(f.link.testCentral.connections.count == 1, "normal recovery restarts retained demand")
        }
        await run("old prepare response cannot clear successor identity") {
            let f = Fixture(); defer { f.close() }
            f.disposition = .counterpartUnreachable
            f.stop(); f.link.setNavigationDemand(true)
            f.link.directRidePreparationAvailabilityDidChange()
            expect(f.link.testPreparationID == f.id, "availability cannot supersede retiring identity")
            f.link.testDrop(f.peer)
            expect(f.link.testIntent?.operation == .release && f.link.testPreparationID == f.id,
                   "unsent release cannot be overwritten by a successor prepare")
            expect(f.link.testCentral.connections.isEmpty && f.link.lastError != nil,
                   "pending old handoff is visible and gates reconnect")
            f.disposition = .submitted
            f.link.directRidePreparationAvailabilityDidChange()
            let successor = f.link.testPreparationID
            expect(successor != nil && successor != f.id, "durable release permits fresh successor identity")
            expect(f.link.testCentral.connections.count == 1, "availability restarts pending successor")
            f.link.directRidePreparationDidRespond(request: try! .init(preparationID: f.id, operation: .prepare, deviceID: "00112233445566778899aabbccddeeff"), response: .init(requestID: UUID(), accepted: true))
            expect(f.link.testPreparationID == successor && !f.link.testPreparationAccepted, "delayed prepare reply ignored")
        }
        await run("phone reconciliation waits for restored demand") {
            let suite = "WatchLinkReconciliation-\(UUID())"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let preparationID = UUID()
            WatchDeviceLink.testInstallRestoredPreparation(
                defaults: defaults,
                preparationID: preparationID
            )
            let link = WatchDeviceLink(
                credentialStore: WatchControllerCredentialStore(),
                defaults: defaults,
                sleep: { _ in }
            )
            defer { link.testDispose() }
            var releases: [UUID] = []
            link.onDirectRidePreparationChange = { operation, _, identity, _ in
                if operation == .release { releases.append(identity) }
                return .submitted
            }
            let request = try! WatchDirectRideReconciliationRequestV1(
                preparationID: preparationID,
                deviceID: "00112233445566778899aabbccddeeff"
            )
            link.requestPhonePreparationReconciliation(request)
            expect(releases.isEmpty,
                   "reconciliation cannot release before ride restoration completes")
            expect(link.testPendingReconciliation == request,
                   "a pre-restoration reconciliation is persisted")
            link.completeInitialDemandRestoration()
            expect(releases == [preparationID],
                   "idle restoration durably releases the exact phone handoff")
            expect(link.testPendingReconciliation == nil && link.testIntent == nil,
                   "successful reconciliation clears both persisted intents")
        }
        await run("phone reconciliation cannot steal an active Watch ride") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            let request = try! WatchDirectRideReconciliationRequestV1(
                preparationID: f.id,
                deviceID: "00112233445566778899aabbccddeeff"
            )
            f.link.requestPhonePreparationReconciliation(request)
            expect(f.releases.isEmpty && f.link.testPreparationID == f.id,
                   "active demand retains the current handoff")
            f.stop()
            f.link.testDrop(f.peer)
            expect(f.releases == [f.id],
                   "the pending request completes after the active ride ends")
        }
        await run("old reconciliation cannot release a successor ride") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            let oldID = UUID()
            let request = try! WatchDirectRideReconciliationRequestV1(
                preparationID: oldID,
                deviceID: "00112233445566778899aabbccddeeff"
            )
            f.link.requestPhonePreparationReconciliation(request)
            expect(f.releases == [oldID],
                   "the Watch releases only the stale requested identity")
            expect(f.link.testPreparationID == f.id && f.link.testIntent?.operation == .prepare,
                   "the active successor preparation remains intact")
        }
        // Workout first, then iPhone navigation: the phone had yielded the
        // single link, so its navigation only reaches the Bicino if the Watch
        // ride hands the link back without ending.
        for kind in ["workout", "navigation", "combined"] {
            await run("phone navigation handback returns a Watch \(kind) ride's link") {
                let f = Fixture(); defer { f.close() }
                f.link.completeInitialDemandRestoration()
                let nav = kind != "workout", workout = kind != "navigation"
                f.link.setDemand(navigation: nav, workout: workout)
                if workout { f.link.updateWorkout(.init(identity: .init(state: .running)), gps: nil, motion: nil) }
                f.link.testDrainATT(on: f.peer)
                f.link.requestPhonePreparationReconciliation(handback(f.id))
                expect(f.link.transportPhase == .stopping && !f.link.state.isReady,
                       "the handback gracefully stops the Watch link")
                expect(f.peer.writes.last?.data == Data("LEASE_RELEASE".utf8),
                       "the Watch gives up its controller lease")
                f.link.testAuth("LEASE_RELEASED", on: f.peer)
                expect(f.releases == [f.id],
                       "the exact yielded preparation is released so the phone reconnects")
                f.link.testDrop(f.peer)
                expect(f.link.testDemand.navigationActive == nav && f.link.testDemand.workoutActive == workout,
                       "the Watch ride keeps its demand")
                expect(f.prepares.count == 1 && f.prepares[0] != f.id,
                       "the retained ride asks for a fresh preparation")
                expect(f.link.state == .busy && f.link.lastError == "Bicino is controlled by iPhone navigation",
                       "the Watch shows that iPhone navigation drives the Bicino")
                expect(f.link.testCentral.connections.isEmpty && f.link.testCentral.scans == 0,
                       "the Watch neither scans nor connects against the phone")
                expect(f.link.testPendingReconciliation == nil,
                       "the completed handback is not replayed")
            }
        }
        await run("navigation handback waits for restored demand") {
            let f = Fixture(); defer { f.close() }
            f.link.setDemand(navigation: false, workout: true)
            f.link.requestPhonePreparationReconciliation(handback(f.id))
            expect(f.link.state.isReady &&
                   f.link.testPendingReconciliation?.purpose == .phoneNavigation,
                   "the persisted request waits for ride restoration")
            f.link.completeInitialDemandRestoration()
            expect(f.link.transportPhase == .stopping,
                   "restoration hands the retained ride's link back")
        }
        await run("phone acceptance ends a navigation handback and replays the ride") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            f.link.updateWorkout(.init(identity: .init(state: .running)), gps: nil, motion: nil)
            f.link.testDrainATT(on: f.peer)
            handBack(f)
            guard let successorID = f.prepares.first else {
                expect(false, "the retained ride requests a successor preparation")
                return
            }
            var successor: WatchDirectRidePreparationRequestV1 { f.link.testRequest(successorID) }
            f.link.directRidePreparationDidRespond(request: successor,
                response: .init(requestID: successor.requestID, accepted: false,
                                errorCode: "phone_navigation_active"))
            expect(f.link.state == .busy, "a navigating phone keeps the ride deferred")
            // The reconnect timer waits for the preparation backoff to ask.
            await settle(); f.clock.advance(by: .seconds(1)); await settle()
            await settle(); f.clock.advance(by: .seconds(1)); await settle()
            expect(f.prepares == [successorID, successorID],
                   "the deferred ride keeps asking with the same identity")
            expect(f.link.testCentral.connections.isEmpty && f.link.testCentral.scans == 0,
                   "a rejected retry still waits for the phone")
            let writes = f.peer.writes.count
            f.link.directRidePreparationDidRespond(request: successor,
                response: .init(requestID: successor.requestID, accepted: true))
            expect(f.link.testCentral.connections.count == 1,
                   "phone acceptance after navigation reconnects the Watch ride")
            f.link.testFinishReconnect(f.peer)
            expect(f.link.state.isReady, "the Watch ride takes the Bicino back")
            expect(f.peer.writes.dropFirst(writes).contains {
                String(data: $0.data, encoding: .utf8)?.contains("running") == true
            }, "the retained workout is replayed on the new link")
        }
        // A phone woken at ride start reports `phone_navigation_active` while
        // its workout recovery is incomplete. That late answer must not make
        // an established ride drop the Bicino.
        await run("a late preparation rejection leaves a ready ride connected") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            for code in ["phone_navigation_active", "device_transfer_active"] {
                f.link.testSubmitPreparation()
                let request = f.link.testRequest(f.id)
                f.link.directRidePreparationDidRespond(request: request,
                    response: .init(requestID: request.requestID, accepted: false,
                                    errorCode: code))
                expect(f.link.state.isReady && f.link.transportPhase == .ready,
                       "\(code) leaves an established ride on its link")
            }
            expect(f.releases.isEmpty && f.link.testCentral.cancellations.isEmpty,
                   "no handoff is released and the link is not cancelled")
        }
        for failure in ["reply error", "unreachable"] {
            await run("a phone that stops answering suspends the deferral: \(failure)") {
                let f = Fixture(); defer { f.close() }
                f.link.completeInitialDemandRestoration()
                f.link.setDemand(navigation: false, workout: true)
                handBack(f)
                guard let successorID = f.prepares.first else {
                    expect(false, "the retained ride requests a successor preparation")
                    return
                }
                if failure == "reply error" {
                    f.link.directRidePreparationSubmissionDidFail(request: f.link.testRequest(successorID))
                } else {
                    f.disposition = .counterpartUnreachable
                    var successor: WatchDirectRidePreparationRequestV1 { f.link.testRequest(successorID) }
                    f.link.directRidePreparationDidRespond(request: successor,
                        response: .init(requestID: successor.requestID, accepted: false,
                                        errorCode: "phone_navigation_active"))
                }
                expect(f.link.testCentral.connections.isEmpty,
                       "the Watch does not connect before its retry")
                // A rejected hold asks again only on its backoff.
                for _ in 0..<2 {
                    await settle(); f.clock.advance(by: .seconds(1)); await settle()
                }
                expect(f.link.testCentral.connections.count == 1,
                       "an unanswering phone cannot strand the Watch ride")
            }
        }
        await run("the navigating phone's next answer restores a suspended deferral") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            handBack(f)
            guard let successorID = f.prepares.first else {
                expect(false, "the retained ride requests a successor preparation")
                return
            }
            var successor: WatchDirectRidePreparationRequestV1 { f.link.testRequest(successorID) }
            f.link.directRidePreparationSubmissionDidFail(request: successor)
            await settle(); f.clock.advance(by: .seconds(1)); await settle()
            expect(f.link.testCentral.connections.count == 1,
                   "one failed reply lets the ride try the Bicino")
            f.link.directRidePreparationDidRespond(request: successor,
                response: .init(requestID: successor.requestID, accepted: false,
                                errorCode: "phone_navigation_active"))
            expect(f.link.testCentral.cancellations.contains(f.peer.identifier),
                   "the phone's navigation answer cancels the pending connect")
            f.link.testDrop(f.peer)
            await settle(); f.clock.advance(by: .seconds(30)); await settle()
            expect(f.link.testCentral.connections.count == 1 && f.link.state == .busy,
                   "the restored hold keeps the ride off the Bicino")
        }
        await run("a ride that won the link while the phone was silent returns it") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            handBack(f)
            guard let successorID = f.prepares.first else {
                expect(false, "the retained ride requests a successor preparation")
                return
            }
            var successor: WatchDirectRidePreparationRequestV1 { f.link.testRequest(successorID) }
            f.link.directRidePreparationSubmissionDidFail(request: successor)
            await settle(); f.clock.advance(by: .seconds(1)); await settle()
            f.link.testFinishReconnect(f.peer)
            expect(f.link.state.isReady, "the ride reconnected while the phone was silent")
            f.link.directRidePreparationDidRespond(request: successor,
                response: .init(requestID: successor.requestID, accepted: false,
                                errorCode: "phone_navigation_active"))
            expect(f.link.transportPhase == .stopping,
                   "the still-navigating phone gets the link back")
            f.link.testAuth("LEASE_RELEASED", on: f.peer)
            f.link.testDrop(f.peer)
            expect(f.releases == [f.id, successorID],
                   "the rejected successor handoff is retired")
            expect(f.link.state == .busy && f.link.testCentral.connections.count == 1,
                   "the ride defers to phone navigation again")
        }
        await run("a held ride treats an iPhone recording like navigation") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            handBack(f)
            expect(f.link.lastError == "Bicino is controlled by iPhone navigation",
                   "the handback itself is for iPhone navigation")
            guard let successorID = f.prepares.first else {
                expect(false, "the retained ride requests a successor preparation")
                return
            }
            var successor: WatchDirectRidePreparationRequestV1 { f.link.testRequest(successorID) }
            f.link.directRidePreparationSubmissionDidFail(request: successor)
            await settle(); f.clock.advance(by: .seconds(1)); await settle()
            f.link.testFinishReconnect(f.peer)
            expect(f.link.state.isReady, "the ride reconnected while the phone was silent")
            f.link.directRidePreparationDidRespond(request: successor,
                response: .init(requestID: successor.requestID, accepted: false,
                                errorCode: "phone_navigation_active",
                                phoneActivity: .recording))
            expect(f.link.transportPhase == .stopping,
                   "an iPhone that now records its own ride also gets the link back")
            f.link.testAuth("LEASE_RELEASED", on: f.peer)
            f.link.testDrop(f.peer)
            expect(f.releases == [f.id, successorID],
                   "the rejected successor handoff is retired")
            expect(f.link.state == .busy && f.link.testCentral.connections.count == 1,
                   "the ride keeps holding for the recording iPhone")
            expect(f.link.lastError == "Bicino is recording a ride on iPhone",
                   "the hold names the iPhone recording")
        }
        await run("a ride withdrawn while deferred does not defer the next ride") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            handBack(f)
            guard let successorID = f.prepares.first else {
                expect(false, "the retained ride requests a successor preparation")
                return
            }
            f.stop()
            expect(f.link.state == .idle && f.releases == [f.id, successorID],
                   "withdrawn demand retires the deferred successor handoff")
            f.link.setWorkoutDemand(true)
            expect(f.link.testCentral.connections.count == 1,
                   "the next ride connects without inheriting the deferral")
        }
        await run("a deferred ride still reports radio loss") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            handBack(f)
            f.link.testRadio(.poweredOff)
            f.link.setWorkoutDemand(true)
            expect(f.link.state == .bluetoothUnavailable,
                   "deferral to the phone does not hide a radio that is off")
            f.link.testRadio(.poweredOn)
            expect(f.link.state == .busy && f.link.testCentral.connections.isEmpty,
                   "radio recovery keeps waiting for the phone")
        }
        await run("restoration reported during a stop completes after it") {
            let f = Fixture(); defer { f.close() }
            f.link.setDemand(navigation: false, workout: true)
            f.stop()
            expect(f.link.transportPhase == .stopping, "withdrawn demand starts a graceful stop")
            f.link.completeInitialDemandRestoration()
            f.link.testAuth("LEASE_RELEASED", on: f.peer)
            f.link.testDrop(f.peer)
            f.link.setWorkoutDemand(true)
            f.link.testFinishReconnect(f.peer)
            guard let current = f.link.testPreparationID, f.link.state.isReady else {
                expect(false, "the next ride reconnects")
                return
            }
            f.link.requestPhonePreparationReconciliation(handback(current))
            expect(f.link.transportPhase == .stopping,
                   "restoration finished with the stop, so a later handback applies")
        }
        await run("a later idle-release copy cannot replace a pending handback") {
            let f = Fixture(); defer { f.close() }
            f.link.setDemand(navigation: false, workout: true)
            f.link.requestPhonePreparationReconciliation(handback(f.id))
            f.link.requestPhonePreparationReconciliation(
                try! .init(preparationID: f.id, deviceID: device))
            expect(f.link.testPendingReconciliation?.purpose == .phoneNavigation,
                   "the navigation handback stays pending")
            f.link.completeInitialDemandRestoration()
            expect(f.link.transportPhase == .stopping,
                   "restoration applies the handback, not the idle release")
        }
        await run("a relaunched Watch keeps its phone navigation hold") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            handBack(f)
            guard let successorID = f.prepares.first else {
                expect(false, "the retained ride requests a successor preparation")
                return
            }
            f.link.testDispose()
            f.defaults.set(
                try! JSONEncoder().encode(WatchSelectedBikeComputerV1(revision: 1, deviceID: device)),
                forKey: "watchDeviceLink.selectedBikeComputer.v1")
            let restored = WatchDeviceLink(credentialStore: WatchControllerCredentialStore(), defaults: f.defaults,
                                           sleep: { try await f.clock.sleep($0) })
            defer { restored.testDispose() }
            var prepared: [UUID] = []
            restored.onDirectRidePreparationChange = { operation, _, id, _ in
                if operation == .prepare { prepared.append(id) }
                return .submitted
            }
            restored.setWorkoutDemand(true)
            restored.completeInitialDemandRestoration()
            expect(prepared == [successorID],
                   "the relaunched ride asks with its retained identity")
            expect(restored.state == .busy && restored.testCentral.scans == 0 &&
                   restored.testCentral.connections.isEmpty,
                   "the restored hold keeps the relaunched ride off the Bicino")
        }
        await run("a relaunch without a recovered ride drops the persisted hold") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            handBack(f)
            f.link.testDispose()
            let restored = WatchDeviceLink(credentialStore: WatchControllerCredentialStore(), defaults: f.defaults,
                                           sleep: { try await f.clock.sleep($0) })
            defer { restored.testDispose() }
            restored.onDirectRidePreparationChange = { _, _, _, _ in .submitted }
            restored.completeInitialDemandRestoration()
            expect(f.defaults.string(forKey: "watchDeviceLink.phoneNavigationHandback.v1") == nil,
                   "no recovered ride leaves no hold behind")
            restored.setWorkoutDemand(true)
            expect(restored.testCentral.scans + restored.testCentral.connections.count == 1,
                   "the next ride looks for the Bicino normally")
        }
        await run("a deferred ride asks the phone on the backoff, not every snapshot") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            handBack(f)
            guard let successorID = f.prepares.first else {
                expect(false, "the retained ride requests a successor preparation")
                return
            }
            var successor: WatchDirectRidePreparationRequestV1 { f.link.testRequest(successorID) }
            f.link.directRidePreparationDidRespond(request: successor,
                response: .init(requestID: successor.requestID, accepted: false,
                                errorCode: "phone_navigation_active"))
            for _ in 0..<10 {
                f.link.setWorkoutDemand(true)
                f.link.updateWorkout(.init(identity: .init(state: .running)), gps: nil, motion: nil)
            }
            expect(f.prepares.count == 1,
                   "workout snapshots do not ask the navigating phone again")
            await settle(); f.clock.advance(by: .seconds(1)); await settle()
            expect(f.prepares == [successorID, successorID],
                   "the retry backoff asks again")
        }
        await run("a held navigation ride asks on the retry backoff alone") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            handBack(f)
            guard let successorID = f.prepares.first else {
                expect(false, "the retained ride requests a successor preparation")
                return
            }
            var successor: WatchDirectRidePreparationRequestV1 { f.link.testRequest(successorID) }
            for asks in 2...4 {
                f.link.directRidePreparationDidRespond(request: successor,
                    response: .init(requestID: successor.requestID, accepted: false,
                                    errorCode: "phone_navigation_active"))
                let delay = WatchDirectRidePreparationRetryPolicyV1.delaySeconds(afterAttempt: asks - 1)
                await settle(); f.clock.advance(by: .seconds(delay)); await settle()
                expect(f.prepares.count == asks,
                       "ask \(asks) waits only for its \(delay) s backoff, not the reconnect timer too")
            }
        }
        await run("only repeated silence suspends the phone navigation hold") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            handBack(f)
            guard let id = f.prepares.first else {
                expect(false, "missing successor preparation")
                return
            }
            var recoveries: [String] = []
            f.link.onTransportDiagnostic = { event in
                if event.kind == .recovery, let reason = event.reason { recoveries.append(reason) }
            }
            let old = f.link.testRequest(id)
            await settle(); f.clock.advance(by: .seconds(5)); await settle()
            f.clock.advance(by: .seconds(1)); await settle()
            expect(f.prepares.count == 2 && f.link.testCentral.connections.isEmpty,
                   "one timeout retries without taking over")
            f.link.directRidePreparationDidRespond(request: old,
                response: .init(requestID: old.requestID, accepted: true))
            expect(f.link.testCentral.connections.isEmpty, "stale grant ignored")
            f.clock.advance(by: .seconds(5)); await settle()
            f.clock.advance(by: .seconds(2)); await settle()
            expect(f.link.testCentral.connections.count == 1 && !f.link.state.isReady,
                   "repeated silence permits a connection attempt but grants no lease")
            expect(recoveries == ["phonePreparationTimeout"], "one diagnostic on suspension")
        }
        await run("phone navigation reply resets unanswered preparation count") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            handBack(f)
            guard let id = f.prepares.first else {
                expect(false, "missing successor preparation")
                return
            }
            await settle(); f.clock.advance(by: .seconds(5)); await settle()
            f.clock.advance(by: .seconds(1)); await settle()
            let current = f.link.testRequest(id)
            f.link.directRidePreparationDidRespond(request: current,
                response: .init(requestID: current.requestID, accepted: false,
                                errorCode: "phone_navigation_active"))
            await settle(); f.clock.advance(by: .seconds(2)); await settle()
            f.clock.advance(by: .seconds(5)); await settle()
            f.clock.advance(by: .seconds(4)); await settle()
            expect(f.prepares.count == 4 && f.link.testCentral.connections.isEmpty,
                   "timeouts separated by a current rejection do not allow takeover")
        }
        await run("a held ride notices at once that the phone became unreachable") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            handBack(f)
            guard let successorID = f.prepares.first else {
                expect(false, "the retained ride requests a successor preparation")
                return
            }
            var successor: WatchDirectRidePreparationRequestV1 { f.link.testRequest(successorID) }
            f.link.directRidePreparationDidRespond(request: successor,
                response: .init(requestID: successor.requestID, accepted: false,
                                errorCode: "phone_navigation_active"))
            f.disposition = .counterpartUnreachable
            f.link.directRidePreparationAvailabilityDidChange()
            expect(f.link.testCentral.connections.count == 1,
                   "a reachability change suspends the hold without waiting for the backoff")
        }
        await run("a Watch session still activating keeps a held ride off the Bicino") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            f.link.setDemand(navigation: false, workout: true)
            handBack(f)
            guard let successorID = f.prepares.first else {
                expect(false, "the retained ride requests a successor preparation")
                return
            }
            var successor: WatchDirectRidePreparationRequestV1 { f.link.testRequest(successorID) }
            f.link.directRidePreparationDidRespond(request: successor,
                response: .init(requestID: successor.requestID, accepted: false,
                                errorCode: "phone_navigation_active"))
            f.disposition = .activationPending
            f.link.directRidePreparationAvailabilityDidChange()
            expect(f.link.state == .busy && f.link.testCentral.connections.isEmpty,
                   "an activating Watch session is no sign that the phone is gone")
        }
        await run("a selection change that ends a stop completes deferred restoration") {
            let f = Fixture(); defer { f.close() }
            f.link.setDemand(navigation: false, workout: true)
            f.stop()
            f.link.completeInitialDemandRestoration()
            f.link.receiveApplicationContext([
                WatchSelectedBikeComputerV1.applicationContextKey: try! JSONEncoder().encode(
                    WatchSelectedBikeComputerV1(revision: 2, deviceID: "ffeeddccbbaa99887766554433221100"))
            ])
            expect(f.link.transportPhase == .idle, "the selection change abandoned the stop")
            let stale = UUID()
            f.link.requestPhonePreparationReconciliation(
                try! .init(preparationID: stale, deviceID: device))
            expect(f.releases.contains(stale),
                   "restoration completed with the reset, so reconciliations apply")
        }
        await run("before restoration a relaunched ride keeps the link it holds") {
            let suite = "WatchLinkRelaunch-\(UUID())"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("suspended", forKey: "watchDeviceLink.phoneNavigationHandback.v1")
            let clock = ManualClock()
            let link = WatchDeviceLink(credentialStore: WatchControllerCredentialStore(), defaults: defaults,
                                       sleep: { try await clock.sleep($0) })
            defer { link.testDispose(); clock.cancelAll() }
            let id = UUID()
            _ = link.testStartReady(preparationID: id)
            link.onDirectRidePreparationChange = { _, _, _, _ in .submitted }
            link.testSubmitPreparation()
            var request: WatchDirectRidePreparationRequestV1 { link.testRequest(id) }
            link.directRidePreparationDidRespond(request: request,
                response: .init(requestID: request.requestID, accepted: false,
                                errorCode: "phone_navigation_active"))
            expect(link.state.isReady && link.transportPhase == .ready,
                   "before restoration the phone may be answering for its own recovery")
            link.completeInitialDemandRestoration()
            link.testSubmitPreparation()
            link.directRidePreparationDidRespond(request: request,
                response: .init(requestID: request.requestID, accepted: false,
                                errorCode: "phone_navigation_active"))
            expect(link.transportPhase == .stopping,
                   "after restoration the remembered handback returns the link")
        }
        await run("a stale navigation handback cannot interrupt a successor ride") {
            let f = Fixture(); defer { f.close() }
            f.link.completeInitialDemandRestoration()
            let oldID = UUID()
            f.link.requestPhonePreparationReconciliation(handback(oldID))
            expect(f.link.state.isReady && f.link.testPreparationID == f.id,
                   "the current ride keeps its link")
            expect(f.releases == [oldID], "only the stale requested identity is released")
        }
        #endif
        #if FIXED_LIFECYCLE
        await run("reducer role/phase/generation regression matrix") {
            for role in [RideBLEControllerRoleV1.ownerPhone, .scopedWatch] {
                var ready = RideBLETransportStateMachineV1(role: role)
                _ = ready.reduce(.beginConnection)
                _ = ready.reduce(.linkConnected(generation: 1))
                _ = ready.reduce(.authenticated(generation: 1))
                _ = ready.reduce(.leaseAccepted(generation: 1, leaseGeneration: 1))
                _ = ready.reduce(.capabilitiesAccepted(generation: 1, schemaVersion: 1))
                for stopping in [false, true] {
                    var transport = ready
                    _ = transport.reduce(stopping ? .stopRequested(generation: 1) : .failed(generation: 1, reason: .attTimeout))
                    let original = transport
                    for event in [RideBLETransportEventV1.capabilitiesAccepted(generation: 1, schemaVersion: 1),
                                  .leaseAccepted(generation: 1, leaseGeneration: 1), .authenticated(generation: 1),
                                  .linkConnected(generation: 1), .beginConnection] {
                        expect(transport.reduce(event) == .rejectedInvalidTransition && transport == original,
                               "\(role) rejects invalid readiness event \(event)")
                    }
                    if !stopping {
                        expect(transport.reduce(.writerChanged(generation: 1, state: .idle)) == .rejectedInvalidTransition && transport == original,
                               "recovery writer cannot be overwritten")
                    }
                    expect(transport.reduce(.capabilitiesAccepted(generation: 0, schemaVersion: 1)) == .ignoredStaleGeneration && transport == original,
                           "old generation remains ignored")
                }
            }
        }
        #endif
        print("RESULT cases=\(cases) assertions=\(assertions) failures=\(failures)")
        if failures != 0 { exit(1) }
    }
}
