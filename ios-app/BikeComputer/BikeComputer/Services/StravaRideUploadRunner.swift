import Foundation

nonisolated enum StravaRideUploadSourceError: Error, Equatable {
    /// Health cannot be read while the phone is locked. Try again after unlock.
    case phoneLocked
    /// The workout is no longer in Health, or is not one of Bicino's rides.
    case workoutMissing
    /// This device has no Health data.
    case healthUnavailable
}

/// How a call to Bicino's server for ride sends failed, as upload needs to know.
nonisolated enum StravaRideServerError: Error, Equatable {
    /// The server says this phone is not connected to Strava. Authoritative.
    case notConnected
    /// The server's switch for incidents is off: upload is paused.
    case uploadPaused
    /// The server knows no such send from this record file (reports only).
    case sendUnknown
    /// The server could not read the request. Asking again changes nothing.
    case requestRefused
    /// No usable answer: the network, a server error, a limit.
    case unavailable
}

/// One answer from Strava as the transport saw it. Nothing of it is kept but
/// what `StravaRideUploadAPI.classifyPost` makes of it.
nonisolated struct StravaRideUploadResponse: Equatable, Sendable {
    var status: Int
    var body: Data
    var rateLimitUsage: String?
    var rateLimitLimit: String?
}

/// What the transport knows when no answer came back.
nonisolated enum StravaRideUploadTransportError: Error, Equatable {
    /// Nothing left the phone: no network, no route to Strava.
    case notSent
    /// The request may have reached Strava; its fate is unknown.
    case noAnswer
}

/// Everything the upload steps need from outside, so they can be exercised
/// without Health, a network or a server.
nonisolated struct StravaRideUploadEnvironment: Sendable {
    var now: @Sendable () -> Date
    /// Reads one ride from Health. Throws `StravaRideUploadSourceError`.
    var snapshot: @Sendable (UUID) async throws -> StravaRideHealthSnapshot
    /// Bicino's server. Each throws `StravaRideServerError`.
    var requestSend: @Sendable (StravaRideSendRequestBody) async throws -> StravaRideServerAnswer
    var report: @Sendable (StravaRideReportBody) async throws -> StravaRideServerAnswer
    var rideStates: @Sendable (StravaRideStatesBody) async throws -> StravaRideStatesAnswer
    /// Posts the file to Strava. Throws `StravaRideUploadTransportError`.
    var post: @Sendable (URLRequest, Data) async throws -> StravaRideUploadResponse
    /// Stores the record and says whether that worked. Called before a file
    /// leaves the phone and after every change, so a stop at any point leaves
    /// a truthful record. The store may fold the rider's actions taken since
    /// the last call into the state, so the pass goes on from what was stored.
    var save: @Sendable (inout StravaRideUploadStoredState) -> Bool
    /// Whether a file may start leaving now: enough background time is left
    /// and no ride is being recorded. Asked before a file is built and
    /// granted, and again right before the post. Reports and states do not ask.
    var mayStartFile: @Sendable () async -> Bool = { true }
    var format: StravaRideFileFormat = .tcx
}

/// What a pass ran into, for the screen to explain and the caller to act on.
nonisolated enum StravaRideUploadBlocker: Equatable, Sendable {
    /// The server says this phone is not connected: read the connection again.
    case notConnected
    /// The server's switch for incidents is off.
    case uploadPaused
    /// The phone was locked; Health opens again after the next unlock.
    case phoneLocked
    /// The upload record could not be stored, so nothing was sent.
    case storage
    /// The phone stands under another authorization now: read the
    /// connection again before anything else goes out.
    case connectionChanged
    /// The server or the network is not answering usefully. The other rides
    /// would fare no better, so they wait as well.
    case waiting
    /// No file may start now (background time, a recording). No grant was
    /// asked for, or it was handed back as never started.
    case notNow
}

