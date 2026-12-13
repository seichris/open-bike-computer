import Combine
import CoreLocation
import Foundation

enum WatchNavigationState: Equatable {
    case idle
    case waitingForLocation(routeID: UUID)
    case waitingForOnlineLocation(destinationID: UUID)
    case awaitingStartConfirmation(routeID: UUID, distanceMeters: Double)
    case requestingOnline(destinationID: UUID)
    case navigating(routeID: UUID)
    case offRoute(routeID: UUID, distanceMeters: Double)
    case unavailable(String)
    case stopping

    var isActive: Bool {
        switch self {
        case .waitingForLocation, .waitingForOnlineLocation,
                .awaitingStartConfirmation, .requestingOnline,
                .navigating, .offRoute:
            true
        case .idle, .unavailable, .stopping:
            false
        }
    }
}

enum WatchOnlineRoutingStatusV1: Equatable {
    case idle
    case offlinePolicy
    case waitingForLocation
    case calculating
    case routeFailed
    case online
    case noConnection
    case continuingCachedRoute
    case rerouting
    case rerouteFailed

    var userDescription: String {
        switch self {
        case .idle: ""
        case .offlinePolicy: String(localized: "Offline")
        case .waitingForLocation: String(localized: "Waiting for GPS")
        case .calculating: String(localized: "Calculating route")
        case .routeFailed: String(localized: "Route calculation failed")
        case .online: String(localized: "Online")
        case .noConnection: String(localized: "No Watch internet connection")
        case .continuingCachedRoute: String(localized: "Offline - continuing route")
        case .rerouting: String(localized: "Rerouting")
        case .rerouteFailed: String(localized: "Reroute failed - continuing route")
        }
    }
}

@MainActor
protocol WatchNavigationLocationProviding: AnyObject {
    var latestLocation: CLLocation? { get }
    func requestAuthorizationIfNeeded()
    func requestFreshLocation()
    func setNavigationConsumer(
        active: Bool,
        handler: (@MainActor ([CLLocation]) -> Void)?
    )
}

@MainActor
protocol WatchNavigationDeviceLinking: AnyObject {
    func setNavigationDemand(_ active: Bool)
    func updateNavigation(
        location: NavigationLocationSampleV1,
        snapshot: NavigationSnapshotV1
    )
    func endNavigationDemandAfterClearing()
}

@MainActor
protocol WatchNetworkAvailabilityProviding: AnyObject {
    var availability: WatchNetworkAvailabilityV1 { get }
    var availabilityPublisher:
        AnyPublisher<WatchNetworkAvailabilityV1, Never> { get }
    func start()
}

@MainActor
final class WatchNavigationManager: ObservableObject {
    @Published private(set) var state: WatchNavigationState = .idle
    @Published private(set) var snapshot: NavigationSnapshotV1?
    @Published private(set) var lastLocation: NavigationLocationSampleV1?
    @Published private(set) var recoveryError: String?
    @Published private(set) var routeAttribution: String?
    @Published private(set) var onlineStatus: WatchOnlineRoutingStatusV1 =
        .idle
    /// Tells the rider the active route is car directions standing in for
    /// unavailable cycling directions, and whether it uses highways or toll
    /// roads. Each new route or reroute brings its own.
    @Published private(set) var routeDirectionsNotice: String?
    /// Saved-route bicycle detours on installed GPX/Strava rides with online
    /// routing on; nil when the ride cannot use them.
    @Published private(set) var detourPhase: SavedRouteDetourPhaseV1?
    /// MapKit cycling on the Watch, then the Valhalla leg relayed through the
    /// paired iPhone. Set by the app delegate.
    var detourProviders: (any BicycleDetourProviding)?
    /// Online routing as last published for this ride's detours. Kept here
    /// because the settings store publishes a policy before storing it.
    private var detourOnlineAllowed = false
    private var detourEngine: SavedRouteDetourEngineV1?
    private var detourRuntime = NavigationRuntimeV1()
    private var detourTask: Task<Void, Never>?
    private var detourRequestID: UInt64?

    var canRecalculateOnline: Bool {
        !explicitOfflineRide &&
            settingsStore.policy == .onlineAllowed &&
            !isSavedRide && runtime.route != nil && activeDestination != nil &&
            lastLocation.map(isUsableRoutingLocation) == true &&
            requestTask == nil
    }

    var canRetryOnlineInitial: Bool {
        settingsStore.policy == .onlineAllowed && pendingFavorite != nil &&
            requestTask == nil
    }

    /// Keeps navigation controls reachable when the workout lifecycle has
    /// already ended or never started. An unavailable initial online request
    /// remains present while it still has an explicit destination to retry.
    var shouldPresentNavigation: Bool {
        state.isActive || state == .stopping || runtime.route != nil ||
            pendingRecord != nil || pendingFavorite != nil || snapshot != nil
    }

