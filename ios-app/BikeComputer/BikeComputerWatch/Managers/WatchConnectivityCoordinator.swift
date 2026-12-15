import Foundation
import WatchConnectivity
import WatchKit

private final class WatchConnectivityBackgroundWorkTracker:
    @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var hasWork: Bool {
        lock.lock()
        defer { lock.unlock() }
        return count > 0
    }

    func begin() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    func finish() {
        lock.lock()
        count = max(count - 1, 0)
        lock.unlock()
    }
}

/// The sole production owner of `WCSession.default` on Apple Watch.
@MainActor
final class WatchConnectivityCoordinator: NSObject {
    var onApplicationContext: (([String: Any]) -> Void)?
    var acceptedBikeComputer: (() -> WatchSelectedBikeComputerV1?)?
    var onControllerCredentialsChanged: (() -> Void)?
    var onDirectRidePreparationResponse:
        ((WatchDirectRidePreparationRequestV1,
          WatchDirectRidePreparationResponseV1) -> Void)?
    var onDirectRidePreparationSubmissionFailure:
        ((WatchDirectRidePreparationRequestV1) -> Void)?
    var onDirectRidePreparationAvailabilityChanged: (() -> Void)?
    var onDirectRideReconciliationRequest:
        ((WatchDirectRideReconciliationRequestV1) -> Void)?
    var onBackgroundContentStateChanged: (() -> Void)?

    private let session: WCSession?
    private let routeLibrary: WatchRouteLibrary
    private let controllerCredentialStore: WatchControllerCredentialStore
    private let defaults: UserDefaults
    private var hasActivated = false
    private var workoutHealthSetupSnapshot:
        WorkoutHealthSetupSnapshotV1?
    private let pendingTransportDiagnosticsKey =
        "watchConnectivity.pendingBLETransportDiagnostics.v1"
    private let inFlightTransportDiagnosticsKey =
        "watchConnectivity.inFlightBLETransportDiagnostics.v1"
    private let inFlightDirectRideReleaseKey =
        "watchConnectivity.inFlightDirectRideReleases.v1"
    private var directRideReleaseRetryTask: Task<Void, Never>?
    private var activationFailed = false
    private nonisolated let backgroundWorkTracker =
        WatchConnectivityBackgroundWorkTracker()

    /// A WatchConnectivity refresh task must stay alive until the session has
    /// activated and every queued background payload has reached its delegate.
    /// An activation failure is terminal for this wake and should release the
    /// task instead of making watchOS expire it.
    /// Sends a saved-route detour relay request to the reachable paired
    /// iPhone and returns its reply. Unreachable means no Valhalla leg.
    func sendBicycleDetourRelay(_ data: Data) async throws -> Data {
        guard let session, session.activationState == .activated, session.isReachable else {
            throw URLError(.notConnectedToInternet)
        }
        return try await withCheckedThrowingContinuation { continuation in
            session.sendMessageData(data, replyHandler: { reply in
                continuation.resume(returning: reply)
            }, errorHandler: { _ in
                continuation.resume(throwing: URLError(.cannotConnectToHost))
            })
        }
    }

    var canCompleteBackgroundDelivery: Bool {
        guard let session else { return true }
        if activationFailed { return true }
        return session.activationState == .activated &&
            !session.hasContentPending &&
            !backgroundWorkTracker.hasWork
    }

    private lazy var cyclingSensorPublisher =
        WatchCyclingSensorObservationPublisher(
            isActivated: { [weak self] in
                self?.session?.activationState == .activated
            },
            publish: { [weak self] observation in
                guard let session = self?.session,
                      session.activationState == .activated else {
                    return false
                }
                do {
                    try session.updateApplicationContext(
                        observation.merging(into: session.applicationContext)
                    )
                    return true
                } catch {
                    return false
                }
            }
        )

    func publishCyclingSensorObservation(
        _ observation: WatchCyclingSensorObservationV1
    ) {
        cyclingSensorPublisher.offer(observation)
    }

    init(
        routeLibrary: WatchRouteLibrary,
        controllerCredentialStore: WatchControllerCredentialStore,
        defaults: UserDefaults = .standard,
        session: WCSession? = WCSession.isSupported() ? .default : nil
    ) {
        self.routeLibrary = routeLibrary
        self.controllerCredentialStore = controllerCredentialStore
        self.defaults = defaults
        self.session = session
        super.init()
    }

