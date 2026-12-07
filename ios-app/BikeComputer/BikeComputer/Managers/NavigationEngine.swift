//
//  NavigationEngine.swift
//  BikeComputer
//
//  Headless Navigation Engine for Bike Computer
//  Monitors location, extracts route instructions, and sends to ESP32 via BLE
//

import Foundation
import Combine
import MapKit
import CoreLocation

#if DEBUG
enum OrchardCameraTrial: String, Codable {
    case normal = "moving-ab"
    case braking = "moving-brake"
    case missed = "moving-miss"
    case sharp = "moving-sharp"
    case reroute = "moving-reroute"
    case noisyWrongExit = "moving-noisy-wrong-exit"
}

struct OrchardCameraFixture {
    let trial: OrchardCameraTrial
    let startMeters: Double
    let cornerMeters: Double
    let entryHeading: Double
    let exitHeading: Double
    let originalExitHeading: Double?

    private let cruiseSpeed = 25.0 / 3.6
    private let brakeDuration = 2.0
    private let stopDuration = 4.0
    private var usesBraking: Bool { trial == .braking || trial == .noisyWrongExit }
    private var brakeStart: Double { cornerMeters - 12.0 }
    private var brakeStartTime: Double { (brakeStart - startMeters) / cruiseSpeed }
    private var acceleration: Double { cruiseSpeed / brakeDuration }
    private var stopMeters: Double { brakeStart + cruiseSpeed * brakeDuration / 2 }

    var cornerTime: Double {
        guard usesBraking else { return (cornerMeters - startMeters) / cruiseSpeed }
        return brakeStartTime + brakeDuration + stopDuration
            + sqrt(2 * (cornerMeters - stopMeters) / acceleration)
    }

    func motion(_ elapsed: Double) -> (metres: Double, speed: Double) {
        guard usesBraking, elapsed >= brakeStartTime else {
            return (startMeters + cruiseSpeed * elapsed, cruiseSpeed)
        }
        let sinceBraking = elapsed - brakeStartTime
        if sinceBraking < brakeDuration {
            return (brakeStart + cruiseSpeed * sinceBraking - acceleration * sinceBraking * sinceBraking / 2,
                    cruiseSpeed - acceleration * sinceBraking)
        }
        let sinceStopped = sinceBraking - brakeDuration
        if sinceStopped < stopDuration { return (stopMeters, 0) }
        let sinceRestart = sinceStopped - stopDuration
        if sinceRestart < brakeDuration {
            return (stopMeters + acceleration * sinceRestart * sinceRestart / 2,
                    acceleration * sinceRestart)
        }
        return (stopMeters + cruiseSpeed * (sinceRestart - brakeDuration / 2), cruiseSpeed)
    }

    var wrongExitHeading: Double {
        (exitHeading - 28.0 + 360).truncatingRemainder(dividingBy: 360)
    }

    // One deterministic perturbation per second after the fork, with positive
    // cross-track offset pointing toward the planned exit.
    static let wrongExitHeadingNoise: [Double] = [9, 5, -8, 10, -6, 4, -10, 2]
    static let wrongExitCrossTrackNoise: [Double] = [0.8, 1.7, -1.4, 1.2, -0.9, 1.4, -1.6, 0.4]
}

private struct OrchardCameraReplay {
    let fixture: OrchardCameraFixture
    let corner: CLLocationCoordinate2D
    let startedAt: TimeInterval
    let replacement: NavigationRouteV1?
    let rerouteAtMeters: Double?
    let onReroute: ((Double) -> Void)?
}
#endif

/// Active route geometry for elevation consumers. Saved routes carry their
/// archive content hash; MapKit routes and reroutes do not.
struct NavigationElevationRouteV1: Equatable {
    let route: NavigationRouteV1
    let contentHash: String?
    let navigationGeneration: UInt32
}

/// Loop/crossing-safe along-route progress from the shared runtime matcher.
struct NavigationElevationProgressV1: Equatable {
    let navigationGeneration: UInt32
    let routeID: UUID
    let revision: UInt32
    let distanceAlongGeometryMeters: Double
    let onRoute: Bool
}

@MainActor
class NavigationEngine: NSObject, ObservableObject {
    
    // MARK: - Published Properties
    @Published var currentInstruction: String = ""
    @Published var distanceToManeuver: Int = 0
    @Published var currentIconID: Int = NavigationIconID.straight
    @Published var isNavigating: Bool = false
    @Published var isSimulationMode: Bool = false
    @Published var simulatedPosition: CLLocationCoordinate2D?
    @Published var routeRemainingDistance: CLLocationDistance?
    @Published var routeRemainingTime: TimeInterval?
    @Published var expectedArrivalDate: Date?
    @Published private(set) var elevationRoute: NavigationElevationRouteV1?
    @Published private(set) var elevationProgress: NavigationElevationProgressV1?
    /// Saved-route bicycle detours: nil when the active ride cannot use them.
    @Published private(set) var detourPhase: SavedRouteDetourPhaseV1?
    /// The temporary detour being followed; the saved route stays drawn.
    @Published private(set) var activeDetourRoute: NavigationRouteV1?
    /// Planned stops passed during an accepted far rejoin, by label.
    @Published private(set) var skippedStopLabels: [String] = []
    /// Asks the owner to run the provider chain for one engine request.
    var onDetourRequest: ((SavedRouteDetourRequestV1, String) -> Void)?
    /// Tells the owner a pending request is no longer wanted.
    var onDetourCancel: ((UInt64) -> Void)?
    /// Spoken-directions input. The owner decides whether anything is said.
    var onSpokenDirectionsEvent: ((SpokenDirectionsEventV1) -> Void)?
    
    // MARK: - Private Properties
    private var currentRoute: NavigationRouteV1?
    private var navigationRuntime = NavigationRuntimeV1()
    private var offlineDeleteAfter: Date?
    private var usesOfflineArchive = false
    private var detourEngine: SavedRouteDetourEngineV1?
    private var detourRuntime = NavigationRuntimeV1()
    private var detourRouteSource: String?
    private var lastNavigationSample: NavigationLocationSampleV1?
    private var lastNavigationLocation: CLLocation?
    private var detourNetworkAvailable = true
    /// Two-line Bicino One mode: the RTK1 set frame last accepted by the
    /// write queue (nil when the device has no reference track from us).
    private var sentReferenceTrackFrame: Data?
    private var referenceTrackCache: (key: ReferenceTrackKey, frame: Data?)?

    #if HOST_TESTING
    var offlineSnapshotForTesting: NavigationSnapshotV1? { navigationRuntime.snapshot }
    #endif
    private var currentStepIndex: Int = 0
    private var currentSnapshot: NavigationManeuverSnapshot?
    private var lastManeuverStepIndex: Int?
    private var lastManeuverRemainingDistance: CLLocationDistance?
    private var sendTracker = NavigationSendTracker(distanceThreshold: 10)
    private var initialNavigationLocation: CLLocation?
    private var lastDeviceGpsLocation: (location: CLLocation, convertFromMapKitRoute: Bool)?
    private var latestExternalGpsLocation: CLLocation?
    private var hasAcceptedLiveLocation = false
    private var lastSentGeometrySegmentIndex: Int?
    private var routeCoordinatesCache: [CLLocationCoordinate2D] = []
    private var routeProgressMatcher = RouteProgressMatcher()
    private(set) var routeCoordinateExtractionCount = 0
    private var geometrySendInterval: TimeInterval = 2.0
    private var lastGeometrySendTime: Date = .distantPast
    private let geometryWindowSize: Int = 30
    private var navigationEpoch: UInt32 = 0
    private var courseResolver = NavigationCourseResolver()
    private var rideStartDate: Date?
    @Published private(set) var rideDistanceMeters: CLLocationDistance = 0
    static let minimumRideDistanceIncrementMeters: CLLocationDistance = 5
    private var lastRideLocation: CLLocation?
    private var lastRouteRemainingMeters: CLLocationDistance?
    private var rideTelemetryTimer: Timer?
    // Test and real navigation share one device-pose heartbeat contract. The
    // firmware grace window is sized to bridge one missed 1 Hz heartbeat.
    private let devicePoseHeartbeatInterval: TimeInterval = 1.0
    typealias RetryScheduler = (TimeInterval, @escaping @MainActor () -> Void) -> (() -> Void)
    private let scheduleRetry: RetryScheduler
    private var initialGPSRetryCancellations: [() -> Void] = []
    private let now: () -> Date
    
