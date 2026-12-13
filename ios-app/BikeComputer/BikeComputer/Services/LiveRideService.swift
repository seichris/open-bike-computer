import Combine
import CoreLocation
import Foundation

/// Shared distance and moving time. The phone stream now reports every
/// stationary fix for its stall watchdog, so jitter at a stop must not become
/// progress: distance counts from the last counted point, like the former 5 m
/// Core Location filter, and moving time prefers Core Location's speed.
nonisolated struct SharedRideProgress {
    static let minimumDisplacementMeters: CLLocationDistance = 5
    static let continuityInterval: TimeInterval = 30
    static let movingSpeed: CLLocationSpeed = 0.5
    private(set) var distanceMeters = 0.0
    private(set) var movingSeconds = 0.0
    private var anchor: CLLocation?
    private var previousFixAt: Date?

    mutating func add(_ location: CLLocation) {
        guard let anchor, let previousFixAt else {
            self.anchor = location
            previousFixAt = location.timestamp
            return
        }
        let interval = location.timestamp.timeIntervalSince(previousFixAt)
        guard interval > 0 else { return }
        self.previousFixAt = location.timestamp
        // A silent interval cannot be credited; restart from this fix.
        guard interval <= Self.continuityInterval else {
            self.anchor = location
            return
        }
        let meters = anchor.distance(from: location)
        var countedSpeed: CLLocationSpeed?
        if meters >= Self.minimumDisplacementMeters {
            let speed = meters / location.timestamp.timeIntervalSince(anchor.timestamp)
            if speed <= 60 {
                distanceMeters += meters
                countedSpeed = speed
            }
            self.anchor = location
        }
        // Doppler speed is not inflated by stationary position jitter. Without
        // it, only an interval that left the last counted point is moving.
        let moving = location.speed >= 0
            ? location.speed > Self.movingSpeed
            : (countedSpeed ?? 0) > Self.movingSpeed
        if moving { movingSeconds += interval }
    }
}

@MainActor
final class LiveRideService: ObservableObject {
    @Published private(set) var ride: SocialGroupRide?
    @Published private(set) var invitationCode: String?
    @Published private(set) var isRotatingInvitation = false
    @Published private(set) var riders: [SocialRider] = []
    @Published private(set) var isSharing = false
    @Published private(set) var error: String?
    @Published private(set) var messages: [SocialQuickMessage] = []
    /// What `error` describes, so each notice clears when its own condition resolves.
    enum Notice: Int, Comparable {
        case reconnecting, publishFailed, sharingEnded
        static func < (a: Notice, b: Notice) -> Bool { a.rawValue < b.rawValue }
    }
    private(set) var notice: Notice?
    var prepareLocation: (() async -> Bool)?
    var loadInvitation: ((String) -> SocialRideInvitation?)?
    var saveInvitation: ((String, SocialRideInvitation?) -> Void)?
    @Published private(set) var previewID: String?
    var invitationURL: URL? {
        guard let invitationCode else { return nil }
        return URL(string: "https://bicino.com/social/ride" + (previewID.map { "/\($0)" } ?? "") + "#\(invitationCode)")
    }
    var onRidersChanged: (([SocialRider]) -> Void)?
    var onCapabilitiesChanged: ((SocialCapabilities) -> Void)?
    private let client: any SocialRideNetworking
    private let uptime: () -> TimeInterval
    private let pollNanoseconds: UInt64
    private let reconnectNanoseconds: UInt64
    private var sharingRevision = UUID()
    /// Consent epochs the server has replaced in response to this phone's own
    /// consent changes. A live snapshot still carrying one was read before that
    /// change, whatever its server clock says, so it cannot describe sharing now.
    private var retiredEpochs: Set<String> = []
    private var sharingDeadline = 0.0
    private var stream: Task<Void, Never>?
    private var publisher: Task<Void, Never>?
    private var socket: (any SocialSocket)?
    private(set) var latestLocation: CLLocation?
    private var sharedProgress = SharedRideProgress()
    private var sharingStartedAt = 0.0
    private var lastPublished: Date?
    private var sequence = 0
    private var localEpoch = UUID()
    private var snapshotClock: SocialSnapshotClock?
    private var awaitingLocationAuthorization = false

    init(client: any SocialRideNetworking, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         pollNanoseconds: UInt64 = 3_000_000_000, reconnectNanoseconds: UInt64 = 3_000_000_000) {
        self.client = client; self.uptime = uptime
        self.pollNanoseconds = pollNanoseconds; self.reconnectNanoseconds = reconnectNanoseconds
    }

    /// A more important notice is never hidden by a lesser one.
    private func show(_ kind: Notice, _ message: String) {
        guard notice.map({ kind >= $0 }) ?? true else { return }
        notice = kind
        error = message
    }

