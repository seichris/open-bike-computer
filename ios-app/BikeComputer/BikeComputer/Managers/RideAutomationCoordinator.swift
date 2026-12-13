import AudioToolbox
import Combine
import Foundation
import UIKit

@MainActor
final class RideAutomationCoordinator: ObservableObject {
    struct StartPrompt: Identifiable, Equatable {
        let identity: RideAutomationDecisionIdentity
        let frame: RideAutomationFrame

        var id: RideAutomationDecisionIdentity { identity }
    }

    @Published private(set) var startPrompt: StartPrompt?
    @Published private(set) var lastError: RideAutomationResult?
    @Published private(set) var promptSecondsRemaining = 0
    @Published private(set) var confirmedDeviceSettings:
        RideDetectionSettings?

    weak var diagnosticsRecorder: (any RideDiagnosticsEventSink)?

    private let bleManager: any RideAutomationBLETransport
    private let workoutManager: any RideAutomationWorkoutControlling
    private let settingsStore: RideDetectionSettingsStore
    private let watchAvailability:
        (any RideAutomationWatchAvailabilityControlling)?
    private var cancellables: Set<AnyCancellable> = []
    private var highestSequenceByGeneration: [String: UInt32] = [:]
    private var acknowledgementByDecision:
        [RideAutomationDecisionIdentity: RideAutomationResult] = [:]
    private var pendingDecision: RideAutomationPendingDecision?
    private var pendingTimeoutTask: Task<Void, Never>?
    private var promptCountdownTask: Task<Void, Never>?
    private var resynchronizationTask: Task<Void, Never>?
    private var lastRideGenerationByDevice: [String: UInt32] = [:]
    private var latestDeviceMonotonicByDevice: [String: UInt32] = [:]
    private var confirmedConfigurationGenerationByDevice:
        [String: UInt32] = [:]
    private var configurationRetryCountByDevice: [String: Int] = [:]
    private var startAnnotationRequestedFor:
        RideAutomationDecisionIdentity?
    private let pendingDecisionTimeout: TimeInterval
    private let pendingDecisionWait:
        @MainActor @Sendable (TimeInterval) async throws -> Void

    init(
        bleManager: any RideAutomationBLETransport,
        workoutManager: any RideAutomationWorkoutControlling,
        settingsStore: RideDetectionSettingsStore,
        watchAvailability:
            (any RideAutomationWatchAvailabilityControlling)? = nil,
        pendingDecisionTimeout: TimeInterval = 30,
        pendingDecisionWait: (@MainActor @Sendable (
            TimeInterval
        ) async throws -> Void)? = nil
    ) {
        self.bleManager = bleManager
        self.workoutManager = workoutManager
        self.settingsStore = settingsStore
        self.watchAvailability = watchAvailability
        self.pendingDecisionTimeout = pendingDecisionTimeout.isFinite
            ? max(0, pendingDecisionTimeout)
            : 30
        self.pendingDecisionWait = pendingDecisionWait ?? { timeout in
            try await Task.sleep(
                nanoseconds: UInt64(timeout * 1_000_000_000)
            )
        }
        highestSequenceByGeneration = settingsStore.loadDecisionWatermarks()
        pendingDecision = settingsStore.loadPendingDecision()

        bleManager.onRideAutomationFrame = { [weak self] frame in
            Task { @MainActor in
                self?.handle(frame)
            }
        }
        bleManager.rideAutomationSupportPublisher
            .combineLatest(bleManager.rideAutomationDevicePublisher)
            .sink { [weak self] supported, deviceID in
                guard supported, let deviceID else {
                    self?.resynchronizationTask?.cancel()
                    self?.resynchronizationTask = nil
                    return
                }
                DispatchQueue.main.async { [weak self] in
                    if let pending = self?.pendingDecision,
                       pending.identity.deviceID != deviceID {
                        // The prior firmware has its own bounded 30-second
                        // logical timeout. Retire the local outbox rather than
                        // sending it to, or indefinitely blocking, a new bike.
                        self?.clearPendingDecision()
                    }
                    // Recovery controls remain inert until an authenticated
                    // device decision retry or resynchronization proves that
                    // this exact boot generation and sequence is outstanding.
                    self?.sendConfigurationAndResynchronize()
                    self?.startPeriodicResynchronization()
                }
            }
            .store(in: &cancellables)
        settingsStore.$generation
            .dropFirst()
            .sink { [weak self] _ in
                // @Published emits from willSet. Defer one main turn so the
                // frame reads the committed settings and generation together.
                DispatchQueue.main.async { [weak self] in
                    self?.confirmedDeviceSettings = nil
                    if let deviceID = self?.bleManager.connectedDeviceID {
                        self?.configurationRetryCountByDevice[deviceID] = 0
                    }
                    self?.watchAvailability?
                        .setConfirmedRideDetectionSettings(
                            nil,
                            generation: nil
                        )
                    self?.sendConfigurationAndResynchronize()
                }
            }
            .store(in: &cancellables)
        workoutManager.rideAutomationPresentationPublisher
            .sink { [weak self] presentation in
                self?.confirmIfAuthoritative(presentation)
            }
            .store(in: &cancellables)
    }

