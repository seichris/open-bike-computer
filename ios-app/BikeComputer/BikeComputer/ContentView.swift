//
//  ContentView.swift
//  BikeComputer
//
//  Main view for the Bike Computer app
//

import SwiftUI
import MapKit
import UIKit

private enum ContentSheetDestination: Identifiable, Equatable {
    case settings
    case savedMapsSettings
    case navigationFirmwareUpdate(NavigationFirmwarePrompt)
    case socialLink
    case socialProfile
    case offlineRoutes
    case savePlannedRoute(OfflineRouteSaveDraft)
    case saveCreatedRoute(OfflineRouteSaveDraft)
    /// A GPX file another app opened in Bicino ("Open in Bicino").
    case importOpenedGPX(OfflineRouteSaveDraft)
    case openedGPXFailure(String)
    case bikeComputerSetup
    case sensorSettings
    case workoutDashboard
    case rideMetrics
    case deviceIntroduction(deviceID: String)
    case nearbyBicino(peripheralIdentifier: UUID)

    var id: String {
        switch self {
        case .socialLink: return "social-link"
        case .socialProfile: return "social-profile"
        case .settings: return "settings"
        case .savedMapsSettings: return "saved-maps-settings"
        case .navigationFirmwareUpdate: return "navigation-firmware-update"
        case .offlineRoutes: return "offline-routes"
        case .savePlannedRoute(let draft): return "save-route:\(draft.id.uuidString)"
        case .saveCreatedRoute(let draft): return "save-created-route:\(draft.id.uuidString)"
        case .importOpenedGPX(let draft): return "import-opened-gpx:\(draft.id.uuidString)"
        case .openedGPXFailure(let message): return "opened-gpx-failure:\(message)"
        case .bikeComputerSetup: return "bike-computer-setup"
        case .sensorSettings: return "sensor-settings"
        case .workoutDashboard: return "workout-dashboard"
        case .rideMetrics: return "ride-metrics"
        case .deviceIntroduction(let deviceID):
            return "device-introduction:\(deviceID)"
        case .nearbyBicino(let identifier):
            return NearbyBicinoPresentationPolicy.routeID(
                peripheralIdentifier: identifier
            )
        }
    }
}

private enum RoutePlanningPurpose {
    case navigate
    case saveOffline
}

private struct RideMetricsCompactDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? {
        RideSheetLayoutPolicy.compactHeight(
            isAccessibilitySize: context.dynamicTypeSize.isAccessibilitySize,
            maximumHeight: context.maxDetentValue
        )
    }
}

private extension PresentationDetent {
    static var rideMetricsCompact: PresentationDetent {
        .custom(RideMetricsCompactDetent.self)
    }
}

private struct SavedRoutePhotoWarmupKey: Equatable {
    let identities: Set<WatchRouteIdentityV1>?
    let layout: SettingsCollectionLayout
    let isActive: Bool
}

struct ContentView: View {
    @EnvironmentObject private var social: SocialCoordinator
    @State private var showsOfflineTerrain = false
    @State private var bikeLanesTileSource = BikeLanesTileSource.make()
    
    // MARK: - State
    
    @StateObject private var coordinator: BikeComputerCoordinator
    @StateObject private var mapViewControlState: MapViewControlState
    @StateObject private var onlinePlaces = OnlinePOISearchSession()
    /// Create a Route on this map, in place of destination search.
    @StateObject private var routeCreation: RouteCreationSession
    @StateObject private var offlineMapManager: OfflineMapManager
    @StateObject private var watchAvailability: WorkoutWatchAvailabilityMonitor
    @ObservedObject private var firmwareUpdateManager: FirmwareUpdateManager
    @ObservedObject private var routeLibrary: PhoneRouteLibrary
    @ObservedObject private var stravaIntegrationCoordinator:
        StravaIntegrationCoordinator
    @ObservedObject private var workoutStore: WorkoutMetricsStore
    @ObservedObject private var liveActivityDiagnostics:
        WorkoutLiveActivityDiagnosticStore
    @ObservedObject private var rideDiagnosticsRecorder:
        RideDiagnosticsRecorder
    @ObservedObject private var cyclingSensorStore:
        CyclingSensorStore
    @ObservedObject private var cyclingSensorDetectionCoordinator:
        CyclingSensorDetectionCoordinator
    @ObservedObject private var rideDetectionSettingsStore:
        RideDetectionSettingsStore
    @ObservedObject private var rideAutomationCoordinator:
        RideAutomationCoordinator
    @ObservedObject private var workoutSessionCoordinator: WorkoutSessionCoordinator
    private let onApplicationActiveChange: (Bool) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @AppStorage(SettingsCollectionLayout.preferenceKey) private var savedRoutePhotoLayout: SettingsCollectionLayout = .grid
    @State private var savedRoutePhotoIdentities: Set<WatchRouteIdentityV1>?
    
    @State private var sourceAddress = ""
    @State private var destinationAddress = ""
    @State private var mapPreview: MainMapPreview?
    private var savedRouteMapPreview: SavedRouteMapPreview? {
        guard case .route(let route) = mapPreview else { return nil }
        return route
    }
    private var visibleRideMapPreview: RideMapPreview? {
        guard case .ride(let ride) = mapPreview,
              mapPreview?.isVisible(isBlocked: savedRoutePreviewIsBlocked) == true else { return nil }
        return ride
    }
    private var previewLayoutID: String? {
        visibleRideMapPreview?.id ?? visibleSavedRouteMapPreview?.layoutIdentity
    }
    @State private var savedRoutePreviewBottomHeight: CGFloat?
    @State private var plannedRouteSaveFeedback: String?
    @State private var presentedSheet: ContentSheetDestination?
    @State private var queuedSheetAfterDismiss:
        ContentSheetDestination?
    @State private var activeSheetDestination: ContentSheetDestination?
    @State private var isSheetDismissalInFlight = false
    @State private var shouldBeginMapSetupAfterSheetDismissal = false
    @State private var observedPairingCompletionGeneration: UInt64
    @State private var rideMetricsDetent = PresentationDetent.rideMetricsCompact
    @State private var workoutSegmentToast: WorkoutCompletedSegmentV1?
    @State private var observedWorkoutSegmentIndex: UInt32?
    @State private var isSearchPanelExpanded = false
    @State private var routePlanningPurpose: RoutePlanningPurpose = .navigate
    @State private var pendingFavoriteDestination: SavedDestination?
    @State private var routeSearchInitialDestination: SavedDestination?
    @State private var pendingRouteSearchAfterSheetDismissal: SavedDestination?
    @State private var hasPendingRouteSearchAfterSheetDismissal = false
    @State private var hasPendingRouteCreationAfterSheetDismissal = false
    @State private var isRouteCreatorExpanded = true
    /// Where the Create a Route panel is on screen.
    @State private var routeCreatorPanelFrame: CGRect?
    @State private var routeCreationPolylines = RouteCreationPolylineCache()
    @State private var dismissedOfflineMapOnboarding = false
    @State private var confirmedDeviceMapMissing = false
    @State private var confirmedMapSwitchKey: String?
    @State private var dismissedMapSwitchKey: String?
    /// The saved route whose card no longer holds back the prompts about the
    /// Bicino's map: the rider tapped Start on it.
    @State private var devicePromptReleasedSavedRoute: WatchRouteIdentityV1?
    @State private var isOfflineMapOnboardingStatePrepared = false
    @State private var isAwaitingFirstRunLocationDecision = false
    @State private var hasPendingBicinoSetupAppLink = false
    // Preserve the original key so users who completed the previous first-run
    // flow are not shown a new welcome after updating.
    @AppStorage("offlineMapOnboarding.firstRunCompleted.v1")
    private var hasCompletedFirstRunWelcome = false
    @AppStorage("offlineMapOnboarding.locationStepCompleted.v1")
    private var hasCompletedFirstRunLocationStep = false
    @AppStorage("offlineMapOnboarding.locationStepMigrationCompleted.v1")
    private var hasMigratedFirstRunLocationStep = false
    @AppStorage("bikeComputerOnboarding.prefersIPhoneOnly.v1")
    private var prefersIPhoneOnly = false
    @AppStorage("bikeComputerOnboarding.deviceIntroduction.v1")
    private var introducedDeviceTokens = ""
    @AppStorage(IPhoneMapAppearance.existingInstallOnboardingKey)
    private var hasMigratedExistingInstallOnboarding = false
    @AppStorage(IPhoneMapAppearance.baseStyleDefaultsKey)
    private var iPhoneMapBaseStyleRawValue =
        IPhoneMapAppearance.defaultValue.baseStyle.rawValue
    @AppStorage(IPhoneMapAppearance.realisticElevationDefaultsKey)
    private var usesRealisticMapElevation =
        IPhoneMapAppearance.defaultValue.usesRealisticElevation
    @AppStorage(IPhoneMapAppearance.bikeLanesDefaultsKey)
    private var showsBikeLanes = true
    // Shared with the bike computer's map screens; BLEManager migrates and sends it.
    @AppStorage(FriendMarkerScale.defaultsKey)
    private var friendMarkerScale = FriendMarkerScale.normal.rawValue
    @State private var offlineMapSelectionWidth: CGFloat?
    @State private var offlineMapSelectionHeight: CGFloat?
    @State private var offlineMapSelectionCenterY: CGFloat?
    @State private var offlineMapSelectionDragStartFrame: CGRect?

    @MainActor
    init(
        workoutSessionCoordinator: WorkoutSessionCoordinator,
        cyclingSensorStore: CyclingSensorStore? = nil,
        cyclingSensorDetectionCoordinator:
            CyclingSensorDetectionCoordinator? = nil,
        coordinator: BikeComputerCoordinator? = nil,
        rideDetectionSettingsStore: RideDetectionSettingsStore? = nil,
        rideAutomationCoordinator: RideAutomationCoordinator? = nil,
        watchAvailability: WorkoutWatchAvailabilityMonitor? = nil,
        routeLibrary: PhoneRouteLibrary? = nil,
        bicinoServiceSession: BicinoServiceSession? = nil,
        stravaIntegrationCoordinator:
            StravaIntegrationCoordinator? = nil,
        liveActivityDiagnostics:
            WorkoutLiveActivityDiagnosticStore? = nil,
        rideDiagnosticsRecorder: RideDiagnosticsRecorder? = nil,
        onApplicationActiveChange:
            @escaping (Bool) -> Void = { _ in }
    ) {
        let liveActivityDiagnostics = liveActivityDiagnostics
            ?? WorkoutLiveActivityDiagnosticStore()
        let rideDiagnosticsRecorder = rideDiagnosticsRecorder
            ?? RideDiagnosticsRecorder()
        let cyclingSensorStore =
            cyclingSensorStore ?? CyclingSensorStore()
        let cyclingSensorDetectionCoordinator =
            cyclingSensorDetectionCoordinator
            ?? CyclingSensorDetectionCoordinator(
                sensorStore: cyclingSensorStore
            )
        let rideDetectionSettingsStore =
            rideDetectionSettingsStore ?? RideDetectionSettingsStore()
        let coordinator = coordinator ?? BikeComputerCoordinator(
            destinationStore: SavedDestinationStore(),
            workoutMetricsStore: workoutSessionCoordinator.store,
            rideDetectionSettingsStore: rideDetectionSettingsStore
        )
        let watchAvailability = watchAvailability
            ?? WorkoutWatchAvailabilityMonitor(
                heartRateZoneDefaults: .standard,
                rideDetectionSettingsStore: rideDetectionSettingsStore
            )
        let routeLibrary = routeLibrary ?? PhoneRouteLibrary(
            connectivity: PhoneWatchConnectivityCoordinator()
        )
        let bicinoServiceSession = bicinoServiceSession ??
            BicinoServiceSession()
        let stravaIntegrationCoordinator =
            stravaIntegrationCoordinator ?? StravaIntegrationCoordinator(
                client: StravaIntegrationClient(
                    serviceSession: bicinoServiceSession,
                    expectedCallbackScheme: BicinoURLSchemeConfig.current
                ),
                routeLibrary: routeLibrary,
                callbackScheme: BicinoURLSchemeConfig.current
            )
        let rideAutomationCoordinator =
            rideAutomationCoordinator ?? RideAutomationCoordinator(
                bleManager: coordinator.bleManager,
                workoutManager: workoutSessionCoordinator,
                settingsStore: rideDetectionSettingsStore,
                watchAvailability: watchAvailability
            )
        coordinator.bleManager.onWorkoutStartRequest = {
            Task { @MainActor [weak workoutSessionCoordinator] in
                workoutSessionCoordinator?.requestStart()
            }
        }
        self.workoutSessionCoordinator = workoutSessionCoordinator
        self.onApplicationActiveChange = onApplicationActiveChange
        cyclingSensorDetectionCoordinator.bind(
            to: workoutSessionCoordinator.store
        )
        _cyclingSensorStore = ObservedObject(
            wrappedValue: cyclingSensorStore
        )
        _cyclingSensorDetectionCoordinator = ObservedObject(
            wrappedValue: cyclingSensorDetectionCoordinator
        )
        _rideDetectionSettingsStore = ObservedObject(
            wrappedValue: rideDetectionSettingsStore
        )
        _rideAutomationCoordinator = ObservedObject(
            wrappedValue: rideAutomationCoordinator
        )
        _watchAvailability = StateObject(wrappedValue: watchAvailability)
        _firmwareUpdateManager = ObservedObject(
            wrappedValue: coordinator.firmwareUpdateManager
        )
        _routeLibrary = ObservedObject(wrappedValue: routeLibrary)
        _stravaIntegrationCoordinator = ObservedObject(
            wrappedValue: stravaIntegrationCoordinator
        )
        _workoutStore = ObservedObject(
            wrappedValue: workoutSessionCoordinator.store
        )
        _liveActivityDiagnostics = ObservedObject(
            wrappedValue: liveActivityDiagnostics
        )
        _rideDiagnosticsRecorder = ObservedObject(
            wrappedValue: rideDiagnosticsRecorder
        )
        _coordinator = StateObject(
            wrappedValue: coordinator
        )
        _observedPairingCompletionGeneration = State(
            initialValue: coordinator.bleManager.completedPairingGeneration
        )
        _mapViewControlState = StateObject(
            wrappedValue: MapViewControlState()
        )
        _routeCreation = StateObject(
            wrappedValue: RouteCreationSession(
                planner: MultiStopRoutePlanner(
                    bicycleRoutes: BicinoBicycleRouteService(
                        transport: BicycleRouteClient(serviceSession: bicinoServiceSession)
                    )
                ),
                namePlace: { await RouteDroppedPinNamer.name(for: $0) }
            )
        )
        _offlineMapManager = StateObject(
            wrappedValue: OfflineMapManager(
                bicinoServiceSession: bicinoServiceSession,
                diagnosticsRecorder: rideDiagnosticsRecorder
            )
        )
    }
    
