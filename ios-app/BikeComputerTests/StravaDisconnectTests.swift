import Foundation

@MainActor
enum StravaDisconnectTests {
    static func run() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        func launch() -> StravaDisconnectJournal { StravaDisconnectJournal(directory: directory) }
        let first = launch()
        try first.remember("first")
        let offline = launch()
        try offline.request(authorizationID: nil)
        precondition(launch().pending)
        do {
            try await offline.retry {
                throw CocoaError(.fileWriteUnknown)
            } remote: { id in
                precondition(id == "first")
                return StravaDisconnectReceipt(authorizationId: id, disconnected: true,
                                               revocationPending: false, otherPhones: 1)
            }
            preconditionFailure("local failure was hidden")
        } catch {}
        let retry = launch()
        precondition(retry.pending && retry.receipt?.otherPhones == 1)
        try await retry.retry {} remote: { _ in preconditionFailure("already disconnected") }
        precondition(!launch().pending)
        try retry.request(authorizationID: "second")
        do {
            try await retry.retry {} remote: { _ in throw URLError(.networkConnectionLost) }
            preconditionFailure("lost reply must remain pending")
        } catch {}
        let restarted = launch()
        try restarted.remember("different")
        precondition(restarted.pending && restarted.localRemoved)
        try await restarted.retry {
            preconditionFailure("do not repeat completed local cleanup")
        } remote: { id in
            precondition(id == "second")
            return StravaDisconnectReceipt(authorizationId: id, disconnected: true, revocationPending: true)
        }
        precondition(!launch().pending && launch().receipt?.revocationPending == true)
        let cached = launch()
        try cached.request(authorizationID: nil)
        try await cached.retry {} remote: { _ in preconditionFailure("no verified target") }
        precondition(!cached.pending && cached.receipt == nil)

        // Cold-start pending cleanup: failures remain paused without triggering a reload loop;
        // once cleanup completes, disposition reloads authoritative capabilities/status while
        // preserving the disconnect receipt on a disconnected status reload.
        let coldDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: coldDir) }
        let queued = StravaDisconnectJournal(directory: coldDir)
        try queued.request(authorizationID: "auth-cold")

        let coldLaunch = StravaDisconnectJournal(directory: coldDir)
        precondition(coldLaunch.pending)
        let failedDisposition = await coldLaunch.completePendingCleanup {
            // Local cleanup completes, remote fails offline.
        } remote: { _ in
            throw URLError(.notConnectedToInternet)
        }
        precondition(failedDisposition == .remainPaused && coldLaunch.pending)

        let recoveredLaunch = StravaDisconnectJournal(directory: coldDir)
        precondition(recoveredLaunch.pending && recoveredLaunch.localRemoved)
        var remoteCalls = 0
        let completedDisposition = await recoveredLaunch.completePendingCleanup {
            preconditionFailure("do not repeat completed local cleanup")
        } remote: { id in
            remoteCalls += 1
            precondition(id == "auth-cold")
            return StravaDisconnectReceipt(
                authorizationId: id,
                disconnected: true,
                revocationPending: false,
                serverDeleted: true
            )
        }
        precondition(completedDisposition == .reloadAuthoritativeState && !recoveredLaunch.pending)
        precondition(remoteCalls == 1)
        // Reloading disconnected authoritative state (authorizationID == nil) keeps the receipt.
        try recoveredLaunch.remember(nil)
        precondition(!recoveredLaunch.pending && recoveredLaunch.requested && recoveredLaunch.receipt?.serverDeleted == true)

        // When the server already holds a different active connection (connectionChanged),
        // the post-cleanup reload updates the remembered authorization target.
        let changedDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: changedDir) }
        let changedQueue = StravaDisconnectJournal(directory: changedDir)
        try changedQueue.request(authorizationID: "auth-old")
        let changedCold = StravaDisconnectJournal(directory: changedDir)
        let changedDisposition = await changedCold.completePendingCleanup {} remote: { id in
            StravaDisconnectReceipt(
                authorizationId: id,
                disconnected: true,
                revocationPending: false,
                connectionChanged: true,
                serverDeleted: true
            )
        }
        precondition(changedDisposition == .reloadAuthoritativeState && !changedCold.pending)
        precondition(changedCold.receipt?.connectionChanged == true)
        try changedCold.remember("auth-new")
        precondition(!changedCold.pending && changedCold.authorizationID == "auth-new")

        // Corrupt/unreadable journal stays paused and never triggers a reload loop.
        let corruptDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: corruptDir) }
        let corruptFile = corruptDir.appendingPathComponent("StravaDisconnect/status.json")
        try FileManager.default.createDirectory(at: corruptFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: corruptFile)
        let corrupt = StravaDisconnectJournal(directory: corruptDir)
        precondition(corrupt.pending && corrupt.unreadable)
        let corruptDisposition = await corrupt.completePendingCleanup {
            preconditionFailure("unreadable journal must not run cleanup")
        } remote: { _ in
            preconditionFailure("unreadable journal must not call server")
        }
        precondition(corruptDisposition == .remainPaused && corrupt.pending)
    }
}
