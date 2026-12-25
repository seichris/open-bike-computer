import CoreLocation
import Foundation
import MapKit

/// One recorded ride's display coordinates. Nothing here enters the route
/// library, sync, Strava upload or file caches.
nonisolated struct RideMapTrack: Sendable {
    let ride: StravaRideUploadCandidate
    let segments: [[RouteCoordinateV1]]

    /// One line per stretch between pauses. Throws `RideMapProblem.noTrack`
    /// when nothing in the ride moves.
    init(ride: StravaRideUploadCandidate, parts: [[StravaRideFileWriter.Point]]) throws {
        var segments: [[RouteCoordinateV1]] = []
        for part in parts {
            try Task.checkCancellation()
            let line = part.compactMap { point -> RouteCoordinateV1? in
                guard let lat = point.latitude, let lon = point.longitude else { return nil }
                let coordinate = RouteCoordinateV1(latitude: lat, longitude: lon).mapDisplayCoordinate
                return coordinate.isValid ? coordinate : nil
            }
            if let first = line.first, line.contains(where: { $0 != first }) {
                segments.append(line)
            }
        }
        guard !segments.isEmpty else { throw RideMapProblem.noTrack }
        self.ride = ride
        self.segments = segments
    }
}

/// A recorded ride on the main map.
struct RideMapPreview {
    let ride: StravaRideUploadCandidate
    // A second selection may have more points after Watch sync.
    let id = UUID().uuidString
    let overlay: MapSavedRouteOverlay

    init?(_ track: RideMapTrack) {
        let lines = track.segments.map { segment in
            let points = segment.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            return MKPolyline(coordinates: points, count: points.count)
        }
        guard let first = lines.first else { return nil }
        ride = track.ride
        overlay = MapSavedRouteOverlay(identity: id, polyline: first, additionalSegments: Array(lines.dropFirst()))
    }
}

/// What the main map holds for the rider to look at: a saved route or a
/// recorded ride.
enum MainMapPreview {
    case route(SavedRouteMapPreview)
    case ride(RideMapPreview)

    /// Changes only when the held preview is replaced or removed. Its card can
    /// go earlier, when a Strava route expires, so whatever waits for the map
    /// to be free follows this and not the card.
    var id: String {
        switch self {
        case .route(let route): route.layoutIdentity
        case .ride(let ride): ride.id
        }
    }

    func isVisible(isBlocked: Bool, now: Date = Date()) -> Bool {
        guard !isBlocked else { return false }
        if case .route(let route) = self, let deleteAfter = route.deleteAfter { return now < deleteAfter }
        return true
    }
}
