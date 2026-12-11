import Combine
import Foundation
import HealthKit
import os
import UIKit

/// A little background time from the system for one upload pass, given back
/// as soon as the pass ends or the system asks for it. When the system asks,
/// `onExpiry` runs first, so the pass stops sending and Health is answered
/// before the app is frozen.
@MainActor
private final class StravaRideUploadBackgroundTime {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init(onExpiry: @escaping @MainActor () -> Void) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Strava ride upload") { [weak self] in
            onExpiry()
            self?.end()
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

/// Runs ride upload for the app: the rider's switch, the list of rides, and
/// one upload pass at a time.
@MainActor
final class StravaRideUploadCoordinator: ObservableObject {
    /// What the rider has to know or do before rides can go out.
    enum Notice: Equatable {
        /// Strava must be connected again with the upload permission.
        case allowUploads
        /// Health opens again once the phone has been unlocked.
        case phoneLocked
        case healthUnavailable
        /// The phone could not store the upload record.
        case storage
    }

    /// One line of the list: a recent Bicino ride and how far its upload got.
    struct Ride: Identifiable, Equatable {
        var candidate: StravaRideUploadCandidate
        var record: StravaRideUploadRecord?
        var id: UUID { candidate.workoutID }
    }

    static let listedDays: TimeInterval = 30 * 24 * 60 * 60
    static let listedRides = 12
    /// The shortest wait before the app looks at the record again by itself.
    /// No real wait is shorter (Strava is first asked about a file five
    /// seconds after taking it); this keeps a record that cannot move on
    /// from turning into a stream of requests.
    static let shortestFollowUpSeconds: TimeInterval = 5
    /// In the background a file is only sent with at least this much of the
    /// system's time left. One cut off half way can no longer be sent unasked.
    static let backgroundTimeNeededToSend: TimeInterval = 20

    private static let log = Logger(subsystem: "LetItRide.BikeComputer", category: "StravaRideUpload")

    @Published private(set) var settings = StravaRideUploadSettings()
    @Published private(set) var rides: [Ride] = []
    @Published private(set) var isWorking = false
    @Published private(set) var isTurningOn = false
    @Published private(set) var notice: Notice?

    private let strava: StravaIntegrationCoordinator
    private let client: StravaIntegrationClient
    private let reader: StravaRideHealthReader
    private let observer: StravaRideHealthObserver?
    private let makeStore: () throws -> StravaRideUploadStore
    private let isRecordingRide: () -> Bool
    private let now: @Sendable () -> Date
    private let send: @Sendable (URLRequest, Data?) async throws -> StravaRideUploadResponse
    private var box: StravaRideUploadStateBox?
    private var work: Task<Void, Never>?
    private var workAgain = false
    private var followUp: Task<Void, Never>?
    private var turnOnAfterSignIn = false
    private var cancellables = Set<AnyCancellable>()

