import Combine
import CoreLocation
import Foundation
import HealthKit

/// The primary iPhone recorder. It never launches, controls, or writes a Watch
/// workout. Available only on iOS 26; older OSes keep the existing mirror path.
@available(iOS 26.0, *)
@MainActor
final class PhoneWorkoutRecorder: NSObject, PhoneWorkoutRecording {
    enum RecorderError: Error {
        case unavailable, identityMismatch, ambiguousFinish
    }
    nonisolated static let ownerMetadataKey = "org.bicino.recordingOwner.v1"
    nonisolated static let segmentMetadataKey = "org.bicino.phoneSegment.v1"
    /// The Watch workout this iPhone recording continues. Both stay separate
    /// HealthKit workouts; this links them without changing either.
    nonisolated static let continuesWatchWorkoutMetadataKey = "org.bicino.continuesWatchWorkout.v1"

    let store = WorkoutMetricsStore()
    private(set) var record: WorkoutRecordingRecord?
    private(set) var message: String?
    private let healthStore: HKHealthStore
    private let savedWorkoutLookup: (@MainActor (UUID) async throws -> HKWorkout?)?
    private let finishWorkoutCallback: @MainActor (HKLiveWorkoutBuilder, @escaping @Sendable (HKWorkout?, Error?) -> Void) -> Void
    private let nativeTransitionWrite: @MainActor (HKLiveWorkoutBuilder, HKWorkoutEvent) async throws -> Void
    private var recoveryAttachmentPending = false
    private let persistence: any WorkoutRecordingPersisting
    private let onRecoveredMirror: (HKWorkoutSession) -> Void
    private let canStartAfterAuthorization: (WorkoutRecordingRecord) -> Bool
    private let isApplicationActive: () -> Bool
    private let requestLocationAuthorization: () -> Void
    private let requestHealthAuthorization: (@MainActor (Set<HKSampleType>, Set<HKObjectType>) async throws -> Void)?
    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    private var routeBuilder: HKWorkoutRouteBuilder?
    private var locationSubscription: AnyCancellable?
    private var timer: Task<Void, Never>?
    private var controlTimeout: Task<Void, Never>?
    private var finalization: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    // The Watch's shared reducer owns the session state. Every change is an
    // event; recovery rebuilds the reducer from idle (adoptLifecycle).
    private var lifecycle = WorkoutLifecycleReducer()
    private var state: WorkoutSessionStateV1 { lifecycle.state }
    private var sequence: UInt64 = 0
    private var token: UInt16 = 1
    private var generation = UUID()
    private var collectionStarted = false
    private var collectionEnded = false
    private var finishAttempted = false
    private var routeWriteFailed = false
    private var distanceWriteFailed = false
    private var cyclingMetricsWriteFailed = false
    private var capturesGPSSpeed = false
    private var speedBuffer = WorkoutCyclingSpeedBuffer()
    private var elevationGain = WorkoutCyclingElevationGain()
    private var recoveredRoute = false
    private var insertedRoutePoints = 0
    private var startDate: Date?
    private var nativeTransitionTask: Task<Void, Error>?
    private var nativeTransitionTaskID: UUID?
    private var nativeTransitionGeneration: UInt64 = 0
#if DEBUG
    private var lastBuilderDebugCheckpoint: NSDictionary?
#endif
    private var endDate: Date?
    private var lastLocation: CLLocation?
    private var latestLocation: CLLocation?
    private var timestampGate: WorkoutRouteTimestampGate?
    private var locationQueue = WorkoutRouteBatchQueue<LocationWrite>()
    private var segments = WorkoutSegmentAccumulator()
    private var pendingTransitionOrigin: WorkoutTransitionOrigin?
    private var pauseOrigin: WorkoutTransitionOrigin?
    private var lastTransitionOrigin: WorkoutTransitionOrigin?
    private var lastTransitionAt: Date?
    // A locked-device save can succeed without returning a readable object.
    private var saveConfirmed = false
    private var savedWorkout: HKWorkout?

    private struct LocationWrite {
        let location: CLLocation
        let distance: HKQuantitySample?
    }
    private struct SegmentBoundary: Codable {
        let completed: WorkoutCompletedSegmentV1
        let elapsed: TimeInterval
        let distance: Double?
    }

    init(
        persistence: any WorkoutRecordingPersisting,
        locations: AnyPublisher<CLLocation?, Never>,
        healthStore: HKHealthStore = HKHealthStore(),
        onRecoveredMirror: @escaping (HKWorkoutSession) -> Void = { _ in },
        canStartAfterAuthorization: @escaping (WorkoutRecordingRecord) -> Bool = { _ in true },
        isApplicationActive: @escaping () -> Bool = { true },
        requestLocationAuthorization: @escaping () -> Void = {},
        finishWorkoutCallback: @escaping @MainActor (HKLiveWorkoutBuilder, @escaping @Sendable (HKWorkout?, Error?) -> Void) -> Void = { builder, completion in
            builder.finishWorkout(completion: completion)
        },
        savedWorkoutLookup: (@MainActor (UUID) async throws -> HKWorkout?)? = nil,
        nativeTransitionWrite: @escaping @MainActor (HKLiveWorkoutBuilder, HKWorkoutEvent) async throws -> Void = { builder, event in
            try await builder.addWorkoutEvents([event])
        },
        requestHealthAuthorization: (@MainActor (Set<HKSampleType>, Set<HKObjectType>) async throws -> Void)? = nil
    ) {
        self.persistence = persistence
        self.healthStore = healthStore
        self.finishWorkoutCallback = finishWorkoutCallback
        self.savedWorkoutLookup = savedWorkoutLookup
        self.nativeTransitionWrite = nativeTransitionWrite
        self.onRecoveredMirror = onRecoveredMirror
        self.canStartAfterAuthorization = canStartAfterAuthorization
        self.isApplicationActive = isApplicationActive
        self.requestLocationAuthorization = requestLocationAuthorization
        self.requestHealthAuthorization = requestHealthAuthorization
        super.init()
        store.recordingOwner = .iphone
        locationSubscription = locations.sink { [weak self] location in
            guard let location else { return }
            self?.receive(location)
        }
    }

    deinit {
        timer?.cancel()
        nativeTransitionTask?.cancel()
        controlTimeout?.cancel()
        finalization?.cancel()
        flushTask?.cancel()
    }

