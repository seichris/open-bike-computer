import Foundation

/// Where one ride stands on its way to Strava. Health keeps the ride itself;
/// this is the only thing Bicino stores about an upload.
nonisolated enum StravaRideUploadState: String, Codable, Sendable {
    /// Known and not sent yet.
    case pending
    /// Health has the workout but not its route yet.
    case waitingForRoute
    /// The file is on its way. Written before the request leaves, so a ride
    /// whose answer never arrived is recognisable afterwards.
    case sending
    /// Strava took the file and is still processing it.
    case accepted
    /// The activity exists on Strava.
    case done
    /// The file was sent but no answer arrived. It may or may not be on
    /// Strava, so it is never sent again without the rider asking.
    case checkStrava
    /// Strava refused the file, or it could not be built.
    case failed
    /// Shorter than the rider's minimums.
    case skipped
}

nonisolated struct StravaRideUploadRecord: Codable, Equatable, Identifiable, Sendable {
    /// Health's identifier of the workout.
    var workoutID: UUID
    var startDate: Date
    var endDate: Date
    var distanceMeters: Double?
    var state: StravaRideUploadState
    var creator: StravaRideCreator?
    var uploadID: Int64?
    var activityID: Int64?
    /// A short reason shown with failed, skipped and checkStrava rides.
    var detail: String?
    /// Files sent for this ride that Strava answered without taking them.
    var attempts: Int = 0
    var updatedAt: Date
    var notBefore: Date?
    /// When Strava took the file; its processing is waited for from then.
    var acceptedAt: Date?
    /// When Bicino first found the route missing. Its wait counts from
    /// then, not from the ride's end: a Watch ride can reach the phone hours
    /// after it ended, and its route later still.
    var routeWaitStartedAt: Date?

    var id: UUID { workoutID }
}

/// A finished Bicino ride as Health lists it, before anything is read from it.
nonisolated struct StravaRideUploadCandidate: Equatable, Sendable {
    var workoutID: UUID
    var startDate: Date
    var endDate: Date
    var activeDuration: TimeInterval
    var distanceMeters: Double?
}

nonisolated struct StravaRideUploadSettings: Codable, Equatable, Sendable {
    /// Send finished rides without being asked.
    var automatic = false
    var minimumDistanceMeters: Double = 0
    var minimumDurationSeconds: TimeInterval = 0
    /// When the rider turned upload on. Earlier rides are never sent.
    var enabledSince: Date?
}

/// What happened to one attempt, as the ledger needs to know it.
nonisolated enum StravaRideUploadEvent: Equatable, Sendable {
    case routeMissing
    case sendStarted(creator: StravaRideCreator)
    case accepted(uploadID: Int64)
    case finished(activityID: Int64?)
    case noAnswer
    case refused(String)
    /// Not now: Strava or Bicino's server asked to wait, or answered that it
    /// took nothing. Try again later.
    case postponed(until: Date?, detail: String?)
    /// The file never left the phone. Try again later; no attempt is counted.
    case notSent(until: Date?, detail: String?)
}

