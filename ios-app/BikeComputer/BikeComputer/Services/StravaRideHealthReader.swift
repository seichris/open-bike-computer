import CoreLocation
import Foundation
import HealthKit
import os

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
    private static let log = Logger(subsystem: "LetItRide.BikeComputer", category: "StravaRideUpload")

    /// Everything upload reads. Workout routes are the one type the app did
    /// not read before; ask for them from the foreground, never at ride start.
    static var readTypes: Set<HKObjectType> {
        routeReadTypes.union([heartRateType, distanceType, energyType])
    }

    // HealthKit raises an Objective-C exception even for a status check
    // if the workout route is requested without its parent workout type.
    private static var routeReadTypes: Set<HKObjectType> {
        [HKObjectType.workoutType(), HKSeriesType.workoutRoute()]
    }

    func requestReadAccess() async throws {
        guard HKHealthStore.isHealthDataAvailable() else { throw StravaRideUploadSourceError.healthUnavailable }
        try await healthStore.requestAuthorization(toShare: [], read: Self.readTypes)
    }

    /// Whether iOS still has to ask for workouts and their routes.
    func mapAccessNotAsked() async -> Bool {
        (try? await healthStore.statusForAuthorizationRequest(
            toShare: [], read: Self.routeReadTypes
        )) == .shouldRequest
    }

    /// Only for the rider's own tap on a ride map, never for a thumbnail.
    func requestMapAccess() async throws {
        guard HKHealthStore.isHealthDataAvailable() else { throw StravaRideUploadSourceError.healthUnavailable }
        try await healthStore.requestAuthorization(toShare: [], read: Self.routeReadTypes)
    }

    /// Keep Health as the sole store. A preview needs neither a Strava
    /// connection nor heart-rate, energy or distance samples. Never asks for
    /// access; throws `RideMapProblem` when there is no whole route.
    func mapSegments(_ workoutID: UUID, now: Date = Date()) async throws -> [[StravaRideFileWriter.Point]] {
        do {
            guard let workout = try await workouts(
                matching: HKQuery.predicateForObject(with: workoutID)
            ).first else {
                throw await mapAccessNotAsked() ? RideMapProblem.accessNotAsked : .notFound
            }
            let result = try await route(of: workout)
            try Task.checkCancellation()
            let hasPoints = !result.locations.isEmpty
            let isWhole = hasPoints && result.complete
            let accessNotAsked = isWhole ? false : await mapAccessNotAsked()
            if let problem = RideMapProblem.missingRoute(
                mark: StravaRideRouteMark(metadataValue: workout.metadata?[WorkoutRouteRecordedMark.metadataKey]),
                hasPoints: hasPoints,
                isComplete: result.complete,
                recordedOnPhone: workout.sourceRevision.source.bundleIdentifier == appBundleID,
                accessNotAsked: accessNotAsked,
                secondsSinceEnd: now.timeIntervalSince(workout.endDate)
            ) { throw problem }
            return StravaRideFileWriter.segments(for: StravaRideUploadRide(
                workoutID: workoutID, startDate: workout.startDate, endDate: workout.endDate,
                activeDuration: workout.duration, pauses: Self.pauses(in: workout),
                locations: result.locations
            ))
        } catch let error as HKError where error.code == .errorAuthorizationNotDetermined {
            throw RideMapProblem.accessNotAsked
        }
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

    /// One ride with everything a file needs, and what is known about its
    /// pieces: the recorder's route mark, whether its statistics show heart
    /// rate, where it was recorded, and whether iOS still has to ask for the
    /// route permission.
    func snapshot(_ workoutID: UUID) async throws -> StravaRideHealthSnapshot {
        guard let workout = try await workouts(
            matching: HKQuery.predicateForObject(with: workoutID)
        ).first else { throw StravaRideUploadSourceError.workoutMissing }
        let routeRequest = try? await healthStore.statusForAuthorizationRequest(
            toShare: [], read: Self.routeReadTypes
        )
        return StravaRideHealthSnapshot(
            ride: try await ride(of: workout),
            routeMark: StravaRideRouteMark(metadataValue: workout.metadata?[WorkoutRouteRecordedMark.metadataKey]),
            heartRateExpected: workout.statistics(for: Self.heartRateType)?.averageQuantity() != nil,
            recordedOnPhone: workout.sourceRevision.source.bundleIdentifier == appBundleID,
            routePermissionNotAsked: routeRequest == .shouldRequest
        )
    }

    /// One ride with everything a file needs. `locations` is empty while
    /// Health has not received the route yet, and `routeIsComplete` is false
    /// while only part of it is here.
    private func ride(of workout: HKWorkout) async throws -> StravaRideUploadRide {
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
            (ride.locations, ride.routeIsComplete) = try await route(of: workout)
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

    /// The route's points, and whether every point Health says the route has
    /// was delivered. A Watch ride's route can reach the phone after the
    /// workout itself, and in parts.
    private func route(
        of workout: HKWorkout
    ) async throws -> (locations: [StravaRideUploadRide.Location], complete: Bool) {
        let routes = try await HKSampleQueryDescriptor(
            predicates: [.workoutRoute(HKQuery.predicateForObjects(from: workout))],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)]
        ).result(for: healthStore)
        var locations: [StravaRideUploadRide.Location] = []
        var complete = true
        for route in routes {
            var delivered = 0
            for try await location in HKWorkoutRouteQueryDescriptor(route).results(for: healthStore) {
                try Task.checkCancellation()
                delivered += 1
                guard CLLocationCoordinate2DIsValid(location.coordinate),
                      location.horizontalAccuracy >= 0 else { continue }
                locations.append(.init(
                    time: location.timestamp,
                    latitude: location.coordinate.latitude,
                    longitude: location.coordinate.longitude,
                    altitudeMeters: location.verticalAccuracy > 0 ? location.altitude : nil
                ))
            }
            if delivered < route.count {
                complete = false
                Self.log.notice(
                    "route has \(delivered, privacy: .public) of \(route.count, privacy: .public) points so far"
                )
            }
        }
        return (locations.sorted { $0.time < $1.time }, complete)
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
        StravaRideUploadRide.workoutPauses(
            from: (workout.workoutEvents ?? []).map { ($0.dateInterval.start, $0.type) },
            end: workout.endDate
        )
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
