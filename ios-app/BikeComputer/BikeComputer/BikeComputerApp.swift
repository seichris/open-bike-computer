//
//  BikeComputerApp.swift
//  BikeComputer
//
//  Main iOS App Entry Point
//

import AppIntents
import Combine
import CoreLocation
import HealthKit
import SwiftUI
import UIKit

@main
struct BikeComputerApp: App {
    
    // Ensure app continues running in background for navigation
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        WindowGroup {
            ContentView(
                workoutSessionCoordinator: appDelegate.workoutSessionCoordinator,
                cyclingSensorStore: appDelegate.cyclingSensorStore,
                cyclingSensorDetectionCoordinator:
                    appDelegate.cyclingSensorDetectionCoordinator,
                coordinator: appDelegate.coordinator,
                rideDetectionSettingsStore:
                    appDelegate.rideDetectionSettingsStore,
                rideAutomationCoordinator:
                    appDelegate.rideAutomationCoordinator,
                watchAvailability: appDelegate.watchAvailability,
                routeLibrary: appDelegate.routeLibrary,
                bicinoServiceSession: appDelegate.bicinoServiceSession,
                stravaIntegrationCoordinator:
                    appDelegate.stravaIntegrationCoordinator,
                liveActivityDiagnostics:
                    appDelegate.workoutLiveActivityDiagnostics,
                rideDiagnosticsRecorder: appDelegate.rideDiagnosticsRecorder,
                onApplicationActiveChange: {
                    appDelegate.setApplicationActive($0)
                }
            )
            .environment(\.komootService, appDelegate.bicinoServiceSession)
            .environmentObject(appDelegate.social)
            .environmentObject(appDelegate.stravaRideUpload.service)
            .environmentObject(appDelegate.stravaIntegrationCoordinator)
        }
    }
}

// MARK: - App Delegate for Background Tasks