    func start(_ requested: WorkoutRecordingRecord) async {
        guard session == nil, record == nil, requested.owner == .iphone,
              requested.phase == .starting else { return }
        resetFinished()
        record = requested
        message = nil
        store.beginLocalWorkout()
        applyLifecycle(.requestStart)
        publish()
        do {
            guard HKHealthStore.isHealthDataAvailable() else { throw RecorderError.unavailable }
            let share = Self.startShareTypes(includingLaterOptionalTypes: isApplicationActive())
            let read: Set<HKObjectType> = [HKObjectType.workoutType(), Self.distanceType, Self.heartRateType, Self.energyType]
            if let requestHealthAuthorization {
                try await requestHealthAuthorization(share, read)
            } else {
                try await healthStore.requestAuthorization(toShare: share, read: read)
            }
            guard healthStore.authorizationStatus(for: HKObjectType.workoutType()) == .sharingAuthorized else {
                throw HKError(.errorAuthorizationDenied)
            }
            guard canStartAfterAuthorization(requested) else { throw RecorderError.identityMismatch }
            requestLocationAuthorization()
            let configuration = HKWorkoutConfiguration()
            configuration.activityType = .cycling
            configuration.locationType = .outdoor
            let session = try HKWorkoutSession(healthStore: healthStore, configuration: configuration)
            let builder = session.associatedWorkoutBuilder()
            self.session = session
            self.builder = builder
            session.delegate = self
            builder.delegate = self
            builder.shouldCollectWorkoutEvents = true
            configureDataSource(builder, configuration: configuration)
            // The same identity is used on recovery and for save reconciliation.
            // Never construct a replacement builder for an interrupted ride.
            var metadata: [String: Any] = [
                HKMetadataKeyExternalUUID: requested.sessionID.uuidString,
                Self.ownerMetadataKey: WorkoutRecordingOwner.iphone.rawValue
            ]
            if let continued = requested.continuation?.watch.sessionID {
                metadata[Self.continuesWatchWorkoutMetadataKey] = continued.uuidString
            }
            try await builder.addMetadata(metadata)
            let date = Date()
            // Build from the current record: the coordinator may have stored
            // late Watch-part data while authorization was pending.
            guard var next = record, next.sessionID == requested.sessionID else {
                throw RecorderError.identityMismatch
            }
            next.proposedStart = date
            try persist(next)
            startDate = date
            timestampGate = WorkoutRouteTimestampGate(workoutStart: date)
            segments.reset(workoutStart: date)
            attachRouteBuilder(builder)
            session.prepare()
            session.startActivity(with: date)
            try await builder.beginCollection(at: date)
            guard self.session === session else { return }
            collectionStarted = true
            if var confirmed = record, confirmed.sessionID == requested.sessionID {
                confirmed.confirmStart(at: date)
                // Once collection has started a bookkeeping failure must never
                // run the setup-failure discard path.
                record = confirmed
                do { try persist(confirmed) }
                catch { message = String(localized: "Workout continues, but recovery bookkeeping could not be updated. Keep Bicino running.") }
            }
            startTimer()
            publish()
        } catch {
            // A failed setup never masquerades as a recorded/saved workout.
            // Only this local, not-yet-established primary session is cleaned up.
            builder?.discardWorkout()
            routeBuilder?.discard()
            session?.end()
            session?.delegate = nil
            session = nil
            builder = nil
            routeBuilder = nil
            if let current = record {
                if current.continuation != nil {
                    // The coordinator replaces this reservation with the
                    // original Watch record in one atomic write. Deleting it
                    // first could leave the ride with no recorder at all.
                    record = nil
                } else {
                    do { try persistence.clear(sessionID: current.sessionID); record = nil }
                    catch { message = String(localized: "Workout setup failed and its recovery record could not be cleared. Reopen Bicino before starting again.") }
                }
            }
            message = message ?? String(localized: "iPhone workout could not start. Allow Workouts in Settings › Health › Apps › Bicino, then try again.")
            // As before the reducer, a failed start always ends failed, even if a
            // discard during startup already ended the recording.
            if !applyLifecycle(.fail) { adoptLifecycle(.failed) }
            store.failSession(error: Self.safeError(error))
            store.recordingMessage = message
        }
    }

    /// Called before ANY new start, including on an ordinary cold launch.
    /// A missing/corrupt record is not proof that HealthKit has no primary session.
    func recover(expected: WorkoutRecordingRecord?) async throws {
        if let session {
            guard recoveryAttachmentPending else { return }
            guard let builder, let record,
                  expected == nil || (expected?.owner == .iphone && expected?.sessionID == record.sessionID) else {
                throw RecorderError.identityMismatch
            }
            try await attachRecoveredPrimarySession(session, builder: builder, record: record)
            return
        }
        let recovered: HKWorkoutSession?
        do {
            recovered = try await withCheckedThrowingContinuation { continuation in
                healthStore.recoverActiveWorkoutSession { session, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: session) }
                }
            }
        } catch {
#if DEBUG
            let native = error as NSError
            NSLog("Bicino native recovery failed: HealthKit=%d code=%ld",
                  native.domain == HKErrorDomain, native.code)
#endif
            throw error
        }
#if DEBUG
        let matchesExpectedStart = recovered?.startDate.flatMap { nativeStart in
            expected?.startedAt.map { abs(nativeStart.timeIntervalSince($0)) < 2 }
        } ?? false
        NSLog("Bicino native recovery result: type=%ld state=%ld owner=%@ startMatchesOwner=%d",
              recovered?.type.rawValue ?? -1, recovered?.state.rawValue ?? -1,
              expected?.owner.rawValue ?? "none", matchesExpectedStart)
