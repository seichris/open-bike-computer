@preconcurrency import CoreBluetooth
import Combine
import Foundation
import Security

enum WatchDeviceLinkState: Equatable {
    case idle
    case notEnrolled
    case bluetoothUnavailable
    case scanning
    case connecting
    case discovering
    case authenticating
    case claimingLease
    case stopping
    case ready(deviceID: String)
    case busy
    case failed(String)

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

/// Focused Watch Core Bluetooth central for scoped ride traffic. Administrative
/// ownership remains on iPhone; this link can authenticate only the Watch ride
/// credential, hold the exclusive lease, and write live ride channels.
@MainActor
final class WatchDeviceLink: NSObject, ObservableObject {
    @Published private(set) var state: WatchDeviceLinkState = .idle
    @Published private(set) var lastError: String?
    @Published private(set) var transportPhase:
        RideBLETransportPhaseV1 = .idle
    @Published private(set) var transportFailureReason:
        RideBLETransportFailureReasonV1?
    var onDirectRidePreparationChange:
        ((WatchDirectRidePreparationOperationV1, String, UUID, UUID)
            -> WatchDirectRidePreparationSubmissionDispositionV1)?
    var onRideAutomationFrame: ((RideAutomationFrame) -> Void)?
    var onTransportDiagnostic:
        ((WatchBLETransportDiagnosticEventV1) -> Void)?

    private let credentialStore: WatchControllerCredentialStore
    private let defaults: UserDefaults
    private let sleep: @Sendable (Duration) async throws -> Void
    private let serviceUUID = CBUUID(
        string: WatchDirectBLEProtocolV1.serviceUUID
    )
    private let authUUID = CBUUID(
        string: WatchDirectBLEProtocolV1.authUUID
    )
    private let navigationUUID = CBUUID(
        string: WatchDirectBLEProtocolV1.navigationUUID
    )
    private let routeUUID = CBUUID(
        string: WatchDirectBLEProtocolV1.routeUUID
    )
    private let gpsUUID = CBUUID(
        string: WatchDirectBLEProtocolV1.gpsUUID
    )
    private let workoutUUID = CBUUID(
        string: WatchDirectBLEProtocolV1.workoutUUID
    )
    private let rideAutomationUUID = CBUUID(
        string: WatchDirectBLEProtocolV1.rideAutomationUUID
    )
    private lazy var central = CBCentralManager(
        delegate: self,
        queue: .main,
        options: [
            CBCentralManagerOptionRestoreIdentifierKey:
                "com.openbikecomputer.watch.direct-ble.v1",
        ]
    )

    private var demand = WatchRideDemandStateV1()
    private var selectionFailedClosed = false
    private(set) var selectedBikeComputerEnvelope:
        WatchSelectedBikeComputerV1?
    private var credentials: [WatchControllerCredentialV1] = []
    private var credential: WatchControllerCredentialV1?
    private var peripheral: CBPeripheral?
    private var restoredPeripherals: [CBPeripheral] = []
    // Retrieval is a hint. Only a new authenticated session validates it.
    private var requiresFreshAdvertisement = false
    private var attemptingCachedConnection = false
    private var authCharacteristic: CBCharacteristic?
    private var navigationCharacteristic: CBCharacteristic?
    private var routeCharacteristic: CBCharacteristic?
    private var gpsCharacteristic: CBCharacteristic?
    private var workoutCharacteristic: CBCharacteristic?
    private var rideAutomationCharacteristic: CBCharacteristic?
    private var authentication: WatchScopedAuthenticationV1?
    private var challenge: WatchScopedAuthenticationChallengeV1?
    private var protectedSession: WatchAuthenticatedBLESessionV1?
    private var capabilities: WatchDeviceCapabilitiesV1?
    private var connectionGeneration: UInt64 = 0
    private static let diagnosticsProcessID = UUID()
    private var transportAttemptID = UUID()
    private var transportDiagnosticSequence: UInt32 = 0
    private var transportStateMachine = RideBLETransportStateMachineV1(
        role: .scopedWatch
    )
    private var queue = WatchBLEOutboundQueueV1(capacity: 32)
    private var activeWriteGroup: WatchBLEOutboundGroupV1?
    private var activeWriteIndex = 0
    private var pendingApplicationAckGroup: WatchBLEOutboundGroupV1?
    private var bufferedApplicationAcknowledgement:
        RideBLEApplicationAcknowledgementV1?
    private var applicationAckRetryCount = 0
    private var applicationAckWatchdogTask: Task<Void, Never>?
    private var applicationAckStartedAtUptime: TimeInterval?
    private var nextOutboundStateGeneration: UInt32 = 0
    private var writeWithResponseInFlight = false
    private struct PendingATTWrite {
        let writeID: UInt64
        let peripheralID: UUID
        let connectionGeneration: UInt64
        let characteristicID: CBUUID
        let startedAtUptime: TimeInterval
    }
    private var nextWriteID: UInt64 = 0
    private var pendingATTWrite: PendingATTWrite?
    private var writerWatchdogTask: Task<Void, Never>?
    private var withoutResponseWatchdogTask: Task<Void, Never>?
    private var heartbeatTimer: Timer?
    private var reconnectTask: Task<Void, Never>?
    private var operationTimeoutTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    private var disconnectingForBusyLease = false
    // The reducer owns shutdown progress. This is only the immutable identity
    // of the handoff being retired, not another lifecycle/readiness flag.
    private var stoppingPhonePreparation: (deviceID: String, preparationID: UUID)?
    private var gracefulStopPending: Bool {
        transportStateMachine.phase == .stopping
    }
    private var recoveryCancellationTask: Task<Void, Never>?
    private var leaseReleaseAckTask: Task<Void, Never>?
    private var latestWorkoutFrames: WorkoutDeviceFrames?
    private var workoutZoneSequence: UInt32 = 0
    private var navigationGPSClock = RideGPSSampleClockCache()
    private var workoutGPSClock = RideGPSSampleClockCache()
    private var lastDispatchedRouteWindow: Data?
    private var latestWorkoutGPS: WorkoutDeviceGPSUpdate?
    private var latestWorkoutMotion: WorkoutDeviceMotionUpdate?
    private var lastDispatchedWorkoutMotion: RideBLEMotionDispatch?
    // Firmware treats Starting after a finished session as a new session even
    // when the random token collides. Motion enqueued before a finished workout
    // was cleared belongs to that session and must not seed the next baseline.
    private var workoutMotionClearedUptime: TimeInterval = -.infinity
    private var workoutPairGeneration: UInt8 = 0
    private var latestLocation: NavigationLocationSampleV1?
    private var latestNavigationSnapshot: NavigationSnapshotV1?
    private var lastDispatchedNavigationSnapshot: NavigationSnapshotV1?
    private var latestRouteWindow = Data()
    private var preparedPhoneDeviceID: String?
    private var preparedPhonePreparationID: UUID?
    private var phonePreparationAccepted = false
    // Stable preparation IDs bind releases. A new request ID owns each reply.
    private var pendingPreparationRequestID: UUID?
    private var phonePreparationReleasePending = false
    private var phonePreparationAttempt = 0
    private var phonePreparationRetryTask: Task<Void, Never>?
    private static let preparationSilenceLimit = 2
    private var unansweredPreparations = 0
    private var phonePreparationResponseTimeoutTask: Task<Void, Never>?
    private var phonePreparationRestorationGate =
        WatchDirectRidePreparationRestorationGateV1(
            restoredOperation: nil
        )
    private var initialDemandRestorationCompleted = false
    // Restoration reported while a graceful stop drains. The stop finalizer
    // completes it; otherwise later phone reconciliations would never run.
    private var initialDemandRestorationDeferred = false
    private var pendingPhonePreparationReconciliation:
        WatchDirectRideReconciliationRequestV1?
    private let pendingPhonePreparationReconciliationKey =
        "watchBLE.pendingPhonePreparationReconciliation.v1"
    // Set after this Watch handed the link back to iPhone navigation, until
    // the phone accepts a later preparation, demand ends or the selection
    // changes. While deferring, demand and preparation retries continue but
    // the Watch neither scans nor connects; otherwise it would race the phone
    // for the advertising Bicino. A phone that stops answering suspends the
    // hold so the ride is not stranded; its next `phone_navigation_active`
    // answer restores it and returns a link won in the meantime. Persisted,
    // so a relaunch mid-ride does not race the phone either; restoration
    // without recovered demand clears it.
    private enum PhoneNavigationHandback: String { case deferring, suspended }
    private var phoneNavigationHandback: PhoneNavigationHandback? {
        didSet {
            guard phoneNavigationHandback != oldValue else { return }
            if let phoneNavigationHandback {
                defaults.set(
                    phoneNavigationHandback.rawValue,
                    forKey: phoneNavigationHandbackKey
                )
            } else {
                defaults.removeObject(forKey: phoneNavigationHandbackKey)
            }
        }
    }
    private let phoneNavigationHandbackKey =
        "watchDeviceLink.phoneNavigationHandback.v1"
    // What the phone's latest busy answer said keeps the Bicino, for the
    // message only. Earlier iPhone builds name nothing, which reads as
    // navigation, as before.
    private var phoneBusyActivity: WatchDirectRidePhoneActivityV1?
    private var phoneBusyMessage: String {
        phoneBusyActivity == .recording
            ? String(localized: "Bicino is recording a ride on iPhone")
            : String(localized: "Bicino is controlled by iPhone navigation")
    }
    // While deferring, only the retry backoff may ask the phone again. Each
    // workout snapshot would otherwise resubmit about once a second.
    private var deferredPreparationRetryDue = false

    private let peripheralMapKey =
        "watchDeviceLink.peripheralByDeviceID.v1"
    private let selectedBikeComputerKey =
        "watchDeviceLink.selectedBikeComputer.v1"
    private let directRidePreparationIntentKey =
        "watchDeviceLink.directRidePreparationIntent.v1"

    init(
        credentialStore: WatchControllerCredentialStore,
        defaults: UserDefaults = .standard,
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.credentialStore = credentialStore
        self.defaults = defaults
        self.sleep = sleep
        if let data = defaults.data(forKey: selectedBikeComputerKey) {
            selectedBikeComputerEnvelope = try?
                WatchSelectedBikeComputerV1.decode(data)
        }
        if let data = defaults.data(forKey: directRidePreparationIntentKey),
           let intent = try?
                WatchDirectRidePreparationIntentV1.decode(data) {
            preparedPhoneDeviceID = intent.deviceID
            preparedPhonePreparationID = intent.preparationID
            phonePreparationReleasePending = intent.operation == .release
            phonePreparationRestorationGate = .init(
                restoredOperation: intent.operation
            )
        }
        if let data = defaults.data(
            forKey: pendingPhonePreparationReconciliationKey
        ) {
            pendingPhonePreparationReconciliation = try?
                WatchDirectRideReconciliationRequestV1.decode(data)
        }
        phoneNavigationHandback = defaults.string(
            forKey: phoneNavigationHandbackKey
        ).flatMap(PhoneNavigationHandback.init(rawValue:))
        super.init()
    }

