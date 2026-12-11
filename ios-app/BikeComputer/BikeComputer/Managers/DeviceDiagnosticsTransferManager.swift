//
//  DeviceDiagnosticsTransferManager.swift
//  BikeComputer
//

import CryptoKit
import CoreFoundation
import Foundation

struct DeviceDiagnosticsIndex: Codable {
    let schema: Int
    let source: String
    let bootSequence: UInt32
    let activeChunk: UInt32
    let stats: DeviceDiagnosticsStats
    let chunks: [DeviceDiagnosticsChunk]
}

struct DeviceDiagnosticsStats: Codable {
    let enqueued: UInt32
    let written: UInt32
    let dropped: UInt32
    let storageErrors: UInt32
}

struct DeviceDiagnosticsChunk: Codable, Identifiable {
    let bootSequence: UInt32
    let chunk: UInt32
    let bytes: Int
    let sha256: String

    var id: String { "\(bootSequence)-\(chunk)-\(sha256)" }
}

enum DeviceDiagnosticsTransferError: LocalizedError {
    case deviceIdentityUnavailable
    case invalidIndex
    case requestFailed(Int)
    case deviceRejected(code: String, message: String)
    case transportInterrupted(receivedBytes: Int, expectedBytes: Int64, code: Int)
    case oversizedChunk
    case hashMismatch
    case malformedChunk

    var errorDescription: String? {
        switch self {
        case .deviceIdentityUnavailable:
            return String(localized: "The connected Bicino's identity is unavailable.")
        case .invalidIndex:
            return String(localized: "The device returned an invalid diagnostics index.")
        case .requestFailed(let status):
            return String(localized: "The device diagnostics request failed (HTTP \(status)).")
        case .deviceRejected(let code, let message):
            return DeviceDiagnosticsRejectionPolicy.message(
                code: code,
                fallback: message
            )
        case .transportInterrupted(let receivedBytes, let expectedBytes, let code):
            return String(localized: "The device diagnostics connection ended after \(receivedBytes) of \(Int(expectedBytes)) bytes (network error \(code)).")
        case .oversizedChunk:
            return String(localized: "The device diagnostics chunk exceeded the safety limit.")
        case .hashMismatch:
            return String(localized: "A device diagnostics chunk failed its integrity check.")
        case .malformedChunk:
            return String(localized: "A device diagnostics chunk contained malformed evidence.")
        }
    }
}

/// Performs bounded response-body collection away from the main actor. The
/// diagnostics manager owns UI/session state on MainActor, but a complete
/// recorder pull can contain tens of millions of bytes and must not monopolize
/// UI scheduling while enforcing the streaming byte limit.
nonisolated private enum DeviceDiagnosticsHTTPClient {
    private struct ErrorEnvelope: Decodable {
        struct Detail: Decodable {
            let code: String
            let message: String
        }

        let ok: Bool
        let error: Detail
    }

    static func request(
        _ request: URLRequest,
        transferSession: DeviceTransferSession,
        configuration: URLSessionConfiguration,
        maximumBytes: Int
    ) async throws -> Data {
        guard let urlSession = DeviceTransferPinnedSessionFactory.make(
            configuration: configuration,
            baseURL: transferSession.baseURL,
            certificateSHA256: transferSession.tlsCertificateSHA256
        ) else {
            throw DeviceTransferSecurityError.secureTransferRequired
        }
        defer { urlSession.invalidateAndCancel() }
        let (bytes, response) = try await urlSession.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        let expectedLength = response.expectedContentLength
        guard expectedLength < 0 || expectedLength <= Int64(maximumBytes) else {
            throw DeviceDiagnosticsTransferError.oversizedChunk
        }
        var data = Data()
        if expectedLength > 0 {
            data.reserveCapacity(Int(expectedLength))
        }
        do {
            for try await byte in bytes {
                guard data.count < maximumBytes else {
                    throw DeviceDiagnosticsTransferError.oversizedChunk
                }
                data.append(byte)
            }
        } catch let error as DeviceDiagnosticsTransferError {
            throw error
        } catch {
            throw DeviceDiagnosticsTransferError.transportInterrupted(
                receivedBytes: data.count,
                expectedBytes: expectedLength,
                code: (error as NSError).code
            )
        }
        guard 200..<300 ~= status else {
            if let envelope = try? JSONDecoder().decode(
                ErrorEnvelope.self,
                from: data
            ), !envelope.ok, !envelope.error.code.isEmpty {
                throw DeviceDiagnosticsTransferError.deviceRejected(
                    code: envelope.error.code,
                    message: envelope.error.message
                )
            }
            throw DeviceDiagnosticsTransferError.requestFailed(status)
        }
        return data
    }
}

