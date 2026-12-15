import Foundation

enum NavigationWriteClass: String, CaseIterable, Equatable {
    case navigationSnapshot = "navigation"
    case gpsPosition = "gps"
    case route
    case settingsControl = "settings"
    case rideControl = "ride-control"
    case transfer
    case workoutTelemetry = "workout"
    case other
}

struct NavigationWriteQueueMetrics: Equatable {
    static let schemaVersion = 3

    var enqueuedFrames = 0
    var flushedFrames = 0
    var droppedFrames = 0
    var rejectedFrames = 0
    var coalescedFrames = 0
    var clearedFrames = 0
    var retrySchedules = 0
    var backpressureStops = 0
    var currentDepth = 0
    var maxDepth = 0
    var currentBytes = 0
    var maxBytes = 0
    var oldestPendingAgeMs = 0
    var retryAgeMs = 0
    var droppedFramesByClass: [NavigationWriteClass: Int] = [:]
    var coalescedFramesByClass: [NavigationWriteClass: Int] = [:]

    func droppedFrames(for writeClass: NavigationWriteClass) -> Int {
        droppedFramesByClass[writeClass, default: 0]
    }

    func coalescedFrames(for writeClass: NavigationWriteClass) -> Int {
        coalescedFramesByClass[writeClass, default: 0]
    }

    /// Combine completed diagnostic intervals without changing live gauges.
    func accumulating(_ earlier: Self) -> Self {
        var result = self
        result.enqueuedFrames += earlier.enqueuedFrames
        result.flushedFrames += earlier.flushedFrames
        result.droppedFrames += earlier.droppedFrames
        result.rejectedFrames += earlier.rejectedFrames
        result.coalescedFrames += earlier.coalescedFrames
        result.clearedFrames += earlier.clearedFrames
        result.retrySchedules += earlier.retrySchedules
        result.backpressureStops += earlier.backpressureStops
        result.maxDepth = max(maxDepth, earlier.maxDepth)
        result.maxBytes = max(maxBytes, earlier.maxBytes)
        for writeClass in NavigationWriteClass.allCases {
            result.droppedFramesByClass[writeClass, default: 0] +=
                earlier.droppedFrames(for: writeClass)
            result.coalescedFramesByClass[writeClass, default: 0] +=
                earlier.coalescedFrames(for: writeClass)
        }
        return result
    }
}

#if DEBUG || HOST_TESTING
nonisolated enum BLEWriteSubmissionStage: String, Codable, Sendable {
    case prepared
    case callingCoreBluetooth = "calling_corebluetooth"
    case submitted
    case rejectedBeforeSubmission = "rejected_before_submission"
}

/// App monotonic clock only. Delegate entry is the Swift callback boundary,
/// not the time an ATT response reached the radio or the iOS Bluetooth host.
nonisolated struct RendererATTWriteTiming: Codable, Equatable, Sendable {
    let writeID: UInt64
    let connectionGeneration: UInt64
    let writeClass: String
    let preparedAtUptimeMs: UInt64
    let apiEntryAtUptimeMs: UInt64?
    let apiReturnAtUptimeMs: UInt64?
    let delegateEntryAtUptimeMs: UInt64?
    let completedAtUptimeMs: UInt64
    let outcome: String

    var durationMs: UInt64 {
        completedAtUptimeMs >= preparedAtUptimeMs ?
            completedAtUptimeMs - preparedAtUptimeMs : 0
    }
}

nonisolated struct RendererBenchmarkBLETransportEvidence: Codable,
                                                              Equatable,
                                                              Sendable {
    let schema: Int
    let capturedAtUptimeMs: UInt64
    let queueDepth: Int
    let queueMaximumDepth: Int
    let oldestPendingAgeMs: Int
    let retryAgeMs: Int
    let enqueuedFrames: Int
    let flushedFrames: Int
    let droppedFrames: Int
    let rejectedFrames: Int
    let coalescedFrames: Int
    let retrySchedules: Int
    let backpressureStops: Int
    let gpsCoalescedFrames: Int
    let routeCoalescedFrames: Int
    let settingsCoalescedFrames: Int
    let inFlightClass: String?
    let inFlightAgeMs: Int
    let acknowledgementCompletions: UInt64
    let acknowledgementErrors: UInt64
    let acknowledgementTimeouts: UInt64
    let lastAcknowledgementMs: Int
    let maximumAcknowledgementMs: Int
    // Optional additions preserve decoding of earlier schema-1 archives.
    var inFlightWriteID: UInt64? = nil
    var inFlightSubmissionStage: BLEWriteSubmissionStage? = nil
    var lastTimedOutWriteID: UInt64? = nil
    var lastTimedOutSubmissionStage: BLEWriteSubmissionStage? = nil
    var ignoredWriteCallbacks: UInt64? = nil
    var lastWriteTiming: RendererATTWriteTiming? = nil
    var slowestWriteTiming: RendererATTWriteTiming? = nil
}
#endif

