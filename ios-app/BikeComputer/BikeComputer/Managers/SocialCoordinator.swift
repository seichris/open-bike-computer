import Combine
import CryptoKit
import Foundation
import UIKit
import UserNotifications

@MainActor
final class SocialCoordinator: ObservableObject {
    let session: BicinoUserSession
    let client: BicinoSocialClient
    let live: LiveRideService
    let friendLive: FriendLiveService
    var visibleRiders: [SocialRider] {
        var seen = Set<String>()
        return (live.riders + friendLive.riders)
            .filter { $0.age(at: Date()) < 60 }
            .sorted { $0.age(at: Date()) < $1.age(at: Date()) }
            .filter { seen.insert($0.id).inserted }
    }
    let savedRouteSharing: SocialSavedRouteSharing
    @Published private(set) var profile: SocialProfile?
    @Published private(set) var capabilities = SocialCapabilities()
    @Published private(set) var friends: [SocialProfile] = []
    @Published private(set) var requests: [SocialFriendRequest] = []
    @Published private(set) var blocked: [SocialProfile] = []
    @Published private(set) var rides: [SocialGroupRide] = []
    @Published private(set) var invitations: [SocialInvite] = []
    @Published private(set) var sentInvitations: [SocialInvite] = []
    @Published private(set) var routes: [SocialContent] = []
    @Published private(set) var activities: [SocialContent] = []
    @Published private(set) var photos: [String: UIImage] = [:]
    @Published private(set) var photoRefreshRevision = 0
    @Published var error: String?

    func reportError(_ failure: Error) {
        guard !Task.isCancelled, !SocialFailure.isCancellation(failure) else { return }
        error = failure.localizedDescription
    }

    /// Informational outcome, such as an earlier deletion confirmed after relaunch.
    @Published var notice: String?
    @Published var pendingLink: URL?
    /// Alert registration is reported separately: it never makes a refresh or a
    /// successful friend, route or ride action look failed.
    @Published private(set) var notificationStatus: SocialNotificationBinding.Status = .inactive
    let notifications: SocialNotificationBinding
    let deletion: SocialAccountDeletion
    var onAccountDeleted: (@MainActor (String) -> Void)? {
        didSet {
            guard let onAccountDeleted, !pendingRetiredAccountUIDs.isEmpty else { return }
            let pending = pendingRetiredAccountUIDs
            pendingRetiredAccountUIDs.removeAll()
            for uid in pending { onAccountDeleted(uid) }
        }
    }
    private var pendingRetiredAccountUIDs: [String] = []
    private static let maxPhotoCacheCount = 128
    private static let maxInFlightPhotoLoads = 6
    private let profileEdits = SocialProfileMutationQueue()
    private var directoryRefresh: Task<SocialCapabilities, Error>?
    private var directoryRefreshedAt: Date?
    private lazy var photoStore = SocialPhotoStore<UIImage>(
        maxCacheCount: Self.maxPhotoCacheCount,
        maxInFlightLoads: Self.maxInFlightPhotoLoads,
        currentGeneration: { [weak self] in self?.session.generation ?? UUID() },
        isMediaEnabled: { [weak self] in self?.capabilities.media ?? false },
        protectedAvatarIDs: { [weak self] in self?.headerAvatarIDs ?? [] },
        fetch: { [weak self] asset in
            guard let self else { throw SocialFailure.cancelled }
            return try await self.client.request("media/\(asset)/marker")
        },
        decode: { UIImage(data: $0) },
        onPhotosChanged: { [weak self] updated in
            self?.photos = updated
        }
    )
    private lazy var capabilityController = SocialCapabilityController(
        isSignedIn: { [weak self] in self?.session.state == .signedIn },
        currentGeneration: { [weak self] in self?.session.generation ?? UUID() },
        currentOwner: { [weak self] in self?.session.currentUID },
        onCapabilitiesChanged: { [weak self] capabilities in
            self?.capabilities = capabilities
        },
        clearPhotos: { [weak self] in
            self?.photoStore.clear()
        },
        stopGroupSharing: { [weak self] in
            await self?.live.stopSharing()
        },
        resetGroupRide: { [weak self] in
            self?.live.reset()
        },
        startFriendLive: { [weak self] owner in
            self?.friendLive.setApplicationActive(UIApplication.shared.applicationState == .active)
            self?.friendLive.start(owner: owner)
        },
        stopFriendLive: { [weak self] in
            await self?.friendLive.stopAll()
        }
    )
    @Published private(set) var alertsAuthorized = false
    @Published private(set) var alertsDenied = false
    private var pushToken: String?
    @discardableResult
    func enableNotifications() async throws -> Bool {
        let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
        await refreshNotificationAuthorization()
        if allowed {
            UIApplication.shared.registerForRemoteNotifications()
        }
        return allowed
    }
    func refreshNotificationAuthorization() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        alertsAuthorized = [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
        alertsDenied = settings.authorizationStatus == .denied
    }
    func didRegisterNotifications(_ data: Data) {
        pushToken = data.map { String(format: "%02x", $0) }.joined()
        Task { await bindNotifications() }
    }
    private func bindNotifications() async {
        guard session.state == .signedIn, let pushToken else { return }
        await notifications.bind(token: pushToken)
    }
    /// Re-register on sign-in and launch so a migrated or rotated installation
    /// binding is restored without the rider re-enabling alerts.
    private func registerForAlertsIfAuthorized() async {
        await refreshNotificationAuthorization()
        guard session.state == .signedIn, alertsAuthorized else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }
    private var relay: SocialBLERelay?
    func bindBLE(_ ble: BLEManager) { relay = SocialBLERelay(ble: ble, social: self) }
    private var observers = Set<AnyCancellable>()