    func acceptStartPrompt() {
        guard let prompt = startPrompt else { return }
        guard bleManager.connectedDeviceID == prompt.identity.deviceID else {
            return
        }
        guard beginPendingDecision(
            identity: prompt.identity,
            frame: prompt.frame,
            expectedState: .running
        ) else { return }
        guard sendPromptResponse(
            to: prompt.frame,
            result: .accepted
        ) else {
            lastError = .watchUnavailable
            return
        }
        startPrompt = nil
        cancelPromptCountdown()
    }

    func dismissStartPrompt() {
        guard let prompt = startPrompt else { return }
        guard bleManager.connectedDeviceID == prompt.identity.deviceID else {
            return
        }
        guard let resolved = persistPendingResolution(result: .rejected) else {
            return
        }
        sendPromptResponse(to: prompt.frame, result: .rejected)
        publishPendingResolution(resolved, result: .rejected)
    }

    func dismissError() {
        lastError = nil
    }

    private func handle(_ frame: RideAutomationFrame) {
        if diagnosticsRecorder?.isDetailedTraceEnabled == true {
            diagnosticsRecorder?.record(
                level: .debug,
                category: .rideAutomation,
                event: "frame_received",
                fields: diagnosticFields(for: frame),
                captureId: nil
            )
        }
        guard let deviceID = bleManager.connectedDeviceID else { return }
        if frame.kind == .decision,
           let pending = pendingDecision,
           pending.identity.deviceID != deviceID {
            sendUnboundResponse(
                to: frame,
                kind: .acknowledgement,
                result: .stale
            )
            return
        }
        switch frame.kind {
        case .configurationAcknowledgement:
            handleConfigurationAcknowledgement(frame, deviceID: deviceID)
            return
        case .acknowledgement:
            handleAcknowledgement(frame, deviceID: deviceID)
            return
        case .confirmation:
            return
        case .cancellation:
            handleCancellation(frame, deviceID: deviceID)
            return
        case .promptResponse:
            handlePromptResponse(frame, deviceID: deviceID)
            return
        case .resynchronize:
            handleResynchronization(frame, deviceID: deviceID)
            return
        case .configuration:
            sendResponse(
                to: frame,
                kind: .configurationAcknowledgement,
                result: .accepted
            )
            return
        case .decision:
            break
        }

        let generationKey = "\(deviceID):\(frame.rideGeneration)"
        let identity = RideAutomationDecisionIdentity(
            deviceID: deviceID,
            rideGeneration: frame.rideGeneration,
            decisionSequence: frame.decisionSequence
        )
        let highest = highestSequenceByGeneration[generationKey] ?? 0
        noteRideGeneration(frame.rideGeneration, deviceID: deviceID)
        guard decisionConfigurationMatches(frame, deviceID: deviceID),
              !isExpiredDecision(frame, deviceID: deviceID) else {
            lastError = .stale
            sendResponse(to: frame, kind: .acknowledgement, result: .stale)
            sendConfigurationAndResynchronize()
            return
        }
        noteDeviceMonotonic(frame.monotonicSeconds, deviceID: deviceID)
        let presentation = workoutManager.rideAutomationPresentation
        let admission = RideAutomationAdmissionPolicy.resolve(
            frame: frame,
            settings: settingsStore.settings,
            workoutState: presentation.sessionState,
            pauseOrigin: presentation.snapshot.pauseOrigin,
            expectedSessionID: presentation.sessionID,
            highestDecisionSequence: highest
        )
        switch admission {
        case .duplicate:
            if pendingDecision?.identity == identity {
                restorePendingDecision(
                    for: deviceID,
                    provenIdentity: identity
                )
                return
            }
            sendResponse(
                to: frame,
                kind: .acknowledgement,
                result: acknowledgementByDecision[identity] ?? .stale
            )
        case .reject(let result):
            highestSequenceByGeneration[generationKey] = frame.decisionSequence
            trimWatermarks(keeping: generationKey)
            guard persistDecisionState(pending: pendingDecision) else { return }
            if result == .sessionMismatch || result == .watchUnavailable {
                lastError = result
            }
            acknowledgementByDecision[identity] = result
            sendResponse(to: frame, kind: .acknowledgement, result: result)
        case .prompt:
            supersedePendingDecision(ifDifferentFrom: identity)
            guard beginPendingDecision(
                identity: identity,
                frame: frame,
                expectedState: nil
            ) else { return }
            presentStartPrompt(identity: identity, frame: frame)
            acknowledgementByDecision[identity] = .accepted
            sendResponse(to: frame, kind: .acknowledgement, result: .accepted)
        case .start:
            guard presentation.canStartNewWorkout else {
                sendResponse(to: frame, kind: .acknowledgement, result: .stale)
                return
            }
            supersedePendingDecision(ifDifferentFrom: identity)
            guard beginPendingDecision(
                identity: identity,
                frame: frame,
                expectedState: .running
            ) else { return }
            acknowledgementByDecision[identity] = .accepted
            sendResponse(to: frame, kind: .acknowledgement, result: .accepted)
            launchPendingAutomaticStart()
        case .pause, .resume:
            let context = automaticControlContext(for: frame)
            supersedePendingDecision(ifDifferentFrom: identity)
            guard beginPendingDecision(
                identity: identity,
                frame: frame,
                expectedState: admission == .pause ? .paused : .running
            ) else { return }
            guard workoutManager.requestAutomaticTransition(
                frame.transition,
                context: context
            ) else {
                // A terminal rejection must not escape while disk still
                // contains a replayable operation. Retain it for retry when
                // durable retirement fails, just as failed admission does.
                guard clearPendingDecision() else { return }
                acknowledgementByDecision[identity] = .rejected
                sendResponse(to: frame, kind: .acknowledgement, result: .rejected)
                return
            }
            acknowledgementByDecision[identity] = .accepted
            sendResponse(to: frame, kind: .acknowledgement, result: .accepted)
        }
    }

