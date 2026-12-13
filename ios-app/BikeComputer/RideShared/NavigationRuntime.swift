import Foundation

struct NavigationLocationSampleV1: Equatable {
    let coordinate: RouteCoordinateV1
    let horizontalAccuracyMeters: Double
    let courseDegrees: Double
    let speedMetersPerSecond: Double
    let altitudeMeters: Double
    let timestamp: Date

    /// Apply only at the live input boundary. Recovery, simulation and BLE
    /// readiness replays do not represent new observations.
    func isUsableLiveFix(at now: Date, after previous: Date?, futureTolerance: TimeInterval = 1) -> Bool {
        coordinate.isValid && (0...100).contains(horizontalAccuracyMeters) &&
            courseDegrees.isFinite && speedMetersPerSecond.isFinite && altitudeMeters.isFinite &&
            (-futureTolerance...10).contains(now.timeIntervalSince(timestamp)) &&
            (previous.map { timestamp > $0 } ?? true)
    }
}

enum NavigationModeV1: String, Codable, Equatable {
    case offline
    case online
    case onlineUsingCachedRoute
}

struct NavigationSnapshotV1: Equatable {
    let navigationGeneration: UInt32
    let routeID: UUID
    let revision: UInt32
    let contentHash: String?
    let currentStepIndex: Int
    let maneuver: ManeuverV1
    /// The step's sentence for the Bicino, written from the templates in
    /// the device's language (`NavigationInstructionLanguageV1.device`).
    let instruction: String
    let distanceToManeuverMeters: Double
    var routeRemainingDistanceMeters: Double
    var expectedArrival: Date?
    let offRouteDistanceMeters: Double?
    let mode: NavigationModeV1
    let routeWindow: Data
    /// Monotonic progress along `route.points` (unscaled haversine metres), the
    /// axis of a route elevation profile for the same geometry.
    var distanceAlongGeometryMeters: Double? = nil
    var projection: NavigationGeometryV1.Projection? = nil
    /// A step entered the arrival band but is still ahead on this fix.
    var imminentStep: NavigationRouteStepV1? = nil
    var imminentDistanceMeters: Double? = nil
    /// The step as data, for the iPhone and Watch to show and speak in the
    /// app's language.
    var turn: NavigationTurnV1? = nil
}

enum NavigationRuntimeError: Error, Equatable {
    case invalidLocation
    case invalidCheckpoint
    case noActiveRoute
    case noProjectableGeometry
}

struct NavigationStartAssessmentV1: Equatable {
    static let warningDistanceMeters = 250.0

    let distanceToRouteStartMeters: Double
    let requiresConfirmation: Bool
}

enum NavigationInitialStepStrategyV1: Equatable {
    case first
    case nearestUnambiguous
    case checkpoint(stepIndex: Int)
}

struct NavigationRuntimeV1 {
    nonisolated static let minimumProjectionAmbiguityMeters = 20.0

    private(set) var route: NavigationRouteV1?
    private(set) var snapshot: NavigationSnapshotV1?
    private(set) var generation: UInt32 = 0

    private var contentHash: String?
    private var mode: NavigationModeV1 = .offline
    private var initialStepStrategy: NavigationInitialStepStrategyV1 = .nearestUnambiguous
    private var cumulativeDistances: [Double] = []
    private var lastDistanceAlongGeometry: Double?
    private var lastSegmentIndex: Int?
    private var currentStepIndex = 0
    private var consecutiveOffRouteSamples = 0
    private var isOffRoute = false
    private var lastProcessedSample: NavigationLocationSampleV1?

    mutating func start(
        route: NavigationRouteV1,
        contentHash: String? = nil,
        mode: NavigationModeV1,
        initialStepStrategy: NavigationInitialStepStrategyV1 = .nearestUnambiguous,
        initialLocation: NavigationLocationSampleV1? = nil
    ) throws -> NavigationStartAssessmentV1 {
        var candidate = self
        let assessment = try candidate.configureStart(
            route: route,
            contentHash: contentHash,
            mode: mode,
            initialStepStrategy: initialStepStrategy,
            initialLocation: initialLocation
        )
        self = candidate
        return assessment
    }

