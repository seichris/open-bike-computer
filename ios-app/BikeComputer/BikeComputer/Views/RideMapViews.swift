import SwiftUI

extension RideMapTrack {
    @concurrent static func load(
        _ ride: StravaRideUploadCandidate, reader: StravaRideHealthReader
    ) async throws -> RideMapTrack {
        try await RideMapTrack(ride: ride, parts: reader.mapSegments(ride.workoutID))
    }
}

extension RideMapStore {
    convenience init(reader: StravaRideHealthReader) {
        self.init(source: Source(
            accessNotAsked: { await reader.mapAccessNotAsked() },
            askForAccess: { try await reader.requestMapAccess() },
            track: { try await RideMapTrack.load($0, reader: reader) },
            // Not SavedRoutePhotos.store, which keeps thumbnails on disk.
            photo: { try await SavedRoutePhotoRenderer.render(segments: $0.segments, kind: $1) }
        ))
    }
}

struct RideMapThumbnail: View {
    @EnvironmentObject private var maps: RideMapStore
    @Environment(\.scenePhase) private var phase
    let ride: StravaRideUploadCandidate
    let layout: SettingsCollectionLayout
    let open: () -> Void
    @State private var photo: SavedRoutePhoto?

    /// Control Center or a notification makes the app inactive for a moment.
    /// Only the background drops a map and starts it again.
    private struct Request: Equatable {
        let isInBackground: Bool
        let attempt: Int
    }

    var body: some View {
        let kind: SavedRoutePhotoKind = layout == .grid ? .grid : .thumbnail
        let size = kind.size
        Button(action: open) {
            Color(uiColor: .secondarySystemFill)
                .aspectRatio(size.width / size.height, contentMode: .fit)
                .frame(width: layout == .grid ? nil : size.width)
                .overlay {
                    if phase != .background, let photo = photo ?? maps.cachedThumbnail(ride.workoutID, kind: kind) {
                        Image(decorative: photo.image, scale: photo.scale).resizable().scaledToFill()
                    } else {
                        Image(systemName: "map").foregroundStyle(.secondary)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Ride Map")
        .accessibilityValue(Text(ride.startDate, format: .dateTime.month().day().hour().minute()))
        .accessibilityIdentifier("rideMapThumbnail")
        .task(id: Request(
            isInBackground: phase == .background,
            attempt: maps.attempts[ride.workoutID, default: 0]
        )) {
            guard phase != .background else { photo = nil; return }
            let result = await maps.thumbnail(for: ride, kind: kind)
            if !Task.isCancelled, let result { photo = result }
        }
    }
}

struct RideMapSheet: View {
    @EnvironmentObject private var maps: RideMapStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    let ride: StravaRideUploadCandidate
    let mapAction: RideMapAction?
    @StateObject private var detail = RideMapDetail()

    /// Without a map to look at, its place can go down to the icon.
    private var smallestMap: CGFloat { detail.photo == nil && !detail.isLoading ? 40 : 90 }

    var body: some View {
        NavigationStack {
            // At half height the map gives way, so the actions below stay in
            // view on every phone. Large text scrolls instead.
            ViewThatFits(in: .vertical) {
                VStack(spacing: 12) {
                    mapImage.frame(minHeight: smallestMap, idealHeight: smallestMap)
                    RideMapSummary(ride: ride)
                }
                .padding(.horizontal)
                ScrollView {
                    VStack(spacing: 12) {
                        mapImage
                        RideMapSummary(ride: ride)
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.top, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .safeAreaInset(edge: .bottom, spacing: 10) { actions }
            .navigationTitle("Ride Map")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
        .task(id: detail.request) { await detail.load(ride, from: maps) }
        .onChange(of: phase) { detail.phaseChanged(isInBackground: $0 == .background) }
        .onChange(of: maps.accessRevision) { detail.accessChanged($0) }
    }

    private var mapImage: some View {
        Color(uiColor: .secondarySystemFill)
            .overlay {
                if let photo = detail.photo {
                    Image(decorative: photo.image, scale: photo.scale).resizable().scaledToFill()
                } else if detail.isLoading {
                    ProgressView()
                } else {
                    Image(systemName: "map").font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            .aspectRatio(SavedRoutePhotoRenderer.detailAspectRatio, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var actions: some View {
        VStack(spacing: 10) {
            if let problem = detail.problem {
                status(problem.message)
            } else if detail.photoFailed {
                status("Couldn’t load the map. Check your internet connection.")
            }
            if detail.photoFailed || detail.problem?.canRetry == true {
                Button(detail.problem == .accessNotAsked ? "Allow Health Access" : "Try Again") { detail.retry() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("retryRideMap")
            }
            if let mapAction, detail.problem == nil {
                if detail.isBlocked(mapAction) {
                    status("Finish navigation or map planning before showing this ride.")
                }
                Button { detail.show(on: mapAction) } label: {
                    SavedRouteActionLabel(title: "Show on Map", icon: "map")
                }
                .buttonStyle(.plain)
                .disabled(detail.track == nil || mapAction.isBlocked)
                .opacity(detail.track == nil || mapAction.isBlocked ? 0.5 : 1)
                .accessibilityIdentifier("showRideOnMap")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func status(_ message: LocalizedStringKey) -> some View {
        Text(message)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("rideMapStatus")
    }
}

private extension RideMapProblem {
    var message: LocalizedStringKey {
        switch self {
        case .accessNotAsked:
            "Allow Bicino to read workouts and workout routes in Health to see this map."
        case .noTrack:
            "This ride has no GPS track to show."
        case .syncing:
            "This route is still arriving from your Watch. Keep it nearby and try again."
        case .notFound:
            "No route found in Health. Check workout route access, or wait for your Watch to sync."
        case .unreadable:
            "Unlock your iPhone and check Health access."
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
