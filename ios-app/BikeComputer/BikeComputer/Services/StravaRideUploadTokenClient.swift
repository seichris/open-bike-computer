import Foundation

private nonisolated struct StravaRideUploadTokenEnvelope: Decodable {
    let tokenType: String
    let accessToken: String
    let expiresAt: String
}

extension StravaIntegrationClient {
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