    private mutating func configureStart(
        route: NavigationRouteV1,
        contentHash: String?,
        mode: NavigationModeV1,
        initialStepStrategy: NavigationInitialStepStrategyV1,
        initialLocation: NavigationLocationSampleV1?
    ) throws -> NavigationStartAssessmentV1 {
        try route.validate()
        if case .checkpoint(let stepIndex) = initialStepStrategy {
            guard route.steps.indices.contains(stepIndex) else {
                throw NavigationRuntimeError.invalidCheckpoint
            }
        }
        self.route = route
        self.contentHash = contentHash
        self.mode = mode
        self.initialStepStrategy = initialStepStrategy
        cumulativeDistances = NavigationGeometryV1.cumulativeDistances(for: route.points)
        lastDistanceAlongGeometry = nil
        lastSegmentIndex = nil
        currentStepIndex = 0
        consecutiveOffRouteSamples = 0
        isOffRoute = false
        lastProcessedSample = nil
        snapshot = nil
        advanceGeneration()

        let assessment: NavigationStartAssessmentV1
        if let initialLocation {
            guard initialLocation.coordinate.isValid else {
                throw NavigationRuntimeError.invalidLocation
            }
            let distance = NavigationGeometryV1.distance(
                from: initialLocation.coordinate,
                to: route.points[0]
            )
            assessment = NavigationStartAssessmentV1(
                distanceToRouteStartMeters: distance,
                requiresConfirmation: distance > NavigationStartAssessmentV1.warningDistanceMeters
            )
            _ = try process(initialLocation)
        } else {
            assessment = NavigationStartAssessmentV1(
                distanceToRouteStartMeters: 0,
                requiresConfirmation: false
            )
        }
        return assessment
    }

    mutating func replaceRoute(
        _ route: NavigationRouteV1,
        contentHash: String? = nil,
        mode: NavigationModeV1,
        currentLocation: NavigationLocationSampleV1
    ) throws -> NavigationSnapshotV1 {
        var candidate = self
        _ = try candidate.configureStart(
            route: route,
            contentHash: contentHash,
            mode: mode,
            initialStepStrategy: .nearestUnambiguous,
            initialLocation: nil
        )
        let replacement = try candidate.process(currentLocation)
        self = candidate
        return replacement
    }

    /// Continues the same route at a confirmed rejoin point after a temporary
    /// detour. Unlike `replaceRoute` it keeps the generation, route identity
    /// and content hash, and puts progress and the current step exactly at
    /// `distanceAlongGeometryMeters`, so steps skipped on the detour are not
    /// replayed one per fix.
    mutating func resume(
        atDistanceAlongGeometry distanceAlongGeometryMeters: Double,
        currentLocation: NavigationLocationSampleV1
    ) throws -> NavigationSnapshotV1 {
        guard let route else { throw NavigationRuntimeError.noActiveRoute }
        guard distanceAlongGeometryMeters.isFinite else { throw NavigationRuntimeError.invalidLocation }
        let measuredTotal = cumulativeDistances.last ?? 0
        let along = min(max(distanceAlongGeometryMeters, 0), measuredTotal)
        let referenceTotal = route.distanceMeters > 0 ? route.distanceMeters : measuredTotal
        let scale = measuredTotal > 0 ? referenceTotal / measuredTotal : 1
        var candidate = self
        var segment = 0
        while segment + 1 < cumulativeDistances.count - 1, cumulativeDistances[segment + 1] <= along {
            segment += 1
        }
        candidate.lastSegmentIndex = segment
        candidate.lastDistanceAlongGeometry = along
        candidate.currentStepIndex = route.steps.firstIndex { step in
            cumulativeDistances[step.geometryEndIndex] * scale + 0.5 >= along * scale
        } ?? (route.steps.count - 1)
        candidate.consecutiveOffRouteSamples = 0
        candidate.isOffRoute = false
        candidate.lastProcessedSample = nil
        let snapshot = try candidate.process(currentLocation)
        self = candidate
        return snapshot
    }

