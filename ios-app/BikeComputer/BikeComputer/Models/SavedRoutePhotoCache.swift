import CoreGraphics
import Foundation
import ImageIO
import MapKit
import UniformTypeIdentifiers

/// The exact saved revision a still map photo draws. It carries no geometry:
/// `displayCoordinates()` reads only that revision's archive, never another
/// one, and is meant to run off the main actor. Building the request does the
/// library's admission check without reading the archive.
nonisolated struct SavedRoutePhotoGeometryRequest: Equatable, Sendable {
    let identity: WatchRouteIdentityV1
    let rootDirectory: URL
    let now: Date
    var deleteAfter: Date? = nil

    /// Apple Maps coordinates, GCJ-02 inside mainland China, as the saved
    /// route's map preview draws them.
    func displayCoordinates() throws -> [RouteCoordinateV1] {
        let archive = try NavigationRouteFileStoreV1.archive(
            matching: identity,
            in: rootDirectory,
            purpose: .offlineNavigation,
            now: now
        )
        let points = archive.route.points
        guard points.count >= 2, points.allSatisfy({ $0.isValid }) else {
            throw SavedRoutePhotoError.invalidGeometry
        }
        let converted = points.map(\.mapDisplayCoordinate)
        guard converted.allSatisfy({ $0.isValid }),
              converted.contains(where: { $0 != converted[0] }) else {
            throw SavedRoutePhotoError.invalidGeometry
        }
        return converted
    }
}

extension RouteCoordinateV1 {
    nonisolated var mapDisplayCoordinate: RouteCoordinateV1 {
        guard CoordinateConverter.isInChina(lat: latitude, lon: longitude) else { return self }
        let shifted = CoordinateConverter.wgs84ToGCJ02(lat: latitude, lon: longitude)
        return RouteCoordinateV1(latitude: shifted.lat, longitude: shifted.lon)
    }
}

nonisolated enum SavedRoutePhotoError: Error, Equatable {
    case invalidGeometry
    /// MapKit returned no usable map, for example without a network.
    case blankMap
}

nonisolated enum SavedRoutePhotoKind: Hashable, Sendable {
    case thumbnail
    case grid
    case detail

    var size: CGSize {
        switch self {
        case .thumbnail: CGSize(width: 52, height: 36)
        case .grid: CGSize(width: 220, height: 132)
        case .detail: CGSize(width: 400, height: 240)
        }
    }

    var requestedScale: CGFloat { self == .grid ? 2 : 3 }

    var thumbnailSuffix: String? {
        switch self {
        case .thumbnail: "list"
        case .grid: "grid"
        case .detail: nil
        }
    }
}

nonisolated struct SavedRoutePhotoKey: Hashable, Sendable {
    let identity: WatchRouteIdentityV1
    let kind: SavedRoutePhotoKind
}

