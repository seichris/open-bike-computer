import Foundation
#if os(iOS) || os(watchOS)
import HealthKit
import OSLog
#endif

nonisolated enum WorkoutFinishDisposition: String, Codable, Equatable, Sendable {
    case save
    case discard
}

nonisolated enum WorkoutFinalizationPhase: String, Codable, Equatable, Sendable {
    case requested
    case collectionEnded
    /// Persisted before invoking `finishWorkout`. A process death in this
    /// phase leaves the HealthKit commit result unknown, so recovery must
    /// reconcile rather than invoke the save adapter again.
    case finishAttempted
    case workoutSaved
}

nonisolated enum WorkoutRouteSaveStatus: String, Codable, Equatable, Sendable {
    case present
    case unavailable
    case unknown
}

nonisolated enum WorkoutLifecycleEvent: Equatable, Sendable {
    case requestStart
    case sessionRunning
    case sessionPaused
    case requestEnd(WorkoutFinishDisposition)
    /// HealthKit stopped, ended or interrupted the session before the rider
    /// chose to save or discard. The choice may follow as `.requestEnd`.
    case sessionStopped
    case sessionEnded
    case fail
    case reset
}

/// Keeps UI requests separate from HealthKit-confirmed state transitions.
/// Pause and resume intentionally have no optimistic event: callers ask the
/// session to change state and apply the delegate callback when HealthKit
/// confirms it.
nonisolated struct WorkoutLifecycleReducer: Equatable, Sendable {
    private(set) var state: WorkoutSessionStateV1 = .idle
    private(set) var finishDisposition: WorkoutFinishDisposition?
    private var finalizationClaimed = false

    @discardableResult
    mutating func apply(_ event: WorkoutLifecycleEvent) -> Bool {
        switch event {
        case .requestStart:
            guard [.idle, .ended, .failed].contains(state) else { return false }
            state = .starting
            finishDisposition = nil
            finalizationClaimed = false
        case .sessionRunning:
            guard [.starting, .running, .paused].contains(state) else { return false }
            state = .running
        case .sessionPaused:
            guard [.running, .paused].contains(state) else { return false }
            state = .paused
        case .requestEnd(let disposition):
            if state == .ending, finishDisposition == nil {
                // The session already stopped without a choice; the rider's
                // choice completes this ending and cannot be replaced later.
                finishDisposition = disposition
                finalizationClaimed = false
                return true
            }
            guard [.starting, .running, .paused].contains(state) else { return false }
            state = .ending
            finishDisposition = disposition
            finalizationClaimed = false
        case .sessionStopped:
            guard [.starting, .running, .paused].contains(state) else { return false }
            state = .ending
            finishDisposition = nil
            finalizationClaimed = false
        case .sessionEnded:
            guard state == .ending else { return false }
            state = .ended
        case .fail:
            guard state != .ended else { return false }
            state = .failed
        case .reset:
            guard [.ended, .failed].contains(state) else { return false }
            state = .idle
            finishDisposition = nil
            finalizationClaimed = false
        }
        return true
    }

    /// Returns the requested disposition once and only once after HealthKit
    /// reports that the primary session stopped and builder finalization can
    /// begin while the system remains in workout-session mode.
    mutating func claimFinalization() -> WorkoutFinishDisposition? {
        guard state == .ending,
              !finalizationClaimed,
              let finishDisposition else {
            return nil
        }
        finalizationClaimed = true
        return finishDisposition
    }

    mutating func releaseFinalizationClaimForRetry() {
        guard state == .ending else { return }
        finalizationClaimed = false
    }

}

nonisolated enum WorkoutRecoveredSessionAdoptionAction: Equatable, Sendable {
    case adopt
    case adoptStopped(WorkoutFinishDisposition)
    case adoptEnded(WorkoutFinishDisposition)
}

nonisolated enum WorkoutRecoveredSessionAdoptionPolicy {
    static func action(
        wasEndedBeforeMetadataRepair: Bool,
        isEndedAfterMetadataRepair: Bool,
        isStoppedAfterMetadataRepair: Bool = false,
        pendingDisposition: WorkoutFinishDisposition?
    ) -> WorkoutRecoveredSessionAdoptionAction {
        if wasEndedBeforeMetadataRepair || isEndedAfterMetadataRepair {
            return .adoptEnded(pendingDisposition ?? .save)
        }
        if isStoppedAfterMetadataRepair {
            return .adoptStopped(pendingDisposition ?? .save)
        }
        return .adopt
    }
}

nonisolated struct WorkoutMetricCandidate: Equatable, Sendable {
    let value: Double
    let capturedAt: Date
    let source: WorkoutMetricSourceV1

    init(value: Double, capturedAt: Date, source: WorkoutMetricSourceV1) {
        self.value = value
        self.capturedAt = capturedAt
        self.source = source
    }

    var isUsable: Bool {
        value.isFinite
            && value >= 0
            && capturedAt.timeIntervalSinceReferenceDate.isFinite
    }
}

nonisolated enum WorkoutMetricPrecedence {
    static func cyclingDistance(
        healthKit: WorkoutMetricCandidate?,
        watchRoute: WorkoutMetricCandidate?
    ) -> WorkoutMetricCandidate? {
        firstUsable([
            healthKit.flatMap { $0.source == .healthKit ? $0 : nil },
            watchRoute.flatMap { $0.source == .watchRoute ? $0 : nil },
        ])
    }

    static func currentSpeed(
        pairedSensor: WorkoutMetricCandidate?,
        healthKit: WorkoutMetricCandidate? = nil,
        watchLocation: WorkoutMetricCandidate?
    ) -> WorkoutMetricCandidate? {
        firstUsable([
            pairedSensor.flatMap { $0.source == .pairedCyclingSensor ? $0 : nil },
            healthKit.flatMap { $0.source == .healthKit ? $0 : nil },
            watchLocation.flatMap { $0.source == .watchLocation ? $0 : nil },
        ])
    }

    private static func firstUsable(
        _ candidates: [WorkoutMetricCandidate?]
    ) -> WorkoutMetricCandidate? {
        candidates.compactMap { $0 }.first(where: \.isUsable)
    }
}