    private func resolve(_ kind: Notice) {
        guard notice == kind else { return }
        notice = nil
        error = nil
    }

    private func clearNotice() {
        notice = nil
        error = nil
    }

    func updateLocation(_ location: CLLocation?) {
        latestLocation = location
        guard isSharing, let location, location.horizontalAccuracy >= 0,
              location.horizontalAccuracy <= 100, abs(location.timestamp.timeIntervalSinceNow) < 30 else { return }
        sharedProgress.add(location)
    }

    func select(_ selected: SocialGroupRide, shareOnJoin: Bool = false) async throws {
        let previousEpoch = localEpoch
        let response = try await client.timedRequest("group-rides/\(selected.id)", method: "GET", body: nil, contentType: "application/json", query: [])
        var ride = try JSONDecoder().decode(SocialGroupRide.self, from: response.data)
        guard previousEpoch == localEpoch else { return }
        await stopSharing()
        guard previousEpoch == localEpoch else { return }
        reset()
        let initialClock = SocialSnapshotClock(requestedAt: response.startedAt, serverTime: ride.serverTime)
        self.snapshotClock = initialClock
        ride.riders = initialClock.fresh(ride.riders)
        self.ride = ride
        let stored = loadInvitation?(ride.id)
        invitationCode = selected.joinCode ?? stored?.code
        previewID = stored?.previewID
        rememberInvitation()
        onRidersChanged?(ride.riders)
        // Reopening a server session never silently restarts this phone's GPS publication.
        isSharing = false
        let epoch = localEpoch
        stream = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled && epoch == self.localEpoch {
                do {
                    self.socket?.cancel(with: .goingAway, reason: nil)
                    let socket = try await self.client.socket(rideID: ride.id)
                    guard !Task.isCancelled, epoch == self.localEpoch else { return }
                    self.socket = socket
                    socket.resume()
                    while !Task.isCancelled && epoch == self.localEpoch {
                        let message = try await socket.receive()
                        let data: Data
                        switch message {
                        case .data(let value): data = value
                        case .string(let value): data = Data(value.utf8)
                        @unknown default: throw SocialFailure.invalidResponse
                        }
                        guard data.count < 4 * 1024 * 1024 else { throw SocialFailure.invalidResponse }
                        var document = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
                        if document["route"] == nil, let route = self.ride?.route {
                            document["route"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(route))
                        }
                        var next = try JSONDecoder().decode(SocialGroupRide.self, from: JSONSerialization.data(withJSONObject: document))
                        guard epoch == self.localEpoch, next.id == ride.id else { break }
                        // Ordered by consent generation, not by server clocks: a snapshot
                        // from before an accepted change of ours is skipped; the next one
                        // follows within seconds. The current epoch (including a server-side
                        // expiry, which keeps it) and other devices' newer epochs apply.
                        if self.retiredEpochs.contains(next.epoch) { continue }
                        if let capabilities = document["capabilities"] {
                            self.onCapabilitiesChanged?(try JSONDecoder().decode(SocialCapabilities.self,
                                from: JSONSerialization.data(withJSONObject: capabilities)))
                        }
                        next.riders = (self.snapshotClock ?? initialClock).fresh(next.riders)
                        self.ride = next
                        self.riders = next.riders
                        if !next.sharing { self.isSharing = false }
                        // A healthy snapshot ends a reconnect, sharing or not.
                        self.resolve(.reconnecting)
                        self.onRidersChanged?(self.riders)
                        try? await self.refreshMessages()
                    }
                } catch {
                    guard !Task.isCancelled, epoch == self.localEpoch else { return }
                    self.riders.removeAll { $0.age(at: Date()) >= 60 }
                    self.onRidersChanged?(self.riders)
                    self.show(.reconnecting, String(localized: "Reconnecting. Older rider positions expire automatically."))
                    // Re-fetching checks membership; an explicit revoked/ended result
                    // clears the room, while transport loss can reconnect safely.
                    do {
                        let response = try await self.client.timedRequest("group-rides/\(ride.id)", method: "GET", body: nil, contentType: "application/json", query: [])
                        guard !Task.isCancelled, epoch == self.localEpoch else { return }
                        if let refreshed = try? JSONDecoder().decode(SocialGroupRide.self, from: response.data),
                           refreshed.id == ride.id {
                            let candidate = SocialSnapshotClock(requestedAt: response.startedAt, serverTime: refreshed.serverTime)
                            self.snapshotClock = (self.snapshotClock ?? initialClock).refreshed(with: candidate)
                        }
                    } catch {
                        guard !Task.isCancelled, epoch == self.localEpoch else { return }
                        if Self.endsRoomAccess(error) {
                            self.reset()
                            return
                        }
                    }
                    guard !Task.isCancelled, epoch == self.localEpoch else { return }
                    try? await Task.sleep(nanoseconds: self.reconnectNanoseconds)
                }
            }
        }
        if shareOnJoin { await beginSharingOnJoin() }
    }

    private static func endsRoomAccess(_ error: Error) -> Bool {
        guard let failure = error as? SocialFailure else { return false }
        if failure.endsAccountSession { return true }
        if case .server(let code) = failure {
            return ["ride_ended", "ride_closed", "membership_required", "not_found", "feature_unavailable"].contains(code)
        }
        return false
    }

    private func beginSharingOnJoin() async {
        let selection = localEpoch
        do { try await startSharing(stats: true) }
        catch SocialFailure.cancelled { }
        catch {
            guard selection == localEpoch else { return }
            if case SocialFailure.server("location_access_required") = error {
                awaitingLocationAuthorization = true
                show(.sharingEnded, String(localized: "You joined the ride. Allow location access in iPhone Settings, then return to Bicino to share your live ride."))
            } else {
                show(.sharingEnded, String(localized: "You joined the ride, but live sharing could not start. \(error.localizedDescription)"))
            }
        }
    }

    func locationAuthorizationChanged(authorized: Bool) {
        guard authorized, awaitingLocationAuthorization, ride != nil else { return }
        awaitingLocationAuthorization = false
        let selection = localEpoch
        Task {
            guard selection == localEpoch else { return }
            await beginSharingOnJoin()
        }
    }

    private func rememberInvitation() {
        guard let ride, let invitationCode else { return }
        saveInvitation?(ride.id, SocialRideInvitation(code: invitationCode, previewID: previewID))
    }

    func setPreview(_ id: String, for rideID: String) {
        guard ride?.id == rideID, UUID(uuidString: id) != nil else { return }
        previewID = id
        rememberInvitation()
    }

    private func changeConsent(ride: SocialGroupRide, location: Bool, stats: Bool, revision: UUID) async throws -> SocialGroupRide {
        var expected = ride.epoch
        let selection = localEpoch
        for attempt in 0...1 {
            guard revision == sharingRevision else { throw SocialFailure.cancelled }
            do {
                let response = try await client.timedJSON("group-rides/\(ride.id)/consent", method: "POST",
                    body: ["epoch": expected, "location": location, "stats": stats])
                // Accepted: the server replaced `expected` with a new epoch, even if a
                // newer local choice now discards this response.
                if selection == localEpoch { retiredEpochs.formUnion([ride.epoch, expected]) }
                guard revision == sharingRevision else { throw SocialFailure.cancelled }
                var updated = try JSONDecoder().decode(SocialGroupRide.self, from: JSONSerialization.data(withJSONObject: response.value))
                let candidate = SocialSnapshotClock(requestedAt: response.startedAt, serverTime: updated.serverTime)
                if selection == localEpoch {
                    snapshotClock = snapshotClock?.refreshed(with: candidate) ?? candidate
                }
                updated.riders = (snapshotClock ?? candidate).fresh(updated.riders)
                return updated
            } catch SocialFailure.server("consent_changed") {
                guard revision == sharingRevision else { throw SocialFailure.cancelled }
                guard attempt == 0 else { throw SocialFailure.server("consent_changed") }
                let current = try await client.json("group-rides/\(ride.id)/consent")
                guard let epoch = current["epoch"] as? String else { throw SocialFailure.invalidResponse }
                expected = epoch
            }
        }
        throw SocialFailure.server("consent_changed")
    }

    func startSharing(stats: Bool) async throws {
        let selectionEpoch = localEpoch
        let initialRevision = sharingRevision
        guard await prepareLocation?() == true else { throw SocialFailure.server("location_access_required") }
        guard selectionEpoch == localEpoch, initialRevision == sharingRevision else { throw SocialFailure.cancelled }
        guard let ride else { throw SocialFailure.unavailable }
        sharingRevision = UUID()
        let revision = sharingRevision
        let requestedAt = uptime()
        publisher?.cancel(); publisher = nil; isSharing = false
        let updated = try await changeConsent(ride: ride, location: true, stats: stats, revision: revision)
        guard selectionEpoch == localEpoch, revision == sharingRevision else { throw SocialFailure.cancelled }
        guard updated.sharing else { throw SocialFailure.server("sharing_disabled") }
        self.ride = updated
        sharedProgress = SharedRideProgress()
        sharingStartedAt = uptime()
        sharingDeadline = requestedAt + min(4 * 3600, max(0, (updated.sharingExpiresAt ?? (updated.serverTime + 60)) - updated.serverTime))
        clearNotice()
        isSharing = true
        sequence = 0
        lastPublished = nil
        publisher?.cancel()
        let epoch = localEpoch
        publisher = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled && epoch == self.localEpoch && revision == self.sharingRevision && self.isSharing {
                if self.uptime() >= self.sharingDeadline {
                    await self.stopSharing()
                    guard epoch == self.localEpoch, !self.isSharing else { return }
                    self.show(.sharingEnded, String(localized: "Location sharing ended."))
                    return
                }
                if let location = self.latestLocation,
                   location.horizontalAccuracy >= 0, location.horizontalAccuracy <= 100,
                   abs(location.timestamp.timeIntervalSinceNow) < 30,
                   location.timestamp != self.lastPublished {
                    var state: [String: Any] = ["latitude": location.coordinate.latitude,
                        "longitude": location.coordinate.longitude,
                        "horizontalAccuracy": location.horizontalAccuracy,
                        "capturedAt": location.timestamp.timeIntervalSince1970,
                        "sequence": self.sequence, "epoch": updated.epoch]
                    if location.course >= 0 { state["course"] = location.course }
                    if stats && location.speed >= 0 { state["speed"] = min(60, location.speed) }
                    if stats {
                        state["distanceMeters"] = self.sharedProgress.distanceMeters
                        state["movingSeconds"] = self.sharedProgress.movingSeconds
                        state["elapsedSeconds"] = max(0, self.uptime()-self.sharingStartedAt)
                    }
                    // An accepted request can lose its response. Never reuse its sequence.
                    self.sequence += 1
                    do {
                        _ = try await self.client.json("group-rides/\(ride.id)/state", method: "POST", body: state)
                        guard revision == self.sharingRevision, epoch == self.localEpoch else { return }
                        self.lastPublished = location.timestamp
                        self.resolve(.publishFailed)
                    } catch {
                        guard revision == self.sharingRevision, epoch == self.localEpoch else { return }
                        if Self.endsRoomAccess(error) {
                            self.reset()
                            return
                        }
                        if error as? SocialFailure == .server("sharing_disabled") {
                            await self.stopSharing()
                            guard epoch == self.localEpoch, !self.isSharing else { return }
                            self.show(.sharingEnded, String(localized: "Location sharing ended."))
                            return
                        }
                        self.show(.publishFailed, String(localized: "Your last location update could not be shared."))
                    }
                }
                try? await Task.sleep(nanoseconds: self.pollNanoseconds)
            }
        }
    }

    func stopSharing() async {
        awaitingLocationAuthorization = false
        sharingRevision = UUID()
        let revision = sharingRevision
        isSharing = false
        publisher?.cancel()
        publisher = nil
        guard let ride else { return }
        if let updated = try? await changeConsent(ride: ride, location: false, stats: false, revision: revision), revision == sharingRevision {
            self.ride = updated
        }
    }

    func rotateInvitation() async throws {
        guard let ride else { throw SocialFailure.unavailable }
        guard !isRotatingInvitation else { throw SocialFailure.server("invitation_update_in_progress") }
        isRotatingInvitation = true
        invitationCode = nil
        let revision = localEpoch
        defer { if revision == localEpoch { isRotatingInvitation = false } }
        let value = try await client.json("group-rides/\(ride.id)/rotate-code", method: "POST")
        guard revision == localEpoch else { throw SocialFailure.cancelled }
        invitationCode = value["joinCode"] as? String
        rememberInvitation()
    }

    func leave(end: Bool = false) async throws {
        guard let ride else { return }
        let selection = localEpoch
        await stopSharing()
        guard selection == localEpoch else { throw SocialFailure.cancelled }
        if end { saveInvitation?(ride.id, nil) }
        reset()
        _ = try await client.json("group-rides/\(ride.id)/\(end ? "end" : "leave")", method: "POST")
    }

    func send(_ status: String) async throws {
        guard let ride else { return }
        let selection = localEpoch
        _ = try await client.json("group-rides/\(ride.id)/messages", method: "POST", body: ["status": status])
        guard selection == localEpoch else { throw SocialFailure.cancelled }
        try await refreshMessages()
    }

    func refreshMessages() async throws {
        guard let ride else { return }
        let selection = localEpoch
        let response = try JSONDecoder().decode(SocialPage<SocialQuickMessage>.self,
            from: await client.request("group-rides/\(ride.id)/messages", method: "GET", body: nil, contentType: "application/json", query: [])).items
        guard selection == localEpoch, !Task.isCancelled else { throw SocialFailure.cancelled }
        messages = response
    }

    func reset() {
        awaitingLocationAuthorization = false
        sharingRevision = UUID()
        localEpoch = UUID()
        snapshotClock = nil
        retiredEpochs = []
        stream?.cancel(); stream = nil
        publisher?.cancel(); publisher = nil
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        isSharing = false; ride = nil; riders = []; messages = []; invitationCode = nil; isRotatingInvitation = false; previewID = nil
        clearNotice()  // Notices describe the room being left, never the next one.
        onRidersChanged?([])
    }
}
