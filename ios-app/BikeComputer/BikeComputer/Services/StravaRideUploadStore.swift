import Foundation

/// Everything ride upload keeps on the phone: the rider's choices, one line
/// per ride saying how far its upload got.
/// The rides themselves stay in Apple Health.
nonisolated struct StravaRideUploadStoredState: Codable, Equatable, Sendable {
    /// Version 1 was the merged core's record, which kept Strava's wording.
    static let currentSchemaVersion = 2

    var schemaVersion = currentSchemaVersion
    var revision: UUID?
    /// The record file's own random ID. A grant belongs to the file that
    /// asked for it, and only that file may say "never started" about it. A
    /// reinstalled or restored phone, and a record that was cleared, starts a
    /// new file with a new ID.
    var recordID = StravaRideUploadStoredState.newRecordID()
    var settings = StravaRideUploadSettings()
    var ledger = StravaRideUploadLedger()
    // Older v2 readers require this key. Discard past BLE history on
    // decode and write only an empty list so a downgrade keeps the queue.
    private struct RetiredConnectionLog: Codable, Equatable, Sendable {
        var spans: [String] = []
        init() {}
        init(from decoder: Decoder) {}
    }
    private var connections = RetiredConnectionLog()
    /// The authorization this phone last stood under, to learn from the
    /// server what became of it.
    var lastAuthorizationID: String?
    /// The ended connection whose notice the rider dismissed.
    var dismissedEnding: DismissedEnding?

    /// One ending of one authorization. Whole milliseconds, so the server's
    /// time compares equal after a round trip through the file.
    struct DismissedEnding: Codable, Equatable, Sendable {
        var authorizationID: String
        var endedAt: Int64?

        init(_ ending: StravaConnectionEndingV1) {
            authorizationID = ending.authorizationID
            endedAt = StravaRideServerAPI.milliseconds(ending.endedAt)
        }
    }

    /// Whether the rider still has to hear of this ending. The server repeats
    /// it with every status, so a dismissed one stays away and only another
    /// one shows. A record that was cleared, or that stood under some other
    /// authorization, knows nothing of it. Asked before `reconcile`, which
    /// moves on to the authorization connected now.
    func shows(_ ending: StravaConnectionEndingV1) -> Bool {
        ending.authorizationID == lastAuthorizationID && dismissedEnding != DismissedEnding(ending)
    }

    static func newRecordID() -> String {
        var bytes = [UInt8](repeating: 0, count: 18)
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Brings the record in line with what the server says of the phone's
    /// connection. Returns true when anything changed.
    @discardableResult
    mutating func reconcile(with connection: StravaRideUploadConnection, now: Date) -> Bool {
        let before = self
        guard connection.connected, let current = connection.authorizationID else {
            // The connection ended: the switch goes off, Strava's numbers go,
            // and waiting rides stay bound to the authorization that ended.
            settings.turnOffByItself()
            ledger.connectionEnded(now: now)
            return self != before
        }
        if let enabled = settings.enabledAuthorizationID, enabled != current {
            settings.turnOffByItself()
        }
        ledger.authorizationChanged(to: current, now: now)
        if connection.mayUpload { ledger.permissionGranted(authorizationID: current) }
        lastAuthorizationID = current
        return self != before
    }

    /// Turns the upload switch on. Only possible while the server would give
    /// this phone grants; otherwise the rider signs in first.
    @discardableResult
    mutating func turnUploadOn(connection: StravaRideUploadConnection, now: Date) -> Bool {
        guard !connection.switchNeedsSignIn, connection.uploadAvailable,
              let authorizationID = connection.authorizationID else { return false }
        settings.turnOn(authorizationID: authorizationID, now: now)
        return true
    }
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
    /// was stored yet. A file of the old format is carried over without its
    /// text. A file that cannot be understood also yields a fresh state: with
    /// upload off and no start date, no ride is sent until the rider turns
    /// upload on again, and then only later rides.
    func load() throws -> StravaRideUploadStoredState {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return StravaRideUploadStoredState()
        } catch {
            throw StravaRideUploadStoreError.locked
        }
        return Self.decode(data)
    }

    static func decode(_ data: Data) -> StravaRideUploadStoredState {
        struct Version: Decodable { let schemaVersion: Int? }
        if (try? decoder.decode(Version.self, from: data))?.schemaVersion
            == StravaRideUploadStoredState.currentSchemaVersion {
            guard var state = try? decoder.decode(StravaRideUploadStoredState.self, from: data),
                  StravaRideServerAPI.isRecordID(state.recordID) else {
                return StravaRideUploadStoredState()
            }
            // A stored wait or claim is checked against the clock as soon as
            // it is read, not only when it is next used.
            state.ledger.normalize(now: Date())
            return state
        }
        if let legacy = try? decoder.decode(StravaRideUploadLegacyState.self, from: data),
           legacy.ledger.schemaVersion == 1 {
            return legacy.migrated(now: Date())
        }
        return StravaRideUploadStoredState()
    }

    /// Replaces the file in one step. It stays readable while the phone is
    /// locked after the first unlock, because rides finish in a pocket. The
    /// folder is left out of backups, so a restored phone starts a new record.
    func save(_ state: StravaRideUploadStoredState) throws {
        var directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try Self.encoder.encode(state).write(
            to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
    }

    /// Serialize every keeper in this process, including a stale worker
    /// that outlives a disconnect or a newly loaded record.
    private static let writer = NSLock()

    func commit(_ state: inout StravaRideUploadStoredState, replacing revision: UUID?) throws {
        try Self.writer.withLock {
            let disk = try load()
            guard disk.revision == revision,
                  revision == nil || disk.recordID == state.recordID else {
                throw CocoaError(.fileWriteUnknown)
            }
            state.revision = UUID()
            try save(state)
        }
    }

    func erase() throws {
        Self.writer.lock()
        defer { Self.writer.unlock() }
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        }
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}

/// The merged core's record (format 1). Read once and carried over: its
/// reason text was Strava's wording or English of its own, and is dropped.
nonisolated struct StravaRideUploadLegacyState: Decodable {
    struct Settings: Decodable {
        var minimumDistanceMeters: Double?
        var minimumDurationSeconds: TimeInterval?
    }

    struct Record: Decodable {
        var workoutID: UUID
        var startDate: Date
        var endDate: Date
        var distanceMeters: Double?
        var state: String
        var creator: StravaRideCreator?
        var updatedAt: Date?
    }

    struct Ledger: Decodable {
        var schemaVersion: Int
        var records: [Record]
        var forgottenThrough: Date?
    }

    var settings: Settings?
    var ledger: Ledger

    /// The old record knew no authorization, so a ride that was waiting is
    /// held for the rider's answer, and one that may have left is never sent
    /// again by itself. The switch is off.
    func migrated(now: Date) -> StravaRideUploadStoredState {
        var state = StravaRideUploadStoredState()
        state.settings.minimumDistanceMeters = max(0, settings?.minimumDistanceMeters ?? 0)
        state.settings.minimumDurationSeconds = max(0, settings?.minimumDurationSeconds ?? 0)
        state.ledger.forgottenThrough = ledger.forgottenThrough
        for old in ledger.records.prefix(StravaRideUploadLedger.maximumRecords) where old.endDate >= old.startDate {
            var record = StravaRideUploadRecord(
                workoutID: old.workoutID, startDate: old.startDate, endDate: old.endDate,
                distanceMeters: old.distanceMeters, firstSeenAt: old.updatedAt ?? now,
                state: .heldForRider, authorizationID: nil
            )
            record.creator = old.creator
            switch old.state {
            case "pending", "waitingForRoute":
                break
            case "sending", "accepted", "checkStrava":
                record.earlierSendStarted = true
                record.move(to: .couldNotConfirm, now: now)
            case "done":
                record.earlierSendStarted = true
                record.move(to: .done, now: now)
            case "failed":
                record.move(to: .failed, reason: .notSentOther, now: now)
            default:
                record.move(to: .skipped, now: now)
            }
            record.stateChangedAt = old.updatedAt.map { min($0, now) } ?? now
            state.ledger.records.append(record)
        }
        state.ledger.normalize(now: now)
        return state
    }
}
