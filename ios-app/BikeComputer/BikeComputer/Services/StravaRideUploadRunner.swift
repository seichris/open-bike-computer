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
    /// Stores the ledger. Called before a file leaves the phone and after
    /// every change, so a stop at any point leaves a truthful record.
    var save: @Sendable (StravaRideUploadLedger) -> Void
    var format: StravaRideFileFormat = .tcx
}

/// What a pass over the ledger ran into, for the screen to explain.
nonisolated enum StravaRideUploadBlocker: Equatable, Sendable {
    /// The rider must connect Strava again and allow uploads.
    case permissionNeeded
    /// The phone was locked; Health opens again after the next unlock.
    case phoneLocked
}

nonisolated enum StravaRideUploadRunner {
    /// Wait this long after Strava's own failure before trying again.
    static let serviceRetrySeconds: TimeInterval = 30 * 60
    /// Wait this long when Strava limits requests and names no time.
    static let rateLimitRetrySeconds: TimeInterval = 16 * 60
    static let networkRetrySeconds: TimeInterval = 10 * 60

    /// Moves every ride that may be worked on without the rider one step on.
    /// Returns what stopped it, if anything did.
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
    @discardableResult
    static func advance(
        _ workoutID: UUID,
        in ledger: inout StravaRideUploadLedger,
        environment: StravaRideUploadEnvironment
    ) async -> StravaRideUploadBlocker? {
        guard let record = ledger[workoutID] else { return nil }
        func apply(_ event: StravaRideUploadEvent) {
            ledger.apply(event, to: workoutID, now: environment.now())
            environment.save(ledger)
        }
        func postpone(_ seconds: TimeInterval, _ detail: String?) {
            apply(.postponed(until: environment.now().addingTimeInterval(seconds), detail: detail))
        }

        switch record.state {
        case .accepted:
            guard let uploadID = record.uploadID else { return nil }
            let token: String
            switch await accessToken(environment) {
            case .success(let value): token = value
            case .failure(.permissionNeeded):
                postpone(serviceRetrySeconds, "Allow Bicino to upload to Strava again.")
                return .permissionNeeded
            case .failure(.unavailable(let retry)):
                postpone(retry ?? networkRetrySeconds, nil)
                return nil
            }
            let request = StravaRideUploadAPI.statusRequest(accessToken: token, uploadID: uploadID)
            guard let response = try? await environment.send(request, nil) else {
                postpone(networkRetrySeconds, nil)
                return nil
            }
            switch StravaRideUploadAPI.outcome(
                status: response.status, retryAfter: response.retryAfter, body: response.body
            ) {
            case .processing(let id): apply(.accepted(uploadID: id))
            case .finished(let activityID): apply(.finished(activityID: activityID))
            case .refused(let reason): apply(.refused(reason))
            case .unauthorized:
                postpone(serviceRetrySeconds, "Allow Bicino to upload to Strava again.")
                return .permissionNeeded
            case .rateLimited(let retry): postpone(retry ?? rateLimitRetrySeconds, nil)
            case .unavailable: postpone(networkRetrySeconds, nil)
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
            if ride.locations.isEmpty, !ledger.shouldSendWithoutRoute(workoutID, now: environment.now()) {
                apply(.routeMissing)
                return nil
            }
            let creator = environment.creator(ride.startDate, ride.endDate)
            guard let document = StravaRideFileWriter.document(
                for: ride, format: environment.format, creator: creator
            ), let file = StravaRideFileWriter.gzip(document),
                  file.count <= StravaRideUploadAPI.maximumFileBytes else {
                apply(.refused("This ride has nothing Strava can show."))
                return nil
            }
            let token: String
            switch await accessToken(environment) {
            case .success(let value): token = value
            case .failure(.permissionNeeded):
                postpone(serviceRetrySeconds, "Allow Bicino to upload to Strava.")
                return .permissionNeeded
            case .failure(.unavailable(let retry)):
                postpone(retry ?? networkRetrySeconds, nil)
                return nil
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
            apply(.sendStarted(creator: creator))
            let response: StravaRideUploadResponse
            do {
                response = try await environment.send(request, body)
            } catch StravaRideUploadTransportError.notSent {
                postpone(networkRetrySeconds, nil)
                return nil
            } catch {
                apply(.noAnswer)
                return nil
            }
            switch StravaRideUploadAPI.outcome(
                status: response.status, retryAfter: response.retryAfter, body: response.body
            ) {
            case .processing(let id): apply(.accepted(uploadID: id))
            case .finished(let activityID): apply(.finished(activityID: activityID))
            case .refused(let reason): apply(.refused(reason))
            case .unauthorized:
                postpone(serviceRetrySeconds, "Allow Bicino to upload to Strava.")
                return .permissionNeeded
            case .rateLimited(let retry): postpone(retry ?? rateLimitRetrySeconds, nil)
            case .unavailable:
                // Strava itself said it failed (500, 503): nothing was taken.
                // A gateway error leaves that open, like no answer at all.
                if response.status == 500 || response.status == 503 {
                    postpone(serviceRetrySeconds, nil)
                } else {
                    apply(.noAnswer)
                }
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