struct NavigationWrite {
    var requiresRideLease: Bool {
        switch writeClass {
        case .navigationSnapshot, .route, .workoutTelemetry, .rideControl: return true
        case .gpsPosition, .transfer, .settingsControl, .other: return false
        }
    }
    var isStillValid: (() -> Bool)?
    let data: Data
    let prepareData: (() -> Data?)?
    let label: String
    let transportWrite: ((Data) -> Void)?
    let onWrite: (() -> Void)?
    let onDrop: (() -> Void)?
    let onWriteFailure: (() -> Void)?
    /// Runs after a successful ATT write response. A write without response
    /// has no stronger evidence, so it runs once that write is issued.
    let onWriteSuccess: (() -> Void)?
    let transportCanSend: (() -> Bool)?
    let transportExpectsWriteResponse: Bool?
    /// The actual CoreBluetooth characteristic used by `transportWrite`.
    /// `nil` means the queue's fallback navigation endpoint.
    let transportCharacteristicUUIDString: String?
    /// Identifies a capability-gated idempotent application command. This is
    /// metadata only; payload bytes remain opaque to the queue.
    let applicationCommandID: UUID?
    let writeClass: NavigationWriteClass
    fileprivate let coalescingKey: String?
    fileprivate let protectedFromEviction: Bool
    // Assigned on regular admission only. Only the first frame carries a
    // deadline so an already started batch always drains as one group.
    fileprivate var regularBatch: (id: UUID, startDeadline: TimeInterval?)?
    fileprivate let enqueuedAtUptime: TimeInterval?

    init(
        data: Data,
        label: String,
        isStillValid: (() -> Bool)? = nil,
        prepareData: (() -> Data?)? = nil,
        transportWrite: ((Data) -> Void)? = nil,
        onWrite: (() -> Void)? = nil,
        onDrop: (() -> Void)? = nil,
        onWriteFailure: (() -> Void)? = nil,
        onWriteSuccess: (() -> Void)? = nil,
        transportCanSend: (() -> Bool)? = nil,
        transportExpectsWriteResponse: Bool? = nil,
        transportCharacteristicUUIDString: String? = nil,
        applicationCommandID: UUID? = nil,
        writeClass: NavigationWriteClass = .other,
        coalescingKey: String? = nil,
        protectedFromEviction: Bool = false,
        enqueuedAtUptime: TimeInterval? = nil
    ) {
        self.isStillValid = isStillValid
        self.data = data
        self.prepareData = prepareData
        self.label = label
        self.transportWrite = transportWrite
        self.onWrite = onWrite
        self.onDrop = onDrop
        self.onWriteFailure = onWriteFailure
        self.onWriteSuccess = onWriteSuccess
        self.transportCanSend = transportCanSend
        self.transportExpectsWriteResponse = transportExpectsWriteResponse
        self.transportCharacteristicUUIDString =
            transportCharacteristicUUIDString
        self.applicationCommandID = applicationCommandID
        self.writeClass = writeClass
        self.coalescingKey = coalescingKey
        self.protectedFromEviction = protectedFromEviction
        self.enqueuedAtUptime = enqueuedAtUptime
    }

    func perform(using fallbackWrite: (Data) -> Void, preparedData: Data? = nil) {
        let data = preparedData ?? self.data
        if let transportWrite {
            transportWrite(data)
        } else {
            fallbackWrite(data)
        }
        onWrite?()
    }

    fileprivate func protectingAtomicBatch() -> NavigationWrite {
        NavigationWrite(
            data: data,
            label: label,
            isStillValid: isStillValid,
            prepareData: prepareData,
            transportWrite: transportWrite,
            onWrite: onWrite,
            onDrop: onDrop,
            onWriteFailure: onWriteFailure,
            onWriteSuccess: onWriteSuccess,
            transportCanSend: transportCanSend,
            transportExpectsWriteResponse: transportExpectsWriteResponse,
            transportCharacteristicUUIDString:
                transportCharacteristicUUIDString,
            applicationCommandID: applicationCommandID,
            writeClass: writeClass,
            coalescingKey: coalescingKey,
            protectedFromEviction: true,
            enqueuedAtUptime: enqueuedAtUptime
        )
    }

