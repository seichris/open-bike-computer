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

struct ContentView: View {
    @EnvironmentObject private var social: SocialCoordinator
    @State private var terrainExperiment: TerrainMapStyle?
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
    
    @State private var sourceAddress = ""
    @State private var destinationAddress = ""
    @State private var savedRouteMapPreview: SavedRouteMapPreview?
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
    /// The Create a Route panel's top edge on screen.
    @State private var routeCreatorPanelTop: CGFloat?
    @State private var routeCreationPolylines = RouteCreationPolylineCache()
    @State private var dismissedOfflineMapOnboarding = false
    @State private var confirmedDeviceMapMissing = false
    @State private var confirmedMapSwitchKey: String?
    @State private var dismissedMapSwitchKey: String?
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
    @AppStorage("offlineMapOnboarding.existingInstallMigrationCompleted.v1")
    private var hasMigratedExistingInstallOnboarding = false
    @AppStorage(IPhoneMapAppearance.baseStyleDefaultsKey)
    private var iPhoneMapBaseStyleRawValue =
        IPhoneMapAppearance.defaultValue.baseStyle.rawValue
    @AppStorage(IPhoneMapAppearance.realisticElevationDefaultsKey)
    private var usesRealisticMapElevation =
        IPhoneMapAppearance.defaultValue.usesRealisticElevation
    @AppStorage("iphoneMapAppearance.bikeLanes.v1")
    private var showsBikeLanes = false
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
                    topOverlay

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