/// Freshness limits apply only to instantaneous readings. Cumulative metrics
/// such as distance and active energy remain valid until HealthKit replaces
/// them with newer totals.
nonisolated enum WorkoutMetricFreshness {
    static let pairedCyclingSensorMaximumAge: TimeInterval = 5
    static let healthKitSpeedMaximumAge: TimeInterval = 5
    static let watchLocationMaximumAge: TimeInterval = 10
    static let heartRateMaximumAge: TimeInterval = 30

    static func isFresh(
        capturedAt: Date,
        now: Date,
        maximumAge: TimeInterval
    ) -> Bool {
        guard capturedAt.timeIntervalSinceReferenceDate.isFinite,
              now.timeIntervalSinceReferenceDate.isFinite,
              maximumAge.isFinite,
              maximumAge >= 0 else {
            return false
        }
        let age = now.timeIntervalSince(capturedAt)
        return age.isFinite && age >= 0 && age <= maximumAge
    }

    static func metric(
        _ metric: WorkoutMetricV1?,
        now: Date,
        maximumAge: TimeInterval
    ) -> WorkoutMetricV1? {
        guard let metric,
              isFresh(
                capturedAt: metric.capturedAt,
                now: now,
                maximumAge: maximumAge
              ) else {
            return nil
        }
        return metric
    }

    static func candidate(
        _ candidate: WorkoutMetricCandidate?,
        now: Date,
        maximumAge: TimeInterval
    ) -> WorkoutMetricCandidate? {
        guard let candidate,
              candidate.isUsable,
              isFresh(
                capturedAt: candidate.capturedAt,
                now: now,
                maximumAge: maximumAge
              ) else {
            return nil
        }
        return candidate
    }
}

nonisolated enum WorkoutElapsedTimePolicy {
    static func metric(
        builderElapsedTime: TimeInterval,
        startDate: Date?,
        capturedAt: Date
    ) -> WorkoutMetricV1? {
        guard let startDate,
              builderElapsedTime.isFinite,
              builderElapsedTime >= 0,
              startDate.timeIntervalSinceReferenceDate.isFinite,
              capturedAt.timeIntervalSinceReferenceDate.isFinite,
              capturedAt >= startDate else {
            return nil
        }
        return WorkoutMetricV1(
            value: builderElapsedTime,
            unit: .seconds,
            capturedAt: capturedAt,
            source: .healthKit
        )
    }
}

nonisolated enum WorkoutTransitionOriginPolicy {
    /// HealthKit's state callback does not itself identify who requested a
    /// pause or resume. Preserve uncertainty until an explicit rider event,
    /// detector context, or confirmed system path supplies that provenance.
    static func resolve(
        hasAutomaticContext: Bool,
        hasExplicitManualRequest: Bool,
        hasConfirmedSystemRequest: Bool = false
    ) -> WorkoutTransitionOrigin {
        if hasAutomaticContext { return .automatic }
        if hasExplicitManualRequest { return .manual }
        if hasConfirmedSystemRequest { return .system }
        return .unknown
    }
}

nonisolated struct WorkoutSystemTransitionEvent: Equatable, Sendable {
    let paused: Bool
    let capturedAt: Date
}

nonisolated enum WorkoutSystemTransitionEventPolicy {
    static let correlationWindow: TimeInterval = 2

    static func matches(
        _ event: WorkoutSystemTransitionEvent,
        paused: Bool,
        transitionAt: Date,
        lastManualRequestAt: Date,
        currentOrigin: WorkoutTransitionOrigin?
    ) -> Bool {
        guard event.paused == paused,
              event.capturedAt.timeIntervalSinceReferenceDate.isFinite,
              transitionAt.timeIntervalSinceReferenceDate.isFinite,
              lastManualRequestAt.timeIntervalSinceReferenceDate.isFinite,
              abs(event.capturedAt.timeIntervalSince(transitionAt))
                <= correlationWindow,
              event.capturedAt.timeIntervalSince(lastManualRequestAt)
                > correlationWindow else {
            return false
        }
        return currentOrigin != .manual && currentOrigin != .automatic
    }
}

nonisolated struct WorkoutRoutePointCandidate: Equatable, Sendable {
    let latitude: Double
    let longitude: Double
    let capturedAt: Date
    let horizontalAccuracy: Double
    let verticalAccuracy: Double
}

nonisolated enum WorkoutRoutePointFilter {
    static let maximumHorizontalAccuracy = 50.0
    static let maximumFutureSkew: TimeInterval = 2.0

    static func accepts(
        _ point: WorkoutRoutePointCandidate,
        workoutStart: Date,
        now: Date
    ) -> Bool {
        point.latitude.isFinite
            && (-90.0...90.0).contains(point.latitude)
            && point.longitude.isFinite
            && (-180.0...180.0).contains(point.longitude)
            && point.capturedAt.timeIntervalSinceReferenceDate.isFinite
            && point.capturedAt >= workoutStart
            && point.capturedAt <= now.addingTimeInterval(maximumFutureSkew)
            && point.horizontalAccuracy.isFinite
            && point.horizontalAccuracy >= 0
            && point.horizontalAccuracy <= maximumHorizontalAccuracy
            && point.verticalAccuracy.isFinite
    }
}