    private func handlePromptResponse(
        _ frame: RideAutomationFrame,
        deviceID: String
    ) {
        let identity = RideAutomationDecisionIdentity(
            deviceID: deviceID,
            rideGeneration: frame.rideGeneration,
            decisionSequence: frame.decisionSequence
        )
        guard frame.transition == .start,
              frame.origin == .automatic,
              frame.startMode == .ask,
              let pending = pendingDecision,
              pending.identity == identity,
              pending.frame.transition == .start else {
            sendResponse(
                to: frame,
                kind: .acknowledgement,
                result: .stale
            )
            return
        }
        switch frame.result {
        case .accepted:
            if pending.expectedState != .running {
                guard beginPendingDecision(
                    identity: pending.identity,
                    frame: pending.frame,
                    expectedState: .running
                ) else { return }
            }
            guard sendResponse(
                to: frame,
                kind: .acknowledgement,
                result: .accepted
            ) else {
                return
            }
            startPrompt = nil
            cancelPromptCountdown()
            launchPendingAutomaticStart()
        case .rejected:
            guard let resolved = persistPendingResolution(
                result: .rejected
            ) else { return }
            sendResponse(
                to: frame,
                kind: .acknowledgement,
                result: .accepted
            )
            // Not Now is authoritative even if the other surface accepted a
            // moment earlier. Do not attach this detector identity to a later
            // Watch transition.
            publishPendingResolution(resolved, result: .rejected)
        case .none, .watchUnavailable, .stale, .sessionMismatch:
            sendResponse(
                to: frame,
                kind: .acknowledgement,
                result: .rejected
            )
        }
    }

    private func handleAcknowledgement(
        _ frame: RideAutomationFrame,
        deviceID: String
    ) {
        guard frame.acknowledgedKind == .promptResponse else { return }
        let identity = RideAutomationDecisionIdentity(
            deviceID: deviceID,
            rideGeneration: frame.rideGeneration,
            decisionSequence: frame.decisionSequence
        )
        guard let pending = pendingDecision,
              pending.resolvedResult == nil,
              pending.identity == identity,
              pending.frame.transition == .start,
              pending.frame.startMode == .ask,
              pending.expectedState == .running else {
            return
        }
        if frame.result == .accepted {
            launchPendingAutomaticStart()
        } else {
            resolvePendingDecision(
                result: frame.result == .rejected ? .rejected : frame.result
            )
        }
    }

    private func launchPendingAutomaticStart() {
        guard let pending = pendingDecision,
              pending.resolvedResult == nil,
              pending.frame.transition == .start,
              pending.expectedState == .running else {
            return
        }
        let presentation = workoutManager.rideAutomationPresentation
        guard presentation.canStartNewWorkout else {
            confirmIfAuthoritative(presentation)
            return
        }
        let context = automaticControlContext(for: pending.frame)
        guard watchAvailability?.setPendingAutomaticStartContext(context)
                == true,
              workoutManager.startOutdoorCyclingOnWatch() else {
            resolvePendingDecision(result: .watchUnavailable)
            return
        }
    }

