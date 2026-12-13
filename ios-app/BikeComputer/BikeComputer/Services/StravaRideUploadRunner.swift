import Foundation

/// Why Bicino's own server would not hand out a Strava token.
nonisolated enum StravaRideUploadTokenError: Error, Equatable {
    /// The rider has not connected Strava, or has not allowed uploads.
    case permissionNeeded
    /// The server or the network is not reachable right now.
    case unavailable(retryAfterSeconds: TimeInterval?)
}

nonisolated enum StravaRideUploadSourceError: Error, Equatable {
    /// Health cannot be read while the phone is locked. Try again after unlock.
    case phoneLocked
    /// The workout is no longer in Health, or is not one of Bicino's rides.
    case workoutMissing
    /// This device has no Health data.
    case healthUnavailable
}

/// One answer from Strava as the transport saw it.
nonisolated struct StravaRideUploadResponse: Equatable, Sendable {
    var status: Int
    var retryAfter: String?
    var body: Data
}

/// What the transport knows when no answer came back.
nonisolated enum StravaRideUploadTransportError: Error, Equatable {
    /// Nothing left the phone: no network, no route to Strava.
    case notSent
    /// The request may have reached Strava; its fate is unknown.
    case noAnswer
}

/// Why a pending upload report could not be delivered to Bicino's server.
nonisolated enum StravaSendReportError: Error, Equatable {
    /// The server explicitly confirmed this send no longer exists.
    case unknownSend
}

nonisolated struct StravaGrantRefusal: Error, Equatable {
    let answer: String
}

nonisolated struct StravaGrantRequest: Encodable, Sendable {
    let requestId: UUID
    let workoutId: UUID
    let startedAt: String
    let endedAt: String
    let authorizationId: String
    let recordId: String
    let earlierSendStarted: Bool
    let riderAsked: Bool
    let riderChoseAccount: Bool
}

