import MapKit
import SwiftUI
import UIKit

/// One photo cache for Settings and the Saved Routes shortcut, so reopening
/// either does not render the same revisions again.
@MainActor
enum SavedRoutePhotos {
    static let store = SavedRoutePhotoCache(
        diskCache: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first.map {
            SavedRoutePhotoDiskCache(directory: $0.appendingPathComponent("SavedRoutePreviews-v1", isDirectory: true))
        },
        render: SavedRoutePhotoRenderer.render
    )
}

/// Draws a saved route over a light, flat Apple Maps snapshot.
nonisolated enum SavedRoutePhotoRenderer {
    private struct Style {
        let lineWidth: CGFloat
        let paddingFraction: Double
        let showsEndpoints: Bool
    }

    /// The row thumbnail matches the Saved Maps thumbnail frame.
    static let thumbnailSize = SavedRoutePhotoKind.thumbnail.size
    static let detailAspectRatio: CGFloat = 5.0 / 3.0
    private static let snapshotTimeout: Duration = .seconds(20)

    private static func style(for kind: SavedRoutePhotoKind) -> Style {
        switch kind {
        case .thumbnail:
            return Style(lineWidth: 2, paddingFraction: 0.14, showsEndpoints: false)
        case .grid:
            return Style(lineWidth: 3, paddingFraction: 0.12, showsEndpoints: false)
        case .detail:
            return Style(lineWidth: 4, paddingFraction: 0.1, showsEndpoints: true)
        }
    }

    @concurrent static func render(
        _ request: SavedRoutePhotoGeometryRequest,
        kind: SavedRoutePhotoKind
    ) async throws -> SavedRoutePhoto {
        try await render(segments: [request.displayCoordinates()], kind: kind)
    }

    /// The caller decides where a photo lives. Workout previews bypass
    /// SavedRoutePhotos.store entirely and only live in view state.
    @concurrent static func render(
        segments: [[RouteCoordinateV1]], kind: SavedRoutePhotoKind
    ) async throws -> SavedRoutePhoto {
        let coordinates = segments.count == 1 ? segments[0] : segments.flatMap { $0 }
        try Task.checkCancellation()
        let style = style(for: kind)
        let size = kind.size
        guard let mapRect = SavedRoutePhotoFraming.mapRect(
            for: coordinates,
            aspectRatio: Double(size.width / size.height),
            paddingFraction: style.paddingFraction
        ) else {
            throw SavedRoutePhotoError.invalidGeometry
        }
        let options = MKMapSnapshotter.Options()
        options.mapRect = mapRect
        options.size = size
        options.scale = kind.requestedScale
        options.traitCollection = UITraitCollection(userInterfaceStyle: .light)
        if #available(iOS 17.0, macCatalyst 17.0, *) {
            let configuration = MKStandardMapConfiguration(elevationStyle: .flat)
            configuration.pointOfInterestFilter = .excludingAll
            options.preferredConfiguration = configuration
        } else {
            options.mapType = .standard
            options.pointOfInterestFilter = .excludingAll
        }
        let snapshot = try await loadSnapshot(options)
        try Task.checkCancellation()
        guard let base = snapshot.image.cgImage,
              OfflineMapSnapshotPreviewRenderer.hasMeaningfulVisualVariation(base) else {
            throw SavedRoutePhotoError.blankMap
        }
        let scale = snapshot.image.scale
        let image = try draw(segments, on: snapshot, base: base, scale: scale, style: style)
        return SavedRoutePhoto(image: image, scale: scale)
    }

    @MainActor
    private static func loadSnapshot(_ options: MKMapSnapshotter.Options) async throws -> MKMapSnapshotter.Snapshot {
        let snapshotter = MKMapSnapshotter(options: options)
        return try await SavedRouteSnapshotRequest.load(
            timeout: snapshotTimeout,
            start: { complete in
                snapshotter.start { snapshot, error in
                    if let snapshot {
                        complete(.success(snapshot))
                    } else {
                        complete(.failure(error ?? SavedRoutePhotoError.blankMap))
                    }
                }
            },
            cancel: { snapshotter.cancel() }
        )
    }

    private static func draw(
        _ segments: [[RouteCoordinateV1]],
        on snapshot: MKMapSnapshotter.Snapshot,
        base: CGImage,
        scale: CGFloat,
        style: Style
    ) throws -> CGImage {
        let path = CGMutablePath()
        var first: CGPoint?
        var last: CGPoint?
        for coordinates in segments {
            var projected: [CGPoint] = []
            projected.reserveCapacity(coordinates.count)
            for (index, coordinate) in coordinates.enumerated() {
                if index.isMultiple(of: 1024) { try Task.checkCancellation() }
                projected.append(snapshot.point(for: CLLocationCoordinate2D(
                    latitude: coordinate.latitude, longitude: coordinate.longitude
                )))
            }
            let points = SavedRoutePhotoFraming.simplified(projected, minimumDistance: 0.5)
            guard points.count > 1 else { continue }
            first = first ?? points.first
            last = points.last
            path.move(to: points[0])
            for point in points.dropFirst() { path.addLine(to: point) }
        }
        guard let first, let last,
              let context = CGContext(
                data: nil, width: base.width, height: base.height,
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { throw SavedRoutePhotoError.blankMap }

        context.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
        // MapKit provides top-left points while Core Graphics starts at the bottom.
        context.translateBy(x: 0, y: CGFloat(base.height))
        context.scaleBy(x: scale, y: -scale)
        context.setLineJoin(.round)
        context.setLineCap(.round)
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.9))
        context.setLineWidth(style.lineWidth + 2)
        context.addPath(path)
        context.strokePath()
        context.setStrokeColor(CGColor(red: 0, green: 0.48, blue: 1, alpha: 1))
        context.setLineWidth(style.lineWidth)
        context.addPath(path)
        context.strokePath()

        if style.showsEndpoints {
            let startColor = CGColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1)
            let endColor = CGColor(red: 1, green: 0.23, blue: 0.19, alpha: 1)
            for (point, color) in [(first, startColor), (last, endColor)] {
                let radius = style.lineWidth + 2
                let rect = CGRect(
                    x: point.x - radius, y: point.y - radius,
                    width: radius * 2, height: radius * 2
                )
                context.setFillColor(color)
                context.fillEllipse(in: rect)
                context.setStrokeColor(CGColor(gray: 1, alpha: 1))
                context.setLineWidth(2)
                context.strokeEllipse(in: rect)
            }
        }
        guard let result = context.makeImage() else { throw SavedRoutePhotoError.blankMap }
        return result
    }
}

