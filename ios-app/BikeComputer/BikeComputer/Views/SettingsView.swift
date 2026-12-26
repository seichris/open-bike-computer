//
//  SettingsView.swift
//  BikeComputer
//
//  Settings view for runtime map configuration via BLE
//

import Combine
import SwiftUI
import UIKit
import CoreLocation
import MapKit
import WebKit

private enum SettingsSheetDestination: Identifiable, Equatable {
    case stravaRouteImport
    case stravaUploadOptions
    case stravaAccount
    case komootRouteImport
    case gpxRouteImport(OfflineRouteSaveDraft)
    case savedMapShare(URL)
    case rideMap(StravaRideUploadCandidate)
    case savedRoutePhoto(SavedRoutePhotoPresentation)

    var id: String {
        switch self {
        case .komootRouteImport: return "komoot-route-import"
        case .stravaUploadOptions: return "strava-upload-options"
        case .stravaAccount: return "strava-account"
        case .stravaRouteImport:
            return "strava-route-import"
        case .gpxRouteImport(let draft):
            return "gpx-route-import:\(draft.id.uuidString)"
        case .savedMapShare(let url):
            return "saved-map-share:\(url.absoluteString)"
        case .rideMap(let ride): return "ride-" + ride.workoutID.uuidString
        case .savedRoutePhoto(let presentation):
            return presentation.id
        }
    }
}

private func copernicusTopographyNotice(
    for source: VerifiedBikeMapTopographySource
) -> String? {
    guard source.release == "2021" else { return nil }
    let product: String
    switch source.id {
    case "copernicus-glo30-public-2021":
        product = "Copernicus WorldDEM-30"
    case "copernicus-glo90-2021":
        product = "Copernicus WorldDEM™-90"
    default:
        return nil
    }
    let copyright = "© DLR e.V. 2010-2014 and © Airbus Defence and " +
        "Space GmbH 2014-2018 provided under COPERNICUS by the European " +
        "Union and ESA; all rights reserved."
    return "\(copyright)\n" +
        "produced using \(product) \(copyright)\n" +
        "The organisations in charge of the Copernicus programme by law " +
        "or by delegation do not incur any liability for any use of the \(product)."
}

struct SettingsView: View {
    @AppStorage(SettingsCollectionLayout.preferenceKey) private var collectionLayout: SettingsCollectionLayout = .grid
    @EnvironmentObject private var social: SocialCoordinator
    @EnvironmentObject var bleManager: BLEManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @ObservedObject private var offlineMapManager: OfflineMapManager
    @ObservedObject private var firmwareUpdateManager: FirmwareUpdateManager
    @ObservedObject private var routeLibrary: PhoneRouteLibrary
    @ObservedObject private var stravaIntegrationCoordinator:
        StravaIntegrationCoordinator
    @ObservedObject private var watchAvailability:
        WorkoutWatchAvailabilityMonitor
    @ObservedObject private var cyclingSensorStore:
        CyclingSensorStore
    @ObservedObject private var cyclingSensorDetectionCoordinator:
        CyclingSensorDetectionCoordinator
    @ObservedObject private var rideDetectionSettingsStore:
        RideDetectionSettingsStore
    @ObservedObject private var rideDiagnosticsRecorder:
        RideDiagnosticsRecorder
    @ObservedObject private var destinationStore: SavedDestinationStore
    @FocusState private var focusedSavedMapFilename: String?
    @FocusState private var focusedSavedRouteID: UUID?
    @Environment(\.komootService) private var komootService
    @Environment(\.savedRouteMapAction) private var savedRouteMapAction
    @State private var presentedSheet: SettingsSheetDestination?
    @State private var routeImportFeedback: String?
    // Form scrolls to the first row. Leave room for its section header
    // and controls, including the upload settings button in Rides.
    private let sectionAnchor = UnitPoint(x: 0.5, y: 0.12)
    @State private var showsAccount = false
    @State private var screenSelection: DeviceScreenSelection?
    @State private var bikeRouteElevationCredits: [String] = []
    let locationAuthorizationStatus: CLAuthorizationStatus
    let locationAccuracyAuthorization: CLAccuracyAuthorization
    let currentLocation: CLLocation?
    let isNavigationActive: Bool
    let onRequestLocationAuthorization: () -> Void
    let onSaveOnlineRoute: (SavedDestination?) -> Void
    /// Create a Route happens on the main map; this closes Settings first.
    let onCreateRoute: () -> Void
    let rideMapAction: RideMapAction?
    let opensSavedMaps: Bool
    let onStartTestNavigation: (String) -> Void

    init(
        locationAuthorizationStatus: CLAuthorizationStatus = .authorizedAlways,
        locationAccuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy,
        currentLocation: CLLocation?,
        isNavigationActive: Bool = false,
        offlineMapManager: OfflineMapManager,
        firmwareUpdateManager: FirmwareUpdateManager,
        routeLibrary: PhoneRouteLibrary,
        stravaIntegrationCoordinator: StravaIntegrationCoordinator? = nil,
        watchAvailability: WorkoutWatchAvailabilityMonitor,
        cyclingSensorStore: CyclingSensorStore? = nil,
        cyclingSensorDetectionCoordinator:
            CyclingSensorDetectionCoordinator? = nil,
        rideDetectionSettingsStore: RideDetectionSettingsStore? = nil,
        rideDiagnosticsRecorder: RideDiagnosticsRecorder? = nil,
        destinationStore: SavedDestinationStore? = nil,
        onRequestLocationAuthorization: @escaping () -> Void = {},
        onSaveOnlineRoute: @escaping (SavedDestination?) -> Void = { _ in },
        onCreateRoute: @escaping () -> Void = {},
        rideMapAction: RideMapAction? = nil,
        opensSavedMaps: Bool = false,
        onStartTestNavigation: @escaping (String) -> Void
    ) {
        let cyclingSensorStore =
            cyclingSensorStore ?? CyclingSensorStore()
        self.locationAuthorizationStatus = locationAuthorizationStatus
        self.locationAccuracyAuthorization = locationAccuracyAuthorization
        self.currentLocation = currentLocation
        self.isNavigationActive = isNavigationActive
        self.rideMapAction = rideMapAction
        self.opensSavedMaps = opensSavedMaps
        self.onRequestLocationAuthorization = onRequestLocationAuthorization
        self.offlineMapManager = offlineMapManager
        self.firmwareUpdateManager = firmwareUpdateManager
        self.routeLibrary = routeLibrary
        self.stravaIntegrationCoordinator =
            stravaIntegrationCoordinator ?? StravaIntegrationCoordinator(
                client: StravaIntegrationClient(
                    serviceSession: BicinoServiceSession(),
                    expectedCallbackScheme: BicinoURLSchemeConfig.current
                ),
                routeLibrary: routeLibrary,
                callbackScheme: BicinoURLSchemeConfig.current
            )
        self.watchAvailability = watchAvailability
        _cyclingSensorStore = ObservedObject(
            wrappedValue: cyclingSensorStore
        )
        _cyclingSensorDetectionCoordinator = ObservedObject(
            wrappedValue: cyclingSensorDetectionCoordinator
                ?? CyclingSensorDetectionCoordinator(
                    sensorStore: cyclingSensorStore
                )
        )
        _rideDetectionSettingsStore = ObservedObject(
            wrappedValue:
                rideDetectionSettingsStore ?? RideDetectionSettingsStore()
        )
        _rideDiagnosticsRecorder = ObservedObject(
            wrappedValue: rideDiagnosticsRecorder ?? RideDiagnosticsRecorder()
        )
        _destinationStore = ObservedObject(
            wrappedValue: destinationStore ?? SavedDestinationStore()
        )
        self.onSaveOnlineRoute = onSaveOnlineRoute
        self.onCreateRoute = onCreateRoute
        self.onStartTestNavigation = onStartTestNavigation
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                Section {
                    Button { showsAccount = true } label: {
                        SettingsProfileHeader(
                            profile: social.profile,
                            image: social.profile?.avatarID.flatMap { social.photos[$0] },
                            isSignedIn: social.session.state == .signedIn,
                            isRestoring: social.session.state == .restoring,
                            friends: social.friends, photos: social.photos
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens your profile, friends and group rides")
                    .accessibilityIdentifier("settings.profile")
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                }

                if shouldPromoteBikeComputerSettings {
                    Section {
                        BicinoOneStoreHero()
                            .listRowInsets(EdgeInsets())
                    }
                    Section {
                        bikeComputerSettingsLink
                            .id(SettingsDestination.screens.id)
                    }
                }

                if !locationAuthorized {
                    Section {
                        Button(action: remediateLocationAuthorization) {
                            Label(
                                LocationAuthorizationRemediationPolicy
                                    .buttonTitle(
                                        for: locationAuthorizationStatus
                                    ) ?? String(localized: "Location Access"),
                                systemImage: "location"
                            )
                        }
                    } footer: {
                        Text("Location access is needed to download the map for your current area.")
                    }
                }

                MainFirmwareUpdateSection(manager: firmwareUpdateManager)
                if showsDeviceScreens {
                    if bleManager.supportsScreenConfiguration {
                        ConfigurableDeviceScreensSettingsSection(
                            selection: $screenSelection,
                            controller: bleManager
                                .deviceScreenConfigurationController,
                            layout: $collectionLayout,
                            deviceID: bleManager.activeDeviceID
                        )
                        .id(SettingsDestination.screens.id)
                    } else {
                        DeviceScreensSettingsSection(
                            offlineMapManager: offlineMapManager,
                            layout: $collectionLayout
                        )
                        .id(SettingsDestination.screens.id)
                    }
                }
                SavedMapsSettingsSection(
                    manager: offlineMapManager,
                    focusedPackFilename: $focusedSavedMapFilename,
                    layout: $collectionLayout,
                    showsLayoutPicker: !showsDeviceScreens
                )
                .id(SettingsDestination.maps.id)

                SavedRoutesSettingsSection(
                    routeLibrary: routeLibrary,
                    stravaCoordinator: stravaIntegrationCoordinator,
                    destinationStore: destinationStore,
                    layout: collectionLayout,
                    focusedRouteID: $focusedSavedRouteID,
                    onSaveOnlineRoute: onSaveOnlineRoute,
                    onCreateRoute: onCreateRoute,
                    onImportFromKomoot: { presentedSheet = .komootRouteImport },
                    onImportFromStrava: {
                        presentedSheet = .stravaRouteImport
                    },
                    onConfirmGPX: { draft in
                        routeImportFeedback = nil
                        presentedSheet = .gpxRouteImport(draft)
                    },
                    onShowRoutePhoto: { presentation in
                        presentedSheet = .savedRoutePhoto(presentation)
                    },
                    importFeedback: routeImportFeedback
                )
                .id(SettingsDestination.routes.id)

                StravaRidesSection(
                    layout: collectionLayout,
                    showMap: { presentedSheet = .rideMap($0) },
                    showOptions: { presentedSheet = .stravaUploadOptions },
                    showConnection: { presentedSheet = .stravaAccount }
                )
                .id(SettingsDestination.rides.id)

                Section {
                    if !shouldPromoteBikeComputerSettings {
                        bikeComputerSettingsLink
                    }

                    NavigationLink {
                        RideDetectionSettingsView(
                            store: rideDetectionSettingsStore,
                            authorizationStatus: locationAuthorizationStatus,
                            accuracyAuthorization:
                                locationAccuracyAuthorization,
                            currentLocation: currentLocation,
                            onRequestLocationAuthorization:
                                onRequestLocationAuthorization
                        )
                    } label: {
                        Label("Software Customization", systemImage: "slider.horizontal.3")
                    }

                    NavigationLink {
                        DeveloperSettingsView(
                            offlineMapManager: offlineMapManager,
                            firmwareUpdateManager: firmwareUpdateManager,
                            watchAvailability: watchAvailability,
                            cyclingSensorStore: cyclingSensorStore,
                            cyclingSensorDetectionCoordinator:
                                cyclingSensorDetectionCoordinator,
                            rideDiagnosticsRecorder: rideDiagnosticsRecorder,
                            currentLocation: currentLocation,
                            isNavigationActive: isNavigationActive,
                            onStartTestNavigation: { destination in
                                onStartTestNavigation(destination)
                                dismiss()
                            }
                        )
                    } label: {
                        Label("Developer Settings", systemImage: "wrench.and.screwdriver")
                    }
                }
                .id(SettingsDestination.settings.id)

                Section {
                    Link(destination: URL(string: "https://x.com/Bicino_cycling")!) {
                        Label {
                            Text("Bicino on X")
                        } icon: {
                            Image("XLogo")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 18, height: 18)
                                .foregroundStyle(Color.primary)
                                .accessibilityHidden(true)
                        }
                    }
                    .listRowBackground(Color.clear)
                    Link(destination: URL(string: "mailto:hi@bicino.com")!) {
                        Label("Send Feedback", systemImage: "envelope")
                    }
                    .listRowBackground(Color.clear)
                    NavigationLink {
                        AttributionsView(
                            bikeRouteElevationCredits: bikeRouteElevationCredits
                        )
                    } label: {
                        Label("Attributions", systemImage: "text.book.closed")
                            .foregroundStyle(.tint)
                    }
                    .listRowBackground(Color.clear)
                    Link(destination: AppPrivacyPolicy.url) {
                        Label("Privacy Policy", systemImage: "hand.raised")
                    }
                    .listRowBackground(Color.clear)
                }
                .onAppear {
                    bikeRouteElevationCredits = BicycleRoutingElevationCreditsV1.stored()
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                // The keyboard needs the room while a map or route is renamed.
                if focusedSavedMapFilename == nil && focusedSavedRouteID == nil {
                    SettingsJumpBar { destination in
                        withAnimation { proxy.scrollTo(destination.id, anchor: sectionAnchor) }
                    }
                }
            }
            .navigationTitle(social.session.state == .unavailable ? "Settings" : "")
            .task {
                guard opensSavedMaps else { return }
                await Task.yield()
                proxy.scrollTo(SettingsDestination.maps.id, anchor: sectionAnchor)
            }
            .navigationBarTitleDisplayMode(.inline)
            .deviceScreenEditor($screenSelection, controller: bleManager.deviceScreenConfigurationController)
            .onChange(of: bleManager.activeDeviceID) { _ in screenSelection = nil }
            .navigationDestination(isPresented: $showsAccount) {
                SocialHubView(store: social, routeLibrary: routeLibrary)
            }
            .task(id: social.session.generation) {
                await social.prepareSettings()
            }
            }
        }
        .sheet(
            item: settingsSheetPresentation,
            onDismiss: presentCreatedShareIfNeeded
        ) { destination in
            settingsSheetContent(for: destination)
        }
        .onAppear(perform: presentCreatedShareIfNeeded)
        .onChange(of: offlineMapManager.createdShareURL) { _ in
            presentCreatedShareIfNeeded()
        }
        .alert(
            FirmwareStorageMigrationNotice.title,
            isPresented: storageMigrationAlertPresentation
        ) {
            Button("Got It", role: .cancel) {
                firmwareUpdateManager.dismissStorageMigrationAlert()
            }
        } message: {
            Text(FirmwareStorageMigrationNotice.instructions)
        }
    }

    private var storageMigrationAlertPresentation: Binding<Bool> {
        Binding(
            get: {
                firmwareUpdateManager.isStorageMigrationAlertPresented
            },
            set: { isPresented in
                if !isPresented {
                    firmwareUpdateManager.dismissStorageMigrationAlert()
                }
            }
        )
    }

    private var settingsSheetPresentation:
        Binding<SettingsSheetDestination?> {
        Binding(
            get: { presentedSheet },
            set: { nextDestination in
                let previousDestination = presentedSheet
                presentedSheet = nextDestination
                if nextDestination == nil,
                   case .some(.savedMapShare) = previousDestination {
                    offlineMapManager.clearCreatedShareURL()
                }
            }
        )
    }

    @ViewBuilder
    private func settingsSheetContent(
        for destination: SettingsSheetDestination
    ) -> some View {
        switch destination {
        case .komootRouteImport:
            if let komootService {
                KomootRouteImportView(service: komootService) { draft in
                    routeImportFeedback = nil
                    presentedSheet = .gpxRouteImport(draft)
                }
            }
        case .stravaUploadOptions:
            StravaOptionsSheet()
        case .stravaAccount:
            StravaAccountSheet()
        case .stravaRouteImport:
            StravaRouteImportView(
                coordinator: stravaIntegrationCoordinator
            )
        case .gpxRouteImport(let draft):
            RouteSaveSheet(library: routeLibrary, draft: draft) { result in
                routeImportFeedback = result.message
                presentedSheet = nil
            }
        case .savedMapShare(let url):
            SavedMapShareSheet(url: url)
                .presentationDetents([.medium])
        case .rideMap(let ride):
            RideMapSheet(ride: ride, mapAction: rideMapAction)
        case .savedRoutePhoto(let presentation):
            SavedRoutePhotoSheet(
                library: routeLibrary,
                store: SavedRoutePhotos.store,
                presentation: presentation
            )
            .environment(\.savedRouteMapAction, savedRouteMapAction)
            .presentationDetents([.medium, .large])
        }
    }

    private func presentCreatedShareIfNeeded() {
        if let url = offlineMapManager.createdShareURL {
            guard presentedSheet == nil else { return }
            presentedSheet = .savedMapShare(url)
        } else if case .some(.savedMapShare) = presentedSheet {
            presentedSheet = nil
        }
    }

    private var shouldPromoteBikeComputerSettings: Bool {
        BikeComputerSettingsPresentationPolicy.shouldPromoteSettingsLink(
            knownDeviceCount: bleManager.knownDevices.count
        )
    }

    private var showsDeviceScreens: Bool {
        BikeComputerSettingsPresentationPolicy.shouldShowDeviceScreens(knownDeviceCount: bleManager.knownDevices.count)
    }

    private var bikeComputerSettingsLink: some View {
        NavigationLink {
            BikeComputersSettingsView(
                sensorStore: cyclingSensorStore,
                sensorDetectionCoordinator:
                    cyclingSensorDetectionCoordinator,
                startsBikeComputerDiscoveryOnAppear:
                    shouldPromoteBikeComputerSettings
            )
        } label: {
            Label(
                BikeComputerSettingsPresentationPolicy.settingsLinkTitle(
                    knownDeviceCount: bleManager.knownDevices.count
                ),
                systemImage: "bicycle"
            )
        }
    }

    private var locationAuthorized: Bool {
        locationAuthorizationStatus == .authorizedAlways ||
            locationAuthorizationStatus == .authorizedWhenInUse
    }

    private func remediateLocationAuthorization() {
        switch LocationAuthorizationRemediationPolicy.action(
            for: locationAuthorizationStatus
        ) {
        case .requestInApp:
            onRequestLocationAuthorization()
        case .openSettings:
            guard let url = URL(string: UIApplication.openSettingsURLString) else {
                return
            }
            openURL(url)
        case .none:
            break
        }
    }
}

