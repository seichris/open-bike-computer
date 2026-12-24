import Foundation

/// Where one ride stands on its way to Strava. Health keeps the ride itself;
/// this is the only thing Bicino stores about an upload.
nonisolated enum StravaRideUploadState: String, Codable, Equatable, Sendable {
    /// Known and not sent yet, or waiting for Strava's limits.
    case pending
    /// A piece Health has not handed over yet: the route or heart rate.
    case waitingForPiece
    /// The server gives no grant: Strava's upload permission is missing, or
    /// this phone's own sign-in was not confirmed.
    case waitingForPermission
    /// Bound to a Strava authorization this phone no longer stands under.
    /// Nothing goes out without the rider's answer.
    case heldForRider
    /// A file is on its way: from this phone (a grant is held, its report may
    /// still be due), or from another iPhone of the rider.
    case sending
    /// Strava may have the ride; Bicino's server is settling it.
    case confirming
    /// On Strava. With a valid claim the row links to the activity.
    case done
    case deletedOnStrava
    /// Strava already has another activity at this time.
    case otherActivity
    /// Whether Strava has the ride cannot be told. Only the rider sends it again.
    case couldNotConfirm
    /// Not sent, for the reason stored with it.
    case failed
    /// Not uploaded: below the minimums or too old when this phone first saw it.
    case skipped
}

/// Bicino's own reason for a ride's state, from a fixed list that the screens
/// translate. Strava's wording is never stored, shown or logged.
nonisolated enum StravaRideUploadReason: String, Codable, Equatable, Sendable {
    // Waiting for a piece.
    /// iOS says the route read permission was never asked.
    case routePermissionNotAsked
    case routeNotArrived
    /// Waited two hours, or an iPhone ride: access or a lost route.
    case routeUnreadable
    case heartRateNotArrived
    case heartRateUnreadable
    // On its way.
    /// Strava's limits, or the server's share of them.
    case waitingForStrava
    case sendingFromAnotherPhone
    // Not sent. The first four are the server's own codes.
    case fileNotAccepted
    case fileUnreadable
    case limitWaitedTooLong
    case earlierActivityStillDeleting
    /// A not-sent reason this app does not know yet.
    case notSentOther
    /// A claim about another activity ran out: Strava had another activity
    /// at this time.
    case otherActivityAtThisTime
    case waitedLongerThan90Days
    /// No route and no heart rate: nothing Strava could show.
    case nothingToSend
    case fileTooLarge
    case workoutNotInHealth
    /// The rider chose not to send it to the Strava account connected now.
    case riderDeclinedAccount
    /// Bicino's server refused the request to send this ride, again a day
    /// after the ride ended. The rider can send it again.
    case requestNotAccepted
    // Not uploaded.
    case belowMinimumDistance
    case belowMinimumDuration
    case olderThan90Days
    /// The workout lasts longer than seven days: neither the server nor
    /// Strava takes it.
    case longerThanSevenDays
    /// The workout ends at or before its start, or started before 2000.
    case rideTimesInvalid

    init(serverReason: String?) {
        switch serverReason {
        case "fileNotAccepted": self = .fileNotAccepted
        case "fileUnreadable": self = .fileUnreadable
        case "limitWaitedTooLong": self = .limitWaitedTooLong
        case "earlierActivityStillDeleting": self = .earlierActivityStillDeleting
        default: self = .notSentOther
        }
    }
}

/// A claim that an activity is on Strava. It holds for 24 hours after Strava
/// last confirmed it, counted on this phone's clock from the moment the
/// confirmation arrived, less the age the server reported with it.
nonisolated struct StravaRideClaim: Codable, Equatable, Sendable {
    static let validitySeconds: TimeInterval = 24 * 60 * 60

    var activityID: String
    /// When Strava last confirmed the activity, by this phone's clock.
    var confirmedAt: Date
    /// When this phone received the confirmation.
    var receivedAt: Date

    /// A clock that reads earlier than the receipt counts as outside, so a
    /// clock that runs slow or fast, by however much, stops claiming in time.
    func isValid(at now: Date) -> Bool {
        now >= receivedAt && now.timeIntervalSince(confirmedAt) < Self.validitySeconds
    }
}

/// The outcome of this phone's send, kept until the server has it.
nonisolated struct StravaRidePendingReport: Codable, Equatable, Sendable {
    var outcome: StravaRideSendOutcome
    var uploadID: String?
    var activityID: String?
    var limitWindow: StravaLimitWindow?
    var madeAt: Date
}

/// A send this phone was granted. Written before any byte of the file leaves.
nonisolated struct StravaRideLocalSend: Codable, Equatable, Sendable {
    var sendID: String
    var attempt: Int
    var grantedAt: Date
    /// What the record said about earlier sends before this one started. A
    /// send from which Strava took nothing leaves it as it was.
    var earlierSendStartedBefore: Bool
    /// The file went without the heart rate the statistics promised.
    var withoutHeartRate: Bool?
    var report: StravaRidePendingReport?
}

