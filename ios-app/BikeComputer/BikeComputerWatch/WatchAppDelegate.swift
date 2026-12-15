import Combine
import HealthKit
import WatchKit

@MainActor
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    let workoutManager: WatchWorkoutManager
    let routeLibrary: WatchRouteLibrary
    let connectivityCoordinator: WatchConnectivityCoordinator
    let controllerCredentialStore: WatchControllerCredentialStore
    let locationService: WatchLocationService
    let deviceLink: WatchDeviceLink
    let navigationManager: WatchNavigationManager
    let navigationSettings: WatchNavigationSettingsStore
    let favoriteStore: WatchFavoriteStore
    private let heartRateZoneSettingsReceiver:
        WatchHeartRateZoneSettingsReceiver
    private let workoutDeviceBridge: WatchWorkoutDeviceBridge
    private let rideAutomationCoordinator: WatchRideAutomationCoordinator
    private var cancellables = Set<AnyCancellable>()
    private var watchConnectivityBackgroundTasks:
        [WKWatchConnectivityRefreshBackgroundTask] = []

    override init() {
        let locationService = WatchLocationService()
        let workoutManager = WatchWorkoutManager(
            locationService: locationService
        )
        let routeLibrary = WatchRouteLibrary()
        let controllerCredentialStore = WatchControllerCredentialStore()
        let deviceLink = WatchDeviceLink(
            credentialStore: controllerCredentialStore
        )
        let navigationSettings = WatchNavigationSettingsStore()
        let favoriteStore = WatchFavoriteStore()
        let networkMonitor = WatchNetworkPathMonitor()
        let navigationManager = WatchNavigationManager(
            routeLibrary: routeLibrary,
            locationService: locationService,
            deviceLink: deviceLink,
            journalStore: WatchNavigationJournalStore(),
            settingsStore: navigationSettings,
            onlineProvider: WatchOnlineRouteProvider(),
            networkMonitor: networkMonitor
        )
        let connectivityCoordinator = WatchConnectivityCoordinator(
            routeLibrary: routeLibrary,
            controllerCredentialStore: controllerCredentialStore
        )
        navigationManager.detourProviders = BicycleDetourProviderChainV1(
            mapKit: MapKitCyclingDetourProvider(),
            fallback: BicinoBicycleDetourProvider(transport: WatchBicycleDetourRelayTransport {
                [weak connectivityCoordinator] data in
                guard let connectivityCoordinator else { throw URLError(.cannotConnectToHost) }
                return try await connectivityCoordinator.sendBicycleDetourRelay(data)
            })
        )
        self.workoutManager = workoutManager
        self.routeLibrary = routeLibrary
        self.connectivityCoordinator = connectivityCoordinator
        self.controllerCredentialStore = controllerCredentialStore
        self.locationService = locationService
        self.deviceLink = deviceLink
        self.navigationManager = navigationManager
        self.navigationSettings = navigationSettings
        self.favoriteStore = favoriteStore
        workoutDeviceBridge = WatchWorkoutDeviceBridge(
            manager: workoutManager,
            deviceLink: deviceLink
        )
        rideAutomationCoordinator = WatchRideAutomationCoordinator(
            manager: workoutManager,
            deviceLink: deviceLink
        )
        heartRateZoneSettingsReceiver = WatchHeartRateZoneSettingsReceiver(
            session: nil,
            applyMaximumHeartRateBPM: { value in
                workoutManager.setMaximumHeartRateBPM(value)
            },
            applyRideDetectionSettings: { settings, generation in
                if let settings, let generation {
                    workoutManager.setRideDetectionSettings(
                        settings,
                        generation: generation
                    )
                } else {
                    workoutManager.clearRideDetectionSettings()
                }
            },
            applyPendingAutomaticStart: { context in
                workoutManager.setPendingAutomaticStartContext(context)
            }
        )
        super.init()
        connectivityCoordinator.acceptedBikeComputer = { [weak deviceLink] in
            deviceLink?.selectedBikeComputerEnvelope
        }
        connectivityCoordinator.onApplicationContext = {
            [weak heartRateZoneSettingsReceiver, weak favoriteStore,
             weak routeLibrary, weak deviceLink] context in
            heartRateZoneSettingsReceiver?.receiveApplicationContext(context)
            favoriteStore?.receiveApplicationContext(context)
            routeLibrary?.receiveApplicationContext(context)
            deviceLink?.receiveApplicationContext(context)
        }
        connectivityCoordinator.onControllerCredentialsChanged = {
            [weak deviceLink] in
            deviceLink?.controllerCredentialsDidChange()
        }
        connectivityCoordinator.onDirectRidePreparationResponse = {
            [weak deviceLink] request, response in
            deviceLink?.directRidePreparationDidRespond(
                request: request,
                response: response
            )
        }
        connectivityCoordinator.onDirectRidePreparationSubmissionFailure = {
            [weak deviceLink] request in
            deviceLink?.directRidePreparationSubmissionDidFail(
                request: request
            )
        }
        connectivityCoordinator.onDirectRidePreparationAvailabilityChanged = {
            [weak deviceLink] in
            deviceLink?.directRidePreparationAvailabilityDidChange()
        }
        connectivityCoordinator.onDirectRideReconciliationRequest = {
            [weak deviceLink] request in
            deviceLink?.requestPhonePreparationReconciliation(request)
        }
        connectivityCoordinator.onBackgroundContentStateChanged = {
            [weak self] in
            self?.completeWatchConnectivityBackgroundTasksIfPossible()
        }
        deviceLink.onDirectRidePreparationChange = {
            [weak connectivityCoordinator] operation, deviceID,
                preparationID, requestID in
            connectivityCoordinator?.sendDirectRidePreparation(
                operation: operation,
                deviceID: deviceID,
                preparationID: preparationID,
                requestID: requestID
            ) ?? .transportUnavailable
        }
        deviceLink.onTransportDiagnostic = {
            [weak connectivityCoordinator] event in
            connectivityCoordinator?.recordTransportDiagnostic(event)
        }
        workoutManager.$setupState
            .sink { [weak workoutManager, weak connectivityCoordinator]
                setupState in
                guard let workoutManager else { return }
                connectivityCoordinator?.publishWorkoutHealthSetup(
                    WorkoutHealthSetupSnapshotV1(
                        state: setupState.connectivityState,
                        canWriteWorkoutRoute:
                            workoutManager.canWriteWorkoutRoute
                    )
                )
            }
            .store(in: &cancellables)
        Publishers.CombineLatest3(
            workoutManager.$latestEnvelope,
            workoutManager.$snapshot,
            workoutManager.$isRecovering
        )
            .sink { [weak connectivityCoordinator]
                envelope, snapshot, recovering in
                // The initial idle value is not an authoritative tombstone
                // while HealthKit recovery is still resolving the workout.
                guard !recovering else { return }
                if let envelope,
                   let observation = WatchCyclingSensorObservationV1(
                       envelope: envelope
                   ) {
                    connectivityCoordinator?.publishCyclingSensorObservation(
                        observation
                    )
                } else if envelope == nil && !snapshot.state.isActive {
                    connectivityCoordinator?.publishCyclingSensorObservation(
                        .inactive(at: Date())
                    )
                }
            }
            .store(in: &cancellables)
        connectivityCoordinator.activate()
        navigationManager.recoverIfNeeded()
        workoutManager.$isRecovering
            .removeDuplicates()
            .filter { !$0 }
            .prefix(1)
            .sink { [weak deviceLink] _ in
                deviceLink?.completeInitialDemandRestoration()
            }
            .store(in: &cancellables)
    }

    func handleActiveWorkoutRecovery() {
        workoutManager.handleActiveWorkoutRecovery()
    }

    func applicationDidBecomeActive() {
        routeLibrary.reload()
        connectivityCoordinator.refreshDeviceMetadata()
    }

    func handle(_ workoutConfiguration: HKWorkoutConfiguration) {
        workoutManager.handleWorkoutConfiguration(workoutConfiguration)
    }

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            guard let connectivityTask = task as?
                    WKWatchConnectivityRefreshBackgroundTask else {
                task.setTaskCompletedWithSnapshot(false)
                continue
            }
            watchConnectivityBackgroundTasks.append(connectivityTask)
            connectivityTask.expirationHandler = { [weak self, weak connectivityTask] in
                Task { @MainActor [weak self, weak connectivityTask] in
                    guard let self, let connectivityTask else { return }
                    self.completeWatchConnectivityBackgroundTask(
                        connectivityTask
                    )
                }
            }
        }
        connectivityCoordinator.activate()
        completeWatchConnectivityBackgroundTasksIfPossible()
    }

    private func completeWatchConnectivityBackgroundTasksIfPossible() {
        guard connectivityCoordinator.canCompleteBackgroundDelivery else {
            return
        }
        let tasks = watchConnectivityBackgroundTasks
        watchConnectivityBackgroundTasks.removeAll()
        for task in tasks {
            task.expirationHandler = nil
            task.setTaskCompletedWithSnapshot(false)
        }
    }

    private func completeWatchConnectivityBackgroundTask(
        _ task: WKWatchConnectivityRefreshBackgroundTask
    ) {
        guard let index = watchConnectivityBackgroundTasks.firstIndex(
            where: { $0 === task }
        ) else { return }
        watchConnectivityBackgroundTasks.remove(at: index)
        task.expirationHandler = nil
        task.setTaskCompletedWithSnapshot(false)
    }
}

private extension WatchWorkoutSetupState {
    var connectivityState: WorkoutHealthSetupStateV1 {
        switch self {
        case .checking, .authorizing:
            return .checking
        case .needsAuthorization:
            return .needsAuthorization
        case .ready:
            return .ready
        case .denied:
            return .denied
        case .unavailable:
            return .unavailable
        case .failed:
            return .failed
        }
    }
}