    var body: some View {
        GeometryReader { proxy in
            ZStack {
                let selectionFrame = offlineMapSelectionFrame(in: proxy.size)
                let isCompactHeight = proxy.size.height < 600

                mapView(
                    selectionFrame: offlineMapManager.isMapAreaSelectionActive
                        ? selectionFrame
                        : nil,
                    routePlanningBottomPadding:
                        mapRoutePlanningBottomPadding(in: proxy),
                    savedRoutePreviewBottomPadding:
                        savedRoutePreviewBottomHeight.map {
                            $0 + proxy.safeAreaInsets.bottom + 12
                        },
                    routeCreationBottomPadding:
                        routeCreationBottomPadding(in: proxy)
                )
                    .ignoresSafeArea()

                if offlineMapManager.isMapAreaSelectionActive {
                    offlineMapSelectionOverlay(selectionFrame: selectionFrame)
                }

                VStack(spacing: 0) {
                    if showsRouteCreatorBesideMap, isRouteCreatorSearching {
                        // The keyboard leaves no height for both in landscape.
                        Color.clear.frame(height: 8)
                    } else {
                        topOverlay
                    }

                    if workoutStore.presentation.isWorkoutActive,
                       let issue =
                           liveActivityDiagnostics.issueMessage {
                        liveActivityDiagnosticBanner(issue)
                            .padding(.horizontal, 14)
                            .padding(.top, 8)
                    }

                    if coordinator.isNavigating {
                        navigationInstructionBanner(
                            isCompactHeight: isCompactHeight
                        )
                            .padding(.horizontal, 14)
                            .padding(.top, 8)
                    }

                    if coordinator.isNavigating,
                       let notice = coordinator.activeRouteNotice {
                        activeRouteNoticeBanner(notice)
                            .padding(.horizontal, 14)
                            .padding(.top, 6)
                    }

                    if rideAutomationCoordinator.startPrompt != nil {
                        rideDetectionStartPrompt
                            .padding(.horizontal, 14)
                            .padding(.top, 8)
                    }

                    if let error = rideAutomationCoordinator.lastError {
                        rideDetectionErrorBanner(error)
                            .padding(.horizontal, 14)
                            .padding(.top, 8)
                    }

                    if !offlineMapManager.isMapAreaSelectionActive,
                       shouldShowWorkoutRecoveryStatus {
                        WorkoutRecordingStatusView(
                            coordinator: workoutSessionCoordinator,
                            store: workoutStore
                        )
                        .padding(.horizontal, 14)
                        .padding(.top, 8)
                    } else if !offlineMapManager.isMapAreaSelectionActive,
                       shouldShowWorkoutStatusCard {
                        WorkoutCompactCard(
                            store: workoutStore,
                            watchAvailability: watchAvailability,
                            onStart: { anchor in
                                workoutSessionCoordinator.requestStart(recorderChoiceAnchor: anchor)
                            },
                            onOpen: {
                                presentedSheet = .workoutDashboard
                            }
                        )
                        .padding(.horizontal, 14)
                        .padding(.top, 8)
                    }

                    Spacer()

                    if showsSupplementaryMapChrome, !showsRouteCreatorBesideMap {
                        HStack {
                            Spacer()
                            mapControlCluster
                        }
                        .padding(.trailing, 12)
                        .padding(
                            .bottom,
                            mapControlsBottomPadding(in: proxy)
                        )
                        .animation(
                            .easeInOut(duration: 0.25),
                            value: rideMetricsDetent
                        )
                        .animation(
                            .easeInOut(duration: 0.25),
                            value: presentedSheet
                        )
                        .zIndex(10)
                    }

                    bottomOverlay(
                        maxHeight: proxy.size.height * 0.68,
                        isCompactHeight: isCompactHeight
                    )
                    .background {
                        GeometryReader { layout in
                            Color.clear.preference(
                                key: SavedRoutePreviewLayoutKey.self,
                                value: previewLayoutID.map {
                                    SavedRoutePreviewLayout(
                                        identity: $0,
                                        height: layout.size.height
                                    )
                                }
                            )
                        }
                    }
                }
                // A child wider than the screen would otherwise widen this
                // stack and push the map control rail past the right edge.
                .frame(maxWidth: proxy.size.width)
                .ignoresSafeArea(.container, edges: .bottom)

                if showsSupplementaryMapChrome &&
                    coordinator.bleManager.deviceSoundsEnabled &&
                    coordinator.bleManager.supportsDeviceSounds &&
                    !offlineMapManager.isMapAreaSelectionActive &&
                    visibleOfflineMapOnboardingStep == nil {
                    DeviceSoundMapButton(bleManager: coordinator.bleManager)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        .padding(.trailing, 16)
                        .zIndex(9)
                }

                if let onboardingStep = visibleOfflineMapOnboardingStep {
                    Color.black.opacity(0.18)
                        .ignoresSafeArea()

                    OfflineMapOnboardingView(
                        manager: offlineMapManager,
                        step: onboardingStep,
                        location: coordinator.currentLocation,
                        locationAuthorizationStatus:
                            coordinator.locationAuthorizationStatus,
                        onAddBicino: beginFirstRunBicinoSetup,
                        onUseIPhone: continueFirstRunWithIPhone,
                        onRequestLocation:
                            completeFirstRunLocationStepAndRequestAccess,
                        onChooseArea: beginOnboardingMapSelection,
                        onClose: {
                            dismissOfflineMapOnboarding(step: onboardingStep)
                        }
                    )
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                    .zIndex(20)
                } else if shouldShowMapSwitchPrompt,
                          case .switchMap(let map) = deviceMapAssistance {
                    Color.black.opacity(0.18)
                        .ignoresSafeArea()
                    InstalledMapSwitchPrompt(
                        mapName: map.name,
                        onCancel: { dismissedMapSwitchKey = mapSwitchPromptKey },
                        onOpenSavedMaps: {
                            dismissedMapSwitchKey = mapSwitchPromptKey
                            presentedSheet = .savedMapsSettings
                        }
                    )
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                    .zIndex(20)
                }

                if let workoutSegmentToast,
                   presentedSheet != .workoutDashboard {
                    VStack {
                        workoutSegmentToastView(workoutSegmentToast)
                            .padding(.horizontal, 14)
                            .padding(.top, 8)
                        Spacer()
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(30)
                }
            }
            .navigationFirmwareWarning(
                isPresented: navigationFirmwareAlert,
                prompt: coordinator.navigationFirmwarePrompt
            ) { prompt in
                guard coordinator.isNavigating,
                      prompt.reviewUpdate(on: coordinator.bleManager,
                                          using: firmwareUpdateManager) else { return }
                presentedSheet = .navigationFirmwareUpdate(prompt)
            }
            .alert("Navigation Error", isPresented: $coordinator.alert.isShowing) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(coordinator.alert.message)
            }
            .sheet(
                item: $presentedSheet,
                onDismiss: handleSheetDismissal
            ) { destination in
                presentedSheetContent(for: destination)
            }
        }
        .environment(\.workoutSessionCoordinator, workoutSessionCoordinator)
        .onChange(of: coordinator.selectedRouteAlternativeID) { _ in
            plannedRouteSaveFeedback = nil
        }
        .onPreferenceChange(SavedRoutePreviewLayoutKey.self) { layout in
            Task { @MainActor in updateSavedRoutePreviewLayout(layout) }
        }
        .onReceive(routeLibrary.$offlineNavigationRoutes) { routes in
            reconcileSavedRoutePreview(with: routes)
            coordinator.reconcileOfflineNavigation(with: routes)
            let identities = Set(routes.map {
                WatchRouteIdentityV1(routeID: $0.id, revision: $0.revision, contentHash: $0.contentHash)
            })
            if savedRoutePhotoIdentities != identities {
                savedRoutePhotoIdentities = identities
                SavedRoutePhotos.store.retain(only: identities)
            }
        }
        .task(id: SavedRoutePhotoWarmupKey(
            identities: savedRoutePhotoIdentities,
            layout: savedRoutePhotoLayout,
            isActive: scenePhase == .active
        ), priority: .utility) {
            guard scenePhase == .active, let identities = savedRoutePhotoIdentities, !identities.isEmpty else { return }
            let kind: SavedRoutePhotoKind = savedRoutePhotoLayout == .grid ? .grid : .thumbnail
            // Stay one request ahead so an on-screen row or detail sheet
            // can use the other render slot.
            for route in routeLibrary.offlineNavigationRoutes {
                guard !Task.isCancelled else { return }
                if let request = routeLibrary.photoGeometryRequest(for: route) {
                    await SavedRoutePhotos.store.prepareThumbnail(request, kind: kind)
                }
            }
        }
        .onChange(of: savedRoutePreviewIsBlocked) { isBlocked in
            if isBlocked { clearSavedRoutePreview() }
        }
        .onChange(of: isSearchPanelExpanded) { isExpanded in
            if isExpanded { clearSavedRoutePreview() }
            else {
                routeSearchInitialDestination = nil
                onlinePlaces.clear()
            }
        }
        .onDisappear { onlinePlaces.clear() }
        // The held preview, not its card: an expired Strava route loses its
        // card first, and the workout controls return when it is removed.
        .onChange(of: mapPreview?.id) { identity in
            devicePromptReleasedSavedRoute = nil
            if identity == nil { synchronizeRideMetricsSheet() }
        }
        .onChange(of: routeCreation.isActive) { isActive in
            routeCreatorPanelFrame = nil
            if !isActive { synchronizeRideMetricsSheet() }
        }
        .onPreferenceChange(RouteCreatorPanelFrameKey.self) { frame in
            Task { @MainActor in
                guard routeCreation.isActive, let frame, frame.minY.isFinite, frame.maxX.isFinite,
                      routeCreatorPanelFrame != frame else { return }
                routeCreatorPanelFrame = frame
            }
        }
        .task {
#if DEBUG
            await runSavedRouteDetourAcceptanceIfRequested()
#endif
        }
        .onAppear {
            reconcileIPhoneOnlyPreference()
            onApplicationActiveChange(scenePhase == .active)
            social.friendLive.setApplicationActive(scenePhase == .active)
            migrateExistingInstallOnboardingIfNeeded()
            isOfflineMapOnboardingStatePrepared = true
            watchAvailability.activate()
            coordinator.setViewingMap(scenePhase == .active)
            updateIdleTimer()
            coordinator.applicationDidBecomeActive()
            workoutSessionCoordinator.refreshFreshness()
            observedWorkoutSegmentIndex = currentWorkoutSegment?.index
            offlineMapManager.resumePendingMapJobIfNeeded(bleManager: coordinator.bleManager)
            routeLibrary.reload()
            stravaIntegrationCoordinator.activate()
            synchronizeRideMetricsSheet()
            presentNearbyBicinoIfEligible()
            presentPendingBicinoSetupAppLinkIfEligible()
        }
        .onOpenURL { url in
            if OpenedGPXFile.isGPX(url) { presentOpenedGPX(url); return }
            if social.session.handleURL(url) { return }
            if social.handleLink(url) { presentedSheet = .socialLink; return }
            if BicinoAppLinkPolicy.isDeviceConnectionLink(url) {
                hasPendingBicinoSetupAppLink = true
                presentPendingBicinoSetupAppLinkIfEligible()
            } else if !stravaIntegrationCoordinator.handleOpenURL(url) {
                offlineMapManager.handleShareURL(url)
            }
        }
        .alert(
            "Add Shared Map?",
            isPresented: Binding(
                get: { offlineMapManager.pendingSharePreview != nil },
                set: { if !$0 { offlineMapManager.dismissPendingShare() } }
            )
        ) {
            Button(
                offlineMapManager.pendingSharePreview.map {
                    offlineMapManager.catalogAvailability(for: $0).claimActionTitle
                } ?? String(localized: "Add Map")
            ) {
                offlineMapManager.claimPendingShare(
                    deviceStreamTrust: coordinator.bleManager.mapTransferStreamTrust
                )
            }
            Button("Cancel", role: .cancel) {
                offlineMapManager.dismissPendingShare()
            }
        } message: {
            if let preview = offlineMapManager.pendingSharePreview {
                let availability = offlineMapManager.catalogAvailability(for: preview)
                let summary =
                    "\(preview.title) · \(preview.features.joined(separator: ", ")) · " +
                    ByteCountFormatter.string(
                        fromByteCount: preview.approximateBytes,
                        countStyle: .file
                    )
                Text(
                    [summary, availability.statusText]
                        .compactMap { $0 }
                        .joined(separator: "\n")
                )
            }
        }
        .onChange(of: presentedSheet) { destination in
            if let destination {
                activeSheetDestination = destination
                isSheetDismissalInFlight = false
            } else if activeSheetDestination != nil {
                isSheetDismissalInFlight = true
            }
        }
        .onChange(of: scenePhase) { newValue in
            if newValue != .active { onlinePlaces.clear() }
            onApplicationActiveChange(newValue == .active)
            social.friendLive.setApplicationActive(newValue == .active)
            coordinator.setViewingMap(newValue == .active)
            updateIdleTimer(for: newValue)
            guard newValue == .active else { return }
            coordinator.applicationDidBecomeActive()
            workoutSessionCoordinator.refreshFreshness()
            synchronizeRideMetricsSheet(for: newValue)
            offlineMapManager.resumePendingMapJobIfNeeded(bleManager: coordinator.bleManager)
            routeLibrary.reload()
            stravaIntegrationCoordinator.activate()
            presentNearbyBicinoIfEligible()
            presentPendingBicinoSetupAppLinkIfEligible()
        }
        .onChange(of: coordinator.routeCalculation.isCalculating) { isCalculating in
            // A route planned elsewhere, such as from Siri, replaces it.
            if isCalculating, routeCreation.isActive { routeCreation.end() }
        }
        .onChange(of: coordinator.isNavigating) { isNavigating in
            if isNavigating, routeCreation.isActive { routeCreation.end() }
            updateIdleTimer()
            synchronizeRideMetricsSheet()
        }
        .onChange(of: workoutStore.shouldMaintainWorkoutServices) { _ in
            updateIdleTimer()
        }
        .onChange(of: workoutStore.presentation.isWorkoutActive) { _ in
            synchronizeRideMetricsSheet()
        }
        .onChange(of: currentWorkoutSegment?.index) { index in
            guard let index,
                  index != observedWorkoutSegmentIndex else {
                observedWorkoutSegmentIndex = index
                return
            }
            observedWorkoutSegmentIndex = index
            guard scenePhase == .active,
                  presentedSheet != .workoutDashboard,
                  workoutStore.presentation.isWorkoutActive,
                  let segment = currentWorkoutSegment else {
                workoutSegmentToast = nil
                return
            }
            UINotificationFeedbackGenerator()
                .notificationOccurred(.success)
            withAnimation {
                workoutSegmentToast = segment
            }
        }
        .onDisappear {
            coordinator.setViewingMap(false)
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: coordinator.bleManager.isConnected) { _ in
            schedulePendingMapInstallResume()
            presentNearbyBicinoIfEligible()
        }
        .onChange(of: coordinator.bleManager.isConnecting) { _ in
            presentNearbyBicinoIfEligible()
        }
        .onChange(of: coordinator.bleManager.nearbyBicinoCandidate) {
            candidate in
            if candidate == nil,
               case .nearbyBicino = presentedSheet {
                presentedSheet = nil
                return
            }
            presentNearbyBicinoIfEligible()
        }
        .onChange(of: coordinator.bleManager.knownDevices.count) { _ in
            reconcileIPhoneOnlyPreference()
            presentNearbyBicinoIfEligible()
        }
        .onChange(of: coordinator.locationAuthorizationStatus) { status in
            if coordinator.isLocationAuthorized {
                hasCompletedFirstRunLocationStep = true
            }
            guard status != .notDetermined else { return }
            isAwaitingFirstRunLocationDecision = false
            presentNearbyBicinoIfEligible()
        }
        .onChange(of: visibleOfflineMapOnboardingStep) { step in
            if step == nil {
                presentNearbyBicinoIfEligible()
            }
        }
        .onChange(of: coordinator.bleManager.isNavigationReady) { _ in
            schedulePendingMapInstallResume()
            if coordinator.bleManager.isNavigationReady {
                if presentedSheet == .bikeComputerSetup {
                    presentedSheet = nil
                }
            }
        }
        .onChange(of: coordinator.bleManager.completedPairingGeneration) {
            generation in
            presentDeviceIntroductionAfterPairing(generation: generation)
        }
        .onChange(of: offlineMapManager.isMapAreaSelectionActive) { isActive in
            if isActive {
                if routeCreation.isActive { routeCreation.end() }
                if presentedSheet == .settings || presentedSheet == .savedMapsSettings {
                    presentedSheet = nil
                }
                offlineMapSelectionWidth = nil
                offlineMapSelectionHeight = nil
                offlineMapSelectionCenterY = nil
            } else {
                offlineMapSelectionDragStartFrame = nil
                presentNearbyBicinoIfEligible()
            }
        }
        .task(id: deviceMapMissingCandidate) {
            guard deviceMapMissingCandidate else {
                confirmedDeviceMapMissing = false
                return
            }

            do {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            } catch {
                return
            }

            guard deviceMapMissingCandidate else { return }
            confirmedDeviceMapMissing = true
        }
        .task(id: mapSwitchPromptKey) {
            confirmedMapSwitchKey = nil
            guard let key = mapSwitchPromptKey else { return }
            do { try await Task.sleep(nanoseconds: 1_000_000_000) }
            catch { return }
            guard !Task.isCancelled, key == mapSwitchPromptKey else { return }
            confirmedMapSwitchKey = key
        }
        .task(id: workoutSegmentToast?.index) {
            guard let index = workoutSegmentToast?.index else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard workoutSegmentToast?.index == index else { return }
            withAnimation {
                workoutSegmentToast = nil
            }
        }
    }