    // Simulation state
    private var simulationTimer: Timer?
    private var simulationProgress: Double = 0.0 // 0.0 to 1.0 along route
    private var simulationSpeed: Double = 10.0 // meters per second (~36 km/h)
    private var lastSimulationUpdate: Date?
#if DEBUG
    private var singaporeDemoHeading: CLLocationDirection?
    private var singaporeRideSpeed: CLLocationSpeed?
    private var orchardCameraReplay: OrchardCameraReplay?
    private var singaporePrerollEndMeters: Double?
#endif
    
    // BLE Manager reference
    private var bleManager: BLEManager?
    private var cancellables = Set<AnyCancellable>()
    private let liveLocationStartTolerance: CLLocationDistance = 150

    init(now: @escaping () -> Date = Date.init, scheduleRetry: RetryScheduler? = nil) {
        self.now = now
        self.scheduleRetry = scheduleRetry ?? { delay, action in
            let work = DispatchWorkItem { MainActor.assumeIsolated { action() } }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return { work.cancel() }
        }
        super.init()
    }

    deinit {
        initialGPSRetryCancellations.forEach { $0() }
        rideTelemetryTimer?.invalidate()
        simulationTimer?.invalidate()
    }
    
    // MARK: - Public Methods
    
    /// Set the BLE manager for sending data to ESP32
    func setBLEManager(_ manager: BLEManager) {
        if let previousManager = bleManager, previousManager !== manager {
            previousManager.onDeviceGPSOverrideEnded = nil
        }
        self.bleManager = manager
        cancellables.removeAll()
        manager.onDeviceGPSOverrideEnded = { [weak self, weak manager] in
            guard manager?.isNavigationReady == true else { return }
            self?.resendCurrentDeviceGpsPosition()
        }

        manager.$isNavigationReady
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isReady in
                guard isReady, let self else { return }
                // @Published emits from willSet. Defer until the manager's
                // readiness property has committed so guarded GPS/route sends
                // do not re-read the previous false value on reconnect.
                DispatchQueue.main.async { [weak self, weak manager] in
                    guard let self, let manager,
                          manager.isNavigationReady else { return }
                    self.resendCurrentDeviceGpsPosition()
                    guard self.isNavigating else {
                        self.bleManager?.clearRouteGeometry()
                        return
                    }
                    self.resendCurrentRouteGeometry()
                    self.resendCurrentNavigationState()
                    self.resendDeviceReferenceTrack()
                }
            }
            .store(in: &cancellables)