@MainActor
protocol DeviceDiagnosticsSessionControlling: AnyObject {
    var diagnosticsRecorder: (any RideDiagnosticsEventSink)? { get set }

    func enterDiagnostics(
        bleManager: BLEManager,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> DeviceTransferSession

    func exitDiagnostics(bleManager: BLEManager) async throws
}

extension DeviceTransferManager: DeviceDiagnosticsSessionControlling {}

nonisolated struct DiagnosticsFirmwareLiveTail: Sendable {
    let bootSequence: UInt32
    let nextSequence: UInt32
    let bytes: Data
}

@MainActor
final class DeviceDiagnosticsTransferManager {
    private let transferManager: any DeviceDiagnosticsSessionControlling
    private let sessionConfiguration: () -> URLSessionConfiguration
    private let maximumChunkBytes = 256 * 1024
    private let maximumIndexBytes = 64 * 1024

    private struct JSONLValidation: Sendable {
        let firstSequence: UInt64
        let lastSequence: UInt64
        let bootSequence: UInt32
        let firmwareFingerprint: String
        let truncatedTail: Bool
        let logDates: DiagnosticsFirmwareLogDates
    }

    private struct ChunkInspection: Sendable {
        let bytes: Int
        let sha256: String
        let validation: JSONLValidation?
    }

    init(
        transferManager: (any DeviceDiagnosticsSessionControlling)? = nil,
        sessionConfiguration: @escaping () -> URLSessionConfiguration = {
            .ephemeral
        }
    ) {
        self.transferManager = transferManager ?? DeviceTransferManager()
        self.sessionConfiguration = sessionConfiguration
    }