    private func confirmIfAuthoritative(
        _ presentation: WorkoutMirrorPresentationV1
    ) {
        guard let pending = pendingDecision else { return }
        if pending.resolvedResult != nil { return }
        if presentation.connectionState == .failed
            || presentation.connectionState == .unsupported {
            resolvePendingDecision(result: .watchUnavailable)
            return
        }
        guard let expectedState = pending.expectedState else {
            if [.starting, .running, .paused, .ending]
                .contains(presentation.sessionState) {
                // A manual start won while an Ask prompt was still pending.
                // Retire the detector identity instead of attaching it to the
                // already-active workout.
                resolvePendingDecision(result: .stale)
            }
            return
        }
        if [.ending, .ended, .failed].contains(
            presentation.sessionState
        ) {
            resolvePendingDecision(result: .stale)
            return
        }
        guard
              presentation.connectionState == .connected,
              presentation.sessionState == expectedState else {
            return
        }
        if pending.frame.transition == .start,
           presentation.snapshot.lastTransitionOrigin == .manual {
            resolvePendingDecision(result: .stale)
            return
        }
        if pending.frame.transition == .start {
            let context = automaticControlContext(for: pending.frame)
            if startAnnotationRequestedFor != pending.identity {
                // The full ride generation/decision sequence lives in the
                // Watch marker, while the mirrored snapshot intentionally
                // exposes only origin/profile. Require an exact, idempotent
                // annotation ACK before confirming this RAUT identity.
                startAnnotationRequestedFor = pending.identity
                guard workoutManager.requestAutomaticStartAnnotation(
                    context: context
                ) else {
                    startAnnotationRequestedFor = nil
                    return
                }
                return
            }
            if presentation.pendingControl == .requestCurrentSnapshot {
                return
            }
            guard presentation.errorCode == nil,
                  presentation.snapshot.lastTransitionOrigin == .automatic,
                  presentation.snapshot.detectorProfileVersion ==
                    pending.frame.profileVersion else {
                resolvePendingDecision(result: .watchUnavailable)
                return
            }
        }
        if pending.frame.transition == .pause
            || pending.frame.transition == .resume {
            let expectedControl: WorkoutControlV1 =
                pending.frame.transition == .pause ? .pause : .resume
            if presentation.pendingControl == expectedControl {
                return
            }
            guard presentation.pendingControl == nil else { return }
            guard presentation.errorCode == nil else {
                resolvePendingDecision(result: .watchUnavailable)
                return
            }
            if presentation.snapshot.lastTransitionOrigin == .manual {
                // A rider control reached HealthKit first. Manual state is
                // authoritative and the old automatic request must not linger
                // until it can cross that boundary.
                resolvePendingDecision(result: .stale)
                return
            }
            guard presentation.snapshot.lastTransitionOrigin == .automatic
            else {
                // HealthKit may already expose the native state while Watch
                // is still durably writing the matching provenance marker.
                return
            }
            guard presentation.snapshot.detectorProfileVersion ==
                    pending.frame.profileVersion else {
                return
            }
        }
        if expectedState == .paused,
           presentation.snapshot.pauseOrigin == .manual {
            resolvePendingDecision(result: .stale)
            return
        }
        if expectedState == .paused,
           presentation.snapshot.pauseOrigin != .automatic {
            return
        }
        guard let sessionID = presentation.sessionID else {
            resolvePendingDecision(result: .watchUnavailable)
            return
        }
        resolvePendingDecision(
            result: .accepted,
            sessionID: sessionID
        )
    }

    private func sendConfigurationAndResynchronize() {
        guard bleManager.supportsRideAutomation else { return }
        guard let deviceID = bleManager.connectedDeviceID else { return }
        let baseGeneration = pendingDecision.flatMap {
            $0.identity.deviceID == deviceID
                ? $0.identity.rideGeneration
                : nil
        } ?? lastRideGenerationByDevice[deviceID]
            ?? max(1, settingsStore.generation)
        let decisionWatermark = highestSequenceByGeneration[
            generationKey(deviceID: deviceID, generation: baseGeneration)
        ] ?? 0
        if lastRideGenerationByDevice[deviceID] != nil {
            sendConfiguration(
                rideGeneration: baseGeneration
            )
        }
        let settings = settingsStore.settings
        let presentation = workoutManager.rideAutomationPresentation
        let sentResynchronize = bleManager.sendRideAutomationFrame(
            RideAutomationFrame(
                kind: .resynchronize,
                rideGeneration: baseGeneration,
                profileVersion: 1,
                sessionID: presentation.sessionID,
                watermarkOrConfigGeneration: decisionWatermark,
                startMode: settings.startMode,
                autoPauseEnabled: settings.autoPauseEnabled,
                alertMode: settings.alertMode
            )
        )
        if !sentResynchronize,
           lastRideGenerationByDevice[deviceID] == nil,
           confirmedConfigurationGenerationByDevice[deviceID] != settingsStore.generation {
            sendConfiguration(rideGeneration: baseGeneration)
        }
    }

    @discardableResult
    private func sendResponse(
        to request: RideAutomationFrame,
        kind: RideAutomationKind,
        result: RideAutomationResult,
        sessionID: UUID? = nil
    ) -> Bool {
        guard let deviceID = bleManager.connectedDeviceID,
              pendingDecision?.identity.deviceID == deviceID
                || pendingDecision == nil else {
            return false
        }
        return sendUnboundResponse(
            to: request,
            kind: kind,
            result: result,
            sessionID: sessionID
        )
    }

