import Foundation

private nonisolated struct StravaRideUploadTokenEnvelope: Decodable {
    let tokenType: String
    let accessToken: String
    let expiresAt: String
}

private nonisolated struct StravaGrantEnvelope: Decodable {
    let answer: String
    let authorizationId: String?
    let requestId: UUID?
    let sendId: String?
    let externalId: String?
    let accessToken: String?
    let tokenExpiresAt: String?
}

extension StravaIntegrationClient {
    func requestRideGrant(_ query: StravaGrantRequest) async throws -> StravaSendGrant {
        let result: (value: StravaGrantEnvelope, receivedAt: Date)
        do {
            result = try await decodedAnswer(
                path: "/v1/integrations/strava/rides/send-requests", method: "POST",
                body: JSONEncoder().encode(query)
            )
        } catch let error as StravaIntegrationClientError {
            throw StravaRideUploadTokenError(error)
        }
        let reply = result.value
        guard reply.authorizationId == query.authorizationId,
              reply.answer != "needsRiderOK", reply.answer != "needsPermission"
        else { throw StravaRideUploadTokenError.permissionNeeded }
        guard reply.answer == "grant" else { throw StravaGrantRefusal(answer: reply.answer) }
        guard let requestID = reply.requestId, let sendID = reply.sendId, let externalID = reply.externalId,
              let raw = reply.accessToken, let expiry = reply.tokenExpiresAt,
              let credential = StravaRideUploadToken.validated(
                  tokenType: "Bearer", accessToken: raw, expiresAt: try Self.parseDate(expiry), now: result.receivedAt
              ) else { throw StravaIntegrationClientError.invalidResponse }
        let grant = StravaSendGrant(requestID: requestID, authorizationID: query.authorizationId,
                                    sendID: sendID, externalID: externalID, credential: credential)
        guard grant.matches(query, at: result.receivedAt) else { throw StravaIntegrationClientError.invalidResponse }
        return grant
    }

    func reportRideSend(_ report: StravaSendReport) async throws {
        let result: (value: StravaGrantEnvelope, receivedAt: Date)
        do {
            result = try await decodedAnswer(
                path: "/v1/integrations/strava/rides/reports", method: "POST",
                body: JSONEncoder().encode(report)
            )
        } catch StravaIntegrationClientError.server(code: "strava_send_unknown", status: 404) {
            throw StravaSendReportError.unknownSend
        }
        // A different current authorization can acknowledge evidence.
        // Never import a claim or trigger another POST from this response.
        guard ["pending", "beingConfirmed", "beingSent", "alreadyOnStrava", "otherActivityOnStrava",
               "deletedOnStrava", "couldNotConfirm", "needsPermission", "needsRiderOK", "notSent",
               "waitUntil"].contains(result.value.answer) else { throw StravaIntegrationClientError.invalidResponse }
    }

    /// Asks Bicino's server for the rider's own Strava token for one upload.
    /// The server issues it only to an installation the rider allowed to
    /// upload. It is used at once and never stored.
    func rideUploadToken() async throws -> StravaRideUploadToken {
        let answer: (value: StravaRideUploadTokenEnvelope, receivedAt: Date) =
            try await decodedAnswer(
                path: "/v1/integrations/strava/activity-upload-token",
                method: "POST"
            )
        guard let token = StravaRideUploadToken.validated(
            tokenType: answer.value.tokenType,
            accessToken: answer.value.accessToken,
            expiresAt: try Self.parseDate(answer.value.expiresAt),
            now: answer.receivedAt
        ) else {
            throw StravaIntegrationClientError.invalidResponse
        }
        return token
    }
}

extension StravaRideUploadTokenError {
    /// What a failed token request means for the ride waiting to be sent.
    init(_ error: Error) {
        if let tokenError = error as? StravaRideUploadTokenError {
            self = tokenError
            return
        }
        switch error as? StravaIntegrationClientError {
        case .notConnected, .scopeRequired, .activityScopeRequired,
             .activityUploadUnavailable:
            self = .permissionNeeded
        case .rateLimited(let seconds):
            self = .unavailable(retryAfterSeconds: seconds.map(TimeInterval.init))
        default:
            self = .unavailable(retryAfterSeconds: nil)
        }
    }
}