    var isWaitingForFreshStartLocation: Bool {
        if case .waitingForLocation = state {
            return pendingStartConfirmed
        }
        return false
    }

    private let routeLibrary: WatchRouteLibrary
    private let locationService: WatchNavigationLocationProviding
    private let deviceLink: WatchNavigationDeviceLinking
    private let journalStore: WatchNavigationJournalStore
    private let settingsStore: WatchNavigationSettingsStore
    private let onlineProvider: NavigationRouteProvider
    private let networkMonitor: WatchNetworkAvailabilityProviding
    private let now: () -> Date

    private var runtime = NavigationRuntimeV1()
    private var pendingRecord: InstalledNavigationRouteV1?
    private var pendingMode: NavigationModeV1 = .offline
    private var explicitOfflineRide = false
    private var pendingStartConfirmed = false
    private var pendingFavorite: SyncedCoordinateFavoriteV1?
    private var activeRecord: InstalledNavigationRouteV1?
    private var activeDestination: RouteEndpointV1?
    private var startedAt: Date?
    private var lastJournalWriteAt = Date.distantPast
    private var lastJournalStepIndex: Int?
    private var lifecycleGeneration: UInt64 = 1
    private var requestGeneration: UInt64 = 1
    private var requestLocationGeneration: UInt64 = 1
    private var requestOrigin: RouteCoordinateV1?
    private var requestTask: Task<Void, Never>?
    private var rerouteCooldown = WatchRerouteCooldownV1()
    private var cancellables = Set<AnyCancellable>()

    init(
        routeLibrary: WatchRouteLibrary,
        locationService: WatchNavigationLocationProviding,
        deviceLink: WatchNavigationDeviceLinking,
        journalStore: WatchNavigationJournalStore,
        settingsStore: WatchNavigationSettingsStore,
        onlineProvider: NavigationRouteProvider,
        networkMonitor: WatchNetworkAvailabilityProviding,
        now: @escaping () -> Date = Date.init
    ) {
        self.routeLibrary = routeLibrary
        self.locationService = locationService
        self.deviceLink = deviceLink
        self.journalStore = journalStore
        self.settingsStore = settingsStore
        self.onlineProvider = onlineProvider
        self.networkMonitor = networkMonitor
        self.now = now

        routeLibrary.onRouteExpired = { [weak self] identity in
            self?.routeDidExpire(identity)
        }

        settingsStore.$policy
            .dropFirst()
            .sink { [weak self] policy in
                self?.policyDidChange(policy)
            }
            .store(in: &cancellables)
        networkMonitor.availabilityPublisher
            .dropFirst()
            .sink { [weak self] availability in
                self?.networkDidChange(availability)
            }
            .store(in: &cancellables)
        networkMonitor.start()
    }

    func recoverIfNeeded() {
        guard state == .idle else { return }
        var activatedIdentity: WatchRouteIdentityV1?
        do {
            guard let journal = try journalStore.load(now: now()) else {
                routeLibrary.applyPendingDeletionIfInactive()
                return
            }
            let record = try routeLibrary.activate(
                journal.identity,
                requiringStartWindow: false
            )
            activatedIdentity = journal.identity
            let recoveredLocation = journal.lastLocation?.sample
            let mode: NavigationModeV1 = if settingsStore.policy == .offlineOnly {
                .offline
            } else {
                networkMonitor.availability == .unavailable
                    ? .onlineUsingCachedRoute
                    : .online
            }
            _ = try runtime.start(
                route: record.archive.route,
                contentHash: record.archive.contentHash,
                mode: mode,
                initialStepStrategy: .checkpoint(
                    stepIndex: journal.currentStepIndex
                ),
                initialLocation: recoveredLocation
            )
            activeRecord = record
            activeDestination = record.archive.route.destination
            routeAttribution = record.archive.route.provider.attribution
            explicitOfflineRide = false
            configureDetour(mode: mode)
            startedAt = journal.startedAt
            if let recoveredLocation {
                lastLocation = recoveredLocation
                snapshot = runtime.snapshot
            }
            updateStateFromSnapshot(routeID: record.archive.routeID)
            onlineStatus = switch mode {
            case .offline: .offlinePolicy
            case .online: .online
            case .onlineUsingCachedRoute: .continuingCachedRoute
            }
            beginLocationDemand()
            deviceLink.setNavigationDemand(true)
            if let lastLocation, let snapshot {
                deviceLink.updateNavigation(
                    location: lastLocation,
                    snapshot: snapshot
                )
            }
        } catch {
            if let activatedIdentity {
                routeLibrary.deactivate(activatedIdentity)
            }
            recoveryError = String(localized: "Navigation recovery could not validate its route")
            try? journalStore.clear()
            routeLibrary.applyPendingDeletionIfInactive()
            state = .unavailable(String(localized: "Route not installed on this Watch"))
        }
    }

    func startOffline(routeID: UUID) {
        startInstalledRoute(
            routeID: routeID,
            explicitOffline: true
        )
    }

