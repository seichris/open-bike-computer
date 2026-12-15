//
//  NavigationDetailsView.swift
//  BikeComputer
//
//  Navigation instruction display view
//

import SwiftUI
import CoreLocation

struct NavigationDetailsView: View {
    let iconID: Int
    let distanceToManeuver: Int
    let instruction: String
    let isCompact: Bool
    
    init(iconID: Int, distanceToManeuver: Int, instruction: String, isCompact: Bool = false) {
        self.iconID = iconID
        self.distanceToManeuver = distanceToManeuver
        self.instruction = instruction
        self.isCompact = isCompact
    }
    
    var body: some View {
        VStack(spacing: isCompact ? 15 : 20) {
            // Arrow Icon
            Image(systemName: NavigationIcon.icon(for: iconID))
                .font(.system(size: isCompact ? 60 : 80))
                .foregroundColor(.blue)
            
            // Distance
            Text("\(distanceToManeuver)")
                .font(.system(size: isCompact ? 56 : 72, weight: .bold, design: .rounded))
                .foregroundColor(.primary)
            
            Text("meters")
                .font(isCompact ? .title3 : .title2)
                .foregroundColor(.secondary)
            
            // Instruction
            Text(instruction)
                .font(isCompact ? .title3 : .title2)
                .fontWeight(.medium)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
                .lineLimit(isCompact ? 2 : nil)
        }
    }
}