nonisolated struct StravaRideUploadRecord: Codable, Equatable, Identifiable, Sendable {
    /// Health's identifier of the workout.
    var workoutID: UUID
    var startDate: Date
    var endDate: Date
    var distanceMeters: Double?
    /// When this phone first saw the workout. A Watch ride's route is waited
    /// for two hours from then.
    var firstSeenAt: Date
    var state: StravaRideUploadState
    /// Cleared with every change of state.
    var reason: StravaRideUploadReason?
    var stateChangedAt: Date
    /// Historical label of the latest send. Never selects a new export’s device.
    var creator: StravaRideCreator?
    /// The Strava authorization (Bicino's own ID) the ride belongs to.
    var authorizationID: String?
    /// The name the server gave the ride at Strava.
    var externalID: String?
    /// Not before then without the rider. Never more than a day ahead.
    var nextAttemptAt: Date?
    /// An earlier send of this ride started, by this phone or as the server
    /// told it.
    var earlierSendStarted = false
    /// The rider asked for the next send: Upload, Send again, Send without map.
    var riderAsked = false
    /// The rider chose the Strava account connected now for this ride.
    var riderChoseAccount = false
    /// The rider confirmed Send without map.
    var sendWithoutMap = false
    /// When the other pieces were ready and heart rate was still short.
    var heartRateWaitStartedAt: Date?
    /// The ride went without the heart rate its statistics promised.
    var sentWithoutHeartRate = false
    /// The server refused to answer about this ride alone; it is left out of
    /// ride states until then. Never more than a day ahead.
    var statesSkippedUntil: Date?
    var requestID: UUID?
    var send: StravaRideLocalSend?
    var claim: StravaRideClaim?

    var id: UUID { workoutID }

    init(
        workoutID: UUID, startDate: Date, endDate: Date, distanceMeters: Double?,
        firstSeenAt: Date, state: StravaRideUploadState, authorizationID: String?
    ) {
        self.workoutID = workoutID
        self.startDate = startDate
        self.endDate = endDate
        self.distanceMeters = distanceMeters
        self.firstSeenAt = firstSeenAt
        self.state = state
        self.stateChangedAt = firstSeenAt
        self.authorizationID = authorizationID
    }

    /// Moves to a state. The reason always goes with the move (S26), and a
    /// ride that has settled no longer carries the rider's request.
    mutating func move(to state: StravaRideUploadState, reason: StravaRideUploadReason? = nil, now: Date) {
        if self.state != state || self.reason != reason { stateChangedAt = now }
        self.state = state
        self.reason = reason
        if ![.pending, .waitingForPiece, .waitingForPermission, .sending].contains(state) {
            riderAsked = false
            riderChoseAccount = false
            sendWithoutMap = false
            nextAttemptAt = nil
            heartRateWaitStartedAt = nil
        }
        if state != .done && state != .otherActivity { claim = nil }
    }

    /// Sets the next attempt, never more than a day ahead (S22): a wait
    /// stored while the clock was wrong cannot hold a ride for long.
    mutating func wait(until date: Date?, now: Date) {
        nextAttemptAt = date.map { min($0, now.addingTimeInterval(StravaRideUploadLedger.longestWaitSeconds)) }
    }

    func isDue(at now: Date) -> Bool { (nextAttemptAt ?? .distantPast) <= now }

    /// The claim, if it still holds.
    func validClaim(at now: Date) -> StravaRideClaim? {
        claim.flatMap { $0.isValid(at: now) ? $0 : nil }
    }
}

/// A finished Bicino ride as Health lists it, before anything is read from it.
nonisolated struct StravaRideUploadCandidate: Equatable, Sendable {
    var workoutID: UUID
    var startDate: Date
    var endDate: Date
    var activeDuration: TimeInterval
    var distanceMeters: Double?
}

/// The rider's choices. The switch belongs to this phone's connection: it is
/// turned on under one authorization and goes off when that connection ends.
nonisolated struct StravaRideUploadSettings: Codable, Equatable, Sendable {
    /// Send finished rides without being asked.
    var automatic = false
    /// When the rider last turned upload on. Earlier rides are not taken by
    /// themselves.
    var enabledSince: Date?
    /// The authorization the switch was turned on under.
    var enabledAuthorizationID: String?
    var minimumDistanceMeters: Double = 0
    var minimumDurationSeconds: TimeInterval = 0
    /// The switch went off by itself, because the connection ended or another
    /// authorization took its place. Cleared when the rider turns it on.
    var turnedOffByItself = false

    mutating func turnOn(authorizationID: String, now: Date) {
        automatic = true
        enabledSince = now
        enabledAuthorizationID = authorizationID
        turnedOffByItself = false
    }

    mutating func turnOff() {
        automatic = false
        turnedOffByItself = false
    }

    mutating func turnOffByItself() {
        guard automatic else { return }
        automatic = false
        turnedOffByItself = true
    }

    /// Why the minimums leave this ride out, or nil. A distance Health does
    /// not know counts as 0 m, so only a minimum of zero lets it through.
    func belowMinimum(_ candidate: StravaRideUploadCandidate) -> StravaRideUploadReason? {
        if (candidate.distanceMeters ?? 0) < minimumDistanceMeters { return .belowMinimumDistance }
        return candidate.activeDuration < minimumDurationSeconds ? .belowMinimumDuration : nil
    }
}