nonisolated enum SavedRoutePhotoFraming {
    /// A map rect around the whole route with `aspectRatio` (width / height),
    /// padded on every side, never smaller than `minimumSideMeters` so a short
    /// route keeps street context. Saved archives cannot cross the
    /// antimeridian (`GPXRouteImporter` rejects such a step), so the plain
    /// bounding box is the route's extent; the result is kept inside the world.
    static func mapRect(
        for coordinates: [RouteCoordinateV1],
        aspectRatio: Double,
        paddingFraction: Double = 0.12,
        minimumSideMeters: Double = 400
    ) -> MKMapRect? {
        guard !coordinates.isEmpty, aspectRatio.isFinite, aspectRatio > 0 else { return nil }
        var minX = Double.infinity, minY = Double.infinity
        var maxX = -Double.infinity, maxY = -Double.infinity
        for coordinate in coordinates {
            guard coordinate.isValid else { return nil }
            let point = MKMapPoint(CLLocationCoordinate2D(
                latitude: coordinate.latitude,
                longitude: coordinate.longitude
            ))
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        let world = MKMapSize.world
        let midX = (minX + maxX) / 2
        let midY = (minY + maxY) / 2
        let latitude = MKMapPoint(x: midX, y: midY).coordinate.latitude
        let minimumSide = minimumSideMeters * MKMapPointsPerMeterAtLatitude(latitude)
        var width = max(maxX - minX, minimumSide) * (1 + 2 * paddingFraction)
        var height = max(maxY - minY, minimumSide) * (1 + 2 * paddingFraction)
        if width / height < aspectRatio {
            width = height * aspectRatio
        } else {
            height = width / aspectRatio
        }
        if width > world.width {
            width = world.width
            height = min(world.height, width / aspectRatio)
        }
        if height > world.height {
            height = world.height
            width = min(world.width, height * aspectRatio)
        }
        let x = min(max(0, midX - width / 2), world.width - width)
        let y = min(max(0, midY - height / 2), world.height - height)
        let rect = MKMapRect(x: x, y: y, width: width, height: height)
        guard [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height].allSatisfy({ $0.isFinite }),
              rect.size.width > 0, rect.size.height > 0 else { return nil }
        return rect
    }

    /// Drawn points without those closer than `minimumDistance` to the last
    /// kept point. The first and last points are always kept.
    static func simplified(_ points: [CGPoint], minimumDistance: CGFloat) -> [CGPoint] {
        guard points.count > 2 else { return points }
        let threshold = minimumDistance * minimumDistance
        var kept = [points[0]]
        kept.reserveCapacity(points.count)
        for point in points.dropFirst().dropLast() {
            let last = kept[kept.count - 1]
            let dx = point.x - last.x, dy = point.y - last.y
            if dx * dx + dy * dy >= threshold { kept.append(point) }
        }
        kept.append(points[points.count - 1])
        return kept
    }
}

nonisolated struct SavedRoutePhoto: Sendable {
    let image: CGImage
    let scale: CGFloat
}

/// Resolve the caller's deadline even when MapKit never calls back after cancellation.
@MainActor
final class SavedRouteSnapshotRequest<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Error>?
    private var timeoutTask: Task<Void, Never>?

    // Swift 6.3.3 (Xcode 26.6) can crash in its performance inliner on the
    // deinit the compiler makes for this class, in Release builds only and
    // depending on unrelated code elsewhere in the app. A deinit that is
    // left unoptimized keeps that pass away from it. Remove this once the
    // app is built with a newer compiler.
    @_optimize(none)
    deinit {}

    static func load(
        timeout: Duration,
        start: (@escaping @MainActor @Sendable (Result<Value, Error>) -> Void) -> Void,
        cancel: @escaping @MainActor @Sendable () -> Void
    ) async throws -> Value {
        let request = Self()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                request.continuation = continuation
                request.timeoutTask = Task { @MainActor [weak request] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    request?.stop(with: URLError(.timedOut), cancel: cancel)
                }
                start { [weak request] result in request?.finish(result) }
            }
        } onCancel: {
            Task { @MainActor in
                request.stop(with: CancellationError(), cancel: cancel)
            }
        }
    }

    private func stop(with error: Error, cancel: () -> Void) {
        guard continuation != nil else { return }
        finish(.failure(error))
        cancel()
    }

    private func finish(_ result: Result<Value, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        continuation.resume(with: result)
    }
}

/// Small, replaceable thumbnails in the app's Caches directory. The route
/// library supplies the exact revisions that are still allowed to have photos.
actor SavedRoutePhotoDiskCache {
    private let directory: URL
    private var retained: Set<WatchRouteIdentityV1>?
    private var retentionRevision: UInt64 = 0
    private let maximumBytes = 1_048_576

    init(directory: URL) {
        self.directory = directory
    }

    func photo(for key: SavedRoutePhotoKey, deleteAfter: Date?) -> SavedRoutePhoto? {
        guard let source = imageSource(for: key, deleteAfter: deleteAfter),
              let image = CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              ) else { return nil }
        // MapKit can use the device scale even when the requested scale differs.
        return SavedRoutePhoto(image: image, scale: CGFloat(image.width) / key.kind.size.width)
    }

    func containsPhoto(for key: SavedRoutePhotoKey, deleteAfter: Date?) -> Bool {
        imageSource(for: key, deleteAfter: deleteAfter) != nil
    }

    private func imageSource(for key: SavedRoutePhotoKey, deleteAfter: Date?) -> CGImageSource? {
        guard canUse(key, deleteAfter: deleteAfter),
              let url = imageURL(for: key),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let bytes = values.fileSize, (1...maximumBytes).contains(bytes),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...1_024).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...1_024).contains(height)
        else { return nil }
        return source
    }

    func save(_ photo: SavedRoutePhoto, for key: SavedRoutePhotoKey, deleteAfter: Date?) {
        guard canUse(key, deleteAfter: deleteAfter), let url = imageURL(for: key) else { return }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ) else { return }
        CGImageDestinationAddImage(destination, photo.image, nil)
        guard CGImageDestinationFinalize(destination), data.length <= maximumBytes,
              canUse(key, deleteAfter: deleteAfter) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try (data as Data).write(to: url, options: .atomic)
        } catch {
            // A purge or failure on disk leaves the in-memory photo usable.
        }
    }

    func retain(only identities: Set<WatchRouteIdentityV1>, revision: UInt64) {
        guard revision > retentionRevision else { return }
        retentionRevision = revision
        retained = identities
        let names = Set(identities.flatMap { identity in
            [SavedRoutePhotoKind.thumbnail, .grid].compactMap { kind in
                imageURL(for: SavedRoutePhotoKey(identity: identity, kind: kind))?.lastPathComponent
            }
        })
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )) ?? []
        for file in files where file.pathExtension == "png" && !names.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func canUse(_ key: SavedRoutePhotoKey, deleteAfter: Date?) -> Bool {
        (retained?.contains(key.identity) ?? true) &&
            (deleteAfter.map { Date() < $0 } ?? true)
    }

    private func imageURL(for key: SavedRoutePhotoKey) -> URL? {
        let identity = key.identity
        let hash = identity.contentHash
        guard let suffix = key.kind.thumbnailSuffix, hash.utf8.count == 64,
              hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let filename = "\(identity.routeID.uuidString)-\(identity.revision)-\(hash)-\(suffix).png"
        return directory.appendingPathComponent(filename)
    }
}

