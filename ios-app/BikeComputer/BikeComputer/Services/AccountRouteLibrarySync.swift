import Combine
import CryptoKit
import Foundation

/// One row of the signed-in account's private route library (`GET /library/routes`).
/// bicino.com shows the same rows at /account/routes.
struct AccountLibraryRouteV1: Decodable, Equatable, Sendable {
    let id: String
    let routeID: String
    let title: String
    let revision: Int
    let contentHash: String?
    let routeRevision: Int?
    let providerID: String?
}

/// A saved route on this phone as the account sync sees it.
struct AccountLocalRouteV1: Equatable, Sendable {
    /// Uppercase route UUID, the sync key on both sides.
    let routeID: String
    /// The name the rider sees, or nil when the phone has no name for it (an
    /// expired Strava lease without a rename); the account's title then stands.
    let title: String?
    /// Nil while the archive is not on this phone, such as a Strava route whose
    /// seven-day lease ended and that waits for a reload from Strava.
    let contentHash: String?
    let revision: Int
    let providerID: String
}

/// What both sides last agreed on, kept per account.
struct AccountRouteSyncStateV1: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var contentHash: String?
        var title: String
    }

    /// Route ID to the content and title last seen on both sides.
    var synced: [String: Entry] = [:]
    /// Rider deletions for this account, projected from the durable bindings.
    var pendingDeletes: Set<String> = []
    /// Route ID to the content hash the server refused permanently (for
    /// example over its point limit); retried only when the content changes.
    var refused: [String: String] = [:]
}

enum AccountRouteSyncActionV1: Equatable, Sendable {
    case upload(routeID: String, remoteTitle: String? = nil)
    case renameRemote(routeID: String, title: String)
    case deleteRemote(routeID: String)
    case download(routeID: String, contentID: String, title: String)
    case renameLocal(routeID: String, title: String)
    case deleteLocal(routeID: String)
    case adopt(routeID: String, contentHash: String?, title: String)
    case forget(routeID: String)
}

/// Decides one sync round. Pure, so every rule is testable without a phone or server.
///
/// - The phone uploads its GPX, Strava and saved Bicino routes, newer revisions
///   and renames.
/// - Remote-only GPX and Bicino routes are downloaded. The phone imports
///   Strava routes from Strava itself.
/// - A route deleted on one side is deleted on the other. A Strava route whose
///   phone lease expired still counts as present, so expiry never deletes it
///   from the account.
/// - A rename wins on the side that changed since the last agreement; with no
///   shared baseline the account's title wins.
enum AccountRouteSyncPlannerV1 {
    static let gpxProviderID = "user.imported-gpx"
    static let stravaProviderID = "strava.route"
    static let valhallaProviderID = "bicino.valhalla"
    static let legacyProviderIDs: Set<String> = [gpxProviderID, stravaProviderID]
    static let syncedProviderIDs = legacyProviderIDs.union([valhallaProviderID])
    private static let downloadableProviderIDs: Set<String> = [gpxProviderID, valhallaProviderID]
    /// The account library's limits (`LibraryRouteUpload`, `validate_archive`).
    static let maximumTitleScalars = 160
    static let maximumPoints = 20_000
    static let maximumArchiveCharacters = 1_900_000

    /// The title as the account stores it: at most 160 Unicode scalars, cut at
    /// a character boundary so both sides compare the same text.
    static func accountTitle(_ title: String) -> String {
        guard title.unicodeScalars.count > maximumTitleScalars else { return title }
        var result = ""
        for character in title {
            guard result.unicodeScalars.count + character.unicodeScalars.count <= maximumTitleScalars else { break }
            result.append(character)
        }
        return result
    }

    /// Whether the account library can hold this upload at all.
    static func fitsAccountLibrary(_ upload: AccountRouteUploadV1) -> Bool {
        upload.pointCount <= maximumPoints && upload.archive.count <= maximumArchiveCharacters &&
            upload.hashPayload.count <= maximumArchiveCharacters && !upload.title.isEmpty
    }

    static func preferredTitle(local: String, remote: String, lastAgreed: String?) -> String {
        lastAgreed == remote ? local : remote
    }