    func downloadDeviceLogs(
        bleManager: BLEManager,
        recorder: RideDiagnosticsRecorder,
        acquisitionStore: DiagnosticsAcquisitionStore? = nil,
        acquisitionID: UUID? = nil,
        status: @escaping @MainActor (String) -> Void
    ) async throws -> Int {
        guard let deviceID = bleManager.connectedDeviceID else {
            throw DeviceDiagnosticsTransferError.deviceIdentityUnavailable
        }
        let deviceDigest = recorder.deviceDigest(for: deviceID)
        transferManager.diagnosticsRecorder = recorder
        recorder.record(
            category: .transfer,
            event: "diagnostics_download_started",
            fields: ["mode": DeviceTransferSession.Mode.diagnostics.rawValue]
        )
        var openedSession: DeviceTransferSession?
        do {
            let session = try await transferManager.enterDiagnostics(
                bleManager: bleManager,
                status: status
            )
            openedSession = session
            status(String(localized: "reading device diagnostics index"))
            let freshIndexData = try await request(
                session: session,
                path: "device-diagnostics/v1/index",
                method: "GET",
                maximumBytes: maximumIndexBytes,
                timeoutInterval: 300
            )
            let freshIndex = try decodeIndex(freshIndexData)
            var indexData = freshIndexData
            if let acquisitionStore, let acquisitionID {
                let manifest = try await acquisitionStore.inventory(
                    acquisitionID,
                    deviceDigest: deviceDigest,
                    index: freshIndexData,
                    chunks: freshIndex.chunks.map {
                        DiagnosticsChunkReceipt(bootSequence: $0.bootSequence,
                            chunk: $0.chunk, bytes: $0.bytes, sha256: $0.sha256.lowercased())
                    },
                    firmwareStorage: DiagnosticsFirmwareStorage(backend: session.diagnosticsStorageBackend)
                )
                guard let frozenIndex = manifest.indexData else {
                    throw DeviceDiagnosticsTransferError.invalidIndex
                }
                indexData = frozenIndex
            }
            let index = try decodeIndex(indexData)
            if let acquisitionStore, let acquisitionID {
                try await acquisitionStore.reserveInventory(acquisitionID)
            }
            // Persist the original cutoff before receiving any chunk. A failed
            // transfer must leave the expected inventory, not just orphan bytes.
            if acquisitionStore == nil {
                try await recorder.importDeviceRecorderHealthAsync(
                    deviceDigest: deviceDigest,
                    bootSequence: index.bootSequence,
                    data: indexData,
                    enforceRetention: false
                )
            }
            var imported = 0
            var previousSequenceByBoot: [UInt32: UInt64] = [:]
            var firmwareFingerprintByBoot: [UInt32: String] = [:]
            var bootsWithTruncatedTail: Set<UInt32> = []
            var firmwareLogDates = DiagnosticsFirmwareLogDates()
            let chunks = index.chunks.sorted {
                ($0.bootSequence, $0.chunk) < ($1.bootSequence, $1.chunk)
            }
            for (offset, chunk) in chunks.enumerated() {
                try Task.checkCancellation()
                guard chunk.bytes > 0, chunk.bytes <= maximumChunkBytes,
                      chunk.bootSequence > 0,
                      chunk.bootSequence <= index.bootSequence,
                      chunk.chunk > 0,
                      chunk.sha256.count == 64,
                      chunk.sha256.allSatisfy({ $0.isHexDigit }) else {
                    throw DeviceDiagnosticsTransferError.invalidIndex
                }
                let receipt = DiagnosticsChunkReceipt(bootSequence: chunk.bootSequence,
                    chunk: chunk.chunk, bytes: chunk.bytes, sha256: chunk.sha256.lowercased())
                var cached: Data?
                if let acquisitionStore, let acquisitionID {
                    cached = try await acquisitionStore.chunkData(acquisitionID, receipt: receipt)
                }
                if cached == nil { cached = await recorder.importedDeviceChunkDataAsync(
                    deviceDigest: deviceDigest,
                    bootSequence: chunk.bootSequence,
                    chunk: chunk.chunk,
                    sha256: chunk.sha256
                ) }
                let cachedInspection: ChunkInspection? = if let cached {
                    await Self.inspectChunkOffMain(cached)
                } else {
                    nil
                }
                let existing: Data? = if let cached, let cachedInspection,
                                         cachedInspection.bytes == chunk.bytes,
                                         cachedInspection.sha256 == chunk.sha256.lowercased(),
                                         cachedInspection.validation != nil {
                    cached
                } else {
                    nil
                }
                let data: Data
                if let existing {
                    data = existing
                } else {
                    guard freshIndex.chunks.contains(where: {
                        $0.bootSequence == chunk.bootSequence && $0.chunk == chunk.chunk &&
                        $0.bytes == chunk.bytes && $0.sha256.lowercased() == chunk.sha256.lowercased()
                    }) else {
                        throw DeviceDiagnosticsTransferError.deviceRejected(
                            code: "retention_expired", message: String(localized: "A required diagnostic chunk is no longer on the device. Export the partial evidence before starting a new collection."))
                    }
                    status(String(localized: "downloading device chunk \(offset + 1) of \(chunks.count)"))
                    data = try await request(
                        session: session,
                        path: "device-diagnostics/v1/chunks/\(chunk.bootSequence)/\(chunk.chunk)",
                        method: "GET",
                        maximumBytes: maximumChunkBytes
                    )
                }
                let inspection: ChunkInspection
                if existing != nil, let cachedInspection {
                    inspection = cachedInspection
                } else {
                    inspection = await Self.inspectChunkOffMain(data)
                }
                guard inspection.bytes == chunk.bytes,
                      inspection.bytes <= maximumChunkBytes else {
                    throw DeviceDiagnosticsTransferError.oversizedChunk
                }
                guard inspection.sha256 == chunk.sha256.lowercased() else {
                    throw DeviceDiagnosticsTransferError.hashMismatch
                }
                guard let validation = inspection.validation else {
                    throw DeviceDiagnosticsTransferError.malformedChunk
                }
                guard Self.advanceSequence(
                    validation,
                    bootSequence: chunk.bootSequence,
                    previousSequenceByBoot: &previousSequenceByBoot,
                    firmwareFingerprintByBoot: &firmwareFingerprintByBoot,
                    bootsWithTruncatedTail: &bootsWithTruncatedTail
                ) else {
                    throw DeviceDiagnosticsTransferError.malformedChunk
                }
                if existing == nil && acquisitionStore == nil {
                    _ = try await recorder.importDeviceChunkAsync(
                        deviceDigest: deviceDigest,
                        bootSequence: chunk.bootSequence,
                        chunk: chunk.chunk,
                        data: data,
                        sha256: chunk.sha256,
                        enforceRetention: false
                    )
                }
                if existing == nil { imported += 1 }
                if let acquisitionStore, let acquisitionID {
                    try await acquisitionStore.verified(acquisitionID,
                        receipt: receipt, data: data)
                    firmwareLogDates.merge(validation.logDates)
                }
            }
            if let acquisitionStore, let acquisitionID {
                try await acquisitionStore.finish(acquisitionID, firmwareLogDates: firmwareLogDates)
            }
            try await recorder.enforceRetentionAsync()

            status(String(localized: "closing device diagnostics session"))
            try await closeSession(session, bleManager: bleManager)
            recorder.record(
                category: .transfer,
                event: "diagnostics_download_completed",
                fields: [
                    "mode": DeviceTransferSession.Mode.diagnostics.rawValue,
                    "importedCount": String(imported),
                ]
            )
            return imported
        } catch {
            try? await recorder.enforceRetentionAsync()
            // Cancellation propagates into the caller task, and Task.sleep in
            // the BLE exit handshake would then fail immediately. Start an
            // unstructured MainActor task (which does not inherit cancellation)
            // and await it so network restoration and device revocation get a
            // deterministic bounded cleanup attempt before we rethrow.
            if let openedSession {
                let cleanup = Task { @MainActor [weak self] in
                    guard let self else { return }
                    try? await self.closeSession(
                        openedSession,
                        bleManager: bleManager
                    )
                }
                await cleanup.value
            }
            let failure = Self.failureFields(
                error,
                enteredSession: openedSession != nil
            )
            recorder.record(
                level: .warning,
                category: .transfer,
                event: "diagnostics_download_failed",
                fields: failure
            )
            throw error
        }
    }