@MainActor
class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        social.didRegisterNotifications(deviceToken)
    }

    let social = SocialCoordinator()
    let workoutMirrorManager: WorkoutMirrorManager
    let workoutSessionCoordinator: WorkoutSessionCoordinator
    let cyclingSensorStore: CyclingSensorStore
    let cyclingSensorDetectionCoordinator:
        CyclingSensorDetectionCoordinator
    let rideDetectionSettingsStore: RideDetectionSettingsStore
    let watchConnectivityCoordinator: PhoneWatchConnectivityCoordinator
    let watchAvailability: WorkoutWatchAvailabilityMonitor
    let routeLibrary: PhoneRouteLibrary
    /// Keeps saved GPX and Strava routes in the signed-in account's route
    /// library, which bicino.com /account/routes shows.
    lazy var routeLibrarySync: AccountRouteLibrarySync = {
        let session = social.session
        return AccountRouteLibrarySync(client: social.client, store: routeLibrary,
                                       currentGeneration: { session.generation },
                                       currentOwner: { session.verifiedAccountUID })
    }()
    let bicinoServiceSession: BicinoServiceSession
    let stravaIntegrationCoordinator: StravaIntegrationCoordinator
    let stravaRideUpload: StravaRideUploadCoordinator
    let routeElevationService: RouteElevationService
    let destinationStore: SavedDestinationStore
    let locationManager: CurrentLocationManager
    let rideDiagnosticsRecorder: RideDiagnosticsRecorder
    let workoutLiveActivityDiagnostics =
        WorkoutLiveActivityDiagnosticStore()
    private var workoutLiveActivityController: AnyObject?
    private var workoutLiveActivityCommandRouter: AnyObject?
    private var workoutLiveActivityIntentDispatcher: AnyObject?
    private var bicinoSiriActions: AnyObject?
    private var cancellables = Set<AnyCancellable>()
    lazy var coordinator = BikeComputerCoordinator(
        destinationStore: destinationStore,
        workoutMetricsStore: workoutSessionCoordinator.store,
        locationManager: locationManager,
        rideDetectionSettingsStore: rideDetectionSettingsStore
    )
    lazy var rideAutomationCoordinator = RideAutomationCoordinator(
        bleManager: coordinator.bleManager,
        workoutManager: workoutSessionCoordinator,
        settingsStore: rideDetectionSettingsStore,
        watchAvailability: watchAvailability
    )

    override init() {
        IPhoneMapAppearance.initializeBikeLanesPreference(in: .standard)
        let workoutMirrorManager = WorkoutMirrorManager()
        let cyclingSensorStore = CyclingSensorStore()
        let cyclingSensorDetectionCoordinator =
            CyclingSensorDetectionCoordinator(
                sensorStore: cyclingSensorStore
            )
        let rideDetectionSettingsStore = RideDetectionSettingsStore()
        let watchConnectivityCoordinator =
            PhoneWatchConnectivityCoordinator()
        let destinationStore = SavedDestinationStore()
        let rideDiagnosticsRecorder = RideDiagnosticsRecorder()
        let bicinoServiceSession = BicinoServiceSession()
        let watchAvailability = WorkoutWatchAvailabilityMonitor(
            heartRateZoneDefaults: .standard,
            connectivityCoordinator: watchConnectivityCoordinator,
            rideDetectionSettingsStore: rideDetectionSettingsStore
        )
        let locationManager = CurrentLocationManager()
        let recordingStore = WorkoutRecordingStore()
        let phoneRecorder: (any PhoneWorkoutRecording)?
        if #available(iOS 26.0, *) {
            phoneRecorder = PhoneWorkoutRecorder(
                persistence: recordingStore,
                locations: locationManager.$currentLocation.eraseToAnyPublisher(),
                onRecoveredMirror: { [weak workoutMirrorManager] session in
                    workoutMirrorManager?.acceptMirroredSession(session, origin: .nativeRecovery)
                },
                canStartAfterAuthorization: { [weak workoutMirrorManager] record in
                    guard let presentation = workoutMirrorManager?.store.presentation else { return false }
                    // Only an explicit Continue on iPhone may start beside
                    // the exact Watch session it continues.
                    return WorkoutRecordingStartPolicy.phoneMayStart(
                        record,
                        watchSessionID: presentation.sessionID,
                        watchWorkoutBusy: presentation.isWorkoutActive
                            || presentation.connectionState == .awaitingFirstSnapshot
                            || presentation.connectionState == .launchingWatch
                    )
                },
                isApplicationActive: { UIApplication.shared.applicationState == .active },
                requestLocationAuthorization: { [weak locationManager] in
                    locationManager?.requestWhenInUseAuthorization()
                }
            )
        } else {
            phoneRecorder = nil
        }
        let workoutSessionCoordinator = WorkoutSessionCoordinator(
            watch: workoutMirrorManager, watchAvailability: watchAvailability,
            persistence: recordingStore, phone: phoneRecorder
        )
        self.locationManager = locationManager
        self.workoutSessionCoordinator = workoutSessionCoordinator
        self.workoutMirrorManager = workoutMirrorManager
        self.cyclingSensorStore = cyclingSensorStore
        self.cyclingSensorDetectionCoordinator =
            cyclingSensorDetectionCoordinator
        self.rideDetectionSettingsStore = rideDetectionSettingsStore
        self.watchConnectivityCoordinator = watchConnectivityCoordinator
        self.destinationStore = destinationStore
        self.rideDiagnosticsRecorder = rideDiagnosticsRecorder
        self.watchAvailability = watchAvailability
        let routeLibrary = PhoneRouteLibrary(
            connectivity: watchConnectivityCoordinator
        )
        self.routeLibrary = routeLibrary
        self.bicinoServiceSession = bicinoServiceSession
        let callbackScheme = BicinoURLSchemeConfig.current
        let stravaClient = StravaIntegrationClient(
            serviceSession: bicinoServiceSession,
            expectedCallbackScheme: callbackScheme
        )
        let stravaIntegrationCoordinator = StravaIntegrationCoordinator(
            client: stravaClient,
            routeLibrary: routeLibrary,
            callbackScheme: callbackScheme
        )
        self.stravaIntegrationCoordinator = stravaIntegrationCoordinator
        let workoutStore = workoutSessionCoordinator.store
        let stravaHealthStore = HKHealthStore()
        stravaRideUpload = StravaRideUploadCoordinator(
            strava: stravaIntegrationCoordinator,
            client: stravaClient,
            healthStore: stravaHealthStore,
            // A ride still being recorded is not finished in Health yet.
            isRecordingRide: { workoutStore.presentation.isWorkoutActive }
        )
        routeElevationService = RouteElevationService(
            fetcher: RouteElevationClient(serviceSession: bicinoServiceSession),
            sidecars: routeLibrary
        )
        super.init()
        social.live.prepareLocation = { [weak locationManager] in
            guard let locationManager else { return false }
            return await locationManager.prepareSocialRideLocation()
        }
        social.friendLive.prepareLocation = social.live.prepareLocation
        locationManager.$authorizationStatus.removeDuplicates().sink { [weak social] status in
            social?.live.locationAuthorizationChanged(authorized: status == .authorizedAlways || status == .authorizedWhenInUse)
        }.store(in: &cancellables)
        social.live.$isSharing.combineLatest(social.friendLive.$isSharing)
            .map { $0 || $1 }.removeDuplicates().sink { [weak locationManager] sharing in
            locationManager?.setSocialRideSharing(sharing)
        }.store(in: &cancellables)
        locationManager.$currentLocation.sink { [weak social] location in
            social?.live.updateLocation(location)
            social?.friendLive.updateLocation(location)
        }.store(in: &cancellables)
        // Favorites once starred from saved routes stored their WGS-84
        // destinations. Repair them before the Watch first syncs favorites.
        SavedRouteFavoritePolicy.repairLegacyCoordinates(
            in: destinationStore,
            whenever: routeLibrary.$routes
        )
        .store(in: &cancellables)
        let routeLibrarySync = self.routeLibrarySync
        routeLibrarySync.onBindingsChanged = { [weak routeLibrary] in
            routeLibrary?.objectWillChange.send()
        }
        social.onAccountDeleted = { [weak routeLibrarySync] accountUID in
            routeLibrarySync?.retireDeletedAccount(owner: accountUID)
        }
        routeLibrary.canEditAccountRoute = { [weak routeLibrarySync] id in
            routeLibrarySync?.canEdit(id) == true
        }
        stravaIntegrationCoordinator.accountGeneration = { [weak self] in
            self?.social.session.generation
        }
        routeLibrary.onNewAccountRoute = { [weak routeLibrarySync] route in
            guard AccountRouteSyncPlannerV1.syncedProviderIDs.contains(route.providerID) else { return }
            routeLibrarySync?.recordNewRoute(route.id, hash: route.contentHash)
        }
        routeLibrary.canAttachAccountRoute = { [weak self] id in
            guard let self, self.social.capabilities.routeLibrary else { return false }
            return self.routeLibrarySync.canAttach(id)
        }
        routeLibrary.onAttachAccountRoute = { [weak self] id, hash in
            guard let self, self.routeLibrarySync.canAttach(id),
                  self.routeLibrary.routes.contains(where: { $0.id == id && $0.contentHash == hash }) else { return }
            self.routeLibrarySync.recordNewRoute(id, hash: hash)
            self.routeLibrary.objectWillChange.send()
            self.syncAccountRouteLibrary()
        }
        routeLibrary.onRouteDeletedByRider = { [weak routeLibrarySync] routeID in
            routeLibrarySync?.recordLocalDeletion(routeID: routeID)
        }
        // Sync when the account gains the library and after library changes,
        // coalescing bursts such as a multi-file import.
        social.$capabilities.map(\.routeLibrary).removeDuplicates()
            .combineLatest(routeLibrary.$routes.map { _ in () })
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.syncAccountRouteLibrary() }
            .store(in: &cancellables)
        // Strava elevation profiles and late answers follow the route lease:
        // deletion, expiry and disconnect revoke them immediately.
        routeLibrary.$routes.sink { [weak routeElevationService] routes in
            routeElevationService?.invalidateStravaSubjects(keeping: Set(
                routes.filter { $0.providerID == RouteProviderPolicyV1.strava.providerID }
                    .map { RouteElevationArchiveBindingV1(routeID: $0.id, revision: $0.revision,
                                                          contentHash: $0.contentHash) }
            ))
        }.store(in: &cancellables)
        destinationStore.$favoriteDestinations
            .map { destinations in
                Array(destinations.compactMap { destination in
                    guard let coordinate = destination.coordinate else {
                        return nil
                    }
                    let normalized =
                        RouteCoordinateNormalizationV1.mapKitToWGS84(
                            RouteCoordinateV1(
                                latitude: coordinate.latitude,
                                longitude: coordinate.longitude
                            )
                        )
                    return SyncedCoordinateFavoriteV1(
                        id: destination.id,
                        name: destination.name,
                        coordinate: normalized
                    )
                }.prefix(CoordinateFavoritesEnvelopeV1.maximumFavorites))
            }
            .removeDuplicates()
            .sink { [weak watchConnectivityCoordinator] favorites in
                try? watchConnectivityCoordinator?.updateCoordinateFavorites(
                    favorites
                )
            }
            .store(in: &cancellables)
        cyclingSensorDetectionCoordinator.bind(
            to: workoutSessionCoordinator.store,
            watchObservations: watchConnectivityCoordinator
                .$cyclingSensorObservation.eraseToAnyPublisher()
        )
        locationManager.bindWorkoutMetricsStore(
            workoutSessionCoordinator.store
        )
    }
    
    func application(_ application: UIApplication, 
                    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey : Any]? = nil) -> Bool {
        
        // Configure for background location updates
        print("Bicino app launched")
        rideDiagnosticsRecorder.recordApplicationLifecycle(
            "app_launched",
            state: application.applicationState == .active ? "active" : "background"
        )
        _ = coordinator
        _ = rideAutomationCoordinator
        coordinator.configureRouteElevation(routeElevationService)
        let bicycleDetourClient = BicycleDetourClient(serviceSession: bicinoServiceSession)
        coordinator.configureBicycleDetours(transport: bicycleDetourClient)
        watchConnectivityCoordinator.bicycleDetourTransport = bicycleDetourClient
        let bleManager = coordinator.bleManager
        social.bindBLE(bleManager)
        bindStravaRideUpload(to: bleManager)
        // Health wakes the app for a finished ride only if its observers
        // are running again by the end of launch.
        stravaRideUpload.launch()

        bleManager.diagnosticsRecorder = rideDiagnosticsRecorder
        DiagnosticsBrokerClient.shared.configure(recorder: rideDiagnosticsRecorder, bleManager: bleManager)
        DiagnosticsCollectionCoordinator.shared.configure(
            recorder: rideDiagnosticsRecorder, bleManager: bleManager,
            canCollect: { [weak self] in
                guard let self else { return false }
                return UIApplication.shared.applicationState == .active &&
                    !self.coordinator.isNavigating &&
                    !self.workoutSessionCoordinator.store.presentation.isWorkoutActive
            })
        Publishers.CombineLatest(
            bleManager.$isNavigationReady,
            bleManager.$supportsRideDiagnostics
        )
            // Authentication may finish before capability discovery. Either
            // transition must wake a retained collection once both are ready.
            .map { $0 && $1 }
            .removeDuplicates()
            // Published emits during willSet. Resume reads the committed BLE
            // state, so deliver on the next main-queue turn rather than here.
            .receive(on: DispatchQueue.main)
            .filter { $0 }
            .sink { _ in
                DiagnosticsCollectionCoordinator.shared.observeConnectedDeviceDuringRide()
                DiagnosticsCollectionCoordinator.shared.resumeIfPossible()
            }
            .store(in: &cancellables)
        watchConnectivityCoordinator.diagnosticsRecorder =
            rideDiagnosticsRecorder
        locationManager.diagnosticsRecorder = rideDiagnosticsRecorder
        coordinator.diagnosticsRecorder = rideDiagnosticsRecorder
        workoutSessionCoordinator.store.diagnosticsRecorder = rideDiagnosticsRecorder
        workoutMirrorManager.diagnosticsRecorder = rideDiagnosticsRecorder
        rideAutomationCoordinator.diagnosticsRecorder = rideDiagnosticsRecorder
        coordinator.firmwareUpdateManager.diagnosticsRecorder = rideDiagnosticsRecorder
        // Runtime policy forwarding is explicit at each caller. An iPhone-only
        // broker request must never mutate a connected peripheral's policy.
        rideDiagnosticsRecorder.$captureBinding
            .removeDuplicates()
            .sink { [weak bleManager] binding in
                _ = bleManager?.sendDiagnosticsCaptureBinding(
                    binding.captureID,
                    detailed: binding.detailed
                )
                DiagnosticsCollectionCoordinator.shared.observeConnectedDeviceDuringRide()
            }
            .store(in: &cancellables)
        Publishers.CombineLatest(
            coordinator.$isNavigating.removeDuplicates(),
            workoutSessionCoordinator.store.$presentation
        )
            .map { navigating, workout in
                let state = workout.sessionState
                return RideDiagnosticsRideLifecyclePolicy.activity(
                    navigating: navigating,
                    workoutActive: workout.isWorkoutActive,
                    workoutConfirmed: state == .running || state == .paused
                        || (state == .ending && workout.snapshot.startDate != nil)
                )
            }
            .removeDuplicates()
            .scan(RideDiagnosticsRideLifecyclePolicy()) { lifecycle, activity in
                lifecycle.transitioning(to: activity)
            }
            .sink { [weak rideDiagnosticsRecorder, weak social] lifecycle in
                // Save the finished ride's original identities before the
                // recorder rotates its capture. Launch attempts pause any
                // collection but do not create a post-ride request.
                DiagnosticsCollectionCoordinator.shared.observeRide(lifecycle.activity)
                if lifecycle.didEndRide {
                    rideDiagnosticsRecorder?.endRideCapture()
                    Task { @MainActor in await social?.live.stopSharing() }
                }
            }
            .store(in: &cancellables)
        bleManager.bindWatchConnectivityCoordinator(
            watchConnectivityCoordinator
        )
        workoutSessionCoordinator.onPhoneContinuation = { [weak bleManager] in
            bleManager?.continueOnPhone()
        }
        // A mirrored workout can use the phone as its BLE relay. The stored
        // direct-ride yield still takes precedence over any local demand.
        workoutSessionCoordinator.$record
            .combineLatest(workoutSessionCoordinator.store.$presentation)
            .map { record, presentation in
                presentation.isWorkoutActive ||
                    (record?.owner == .iphone && record?.phase != .finished)
            }
            .removeDuplicates()
            .sink { [weak bleManager] active in bleManager?.setPhoneRecording(active) }
            .store(in: &cancellables)
        watchConnectivityCoordinator.onDirectRidePreparationRequest = {
            [weak self, weak bleManager] request in
            guard let self, let bleManager else {
                return WatchDirectRidePreparationResponseV1(
                    requestID: request.requestID,
                    accepted: false,
                    errorCode: "handler_unavailable"
                )
            }
            let flow = await bleManager.freshWatchHandoffFlow(request)
            return bleManager.handleWatchDirectRidePreparationRequest(
                request,
                flow: flow,
                phoneNavigationActive: self.coordinator.isNavigating,
                phoneRecordingBlocksHandoff:
                    self.workoutSessionCoordinator.blocksBikeComputerHandoff
            )
        }
        watchConnectivityCoordinator.$state
            .removeDuplicates()
            .sink { [weak bleManager] state in
                bleManager?.updateWatchConnectivityState(state)
            }
            .store(in: &cancellables)
        bleManager.$activeDeviceID
            .removeDuplicates()
            .sink { [weak watchConnectivityCoordinator] deviceID in
                try? watchConnectivityCoordinator?
                    .updateSelectedBikeComputer(deviceID: deviceID)
            }
            .store(in: &cancellables)
        watchConnectivityCoordinator.activate()
        workoutMirrorManager.installMirroringHandler()
        workoutSessionCoordinator.recoverIfNeeded()
        if #available(iOS 17.0, *) {
            let controller = WorkoutLiveActivityController(
                store: workoutSessionCoordinator.store,
                diagnostics: workoutLiveActivityDiagnostics
            )
            controller.start(
                isApplicationForeground: application.applicationState == .active
            )
            let commandRouter = WorkoutLiveActivityCommandRouter(
                store: workoutSessionCoordinator.store,
                markSegment: { [workoutSessionCoordinator] in workoutSessionCoordinator.markSegment() },
                pause: { [workoutSessionCoordinator] in workoutSessionCoordinator.pause() },
                resume: { [workoutSessionCoordinator] in workoutSessionCoordinator.resume() }
            )
            let dispatcher = WorkoutLiveActivityIntentDispatcher {
                [weak commandRouter, weak controller] action, sessionID in
                guard let commandRouter, let controller else { return false }
                guard await commandRouter.perform(
                    action,
                    sessionID: sessionID
                ) else {
                    return false
                }
                _ = await controller.publishCurrentStateForIntent(
                    sessionID: sessionID
                )
                await commandRouter.waitForResolution(
                    of: action,
                    sessionID: sessionID
                )
                _ = await controller.publishCurrentStateForIntent(
                    sessionID: sessionID
                )
                return true
            }
            AppDependencyManager.shared.add(dependency: dispatcher)

            workoutLiveActivityCommandRouter = commandRouter
            workoutLiveActivityIntentDispatcher = dispatcher
            workoutLiveActivityController = controller

            let routePlaceSearch = RoutePlaceSearch()
            let workoutCommands = BicinoWorkoutCommandRunner(
                coordinator: workoutSessionCoordinator,
                control: { [dispatcher] command, sessionID in
                    // The Live Activity buttons' path: same checks, and the
                    // Lock Screen shows the change before Siri answers.
                    let action: WorkoutLiveActivityAction
                    switch command {
                    case .pause: action = .pause
                    case .resume: action = .resume
                    case .segment: action = .segment
                    case .start, .finish: return false
                    }
                    return await dispatcher.perform(action, sessionID: sessionID)
                },
                publish: { [weak controller] sessionID in
                    _ = await controller?.publishCurrentStateForIntent(
                        sessionID: sessionID
                    )
                }
            )
            let siriActions = BicinoSiriActions(
                activateScreen: { [weak self] request in
                    guard let self else { return .notConnected }
                    let bleManager = coordinator.bleManager
                    // Siri may have just launched the app; give a restored
                    // link a moment to authenticate and report capabilities.
                    let deadline = Date().addingTimeInterval(5)
                    while !(bleManager.isNavigationReady &&
                            bleManager.hasReceivedDeviceCapabilities),
                          Date() < deadline {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                    return await bleManager.activateDeviceScreen(request)
                },
                findPlaces: { [weak self] kind in
                    guard let self else { return .unavailable }
                    let route = coordinator.routeAheadForPlaceSearch()
                    if route == nil,
                       !RoutePlaceCorridor.isUsable(locationManager.currentLocation) {
                        // A suspended app can hold an old fix; ask for one.
                        locationManager.requestLocation()
                        let deadline = Date().addingTimeInterval(5)
                        while !RoutePlaceCorridor.isUsable(locationManager.currentLocation),
                              Date() < deadline {
                            try? await Task.sleep(nanoseconds: 250_000_000)
                        }
                    }
                    return await routePlaceSearch.find(
                        kind,
                        route: route,
                        location: locationManager.currentLocation
                    )
                },
                runWorkoutCommand: { command, confirmedSession in
                    await workoutCommands.run(command, confirmedSession: confirmedSession)
                }
            )
            AppDependencyManager.shared.add(dependency: siriActions)
            bicinoSiriActions = siriActions
        }
        
        return true
    }

    /// One account route library round when the signed-in server supports it.
    func syncAccountRouteLibrary() {
        guard social.capabilities.routeLibrary, social.session.state == .signedIn,
              let owner = social.session.verifiedAccountUID else { return }
        Task { [routeLibrarySync] in await routeLibrarySync.sync(owner: owner) }
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        rideDiagnosticsRecorder.recordApplicationLifecycle(
            "app_active",
            state: "active"
        )
        coordinator.applicationDidBecomeActive()
        setApplicationActive(true)
        syncAccountRouteLibrary()
    }
    
    func applicationDidEnterBackground(_ application: UIApplication) {
        rideDiagnosticsRecorder.recordApplicationLifecycle(
            "app_backgrounded",
            state: "background"
        )
        rideDiagnosticsRecorder.flush()
        coordinator.setViewingMap(false)
        setApplicationActive(false)
        print("App entered background - navigation continues")
    }

    /// Strava shows "Bicino One" for a ride only when a Bicino took part, so
    /// note when one is connected and has proved it is the rider's own, and
    /// about once a minute while that lasts.
    private func bindStravaRideUpload(to bleManager: BLEManager) {
        let upload = stravaRideUpload
        Publishers.CombineLatest(bleManager.$isNavigationReady, bleManager.$firmwareTarget)
            .map { ready, target in ready ? target : "" }
            .removeDuplicates()
            .map { target -> AnyPublisher<String, Never> in
                guard !target.isEmpty else { return Empty().eraseToAnyPublisher() }
                return Timer.publish(every: 60, on: .main, in: .common).autoconnect()
                    .map { _ in target }.prepend(target).eraseToAnyPublisher()
            }
            .switchToLatest()
            .sink { [weak upload] target in upload?.noteBicinoConnected(firmwareTarget: target) }
            .store(in: &cancellables)
        // Health and the upload record open again when the phone is unlocked.
        NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .sink { [weak upload] _ in upload?.activate() }
            .store(in: &cancellables)
        // A ride that just ended is in Health a moment later.
        workoutSessionCoordinator.store.$presentation.map(\.isWorkoutActive).removeDuplicates()
            .filter { !$0 }.dropFirst()
            .delay(for: .seconds(20), scheduler: DispatchQueue.main)
            .sink { [weak upload] _ in upload?.activate() }
            .store(in: &cancellables)
    }

    func setApplicationActive(_ isActive: Bool) {
        DiagnosticsBrokerClient.shared.setActive(isActive)
        coordinator.setApplicationActive(isActive)
        if isActive { stravaRideUpload.activate() }
        if isActive {
            if social.deletion.pending != nil {
                Task { [social] in await social.recoverDeletion() }
            }
            // SwiftUI can publish its phase before UIKit commits applicationState.
            DispatchQueue.main.async {
                DiagnosticsCollectionCoordinator.shared.resumeIfPossible()
            }
        }
        if #available(iOS 17.0, *),
           let controller =
               workoutLiveActivityController
                as? WorkoutLiveActivityController {
            controller.setApplicationForeground(isActive)
        }
    }
    
    func applicationWillEnterForeground(_ application: UIApplication) {
        rideDiagnosticsRecorder.recordApplicationLifecycle(
            "app_foregrounding",
            state: "foregrounding"
        )
        print("App entering foreground")
    }

    func applicationWillTerminate(_ application: UIApplication) {
        rideDiagnosticsRecorder.recordApplicationLifecycle(
            "app_terminating",
            state: "terminating"
        )
        rideDiagnosticsRecorder.flush()
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if identifier == DurableMapDownloadCoordinator.sessionIdentifier {
            DurableMapDownloadCoordinator.shared.handleEvents(completionHandler: completionHandler)
            return
        }
        guard identifier == BackgroundMapUploadCoordinator.sessionIdentifier else {
            completionHandler()
            return
        }
        BackgroundMapUploadCoordinator.shared.handleEvents(
            completionHandler: completionHandler
        )
    }
}
