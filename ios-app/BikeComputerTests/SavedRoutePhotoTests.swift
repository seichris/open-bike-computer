import CoreLocation
import Foundation
import MapKit

/// Saved Routes rows show a still map photo of the exact saved revision. The
/// geometry is read off the main actor from that revision only, framing keeps
/// the whole line in view, and renders are coalesced, cancelled, bounded and
/// not retried after a failure until asked.
@MainActor
private final class SavedRoutePhotoRenderProbe {
    var started = 0
    var released = false
    var failure: Error?
}

private struct SavedRoutePhotoProbeError: Error {}

extension OfflineRouteSaveTests {
    static func savedRoutePhotos() throws {
        try savedRoutePhotoGeometry()
        savedRoutePhotoFraming()
        savedRoutePhotoCache()
        savedRouteSnapshotDeadline()
        savedRoutePhotoPersistence()
    }

    private static func photoGPX(_ name: String, latitude: Double, longitude: Double) -> Data {
        let points = [(latitude, longitude), (latitude + 0.002, longitude), (latitude + 0.004, longitude + 0.001)]
        let xml = points.map { "<trkpt lat=\"\($0.0)\" lon=\"\($0.1)\"/>" }.joined()
        return Data("<gpx version=\"1.1\"><trk><name>\(name)</name><trkseg>\(xml)</trkseg></trk></gpx>".utf8)
    }

    private static func savedRoutePhotoGeometry() throws {
        let suite = "saved-route-photos.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("saved-route-photos-\(UUID())")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let library = PhoneRouteLibrary(
            store: NavigationRouteFileStoreV1(rootDirectory: root),
            connectivity: PhoneWatchConnectivityCoordinator(),
            defaults: defaults,
            now: { now }
        )

        let london = try library.saveOffline(
            .gpx(data: photoGPX("Canal", latitude: 51.5, longitude: -0.1), fileName: "Canal.gpx", now: now),
            name: "Canal"
        ).summary
        let archive = try library.offlineArchive(for: london)
        guard let request = library.photoGeometryRequest(for: london) else {
            preconditionFailure("A saved route can be photographed")
        }
        check(request.identity == WatchRouteIdentityV1(archive: archive) && request.rootDirectory == root,
              "The photo request names the exact saved revision")
        let londonCoordinates = try request.displayCoordinates()
        check(londonCoordinates == archive.route.points,
              "Outside mainland China the photo draws the saved geometry unchanged")

        library.rename(london, to: "Renamed canal")
        check(library.photoGeometryRequest(for: london)?.identity == request.identity,
              "Renaming keeps the same photo identity")

        let otherRevision = SavedRoutePhotoGeometryRequest(
            identity: WatchRouteIdentityV1(routeID: archive.routeID, revision: archive.revision + 1,
                                           contentHash: archive.contentHash),
            rootDirectory: root,
            now: now
        )
        failure { _ = try otherRevision.displayCoordinates() }

        let shanghai = try library.saveOffline(
            .gpx(data: photoGPX("Bund", latitude: 31.23, longitude: 121.47), fileName: "Bund.gpx", now: now),
            name: "Bund"
        ).summary
        let shanghaiArchive = try library.offlineArchive(for: shanghai)
        let shifted = try library.photoGeometryRequest(for: shanghai)?.displayCoordinates() ?? []
        let expected = shanghaiArchive.route.points.map { point -> RouteCoordinateV1 in
            let converted = CoordinateConverter.wgs84ToGCJ02(lat: point.latitude, lon: point.longitude)
            return RouteCoordinateV1(latitude: converted.lat, longitude: converted.lon)
        }
        check(shifted == expected && shifted != shanghaiArchive.route.points,
              "In mainland China the photo uses Apple Maps coordinates, like the map preview")