nonisolated enum WorkoutRouteSegmentFilter {
    static let maximumCyclingSpeedMetersPerSecond = 50.0

    static func accepts(
        distanceMeters: Double,
        interval: TimeInterval,
        maximumSpeed: Double = maximumCyclingSpeedMetersPerSecond
    ) -> Bool {
        distanceMeters.isFinite
            && distanceMeters >= 0
            && interval.isFinite
            && interval > 0
            && maximumSpeed.isFinite
            && maximumSpeed > 0
            && distanceMeters / interval <= maximumSpeed
    }
}

nonisolated struct WorkoutCyclingSpeedObservation: Equatable, Sendable {
    let metersPerSecond: Double
    let timestamp: Date

    init?(metersPerSecond: Double, timestamp: Date) {
        guard (0...WorkoutRouteSegmentFilter.maximumCyclingSpeedMetersPerSecond)
            .contains(metersPerSecond),
              timestamp.timeIntervalSinceReferenceDate.isFinite else { return nil }
        self.metersPerSecond = metersPerSecond
        self.timestamp = timestamp
    }
}

/// Holds GPS speed for the save decision without writing Health samples on discard.
nonisolated struct WorkoutCyclingSpeedBuffer {
    private var observations: [WorkoutCyclingSpeedObservation] = []
    private var interval: TimeInterval = 5

    mutating func record(_ observation: WorkoutCyclingSpeedObservation) {
        if let previous = observations.last,
           observation.timestamp.timeIntervalSince(previous.timestamp) < interval { return }
        // Bound storage on long rides by reducing the sampling rate in place.
        if observations.count == 8_640 {
            observations = stride(from: 0, to: observations.count, by: 2).map { observations[$0] }
            interval *= 2
        }
        observations.append(observation)
    }

    mutating func take() -> [WorkoutCyclingSpeedObservation] {
        let captured = observations
        self = Self()
        return captured
    }
}

/// Counts sustained climbs while ignoring small vertical GPS fluctuations.
nonisolated struct WorkoutCyclingElevationGain {
    private var anchor: (altitude: Double, accuracy: Double)?
    private var lastPoint: (altitude: Double, timestamp: Date)?
    private(set) var meters: Double?

    mutating func record(altitude: Double, accuracy: Double, at timestamp: Date) {
        guard altitude.isFinite, (0...20).contains(accuracy) else {
            breakSegment()
            return
        }
        if let lastPoint {
            let interval = timestamp.timeIntervalSince(lastPoint.timestamp)
            guard interval > 0 else { return }
            if interval > WorkoutRouteCaptureLifecycle.maximumSegmentGap
                || abs(altitude - lastPoint.altitude) > 5 + 6 * interval {
                breakSegment()
            }
        }
        lastPoint = (altitude, timestamp)
        guard let anchor else {
            anchor = (altitude, accuracy)
            return
        }
        if meters == nil { meters = 0 }
        let change = altitude - anchor.altitude
        if abs(change) >= max(5, accuracy, anchor.accuracy) {
            meters = (meters ?? 0) + max(0, change)
            self.anchor = (altitude, accuracy)
        }
    }

    mutating func breakSegment() {
        anchor = nil
        lastPoint = nil
    }
}

#if os(iOS) || os(watchOS)
@available(iOS 17.0, watchOS 10.0, *)
@MainActor
enum WorkoutCyclingHealthKitExport {
    static var speedType: HKQuantityType { HKQuantityType(.cyclingSpeed) }

    static func canWriteSpeed(to healthStore: HKHealthStore) -> Bool {
        healthStore.authorizationStatus(for: speedType) == .sharingAuthorized
    }

    /// Call after collection ends and only for an explicit save. HealthKit
    /// may persist added quantity samples even if the builder is discarded.
    static func write(
        elevationGainMeters: Double?,
        speeds: [WorkoutCyclingSpeedObservation],
        to builder: HKWorkoutBuilder,
        healthStore: HKHealthStore,
        endDate: Date
    ) async -> Bool {
        let logger = Logger(subsystem: "org.bicino.workout", category: "healthkit")
        var success = true
        if let elevationGainMeters, builder.metadata[HKMetadataKeyElevationAscended] == nil {
            do {
                try await builder.addMetadata([
                    HKMetadataKeyElevationAscended: HKQuantity(unit: .meter(), doubleValue: elevationGainMeters)
                ])
            } catch {
                logger.error("Could not save workout elevation gain")
                success = false
            }
        }

        // Use GPS only if the native speed series is empty to avoid counting
        // the same period twice.
        guard !speeds.isEmpty, canWriteSpeed(to: healthStore), let startDate = builder.startDate else { return success }
        let type = speedType
        let statistics = builder.statistics(for: type)
        guard statistics?.mostRecentQuantity() == nil, statistics?.averageQuantity() == nil else { return success }

        let inWorkout = speeds.filter { $0.timestamp > startDate && $0.timestamp <= endDate }
        let unit = HKUnit.meter().unitDivided(by: .second())
        for offset in stride(from: 0, to: inWorkout.count, by: 200) {
            let samples = inWorkout.dropFirst(offset).prefix(200).map { speed in
                HKQuantitySample(
                    type: type, quantity: HKQuantity(unit: unit, doubleValue: speed.metersPerSecond),
                    start: speed.timestamp, end: speed.timestamp
                )
            }
            do { try await builder.addSamples(samples) }
            catch {
                logger.error("Could not save workout GPS speed samples")
                return false
            }
        }
        return success
    }
}
#endif

