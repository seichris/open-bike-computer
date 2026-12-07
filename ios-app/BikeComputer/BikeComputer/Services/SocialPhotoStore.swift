import Foundation

struct SocialPhotoTaskID: Equatable, Sendable {
    let avatarID: String
    let refreshRevision: Int

    static func make(
        for profile: SocialProfile,
        media: Bool,
        hasCachedPhoto: Bool,
        refreshRevision: Int
    ) -> SocialPhotoTaskID? {
        guard media, let avatarID = profile.avatarID, !hasCachedPhoto else { return nil }
        return SocialPhotoTaskID(avatarID: avatarID, refreshRevision: refreshRevision)
    }
}

@MainActor
final class SocialPhotoStore<Image> {
    private struct LoadRequest {
        let id: UUID
        let task: Task<Void, Never>
        var subscribers: [UUID: CheckedContinuation<Void, Never>]
    }

    let maxCacheCount: Int
    let maxInFlightLoads: Int
    private(set) var photos: [String: Image] = [:]
    private(set) var epoch = UUID()
    private(set) var activeSlots = 0
    private var loads: [String: LoadRequest] = [:]
    private var order: [String] = []
    private var slotWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []

    private let currentGeneration: @MainActor () -> UUID
    private let isMediaEnabled: @MainActor () -> Bool
    private let protectedAvatarIDs: @MainActor () -> Set<String>
    private let fetch: @MainActor (String) async throws -> Data
    private let decode: @MainActor (Data) -> Image?
    private let onPhotosChanged: @MainActor ([String: Image]) -> Void

    init(
        maxCacheCount: Int = 128,
        maxInFlightLoads: Int = 6,
        currentGeneration: @escaping @MainActor () -> UUID,
        isMediaEnabled: @escaping @MainActor () -> Bool,
        protectedAvatarIDs: @escaping @MainActor () -> Set<String>,
        fetch: @escaping @MainActor (String) async throws -> Data,
        decode: @escaping @MainActor (Data) -> Image?,
        onPhotosChanged: @escaping @MainActor ([String: Image]) -> Void = { _ in }
    ) {
        self.maxCacheCount = maxCacheCount
        self.maxInFlightLoads = maxInFlightLoads
        self.currentGeneration = currentGeneration
        self.isMediaEnabled = isMediaEnabled
        self.protectedAvatarIDs = protectedAvatarIDs
        self.fetch = fetch
        self.decode = decode
        self.onPhotosChanged = onPhotosChanged
    }

    // Swift 6.3 crashes while optimizing the synthesized generic deinitializer (swiftlang/swift#88173).
    nonisolated deinit {}

    func loadPhotos(_ profiles: [SocialProfile]) async {
        guard isMediaEnabled(), !Task.isCancelled else { return }
        let generation = currentGeneration()
        let currentEpoch = epoch
        var seen = Set<String>()
        let assets = profiles.compactMap(\.avatarID).filter { seen.insert($0).inserted }
        var missing: [String] = []
        for asset in assets {
            if photos[asset] != nil {
                touchOrder(asset)
            } else {
                missing.append(asset)
            }
        }
        guard !missing.isEmpty else { return }
        if missing.count == 1 {
            await loadPhoto(missing[0], generation: generation, epoch: currentEpoch)
            return
        }
        for start in stride(from: 0, to: missing.count, by: maxInFlightLoads) {
            guard generation == currentGeneration(), currentEpoch == epoch,
                  isMediaEnabled(), !Task.isCancelled else { return }
            let end = min(start + maxInFlightLoads, missing.count)
            await withTaskGroup(of: Void.self) { group in
                for asset in missing[start..<end] {
                    group.addTask { await self.loadPhoto(asset, generation: generation, epoch: currentEpoch) }
                }
            }
        }
    }