/// What the server says about this phone's Strava connection, as upload needs it.
nonisolated struct StravaRideUploadConnection: Equatable, Sendable {
    var connected: Bool
    /// Bicino's own ID of the authorization this phone stands under.
    var authorizationID: String?
    /// The authorization holds `activity:write` and this phone's own sign-in
    /// was confirmed: the server gives this phone grants.
    var mayUpload: Bool
    /// The server's switch for incidents is not set to off.
    var uploadAvailable: Bool

    static let notConnected = StravaRideUploadConnection(
        connected: false, authorizationID: nil, mayUpload: false, uploadAvailable: false
    )

    /// Turning the switch on needs no sign-in only when the server would give
    /// this phone grants now.
    var switchNeedsSignIn: Bool { !(connected && authorizationID != nil && mayUpload) }

    /// Connected, and the server's switch is off. A status not known yet is
    /// not a pause.
    var isPaused: Bool { connected && !uploadAvailable }

    /// Why a rider's request cannot be taken now, or nil. Screens and sender
    /// both ask here, so no button offers what the sender would drop.
    var requestProblem: StravaRideRiderRequestResult? {
        if switchNeedsSignIn { return .needsSignIn }
        return uploadAvailable ? nil : .uploadPaused
    }
}

/// What became of the rider's tap on one ride.
nonisolated enum StravaRideRiderRequestResult: Equatable, Sendable {
    case queued
    /// The ride belongs to another Strava authorization: ask the rider first.
    case needsAccountChoice
    /// Nothing to do: it is on its way, or on Strava.
    case nothingToDo
    /// The server would give this phone no grant: the rider signs in first.
    case needsSignIn
    case uploadPaused
    /// The record could not be stored, so nothing was queued.
    case notStored
}

