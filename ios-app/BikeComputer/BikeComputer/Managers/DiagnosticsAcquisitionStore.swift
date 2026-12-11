import CryptoKit
import Foundation

nonisolated enum DiagnosticsAcquisitionEvidencePolicy {
    // A collection supports the full 32 MiB device history plus a bounded
    // 32 MiB app snapshot. Scoped exports omit the ordinary recorder copy,
    // keeping the archive below the unchanged 100 MiB reader bound.
    static let maximumAppBytes = 32 * 1024 * 1024
    static let maximumBytes = 64 * 1024 * 1024
}

/// A non-nil omission count identifies an oversized snapshot filtered to its capture.
nonisolated struct DiagnosticsAppSnapshot: Sendable {
    var chunks: [String: Data] = [:]
    var omittedCaptureChunks: Int? = nil

    /// An aggregate export can span several captures from one sealed source file.
    /// Reassemble their original records in process-sequence order. Each collection
    /// keeps its own receipt and independently verifiable projection in the archive.
    static func merge(_ incoming: Data, at path: String, into chunks: inout [String: Data]) throws {
        guard let existing = chunks[path], existing != incoming else {
            chunks[path] = incoming
            return
        }
        var records: [UInt64: Data] = [:]
        var tail: Data?
        for data in [existing, incoming] {
            for line in data.split(separator: 10, omittingEmptySubsequences: true) {
                if let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                   let sequence = event["sequence"] as? UInt64 {
                    let end = line.endIndex < data.endIndex ? line.endIndex + 1 : line.endIndex
                    let original = data[line.startIndex..<end]
                    guard records[sequence].map({ $0 == original }) ?? true else {
                        throw DiagnosticsAcquisitionStore.Failure.inventoryChanged
                    }
                    records[sequence] = original
                } else {
                    guard line.endIndex == data.endIndex, data.last != 10,
                          tail.map({ $0 == line }) ?? true else {
                        throw DiagnosticsAcquisitionStore.Failure.inventoryChanged
                    }
                    tail = line
                }
            }
        }
        var merged = Data()
        for sequence in records.keys.sorted() {
            guard merged.isEmpty || merged.last == 10 else { throw DiagnosticsAcquisitionStore.Failure.inventoryChanged }
            merged.append(records[sequence]!)
        }
        if let tail {
            guard merged.isEmpty || merged.last == 10 else { throw DiagnosticsAcquisitionStore.Failure.inventoryChanged }
            merged.append(tail)
        }
        guard merged.count <= 256 * 1024 else { throw DiagnosticsAcquisitionStore.Failure.invalidManifest }
        chunks[path] = merged
    }
}

/// One failure vocabulary for journal receipts, UI and privacy-safe events,
/// including admission errors raised before a network transfer starts.
nonisolated enum DiagnosticsAcquisitionFailureReporting {
    static func code(for error: Error) -> String {
        (error as? DiagnosticsAcquisitionStore.Failure) == .storageFull ? "cache_full" : "transfer_failed"
    }

    static func status(for error: Error) -> String {
        if (error as? DiagnosticsAcquisitionStore.Failure) == .storageFull {
            return error.localizedDescription
        }
        return String(localized: "Partial evidence retained. Resume with the original device: \(error.localizedDescription)")
    }

    static func fields(for error: Error, acquisitionID: UUID?, phase: String) -> [String: String] {
        let code = code(for: error)
        var fields = ["reason": code, "code": code, "phase": phase]
        if let acquisitionID { fields["operationId"] = acquisitionID.uuidString.lowercased() }
        // Never include error descriptions, cache paths or source identities.
        return fields
    }
}

nonisolated struct DiagnosticsChunkReceipt: Codable, Equatable, Sendable {
    let bootSequence: UInt32
    let chunk: UInt32
    let bytes: Int
    let sha256: String
    var key: String { "\(bootSequence):\(chunk):\(sha256)" }
}

nonisolated struct DiagnosticsAppChunkReceipt: Codable, Equatable, Sendable {
    let path: String
    let bytes: Int
    let sha256: String

    static func validPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 &&
            UUID(uuidString: String(parts[0]))?.uuidString.lowercased() == String(parts[0]) &&
            parts[1].range(of: "^events-[0-9]{6,10}\\.jsonl$", options: .regularExpression) != nil
    }
}

