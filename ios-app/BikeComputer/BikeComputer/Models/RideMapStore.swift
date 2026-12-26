import Combine
import Foundation

/// Reads recorded rides from Health and draws their still maps for the rides
/// list and the ride sheet. Health stays the only copy of a ride: thumbnails
/// live here in memory until the app goes to the background and never reach a
/// file, sync, Strava upload or the route library.
@MainActor
final class RideMapStore: ObservableObject {
    struct Source {
        /// Whether iOS still has to ask for workouts and routes.
        var accessNotAsked: @Sendable () async -> Bool
        var askForAccess: @Sendable () async throws -> Void
        /// Throws `RideMapProblem` when Health has no whole route. Never asks.
        var track: @Sendable (StravaRideUploadCandidate) async throws -> RideMapTrack
        var photo: @Sendable (RideMapTrack, SavedRoutePhotoKind) async throws -> SavedRoutePhoto
    }

    /// Goes up for a ride whose missing thumbnail is worth another look.
    @Published private(set) var attempts: [UUID: Int] = [:]
    /// Goes up when iOS may have given access to more rides.
    @Published private(set) var accessRevision = 0

    /// One read and drawing that every row of the same ride waits for.
    private struct Job {
        let id: UUID
        let task: Task<SavedRoutePhoto?, Never>
        var waiters: Set<UUID> = []
        /// Something changed since this read began, so if it fails the ride
        /// gets one more look.
        var isOutdated = false
    }

    private struct SlotWaiter {
        let id: UUID
        let isDetail: Bool
        let continuation: CheckedContinuation<Void, Error>
    }

    private let source: Source
    private let thumbnailSlots: Int
    private let capacity: Int
    private let settle: Duration
    private let retryDelay: Duration
    private let now: @MainActor () -> ContinuousClock.Instant

    private struct ThumbnailKey: Hashable {
        let workoutID: UUID
        let kind: SavedRoutePhotoKind
    }

    private var thumbnails: [ThumbnailKey: SavedRoutePhoto] = [:]
    /// The least recently used first.
    private var recency: [ThumbnailKey] = []
    private var retryTimes: [UUID: ContinuousClock.Instant] = [:]
    private var jobs: [ThumbnailKey: Job] = [:]
    private var slotWaiters: [SlotWaiter] = []
    private var usedSlots = 0
    /// Goes up with each visit to the background.
    private var visit = 0