        manager.$supportsRouteReferenceTrack
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak manager] _ in
                // CAP2 arrives after readiness: offer the reference track
                // once the extended bit commits (or forget it if withdrawn).
                DispatchQueue.main.async { [weak self, weak manager] in
                    guard let self, manager?.isNavigationReady == true else { return }
                    self.resendDeviceReferenceTrack()
                }
            }
            .store(in: &cancellables)

        manager.$supportsGPSPositionQualityV1
            .removeDuplicates()
            .dropFirst()
            .filter { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak manager] _ in
                // Capability notifications arrive after authentication
                // readiness. Rebuild the cached location once bit 17 commits
                // so an idle phone does not have to wait for Core Location to
                // produce another fix before ride detection receives quality.
                DispatchQueue.main.async { [weak self, weak manager] in
                    guard let self, let manager,
                          manager.isNavigationReady,
                          manager.supportsGPSPositionQualityV1 else { return }
                    self.resendCurrentDeviceGpsPosition()
                }
            }
            .store(in: &cancellables)
    }

    @discardableResult
    func processExternalLocation(_ location: CLLocation) -> Bool {
        latestExternalGpsLocation = location
        expireOfflineNavigationIfNeeded()
        guard !isSimulationMode else { return false }
        let acceptedRouteLocation: CLLocation?
        if shouldAcceptLiveLocation(location) {
            processLocation(location)
            acceptedRouteLocation = location
        } else {
            acceptedRouteLocation = nil
        }
        if isNavigating {
            updateRideTelemetry(gpsLocation: location, routeLocation: acceptedRouteLocation)
            sendDeviceGpsPosition(location, convertFromMapKitRoute: false)
        } else {
            sendDeviceGpsPosition(location,
                                  convertFromMapKitRoute: false,
                                  includeRideTelemetry: false)
        }
        return acceptedRouteLocation != nil
    }
    
    /// Start navigation with a given route
    func startNavigation(with route: MKRoute, isTestMode: Bool = false, initialLocation: CLLocation? = nil) {
        // A start taken from GPS comes back to the same fix, even where a
        // mainland-China border makes its MapKit coordinate ambiguous.
        let normalizedInitialLocation = initialLocation.map {
            MapKitRouteAdapter.normalizedLocation($0, near: latestExternalGpsLocation)
        }
        let sharedRoute: NavigationRouteV1
        do {
            sharedRoute = try MapKitRouteAdapter.route(
                from: route,
                fallbackSource: normalizedInitialLocation.map {
                    RouteCoordinateV1(
                        latitude: $0.coordinate.latitude,
                        longitude: $0.coordinate.longitude
                    )
                }
            )
        } catch {
            print("Navigation route conversion failed: \(error)")
            return
        }
        do {
            try beginNavigation(
                route: sharedRoute, mode: .online, contentHash: nil,
                deleteAfter: nil, isTestMode: isTestMode,
                normalizedInitialLocation: normalizedInitialLocation
            )
        } catch {
            print("Navigation runtime failed to start: \(error)")
        }
    }

    /// Consume a verified canonical archive directly. No MKDirections, GPX
    /// reparse, provider fetch or MapKit-to-WGS84 conversion occurs here.
    func startOfflineNavigation(
        archive: NavigationRouteArchiveV1,
        initialLocation: CLLocation? = nil
    ) throws {
        try archive.validate(purpose: .offlineNavigation, now: now())
        try beginNavigation(
            route: archive.route, mode: .offline, contentHash: archive.contentHash,
            deleteAfter: archive.deleteAfter, isTestMode: false,
            normalizedInitialLocation: initialLocation
        )
    }

    private func beginNavigation(
        route sharedRoute: NavigationRouteV1,
        mode: NavigationModeV1,
        contentHash: String?,
        deleteAfter: Date?,
        isTestMode: Bool,
        normalizedInitialLocation: CLLocation?
    ) throws {
        let runtimeInitialLocation: CLLocation? = {
            if let normalizedInitialLocation {
                return normalizedInitialLocation
            }
            guard isTestMode, let first = sharedRoute.points.first else {
                return nil
            }
            return CLLocation(latitude: first.latitude, longitude: first.longitude)
        }()
        // Preflight on a copy so failure cannot replace active state, while
        // preserving the monotonic runtime generation across navigation starts.
        var runtime = navigationRuntime
        _ = try runtime.start(
                route: sharedRoute,
                contentHash: contentHash,
                mode: mode,
                initialStepStrategy: mode == .offline ? .nearestUnambiguous : .first,
                initialLocation: runtimeInitialLocation.map(
                    NavigationLocationSampleV1.init(location:)
                )
            )
        if let deadline = deleteAfter, now() >= deadline {
            throw NavigationRouteArchiveError.expired
        }
        stopSimulation()
        stopRideTelemetryTimer()
        navigationRuntime = runtime
        offlineDeleteAfter = deleteAfter
        usesOfflineArchive = mode == .offline
        currentRoute = sharedRoute
        elevationProgress = nil
        elevationRoute = NavigationElevationRouteV1(
            route: sharedRoute,
            contentHash: contentHash,
            navigationGeneration: runtime.generation
        )
        cacheRouteCoordinates(from: sharedRoute)
        currentStepIndex = 0
        currentInstruction = sharedRoute.steps[0].instruction
        currentIconID = sharedRoute.steps[0].maneuver.deviceIconID
        distanceToManeuver = Int(min(sharedRoute.steps[0].distanceMeters.rounded(), Double(Int32.max)))
        isSimulationMode = isTestMode
        isNavigating = true
        cancelInitialGPSRetries()
        navigationEpoch &+= 1
        courseResolver.reset(epoch: navigationEpoch)
        
        currentSnapshot = nil
        lastManeuverStepIndex = nil
        lastManeuverRemainingDistance = nil
        sendTracker.reset()
        initialNavigationLocation = normalizedInitialLocation
        hasAcceptedLiveLocation = normalizedInitialLocation == nil
        lastSentGeometrySegmentIndex = nil
        lastGeometrySendTime = .distantPast
        resetRideTelemetry(startingAt: normalizedInitialLocation)
        updateNavigationSummary(
            route: sharedRoute,
            remainingDistance: sharedRoute.distanceMeters
        )
        
        resetDetourState()
        if mode == .offline, !isTestMode,
           let source = RouteProviderPolicyV1.bicycleDetourRouteSource(sharedRoute.provider) {
            var engine = SavedRouteDetourEngineV1(route: sharedRoute)
            _ = engine.networkChanged(available: detourNetworkAvailable, latestSample: nil, now: now())
            detourEngine = engine
            detourRouteSource = source
            detourPhase = engine.phase
        }

        print("Navigation started with \(sharedRoute.steps.count) steps (Test Mode: \(isTestMode))")
        onSpokenDirectionsEvent?(.started)
        
        if isTestMode {
            startSimulation()
        } else {
            startRideTelemetryTimer()
            if let normalizedInitialLocation {
                if let initialSnapshot = navigationRuntime.snapshot {
                    applyRuntimeSnapshot(
                        initialSnapshot,
                        route: sharedRoute,
                        currentLocation: normalizedInitialLocation
                    )
                }
                guard isNavigating else { return }
                updateRideTelemetry(
                    gpsLocation: normalizedInitialLocation,
                    routeLocation: normalizedInitialLocation
                )
                sendInitialDeviceGpsPosition(
                    normalizedInitialLocation,
                    convertFromMapKitRoute: false
                )
            }
        }
    }

    /// Replace an active route after rerouting without resetting ride telemetry.
    func replaceRoute(
        with route: MKRoute,
        currentLocation: CLLocation
    ) {
        guard isNavigating, !isSimulationMode, !usesOfflineArchive else { return }

        let normalizedCurrentLocation = MapKitRouteAdapter.normalizedLocation(
            currentLocation,
            near: latestExternalGpsLocation
        )
        let sharedRoute: NavigationRouteV1
        do {
            sharedRoute = try MapKitRouteAdapter.route(
                from: route,
                fallbackSource: RouteCoordinateV1(
                    latitude: normalizedCurrentLocation.coordinate.latitude,
                    longitude: normalizedCurrentLocation.coordinate.longitude
                )
            )
        } catch {
            print("Replacement route conversion failed: \(error)")
            return
        }

        guard replaceActiveRoute(sharedRoute, at: normalizedCurrentLocation), isNavigating else { return }
        resendCurrentDeviceGpsPosition()
    }

    private func replaceActiveRoute(_ sharedRoute: NavigationRouteV1, at location: CLLocation) -> Bool {
        let replacementSnapshot: NavigationSnapshotV1
        do {
            replacementSnapshot = try navigationRuntime.replaceRoute(
                sharedRoute,
                mode: .online,
                currentLocation: NavigationLocationSampleV1(
                    location: location
                )
            )
        } catch {
            print("Navigation runtime failed to replace route: \(error)")
            return false
        }
        currentRoute = sharedRoute
        // A reroute is a different geometry: its profile is resolved anew.
        elevationProgress = nil
        elevationRoute = NavigationElevationRouteV1(
            route: sharedRoute,
            contentHash: nil,
            navigationGeneration: navigationRuntime.generation
        )
        cacheRouteCoordinates(from: sharedRoute)
        cancelInitialGPSRetries()
        navigationEpoch &+= 1
        courseResolver.reset(epoch: navigationEpoch)
        currentSnapshot = nil
        lastManeuverStepIndex = nil
        lastManeuverRemainingDistance = nil
        sendTracker.reset()
        initialNavigationLocation = nil
        hasAcceptedLiveLocation = true
        lastSentGeometrySegmentIndex = nil
        lastGeometrySendTime = .distantPast
        onSpokenDirectionsEvent?(.rerouted)
        applyRuntimeSnapshot(
            replacementSnapshot,
            route: sharedRoute,
            currentLocation: location
        )
        print("Navigation route replaced with \(sharedRoute.steps.count) steps")
        return true
    }

    func distanceToCurrentStep(from location: CLLocation) -> CLLocationDistance? {
        guard let route = currentRoute,
              route.steps.indices.contains(currentStepIndex) else { return nil }
        let normalized = MapKitRouteAdapter.normalizedLocation(
            location,
            near: latestExternalGpsLocation
        )
        let step = route.steps[currentStepIndex]
        let stepPoints = Array(
            route.points[step.geometryStartIndex...step.geometryEndIndex]
        )
        let projections = NavigationGeometryV1.projections(
            of: RouteCoordinateV1(
                latitude: normalized.coordinate.latitude,
                longitude: normalized.coordinate.longitude
            ),
            onto: stepPoints,
            cumulativeDistances: NavigationGeometryV1.cumulativeDistances(
                for: stepPoints
            )
        )
        return projections.map(\.crossTrackDistanceMeters).min()
    }
    
    /// Stop navigation
    func stopNavigation() {
        let endsNavigation = isNavigating
        let deviceLocationToRestore: (location: CLLocation, convertFromMapKitRoute: Bool)? = {
            if isSimulationMode, let latestExternalGpsLocation {
                return (latestExternalGpsLocation, false)
            }
            return lastDeviceGpsLocation
        }()
        stopRideTelemetryTimer()
        bleManager?.clearRouteGeometry()
        isNavigating = false
        resetDetourState()
        navigationRuntime.stop()
        offlineDeleteAfter = nil
        usesOfflineArchive = false
        cancelInitialGPSRetries()
        navigationEpoch &+= 1
        courseResolver.reset(epoch: navigationEpoch)
        currentRoute = nil
        elevationRoute = nil
        elevationProgress = nil
        routeCoordinatesCache.removeAll(keepingCapacity: false)
        routeProgressMatcher.reset()
        currentStepIndex = 0
        currentSnapshot = nil
        lastManeuverStepIndex = nil
        lastManeuverRemainingDistance = nil
        sendTracker.reset()
        initialNavigationLocation = nil
        lastDeviceGpsLocation = nil
        hasAcceptedLiveLocation = false
        lastSentGeometrySegmentIndex = nil
        lastGeometrySendTime = .distantPast
        routeRemainingDistance = nil
        routeRemainingTime = nil
        expectedArrivalDate = nil
        resetRideTelemetry(startingAt: nil)
        stopSimulation()
        if let deviceLocationToRestore {
            sendDeviceGpsPosition(deviceLocationToRestore.location,
                                  convertFromMapKitRoute: deviceLocationToRestore.convertFromMapKitRoute,
                                  includeRideTelemetry: false)
        }
        if endsNavigation { onSpokenDirectionsEvent?(.stopped) }
        print("Navigation stopped")
    }
    
    // MARK: - Simulation Methods
    
    private func startSimulation() {
        print("Starting simulated navigation")
        simulationProgress = 0.0
        lastSimulationUpdate = Date()
        
        simulationTimer?.invalidate()
        simulationTimer = Timer.scheduledOnMainActor(
            withTimeInterval: devicePoseHeartbeatInterval,
            repeats: true
        ) { [weak self] _ in
            self?.updateSimulation()
        }
        // Add timer to RunLoop to ensure it fires in common run loop modes (including background)
        RunLoop.current.add(simulationTimer!, forMode: .common)
    }
    
    internal func stopSimulation() {
#if DEBUG
        singaporeDemoHeading = nil
        singaporeRideSpeed = nil
        orchardCameraReplay = nil
        singaporePrerollEndMeters = nil
#endif
        simulationTimer?.invalidate()
        simulationTimer = nil
        isSimulationMode = false
        simulatedPosition = nil
    }

    #if HOST_TESTING
#if HOST_TESTING
    struct DeviceCourseResolutionForTesting {
        let segmentIndex: Int?
        let fraction: Double?
        let routeBearing: Double?
        let measuredCourse: Double
        let heading: Double?
        let cacheCount: Int
    }
    private(set) var lastDeviceCourseForTesting: DeviceCourseResolutionForTesting?