struct MapNavigationInstructionCard: View {
    let iconID: Int
    let distanceToManeuver: Int
    let instruction: String
    let onStopNavigation: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 14) {
                ZStack {
                    Circle()
                        .fill(Color.blue)
                        .frame(width: 48, height: 48)

                    Image(systemName: NavigationIcon.icon(for: iconID))
                        .font(.system(size: 24, weight: .bold))
                        .foregroundColor(.white)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(formattedDistance)
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .foregroundColor(.primary)

                    Text(instruction)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundColor(.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Button(action: onStopNavigation) {
                    Text("End")
                        .font(.headline)
                        .foregroundColor(.red)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("End navigation")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .frame(maxWidth: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 18, x: 0, y: 8)
    }

    private var formattedDistance: String {
        if distanceToManeuver >= 1000 {
            return String(format: "%.1f km", Double(distanceToManeuver) / 1000)
        }

        return "\(distanceToManeuver) m"
    }
}

struct NavigationInstructionBanner: View {
    let iconID: Int
    let distanceToManeuver: Int
    let instruction: String
    let isCompactHeight: Bool

    init(
        iconID: Int,
        distanceToManeuver: Int,
        instruction: String,
        isCompactHeight: Bool = false
    ) {
        self.iconID = iconID
        self.distanceToManeuver = distanceToManeuver
        self.instruction = instruction
        self.isCompactHeight = isCompactHeight
    }

    var body: some View {
        HStack(alignment: .center, spacing: isCompactHeight ? 10 : 18) {
            Image(systemName: NavigationIcon.icon(for: iconID))
                .font(.system(size: isCompactHeight ? 34 : 58, weight: .bold))
                .foregroundColor(.white)
                .frame(
                    width: isCompactHeight ? 42 : 70,
                    height: isCompactHeight ? 42 : 70
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: isCompactHeight ? 2 : 6) {
                Text(formattedDistance)
                    .font(.system(
                        size: isCompactHeight ? 24 : 38,
                        weight: .bold,
                        design: .rounded
                    ))
                    .foregroundColor(.white)
                    .minimumScaleFactor(0.78)

                Text(instruction)
                    .font(.system(
                        size: isCompactHeight ? 17 : 28,
                        weight: .semibold,
                        design: .rounded
                    ))
                    .foregroundColor(.white.opacity(0.72))
                    .multilineTextAlignment(.leading)
                    .lineLimit(isCompactHeight ? 2 : nil)
                    .minimumScaleFactor(0.72)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .layoutPriority(1)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, isCompactHeight ? 14 : 24)
        .padding(.vertical, isCompactHeight ? 8 : 18)
        .background(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(Color.black.opacity(0.66))
        )
        .shadow(color: .black.opacity(0.18), radius: 18, x: 0, y: 8)
        .accessibilityElement(children: .combine)
    }

    private var formattedDistance: String {
        NavigationFormatters.distance(distanceToManeuver)
    }
}

struct RideMetricsPanel: View {
    @ObservedObject var coordinator: BikeComputerCoordinator
    @ObservedObject var workoutStore: WorkoutMetricsStore
    @ObservedObject var watchAvailability: WorkoutWatchAvailabilityMonitor
    @ObservedObject var recordingCoordinator: WorkoutSessionCoordinator
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let isCompactHeight: Bool
    let onStopNavigation: () -> Void
    let onStartWorkout: (UUID?) -> Void
    let onMarkSegment: () -> Void
    let onPauseWorkout: () -> Void
    let onResumeWorkout: () -> Void
    let onEndAndSaveWorkout: () -> Void
    let enabledSensorCapabilities: CyclingSensorCapabilities
    let sensorPrompt: CyclingSensorPrompt?
    let onOpenSensorSettings: () -> Void
    let onDismissSensorPrompt: () -> Void
    let isSheetExpanded: Bool?

    private var isNavigating: Bool {
        coordinator.isNavigating
    }

    private var arrivalDate: Date? {
        coordinator.expectedArrivalDate
    }

    private var remainingTime: TimeInterval? {
        coordinator.routeRemainingTime
    }

    private var remainingDistance: CLLocationDistance? {
        coordinator.routeRemainingDistance
    }

    var body: some View {
        if let isSheetExpanded {
            sheetBody(isExpanded: isSheetExpanded)
        } else {
            overlayBody
        }
    }

    private var overlayBody: some View {
        Group {
            if isCompactHeight && dynamicTypeSize.isAccessibilitySize {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 8) {
                        metricContent
                            .padding(.vertical, 4)
                        controls
                            .padding(.top, 2)
                            .padding(.horizontal, 10)
                            .padding(.bottom, 8)
                    }
                    .padding(.top, 8)
                }
            } else {
                VStack(spacing: isCompactHeight ? 8 : 12) {
                    if isCompactHeight {
                        ScrollView(.vertical, showsIndicators: true) {
                            metricContent
                                .padding(.vertical, 4)
                        }
                        .frame(maxHeight: 140)
                    } else {
                        metricContent
                    }

                    controls
                        .padding(.top, 2)
                        .padding(.horizontal, isCompactHeight ? 10 : 18)
                        .padding(.bottom, isCompactHeight ? 8 : 14)
                }
                .padding(.top, isCompactHeight ? 8 : 18)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(maxHeight: isCompactHeight ? 215 : nil)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 32, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 32, style: .continuous)
                .stroke(Color.white.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 18, x: 0, y: 8)
    }

    private func sheetBody(isExpanded: Bool) -> some View {
        VStack(spacing: 0) {
            if isExpanded {
                ScrollView(.vertical, showsIndicators: true) {
                    expandedMetricContent
                        .padding(.horizontal, 20)
                        .padding(.top, 28)
                        .padding(.bottom, 24)
                }
                .frame(maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    compactSheetMetricContent
                        .padding(.horizontal, 12)
                        .padding(.top, 24)
                        .padding(.bottom, 8)
                }
                .frame(maxHeight: .infinity)
            }

            if let sensorPrompt {
                ActionStatusChip(
                    title: sensorPrompt.title,
                    subtitle: sensorPrompt.actionTitle,
                    systemImage: "dot.radiowaves.left.and.right",
                    onDismiss: onDismissSensorPrompt,
                    action: onOpenSensorSettings
                )
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .accessibilityIdentifier("cyclingSensorPrompt")
            }

            Divider()

            controls
                .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 14 : 20)
                .padding(.top, 12)
                .padding(.bottom, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("rideMetricsSheet")
    }

    @ViewBuilder
    private var compactSheetMetricContent: some View {
        if workoutStore.presentation.isWorkoutActive {
            workoutStatusBanner
            if !waitingForWatchStart { workoutMetrics }
        }

        if isNavigating {
            navigationMetrics
        }
    }

    private var expandedMetricContent: some View {
        VStack(alignment: .leading, spacing: 28) {
            if workoutStore.presentation.isWorkoutActive {
                VStack(alignment: .leading, spacing: 14) {
                    sheetSectionTitle("Workout", systemImage: "figure.outdoor.cycle")
                    workoutStatusBanner
                    if !waitingForWatchStart { expandedWorkoutMetrics }
                }
            }

            if isNavigating {
                VStack(alignment: .leading, spacing: 14) {
                    sheetSectionTitle("Navigation", systemImage: "location.fill")
                    expandedNavigationMetrics
                }
            }

            if isNavigating, let elevation = coordinator.navigationElevation {
                VStack(alignment: .leading, spacing: 14) {
                    sheetSectionTitle("Elevation", systemImage: "mountain.2")
                    NavigationElevationSection(
                        presentation: elevation,
                        onRetry: coordinator.retryNavigationElevation
                    )
                    .padding(.horizontal, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sheetSectionTitle(
        _ title: LocalizedStringKey,
        systemImage: String
    ) -> some View {
        Label(title, systemImage: systemImage)
            .font(.title3.weight(.semibold))
            .foregroundColor(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var metricContent: some View {
        if workoutStore.presentation.isWorkoutActive {
            workoutStatusBanner
            if !waitingForWatchStart { workoutMetrics }
        }

        if isNavigating {
            navigationMetrics
        }
    }

    private var navigationMetrics: some View {
        HStack(alignment: .center, spacing: 0) {
            NavigationMetricColumn(value: formattedArrival, label: String(localized: "arrival"))
            NavigationMetricColumn(value: formattedTime, label: timeUnit)
            NavigationMetricColumn(value: formattedDistance, label: distanceUnit)
        }
        .padding(.horizontal, 12)
    }

    private var expandedNavigationMetrics: some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: 24),
                GridItem(.flexible(), spacing: 24),
            ],
            spacing: 26
        ) {
            NavigationMetricColumn(
                value: formattedArrival,
                label: String(localized: "arrival"),
                isExpanded: true
            )
            NavigationMetricColumn(
                value: formattedTime,
                label: timeUnit,
                isExpanded: true
            )
            NavigationMetricColumn(
                value: formattedDistance,
                label: distanceUnit,
                isExpanded: true
            )
        }
        .padding(.horizontal, 8)
    }

    @ViewBuilder
    private var workoutZoneViews: some View {
        let native = workoutStore.presentation.snapshot.nativeZones
        if let heartRate = native?.heartRate {
            WorkoutNativeZoneCard(
                group: heartRate, showCurrent: !suppressInstantaneousMetrics
            )
        } else {
            HeartRateZoneStrip(currentZone: displayedHeartRateZone)
        }
        if let power = native?.cyclingPower {
            WorkoutNativeZoneCard(
                group: power, showCurrent: !suppressInstantaneousMetrics
            )
        }
    }

    private var workoutMetrics: some View {
        VStack(spacing: 12) {
            workoutZoneViews
                .padding(.horizontal, 8)

            workoutMetricGrid(
                metrics: workoutMetricValues,
                columnCount: 3,
                isExpanded: false
            )
        }
    }

    private var expandedWorkoutMetrics: some View {
        let metrics = workoutMetricValues
        return VStack(spacing: 32) {
            if let speed = metrics.first(where: { $0.id == "speed" }) {
                RideMetricColumn(
                    value: speed.value,
                    unit: speed.unit,
                    valueSymbol: speed.valueSymbol,
                    accessibilityUnit: speed.accessibilityUnit,
                    label: speed.label,
                    isExpanded: true,
                    isHero: true,
                    showsLabel: false
                )
                .frame(maxWidth: .infinity)
            }

            workoutZoneViews

            workoutMetricGrid(
                metrics: expandedWorkoutMetricValues(from: metrics),
                columnCount: 2,
                isExpanded: true
            )
        }
    }

    private func expandedWorkoutMetricValues(
        from metrics: [RideMetric]
    ) -> [RideMetric] {
        var expandedMetrics = [RideMetric]()
        if let heartRate = metrics.first(where: { $0.id == "heart rate" }) {
            expandedMetrics.append(heartRate)
        }
        expandedMetrics.append(
            RideMetric(
                value: WorkoutValueFormatter.duration(
                    displayedHeartRateZoneElapsedTime
                ),
                showsHeartInLabel: true,
                label: "time in zone"
            )
        )
        let snapshot = workoutStore.presentation.snapshot
        expandedMetrics.append(
            RideMetric(
                value: WorkoutValueFormatter.heartRate(
                    snapshot.averageHeartRate?.value
                ),
                unit: "BPM",
                label: "average heart rate"
            )
        )
        expandedMetrics.append(
            RideMetric(
                value: WorkoutValueFormatter.averageSpeed(
                    distanceMeters: snapshot.cyclingDistance?.value,
                    elapsedSeconds: snapshot.elapsedTime?.value
                ),
                unit: "km/h",
                label: "average speed"
            )
        )
        expandedMetrics.append(contentsOf: metrics.filter {
            $0.id != "speed" && $0.id != "heart rate"
        })
        return expandedMetrics
    }

    private var workoutMetricValues: [RideMetric] {
        let snapshot = workoutStore.presentation.snapshot
        let suppressInstantaneous = suppressInstantaneousMetrics
        let tilePolicy = WorkoutMetricTilePolicy(
            enabledSensorCapabilities: enabledSensorCapabilities
        )
        var metrics = [
            RideMetric(
                value: WorkoutValueFormatter.duration(snapshot.elapsedTime?.value),
                label: "workout time"
            ),
        ]

        if tilePolicy.showsCadence {
            metrics.append(
                RideMetric(
                    value: WorkoutValueFormatter.whole(
                        suppressInstantaneous
                            ? nil
                            : snapshot.cyclingCadence?.value
                    ),
                    unit: "rpm",
                    label: "cadence"
                )
            )
        }

        if tilePolicy.showsPower {
            metrics.append(
                RideMetric(
                    value: WorkoutValueFormatter.whole(
                        suppressInstantaneous
                            ? nil
                            : snapshot.cyclingPower?.value
                    ),
                    unit: "W",
                    label: "power"
                )
            )
        }

        metrics.append(contentsOf: [
            RideMetric(
                value: WorkoutValueFormatter.speed(
                    suppressInstantaneous
                        ? nil
                        : snapshot.currentSpeed?.value
                ),
                unit: "km/h",
                label: "speed"
            ),
            RideMetric(
                value: WorkoutValueFormatter.distance(snapshot.cyclingDistance?.value),
                unit: WorkoutValueFormatter.distanceUnit(
                    snapshot.cyclingDistance?.value
                ).lowercased(),
                label: "distance"
            ),
            RideMetric(
                value: altitudeValue(
                    suppressInstantaneous
                        ? nil
                        : snapshot.location?.altitude
                ),
                unit: "m",
                label: "altitude"
            ),
            RideMetric(
                value: WorkoutValueFormatter.heartRate(
                    suppressInstantaneous
                        ? nil
                        : snapshot.currentHeartRate?.value
                ),
                valueSymbol: "heart.fill",
                accessibilityUnit: "beats per minute",
                label: "heart rate"
            ),
            RideMetric(
                value: WorkoutValueFormatter.energy(snapshot.activeEnergy?.value),
                unit: "kcal",
                label: "energy"
            ),
        ])
        return metrics
    }

    private func workoutMetricGrid(
        metrics: [RideMetric],
        columnCount: Int,
        isExpanded: Bool
    ) -> some View {
        let columns = Array(
            repeating: GridItem(
                .flexible(),
                spacing: isExpanded ? 24 : 0
            ),
            count: columnCount
        )

        return LazyVGrid(
            columns: columns,
            spacing: isExpanded ? 26 : 12
        ) {
            ForEach(metrics) { metric in
                RideMetricColumn(
                    value: metric.value,
                    unit: metric.unit,
                    valueSymbol: metric.valueSymbol,
                    accessibilityUnit: metric.accessibilityUnit,
                    showsHeartInLabel: metric.showsHeartInLabel,
                    label: metric.label,
                    isExpanded: isExpanded
                )
            }
        }
        .padding(.horizontal, 8)
    }

    @ViewBuilder
    private var workoutStatusBanner: some View {
        let presentation = workoutStore.presentation
        if presentation.connectionState == .launchingWatch {
            workoutStatus(String(localized: "Starting workout on Apple Watch"), color: .orange)
        } else if presentation.connectionState == .awaitingFirstSnapshot {
            workoutStatus(String(localized: "Waiting for Watch metrics"), color: .orange)
        } else if presentation.connectionState == .stale {
            TimelineView(.periodic(from: Date(), by: 1)) { context in
                workoutStatus(
                    delayedWorkoutStatus(at: context.date),
                    color: .orange,
                    detail: workoutRecoveryDetail
                )
            }
        } else if presentation.connectionState == .disconnected {
            TimelineView(.periodic(from: Date(), by: 1)) { context in
                workoutStatus(
                    disconnectedWorkoutStatus(at: context.date),
                    color: .red,
                    detail: workoutRecoveryDetail
                )
            }
        } else if let errorCode = presentation.errorCode {
            workoutStatus(
                WorkoutErrorCopyV1.title(errorCode),
                color: .orange,
                detail: WorkoutErrorCopyV1.detail(
                    errorCode,
                    context: WorkoutErrorCopyV1.context(for: presentation)
                )
            )
        }
    }

    private var workoutRecoveryDetail: String? {
        let presentation = workoutStore.presentation
        guard let errorCode = presentation.errorCode else { return nil }
        return WorkoutErrorCopyV1.detail(
            errorCode,
            context: WorkoutErrorCopyV1.context(for: presentation)
        )
    }

    private func workoutStatus(
        _ title: String,
        color: Color,
        detail: String? = nil
    ) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "applewatch.radiowaves.left.and.right")
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let detail {
                    Text(detail)
                        .font(.caption2)
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.caption.weight(.semibold))
        .foregroundColor(color)
        .padding(.horizontal, 14)
        .accessibilityElement(children: .combine)
    }

    /// Continue on iPhone takes a full-width row of its own below the ride
    /// controls, so its label neither wraps nor squeezes theirs.
    private var controls: some View {
        VStack(spacing: 8) {
            controlRow
            if recordingCoordinator.canContinueOnIPhone {
                WorkoutContinueOnIPhoneButton(coordinator: recordingCoordinator) {
                    RideControlLabel("Continue on iPhone", systemImage: "iphone")
                }
            }
        }
    }

    /// A phone row fits three labeled ride controls, not four. While
    /// navigating with a workout, End navigation takes its own row above the
    /// workout controls, so no label truncates.
    @ViewBuilder
    private var controlRow: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 8) {
                navigationControl
                workoutControls
            }
        } else if isNavigating && workoutStore.presentation.isWorkoutActive {
            VStack(spacing: 8) {
                navigationControl
                HStack(spacing: 8) {
                    workoutControls
                }
            }
        } else {
            HStack(spacing: 8) {
                navigationControl
                workoutControls
            }
        }
    }

    @ViewBuilder
    private var navigationControl: some View {
        if isNavigating {
            Button(action: onStopNavigation) {
                RideControlLabel("End navigation", systemImage: "xmark")
            }
            .buttonStyle(.bordered)
            .tint(.red)
        }
    }

    private var waitingForWatchStart: Bool {
        workoutStore.recordingOwner == .watch && workoutStore.presentation.waitingForWatchStart
    }

    @ViewBuilder
    private var workoutControls: some View {
        let presentation = workoutStore.presentation
        if presentation.connectionState == .disconnected && recordingCoordinator.canCheckFitness {
            WorkoutFitnessCheckView(coordinator: recordingCoordinator)
        } else if waitingForWatchStart {
            ProgressView().accessibilityLabel("Waiting for Watch metrics")
        } else if presentation.isWorkoutActive {
            Button(action: onMarkSegment) {
                RideSegmentControlLabel(
                    number: presentation.snapshot.currentSegmentIndex
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
            .disabled(!canMarkSegment)
            .accessibilityLabel("Mark workout segment")
            .accessibilityValue(
                "Current segment \(presentation.snapshot.currentSegmentIndex)"
            )

            // Short labels keep three buttons readable on a phone; VoiceOver
            // keeps the full names. Finish, not End: it saves at once and sits
            // below End navigation, so the two must not share a word.
            if presentation.sessionState == .paused {
                Button(action: onResumeWorkout) {
                    RideControlLabel("Resume", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(!canControlWorkout)
                .accessibilityLabel("Resume workout")
            } else {
                Button(action: onPauseWorkout) {
                    RideControlLabel("Pause", systemImage: "pause.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .disabled(
                    presentation.sessionState != .running
                        || !canControlWorkout
                )
                .accessibilityLabel("Pause workout")
            }

            Button(action: onEndAndSaveWorkout) {
                RideControlLabel("Finish", systemImage: "stop.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(
                presentation.sessionState == .ending
                    || !canControlWorkout
            )
            .accessibilityLabel("Finish workout")
        } else if isNavigating && presentation.canStartNewWorkout {
            WorkoutStartButton(
                watchAvailability: watchAvailability,
                action: onStartWorkout
            ) {
                RideControlLabel(
                    "Start Workout",
                    systemImage: "figure.outdoor.cycle"
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .accessibilityLabel("Start workout on Apple Watch")
        }
    }

    private var canControlWorkout: Bool {
        let presentation = workoutStore.presentation
        return presentation.sessionID != nil
            && (presentation.pendingControl == nil
                || presentation.pendingControl == .markSegment)
            && presentation.connectionState != .disconnected
    }

    private var canMarkSegment: Bool {
        let presentation = workoutStore.presentation
        return presentation.sessionID != nil
            && presentation.sessionState == .running
            && presentation.pendingControl == nil
            && presentation.connectionState != .disconnected
            && workoutStore.supportsSegmentMarking
            && !workoutStore.isSegmentConfirmationPending
    }

    private var suppressInstantaneousMetrics: Bool {
        let state = workoutStore.presentation.connectionState
        switch state {
        case .launchingWatch, .awaitingFirstSnapshot, .stale, .disconnected:
            return true
        case .unsupported, .idle, .connected, .ended, .failed:
            return false
        }
    }

    private func delayedWorkoutStatus(at date: Date) -> String {
        ageQualifiedStatus(String(localized: "Workout data delayed"), at: date)
    }

    private func disconnectedWorkoutStatus(at date: Date) -> String {
        ageQualifiedStatus(String(localized: "Apple Watch disconnected"), at: date)
    }

    private func ageQualifiedStatus(_ prefix: String, at date: Date) -> String {
        guard let age = workoutStore.presentation.captureAge(at: date) else {
            return prefix
        }
        return String(localized: "\(prefix) · \(Int(age.rounded(.down)))s old")
    }

    private var formattedArrival: String {
        guard let arrivalDate else { return "--" }
        return NavigationFormatters.arrivalTime.string(from: arrivalDate)
    }

    private var formattedTime: String {
        guard let remainingTime else { return "--" }
        if remainingTime >= 60 * 60 {
            let hours = Int(remainingTime / 3600)
            let minutes = Int((remainingTime.truncatingRemainder(dividingBy: 3600)) / 60)
            return minutes > 0 ? "\(hours)h \(minutes)" : "\(hours)h"
        }
        return "\(max(Int(ceil(remainingTime / 60)), 1))"
    }

    private var timeUnit: String {
        guard let remainingTime, remainingTime >= 60 * 60 else { return String(localized: "min") }
        return String(localized: "time")
    }

    private var formattedDistance: String {
        guard let remainingDistance else { return "--" }
        if remainingDistance >= 1000 {
            return String(format: "%.1f", remainingDistance / 1000)
        }
        return "\(Int(max(remainingDistance.rounded(), 0)))"
    }

    private var distanceUnit: String {
        guard let remainingDistance, remainingDistance < 1000 else { return "km" }
        return "m"
    }

    private var displayedHeartRateZone: UInt8? {
        suppressInstantaneousMetrics
            ? nil
            : workoutStore.presentation.snapshot.currentHeartRateZone
    }

    private var displayedHeartRateZoneElapsedTime: TimeInterval? {
        guard !suppressInstantaneousMetrics else { return nil }
        if let native = workoutStore.presentation.snapshot.nativeZones?.heartRate {
            return native.currentZoneDuration
        }
        return workoutStore.currentHeartRateZoneElapsedTime
    }

    private func altitudeValue(_ altitude: Double?) -> String {
        guard let altitude, altitude.isFinite else { return "--" }
        return String(format: "%.0f", altitude)
    }
}

private struct RideControlLabel: View {
    let title: LocalizedStringKey
    let systemImage: String

    init(_ title: LocalizedStringKey, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.62)
            .frame(maxWidth: .infinity, minHeight: 36)
    }
}

private struct RideSegmentControlLabel: View {
    let number: UInt32

    var body: some View {
        HStack(spacing: 6) {
            WorkoutSegmentNumberBadge(number: number, diameter: 22)
            Text("Segment")
        }
        .font(.subheadline.weight(.semibold))
        .lineLimit(1)
        // The badge keeps its size, so the title may shrink a little further
        // than the other ride labels before it would truncate.
        .minimumScaleFactor(0.5)
        .frame(maxWidth: .infinity, minHeight: 36)
    }
}

private struct RideMetric: Identifiable {
    let value: String
    let unit: String?
    let valueSymbol: String?
    let accessibilityUnit: String?
    let showsHeartInLabel: Bool
    let label: String
    /// The English label names the metric in code; `label` is shown.
    let id: String

    init(
        value: String,
        unit: String? = nil,
        valueSymbol: String? = nil,
        accessibilityUnit: LocalizedStringResource? = nil,
        showsHeartInLabel: Bool = false,
        label: LocalizedStringResource
    ) {
        self.value = value
        self.unit = unit
        self.valueSymbol = valueSymbol
        self.accessibilityUnit = accessibilityUnit.map { String(localized: $0) }
        self.showsHeartInLabel = showsHeartInLabel
        self.label = String(localized: label)
        self.id = label.key
    }
}

private struct RideMetricColumn: View {
    let value: String
    let unit: String?
    let valueSymbol: String?
    let accessibilityUnit: String?
    var showsHeartInLabel = false
    let label: String
    let isExpanded: Bool
    var isHero = false
    var showsLabel = true

    var body: some View {
        VStack(spacing: isExpanded ? 4 : 2) {
            HStack(alignment: .firstTextBaseline, spacing: isExpanded ? 6 : 4) {
                Text(value)
                    .font(valueFont)
                    .foregroundColor(.primary)
                    .monospacedDigit()

                if let unit, value != "--" {
                    Text(unit)
                        .font(unitFont)
                        .foregroundColor(.secondary)
                }

                if let valueSymbol, value != "--" {
                    Image(systemName: valueSymbol)
                        .font(symbolFont)
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                }
            }
                .lineLimit(1)
                .minimumScaleFactor(0.55)

            if showsLabel {
                metricLabel
                    .font(labelFont)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(label), \(value) \(accessibilityUnit ?? unit ?? "")"
        )
    }

    @ViewBuilder
    private var metricLabel: some View {
        if showsHeartInLabel {
            HStack(spacing: 4) {
                Text("time in")
                Image(systemName: "heart.fill")
                    .accessibilityHidden(true)
                Text("zone")
            }
        } else {
            Text(label)
        }
    }

    private var valueFont: Font {
        .system(
            size: isHero ? 64 : isExpanded ? 42 : 25,
            weight: .bold,
            design: .rounded
        )
    }

    private var unitFont: Font {
        .system(
            size: isHero ? 28 : isExpanded ? 24 : 16,
            weight: .semibold,
            design: .rounded
        )
    }

    private var symbolFont: Font {
        .system(
            size: isHero ? 28 : isExpanded ? 24 : 18,
            weight: .semibold
        )
    }

    private var labelFont: Font {
        .system(
            size: isHero ? 22 : isExpanded ? 20 : 15,
            weight: .semibold,
            design: .rounded
        )
    }
}

private struct NavigationMetricColumn: View {
    let value: String
    let label: String
    var isExpanded = false

    var body: some View {
        VStack(spacing: isExpanded ? 4 : 2) {
            Text(value)
                .font(
                    .system(
                        size: isExpanded ? 42 : 34,
                        weight: .bold,
                        design: .rounded
                    )
                )
                .foregroundColor(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)

            Text(label)
                .font(
                    .system(
                        size: isExpanded ? 20 : 18,
                        weight: .semibold,
                        design: .rounded
                    )
                )
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

private enum NavigationFormatters {
    static let arrivalTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter
    }()

    static func distance(_ meters: Int) -> String {
        if meters >= 1000 {
            return String(format: "%.1f km", Double(meters) / 1000)
        }

        return "\(max(meters, 0)) m"
    }
}

// MARK: - Navigation Icon Mapping

enum NavigationIcon {
    static func icon(for iconID: Int) -> String {
        switch iconID {
        case NavigationIconID.left: return "arrow.turn.up.left"
        case NavigationIconID.right: return "arrow.turn.up.right"
        case NavigationIconID.uTurn: return "arrow.uturn.left"
        case NavigationIconID.straight: return "arrow.up"
        default: return "arrow.up"
        }
    }
}
