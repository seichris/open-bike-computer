import MapKit
import SwiftUI

/// Display coordinates only. Nothing here enters the route library, sync or file caches.
nonisolated struct RideMapTrack: Sendable {
    let ride: StravaRideUploadCandidate
    let segments: [[RouteCoordinateV1]]

    @concurrent static func load(
        _ ride: StravaRideUploadCandidate, reader: StravaRideHealthReader
    ) async throws -> RideMapTrack? {
        let points = try await reader.mapSegments(ride.workoutID)
        var segments: [[RouteCoordinateV1]] = []
        for part in points {
            try Task.checkCancellation()
            let line = part.compactMap { point -> RouteCoordinateV1? in
                guard let lat = point.latitude, let lon = point.longitude else { return nil }
                let coordinate = RouteCoordinateV1(latitude: lat, longitude: lon).mapDisplayCoordinate
                return coordinate.isValid ? coordinate : nil
            }
            if let first = line.first, line.contains(where: { $0 != first }) {
                segments.append(line)
            }
        }
        guard !segments.isEmpty else { return nil }
        return RideMapTrack(ride: ride, segments: segments)
    }
}

struct RideMapPreview {
    let ride: StravaRideUploadCandidate
    // A second selection may have more points after Watch sync.
    let id = UUID().uuidString
    let overlay: MapSavedRouteOverlay

    init?(_ track: RideMapTrack) {
        let lines = track.segments.map { segment in
            let points = segment.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            return MKPolyline(coordinates: points, count: points.count)
        }
        guard let first = lines.first else { return nil }
        ride = track.ride
        overlay = MapSavedRouteOverlay(identity: id, polyline: first, additionalSegments: Array(lines.dropFirst()))
    }
}

struct RideMapThumbnail: View {
    @EnvironmentObject private var uploads: StravaRideUploadService
    @Environment(\.scenePhase) private var phase
    let ride: StravaRideUploadCandidate
    let open: () -> Void
    @State private var photo: SavedRoutePhoto?

    var body: some View {
        let size = SavedRoutePhotoKind.thumbnail.size
        Button(action: open) {
            ZStack {
                Color(uiColor: .secondarySystemFill)
                if let photo {
                    Image(decorative: photo.image, scale: photo.scale).resizable().scaledToFill()
                } else {
                    Image(systemName: "map").foregroundStyle(.secondary)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Ride Map")
        .accessibilityValue(Text(ride.startDate, format: .dateTime.month().day().hour().minute()))
        .accessibilityIdentifier("rideMapThumbnail")
        .task(id: phase) {
            guard phase == .active else { photo = nil; return }
            // Avoid starting snapshots for rows scrolled past quickly.
            do {
                try await Task.sleep(for: .milliseconds(180))
                guard let track = try await RideMapTrack.load(ride, reader: uploads.healthReader) else { return }
                let result = try await SavedRoutePhotoRenderer.render(segments: track.segments, kind: .thumbnail)
                try Task.checkCancellation()
                photo = result
            } catch {
                if !Task.isCancelled { photo = nil }
            }
        }
    }
}

struct RideMapSheet: View {
    @EnvironmentObject private var uploads: StravaRideUploadService
    @Environment(\.dismiss) private var dismiss
    let ride: StravaRideUploadCandidate
    let showOnMap: ((RideMapTrack) -> Bool)?
    @State private var track: RideMapTrack?
    @State private var photo: SavedRoutePhoto?
    @State private var loading = true
    @State private var blocked = false
    @State private var retry = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    ZStack {
                        Color(uiColor: .secondarySystemFill)
                        if let photo {
                            Image(decorative: photo.image, scale: photo.scale).resizable().scaledToFill()
                        } else if loading {
                            ProgressView()
                        } else {
                            Image(systemName: "map").font(.largeTitle).foregroundStyle(.secondary)
                        }
                    }
                    .aspectRatio(SavedRoutePhotoRenderer.detailAspectRatio, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    RideMapSummary(ride: ride)
                    if let track, let showOnMap {
                        Button { blocked = !showOnMap(track) } label: {
                            SavedRouteActionLabel(title: "Show on Map", icon: "map")
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("showRideOnMap")
                        if blocked {
                            Text("Finish navigation or map planning before showing this ride.")
                        }
                    } else if !loading {
                        Text("No track available. Check workout route access in Health or wait for your Watch to sync.")
                            .foregroundStyle(.secondary)
                        Button("Try Again") { retry += 1 }
                    }
                }
                .padding()
            }
            .navigationTitle("Ride Map")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
        .task(id: retry) {
            loading = true
            defer { if !Task.isCancelled { loading = false } }
            let reader = uploads.healthReader
            if retry > 0 { try? await reader.requestMapAccess() }
            guard let loaded = try? await RideMapTrack.load(ride, reader: reader), !Task.isCancelled else { return }
            track = loaded
            let result = try? await SavedRoutePhotoRenderer.render(segments: loaded.segments, kind: .detail)
            guard !Task.isCancelled else { return }
            photo = result
        }
    }
}

private struct RideMapSummary: View {
    let ride: StravaRideUploadCandidate
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(ride.startDate, format: .dateTime.weekday().month().day().year().hour().minute())
                .font(.headline)
            HStack {
                if let meters = ride.distanceMeters {
                    Text(Measurement(value: meters, unit: UnitLength.meters),
                         format: .measurement(width: .abbreviated, usage: .road))
                }
                Text(Duration.seconds(ride.activeDuration), format: .time(pattern: .hourMinuteSecond))
            }.font(.subheadline.monospacedDigit())
        }
    }
}

struct RideMapCard: View {
    let ride: StravaRideUploadCandidate
    let onHide: () -> Void

    var body: some View {
        HStack {
            RideMapSummary(ride: ride)
            Spacer()
            Button(action: onHide) {
                Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("hideRideMap")
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
    }
}