#endif

    func updateSimulationForTesting(timeInterval: TimeInterval) {
        guard isSimulationMode else { return }
        lastSimulationUpdate = Date().addingTimeInterval(-timeInterval)
        updateSimulation()
    }
    #endif
    
    private func updateSimulation() {
        guard let route = currentRoute, let lastUpdate = lastSimulationUpdate else { return }
#if DEBUG
        if let replay = orchardCameraReplay {
            updateOrchardCameraReplay(replay)
            return
        }
#endif
        
        let now = Date()
        let timeDelta = now.timeIntervalSince(lastUpdate)
        lastSimulationUpdate = now
        
        // Calculate distance covered in this time step
#if DEBUG
        let speed = singaporeRideSpeed ?? (singaporeDemoHeading == nil ? simulationSpeed : 0)
        let distanceCovered = speed * timeDelta
        let measuredCourse = singaporeDemoHeading ?? -1
#else
        let speed = simulationSpeed
        let distanceCovered = speed * timeDelta
        let measuredCourse: CLLocationDirection = -1
#endif
        let totalDistance = route.distanceMeters
        
        // Update progress
        let progressDelta = distanceCovered / totalDistance
        simulationProgress += progressDelta
#if DEBUG
        if let end = singaporePrerollEndMeters, simulationProgress * totalDistance >= end {
            simulationProgress = end / totalDistance
            singaporeRideSpeed = 0
            singaporePrerollEndMeters = nil
        }
#endif

        if simulationProgress >= 1.0 {
            simulationProgress = 1.0
            print("Simulation complete")
            onSpokenDirectionsEvent?(.arrived(instruction: navigationRuntime.snapshot?.instruction))
            stopNavigation()
            return
        }
        
        // Calculate position
        if let position = interpolatePositionAlongRoute(progress: simulationProgress) {
            // The shared runtime and device transport stay in WGS-84. Expose
            // only the MapKit presentation coordinate through the UI-facing
            // simulatedPosition property, matching live/test navigation.
            simulatedPosition = CoordinateConverter.wgs84ToGCJ02(
                coordinate: position
            )

            let location = CLLocation(
                coordinate: position,
                altitude: 0,
                horizontalAccuracy: 5,
                verticalAccuracy: -1,
                course: measuredCourse,
                speed: speed,
                timestamp: now
            )

            // Also process location for navigation instructions
            processLocation(location)
            guard isNavigating, isSimulationMode else { return }
            updateRideTelemetry(gpsLocation: location, routeLocation: location)
            sendDeviceGpsPosition(location, convertFromMapKitRoute: false)
        }
    }
    
#if DEBUG
    func startLocalMapDesignReplay(_ route: NavigationRouteV1) throws {
        try beginNavigation(route: route, mode: .online, contentHash: nil,
                            deleteAfter: nil, isTestMode: true,
                            normalizedInitialLocation: nil)
    }

    func startTimedRoadReplay(_ route: NavigationRouteV1) throws {
        try startLocalMapDesignReplay(route)
        simulationTimer?.invalidate()
        simulationTimer = nil
    }

    func applyTimedRoadReplayFix(_ location: CLLocation, replacement: NavigationRouteV1?) -> Bool {
        guard isNavigating, isSimulationMode else { return false }
        simulatedPosition = CoordinateConverter.wgs84ToGCJ02(coordinate: location.coordinate)
        if let replacement {
            guard replaceActiveRoute(replacement, at: location) else { return false }
        } else {
            processLocation(location)
        }
        guard isNavigating, isSimulationMode else { return false }
        updateRideTelemetry(gpsLocation: location, routeLocation: location)
        sendDeviceGpsPosition(location, convertFromMapKitRoute: false)
        return true
    }

    func holdForwardOrchardDemoPose(atDistanceMeters distance: Double? = nil)
        -> (offset: Int, heading: Int, coordinate: CLLocationCoordinate2D)? {
        guard isSimulationMode, let route = currentRoute, route.distanceMeters > 65 else { return nil }
        func bearing(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
            let east = (b.longitude - a.longitude) * cos(a.latitude * .pi / 180)
            return (atan2(east, b.latitude - a.latitude) * 180 / .pi + 360)
                .truncatingRemainder(dividingBy: 360)
        }
        func difference(_ a: Double, _ b: Double) -> Double {
            min(abs(a-b), 360-abs(a-b))
        }
        if let distance {
            guard (0...(route.distanceMeters - 50)).contains(distance),
                  let coordinate = interpolatePositionAlongRoute(progress: distance / route.distanceMeters),
                  let ahead = interpolatePositionAlongRoute(progress: (distance + 18) / route.distanceMeters),
                  (103.8245...103.8337).contains(coordinate.longitude),
                  (1.3005...1.3104).contains(coordinate.latitude) else { return nil }
            let heading = bearing(coordinate, ahead)
            if orchardCameraReplay != nil {
                orchardCameraReplay = nil
                singaporeRideSpeed = nil
                lastSimulationUpdate = Date()
            }
            singaporeDemoHeading = heading
            simulationProgress = distance / route.distanceMeters
            updateSimulation()
            return (Int(distance.rounded()), Int(heading.rounded()) % 360, coordinate)
        }
        guard route.distanceMeters > 1300 else { return nil }
        let orchard = CLLocation(latitude: 1.30484, longitude: 103.83093)
        var best: (score: Double, offset: Double, heading: Double)?
        let offsets = stride(from: 80.0, through: min(1200, route.distanceMeters - 100), by: 10.0)
        for offset in offsets {
            let points = [0.0, 24.0, 50.0, 92.0].compactMap { ahead in
                interpolatePositionAlongRoute(progress: (offset + ahead) / route.distanceMeters)
            }
            guard points.count == 4 else { continue }
            let start = points[0]
            guard (103.8245...103.8337).contains(start.longitude),
                  (1.3005...1.3104).contains(start.latitude) else { continue }
            let target = bearing(start, points[3])
            let changes = [bearing(start, points[1]), bearing(points[1], points[2]), bearing(points[2], points[3])]
                .map { difference($0, target) }
            guard let worst = changes.max(), worst <= 18 else { continue }
            let centerDistance = CLLocation(latitude: start.latitude, longitude: start.longitude)
                .distance(from: orchard)
            let score = centerDistance + 6 * worst
            if best == nil || score < best!.score {
                best = (score, offset, target)
            }
        }
        guard let best else { return nil }
        singaporeDemoHeading = best.heading
        simulationProgress = best.offset / route.distanceMeters
        updateSimulation()
        guard let coordinate = interpolatePositionAlongRoute(progress: simulationProgress) else { return nil }
        return (Int(best.offset.rounded()), Int(best.heading.rounded()) % 360, coordinate)
    }
    func prepareForwardOrchardResume(to end: Double) -> Bool {
        guard holdForwardOrchardDemoPose(atDistanceMeters: 80) != nil, end > 80 else { return false }
        singaporeDemoHeading = nil
        singaporeRideSpeed = 3.8
        singaporePrerollEndMeters = end
        lastSimulationUpdate = Date()
        return true
    }

    var isForwardOrchardResumeReady: Bool { singaporePrerollEndMeters == nil && singaporeRideSpeed == 0 }

    func startForwardOrchardDemoRide(speed: CLLocationSpeed = 0.89) {
        guard isSimulationMode, singaporeDemoHeading != nil || isForwardOrchardResumeReady else { return }
        singaporeRideSpeed = speed
        singaporeDemoHeading = nil
        lastSimulationUpdate = Date()
    }

    func startOrchardCameraBenchmark(
        _ trial: OrchardCameraTrial, replacement: NavigationRouteV1? = nil,
        onReroute: ((Double) -> Void)? = nil
    ) -> OrchardCameraFixture? {
        guard isSimulationMode, singaporeDemoHeading != nil, let route = currentRoute,
              routeCoordinatesCache.count >= 3 else { return nil }
        let first = routeCoordinatesCache[0]
        let initialCorner = routeCoordinatesCache[1]
        let entryHeading = Self.orchardBearing(first, initialCorner)
        let originalCornerMeters = NavigationGeometryV1.cumulativeDistances(for: route.points)[1]
        var corner = initialCorner
        var cornerMeters = originalCornerMeters
        var exitHeading = Self.orchardBearing(initialCorner, routeCoordinatesCache[2])
        var originalExitHeading: Double?
        if trial == .sharp {
            guard routeCoordinatesCache.count > 4 else { return nil }
            corner = routeCoordinatesCache[2]
            cornerMeters = NavigationGeometryV1.cumulativeDistances(for: route.points)[2]
            exitHeading = Self.orchardBearing(routeCoordinatesCache[3], routeCoordinatesCache[4])
        } else if trial == .reroute {
            guard let replacement, replacement.points.count > 3 else { return nil }
            originalExitHeading = exitHeading
            let newCorner = replacement.points[2]
            let newExit = replacement.points[3]
            corner = CLLocationCoordinate2D(latitude: newCorner.latitude, longitude: newCorner.longitude)
            cornerMeters = NavigationGeometryV1.cumulativeDistances(for: replacement.points)[2]
            exitHeading = Self.orchardBearing(corner,
                CLLocationCoordinate2D(latitude: newExit.latitude, longitude: newExit.longitude))
        }
        let turnDegrees = abs((exitHeading - entryHeading + 540)
            .truncatingRemainder(dividingBy: 360) - 180)
        let startMeters = simulationProgress * route.distanceMeters
        guard (45.0...135.0).contains(turnDegrees), cornerMeters - startMeters >= 25 else { return nil }
        let fixture = OrchardCameraFixture(
            trial: trial, startMeters: startMeters, cornerMeters: cornerMeters,
            entryHeading: entryHeading, exitHeading: exitHeading, originalExitHeading: originalExitHeading)
        let replay = OrchardCameraReplay(
            fixture: fixture, corner: corner, startedAt: ProcessInfo.processInfo.systemUptime,
            replacement: replacement, rerouteAtMeters: replacement == nil ? nil : originalCornerMeters - 4,
            onReroute: onReroute)
        orchardCameraReplay = replay
        updateOrchardCameraReplay(replay)
        return fixture
    }

    private static func orchardBearing(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let east = (b.longitude - a.longitude) * cos(a.latitude * .pi / 180)
        return (atan2(east, b.latitude - a.latitude) * 180 / .pi + 360)
            .truncatingRemainder(dividingBy: 360)
    }

    private func updateOrchardCameraReplay(_ replay: OrchardCameraReplay) {
        guard let route = currentRoute else { return }
        let fixture = replay.fixture
        let elapsed = ProcessInfo.processInfo.systemUptime - replay.startedAt
        let motion = fixture.motion(elapsed)
        let missedTurn = fixture.trial == .missed && motion.metres > fixture.cornerMeters
        let wrongExit = fixture.trial == .noisyWrongExit && motion.metres > fixture.cornerMeters
        let pendingReplacement = replay.replacement.flatMap { replacement in
            route.id != replacement.id && motion.metres >= (replay.rerouteAtMeters ?? .infinity)
                ? replacement : nil
        }
        let drivePoints = pendingReplacement?.points.map {
            CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
        } ?? routeCoordinatesCache
        let position: CLLocationCoordinate2D
        let heading: Double
        if missedTurn || wrongExit {
            let branchHeading = wrongExit ? fixture.wrongExitHeading : fixture.entryHeading
            let radians = branchHeading * .pi / 180
            let distance = motion.metres - fixture.cornerMeters
            let noiseIndex = Int(max(0, elapsed - fixture.cornerTime))
            let lateralNoise = wrongExit && noiseIndex < OrchardCameraFixture.wrongExitCrossTrackNoise.count
                ? OrchardCameraFixture.wrongExitCrossTrackNoise[noiseIndex] : 0
            let headingNoise = wrongExit && noiseIndex < OrchardCameraFixture.wrongExitHeadingNoise.count
                ? OrchardCameraFixture.wrongExitHeadingNoise[noiseIndex] : 0
            let north = distance * cos(radians) - lateralNoise * sin(radians)
            let east = distance * sin(radians) + lateralNoise * cos(radians)
            position = CLLocationCoordinate2D(
                latitude: replay.corner.latitude + north / 111_195,
                longitude: replay.corner.longitude + east / (111_195 * cos(replay.corner.latitude * .pi / 180)))
            heading = (branchHeading + headingNoise + 360).truncatingRemainder(dividingBy: 360)
        } else {
            guard let current = interpolatePositionAlongRoute(distance: motion.metres, points: drivePoints),
                  let ahead = interpolatePositionAlongRoute(distance: motion.metres + 1, points: drivePoints) else { return }
            position = current
            // Hold the incoming bearing when the rider will miss the turn,
            // even if the one-metre lookahead extends around the junction.
            heading = fixture.trial == .missed ? fixture.entryHeading : Self.orchardBearing(current, ahead)
        }
        simulatedPosition = CoordinateConverter.wgs84ToGCJ02(coordinate: position)
        let location = CLLocation(
            coordinate: position, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: -1,
            course: heading, speed: motion.speed, timestamp: Date())
        if let replacement = pendingReplacement {
            guard replaceActiveRoute(replacement, at: location) else { return }
            replay.onReroute?(elapsed)
        } else if !missedTurn && !wrongExit {
            processLocation(location)
        }
        sendDeviceGpsPosition(location, convertFromMapKitRoute: false)
    }