    func loadPhoto(_ asset: String, generation: UUID, epoch expectedEpoch: UUID) async {
        guard generation == currentGeneration(), expectedEpoch == epoch,
              isMediaEnabled(), !Task.isCancelled else { return }
        let subscriberID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, generation == currentGeneration(), expectedEpoch == epoch,
                      isMediaEnabled() else {
                    continuation.resume()
                    return
                }
                if photos[asset] != nil {
                    touchOrder(asset)
                    continuation.resume()
                } else if var request = loads[asset] {
                    request.subscribers[subscriberID] = continuation
                    loads[asset] = request
                } else {
                    let requestID = UUID()
                    let task = Task<Void, Never> { @MainActor [weak self] in
                        await self?.runLoad(id: requestID, asset: asset, generation: generation, epoch: expectedEpoch)
                    }
                    // Register the first subscriber before the transfer can use a slot.
                    loads[asset] = LoadRequest(id: requestID, task: task, subscribers: [subscriberID: continuation])
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelSubscriber(asset: asset, subscriberID: subscriberID)
            }
        }
    }

    func subscriberCount(for asset: String) -> Int {
        loads[asset]?.subscribers.count ?? 0
    }

    func clear() {
        epoch = UUID()
        let requests = loads.values
        loads.removeAll()
        for request in requests {
            request.task.cancel()
            for continuation in request.subscribers.values {
                continuation.resume()
            }
        }
        order.removeAll()
        let waiters = slotWaiters
        slotWaiters.removeAll()
        for waiter in waiters { waiter.continuation.resume() }
        if !photos.isEmpty {
            photos = [:]
            onPhotosChanged(photos)
        }
    }

    func invalidate(_ asset: String?) {
        guard let asset else { return }
        if let request = loads.removeValue(forKey: asset) {
            request.task.cancel()
            for continuation in request.subscribers.values {
                continuation.resume()
            }
        }
        order.removeAll { $0 == asset }
        if photos[asset] != nil {
            photos[asset] = nil
            onPhotosChanged(photos)
        }
    }

    private func cancelSubscriber(asset: String, subscriberID: UUID) {
        guard var request = loads[asset] else { return }
        guard let continuation = request.subscribers.removeValue(forKey: subscriberID) else { return }
        if request.subscribers.isEmpty {
            loads.removeValue(forKey: asset)
            request.task.cancel()
        } else {
            loads[asset] = request
        }
        continuation.resume()
    }

    private func runLoad(id: UUID, asset: String, generation: UUID, epoch expectedEpoch: UUID) async {
        defer { finishLoad(asset: asset, requestID: id) }
        guard isCurrentLoad(asset: asset, requestID: id, generation: generation, epoch: expectedEpoch),
              !Task.isCancelled else { return }
        guard await acquireSlot(asset: asset, requestID: id, generation: generation, epoch: expectedEpoch) else { return }
        defer { releaseSlot() }
        guard isCurrentLoad(asset: asset, requestID: id, generation: generation, epoch: expectedEpoch),
              !Task.isCancelled else { return }
        guard let data = try? await fetch(asset) else { return }
        guard isCurrentLoad(asset: asset, requestID: id, generation: generation, epoch: expectedEpoch),
              !Task.isCancelled else { return }
        guard data.count <= 512000, let image = decode(data) else { return }
        storePhoto(image, for: asset)
    }

    private func isCurrentLoad(asset: String, requestID: UUID, generation: UUID, epoch expectedEpoch: UUID) -> Bool {
        generation == currentGeneration()
            && expectedEpoch == epoch
            && isMediaEnabled()
            && loads[asset]?.id == requestID
    }

    private func finishLoad(asset: String, requestID: UUID) {
        guard loads[asset]?.id == requestID,
              let request = loads.removeValue(forKey: asset) else { return }
        for continuation in request.subscribers.values {
            continuation.resume()
        }
    }

    private func acquireSlot(asset: String, requestID: UUID, generation: UUID, epoch expectedEpoch: UUID) async -> Bool {
        while true {
            guard isCurrentLoad(asset: asset, requestID: requestID, generation: generation, epoch: expectedEpoch),
                  !Task.isCancelled else {
                wakeSlotWaiterIfAvailable()
                return false
            }
            if activeSlots < maxInFlightLoads {
                activeSlots += 1
                return true
            }
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled
                        || !isCurrentLoad(asset: asset, requestID: requestID, generation: generation, epoch: expectedEpoch)
                        || activeSlots < maxInFlightLoads {
                        continuation.resume()
                        return
                    }
                    slotWaiters.append((id: waiterID, continuation: continuation))
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelSlotWaiter(id: waiterID)
                }
            }
        }
    }

    private func cancelSlotWaiter(id: UUID) {
        guard let index = slotWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = slotWaiters.remove(at: index)
        waiter.continuation.resume()
    }

    private func releaseSlot() {
        activeSlots -= 1
        wakeSlotWaiterIfAvailable()
    }

    private func wakeSlotWaiterIfAvailable() {
        guard activeSlots < maxInFlightLoads, !slotWaiters.isEmpty else { return }
        let waiter = slotWaiters.removeFirst()
        waiter.continuation.resume()
    }

    private func storePhoto(_ image: Image, for asset: String) {
        var updated = photos
        if updated[asset] == nil, updated.count >= maxCacheCount {
            let protected = protectedAvatarIDs()
            guard let oldest = order.firstIndex(where: { !protected.contains($0) }) else { return }
            updated.removeValue(forKey: order.remove(at: oldest))
        }
        updated[asset] = image
        photos = updated
        touchOrder(asset)
        onPhotosChanged(photos)
    }

    private func touchOrder(_ asset: String) {
        if let index = order.firstIndex(of: asset) {
            order.remove(at: index)
        }
        order.append(asset)
    }
}