    func receiveApplicationContext(_ context: [String: Any]) {
        guard let data = context[
            WatchSelectedBikeComputerV1.applicationContextKey
        ] as? Data else { return }
        let incoming: WatchSelectedBikeComputerV1
        do {
            incoming = try WatchSelectedBikeComputerV1.decode(data)
        } catch {
            failClosedSelection(String(localized: "Selected Bicino sync is invalid"))
            return
        }
        if let current = selectedBikeComputerEnvelope {
            if incoming.revision < current.revision { return }
            if incoming.revision == current.revision {
                guard incoming == current else {
                    failClosedSelection(
                        String(localized: "Selected Bicino sync conflicts")
                    )
                    return
                }
                if !selectionFailedClosed { return }
            }
        }

        // A first explicit clear must retire a legacy single-credential
        // connection. A valid correction can also restore the same device
        // after failClosedSelection tore down the transport.
        let previous = selectedBikeComputerEnvelope
        let recovering = selectionFailedClosed
        selectionFailedClosed = false
        if recovering { lastError = nil }
        selectedBikeComputerEnvelope = incoming
        defaults.set(data, forKey: selectedBikeComputerKey)
        if let previous, previous.deviceID == incoming.deviceID, !recovering { return }
        defer { completeDeferredRestorationIfNeeded() }

        releasePhonePreparationIfNeeded()
        if previous?.deviceID != nil || incoming.deviceID == nil {
            discardUndeliverableReleases()
        }
        phoneNavigationHandback = nil

        let canRetainReadySession = transportStateMachine.isReady &&
            incoming.deviceID != nil && credential?.deviceID == incoming.deviceID
        if !canRetainReadySession {
            if state == .scanning { central.stopScan() }
            reconnectTask?.cancel()
            reconnectTask = nil
            operationTimeoutTask?.cancel()
            operationTimeoutTask = nil
            heartbeatTimer?.invalidate()
            heartbeatTimer = nil
            if transportStateMachine.isReady {
                writeProtectedAuth("LEASE_RELEASE")
            }
            if let peripheral {
                central.cancelPeripheralConnection(peripheral)
            }
            connectionGeneration &+= 1
            resetTransport(keepingPeripheral: false)
        }
        credentials = eligibleCredentials(from: credentials)
        if canRetainReadySession { requestPhonePreparationIfNeeded() }
        guard hasDemand else {
            if !canRetainReadySession { state = .idle }
            return
        }
        guard !canRetainReadySession else { return }
        state = .idle
        beginIfNeeded()
    }

    func setDemand(navigation: Bool, workout: Bool) {
        demand.setNavigationActive(navigation)
        demand.setWorkoutActive(workout)
        reconcileDemand()
    }

    func setNavigationDemand(_ active: Bool) {
        demand.setNavigationActive(active)
        reconcileDemand()
    }

    func setWorkoutDemand(_ active: Bool) {
        demand.setWorkoutActive(active)
        reconcileDemand()
    }

    /// Reconciles an enrollment promotion or revocation delivered over the
    /// durable phone/Watch control channel. In particular, a revoked active
    /// credential must not remain usable merely because its BLE session was
    /// already authenticated before Keychain deletion.
    func controllerCredentialsDidChange() {
        defer { completeDeferredRestorationIfNeeded() }
        let refreshed: [WatchControllerCredentialV1]
        do {
            refreshed = try credentialStore.allActiveCredentials()
        } catch {
            // Do not use stale eligibility for a retry during a store failure.
            credentials = []
            releasePhonePreparationIfNeeded()
            fail(String(localized: "Watch credential could not be read"))
            return
        }

        let refreshedIdentities = Set(refreshed.map {
            CredentialIdentity(
                deviceID: $0.deviceID,
                controllerID: $0.controllerID
            )
        })
        let removedDeviceIDs = credentials.compactMap { saved -> String? in
            let identity = CredentialIdentity(
                deviceID: saved.deviceID,
                controllerID: saved.controllerID
            )
            return refreshedIdentities.contains(identity)
                ? nil
                : saved.deviceID
        }
        credentials = eligibleCredentials(from: refreshed)
        if !removedDeviceIDs.isEmpty {
            var map = peripheralMap()
            for deviceID in removedDeviceIDs {
                map.removeValue(forKey: deviceID)
            }
            defaults.set(map, forKey: peripheralMapKey)
        }

        let activeWasRevoked = credential.map { active in
            !refreshedIdentities.contains(CredentialIdentity(
                deviceID: active.deviceID,
                controllerID: active.controllerID
            ))
        } ?? false
        if activeWasRevoked {
            reconnectTask?.cancel()
            reconnectTask = nil
            operationTimeoutTask?.cancel()
            operationTimeoutTask = nil
            heartbeatTimer?.invalidate()
            heartbeatTimer = nil
            if transportStateMachine.isReady {
                writeProtectedAuth("LEASE_RELEASE")
            }
            if let peripheral {
                central.cancelPeripheralConnection(peripheral)
            }
            connectionGeneration &+= 1
            resetTransport(keepingPeripheral: false)
            state = refreshed.isEmpty
                ? .notEnrolled
                : .failed(String(localized: "Watch controller enrollment changed"))
        }

        guard hasDemand else { return }
        if credentials.isEmpty {
            if state == .scanning {
                central.stopScan()
                operationTimeoutTask?.cancel()
            }
            relinquishIneligiblePreparation()
            state = .notEnrolled
        } else if !transportStateMachine.isReady {
            beginIfNeeded()
        }
    }

    private func reconcileDemand() {
        guard !gracefulStopPending else { return }
        if demand.navigationActive, capabilities?.supportsDeviceLanguage == false {
            lastError = String(localized: "Bicino firmware does not support Watch navigation")
        }
        guard hasDemand else {
            phoneNavigationHandback = nil
            stop()
            return
        }
        if transportStateMachine.phase != .idle || state == .scanning {
            requestPhonePreparationIfNeeded()
        }
        beginIfNeeded()
    }

    func directRidePreparationDidRespond(
        request: WatchDirectRidePreparationRequestV1,
        response: WatchDirectRidePreparationResponseV1
    ) {
        guard !gracefulStopPending, !phonePreparationReleasePending,
              request.operation == .prepare,
              pendingPreparationRequestID == request.requestID,
              request.deviceID == preparedPhoneDeviceID,
              request.preparationID == preparedPhonePreparationID,
              request.requestID == response.requestID,
              request.deviceID == selectedBikeComputerEnvelope?.deviceID,
              hasDemand else { return }
        phonePreparationResponseTimeoutTask?.cancel()
        phonePreparationResponseTimeoutTask = nil
        pendingPreparationRequestID = nil
        unansweredPreparations = 0
        if response.accepted {
            phonePreparationAccepted = true
            phonePreparationAttempt = 0
            phonePreparationRetryTask?.cancel()
            phonePreparationRetryTask = nil
            phoneBusyActivity = nil
            // Phone navigation ended and the phone yielded the Bicino.
            let wasDeferring = phoneNavigationHandback == .deferring
            phoneNavigationHandback = nil
            if wasDeferring {
                if state == .busy { state = .idle }
                beginIfNeeded()
            }
            return
        }
        phonePreparationAccepted = false
        if response.errorCode == WatchDirectRidePreparationResponseV1.phoneBusyCode {
            phoneBusyActivity = response.phoneActivity
        }
        if phoneNavigationHandback != nil,
           response.errorCode == WatchDirectRidePreparationResponseV1.phoneBusyCode {
            // The phone still keeps the Bicino after it stopped answering,
            // for navigation or for its own recording (`phoneActivity`; earlier
            // iPhone builds leave it out). Either way restore the hold, and
            // return a link this ride won in the meantime. Before ride
            // restoration a relaunched Watch keeps its link: the phone may be
            // answering for its own workout recovery.
            if !transportStateMachine.isReady {
                phoneNavigationHandback = .deferring
            } else if initialDemandRestorationCompleted {
                deferToPhoneNavigation()
                return
            }
        }
        // Outside a handback the phone reports the same code while its own
        // workout recording or recovery blocks a handoff, so a rejection
        // alone is no reason to drop an established link.
        guard !transportStateMachine.isReady else { return }
        let message: String
        switch response.errorCode {
        case WatchDirectRidePreparationResponseV1.phoneBusyCode:
            message = phoneBusyMessage
        case "device_transfer_active":
            message = String(localized: "Bicino is busy transferring data from iPhone")
        case "device_admin_active":
            message = String(localized: "Bicino setup is active on iPhone")
        case "different_device":
            message = String(localized: "Select the same Bicino on iPhone")
        default:
            message = String(localized: "Bicino is controlled by iPhone")
        }
        // A negative handoff retires the platform connection through the same
        // cancellation boundary as any other failed attempt. A timer cannot
        // invalidate CoreBluetooth's outstanding callbacks. Without a
        // peripheral no disconnect callback will consume the busy marker.
        disconnectingForBusyLease = peripheral != nil
        fail(message, reason: .leaseBusy)
        state = .busy
        // A held ride waits for the preparation backoff, not the reconnect
        // timer as well; both reach 30 s and would add up.
        if phoneNavigationHandback == .deferring {
            schedulePhonePreparationRetry()
        }
    }

    func directRidePreparationSubmissionDidFail(
        request: WatchDirectRidePreparationRequestV1
    ) {
        guard !gracefulStopPending, !phonePreparationReleasePending,
              request.operation == .prepare,
              pendingPreparationRequestID == request.requestID,
              request.deviceID == preparedPhoneDeviceID,
              request.preparationID == preparedPhonePreparationID,
              hasDemand else { return }
        phonePreparationResponseTimeoutTask?.cancel()
        phonePreparationResponseTimeoutTask = nil
        pendingPreparationRequestID = nil
        phonePreparationAccepted = false
        suspendPhoneNavigationDeferral()
        schedulePhonePreparationRetry()
    }

    func directRidePreparationAvailabilityDidChange() {
        guard !gracefulStopPending else { return }
        reconcilePendingPhonePreparationRequest()
        if hasDemand {
            // Reachability changed: ask now, so a held ride learns at once
            // that the phone is gone (or back) instead of after its backoff.
            deferredPreparationRetryDue = true
            reconcileDemand()
        } else if phonePreparationReleasePending {
            releasePhonePreparationIfNeeded()
        }
    }

    func completeInitialDemandRestoration() {
        guard !gracefulStopPending else {
            // Recovery reports once. The stop finalizer completes this after
            // the old link is gone instead of dropping it for the process.
            initialDemandRestorationDeferred = true
            return
        }
        initialDemandRestorationDeferred = false
        initialDemandRestorationCompleted = true
        switch phonePreparationRestorationGate.complete(
            hasRecoveredDemand: hasDemand
        ) {
        case .retain:
            requestPhonePreparationIfNeeded()
        case .release:
            releasePhonePreparationIfNeeded()
        case .none:
            break
        }
        // A hold persisted by a ride that did not survive the relaunch.
        if !hasDemand { phoneNavigationHandback = nil }
        reconcilePendingPhonePreparationRequest()
    }

    /// Every way a graceful stop ends, including a reset that abandons it,
    /// finishes the restoration it deferred.
    private func completeDeferredRestorationIfNeeded() {
        guard initialDemandRestorationDeferred, !gracefulStopPending else {
            return
        }
        completeInitialDemandRestoration()
    }

    func requestPhonePreparationReconciliation(
        _ request: WatchDirectRideReconciliationRequestV1
    ) {
        guard (try? request.validated()) != nil else { return }
        // Copies arrive by two WatchConnectivity paths in either order. For
        // the same handoff, an idle release asks for less than a pending
        // navigation handback and must not replace it.
        if let pending = pendingPhonePreparationReconciliation,
           pending.deviceID == request.deviceID,
           pending.preparationID == request.preparationID,
           pending.purpose == .phoneNavigation,
           request.purpose == .releaseWhenIdle {
            reconcilePendingPhonePreparationRequest()
            return
        }
        pendingPhonePreparationReconciliation = request
        if let data = try? request.encoded() {
            defaults.set(
                data,
                forKey: pendingPhonePreparationReconciliationKey
            )
        }
        reconcilePendingPhonePreparationRequest()
    }

    func updateNavigation(
        location: NavigationLocationSampleV1,
        snapshot: NavigationSnapshotV1
    ) {
        latestLocation = location
        _ = navigationGPSClock.sample(location.timestamp)
        latestNavigationSnapshot = snapshot
        latestRouteWindow = snapshot.routeWindow
        guard transportStateMachine.isReady else { return }
        enqueueLiveNavigation(
            location: location,
            snapshot: snapshot
        )
    }