#endif
        if let recovered, recovered.type == .mirrored {
            onRecoveredMirror(recovered)
            if let expected, expected.owner == .iphone {
                // A reservation that never started has no iPhone session;
                // the mirror is Apple Watch's. Anything else is ambiguous.
                guard expected.unstartedPhoneReservation else {
                    throw RecorderError.identityMismatch
                }
                try releaseUnstartedReservation(expected)
            }
            return
        }
        guard let recovered else {
            guard let expected, expected.owner == .iphone else { return }
            if expected.unstartedPhoneReservation {
                // No active native session and no path to a HealthKit save.
                try releaseUnstartedReservation(expected)
                return
            }
            record = expected
            store.beginLocalWorkout()
            startDate = expected.startedAt
            if expected.phase == .finished {
                saveConfirmed = expected.finishedChoice == .save
                if expected.finishedChoice == .save,
                   let workout = try? await findSavedWorkout(id: expected.sessionID) {
                    savedWorkout = workout
                    startDate = workout.startDate
                    endDate = workout.endDate
                }
                adoptLifecycle(.ended, choice: expected.finishedChoice)
                publish()
                return
            }
            if expected.finishChoice == .discard {
                try complete(.discard)
                return
            }
            // Finishing may have committed to HealthKit immediately before a
            // crash. Query the original identity; never re-record the workout.
            if let workout = try await findSavedWorkout(id: expected.sessionID) {
                savedWorkout = workout
                saveConfirmed = true
                startDate = workout.startDate
                endDate = workout.endDate
                var next = expected
                next.finishChoice = .save
                try persist(next)
                try complete(.save)
                return
            }
            adoptLifecycle(.ending)
            message = String(localized: "The iPhone recording could not be recovered. Its save status is unknown; check Apple Health. Bicino will not create a duplicate recording.")
            var unresolved = expected
            unresolved.phase = .unresolved
            try persist(unresolved)
            publish(error: .finalSummaryUnavailable)
            throw RecorderError.ambiguousFinish
        }
        guard recovered.type == .primary else { throw RecorderError.identityMismatch }
        let builder = recovered.associatedWorkoutBuilder()
        guard builder.metadata[Self.ownerMetadataKey] as? String == WorkoutRecordingOwner.iphone.rawValue,
              let identifier = builder.metadata[HKMetadataKeyExternalUUID] as? String,
              let id = UUID(uuidString: identifier),
              expected == nil || (expected?.owner == .iphone && expected?.sessionID == id),
              recovered.workoutConfiguration.activityType == .cycling else {
            throw RecorderError.identityMismatch
        }
        var next = expected ?? WorkoutRecordingRecord(
            owner: .iphone, sessionID: id, requestedAt: recovered.startDate ?? Date()
        )
        if let start = recovered.startDate ?? builder.startDate ?? next.startedAt ?? next.proposedStart {
            next.confirmStart(at: start)
        }
        try await attachRecoveredPrimarySession(recovered, builder: builder, record: next)
    }

    /// Completes attachment only after the original builder's pending events
    /// have durable receipts. Retain this same attachment when a write fails.
    func attachRecoveredPrimarySession(
        _ recovered: HKWorkoutSession, builder: HKLiveWorkoutBuilder,
        record next: WorkoutRecordingRecord
    ) async throws {
        let id = next.sessionID
        guard let date = next.startedAt else { throw RecorderError.identityMismatch }
        try persist(next)
        self.session = recovered
        self.builder = builder
        startDate = date
        collectionStarted = builder.startDate != nil
        collectionEnded = builder.endDate != nil
        finishAttempted = next.saveAttempted
        recovered.delegate = self
        builder.delegate = self
        recordBuilderDebugCheckpoint(reason: "recoveredBeforeDataSource")
        configureDataSource(builder, configuration: recovered.workoutConfiguration)
        recoveryAttachmentPending = true
        try await drainNativeTransitions(builder: builder, sessionID: id)
        guard self.session === recovered, self.builder === builder,
              record?.sessionID == id else { throw RecorderError.identityMismatch }
        store.beginLocalWorkout()
        generation = UUID()
        sequence = 0
        token = UInt16.random(in: 1...UInt16.max)
        recoveredRoute = true
        attachRouteBuilder(builder)
        // Do not bridge a crash/location gap or admit delayed pre-recovery GPS.
        timestampGate = WorkoutRouteTimestampGate(workoutStart: Date())
        restoreSegments(builder)
        if next.phase == .finished {
            saveConfirmed = next.finishedChoice == .save
            // A terminal tombstone must never re-enter finishWorkout.
            if next.finishedChoice == .discard { builder.discardWorkout(); routeBuilder?.discard() }
            recovered.end()
            adoptLifecycle(.ended, choice: next.finishedChoice)
            recoveryAttachmentPending = false
            publish()
            return
        }
        switch recovered.state {
        case .running: adoptLifecycle(.running)
        case .paused: adoptLifecycle(.paused); pauseOrigin = .unknown
        case .stopped, .ended:
            adoptLifecycle(.ending)
            endDate = recovered.endDate ?? Date()
        case .notStarted, .prepared:
            adoptLifecycle(.starting)
        @unknown default: throw RecorderError.identityMismatch
        }
        recoveryAttachmentPending = false
        publish()
        startTimer()
        if let choice = next.finishChoice {
            finish(choice)
        } else if state == .ending || state == .starting {
            message = String(localized: "An interrupted iPhone workout needs attention. Choose End and Save or Discard; Bicino will not start a second session.")
            store.recordingMessage = message
        }
    }

    func pause() { requestTransition(.pause) }
    func resume() { requestTransition(.resume) }

    private func requestTransition(_ control: WorkoutControlV1) {
        guard let session, record?.finishChoice == nil,
              record?.pendingNativeTransitions?.isEmpty != false,
              (control == .pause && state == .running) || (control == .resume && state == .paused) else { return }
        store.releasePendingSegmentForLifecycleControl()
        guard store.markPendingControl(control) else { return }
        pendingTransitionOrigin = .manual
        if control == .pause { session.pause() } else { session.resume() }
        let id = record?.sessionID
        controlTimeout?.cancel()
        controlTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self, record?.sessionID == id,
                  store.presentation.pendingControl == control else { return }
            pendingTransitionOrigin = nil
            store.failPendingControl(control, error: .sessionFailed)
            message = String(localized: "iPhone did not confirm the workout control. Check the current state before trying again.")
            store.recordingMessage = message
        }
    }

    func markSegment() {
        let endedAt = Date()
        guard let builder, state == .running, record?.finishChoice == nil,
              let candidate = segments.candidate(
                endedAt: endedAt, cumulativeElapsedTime: builder.elapsedTime(at: endedAt),
                cumulativeDistanceMeters: distanceMeters,
                cumulativeDistanceSource: .iPhoneLocation
              ), store.markPendingControl(.markSegment, sequence: sequence) else { return }
        let id = record?.sessionID
        let segmentSequence = sequence
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let metadata = try WorkoutRecordingMetadataCodec.encode(SegmentBoundary(
                    completed: candidate.completedSegment,
                    elapsed: candidate.cumulativeElapsedTime,
                    distance: candidate.cumulativeDistanceMeters
                ))
                let event = HKWorkoutEvent(
                    type: .segment,
                    dateInterval: DateInterval(start: candidate.completedSegment.startedAt, end: candidate.completedSegment.endedAt),
                    metadata: [Self.segmentMetadataKey: metadata]
                )
                try await builder.addWorkoutEvents([event])
                guard self.builder === builder, record?.sessionID == id else { return }
                _ = segments.commit(candidate)
                // A local successful HealthKit write is the acknowledgement.
                acknowledgeSegment(sequence: segmentSequence)
                publish()
            } catch {
                guard record?.sessionID == id else { return }
                acknowledgeSegment(sequence: segmentSequence, error: .segmentMarkFailed)
            }
        }
    }

    func finish(_ choice: WorkoutRecordingDisposition) {
        guard let record, let session, let next = record.finishing(choice),
              finalization == nil, store.presentation.pendingControl != .markSegment else { return }
        if choice == .save,
           record.pendingNativeTransitions?.isEmpty == false || store.presentation.pendingControl != nil {
            message = String(localized: "The workout transition is still being recorded. Wait or reopen Bicino to recover it before saving.")
            store.recordingMessage = message
            return
        }
        if choice == .save, !collectionStarted {
            message = String(localized: "This recording has not started collecting. Wait for startup, or explicitly discard the interrupted setup.")
            store.recordingMessage = message
            return
        }
        var admitted = next
        if choice == .discard {
            nativeTransitionTask?.cancel()
            nativeTransitionTask = nil
            nativeTransitionTaskID = nil
            admitted.pendingNativeTransitions = nil
        }
        do { try persist(admitted) }
        catch {
            message = String(localized: "The finish choice could not be stored safely. The workout has not been stopped. Try again after unlocking iPhone.")
            store.recordingMessage = message
            return
        }
        controlTimeout?.cancel()
        endDate = session.endDate ?? endDate ?? Date()
        lastLocation = nil
        applyLifecycle(.requestEnd(Self.finishDisposition(choice)))
        _ = store.markPendingControl(choice == .save ? .endAndSave : .discard)
        publish()
        switch session.state {
        case .stopped, .ended: beginFinalization()
        case .notStarted, .prepared:
            // No collected workout exists to save. A discard remains explicit.
            if choice == .discard { beginFinalization() }
            else {
                message = String(localized: "The recovered workout never started collecting. Discard it after checking Health.")
                store.recordingMessage = message
            }
        case .running, .paused: session.stopActivity(with: endDate)
        @unknown default: break
        }
    }

    private func beginFinalization() {
        guard finalization == nil, let builder, let session,
              let record, let choice = record.finishChoice else { return }
        let id = record.sessionID
        finalization = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { finalization = nil }
            do {
                if let flushTask { await flushTask.value }
                guard self.record?.sessionID == id, self.builder === builder else { return }
                if choice == .discard {
                    // Never call finishWorkout on any discard path or retry.
                    speedBuffer = WorkoutCyclingSpeedBuffer()
                    elevationGain = WorkoutCyclingElevationGain()
                    routeBuilder?.discard()
                    builder.discardWorkout()
                } else {
                    if !collectionEnded {
                        guard collectionStarted else { throw RecorderError.ambiguousFinish }
                        try await builder.endCollection(at: endDate ?? Date())
                        collectionEnded = true
                    }
                    if routeWriteFailed && !recoveredRoute && insertedRoutePoints == 0 { routeBuilder?.discard() }
                    if saveConfirmed {
                        // HealthKit already confirmed success; only the local
                        // tombstone write failed. Do not require read permission
                        // or call finishWorkout again to retry that disk write.
                    } else if finishAttempted {
                        guard let existing = try await findSavedWorkout(id: id) else {
                            throw RecorderError.ambiguousFinish
                        }
                        savedWorkout = existing
                        saveConfirmed = true
                    } else {
                        // A recovered recorder cannot measure the climb before recovery.
                        let gain = recoveredRoute ? nil : elevationGain.meters
                        let exported = await WorkoutCyclingHealthKitExport.write(
                            elevationGainMeters: gain, speeds: speedBuffer.take(),
                            to: builder, healthStore: healthStore, endDate: endDate ?? Date()
                        )
                        cyclingMetricsWriteFailed = cyclingMetricsWriteFailed || !exported
                        // Whether route points were saved, for Strava upload.
                        await WorkoutRouteRecordedMark.write(
                            WorkoutAssociatedRoutePolicy.routeStatus(
                                hasRouteBuilder: routeBuilder != nil,
                                insertedPointCount: insertedRoutePoints,
                                routeSavingFailed: routeWriteFailed,
                                mayContainExistingRouteData: recoveredRoute
                            ),
                            to: builder
                        )
                        // Set before calling out: a failed/ambiguous completion
                        // is reconciled, not blindly retried or rebuilt.
                        var attempted = self.record ?? record
                        attempted.saveAttempted = true
                        try persist(attempted)
                        finishAttempted = true
                        savedWorkout = try await finishWorkout(builder)
                        saveConfirmed = true
                    }
                }
                try complete(choice)
                session.end()
                session.delegate = nil
                self.session = nil
                self.builder = nil
                routeBuilder = nil
                timer?.cancel()
                timer = nil
                // complete(.save) published the builder's final statistics.
                // A locked save can return no readable workout; preserve that
                // snapshot after releasing the only remaining metric source.
                if choice == .discard || savedWorkout != nil { publish() }
            } catch {
                guard self.record?.sessionID == id else { return }
                message = String(localized: "iPhone could not confirm the finish. Unlock it and retry the same finish choice. Check Apple Health before recording again.")
                store.recordingMessage = message
                // Keep the original session/builder and immutable disposition.
                // A failed save never enables a new recording or a discard.
                store.failPendingControl(choice == .save ? .endAndSave : .discard, error: .terminalChoiceUnconfirmed)
                publish(error: .terminalChoiceUnconfirmed)
            }
        }
    }

    private func complete(_ choice: WorkoutRecordingDisposition) throws {
        guard let record, let next = record.finished(choice) else { throw RecorderError.identityMismatch }
        try persist(next)
        // Recovery can complete a recording it never saw running.
        if !lifecycle.apply(.sessionEnded) { adoptLifecycle(.ended, choice: choice) }
        message = choice == .save && (routeWriteFailed || distanceWriteFailed || cyclingMetricsWriteFailed)
            ? String(localized: "Workout saved, but some GPS data could not be written. Review the ride in Apple Health.")
            : nil
        publish()
    }

    /// Applies a rider request or a HealthKit-confirmed change to the shared
    /// reducer. A refused event leaves the state unchanged.
    @discardableResult
    private func applyLifecycle(_ event: WorkoutLifecycleEvent) -> Bool {
        let applied = lifecycle.apply(event)
#if DEBUG
        if !applied {
            NSLog("Bicino recorder ignored lifecycle event %@ in state %@",
                  String(describing: event), state.rawValue)
        }
#endif
        return applied
    }

    /// HealthKit confirmed a pause or resume. A session confirmed paused while
    /// still starting passes through running, as the Watch's recovery does.
    private func confirmNativeState(paused: Bool) -> Bool {
        guard paused else { return applyLifecycle(.sessionRunning) }
        if state == .starting { applyLifecycle(.sessionRunning) }
        return applyLifecycle(.sessionPaused)
    }

    /// Recovery adopts the state that HealthKit or the durable record reports
    /// without replaying the ride: rebuild the reducer from idle along the
    /// legal path to that state, as the Watch does.
    private func adoptLifecycle(_ target: WorkoutSessionStateV1,
                                choice: WorkoutRecordingDisposition? = nil) {
        var adopted = WorkoutLifecycleReducer()
        let disposition = choice.map(Self.finishDisposition)
        switch target {
        case .idle:
            break
        case .starting:
            adopted.apply(.requestStart)
        case .running:
            adopted.apply(.requestStart)
            adopted.apply(.sessionRunning)
        case .paused:
            adopted.apply(.requestStart)
            adopted.apply(.sessionRunning)
            adopted.apply(.sessionPaused)
        case .ending:
            adopted.apply(.requestStart)
            if let disposition { adopted.apply(.requestEnd(disposition)) }
            else { adopted.apply(.sessionStopped) }
        case .ended:
            adopted.apply(.requestStart)
            adopted.apply(.requestEnd(disposition ?? .save))
            adopted.apply(.sessionEnded)
        case .failed:
            adopted.apply(.requestStart)
            adopted.apply(.fail)
        }
        lifecycle = adopted
    }

    private static func finishDisposition(_ choice: WorkoutRecordingDisposition) -> WorkoutFinishDisposition {
        switch choice {
        case .save: .save
        case .discard: .discard
        }
    }

    func resetFinished() {
        nativeTransitionTask?.cancel()
        nativeTransitionTask = nil
        nativeTransitionTaskID = nil
        guard record == nil || record?.phase == .finished else { return }
        timer?.cancel(); timer = nil
        controlTimeout?.cancel(); controlTimeout = nil
        session = nil; builder = nil; routeBuilder = nil
        record = nil; lifecycle = WorkoutLifecycleReducer(); message = nil
        sequence = 0; generation = UUID(); token = UInt16.random(in: 1...UInt16.max)
        collectionStarted = false; collectionEnded = false; finishAttempted = false
        routeWriteFailed = false; distanceWriteFailed = false; recoveredRoute = false
        cyclingMetricsWriteFailed = false; capturesGPSSpeed = false
        speedBuffer = WorkoutCyclingSpeedBuffer(); elevationGain = WorkoutCyclingElevationGain()
        insertedRoutePoints = 0; savedWorkout = nil; saveConfirmed = false
        recoveryAttachmentPending = false
        startDate = nil; endDate = nil; latestLocation = nil; lastLocation = nil
        locationQueue.reset(); segments = WorkoutSegmentAccumulator()
        timestampGate = nil; pauseOrigin = nil; lastTransitionOrigin = nil; lastTransitionAt = nil
        _ = store.resetTerminalPresentation()
        store.recordingMessage = nil
    }

    private func persist(_ next: WorkoutRecordingRecord) throws {
        try persistence.save(next)
        record = next
    }

    /// A Continue on iPhone reservation is replaced by the coordinator's
    /// atomic write of the Watch record, never deleted first.
    private func releaseUnstartedReservation(_ expected: WorkoutRecordingRecord) throws {
        if expected.continuation == nil { try persistence.clear(sessionID: expected.sessionID) }
        record = nil
    }

    func updateContinuation(_ continuation: WorkoutRideContinuation) -> Bool {
        guard var next = record,
              next.continuation?.watch.sessionID == continuation.watch.sessionID else { return false }
        next.continuation = continuation
        guard next.isValid else { return false }
        do { try persist(next) } catch { return false }
        return true
    }

    private func configureDataSource(_ builder: HKLiveWorkoutBuilder, configuration: HKWorkoutConfiguration) {
        let source = builder.dataSource
            ?? HKLiveWorkoutDataSource(healthStore: healthStore, workoutConfiguration: configuration)
        // GPS distance is written exactly once by the pipeline below. Do not
        // simultaneously collect system-generated cycling distance samples.
        source.disableCollection(for: Self.distanceType)
        capturesGPSSpeed = WorkoutCyclingHealthKitExport.canWriteSpeed(to: healthStore)
        if builder.dataSource == nil { builder.dataSource = source }
    }

    private static let nativeTransitionMetadataKey = "bicinoPhoneNativeTransitionID.v1"

    private func recordNativeTransition(paused: Bool, at date: Date) async throws {
        guard let builder, let record, !builder.shouldCollectWorkoutEvents else { return }
        let intent = WorkoutNativeTransitionIntent(id: UUID(), paused: paused, capturedAt: date)
        guard let next = record.addingNativeTransition(intent) else {
            throw RecorderError.identityMismatch
        }
        try persist(next)
        try await drainNativeTransitions(builder: builder, sessionID: record.sessionID)
    }

    private func drainNativeTransitions(builder: HKLiveWorkoutBuilder, sessionID: UUID) async throws {
        if let task = nativeTransitionTask { try await task.value; return }
        let attemptID = UUID()
        nativeTransitionTaskID = attemptID
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if nativeTransitionTaskID == attemptID {
                    nativeTransitionTask = nil
                    nativeTransitionTaskID = nil
                }
            }
            while self.builder === builder, record?.sessionID == sessionID,
                  record?.finishChoice != .discard,
                  let intent = record?.pendingNativeTransitions?.first {
                try Task.checkCancellation()
                let type: HKWorkoutEventType = intent.paused ? .pause : .resume
                let alreadyWritten = builder.workoutEvents.contains {
                    $0.metadata?[Self.nativeTransitionMetadataKey] as? String == intent.id.uuidString
                        || ($0.type == type && $0.dateInterval.start == intent.capturedAt)
                }
                if !alreadyWritten {
                    try await nativeTransitionWrite(builder, HKWorkoutEvent(
                        type: type, dateInterval: DateInterval(start: intent.capturedAt, duration: 0),
                        metadata: [Self.nativeTransitionMetadataKey: intent.id.uuidString]
                    ))
                }
                guard self.builder === builder, var next = record,
                      next.sessionID == sessionID, next.finishChoice != .discard else { return }
                next.pendingNativeTransitions?.removeAll { $0.id == intent.id }
                if next.pendingNativeTransitions?.isEmpty == true { next.pendingNativeTransitions = nil }
                try persist(next)
            }
        }
        nativeTransitionTask = task
        try await task.value
    }

    private func recordBuilderDebugCheckpoint(reason: String) {
#if DEBUG
        guard let builder else { return }
        let events = builder.workoutEvents
        let fields: [String: Any] = [
            "schema": 1, "reason": reason, "state": state.rawValue,
            "nativeState": session?.state.rawValue ?? -1,
            "builderSessionState": builder.workoutSession?.state.rawValue ?? -1,
            "builderSessionMatches": builder.workoutSession === session,
            "hasDataSource": builder.dataSource != nil,
            "collectsWorkoutEvents": builder.shouldCollectWorkoutEvents,
            "collectionStarted": collectionStarted,
            "collectionEnded": collectionEnded,
            "hasBuilderStart": builder.startDate != nil,
            "hasBuilderEnd": builder.endDate != nil,
            "eventCount": events.count,
            "pauseCount": events.filter { $0.type == .pause }.count,
            "resumeCount": events.filter { $0.type == .resume }.count,
        ]
        let checkpoint = NSDictionary(dictionary: fields)
        guard lastBuilderDebugCheckpoint != checkpoint else { return }
        lastBuilderDebugCheckpoint = checkpoint
        var persisted = fields
        persisted["capturedAt"] = Date().timeIntervalSince1970
        UserDefaults.standard.set(persisted, forKey: "bicino.debug.phoneWorkoutBuilder.v1")
#endif
    }

    private func attachRouteBuilder(_ builder: HKLiveWorkoutBuilder) {
        guard healthStore.authorizationStatus(for: HKSeriesType.workoutRoute()) == .sharingAuthorized else { return }
        routeBuilder = builder.seriesBuilder(for: HKSeriesType.workoutRoute()) as? HKWorkoutRouteBuilder
    }

    private func receive(_ location: CLLocation) {
        guard state == .running, record?.finishChoice == nil, collectionStarted,
              let startDate, timestampGate?.accepts(location.timestamp) == true,
              Date().timeIntervalSince(location.timestamp) <= WorkoutRouteCaptureLifecycle.maximumLateness,
              WorkoutRoutePointFilter.accepts(WorkoutRoutePointCandidate(
                latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
                capturedAt: location.timestamp, horizontalAccuracy: location.horizontalAccuracy,
                verticalAccuracy: location.verticalAccuracy
              ), workoutStart: startDate, now: Date()),
              latestLocation.map({ location.timestamp > $0.timestamp }) ?? true else { return }
        var sample: HKQuantitySample?
        var hasMovingSegment = false
        if let previous = lastLocation {
            let interval = location.timestamp.timeIntervalSince(previous.timestamp)
            let distance = location.distance(from: previous)
            if interval <= WorkoutRouteCaptureLifecycle.maximumSegmentGap,
               WorkoutRouteSegmentFilter.accepts(distanceMeters: distance, interval: interval),
               // Avoid summing stationary GPS drift into a cycling workout.
               location.speed > 0.5 || distance > max(previous.horizontalAccuracy, location.horizontalAccuracy) {
                hasMovingSegment = true
                if healthStore.authorizationStatus(for: Self.distanceType) == .sharingAuthorized {
                    sample = HKQuantitySample(
                        type: Self.distanceType, quantity: HKQuantity(unit: .meter(), doubleValue: distance),
                        start: previous.timestamp, end: location.timestamp
                    )
                }
            }
        }
        let speedObservation = WorkoutCyclingSpeedObservation(
            metersPerSecond: location.speed, timestamp: location.timestamp
        )
        if location.timestamp > startDate, location.timestamp <= Date() {
            if !recoveredRoute, (speedObservation?.metersPerSecond ?? 0) > 0.5 || hasMovingSegment {
                elevationGain.record(altitude: location.altitude, accuracy: location.verticalAccuracy, at: location.timestamp)
            }
            if capturesGPSSpeed, let speedObservation { speedBuffer.record(speedObservation) }
        }
        latestLocation = location
        lastLocation = location
        guard locationQueue.append(contentsOf: [LocationWrite(location: location, distance: sample)]) else {
            routeWriteFailed = true
            distanceWriteFailed = true
            message = String(localized: "GPS writing fell behind. The workout continues, but its route or distance may be incomplete.")
            store.recordingMessage = message
            return
        }
        guard flushTask == nil else { return }
        let expectedGeneration = generation
        flushTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if generation == expectedGeneration { flushTask = nil } }
            while generation == expectedGeneration, !Task.isCancelled, !locationQueue.isEmpty, let builder {
                let batch = locationQueue.takeNextBatch()
                if let routeBuilder, !routeWriteFailed {
                    do {
                        try await routeBuilder.insertRouteData(batch.map(\.location))
                        guard generation == expectedGeneration else { return }
                        insertedRoutePoints += batch.count
                    } catch { routeWriteFailed = true }
                }
                let samples = batch.compactMap(\.distance)
                if !samples.isEmpty, !distanceWriteFailed {
                    do { try await builder.addSamples(samples) }
                    catch { distanceWriteFailed = true }
                }
                guard generation == expectedGeneration else { return }
                locationQueue.markInserted(count: batch.count)
                if routeWriteFailed || distanceWriteFailed {
                    message = String(localized: "Some GPS samples could not be written. The workout continues, but its route or distance may be incomplete.")
                }
                publish()
            }
        }
    }

    private var distanceMeters: Double? {
        let quantity = savedWorkout?.statistics(for: Self.distanceType)?.sumQuantity()
            ?? builder?.statistics(for: Self.distanceType)?.sumQuantity()
        return quantity.map { $0.doubleValue(for: .meter()) }.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }

    private func publish(error: WorkoutSafeErrorCodeV1? = nil) {
        guard let record, record.pendingNativeTransitions?.isEmpty != false else { return }
        let now = Date()
        let captured = endDate ?? now
        func metric(_ value: Double?, _ unit: WorkoutMetricUnitV1, at date: Date? = nil,
                    source: WorkoutMetricSourceV1 = .healthKit) -> WorkoutMetricV1? {
            guard let value, value.isFinite, value >= 0 else { return nil }
            return WorkoutMetricV1(value: value, unit: unit, capturedAt: date ?? captured, source: source)
        }
        let hrStats = builder?.statistics(for: Self.heartRateType)
        let hrDate = hrStats?.mostRecentQuantityDateInterval()?.end
        let currentHR = hrDate.flatMap { now.timeIntervalSince($0) <= 15 ? hrStats?.mostRecentQuantity() : nil }
        let energy = savedWorkout?.statistics(for: Self.energyType)?.sumQuantity()
            ?? builder?.statistics(for: Self.energyType)?.sumQuantity()
        let averageHR = savedWorkout?.statistics(for: Self.heartRateType)?.averageQuantity() ?? hrStats?.averageQuantity()
        let heartUnit = HKUnit.count().unitDivided(by: .minute())
        let location = latestLocation.flatMap { raw -> WorkoutLocationV1? in
            guard now.timeIntervalSince(raw.timestamp) <= 10 else { return nil }
            return WorkoutLocationV1(
                latitude: raw.coordinate.latitude, longitude: raw.coordinate.longitude,
                capturedAt: raw.timestamp, horizontalAccuracy: raw.horizontalAccuracy,
                altitude: raw.verticalAccuracy >= 0 && raw.altitude.isFinite ? raw.altitude : nil,
                verticalAccuracy: raw.verticalAccuracy >= 0 ? raw.verticalAccuracy : nil,
                course: raw.course >= 0 ? raw.course : nil,
                speed: raw.speed >= 0 ? raw.speed : nil
            )
        }
        // The live property reflects the builder's collected contents and can
        // stay unchanged after recovery. Evaluate HealthKit's pause/resume
        // history at this snapshot's date rather than publishing a cached time
        // with a fresh capture timestamp.
        let elapsed = metric(savedWorkout?.duration ?? builder?.elapsedTime(at: captured), .seconds)
        let hr = metric(currentHR?.doubleValue(for: heartUnit), .beatsPerMinute, at: hrDate)
        let avgHR = metric(averageHR?.doubleValue(for: heartUnit), .beatsPerMinute)
        let kcal = metric(energy?.doubleValue(for: .kilocalorie()), .kilocalories)
        // Both live and saved cumulative distance come from HealthKit statistics.
        let distance = metric(distanceMeters, .meters)
        let speed = metric(location?.speed, .metersPerSecond, at: location?.capturedAt, source: .iPhoneLocation)
        var availability: WorkoutAvailabilityMaskV1 = []
        if elapsed != nil { availability.insert(.elapsedTime) }
        if hr != nil { availability.insert(.currentHeartRate) }
        if avgHR != nil { availability.insert(.averageHeartRate) }
        if kcal != nil { availability.insert(.activeEnergy) }
        if distance != nil { availability.insert(.cyclingDistance) }
        if speed != nil { availability.insert(.currentSpeed) }
        if location != nil { availability.insert(.location) }
        if location?.altitude != nil { availability.insert(.altitude) }
        let snapshot = WorkoutSnapshotV1(
            state: state, startDate: startDate, elapsedTime: elapsed,
            currentHeartRate: hr, averageHeartRate: avgHR, activeEnergy: kcal,
            cyclingDistance: distance, currentSpeed: speed, location: location,
            lastCompletedSegment: segments.lastCompletedSegment,
            availability: availability, errorCode: error,
            terminalOutcome: record.finishedChoice.map { $0 == .save ? .saved : .discarded },
            pauseOrigin: state == .paused ? pauseOrigin : nil,
            lastTransitionOrigin: lastTransitionOrigin, lastTransitionAt: lastTransitionAt,
            wallElapsedTime: (state.isActive || endDate != nil)
                ? startDate.flatMap { metric(max(0, captured.timeIntervalSince($0)), .seconds) }
                : nil
        )
        guard sequence < UInt64.max else { return }
        sequence += 1
        _ = store.ingestBatch([WorkoutEnvelopeV1(
            kind: .snapshot, sessionID: record.sessionID, sessionToken: token,
            transportGenerationID: generation, sequence: sequence, capturedAt: now, snapshot: snapshot
        )], receivedAt: now)
        store.recordingMessage = message
        recordBuilderDebugCheckpoint(reason: "published")
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let self, state.isActive else { return }
                publish()
            }
        }
    }

    private func restoreSegments(_ builder: HKLiveWorkoutBuilder) {
        guard let startDate else { return }
        segments.reset(workoutStart: startDate)
        let boundaries = builder.workoutEvents.compactMap { event in
            WorkoutRecordingMetadataCodec.decode(SegmentBoundary.self, from: event.metadata?[Self.segmentMetadataKey])
        }
        if let last = boundaries.max(by: { $0.completed.index < $1.completed.index }) {
            segments.restore(workoutStart: startDate, lastCompletedSegment: last.completed,
                cumulativeElapsedTime: last.elapsed, cumulativeDistanceMeters: last.distance,
                cumulativeDistanceSource: .iPhoneLocation)
        }
    }

    private func acknowledgeSegment(sequence acknowledged: UInt64,
                                    error: WorkoutSafeErrorCodeV1? = nil) {
        guard let record, sequence < UInt64.max else { return }
        sequence += 1
        _ = store.ingestBatch([WorkoutEnvelopeV1(
            kind: .acknowledgement, sessionID: record.sessionID,
            sessionToken: token, transportGenerationID: generation,
            sequence: sequence, capturedAt: Date(),
            acknowledgement: WorkoutAcknowledgementV1(
                control: .markSegment, resultingState: state,
                acknowledgedSequence: acknowledged, errorCode: error
            )
        )], receivedAt: Date())
    }

    private func findSavedWorkout(id: UUID) async throws -> HKWorkout? {
        if let savedWorkoutLookup { return try await savedWorkoutLookup(id) }
        let identity = HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID, allowedValues: [id.uuidString])
        let ownSource = HKQuery.predicateForObjects(from: HKSource.default())
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: HKObjectType.workoutType(),
                predicate: NSCompoundPredicate(andPredicateWithSubpredicates: [identity, ownSource]),
                limit: 2, sortDescriptors: nil
            ) { _, samples, error in
                if let error { continuation.resume(throwing: error) }
                else if let samples, samples.count > 1 { continuation.resume(throwing: RecorderError.identityMismatch) }
                else { continuation.resume(returning: samples?.first as? HKWorkout) }
            }
            healthStore.execute(query)
        }
    }

    private func finishWorkout(_ builder: HKLiveWorkoutBuilder) async throws -> HKWorkout? {
        try await withCheckedThrowingContinuation { continuation in
            finishWorkoutCallback(builder) { workout, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: workout) }
            }
        }
    }