    func startInstalledRoute(routeID: UUID) {
        startInstalledRoute(
            routeID: routeID,
            explicitOffline: false
        )
    }

    func startOnline(destination: SyncedCoordinateFavoriteV1) {
        guard settingsStore.policy == .onlineAllowed else {
            state = .unavailable(String(localized: "Online routing is disabled"))
            onlineStatus = .offlinePolicy
            return
        }
        guard let destination = try? destination.validated() else {
            if runtime.route == nil {
                state = .unavailable(String(localized: "Navigation unavailable"))
            }
            return
        }
        guard stopNavigation() else {
            return
        }
        advanceLifecycleGeneration()
        pendingFavorite = destination
        onlineStatus = .waitingForLocation
        state = .waitingForOnlineLocation(destinationID: destination.id)
        beginLocationDemand()
        deviceLink.setNavigationDemand(true)
        if let location = locationService.latestLocation {
            receive([location])
        }
    }

    func retryOnlineRoute() {
        guard settingsStore.policy == .onlineAllowed,
              let pendingFavorite else { return }
        state = .waitingForOnlineLocation(destinationID: pendingFavorite.id)
        onlineStatus = .waitingForLocation
        beginLocationDemand()
        deviceLink.setNavigationDemand(true)
        if let location = locationService.latestLocation {
            receive([location])
        }
    }

    func recalculateOnlineRoute() {
        requestReroute(explicit: true)
    }

    func startAnyway() {
        guard case .awaitingStartConfirmation = state,
              let pendingRecord else { return }
        if let lastLocation, isUsableRoutingLocation(lastLocation) {
            activate(
                pendingRecord,
                initialLocation: lastLocation
            )
            return
        }
        // Preserve the 10 s live-fix limit while keeping the rider's
        // confirmation: move into the waiting state and request a fresh fix
        // so stationary Watch riders are not stuck on an unresponsive button.
        pendingStartConfirmed = true
        state = .waitingForLocation(routeID: pendingRecord.archive.routeID)
        beginLocationDemand()
        if let location = locationService.latestLocation {
            receive([location])
        }
        if case .waitingForLocation = state {
            locationService.requestFreshLocation()
        }
    }

    @discardableResult
    func stopNavigation() -> Bool {
        cancelRequest()
        resetDetour()
        do {
            try journalStore.clear()
        } catch {
            recoveryError = String(localized: "Navigation could not stop safely. Try again.")
            state = .unavailable(String(localized: "Navigation could not stop safely"))
            return false
        }
        let identity = activeRecord.map {
            WatchRouteIdentityV1(archive: $0.archive)
        }
        if state.isActive || activeRecord != nil || pendingRecord != nil ||
            pendingFavorite != nil || runtime.route != nil {
            state = .stopping
        }
        runtime.stop()
        snapshot = nil
        lastLocation = nil
        pendingRecord = nil
        explicitOfflineRide = false
        pendingStartConfirmed = false
        pendingFavorite = nil
        activeRecord = nil
        activeDestination = nil
        routeAttribution = nil
        routeDirectionsNotice = nil
        startedAt = nil
        lastJournalStepIndex = nil
        requestOrigin = nil
        rerouteCooldown.reset()
        locationService.setNavigationConsumer(active: false, handler: nil)
        deviceLink.endNavigationDemandAfterClearing()
        if let identity { routeLibrary.deactivate(identity) }
        onlineStatus = .idle
        state = .idle
        advanceLifecycleGeneration()
        return true
    }

    private func routeDidExpire(_ identity: WatchRouteIdentityV1) {
        let activeMatches = activeRecord.map {
            WatchRouteIdentityV1(archive: $0.archive) == identity
        } ?? false
        let pendingMatches = pendingRecord.map {
            WatchRouteIdentityV1(archive: $0.archive) == identity
        } ?? false
        guard activeMatches || pendingMatches else { return }

        cancelRequest()
        try? journalStore.clear()
        runtime.stop()
        snapshot = nil
        lastLocation = nil
        pendingRecord = nil
        explicitOfflineRide = false
        pendingStartConfirmed = false
        pendingFavorite = nil
        activeRecord = nil
        activeDestination = nil
        routeAttribution = nil
        routeDirectionsNotice = nil
        startedAt = nil
        lastJournalStepIndex = nil
        requestOrigin = nil
        rerouteCooldown.reset()
        locationService.setNavigationConsumer(active: false, handler: nil)
        deviceLink.endNavigationDemandAfterClearing()
        if activeMatches { routeLibrary.deactivate(identity) }
        onlineStatus = .idle
        recoveryError = String(localized: "This Strava route expired. Reload it in Bicino on iPhone.")
        state = .unavailable(String(localized: "Route expired — reload on iPhone"))
        advanceLifecycleGeneration()
    }