nonisolated struct StravaSendGrant: Sendable {
    let requestID: UUID
    let authorizationID: String
    let sendID: String
    let externalID: String
    let credential: StravaRideUploadToken

    func matches(_ request: StravaGrantRequest, at date: Date) -> Bool {
        guard requestID == request.requestId, authorizationID == request.authorizationId,
              credential.expiresAt.timeIntervalSince(date) > 60,
              sendID.range(of: #"^send_[A-Za-z0-9_-]{32}\z"#, options: .regularExpression) != nil,
              let canonical = UUID(uuidString: String(externalID.dropFirst(7))) else { return false }
        return externalID == StravaRideUploadAPI.externalID(for: canonical)
    }
}

nonisolated struct StravaSendReport: Codable, Equatable, Sendable {
    let sendId: String
    let recordId: String
    var outcome: String
    var uploadId: String?
    var activityId: String?
}

/// Everything the upload steps need from outside, so they can be exercised
/// without Health, a network or a server.
nonisolated struct StravaRideUploadEnvironment: Sendable {
    var now: @Sendable () -> Date
    /// Reads one ride from Health. Throws `StravaRideUploadSourceError`.
    var ride: @Sendable (UUID) async throws -> StravaRideUploadRide
    var currentAuthorization: @Sendable () -> String?
    var grant: @Sendable (StravaGrantRequest) async throws -> StravaSendGrant
    var report: @Sendable (StravaSendReport) async throws -> Void
    /// Read-only status lookup for a file Strava already has.
    var accessToken: @Sendable () async throws -> String
    /// Sends one request to Strava. Throws `StravaRideUploadTransportError`.
    var send: @Sendable (URLRequest, Data?) async throws -> StravaRideUploadResponse
    /// The name Strava is given for a ride between two instants.
    var creator: @Sendable (Date, Date) -> StravaRideCreator
    /// Stores the ledger and says whether that worked. Called before a file
    /// leaves the phone and after every change, so a stop at any point leaves
    /// a truthful record.
    var save: @Sendable (StravaRideUploadLedger, UUID?) -> Bool
    var format: StravaRideFileFormat = .tcx
}

/// What a pass over the ledger ran into, for the screen to explain.
nonisolated enum StravaRideUploadBlocker: Equatable, Sendable {
    /// The rider must connect Strava again and allow uploads.
    case permissionNeeded
    /// The phone was locked; Health opens again after the next unlock.
    case phoneLocked
    /// The upload record could not be stored. Reload it before continuing.
    case storage
    /// Strava, Bicino's server or the network is not answering usefully. The
    /// other rides would fare no better, so they wait as well.
    case waiting
}

nonisolated enum StravaRideUploadRunner {
    /// Wait this long after Strava's own failure before trying again.
    static let serviceRetrySeconds: TimeInterval = 30 * 60
    /// Wait this long when Strava limits requests and names no time.
    static let rateLimitRetrySeconds: TimeInterval = 16 * 60
    static let networkRetrySeconds: TimeInterval = 10 * 60
    static let shortestWaitSeconds: TimeInterval = 60
    static let longestWaitSeconds: TimeInterval = 24 * 60 * 60

    /// A wait a server asked for, kept within limits. No answer of a server
    /// may park a ride for good or send it again at once.
    static func wait(_ asked: TimeInterval?, otherwise fallback: TimeInterval) -> TimeInterval {
        guard let asked, asked.isFinite else { return fallback }
        return min(max(asked, shortestWaitSeconds), longestWaitSeconds)
    }

    private static func save(
        _ ledger: inout StravaRideUploadLedger, _ environment: StravaRideUploadEnvironment
    ) -> Bool {
        let previous = ledger.revision
        ledger.revision = UUID()
        if environment.save(ledger, previous) { return true }
        ledger.revision = previous
        return false
    }

    private enum StepOutcome: Sendable {
        case progressed
        case skippedStaleBinding
        case blocked(StravaRideUploadBlocker)
    }

    private static func bindingOutcome(
        for authorizationID: String?,
        environment: StravaRideUploadEnvironment
    ) -> StepOutcome? {
        guard let current = environment.currentAuthorization() else {
            return .blocked(.permissionNeeded)
        }
        guard let bound = authorizationID, bound == current else {
            return .skippedStaleBinding
        }
        return nil
    }

    private static func settleUnboundAcceptedRecords(
        in ledger: inout StravaRideUploadLedger,
        environment: StravaRideUploadEnvironment
    ) -> StravaRideUploadBlocker? {
        let previous = ledger.records
        var changed = false
        let now = environment.now()
        for index in ledger.records.indices
            where ledger.records[index].state == .accepted
                && ledger.records[index].authorizationID == nil
                && ledger.records[index].pendingReport == nil
        {
            if ledger.settleUnboundAccepted(ledger.records[index].workoutID, now: now) {
                changed = true
            }
        }
        guard changed else { return nil }
        guard save(&ledger, environment) else {
            ledger.records = previous
            return .storage
        }
        return nil
    }

    /// Retry only the evidence, never the POST. A crashed sending record
    /// carries the conservative "unclear" report until a better answer is saved.
    private static func flush(
        _ index: Int, in ledger: inout StravaRideUploadLedger, environment: StravaRideUploadEnvironment
    ) async -> StravaRideUploadBlocker? {
        guard let report = ledger.records[index].pendingReport else { return nil }
        // A live worker still owns this mark. Only cold launch recovery
        // changes a crashed send to checkStrava before delivering "unclear".
        guard ledger.records[index].state != .sending else { return .waiting }
        let previous = ledger.records[index]
        do {
            try await environment.report(report)
            ledger.records[index].pendingReport = nil
            ledger.records[index].requestID = nil
            if report.outcome == "neverStarted" || report.outcome == "tokenRefused" || report.outcome == "rateLimited" {
                ledger.records[index].earlierSendStarted = false
            }
            if ledger.records[index].state == .accepted && ledger.records[index].authorizationID == nil {
                _ = ledger.settleUnboundAccepted(ledger.records[index].workoutID, now: environment.now())
            }
        } catch StravaSendReportError.unknownSend {
            // The server explicitly confirmed this grant no longer exists.
            // Drop only the unreportable receipt while preserving durable
            // evidence, original authorization binding, and no-retry safety.
            ledger.records[index].pendingReport = nil
            ledger.records[index].requestID = nil
            if ledger.records[index].state == .accepted && ledger.records[index].authorizationID == nil {
                _ = ledger.settleUnboundAccepted(ledger.records[index].workoutID, now: environment.now())
            } else if [.pending, .waitingForRoute, .accepted].contains(ledger.records[index].state) {
                ledger.records[index].state = .checkStrava
                ledger.records[index].notBefore = nil
                ledger.records[index].detail = "No answer from Strava. Check Strava before sending again."
                ledger.records[index].updatedAt = environment.now()
                if ledger.records[index].authorizationID == nil
                    || environment.currentAuthorization() != ledger.records[index].authorizationID {
                    ledger.records[index].uploadID = nil
                }
            }
        } catch {
            return .waiting
        }
        guard save(&ledger, environment) else {
            ledger.records[index] = previous
            return .storage
        }
        return nil
    }

    /// Moves every ride that may be worked on without the rider one step on,
    /// isolating per-record authorization mismatches while stopping at the
    /// first global blocker. Returns that blocker, if any.
    @discardableResult
    static func runAutomaticWork(
        on ledger: inout StravaRideUploadLedger,
        environment: StravaRideUploadEnvironment
    ) async -> StravaRideUploadBlocker? {
        for index in ledger.records.indices where ledger.records[index].pendingReport != nil {
            if let blocker = await flush(index, in: &ledger, environment: environment) { return blocker }
        }
        if let blocker = settleUnboundAcceptedRecords(in: &ledger, environment: environment) {
            return blocker
        }
        for record in ledger.automaticWork(now: environment.now()) {
            switch await advanceStep(record.workoutID, in: &ledger, environment: environment) {
            case .progressed, .skippedStaleBinding:
                continue
            case .blocked(let blocker):
                return blocker
            }
        }
        return nil
    }

    /// One step for one ride: ask Strava about a file it already has, or
    /// build and send the file. Never sends a ride that is not pending.
    @discardableResult
    static func advance(
        _ workoutID: UUID,
        in ledger: inout StravaRideUploadLedger,
        environment: StravaRideUploadEnvironment
    ) async -> StravaRideUploadBlocker? {
        switch await advanceStep(workoutID, in: &ledger, environment: environment) {
        case .progressed:
            return nil
        case .skippedStaleBinding:
            return .permissionNeeded
        case .blocked(let blocker):
            return blocker
        }
    }

    private static func advanceStep(
        _ workoutID: UUID,
        in ledger: inout StravaRideUploadLedger,
        environment: StravaRideUploadEnvironment
    ) async -> StepOutcome {
        guard let index = ledger.records.firstIndex(where: { $0.workoutID == workoutID }) else { return .progressed }
        let record = ledger.records[index]
        if record.pendingReport != nil {
            return (await flush(index, in: &ledger, environment: environment)).map(StepOutcome.blocked) ?? .progressed
        }
        if record.reconciliationOnly == true {
            return .progressed
        }
        @discardableResult
        func apply(_ event: StravaRideUploadEvent) -> Bool {
            ledger.apply(event, to: workoutID, now: environment.now())
            return save(&ledger, environment)
        }
        func postpone(_ seconds: TimeInterval, _ detail: String?) {
            apply(.postponed(until: environment.now().addingTimeInterval(seconds), detail: detail))
        }

        switch record.state {
        case .accepted:
            if record.authorizationID == nil {
                let previous = ledger.records[index]
                _ = ledger.settleUnboundAccepted(workoutID, now: environment.now())
                guard save(&ledger, environment) else {
                    ledger.records[index] = previous
                    return .blocked(.storage)
                }
                return .progressed
            }
            guard let uploadID = record.uploadID else { return .progressed }
            if let issue = bindingOutcome(for: record.authorizationID, environment: environment) {
                return issue
            }
            guard let bound = record.authorizationID else { return .skippedStaleBinding }
            let token: String
            switch await accessToken(environment) {
            case .success(let value): token = value
            case .failure(.permissionNeeded):
                if let issue = bindingOutcome(for: bound, environment: environment) { return issue }
                postpone(serviceRetrySeconds, "Allow Bicino to upload to Strava again.")
                return .blocked(.permissionNeeded)
            case .failure(.unavailable(let retry)):
                postpone(wait(retry, otherwise: networkRetrySeconds), nil)
                return .blocked(.waiting)
            }
            if let issue = bindingOutcome(for: bound, environment: environment) { return issue }
            let request = StravaRideUploadAPI.statusRequest(accessToken: token, uploadID: uploadID)
            guard let response = try? await environment.send(request, nil) else {
                // Strava has the file either way; only the question failed.
                postpone(networkRetrySeconds, nil)
                return .blocked(.waiting)
            }
            if let issue = bindingOutcome(for: bound, environment: environment) { return issue }
            switch StravaRideUploadAPI.outcome(
                status: response.status, retryAfter: response.retryAfter, body: response.body
            ) {
            case .processing(let id): apply(.accepted(uploadID: id))
            case .finished(let activityID): apply(.finished(activityID: activityID))
            case .duplicate, .deleted, .unclear, .refused: apply(.noAnswer)
            case .unauthorized:
                postpone(serviceRetrySeconds, "Allow Bicino to upload to Strava again.")
                return .blocked(.permissionNeeded)
            case .rateLimited(let retry):
                postpone(wait(retry, otherwise: rateLimitRetrySeconds), nil)
                return .blocked(.waiting)
            case .unavailable:
                postpone(networkRetrySeconds, nil)
                return .blocked(.waiting)
            }
            return .progressed

        case .pending, .waitingForRoute:
            if let issue = bindingOutcome(for: record.authorizationID, environment: environment) {
                return issue
            }
            guard let bound = record.authorizationID else { return .skippedStaleBinding }
            let ride: StravaRideUploadRide
            do {
                ride = try await environment.ride(workoutID)
            } catch StravaRideUploadSourceError.phoneLocked {
                return .blocked(.phoneLocked)
            } catch StravaRideUploadSourceError.workoutMissing {
                apply(.refused("This ride is no longer in Apple Health."))
                return .progressed
            } catch {
                postpone(networkRetrySeconds, "Apple Health could not be read.")
                return .progressed
            }
            // A route that is missing, or only partly on this phone yet, is
            // waited for: what is sent now is what Strava keeps.
            if ride.locations.isEmpty || !ride.routeIsComplete,
               !ledger.shouldSendWithoutRoute(workoutID, now: environment.now()) {
                apply(.routeMissing)
                return .progressed
            }
            let creator = environment.creator(ride.startDate, ride.endDate)
            guard let document = StravaRideFileWriter.document(
                for: ride, format: environment.format, creator: creator
            ), let file = StravaRideFileWriter.gzip(document),
                  file.count <= StravaRideUploadAPI.maximumFileBytes else {
                apply(.refused("This ride has nothing Strava can show."))
                return .progressed
            }
            guard ride.workoutID == workoutID else { return .blocked(.permissionNeeded) }
            if let issue = bindingOutcome(for: bound, environment: environment) { return issue }
            let requestID = record.requestID ?? UUID()
            let fileID = ledger.recordID ?? UUID()
            ledger.recordID = fileID
            ledger.records[index].requestID = requestID
            guard save(&ledger, environment) else {
                ledger.records[index].detail = "Bicino could not save its upload record."
                return .blocked(.storage)
            }
            let query = StravaGrantRequest(
                requestId: requestID, workoutId: workoutID,
                startedAt: StravaRideFileWriter.timestamp(record.startDate),
                endedAt: StravaRideFileWriter.timestamp(record.endDate),
                authorizationId: bound, recordId: fileID.uuidString.lowercased(),
                earlierSendStarted: record.earlierSendStarted == true,
                riderAsked: record.riderAsked == true, riderChoseAccount: record.choseAccount == true
            )
            let grant: StravaSendGrant
            do { grant = try await environment.grant(query) }
            catch StravaRideUploadTokenError.permissionNeeded {
                return bindingOutcome(for: bound, environment: environment) ?? .blocked(.permissionNeeded)
            }
            catch let refusal as StravaGrantRefusal {
                if let issue = bindingOutcome(for: bound, environment: environment) { return issue }
                switch refusal.answer {
                case "alreadyOnStrava":
                    ledger.records[index].state = .done
                case "couldNotConfirm", "deletedOnStrava", "otherActivityOnStrava", "notSent", "tooOldToSendUnasked":
                    ledger.records[index].state = .checkStrava
                    ledger.records[index].requestID = nil
                default:
                    postpone(networkRetrySeconds, nil)
                    return .blocked(.waiting)
                }
                return save(&ledger, environment) ? .progressed : .blocked(.storage)
            }
            catch StravaRideUploadTokenError.unavailable(let retry) {
                postpone(wait(retry, otherwise: networkRetrySeconds), nil)
                return .blocked(.waiting)
            }
            catch {
                postpone(networkRetrySeconds, nil)
                return .blocked(.waiting)
            }
            if let issue = bindingOutcome(for: bound, environment: environment) { return issue }
            guard grant.matches(query, at: environment.now()) else { return .blocked(.permissionNeeded) }
            let token = grant.credential.accessToken
            let boundary = "bicino-" + UUID().uuidString
            let request = StravaRideUploadAPI.uploadRequest(
                accessToken: token, workoutID: workoutID, format: environment.format, boundary: boundary
            )
            let body = StravaRideUploadAPI.uploadBody(
                compressedFile: file, workoutID: workoutID, format: environment.format, boundary: boundary,
                canonicalID: grant.externalID
            )
            var report = StravaSendReport(sendId: grant.sendID, recordId: query.recordId, outcome: "unclear")
            ledger.records[index].pendingReport = report
            guard apply(.sendStarted(creator: creator)) else {
                // A different worker may already own the mark. Never release its grant.
                ledger.records[index] = record
                return .blocked(.storage)
            }
            var blocker: StravaRideUploadBlocker?
            let event: StravaRideUploadEvent
            do {
                guard environment.currentAuthorization() == bound, !Task.isCancelled else {
                    throw StravaRideUploadTransportError.notSent
                }
                let response = try await environment.send(request, body)
                switch StravaRideUploadAPI.outcome(
                    status: response.status, retryAfter: response.retryAfter, body: response.body
                ) {
                case .processing(let id):
                    report.outcome = "beingConfirmed"
                    report.uploadId = String(id)
                    event = .accepted(uploadID: id)
                case .deleted:
                    report.outcome = "deletedOnStrava"
                    event = .noAnswer
                case .unclear:
                    event = .noAnswer
                    blocker = .waiting
                case .finished(let activityID):
                    if let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any] {
                        report.uploadId = StravaRideUploadAPI.uploadIdentifier(object).map(String.init)
                    }
                    report.outcome = "onStrava"
                    report.activityId = activityID.map(String.init)
                    event = .finished(activityID: activityID)
                case .duplicate(let activityID):
                    report.outcome = "duplicate"
                    report.activityId = activityID.map(String.init)
                    event = .noAnswer
                case .refused(let reason):
                    report.outcome = "fileNotAccepted"
                    event = .refused(reason)
                case .unauthorized:
                    report.outcome = "tokenRefused"
                    event = .postponed(until: environment.now().addingTimeInterval(serviceRetrySeconds),
                                       detail: "Allow Bicino to upload to Strava.")
                    blocker = .permissionNeeded
                case .rateLimited(let retry):
                    report.outcome = "rateLimited"
                    let delay = wait(retry, otherwise: rateLimitRetrySeconds)
                    event = .postponed(until: environment.now().addingTimeInterval(delay), detail: nil)
                    blocker = .waiting
                case .unavailable:
                    event = .noAnswer
                    blocker = .waiting
                }
            } catch StravaRideUploadTransportError.notSent {
                report.outcome = "neverStarted"
                event = .notSent(until: environment.now().addingTimeInterval(networkRetrySeconds), detail: nil)
                blocker = .waiting
            } catch {
                event = .noAnswer
                blocker = .waiting
            }
            ledger.records[index].pendingReport = report
            ledger.apply(event, to: workoutID, now: environment.now())
            if environment.currentAuthorization() != bound {
                // Keep the report for its original authorization, without
                // exposing the previous rider's link to the current account.
                ledger.records[index].activityID = nil
                ledger.records[index].uploadID = nil
                if ledger.records[index].state == .accepted { ledger.records[index].state = .checkStrava }
            }
            guard save(&ledger, environment) else { return .blocked(.storage) }
            if let issue = await flush(index, in: &ledger, environment: environment) { return .blocked(issue) }
            if blocker == .permissionNeeded, let issue = bindingOutcome(for: bound, environment: environment) {
                return issue
            }
            return blocker.map(StepOutcome.blocked) ?? .progressed

        case .sending, .done, .checkStrava, .failed, .skipped:
            return .progressed
        }
    }

    private static func accessToken(
        _ environment: StravaRideUploadEnvironment
    ) async -> Result<String, StravaRideUploadTokenError> {
        do {
            return .success(try await environment.accessToken())
        } catch let error as StravaRideUploadTokenError {
            return .failure(error)
        } catch {
            return .failure(.unavailable(retryAfterSeconds: nil))
        }
    }
}