    func activate() {
        guard let session else { return }
        if hasActivated {
            if session.activationState == .activated {
                flushPendingDirectRideReleases(using: session)
                flushPendingTransportDiagnostics(using: session)
                publishDeviceMetadata(using: session)
                cyclingSensorPublisher.flush()
            }
            return
        }
        hasActivated = true
        activationFailed = false
        session.delegate = self
        session.activate()
    }

    func refreshDeviceMetadata() {
        guard let session,
              session.activationState == .activated else { return }
        publishDeviceMetadata(using: session)
        cyclingSensorPublisher.flush()
    }

    func publishWorkoutHealthSetup(
        _ snapshot: WorkoutHealthSetupSnapshotV1
    ) {
        workoutHealthSetupSnapshot = snapshot
        guard let session,
              session.activationState == .activated else { return }
        publishDeviceMetadata(using: session)
    }

    func recordTransportDiagnostic(
        _ event: WatchBLETransportDiagnosticEventV1
    ) {
        let pending = defaults.data(forKey: pendingTransportDiagnosticsKey)
            .flatMap { WatchBLETransportDiagnosticBatchV1.decode($0) }
        let producerKey = "watch.transport-diagnostics.producer.v1"
        let producer = defaults.string(forKey: producerKey).flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(producer.uuidString, forKey: producerKey)
        let lossKey = "watch.transport-diagnostics.dropped.v1"
        let prior = max(defaults.integer(forKey: lossKey), pending?.droppedEventCount ?? 0)
        let batch = WatchBLETransportDiagnosticBatchV1(events: (pending?.events ?? []) + [event],
            producerID: producer, droppedEventCount: prior)
        if let data = try? batch.encoded() {
            defaults.set(batch.droppedEventCount ?? prior, forKey: lossKey)
            defaults.set(data, forKey: pendingTransportDiagnosticsKey)
        }
        guard let session else { return }
        flushPendingTransportDiagnostics(using: session)
    }