    private func startInstalledRoute(
        routeID: UUID,
        explicitOffline: Bool
    ) {
        guard stopNavigation() else { return }
        do {
            let record = try routeLibrary.record(routeID: routeID)
            let allowsOnlineRerouting = !explicitOffline &&
                settingsStore.policy == .onlineAllowed
            advanceLifecycleGeneration()
            pendingRecord = record
            explicitOfflineRide = explicitOffline
            pendingMode = if allowsOnlineRerouting {
                networkMonitor.availability == .unavailable
                    ? .onlineUsingCachedRoute
                    : .online
            } else {
                .offline
            }
            activeDestination = record.archive.route.destination
            routeAttribution = record.archive.route.provider.attribution
            resetDetour()
            onlineStatus = allowsOnlineRerouting
                ? (networkMonitor.availability == .unavailable
                    ? .continuingCachedRoute
                    : .online)
                : .offlinePolicy
            state = .waitingForLocation(routeID: routeID)
            beginLocationDemand()
            deviceLink.setNavigationDemand(true)
            if let location = locationService.latestLocation {
                receive([location])
            }
        } catch WatchRouteLibraryError.nearExpiry {
            state = .unavailable(String(localized: "Route expires soon — reload on iPhone"))
        } catch {
            state = .unavailable(String(localized: "Route not installed on this Watch"))
        }
    }

    // MARK: - Saved-route detours

    private var isSavedRide: Bool {
        guard let provider = activeRecord?.archive.route.provider else { return false }
        return RouteProviderPolicyV1.bicycleDetourRouteSource(provider) != nil
    }

    private func configureDetour(mode: NavigationModeV1) {
        guard isSavedRide, let route = runtime.route else { return }
        var engine = SavedRouteDetourEngineV1(
            route: route, confirmedProgress: runtime.snapshot?.distanceAlongGeometryMeters ?? 0
        )
        detourOnlineAllowed = !explicitOfflineRide && mode != .offline
        _ = engine.networkChanged(
            available: detourOnlineAllowed && networkMonitor.availability != .unavailable,
            latestSample: nil, now: now()
        )
        detourEngine = engine
        detourPhase = engine.phase
    }

    private func receiveDetourFix(_ sample: NavigationLocationSampleV1) {
        guard var engine = detourEngine else { return }
        let saved = engine.isHoldingSavedRoute ? nil : try? runtime.process(sample)
        let detour = engine.phase == .following ? try? detourRuntime.process(sample) : nil
        let effects = engine.observe(sample, savedRouteSnapshot: saved, detourSnapshot: detour, now: now())
        detourEngine = engine
        let resumed = handleDetourEffects(effects, sample: sample)
        publishDetourGuidance(sample: sample, savedSnapshot: resumed ?? saved)
    }

    private func publishDetourGuidance(sample: NavigationLocationSampleV1, savedSnapshot: NavigationSnapshotV1?) {
        if let engine = detourEngine, engine.phase == .following, let leg = detourRuntime.snapshot {
            let detour = engine.tripSnapshot(for: leg, at: sample.timestamp)
            // Detour guidance goes to the screen and the bike computer; the
            // journal keeps describing the installed route.
            snapshot = detour
            state = .navigating(routeID: detour.routeID)
            deviceLink.updateNavigation(location: sample, snapshot: detour)
        } else if let saved = savedSnapshot ?? runtime.snapshot {
            publish(snapshot: saved, location: sample)
        }
        detourPhase = detourEngine?.phase
    }

    private func handleDetourEffects(
        _ effects: [SavedRouteDetourEffectV1],
        sample: NavigationLocationSampleV1
    ) -> NavigationSnapshotV1? {
        var resumed: NavigationSnapshotV1?
        for effect in effects {
            switch effect {
            case .requestDetour(let request):
                runDetourRequest(request)
            case .cancelRequest(let id):
                guard detourRequestID == id else { continue }
                detourRequestID = nil
                detourTask?.cancel()
                detourTask = nil
                detourProviders?.cancel()
            case .startDetour(let route):
                if (try? detourRuntime.start(route: route, mode: .online, initialStepStrategy: .first,
                                             initialLocation: sample)) == nil {
                    // Never hold the saved route without detour guidance.
                    detourEngine?.detourStartFailed(now: now())
                }
            case .endDetour:
                detourRuntime.stop()
            case .resumeSavedRoute(let rejoin):
                resumed = try? runtime.resume(atDistanceAlongGeometry: rejoin.distanceAlongMeters,
                                              currentLocation: sample)
            }
        }
        detourPhase = detourEngine?.phase
        return resumed
    }