    mutating func stop() {
        route = nil
        snapshot = nil
        contentHash = nil
        cumulativeDistances = []
        lastDistanceAlongGeometry = nil
        lastSegmentIndex = nil
        currentStepIndex = 0
        consecutiveOffRouteSamples = 0
        isOffRoute = false
        lastProcessedSample = nil
        advanceGeneration()
    }

    mutating func setMode(_ mode: NavigationModeV1) {
        self.mode = mode
        if let snapshot {
            self.snapshot = NavigationSnapshotV1(
                navigationGeneration: snapshot.navigationGeneration,
                routeID: snapshot.routeID,
                revision: snapshot.revision,
                contentHash: snapshot.contentHash,
                currentStepIndex: snapshot.currentStepIndex,
                maneuver: snapshot.maneuver,
                instruction: snapshot.instruction,
                distanceToManeuverMeters: snapshot.distanceToManeuverMeters,
                routeRemainingDistanceMeters: snapshot.routeRemainingDistanceMeters,
                expectedArrival: snapshot.expectedArrival,
                offRouteDistanceMeters: snapshot.offRouteDistanceMeters,
                mode: mode,
                routeWindow: snapshot.routeWindow,
                distanceAlongGeometryMeters: snapshot.distanceAlongGeometryMeters,
                projection: snapshot.projection,
                imminentStep: snapshot.imminentStep,
                imminentDistanceMeters: snapshot.imminentDistanceMeters,
                turn: snapshot.turn
            )
        }
    }