nonisolated enum DiagnosticsFirmwareStorage: String, Codable, Sendable {
    case sdCard, internalFlash

    init?(backend: String?) {
        switch backend {
        case "sdmmc", "spi", "legacy_spi_migration": self = .sdCard
        case "ffat": self = .internalFlash
        default: return nil
        }
    }
}

nonisolated struct DiagnosticsFirmwareLogDates: Codable, Equatable, Sendable {
    private(set) var oldest: Date?
    private(set) var newest: Date?
    private(set) var hasUndatedEvents = false

    mutating func include(_ date: Date?) {
        guard let date else {
            hasUndatedEvents = true
            return
        }
        oldest = min(oldest ?? date, date)
        newest = max(newest ?? date, date)
    }

    mutating func merge(_ chunk: Self) {
        if let oldest = chunk.oldest { include(oldest) }
        if let newest = chunk.newest { include(newest) }
        hasUndatedEvents = hasUndatedEvents || chunk.hasUndatedEvents
    }
}

/// A collection is an immutable inventory plus mutable, replayable receipts.
/// It is intentionally outside the v1 recorder root: v1 archives remain unchanged.
nonisolated struct DiagnosticsAcquisitionManifest: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        case requested, collecting, partial, complete, cancelled

        var canResumeAutomatically: Bool {
            switch self {
            case .requested, .collecting, .partial: return true
            case .complete, .cancelled: return false
            }
        }
    }
    enum Origin: String, Codable, Sendable { case manual, postRide = "post_ride" }
    let schema: Int
    let id: UUID
    var origin: Origin? = nil
    let captureID: UUID?
    let deviceDigest: String
    let createdAt: Date
    var updatedAt: Date
    var phase: Phase
    var indexData: Data?
    var expected: [DiagnosticsChunkReceipt]
    var verified: [String]
    var failureCode: String?
    // Absent in pre-cache receipts, whose claims still need archive validation.
    var evidenceRetained: Bool? = nil
    // Absent in old receipts. These are original-capture bytes, never events
    // recorded later and relabelled to satisfy an older request.
    var appEvidence: [DiagnosticsAppChunkReceipt]? = nil
    var appSnapshotOmittedChunks: Int? = nil
    // Presentation metadata belongs to the local collection. Portable v2
    // readers require the existing closed receipt shape.
    var firmwareStorage: DiagnosticsFirmwareStorage? = nil
    var firmwareLogDates: DiagnosticsFirmwareLogDates? = nil

    var portableReceipt: Self {
        var receipt = self
        receipt.firmwareStorage = nil
        receipt.firmwareLogDates = nil
        return receipt
    }

    func canResumeAutomatically(postRideEnabled: Bool) -> Bool {
        // Persisted transport failures require an explicit retry, including
        // legacy partial receipts with no reason. A successful unrelated job
        // must not re-enable them via the coordinator's global trigger guard.
        guard phase.canResumeAutomatically,
              origin != .postRide || postRideEnabled else { return false }
        if phase == .partial { return failureCode == "ride_started" }
        return failureCode == nil
    }

    var deliveryComplete: Bool {
        indexData != nil && phase == .complete &&
            Set(verified) == Set(expected.map(\.key))
    }
}