    private func runDetourRequest(_ request: SavedRouteDetourRequestV1) {
        guard detourOnlineAllowed else {
            completeDetour(id: request.id, outcome: .unavailable(.offline, retryAfterSeconds: nil))
            return
        }
        guard let providers = detourProviders,
              let route = detourEngine?.geometry.route,
              let source = RouteProviderPolicyV1.bicycleDetourRouteSource(route.provider) else {
            completeDetour(id: request.id, outcome: .unavailable(.serviceError, retryAfterSeconds: nil))
            return
        }
        detourTask?.cancel()
        providers.cancel()
        detourRequestID = request.id
        let query = BicycleDetourQueryV1(request: request, routeSource: source,
                                         localeIdentifier: RouteInstructionLanguage.localeIdentifier)
        detourTask = Task { [weak self] in
            let outcome = await providers.detour(for: query)
            guard let self, !Task.isCancelled, self.detourRequestID == request.id else { return }
            self.detourRequestID = nil
            self.detourTask = nil
            self.completeDetour(id: request.id, outcome: outcome)
        }
    }

    private func completeDetour(id: UInt64, outcome: BicycleDetourOutcomeV1) {
        guard var engine = detourEngine, let sample = lastLocation else { return }
        let effects = engine.complete(requestID: id, outcome: outcome, latestSample: sample, now: now())
        detourEngine = engine
        let resumed = handleDetourEffects(effects, sample: sample)
        publishDetourGuidance(sample: sample, savedSnapshot: resumed)
    }

    private func resetDetour() {
        detourTask?.cancel()
        detourTask = nil
        detourRequestID = nil
        detourProviders?.cancel()
        detourEngine = nil
        detourOnlineAllowed = false
        detourRuntime.stop()
        detourPhase = nil
    }

    private func beginLocationDemand() {
        locationService.requestAuthorizationIfNeeded()
        locationService.setNavigationConsumer(
            active: true,
            handler: { [weak self] locations in
                self?.receive(locations)
            }
        )
    }

    private func receive(_ locations: [CLLocation]) {
        guard let location = locations.last else { return }
        let sample = NavigationLocationSampleV1(
            coordinate: RouteCoordinateV1(
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude
            ),
            horizontalAccuracyMeters: location.horizontalAccuracy,
            courseDegrees: location.course,
            speedMetersPerSecond: location.speed,
            altitudeMeters: location.altitude,
            timestamp: location.timestamp
        )
        // A retry can explicitly reuse the latest fix to make an initial
        // request, without feeding an active matcher twice.
        let retry: Bool
        if case .waitingForOnlineLocation = state { retry = sample == lastLocation } else { retry = false }
        guard sample.isUsableLiveFix(at: now(), after: retry ? nil : lastLocation?.timestamp,
                                     futureTolerance: 5) else { return }
        lastLocation = sample
        invalidateRequestAfterMaterialMotion(to: sample.coordinate)

        switch state {
        case .awaitingStartConfirmation:
            return
        case .waitingForLocation:
            guard let pendingRecord,
                  location.horizontalAccuracy <= 100 else { return }
            prepare(pendingRecord, initialLocation: sample)
            return
        case .waitingForOnlineLocation:
            guard location.horizontalAccuracy <= 100,
                  let pendingFavorite else { return }
            requestInitialOnlineRoute(
                destination: pendingFavorite,
                source: sample
            )
            return
        default:
            break
        }
        guard runtime.route != nil else { return }
        if detourEngine != nil {
            receiveDetourFix(sample)
            return
        }
        do {
            let snapshot = try runtime.process(sample)
            publish(snapshot: snapshot, location: sample)
            if snapshot.offRouteDistanceMeters != nil {
                requestReroute(explicit: false)
            }
        } catch {
            state = .unavailable(String(localized: "Navigation unavailable"))
        }
    }

    private func prepare(
        _ record: InstalledNavigationRouteV1,
        initialLocation: NavigationLocationSampleV1
    ) {
        do {
            var candidate = NavigationRuntimeV1()
            let assessment = try candidate.start(
                route: record.archive.route,
                contentHash: record.archive.contentHash,
                mode: pendingMode,
                initialLocation: initialLocation
            )
            if assessment.requiresConfirmation && !pendingStartConfirmed {
                state = .awaitingStartConfirmation(
                    routeID: record.archive.routeID,
                    distanceMeters: assessment.distanceToRouteStartMeters
                )
                return
            }
            activate(
                record,
                initialLocation: initialLocation
            )
        } catch {
            pendingStartConfirmed = false
            state = .unavailable(String(localized: "Route not installed on this Watch"))
        }
    }