    func clearNavigation() {
        latestLocation = nil
        latestNavigationSnapshot = nil
        lastDispatchedNavigationSnapshot = nil
        latestRouteWindow = Data()
        guard transportStateMachine.isReady else { return }
        // These snapshots predate the clear. Leave an already dispatched
        // group to finish, but never replay queued navigation after the clear.
        queue.removeReplaceableGroups(coalescingKeys: ["route", "maneuver", "gps"])
        _ = enqueueGroup(
            priority: .control,
            disposition: .critical,
            applicationCommandType: .navigationClear,
            coalescingKey: "navigation-state",
            writes: [
                .init(target: .route, payload: Data()),
                .init(
                    target: .navigation,
                    payload: WatchRidePacketEncoderV1.maneuver(nil)
                ),
            ]
        )
        enqueueWorkoutGPSIfNeeded()
        drainQueue()
    }

    func endNavigationDemandAfterClearing() {
        demand.beginNavigationRelease()
        clearNavigation()
        finishPendingReleasesIfPossible()
        reconcileDemand()
    }

    func updateWorkout(
        _ frames: WorkoutDeviceFrames,
        gps: WorkoutDeviceGPSUpdate?,
        motion: WorkoutDeviceMotionUpdate?
    ) {
        latestWorkoutFrames = frames
        latestWorkoutGPS = gps
        if let gps { _ = workoutGPSClock.sample(gps.capturedAt) }
        latestWorkoutMotion = motion
        guard transportStateMachine.isReady else { return }
        enqueueWorkoutFrames(frames)
        enqueueWorkoutMotionIfNeeded()
        enqueueWorkoutGPSIfNeeded()
        drainQueue()
    }

    func clearWorkout(_ frames: WorkoutDeviceFrames) {
        latestWorkoutFrames = frames
        latestWorkoutGPS = nil
        latestWorkoutMotion = nil
        lastDispatchedWorkoutMotion = nil
        workoutMotionClearedUptime = ProcessInfo.processInfo.systemUptime
        queue.removeReplaceableGroups(coalescingKeys: ["workout-motion"])
        guard transportStateMachine.isReady else { return }
        enqueueWorkoutFrames(frames)
        drainQueue()
    }

    @discardableResult
    func sendRideAutomationFrame(_ frame: RideAutomationFrame) -> Bool {
        guard transportStateMachine.isReady,
              capabilities?.supportsRideAutomation == true,
              let payload = frame.encoded(),
              let transport = WatchRideAutomationTransportV1.outbound(
                frame: payload,
                nativeCharacteristicAvailable:
                    rideAutomationCharacteristic != nil
              ) else {
            return false
        }
        guard enqueueGroup(
            priority: .control,
            disposition: .critical,
            coalescingKey: frame.kind == .resynchronize ||
                frame.kind == .configuration
                ? "ride-automation-\(frame.kind.rawValue)" : nil,
            writes: [.init(
                target: transport.target,
                payload: transport.payload
            )]
        ) else {
            return false
        }
        drainQueue()
        return true
    }

    func endWorkoutDemandAfterSending(_ frames: WorkoutDeviceFrames) {
        demand.beginWorkoutRelease()
        clearWorkout(frames)
        finishPendingReleasesIfPossible()
        reconcileDemand()
    }

    private var hasDemand: Bool {
        demand.requiresConnection
    }

    private struct CredentialIdentity: Hashable {
        let deviceID: String
        let controllerID: Data
    }

    private func beginIfNeeded() {
        guard hasDemand, !transportStateMachine.isReady,
              !gracefulStopPending,
              transportStateMachine.phase != .recovering else { return }
        switch state {
        case .scanning, .connecting, .discovering, .authenticating,
                .claimingLease:
            return
        default:
            break
        }
        do {
            credentials = eligibleCredentials(
                from: try credentialStore.allActiveCredentials()
            )
        } catch {
            credentials = []
            releasePhonePreparationIfNeeded()
            fail(String(localized: "Watch credential could not be read"))
            return
        }
        guard !credentials.isEmpty else {
            relinquishIneligiblePreparation()
            state = .notEnrolled
            return
        }
        requestPhonePreparationIfNeeded(force: state == .busy)
        guard !phonePreparationReleasePending else {
            let message = String(localized: "Previous iPhone handoff is pending. Open Bicino on iPhone and Watch.")
            lastError = message
            state = .failed(message)
            return
        }
        _ = central
        guard central.state == .poweredOn else {
            state = .bluetoothUnavailable
            return
        }
        guard phoneNavigationHandback != .deferring else {
            // The phone's answer to the retried preparation, not a scan,
            // decides when this ride may take the Bicino back.
            lastError = phoneBusyMessage
            state = .busy
            return
        }
        if !requiresFreshAdvertisement && connectRetrievedPeripheral() { return }
        startScan()
    }

    private func connectRetrievedPeripheral() -> Bool {
        let saved = peripheralMap()
        let candidates = credentials.compactMap { credential -> UUID? in
            guard let value = saved[credential.deviceID] else { return nil }
            return UUID(uuidString: value)
        }
        guard !candidates.isEmpty,
              let retrieved = central.retrievePeripherals(
                withIdentifiers: candidates
              ).first,
              let matchedCredential = credentials.first(where: {
                  saved[$0.deviceID] == retrieved.identifier.uuidString
              }) else {
            return false
        }
        // Retrieval can also return a retained session after a process wake.
        connect(retrieved, credential: matchedCredential, cached: true,
                restored: retrieved.state != .disconnected)
        return true
    }

    private func eligibleCredentials(
        from allCredentials: [WatchControllerCredentialV1]
    ) -> [WatchControllerCredentialV1] {
        guard !selectionFailedClosed else { return [] }
        guard let selectedBikeComputerEnvelope else {
            // Backward compatibility while an older paired iPhone has not yet
            // published the versioned selected-device field. A single
            // credential is unambiguous; multiple credentials fail closed.
            return allCredentials.count == 1 ? allCredentials : []
        }
        return allCredentials.filter(selectedBikeComputerEnvelope.selects)
    }

    private func discardUndeliverableReleases() {
        // A terminal frame belongs only to the previous selection. Keep any
        // live workout or guidance for resynchronization after enrollment.
        if demand.workoutReleasePending { latestWorkoutFrames = nil }
        demand.completePendingReleases()
    }

    private func relinquishIneligiblePreparation() {
        discardUndeliverableReleases()
        releasePhonePreparationIfNeeded()
        if !hasDemand { phoneNavigationHandback = nil }
    }

    private func requestPhonePreparationIfNeeded(force: Bool = false) {
        guard !gracefulStopPending, hasDemand,
              let deviceID = selectedBikeComputerEnvelope?.deviceID else {
            return
        }
        if phonePreparationReleasePending {
            // Never overwrite an unsent old release: a crash could otherwise
            // leave the phone suppressing its old identity while the Watch
            // only remembers the successor. Submitted also covers the existing
            // durable local release outbox; phone reachability is not required.
            guard releasePhonePreparationIfNeeded() else { return }
        }
        // Selection can reach the Watch before enrollment or after revocation.
        guard credentials.contains(where: { $0.deviceID == deviceID }),
              force || !phonePreparationAccepted || preparedPhoneDeviceID != deviceID,
              pendingPreparationRequestID == nil else { return }
        if preparedPhoneDeviceID != deviceID {
            guard releasePhonePreparationIfNeeded() else { return }
            preparedPhoneDeviceID = deviceID
            unansweredPreparations = 0
            preparedPhonePreparationID = UUID()
            phonePreparationAccepted = false
            pendingPreparationRequestID = nil
            phonePreparationReleasePending = false
            phonePreparationAttempt = 0
            persistPhonePreparationIntent(operation: .prepare)
        }
        guard let preparationID = preparedPhonePreparationID,
              !phonePreparationReleasePending else { return }
        // The phone keeps rejecting until its navigation ends, which may take
        // hours. Ask again on the backoff (at most every 30 s) rather than
        // after every workout snapshot. A fresh preparation asks at once.
        if phoneNavigationHandback == .deferring, phonePreparationAttempt > 0,
           !deferredPreparationRetryDue {
            schedulePhonePreparationRetry()
            return
        }
        deferredPreparationRetryDue = false
        phonePreparationRetryTask?.cancel()
        phonePreparationRetryTask = nil
        phonePreparationAttempt = min(phonePreparationAttempt + 1, 6)
        let requestID = UUID()
        pendingPreparationRequestID = requestID
        let disposition = onDirectRidePreparationChange?(
            .prepare,
            deviceID,
            preparationID,
            requestID
        ) ?? .transportUnavailable
        guard pendingPreparationRequestID == requestID else { return }
        switch disposition {
        case .submitted:
            startPhonePreparationResponseTimeout(requestID: requestID)
        case .activationPending:
            // This Watch's own session is still activating, typically right
            // after a relaunch; completion asks again. The phone is not gone.
            pendingPreparationRequestID = nil
            schedulePhonePreparationRetry()
        case .transportUnavailable, .counterpartUnreachable, .encodingFailed:
            pendingPreparationRequestID = nil
            suspendPhoneNavigationDeferral()
            schedulePhonePreparationRetry()
        }
    }

    @discardableResult
    private func releasePhonePreparationIfNeeded() -> Bool {
        guard let deviceID = preparedPhoneDeviceID,
              let preparationID = preparedPhonePreparationID else {
            return true
        }
        phonePreparationRetryTask?.cancel()
        phonePreparationRetryTask = nil
        phonePreparationResponseTimeoutTask?.cancel()
        phonePreparationResponseTimeoutTask = nil
        pendingPreparationRequestID = nil
        phonePreparationAccepted = false
        unansweredPreparations = 0
        phonePreparationReleasePending = true
        persistPhonePreparationIntent(operation: .release)
        let disposition = onDirectRidePreparationChange?(
            .release,
            deviceID,
            preparationID,
            UUID()
        ) ?? .transportUnavailable
        guard disposition == .submitted else {
            phonePreparationAttempt = min(phonePreparationAttempt + 1, 6)
            schedulePhonePreparationRetry()
            return false
        }
        clearPendingPhonePreparationReconciliation(
            deviceID: deviceID,
            preparationID: preparationID
        )
        preparedPhoneDeviceID = nil
        preparedPhonePreparationID = nil
        phonePreparationReleasePending = false
        phonePreparationAttempt = 0
        defaults.removeObject(forKey: directRidePreparationIntentKey)
        return true
    }

    private func reconcilePendingPhonePreparationRequest() {
        guard initialDemandRestorationCompleted,
              let request = pendingPhonePreparationReconciliation else {
            return
        }
        let matchesCurrentPreparation =
            preparedPhoneDeviceID == request.deviceID &&
            preparedPhonePreparationID == request.preparationID
        guard matchesCurrentPreparation else {
            let disposition = onDirectRidePreparationChange?(
                .release,
                request.deviceID,
                request.preparationID,
                UUID()
            ) ?? .transportUnavailable
            if disposition == .submitted {
                clearPendingPhonePreparationReconciliation(
                    deviceID: request.deviceID,
                    preparationID: request.preparationID
                )
            }
            return
        }
        if request.purpose == .phoneNavigation, hasDemand {
            phoneBusyActivity = .navigation
            deferToPhoneNavigation()
            return
        }
        guard !hasDemand else { return }
        if transportStateMachine.phase == .idle {
            _ = releasePhonePreparationIfNeeded()
        } else {
            reconcileDemand()
        }
    }

    /// Returns the single Bicino link to iPhone navigation without ending the
    /// ride. Stopping releases the exact current handoff, so the phone
    /// reconnects and relays the workout. Retained demand then asks for a
    /// successor preparation, which the phone rejects until navigation ends.
    private func deferToPhoneNavigation() {
        phoneNavigationHandback = .deferring
        // A shutdown already in progress reconciles demand when it finishes.
        guard !gracefulStopPending else { return }
        stop()
        if !gracefulStopPending, hasDemand { reconcileDemand() }
    }

