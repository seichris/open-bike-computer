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
    }
}