    mutating func process(
        _ sample: NavigationLocationSampleV1
    ) throws -> NavigationSnapshotV1 {
        guard sample.coordinate.isValid,
              sample.horizontalAccuracyMeters.isFinite,
              sample.courseDegrees.isFinite,
              sample.speedMetersPerSecond.isFinite,
              sample.altitudeMeters.isFinite,
              sample.timestamp.timeIntervalSince1970.isFinite else {
            throw NavigationRuntimeError.invalidLocation
        }
        guard let route else { throw NavigationRuntimeError.noActiveRoute }
        if sample == lastProcessedSample, let snapshot {
            return snapshot
        }

        let projections = candidateProjections(for: sample, route: route)
        guard let closestDistance = projections.map(\.crossTrackDistanceMeters).min(),
              !projections.isEmpty else {
            throw NavigationRuntimeError.noProjectableGeometry
        }

        let accuracy = sample.horizontalAccuracyMeters >= 0
            ? sample.horizontalAccuracyMeters
            : 0
        // Treat projections inside the same 20 m maneuver-arrival band as
        // ambiguous. Continuity then wins on loopbacks, while `.first` keeps a
        // new ride from starting near the end of its first curved maneuver.
        let ambiguityTolerance = max(accuracy, Self.minimumProjectionAmbiguityMeters)
        let plausible = projections.filter {
            $0.crossTrackDistanceMeters <= closestDistance + ambiguityTolerance
        }
        let selectedProjection = selectProjection(
            candidates: plausible.isEmpty ? projections : plausible,
            initialStrategy: lastDistanceAlongGeometry == nil
                ? initialStepStrategy
                : nil,
            route: route,
            ambiguityTolerance: ambiguityTolerance
        )
        guard let selectedProjection else {
            throw NavigationRuntimeError.noProjectableGeometry
        }
        lastSegmentIndex = selectedProjection.segmentIndex

        let measuredTotal = cumulativeDistances.last ?? 0
        let referenceTotal = route.distanceMeters > 0 ? route.distanceMeters : measuredTotal
        let scale = measuredTotal > 0 ? referenceTotal / measuredTotal : 1
        let isInitialProjection = lastDistanceAlongGeometry == nil
        let selectedAlongGeometry = selectedProjection.distanceAlongRouteMeters
        let distanceAlongGeometry = max(
            lastDistanceAlongGeometry ?? selectedAlongGeometry,
            selectedAlongGeometry
        )
        lastDistanceAlongGeometry = distanceAlongGeometry
        let distanceAlong = distanceAlongGeometry * scale
        let previousStep = currentStepIndex
        if isInitialProjection {
            let projectedStep = stepIndex(
                forDistanceAlong: distanceAlong,
                route: route,
                scale: scale
            )
            switch initialStepStrategy {
            case .first:
                currentStepIndex = 0
            case .nearestUnambiguous:
                currentStepIndex = projectedStep
            case .checkpoint(let stepIndex):
                currentStepIndex = max(stepIndex, projectedStep)
            }
        } else {
            advanceStepIfReached(
                sample: sample,
                distanceAlong: distanceAlong,
                route: route,
                scale: scale
            )
        }

        updateDeviation(
            crossTrackDistance: selectedProjection.crossTrackDistanceMeters,
            horizontalAccuracy: sample.horizontalAccuracyMeters
        )

        let step = route.steps[currentStepIndex]
        let remainingDistance = max(referenceTotal - distanceAlong, 0)
        let stepStartMeasured = cumulativeDistances[step.geometryStartIndex]
        let stepEndMeasured = cumulativeDistances[step.geometryEndIndex]
        let stepMeasuredLength = max(stepEndMeasured - stepStartMeasured, 0)
        let stepProgress = min(
            max(distanceAlongGeometry - stepStartMeasured, 0),
            stepMeasuredLength
        )
        let projectedManeuverDistance: Double
        if stepMeasuredLength > 0, step.distanceMeters > 0 {
            projectedManeuverDistance = max(
                step.distanceMeters * (1 - stepProgress / stepMeasuredLength),
                0
            )
        } else {
            projectedManeuverDistance = max(
                stepEndMeasured * scale - distanceAlong,
                0
            )
        }
        let stepEndpoint = route.points[step.geometryEndIndex]
        let endpointDistance = NavigationGeometryV1.distance(
            from: sample.coordinate,
            to: stepEndpoint
        )
        let maneuverDistance = projectedManeuverDistance <= 0 && endpointDistance >= 20
            ? endpointDistance
            : projectedManeuverDistance
        let expectedArrival: Date? = {
            guard let expected = route.expectedTravelTimeSeconds,
                  referenceTotal > 0 else { return nil }
            return sample.timestamp.addingTimeInterval(
                max(expected * remainingDistance / referenceTotal, 0)
            )
        }()
        let window = NavigationGeometryV1.forwardWindow(points: route.points, from: selectedProjection)
        var imminent: NavigationRouteStepV1?
        var imminentDistance: Double?
        if !isInitialProjection, currentStepIndex == previousStep + 1, !isOffRoute {
            let prior = route.steps[previousStep]
            let ahead = cumulativeDistances[prior.geometryEndIndex] - distanceAlongGeometry
            if ahead > 0.5, ahead <= 20, selectedProjection.crossTrackDistanceMeters < 20 {
                imminent = prior
                imminentDistance = ahead
            }
        }

        let turn = step.resolvedTurn
        let next = NavigationSnapshotV1(
            navigationGeneration: generation,
            routeID: route.routeID,
            revision: route.revision,
            contentHash: contentHash,
            currentStepIndex: currentStepIndex,
            maneuver: step.guidanceManeuver(for: turn),
            instruction: NavigationInstructionWriterV1.sentence(for: turn, in: .device),
            distanceToManeuverMeters: maneuverDistance,
            routeRemainingDistanceMeters: remainingDistance,
            expectedArrival: expectedArrival,
            offRouteDistanceMeters: isOffRoute
                ? selectedProjection.crossTrackDistanceMeters
                : nil,
            mode: mode,
            routeWindow: window ?? Data(),
            distanceAlongGeometryMeters: distanceAlongGeometry,
            projection: selectedProjection,
            imminentStep: imminent,
            imminentDistanceMeters: imminentDistance,
            turn: turn
        )
        snapshot = next
        lastProcessedSample = sample
        return next
    }