/// Classify delayed points by HealthKit's transition timestamp, not callback
/// state. Bound both retained history and distance interpolation through gaps.
nonisolated struct WorkoutRouteCaptureLifecycle {
    static let maximumLateness: TimeInterval = 30
    static let maximumSegmentGap: TimeInterval = 10
    private var transitions: [(at: Date, paused: Bool)]

    init(startedAt: Date) {
        transitions = [(startedAt, false)]
    }

    mutating func record(paused: Bool, at date: Date) {
        guard date.timeIntervalSinceReferenceDate.isFinite,
              let last = transitions.last, date >= last.at else { return }
        if date == last.at { transitions.removeLast() }
        transitions.append((date, paused))
        // Points older than retained history fail closed.
        if transitions.count > 128 { transitions.removeFirst() }
    }

    func paused(at date: Date) -> Bool? {
        transitions.last(where: { $0.at <= date })?.paused
    }

    func activePeriodStart(at date: Date) -> Date? {
        guard let transition = transitions.last(where: { $0.at <= date }),
              !transition.paused else { return nil }
        return transition.at
    }
}

/// Timer pauses are not route discontinuities. Qualified movement can retain
/// route geometry during either manual or automatic pauses; stationary drift
/// cannot. HealthKit remains the owner of saved cycling distance and time.
nonisolated enum WorkoutPausedRoutePointFilter {
    static let minimumMovingSpeedMetersPerSecond = 0.8
    static let maximumHorizontalAccuracyMeters = 25.0
    static let minimumDisplacementMeters = 10.0

    static func accepts(
        reportedSpeedMetersPerSecond: Double,
        horizontalAccuracyMeters: Double,
        previousHorizontalAccuracyMeters: Double?,
        segmentDistanceMeters: Double?,
        interval: TimeInterval?
    ) -> Bool {
        guard reportedSpeedMetersPerSecond.isFinite,
              horizontalAccuracyMeters.isFinite,
              horizontalAccuracyMeters >= 0,
              horizontalAccuracyMeters <= maximumHorizontalAccuracyMeters else {
            return false
        }
        if reportedSpeedMetersPerSecond >= minimumMovingSpeedMetersPerSecond {
            return true
        }
        guard let previousHorizontalAccuracyMeters,
              previousHorizontalAccuracyMeters.isFinite,
              previousHorizontalAccuracyMeters >= 0,
              let segmentDistanceMeters,
              let interval,
              interval.isFinite,
              interval > 0 else {
            return false
        }
        let uncertaintyBound = max(
            minimumDisplacementMeters,
            horizontalAccuracyMeters + previousHorizontalAccuracyMeters
        )
        return segmentDistanceMeters >= uncertaintyBound
            && segmentDistanceMeters / interval
                >= minimumMovingSpeedMetersPerSecond
    }
}

/// Preserves a false-pause movement segment, but breaks the distance anchor
/// when a pause contains no accepted movement. That prevents the first fix
/// after a genuine stationary pause from adding accumulated GPS drift.
nonisolated struct WorkoutPausedRouteContinuity: Equatable, Sendable {
    private(set) var isPaused = false
    private(set) var acceptedMovementWhilePaused = false

    /// Returns true when the caller must break its current distance segment.
    mutating func setPaused(_ paused: Bool) -> Bool {
        if paused {
            if !isPaused {
                acceptedMovementWhilePaused = false
            }
            isPaused = true
            return false
        }
        let shouldBreakSegment = isPaused && !acceptedMovementWhilePaused
        isPaused = false
        acceptedMovementWhilePaused = false
        return shouldBreakSegment
    }

    mutating func noteAcceptedPoint() {
        if isPaused {
            acceptedMovementWhilePaused = true
        }
    }

    mutating func reset() {
        self = Self()
    }
}

nonisolated struct WorkoutSegmentCandidate: Equatable, Sendable {
    let completedSegment: WorkoutCompletedSegmentV1
    let cumulativeElapsedTime: TimeInterval
    let cumulativeDistanceMeters: Double?
    let cumulativeDistanceSource: WorkoutMetricSourceV1?
}

