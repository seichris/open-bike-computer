import Combine
import CoreGraphics
import Foundation
import MapKit

/// The exact saved revision a still map photo draws. It carries no geometry:
/// `displayCoordinates()` reads only that revision's archive, never another
/// one, and is meant to run off the main actor. Building the request does the
/// library's admission check without reading the archive.
nonisolated struct SavedRoutePhotoGeometryRequest: Equatable, Sendable {
    let identity: WatchRouteIdentityV1
    let rootDirectory: URL
    let now: Date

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
        let converted = points.map { point -> RouteCoordinateV1 in
            guard CoordinateConverter.isInChina(lat: point.latitude, lon: point.longitude) else {
                return point
            }
            let shifted = CoordinateConverter.wgs84ToGCJ02(lat: point.latitude, lon: point.longitude)
            return RouteCoordinateV1(latitude: shifted.lat, longitude: shifted.lon)
        }
        guard converted.allSatisfy({ $0.isValid }),
              converted.contains(where: { $0 != converted[0] }) else {
            throw SavedRoutePhotoError.invalidGeometry
        }
        return converted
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

/// Still map photos of saved routes, keyed by exact revision and size. One
/// render runs per key however many rows or sheets ask for it; it is
/// cancelled once every caller has gone away. Ready photos are bounded per
/// kind, least recently requested first out. A failure is remembered until
/// `retry` so a scrolling list does not hammer MapKit.
@MainActor
final class SavedRoutePhotoCache<Photo>: ObservableObject {
    enum Phase {
        case loading
        case ready(Photo)
        case unavailable
    }

    typealias Render = @MainActor (
        SavedRoutePhotoGeometryRequest,
        SavedRoutePhotoKind
    ) async throws -> Photo

    @Published private(set) var phases: [SavedRoutePhotoKey: Phase] = [:]
    /// Renders started, for tests.
    private(set) var renderCount = 0

    private struct Running {
        let generation: UUID
        let task: Task<Void, Never>
    }

    private var running: [SavedRoutePhotoKey: Running] = [:]
    private var waiters: [SavedRoutePhotoKey: Set<UUID>] = [:]
    private var abandoned: [SavedRoutePhotoKey: Set<UUID>] = [:]
    private var recency: [SavedRoutePhotoKey] = []
    private let capacity: [SavedRoutePhotoKind: Int]
    private let render: Render

    init(
        capacity: [SavedRoutePhotoKind: Int] = [.thumbnail: 64, .grid: 24, .detail: 3],
        render: @escaping Render
    ) {
        self.capacity = capacity
        self.render = render
    }

    func phase(_ identity: WatchRouteIdentityV1, _ kind: SavedRoutePhotoKind) -> Phase? {
        phases[SavedRoutePhotoKey(identity: identity, kind: kind)]
    }

    func photo(_ identity: WatchRouteIdentityV1, _ kind: SavedRoutePhotoKind) -> Photo? {
        if case .ready(let photo)? = phase(identity, kind) { return photo }
        return nil
    }

    /// Returns when the photo is ready, unavailable, or this caller was
    /// cancelled. Joins a render already running for the same key.
    func load(_ request: SavedRoutePhotoGeometryRequest, kind: SavedRoutePhotoKind) async {
        let key = SavedRoutePhotoKey(identity: request.identity, kind: kind)
        switch phases[key] {
        case .ready?:
            markRecent(key)
            return
        case .unavailable?:
            return
        case .loading?, nil:
            break
        }
        guard !Task.isCancelled else { return }
        let task = running[key]?.task ?? start(key, request)
        let token = UUID()
        waiters[key, default: []].insert(token)
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.abandon(key, token: token) }
        }
        waiters[key]?.remove(token)
        abandoned[key]?.remove(token)
        if waiters[key]?.isEmpty == true {
            waiters[key] = nil
            abandoned[key] = nil
        }
    }

    /// Lets a failed photo be rendered again.
    func retry(_ identity: WatchRouteIdentityV1, _ kind: SavedRoutePhotoKind) {
        let key = SavedRoutePhotoKey(identity: identity, kind: kind)
        if case .unavailable? = phases[key] { phases[key] = nil }
    }

    /// Drops photos and renders of revisions no longer in the library.
    func retain(only identities: Set<WatchRouteIdentityV1>) {
        let stale = Set(phases.keys).union(running.keys)
            .filter { !identities.contains($0.identity) }
        guard !stale.isEmpty else { return }
        for key in stale {
            running.removeValue(forKey: key)?.task.cancel()
            phases[key] = nil
        }
        recency.removeAll { stale.contains($0) }
    }

    private func start(
        _ key: SavedRoutePhotoKey,
        _ request: SavedRoutePhotoGeometryRequest
    ) -> Task<Void, Never> {
        phases[key] = .loading
        renderCount += 1
        let generation = UUID()
        let render = self.render
        let task = Task { @MainActor [weak self] in
            let result: Result<Photo, Error>
            do {
                result = .success(try await render(request, key.kind))
            } catch {
                result = .failure(error)
            }
            self?.finish(key, generation: generation, result: result, cancelled: Task.isCancelled)
        }
        running[key] = Running(generation: generation, task: task)
        return task
    }

    private func finish(
        _ key: SavedRoutePhotoKey,
        generation: UUID,
        result: Result<Photo, Error>,
        cancelled: Bool
    ) {
        // A pruned or superseded render must not publish over a newer one.
        guard running[key]?.generation == generation else { return }
        running[key] = nil
        if cancelled {
            phases[key] = nil
            return
        }
        switch result {
        case .success(let photo):
            phases[key] = .ready(photo)
            markRecent(key)
            evict(key.kind)
        case .failure(let error):
            phases[key] = error is CancellationError ? nil : .unavailable
        }
    }

    private func abandon(_ key: SavedRoutePhotoKey, token: UUID) {
        guard let waiting = waiters[key], waiting.contains(token) else { return }
        abandoned[key, default: []].insert(token)
        if abandoned[key] == waiting {
            guard let canceled = running.removeValue(forKey: key) else { return }
            phases[key] = nil
            canceled.task.cancel()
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