    private func selectProjection(
        candidates: [NavigationGeometryV1.Projection],
        initialStrategy: NavigationInitialStepStrategyV1?,
        route: NavigationRouteV1,
        ambiguityTolerance: Double
    ) -> NavigationGeometryV1.Projection? {
        guard let lastDistanceAlongGeometry else {
            let earliest = candidates.min {
                $0.distanceAlongRouteMeters < $1.distanceAlongRouteMeters
            }
            if initialStrategy == .first {
                return earliest
            }
            if case .checkpoint(let stepIndex) = initialStrategy {
                let step = route.steps[stepIndex]
                let target = (
                    cumulativeDistances[step.geometryStartIndex] +
                    cumulativeDistances[step.geometryEndIndex]
                ) / 2
                return candidates.min {
                    abs($0.distanceAlongRouteMeters - target) <
                        abs($1.distanceAlongRouteMeters - target)
                }
            }
            let closest = candidates.map(\.crossTrackDistanceMeters).min() ?? .infinity
            let nearest = candidates
                .filter { abs($0.crossTrackDistanceMeters - closest) < 0.001 }
                .min { $0.distanceAlongRouteMeters < $1.distanceAlongRouteMeters }
            // A loop or out-and-back passes its own start again later, often
            // as its finish. A ride started at the start begins there instead
            // of on that later pass; anywhere else the nearest pass still wins.
            if let nearest, let earliest,
               earliest.distanceAlongRouteMeters <= ambiguityTolerance,
               nearest.distanceAlongRouteMeters - earliest.distanceAlongRouteMeters >
                   ambiguityTolerance * 2 {
                return earliest
            }
            return nearest
        }
        let closestProgress = candidates.min { lhs, rhs in
            let lhsDelta = abs(lhs.distanceAlongRouteMeters - lastDistanceAlongGeometry)
            let rhsDelta = abs(rhs.distanceAlongRouteMeters - lastDistanceAlongGeometry)
            if lhsDelta == rhsDelta {
                return lhs.crossTrackDistanceMeters < rhs.crossTrackDistanceMeters
            }
            return lhsDelta < rhsDelta
        }
        // Steps only advance at their endpoints, so a candidate more than the
        // band before the current step lies on a pass the rider completed. On
        // an out-and-back that is the outbound street during the return, and
        // progress never decreases, so it would freeze guidance at the
        // turnaround. Then prefer the pass ahead when it is no farther, with
        // room for a turnaround anywhere inside the stop's arrival band.
        guard let closestProgress else { return nil }
        let currentStepStart = cumulativeDistances[
            route.steps[currentStepIndex].geometryStartIndex
        ]
        guard closestProgress.distanceAlongRouteMeters <
                currentStepStart - ambiguityTolerance else {
            return closestProgress
        }
        let behind = lastDistanceAlongGeometry - closestProgress.distanceAlongRouteMeters
        return candidates
            .filter {
                $0.distanceAlongRouteMeters >= lastDistanceAlongGeometry &&
                    $0.distanceAlongRouteMeters - lastDistanceAlongGeometry <=
                        behind + ambiguityTolerance * 2
            }
            .min { $0.distanceAlongRouteMeters < $1.distanceAlongRouteMeters }
            ?? closestProgress
    }