/// Tracks sequential user-marked workout segments using active workout time
/// and cumulative distance. The Watch persists each committed boundary in the
/// HealthKit event metadata, allowing this state to be reconstructed after
/// workout recovery without maintaining a second source of truth.
nonisolated struct WorkoutSegmentAccumulator: Equatable, Sendable {
    private(set) var workoutStart: Date?
    private(set) var nextIndex: UInt32 = 1
    private(set) var segmentStartedAt: Date?
    private(set) var elapsedTimeAtStart: TimeInterval = 0
    private(set) var distanceAtStartMeters: Double?
    private(set) var distanceSourceAtStart: WorkoutMetricSourceV1?
    private(set) var lastCompletedSegment: WorkoutCompletedSegmentV1?

    var hasCompletedSegments: Bool {
        lastCompletedSegment != nil
    }

    mutating func reset(workoutStart: Date) {
        guard workoutStart.timeIntervalSinceReferenceDate.isFinite else {
            self = Self()
            return
        }
        self.workoutStart = workoutStart
        nextIndex = 1
        segmentStartedAt = workoutStart
        elapsedTimeAtStart = 0
        distanceAtStartMeters = 0
        distanceSourceAtStart = nil
        lastCompletedSegment = nil
    }

    mutating func restore(
        workoutStart: Date,
        lastCompletedSegment: WorkoutCompletedSegmentV1?,
        cumulativeElapsedTime: TimeInterval?,
        cumulativeDistanceMeters: Double?,
        cumulativeDistanceSource: WorkoutMetricSourceV1? = nil
    ) {
        reset(workoutStart: workoutStart)
        guard let lastCompletedSegment,
              lastCompletedSegment.index < UInt32.max,
              let cumulativeElapsedTime,
              cumulativeElapsedTime.isFinite,
              cumulativeElapsedTime >= lastCompletedSegment.duration,
              cumulativeDistanceMeters.map({
                  $0.isFinite && $0 >= 0
              }) ?? true else {
            return
        }
        self.lastCompletedSegment = lastCompletedSegment
        nextIndex = lastCompletedSegment.index + 1
        segmentStartedAt = lastCompletedSegment.endedAt
        elapsedTimeAtStart = cumulativeElapsedTime
        distanceAtStartMeters = cumulativeDistanceMeters
        distanceSourceAtStart = cumulativeDistanceSource
    }

    func candidate(
        endedAt: Date,
        cumulativeElapsedTime: TimeInterval,
        cumulativeDistanceMeters: Double?,
        cumulativeDistanceSource: WorkoutMetricSourceV1? = nil
    ) -> WorkoutSegmentCandidate? {
        guard let workoutStart,
              let segmentStartedAt,
              nextIndex < UInt32.max,
              endedAt.timeIntervalSinceReferenceDate.isFinite,
              endedAt >= workoutStart,
              endedAt >= segmentStartedAt,
              cumulativeElapsedTime.isFinite,
              cumulativeElapsedTime >= elapsedTimeAtStart,
              cumulativeDistanceMeters.map({
                  $0.isFinite && $0 >= 0
              }) ?? true else {
            return nil
        }
        let duration = cumulativeElapsedTime - elapsedTimeAtStart
        let distanceMeters: Double?
        if let cumulativeDistanceMeters,
           let distanceAtStartMeters,
           cumulativeDistanceMeters >= distanceAtStartMeters,
           nextIndex == 1
            || cumulativeDistanceSource == distanceSourceAtStart {
            distanceMeters = cumulativeDistanceMeters - distanceAtStartMeters
        } else {
            distanceMeters = nil
        }
        return WorkoutSegmentCandidate(
            completedSegment: WorkoutCompletedSegmentV1(
                index: nextIndex,
                startedAt: segmentStartedAt,
                endedAt: endedAt,
                duration: duration,
                distanceMeters: distanceMeters
            ),
            cumulativeElapsedTime: cumulativeElapsedTime,
            cumulativeDistanceMeters: cumulativeDistanceMeters,
            cumulativeDistanceSource: cumulativeDistanceSource
        )
    }

    mutating func commit(_ candidate: WorkoutSegmentCandidate) -> Bool {
        guard candidate.completedSegment.index == nextIndex,
              candidate.completedSegment.startedAt == segmentStartedAt,
              nextIndex < UInt32.max else {
            return false
        }
        lastCompletedSegment = candidate.completedSegment
        nextIndex += 1
        segmentStartedAt = candidate.completedSegment.endedAt
        elapsedTimeAtStart = candidate.cumulativeElapsedTime
        distanceAtStartMeters = candidate.cumulativeDistanceMeters
        distanceSourceAtStart = candidate.cumulativeDistanceSource
        return true
    }
}

nonisolated enum WorkoutRouteQueuePolicy {
    /// Bounds retained-but-not-yet-written location data if HealthKit stalls.
    /// Overflow stops route writing for the rest of the workout. Points that
    /// HealthKit already accepted stay with the workout, which then reports
    /// its route as unknown rather than present; see
    /// `WorkoutAssociatedRoutePolicy`.
    static let maximumPendingPointCount = 200

    static func canAppend(currentCount: Int, incomingCount: Int) -> Bool {
        guard currentCount >= 0, incomingCount >= 0 else { return false }
        let (combinedCount, overflow) = currentCount.addingReportingOverflow(incomingCount)
        return !overflow && combinedCount <= maximumPendingPointCount
    }
}

nonisolated struct WorkoutRouteBatchQueue<Element> {
    private var pending: [Element] = []
    private(set) var insertedPointCount = 0
    private(set) var hasFailed = false

    var pendingCount: Int { pending.count }
    var isEmpty: Bool { pending.isEmpty }

    mutating func append(contentsOf elements: [Element]) -> Bool {
        guard !hasFailed,
              WorkoutRouteQueuePolicy.canAppend(
                currentCount: pending.count,
                incomingCount: elements.count
              ) else {
            return false
        }
        pending.append(contentsOf: elements)
        return true
    }

    mutating func takeNextBatch(maximumCount: Int = 20) -> [Element] {
        guard maximumCount > 0, !pending.isEmpty, !hasFailed else { return [] }
        let count = min(maximumCount, pending.count)
        let batch = Array(pending.prefix(count))
        pending.removeFirst(count)
        return batch
    }

    mutating func markInserted(count: Int) {
        guard count >= 0 else {
            markFailed()
            return
        }
        let (updatedCount, overflow) = insertedPointCount.addingReportingOverflow(count)
        guard !overflow else {
            markFailed()
            return
        }
        insertedPointCount = updatedCount
    }

    mutating func markFailed() {
        hasFailed = true
        pending.removeAll(keepingCapacity: false)
    }

    mutating func reset() {
        pending.removeAll(keepingCapacity: false)
        insertedPointCount = 0
        hasFailed = false
    }
}

nonisolated struct WorkoutRouteGenerationGate: Equatable, Sendable {
    private(set) var current: UInt64

    init(current: UInt64 = 0) {
        self.current = current
    }

    @discardableResult
    mutating func advance() -> UInt64 {
        current = current == UInt64.max ? 1 : current + 1
        return current
    }

    func accepts(_ generation: UInt64) -> Bool {
        generation == current
    }
}

/// Rejects delayed Core Location batches captured before the most recent
/// resume callback. This prevents paused points from entering the route merely
/// because the delegate batch arrived after the workout resumed.
nonisolated struct WorkoutRouteTimestampGate: Equatable, Sendable {
    private(set) var minimumAcceptedAt: Date

    init(workoutStart: Date) {
        minimumAcceptedAt = workoutStart
    }

    mutating func resume(at date: Date) {
        guard date.timeIntervalSinceReferenceDate.isFinite else { return }
        minimumAcceptedAt = max(minimumAcceptedAt, date)
    }

    func accepts(_ capturedAt: Date) -> Bool {
        capturedAt.timeIntervalSinceReferenceDate.isFinite
            && capturedAt >= minimumAcceptedAt
    }
}

