import Foundation

/// The wire format of Bicino's server for ride sends: send requests, reports
/// and ride states (`map-platform/backend/map_platform/strava_rides.py`). The
/// server reads bodies strictly and answers 422 to any key it does not know,
/// so every body here carries exactly the documented keys. Only the Health
/// workout's UUID and its start and end reach the server, never the ride.
nonisolated enum StravaRideServerAPI {
    static let sendRequestsPath = "/v1/integrations/strava/rides/send-requests"
    static let reportsPath = "/v1/integrations/strava/rides/reports"
    static let statesPath = "/v1/integrations/strava/rides/states"
    /// The server answers about at most this many rides at once.
    static let maximumStateRides = 200

    /// Bicino's own ID of a Strava authorization (`auth_` and 32 characters).
    static func isAuthorizationID(_ value: String) -> Bool {
        matches(value, "^auth_[A-Za-z0-9_-]{32}$")
    }

    /// The ID of the phone's own record file.
    static func isRecordID(_ value: String) -> Bool {
        matches(value, "^[A-Za-z0-9_-]{16,64}$")
    }

    static func isSendID(_ value: String) -> Bool {
        matches(value, "^send_[A-Za-z0-9_-]{32}$")
    }

    /// A Strava upload or activity ID, as text: they exceed 53 bits.
    static func isStravaID(_ value: String) -> Bool {
        matches(value, "^[1-9][0-9]{0,19}$")
    }

    /// The name a ride is sent under at Strava: `bicino-` and the UUID of the
    /// first workout the server was asked about for it.
    static func isExternalID(_ value: String) -> Bool {
        matches(value, "^bicino-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
    }

    static func workoutID(_ id: UUID) -> String { id.uuidString.lowercased() }

    /// An instant as the server reads it: ISO 8601 in UTC, to the millisecond.
    static func timestamp(_ date: Date) -> String { StravaRideFileWriter.timestamp(date) }

    static func encode<Body: Encodable>(_ body: Body) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Every body is made of strings, booleans and arrays of them.
        return (try? encoder.encode(body)) ?? Data("{}".utf8)
    }

    /// An instant as the server reads it from `timestamp`: whole milliseconds.
    static func milliseconds(_ date: Date) -> Int64? {
        let value = date.timeIntervalSince1970 * 1_000
        guard value.isFinite, abs(value) < 1e15 else { return nil }
        return Int64(value.rounded())
    }

    /// The longest ride the server takes (`STRAVA_LONGEST_RIDE_SECONDS`).
    static let longestRideSeconds: Int64 = 7 * 24 * 60 * 60
    /// The server refuses a ride that ends later than this after its own now.
    static let rideEndAheadSeconds: TimeInterval = 5 * 60
    /// The server takes only rides that started after 2000-01-01.
    private static let earliestStartMilliseconds: Int64 = 946_684_800_000

    /// Why the server would refuse a ride's times (`_ride_times` in
    /// `strava_rides.py`), as Bicino's own reason, or nil when it takes them.
    /// The end's distance from the server's clock is not judged here.
    static func rideTimesProblem(start: Date, end: Date) -> StravaRideUploadReason? {
        guard let started = milliseconds(start), let ended = milliseconds(end),
              ended > started, started > earliestStartMilliseconds else { return .rideTimesInvalid }
        return ended - started > longestRideSeconds * 1_000 ? .longerThanSevenDays : nil
    }

    static func parseDate(_ value: String) -> Date? {
        guard value.utf8.count <= 64 else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let whole = ISO8601DateFormatter()
        whole.formatOptions = [.withInternetDateTime]
        guard let date = fractional.date(from: value) ?? whole.date(from: value),
              date.timeIntervalSince1970.isFinite else { return nil }
        return date
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) == value.startIndex..<value.endIndex
    }
}

/// Asks whether this phone may send this ride now.
nonisolated struct StravaRideSendRequestBody: Encodable, Equatable, Sendable {
    let workoutId: String
    let startedAt: String
    let endedAt: String
    /// The authorization the phone's record binds the ride to.
    let authorizationId: String
    /// The phone's own record file. A grant belongs to it.
    let recordId: String
    /// The record shows an earlier send of this ride as started, by this
    /// phone or as the server told it.
    let earlierSendStarted: Bool
    /// The rider asked for this send: Upload, Send again, Send without map.
    let riderAsked: Bool
    /// The rider chose the account connected now for this ride.
    let riderChoseAccount: Bool
    let requestId: UUID
}