    private var savedRoutePreviewIsBlocked: Bool {
        SavedRouteMapPolicy.content(
            isNavigating: coordinator.isNavigating,
            hasCalculatedRoute: coordinator.currentRoute != nil,
            hasRouteAlternatives: !coordinator.routeAlternatives.isEmpty,
            isCalculating: coordinator.routeCalculation.isCalculating,
            hasSavedRoute: true,
            isOfflineMapSelectionActive: offlineMapManager.isMapAreaSelectionActive
        ) != .savedRoute
    }

    private var visibleSavedRouteMapPreview: SavedRouteMapPreview? {
        guard mapPreview?.isVisible(isBlocked: savedRoutePreviewIsBlocked) == true else { return nil }
        return savedRouteMapPreview
    }

    private var rideMapIsBlocked: Bool { savedRoutePreviewIsBlocked || routeCreation.isActive }

    private func showRideMap(_ track: RideMapTrack) -> Bool {
        guard !rideMapIsBlocked,
              let preview = RideMapPreview(track) else { return false }
        savedRoutePreviewBottomHeight = nil
        mapPreview = .ride(preview)
        isSearchPanelExpanded = false
        presentedSheet = nil
        return true
    }

    private func showSavedRouteMapPreview(_ selection: SavedRouteMapSelection) throws {
        guard !coordinator.isNavigating else { throw SavedRouteMapError.navigationActive }
        guard !savedRoutePreviewIsBlocked else { throw SavedRouteMapError.planningActive }
        let preview = try SavedRouteMapPreviewFactory.make(selection)
        if savedRouteMapPreview?.identity != preview.identity {
            savedRoutePreviewBottomHeight = nil
        }
        if routeCreation.isActive { routeCreation.end() }
        mapPreview = .route(preview)
        isSearchPanelExpanded = false
        // This is deliberately after both the validated read and factory. A
        // failure is shown by the Settings row, without dismissing its sheet.
        presentedSheet = nil
    }

    private func showOfflineRouteFromLibrary(_ selection: SavedRouteMapSelection) throws {
        guard !coordinator.isNavigating else { throw SavedRouteMapError.navigationActive }
        guard !offlineMapManager.isMapAreaSelectionActive else { throw SavedRouteMapError.planningActive }
        let preview = try SavedRouteMapPreviewFactory.make(selection)
        // User explicitly selected an offline route. Do not cancel their online
        // plan until the exact archive and its display geometry were verified.
        coordinator.cancelRoutePlan()
        if routeCreation.isActive { routeCreation.end() }
        savedRoutePreviewBottomHeight = nil
        mapPreview = .route(preview)
        isSearchPanelExpanded = false
        presentedSheet = nil
    }

    private func startOfflineRouteFromLibrary(_ summary: PlannedRouteSummaryV1) throws {
        guard !offlineMapManager.isMapAreaSelectionActive else { throw SavedRouteMapError.planningActive }
        let archive = try routeLibrary.offlineArchive(for: summary)
        try coordinator.startOfflineNavigation(
            archive, stretches: routeLibrary.plannedStretches(for: archive)
        )
        clearSavedRoutePreview()
        isSearchPanelExpanded = false
        presentedSheet = nil
    }

#if DEBUG
    /// DEBUG only: `--saved-route-acceptance-gpx=<file in Documents>` imports
    /// that GPX and starts it as a saved route, for scripted on-device detour
    /// acceptance with simulated location. Release builds never compile it.
    private func runSavedRouteDetourAcceptanceIfRequested() async {
        let prefix = "--saved-route-acceptance-gpx="
        guard let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix(prefix) }) else { return }
        let name = String(argument.dropFirst(prefix.count))
        guard !name.isEmpty, !name.contains("/"),
              let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        do {
            let data = try Data(contentsOf: documents.appendingPathComponent(name))
            let summary = try routeLibrary.importGPX(data, fileName: name)
            print("DETOUR_ACCEPTANCE imported provider=\(summary.providerID) hash=\(summary.contentHash.prefix(12))")
            for _ in 0..<60 where coordinator.currentLocation == nil {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            try startOfflineRouteFromLibrary(summary)
            print("DETOUR_ACCEPTANCE navigating=\(coordinator.isNavigating)")
        } catch {
            print("DETOUR_ACCEPTANCE failed: \(error)")
        }
    }
