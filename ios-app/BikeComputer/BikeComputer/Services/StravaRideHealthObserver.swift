import Foundation
import HealthKit
import os

/// Wakes ride upload when Apple Health receives a workout or its route, also
/// while Bicino is not open. A ride recorded on Apple Watch arrives this way.
@MainActor
final class StravaRideHealthObserver {
    private let healthStore: HKHealthStore
    private var queries: [HKObserverQuery] = []
    nonisolated private static let log = Logger(subsystem: "LetItRide.BikeComputer", category: "StravaRideUpload")

    static var observedTypes: [HKSampleType] {
        [HKObjectType.workoutType(), HKSeriesType.workoutRoute(), HKQuantityType(.heartRate)]
    }

    init(healthStore: HKHealthStore) {
        self.healthStore = healthStore
    }

    /// Starts listening. After a launch in the background, Health expects
    /// these queries to be running again before the app has finished
    /// launching, and delivers the change that caused the launch to them.
    /// `onChange` gets the answer for Health and must call it exactly once.
    func start(onChange: @escaping @MainActor (_ answer: @escaping () -> Void) -> Void) {
        guard queries.isEmpty, HKHealthStore.isHealthDataAvailable() else { return }
        for type in Self.observedTypes {
            let query = HKObserverQuery(sampleType: type, predicate: nil) { _, answer, error in
                if let error {
                    Self.log.error("Health observer failed: \(error.localizedDescription, privacy: .public)")
                    answer()
                    return
                }
                Task { @MainActor in
                    onChange {
                        // Health stops waking an app that does not answer.
                        answer()
                        Self.log.info("Answered Health")
                    }
                }
            }
            healthStore.execute(query)
            queries.append(query)
        }
    }

    func stop() {
        queries.forEach { healthStore.stop($0) }
        queries = []
    }

    /// Asks Health to wake Bicino for new workouts, or to stop doing so.
    func setBackgroundDelivery(_ on: Bool) async -> Bool {
        guard HKHealthStore.isHealthDataAvailable() else { return false }
        var succeeded = true
        for type in Self.observedTypes {
            do {
                if on {
                    try await healthStore.enableBackgroundDelivery(for: type, frequency: type == HKQuantityType(.heartRate) ? .hourly : .immediate)
                } else {
                    try await healthStore.disableBackgroundDelivery(for: type)
                }
                Self.log.info("Background delivery \(on ? "on" : "off", privacy: .public) for \(type.identifier, privacy: .public)")
            } catch {
                succeeded = false
                Self.log.error("Background delivery \(on ? "on" : "off", privacy: .public) for \(type.identifier, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return succeeded
    }
}