nonisolated enum WorkoutRouteFallbackPolicy {
    /// A recovered route may already contain points that are intentionally not
    /// persisted locally. New segments therefore cannot be represented as a
    /// trustworthy whole-workout total.
    static func canProvideTotal(mayContainExistingRouteData: Bool) -> Bool {
        !mayContainExistingRouteData
    }
}

nonisolated struct WorkoutRouteDistanceAccumulator: Equatable, Sendable {
    private let canProvideTotal: Bool
    private var hasSegmentAnchor = false
    private(set) var totalMeters: Double?

    init(mayContainExistingRouteData: Bool) {
        canProvideTotal = WorkoutRouteFallbackPolicy.canProvideTotal(
            mayContainExistingRouteData: mayContainExistingRouteData
        )
        totalMeters = nil
    }

    /// `segmentDistanceFromPrevious` is nil for the first point after start,
    /// pause, or resume. The first accepted point establishes a zero-distance
    /// total; later points add their already-validated segment distances.
    mutating func appendPoint(segmentDistanceFromPrevious: Double?) {
        guard canProvideTotal else { return }
        if !hasSegmentAnchor {
            hasSegmentAnchor = true
            if totalMeters == nil {
                totalMeters = 0
            }
            return
        }
        guard let segmentDistanceFromPrevious,
              segmentDistanceFromPrevious.isFinite,
              segmentDistanceFromPrevious >= 0 else {
            return
        }
        totalMeters = (totalMeters ?? 0) + segmentDistanceFromPrevious
    }

    mutating func breakSegment() {
        hasSegmentAnchor = false
    }
}

nonisolated struct WorkoutAssociatedRouteDecision: Equatable, Sendable {
    let keepBuilderForWorkout: Bool
    let routeStatus: WorkoutRouteSaveStatus

    var routeKnownPresent: Bool { routeStatus == .present }
}

nonisolated enum WorkoutAssociatedRoutePolicy {
    static func decision(
        insertedPointCount: Int,
        routeSavingFailed: Bool,
        mayContainExistingRouteData: Bool
    ) -> WorkoutAssociatedRouteDecision {
        // A failed insert can invalidate further writes. Keep any points
        // already accepted by HealthKit, including possible pre-recovery data.
        if insertedPointCount > 0 {
            return WorkoutAssociatedRouteDecision(
                keepBuilderForWorkout: true,
                routeStatus: routeSavingFailed ? .unknown : .present
            )
        }
        return WorkoutAssociatedRouteDecision(
            keepBuilderForWorkout: mayContainExistingRouteData,
            routeStatus: mayContainExistingRouteData ? .unknown : .unavailable
        )
    }

    /// What a finished recording knows about its route. Without a route
    /// builder (route access off) no point can have been saved.
    static func routeStatus(
        hasRouteBuilder: Bool,
        insertedPointCount: Int,
        routeSavingFailed: Bool,
        mayContainExistingRouteData: Bool
    ) -> WorkoutRouteSaveStatus {
        guard hasRouteBuilder else { return .unavailable }
        return decision(
            insertedPointCount: insertedPointCount,
            routeSavingFailed: routeSavingFailed,
            mayContainExistingRouteData: mayContainExistingRouteData
        ).routeStatus
    }
}

/// The "route recorded" mark both recorders write on a saved Health workout:
/// route points were saved, none were saved, or the recorder cannot tell (a
/// recording recovered after a crash, a route write that failed after some
/// points). Strava upload reads it to decide whether to wait for a route that
/// reaches the iPhone after the workout.
nonisolated enum WorkoutRouteRecordedMark {
    static let metadataKey = "org.bicino.routeRecorded.v1"
    static let saved = "saved"
    static let none = "none"
    static let unknown = "unknown"

    static func value(for status: WorkoutRouteSaveStatus) -> String {
        switch status {
        case .present: saved
        case .unavailable: none
        case .unknown: unknown
        }
    }
}

#if os(iOS) || os(watchOS)
extension WorkoutRouteRecordedMark {
    /// Adds the mark before the workout is finished. A failed write leaves the
    /// workout without a mark, which upload treats like a workout from an older
    /// app: it waits for a route.
    @MainActor
    static func write(_ status: WorkoutRouteSaveStatus, to builder: HKWorkoutBuilder) async {
        do {
            try await builder.addMetadata([metadataKey: value(for: status)])
        } catch {
            Logger(subsystem: "org.bicino.workout", category: "healthkit")
                .error("Could not save the workout's route mark")
        }
    }
}
#endif

nonisolated struct WorkoutPreparedRoute: Equatable, Sendable {
    let routeStatus: WorkoutRouteSaveStatus
    let distanceMeters: Double?

    var routeKnownPresent: Bool { routeStatus == .present }

    init(routeStatus: WorkoutRouteSaveStatus, distanceMeters: Double?) {
        self.routeStatus = routeStatus
        self.distanceMeters = distanceMeters
    }

    init(routeKnownPresent: Bool, distanceMeters: Double?) {
        self.init(
            routeStatus: routeKnownPresent ? .present : .unavailable,
            distanceMeters: distanceMeters
        )
    }
}

nonisolated enum WorkoutFinalizationOutcome: Equatable, Sendable {
    case saved(WorkoutPreparedRoute)
    case discarded
}