    fileprivate func enqueued(at uptime: TimeInterval) -> NavigationWrite {
        NavigationWrite(
            data: data,
            label: label,
            isStillValid: isStillValid,
            prepareData: prepareData,
            transportWrite: transportWrite,
            onWrite: onWrite,
            onDrop: onDrop,
            onWriteFailure: onWriteFailure,
            onWriteSuccess: onWriteSuccess,
            transportCanSend: transportCanSend,
            transportExpectsWriteResponse: transportExpectsWriteResponse,
            transportCharacteristicUUIDString:
                transportCharacteristicUUIDString,
            applicationCommandID: applicationCommandID,
            writeClass: writeClass,
            coalescingKey: coalescingKey,
            protectedFromEviction: protectedFromEviction,
            enqueuedAtUptime: uptime
        )
    }
}

struct NavigationWriteQueue {
    static let maximumFrameBytes = 576

    let maxCount: Int
    let priorityMaxCount: Int
    let maxPendingBytes: Int
    let priorityMaxPendingBytes: Int
    private var pendingWrites: [NavigationWrite] = []
    private var pendingPriorityWrites: [NavigationWrite] = []
    private var diagnosticMetrics = NavigationWriteQueueMetrics()
    private var completedDiagnosticIntervals = NavigationWriteQueueMetrics()
    private var retryStartedAtUptime: TimeInterval?
    private let now: () -> TimeInterval

    var count: Int {
        pendingPriorityWrites.count + pendingWrites.count
    }

    var pendingByteCount: Int {
        regularPendingByteCount + priorityPendingByteCount
    }

    var remainingCapacity: Int {
        max(maxCount - pendingWrites.count, 0)
    }

    var remainingByteCapacity: Int {
        max(maxPendingBytes - regularPendingByteCount, 0)
    }

    var metrics: NavigationWriteQueueMetrics {
        var snapshot = diagnosticMetrics
        snapshot.currentDepth = count
        snapshot.currentBytes = pendingByteCount
        let currentUptime = now()
        let oldestEnqueueUptime = (pendingPriorityWrites + pendingWrites)
            .compactMap(\.enqueuedAtUptime)
            .min()
        snapshot.oldestPendingAgeMs = ageMilliseconds(
            since: oldestEnqueueUptime,
            at: currentUptime
        )
        snapshot.retryAgeMs = ageMilliseconds(
            since: retryStartedAtUptime,
            at: currentUptime
        )
        return snapshot
    }

    mutating func snapshotMetricsAndReset() -> NavigationWriteQueueMetrics {
        let snapshot = metrics
#if DEBUG || HOST_TESTING
        completedDiagnosticIntervals = snapshot.accumulating(
            completedDiagnosticIntervals
        )
        diagnosticMetrics = NavigationWriteQueueMetrics()
        diagnosticMetrics.currentDepth = count
        diagnosticMetrics.maxDepth = count
        diagnosticMetrics.currentBytes = pendingByteCount
        diagnosticMetrics.maxBytes = pendingByteCount
#endif
        return snapshot
    }

    var cumulativeMetrics: NavigationWriteQueueMetrics {
        metrics.accumulating(completedDiagnosticIntervals)
    }

    init(
        maxCount: Int,
        priorityMaxCount: Int = 1,
        maxPendingBytes: Int? = nil,
        priorityMaxPendingBytes: Int? = nil,
        now: @escaping () -> TimeInterval = {
            ProcessInfo.processInfo.systemUptime
        }
    ) {
        let normalizedMaxCount = max(1, maxCount)
        let normalizedPriorityMaxCount = max(1, priorityMaxCount)
        self.maxCount = normalizedMaxCount
        self.priorityMaxCount = normalizedPriorityMaxCount
        self.maxPendingBytes = max(
            maxPendingBytes ??
                normalizedMaxCount * Self.maximumFrameBytes,
            1
        )
        self.priorityMaxPendingBytes = max(
            priorityMaxPendingBytes ??
                normalizedPriorityMaxCount * Self.maximumFrameBytes,
            1
        )
        self.now = now
    }

    @discardableResult
    mutating func enqueue(_ write: NavigationWrite) -> Bool {
        beginEnqueueIfEmpty()
        pendingWrites.append(write.enqueued(at: now()))
        recordEnqueuedFrames(1)
        guard pendingWrites.count > maxCount ||
                regularPendingByteCount > maxPendingBytes else {
            recordDepth()
            return false
        }

        // Never split a logical message that was accepted atomically. Drop
        // ordinary writes oldest-first until both ceilings hold. If only a
        // protected batch remains, the newly appended ordinary write drops.
        while pendingWrites.count > maxCount ||
                regularPendingByteCount > maxPendingBytes {
            let droppedIndex = pendingWrites.firstIndex {
                !$0.protectedFromEviction
            } ?? pendingWrites.startIndex
            let droppedWrite = pendingWrites.remove(at: droppedIndex)
            droppedWrite.onDrop?()
            recordDropped(write: droppedWrite)
        }
        recordDepth()
        return true
    }