#endif

    private func interpolatePositionAlongRoute(progress: Double) -> CLLocationCoordinate2D? {
        guard let route = currentRoute else { return nil }
        return interpolatePositionAlongRoute(distance: progress * route.distanceMeters, points: routeCoordinatesCache)
    }

    private func interpolatePositionAlongRoute(
        distance: Double, points: [CLLocationCoordinate2D]
    ) -> CLLocationCoordinate2D? {
        // Route coordinates are immutable for a navigation epoch and already
        // cached for live GPS matching and MAPR transmission. Reuse the same
        // geometry for simulation so test navigation cannot introduce a
        // separate extraction/coordinate path.
        let pointCount = points.count
        guard pointCount > 1 else { return nil }

        let targetDistance = distance
        var currentDist = 0.0
        
        for i in 0..<(pointCount - 1) {
            let p1 = CLLocation(
                latitude: points[i].latitude,
                longitude: points[i].longitude
            )
            let p2 = CLLocation(
                latitude: points[i + 1].latitude,
                longitude: points[i + 1].longitude
            )
            let dist = p1.distance(from: p2)
            
            if currentDist + dist >= targetDistance {
                // We are in this segment
                let remaining = targetDistance - currentDist
                let ratio = remaining / dist
                
                let lat = points[i].latitude +
                    (points[i + 1].latitude - points[i].latitude) * ratio
                let lon = points[i].longitude +
                    (points[i + 1].longitude - points[i].longitude) * ratio
                
                return CLLocationCoordinate2D(latitude: lat, longitude: lon)
            }
            
            currentDist += dist
        }
        
        guard let last = points.last else { return nil }
        return CLLocationCoordinate2D(
            latitude: last.latitude,
            longitude: last.longitude
        )
    }

    /// Send test navigation data for BLE testing
    func sendTestNavigationData() {
        guard let bleManager = bleManager, bleManager.isConnected else {
            print("BLE not connected, cannot send test data")
            return
        }

        // Test data packets with different navigation scenarios
        let testPackets = [
            "\(NavigationIconID.left)|150|Turn Left onto Main St",
            "\(NavigationIconID.right)|300|Slight Right onto Oak Ave",
            "\(NavigationIconID.straight)|75|Continue straight for 75m",
            "\(NavigationIconID.uTurn)|0|Make U-turn",
            "\(NavigationIconID.straight)|25|Arrive at destination"
        ]

        // Send each test packet with a delay
        for (index, packet) in testPackets.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * 2.0) {
                print("Sending test data: \(packet)")
                self.bleManager?.sendNavigationData(packet)
            }
        }

        print("Started sending test navigation data sequence")
    }
    
    // MARK: - Private Methods
    
    /// Process location update and extract navigation data
    private func processLocation(_ location: CLLocation) {
        guard let route = currentRoute, isNavigating else { return }
        if detourEngine != nil {
            processSavedRouteDetourLocation(location, route: route)
            return
        }
        let runtimeSnapshot: NavigationSnapshotV1
        do {
            runtimeSnapshot = try navigationRuntime.process(
                NavigationLocationSampleV1(location: location)
            )
        } catch {
            print("Navigation location rejected: \(error)")
            return
        }

        applyRuntimeSnapshot(runtimeSnapshot, route: route, currentLocation: location)
    }

    private func applyRuntimeSnapshot(
        _ runtimeSnapshot: NavigationSnapshotV1,
        route: NavigationRouteV1,
        currentLocation: CLLocation
    ) {
        let isNearOfflineFinish = runtimeSnapshot.mode != .offline ||
            NavigationGeometryV1.distance(
                from: RouteCoordinateV1(latitude: currentLocation.coordinate.latitude,
                                        longitude: currentLocation.coordinate.longitude),
                to: route.destination.coordinate
            ) < 35
        if runtimeSnapshot.maneuver == .arrive,
           runtimeSnapshot.distanceToManeuverMeters < 20,
           isNearOfflineFinish {
            print("Navigation complete!")
            onSpokenDirectionsEvent?(.arrived(instruction: runtimeSnapshot.instruction))
            stopNavigation()
            return
        }
        if let along = runtimeSnapshot.distanceAlongGeometryMeters {
            let progress = NavigationElevationProgressV1(
                navigationGeneration: runtimeSnapshot.navigationGeneration,
                routeID: runtimeSnapshot.routeID,
                revision: runtimeSnapshot.revision,
                distanceAlongGeometryMeters: along,
                onRoute: runtimeSnapshot.offRouteDistanceMeters == nil
            )
            if progress != elevationProgress { elevationProgress = progress }
        }
        if runtimeSnapshot.currentStepIndex != currentStepIndex {
            currentStepIndex = runtimeSnapshot.currentStepIndex
            print("Advanced to step \(currentStepIndex)")
        }
        let instruction = runtimeSnapshot.mode == .offline && runtimeSnapshot.offRouteDistanceMeters != nil
            ? "Off route — return to saved route"
            : displayInstruction(runtimeSnapshot.instruction)
        let maneuverSnapshot = NavigationManeuverSnapshot(
            iconID: runtimeSnapshot.maneuver.deviceIconID,
            distance: Int(runtimeSnapshot.distanceToManeuverMeters),
            instruction: instruction
        )
        currentSnapshot = maneuverSnapshot
        lastManeuverStepIndex = currentStepIndex
        lastManeuverRemainingDistance = runtimeSnapshot.distanceToManeuverMeters
        
        // Update published properties
        currentInstruction = maneuverSnapshot.instruction
        distanceToManeuver = maneuverSnapshot.distance
        currentIconID = maneuverSnapshot.iconID
        lastRouteRemainingMeters = runtimeSnapshot.routeRemainingDistanceMeters
        updateNavigationSummary(
            route: route,
            remainingDistance: runtimeSnapshot.routeRemainingDistanceMeters
        )
        
        // Determine if we should send update to ESP32
        if sendTracker.shouldSend(maneuverSnapshot) {
            sendNavigationDataToESP32(maneuverSnapshot)
        }

        sendRouteGeometryIfNeeded(currentLocation: currentLocation)
        reportSpokenDirectionsProgress(runtimeSnapshot, location: currentLocation)
    }

    /// Full provider text, not the shortened device instruction.
    private func reportSpokenDirectionsProgress(
        _ snapshot: NavigationSnapshotV1,
        location: CLLocation
    ) {
        guard let onSpokenDirectionsEvent else { return }
        onSpokenDirectionsEvent(.progress(SpokenDirectionsProgressV1(
            routeID: snapshot.routeID,
            navigationGeneration: snapshot.navigationGeneration,
            stepIndex: snapshot.currentStepIndex,
            instruction: snapshot.instruction,
            maneuver: snapshot.maneuver,
            distanceToManeuverMeters: snapshot.distanceToManeuverMeters,
            speedMetersPerSecond: location.speed,
            isOffRoute: snapshot.offRouteDistanceMeters != nil,
            announcesOffRoute: snapshot.mode == .offline
        )))
    }

    // MARK: - Saved-route detours

    /// One fix on a saved-route ride that may use temporary bicycle detours.
    /// The saved route's runtime is held (not fed) while the rider is off it.
    private func processSavedRouteDetourLocation(_ location: CLLocation, route: NavigationRouteV1) {
        guard var engine = detourEngine else { return }
        let sample = NavigationLocationSampleV1(location: location)
        guard sample.coordinate.isValid else { return }
        lastNavigationSample = sample
        lastNavigationLocation = location
        let saved = engine.isHoldingSavedRoute ? nil : try? navigationRuntime.process(sample)
        let detour = engine.phase == .following ? try? detourRuntime.process(sample) : nil
        let effects = engine.observe(sample, savedRouteSnapshot: saved, detourSnapshot: detour, now: now())
        detourEngine = engine
        let resumed = handleDetourEffects(effects, sample: sample)
        applyDetourGuidance(route: route, location: location, savedSnapshot: resumed ?? saved)
    }

    /// The owner's answer to a detour request.
    func completeDetourRequest(id: UInt64, outcome: BicycleDetourOutcomeV1) {
        guard isNavigating, var engine = detourEngine, let sample = lastNavigationSample,
              let location = lastNavigationLocation, let route = currentRoute else { return }
        let effects = engine.complete(requestID: id, outcome: outcome, latestSample: sample, now: now())
        detourEngine = engine
        let resumed = handleDetourEffects(effects, sample: sample)
        applyDetourGuidance(route: route, location: location, savedSnapshot: resumed)
    }

    /// Network path changes; coming back online while off route asks at once.
    func detourNetworkChanged(available: Bool) {
        detourNetworkAvailable = available
        guard var engine = detourEngine else { return }
        let effects = engine.networkChanged(available: available, latestSample: lastNavigationSample, now: now())
        detourEngine = engine
        if let sample = lastNavigationSample { _ = handleDetourEffects(effects, sample: sample) }
        detourPhase = engine.phase
    }

    private func handleDetourEffects(
        _ effects: [SavedRouteDetourEffectV1],
        sample: NavigationLocationSampleV1
    ) -> NavigationSnapshotV1? {
        var resumed: NavigationSnapshotV1?
        for effect in effects {
#if DEBUG
            switch effect {
            case .requestDetour(let request):
                print("DETOUR_EVIDENCE request id=\(request.id) target=\(request.target.kind) alongM=\(Int(request.target.distanceAlongMeters)) windowUpperM=\(Int(request.target.windowUpperMeters))")
            case .startDetour(let route):
                print("DETOUR_EVIDENCE startDetour provider=\(route.provider.providerID) steps=\(route.steps.count) distanceM=\(Int(route.distanceMeters)) last=\(route.steps.last?.instruction ?? "")")
            case .resumeSavedRoute(let rejoin):
                print("DETOUR_EVIDENCE rejoin alongM=\(Int(rejoin.distanceAlongMeters)) beyondWindow=\(rejoin.isBeyondWindow)")
            case .endDetour:
                print("DETOUR_EVIDENCE endDetour")
            case .cancelRequest(let id):
                print("DETOUR_EVIDENCE cancel id=\(id)")
            }
#endif
            switch effect {
            case .requestDetour(let request):
                if let source = detourRouteSource { onDetourRequest?(request, source) }
            case .cancelRequest(let id):
                onDetourCancel?(id)
            case .startDetour(let route):
                guard (try? detourRuntime.start(
                    route: route, mode: .online, initialStepStrategy: .first, initialLocation: sample
                )) != nil else {
                    // Never hold the saved route without detour guidance.
                    detourEngine?.detourStartFailed(now: now())
                    continue
                }
                activeDetourRoute = route
                switchDeviceGeometry(to: route)
                onSpokenDirectionsEvent?(.rerouted)
            case .endDetour:
                detourRuntime.stop()
                activeDetourRoute = nil
                if let currentRoute { switchDeviceGeometry(to: currentRoute) }
            case .resumeSavedRoute(let rejoin):
                resumed = try? navigationRuntime.resume(
                    atDistanceAlongGeometry: rejoin.distanceAlongMeters, currentLocation: sample
                )
                if resumed != nil { onSpokenDirectionsEvent?(.rejoinedRoute) }
#if DEBUG
                if let resumed {
                    print("DETOUR_EVIDENCE resumed generation=\(resumed.navigationGeneration) step=\(resumed.currentStepIndex) offRoute=\(resumed.offRouteDistanceMeters != nil) instruction=\(resumed.instruction)")
                }
#endif
                if let geometry = detourEngine?.geometry {
                    skippedStopLabels = rejoin.skippedStopDistances.compactMap { geometry.stopLabel(at: $0) }
                }
            }
        }
        detourPhase = detourEngine?.phase
        syncDeviceReferenceTrack()
        return resumed
    }

    /// RTK1 inputs: the saved route from the last confirmed progress to past
    /// the rejoin point, sized for this session's write limit.
    private struct ReferenceTrackKey: Equatable {
        let confirmedProgressMeters: Double
        let rejoinAlongMeters: Double
        let maximumPoints: Int
    }

    /// Two-line mode: while a detour is guided, a device with CAP2 extended
    /// bit 7 also draws the saved route under the detour window. Other
    /// devices keep the compatible single line.
    private func syncDeviceReferenceTrack() {
        guard let bleManager else { return }
        guard let engine = detourEngine, engine.phase == .following,
              let target = engine.detourTarget else {
            // A session that cannot take RTK1 now has already dropped the
            // track (firmware clears it with the session); otherwise retry
            // the clear on the next fix until the queue accepts it.
            if sentReferenceTrackFrame != nil,
               bleManager.routeReferenceTrackMaximumWriteLength == nil ||
                bleManager.sendRouteReferenceTrack(RouteReferenceTrackV1.clearFrame()) {
                sentReferenceTrackFrame = nil
            }
            return
        }
        guard let writeLength = bleManager.routeReferenceTrackMaximumWriteLength,
              let maximumPoints = RouteReferenceTrackV1.maximumPoints(forWriteLength: writeLength)
        else { return }
        let key = ReferenceTrackKey(
            confirmedProgressMeters: engine.confirmedProgressMeters,
            rejoinAlongMeters: target.distanceAlongMeters,
            maximumPoints: maximumPoints
        )
        if referenceTrackCache?.key != key {
            referenceTrackCache = (key, RouteReferenceTrackV1.frame(
                geometry: engine.geometry,
                confirmedProgressMeters: key.confirmedProgressMeters,
                rejoinAlongMeters: key.rejoinAlongMeters,
                maximumPoints: key.maximumPoints
            ))
        }
        guard let frame = referenceTrackCache?.frame, frame != sentReferenceTrackFrame else { return }
        if bleManager.sendRouteReferenceTrack(frame) {
            sentReferenceTrackFrame = frame
#if DEBUG
            print("DETOUR_EVIDENCE referenceTrack bytes=\(frame.count) rejoinAlongM=\(Int(key.rejoinAlongMeters))")
#endif
        }
    }

    /// The device dropped its reference track with the previous session.
    private func resendDeviceReferenceTrack() {
        sentReferenceTrackFrame = nil
        syncDeviceReferenceTrack()
    }

    /// The device route window follows the line being guided: the detour
    /// while detouring (all firmware), the saved route otherwise.
    private func switchDeviceGeometry(to route: NavigationRouteV1) {
        cacheRouteCoordinates(from: route)
        lastSentGeometrySegmentIndex = nil
        lastGeometrySendTime = .distantPast
        sendTracker.reset()
    }

    private func applyDetourGuidance(
        route: NavigationRouteV1,
        location: CLLocation,
        savedSnapshot: NavigationSnapshotV1?
    ) {
        if detourEngine?.phase == .following, let detour = detourRuntime.snapshot {
            applyDetourSnapshot(detour, savedRoute: route, currentLocation: location)
        } else if let snapshot = savedSnapshot ?? navigationRuntime.snapshot {
            applyRuntimeSnapshot(snapshot, route: route, currentLocation: location)
        }
    }

    private func applyDetourSnapshot(
        _ detour: NavigationSnapshotV1,
        savedRoute: NavigationRouteV1,
        currentLocation: CLLocation
    ) {
        let maneuverSnapshot = NavigationManeuverSnapshot(
            iconID: detour.maneuver.deviceIconID,
            distance: Int(detour.distanceToManeuverMeters),
            instruction: displayInstruction(detour.instruction)
        )
        currentSnapshot = maneuverSnapshot
        currentInstruction = maneuverSnapshot.instruction
        distanceToManeuver = maneuverSnapshot.distance
        currentIconID = maneuverSnapshot.iconID
        // Remaining = rest of the detour + saved route beyond the rejoin point.
        let geometryTotal = detourEngine?.geometry.totalMeters ?? savedRoute.distanceMeters
        let scale = geometryTotal > 0 ? savedRoute.distanceMeters / geometryTotal : 1
        let rejoinAlong = (detourEngine?.detourTarget?.distanceAlongMeters ?? 0) * scale
        let remaining = detour.routeRemainingDistanceMeters + max(savedRoute.distanceMeters - rejoinAlong, 0)
        lastRouteRemainingMeters = remaining
        updateNavigationSummary(route: savedRoute, remainingDistance: remaining)
        if let held = navigationRuntime.snapshot, let along = held.distanceAlongGeometryMeters {
            let progress = NavigationElevationProgressV1(
                navigationGeneration: held.navigationGeneration,
                routeID: held.routeID,
                revision: held.revision,
                distanceAlongGeometryMeters: along,
                onRoute: false
            )
            if progress != elevationProgress { elevationProgress = progress }
        }
        if sendTracker.shouldSend(maneuverSnapshot) {
            sendNavigationDataToESP32(maneuverSnapshot)
        }
        sendRouteGeometryIfNeeded(currentLocation: currentLocation)
        reportSpokenDirectionsProgress(detour, location: currentLocation)
    }

    private func resetDetourState() {
        if let request = detourEngine?.request { onDetourCancel?(request.id) }
        detourEngine = nil
        syncDeviceReferenceTrack()
        referenceTrackCache = nil
        detourRuntime.stop()
        detourRouteSource = nil
        activeDetourRoute = nil
        detourPhase = nil
        skippedStopLabels = []
        lastNavigationSample = nil
        lastNavigationLocation = nil
    }

    private func displayInstruction(_ instruction: String) -> String {
        let cleaned = instruction
            .replacingOccurrences(of: "Continue on ", with: "")
            .replacingOccurrences(of: "Turn on ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "Continue" }
        return cleaned.count > 30 ? String(cleaned.prefix(30)) + "..." : cleaned
    }

    private func shouldAcceptLiveLocation(_ location: CLLocation) -> Bool {
        guard !hasAcceptedLiveLocation, let initialNavigationLocation else {
            return true
        }

        guard location.distance(from: initialNavigationLocation) <= liveLocationStartTolerance else {
            print("Ignoring live location until device is near route start")
            return false
        }

        hasAcceptedLiveLocation = true
        return true
    }

    private func resendCurrentNavigationState() {
        guard isNavigating, let currentSnapshot else { return }

        sendTracker.resetForReadinessRetry()
        sendNavigationDataToESP32(currentSnapshot)
    }

    private func resendCurrentRouteGeometry() {
        guard isNavigating, let route = currentRoute, !route.points.isEmpty else { return }

        lastSentGeometrySegmentIndex = nil
        lastGeometrySendTime = .distantPast
        sendRouteGeometryIfNeeded(currentLocation: routeGeometryResendLocation(for: route))
    }

    private func routeGeometryResendLocation(for route: NavigationRouteV1) -> CLLocation {
        if let lastDeviceGpsLocation {
            if lastDeviceGpsLocation.convertFromMapKitRoute {
                return MapKitRouteAdapter.normalizedLocation(
                    lastDeviceGpsLocation.location,
                    near: latestExternalGpsLocation
                )
            }
            return lastDeviceGpsLocation.location
        }

        let startCoordinate = route.points[0]
        return CLLocation(
            latitude: startCoordinate.latitude,
            longitude: startCoordinate.longitude
        )
    }

    private func resendCurrentDeviceGpsPosition() {
        guard let lastDeviceGpsLocation else { return }

        publishDeviceGpsPosition(lastDeviceGpsLocation.location,
                              convertFromMapKitRoute: lastDeviceGpsLocation.convertFromMapKitRoute,
                              includeRideTelemetry: isNavigating)
    }

    private func startRideTelemetryTimer() {
        stopRideTelemetryTimer()
        let timer = Timer(timeInterval: devicePoseHeartbeatInterval,
                          repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshRideTelemetry()
            }
        }
        rideTelemetryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopRideTelemetryTimer() {
        rideTelemetryTimer?.invalidate()
        rideTelemetryTimer = nil
    }

    private func expireOfflineNavigationIfNeeded() {
        if let deadline = offlineDeleteAfter, now() >= deadline {
            stopNavigation()
        }
    }

    private func refreshRideTelemetry() {
        expireOfflineNavigationIfNeeded()
        guard isNavigating,
              !isSimulationMode,
              let lastDeviceGpsLocation else { return }
        publishDeviceGpsPosition(
            lastDeviceGpsLocation.location,
            convertFromMapKitRoute: lastDeviceGpsLocation.convertFromMapKitRoute
        )
    }

    #if HOST_TESTING
    func refreshRideTelemetryForTesting() {
        refreshRideTelemetry()
    }
    #endif

    private func resetRideTelemetry(startingAt location: CLLocation?) {
        rideStartDate = location == nil ? nil : now()
        rideDistanceMeters = 0
        lastRideLocation = location
        lastRouteRemainingMeters = nil
    }

    private func updateRideTelemetry(gpsLocation: CLLocation, routeLocation: CLLocation?) {
        if rideStartDate == nil {
            rideStartDate = now()
        }

        // Count from the last counted point, like the former 5 m Core Location
        // filter. The stream now reports every stationary fix for its stall
        // watchdog; jitter around a stop must not become ride distance.
        if let lastRideLocation {
            let distanceIncrement = gpsLocation.distance(from: lastRideLocation)
            if distanceIncrement >= Self.minimumRideDistanceIncrementMeters {
                if distanceIncrement < 100 {
                    rideDistanceMeters += distanceIncrement
                }
                self.lastRideLocation = gpsLocation
            }
        } else {
            lastRideLocation = gpsLocation
        }

        if isNavigating, let route = currentRoute, routeLocation != nil,
           let runtimeSnapshot = navigationRuntime.snapshot {
            let remaining = runtimeSnapshot.routeRemainingDistanceMeters
            lastRouteRemainingMeters = remaining
            updateNavigationSummary(route: route, remainingDistance: remaining)
        } else {
            lastRouteRemainingMeters = nil
        }
    }

    private func updateNavigationSummary(
        route: NavigationRouteV1,
        remainingDistance: CLLocationDistance
    ) {
        let clampedDistance = min(
            max(remainingDistance, 0),
            max(route.distanceMeters, 0)
        )
        routeRemainingDistance = clampedDistance

        guard route.distanceMeters > 0,
              let expectedTravelTime = route.expectedTravelTimeSeconds,
              expectedTravelTime > 0 else {
            routeRemainingTime = nil
            expectedArrivalDate = nil
            return
        }

        let fractionRemaining = clampedDistance / route.distanceMeters
        let remainingTime = max(expectedTravelTime * fractionRemaining, 0)
        routeRemainingTime = remainingTime
        expectedArrivalDate = now().addingTimeInterval(remainingTime)
    }
    
    /// Send navigation data to ESP32 via BLE
    private func sendNavigationDataToESP32(_ snapshot: NavigationManeuverSnapshot) {
        guard let bleManager = bleManager, bleManager.isConnected else {
            print("BLE not connected, skipping send")
            return
        }
        
        guard bleManager.sendNavigationData(snapshot.packet) else {
            print("BLE navigation characteristic not ready, will retry on next update")
            return
        }
        
        sendTracker.markSent(snapshot)
        
        print("Sent to ESP32: \(snapshot.packet)")
    }

    private func sendDeviceGpsPosition(_ location: CLLocation, convertFromMapKitRoute: Bool, includeRideTelemetry: Bool = true) {
        lastDeviceGpsLocation = (location, convertFromMapKitRoute)
        publishDeviceGpsPosition(location, convertFromMapKitRoute: convertFromMapKitRoute,
                                 includeRideTelemetry: includeRideTelemetry)
    }

    private func publishDeviceGpsPosition(_ location: CLLocation, convertFromMapKitRoute: Bool,
                                         includeRideTelemetry: Bool = true) {
        guard bleManager?.allowsAutomaticDeviceGPSWrites ?? true else {
            return
        }
        let wgsCoordinate = convertFromMapKitRoute
            ? CoordinateConverter.gcj02ToWGS84(coordinate: location.coordinate)
            : location.coordinate
        let routeProjection = isNavigating
            ? routeProgressMatcher.projection(
                to: wgsCoordinate,
                on: routeCoordinatesCache
            )
            : nil
        let routeBearing = routeProjection.flatMap {
            RouteGeometryMath.bearing(
                for: $0,
                routePoints: routeCoordinatesCache
            )
        }
        let heading = courseResolver.resolve(
            measuredCourse: location.course,
            routeBearing: routeBearing,
            navigationActive: isNavigating
        )
#if HOST_TESTING
        lastDeviceCourseForTesting = DeviceCourseResolutionForTesting(
            segmentIndex: routeProjection?.segmentIndex,
            fraction: routeProjection?.fraction,
            routeBearing: routeBearing,
            measuredCourse: location.course,
            heading: heading,
            cacheCount: routeCoordinatesCache.count
        )
#endif
        bleManager?.sendGPSPosition(lat: wgsCoordinate.latitude,
                                    lon: wgsCoordinate.longitude,
                                    heading: heading,
                                    // Core Location speed is ride-detection
                                    // evidence even when navigation is idle.
                                    // Only session-derived counters are gated
                                    // by includeRideTelemetry.
                                    speedMetersPerSecond: location.speed,
                                    altitudeMeters: includeRideTelemetry ? location.altitude : nil,
                                    distanceTraveledMeters: includeRideTelemetry ? rideDistanceMeters : nil,
                                    elapsedSeconds: includeRideTelemetry ? rideStartDate.map { now().timeIntervalSince($0) } : nil,
                                    routeRemainingMeters: includeRideTelemetry ? lastRouteRemainingMeters : nil,
                                    horizontalAccuracyMeters: location.horizontalAccuracy,
                                    locationTimestamp: location.timestamp)
    }

    private func cancelInitialGPSRetries() {
        initialGPSRetryCancellations.forEach { $0() }
        initialGPSRetryCancellations.removeAll()
    }

    private func sendInitialDeviceGpsPosition(_ location: CLLocation, convertFromMapKitRoute: Bool) {
        cancelInitialGPSRetries()
        sendDeviceGpsPosition(location, convertFromMapKitRoute: convertFromMapKitRoute)
        let epoch = navigationEpoch
        for delay in [0.5, 1.5] {
            initialGPSRetryCancellations.append(scheduleRetry(delay) { [weak self] in
                guard let self, self.isNavigating, self.navigationEpoch == epoch else { return }
                self.resendCurrentDeviceGpsPosition()
            })
        }
    }

}