#if WORKOUT_CONTRACT_XCTEST
    func configureFinalizationForTesting(session: HKWorkoutSession, record: WorkoutRecordingRecord) {
        self.session = session
        self.builder = session.associatedWorkoutBuilder()
        self.record = record
        startDate = record.startedAt
        endDate = Date()
        adoptLifecycle(.ending, choice: record.finishChoice)
        collectionStarted = true
        collectionEnded = true
        store.beginLocalWorkout()
    }

    func finalizeForTesting() async {
        beginFinalization()
        await finalization?.value
    }
#endif

    /// HealthKit can show its permission sheet only while Bicino is in the
    /// foreground, and it completes the request only after the rider answers.
    /// A start from the bike computer usually runs in the background, so it
    /// asks only for the types every released build requested. Cycling Speed
    /// was added later and is optional: it is requested only from the
    /// foreground.
    private static func startShareTypes(includingLaterOptionalTypes: Bool) -> Set<HKSampleType> {
        var types: Set<HKSampleType> = [HKObjectType.workoutType(), HKSeriesType.workoutRoute(), distanceType]
        if includingLaterOptionalTypes { types.insert(WorkoutCyclingHealthKitExport.speedType) }
        return types
    }

    private static var distanceType: HKQuantityType { HKQuantityType(.distanceCycling) }
    private static var heartRateType: HKQuantityType { HKQuantityType(.heartRate) }
    private static var energyType: HKQuantityType { HKQuantityType(.activeEnergyBurned) }
    private static func safeError(_ error: Error) -> WorkoutSafeErrorCodeV1 {
        guard let error = error as? HKError else { return .sessionFailed }
        switch error.code {
        case .errorAuthorizationDenied, .errorAuthorizationNotDetermined, .errorRequiredAuthorizationDenied: return .authorizationDenied
        case .errorAnotherWorkoutSessionStarted: return .anotherWorkoutActive
        default: return .sessionFailed
        }
    }
}