    func sendDirectRidePreparation(
        operation: WatchDirectRidePreparationOperationV1,
        deviceID: String,
        preparationID: UUID,
        requestID: UUID
    ) -> WatchDirectRidePreparationSubmissionDispositionV1 {
        guard let intent = try? WatchDirectRidePreparationIntentV1(
            preparationID: preparationID,
            operation: operation,
            deviceID: deviceID
        ), let request = try? intent.request(requestID: requestID),
              let payload = try? request.encoded() else {
            return .encodingFailed
        }
        guard let session else { return .transportUnavailable }

        if operation == .release {
            // Admit releases into a local outbox even before WCSession has
            // activated. Once handed to transferUserInfo, WatchConnectivity
            // owns the durable delivery across temporary unreachability.
            enqueuePendingDirectRideRelease(payload)
            flushPendingDirectRideReleases(using: session)
            return .submitted
        }
        guard session.activationState == .activated else {
            // A failed activation is terminal for this wake; only a pending
            // one is worth waiting for.
            return activationFailed ? .transportUnavailable : .activationPending
        }
        guard session.isReachable else { return .counterpartUnreachable }
        session.sendMessageData(payload) { [weak self] responseData in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let response = try?
                        WatchDirectRidePreparationResponseV1.decode(
                            responseData
                        ), response.requestID == request.requestID else {
                    self.onDirectRidePreparationSubmissionFailure?(request)
                    return
                }
                self.onDirectRidePreparationResponse?(request, response)
            }
        } errorHandler: { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onDirectRidePreparationSubmissionFailure?(request)
            }
        }
        return .submitted
    }

    fileprivate func activationDidComplete(
        _ state: WCSessionActivationState,
        error: Error?
    ) {
        activationFailed = error != nil || state != .activated
        onDirectRidePreparationAvailabilityChanged?()
        guard error == nil, state == .activated, let session else {
            onBackgroundContentStateChanged?()
            return
        }
        flushPendingDirectRideReleases(using: session)
        flushPendingTransportDiagnostics(using: session)
        publishDeviceMetadata(using: session)
        cyclingSensorPublisher.flush()
        receivePhoneContext(session.receivedApplicationContext)
        onBackgroundContentStateChanged?()
    }

    private func receivePhoneContext(_ context: [String: Any]) {
        onApplicationContext?(context)
        // Reply with persisted state even if the incoming selection was stale.
        publishSelectionReceiptIfNeeded()
    }

    private func publishSelectionReceiptIfNeeded() {
        guard let session, session.activationState == .activated,
              let selection = acceptedBikeComputer?() else { return }
        var context = session.applicationContext
        let key = WatchSelectedBikeComputerV1.receiptContextKey
        if let data = context[key] as? Data,
           (try? WatchSelectedBikeComputerV1.decode(data)) == selection {
            return
        }
        guard let data = try? selection.encoded() else { return }
        context[key] = data
        try? session.updateApplicationContext(context)
    }

    fileprivate func reachabilityDidChange() {
        publishSelectionReceiptIfNeeded()
        onDirectRidePreparationAvailabilityChanged?()
        cyclingSensorPublisher.flush()
        if let session {
            flushPendingDirectRideReleases(using: session)
            flushPendingTransportDiagnostics(using: session)
        }
    }

    private let pendingDirectRideReleaseKey =
        "watchConnectivity.pendingDirectRideReleases.v1"

    private func enqueuePendingDirectRideRelease(_ payload: Data) {
        var pending = defaults.array(
            forKey: pendingDirectRideReleaseKey
        ) as? [Data] ?? []
        let incoming = try? WatchDirectRidePreparationRequestV1.decode(payload)
        pending.removeAll { existing in
            guard let incoming,
                  let decoded = try?
                    WatchDirectRidePreparationRequestV1.decode(existing) else {
                return false
            }
            return decoded.operation == .release &&
                decoded.deviceID == incoming.deviceID &&
                decoded.preparationID == incoming.preparationID
        }
        pending.append(payload)
        if pending.count > 16 {
            pending.removeFirst(pending.count - 16)
        }
        defaults.set(pending, forKey: pendingDirectRideReleaseKey)
    }

    private func flushPendingDirectRideReleases(using session: WCSession) {
        guard session.activationState == .activated else { return }
        reconcileDirectRideReleasesInFlight(using: session)
        let inFlight = defaults.array(
            forKey: inFlightDirectRideReleaseKey
        ) as? [Data] ?? []
        let pending = defaults.array(
            forKey: pendingDirectRideReleaseKey
        ) as? [Data] ?? []
        // Retry the interactive path when reachability returns, including
        // releases already owned by WatchConnectivity's durable transfer.
        for payload in WatchDirectRidePreparationPolicyV1
            .interactiveReleasePayloads(
                pending: pending,
                inFlight: inFlight,
                activated: session.activationState == .activated,
                reachable: session.isReachable
            ) {
            // Neither a lost reply nor a failed attempt removes the durable
            // transfer. Duplicate releases use the phone's existing fences.
            session.sendMessageData(payload, replyHandler: { _ in },
                                    errorHandler: { _ in })
        }
        guard inFlight.isEmpty else { return }
        guard !pending.isEmpty else { return }
        defaults.set(pending, forKey: inFlightDirectRideReleaseKey)
        defaults.removeObject(forKey: pendingDirectRideReleaseKey)
        for payload in pending {
            session.transferUserInfo([
                WatchDirectRidePreparationRequestV1.userInfoPayloadKey:
                    payload,
            ])
        }
    }

    private func reconcileDirectRideReleasesInFlight(
        using session: WCSession
    ) {
        let outstanding = session.outstandingUserInfoTransfers.compactMap {
            $0.userInfo[
                WatchDirectRidePreparationRequestV1.userInfoPayloadKey
            ] as? Data
        }.filter {
            guard let request = try?
                    WatchDirectRidePreparationRequestV1.decode($0) else {
                return false
            }
            return request.operation == .release
        }
        let recorded = defaults.array(
            forKey: inFlightDirectRideReleaseKey
        ) as? [Data] ?? []
        for abandoned in recorded where !outstanding.contains(abandoned) {
            enqueuePendingDirectRideRelease(abandoned)
        }
        if outstanding.isEmpty {
            defaults.removeObject(forKey: inFlightDirectRideReleaseKey)
        } else {
            defaults.set(outstanding, forKey: inFlightDirectRideReleaseKey)
        }
    }

    private func directRideReleaseDidFinish(data: Data, error: Error?) {
        var inFlight = defaults.array(
            forKey: inFlightDirectRideReleaseKey
        ) as? [Data] ?? []
        if let index = inFlight.firstIndex(of: data) {
            inFlight.remove(at: index)
        }
        if inFlight.isEmpty {
            defaults.removeObject(forKey: inFlightDirectRideReleaseKey)
        } else {
            defaults.set(inFlight, forKey: inFlightDirectRideReleaseKey)
        }
        if error != nil {
            enqueuePendingDirectRideRelease(data)
            scheduleDirectRideReleaseRetry()
            return
        }
        guard inFlight.isEmpty, let session else { return }
        flushPendingDirectRideReleases(using: session)
    }

    private func scheduleDirectRideReleaseRetry() {
        guard directRideReleaseRetryTask == nil else { return }
        directRideReleaseRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self else { return }
            self.directRideReleaseRetryTask = nil
            guard let session = self.session else { return }
            self.flushPendingDirectRideReleases(using: session)
        }
    }

    private func flushPendingTransportDiagnostics(using session: WCSession) {
        guard session.activationState == .activated else { return }
        reconcileTransportDiagnosticsInFlight(using: session)
        guard defaults.data(forKey: inFlightTransportDiagnosticsKey) == nil,
              let data = defaults.data(
                forKey: pendingTransportDiagnosticsKey
              ),
              WatchBLETransportDiagnosticBatchV1.decode(data) != nil else {
            return
        }
        defaults.set(data, forKey: inFlightTransportDiagnosticsKey)
        defaults.removeObject(forKey: pendingTransportDiagnosticsKey)
        session.transferUserInfo([
            WatchBLETransportDiagnosticBatchV1.userInfoPayloadKey: data,
        ])
    }

    private func reconcileTransportDiagnosticsInFlight(
        using session: WCSession
    ) {
        let outstandingData = session.outstandingUserInfoTransfers
            .compactMap {
                $0.userInfo[
                    WatchBLETransportDiagnosticBatchV1.userInfoPayloadKey
                ] as? Data
            }
            .first(where: {
                WatchBLETransportDiagnosticBatchV1.decode($0) != nil
            })
        if let outstandingData {
            defaults.set(
                outstandingData,
                forKey: inFlightTransportDiagnosticsKey
            )
            return
        }
        guard let abandoned = defaults.data(
            forKey: inFlightTransportDiagnosticsKey
        ) else { return }
        defaults.removeObject(forKey: inFlightTransportDiagnosticsKey)
        mergePendingTransportDiagnostics(abandoned)
    }

    private func transportDiagnosticsDidFinish(
        data: Data,
        error: Error?
    ) {
        if defaults.data(forKey: inFlightTransportDiagnosticsKey) == data {
            defaults.removeObject(forKey: inFlightTransportDiagnosticsKey)
        }
        if error != nil {
            mergePendingTransportDiagnostics(data)
            return
        }
        guard let session else { return }
        flushPendingTransportDiagnostics(using: session)
    }

    private func mergePendingTransportDiagnostics(_ data: Data) {
        guard let incoming = WatchBLETransportDiagnosticBatchV1.decode(data)
        else { return }
        let pending = defaults.data(forKey: pendingTransportDiagnosticsKey)
            .flatMap { WatchBLETransportDiagnosticBatchV1.decode($0) }
        let producerKey = "watch.transport-diagnostics.producer.v1"
        let producer = defaults.string(forKey: producerKey).flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(producer.uuidString, forKey: producerKey)
        let lossKey = "watch.transport-diagnostics.dropped.v1"
        let prior = max(defaults.integer(forKey: lossKey),
            max(pending?.droppedEventCount ?? 0, incoming.producerID == producer ? incoming.droppedEventCount ?? 0 : 0))
        var seen = Set<String>()
        let merged = (incoming.events + (pending?.events ?? [])).filter { event in
            seen.insert("\(event.attemptID.uuidString):\(event.sequence)").inserted
        }
        let batch = WatchBLETransportDiagnosticBatchV1(events: merged, producerID: producer,
            droppedEventCount: prior)
        guard let encoded = try? batch.encoded() else { return }
        defaults.set(batch.droppedEventCount ?? prior, forKey: lossKey)
        defaults.set(encoded, forKey: pendingTransportDiagnosticsKey)
    }

    private func publishDeviceMetadata(using session: WCSession) {
        let device = WKInterfaceDevice.current()
        let fallbackName = device.localizedModel.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty ? "Apple Watch" : device.localizedModel
        guard let metadata = try? WatchDeviceMetadataV1(
            name: device.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty ? fallbackName : device.name,
            localizedModel: fallbackName,
            systemName: device.systemName,
            systemVersion: device.systemVersion
        ), let data = try? metadata.encoded() else { return }
        var merged = session.applicationContext
        merged[WatchDeviceMetadataV1.applicationContextKey] = data
        merged[WatchRouteSyncMessageV1.supportedSchemaContextKey] = 2
        merged[WatchControllerRevocationReceiptV1.supportedContextKey] = 1
        if let workoutHealthSetupSnapshot,
           let healthData = try? workoutHealthSetupSnapshot.encoded() {
            merged[WorkoutHealthSetupSnapshotV1.applicationContextKey] =
                healthData
        }
        try? session.updateApplicationContext(merged)
    }

    fileprivate func receiveRouteFile(
        data: Data?,
        request: WatchRouteSyncMessageV1
    ) {
        let response = routeInstallResponse(data: data, request: request)
        acknowledge(response)
        onBackgroundContentStateChanged?()
    }

    fileprivate func routeInstallResponse(
        data: Data?,
        request: WatchRouteSyncMessageV1
    ) -> WatchRouteSyncMessageV1 {
        guard let data else {
            return routeAcknowledgement(
                request.identity,
                deliveryOperation: request.deliveryOperation,
                status: .rejected,
                error: "file_read"
            )
        }
        guard request.encodedByteCount == data.count else {
            return routeAcknowledgement(
                request.identity,
                deliveryOperation: request.deliveryOperation,
                status: .rejected,
                error: "byte_count"
            )
        }
        do {
            let archive = try NavigationRouteArchiveV1.decode(
                data,
                purpose: .offlineNavigation
            )
            guard WatchRouteIdentityV1(archive: archive) == request.identity else {
                throw WatchRouteLibraryError.metadataMismatch
            }
            guard archive.deleteAfter == request.deleteAfter else {
                return routeAcknowledgement(
                    request.identity,
                    deliveryOperation: request.deliveryOperation,
                    status: .rejected,
                    error: "retention_mismatch"
                )
            }
            let result = try routeLibrary.install(
                data,
                expectedIdentity: request.identity,
                deliveryOperation: request.deliveryOperation
            )
            for evictedIdentity in result.evictedIdentities {
                acknowledge(evictedIdentity, status: .evicted)
            }
            return routeAcknowledgement(request.identity, deliveryOperation: request.deliveryOperation, status: .ready)
        } catch {
            let code = Self.errorCode(for: error)
            routeLibrary.reportSyncError(code)
            return routeAcknowledgement(
                request.identity,
                deliveryOperation: request.deliveryOperation,
                status: .rejected,
                error: code
            )
        }
    }

    fileprivate func routeFileInstallResponse(
        resourceByteCount: Int?,
        data: Data?,
        request: WatchRouteSyncMessageV1
    ) -> WatchRouteSyncMessageV1 {
        switch WatchRouteFilePayloadV1.validate(
            request: request,
            resourceByteCount: resourceByteCount,
            data: data
        ) {
        case .success(let validatedData):
            routeInstallResponse(data: validatedData, request: request)
        case .failure(let error):
            routeAcknowledgement(
                request.identity,
                deliveryOperation: request.deliveryOperation,
                status: .rejected,
                error: error.rawValue
            )
        }
    }

    fileprivate func receiveUserInfo(_ userInfo: [String: Any]) {
        if receiveDirectRideReconciliation(userInfo) {
            return
        }
        if let payload = userInfo[
            WatchControllerTransportV1.userInfoPayloadKey
        ] as? Data {
            let result = receiveControllerRequest(payload)
            if let request = try? WatchControllerRequestV1.decode(payload),
               request.operation == .revoke,
               let response = try? WatchControllerResponseV1.decode(result),
               let receipt = try? WatchControllerRevocationReceiptV1(
                   request: request, response: response).encoded(),
               let session, session.activationState == .activated {
                session.transferUserInfo([
                    WatchControllerRevocationReceiptV1.userInfoPayloadKey: receipt
                ])
            }
            return
        }
        guard let request = WatchRouteSyncMessageV1(propertyList: userInfo),
              request.operation == .delete else {
            return
        }
        do {
            try routeLibrary.delete(request.identity, deliveryOperation: request.deliveryOperation)
            acknowledge(routeAcknowledgement(request.identity, deliveryOperation: request.deliveryOperation, status: .deleted))
        } catch NavigationRouteFileStoreError.notFound {
            // Deletion is idempotent: the requested exact revision is absent.
            acknowledge(routeAcknowledgement(request.identity, deliveryOperation: request.deliveryOperation, status: .deleted))
        } catch {
            let code = Self.errorCode(for: error)
            routeLibrary.reportSyncError(code)
            acknowledge(routeAcknowledgement(request.identity, deliveryOperation: request.deliveryOperation, status: .rejected, error: code))
        }
    }

    fileprivate func backgroundContentWorkDidFinish() {
        backgroundWorkTracker.finish()
        onBackgroundContentStateChanged?()
    }

    @discardableResult
    fileprivate func receiveDirectRideReconciliation(
        _ message: [String: Any]
    ) -> Bool {
        guard let payload = message[
            WatchDirectRideReconciliationRequestV1.userInfoPayloadKey
        ] as? Data else { return false }
        guard let request = try?
                WatchDirectRideReconciliationRequestV1.decode(payload) else {
            return false
        }
        onDirectRideReconciliationRequest?(request)
        return true
    }

    fileprivate func receiveControllerRequest(_ data: Data) -> Data {
        let request: WatchControllerRequestV1
        do {
            request = try WatchControllerRequestV1.decode(data)
        } catch {
            return encodedControllerResponse(
                WatchControllerResponseV1(
                    requestID: UUID(),
                    accepted: false,
                    errorCode: "invalid_request"
                )
            )
        }
        do {
            switch request.operation {
            case .proveEnrollment:
                guard let credential = request.credential,
                      let challenge = request.challenge else {
                    throw WatchControllerContractError.invalidEnvelope
                }
                try controllerCredentialStore.stage(credential)
                let proof = try WatchControllerCryptographyV1.enrollmentProof(
                    credential: credential,
                    challenge: challenge
                )
                return encodedControllerResponse(
                    WatchControllerResponseV1(
                        requestID: request.requestID,
                        accepted: true,
                        proof: proof
                    )
                )
            case .promote:
                try controllerCredentialStore.promote(
                    deviceID: request.deviceID,
                    controllerID: request.controllerID
                )
                onControllerCredentialsChanged?()
            case .revoke:
                try controllerCredentialStore.revoke(
                    deviceID: request.deviceID,
                    controllerID: request.controllerID
                )
                onControllerCredentialsChanged?()
            }
            return encodedControllerResponse(
                WatchControllerResponseV1(
                    requestID: request.requestID,
                    accepted: true
                )
            )
        } catch {
            return encodedControllerResponse(
                WatchControllerResponseV1(
                    requestID: request.requestID,
                    accepted: false,
                    errorCode: "credential_store"
                )
            )
        }
    }

    private func encodedControllerResponse(
        _ response: WatchControllerResponseV1
    ) -> Data {
        (try? response.encoded()) ?? Data()
    }

    private func acknowledge(
        _ identity: WatchRouteIdentityV1,
        status: WatchRouteSyncStatusV1,
        error: String? = nil
    ) {
        acknowledge(routeAcknowledgement(
            identity,
            deliveryOperation: routeLibrary.operationToken(for: identity),
            status: status,
            error: error
        ))
    }

    private func acknowledge(_ message: WatchRouteSyncMessageV1) {
        guard let session,
              session.activationState == .activated else { return }
        session.transferUserInfo(message.propertyList)
    }

    private func routeAcknowledgement(
        _ identity: WatchRouteIdentityV1,
        deliveryOperation: WatchRouteOperationV2? = nil,
        status: WatchRouteSyncStatusV1,
        error: String? = nil
    ) -> WatchRouteSyncMessageV1 {
        WatchRouteSyncMessageV1(
            operation: .acknowledge,
            identity: identity,
            status: status,
            errorCode: error,
            deliveryOperation: deliveryOperation
        )
    }

    private static func errorCode(for error: Error) -> String {
        switch error {
        case WatchRouteOperationJournalV2.Failure.staleOperation:
            "stale_operation"
        case WatchRouteOperationJournalV2.Failure.conflict:
            "operation_conflict"
        case WatchRouteLibraryError.metadataMismatch:
            "metadata_mismatch"
        case NavigationRouteFileStoreError.capacityExceeded:
            "capacity"
        case NavigationRouteFileStoreError.staleRevision:
            "stale_revision"
        case NavigationRouteFileStoreError.revisionConflict:
            "revision_conflict"
        case NavigationRouteFileStoreError.notFound:
            "not_found"
        case NavigationRouteFileStoreError.ioFailure:
            "storage_io"
        case NavigationRouteArchiveError.expired:
            "expired"
        case NavigationRouteArchiveError.hashMismatch:
            "hash_mismatch"
        default:
            "invalid_archive"
        }
    }
}