    @discardableResult
    private func sendUnboundResponse(
        to request: RideAutomationFrame,
        kind: RideAutomationKind,
        result: RideAutomationResult,
        sessionID: UUID? = nil
    ) -> Bool {
        let response = RideAutomationFrame(
            kind: kind,
            transition: request.transition,
            origin: request.origin,
            result: result,
            rideGeneration: request.rideGeneration,
            decisionSequence: request.decisionSequence,
            evidenceMask: request.evidenceMask,
            profileVersion: request.profileVersion,
            sessionID: sessionID ?? request.sessionID,
            watermarkOrConfigGeneration:
                settingsStore.generation,
            startMode: settingsStore.settings.startMode,
            autoPauseEnabled:
                settingsStore.settings.autoPauseEnabled,
            alertMode: settingsStore.settings.alertMode,
            candidateBeganSeconds: request.candidateBeganSeconds,
            monotonicSeconds: request.monotonicSeconds,
            sourceHealthMask: request.sourceHealthMask,
            acknowledgedKind: kind == .acknowledgement
                ? request.kind
                : nil
        )
        let sent = bleManager.sendRideAutomationFrame(response)
        if !sent || diagnosticsRecorder?.isDetailedTraceEnabled == true {
            diagnosticsRecorder?.record(
                level: sent ? .debug : .warning,
                category: .rideAutomation,
                event: sent ? "frame_sent" : "frame_send_failed",
                fields: sent
                    ? diagnosticFields(for: response)
                    : [
                        "kind": String(response.kind.rawValue),
                        "result": String(response.result.rawValue),
                    ],
                captureId: nil
            )
        }
        return sent
    }

    private func trimWatermarks(keeping currentGenerationKey: String) {
        let pendingKey = pendingDecision.map {
            generationKey(
                deviceID: $0.identity.deviceID,
                generation: $0.identity.rideGeneration
            )
        }
        while highestSequenceByGeneration.count > 16 {
            guard let key = highestSequenceByGeneration.keys.first(where: {
                $0 != currentGenerationKey && $0 != pendingKey
            }) else { break }
            highestSequenceByGeneration[key] = nil
        }
        if acknowledgementByDecision.count > 32 {
            acknowledgementByDecision.remove(
                at: acknowledgementByDecision.startIndex
            )
        }
    }

    private func generationKey(
        deviceID: String,
        generation: UInt32
    ) -> String {
        "\(deviceID):\(generation)"
    }

    private func beginPendingDecision(
        identity: RideAutomationDecisionIdentity,
        frame: RideAutomationFrame,
        expectedState: WorkoutSessionStateV1?
    ) -> Bool {
        if pendingDecision?.identity != identity {
            startAnnotationRequestedFor = nil
        }
        let pending = RideAutomationPendingDecision(
            identity: identity,
            frame: frame,
            expectedState: expectedState
        )
        let key = generationKey(deviceID: identity.deviceID, generation: identity.rideGeneration)
        highestSequenceByGeneration[key] = identity.decisionSequence
        trimWatermarks(keeping: key)
        guard persistDecisionState(pending: pending) else { return false }
        pendingDecision = pending
        schedulePendingTimeout(for: pending)
        return true
    }

    private func persistDecisionState(pending: RideAutomationPendingDecision?) -> Bool {
        do {
            try settingsStore.saveDecisionState(
                watermarks: highestSequenceByGeneration, pending: pending
            )
            return true
        } catch {
            highestSequenceByGeneration = settingsStore.loadDecisionWatermarks()
            lastError = .watchUnavailable
            return false
        }
    }

    private func restorePendingDecision(
        for deviceID: String,
        provenIdentity: RideAutomationDecisionIdentity
    ) {
        guard let pending = pendingDecision,
              pending.isProvenOutstanding(
                by: provenIdentity,
                on: deviceID
              ) else {
            return
        }
        if let result = pending.resolvedResult {
            sendResolvedConfirmation(pending, result: result)
            sendConfigurationAndResynchronize()
            schedulePendingTimeout(for: pending)
            return
        }
        if pending.frame.transition == .pause
            || pending.frame.transition == .resume {
            let presentation = workoutManager.rideAutomationPresentation
            guard presentation.connectionState == .connected else {
                resolvePendingDecision(result: .watchUnavailable)
                return
            }
            guard let currentSessionID = presentation.sessionID,
                  currentSessionID == pending.frame.sessionID else {
                resolvePendingDecision(result: .sessionMismatch)
                return
            }
            guard RideAutomationRecoveryControlPolicy.mayReplay(
                pending.frame.transition,
                sessionState: presentation.sessionState,
                pauseOrigin: presentation.snapshot.pauseOrigin,
                lastTransitionOrigin:
                    presentation.snapshot.lastTransitionOrigin
            ) else {
                resolvePendingDecision(result: .stale)
                return
            }
        }
        acknowledgementByDecision[pending.identity] = .accepted
        if pending.expectedState == nil {
            presentStartPrompt(
                identity: pending.identity,
                frame: pending.frame
            )
        } else if pending.frame.transition == .start {
            if pending.frame.startMode == .ask {
                _ = sendPromptResponse(
                    to: pending.frame,
                    result: .accepted
                )
            } else {
                launchPendingAutomaticStart()
            }
        } else if pending.frame.transition == .pause
                    || pending.frame.transition == .resume {
            guard workoutManager.requestAutomaticTransitionConfirmation(
                pending.frame.transition,
                context: automaticControlContext(for: pending.frame)
            ) else {
                resolvePendingDecision(result: .watchUnavailable)
                return
            }
        }
        sendResponse(
            to: pending.frame,
            kind: .acknowledgement,
            result: .accepted
        )
        schedulePendingTimeout(for: pending)
        confirmIfAuthoritative(workoutManager.rideAutomationPresentation)
    }

