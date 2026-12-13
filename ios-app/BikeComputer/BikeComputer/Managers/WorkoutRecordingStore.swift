import Foundation

@MainActor
protocol WorkoutRecordingPersisting: AnyObject {
    func load() throws -> WorkoutRecordingRecord?
    func save(_ record: WorkoutRecordingRecord) throws
    func clear(sessionID: UUID) throws
}

/// A corrupt or protected record is an error, not an empty/no-workout state.
@MainActor
final class WorkoutRecordingStore: WorkoutRecordingPersisting {
    enum StoreError: Error { case invalidRecord, identityMismatch }
    let url: URL

    init(url: URL? = nil) {
        self.url = url ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appendingPathComponent("WorkoutRecording/owner-v1.json")
    }

    func load() throws -> WorkoutRecordingRecord? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && error.code == NSFileReadNoSuchFileError {
            return nil
        }
        let record = try JSONDecoder().decode(WorkoutRecordingRecord.self, from: data)
        guard record.isValid else { throw StoreError.invalidRecord }
        return record
    }

    func save(_ record: WorkoutRecordingRecord) throws {
        guard record.isValid else { throw StoreError.invalidRecord }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDirectory = directory
        try mutableDirectory.setResourceValues(values)
        let data = try JSONEncoder().encode(record)
#if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
#else
        try data.write(to: url, options: .atomic)
#endif
    }

    func clear(sessionID: UUID) throws {
        guard let record = try load() else { return }
        guard record.sessionID == sessionID else { throw StoreError.identityMismatch }
        try FileManager.default.removeItem(at: url)
    }
}

@MainActor
protocol WorkoutHandoffLedgerPersisting: AnyObject {
    func load() throws -> WorkoutHandoffLedger
    func save(_ ledger: WorkoutHandoffLedger) throws
    func recoverCorruptLedger(replacingWith ledger: WorkoutHandoffLedger) throws
}

@MainActor
extension WorkoutHandoffLedgerPersisting {
    func recoverCorruptLedger(replacingWith ledger: WorkoutHandoffLedger) throws {
        throw WorkoutHandoffLedgerStore.StoreError.corruptLedger
    }
}

/// Remembers Watch sessions continued on iPhone after their ride is dismissed.
/// Stored beside the owner record with the same protection; identities only.
@MainActor
final class WorkoutHandoffLedgerStore: WorkoutHandoffLedgerPersisting {
    nonisolated enum StoreError: Error, Equatable, Sendable {
        case corruptLedger
        case unsupportedSchema
        case stateChanged
    }

    private nonisolated struct SchemaProbe: Decodable {
        let schemaVersion: Int
    }

    let url: URL
    private let writeData: (Data, URL, Data.WritingOptions) throws -> Void

    init(
        url: URL? = nil,
        writeData: @escaping (Data, URL, Data.WritingOptions) throws -> Void = {
            try $0.write(to: $1, options: $2)
        }
    ) {
        self.url = url ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appendingPathComponent("WorkoutRecording/handed-off-watch-v1.json")
        self.writeData = writeData
    }

    private static var writeOptions: Data.WritingOptions {
#if os(iOS)
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
#else
        .atomic
#endif
    }

    private static func decodeLedger(from data: Data) throws -> WorkoutHandoffLedger {
        // Preserve valid JSON carrying a future schema untouched, even if its
        // body fields differ from schema version 1.
        if let probe = try? JSONDecoder().decode(SchemaProbe.self, from: data),
           probe.schemaVersion > 1 {
            throw StoreError.unsupportedSchema
        }
        let ledger: WorkoutHandoffLedger
        do {
            ledger = try JSONDecoder().decode(WorkoutHandoffLedger.self, from: data)
        } catch is DecodingError {
            throw StoreError.corruptLedger
        }
        guard ledger.schemaVersion == 1 else { throw StoreError.unsupportedSchema }
        return ledger
    }

    private func prepareDirectory() throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDirectory = directory
        try mutableDirectory.setResourceValues(values)
    }

    func load() throws -> WorkoutHandoffLedger {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && error.code == NSFileReadNoSuchFileError {
            return WorkoutHandoffLedger()
        }
        return try Self.decodeLedger(from: data)
    }

    func save(_ ledger: WorkoutHandoffLedger) throws {
        try prepareDirectory()
        let data = try JSONEncoder().encode(ledger)
        try writeData(data, url, Self.writeOptions)
    }

    func recoverCorruptLedger(replacingWith ledger: WorkoutHandoffLedger) throws {
        let originalData: Data
        do {
            originalData = try Data(contentsOf: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && error.code == NSFileReadNoSuchFileError {
            try save(ledger)
            return
        }
        do {
            _ = try Self.decodeLedger(from: originalData)
            throw StoreError.stateChanged
        } catch StoreError.corruptLedger {
            // Re-confirmed provably corrupt immediately before quarantine.
        }
        let replacementData = try JSONEncoder().encode(ledger)
        try prepareDirectory()
        let quarantineURL = Self.uniqueQuarantineURL(for: url)
        try writeData(originalData, quarantineURL, Self.writeOptions)
        do {
            try writeData(replacementData, url, Self.writeOptions)
        } catch {
            // If the original corrupt file is still intact, remove the unused
            // quarantine copy so repeated failed retries do not accumulate.
            if (try? Data(contentsOf: url)) == originalData {
                try? FileManager.default.removeItem(at: quarantineURL)
            }
            throw error
        }
    }

    private static func uniqueQuarantineURL(for url: URL) -> URL {
        let directory = url.deletingLastPathComponent()
        let baseName = url.deletingPathExtension().lastPathComponent
        let extensionSuffix = url.pathExtension.isEmpty ? "" : ".\(url.pathExtension)"
        return directory.appendingPathComponent(
            "\(baseName)-corrupt-\(UUID().uuidString)\(extensionSuffix)"
        )
    }
}