    private func activate(
        _ record: InstalledNavigationRouteV1,
        initialLocation: NavigationLocationSampleV1
    ) {
        let identity = WatchRouteIdentityV1(archive: record.archive)
        var didActivate = false
        do {
            _ = try routeLibrary.activate(identity)
            didActivate = true
            _ = try runtime.start(
                route: record.archive.route,
                contentHash: record.archive.contentHash,
                mode: pendingMode,
                initialLocation: initialLocation
            )
            activeRecord = record
            activeDestination = record.archive.route.destination
            routeAttribution = record.archive.route.provider.attribution
            pendingRecord = nil
            pendingStartConfirmed = false
            configureDetour(mode: pendingMode)
            startedAt = now()
            guard let snapshot = runtime.snapshot else {
                throw NavigationRuntimeError.noActiveRoute
            }
            publish(
                snapshot: snapshot,
                location: initialLocation,
                forceJournal: true
            )
        } catch WatchRouteLibraryError.nearExpiry {
            if didActivate { routeLibrary.deactivate(identity) }
            pendingStartConfirmed = false
            state = .unavailable(String(localized: "Route expires soon — reload on iPhone"))
        } catch {
            if didActivate { routeLibrary.deactivate(identity) }
            pendingStartConfirmed = false
            state = .unavailable(String(localized: "Navigation unavailable"))
        }
    }

    private func requestInitialOnlineRoute(
        destination: SyncedCoordinateFavoriteV1,
        source: NavigationLocationSampleV1
    ) {
        guard requestTask == nil,
              settingsStore.policy == .onlineAllowed else { return }
        let endpoint = RouteEndpointV1(
            coordinate: destination.coordinate,
            label: destination.name
        )
        let identity = beginRequest(origin: source.coordinate)
        onlineStatus = .calculating
        state = .requestingOnline(destinationID: destination.id)
        requestTask = Task { [weak self] in
            guard let self else { return }
            defer { finishRequest(identity) }
            guard isRequestCurrent(identity) else { return }
            do {
                let options = try await onlineProvider.routes(for:
                    NavigationRouteRequestV1(
                        source: RouteEndpointV1(
                            coordinate: source.coordinate,
                            label: "Current Location"
                        ),
                        destination: endpoint,
                        localeIdentifier: RouteInstructionLanguage.localeIdentifier,
                        transportType: .cycling,
                        requestAlternatives: false
                    )
                )
                guard isRequestCurrent(identity) else { return }
                guard let route = options.first?.route,
                      route.provider == onlineProvider.metadata,
                      route.provider.storageScope == .activeOnly,
                      let currentLocation = lastLocation,
                      isUsableRoutingLocation(currentLocation) else {
                    state = .waitingForOnlineLocation(
                        destinationID: destination.id
                    )
                    onlineStatus = .waitingForLocation
                    return
                }
                _ = try runtime.start(
                    route: route,
                    mode: .online,
                    initialLocation: currentLocation
                )
                try? journalStore.clear()
                pendingFavorite = nil
                activeDestination = endpoint
                routeAttribution = route.provider.attribution
                routeDirectionsNotice = options.first?.notice
                startedAt = now()
                onlineStatus = .online
                guard let snapshot = runtime.snapshot else {
                    throw NavigationRuntimeError.noActiveRoute
                }
                publish(snapshot: snapshot, location: currentLocation)
            } catch is CancellationError {
                return
            } catch {
                guard isRequestCurrent(identity) else { return }
                onlineStatus = networkMonitor.availability == .unavailable
                    ? .noConnection
                    : .routeFailed
                state = .unavailable(
                    networkMonitor.availability == .unavailable
                        ? String(localized: "No Watch internet connection")
                        : String(localized: "Navigation unavailable")
                )
                locationService.setNavigationConsumer(
                    active: false,
                    handler: nil
                )
                deviceLink.endNavigationDemandAfterClearing()
            }
        }
    }

    private func requestReroute(explicit: Bool) {
        // Saved rides with detours never replace their route; explicit offline
        // rides stay offline regardless of later policy or network changes.
        guard !explicitOfflineRide, !isSavedRide, detourEngine == nil else { return }
        guard requestTask == nil,
              settingsStore.policy == .onlineAllowed,
              let activeDestination,
              let source = lastLocation,
              runtime.route != nil else { return }
        guard isUsableRoutingLocation(source) else {
            onlineStatus = .waitingForLocation
            return
        }
        guard explicit || networkMonitor.availability != .unavailable else {
            runtime.setMode(.onlineUsingCachedRoute)
            onlineStatus = .continuingCachedRoute
            publishCurrentSnapshot()
            return
        }
        if !explicit && !rerouteCooldown.canAttempt(at: now()) { return }
        if explicit { _ = rerouteCooldown.canAttempt(at: now(), interval: 0) }
        let identity = beginRequest(origin: source.coordinate)
        onlineStatus = .rerouting
        requestTask = Task { [weak self] in
            guard let self else { return }
            defer { finishRequest(identity) }
            guard isRequestCurrent(identity) else { return }
            do {
                let options = try await onlineProvider.routes(for:
                    NavigationRouteRequestV1(
                        source: RouteEndpointV1(
                            coordinate: source.coordinate,
                            label: "Current Location"
                        ),
                        destination: activeDestination,
                        localeIdentifier: RouteInstructionLanguage.localeIdentifier,
                        transportType: .cycling,
                        requestAlternatives: false
                    )
                )
                guard isRequestCurrent(identity) else { return }
                guard let replacement = options.first?.route,
                      replacement.provider == onlineProvider.metadata,
                      replacement.provider.storageScope == .activeOnly,
                      let currentLocation = lastLocation,
                      isUsableRoutingLocation(currentLocation) else {
                    onlineStatus = .rerouteFailed
                    publishCurrentSnapshot()
                    return
                }
                var candidate = runtime
                let replacementSnapshot = try candidate.replaceRoute(
                    replacement,
                    mode: .online,
                    currentLocation: currentLocation
                )
                try journalStore.clear()
                runtime = candidate
                routeAttribution = replacement.provider.attribution
                routeDirectionsNotice = options.first?.notice
                if let activeRecord {
                    routeLibrary.deactivate(
                        WatchRouteIdentityV1(archive: activeRecord.archive)
                    )
                    self.activeRecord = nil
                }
                onlineStatus = .online
                publish(
                    snapshot: replacementSnapshot,
                    location: currentLocation
                )
            } catch is CancellationError {
                return
            } catch {
                guard isRequestCurrent(identity) else { return }
                runtime.setMode(
                    networkMonitor.availability == .unavailable
                        ? .onlineUsingCachedRoute
                        : .online
                )
                onlineStatus = networkMonitor.availability == .unavailable
                    ? .continuingCachedRoute
                    : .rerouteFailed
                publishCurrentSnapshot()
            }
        }
    }

