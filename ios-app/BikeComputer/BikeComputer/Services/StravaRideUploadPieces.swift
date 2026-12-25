import Foundation

/// What the recorder wrote on the workout about its route
/// (`WorkoutRouteRecordedMark`, metadata key `org.bicino.routeRecorded.v1`).
nonisolated enum StravaRideRouteMark: String, Equatable, Sendable {
    case saved
    case none
    case unknown
    /// The workout does not say: a ride from an older app.
    case notSaid

    init(metadataValue: Any?) {
        guard let text = metadataValue as? String, let mark = Self(rawValue: text), mark != .notSaid else {
            self = .notSaid
            return
        }
        self = mark
    }

    /// A route is expected unless the recorder said none was saved.
    var expectsRoute: Bool { self != .none }
}

/// Why a ride's map has no track to draw now. Health hides a refused read
/// permission, so it looks the same as a route that is not there.
nonisolated enum RideMapProblem: Error, Equatable, Sendable {
    /// iOS has not asked for the read permission yet.
    case accessNotAsked
    /// The recorder saved no route, or the route never moves. Asking Health
    /// again cannot change that.
    case noTrack
    /// A Watch ride that ended recently, or a route of which only a part is
    /// here: the rest can still arrive.
    case syncing
    /// Health shows no route: reading routes is off, or none ever arrived.
    case notFound
    /// Health could not be read, for example while the phone is locked.
    case unreadable

    var canRetry: Bool { self != .noTrack }

    /// Nil when the whole route is here.
    static func missingRoute(
        mark: StravaRideRouteMark,
        hasPoints: Bool,
        isComplete: Bool,
        recordedOnPhone: Bool,
        accessNotAsked: Bool,
        secondsSinceEnd: TimeInterval
    ) -> RideMapProblem? {
        if hasPoints && isComplete { return nil }
        if isComplete && !mark.expectsRoute { return .noTrack }
        if accessNotAsked { return .accessNotAsked }
        if !isComplete { return .syncing }
        // An iPhone ride wrote its route here itself, so nothing is on its way.
        return recordedOnPhone || secondsSinceEnd >= StravaRidePieces.unreadableAfterSeconds
            ? .notFound : .syncing
    }
}

/// One ride as Health has it now, with what is known about its pieces.
nonisolated struct StravaRideHealthSnapshot: Equatable, Sendable {
    var ride: StravaRideUploadRide
    var routeMark: StravaRideRouteMark
    /// The workout's statistics show heart rate.
    var heartRateExpected: Bool
    /// Recorded on this iPhone, which wrote the route itself.
    var recordedOnPhone: Bool
    /// iOS says the read permission for workout routes was never asked.
    var routePermissionNotAsked: Bool
}

/// Whether a ride's pieces are here, as section 3 of the plan has it.
nonisolated enum StravaRidePiecesDecision: Equatable, Sendable {
    /// Build the file from this ride now. `withoutHeartRate`: the statistics
    /// promised heart rate and none could be read, so the ride goes with its
    /// route alone and the rides section says so once.
    case send(StravaRideUploadRide, withoutHeartRate: Bool)
    /// Not yet: the reason for the rider, and when the heart-rate wait began.
    case wait(StravaRideUploadReason, heartRateWaitStartedAt: Date?)
    /// Never sent by itself: no route and no heart rate to show.
    case fail(StravaRideUploadReason)
}

nonisolated enum StravaRidePieces {
    /// How long a missing route or heart rate is waited for before the row
    /// says it cannot be read. The ride keeps waiting after that.
    static let unreadableAfterSeconds: TimeInterval = 2 * 60 * 60
    /// Samples count as arrived when the last one is this close to the end
    /// of the last stretch of riding.
    static let heartRateArrivalSeconds: TimeInterval = 60
    /// How long late heart rate is waited for once everything else is here.
    static let heartRateWaitSeconds: TimeInterval = 30 * 60

    static func decide(
        _ snapshot: StravaRideHealthSnapshot,
        record: StravaRideUploadRecord,
        now: Date
    ) -> StravaRidePiecesDecision {
        var ride = snapshot.ride
        let routeHere = !ride.locations.isEmpty && ride.routeIsComplete
        let waitedLong = now.timeIntervalSince(record.firstSeenAt) >= unreadableAfterSeconds
        if snapshot.routeMark.expectsRoute && !routeHere {
            guard record.sendWithoutMap else {
                if snapshot.routePermissionNotAsked {
                    return .wait(.routePermissionNotAsked, heartRateWaitStartedAt: nil)
                }
                // An iPhone ride wrote its route on this phone, and a ride the
                // rider picked that ended long ago has had its time.
                let pickedLate = record.riderAsked
                    && now.timeIntervalSince(record.endDate) >= unreadableAfterSeconds
                let unreadable = snapshot.recordedOnPhone || waitedLong || pickedLate
                return .wait(unreadable ? .routeUnreadable : .routeNotArrived, heartRateWaitStartedAt: nil)
            }
        }
        // A part of a route is not sent: what is sent is what Strava keeps.
        if !routeHere || record.sendWithoutMap { ride.locations = [] }
        let hasRoute = !ride.locations.isEmpty

        let samplesArrived = ride.heartRates.last.map {
            $0.time >= lastRidingMoment(of: ride).addingTimeInterval(-heartRateArrivalSeconds)
        } ?? false
        if !hasRoute {
            if ride.heartRates.isEmpty {
                // Never sent empty.
                guard snapshot.heartRateExpected else { return .fail(.nothingToSend) }
                return .wait(
                    waitedLong ? .heartRateUnreadable : .heartRateNotArrived, heartRateWaitStartedAt: nil
                )
            }
        }
        if !samplesArrived && (snapshot.heartRateExpected || !hasRoute) {
            let started = record.heartRateWaitStartedAt.flatMap { $0 <= now ? $0 : nil } ?? now
            if now.timeIntervalSince(started) < heartRateWaitSeconds {
                return .wait(.heartRateNotArrived, heartRateWaitStartedAt: started)
            }
        }
        return .send(ride, withoutHeartRate: snapshot.heartRateExpected && ride.heartRates.isEmpty)
    }

    /// The end of the last stretch of riding: the ride's end, or the start of
    /// a pause that lasts to the end.
    static func lastRidingMoment(of ride: StravaRideUploadRide) -> Date {
        var end = ride.endDate
        for pause in ride.pauses.sorted(by: { $0.start > $1.start }) where pause.end >= end && pause.start < end {
            end = pause.start
        }
        return end
    }
}