/// Every ride Bicino knows about for Strava, and the rules for moving one on.
nonisolated struct StravaRideUploadLedger: Codable, Equatable, Sendable {
    /// Finished rides are forgotten this long after they settled; Health
    /// still has them. The server keeps its row as long.
    static let retentionSeconds: TimeInterval = 180 * 24 * 60 * 60
    static let maximumRecords = 200
    /// Nothing that ended longer ago goes out without the rider asking.
    static let unaskedRideSeconds: TimeInterval = 90 * 24 * 60 * 60
    /// The longest wait this phone stores.
    static let longestWaitSeconds: TimeInterval = 24 * 60 * 60
    /// Strava's IDs are kept at most this long.
    static let stravaIDSeconds: TimeInterval = 7 * 24 * 60 * 60
    /// How far past the forgotten time a ride still counts as forgotten. A
    /// date comes back from the store a hair earlier or later than it went
    /// in, so the end of a forgotten ride as Health reports it can lie just
    /// after the stored mark. Rides of one rider end much further apart.
    static let forgottenMarginSeconds: TimeInterval = 1
    /// States from which nothing moves without the rider or the server.
    static let finishedStates: Set<StravaRideUploadState> = [
        .done, .deletedOnStrava, .otherActivity, .couldNotConfirm, .failed, .skipped,
    ]

    var records: [StravaRideUploadRecord] = []
    /// Rides that ended at or before this instant were known once and have
    /// been forgotten. Health still lists them, so without this line they
    /// would be taken for new rides and sent a second time.
    var forgottenThrough: Date?

    subscript(workoutID: UUID) -> StravaRideUploadRecord? {
        records.first { $0.workoutID == workoutID }
    }

    // MARK: Taking rides

    /// Adds new Health rides and rechecks an early empty export once after sync.
    /// A ride that ended before the switch was last turned on is not taken
    /// (forward only), nor one from the time whose records were forgotten.
    /// Returns true when anything changed.
    @discardableResult
    mutating func note(
        _ candidates: [StravaRideUploadCandidate],
        settings: StravaRideUploadSettings,
        now: Date
    ) -> Bool {
        guard settings.automatic, let enabledSince = settings.enabledSince,
              let authorizationID = settings.enabledAuthorizationID else { return false }
        var changed = false
        for candidate in candidates.sorted(by: { $0.endDate < $1.endDate }) {
            guard candidate.endDate >= enabledSince, candidate.endDate <= now,
                  !endedInForgottenTime(candidate.endDate) else { continue }
            if let index = index(of: candidate.workoutID) {
                guard let window = Self.recheckWindow(of: records[index], settings: settings),
                      window.contains(now), settings.belowMinimum(candidate) == nil else { continue }
                records[index].move(to: .pending, now: now)
                changed = true
                continue
            }
            var record = StravaRideUploadRecord(
                workoutID: candidate.workoutID,
                startDate: candidate.startDate,
                endDate: candidate.endDate,
                distanceMeters: candidate.distanceMeters,
                firstSeenAt: now,
                state: .pending,
                authorizationID: authorizationID
            )
            if let problem = StravaRideServerAPI.rideTimesProblem(start: candidate.startDate, end: candidate.endDate) {
                // The server would refuse it, and every list it is in.
                record.move(to: .skipped, reason: problem, now: now)
            } else if now.timeIntervalSince(candidate.endDate) > Self.unaskedRideSeconds {
                record.move(to: .skipped, reason: .olderThan90Days, now: now)
            } else if let problem = settings.belowMinimum(candidate) {
                record.move(to: .skipped, reason: problem, now: now)
            }
            records.append(record)
            changed = true
        }
        if changed { prune(now: now) }
        return changed
    }

    /// When an early empty export is read from Health once more, or nil. A
    /// Watch delivery can precede usable track points, so only a failure from
    /// the ride's first minute counts, within the normal sample wait. Never
    /// reopens a grant or an attempted POST.
    private static func recheckWindow(
        of record: StravaRideUploadRecord, settings: StravaRideUploadSettings
    ) -> Range<Date>? {
        let opens = record.endDate.addingTimeInterval(60)
        guard settings.automatic, let enabledSince = settings.enabledSince,
              record.state == .failed, record.reason == .nothingToSend,
              record.authorizationID == settings.enabledAuthorizationID, record.endDate >= enabledSince,
              !record.earlierSendStarted, record.send == nil, record.requestID == nil,
              record.stateChangedAt < opens else { return nil }
        return opens..<record.endDate.addingTimeInterval(StravaRidePieces.heartRateWaitSeconds)
    }

    /// When the next early empty export may be read again; in the past while
    /// its window is open. Nil once every window has closed, so what is
    /// scheduled from it ends by itself.
    func nextRecheck(settings: StravaRideUploadSettings, now: Date) -> Date? {
        records.compactMap { Self.recheckWindow(of: $0, settings: settings) }
            .filter { $0.upperBound > now }.map(\.lowerBound).min()
    }

    /// Whether a ride that ended then belongs to the time whose records have
    /// been forgotten, and so must not be taken for a new ride.
    func endedInForgottenTime(_ endDate: Date) -> Bool {
        guard let forgottenThrough else { return false }
        return endDate <= forgottenThrough.addingTimeInterval(Self.forgottenMarginSeconds)
    }

    // MARK: The rider

    /// Upload, Send again or Send without map, for one ride. A ride bound to
    /// another Strava authorization goes only with `accountChosen`, the
    /// rider's answer to the question about the account connected now.
    @discardableResult
    mutating func requestByRider(
        _ candidate: StravaRideUploadCandidate,
        authorizationID: String,
        withoutMap: Bool = false,
        accountChosen: Bool = false,
        now: Date
    ) -> StravaRideRiderRequestResult {
        if let problem = StravaRideServerAPI.rideTimesProblem(start: candidate.startDate, end: candidate.endDate) {
            // Neither the server nor Strava takes it; the row says why.
            if let index = index(of: candidate.workoutID) {
                guard records[index].send == nil else { return .nothingToDo }
                records[index].move(to: .skipped, reason: problem, now: now)
            } else {
                var record = StravaRideUploadRecord(
                    workoutID: candidate.workoutID, startDate: candidate.startDate,
                    endDate: candidate.endDate, distanceMeters: candidate.distanceMeters,
                    firstSeenAt: now, state: .pending, authorizationID: authorizationID
                )
                record.move(to: .skipped, reason: problem, now: now)
                records.append(record)
                prune(now: now)
            }
            return .nothingToDo
        }
        guard let index = index(of: candidate.workoutID) else {
            var record = StravaRideUploadRecord(
                workoutID: candidate.workoutID, startDate: candidate.startDate,
                endDate: candidate.endDate, distanceMeters: candidate.distanceMeters,
                firstSeenAt: now, state: .pending, authorizationID: authorizationID
            )
            record.riderAsked = true
            record.sendWithoutMap = withoutMap
            records.append(record)
            prune(now: now)
            return .queued
        }
        var record = records[index]
        guard record.send == nil else { return .nothingToDo }
        switch record.state {
        case .sending, .confirming:
            return .nothingToDo
        case .done:
            // On Strava. After its claim ran out it reads "Uploaded" and
            // offers no send: Strava would take the full ride for a duplicate.
            return .nothingToDo
        case .pending, .waitingForPiece, .waitingForPermission, .heldForRider, .deletedOnStrava,
             .otherActivity, .couldNotConfirm, .failed, .skipped:
            break
        }
        // A settled ride's last request is over: replayed, the server would
        // only repeat how it ended and the tap would do nothing. A waiting
        // ride keeps its request, which still leads to the one open grant.
        if Self.finishedStates.contains(record.state) { record.requestID = nil }
        if record.authorizationID != authorizationID {
            guard accountChosen else { return .needsAccountChoice }
            record.requestID = nil
            record.authorizationID = authorizationID
            record.riderChoseAccount = true
            record.claim = nil
        }
        let choseAccount = record.riderChoseAccount
        record.move(to: .pending, now: now)
        record.riderAsked = true
        record.riderChoseAccount = choseAccount
        record.sendWithoutMap = withoutMap || record.sendWithoutMap
        record.nextAttemptAt = nil
        records[index] = record
        return .queued
    }

    /// The rides waiting for the rider's answer about the account connected
    /// now. One that may already be on Strava is not among them: a single
    /// answer for many rides is no consent to a possible duplicate, so its
    /// own row asks (**Send again**).
    func heldRides(currentAuthorizationID: String?) -> [StravaRideUploadRecord] {
        records.filter { $0.isHeld(from: currentAuthorizationID) }
    }

    /// The rider's answer for every held ride: **Send** binds them to the
    /// authorization connected now, **Don't send** leaves them "Not sent".
    /// It chooses the account and asks for no single ride: one the server
    /// already settled under that account still needs its own **Send again**.
    @discardableResult
    mutating func answerHeldRides(send: Bool, authorizationID: String, now: Date) -> Bool {
        var changed = false
        for index in records.indices where records[index].isHeld(from: authorizationID) {
            if send {
                records[index].requestID = nil
                records[index].authorizationID = authorizationID
                records[index].move(to: .pending, now: now)
                records[index].riderChoseAccount = true
                // A request for this ride was made for the other account.
                records[index].riderAsked = false
                // A wait belonged to the other account.
                records[index].nextAttemptAt = nil
            } else {
                records[index].move(to: .failed, reason: .riderDeclinedAccount, now: now)
            }
            changed = true
        }
        return changed
    }

    // MARK: Connection

    /// The phone's Strava connection ended, in any way. The server no longer
    /// knows its rides, so Strava's numbers go, and a ride whose arrival was
    /// not settled can no longer be confirmed. Waiting rides stay bound to
    /// the authorization that ended.
    @discardableResult
    mutating func connectionEnded(now: Date) -> Bool {
        var changed = false
        for index in records.indices {
            let before = records[index]
            loseServer(at: index, now: now)
            changed = changed || records[index] != before
        }
        return changed
    }

    /// The phone stands under this authorization. Rides of another one show
    /// nothing of Strava's here, and those that were waiting are held for the
    /// rider's answer. Rides held for an authorization the phone stands
    /// under again go on by themselves: under the same authorization there
    /// is nothing to ask (section 5), and the 90-day rule still holds for
    /// those the rider did not ask for. Calling it again changes nothing.
    @discardableResult
    mutating func authorizationChanged(to current: String, now: Date) -> Bool {
        var changed = false
        for index in records.indices {
            let before = records[index]
            if records[index].authorizationID != current {
                loseServer(at: index, now: now)
                if records[index].send == nil,
                   [.pending, .waitingForPiece, .waitingForPermission].contains(records[index].state) {
                    // The rider's request stays with the ride, for when it goes.
                    records[index].keepingRequest { $0.move(to: .heldForRider, now: now) }
                }
            } else if records[index].state == .heldForRider, records[index].send == nil {
                records[index].keepingRequest { $0.move(to: .pending, now: now) }
            }
            changed = changed || records[index] != before
        }
        return changed
    }

    /// What the phone shows of the server's word goes. A send's report stays:
    /// the server takes it by record file and send, whatever authorization
    /// the phone stands under now, and its answer settles the ride.
    private mutating func loseServer(at index: Int, now: Date) {
        var record = records[index]
        record.claim = nil
        if record.send == nil, record.state == .confirming || record.state == .sending {
            record.earlierSendStarted = true
            record.move(to: .couldNotConfirm, now: now)
        }
        records[index] = record
    }

    /// The upload permission is back: rides waiting for it go on.
    @discardableResult
    mutating func permissionGranted(authorizationID: String) -> Bool {
        var changed = false
        for index in records.indices
        where records[index].state == .waitingForPermission && records[index].authorizationID == authorizationID
            && records[index].nextAttemptAt != nil {
            records[index].nextAttemptAt = nil
            changed = true
        }
        return changed
    }

    // MARK: Work

    /// The rides a pass may move on now, oldest first: reports still due,
    /// and rides waiting under the authorization connected now.
    func work(now: Date, authorizationID: String) -> [StravaRideUploadRecord] {
        records.filter { record in
            guard record.authorizationID == authorizationID, record.isDue(at: now) else { return false }
            if record.send != nil { return true }
            switch record.state {
            case .pending, .waitingForPiece, .waitingForPermission: return true
            case .sending: return true // from another iPhone; asked again when due
            default: return false
            }
        }.sorted { $0.endDate < $1.endDate }
    }

    /// The rides to ask the server about, newest first: every ride bound to
    /// the authorization connected now that the server may know. A ride that
    /// ended in the last five minutes waits for a later pass, since a phone
    /// clock ahead of the server's would make the server refuse the list. A
    /// waiting ride whose send request got no answer is left out: the list
    /// would report this phone's own open grant as another phone's send,
    /// and only repeating the request brings that grant back.
    func stateQueries(authorizationID: String, now: Date) -> [StravaRideUploadRecord] {
        let latestEnd = now.addingTimeInterval(-StravaRideServerAPI.rideEndAheadSeconds)
        return Array(records.filter {
            $0.authorizationID == authorizationID && $0.state != .skipped && $0.state != .heldForRider
                && $0.send == nil && $0.endDate <= latestEnd
                && ($0.requestID == nil || Self.finishedStates.contains($0.state))
                && ($0.statesSkippedUntil.map { $0 <= now } ?? true)
                && StravaRideServerAPI.rideTimesProblem(start: $0.startDate, end: $0.endDate) == nil
        }.sorted { $0.endDate > $1.endDate }.prefix(StravaRideServerAPI.maximumStateRides))
    }

    // MARK: Steps of a send

    mutating func update(_ workoutID: UUID, _ change: (inout StravaRideUploadRecord) -> Void) {
        guard let index = index(of: workoutID) else { return }
        change(&records[index])
    }

    /// The grant is written down before any byte of the file leaves, so a
    /// ride whose answer never arrived is known afterwards.
    mutating func startSend(
        _ workoutID: UUID, sendID: String, attempt: Int, externalID: String,
        withoutHeartRate: Bool = false, now: Date
    ) {
        update(workoutID) { record in
            record.send = StravaRideLocalSend(
                sendID: sendID, attempt: attempt, grantedAt: now,
                earlierSendStartedBefore: record.earlierSendStarted,
                withoutHeartRate: withoutHeartRate
            )
            record.externalID = externalID
            record.creator = StravaRideFileWriter.creator
            record.earlierSendStarted = true
            record.heartRateWaitStartedAt = nil
            let asked = (record.riderAsked, record.riderChoseAccount, record.sendWithoutMap)
            record.move(to: .sending, now: now)
            (record.riderAsked, record.riderChoseAccount, record.sendWithoutMap) = asked
        }
    }

    /// What the send did, to be reported until the server has it.
    mutating func recordOutcome(_ workoutID: UUID, _ report: StravaRidePendingReport) {
        update(workoutID) { record in
            guard let send = record.send else { return }
            record.send?.report = report
            record.nextAttemptAt = nil
            if !report.outcome.stravaTookNothing, send.withoutHeartRate == true {
                record.sentWithoutHeartRate = true
            }
        }
    }

    /// The server has the report; its answer says where the ride stands.
    mutating func reportDelivered(_ workoutID: UUID, answer: StravaRideServerAnswer, now: Date) {
        update(workoutID) { record in
            guard let send = record.send else { return }
            record.send = nil
            if send.report?.outcome.stravaTookNothing == true {
                record.earlierSendStarted = send.earlierSendStartedBefore
            } else {
                // The rider's request has been answered by Strava.
                record.riderAsked = false
                record.riderChoseAccount = false
                if answer.kind == .needsRiderOK {
                    // The phone stands under another account, so the server
                    // keeps what it knows with the account the file went to.
                    // The phone's own evidence decides; the ride never waits
                    // to be sent as if nothing had left.
                    switch send.report?.outcome {
                    case .onStrava: record.move(to: .done, now: now)
                    case .deletedOnStrava: record.move(to: .deletedOnStrava, now: now)
                    default: record.move(to: .couldNotConfirm, now: now)
                    }
                    return
                }
            }
            record.apply(answer, now: now, fromStates: false)
        }
    }

    /// The server does not know the send any more (its rows went with the
    /// authorization). If Strava took nothing, the ride is free; otherwise
    /// whether it arrived cannot be told.
    mutating func reportUnknown(_ workoutID: UUID, now: Date) {
        update(workoutID) { record in
            guard let send = record.send else { return }
            record.send = nil
            if send.report?.outcome.stravaTookNothing == true {
                record.earlierSendStarted = send.earlierSendStartedBefore
                record.move(to: .pending, now: now)
            } else {
                record.move(to: .couldNotConfirm, now: now)
            }
        }
    }

    /// After a restart: a send without a recorded outcome may have reached
    /// Strava, so it is reported as unclear.
    @discardableResult
    mutating func recoverInterruptedSends(now: Date) -> Bool {
        var changed = false
        for index in records.indices where records[index].send != nil && records[index].send?.report == nil {
            records[index].send?.report = StravaRidePendingReport(outcome: .unclear, madeAt: now)
            changed = true
        }
        return changed
    }

    /// Applies the server's answer about one ride.
    mutating func apply(_ answer: StravaRideServerAnswer, to workoutID: UUID, now: Date, fromStates: Bool) {
        update(workoutID) { record in
            // A send of this phone's own decides first: its report is news
            // the server does not have yet.
            guard record.send == nil else { return }
            record.apply(answer, now: now, fromStates: fromStates)
        }
    }

    // MARK: Upkeep

    /// Keeps the record honest as time passes: no wait more than a day ahead,
    /// no claim past its 24 hours, no Strava ID past seven days, and finished
    /// rides forgotten after 180 days or past 200.
    @discardableResult
    mutating func normalize(now: Date) -> Bool {
        let before = self
        let latestWait = now.addingTimeInterval(Self.longestWaitSeconds)
        for index in records.indices {
            var record = records[index]
            if let next = record.nextAttemptAt, next > latestWait { record.nextAttemptAt = latestWait }
            if let skipped = record.statesSkippedUntil, skipped > latestWait { record.statesSkippedUntil = latestWait }
            if let claim = record.claim, !claim.isValid(at: now) {
                // A claim that ran out stays out until the server confirms
                // it again.
                record.claim = nil
            }
            if record.state == .otherActivity, record.claim == nil {
                // "Not sent: Strava had another activity at this time", and
                // that activity's number is gone.
                record.move(to: .failed, reason: .otherActivityAtThisTime, now: now)
            }
            if !Self.finishedStates.contains(record.state), record.send == nil,
               let problem = StravaRideServerAPI.rideTimesProblem(start: record.startDate, end: record.endDate) {
                record.move(to: .skipped, reason: problem, now: now)
            }
            if var report = record.send?.report,
               now.timeIntervalSince(report.madeAt) > Self.stravaIDSeconds {
                // Strava's IDs go after seven days, counted forward only: a
                // clock set back keeps them. A report is evidence the server
                // is still owed, so its outcome never changes, and the ID
                // that outcome stands on stays until the server has it.
                if report.outcome != .beingConfirmed { report.uploadID = nil }
                if report.outcome != .onStrava && report.outcome != .duplicate { report.activityID = nil }
                record.send?.report = report
            }
            records[index] = record
        }
        prune(now: now)
        return self != before
    }

    private func index(of workoutID: UUID) -> Int? {
        records.firstIndex { $0.workoutID == workoutID }
    }

    private mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.retentionSeconds)
        var dropped = Set(records.filter { record in
            Self.finishedStates.contains(record.state) && record.send == nil
                && max(record.endDate, record.stateChangedAt) < cutoff
        }.map(\.workoutID))
        let remaining = records.count - dropped.count
        if remaining > Self.maximumRecords {
            // Oldest finished rides go first; open ones are kept.
            let finished = records.filter {
                !dropped.contains($0.workoutID) && Self.finishedStates.contains($0.state) && $0.send == nil
            }.sorted { $0.endDate < $1.endDate }
            dropped.formUnion(finished.prefix(remaining - Self.maximumRecords).map(\.workoutID))
        }
        guard !dropped.isEmpty else { return }
        // Health keeps listing a forgotten ride. Remember up to when rides
        // were forgotten, so none of them is taken for a new one.
        if let newest = records.filter({ dropped.contains($0.workoutID) }).map(\.endDate).max() {
            forgottenThrough = max(forgottenThrough ?? newest, newest)
        }
        records.removeAll { dropped.contains($0.workoutID) }
    }
}