                    if showsSupplementaryMapChrome {
                        HStack {
                            Spacer()
                            mapControlCluster
                        }
                        // An overlay adds no height, so expanded destination
                        // search keeps its layout. The attribution hides with
                        // the rest of the map chrome, like MapKit's legal label.
                        .overlay(alignment: .bottomLeading) {
                            if bikeLanesOverlay != nil { bikeLanesAttribution }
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
                                value: visibleSavedRouteMapPreview.map {
                                    SavedRoutePreviewLayout(
                                        identity: $0.layoutIdentity,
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
        .onChange(of: savedRouteMapPreview?.identity) { identity in
            if identity == nil { synchronizeRideMetricsSheet() }
        }
        .onChange(of: routeCreation.isActive) { isActive in
            routeCreatorPanelTop = nil
            if !isActive { synchronizeRideMetricsSheet() }
        }
        .onPreferenceChange(RouteCreatorPanelTopKey.self) { top in
            Task { @MainActor in
                guard routeCreation.isActive, let top, top.isFinite,
                      routeCreatorPanelTop != top else { return }
                routeCreatorPanelTop = top
            }
        }
        .task {
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--orchard-bench-listen") {
                while !Task.isCancelled {
                    if coordinator.bleManager.isNavigationReady && !coordinator.isNavigating {
                        await runWiderSingaporeDemoIfRequested()
                    }
                    try? await Task.sleep(for: .milliseconds(750))
                }
                return
            }

            let captureElevatedMap = ProcessInfo.processInfo.arguments.contains("--capture-dubai-elevated-map")
            let restoreDemoZoom = ProcessInfo.processInfo.arguments.contains("--restore-dubai-map-zoom")
            if captureElevatedMap || restoreDemoZoom || ProcessInfo.processInfo.arguments.contains("--capture-dubai-standalone-map") {
                await captureDubaiStandaloneMap(elevated: captureElevatedMap || restoreDemoZoom, restoreZoomOnly: restoreDemoZoom)
                return
            }

            if let landmark = ProcessInfo.processInfo.arguments.first(where: {
                $0.hasPrefix("--record-landmark-ride=")
            }) {
                await runLandmarkRide(String(landmark.dropFirst("--record-landmark-ride=".count)))
                return
            }
            if ProcessInfo.processInfo.arguments.contains("--timed-dubai-road-replay") {
                await runTimedRoadReplay()
                return
            }

            if let selection = ProcessInfo.processInfo.arguments.first(where: {
                $0.hasPrefix("--orchard-installed-map=")
            }) {
                await selectInstalledOrchardVideoMap(String(selection.dropFirst("--orchard-installed-map=".count)))
                return
            }
            await runSavedRouteDetourAcceptanceIfRequested()
            await runWiderSingaporeDemoIfRequested()

            let demoRequest = URL.documentsDirectory.appendingPathComponent("capture-singapore-175.request")
            if FileManager.default.fileExists(atPath: demoRequest.path),
               (try? FileManager.default.removeItem(at: demoRequest)) != nil {
                await SecureRendererBenchmarkController.captureSingaporeDemo(coordinator: coordinator)
            }

            let benchmark = URL.documentsDirectory.appendingPathComponent("benchmark-singapore-175.request")
            if FileManager.default.fileExists(atPath: benchmark.path),
               (try? FileManager.default.removeItem(at: benchmark)) != nil {
                await SecureRendererBenchmarkController.benchmarkSingaporeBuildings(coordinator: coordinator)
            }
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
                } ?? "Add Map"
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
        guard !savedRoutePreviewIsBlocked,
              let preview = savedRouteMapPreview,
              preview.deleteAfter.map({ Date() < $0 }) ?? true else { return nil }
        return preview
    }

    private func showSavedRouteMapPreview(_ selection: SavedRouteMapSelection) throws {
        guard !coordinator.isNavigating else { throw SavedRouteMapError.navigationActive }
        guard !savedRoutePreviewIsBlocked else { throw SavedRouteMapError.planningActive }
        let preview = try SavedRouteMapPreviewFactory.make(selection)
        if savedRouteMapPreview?.identity != preview.identity {
            savedRoutePreviewBottomHeight = nil
        }
        if routeCreation.isActive { routeCreation.end() }
        savedRouteMapPreview = preview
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
        savedRouteMapPreview = preview
        isSearchPanelExpanded = false
        presentedSheet = nil
    }

    private func startOfflineRouteFromLibrary(_ summary: PlannedRouteSummaryV1) throws {
        guard !offlineMapManager.isMapAreaSelectionActive else { throw SavedRouteMapError.planningActive }
        let archive = try routeLibrary.offlineArchive(for: summary)
        try coordinator.startOfflineNavigation(archive)
        clearSavedRoutePreview()
        isSearchPanelExpanded = false
        presentedSheet = nil
    }

#if DEBUG
    /// DEBUG only: `--saved-route-acceptance-gpx=<file in Documents>` imports
    /// that GPX and starts it as a saved route, for scripted on-device detour
    /// acceptance with simulated location. Release builds never compile it.
    private func runWiderSingaporeDemoIfRequested() async {
        let documents = URL.documentsDirectory
        let request = documents.appendingPathComponent("wide-singapore-175.request")
        guard let requestText = try? String(contentsOf: request, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              (try? FileManager.default.removeItem(at: request)) != nil else { return }
        let requestFields = requestText.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        let suppliedAction = requestFields[0]
        let isDubai = suppliedAction.hasPrefix("dubai-")
        let action = isDubai ? String(suppliedAction.dropFirst("dubai-".count)) : suppliedAction
        let progressURL = documents.appendingPathComponent(
            isDubai ? "downtown-dubai-map-progress.txt" : "wide-singapore-map-progress.txt"
        )
        func note(_ text: String) {
            try? Data(text.utf8).write(to: progressURL, options: .atomic)
        }

        let ble = coordinator.bleManager
        let map = offlineMapManager
        let bounds = isDubai
            ? OfflineMapBounds(minLon: 55.244, minLat: 25.169, maxLon: 55.308, maxLat: 25.233)
            : OfflineMapBounds(minLon: 103.815, minLat: 1.2948, maxLon: 103.852, maxLat: 1.3138)
        func cachedWiderMap() -> (URL, String)? {
            for url in map.cachedPackURLs where url.pathExtension == "bmap" {
                guard let manifest = OfflineMapPackPreviewReader.manifest(for: url),
                      let id = manifest.mapId,
                      let area = manifest.previewBounds,
                      abs(area.minLongitude - bounds.minLon) < 0.0001,
                      abs(area.maxLongitude - bounds.maxLon) < 0.0001,
                      abs(area.minLatitude - bounds.minLat) < 0.0001,
                      abs(area.maxLatitude - bounds.maxLat) < 0.0001,
                      (manifest.target?.formatVersion ?? 0) >= 3 else { continue }
                return (url, id)
            }
            return nil
        }

        note("Waiting for Bicino One")
        for tick in 0..<45 {
            if ble.isNavigationReady, ble.hasReceivedDeviceCapabilities, !map.isBusy { break }
            if tick == 8, (isDubai || action == "capture-forward-map-design"), !ble.isNavigationReady,
               ble.knownDevices.contains(where: {
                   $0.deviceID == ble.activeDeviceID && BicinoReplayTarget.matches($0.shortIdentifier)
               }) {
                ble.reconnectToLastDevice()
            }
            if ble.isNavigationReady, tick % 3 == 0 {
                _ = ble.requestDeviceCapabilities()
                _ = ble.requestMapTransferStatus()
            }
            try? await Task.sleep(for: .seconds(1))
        }
        guard ble.isNavigationReady,
              ble.knownDevices.contains(where: {
                  $0.deviceID == ble.activeDeviceID && BicinoReplayTarget.matches($0.shortIdentifier)
              }),
              !coordinator.isNavigating else {
            let expectedActive = ble.knownDevices.contains {
                $0.deviceID == ble.activeDeviceID && BicinoReplayTarget.matches($0.shortIdentifier)
            }
            note("Failed: Bicino One must be connected with navigation idle. BLE connected=\(ble.isConnected), navigation ready=\(ble.isNavigationReady), Bicino One selected=\(expectedActive), navigating=\(coordinator.isNavigating)")
            return
        }

        switch action {
        case "select" where isDubai:
            var inventory: DeviceMapLibrary?
            for tick in 0..<50 {
                if let library = ble.deviceMapLibrary, library.isComplete {
                    inventory = library
                    break
                }
                if tick % 10 == 0 { _ = ble.requestDeviceMapLibrary() }
                try? await Task.sleep(for: .seconds(1))
            }
            guard let inventory else {
                note("Failed: Bicino One did not return its complete map inventory.")
                return
            }
            guard let installed = inventory.maps.first(where: {
                $0.mapID == "gcc-states-b5153b10f1" && $0.isAvailable
                    && $0.boundsE7 == [552165260, 251232583, 553233506, 252199386]
            }) else {
                note("Failed: The signed Downtown Dubai pack is missing from this device inventory.")
                return
            }
            do {
                if inventory.selectedSessionID != installed.sessionID {
                    _ = await ble.activateDeviceScreen(.show([.rideStats]))
                    do {
                        try await ble.performDeviceMapLibraryCommand(
                            "select", map: installed, timeoutSeconds: 140
                        )
                    } catch {
                        _ = await ble.activateDeviceScreen(.show([.mapPlusNavigation]))
                        throw error
                    }
                }
                _ = await ble.activateDeviceScreen(.show([.mapPlusNavigation]))
                for tick in 0..<24 {
                    if ble.mapTransferActiveMapId == installed.mapID,
                       ble.deviceMapLibrary?.selectedSessionID == installed.sessionID {
                        note("Active \(installed.mapID)")
                        return
                    }
                    if tick % 6 == 0 { _ = ble.requestMapTransferStatus() }
                    try? await Task.sleep(for: .seconds(1))
                }
                note("Failed: The device did not confirm the Downtown Dubai pack as active.")
            } catch {
                note("Failed: \(error.localizedDescription)")
            }
        case "generate", "production":
            let previousServer = map.serverURLString
            defer { map.serverURLString = previousServer }
            if action == "production" {
                for _ in 0..<10 where map.hasPendingMapJob && map.currentJob == nil {
                    try? await Task.sleep(for: .seconds(1))
                }
                if map.hasPendingMapJob {
                    guard let failed = map.currentJob, failed.status == "failed",
                          failed.errorCode == "source_cache_unavailable",
                          let geometry = failed.geometry?.bounds,
                          geometry.count == bounds.apiArray.count,
                          zip(geometry, bounds.apiArray).allSatisfy({
                              abs($0.0 - $0.1) < 0.0001
                          }) else {
                        note("A separate map job is pending. Its state was preserved.")
                        return
                    }
                    map.forgetPendingMapJob()
                }
                map.serverURLString = OfflineMapServiceConfig.productionServerURLString
            }
            if let (url, id) = cachedWiderMap() {
                note("Ready \(id) \(url.lastPathComponent)")
                return
            }
            map.beginMapAreaSelection()
            map.updateMapAreaSelection(bounds: bounds)
            map.createJobFromSelectedMapArea(bleManager: ble)
            for _ in 0..<180 {
                if let (url, id) = cachedWiderMap() {
                    note("Ready \(id) \(url.lastPathComponent)")
                    return
                }
                if let error = map.errorMessage, !map.isBusy {
                    note("Failed to create the wider map: \(error) [\(map.currentJob?.errorCode ?? "unknown")]")
                    return
                }
                note("Generation: \(map.statusMessage); job: \(map.currentJob?.status ?? "none"); download: \(Int(map.downloadProgress * 100))%")
                try? await Task.sleep(for: .seconds(2))
            }
            note("The device app is still waiting for the wider map. \(map.statusMessage)")
        case "status":
            for _ in 0..<3 {
                _ = ble.requestMapTransferStatus()
                try? await Task.sleep(for: .seconds(1))
            }
            note("Active: \(ble.mapTransferActiveMapId); activation: \(ble.mapTransferActivationStatus); first: \(ble.mapTransferActivationOwnerRecoveryCode ?? "-"); terminal: \(ble.mapTransferActivationTerminalCode ?? "-"); detail: \(ble.mapTransferActivationError ?? "-")")
        case "install":
            guard ble.hasReceivedDeviceCapabilities else {
                note("Bicino One did not answer repeated map capability requests.")
                return
            }
            guard let (url, id) = cachedWiderMap() else {
                note("Failed: the signed wider map is missing from the iPhone.")
                return
            }
            if ble.mapTransferActiveMapId == id {
                note("Active \(id)")
                return
            }
            defer {
                Task { _ = await ble.activateDeviceScreen(.show([.mapPlusNavigation])) }
            }
            _ = await ble.activateDeviceScreen(.show([.rideStats]))
            map.transferCachedPack(at: url, bleManager: ble)
            func activationDetail() -> String {
                "activation: \(ble.mapTransferActivationStatus); first: \(ble.mapTransferActivationOwnerRecoveryCode ?? "-"); terminal: \(ble.mapTransferActivationTerminalCode ?? "-"); detail: \(ble.mapTransferActivationError ?? "-")"
            }
            for _ in 0..<180 {
                if ble.mapTransferActiveMapId == id, !map.isDeviceTransferBusy {
                    note("Active \(id)")
                    return
                }
                if let error = map.errorMessage, !map.isDeviceTransferBusy {
                    _ = ble.requestMapTransferStatus()
                    try? await Task.sleep(for: .seconds(1))
                    note("Failed to install the wider map: \(error); \(activationDetail())")
                    return
                }
                note("Install: \(map.statusMessage); progress: \(Int(map.transferProgress * 100))%; \(activationDetail())")
                try? await Task.sleep(for: .seconds(2))
            }
            note("The device app is still waiting for map activation. \(map.statusMessage)")
        case "friends", "friends-phone":
            guard let (_, id) = cachedWiderMap() else {
                note("The wider map is missing from the iPhone.")
                return
            }
            for tick in 0..<25 where ble.mapTransferActiveMapId != id {
                if tick % 4 == 0 { _ = ble.requestMapTransferStatus() }
                try? await Task.sleep(for: .seconds(1))
            }
            guard ble.mapTransferActiveMapId == id else {
                note("Bicino One has not reported the wider map as active.")
                return
            }
            await runSingaporeFriendsCapture(
                documents: documents, includeHardware: action == "friends", note: note)
        case "capture", "capture-zoom", "capture-forward", "capture-forward-2", "capture-forward-fixture",
             "capture-forward-ride", "capture-forward-resume13", "capture-forward-tail",
             "capture-forward-map-design":
            let environment = ProcessInfo.processInfo.environment
            let designProfiles = ["current", "design-night", "design-day", "design-night-predictive", "design-night-turns"]
            let replayRequest = requestFields.count == 5 ? requestFields : nil
            let requestedDesignProfile = replayRequest?[1] ?? environment["BICINO_MAP_REPLAY_PROFILE"] ?? "design-night"
            let designProfile = action == "capture-forward-map-design" && designProfiles.contains(requestedDesignProfile)
                ? requestedDesignProfile : nil
            let designZoom = UInt8(replayRequest?[2] ?? environment["BICINO_MAP_REPLAY_ZOOM"] ?? "2") ?? 2
            guard let (_, id) = cachedWiderMap() else {
                note("Failed: the new map receipt is unavailable.")
                return
            }
            note("Capturing on \(id)")
            await SecureRendererBenchmarkController.captureSingaporeDemo(
                coordinator: coordinator,
                expectedMapID: id,
                widerCapture: true,
                closeZoom: action != "capture",
                forwardOrchard: action.hasPrefix("capture-forward"),
                zoomLevel: designProfile != nil ? min(4, max(1, designZoom))
                    : (["capture-forward-2", "capture-forward-fixture"].contains(action) ? 2 : 1),
                exportOrchardFixture: action == "capture-forward-fixture",
                recordRide: designProfile != nil ||
                    ["capture-forward-ride", "capture-forward-resume13", "capture-forward-tail"].contains(action),
                rideStartMeters: action == "capture-forward-tail" ? 207.6
                    : (action == "capture-forward-resume13" ? 130.6 : nil),
                rideTail: action == "capture-forward-tail",
                mapDesignProfile: designProfile,
                mapDesignRestoreZoom: designProfile == nil ? nil : UInt8(replayRequest?[3] ?? environment["BICINO_MAP_REPLAY_RESTORE_ZOOM"] ?? ""),
                mapDesignTransport: replayRequest?[4] ?? environment["BICINO_MAP_REPLAY_TRANSPORT"]
            )
        default:
            note("Failed: unknown Singapore demo step.")
        }
    }

    private func runSingaporeFriendsCapture(
        documents: URL,
        includeHardware: Bool,
        note: (String) -> Void
    ) async {
        let center = CLLocation(latitude: SocialCoordinator.singaporeDemoLatitude,
                                longitude: SocialCoordinator.singaporeDemoLongitude)
        let ble = coordinator.bleManager
        for _ in 0..<25 {
            if let fix = coordinator.currentLocation, fix.distance(from: center) < 60 { break }
            try? await Task.sleep(for: .seconds(1))
        }
        guard let fix = coordinator.currentLocation,
              fix.distance(from: center) < 60, let map = mapViewControlState.mapView,
              ble.supportsGroupRiders, ble.supportsRemoteDeviceDebug else {
            note("Friends capture requires the Orchard location and hardware rider support.")
            return
        }
        let wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            social.clearSingaporeDemoFriends()
            UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled
        }
        func setDistance(_ distance: CLLocationDistance) {
            let camera = MKMapCamera(lookingAtCenter: center.coordinate, fromDistance: distance,
                                     pitch: 0, heading: 0)
            map.setCamera(camera, animated: false)
        }
        map.setUserTrackingMode(.none, animated: false)
        setDistance(680)
        social.stageSingaporeDemoFriends()
        let refreshRiders = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled else { return }
                social.stageSingaporeDemoFriends()
            }
        }
        defer { refreshRiders.cancel() }
        note("Six demo friends staged at public Orchard locations")
        if includeHardware {
            _ = await ble.activateDeviceScreen(.show([.map]))
            try? await Task.sleep(for: .seconds(8))
            await SecureRendererBenchmarkController.captureSingaporeFriends(coordinator: coordinator)
        }
        // The operator starts the physical iPhone recorder before requesting
        // the MapKit zoom. The request lives only in the app-local directory.
        let action = documents.appendingPathComponent("singapore-friends-camera.request")
        let expiry = Date().addingTimeInterval(330)
        while Date() < expiry, !Task.isCancelled {
            if let command = try? String(contentsOf: action, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               (try? FileManager.default.removeItem(at: action)) != nil {
                if command == "stop" { break }
                if command == "close" {
                    setDistance(680)
                    note("Friends close view ready")
                }
                if command == "zoom-out" {
                    let start = map.camera.centerCoordinateDistance
                    for step in 1...60 {
                        let t = Double(step) / 60
                        let fraction = t * t * (3 - 2 * t)
                        setDistance(start * pow(8800 / start, fraction))
                        try? await Task.sleep(for: .milliseconds(45))
                    }
                    note("Friends wide view ready")
                }
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        _ = await ble.activateDeviceScreen(.show([.mapPlusNavigation]))
        note("Friends demo ended")
    }

    private func selectInstalledOrchardVideoMap(_ name: String) async {
        let progress = URL.documentsDirectory.appendingPathComponent("orchard-installed-map-progress.txt")
        func report(_ text: String) {
            try? Data(text.utf8).write(to: progress, options: .atomic)
        }
        let orchard = (
            "malaysia-singapore-and-brunei-aa84750713",
            "805bf4b40698c9ecaa7c8cc2586b84de2d110da7dcde3d9f2bc611e06852c0e3",
            "e0e8a8ed6c441d56394d81208a2f9d565a46850490449242544def8ccad2420c"
        )
        let dubai = (
            "gcc-states-b5153b10f1",
            "a5162f6cd4ce38fe6404a73f1cf394e64351dd03f4405541169e26c765258fc1",
            "8c5a2de1189111accf93fda20327f863c62cd3f01762c381f36d2ebfc4129102"
        )
        let shanghai = (
            "shanghai-b170d1bfa9",
            "2f09e509efd42fa09785b6d61f98e97c009b70f7a1a7642a191915f6980970ff",
            "21be41f15b5fd64a74d96520b5a67b9c69bbf446c2db839970d4dde6c0af29d5"
        )
        guard ["singapore", "dubai", "shanghai"].contains(name) else { return }
        let target = name == "singapore" ? orchard : (name == "shanghai" ? shanghai : dubai)
        let previous = name == "singapore" ? dubai : (name == "shanghai" ? dubai : shanghai)
        let previousVersions = name == "dubai" ? [previous, orchard] : [previous]
        let ble = coordinator.bleManager
        let wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled }

        report("Waiting for the current map on Bicino One")
        for tick in 0..<40 {
            if ble.isNavigationReady && ble.hasFreshMapTransferStatus &&
                (previousVersions.contains(where: { $0.0 == ble.mapTransferActiveMapId }) || ble.mapTransferActiveMapId == target.0) {
                break
            }
            if tick % 5 == 0 && ble.isNavigationReady {
                _ = ble.requestMapTransferStatus()
            }
            try? await Task.sleep(for: .seconds(1))
        }
        guard ble.isNavigationReady, ble.hasFreshMapTransferStatus,
              !coordinator.isNavigating, !offlineMapManager.isDeviceTransferBusy,
              ble.knownDevices.contains(where: {
                  $0.deviceID == ble.activeDeviceID && BicinoReplayTarget.matches($0.shortIdentifier)
              }) else {
            report("Failed: Bicino One must be connected with navigation and transfers idle.")
            return
        }
        func active(_ version: (String, String, String)) -> Bool {
            ble.mapTransferActiveMapId == version.0 &&
                ble.mapTransferActiveSessionId == version.1 &&
                ble.activeMapManifestReceipt == version.2
        }
        if active(target) {
            report("Active \(target.0)")
            return
        }
        guard previousVersions.contains(where: active) else {
            report("Failed: The active map identity differs from the expected version.")
            return
        }
        _ = await ble.activateDeviceScreen(.show([.rideStats]))
        defer {
            Task { _ = await ble.activateDeviceScreen(.show([.mapPlusNavigation])) }
        }
        report("Reading the installed map inventory")
        _ = ble.requestDeviceMapLibrary()
        for tick in 0..<32 {
            if ble.deviceMapLibrary?.isComplete == true { break }
            if tick == 12 { _ = ble.requestDeviceMapLibrary() }
            try? await Task.sleep(for: .seconds(1))
        }
        guard let library = ble.deviceMapLibrary, library.isComplete,
              let installed = library.installed(mapID: target.0, manifestReceipt: target.2,
                                                signedManifestReceipt: target.1),
              installed.sessionID == target.1 else {
            report("Failed: The exact installed map was unavailable in the inventory.")
            return
        }
        do {
            report("Selecting the verified installed map on Bicino One")
            try await ble.performDeviceMapLibraryCommand("select", map: installed, timeoutSeconds: 135)
            for tick in 0..<20 {
                if active(target) {
                    report("Active \(target.0)")
                    return
                }
                if tick % 4 == 0 { _ = ble.requestMapTransferStatus() }
                try? await Task.sleep(for: .seconds(1))
            }
            report("Failed: The renderer did not confirm the selected map.")
        } catch {
            report("Failed: \(error.localizedDescription) [\(ble.deviceMapLibrary?.commandError ?? ble.mapTransferLastError ?? "unknown")]")
        }
    }

    private func captureDubaiStandaloneMap(elevated: Bool, restoreZoomOnly: Bool) async {
        let screenType: ConfiguredDeviceScreenType = elevated ? .mapPlusNavigation : .map
        let documents = URL.documentsDirectory
        let progress = documents.appendingPathComponent("dubai-standalone-map.txt")
        let finish = documents.appendingPathComponent("dubai-standalone-map-finish.request")
        try? FileManager.default.removeItem(at: finish)
        let ble = coordinator.bleManager
        let settings = ble.deviceScreenConfigurationController
        let savedIdle = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = savedIdle }
        func report(_ text: String) {
            try? Data(text.utf8).write(to: progress, options: .atomic)
        }
        report("Waiting for Bicino One")
        for tick in 0..<110 {
            if ble.isNavigationReady, ble.mapTransferActiveMapId == "gcc-states-b5153b10f1",
               settings.state == .ready { break }
            if tick % 9 == 0, ble.isNavigationReady {
                if case .failed = settings.state { settings.requestSnapshot() }
                _ = ble.requestMapTransferStatus()
            }
            try? await Task.sleep(for: .seconds(1))
        }
        let diagnostics = ble.debugLogText.split(separator: "\n").filter {
            $0.contains("trusted") || BicinoReplayTarget.observed(in: $0) ||
                $0.contains("Connected to:") || $0.contains("connection timed out")
        }
        try? Data(diagnostics.joined(separator: "\n").utf8).write(
            to: documents.appendingPathComponent("dubai-standalone-ble.txt"), options: .atomic
        )
        guard ble.isNavigationReady, !coordinator.isNavigating,
              ble.mapTransferActiveMapId == "gcc-states-b5153b10f1",
              ble.activeMapManifestReceipt == "8c5a2de1189111accf93fda20327f863c62cd3f01762c381f36d2ebfc4129102",
              ble.knownDevices.contains(where: { BicinoReplayTarget.matches($0.shortIdentifier) && $0.deviceID == ble.activeDeviceID }),
              settings.state == .ready, settings.draft == settings.acknowledgedDocument,
              var screen = settings.acknowledgedDocument?.instances.first(where: { $0.type == screenType }),
              let savedProfile = screen.mapProfile else {
            report("Failed: the saved Bicino One map screen is unavailable")
            return
        }
        func set(_ profile: DeviceScreenMapProfile) async -> Bool {
            if screen.mapProfile != profile {
                screen.mapProfile = profile
                settings.update(instance: screen)
                settings.save()
            }
            for _ in 0..<36 {
                if settings.acknowledgedDocument?.instances.first(where: { $0.id == screen.id })?.mapProfile == profile {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            return false
        }
        var profile = savedProfile
        if restoreZoomOnly {
            profile.zoomLevel = 1
            report(await set(profile) ? "Original guidance zoom restored" : "Failed: guidance zoom could not be restored")
            return
        }
        profile.zoomLevel = elevated ? 3 : 2
        if elevated {
            profile.birdsEyeEnabled = true
            profile.birdsEyePerspective = 1
            profile.buildings3DEnabled = true
            profile.rotationMode = 1
        }
        guard await set(profile) else {
            _ = await set(savedProfile)
            report("Failed: normal map zoom was not confirmed")
            return
        }
        _ = await ble.activateDeviceScreen(.show([screenType]))
        for tick in 0..<80 {
            _ = ble.sendGPSPosition(lat: 25.199442393950683, lon: 55.272602188042306,
                                    heading: 110, speedMetersPerSecond: 0,
                                    horizontalAccuracyMeters: 5, locationTimestamp: Date())
            if tick == 7 { report("Standalone Map ready") }
            if FileManager.default.fileExists(atPath: finish.path) { break }
            try? await Task.sleep(for: .seconds(1))
        }
        let restored = await set(savedProfile)
        _ = await ble.activateDeviceScreen(.show([.mapPlusNavigation]))
        report(restored ? "Standalone Map capture complete and settings restored" : "Failed: original Map zoom could not be confirmed")
    }

    private struct LandmarkRideFixture: Decodable {
        let name: String
        let street: String
        let mapID: String
        let mapReceipt: String
        let points: [RouteCoordinateV1]
        let zoom: UInt8
        let restoreZoom: UInt8?
        let speed: Double
        let seconds: Int
        let way: String
        let rightTurnCueEndIndex: Int?

        func route(distances: [Double]) throws -> NavigationRouteV1 {
            guard let first = points.first, let last = points.last,
                  let bounds = RouteBoundsV1.enclosing(points), let length = distances.last,
                  seconds == 30, speed.isFinite, (1...8).contains(speed),
                  (1...5).contains(zoom), length > speed * Double(seconds) + 15 else {
                throw NavigationRouteValidationError.invalidDistance
            }
            let steps: [NavigationRouteStepV1]
            if let turnEnd = rightTurnCueEndIndex {
                guard turnEnd > 0, turnEnd < points.count - 1,
                      distances.indices.contains(turnEnd) else {
                    throw NavigationRouteValidationError.invalidStepRange(index: 0)
                }
                steps = [
                    .init(id: 1, geometryStartIndex: 0, geometryEndIndex: turnEnd,
                          instruction: "Turn right", maneuver: .right, distanceMeters: distances[turnEnd]),
                    .init(id: 2, geometryStartIndex: turnEnd, geometryEndIndex: points.count - 1,
                          instruction: street, maneuver: .straight, distanceMeters: length - distances[turnEnd]),
                ]
            } else {
                steps = [.init(id: 1, geometryStartIndex: 0, geometryEndIndex: points.count - 1,
                               instruction: street, maneuver: .straight, distanceMeters: length)]
            }
            let route = NavigationRouteV1(
                id: UUID(), revision: 1,
                provider: RouteProviderMetadataV1(providerID: "debug.landmark-osm",
                                                 attribution: "OpenStreetMap contributors",
                                                 storageScope: .activeOnly),
                localeIdentifier: "en", transportType: .cycling,
                source: RouteEndpointV1(coordinate: first, label: street),
                destination: RouteEndpointV1(coordinate: last, label: name),
                bounds: bounds, distanceMeters: length, expectedTravelTimeSeconds: nil,
                name: name, points: points,
                steps: steps,
                normalizationVersion: 1
            )
            try route.validate()
            return route
        }

        func location(at distance: Double, distances: [Double], moving: Bool) -> CLLocation? {
            guard let i = distances.firstIndex(where: { $0 > distance }), i > 0 else { return nil }
            let start = points[i - 1]
            let end = points[i]
            let fraction = (distance - distances[i - 1]) / (distances[i] - distances[i - 1])
            let north = end.latitude - start.latitude
            let east = (end.longitude - start.longitude) * cos(start.latitude * .pi / 180)
            let course = (atan2(east, north) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
            return CLLocation(coordinate: .init(latitude: start.latitude + fraction * north,
                                                longitude: start.longitude + fraction * (end.longitude - start.longitude)),
                              altitude: 0, horizontalAccuracy: 5, verticalAccuracy: -1,
                              course: course, speed: moving ? speed : 0, timestamp: Date())
        }
    }

    private func runLandmarkRide(_ city: String) async {
        guard city == "bund" || city == "burj" else { return }
        let documents = URL.documentsDirectory
        let progress = documents.appendingPathComponent("landmark-\(city)-progress.txt")
        let signal = documents.appendingPathComponent("landmark-\(city)-start.request")
        var notes = ""
        func note(_ message: String) {
            notes += message + "\n"
            try? Data(notes.utf8).write(to: progress, options: .atomic)
        }
        let ble = coordinator.bleManager
        let settings = ble.deviceScreenConfigurationController
        let savedIdle = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = savedIdle }
        var started = false
        var restoreProfile: (UInt32, DeviceScreenMapProfile)?
        do {
            let fixture = try JSONDecoder().decode(
                LandmarkRideFixture.self,
                from: Data(contentsOf: documents.appendingPathComponent("landmark-\(city).json"))
            )
            let distances = NavigationGeometryV1.cumulativeDistances(for: fixture.points)
            let route = try fixture.route(distances: distances)
            note("Waiting for Bicino One and \(fixture.name)")
            let savedPeripheral = ble.knownDevices.first(where: { BicinoReplayTarget.matches($0.shortIdentifier) })?.peripheralIdentifier
            var reportedDiscovery = false
            let diagnosticStatus = documents.appendingPathComponent("landmark-\(city)-reconnect.txt")
            for tick in 0..<165 {
                if !reportedDiscovery, let savedPeripheral,
                   let found = ble.discoveredDevices.first(where: { BicinoReplayTarget.matches($0.shortIdentifier) }) {
                    note("Rediscovered Bicino One matches saved peripheral: \(found.peripheralIdentifier == savedPeripheral)")
                    reportedDiscovery = true
                }
                let reconnectEvents = ble.debugLogText.split(separator: "\n").filter { line in
                    ["Attempting to reconnect to last device", "Last device not found", "Cannot reconnect",
                     "Connecting to:", "Failed to connect", "didConnect", "Connection attempt cancelled",
                     "explicit discovery", "Connection error:"].contains { line.contains($0) } || BicinoReplayTarget.observed(in: line)
                }
                try? Data(reconnectEvents.joined(separator: "\n").utf8).write(to: diagnosticStatus, options: .atomic)
                if tick % 9 == 0, !ble.isConnecting, !ble.isConnected,
                   !ble.isExplicitDiscoveryPending, !ble.isDiscoveringDevices,
                   let target = ble.knownDevices.first(where: { BicinoReplayTarget.matches($0.shortIdentifier) }) {
                    ble.connect(to: target)
                }
                if ble.isNavigationReady, ble.mapTransferActiveMapId == fixture.mapID,
                   ble.activeMapManifestReceipt == fixture.mapReceipt { break }
                if tick % 5 == 0, ble.isNavigationReady { _ = ble.requestMapTransferStatus() }
                try await Task.sleep(for: .seconds(1))
            }
            guard ble.isNavigationReady, !coordinator.isNavigating,
                  ble.mapTransferActiveMapId == fixture.mapID,
                  ble.activeMapManifestReceipt == fixture.mapReceipt,
                  ble.knownDevices.contains(where: {
                    $0.deviceID == ble.activeDeviceID && BicinoReplayTarget.matches($0.shortIdentifier)
                  }) else {
                note("Failed: the intended landmark map is not active on Bicino One")
                return
            }
            var retriedSnapshot = false
            for _ in 0..<70 {
                if settings.state == .ready, settings.acknowledgedDocument != nil { break }
                if case .failed = settings.state, !retriedSnapshot {
                    settings.requestSnapshot()
                    retriedSnapshot = true
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            guard settings.state == .ready, settings.draft == settings.acknowledgedDocument,
                  var screen = settings.acknowledgedDocument?.instances.first(where: { $0.type == .mapPlusNavigation }),
                  var profile = screen.mapProfile else {
                note("Failed: Map + Navigation settings unavailable")
                return
            }
            var savedProfile = profile
            if let zoom = fixture.restoreZoom {
                savedProfile.zoomLevel = zoom
            }
            restoreProfile = (screen.id, savedProfile)
            profile.zoomLevel = fixture.zoom
            profile.routeLineWidth = 14
            profile.rotationMode = 1
            profile.labelDensity = 3
            screen.mapProfile = profile
            if settings.acknowledgedDocument?.instances.first(where: { $0.id == screen.id })?.mapProfile != profile {
                settings.update(instance: screen)
                settings.save()
                for _ in 0..<40 where settings.acknowledgedDocument?.instances.first(where: {
                    $0.id == screen.id
                })?.mapProfile != profile {
                    try await Task.sleep(for: .milliseconds(500))
                }
            }
            guard settings.acknowledgedDocument?.instances.first(where: { $0.id == screen.id })?.mapProfile == profile,
                  let first = fixture.location(at: 0, distances: distances, moving: false) else {
                throw NavigationRouteValidationError.insufficientGeometry
            }
            note("Map: \(fixture.mapID), zoom \(fixture.zoom), Course Up, route 14 px")
            note("Route: \(fixture.street) (OpenStreetMap way \(fixture.way))")
            _ = await ble.activateDeviceScreen(.show([.mapPlusNavigation]))
            if FileManager.default.fileExists(atPath: signal.path) {
                try FileManager.default.removeItem(at: signal)
            }
            try coordinator.startTimedRoadReplay(route)
            started = true
            guard coordinator.applyTimedRoadReplayFix(first, replacement: nil) else {
                throw NavigationRouteValidationError.insufficientGeometry
            }
            note("Panel video ready")
            var signaled = false
            for tick in 0..<220 {
                if FileManager.default.fileExists(atPath: signal.path) {
                    try FileManager.default.removeItem(at: signal)
                    signaled = true
                    break
                }
                if tick % 4 == 0 {
                    if let hold = fixture.location(at: 0, distances: distances, moving: false) {
                        _ = coordinator.applyTimedRoadReplayFix(hold, replacement: nil)
                    }
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            guard signaled else { throw CancellationError() }
            let clock = ContinuousClock()
            let start = clock.now
            note("Panel video ride started ms=\(Int64(Date().timeIntervalSince1970 * 1000))")
            for second in 0...fixture.seconds {
                try await clock.sleep(until: start.advanced(by: .seconds(second)))
                guard ble.isNavigationReady,
                      let location = fixture.location(at: Double(second) * fixture.speed,
                                                      distances: distances, moving: true),
                      coordinator.applyTimedRoadReplayFix(location, replacement: nil) else {
                    throw CancellationError()
                }
            }
            note("Panel video ride ended ms=\(Int64(Date().timeIntervalSince1970 * 1000))")
        } catch {
            note("Failed: Landmark replay error: \(error.localizedDescription)")
        }

        if started { coordinator.stopNavigation() }
        if let (id, profile) = restoreProfile,
           var screen = settings.acknowledgedDocument?.instances.first(where: { $0.id == id }),
           screen.mapProfile != profile {
            screen.mapProfile = profile
            settings.update(instance: screen)
            settings.save()
            for _ in 0..<35 where settings.acknowledgedDocument?.instances.first(where: {
                $0.id == id
            })?.mapProfile != profile {
                try? await Task.sleep(for: .milliseconds(500))
            }
            if settings.acknowledgedDocument?.instances.first(where: { $0.id == id })?.mapProfile == profile {
                note("Map settings restored")
            } else {
                note("Map settings restoration could not be confirmed")
            }
        }
        note("Replay cleanup complete")
    }

    private struct TimedRoadReplayFixture: Decodable {
        struct Fix: Decodable {
            let position: RouteCoordinateV1
            let course: Double
            let speed: Double
        }

        let name: String
        let mapID: String
        let initial: [RouteCoordinateV1]
        let initialSteps: [NavigationRouteStepV1]
        let replacement: [RouteCoordinateV1]
        let replacementSteps: [NavigationRouteStepV1]
        let replacementSecond: Int
        let samples: [Fix]

        func route(
            points: [RouteCoordinateV1], steps: [NavigationRouteStepV1]
        ) throws -> NavigationRouteV1 {
            guard let first = points.first, let last = points.last,
                  let bounds = RouteBoundsV1.enclosing(points) else {
                throw NavigationRouteValidationError.insufficientGeometry
            }
            let route = NavigationRouteV1(
                id: UUID(), revision: 1, provider: RouteProviderPolicyV1.importedGPX,
                localeIdentifier: "en_AE", transportType: .cycling,
                source: RouteEndpointV1(coordinate: first, label: "Downtown Dubai"),
                destination: RouteEndpointV1(coordinate: last, label: "Dubai Tour"),
                bounds: bounds, distanceMeters: NavigationGeometryV1.cumulativeDistances(for: points).last ?? 0,
                expectedTravelTimeSeconds: nil, name: name, points: points, steps: steps,
                normalizationVersion: 1
            )
            try route.validate()
            return route
        }
    }

    private func runTimedRoadReplay() async {
        let documents = URL.documentsDirectory
        let progress = documents.appendingPathComponent("timed-dubai-road-progress.txt")
        func report(_ text: String) {
            try? Data(text.utf8).write(to: progress, options: .atomic)
        }
        let ble = coordinator.bleManager
        let previousIdleTimer = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        var started = false
        defer {
            if started { coordinator.stopNavigation() }
            UIApplication.shared.isIdleTimerDisabled = previousIdleTimer
        }

        do {
            let url = documents.appendingPathComponent("downtown-road-replay.json")
            let fixture = try JSONDecoder().decode(TimedRoadReplayFixture.self, from: Data(contentsOf: url))
            guard fixture.samples.count == 601,
                  fixture.samples.indices.contains(fixture.replacementSecond) else {
                report("Failed: unexpected replay timing")
                return
            }
            let route = try fixture.route(points: fixture.initial, steps: fixture.initialSteps)
            let replacement = try fixture.route(points: fixture.replacement, steps: fixture.replacementSteps)
            report("Waiting for Bicino One and the Downtown Dubai map")
            for tick in 0..<55 {
                if ble.isNavigationReady, ble.mapTransferActiveMapId == fixture.mapID { break }
                if tick % 6 == 0, ble.isNavigationReady { _ = ble.requestMapTransferStatus() }
                try await Task.sleep(for: .seconds(1))
            }
            guard ble.isNavigationReady, !coordinator.isNavigating,
                  ble.mapTransferActiveMapId == fixture.mapID,
                  ble.knownDevices.contains(where: {
                      $0.deviceID == ble.activeDeviceID && BicinoReplayTarget.matches($0.shortIdentifier)
                  }) else {
                report("Failed: Bicino One must be connected with the Dubai map active and navigation idle")
                return
            }
            _ = await ble.activateDeviceScreen(.show([.mapPlusNavigation]))
            try coordinator.startTimedRoadReplay(route)
            started = true
            let clock = ContinuousClock()
            let start = clock.now
            var maxDelayMs = 0.0
            var routeUpdated = false
            for (second, fix) in fixture.samples.enumerated() {
                let deadline = start.advanced(by: .seconds(second))
                try await clock.sleep(until: deadline)
                let delay = deadline.duration(to: clock.now).components
                maxDelayMs = max(maxDelayMs, Double(delay.seconds) * 1000 + Double(delay.attoseconds) / 1e15)
                guard ble.isNavigationReady else {
                    report("Failed: Bluetooth disconnected at second \(second)")
                    return
                }
                let location = CLLocation(
                    coordinate: .init(latitude: fix.position.latitude, longitude: fix.position.longitude),
                    altitude: 0, horizontalAccuracy: 5, verticalAccuracy: -1,
                    course: fix.course, speed: fix.speed, timestamp: Date()
                )
                let update = second == fixture.replacementSecond ? replacement : nil
                guard coordinator.applyTimedRoadReplayFix(location, replacement: update) else {
                    report("Failed: navigation rejected the replay at second \(second)")
                    return
                }
                if update != nil {
                    routeUpdated = true
                    report("Destination changed at second \(second)")
                } else if second == 225 {
                    report("Stopped at second 225")
                } else if second == 236 {
                    report("Resumed at second 236")
                } else if second.isMultiple(of: 15) {
                    report("Replaying second \(second) of 600")
                }
            }
            coordinator.stopNavigation()
            started = false
            report("Complete: 601 GPS fixes, 600 seconds, destination update \(routeUpdated), max scheduler lag \(Int(maxDelayMs)) ms")
        } catch {
            report("Failed: \(error.localizedDescription)")
        }
    }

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
        savedRouteMapPreview = nil
        savedRoutePreviewBottomHeight = nil
    }

    private func updateSavedRoutePreviewLayout(_ layout: SavedRoutePreviewLayout?) {
        guard let layout,
              layout.identity == visibleSavedRouteMapPreview?.layoutIdentity,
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
            return "Open Bicino on iPhone and make sure Apple Watch is reachable."
        case .sessionMismatch:
            return "The detected ride no longer matches the active workout."
        case .rejected:
            return "The ride action was not accepted."
        case .stale:
            return "The ride action expired before it could be confirmed."
        case .none, .accepted:
            return "The ride action could not be completed."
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
                  savedRouteMapPreview == nil,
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
            "savedPreviewReserved": savedRouteMapPreview != nil,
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
              savedRouteMapPreview == nil,
              !routeCreation.isActive else {
            isSheetDismissalInFlight = false
            presentNearbyBicinoIfEligible()
            return
        }
        Task { @MainActor in
            await Task.yield()
            guard scenePhase == .active,
                  presentedSheet == nil,
                  savedRouteMapPreview == nil,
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
                    savedRouteMapPreview != nil ||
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
            hasSavedRouteMapPreview: savedRouteMapPreview != nil,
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
                    "The GPX route could not be imported."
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

    /// The map covered below the panel's top edge, keyboard included. Nil
    /// while searching, so the map does not move under the keyboard.
    private func routeCreationBottomPadding(in proxy: GeometryProxy) -> CGFloat? {
        guard !isRouteCreatorSearching, let top = routeCreatorPanelTop else { return nil }
        let screenBottom = proxy.frame(in: .global).maxY + proxy.safeAreaInsets.bottom
        return max(screenBottom - top, 0) + 12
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
              DeviceDestinationLocationPolicy.isUsable(location) else { return .none }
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

    private var shouldShowMapSwitchPrompt: Bool {
        guard let key = mapSwitchPromptKey else { return false }
        return key == confirmedMapSwitchKey && key != dismissedMapSwitchKey &&
            hasCompletedFirstRunWelcome && isOfflineMapOnboardingStatePrepared &&
            scenePhase == .active && presentedSheet == nil && !isSheetDismissalInFlight &&
            !coordinator.isNavigating && !workoutStore.shouldMaintainWorkoutServices &&
            !offlineMapManager.isMapAreaSelectionActive && !offlineMapManager.isBusy &&
            !offlineMapManager.isDeviceTransferBusy && !offlineMapManager.hasActiveBackgroundUpload &&
            !offlineMapManager.hasPendingMapJob && offlineMapManager.currentJob == nil &&
            offlineMapManager.downloadedPackURL == nil && offlineMapManager.errorMessage == nil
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
        OfflineMapOnboardingPolicy.visibleStep(
            presentation: offlineMapOnboardingPresentation,
            isStatePrepared: isOfflineMapOnboardingStatePrepared,
            isDismissed: dismissedOfflineMapOnboarding,
            isMapAreaSelectionActive:
                offlineMapManager.isMapAreaSelectionActive,
            isOfflineMapOperationBlocking:
                offlineMapManager.isBusy ||
                offlineMapManager.hasPendingMapJob ||
                offlineMapManager.currentJob != nil ||
                offlineMapManager.downloadedPackURL != nil ||
                offlineMapManager.errorMessage != nil
        )
    }

    private func beginOnboardingMapSelection() {
        hasCompletedFirstRunWelcome = true
        hasCompletedFirstRunLocationStep = true
        offlineMapManager.beginMapAreaSelection()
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
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .mapOverlayGlassSurface(cornerRadius: 26)
    }

    private var mapControlRailContent: some View {
        VStack(spacing: 0) {
            Button(action: { presentedSheet = .settings }) {
                mapControlIcon(
                    "gearshape.fill",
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

    private var hasFirmwareUpdateAvailable: Bool {
        guard let manifest = firmwareUpdateManager.latestManifest else {
            return false
        }
        return firmwareUpdateManager.isNewerUpdateAvailable(
            manifest,
            bleManager: coordinator.bleManager
        )
    }

    private func mapControlIcon(
        _ systemName: String,
        showsNotificationDot: Bool = false
    ) -> some View {
        ZStack(alignment: .topTrailing) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)

            if showsNotificationDot {
                Circle()
                    .fill(.blue)
                    .frame(width: 8, height: 8)
                    .offset(x: 4, y: -4)
                    .accessibilityHidden(true)
            }
        }
            .frame(width: 52, height: 50)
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
            if let overlay = offlineMapManager.topographyOverlay as? BicinoTopographyTileOverlay, overlay.hasTerrainFeatures {
                Section("Offline Terrain Experiments") {
                    ForEach([TerrainMapStyle.hillshade, .elevationTint, .terrain3D]) { style in
                        Button(style == .elevationTint ? "Tint & Slope" : style.title) { terrainExperiment = style }
                    }
                }
            }
            Section("Base Map") {
                Picker("Base Map", selection: mapBaseStyleBinding) {
                    ForEach(IPhoneMapBaseStyle.allCases) { style in
                        Label(style.title, systemImage: style.systemImage)
                            .tag(style)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            Section {
                Toggle(isOn: realisticTerrainBinding) {
                    Label("3D Terrain", systemImage: "mountain.2.fill")
                }
                .disabled(pausesRealisticTerrain)
                .accessibilityHint(
                    pausesRealisticTerrain
                        ? "Available after map overlays are removed."
                        : "Requests realistic ground elevation."
                )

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
        .sheet(item: $terrainExperiment) { style in
            if let overlay = offlineMapManager.topographyOverlay as? BicinoTopographyTileOverlay {
                BicinoTerrainExperimentView(overlay: overlay, style: style)
            }
        }
        .accessibilityLabel("Layers")
        .accessibilityValue(
            "\(mapAppearance.baseStyle.title), 3D Terrain \(realisticTerrainBinding.wrappedValue ? "on" : "off"), " +
            (offlineMapManager.topographicMapsEnabled
                ? "Topographic Contours on"
                : "Topographic Contours off") +
            (bikeLanesTileSource == nil ? "" : ", Bike Lanes \(showsBikeLanes ? "on" : "off")")
        )
    }

    @ViewBuilder
    private func bottomOverlay(
        maxHeight: CGFloat,
        isCompactHeight: Bool
    ) -> some View {
        VStack(spacing: 12) {
            if let preview = visibleSavedRouteMapPreview {
                SavedRouteMapPreviewCard(
                    preview: preview,
                    maximumHeight: min(360, maxHeight * 0.6),
                    onHide: clearSavedRoutePreview,
                    onStart: { startPreviewedOfflineRoute(preview) }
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
                RouteCreatorPanel(
                    session: routeCreation,
                    destinationStore: coordinator.destinationStore,
                    currentLocation: coordinator.currentLocation,
                    isExpanded: $isRouteCreatorExpanded,
                    maxHeight: maxHeight,
                    onSave: saveCreatedRoute,
                    onCancel: { routeCreation.end() }
                )
                .background {
                    GeometryReader { layout in
                        Color.clear.preference(
                            key: RouteCreatorPanelTopKey.self,
                            value: layout.frame(in: .global).minY
                        )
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
        return "\(formatter.string(from: distance)) · \(minutes) min"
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
#if DEBUG
        if social.singaporeDemoRiders != nil { return false }
#endif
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
            subtitle: "Open Map Settings",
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
                ? "Map server check needs attention"
                : "Map download needs attention"
        }
        if offlineMapManager.downloadedPackURL != nil {
            return "Map is ready to upload to your Bicino"
        }
        if offlineMapManager.isBusy ||
            offlineMapManager.hasPendingMapJob ||
            offlineMapManager.currentJob != nil {
            return "Map is downloading"
        }
        return "Preparing offline map"
    }
    
    // MARK: - Map View

    private var pausesRealisticTerrain: Bool {
        RealisticTerrainOverlayPolicy.isPaused(
            showsBikeLanes: bikeLanesOverlay != nil,
            showsContours: offlineMapManager.topographyOverlay != nil,
            showsSavedRoutePreview: visibleSavedRouteMapPreview != nil,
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

    private var bikeLanesAttribution: some View {
        Link("CyclOSM · © OpenStreetMap",
             destination: URL(string: "https://www.openstreetmap.org/copyright")!)
            .font(.caption2)
            .padding(5)
            .background(.regularMaterial, in: Capsule())
            .padding(.leading, 12)
            // Stay clear of the 52-point control rail at large text sizes.
            .padding(.trailing, 64)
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
            savedRoutePreview: visibleSavedRouteMapPreview?.overlay,
            savedRoutePreviewBottomPadding: savedRoutePreviewBottomPadding,
            isRouteCalculationActive: coordinator.routeCalculation.isCalculating,
            topographyOverlay: offlineMapManager.topographyOverlay,
            bikeLanesOverlay: bikeLanesOverlay,
            offlineNavigationPolyline: coordinator.offlineRoutePolyline,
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
                        "Topographic maps add offline contours to the iPhone and both Bike Computer map screens."
                    )
                    if offlineMapManager.includeTopographyInNewMaps &&
                        coordinator.bleManager.hasReceivedDeviceCapabilities &&
                        !coordinator.bleManager.supportsTopographicContours {
                        Text("Update the Bike Computer firmware to install topographic maps.")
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

/// The Create a Route panel's top edge, so the map fits stops above it.
private struct RouteCreatorPanelTopKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil

    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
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