    private func beginRequest(
        origin: RouteCoordinateV1
    ) -> WatchRouteRequestIdentityV1 {
        requestGeneration &+= 1
        if requestGeneration == 0 { requestGeneration = 1 }
        requestOrigin = origin
        return WatchRouteRequestIdentityV1(
            navigationGeneration: lifecycleGeneration,
            policyGeneration: settingsStore.policyGeneration,
            requestGeneration: requestGeneration,
            locationGeneration: requestLocationGeneration
        )
    }

    private func isRequestCurrent(
        _ identity: WatchRouteRequestIdentityV1
    ) -> Bool {
        identity.isCurrent(
            navigationGeneration: lifecycleGeneration,
            policyGeneration: settingsStore.policyGeneration,
            requestGeneration: requestGeneration,
            locationGeneration: requestLocationGeneration,
            policy: settingsStore.policy
        ) &&
            !Task.isCancelled
    }

    private func finishRequest(_ identity: WatchRouteRequestIdentityV1) {
        guard identity.requestGeneration == requestGeneration else { return }
        requestTask = nil
        requestOrigin = nil
    }

    private func invalidateRequestAfterMaterialMotion(
        to coordinate: RouteCoordinateV1
    ) {
        guard let requestOrigin,
              NavigationGeometryV1.distance(
                from: requestOrigin,
                to: coordinate
              ) > 100 else { return }
        requestLocationGeneration &+= 1
        if requestLocationGeneration == 0 { requestLocationGeneration = 1 }
        cancelRequest()
        if let pendingFavorite {
            state = .waitingForOnlineLocation(destinationID: pendingFavorite.id)
            onlineStatus = .waitingForLocation
        } else if runtime.route != nil {
            onlineStatus = networkMonitor.availability == .unavailable
                ? .continuingCachedRoute
                : .online
        }
    }

    private func cancelRequest() {
        requestGeneration &+= 1
        if requestGeneration == 0 { requestGeneration = 1 }
        onlineProvider.cancel()
        requestTask?.cancel()
        requestTask = nil
        requestOrigin = nil
    }

    private func policyDidChange(_ policy: RouteNetworkPolicyV1) {
        cancelRequest()
        let effectiveOnlineAllowed = !explicitOfflineRide && policy == .onlineAllowed
        if var engine = detourEngine {
            // Offline-only stops detour requests at once (nothing more goes to
            // MapKit or through the iPhone); turning it back on asks again
            // unless the ride was explicitly started offline.
            detourOnlineAllowed = effectiveOnlineAllowed
            let effects = effectiveOnlineAllowed
                ? engine.networkChanged(
                    available: networkMonitor.availability != .unavailable,
                    latestSample: lastLocation, now: now()
                )
                : engine.disableRequests()
            detourEngine = engine
            if let lastLocation { _ = handleDetourEffects(effects, sample: lastLocation) }
            detourPhase = engine.phase
        }
        guard runtime.route != nil else {
            if pendingRecord != nil {
                guard !explicitOfflineRide else {
                    pendingMode = .offline
                    onlineStatus = .offlinePolicy
                    return
                }
                pendingMode = policy == .offlineOnly ? .offline :
                    (networkMonitor.availability == .unavailable ? .onlineUsingCachedRoute : .online)
                onlineStatus = policy == .offlineOnly ? .offlinePolicy :
                    (networkMonitor.availability == .unavailable ? .continuingCachedRoute : .online)
            } else if policy == .offlineOnly, pendingFavorite != nil {
                state = .unavailable(String(localized: "Online routing is disabled"))
                onlineStatus = .offlinePolicy
                locationService.setNavigationConsumer(
                    active: false,
                    handler: nil
                )
                deviceLink.endNavigationDemandAfterClearing()
            } else if policy == .onlineAllowed, pendingFavorite != nil {
                state = .unavailable(String(localized: "Navigation unavailable"))
                onlineStatus = networkMonitor.availability == .unavailable
                    ? .noConnection
                    : .routeFailed
            }
            return
        }
        if !effectiveOnlineAllowed {
            runtime.setMode(.offline)
            onlineStatus = .offlinePolicy
        } else {
            runtime.setMode(
                networkMonitor.availability == .unavailable
                    ? .onlineUsingCachedRoute
                    : .online
            )
            onlineStatus = networkMonitor.availability == .unavailable
                ? .continuingCachedRoute
                : .online
        }
        publishCurrentSnapshot()
    }