nonisolated extension StravaRideUploadRecord {
    /// One answer of the server about this ride.
    fileprivate mutating func apply(_ answer: StravaRideServerAnswer, now: Date, fromStates: Bool) {
        // An answer this app does not know leaves the ride as it is.
        guard answer.kind != .unrecognized else { return }
        if let externalID = answer.externalID { self.externalID = externalID }
        // The rider's own request is answered by the send request it makes,
        // not by a list read that crossed it.
        if fromStates, riderAsked, [.pending, .waitingForPiece, .waitingForPermission].contains(state) {
            return
        }
        switch answer.kind {
        case .beingSent, .beingConfirmed, .alreadyOnStrava, .otherActivityOnStrava, .deletedOnStrava,
             .couldNotConfirm:
            // The server saw a send start; whether it landed is its business.
            earlierSendStarted = true
        default:
            break
        }
        // A wait or "nothing known" from the ride states says less than a
        // ride's own waiting state here.
        let localWaiting: Set<StravaRideUploadState> = [.pending, .waitingForPermission, .sending]
        switch answer.kind {
        case .grant, .unrecognized:
            return
        case .unknown:
            if state == .confirming || (state == .sending && send == nil) {
                // The server sent it and no longer has its row.
                move(to: .couldNotConfirm, now: now)
            }
            claim = nil
        case .pending:
            guard !fromStates || localWaiting.contains(state) else { return }
            let reason: StravaRideUploadReason? = (answer.until.map { $0 > now } ?? false) ? .waitingForStrava : nil
            keepingRequest { $0.move(to: .pending, reason: reason, now: now) }
            wait(until: answer.until, now: now)
        case .waitUntil:
            guard !fromStates || localWaiting.contains(state) else { return }
            keepingRequest { $0.move(to: .pending, reason: .waitingForStrava, now: now) }
            wait(until: answer.until, now: now)
        case .needsPermission:
            guard !fromStates || localWaiting.contains(state) else { return }
            keepingRequest { $0.move(to: .waitingForPermission, now: now) }
            // Asked again after a sign-in, or now and then.
            wait(until: now.addingTimeInterval(6 * 60 * 60), now: now)
        case .beingSent:
            keepingRequest { $0.move(to: .sending, reason: .sendingFromAnotherPhone, now: now) }
            wait(until: now.addingTimeInterval(15 * 60), now: now)
        case .beingConfirmed:
            move(to: .confirming, now: now)
        case .alreadyOnStrava:
            move(to: .done, now: now)
            claim = answer.claim.map { Self.claim($0, receivedAt: answer.receivedAt) }
        case .otherActivityOnStrava:
            if let serverClaim = answer.claim {
                move(to: .otherActivity, now: now)
                claim = Self.claim(serverClaim, receivedAt: answer.receivedAt)
            } else {
                // Without the other activity's number there is nothing to
                // link to: "Not sent: Strava had another activity at this time".
                move(to: .failed, reason: .otherActivityAtThisTime, now: now)
            }
        case .deletedOnStrava:
            move(to: .deletedOnStrava, now: now)
        case .couldNotConfirm:
            move(to: .couldNotConfirm, now: now)
        case .notSent:
            move(to: .failed, reason: StravaRideUploadReason(serverReason: answer.reason), now: now)
        case .tooOldToSendUnasked:
            move(to: .failed, reason: .waitedLongerThan90Days, now: now)
        case .needsRiderOK:
            // Held, not settled: what the rider asked for stands for when it goes.
            keepingRequest { $0.move(to: .heldForRider, now: now) }
        }
    }

    /// Held for the rider's answer to the question about the account
    /// connected now, which covers every such ride at once.
    fileprivate func isHeld(from currentAuthorizationID: String?) -> Bool {
        state == .heldForRider && authorizationID != currentAuthorizationID && !earlierSendStarted
    }

    private static func claim(_ claim: StravaRideServerClaim, receivedAt: Date) -> StravaRideClaim {
        StravaRideClaim(
            activityID: claim.activityID,
            confirmedAt: receivedAt.addingTimeInterval(-TimeInterval(claim.confirmedSecondsAgo)),
            receivedAt: receivedAt
        )
    }
}