    /// Enqueues a logical multi-frame message without evicting older traffic
    /// or exposing only a prefix of the message to the transport.
    @discardableResult
    mutating func enqueueAtomically(_ writes: [NavigationWrite]) -> Bool {
        let writeBytes = writes.reduce(0) { $0 + $1.data.count }
        guard writes.count <= remainingCapacity,
              writeBytes <= remainingByteCapacity,
              writes.allSatisfy({
                  $0.data.count <= Self.maximumFrameBytes
              }) else {
            recordRejectedFrames(writes.count)
            return false
        }
        beginEnqueueIfEmpty()
        let enqueuedAt = now()
        let id = UUID()
        let workout = !writes.isEmpty && writes.allSatisfy { $0.writeClass == .workoutTelemetry }
        let batch = writes.enumerated().map { index, write in
            var frame = write.enqueued(at: enqueuedAt).protectingAtomicBatch()
            // One relay heartbeat. Dropping an unstarted stale batch makes
            // the relay resample. Lifecycle commands use the priority lane.
            frame.regularBatch = (id, workout && index == 0 ? enqueuedAt + 5 : nil)
            return frame
        }
        if workout {
            insertRegularWorkout(batch)
        } else {
            pendingWrites.append(contentsOf: batch)
        }
        recordEnqueuedFrames(writes.count)
        recordDepth()
        return true
    }

    private mutating func insertRegularWorkout(_ batch: [NavigationWrite]) {
        // Keep earlier workout frames in order and give bulk traffic one
        // complete turn per workout. Adjacent batches are distinct even
        // when every frame is protected and has the same enqueue time.
        var index = pendingWrites.lastIndex {
            $0.writeClass == .workoutTelemetry
        }.map { $0 + 1 } ?? 0
        if index < pendingWrites.count {
            let previous = pendingWrites[index].regularBatch?.id
            index += 1
            if let previous {
                while index < pendingWrites.count && pendingWrites[index].regularBatch?.id == previous {
                    index += 1
                }
            }
        }
        pendingWrites.insert(contentsOf: batch, at: index)
    }

    /// Inserts a small control response into a separate bounded lane ahead of
    /// bulk traffic. A newer complete response replaces the older priority
    /// message, without consuming or evicting regular/catalog capacity.
    ///
    /// Ordinary priority traffic has its own count and byte capacity: queued
    /// critical application frames never count against it, so a critical
    /// backlog cannot starve transfer control or status responses. Frames
    /// that carry an application command ID must use
    /// `enqueueCriticalAtomically`.
    @discardableResult
    mutating func enqueuePrioritizedAtomically(_ writes: [NavigationWrite]) -> Bool {
        let writeBytes = writes.reduce(0) { $0 + $1.data.count }
        guard !writes.isEmpty,
              writes.count <= priorityMaxCount,
              writeBytes <= priorityMaxPendingBytes,
              writes.allSatisfy({
                  $0.applicationCommandID == nil &&
                      $0.data.count <= Self.maximumFrameBytes
              }) else {
            recordRejectedFrames(writes.count)
            return false
        }

        let replacementKeys = Set(writes.compactMap(\.coalescingKey))
        let replacementIndices = replacementKeys.isEmpty ? [] :
            pendingPriorityWrites.indices.reversed().filter {
                guard pendingPriorityWrites[$0].applicationCommandID == nil,
                      let key = pendingPriorityWrites[$0].coalescingKey else {
                    return false
                }
                return replacementKeys.contains(key)
            }
        let replacedBytes = replacementIndices.reduce(0) {
            $0 + pendingPriorityWrites[$1].data.count
        }
        guard ordinaryPriorityCount - replacementIndices.count + writes.count <=
                priorityMaxCount,
              ordinaryPriorityBytes - replacedBytes + writeBytes <=
                priorityMaxPendingBytes else {
            recordRejectedFrames(writes.count)
            return false
        }
        for index in replacementIndices {
            let removed = pendingPriorityWrites.remove(at: index)
            recordCoalesced(write: removed)
            removed.onDrop?()
        }
        beginEnqueueIfEmpty()
        let enqueuedAt = now()
        pendingPriorityWrites.append(contentsOf: writes.map {
            $0.enqueued(at: enqueuedAt).protectingAtomicBatch()
        })
        recordEnqueuedFrames(writes.count)
        recordDepth()
        return true
    }

    /// Critical commands may together hold this multiple of the lane's count
    /// and byte limits (for example a sent five-frame workout group awaiting
    /// its acknowledgement, two newer five-frame groups and a two-frame
    /// navigation clear).
    static let criticalCapacityFactor = 3