@available(iOS 26.0, *)
extension PhoneWorkoutRecorder: HKWorkoutSessionDelegate, HKLiveWorkoutBuilderDelegate {
    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState,
                                   from fromState: HKWorkoutSessionState, date: Date) {
        Task { @MainActor [weak self] in
            guard let self, session === workoutSession else { return }
            switch toState {
            case .running, .paused:
                guard record?.finishChoice == nil else { workoutSession.stopActivity(with: endDate ?? date); return }
                nativeTransitionGeneration &+= 1
                let transitionGeneration = nativeTransitionGeneration
                let origin = pendingTransitionOrigin ?? (fromState == .prepared ? .manual : .unknown)
                pendingTransitionOrigin = nil
                if (toState == .paused && fromState == .running)
                    || (toState == .running && fromState == .paused) {
                    do {
                        try await recordNativeTransition(paused: toState == .paused, at: date)
                    } catch {
                        guard session === workoutSession else { return }
                        message = String(localized: "The workout transition could not be recorded. Reopen Bicino to retry this original workout before saving.")
                        store.recordingMessage = message
                        store.failPendingControl(toState == .paused ? .pause : .resume, error: .sessionFailed)
                        return
                    }
                }
                guard session === workoutSession,
                      nativeTransitionGeneration == transitionGeneration,
                      confirmNativeState(paused: toState == .paused) else { return }
                lastLocation = nil
                elevationGain.breakSegment()
                timestampGate?.resume(at: date)
                lastTransitionOrigin = origin
                lastTransitionAt = date
                pauseOrigin = state == .paused ? lastTransitionOrigin : nil
                pendingTransitionOrigin = nil
                controlTimeout?.cancel()
                if var next = record {
                    next.phase = state == .running ? .running : .paused
                    do { try persist(next) }
                    catch { message = String(localized: "Workout continues, but recovery bookkeeping could not be updated. Keep Bicino running.") }
                }
                store.confirmSessionState(state, at: date)
                publish()
            case .stopped:
                // HealthKit stops the session after End or on its own. A
                // recording that already ended never re-enters finalization.
                _ = lifecycle.apply(.sessionStopped)
                guard state == .ending else { return }
                endDate = workoutSession.endDate ?? date
                lastLocation = nil
                publish()
                if record?.finishChoice != nil { beginFinalization() }
                else {
                    message = String(localized: "The iPhone session stopped. Choose End and Save or Discard to finish it.")
                    store.recordingMessage = message
                }
            case .ended:
                if record?.phase != .finished, finalization == nil {
                    _ = lifecycle.apply(.sessionStopped)
                    message = String(localized: "iPhone ended the session without a confirmed saved result. Check Health before recording again.")
                    publish(error: .finalSummaryUnavailable)
                }
            case .notStarted, .prepared: break
            @unknown default: break
            }
        }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, session === workoutSession, record?.phase != .finished else { return }
            _ = lifecycle.apply(.sessionStopped)
            message = String(localized: "The iPhone workout was interrupted. Review this recording before starting another; Bicino has not saved or discarded it automatically.")
            publish(error: Self.safeError(error))
        }
    }

    nonisolated func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {
        Task { @MainActor [weak self] in
            guard let self, builder === workoutBuilder else { return }
            recordBuilderDebugCheckpoint(reason: "builderEvent")
            publish()
        }
    }
    nonisolated func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf collectedTypes: Set<HKSampleType>) {
        Task { @MainActor [weak self] in
            guard let self, builder === workoutBuilder else { return }
            publish()
        }
    }
}
