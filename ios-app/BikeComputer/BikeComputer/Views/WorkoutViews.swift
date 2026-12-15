import SwiftUI
import UIKit

private enum WorkoutStartAvailabilityAlert: String, Identifiable {
    case unsupported
    case activationFailed
    case noPairedWatch
    case continueOnWatch
    case healthAccessDenied
    case healthUnavailable

    var id: String { rawValue }

    var title: String {
        switch self {
        case .unsupported, .noPairedWatch:
            return String(localized: "Apple Watch Required")
        case .activationFailed:
            return String(localized: "Unable to Check Apple Watch")
        case .continueOnWatch:
            return String(localized: "Continue on Apple Watch")
        case .healthAccessDenied:
            return String(localized: "Health Access Needed")
        case .healthUnavailable:
            return String(localized: "Health Unavailable")
        }
    }

    var message: String {
        switch self {
        case .unsupported:
            return String(localized: "Starting a workout from iPhone requires iOS 17 or later and the Bicino app on Apple Watch.")
        case .activationFailed:
            return String(localized: "Bicino couldn’t check your Apple Watch. Make sure Bluetooth and Wi-Fi are on, then try again.")
        case .noPairedWatch:
            return String(localized: "You need the Bicino app on an Apple Watch to start tracking your workout. Pair an Apple Watch with this iPhone first.")
        case .continueOnWatch:
            return String(localized: "Finish Health setup in Bicino on your Watch.")
        case .healthAccessDenied:
            return String(localized: "On Apple Watch, open Settings › Health › Apps › Bicino and allow Workouts.")
        case .healthUnavailable:
            return String(localized: "Health isn’t available on this Apple Watch.")
        }
    }
}

struct WorkoutStartButton<Label: View>: View {
    @Environment(\.workoutSessionCoordinator) private var recordingCoordinator
    @ObservedObject var watchAvailability: WorkoutWatchAvailabilityMonitor
    let action: (UUID?) -> Void
    @ViewBuilder let label: () -> Label

    @State private var pendingStart = false
    @State private var presentedAlert: WorkoutStartAvailabilityAlert?
    @State private var recorderChoiceAnchor = UUID()

    var body: some View {
        if let recordingCoordinator {
            startButton.modifier(WorkoutRecorderChoicePopover(
                coordinator: recordingCoordinator, anchor: recorderChoiceAnchor
            ))
        } else {
            startButton
        }
    }

    private var startButton: some View {
        Button {
            requestStart()
        } label: {
            label()
        }
        .alert(item: $presentedAlert) { alert in
            availabilityAlert(alert)
        }
        .onChange(of: watchAvailability.availability) { availability in
            guard pendingStart else { return }
            handle(availability)
        }
        .onChange(of: watchAvailability.healthSetupSnapshot) { _ in
            refreshSetupAlert()
        }
    }

    private func requestStart() {
        if recordingCoordinator != nil {
            action(recorderChoiceAnchor)
        } else {
            handle(watchAvailability.availability)
        }
    }

    private func handle(_ availability: WorkoutWatchAvailabilityV1) {
        switch WorkoutStartAvailabilityPolicyV1.resolve(
            availability,
            healthSetup: watchAvailability.healthSetupSnapshot
        ) {
        case .waitForActivation:
            pendingStart = true
            watchAvailability.activate()
        case .attemptHealthKitLaunch:
            pendingStart = false
            action(nil)
        case .continueSetupOnWatch:
            pendingStart = false
            action(nil)
            presentedAlert = .continueOnWatch
        case .healthAccessDenied:
            pendingStart = false
            presentedAlert = .healthAccessDenied
        case .healthUnavailable:
            pendingStart = false
            presentedAlert = .healthUnavailable
        case .unsupported:
            pendingStart = false
            presentedAlert = .unsupported
        case .activationFailed:
            pendingStart = false
            presentedAlert = .activationFailed
        case .noPairedWatch:
            pendingStart = false
            presentedAlert = .noPairedWatch
        }
    }

