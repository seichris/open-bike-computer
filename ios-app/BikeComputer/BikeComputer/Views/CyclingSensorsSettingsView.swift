import SwiftUI

struct CyclingSensorProfilesSection: View {
    @ObservedObject var sensorStore: CyclingSensorStore
    @ObservedObject var detectionCoordinator:
        CyclingSensorDetectionCoordinator
    @AccessibilityFocusState private var isSensorSectionFocused: Bool
    var focusOnAppear = false

    @ViewBuilder
    var body: some View {
        if !sensorStore.profiles.isEmpty {
            Section {
                ForEach(sensorStore.profiles) { profile in
                    NavigationLink {
                        CyclingSensorDetailView(
                            profileID: profile.id,
                            sensorStore: sensorStore,
                            detectionCoordinator:
                                detectionCoordinator
                        )
                    } label: {
                        CyclingSensorProfileRow(
                            profile: profile,
                            detectionCoordinator:
                                detectionCoordinator
                        )
                    }
                }
            } header: {
                Text("My Sensors")
                    .accessibilityFocused($isSensorSectionFocused)
                    .onAppear {
                        guard focusOnAppear else { return }
                        Task { @MainActor in
                            await Task.yield()
                            isSensorSectionFocused = true
                        }
                    }
            }
        }
    }
}

struct CyclingSensorConnectionSection: View {
    @ObservedObject var sensorStore: CyclingSensorStore
    @ObservedObject var detectionCoordinator:
        CyclingSensorDetectionCoordinator
    @AccessibilityFocusState private var isSetupActionFocused: Bool
    @State private var selectedCandidate: CyclingSensorCandidate?
    var focusOnAppear = false