/// What the rider can do about one ride from its row.
nonisolated enum StravaRideUploadAction: String, Equatable, Hashable, Sendable {
    /// Send a ride that was not sent: skipped, too old, declined.
    case upload
    /// Send a ride again that went to Strava before or was refused.
    case sendAgain
    /// Send without the route the ride is still waiting for. Needs the
    /// rider's confirmation that it then stays without its map on Strava.
    case sendWithoutMap
    /// Ask iOS for the route read permission.
    case allowRouteAccess
    /// Show where Health access is set, and which cause is more likely.
    case checkHealthAccess
    /// Sign in to Strava again: the upload permission is missing.
    case reconnect
    /// Answer whether to send to the Strava account connected now.
    case chooseAccount
}

/// The question before one ride goes out on the rider's word, and the only
/// way to such a send: the service takes no request without it.
///
/// Every one warns of a duplicate. The server takes the rider's tap for
/// consent to one, and this phone cannot rule it out: another iPhone may have
/// sent a ride that was skipped, declined or never seen here.
nonisolated struct StravaRideSendQuestion: Equatable, Sendable {
    let action: StravaRideUploadAction
    /// The Strava account the question is about.
    let authorizationID: String
    /// The ride belongs to another account so far.
    let accountChanged: Bool
    /// It goes without its map, by this tap or by an earlier one that stands.
    let withoutMap: Bool

    /// Nil for the actions that send nothing.
    init?(_ action: StravaRideUploadAction, record: StravaRideUploadRecord?, authorizationID: String) {
        guard [.upload, .sendAgain, .sendWithoutMap].contains(action) else { return nil }
        self.action = action
        self.authorizationID = authorizationID
        accountChanged = record.map { $0.authorizationID != authorizationID } ?? false
        withoutMap = action == .sendWithoutMap || record?.sendWithoutMap == true
    }

    var message: String {
        var parts: [String] = []
        if withoutMap {
            parts.append(String(localized: "This ride will stay without a map on Strava."))
        } else if action == .upload {
            parts.append(String(localized: "Share this ride’s route, elevation, time, distance, heart rate, calories and device name with your connected Strava account?"))
        }
        parts.append(Self.duplicateWarning)
        return parts.joined(separator: "\n\n")
    }

    static var duplicateWarning: String {
        String(localized: "Check Strava first. If this ride is already there, sending it could create a duplicate activity.")
    }
}

