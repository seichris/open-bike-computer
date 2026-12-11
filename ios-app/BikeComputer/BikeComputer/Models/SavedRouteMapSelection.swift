import Foundation

/// An exact, verified archive read. This value is never written as a second
/// persistent route and its geometry remains canonical WGS-84.
struct SavedRouteMapSelection {
    let identity: WatchRouteIdentityV1
    let displayName: String
    let route: NavigationRouteV1
    let createdAt: Date
    let deleteAfter: Date?
    /// The climb a saved Bicino bike route was planned with, read from the
    /// route's phone-only sidecar. It is not part of the archive.
    var plannedClimb: RouteClimbV1? = nil
    /// Where that route is walked or crosses by ferry, as ranges of its
    /// points, from the same sidecar.
    var plannedStretches: [SavedRouteStretchV1] = []
}

nonisolated enum SavedRouteMapError: LocalizedError {
    case unavailable(String)
    case expired(String)
    case invalidGeometry(String)
    case navigationActive
    case planningActive

    var errorDescription: String? {
        switch self {
        case .unavailable(let name):
            return String(
                localized: "“\(name)” is no longer available in this version or could not be verified. Select the current route, or import it again.",
                comment: "Saved route map preview load failure"
            )
        case .expired(let name):
            return String(
                localized: "“\(name)” has expired. Reload it from Strava before showing it on the map.",
                comment: "Saved Strava route map preview expired"
            )
        case .invalidGeometry(let name):
            return String(
                localized: "“\(name)” does not contain valid map geometry. Import the route again.",
                comment: "Saved route map preview invalid coordinates"
            )
        case .navigationActive:
            return String(
                localized: "Stop navigation before showing a saved route on the map.",
                comment: "Saved route preview cannot replace active navigation"
            )
        case .planningActive:
            return String(
                localized: "Finish or cancel the current route or map-area selection before showing a saved route.",
                comment: "Saved route preview must not replace an existing map interaction"
            )
        }
    }
}
