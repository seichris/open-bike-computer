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

/// Everything the upload steps need from outside, so they can be exercised
/// without Health, a network or a server.
nonisolated struct StravaRideUploadEnvironment: Sendable {
    var now: @Sendable () -> Date
    /// Reads one ride from Health. Throws `StravaRideUploadSourceError`.
    var ride: @Sendable (UUID) async throws -> StravaRideUploadRide
    /// A short-lived Strava token from Bicino's server. Throws `StravaRideUploadTokenError`.
    var accessToken: @Sendable () async throws -> String
    /// Sends one request to Strava. Throws `StravaRideUploadTransportError`.
    var send: @Sendable (URLRequest, Data?) async throws -> StravaRideUploadResponse
    /// The name Strava is given for a ride between two instants.
    var creator: @Sendable (Date, Date) -> StravaRideCreator
    /// Stores the ledger and says whether that worked. Called before a file
    /// leaves the phone and after every change, so a stop at any point leaves
    /// a truthful record.
    var save: @Sendable (StravaRideUploadLedger) -> Bool
    var format: StravaRideFileFormat = .tcx
}

/// What a pass over the ledger ran into, for the screen to explain.
nonisolated enum StravaRideUploadBlocker: Equatable, Sendable {
    /// The rider must connect Strava again and allow uploads.
    case permissionNeeded
    /// The phone was locked; Health opens again after the next unlock.
    case phoneLocked
    /// The upload record could not be stored, so nothing was sent.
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

    /// Moves every ride that may be worked on without the rider one step on,
    /// and stops at the first thing that is in the way. Returns what that was.
    @discardableResult
    static func runAutomaticWork(
        on ledger: inout StravaRideUploadLedger,
        environment: StravaRideUploadEnvironment
    ) async -> StravaRideUploadBlocker? {
        for record in ledger.automaticWork(now: environment.now()) {
            if let blocker = await advance(record.workoutID, in: &ledger, environment: environment) {
                return blocker
            }
        }
        return nil
    }

    /// One step for one ride: ask Strava about a file it already has, or
    /// build and send the file. Never sends a ride that is not pending.
    /// A step whose outcome could not be stored ends the pass with
    /// `.storage`: the record on disk would otherwise send the pass straight
    /// back to Strava with the same question.
    @discardableResult
    static func advance(
        _ workoutID: UUID,
        in ledger: inout StravaRideUploadLedger,
        environment: StravaRideUploadEnvironment
    ) async -> StravaRideUploadBlocker? {
        var stored = true
        let blocker = await step(workoutID, in: &ledger, environment: environment, stored: &stored)
        return stored ? blocker : .storage
    }

    private static func step(
        _ workoutID: UUID,
        in ledger: inout StravaRideUploadLedger,
        environment: StravaRideUploadEnvironment,
        stored: inout Bool
    ) async -> StravaRideUploadBlocker? {
        guard let record = ledger[workoutID] else { return nil }
        @discardableResult
        func apply(_ event: StravaRideUploadEvent) -> Bool {
            ledger.apply(event, to: workoutID, now: environment.now())
            let saved = environment.save(ledger)
            if !saved { stored = false }
            return saved
        }
        func postpone(_ seconds: TimeInterval, _ detail: String?) {
            apply(.postponed(until: environment.now().addingTimeInterval(seconds), detail: detail))
        }
        /// Strava's limit and service are shared by every ride: when Strava
        /// says wait, no ride asks it anything until then.
        func stravaAsksToWait(_ seconds: TimeInterval) {
            ledger.stravaAskedToWait(until: environment.now().addingTimeInterval(seconds))
            postpone(seconds, nil)
        }

        switch record.state {
        case .accepted:
            guard let uploadID = record.uploadID else { return nil }
            let token: String
            switch await accessToken(environment) {
            case .success(let value): token = value
            case .failure(.permissionNeeded):
                postpone(serviceRetrySeconds, StravaRideUploadLedger.uploadNoLongerAllowed)
                return .permissionNeeded
            case .failure(.unavailable(let retry)):
                postpone(wait(retry, otherwise: networkRetrySeconds), nil)
                return .waiting
            }
            let request = StravaRideUploadAPI.statusRequest(accessToken: token, uploadID: uploadID)
            guard let response = try? await environment.send(request, nil) else {
                // Strava has the file either way; only the question failed.
                postpone(networkRetrySeconds, nil)
                return .waiting
            }
            switch StravaRideUploadAPI.outcome(
                status: response.status, retryAfter: response.retryAfter, body: response.body
            ) {
            case .processing(let id): apply(.accepted(uploadID: id))
            case .finished(let activityID): apply(.finished(activityID: activityID))
            case .refused(let reason): apply(.refused(reason))
            case .unauthorized:
                postpone(serviceRetrySeconds, StravaRideUploadLedger.uploadNoLongerAllowed)
                return .permissionNeeded
            case .rateLimited(let retry):
                stravaAsksToWait(wait(retry, otherwise: rateLimitRetrySeconds))
                return .waiting
            case .unavailable:
                postpone(networkRetrySeconds, nil)
                return .waiting
            }
            return nil

        case .pending, .waitingForRoute:
            let ride: StravaRideUploadRide
            do {
                ride = try await environment.ride(workoutID)
            } catch StravaRideUploadSourceError.phoneLocked {
                return .phoneLocked
            } catch StravaRideUploadSourceError.workoutMissing {
                apply(.refused("This ride is no longer in Apple Health."))
                return nil
            } catch {
                postpone(networkRetrySeconds, "Apple Health could not be read.")
                return nil
            }
            // A route that is missing, or only partly on this phone yet, is
            // waited for: what is sent now is what Strava keeps.
            if ride.locations.isEmpty || !ride.routeIsComplete,
               !ledger.shouldSendWithoutRoute(workoutID, now: environment.now()) {
                apply(.routeMissing)
                return nil
            }
            // A ride sent before keeps the name of its first send; the log of
            // connections does not reach back as far as the upload record.
            let creator = record.creator ?? environment.creator(ride.startDate, ride.endDate)
            let format = environment.format
            // A long ride's file takes a noticeable moment to write and
            // compress; never on the caller's thread, which may be the main one.
            let built = await Task.detached(priority: .utility) {
                StravaRideFileWriter.document(for: ride, format: format, creator: creator)
                    .flatMap { StravaRideFileWriter.gzip($0) }
            }.value
            guard let file = built, file.count <= StravaRideUploadAPI.maximumFileBytes else {
                apply(.refused("This ride has nothing Strava can show."))
                return nil
            }
            let token: String
            switch await accessToken(environment) {
            case .success(let value): token = value
            case .failure(.permissionNeeded):
                postpone(serviceRetrySeconds, StravaRideUploadLedger.uploadNotAllowed)
                return .permissionNeeded
            case .failure(.unavailable(let retry)):
                postpone(wait(retry, otherwise: networkRetrySeconds), nil)
                return .waiting
            }
            let boundary = "bicino-" + UUID().uuidString
            let request = StravaRideUploadAPI.uploadRequest(
                accessToken: token, workoutID: workoutID, format: environment.format, boundary: boundary
            )
            let body = StravaRideUploadAPI.uploadBody(
                compressedFile: file, workoutID: workoutID, format: environment.format, boundary: boundary
            )
            // On disk before the file leaves: if the app stops now, the ride
            // is found as "sending" and is not sent a second time unasked.
            // Without that mark on disk the file does not leave at all.
            guard apply(.sendStarted(creator: creator)) else {
                apply(.notSent(
                    until: environment.now().addingTimeInterval(networkRetrySeconds),
                    detail: "Bicino could not save its upload record."
                ))
                return .storage
            }
            let response: StravaRideUploadResponse
            do {
                response = try await environment.send(request, body)
            } catch StravaRideUploadTransportError.notSent {
                apply(.notSent(
                    until: environment.now().addingTimeInterval(networkRetrySeconds), detail: nil
                ))
                return .waiting
            } catch {
                apply(.noAnswer)
                return .waiting
            }
            switch StravaRideUploadAPI.outcome(
                status: response.status, retryAfter: response.retryAfter, body: response.body
            ) {
            case .processing(let id): apply(.accepted(uploadID: id))
            case .finished(let activityID): apply(.finished(activityID: activityID))
            case .refused(let reason): apply(.refused(reason))
            case .unauthorized:
                postpone(serviceRetrySeconds, StravaRideUploadLedger.uploadNotAllowed)
                return .permissionNeeded
            case .rateLimited(let retry):
                stravaAsksToWait(wait(retry, otherwise: rateLimitRetrySeconds))
                return .waiting
            case .unavailable:
                // 503 says the service did not handle the request, so nothing
                // was taken. Any other failure, Strava's own 500 included,
                // leaves that open, like no answer at all.
                if response.status == 503 {
                    stravaAsksToWait(serviceRetrySeconds)
                } else {
                    apply(.noAnswer)
                }
                return .waiting
            }
            return nil

        case .sending, .done, .checkStrava, .failed, .skipped:
            return nil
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