/// One ride as its row shows it: Bicino's own state and reason, the link to
/// its activity while the claim holds, and what the rider can do.
nonisolated struct StravaRideUploadRowState: Equatable, Sendable {
    var workoutID: UUID
    var endDate: Date
    var state: StravaRideUploadState
    var reason: StravaRideUploadReason?
    /// The Strava activity to link to. Only while the claim holds.
    var activityID: String?
    /// When the link stops being shown, by this phone's clock.
    var linkValidUntil: Date?
    var actions: [StravaRideUploadAction]
}

nonisolated extension StravaRideUploadRecord {
    func row(at now: Date) -> StravaRideUploadRowState {
        let claim = validClaim(at: now)
        var actions: [StravaRideUploadAction] = []
        switch state {
        case .pending, .sending, .confirming:
            break
        case .waitingForPiece:
            switch reason {
            case .routePermissionNotAsked: actions = [.allowRouteAccess, .sendWithoutMap]
            case .routeUnreadable: actions = [.checkHealthAccess, .sendWithoutMap]
            case .heartRateUnreadable: actions = [.checkHealthAccess]
            default: break
            }
        case .waitingForPermission:
            actions = [.reconnect]
        case .heldForRider:
            actions = [earlierSendStarted ? .sendAgain : .chooseAccount]
        case .done:
            // After its claim ran out it reads "Uploaded" and offers no send.
            break
        case .otherActivity:
            if claim == nil { actions = [.sendAgain] }
        case .deletedOnStrava, .couldNotConfirm:
            actions = [.sendAgain]
        case .failed:
            switch reason {
            case .workoutNotInHealth, .fileTooLarge: break
            case .nothingToSend, .waitedLongerThan90Days, .riderDeclinedAccount, .limitWaitedTooLong:
                // Samples can reach Health late. A ride that may be on
                // Strava already asks with the duplicate warning instead.
                actions = [earlierSendStarted ? .sendAgain : .upload]
            default: actions = [.sendAgain]
            }
        case .skipped:
            // Rides whose times neither the server nor Strava takes cannot go.
            if reason != .longerThanSevenDays && reason != .rideTimesInvalid { actions = [.upload] }
        }
        return StravaRideUploadRowState(
            workoutID: workoutID,
            endDate: endDate,
            state: state,
            reason: reason,
            activityID: claim?.activityID,
            linkValidUntil: claim.map { $0.confirmedAt.addingTimeInterval(StravaRideClaim.validitySeconds) },
            actions: actions
        )
    }
}
