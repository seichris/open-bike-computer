import CryptoKit
import Foundation

private let gpx = AccountRouteSyncPlannerV1.gpxProviderID
private let strava = AccountRouteSyncPlannerV1.stravaProviderID
private let valhalla = AccountRouteSyncPlannerV1.valhallaProviderID

private func local(_ id: String, _ title: String?, hash: String?, revision: Int = 1, provider: String = gpx) -> AccountLocalRouteV1 {
    AccountLocalRouteV1(routeID: id, title: title, contentHash: hash, revision: revision, providerID: provider)
}

private func remote(_ id: String, _ title: String, hash: String?, revision: Int = 1, provider: String = gpx,
                    content: String? = nil) -> AccountLibraryRouteV1 {
    AccountLibraryRouteV1(id: content ?? "content-\(id)", routeID: id, title: title, revision: 1,
                          contentHash: hash, routeRevision: revision, providerID: provider)
}

/// An in-memory account library speaking the `/library/routes` contract.
@MainActor
private final class LibraryServer: SocialRideNetworking {
    struct Row { var title: String; var archive: String; var hash: String; var routeRevision: Int; var provider: String; var revision: Int }
    var rows: [String: Row] = [:]
    var generation = UUID()
    var owner: String? = "me"
    var changeAccountOnNextPut = false
    var refuseUploads: String?
    var listFailure: Error?
    var onPut: (() -> Void)?
    var onPatch: (() -> Void)?
    var onDelete: (() -> Void)?
    var onList: (() -> Void)?
    var onDownload: (() -> Void)?
    var supportedProviders: [String]?
    var calls: [String] = []

    func item(_ routeID: String) -> [String: Any] {
        let row = rows[routeID]!
        return ["id": "content-\(routeID)", "routeID": routeID, "title": row.title, "revision": row.revision,
                "contentHash": row.hash, "routeRevision": row.routeRevision, "providerID": row.provider]
    }

    func request(_ path: String, method: String, body: Data?, contentType: String, query: [URLQueryItem]) async throws -> Data {
        calls.append("\(method) \(path)")
        let payload = try body.map { try JSONSerialization.jsonObject(with: $0) as! [String: Any] }
        if path == "library/routes", method == "GET" {
            onList?()
            if let listFailure { throw listFailure }
            var response: [String: Any] = ["items": rows.keys.sorted().map(item)]
            if let supportedProviders { response["supportedProviders"] = supportedProviders }
            return try JSONSerialization.data(withJSONObject: response)
        }
        if path.hasPrefix("routes/content-") {
            let routeID = String(path.dropFirst("routes/content-".count))
            guard let row = rows[routeID] else { throw SocialFailure.server("not_found") }
            onDownload?()
            let sha = SHA256.hash(data: Data(row.archive.utf8)).map { String(format: "%02x", $0) }.joined()
            return try JSONSerialization.data(withJSONObject: ["id": "content-\(routeID)", "owner": "me", "kind": "route",
                "title": row.title, "visibility": "private", "revision": row.revision,
                "body": ["archive": row.archive, "sha256": sha]])
        }
        let parts = path.split(separator: "/")
        let routeID = String(parts[2])
        switch method {
        case "PUT":
            if changeAccountOnNextPut { generation = UUID(); throw SocialFailure.accountChanged }
            onPut?()
            if let refuseUploads { throw SocialFailure.server(refuseUploads) }
            let archive = payload!["archive"] as! String
            let decoded = try JSONSerialization.jsonObject(with: Data(archive.utf8)) as! [String: Any]
            let route = decoded["route"] as! [String: Any]
            let revision = (rows[routeID]?.revision ?? 0) + 1
            rows[routeID] = Row(title: payload!["title"] as! String, archive: archive, hash: decoded["contentHash"] as! String,
                                routeRevision: route["revision"] as! Int, provider: route["provider"] as! String, revision: revision)
        case "PATCH":
            onPatch?()
            guard rows[routeID] != nil else { throw SocialFailure.server("not_found") }
            rows[routeID]!.title = payload!["title"] as! String
            rows[routeID]!.revision += 1
        case "DELETE":
            onDelete?()
            guard parts.count == 6, parts[4] == "content-\(routeID)",
                  Int(parts[5]) == rows[routeID]?.revision else { throw SocialFailure.server("library_route_changed") }
            guard rows.removeValue(forKey: routeID) != nil else { throw SocialFailure.server("not_found") }
            return try JSONSerialization.data(withJSONObject: ["deleted": true])
        default:
            throw SocialFailure.invalidResponse
        }
        return try JSONSerialization.data(withJSONObject: item(routeID))
    }

    func socket(rideID: String) async throws -> any SocialSocket { throw SocialFailure.unavailable }
}

/// The phone's saved routes, reduced to what the sync touches.
@MainActor
private final class PhoneLibrary: AccountRouteLibraryStoreV1 {
    struct Route { var title: String; var hash: String?; var revision: Int; var provider: String; var points = 100 }
    var onSave: ((UUID, String) -> Void)?
    var routes: [String: Route] = [:] {
        didSet {
            for (id, route) in routes where oldValue[id] == nil {
                if let hash = route.hash { onSave?(UUID(uuidString: id)!, hash) }
            }
        }
    }
    var unreadable: Set<String> = []
    var onDelete: ((String) -> Void)?

    static func archive(_ routeID: String, hash: String, revision: Int, provider: String) -> String {
        "{\"contentHash\":\"\(hash)\",\"route\":{\"id\":\"\(routeID)\",\"revision\":\(revision),\"provider\":\"\(provider)\"}}"
    }