    private func refreshSetupAlert() {
        guard presentedAlert == .continueOnWatch else { return }
        switch WorkoutStartAvailabilityPolicyV1.resolve(
            watchAvailability.availability,
            healthSetup: watchAvailability.healthSetupSnapshot
        ) {
        case .attemptHealthKitLaunch:
            presentedAlert = nil
        case .healthAccessDenied:
            presentedAlert = .healthAccessDenied
        case .healthUnavailable:
            presentedAlert = .healthUnavailable
        case .waitForActivation, .continueSetupOnWatch, .unsupported,
             .activationFailed, .noPairedWatch:
            break
        }
    }

    private func availabilityAlert(
        _ alert: WorkoutStartAvailabilityAlert
    ) -> Alert {
        if alert == .activationFailed {
            return Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                primaryButton: .default(Text("Try Again")) {
                    pendingStart = true
                    watchAvailability.activate()
                },
                secondaryButton: .cancel()
            )
        }
        if alert == .healthAccessDenied {
            return Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                primaryButton: .default(Text("Check Again")) {
                    action(nil)
                },
                secondaryButton: .cancel()
            )
        }
        return Alert(
            title: Text(alert.title),
            message: Text(alert.message),
            dismissButton: .default(Text("OK"))
        )
    }
}

private enum WorkoutFinishPrompt {
    case options(sessionID: UUID)
    case discardConfirmation(sessionID: UUID)

    var showsOptions: Bool {
        if case .options = self { return true }
        return false
    }

    var showsDiscardConfirmation: Bool {
        if case .discardConfirmation = self { return true }
        return false
    }
}

struct WorkoutFinishButton<Label: View>: View {
    @ObservedObject var store: WorkoutMetricsStore
    let onEndAndSave: () -> Void
    let onDiscard: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var finishPrompt: WorkoutFinishPrompt?

    var body: some View {
        Button(role: .destructive) {
            if let sessionID = store.presentation.sessionID {
                finishPrompt = .options(sessionID: sessionID)
            }
        } label: {
            label()
        }
        .background {
            finishPromptPresenter
        }
        .onChange(of: store.presentation.sessionID) { _ in
            finishPrompt = nil
        }
    }

    private var finishPromptPresenter: some View {
        Color.clear
            .tint(.accentColor)
            .confirmationDialog(
                "Finish this ride?",
                isPresented: finishOptionsPresented
            ) {
                if case .options(let sessionID) = finishPrompt {
                    Button("End and Save") {
                        finishPrompt = nil
                        guard store.presentation.sessionID == sessionID else { return }
                        onEndAndSave()
                    }
                    Button("Discard Workout", role: .destructive) {
                        requestDiscardConfirmation(for: sessionID)
                    }
                    Button("Keep Riding", role: .cancel) {
                        finishPrompt = nil
                    }
                }
            } message: {
                Text(store.recordingOwner == .iphone
                    ? "iPhone performs the save. This does not end or save any separate Apple Watch workout."
                    : "Apple Watch performs the save. If it is unreachable, the workout continues there.")
            }
            .alert(
                WorkoutDiscardDisclosureV1.title,
                isPresented: discardConfirmationPresented
            ) {
                if case .discardConfirmation(let sessionID) = finishPrompt {
                    Button(WorkoutDiscardDisclosureV1.cancelTitle, role: .cancel) {
                        WorkoutDiscardDisclosureV1.perform(
                            .cancel,
                            expectedSessionID: sessionID,
                            currentSessionID: store.presentation.sessionID,
                            discard: onDiscard
                        )
                    }
                    Button(
                        WorkoutDiscardDisclosureV1.confirmTitle,
                        role: .destructive
                    ) {
                        WorkoutDiscardDisclosureV1.perform(
                            .confirmDiscard,
                            expectedSessionID: sessionID,
                            currentSessionID: store.presentation.sessionID,
                            discard: onDiscard
                        )
                    }
                }
            } message: {
                Text(WorkoutDiscardDisclosureV1.message)
            }
    }

    private var finishOptionsPresented: Binding<Bool> {
        Binding(
            get: { finishPrompt?.showsOptions == true },
            set: { isPresented in
                if !isPresented, finishPrompt?.showsOptions == true {
                    finishPrompt = nil
                }
            }
        )
    }

    private var discardConfirmationPresented: Binding<Bool> {
        Binding(
            get: { finishPrompt?.showsDiscardConfirmation == true },
            set: { isPresented in
                if !isPresented,
                   finishPrompt?.showsDiscardConfirmation == true {
                    finishPrompt = nil
                }
            }
        )
    }