    static func plan(
        local: [AccountLocalRouteV1],
        remote: [AccountLibraryRouteV1],
        state: AccountRouteSyncStateV1,
        supportedProviders: Set<String> = legacyProviderIDs
    ) -> [AccountRouteSyncActionV1] {
        let enabledProviders = syncedProviderIDs.intersection(supportedProviders)
        var localByID: [String: AccountLocalRouteV1] = [:]
        for route in local where enabledProviders.contains(route.providerID) {
            localByID[route.routeID.uppercased()] = localByID[route.routeID.uppercased()] ?? route
        }
        var remoteByID: [String: AccountLibraryRouteV1] = [:]
        for route in remote {
            remoteByID[route.routeID.uppercased()] = remoteByID[route.routeID.uppercased()] ?? route
        }
        var actions: [AccountRouteSyncActionV1] = []

        for routeID in state.pendingDeletes.sorted() where localByID[routeID] == nil {
            actions.append(remoteByID[routeID] == nil ? .forget(routeID: routeID) : .deleteRemote(routeID: routeID))
        }

        for routeID in localByID.keys.sorted() where !state.pendingDeletes.contains(routeID) {
            let route = localByID[routeID]!
            let baseline = state.synced[routeID]
            guard let server = remoteByID[routeID] else {
                if baseline != nil {
                    actions.append(.deleteLocal(routeID: routeID))
                } else if let hash = route.contentHash, state.refused[routeID] != hash {
                    actions.append(.upload(routeID: routeID))
                }
                continue
            }
            if let hash = route.contentHash, hash != server.contentHash,
               route.revision > (server.routeRevision ?? 0), state.refused[routeID] != hash {
                actions.append(.upload(routeID: routeID, remoteTitle: server.title))
                continue
            }
            if let title = route.title, title != server.title {
                if preferredTitle(local: title, remote: server.title, lastAgreed: baseline?.title) == title {
                    actions.append(.renameRemote(routeID: routeID, title: title))
                } else {
                    actions.append(.renameLocal(routeID: routeID, title: server.title))
                }
            } else if baseline != AccountRouteSyncStateV1.Entry(contentHash: server.contentHash, title: server.title) {
                actions.append(.adopt(routeID: routeID, contentHash: server.contentHash, title: server.title))
            }
        }

        for routeID in remoteByID.keys.sorted()
        where localByID[routeID] == nil && !state.pendingDeletes.contains(routeID) {
            let server = remoteByID[routeID]!
            guard let provider = server.providerID, enabledProviders.contains(provider),
                  downloadableProviderIDs.contains(provider) else { continue }
            actions.append(.download(routeID: routeID, contentID: server.id, title: server.title))
        }
        return actions
    }
}

/// The phone's route library as the account sync needs it.
@MainActor
protocol AccountRouteLibraryStoreV1: AnyObject {
    func accountSyncRoutes() -> [AccountLocalRouteV1]
    /// The exact stored archive, its hash payload, the display name and any
    /// ascent the phone already knows.
    func accountSyncUpload(routeID: String) throws -> AccountRouteUploadV1
    /// Saves a verified archive from the account and applies its account title.
    func accountSyncImport(_ archive: Data, title: String) throws
    func accountSyncRename(routeID: String, title: String)
    func accountSyncDelete(routeID: String) throws
}

struct AccountRouteUploadV1: Equatable, Sendable {
    let archive: String
    let hashPayload: String
    let title: String
    let contentHash: String
    let pointCount: Int
    let elevationGainMeters: Double?
}

/// Runs sync rounds for the signed-in account, one at a time.
@MainActor
final class AccountRouteLibrarySync: ObservableObject {
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var lastError: String?
    @Published private(set) var isSyncing = false

    private let client: any SocialRideNetworking
    private weak var store: (any AccountRouteLibraryStoreV1)?
    private let defaults: UserDefaults
    private let currentGeneration: () -> UUID
    private let currentOwner: () -> String?
    private var requestedOwner: String?
    private var rerunRequested = false
    private var applyingSyncDeletion = false
    private var ownerEpochs: [String: UInt64] = [:]
    private var retiredGenerationByOwner: [String: UUID] = [:]
    var onBindingsChanged: (@MainActor () -> Void)?
    static let stateKey = "accountRouteLibrarySync.v1"
    static let deletionLogKey = "accountRouteLibrarySync.deletions.v1"
    private static let deletedAccountCodes: Set<String> = ["account_deleting", "account_deleted"]
    // A local ID has one sync authority. A listing can never claim an existing file.
    private struct Binding: Codable {
        let owner: String
        var contentID: String?
        var hash: String?
        var uploading: String?
        var deleting = false
    }
    private static let bindingsKey = "accountRouteLibrarySync.bindings.v2"
    private var bindings = [String: Binding]()
    private var readable = true