    func accountSyncRoutes() -> [AccountLocalRouteV1] {
        routes.map { AccountLocalRouteV1(routeID: $0.key, title: $0.value.title, contentHash: $0.value.hash,
                                         revision: $0.value.revision, providerID: $0.value.provider) }
    }

    func accountSyncUpload(routeID: String) throws -> AccountRouteUploadV1 {
        guard let route = routes[routeID], let hash = route.hash, !unreadable.contains(routeID) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return AccountRouteUploadV1(archive: Self.archive(routeID, hash: hash, revision: route.revision, provider: route.provider),
                                    hashPayload: "payload", title: route.title, contentHash: hash,
                                    pointCount: route.points, elevationGainMeters: 812)
    }

    func accountSyncImport(_ archive: Data, title: String) throws {
        let value = try JSONSerialization.jsonObject(with: archive) as! [String: Any]
        let route = value["route"] as! [String: Any]
        routes[route["id"] as! String] = Route(title: title, hash: value["contentHash"] as? String,
                                               revision: route["revision"] as! Int, provider: route["provider"] as! String)
    }

    func accountSyncRename(routeID: String, title: String) { routes[routeID]?.title = title }

    func accountSyncDelete(routeID: String) throws {
        routes[routeID] = nil
        onDelete?(routeID)
    }

    /// The rider deletes on the phone: the library calls its deletion hook.
    func riderDeletes(_ routeID: String) {
        routes[routeID] = nil
        onDelete?(routeID)
    }
}

@MainActor
enum AccountRouteLibrarySyncTests {
    static func run() async throws {
        planner()
        try await accountIsolation()
        try await migrationPreservesPresentRoutes()
        try await accountDeletionRetirementAndFencing()
        try await roundTrip()
        try await savedBicinoRoutes()
        print("Account route library sync tests passed")
    }

    static func planner() {
        let empty = AccountRouteSyncStateV1()
        let fresh = AccountRouteSyncPlannerV1.plan(
            local: [local("A", "Alpe", hash: "a1"), local("S", "Strava loop", hash: "s1", provider: strava),
                    local("M", "Apple", hash: "m1", provider: "apple.mapkit")],
            remote: [remote("W", "Website route", hash: "w1"), remote("X", "Other phone's Strava", hash: "x1", provider: strava)],
            state: empty)
        precondition(fresh == [.upload(routeID: "A"), .upload(routeID: "S"),
                               .download(routeID: "W", contentID: "content-W", title: "Website route")],
                     "GPX and Strava go up; only GPX comes down; Apple Maps stays on the phone")

        var synced = AccountRouteSyncStateV1()
        synced.synced["A"] = .init(contentHash: "a1", title: "Alpe")
        precondition(AccountRouteSyncPlannerV1.plan(local: [local("A", "Alpe", hash: "a1")], remote: [], state: synced)
                     == [.deleteLocal(routeID: "A")], "a route deleted on bicino.com is deleted on the phone")
        precondition(AccountRouteSyncPlannerV1.plan(local: [], remote: [remote("A", "Alpe", hash: "a1")], state: synced)
                     == [.download(routeID: "A", contentID: "content-A", title: "Alpe")],
                     "a synced GPX route that vanished without a rider deletion is restored")

        var pending = synced
        pending.pendingDeletes = ["A", "B"]
        precondition(AccountRouteSyncPlannerV1.plan(local: [], remote: [remote("A", "Alpe", hash: "a1")], state: pending)
                     == [.deleteRemote(routeID: "A"), .forget(routeID: "B")], "phone deletions reach the account")

        precondition(AccountRouteSyncPlannerV1.plan(local: [local("S", "Loop", hash: "s2", revision: 2, provider: strava)],
                     remote: [remote("S", "Loop", hash: "s1", revision: 1, provider: strava)], state: empty)
                     == [.upload(routeID: "S", remoteTitle: "Loop")], "a reloaded Strava route replaces the older revision")
        precondition(AccountRouteSyncPlannerV1.plan(local: [local("S", "Loop", hash: "s1", provider: strava)],
                     remote: [remote("S", "Loop", hash: "s2", revision: 2, provider: strava)], state: empty)
                     == [.adopt(routeID: "S", contentHash: "s2", title: "Loop")], "an older phone copy never overwrites")

        var expired = AccountRouteSyncStateV1()
        expired.synced["S"] = .init(contentHash: "s1", title: "Loop")
        precondition(AccountRouteSyncPlannerV1.plan(local: [local("S", nil, hash: nil, provider: strava)],
                     remote: [remote("S", "Loop", hash: "s1", provider: strava)], state: expired).isEmpty,
                     "an expired Strava lease is neither uploaded nor deleted from the account")

        var renamed = AccountRouteSyncStateV1()
        renamed.synced["A"] = .init(contentHash: "a1", title: "Alpe")
        precondition(AccountRouteSyncPlannerV1.plan(local: [local("A", "Alpe d'Huez", hash: "a1")],
                     remote: [remote("A", "Alpe", hash: "a1")], state: renamed)
                     == [.renameRemote(routeID: "A", title: "Alpe d'Huez")], "a phone rename goes up")
        precondition(AccountRouteSyncPlannerV1.plan(local: [local("A", "Alpe", hash: "a1")],
                     remote: [remote("A", "Huez", hash: "a1")], state: renamed)
                     == [.renameLocal(routeID: "A", title: "Huez")], "a website rename comes down")
        precondition(AccountRouteSyncPlannerV1.plan(local: [local("A", "Phone", hash: "a1")],
                     remote: [remote("A", "Web", hash: "a1")], state: empty)
                     == [.renameLocal(routeID: "A", title: "Web")], "without a baseline the account's title wins")

        var refused = AccountRouteSyncStateV1()
        refused.refused["A"] = "a1"
        precondition(AccountRouteSyncPlannerV1.plan(local: [local("A", "Huge", hash: "a1")], remote: [], state: refused).isEmpty,
                     "content the server refused is not retried")
        precondition(AccountRouteSyncPlannerV1.plan(local: [local("A", "Huge", hash: "a2", revision: 2)], remote: [], state: refused)
                     == [.upload(routeID: "A")], "changed content is tried again")
        precondition(AccountRouteSyncPlannerV1.plan(local: [local("a", "Alpe", hash: "a1")], remote: [remote("A", "Alpe", hash: "a1")],
                     state: synced).isEmpty, "route IDs compare without case")
    }