/// The saved route a photo sheet shows. It keeps the summary so Show on Map
/// re-reads the same exact revision as the row did.
struct SavedRoutePhotoPresentation: Identifiable, Equatable {
    let route: PlannedRouteSummaryV1
    let displayName: String

    var identity: WatchRouteIdentityV1 {
        WatchRouteIdentityV1(
            routeID: route.id,
            revision: route.revision,
            contentHash: route.contentHash
        )
    }

    var id: String {
        "saved-route-photo:\(route.id.uuidString)|\(route.revision)|\(route.contentHash)"
    }
}

/// The row image, sized and shaped like the Saved Maps thumbnail. The
/// placeholder stays while loading or when no photo can be made.
struct SavedRouteThumbnail: View {
    let store: SavedRoutePhotoCache
    let identity: WatchRouteIdentityV1
    let kind: SavedRoutePhotoKind
    let request: SavedRoutePhotoGeometryRequest?
    @State private var photo: SavedRoutePhoto?

    private var isGrid: Bool { kind == .grid }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: isGrid ? 9 : 7, style: .continuous)
        Group {
            if isGrid {
                Color.clear
                    .aspectRatio(SavedRoutePhotoRenderer.detailAspectRatio, contentMode: .fit)
            } else {
                Color.clear.frame(
                    width: SavedRoutePhotoRenderer.thumbnailSize.width,
                    height: SavedRoutePhotoRenderer.thumbnailSize.height
                )
            }
        }
        .overlay { imageContent(shape: shape) }
        .clipShape(shape)
        .overlay { shape.stroke(Color.secondary.opacity(0.16), lineWidth: 0.5) }
        .contentShape(shape)
        .accessibilityHidden(true)
        .task(id: request != nil) {
            guard let request else {
                photo = nil
                return
            }
            await store.load(request, kind: kind)
            guard !Task.isCancelled else { return }
            photo = store.photo(identity, kind)
        }
    }

    private func imageContent(shape: RoundedRectangle) -> some View {
        ZStack {
            shape.fill(Color(uiColor: .secondarySystemFill))

            if request != nil, let image = photo ?? store.photo(identity, kind) {
                Image(decorative: image.image, scale: image.scale)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "map")
                    .font(.system(size: isGrid ? 24 : 16, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// A larger still photo of the saved route. It never starts navigation or
/// Watch transfer; Show on Map uses the same exact-revision map action as
/// before.
struct SavedRoutePhotoSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.savedRouteMapAction) private var mapAction
    @ObservedObject var library: PhoneRouteLibrary
    let store: SavedRoutePhotoCache
    let presentation: SavedRoutePhotoPresentation
    @State private var loadAttempt = 0
    @State private var loadedPhoto: SavedRoutePhoto?
    @State private var loadFailed = false
    @State private var errorMessage: String?

    var body: some View {
        let route = presentation.route
        let request = library.photoGeometryRequest(for: route)
        let isAvailable = request != nil

        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    photo(isAvailable: isAvailable)

                    Text(MKDistanceFormatter().string(fromDistance: route.distanceMeters))
                        .font(.subheadline)
                        .accessibilityIdentifier("savedRoutePhotoDetails")

                    if let attribution = providerAttribution(for: route) {
                        Text(attribution)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Button(action: showOnMap) {
                        SavedRouteActionLabel(title: "Show on Map", icon: "map")
                    }
                    .buttonStyle(.plain)
                    .disabled(!canShowOnMap(isAvailable: isAvailable))
                    .opacity(canShowOnMap(isAvailable: isAvailable) ? 1 : 0.5)
                    .accessibilityLabel("Show \(presentation.displayName) on map")
                    .accessibilityHint(
                        mapAction?.isNavigationActive == true
                            ? "Available after navigation stops"
                            : "Previews the saved route without starting navigation"
                    )
                    .accessibilityIdentifier("showSavedRouteOnMap-\(route.id.uuidString)")
                    .padding(.top, 4)

                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(16)
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle(presentation.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .task(id: "\(presentation.id)#\(loadAttempt)#\(isAvailable)") {
            loadedPhoto = nil
            loadFailed = false
            guard let request else { return }
            await store.load(request, kind: .detail)
            guard !Task.isCancelled else { return }
            loadedPhoto = store.photo(request.identity, .detail)
            loadFailed = loadedPhoto == nil
        }
    }

    @ViewBuilder
    private func photo(isAvailable: Bool) -> some View {
        if isAvailable, let image = loadedPhoto ?? store.photo(presentation.identity, .detail) {
            Image(decorative: image.image, scale: image.scale)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityLabel("\(presentation.displayName) map preview with the route drawn")
                .accessibilityIdentifier("savedRoutePhotoImage")
        } else {
            Color(uiColor: .secondarySystemFill)
                .aspectRatio(SavedRoutePhotoRenderer.detailAspectRatio, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    if !isAvailable {
                        Label("This route is no longer saved", systemImage: "map")
                            .foregroundStyle(.secondary)
                    } else if loadFailed {
                        VStack(spacing: 8) {
                            Label("Map preview unavailable", systemImage: "map")
                                .foregroundStyle(.secondary)
                            Button("Try Again") {
                                store.retry(presentation.identity, .detail)
                                loadAttempt += 1
                            }
                        }
                    } else {
                        ProgressView("Loading map preview…")
                    }
                }
        }
    }

    /// The route provider's credit, as the map preview card shows it. A GPX
    /// file the rider imported has none.
    private func providerAttribution(for route: PlannedRouteSummaryV1) -> String? {
        [
            RouteProviderPolicyV1.mapKit,
            RouteProviderPolicyV1.mapKitSavedOnPhone,
            RouteProviderPolicyV1.strava,
            RouteProviderPolicyV1.valhallaDetour,
            RouteProviderPolicyV1.valhallaSavedOnPhone,
        ].first { $0.providerID == route.providerID }?.attribution
    }

    private func canShowOnMap(isAvailable: Bool) -> Bool {
        mapAction != nil && mapAction?.isNavigationActive != true && isAvailable
    }

    private func showOnMap() {
        guard let mapAction else { return }
        errorMessage = nil
        do {
            // On success the main map closes Settings and this sheet.
            try mapAction.perform {
                try library.mapSelection(for: presentation.route)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