    private func candidateProjections(
        for sample: NavigationLocationSampleV1,
        route: NavigationRouteV1
    ) -> [NavigationGeometryV1.Projection] {
        guard let lastSegmentIndex else {
            return NavigationGeometryV1.projections(
                of: sample.coordinate,
                onto: route.points,
                cumulativeDistances: cumulativeDistances
            )
        }

        let segmentCount = route.points.count - 1
        let localRange = max(lastSegmentIndex - 25, 0)..<min(
            lastSegmentIndex + 251,
            segmentCount
        )
        let local = NavigationGeometryV1.projections(
            of: sample.coordinate,
            onto: route.points,
            cumulativeDistances: cumulativeDistances,
            segmentRange: localRange
        )
        let localDistance = local.map(\.crossTrackDistanceMeters).min() ?? .infinity
        let accuracy = max(sample.horizontalAccuracyMeters, 0)
        if localDistance <= max(100, accuracy * 3) {
            return local
        }

        // A large jump can be a resumed session, a stale prior cursor, or a
        // rejoin elsewhere on a loop. Fall back to the complete route only in
        // that exceptional case instead of allocating 50k projections for
        // every ordinary Watch GPS update.
        return NavigationGeometryV1.projections(
            of: sample.coordinate,
            onto: route.points,
            cumulativeDistances: cumulativeDistances
        )
    }

    private func stepIndex(
        forDistanceAlong distanceAlong: Double,
        route: NavigationRouteV1,
        scale: Double
    ) -> Int {
        let candidate = route.steps.firstIndex { step in
            cumulativeDistances[step.geometryEndIndex] * scale + 0.5 >= distanceAlong
        } ?? (route.steps.count - 1)
        return max(currentStepIndex, candidate)
    }

    private mutating func advanceStepIfReached(
        sample: NavigationLocationSampleV1,
        distanceAlong: Double,
        route: NavigationRouteV1,
        scale: Double
    ) {
        guard currentStepIndex < route.steps.count - 1 else { return }
        let originalStep = currentStepIndex
        let travel = [lastProcessedSample?.coordinate ?? sample.coordinate, sample.coordinate]
        let distances = NavigationGeometryV1.cumulativeDistances(for: travel)
        let crossingTolerance = min(
            50,
            max(
                20,
                max(
                    lastProcessedSample?.horizontalAccuracyMeters ?? 0,
                    sample.horizontalAccuracyMeters
                )
            )
        )
        var lastCrossing = 0.0

        while currentStepIndex < route.steps.count - 1 {
            let step = route.steps[currentStepIndex]
            let end = route.points[step.geometryEndIndex]
            let remaining = cumulativeDistances[step.geometryEndIndex] * scale - distanceAlong
            let near = NavigationGeometryV1.distance(from: sample.coordinate, to: end) < 20
            // Proximity may advance one instruction. To skip any more, the
            // same travel chord must have crossed them in order, including
            // intervening bends. A shortcut or a loop is not such evidence.
            if currentStepIndex == originalStep, near, remaining >= 0, remaining <= 20 {
                currentStepIndex += 1
                return
            }
            guard remaining <= 0 else { return }
            if !near && remaining > -20 { return }
            let first = currentStepIndex == originalStep ? step.geometryEndIndex : step.geometryStartIndex
            for vertex in first...step.geometryEndIndex {
                guard let crossing = NavigationGeometryV1.projections(
                    of: route.points[vertex], onto: travel, cumulativeDistances: distances
                ).first, crossing.crossTrackDistanceMeters <= crossingTolerance,
                   crossing.distanceAlongRouteMeters + 0.5 >= lastCrossing else {
                    if currentStepIndex == originalStep, near { currentStepIndex += 1 }
                    return
                }
                lastCrossing = max(lastCrossing, crossing.distanceAlongRouteMeters)
            }
            currentStepIndex += 1
        }
    }

    private mutating func updateDeviation(
        crossTrackDistance: Double,
        horizontalAccuracy: Double
    ) {
        guard horizontalAccuracy >= 0, horizontalAccuracy <= 50 else { return }
        let threshold = max(30, horizontalAccuracy * 2)
        if crossTrackDistance > threshold {
            consecutiveOffRouteSamples += 1
            if consecutiveOffRouteSamples >= 3 {
                isOffRoute = true
            }
        } else {
            consecutiveOffRouteSamples = 0
            isOffRoute = false
        }
    }

    private mutating func advanceGeneration() {
        generation &+= 1
        if generation == 0 {
            generation = 1
        }
    }
}