// MARK: - Route Geometry for Device Map

extension NavigationEngine {
    private func cacheRouteCoordinates(from route: NavigationRouteV1) {
        guard !route.points.isEmpty else {
            routeCoordinatesCache = []
            routeProgressMatcher.reset()
            return
        }
        routeCoordinatesCache = route.points.map {
            CLLocationCoordinate2D(
                latitude: $0.latitude,
                longitude: $0.longitude
            )
        }
        routeProgressMatcher.reset()
        routeCoordinateExtractionCount += 1
    }

    func extractSlidingWindowGeometry(currentLocation: CLLocation) -> Data? {
        guard currentRoute != nil,
              !routeCoordinatesCache.isEmpty,
              let projection = routeProgressMatcher.projection(
                to: currentLocation.coordinate,
                on: routeCoordinatesCache
              ) else { return nil }
        return extractSlidingWindowGeometry(
            currentLocation: currentLocation,
            projection: projection
        )
    }

    private func extractSlidingWindowGeometry(
        currentLocation: CLLocation,
        projection: RouteGeometryProjection
    ) -> Data? {
        let windowPoints = RouteGeometryMath.slidingWindow(
            riderCoordinate: currentLocation.coordinate,
            routePoints: routeCoordinatesCache,
            maximumPointCount: geometryWindowSize,
            projection: projection
        )
        guard !windowPoints.isEmpty else { return nil }

        return compressRoutePoints(windowPoints)
    }

