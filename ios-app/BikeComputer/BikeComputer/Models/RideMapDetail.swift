import Combine
import Foundation

/// Shows a ride on the main map, unless navigation or map planning has it.
/// The main screen makes a new one with every update.
struct RideMapAction {
    let id = UUID()
    let isBlocked: Bool
    /// False when the map was taken in the meantime.
    let show: (RideMapTrack) -> Bool
}

/// What the sheet of one opened ride shows, and when it reads the ride again.
@MainActor
final class RideMapDetail: ObservableObject {
    /// The sheet runs `load` once for each new value.
    struct Request: Equatable {
        var number = 0
        /// The rider tapped, so iOS may ask for Health access.
        var mayAsk = true
        /// The background ends a read and drops what it found: access can
        /// change in the Health app. The ride is read again on return.
        var isInBackground = false
    }

    @Published private(set) var request = Request()
    @Published private(set) var track: RideMapTrack?
    @Published private(set) var photo: SavedRoutePhoto?
    @Published private(set) var problem: RideMapProblem?
    @Published private(set) var photoFailed = false
    /// The action that said no when the rider tapped it.
    @Published private var refusedAction: UUID?
    /// The last answer about Health access that `problem` knows of.
    private var problemRevision = 0

    var isLoading: Bool { photo == nil && problem == nil && !photoFailed }

    /// Reads the ride, then draws its map. After a failed map the track is
    /// still here, so only the map is tried again.
    func load(_ ride: StravaRideUploadCandidate, from maps: RideMapStore) async {
        let current = request
        problem = nil
        photoFailed = false
        if current.isInBackground {
            track = nil
            photo = nil
            return
        }
        do {
            let loaded: RideMapTrack
            if let track {
                loaded = track
            } else {
                loaded = try await maps.track(for: ride, mayAsk: current.mayAsk)
                guard isCurrent(current) else { return }
                track = loaded
            }
            let image = try await maps.photo(of: loaded)
            guard isCurrent(current) else { return }
            photo = image
        } catch {
            guard isCurrent(current), !(error is CancellationError) else { return }
            if track == nil {
                problem = error as? RideMapProblem ?? .unreadable
                problemRevision = maps.accessRevision
            } else {
                photoFailed = true
            }
        }
    }

    /// A new request ends the one before at once, not only when SwiftUI
    /// cancels its task.
    private func isCurrent(_ other: Request) -> Bool { !Task.isCancelled && other == request }

    /// The rider's tap on the button below a problem.
    func retry() { start(mayAsk: true) }

    func phaseChanged(isInBackground: Bool) {
        guard request.isInBackground != isInBackground else { return }
        start(mayAsk: false, isInBackground: isInBackground)
    }

    /// The answer to a Health question can come after the sheet gave up on it:
    /// the rider left the app with the question open and came back. A read
    /// under way sees the answer itself.
    func accessChanged(_ revision: Int) {
        guard problem?.canRetry == true, revision != problemRevision, !request.isInBackground else { return }
        start(mayAsk: false)
    }

    private func start(mayAsk: Bool, isInBackground: Bool = false) {
        problem = nil
        photoFailed = false
        request = Request(number: request.number + 1, mayAsk: mayAsk, isInBackground: isInBackground)
    }

    /// A refusal holds only for the action it came from. The next one knows
    /// again whether the map is free.
    func isBlocked(_ action: RideMapAction) -> Bool { action.isBlocked || refusedAction == action.id }

    func show(on action: RideMapAction) {
        guard let track else { return }
        refusedAction = action.show(track) ? nil : action.id
    }
}