    private static func failureFields(
        _ error: Error,
        enteredSession: Bool
    ) -> [String: String] {
        var code = "unknown"
        if let rejection = error as? RemoteDeviceDebugError {
            code = rejection.diagnosticCode
        } else if let transfer = error as? DeviceDiagnosticsTransferError {
            switch transfer {
            case .deviceIdentityUnavailable: code = "device_identity_unavailable"
            case .invalidIndex: code = "invalid_index"
            case .requestFailed(let status): code = "http_\(status)"
            case .deviceRejected(let rejectedCode, _): code = rejectedCode
            case .transportInterrupted(_, _, let networkCode):
                code = "network_\(networkCode)"
            case .oversizedChunk: code = "oversized_chunk"
            case .hashMismatch: code = "hash_mismatch"
            case .malformedChunk: code = "malformed_chunk"
            }
        } else if error is CancellationError {
            code = "cancelled"
        } else if (error as? DiagnosticsAcquisitionStore.Failure) == .storageFull {
            code = DiagnosticsAcquisitionFailureReporting.code(for: error)
        }
        return [
            "reason": code == "cache_full" ? code : (enteredSession ? "transfer_failed" : "entry_failed"),
            "code": code,
            "mode": DeviceTransferSession.Mode.diagnostics.rawValue,
        ]
    }