/// What one send did. Repeated until the server has it.
nonisolated struct StravaRideReportBody: Encodable, Equatable, Sendable {
    let sendId: String
    let recordId: String
    let outcome: String
    let uploadId: String?
    let activityId: String?
    let limitWindow: String?
}

nonisolated struct StravaRideStatesBody: Encodable, Equatable, Sendable {
    struct Ride: Encodable, Equatable, Sendable {
        let workoutId: String
        let startedAt: String
        let endedAt: String
    }

    let authorizationId: String
    let rides: [Ride]
    /// The rider's rides section is on screen: the server looks again at
    /// claims older than an hour and at rides it could not confirm.
    let look: Bool
}

/// What one send did, as Bicino's own code. The first five mean that Strava
/// took nothing, so the ride is free to go again.
nonisolated enum StravaRideSendOutcome: String, Codable, Equatable, Sendable, CaseIterable {
    case neverStarted
    case tokenRefused
    case rateLimited
    case fileNotAccepted
    case fileUnreadable
    case unclear
    case beingConfirmed
    case onStrava
    case duplicate
    case deletedOnStrava

    var stravaTookNothing: Bool {
        switch self {
        case .neverStarted, .tokenRefused, .rateLimited, .fileNotAccepted, .fileUnreadable: true
        case .unclear, .beingConfirmed, .onStrava, .duplicate, .deletedOnStrava: false
        }
    }
}

/// Strava's two limit windows.
nonisolated enum StravaLimitWindow: String, Codable, Equatable, Sendable {
    case quarterHour
    case day
}

/// The grant for one send: the rider's own short-lived Strava token, the
/// attempt number and the name the ride is sent under. It is used at once
/// and never stored.
nonisolated struct StravaRideGrant: Equatable, Sendable {
    let sendID: String
    let attempt: Int
    let externalID: String
    /// Nil when the token cannot go into a request header. The grant is then
    /// handed back as never started, like every grant the phone does not use.
    let token: StravaRideUploadToken?
}

/// A claim that an activity is on Strava, and how long ago Strava last
/// confirmed it.
nonisolated struct StravaRideServerClaim: Equatable, Sendable {
    let activityID: String
    let confirmedSecondsAgo: Int
}

/// One of the server's answers about a ride.
nonisolated struct StravaRideServerAnswer: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case grant
        case pending
        case beingSent
        case beingConfirmed
        case alreadyOnStrava
        case otherActivityOnStrava
        case deletedOnStrava
        case couldNotConfirm
        case notSent
        case needsPermission
        case needsRiderOK
        case tooOldToSendUnasked
        case waitUntil
        /// The server has no row for the ride (ride states only).
        case unknown
        /// An answer about one ride this app does not know yet (ride states
        /// only). It changes nothing about that ride.
        case unrecognized
    }

    var kind: Kind
    var requestID: UUID?
    var externalID: String?
    /// The server's own reason code with `notSent`.
    var reason: String?
    /// When `waitUntil` ends, or when a pending ride may go again.
    var until: Date?
    var claim: StravaRideServerClaim?
    /// The authorization this phone stands under now.
    var authorizationID: String?
    var grant: StravaRideGrant?
    /// When this phone received the answer, by its own clock.
    var receivedAt: Date
}

nonisolated struct StravaRideStatesAnswer: Equatable, Sendable {
    var authorizationID: String
    var rides: [(workoutID: UUID, answer: StravaRideServerAnswer)]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.authorizationID == rhs.authorizationID
            && lhs.rides.map(\.workoutID) == rhs.rides.map(\.workoutID)
            && lhs.rides.map(\.answer) == rhs.rides.map(\.answer)
    }
}

nonisolated enum StravaRideServerDecodingError: Error, Equatable {
    case invalid
}

