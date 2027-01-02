import SwiftUI
import UIKit

struct DeviceScreenSelection {
    let instance: DeviceScreenInstance
    let catalog: DeviceScreenCatalog
    let deviceID: String
}

extension View {
    // A Form row containing many NavigationLinks can open the last link in
    // the row. Present one destination outside the lazy screen collection.
    func deviceScreenEditor(_ selection: Binding<DeviceScreenSelection?>,
                            controller: DeviceScreenConfigurationController) -> some View {
        navigationDestination(isPresented: Binding(
            get: { selection.wrappedValue != nil },
            set: { if !$0 { selection.wrappedValue = nil } }
        )) {
            if let selected = selection.wrappedValue {
                DeviceScreenInstanceEditorView(controller: controller, instance: selected.instance,
                                               catalog: selected.catalog, deviceID: selected.deviceID,
                                               close: { selection.wrappedValue = nil })
            }
        }
    }
}

struct ConfigurableDeviceScreensSettingsSection: View {
    @Binding var selection: DeviceScreenSelection?
    @ObservedObject var controller: DeviceScreenConfigurationController
    @Binding var layout: SettingsCollectionLayout
    let deviceID: String?
    @EnvironmentObject private var bleManager: BLEManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var saveWasInProgress = false
    @State private var showSavedConfirmation = false
    @State private var savedConfirmationTask: Task<Void, Never>?
    @State private var positions = ScreenPositions()
    @State private var drag: Drag?

    private struct Drag {
        let id: UInt32
        let catalog: DeviceScreenCatalog
        let deviceID: String
        let start: CGPoint
        var index: Int
    }

    var body: some View {
        Section {
            if let document = controller.draft, let capabilities = controller.capabilities {
                let catalog = DeviceScreenCatalog(document, capabilities: capabilities,
                    terrain: bleManager.supportsTerrainExperiments,
                    navigationTerrain: bleManager.supportsNavigation3DTerrain,
                    order: controller.displayOrder)
                screens(catalog)
                    .onChange(of: catalog) { _ in drag = nil }
                if catalog.rows.count > catalog.limit && document.instances.count == catalog.limit {
                    Text("Delete a screen to make room for another one.")
                        .foregroundStyle(.secondary)
                }
            }
            statusContent
        } header: {
            HStack {
                Text("Bicino Screens")
                Spacer()
                SettingsCollectionLayoutPicker(layout: $layout)
            }
        } footer: {
            Text("Touch and hold to reorder.")
        }
        .onChange(of: controller.state) { state in
            updateSaveConfirmation(for: state)
        }
        .onChange(of: deviceID) { _ in drag = nil }
        .onChange(of: layout) { _ in drag = nil }
        .onDisappear {
            drag = nil
            savedConfirmationTask?.cancel()
        }
    }

