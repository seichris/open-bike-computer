import Combine
import Foundation
import HealthKit

/// Ride upload on this phone. Every change goes
/// through one `StravaRideUploadRecordKeeper`, so a pass and the rider never
/// write over each other.
@MainActor
final class StravaRideUploadService: ObservableObject {
    /// The record as last changed. Rows, the switch and the minimums read it.
    @Published private(set) var state: StravaRideUploadStoredState
    /// What the server said of this phone's connection, as upload needs it.
    @Published private(set) var connection: StravaRideUploadConnection = .notConnected
    /// The record could not be read yet (before the first unlock).
    @Published private(set) var isLocked = false
    @Published private(set) var lastBlocker: StravaRideUploadBlocker?

    private let keeper: StravaRideUploadRecordKeeper?
    private let client: StravaIntegrationClient
    let healthReader: StravaRideHealthReader
    private let session: URLSession
    private let now: @Sendable () -> Date
    var mayStartFile: @MainActor @Sendable () -> Bool = { false }
    var onRequest: (Bool) -> Void = { _ in }
    /// Every connection status a pass reads, so Profile and Account show the
    /// connection upload works with.
    var onStatus: (StravaConnectionStatusV1) -> Void = { _ in }
    var onDisconnect: () -> Void = {}
    /// iOS asked for Health access and the rider may have given it, whichever
    /// screen the question came from.
    var onHealthAccess: () -> Void = {}
    @Published private(set) var candidates: [StravaRideUploadCandidate] = []
    @Published private(set) var healthError = false
    @Published var refreshUnavailable = false
    @Published var deliveryUnavailable = false
    @Published private(set) var ending: StravaConnectionEndingV1?
    private var generation = 0
    private var rideRefreshes = 0

    var hasWork: Bool { settings.automatic || hasOutstandingRides }
    var hasOutstandingRides: Bool {
        state.ledger.records.contains {
            $0.send != nil || [.pending, .waitingForPiece, .sending, .confirming, .waitingForPermission].contains($0.state)
        }
    }

    /// When an early empty ride can be read from Health once more.
    var nextRecheck: Date? { state.ledger.nextRecheck(settings: settings, now: now()) }

    /// Reads the list of rides. Of two reads under way the later one counts,
    /// so a read from before a change of access cannot replace it.
    func refreshRides() async {
        rideRefreshes += 1
        let refresh = rideRefreshes
        do {
            let rides = try await healthReader.candidates(endingFrom: Date(timeIntervalSince1970: 946684800))
                .sorted { $0.endDate > $1.endDate }
            guard refresh == rideRefreshes else { return }
            candidates = rides
            healthError = false
        } catch {
            if refresh == rideRefreshes, !Task.isCancelled { healthError = true }
        }
    }

    private var passRunning = false