/// Disk I/O is actor isolated, never performed on the UI executor. Only a
/// bounded, redacted device index, receipts and exact verified chunks are persisted; never transport
/// tokens, SSIDs, URLs or BLE identifiers. Atomic replacement supports process
/// recovery; physical power durability is not claimed by this store.
actor DiagnosticsAcquisitionStore {
    enum Failure: LocalizedError, Equatable {
        case invalidManifest, inventoryChanged, notFound, storageFull

        var errorDescription: String? {
            switch self {
            case .storageFull:
                return String(localized: "Diagnostics cache is full (64 MiB limit). This collection could not retain more evidence. Incomplete collections and their saved evidence were preserved.")
            case .invalidManifest: return String(localized: "Retained diagnostics evidence could not be validated.")
            case .inventoryChanged: return String(localized: "Diagnostics evidence does not match the saved collection.")
            case .notFound: return String(localized: "The saved diagnostics collection could not be found.")
            }
        }
    }
    private let root: URL
    private let maximumJobs = 20
    private let maximumManifestBytes = 256 * 1024
    private let maximumEvidenceBytes: Int
    private var evidenceRoot: URL { root.appendingPathComponent("evidence", isDirectory: true) }

    init(root: URL, maximumEvidenceBytes: Int = DiagnosticsAcquisitionEvidencePolicy.maximumBytes) {
        precondition(maximumEvidenceBytes > 0 && maximumEvidenceBytes <= DiagnosticsAcquisitionEvidencePolicy.maximumBytes)
        self.root = root
        self.maximumEvidenceBytes = maximumEvidenceBytes
    }

    private func prepare() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let values = try root.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw Failure.invalidManifest }
        #if os(iOS)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: root.path)
        #endif
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var directory = root
        try directory.setResourceValues(excluded)
    }

    private func path(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString.lowercased() + ".json")
    }

    private func validate(_ manifest: DiagnosticsAcquisitionManifest) throws {
        for receipt in manifest.appEvidence ?? [] {
            guard DiagnosticsAppChunkReceipt.validPath(receipt.path),
                  receipt.bytes > 0, receipt.bytes <= 256 * 1024,
                  receipt.sha256.count == 64,
                  receipt.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw Failure.invalidManifest
            }
        }
        guard manifest.appSnapshotOmittedChunks.map({ $0 >= 0 && manifest.appEvidence != nil }) ?? true,
              (manifest.appEvidence?.count ?? 0) <= 256,
              Set((manifest.appEvidence ?? []).map(\.path)).count == (manifest.appEvidence?.count ?? 0) else {
            throw Failure.invalidManifest
        }
        guard manifest.schema == 2,
              manifest.deviceDigest.count == 16,
              manifest.deviceDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              manifest.expected.count <= 256,
              (manifest.indexData?.count ?? 0) <= 64 * 1024,
              manifest.failureCode.map({ $0.count <= 64 && $0.utf8.allSatisfy {
                  (97...122).contains($0) || (48...57).contains($0) || $0 == 95
              } }) ?? true else { throw Failure.invalidManifest }
        var keys = Set<String>()
        var identities = Set<String>()
        for item in manifest.expected {
            guard item.bootSequence > 0, item.chunk > 0, item.bytes > 0,
                  item.bytes <= 256 * 1024, item.sha256.count == 64,
                  item.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  keys.insert(item.key).inserted,
                  identities.insert("\(item.bootSequence):\(item.chunk)").inserted
            else { throw Failure.invalidManifest }
        }
        guard Set(manifest.verified).count == manifest.verified.count,
              Set(manifest.verified).isSubset(of: keys),
              manifest.indexData != nil || manifest.expected.isEmpty,
              manifest.phase != .complete || manifest.deliveryComplete
        else { throw Failure.invalidManifest }
    }

    func load(_ id: UUID) throws -> DiagnosticsAcquisitionManifest {
        try prepare()
        let url = path(id)
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true,
              let size = values.fileSize, size <= maximumManifestBytes
        else { throw Failure.invalidManifest }
        let value = try JSONDecoder().decode(DiagnosticsAcquisitionManifest.self, from: Data(contentsOf: url))
        guard value.id == id else { throw Failure.invalidManifest }
        try validate(value)
        return value
    }

    private func save(_ value: DiagnosticsAcquisitionManifest) throws {
        try validate(value)
        try prepare()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        guard data.count <= maximumManifestBytes else { throw Failure.invalidManifest }
        try data.write(to: path(value.id), options: .atomic)
        let handle = try FileHandle(forWritingTo: path(value.id))
        defer { try? handle.close() }
        try handle.synchronize()
    }

    func deleteAll() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func manifests() throws -> [DiagnosticsAcquisitionManifest] {
        try prepare()
        let paths = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let receipts = paths.filter { $0.pathExtension == "json" }
        guard receipts.count <= maximumJobs else { throw Failure.storageFull }
        return try receipts.map { url in
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else {
                throw Failure.invalidManifest
            }
            return try load(id)
        }.sorted {
            $0.createdAt == $1.createdAt ? $0.id.uuidString < $1.id.uuidString : $0.createdAt < $1.createdAt
        }
    }

    func create(deviceDigest: String, captureID: UUID?, id: UUID = UUID(),
                origin: DiagnosticsAcquisitionManifest.Origin = .manual) throws -> DiagnosticsAcquisitionManifest {
        let now = Date()
        let value = DiagnosticsAcquisitionManifest(schema: 2, id: id, origin: origin, captureID: captureID,
            deviceDigest: deviceDigest, createdAt: now, updatedAt: now, phase: .requested,
            indexData: nil, expected: [], verified: [], failureCode: nil)
        try validate(value)
        let entries = try manifests()
        if let existing = entries.first(where: { $0.id == id }) {
            guard existing.deviceDigest == deviceDigest, existing.captureID == captureID,
                  (existing.origin ?? .manual) == origin else {
                throw Failure.inventoryChanged
            }
            return existing
        }
        if entries.count >= maximumJobs {
            // Never evict an incomplete collection to create another one.
            guard let old = entries.first(where: { $0.phase == .complete || $0.phase == .cancelled }) else {
                throw Failure.storageFull
            }
            try FileManager.default.removeItem(at: path(old.id))
        }
        try save(value)
        try pruneUnreferencedEvidence()
        return value
    }

    func inventory(_ id: UUID, deviceDigest: String, index: Data,
                   chunks: [DiagnosticsChunkReceipt],
                   firmwareStorage: DiagnosticsFirmwareStorage? = nil) throws -> DiagnosticsAcquisitionManifest {
        var value = try load(id)
        guard value.deviceDigest == deviceDigest else { throw Failure.inventoryChanged }
        if value.indexData == nil {
            value.indexData = index
            value.expected = chunks
            value.firmwareStorage = firmwareStorage
        }
        // A retry always revalidates local bytes; previous receipts alone are
        // not proof that retention or a damaged file did not remove evidence.
        value.verified = []
        value.firmwareLogDates = nil
        value.updatedAt = Date()
        value.phase = .collecting
        value.failureCode = nil
        try save(value)
        return value
    }

    /// Reserve all outstanding frozen inventories before downloading. A valid
    /// cutoff either fits as a whole or fails visibly before consuming network.
    func reserveInventory(_ id: UUID) throws {
        let value = try load(id)
        guard value.indexData != nil else { throw Failure.invalidManifest }
        var incoming: [String: Int] = [:]
        for entry in try manifests() where entry.id == id || entry.phase.canResumeAutomatically {
            for item in entry.expected {
                incoming[evidenceName(device: entry.deviceDigest, receipt: item)] = item.bytes
            }
            for item in entry.appEvidence ?? [] { incoming["app-\(item.sha256).jsonl"] = item.bytes }
        }
        try admitEvidence(incoming, protecting: id)
    }

    private func evidenceName(device: String, receipt: DiagnosticsChunkReceipt) -> String {
        "\(device)-\(receipt.bootSequence)-\(receipt.chunk)-\(receipt.sha256).jsonl"
    }

    private func prepareEvidence() throws {
        try prepare()
        try FileManager.default.createDirectory(at: evidenceRoot, withIntermediateDirectories: true)
        guard try evidenceRoot.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw Failure.invalidManifest
        }
        #if os(iOS)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: evidenceRoot.path)
        #endif
    }

    private func evidenceFiles() throws -> [URL] {
        try prepareEvidence()
        let files = try FileManager.default.contentsOfDirectory(at: evidenceRoot,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
        guard files.count <= maximumJobs * 256 else { throw Failure.storageFull }
        for file in files {
            let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            guard values.isSymbolicLink != true, values.isRegularFile == true,
                  let size = values.fileSize, size > 0, size <= 256 * 1024 else {
                throw Failure.invalidManifest
            }
        }
        return files
    }

    private func evidenceNames(_ value: DiagnosticsAcquisitionManifest) -> Set<String> {
        Set(value.expected.map { evidenceName(device: value.deviceDigest, receipt: $0) } +
            (value.appEvidence ?? []).map { "app-\($0.sha256).jsonl" })
    }

    private func pruneUnreferencedEvidence(preserving incoming: Set<String> = []) throws {
        let referenced = Set(try manifests().flatMap { evidenceNames($0) }).union(incoming)
        for file in try evidenceFiles() where !referenced.contains(file.lastPathComponent) {
            try FileManager.default.removeItem(at: file)
        }
    }

    /// Plan the entire admission before deleting anything. Count unique cached
    /// bodies, not receipt bytes: app and firmware bodies may be shared by jobs.
    /// Missing expected firmware chunks remain references but consume no bytes
    /// until downloaded. No incomplete job (or the caller) is an eviction victim.
    private func admitEvidence(_ incoming: [String: Int], protecting id: UUID) throws {
        let entries = try manifests()
        var sizes: [String: Int] = [:]
        for file in try evidenceFiles() {
            sizes[file.lastPathComponent] = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        }
        sizes.merge(incoming) { _, requested in requested }
        var references: [String: Int] = [:]
        for entry in entries {
            for name in evidenceNames(entry) { references[name, default: 0] += 1 }
        }
        // Preserve prospective references even if their last old owner is
        // evicted before the new app-evidence receipt is atomically published.
        for name in incoming.keys { references[name, default: 0] += 1 }
        for entry in entries where entry.phase.canResumeAutomatically {
            for item in entry.expected {
                sizes[evidenceName(device: entry.deviceDigest, receipt: item)] = item.bytes
            }
        }
        var bytes = 0, files = 0
        for (name, size) in sizes where references[name, default: 0] > 0 {
            bytes += size
            files += 1
        }
        var victims: [UUID] = []
        for entry in entries where entry.id != id && (entry.phase == .complete || entry.phase == .cancelled) {
            if bytes <= maximumEvidenceBytes && files <= maximumJobs * 256 { break }
            victims.append(entry.id)
            for name in evidenceNames(entry) {
                references[name, default: 0] -= 1
                if references[name] == 0, let size = sizes[name] {
                    bytes -= size
                    files -= 1
                }
            }
        }
        // Oversized requests or protected/shared bytes can make reclamation
        // impossible. Leave even terminal receipts intact in that case.
        guard bytes <= maximumEvidenceBytes, files <= maximumJobs * 256 else { throw Failure.storageFull }
        for victim in victims { try FileManager.default.removeItem(at: path(victim)) }
        // Receipt removal precedes body removal: process loss cannot leave a
        // surviving job claiming a body that this retention pass removed.
        try pruneUnreferencedEvidence(preserving: Set(incoming.keys))
    }

    /// Copy immutable, already-recorded iOS chunks into the same bounded cache
    /// as firmware evidence before allowing the collection to use the network.
    func retainAppEvidence(_ id: UUID, chunks: [String: Data], omittedCaptureChunks: Int? = nil) throws {
        var value = try load(id)
        guard value.appEvidence == nil else { return }
        guard chunks.count <= 256, chunks.values.reduce(0, { $0 + $1.count }) <= DiagnosticsAcquisitionEvidencePolicy.maximumAppBytes,
              let capture = value.captureID else {
            throw Failure.invalidManifest
        }
        var receipts: [DiagnosticsAppChunkReceipt] = []
        for (path, data) in chunks {
            guard DiagnosticsAppChunkReceipt.validPath(path), !data.isEmpty,
                  data.count <= 256 * 1024 else { throw Failure.invalidManifest }
            let lines = data.split(separator: 10, omittingEmptySubsequences: false)
            var matchesCapture = false
            for (index, line) in lines.enumerated() {
                if index == lines.count - 1, line.isEmpty, data.last == 10 { continue }
                guard !line.isEmpty, line.count <= 8 * 1024 else { throw Failure.invalidManifest }
                guard let event = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
                    // A previous process may have crashed mid-record. Preserve
                    // its exact bounded tail; export still reports degraded
                    // coverage. Only complete events establish source identity.
                    guard omittedCaptureChunks == nil, index == lines.count - 1, data.last != 10 else { throw Failure.invalidManifest }
                    continue
                }
                guard event["source"] as? String == "ios",
                      (event["processId"] as? String)?.lowercased() == path.split(separator: "/").first.map(String.init) else {
                    throw Failure.invalidManifest
                }
                if (event["captureId"] as? String)?.lowercased() == capture.uuidString.lowercased() {
                    matchesCapture = true
                } else if omittedCaptureChunks != nil {
                    throw Failure.inventoryChanged
                }
            }
            guard matchesCapture else { throw Failure.inventoryChanged }
            receipts.append(.init(path: path, bytes: data.count,
                sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()))
        }
        let incoming = Dictionary(receipts.map { ("app-\($0.sha256).jsonl", $0.bytes) },
            uniquingKeysWith: { first, _ in first })
        try admitEvidence(incoming, protecting: id)
        for receipt in receipts {
            let url = evidenceRoot.appendingPathComponent("app-\(receipt.sha256).jsonl")
            try chunks[receipt.path]!.write(to: url, options: .atomic)
            #if os(iOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
            #endif
            let handle = try FileHandle(forWritingTo: url)
            try handle.synchronize()
            try handle.close()
        }
        value.appSnapshotOmittedChunks = omittedCaptureChunks
        value.appEvidence = receipts.sorted { $0.path < $1.path }
        value.updatedAt = Date()
        try save(value)
    }

    private func matches(_ data: Data, receipt: DiagnosticsChunkReceipt) -> Bool {
        data.count == receipt.bytes &&
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == receipt.sha256
    }

    private func cached(device: String, receipt: DiagnosticsChunkReceipt) throws -> Data? {
        try prepareEvidence()
        let url = evidenceRoot.appendingPathComponent(evidenceName(device: device, receipt: receipt))
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true,
              values.fileSize == receipt.bytes else { throw Failure.invalidManifest }
        let data = try Data(contentsOf: url)
        guard matches(data, receipt: receipt) else { throw Failure.invalidManifest }
        return data
    }

    func chunkData(_ id: UUID, receipt: DiagnosticsChunkReceipt) throws -> Data? {
        let value = try load(id)
        guard value.expected.contains(receipt) else { throw Failure.inventoryChanged }
        return try cached(device: value.deviceDigest, receipt: receipt)
    }

    func verified(_ id: UUID, receipt: DiagnosticsChunkReceipt, data: Data) throws {
        var value = try load(id)
        guard value.phase == .collecting, value.expected.contains(receipt) else {
            throw Failure.inventoryChanged
        }
        guard matches(data, receipt: receipt) else { throw Failure.invalidManifest }
        // Persist exact bytes before publishing a receipt. Ordinary v1 capture
        // retention has no ownership of this bounded, deduplicated store.
        let name = evidenceName(device: value.deviceDigest, receipt: receipt)
        try admitEvidence([name: data.count], protecting: id)
        let url = evidenceRoot.appendingPathComponent(name)
        try data.write(to: url, options: .atomic)
        #if os(iOS)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
        if !value.verified.contains(receipt.key) { value.verified.append(receipt.key) }
        value.updatedAt = Date()
        try save(value)
    }

    func finish(_ id: UUID, firmwareLogDates: DiagnosticsFirmwareLogDates? = nil) throws {
        var value = try load(id)
        guard value.indexData != nil, Set(value.verified) == Set(value.expected.map(\.key)) else {
            throw Failure.inventoryChanged
        }
        for receipt in value.expected {
            guard try cached(device: value.deviceDigest, receipt: receipt) != nil else {
                throw Failure.inventoryChanged
            }
        }
        value.phase = .complete
        value.firmwareLogDates = firmwareLogDates
        value.evidenceRetained = true
        value.updatedAt = Date()
        value.failureCode = nil
        try save(value)
    }

    /// Actor-isolated immutable Data prevents eviction racing recorder snapshot
    /// creation. At most 64 MiB; every returned chunk is rehashed on export.
    func exportSnapshot(acquisitionID: UUID? = nil) throws -> (manifests: [DiagnosticsAcquisitionManifest], chunks: [String: Data], appChunks: [String: Data]) {
        let entries = try manifests().filter { acquisitionID == nil || $0.id == acquisitionID }
        if acquisitionID != nil && entries.isEmpty { throw Failure.notFound }
        var chunks: [String: Data] = [:]
        var appChunks: [String: Data] = [:]
        var wholeChunks = Set<String>()
        var bytes = 0
        for value in entries {
            for receipt in value.appEvidence ?? [] {
                let url = evidenceRoot.appendingPathComponent("app-\(receipt.sha256).jsonl")
                let attributes = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
                guard attributes.isSymbolicLink != true, attributes.isRegularFile == true,
                      attributes.fileSize == receipt.bytes else { throw Failure.invalidManifest }
                let data = try Data(contentsOf: url)
                guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == receipt.sha256 else {
                    throw Failure.invalidManifest
                }
                let previousSize = appChunks[receipt.path]?.count ?? 0
                let existing = appChunks[receipt.path]
                try DiagnosticsAppSnapshot.merge(data, at: receipt.path, into: &appChunks)
                let merged = appChunks[receipt.path]
                // A whole-file receipt must still verify against the aggregate
                // archive, including any original bytes from a crashed writer.
                if wholeChunks.contains(receipt.path), merged != existing { throw Failure.inventoryChanged }
                if value.appSnapshotOmittedChunks == nil {
                    guard merged == data else { throw Failure.inventoryChanged }
                    wholeChunks.insert(receipt.path)
                }
                bytes += (merged?.count ?? 0) - previousSize
                guard bytes <= maximumEvidenceBytes else { throw Failure.storageFull }
            }
            for receipt in value.expected where value.verified.contains(receipt.key) {
                guard let data = try cached(device: value.deviceDigest, receipt: receipt) else {
                    if value.evidenceRetained == true { throw Failure.invalidManifest }
                    continue // Legacy receipt: the v1 recorder may still contain it.
                }
                let name = String(format: "events-%06u-%@.jsonl", receipt.chunk, String(receipt.sha256.prefix(16)))
                let relative = "\(value.deviceDigest)/\(receipt.bootSequence)/\(name)"
                if let existing = chunks[relative] {
                    guard existing == data else { throw Failure.inventoryChanged }
                } else {
                    bytes += data.count
                    guard bytes <= maximumEvidenceBytes else { throw Failure.storageFull }
                    chunks[relative] = data
                }
            }
        }
        return (entries, chunks, appChunks)
    }

    func interrupt(_ id: UUID, cancelled: Bool = false, code: String = "interrupted") throws {
        var value = try load(id)
        // Complete delivery is independent of a subsequent transport-cleanup
        // error; do not erase already established delivery evidence.
        if value.deliveryComplete { return }
        value.phase = cancelled ? .cancelled : .partial
        value.updatedAt = Date()
        value.failureCode = code
        try save(value)
    }
}

