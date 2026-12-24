import Foundation

nonisolated struct StravaAuthorizationV1: Decodable, Equatable, Sendable {
    let id: String
    // Older replies without this field cannot authorize a ride upload.
    let signInConfirmed: Bool?
    var grantedScopes: [String]?
    var otherPhones: Int?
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

    var ended: StravaConnectionEndingV1?
    var signInConfirmed: Bool { connected && authorization?.signInConfirmed == true }
    var mayUploadActivities: Bool {
        // The old canUploadActivities flag covers the retired raw-token
        // endpoint. A confirmed connect sign-in obtains per-ride grants.
        signInConfirmed && authorization?.grantedScopes?.contains("activity:write") == true
    }

    /// Disconnect still needs the linked identity when permission is missing.
    var authorizationID: String? { connected ? authorization?.id : nil }

    var uploadAuthorizationID: String? {
        guard activityUploadAvailable, mayUploadActivities else { return nil }
        return authorizationID
    }

    static let unavailable = StravaConnectionStatusV1(
        enabled: false,
        connected: false,
        grantedScopes: [],
        canReadPrivateRoutes: false,
        connectedAt: nil
    )

    /// What an open route import screen still lacks once it learns of this
    /// status from elsewhere. `importUsable` is nil until the server has said
    /// whether routes can be imported. A list that loads, has loaded or
    /// failed is left alone.
    func catalogStep(importUsable: Bool?, catalogIdle: Bool) -> StravaRouteCatalogStep? {
        guard connected, catalogIdle else { return nil }
        guard let importUsable else { return .readServer }
        return importUsable ? .loadRoutes : nil
    }
}

/// What an open route import screen loads next.
nonisolated enum StravaRouteCatalogStep: Equatable, Sendable {
    /// Whether routes can be imported, which the server has not said yet.
    case readServer
    case loadRoutes
}