/// Still photos keyed by exact route revision and size. Visible rows share
/// work, and a job occupies a slot until its renderer actually returns.
@MainActor
final class SavedRoutePhotoCache {
    enum Phase {
        case loading
        case ready(SavedRoutePhoto)
        case unavailable(retryAt: ContinuousClock.Instant?)
    }

    typealias Render = @MainActor (
        SavedRoutePhotoGeometryRequest,
        SavedRoutePhotoKind
    ) async throws -> SavedRoutePhoto

    private struct Waiter {
        let continuation: CheckedContinuation<Void, Never>
        let keepInMemory: Bool
    }

    private struct Job {
        let generation = UUID()
        let request: SavedRoutePhotoGeometryRequest
        var waiters: [UUID: Waiter] = [:]
        var task: Task<Void, Never>?
    }

    private var phases: [SavedRoutePhotoKey: Phase] = [:]
    private var jobs: [SavedRoutePhotoKey: Job] = [:]
    private var queue: [SavedRoutePhotoKey] = []
    private var activeRenderCount = 0
    private var recency: [SavedRoutePhotoKey] = []
    private(set) var renderCount = 0
    private let capacity: [SavedRoutePhotoKind: Int]
    private let concurrentRenders: Int
    private let now: @MainActor () -> ContinuousClock.Instant
    private let render: Render
    private let diskCache: SavedRoutePhotoDiskCache?
    private var retainedIdentities: Set<WatchRouteIdentityV1>?
    private var retentionRevision: UInt64 = 0