nonisolated enum WorkoutFinalizationPersistenceError: Error {
    /// HealthKit definitively reported that finishing failed, but the local
    /// rollback from commit-unknown to collection-ended was not persisted.
    /// The caller must retain that known callback result in memory and retry
    /// the rollback before invoking HealthKit finish again.
    case finishFailureRollbackPending
}

nonisolated enum WorkoutSaveFinalizationMode: Equatable, Sendable {
    case full
    case finishOnly
    case alreadySaved
}

nonisolated enum WorkoutSavedMatchState: Equatable, Sendable {
    case found
    case notFound
    case queryFailed
    case unavailable
}

nonisolated enum WorkoutRecoveredSaveAction: Equatable, Sendable {
    case finalize(WorkoutSaveFinalizationMode)
    case retryReconciliation
}

nonisolated enum WorkoutRecoveredSavePolicy {
    static func action(
        phase: WorkoutFinalizationPhase,
        builderCollectionEnded: Bool,
        matchingWorkout: WorkoutSavedMatchState
    ) -> WorkoutRecoveredSaveAction {
        if phase == .workoutSaved || matchingWorkout == .found {
            return .finalize(.alreadySaved)
        }
        if phase == .finishAttempted {
            // Neither a query failure nor a no-match response proves that the
            // earlier finishWorkout call failed to commit. Only a matching
            // saved workout can resolve this state without risking a duplicate.
            return .retryReconciliation
        }
        if matchingWorkout == .queryFailed {
            return .retryReconciliation
        }
        if phase == .collectionEnded || builderCollectionEnded {
            return .finalize(.finishOnly)
        }
        return .finalize(.full)
    }
}

nonisolated enum WorkoutFinalizationOrchestrator {
    /// Owns the exact save/discard call order. The Watch manager supplies thin
    /// HealthKit adapters, while tests supply recording closures and failures.
    @MainActor
    static func run(
        disposition: WorkoutFinishDisposition,
        saveMode: WorkoutSaveFinalizationMode = .full,
        discardWorkout: @MainActor () -> Void,
        discardRoute: @MainActor () -> Void,
        completeAlreadySavedRoute: @MainActor () -> Void = {},
        prepareRoute: @MainActor () async -> WorkoutPreparedRoute,
        recoveredRouteStatus: WorkoutRouteSaveStatus = .unknown,
        markPreparedRoute: @MainActor (WorkoutRouteSaveStatus) throws -> Void = { _ in },
        endCollection: @MainActor () async throws -> Void,
        markCollectionEnded: @MainActor () throws -> Void = {},
        markFinishAttempted: @MainActor () throws -> Void = {},
        finishWorkout: @MainActor () async throws -> Void,
        markFinishFailed: @MainActor () throws -> Void = {},
        markWorkoutSaved: @MainActor () throws -> Void = {},
        workoutSavedPersistenceFailed: @MainActor () -> Void = {},
        endSession: @MainActor () -> Void
    ) async throws -> WorkoutFinalizationOutcome {
        switch disposition {
        case .discard:
            discardWorkout()
            discardRoute()
            endSession()
            return .discarded
        case .save:
            switch saveMode {
            case .full:
                let route = await prepareRoute()
                try markPreparedRoute(route.routeStatus)
                try await endCollection()
                try markCollectionEnded()
                try markFinishAttempted()
                do {
                    try await finishWorkout()
                } catch {
                    do {
                        try markFinishFailed()
                    } catch {
                        throw WorkoutFinalizationPersistenceError
                            .finishFailureRollbackPending
                    }
                    throw error
                }
                do {
                    try markWorkoutSaved()
                } catch {
                    // The HealthKit callback is authoritative: the workout is
                    // saved even if the local phase marker cannot advance.
                    // Keep moving to session teardown and let the caller
                    // archive the durable finish-attempt identity safely.
                    workoutSavedPersistenceFailed()
                }
                endSession()
                return .saved(route)
            case .finishOnly:
                try markFinishAttempted()
                do {
                    try await finishWorkout()
                } catch {
                    do {
                        try markFinishFailed()
                    } catch {
                        throw WorkoutFinalizationPersistenceError
                            .finishFailureRollbackPending
                    }
                    throw error
                }
                do {
                    try markWorkoutSaved()
                } catch {
                    workoutSavedPersistenceFailed()
                }
                endSession()
                return .saved(
                    WorkoutPreparedRoute(
                        routeStatus: recoveredRouteStatus,
                        distanceMeters: nil
                    )
                )
            case .alreadySaved:
                completeAlreadySavedRoute()
                endSession()
                return .saved(
                    WorkoutPreparedRoute(
                        routeStatus: recoveredRouteStatus,
                        distanceMeters: nil
                    )
                )
            }
        }
    }
}

nonisolated enum WorkoutTerminalRouteDistancePolicy {
    static func candidate(
        distanceMeters: Double?,
        capturedAt: Date
    ) -> WorkoutMetricCandidate? {
        guard let distanceMeters,
              distanceMeters.isFinite,
              distanceMeters >= 0,
              capturedAt.timeIntervalSinceReferenceDate.isFinite else {
            return nil
        }
        return WorkoutMetricCandidate(
            value: distanceMeters,
            capturedAt: capturedAt,
            source: .watchRoute
        )
    }
}

nonisolated enum WorkoutFinishCallbackOutcome: Equatable, Sendable {
    case saved
    case failed
}

nonisolated enum WorkoutFinishCallbackPolicy {
    /// HealthKit documents a nil workout with no error as a successful save
    /// when the saved object cannot be returned while the device is locked.
    static func outcome(
        workoutReturned: Bool,
        errorReturned: Bool
    ) -> WorkoutFinishCallbackOutcome {
        errorReturned ? .failed : .saved
    }
}

