import SwiftUI

struct ConfigurableDeviceScreensSettingsSection: View {
    @ObservedObject var controller: DeviceScreenConfigurationController
    @Binding var layout: SettingsCollectionLayout
    let deviceID: String?
    let onAddScreen: () -> Void
    @State private var saveWasInProgress = false
    @State private var showSavedConfirmation = false
    @State private var savedConfirmationTask: Task<Void, Never>?
    @State private var gridPositions = DeviceScreenGridPositions()
    @GestureState private var gridDropTarget: UInt32?

    var body: some View {
        Section {
            if let document = controller.draft {
                if layout == .grid {
                    SettingsCollectionGrid(document.instances) { instance in
                        SettingsCollectionTile {
                            screenEditorLink(for: instance) {
                                VStack(alignment: .leading, spacing: 8) {
                                    SettingsDeviceScreenArtwork(type: instance.type)
                                    screenLabel(for: instance, in: document)
                                }
                            }
                            .buttonStyle(.plain)
                            HStack {
                                screenToggle(for: instance)
                                Spacer(minLength: 0)
                                if let deviceID, document.instances.count > 1 {
                                    dragHandle(for: instance, deviceID: deviceID)
                                }
                            }
                        }
                        .accessibilityIdentifier("device-screen-row-\(instance.id)")
                        .overlay {
                            if gridDropTarget == instance.id {
                                RoundedRectangle(cornerRadius: 14)
                                    .strokeBorder(Color.accentColor, lineWidth: 2)
                                    .allowsHitTesting(false)
                            }
                        }
                        .onGeometryChange(for: CGRect.self) { proxy in
                            proxy.frame(in: .global)
                        } action: { frame in
                            gridPositions.frames[instance.id] = frame
                        }
                        .onDisappear {
                            gridPositions.frames.removeValue(forKey: instance.id)
                        }
                    }
                } else {
                    ForEach(document.instances) { instance in
                        HStack {
                            screenEditorLink(for: instance) {
                                screenLabel(for: instance, in: document)
                            }
                            screenToggle(for: instance)
                            if document.instances.count > 1 {
                                Image(systemName: "line.3.horizontal")
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 32, minHeight: 44)
                                    .accessibilityHidden(true)
                            }
                        }
                        .accessibilityIdentifier("device-screen-row-\(instance.id)")
                    }
                    .onMove(perform: controller.move)
                }
            }

            Button {
                onAddScreen()
            } label: {
                Label("Add Screen", systemImage: "plus")
            }
            .disabled(controller.draft.map { !canAdd(to: $0) } ?? true)
            .accessibilityIdentifier("device-screen-add")

            statusContent
        } header: {
            HStack {
                Text("Bicino Screens")
                Spacer()
                SettingsCollectionLayoutPicker(layout: $layout)
            }
        } footer: {
            Text("Touch and hold a drag handle to reorder. Bicino starts on the first enabled screen.")
        }
        .onChange(of: controller.state) { state in
            updateSaveConfirmation(for: state)
        }
        .onDisappear {
            savedConfirmationTask?.cancel()
        }
    }

    private func dragHandle(for instance: DeviceScreenInstance, deviceID: String) -> some View {
        Image(systemName: "line.3.horizontal")
            .foregroundStyle(.secondary)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .accessibilityLabel("Reorder \(instance.name)")
            .accessibilityAdjustableAction { direction in
                guard let instances = controller.draft?.instances,
                      let index = instances.firstIndex(where: { $0.id == instance.id }) else { return }
                let target: Int
                switch direction {
                case .increment: target = index + 1
                case .decrement: target = index - 1
                @unknown default: return
                }
                guard instances.indices.contains(target) else { return }
                controller.move(instanceID: instance.id, toPositionOf: instances[target].id, deviceID: deviceID)
            }
            .highPriorityGesture(
                LongPressGesture(minimumDuration: 0.35)
                    .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
                    .updating($gridDropTarget) { value, target, _ in
                        if case let .second(true, drag?) = value {
                            target = gridPositions.screen(at: drag.location)
                        }
                    }
                    .onEnded { value in
                        guard case let .second(true, drag?) = value,
                              let target = gridPositions.screen(at: drag.location) else { return }
                        withAnimation {
                            controller.move(instanceID: instance.id, toPositionOf: target, deviceID: deviceID)
                        }
                    }
            )
    }

    private func screenEditorLink<Label: View>(
        for instance: DeviceScreenInstance,
        @ViewBuilder label: () -> Label
    ) -> some View {
        NavigationLink {
            DeviceScreenInstanceEditorView(controller: controller, instance: instance)
        } label: {
            label()
        }
    }

    private func screenLabel(
        for instance: DeviceScreenInstance,
        in document: DeviceScreenConfigurationDocument
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon(for: instance.type))
                .foregroundStyle(instance.enabled ? .primary : .secondary)
            VStack(alignment: .leading) {
                Text(instance.name)
                Text(instance.type.displayTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if document.defaultInstanceID == instance.id {
                Image(systemName: "star.fill")
                    .foregroundStyle(.yellow)
                    .accessibilityLabel("Startup screen")
            }
        }
    }

    private func screenToggle(for instance: DeviceScreenInstance) -> some View {
        Toggle("Show \(instance.name)", isOn: enabledBinding(for: instance))
            .labelsHidden()
            .disabled(instance.enabled && enabledInstanceCount == 1)
    }

    @ViewBuilder
    private var statusContent: some View {
        switch controller.state {
        case .loading:
            HStack {
                ProgressView()
                Text("Loading screen settings…")
            }
        case .saving:
            HStack {
                ProgressView()
                Text("Saving changes")
            }
        case .conflict:
            VStack(alignment: .leading, spacing: 8) {
                Label("The configuration changed on your Bicino.", systemImage: "arrow.triangle.2.circlepath")
                HStack {
                    Button("Use Device Version") {
                        controller.reloadDeviceSettings()
                    }
                    Button("Keep My Changes") {
                        controller.keepDraftAfterConflict()
                    }
                }
                .disabled(!controller.canResolveConflict)
            }
        case let .failed(message):
            VStack(alignment: .leading, spacing: 8) {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                Button("Retry") { controller.retry() }
            }
        case .ready:
            if controller.hasUnsavedChanges {
                if controller.canSave {
                    HStack {
                        ProgressView()
                        Text("Saving changes")
                    }
                } else {
                    Label("Finish editing to save changes.", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
            } else if showSavedConfirmation {
                Label("Saved to Bicino", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
        case .legacyUnsupported:
            Text("This firmware uses the original fixed screen settings.")
                .foregroundStyle(.secondary)
        }
    }

    private func updateSaveConfirmation(
        for state: DeviceScreenConfigurationSyncState
    ) {
        switch state {
        case .saving:
            savedConfirmationTask?.cancel()
            savedConfirmationTask = nil
            showSavedConfirmation = false
            saveWasInProgress = true
        case .ready:
            guard saveWasInProgress else { return }
            saveWasInProgress = false
            guard !controller.hasUnsavedChanges else { return }
            showSavedConfirmation = true
            savedConfirmationTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                showSavedConfirmation = false
                savedConfirmationTask = nil
            }
        case .loading, .conflict, .failed, .legacyUnsupported:
            saveWasInProgress = false
        }
    }

    private func canAdd(to document: DeviceScreenConfigurationDocument) -> Bool {
        guard let capabilities = controller.capabilities else { return false }
        return document.instances.count < Int(capabilities.maximumInstances)
    }

    private var enabledInstanceCount: Int {
        controller.draft?.instances.filter(\.enabled).count ?? 0
    }

    private func enabledBinding(for instance: DeviceScreenInstance) -> Binding<Bool> {
        Binding(
            get: {
                controller.draft?.instances.first(where: { $0.id == instance.id })?.enabled
                    ?? instance.enabled
            },
            set: { controller.setEnabled($0, instanceID: instance.id) }
        )
    }

    private func icon(for type: ConfiguredDeviceScreenType) -> String {
        switch type {
        case .map: return "map"
        case .navigation: return "arrow.triangle.turn.up.right.diamond"
        case .rideStats: return "figure.outdoor.cycle"
        case .mapPlusNavigation: return "location.north.line"
        case .batteryStatus: return "battery.100percent"
        case .worldRadio: return "radio"
        case .elevation: return "mountain.2"
        case .speed: return "speedometer"
        case .powerCadence: return "bolt.circle"
        case .clock: return "clock"
        case .music: return "music.note"
        case .nearby: return "mappin.and.ellipse"
        }
    }
}

// Form owns the system drop interaction. Track the grid's visible tiles for
// its own long-press gesture without invalidating the view during a scroll.
private final class DeviceScreenGridPositions {
    var frames: [UInt32: CGRect] = [:]

    func screen(at point: CGPoint) -> UInt32? {
        frames.first(where: { $0.value.contains(point) })?.key
    }
}

// The stable Settings root owns presentation; the sheet dismisses only itself.
struct AddDeviceScreenSheet: View {
    @EnvironmentObject private var bleManager: BLEManager
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var controller: DeviceScreenConfigurationController
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
                if bleManager.supportsTerrainExperiments {
                    terrainButton("3D Terrain", type: .map)
                        .accessibilityIdentifier("device-screen-add-terrain-3d")
                }
                if bleManager.supportsNavigation3DTerrain,
                   controller.capabilities?.supports(.mapPlusNavigation) == true {
                    terrainButton("3D Terrain + Navigation", type: .mapPlusNavigation)
                        .accessibilityIdentifier("device-screen-add-terrain-3d-navigation")
                }
                ForEach(supportedScreenTypes) { type in
                    Button(type.displayTitle) {
                        do {
                            try controller.add(
                                type: type,
                                after: controller.draft?.instances.last?.id
                            )
                            dismiss()
                        } catch {
                            errorMessage = String(describing: error)
                        }
                    }
                    .disabled(controller.draft == nil)
                    .accessibilityIdentifier("device-screen-add-type-\(type.rawValue)")
                }
            }
            .navigationTitle("Add Screen")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func terrainButton(_ title: LocalizedStringKey, type: ConfiguredDeviceScreenType) -> some View {
        Button(title) {
            do {
                try controller.add3DTerrainScreen(type: type)
                dismiss()
            } catch {
                errorMessage = String(describing: error)
            }
        }
        .disabled(controller.draft == nil)
    }

    private var supportedScreenTypes: [ConfiguredDeviceScreenType] {
        controller.capabilities?.addableScreenTypes ?? []
    }
}

private struct DeviceScreenInstanceEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var bleManager: BLEManager
    @ObservedObject var controller: DeviceScreenConfigurationController
    private let initialInstance: DeviceScreenInstance
    @State private var waitingForMusicRemoval = false

    init(
        controller: DeviceScreenConfigurationController,
        instance: DeviceScreenInstance
    ) {
        self.controller = controller
        initialInstance = instance
    }

    private var instance: DeviceScreenInstance {
        controller.draft?.instances.first(where: { $0.id == initialInstance.id })
            ?? initialInstance
    }

    private var instanceBinding: Binding<DeviceScreenInstance> {
        Binding(get: { instance }, set: { controller.update(instance: $0) })
    }

    var body: some View {
        Form {
            Section("Screen") {
                TextField("Name", text: instanceBinding.name)
                Text("\(instance.name.utf8.count) of \(maximumNameBytes) bytes")
                    .font(.caption)
                    .foregroundStyle(
                        instance.name.utf8.count > maximumNameBytes
                            ? .red : .secondary
                    )
                Toggle("Show while cycling", isOn: instanceBinding.enabled)
                    .disabled(isOnlyEnabledScreen)
            }

            if instance.type == .map || instance.type == .mapPlusNavigation ||
                instance.type == .nearby,
               instance.mapProfile != nil {
                DeviceScreenMapProfileEditor(
                    profile: mapProfileBinding,
                    type: instance.type,
                    supportsNavigationOrientation: bleManager.supportsMapNavigationOrientation,
                    supportsContinuousCamera: bleManager.supportsContinuousCamera,
                    topographicContoursAvailable:
                        bleManager.topographicContoursAvailable,
                    supports3DTerrain: instance.type == .map
                        ? bleManager.supportsTerrainExperiments
                        : instance.type == .mapPlusNavigation && bleManager.supportsNavigation3DTerrain,
                    supportsStreetName:
                        controller.capabilities?.supportsMapNavigationStreetName == true,
                    supportsGuidanceSize:
                        controller.capabilities?.supportsMapNavigationGuidanceSize == true,
                    supportsMapPois: bleManager.supportsMapPois,
                    poisAvailable: bleManager.supportsMapPois &&
                        bleManager.activeMapRendererFormat == 5 &&
                        bleManager.activeMapPoiProfileVersion == 1 &&
                        bleManager.activeMapPoiIndexProfileVersion == 1 &&
                        bleManager.activeMapPoiDataHealthy &&
                        bleManager.activeMapPoiIndexHealthy
                )
                FriendMarkerSizeSection(bleManager: bleManager)
                if instance.type == .mapPlusNavigation {
                    NavigationBatterySavingSection(bleManager: bleManager)
                }
            }

            if instance.type == .rideStats,
               instance.rideStatsLayout != nil,
               let capabilities = controller.capabilities {
                RideStatsLayoutEditorView(
                    layout: rideStatsLayoutBinding,
                    capabilities: capabilities,
                    firmwareTarget: bleManager.firmwareTarget,
                    language: bleManager.deviceLanguageRecord?.activeLanguage.flatMap {
                        NavigationInstructionLanguageV1(rawValue: $0.code)
                    } ?? .english
                )
            }

            if instance.type == .music && bleManager.linkStatus?.bond == .retiring {
                MusicRetirementSection()
            }
            if instance.type == .music {
                Section {
                    Text("Shows what is playing on this iPhone, with play, pause and skip buttons.")
                } header: {
                    Text("Music")
                } footer: {
                    Text("The first time, open this screen on your Bicino and tap Pair, then tap Pair in the iPhone's Bluetooth request. Album artwork is not available. If the Bicino stops connecting after you paired, forget it in Settings > Bluetooth, then connect and pair again.")
                }
            }

            Section {
                Button("Duplicate Screen") {
                    try? controller.duplicate(instanceID: instance.id)
                }
                .disabled(!canDuplicate)
                Button("Delete Screen", role: .destructive) {
                    if removesLastMusic && bleManager.linkStatus?.bond != BicinoLinkStatusV1.Bond.none {
                        waitingForMusicRemoval = true
                        bleManager.changeMusicBond(.retire)
                        return
                    }
                    controller.remove(instanceID: instance.id)
                    dismiss()
                }
                .disabled(!canDelete || (removesLastMusic && (bleManager.linkStatus == nil ||
                    bleManager.linkStatus?.bond == .retiring || bleManager.watchLeadsRide)))
            }
        }
        .onAppear { if removesLastMusic { bleManager.refreshLinkStatus() } }
        .onChange(of: bleManager.linkStatus) { status in
            guard waitingForMusicRemoval, let status else { return }
            if status.bond == .none && removesLastMusic && canDelete {
                controller.remove(instanceID: instance.id)
                dismiss()
            } else if status.bond != .retiring {
                waitingForMusicRemoval = false
            }
        }
        .navigationTitle(instance.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var removesLastMusic: Bool {
        instance.type == .music && controller.draft?.instances.filter { $0.type == .music }.count == 1
    }

    private var isOnlyEnabledScreen: Bool {
        instance.enabled &&
            controller.draft?.instances.filter(\.enabled).count == 1
    }

    private var canDuplicate: Bool {
        guard let capabilities = controller.capabilities else { return false }
        return (controller.draft?.instances.count ?? 0) <
            Int(capabilities.maximumInstances)
    }

    private var canDelete: Bool {
        guard let draft = controller.draft,
              draft.instances.count > 1 else { return false }
        return !instance.enabled || draft.instances.filter(\.enabled).count > 1
    }

    private var maximumNameBytes: Int {
        Int(controller.capabilities?.maximumNameBytes ?? UInt8(
            RideBLEGeneratedProtocolV1.maximumScreenConfigurationNameBytes
        ))
    }

    private var mapProfileBinding: Binding<DeviceScreenMapProfile> {
        Binding(
            get: { instance.mapProfile ?? .mapDefault },
            set: { profile in
                var updated = instance
                updated.mapProfile = profile
                controller.update(instance: updated)
            }
        )
    }

    private var rideStatsLayoutBinding: Binding<RideStatsLayout> {
        Binding(
            get: { instance.rideStatsLayout ?? RideStatsLayout() },
            set: { layout in
                var updated = instance
                updated.rideStatsLayout = layout
                controller.update(instance: updated)
            }
        )
    }
}

struct NavigationBatterySavingSection: View {
    @ObservedObject var bleManager: BLEManager

    var body: some View {
        if let enabled = bleManager.navigationBatterySaving {
            Section {
                Toggle("Battery Saving", isOn: Binding(
                    get: { bleManager.navigationBatterySaving ?? enabled },
                    set: { bleManager.setNavigationBatterySaving($0) }
                ))
            } footer: {
                Text("Keeps the map still between redraws while the rider arrow moves. Applies to all Map + Navigation screens on this Bicino.")
            }
            .disabled(!bleManager.supportsDeviceSettings ||
                      !bleManager.hasReceivedDeviceCapabilities)
        }
    }
}

private struct DeviceScreenMapProfileEditor: View {
    @Binding var profile: DeviceScreenMapProfile
    let type: ConfiguredDeviceScreenType
    let supportsNavigationOrientation: Bool
    let supportsContinuousCamera: Bool
    let topographicContoursAvailable: Bool
    let supports3DTerrain: Bool
    let supportsStreetName: Bool
    let supportsGuidanceSize: Bool
    let supportsMapPois: Bool
    let poisAvailable: Bool

    private let poiOptions: [(String, UInt32)] = [
        (String(localized: "Shops"), 1 << 18),
        (String(localized: "Restaurants & Cafes"), 1 << 19),
        (String(localized: "Public Toilets"), 1 << 20),
        (String(localized: "Gas Stations"), 1 << 21),
        (String(localized: "Bicycle Shops & Repair"), 1 << 22),
    ]

    private let visibilityOptions: [(String, UInt32)] = [
        (String(localized: "Buildings"), 1 << 0), (String(localized: "Green Space"), 1 << 1),
        (String(localized: "Paths"), 1 << 2), (String(localized: "Major Roads"), 1 << 3),
        (String(localized: "Local Streets"), 1 << 4), (String(localized: "Water"), 1 << 5),
        (String(localized: "Railways"), 1 << 6), (String(localized: "Other Areas"), 1 << 7),
        (String(localized: "Route Line"), 1 << 8), (String(localized: "Current Position"), 1 << 9),
        (String(localized: "Service Roads"), 1 << 10), (String(localized: "Tracks"), 1 << 11),
    ]

    var body: some View {
        Section("Map Detail") {
            Stepper("Detail Level: \(profile.detailLevel)", value: $profile.detailLevel, in: 0...2)
            Stepper("Minimum Polygon: \(profile.minimumPolygonSize)", value: $profile.minimumPolygonSize, in: 0...50)
            Stepper("Route Width: \(profile.routeLineWidth)", value: $profile.routeLineWidth, in: 2...48)
            Stepper("Street Width: \(profile.streetLineWidth)", value: $profile.streetLineWidth, in: 1...24)
            Stepper("Position Scale: \(profile.positionMarkerScale)", value: $profile.positionMarkerScale, in: 1...5)
            // Firmware renders zoom 1-5; a stored 0 is drawn at 1.
            Stepper("Zoom: \(profile.zoomLevel)", value: $profile.zoomLevel, in: 1...5)
        }

        Section("Map Content") {
            ForEach(visibilityOptions, id: \.1) { option in
                Toggle(option.0, isOn: visibilityBinding(option.1))
            }
            Toggle(
                "Topographic Contours",
                isOn: visibilityBinding(
                    DeviceScreenMapProfile.contoursVisibilityMask
                )
            )
            .disabled(!topographicContoursAvailable)
        }

        if type != .nearby && supportsMapPois {
            Section("Points of Interest") {
                ForEach(poiOptions, id: \.1) { option in
                    Toggle(option.0, isOn: visibilityBinding(option.1))
                        .disabled(!poisAvailable)
                }
            }
        }

        Section("Labels") {
            Toggle("Show Labels", isOn: labelsVisibleBinding)
            Picker("Density", selection: $profile.labelDensity) {
                Text("Low").tag(UInt8(1))
                Text("Medium").tag(UInt8(2))
                Text("High").tag(UInt8(3))
            }
            .disabled(profile.labelDensity == 0)
            Picker("Language", selection: $profile.labelLanguageMode) {
                Text("Local").tag(UInt8(0))
                Text("Preferred").tag(UInt8(1))
                Text("Local + Preferred").tag(UInt8(2))
            }
            Picker("Text Size", selection: $profile.labelTextSize) {
                Text("Small").tag(UInt8(0))
                Text("Medium").tag(UInt8(1))
                Text("Large").tag(UInt8(2))
            }
            Picker("Orientation", selection: $profile.labelOrientation) {
                Text("Follow Roads").tag(UInt8(0))
                Text("Keep Upright").tag(UInt8(1))
            }
        }

        if supports3DTerrain {
            Section {
                Toggle("3D Terrain", isOn: $profile.shows3DTerrain)
                Text("Download a topographic map to see elevation colors and shaded relief.")
                    .font(.footnote).foregroundStyle(.secondary)
                if profile.shows3DTerrain {
                    Text("Choose road classes and contours in Map Content. Show Labels adds names to visible streets.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        if type == .mapPlusNavigation && (supportsStreetName || supportsGuidanceSize) {
            Section {
                if supportsStreetName {
                    Toggle("Show Street Name", isOn: $profile.streetNameShown)
                        .accessibilityIdentifier("device-screen-street-name")
                }
                if supportsGuidanceSize {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Turn Panel Size")
                        Picker("Turn Panel Size", selection: $profile.guidanceSize) {
                            ForEach(DeviceScreenMapProfile.guidanceSizes, id: \.self) { size in
                                Text("\(size)").tag(size)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityIdentifier("device-screen-guidance-size")
                    }
                }
            } footer: {
                if supportsGuidanceSize {
                    Text("The turn panel shows the arrow, the distance and the street of the next turn. Size 6 is the largest; with the street name on it covers part of your position marker. A smaller panel, or no street name, shows more of the map.")
                } else {
                    Text("Names the street of the next turn above the arrow. Turn it off to see more of the map.")
                }
            }
        }
        if supportsContinuousCamera && (type == .map || supportsNavigationOrientation) {
            Section("Orientation") {
                Picker("Rotation", selection: $profile.rotationMode) {
                    Text("North Up").tag(UInt8(0))
                    Text("Course Up").tag(UInt8(1))
                }
            }
        }
        if supportsContinuousCamera && type == .mapPlusNavigation {
            // 3D Terrain draws its own horizontal view, so these settings are
            // kept unchanged and apply again once 3D Terrain is off.
            Section {
                Group {
                    Toggle("Bird’s-Eye View", isOn: $profile.birdsEyeEnabled)
                    Picker("Perspective", selection: $profile.birdsEyePerspective) {
                        ForEach(UInt8(0)..<UInt8(5), id: \.self) { value in
                            Text("Level \(Int(value) + 1)").tag(value)
                        }
                    }
                    Toggle("3D Buildings", isOn: $profile.buildings3DEnabled)
                }
                .disabled(profile.shows3DTerrain)
            } header: {
                Text("Navigation View")
            } footer: {
                if profile.shows3DTerrain {
                    Text("3D Terrain always uses a horizontal view. Turn it off to use these settings.")
                }
            }
        }
    }

    private func visibilityBinding(_ mask: UInt32) -> Binding<Bool> {
        Binding(
            get: { profile.visibilityMask & mask != 0 },
            set: { enabled in
                if enabled {
                    profile.visibilityMask |= mask
                } else {
                    profile.visibilityMask &= ~mask
                }
            }
        )
    }

    private var labelsVisibleBinding: Binding<Bool> {
        Binding(
            get: { profile.labelDensity > 0 },
            set: { profile.labelDensity = $0 ? max(profile.labelDensity, 2) : 0 }
        )
    }
}

/// Retirement is stored on the board. Reopening Settings resumes at the
/// board's current step even when forgetting it terminated the connection.
struct MusicRetirementSection: View {
    @EnvironmentObject private var bleManager: BLEManager
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        Section("Music") {
            Text("In Settings > Bluetooth, forget only this Bicino. If unsure which device it is, cancel.")
            Button("Finish removing Music", role: .destructive) {
                bleManager.changeMusicBond(.erase)
            }
            .disabled(bleManager.linkStatus?.encrypted != false || bleManager.watchLeadsRide)
            Button("Cancel") { bleManager.changeMusicBond(.cancel) }
                .disabled(bleManager.watchLeadsRide)
            Button("Refresh") { bleManager.refreshLinkStatus() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { bleManager.refreshLinkStatus() }
        }
    }
}