    private func supersedePendingDecision(
        ifDifferentFrom identity: RideAutomationDecisionIdentity
    ) {
        guard let pending = pendingDecision,
              pending.identity != identity else { return }
        guard pending.identity.deviceID == identity.deviceID else {
            return
        }
        resolvePendingDecision(result: .stale)
    }

    private func resolvePendingDecision(
        result: RideAutomationResult,
        sessionID: UUID? = nil
    ) {
        guard let resolved = persistPendingResolution(
            result: result,
            sessionID: sessionID
        ) else { return }
        diagnosticsRecorder?.record(
            category: .rideAutomation,
            event: "decision_resolved",
            fields: [
                "result": String(result.rawValue),
                "transition": String(resolved.frame.transition.rawValue),
                "rideGeneration": String(resolved.identity.rideGeneration),
                "decisionSequence": String(resolved.identity.decisionSequence),
                "expectedState": resolved.expectedState?.rawValue ?? "none",
            ]
        )
        publishPendingResolution(resolved, result: result)
    }

    private func persistPendingResolution(
        result: RideAutomationResult,
        sessionID: UUID? = nil
    ) -> RideAutomationPendingDecision? {
        guard let pending = pendingDecision,
              pending.resolvedResult == nil else { return nil }
        if result == .sessionMismatch || result == .watchUnavailable {
            lastError = result
        }
        let resolved = RideAutomationPendingDecision(
            identity: pending.identity,
            frame: pending.frame,
            expectedState: pending.expectedState,
            resolvedResult: result,
            resolvedSessionID: sessionID
        )
        guard persistDecisionState(pending: resolved) else { return nil }
        pendingDecision = resolved
        if resolved.frame.transition == .start {
            _ = watchAvailability?.setPendingAutomaticStartContext(nil)
        }
        startPrompt = nil
        startAnnotationRequestedFor = nil
        cancelPromptCountdown()
        return resolved
    }

    private func publishPendingResolution(
        _ resolved: RideAutomationPendingDecision,
        result: RideAutomationResult
    ) {
        sendResolvedConfirmation(resolved, result: result)
        sendConfigurationAndResynchronize()
        schedulePendingTimeout(for: resolved)
    }

    @discardableResult
    private func clearPendingDecision() -> Bool {
        guard persistDecisionState(pending: nil) else { return false }
        pendingTimeoutTask?.cancel()
        pendingTimeoutTask = nil
        if pendingDecision?.frame.transition == .start {
            _ = watchAvailability?.setPendingAutomaticStartContext(nil)
        }
        pendingDecision = nil
        startPrompt = nil
        startAnnotationRequestedFor = nil
        cancelPromptCountdown()
        return true
    }

    private func automaticControlContext(
        for frame: RideAutomationFrame
    ) -> WorkoutControlContextV1 {
        WorkoutControlContextV1(
            origin: .automatic,
            automaticReason: .rideDetection,
            rideGeneration: frame.rideGeneration,
            decisionSequence: frame.decisionSequence,
            detectorProfileVersion: frame.profileVersion,
            evidenceMask: frame.evidenceMask,
            sourceHealthMask: frame.sourceHealthMask,
            candidateBeganSeconds: frame.candidateBeganSeconds,
            decidedAtSeconds: frame.monotonicSeconds
        )
    }

    private func schedulePendingTimeout(
        for pending: RideAutomationPendingDecision
    ) {
        pendingTimeoutTask?.cancel()
        pendingTimeoutTask = Task { @MainActor [weak self] in
            guard let wait = self?.pendingDecisionWait,
                  let timeout = self?.pendingDecisionTimeout else {
                return
            }
            do {
                try await wait(timeout)
            } catch {
                return
            }
            guard let self,
                  self.pendingDecision?.identity == pending.identity else {
                return
            }
            if let result = self.pendingDecision?.resolvedResult,
               let current = self.pendingDecision {
                self.sendResolvedConfirmation(current, result: result)
                self.sendConfigurationAndResynchronize()
                self.schedulePendingTimeout(for: current)
                return
            }
            self.diagnosticsRecorder?.record(
                level: .warning,
                category: .rideAutomation,
                event: "pending_timeout",
                fields: [
                    "transition": String(pending.frame.transition.rawValue),
                    "rideGeneration": String(pending.identity.rideGeneration),
                    "decisionSequence": String(pending.identity.decisionSequence),
                ],
                captureId: nil
            )
            self.resolvePendingDecision(
                result: pending.expectedState == nil
                    ? .rejected
                    : .watchUnavailable
            )
        }
    }

