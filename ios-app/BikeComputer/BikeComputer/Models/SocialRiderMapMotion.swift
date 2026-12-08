import CoreLocation
import Foundation

/// Display-only motion between received fixes. Sharing, distances, and freshness
/// still use the actual fixes.
struct SocialRiderMapMotion {
    static let freshAge: TimeInterval = 15

    private struct Transition {
        let start: CLLocationCoordinate2D
        let beganAt: TimeInterval
        let duration: TimeInterval
    }

    private var transition: Transition?
    private(set) var destination: CLLocationCoordinate2D
    var isMoving: Bool { transition != nil }

    init(at coordinate: CLLocationCoordinate2D) {
        destination = coordinate
    }

    mutating func move(to coordinate: CLLocationCoordinate2D, at uptime: TimeInterval, duration: TimeInterval) {
        guard coordinate.latitude != destination.latitude || coordinate.longitude != destination.longitude else { return }
        let start = position(at: uptime)
        destination = coordinate
        transition = duration > 0 ? Transition(start: start, beganAt: uptime, duration: duration) : nil
    }

    mutating func position(at uptime: TimeInterval) -> CLLocationCoordinate2D {
        guard let transition else { return destination }
        let elapsed = uptime - transition.beganAt
        guard elapsed < transition.duration else { return finish() }

        let fraction = max(0, elapsed) / transition.duration
        let start = transition.start
        var longitudeDelta = destination.longitude - start.longitude
        if longitudeDelta > 180 { longitudeDelta -= 360 }
        if longitudeDelta < -180 { longitudeDelta += 360 }
        var longitude = start.longitude + longitudeDelta * fraction
        if longitude > 180 { longitude -= 360 }
        if longitude < -180 { longitude += 360 }
        return CLLocationCoordinate2D(
            latitude: start.latitude + (destination.latitude - start.latitude) * fraction,
            longitude: longitude
        )
    }

    mutating func finish() -> CLLocationCoordinate2D {
        transition = nil
        return destination
    }

    static func duration(from previous: SocialRider, to next: SocialRider, now: Date) -> TimeInterval {
        let captureInterval = next.capturedAt - previous.capturedAt
        let receiptInterval = next.receivedAt - previous.receivedAt
        let nextAge = next.age(at: now)
        guard previous.age(at: now) < freshAge, nextAge < freshAge,
              captureInterval > 0, captureInterval <= 7,
              receiptInterval > 0, receiptInterval <= 7 else { return 0 }

        // A big jump after a correction or interruption should land on the
        // reported position immediately instead of crossing the map.
        let from = CLLocation(latitude: previous.latitude, longitude: previous.longitude)
        let to = CLLocation(latitude: next.latitude, longitude: next.longitude)
        guard from.distance(from: to) <= 35 * captureInterval + 15 else { return 0 }
        return min(captureInterval, receiptInterval, 2.5, freshAge - nextAge)
    }
}