/// The map data, tile and elevation sources the app credits, gathered on one
/// page behind the Settings footer's Attributions row.
private struct AttributionsView: View {
    let bikeRouteElevationCredits: [String]

    var body: some View {
        List {
            Section {
                Link(destination: URL(string: "https://www.openstreetmap.org/copyright")!) {
                    Label(
                        "Thanks to \(RouteProviderPolicyV1.valhallaDetour.attribution)",
                        systemImage: "map"
                    )
                }
                Link(destination: URL(string: "https://www.cyclosm.org/")!) {
                    Label("Bike lane tiles by CyclOSM", systemImage: "bicycle")
                }
            }
            // Bike routes from a graph graded with elevation credit its
            // terrain sources; shown once such a route has arrived.
            if !bikeRouteElevationCredits.isEmpty {
                Section {
                    ForEach(
                        Array(bikeRouteElevationCredits.enumerated()),
                        id: \.offset
                    ) { _, line in
                        Text(line)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                    }
                } header: {
                    Label("Elevation data for bike routes", systemImage: "mountain.2")
                }
            }
        }
        .navigationTitle("Attributions")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct BicinoOneStoreHero: View {
    private static let storeURL = URL(string: "https://bicino.com")!

    var body: some View {
        Link(destination: Self.storeURL) {
            VStack(alignment: .leading, spacing: 0) {
                Image("BicinoOneSettingsPromo")
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity)
                    .frame(height: 200)
                    .clipped()

                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("Get your Bicino One")
                        .font(.headline)

                    Spacer(minLength: 8)

                    Image(systemName: "arrow.up.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .background(Color(uiColor: .systemGroupedBackground))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Get your Bicino One")
        .accessibilityHint("Opens bicino.com")
    }
}

private struct RideDetectionSettingsView: View {
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var bleManager: BLEManager
    @ObservedObject var store: RideDetectionSettingsStore
    let authorizationStatus: CLAuthorizationStatus
    let accuracyAuthorization: CLAccuracyAuthorization
    let currentLocation: CLLocation?
    let onRequestLocationAuthorization: () -> Void
    @State private var showAutomaticStartWarning = false

    var body: some View {
        Form {
            SpokenDirectionsSettingsSection()

            Section {
                Picker(
                    "Detect Ride Start",
                    selection: Binding(
                        get: { store.settings.startMode },
                        set: { value in
                            if value == .automatic {
                                showAutomaticStartWarning = true
                            } else {
                                store.setStartMode(value)
                            }
                        }
                    )
                ) {
                    Text("Off").tag(RideStartMode.off)
                    Text("Ask to Start").tag(RideStartMode.ask)
                    if RideAutomationRollout.allowsAutomaticStart {
                        Text("Start Automatically")
                            .tag(RideStartMode.automatic)
                    }
                }
                .pickerStyle(.inline)
                .alert(
                    "Start Workouts Automatically?",
                    isPresented: $showAutomaticStartWarning
                ) {
                    Button("Cancel", role: .cancel) {}
                    Button("Enable Automatic Start") {
                        store.setStartMode(.automatic)
                    }
                } message: {
                    Text(
                        "A detected ride can start an Outdoor Cycling workout on Apple Watch without another prompt. Manual controls always take precedence."
                    )
                }

                if store.settings.startMode != .off &&
                    rideDetectionLocationStatus == .permissionNeeded {
                    Button {
                        if authorizationStatus == .notDetermined {
                            onRequestLocationAuthorization()
                        } else {
                            openApplicationSettings()
                        }
                    } label: {
                        Label(
                            LocationAuthorizationRemediationPolicy
                                .buttonTitle(for: authorizationStatus)
                                ?? String(localized: "Location Access"),
                            systemImage: "location"
                        )
                    }
                }

                if store.settings.startMode != .off &&
                    rideDetectionLocationStatus == .foregroundOnly {
                    Button("Allow Background Location") {
                        openApplicationSettings()
                    }
                }

                if store.settings.startMode != .off &&
                    accuracyAuthorization == .reducedAccuracy {
                    Button("Enable Precise Location") {
                        openApplicationSettings()
                    }
                }
            } header: {
                Text("Detect Ride Start")
            } footer: {
                Text(rideDetectionFooterText)
            }

            Section {
                Toggle(
                    "Auto-Pause",
                    isOn: Binding(
                        get: { store.settings.autoPauseEnabled },
                        set: store.setAutoPauseEnabled
                    )
                )
            } footer: {
                Text(
                    "Stops and resumes the existing Watch-owned Outdoor Cycling workout. A manually paused ride is never resumed automatically."
                )
            }

            Section("Start Alerts") {
                Picker(
                    "Start Alerts",
                    selection: Binding(
                        get: { store.settings.alertMode },
                        set: store.setAlertMode
                    )
                ) {
                    Text("Sound + Haptic").tag(UInt8(0))
                    Text("Haptic Only").tag(UInt8(1))
                    Text("Visual Only").tag(UInt8(2))
                }
            }
        }
        .navigationTitle("Software Customization")
    }

    private var rideDetectionFooterText: String {
        if RideAutomationRollout.allowsAutomaticStart {
            return String(localized: "When enabled, the app automatically uses iPhone GPS in the background while your Bicino is connected. iOS may request location access the first time. Automatic start requires a separate opt-in and your Bicino, iPhone, and Apple Watch to be reachable.")
        }
        return String(localized: "When enabled, the app automatically uses iPhone GPS in the background while your Bicino is connected. iOS may request location access the first time. Ask to Start is the current rollout ceiling. Automatic start remains gated until the physical false-start validation is complete.")
    }

    private var rideDetectionLocationStatus: RideDetectionLocationStatus {
        rideDetectionLocationStatus(at: Date())
    }

    private func rideDetectionLocationStatus(
        at now: Date
    ) -> RideDetectionLocationStatus {
        RideDetectionLocationStatusResolver.resolve(
            startMode: store.settings.startMode,
            isNavigationReady: bleManager.isNavigationReady,
            supportsRideAutomation: bleManager.supportsRideAutomation,
            supportsGPSPositionQualityV1:
                bleManager.supportsGPSPositionQualityV1,
            authorizationLevel: locationAuthorizationLevel,
            accuracyAuthorization: accuracyAuthorization,
            location: currentLocation,
            now: now
        )
    }

    private var locationAuthorizationLevel: LocationAuthorizationLevel {
        switch authorizationStatus {
        case .authorizedAlways:
            .always
        case .authorizedWhenInUse:
            .whenInUse
        case .notDetermined, .restricted, .denied:
            .denied
        @unknown default:
            .denied
        }
    }

    private func openApplicationSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else {
            return
        }
        openURL(url)
    }
}

extension View {
    func navigationFirmwareWarning(
        isPresented: Binding<Bool>, prompt: NavigationFirmwarePrompt?,
        review: @escaping (NavigationFirmwarePrompt) -> Void
    ) -> some View {
        alert("Firmware Update", isPresented: isPresented, presenting: prompt) { prompt in
            Button("Check for Firmware Update") { review(prompt) }
            Button("Not Now", role: .cancel) {}
        } message: { _ in
            Text("Update your Bicino's firmware to see turn directions on it.")
        }
    }
}

/// The same release and migration controls as Settings, without the
/// developer channel or downgrade switches.
struct NavigationFirmwareUpdateView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var bleManager: BLEManager
    let prompt: NavigationFirmwarePrompt
    @ObservedObject var manager: FirmwareUpdateManager

    var body: some View {
        let presentation = manager.sectionPresentation(
            for: bleManager,
            prompt: prompt
        )
        NavigationStack {
            Form {
                if presentation.showsPromptContent {
                    MainFirmwareUpdateSection(manager: manager, prompt: prompt)
                } else {
                    Label("Reconnect Bicino", systemImage: "antenna.radiowaves.left.and.right")
                }
            }
            .navigationTitle("Firmware Update")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct MainFirmwareUpdateSection: View {
    @EnvironmentObject private var bleManager: BLEManager
    @ObservedObject var manager: FirmwareUpdateManager
    var prompt: NavigationFirmwarePrompt? = nil

    var body: some View {
        let presentation = manager.sectionPresentation(
            for: bleManager,
            prompt: prompt
        )

        if presentation.storageMigrationNotice != nil {
            Section(header: Text("SD Card Upgrade")) {
                Label(
                    FirmwareStorageMigrationNotice.statusMessage,
                    systemImage: "externaldrive.badge.exclamationmark"
                )
                .foregroundStyle(.orange)

                Text(FirmwareStorageMigrationNotice.instructions)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button {
                    manager.refreshDeviceFirmwareStatus(
                        bleManager: bleManager,
                        prompt: prompt
                    )
                } label: {
                    Label("Check Device Again", systemImage: "arrow.clockwise")
                }
                .disabled(!presentation.canPerformDeviceAction)
            }
        }

        if let notice = presentation.layoutMigrationNotice {
            Section(header: Text(FirmwareLayoutMigrationNotice.title)) {
                Label(notice.message, systemImage: "info.circle")
                    .font(.callout)
                Link(destination: FirmwareLayoutMigrationNotice.updateURL) {
                    Label("Open bicino.com/update", systemImage: "safari")
                }
            }
        }

        switch presentation.primaryContent {
        case .none:
            EmptyView()
        case .transaction(let transaction):
            // Active/pending transaction display stays decoupled from offer
            // authorization so maintenance disconnects and unresolved outcomes
            // remain visible without re-enabling Install.
            Section(header: Text("Firmware Update")) {
                if let version = transaction.versionSummary {
                    SettingsValueRow(
                        title: transaction.isBusy
                            ? String(localized: "Installing")
                            : String(localized: "Pending Update"),
                        value: version
                    )
                }

                StatusValueRow(
                    status: transaction.statusMessage,
                    isBusy: transaction.isBusy
                )

                if transaction.isBusy {
                    if manager.downloadProgress > 0 && manager.downloadProgress < 1 {
                        ProgressView(value: manager.downloadProgress)
                    }
                    if manager.uploadProgress > 0 && manager.uploadProgress < 1 {
                        ProgressView(value: manager.uploadProgress)
                    }
                }

                if let error = presentation.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                }

                if !transaction.isBusy {
                    Button {
                        manager.refreshDeviceFirmwareStatus(
                            bleManager: bleManager,
                            refreshOfferIfResolved: true,
                            prompt: prompt
                        )
                    } label: {
                        Label("Check Device Status", systemImage: "arrow.clockwise")
                    }
                    .disabled(manager.isBusy || !presentation.canPerformDeviceAction)

                    ForgetUnfinishedFirmwareUpdateButton(
                        manager: manager,
                        prompt: prompt
                    )
                }
            }
        case .offer(let manifest):
            Section(header: Text("Firmware Update")) {
                SettingsValueRow(
                    title: String(localized: "Available"),
                    value: "\(manifest.version) (\(manifest.build))"
                )

                if let error = presentation.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                }

                Button {
                    guard manager.canPerformDeviceAction(
                        for: bleManager,
                        prompt: prompt
                    ) else { return }
                    manager.installLatest(bleManager: bleManager, prompt: prompt)
                } label: {
                    Label("Install Update", systemImage: "arrow.up.forward.app")
                }
                .disabled(manager.isBusy || !presentation.canPerformDeviceAction)

                ForgetUnfinishedFirmwareUpdateButton(
                    manager: manager,
                    prompt: prompt
                )
            }
        case .checkFallback(let statusMessage, let isBusy):
            // Offer refresh failures invalidate Install. A navigation prompt
            // also needs a way to check before any offer is available.
            Section(header: Text("Firmware Update")) {
                if let error = presentation.errorMessage {
                    Text(error).font(.caption).foregroundColor(.red)
                } else if let statusMessage {
                    StatusValueRow(status: statusMessage, isBusy: isBusy)
                }
                Button {
                    manager.checkForUpdate(bleManager: bleManager, prompt: prompt)
                } label: {
                    Label("Check for Firmware Update", systemImage: "arrow.clockwise")
                }
                .disabled(manager.isBusy || !presentation.canPerformDeviceAction)

                ForgetUnfinishedFirmwareUpdateButton(
                    manager: manager,
                    prompt: prompt
                )
            }
        }
    }
}

/// Lets the rider drop an earlier unfinished update that belongs to another
/// Bicino, or to no known Bicino, when it blocks installing on this one.
private struct ForgetUnfinishedFirmwareUpdateButton: View {
    @EnvironmentObject private var bleManager: BLEManager
    @ObservedObject var manager: FirmwareUpdateManager
    var prompt: NavigationFirmwarePrompt? = nil
    @State private var isConfirming = false

    var body: some View {
        if manager.canForgetPendingUpdate(bleManager: bleManager, prompt: prompt) {
            Button(role: .destructive) {
                isConfirming = true
            } label: {
                Label("Forget Unfinished Update", systemImage: "xmark.circle")
            }
            .alert("Forget Unfinished Update?", isPresented: $isConfirming) {
                Button("Forget Update", role: .destructive) {
                    manager.forgetPendingUpdate(bleManager: bleManager, prompt: prompt)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The app stops tracking the earlier firmware update. The Bicino it belongs to keeps its own firmware safety checks.")
            }
        }
    }
}

private struct DownloadingMapsSettingsSection: View {
    @EnvironmentObject private var bleManager: BLEManager
    @ObservedObject var manager: OfflineMapManager

    var body: some View {
        Section(header: Text(manager.isCheckingForServerMaps ? "Map server check" : "Downloading Maps")) {
            if !manager.isCheckingForServerMaps, let bounds = manager.selectedMapBounds {
                SettingsValueRow(
                    title: String(localized: "Selected Bounds"),
                    value: String(
                        format: "%.4f, %.4f - %.4f, %.4f",
                        bounds.minLat,
                        bounds.minLon,
                        bounds.maxLat,
                        bounds.maxLon
                    )
                )
            }

            if manager.hasPausedMapUpload {
                Button {
                    manager.resumePausedMapUpload(bleManager: bleManager)
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        StatusValueRow(
                            status: String(localized: "Map upload paused. Tap to resume."),
                            isBusy: false
                        )
                        if let activationProgress = manager.activationProgress {
                            ProgressView(value: activationProgress.fraction)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(
                    !SavedMapDeviceTransferPolicy.canStart(
                        isDeviceTransferBusy: manager.isDeviceTransferBusy,
                        hasActiveBackgroundUpload: manager.hasActiveBackgroundUpload,
                        isPausedUpload: true,
                        isNavigationReady: bleManager.isNavigationReady
                    )
                )
                .accessibilityLabel("Resume map upload")
                .accessibilityHint("Reconnects to the device Wi-Fi and resumes the saved map")
            } else if let activationProgress = manager.activationProgress {
                VStack(alignment: .leading, spacing: 6) {
                    StatusValueRow(status: activationProgress.label, isBusy: false)
                    ProgressView(value: activationProgress.fraction)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Map activation \(activationProgress.label)")
            } else if !manager.statusMessage.isEmpty {
                StatusValueRow(
                    status: manager.statusMessage,
                    isBusy: manager.isBusy && manager.downloadByteProgress == nil
                )
            } else if manager.hasPendingDeviceActivation {
                StatusValueRow(status: String(localized: "Checking device activation"), isBusy: false)
            }

            if manager.canCancelCurrentMapOperation {
                Button("Cancel map installation", role: .destructive) {
                    Task { await manager.cancelCurrentMapOperation(bleManager: bleManager) }
                }
                .disabled(!bleManager.isNavigationReady)
                .accessibilityHint("Requests cancellation before the device accepts installation")
            } else if manager.isCurrentMapOperationAccepted {
                Text("Device accepted this map. Waiting for installation to finish.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if !manager.isCheckingForServerMaps, let downloadProgress = manager.downloadByteProgress {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Download Progress")
                        Spacer()
                        Text("\(downloadProgress.percentage)%")
                            .foregroundColor(.secondary)
                    }
                    ProgressView(value: downloadProgress.fraction)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Map download \(downloadProgress.percentage) percent")
            }

            if !manager.isCheckingForServerMaps, let overallGenerationProgress {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Overall Generation")
                        Spacer()
                        if let percentage = overallGenerationProgress.percentage {
                            Text("\(percentage)%")
                                .foregroundColor(.secondary)
                        }
                    }
                    if let fraction = overallGenerationProgress.fraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView()
                    }
                    Text(overallGenerationProgress.detail)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .accessibilityElement(children: .combine)
            }

            if !manager.isCheckingForServerMaps, let generationProgress {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Generation Progress")
                        Spacer()
                        if generationProgress.displayFraction != nil {
                            Text("\(generationProgress.percentage)%")
                                .foregroundColor(.secondary)
                        }
                    }
                    if let fraction = generationProgress.displayFraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView()
                    }
                    Text(generationProgress.detail)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            if let sourceSummary {
                SettingsValueRow(title: String(localized: "Source"), value: sourceSummary)
            }

            if !manager.isCheckingForServerMaps, let queueDescription = manager.currentJob?.queueDescription {
                SettingsValueRow(title: String(localized: "Queue"), value: queueDescription)
            }

            if let preparationEstimatePresentation {
                SettingsValueRow(
                    title: preparationEstimatePresentation.title,
                    value: preparationEstimatePresentation.value
                )
            }

            if let error = manager.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            if manager.hasPendingMapJob {
                if !manager.hasTerminalMapJobFailure {
                    if manager.isCheckingForServerMaps {
                        Button {
                            manager.retryPendingMapJob(bleManager: bleManager)
                        } label: {
                            Label("Retry Server Check", systemImage: "arrow.clockwise")
                        }
                    } else if manager.currentJob?.mapId != nil {
                        Button {
                            manager.retryPendingMapJob(bleManager: bleManager)
                        } label: {
                            Label("Retry Map Download", systemImage: "arrow.clockwise")
                        }
                    } else if manager.isMapJobProcessing {
                        Button {
                            manager.pausePendingMapJob()
                        } label: {
                            Label("Pause Map Preparation", systemImage: "pause.circle")
                        }
                    } else {
                        Button {
                            manager.resumePendingMapJobIfNeeded(bleManager: bleManager)
                        } label: {
                            Label("Resume Map Preparation", systemImage: "play.circle")
                        }
                    }
                }
                Button(role: .destructive) {
                    manager.forgetPendingMapJob()
                } label: {
                    Label(manager.isCheckingForServerMaps ? "Dismiss Server Check" : "Discard Pending Map", systemImage: "trash")
                }
            }
        }
    }

    private var sourceSummary: String? {
        guard !manager.isCheckingForServerMaps,
              let regionName = manager.currentJob?.sourceRegion?.name else { return nil }
        if let area = manager.currentJob?.geometry?.areaKm2 {
            return String(localized: "\(regionName) \(Int(area.rounded())) km²")
        }
        return regionName
    }

    private var preparationEstimatePresentation:
        OfflineMapPreparationEstimatePresentation? {
        guard !manager.isCheckingForServerMaps,
              let job = manager.currentJob else { return nil }
        return OfflineMapPreparationEstimatePresentation.presentation(for: job)
    }

    private var generationProgress: OfflineMapJobProgress? {
        guard manager.currentJob?.status == "converting_features" else { return nil }
        return manager.currentJob?.progress
    }

    private var overallGenerationProgress: OfflineMapBuildingProgress? {
        guard manager.currentJob?.status == "converting_features" else { return nil }
        return manager.currentJob?.buildingProgress
    }
}

private struct MapLibrarySettingsView: View {
    @ObservedObject var manager: OfflineMapManager
    @State private var linkCodeDraft = ""
    @State private var pendingRevocation: OfflineMapCatalogShare?

    var body: some View {
        Form {
            Section {
                if let code = manager.libraryLinkCode {
                    LabeledContent("One-time code") {
                        Text(code.code)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Button {
                        UIPasteboard.general.string = code.code
                    } label: {
                        Label("Copy Code", systemImage: "doc.on.doc")
                    }
                }

                Button {
                    manager.createLibraryLinkCode()
                } label: {
                    Label("Create Link Code", systemImage: "link.badge.plus")
                }
                .disabled(manager.isBusy)

                TextField("ABCD-EFGH", text: $linkCodeDraft)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.system(.body, design: .monospaced))

                Button {
                    manager.claimLibraryLinkCode(linkCodeDraft)
                    linkCodeDraft = ""
                } label: {
                    Label("Link This App", systemImage: "link")
                }
                .disabled(manager.isBusy || !isValidLinkCode)
            } header: {
                Text("Link Bicino Apps")
            } footer: {
                Text(
                    "Normally both apps use the same private Cloudflare map library credential from the shared Keychain. If they do not, create a code in the app whose library you want to keep, then enter it in the other app within 10 minutes."
                )
            }

            Section {
                if manager.catalogShares.isEmpty {
                    Text("No map links have been shared yet.")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(manager.catalogShares) { share in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(share.title)
                                Spacer()
                                Text(share.isActive ? "Active" : "Revoked")
                                    .font(.caption)
                                    .foregroundColor(
                                        share.isActive ? .green : .secondary
                                    )
                            }
                            Text(
                                share.claimCount == 1
                                    ? "Added by 1 library"
                                    : "Added by \(share.claimCount) libraries"
                            )
                            .font(.caption)
                            .foregroundColor(.secondary)
                            if share.isActive {
                                Button("Revoke Link", role: .destructive) {
                                    pendingRevocation = share
                                }
                                .disabled(manager.isBusy)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                Text("Shared Links")
            } footer: {
                Text(
                    "Revoking prevents new previews and additions. Friends who already added the map keep their copy."
                )
            }

            if let error = manager.errorMessage, !error.isEmpty {
                Section {
                    Text(error)
                        .foregroundColor(.red)
                }
            }
        }
        .navigationTitle("Map Library")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            manager.refreshCatalogShares()
        }
        .alert(item: $pendingRevocation) { share in
            Alert(
                title: Text("Revoke Map Link?"),
                message: Text(
                    "People who have not already added \(share.title) will no longer be able to use this link."
                ),
                primaryButton: .destructive(Text("Revoke")) {
                    manager.revokeCatalogShare(share)
                },
                secondaryButton: .cancel()
            )
        }
    }

    private var isValidLinkCode: Bool {
        linkCodeDraft
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .range(
                of: "^[A-Z0-9_-]{4}-[A-Z0-9_-]{4}$",
                options: .regularExpression
            ) != nil
    }
}

private struct SavedMapsDeviceControls: View {
    @EnvironmentObject private var bleManager: BLEManager

    var body: some View {
        switch DeviceMapListState.evaluate(library: bleManager.deviceMapLibrary,
            isConnected: bleManager.isNavigationReady,
            hasFreshStatus: bleManager.hasFreshMapTransferStatus) {
        case .checking: ProgressView("Checking the maps on your Bicino…")
        case .updating: ProgressView("Updating saved maps…")
        case .none, .failed, .ready: EmptyView()
        }
        if let library = bleManager.deviceMapLibrary {
            if !library.error.isEmpty {
                Text(DeviceMapLibrary.errorDescription(library.error))
                    .font(.caption).foregroundColor(.secondary)
            }
        }
    }
}

private struct PendingDeviceMapRemoval {
    let rowID: SavedMapRowSnapshot.ID
    let map: DeviceInstalledMap
    let deviceID: String?
    let connectionEpoch: UInt64
}

private extension View {
    // On each row, not on the section: there iOS shows the question beside any
    // row, which in a long list can be off screen.
    func confirmsDeviceMapRemoval(
        rowID: SavedMapRowSnapshot.ID,
        pending: Binding<PendingDeviceMapRemoval?>,
        remove: @escaping (PendingDeviceMapRemoval) -> Void
    ) -> some View {
        let removal = pending.wrappedValue.flatMap { $0.rowID == rowID ? $0 : nil }
        return confirmationDialog("Remove Map from SD Card?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { pending.wrappedValue = nil } }
        ), titleVisibility: .visible, presenting: removal) { removal in
            Button("Remove \(removal.map.name)", role: .destructive) {
                pending.wrappedValue = nil
                remove(removal)
            }
            Button("Cancel", role: .cancel) { pending.wrappedValue = nil }
        } message: { removal in
            Text(removal.map.isAvailable
                ? "The copy on this SD card will be removed. Copies on your iPhone and in your Map Library remain available."
                : "The damaged copy on this SD card will be removed. Install the map again from Saved Maps afterwards; copies on your iPhone and in your Map Library remain available.")
        }
    }
}

private struct SavedMapsSettingsSection: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var bleManager: BLEManager
    @ObservedObject var manager: OfflineMapManager
    @FocusState.Binding var focusedPackFilename: String?
    var scope: SavedMapListScope = .savedMaps
    var layout: Binding<SettingsCollectionLayout> = .constant(.list)
    var showsLayoutPicker = false
    @State private var renameInteraction = SavedMapRenameInteraction()
    @State private var isShowingPendingMapChoice = false
    @State private var pendingRemoval: PendingDeviceMapRemoval?

    var body: some View {
        let savedMapRows = manager.savedMapSectionSnapshot(
            activeDeviceMap: bleManager.activeDeviceMap,
            deviceMapLibrary: bleManager.deviceMapLibrary,
            deviceStreamTrust: bleManager.mapTransferStreamTrust,
            scope: scope
        ).rows
        let hasPendingMapRow = scope == .savedMaps &&
            manager.hasPendingMapJob &&
            !OfflineMapDownloadingSectionPresentation.isRecoveryOnly(
                isServerRecoveryCheckPending:
                    manager.isCheckingForServerMaps,
                hasCurrentJob: manager.currentJob != nil,
                hasDownloadedPack: manager.downloadedPackURL != nil,
                errorMessage: manager.errorMessage
            ) &&
            !manager.hasLocallySavedPendingMap
        Section {
            if savedMapRows.isEmpty && !hasPendingMapRow {
                Group {
                    if scope == .developerMaps {
                        Text("No development-only maps")
                    } else {
                        Text("No offline maps yet")
                    }
                }
                .foregroundColor(.secondary)
            } else if layout.wrappedValue == .grid, !savedMapRows.isEmpty {
                SettingsCollectionGrid(savedMapRows) { row in
                    SettingsCollectionTile {
                        mapRow(row)
                    }
                    .contextMenu { deviceRemoval(for: row) }
                    .confirmsDeviceMapRemoval(rowID: row.id, pending: $pendingRemoval, remove: removeFromDevice)
                }
            } else {
                ForEach(savedMapRows) { row in
                    mapRow(row)
                        .swipeActions { deviceRemoval(for: row) }
                        .confirmsDeviceMapRemoval(rowID: row.id, pending: $pendingRemoval, remove: removeFromDevice)
                }
            }

            if hasPendingMapRow {
                PendingSavedMapRow(
                    manager: manager,
                    onChooseAnotherMap: requestNewMapSelection
                )
                .environmentObject(bleManager)
            }

            if scope == .savedMaps {
                if savedMapRows.isEmpty {
                    Button(action: requestNewMapSelection) {
                        Label("Download a new Map", systemImage: "rectangle.dashed")
                    }
                }
                SavedMapsDeviceControls()
            }
        } header: {
            HStack {
                Text(scope == .developerMaps ? "Development Maps" : "Saved Maps")
                Spacer()
                if showsLayoutPicker {
                    SettingsCollectionLayoutPicker(layout: layout)
                }
                if scope == .savedMaps, !savedMapRows.isEmpty {
                    Button(action: requestNewMapSelection) {
                        Image(systemName: "plus").font(.body).frame(width: 44, height: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Download a new Map")
                    .accessibilityIdentifier("savedMaps.add")
                }
            }
        }
        .onChange(of: bleManager.transferConnectionEpoch) { _ in pendingRemoval = nil }
        .confirmationDialog(
            manager.hasTerminalMapJobFailure
                ? "This Map Download Has Ended"
                : "A Map Download Is Pending",
            isPresented: $isShowingPendingMapChoice,
            titleVisibility: .visible
        ) {
            // An ended download that the app is still checking, or that left
            // a map to install, asks here too. Retrying does nothing for it,
            // so it gets no retry button.
            if !manager.hasTerminalMapJobFailure {
                Button("Retry Existing Map") {
                    manager.retryPendingMapJob(bleManager: bleManager)
                }
            }
            Button("Discard and Choose New Map", role: .destructive) {
                beginNewMapSelection(discardPendingMap: true)
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(
                manager.hasTerminalMapJobFailure
                    ? "This map download has ended and cannot be retried. Discard it before choosing another area."
                    : "Retry the existing map with a fresh download link, or discard its local pending state before choosing another area."
            )
        }
        .onChange(of: [manager.hasPendingMapJob, manager.hasTerminalMapJobFailure]) { _ in
            // The question was asked about the download as it was. An open
            // dialog can keep the buttons it opened with, so when the
            // download ends, comes back or goes away under it, close it
            // rather than leave a retry button that does nothing. The next
            // tap asks about the download as it is now.
            isShowingPendingMapChoice = false
        }
        .onChange(of: focusedPackFilename) { newValue in
            scheduleRenameCommitIfNeeded(focusedFilename: newValue)
        }
        .onDisappear {
            if let commit = renameInteraction.finish() {
                commitRename(commit)
            }
        }
        .onAppear {
            manager.updateActiveDeviceMap(bleManager.activeDeviceMap)
            manager.updateDeviceMapLibrary(bleManager.deviceMapLibrary)
            manager.reconcileLastTransfer(bleManager: bleManager)
            if bleManager.isNavigationReady {
                // Requesting status normally suffices. Retry a failed SD
                // inventory once on return, never in a status-update loop.
                if scope == .savedMaps, let library = bleManager.deviceMapLibrary,
                   !library.busy, !library.error.isEmpty {
                    bleManager.requestDeviceMapLibrary()
                }
                bleManager.requestMapTransferStatus()
            }
        }
        .onChange(of: bleManager.isNavigationReady) { isReady in
            manager.reconcileLastTransfer(bleManager: bleManager)
            if isReady {
                bleManager.requestMapTransferStatus()
            }
        }
        .onChange(of: bleManager.activeDeviceMap) { descriptor in
            manager.updateActiveDeviceMap(descriptor)
        }
        .onChange(of: bleManager.deviceMapLibrary) { library in
            manager.updateDeviceMapLibrary(library)
            manager.reconcileLastTransfer(bleManager: bleManager)
        }
        .onChange(of: bleManager.mapTransferActiveMapId) { _ in
            manager.reconcileLastTransfer(bleManager: bleManager)
        }
        .onChange(of: bleManager.mapTransferActiveSessionId) { _ in
            manager.reconcileLastTransfer(bleManager: bleManager)
        }
        .onChange(of: bleManager.mapTransferActivationStatus) { _ in
            manager.reconcileLastTransfer(bleManager: bleManager)
        }
        .onChange(of: bleManager.mapTransferActivationSequence) { _ in
            manager.reconcileLastTransfer(bleManager: bleManager)
        }
        .onChange(of: bleManager.mapTransferActivationStep) { _ in
            manager.reconcileLastTransfer(bleManager: bleManager)
        }
        .onChange(of: bleManager.mapTransferActivationProgress) { _ in
            manager.reconcileLastTransfer(bleManager: bleManager)
        }
        .onChange(of: bleManager.hasFreshMapTransferStatus) { _ in
            manager.reconcileLastTransfer(bleManager: bleManager)
        }
    }

    private func removeFromDevice(_ removal: PendingDeviceMapRemoval) {
        guard removal.deviceID == bleManager.activeDeviceID,
              removal.connectionEpoch == bleManager.transferConnectionEpoch else { return }
        manager.removeInstalledMap(removal.map, bleManager: bleManager)
    }

    private func mapRow(_ row: SavedMapRowSnapshot) -> some View {
        SavedMapRow(
            manager: manager,
            row: row,
            layout: layout.wrappedValue,
            focusedPackFilename: $focusedPackFilename,
            renameInteraction: $renameInteraction,
            onCommitRename: commitRename
        )
        .environmentObject(bleManager)
    }

    @ViewBuilder
    private func deviceRemoval(for row: SavedMapRowSnapshot) -> some View {
        if let map = row.item.installedDeviceMap, bleManager.deviceMapLibrary?.selectedSessionID != map.sessionID {
            // Red, but without the destructive role: after a swipe that role
            // plays the row's deletion before the question is answered.
            Button("Remove from Bicino") {
                pendingRemoval = PendingDeviceMapRemoval(
                    rowID: row.id, map: map, deviceID: bleManager.activeDeviceID,
                    connectionEpoch: bleManager.transferConnectionEpoch)
            }
            .tint(.red)
            .disabled(bleManager.deviceMapLibrary?.isComplete != true || !bleManager.isNavigationReady)
        }
    }

    private func scheduleRenameCommitIfNeeded(focusedFilename: String?) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard focusedPackFilename == focusedFilename,
                  let commit = renameInteraction.finishIfFocusMoved(
                    to: focusedPackFilename
                  ) else {
                return
            }
            commitRename(commit)
        }
    }

    private func commitRename(_ commit: SavedMapRenameCommit) {
        guard let packURL = manager.cachedPackURLs.first(where: {
            $0.lastPathComponent == commit.filename
        }) else {
            return
        }
        manager.renameCachedPack(at: packURL, to: commit.proposedName)
    }

    private func requestNewMapSelection() {
        switch OfflineMapNewSelectionPolicy.step(
            hasPendingMapJob: manager.hasPendingMapJob,
            jobEndedForGood: manager.hasTerminalMapJobFailure,
            isBusy: manager.isBusy,
            hasDownloadedPack: manager.downloadedPackURL != nil
        ) {
        case .select:
            beginNewMapSelection(discardPendingMap: false)
        case .askRetryOrDiscard:
            isShowingPendingMapChoice = true
        case .replaceEnded:
            beginNewMapSelection(discardPendingMap: true)
        }
    }

    private func beginNewMapSelection(discardPendingMap: Bool) {
        if let commit = renameInteraction.finish() {
            commitRename(commit)
        }
        focusedPackFilename = nil
        if discardPendingMap {
            manager.discardPendingMapAndBeginSelection()
        } else {
            manager.beginMapAreaSelection()
        }
        if manager.isMapAreaSelectionActive {
            dismiss()
        }
    }
}

private struct PendingSavedMapRow: View {
    @EnvironmentObject private var bleManager: BLEManager
    @ObservedObject var manager: OfflineMapManager
    let onChooseAnotherMap: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                SavedMapThumbnail(image: nil)
                VStack(alignment: .leading, spacing: 2) {
                    Text(manager.isCheckingForServerMaps ? String(localized: "Check for unfinished maps") : (sourceSummary ?? String(localized: "Pending Offline Map")))
                        .font(.body.weight(.semibold))
                        .lineLimit(2)
                    Text(manager.isCheckingForServerMaps
                        ? (manager.isMapJobProcessing ? String(localized: "Checking the map server") : String(localized: "Map server check paused"))
                        : manager.hasTerminalMapJobFailure
                        ? String(localized: "Map preparation ended")
                        : manager.currentJob?.queueDescription != nil
                            ? (manager.currentJob?.queueDescription ?? String(localized: "Waiting in map queue"))
                        : manager.downloadProgress >= 1
                            ? String(localized: "Finishing map on this iPhone")
                            : String(localized: "Downloading to this iPhone"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if manager.errorMessage == nil,
               let progressFraction = manager.activityProgress {
                OfflineMapProgressRow(
                    title: String(localized: "Progress"),
                    percentage: Int((progressFraction * 100).rounded()),
                    fraction: progressFraction,
                    detail: nil
                )
            }

            if let preparationEstimatePresentation {
                Text(preparationEstimatePresentation.value)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .font(.caption)
                    .accessibilityLabel(
                        "Map preparation \(preparationEstimatePresentation.value)"
                    )
            }

            if let error = manager.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if manager.errorMessage != nil {
                HStack(spacing: 16) {
                    if !manager.hasTerminalMapJobFailure {
                        Button {
                            manager.retryPendingMapJob(bleManager: bleManager)
                        } label: {
                            Label(manager.isCheckingForServerMaps ? "Retry Check" : "Retry Download", systemImage: "arrow.clockwise")
                        }
                    }
                    Button("Choose Another Map", role: .destructive) {
                        onChooseAnotherMap()
                    }
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
            } else if manager.isMapJobProcessing {
                HStack(spacing: 16) {
                    Button {
                        manager.pausePendingMapJob()
                    } label: {
                        Label("Pause", systemImage: "pause.circle")
                    }
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
            } else {
                HStack(spacing: 16) {
                    Button {
                        manager.resumePendingMapJobIfNeeded(bleManager: bleManager)
                    } label: {
                        Label("Resume", systemImage: "play.circle")
                    }
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private var sourceSummary: String? {
        guard !manager.isCheckingForServerMaps,
              let regionName = manager.currentJob?.sourceRegion?.name else { return nil }
        if let area = manager.currentJob?.geometry?.areaKm2 {
            return String(localized: "\(regionName) \(Int(area.rounded())) km²")
        }
        return regionName
    }

    private var preparationEstimatePresentation:
        OfflineMapPreparationEstimatePresentation? {
        guard !manager.isCheckingForServerMaps,
              let job = manager.currentJob else { return nil }
        return OfflineMapPreparationEstimatePresentation.presentation(for: job)
    }

}

private struct OfflineMapProgressRow: View {
    let title: String
    let percentage: Int?
    let fraction: Double?
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                Spacer()
                if let percentage {
                    Text("\(percentage)%")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            if let fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView()
            }
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}

private struct DevelopmentMapsSettingsView: View {
    @ObservedObject var manager: OfflineMapManager
    @FocusState private var focusedPackFilename: String?

    var body: some View {
        Form {
            SavedMapsSettingsSection(
                manager: manager,
                focusedPackFilename: $focusedPackFilename,
                scope: .developerMaps
            )
            Section {
                Text("These maps are in your shared library but have not been published for production. Production downloads still require a compatible, production-signed artifact.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle("Development Maps")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SavedMapShareSheet: View {
    let url: URL

    var body: some View {
        NavigationView {
            VStack(spacing: 20) {
                Image(systemName: "link.circle.fill")
                    .font(.system(size: 52))
                    .foregroundColor(.accentColor)
                Text(
                    "Your friend can open this link in Bicino, preview the map, and choose whether to add it."
                )
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
                ShareLink(item: url) {
                    Label("Share Map Link", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(24)
            .navigationTitle("Share Map")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct SavedMapRow: View {
    @EnvironmentObject private var bleManager: BLEManager
    @ObservedObject var manager: OfflineMapManager
    let row: SavedMapRowSnapshot
    let layout: SettingsCollectionLayout
    @FocusState.Binding var focusedPackFilename: String?
    @Binding var renameInteraction: SavedMapRenameInteraction
    let onCommitRename: (SavedMapRenameCommit) -> Void
    @State private var isShowingInstalledConfirmation = false
    @State private var isShowingDeleteConfirmation = false
    @State private var isShowingLibraryRemovalConfirmation = false
    @State private var presentedPreview: SavedMapPreviewPresentation?
    @State private var shareAfterPreviewDismissal = false
    @State private var isShowingCatalogRename = false
    @State private var catalogRenameDraft = ""

    var body: some View {
        let item = row.item
        let displayName = item.displayName
        let packURL = item.packURL
        let hasContours = row.hasContours
        let isPausedUpload = packURL.map(manager.isPausedMapUpload) ?? false
        let needsInstallationRetry = packURL.map(manager.needsMapInstallationRetry) ?? false
        let installedDeviceMap = row.installedDeviceMap
        let isAwaitingActivation = packURL.map(
            manager.isAwaitingMapActivationConfirmation
        ) ?? false
        let previewImage = row.previewCacheKey.flatMap {
            manager.previewImage(forCacheKey: $0)
        }
        let catalogCanDownload = row.catalogCanDownload
        let catalogStatusText = row.catalogStatusText
        let catalogArtifactNeedsRefresh = row.catalogArtifactNeedsRefresh
        let uploadProgress = packURL.flatMap {
            manager.mapUploadProgress(for: $0, savedMapID: item.localRecord?.mapID)
        }
        let activationProgress = item.localRecord?.mapID == manager.lastTransferMapId
            ? manager.activationProgress
            : nil
        let activity = manager.deviceMapRowActivity.flatMap {
            $0.concerns(artifactFilename: packURL?.lastPathComponent,
                        sessionID: installedDeviceMap?.sessionID) ? $0 : nil
        }
        let failure = manager.deviceMapRowFailure.flatMap {
            $0.activity.concerns(artifactFilename: packURL?.lastPathComponent,
                                 sessionID: installedDeviceMap?.sessionID) ? $0 : nil
        }

        let rowLayout = layout == .grid
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))

        VStack(alignment: .leading, spacing: 8) {
            rowLayout {
                Button {
                    finishRenaming()
                    focusedPackFilename = nil
                    presentedPreview = SavedMapPreviewPresentation(
                        item: item,
                        displayName: displayName
                    )
                } label: {
                    SavedMapThumbnail(image: previewImage, layout: layout)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show preview for \(displayName)")
                .accessibilityHint("Opens the map preview")
                .task(id: item.id) {
                    manager.loadPreviewIfNeeded(for: item)
                }

                HStack(spacing: 6) {
                    if hasContours {
                        Image(systemName: "mountain.2")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Elevation contours included")
                    }

                    if let packURL,
                       renameInteraction.editingFilename == packURL.lastPathComponent {
                        TextField(
                            "Map name",
                            text: Binding(
                                get: { renameInteraction.draftName },
                                set: { renameInteraction.updateDraft($0) }
                            )
                        )
                            .focused($focusedPackFilename, equals: packURL.lastPathComponent)
                            .submitLabel(.done)
                            .onSubmit {
                                focusedPackFilename = nil
                            }
                            .simultaneousGesture(TapGesture().onEnded {
                                DispatchQueue.main.async {
                                    focusedPackFilename = packURL.lastPathComponent
                                }
                            })
                            .accessibilityLabel("Map name")
                            .layoutPriority(1)
                    } else if let packURL {
                        Button {
                            if let commit = renameInteraction.begin(
                                filename: packURL.lastPathComponent,
                                currentName: displayName
                            ) {
                                onCommitRename(commit)
                            }
                            DispatchQueue.main.async {
                                focusedPackFilename = packURL.lastPathComponent
                            }
                        } label: {
                            Text(displayName)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Rename \(displayName)")
                        .accessibilityHint("Edits this saved map name")
                        .layoutPriority(1)
                    } else if item.catalogMap != nil {
                        Button {
                            catalogRenameDraft = displayName
                            isShowingCatalogRename = true
                        } label: {
                            Text(displayName)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Rename \(displayName)")
                        .layoutPriority(1)
                    } else {
                        Text(displayName)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .layoutPriority(1)
                    }
                }

                if layout == .list {
                    Spacer()
                        .contentShape(Rectangle())
                        .onTapGesture { focusedPackFilename = nil }
                }

                HStack(spacing: 12) {
                    if activity != nil {
                        ProgressView()
                            .frame(width: 32, height: 32)
                            .accessibilityHidden(true)
                    } else if item.isActiveOnDevice {
                        Button {
                            finishRenaming()
                            focusedPackFilename = nil
                            isShowingInstalledConfirmation = true
                        } label: {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("\(displayName) is active on your Bicino")
                        .accessibilityHint(
                            item.isOnIPhone
                                ? "Shows the installed map status"
                                : "This map is not saved on this iPhone"
                        )
                    } else if isAwaitingActivation {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundColor(.secondary)
                            .frame(width: 32, height: 32)
                            .accessibilityLabel(
                                "Waiting for your Bicino to confirm \(displayName)"
                            )
                    } else if catalogArtifactNeedsRefresh,
                              let catalogMap = item.catalogMap {
                        Button {
                            finishRenaming()
                            focusedPackFilename = nil
                            manager.downloadCatalogMap(
                                catalogMap,
                                deviceStreamTrust: bleManager.mapTransferStreamTrust
                            )
                        } label: {
                            Image(systemName: "arrow.down.circle")
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.borderless)
                        .disabled(
                            manager.isBusy ||
                                manager.isDeviceTransferBusy ||
                                manager.hasActiveBackgroundUpload ||
                                isPausedUpload ||
                                !catalogCanDownload
                        )
                        .accessibilityLabel("Update \(displayName) on this iPhone")
                        .accessibilityHint("Downloads the current compatible map artifact")
                    } else if let packURL {
                        Button {
                            finishRenaming()
                            focusedPackFilename = nil
                            manager.transferCachedPack(at: packURL, bleManager: bleManager)
                        } label: {
                            Image(
                                systemName: isPausedUpload || needsInstallationRetry
                                    ? "arrow.clockwise.circle"
                                    : "arrow.up.circle"
                            )
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.borderless)
                        .disabled(
                            !SavedMapDeviceTransferPolicy.canStart(
                                isDeviceTransferBusy: manager.isDeviceTransferBusy,
                                hasActiveBackgroundUpload: manager.hasActiveBackgroundUpload,
                                isPausedUpload: isPausedUpload,
                                isNavigationReady: bleManager.isNavigationReady
                            ) || installedDeviceMap?.isAvailable == false ||
                                !DeviceMapListState.evaluate(library: bleManager.deviceMapLibrary,
                                    isConnected: bleManager.isNavigationReady,
                                    hasFreshStatus: bleManager.hasFreshMapTransferStatus).allowsUpload
                        )
                        .accessibilityLabel(
                            isPausedUpload
                                ? "Resume transferring \(displayName) to device"
                                : (needsInstallationRetry
                                    ? "Retry installing \(displayName) on your Bicino"
                                    : (installedDeviceMap == nil ? "Install \(displayName) on your Bicino"
                                        : "Use \(displayName) already installed on the SD card"))
                        )
                    } else if let installedDeviceMap {
                        Button {
                            finishRenaming()
                            focusedPackFilename = nil
                            manager.selectInstalledMap(installedDeviceMap, bleManager: bleManager)
                        } label: {
                            Image(systemName: "arrow.up.circle")
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.borderless)
                        .disabled(!installedDeviceMap.isAvailable || bleManager.deviceMapLibrary?.isComplete != true ||
                            !bleManager.isNavigationReady || manager.isDeviceTransferBusy || manager.hasActiveBackgroundUpload)
                        .accessibilityLabel("Use \(displayName) already installed on the SD card")
                    } else if let catalogMap = item.catalogMap {
                        Button {
                            finishRenaming()
                            focusedPackFilename = nil
                            manager.downloadCatalogMap(
                                catalogMap,
                                deviceStreamTrust: bleManager.mapTransferStreamTrust
                            )
                        } label: {
                            Image(
                                systemName: catalogCanDownload
                                    ? "arrow.down.circle"
                                    : "clock.badge.exclamationmark"
                            )
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.borderless)
                        .disabled(
                            manager.isBusy || !catalogCanDownload
                        )
                        .accessibilityLabel("Download \(displayName) to this iPhone")
                        .accessibilityHint(
                            catalogStatusText ?? String(localized: "Downloads this saved map")
                        )
                    }

                    if packURL != nil {
                        Button(role: .destructive) {
                            finishRenaming()
                            focusedPackFilename = nil
                            isShowingDeleteConfirmation = true
                        } label: {
                            Image(systemName: "trash")
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.borderless)
                        .disabled(manager.isBusy || manager.hasActiveBackgroundUpload)
                        .accessibilityLabel("Delete \(displayName)")
                    } else {
                        Color.clear
                            .frame(width: 32, height: 32)
                            .accessibilityHidden(true)
                    }
                }
            }

            if activity?.kind == .switching {
                Text("Switching to this map")
                    .font(.caption)
            } else if activity?.kind == .removing {
                Text("Removing this map from your Bicino")
                    .font(.caption)
            } else if let activationProgress {
                OfflineMapProgressRow(
                    title: manager.lastTransferOutcome == "uploading"
                        ? String(localized: "Uploading to your Bicino")
                        : String(localized: "Installing on your Bicino"),
                    percentage: activationProgress.percentage,
                    fraction: activationProgress.fraction,
                    detail: activationProgress.label
                )
            } else if let uploadProgress {
                OfflineMapProgressRow(
                    title: String(localized: "Uploading to your Bicino"),
                    percentage: Int((uploadProgress * 100).rounded()),
                    fraction: uploadProgress,
                    detail: nil
                )
            } else if activity != nil {
                OfflineMapProgressRow(
                    title: String(localized: "Uploading to your Bicino"),
                    percentage: 0,
                    fraction: 0,
                    detail: String(localized: "Connecting. If your iPhone asks to join your Bicino's Wi-Fi, allow it.")
                )
            }

            if needsInstallationRetry {
                Label("Installation result unknown. Tap Retry to send this map again and verify it.",
                      systemImage: "arrow.clockwise.circle")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else if let failure {
                Label(failure.message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundColor(.red)
            }

            if let status = catalogStatusText {
                Label(status, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .accessibilityLabel("\(displayName): \(status)")
            }

            if catalogArtifactNeedsRefresh {
                Label("Updated map available", systemImage: "arrow.down.circle")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .accessibilityLabel("\(displayName): Updated map available")
            }

            if installedDeviceMap?.isAvailable == false {
                Label("Files need repair. Swipe left to remove this copy from Bicino, then upload it again.", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundColor(.secondary)
            }

            if let mapEntryID = item.catalogMap?.mapEntryId,
               let aliasStatus = manager.catalogAliasStatus(for: mapEntryID) {
                Label(aliasStatus, systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .accessibilityLabel("\(displayName): \(aliasStatus)")
            }

            if item.canRemoveFromMapLibrary {
                Button("Remove from Map Library", role: .destructive) {
                    finishRenaming()
                    focusedPackFilename = nil
                    isShowingLibraryRemovalConfirmation = true
                }
                .disabled(manager.isBusy)
                .accessibilityHint("Removes only this app library's cloud reference")
            }
        }
        .alert("Already on Device", isPresented: $isShowingInstalledConfirmation) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This map is already installed on the device.")
        }
        .alert("Rename Map", isPresented: $isShowingCatalogRename) {
            TextField("Map name", text: $catalogRenameDraft)
            Button("Save") {
                if let map = item.catalogMap {
                    _ = manager.renameCatalogMap(map, to: catalogRenameDraft)
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This private name is shared between Bicino and Bicino Dev.")
        }
        .confirmationDialog(
            "Delete Saved Map?",
            isPresented: $isShowingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let packURL {
                    manager.deleteCachedPack(at: packURL)
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(
                SavedMapRemovalPolicy.localDeletionMessage(
                    displayName: displayName,
                    libraryCopyRemains: item.hasKnownMapLibraryCopy
                )
            )
        }
        .confirmationDialog(
            "Remove from Map Library?",
            isPresented: $isShowingLibraryRemovalConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove from Map Library", role: .destructive) {
                if let map = item.catalogMap {
                    manager.removeCatalogMapFromLibrary(map)
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(
                SavedMapRemovalPolicy.libraryRemovalMessage(
                    displayName: displayName
                )
            )
        }
        .sheet(item: $presentedPreview, onDismiss: {
            guard shareAfterPreviewDismissal else { return }
            shareAfterPreviewDismissal = false
            manager.createShare(for: item)
        }) { preview in
            SavedMapPreviewSheet(manager: manager, preview: preview) {
                shareAfterPreviewDismissal = true
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func finishRenaming() {
        if let commit = renameInteraction.finish() {
            onCommitRename(commit)
        }
    }
}

private struct SavedMapPreviewPresentation: Identifiable {
    let item: SavedMapListItem
    let displayName: String

    var id: String { item.id }
}

private struct SavedMapPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var bleManager: BLEManager
    @ObservedObject var manager: OfflineMapManager
    let preview: SavedMapPreviewPresentation
    let onShareRequested: () -> Void
    @State private var previewLoadFinished = false

    var body: some View {
        let image = manager.detailPreviewImage(for: preview.item)
        let currentItem = manager.savedMapListItems(
            activeDeviceMap: bleManager.activeDeviceMap,
            deviceMapLibrary: bleManager.deviceMapLibrary
        ).first {
            $0.id == preview.item.id ||
                (preview.item.installedDeviceMap != nil &&
                    $0.installedDeviceMap?.sessionID == preview.item.installedDeviceMap?.sessionID)
        }
        let topography = preview.item.packURL.flatMap {
            SavedMapArtifactMetadataStore.load(for: $0)?.topography
        }

        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                            .accessibilityLabel("\(preview.displayName) map preview")
                    } else {
                        Color(uiColor: .secondarySystemFill)
                            .aspectRatio(5.0 / 3.0, contentMode: .fit)
                            .overlay {
                                if !previewLoadFinished || manager.isDetailPreviewLoading(for: preview.item) {
                                    ProgressView("Loading map preview…")
                                } else {
                                    Label("Map preview unavailable", systemImage: "map")
                                        .foregroundColor(.secondary)
                                }
                            }
                    }

                    switch DeviceMapCopyState.evaluate(
                        installed: currentItem?.installedDeviceMap,
                        isActive: currentItem?.isActiveOnDevice == true,
                        library: bleManager.deviceMapLibrary,
                        isConnected: bleManager.isNavigationReady,
                        hasFreshStatus: bleManager.hasFreshMapTransferStatus
                    ) {
                    case .needsRepair:
                        Label("This map's copy on your Bicino needs repair.", systemImage: "exclamationmark.triangle")
                            .foregroundColor(.secondary)
                    case .saved:
                        Label("This map is saved to your Bicino.", systemImage: "checkmark.circle.fill")
                            .foregroundColor(.green)
                    case .checking where preview.item.isOnIPhone || currentItem?.installedDeviceMap != nil:
                        Label("Checking whether this map is saved to your Bicino.", systemImage: "arrow.up.circle")
                            .foregroundColor(.secondary)
                    case .missing where preview.item.isOnIPhone:
                        Label("This map is saved to your iPhone, but not your Bicino yet.", systemImage: "arrow.up.circle")
                            .foregroundColor(.secondary)
                    case .disconnected where preview.item.isOnIPhone:
                        Label("This map is saved to your iPhone. Connect to your Bicino to check its copy.",
                              systemImage: "arrow.up.circle")
                            .foregroundColor(.secondary)
                    case .missing, .disconnected, .checking, .unknown:
                        EmptyView()
                    }

                    if let packURL = preview.item.packURL, manager.savedMapLacksDurableContract(packURL) {
                        Label(
                            "Not a durable map, so an update may stop it working. Download this area again with current firmware to replace it.",
                            systemImage: "clock.arrow.circlepath"
                        )
                        .foregroundStyle(.secondary)
                    }

                    if let topography {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(
                                "\(topography.minorIntervalM) m contours · \(topography.indexIntervalM) m index lines"
                            )
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            ForEach(
                                Array(topography.sources.enumerated()),
                                id: \.offset
                            ) { _, source in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(source.id) · \(source.release)")
                                        .font(.subheadline.weight(.semibold))
                                    Text(
                                        "\(source.surfaceModel) · " +
                                            source.verticalDatum
                                    )
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    if let attributionURL = URL(
                                        string: source.attributionURL
                                    ) {
                                        Link(
                                            "Source attribution",
                                            destination: attributionURL
                                        )
                                        .font(.caption)
                                    }
                                    if let notice = copernicusTopographyNotice(
                                        for: source
                                    ) {
                                        Text(notice)
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .contain)
                    }

                    if preview.item.isAvailableInLibrary {
                        Button {
                            onShareRequested()
                            dismiss()
                        } label: {
                            Label("Share this map", systemImage: "square.and.arrow.up")
                                .labelStyle(.titleAndIcon)
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 15)
                                .foregroundColor(.white)
                                .background(
                                    Color.blue,
                                    in: RoundedRectangle(cornerRadius: 24, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(manager.isBusy)
                        .opacity(manager.isBusy ? 0.5 : 1)
                        .accessibilityIdentifier("saved-map-preview-share")
                        .padding(.top, 4)
                    }
                }
                .padding(16)
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle(preview.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        dismiss()
                    }
                }
            }
        }
        .task(id: preview.id) {
            previewLoadFinished = false
            await manager.loadDetailPreviewIfNeeded(for: preview.item)
            if !Task.isCancelled { previewLoadFinished = true }
        }
    }
}

private struct SavedMapThumbnail: View {
    let image: UIImage?
    var layout: SettingsCollectionLayout = .list

    var body: some View {
        Group {
            if layout == .grid {
                thumbnail
                    .aspectRatio(5.0 / 3.0, contentMode: .fit)
                    .frame(maxWidth: .infinity)
            } else {
                thumbnail.frame(width: 52, height: 36)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(Color.secondary.opacity(0.16), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }

    private var thumbnail: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(uiColor: .secondarySystemFill))

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(4)
            } else {
                Image(systemName: "map")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct OfflineMapDeviceTransferSettingsSection: View {
    @EnvironmentObject private var bleManager: BLEManager
    @ObservedObject var manager: OfflineMapManager

    var body: some View {
        Section(header: Text("Device Transfer")) {
            SettingsValueRow(
                title: String(localized: "BLE"),
                value: bleManager.isNavigationReady ? String(localized: "Ready") : String(localized: "Not Ready")
            )
            SettingsValueRow(
                title: String(localized: "Transfer"),
                value: bleManager.mapTransferStatusDescription
            )
            if let localURL = manager.downloadedPackURL {
                SettingsValueRow(title: String(localized: "Selected Map"), value: manager.displayName(forCachedPack: localURL))
            }

            if manager.transferProgress > 0 && manager.transferProgress < 1 {
                ProgressView(value: manager.transferProgress)
            }
        }
    }
}

private struct FirmwareUpdateSettingsSection: View {
    @EnvironmentObject private var bleManager: BLEManager
    @ObservedObject var manager: FirmwareUpdateManager

    var body: some View {
        Section(header: Text("Firmware Update")) {
            SettingsValueRow(
                title: String(localized: "Current"),
                value: currentFirmwareSummary
            )
            if !bleManager.firmwareGitSha.isEmpty {
                SettingsValueRow(
                    title: String(localized: "Current SHA"),
                    value: String(bleManager.firmwareGitSha.prefix(12))
                )
            }
            SettingsValueRow(
                title: String(localized: "Target"),
                value: bleManager.firmwareTarget.isEmpty ? String(localized: "unknown") : bleManager.firmwareTarget
            )
            if let positionSource = bleManager.positionSourceMetadata {
                SettingsValueRow(title: String(localized: "Position Source"), value: positionSource.label)
            }
            SettingsValueRow(
                title: String(localized: "Status"),
                value: manager.statusMessage.isEmpty ? bleManager.firmwareUpdateStatus : manager.statusMessage
            )
            if let storageBackend = bleManager.deviceStorageBackend {
                SettingsValueRow(
                    title: String(localized: "Storage"),
                    value: storageBackend
                )
            }
            SettingsValueRow(
                title: String(localized: "OTA Slot"),
                value: otaSlotSummary
            )
            if let notice = manager.layoutMigrationNotice {
                Text(notice.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TextField("Manifest Base URL", text: $manager.manifestBaseURLString)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            Toggle("Allow Developer Downgrade", isOn: $manager.allowDeveloperDowngrade)

            if !manager.lastManifestURLString.isEmpty {
                SettingsValueRow(
                    title: String(localized: "Manifest"),
                    value: manager.lastManifestURLString
                )
            }

            if let manifest = manager.latestManifest {
                SettingsValueRow(
                    title: String(localized: "Available"),
                    value: "\(manifest.version) (\(manifest.build))"
                )
            }

            if manager.downloadProgress > 0 && manager.downloadProgress < 1 {
                ProgressView(value: manager.downloadProgress)
            }
            if manager.uploadProgress > 0 && manager.uploadProgress < 1 {
                ProgressView(value: manager.uploadProgress)
            }
            if let error = manager.errorMessage ?? bleManager.firmwareUpdateLastError {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            Button {
                manager.refreshDeviceFirmwareStatus(bleManager: bleManager)
            } label: {
                Label("Refresh Firmware Status", systemImage: "arrow.clockwise")
            }
            .disabled(!bleManager.isNavigationReady)

            Button {
                manager.checkForUpdate(bleManager: bleManager)
            } label: {
                Label("Check for Firmware Update", systemImage: "square.and.arrow.down")
            }
            .disabled(manager.isBusy || !bleManager.isNavigationReady)

            Button {
                manager.installLatest(bleManager: bleManager)
            } label: {
                Label("Install Firmware Update", systemImage: "arrow.up.forward.app")
            }
            .disabled(!canInstall)

            ForgetUnfinishedFirmwareUpdateButton(manager: manager)
        }
    }

    private var canInstall: Bool {
        guard !manager.isBusy,
              bleManager.isNavigationReady,
              let manifest = manager.offeredManifest(for: bleManager) else {
            return false
        }
        return manager.isUpdateAllowed(manifest, bleManager: bleManager)
    }

    private var currentFirmwareSummary: String {
        if bleManager.firmwareVersion.isEmpty && bleManager.firmwareBuild == 0 {
            return String(localized: "unknown")
        }
        return "\(bleManager.firmwareVersion) (\(bleManager.firmwareBuild))"
    }

    private var otaSlotSummary: String {
        switch FirmwareUpdateManager.deviceCapacity(bleManager) {
        case .slot(let bytes):
            return String(localized: "\(bytes / 1024) KiB")
        case .ineligible:
            return bleManager.firmwareOTAEligibilityCode ?? String(localized: "not eligible")
        case .unknown:
            return String(localized: "unknown")
        }
    }
}

private struct DeviceScreensSettingsSection: View {
    @EnvironmentObject private var bleManager: BLEManager
    let offlineMapManager: OfflineMapManager
    @Binding var layout: SettingsCollectionLayout

    var body: some View {
        Section {
            Group {
                if layout == .grid {
                    SettingsCollectionGrid(bleManager.availableDeviceScreens) { screen in
                        SettingsCollectionTile {
                            SettingsDeviceScreenArtwork(type: screen.wireType)
                            Text(screen.wireType.displayTitle)
                                .font(.subheadline.weight(.semibold))
                            HStack(spacing: 4) {
                                mapStyleLink(for: screen)
                                Spacer(minLength: 0)
                                screenToggle(screen)
                            }
                        }
                    }
                } else {
                    ForEach(bleManager.availableDeviceScreens) { screen in
                        HStack(spacing: 4) {
                            Text(screen.wireType.displayTitle)
                            mapStyleLink(for: screen)
                            Spacer()
                            screenToggle(screen)
                        }
                    }
                }

            }
            .disabled(!bleManager.supportsDeviceSettings || !bleManager.hasReceivedDeviceCapabilities)
        } header: {
            HStack {
                Text("Bicino Screens")
                Spacer()
                SettingsCollectionLayoutPicker(layout: $layout)
            }
        } footer: {
            if bleManager.hasReceivedDeviceCapabilities {
                Text("Update Bicino firmware to reorder screens. \(mapStyleFooter)")
            } else {
                Text("Connect Bicino to edit screens.")
            }
        }
    }

    @ViewBuilder
    private func mapStyleLink(for screen: DeviceScreen) -> some View {
        if let styleScreen = mapStyleScreen(for: screen) {
            NavigationLink {
                MapStyleSettingsView(screen: styleScreen, offlineMapManager: offlineMapManager)
            } label: {
                Image(systemName: "gearshape")
                    .frame(width: 44, height: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(mapStyleAccessibilityLabel(for: screen))
        }
    }

    private func screenToggle(_ screen: DeviceScreen) -> some View {
        Toggle(screen.wireType.displayTitle, isOn: Binding(
            get: { bleManager.isDeviceScreenEnabled(screen) },
            set: { bleManager.setDeviceScreen(screen, enabled: $0) }
        ))
        .labelsHidden()
        .accessibilityLabel("\(screen.wireType.displayTitle) screen")
        .disabled(bleManager.isOnlyEnabledDeviceScreen(screen))
    }

    private var mapStyleFooter: String {
        if bleManager.supportsIndependentMapProfiles {
            return String(localized: "Use the gear buttons to configure Map and Map + Navigation independently.")
        }
        return String(localized: "This firmware uses one shared style for Map and Map + Navigation. Either gear opens the shared Map Screens settings.")
    }

    private func mapStyleAccessibilityLabel(for screen: DeviceScreen) -> String {
        if !bleManager.supportsIndependentMapProfiles {
            return String(localized: "Shared Map Screens UI settings, affects Map and Map + Navigation")
        }
        return String(localized: "\(screen.wireType.displayTitle) UI settings")
    }

    private func mapStyleScreen(for screen: DeviceScreen) -> MapStyleScreen? {
        switch screen {
        case .map:
            return .map
        case .mapPlusNavigation:
            return bleManager.supportsIndependentMapProfiles
                ? .mapPlusNavigation
                : .map
        case .navigation, .rideStats, .batteryStatus, .worldRadio, .elevation:
            return nil
        }
    }
}

private struct NavigationOverlaysSettingsSection: View {
    @EnvironmentObject private var bleManager: BLEManager

    var body: some View {
        Section {
            Toggle("Route Line", isOn: $bleManager.showRouteOverlay)
                .onChange(of: bleManager.showRouteOverlay) { _ in
                    bleManager.sendVisibilityMask()
                }
            Toggle("Current Position", isOn: $bleManager.showCurrentPosition)
                .onChange(of: bleManager.showCurrentPosition) { _ in
                    bleManager.sendVisibilityMask()
                }
        } header: {
            Text("Navigation Overlays")
        } footer: {
            Text(
                "Show or hide live navigation layers drawn above both map screens."
            )
        }
        .disabled(!bleManager.supportsDeviceSettings)
    }
}

private enum MapStyleScreen {
    case map
    case mapPlusNavigation

    var title: String {
        switch self {
        case .map: return String(localized: "Map")
        case .mapPlusNavigation: return String(localized: "Map + Navigation")
        }
    }

    var deviceScreen: DeviceScreen {
        switch self {
        case .map: return .map
        case .mapPlusNavigation: return .mapPlusNavigation
        }
    }

    func settingID(map: UInt8, mapPlusNavigation: UInt8) -> UInt8 {
        self == .map ? map : mapPlusNavigation
    }
}

private struct MapStyleSettingsView: View {
    @EnvironmentObject private var bleManager: BLEManager
    let screen: MapStyleScreen
    @ObservedObject var offlineMapManager: OfflineMapManager

    private var labelsAvailable: Bool {
        (bleManager.activeMapRendererFormat ?? 0) >= 2 &&
            bleManager.activeMapLabelProfileVersion == 1 &&
            bleManager.activeMapFontAssetHealthy
    }

    private var poisAvailable: Bool {
        bleManager.activeMapRendererFormat == 5 &&
            bleManager.activeMapPoiProfileVersion == 1 &&
            bleManager.activeMapPoiIndexProfileVersion == 1 &&
            bleManager.activeMapPoiDataHealthy &&
            bleManager.activeMapPoiIndexHealthy
    }

    private var poisFooter: String {
        if !poisAvailable {
            return String(localized: "Download the active map again to add points of interest.")
        }
        return String(localized: "Points of interest appear at supported zoom levels and apply immediately.")
    }

    private var preferredLanguageName: String {
        guard let tag = bleManager.activeMapLabelLanguages.first else {
            return String(localized: "map language")
        }
        return Locale.current.localizedString(forIdentifier: tag) ?? tag
    }

    private var labelLanguagesNeedUpdate: Bool {
        labelsAvailable &&
            bleManager.activeMapLabelLanguages !=
                bleManager.offlineMapLabelProfile.preferredLanguages
    }

    private var streetLabelsFooter: String {
        if (bleManager.activeMapRendererFormat ?? 0) < 2 {
            return String(localized: "Download this map again to add street names.")
        }
        if !bleManager.activeMapFontAssetHealthy {
            return String(localized: "This map's street-name font asset is unavailable. Download the map again to repair it.")
        }
        if labelLanguagesNeedUpdate {
            return String(localized: "Update this map to use your current language preferences for street names.")
        }
        if !labelsEnabled.wrappedValue {
            return String(localized: "Street names are hidden on this screen.")
        }
        return String(localized: "Follow Roads and Keep Upright apply immediately. Changing the language on your Bicino or iPhone may require a map update.")
    }

    private var navigationTitle: String {
        screen == .map && !bleManager.supportsIndependentMapProfiles
            ? String(localized: "Map Screens")
            : screen.title
    }

    private func binding<Value>(
        map: ReferenceWritableKeyPath<BLEManager, Value>,
        mapPlusNavigation: ReferenceWritableKeyPath<BLEManager, Value>
    ) -> Binding<Value> {
        let keyPath = screen == .map ? map : mapPlusNavigation
        return Binding(
            get: { bleManager[keyPath: keyPath] },
            set: { bleManager[keyPath: keyPath] = $0 }
        )
    }

    private var minPolygonSize: Binding<Double> {
        binding(map: \.minPolygonSize, mapPlusNavigation: \.mapPlusNavigationMinPolygonSize)
    }

    private var detailLevel: Binding<Int> {
        binding(map: \.detailLevel, mapPlusNavigation: \.mapPlusNavigationDetailLevel)
    }

    private var routeLineWidth: Binding<Double> {
        binding(map: \.routeLineWidth, mapPlusNavigation: \.mapPlusNavigationRouteLineWidth)
    }

    private var streetLineWidth: Binding<Double> {
        binding(map: \.streetLineWidth, mapPlusNavigation: \.mapPlusNavigationStreetLineWidth)
    }

    private var positionMarkerScale: Binding<Double> {
        binding(map: \.positionMarkerScale, mapPlusNavigation: \.mapPlusNavigationPositionMarkerScale)
    }

    private var zoomLevel: Binding<Int> {
        binding(map: \.zoomLevel, mapPlusNavigation: \.mapPlusNavigationZoomLevel)
    }

    private var labelDensity: Binding<Int> {
        binding(map: \.mapLabelDensity,
                mapPlusNavigation: \.mapPlusNavigationLabelDensity)
    }

    private var labelsEnabled: Binding<Bool> {
        binding(map: \.mapLabelsEnabled,
                mapPlusNavigation: \.mapPlusNavigationLabelsEnabled)
    }

    private var labelLanguageMode: Binding<Int> {
        binding(map: \.mapLabelLanguageMode,
                mapPlusNavigation: \.mapPlusNavigationLabelLanguageMode)
    }

    private var labelTextSize: Binding<Int> {
        binding(map: \.mapLabelTextSize,
                mapPlusNavigation: \.mapPlusNavigationLabelTextSize)
    }

    private var labelOrientation: Binding<Int> {
        binding(map: \.mapLabelOrientation,
                mapPlusNavigation: \.mapPlusNavigationLabelOrientation)
    }

    private var showMajorRoads: Binding<Bool> {
        binding(map: \.showMajorRoads, mapPlusNavigation: \.mapPlusNavigationShowMajorRoads)
    }

    private var showLocalStreets: Binding<Bool> {
        binding(map: \.showLocalStreets, mapPlusNavigation: \.mapPlusNavigationShowLocalStreets)
    }

    private var localRoadsControl: Binding<Bool> {
        guard !bleManager.supportsExtendedMapVisibility else {
            return showLocalStreets
        }
        return Binding(
            get: { showLocalStreets.wrappedValue || showServiceRoads.wrappedValue },
            set: {
                showLocalStreets.wrappedValue = $0
                showServiceRoads.wrappedValue = $0
            }
        )
    }

    private var showPaths: Binding<Bool> {
        binding(map: \.showPaths, mapPlusNavigation: \.mapPlusNavigationShowPaths)
    }

    private var pathsControl: Binding<Bool> {
        guard !bleManager.supportsExtendedMapVisibility else {
            return showPaths
        }
        return Binding(
            get: { showPaths.wrappedValue || showTracks.wrappedValue },
            set: {
                showPaths.wrappedValue = $0
                showTracks.wrappedValue = $0
            }
        )
    }

    private var showTracks: Binding<Bool> {
        binding(map: \.showTracks, mapPlusNavigation: \.mapPlusNavigationShowTracks)
    }

    private var showServiceRoads: Binding<Bool> {
        binding(map: \.showServiceRoads, mapPlusNavigation: \.mapPlusNavigationShowServiceRoads)
    }

    private var showRailways: Binding<Bool> {
        binding(map: \.showRailways, mapPlusNavigation: \.mapPlusNavigationShowRailways)
    }

    private var showBuildings: Binding<Bool> {
        binding(map: \.showBuildings, mapPlusNavigation: \.mapPlusNavigationShowBuildings)
    }

    private var showGreenSpace: Binding<Bool> {
        binding(map: \.showGreenSpace, mapPlusNavigation: \.mapPlusNavigationShowGreenSpace)
    }

    private var showWater: Binding<Bool> {
        binding(map: \.showWater, mapPlusNavigation: \.mapPlusNavigationShowWater)
    }

    private var showOtherAreas: Binding<Bool> {
        binding(map: \.showOtherAreas, mapPlusNavigation: \.mapPlusNavigationShowOtherAreas)
    }

    private var showContours: Binding<Bool> {
        binding(map: \.showContours, mapPlusNavigation: \.mapPlusNavigationShowContours)
    }

    private var showPOIShops: Binding<Bool> {
        binding(map: \.showPOIShops,
                mapPlusNavigation: \.mapPlusNavigationShowPOIShops)
    }

    private var showPOIRestaurantsAndCafes: Binding<Bool> {
        binding(map: \.showPOIRestaurantsAndCafes,
                mapPlusNavigation: \.mapPlusNavigationShowPOIRestaurantsAndCafes)
    }

    private var showPOIPublicToilets: Binding<Bool> {
        binding(map: \.showPOIPublicToilets,
                mapPlusNavigation: \.mapPlusNavigationShowPOIPublicToilets)
    }

    private var showPOIGasStations: Binding<Bool> {
        binding(map: \.showPOIGasStations,
                mapPlusNavigation: \.mapPlusNavigationShowPOIGasStations)
    }

    private var showPOIBicycleServices: Binding<Bool> {
        binding(map: \.showPOIBicycleServices,
                mapPlusNavigation: \.mapPlusNavigationShowPOIBicycleServices)
    }

    private var topographicContoursFooter: String {
        if !bleManager.hasReceivedDeviceCapabilities {
            return String(localized: "Connect your Bicino to check contour support.")
        }
        if !bleManager.supportsTopographicContours {
            return String(localized: "Update your Bicino's firmware to render topographic contours.")
        }
        if bleManager.isEPaperDevice {
            return String(localized: "This e-paper display installs topographic maps but does not draw contour lines.")
        }
        if !bleManager.topographicContoursAvailable {
            return String(localized: "Download and install a topographic map before enabling contours.")
        }
        if !bleManager.activeMapTopographySectionHealthy {
            return String(localized: "The active map's contour section is unavailable. Reinstall the map.")
        }
        if !bleManager.activeMapContainsContours {
            return String(localized: "The active map is valid but contains no contour lines for this area.")
        }
        if let minor = bleManager.activeMapContourMinorIntervalM,
           let index = bleManager.activeMapContourIndexIntervalM {
            return String(localized: "Shows \(minor) m contours with darker \(index) m index lines below roads and routes.")
        }
        return String(localized: "Contours are drawn below roads, labels, routes, and position markers.")
    }

    private var birdsEyeFooter: String {
        if !bleManager.hasReceivedDeviceCapabilities {
            return String(localized: "Connect your Bicino to check bird's-eye view support.")
        }
        if !bleManager.supportsBirdsEyeMapNavigation {
            return String(localized: "Update your Bicino's firmware to enable bird's-eye view.")
        }
        if !bleManager.supportsBirdsEyeMapNavigationPerspective {
            return String(localized: "Tilts the Map + Navigation screen. Update your Bicino's firmware to adjust the perspective.")
        }
        if !bleManager.supportsBirdsEyeMapNavigationStrongerPerspective {
            return String(localized: "Choose how strongly Map + Navigation tilts. Update your Bicino's firmware for Very Strong and Maximum.")
        }
        return String(localized: "Choose how strongly Map + Navigation tilts. The ordinary Map screen stays flat.")
    }

    private var birdsEyePerspectiveOptions: [MapNavigationBirdsEyePerspective] {
        bleManager.supportsBirdsEyeMapNavigationStrongerPerspective
            ? MapNavigationBirdsEyePerspective.allCases
            : MapNavigationBirdsEyePerspective.baselineCases
    }

    private var birdsEyePerspectiveSelection: Binding<MapNavigationBirdsEyePerspective> {
        Binding(
            get: {
                bleManager.mapPlusNavigationBirdsEyePerspective.supportedValue(
                    supportsStrongerPerspectives:
                        bleManager.supportsBirdsEyeMapNavigationStrongerPerspective
                )
            },
            set: { bleManager.mapPlusNavigationBirdsEyePerspective = $0 }
        )
    }

    var body: some View {
        Form {
            if screen == .map && bleManager.supportsContinuousCamera {
                Section(header: Text("Map Mode")) {
                    Picker("Rotation", selection: $bleManager.mapRotationMode) {
                        Text("North Up").tag(0)
                        Text("Course Up").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: bleManager.mapRotationMode) { newValue in
                        bleManager.sendSetting(id: 6, value: Int32(newValue))
                    }
                }
            }

            if screen == .mapPlusNavigation && !bleManager.isEPaperDevice {
                Section(header: Text("Map Mode"), footer: Text(
                    bleManager.supportsMapNavigationOrientation
                        ? "Course Up follows your direction of travel. North Up keeps the map bearing fixed. Label orientation is configured separately."
                        : "Independent navigation orientation requires supported development firmware. Your selection is retained for a compatible device."
                )) {
                    Picker("Rotation", selection: $bleManager.mapPlusNavigationRotationMode) {
                        Text("North Up").tag(0)
                        Text("Course Up").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .disabled(!bleManager.hasReceivedDeviceCapabilities ||
                              !bleManager.supportsMapNavigationOrientation)
                    .onChange(of: bleManager.mapPlusNavigationRotationMode) { value in
                        bleManager.sendSetting(
                            id: DeviceBLEProtocol.mapPlusNavigationRotationSettingID,
                            value: Int32(value)
                        )
                    }
                }
                Section(header: Text("View"), footer: Text(birdsEyeFooter)) {
                    Toggle(
                        "Bird's-Eye View",
                        isOn: $bleManager.mapPlusNavigationBirdsEyeViewEnabled
                    )
                    .onChange(
                        of: bleManager.mapPlusNavigationBirdsEyeViewEnabled
                    ) { enabled in
                        bleManager.sendSetting(
                            id: DeviceBLEProtocol.mapPlusNavigationBirdsEyeViewSettingID,
                            value: enabled ? 1 : 0
                        )
                    }
                    .disabled(
                        !bleManager.hasReceivedDeviceCapabilities ||
                            !bleManager.supportsBirdsEyeMapNavigation
                    )

                    if bleManager.supportsBirdsEyeMapNavigationPerspective {
                        Picker(
                            "Perspective",
                            selection: birdsEyePerspectiveSelection
                        ) {
                            ForEach(birdsEyePerspectiveOptions) { perspective in
                                Text(perspective.title).tag(perspective)
                            }
                        }
                        .pickerStyle(.menu)
                        .onChange(
                            of: bleManager.mapPlusNavigationBirdsEyePerspective
                        ) { perspective in
                            bleManager.sendSetting(
                                id: DeviceBLEProtocol.mapPlusNavigationBirdsEyePerspectiveSettingID,
                                value: Int32(perspective.rawValue)
                            )
                        }
                        .disabled(!bleManager.mapPlusNavigationBirdsEyeViewEnabled)
                    }

                    if bleManager.supports3DBuildings {
                        Toggle(
                            "3D Buildings",
                            isOn: $bleManager.mapPlusNavigation3DBuildingsEnabled
                        )
                        .onChange(
                            of: bleManager.mapPlusNavigation3DBuildingsEnabled
                        ) { enabled in
                            bleManager.sendSetting(
                                id: DeviceBLEProtocol.mapPlusNavigation3DBuildingsSettingID,
                                value: enabled ? 1 : 0
                            )
                        }
                        .disabled(!bleManager.mapPlusNavigationBirdsEyeViewEnabled)
                    }
                }
            }

            Section(header: Text("Roads & Paths"), footer: Text("Service roads commonly include driveways and internal compound roads. Separate Service Roads and Tracks require current v2 map downloads; legacy maps keep each pair combined.")) {
                Toggle("Major Roads", isOn: showMajorRoads)
                    .onChange(of: showMajorRoads.wrappedValue) { _ in sendVisibilityMask() }
                Toggle(bleManager.supportsExtendedMapVisibility
                       ? "Residential & Local Roads"
                       : "Residential, Local & Service Roads",
                       isOn: localRoadsControl)
                    .onChange(of: localRoadsControl.wrappedValue) { _ in sendVisibilityMask() }
                if bleManager.supportsExtendedMapVisibility {
                    Toggle("Service Roads", isOn: showServiceRoads)
                        .onChange(of: showServiceRoads.wrappedValue) { _ in sendVisibilityMask() }
                }
                Toggle(bleManager.supportsExtendedMapVisibility
                       ? "Paths & Footways"
                       : "Paths, Footways & Tracks",
                       isOn: pathsControl)
                    .onChange(of: pathsControl.wrappedValue) { _ in sendVisibilityMask() }
                if bleManager.supportsExtendedMapVisibility {
                    Toggle("Tracks", isOn: showTracks)
                        .onChange(of: showTracks.wrappedValue) { _ in sendVisibilityMask() }
                }
                Toggle("Railways", isOn: showRailways)
                    .onChange(of: showRailways.wrappedValue) { _ in sendVisibilityMask() }
            }

            Section(header: Text("Places & Terrain"), footer: Text(topographicContoursFooter)) {
                Toggle("Buildings", isOn: showBuildings)
                    .onChange(of: showBuildings.wrappedValue) { _ in sendVisibilityMask() }
                Toggle("Parks & Nature", isOn: showGreenSpace)
                    .onChange(of: showGreenSpace.wrappedValue) { _ in sendVisibilityMask() }
                Toggle("Water", isOn: showWater)
                    .onChange(of: showWater.wrappedValue) { _ in sendVisibilityMask() }
                Toggle("Other Areas", isOn: showOtherAreas)
                    .onChange(of: showOtherAreas.wrappedValue) { _ in sendVisibilityMask() }
                Toggle("Topographic Contours", isOn: showContours)
                    .disabled(!bleManager.topographicContoursAvailable)
                    .onChange(of: showContours.wrappedValue) { _ in
                        sendVisibilityMask()
                    }
            }

            if bleManager.supportsMapPois {
                Section(header: Text("Points of Interest"), footer: Text(poisFooter)) {
                    Group {
                        Toggle("Shops", isOn: showPOIShops)
                            .onChange(of: showPOIShops.wrappedValue) { _ in
                                sendVisibilityMask()
                            }
                        Toggle("Restaurants & Cafes", isOn: showPOIRestaurantsAndCafes)
                            .onChange(of: showPOIRestaurantsAndCafes.wrappedValue) { _ in
                                sendVisibilityMask()
                            }
                        Toggle("Public Toilets", isOn: showPOIPublicToilets)
                            .onChange(of: showPOIPublicToilets.wrappedValue) { _ in
                                sendVisibilityMask()
                            }
                        Toggle("Gas Stations", isOn: showPOIGasStations)
                            .onChange(of: showPOIGasStations.wrappedValue) { _ in
                                sendVisibilityMask()
                            }
                        Toggle("Bicycle Shops & Repair", isOn: showPOIBicycleServices)
                            .onChange(of: showPOIBicycleServices.wrappedValue) { _ in
                                sendVisibilityMask()
                            }
                    }
                    .disabled(!poisAvailable)

                    if !poisAvailable {
                        Button("Download Active Map Again") {
                            offlineMapManager.regenerateActiveMap(
                                bleManager: bleManager,
                                purpose: .pointsOfInterest
                            )
                        }
                        .disabled(offlineMapManager.isBusy ||
                                  bleManager.mapTransferActiveMapId.isEmpty)
                    }
                }
            }

            Section(header: Text("Map Rendering"), footer: Text("Feature toggles control map categories; polygon size filters tiny filled areas.")) {
                VStack(alignment: .leading) {
                    HStack {
                        Text("Min Polygon Size")
                        Spacer()
                        Text("\(Int(minPolygonSize.wrappedValue)) px²")
                            .foregroundColor(.secondary)
                    }
                    Slider(value: minPolygonSize, in: 0...50, step: 5)
                        .onChange(of: minPolygonSize.wrappedValue) { newValue in
                            sendSetting(mapID: 1, mapPlusNavigationID: DeviceBLEProtocol.mapPlusNavigationMinPolygonSizeSettingID, value: Int32(newValue))
                        }
                }
            }

            Section(header: Text("Detail Level"), footer: Text("Controls small-area density without overriding feature visibility.")) {
                Picker("Detail", selection: detailLevel) {
                    Text("Low").tag(0)
                    Text("Medium").tag(1)
                    Text("High").tag(2)
                }
                .pickerStyle(.segmented)
                .onChange(of: detailLevel.wrappedValue) { newValue in
                    sendSetting(mapID: 2, mapPlusNavigationID: DeviceBLEProtocol.mapPlusNavigationDetailLevelSettingID, value: Int32(newValue))
                }
            }

            if bleManager.supportsStreetLabels {
                Section(
                    header: Text("Street Labels"),
                    footer: Text(streetLabelsFooter)
                ) {
                    Toggle("Show Street Labels", isOn: labelsEnabled)
                        .onChange(of: labelsEnabled.wrappedValue) { _ in
                            bleManager.sendStreetLabelDensity(
                                for: screen.deviceScreen
                            )
                        }
                        .disabled(!labelsAvailable)

                    Group {
                        Picker("Density", selection: labelDensity) {
                            Text("Major Roads").tag(1)
                            Text("Balanced").tag(2)
                            Text("All Roads").tag(3)
                        }
                        .onChange(of: labelDensity.wrappedValue) { _ in
                            bleManager.sendStreetLabelDensity(
                                for: screen.deviceScreen
                            )
                        }

                        Picker("Language", selection: labelLanguageMode) {
                            Text("Local").tag(0)
                            Text("Preferred — \(preferredLanguageName)").tag(1)
                            Text("Local + Preferred").tag(2)
                        }
                        .onChange(of: labelLanguageMode.wrappedValue) { newValue in
                            sendSetting(
                                mapID: DeviceBLEProtocol.mapLabelLanguageModeSettingID,
                                mapPlusNavigationID: DeviceBLEProtocol.mapPlusNavigationLabelLanguageModeSettingID,
                                value: Int32(newValue)
                            )
                        }

                        Picker("Text Size", selection: labelTextSize) {
                            Text("Small").tag(0)
                            Text("Standard").tag(1)
                            Text("Large").tag(2)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: labelTextSize.wrappedValue) { newValue in
                            sendSetting(
                                mapID: DeviceBLEProtocol.mapLabelTextSizeSettingID,
                                mapPlusNavigationID: DeviceBLEProtocol.mapPlusNavigationLabelTextSizeSettingID,
                                value: Int32(newValue)
                            )
                        }

                        Picker("Orientation", selection: labelOrientation) {
                            Text("Follow Roads").tag(0)
                            Text("Keep Upright").tag(1)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: labelOrientation.wrappedValue) { newValue in
                            sendSetting(
                                mapID: DeviceBLEProtocol.mapLabelOrientationSettingID,
                                mapPlusNavigationID: DeviceBLEProtocol.mapPlusNavigationLabelOrientationSettingID,
                                value: Int32(newValue)
                            )
                        }
                    }
                    .disabled(!labelsAvailable || !labelsEnabled.wrappedValue)
                    if !labelsAvailable || labelLanguagesNeedUpdate {
                        Button(labelLanguagesNeedUpdate
                               ? "Update Map Languages"
                               : "Download Active Map Again") {
                        offlineMapManager.regenerateActiveMap(
                            bleManager: bleManager
                        )
                        }
                        .disabled(offlineMapManager.isBusy ||
                                  bleManager.mapTransferActiveMapId.isEmpty)
                    }
                }
            }

            Section(header: Text("Line Thickness")) {
                settingSlider(title: String(localized: "Route Line Width"), value: routeLineWidth, range: 2...48, prefix: "", suffix: " px") { newValue in
                    sendSetting(mapID: 3, mapPlusNavigationID: DeviceBLEProtocol.mapPlusNavigationRouteLineWidthSettingID, value: Int32(newValue))
                }
                settingSlider(title: String(localized: "Street Width"), value: streetLineWidth, range: 1...24, prefix: "", suffix: " px") { newValue in
                    sendSetting(mapID: 9, mapPlusNavigationID: DeviceBLEProtocol.mapPlusNavigationStreetLineWidthSettingID, value: Int32(newValue))
                }
                settingSlider(title: String(localized: "Position Marker Size"), value: positionMarkerScale, range: 1...5, prefix: "", suffix: "x") { newValue in
                    sendSetting(mapID: 10, mapPlusNavigationID: DeviceBLEProtocol.mapPlusNavigationPositionMarkerScaleSettingID, value: Int32(newValue))
                }
            }

            // Firmware renders zoom 1-5; a stored 0 is drawn at 1.
            Section(header: Text("Zoom Level"), footer: Text("1 = Closest, 5 = Farthest")) {
                Picker("Zoom", selection: zoomLevel) {
                    ForEach(1...5, id: \.self) { level in
                        Text("\(level)").tag(level)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: zoomLevel.wrappedValue) { newValue in
                    sendSetting(mapID: 7, mapPlusNavigationID: DeviceBLEProtocol.mapPlusNavigationZoomLevelSettingID, value: Int32(newValue))
                }
            }

            FriendMarkerSizeSection(bleManager: bleManager)
            if screen == .mapPlusNavigation {
                NavigationBatterySavingSection(bleManager: bleManager)
            }
        }
        .disabled(!bleManager.supportsDeviceSettings ||
                  !bleManager.hasReceivedDeviceCapabilities ||
                  (screen == .mapPlusNavigation &&
                   !bleManager.supportsIndependentMapProfiles))
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func sendVisibilityMask() {
        bleManager.sendVisibilityMask(for: screen.deviceScreen)
    }

    private func sendSetting(mapID: UInt8, mapPlusNavigationID: UInt8, value: Int32) {
        bleManager.sendSetting(
            id: screen.settingID(map: mapID, mapPlusNavigation: mapPlusNavigationID),
            value: value
        )
    }

    private func settingSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        prefix: String,
        suffix: String,
        onChange: @escaping (Double) -> Void
    ) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text("\(prefix)\(Int(value.wrappedValue))\(suffix)")
                    .foregroundColor(.secondary)
            }
            Slider(value: value, in: range, step: 1)
                .onChange(of: value.wrappedValue, perform: onChange)
        }
    }
}

private struct TestNavigationSettingsSection: View {
    let currentLocation: CLLocation?
    let onStartNavigation: (String) -> Void

    @StateObject private var destinationCompleter = AddressSearchCompleter()
    @State private var destination = ""
    @State private var isApplyingSuggestion = false
    @FocusState private var isDestinationFocused: Bool

    var body: some View {
        Section {
            TextField("Destination", text: $destination)
                .textContentType(.fullStreetAddress)
                .submitLabel(.go)
                .focused($isDestinationFocused)
                .onChange(of: destination) { newValue in
                    if isApplyingSuggestion {
                        isApplyingSuggestion = false
                        return
                    }
                    destinationCompleter.search(query: newValue)
                }
                .onSubmit(startNavigation)

            if isDestinationFocused && !normalizedDestination.isEmpty {
                ForEach(Array(destinationCompleter.suggestions.prefix(5)), id: \.self) { suggestion in
                    Button {
                        isApplyingSuggestion = true
                        destination = formattedAddress(for: suggestion)
                        isDestinationFocused = false
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(suggestion.title)
                                .foregroundColor(.primary)
                            if !suggestion.subtitle.isEmpty {
                                Text(suggestion.subtitle)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            Button(action: startNavigation) {
                Label("Start Test Navigation", systemImage: "testtube.2")
            }
            .disabled(!canStartNavigation)
        } header: {
            Text("Test Navigation")
        } footer: {
            Text(footerText)
        }
        .onAppear(perform: updateSearchRegion)
        .onChange(of: currentLocation) { _ in
            updateSearchRegion()
        }
    }

    private var normalizedDestination: String {
        destination.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canStartNavigation: Bool {
        currentLocation != nil && !normalizedDestination.isEmpty
    }

    private var footerText: String {
        if currentLocation == nil {
            return String(localized: "Waiting for your current location. Test navigation starts from your live position.")
        }
        return String(localized: "Starts a simulated Bike route from your current location to this destination.")
    }

    private func startNavigation() {
        guard canStartNavigation else { return }
        isDestinationFocused = false
        onStartNavigation(normalizedDestination)
    }

    private func formattedAddress(for suggestion: MKLocalSearchCompletion) -> String {
        suggestion.subtitle.isEmpty ? suggestion.title : "\(suggestion.title), \(suggestion.subtitle)"
    }

    private func updateSearchRegion() {
        guard let currentLocation else { return }
        destinationCompleter.updateRegion(
            MKCoordinateRegion(
                center: currentLocation.coordinate,
                latitudinalMeters: 50000,
                longitudinalMeters: 50000
            )
        )
    }
}

@MainActor
private struct DiagnosticsTransferNetworkSettingsSection: View {
    @State private var ssid = ""
    @State private var password = ""
    @State private var loaded = false
    @State private var statusMessage: String?
    private let credentialStore = RemoteDebugLANCredentialStore()

    var body: some View {
        Section {
            TextField("Wi-Fi name (SSID)", text: $ssid)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField("Wi-Fi password", text: $password)
                .textContentType(.password)
            if let validationMessage {
                Text(validationMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Button(action: save) {
                Label("Save Trusted Wi-Fi", systemImage: "key.fill")
            }
            .disabled(credentials == nil)
            Button(role: .destructive, action: forget) {
                Label("Forget Trusted Wi-Fi", systemImage: "trash")
            }
            .disabled(ssid.isEmpty && password.isEmpty)
            if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Diagnostics Transfer Network")
        } footer: {
            Text("Authenticated device-log transfers try this trusted 2.4 GHz Wi-Fi first. Credentials stay in this iPhone's device-only Keychain and are sent to Bicino over authenticated BLE for the current session only. A per-session WPA2 device hotspot remains the fallback.")
        }
        .onAppear(perform: loadIfNeeded)
    }

    private var credentials: RemoteDebugLANCredentials? {
        RemoteDebugLANCredentials(ssid: ssid, password: password)
    }

    private var validationMessage: String? {
        if ssid.isEmpty {
            return password.isEmpty ? nil : String(localized: "Enter the Wi-Fi name.")
        }
        guard credentials == nil else { return nil }
        return String(localized: "SSID must be at most 32 bytes; password must be empty for an open network or 8-63 bytes.")
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let saved = credentialStore.load() else { return }
        ssid = saved.ssid
        password = saved.password
    }

    private func save() {
        guard let credentials else {
            statusMessage = validationMessage ?? String(localized: "Enter valid Wi-Fi credentials.")
            return
        }
        statusMessage = credentialStore.save(credentials)
            ? String(localized: "Trusted Wi-Fi saved.")
            : String(localized: "Trusted Wi-Fi could not be saved to Keychain.")
    }

    private func forget() {
        guard credentialStore.remove() else {
            statusMessage = String(localized: "Trusted Wi-Fi could not be removed from Keychain.")
            return
        }
        ssid = ""
        password = ""
        statusMessage = String(localized: "Trusted Wi-Fi forgotten.")
    }
}

#if DEBUG
private struct RemoteDeviceDebugWebView: UIViewRepresentable {
    let session: DeviceTransferSession

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        context.coordinator.load(in: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeAllUserScripts()
        webView.loadHTMLString("", baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let session: DeviceTransferSession
        private let pageURL: URL

        init(session: DeviceTransferSession) {
            self.session = session
            self.pageURL = RemoteDeviceDebugSessionPolicy.pageURL(
                for: session
            )!
        }

        func load(in webView: WKWebView) {
            var request = URLRequest(url: pageURL)
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.timeoutInterval = 15
            webView.load(request)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            guard navigationAction.targetFrame?.isMainFrame == true,
                  matchesPage(url) else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @MainActor (
                URLSession.AuthChallengeDisposition,
                URLCredential?
            ) -> Void
        ) {
            let result = DeviceTransferSecurityPolicy.evaluate(
                challenge: challenge,
                expectedHost: pageURL.host ?? "",
                certificateSHA256: session.tlsCertificateSHA256
            )
            completionHandler(result.0, result.1)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard matchesPage(webView.url),
                  let token = session.sessionToken,
                  DeviceTransferSecurityPolicy
                    .normalizedTransferToken(token) != nil,
                  let data = try? JSONEncoder().encode(token),
                  let literal = String(data: data, encoding: .utf8) else {
                webView.stopLoading()
                return
            }
            webView.evaluateJavaScript(
                "window.openBikeComputerAuthorize(\(literal))"
            )
        }

        private func matchesPage(_ url: URL?) -> Bool {
            guard let url else { return false }
            return url.scheme?.caseInsensitiveCompare(
                    pageURL.scheme ?? ""
                  ) == .orderedSame &&
                url.host?.caseInsensitiveCompare(
                    pageURL.host ?? ""
                  ) == .orderedSame &&
                url.port == pageURL.port &&
                url.path == pageURL.path &&
                url.query == nil &&
                url.fragment == nil
        }
    }
}

private struct RemoteDeviceDebugConsoleView: View {
    @EnvironmentObject private var bleManager: BLEManager
    @Environment(\.dismiss) private var dismiss
    let session: DeviceTransferSession

    var body: some View {
        RemoteDeviceDebugWebView(session: session)
            .navigationTitle("Device Debug Console")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear(perform: dismissIfAuthorizationChanged)
            .onChange(of: sessionIsAuthorized) { authorized in
                if !authorized { dismiss() }
            }
    }

    private var sessionIsAuthorized: Bool {
        RemoteDeviceDebugSessionPolicy.hasSameAuthorizationIdentity(
            RemoteDeviceDebugSessionPolicy.activeSession(
                bleManager: bleManager
            ),
            as: session
        )
    }

    private func dismissIfAuthorizationChanged() {
        if !sessionIsAuthorized { dismiss() }
    }
}

@MainActor
private struct RemoteDeviceDebugSettingsSection: View {
    // Session ownership outlives SwiftUI section recreation/dismissal.
    @MainActor private static let sharedTransferManager = DeviceTransferManager()
    private var remoteDebugTransferManager: DeviceTransferManager { Self.sharedTransferManager }
    @EnvironmentObject private var bleManager: BLEManager
    @AppStorage("remoteDebug.preferLAN.v1") private var preferLAN = true
    @State private var isWorking = false
    @State private var statusMessage = "Idle"
    @State private var errorMessage: String?
    @State private var copiedHotspotPassphrase: String?
    @State private var revealsHotspotPassphrase = false
    @State private var lanSSID = ""
    @State private var lanPassword = ""
    @State private var loadedLANCredentials = false
    private let credentialStore = RemoteDebugLANCredentialStore()

    var body: some View {
        Section {
            SettingsValueRow(title: "Status", value: sessionStatus)
            SettingsValueRow(
                title: "Target",
                value: bleManager.firmwareTarget.isEmpty
                    ? (bleManager.hardwareLabel.isEmpty ? "Unknown" : bleManager.hardwareLabel)
                    : bleManager.firmwareTarget
            )
            if let session = activeSession {
                SettingsValueRow(
                    title: "Connection",
                    value: connectionLabel(for: session)
                )
                if let reason = session.hotspotFallbackReason {
                    SettingsValueRow(
                        title: "Fallback Reason",
                        value: fallbackReasonLabel(reason)
                    )
                }
                SettingsValueRow(
                    title: "SSID",
                    value: session.networkSSID ??
                        session.accessPointSSID ?? "Not provided"
                )
                if let passphrase = session.accessPointPassphrase,
                   !passphrase.isEmpty {
                    SettingsValueRow(
                        title: "Hotspot Security",
                        value: "WPA2 (per session)"
                    )
                    Button {
                        revealsHotspotPassphrase.toggle()
                    } label: {
                        Label(
                            revealsHotspotPassphrase
                                ? "Hide Hotspot Password"
                                : "Show Hotspot Password",
                            systemImage: revealsHotspotPassphrase
                                ? "eye.slash"
                                : "eye"
                        )
                    }
                    .disabled(isWorking)
                    if revealsHotspotPassphrase {
                        Text(passphrase)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                            .accessibilityLabel("Hotspot password")
                    }
                    Button(action: copyHotspotPassphrase) {
                        Label("Copy Hotspot Password", systemImage: "key")
                    }
                    .disabled(isWorking)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Base URL")
                    Text(session.baseURL.absoluteString)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                NavigationLink {
                    RemoteDeviceDebugConsoleView(session: session)
                } label: {
                    Label(
                        "Open Secure Debug Console",
                        systemImage: "lock.rectangle"
                    )
                }
                .disabled(isWorking)

                Button(action: copySessionDetails) {
                    Label("Copy Session Details", systemImage: "doc.on.doc")
                }
                .disabled(isWorking)

                Button(role: .destructive, action: endSession) {
                    Label("End Debug Session", systemImage: "stop.circle")
                }
                .disabled(isWorking)
            } else if debugModeIsActive {
                Text("The device still reports an active debug session, but its browser connection details are unavailable.")
                    .font(.caption)
                    .foregroundStyle(.orange)

                Button(role: .destructive, action: endSession) {
                    Label("End Debug Session", systemImage: "stop.circle")
                }
                .disabled(isWorking)
            } else {
                Toggle("Prefer Local Wi-Fi", isOn: $preferLAN)
                if preferLAN {
                    TextField("Wi-Fi name (SSID)", text: $lanSSID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Wi-Fi password", text: $lanPassword)
                        .textContentType(.password)
                    if let lanValidationMessage {
                        Text(lanValidationMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if !lanSSID.isEmpty || !lanPassword.isEmpty {
                        Button(role: .destructive, action: forgetLANCredentials) {
                            Label("Forget Local Wi-Fi", systemImage: "trash")
                        }
                        .disabled(isWorking)
                    }
                }

                Button(action: startSession) {
                    if isWorking {
                        HStack {
                            ProgressView()
                            Text("Starting Remote Debugging…")
                        }
                    } else {
                        Label("Start Remote Debugging", systemImage: "rectangle.connected.to.line.below")
                    }
                }
                .disabled(!canStart || isWorking)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Remote Device Debugging")
        } footer: {
            Text(footerText)
        }
        .onAppear(perform: loadLANCredentialsIfNeeded)
        .onChange(of: bleManager.deviceTransferMode) { mode in
            if mode != DeviceTransferSession.Mode.debug.rawValue {
                clearCopiedHotspotPassphraseIfOwned()
                revealsHotspotPassphrase = false
                if !isWorking {
                    statusMessage = "Idle"
                    errorMessage = nil
                }
            }
        }
    }

    private var activeSession: DeviceTransferSession? {
        RemoteDeviceDebugSessionPolicy.activeSession(bleManager: bleManager)
    }

    private var debugModeIsActive: Bool {
        bleManager.deviceTransferMode == DeviceTransferSession.Mode.debug.rawValue
    }

    private var canStart: Bool {
        bleManager.isNavigationReady &&
            bleManager.hasReceivedDeviceCapabilities &&
            bleManager.supportsRemoteDeviceDebug &&
            bleManager.deviceTransferMode.isEmpty &&
            lanInputIsValid
    }

    private var sessionStatus: String {
        if activeSession != nil { return "Ready for secure console" }
        if debugModeIsActive { return "Debug connection unavailable" }
        if !bleManager.isNavigationReady { return "Device not ready" }
        if !bleManager.hasReceivedDeviceCapabilities { return "Checking firmware" }
        if !bleManager.supportsRemoteDeviceDebug { return "Unsupported firmware" }
        if !bleManager.deviceTransferMode.isEmpty {
            return "Busy: \(bleManager.deviceTransferMode)"
        }
        return statusMessage
    }

    private var footerText: String {
        if let activeSession {
            if activeSession.networkTransport == "lan" {
                return "Open the debug console in this app. Its authorization token stays in app memory and is never placed in a URL or on the clipboard."
            }
            return "The app joined the device's WPA2 hotspot. Open the secure console here; its authorization token is never shown, logged, or copied."
        }
        return "Local Wi-Fi is tried first with credentials stored in this iPhone's Keychain and sent over authenticated BLE for this session only. The device hotspot is used if the device cannot join; turn off Prefer Local Wi-Fi to choose it directly."
    }

    private var lanInputIsValid: Bool {
        guard preferLAN else { return true }
        if lanSSID.isEmpty { return lanPassword.isEmpty }
        return RemoteDebugLANCredentials(
            ssid: lanSSID,
            password: lanPassword
        ) != nil
    }

    private var lanValidationMessage: String? {
        guard preferLAN else { return nil }
        if lanSSID.isEmpty {
            return lanPassword.isEmpty
                ? "Enter a network to try LAN first, or start with the device hotspot."
                : "Enter the Wi-Fi name."
        }
        guard !lanInputIsValid else { return nil }
        return "SSID must be at most 32 bytes; password must be empty for an open network or 8-63 bytes."
    }

    private func startSession() {
        revealsHotspotPassphrase = false
        isWorking = true
        errorMessage = nil
        statusMessage = "Requesting session"
        Task {
            defer { isWorking = false }
            do {
                let credentials: RemoteDebugLANCredentials?
                if preferLAN, !lanSSID.isEmpty {
                    guard let validated = RemoteDebugLANCredentials(
                        ssid: lanSSID,
                        password: lanPassword
                    ) else {
                        throw RemoteDeviceDebugError.rejected(
                            code: "invalid_lan_credentials",
                            message: lanValidationMessage ?? "Invalid local Wi-Fi credentials."
                        )
                    }
                    guard credentialStore.save(validated) else {
                        throw RemoteDeviceDebugError.rejected(
                            code: "lan_credentials_not_saved",
                            message: "The local Wi-Fi credentials could not be saved to Keychain."
                        )
                    }
                    credentials = validated
                } else {
                    if preferLAN {
                        _ = credentialStore.remove()
                    }
                    credentials = nil
                }
                _ = try await remoteDebugTransferManager.enterRemoteDebug(
                    bleManager: bleManager,
                    lanCredentials: credentials,
                    status: { statusMessage = $0 }
                )
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
                statusMessage = "Failed"
            }
        }
    }

    private func copyHotspotPassphrase() {
        guard let passphrase = activeSession?.accessPointPassphrase,
              !passphrase.isEmpty else { return }
        UIPasteboard.general.string = passphrase
        copiedHotspotPassphrase = passphrase
        statusMessage = "Hotspot password copied"
    }

    private func connectionLabel(for session: DeviceTransferSession) -> String {
        switch session.networkTransport {
        case "lan":
            return "Local Wi-Fi"
        case "hotspot":
            return session.hotspotFallback
                ? "Device hotspot (fallback)"
                : "Device hotspot"
        case "connecting", "starting":
            return "Connecting"
        default:
            return "Unknown"
        }
    }

    private func fallbackReasonLabel(_ reason: String) -> String {
        switch reason {
        case "ssid_unavailable": return "Wi-Fi network not found"
        case "authentication_failed": return "Wi-Fi authentication failed"
        case "association_timeout": return "Wi-Fi connection timed out"
        case "endpoint_unreachable": return "LAN debug endpoint unreachable"
        default: return reason
        }
    }

    private func loadLANCredentialsIfNeeded() {
        guard !loadedLANCredentials else { return }
        loadedLANCredentials = true
        guard let credentials = credentialStore.load() else { return }
        lanSSID = credentials.ssid
        lanPassword = credentials.password
    }

    private func forgetLANCredentials() {
        _ = credentialStore.remove()
        lanSSID = ""
        lanPassword = ""
        statusMessage = "Local Wi-Fi forgotten"
    }

    private func copySessionDetails() {
        guard let session = activeSession else { return }
        UIPasteboard.general.string = RemoteDeviceDebugSessionPolicy.sessionDetails(
            for: session,
            target: bleManager.firmwareTarget,
            deviceName: bleManager.peripheralName
        )
        statusMessage = "Secret-free details copied"
    }

    private func endSession() {
        isWorking = true
        errorMessage = nil
        statusMessage = "Ending session"
        Task {
            defer { isWorking = false }
            do {
                try await remoteDebugTransferManager.exitRemoteDebug(
                    bleManager: bleManager
                )
                clearCopiedHotspotPassphraseIfOwned()
                revealsHotspotPassphrase = false
                statusMessage = "Session ended"
            } catch {
                errorMessage = error.localizedDescription
                statusMessage = "End failed"
            }
        }
    }

    private func clearCopiedHotspotPassphraseIfOwned() {
        guard let copiedHotspotPassphrase else { return }
        if UIPasteboard.general.string == copiedHotspotPassphrase {
            UIPasteboard.general.string = ""
        }
        self.copiedHotspotPassphrase = nil
    }
}

@MainActor
private struct RendererBenchmarkReplaySettingsSection: View {
    @EnvironmentObject private var bleManager: BLEManager
    @StateObject private var replay = RendererBenchmarkReplayCoordinator()
    @StateObject private var secureSweep = SecureRendererBenchmarkController()
    let isNavigationActive: Bool

    var body: some View {
        Section {
            SettingsValueRow(
                title: "Replay",
                value: replay.progressDescription
            )
            SettingsValueRow(
                title: "Diagnostics",
                value: bleManager.rendererDiagnosticsStatus
            )
            SettingsValueRow(
                title: "Secure Sweep",
                value: secureSweep.progressDescription
            )
            if !replay.fixtureID.isEmpty {
                SettingsValueRow(title: "Fixture", value: replay.fixtureID)
            }

            if !bleManager.supportsRemoteDeviceDebug {
                Picker(
                    "Ordinary Profile",
                    selection: $replay.selectedOrdinaryProfile
                ) {
                    ForEach(RendererBenchmarkProfile.allCases) { profile in
                        Text(profile.title).tag(profile)
                    }
                }
                .disabled(replay.isRunning || secureSweep.isRunning)
            }

            if bleManager.supportsRemoteDeviceDebug {
                Button {
                    if secureSweep.isRunning {
                        secureSweep.stop()
                    } else {
                        secureSweep.start(
                            bleManager: bleManager,
                            replay: replay,
                            isNavigationActive: isNavigationActive
                        )
                    }
                } label: {
                    Label(
                        secureSweep.isRunning ?
                            "Stop Secure Full Sweep" : "Run Secure Full Sweep",
                        systemImage: secureSweep.isRunning ?
                            "stop.fill" : "lock.shield.fill"
                    )
                }
                .disabled(!secureSweep.isRunning && secureSweepBlocker != nil)

                if !secureSweep.isRunning, let secureSweepBlocker {
                    Text(secureSweepBlocker.message)
                        .font(.caption)
                        .foregroundStyle(.orange)

                    Button(action: refreshSecureSweepReadiness) {
                        Label(
                            "Refresh Sweep Readiness",
                            systemImage: "arrow.clockwise"
                        )
                    }
                    .disabled(
                        !bleManager.isNavigationReady || replay.isRunning
                    )
                }

            }

            if secureSweep.canRetryEvidenceExport {
                Button("Retry Evidence Export", action: secureSweep.retryEvidenceExport)
                    .disabled(secureSweep.isRunning)
            }
            // Keep the result available even if disconnect resets capabilities.
            if let exportURL = secureSweep.exportURL {
                ShareLink(item: exportURL) {
                    Label(
                        "Share Benchmark Evidence ZIP",
                        systemImage: "square.and.arrow.up"
                    )
                }
            }

            Button {
                if replay.isRunning {
                    replay.stop()
                } else {
                    replay.start(
                        bleManager: bleManager,
                        isNavigationActive: isNavigationActive
                    )
                }
            } label: {
                Label(
                    replay.isRunning ? "Stop Pinned Replay" :
                        "Start Pinned 1 Hz Replay",
                    systemImage: replay.isRunning ? "stop.fill" :
                        "location.fill.viewfinder"
                )
            }
            .disabled(
                secureSweep.isRunning ||
                    (!replay.isRunning && !canStartReplay)
            )

            Button {
                _ = bleManager.requestRendererDiagnosticsSnapshot()
            } label: {
                Label("Request Diagnostics Snapshot", systemImage: "waveform.path.ecg")
            }
            .disabled(!canRequestSnapshot || secureSweep.isRunning)

            if let snapshot = bleManager.rendererDiagnosticsSnapshotJSON {
                Button {
                    UIPasteboard.general.string = snapshot
                } label: {
                    Label("Copy Latest Snapshot JSON", systemImage: "doc.on.doc")
                }
            }

            if replay.ordinarySnapshotCount > 0 {
                Button {
                    if let capture = replay.ordinaryCaptureJSON() {
                        UIPasteboard.general.string = capture
                    }
                } label: {
                    Label(
                        "Copy Ordinary Capture (\(replay.ordinarySnapshotCount))",
                        systemImage: "doc.on.clipboard"
                    )
                }
            }

            if let errorMessage = replay.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if let errorMessage = secureSweep.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Renderer Benchmark Replay")
        } footer: {
            Text(
                "The secure full sweep keeps the HTTPS token and TLS pin in app memory, runs the balanced flat/current/medium/high comparison plus a five-minute soak, and exports only non-secret metrics, screenshots, and reports. The manual replay and snapshot tools remain available for ordinary diagnostics firmware."
            )
        }
        .onChange(of: bleManager.isNavigationReady) { ready in
            if !ready {
                secureSweep.stop(reason: .transport)
                if !secureSweep.isRunning { replay.stop(clearRoute: false) }
            }
        }
        .onChange(of: bleManager.supportsRendererDiagnostics) { supported in
            if !supported {
                secureSweep.stop(reason: .transport)
                if !secureSweep.isRunning { replay.stop(clearRoute: false) }
            }
        }
        .onChange(of: isNavigationActive) { active in
            if active {
                secureSweep.stop(clearRoute: false, reason: .lifecycle)
                if !secureSweep.isRunning { replay.stop(clearRoute: false) }
            }
        }
        .onChange(of: bleManager.deviceTransferSessionToken) { _ in
            if activeSession == nil { secureSweep.stop(reason: .transport) }
        }
        .onChange(of: bleManager.deviceTransferMode) { mode in
            if mode == DeviceTransferSession.Mode.debug.rawValue {
                refreshSecureSweepReadiness()
            }
        }
        .onChange(of: bleManager.activeDeviceMap) { _ in
            if secureSweep.isRunning { secureSweep.stop(reason: .lifecycle) }
        }
        .onAppear(perform: refreshSecureSweepReadiness)
        .onDisappear {
            secureSweep.stop(reason: .lifecycle)
            if !secureSweep.isRunning { replay.stop() }
        }
    }

    private var canRequestSnapshot: Bool {
        bleManager.isConnected && bleManager.isNavigationReady &&
            bleManager.supportsRendererDiagnostics
    }

    private var canStartReplay: Bool {
        canRequestSnapshot && bleManager.supportsRendererBenchmarkSample &&
            !isNavigationActive && !bleManager.supportsRemoteDeviceDebug
    }

    private var activeSession: DeviceTransferSession? {
        RemoteDeviceDebugSessionPolicy.activeSession(bleManager: bleManager)
    }

    private var secureSweepBlocker: SecureRendererBenchmarkReadinessBlocker? {
        SecureRendererBenchmarkReadiness.blocker(
            for: SecureRendererBenchmarkReadinessInputs(
                isConnected: bleManager.isConnected,
                isNavigationReady: bleManager.isNavigationReady,
                supportsRendererDiagnostics:
                    bleManager.supportsRendererDiagnostics,
                supportsRendererBenchmarkSample:
                    bleManager.supportsRendererBenchmarkSample,
                isNavigationActive: isNavigationActive,
                hasSecureSession: activeSession != nil,
                hasActiveMap: bleManager.activeDeviceMap != nil,
                hasManifestReceipt:
                    bleManager.activeDeviceMap?.manifestReceipt != nil,
                hasMapBounds: bleManager.activeDeviceMap?.bounds != nil,
                storageBackend: bleManager.deviceStorageBackend,
                storagePowerCycleRequired:
                    bleManager.deviceStoragePowerCycleRequired,
                manualReplayIsRunning: replay.isRunning
            )
        )
    }

    private func refreshSecureSweepReadiness() {
        guard bleManager.isNavigationReady else { return }
        _ = bleManager.requestDeviceTransferStatus()
        _ = bleManager.requestMapTransferStatus()
    }
}
#endif

private struct DeveloperSettingsView: View {
    @EnvironmentObject private var bleManager: BLEManager
    @ObservedObject var offlineMapManager: OfflineMapManager
    @ObservedObject var firmwareUpdateManager: FirmwareUpdateManager
    @ObservedObject var watchAvailability: WorkoutWatchAvailabilityMonitor
    @ObservedObject var cyclingSensorStore: CyclingSensorStore
    @ObservedObject var cyclingSensorDetectionCoordinator:
        CyclingSensorDetectionCoordinator
    @ObservedObject var rideDiagnosticsRecorder: RideDiagnosticsRecorder
    let currentLocation: CLLocation?
    let isNavigationActive: Bool
    let onStartTestNavigation: (String) -> Void

    var body: some View {
        Form {
            if OfflineMapDownloadingSectionPresentation.isVisible(
                isBusy: offlineMapManager.isBusy ||
                    offlineMapManager.isDeviceTransferBusy ||
                    offlineMapManager.hasActiveBackgroundUpload,
                hasPendingJob: offlineMapManager.hasPendingMapJob,
                hasPendingActivation: offlineMapManager.hasPendingDeviceActivation ||
                    offlineMapManager.isDeviceTransferBusy ||
                    offlineMapManager.hasActiveBackgroundUpload,
                isServerRecoveryCheckPending:
                    offlineMapManager.isCheckingForServerMaps,
                hasCurrentJob: offlineMapManager.currentJob != nil,
                hasDownloadedPack: offlineMapManager.downloadedPackURL != nil,
                errorMessage: offlineMapManager.errorMessage
            ) {
                DownloadingMapsSettingsSection(manager: offlineMapManager)
            }

            Section(header: Text("Map Server")) {
                SettingsValueRow(title: String(localized: "Service"), value: offlineMapManager.serverURLString)
                Button(action: useProductionMapServer) {
                    Label("Use Production Server", systemImage: "checkmark.seal")
                }
#if DEBUG
                Button(action: useDevelopmentMapServer) {
                    Label("Use Development Server", systemImage: "hammer")
                }
#endif
            }

            Section {
                NavigationLink {
                    RideDiagnosticsSettingsView(
                        recorder: rideDiagnosticsRecorder
                    )
                } label: {
                    Label("Diagnostics", systemImage: "stethoscope")
                }
            }

            PositionSourceStatusSection()

#if DEBUG
            RemoteDeviceDebugSettingsSection()
            RendererBenchmarkReplaySettingsSection(
                isNavigationActive: isNavigationActive
            )
#endif
            TestNavigationSettingsSection(
                currentLocation: currentLocation,
                onStartNavigation: onStartTestNavigation
            )

            connectionSummary
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 12, leading: 20, bottom: 8, trailing: 20))

            Section {
                NavigationLink {
                    MapLibrarySettingsView(manager: offlineMapManager)
                } label: {
                    Label("Map Library", systemImage: "map.circle")
                }
                NavigationLink {
                    DevelopmentMapsSettingsView(manager: offlineMapManager)
                } label: {
                    Label("Development Maps", systemImage: "hammer")
                }
            } footer: {
                Text(
                    "Manage the private Cloudflare map library, shared links, and Bicino app linking."
                )
            }

            Section {
                Stepper(
                    value: Binding(
                        get: { watchAvailability.maximumHeartRateBPM },
                        set: watchAvailability.setMaximumHeartRateBPM
                    ),
                    in: WorkoutHeartRateZoneProfile
                        .supportedMaximumHeartRateBPM
                ) {
                    HStack {
                        Text("Maximum Heart Rate")
                        Spacer()
                        Text("\(watchAvailability.maximumHeartRateBPM) BPM")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .accessibilityLabel("Maximum heart rate")
                .accessibilityValue(
                    "\(watchAvailability.maximumHeartRateBPM) beats per minute"
                )
            } header: {
                Text("Workout Heart Zones")
            } footer: {
                Text(
                    "The app calculates five fallback heart-rate zones from this value and syncs it to Watch. The default is 190 BPM. Apple Health zones, when available, use their own thresholds; this setting does not change them. Compatible Bicino firmware uses Apple Health zones when available, and these labelled fallback zones on older Watch systems. Older Bicino firmware retains its five-zone display."
                )
            }

            OfflineMapDeviceTransferSettingsSection(manager: offlineMapManager)
            FirmwareUpdateSettingsSection(manager: firmwareUpdateManager)
            DiagnosticsTransferNetworkSettingsSection()

            Section {
                HStack {
                    Text("Central")
                    Spacer()
                    Text(bleManager.centralStateDescription)
                        .foregroundColor(.secondary)
                }
                HStack {
                    Text("Navigation")
                    Spacer()
                    Text(bleManager.isNavigationReady ? "Ready" : "Not Ready")
                        .foregroundColor(bleManager.isNavigationReady ? .green : .secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Trusted Device")
                    Text(bleManager.trustedPeripheralDescription)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }

                Button(action: {
                    bleManager.reconnect()
                }) {
                    Label("Reconnect", systemImage: "antenna.radiowaves.left.and.right")
                }

                NavigationLink {
                    BikeComputersSettingsView(
                        sensorStore: cyclingSensorStore,
                        sensorDetectionCoordinator:
                            cyclingSensorDetectionCoordinator
                    )
                } label: {
                    Label("Bicino & Bike Sensors", systemImage: "bicycle")
                }

                Button(action: {
                    UIPasteboard.general.string = bleManager.debugLogText
                }) {
                    Label("Copy Debug Log", systemImage: "doc.on.doc")
                }

                Button(action: {
                    bleManager.sendSetting(id: 5, value: 1)
                }) {
                    Label("Reboot Device", systemImage: "arrow.clockwise")
                }
                .disabled(!bleManager.isConnected || !bleManager.supportsDeviceSettings)

                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(bleManager.debugEvents.enumerated()), id: \.offset) { _, event in
                        Text(event)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }

            Section(header: Text("App")) {
                SettingsValueRow(
                    title: String(localized: "App Version"),
                    value: appVersionText
                )
            }

            NavigationOverlaysSettingsSection()
        }
        .navigationTitle("Developer Settings")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var connectionSummary: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Bicino")
                .font(.body)

            Spacer()

            Text(connectionStatusText)
                .font(.subheadline)
                .foregroundColor(bleManager.isConnected ? .green : .red)
        }
    }

    private func useProductionMapServer() {
        offlineMapManager.serverURLString =
            OfflineMapServiceConfig.productionServerURLString
    }

#if DEBUG
    private func useDevelopmentMapServer() {
        offlineMapManager.serverURLString =
            OfflineMapServiceConfig.developmentServerURLString
    }
#endif

    private var connectionStatusText: String {
        guard bleManager.isConnected else {
            return String(localized: "Disconnected")
        }

        if bleManager.signalStrength != 0 {
            return String(localized: "Connected \(bleManager.signalStrength) dBm")
        }

        return String(localized: "Connected")
    }

    private var appVersionText: String {
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String
        let build = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String

        switch (version, build) {
        case let (version?, build?):
            return "\(version) (\(build))"
        case let (version?, nil):
            return version
        case let (nil, build?):
            return build
        case (nil, nil):
            return String(localized: "Unknown")
        }
    }
}

/// Live position-source report of the connected device (`DSTS.positionSource`):
/// which input feeds its position now and the onboard receiver's state. The
/// section polls the status while it is visible and shows no coordinate.
private struct PositionSourceStatusSection: View {
    @EnvironmentObject private var bleManager: BLEManager
    @State private var now = Date()

    private var reportAgeLabel: String {
        guard let receivedAt = bleManager.devicePositionSourceStatusReceivedAt else {
            return String(localized: "never")
        }
        // A report that arrived after the last tick is fresh, not negative.
        let seconds = max(0, Int(now.timeIntervalSince(receivedAt).rounded(.down)))
        if seconds < 3 { return String(localized: "just now") }
        return seconds < 10 ? String(localized: "\(seconds) s ago") : String(localized: "\(seconds) s ago, stale")
    }

    var body: some View {
        Section(
            header: Text("Position Source"),
            footer: Text("Live from the device's status, refreshed every two seconds while this screen is open. Coordinates are not shown.")
        ) {
            if let status = bleManager.devicePositionSourceStatus {
                SettingsValueRow(title: String(localized: "Report"), value: reportAgeLabel)
                SettingsValueRow(title: String(localized: "Device uptime"), value: status.uptimeLabel)
                SettingsValueRow(title: String(localized: "Active source"), value: status.activeLabel)
                SettingsValueRow(title: String(localized: "Receiver"), value: status.receiverLabel)
                if status.gnssFitted {
                    SettingsValueRow(title: String(localized: "Transport"), value: status.transport ?? String(localized: "unknown"))
                    SettingsValueRow(title: String(localized: "Answering"), value: status.present == true ? String(localized: "yes") : String(localized: "no"))
                    SettingsValueRow(title: String(localized: "Sentences"), value: status.sentencesLabel)
                    SettingsValueRow(title: String(localized: "Fix"), value: status.fixLabel)
                    SettingsValueRow(
                        title: String(localized: "Satellites used"),
                        value: status.satellites.map(String.init) ?? String(localized: "unknown")
                    )
                    SettingsValueRow(
                        title: String(localized: "Fixes delivered"),
                        value: status.fixes.map(String.init) ?? String(localized: "unknown")
                    )
                    SettingsValueRow(title: String(localized: "Last fix"), value: status.lastFixLabel)
                    SettingsValueRow(
                        title: String(localized: "Reset pulses"),
                        value: status.resetPulses.map(String.init) ?? "0"
                    )
                }
            } else {
                SettingsValueRow(
                    title: String(localized: "Status"),
                    value: String(localized: "not reported (no device, or older firmware)")
                )
            }
        }
        .task {
            // One polling loop per appearance of the section. A timer
            // publisher held by the view value would be rebuilt, and its
            // countdown restarted, whenever the parent re-renders, which
            // Developer Settings does with every location update.
            while !Task.isCancelled {
                now = Date()
                _ = bleManager.requestDeviceTransferStatus()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }
}

private struct SettingsValueRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer()
            Text(value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}

private struct StatusValueRow: View {
    let status: String
    let isBusy: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("Status")
            Spacer()
            if isBusy {
                ProgressView()
                    .controlSize(.small)
            }
            Text(status)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}

#Preview {
    SettingsView(
        currentLocation: nil,
        offlineMapManager: OfflineMapManager(),
        firmwareUpdateManager: FirmwareUpdateManager(),
        routeLibrary: PhoneRouteLibrary(
            connectivity: PhoneWatchConnectivityCoordinator(session: nil)
        ),
        watchAvailability: WorkoutWatchAvailabilityMonitor(),
        onStartTestNavigation: { _ in }
    )
        .environmentObject(BLEManager())
}
