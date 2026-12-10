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
    var attempts: Int = 0
    var updatedAt: Date
    var notBefore: Date?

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
    /// Nothing reached Strava; try again later.
    case postponed(until: Date?, detail: String?)
}

/// Every ride Bicino knows about for Strava, and the rules for moving one on.
nonisolated struct StravaRideUploadLedger: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    /// How long a missing route is waited for before the ride goes without one.
    static let routeWaitSeconds: TimeInterval = 6 * 60 * 60
    /// Finished rides are forgotten after this long; Health still has them.
    static let retentionSeconds: TimeInterval = 90 * 24 * 60 * 60
    static let maximumRecords = 200

    var schemaVersion = currentSchemaVersion
    var records: [StravaRideUploadRecord] = []

    subscript(workoutID: UUID) -> StravaRideUploadRecord? {
        records.first { $0.workoutID == workoutID }
    }

    /// Adds rides Health lists that are not known yet. A ride that ended
    /// before upload was turned on is ignored, so nothing is sent backwards.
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

    /// The rides that may be worked on now without the rider asking, oldest
    /// first. A ride with no answer from Strava is never among them.
    func automaticWork(now: Date) -> [StravaRideUploadRecord] {
        records.filter { record in
            guard [.pending, .waitingForRoute, .accepted].contains(record.state) else { return false }
            if let notBefore = record.notBefore, notBefore > now { return false }
            return true
        }.sorted { $0.endDate < $1.endDate }
    }

    /// Whether a missing route has been waited for long enough.
    func shouldSendWithoutRoute(_ workoutID: UUID, now: Date) -> Bool {
        guard let record = self[workoutID] else { return false }
        return now.timeIntervalSince(record.endDate) >= Self.routeWaitSeconds
    }

    /// The rider asked for this ride to be sent (again). Returns false when
    /// there is nothing to do: the ride is unknown, done, or on its way.
    @discardableResult
    mutating func requestByRider(_ workoutID: UUID, now: Date) -> Bool {
        guard let index = index(of: workoutID) else { return false }
        switch records[index].state {
        case .done, .sending, .accepted:
            return false
        case .pending, .waitingForRoute, .checkStrava, .failed, .skipped:
            records[index].state = .pending
            records[index].detail = nil
            records[index].notBefore = nil
            records[index].updatedAt = now
            return true
        }
    }

    /// Records the outcome of one step. Events that do not fit the ride's
    /// state are ignored, so a late answer cannot undo a newer one.
    mutating func apply(_ event: StravaRideUploadEvent, to workoutID: UUID, now: Date) {
        guard let index = index(of: workoutID) else { return }
        var record = records[index]
        switch (event, record.state) {
        case (.routeMissing, .pending), (.routeMissing, .waitingForRoute):
            record.state = .waitingForRoute
            record.notBefore = now.addingTimeInterval(10 * 60)
        case (.sendStarted(let creator), .pending), (.sendStarted(let creator), .waitingForRoute):
            record.state = .sending
            record.creator = creator
            record.attempts += 1
            record.detail = nil
            record.notBefore = nil
        case (.accepted(let uploadID), .sending), (.accepted(let uploadID), .accepted):
            // Strava usually needs a few seconds; after that, ask once a minute.
            record.notBefore = now.addingTimeInterval(record.state == .sending ? 5 : 60)
            record.state = .accepted
            record.uploadID = uploadID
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
            // Nothing left the phone, or Strava answered that it took
            // nothing, so the ride may be sent again.
            record.state = .pending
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
        records.removeAll { record in
            [.done, .skipped, .failed].contains(record.state) && record.endDate < cutoff
        }
        if records.count > Self.maximumRecords {
            // Oldest settled rides go first; open ones are kept.
            let settled = records.filter { [.done, .skipped].contains($0.state) }
                .sorted { $0.endDate < $1.endDate }
            let surplus = Set(settled.prefix(records.count - Self.maximumRecords).map(\.workoutID))
            records.removeAll { surplus.contains($0.workoutID) }
        }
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

    static let maximumSpans = 400
    static let retentionSeconds: TimeInterval = 14 * 24 * 60 * 60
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