    /// Without an answering phone a held ride could never reach the Bicino.
    /// The handback stays remembered, so the next navigation answer restores it.
    private func suspendPhoneNavigationDeferral() {
        if phoneNavigationHandback == .deferring {
            phoneNavigationHandback = .suspended
        }
    }

    private func clearPendingPhonePreparationReconciliation(
        deviceID: String,
        preparationID: UUID
    ) {
        guard pendingPhonePreparationReconciliation?.deviceID == deviceID,
              pendingPhonePreparationReconciliation?.preparationID ==
                preparationID else { return }
        pendingPhonePreparationReconciliation = nil
        defaults.removeObject(
            forKey: pendingPhonePreparationReconciliationKey
        )
    }

    private func persistPhonePreparationIntent(
        operation: WatchDirectRidePreparationOperationV1
    ) {
        guard let deviceID = preparedPhoneDeviceID,
              let preparationID = preparedPhonePreparationID,
              let intent = try? WatchDirectRidePreparationIntentV1(
                preparationID: preparationID,
                operation: operation,
                deviceID: deviceID
              ), let data = try? intent.encoded() else { return }
        defaults.set(data, forKey: directRidePreparationIntentKey)
    }

    private func startPhonePreparationResponseTimeout(requestID: UUID) {
        phonePreparationResponseTimeoutTask?.cancel()
        let deviceID = preparedPhoneDeviceID
        let preparationID = preparedPhonePreparationID
        phonePreparationResponseTimeoutTask = Task { [weak self, sleep] in
            try? await sleep(.seconds(
                WatchDirectRidePreparationRetryPolicyV1
                    .responseTimeoutSeconds
            ))
            guard !Task.isCancelled, let self,
                  self.hasDemand,
                  self.preparedPhoneDeviceID == deviceID,
                  self.preparedPhonePreparationID == preparationID,
                  self.pendingPreparationRequestID == requestID else { return }
            self.phonePreparationResponseTimeoutTask = nil
            self.pendingPreparationRequestID = nil
            // Ignore a single delayed reply. Repeated silence allows a BLE
            // attempt, still gated by authentication and the writer lease.
            self.unansweredPreparations = min(Self.preparationSilenceLimit,
                                               self.unansweredPreparations + 1)
            if self.unansweredPreparations == Self.preparationSilenceLimit,
               self.phoneNavigationHandback == .deferring {
                self.recordTransportDiagnostic(kind: .recovery, reason: "phonePreparationTimeout")
                self.suspendPhoneNavigationDeferral()
            }
            self.schedulePhonePreparationRetry()
        }
    }