    init(client: any SocialRideNetworking, store: any AccountRouteLibraryStoreV1,
         defaults: UserDefaults = .standard, currentGeneration: @escaping () -> UUID,
         currentOwner: @escaping () -> String?) {
        self.client = client
        self.store = store
        self.defaults = defaults
        self.currentGeneration = currentGeneration
        self.currentOwner = currentOwner
        loadBindings(store)
    }

    // MARK: State, kept per account

    private func allStates() -> [String: AccountRouteSyncStateV1] {
        guard let data = defaults.data(forKey: Self.stateKey),
              let value = try? JSONDecoder().decode([String: AccountRouteSyncStateV1].self, from: data) else { return [:] }
        return value
    }

    func state(owner: String) -> AccountRouteSyncStateV1 { allStates()[owner] ?? AccountRouteSyncStateV1() }

    private func save(_ state: AccountRouteSyncStateV1, owner: String) {
        var states = allStates()
        states[owner] = state
        if let data = try? JSONEncoder().encode(states) { defaults.set(data, forKey: Self.stateKey) }
    }

    private func removeState(owner: String) {
        var states = allStates()
        guard states.removeValue(forKey: owner) != nil else { return }
        if let data = try? JSONEncoder().encode(states) { defaults.set(data, forKey: Self.stateKey) }
    }

    /// Retires only the deleted account's sync state and local route bindings,
    /// leaving local route files unbound and fencing any in-flight sync.
    func retireDeletedAccount(owner: String) {
        guard !owner.isEmpty else { return }
        ownerEpochs[owner, default: 0] &+= 1
        if currentOwner() == owner {
            retiredGenerationByOwner[owner] = currentGeneration()
        }
        if requestedOwner == owner {
            requestedOwner = nil
            rerunRequested = false
        }
        removeState(owner: owner)
        guard readable else { return }
        let priorCount = bindings.count
        bindings = bindings.filter { $0.value.owner != owner }
        let changed = bindings.count != priorCount
        if changed {
            saveBindings()
        }
        if changed || currentOwner() == owner {
            onBindingsChanged?()
        }
    }