    private func handleResynchronization(
        _ frame: RideAutomationFrame,
        deviceID: String
    ) {
        noteRideGeneration(frame.rideGeneration, deviceID: deviceID)
        noteDeviceMonotonic(frame.monotonicSeconds, deviceID: deviceID)
        if confirmedConfigurationGenerationByDevice[deviceID]
            != settingsStore.generation {
            sendConfiguration(rideGeneration: frame.rideGeneration)
        }
        if let pending = pendingDecision,
           pending.identity.deviceID == deviceID,
           pending.identity.rideGeneration == frame.rideGeneration,
           pending.resolvedResult != nil,
           frame.watermarkOrConfigGeneration == 0 {
            clearPendingDecision()
            return
        }
        guard frame.watermarkOrConfigGeneration != 0,
              let pending = pendingDecision,
              pending.identity.deviceID == deviceID,
              pending.identity.rideGeneration == frame.rideGeneration,
              pending.identity.decisionSequence ==
                frame.watermarkOrConfigGeneration else {
            return
        }
        restorePendingDecision(
            for: deviceID,
            provenIdentity: pending.identity
        )
    }

    private func sendConfiguration(rideGeneration: UInt32) {
        let settings = settingsStore.settings
        _ = bleManager.sendRideAutomationFrame(
            RideAutomationFrame(
                kind: .configuration,
                rideGeneration: rideGeneration,
                profileVersion: 1,
                watermarkOrConfigGeneration: settingsStore.generation,
                startMode: settings.startMode,
                autoPauseEnabled: settings.autoPauseEnabled,
                alertMode: settings.alertMode
            )
        )
    }

    @discardableResult
    private func sendPromptResponse(
        to request: RideAutomationFrame,
        result: RideAutomationResult
    ) -> Bool {
        sendResponse(
            to: request,
            kind: .promptResponse,
            result: result
        )
    }

    private func sendResolvedConfirmation(
        _ pending: RideAutomationPendingDecision,
        result: RideAutomationResult
    ) {
        guard bleManager.connectedDeviceID == pending.identity.deviceID else {
            return
        }
        sendResponse(
            to: pending.frame,
            kind: .confirmation,
            result: result,
            sessionID: pending.resolvedSessionID
        )
    }