    var body: some View {
        Group {
            if detectionCoordinator.isLooking {
                Section {
                    if detectionCoordinator.candidates.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Looking nearby…")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(detectionCoordinator.candidates) {
                            candidate in
                            Button {
                                selectedCandidate = candidate
                            } label: {
                                CyclingSensorCandidateRow(
                                    candidate: candidate
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Button("Stop Looking", role: .cancel) {
                        detectionCoordinator.stopLooking()
                    }
                } header: {
                    Text("Nearby")
                } footer: {
                    Text(discoveryFooter)
                }
            } else {
                Section {
                    Button {
                        detectionCoordinator.beginLooking()
                    } label: {
                        Label(
                            sensorStore.profiles.isEmpty
                                ? "Set Up a Sensor"
                                : "Connect a new Sensor",
                            systemImage: "plus.circle"
                        )
                    }
                    .accessibilityFocused($isSetupActionFocused)
                    .onAppear {
                        guard focusOnAppear,
                              sensorStore.profiles.isEmpty else { return }
                        Task { @MainActor in
                            await Task.yield()
                            isSetupActionFocused = true
                        }
                    }
                }
            }
        }
        .sheet(item: $selectedCandidate) { candidate in
            CyclingSensorEnrollmentSheet(
                candidate: candidate,
                sensorStore: sensorStore,
                detectionCoordinator: detectionCoordinator
            )
        }
    }

    private var discoveryFooter: String {
        if detectionCoordinator.hasActiveWorkout {
            return String(localized: "Keep pedaling so Apple Watch continues receiving cadence or power data.")
        }
        return String(localized: "On Apple Watch, pair the sensor in Settings > Bluetooth > Health Devices. Wake the sensor, then start a Bicino cycling workout.")
    }
}

private struct CyclingSensorProfileRow: View {
    let profile: CyclingSensorProfile
    @ObservedObject var detectionCoordinator:
        CyclingSensorDetectionCoordinator

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "gauge")
                .font(.title3)
                .foregroundStyle(profile.isEnabled ? Color.accentColor : .secondary)

            VStack(alignment: .leading, spacing: 3) {
                Text(profile.name)
                Text(profile.capabilities.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if !profile.isEnabled {
                Text("Disabled")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                TimelineView(.periodic(from: Date(), by: 2)) { context in
                    Text(
                        detectionCoordinator.isReporting(
                            capabilities: profile.capabilities,
                            at: context.date
                        )
                            ? "Reporting"
                            : "Not reporting"
                    )
                    .font(.caption)
                    .foregroundStyle(
                        detectionCoordinator.isReporting(
                            capabilities: profile.capabilities,
                            at: context.date
                        )
                            ? Color.green
                            : .secondary
                    )
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct CyclingSensorCandidateRow: View {
    let candidate: CyclingSensorCandidate

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.title3)
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(candidate.suggestedName)
                Text("\(candidate.capabilities.displayName) data received")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private enum CyclingSensorCapabilityChoice: String, CaseIterable, Identifiable {
    case cadence
    case power
    case combined

    var id: String { rawValue }

    var capabilities: CyclingSensorCapabilities {
        switch self {
        case .cadence:
            return .cadence
        case .power:
            return .power
        case .combined:
            return [.cadence, .power]
        }
    }

    var title: String {
        capabilities.displayName
    }

    init(capabilities: CyclingSensorCapabilities) {
        if capabilities.contains(.cadence)
            && capabilities.contains(.power) {
            self = .combined
        } else if capabilities.contains(.power) {
            self = .power
        } else {
            self = .cadence
        }
    }
}

private struct CyclingSensorEnrollmentSheet: View {
    @Environment(\.dismiss) private var dismiss
    let candidate: CyclingSensorCandidate
    @ObservedObject var sensorStore: CyclingSensorStore
    @ObservedObject var detectionCoordinator:
        CyclingSensorDetectionCoordinator
    @State private var sensorName: String
    @State private var capabilityChoice: CyclingSensorCapabilityChoice

    init(
        candidate: CyclingSensorCandidate,
        sensorStore: CyclingSensorStore,
        detectionCoordinator: CyclingSensorDetectionCoordinator
    ) {
        self.candidate = candidate
        self.sensorStore = sensorStore
        self.detectionCoordinator = detectionCoordinator
        _sensorName = State(initialValue: candidate.suggestedName)
        _capabilityChoice = State(
            initialValue: CyclingSensorCapabilityChoice(
                capabilities: candidate.capabilities
            )
        )
    }

    var body: some View {
        NavigationView {
            Form {
                Section("Sensor") {
                    TextField("Name", text: $sensorName)
                    Picker("Measures", selection: $capabilityChoice) {
                        ForEach(CyclingSensorCapabilityChoice.allCases) {
                            choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                }

                Section {
                    Button("Connect Sensor") {
                        guard sensorStore.enroll(
                            name: sensorName,
                            capabilities: capabilityChoice.capabilities,
                            lastObservedAt:
                                capabilityChoice.capabilities.intersection(
                                    candidate.capabilities
                                ).isEmpty
                                    ? nil
                                    : candidate.lastObservedAt
                        ) != nil else {
                            return
                        }
                        detectionCoordinator.didEnroll(
                            capabilities: capabilityChoice.capabilities
                        )
                        dismiss()
                    }
                } footer: {
                    Text(
                        "Apple Watch keeps managing the Bluetooth connection. This choice controls which Bicino workout stats are shown."
                    )
                }

                Section {
                    Label(
                        "Bicino detected \(candidate.capabilities.displayName.lowercased()) data during the current workout.",
                        systemImage: "applewatch.radiowaves.left.and.right"
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Add Sensor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
            .onChange(of: capabilityChoice) { newChoice in
                if sensorName == candidate.suggestedName {
                    sensorName =
                        newChoice.capabilities.suggestedSensorName
                }
            }
        }
    }
}

private struct CyclingSensorDetailView: View {
    @Environment(\.dismiss) private var dismiss
    let profileID: UUID
    @ObservedObject var sensorStore: CyclingSensorStore
    @ObservedObject var detectionCoordinator:
        CyclingSensorDetectionCoordinator
    @State private var editedName = ""
    @State private var showingForgetConfirmation = false

    private var profile: CyclingSensorProfile? {
        sensorStore.profile(id: profileID)
    }

    var body: some View {
        Form {
            if let profile {
                Section("Sensor") {
                    TextField("Name", text: $editedName)
                    CyclingSensorValueRow(
                        title: String(localized: "Measures"),
                        value: profile.capabilities.displayName
                    )
                    TimelineView(.periodic(from: Date(), by: 2)) {
                        context in
                        CyclingSensorValueRow(
                            title: String(localized: "Status"),
                            value: statusText(
                                profile: profile,
                                at: context.date
                            )
                        )
                    }
                    Toggle(
                        "Enabled",
                        isOn: Binding(
                            get: { profile.isEnabled },
                            set: {
                                sensorStore.setEnabled(
                                    $0,
                                    profileID: profile.id
                                )
                            }
                        )
                    )
                }

                Section {
                    Button("Save Name") {
                        sensorStore.rename(
                            profileID: profile.id,
                            to: editedName
                        )
                    }
                    .disabled(
                        normalizedEditedName.isEmpty
                            || normalizedEditedName == profile.name
                    )
                }

                Section {
                    Button("Forget Sensor", role: .destructive) {
                        showingForgetConfirmation = true
                    }
                } footer: {
                    Text(
                        "Forgetting removes this Bicino profile. It does not unpair the sensor from Apple Watch."
                    )
                }
                .confirmationDialog(
                    "Forget \(profile.name)?",
                    isPresented: $showingForgetConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("Forget", role: .destructive) {
                        detectionCoordinator.didForget(
                            capabilities: profile.capabilities
                        )
                        sensorStore.forget(profileID: profile.id)
                    }
                    Button("Cancel", role: .cancel) { }
                } message: {
                    Text(
                        "Cadence and power tiles supplied only by this profile will be hidden."
                    )
                }

                Section {
                    Text(
                        "Pair or remove the physical accessory in Apple Watch Settings > Bluetooth > Health Devices."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(profile?.name ?? String(localized: "Sensor"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            editedName = profile?.name ?? ""
        }
        .onChange(of: profile?.name) { newName in
            if let newName {
                editedName = newName
            }
        }
        .onChange(of: profile) { newProfile in
            if newProfile == nil {
                dismiss()
            }
        }
    }

    private var normalizedEditedName: String {
        editedName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func statusText(
        profile: CyclingSensorProfile,
        at date: Date
    ) -> String {
        if detectionCoordinator.isReporting(
            capabilities: profile.capabilities,
            at: date
        ) {
            return String(localized: "Data received now")
        }
        guard let lastObservedAt =
            detectionCoordinator.lastObservedAt(
                for: profile.capabilities
            ) ?? profile.lastObservedAt else {
            return String(localized: "Not currently reporting")
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return String(localized: "Last seen \(formatter.localizedString(for: lastObservedAt, relativeTo: date))")
    }
}

private struct CyclingSensorValueRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}