    private func schedulePhonePreparationRetry() {
        guard hasDemand || phonePreparationReleasePending, !gracefulStopPending,
              !phonePreparationAccepted || phonePreparationReleasePending,
              phonePreparationRetryTask == nil else { return }
        let deviceID = preparedPhoneDeviceID
        let preparationID = preparedPhonePreparationID
        let delay = WatchDirectRidePreparationRetryPolicyV1.delaySeconds(
            afterAttempt: phonePreparationAttempt
        )
        phonePreparationRetryTask = Task { [weak self, sleep] in
            try? await sleep(.seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.phonePreparationRetryTask = nil
            guard self.hasDemand || self.phonePreparationReleasePending,
                  self.preparedPhoneDeviceID == deviceID,
                  self.preparedPhonePreparationID == preparationID else {
                return
            }
            if !self.hasDemand {
                self.releasePhonePreparationIfNeeded()
                return
            }
            self.deferredPreparationRetryDue = true
            self.reconcileDemand()
        }
    }

    private func failClosedSelection(_ message: String) {
        selectionFailedClosed = true
        lastError = message
        reconnectTask?.cancel()
        reconnectTask = nil
        operationTimeoutTask?.cancel()
        operationTimeoutTask = nil
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        if state == .scanning { central.stopScan() }
        if transportStateMachine.isReady {
            writeProtectedAuth("LEASE_RELEASE")
        }
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        connectionGeneration &+= 1
        resetTransport(keepingPeripheral: false)
        credentials = []
        releasePhonePreparationIfNeeded()
        phoneNavigationHandback = nil
        state = .failed(message)
        completeDeferredRestorationIfNeeded()
    }

    private func startScan() {
        guard hasDemand, central.state == .poweredOn else { return }
        state = .scanning
        central.scanForPeripherals(
            withServices: [serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        startOperationTimeout(generation: connectionGeneration)
    }

    private func connect(
        _ candidate: CBPeripheral,
        credential: WatchControllerCredentialV1,
        cached: Bool = false,
        restored: Bool = false
    ) {
        guard hasDemand, !phonePreparationReleasePending,
              phoneNavigationHandback != .deferring,
              transportStateMachine.phase == .idle else { return }
        central.stopScan()
        resetTransport(keepingPeripheral: false)
        connectionGeneration &+= 1
        transportAttemptID = UUID()
        transportDiagnosticSequence = 0
        _ = reduceTransport(.beginConnection)
        self.credential = credential
        peripheral = candidate
        candidate.delegate = self
        state = .connecting
        attemptingCachedConnection = cached
        if restored && candidate.state != .connecting {
            // Process-local keys and counters died with the old process. The
            // single-link peripheral advertises again only after session reset.
            requiresFreshAdvertisement = true
            _ = reduceTransport(.failed(generation: transportStateMachine.generation,
                                        reason: .connectionFailed))
            armRecoveryCancellationDeadline()
            if candidate.state != .disconnecting { central.cancelPeripheralConnection(candidate) }
            return
        }
        if !restored { central.connect(candidate) }
        startOperationTimeout(generation: connectionGeneration)
    }

    private func stop() {
        guard !gracefulStopPending else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        operationTimeoutTask?.cancel()
        operationTimeoutTask = nil
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        disconnectingForBusyLease = false
        // Demand is orthogonal to the transport: never erase a successor ride.
        if let deviceID = preparedPhoneDeviceID,
           let preparationID = preparedPhonePreparationID {
            stoppingPhonePreparation = (deviceID, preparationID)
        }
        let canReleaseLease = transportStateMachine.isReady &&
            protectedSession != nil
        if transportStateMachine.phase == .idle {
            central.stopScan()
            releaseStoppingPhonePreparation()
            state = .idle
            lastError = nil
            return
        }
        _ = reduceTransport(.stopRequested(
            generation: transportStateMachine.generation
        ))
        state = .stopping
        central.stopScan()
        if canReleaseLease {
            // Existing groups, including their application ACK, precede release.
            // New snapshots stay in retained logical state until the next link.
            drainQueue()
        } else {
            completeStop()
        }
    }

    private func beginLeaseReleaseAfterDraining() {
        guard gracefulStopPending,
              transportStateMachine.shutdownPhase == .draining,
              queue.isEmpty, activeWriteGroup == nil,
              pendingApplicationAckGroup == nil,
              !writeWithResponseInFlight else { return }
        _ = reduceTransport(.stopWritesDrained(
            generation: transportStateMachine.generation
        ))
        armStopDeadline(waitingForDisconnect: false)
        writeProtectedAuth("LEASE_RELEASE")
    }

    private func armStopDeadline(waitingForDisconnect: Bool) {
        leaseReleaseAckTask?.cancel()
        let generation = connectionGeneration
        leaseReleaseAckTask = Task { [weak self, sleep] in
            try? await sleep(.seconds(5))
            guard !Task.isCancelled, let self,
                  self.gracefulStopPending,
                  self.connectionGeneration == generation else { return }
            self.leaseReleaseAckTask = nil
            if waitingForDisconnect {
                _ = self.reduceTransport(.stopDisconnectTimedOut(
                    generation: self.transportStateMachine.generation
                ))
                self.releaseStoppingPhonePreparation()
                // A same-peripheral reconnect before cancellation completes can
                // misattribute the old callback to the new link. Fail visibly
                // instead; disconnect or a radio boundary can still complete it.
                let message = String(localized: "Bicino disconnect did not complete. Toggle Bluetooth to reconnect.")
                self.lastError = message
                self.state = .failed(message)
            } else {
                self.completeStop()
            }
        }
    }

    /// The only shutdown finalizer. ACK/deadline/failure request cancellation;
    /// disconnect/radio loss finish it. Both stages release the captured handoff
    /// through the existing persisted intent and durable WC submission path.
    private func completeStop(linkEnded: Bool = false) {
        guard gracefulStopPending else { return }
        releaseStoppingPhonePreparation()
        if !linkEnded, let peripheral {
            guard transportStateMachine.shutdownPhase != .disconnecting,
                  transportStateMachine.shutdownPhase != .disconnectTimedOut else {
                return
            }
            _ = reduceTransport(.stopDisconnectRequested(
                generation: transportStateMachine.generation
            ))
            armStopDeadline(waitingForDisconnect: true)
            central.cancelPeripheralConnection(peripheral)
            return
        }
        leaseReleaseAckTask?.cancel()
        leaseReleaseAckTask = nil
        stoppingPhonePreparation = nil
        connectionGeneration &+= 1
        resetTransport(keepingPeripheral: false)
        state = .idle
        lastError = nil
        completeDeferredRestorationIfNeeded()
        // No subsequent navigation location callback is needed to make progress.
        // An old release remains persisted until the existing WC/outbox path
        // admits it. Only then may the successor persist a fresh preparation.
        if hasDemand {
            reconcileDemand()
        } else {
            phoneNavigationHandback = nil
        }
    }

    private func releaseStoppingPhonePreparation() {
        guard let stopping = stoppingPhonePreparation else { return }
        guard preparedPhoneDeviceID == stopping.deviceID,
              preparedPhonePreparationID == stopping.preparationID else {
            stoppingPhonePreparation = nil
            return
        }
        if releasePhonePreparationIfNeeded() {
            stoppingPhonePreparation = nil
        }
    }

    private func resetTransport(keepingPeripheral: Bool) {
        if gracefulStopPending {
            releaseStoppingPhonePreparation()
            stoppingPhonePreparation = nil
        }
        if transportStateMachine.phase != .idle {
            _ = reduceTransport(.disconnected(
                generation: transportStateMachine.generation
            ))
        }
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        leaseReleaseAckTask?.cancel()
        leaseReleaseAckTask = nil
        operationTimeoutTask?.cancel()
        operationTimeoutTask = nil
        authentication = nil
        challenge = nil
        protectedSession = nil
        capabilities = nil
        lastDispatchedNavigationSnapshot = nil
        lastDispatchedRouteWindow = nil
        lastDispatchedWorkoutMotion = nil
        workoutZoneSequence = 0
        authCharacteristic = nil
        navigationCharacteristic = nil
        routeCharacteristic = nil
        gpsCharacteristic = nil
        workoutCharacteristic = nil
        rideAutomationCharacteristic = nil
        writeWithResponseInFlight = false
        pendingATTWrite = nil
        writerWatchdogTask?.cancel()
        writerWatchdogTask = nil
        withoutResponseWatchdogTask?.cancel()
        withoutResponseWatchdogTask = nil
        activeWriteGroup = nil
        activeWriteIndex = 0
        pendingApplicationAckGroup = nil
        bufferedApplicationAcknowledgement = nil
        applicationAckRetryCount = 0
        applicationAckStartedAtUptime = nil
        applicationAckWatchdogTask?.cancel()
        applicationAckWatchdogTask = nil
        queue.removeAll()
        if !keepingPeripheral {
            attemptingCachedConnection = false
            peripheral = nil
            credential = nil
        }
    }

    private func beginAuthentication() {
        guard transportStateMachine.phase == .authenticating,
              authentication == nil else { return }
        guard let credential,
              let nonce = Self.randomNonce() else {
            fail(String(localized: "Could not begin Watch authentication"))
            return
        }
        do {
            let authentication = try WatchScopedAuthenticationV1(
                credential: credential,
                clientNonce: nonce
            )
            self.authentication = authentication
            state = .authenticating
            startOperationTimeout(generation: connectionGeneration)
            writeRawAuth(authentication.hello)
        } catch {
            fail(String(localized: "Watch credential is invalid"))
        }
    }

    private func handleAuthNotification(_ raw: Data) {
        guard transportStateMachine.phase != .idle,
              transportStateMachine.phase != .recovering else { return }
        if raw.prefix(2) == Data([0x52, 0x32]) {
            guard let protectedSession,
                  let payload = protectedSession.notificationPayload(
                    from: raw,
                    channel: .auth
                  ),
                  let message = String(data: payload, encoding: .utf8) else {
                fail(String(localized: "Bicino sent invalid protected auth data"))
                return
            }
            handleProtectedAuthMessage(message)
            return
        }
        guard transportStateMachine.phase == .authenticating else { return }
        guard let message = String(
            data: raw.trimmingTrailingTransportBytes(),
            encoding: .utf8
        ), let authentication else {
            failAuthentication(
                String(localized: "Bicino sent invalid authentication data")
            )
            return
        }
        do {
            if message.hasPrefix("WS2|") {
                let challenge = try authentication.acceptServer(message)
                self.challenge = challenge
                writeRawAuth(challenge.proofCommand)
            } else if message.hasPrefix("WOK2|"), let challenge {
                let session = try authentication.finish(
                    message,
                    challenge: challenge
                )
                guard reduceTransport(.authenticated(
                    generation: transportStateMachine.generation
                )) == .applied else { return }
                protectedSession = session
                state = .claimingLease
                writeProtectedAuth("LEASE_CLAIM")
            } else if message.hasPrefix("DENIED|") {
                failAuthentication(String(localized: "Watch controller was rejected"))
            }
        } catch {
            failAuthentication(
                String(localized: "Bicino authentication proof was invalid")
            )
        }
    }

    private func handleProtectedAuthMessage(_ message: String) {
        if gracefulStopPending {
            if message == "LEASE_RELEASED",
               reduceTransport(.leaseReleased(
                    generation: transportStateMachine.generation
               )) == .applied {
                completeStop()
            } else if message.hasPrefix("ERROR|lease_") {
                completeStop()
            }
            return
        }
        guard transportStateMachine.phase == .negotiating ||
                transportStateMachine.phase == .ready else { return }
        switch message {
        case "LEASE_OK":
            if state == .claimingLease {
                guard reduceTransport(.leaseAccepted(
                    generation: transportStateMachine.generation,
                    leaseGeneration: 1
                )) == .applied else { return }
                requestCapabilities()
            }
        case "ERROR|lease_busy", "ERROR|owner_busy", "ERROR|lease_reserved":
            _ = reduceTransport(.failed(
                generation: transportStateMachine.generation,
                reason: .leaseBusy
            ))
            state = .busy
            lastError = String(localized: "Bicino is controlled by iPhone")
            disconnectingForBusyLease = true
            if let peripheral {
                central.cancelPeripheralConnection(peripheral)
            }
        case "ERROR|lease_not_held", "ERROR|lease_rejected":
            fail(
                String(localized: "Bicino ride lease was lost"),
                reason: .leaseLost
            )
        default:
            break
        }
    }

    private func requestCapabilities() {
        var request = Data("CAPS".utf8)
        request.append(WatchDirectBLEProtocolV1.capabilityClientVersion)
        _ = enqueueGroup(
            priority: .control,
            disposition: .critical,
            coalescingKey: "capabilities",
            writes: [.init(target: .navigation, payload: request)]
        )
        drainQueue()
    }

    private func handleNavigationNotification(_ raw: Data) {
        // During stop, only ACKs for already admitted groups may advance the
        // drain. Late CAP2/automation must not restart heartbeat or replay.
        guard transportStateMachine.phase == .negotiating ||
                transportStateMachine.phase == .ready ||
                (gracefulStopPending &&
                 transportStateMachine.shutdownPhase == .draining) else { return }
        guard let protectedSession,
              let payload = protectedSession.notificationPayload(
                from: raw,
                channel: .navigation
              ) else {
            fail(String(localized: "Bicino sent invalid protected navigation data"))
            return
        }
        if payload.starts(with: RideBLEApplicationAcknowledgementV1.prefix) {
            guard let acknowledgement =
                    RideBLEApplicationAcknowledgementV1.decode(payload) else {
                fail(
                    String(localized: "Bicino sent malformed ride acknowledgement"),
                    reason: .applicationRejected
                )
                return
            }
            handleApplicationAcknowledgement(acknowledgement)
            return
        }
        guard !gracefulStopPending else { return }
        if payload.starts(with: WatchRideAutomationTransportV1.fallbackPrefix) {
            guard transportStateMachine.isReady,
                  capabilities?.supportsRideAutomation == true,
                  let framePayload = WatchRideAutomationTransportV1
                    .decodeNavigationFallback(payload),
                  let frame = RideAutomationFrame(framePayload) else {
                fail(String(localized: "Bicino sent invalid ride automation fallback"))
                return
            }
            onRideAutomationFrame?(frame)
            return
        }
        let capabilities: WatchDeviceCapabilitiesV1
        switch WatchNavigationNotificationV1.decode(payload) {
        case .ignoredDeviceRequest:
            return
        case .invalidCapabilities:
            fail(String(localized: "Bicino sent invalid capability data"))
            return
        case .capabilities(let decoded):
            capabilities = decoded
        }
        guard capabilities.supportsScopedController else {
            fail(String(localized: "Bicino firmware does not support Watch navigation"))
            return
        }
        if demand.requiresWorkoutChannel {
            guard capabilities.supportsWorkoutTelemetry,
                  workoutCharacteristic != nil else {
                fail(String(localized: "Bicino firmware lacks Watch workout telemetry"))
                return
            }
        }
        let transportTransition = reduceTransport(.capabilitiesAccepted(
            generation: transportStateMachine.generation,
            schemaVersion: 1
        ))
        guard transportTransition == .becameReady ||
                (transportTransition == .applied &&
                 transportStateMachine.isReady) else { return }
        self.capabilities = capabilities
        if demand.navigationActive && !capabilities.supportsDeviceLanguage {
            lastError = String(localized: "Bicino firmware does not support Watch navigation")
        }
        // A supported refresh is idempotent; do not clear pending deliveries.
        guard transportTransition == .becameReady else { return }
        reconnectAttempt = 0
        if !demand.navigationActive || capabilities.supportsDeviceLanguage { lastError = nil }
        state = .ready(deviceID: credential?.deviceID ?? "")
        operationTimeoutTask?.cancel()
        operationTimeoutTask = nil
        requiresFreshAdvertisement = false
        attemptingCachedConnection = false
        persistCurrentPeripheral()
        startHeartbeat()
        enqueueFullResynchronization()
        drainQueue()
    }

    private func handleRideAutomationNotification(_ raw: Data) {
        guard transportStateMachine.isReady else { return }
        guard capabilities?.supportsRideAutomation == true,
              let protectedSession,
              let payload = protectedSession.notificationPayload(
                from: raw,
                channel: .rideAutomation
              ),
              let frame = RideAutomationFrame(payload) else {
            fail(String(localized: "Bicino sent invalid ride automation data"))
            return
        }
        onRideAutomationFrame?(frame)
    }

    private func enqueueFullResynchronization() {
        queue.removeAll()
        if let latestWorkoutFrames {
            enqueueWorkoutFrames(latestWorkoutFrames)
        }
        enqueueWorkoutMotionIfNeeded()
        if let latestLocation {
            _ = enqueueGroup(
                priority: .livePosition,
                disposition: .replaceable,
                coalescingKey: "gps",
                writes: [.init(
                    target: .gps,
                    payload: WatchRidePacketEncoderV1.gps(
                        latestLocation,
                        snapshot: latestNavigationSnapshot,
                        includeRideDetectionQuality:
                            capabilities?.supportsGPSPositionQualityV1 == true
                    ),
                    gpsSampleClock: navigationGPSClock.sample(latestLocation.timestamp)
                )]
            )
        } else {
            enqueueWorkoutGPSIfNeeded()
        }
        if demand.navigationReleasePending {
            _ = enqueueGroup(
                priority: .control,
                disposition: .critical,
                applicationCommandType: .navigationClear,
                coalescingKey: "navigation-state",
                writes: [
                    .init(target: .route, payload: Data()),
                    .init(
                        target: .navigation,
                        payload: WatchRidePacketEncoderV1.maneuver(nil)
                    ),
                ]
            )
        } else {
            _ = enqueueGroup(
                priority: .livePosition,
                disposition: .replaceable,
                coalescingKey: "route",
                writes: [.init(target: .route, payload: latestRouteWindow)]
            )
            _ = enqueueGroup(
                priority: .navigationBoundary,
                disposition: .replaceable,
                coalescingKey: "maneuver",
                writes: [.init(
                    target: .navigation,
                    payload: WatchRidePacketEncoderV1.maneuver(
                        latestNavigationSnapshot,
                        capabilities: capabilities,
                        maximumBytes: maneuverMaximumBytes
                    ),
                    navigationSnapshot: latestNavigationSnapshot
                )]
            )
        }
    }

    private func enqueueLiveNavigation(
        location: NavigationLocationSampleV1,
        snapshot: NavigationSnapshotV1
    ) {
        _ = enqueueGroup(
            priority: .livePosition,
            disposition: .replaceable,
            coalescingKey: "gps",
            writes: [.init(
                target: .gps,
                payload: WatchRidePacketEncoderV1.gps(
                    location,
                    snapshot: snapshot,
                    includeRideDetectionQuality:
                        capabilities?.supportsGPSPositionQualityV1 == true
                ),
                gpsSampleClock: navigationGPSClock.sample(location.timestamp)
            )]
        )
        _ = enqueueGroup(
            priority: .livePosition,
            disposition: .replaceable,
            coalescingKey: "route",
            writes: [.init(target: .route, payload: snapshot.routeWindow)]
        )
        if Self.shouldSendManeuver(
            snapshot,
            after: lastDispatchedNavigationSnapshot
        ) {
            _ = enqueueGroup(
                priority: .navigationBoundary,
                disposition: .replaceable,
                coalescingKey: "maneuver",
                writes: [.init(
                    target: .navigation,
                    payload: WatchRidePacketEncoderV1.maneuver(
                        snapshot,
                        capabilities: capabilities,
                        maximumBytes: maneuverMaximumBytes
                    ),
                    navigationSnapshot: snapshot
                )]
            )
        }
        drainQueue()
    }

    private static func shouldSendManeuver(
        _ snapshot: NavigationSnapshotV1,
        after previous: NavigationSnapshotV1?
    ) -> Bool {
        guard let previous else { return true }
        return snapshot.navigationGeneration != previous.navigationGeneration ||
            snapshot.routeID != previous.routeID ||
            snapshot.revision != previous.revision ||
            snapshot.currentStepIndex != previous.currentStepIndex ||
            snapshot.maneuver != previous.maneuver ||
            snapshot.instruction != previous.instruction ||
            snapshot.offRouteDistanceMeters != previous.offRouteDistanceMeters ||
            abs(
                snapshot.distanceToManeuverMeters -
                    previous.distanceToManeuverMeters
            ) >= 10
    }

    /// The largest maneuver packet one protected write carries, with room for
    /// an application envelope.
    private var maneuverMaximumBytes: Int {
        guard let peripheral else { return DeviceInstructionPacketV1.maximumPacketBytes }
        return min(peripheral.maximumWriteValueLength(for: .withResponse),
                   peripheral.maximumWriteValueLength(for: .withoutResponse)) -
            RideBLEGeneratedProtocolV1.protectedFrameOverhead -
            RideBLEGeneratedProtocolV1.applicationCommandHeaderBytes
    }

    private func enqueueWorkoutFrames(_ frames: WorkoutDeviceFrames) {
        workoutPairGeneration = workoutPairGeneration == 3
            ? 1
            : workoutPairGeneration + 1
        let zonesSupported = capabilities?.supportsWorkoutZonesV1 == true
            && (peripheral?.maximumWriteValueLength(for: .withResponse) ?? 0) >=
                RideBLEGeneratedProtocolV1.workoutZoneMaximumFrameBytes +
                RideBLEGeneratedProtocolV1.protectedFrameOverhead +
                RideBLEGeneratedProtocolV1.applicationCommandHeaderBytes
        var zoneSequence: UInt32 = 0
        if zonesSupported && workoutZoneSequence < UInt32.max {
            workoutZoneSequence += 1
            zoneSequence = workoutZoneSequence
        }
        let payloads = WorkoutDeviceFrameBuilder.transportFrames(
            for: frames,
            generation: workoutPairGeneration,
            includeOrigin: capabilities?.supportsRideAutomation == true,
            zoneSequence: zoneSequence
        )
        let isCritical = [
            WorkoutDeviceSessionState.ending,
            .ended,
            .failed,
            .idle,
        ].contains(frames.identity.state)
        _ = enqueueGroup(
            priority: isCritical ? .terminalWorkout : .liveWorkout,
            disposition: isCritical ? .critical : .replaceable,
            applicationCommandType: isCritical ? .workoutState : nil,
            coalescingKey: "workout",
            writes: payloads.map {
                .init(target: .workout, payload: $0,
                      zoneDispatch: $0.first == 5 ? RideBLEZoneDispatch(frame: $0) : nil)
            }
        )
    }

    private func enqueueWorkoutGPSIfNeeded() {
        guard demand.workoutActive,
              !demand.navigationActive,
              let latestWorkoutGPS else { return }
        _ = enqueueGroup(
            priority: .livePosition,
            disposition: .replaceable,
            coalescingKey: "gps",
            writes: [.init(
              target: .gps,
              payload: WatchRidePacketEncoderV1.gps(
                NavigationLocationSampleV1(
                    coordinate: RouteCoordinateV1(
                        latitude: latestWorkoutGPS.latitude,
                        longitude: latestWorkoutGPS.longitude
                    ),
                    horizontalAccuracyMeters:
                        latestWorkoutGPS.horizontalAccuracyMeters,
                    courseDegrees: latestWorkoutGPS.courseDegrees ?? -1,
                    speedMetersPerSecond:
                        latestWorkoutGPS.speedMetersPerSecond ?? -1,
                    altitudeMeters: latestWorkoutGPS.altitudeMeters ?? 0,
                    timestamp: latestWorkoutGPS.capturedAt
                ),
                snapshot: nil,
                distanceTraveledMeters:
                    latestWorkoutGPS.distanceTraveledMeters,
                elapsedSeconds: latestWorkoutGPS.elapsedSeconds,
                includeRideDetectionQuality:
                    capabilities?.supportsGPSPositionQualityV1 == true
              ),
              gpsSampleClock: workoutGPSClock.sample(latestWorkoutGPS.capturedAt)
            )]
        )
    }

    private func enqueueWorkoutMotionIfNeeded() {
        guard demand.workoutActive,
              capabilities?.supportsWatchGPSMotionEvidenceV1 == true,
              let latestWorkoutMotion,
              let frame = WorkoutDeviceFrameBuilder.watchMotionFrame(
                for: latestWorkoutMotion,
                sentAt: Date()
              ) else { return }
        _ = enqueueGroup(
            priority: .liveWorkout,
            disposition: .replaceable,
            coalescingKey: "workout-motion",
            writes: [.init(
                target: .workout,
                payload: frame,
                motionDispatch: RideBLEMotionDispatch(frame: frame)
            )]
        )
    }

    @discardableResult
    private func enqueueGroup(
        priority: RideBLECommandPriorityV1,
        disposition: RideBLECommandDispositionV1,
        applicationCommandType: RideBLEApplicationCommandTypeV1? = nil,
        coalescingKey: String? = nil,
        writes: [WatchBLEOutboundWriteV1]
    ) -> Bool {
        if gracefulStopPending {
            guard transportStateMachine.shutdownPhase == .releasingLease,
                  writes.count == 1,
                  writes[0].target == .auth,
                  writes[0].protection == .protected,
                  writes[0].payload == Data("LEASE_RELEASE".utf8) else {
                return false
            }
        }
        guard transportStateMachine.phase != .recovering else { return false }
        nextOutboundStateGeneration &+= 1
        if nextOutboundStateGeneration == 0 {
            nextOutboundStateGeneration = 1
        }
        let admission = queue.enqueue(.init(
            connectionGeneration: connectionGeneration,
            stateGeneration: nextOutboundStateGeneration,
            priority: priority,
            disposition: disposition,
            applicationCommandType: applicationCommandType,
            coalescingKey: coalescingKey,
            writes: writes
        ))
        recordTransportDiagnostic(kind: .queueAdmission)
        guard admission.admitted else {
            if disposition == .critical {
                fail(
                    String(localized: "Critical Watch BLE command is waiting for resync"),
                    reason: .criticalAdmissionFailed
                )
            }
            return false
        }
        return true
    }

    private func drainQueue() {
        guard let peripheral,
              transportStateMachine.acceptsWriterCallbacks,
              !writeWithResponseInFlight,
              pendingApplicationAckGroup == nil else { return }
        while true {
            if activeWriteGroup == nil {
                activeWriteGroup = queue.dequeueGroup()
                activeWriteIndex = 0
            }
            guard let group = activeWriteGroup else {
                if gracefulStopPending {
                    beginLeaseReleaseAfterDraining()
                    return
                }
                finishPendingReleasesIfPossible()
                return
            }
            guard group.connectionGeneration == connectionGeneration else {
                activeWriteGroup = nil
                activeWriteIndex = 0
                continue
            }
            guard activeWriteIndex < group.writes.count else {
                completePhysicallyWrittenGroup(group)
                if pendingApplicationAckGroup != nil { return }
                continue
            }
            let write = group.writes[activeWriteIndex]
            let memberIndex = activeWriteIndex
            if write.target == .route, group.applicationCommandType == nil,
               write.payload == lastDispatchedRouteWindow {
                // Compare against submission, not an earlier coalesced sample.
                // Critical clears always reach firmware and retain their ACK.
                activeWriteIndex += 1
                continue
            }
            guard let characteristic = characteristic(for: write.target) else {
                fail(String(localized: "Bicino characteristic disappeared"))
                return
            }
            let writeType: CBCharacteristicWriteType
            if characteristic.properties.contains(.write) {
                writeType = .withResponse
            } else if characteristic.properties.contains(
                .writeWithoutResponse
            ) {
                guard peripheral.canSendWriteWithoutResponse else {
                    startWithoutResponseWatchdog(
                        peripheralID: peripheral.identifier,
                        generation: connectionGeneration
                    )
                    return
                }
                withoutResponseWatchdogTask?.cancel()
                withoutResponseWatchdogTask = nil
                writeType = .withoutResponse
            } else {
                fail(String(localized: "Bicino characteristic is not writable"))
                return
            }
            var payload = write.gpsDispatch?.payload() ?? write.payload
            if let motion = write.motionDispatch {
                guard motion.enqueuedUptime > workoutMotionClearedUptime,
                      motion.isNewer(than: lastDispatchedWorkoutMotion),
                      let freshPayload = motion.payload() else {
                    activeWriteIndex += 1
                    continue
                }
                payload = freshPayload
            }
            if let zone = write.zoneDispatch { payload = zone.payload() }
            if shouldUseApplicationAcknowledgement(for: group) {
                guard let commandType = group.applicationCommandType,
                      let wrapped = RideBLEApplicationCommandEnvelopeV1(
                commandType: commandType,
                memberIndex: UInt8(memberIndex),
                memberCount: UInt8(group.writes.count),
                commandID: group.commandID,
                stateGeneration: group.stateGeneration,
                payload: payload
                      ).encoded() else {
                    fail(String(localized: "Could not encode critical Watch BLE command"))
                    return
                }
                payload = wrapped
            }
            let frame: Data
            switch write.protection {
            case .raw:
                frame = payload
            case .protected:
                guard let session = protectedSession else {
                    fail(String(localized: "Protected Watch writer is not authenticated"))
                    return
                }
                do {
                    frame = try session.frame(
                        payload: payload,
                        channel: write.target.channel
                    )
                } catch {
                    fail(String(localized: "Could not protect Watch BLE data"))
                    return
                }
            }
            let maximum = peripheral.maximumWriteValueLength(for: writeType)
            guard frame.count <= maximum else {
                fail(String(localized: "Watch ride packet exceeds the BLE write limit"))
                return
            }
            writeWithResponseInFlight = writeType == .withResponse
            activeWriteIndex += 1
            if writeType == .withResponse {
                beginATTWriteWait(
                    peripheralID: peripheral.identifier,
                    characteristicID: characteristic.uuid
                )
            }
            if let snapshot = write.navigationSnapshot {
                // Compare movement with the value submitted to the transport,
                // not with the preceding GPS sample or an evicted queue entry.
                lastDispatchedNavigationSnapshot = snapshot
            }
            if write.target == .route { lastDispatchedRouteWindow = write.payload }
            if let motion = write.motionDispatch {
                // Queue admission/eviction and expiry must not consume a sample.
                // Reconnect clears this baseline after an ATT failure or reset.
                lastDispatchedWorkoutMotion = motion
            }
            peripheral.writeValue(
                frame,
                for: characteristic,
                type: writeType
            )
            if writeType == .withResponse { return }
            if activeWriteIndex == group.writes.count {
                completePhysicallyWrittenGroup(group)
                if pendingApplicationAckGroup != nil { return }
            }
        }
    }

    private func shouldUseApplicationAcknowledgement(
        for group: WatchBLEOutboundGroupV1
    ) -> Bool {
        group.applicationCommandType != nil &&
            capabilities?.supportsRideDeliveryAcknowledgement == true
    }

    private func completePhysicallyWrittenGroup(
        _ group: WatchBLEOutboundGroupV1
    ) {
        activeWriteGroup = nil
        activeWriteIndex = 0
        guard shouldUseApplicationAcknowledgement(for: group) else { return }
        pendingApplicationAckGroup = group
        startApplicationAckWatchdog(for: group)
        if let buffered = bufferedApplicationAcknowledgement {
            bufferedApplicationAcknowledgement = nil
            handleApplicationAcknowledgement(buffered)
        }
    }

    private func beginATTWriteWait(
        peripheralID: UUID,
        characteristicID: CBUUID
    ) {
        nextWriteID &+= 1
        if nextWriteID == 0 {
            nextWriteID = 1
        }
        let pending = PendingATTWrite(
            writeID: nextWriteID,
            peripheralID: peripheralID,
            connectionGeneration: connectionGeneration,
            characteristicID: characteristicID,
            startedAtUptime: ProcessInfo.processInfo.systemUptime
        )
        pendingATTWrite = pending
        _ = reduceTransport(.writerChanged(
            generation: transportStateMachine.generation,
            state: .waitingForATTResponse(writeID: pending.writeID)
        ))
        writerWatchdogTask?.cancel()
        let watchdogClass: RideBLEATTWriteClassV1 =
            activeWriteGroup?.applicationCommandType == nil
                ? .other : .criticalApplication
        let watchdogTimeout = RideBLEATTWatchdogPolicyV1.timeoutSeconds(
            for: watchdogClass
        )
        writerWatchdogTask = Task { [weak self, sleep] in
            try? await sleep(.seconds(watchdogTimeout))
            guard !Task.isCancelled, let self,
                  let current = self.pendingATTWrite,
                  current.writeID == pending.writeID,
                  current.peripheralID == pending.peripheralID,
                  current.connectionGeneration ==
                    pending.connectionGeneration else { return }
            self.writerWatchdogTask = nil
            self.pendingATTWrite = nil
            self.writeWithResponseInFlight = false
            self.recordTransportDiagnostic(
                kind: .attTimeout,
                latencyMs: max(0, Int((
                    ProcessInfo.processInfo.systemUptime -
                        current.startedAtUptime
                ) * 1_000))
            )
            // CoreBluetooth callbacks carry no logical write ID. Reusing this
            // connection could let a late callback complete the wrong retry,
            // so reconnect and regenerate retained logical state instead.
            self.fail(
                String(localized: "Watch BLE acknowledged write timed out"),
                reason: .attTimeout
            )
        }
    }

    private func startWithoutResponseWatchdog(
        peripheralID: UUID,
        generation: UInt64
    ) {
        guard withoutResponseWatchdogTask == nil else { return }
        _ = reduceTransport(.writerChanged(
            generation: transportStateMachine.generation,
            state: .waitingForWithoutResponseReadiness
        ))
        withoutResponseWatchdogTask = Task { [weak self, sleep] in
            try? await sleep(.seconds(5))
            guard !Task.isCancelled, let self,
                  self.peripheral?.identifier == peripheralID,
                  self.connectionGeneration == generation,
                  self.activeWriteGroup != nil else { return }
            self.withoutResponseWatchdogTask = nil
            self.fail(
                String(localized: "Watch BLE write backpressure timed out"),
                reason: .writeBackpressure
            )
        }
    }

    private func startApplicationAckWatchdog(
        for group: WatchBLEOutboundGroupV1
    ) {
        applicationAckWatchdogTask?.cancel()
        if applicationAckRetryCount == 0 {
            applicationAckStartedAtUptime =
                ProcessInfo.processInfo.systemUptime
        }
        _ = reduceTransport(.writerChanged(
            generation: transportStateMachine.generation,
            state: .waitingForApplicationAcknowledgement(
                commandID: group.commandID
            )
        ))
        applicationAckWatchdogTask = Task { [weak self, sleep] in
            try? await sleep(.seconds(5))
            guard !Task.isCancelled, let self,
                  self.pendingApplicationAckGroup?.commandID ==
                    group.commandID,
                  self.connectionGeneration == group.connectionGeneration else {
                return
            }
            self.applicationAckWatchdogTask = nil
            self.pendingApplicationAckGroup = nil
            let startedAt = self.applicationAckStartedAtUptime ??
                ProcessInfo.processInfo.systemUptime
            self.recordTransportDiagnostic(
                kind: .applicationTimeout,
                latencyMs: max(0, Int((
                    ProcessInfo.processInfo.systemUptime - startedAt
                ) * 1_000))
            )
            switch RideBLEApplicationRetryPolicyV1.timeoutAction(
                completedRetries: self.applicationAckRetryCount
            ) {
            case .retry:
                self.applicationAckRetryCount = 1
                self.activeWriteGroup = group
                self.activeWriteIndex = 0
                self.drainQueue()
            case .recoverTransport:
                self.applicationAckStartedAtUptime = nil
                self.fail(
                    String(localized: "Bicino did not acknowledge critical state"),
                    reason: .applicationTimeout
                )
            }
        }
    }

    private func handleApplicationAcknowledgement(
        _ acknowledgement: RideBLEApplicationAcknowledgementV1
    ) {
        guard let group = pendingApplicationAckGroup else {
            guard let active = activeWriteGroup,
                  let commandType = active.applicationCommandType,
                  activeWriteIndex == active.writes.count,
                  RideBLEApplicationAcknowledgementPolicyV1.disposition(
                    pending: .init(
                        commandType: commandType,
                        commandID: active.commandID,
                        stateGeneration: active.stateGeneration
                    ),
                    acknowledgement: acknowledgement
                  ) != .ignored else { return }
            // A firmware notification can beat CoreBluetooth's callback for
            // the final acknowledged write. Hold only the exact active group
            // result, then consume it as soon as physical completion advances.
            bufferedApplicationAcknowledgement = acknowledgement
            return
        }
        guard let commandType = group.applicationCommandType else { return }
        let disposition = RideBLEApplicationAcknowledgementPolicyV1.disposition(
            pending: .init(
                commandType: commandType,
                commandID: group.commandID,
                stateGeneration: group.stateGeneration
            ),
            acknowledgement: acknowledgement
        )
        switch disposition {
        case .ignored:
            // A delayed acknowledgement from an older command/generation is
            // safe to ignore after reconnect or replacement.
            return
        case .invalidLeaseGeneration:
            fail(
                String(localized: "Bicino returned an invalid lease acknowledgement"),
                reason: .applicationRejected
            )
        case .completed:
            let startedAt = applicationAckStartedAtUptime ??
                ProcessInfo.processInfo.systemUptime
            applicationAckWatchdogTask?.cancel()
            applicationAckWatchdogTask = nil
            applicationAckStartedAtUptime = nil
            pendingApplicationAckGroup = nil
            applicationAckRetryCount = 0
            recordTransportDiagnostic(
                kind: .applicationAcknowledged,
                latencyMs: max(0, Int((
                    ProcessInfo.processInfo.systemUptime - startedAt
                ) * 1_000))
            )
            _ = reduceTransport(.writerChanged(
                generation: transportStateMachine.generation,
                state: .idle
            ))
            if !gracefulStopPending { finishPendingReleasesIfPossible() }
            drainQueue()
        case .rejected(let result):
            switch result {
            case .busy:
                fail(
                    String(localized: "Bicino ride lease became busy"),
                    reason: .leaseBusy
                )
            case .unauthorized:
                fail(
                    String(localized: "Bicino rejected the Watch ride lease"),
                    reason: .leaseLost
                )
            case .malformed:
                fail(
                    String(localized: "Bicino rejected malformed critical state"),
                    reason: .applicationRejected
                )
            case .resourceRejected:
                fail(
                    String(localized: "Bicino lacked resources for critical state"),
                    reason: .applicationRejected
                )
            case .success, .stale:
                break
            }
        }
    }

    private func finishPendingReleasesIfPossible() {
        guard transportStateMachine.isReady,
              demand.hasPendingRelease,
              queue.isEmpty,
              activeWriteGroup == nil,
              pendingApplicationAckGroup == nil,
              !writeWithResponseInFlight else { return }
        demand.completePendingReleases()
        if !hasDemand {
            stop()
        }
    }

    private func characteristic(
        for target: WatchBLEOutboundTargetV1
    ) -> CBCharacteristic? {
        switch target {
        case .auth: authCharacteristic
        case .navigation: navigationCharacteristic
        case .route: routeCharacteristic
        case .gps: gpsCharacteristic
        case .workout: workoutCharacteristic
        case .rideAutomation: rideAutomationCharacteristic
        }
    }

    private func writeRawAuth(_ message: String) {
        guard let data = message.data(using: .utf8),
              authCharacteristic != nil else {
            fail(String(localized: "Watch auth characteristic is unavailable"))
            return
        }
        guard enqueueGroup(
            priority: .control,
            disposition: .critical,
            writes: [.init(
                target: .auth,
                payload: data,
                protection: .raw
            )]
        ) else { return }
        drainQueue()
    }

    private func writeProtectedAuth(_ message: String) {
        guard protectedSession != nil,
              let data = message.data(using: .utf8),
              authCharacteristic != nil else { return }
        let coalescingKey = message == "LEASE_HEARTBEAT"
            ? "lease-heartbeat" : nil
        guard enqueueGroup(
            priority: .control,
            disposition: .critical,
            coalescingKey: coalescingKey,
            writes: [.init(target: .auth, payload: data)]
        ) else { return }
        drainQueue()
    }

    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(
            withTimeInterval: 5,
            repeats: true
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard self?.transportStateMachine.isReady == true else { return }
                self?.writeProtectedAuth("LEASE_HEARTBEAT")
            }
        }
    }

    @discardableResult
    private func reduceTransport(
        _ event: RideBLETransportEventV1
    ) -> RideBLETransportTransitionV1 {
        let transition = transportStateMachine.reduce(event)
        if transportStateMachine.phase != .recovering {
            recoveryCancellationTask?.cancel()
            recoveryCancellationTask = nil
        }
        transportPhase = transportStateMachine.phase
        transportFailureReason = transportStateMachine.lastFailure
        if state.isReady && !transportStateMachine.isReady {
            state = gracefulStopPending ? .stopping : .idle
        }
        recordTransportDiagnostic(kind: .transportTransition)
        return transition
    }

    private func recordTransportDiagnostic(
        kind: WatchBLETransportDiagnosticKindV1,
        reason: String? = nil,
        latencyMs: Int? = nil
    ) {
        guard connectionGeneration != 0 else { return }
        transportDiagnosticSequence &+= 1
        if transportDiagnosticSequence == 0 {
            transportDiagnosticSequence = 1
        }
        let metrics = queue.metrics
        let queued = min(
            queue.pendingFrameCount +
                max((activeWriteGroup?.writes.count ?? 0) - activeWriteIndex, 0),
            64
        )
        let queuedBytes = min(
            queue.pendingByteCount +
                (activeWriteGroup?.writes.dropFirst(activeWriteIndex).reduce(0) {
                    $0 + $1.payload.count
                } ?? 0),
            64 * WatchBLEOutboundQueueV1.maximumFrameBytes
        )
        onTransportDiagnostic?(WatchBLETransportDiagnosticEventV1(
            attemptID: transportAttemptID,
            sequence: transportDiagnosticSequence,
            kind: kind,
            phase: transportStateMachine.phase.rawValue,
            reason: reason ?? transportStateMachine.lastFailure?.rawValue,
            connectionGeneration: connectionGeneration,
            queueDepth: queued,
            queueHighWater: min(metrics.highWaterFrames, 64),
            queueBytes: queuedBytes,
            queueHighWaterBytes: min(
                metrics.highWaterBytes,
                64 * WatchBLEOutboundQueueV1.maximumFrameBytes
            ),
            replacedGroups: metrics.replacedGroups,
            rejectedGroups: metrics.rejectedGroups,
            uptimeMs: max(0, Int(
                ProcessInfo.processInfo.systemUptime * 1_000
            )),
            latencyMs: latencyMs,
            originUnixTimeMs: Int64(Date().timeIntervalSince1970 * 1_000),
            originProcessID: Self.diagnosticsProcessID
        ))
    }

    private func fail(
        _ message: String,
        reason: RideBLETransportFailureReasonV1 = .connectionFailed
    ) {
        if gracefulStopPending {
            completeStop()
            return
        }
        guard transportStateMachine.phase != .recovering else { return }
        let wasScanning = state == .scanning
        lastError = message
        state = .failed(message)
        _ = reduceTransport(.failed(
            generation: transportStateMachine.generation,
            reason: reason
        ))
        recordTransportDiagnostic(kind: .recovery)
        operationTimeoutTask?.cancel()
        operationTimeoutTask = nil
        writerWatchdogTask?.cancel()
        writerWatchdogTask = nil
        withoutResponseWatchdogTask?.cancel()
        withoutResponseWatchdogTask = nil
        applicationAckWatchdogTask?.cancel()
        applicationAckWatchdogTask = nil
        if wasScanning { central.stopScan() }
        if let peripheral {
            armRecoveryCancellationDeadline()
            central.cancelPeripheralConnection(peripheral)
        } else {
            scheduleReconnect()
        }
    }

    private func armRecoveryCancellationDeadline() {
        if transportStateMachine.recoveryPhase == .cancellationTimedOut {
            lastError = RideBLERecoveryPolicyV1.blockedMessage
            state = .failed(RideBLERecoveryPolicyV1.blockedMessage)
            return
        }
        let generation = transportStateMachine.generation
        guard reduceTransport(.recoveryCancellationRequested(generation: generation)) == .applied else { return }
        recoveryCancellationTask = Task { [weak self, sleep] in
            try? await sleep(.seconds(RideBLERecoveryPolicyV1.cancellationTimeoutSeconds))
            guard !Task.isCancelled, let self,
                  self.reduceTransport(.recoveryCancellationTimedOut(generation: generation)) == .applied else { return }
            self.recoveryCancellationTask = nil
            let message = RideBLERecoveryPolicyV1.blockedMessage
            self.lastError = message
            self.state = .failed(message)
            // Time passing does not fence CoreBluetooth callbacks. Retain the
            // active demand and exact handoff until a real boundary or stop.
        }
    }

    private func failAuthentication(_ message: String) {
        if let credential {
            var map = peripheralMap()
            map.removeValue(forKey: credential.deviceID)
            defaults.set(map, forKey: peripheralMapKey)
        }
        fail(message, reason: .authenticationFailed)
    }

    private func startOperationTimeout(generation: UInt64) {
        operationTimeoutTask?.cancel()
        operationTimeoutTask = Task { [weak self, sleep] in
            try? await sleep(.seconds(20))
            guard !Task.isCancelled, let self,
                  self.connectionGeneration == generation,
                  !self.transportStateMachine.isReady else { return }
            self.operationTimeoutTask = nil
            self.fail(String(localized: "Bicino connection timed out"))
        }
    }

    private func scheduleReconnect() {
        guard hasDemand, !gracefulStopPending,
              reconnectTask == nil else { return }
        reconnectAttempt = min(reconnectAttempt + 1, 6)
        let delay = min(pow(2, Double(reconnectAttempt - 1)), 30)
        let generation = connectionGeneration
        reconnectTask = Task { [weak self, sleep] in
            try? await sleep(.seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            guard self.hasDemand,
                  self.connectionGeneration == generation,
                  self.peripheral == nil,
                  !self.transportStateMachine.isReady else { return }
            self.resetTransport(keepingPeripheral: false)
            self.beginIfNeeded()
        }
    }

    private func persistCurrentPeripheral() {
        guard let credential, let peripheral else { return }
        var map = peripheralMap()
        map[credential.deviceID] = peripheral.identifier.uuidString
        defaults.set(map, forKey: peripheralMapKey)
    }

    private func peripheralMap() -> [String: String] {
        defaults.dictionary(forKey: peripheralMapKey) as? [String: String]
            ?? [:]
    }

    private static func randomNonce() -> Data? {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(
            kSecRandomDefault,
            bytes.count,
            &bytes
        ) == errSecSuccess else { return nil }
        return Data(bytes)
    }

    private static func advertisedSuffix(
        _ advertisementData: [String: Any]
    ) -> String? {
        guard let data = advertisementData[
            CBAdvertisementDataManufacturerDataKey
        ] as? Data,
              data.count == 8,
              data[0] == 0xFF,
              data[1] == 0xFF,
              data[2] == 2 else { return nil }
        return data.subdata(in: 4..<8).map {
            String(format: "%02x", $0)
        }.joined()
    }
}

extension WatchDeviceLink: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            resumeRestoredPeripherals()
        } else if central.state != .unknown {
            restoredPeripherals.removeAll()
        }
        if gracefulStopPending {
            if central.state != .poweredOn { completeStop(linkEnded: true) }
            return
        }
        guard hasDemand else { return }
        if central.state == .poweredOn {
            beginIfNeeded()
        } else {
            if transportStateMachine.phase != .idle {
                _ = reduceTransport(.failed(
                    generation: transportStateMachine.generation,
                    reason: .radioUnavailable
                ))
                _ = reduceTransport(.disconnected(
                    generation: transportStateMachine.generation
                ))
            }
            state = .bluetoothUnavailable
            resetTransport(keepingPeripheral: false)
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        willRestoreState dict: [String: Any]
    ) {
        restoredPeripherals = dict[CBCentralManagerRestoredStatePeripheralsKey]
            as? [CBPeripheral] ?? []
        if central.state == .poweredOn {
            resumeRestoredPeripherals()
            beginIfNeeded()
        }
    }