    private func closeSession(
        _ session: DeviceTransferSession,
        bleManager: BLEManager
    ) async throws {
        _ = try? await request(
            session: session,
            path: "device-diagnostics/v1/session/exit",
            method: "POST",
            maximumBytes: 4 * 1024
        )
        try await transferManager.exitDiagnostics(bleManager: bleManager)
    }

    private func decodeIndex(_ data: Data) throws -> DeviceDiagnosticsIndex {
        guard Self.hasExactIndexShape(data),
              let index = try? JSONDecoder().decode(DeviceDiagnosticsIndex.self, from: data),
              index.schema == 1,
              index.source == "firmware",
              index.bootSequence > 0,
              index.activeChunk > 0,
              index.chunks.count <= 256 else {
            throw DeviceDiagnosticsTransferError.invalidIndex
        }
        var chunkKeys: Set<String> = []
        for chunk in index.chunks {
            let key = "\(chunk.bootSequence)-\(chunk.chunk)"
            guard chunk.bytes > 0,
                  chunk.bytes <= maximumChunkBytes,
                  chunk.bootSequence > 0,
                  chunk.bootSequence <= index.bootSequence,
                  chunk.chunk > 0,
                  chunk.sha256.count == 64,
                  chunk.sha256.allSatisfy({ $0.isHexDigit }),
                  (chunk.bootSequence < index.bootSequence ||
                    chunk.chunk < index.activeChunk),
                  chunkKeys.insert(key).inserted else {
                throw DeviceDiagnosticsTransferError.invalidIndex
            }
        }
        return index
    }

    private static func hasExactIndexShape(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              Set(object.keys) == Set([
                "schema", "source", "bootSequence", "activeChunk", "stats",
                "chunks",
              ]),
              let stats = object["stats"] as? [String: Any],
              Set(stats.keys) == Set([
                "enqueued", "written", "dropped", "storageErrors",
              ]),
              let chunks = object["chunks"] as? [[String: Any]],
              chunks.allSatisfy({
                Set($0.keys) == Set([
                    "bootSequence", "chunk", "bytes", "sha256",
                ])
              }) else {
            return false
        }
        return true
    }