    private struct CriticalHold {
        let frames: Int
        let bytes: Int
    }

    /// Capacity each admitted critical command holds until its outcome is
    /// settled: its group size, whether its frames are queued, already sent
    /// and awaiting the acknowledgement, or queued again as the retry.
    private var criticalHolds: [UUID: CriticalHold] = [:]

    /// Admits one complete critical application command (an RCM1 group whose
    /// frames all carry its command ID). The ride writer holds every write
    /// while a critical acknowledgement is pending, so traffic piles up
    /// during that wait; a retry that competed for that capacity could not be
    /// admitted, and one lost acknowledgement became a reconnect (GNSS bench,
    /// 2026-11-18).
    ///
    /// - A group is limited to the lane's own count and bytes, as before.
    /// - Ordinary priority traffic has its own capacity and neither counts
    ///   against nor is evicted by critical commands.
    /// - A new command is admitted only while all held commands, plus this
    ///   one, fit `criticalCapacityFactor` times the lane's limits. Its hold
    ///   lasts until the caller no longer lists it in `liveCommandIDs`, so a
    ///   sent command awaiting its acknowledgement keeps room for its one
    ///   retry however many newer commands arrive. Commands that are no
    ///   longer live lose their hold and any frames still queued.
    /// - The retry of a held command needs no further capacity. It goes to the
    ///   head of the lane: the device ordered the original before everything
    ///   queued since, and only one command can await its acknowledgement at
    ///   a time, so nothing ahead of it is older.
    @discardableResult
    mutating func enqueueCriticalAtomically(
        _ writes: [NavigationWrite],
        atHead: Bool = false,
        liveCommandIDs: Set<UUID>
    ) -> Bool {
        let writeBytes = writes.reduce(0) { $0 + $1.data.count }
        guard let commandID = writes.first?.applicationCommandID,
              liveCommandIDs.contains(commandID),
              writes.count <= priorityMaxCount,
              writeBytes <= priorityMaxPendingBytes,
              writes.allSatisfy({
                  $0.applicationCommandID == commandID &&
                      $0.data.count <= Self.maximumFrameBytes
              }) else {
            recordRejectedFrames(writes.count)
            return false
        }
        retireSettledCriticalCommands(keeping: liveCommandIDs)
        if let hold = criticalHolds[commandID] {
            // A retry: its hold already covers it, provided the original
            // frames have left the lane.
            guard writes.count <= hold.frames,
                  writeBytes <= hold.bytes,
                  !pendingPriorityWrites.contains(where: {
                      $0.applicationCommandID == commandID
                  }) else {
                recordRejectedFrames(writes.count)
                return false
            }
        } else {
            let held = criticalHolds.values.reduce(into: (frames: 0, bytes: 0)) {
                $0.frames += $1.frames
                $0.bytes += $1.bytes
            }
            guard held.frames + writes.count <=
                    Self.criticalCapacityFactor * priorityMaxCount,
                  held.bytes + writeBytes <=
                    Self.criticalCapacityFactor * priorityMaxPendingBytes else {
                recordRejectedFrames(writes.count)
                return false
            }
            criticalHolds[commandID] = CriticalHold(
                frames: writes.count,
                bytes: writeBytes
            )
        }
        beginEnqueueIfEmpty()
        let enqueuedAt = now()
        let admitted = writes.map {
            $0.enqueued(at: enqueuedAt).protectingAtomicBatch()
        }
        if atHead {
            pendingPriorityWrites.insert(contentsOf: admitted, at: 0)
        } else {
            pendingPriorityWrites.append(contentsOf: admitted)
        }
        recordEnqueuedFrames(writes.count)
        recordDepth()
        return true
    }

    /// Releases holds, and drops frames still queued, of critical commands
    /// whose outcome the caller has settled. Their frames would be retired
    /// as invalid at the next flush anyway; doing it here keeps the lane
    /// within the capacity it grants.
    private mutating func retireSettledCriticalCommands(keeping live: Set<UUID>) {
        criticalHolds = criticalHolds.filter { live.contains($0.key) }
        let settled = pendingPriorityWrites.indices.reversed().filter {
            guard let id = pendingPriorityWrites[$0].applicationCommandID else {
                return false
            }
            return !live.contains(id)
        }
        for index in settled {
            let removed = pendingPriorityWrites.remove(at: index)
            recordDropped(write: removed)
            removed.onDrop?()
        }
    }