    static func accountIsolation() async throws {
        let suite = "bicino.routeIsolation.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = LibraryServer(), phone = PhoneLibrary()
        let id = UUID().uuidString, legacy = UUID().uuidString
        phone.routes[legacy] = .init(title: "Unknown", hash: "legacy", revision: 1, provider: gpx)
        func make() -> AccountRouteLibrarySync {
            AccountRouteLibrarySync(client: server, store: phone, defaults: defaults,
                                    currentGeneration: { server.generation }, currentOwner: { server.owner })
        }
        let sync = make()
        server.rows[id] = .init(title: "A", archive: PhoneLibrary.archive(id, hash: "a", revision: 1, provider: gpx),
                                hash: "a", routeRevision: 1, provider: gpx, revision: 1)
        await sync.sync(owner: "me")
        precondition(phone.routes[id]?.title == "A" && server.rows[legacy] == nil)
        let original = server.rows
        server.owner = "other"
        server.generation = UUID()
        server.rows = [:]
        let restored = make()
        await restored.sync(owner: "other")
        precondition(server.rows.isEmpty && !restored.canAttach(UUID(uuidString: id)!))
        precondition(!restored.canEdit(UUID(uuidString: id)!))
        restored.recordLocalDeletion(routeID: UUID(uuidString: id)!)
        server.owner = "me"
        precondition(restored.canEdit(UUID(uuidString: id)!), "other account cannot queue a delete")
        server.owner = "other"
        server.rows = original
        server.rows[id]!.title = "B"
        await restored.sync(owner: "other")
        precondition(phone.routes[id]?.title == "A" && server.rows[id]?.title == "B")
        restored.recordNewRoute(UUID(uuidString: legacy)!, hash: "legacy")
        await restored.sync(owner: "other")
        precondition(server.rows[legacy]?.title == "Unknown")
        server.owner = "me"
        server.rows = original
        phone.routes[id] = nil
        server.owner = nil
        restored.recordLocalDeletion(routeID: UUID(uuidString: id)!)
        server.owner = "other"
        await make().sync(owner: "other")
        precondition(server.rows[id] != nil)
        server.owner = "me"
        server.rows[id]?.hash = "replacement"
        await make().sync(owner: "me")
        precondition(server.rows[id]?.hash == "replacement" && phone.routes[id] == nil)
        server.rows = original
        await make().sync(owner: "me")
        precondition(server.rows[id] == nil && phone.routes[id] == nil)
        // A deliberately re-created local route starts a new agreement.
        phone.routes[id] = .init(title: "Fresh", hash: "new", revision: 2, provider: gpx)
        let recreation = make()
        recreation.recordNewRoute(UUID(uuidString: id)!, hash: "new")
        await recreation.sync(owner: "me")
        precondition(server.rows[id]?.hash == "new")
        phone.routes[id] = nil
        // Upgrade a pre-v2 deletion older than the previous retention horizon.
        var state = AccountRouteSyncStateV1()
        state.synced[id] = .init(contentHash: "a", title: "A")
        defaults.removePersistentDomain(forName: suite)
        defaults.set(try JSONEncoder().encode(["me": state]), forKey: AccountRouteLibrarySync.stateKey)
        defaults.set(try JSONEncoder().encode([id: Date.distantPast]), forKey: AccountRouteLibrarySync.deletionLogKey)
        server.rows = original
        await make().sync(owner: "me")
        precondition(server.rows[id] == nil && phone.routes[id] == nil)
        // Some old rounds persisted a pending ID separately from the shared log.
        defaults.removePersistentDomain(forName: suite)
        state.pendingDeletes.insert(id)
        defaults.set(try JSONEncoder().encode(["me": state]), forKey: AccountRouteLibrarySync.stateKey)
        server.rows = original
        await make().sync(owner: "me")
        precondition(server.rows[id] == nil && phone.routes[id] == nil)
    }