    private func request(
        session: DeviceTransferSession,
        path: String,
        method: String,
        maximumBytes: Int,
        timeoutInterval: TimeInterval = 30
    ) async throws -> Data {
        let url = session.baseURL.appendingPathComponent(path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = timeoutInterval
        if let token = session.sessionToken {
            request.setValue(token, forHTTPHeaderField: "X-BikeComputer-Transfer-Token")
        }
        if method == "POST" {
            request.setValue("0", forHTTPHeaderField: "Content-Length")
        }
        let configuration = sessionConfiguration()
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        configuration.allowsCellularAccess = false
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = timeoutInterval
        configuration.timeoutIntervalForResource = timeoutInterval
        return try await DeviceDiagnosticsHTTPClient.request(
            request,
            transferSession: session,
            configuration: configuration,
            maximumBytes: maximumBytes
        )
    }

#if HOST_TESTING
    func requestForTesting(
        session: DeviceTransferSession,
        path: String,
        maximumBytes: Int,
        timeoutInterval: TimeInterval = 30
    ) async throws -> Data {
        try await request(
            session: session,
            path: path,
            method: "GET",
            maximumBytes: maximumBytes,
            timeoutInterval: timeoutInterval
        )
    }

    static func indexShapeIsValidForTesting(_ data: Data) -> Bool {
        hasExactIndexShape(data)
    }

    static func validateJSONLForTesting(
        _ data: Data
    ) -> (first: UInt64, last: UInt64, dates: DiagnosticsFirmwareLogDates)? {
        guard let result = validateJSONL(data) else { return nil }
        return (result.firstSequence, result.lastSequence, result.logDates)
    }

    static func cachedChunkIsReusableForTesting(
        _ data: Data?,
        expectedBytes: Int,
        expectedSHA256: String
    ) -> Bool {
        reusableCachedChunk(
            data,
            expectedBytes: expectedBytes,
            expectedSHA256: expectedSHA256
        ) != nil
    }

    static func streamsAreOrderedForTesting(
        _ streams: [(bootSequence: UInt32, data: Data)]
    ) -> Bool {
        var previous: [UInt32: UInt64] = [:]
        var fingerprints: [UInt32: String] = [:]
        var truncated: Set<UInt32> = []
        for stream in streams {
            guard let validation = validateJSONL(stream.data),
                  advanceSequence(
                    validation,
                    bootSequence: stream.bootSequence,
                    previousSequenceByBoot: &previous,
                    firmwareFingerprintByBoot: &fingerprints,
                    bootsWithTruncatedTail: &truncated
                  ) else { return false }
        }
        return true
    }
#endif

    private nonisolated static func inspectChunkOffMain(
        _ data: Data
    ) async -> ChunkInspection {
        await Task.detached(priority: .userInitiated) {
            ChunkInspection(
                bytes: data.count,
                sha256: sha256(data),
                validation: validateJSONL(data)
            )
        }.value
    }

    private nonisolated static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func reusableCachedChunk(
        _ data: Data?,
        expectedBytes: Int,
        expectedSHA256: String
    ) -> Data? {
        guard let data,
              data.count == expectedBytes,
              sha256(data) == expectedSHA256.lowercased(),
              validateJSONL(data) != nil else { return nil }
        return data
    }

    private static func advanceSequence(
        _ validation: JSONLValidation,
        bootSequence: UInt32,
        previousSequenceByBoot: inout [UInt32: UInt64],
        firmwareFingerprintByBoot: inout [UInt32: String],
        bootsWithTruncatedTail: inout Set<UInt32>
    ) -> Bool {
        guard validation.bootSequence == bootSequence,
              !bootsWithTruncatedTail.contains(bootSequence) else {
            return false
        }
        if let expectedFingerprint = firmwareFingerprintByBoot[bootSequence],
           validation.firmwareFingerprint != expectedFingerprint {
            return false
        }
        if let previous = previousSequenceByBoot[bootSequence],
           validation.firstSequence <= previous {
            return false
        }
        previousSequenceByBoot[bootSequence] = validation.lastSequence
        firmwareFingerprintByBoot[bootSequence] =
            validation.firmwareFingerprint
        if validation.truncatedTail {
            bootsWithTruncatedTail.insert(bootSequence)
        }
        return true
    }

    nonisolated static func validatedLiveTail(_ object: [String: Any]) -> DiagnosticsFirmwareLiveTail? {
        guard Set(object.keys) == Set(["schema", "available", "bootSequence", "firstSequence",
            "lastSequence", "nextSequence", "gap", "more", "durability", "events"]),
            !isJSONBoolean(object["schema"]), object["schema"] as? Int == 2,
            isJSONBoolean(object["available"]), object["available"] as? Bool == true,
            isJSONBoolean(object["gap"]), isJSONBoolean(object["more"]),
            object["durability"] as? String == "enqueued_not_durable",
            let events = object["events"] as? [[String: Any]], events.count <= 2,
            let bytes = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
            bytes.count <= 4096 else { return nil }
        var numbers: [String: UInt32] = [:]
        for name in ["bootSequence", "firstSequence", "lastSequence", "nextSequence"] {
            guard !isJSONBoolean(object[name]), let number = object[name] as? Int,
                  let bounded = UInt32(exactly: number) else { return nil }
            numbers[name] = bounded
        }
        guard let boot = numbers["bootSequence"], boot > 0,
              let next = numbers["nextSequence"], let first = numbers["firstSequence"],
              let last = numbers["lastSequence"], first <= last else { return nil }
        if !events.isEmpty {
            var jsonl = Data()
            for event in events {
                guard let line = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]) else { return nil }
                jsonl.append(line); jsonl.append(0x0a)
            }
            guard let validation = validateJSONL(jsonl), validation.bootSequence == boot,
                  validation.firstSequence >= first, validation.lastSequence <= last,
                  validation.lastSequence == next else { return nil }
        }
        return DiagnosticsFirmwareLiveTail(bootSequence: boot, nextSequence: next, bytes: bytes)
    }

