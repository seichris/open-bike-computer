import Foundation
import HealthKit

/// Wakes ride upload when Apple Health receives a workout or its route, also
/// while Bicino is not open. A ride recorded on Apple Watch arrives this way.
@MainActor
final class StravaRideHealthObserver {
    private let healthStore: HKHealthStore
    private var queries: [HKObserverQuery] = []

    static var observedTypes: [HKSampleType] {
        [HKObjectType.workoutType(), HKSeriesType.workoutRoute()]
    }

    init(healthStore: HKHealthStore) {
        self.healthStore = healthStore
    }

    var isObserving: Bool { !queries.isEmpty }

    /// Starts listening. After a launch in the background, Health expects
    /// these queries to be running again before the app has finished
    /// launching, and delivers the change that caused the launch to them.
    func start(onChange: @escaping @MainActor @Sendable () async -> Void) {
        guard queries.isEmpty, HKHealthStore.isHealthDataAvailable() else { return }
        for type in Self.observedTypes {
            let query = HKObserverQuery(sampleType: type, predicate: nil) { _, answer, error in
                guard error == nil else {
                    answer()
                    return
                }
                Task { @MainActor in
                    await onChange()
                    // Health stops waking an app that does not answer.
                    answer()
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
    func setBackgroundDelivery(_ on: Bool) async {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        for type in Self.observedTypes {
            if on {
                try? await healthStore.enableBackgroundDelivery(for: type, frequency: .immediate)
            } else {
                try? await healthStore.disableBackgroundDelivery(for: type)
            }
        }
    }
}