    private func screens(_ catalog: DeviceScreenCatalog) -> some View {
        let grid = layout == .grid
        let columns = !grid || dynamicTypeSize.isAccessibilitySize ? 1 : (horizontalSizeClass == .regular ? 3 : 2)
        let spacing: CGFloat = grid ? 12 : 0
        let rows = preview(catalog)
        // Keep one stable gesture host as screens move between rows in the Form.
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
                                        count: columns), spacing: spacing) {
            ForEach(rows) { instance in
                let stored = catalog.isStored(instance.id)
                let available = catalog.isAvailable(instance.id)
                let moving = drag?.id == instance.id
                Group {
                    if grid {
                        SettingsCollectionTile {
                            screenEditorLink(for: instance, catalog: catalog) {
                                VStack(alignment: .leading, spacing: 8) {
                                    SettingsDeviceScreenArtwork(type: instance.type)
                                    screenLabel(for: instance, in: catalog.source)
                                }
                            }
                            screenToggle(for: instance, catalog: catalog, stored: stored)
                        }
                    } else {
                        HStack {
                            screenEditorLink(for: instance, catalog: catalog) {
                                screenLabel(for: instance, in: catalog.source)
                            }
                            screenToggle(for: instance, catalog: catalog, stored: stored)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .overlay(alignment: .bottom) {
                            if instance.id != rows.last?.id { Divider().padding(.leading, 16) }
                        }
                    }
                }
                .disabled(!available)
                .contentShape(Rectangle())
                .background(moving ? Color.accentColor.opacity(0.13) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 14))
                .overlay {
                    if moving {
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(Color.accentColor, lineWidth: 3)
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityIdentifier("device-screen-row-\(instance.id)")
                .accessibilityAction(named: Text("Move up")) { move(instance, by: -1, in: catalog) }
                .accessibilityAction(named: Text("Move down")) { move(instance, by: 1, in: catalog) }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(positions.space)) } action: {
                    positions.rows.frames[instance.id] = $0
                }
            }
        }
        .coordinateSpace(name: positions.space)
        .background {
            ScreenHoldGesture(
                touched: { point in
                    deviceID == nil ? nil : positions.rows.holdableRow(at: point, in: catalog)
                },
                canBegin: { id, point in
                    deviceID != nil && positions.rows.canHold(id, at: point, in: catalog)
                },
                began: { id, point in
                    guard let deviceID, let index = catalog.rows.firstIndex(where: { $0.id == id }) else { return }
                    drag = Drag(id: id, catalog: catalog, deviceID: deviceID, start: point, index: index)
                },
                changed: { point in
                    guard let drag, drag.catalog == catalog,
                          let index = positions.rows.slot(
                            holding: drag.id,
                            movedBy: CGSize(width: point.x - drag.start.x, height: point.y - drag.start.y),
                            in: catalog, columns: columns, spacing: spacing),
                          index != drag.index else { return }
                    withAnimation(.easeInOut(duration: 0.16)) { self.drag?.index = index }
                },
                finished: { commit in
                    defer { drag = nil }
                    guard commit, let drag, drag.catalog == catalog, drag.deviceID == deviceID else { return }
                    controller.move(drag.id, to: drag.index, in: catalog, deviceID: drag.deviceID)
                }
            )
        }
        .listRowInsets(EdgeInsets(top: grid ? 6 : 0, leading: 0, bottom: grid ? 6 : 0, trailing: 0))
        .listRowBackground(grid ? Color.clear : Color(uiColor: .secondarySystemGroupedBackground))
    }

    private func preview(_ catalog: DeviceScreenCatalog) -> [DeviceScreenInstance] {
        guard let drag, drag.catalog == catalog else { return catalog.rows }
        return catalog.reordered(drag.id, to: drag.index) ?? catalog.rows
    }

    private func move(_ instance: DeviceScreenInstance, by delta: Int, in catalog: DeviceScreenCatalog) {
        guard let deviceID, let index = catalog.rows.firstIndex(where: { $0.id == instance.id }) else { return }
        controller.move(instance.id, to: index + delta, in: catalog, deviceID: deviceID)
    }

    private func screenEditorLink<Label: View>(
        for instance: DeviceScreenInstance, catalog: DeviceScreenCatalog,
        @ViewBuilder label: () -> Label
    ) -> some View {
        // A Button inside Form can claim the touch before the hold fires.
        label()
            .contentShape(Rectangle())
            .onTapGesture {
                guard let deviceID else { return }
                selection = DeviceScreenSelection(instance: instance, catalog: catalog, deviceID: deviceID)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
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

    private func screenToggle(for instance: DeviceScreenInstance, catalog: DeviceScreenCatalog,
                              stored: Bool) -> some View {
        Toggle("Show \(instance.name)", isOn: Binding(
            get: { instance.enabled },
            set: { enabled in
                if stored {
                    controller.setEnabled(enabled, instanceID: instance.id)
                } else if let deviceID {
                    var screen = instance
                    screen.enabled = enabled
                    controller.insert(screen, in: catalog, deviceID: deviceID)
                }
            }
        ))
        .labelsHidden()
        .fixedSize()
        .frame(minHeight: 44)
        .disabled(instance.enabled && catalog.source.instances.filter(\.enabled).count == 1)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(positions.space)) } action: {
            positions.rows.switches[instance.id] = $0
        }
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

private final class ScreenPositions {
    let space = UUID()
    var rows = DeviceScreenRowGeometry()
}

/// A single recognizer on the Form lets the finger stay down while the
/// original tile changes rows. UIKit cancels the link on recognition and
/// lets ordinary scrolling win if the rider moves before the hold completes.
private struct ScreenHoldGesture: UIViewRepresentable {
    let touched: (CGPoint) -> UInt32?
    let canBegin: (UInt32, CGPoint) -> Bool
    let began: (UInt32, CGPoint) -> Void
    let changed: (CGPoint) -> Void
    let finished: (Bool) -> Void

    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) { view.actions = self }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.detach() }

    final class Anchor: UIView, UIGestureRecognizerDelegate {
        var actions: ScreenHoldGesture?
        private var touchedRow: UInt32?
        private var displayLink: CADisplayLink?
        private lazy var hold: UILongPressGestureRecognizer = {
            let press = UILongPressGestureRecognizer(target: self, action: #selector(handle))
            press.minimumPressDuration = 0.35
            press.delegate = self
            return press
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard window != nil else { return }
            var parent = superview
            while let view = parent {
                if let scroll = view as? UIScrollView {
                    scroll.addGestureRecognizer(hold)
                    break
                }
                parent = view.superview
            }
        }

        func detach() {
            displayLink?.invalidate()
            displayLink = nil
            hold.view?.removeGestureRecognizer(hold)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // A second finger would move the point the drag follows.
            guard gestureRecognizer.numberOfTouches == 0 else { return false }
            let point = touch.location(in: self)
            touchedRow = bounds.contains(point) ? actions?.touched(point) : nil
            return touchedRow != nil
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === hold else {
                return super.gestureRecognizerShouldBegin(gestureRecognizer)
            }
            guard let touchedRow else { return false }
            return actions?.canBegin(touchedRow, gestureRecognizer.location(in: self)) == true
        }

        @objc private func handle() {
            let point = hold.location(in: self)
            switch hold.state {
            case .began:
                guard let touchedRow else { return }
                actions?.began(touchedRow, point)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                displayLink = CADisplayLink(target: self, selector: #selector(scrollAtEdge))
                displayLink?.add(to: .main, forMode: .common)
            case .changed:
                actions?.changed(point)
            case .ended, .failed, .cancelled:
                displayLink?.invalidate()
                displayLink = nil
                actions?.finished(hold.state == .ended)
            default: break
            }
        }

        @objc private func scrollAtEdge(_ link: CADisplayLink) {
            guard let scroll = hold.view as? UIScrollView else { return }
            let inset = scroll.adjustedContentInset
            let visible = scroll.bounds.inset(by: inset)
            let y = hold.location(in: scroll).y
            let distance = min(0, y - visible.minY - 56) + max(0, y - visible.maxY + 56)
            guard distance != 0 else { return }
            let section = convert(bounds, to: scroll)
            let step = max(-1, min(1, distance / 56)) * 360 * (link.targetTimestamp - link.timestamp)
            let delta = step < 0 ? max(step, min(0, section.minY - visible.minY))
                                 : min(step, max(0, section.maxY - visible.maxY))
            guard delta != 0 else { return }
            scroll.contentOffset.y += delta
            actions?.changed(hold.location(in: self))
        }
    }
}

private struct DeviceScreenInstanceEditorView: View {
    @EnvironmentObject private var bleManager: BLEManager
    @ObservedObject var controller: DeviceScreenConfigurationController
    private let initialInstance: DeviceScreenInstance
    @State private var waitingForMusicRemoval = false

    private let catalog: DeviceScreenCatalog
    private let deviceID: String
    private let close: () -> Void

    init(controller: DeviceScreenConfigurationController, instance: DeviceScreenInstance,
         catalog: DeviceScreenCatalog, deviceID: String, close: @escaping () -> Void) {
        self.controller = controller
        initialInstance = instance
        self.catalog = catalog
        self.deviceID = deviceID
        self.close = close
    }

    // Look the screen up on every use. The draft can be replaced while the
    // editor is open.
    private var target: DeviceScreenEditTarget {
        controller.editTarget(for: initialInstance, in: catalog, deviceID: deviceID)
    }

    private var stored: Bool {
        controller.draft?.instances.contains { $0.id == instance.id && $0.type == instance.type } == true
    }

    private func update(_ edited: DeviceScreenInstance) {
        guard deviceID == bleManager.activeDeviceID else { return }
        controller.edit(edited, in: catalog, deviceID: deviceID)
    }

    private var instance: DeviceScreenInstance {
        target.screen ?? initialInstance
    }

    private var instanceBinding: Binding<DeviceScreenInstance> {
        Binding(get: { instance }, set: { update($0) })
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
                    supportsMap3DDetails: controller.capabilities?.supportsMap3DDetails == true,
                    supportsMapPois: bleManager.supportsMapPois,
                    poisAvailable: bleManager.supportsMapPois &&
                        bleManager.activeMapRendererFormat == 5 &&
                        bleManager.activeMapPoiProfileVersion == 1 &&
                        bleManager.activeMapPoiIndexProfileVersion == 1 &&
                        bleManager.activeMapPoiDataHealthy &&
                        bleManager.activeMapPoiIndexHealthy
                )
                MapThemeSection(bleManager: bleManager)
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

            if stored {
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
                        close()
                    }
                    .disabled(!canDelete || (removesLastMusic && (bleManager.linkStatus == nil ||
                        bleManager.linkStatus?.bond == .retiring || bleManager.watchLeadsRide)))
                }
            }
        }
        .onAppear {
            if removesLastMusic { bleManager.refreshLinkStatus() }
            if target == .gone { close() }
        }
        .onChange(of: target) { target in
            if target == .gone { close() }
            finishMusicRemoval()
        }
        .onChange(of: bleManager.linkStatus) { _ in finishMusicRemoval() }
        .disabled(bleManager.activeDeviceID != deviceID || !target.isEditable)
        .navigationTitle(instance.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Unpairing can drop the connection. Wait for the device's settings
    /// before deleting, so that an older copy isn't written back.
    private func finishMusicRemoval() {
        guard waitingForMusicRemoval, target.isEditable, let status = bleManager.linkStatus else { return }
        if status.bond == .none && removesLastMusic && canDelete {
            controller.remove(instanceID: instance.id)
            close()
        } else if status.bond != .retiring {
            waitingForMusicRemoval = false
        }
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
                update(updated)
            }
        )
    }

    private var rideStatsLayoutBinding: Binding<RideStatsLayout> {
        Binding(
            get: { instance.rideStatsLayout ?? RideStatsLayout() },
            set: { layout in
                var updated = instance
                updated.rideStatsLayout = layout
                update(updated)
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

struct MapThemeSection: View {
    @ObservedObject var bleManager: BLEManager

    var body: some View {
        if let theme = bleManager.mapTheme {
            Section {
                Picker("Map Colors", selection: Binding(
                    get: { bleManager.mapTheme ?? theme },
                    set: { bleManager.setMapTheme($0) }
                )) {
                    Text("Day").tag(RideBLEMapThemeV1.day)
                    Text("Night").tag(RideBLEMapThemeV1.night)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("map-theme")
            } header: {
                Text("Map Colors")
            } footer: {
                Text("Day is a light map, Night a dark one. Applies to all map screens on this Bicino.")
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
    let supportsMap3DDetails: Bool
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
            if supportsMap3DDetails && (type == .map || type == .mapPlusNavigation) {
                Toggle(isOn: $profile.shows3DMapDetails) {
                    Text("3D Map Details")
                    Text("Show mapped trees and let the route pass behind buildings.")
                }
            }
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