    init(
        client: StravaIntegrationClient,
        healthStore: HKHealthStore,
        appBundleID: String,
        store: StravaRideUploadStore? = try? .standard(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.client = client
        self.healthReader = StravaRideHealthReader(healthStore: healthStore, appBundleID: appBundleID)
        self.keeper = store.map(StravaRideUploadRecordKeeper.init(store:))
        self.session = StravaRideUploadTransport.makeSession()
        self.now = now
        self.state = StravaRideUploadStoredState()
        keeper?.setOnChange { [weak self] in
            guard let self else { return }
            Task { @MainActor in self.publish() }
        }
        reload()
    }

    // MARK: What the screens read

    var settings: StravaRideUploadSettings { state.settings }

    /// Rides waiting for the rider's answer about the account connected now.
    var heldRideCount: Int {
        state.ledger.heldRides(currentAuthorizationID: connection.authorizationID).count
    }

    // MARK: Connection

    /// Applies the server's connection status. The switch goes off when the
    /// connection ends or another authorization takes its place.
    func update(connection status: StravaConnectionStatusV1) {
        // A status the server did not give (the placeholder before the first
        // answer, or the integration switched off on the server) says nothing
        // about this phone's connection, so it changes nothing.
        guard status.enabled else {
            generation += 1
            connection = .notConnected
            return
        }
        if let ended = status.ended, state.shows(ended) { ending = ended }
        let connection = StravaRideUploadConnection(
            connected: status.connected,
            authorizationID: status.connected ? status.authorization?.id : nil,
            mayUpload: status.mayUploadActivities,
            uploadAvailable: status.activityUploadAvailable
        )
        let changed = self.connection != connection
        if changed { generation += 1 }
        self.connection = connection
        // A connected status without an authorization ID says nothing about
        // which rides belong to it.
        guard !status.connected || connection.authorizationID != nil else { return }
        let now = now()
        mutate { $0.reconcile(with: connection, now: now) }
        if changed { onRequest(false) }
    }

    /// The rider has read the notice. It stays away for this ending, also
    /// when the server repeats it or the app starts again.
    func dismissEnding() {
        guard let ending else { return }
        self.ending = nil
        mutate { $0.dismissedEnding = StravaRideUploadStoredState.DismissedEnding(ending) }
    }

    /// The authorization to ask the server about, to learn what became of it.
    var lastAuthorizationID: String? { state.lastAuthorizationID }

    /// After this phone disconnected: the record is removed, and a new one
    /// with a new ID starts. A pass that is running stores nothing more.
    func pauseForDisconnect() {
        generation += 1
        connection = .notConnected
        onDisconnect()
    }

    func clearRecord() throws {
        pauseForDisconnect()
        guard let keeper else { throw StravaRideUploadStoreError.locked }
        keeper.clear()
        if keeper.hasStorageError { throw StravaRideUploadStoreError.locked }
        ending = nil
        publish()
    }

    // MARK: The switch and the minimums

    /// Turns the switch on. False when the rider has to sign in first (or
    /// upload is paused); the screen then opens the sign-in.
    @discardableResult
    func setAutomatic(_ on: Bool) -> Bool {
        guard on else {
            mutate { $0.settings.turnOff() }
            onRequest(false)
            return !settings.automatic
        }
        let connection = connection
        guard StravaOAuthPurposeV1.uploadsEnabled else { return false }
        guard !connection.switchNeedsSignIn, connection.uploadAvailable else { return false }
        let now = now()
        defer { onRequest(false) }
        return mutate { state -> Bool in
            _ = state.turnUploadOn(connection: connection, now: now)
            return state.settings.automatic
        } ?? false
    }

    func setMinimums(distanceMeters: Double, durationSeconds: TimeInterval) {
        mutate {
            $0.settings.minimumDistanceMeters = max(0, distanceMeters)
            $0.settings.minimumDurationSeconds = max(0, durationSeconds)
        }
    }

    // MARK: The rider's actions

    /// **Upload**, **Send again** or **Send without map** for one ride, after
    /// the rider confirmed the question about it. The result is decided on
    /// the latest record, also while a pass runs. An answer for an account
    /// the phone has left since counts for nothing: the rider is asked again.
    @discardableResult
    func requestSend(
        _ candidate: StravaRideUploadCandidate, confirmed question: StravaRideSendQuestion
    ) -> StravaRideRiderRequestResult {
        guard StravaOAuthPurposeV1.uploadsEnabled else { return .uploadPaused }
        if let problem = connection.requestProblem { return problem }
        guard let authorizationID = connection.authorizationID else { return .needsSignIn }
        guard question.authorizationID == authorizationID else { return .needsAccountChoice }
        let now = now()
        defer { onRequest(false) }
        return mutate {
            $0.ledger.requestByRider(
                candidate, authorizationID: authorizationID, withoutMap: question.withoutMap,
                accountChosen: question.accountChanged, now: now
            )
        } ?? .notStored
    }

    /// The rider's answer for every held ride.
    func answerHeldRides(send: Bool) {
        guard let authorizationID = connection.authorizationID else { return }
        let now = now()
        defer { onRequest(false) }
        mutate { _ = $0.ledger.answerHeldRides(send: send, authorizationID: authorizationID, now: now) }
    }

    /// Asks iOS for the read permissions upload needs, the route among them.
    func requestHealthAccess() async throws {
        guard StravaOAuthPurposeV1.uploadsEnabled else {
            try await healthReader.requestMapAccess()
            onHealthAccess()
            return
        }
        try await healthReader.requestReadAccess()
        onHealthAccess()
    }

    // MARK: Passes

    /// Takes new rides from Health while the switch is on, delivers the
    /// reports still due, learns the rides' states from the server, and moves
    /// every ride that may go one step on.
    @discardableResult
    func runPass(look: Bool = false) async -> StravaRideUploadBlocker? {
        guard StravaOAuthPurposeV1.uploadsEnabled else { return .uploadPaused }
        guard !passRunning else { return .waiting }
        guard !isLocked, let keeper else { return .storage }
        passRunning = true
        defer { passRunning = false }
        if let blocker = await readConnection() {
            if blocker == .waiting { lastBlocker = .waiting }
            return blocker
        }
        guard connection.connected else { lastBlocker = .notConnected; return .notConnected }
        guard !keeper.hasStorageError else { lastBlocker = .storage; return .storage }
        let settings = keeper.state.settings
        if settings.automatic, let since = settings.enabledSince {
            let expected = generation
            do {
                let earliest = max(since, now().addingTimeInterval(-StravaRideUploadLedger.unaskedRideSeconds))
                let recent = try await healthReader.candidates(endingFrom: earliest)
                guard !Task.isCancelled, expected == generation else { return .connectionChanged }
                let now = now()
                mutate { $0.ledger.note(recent, settings: $0.settings, now: now) }
                healthError = false
            } catch {
                healthError = true
            }
        }
        // Reports and ride states go out in any wake. Whether a file may
        // start is asked by the pass itself, before it asks for a grant.
        guard !Task.isCancelled else { return .notNow }
        let expected = generation
        let connection = connection
        let blocker = await keeper.runPass(connection: connection, look: look, environment: environment())
        publish()
        lastBlocker = keeper.hasStorageError ? .storage : blocker
        if !Task.isCancelled, expected == generation,
           StravaUploadExecution.readsConnectionAgain(after: blocker, connection: connection) {
            // The screens and the next pass go by what the server says now.
            _ = await readConnection()
        }
        return lastBlocker
    }

    /// Reads the connection from the server and applies it, unless it
    /// changed on the phone meanwhile. Nil when it was applied.
    private func readConnection() async -> StravaRideUploadBlocker? {
        let before = generation
        guard let status = try? await client.connectionStatus(authorizationID: lastAuthorizationID) else {
            return .waiting
        }
        guard !Task.isCancelled, generation == before else { return .connectionChanged }
        update(connection: status)
        onStatus(status)
        return nil
    }

    // MARK: Plumbing

    private func reload() {
        guard let keeper else { isLocked = true; return }
        do {
            try keeper.load(now: now())
            isLocked = false
            publish()
        } catch {
            isLocked = true
        }
    }

    /// Reads the record again, as after the first unlock.
    func reloadIfLocked() {
        if isLocked { reload() }
    }

    private func publish() {
        if let keeper { state = keeper.state }
    }

    @discardableResult
    private func mutate<Result>(
        _ action: @escaping @Sendable (inout StravaRideUploadStoredState) -> Result
    ) -> Result? {
        guard !isLocked, let keeper else { return nil }
        let result = keeper.mutate(action)
        if keeper.hasStorageError { lastBlocker = .storage; return nil }
        publish()
        return result
    }

    private func environment() -> StravaRideUploadEnvironment {
        let client = client
        let reader = healthReader
        let expected = generation
        return StravaRideUploadEnvironment(
            now: now,
            snapshot: { try await reader.snapshot($0) },
            requestSend: { try await client.requestRideSend($0) },
            report: { try await client.reportRideSend($0) },
            rideStates: { try await client.rideStates($0) },
            post: StravaRideUploadTransport.post(using: session),
            // The keeper stores the pass's record.
            save: { _ in false },
            mayStartFile: { @MainActor [weak self] in
                guard let self, self.generation == expected else { return false }
                return self.mayStartFile()
            }
        )
    }
}