    /// Replaces only an unsent, complete route snapshot. Unlike ordinary
    /// coalescing, this never evicts unrelated traffic or weakens the admitted
    /// frame's protection. Application-command members and route-clear/state
    /// boundaries are not replaceable. The outstanding ATT slot is untouched.
    @discardableResult
    mutating func enqueueLatestRouteSnapshot(_ write: NavigationWrite) -> Bool {
        guard write.writeClass == .route,
              write.applicationCommandID == nil,
              let key = write.coalescingKey, !key.isEmpty,
              !write.data.isEmpty,
              write.data.count <= Self.maximumFrameBytes,
              !pendingPriorityWrites.contains(where: {
                  $0.coalescingKey == key
              }) else {
            recordRejectedFrames(1)
            return false
        }
        // Do not move an old snapshot across a clear or a command boundary.
        let boundary = pendingWrites.lastIndex(where: {
            $0.writeClass == .route &&
                ($0.applicationCommandID != nil || $0.coalescingKey != key)
        }) ?? -1
        let matches = pendingWrites.indices.filter {
            $0 > boundary && pendingWrites[$0].writeClass == .route &&
                pendingWrites[$0].applicationCommandID == nil &&
                pendingWrites[$0].coalescingKey == key
        }
        let replacedBytes = matches.reduce(0) {
            $0 + pendingWrites[$1].data.count
        }
        guard pendingWrites.count - matches.count + 1 <= maxCount,
              regularPendingByteCount - replacedBytes + write.data.count <=
                maxPendingBytes else {
            // Reject transactionally: retain the previous admitted snapshot.
            recordRejectedFrames(1)
            return false
        }
        beginEnqueueIfEmpty()
        var removed: [NavigationWrite] = []
        for index in matches.reversed() {
            removed.append(pendingWrites.remove(at: index))
        }
        pendingWrites.append(write.enqueued(at: now()).protectingAtomicBatch())
        recordEnqueuedFrames(1)
        for old in removed { recordCoalesced(write: old) }
        recordDepth()
        for old in removed { old.onDrop?() }
        return true
    }

    /// Replaces older pending writes for the same logical state without
    /// disturbing unrelated priority traffic. This keeps high-rate state
    /// relays from replaying obsolete values after a newer state transition.
    @discardableResult
    mutating func enqueueCoalescing(
        _ write: NavigationWrite,
        prioritized: Bool
    ) -> Bool {
        guard let key = write.coalescingKey, !key.isEmpty else {
            if prioritized {
                return enqueuePrioritizedAtomically([write])
            }
            _ = enqueue(write)
            return true
        }

        guard write.data.count <= Self.maximumFrameBytes,
              !prioritized || write.applicationCommandID == nil else {
            recordRejectedFrames(1)
            return false
        }
        if prioritized {
            // Ordinary priority capacity: critical frames do not count.
            let retainedPriorityWrites = pendingPriorityWrites.filter {
                $0.applicationCommandID == nil && $0.coalescingKey != key
            }
            guard retainedPriorityWrites.count + 1 <= priorityMaxCount,
                  retainedPriorityWrites.reduce(0, {
                      $0 + $1.data.count
                  }) + write.data.count <= priorityMaxPendingBytes else {
                recordRejectedFrames(1)
                return false
            }
        } else {
            var admissionCandidate = pendingWrites.filter {
                $0.coalescingKey != key
            }
            admissionCandidate.append(write)
            var newWriteSurvives = true
            while admissionCandidate.count > maxCount ||
                    admissionCandidate.reduce(0, {
                        $0 + $1.data.count
                    }) > maxPendingBytes {
                let droppedIndex = admissionCandidate.firstIndex {
                    !$0.protectedFromEviction
                } ?? admissionCandidate.startIndex
                if droppedIndex == admissionCandidate.index(
                    before: admissionCandidate.endIndex
                ) {
                    newWriteSurvives = false
                }
                admissionCandidate.remove(at: droppedIndex)
            }
            guard newWriteSurvives else {
                // Replacement is transactional: a rejected larger value must
                // not erase the last admitted value for the same state key.
                recordRejectedFrames(1)
                return false
            }
        }

        beginEnqueueIfEmpty()
        removePendingWrites(
            withCoalescingKey: key,
            resetRetryWhenEmpty: false
        )
        if prioritized {
            guard ordinaryPriorityCount < priorityMaxCount,
                  ordinaryPriorityBytes + write.data.count <=
                    priorityMaxPendingBytes,
                  write.data.count <= Self.maximumFrameBytes else {
                recordRejectedFrames(1)
                return false
            }
            pendingPriorityWrites.append(
                write.enqueued(at: now()).protectingAtomicBatch()
            )
            recordEnqueuedFrames(1)
            recordDepth()
            return true
        }

        pendingWrites.append(write.enqueued(at: now()))
        var rejectedNewWrite = false
        while pendingWrites.count > maxCount ||
                regularPendingByteCount > maxPendingBytes {
            let droppedIndex = pendingWrites.firstIndex {
                !$0.protectedFromEviction
            } ?? pendingWrites.startIndex
            let droppedNewWrite = droppedIndex ==
                pendingWrites.index(before: pendingWrites.endIndex)
            let droppedWrite = pendingWrites.remove(at: droppedIndex)
            if droppedNewWrite {
                // The caller owns retry scheduling. Avoid firing onDrop for a
                // write never admitted behind a protected atomic batch.
                rejectedNewWrite = true
                recordRejectedFrames(1)
            } else {
                droppedWrite.onDrop?()
                recordDropped(write: droppedWrite)
            }
        }
        if rejectedNewWrite {
            recordDepth()
            return false
        }
        // Promote motion and standalone origin frames too. Otherwise an
        // earlier motion write behind sync traffic pins every later pair.
        // Resolve eviction first, while the candidate is still at the tail.
        if write.writeClass == .workoutTelemetry {
            let admitted = pendingWrites.removeLast()
            insertRegularWorkout([admitted])
        }
        recordEnqueuedFrames(1)
        recordDepth()
        return true
    }