        try library.delete(london)
        check(library.photoGeometryRequest(for: london) == nil,
              "A deleted route has no photo request")
        failure { _ = try request.displayCoordinates() }
        check(library.photoGeometryRequest(for: shanghai) != nil,
              "Deleting one route leaves the other's photo")
    }

    private static func savedRoutePhotoFraming() {
        let aspect = 52.0 / 36.0
        let route = [
            RouteCoordinateV1(latitude: 51.50, longitude: -0.12),
            RouteCoordinateV1(latitude: 51.52, longitude: -0.08),
            RouteCoordinateV1(latitude: 51.49, longitude: -0.10),
        ]
        guard let rect = SavedRoutePhotoFraming.mapRect(for: route, aspectRatio: aspect) else {
            preconditionFailure("A valid route can be framed")
        }
        check(route.allSatisfy {
            rect.contains(MKMapPoint(CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)))
        }, "The whole route is inside the photo")
        check(abs(rect.size.width / rect.size.height - aspect) < 0.0001,
              "The framed area has the photo's aspect ratio, so the map is not stretched")

        let short = [
            RouteCoordinateV1(latitude: 51.5, longitude: -0.1),
            RouteCoordinateV1(latitude: 51.50005, longitude: -0.1),
        ]
        let minimum = 400 * MKMapPointsPerMeterAtLatitude(51.5)
        check((SavedRoutePhotoFraming.mapRect(for: short, aspectRatio: aspect)?.size.height ?? 0) >= minimum,
              "A very short route keeps some street context")

        let dateLine = [
            RouteCoordinateV1(latitude: -16.5, longitude: 179.95),
            RouteCoordinateV1(latitude: -16.4, longitude: 179.999),
        ]
        let edge = SavedRoutePhotoFraming.mapRect(for: dateLine, aspectRatio: aspect)
        check(edge.map { $0.minX >= 0 && $0.maxX <= MKMapSize.world.width } == true,
              "A route beside the antimeridian is framed inside the world")
        check(SavedRoutePhotoFraming.mapRect(for: [], aspectRatio: aspect) == nil &&
              SavedRoutePhotoFraming.mapRect(for: route, aspectRatio: 0) == nil,
              "Empty geometry or a degenerate size is not framed")

        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 0.1, y: 0), CGPoint(x: 2, y: 0),
                      CGPoint(x: 2.1, y: 0), CGPoint(x: 2.2, y: 0)]
        check(SavedRoutePhotoFraming.simplified(points, minimumDistance: 0.5) ==
              [CGPoint(x: 0, y: 0), CGPoint(x: 2, y: 0), CGPoint(x: 2.2, y: 0)],
              "Drawing skips sub-pixel steps but keeps both ends")
    }

    private static func spinPhotos(
        until condition: () -> Bool, _ message: String, completed: () -> Int = { 0 }
    ) {
        let clock = ContinuousClock()
        var previous = completed()
        var deadline = clock.now.advanced(by: .seconds(5))
        while !condition() && clock.now < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            let progress = completed()
            if progress > previous {
                previous = progress
                deadline = clock.now.advanced(by: .seconds(5))
            }
        }
        check(condition(), message)
    }

    private static func isLoading(_ phase: SavedRoutePhotoCache.Phase?) -> Bool {
        if case .loading? = phase { return true }
        return false
    }

    private static func isUnavailable(_ phase: SavedRoutePhotoCache.Phase?) -> Bool {
        if case .unavailable? = phase { return true }
        return false
    }

    private static func savedRouteSnapshotDeadline() {
        let image = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!.makeImage()!
        let photo = SavedRoutePhoto(image: image, scale: 2)
        let stalled = SavedRoutePhotoGeometryRequest(
            identity: WatchRouteIdentityV1(
                routeID: UUID(), revision: 1, contentHash: String(repeating: "a", count: 64)
            ),
            rootDirectory: FileManager.default.temporaryDirectory, now: Date()
        )
        let next = SavedRoutePhotoGeometryRequest(
            identity: WatchRouteIdentityV1(
                routeID: UUID(), revision: 1, contentHash: String(repeating: "b", count: 64)
            ),
            rootDirectory: stalled.rootDirectory, now: stalled.now
        )
        var lateCallback: (@MainActor @Sendable (Result<SavedRoutePhoto, Error>) -> Void)?
        var cancellations = 0
        let cache = SavedRoutePhotoCache(concurrentRenders: 1) { request, _ in
            if request.identity == stalled.identity {
                return try await SavedRouteSnapshotRequest.load(
                    timeout: .milliseconds(30), start: { lateCallback = $0 },
                    cancel: { cancellations += 1 }
                )
            }
            return photo
        }
        let stalledLoad = Task { @MainActor in await cache.load(stalled, kind: .grid) }
        spinPhotos(until: { lateCallback != nil }, "The MapKit request starts")
        let queuedLoad = Task { @MainActor in await cache.load(next, kind: .detail) }
        spinPhotos(
            until: { cache.photo(next.identity, .detail) != nil },
            "A snapshot that never calls back times out and releases the slot for the detail preview"
        )
        check(cancellations == 1 && isUnavailable(cache.phase(stalled.identity, .grid)),
              "The timed-out row is unavailable and the snapshot is cancelled once")
        lateCallback?(.success(photo))
        check(cache.photo(stalled.identity, .grid) == nil, "A late callback cannot publish a discarded snapshot")
        _ = (stalledLoad, queuedLoad)
    }

    private static func savedRoutePhotoPersistence() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("saved-route-photo-disk-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = SavedRoutePhotoGeometryRequest(
            identity: WatchRouteIdentityV1(
                routeID: UUID(), revision: 1, contentHash: String(repeating: "a", count: 64)
            ),
            rootDirectory: directory, now: Date()
        )
        let image = CGContext(
            data: nil, width: 660, height: 396, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!.makeImage()!
        let disk = SavedRoutePhotoDiskCache(directory: directory)
        let original = SavedRoutePhotoCache(diskCache: disk) { _, _ in
            SavedRoutePhoto(image: image, scale: 3)
        }
        let requests = [request] + (1..<NavigationRouteFileStoreLimitsV1.phone.maximumArchiveCount).map { _ in
            SavedRoutePhotoGeometryRequest(
                identity: WatchRouteIdentityV1(routeID: UUID(), revision: 1, contentHash: request.identity.contentHash),
                rootDirectory: directory, now: request.now
            )
        }
        // Bound each operation, independent of the total time to write and reopen a full library.
        var completedThumbnails = 0
        var finished = false
        let test = Task { @MainActor in
            for request in requests {
                await original.prepareThumbnail(request, kind: .grid)
                completedThumbnails += 1
            }
            check(requests.allSatisfy { original.phase($0.identity, .grid) == nil },
                  "Preparing a full route library retains no decoded thumbnails")
            check((try? FileManager.default.contentsOfDirectory(atPath: directory.path).count) == requests.count,
                  "Every prepared thumbnail is saved to disk")

            let reopenedDisk = SavedRoutePhotoDiskCache(directory: directory)
            let reopened = SavedRoutePhotoCache(diskCache: reopenedDisk) { _, _ in
                throw SavedRoutePhotoProbeError()
            }
            for request in requests {
                await reopened.prepareThumbnail(request, kind: .grid)
                completedThumbnails += 1
            }
            check(reopened.renderCount == 0 && requests.allSatisfy { reopened.phase($0.identity, .grid) == nil },
                  "Relaunch preparation schedules no render or decode jobs for existing files")
            await reopened.load(request, kind: .grid)
            check(reopened.photo(request.identity, .grid)?.scale == 3,
                  "A new cache reads the saved thumbnail at its actual scale without rendering again")

            let key = SavedRoutePhotoKey(identity: request.identity, kind: .grid)
            let expired = await reopenedDisk.photo(for: key, deleteAfter: Date().addingTimeInterval(-1))
            check(expired == nil, "An expired route cannot use a saved thumbnail")

            await reopenedDisk.retain(only: [], revision: 2)
            await reopenedDisk.retain(only: [request.identity], revision: 1)
            await reopenedDisk.save(SavedRoutePhoto(image: image, scale: 2), for: key, deleteAfter: nil)
            let removed = await reopenedDisk.photo(for: key, deleteAfter: nil)
            check(removed == nil, "Pruning deletes removed route thumbnails and rejects late writes")
            check((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) == [],
                  "Pruning removes the thumbnail file")
            finished = true
        }
        spinPhotos(until: { finished }, "The persistent thumbnail lifecycle finishes",
                   completed: { completedThumbnails })
        _ = test
    }

    private static func savedRoutePhotoCache() {
        let probe = SavedRoutePhotoRenderProbe()
        let image = CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!.makeImage()!
        var finishCanceledRender: CheckedContinuation<Void, Never>?
        let cache = SavedRoutePhotoCache(capacity: [.thumbnail: 4, .detail: 1]) { request, kind in
            probe.started += 1
            if request.identity.revision == 2, probe.started == 2 {
                await withCheckedContinuation { finishCanceledRender = $0 }
                try Task.checkCancellation()
            }
            while !probe.released {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            if let error = probe.failure { throw error }
            return SavedRoutePhoto(image: image, scale: CGFloat(request.identity.revision))
        }
        func request(_ revision: UInt32, routeID: UUID = UUID()) -> SavedRoutePhotoGeometryRequest {
            SavedRoutePhotoGeometryRequest(
                identity: WatchRouteIdentityV1(routeID: routeID, revision: revision,
                                               contentHash: String(repeating: "a", count: 64)),
                rootDirectory: FileManager.default.temporaryDirectory,
                now: Date(timeIntervalSince1970: 1_800_000_000)
            )
        }

        // Two rows asking for the same revision share one render.
        let first = request(1)
        var finished = 0
        let a = Task { @MainActor in await cache.load(first, kind: .thumbnail); finished += 1 }
        let b = Task { @MainActor in await cache.load(first, kind: .thumbnail); finished += 1 }
        spinPhotos(until: { probe.started == 1 && isLoading(cache.phase(first.identity, .thumbnail)) },
                   "A requested photo is loading")
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        check(cache.renderCount == 1, "Concurrent requests for one revision are coalesced")
        probe.released = true
        spinPhotos(until: { finished == 2 }, "Both callers finish with the shared render")
        check(cache.photo(first.identity, .thumbnail)?.scale == 1, "The finished photo is cached")
        _ = (a, b)
        let ready = Task { @MainActor in await cache.load(first, kind: .thumbnail); finished += 1 }
        spinPhotos(until: { finished == 3 }, "A cached photo returns at once")
        check(cache.renderCount == 1, "Redraws and later rows reuse the cached photo")
        _ = ready

        // A row scrolled away before its photo arrived cancels the render.
        probe.released = false
        let second = request(2)
        let scrolledAway = Task { @MainActor in await cache.load(second, kind: .thumbnail) }
        spinPhotos(until: { finishCanceledRender != nil }, "The second photo starts")
        scrolledAway.cancel()
        spinPhotos(until: { cache.phase(second.identity, .thumbnail) == nil },
                   "Cancelling the only caller cancels its render without marking a failure")
        let reappeared = Task { @MainActor in await cache.load(second, kind: .thumbnail); finished += 1 }
        spinPhotos(until: { probe.started == 3 }, "The returning row can render while cancellation is still pending")
        finishCanceledRender?.resume()
        probe.released = true
        spinPhotos(until: { finished == 4 }, "The reappeared row gets its photo")
        check(cache.photo(second.identity, .thumbnail)?.scale == 2, "The new render is cached")
        _ = reappeared

        // One caller leaving does not cancel a render another still waits for.
        probe.released = false
        let shared = request(3)
        let leaving = Task { @MainActor in await cache.load(shared, kind: .thumbnail) }
        let staying = Task { @MainActor in await cache.load(shared, kind: .thumbnail); finished += 1 }
        spinPhotos(until: { probe.started == 4 }, "The shared photo starts")
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        leaving.cancel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        probe.released = true
        spinPhotos(until: { finished == 5 }, "The remaining caller still gets the photo")
        check(cache.photo(shared.identity, .thumbnail)?.scale == 3 && cache.renderCount == 4,
              "A render with a remaining caller is not cancelled or repeated")
        _ = staying

        // A MapKit failure is remembered until Try Again.
        probe.failure = SavedRoutePhotoProbeError()
        let failing = request(4)
        let failed = Task { @MainActor in await cache.load(failing, kind: .detail); finished += 1 }
        spinPhotos(until: { finished == 6 }, "A failed photo finishes")
        check(isUnavailable(cache.phase(failing.identity, .detail)), "A failed render is unavailable")
        let again = Task { @MainActor in await cache.load(failing, kind: .detail); finished += 1 }
        spinPhotos(until: { finished == 7 }, "A known failure returns at once")
        check(cache.renderCount == 5, "A failure is not retried on every redraw")
        probe.failure = nil
        cache.retry(failing.identity, .detail)
        let retried = Task { @MainActor in await cache.load(failing, kind: .detail); finished += 1 }
        spinPhotos(until: { finished == 8 }, "Try Again renders once more")
        check(cache.photo(failing.identity, .detail)?.scale == 4 && cache.renderCount == 6,
              "Try Again replaces the failure with the photo")
        _ = (failed, again, retried)

        // Large photos are bounded; thumbnails of other revisions are kept.
        let larger = request(5)
        let evicting = Task { @MainActor in await cache.load(larger, kind: .detail); finished += 1 }
        spinPhotos(until: { finished == 9 }, "The next large photo finishes")
        check(cache.photo(larger.identity, .detail)?.scale == 5 &&
              cache.phase(failing.identity, .detail) == nil &&
              cache.photo(first.identity, .thumbnail)?.scale == 1,
              "Only the least recent large photo is evicted")
        _ = evicting

        // Deleted or replaced revisions are dropped.
        cache.retain(only: [first.identity])
        check(cache.photo(first.identity, .thumbnail)?.scale == 1 &&
              cache.phase(second.identity, .thumbnail) == nil &&
              cache.phase(larger.identity, .detail) == nil,
              "Photos of revisions no longer saved are released")

        let offlineRoute = request(9)
        var previewTime = ContinuousClock().now
        var connected = false
        let recovering = SavedRoutePhotoCache(now: { previewTime }) { _, _ in
            guard connected else { throw SavedRoutePhotoError.blankMap }
            return SavedRoutePhoto(image: image, scale: 1)
        }
        let previewKinds: [SavedRoutePhotoKind] = [.thumbnail, .grid, .detail]
        var visits = 0
        func visitPreviews() -> Task<Void, Never> {
            Task { @MainActor in
                for kind in previewKinds { await recovering.load(offlineRoute, kind: kind) }
                visits += 1
            }
        }
        let offline = visitPreviews()
        spinPhotos(until: { visits == 1 }, "Offline previews finish with placeholders")
        check(previewKinds.allSatisfy { isUnavailable(recovering.phase(offlineRoute.identity, $0)) },
              "A blank snapshot is marked unavailable in every layout")

        connected = true
        previewTime = previewTime.advanced(by: .seconds(14))
        let early = visitPreviews()
        spinPhotos(until: { visits == 2 }, "Rows can reappear during the failure cooldown")
        check(recovering.renderCount == 3, "Rapid revisits do not start extra snapshots")

        previewTime = previewTime.advanced(by: .seconds(1))
        let recovered = visitPreviews()
        spinPhotos(until: { visits == 3 }, "Returning rows retry after the cooldown")
        check(recovering.photo(offlineRoute.identity, .thumbnail) != nil &&
              recovering.photo(offlineRoute.identity, .grid) != nil &&
              recovering.renderCount == 5,
              "Both thumbnail sizes recover in the same app session")
        check(isUnavailable(recovering.phase(offlineRoute.identity, .detail)),
              "The full preview still waits for an explicit Try Again")
        _ = (offline, early, recovered)

        var order: [UInt32] = []
        var releaseFirst: CheckedContinuation<Void, Never>?
        let bounded = SavedRoutePhotoCache(concurrentRenders: 1) { request, _ in
            order.append(request.identity.revision)
            if request.identity.revision == 1 {
                await withCheckedContinuation { releaseFirst = $0 }
            }
            try Task.checkCancellation()
            return SavedRoutePhoto(image: image, scale: 1)
        }
        let queuedRoute = request(6)
        let detailRoute = request(7)
        let discardedRoute = request(8)
        let occupyingSlot = Task { @MainActor in await bounded.load(first, kind: .grid) }
        spinPhotos(until: { releaseFirst != nil }, "The first grid photo occupies the renderer")
        let queued = Task { @MainActor in await bounded.load(queuedRoute, kind: .grid) }
        let detail = Task { @MainActor in await bounded.load(detailRoute, kind: .detail) }
        let discarded = Task { @MainActor in await bounded.load(discardedRoute, kind: .grid) }
        spinPhotos(until: {
            isLoading(bounded.phase(queuedRoute.identity, .grid)) &&
            isLoading(bounded.phase(detailRoute.identity, .detail)) &&
            isLoading(bounded.phase(discardedRoute.identity, .grid))
        }, "Excess preview jobs queue while the renderer is full")
        occupyingSlot.cancel()
        discarded.cancel()
        spinPhotos(until: {
            bounded.phase(first.identity, .grid) == nil &&
            bounded.phase(discardedRoute.identity, .grid) == nil
        }, "Cancelled jobs release their callers")
        check(order == [1], "A cancelling renderer continues to count against the concurrency limit")
        releaseFirst?.resume()
        spinPhotos(until: { bounded.photo(queuedRoute.identity, .grid) != nil },
                   "Queued renders proceed once the first renderer finishes")
        check(order == [1, 7, 6], "Detail loads first and a cancelled queued thumbnail never renders")
        _ = (queued, detail, discarded)
    }
}
