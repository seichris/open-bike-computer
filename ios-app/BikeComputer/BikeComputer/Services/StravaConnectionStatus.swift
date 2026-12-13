import Foundation

nonisolated struct StravaAuthorizationV1: Decodable, Equatable, Sendable {
    let id: String
    // Older replies without this field cannot authorize a ride upload.
    let signInConfirmed: Bool?
}

nonisolated struct StravaConnectionStatusV1: Equatable, Sendable {
    let enabled: Bool
    let connected: Bool
    let grantedScopes: [String]
    let canReadPrivateRoutes: Bool
    let connectedAt: Date?
    /// The server offers ride upload to this installation.
    var activityUploadAvailable = false
    /// The rider allowed this installation to upload rides.
    var canUploadActivities = false
    var authorization: StravaAuthorizationV1?

    /// Disconnect still needs the linked identity when permission is missing.
    var authorizationID: String? { connected ? authorization?.id : nil }

    var uploadAuthorizationID: String? {
        guard activityUploadAvailable, canUploadActivities,
              authorization?.signInConfirmed == true else { return nil }
        return authorizationID
    }

    static let unavailable = StravaConnectionStatusV1(
        enabled: false,
        connected: false,
        grantedScopes: [],
        canReadPrivateRoutes: false,
        connectedAt: nil
    )
}