    init(
        source: Source,
        thumbnailSlots: Int = 2,
        capacity: Int = 60,
        settle: Duration = .milliseconds(180),
        retryDelay: Duration = .seconds(15),
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock().now }
    ) {
        self.source = source
        self.thumbnailSlots = max(1, thumbnailSlots)
        self.capacity = max(1, capacity)
        self.settle = settle
        self.retryDelay = retryDelay
        self.now = now
    }

    // MARK: The rides list

    func cachedThumbnail(_ workoutID: UUID, kind: SavedRoutePhotoKind = .thumbnail) -> SavedRoutePhoto? {
        thumbnails[ThumbnailKey(workoutID: workoutID, kind: kind)]
    }

    /// The ride's small map, or nil when there is none now. It never opens the
    /// Health question: that belongs to a tap on the ride.
    func thumbnail(
        for ride: StravaRideUploadCandidate, kind: SavedRoutePhotoKind = .thumbnail
    ) async -> SavedRoutePhoto? {
        let key = ThumbnailKey(workoutID: ride.workoutID, kind: kind)
        if let photo = thumbnails[key] {
            markRecent(key)
            return photo
        }
        if let retryTime = retryTimes[key.workoutID], now() < retryTime { return nil }
        guard !Task.isCancelled else { return nil }
        let waiter = UUID()
        var job = jobs[key] ?? startJob(for: ride, key: key)
        job.waiters.insert(waiter)
        jobs[key] = job
        let task = job.task
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor in self.leave(waiter, key) }
        }
    }

    private func startJob(for ride: StravaRideUploadCandidate, key: ThumbnailKey) -> Job {
        let id = UUID()
        let settle = settle, source = source
        return Job(id: id, task: Task {
            do {
                // A row scrolled past quickly never reaches Health.
                try await Task.sleep(for: settle)
                let photo = try await withSlot(isDetail: false) {
                    try await source.photo(source.track(ride), key.kind)
                }
                return finish(key, job: id, .success(photo))
            } catch {
                return finish(key, job: id, .failure(error))
            }
        })
    }

    private func finish(
        _ key: ThumbnailKey, job id: UUID, _ result: Result<SavedRoutePhoto, Error>
    ) -> SavedRoutePhoto? {
        // Work that was cancelled or cleared must not come back.
        guard let job = jobs[key], job.id == id else { return nil }
        jobs[key] = nil
        switch result {
        case .success(let photo):
            thumbnails[key] = photo
            markRecent(key)
            while recency.count > capacity { thumbnails[recency.removeFirst()] = nil }
            return photo
        case .failure(let error):
            if job.isOutdated {
                attempts[key.workoutID, default: 0] += 1
            } else {
                let isFinal = (error as? RideMapProblem)?.canRetry == false
                retryTimes[key.workoutID] = now().advanced(by: isFinal ? .seconds(86_400) : retryDelay)
            }
            return nil
        }
    }

    private func leave(_ waiter: UUID, _ key: ThumbnailKey) {
        guard jobs[key]?.waiters.remove(waiter) != nil, jobs[key]?.waiters.isEmpty == true else { return }
        jobs.removeValue(forKey: key)?.task.cancel()
    }

    private func markRecent(_ key: ThumbnailKey) {
        recency.removeAll { $0 == key }
        recency.append(key)
    }

    // MARK: The ride sheet

    /// The ride the rider opened, read before any waiting thumbnail. `mayAsk`
    /// is for their tap alone: when iOS has not asked for workouts and routes
    /// yet, it asks here. Throws `RideMapProblem` or `CancellationError`.
    func track(for ride: StravaRideUploadCandidate, mayAsk: Bool) async throws -> RideMapTrack {
        if mayAsk, await source.accessNotAsked() {
            try Task.checkCancellation()
            // An unanswered question leaves the problem as it was.
            try? await source.askForAccess()
            accessChanged()
        }
        let source = source, visit = visit
        while true {
            let revision = accessRevision
            do {
                let track = try await withSlot(isDetail: true) { try await source.track(ride) }
                // Access can have changed in the Health app since.
                guard visit == self.visit else { throw CancellationError() }
                // The route arrived after the row gave up on it.
                retryThumbnail(ride.workoutID)
                return track
            } catch {
                guard visit == self.visit, !(error is CancellationError) else { throw CancellationError() }
                try Task.checkCancellation()
                let problem = error as? RideMapProblem ?? .unreadable
                // An answer about access came while Health still refused.
                if problem.canRetry, revision != accessRevision { continue }
                throw problem
            }
        }
    }

    /// The large map of a track already read, so a failed map can be tried
    /// again without reading Health. Maps can be drawn again then, so a row
    /// whose own map failed, or is about to, gets one more look.
    func photo(of track: RideMapTrack) async throws -> SavedRoutePhoto {
        let source = source, visit = visit
        do {
            let photo = try await withSlot(isDetail: true) { try await source.photo(track, .detail) }
            guard visit == self.visit else { throw CancellationError() }
            for key in jobs.keys where key.workoutID == track.ride.workoutID {
                jobs[key]?.isOutdated = true
            }
            retryThumbnail(track.ride.workoutID)
            return photo
        } catch {
            // Whatever came of it, the sheet starts over after the background.
            guard visit == self.visit else { throw CancellationError() }
            throw error
        }
    }

    private func retryThumbnail(_ key: UUID) {
        if retryTimes.removeValue(forKey: key) != nil { attempts[key, default: 0] += 1 }
    }

    // MARK: Changes

    /// iOS asked for access: every ride without a map gets another look.
    func accessChanged() {
        for key in retryTimes.keys { retryThumbnail(key) }
        for key in jobs.keys { jobs[key]?.isOutdated = true }
        accessRevision += 1
    }

    /// The list was read again, so a late Watch route may be here. Rides that
    /// failed a moment ago keep waiting.
    func retryMissing() {
        let time = now()
        for (key, retryTime) in retryTimes where time >= retryTime { retryThumbnail(key) }
    }

    /// The app went to the background: private maps leave memory, and access
    /// can change in the Health app before the rider returns.
    func clear() {
        visit += 1
        for job in jobs.values { job.task.cancel() }
        jobs = [:]
        thumbnails = [:]
        recency = []
        retryTimes = [:]
    }

    // MARK: Slots

    /// Thumbnails share a few slots. The opened ride goes first and has one
    /// slot no thumbnail can take. A slot is free again only when its work
    /// has really returned, also after a cancellation.
    private func withSlot<Value: Sendable>(
        isDetail: Bool, _ work: @Sendable () async throws -> Value
    ) async throws -> Value {
        try await waitForSlot(isDetail: isDetail)
        defer {
            usedSlots -= 1
            fillSlots()
        }
        try Task.checkCancellation()
        return try await work()
    }

    private func waitForSlot(isDetail: Bool) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                slotWaiters.append(SlotWaiter(id: id, isDetail: isDetail, continuation: continuation))
                fillSlots()
            }
        } onCancel: {
            Task { @MainActor in self.stopWaiting(id) }
        }
    }

    private func fillSlots() {
        while let next = slotWaiters.firstIndex(where: \.isDetail) ?? slotWaiters.indices.first {
            guard usedSlots < thumbnailSlots + (slotWaiters[next].isDetail ? 1 : 0) else { return }
            usedSlots += 1
            slotWaiters.remove(at: next).continuation.resume()
        }
    }

    private func stopWaiting(_ id: UUID) {
        guard let index = slotWaiters.firstIndex(where: { $0.id == id }) else { return }
        slotWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