    private nonisolated static func validateJSONL(
        _ data: Data
    ) -> JSONLValidation? {
        guard data.count <= 256 * 1024 else { return nil }
        let fractionalTimeFormatter = ISO8601DateFormatter()
        fractionalTimeFormatter.formatOptions = [
            .withInternetDateTime, .withFractionalSeconds,
        ]
        let secondTimeFormatter = ISO8601DateFormatter()
        secondTimeFormatter.formatOptions = [.withInternetDateTime]
        var lines = data.split(
            separator: 0x0a,
            omittingEmptySubsequences: false
        )
        if data.last == 0x0a, lines.last?.isEmpty == true {
            lines.removeLast()
        }
        var truncatedTail = false
        guard !lines.isEmpty else { return nil }
        if data.last != 0x0a,
           let last = lines.last,
           (try? JSONSerialization.jsonObject(with: Data(last))) == nil {
            // A reset can leave only the final JSONL record incomplete. The
            // closed chunk is still useful; middle-line corruption remains a
            // hard failure below.
            lines.removeLast()
            truncatedTail = true
        }
        guard !lines.isEmpty else { return nil }
        var previousSequence: UInt64?
        var firstSequence: UInt64?
        var streamBootSequence: UInt32?
        var streamFirmwareFingerprint: String?
        var logDates = DiagnosticsFirmwareLogDates()
        for rawLine in lines {
            guard !rawLine.isEmpty,
                  rawLine.count <= 8 * 1024,
                  let object = try? JSONSerialization.jsonObject(
                    with: Data(rawLine)
                  ) as? [String: Any],
                  Set(object.keys).isSubset(of: Set([
                    "schema", "source", "sequence", "level", "category",
                    "event", "wallTime", "uptimeMs", "processId",
                    "captureId", "fields",
                  ])),
                  !isJSONBoolean(object["schema"]),
                  object["schema"] as? Int == 1,
                  object["source"] as? String == "firmware",
                  DiagnosticsSchema.levels.contains(
                    object["level"] as? String ?? ""
                  ),
                  DiagnosticsSchema.domains.contains(
                    object["category"] as? String ?? ""
                  ),
                  let eventName = object["event"] as? String,
                  !eventName.isEmpty,
                  eventName.count <= 64,
                  let sequenceValue = object["sequence"] as? Int,
                  !isJSONBoolean(object["sequence"]),
                  sequenceValue >= 0 else {
                return nil
            }
            if let wallTime = object["wallTime"] {
                guard let value = wallTime as? String,
                      let date = fractionalTimeFormatter.date(from: value) ??
                        secondTimeFormatter.date(from: value) else {
                    return nil
                }
                logDates.include(date)
            } else {
                logDates.include(nil)
            }
            if let uptime = object["uptimeMs"] {
                guard !isJSONBoolean(uptime),
                      let value = uptime as? Int,
                      value >= 0 else { return nil }
            }
            for key in ["processId", "captureId"] {
                if let identifier = object[key] {
                    guard let value = identifier as? String,
                          isCanonicalUUID(value) else { return nil }
                }
            }
            guard let fields = object["fields"] as? [String: Any],
                  isPrivacySafe(fields),
                  let bootValue = fields["bootSequence"] as? Int,
                  !isJSONBoolean(fields["bootSequence"]),
                  let eventBootSequence = UInt32(exactly: bootValue),
                  eventBootSequence > 0,
                  let fingerprint = fields["firmwareFingerprint"] as? String,
                  fingerprint.utf8.count == 8,
                  fingerprint.allSatisfy(\.isHexDigit) else { return nil }
            let normalizedFingerprint = fingerprint.lowercased()
            if let streamBootSequence {
                guard eventBootSequence == streamBootSequence else { return nil }
            } else {
                streamBootSequence = eventBootSequence
            }
            if let streamFirmwareFingerprint {
                guard normalizedFingerprint == streamFirmwareFingerprint else {
                    return nil
                }
            } else {
                streamFirmwareFingerprint = normalizedFingerprint
            }
            let sequence = UInt64(sequenceValue)
            if let previousSequence, sequence <= previousSequence {
                return nil
            }
            if firstSequence == nil { firstSequence = sequence }
            previousSequence = sequence
        }
        guard let firstSequence, let previousSequence,
              let streamBootSequence,
              let streamFirmwareFingerprint else { return nil }
        return JSONLValidation(
            firstSequence: firstSequence,
            lastSequence: previousSequence,
            bootSequence: streamBootSequence,
            firmwareFingerprint: streamFirmwareFingerprint,
            truncatedTail: truncatedTail,
            logDates: logDates
        )
    }