    init(
        strava: StravaIntegrationCoordinator,
        client: StravaIntegrationClient,
        reader: StravaRideHealthReader,
        observer: StravaRideHealthObserver? = nil,
        isRecordingRide: @escaping () -> Bool,
        makeStore: @escaping () throws -> StravaRideUploadStore = { try .standard() },
        send: @escaping @Sendable (URLRequest, Data?) async throws -> StravaRideUploadResponse =
            StravaRideUploadTransport.send(using: StravaRideUploadTransport.makeSession()),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.strava = strava
        self.client = client
        self.reader = reader
        self.observer = observer
        self.isRecordingRide = isRecordingRide
        self.makeStore = makeStore
        self.send = send
        self.now = now
        // A published value arrives before the property holds it. Looking a
        // moment later lets the pass read the new connection, not the old one.
        strava.$connectionStatus
            .map { $0.connected && $0.canUploadActivities }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] canUpload in self?.uploadPermissionChanged(canUpload) }
            .store(in: &cancellables)
        // Taken as it comes: a sign-in ends with the new connection already
        // set, and a later look could see a sign-in the switch started since.
        strava.$activity
            .removeDuplicates()
            .sink { [weak self] activity in self?.stravaActivityChanged(activity) }
            .store(in: &cancellables)
    }

    /// Loads the stored record and sends what is due. Call at launch, when
    /// the app comes to the front, and when Health reports a finished ride.
    func activate() {
        guard openStore() else { return }
        followHealth()
        runPass()
    }

    /// Health received a workout or a route, perhaps while Bicino was not
    /// open. `answer` tells Health the change was handled. It is called when
    /// the passes this starts have ended, or at once when the system's
    /// background time runs out: Health stops waking an app that does not
    /// answer, and a frozen app answers nothing.
    func healthChanged(answer: @escaping () -> Void) {
        guard openStore(quietly: true) else {
            answer()
            return
        }
        Self.log.info("Health reported a change")
        // A route that was missing may be there now. This starts a pass,
        // which holds the background time it needs.
        changeLedger { ledger, moment in ledger.routeMayHaveArrived(now: moment) }
        if work != nil {
            healthAnswers.append(answer)
        } else {
            answer()
        }
    }

    /// The rider's switch. Turning it on asks Strava and Health first.
    func setAutomatic(_ on: Bool) {
        guard openStore() else { return }
        guard on else {
            turnOnAfterSignIn = false
            change {
                $0.settings.automatic = false
                $0.settings.enabledSince = nil
            }
            // The pass in flight sends nothing more once it sees this.
            stopsSending = true
            changeLedger { ledger, moment in ledger.setAsideWaitingRides(now: moment) }
            return
        }
        if StravaRideUploadTransport.probeBuildSendsNoRides {
            // Probe build: the switch only opens Strava's sign-in for the
            // upload permission. It never turns automatic upload on.
            turnOnAfterSignIn = false
            if !strava.canUploadRides { strava.connectForRideUpload() }
            return
        }
        guard strava.canUploadRides else {
            turnOnAfterSignIn = true
            strava.connectForRideUpload()
            // Another Strava task is running and no sign-in started: nothing
            // is waited for, and the rider can flip the switch again.
            if strava.activity != .authorizing { turnOnAfterSignIn = false }
            return
        }
        turnOn()
    }

    func setMinimums(distanceMeters: Double, durationSeconds: TimeInterval) {
        guard openStore() else { return }
        change {
            $0.settings.minimumDistanceMeters = max(0, distanceMeters)
            $0.settings.minimumDurationSeconds = max(0, durationSeconds)
        }
    }

    /// The rider asked for one ride to be sent, or sent again.
    func upload(_ ride: Ride) {
        // Probe build: no ride from Health is queued or sent.
        guard !StravaRideUploadTransport.probeBuildSendsNoRides else { return }
        guard openStore() else { return }
        guard strava.canUploadRides else {
            notice = .allowUploads
            return
        }
        let candidate = ride.candidate
        Task {
            // The ride's route and heart rate are read like those of an
            // automatic upload. Health asks the rider once; after that this
            // returns at once.
            do {
                try await self.reader.requestReadAccess()
            } catch {
                self.notice = .healthUnavailable
                return
            }
            self.changeLedger { ledger, moment in ledger.requestByRider(candidate, now: moment) }
        }
    }

    /// The notice's button: signs in to Strava again to allow uploads. This
    /// sign-in is for sending rides by hand and never turns the switch on.
    func connectForUploads() {
        turnOnAfterSignIn = false
        strava.connectForRideUpload()
    }

    /// Reads the list of recent rides again, for the screen.
    func refreshRides() {
        guard openStore() else { return }
        listsRides = true
        Task { await self.loadRides() }
    }

    /// The rider disconnected Strava: forget every upload record. Activities
    /// already on Strava stay there.
    func forgetEverything() {
        work?.cancel()
        stopsSending = true
        followUp?.cancel()
        turnOnAfterSignIn = false
        if box == nil { _ = openStore(quietly: true) }
        box?.erase()
        ledgerChanges = []
        workAgain = false
        notice = nil
        publish()
    }

    /// A Bicino is connected and has proved it is the rider's own. Call when
    /// that becomes true and about once a minute while it stays true.
    func noteBicinoConnected(firmwareTarget: String) {
        guard openStore(quietly: true), let box else { return }
        let moment = now()
        box.update { $0.connections.noteConnected(firmwareTarget: firmwareTarget, at: moment) }
    }

    // MARK: - Steps

    private func openStore(quietly: Bool = false) -> Bool {
        if box != nil { return true }
        do {
            let opened = try StravaRideUploadStateBox(store: try makeStore())
            // A ride left as "sending" by an earlier run of the app never got
            // its answer.
            let moment = now()
            opened.update { _ = $0.ledger.recoverInterruptedSends(now: moment) }
            if StravaRideUploadTransport.probeBuildSendsNoRides {
                // Probe build: automatic upload is never on, whatever an
                // earlier build stored.
                opened.update {
                    $0.settings.automatic = false
                    $0.settings.enabledSince = nil
                }
            }
            box = opened
            publish()
            return true
        } catch {
            if !quietly { notice = .storage }
            return false
        }
    }

    private func change(_ body: (inout StravaRideUploadStoredState) -> Void) {
        guard let box else { return }
        if !box.update(body) { notice = .storage }
        publish()
    }

    /// Listens to Health while automatic upload is on, and asks Health to
    /// wake Bicino for new workouts. Stops both when it is off.
    private func followHealth() {
        guard let observer, let box else { return }
        let wanted = box.current.settings.automatic
        guard followsHealth != wanted else { return }
        followsHealth = wanted
        if wanted {
            observer.start { [weak self] answer in
                guard let self else { return answer() }
                self.healthChanged(answer: answer)
            }
        } else {
            observer.stop()
        }
        Task { await observer.setBackgroundDelivery(wanted) }
    }

    private var followsHealth: Bool?
    private var healthAnswers: [() -> Void] = []

    private func publish() {
        let state = box?.current ?? StravaRideUploadStoredState()
        settings = state.settings
        followHealth()
        rides = rides.map { Ride(candidate: $0.candidate, record: state.ledger[$0.id]) }
    }

    /// A sign-in that the switch started has ended without the upload
    /// permission: cancelled, refused or failed. The switch stays off, and a
    /// later sign-in started for something else does not turn it on.
    private func stravaActivityChanged(_ activity: StravaIntegrationActivityV1) {
        guard activity == .idle, turnOnAfterSignIn, !strava.canUploadRides else { return }
        turnOnAfterSignIn = false
    }

    private func uploadPermissionChanged(_ canUpload: Bool) {
        if canUpload {
            if notice == .allowUploads { notice = nil }
            // Rides held only for the permission go with the next pass.
            ledgerChanges.append { ledger, moment in ledger.uploadsAllowedAgain(now: moment) }
            if turnOnAfterSignIn {
                turnOnAfterSignIn = false
                turnOn()
            }
            runPass()
        } else if settings.automatic, strava.connectionStatus.enabled {
            // The connection is known and upload is not allowed on it.
            notice = .allowUploads
        }
    }

    private func turnOn() {
        guard !isTurningOn else { return }
        isTurningOn = true
        Task {
            defer { self.isTurningOn = false }
            do {
                try await self.reader.requestReadAccess()
            } catch {
                self.notice = .healthUnavailable
                return
            }
            let moment = self.now()
            self.change {
                $0.settings.automatic = true
                // Only rides that end from now on are sent unasked.
                $0.settings.enabledSince = moment
            }
            self.notice = nil
            await self.loadRides()
        }
    }

    private func loadRides() async {
        let earliest = now().addingTimeInterval(-Self.listedDays)
        do {
            let found = try await reader.candidates(endingFrom: earliest)
                .sorted { $0.endDate > $1.endDate }
                .prefix(Self.listedRides)
            let ledger = box?.current.ledger ?? StravaRideUploadLedger()
            rides = found.map { Ride(candidate: $0, record: ledger[$0.workoutID]) }
            if notice == .phoneLocked || notice == .healthUnavailable { notice = nil }
        } catch StravaRideUploadSourceError.phoneLocked {
            notice = .phoneLocked
        } catch {
            notice = .healthUnavailable
        }
    }

    /// A change to the upload record. Only a pass touches the record, so a
    /// change made while one runs waits for the next and cannot be lost.
    private typealias LedgerChange = @Sendable (inout StravaRideUploadLedger, Date) -> Void

    private func changeLedger(_ change: @escaping LedgerChange) {
        ledgerChanges.append(change)
        runPass()
    }

    /// One pass at a time. Whatever arrives during a pass starts another
    /// when it ends, so nothing is skipped and nothing overlaps.
    private func runPass() {
        guard let box else { return }
        if work != nil {
            workAgain = true
            return
        }
        let stored = box.current
        let changes = ledgerChanges
        // Unasked sending needs the switch, a finished ride and, where the
        // connection is known, its permission. With the connection not read
        // yet, as after a launch in the background, the server decides when
        // the pass asks it for a token.
        let mayUpload = strava.canUploadRides || !strava.connectionStatus.enabled
        let sendsUnasked = !isRecordingRide() && mayUpload &&
            (stored.settings.automatic || !stored.ledger.automaticWork(now: now()).isEmpty)
        if !mayUpload, stored.settings.automatic { notice = .allowUploads }
        // Upload is allowed again; a pass that finds otherwise says so.
        if strava.canUploadRides, notice == .allowUploads { notice = nil }
        guard !changes.isEmpty || sendsUnasked else { return }
        ledgerChanges = []
        stopsSending = false
        followUp?.cancel()
        isWorking = true
        // Wherever the pass started (a Health wake, an unlock, a Bluetooth
        // wake, the follow-up timer), it holds background time until it ends.
        // The new hold begins before the previous one is given back.
        let previousTime = backgroundTime
        backgroundTime = StravaRideUploadBackgroundTime { [weak self] in self?.backgroundTimeEnded() }
        previousTime?.end()
        let epoch = box.currentEpoch
        let environment = makeEnvironment(box, epoch: epoch)
        let reader = self.reader
        work = Task { [weak self] in
            var ledger = stored.ledger
            let before = ledger
            for change in changes { change(&ledger, environment.now()) }
            var blocker: StravaRideUploadBlocker?
            // Nothing is sent on a record that is not on disk.
            if ledger != before, !box.storeLedger(ledger, fromEpoch: epoch) { blocker = .storage }
            if blocker == nil, sendsUnasked, stored.settings.automatic, let since = stored.settings.enabledSince {
                do {
                    let candidates = try await reader.candidates(endingFrom: since)
                    if ledger.note(candidates, settings: stored.settings, now: environment.now()),
                       !box.storeLedger(ledger, fromEpoch: epoch) {
                        blocker = .storage
                    }
                } catch StravaRideUploadSourceError.phoneLocked {
                    blocker = .phoneLocked
                } catch {}
            }
            // A ride the rider just asked for is pending now and goes with
            // the rest, oldest first.
            if sendsUnasked || !changes.isEmpty, mayUpload {
                for record in ledger.automaticWork(now: environment.now()) {
                    // The rider turned upload off, or disconnected Strava, or
                    // the system is about to freeze the app.
                    if blocker != nil || Task.isCancelled || self?.stopsSending != false { break }
                    if record.state != .accepted, self?.lacksTimeToSend != false { break }
                    blocker = await StravaRideUploadRunner.advance(
                        record.workoutID, in: &ledger, environment: environment
                    )
                }
            }
            // Everything was erased while the pass ran: it stored nothing
            // more and sent nothing more, and that is not a storage fault.
            if blocker == .storage, box.currentEpoch != epoch { blocker = nil }
            self?.passEnded(blocker: blocker)
        }
    }

    private var ledgerChanges: [LedgerChange] = []
    private var stopsSending = false
    private var listsRides = false
    private var backgroundTime: StravaRideUploadBackgroundTime?

    /// In the background, whether too little time is left to send a file.
    private var lacksTimeToSend: Bool {
        guard UIApplication.shared.applicationState == .background else { return false }
        return UIApplication.shared.backgroundTimeRemaining < Self.backgroundTimeNeededToSend
    }

    /// The system takes the background time back. Nothing more is started;
    /// a file already on its way is marked as sending, so it is never sent a
    /// second time unasked. Health gets its answer now, before the app is
    /// frozen, not after it wakes again.
    private func backgroundTimeEnded() {
        Self.log.info("Background time ended during an upload pass")
        stopsSending = true
        answerHealth()
    }

    private func answerHealth() {
        let answers = healthAnswers
        healthAnswers = []
        answers.forEach { $0() }
    }

    private func passEnded(blocker: StravaRideUploadBlocker?) {
        work = nil
        isWorking = false
        publish()
        if listsRides { Task { await self.loadRides() } }
        switch blocker {
        case .permissionNeeded:
            notice = .allowUploads
            strava.refreshAndRevalidate()
        case .phoneLocked:
            notice = .phoneLocked
        case .storage:
            notice = .storage
        case .waiting, nil:
            // Strava or the network asked to wait; the record says until
            // when, and the follow-up below looks again then.
            if notice == .phoneLocked || notice == .storage { notice = nil }
        }
        if workAgain || !ledgerChanges.isEmpty {
            workAgain = false
            runPass()
        }
        guard work == nil else { return }
        backgroundTime?.end()
        backgroundTime = nil
        answerHealth()
        scheduleFollowUp()
    }

    /// Strava needs a moment to turn a file into an activity, and a ride may
    /// be waiting for its route or for the network. While the app is
    /// running, look again when the record says it is time.
    private func scheduleFollowUp() {
        guard let box, blockerFree else { return }
        let moment = now()
        guard let next = box.current.ledger.nextWorkTime(now: moment) else { return }
        let delay = min(max(next.timeIntervalSince(moment), Self.shortestFollowUpSeconds), 10 * 60)
        followUp = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.runPass()
        }
    }

    private var blockerFree: Bool { notice == nil }

    private func makeEnvironment(_ box: StravaRideUploadStateBox, epoch: Int) -> StravaRideUploadEnvironment {
        let client = self.client
        let reader = self.reader
        let now = self.now
        return StravaRideUploadEnvironment(
            now: { now() },
            ride: { try await reader.ride($0) },
            accessToken: {
                do {
                    return try await client.rideUploadToken().accessToken
                } catch {
                    throw StravaRideUploadTokenError(error)
                }
            },
            send: send,
            creator: { start, end in box.current.connections.creator(from: start, to: end) },
            save: { ledger in box.storeLedger(ledger, fromEpoch: epoch) }
        )
    }
}