    /// PRIV-013: pre-v2 migration must leave present routes in the deleted set
    /// unbound instead of tombstoning them with an unowned `""` binding, and
    /// absent unknown tombstones must not block deliberate re-import.
    static func migrationPreservesPresentRoutes() async throws {
        let suite = "bicino.routeMigration.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = LibraryServer(), phone = PhoneLibrary()
        let reimported = UUID(), pendingPresent = UUID(), expiredStrava = UUID(), absentUnknown = UUID()
        phone.routes[reimported.uuidString] = .init(title: "Re-imported GPX", hash: "a", revision: 1, provider: gpx)
        phone.routes[pendingPresent.uuidString] = .init(title: "Local copy", hash: "p2", revision: 2, provider: gpx)
        phone.routes[expiredStrava.uuidString] = .init(title: "Strava lease", hash: nil, revision: 1, provider: strava)

        var state = AccountRouteSyncStateV1()
        state.synced[reimported.uuidString] = .init(contentHash: "a", title: "Old GPX")
        state.synced[pendingPresent.uuidString] = .init(contentHash: "p1", title: "Old local")
        state.pendingDeletes.insert(pendingPresent.uuidString)
        defaults.set(try JSONEncoder().encode(["me": state]), forKey: AccountRouteLibrarySync.stateKey)
        defaults.set(try JSONEncoder().encode([
            reimported.uuidString: Date.distantPast,
            expiredStrava.uuidString: Date.distantPast,
            absentUnknown.uuidString: Date.distantPast,
        ]), forKey: AccountRouteLibrarySync.deletionLogKey)

        server.rows[reimported.uuidString] = .init(
            title: "Server copy", archive: PhoneLibrary.archive(reimported.uuidString, hash: "a", revision: 1, provider: gpx),
            hash: "a", routeRevision: 1, provider: gpx, revision: 1)
        server.rows[absentUnknown.uuidString] = .init(
            title: "Deleted on phone", archive: PhoneLibrary.archive(absentUnknown.uuidString, hash: "u1", revision: 1, provider: gpx),
            hash: "u1", routeRevision: 1, provider: gpx, revision: 1)

        func make() -> AccountRouteLibrarySync {
            AccountRouteLibrarySync(client: server, store: phone, defaults: defaults,
                                    currentGeneration: { server.generation }, currentOwner: { server.owner })
        }

        let migrated = make()
        // Present routes in the deleted set stay unbound: editable, reloadable,
        // attachable, and never silently migrated or overwritten.
        for present in [reimported, pendingPresent, expiredStrava] {
            precondition(migrated.canEdit(present), "migrated present route must stay editable")
            precondition(migrated.canAttach(present), "migrated present route must stay attachable")
        }
        server.owner = nil
        for present in [reimported, pendingPresent, expiredStrava] {
            precondition(migrated.canEdit(present), "unbound migrated present route stays editable while signed out")
            precondition(!migrated.canAttach(present), "signed-out rider cannot attach")
        }
        server.owner = "me"
        await migrated.sync(owner: "me")
        precondition(phone.routes[reimported.uuidString]?.title == "Re-imported GPX",
                     "unbound present route is not overwritten or renamed by server listing")
        precondition(server.rows[reimported.uuidString]?.title == "Server copy",
                     "unbound present route does not delete or mutate server copy without explicit attach")
        precondition(server.rows[pendingPresent.uuidString] == nil,
                     "unbound present route is not auto-uploaded without explicit attach")
        precondition(phone.routes[absentUnknown.uuidString] == nil && server.rows[absentUnknown.uuidString] != nil,
                     "absent unknown legacy deletion suppresses auto-download without deleting server copy")

        // Explicit attach binds the present route and syncs it.
        migrated.recordNewRoute(pendingPresent, hash: "p2")
        await migrated.sync(owner: "me")
        precondition(server.rows[pendingPresent.uuidString]?.hash == "p2",
                     "explicitly attached present route syncs normally")

        // Deliberate re-import of an absent unknown tombstone is allowed, both
        // while signed out (leaving it unbound) and while signed in.
        server.owner = nil
        precondition(migrated.canEdit(absentUnknown), "absent unknown tombstone must not block deliberate re-import")
        phone.routes[absentUnknown.uuidString] = .init(title: "Re-imported offline", hash: "u2", revision: 2, provider: gpx)
        migrated.recordNewRoute(absentUnknown, hash: "u2")
        precondition(migrated.canEdit(absentUnknown), "re-imported route while signed out stays unbound and editable")
        server.owner = "me"
        precondition(migrated.canAttach(absentUnknown), "cleared tombstone can be explicitly attached once signed in")

        // Self-heal an already-persisted v2 bindings store that erroneously
        // tombstoned a present route with owner "".
        let healedID = UUID()
        phone.routes[healedID.uuidString] = .init(title: "Locked by earlier v2", hash: "h1", revision: 1, provider: gpx)
        let brokenJSON = #"{"\#(healedID.uuidString)":{"owner":"","deleting":true}}"#
        defaults.set(Data(brokenJSON.utf8), forKey: "accountRouteLibrarySync.bindings.v2")
        let healed = make()
        precondition(healed.canEdit(healedID) && healed.canAttach(healedID),
                     "already-persisted empty-owner tombstone on a present route is repaired on load")
    }

