import CoreLocation
import Foundation
import HealthKit

/// Reads Bicino's finished rides from Apple Health for Strava upload. Health
/// stays the only copy of a ride: nothing read here is stored by the app.
nonisolated struct StravaRideHealthReader: Sendable {
    let healthStore: HKHealthStore
    /// Bicino's own bundle identifier. Only rides saved by this app or its
    /// Watch app are ever read, so another app's workout is never uploaded.
    let appBundleID: String

    static let heartRateType = HKQuantityType(.heartRate)
    static let distanceType = HKQuantityType(.distanceCycling)
    static let energyType = HKQuantityType(.activeEnergyBurned)

    /// Everything upload reads. Workout routes are the one type the app did
    /// not read before; ask for them from the foreground, never at ride start.
    static var readTypes: Set<HKObjectType> {
        [HKObjectType.workoutType(), HKSeriesType.workoutRoute(), heartRateType, distanceType, energyType]
    }

    func requestReadAccess() async throws {
        guard HKHealthStore.isHealthDataAvailable() else { throw StravaRideUploadSourceError.healthUnavailable }
        try await healthStore.requestAuthorization(toShare: [], read: Self.readTypes)
    }

    /// Bicino's cycling workouts that ended at or after the given moment.
    func candidates(endingFrom earliest: Date) async throws -> [StravaRideUploadCandidate] {
        try await workouts(matching: HKQuery.predicateForSamples(
            withStart: earliest, end: nil, options: []
        )).map { workout in
            StravaRideUploadCandidate(
                workoutID: workout.uuid,
                startDate: workout.startDate,
                endDate: workout.endDate,
                activeDuration: workout.duration,
                distanceMeters: Self.total(Self.distanceType, .meter(), of: workout)
            )
        }
    }

    /// One ride with everything a file needs. `locations` is empty while
    /// Health has not received the route yet.
    func ride(_ workoutID: UUID) async throws -> StravaRideUploadRide {
        guard let workout = try await workouts(
            matching: HKQuery.predicateForObject(with: workoutID)
        ).first else { throw StravaRideUploadSourceError.workoutMissing }
        var ride = StravaRideUploadRide(
            workoutID: workout.uuid,
            startDate: workout.startDate,
            endDate: workout.endDate,
            activeDuration: workout.duration,
            distanceMeters: Self.total(Self.distanceType, .meter(), of: workout),
            activeKilocalories: Self.total(Self.energyType, .kilocalorie(), of: workout)
        )
        ride.pauses = Self.pauses(in: workout)
        do {
            ride.locations = try await locations(of: workout)
            ride.heartRates = try await heartRates(during: workout)
            ride.distances = try await distances(of: workout)
        } catch {
            throw Self.mapped(error)
        }
        return ride
    }

    // MARK: Queries

    private func workouts(matching predicate: NSPredicate) async throws -> [HKWorkout] {
        guard HKHealthStore.isHealthDataAvailable() else { throw StravaRideUploadSourceError.healthUnavailable }
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.workout(NSCompoundPredicate(andPredicateWithSubpredicates: [
                predicate, HKQuery.predicateForWorkouts(with: .cycling),
            ]))],
            sortDescriptors: [SortDescriptor(\.endDate, order: .forward)]
        )
        do {
            return try await descriptor.result(for: healthStore).filter { workout in
                let source = workout.sourceRevision.source.bundleIdentifier
                return (source == appBundleID || source == appBundleID + ".watchkitapp")
                    && workout.endDate >= workout.startDate
                    && workout.duration.isFinite && workout.duration >= 0
            }
        } catch {
            throw Self.mapped(error)
        }
    }

    private func locations(of workout: HKWorkout) async throws -> [StravaRideUploadRide.Location] {
        let routes = try await HKSampleQueryDescriptor(
            predicates: [.workoutRoute(HKQuery.predicateForObjects(from: workout))],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)]
        ).result(for: healthStore)
        var locations: [StravaRideUploadRide.Location] = []
        for route in routes {
            for try await location in HKWorkoutRouteQueryDescriptor(route).results(for: healthStore) {
                guard CLLocationCoordinate2DIsValid(location.coordinate),
                      location.horizontalAccuracy >= 0 else { continue }
                locations.append(.init(
                    time: location.timestamp,
                    latitude: location.coordinate.latitude,
                    longitude: location.coordinate.longitude,
                    altitudeMeters: location.verticalAccuracy > 0 ? location.altitude : nil
                ))
            }
        }
        return locations.sorted { $0.time < $1.time }
    }

    /// Every heart-rate value in the ride's time span, with series expanded so
    /// each beat count keeps its own time. Not limited to the workout's own
    /// samples: an iPhone ride takes its heart rate from the Watch.
    private func heartRates(during workout: HKWorkout) async throws -> [StravaRideUploadRide.HeartRate] {
        let unit = HKUnit.count().unitDivided(by: .minute())
        let descriptor = HKQuantitySeriesSampleQueryDescriptor(
            predicate: .quantitySample(
                type: Self.heartRateType,
                predicate: HKQuery.predicateForSamples(
                    withStart: workout.startDate, end: workout.endDate, options: []
                )
            ),
            options: .orderByQuantitySampleStartDate
        )
        var values: [StravaRideUploadRide.HeartRate] = []
        for try await entry in descriptor.results(for: healthStore) {
            values.append(.init(
                time: entry.dateInterval.start,
                beatsPerMinute: entry.quantity.doubleValue(for: unit)
            ))
        }
        return values.sorted { $0.time < $1.time }
    }

    /// The workout's own distance samples. Samples of other sources in the
    /// same time span would count the same road twice.
    private func distances(of workout: HKWorkout) async throws -> [StravaRideUploadRide.Distance] {
        let samples = try await HKSampleQueryDescriptor(
            predicates: [.quantitySample(
                type: Self.distanceType, predicate: HKQuery.predicateForObjects(from: workout)
            )],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)]
        ).result(for: healthStore)
        return samples.map {
            .init(start: $0.startDate, end: $0.endDate, meters: $0.quantity.doubleValue(for: .meter()))
        }
    }

    // MARK: Values

    /// Pauses from the workout's own pause and resume events.
    static func pauses(in workout: HKWorkout) -> [DateInterval] {
        pauses(
            from: (workout.workoutEvents ?? []).compactMap { event in
                switch event.type {
                case .pause, .motionPaused: (event.dateInterval.start, true)
                case .resume, .motionResumed: (event.dateInterval.start, false)
                default: nil
                }
            },
            end: workout.endDate
        )
    }

    /// Pairs each pause with the next resume. A pause never resumed lasts to
    /// the end of the ride.
    static func pauses(from events: [(time: Date, isPause: Bool)], end: Date) -> [DateInterval] {
        var intervals: [DateInterval] = []
        var pausedSince: Date?
        for event in events.sorted(by: { $0.time < $1.time }) {
            if event.isPause {
                if pausedSince == nil { pausedSince = event.time }
            } else if let start = pausedSince {
                if event.time > start { intervals.append(DateInterval(start: start, end: event.time)) }
                pausedSince = nil
            }
        }
        if let start = pausedSince, end > start {
            intervals.append(DateInterval(start: start, end: end))
        }
        return intervals
    }

    private static func total(_ type: HKQuantityType, _ unit: HKUnit, of workout: HKWorkout) -> Double? {
        guard let value = workout.statistics(for: type)?.sumQuantity()?.doubleValue(for: unit),
              value.isFinite, value >= 0 else { return nil }
        return value
    }

    private static func mapped(_ error: Error) -> Error {
        if let health = error as? HKError, health.code == .errorDatabaseInaccessible {
            return StravaRideUploadSourceError.phoneLocked
        }
        return error
    }
}