    init() {
        let session = BicinoUserSession()
        self.session = session
        let client = BicinoSocialClient(session: session, baseURL: URL(string: OfflineMapServiceConfig.defaultServerURLString)?.appendingPathComponent("v1/social"))
        self.client = client
        live = LiveRideService(client: client)
        savedRouteSharing = SocialSavedRouteSharing(client: client, currentGeneration: { session.generation })
        // The existing explicit app-private group; no shared group is introduced.
        let store: any SocialSecureStore = session.keychainGroup.map { SocialKeychainStore(accessGroup: $0) } ?? SocialMemoryStore()
        // Remembered sharing survives relaunch but not a reinstall, which keeps Keychain items.
        let installation: any SocialInstallationMarker = session.keychainGroup == nil
            ? SocialMemoryInstallation() : SocialInstallationFile()
        friendLive = FriendLiveService(client: client, store: store, installation: installation)
        #if DEBUG
        let environment = "development"
        #else
        let environment = "production"
        #endif
        notifications = SocialNotificationBinding(store: store, client: client, anonymous: client, environment: environment)
        deletion = SocialAccountDeletion(store: store, client: client, anonymous: client)
        deletion.onConfirmed = { [weak self] completed in
            await self?.finishDeletion(completed)
        }
        notifications.onStatusChange = { [weak self] in self?.notificationStatus = $0 }
        session.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        friendLive.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        friendLive.onRidersChanged = { [weak self] riders in
            Task { @MainActor [weak self] in await self?.loadPhotos(riders.map(\.profile)) }
        }
        live.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &observers)
        session.$generation.dropFirst().sink { [weak self] _ in self?.clear() }.store(in: &observers)
        let invitationStore = SocialRideInvitationStore(store: store)
        live.loadInvitation = { [weak self] ride in
            guard let owner = self?.profile?.id else { return nil }
            return invitationStore.read(owner: owner, ride: ride)
        }
        live.saveInvitation = { [weak self] ride, value in
            guard let owner = self?.profile?.id else { return }
            invitationStore.write(value, owner: owner, ride: ride)
        }
        live.onRidersChanged = { [weak self] riders in
            Task { @MainActor [weak self] in await self?.loadPhotos((self?.live.ride?.members ?? []) + riders.map(\.profile)) }
        }
        live.onCapabilitiesChanged = { [weak self] capabilities in
            self?.capabilityController.applyLiveSnapshot(capabilities)
        }
        session.$state.removeDuplicates().combineLatest(session.$generation).dropFirst().sink { [weak self] update in
            let (state, generation) = update
            Task { @MainActor [weak self] in
                guard let self, self.session.state == state, self.session.generation == generation else { return }
                await self.sessionChanged(state)
            }
        }.store(in: &observers)
        Task { [weak self] in
            // Finish work left by an offline sign-out or an interrupted deletion.
            await self?.notifications.releaseIfPending()
            await self?.recoverDeletion()
        }
    }

    private func sessionChanged(_ state: BicinoUserSession.State) async {
        switch state {
        case .signedOut:
            // Explicit, forced (revoked, disabled, deleted) and switching sign-outs
            // all end the bound account on this installation.
            await notifications.accountEnded()
            await recoverDeletion()
        case .signedIn:
            if deletion.pending != nil {
                let expected = session.generation
                await recoverDeletion()
                guard session.state == .signedIn, session.generation == expected else { return }
            }
            if let owner = session.currentUID {
                friendLive.setApplicationActive(UIApplication.shared.applicationState == .active)
                friendLive.start(owner: owner, restoringOnly: true)
            }
            async let directory: Void = prepareSettings()
            await registerForAlertsIfAuthorized()
            await bindNotifications()
            await directory
        default:
            break
        }
    }

    func clear() {
        directoryRefresh?.cancel()
        directoryRefresh = nil
        directoryRefreshedAt = nil
        photoRefreshRevision = 0
        photoStore.clear()
        capabilityController.reset()
        capabilities = SocialCapabilities()
        error = nil
        profile = nil; friends = []; requests = []; invitations = []; sentInvitations = []
        routes = []; activities = []; rides = []; blocked = []
        live.reset()
        friendLive.reset()
    }

    private func refreshCapabilities(generation expected: UUID) async throws -> SocialCapabilities? {
        guard expected == session.generation else { return nil }
        try Task.checkCancellation()
        let capabilities = try JSONDecoder().decode(SocialCapabilities.self, from: await client.request("capabilities"))
        guard expected == session.generation else { return nil }
        try Task.checkCancellation()
        return await capabilityController.applyHTTP(capabilities, generation: expected)
    }

    func prepareSettings() async {
        guard session.state == .signedIn else { return }
        let expected = session.generation
        _ = try? await refreshDirectory()
        guard expected == session.generation, !Task.isCancelled else { return }
        await loadHeaderPhotos()
    }

    private func refreshDirectory(reload: Bool = false) async throws -> SocialCapabilities {
        let expected = session.generation
        // A refresh after a mutation must read back from the server after that mutation.
        if reload, let directoryRefresh { _ = try? await directoryRefresh.value }
        guard expected == session.generation else { throw SocialFailure.accountChanged }
        try Task.checkCancellation()
        if let directoryRefresh { return try await directoryRefresh.value }
        if !reload, let directoryRefreshedAt, Date().timeIntervalSince(directoryRefreshedAt) < 60 {
            return capabilities
        }

        let task = Task {
            defer { if expected == session.generation { directoryRefresh = nil } }
            async let capabilities = refreshCapabilities(generation: expected)
            async let meData = client.request("me")
            async let friends = fetchFriends()

            guard try await capabilities != nil else { throw SocialFailure.accountChanged }
            guard expected == session.generation else { throw SocialFailure.accountChanged }
            try Task.checkCancellation()

            let me = try JSONDecoder().decode(SocialProfile.self, from: await meData)
            guard expected == session.generation else { throw SocialFailure.accountChanged }
            try Task.checkCancellation()
            // A background refresh must not replace a newer autosave response.
            if profile?.id != me.id || (profile?.version ?? 0) <= (me.version ?? 0) { profile = me }
            if self.capabilities.media, let avatar = profile?.avatarID {
                let epoch = photoStore.epoch
                // The rider photo can finish even if a friends page fails.
                Task { @MainActor [weak coordinator = self] in
                    await coordinator?.photoStore.loadPhoto(avatar, generation: expected, epoch: epoch)
                }
            }

            let newFriends = try await friends
            guard expected == session.generation else { throw SocialFailure.accountChanged }
            try Task.checkCancellation()
            self.friends = newFriends
            directoryRefreshedAt = Date()
            return self.capabilities
        }
        directoryRefresh = task
        return try await task.value
    }

    private var headerProfiles: [SocialProfile] {
        [profile].compactMap { $0 } + Array(friends.prefix(5))
    }

    private var headerAvatarIDs: Set<String> {
        Set(headerProfiles.compactMap(\.avatarID))
    }

    private func loadHeaderPhotos() async {
        await loadPhotos(headerProfiles)
    }

    func refresh(reloadDirectory: Bool = true) async throws {
        let expected = session.generation
        _ = try await refreshDirectory(reload: reloadDirectory)
        guard expected == session.generation else { return }
        async let portraits: Void = loadHeaderPhotos()
        let requests: [SocialFriendRequest] = try await pages("friend-requests")
        let invites: [SocialInvite] = capabilities.groups ? try await pages("ride-invites") : []
        let sent: [SocialInvite] = capabilities.groups ? try await pages("ride-invites", query: [URLQueryItem(name: "sent", value: "true")]) : []
        let rooms: [SocialGroupRide] = capabilities.groups ? try await pages("group-rides") : []
        let blocked = try JSONDecoder().decode(SocialPage<SocialProfile>.self, from: await client.request("blocks")).items
        let routes = try await content(kind: "routes")
        let activities = try await content(kind: "activities")
        guard expected == session.generation else { return }
        self.requests = requests
        invitations = invites; sentInvitations = sent; rides = rooms; self.blocked = blocked; self.routes = routes; self.activities = activities
        await portraits
        await bindNotifications()
    }

    private func fetchFriends() async throws -> [SocialProfile] {
        try await pages("friends")
    }

    private func pages<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> [T] {
        let expected = session.generation
        var output: [T] = []; var cursor: String?; var seen = Set<String>()
        repeat {
            guard expected == session.generation else { throw SocialFailure.accountChanged }
            try Task.checkCancellation()
            var next = query
            if let cursor { next.append(URLQueryItem(name: "after", value: cursor)) }
            let page = try JSONDecoder().decode(SocialPage<T>.self, from: await client.request(path, query: next))
            output += page.items; cursor = page.cursor
            if let cursor, !seen.insert(cursor).inserted { throw SocialFailure.invalidResponse }
            guard output.count <= 5000 else { throw SocialFailure.invalidResponse }
        } while cursor != nil
        return output
    }

    func content(kind: String, owner: String? = nil) async throws -> [SocialContent] {
        guard kind == "routes" ? capabilities.routes : capabilities.activities else { return [] }
        let query = owner.map { [URLQueryItem(name: "owner", value: $0)] } ?? []
        return try await pages(kind, query: query)
    }

    func photoTaskID(for profile: SocialProfile) -> SocialPhotoTaskID? {
        let hasCached = profile.avatarID.map { photos[$0] != nil } ?? false
        return SocialPhotoTaskID.make(
            for: profile,
            media: capabilities.media,
            hasCachedPhoto: hasCached,
            refreshRevision: photoRefreshRevision
        )
    }

    func retryMissingFriendPhotos() {
        photoRefreshRevision &+= 1
    }

    func loadPhotos(_ profiles: [SocialProfile]) async {
        await photoStore.loadPhotos(profiles)
    }

    private func invalidatePhoto(_ asset: String?) {
        photoStore.invalidate(asset)
    }

    func saveProfile(username: String, name: String, privacy: SocialPrivacy) async throws {
        try await editProfile { draft, settings in
            draft.username = username
            draft.name = name
            settings = privacy
        }
    }

    func saveProfileName(_ name: String) async throws {
        try await editProfile { draft, _ in draft.name = name }
    }

    func saveProfileUsername(_ username: String) async throws {
        try await editProfile { draft, _ in draft.username = SocialUsername.normalized(username) }
    }

    func savePrivacy(_ flag: SocialPrivacyFlag, value: Bool) async throws {
        try await editProfile { _, settings in settings[keyPath: flag.keyPath] = value }
    }

    func savePrivateAreas(_ zones: [SocialZone]) async throws {
        try await editProfile { _, settings in settings.zones = zones }
    }

    private func editProfile(
        _ change: @escaping @MainActor @Sendable (inout SocialProfileDraft, inout SocialPrivacy) -> Void
    ) async throws {
        let expected = session.generation
        try await profileEdits.perform(generation: expected, currentGeneration: { self.session.generation }) {
            guard let profile = self.profile else { throw SocialFailure.signedOut }
            var draft = SocialProfileDraft(profile: profile)
            var privacy = profile.privacy ?? SocialPrivacy()
            change(&draft, &privacy)
            guard draft.isValid else { throw SocialFailure.server("enter_a_valid_name_and_username") }
            let privacyJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(privacy))
            let data = try await self.client.request("me", method: "PATCH", body: JSONSerialization.data(withJSONObject: [
                "version": profile.version ?? 1, "username": draft.normalizedUsername,
                "displayName": draft.normalizedName, "privacy": privacyJSON
            ]))
            _ = try self.acceptProfileResponse(data, generation: expected)
        }
    }

    func setPhoto(_ data: Data) async throws {
        guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else {
            throw SocialFailure.invalidResponse
        }
        // Server repeats crop/validation and removes all metadata.
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 256, height: 256), format: format)
        let thumbnail = renderer.image { _ in
            let scale = max(256 / image.size.width, 256 / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(x: (256-size.width)/2, y: (256-size.height)/2, width: size.width, height: size.height))
        }
        guard let png = thumbnail.pngData() else { throw SocialFailure.invalidResponse }
        let expected = session.generation
        try await profileEdits.perform(generation: expected, currentGeneration: { self.session.generation }) {
            guard let profile = self.profile else { throw SocialFailure.signedOut }
            let data = try await self.client.request("me/avatar", method: "PUT", body: png, contentType: "image/png",
                query: [URLQueryItem(name: "version", value: String(profile.version ?? 1))])
            let updated = try self.acceptProfileResponse(data, generation: expected)
            if profile.avatarID != updated.avatarID { self.invalidatePhoto(profile.avatarID) }
            await self.loadPhotos([updated])
        }
    }

    func removePhoto() async throws {
        let expected = session.generation
        try await profileEdits.perform(generation: expected, currentGeneration: { self.session.generation }) {
            let previousAvatar = self.profile?.avatarID
            let data = try await self.client.request("me/avatar", method: "DELETE")
            let updated = try self.acceptProfileResponse(data, generation: expected)
            if previousAvatar != updated.avatarID { self.invalidatePhoto(previousAvatar) }
        }
    }

    private func acceptProfileResponse(_ data: Data, generation: UUID) throws -> SocialProfile {
        guard generation == session.generation else { throw SocialFailure.accountChanged }
        let profile = try JSONDecoder().decode(SocialProfile.self, from: data)
        guard self.profile?.id == profile.id else { throw SocialFailure.accountChanged }
        self.profile = profile
        return profile
    }

    func lookup(_ username: String) async throws -> SocialProfile {
        let username = SocialUsername.normalized(username)
        guard username.range(of: "^[a-z][a-z0-9_]{2,29}$", options: .regularExpression) != nil else {
            throw SocialFailure.server("enter_an_exact_username")
        }
        return try JSONDecoder().decode(SocialProfile.self, from: await client.request("profiles/by-username/\(username)"))
    }

    func mutate(_ path: String, method: String = "POST", body: [String: Any]? = nil) async throws {
        _ = try await client.json(path, method: method, body: body)
        try await refresh()
    }

    func removeFriend(_ id: String, block: Bool) async throws {
        let expected = session.generation
        _ = try await client.json("\(block ? "blocks" : "friends")/\(id)", method: block ? "PUT" : "DELETE")
        guard expected == session.generation else { throw SocialFailure.accountChanged }
        friendLive.forget(id)
        invalidatePhoto(friends.first { $0.id == id }?.avatarID)
        if block { await live.stopSharing(); live.reset() }
        try await refresh()
    }

    /// Publishing is limited to routes this rider owns. A sharing-rights confirmation
    /// cannot override another rider's ownership; the server enforces the same rule.
    func publication(for summary: PlannedRouteSummaryV1, in library: PhoneRouteLibrary) -> SocialRoutePublication {
        library.socialPublication(for: summary, currentProfileID: profile?.id)
    }

    func sharingUnavailableReason(for summary: PlannedRouteSummaryV1, in library: PhoneRouteLibrary) -> String? {
        guard session.state == .signedIn else { return String(localized: "Sign in from your profile to start a group ride or share this route.") }
        guard capabilities.routes, capabilities.groups else { return String(localized: "Group rides and route sharing are unavailable right now.") }
        guard let archive = try? library.offlineArchive(for: summary) else {
            return String(localized: "This saved route is unavailable. Open it again from Saved Routes.")
        }
        guard RouteProviderPolicyV1.allowsSocialSharing(archive.route.provider) else {
            return String(localized: "Group rides and sharing are available for your own GPX and saved Apple Maps routes.")
        }
        if archive.route.provider == RouteProviderPolicyV1.mapKitSavedOnPhone, !capabilities.savedMapKitRoutes {
            return String(localized: "Apple Maps route sharing is not available on this server yet.")
        }
        guard publication(for: summary, in: library).mayPublish else { return String(localized: "Only this route’s owner can share it or start a group ride with it.") }
        return nil
    }

    func shareSavedRoute(_ summary: PlannedRouteSummaryV1, from library: PhoneRouteLibrary,
                        visibility: String) async throws -> SocialContent {
        if let reason = sharingUnavailableReason(for: summary, in: library) { throw SocialFailure.server(reason) }
        guard let owner = profile?.id else { throw SocialFailure.signedOut }
        let archive = try library.offlineArchive(for: summary)
        guard RouteProviderPolicyV1.allowsSocialSharing(archive.route.provider) else {
            throw SocialFailure.server("this_route_provider_does_not_allow_social_sharing")
        }
        let encoded = try archive.encoded(purpose: .offlineNavigation)
        return try await savedRouteSharing.save(owner: owner, hash: archive.contentHash,
            archive: String(decoding: encoded, as: UTF8.self),
            hashPayload: String(decoding: try archive.socialHashPayload(), as: UTF8.self),
            title: library.displayName(for: summary), visibility: visibility, generation: session.generation)
    }

    func save(_ item: SocialContent, to library: PhoneRouteLibrary, duplicate: Bool = false) throws {
        _ = try library.importSocialArchive(verified(item.body), source: SocialRouteSource(
            kind: .content, socialID: item.id, owner: item.owner, revision: item.revision), duplicate: duplicate)
    }

    /// Saves (or opens) a Group Ride's route snapshot as the organizer's route.
    @discardableResult
    func saveRideRoute(_ ride: SocialGroupRide, to library: PhoneRouteLibrary) throws -> PlannedRouteSummaryV1 {
        try library.importSocialArchive(verified(ride.route), source: SocialRouteSource(
            kind: .ride, socialID: ride.id, owner: ride.owner, revision: nil), duplicate: false)
    }

    private func verified(_ body: SocialContentBody) throws -> Data {
        guard let raw = body.archive, let expected = body.sha256 else { throw SocialFailure.invalidResponse }
        let data = Data(raw.utf8)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected else {
            throw SocialFailure.invalidResponse
        }
        return data
    }

    func createRide(route: SocialContent, title: String, startsAt: Date? = nil) async throws {
        let generation = session.generation
        var body: [String: Any] = ["routeID": route.id, "title": title]
        if let startsAt { body["startsAt"] = startsAt.timeIntervalSince1970 }
        let value = try await client.json("group-rides", method: "POST", body: body)
        guard session.generation == generation else { throw SocialFailure.accountChanged }
        let ride = try JSONDecoder().decode(SocialGroupRide.self, from: JSONSerialization.data(withJSONObject: value))
        try await live.select(ride, shareOnJoin: true)
        await prepareInvitePreview(for: ride)
    }

    /// Older backends keep the original fragment link. A preview failure never
    /// turns an already-created group ride into a failed creation.
    private func prepareInvitePreview(for ride: SocialGroupRide) async {
        guard capabilities.invitePreviews else { return }
        let generation = session.generation
        do {
            let data = try await SocialInvitePreview.render(ride: ride)
            guard generation == session.generation, live.ride?.id == ride.id else { return }
            let response = try await client.request("group-rides/\(ride.id)/invite-preview", method: "PUT", body: data, contentType: "image/png")
            guard generation == session.generation, live.ride?.id == ride.id else { return }
            let value = try JSONSerialization.jsonObject(with: response) as? [String: String]
            guard let id = value?["previewID"] else { throw SocialFailure.invalidResponse }
            live.setPreview(id, for: ride.id)
        } catch {
            guard generation == session.generation, live.ride?.id == ride.id else { return }
            notice = String(localized: "Your group ride is ready. The invite uses a standard link because the route preview could not be created.")
        }
    }

    func acceptInvite(_ id: String) async throws {
        let value = try await client.json("ride-invites/\(id)/accept", method: "POST")
        try await live.select(try JSONDecoder().decode(SocialGroupRide.self, from: JSONSerialization.data(withJSONObject: value)), shareOnJoin: true)
        try await refresh()
    }

    func join(_ code: String) async throws {
        let value = try await client.json("group-rides/join", method: "POST", body: ["code": code])
        try await live.select(try JSONDecoder().decode(SocialGroupRide.self, from: JSONSerialization.data(withJSONObject: value)), shareOnJoin: true)
    }

    private func stopLiveSharing() async {
        // Both publishers stop locally before waiting for either revocation.
        async let friends: Void = friendLive.stopAll()
        await live.stopSharing()
        await friends
    }

    func signOut() async throws {
        await stopLiveSharing()
        live.reset()
        UIApplication.shared.unregisterForRemoteNotifications()
        pushToken = nil
        // Proof-based release needs no account token, so it completes later if offline.
        await notifications.accountEnded()
        try session.signOut()
        clear()
    }

    func deleteAccount() async throws {
        let session = session
        guard session.state == .signedIn, let accountUID = session.currentUID else {
            throw SocialFailure.signedOut
        }
        let generation = session.generation
        let deletionProfile: SocialProfile
        if let profile {
            deletionProfile = profile
        } else {
            // Only the authenticated profile is needed. A failed friends or
            // capabilities refresh must not block starting account deletion.
            let data = try await client.request("me")
            deletionProfile = try JSONDecoder().decode(SocialProfile.self, from: data)
        }
        guard session.generation == generation, session.currentUID == accountUID else {
            throw SocialFailure.accountChanged
        }
        try Task.checkCancellation()
        _ = try await deletion.delete(profileID: deletionProfile.id, accountUID: accountUID,
            reauthenticate: {
                guard session.generation == generation, session.currentUID == accountUID else {
                    throw SocialFailure.accountChanged
                }
                if session.usesApple { return try await session.signInWithApple(reauthenticate: true) }
                try await session.signInWithGoogle(reauthenticate: true)
                return nil
            },
            beforeSending: { await self.stopLiveSharing() })
    }

    /// Confirms an earlier accepted deletion after relaunch, foregrounding or
    /// session changes, using only its receipt. Never signs in to do so.
    func recoverDeletion() async {
        // A cached sign-in can still restore the deleted UID. Keep its receipt
        // until sessionChanged can retire that UID and sign out the right user.
        guard session.state != .restoring else { return }
        guard await deletion.recoverPending() != nil else { return }
        notice = String(localized: "Your Bicino account deletion was completed.")
    }

    private func retireDeletedAccount(_ accountUID: String) {
        if let onAccountDeleted {
            onAccountDeleted(accountUID)
        } else {
            pendingRetiredAccountUIDs.append(accountUID)
        }
    }

    private func finishDeletion(_ completed: SocialPendingDeletion) async {
        // Retire only the proven-deleted UID's local sync state and bindings
        // before any await and even if the rider signed out or switched accounts.
        if let accountUID = completed.accountUID, !accountUID.isEmpty {
            retireDeletedAccount(accountUID)
        }
        // The server removed the deleted account's push bindings when deletion began.
        await notifications.forget(owner: completed.profileID)
        // Never sign out an account the rider switched to after the deletion.
        guard SocialAccountDeletion.shouldSignOut(completed, currentUID: session.currentUID) else { return }
        live.reset()
        UIApplication.shared.unregisterForRemoteNotifications()
        pushToken = nil
        try? session.signOut()
        clear()
    }

    func handleLink(_ url: URL) -> Bool {
        guard let target = SocialLinkTarget(url: url) else { return false }
        pendingLink = target.canonicalURL
        return true
    }
}