    private func compressRoutePoints(_ points: [CLLocationCoordinate2D]) -> Data {
        guard let first = points.first else { return Data() }

        var data = Data()
        let startLat = Int32(first.latitude * 1_000_000)
        let startLon = Int32(first.longitude * 1_000_000)
        withUnsafeBytes(of: startLat.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: startLon.littleEndian) { data.append(contentsOf: $0) }

        var previousLat = startLat
        var previousLon = startLon
        for point in points.dropFirst() {
            let lat = Int32(point.latitude * 1_000_000)
            let lon = Int32(point.longitude * 1_000_000)
            let deltaLat = Int16(clamping: lat - previousLat)
            let deltaLon = Int16(clamping: lon - previousLon)
            withUnsafeBytes(of: deltaLat.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: deltaLon.littleEndian) { data.append(contentsOf: $0) }
            previousLat = lat
            previousLon = lon
        }

        return data
    }

    func sendRouteGeometryIfNeeded(currentLocation: CLLocation) {
        guard let bleManager = bleManager,
              bleManager.isConnected,
              bleManager.isNavigationReady,
              currentRoute != nil else {
            return
        }

        let currentTime = now()
        guard currentTime.timeIntervalSince(lastGeometrySendTime) >= geometrySendInterval else { return }
        guard let projection = routeProgressMatcher.projection(
            to: currentLocation.coordinate,
            on: routeCoordinatesCache
        ) else { return }
        guard RouteGeometryTransmissionPolicy.shouldSend(
            currentSegmentIndex: projection.segmentIndex,
            lastSentSegmentIndex: lastSentGeometrySegmentIndex,
            maximumPointCount: geometryWindowSize
        ) else { return }
        guard let geometryData = extractSlidingWindowGeometry(
            currentLocation: currentLocation,
            projection: projection
        ) else { return }

        guard bleManager.sendRouteGeometry(geometryData) else { return }
        lastGeometrySendTime = currentTime
        lastSentGeometrySegmentIndex = projection.segmentIndex
    }
}