    private nonisolated static func isCanonicalUUID(_ value: String) -> Bool {
        guard value.utf8.count == 36,
              let uuid = UUID(uuidString: value) else { return false }
        return uuid.uuidString.lowercased() == value.lowercased()
    }

    private nonisolated static func isJSONBoolean(_ value: Any?) -> Bool {
        guard let value else { return false }
        return CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
    }

    private nonisolated static func isPrivacySafe(_ value: Any) -> Bool {
        let forbidden = [
            "latitude", "longitude", "coordinate", "address", "instruction",
            "destination", "password", "passphrase", "secret", "apikey",
            "api_key", "credential", "token", "ownerkey",
            "healthkit", "heartrate", "heart_rate", "rawimu", "raw_imu",
            "payload",
        ]
        if let dictionary = value as? [String: Any] {
            guard dictionary.count <= 32 else { return false }
            for (key, child) in dictionary {
                let normalized = key.replacingOccurrences(of: "-", with: "_")
                    .lowercased()
                guard RideDiagnosticsFieldPolicy.isAllowed(key),
                      !(child is [String: Any]),
                      !(child is [Any]),
                      !forbidden.contains(where: { normalized.contains($0) }),
                      isFirmwareFieldTypeValid(key: key, value: child),
                      isPrivacySafe(child) else { return false }
            }
            return true
        }
        if let array = value as? [Any] {
            return array.count <= 32 && array.allSatisfy(isPrivacySafe)
        }
        if let string = value as? String {
            let normalized = string.lowercased()
            return !normalized.contains("bearer ") &&
                !normalized.contains("x-bikecomputer-transfer-token") &&
                string.utf8.count <= 256
        }
        return value is NSNumber || value is NSNull
    }

    private nonisolated static func isFirmwareFieldTypeValid(
        key: String,
        value: Any
    ) -> Bool {
        RideDiagnosticsFieldPolicy.isFirmwareFieldTypeValid(
            key: key,
            value: value
        )
    }
}