    private func networkDidChange(_ availability: WatchNetworkAvailabilityV1) {
        if var engine = detourEngine {
            // Offline-only keeps detours off whatever the network does.
            let effects = engine.networkChanged(
                available: availability != .unavailable && detourOnlineAllowed,
                latestSample: lastLocation, now: now()
            )
            detourEngine = engine
            if let lastLocation { _ = handleDetourEffects(effects, sample: lastLocation) }
            detourPhase = engine.phase
        }
        guard !explicitOfflineRide, settingsStore.policy == .onlineAllowed else { return }
        guard runtime.route != nil else {
            if pendingRecord != nil, pendingMode != .offline {
                pendingMode = availability == .unavailable ? .onlineUsingCachedRoute : .online
                onlineStatus = availability == .unavailable ? .continuingCachedRoute : .online
            } else if pendingFavorite != nil, availability == .available {
                state = .unavailable(String(localized: "Navigation unavailable"))
                onlineStatus = .routeFailed
            }
            return
        }
        switch availability {
        case .unavailable:
            runtime.setMode(.onlineUsingCachedRoute)
            onlineStatus = .continuingCachedRoute
            publishCurrentSnapshot()
        case .available:
            runtime.setMode(.online)
            onlineStatus = .online
            publishCurrentSnapshot()
            if snapshot?.offRouteDistanceMeters != nil {
                requestReroute(explicit: false)
            }
        case .unknown:
            break
        }
    }

    private func publish(
        snapshot: NavigationSnapshotV1,
        location: NavigationLocationSampleV1,
        forceJournal: Bool = false
    ) {
        self.snapshot = snapshot
        updateStateFromSnapshot(routeID: snapshot.routeID)
        deviceLink.updateNavigation(location: location, snapshot: snapshot)
        guard detourEngine?.isHoldingSavedRoute != true else { return }
        persistJournal(
            snapshot: snapshot,
            location: location,
            force: forceJournal
        )
    }

    private func publishCurrentSnapshot() {
        guard let snapshot = runtime.snapshot,
              let lastLocation else { return }
        publishDetourGuidance(sample: lastLocation, savedSnapshot: snapshot)
    }

    private func updateStateFromSnapshot(routeID: UUID) {
        if let distance = runtime.snapshot?.offRouteDistanceMeters {
            state = .offRoute(routeID: routeID, distanceMeters: distance)
        } else {
            state = .navigating(routeID: routeID)
        }
    }

    private func persistJournal(
        snapshot: NavigationSnapshotV1,
        location: NavigationLocationSampleV1,
        force: Bool
    ) {
        guard let activeRecord, let startedAt else { return }
        let date = now()
        guard force ||
                snapshot.currentStepIndex != lastJournalStepIndex ||
                date.timeIntervalSince(lastJournalWriteAt) >= 15 else {
            return
        }
        let journalMode: NavigationModeV1 =
            explicitOfflineRide || settingsStore.policy == .offlineOnly
            ? .offline
            : .onlineUsingCachedRoute
        let journal = WatchNavigationJournalV1(
            identity: WatchRouteIdentityV1(archive: activeRecord.archive),
            mode: journalMode,
            navigationGeneration: snapshot.navigationGeneration,
            currentStepIndex: snapshot.currentStepIndex,
            lastLocation: WatchNavigationJournalLocationV1(location),
            startedAt: startedAt,
            updatedAt: date
        )
        do {
            try journalStore.save(journal)
            lastJournalWriteAt = date
            lastJournalStepIndex = snapshot.currentStepIndex
            recoveryError = nil
        } catch {
            recoveryError = String(localized: "Navigation recovery state could not be saved")
        }
    }

    private func advanceLifecycleGeneration() {
        lifecycleGeneration &+= 1
        if lifecycleGeneration == 0 { lifecycleGeneration = 1 }
    }

    private func isUsableRoutingLocation(
        _ location: NavigationLocationSampleV1
    ) -> Bool {
        location.isUsableLiveFix(at: now(), after: nil, futureTolerance: 5)
    }
}