extension WatchConnectivityCoordinator: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor [weak self] in
            self?.activationDidComplete(activationState, error: error)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor [weak self] in
            self?.reachabilityDidChange()
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessageData messageData: Data,
        replyHandler: @escaping (Data) -> Void
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            replyHandler(self.receiveControllerRequest(messageData))
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        if message["watchDirectRideReconciliationRequestV1"] != nil {
            Task { @MainActor [weak self] in
                guard let self else {
                    replyHandler(["accepted": false])
                    return
                }
                let accepted = self.receiveDirectRideReconciliation(message)
                replyHandler(["accepted": accepted])
            }
            return
        }
        guard let immediate = WatchRouteImmediateTransferV1.decode(
            message
        ) else {
            replyHandler([:])
            return
        }
        Task { @MainActor [weak self] in
            guard let self else {
                replyHandler([:])
                return
            }
            replyHandler(self.routeInstallResponse(
                data: immediate.archiveData,
                request: immediate.install
            ).propertyList)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveApplicationContext applicationContext: [String: Any]
    ) {
        backgroundWorkTracker.begin()
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.receivePhoneContext(applicationContext)
            self.backgroundContentWorkDidFinish()
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceive file: WCSessionFile
    ) {
        // WCSession owns this temporary URL only for the callback duration.
        backgroundWorkTracker.begin()
        guard let metadata = file.metadata,
              let request = WatchRouteSyncMessageV1(
                propertyList: metadata
              ), request.operation == .install else {
            Task { @MainActor [weak self] in
                self?.backgroundContentWorkDidFinish()
            }
            return
        }
        let resourceBytes = try? file.fileURL.resourceValues(
            forKeys: [.fileSizeKey]
        ).fileSize
        let data: Data? = if let resourceBytes,
            resourceBytes > 0,
            resourceBytes <=
                NavigationRouteLimitsV1.production.maximumEncodedBytes {
            try? Data(contentsOf: file.fileURL)
        } else {
            nil
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.acknowledge(self.routeFileInstallResponse(
                resourceByteCount: resourceBytes,
                data: data,
                request: request
            ))
            self.backgroundContentWorkDidFinish()
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveUserInfo userInfo: [String: Any]
    ) {
        backgroundWorkTracker.begin()
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.receiveUserInfo(userInfo)
            self.backgroundContentWorkDidFinish()
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didFinish userInfoTransfer: WCSessionUserInfoTransfer,
        error: Error?
    ) {
        if let data = userInfoTransfer.userInfo[
            "watchDirectRidePreparationRequestV1"
        ] as? Data {
            Task { @MainActor [weak self] in
                self?.directRideReleaseDidFinish(data: data, error: error)
            }
            return
        }
        guard let data = userInfoTransfer.userInfo[
            WatchBLETransportDiagnosticBatchV1.userInfoPayloadKey
        ] as? Data else { return }
        Task { @MainActor [weak self] in
            self?.transportDiagnosticsDidFinish(data: data, error: error)
        }
    }
}