#endif

    private func startPreviewedOfflineRoute(_ preview: SavedRouteMapPreview) {
        do {
            guard let summary = routeLibrary.routes.first(where: {
                $0.id == preview.identity.routeID && $0.revision == preview.identity.revision &&
                    $0.contentHash == preview.identity.contentHash
            }) else { throw SavedRouteMapError.unavailable(preview.displayName) }
            try startOfflineRouteFromLibrary(summary)
        } catch {
            coordinator.alert.message = error.localizedDescription
            coordinator.alert.isShowing = true
        }
    }

    private func clearSavedRoutePreview() {
        mapPreview = nil
        savedRoutePreviewBottomHeight = nil
    }

    private func updateSavedRoutePreviewLayout(_ layout: SavedRoutePreviewLayout?) {
        guard let layout,
              layout.identity == previewLayoutID,
              layout.height > 0,
              savedRoutePreviewBottomHeight != layout.height else { return }
        savedRoutePreviewBottomHeight = layout.height
    }

    private func reconcileSavedRoutePreview(with routes: [PlannedRouteSummaryV1]) {
        guard let preview = savedRouteMapPreview else { return }
        let identities = routes.map {
            WatchRouteIdentityV1(routeID: $0.id, revision: $0.revision, contentHash: $0.contentHash)
        }
        guard SavedRouteMapPolicy.shouldRetain(
            preview.identity,
            installedIdentities: identities,
            deleteAfter: preview.deleteAfter,
            now: Date()
        ) else {
            clearSavedRoutePreview()
            return
        }
    }

    private func liveActivityDiagnosticBanner(
        _ message: String
    ) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.orange)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.orange.opacity(0.35), lineWidth: 1)
            }
            .accessibilityIdentifier("liveActivityDiagnostic")
    }

    private var rideDetectionStartPrompt: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Cycling detected", systemImage: "bicycle")
                .font(.headline)
            Text("Start an Outdoor Cycling workout on Apple Watch?")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(
                "Times out in \(rideAutomationCoordinator.promptSecondsRemaining)s"
            )
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            HStack {
                Button("Not Now", role: .cancel) {
                    rideAutomationCoordinator.dismissStartPrompt()
                }
                Spacer()
                Button("Start Ride") {
                    rideAutomationCoordinator.acceptStartPrompt()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
    }

    private func rideDetectionErrorBanner(
        _ error: RideAutomationResult
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(rideDetectionErrorMessage(error))
                .font(.subheadline)
            Spacer()
            Button("Dismiss") {
                rideAutomationCoordinator.dismissError()
            }
            .font(.caption.weight(.semibold))
        }
        .padding(12)
        .foregroundStyle(.orange)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityIdentifier("rideDetectionError")
    }

    private func rideDetectionErrorMessage(
        _ error: RideAutomationResult
    ) -> String {
        switch error {
        case .watchUnavailable:
            return String(localized: "Open Bicino on iPhone and make sure Apple Watch is reachable.")
        case .sessionMismatch:
            return String(localized: "The detected ride no longer matches the active workout.")
        case .rejected:
            return String(localized: "The ride action was not accepted.")
        case .stale:
            return String(localized: "The ride action expired before it could be confirmed.")
        case .none, .accepted:
            return String(localized: "The ride action could not be completed.")
        }
    }

    @ViewBuilder
    private func presentedSheetContent(
        for destination: ContentSheetDestination
    ) -> some View {
        switch destination {
        case .socialProfile:
            NavigationStack { SocialHubView(store: social, routeLibrary: routeLibrary) }
                .environment(\.savedRouteMapAction, SavedRouteMapAction(
                    isNavigationActive: coordinator.isNavigating,
                    show: { selection in try showOfflineRouteFromLibrary(selection) }
                ))
        case .socialLink:
            NavigationStack { SocialLinkView(store: social, routeLibrary: routeLibrary) }
                .environment(\.savedRouteMapAction, SavedRouteMapAction(
                    isNavigationActive: coordinator.isNavigating,
                    show: { selection in try showOfflineRouteFromLibrary(selection) }
                ))
        case .savePlannedRoute(let draft):
            RouteSaveSheet(library: routeLibrary, draft: draft) { result in
                plannedRouteSaveFeedback = result.message
                if routePlanningPurpose == .saveOffline {
                    if let favorite = pendingFavoriteDestination {
                        coordinator.destinationStore.addFavorite(
                            favorite,
                            savedRouteID: result.summary.id
                        )
                    }
                    cancelRoutePlan()
                }
                presentedSheet = nil
            }
            .presentationDetents([.medium, .large])
            .presentationBackgroundInteraction(.disabled)
        case .saveCreatedRoute(let draft):
            RouteSaveSheet(library: routeLibrary, draft: draft) { result in
                // Navigation or a route planned elsewhere may have replaced
                // the route while the sheet was up; it keeps the map then.
                let wasCreating = routeCreation.isActive
                routeCreation.finishSave(result, destinationStore: coordinator.destinationStore)
                if wasCreating {
                    showCreatedRoute(result)
                } else {
                    presentedSheet = nil
                }
            }
            .presentationDetents([.medium, .large])
            .presentationBackgroundInteraction(.disabled)
        case .importOpenedGPX(let draft):
            RouteSaveSheet(library: routeLibrary, draft: draft) { _ in
                // Land in Saved Routes, where the new route is listed with
                // its map preview and Watch status.
                openOfflineRoutes()
            }
            .presentationDetents([.medium, .large])
            .presentationBackgroundInteraction(.disabled)
        case .openedGPXFailure(let message):
            OpenedGPXFailureSheet(message: message)
                .presentationDetents([.medium])
        case .offlineRoutes:
            SavedRoutesLibraryView(library: routeLibrary,
                stravaCoordinator: stravaIntegrationCoordinator,
                destinationStore: coordinator.destinationStore,
                onSaveOnlineRoute: openOfflineRouteSearch,
                onCreateRoute: openRouteCreator)
                .environment(\.savedRouteMapAction, SavedRouteMapAction(
                    isNavigationActive: coordinator.isNavigating,
                    show: { selection in try showOfflineRouteFromLibrary(selection) }
                ))
                .presentationDetents([.large])
                .presentationBackgroundInteraction(.disabled)
        case .navigationFirmwareUpdate(let prompt):
            NavigationFirmwareUpdateView(prompt: prompt, manager: firmwareUpdateManager)
                .environmentObject(coordinator.bleManager)
                .presentationDetents([.medium, .large])
                .presentationBackgroundInteraction(.disabled)
        case .settings, .savedMapsSettings:
            SettingsView(
                locationAuthorizationStatus:
                    coordinator.locationAuthorizationStatus,
                locationAccuracyAuthorization:
                    coordinator.locationAccuracyAuthorization,
                currentLocation: coordinator.currentLocation,
                isNavigationActive: coordinator.isNavigating,
                offlineMapManager: offlineMapManager,
                firmwareUpdateManager: firmwareUpdateManager,
                routeLibrary: routeLibrary,
                stravaIntegrationCoordinator:
                    stravaIntegrationCoordinator,
                watchAvailability: watchAvailability,
                cyclingSensorStore: cyclingSensorStore,
                cyclingSensorDetectionCoordinator:
                    cyclingSensorDetectionCoordinator,
                rideDetectionSettingsStore:
                    rideDetectionSettingsStore,
                rideDiagnosticsRecorder: rideDiagnosticsRecorder,
                destinationStore: coordinator.destinationStore,
                onRequestLocationAuthorization: {
                    coordinator.requestLocationAuthorization()
                },
                onSaveOnlineRoute: openOfflineRouteSearch,
                onCreateRoute: openRouteCreator,
                rideMapAction: RideMapAction(isBlocked: rideMapIsBlocked, show: showRideMap),
                opensSavedMaps: destination == .savedMapsSettings,
                onStartTestNavigation: { destination in
                    clearSavedRoutePreview()
                    coordinator.startNavigation(
                        from: .currentLocation,
                        to: .query(destination),
                        transportType: RouteTransportTypes.cycling,
                        isTestMode: true
                    )
                }
            )
            .environment(\.savedRouteMapAction, SavedRouteMapAction(
                isNavigationActive: coordinator.isNavigating,
                show: { selection in try showSavedRouteMapPreview(selection) }
            ))
            .environmentObject(coordinator.bleManager)
            .presentationDetents([.large])
            .presentationBackgroundInteraction(.disabled)

        case .bikeComputerSetup:
            NavigationView {
                BikeComputersSettingsView(
                    sensorStore: cyclingSensorStore,
                    sensorDetectionCoordinator:
                        cyclingSensorDetectionCoordinator,
                    startsBikeComputerDiscoveryOnAppear: true
                )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") {
                                presentedSheet = nil
                            }
                        }
                    }
            }
            .environmentObject(coordinator.bleManager)
            .presentationDetents([.large])
            .presentationBackgroundInteraction(.disabled)

        case .sensorSettings:
            NavigationView {
                BikeComputersSettingsView(
                    sensorStore: cyclingSensorStore,
                    sensorDetectionCoordinator:
                        cyclingSensorDetectionCoordinator,
                    focusSensorsOnAppear: true
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") {
                            presentedSheet = nil
                        }
                    }
                }
            }
            .environmentObject(coordinator.bleManager)
            .presentationDetents([.large])
            .presentationBackgroundInteraction(.disabled)

        case .deviceIntroduction(let deviceID):
            BicinoDeviceIntroductionView(
                bleManager: coordinator.bleManager,
                onComplete: {
                    completeDeviceIntroduction(deviceID: deviceID)
                },
                onChooseMapArea: {
                    shouldBeginMapSetupAfterSheetDismissal = true
                    completeDeviceIntroduction(deviceID: deviceID)
                },
                onOpenDeviceSettings: {
                    queuedSheetAfterDismiss = .settings
                    completeDeviceIntroduction(deviceID: deviceID)
                }
            )
            .presentationDetents([.large])
            .presentationDragIndicator(.hidden)
            .presentationBackgroundInteraction(.disabled)
            .interactiveDismissDisabled()

        case .nearbyBicino(let peripheralIdentifier):
            if let candidate = coordinator.bleManager.nearbyCandidate(
                peripheralIdentifier: peripheralIdentifier
            ) {
                NearbyBicinoSetupSheet(candidate: candidate)
                    .environmentObject(coordinator.bleManager)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.hidden)
                    .presentationBackgroundInteraction(.disabled)
            }

        case .workoutDashboard:
            WorkoutDashboardView(
                store: workoutStore,
                watchAvailability: watchAvailability,
                onStart: { anchor in
                    workoutSessionCoordinator.requestStart(recorderChoiceAnchor: anchor)
                },
                onPause: workoutSessionCoordinator.pause,
                onResume: workoutSessionCoordinator.resume,
                onMarkSegment: workoutSessionCoordinator.markSegment,
                onEndAndSave: workoutSessionCoordinator.endAndSave,
                onDone: workoutSessionCoordinator.resetTerminalPresentation
            )
            .presentationDetents([.large])
            .presentationBackgroundInteraction(.disabled)

        case .rideMetrics:
            Group {
                if coordinator.routeAlternatives.isEmpty ||
                    coordinator.isNavigating {
                    rideMetricsPanel(
                        isCompactHeight: false,
                        isSheetExpanded: rideMetricsDetent == .large
                    )
                } else {
                    rideRoutePlanSheet
                }
            }
            .presentationDetents(
                [.rideMetricsCompact, .large],
                selection: $rideMetricsDetent
            )
            .presentationDragIndicator(.visible)
            .presentationBackground(.regularMaterial)
            .presentationBackgroundInteraction(
                .enabled(upThrough: .rideMetricsCompact)
            )
            .presentationContentInteraction(.resizes)
            .presentationCornerRadius(32)
            .interactiveDismissDisabled()
            .onAppear {
#if DEBUG
                recordWorkoutPresentationCheckpoint(reason: "rideMetricsDidAppear", visible: true)
#endif
            }
            .onDisappear {
#if DEBUG
                recordWorkoutPresentationCheckpoint(reason: "rideMetricsDidDisappear", visible: false)
#endif
            }

        }
    }

    private func synchronizeRideMetricsSheet(for phase: ScenePhase? = nil) {
#if DEBUG
        defer { recordWorkoutPresentationCheckpoint(reason: "synchronize", phase: phase) }
#endif
        // HealthKit can recover a Watch mirror while this scene is still in
        // the background. Present its controls when UIKit can show the sheet.
        // The iOS 16 onChange closure captures the previous environment, so
        // its activation callback must pass the new phase through explicitly.
        guard (phase ?? scenePhase) == .active else { return }
        if workoutStore.presentation.isWorkoutActive {
            guard presentedSheet == nil,
                  mapPreview == nil,
                  !routeCreation.isActive else { return }
            rideMetricsDetent = .rideMetricsCompact
            presentedSheet = .rideMetrics
        } else if presentedSheet == .rideMetrics {
            presentedSheet = nil
        }
    }

#if DEBUG
    private func recordWorkoutPresentationCheckpoint(
        reason: String,
        visible: Bool? = nil,
        phase: ScenePhase? = nil
    ) {
        let key = "bicino.debug.workoutPresentation.v1"
        let previous = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        let processID = Int(ProcessInfo.processInfo.processIdentifier)
        let previousWasVisible = previous["processID"] as? Int == processID
            && (previous["rideMetricsVisible"] as? Bool ?? false)
        func kind(_ destination: ContentSheetDestination?) -> String {
            guard let destination else { return "none" }
            if destination == .rideMetrics { return "rideMetrics" }
            if destination == .workoutDashboard { return "workoutDashboard" }
            return "other"
        }
        let fields: [String: Any] = [
            "schema": 1,
            "processID": processID,
            "reason": reason,
            "sceneActive": (phase ?? scenePhase) == .active,
            "selectedState": workoutStore.presentation.sessionState.rawValue,
            "selectedConnection": workoutStore.presentation.connectionState.rawValue,
            "selectedIsActive": workoutStore.presentation.isWorkoutActive,
            "selectedOwner": workoutStore.recordingOwner.rawValue,
            "recoveryComplete": workoutSessionCoordinator.recoveryComplete,
            "recordPhase": workoutSessionCoordinator.record?.phase.rawValue ?? "none",
            "presentedSheet": kind(presentedSheet),
            "activeSheet": kind(activeSheetDestination),
            "queuedSheet": kind(queuedSheetAfterDismiss),
            "dismissalInFlight": isSheetDismissalInFlight,
            "savedPreviewReserved": mapPreview != nil,
            "rideMetricsVisible": visible ?? previousWasVisible,
        ]
        let comparable = previous.filter { $0.key != "capturedAt" } as NSDictionary
        let checkpoint = fields as NSDictionary
        guard comparable != checkpoint else { return }
        var persisted = fields
        persisted["capturedAt"] = Date().timeIntervalSince1970
        UserDefaults.standard.set(persisted, forKey: key)
    }