    init(
        capacity: [SavedRoutePhotoKind: Int] = [
            .thumbnail: NavigationRouteFileStoreLimitsV1.phone.maximumArchiveCount,
            .grid: NavigationRouteFileStoreLimitsV1.phone.maximumArchiveCount,
            .detail: 3,
        ],
        concurrentRenders: Int = 2,
        diskCache: SavedRoutePhotoDiskCache? = nil,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock().now },
        render: @escaping Render
    ) {
        self.capacity = capacity
        self.concurrentRenders = max(1, concurrentRenders)
        self.diskCache = diskCache
        self.now = now
        self.render = render
    }

    func phase(_ identity: WatchRouteIdentityV1, _ kind: SavedRoutePhotoKind) -> Phase? {
        phases[SavedRoutePhotoKey(identity: identity, kind: kind)]
    }

    func photo(_ identity: WatchRouteIdentityV1, _ kind: SavedRoutePhotoKind) -> SavedRoutePhoto? {
        if case .ready(let photo)? = phase(identity, kind) { return photo }
        return nil
    }

    /// Persist missing thumbnails at launch. Existing files need only a
    /// metadata check, and decoded images stay in memory only for UI callers.
    func prepareThumbnail(_ request: SavedRoutePhotoGeometryRequest, kind: SavedRoutePhotoKind) async {
        guard kind.thumbnailSuffix != nil, let diskCache else { return }
        let key = SavedRoutePhotoKey(identity: request.identity, kind: kind)
        guard !Task.isCancelled,
              !(await diskCache.containsPhoto(for: key, deleteAfter: request.deleteAfter)),
              retainedIdentities?.contains(request.identity) ?? true else { return }
        await load(request, kind: kind, keepInMemory: false)
    }

    /// Returns when the photo is ready, unavailable, or the caller leaves.
    func load(_ request: SavedRoutePhotoGeometryRequest, kind: SavedRoutePhotoKind) async {
        await load(request, kind: kind, keepInMemory: true)
    }

    private func load(
        _ request: SavedRoutePhotoGeometryRequest, kind: SavedRoutePhotoKind, keepInMemory: Bool
    ) async {
        let key = SavedRoutePhotoKey(identity: request.identity, kind: kind)
        switch phases[key] {
        case .ready?:
            markRecent(key)
            return
        case .unavailable(let retryAt)?:
            guard let retryAt, now() >= retryAt else { return }
        case .loading?, nil:
            break
        }

        let waiter = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                if jobs[key] == nil {
                    jobs[key] = Job(request: request)
                    phases[key] = .loading
                    // An explicitly opened preview takes precedence over
                    // thumbnails that have not started yet.
                    if kind == .detail {
                        queue.insert(key, at: 0)
                    } else {
                        queue.append(key)
                    }
                }
                jobs[key]?.waiters[waiter] = Waiter(continuation: continuation, keepInMemory: keepInMemory)
                startNext()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiter(waiter, for: key) }
        }
    }

    func retry(_ identity: WatchRouteIdentityV1, _ kind: SavedRoutePhotoKind) {
        let key = SavedRoutePhotoKey(identity: identity, kind: kind)
        if case .unavailable? = phases[key] { phases[key] = nil }
    }

    /// Drops photos and renders of revisions no longer in the library.
    func retain(only identities: Set<WatchRouteIdentityV1>) {
        if let diskCache, identities != retainedIdentities {
            retainedIdentities = identities
            retentionRevision &+= 1
            let revision = retentionRevision
            Task { await diskCache.retain(only: identities, revision: revision) }
        }
        let stale = Set(phases.keys).filter { !identities.contains($0.identity) }
        for key in stale {
            discardJob(for: key)
        }
        recency.removeAll { stale.contains($0) }
        startNext()
    }

    private func startNext() {
        while activeRenderCount < concurrentRenders, !queue.isEmpty {
            let key = queue.removeFirst()
            guard let job = jobs[key] else { continue }
            activeRenderCount += 1
            renderCount += 1
            let render = self.render
            let diskCache = self.diskCache
            let generation = job.generation
            let request = job.request
            let priority: TaskPriority = key.kind == .detail ? .userInitiated : .utility
            jobs[key]?.task = Task(priority: priority) { @MainActor [weak self] in
                let result: Result<SavedRoutePhoto, Error>
                do {
                    try Task.checkCancellation()
                    if let photo = await diskCache?.photo(for: key, deleteAfter: request.deleteAfter) {
                        try Task.checkCancellation()
                        result = .success(photo)
                    } else {
                        try Task.checkCancellation()
                        let photo = try await render(request, key.kind)
                        try Task.checkCancellation()
                        if key.kind.thumbnailSuffix != nil {
                            await diskCache?.save(photo, for: key, deleteAfter: request.deleteAfter)
                        }
                        result = .success(photo)
                    }
                } catch {
                    result = .failure(error)
                }
                self?.finish(key, generation: generation, result: result)
            }
        }
    }

    private func finish(
        _ key: SavedRoutePhotoKey,
        generation: UUID,
        result: Result<SavedRoutePhoto, Error>
    ) {
        activeRenderCount -= 1
        defer { startNext() }

        // A pruned or superseded render must not publish over a newer one.
        guard let job = jobs[key], job.generation == generation else { return }
        jobs[key] = nil
        switch result {
        case .success(let photo) where job.waiters.values.contains(where: \.keepInMemory):
            phases[key] = .ready(photo)
            markRecent(key)
            evict(key.kind)
        case .success:
            phases[key] = nil
        case .failure:
            // Thumbnails retry on a later appearance. Keep a short cooldown
            // so repeatedly scrolling past the same row cannot flood MapKit.
            let retryAt = key.kind == .detail ? nil : now().advanced(by: .seconds(15))
            phases[key] = .unavailable(retryAt: retryAt)
        }
        for waiter in job.waiters.values {
            waiter.continuation.resume()
        }
    }

    private func cancelWaiter(_ waiter: UUID, for key: SavedRoutePhotoKey) {
        guard let waiter = jobs[key]?.waiters.removeValue(forKey: waiter) else { return }
        waiter.continuation.resume()
        if jobs[key]?.waiters.isEmpty == true {
            discardJob(for: key)
        }
    }

    private func discardJob(for key: SavedRoutePhotoKey) {
        phases[key] = nil
        queue.removeAll { $0 == key }
        guard let job = jobs.removeValue(forKey: key) else { return }
        job.task?.cancel()
        for waiter in job.waiters.values {
            waiter.continuation.resume()
        }
    }

    private func markRecent(_ key: SavedRoutePhotoKey) {
        recency.removeAll { $0 == key }
        recency.append(key)
    }

    private func evict(_ kind: SavedRoutePhotoKind) {
        let limit = max(1, capacity[kind] ?? 1)
        var ofKind = recency.filter { $0.kind == kind }
        while ofKind.count > limit {
            let oldest = ofKind.removeFirst()
            recency.removeAll { $0 == oldest }
            phases[oldest] = nil
        }
    }
}