    private func loadBindings(_ store: any AccountRouteLibraryStoreV1) {
        do {
            if let data = defaults.data(forKey: Self.bindingsKey) {
                bindings = try JSONDecoder().decode([String: Binding].self, from: data)
                if bindings.values.contains(where: { $0.owner.isEmpty && $0.deleting }) {
                    let occupied = Set(store.accountSyncRoutes().map { $0.routeID.uppercased() })
                    var repaired = false
                    for id in Array(bindings.keys)
                    where bindings[id]?.owner.isEmpty == true && bindings[id]?.deleting == true &&
                          occupied.contains(id.uppercased()) {
                        bindings[id] = nil
                        repaired = true
                    }
                    if repaired { saveBindings() }
                }
                return
            }
            // Upgrade only unambiguous agreements. An old, global delete must
            // never fan out to every account which happens to have that ID.
            let states = allStates()
            let old = try defaults.data(forKey: Self.deletionLogKey).map {
                try JSONDecoder().decode([String: Date].self, from: $0)
            } ?? [:]
            let deleted = Set(old.keys.map { $0.uppercased() })
                .union(states.values.flatMap { $0.pendingDeletes.map { $0.uppercased() } })
            let local = store.accountSyncRoutes()
            let localByID = Dictionary(local.map { ($0.routeID.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
            let ownerCountByID = states.values.reduce(into: [String: Int]()) { counts, state in
                for id in Set(state.synced.keys.map { $0.uppercased() }) {
                    counts[id, default: 0] += 1
                }
            }
            for (owner, state) in states where !owner.isEmpty {
                for (rawID, entry) in state.synced {
                    let id = rawID.uppercased()
                    guard ownerCountByID[id] == 1, let hash = entry.contentHash else { continue }
                    if let route = localByID[id] {
                        guard route.contentHash == hash, !deleted.contains(id) else { continue }
                        bindings[id] = Binding(owner: owner, hash: hash)
                    } else if deleted.contains(id) {
                        bindings[id] = Binding(owner: owner, hash: hash, deleting: true)
                    }
                }
            }
            // Unknown legacy deletions suppress automatic restoration of absent
            // routes without authorizing deletion of any account's copy or
            // locking a route that still exists locally.
            for id in deleted where bindings[id] == nil && localByID[id] == nil {
                bindings[id] = Binding(owner: "", deleting: true)
            }
            saveBindings()
        } catch { readable = false }
    }

    private func saveBindings() {
        guard readable, let data = try? JSONEncoder().encode(bindings) else {
            readable = false
            return
        }
        defaults.set(data, forKey: Self.bindingsKey)
    }

    private func activeOwner() -> String? {
        guard let owner = currentOwner(), !owner.isEmpty,
              retiredGenerationByOwner[owner] != currentGeneration() else { return nil }
        return owner
    }

    // A rename or Strava refresh made by B must never be sent when A returns.
    func canEdit(_ id: UUID) -> Bool {
        guard readable else { return false }
        guard let binding = bindings[id.uuidString] else { return true }
        if binding.owner.isEmpty && binding.deleting { return true }
        return binding.owner == activeOwner()
    }

    func canAttach(_ id: UUID) -> Bool {
        readable && activeOwner() != nil && bindings[id.uuidString] == nil
    }

    // Called at the save boundary, never as a result of observing an account change.
    func recordNewRoute(_ id: UUID, hash: String) {
        let key = id.uuidString
        guard readable else { return }
        if let binding = bindings[key] {
            if binding.owner.isEmpty && binding.deleting {
                bindings[key] = nil
                saveBindings()
            } else {
                guard binding.owner == activeOwner() else { return }
                guard binding.deleting else { return }
            }
        }
        guard let owner = activeOwner() else { return }
        bindings[key] = Binding(owner: owner, hash: hash)
        saveBindings()
        var state = state(owner: owner)
        state.synced[key] = nil
        state.refused[key] = nil
        save(state, owner: owner)
        if isSyncing { rerunRequested = true }
    }

    func recordLocalDeletion(routeID: UUID) {
        guard !applyingSyncDeletion, readable else { return }
        let id = routeID.uuidString
        guard let binding = bindings[id], !binding.owner.isEmpty,
              currentOwner() == nil || binding.owner == activeOwner() else { return }
        bindings[id]?.deleting = true
        saveBindings()
        if isSyncing { rerunRequested = true }
    }

    private func owns(_ id: String, _ owner: String) -> Bool {
        readable && bindings[id]?.owner == owner && bindings[id]?.deleting == false
    }

    // MARK: Rounds

    /// One round for `owner`. Requests during a round coalesce into one more
    /// round for the latest requested account.
    func sync(owner: String) async {
        guard activeOwner() == owner else { return }
        requestedOwner = owner
        guard !isSyncing else { rerunRequested = true; return }
        isSyncing = true
        defer { isSyncing = false }
        repeat {
            rerunRequested = false
            if let owner = requestedOwner { await round(owner: owner) }
        } while rerunRequested
    }

    /// The round's account is still the signed-in, non-retired one.
    private func bound(_ owner: String, _ generation: UUID, _ epoch: UInt64) -> Bool {
        !owner.isEmpty &&
        epoch == ownerEpochs[owner, default: 0] &&
        generation == currentGeneration() &&
        activeOwner() == owner
    }

    private func round(owner: String) async {
        guard let store else { return }
        let generation = currentGeneration()
        let epoch = ownerEpochs[owner, default: 0]
        guard bound(owner, generation, epoch) else { return }
        var state = state(owner: owner)
        do {
            let page = try JSONDecoder().decode(LibraryPage.self, from: await client.request(
                "library/routes", method: "GET", body: nil, contentType: "application/json", query: []))
            guard bound(owner, generation, epoch) else { return }
            guard readable else { throw SocialFailure.invalidResponse }
            let local = store.accountSyncRoutes()
            // A GPX left by another account must also block an incoming
            // download with the same ID, including an automatic rename.
            let occupied = Set(local.map { $0.routeID.uppercased() })
            let remote = page.items.filter { row in
                let id = row.routeID.uppercased()
                if let binding = bindings[id] { return binding.owner == owner }
                return !occupied.contains(id)
            }
            // Remember the server row on a migrated agreement or after a
            // lost upload reply. A later recreated row can have the same hash.
            var learnedIdentity = false
            for row in remote {
                let id = row.routeID.uppercased()
                guard let binding = bindings[id], binding.contentID == nil,
                      !binding.deleting, let hash = row.contentHash,
                      hash == binding.hash || hash == binding.uploading else { continue }
                bindings[id]?.contentID = row.id
                learnedIdentity = true
            }
            if learnedIdentity { saveBindings() }
            state.pendingDeletes = Set(bindings.compactMap { id, value in
                value.owner == owner && value.deleting ? id : nil
            })
            let actions = AccountRouteSyncPlannerV1.plan(
                local: local.filter { owns($0.routeID.uppercased(), owner) }, remote: remote, state: state,
                supportedProviders: page.supportedProviders ?? AccountRouteSyncPlannerV1.legacyProviderIDs
            )
            var stopUploads = false
            var failure: String?
            for action in actions {
                guard bound(owner, generation, epoch) else { return }
                do {
                    try await apply(action, remote: remote, to: &state, store: store, stopUploads: &stopUploads,
                                    owner: owner, generation: generation, epoch: epoch)
                } catch SocialFailure.server(let code) where Self.deletedAccountCodes.contains(code) {
                    if bound(owner, generation, epoch) {
                        retireDeletedAccount(owner: owner)
                    }
                    return
                } catch let error as SocialFailure where error == .accountChanged || error.endsAccountSession {
                    return
                } catch SocialFailure.server(let code) where Self.permanentRefusals.contains(code) {
                    if case .upload(let routeID, _) = action, let hash = (try? store.accountSyncUpload(routeID: routeID))?.contentHash {
                        state.refused[routeID] = hash
                    }
                } catch SocialFailure.server(let code) where ["content_quota", "rate_limited"].contains(code) {
                    stopUploads = true
                    failure = code
                } catch {
                    // One route (an unreadable archive, a lapsed lease, a dropped
                    // request) must not hold up the others; it is retried next round.
                    failure = (error as? SocialFailure).map { "\($0)" } ?? error.localizedDescription
                }
                guard bound(owner, generation, epoch) else { return }
                save(state, owner: owner)
            }
            guard bound(owner, generation, epoch) else { return }
            // Deletions live in the bindings, not in round state.
            state.pendingDeletes = []
            save(state, owner: owner)
            lastSyncedAt = Date()
            lastError = failure
        } catch SocialFailure.server(let code) where Self.deletedAccountCodes.contains(code) {
            if bound(owner, generation, epoch) {
                retireDeletedAccount(owner: owner)
            }
        } catch {
            guard bound(owner, generation, epoch) else { return }
            lastError = (error as? SocialFailure).map { "\($0)" } ?? error.localizedDescription
        }
    }

    static let permanentRefusals: Set<String> = ["route_not_redistributable", "route_id_mismatch", "stale_route_revision"]

    private func apply(_ action: AccountRouteSyncActionV1, remote: [AccountLibraryRouteV1], to state: inout AccountRouteSyncStateV1,
                       store: any AccountRouteLibraryStoreV1, stopUploads: inout Bool,
                       owner: String, generation: UUID, epoch: UInt64) async throws {
        switch action {
        case .upload(let routeID, let remoteTitle):
            guard !stopUploads, owns(routeID, owner) else { return }
            let upload = try store.accountSyncUpload(routeID: routeID)
            guard AccountRouteSyncPlannerV1.fitsAccountLibrary(upload) else {
                // Over the library's point or size limits: never sent, kept on the phone.
                state.refused[routeID] = upload.contentHash
                return
            }
            let title = remoteTitle.map {
                AccountRouteSyncPlannerV1.preferredTitle(local: upload.title, remote: $0,
                                                         lastAgreed: state.synced[routeID]?.title)
            } ?? upload.title
            var body: [String: Any] = ["title": title, "archive": upload.archive, "hashPayload": upload.hashPayload]
            if let ascent = upload.elevationGainMeters, ascent.isFinite, ascent >= 0 { body["elevationGainMeters"] = ascent }
            bindings[routeID]?.uploading = upload.contentHash
            saveBindings()
            let row = try await libraryRequest("library/routes/\(routeID)", method: "PUT", body: body)
            guard bound(owner, generation, epoch) else { throw SocialFailure.accountChanged }
            guard bindings[routeID]?.owner == owner else { return }
            bindings[routeID]?.contentID = row.id
            bindings[routeID]?.hash = row.contentHash
            bindings[routeID]?.uploading = nil
            saveBindings()
            // Keep a rider rename or deletion made while the upload was in flight.
            if row.title != upload.title, owns(routeID, owner),
               store.accountSyncRoutes().first(where: { $0.routeID.uppercased() == routeID })?.title == upload.title {
                store.accountSyncRename(routeID: routeID, title: row.title)
            }
            state.synced[routeID] = .init(contentHash: row.contentHash, title: row.title)
            state.refused[routeID] = nil
        case .renameRemote(let routeID, let title):
            guard owns(routeID, owner) else { return }
            let row = try await libraryRequest("library/routes/\(routeID)", method: "PATCH", body: ["title": title])
            guard bound(owner, generation, epoch) else { throw SocialFailure.accountChanged }
            guard bindings[routeID]?.owner == owner else { return }
            state.synced[routeID] = .init(contentHash: row.contentHash, title: row.title)
        case .deleteRemote(let routeID):
            guard let binding = bindings[routeID], binding.deleting, binding.owner == owner,
                  let row = remote.first(where: { $0.routeID.uppercased() == routeID }),
                  let hash = row.contentHash,
                  (hash == binding.hash || hash == binding.uploading),
                  binding.contentID == nil || binding.contentID == row.id else {
                throw SocialFailure.server("library_route_changed")
            }
            // The server compares inside the mutation lock. Older servers may
            // reject this path. Keep the intent until an authoritative listing
            // confirms absence instead of interpreting an ambiguous 404.
            _ = try await client.request("library/routes/\(routeID)/versions/\(row.id)/\(row.revision)",
                                         method: "DELETE", body: nil, contentType: "application/json", query: [])
            guard bound(owner, generation, epoch) else { throw SocialFailure.accountChanged }
            guard bindings[routeID]?.owner == owner, bindings[routeID]?.deleting == true else { return }
            bindings[routeID] = nil
            saveBindings()
            state.synced[routeID] = nil
        case .download(let routeID, let contentID, let title):
            guard bindings[routeID] == nil || owns(routeID, owner) else { return }
            let expectedRow = remote.first { $0.id == contentID }
            let item = try JSONDecoder().decode(SocialContent.self, from: await client.request(
                "routes/\(contentID)", method: "GET", body: nil, contentType: "application/json", query: []))
            guard bound(owner, generation, epoch) else { throw SocialFailure.accountChanged }
            guard bindings[routeID] == nil || owns(routeID, owner),
                  !store.accountSyncRoutes().contains(where: { $0.routeID.uppercased() == routeID }) else { return }
            guard let raw = item.body.archive, let expected = item.body.sha256,
                  SHA256.hash(data: Data(raw.utf8)).map({ String(format: "%02x", $0) }).joined() == expected else {
                throw SocialFailure.invalidResponse
            }
            guard item.id == contentID,
                  let object = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                  let hash = object["contentHash"] as? String, hash == expectedRow?.contentHash,
                  let route = object["route"] as? [String: Any],
                  (route["id"] as? String)?.uppercased() == routeID else { throw SocialFailure.invalidResponse }
            let previous = bindings[routeID]
            bindings[routeID] = Binding(owner: owner, contentID: contentID, hash: hash)
            saveBindings()
            do { try store.accountSyncImport(Data(raw.utf8), title: title) }
            catch {
                bindings[routeID] = previous
                saveBindings()
                throw error
            }
            state.synced[routeID] = .init(contentHash: hash, title: title)
        case .renameLocal(let routeID, let title):
            guard owns(routeID, owner) else { return }
            store.accountSyncRename(routeID: routeID, title: title)
            state.synced[routeID] = .init(contentHash: state.synced[routeID]?.contentHash, title: title)
        case .deleteLocal(let routeID):
            guard owns(routeID, owner) else { return }
            applyingSyncDeletion = true
            defer { applyingSyncDeletion = false }
            try store.accountSyncDelete(routeID: routeID)
            bindings[routeID] = nil
            saveBindings()
            state.synced[routeID] = nil
        case .adopt(let routeID, let contentHash, let title):
            guard owns(routeID, owner) else { return }
            state.synced[routeID] = .init(contentHash: contentHash, title: title)
        case .forget(let routeID):
            guard bindings[routeID]?.owner == owner, bindings[routeID]?.deleting == true else { return }
            bindings[routeID] = nil
            saveBindings()
            state.synced[routeID] = nil
        }
    }

    private func libraryRequest(_ path: String, method: String, body: [String: Any]) async throws -> AccountLibraryRouteV1 {
        let encoded = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return try JSONDecoder().decode(AccountLibraryRouteV1.self, from: await client.request(
            path, method: method, body: encoded, contentType: "application/json", query: []))
    }

    private struct LibraryPage: Decodable {
        let items: [AccountLibraryRouteV1]
        let supportedProviders: Set<String>?
    }
}