nonisolated enum WorkoutSessionFailureAction: Equatable, Sendable {
    case failStart
    case savePartialWorkout
    case finishRequestedDisposition
    case ignore
}

nonisolated enum WorkoutSessionFailurePolicy {
    static func action(
        for state: WorkoutSessionStateV1
    ) -> WorkoutSessionFailureAction {
        switch state {
        case .starting:
            .failStart
        case .running, .paused:
            .savePartialWorkout
        case .ending:
            .finishRequestedDisposition
        case .idle, .ended, .failed:
            .ignore
        }
    }
}

nonisolated enum WorkoutTerminalErrorPolicy {
    static func resolve(
        summaryError: WorkoutSafeErrorCodeV1?,
        persistedFinishError: WorkoutSafeErrorCodeV1?
    ) -> WorkoutSafeErrorCodeV1? {
        if summaryError == .anotherWorkoutActive
            || persistedFinishError == .anotherWorkoutActive {
            return .anotherWorkoutActive
        }
        return summaryError ?? persistedFinishError
    }
}

nonisolated enum WorkoutCrossAppTakeoverCopyV1 {
    static func live(disposition: WorkoutFinishDisposition) -> String {
        switch disposition {
        case .save:
            String(localized: "Another workout app took over. Bicino is saving the partial ride.")
        case .discard:
            String(localized: "Another workout app took over. Bicino is discarding the partial ride as requested.")
        }
    }

    static func summary(disposition: WorkoutFinishDisposition) -> String {
        switch disposition {
        case .save:
            String(localized: "Another workout app took over. This is the partial Bicino ride saved before the handoff.")
        case .discard:
            String(localized: "Another workout app took over. The partial Bicino ride was discarded as requested.")
        }
    }
}

nonisolated enum WorkoutRunningCallbackAction: Equatable, Sendable {
    case enterRunning
    case stopSession
    case ignore
}

nonisolated enum WorkoutRunningCallbackPolicy {
    static func action(
        for state: WorkoutSessionStateV1
    ) -> WorkoutRunningCallbackAction {
        switch state {
        case .starting, .running, .paused:
            .enterRunning
        case .ending:
            .stopSession
        case .idle, .ended, .failed:
            .ignore
        }
    }
}

nonisolated enum WorkoutRecoveryAttemptOutcome: Equatable, Sendable {
    case recovered
    case none
    case failed
}

nonisolated enum WorkoutRecoveryInitializationPolicy {
    static func shouldClearDurableIdentity(
        after outcome: WorkoutRecoveryAttemptOutcome
    ) -> Bool {
        outcome == .none
    }
}

nonisolated enum WorkoutRecoverySingleFlightPolicy {
    static func canStartRetry(
        isWorkoutActive: Bool,
        isRecovering: Bool
    ) -> Bool {
        !isWorkoutActive && !isRecovering
    }
}

nonisolated enum WorkoutFinalizationEndDatePolicy {
    static func resolve(
        authoritativeEndDate: Date?,
        callbackDate: Date
    ) -> Date {
        authoritativeEndDate ?? callbackDate
    }
}

nonisolated struct WorkoutSequenceLease: Equatable, Sendable {
    static let defaultSize: UInt64 = 1_024

    let lowerBound: UInt64
    let upperBound: UInt64
    private(set) var nextValue: UInt64

    init(after persistedHighWatermark: UInt64, size: UInt64 = defaultSize) {
        precondition(size > 0)
        if persistedHighWatermark == UInt64.max {
            self.lowerBound = UInt64.max
            self.upperBound = UInt64.max
            self.nextValue = 0
            return
        }
        let lowerBound = persistedHighWatermark + 1
        let (candidateUpperBound, overflow) = persistedHighWatermark.addingReportingOverflow(size)
        self.lowerBound = lowerBound
        self.upperBound = overflow ? UInt64.max : candidateUpperBound
        self.nextValue = lowerBound
    }

    var persistedHighWatermark: UInt64 { upperBound }

    mutating func take() -> UInt64? {
        guard nextValue != 0, nextValue <= upperBound else { return nil }
        let value = nextValue
        if nextValue == UInt64.max {
            nextValue = 0
        } else {
            nextValue += 1
        }
        return value
    }

    var isExhausted: Bool {
        nextValue == 0 || nextValue > upperBound
    }
}


/// Discard is a terminal control fact, not a saved-workout statistics report.
/// Do not read a discarded HKLiveWorkoutBuilder or carry transient metrics
/// into this envelope: moving time can exceed the chosen end timestamp and
/// stale zone/segment data can make an otherwise completed discard invalid.
nonisolated enum WorkoutDiscardCompletionPolicy {
    static func terminalSnapshot(
        startDate: Date?,
        errorCode: WorkoutSafeErrorCodeV1?
    ) -> WorkoutSnapshotV1 {
        WorkoutSnapshotV1(
            state: .ended,
            startDate: startDate,
            errorCode: errorCode,
            terminalOutcome: .discarded
        )
    }
}

/// Transient persistence/delivery failures after a confirmed discard are
/// retried automatically. Keep the durable discard identity/tombstone gate;
/// retrying must never turn a discard into a save or clear unarchived proof.
/// Save cleanup retains its existing bounded/manual recovery policy.
nonisolated enum WorkoutTerminalCleanupRetryPolicy {
    static func delay(
        disposition: WorkoutFinishDisposition?,
        completedAttempts: Int,
        baseDelay: TimeInterval,
        saveAttemptLimit: Int
    ) -> TimeInterval? {
        guard disposition == .discard || completedAttempts < saveAttemptLimit else {
            return nil
        }
        let base = baseDelay.isFinite ? max(0.001, baseDelay) : 1
        let exponent = min(15, max(0, completedAttempts))
        return min(30, base * pow(2, Double(exponent)))
    }
}