    private func requestDiscardConfirmation(for sessionID: UUID) {
        finishPrompt = nil
        DispatchQueue.main.async {
            guard store.presentation.sessionID == sessionID else { return }
            finishPrompt = .discardConfirmation(sessionID: sessionID)
        }
    }
}

struct WorkoutCompactCard: View {
    @ObservedObject var store: WorkoutMetricsStore
    @ObservedObject var watchAvailability: WorkoutWatchAvailabilityMonitor
    let onStart: (UUID?) -> Void
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: stateIcon)
                .font(.title3.weight(.semibold))
                .foregroundStyle(stateColor)
                .frame(width: 30)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                detail
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            action
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(stateColor.opacity(0.25), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.12), radius: 5, x: 0, y: 2)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var action: some View {
        switch store.presentation.connectionState {
        case .idle:
            WorkoutStartButton(
                watchAvailability: watchAvailability,
                action: onStart
            ) {
                Text("Start")
            }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Start outdoor cycling workout on Apple Watch")
        case .launchingWatch, .awaitingFirstSnapshot:
            ProgressView()
                .accessibilityLabel("Starting workout on Apple Watch")
        case .unsupported:
            EmptyView()
        case .failed:
            Button("Details", action: onOpen)
                .buttonStyle(.bordered)
        case .connected, .stale, .disconnected, .ended:
            Button(action: onOpen) {
                Image(systemName: "chevron.right")
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open workout dashboard")
        }
    }

    private var title: String {
        let presentation = store.presentation
        switch presentation.connectionState {
        case .unsupported:
            return String(localized: "Workout companion unavailable")
        case .idle:
            return String(localized: "Outdoor cycle")
        case .launchingWatch:
            return String(localized: "Starting on Apple Watch")
        case .awaitingFirstSnapshot:
            return store.recordingOwner == .iphone ? String(localized: "Starting on iPhone") : String(localized: "Connecting to Apple Watch")
        case .connected:
            if presentation.sessionState == .paused,
               presentation.snapshot.pauseOrigin == .automatic {
                return String(localized: "Auto-Paused")
            }
            return stateLabel(presentation.sessionState, owner: store.recordingOwner)
        case .stale:
            return String(localized: "Workout data delayed")
        case .disconnected:
            return String(localized: "Apple Watch disconnected")
        case .ended:
            return presentation.fitnessReconciliation != nil
                ? String(localized: "Saved in Fitness")
                : terminalTitle(presentation.finalSnapshot ?? presentation.snapshot, owner: store.recordingOwner)
        case .failed:
            return errorTitle(presentation.errorCode)
        }
    }

    @ViewBuilder
    private var detail: some View {
        let presentation = store.presentation
        switch presentation.connectionState {
        case .unsupported:
            Text("Requires iOS 17 and watchOS 10")
        case .idle:
            Text("Choose Apple Watch or iPhone to record")
        case .launchingWatch:
            Text("Keep your Watch unlocked")
        case .awaitingFirstSnapshot:
            Text("Waiting for live metrics")
        case .failed:
            Text(
                errorDetail(
                    for: store,
                    presentation.errorCode,
                    context: WorkoutErrorCopyV1.context(for: presentation)
                )
            )
        case .ended:
            Text(
                summaryDetail(
                    presentation.finalSnapshot ?? presentation.snapshot
                )
            )
        case .disconnected:
            if !presentation.isWorkoutActive {
                Text(
                    errorDetail(
                    for: store,
                        presentation.errorCode ?? .watchUnavailable,
                        context: WorkoutErrorCopyV1.context(for: presentation)
                    )
                )
            } else if let errorCode = presentation.errorCode {
                Text(
                    errorDetail(
                    for: store,
                        errorCode,
                        context: WorkoutErrorCopyV1.context(for: presentation)
                    )
                )
            } else {
                liveDetail(presentation.snapshot)
            }
        case .connected, .stale:
            if let errorCode = presentation.errorCode {
                Text(
                    errorDetail(
                    for: store,
                        errorCode,
                        context: WorkoutErrorCopyV1.context(for: presentation)
                    )
                )
            } else {
                liveDetail(presentation.snapshot)
            }
        }
    }

    private var stateIcon: String {
        switch store.presentation.connectionState {
        case .idle: return "figure.outdoor.cycle"
        case .launchingWatch, .awaitingFirstSnapshot: return "applewatch.radiowaves.left.and.right"
        case .connected: return "heart.fill"
        case .stale: return "clock.badge.exclamationmark"
        case .disconnected: return "applewatch.slash"
        case .ended: return "checkmark.circle.fill"
        case .failed, .unsupported: return "exclamationmark.triangle.fill"
        }
    }

    private var stateColor: Color {
        switch store.presentation.connectionState {
        case .connected: return .green
        case .stale, .launchingWatch, .awaitingFirstSnapshot: return .orange
        case .failed, .disconnected, .unsupported: return .red
        case .ended: return .blue
        case .idle: return .accentColor
        }
    }

    private func liveDetail(_ snapshot: WorkoutSnapshotV1) -> some View {
        let elapsed = WorkoutValueFormatter.duration(
            snapshot.wallElapsedTime?.value ?? snapshot.elapsedTime?.value
        )
        let moving = WorkoutValueFormatter.duration(snapshot.elapsedTime?.value)
        let heart = WorkoutValueFormatter.heartRate(snapshot.currentHeartRate?.value)
        let speed = WorkoutValueFormatter.speed(snapshot.currentSpeed?.value)
        return HStack(spacing: 3) {
            Text(elapsed)
            if snapshot.wallElapsedTime != nil {
                Text("elapsed")
                Text("•")
                Text(moving)
                Text("moving")
            }
            Text("•")
            Text(heart)
            if heart != "--" {
                Image(systemName: "heart.fill")
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
            }
            Text("•")
            Text(speed)
            Text("KM/H")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Elapsed \(elapsed), moving \(moving), heart rate \(heart) beats per minute, speed \(speed) kilometers per hour"
        )
    }

    private func summaryDetail(_ snapshot: WorkoutSnapshotV1) -> String {
        let elapsed = WorkoutValueFormatter.duration(snapshot.elapsedTime?.value)
        let distance = WorkoutValueFormatter.distance(snapshot.cyclingDistance?.value)
        let unit = WorkoutValueFormatter.distanceUnit(snapshot.cyclingDistance?.value)
        let prefix: String
        switch snapshot.terminalOutcome {
        case .saved:
            if store.presentation.fitnessReconciliation != nil {
                return "\(elapsed)  •  \(distance) \(unit)"
            }
            prefix = String(localized: "Saved by \(store.recordingOwner.displayName)")
        case .discarded:
            prefix = String(localized: "Not saved to Health")
        case nil:
            prefix = String(localized: "Finished on \(store.recordingOwner.displayName)")
        }
        return "\(prefix)  •  \(elapsed)  •  \(distance) \(unit)"
    }
}