nonisolated enum StravaRideUploadRunner {
    /// One pass: deliver the reports still due, then move every ride that
    /// may go under the authorization connected now one step on. Stops at the
    /// first thing in the way and returns it.
    @discardableResult
    static func run(
        _ state: inout StravaRideUploadStoredState,
        connection: StravaRideUploadConnection,
        environment: StravaRideUploadEnvironment
    ) async -> StravaRideUploadBlocker? {
        if state.ledger.normalize(now: environment.now()) { _ = environment.save(&state) }
        if let blocker = await deliverReports(&state, connection: connection, environment: environment) {
            return blocker
        }
        guard connection.connected, let authorizationID = connection.authorizationID else {
            return .notConnected
        }
        guard connection.uploadAvailable else { return .uploadPaused }
        for record in state.ledger.work(now: environment.now(), authorizationID: authorizationID)
        where record.send == nil {
            guard !Task.isCancelled else { return .notNow }
            if let blocker = await advance(
                record.workoutID, in: &state, connection: connection, environment: environment
            ) {
                return blocker
            }
        }
        return nil
    }

    /// Sends every report the server does not have yet, whatever
    /// authorization each ride is bound to: the server takes a report by
    /// record file and send. A ride the answer leaves waiting under another
    /// authorization is then held for the rider.
    static func deliverReports(
        _ state: inout StravaRideUploadStoredState,
        connection: StravaRideUploadConnection,
        environment: StravaRideUploadEnvironment
    ) async -> StravaRideUploadBlocker? {
        var delivered = false
        var current = connection.connected ? connection.authorizationID : nil
        defer {
            if delivered, let current, state.ledger.authorizationChanged(to: current, now: environment.now()) {
                _ = environment.save(&state)
            }
        }
        for record in state.ledger.records where record.send?.report != nil {
            guard !Task.isCancelled else { return .notNow }
            if let blocker = await deliverReport(
                record.workoutID, in: &state, connection: connection, environment: environment
            ) {
                // Rides are not judged by an authorization the phone left.
                if blocker == .connectionChanged { current = nil }
                return blocker
            }
            delivered = true
        }
        return nil
    }

    /// Asks the server what it knows of the rides bound to the authorization
    /// connected now. `look` says the rides section is on screen.
    @discardableResult
    static func refreshStates(
        _ state: inout StravaRideUploadStoredState,
        connection: StravaRideUploadConnection,
        look: Bool,
        environment: StravaRideUploadEnvironment
    ) async -> StravaRideUploadBlocker? {
        guard connection.connected, let authorizationID = connection.authorizationID else {
            return .notConnected
        }
        let queries = state.ledger.stateQueries(authorizationID: authorizationID, now: environment.now())
        // A list the server refuses is asked again in halves, so one ride it
        // will not take holds up none of the others.
        var batches = queries.isEmpty ? [] : [queries]
        while !batches.isEmpty {
            guard !Task.isCancelled else { return .notNow }
            let batch = batches.removeFirst()
            let body = StravaRideStatesBody(
                authorizationId: authorizationID,
                rides: batch.map {
                    .init(
                        workoutId: StravaRideServerAPI.workoutID($0.workoutID),
                        startedAt: StravaRideServerAPI.timestamp($0.startDate),
                        endedAt: StravaRideServerAPI.timestamp($0.endDate)
                    )
                },
                look: look
            )
            let answer: StravaRideStatesAnswer
            do {
                answer = try await environment.rideStates(body)
            } catch StravaRideServerError.requestRefused {
                if batch.count > 1 {
                    let half = batch.count / 2
                    batches.insert(contentsOf: [Array(batch[..<half]), Array(batch[half...])], at: 0)
                } else if let ride = batch.first {
                    // This ride alone: left out of the lists for a day.
                    let now = environment.now()
                    state.ledger.update(ride.workoutID) {
                        $0.statesSkippedUntil = now.addingTimeInterval(StravaRideUploadLedger.longestWaitSeconds)
                    }
                    _ = environment.save(&state)
                }
                continue
            } catch let error as StravaRideServerError {
                return blocker(for: error)
            } catch {
                return .waiting
            }
            let now = environment.now()
            guard answer.authorizationID == authorizationID else {
                return standsElsewhere(
                    answer.authorizationID, &state, connection: connection, environment: environment
                )
            }
            let asked = Set(batch.map(\.workoutID))
            for ride in answer.rides where asked.contains(ride.workoutID) {
                state.ledger.apply(ride.answer, to: ride.workoutID, now: now, fromStates: true)
            }
            state.ledger.normalize(now: now)
            _ = environment.save(&state)
        }
        return nil
    }

    /// The server named the authorization the phone stands under now, and it
    /// is not this pass's. The record moves over at once and the pass ends.
    private static func standsElsewhere(
        _ authorizationID: String,
        _ state: inout StravaRideUploadStoredState,
        connection: StravaRideUploadConnection,
        environment: StravaRideUploadEnvironment
    ) -> StravaRideUploadBlocker {
        // Whether it may upload is for the next connection status to say.
        state.reconcile(with: StravaRideUploadConnection(
            connected: true, authorizationID: authorizationID,
            mayUpload: false, uploadAvailable: connection.uploadAvailable
        ), now: environment.now())
        _ = environment.save(&state)
        return .connectionChanged
    }

    // MARK: One ride

    /// One step for one ride: read it from Health, decide whether its pieces
    /// are here, build the file, ask the server, and send it on a grant.
    @discardableResult
    static func advance(
        _ workoutID: UUID,
        in state: inout StravaRideUploadStoredState,
        connection: StravaRideUploadConnection,
        environment: StravaRideUploadEnvironment
    ) async -> StravaRideUploadBlocker? {
        guard let record = state.ledger[workoutID], record.send == nil,
              let authorizationID = connection.authorizationID,
              record.authorizationID == authorizationID else { return nil }
        func change(_ update: (inout StravaRideUploadRecord) -> Void) {
            state.ledger.update(workoutID, update)
            _ = environment.save(&state)
        }
        guard connection.mayUpload else {
            // No grant would come: wait for the permission or the sign-in.
            if record.state != .waitingForPermission {
                change { $0.keepingRequest { $0.move(to: .waitingForPermission, now: environment.now()) } }
            }
            return nil
        }

        let snapshot: StravaRideHealthSnapshot
        do {
            snapshot = try await environment.snapshot(workoutID)
        } catch StravaRideUploadSourceError.phoneLocked {
            return .phoneLocked
        } catch StravaRideUploadSourceError.workoutMissing {
            change { $0.move(to: .failed, reason: .workoutNotInHealth, now: environment.now()) }
            return nil
        } catch {
            // Health could not be read this time; the ride stays as it is.
            return nil
        }
        guard !Task.isCancelled else { return .notNow }
        guard snapshot.ride.workoutID == workoutID else { return .connectionChanged }
        let now = environment.now()
        let ride: StravaRideUploadRide
        let withoutHeartRate: Bool
        switch StravaRidePieces.decide(snapshot, record: record, now: now) {
        case .wait(let reason, let heartRateWaitStartedAt):
            change { record in
                record.keepingRequest { $0.move(to: .waitingForPiece, reason: reason, now: now) }
                record.heartRateWaitStartedAt = heartRateWaitStartedAt
            }
            return nil
        case .fail(let reason):
            change { $0.move(to: .failed, reason: reason, now: now) }
            return nil
        case .send(let ready, let missingHeartRate):
            ride = ready
            withoutHeartRate = missingHeartRate
        }
        // Nothing older than 90 days goes out without the rider.
        if !record.riderAsked, !record.riderChoseAccount,
           now.timeIntervalSince(record.endDate) > StravaRideUploadLedger.unaskedRideSeconds {
            change { $0.move(to: .failed, reason: .waitedLongerThan90Days, now: now) }
            return nil
        }
        // Without time for the file no grant is asked for: it would only be
        // handed back, or block the ride if the app stops first.
        guard await environment.mayStartFile() else { return .notNow }
        guard let document = StravaRideFileWriter.document(
            for: ride, format: environment.format
        ), let file = StravaRideFileWriter.gzip(document) else {
            change { $0.move(to: .failed, reason: .nothingToSend, now: now) }
            return nil
        }
        guard file.count <= StravaRideUploadAPI.maximumFileBytes else {
            change { $0.move(to: .failed, reason: .fileTooLarge, now: now) }
            return nil
        }

        guard !Task.isCancelled else { return .notNow }
        let requestID = record.requestID ?? UUID()
        state.ledger.update(workoutID) { $0.requestID = requestID }
        guard environment.save(&state) else { return .storage }
        guard state.ledger[workoutID]?.authorizationID == authorizationID else { return .connectionChanged }
        let answer: StravaRideServerAnswer
        do {
            answer = try await environment.requestSend(StravaRideSendRequestBody(
                workoutId: StravaRideServerAPI.workoutID(workoutID),
                startedAt: StravaRideServerAPI.timestamp(record.startDate),
                endedAt: StravaRideServerAPI.timestamp(record.endDate),
                authorizationId: authorizationID,
                recordId: state.recordID,
                earlierSendStarted: record.earlierSendStarted,
                riderAsked: record.riderAsked,
                riderChoseAccount: record.riderChoseAccount, requestId: requestID
            ))
        } catch StravaRideServerError.requestRefused {
            // Asking again the same way changes nothing. A ride the server's
            // rules refuse is not sent; another one is asked once more a day
            // after it ended (a phone clock far ahead of the server's would
            // pass by then), and after that it is "Not sent" until the rider
            // sends it again.
            let day = StravaRideUploadLedger.longestWaitSeconds
            if let problem = StravaRideServerAPI.rideTimesProblem(start: record.startDate, end: record.endDate) {
                change { $0.move(to: .skipped, reason: problem, now: now) }
            } else if now.timeIntervalSince(record.endDate) >= day {
                change { $0.move(to: .failed, reason: .requestNotAccepted, now: now) }
            } else {
                change { $0.wait(until: record.endDate.addingTimeInterval(day), now: now) }
            }
            return nil
        } catch let error as StravaRideServerError {
            return blocker(for: error)
        } catch {
            return .waiting
        }
        if answer.kind == .needsRiderOK {
            // The phone stands under another authorization. The request is
            // not answered: back under its own it still finds its grant.
            state.ledger.apply(answer, to: workoutID, now: environment.now(), fromStates: false)
            if let current = answer.authorizationID, current != authorizationID {
                return standsElsewhere(current, &state, connection: connection, environment: environment)
            }
            _ = environment.save(&state)
            return .connectionChanged
        }
        state.ledger.update(workoutID) { $0.requestID = nil }
        guard let grant = answer.grant else {
            state.ledger.apply(answer, to: workoutID, now: environment.now(), fromStates: false)
            _ = environment.save(&state)
            return nil
        }

        // On disk before the file leaves: if the app stops now, the ride is
        // found as "sending" and reported, never sent a second time unasked.
        state.ledger.startSend(
            workoutID, sendID: grant.sendID, attempt: grant.attempt, externalID: grant.externalID,
            withoutHeartRate: withoutHeartRate, now: environment.now()
        )
        guard environment.save(&state) else {
            // Another writer may already own this replayed grant. Never
            // declare it unused unless we durably acquired it ourselves.
            return .storage
        }
        // A token that cannot go into a request goes back unused. Its
        // lifetime is not judged on the phone's clock.
        guard let token = grant.token, token.expiresAt != nil else {
            return await handBack(
                workoutID, in: &state, connection: connection, environment: environment, blocker: .waiting
            )
        }
        // Checked again right before the file leaves.
        guard !Task.isCancelled, await environment.mayStartFile() else {
            return await handBack(
                workoutID, in: &state, connection: connection, environment: environment, blocker: .notNow
            )
        }
        let boundary = "bicino-" + UUID().uuidString
        let request = StravaRideUploadAPI.uploadRequest(accessToken: token.accessToken, boundary: boundary)
        let body = StravaRideUploadAPI.uploadBody(
            compressedFile: file, externalID: grant.externalID, format: environment.format, boundary: boundary
        )
        let outcome: StravaRidePendingReport
        do {
            guard !Task.isCancelled, await environment.mayStartFile() else {
                throw StravaRideUploadTransportError.notSent
            }
            let response = try await environment.post(request, body)
            let meaning = StravaRideUploadAPI.classifyPost(httpStatus: response.status, body: response.body)
            outcome = StravaRidePendingReport(
                outcome: meaning.outcome,
                uploadID: meaning.uploadID ?? (meaning.outcome == .duplicate
                    ? StravaRideUploadAPI.uploadID(httpStatus: response.status, body: response.body) : nil),
                activityID: meaning.outcome == .onStrava || meaning.outcome == .duplicate
                    ? meaning.activityID : nil,
                limitWindow: meaning.outcome == .rateLimited
                    ? StravaRideUploadAPI.limitWindow(usage: response.rateLimitUsage, limit: response.rateLimitLimit)
                    : nil,
                madeAt: environment.now()
            )
        } catch StravaRideUploadTransportError.notSent {
            outcome = StravaRidePendingReport(outcome: .neverStarted, madeAt: environment.now())
        } catch {
            // A timeout, a lost connection after bytes left: Strava may have it.
            outcome = StravaRidePendingReport(outcome: .unclear, madeAt: environment.now())
        }
        state.ledger.recordOutcome(workoutID, outcome)
        _ = environment.save(&state)
        return await deliverReport(workoutID, in: &state, connection: connection, environment: environment)
    }

    /// A grant that was not used goes back as "never started", so the ride
    /// is free again at once.
    private static func handBack(
        _ workoutID: UUID,
        in state: inout StravaRideUploadStoredState,
        connection: StravaRideUploadConnection,
        environment: StravaRideUploadEnvironment,
        blocker: StravaRideUploadBlocker
    ) async -> StravaRideUploadBlocker? {
        state.ledger.recordOutcome(
            workoutID, StravaRidePendingReport(outcome: .neverStarted, madeAt: environment.now())
        )
        _ = environment.save(&state)
        return await deliverReport(
            workoutID, in: &state, connection: connection, environment: environment
        ) ?? blocker
    }

    private static func deliverReport(
        _ workoutID: UUID,
        in state: inout StravaRideUploadStoredState,
        connection: StravaRideUploadConnection,
        environment: StravaRideUploadEnvironment
    ) async -> StravaRideUploadBlocker? {
        guard let record = state.ledger[workoutID], let send = record.send,
              let report = send.report else { return nil }
        let body = StravaRideReportBody(
            sendId: send.sendID,
            recordId: state.recordID,
            outcome: report.outcome.rawValue,
            uploadId: report.uploadID,
            activityId: report.activityID,
            limitWindow: report.limitWindow?.rawValue
        )
        do {
            let answer = try await environment.report(body)
            state.ledger.reportDelivered(workoutID, answer: answer, now: environment.now())
            if answer.kind == .needsRiderOK, record.authorizationID == connection.authorizationID {
                // A ride of the authorization this pass runs under: the phone
                // has left it since the pass began.
                _ = environment.save(&state)
                return .connectionChanged
            }
        } catch StravaRideServerError.sendUnknown {
            state.ledger.reportUnknown(workoutID, now: environment.now())
        } catch let error as StravaRideServerError {
            // Kept, and sent again with the next pass.
            return blocker(for: error)
        } catch {
            return .waiting
        }
        _ = environment.save(&state)
        return nil
    }

    private static func blocker(for error: StravaRideServerError) -> StravaRideUploadBlocker {
        switch error {
        case .notConnected: .notConnected
        case .uploadPaused: .uploadPaused
        case .sendUnknown, .requestRefused, .unavailable: .waiting
        }
    }
}

nonisolated extension StravaRideUploadRecord {
    /// A move that leaves the rider's request standing for the next send.
    mutating func keepingRequest(_ change: (inout StravaRideUploadRecord) -> Void) {
        let request = (riderAsked, riderChoseAccount, sendWithoutMap, heartRateWaitStartedAt, nextAttemptAt)
        change(&self)
        (riderAsked, riderChoseAccount, sendWithoutMap, heartRateWaitStartedAt, nextAttemptAt) = request
    }
}
