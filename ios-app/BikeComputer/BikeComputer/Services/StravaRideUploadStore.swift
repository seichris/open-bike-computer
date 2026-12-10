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

/// What ride upload keeps on the phone, shared by the screen and the upload
/// steps. Every change is written to disk before it is reported.
nonisolated final class StravaRideUploadStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var state: StravaRideUploadStoredState
    private var epoch = 0
    private let store: StravaRideUploadStore

    init(store: StravaRideUploadStore) throws {
        self.store = store
        state = try store.load()
    }

    var current: StravaRideUploadStoredState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    /// Changes the state and stores it. Returns false when it could not be
    /// stored; the change is then dropped, so memory never runs ahead of disk.
    @discardableResult
    func update(_ change: (inout StravaRideUploadStoredState) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return storeWhileLocked(change)
    }

    /// Counts how often everything was erased. An upload pass remembers the
    /// number it started with.
    var currentEpoch: Int {
        lock.lock()
        defer { lock.unlock() }
        return epoch
    }

    /// Stores the record of an upload pass, unless everything was erased
    /// since the pass began: a pass must not bring erased rides back.
    /// Returns whether the record is on disk now. A pass that gets false
    /// sends nothing more.
    @discardableResult
    func storeLedger(_ ledger: StravaRideUploadLedger, fromEpoch: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard epoch == fromEpoch else { return false }
        return storeWhileLocked { $0.ledger = ledger }
    }

    private func storeWhileLocked(_ change: (inout StravaRideUploadStoredState) -> Void) -> Bool {
        var next = state
        change(&next)
        guard next != state else { return true }
        do {
            try store.save(next)
            state = next
            return true
        } catch {
            return false
        }
    }

    func erase() {
        lock.lock()
        defer { lock.unlock() }
        try? store.erase()
        state = StravaRideUploadStoredState()
        epoch += 1
    }
}
