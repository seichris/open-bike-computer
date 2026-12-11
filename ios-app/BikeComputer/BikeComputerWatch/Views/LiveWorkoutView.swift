import SwiftUI
import WatchKit

private enum WorkoutFinishPrompt {
    case discardConfirmation(sessionID: UUID)
}

struct LiveWorkoutView: View {
    @ObservedObject var manager: WatchWorkoutManager
    @ObservedObject var navigationManager: WatchNavigationManager
    @ObservedObject var navigationSettings: WatchNavigationSettingsStore
    @ObservedObject var favoriteStore: WatchFavoriteStore
    @ObservedObject var deviceLink: WatchDeviceLink
    @State private var finishPrompt: WorkoutFinishPrompt?
    @State private var segmentToast: WorkoutCompletedSegmentV1?
    @State private var observedSegmentIndex: UInt32?

    var body: some View {
        Group {
            if case .discardConfirmation(let sessionID) = finishPrompt {
                discardConfirmationView(sessionID: sessionID)
            } else {
                workoutContent
            }
        }
        .onChange(of: manager.activeSessionID) {
            finishPrompt = nil
            observedSegmentIndex = manager.snapshot
                .lastCompletedSegment?.index
            segmentToast = nil
        }
        .onAppear {
            observedSegmentIndex = manager.snapshot
                .lastCompletedSegment?.index
        }
        .onChange(of: manager.snapshot.lastCompletedSegment?.index) {
            let index = manager.snapshot.lastCompletedSegment?.index
            guard let index,
                  index != observedSegmentIndex,
                  manager.state.isActive,
                  let segment = manager.snapshot.lastCompletedSegment else {
                observedSegmentIndex = index
                return
            }
            observedSegmentIndex = index
            WKInterfaceDevice.current().play(.success)
            withAnimation {
                segmentToast = segment
            }
        }
        .overlay(alignment: .top) {
            if let segmentToast {
                segmentToastView(segmentToast)
                    .padding(.horizontal, 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .task(id: segmentToast?.index) {
            guard let index = segmentToast?.index else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard segmentToast?.index == index else { return }
            withAnimation {
                segmentToast = nil
            }
        }
    }

    private var workoutContent: some View {
        ScrollView {
            VStack(spacing: 10) {
                stateHeader

                WatchNavigationStatusView(
                    navigationManager: navigationManager,
                    deviceLink: deviceLink,
                    farStartCancelTitle: "Workout Only"
                )

                if navigationManager.shouldPresentNavigation {
                    Button("End Navigation") {
                        navigationManager.stopNavigation()
                    }
                    .font(.caption2)
                    .tint(.orange)
                }

                if let finishError = manager.finishRequestError, !manager.isDiscarding {
                    VStack(spacing: 5) {
                        Label(
                            finishErrorMessage(finishError),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)

                        if finishError == .reconciliationFailed
                            || finishError == .saveFailed
                            || finishError == .identityMetadataFailed
                            || finishError == .segmentConfirmationPending
                            || finishError == .terminalErrorPersistenceFailed {
                            Button("Retry Save") {
                                manager.retryFinalization()
                            }
                            .font(.caption2)
                        }
                        if finishError == .segmentConfirmationPending {
                            Button("Save Anyway") {
                                manager.saveWithoutUnconfirmedSegment()
                            }
                            .font(.caption2)
                        }
                    }
                }

                if let segmentError = manager.segmentError {
                    Label(
                        segmentErrorMessage(segmentError),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                }

                if manager.snapshot.errorCode == .anotherWorkoutActive {
                    Label(
                        WorkoutCrossAppTakeoverCopyV1.live(
                            disposition: manager.isDiscarding ? .discard : .save
                        ),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                }

                LazyVGrid(columns: columns, spacing: 8) {
                    metric(
                        title: "Speed",
                        value: WorkoutValueFormatter.speed(
                            manager.snapshot.currentSpeed?.value
                        ),
                        unit: "KM/H",
                        icon: "speedometer",
                        color: .cyan
                    )
                    metric(
                        title: "Distance",
                        value: WorkoutValueFormatter.distance(
                            manager.snapshot.cyclingDistance?.value
                        ),
                        unit: WorkoutValueFormatter.distanceUnit(
                            manager.snapshot.cyclingDistance?.value
                        ),
                        icon: "point.topleft.down.to.point.bottomright.curvepath",
                        color: .green
                    )
                    metric(
                        title: "Heart",
                        value: WorkoutValueFormatter.heartRate(
                            manager.snapshot.currentHeartRate?.value
                        ),
                        unit: "BPM",
                        icon: "heart.fill",
                        color: .red
                    )
                    metric(
                        title: "HR Zone",
                        value: heartRateZoneValue,
                        unit: heartRateZoneUnit,
                        icon: "heart.circle.fill",
                        color: .pink
                    )
                    metric(
                        title: "Avg Heart",
                        value: WorkoutValueFormatter.heartRate(
                            manager.snapshot.averageHeartRate?.value
                        ),
                        unit: "BPM",
                        icon: "heart.text.square.fill",
                        color: .red
                    )
                    metric(
                        title: "Avg Speed",
                        value: WorkoutValueFormatter.averageSpeed(
                            distanceMeters: manager.snapshot.cyclingDistance?.value,
                            elapsedSeconds: manager.snapshot.elapsedTime?.value
                        ),
                        unit: "KM/H",
                        icon: "gauge.with.dots.needle.50percent",
                        color: .cyan
                    )
                    metric(
                        title: "Energy",
                        value: WorkoutValueFormatter.energy(
                            manager.snapshot.activeEnergy?.value
                        ),
                        unit: "KCAL",
                        icon: "flame.fill",
                        color: .orange
                    )
                    metric(
                        title: "Power",
                        value: WorkoutValueFormatter.whole(
                            manager.snapshot.cyclingPower?.value
                        ),
                        unit: "W",
                        icon: "bolt.fill",
                        color: .yellow
                    )
                    metric(
                        title: "Cadence",
                        value: WorkoutValueFormatter.whole(
                            manager.snapshot.cyclingCadence?.value
                        ),
                        unit: "RPM",
                        icon: "arrow.triangle.2.circlepath",
                        color: .mint
                    )
                    metric(
                        title: "Altitude",
                        value: altitudeValue,
                        unit: "M",
                        icon: "mountain.2.fill",
                        color: .indigo
                    )
                }

                Text(
                    manager.snapshot.nativeZones?.heartRate?.configuration.source.label
                        ?? String(localized: "Bicino zones · configured maximum heart rate")
                )
                .font(.caption2)
                .foregroundStyle(.secondary)

                if let native = manager.snapshot.nativeZones?.cyclingPower {
                    WorkoutNativeZoneCard(group: native)
                }

                HStack(spacing: 12) {
                    workoutTime(
                        "Elapsed",
                        manager.snapshot.wallElapsedTime?.value
                            ?? manager.snapshot.elapsedTime?.value
                    )
                    if manager.snapshot.wallElapsedTime != nil {
                        workoutTime(
                            "Moving",
                            manager.snapshot.elapsedTime?.value
                        )
                    }
                }

                // One full-width row per control, in riding order. A whole
                // row is a far easier target on a moving wrist than a third
                // of one.
                VStack(spacing: 6) {
                    Button {
                        manager.markSegment()
                    } label: {
                        Group {
                            if manager.isMarkingSegment {
                                ProgressView()
                            } else {
                                WatchSegmentNumberBadge(
                                    number: manager.snapshot.currentSegmentIndex
                                )
                            }
                        }
                        .workoutControlRow()
                    }
                    .tint(.green)
                    .disabled(
                        manager.state != .running
                            || manager.isMarkingSegment
                            || manager.segmentError == .confirmationPending
                    )
                    .accessibilityLabel("Mark workout segment")
                    .accessibilityValue(
                        "Current segment \(manager.snapshot.currentSegmentIndex)"
                    )
                    .accessibilityIdentifier("workout-segment")

                    Button {
                        if manager.state == .paused {
                            manager.resume()
                        } else {
                            manager.pause()
                        }
                    } label: {
                        Image(systemName: manager.state == .paused ? "play.fill" : "pause.fill")
                            .workoutControlRow()
                    }
                    .tint(manager.state == .paused ? .green : .orange)
                    .disabled(
                        ![.running, .paused].contains(manager.state)
                    )
                    .accessibilityLabel(manager.state == .paused ? "Resume ride" : "Pause ride")
                    .accessibilityIdentifier("workout-pause-resume")

                    Button(role: .destructive) {
                        manager.endAndSave()
                    } label: {
                        Image(systemName: "stop.fill")
                            .workoutControlRow()
                    }
                    .disabled(
                        manager.state == .ending
                    )
                    .accessibilityLabel("End and save ride")
                    .accessibilityIdentifier("workout-stop-and-save")
                }

                NavigationLink {
                    WatchSettingsView(
                        manager: manager,
                        navigationSettings: navigationSettings,
                        favoriteStore: favoriteStore,
                        navigationManager: navigationManager
                    )
                } label: {
                    Image(systemName: "gearshape")
                        .accessibilityLabel("Navigation Settings")
                }
                .buttonStyle(.borderless)

                Button("Discard Workout") {
                    guard let sessionID = manager.activeSessionID else { return }
                    requestDiscardConfirmation(for: sessionID)
                }
                .buttonStyle(.plain)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
                .disabled(manager.state == .ending)
                .accessibilityIdentifier("workout-discard")
            }
            .padding(.horizontal, 6)
        }
    }

    private func discardConfirmationView(sessionID: UUID) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "trash.fill")
                .font(.title2)
                .foregroundStyle(.red)

            Text(WorkoutDiscardDisclosureV1.title)
                .font(.headline)
                .multilineTextAlignment(.center)

            Text(WorkoutDiscardDisclosureV1.message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button(WorkoutDiscardDisclosureV1.confirmTitle, role: .destructive) {
                finishPrompt = nil
                guard manager.activeSessionID == sessionID else { return }
                manager.discard()
            }
            .tint(.red)

            Button(WorkoutDiscardDisclosureV1.cancelTitle, role: .cancel) {
                finishPrompt = nil
            }
        }
        .padding(.horizontal, 8)
    }

    private func requestDiscardConfirmation(for sessionID: UUID) {
        finishPrompt = nil
        DispatchQueue.main.async {
            guard manager.activeSessionID == sessionID else { return }
            finishPrompt = .discardConfirmation(sessionID: sessionID)
        }
    }

    @ViewBuilder
    private var stateHeader: some View {
        if let stateLabel {
            HStack(spacing: 5) {
                Circle()
                    .fill(stateColor)
                    .frame(width: 7, height: 7)
                Text(stateLabel)
                    .font(.caption.weight(.semibold))
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Workout \(stateLabel)")
        }
    }

    private func metric(
        title: LocalizedStringResource,
        value: String,
        unit: String,
        icon: String,
        color: Color
    ) -> some View {
        VStack(spacing: 2) {
            Label(String(localized: title), systemImage: icon)
                .font(.caption2)
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(value)
                .font(.system(.body, design: .rounded, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(unit)
                .font(.system(size: 8, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 5)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(String(localized: title)), \(value) \(unit)")
    }

    private func segmentToastView(
        _ segment: WorkoutCompletedSegmentV1
    ) -> some View {
        VStack(spacing: 2) {
            Label(
                "Segment \(segment.index)",
                systemImage: "flag.checkered"
            )
            .font(.caption.weight(.semibold))
            Text(segmentSummary(segment))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    private func segmentSummary(
        _ segment: WorkoutCompletedSegmentV1
    ) -> String {
        let duration = WorkoutValueFormatter.duration(segment.duration)
        guard let distance = segment.distanceMeters else {
            return duration
        }
        return "\(duration) · \(WorkoutValueFormatter.distance(distance)) \(WorkoutValueFormatter.distanceUnit(distance))"
    }

    private var columns: [GridItem] {
        [GridItem(.flexible()), GridItem(.flexible())]
    }

    private var heartRateZoneValue: String {
        if let native = manager.snapshot.nativeZones?.heartRate {
            return native.currentZone.map { "Z\($0)" } ?? "--"
        }
        guard let zone = manager.snapshot.currentHeartRateZone else {
            return "--"
        }
        return "Z\(zone)"
    }

    private var heartRateZoneUnit: String {
        if let native = manager.snapshot.nativeZones?.heartRate {
            return String(localized: "OF \(native.configuration.ranges.count)")
        }
        guard let count = manager.snapshot.heartRateZoneCount else {
            return String(localized: "ZONE")
        }
        return String(localized: "OF \(count)")
    }

    private var altitudeValue: String {
        guard let altitude = manager.snapshot.location?.altitude,
              altitude.isFinite else {
            return "--"
        }
        return String(format: "%.0f", altitude)
    }

    private var stateLabel: String? {
        switch manager.state {
        case .starting: String(localized: "STARTING")
        case .running: nil
        case .paused:
            manager.snapshot.pauseOrigin == .automatic
                ? String(localized: "AUTO-PAUSED")
                : String(localized: "PAUSED")
        case .ending: manager.isDiscarding ? String(localized: "DISCARDING") : String(localized: "SAVING")
        case .idle, .ended, .failed: String(localized: "WORKOUT")
        }
    }

    private func workoutTime(
        _ label: LocalizedStringResource,
        _ seconds: TimeInterval?
    ) -> some View {
        VStack(spacing: 1) {
            Text(WorkoutValueFormatter.duration(seconds))
                .font(
                    .system(
                        .body,
                        design: .rounded,
                        weight: .semibold
                    )
                )
                .monospacedDigit()
            Text(label)
                .font(.system(size: 8))
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(String(localized: label)) \(WorkoutValueFormatter.duration(seconds))"
        )
    }

    private var stateColor: Color {
        switch manager.state {
        case .paused: .orange
        case .ending: .blue
        case .starting: .yellow
        case .running: .green
        case .idle, .ended, .failed: .secondary
        }
    }

    private func finishErrorMessage(
        _ error: WatchWorkoutFinishRequestError
    ) -> String {
        switch error {
        case .persistenceFailed:
            String(localized: "Couldn’t end the ride. It’s still active—try again.")
        case .terminalErrorPersistenceFailed:
            String(localized: "Couldn’t preserve why this ride ended. Retry recovery.")
        case .saveFailed:
            String(localized: "Couldn’t save the ride yet. Retry safely.")
        case .reconciliationFailed:
            String(localized: "Couldn’t verify whether this ride was saved. Retry safely.")
        case .identityMetadataFailed:
            String(localized: "Couldn’t finish the ride safely yet. Retry recovery.")
        case .segmentConfirmationPending:
            String(localized: "A segment is still pending. Retry, or save now without guaranteeing it.")
        }
    }

    private func segmentErrorMessage(
        _ error: WatchWorkoutSegmentError
    ) -> String {
        switch error {
        case .unavailable:
            String(localized: "Resume the ride before marking a segment.")
        case .healthKitWriteFailed:
            String(localized: "Couldn’t mark that segment. The ride is still running.")
        case .confirmationPending:
            String(localized: "Still confirming that segment. You can pause or end the ride.")
        }
    }
}

private extension View {
    /// Stretches a control's label across the row and gives the three rows
    /// one height, so the Segment row does not resize when its number badge
    /// gives way to the pending spinner.
    func workoutControlRow() -> some View {
        frame(maxWidth: .infinity, minHeight: 25)
    }
}

private struct WatchSegmentNumberBadge: View {
    let number: UInt32

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(lineWidth: 2)
            Text("\(number)")
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(3)
        }
        .frame(width: 25, height: 25)
        .accessibilityHidden(true)
    }
}