    /// PRIV-014: bindings and sync state survive sign-out and account switch,
    /// retire ONLY for a proven deleted UID leaving files unbound, and fence
    /// in-flight or stale sync rounds from recreating revoked ownership.
    static func accountDeletionRetirementAndFencing() async throws {
        let suite = "bicino.routeRetirement.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = LibraryServer(), phone = PhoneLibrary()
        func make() -> AccountRouteLibrarySync {
            AccountRouteLibrarySync(client: server, store: phone, defaults: defaults,
                                    currentGeneration: { server.generation }, currentOwner: { server.owner })
        }

        let aliceRoute = UUID(), alicePendingDelete = UUID(), bobRoute = UUID()
        let sync = make()
        var bindingChanges = 0
        sync.onBindingsChanged = { bindingChanges += 1 }
        phone.onSave = { sync.recordNewRoute($0, hash: $1) }
        phone.onDelete = { sync.recordLocalDeletion(routeID: UUID(uuidString: $0)!) }

        // Alice syncs two routes, then queues a local delete on one.
        server.owner = "uid-alice"
        phone.routes[aliceRoute.uuidString] = .init(title: "Alice route", hash: "a1", revision: 1, provider: gpx)
        phone.routes[alicePendingDelete.uuidString] = .init(title: "Alice deleted", hash: "a2", revision: 1, provider: gpx)
        await sync.sync(owner: "uid-alice")
        precondition(Set(server.rows.keys) == [aliceRoute.uuidString, alicePendingDelete.uuidString])
        phone.riderDeletes(alicePendingDelete.uuidString)

        // Bob signs in and syncs his own route. Switching accounts does NOT retire Alice.
        server.owner = "uid-bob"
        server.generation = UUID()
        server.rows = [:]
        phone.routes[bobRoute.uuidString] = .init(title: "Bob route", hash: "b1", revision: 1, provider: gpx)
        await sync.sync(owner: "uid-bob")
        precondition(server.rows[bobRoute.uuidString] != nil && server.rows[aliceRoute.uuidString] == nil)
        precondition(!sync.canEdit(aliceRoute) && !sync.canAttach(aliceRoute),
                     "account switch keeps Alice's route protected")
        precondition(!sync.state(owner: "uid-alice").synced.isEmpty,
                     "account switch keeps Alice's sync state")

        // Mere sign-out does NOT retire either account's bindings or sync state.
        server.owner = nil
        server.generation = UUID()
        precondition(!sync.canEdit(aliceRoute) && !sync.canEdit(bobRoute),
                     "sign-out keeps both accounts' synced routes protected")
        precondition(!sync.state(owner: "uid-alice").synced.isEmpty && !sync.state(owner: "uid-bob").synced.isEmpty)

        // Proven deletion of Alice retires ONLY Alice's sync state and bindings
        // (including pending deletes) while leaving Alice's local file unbound
        // and Bob's state/bindings intact.
        let changesBefore = bindingChanges
        sync.retireDeletedAccount(owner: "uid-alice")
        precondition(bindingChanges > changesBefore, "retiring bindings notifies observers")
        precondition(phone.routes[aliceRoute.uuidString]?.title == "Alice route",
                     "retiring deleted account keeps local route file on phone")
        precondition(sync.canEdit(aliceRoute) && sync.canEdit(alicePendingDelete),
                     "retired account's routes become unbound and editable while signed out")
        precondition(!sync.canEdit(bobRoute), "Bob's route stays protected while signed out")
        precondition(sync.state(owner: "uid-alice").synced.isEmpty && sync.state(owner: "uid-alice").refused.isEmpty,
                     "Alice's sync state is cleared")
        precondition(!sync.state(owner: "uid-bob").synced.isEmpty, "Bob's sync state is preserved")

        // Persistence across restart: reload a fresh instance from UserDefaults.
        server.owner = "uid-bob"
        server.generation = UUID()
        let restarted = make()
        precondition(restarted.state(owner: "uid-alice").synced.isEmpty && !restarted.state(owner: "uid-bob").synced.isEmpty)
        precondition(restarted.canEdit(aliceRoute) && restarted.canAttach(aliceRoute),
                     "retired routes are editable and attachable by a new account after restart")
        precondition(restarted.canEdit(bobRoute) && !restarted.canAttach(bobRoute),
                     "Bob's route stays bound to Bob after restart")

        // Bob syncing does NOT auto-upload Alice's unbound route or overwrite it.
        await restarted.sync(owner: "uid-bob")
        precondition(server.rows[aliceRoute.uuidString] == nil,
                     "unbound retired route is never auto-uploaded to another account without explicit action")
        server.rows[aliceRoute.uuidString] = .init(
            title: "Bob collision", archive: PhoneLibrary.archive(aliceRoute.uuidString, hash: "other", revision: 1, provider: gpx),
            hash: "other", routeRevision: 1, provider: gpx, revision: 1)
        await restarted.sync(owner: "uid-bob")
        precondition(phone.routes[aliceRoute.uuidString]?.title == "Alice route",
                     "unbound retired route is never silently overwritten by another account")
        precondition(server.rows[aliceRoute.uuidString]?.title == "Bob collision",
                     "unbound retired route does not mutate a colliding remote copy without explicit action")

        // Explicit attach lets Bob opt in and upload to his library.
        server.rows[aliceRoute.uuidString] = nil
        restarted.recordNewRoute(aliceRoute, hash: "a1")
        await restarted.sync(owner: "uid-bob")
        precondition(server.rows[aliceRoute.uuidString]?.hash == "a1" &&
                     server.rows[aliceRoute.uuidString]?.title == "Alice route",
                     "explicit attach uploads the retired route to the new account")

        // In-flight stale sync fencing: retiring an account during GET list,
        // PUT upload, GET download, PATCH rename, or DELETE must NEVER recreate
        // its bindings or sync state, even before session generation changes.
        let fenceSuite = "bicino.routeFence.\(UUID())"
        let fenceServer = LibraryServer(), fencePhone = PhoneLibrary()
        let fenceDefaults = UserDefaults(suiteName: fenceSuite)!
        defer { fenceDefaults.removePersistentDomain(forName: fenceSuite) }
        let fenceSync = AccountRouteLibrarySync(client: fenceServer, store: fencePhone, defaults: fenceDefaults,
                                                currentGeneration: { fenceServer.generation }, currentOwner: { fenceServer.owner })
        fencePhone.onSave = { fenceSync.recordNewRoute($0, hash: $1) }
        fencePhone.onDelete = { fenceSync.recordLocalDeletion(routeID: UUID(uuidString: $0)!) }

        // 1. Retire during PUT upload (same generation & owner still reported).
        fenceServer.owner = "uid-put"
        fenceServer.generation = UUID()
        let putID = UUID()
        fencePhone.routes[putID.uuidString] = .init(title: "In-flight upload", hash: "u1", revision: 1, provider: gpx)
        fenceServer.onPut = { fenceSync.retireDeletedAccount(owner: "uid-put") }
        await fenceSync.sync(owner: "uid-put")
        fenceServer.onPut = nil
        precondition(fenceSync.state(owner: "uid-put").synced.isEmpty, "in-flight PUT cannot recreate sync state after retirement")
        fenceServer.owner = nil
        precondition(fenceSync.canEdit(putID), "in-flight PUT cannot recreate binding after retirement")

        // 2. Stale queued sync under the SAME retired generation does nothing.
        fenceServer.owner = "uid-put"
        let callsBeforeStale = fenceServer.calls.count
        await fenceSync.sync(owner: "uid-put")
        precondition(fenceServer.calls.count == callsBeforeStale, "stale sync under retired generation sends no requests")
        precondition(!fenceSync.canAttach(putID), "retired generation cannot re-attach to deleted account")

        // 3. Retire during GET download (would otherwise create Binding & import).
        fenceServer.owner = "uid-dl"
        fenceServer.generation = UUID()
        let dlID = UUID()
        fenceServer.rows = [dlID.uuidString: .init(
            title: "Remote route", archive: PhoneLibrary.archive(dlID.uuidString, hash: "d1", revision: 1, provider: gpx),
            hash: "d1", routeRevision: 1, provider: gpx, revision: 1)]
        fenceServer.onDownload = { fenceSync.retireDeletedAccount(owner: "uid-dl") }
        await fenceSync.sync(owner: "uid-dl")
        fenceServer.onDownload = nil
        precondition(fencePhone.routes[dlID.uuidString] == nil, "in-flight download after retirement does not import route")
        precondition(fenceSync.state(owner: "uid-dl").synced.isEmpty, "in-flight download after retirement does not recreate state")
        fenceServer.owner = nil
        precondition(fenceSync.canEdit(dlID), "in-flight download after retirement does not recreate binding")

        // 4. Retire during PATCH renameRemote.
        fenceServer.owner = "uid-patch"
        fenceServer.generation = UUID()
        fenceServer.rows = [:]
        let patchID = UUID()
        fencePhone.routes[patchID.uuidString] = .init(title: "Before", hash: "p1", revision: 1, provider: gpx)
        await fenceSync.sync(owner: "uid-patch")
        fencePhone.routes[patchID.uuidString]!.title = "After"
        fenceServer.onPatch = { fenceSync.retireDeletedAccount(owner: "uid-patch") }
        await fenceSync.sync(owner: "uid-patch")
        fenceServer.onPatch = nil
        precondition(fenceSync.state(owner: "uid-patch").synced.isEmpty, "in-flight PATCH cannot recreate sync state after retirement")
        fenceServer.owner = nil
        precondition(fenceSync.canEdit(patchID), "in-flight PATCH cannot keep binding after retirement")

        // 5. Retire during DELETE deleteRemote.
        fenceServer.owner = "uid-del"
        fenceServer.generation = UUID()
        fenceServer.rows = [:]
        let delID = UUID()
        fencePhone.routes[delID.uuidString] = .init(title: "To delete", hash: "x1", revision: 1, provider: gpx)
        await fenceSync.sync(owner: "uid-del")
        fencePhone.riderDeletes(delID.uuidString)
        fenceServer.onDelete = { fenceSync.retireDeletedAccount(owner: "uid-del") }
        await fenceSync.sync(owner: "uid-del")
        fenceServer.onDelete = nil
        precondition(fenceSync.state(owner: "uid-del").synced.isEmpty, "in-flight DELETE cannot recreate sync state after retirement")

        // 6. Retire during GET library/routes.
        fenceServer.owner = "uid-list"
        fenceServer.generation = UUID()
        let listID = UUID()
        fenceServer.rows = [listID.uuidString: .init(
            title: "Listed", archive: PhoneLibrary.archive(listID.uuidString, hash: "l1", revision: 1, provider: gpx),
            hash: "l1", routeRevision: 1, provider: gpx, revision: 1)]
        fenceServer.onList = { fenceSync.retireDeletedAccount(owner: "uid-list") }
        await fenceSync.sync(owner: "uid-list")
        fenceServer.onList = nil
        precondition(fencePhone.routes[listID.uuidString] == nil && fenceSync.state(owner: "uid-list").synced.isEmpty,
                     "in-flight listing after retirement writes neither routes nor state")

        // 7. Authenticated account_deleting / account_deleted retires only that UID,
        // while identityMissing / authentication_required / account_unavailable do not.
        fenceServer.owner = "uid-web"
        fenceServer.generation = UUID()
        fenceServer.rows = [:]
        let webID = UUID()
        fencePhone.routes[webID.uuidString] = .init(title: "Web deleted", hash: "w1", revision: 1, provider: gpx)
        await fenceSync.sync(owner: "uid-web")
        for nonDeletion in [SocialFailure.identityMissing, .server("authentication_required"),
                            .server("account_unavailable"), .unavailable] {
            fenceServer.listFailure = nonDeletion
            await fenceSync.sync(owner: "uid-web")
            fenceServer.owner = nil
            precondition(!fenceSync.canEdit(webID), "non-deletion failure \(nonDeletion) must not retire bindings")
            fenceServer.owner = "uid-web"
        }
        fenceServer.listFailure = SocialFailure.server("account_deleted")
        await fenceSync.sync(owner: "uid-web")
        fenceServer.listFailure = nil
        fenceServer.owner = nil
        precondition(fenceSync.canEdit(webID) && fenceSync.state(owner: "uid-web").synced.isEmpty,
                     "authenticated account_deleted retires the deleted account's bindings and state")
    }