/// A ride can span several authenticated capture/device contexts whose
/// identities exist only in memory until journaled. Journal each one
/// independently: a full cache or job journal for one context must not drop
/// the others. A failed request keeps its failure code for manual retry.
nonisolated enum DiagnosticsPostRideJournal {
    struct Request: Equatable, Sendable {
        let id: UUID
        let captureID: UUID
        let deviceDigest: String
    }
    struct Failure {
        let requestID: UUID? // Nil when the request itself was not journaled.
        let error: Error
    }

    /// Throws only when a failed request cannot be marked interrupted: the
    /// journal is not writable, so completeness is unknown.
    @MainActor
    static func enqueue(_ requests: [Request], store: DiagnosticsAcquisitionStore,
                        appEvidence: ((UUID) async throws -> DiagnosticsAppSnapshot)?) async throws
        -> (queued: Int, failures: [Failure]) {
        var queued = 0
        var failures: [Failure] = []
        for request in requests {
            var savedRequestID: UUID?
            do {
                _ = try await store.create(deviceDigest: request.deviceDigest,
                    captureID: request.captureID, id: request.id, origin: .postRide)
                savedRequestID = request.id
                if let appEvidence {
                    let snapshot = try await appEvidence(request.captureID)
                    try await store.retainAppEvidence(request.id, chunks: snapshot.chunks,
                                                      omittedCaptureChunks: snapshot.omittedCaptureChunks)
                }
                queued += 1
            } catch {
                if let savedRequestID {
                    try await store.interrupt(savedRequestID,
                        code: DiagnosticsAcquisitionFailureReporting.code(for: error))
                }
                failures.append(Failure(requestID: savedRequestID, error: error))
            }
        }
        return (queued, failures)
    }
}