    mutating func removeAll() {
        recordClearedFrames(count)
        pendingPriorityWrites.removeAll()
        pendingWrites.removeAll()
        criticalHolds.removeAll()
        retryStartedAtUptime = nil
        recordDepth()
    }

    mutating func removePendingWrites(withCoalescingKey key: String) {
        removePendingWrites(
            withCoalescingKey: key,
            resetRetryWhenEmpty: true
        )
    }

    var containsOwnerControl: Bool {
        pendingPriorityWrites.contains { !$0.requiresRideLease } ||
            pendingWrites.contains { !$0.requiresRideLease }
    }

    var containsRide: Bool {
        pendingPriorityWrites.contains { $0.requiresRideLease } ||
            pendingWrites.contains { $0.requiresRideLease }
    }

    mutating func removeRideWrites() {
        removeMatching { $0.requiresRideLease || $0.writeClass == .gpsPosition }
    }

    mutating func removePendingWrites(
        ofClass writeClass: NavigationWriteClass,
        preservingCommands: Bool = false
    ) {
        removeMatching {
            $0.writeClass == writeClass &&
                (!preservingCommands || $0.applicationCommandID == nil)
        }
    }

    private mutating func removeMatching(_ matches: (NavigationWrite) -> Bool) {
        let priorityMatches = pendingPriorityWrites.indices.reversed().filter {
            matches(pendingPriorityWrites[$0])
        }
        for index in priorityMatches {
            let removed = pendingPriorityWrites.remove(at: index)
            recordCoalesced(write: removed)
            removed.onDrop?()
        }

        let regularMatches = pendingWrites.indices.reversed().filter {
            matches(pendingWrites[$0])
        }
        for index in regularMatches {
            let removed = pendingWrites.remove(at: index)
            recordCoalesced(write: removed)
            removed.onDrop?()
        }
        if count == 0 {
            retryStartedAtUptime = nil
        }
        recordDepth()
    }

    private mutating func removePendingWrites(
        withCoalescingKey key: String,
        resetRetryWhenEmpty: Bool
    ) {
        let priorityMatches = pendingPriorityWrites.indices.reversed().filter {
            pendingPriorityWrites[$0].coalescingKey == key
        }
        for index in priorityMatches {
            let removed = pendingPriorityWrites.remove(at: index)
            recordCoalesced(write: removed)
            removed.onDrop?()
        }

        let regularMatches = pendingWrites.indices.reversed().filter {
            pendingWrites[$0].coalescingKey == key
        }
        for index in regularMatches {
            let removed = pendingWrites.remove(at: index)
            recordCoalesced(write: removed)
            removed.onDrop?()
        }
        if resetRetryWhenEmpty, count == 0 {
            retryStartedAtUptime = nil
        }
        recordDepth()
    }

    mutating func flush(
        canSend: () -> Bool,
        maxWrites: Int = .max,
        write: (NavigationWrite) -> Void
    ) {
        flush(
            canSend: { _ in canSend() },
            maxWrites: maxWrites,
            write: write
        )
    }