/// Every ride Bicino knows about for Strava, and the rules for moving one on.
nonisolated struct StravaRideUploadLedger: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    /// How long a missing route is waited for, from when Bicino first found
    /// it missing, before the ride goes without one.
    static let routeWaitSeconds: TimeInterval = 6 * 60 * 60
    /// Finished rides are forgotten after this long; Health still has them.
    static let retentionSeconds: TimeInterval = 90 * 24 * 60 * 60
    static let maximumRecords = 200
    /// Strava normally finishes a file within a minute. After this long it
    /// is no longer asked, and the rider is told to look.
    static let processingPatienceSeconds: TimeInterval = 6 * 60 * 60
    /// Files Strava answered without taking them, before the ride is given up.
    static let maximumAttempts = 5
    /// How far past the forgotten time a ride still counts as forgotten. A
    /// date comes back from the store a hair earlier or later than it went
    /// in, so the end of a forgotten ride as Health reports it can lie just
    /// after the stored mark. Rides of one rider end much further apart.
    static let forgottenMarginSeconds: TimeInterval = 1
    /// The reasons a ride waits for the rider to allow uploads. Such a wait
    /// ends as soon as uploads are allowed again.
    static let uploadNotAllowed = "Allow Bicino to upload to Strava."
    static let uploadNoLongerAllowed = "Allow Bicino to upload to Strava again."

    var schemaVersion = currentSchemaVersion
    var records: [StravaRideUploadRecord] = []
    /// Rides that ended at or before this instant were known once and have
    /// been forgotten. Health still lists them, so without this line they
    /// would be taken for new rides and sent a second time.
    var forgottenThrough: Date?
    /// Strava asked to wait (its request limit, which all riders share, or
    /// its service is down). Until then no ride sends anything to Strava,
    /// whoever asks.
    var stravaWaitsUntil: Date?

    subscript(workoutID: UUID) -> StravaRideUploadRecord? {
        records.first { $0.workoutID == workoutID }
    }

    /// Adds rides Health lists that are not known yet. A ride that ended
    /// before upload was turned on is ignored, so nothing is sent backwards,
    /// and so is one from the time whose records have been forgotten.
    /// Returns true when anything changed.
    @discardableResult
    mutating func note(
        _ candidates: [StravaRideUploadCandidate],
        settings: StravaRideUploadSettings,
        now: Date
    ) -> Bool {
        guard let enabledSince = settings.enabledSince else { return false }
        var changed = false
        for candidate in candidates.sorted(by: { $0.endDate < $1.endDate }) {
            guard candidate.endDate >= enabledSince, candidate.endDate <= now,
                  candidate.endDate >= candidate.startDate,
                  !endedInForgottenTime(candidate.endDate),
                  self[candidate.workoutID] == nil else { continue }
            var record = StravaRideUploadRecord(
                workoutID: candidate.workoutID,
                startDate: candidate.startDate,
                endDate: candidate.endDate,
                distanceMeters: candidate.distanceMeters,
                state: .pending,
                updatedAt: now
            )
            if let distance = candidate.distanceMeters, distance < settings.minimumDistanceMeters {
                record.state = .skipped
                record.detail = "Shorter than your minimum distance."
            } else if candidate.activeDuration < settings.minimumDurationSeconds {
                record.state = .skipped
                record.detail = "Shorter than your minimum time."
            }
            records.append(record)
            changed = true
        }
        if changed { prune(now: now) }
        return changed
    }

    /// Whether a ride that ended then belongs to the time whose records have
    /// been forgotten, and so must not be taken for a new ride.
    func endedInForgottenTime(_ endDate: Date) -> Bool {
        guard let forgottenThrough else { return false }
        return endDate <= forgottenThrough.addingTimeInterval(Self.forgottenMarginSeconds)
    }

    /// The rides that may be worked on now without the rider asking, oldest
    /// first. A ride with no answer from Strava is never among them, and none
    /// is while Strava asked to wait.
    func automaticWork(now: Date) -> [StravaRideUploadRecord] {
        if let stravaWaitsUntil, stravaWaitsUntil > now { return [] }
        return records.filter { record in
            guard [.pending, .waitingForRoute, .accepted].contains(record.state) else { return false }
            if let notBefore = record.notBefore, notBefore > now { return false }
            return true
        }.sorted { $0.endDate < $1.endDate }
    }

    /// Strava asked every request to wait until then.
    mutating func stravaAskedToWait(until: Date) {
        stravaWaitsUntil = max(stravaWaitsUntil ?? until, until)
    }

    /// The rider allowed uploads again: rides that wait only for that go
    /// now, not when their wait would have ended. Strava's own wait stays.
    /// Returns true when anything changed.
    @discardableResult
    mutating func uploadsAllowedAgain(now: Date) -> Bool {
        var changed = false
        for index in records.indices
        where [.pending, .waitingForRoute, .accepted].contains(records[index].state)
            && [Self.uploadNotAllowed, Self.uploadNoLongerAllowed].contains(records[index].detail) {
            records[index].notBefore = nil
            records[index].detail = nil
            records[index].updatedAt = now
            changed = true
        }
        return changed
    }

    /// When the next ride may be worked on without the rider asking, if one
    /// is waiting for a time.
    func nextWorkTime(now: Date) -> Date? {
        let waiting = records.filter { [.pending, .waitingForRoute, .accepted].contains($0.state) }
        guard !waiting.isEmpty else { return nil }
        var next = waiting.compactMap(\.notBefore).min()
        if let stravaWaitsUntil, stravaWaitsUntil > now {
            // A ride with no time of its own goes when Strava's wait is over.
            next = waiting.contains { $0.notBefore == nil }
                ? stravaWaitsUntil : max(next ?? stravaWaitsUntil, stravaWaitsUntil)
        }
        return next
    }

    /// Whether a missing route has been waited for long enough. A ride
    /// whose route has not been found missing yet has not waited at all.
    func shouldSendWithoutRoute(_ workoutID: UUID, now: Date) -> Bool {
        guard let started = self[workoutID]?.routeWaitStartedAt else { return false }
        return now.timeIntervalSince(started) >= Self.routeWaitSeconds
    }

    /// The rider asked for this ride to be sent (again). Returns false when
    /// there is nothing to do: the ride is unknown, done, on its way, or
    /// already waiting to go. A ride that waits keeps its wait and its count
    /// of tries, so asking again cannot send the file early or more often.
    @discardableResult
    mutating func requestByRider(_ workoutID: UUID, now: Date) -> Bool {
        guard let index = index(of: workoutID) else { return false }
        switch records[index].state {
        case .done, .sending, .accepted, .pending, .waitingForRoute:
            return false
        case .checkStrava, .failed, .skipped:
            records[index].state = .pending
            records[index].detail = nil
            records[index].notBefore = nil
            records[index].attempts = 0
            records[index].updatedAt = now
            return true
        }
    }

    /// The rider asked for a ride from the list to be sent. Unlike `note`,
    /// this also takes a ride from before upload was turned on, or one
    /// shorter than the minimums: the rider chose it.
    @discardableResult
    mutating func requestByRider(_ candidate: StravaRideUploadCandidate, now: Date) -> Bool {
        if self[candidate.workoutID] != nil {
            return requestByRider(candidate.workoutID, now: now)
        }
        guard candidate.endDate <= now, candidate.endDate >= candidate.startDate else { return false }
        records.append(StravaRideUploadRecord(
            workoutID: candidate.workoutID,
            startDate: candidate.startDate,
            endDate: candidate.endDate,
            distanceMeters: candidate.distanceMeters,
            state: .pending,
            updatedAt: now
        ))
        prune(now: now)
        return true
    }

    /// Health reported a change: a route that was missing may be there now,
    /// so rides waiting for one are looked at again at once. Returns true
    /// when anything changed.
    @discardableResult
    mutating func routeMayHaveArrived(now: Date) -> Bool {
        var changed = false
        for index in records.indices
        where records[index].state == .waitingForRoute && records[index].notBefore != nil {
            records[index].notBefore = nil
            records[index].updatedAt = now
            changed = true
        }
        return changed
    }

    /// The rider turned automatic upload off: rides still waiting are set
    /// aside. Each can still be sent from the list. A file Strava already
    /// has is left alone. Returns true when anything changed.
    @discardableResult
    mutating func setAsideWaitingRides(now: Date) -> Bool {
        var changed = false
        for index in records.indices where [.pending, .waitingForRoute].contains(records[index].state) {
            records[index].state = .skipped
            records[index].detail = "Upload was turned off."
            records[index].notBefore = nil
            records[index].updatedAt = now
            changed = true
        }
        return changed
    }

    /// Records the outcome of one step. Events that do not fit the ride's
    /// state are ignored, so a late answer cannot undo a newer one.
    mutating func apply(_ event: StravaRideUploadEvent, to workoutID: UUID, now: Date) {
        guard let index = index(of: workoutID) else { return }
        var record = records[index]
        switch (event, record.state) {
        case (.routeMissing, .pending), (.routeMissing, .waitingForRoute):
            record.state = .waitingForRoute
            record.routeWaitStartedAt = record.routeWaitStartedAt ?? now
            record.notBefore = now.addingTimeInterval(10 * 60)
        case (.sendStarted(let creator), .pending), (.sendStarted(let creator), .waitingForRoute):
            record.state = .sending
            record.creator = creator
            record.attempts += 1
            record.detail = nil
            record.notBefore = nil
        case (.accepted(let uploadID), .sending):
            // Strava usually needs a few seconds.
            record.state = .accepted
            record.uploadID = uploadID
            record.acceptedAt = now
            record.notBefore = now.addingTimeInterval(5)
        case (.accepted(let uploadID), .accepted):
            record.uploadID = uploadID
            let acceptedAt = record.acceptedAt ?? now
            record.acceptedAt = acceptedAt
            let waited = now.timeIntervalSince(acceptedAt)
            if waited >= Self.processingPatienceSeconds {
                // Strava still has no activity for a file it took hours ago.
                // Asking on would go on forever, so the rider is told.
                record.state = .checkStrava
                record.detail = "Strava has not finished this ride. Check Strava before sending again."
                record.notBefore = nil
            } else {
                // Once a minute at first, then every quarter of an hour.
                record.notBefore = now.addingTimeInterval(waited < 10 * 60 ? 60 : 15 * 60)
            }
        case (.finished(let activityID), .sending), (.finished(let activityID), .accepted):
            record.state = .done
            record.activityID = activityID
            record.detail = nil
            record.notBefore = nil
        case (.noAnswer, .sending):
            record.state = .checkStrava
            record.detail = "No answer from Strava. Check Strava before sending again."
        case (.refused(let reason), .sending), (.refused(let reason), .accepted),
             (.refused(let reason), .pending), (.refused(let reason), .waitingForRoute):
            record.state = .failed
            record.detail = String(reason.prefix(200))
            record.notBefore = nil
        case (.postponed(let until, let detail), .pending),
             (.postponed(let until, let detail), .waitingForRoute),
             (.postponed(let until, let detail), .accepted):
            record.notBefore = until
            record.detail = detail
        case (.postponed(let until, let detail), .sending):
            // Strava answered that it took nothing, so the ride may be sent
            // again, but not without end: every try is a whole file against
            // a limit that all riders share.
            if record.attempts >= Self.maximumAttempts {
                record.state = .failed
                record.detail = "Strava did not take this ride after several tries."
                record.notBefore = nil
            } else {
                record.state = .pending
                record.notBefore = until
                record.detail = detail
            }
        case (.notSent(let until, let detail), .sending):
            record.state = .pending
            record.attempts = max(0, record.attempts - 1)
            record.notBefore = until
            record.detail = detail
        default:
            return
        }
        record.updatedAt = now
        records[index] = record
    }

    /// After a restart: a ride still marked as sending never got its answer.
    /// Returns true when anything changed.
    @discardableResult
    mutating func recoverInterruptedSends(now: Date) -> Bool {
        var changed = false
        for index in records.indices where records[index].state == .sending {
            records[index].state = .checkStrava
            records[index].detail = "No answer from Strava. Check Strava before sending again."
            records[index].updatedAt = now
            changed = true
        }
        return changed
    }

    private func index(of workoutID: UUID) -> Int? {
        records.firstIndex { $0.workoutID == workoutID }
    }

    private mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.retentionSeconds)
        var dropped = Set(records.filter { record in
            [.done, .skipped, .failed].contains(record.state) && record.endDate < cutoff
        }.map(\.workoutID))
        let remaining = records.count - dropped.count
        if remaining > Self.maximumRecords {
            // Oldest settled rides go first; open ones are kept.
            let settled = records.filter {
                !dropped.contains($0.workoutID) && [.done, .skipped].contains($0.state)
            }.sorted { $0.endDate < $1.endDate }
            dropped.formUnion(settled.prefix(remaining - Self.maximumRecords).map(\.workoutID))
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

/// When a Bicino was connected, so a ride can say whether one took part.
nonisolated struct BicinoConnectionLog: Codable, Equatable, Sendable {
    struct Span: Codable, Equatable, Sendable {
        var start: Date
        /// The last moment the connection was known to be up.
        var lastSeen: Date
        var firmwareTarget: String
    }

    static let maximumSpans = 1_000
    /// A little longer than the 30 days of rides the rider can pick from, so
    /// a ride sent by hand late still gets the label it earned. A ride sent
    /// before keeps the label of its first send.
    static let retentionSeconds: TimeInterval = 35 * 24 * 60 * 60
    /// A connection shorter than this during a ride does not earn the label.
    static let minimumOverlapSeconds: TimeInterval = 30
    /// Two sightings further apart than this are separate connections.
    static let gapSeconds: TimeInterval = 5 * 60

    var spans: [Span] = []

    /// Call when a Bicino is connected and authenticated, and regularly while
    /// it stays so. A connection that ends without notice then simply stops
    /// being extended.
    mutating func noteConnected(firmwareTarget: String, at now: Date) {
        guard !firmwareTarget.isEmpty else { return }
        if let last = spans.indices.last, spans[last].firmwareTarget == firmwareTarget,
           now >= spans[last].lastSeen, now.timeIntervalSince(spans[last].lastSeen) <= Self.gapSeconds {
            spans[last].lastSeen = now
        } else if spans.last.map({ now >= $0.lastSeen }) ?? true {
            spans.append(Span(start: now, lastSeen: now, firmwareTarget: firmwareTarget))
        }
        let cutoff = now.addingTimeInterval(-Self.retentionSeconds)
        spans.removeAll { $0.lastSeen < cutoff }
        if spans.count > Self.maximumSpans { spans.removeFirst(spans.count - Self.maximumSpans) }
    }

    /// The name Strava is given for a ride between these two instants.
    func creator(from start: Date, to end: Date) -> StravaRideCreator {
        var overlap: TimeInterval = 0
        for span in spans where Self.isBicinoOne(span.firmwareTarget) {
            overlap += max(0, min(end, span.lastSeen).timeIntervalSince(max(start, span.start)))
        }
        return overlap >= Self.minimumOverlapSeconds ? .bicinoOne : .appOnly
    }

    /// Both AMOLED boards are sold as Bicino One; the e-paper board is not.
    static func isBicinoOne(_ firmwareTarget: String) -> Bool {
        firmwareTarget.hasPrefix("WAVESHARE_AMOLED_175") || firmwareTarget.hasPrefix("WAVESHARE_AMOLED_206")
    }
}