struct WorkoutDashboardView: View {
    @Environment(\.workoutSessionCoordinator) private var recordingCoordinator
    @ObservedObject var store: WorkoutMetricsStore
    @ObservedObject var watchAvailability: WorkoutWatchAvailabilityMonitor
    let onStart: (UUID?) -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onMarkSegment: () -> Void
    let onEndAndSave: () -> Void
    let onDone: () -> Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var segmentToast: WorkoutCompletedSegmentV1?
    @State private var observedSegmentIndex: UInt32?

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    if let recordingCoordinator,
                       recordingCoordinator.record?.owner == .watch,
                       recordingCoordinator.record?.phase == .unresolved {
                        WorkoutRecordingStatusView(coordinator: recordingCoordinator, store: store)
                    } else {
                        connectionBanner
                        if let recordingCoordinator,
                           recordingCoordinator.record?.phase != .finished {
                            WorkoutRecordingStatusView(coordinator: recordingCoordinator, store: store)
                        }

                        if store.recordingOwner == .watch, store.presentation.waitingForWatchStart {
                            Text("Waiting for the first verified Watch snapshot before workout controls become available.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        } else if store.presentation.connectionState == .idle {
                            idleContent
                        } else if store.presentation.connectionState == .unsupported {
                            unavailableContent
                        } else {
                            liveOrSummaryContent
                        }
                    }
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Workout")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .overlay(alignment: .top) {
            if let segmentToast {
                segmentToastView(segmentToast)
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .onAppear {
            observedSegmentIndex = currentCompletedSegment?.index
        }
        .onChange(of: currentCompletedSegment?.index) { index in
            let previousIndex = observedSegmentIndex
            observedSegmentIndex = index
            guard scenePhase == .active,
                  let index,
                  index != previousIndex,
                  store.presentation.isWorkoutActive,
                  let segment = currentCompletedSegment else { return }
            UINotificationFeedbackGenerator()
                .notificationOccurred(.success)
            withAnimation {
                segmentToast = segment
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

    private var currentCompletedSegment: WorkoutCompletedSegmentV1? {
        (store.presentation.finalSnapshot ?? store.presentation.snapshot)
            .lastCompletedSegment
    }

    private var currentSegmentNumber: UInt32 {
        (store.presentation.finalSnapshot ?? store.presentation.snapshot)
            .currentSegmentIndex
    }

    @ViewBuilder
    private var connectionBanner: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            HStack(spacing: 10) {
                connectionIndicator
                VStack(alignment: .leading, spacing: 2) {
                    Text(connectionLabel)
                        .font(.subheadline.weight(.semibold))
                    if let age = store.presentation.captureAge(at: context.date) {
                        Text(captureAgeLabel(age))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding(12)
            .background(.background, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    @ViewBuilder
    private var connectionIndicator: some View {
        if store.presentation.connectionState == .ended {
            Image(
                systemName: store.recordingOwner == .watch
                    ? "applewatch"
                    : "iphone"
            )
            .font(.body.weight(.semibold))
            .frame(width: 18)
            .accessibilityHidden(true)
        } else {
            Circle()
                .fill(connectionColor)
                .frame(width: 9, height: 9)
                .frame(width: 18)
                .accessibilityHidden(true)
        }
    }

    private var idleContent: some View {
        VStack(spacing: 14) {
            Image(systemName: "figure.outdoor.cycle")
                .font(.system(size: 44))
                .foregroundStyle(Color.accentColor)
            Text("Record with Apple Watch, or use iPhone on iOS 26 or later. One recorder is selected for the entire ride and saves it to Health.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            WorkoutStartButton(
                watchAvailability: watchAvailability,
                action: onStart
            ) {
                Text("Start Workout")
            }
                .buttonStyle(.borderedProminent)
        }
        .padding(.vertical, 24)
    }

    private var unavailableContent: some View {
        VStack(spacing: 12) {
            Image(systemName: "applewatch.slash")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("Workout mirroring requires iOS 17 or later and watchOS 10 or later.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 24)
    }

    private var liveOrSummaryContent: some View {
        let snapshot = store.presentation.finalSnapshot
            ?? store.presentation.snapshot
        return VStack(spacing: 16) {
            if store.presentation.connectionState == .failed,
               !store.presentation.isWorkoutActive {
                if let errorCode = store.presentation.errorCode {
                    errorBanner(errorCode)
                }
                controls
            } else {
                if let errorCode = store.presentation.errorCode {
                    errorBanner(errorCode)
                }

                HStack(spacing: 24) {
                    workoutTime(
                        "Elapsed",
                        snapshot.wallElapsedTime?.value
                            ?? snapshot.elapsedTime?.value
                    )
                    if snapshot.wallElapsedTime != nil {
                        workoutTime("Moving", snapshot.elapsedTime?.value)
                    }
                }

                if let continuation = recordingCoordinator?.rideContinuationSummary {
                    WorkoutRideContinuationSummaryView(summary: continuation)
                }

                if snapshot.lastCompletedSegment != nil,
                   store.presentation.isWorkoutActive {
                    HStack(spacing: 7) {
                        WorkoutSegmentNumberBadge(
                            number: snapshot.currentSegmentIndex,
                            diameter: 22
                        )
                        Text("Segment \(snapshot.currentSegmentIndex) in progress")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                }

                if let native = snapshot.nativeZones?.heartRate {
                    WorkoutNativeZoneCard(
                        group: native,
                        showCurrent: store.presentation.connectionState == .connected
                    )
                } else {
                    HeartRateZoneStrip(
                        currentZone: snapshot.currentHeartRateZone
                    )
                    .padding(12)
                    .background(.background, in: RoundedRectangle(cornerRadius: 14))
                }
                if let native = snapshot.nativeZones?.cyclingPower {
                    WorkoutNativeZoneCard(
                        group: native,
                        showCurrent: store.presentation.connectionState == .connected
                    )
                }
                if snapshot.nativeZones != nil {
                    Text("Compatible Bicino firmware shows these HealthKit zones. Older firmware continues to use the app’s five-zone fallback.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                LazyVGrid(columns: columns, spacing: 12) {
                    metric(
                        "Heart Rate",
                        WorkoutValueFormatter.heartRate(snapshot.currentHeartRate?.value),
                        "",
                        "heart.fill",
                        .red,
                        valueSymbol: "heart.fill",
                        accessibilityUnit: "beats per minute"
                    )
                    metric(
                        "Speed",
                        WorkoutValueFormatter.speed(snapshot.currentSpeed?.value),
                        "KM/H",
                        "speedometer",
                        .cyan,
                        source: sourceLabel(snapshot.currentSpeed?.source)
                    )
                    metric(
                        "Distance",
                        WorkoutValueFormatter.distance(snapshot.cyclingDistance?.value),
                        WorkoutValueFormatter.distanceUnit(snapshot.cyclingDistance?.value),
                        "point.topleft.down.to.point.bottomright.curvepath",
                        .green
                    )
                    metric(
                        "Energy",
                        WorkoutValueFormatter.energy(snapshot.activeEnergy?.value),
                        "KCAL",
                        "flame.fill",
                        .orange
                    )
                    metric(
                        "Power",
                        WorkoutValueFormatter.whole(snapshot.cyclingPower?.value),
                        "W",
                        "bolt.fill",
                        .yellow
                    )
                    metric(
                        "Cadence",
                        WorkoutValueFormatter.whole(snapshot.cyclingCadence?.value),
                        "RPM",
                        "arrow.triangle.2.circlepath",
                        .mint
                    )
                    metric(
                        "Average HR",
                        WorkoutValueFormatter.heartRate(snapshot.averageHeartRate?.value),
                        "BPM",
                        "heart.text.square",
                        .red.opacity(0.8)
                    )
                    metric(
                        "Average Speed",
                        WorkoutValueFormatter.averageSpeed(
                            distanceMeters: snapshot.cyclingDistance?.value,
                            elapsedSeconds: snapshot.elapsedTime?.value
                        ),
                        "KM/H",
                        "speedometer",
                        .cyan.opacity(0.8)
                    )
                    metric(
                        "Altitude",
                        altitudeValue(snapshot.location?.altitude),
                        "M",
                        "mountain.2.fill",
                        .indigo
                    )
                }

                if store.presentation.connectionState == .ended {
                    if snapshot.nativeZones?.heartRate == nil {
                        HeartRateZoneBreakdown(
                            durations: snapshot.heartRateZoneDurations
                        )
                    }
                }

                controls

                Text("Workout controls are separate from navigation. Ending either one does not end the other.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private func workoutTime(
        _ label: LocalizedStringResource,
        _ seconds: TimeInterval?
    ) -> some View {
        let label = String(localized: label)
        return VStack(spacing: 2) {
            Text(WorkoutValueFormatter.duration(seconds))
                .font(
                    .system(
                        size: 36,
                        weight: .semibold,
                        design: .rounded
                    )
                )
                .monospacedDigit()
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(label) \(WorkoutValueFormatter.duration(seconds))"
        )
    }

    @ViewBuilder
    private var controls: some View {
        let presentation = store.presentation
        if presentation.connectionState == .ended {
            if presentation.pendingControl == .endAndSave
                || presentation.pendingControl == .discard {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Confirming the finish choice with \(store.recordingOwner.displayName)…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            } else if store.canResetTerminalPresentation {
                Button("Done") {
                    if onDone() {
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
            } else {
                VStack(spacing: 8) {
                    ProgressView()
                    Text(presentation.awaitingReplacementMirror
                        ? "Connecting to a Watch workout…"
                        : "Waiting for the final saved or discarded result from \(store.recordingOwner.displayName)…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
        } else if presentation.connectionState == .failed,
                  !presentation.isWorkoutActive {
            VStack(spacing: 10) {
                if presentation.errorCode == .setupRequired
                    || presentation.errorCode == .authorizationDenied {
                    Text(store.recordingOwner == .iphone
                        ? "Allow Workouts for Bicino in Health on iPhone."
                        : "Open Bicino on Apple Watch and set up Health.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                WorkoutStartButton(
                    watchAvailability: watchAvailability,
                    action: onStart
                ) {
                    Text("Try Again")
                }
                    .buttonStyle(.bordered)
            }
        } else if presentation.connectionState == .disconnected,
                  presentation.isWorkoutActive {
            Text("Workout controls return when Apple Watch reconnects. The current workout continues on Watch.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        } else if presentation.connectionState == .disconnected {
            VStack(spacing: 10) {
                Text("No verified workout state was received. Check Bicino on Apple Watch; if no ride is active there, try again.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                WorkoutStartButton(
                    watchAvailability: watchAvailability,
                    action: onStart
                ) {
                    Text("Try Again")
                }
                    .buttonStyle(.bordered)
            }
        } else if presentation.isWorkoutActive,
                  presentation.sessionID == nil {
            Text("Waiting for the first verified Watch snapshot before workout controls become available.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        } else if presentation.isWorkoutActive {
            if !store.supportsSegmentMarking {
                Text("Update Bicino on Apple Watch to mark segments from iPhone.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 12) {
                Button(action: onMarkSegment) {
                    HStack(spacing: 6) {
                        WorkoutSegmentNumberBadge(
                            number: currentSegmentNumber,
                            diameter: 22
                        )
                        Text("Segment")
                    }
                }
                .tint(.green)
                .disabled(
                    presentation.sessionState != .running
                        || presentation.pendingControl != nil
                        || !store.supportsSegmentMarking
                        || store.isSegmentConfirmationPending
                )
                .accessibilityLabel("Mark workout segment")
                .accessibilityValue(
                    "Current segment \(currentSegmentNumber)"
                )

                if presentation.sessionState == .paused {
                    Button(action: onResume) {
                        Label("Resume", systemImage: "play.fill")
                    }
                    .tint(.green)
                    .disabled(
                        presentation.pendingControl != nil
                            && presentation.pendingControl != .markSegment
                    )
                } else {
                    Button(action: onPause) {
                        Label("Pause", systemImage: "pause.fill")
                    }
                    .tint(.orange)
                    .disabled(
                        presentation.sessionState != .running
                            || (presentation.pendingControl != nil
                                && presentation.pendingControl
                                    != .markSegment)
                    )
                }

                Button(action: onEndAndSave) {
                    Label("End", systemImage: "stop.fill")
                }
                .tint(.red)
                .disabled(
                    presentation.sessionState == .ending
                        || (presentation.pendingControl != nil
                            && presentation.pendingControl != .markSegment)
                )
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func segmentToastView(
        _ segment: WorkoutCompletedSegmentV1
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "flag.checkered")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Segment \(segment.index)")
                    .font(.subheadline.weight(.semibold))
                Text(segmentSummary(segment))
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

    private func segmentSummary(
        _ segment: WorkoutCompletedSegmentV1
    ) -> String {
        let duration = WorkoutValueFormatter.duration(segment.duration)
        guard let distance = segment.distanceMeters else {
            return duration
        }
        return "\(duration)  •  \(WorkoutValueFormatter.distance(distance)) \(WorkoutValueFormatter.distanceUnit(distance))"
    }

    private func metric(
        _ title: LocalizedStringResource,
        _ value: String,
        _ unit: String,
        _ icon: String,
        _ color: Color,
        source: String? = nil,
        valueSymbol: String? = nil,
        accessibilityUnit: LocalizedStringResource? = nil
    ) -> some View {
        let title = String(localized: title)
        let accessibilityUnit = accessibilityUnit.map { String(localized: $0) }
        return VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                if let valueSymbol {
                    Image(systemName: valueSymbol)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                } else {
                    Text(unit)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            if let source {
                Text(source)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(title), \(value) \(accessibilityUnit ?? unit)"
        )
    }

    private func errorBanner(_ code: WorkoutSafeErrorCodeV1) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(
                errorDetail(
                    for: store,
                    code,
                    context: WorkoutErrorCopyV1.context(
                        for: store.presentation
                    )
                )
            )
                .font(.subheadline)
            Spacer()
        }
        .padding(12)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
    }

    private var columns: [GridItem] {
        [GridItem(.flexible()), GridItem(.flexible())]
    }

    private var connectionLabel: String {
        switch store.presentation.connectionState {
        case .unsupported: return String(localized: "Unavailable")
        case .idle: return String(localized: "Ready")
        case .launchingWatch: return String(localized: "Starting on Apple Watch")
        case .awaitingFirstSnapshot: return String(localized: "Waiting for \(store.recordingOwner.displayName) metrics")
        case .connected: return stateLabel(store.presentation.sessionState, owner: store.recordingOwner)
        case .stale: return String(localized: "Delayed data")
        case .disconnected:
            return store.presentation.isWorkoutActive
                ? String(localized: "Watch disconnected — workout continues")
                : String(localized: "Watch disconnected — verify workout on Watch")
        case .ended:
            return store.presentation.fitnessReconciliation != nil
                ? String(localized: "Saved in Fitness")
                : terminalTitle(
                    store.presentation.finalSnapshot ?? store.presentation.snapshot,
                    owner: store.recordingOwner
                )
        case .failed: return errorTitle(store.presentation.errorCode)
        }
    }

    private var connectionColor: Color {
        switch store.presentation.connectionState {
        case .connected: return .green
        case .launchingWatch, .awaitingFirstSnapshot, .stale: return .orange
        case .disconnected, .failed, .unsupported: return .red
        case .ended: return .blue
        case .idle: return .secondary
        }
    }

    private func captureAgeLabel(_ age: TimeInterval) -> String {
        if age < 1 { return String(localized: "Captured now") }
        return String(localized: "Captured \(Int(age.rounded(.down)))s ago")
    }

    private func altitudeValue(_ altitude: Double?) -> String {
        guard let altitude, altitude.isFinite else { return "--" }
        return String(format: "%.0f", altitude)
    }

    private func sourceLabel(_ source: WorkoutMetricSourceV1?) -> String? {
        switch source {
        case .pairedCyclingSensor: return String(localized: "Cycling sensor")
        case .watchLocation: return String(localized: "Watch GPS")
        case .healthKit: return "HealthKit"
        case .watchRoute: return String(localized: "Watch route")
        case .iPhoneLocation: return String(localized: "iPhone GPS")
        case .iPhoneNavigation: return String(localized: "Navigation")
        case .unknown: return String(localized: "Unknown source")
        case nil: return nil
        }
    }
}

struct WorkoutSegmentNumberBadge: View {
    let number: UInt32
    let diameter: CGFloat
    var lineWidth: CGFloat = 2

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(lineWidth: lineWidth)
            Text("\(number)")
                .font(
                    .system(
                        size: diameter * 0.56,
                        weight: .bold,
                        design: .rounded
                    )
                )
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(diameter * 0.12)
        }
        .frame(width: diameter, height: diameter)
        .accessibilityHidden(true)
    }
}

private func stateLabel(_ state: WorkoutSessionStateV1, owner: WorkoutRecordingOwner = .watch) -> String {
    switch state {
    case .idle: return String(localized: "Ready")
    case .starting: return String(localized: "Starting")
    case .running: return String(localized: "Live workout")
    case .paused: return String(localized: "Workout paused")
    case .ending: return String(localized: "Finishing on \(owner.displayName)")
    case .ended: return String(localized: "Ride finished")
    case .failed: return String(localized: "Workout failed")
    }
}

private func terminalTitle(_ snapshot: WorkoutSnapshotV1, owner: WorkoutRecordingOwner = .watch) -> String {
    switch snapshot.terminalOutcome {
    case .saved: return String(localized: "Workout saved on \(owner.displayName)")
    case .discarded: return String(localized: "Workout discarded")
    case nil: return String(localized: "Ride finished on \(owner.displayName)")
    }
}

private func errorTitle(_ code: WorkoutSafeErrorCodeV1?) -> String {
    WorkoutErrorCopyV1.title(code)
}

@MainActor
private func errorDetail(
    for store: WorkoutMetricsStore,
    _ code: WorkoutSafeErrorCodeV1?,
    context: WorkoutErrorCopyContextV1 = .general
) -> String {
    if store.recordingOwner == .iphone {
        return store.recordingMessage ?? String(localized: "The iPhone recording needs attention. Review its current state before trying another action.")
    }
    return WorkoutErrorCopyV1.detail(code, context: context)
}
