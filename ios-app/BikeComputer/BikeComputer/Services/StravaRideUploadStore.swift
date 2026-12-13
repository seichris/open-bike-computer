import Foundation

/// Everything ride upload keeps on the phone: the rider's choices, one line
/// per ride saying how far its upload got, and when a Bicino was connected.
/// The rides themselves stay in Apple Health.
nonisolated struct StravaRideUploadStoredState: Codable, Equatable, Sendable {
    var settings = StravaRideUploadSettings()
    var ledger = StravaRideUploadLedger()
    var connections = BicinoConnectionLog()
}

nonisolated enum StravaRideUploadStoreError: Error, Equatable {
    /// The file is there but cannot be opened, as before the first unlock
    /// after a restart. Nothing may be uploaded or stored until it can.
    case locked
}

nonisolated struct StravaRideUploadStore: Sendable {
    let fileURL: URL

    static func standard(fileManager: FileManager = .default) throws -> StravaRideUploadStore {
        let directory = try fileManager.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("StravaRideUpload", isDirectory: true)
        return StravaRideUploadStore(fileURL: directory.appendingPathComponent("state.json"))
    }

    /// The stored state, or a fresh one with upload turned off when nothing
    /// was stored yet. A file that cannot be understood also yields a fresh
    /// state: with upload off and no start date, no ride is sent until the
    /// rider turns upload on again, and then only later rides.
    func load() throws -> StravaRideUploadStoredState {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return StravaRideUploadStoredState()
        } catch {
            throw StravaRideUploadStoreError.locked
        }
        guard let state = try? Self.decoder.decode(StravaRideUploadStoredState.self, from: data),
              state.ledger.schemaVersion == StravaRideUploadLedger.currentSchemaVersion else {
            return StravaRideUploadStoredState()
        }
        return state
    }

    /// Replaces the file in one step. It stays readable while the phone is
    /// locked after the first unlock, because rides finish in a pocket.
    func save(_ state: StravaRideUploadStoredState) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Self.encoder.encode(state).write(
            to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }

    // All upload workers in this app share the same writer. A late grant
    // cannot overwrite a newer sending mark, even after its worker finished.
    private static let writer = NSLock()

    func replaceLedger(_ ledger: StravaRideUploadLedger, expectedRevision: UUID?) -> Bool {
        Self.writer.withLock {
            do {
                var state = try load()
                guard state.ledger.revision == expectedRevision,
                      state.ledger.recordID == nil || state.ledger.recordID == ledger.recordID,
                      ledger.revision != nil, ledger.revision != expectedRevision else { return false }
                state.ledger = ledger
                try save(state)
                return true
            } catch { return false }
        }
    }

    func erase() throws {
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}