nonisolated extension StravaRideServerAnswer {
    private struct Envelope: Decodable {
        struct Claim: Decodable {
            let activityId: String
            let confirmedSecondsAgo: Int
        }

        let answer: String
        let externalId: String?
        let reason: String?
        let until: String?
        let claim: Claim?
        let authorizationId: String?
        let requestId: UUID?
        let sendId: String?
        let attempt: Int?
        let accessToken: String?
        let tokenExpiresAt: String?
        let workoutId: String?
    }

    /// Reads an answer to a send request or a report.
    static func decode(_ data: Data, receivedAt: Date) throws -> StravaRideServerAnswer {
        guard data.count <= 64 * 1_024,
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
            throw StravaRideServerDecodingError.invalid
        }
        return try validated(envelope, receivedAt: receivedAt)
    }

    /// Reads the answer to a ride states request.
    static func decodeStates(_ data: Data, receivedAt: Date) throws -> StravaRideStatesAnswer {
        struct States: Decodable {
            let authorizationId: String
            let rides: [Envelope]
        }
        guard data.count <= 512 * 1_024,
              let states = try? JSONDecoder().decode(States.self, from: data),
              StravaRideServerAPI.isAuthorizationID(states.authorizationId),
              states.rides.count <= StravaRideServerAPI.maximumStateRides else {
            throw StravaRideServerDecodingError.invalid
        }
        var rides: [(workoutID: UUID, answer: StravaRideServerAnswer)] = []
        for ride in states.rides {
            guard let text = ride.workoutId, let id = UUID(uuidString: text),
                  ride.answer != Kind.grant.rawValue else {
                throw StravaRideServerDecodingError.invalid
            }
            // A newer answer about one ride leaves that ride as it is; the
            // others are still read.
            guard Kind(rawValue: ride.answer) != nil, ride.answer != Kind.unrecognized.rawValue else {
                rides.append((id, StravaRideServerAnswer(kind: .unrecognized, receivedAt: receivedAt)))
                continue
            }
            rides.append((id, try validated(ride, receivedAt: receivedAt)))
        }
        return StravaRideStatesAnswer(authorizationID: states.authorizationId, rides: rides)
    }

    private static func validated(_ envelope: Envelope, receivedAt: Date) throws -> StravaRideServerAnswer {
        guard let kind = Kind(rawValue: envelope.answer), kind != .unrecognized else {
            throw StravaRideServerDecodingError.invalid
        }
        if let externalID = envelope.externalId, !StravaRideServerAPI.isExternalID(externalID) {
            throw StravaRideServerDecodingError.invalid
        }
        if let authorizationID = envelope.authorizationId,
           !StravaRideServerAPI.isAuthorizationID(authorizationID) {
            throw StravaRideServerDecodingError.invalid
        }
        var answer = StravaRideServerAnswer(
            kind: kind,
            requestID: envelope.requestId,
            externalID: envelope.externalId,
            authorizationID: envelope.authorizationId,
            receivedAt: receivedAt
        )
        if let reason = envelope.reason {
            // A code of the server's own, never text to show.
            guard reason.range(of: "^[A-Za-z]{1,64}$", options: .regularExpression) != nil else {
                throw StravaRideServerDecodingError.invalid
            }
            answer.reason = reason
        }
        if let until = envelope.until {
            guard let date = StravaRideServerAPI.parseDate(until) else {
                throw StravaRideServerDecodingError.invalid
            }
            answer.until = date
        }
        if kind == .waitUntil, answer.until == nil { throw StravaRideServerDecodingError.invalid }
        if let claim = envelope.claim {
            guard StravaRideServerAPI.isStravaID(claim.activityId), claim.confirmedSecondsAgo >= 0 else {
                throw StravaRideServerDecodingError.invalid
            }
            answer.claim = StravaRideServerClaim(
                activityID: claim.activityId, confirmedSecondsAgo: claim.confirmedSecondsAgo
            )
        }
        if kind == .grant {
            // A grant the phone can name is kept, so that one it cannot use
            // goes back as never started instead of staying open. Its
            // token's lifetime is not judged on the phone's clock: Strava
            // refuses an expired token, and the server answers that report.
            guard let sendID = envelope.sendId, StravaRideServerAPI.isSendID(sendID),
                  let attempt = envelope.attempt, attempt >= 1,
                  let externalID = envelope.externalId else {
                throw StravaRideServerDecodingError.invalid
            }
            let token = envelope.accessToken.flatMap { accessToken in
                StravaRideUploadToken.validated(
                    accessToken: accessToken,
                    expiresAt: envelope.tokenExpiresAt.flatMap(StravaRideServerAPI.parseDate)
                )
            }
            answer.grant = StravaRideGrant(
                sendID: sendID, attempt: attempt, externalID: externalID, token: token
            )
        }
        return answer
    }
}

/// Why the authorization the phone last knew ended, as one of the server's codes.
nonisolated struct StravaConnectionEndingV1: Equatable, Sendable {
    enum Reason: String, Equatable, Sendable {
        case disconnected
        case disconnectedEverywhere
        case idle
        case revoked
        /// A reason this app does not know yet: the connection ended.
        case other

        init(serverCode: String) {
            self = Reason(rawValue: serverCode).flatMap { $0 == .other ? nil : $0 } ?? .other
        }
    }

    let authorizationID: String
    let reason: Reason
    let endedAt: Date
    /// When the server deleted what it held for the rider; nil while it has not.
    let deletedAt: Date?
}