    private func presentStartPrompt(
        identity: RideAutomationDecisionIdentity,
        frame: RideAutomationFrame
    ) {
        let shouldAlert = startPrompt?.identity != identity
        startPrompt = StartPrompt(identity: identity, frame: frame)
        promptSecondsRemaining = 30
        promptCountdownTask?.cancel()
        promptCountdownTask = Task { @MainActor [weak self] in
            for remaining in stride(from: 29, through: 0, by: -1) {
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    return
                }
                guard let self,
                      self.startPrompt?.identity == identity else { return }
                self.promptSecondsRemaining = remaining
            }
        }
        if shouldAlert, settingsStore.settings.alertMode != 2 {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            if settingsStore.settings.alertMode == 0 {
                AudioServicesPlaySystemSound(1007)
            }
        }
    }

    private func cancelPromptCountdown() {
        promptCountdownTask?.cancel()
        promptCountdownTask = nil
        promptSecondsRemaining = 0
    }

    private func noteDeviceMonotonic(
        _ seconds: UInt32,
        deviceID: String
    ) {
        guard let previous = latestDeviceMonotonicByDevice[deviceID] else {
            latestDeviceMonotonicByDevice[deviceID] = seconds
            return
        }
        let forward = seconds &- previous
        if forward < 0x8000_0000 {
            latestDeviceMonotonicByDevice[deviceID] = seconds
        }
    }

    private func noteRideGeneration(
        _ generation: UInt32,
        deviceID: String
    ) {
        if let previous = lastRideGenerationByDevice[deviceID],
           previous != generation {
            latestDeviceMonotonicByDevice[deviceID] = nil
            if let pending = pendingDecision,
               pending.identity.deviceID == deviceID,
               pending.identity.rideGeneration != generation {
                clearPendingDecision()
            }
        }
        lastRideGenerationByDevice[deviceID] = generation
    }

    private func isExpiredDecision(
        _ frame: RideAutomationFrame,
        deviceID: String
    ) -> Bool {
        guard let current = latestDeviceMonotonicByDevice[deviceID] else {
            return false
        }
        return RideAutomationMonotonicClock.isExpired(
            sampleSeconds: frame.monotonicSeconds,
            latestSeconds: current,
            maximumAgeSeconds: 10
        )
    }

    private func startPeriodicResynchronization() {
        guard resynchronizationTask == nil else { return }
        resynchronizationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    return
                }
                guard let self, bleManager.supportsRideAutomation else {
                    return
                }
                sendConfigurationAndResynchronize()
            }
        }
    }

    private func decisionConfigurationMatches(
        _ frame: RideAutomationFrame,
        deviceID: String
    ) -> Bool {
        let settings = settingsStore.settings
        return confirmedConfigurationGenerationByDevice[deviceID]
                == settingsStore.generation
            && frame.watermarkOrConfigGeneration == settingsStore.generation
            && frame.startMode == settings.startMode
            && frame.autoPauseEnabled == settings.autoPauseEnabled
            && frame.alertMode == settings.alertMode
    }

    private func handleConfigurationAcknowledgement(
        _ frame: RideAutomationFrame,
        deviceID: String
    ) {
        noteRideGeneration(frame.rideGeneration, deviceID: deviceID)
        noteDeviceMonotonic(frame.monotonicSeconds, deviceID: deviceID)
        let deviceSettings = RideDetectionSettings(
            startMode: frame.startMode,
            autoPauseEnabled: frame.autoPauseEnabled,
            alertMode: frame.alertMode
        )
        let matches = frame.result == .accepted
            && frame.watermarkOrConfigGeneration == settingsStore.generation
            && deviceSettings == settingsStore.settings
        if matches {
            diagnosticsRecorder?.record(
                category: .rideAutomation,
                event: "configuration_acknowledged",
                fields: [
                    "result": String(frame.result.rawValue),
                    "rideGeneration": String(frame.rideGeneration),
                    "sequence": String(frame.watermarkOrConfigGeneration),
                ]
            )
            confirmedConfigurationGenerationByDevice[deviceID] =
                frame.watermarkOrConfigGeneration
            confirmedDeviceSettings = deviceSettings
            watchAvailability?.setConfirmedRideDetectionSettings(
                deviceSettings,
                generation: frame.watermarkOrConfigGeneration
            )
            configurationRetryCountByDevice[deviceID] = 0
            return
        }
        // Rejections echo the device's current configuration, not the rejected
        // request's generation. A delayed older request can therefore report
        // our already-current values. Advancing the generation here creates a
        // feedback loop of stale queued requests and new persistent writes.
        // Keep an unconfirmed configuration unconfirmed; the normal periodic
        // resynchronization can obtain an accepted reply for this generation.
        if frame.result == .rejected,
           frame.watermarkOrConfigGeneration == settingsStore.generation,
           deviceSettings == settingsStore.settings {
            return
        }
        confirmedConfigurationGenerationByDevice[deviceID] = nil
        confirmedDeviceSettings = nil
        watchAvailability?.setConfirmedRideDetectionSettings(
            nil,
            generation: nil
        )
        if RideAutomationSerialNumber.isNewer(
                frame.watermarkOrConfigGeneration,
                than: settingsStore.generation
            ) {
            settingsStore.adoptDeviceSettings(
                deviceSettings,
                generation: frame.watermarkOrConfigGeneration
            )
            configurationRetryCountByDevice[deviceID] = 0
            return
        }
        if frame.watermarkOrConfigGeneration == settingsStore.generation {
            settingsStore.advanceGeneration(
                past: frame.watermarkOrConfigGeneration
            )
            return
        }
        let retryCount = configurationRetryCountByDevice[deviceID] ?? 0
        guard retryCount < 3 else {
            lastError = frame.result == .rejected ? .rejected : .stale
            return
        }
        configurationRetryCountByDevice[deviceID] = retryCount + 1
        diagnosticsRecorder?.record(
            level: .warning,
            category: .rideAutomation,
            event: "configuration_rejected",
            fields: [
                "result": String(frame.result.rawValue),
                "rideGeneration": String(frame.rideGeneration),
                "sequence": String(frame.watermarkOrConfigGeneration),
            ],
            captureId: nil
        )
        sendConfigurationAndResynchronize()
    }

    private func handleCancellation(
        _ frame: RideAutomationFrame,
        deviceID: String
    ) {
        let key = generationKey(
            deviceID: deviceID,
            generation: frame.rideGeneration
        )
        let highest = highestSequenceByGeneration[key] ?? 0
        if highest == 0 || RideAutomationSerialNumber.isNewer(
            frame.decisionSequence,
            than: highest
        ) {
            highestSequenceByGeneration[key] = frame.decisionSequence
        }
        trimWatermarks(keeping: key)
        guard let pending = pendingDecision,
              pending.identity.deviceID == deviceID,
              pending.identity.rideGeneration == frame.rideGeneration,
              pending.identity.decisionSequence == frame.decisionSequence else {
            _ = persistDecisionState(pending: pendingDecision)
            return
        }
        clearPendingDecision()
    }

    private func diagnosticFields(for frame: RideAutomationFrame)
        -> [String: String] {
        var fields: [String: String] = [
            "kind": String(frame.kind.rawValue),
            "transition": String(frame.transition.rawValue),
            "origin": String(frame.origin.rawValue),
            "result": String(frame.result.rawValue),
            "rideGeneration": String(frame.rideGeneration),
            "decisionSequence": String(frame.decisionSequence),
            "profileVersion": String(frame.profileVersion),
            "startMode": String(frame.startMode.rawValue),
            "autoPauseEnabled": String(frame.autoPauseEnabled),
            "sourceHealthMask": String(frame.sourceHealthMask),
        ]
        if let acknowledgedKind = frame.acknowledgedKind {
            fields["acknowledgedKind"] = String(acknowledgedKind.rawValue)
        }
        return fields
    }
}