#endif

    private func restoreRideMetricsSheetIfNeeded() {
        guard scenePhase == .active else {
            isSheetDismissalInFlight = false
            return
        }
        guard workoutStore.presentation.isWorkoutActive,
              mapPreview == nil,
              !routeCreation.isActive else {
            isSheetDismissalInFlight = false
            presentNearbyBicinoIfEligible()
            return
        }
        Task { @MainActor in
            await Task.yield()
            guard scenePhase == .active,
                  presentedSheet == nil,
                  mapPreview == nil,
                  !routeCreation.isActive,
                  workoutStore.presentation.isWorkoutActive else {
                isSheetDismissalInFlight = false
                presentNearbyBicinoIfEligible()
                return
            }
            rideMetricsDetent = .rideMetricsCompact
            activeSheetDestination = .rideMetrics
            presentedSheet = .rideMetrics
            isSheetDismissalInFlight = false
        }
    }

    private func handleSheetDismissal() {
        isSheetDismissalInFlight = true
        let dismissedDestination = activeSheetDestination
        activeSheetDestination = nil
        if shouldBeginMapSetupAfterSheetDismissal {
            shouldBeginMapSetupAfterSheetDismissal = false
            queuedSheetAfterDismiss = nil
            isSheetDismissalInFlight = false
            dismissedOfflineMapOnboarding = false
            hasCompletedFirstRunWelcome = true
            if LocationAuthorizationRemediationPolicy.action(
                for: coordinator.locationAuthorizationStatus
            ) == .none {
                beginOnboardingMapSelection()
            }
            return
        }
        if hasPendingRouteSearchAfterSheetDismissal {
            let destination = pendingRouteSearchAfterSheetDismissal
            pendingRouteSearchAfterSheetDismissal = nil
            hasPendingRouteSearchAfterSheetDismissal = false
            queuedSheetAfterDismiss = nil
            isSheetDismissalInFlight = false
            beginOfflineRouteSearch(destination: destination)
            return
        }
        if hasPendingRouteCreationAfterSheetDismissal {
            hasPendingRouteCreationAfterSheetDismissal = false
            queuedSheetAfterDismiss = nil
            isSheetDismissalInFlight = false
            beginRouteCreation()
            return
        }
        if case .nearbyBicino(let peripheralIdentifier) =
            dismissedDestination {
            coordinator.bleManager.dismissNearbyBicinoCandidate(
                peripheralIdentifier: peripheralIdentifier
            )
        }
        // A notice is presentation state, not workout ownership. Clearing it
        // lets an identical result from a later start request present the
        // workout sheet again instead of being swallowed by onChange.
        if dismissedDestination == .workoutDashboard {
            workoutSessionCoordinator.dismissNotice()
        }
        switch SensorSettingsRoutingPolicy.dismissalDecision(
            hasQueuedSheet: queuedSheetAfterDismiss != nil,
            isWorkoutActive: workoutStore.presentation.isWorkoutActive
        ) {
        case .presentQueuedSheet:
            guard let queuedSheetAfterDismiss else { return }
            self.queuedSheetAfterDismiss = nil
            Task { @MainActor in
                await Task.yield()
                guard presentedSheet == nil else {
                    isSheetDismissalInFlight = false
                    return
                }
                activeSheetDestination = queuedSheetAfterDismiss
                presentedSheet = queuedSheetAfterDismiss
                isSheetDismissalInFlight = false
            }
        case .restoreRideMetrics:
            restoreRideMetricsSheetIfNeeded()
        case .doNothing:
            isSheetDismissalInFlight = false
            presentNearbyBicinoIfEligible()
        }
    }

    private func presentDeviceIntroductionAfterPairing(generation: UInt64) {
        guard generation != observedPairingCompletionGeneration else { return }
        observedPairingCompletionGeneration = generation
        guard let deviceID = coordinator.bleManager.connectedDeviceID,
              !BicinoDeviceIntroductionHistory.contains(
                deviceID: deviceID,
                storedTokens: introducedDeviceTokens
              ) else {
            return
        }

        let destination = ContentSheetDestination.deviceIntroduction(
            deviceID: deviceID
        )
        if presentedSheet != nil ||
            activeSheetDestination != nil ||
            isSheetDismissalInFlight {
            queuedSheetAfterDismiss = destination
        } else {
            presentedSheet = destination
        }
    }

    private func completeDeviceIntroduction(deviceID: String) {
        introducedDeviceTokens = BicinoDeviceIntroductionHistory.adding(
            deviceID: deviceID,
            to: introducedDeviceTokens
        )
        presentedSheet = nil
    }

    private func presentNearbyBicinoIfEligible() {
        guard let candidate =
                coordinator.bleManager.nearbyBicinoCandidate,
              Date().timeIntervalSince(candidate.lastSeenAt) <=
                BLEDiscoveryFreshnessPolicy.maximumAge,
              NearbyBicinoPresentationPolicy.shouldPresent(
                isApplicationActive: scenePhase == .active,
                knownDeviceCount:
                    coordinator.bleManager.knownDevices.count,
                hasActiveBLESession:
                    coordinator.bleManager.hasActiveTransportSession,
                hasBlockingPresentation:
                    presentedSheet != nil ||
                    activeSheetDestination != nil ||
                    isSheetDismissalInFlight ||
                    queuedSheetAfterDismiss != nil ||
                    mapPreview != nil ||
                    visibleOfflineMapOnboardingStep != nil,
                isMapAreaSelectionActive:
                    offlineMapManager.isMapAreaSelectionActive,
                isSuppressed: prefersIPhoneOnly ||
                    isAwaitingFirstRunLocationDecision
              ) else { return }
        coordinator.bleManager.markNearbyBicinoCandidatePresented(
            peripheralIdentifier: candidate.peripheralIdentifier
        )
        let destination = ContentSheetDestination.nearbyBicino(
            peripheralIdentifier: candidate.peripheralIdentifier
        )
        activeSheetDestination = destination
        presentedSheet = destination
    }

    private func presentPendingBicinoSetupAppLinkIfEligible() {
        guard hasPendingBicinoSetupAppLink,
              scenePhase == .active,
              isOfflineMapOnboardingStatePrepared else {
            return
        }

        // Consume the request once the app is ready. A QR scan must not
        // replace an already-present welcome, add-device, or unrelated modal.
        hasPendingBicinoSetupAppLink = false
        guard BicinoAppLinkPresentationPolicy.shouldPresent(
            isApplicationActive: scenePhase == .active,
            isOnboardingStatePrepared: isOfflineMapOnboardingStatePrepared,
            hasVisibleOnboarding: visibleOfflineMapOnboardingStep != nil,
            hasPresentedSheet: presentedSheet != nil,
            hasActiveSheet: activeSheetDestination != nil,
            isSheetDismissalInFlight: isSheetDismissalInFlight,
            hasQueuedSheet: queuedSheetAfterDismiss != nil,
            hasSavedRouteMapPreview: mapPreview != nil,
            isMapAreaSelectionActive: offlineMapManager.isMapAreaSelectionActive
        ) else {
            return
        }

        presentedSheet = .bikeComputerSetup
    }

    /// A valid file gets the Import GPX confirmation and a rejected one gets
    /// its reason; both replace a sheet that is already up, so the rider who
    /// just opened the file always sees the result.
    private func presentOpenedGPX(_ url: URL) {
        let destination: ContentSheetDestination
        do {
            let draft = try OpenedGPXFile.draft(
                from: url,
                documentsDirectory: FileManager.default.urls(
                    for: .documentDirectory, in: .userDomainMask
                ).first,
                now: Date()
            )
            destination = .importOpenedGPX(draft)
        } catch {
            destination = .openedGPXFailure(
                (error as? LocalizedError)?.errorDescription ??
                    String(localized: "The GPX route could not be imported.")
            )
        }
        if presentedSheet != nil || isSheetDismissalInFlight {
            queuedSheetAfterDismiss = destination
            presentedSheet = nil
        } else {
            presentedSheet = destination
        }
    }

    private func saveSelectedRouteOffline() {
        do {
            let draft = try coordinator.selectedRouteOfflineDraft()
            plannedRouteSaveFeedback = nil
            let destination = ContentSheetDestination.savePlannedRoute(draft)
            if presentedSheet != nil || isSheetDismissalInFlight {
                queuedSheetAfterDismiss = destination
                presentedSheet = nil
            } else {
                presentedSheet = destination
            }
        } catch {
            coordinator.alert.message = error.localizedDescription
            coordinator.alert.isShowing = true
        }
    }

    private func beginOfflineRouteSearch(destination: SavedDestination? = nil) {
        if routeCreation.isActive { routeCreation.end() }
        clearSavedRoutePreview()
        coordinator.cancelRoutePlan()
        pendingFavoriteDestination = destination
        routePlanningPurpose = .saveOffline
        sourceAddress = ""
        destinationAddress = ""
        routeSearchInitialDestination = destination
        isSearchPanelExpanded = true
    }

    private func openOfflineRouteSearch(
        destination: SavedDestination? = nil
    ) {
        pendingRouteSearchAfterSheetDismissal = destination
        hasPendingRouteSearchAfterSheetDismissal = true
        presentedSheet = nil
    }

    /// Settings > Saved Routes > Create a Route: closes the sheet and creates
    /// the route on this map once the sheet is gone.
    private func openRouteCreator() {
        hasPendingRouteCreationAfterSheetDismissal = true
        presentedSheet = nil
    }

    private func beginRouteCreation() {
        guard !coordinator.isNavigating,
              !offlineMapManager.isMapAreaSelectionActive else { return }
        // Choosing Create a Route again returns to the route being created.
        guard !routeCreation.isActive else {
            isRouteCreatorExpanded = true
            return
        }
        clearSavedRoutePreview()
        cancelRoutePlan()
        isSearchPanelExpanded = false
        onlinePlaces.clear()
        isRouteCreatorExpanded = true
        routeCreation.begin(currentLocation: coordinator.currentLocation)
    }

    private func saveCreatedRoute() {
        guard let draft = routeCreation.beginSave() else { return }
        presentedSheet = .saveCreatedRoute(draft)
    }

    private func addRouteCreationStop(at coordinate: CLLocationCoordinate2D) {
        if routeCreation.addDroppedPin(at: coordinate) != nil {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        } else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            isRouteCreatorExpanded = true
        }
    }

    /// A saved route is shown on the map with its preview card and Start.
    private func showCreatedRoute(_ result: OfflineRouteSaveResult) {
        presentedSheet = nil
        // The route is saved either way; an unreadable preview leaves the map
        // as it is and the route stays in Saved Routes.
        try? showOfflineRouteFromLibrary(routeLibrary.mapSelection(for: result.summary))
    }

    private var isRouteCreatorSearching: Bool {
        routeCreation.isActive && routeCreation.searchingStopID != nil
    }

    /// In landscape Create a Route stands at the side, where it can use the
    /// screen's height. Under the map buttons only a strip would be left for it.
    private var showsRouteCreatorBesideMap: Bool {
        routeCreation.isActive && !coordinator.isNavigating && verticalSizeClass == .compact
    }

    /// The map covered below the panel's top edge, keyboard included. Nil
    /// while searching, so the map does not move under the keyboard.
    private func routeCreationBottomPadding(in proxy: GeometryProxy) -> CGFloat? {
        guard !isRouteCreatorSearching, let panel = routeCreatorPanelFrame else { return nil }
        guard !showsRouteCreatorBesideMap else { return 24 }
        let screenBottom = proxy.frame(in: .global).maxY + proxy.safeAreaInsets.bottom
        return max(screenBottom - panel.minY, 0) + 12
    }

    /// The map covered by the panel when it stands beside the map.
    private var routeCreationLeadingPadding: CGFloat {
        guard showsRouteCreatorBesideMap, let panel = routeCreatorPanelFrame else { return 0 }
        return panel.maxX + 12
    }

    private func cancelRoutePlan() {
        coordinator.cancelRoutePlan()
        pendingFavoriteDestination = nil
        routePlanningPurpose = .navigate
    }

    private func startSelectedRoute() {
        do {
            if let favorite = pendingFavoriteDestination {
                let draft = try coordinator.selectedRouteOfflineDraft()
                let result = try routeLibrary.saveOffline(
                    draft,
                    name: favorite.name
                )
                guard coordinator.destinationStore.addFavorite(
                    favorite,
                    savedRouteID: result.summary.id
                ) != nil else {
                    throw OfflineRouteSaveError.storageFailure
                }
            }
            coordinator.startSelectedRoute()
            pendingFavoriteDestination = nil
            routePlanningPurpose = .navigate
        } catch {
            coordinator.alert.message = error.localizedDescription
            coordinator.alert.isShowing = true
        }
    }

    private var savePlannedRouteButton: some View {
        Button(action: saveSelectedRouteOffline) {
            Label("Save Offline", systemImage: "square.and.arrow.down")
        }
        .buttonStyle(.bordered)
        .disabled(!coordinator.selectedRouteCanSaveOffline)
        .accessibilityIdentifier("saveMapKitRouteOffline")
        .accessibilityHint("Saves the selected route and its instructions to Saved Routes on this iPhone")
    }

    @ViewBuilder
    private var plannedRouteSaveStatus: some View {
        if let plannedRouteSaveFeedback {
            Label(plannedRouteSaveFeedback, systemImage: "checkmark.circle")
                .font(.caption)
                .accessibilityIdentifier("plannedRouteSaveSuccess")
        }
    }

    private func openOfflineRoutes() {
        guard presentedSheet != .offlineRoutes else { return }
        if presentedSheet != nil || isSheetDismissalInFlight {
            queuedSheetAfterDismiss = .offlineRoutes
            presentedSheet = nil
        } else {
            presentedSheet = .offlineRoutes
        }
    }

    private func openSensorSettings() {
        cyclingSensorDetectionCoordinator.prepareForPromptNavigation()
        switch SensorSettingsRoutingPolicy.openDecision(
            hasPresentedSheet: presentedSheet != nil,
            isSensorSettingsPresented: presentedSheet == .sensorSettings
        ) {
        case .presentImmediately:
            presentedSheet = .sensorSettings
        case .dismissAndQueue:
            queuedSheetAfterDismiss = .sensorSettings
            presentedSheet = nil
        case .unchanged:
            break
        }
    }

    private var currentWorkoutSegment: WorkoutCompletedSegmentV1? {
        (workoutStore.presentation.finalSnapshot
            ?? workoutStore.presentation.snapshot).lastCompletedSegment
    }

    private func workoutSegmentToastView(
        _ segment: WorkoutCompletedSegmentV1
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "flag.checkered")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Segment \(segment.index)")
                    .font(.subheadline.weight(.semibold))
                Text(workoutSegmentSummary(segment))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
        .accessibilityElement(children: .combine)
    }

    private func workoutSegmentSummary(
        _ segment: WorkoutCompletedSegmentV1
    ) -> String {
        let duration = WorkoutValueFormatter.duration(segment.duration)
        guard let distance = segment.distanceMeters else {
            return duration
        }
        return "\(duration)  •  \(WorkoutValueFormatter.distance(distance)) \(WorkoutValueFormatter.distanceUnit(distance))"
    }

    private func updateIdleTimer(for phase: ScenePhase? = nil) {
        RideIdleTimerController.update(
            isNavigating: coordinator.isNavigating,
            isWorkoutActive: workoutStore.shouldMaintainWorkoutServices,
            isApplicationActive: (phase ?? scenePhase) == .active
        ) {
            UIApplication.shared.isIdleTimerDisabled = $0
        }
    }

    private func schedulePendingMapInstallResume() {
        guard offlineMapManager.hasDownloadedPendingDeviceInstall else { return }
        Task { @MainActor in
            while offlineMapManager.isBusy {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            resumePendingMapInstallIfReady()
        }
    }

    private func resumePendingMapInstallIfReady() {
        guard OfflineMapAutomaticRecoveryTrigger.shouldResume(
            hasPendingInstall: offlineMapManager.hasDownloadedPendingDeviceInstall,
            isBusy: offlineMapManager.isBusy,
            isConnected: coordinator.bleManager.isConnected,
            isNavigationReady: coordinator.bleManager.isNavigationReady
        ) else { return }
        offlineMapManager.resumePendingMapJobIfNeeded(bleManager: coordinator.bleManager)
    }

    private var deviceMapCoverageGap: Bool {
        OfflineMapOnboardingPolicy.shouldOfferDownload(
            isLocationAuthorized: coordinator.isLocationAuthorized,
            isNavigationReady: coordinator.bleManager.isNavigationReady,
            hasSDCard: coordinator.bleManager.deviceHasSDCard,
            activeMapId: coordinator.bleManager.mapTransferActiveMapId,
            mapStateKnown: coordinator.bleManager.deviceMapStateKnown,
            mapFoundForCurrentLocation: coordinator.bleManager.deviceMapFoundForCurrentLocation
        )
    }

    private var deviceMapAssistance: DeviceMapAssistance {
        guard deviceMapCoverageGap, coordinator.bleManager.hasFreshMapTransferStatus,
              let location = coordinator.currentLocation,
              OfflineMapOnboardingPolicy.locationCanBackDevicePrompt(location) else { return .none }
        guard let library = coordinator.bleManager.deviceMapLibrary else {
            // Unknown/malformed modern inventory is not evidence that a map
            // needs downloading. Old firmware keeps its existing flow.
            return coordinator.bleManager.supportsDeviceMapLibrary ? .none : .download
        }
        return DeviceMapAssistance.evaluate(library: library,
            latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
    }

    private var deviceMapMissingCandidate: Bool { deviceMapAssistance == .download }

    private var mapSwitchPromptKey: String? {
        guard case .switchMap(let map) = deviceMapAssistance,
              let library = coordinator.bleManager.deviceMapLibrary,
              let coverage = library.coverage else { return nil }
        return "\(coordinator.bleManager.activeDeviceID ?? ""):\(coordinator.bleManager.transferConnectionEpoch):\(library.selectedSessionID):\(map.sessionID):\(coverage.blockX):\(coverage.blockY)"
    }

    /// False while the rider is busy with a route on the map; see
    /// `mapIsFreeForDevicePrompt`. A saved route's card stops holding the
    /// prompts once the rider has tapped Start on it.
    private func isMapFreeForDevicePrompt(ignoringSavedRoute: Bool) -> Bool {
        let preview = visibleSavedRouteMapPreview
        let showsSavedRoute = !ignoringSavedRoute && preview != nil &&
            preview?.identity != devicePromptReleasedSavedRoute
        return OfflineMapOnboardingPolicy.mapIsFreeForDevicePrompt(
            isCreatingRoute: routeCreation.isActive,
            showsSavedRoute: showsSavedRoute || visibleRideMapPreview != nil,
            isSearching: isSearchPanelExpanded
        )
    }

    /// True when a prompt about the Bicino's map waits only for the saved
    /// route's card. Start on the card then shows the prompt instead.
    private var savedRouteHoldsDevicePrompt: Bool {
        func showsPrompt(ignoringSavedRoute: Bool) -> Bool {
            let isMapFree = isMapFreeForDevicePrompt(ignoringSavedRoute: ignoringSavedRoute)
            return showsMapSwitchPrompt(isMapFree: isMapFree) ||
                offlineMapOnboardingStep(isMapFree: isMapFree) == .download
        }
        return OfflineMapOnboardingPolicy.savedRouteStartShowsHeldDevicePrompt(
            showsPromptNow: showsPrompt(ignoringSavedRoute: false),
            wouldShowPromptWithoutSavedRoute: showsPrompt(ignoringSavedRoute: true)
        )
    }

    private var shouldShowMapSwitchPrompt: Bool {
        showsMapSwitchPrompt(isMapFree: isMapFreeForDevicePrompt(ignoringSavedRoute: false))
    }

    private func showsMapSwitchPrompt(isMapFree: Bool) -> Bool {
        guard let key = mapSwitchPromptKey, isMapFree else { return false }
        return key == confirmedMapSwitchKey && key != dismissedMapSwitchKey &&
            hasCompletedFirstRunWelcome && isOfflineMapOnboardingStatePrepared &&
            scenePhase == .active && presentedSheet == nil && !isSheetDismissalInFlight &&
            !coordinator.isNavigating && !workoutStore.shouldMaintainWorkoutServices &&
            !offlineMapManager.isMapAreaSelectionActive &&
            !offlineMapManager.isDeviceTransferBusy && !offlineMapManager.hasActiveBackgroundUpload &&
            !mapWorkHoldsMapSwitchPrompt
    }

    /// A download that only waits for a map server it cannot reach lets
    /// "Switch Bicino map?" through; see `mapWorkHoldsMapSwitchPrompt`.
    private var mapWorkHoldsMapSwitchPrompt: Bool {
        OfflineMapOnboardingPolicy.mapWorkHoldsMapSwitchPrompt(
            holdsDevicePrompt: mapWorkHoldsDevicePrompt,
            isWaitingForMapServer: offlineMapManager.isWaitingForMapServer,
            hasDownloadedPack: offlineMapManager.downloadedPackURL != nil
        )
    }

    private var mapWorkHoldsDevicePrompt: Bool {
        OfflineMapOnboardingPolicy.mapWorkHoldsDevicePrompt(
            isBusy: offlineMapManager.isBusy,
            hasPendingMapJob: offlineMapManager.hasPendingMapJob,
            hasCurrentJob: offlineMapManager.currentJob != nil,
            hasDownloadedPack: offlineMapManager.downloadedPackURL != nil,
            hasError: offlineMapManager.errorMessage != nil,
            jobEndedForGood: offlineMapManager.hasTerminalMapJobFailure
        )
    }

    private var offlineMapOnboardingPresentation: OfflineMapOnboardingPresentation {
        OfflineMapOnboardingPolicy.presentation(
            hasCompletedFirstRun: hasCompletedFirstRunWelcome,
            hasCompletedLocationStep: hasCompletedFirstRunLocationStep,
            needsLocationAuthorization:
                LocationAuthorizationRemediationPolicy.action(
                    for: coordinator.locationAuthorizationStatus
                ) != .none,
            confirmedDeviceMapMissing: confirmedDeviceMapMissing
        )
    }

    private var visibleOfflineMapOnboardingStep: OfflineMapOnboardingStep? {
        offlineMapOnboardingStep(isMapFree: isMapFreeForDevicePrompt(ignoringSavedRoute: false))
    }

    private func offlineMapOnboardingStep(isMapFree: Bool) -> OfflineMapOnboardingStep? {
        OfflineMapOnboardingPolicy.visibleStep(
            presentation: offlineMapOnboardingPresentation,
            isStatePrepared: isOfflineMapOnboardingStatePrepared,
            isDismissed: dismissedOfflineMapOnboarding,
            isMapAreaSelectionActive:
                offlineMapManager.isMapAreaSelectionActive,
            isOfflineMapOperationBlocking: mapWorkHoldsDevicePrompt,
            isMapFreeForDevicePrompt: isMapFree
        )
    }

    private func beginOnboardingMapSelection() {
        hasCompletedFirstRunWelcome = true
        hasCompletedFirstRunLocationStep = true
        if offlineMapManager.hasTerminalMapJobFailure {
            // The offer shows beside a download that ended for good. A new
            // area replaces it, as "Choose Another Map" does in Saved Maps.
            offlineMapManager.discardPendingMapAndBeginSelection()
        } else {
            offlineMapManager.beginMapAreaSelection()
        }
    }

    private func beginFirstRunBicinoSetup() {
        hasCompletedFirstRunWelcome = true
        prefersIPhoneOnly = false
        coordinator.bleManager.setOpportunisticDiscoveryEnabled(true)

        if let candidate = coordinator.bleManager.nearbyBicinoCandidate,
           Date().timeIntervalSince(candidate.lastSeenAt) <=
                BLEDiscoveryFreshnessPolicy.maximumAge,
           coordinator.bleManager.knownDevices.isEmpty,
           !coordinator.bleManager.hasActiveTransportSession {
            coordinator.bleManager.markNearbyBicinoCandidatePresented(
                peripheralIdentifier: candidate.peripheralIdentifier
            )
            presentedSheet = .nearbyBicino(
                peripheralIdentifier: candidate.peripheralIdentifier
            )
            return
        }

        presentedSheet = .bikeComputerSetup
    }

    private func continueFirstRunWithIPhone() {
        hasCompletedFirstRunWelcome = true
        prefersIPhoneOnly = true
        coordinator.bleManager.setOpportunisticDiscoveryEnabled(false)
    }

    private func reconcileIPhoneOnlyPreference() {
        let reconciledPreference =
            BikeComputerOnboardingPreferencePolicy.prefersIPhoneOnly(
                storedPreference: prefersIPhoneOnly,
                knownDeviceCount:
                    coordinator.bleManager.knownDevices.count
            )
        if prefersIPhoneOnly != reconciledPreference {
            prefersIPhoneOnly = reconciledPreference
        }
        coordinator.bleManager.setOpportunisticDiscoveryEnabled(
            !reconciledPreference
        )
    }

    private func completeFirstRunLocationStepAndRequestAccess() {
        hasCompletedFirstRunLocationStep = true
        isAwaitingFirstRunLocationDecision = true
        coordinator.requestLocationAuthorization()
    }

    private func dismissOfflineMapOnboarding(
        step: OfflineMapOnboardingStep
    ) {
        dismissedOfflineMapOnboarding = true
        if step == .location {
            hasCompletedFirstRunLocationStep = true
        }
    }

    private func migrateExistingInstallOnboardingIfNeeded() {
        if !hasMigratedFirstRunLocationStep {
            hasMigratedFirstRunLocationStep = true
            if hasCompletedFirstRunWelcome || coordinator.isLocationAuthorized {
                hasCompletedFirstRunLocationStep = true
            }
        }

        guard !hasMigratedExistingInstallOnboarding else { return }
        hasMigratedExistingInstallOnboarding = true

        guard !coordinator.bleManager.knownDevices.isEmpty else { return }
        hasCompletedFirstRunWelcome = true
        hasCompletedFirstRunLocationStep = true
    }

    private var topOverlay: some View {
        ConnectionStatusView(
            isConnected: coordinator.isConnected,
            deviceName: coordinator.peripheralName,
            hasRegisteredDevice:
                !coordinator.bleManager.knownDevices.isEmpty,
            onReconnect: { coordinator.reconnect() }
        )
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 18)
        .offset(y: -8)
        .zIndex(10)
    }

    private var mapAppearance: IPhoneMapAppearance {
        IPhoneMapAppearance(
            persistedBaseStyleRawValue: iPhoneMapBaseStyleRawValue,
            usesRealisticElevation: usesRealisticMapElevation
        )
    }

    private var mapBaseStyleBinding: Binding<IPhoneMapBaseStyle> {
        Binding(
            get: { mapAppearance.baseStyle },
            set: { iPhoneMapBaseStyleRawValue = $0.rawValue }
        )
    }

    private var mapControlCluster: some View {
        VStack(alignment: .center, spacing: 10) {
            MapCompassControl(controlState: mapViewControlState)
                .frame(width: 44, height: 44)

            mapControlRail
        }
    }

    private func mapControlsBottomPadding(in proxy: GeometryProxy) -> CGFloat {
        RideSheetLayoutPolicy.mapControlsBottomPadding(
            isRideSheetPresented: presentedSheet == .rideMetrics,
            isCompactDetent: rideMetricsDetent == .rideMetricsCompact,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
            maximumHeight: proxy.size.height,
            safeAreaBottom: proxy.safeAreaInsets.bottom
        )
    }

    private var mapControlRail: some View {
        mapControlRailContent
            // The glass does not clip its content, and MapKit's tracking
            // button fills its whole cell while following the user.
            .clipShape(RoundedRectangle(cornerRadius: MapControlBadgeLayout.railCornerRadius, style: .continuous))
            .mapOverlayGlassSurface(cornerRadius: MapControlBadgeLayout.railCornerRadius)
    }

    private var mapControlRailContent: some View {
        VStack(spacing: 0) {
            Button(action: { presentedSheet = .settings }) {
                mapControlIcon(
                    "gearshape.fill",
                    photo: social.session.state == .signedIn
                        ? social.profile?.avatarID.flatMap { social.photos[$0] } : nil,
                    showsNotificationDot: hasFirmwareUpdateAvailable
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Settings")
            .accessibilityValue(
                hasFirmwareUpdateAvailable
                    ? "Firmware update available"
                    : ""
            )

            mapControlDivider

            Button(action: { mapViewControlState.togglePitch() }) {
                mapControlIcon(
                    mapViewControlState.isPitched ? "view.2d" : "view.3d"
                )
            }
            .buttonStyle(.plain)
            .disabled(coordinator.isNavigating)
            .opacity(coordinator.isNavigating ? 0.45 : 1)
            .accessibilityLabel(
                mapViewControlState.isPitched
                    ? "Show map in 2D"
                    : "Show map in 3D"
            )
            .accessibilityValue(
                mapViewControlState.isPitched ? "3D view" : "2D view"
            )
            .accessibilityHint(
                coordinator.isNavigating
                    ? "Available outside navigation."
                    : "Changes the viewing angle. Realistic terrain is controlled in Layers."
            )

            mapControlDivider

            mapLayersMenu

            mapControlDivider

            // Test navigation drives the camera itself; the MapKit tracking
            // button would re-enable tracking against the phone's real location.
            if !coordinator.isSimulationMode {
                MapUserTrackingControl(controlState: mapViewControlState)
                    .frame(width: 52, height: 50)
            }
        }
        .frame(width: 52)
        .accessibilityElement(children: .contain)
    }

    // An older device may reconnect while another sheet is visible. Wait
    // for that sheet to close instead of trying to present on top of it.
    private var navigationFirmwareAlert: Binding<Bool> {
        Binding(
            get: {
                coordinator.navigationFirmwarePrompt != nil &&
                    !coordinator.alert.isShowing && presentedSheet == nil &&
                    activeSheetDestination == nil && !isSheetDismissalInFlight &&
                    queuedSheetAfterDismiss == nil
            },
            set: { shown in
                if !shown { coordinator.navigationFirmwarePrompt = nil }
            }
        )
    }

    private var hasFirmwareUpdateAvailable: Bool {
        guard let manifest = firmwareUpdateManager.offeredManifest(
            for: coordinator.bleManager
        ) else {
            return false
        }
        return firmwareUpdateManager.isNewerUpdateAvailable(
            manifest,
            bleManager: coordinator.bleManager
        )
    }

    private func mapControlIcon(
        _ systemName: String,
        photo: UIImage? = nil,
        showsNotificationDot: Bool = false
    ) -> some View {
        ZStack(alignment: .topTrailing) {
            if let photo {
                Image(uiImage: photo)
                    .resizable().scaledToFill()
                    .frame(width: MapControlBadgeLayout.photoDiameter, height: MapControlBadgeLayout.photoDiameter)
                    .clipShape(Circle())
            } else {
                Image(systemName: systemName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
            }

            if showsNotificationDot {
                Circle()
                    .fill(.blue)
                    .frame(width: MapControlBadgeLayout.dotDiameter, height: MapControlBadgeLayout.dotDiameter)
                    .background {
                        if photo != nil {
                            Circle().fill(.white).padding(-MapControlBadgeLayout.photoRingWidth)
                        }
                    }
                    .offset(MapControlBadgeLayout.offset(onPhoto: photo != nil))
                    .accessibilityHidden(true)
            }
        }
            .frame(width: MapControlBadgeLayout.cellSize.width, height: MapControlBadgeLayout.cellSize.height)
            .contentShape(Rectangle())
    }

    private var mapControlDivider: some View {
        Divider()
            .padding(.horizontal, 11)
    }

    private var friendMarkerScaleBinding: Binding<FriendMarkerScale> {
        Binding(
            get: { FriendMarkerScale.resolved(friendMarkerScale) },
            set: { coordinator.bleManager.setFriendMarkerScale($0) }
        )
    }

    private var mapLayersMenu: some View {
        Menu {
            Section("Base Map") {
                Picker("Base Map", selection: mapBaseStyleBinding) {
                    ForEach(IPhoneMapBaseStyle.allCases) { style in
                        Label(style.title, systemImage: style.systemImage)
                            .tag(style)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Toggle(isOn: realisticTerrainBinding) {
                    Label("Realistic Elevation", systemImage: "mountain.2")
                }
                .disabled(pausesRealisticTerrain)
                .accessibilityHint(
                    pausesRealisticTerrain
                        ? "Available after map overlays are removed."
                        : "Requests realistic ground elevation."
                )
            }

            Section {
                Button {
                    showsOfflineTerrain = true
                } label: {
                    Label("3D Terrain", systemImage: "mountain.2.fill")
                }
                .accessibilityIdentifier("map-offline-terrain-3d")
                Toggle(isOn: $offlineMapManager.topographicMapsEnabled) {
                    Label("Topographic Contours", systemImage: "mountain.2")
                }
                .accessibilityHint(offlineMapManager.topographyOverlayStatus)

                if bikeLanesTileSource != nil {
                    Toggle(isOn: $showsBikeLanes) {
                        Label("Bike Lanes", systemImage: "bicycle")
                    }
                    .accessibilityHint("Shows bicycle infrastructure mapped by OpenStreetMap.")
                }
            }
            if social.session.state != .unavailable {
                Section("Friends") {
                    // A named submenu: an inline Picker here flattens into
                    // unlabeled options inside the Layers menu.
                    Menu {
                        Picker("Friend Marker Size", selection: friendMarkerScaleBinding) {
                            ForEach(FriendMarkerScale.allCases) { scale in
                                Text(scale.title).tag(scale)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } label: {
                        Label {
                            Text("Friend Marker Size")
                            Text(FriendMarkerScale.resolved(friendMarkerScale).title)
                        } icon: {
                            Image(systemName: "person.crop.circle")
                        }
                    }
                    .accessibilityHint("Scales friend pictures with their distances and group counts on this map and on Bicino.")
                }
            }
        } label: {
            mapControlIcon("map.fill")
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showsOfflineTerrain) {
            Bicino3DTerrainView(loadTerrain: offlineMapManager.load3DTerrain)
        }
        .accessibilityLabel("Layers")
        .accessibilityValue(layersAccessibilityValue)
    }

    private var layersAccessibilityValue: String {
        let elevation = realisticTerrainBinding.wrappedValue
            ? String(localized: "Realistic Elevation on")
            : String(localized: "Realistic Elevation off")
        let contours = offlineMapManager.topographicMapsEnabled
            ? String(localized: "Topographic Contours on")
            : String(localized: "Topographic Contours off")
        let bikeLanes: String? = bikeLanesTileSource == nil
            ? nil
            : showsBikeLanes
                ? String(localized: "Bike Lanes on")
                : String(localized: "Bike Lanes off")
        return [mapAppearance.baseStyle.title, elevation, contours, bikeLanes]
            .compactMap { $0 }
            .joined(separator: ", ")
    }

    @ViewBuilder
    private func bottomOverlay(
        maxHeight: CGFloat,
        isCompactHeight: Bool
    ) -> some View {
        VStack(spacing: 12) {
            if let ride = visibleRideMapPreview {
                RideMapCard(ride: ride.ride, onHide: clearSavedRoutePreview)
                    .padding(.horizontal, 12)
            } else if let preview = visibleSavedRouteMapPreview {
                SavedRouteMapPreviewCard(
                    preview: preview,
                    maximumHeight: min(360, maxHeight * 0.6),
                    onHide: clearSavedRoutePreview,
                    onStart: {
                        if savedRouteHoldsDevicePrompt {
                            // A prompt about the Bicino's map waited for
                            // this card. A ride is about to start, so it
                            // comes now; the next Start starts the ride.
                            devicePromptReleasedSavedRoute = preview.identity
                        } else {
                            startPreviewedOfflineRoute(preview)
                        }
                    }
                ) {
                    if let elevation = coordinator.routeElevationService {
                        SavedRouteElevationPreview(identity: preview.identity, service: elevation)
                            .id(preview.layoutIdentity)
                    }
                    SavedRouteSocialActions(store: social, library: routeLibrary, identity: preview.identity,
                        openProfile: { presentedSheet = .socialProfile },
                        groupCreated: { presentedSheet = .socialProfile })
                        .id(preview.layoutIdentity)
                }
                .padding(.horizontal, 12)
            }

            if coordinator.routeCalculation.isCalculating {
                CalculationStatusView(status: coordinator.routeCalculation.status)
                    .padding(.horizontal, 18)
            }

            if coordinator.isNavigating,
               !workoutStore.presentation.isWorkoutActive {
                rideControlPanel(isCompactHeight: isCompactHeight)
            }

            if !coordinator.isNavigating, routeCreation.isActive {
                HStack(alignment: .bottom, spacing: 12) {
                    RouteCreatorPanel(
                        session: routeCreation,
                        destinationStore: coordinator.destinationStore,
                        currentLocation: coordinator.currentLocation,
                        isExpanded: $isRouteCreatorExpanded,
                        maxHeight: showsRouteCreatorBesideMap ? .infinity : maxHeight,
                        onSave: saveCreatedRoute,
                        onCancel: { routeCreation.end() }
                    )
                    .background {
                        GeometryReader { layout in
                            Color.clear.preference(
                                key: RouteCreatorPanelFrameKey.self,
                                value: layout.frame(in: .global)
                            )
                        }
                    }
                    .frame(maxWidth: showsRouteCreatorBesideMap ? 360 : nil)
                    if showsRouteCreatorBesideMap {
                        Spacer(minLength: 0)
                        if showsSupplementaryMapChrome {
                            mapControlCluster
                        }
                    }
                }
                .padding(.horizontal, 12)
                .layoutPriority(1)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if !coordinator.isNavigating {
                if shouldShowOfflineMapStatusChip,
                   showsSupplementaryMapChrome {
                    offlineMapStatusChip
                        .padding(.horizontal, 18)
                }

                if !coordinator.routeCalculation.isCalculating {
                    if coordinator.routeAlternatives.isEmpty {
                        routeAndWorkoutStartRow(maxHeight: maxHeight)
                            .padding(.horizontal, 12)
                            .layoutPriority(isSearchPanelExpanded ? 1 : 0)
                    } else {
                        routeAlternativesPanel
                            .padding(.horizontal, 12)
                    }
                }
            }
        }
        .padding(.bottom, 24)
        .animation(.spring(response: 0.34, dampingFraction: 0.88), value: isSearchPanelExpanded)
        .animation(.easeInOut(duration: 0.2), value: coordinator.routeCalculation.isCalculating)
        .animation(.easeInOut(duration: 0.2), value: coordinator.isNavigating)
        .animation(.easeInOut(duration: 0.25), value: routeCreation.isActive)
    }

    private func rideMetricsPanel(
        isCompactHeight: Bool,
        isSheetExpanded: Bool? = nil
    ) -> some View {
        RideMetricsPanel(
            coordinator: coordinator,
            workoutStore: workoutStore,
            watchAvailability: watchAvailability,
            recordingCoordinator: workoutSessionCoordinator,
            isCompactHeight: isCompactHeight,
            onStopNavigation: { coordinator.stopNavigation() },
            onStartWorkout: { anchor in
                workoutSessionCoordinator.requestStart(recorderChoiceAnchor: anchor)
            },
            onMarkSegment: workoutSessionCoordinator.markSegment,
            onPauseWorkout: workoutSessionCoordinator.pause,
            onResumeWorkout: workoutSessionCoordinator.resume,
            onEndAndSaveWorkout: workoutSessionCoordinator.endAndSave,
            enabledSensorCapabilities:
                cyclingSensorStore.enabledCapabilities,
            sensorPrompt:
                cyclingSensorDetectionCoordinator.activePrompt,
            onOpenSensorSettings: openSensorSettings,
            onDismissSensorPrompt:
                cyclingSensorDetectionCoordinator.dismissPrompt,
            isSheetExpanded: isSheetExpanded
        )
    }

    private var rideRoutePlanSheet: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("Choose a route", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.headline)
                    Spacer()
                    Button("Cancel", role: .cancel) {
                        cancelRoutePlan()
                    }
                    .font(.subheadline)
                }

                routeAlternativePicker
                selectedRouteAdvisory
                if routePlanningPurpose == .saveOffline {
                    savePlannedRouteButton
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                plannedRouteSaveStatus

            }
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 12)

            Spacer(minLength: 0)

            if routePlanningPurpose == .navigate {
                Divider()
                Button {
                    startSelectedRoute()
                } label: {
                    Label(pendingFavoriteDestination == nil ? "Start navigation" : "Start & Save to Favorites", systemImage: "location.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(coordinator.selectedRouteAlternativeID == nil)
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("rideRoutePlanSheet")
    }

    private func rideControlPanel(isCompactHeight: Bool) -> some View {
        rideMetricsPanel(isCompactHeight: isCompactHeight)
            .padding(.horizontal, 12)
    }

    private func routeAndWorkoutStartRow(maxHeight: CGFloat) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            RouteSearchPanel(
                sourceAddress: $sourceAddress,
                destinationAddress: $destinationAddress,
                isExpanded: $isSearchPanelExpanded,
                destinationStore: coordinator.destinationStore,
                currentAddress: coordinator.currentAddress,
                currentLocation: coordinator.currentLocation,
                maxExpandedHeight: maxHeight,
                onlinePlaces: onlinePlaces,
                nearbySearchRegion: { mapViewControlState.mapView?.region },
                initialDestination: routeSearchInitialDestination,
                onStartNavigation: { source, destination, transport in
                    clearSavedRoutePreview()
                    isSearchPanelExpanded = false
                    pendingFavoriteDestination = routePlanningPurpose == .saveOffline
                        && coordinator.destinationStore.isFavorite(destination) ? destination : nil
                    coordinator.planNavigation(
                        from: source,
                        to: destination.routeEndpoint,
                        transportType: transport
                    )
                },
                onSaveToFavorites: { favorite, source, transport in
                    clearSavedRoutePreview()
                    isSearchPanelExpanded = false
                    pendingFavoriteDestination = favorite
                    routePlanningPurpose = .navigate
                    coordinator.planNavigation(
                        from: source,
                        to: favorite.routeEndpoint,
                        transportType: transport
                    )
                }
            )
            .layoutPriority(0)

            if !isSearchPanelExpanded,
               workoutStore.presentation.canStartNewWorkout,
               workoutSessionCoordinator.canOfferNewWorkout {
                WorkoutStartButton(
                    watchAvailability: watchAvailability,
                    action: { anchor in
                        workoutSessionCoordinator.requestStart(recorderChoiceAnchor: anchor)
                    }
                ) {
                    // The full label keeps its width whenever it fits beside
                    // the search field. At large text sizes it cannot, and a
                    // fixed-width label pushed this row and the map controls
                    // above it past the screen edge, so only the icon shows.
                    ViewThatFits(in: .horizontal) {
                        Label("Start Workout", systemImage: "figure.outdoor.cycle")
                            .labelStyle(.titleAndIcon)
                        Label("Start Workout", systemImage: "figure.outdoor.cycle")
                            .labelStyle(.iconOnly)
                    }
                        .accessibilityLabel("Start Workout")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 15)
                        .foregroundColor(.white)
                        .background(
                            Color.blue,
                            in: RoundedRectangle(
                                cornerRadius: 24,
                                style: .continuous
                            )
                        )
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
            }
        }
    }

    private var routeAlternativesPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Choose a route")
                    .font(.headline)
                Spacer()
                Button("Cancel", role: .cancel) {
                    cancelRoutePlan()
                }
                .font(.subheadline)
            }

            routeAlternativePicker

            if routePlanningPurpose == .navigate {
                Button {
                    startSelectedRoute()
                } label: {
                    Label(pendingFavoriteDestination == nil ? "Start" : "Start & Save to Favorites", systemImage: "location.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(coordinator.selectedRouteAlternativeID == nil)
            } else {
                savePlannedRouteButton
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            selectedRouteAdvisory

            plannedRouteSaveStatus
        }
        .padding(14)
        .background(
            .regularMaterial,
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
    }

    private var routeAlternativePicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(coordinator.routeAlternatives) { alternative in
                    let selected =
                        coordinator.selectedRouteAlternativeID == alternative.id
                    Button {
                        coordinator.selectRouteAlternative(alternative.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(alternative.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(routeAlternativeDetails(alternative))
                                .font(.caption)
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(
                            selected ? Color.blue.opacity(0.18) :
                                Color.secondary.opacity(0.1),
                            in: RoundedRectangle(cornerRadius: 12)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(
                                    selected ? Color.blue : Color.clear,
                                    lineWidth: 2
                                )
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    @ViewBuilder
    private var selectedRouteAdvisory: some View {
        if let selected = coordinator.routeAlternatives.first(where: {
            $0.id == coordinator.selectedRouteAlternativeID
        }), !selected.advisoryNotices.isEmpty {
            Label(
                selected.advisoryNotices.joined(separator: " · "),
                systemImage: "exclamationmark.triangle"
            )
            .font(.caption2)
            .foregroundStyle(.orange)
            .lineLimit(2)
        }
    }

    private func routeAlternativeDetails(
        _ alternative: NavigationRouteAlternativeV1
    ) -> String {
        let distance = Measurement(
            value: alternative.distanceMeters / 1_000,
            unit: UnitLength.kilometers
        )
        let formatter = MeasurementFormatter()
        formatter.unitOptions = .providedUnit
        formatter.numberFormatter.maximumFractionDigits = 1
        let minutes = max(Int((alternative.expectedTravelTime / 60).rounded()), 1)
        return String(localized: "\(formatter.string(from: distance)) · \(minutes) min")
    }

    private var shouldShowWorkoutRecoveryStatus: Bool {
        let notice = workoutSessionCoordinator.notice
        // A reserved Watch ride can have no native mirror at all after a
        // restart. Keep its recovery actions visible even with an idle store.
        return (workoutSessionCoordinator.record?.owner == .watch
            && workoutSessionCoordinator.record?.phase == .unresolved)
            // An unreachable Watch ride offers the explicit iPhone handoff.
            || workoutSessionCoordinator.canContinueOnIPhone
            || (notice != nil && notice?.recorderChoiceAnchor == nil)
    }

    private var shouldShowWorkoutStatusCard: Bool {
        switch workoutStore.presentation.connectionState {
        case .awaitingFirstSnapshot, .stale, .disconnected, .failed:
            // Recovery must remain reachable even if an automatic control
            // sheet could not be presented during a background launch.
            return true
        default:
            return !workoutStore.presentation.isWorkoutActive
                && workoutStore.presentation.connectionState != .idle
        }
    }

    private func navigationInstructionBanner(
        isCompactHeight: Bool
    ) -> some View {
        NavigationInstructionBanner(
            iconID: coordinator.currentIconID,
            distanceToManeuver: coordinator.distanceToManeuver,
            instruction: coordinator.currentInstruction,
            isCompactHeight: isCompactHeight
        )
    }

    /// The active route is car directions standing in for unavailable
    /// cycling directions, including after a reroute.
    private func activeRouteNoticeBanner(_ notice: String) -> some View {
        Label(notice, systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(.orange)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                .ultraThinMaterial,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .accessibilityIdentifier("activeRouteNotice")
    }

    private var shouldShowOfflineMapStatusChip: Bool {
        guard !isOnlyCheckingForServerMaps else {
            return false
        }
        return offlineMapManager.isBusy ||
            offlineMapManager.hasPendingMapJob ||
            offlineMapManager.currentJob != nil ||
            offlineMapManager.downloadedPackURL != nil ||
            offlineMapManager.errorMessage != nil
    }

    private var showsSupplementaryMapChrome: Bool {
        MainMapSearchLayoutPolicy.showsSupplementaryMapChrome(
            isSearchPanelExpanded: isSearchPanelExpanded
        ) && !isRouteCreatorSearching
    }

    private var isOnlyCheckingForServerMaps: Bool {
        offlineMapManager.isCheckingForServerMaps
            && !offlineMapManager.hasPendingDeviceActivation
            && !offlineMapManager.isDeviceTransferBusy
            && !offlineMapManager.hasActiveBackgroundUpload
            && offlineMapManager.errorMessage == nil
    }

    private var offlineMapStatusChip: some View {
        ActionStatusChip(
            title: offlineMapStatusTitle,
            subtitle: String(localized: "Open Map Settings"),
            systemImage: offlineMapManager.downloadedPackURL == nil
                ? "map"
                : "checkmark.circle.fill",
            tint: offlineMapManager.downloadedPackURL == nil
                ? .accentColor
                : .green,
            progress: offlineMapManager.isBusy
                ? offlineMapManager.activityProgress
                : nil,
            action: {
                presentedSheet = .settings
            }
        )
        .accessibilityLabel("Offline map download status")
    }

    private var offlineMapStatusTitle: String {
        if let error = offlineMapManager.errorMessage, !error.isEmpty {
            return offlineMapManager.isCheckingForServerMaps
                ? String(localized: "Map server check needs attention")
                : String(localized: "Map download needs attention")
        }
        if offlineMapManager.downloadedPackURL != nil {
            return String(localized: "Map is ready to upload to your Bicino")
        }
        if offlineMapManager.isBusy ||
            offlineMapManager.hasPendingMapJob ||
            offlineMapManager.currentJob != nil {
            return String(localized: "Map is downloading")
        }
        return String(localized: "Preparing offline map")
    }
    
    // MARK: - Map View

    private var pausesRealisticTerrain: Bool {
        RealisticTerrainOverlayPolicy.isPaused(
            showsBikeLanes: bikeLanesOverlay != nil,
            showsContours: offlineMapManager.topographyOverlay != nil,
            showsSavedRoutePreview: previewLayoutID != nil,
            hasRouteCreationLine: routeCreation.isActive &&
                routeCreation.mapInput(polylines: routeCreationPolylines)?.polyline != nil,
            isNavigating: coordinator.isNavigating,
            hasCalculatedRoute: coordinator.currentRoute != nil,
            hasOfflineRoute: coordinator.offlineRoutePolyline != nil,
            hasDetour: coordinator.detourPolyline != nil
        )
    }

    private var realisticTerrainBinding: Binding<Bool> {
        Binding(
            get: {
                RealisticTerrainOverlayPolicy.displayedValue(
                    preference: usesRealisticMapElevation,
                    isPaused: pausesRealisticTerrain
                )
            },
            set: { requested in
                let preference = RealisticTerrainOverlayPolicy.preference(
                    afterRequesting: requested,
                    current: usesRealisticMapElevation,
                    isPaused: pausesRealisticTerrain
                )
                if preference != usesRealisticMapElevation {
                    usesRealisticMapElevation = preference
                }
            }
        )
    }

    private var bikeLanesOverlay: MKTileOverlay? {
        showsBikeLanes ? bikeLanesTileSource : nil
    }

    private func mapView(
        selectionFrame: CGRect?,
        routePlanningBottomPadding: CGFloat,
        savedRoutePreviewBottomPadding: CGFloat?,
        routeCreationBottomPadding: CGFloat?
    ) -> some View {
        let canSelectDestination = !coordinator.isNavigating && !offlineMapManager.isMapAreaSelectionActive
            && !onlinePlaces.isActive && !routeCreation.isActive
        let isCreatingRoute = routeCreation.isActive && !coordinator.isNavigating

        return MapViewContainer(
            appearance: mapAppearance,
            controlState: mapViewControlState,
            location: coordinator.currentLocation,
            route: coordinator.currentRoute,
            routeAlternatives: coordinator.routeAlternatives.map {
                MapRouteAlternative(id: $0.id, route: $0.route)
            },
            selectedRouteAlternativeID:
                coordinator.selectedRouteAlternativeID,
            routePlanningBottomPadding: routePlanningBottomPadding,
            simulatedPosition: coordinator.simulatedPosition,
            isSimulationMode: coordinator.isSimulationMode,
            isNavigating: coordinator.isNavigating,
            isUserLocationAuthorized: coordinator.isLocationAuthorized,
            offlineMapSelectionFrame: selectionFrame,
            onMapTapped: {
                if isSearchPanelExpanded && !onlinePlaces.isActive {
                    isSearchPanelExpanded = false
                }
            },
            onRouteAlternativeSelected: {
                coordinator.selectRouteAlternative($0)
            },
            onOfflineMapSelectionBoundsChanged: { bounds in
                offlineMapManager.updateMapAreaSelection(bounds: bounds)
            },
            onDestinationSelected: canSelectDestination ? MapDestinationSelection.handler(
                store: coordinator.destinationStore,
                navigate: { destination, mapLocation in
                    clearSavedRoutePreview()
                    coordinator.handleDestinationSelection(destination: destination, mapLocation: mapLocation)
                }
            ) : nil,
            savedRoutePreview: visibleRideMapPreview?.overlay ?? visibleSavedRouteMapPreview?.overlay,
            savedRoutePreviewBottomPadding: savedRoutePreviewBottomPadding,
            isRouteCalculationActive: coordinator.routeCalculation.isCalculating,
            topographyOverlay: offlineMapManager.topographyOverlay,
            bikeLanesOverlay: bikeLanesOverlay,
            offlineNavigationPolyline: coordinator.offlineRoutePolyline,
            offlineNavigationStretches: coordinator.offlineRouteStretches.map {
                MapRouteStretch(kind: $0.kind == .walk ? .walk : .ferry, polyline: $0.polyline)
            },
            detourPolyline: coordinator.detourPolyline,
            socialRiders: social.visibleRiders.filter { $0.id != social.profile?.id },
            socialPhotos: social.photos,
            socialMarkerStyle: SocialMapMarkerStyle(
                scale: .resolved(friendMarkerScale)
            ),
            onlinePOIItems: onlinePlaces.items,
            selectedOnlinePOI: onlinePlaces.selectedItem,
            isOnlinePOISearchActive: onlinePlaces.isActive,
            onOnlinePOISelected: { onlinePlaces.select($0) },
            routeCreation: isCreatingRoute
                ? routeCreation.mapInput(polylines: routeCreationPolylines)
                : nil,
            routeCreationBottomPadding: routeCreationBottomPadding,
            routeCreationLeadingPadding: routeCreationLeadingPadding,
            onRouteCreationLongPress: isCreatingRoute
                ? { addRouteCreationStop(at: $0) }
                : nil,
            onRouteCreationStopRemoval: isCreatingRoute
                ? { routeCreation.removeOrClear(stopID: $0) }
                : nil,
            onRouteCreationAlternativeSelected: isCreatingRoute
                ? { routeCreation.selectAlternative(routeID: $0) }
                : nil
        )
    }

    private func mapRoutePlanningBottomPadding(
        in proxy: GeometryProxy
    ) -> CGFloat {
        guard workoutStore.presentation.isWorkoutActive else {
            return 280
        }
        return RideSheetLayoutPolicy.compactHeight(
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
            maximumHeight: proxy.size.height
        ) + proxy.safeAreaInsets.bottom + 32
    }

    private func offlineMapSelectionFrame(in size: CGSize) -> CGRect {
        let defaultLength = defaultOfflineMapSelectionSideLength(in: size)
        let width = offlineMapSelectionWidth ?? defaultLength
        let height = offlineMapSelectionHeight ?? defaultLength
        let centerY = offlineMapSelectionCenterY ?? size.height / 2
        return CGRect(
            x: (size.width - width) / 2,
            y: centerY - height / 2,
            width: width,
            height: height
        )
    }

    private func defaultOfflineMapSelectionSideLength(in size: CGSize) -> CGFloat {
        min(max(size.width - 48, 180), min(360, size.height * 0.46))
    }

    private func offlineMapSelectionOverlay(selectionFrame: CGRect) -> some View {
        ZStack(alignment: .top) {
            Rectangle()
                .fill(Color.black.opacity(0.10))
                .allowsHitTesting(false)

            RoundedRectangle(cornerRadius: 8)
                .fill(Color.white.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.white, lineWidth: 2)
                )
                .frame(width: selectionFrame.width, height: selectionFrame.height)
                .position(x: selectionFrame.midX, y: selectionFrame.midY)
                .shadow(color: .black.opacity(0.25), radius: 8, x: 0, y: 2)
                .allowsHitTesting(false)

            offlineMapSelectionResizeHandle(edge: .top, selectionFrame: selectionFrame)
                .position(x: selectionFrame.midX, y: selectionFrame.minY)

            offlineMapSelectionResizeHandle(edge: .bottom, selectionFrame: selectionFrame)
                .position(x: selectionFrame.midX, y: selectionFrame.maxY)

            VStack(spacing: 10) {
                if offlineMapManager.canRequestTopographicMap {
                    Picker(
                        "Map detail",
                        selection: $offlineMapManager.includeTopographyInNewMaps
                    ) {
                        Text("Standard").tag(false)
                        Text("Topographic · Free").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityHint(
                        "Topographic maps add offline contours to the iPhone and both Bicino map screens."
                    )
                    if offlineMapManager.includeTopographyInNewMaps &&
                        coordinator.bleManager.hasReceivedDeviceCapabilities &&
                        !coordinator.bleManager.supportsTopographicContours {
                        Text("Update your Bicino's firmware to install topographic maps.")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                HStack(spacing: 12) {
                    Button {
                        offlineMapManager.cancelMapAreaSelection()
                    } label: {
                        Label("Cancel", systemImage: "xmark")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        offlineMapManager.createJobFromSelectedMapArea(
                            bleManager: coordinator.bleManager
                        )
                    } label: {
                        Label("Download Area", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        offlineMapManager.selectedMapBounds == nil ||
                        (offlineMapManager.includeTopographyInNewMaps &&
                         coordinator.bleManager.hasReceivedDeviceCapabilities &&
                         !coordinator.bleManager.supportsTopographicContours)
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding(.top, 70)
        }
        .ignoresSafeArea()
        .zIndex(20)
    }

    private func offlineMapSelectionResizeHandle(
        edge: OfflineMapSelectionResizeEdge,
        selectionFrame: CGRect
    ) -> some View {
        Capsule()
            .fill(.regularMaterial)
            .overlay(
                Capsule()
                    .stroke(Color.white.opacity(0.8), lineWidth: 1)
            )
            .frame(width: 92, height: 28)
            .overlay(
                Image(systemName: "line.3.horizontal")
                    .font(.caption.weight(.bold))
                    .foregroundColor(.primary)
            )
            .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 2)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        resizeOfflineMapSelection(
                            edge: edge,
                            translation: value.translation.height,
                            currentFrame: selectionFrame
                        )
                    }
                    .onEnded { _ in
                        offlineMapSelectionDragStartFrame = nil
                    }
            )
            .accessibilityLabel(edge == .top ? "Resize map area top edge" : "Resize map area bottom edge")
    }

    private func resizeOfflineMapSelection(
        edge: OfflineMapSelectionResizeEdge,
        translation: CGFloat,
        currentFrame: CGRect
    ) {
        let startFrame = offlineMapSelectionDragStartFrame ?? currentFrame
        if offlineMapSelectionDragStartFrame == nil {
            offlineMapSelectionDragStartFrame = startFrame
        }

        let minHeight: CGFloat = 160
        let maxHeight = min(UIScreen.main.bounds.height - 180, 640)
        let rawHeight: CGFloat
        let fixedEdge: CGFloat

        switch edge {
        case .top:
            fixedEdge = startFrame.maxY
            rawHeight = startFrame.height - translation
            let height = min(max(rawHeight, minHeight), maxHeight)
            offlineMapSelectionWidth = startFrame.width
            offlineMapSelectionHeight = height
            offlineMapSelectionCenterY = fixedEdge - height / 2
        case .bottom:
            fixedEdge = startFrame.minY
            rawHeight = startFrame.height + translation
            let height = min(max(rawHeight, minHeight), maxHeight)
            offlineMapSelectionWidth = startFrame.width
            offlineMapSelectionHeight = height
            offlineMapSelectionCenterY = fixedEdge + height / 2
        }
    }
}

/// Where the Create a Route panel is, so the map fits stops above or beside it.
private struct RouteCreatorPanelFrameKey: PreferenceKey {
    static let defaultValue: CGRect? = nil

    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        value = nextValue() ?? value
    }
}

private struct DeviceSoundMapButton: View {
    @ObservedObject var bleManager: BLEManager

    var body: some View {
        Button {
            bleManager.playSelectedDeviceSound()
        } label: {
            Image(systemName: bleManager.selectedDeviceSound.systemImage)
                .font(.title3.weight(.semibold))
                .foregroundColor(.accentColor)
                .frame(width: 52, height: 52)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().stroke(Color.primary.opacity(0.1), lineWidth: 1))
                .shadow(color: .black.opacity(0.18), radius: 5, x: 0, y: 2)
        }
        .buttonStyle(.plain)
        .disabled(!bleManager.isNavigationReady)
        .opacity(bleManager.isNavigationReady ? 1 : 0.5)
        .accessibilityLabel("Play \(bleManager.selectedDeviceSound.title)")
    }
}

private enum OfflineMapSelectionResizeEdge {
    case top
    case bottom
}

// MARK: - Preview

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView(workoutSessionCoordinator: WorkoutSessionCoordinator(
            watch: WorkoutMirrorManager(),
            watchAvailability: WorkoutWatchAvailabilityMonitor()
        ))
    }
}