    static func roundTrip() async throws {
        let suite = "bicino.accountRouteLibrarySync.tests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = LibraryServer()
        let phone = PhoneLibrary()
        let sync = AccountRouteLibrarySync(client: server, store: phone, defaults: defaults,
                                           currentGeneration: { server.generation }, currentOwner: { server.owner })
        phone.onSave = { sync.recordNewRoute($0, hash: $1) }
        phone.onDelete = { sync.recordLocalDeletion(routeID: UUID(uuidString: $0)!) }
        let a = UUID().uuidString, s = UUID().uuidString, w = UUID().uuidString
        phone.routes[a] = .init(title: "Alpe", hash: "a1", revision: 1, provider: gpx)
        phone.routes[s] = .init(title: "Strava loop", hash: "s1", revision: 1, provider: strava)
        server.rows[w] = .init(title: "From bicino.com",
                               archive: PhoneLibrary.archive(w, hash: "w1", revision: 1, provider: gpx),
                               hash: "w1", routeRevision: 1, provider: gpx, revision: 1)

        await sync.sync(owner: "me")
        precondition(sync.lastError == nil, "first round succeeds: \(String(describing: sync.lastError))")
        precondition(Set(server.rows.keys) == [a, s, w] && server.rows[s]?.provider == strava, "phone routes reached the account")
        precondition(phone.routes[w]?.title == "From bicino.com", "the website's route reached the phone")
        let settled = server.calls.count
        await sync.sync(owner: "me")
        precondition(server.calls.count == settled + 1, "a settled library costs one listing")

        server.rows[w]!.title = "Renamed on the web"
        phone.routes[a]!.title = "Alpe d'Huez"
        await sync.sync(owner: "me")
        precondition(phone.routes[w]?.title == "Renamed on the web" && server.rows[a]?.title == "Alpe d'Huez",
                     "renames cross in both directions")

        phone.riderDeletes(a)
        server.rows[s] = nil
        await sync.sync(owner: "me")
        precondition(server.rows[a] == nil, "a phone deletion reaches the account")
        precondition(phone.routes[s] == nil, "a website deletion reaches the phone")
        precondition(sync.state(owner: "me").synced[a] == nil && sync.state(owner: "me").pendingDeletes.isEmpty)
        precondition(sync.canAttach(UUID(uuidString: a)!), "acknowledged deletion retires its binding")
        precondition(server.rows[w] != nil && phone.routes[w] != nil, "the deletion from bicino.com did not echo back")

        let b = UUID().uuidString
        phone.routes[b] = .init(title: "Too dense", hash: "b1", revision: 1, provider: gpx)
        server.refuseUploads = "route_not_redistributable"
        await sync.sync(owner: "me")
        precondition(sync.state(owner: "me").refused[b] == "b1", "a permanent refusal is remembered")
        let refusedCalls = server.calls.count
        await sync.sync(owner: "me")
        precondition(server.calls.count == refusedCalls + 1, "and not retried for the same content")
        server.refuseUploads = nil

        let broken = "00000000-0000-4000-8000-000000000000", after = "FFFFFFFF-0000-4000-8000-000000000000"
        phone.routes[broken] = .init(title: "Unreadable", hash: "x1", revision: 1, provider: gpx)
        phone.routes[after] = .init(title: "After it", hash: "y1", revision: 1, provider: gpx)
        phone.unreadable = [broken]
        await sync.sync(owner: "me")
        precondition(server.rows[after] != nil && server.rows[broken] == nil, "one unreadable route does not block the rest")
        precondition(sync.lastError != nil, "and the failure is reported")
        phone.unreadable = []
        await sync.sync(owner: "me")
        precondition(server.rows[broken] != nil && sync.lastError == nil, "it uploads once readable")

        // A deletion recorded while a round is in flight is never overwritten.
        let d = UUID().uuidString, e = UUID().uuidString
        phone.routes[d] = .init(title: "Deleted mid-round", hash: "d1", revision: 1, provider: gpx)
        await sync.sync(owner: "me")
        precondition(server.rows[d] != nil)
        phone.routes[e] = .init(title: "Triggers a PUT", hash: "e1", revision: 1, provider: gpx)
        server.onPut = { phone.riderDeletes(d) }
        await sync.sync(owner: "me")
        server.onPut = nil
        await sync.sync(owner: "me")
        precondition(server.rows[d] == nil && phone.routes[d] == nil, "the mid-round deletion reached the account")

        // Deleting during the account listing must not schedule a fresh download.
        let deletedDuringList = UUID().uuidString
        phone.routes[deletedDuringList] = .init(title: "Delete during list", hash: "list1", revision: 1, provider: gpx)
        await sync.sync(owner: "me")
        precondition(server.rows[deletedDuringList] != nil)
        server.onList = {
            server.onList = nil
            phone.riderDeletes(deletedDuringList)
        }
        await sync.sync(owner: "me")
        precondition(!server.calls.contains("GET routes/content-\(deletedDuringList)"), "a deletion during listing prevents download")
        precondition(phone.routes[deletedDuringList] == nil && server.rows[deletedDuringList] == nil,
                     "a deletion during listing is applied on both sides")

        // A local copy can be added and deleted while an archive is downloading.
        let deletedDuringDownload = UUID().uuidString
        server.rows[deletedDuringDownload] = .init(title: "Delete during download",
            archive: PhoneLibrary.archive(deletedDuringDownload, hash: "download1", revision: 1, provider: gpx),
            hash: "download1", routeRevision: 1, provider: gpx, revision: 1)
        server.onDownload = {
            server.onDownload = nil
            phone.routes[deletedDuringDownload] = .init(title: "Delete during download",
                                                       hash: "download1", revision: 1, provider: gpx)
            phone.riderDeletes(deletedDuringDownload)
        }
        await sync.sync(owner: "me")
        precondition(server.calls.contains("GET routes/content-\(deletedDuringDownload)"))
        precondition(phone.routes[deletedDuringDownload] == nil && server.rows[deletedDuringDownload] == nil,
                     "a stale download does not restore a deleted route")

        let refreshedStrava = UUID().uuidString
        phone.routes[refreshedStrava] = .init(title: "Original name", hash: "refresh1", revision: 1, provider: strava)
        await sync.sync(owner: "me")
        server.rows[refreshedStrava]!.title = "Website rename"
        phone.routes[refreshedStrava]!.hash = "refresh2"
        phone.routes[refreshedStrava]!.revision = 2
        await sync.sync(owner: "me")
        precondition(server.rows[refreshedStrava]?.routeRevision == 2 &&
                     server.rows[refreshedStrava]?.title == "Website rename" &&
                     phone.routes[refreshedStrava]?.title == "Website rename",
                     "a content refresh preserves the website rename on both sides")

        phone.routes[refreshedStrava]!.title = "Phone rename"
        phone.routes[refreshedStrava]!.hash = "refresh3"
        phone.routes[refreshedStrava]!.revision = 3
        await sync.sync(owner: "me")
        precondition(server.rows[refreshedStrava]?.routeRevision == 3 &&
                     server.rows[refreshedStrava]?.title == "Phone rename",
                     "a content refresh still uploads a phone rename when the website title is unchanged")

        server.rows[refreshedStrava]!.title = "Second website rename"
        phone.routes[refreshedStrava]!.hash = "refresh4"
        phone.routes[refreshedStrava]!.revision = 4
        server.onPut = {
            phone.routes[refreshedStrava]!.title = "Rename during upload"
            server.onPut = nil
        }
        await sync.sync(owner: "me")
        precondition(phone.routes[refreshedStrava]?.title == "Rename during upload",
                     "applying the upload response preserves a phone rename made while the request was in flight")
        await sync.sync(owner: "me")
        precondition(server.rows[refreshedStrava]?.routeRevision == 4 &&
                     server.rows[refreshedStrava]?.title == "Rename during upload",
                     "the next sync uploads the phone rename")

        // Over the library's limits: never sent, remembered.
        let huge = UUID().uuidString
        phone.routes[huge] = .init(title: "Dense track", hash: "h1", revision: 1, provider: gpx, points: 30_000)
        let beforeHuge = server.calls.count
        await sync.sync(owner: "me")
        precondition(server.calls.count == beforeHuge + 1 && server.rows[huge] == nil && sync.state(owner: "me").refused[huge] == "h1",
                     "an oversized route is not uploaded")
        precondition(AccountRouteSyncPlannerV1.accountTitle(String(repeating: "é", count: 200)).unicodeScalars.count == 160)

        // A round never acts for an account that is not the signed-in one.
        server.owner = "other"
        let quiet = server.calls.count
        await sync.sync(owner: "me")
        precondition(server.calls.count == quiet, "a stale account's round does nothing")
        server.owner = "me"
        server.onPut = { server.owner = "other"; server.generation = UUID() }
        let f = UUID().uuidString, g = UUID().uuidString
        phone.routes[f] = .init(title: "First", hash: "f1", revision: 1, provider: gpx)
        phone.routes[g] = .init(title: "Second", hash: "g1", revision: 1, provider: gpx)
        let phoneBefore = Set(phone.routes.keys)
        await sync.sync(owner: "me")
        precondition(server.calls.filter { $0.hasPrefix("PUT") }.count >= 1 && Set(phone.routes.keys) == phoneBefore,
                     "an account switch mid-round stops it without touching the phone")
        precondition(server.rows[f] == nil || server.rows[g] == nil, "no action runs after the switch")
        server.onPut = nil
        server.owner = "me"

        let c = UUID().uuidString
        phone.routes[c] = .init(title: "Mid-switch", hash: "c1", revision: 1, provider: gpx)
        phone.routes[b]!.hash = "b2"; phone.routes[b]!.revision = 2
        server.changeAccountOnNextPut = true
        await sync.sync(owner: "me")
        precondition(server.rows[c] == nil && server.rows[b] == nil, "an account switch ends the round")
        server.changeAccountOnNextPut = false
        precondition(sync.state(owner: "other").synced.isEmpty, "each account keeps its own sync state")
    }