    private func resumeRestoredPeripherals() {
        guard !restoredPeripherals.isEmpty else { return }
        let candidates = restoredPeripherals
        restoredPeripherals.removeAll()
        let saved = peripheralMap()
        let eligible = (try? credentialStore.allActiveCredentials()).map {
            eligibleCredentials(from: $0)
        } ?? []
        let mayAdopt = hasDemand && !gracefulStopPending && !requiresFreshAdvertisement &&
            transportStateMachine.phase == .idle && !phonePreparationReleasePending &&
            phoneNavigationHandback != .deferring
        for candidate in candidates where candidate.identifier != peripheral?.identifier {
            guard mayAdopt, peripheral == nil,
                  let match = eligible.first(where: {
                      saved[$0.deviceID] == candidate.identifier.uuidString
                  }) else {
                if candidate.state != .disconnected {
                    if saved.values.contains(candidate.identifier.uuidString) {
                        requiresFreshAdvertisement = true
                    }
                    central.cancelPeripheralConnection(candidate)
                }
                continue
            }
            credentials = eligible
            if candidate.state == .disconnected {
                requiresFreshAdvertisement = true
                continue
            }
            connect(candidate, credential: match, cached: true, restored: true)
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover candidate: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard state == .scanning,
              let suffix = Self.advertisedSuffix(advertisementData) else {
            return
        }
        let matches = credentials.filter {
            $0.deviceID.hasSuffix(suffix)
        }
        guard matches.count == 1, let matched = matches.first else {
            if matches.count > 1 {
                fail(String(localized: "Two enrolled Bicino devices share an ambiguous code"))
            }
            return
        }
        connect(candidate, credential: matched)
    }

    func centralManager(
        _ central: CBCentralManager,
        didConnect connected: CBPeripheral
    ) {
        // Replay the current physical state once powered on. A restored
        // attempt can complete between willRestoreState and radio readiness.
        guard central.state == .poweredOn else { return }
        guard peripheral?.identifier == connected.identifier else {
            central.cancelPeripheralConnection(connected)
            return
        }
        guard reduceTransport(.linkConnected(
            generation: transportStateMachine.generation
        )) == .applied else { return }
        state = .discovering
        connected.discoverServices([serviceUUID])
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect failed: CBPeripheral,
        error: Error?
    ) {
        guard peripheral?.identifier == failed.identifier else { return }
        if attemptingCachedConnection && !disconnectingForBusyLease && !gracefulStopPending {
            requiresFreshAdvertisement = true
        }
        if gracefulStopPending {
            completeStop(linkEnded: true)
            return
        }
        _ = reduceTransport(.failed(
            generation: transportStateMachine.generation,
            reason: .connectionFailed
        ))
        _ = reduceTransport(.disconnected(
            generation: transportStateMachine.generation
        ))
        resetTransport(keepingPeripheral: false)
        state = .failed(String(localized: "Could not connect to Bicino"))
        scheduleReconnect()
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral disconnected: CBPeripheral,
        timestamp: CFAbsoluteTime,
        isReconnecting: Bool,
        error: Error?
    ) {
        guard peripheral?.identifier == disconnected.identifier else { return }
        if attemptingCachedConnection && !disconnectingForBusyLease && !gracefulStopPending {
            requiresFreshAdvertisement = true
        }
        if gracefulStopPending {
            completeStop(linkEnded: true)
            return
        }
        if transportStateMachine.phase != .idle {
            _ = reduceTransport(.disconnected(
                generation: transportStateMachine.generation
            ))
        }
        connectionGeneration &+= 1
        resetTransport(keepingPeripheral: false)
        guard hasDemand else {
            disconnectingForBusyLease = false
            state = .idle
            return
        }
        if disconnectingForBusyLease {
            state = .busy
            disconnectingForBusyLease = false
        } else {
            state = .failed(String(localized: "Bicino disconnected"))
        }
        scheduleReconnect()
    }
}

extension WatchDeviceLink: @preconcurrency CBPeripheralDelegate {
    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverServices error: Error?
    ) {
        guard self.peripheral?.identifier == peripheral.identifier,
              transportStateMachine.phase == .authenticating else { return }
        guard error == nil,
              let service = peripheral.services?.first(where: {
                  $0.uuid == serviceUUID
              }) else {
            fail(String(localized: "Bicino navigation service is unavailable"))
            return
        }
        peripheral.discoverCharacteristics(
            [
                authUUID,
                navigationUUID,
                routeUUID,
                gpsUUID,
                workoutUUID,
                rideAutomationUUID,
            ],
            for: service
        )
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard self.peripheral?.identifier == peripheral.identifier,
              transportStateMachine.phase == .authenticating else { return }
        guard error == nil else {
            fail(String(localized: "Bicino characteristics are unavailable"))
            return
        }
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case authUUID: authCharacteristic = characteristic
            case navigationUUID: navigationCharacteristic = characteristic
            case routeUUID: routeCharacteristic = characteristic
            case gpsUUID: gpsCharacteristic = characteristic
            case workoutUUID: workoutCharacteristic = characteristic
            case rideAutomationUUID:
                rideAutomationCharacteristic = characteristic
            default: break
            }
        }
        guard let authCharacteristic,
              let navigationCharacteristic,
              routeCharacteristic != nil,
              gpsCharacteristic != nil else {
            fail(String(localized: "Bicino firmware is missing Watch ride channels"))
            return
        }
        peripheral.setNotifyValue(true, for: authCharacteristic)
        peripheral.setNotifyValue(true, for: navigationCharacteristic)
        if let rideAutomationCharacteristic {
            peripheral.setNotifyValue(true, for: rideAutomationCharacteristic)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard self.peripheral?.identifier == peripheral.identifier,
              transportStateMachine.phase == .authenticating else { return }
        guard error == nil, characteristic.isNotifying else {
            fail(String(localized: "Bicino notifications could not be enabled"))
            return
        }
        if authCharacteristic?.isNotifying == true,
           navigationCharacteristic?.isNotifying == true,
           (rideAutomationCharacteristic == nil
                || rideAutomationCharacteristic?.isNotifying == true) {
            beginAuthentication()
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard self.peripheral?.identifier == peripheral.identifier,
              error == nil,
              let value = characteristic.value else { return }
        if characteristic.uuid == authUUID {
            handleAuthNotification(value)
        } else if characteristic.uuid == navigationUUID {
            handleNavigationNotification(value)
        } else if characteristic.uuid == rideAutomationUUID {
            handleRideAutomationNotification(value)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard self.peripheral?.identifier == peripheral.identifier,
              transportStateMachine.acceptsWriterCallbacks,
              let pending = pendingATTWrite,
              pending.peripheralID == peripheral.identifier,
              pending.connectionGeneration == connectionGeneration,
              pending.characteristicID == characteristic.uuid else {
            return
        }
        writerWatchdogTask?.cancel()
        writerWatchdogTask = nil
        pendingATTWrite = nil
        writeWithResponseInFlight = false
        recordTransportDiagnostic(
            kind: .attCompleted,
            latencyMs: max(0, Int((
                ProcessInfo.processInfo.systemUptime -
                    pending.startedAtUptime
            ) * 1_000))
        )
        if error != nil {
            fail(String(localized: "Bicino rejected a Watch BLE write"))
            return
        }
        _ = reduceTransport(.writerChanged(
            generation: transportStateMachine.generation,
            state: .idle
        ))
        drainQueue()
    }

    func peripheralIsReady(
        toSendWriteWithoutResponse peripheral: CBPeripheral
    ) {
        guard self.peripheral?.identifier == peripheral.identifier,
              transportStateMachine.acceptsWriterCallbacks else { return }
        withoutResponseWatchdogTask?.cancel()
        withoutResponseWatchdogTask = nil
        _ = reduceTransport(.writerChanged(
            generation: transportStateMachine.generation,
            state: .idle
        ))
        drainQueue()
    }
}

extension WatchDeviceLink: WatchNavigationDeviceLinking {}

private extension Data {
    func trimmingTrailingTransportBytes() -> Data {
        var end = endIndex
        while end > startIndex {
            let byte = self[index(before: end)]
            guard byte == 0 || byte == 0x0A || byte == 0x0D || byte == 0x20
            else { break }
            end = index(before: end)
        }
        return self[startIndex..<end]
    }
}