    mutating func flush(
        canSend: (NavigationWrite) -> Bool,
        holdingRide: Bool = false,
        maxWrites: Int = .max,
        write: (NavigationWrite) -> Void
    ) {
        var writesRemaining = max(0, maxWrites)
        while writesRemaining > 0 && count > 0 {
            // A held priority ride must not starve a capability retry or an
            // unrelated owner control. Preserve FIFO within each eligible lane.
            let eligible: (NavigationWrite) -> Bool = { !holdingRide || !$0.requiresRideLease }
            let priority = pendingPriorityWrites.firstIndex(where: eligible)
            let regular = priority == nil ? pendingWrites.firstIndex(where: eligible) : nil
            guard let index = priority ?? regular else { break }
            let nextWrite = priority == nil ? pendingWrites[index] : pendingPriorityWrites[index]
            if priority == nil, let batch = nextWrite.regularBatch,
               let deadline = batch.startDeadline, now() >= deadline {
                let expired = pendingWrites[index...].prefix { $0.regularBatch?.id == batch.id }
                pendingWrites.removeSubrange(expired.indices)
                for frame in expired { recordDropped(write: frame) }
                recordDepth()
                for frame in expired { frame.onDrop?() }
                continue
            }
            if nextWrite.isStillValid?() == false {
                let retired = priority == nil
                    ? pendingWrites.remove(at: index) : pendingPriorityWrites.remove(at: index)
                recordDropped(write: retired)
                recordDepth()
                retired.onDrop?()
                continue
            }
            guard canSend(nextWrite) else {
                recordBackpressureStop()
                break
            }
            let dequeued = priority == nil
                ? pendingWrites.remove(at: index)
                : pendingPriorityWrites.remove(at: index)
            recordFlushedFrames(1)
            recordDepth()
            write(dequeued)
            writesRemaining -= 1
        }
        if count == 0 {
            retryStartedAtUptime = nil
        }
    }

    mutating func noteRetryScheduled() {
#if DEBUG || HOST_TESTING
        diagnosticMetrics.retrySchedules += 1
        if retryStartedAtUptime == nil, count > 0 {
            retryStartedAtUptime = now()
        }
#endif
    }

    private mutating func recordEnqueuedFrames(_ count: Int) {
#if DEBUG || HOST_TESTING
        diagnosticMetrics.enqueuedFrames += count
#endif
    }

    private mutating func recordFlushedFrames(_ count: Int) {
#if DEBUG || HOST_TESTING
        diagnosticMetrics.flushedFrames += count
#endif
    }

    private mutating func recordDropped(write: NavigationWrite) {
#if DEBUG || HOST_TESTING
        diagnosticMetrics.droppedFrames += 1
        diagnosticMetrics.droppedFramesByClass[write.writeClass, default: 0] += 1
#endif
    }

    private mutating func recordRejectedFrames(_ count: Int) {
#if DEBUG || HOST_TESTING
        diagnosticMetrics.rejectedFrames += count
#endif
    }

    private mutating func recordCoalesced(write: NavigationWrite) {
#if DEBUG || HOST_TESTING
        diagnosticMetrics.coalescedFrames += 1
        diagnosticMetrics.coalescedFramesByClass[write.writeClass, default: 0] += 1
#endif
    }

    private mutating func recordClearedFrames(_ count: Int) {
#if DEBUG || HOST_TESTING
        diagnosticMetrics.clearedFrames += count
#endif
    }

    private mutating func recordBackpressureStop() {
#if DEBUG || HOST_TESTING
        diagnosticMetrics.backpressureStops += 1
#endif
    }

    private mutating func recordDepth() {
#if DEBUG || HOST_TESTING
        diagnosticMetrics.currentDepth = count
        diagnosticMetrics.maxDepth = max(diagnosticMetrics.maxDepth, count)
        diagnosticMetrics.currentBytes = pendingByteCount
        diagnosticMetrics.maxBytes = max(
            diagnosticMetrics.maxBytes,
            pendingByteCount
        )
#endif
    }

    private var regularPendingByteCount: Int {
        pendingWrites.reduce(0) { $0 + $1.data.count }
    }

    private var priorityPendingByteCount: Int {
        pendingPriorityWrites.reduce(0) { $0 + $1.data.count }
    }

    /// Ordinary (non-critical) priority frames, which have their own capacity.
    private var ordinaryPriorityCount: Int {
        pendingPriorityWrites.reduce(0) {
            $0 + ($1.applicationCommandID == nil ? 1 : 0)
        }
    }

    private var ordinaryPriorityBytes: Int {
        pendingPriorityWrites.reduce(0) {
            $0 + ($1.applicationCommandID == nil ? $1.data.count : 0)
        }
    }

    private mutating func beginEnqueueIfEmpty() {
        if count == 0 {
            retryStartedAtUptime = nil
        }
    }

    private func ageMilliseconds(
        since startUptime: TimeInterval?,
        at currentUptime: TimeInterval
    ) -> Int {
        guard let startUptime else { return 0 }
        return Int(max(0, (currentUptime - startUptime) * 1_000).rounded())
    }
}
