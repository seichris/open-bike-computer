import Foundation

nonisolated struct StravaDisconnectReceipt: Codable, Equatable, Sendable {
    let authorizationId: String
    let disconnected: Bool
    let revocationPending: Bool
    var connectionChanged: Bool?
    var otherPhones: Int?
    var serverDeleted: Bool?
}

nonisolated enum StravaDisconnectRetryDisposition: Equatable, Sendable {
    case reloadAuthoritativeState
    case remainPaused
}

/// Stores only Bicino's opaque authorization reference and cleanup progress.
/// Never apply a deferred disconnect to whichever sign-in happens to be active.
@MainActor
final class StravaDisconnectJournal {
    private struct State: Codable {
        var authorizationID: String?
        var requested = false
        var localRemoved = false
        var receipt: StravaDisconnectReceipt?
    }

    private let file: URL
    private var state = State()
    private(set) var unreadable = false

    init(directory: URL = URL.applicationSupportDirectory) {
        file = directory.appendingPathComponent("StravaDisconnect/status.json")
        reload()
    }

    private func reload() {
        do {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
            unreadable = false
        } catch CocoaError.fileReadNoSuchFile {
            state = State()
            unreadable = false
        } catch {
            unreadable = true
        }
    }

    private func persist(_ next: State) throws {
        var directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        #endif
        try JSONEncoder().encode(next).write(
            to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        state = next
    }

    var pending: Bool {
        unreadable || (state.requested && (!state.localRemoved || needsServer))
    }

    private var needsServer: Bool { state.authorizationID != nil && state.receipt == nil }
    var authorizationID: String? { state.requested ? nil : state.authorizationID }
    var localRemoved: Bool { state.localRemoved }
    var receipt: StravaDisconnectReceipt? { state.receipt }
    var requested: Bool { state.requested }

    func remember(_ authorizationID: String?) throws {
        guard !pending, self.authorizationID != authorizationID else { return }
        try persist(State(authorizationID: authorizationID))
    }

    func request(authorizationID: String?) throws {
        guard !pending else { return }
        let intent = State(authorizationID: authorizationID ?? self.authorizationID, requested: true)
        state = intent // Fence this process even if storage is temporarily unavailable.
        try persist(intent)
    }

    func retry(
        local: () throws -> Void,
        remote: (String) async throws -> StravaDisconnectReceipt
    ) async throws {
        if unreadable { reload() }
        guard !unreadable else { throw CocoaError(.fileReadCorruptFile) }
        guard pending else { return }
        try persist(state)
        var failure: Error?
        if !state.localRemoved {
            do {
                try local()
                var next = state
                next.localRemoved = true
                try persist(next)
            } catch { failure = error }
        }
        if let id = state.authorizationID, needsServer {
            let reply = try await remote(id)
            guard reply.authorizationId == id, reply.disconnected else {
                throw CocoaError(.coderReadCorrupt)
            }
            var next = state
            next.receipt = reply
            try persist(next)
        }
        if let failure { throw failure }
    }

    func completePendingCleanup(
        local: () throws -> Void,
        remote: (String) async throws -> StravaDisconnectReceipt
    ) async -> StravaDisconnectRetryDisposition {
        guard pending else { return .reloadAuthoritativeState }
        do {
            try await retry(local: local, remote: remote)
            return pending ? .remainPaused : .reloadAuthoritativeState
        } catch {
            return .remainPaused
        }
    }
}