    static func savedBicinoRoutes() async throws {
        let suite = "bicino.accountRouteLibrarySync.valhalla.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = LibraryServer()
        let phone = PhoneLibrary()
        let sync = AccountRouteLibrarySync(client: server, store: phone, defaults: defaults,
                                           currentGeneration: { server.generation }, currentOwner: { server.owner })
        phone.onSave = { sync.recordNewRoute($0, hash: $1) }
        let localID = UUID().uuidString
        let remoteID = UUID().uuidString
        phone.routes[localID] = .init(title: "Plan on this phone", hash: "v1", revision: 1, provider: valhalla)
        server.rows[remoteID] = .init(title: "Plan from another phone",
            archive: PhoneLibrary.archive(remoteID, hash: "v2", revision: 1, provider: valhalla),
            hash: "v2", routeRevision: 1, provider: valhalla, revision: 1)
        await sync.sync(owner: "me")
        precondition(server.rows[localID] == nil && phone.routes[remoteID] == nil,
                     "without explicit server support saved Bicino plans do not sync")

        server.supportedProviders = [gpx, strava, valhalla]
        await sync.sync(owner: "me")
        precondition(server.rows[localID]?.provider == valhalla && phone.routes[remoteID]?.provider == valhalla,
                     "saved Bicino plans sync both ways without changing providers")
        precondition(phone.routes[remoteID]?.title == "Plan from another phone")

        server.supportedProviders = nil
        server.rows[localID] = nil
        await sync.sync(owner: "me")
        precondition(phone.routes[localID] != nil, "rolling back the server keeps a previously synced plan on the phone")
        server.supportedProviders = [gpx, strava, valhalla]
        await sync.sync(owner: "me")
        precondition(phone.routes[localID] == nil, "server-side deletions propagate again once the provider is enabled")
    }
}
