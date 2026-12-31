import Foundation
import CoreLocation
import CoreBluetooth
import CryptoKit
import MapKit
#if os(iOS)
import NetworkExtension
#endif

private extension Data {
    init?(hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        self.init(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            append(byte)
            index = next
        }
    }
}

private final class MapLibraryCommandTestBLEManager: BLEManager {
    var epoch: UInt64 = 1
    var commandID = ""
    var commandIsValid: (() -> Bool)?
    var failWrite: (() -> Void)?
    var finishWrite: (() -> Void)?
    var onQueue: (() -> Void)?
    var onStatus: (() -> Void)?
    var statusRequests = 0
    var acceptsCommand = true

    override var activeDeviceID: String? {
        get { "map-library-test-bike" }
        set {}
    }
    override var transferConnectionEpoch: UInt64 { epoch }
    override func centralManagerDidUpdateState(_ central: CBCentralManager) {}
    override func requestDeviceMapLibrary(
        _ action: String = "refresh", map: DeviceInstalledMap? = nil,
        requestID: String? = nil, isStillValid: (() -> Bool)? = nil,
        onWriteFailure: (() -> Void)? = nil, onWriteSuccess: (() -> Void)? = nil
    ) -> Bool {
        commandID = requestID ?? ""
        commandIsValid = isStillValid
        failWrite = onWriteFailure
        finishWrite = onWriteSuccess
        onQueue?()
        return acceptsCommand
    }
    override func requestMapTransferStatus() -> Bool {
        statusRequests += 1
        onStatus?()
        return true
    }
    func publish(maps: [DeviceInstalledMap], selected: String,
                 command: String, busy: Bool = false, error: String? = nil) {
        let library = DeviceMapLibrary(schemaVersion: 1, known: true,
            automatic: false, busy: busy, revision: UInt32(statusRequests + 1),
            error: "", selectedSessionID: selected, maps: maps,
            commandID: command, commandError: error)
        applyAuthenticatedMapTransferStatus(MapTransferDeviceStatus(
            mapLibrary: library, hasMapLibrary: true, enabled: false,
            activeMapId: maps.first?.mapID, activeSessionId: selected,
            activation: nil, protocols: nil, streamFormatVersions: nil,
            streamTrust: nil, firmwareVersion: nil, firmwareBuild: nil, firmwareGitSha: nil))
    }
}

private final class MapOperationRecoveryTestBLEManager: BLEManager {
    var recoveryDeviceID: String?
    var recoveryEpoch: UInt64 = 0
    var requestedOperationIDs: [String] = []
    var mapStatusRequests = 0
    var onMapStatusRequest: (() -> Void)?
    var onOperationStatusRequest: (() -> Void)?

    override var activeDeviceID: String? {
        get { recoveryDeviceID }
        set { recoveryDeviceID = newValue }
    }

    override var transferConnectionEpoch: UInt64 { recoveryEpoch }

    override func centralManagerDidUpdateState(_ central: CBCentralManager) {}

    override func requestMapOperationStatus(operationID: String) -> Bool {
        requestedOperationIDs.append(operationID)
        onOperationStatusRequest?()
        return true
    }

    override func requestMapTransferStatus() -> Bool {
        mapStatusRequests += 1
        if let onMapStatusRequest {
            onMapStatusRequest()
            return true
        }
        return super.requestMapTransferStatus()
    }
}

/// Firmware transfer state for map transport cleanup. `finalizing` means the
/// installed receipt is saved while finalize still holds the commit grant, so
/// the firmware refuses exit with `commit_in_progress`.
@MainActor
private final class MapTransportCleanupDevice {
    enum State { case idle, map, finalizing, otherSession }
    static let token = String(repeating: "d", count: 32)
    static let generation: UInt32 = 10
    var state = State.idle
    var answersStatus = true
    var onStatusRequest: (() -> Void)?
    var packets: [String] = []
    weak var ble: BLEManager?

    func statusPacket() -> Data {
        let prefix = Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8)
        guard state != .idle else {
            return prefix + Data(#"{"configured":true,"enabled":false,"mode":""}"#.utf8)
        }
        let other = state == .otherSession
        let token = other ? String(repeating: "f", count: 32) : Self.token
        let generation = other ? Self.generation + 1 : Self.generation
        let refusal = state == .finalizing
            ? #","lastError":{"code":"commit_in_progress","message":"commit boundary","sequence":7}"# : ""
        let json = #"{"configured":true,"enabled":true,"port":8080,"mode":"map","# +
            #""baseUrl":"https://192.168.4.20:8080","apSsid":"BikeComputer-Transfer","# +
            #""apPassphrase":"0123456789abcdef01234567","networkTransport":"hotspot","# +
            #""sessionToken":"\#(token)","tls":{"identityVersion":1,"certificateSha256":"# +
            #""\#(String(repeating: "c", count: 64))"},"transferGeneration":\#(generation),"# +
            #""capabilities":{"secureTransferV1":true,"signedMapStreamV1":true,"mapOperationsV1":true,"# +
            #""legacyArchivePolicy":"disabled"}\#(refusal)}"#
        return prefix + Data(json.utf8)
    }

    func publishSoon() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000)
            guard let self, let ble = self.ble else { return }
            _ = ble.handleDeviceTransferStatusNotification(self.statusPacket())
        }
    }

    func handle(_ packet: Data) {
        let text = String(data: packet, encoding: .utf8) ?? "<binary>"
        packets.append(text)
        switch text {
        case "DTRNexit":
            if state == .map { state = .idle }
            publishSoon()
        case "DSTS":
            onStatusRequest?()
            if answersStatus { publishSoon() }
        case "DTRNenter|map":
            state = .map
            publishSoon()
        default:
            break
        }
    }
}

@MainActor
private func mapTransportCleanupBLE(deviceID: String,
                                    device: MapTransportCleanupDevice) -> MapOperationRecoveryTestBLEManager {
    let ble = MapOperationRecoveryTestBLEManager()
    ble.recoveryDeviceID = deviceID
    ble.recoveryEpoch = 2
    ble.setConnectedDeviceIDForTesting(deviceID)
    ble.isConnected = true
    ble.isNavigationReady = true
    device.ble = ble
    ble.installNavigationWriteEndpoint(NavigationWriteEndpoint(
        maximumWriteLength: 64, canSend: { true }, write: { device.handle($0) }))
    _ = ble.handleDeviceTransferStatusNotification(device.statusPacket())
    return ble
}

/// Leaves the cleanup record exactly as an exit refused during finalize does,
/// with the recorded session identity, without waiting out the exit window.
@MainActor
private func strandMapTransport(_ coordinator: DeviceOperationCoordinator, deviceID: String) throws {
    let lease = try coordinator.acquire(deviceID: deviceID, mode: "map", epoch: 2)
    coordinator.recordAuthorization(lease,
        digest: SHA256.hash(data: Data(MapTransportCleanupDevice.token.utf8))
            .map { String(format: "%02x", $0) }.joined(),
        generation: MapTransportCleanupDevice.generation)
    coordinator.finish(lease, remoteClear: false)
}


extension NavigationProtocolTests {
    static func testOfflineMapJobRecoverySelection() {
        let jobs = [
            offlineMapJob(
                jobId: "job-other",
                status: "converting_features",
                createdAt: "2026-07-12T01:00:00Z",
                clientInstallationId: "installation-other"
            ),
            offlineMapJob(
                jobId: "job-cached-old",
                status: "ready",
                mapId: "map-same-area",
                createdAt: "2026-07-12T02:00:00Z",
                clientInstallationId: "installation-mine"
            ),
            offlineMapJob(
                jobId: "job-running",
                status: "converting_features",
                createdAt: "2026-07-12T03:00:00Z",
                clientInstallationId: "installation-mine"
            ),
            offlineMapJob(
                jobId: "job-regenerated",
                status: "ready",
                mapId: "map-same-area",
                createdAt: "2026-07-12T04:00:00Z",
                clientInstallationId: "installation-mine",
                installOnDevice: true
            ),
            offlineMapJob(
                jobId: "job-failed",
                status: "failed",
                createdAt: "2026-07-12T05:00:00Z",
                clientInstallationId: "installation-mine"
            ),
            offlineMapJob(
                jobId: "job-expired",
                status: "expired",
                createdAt: "2026-07-12T06:00:00Z",
                clientInstallationId: "installation-mine"
            ),
            offlineMapJob(
                jobId: "job-cancelled",
                status: "cancelled",
                createdAt: "2026-07-12T07:00:00Z",
                clientInstallationId: "installation-mine"
            ),
            offlineMapJob(
                jobId: "job-ready-without-map",
                status: "ready",
                createdAt: "2026-07-12T08:00:00Z",
                clientInstallationId: "installation-mine"
            ),
        ].compactMap { $0 }

        let selected = OfflineMapJobRecoverySelector.select(
            jobs: jobs,
            clientInstallationId: "installation-mine"
        )

        assertEqual(selected?.jobId, "job-regenerated", "recovery selects the regenerated same-area job")
        assertEqual(selected?.mapId, "map-same-area", "same stable map ID does not suppress a new job")
        assertEqual(selected?.installOnDevice, true, "recovery restores install workflow intent")

        let afterHandling = OfflineMapJobRecoverySelector.select(
            jobs: jobs,
            clientInstallationId: "installation-mine",
            excludedJobIds: ["job-regenerated"]
        )
        assertEqual(
            afterHandling?.status,
            "converting_features",
            "recovery does not redownload a handled ready job"
        )
        assertEqual(afterHandling?.jobId, "job-running", "handled exclusion removes only that job")

        let none = OfflineMapJobRecoverySelector.select(
            jobs: jobs,
            clientInstallationId: "installation-mine",
            excludedJobIds: ["job-regenerated", "job-running", "job-cached-old"]
        )
        assertEqual(none, nil, "terminal and ready-without-map jobs are not recoverable")

        guard let legacyRetry = offlineMapJob(
            jobId: "job-legacy-retry",
            status: "failed",
            errorCode: "map_build_failed",
            attempts: 1,
            maxAttempts: 3,
            createdAt: "2026-07-12T09:00:00Z",
            updatedAt: "2026-07-12T09:00:00Z",
            clientInstallationId: "installation-mine"
        ) else {
            assert(false, "legacy retry recovery fixture should decode")
            return
        }
        let legacySelection = OfflineMapJobRecoverySelector.select(
            jobs: [legacyRetry],
            clientInstallationId: "installation-mine",
            now: Date(timeIntervalSince1970: 1_783_846_805)
        )
        assertEqual(
            legacySelection?.jobId,
            "job-legacy-retry",
            "recovery discovers an old worker's transient failed-to-queued job"
        )
        let staleLegacySelection = OfflineMapJobRecoverySelector.select(
            jobs: [legacyRetry],
            clientInstallationId: "installation-mine",
            now: Date(timeIntervalSince1970: 1_783_846_840)
        )
        assertEqual(
            staleLegacySelection,
            nil,
            "recovery does not repeatedly adopt a permanent legacy-shaped failure"
        )

    }

    static func testOfflineMapDownloadResponseValidation() {
        let success = HTTPURLResponse(
            url: URL(string: "https://maps.example/download")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )
        do {
            try OfflineMapDownloadResponseValidator.validate(
                response: success,
                errorBody: "unused"
            )
        } catch {
            assert(false, "successful map download response should validate")
        }

        let forbidden = HTTPURLResponse(
            url: URL(string: "https://maps.example/download")!,
            statusCode: 403,
            httpVersion: nil,
            headerFields: nil
        )
        do {
            try OfflineMapDownloadResponseValidator.validate(
                response: forbidden,
                errorBody: "download URL expired"
            )
            assert(false, "HTTP error body must not be cached as a map pack")
        } catch let error as OfflineMapPlatformError {
            guard case .serverStatus(let status, let body) = error else {
                assert(false, "HTTP error should retain its server status")
                return
            }
            assertEqual(status, 403, "download validation preserves HTTP status")
            assertEqual(body, "download URL expired", "download validation preserves error body")
        } catch {
            assert(false, "HTTP error should use OfflineMapPlatformError")
        }
    }

    @MainActor
    static func testOfflineMapPackDownloaderRejectsHTTPError() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineMapTestURLProtocol.self]
        OfflineMapTestURLProtocol.configure { _ in
            (403, Data("download URL expired".utf8))
        }
        defer { OfflineMapTestURLProtocol.reset() }

        do {
            _ = try await OfflineMapPackDownloader.download(
                from: URL(string: "https://maps.example/expired.zip")!,
                onProgress: { _ in },
                onByteProgress: { _ in },
                configuration: configuration
            )
            assert(false, "real downloader must reject an HTTP error body")
        } catch let error as OfflineMapPlatformError {
            guard case .serverStatus(let status, let body) = error else {
                assert(false, "real downloader should surface the HTTP status")
                return
            }
            assertEqual(status, 403, "real downloader preserves HTTP failure status")
            assert(
                body.contains("download URL expired"),
                "real downloader preserves the server error body"
            )
        } catch {
            assert(false, "real downloader should use OfflineMapPlatformError")
        }

        OfflineMapTestURLProtocol.configure { _ in
            (403, Data(repeating: 0x41, count: 32 * 1024))
        }
        do {
            _ = try await OfflineMapPackDownloader.download(
                from: URL(string: "https://maps.example/large-error.zip")!,
                onProgress: { _ in },
                onByteProgress: { _ in },
                configuration: configuration
            )
            assert(false, "large HTTP error bodies must not be cached as maps")
        } catch let error as OfflineMapPlatformError {
            guard case .serverStatus(_, let body) = error else {
                assert(false, "large HTTP error should retain its status")
                return
            }
            assert(
                body.utf8.count <= 4 * 1024 + 3,
                "map download diagnostics retain only a bounded error prefix"
            )
        } catch {
            assert(false, "large HTTP error should use OfflineMapPlatformError")
        }

        OfflineMapTestURLProtocol.configure { _ in
            (200, Data(repeating: 0x42, count: 5))
        }
        do {
            _ = try await OfflineMapPackDownloader.download(
                from: URL(string: "https://maps.example/oversized.bmap")!,
                constraints: OfflineMapDownloadConstraints(
                    exactBytes: 4,
                    maximumBytes: BikeMapStreamFormat.maximumArtifactBytes
                ),
                onProgress: { _ in },
                onByteProgress: { _ in },
                configuration: configuration
            )
            assert(false, "a map artifact cannot exceed its declared byte count")
        } catch let error as BikeMapStreamFormatError {
            guard case .invalidArtifactMetadata = error else {
                assert(false, "oversized map download reports metadata mismatch")
                return
            }
        } catch {
            assert(false, "oversized map download reports a typed format error")
        }
    }

    @MainActor
    static func testDurableMapDownloads() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); OfflineMapTestURLProtocol.reset() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineMapTestURLProtocol.self]
        let payload = Data("durable".utf8)
        let constraints = OfflineMapDownloadConstraints(exactBytes: Int64(payload.count), maximumBytes: 1024,
            allowedDownloadHosts: ["maps.example"], artifactSHA256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined())
        OfflineMapTestURLProtocol.configure { _ in (200, payload) }
        do {
            let first = DurableMapDownloadCoordinator(configuration: configuration, directory: root)
            let downloaded = try await first.download(from: URL(string: "https://maps.example/first-grant")!,
                constraints: constraints, onProgress: { _ in }, onByteProgress: { _ in })
            assertEqual(try Data(contentsOf: downloaded), payload, "durable download retains completed bytes")
            let second = DurableMapDownloadCoordinator(configuration: configuration, directory: root)
            OfflineMapTestURLProtocol.configure { _ in (403, Data()) }
            let restored = try await second.download(from: URL(string: "https://maps.example/renewed-grant")!,
                constraints: constraints, onProgress: { _ in }, onByteProgress: { _ in })
            assertEqual(restored, downloaded, "fresh coordinator reuses immutable completion across grant URLs")
            assertEqual(OfflineMapTestURLProtocol.requests().count, 0, "restored completion needs no second GET")
            try FileManager.default.removeItem(at: downloaded)
            do {
                _ = try await second.download(from: URL(string: "https://maps.example/expired")!,
                    constraints: constraints, onProgress: { _ in }, onByteProgress: { _ in })
                assert(false, "HTTP rejection cannot publish a durable download")
            } catch { /* Expected HTTP/size rejection. */ }
        } catch { assert(false, "durable download test failed: \(error)") }
    }

    static func testOfflineMapProgressPresentation() {
        let legacy = offlineMapJob(status: "converting_features")
        let progressPayload = Data(
            """
            {"jobId":"progress-job","status":"converting_features","progress":{"completedBlocks":4,"totalBlocks":10}}
            """.utf8
        )
        let progressJob = try? JSONDecoder().decode(OfflineMapJob.self, from: progressPayload)
        let cacheWaitPayload = Data(
            """
            {"jobId":"cache-wait-job","status":"converting_features","progress":{"phase":"building_preprocessing","unit":"source_cache_wait","completedBlocks":0,"totalBlocks":10,"indeterminate":true}}
            """.utf8
        )
        let cacheWaitJob = try? JSONDecoder().decode(OfflineMapJob.self, from: cacheWaitPayload)

        assertEqual(
            OfflineMapProgressPresentation.value(job: legacy, downloadProgress: 0),
            0.1,
            "conversion begins at a stable staged percentage on older servers"
        )
        assert(
            abs(
                (OfflineMapProgressPresentation.value(
                    job: progressJob,
                    downloadProgress: 0
                ) ?? 0) - 0.42
            ) < 0.000_001,
            "generation block progress advances through the conversion range"
        )
        assert(
            abs(
                (OfflineMapProgressPresentation.value(
                    job: progressJob,
                    downloadProgress: 0.75
                ) ?? 0) - 0.42
            ) < 0.000_001,
            "generation progress takes precedence while conversion is active"
        )
        assertEqual(
            OfflineMapProgressPresentation.value(job: cacheWaitJob, downloadProgress: 0),
            0.1,
            "source cache waits retain a determinate staged percentage"
        )
        assertEqual(
            cacheWaitJob?.progress?.detail,
            "Waiting for the verified map source",
            "source cache waits have a distinct progress explanation"
        )
        let stagedStatuses: [(String, Double)] = [
            ("queued", 0.02),
            ("validating", 0.04),
            ("resolving_source", 0.06),
            ("extracting_pbf", 0.08),
            ("packaging", 0.95),
        ]
        assertEqual(
            OfflineMapProgressPresentation.value(job: nil, downloadProgress: 0),
            0.01,
            "job creation starts with visible progress"
        )
        for (status, expected) in stagedStatuses {
            assertEqual(
                OfflineMapProgressPresentation.value(
                    job: offlineMapJob(status: status),
                    downloadProgress: 0
                ),
                expected,
                "\(status) uses a friendly staged percentage"
            )
        }
        assert(
            abs(
                (OfflineMapProgressPresentation.value(
                    job: offlineMapJob(status: "ready"),
                    downloadProgress: 0.5
                ) ?? 0) - 0.975
            ) < 0.000_001,
            "file download completes the final five percent"
        )
        assertEqual(
            OfflineMapProgressPresentation.value(
                job: offlineMapJob(status: "ready"),
                downloadProgress: 1
            ),
            0.99,
            "a pending map does not claim completion before verification and saving"
        )
    }

    static func testOfflineMapByteProgressPresentation() {
        assertEqual(
            OfflineMapByteProgress(completedBytes: 25, totalBytes: 100).fraction,
            0.25,
            "map download fraction uses completed and total bytes"
        )
        assertEqual(
            OfflineMapByteProgress(completedBytes: 256, totalBytes: 1_024).percentage,
            25,
            "map download percentage is suitable for the settings UI"
        )
        assertEqual(
            OfflineMapByteProgress(completedBytes: 125, totalBytes: 100).percentage,
            100,
            "map download percentage clamps oversized progress"
        )
        assertEqual(
            OfflineMapByteProgress(completedBytes: 10, totalBytes: 0).percentage,
            0,
            "map download percentage handles a missing byte total safely"
        )
    }

    static func testProvisionalActiveMapVisibility() {
        let boot = String(repeating: "a", count: 32)
        let operation = String(repeating: "b", count: 32)
        // Firmware reports installer roots without /sdcard (safeActiveRoot).
        let currentRoot = "/VECTMAP/.maps/current-session"
        for root in [currentRoot, "/VECTMAP", "/VECTMAP/.maps/map-prod_1.2"] {
            assert(MapSelectionHealth.isInstallerRoot(root), "firmware installer root \(root) is accepted")
        }
        for root in ["/maps/current", "/sdcard/VECTMAP/.maps/current-session", "/VECTMAP/.maps/",
                     "/VECTMAP/.maps/a/b", "/VECTMAP/.maps/.hidden", "/VECTMAP/.maps/a..b",
                     "/VECTMAP/.maps/" + String(repeating: "a", count: 81), "VECTMAP"] {
            assert(!MapSelectionHealth.isInstallerRoot(root), "non-installer root \(root) is rejected")
        }
        func health(_ state: String, _ revision: UInt64, bootID: String? = nil,
                    root: String = "/VECTMAP/.maps/current-session", mapID: String = "candidate",
                    sessionID: String = "current-session") -> MapSelectionHealth {
            MapSelectionHealth(schemaVersion: 1, bootID: bootID ?? boot, revision: revision,
                state: state, root: root, operationID: operation, mapID: mapID,
                sessionID: sessionID, affectedOperationID: state == "ready" ? "" : operation)
        }
        var projection = MapSelectionHealthProjection()
        func apply(_ value: MapSelectionHealth?, present: Bool = true) -> Bool {
            projection.apply(value, fieldPresent: present, activeRoot: currentRoot,
                mapID: "candidate", sessionID: "current-session")
        }
        assert(apply(nil, present: false), "old firmware preserves legacy visibility policy")
        assert(!apply(health("unknown", 0)), "unknown never grants green presence")
        assert(apply(health("ready", 1)), "grounded current ready selection is visible")
        assert(!apply(health("degraded", 2)), "runtime degradation hides historical installed selection")
        assert(projection.health?.state == "degraded", "current health records degradation independently")
        assert(!apply(health("ready", 1)), "stale ready cannot erase degradation")
        assert(!apply(health("ready", 2)), "conflicting same revision is rejected")
        assert(!apply(health("ready", 3, root: "/VECTMAP/.maps/wrong-session")), "wrong root is rejected")
        assert(!apply(health("ready", 3, mapID: "other")), "wrong map is rejected")
        assert(!apply(health("ready", 3, sessionID: "old")), "wrong session is rejected")
        assert(!apply(health("ready", 3, bootID: String(repeating: "c", count: 32))), "wrong boot is rejected")
        let wrongOperation = MapSelectionHealth(schemaVersion: 1, bootID: boot, revision: 3,
            state: "ready", root: currentRoot, operationID: String(repeating: "d", count: 32),
            mapID: "candidate", sessionID: "current-session", affectedOperationID: "")
        assert(!apply(wrongOperation), "same root and content cannot silently change operation identity")
        assert(projection.health?.revision == 2, "rejected observations never replace saved health")
        assert(!apply(nil, present: false), "missing new health cannot downgrade to legacy fallback")
        assert(!apply(health("rolling_back", 3)), "rollback pending is not healthy")
        assert(!apply(health("rollback_failed", 4)), "failed rollback remains hidden")
        assert(apply(health("ready", 5)), "fresh grounded recovery can restore current presence")
        assert(apply(health("ready", 5)), "identical health replay is idempotent")
        var malformed = MapSelectionHealthProjection()
        assert(!malformed.apply(nil, fieldPresent: true, activeRoot: nil, mapID: nil, sessionID: nil),
               "malformed advertised health cannot fall back to legacy green")
        assert(!malformed.apply(nil, fieldPresent: false, activeRoot: nil, mapID: nil, sessionID: nil),
               "malformed capability remains conservative in this connection")
        let legacyHealth = MapSelectionHealth(schemaVersion: 1, bootID: boot, revision: 1,
            state: "ready", root: "/VECTMAP", operationID: "", mapID: "legacy",
            sessionID: "", affectedOperationID: "")
        var legacyProjection = MapSelectionHealthProjection()
        assert(legacyProjection.apply(legacyHealth, fieldPresent: true,
            activeRoot: "/VECTMAP", mapID: "legacy", sessionID: ""),
            "legacy selections are grounded by exact root and map without a session")

        let ble = BLEManager()
        ble.isConnected = true
        ble.setConnectedDeviceIDForTesting("health-device")
        ble.deviceTransferSessionToken = "health-token"
        let context = ble.captureMapTransferHTTPStatusContext()!
        func statusData(_ state: String, _ revision: UInt64) -> Data {
            Data("""
            {"activeRoot":"\(currentRoot)","activeMapId":"candidate","activeSessionId":"current-session",
             "selectionHealth":{"schemaVersion":1,"bootID":"\(boot)","revision":\(revision),
             "state":"\(state)","root":"\(currentRoot)","operationID":"\(operation)",
             "mapID":"candidate","sessionID":"current-session","affectedOperationID":""}}
            """.utf8)
        }
        let historicalReceipt = Data("""
        {"operation":{"schemaVersion":1,"deviceID":"health-device",
        "operationID":"\(operation)","phase":"installed","revision":7}}
        """.utf8)
        assert(ble.handleMapTransferStatusNotification(
            Data(DeviceBLEProtocol.mapTransferStatusPrefix.utf8) + historicalReceipt))
        let readyData = statusData("ready", 1)
        let ready = try! JSONDecoder().decode(MapTransferDeviceStatus.self, from: readyData)
        assert(ble.applyAuthenticatedMapTransferStatus(ready, context: context))
        assert(ble.activeDeviceMap?.mapID == "candidate", "HTTP ready grants grounded current presence")
        assert(ble.handleMapTransferStatusNotification(
            Data(DeviceBLEProtocol.mapTransferStatusPrefix.utf8) + statusData("degraded", 2)))
        assert(ble.activeDeviceMap == nil && ble.mapSelectionHealth?.state == "degraded",
               "native BLE degradation immediately removes green presence")
        assert(ble.mapOperationStatus?.phase == "installed" && ble.mapOperationStatus?.revision == 7,
               "runtime health does not rewrite the historical Installed receipt")
        assert(ble.applyAuthenticatedMapTransferStatus(ready, context: context))
        assert(ble.activeDeviceMap == nil && ble.mapSelectionHealth?.revision == 2,
               "late HTTP ready cannot undo newer native BLE health")
        let accepted = Data("""
        {"operation":{"schemaVersion":1,"deviceID":"health-device",
        "operationID":"\(operation)","phase":"accepted","revision":6}}
        """.utf8)
        assert(ble.handleMapTransferStatusNotification(
            Data(DeviceBLEProtocol.mapTransferStatusPrefix.utf8) + accepted))
        assert(ble.handleMapTransferStatusNotification(
            Data(DeviceBLEProtocol.mapTransferStatusPrefix.utf8) + statusData("ready", 3)))
        assert(ble.activeDeviceMap == nil && ble.mapOperationStatus?.phase == "accepted",
               "renderer ready does not promote a live Accepted operation before durable Installed")
        ble.setConnectedDeviceIDForTesting("another-device")
        assert(!ble.applyAuthenticatedMapTransferStatus(ready, context: context),
               "health uses the same exact-device HTTP context fence")
        assert(ble.activeDeviceMap == nil, "wrong-device health never restores presence")
        assert(ble.handleMapTransferStatusNotification(
            Data(DeviceBLEProtocol.mapTransferStatusPrefix.utf8) + statusData("ready", 4)))
        assert(ble.activeDeviceMap == nil && ble.mapSelectionHealth?.revision == 3,
               "native health remains bound to its original connected device")

        for mapID in ["", "stale-map", "candidate"] {
            for status in ["activating", "failed", "accepted", "ready"] {
                assert(MapActivationVisibilityPolicy.hidesActiveSelection(
                    activeMapID: "candidate", activeSessionID: "current-session",
                    activationStatus: status, activationMapID: mapID,
                    activationSessionID: "current-session"),
                    "current activating session stays hidden even with missing/stale activation map ID")
            }
        }
        assert(!MapActivationVisibilityPolicy.hidesActiveSelection(
            activeMapID: "candidate", activeSessionID: "previous-session",
            activationStatus: "activating", activationMapID: "candidate",
            activationSessionID: "current-session"),
            "different verified prior session stays visible despite equal map ID")
        for status in ["installed", "idle"] {
            assert(!MapActivationVisibilityPolicy.hidesActiveSelection(
                activeMapID: "candidate", activeSessionID: "current-session",
                activationStatus: status, activationMapID: "candidate",
                activationSessionID: "current-session"),
                "terminal installed and idle selections stay visible")
        }
        assert(MapActivationVisibilityPolicy.hidesActiveSelection(
            activeMapID: "candidate", activeSessionID: nil,
            activationStatus: "activating", activationMapID: "candidate",
            activationSessionID: "current-session"),
            "legacy sessionless provisional candidate remains hidden")
    }

    static func testMapActivationProgressPresentation() {
        let progress = MapActivationProgressPresentation.make(
            status: "activating",
            step: 1,
            stepCount: 5,
            percentage: 6
        )
        assertEqual(progress?.label, "Step 1/5 - 6%", "activation progress includes the total step count")
        assertEqual(progress?.fraction, 0.06, "activation percentage drives the progress bar")
        assertEqual(
            MapActivationProgressPresentation.make(
                status: "receiving",
                step: 1,
                stepCount: 3,
                percentage: 50
            )?.label,
            "Step 1/3 - 50%",
            "stream reception uses the dynamic three-step presentation"
        )
        assertEqual(
            MapActivationProgressPresentation.make(
                status: "finalizing",
                step: 2,
                stepCount: 3,
                percentage: 1
            )?.label,
            "Step 2/3 - 1%",
            "device-owned finalization remains visible after upload"
        )
        assertEqual(
            MapActivationProgressPresentation.make(
                status: "installed",
                step: 4,
                stepCount: 5,
                percentage: 100
            ),
            nil,
            "completed activation hides the in-progress presentation"
        )
        assert(
            MapActivationProgressPresentation.shouldClear(
                forTransferOutcome: "installed"
            ) &&
                MapActivationProgressPresentation.shouldClear(
                    forTransferOutcome: "failed"
                ) &&
                !MapActivationProgressPresentation.shouldClear(
                    forTransferOutcome: "unconfirmed"
                ),
            "terminal transfer outcomes clear restored activation progress"
        )
        assert(
            MapActivationProgressPresentation.shouldClear(
                forTransferOutcome: "unconfirmed",
                durableObservation: "result_unknown"
            ),
            "a failed durable upload cannot restore its cached percentage as live installation progress"
        )
        assert(
            !MapActivationProgressPresentation.shouldClear(
                forTransferOutcome: "unconfirmed",
                durableObservation: "commit_accepted"
            ),
            "an accepted durable commit remains distinguishable from an unknown upload"
        )
    }

    static func testMapUploadProgressReconciliation() {
        assertEqual(
            MapUploadProgressReconciler.percentage(
                retryTransportPercentage: 10,
                durableDevicePercentage: 32
            ),
            32,
            "a retry does not display less than the durable device checkpoint"
        )
        assertEqual(
            MapUploadProgressReconciler.percentage(
                retryTransportPercentage: 40,
                durableDevicePercentage: 32
            ),
            40,
            "retry transport progress takes over after reaching the checkpoint"
        )
        assertEqual(
            MapUploadProgressReconciler.percentage(
                retryTransportPercentage: nil,
                durableDevicePercentage: 32
            ),
            32,
            "restoration can present a device checkpoint without a live task"
        )
    }

    static func testOfflineMapDownloadingSectionPresentation() {
        assert(
            OfflineMapDownloadingSectionPresentation.isRecoveryOnly(
                isServerRecoveryCheckPending: true,
                hasCurrentJob: false,
                hasDownloadedPack: false,
                errorMessage: nil
            ),
            "a background server probe without map state is recovery-only"
        )
        assert(
            OfflineMapDownloadingSectionPresentation.isRecoveryOnly(
                isServerRecoveryCheckPending: true,
                hasCurrentJob: true,
                hasDownloadedPack: false,
                errorMessage: nil
            ),
            "a completed job selection does not turn discovery into a pending download"
        )
        assert(
            OfflineMapDownloadingSectionPresentation.isVisible(
                isBusy: false,
                hasPendingJob: true,
                hasPendingActivation: false,
                isServerRecoveryCheckPending: false,
                hasCurrentJob: false,
                hasDownloadedPack: false,
                errorMessage: nil
            ),
            "paused persisted jobs keep the resume section reachable"
        )
        assert(
            !OfflineMapDownloadingSectionPresentation.isVisible(
                isBusy: false,
                hasPendingJob: false,
                hasPendingActivation: false,
                isServerRecoveryCheckPending: false,
                hasCurrentJob: false,
                hasDownloadedPack: false,
                errorMessage: nil
            ),
            "idle map settings omit an empty downloading section"
        )
        assert(
            OfflineMapDownloadingSectionPresentation.isVisible(
                isBusy: false,
                hasPendingJob: false,
                hasPendingActivation: true,
                isServerRecoveryCheckPending: false,
                hasCurrentJob: false,
                hasDownloadedPack: false,
                errorMessage: nil
            ),
            "device-owned activation keeps its status section visible"
        )
        assert(
            !OfflineMapDownloadingSectionPresentation.isVisible(
                isBusy: true,
                hasPendingJob: true,
                hasPendingActivation: false,
                isServerRecoveryCheckPending: true,
                hasCurrentJob: false,
                hasDownloadedPack: false,
                errorMessage: nil
            ),
            "launch recovery checks stay hidden until a real map job is found"
        )
        assert(
            OfflineMapDownloadingSectionPresentation.isVisible(
                isBusy: true,
                hasPendingJob: true,
                hasPendingActivation: true,
                isServerRecoveryCheckPending: true,
                hasCurrentJob: false,
                hasDownloadedPack: false,
                errorMessage: nil
            ),
            "device activation remains visible during a server recovery check"
        )
        assert(
            OfflineMapDownloadingSectionPresentation.isVisible(
                isBusy: true,
                hasPendingJob: true,
                hasPendingActivation: false,
                isServerRecoveryCheckPending: true,
                hasCurrentJob: false,
                hasDownloadedPack: false,
                errorMessage: "Map server unavailable"
            ),
            "launch recovery errors remain visible"
        )
        assert(
            !OfflineMapDownloadingSectionPresentation.isVisible(
                isBusy: true,
                hasPendingJob: true,
                hasPendingActivation: false,
                isServerRecoveryCheckPending: true,
                hasCurrentJob: true,
                hasDownloadedPack: false,
                errorMessage: nil
            ),
            "a prior completed map does not expose a passive server scan"
        )
        assert(
            OfflineMapAutomaticRecoveryTrigger.shouldResume(
                hasPendingInstall: true,
                isBusy: false,
                isConnected: true,
                isNavigationReady: true
            ),
            "pending device install resumes when BLE becomes ready"
        )
        assert(
            !OfflineMapAutomaticRecoveryTrigger.shouldResume(
                hasPendingInstall: true,
                isBusy: false,
                isConnected: true,
                isNavigationReady: false
            ),
            "pending device install waits for navigation readiness"
        )
    }

    static func testOfflineMapActivityCounterOverlappingOperations() {
        var counter = OfflineMapActivityCounter()
        counter.begin()
        counter.begin()
        counter.end()
        assert(
            counter.isBusy,
            "finishing a cancelled older operation keeps a newer map operation busy"
        )
        counter.end()
        assert(!counter.isBusy, "busy state clears after the final operation finishes")
    }

    static func testSavedMapDeviceTransferPolicy() {
        assert(
            SavedMapDeviceTransferPolicy.canStart(
                isDeviceTransferBusy: false,
                hasActiveBackgroundUpload: false,
                isPausedUpload: false,
                isNavigationReady: true
            ),
            "server map processing does not block an independent saved-map transfer"
        )
        assert(
            !SavedMapDeviceTransferPolicy.canStart(
                isDeviceTransferBusy: true,
                hasActiveBackgroundUpload: false,
                isPausedUpload: false,
                isNavigationReady: true
            ),
            "a foreground device transfer blocks a second transfer"
        )
        assert(
            !SavedMapDeviceTransferPolicy.canStart(
                isDeviceTransferBusy: false,
                hasActiveBackgroundUpload: true,
                isPausedUpload: false,
                isNavigationReady: true
            ),
            "a background upload blocks a different saved map"
        )
        assert(
            SavedMapDeviceTransferPolicy.canStart(
                isDeviceTransferBusy: false,
                hasActiveBackgroundUpload: true,
                isPausedUpload: true,
                isNavigationReady: true
            ),
            "a paused upload remains resumable through background arbitration"
        )
        assert(
            !SavedMapDeviceTransferPolicy.canStart(
                isDeviceTransferBusy: false,
                hasActiveBackgroundUpload: false,
                isPausedUpload: false,
                isNavigationReady: false
            ),
            "BLE navigation readiness remains required"
        )
    }

    @MainActor
    static func testPendingOfflineMapJobBlocksEveryCreationIngress() {
        let suite = "offline-map-pending-ingress-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assert(false, "pending job ingress test defaults should create")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        OfflineMapJobPersistence.save(jobId: "job-existing", defaults: defaults)
        let manager = OfflineMapManager(defaults: defaults)

        manager.beginMapAreaSelection()
        manager.createCustomCutoutJob()
        manager.createJobFromSelectedMapArea(bleManager: BLEManager())
        manager.installCurrentLocationMap(
            location: CLLocation(latitude: 31.2304, longitude: 121.4737),
            bleManager: BLEManager()
        )

        assert(
            !manager.isMapAreaSelectionActive,
            "pending job blocks the area-selection creation ingress"
        )
        assert(
            !manager.isBusy,
            "pending job blocks all creation tasks before network work starts"
        )
        assertEqual(
            OfflineMapJobPersistence.activeJobId(defaults: defaults),
            "job-existing",
            "all creation ingresses preserve the paused job recovery ID"
        )

        manager.discardPendingMapAndBeginSelection()
        assertEqual(
            OfflineMapJobPersistence.activeJobId(defaults: defaults),
            nil,
            "discarding an unrecoverable job clears its durable lock"
        )
        assert(
            manager.isMapAreaSelectionActive,
            "discarding a pending job atomically starts new-map selection"
        )
        assert(
            OfflineMapRecoveryHistory.handledJobIds(defaults: defaults).contains("job-existing"),
            "forgotten server job stays excluded from future discovery"
        )
    }

    @MainActor
    static func testOfflineMapJobCreatorReconcilesAmbiguousResponse() async {
        let request = OfflineMapJobRequest
            .customBBox(OfflineMapBounds(minLon: 10, minLat: 20, maxLon: 11, maxLat: 21))
            .identified(
                clientInstallationId: "installation-test",
                clientRequestId: "request-test-123",
                installOnDevice: false
            )
        guard let committed = offlineMapJob(
            jobId: "job-committed",
            status: "queued",
            clientInstallationId: "installation-test",
            clientRequestId: "request-test-123"
        ) else {
            assert(false, "committed job fixture should decode")
            return
        }
        var createRequestIds: [String?] = []
        var listCount = 0
        let recovered = try? await OfflineMapJobCreator.create(
            request: request,
            create: { attempt in
                createRequestIds.append(attempt.clientRequestId)
                throw URLError(.networkConnectionLost)
            },
            list: {
                listCount += 1
                return [committed]
            },
            sleep: { _ in
                assert(false, "committed ambiguous response should reconcile before retry sleep")
            },
            onRetry: {}
        )

        assertEqual(recovered?.jobId, "job-committed", "ambiguous POST response reconciles by request ID")
        assertEqual(createRequestIds, ["request-test-123"], "reconciliation preserves the submitted request ID")
        assertEqual(listCount, 1, "ambiguous create checks durable server jobs")

        var unreconciledSubmissions = 0
        var unreconciledLookups = 0
        do {
            _ = try await OfflineMapJobCreator.create(
                request: request,
                maximumAttempts: 1,
                create: { _ in
                    unreconciledSubmissions += 1
                    throw URLError(.networkConnectionLost)
                },
                list: {
                    unreconciledLookups += 1
                    return []
                },
                sleep: { _ in preconditionFailure("a single submission cannot schedule a retry") },
                onRetry: {}
            )
            preconditionFailure("an unreconciled failure must be surfaced")
        } catch {
            assertEqual((error as? URLError)?.code, .networkConnectionLost, "surface the original submission failure")
        }
        assertEqual(unreconciledSubmissions, 1, "managed recovery does not replay an ambiguous create")
        assertEqual(unreconciledLookups, 1, "a single submission still checks for the committed job")

        var retryRequestIds: [String?] = []
        let retried = try? await OfflineMapJobCreator.create(
            request: request,
            create: { attempt in
                retryRequestIds.append(attempt.clientRequestId)
                if retryRequestIds.count == 1 {
                    throw URLError(.timedOut)
                }
                return committed
            },
            list: { [] },
            sleep: { _ in },
            onRetry: {}
        )
        assertEqual(retried?.jobId, "job-committed", "ambiguous create retries when reconciliation is empty")
        assertEqual(
            retryRequestIds,
            ["request-test-123", "request-test-123"],
            "every transport retry reuses the idempotency token"
        )
    }

    @MainActor
    static func testProductionMapJobSubmissionRetriesOnDirectOrigin() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineMapTestURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            OfflineMapTestURLProtocol.reset()
        }

        let direct = BicinoEndpointSelector.Service.api.direct(in: .production)
        let proxy = BicinoEndpointSelector.Service.api.proxy(in: .production)
        let request = OfflineMapJobRequest
            .customBBox(OfflineMapBounds(minLon: 10, minLat: 20, maxLon: 11, maxLat: 21))
            .identified(clientInstallationId: "installation-test",
                        clientRequestId: "request-test-123", installOnDevice: false)
        let committed = """
            {"jobId":"job-committed","status":"queued","clientInstallationId":"installation-test","clientRequestId":"request-test-123"}
            """
        let cases: [(submission: URL, lookup: URL, committed: Bool, posts: Int, succeeds: Bool)] = [
            (direct, direct, false, 3, true),
            (direct, proxy, false, 1, false),
            (direct, proxy, true, 1, true),
            (proxy, proxy, false, 1, false),
        ]

        for scenario in cases {
            let selector = BicinoEndpointSelector(channel: .production, monitorNetwork: false) {
                _, origin, _ in origin == scenario.lookup
            }
            let client = OfflineMapPlatformClient(
                baseURL: scenario.submission,
                clientInstallationId: "installation-test",
                clientInstallationToken: "installation-token-test",
                session: session,
                endpointSelector: selector
            )
            var submittedIDs: [String] = []
            OfflineMapTestURLProtocol.configure { urlRequest in
                if urlRequest.httpMethod == "GET" {
                    let jobs = scenario.committed ? committed : ""
                    return (200, Data("{\"jobs\":[\(jobs)]}".utf8))
                }
                let payload = try JSONSerialization.jsonObject(
                    with: OfflineMapTestURLProtocol.bodyData(from: urlRequest)
                ) as? [String: Any]
                submittedIDs.append(payload?["clientRequestId"] as? String ?? "")
                if submittedIDs.count == 3 {
                    return (200, Data(committed.utf8))
                }
                throw URLError(.networkConnectionLost)
            }
            var backoff: [UInt64] = []
            do {
                let job = try await OfflineMapJobCreator.create(
                    request: request,
                    client: client,
                    clientForReconciliation: { client in
                        try await client.atOrigin(selector.endpoint(for: .api))
                    },
                    refreshUnavailableKey: { _ in
                        preconditionFailure("a transport failure does not require a new App Attest key")
                    },
                    sleep: { backoff.append($0) },
                    onRetry: {}
                )
                assert(scenario.succeeds, "unreconciled alternate-origin failure must be surfaced")
                assertEqual(job.jobId, "job-committed", "retry or lookup returns the committed job")
            } catch {
                assert(!scenario.succeeds, "expected retry or reconciliation to complete the job")
                assertEqual((error as? URLError)?.code, .networkConnectionLost, "surface the failed submission")
            }
            let requests = OfflineMapTestURLProtocol.requests()
            assertEqual(requests.filter { $0.httpMethod == "POST" }.compactMap { $0.url?.host },
                        Array(repeating: scenario.submission.host!, count: scenario.posts),
                        "all submits use the initial origin")
            assertEqual(submittedIDs, Array(repeating: "request-test-123", count: scenario.posts),
                        "same-origin retries preserve the request ID")
            assertEqual(requests.filter { $0.httpMethod == "GET" }.compactMap { $0.url?.host },
                        Array(repeating: scenario.lookup.host!, count: scenario.posts == 3 ? 2 : 1),
                        "only the reconciliation read may use another origin")
            assertEqual(backoff, scenario.posts == 3 ? [2_000_000_000, 4_000_000_000] : [],
                        "direct origin keeps the original retry delays")
        }
    }

    @MainActor
    static func testOfflineMapRecoveryRoutes() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineMapTestURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            OfflineMapTestURLProtocol.reset()
        }

        func jobData(
            jobId: String,
            mapId: String,
            installationId: String? = nil,
            installOnDevice: Bool? = nil,
            sourceRegionName: String? = nil,
            artifacts: [OfflineMapArtifact]? = nil,
            createdAt: String = "2026-07-12T04:00:00Z"
        ) -> Data {
            var payload: [String: Any] = [
                "jobId": jobId,
                "status": "ready",
                "mapId": mapId,
                "createdAt": createdAt,
            ]
            if let installationId { payload["clientInstallationId"] = installationId }
            if let installOnDevice { payload["installOnDevice"] = installOnDevice }
            if let sourceRegionName {
                payload["sourceRegion"] = [
                    "id": "geofabrik-asia-china",
                    "name": sourceRegionName,
                    "provider": "geofabrik",
                ]
            }
            if let artifacts {
                payload["artifacts"] = try! JSONSerialization.jsonObject(
                    with: JSONEncoder().encode(artifacts)
                )
            }
            return try! JSONSerialization.data(withJSONObject: payload)
        }

        func downloadURLData(mapId: String) -> Data {
            try! JSONSerialization.data(withJSONObject: [
                "mapId": mapId,
                "url": "/downloads/\(mapId).zip",
                "expiresAt": 2_000_000_000,
                "expiresInSeconds": 900,
            ])
        }

        func packData(
            mapId: String,
            displayName: String = "Recovery Test",
            storedMapData: Data = Data([0x01]),
            hashedMapData: Data? = nil
        ) -> Data {
            let mapPath = "VECTMAP/0/0/0.pbf"
            let declaredData = hashedMapData ?? storedMapData
            let manifest = try! JSONSerialization.data(withJSONObject: [
                "mapId": mapId,
                "displayName": displayName,
                "files": [[
                    "path": mapPath,
                    "bytes": declaredData.count,
                    "sha256": FirmwareUpdateManager.sha256Hex(declaredData),
                ]],
            ])
            return makeStoredZip(entries: [
                ("manifest.json", manifest),
                (mapPath, storedMapData),
            ])
        }

        let corruptCacheSuite = "offline-map-corrupt-cache-route-\(UUID().uuidString)"
        let corruptCacheDefaults = UserDefaults(suiteName: corruptCacheSuite)!
        defer { corruptCacheDefaults.removePersistentDomain(forName: corruptCacheSuite) }
        let corruptCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-corrupt-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: corruptCache) }
        try! FileManager.default.createDirectory(at: corruptCache, withIntermediateDirectories: true)
        let corruptCachedPack = corruptCache.appendingPathComponent("map-corrupt-cache.zip")
        try! packData(
            mapId: "map-corrupt-cache",
            storedMapData: Data([0x02]),
            hashedMapData: Data([0x01])
        ).write(to: corruptCachedPack)
        let corruptCacheManager = OfflineMapManager(
            defaults: corruptCacheDefaults,
            mapPlatformSession: session,
            cacheDirectory: corruptCache
        )
        corruptCacheManager.transferCachedPack(at: corruptCachedPack, bleManager: BLEManager())
        let corruptCacheDeadline = Date().addingTimeInterval(3)
        while corruptCacheManager.errorMessage == nil && Date() < corruptCacheDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        assert(
            corruptCacheManager.errorMessage?.contains(
                "cannot be installed securely"
            ) == true,
            "unsigned cached ZIPs are rejected before device transfer"
        )

        let persistedSuite = "offline-map-persisted-route-\(UUID().uuidString)"
        let persistedDefaults = UserDefaults(suiteName: persistedSuite)!
        defer { persistedDefaults.removePersistentDomain(forName: persistedSuite) }
        persistedDefaults.set("https://persisted.example", forKey: "offlineMap.serverURL")
        let persistedCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-persisted-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: persistedCache) }
        OfflineMapJobPersistence.save(
            jobId: "job-persisted",
            installOnDevice: true,
            targetDeviceID: "bike-a",
            serverURLString: "https://persisted.example",
            defaults: persistedDefaults
        )
        persistedDefaults.set("https://current-setting.example", forKey: "offlineMap.serverURL")
        persistedDefaults.set("legacy-shared-token", forKey: "offlineMap.apiToken")
        persistedDefaults.set("legacy-job-token", forKey: "offlineMap.activeJobAPIToken")
        var persistedDownloadCount = 0
        OfflineMapTestURLProtocol.configure { request in
            if request.url?.path == "/v1/map-jobs/job-persisted" {
                return (
                    200,
                    jobData(
                        jobId: "job-persisted",
                        mapId: "map-persisted",
                        sourceRegionName: "China"
                    )
                )
            }
            if request.url?.path == "/v1/map-packs/map-persisted/download-url" {
                return (200, downloadURLData(mapId: "map-persisted"))
            }
            return (404, Data())
        }
        let persistedManager = OfflineMapManager(
            defaults: persistedDefaults,
            mapPlatformSession: session,
            cacheDirectory: persistedCache,
            packDownload: { _, _, onProgress, _ in
                persistedDownloadCount += 1
                onProgress(1)
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension("zip")
                try packData(
                    mapId: "map-persisted",
                    displayName: "COVID-19 Rides"
                ).write(to: url)
                return url
            }
        )
        let disconnectedBLE = BLEManager()
        persistedManager.resumePendingMapJobIfNeeded(bleManager: disconnectedBLE)
        let firstPersistedPassCompleted = await waitForMapTaskCompletion(persistedManager)
        assert(firstPersistedPassCompleted, "persisted recovery should finish its first pass")
        assert(persistedManager.hasPendingMapJob, "disconnected device preserves pending install intent")
        assert(
            persistedManager.hasDownloadedPendingDeviceInstall,
            "downloaded deferred install becomes eligible for BLE-ready auto-resume"
        )
        if let downloadedURL = persistedManager.downloadedPackURL {
            assertEqual(
                persistedManager.displayName(forCachedPack: downloadedURL),
                "COVID-19 Rides",
                "legacy ZIP download preserves an explicit manifest name over its source"
            )
        } else {
            assert(false, "persisted recovery should expose its downloaded ZIP")
        }
        assertEqual(
            OfflineMapJobPersistence.downloadedJobId(defaults: persistedDefaults),
            "job-persisted",
            "downloaded persisted job is reusable for a later install"
        )
        assert(
            OfflineMapTestURLProtocol.requests().contains { $0.url?.host == "persisted.example" },
            "persisted recovery uses its originating server"
        )
        assert(
            OfflineMapTestURLProtocol.requests().allSatisfy {
                $0.value(forHTTPHeaderField: "Authorization") == "Bearer legacy-job-token"
            },
            "persisted custom-server recovery uses its migrated scoped bearer credential"
        )
        assert(
            persistedDefaults.object(forKey: "offlineMap.apiToken") == nil &&
                persistedDefaults.object(forKey: "offlineMap.activeJobAPIToken") == nil,
            "app launch removes previously persisted shared API credentials"
        )
        try! OfflineMapInstallationCredentialStore(defaults: persistedDefaults).save(
            OfflineMapInstallationCredential(
                clientInstallationId: "inst_v2_1234567890abcdef1234567890abcdef",
                clientInstallationToken: "v1." + String(repeating: "A", count: 43)
            ),
            serverURLString: "https://persisted.example"
        )
        let relaunchedPersistedManager = OfflineMapManager(
            defaults: persistedDefaults,
            mapPlatformSession: session,
            cacheDirectory: persistedCache,
            packDownload: { _, _, _, _ in
                persistedDownloadCount += 1
                throw URLError(.cannotConnectToHost)
            }
        )
        OfflineMapTestURLProtocol.configure { _ in
            throw URLError(.cannotConnectToHost)
        }
        relaunchedPersistedManager.resumePendingMapJobIfNeeded(bleManager: disconnectedBLE)
        let localRestoreDeadline = Date().addingTimeInterval(3)
        while relaunchedPersistedManager.downloadedPackURL == nil &&
                Date() < localRestoreDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        assert(
            relaunchedPersistedManager.downloadedPackURL != nil,
            "app relaunch restores the deferred local pack without the map server"
        )
        assertEqual(
            OfflineMapTestURLProtocol.requests().count,
            0,
            "deferred local install does not poll the map server"
        )
        assertEqual(persistedDownloadCount, 1, "deferred device install reuses the downloaded pack")
        if let url = relaunchedPersistedManager.downloadedPackURL {
            relaunchedPersistedManager.deleteCachedPack(at: url)
        }
        relaunchedPersistedManager.forgetPendingMapJob()

        let signedFixtureURL = URL(
            fileURLWithPath: "map-platform/backend/tests/fixtures/map_stream_v1_golden.txt"
        )
        let signedFixtureText = try! String(contentsOf: signedFixtureURL, encoding: .utf8)
        let signedFixture = Dictionary(
            uniqueKeysWithValues: signedFixtureText.split(separator: "\n").map { line in
                let parts = line.split(
                    separator: "=",
                    maxSplits: 1,
                    omittingEmptySubsequences: false
                )
                return (String(parts[0]), String(parts[1]))
            }
        )
        let signedStream = Data(hex: signedFixture["stream_hex"]!)!
        let signedPublicKey = Data(hex: signedFixture["public_key_x963_hex"]!)!
        let signedPublicKeyHash = FirmwareUpdateManager.sha256Hex(signedPublicKey)
        let signedArtifact = OfflineMapArtifact(
            format: OfflineMapArtifact.bikeMapStreamFormat,
            mediaType: "application/vnd.openbikecomputer.map-stream",
            filename: "golden-map.bmap",
            objectKey: "maps/golden-map/bike-map-stream-v1/map-test-2026-01/" +
                "\(signedPublicKeyHash)/\(String(repeating: "1", count: 64))/" +
                "\(String(repeating: "2", count: 64))/" +
                "\(signedFixture["signed_manifest_receipt"]!).bmap",
            bytes: Int64(signedStream.count),
            sha256: FirmwareUpdateManager.sha256Hex(signedStream),
            manifestReceipt: signedFixture["manifest_receipt"],
            signedManifestReceipt: signedFixture["signed_manifest_receipt"],
            signatureKeyId: "map-test-2026-01",
            signatureKeySha256: signedPublicKeyHash,
            producerBuildSha256: String(repeating: "1", count: 64),
            producerImageDigest: "sha256:" + String(repeating: "2", count: 64),
            requiredIosBuild: "100",
            requiredIosGitSha: String(repeating: "a", count: 40),
            requiredIosBuildSha256: String(repeating: "b", count: 64),
            requiredFirmwareVersion: nil,
            requiredFirmwareBuild: nil,
            requiredFirmwareGitSha: nil
        )
        let signedTrustStore = BikeMapStreamTrustStore(publicKeysByID: [
            "map-test-2026-01": signedPublicKey,
        ])

        func runSignedRecovery(
            jobID: String,
            userDefinedName: String?
        ) async {
            let suite = "offline-map-signed-recovery-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let cache = FileManager.default.temporaryDirectory.appendingPathComponent(
                "offline-map-signed-recovery-cache-\(UUID().uuidString)",
                isDirectory: true
            )
            defer { try? FileManager.default.removeItem(at: cache) }
            try! FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)

            let serverURL = "https://signed-recovery.example"
            let credential = OfflineMapInstallationCredential(
                clientInstallationId: "inst_v2_1234567890abcdef1234567890abcdef",
                clientInstallationToken: "v1." + String(repeating: "A", count: 43)
            )
            let refreshedCredential = OfflineMapInstallationCredential(
                clientInstallationId: credential.clientInstallationId,
                clientInstallationToken: "v1." + String(repeating: "B", count: 43)
            )
            try! OfflineMapInstallationCredentialStore(defaults: defaults).save(
                credential,
                serverURLString: serverURL
            )
            defaults.set(serverURL, forKey: "offlineMap.serverURL")
            OfflineMapJobPersistence.save(
                jobId: jobID,
                serverURLString: serverURL,
                defaults: defaults
            )

            let legacyURL = cache.appendingPathComponent("golden-map.zip")
            if let userDefinedName {
                try! packData(mapId: "golden-map", displayName: "Golden Map")
                    .write(to: legacyURL)
                defaults.set(
                    [legacyURL.lastPathComponent: userDefinedName],
                    forKey: "offlineMap.packDisplayNames"
                )
                try! SavedMapArtifactMetadataStore.save(
                    SavedMapArtifactMetadata(
                        schemaVersion: SavedMapArtifactMetadata.currentSchemaVersion,
                        mapID: "golden-map",
                        displayName: userDefinedName,
                        localArtifactFilename: legacyURL.lastPathComponent,
                        streamFormatVersion: nil,
                        rendererFormatVersion: nil,
                        jobID: "older-job",
                        serverURLString: serverURL,
                        clientInstallationID: credential.clientInstallationId,
                        primaryArtifact: nil,
                        legacyArtifact: nil,
                        lastTransferProtocol: nil,
                        lastTransferStreamFormat: nil,
                        lastTransferSessionID: nil,
                        lastBackgroundTaskID: nil,
                        lastDeviceSequence: nil,
                        lastDeviceState: nil,
                        lastDeviceStep: nil,
                        lastDeviceStepCount: nil,
                        lastDeviceProgress: nil,
                        expectedActiveMapID: "golden-map",
                        expectedActiveSessionID: nil,
                        lastTransferOutcome: nil,
                        userDefinedDisplayName: true
                    ),
                    for: legacyURL
                )
            }

            OfflineMapTestURLProtocol.configure { request in
                switch request.url?.path {
                case "/v1/installations":
                    assertEqual(
                        request.value(forHTTPHeaderField: "X-Installation-Token"),
                        credential.clientInstallationToken,
                        "recovery refreshes its persisted installation token"
                    )
                    return (200, try! JSONEncoder().encode(refreshedCredential))
                case "/v1/map-jobs/\(jobID)":
                    assertEqual(
                        request.value(forHTTPHeaderField: "X-Map-Stream-Trust"),
                        signedTrustStore.capabilityHeaderValue,
                        "signed recovery advertises the manager's configured trust store"
                    )
                    return (
                        200,
                        jobData(
                            jobId: jobID,
                            mapId: "golden-map",
                            sourceRegionName: "China",
                            artifacts: [signedArtifact]
                        )
                    )
                case "/v1/map-packs/golden-map/artifacts/bike-map-stream-v1/download-url":
                    var response = try! JSONSerialization.jsonObject(
                        with: JSONEncoder().encode(signedArtifact)
                    ) as! [String: Any]
                    response["url"] = "/immutable/golden-map.bmap"
                    response["expiresAt"] = 2_000_000_000
                    response["expiresInSeconds"] = 900
                    return (200, try! JSONSerialization.data(withJSONObject: response))
                case "/v1/map-jobs":
                    return (200, try! JSONSerialization.data(withJSONObject: ["jobs": []]))
                case "/v1/map-jobs/\(jobID)/downloads",
                     "/v1/map-jobs/\(jobID)/display-name":
                    return (
                        200,
                        try! JSONSerialization.data(withJSONObject: [
                            "jobId": jobID,
                            "downloadCount": 1,
                        ])
                    )
                default:
                    return (404, Data())
                }
            }
            var fetches = 0
            let manager = OfflineMapManager(
                defaults: defaults,
                mapPlatformSession: session,
                cacheDirectory: cache,
                mapStreamTrustStore: signedTrustStore,
                packDownload: { _, _, onProgress, _ in
                    onProgress(1)
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString)
                        .appendingPathExtension("bmap")
                    fetches += 1
                    try signedStream.write(to: url)
                    return url
                }
            )
            manager.resumePendingMapJobIfNeeded()
            let signedRecoveryCompleted = await waitForMapTaskCompletion(manager)
            assert(
                signedRecoveryCompleted,
                "signed BMAP recovery should complete"
            )
            assertEqual(
                OfflineMapInstallationCredentialStore(defaults: defaults).load(
                    serverURLString: serverURL
                ),
                refreshedCredential,
                "recovery persists the current installation token"
            )
            guard let downloadedURL = manager.downloadedPackURL else {
                assert(false, "signed BMAP recovery should publish its downloaded artifact")
                return
            }
            assertEqual(
                downloadedURL.pathExtension,
                "bmap",
                "signed recovery publishes the canonical BMAP extension"
            )
            let expectedName = userDefinedName ?? "Golden Map"
            assertEqual(
                manager.displayName(forCachedPack: downloadedURL),
                expectedName,
                userDefinedName == nil
                    ? "signed manifest displayName outranks the source-region fallback"
                    : "signed replacement preserves an explicit user name"
            )
            let downloadedMetadata = SavedMapArtifactMetadataStore.load(for: downloadedURL)
            assertEqual(
                downloadedMetadata?.displayName,
                expectedName,
                "signed recovery persists the resolved display name"
            )
            assertEqual(
                downloadedMetadata?.userDefinedDisplayName,
                userDefinedName != nil,
                "signed replacement preserves display-name provenance"
            )
            assertEqual(
                downloadedMetadata?.primaryArtifact,
                signedArtifact,
                "signed recovery persists the verified stream artifact"
            )
            assert(
                OfflineMapTestURLProtocol.requests().contains {
                    $0.url?.path ==
                        "/v1/map-packs/golden-map/artifacts/bike-map-stream-v1/download-url"
                },
                "signed recovery exercises the immutable artifact URL path"
            )
            if userDefinedName != nil {
                assert(
                    !FileManager.default.fileExists(atPath: legacyURL.path),
                    "signed replacement removes the obsolete ZIP"
                )
                assert(
                    SavedMapArtifactMetadataStore.load(for: legacyURL) == nil,
                    "signed replacement removes the obsolete ZIP metadata"
                )
                assert(
                    defaults.dictionary(forKey: "offlineMap.packDisplayNames")?[
                        legacyURL.lastPathComponent
                    ] == nil,
                    "signed replacement removes the obsolete ZIP display-name entry"
                )
            }
            // Recreate the interruption after a completed phone download.
            OfflineMapJobPersistence.save(jobId: jobID, installOnDevice: true,
                targetDeviceID: "bike-a", serverURLString: serverURL, defaults: defaults)
            OfflineMapJobPersistence.markPackDownloaded(jobId: jobID, mapId: "golden-map", defaults: defaults)
            let other = MapOperationRecoveryTestBLEManager()
            other.recoveryDeviceID = "bike-b"
            other.setConnectedDeviceIDForTesting("bike-b")
            other.isConnected = true
            other.isNavigationReady = true
            let restored = OfflineMapManager(defaults: defaults, mapPlatformSession: session,
                cacheDirectory: cache, mapStreamTrustStore: signedTrustStore)
            restored.resumePendingMapJobIfNeeded(bleManager: other)
            let deadline = Date().addingTimeInterval(3)
            while restored.downloadedPackURL == nil && Date() < deadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            assert(restored.hasDownloadedPendingDeviceInstall, "bike B must not consume A's install")
            assertEqual(other.mapStatusRequests, 0, "wrong destination is rejected before status or selection")
            assert(other.requestedOperationIDs.isEmpty, "wrong destination cannot reconcile A's operation")
            assertEqual(OfflineMapJobPersistence.targetDeviceID(jobId: jobID, defaults: defaults),
                        "bike-a", "relaunch preserves the original bike")

            if userDefinedName == nil {
                var damaged = signedStream
                damaged[damaged.count - 1] ^= 1
                try! damaged.write(to: downloadedURL)
            } else {
                try! SavedMapArtifactMetadataStore.delete(for: downloadedURL)
            }
            // The refreshed credential is now the persisted one.
            try! OfflineMapInstallationCredentialStore(defaults: defaults).save(credential, serverURLString: serverURL)
            manager.retryPendingMapJob(bleManager: other)
            let retryDeadline = Date().addingTimeInterval(4)
            while (fetches < 2 || manager.isBusy) && Date() < retryDeadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            assertEqual(fetches, 2, "corrupt stream or missing metadata forces exactly one new download")
            assertEqual(try? Data(contentsOf: downloadedURL), signedStream, "fresh bytes replace corruption")
            assert(SavedMapArtifactMetadataStore.load(for: downloadedURL) != nil, "sidecar restored")
            assertEqual(other.mapStatusRequests, 0, "repair still waits for bike A")

            // The original bike may reconnect in a later epoch. A switch
            // during status discovery must not redirect the upload.
            other.recoveryEpoch += 1
            other.recoveryDeviceID = "bike-a"
            other.setConnectedDeviceIDForTesting("bike-a")
            other.onMapStatusRequest = { [weak other] in
                other?.recoveryEpoch += 1
                other?.recoveryDeviceID = "bike-b"
                other?.setConnectedDeviceIDForTesting("bike-b")
            }
            manager.retryPendingMapJob(bleManager: other)
            let probeDeadline = Date().addingTimeInterval(3)
            while other.mapStatusRequests == 0 && Date() < probeDeadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            assertEqual(other.mapStatusRequests, 1, "only the original bike receives the recovery probe")
            while manager.isBusy && Date() < probeDeadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            assert(manager.hasDownloadedPendingDeviceInstall, "a switch during the probe preserves intent")
            assertEqual(fetches, 2, "reconnecting keeps the valid offline copy")
            assertEqual(other.mapStatusRequests, 1, "no subsequent probe on B")
            manager.forgetPendingMapJob()
        }

        await runSignedRecovery(jobID: "job-signed-name", userDefinedName: nil)
        await runSignedRecovery(
            jobID: "job-signed-replacement",
            userDefinedName: "Weekend Ride"
        )

        let managedSuite = "offline-map-managed-token-route-\(UUID().uuidString)"
        let managedDefaults = UserDefaults(suiteName: managedSuite)!
        defer { managedDefaults.removePersistentDomain(forName: managedSuite) }
        let managedCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-managed-token-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: managedCache) }
        OfflineMapJobPersistence.save(
            jobId: "job-managed-token",
            serverURLString: "https://maps.8o.vc:443/",
            defaults: managedDefaults
        )
        managedDefaults.set("https://unrelated-custom.example", forKey: "offlineMap.serverURL")
        managedDefaults.set("unrelated-custom-token", forKey: "offlineMap.apiToken")
        let managedManager = OfflineMapManager(
            defaults: managedDefaults,
            mapPlatformSession: session,
            cacheDirectory: managedCache,
            packDownload: { _, _, onProgress, _ in
                onProgress(1)
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension("zip")
                try packData(mapId: "map-managed-token").write(to: url)
                return url
            }
        )
        OfflineMapTestURLProtocol.configure { request in
            if request.url?.path == "/v1/map-jobs/job-managed-token" {
                return (200, jobData(jobId: "job-managed-token", mapId: "map-managed-token"))
            }
            if request.url?.path == "/v1/map-packs/map-managed-token/download-url" {
                return (200, downloadURLData(mapId: "map-managed-token"))
            }
            return (404, Data())
        }
        managedManager.resumePendingMapJobIfNeeded()
        let managedCompleted = await waitForMapTaskCompletion(managedManager)
        assert(managedCompleted, "managed-server recovery should complete without a bundled secret")
        assert(
            OfflineMapTestURLProtocol.requests().allSatisfy {
                $0.url?.host == URL(string: OfflineMapServiceConfig.productionServerURLString)?.host &&
                    $0.value(forHTTPHeaderField: "Authorization") == nil
            },
            "managed-server recovery uses the production endpoint without global authorization"
        )
        assert(
            managedDefaults.object(forKey: "offlineMap.apiToken") == nil &&
                managedDefaults.object(forKey: "offlineMap.activeJobAPIToken") == nil,
            "managed-server recovery removes stale shared credentials"
        )
        assert(
            OfflineMapTestURLProtocol.requests().allSatisfy {
                $0.url?.host != "unrelated-custom.example"
            },
            "managed recovery ignores unrelated current custom settings"
        )
        if let url = managedManager.downloadedPackURL {
            managedManager.deleteCachedPack(at: url)
        }

        let rotatedCustomSuite = "offline-map-rotated-custom-token-\(UUID().uuidString)"
        let rotatedCustomDefaults = UserDefaults(suiteName: rotatedCustomSuite)!
        defer { rotatedCustomDefaults.removePersistentDomain(forName: rotatedCustomSuite) }
        let rotatedCustomCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-rotated-custom-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rotatedCustomCache) }
        OfflineMapJobPersistence.save(
            jobId: "job-rotated-custom-token",
            serverURLString: "https://custom-rotation.example:443/",
            defaults: rotatedCustomDefaults
        )
        rotatedCustomDefaults.set("https://custom-rotation.example", forKey: "offlineMap.serverURL")
        rotatedCustomDefaults.set("new-custom-token", forKey: "offlineMap.apiToken")
        let rotatedCustomManager = OfflineMapManager(
            defaults: rotatedCustomDefaults,
            mapPlatformSession: session,
            cacheDirectory: rotatedCustomCache,
            packDownload: { _, _, onProgress, _ in
                onProgress(1)
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension("zip")
                try packData(mapId: "map-rotated-custom-token").write(to: url)
                return url
            }
        )
        OfflineMapTestURLProtocol.configure { request in
            if request.url?.path == "/v1/map-jobs/job-rotated-custom-token" {
                return (200, jobData(jobId: "job-rotated-custom-token", mapId: "map-rotated-custom-token"))
            }
            if request.url?.path == "/v1/map-packs/map-rotated-custom-token/download-url" {
                return (200, downloadURLData(mapId: "map-rotated-custom-token"))
            }
            return (404, Data())
        }
        rotatedCustomManager.resumePendingMapJobIfNeeded()
        let rotatedCustomCompleted = await waitForMapTaskCompletion(rotatedCustomManager)
        assert(rotatedCustomCompleted, "same-origin custom recovery should preserve its scoped token")
        assert(
            OfflineMapTestURLProtocol.requests().allSatisfy {
                $0.url?.host == "custom-rotation.example" &&
                    $0.value(forHTTPHeaderField: "Authorization") == "Bearer new-custom-token"
            },
            "same-origin custom recovery uses its migrated bearer credential"
        )
        if let url = rotatedCustomManager.downloadedPackURL {
            rotatedCustomManager.deleteCachedPack(at: url)
        }

        let discoverySuite = "offline-map-discovery-route-\(UUID().uuidString)"
        let discoveryDefaults = UserDefaults(suiteName: discoverySuite)!
        defer { discoveryDefaults.removePersistentDomain(forName: discoverySuite) }
        discoveryDefaults.set("https://discovery.example", forKey: "offlineMap.serverURL")
        let discoveryCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-discovery-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: discoveryCache) }
        let discoveryManager = OfflineMapManager(
            defaults: discoveryDefaults,
            mapPlatformSession: session,
            cacheDirectory: discoveryCache,
            packDownload: { _, _, onProgress, _ in
                onProgress(1)
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension("zip")
                try packData(mapId: "map-discovered").write(to: url)
                return url
            }
        )
        OfflineMapTestURLProtocol.configure { request in
            if request.url?.path == "/v1/map-jobs" {
                let job = try! JSONSerialization.jsonObject(
                    with: jobData(
                        jobId: "job-discovered",
                        mapId: "map-discovered",
                        installationId: discoveryManager.clientInstallationId,
                        installOnDevice: false
                    )
                )
                return (200, try! JSONSerialization.data(withJSONObject: ["jobs": [job]]))
            }
            if request.url?.path == "/v1/map-jobs/job-discovered" {
                return (
                    200,
                    jobData(
                        jobId: "job-discovered",
                        mapId: "map-discovered",
                        installationId: discoveryManager.clientInstallationId,
                        installOnDevice: false
                    )
                )
            }
            if request.url?.path == "/v1/map-packs/map-discovered/download-url" {
                return (200, downloadURLData(mapId: "map-discovered"))
            }
            return (404, Data())
        }
        discoveryManager.resumePendingMapJobIfNeeded()
        let discoveryCompleted = await waitForMapTaskCompletion(discoveryManager)
        assert(discoveryCompleted, "launch discovery should complete")
        assert(!discoveryManager.hasPendingMapJob, "download-only discovery clears durable pending state")
        assert(
            OfflineMapRecoveryHistory.handledJobIds(defaults: discoveryDefaults).contains("job-discovered"),
            "launch discovery marks the exact recovered job handled"
        )
        // Reproduce completion -> foreground discovery with an unavailable
        // server, retaining the completed selection exactly as the live app did.
        let completedSelection = discoveryManager.downloadedPackURL
        assertEqual(discoveryManager.downloadProgress, 1, "fixture download completed")
        OfflineMapTestURLProtocol.configure { _ in
            throw URLError(.notConnectedToInternet)
        }
        discoveryManager.resumePendingMapJobIfNeeded()
        let discoveryRetryStarted = await waitForMapBusyState(discoveryManager, expected: true)
        assert(discoveryRetryStarted, "foreground discovery retries offline")
        assert(discoveryManager.isCheckingForServerMaps, "no real job is pending")
        assertEqual(discoveryManager.activityProgress, nil, "discovery never reuses completed 99 percent progress")
        assert(!discoveryManager.hasTerminalMapJobFailure, "previous job cannot block discovery controls")
        assert(OfflineMapDownloadingSectionPresentation.isRecoveryOnly(
            isServerRecoveryCheckPending: discoveryManager.isCheckingForServerMaps,
            hasCurrentJob: discoveryManager.currentJob != nil,
            hasDownloadedPack: discoveryManager.downloadedPackURL != nil,
            errorMessage: discoveryManager.errorMessage
        ), "completed map stays out of the pending row while discovery retries")
        assertEqual(discoveryManager.downloadedPackURL, completedSelection, "discovery preserves the saved map selection")
        assert(FileManager.default.fileExists(atPath: completedSelection!.path), "discovery preserves saved bytes")
        discoveryManager.pausePendingMapJob()
        let discoveryRetryPaused = await waitForMapBusyState(discoveryManager, expected: false)
        assert(discoveryRetryPaused, "discovery can still pause")
        assertEqual(discoveryManager.activityProgress, nil, "paused discovery has no stale percentage")
        discoveryManager.forgetPendingMapJob()
        if let url = completedSelection {
            discoveryManager.deleteCachedPack(at: url)
        }

        let completedSuite = "offline-map-completed-download-\(UUID().uuidString)"
        let completedDefaults = UserDefaults(suiteName: completedSuite)!
        defer { completedDefaults.removePersistentDomain(forName: completedSuite) }
        let completedCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-completed-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: completedCache) }
        try! FileManager.default.createDirectory(at: completedCache, withIntermediateDirectories: true)
        let completedPack = completedCache.appendingPathComponent("map-completed.zip")
        try! packData(mapId: "map-completed").write(to: completedPack)
        OfflineMapJobPersistence.save(jobId: "job-completed", defaults: completedDefaults)
        OfflineMapJobPersistence.markPackDownloaded(
            jobId: "job-completed", mapId: "map-completed", defaults: completedDefaults
        )
        let completedManager = OfflineMapManager(
            defaults: completedDefaults,
            mapPlatformSession: session,
            cacheDirectory: completedCache,
            packDownload: { _, _, _, _ in
                assertionFailure("a saved completed map must not download again")
                throw OfflineMapPlatformError.invalidResponse
            }
        )
        assert(completedManager.hasLocallySavedPendingMap, "saved completed map is recognized at launch")
        completedManager.resumePendingMapJobIfNeeded()
        let localCompletionDeadline = Date().addingTimeInterval(3)
        while completedManager.hasPendingMapJob && Date() < localCompletionDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        assert(!completedManager.hasPendingMapJob, "local completed map clears the stale pending row")
        assert(
            OfflineMapRecoveryHistory.handledJobIds(defaults: completedDefaults).contains("job-completed"),
            "local completion marks only the exact job handled"
        )
        assert(FileManager.default.fileExists(atPath: completedPack.path), "local completion preserves the saved map")

        let downloadRetrySuite = "offline-map-download-retry-\(UUID().uuidString)"
        let downloadRetryDefaults = UserDefaults(suiteName: downloadRetrySuite)!
        defer { downloadRetryDefaults.removePersistentDomain(forName: downloadRetrySuite) }
        downloadRetryDefaults.set("https://download-retry.example", forKey: "offlineMap.serverURL")
        downloadRetryDefaults.set(
            ["map-download-retry.zip": "Shanghai Riverside"],
            forKey: "offlineMap.packDisplayNames"
        )
        OfflineMapJobPersistence.save(
            jobId: "job-download-retry",
            serverURLString: "https://download-retry.example",
            defaults: downloadRetryDefaults
        )
        let downloadRetryCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-download-retry-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: downloadRetryCache) }
        try! FileManager.default.createDirectory(
            at: downloadRetryCache,
            withIntermediateDirectories: true
        )
        let downloadRetryPack = downloadRetryCache.appendingPathComponent("map-download-retry.zip")
        let originalDownloadRetryPackData = packData(mapId: "map-download-retry")
        try! originalDownloadRetryPackData.write(to: downloadRetryPack)
        let originalDownloadRetryMetadata = try! JSONSerialization.data(withJSONObject: [
            "schemaVersion": SavedMapArtifactMetadata.currentSchemaVersion,
            "mapID": "map-download-retry",
            "displayName": "Shanghai Riverside",
            "localArtifactFilename": downloadRetryPack.lastPathComponent,
            "userDefinedDisplayName": true,
        ])
        try! originalDownloadRetryMetadata.write(
            to: SavedMapArtifactMetadataStore.metadataURL(for: downloadRetryPack)
        )
        var downloadURLIssueCount = 0
        var packDownloadAttemptCount = 0
        var rejectedTemporaryURLs: [URL] = []
        OfflineMapTestURLProtocol.configure { request in
            if request.url?.path == "/v1/map-jobs/job-download-retry" {
                return (200, jobData(jobId: "job-download-retry", mapId: "map-download-retry"))
            }
            if request.url?.path == "/v1/map-packs/map-download-retry/download-url" {
                downloadURLIssueCount += 1
                return (
                    200,
                    try! JSONSerialization.data(withJSONObject: [
                        "mapId": "map-download-retry",
                        "url": "/downloads/map-download-retry-\(downloadURLIssueCount).zip",
                        "expiresAt": 2_000_000_000,
                        "expiresInSeconds": 900,
                    ])
                )
            }
            return (404, Data())
        }
        let downloadRetryManager = OfflineMapManager(
            defaults: downloadRetryDefaults,
            mapPlatformSession: session,
            cacheDirectory: downloadRetryCache,
            packDownload: { _, _, onProgress, _ in
                packDownloadAttemptCount += 1
                if packDownloadAttemptCount <= 2 {
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString)
                        .appendingPathExtension("zip")
                    if packDownloadAttemptCount == 1 {
                        try packData(mapId: "map-from-wrong-job").write(to: url)
                    } else {
                        try packData(
                            mapId: "map-download-retry",
                            storedMapData: Data([0x02]),
                            hashedMapData: Data([0x01])
                        ).write(to: url)
                    }
                    rejectedTemporaryURLs.append(url)
                    return url
                }
                onProgress(1)
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension("zip")
                try packData(mapId: "map-download-retry").write(to: url)
                return url
            }
        )
        downloadRetryManager.resumePendingMapJobIfNeeded()
        let firstDownloadAttemptCompleted = await waitForMapTaskCompletion(downloadRetryManager)
        assert(firstDownloadAttemptCompleted, "failed download attempt should stop cleanly")
        assert(downloadRetryManager.hasPendingMapJob, "failed download remains recoverable")
        assertEqual(downloadRetryManager.downloadURL, nil, "failed signed URL is discarded")
        assert(
            rejectedTemporaryURLs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) },
            "mismatched downloaded archive is removed"
        )
        assertEqual(
            try? Data(contentsOf: downloadRetryPack),
            originalDownloadRetryPackData,
            "wrong-map replacement preserves the existing cached map"
        )

        downloadRetryManager.resumePendingMapJobIfNeeded()
        let corruptAttemptDeadline = Date().addingTimeInterval(3)
        while downloadURLIssueCount < 2 && Date() < corruptAttemptDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let corruptDownloadAttemptCompleted = await waitForMapTaskCompletion(downloadRetryManager)
        assert(corruptDownloadAttemptCompleted, "corrupt download attempt should stop cleanly")
        assert(downloadRetryManager.hasPendingMapJob, "corrupt download remains recoverable")
        assertEqual(downloadRetryManager.downloadURL, nil, "corrupt download URL is discarded")
        assert(
            rejectedTemporaryURLs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) },
            "hash-mismatched archive is removed"
        )
        assertEqual(
            try? Data(contentsOf: downloadRetryPack),
            originalDownloadRetryPackData,
            "corrupt replacement preserves the existing cached map"
        )

        downloadRetryManager.resumePendingMapJobIfNeeded()
        let retryDeadline = Date().addingTimeInterval(3)
        while downloadURLIssueCount < 3 && Date() < retryDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let retriedDownloadCompleted = await waitForMapTaskCompletion(downloadRetryManager)
        assert(retriedDownloadCompleted, "download retry should complete")
        assertEqual(downloadURLIssueCount, 3, "each download retry obtains a fresh exact-job URL")
        assertEqual(packDownloadAttemptCount, 3, "download retry performs a clean third transfer")
        assert(!downloadRetryManager.hasPendingMapJob, "successful download retry clears recovery state")
        assertEqual(
            downloadRetryManager.displayName(forCachedPack: downloadRetryPack),
            "Shanghai Riverside",
            "same-map replacement preserves the user rename"
        )
        assertEqual(
            SavedMapArtifactMetadataStore.load(for: downloadRetryPack)?.displayName,
            "Shanghai Riverside",
            "same-map replacement persists the user rename in artifact metadata"
        )
        assertEqual(
            SavedMapArtifactMetadataStore.load(for: downloadRetryPack)?.userDefinedDisplayName,
            true,
            "same-map replacement preserves explicit user-name provenance"
        )
        downloadRetryManager.deleteCachedPack(at: downloadRetryPack)

        let stalledSuite = "offline-map-stalled-retry-\(UUID().uuidString)"
        let stalledDefaults = UserDefaults(suiteName: stalledSuite)!
        defer { stalledDefaults.removePersistentDomain(forName: stalledSuite) }
        stalledDefaults.set(
            "https://stalled-retry.example",
            forKey: "offlineMap.serverURL"
        )
        OfflineMapJobPersistence.save(
            jobId: "job-stalled-retry",
            serverURLString: "https://stalled-retry.example",
            defaults: stalledDefaults
        )
        let stalledCache = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "offline-map-stalled-retry-cache-\(UUID().uuidString)",
                isDirectory: true
            )
        defer { try? FileManager.default.removeItem(at: stalledCache) }
        var stalledDownloadURLCount = 0
        var stalledPackAttemptCount = 0
        OfflineMapTestURLProtocol.configure { request in
            if request.url?.path == "/v1/map-jobs/job-stalled-retry" {
                return (
                    200,
                    jobData(
                        jobId: "job-stalled-retry",
                        mapId: "map-stalled-retry",
                        sourceRegionName: "Shanghai"
                    )
                )
            }
            if request.url?.path == "/v1/map-packs/map-stalled-retry/download-url" {
                stalledDownloadURLCount += 1
                return (
                    200,
                    try! JSONSerialization.data(withJSONObject: [
                        "mapId": "map-stalled-retry",
                        "url": "/downloads/map-stalled-retry-\(stalledDownloadURLCount).zip",
                        "expiresAt": 2_000_000_000,
                        "expiresInSeconds": 900,
                    ])
                )
            }
            return (404, Data())
        }
        // A map file that stops arriving does not fail: the transfer waits
        // for the connection. The looks at it are what notice.
        final class StalledTransferProbe {
            weak var manager: OfflineMapManager?
            var waitingAtEachLook: [Bool] = []
        }
        let stalledProbe = StalledTransferProbe()
        let stalledManager = OfflineMapManager(
            defaults: stalledDefaults,
            mapPlatformSession: session,
            cacheDirectory: stalledCache,
            packDownload: { _, _, onProgress, onByteProgress in
                stalledPackAttemptCount += 1
                if stalledPackAttemptCount == 1 {
                    onProgress(0.49)
                    onByteProgress(
                        OfflineMapByteProgress(
                            completedBytes: 49,
                            totalBytes: 100
                        )
                    )
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                    throw URLError(.timedOut)
                }
                onProgress(1)
                onByteProgress(
                    OfflineMapByteProgress(
                        completedBytes: 100,
                        totalBytes: 100
                    )
                )
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension("zip")
                try packData(mapId: "map-stalled-retry").write(to: url)
                return url
            },
            mapServerRetrySleep: { _ in
                if let manager = stalledProbe.manager {
                    stalledProbe.waitingAtEachLook.append(manager.isWaitingForMapServer)
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        )
        stalledProbe.manager = stalledManager
        stalledManager.resumePendingMapJobIfNeeded()
        let stalledDeadline = Date().addingTimeInterval(3)
        while stalledManager.downloadByteProgress?.percentage != 49,
              Date() < stalledDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        assertEqual(
            stalledManager.downloadByteProgress?.percentage,
            49,
            "the fixture reaches the same visible stalled state as production"
        )
        for _ in 0..<300 where !stalledManager.isWaitingForMapServer {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        assert(
            stalledManager.isWaitingForMapServer && stalledManager.isBusy,
            "a map file that stops arriving counts as waiting while its download stays busy"
        )
        assert(
            stalledProbe.waitingAtEachLook
                .prefix(OfflineMapFileTransferStall.stalledChecks)
                .allSatisfy { !$0 },
            "a map file is not called stalled before three looks have seen no new byte"
        )
        let stalledHoldsDevicePrompt = OfflineMapOnboardingPolicy.mapWorkHoldsDevicePrompt(
            isBusy: stalledManager.isBusy,
            hasPendingMapJob: stalledManager.hasPendingMapJob,
            hasCurrentJob: stalledManager.currentJob != nil,
            hasDownloadedPack: stalledManager.downloadedPackURL != nil,
            hasError: stalledManager.errorMessage != nil,
            jobEndedForGood: stalledManager.hasTerminalMapJobFailure
        )
        assert(
            stalledHoldsDevicePrompt,
            "a stalled map file still holds the download offer"
        )
        assert(
            !OfflineMapOnboardingPolicy.mapWorkHoldsMapSwitchPrompt(
                holdsDevicePrompt: stalledHoldsDevicePrompt,
                isWaitingForMapServer: stalledManager.isWaitingForMapServer,
                hasDownloadedPack: stalledManager.downloadedPackURL != nil
            ),
            "a stalled map file lets Switch Bicino map? through"
        )
        stalledManager.retryPendingMapJob()
        let stalledRetryCompleted = await waitForMapTaskCompletion(
            stalledManager,
            timeout: 5
        )
        assert(stalledRetryCompleted, "retry cancels the stalled attempt and finishes")
        assertEqual(
            stalledDownloadURLCount,
            2,
            "retry obtains a fresh signed URL for the same pending job"
        )
        assertEqual(
            stalledPackAttemptCount,
            2,
            "retry starts exactly one replacement transfer"
        )
        assert(
            !stalledManager.hasPendingMapJob,
            "successful replacement clears the durable pending lock"
        )
        assertEqual(
            stalledManager.downloadProgress,
            1,
            "replacement progress reaches completion instead of retaining 49 percent"
        )
        assert(
            !stalledManager.isWaitingForMapServer,
            "a map file that has arrived no longer counts as waiting"
        )
        if let url = stalledManager.downloadedPackURL {
            stalledManager.deleteCachedPack(at: url)
        }

        let retrySuite = "offline-map-discovery-retry-\(UUID().uuidString)"
        let retryDefaults = UserDefaults(suiteName: retrySuite)!
        defer { retryDefaults.removePersistentDomain(forName: retrySuite) }
        retryDefaults.set("https://retry.example", forKey: "offlineMap.serverURL")
        let retryCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-retry-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: retryCache) }
        let retryManager = OfflineMapManager(
            defaults: retryDefaults,
            mapPlatformSession: session,
            cacheDirectory: retryCache
        )
        OfflineMapTestURLProtocol.configure { _ in
            throw URLError(.notConnectedToInternet)
        }
        retryManager.resumePendingMapJobIfNeeded()
        let retryStarted = await waitForMapBusyState(retryManager, expected: true)
        assert(retryStarted, "transient launch discovery enters a retryable busy state")
        assert(retryManager.hasPendingMapJob, "transient launch discovery exposes pause and resume")
        retryManager.pausePendingMapJob()
        let retryPaused = await waitForMapBusyState(retryManager, expected: false)
        assert(retryPaused, "server recovery retry can be paused")
        assert(retryManager.hasPendingMapJob, "paused discovery remains resumable")
        retryManager.forgetPendingMapJob()
        assert(!retryManager.hasPendingMapJob, "paused discovery can be explicitly forgotten")
        let relaunchedRetryManager = OfflineMapManager(
            defaults: retryDefaults,
            mapPlatformSession: session,
            cacheDirectory: retryCache
        )
        OfflineMapTestURLProtocol.configure { request in
            if request.url?.path == "/v1/map-jobs" {
                let oldJob = try! JSONSerialization.jsonObject(
                    with: jobData(
                        jobId: "job-forgotten-before-discovery",
                        mapId: "map-forgotten-before-discovery",
                        installationId: relaunchedRetryManager.clientInstallationId,
                        createdAt: "1970-01-01T00:00:00Z"
                    )
                )
                return (200, try! JSONSerialization.data(withJSONObject: ["jobs": [oldJob]]))
            }
            return (404, Data())
        }
        relaunchedRetryManager.resumePendingMapJobIfNeeded()
        let forgottenDeadline = Date().addingTimeInterval(3)
        while relaunchedRetryManager.hasPendingMapJob && Date() < forgottenDeadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        assert(
            !relaunchedRetryManager.hasPendingMapJob,
            "forgotten discovery cutoff survives relaunch"
        )
        assertEqual(
            relaunchedRetryManager.currentJob,
            nil,
            "durable forget does not rediscover server jobs that already existed"
        )
        assert(!relaunchedRetryManager.isBusy, "durable forget leaves the app ready for a new map")
        assert(
            !OfflineMapRecoveryHistory.shouldForgetNextDiscovery(
                serverURLString: "https://retry.example",
                defaults: retryDefaults
            ),
            "successful discovery consumes the forget marker"
        )

        let futureDiscoveryManager = OfflineMapManager(
            defaults: retryDefaults,
            mapPlatformSession: session,
            cacheDirectory: retryCache,
            packDownload: { _, _, onProgress, _ in
                onProgress(1)
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension("zip")
                try packData(mapId: "map-created-after-forget").write(to: url)
                return url
            }
        )
        OfflineMapTestURLProtocol.configure { request in
            if request.url?.path == "/v1/map-jobs" {
                let futureJob = try! JSONSerialization.jsonObject(
                    with: jobData(
                        jobId: "job-created-after-forget",
                        mapId: "map-created-after-forget",
                        installationId: futureDiscoveryManager.clientInstallationId,
                        createdAt: "2099-01-01T00:00:00Z"
                    )
                )
                return (200, try! JSONSerialization.data(withJSONObject: ["jobs": [futureJob]]))
            }
            if request.url?.path == "/v1/map-jobs/job-created-after-forget" {
                return (200, jobData(jobId: "job-created-after-forget", mapId: "map-created-after-forget"))
            }
            if request.url?.path == "/v1/map-packs/map-created-after-forget/download-url" {
                return (200, downloadURLData(mapId: "map-created-after-forget"))
            }
            return (404, Data())
        }
        futureDiscoveryManager.resumePendingMapJobIfNeeded()
        let futureDiscoveryCompleted = await waitForMapTaskCompletion(futureDiscoveryManager)
        assert(futureDiscoveryCompleted, "later same-server discovery should complete")
        assert(
            futureDiscoveryManager.downloadedPackURL != nil,
            "one-shot forget does not suppress a map created later"
        )
        if let url = futureDiscoveryManager.downloadedPackURL {
            futureDiscoveryManager.deleteCachedPack(at: url)
        }

        let launch401Suite = "offline-map-launch-401-\(UUID().uuidString)"
        let launch401Defaults = UserDefaults(suiteName: launch401Suite)!
        defer { launch401Defaults.removePersistentDomain(forName: launch401Suite) }
        launch401Defaults.set("https://launch-401.example", forKey: "offlineMap.serverURL")
        let launch401Cache = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-launch-401-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: launch401Cache) }
        let launch401Manager = OfflineMapManager(
            defaults: launch401Defaults,
            mapPlatformSession: session,
            cacheDirectory: launch401Cache
        )
        OfflineMapTestURLProtocol.configure { _ in (401, Data("unauthorized".utf8)) }
        launch401Manager.resumePendingMapJobIfNeeded()
        let launch401Completed = await waitForMapTaskCompletion(launch401Manager)
        assert(launch401Completed, "nonretryable launch discovery should stop")
        assert(launch401Manager.errorMessage?.contains("401") == true, "launch 401 is visible")
        assert(launch401Manager.hasPendingMapJob, "launch 401 remains explicitly dismissible")
        launch401Manager.forgetPendingMapJob()
        assert(!launch401Manager.hasPendingMapJob, "launch 401 escape hatch clears recovery state")

        let deferred401Suite = "offline-map-deferred-refresh-401-\(UUID().uuidString)"
        let deferred401Defaults = UserDefaults(suiteName: deferred401Suite)!
        defer { deferred401Defaults.removePersistentDomain(forName: deferred401Suite) }
        let deferred401Server = "https://deferred-refresh-401.example"
        let staleCredential = OfflineMapInstallationCredential(
            clientInstallationId: "inst_v2_1234567890abcdef1234567890abcdef",
            clientInstallationToken: "v1." + String(repeating: "A", count: 43)
        )
        let replacementCredential = OfflineMapInstallationCredential(
            clientInstallationId: "inst_v2_abcdef1234567890abcdef1234567890",
            clientInstallationToken: "v1." + String(repeating: "B", count: 43)
        )
        deferred401Defaults.set(deferred401Server, forKey: "offlineMap.serverURL")
        try! OfflineMapInstallationCredentialStore(defaults: deferred401Defaults).save(
            staleCredential,
            serverURLString: deferred401Server
        )
        OfflineMapInstallationRefreshBackoff.deferRefresh(
            serverURLString: deferred401Server,
            defaults: deferred401Defaults
        )
        var deferred401RegistrationCount = 0
        OfflineMapTestURLProtocol.configure { request in
            if request.url?.path == "/v1/installations" {
                deferred401RegistrationCount += 1
                if request.url?.query != nil {
                    return (401, Data("retired installation token".utf8))
                }
                return (200, try! JSONEncoder().encode(replacementCredential))
            }
            if request.url?.path == "/v1/map-jobs" {
                if request.value(forHTTPHeaderField: "X-Installation-Token") ==
                    staleCredential.clientInstallationToken {
                    return (401, Data("retired installation token".utf8))
                }
                return (
                    200,
                    try! JSONSerialization.data(withJSONObject: ["jobs": []])
                )
            }
            return (404, Data())
        }
        let deferred401Manager = OfflineMapManager(
            defaults: deferred401Defaults,
            mapPlatformSession: session
        )
        deferred401Manager.resumePendingMapJobIfNeeded()
        let deferred401Deadline = Date().addingTimeInterval(3)
        var deferred401Completed = false
        while Date() < deferred401Deadline {
            let savedCredential = OfflineMapInstallationCredentialStore(
                defaults: deferred401Defaults
            ).load(serverURLString: deferred401Server)
            if savedCredential == replacementCredential && !deferred401Manager.isBusy {
                deferred401Completed = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        assert(deferred401Completed, "deferred refresh recovers when its token is retired")
        assertEqual(
            deferred401RegistrationCount,
            2,
            "401 validation bypasses backoff, then issues one replacement credential"
        )
        assertEqual(
            OfflineMapInstallationCredentialStore(defaults: deferred401Defaults).load(
                serverURLString: deferred401Server
            ),
            replacementCredential,
            "401 during refresh backoff persists a usable replacement credential"
        )

        let persisted401Suite = "offline-map-persisted-401-\(UUID().uuidString)"
        let persisted401Defaults = UserDefaults(suiteName: persisted401Suite)!
        defer { persisted401Defaults.removePersistentDomain(forName: persisted401Suite) }
        OfflineMapJobPersistence.save(
            jobId: "job-persisted-401",
            serverURLString: "https://persisted-401.example",
            defaults: persisted401Defaults
        )
        let persisted401Cache = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-persisted-401-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: persisted401Cache) }
        let persisted401Manager = OfflineMapManager(
            defaults: persisted401Defaults,
            mapPlatformSession: session,
            cacheDirectory: persisted401Cache
        )
        OfflineMapTestURLProtocol.configure { _ in (401, Data("unauthorized".utf8)) }
        persisted401Manager.resumePendingMapJobIfNeeded()
        let persisted401Completed = await waitForMapTaskCompletion(persisted401Manager)
        assert(persisted401Completed, "persisted 401 should stop without spinning")
        assert(persisted401Manager.hasPendingMapJob, "persisted 401 retains the recoverable job ID")
        persisted401Manager.forgetPendingMapJob()
        assert(!persisted401Manager.hasPendingMapJob, "persisted 401 can be forgotten")

        let persisted404Suite = "offline-map-persisted-404-\(UUID().uuidString)"
        let persisted404Defaults = UserDefaults(suiteName: persisted404Suite)!
        defer { persisted404Defaults.removePersistentDomain(forName: persisted404Suite) }
        OfflineMapJobPersistence.save(
            jobId: "job-persisted-404",
            serverURLString: "https://persisted-404.example",
            defaults: persisted404Defaults
        )
        let persisted404Cache = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-persisted-404-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: persisted404Cache) }
        let persisted404Manager = OfflineMapManager(
            defaults: persisted404Defaults,
            mapPlatformSession: session,
            cacheDirectory: persisted404Cache
        )
        OfflineMapTestURLProtocol.configure { _ in (404, Data("missing".utf8)) }
        persisted404Manager.resumePendingMapJobIfNeeded()
        let persisted404Completed = await waitForMapTaskCompletion(persisted404Manager)
        assert(persisted404Completed, "persisted 404 should stop")
        assert(!persisted404Manager.hasPendingMapJob, "persisted 404 clears stale durable state")
        assert(persisted404Manager.errorMessage?.contains("404") == true, "persisted 404 is visible")

        let failedSuite = "offline-map-persisted-failure-\(UUID().uuidString)"
        let failedDefaults = UserDefaults(suiteName: failedSuite)!
        defer { failedDefaults.removePersistentDomain(forName: failedSuite) }
        let failedServer = "https://persisted-failure.example"
        let failedInstallationID = "inst_v2_1234567890abcdef1234567890abcdef"
        failedDefaults.set(failedServer, forKey: "offlineMap.serverURL")
        failedDefaults.set(failedInstallationID, forKey: "offlineMap.clientInstallationId")
        try! OfflineMapInstallationCredentialStore(defaults: failedDefaults).save(
            OfflineMapInstallationCredential(
                clientInstallationId: failedInstallationID,
                clientInstallationToken: "v1." + String(repeating: "C", count: 43)
            ),
            serverURLString: failedServer
        )
        OfflineMapJobPersistence.save(
            jobId: "job-persisted-failure",
            serverURLString: failedServer,
            defaults: failedDefaults
        )
        let failedResponse = try! JSONSerialization.data(withJSONObject: [
            "jobId": "job-persisted-failure",
            "status": "failed",
            "errorCode": "building_relation_incomplete",
            "error": "selected building relation closure is incomplete",
            "sourceRegion": [
                "id": "geofabrik-asia-china",
                "name": "Sichuan",
                "provider": "geofabrik",
            ],
        ])
        OfflineMapTestURLProtocol.configure { request in
            if request.url?.path == "/v1/map-jobs/job-persisted-failure" {
                return (200, failedResponse)
            }
            return (404, Data())
        }
        let failedManager = OfflineMapManager(
            defaults: failedDefaults,
            mapPlatformSession: session
        )
        failedManager.resumePendingMapJobIfNeeded()
        let failedJobStopped = await waitForMapTaskCompletion(failedManager)
        assert(failedJobStopped, "failed job recovery should stop")
        assert(failedManager.hasPendingMapJob, "terminal failure stays visible in Saved Maps")
        assert(failedManager.hasTerminalMapJobFailure, "terminal failure is not retryable")
        assertEqual(failedManager.currentJob?.sourceRegion?.name, "Sichuan", "failed map keeps its name")
        assert(
            failedManager.errorMessage?.contains("Some buildings") == true,
            "failed map keeps the actionable server error"
        )

        let relaunchedFailedManager = OfflineMapManager(
            defaults: failedDefaults,
            mapPlatformSession: session
        )
        relaunchedFailedManager.resumePendingMapJobIfNeeded()
        let relaunchedFailedJobStopped = await waitForMapTaskCompletion(relaunchedFailedManager)
        assert(
            relaunchedFailedJobStopped,
            "failed job recovery should also stop after relaunch"
        )
        assert(relaunchedFailedManager.hasPendingMapJob, "failed map survives app relaunch")
        assert(relaunchedFailedManager.hasTerminalMapJobFailure, "relaunch restores terminal state")

        // The ended state is kept on the phone, so a relaunch shows it without
        // the server and asks the server only in the background.
        func endedJobRequestCount(_ jobId: String) -> Int {
            OfflineMapTestURLProtocol.requests().filter {
                $0.url?.path == "/v1/map-jobs/\(jobId)"
            }.count
        }
        func waitForEndedJobRequest(_ jobId: String, moreThan count: Int) async -> Bool {
            for _ in 0..<300 {
                if endedJobRequestCount(jobId) > count { return true }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return false
        }
        func holdsDevicePrompt(_ manager: OfflineMapManager) -> Bool {
            OfflineMapOnboardingPolicy.mapWorkHoldsDevicePrompt(
                isBusy: manager.isBusy,
                hasPendingMapJob: manager.hasPendingMapJob,
                hasCurrentJob: manager.currentJob != nil,
                hasDownloadedPack: manager.downloadedPackURL != nil,
                hasError: manager.errorMessage != nil,
                jobEndedForGood: manager.hasTerminalMapJobFailure
            )
        }
        assert(
            OfflineMapJobPersistence.endedJobData(defaults: failedDefaults) != nil,
            "a download the server ended is recorded for the next launch"
        )
        let agreedRecheck = await waitForEndedJobRequest("job-persisted-failure", moreThan: 1)
        assert(agreedRecheck, "a relaunch still asks the server about the ended download")
        try? await Task.sleep(nanoseconds: 100_000_000)
        assert(
            relaunchedFailedManager.hasTerminalMapJobFailure && !relaunchedFailedManager.isBusy,
            "the ended download stays ended while the server agrees"
        )
        assert(
            OfflineMapJobPersistence.endedJobData(defaults: failedDefaults) != nil,
            "the record stays while the server agrees"
        )

        OfflineMapTestURLProtocol.configure { _ in throw URLError(.notConnectedToInternet) }
        let offlineRelaunchManager = OfflineMapManager(
            defaults: failedDefaults,
            mapPlatformSession: session
        )
        offlineRelaunchManager.resumePendingMapJobIfNeeded()
        assert(
            offlineRelaunchManager.hasTerminalMapJobFailure,
            "an offline relaunch shows the ended download at once"
        )
        assert(
            !offlineRelaunchManager.isBusy && !offlineRelaunchManager.isMapJobProcessing,
            "an ended download is not shown as running after an offline relaunch"
        )
        assert(offlineRelaunchManager.hasPendingMapJob, "the ended download stays in Saved Maps offline")
        assertEqual(
            offlineRelaunchManager.currentJob?.sourceRegion?.name,
            "Sichuan",
            "the ended download keeps its name offline"
        )
        assert(
            offlineRelaunchManager.errorMessage?.contains("Some buildings") == true,
            "the ended download keeps the server's reason offline"
        )
        assert(
            !holdsDevicePrompt(offlineRelaunchManager),
            "an ended download does not hold the Bicino map prompts after an offline relaunch"
        )
        // Offline the check already stops at the installation request.
        func offlineRecheckAttempts() -> Int {
            OfflineMapTestURLProtocol.requests().filter {
                $0.url?.path == "/v1/installations" ||
                    $0.url?.path == "/v1/map-jobs/job-persisted-failure"
            }.count
        }
        var offlineRecheck = false
        for _ in 0..<300 where !offlineRecheck {
            offlineRecheck = offlineRecheckAttempts() > 0
            if !offlineRecheck { try? await Task.sleep(nanoseconds: 10_000_000) }
        }
        assert(offlineRecheck, "the offline relaunch tries the server in the background")
        try? await Task.sleep(nanoseconds: 200_000_000)
        assert(
            !offlineRelaunchManager.isBusy && offlineRelaunchManager.hasTerminalMapJobFailure,
            "an unreachable server leaves the ended download as it is"
        )
        assert(!holdsDevicePrompt(offlineRelaunchManager), "the prompts stay free while offline")
        assertEqual(offlineRecheckAttempts(), 1, "the background check is not retried in a loop")
        assert(
            OfflineMapJobPersistence.endedJobData(defaults: failedDefaults) != nil,
            "an unreachable server leaves the record"
        )

        relaunchedFailedManager.forgetPendingMapJob()
        assert(!relaunchedFailedManager.hasPendingMapJob, "failed map can be explicitly discarded")
        assert(
            OfflineMapJobPersistence.endedJobData(defaults: failedDefaults) == nil,
            "discarding the ended download drops its record"
        )

        func endedJobResponse(_ jobId: String, status: String) -> Data {
            var job: [String: Any] = [
                "jobId": jobId,
                "status": status,
                "sourceRegion": [
                    "id": "geofabrik-asia-china",
                    "name": "Sichuan",
                    "provider": "geofabrik",
                ],
            ]
            if status == "failed" {
                job["errorCode"] = "source_cache_unavailable"
                job["error"] = "source cache unavailable"
                job["attempts"] = 1
                job["maxAttempts"] = 1
                // A drawn area: the card in Saved Maps reads its size and
                // label from these.
                job["userLabel"] = "Weekend loop"
                job["geometry"] = [
                    "mode": "bbox",
                    "bounds": [104.0, 30.5, 104.25, 30.75],
                    "areaKm2": 46.5,
                    "vertexCount": 4,
                    "routePointCount": 0,
                ] as [String: Any]
            }
            return try! JSONSerialization.data(withJSONObject: job)
        }
        func seedEndedDownload(_ jobId: String) async {
            OfflineMapJobPersistence.save(
                jobId: jobId,
                serverURLString: failedServer,
                defaults: failedDefaults
            )
            let response = endedJobResponse(jobId, status: "failed")
            OfflineMapTestURLProtocol.configure { request in
                request.url?.path == "/v1/map-jobs/\(jobId)" ? (200, response) : (404, Data())
            }
            let manager = OfflineMapManager(defaults: failedDefaults, mapPlatformSession: session)
            manager.resumePendingMapJobIfNeeded()
            let stopped = await waitForMapTaskCompletion(manager)
            assert(
                stopped && OfflineMapJobPersistence.endedJobData(defaults: failedDefaults) != nil,
                "\(jobId) ends on the server and is recorded"
            )
        }

        // The server can put a failed download back in its queue. The record
        // must not hide that.
        await seedEndedDownload("job-revived")
        let revivedResponse = endedJobResponse("job-revived", status: "converting_features")
        OfflineMapTestURLProtocol.configure { request in
            request.url?.path == "/v1/map-jobs/job-revived" ? (200, revivedResponse) : (404, Data())
        }
        let revivedManager = OfflineMapManager(defaults: failedDefaults, mapPlatformSession: session)
        revivedManager.resumePendingMapJobIfNeeded()
        assert(revivedManager.hasTerminalMapJobFailure, "the last known state shows first")
        assertEqual(
            revivedManager.currentJob?.geometry,
            OfflineMapJobGeometry(
                mode: "bbox",
                bounds: [104.0, 30.5, 104.25, 30.75],
                areaKm2: 46.5,
                vertexCount: 4,
                routePointCount: 0
            ),
            "the ended download keeps its drawn area"
        )
        assertEqual(
            revivedManager.currentJob?.userLabel,
            "Weekend loop",
            "the ended download keeps its label"
        )
        assertEqual(
            revivedManager.currentJob?.errorCode,
            "source_cache_unavailable",
            "the ended download keeps the server's error code"
        )
        var revived = false
        for _ in 0..<300 where !revived {
            revived = !revivedManager.hasTerminalMapJobFailure
            if !revived { try? await Task.sleep(nanoseconds: 10_000_000) }
        }
        assert(revived, "a download the server runs again leaves the ended state")
        assertEqual(
            revivedManager.currentJob?.status,
            "converting_features",
            "a revived download shows the server's state"
        )
        assert(
            OfflineMapJobPersistence.endedJobData(defaults: failedDefaults) == nil,
            "a revived download drops the ended record"
        )
        let revivedRecovering = await waitForMapBusyState(revivedManager, expected: true)
        assert(
            revivedRecovering && revivedManager.isMapJobProcessing,
            "the usual recovery takes over a revived download"
        )
        assert(revivedManager.errorMessage == nil, "a revived download drops the old failure reason")
        revivedManager.forgetPendingMapJob()
        assert(!revivedManager.hasPendingMapJob, "the revived download can be discarded")

        // A download the server no longer has goes through the usual recovery
        // as well, which forgets it.
        await seedEndedDownload("job-dropped")
        OfflineMapTestURLProtocol.configure { _ in (404, Data("missing".utf8)) }
        let droppedManager = OfflineMapManager(defaults: failedDefaults, mapPlatformSession: session)
        droppedManager.resumePendingMapJobIfNeeded()
        assert(droppedManager.hasTerminalMapJobFailure, "the last known state shows first")
        var dropped = false
        for _ in 0..<300 where !dropped {
            dropped = !droppedManager.hasPendingMapJob
            if !dropped { try? await Task.sleep(nanoseconds: 10_000_000) }
        }
        assert(dropped, "a download the server no longer has is forgotten")
        assert(
            OfflineMapJobPersistence.endedJobData(defaults: failedDefaults) == nil,
            "a forgotten download leaves no ended record"
        )

        // A download that is still under way cannot move while the map server
        // is out of reach. It keeps the download offer away, but after two
        // failed attempts in a row it lets "Switch Bicino map?" through: the
        // other map is on the Bicino's card and needs no connection.
        func holdsMapSwitchPrompt(_ manager: OfflineMapManager) -> Bool {
            OfflineMapOnboardingPolicy.mapWorkHoldsMapSwitchPrompt(
                holdsDevicePrompt: holdsDevicePrompt(manager),
                isWaitingForMapServer: manager.isWaitingForMapServer,
                hasDownloadedPack: manager.downloadedPackURL != nil
            )
        }
        func waitForMapServerWait(_ manager: OfflineMapManager, expected: Bool) async -> Bool {
            for _ in 0..<300 where manager.isWaitingForMapServer != expected {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return manager.isWaitingForMapServer == expected
        }
        final class MapServerWaitProbe {
            weak var manager: OfflineMapManager?
            var waitingAtEachWait: [Bool] = []
        }
        OfflineMapJobPersistence.save(
            jobId: "job-waiting",
            serverURLString: failedServer,
            defaults: failedDefaults
        )
        OfflineMapTestURLProtocol.configure { _ in throw URLError(.notConnectedToInternet) }
        let waitProbe = MapServerWaitProbe()
        let waitingManager = OfflineMapManager(
            defaults: failedDefaults,
            mapPlatformSession: session,
            mapServerRetrySleep: { _ in
                if let manager = waitProbe.manager {
                    waitProbe.waitingAtEachWait.append(manager.isWaitingForMapServer)
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        )
        waitProbe.manager = waitingManager
        waitingManager.resumePendingMapJobIfNeeded()
        let outOfReach = await waitForMapServerWait(waitingManager, expected: true)
        assert(outOfReach, "a download whose attempts keep failing waits for the map server")
        assertEqual(
            Array(waitProbe.waitingAtEachWait.prefix(2)),
            [false, true],
            "one failed attempt does not count as out of reach; the second in a row does"
        )
        assert(
            waitingManager.isBusy && !waitingManager.hasTerminalMapJobFailure &&
                holdsDevicePrompt(waitingManager),
            "a download that waits for the map server still holds the download offer"
        )
        assert(
            !holdsMapSwitchPrompt(waitingManager),
            "a download that only waits for the map server lets Switch Bicino map? through"
        )

        let preparingResponse = endedJobResponse("job-waiting", status: "converting_features")
        OfflineMapTestURLProtocol.configure { request in
            request.url?.path == "/v1/map-jobs/job-waiting" ? (200, preparingResponse) : (404, Data())
        }
        let reachedAgain = await waitForMapServerWait(waitingManager, expected: false)
        var preparing = false
        for _ in 0..<300 where !preparing {
            preparing = waitingManager.currentJob?.status == "converting_features"
            if !preparing { try? await Task.sleep(nanoseconds: 10_000_000) }
        }
        assert(reachedAgain && preparing, "the download goes on when the map server answers again")
        assert(
            waitingManager.isBusy && holdsMapSwitchPrompt(waitingManager),
            "a download the map server is preparing holds Switch Bicino map? again"
        )

        OfflineMapTestURLProtocol.configure { _ in throw URLError(.notConnectedToInternet) }
        let outOfReachAgain = await waitForMapServerWait(waitingManager, expected: true)
        assert(
            outOfReachAgain && !holdsMapSwitchPrompt(waitingManager),
            "losing the map server during preparation lets the switch prompt through again"
        )
        waitingManager.pausePendingMapJob()
        let pausedWaiting = await waitForMapBusyState(waitingManager, expected: false)
        assert(
            pausedWaiting && !waitingManager.isWaitingForMapServer,
            "a paused download no longer waits for the map server"
        )
        assert(
            waitingManager.hasPendingMapJob && holdsMapSwitchPrompt(waitingManager),
            "a paused download can be resumed and holds both prompts"
        )
        waitingManager.forgetPendingMapJob()
        assert(!waitingManager.hasPendingMapJob, "the waiting download can be discarded")

        let endedRecordSuite = "offline-map-ended-record-\(UUID().uuidString)"
        let endedRecordDefaults = UserDefaults(suiteName: endedRecordSuite)!
        defer { endedRecordDefaults.removePersistentDomain(forName: endedRecordSuite) }
        OfflineMapJobPersistence.save(jobId: "job-a", defaults: endedRecordDefaults)
        OfflineMapJobPersistence.saveEndedJobData(
            endedJobResponse("job-a", status: "failed"),
            defaults: endedRecordDefaults
        )
        OfflineMapJobPersistence.save(
            jobId: "job-a",
            installOnDevice: true,
            defaults: endedRecordDefaults
        )
        assert(
            OfflineMapJobPersistence.endedJobData(defaults: endedRecordDefaults) != nil,
            "saving the same download again keeps its ended record"
        )
        OfflineMapJobPersistence.save(jobId: "job-b", defaults: endedRecordDefaults)
        assert(
            OfflineMapJobPersistence.endedJobData(defaults: endedRecordDefaults) == nil,
            "another download never inherits an ended record"
        )
        OfflineMapJobPersistence.saveEndedJobData(
            endedJobResponse("job-a", status: "failed"),
            defaults: endedRecordDefaults
        )
        let strangerManager = OfflineMapManager(
            defaults: endedRecordDefaults,
            mapPlatformSession: session
        )
        OfflineMapTestURLProtocol.configure { _ in (404, Data("missing".utf8)) }
        strangerManager.resumePendingMapJobIfNeeded()
        assert(
            !strangerManager.hasTerminalMapJobFailure,
            "a record of another download is never shown for the active one"
        )
        _ = await waitForMapTaskCompletion(strangerManager)
    }

    @MainActor
    static func testOfflineMapPollerOutlivesLegacyAttemptLimit() async {
        guard let running = offlineMapJob(status: "converting_features"),
              let ready = offlineMapJob(status: "ready", mapId: "map-ready") else {
            assert(false, "poller test jobs should decode")
            return
        }
        var fetchCount = 0
        let result = try? await OfflineMapJobPoller.waitForReady(
            jobId: "long-job",
            pollIntervalNanoseconds: 0,
            fetch: { _ in
                fetchCount += 1
                return fetchCount <= 1_801 ? running : ready
            },
            sleep: { _ in },
            onUpdate: { _ in },
            onRetry: {}
        )

        assertEqual(fetchCount, 1_802, "poller continues beyond the former 1,800-attempt limit")
        assertEqual(result?.mapId, "map-ready", "poller returns the eventual ready map")
    }

    @MainActor
    static func testOfflineMapPollerRetriesTransientFailure() async {
        guard let ready = offlineMapJob(status: "ready", mapId: "map-ready") else {
            assert(false, "retry test job should decode")
            return
        }
        var fetchCount = 0
        var retryCount = 0
        var delays: [UInt64] = []
        let result = try? await OfflineMapJobPoller.waitForReady(
            jobId: "retry-job",
            pollIntervalNanoseconds: 0,
            fetch: { _ in
                fetchCount += 1
                if fetchCount == 1 {
                    throw URLError(.timedOut)
                }
                return ready
            },
            sleep: { delays.append($0) },
            onUpdate: { _ in },
            onRetry: { retryCount += 1 }
        )

        assertEqual(result?.mapId, "map-ready", "transient polling failure recovers")
        assertEqual(retryCount, 1, "transient polling failure reports reconnecting state")
        assertEqual(delays, [2_000_000_000], "first retry uses bounded backoff")
        assert(!OfflineMapPollingRetryPolicy.shouldRetry(
            OfflineMapPlatformError.serverStatus(401, "unauthorized")
        ), "authentication failures remain terminal")
    }

    @MainActor
    static func testOfflineMapPollerStopsOnTerminalAndCancellation() async {
        guard let failed = offlineMapJob(
            status: "failed",
            error: "selected building scope exceeds policy; jobId=failed-job",
            errorCode: "building_scope_exceeded"
        ),
              let running = offlineMapJob(status: "converting_features"),
              let exhausted = offlineMapJob(
                status: "failed",
                error: "worker failed; jobId=exhausted-job",
                errorCode: "map_build_failed"
              ),
              let cancelled = offlineMapJob(status: "cancelled"),
              let expired = offlineMapJob(status: "expired"),
              let legacyRetryFailure = offlineMapJob(
                status: "failed",
                error: "temporary worker failure; jobId=legacy-retry-job",
                errorCode: "map_build_failed",
                attempts: 1,
                maxAttempts: 3
              ),
              let queued = offlineMapJob(status: "queued", attempts: 1, maxAttempts: 3),
              let ready = offlineMapJob(status: "ready", mapId: "map-ready") else {
            assert(false, "terminal poller test jobs should decode")
            return
        }

        var legacyRetryFetchCount = 0
        let legacyRetryResult = try? await OfflineMapJobPoller.waitForReady(
            jobId: "legacy-retry-job",
            pollIntervalNanoseconds: 0,
            fetch: { _ in
                legacyRetryFetchCount += 1
                switch legacyRetryFetchCount {
                case 1...3: return legacyRetryFailure
                case 4: return queued
                default: return ready
                }
            },
            sleep: { _ in },
            onUpdate: { _ in },
            onRetry: {}
        )
        assertEqual(
            legacyRetryResult?.mapId,
            "map-ready",
            "poller tolerates the old worker's transient failed-to-queued transition"
        )
        assertEqual(
            legacyRetryFetchCount,
            5,
            "poller tolerates repeated legacy failures within the bounded grace window"
        )

        var inlineFailureFetchCount = 0
        var inlineFailureClock: TimeInterval = 0
        do {
            _ = try await OfflineMapJobPoller.waitForReady(
                jobId: "inline-failed-job",
                pollIntervalNanoseconds: 0,
                fetch: { _ in
                    inlineFailureFetchCount += 1
                    return legacyRetryFailure
                },
                sleep: { _ in },
                onUpdate: { _ in },
                onRetry: {},
                legacyFailedGraceSeconds: 1,
                monotonicNow: {
                    defer { inlineFailureClock += 2 }
                    return inlineFailureClock
                }
            )
            assert(false, "repeated legacy-shaped failure should be terminal")
        } catch OfflineMapPlatformError.mapJobFailed {
            assertEqual(
                inlineFailureFetchCount,
                2,
                "inline failure stops when the compatibility grace window ends"
            )
        } catch {
            assert(false, "repeated legacy-shaped failure should use platform error")
        }

        assert(exhausted.isTerminal, "a failed final attempt is terminal")

        do {
            _ = try await OfflineMapJobPoller.waitForReady(
                jobId: "failed-job",
                pollIntervalNanoseconds: 0,
                fetch: { _ in failed },
                sleep: { _ in },
                onUpdate: { _ in },
                onRetry: {}
            )
            assert(false, "terminal map job should throw")
        } catch OfflineMapPlatformError.mapJobFailed(let code, let message) {
            assertEqual(code, "building_scope_exceeded", "terminal map job preserves typed server code")
            assert(message.contains("selected building scope"), "terminal map job preserves diagnostic detail")
            let displayMessage = OfflineMapPlatformError
                .mapJobFailed(code: code, message: message)
                .localizedDescription
            assert(
                displayMessage.contains("Choose a smaller area"),
                "building scope failure provides an actionable recovery"
            )
            assert(
                !displayMessage.contains("jobId="),
                "building scope failure hides internal diagnostics from the user"
            )
        } catch {
            assert(false, "terminal map job should use platform error")
        }

        do {
            _ = try await OfflineMapJobPoller.waitForReady(
                jobId: "exhausted-job",
                pollIntervalNanoseconds: 0,
                fetch: { _ in exhausted },
                sleep: { _ in },
                onUpdate: { _ in },
                onRetry: {}
            )
            assert(false, "exhausted map job should throw")
        } catch OfflineMapPlatformError.mapJobFailed(let code, _) {
            assertEqual(code, "map_build_failed", "exhausted map job preserves its stable code")
        } catch {
            assert(false, "exhausted map job should use platform error")
        }

        do {
            _ = try await OfflineMapJobPoller.waitForReady(
                jobId: "cancelled-job",
                pollIntervalNanoseconds: 0,
                fetch: { _ in cancelled },
                sleep: { _ in },
                onUpdate: { _ in },
                onRetry: {}
            )
            assert(false, "cancelled map job should throw")
        } catch OfflineMapPlatformError.mapJobCancelled {
            assert(
                OfflineMapPlatformError.mapJobCancelled.localizedDescription
                    .contains("was cancelled"),
                "cancelled map job explains what happened"
            )
        } catch {
            assert(false, "cancelled map job should use its typed platform error")
        }

        do {
            _ = try await OfflineMapJobPoller.waitForReady(
                jobId: "expired-job",
                pollIntervalNanoseconds: 0,
                fetch: { _ in expired },
                sleep: { _ in },
                onUpdate: { _ in },
                onRetry: {}
            )
            assert(false, "expired map job should throw")
        } catch OfflineMapPlatformError.mapJobExpired {
            assert(
                OfflineMapPlatformError.mapJobExpired.localizedDescription
                    .contains("Start a new download"),
                "expired map job provides the recovery action"
            )
        } catch {
            assert(false, "expired map job should use its typed platform error")
        }

        do {
            _ = try await OfflineMapJobPoller.waitForReady(
                jobId: "cancel-job",
                pollIntervalNanoseconds: 0,
                fetch: { _ in running },
                sleep: { _ in throw CancellationError() },
                onUpdate: { _ in },
                onRetry: {}
            )
            assert(false, "cancelled polling should throw")
        } catch is CancellationError {
            // Expected.
        } catch {
            assert(false, "cancelled polling should preserve CancellationError")
        }
    }

    static func testOfflineMapJobFailureMessages() {
        let internalDiagnostic = "internal details; jobId=failed-job; /private/server/path"
        let expectations: [(String?, String)] = [
            ("building_scope_exceeded", "Choose a smaller area"),
            ("building_source_snapshot_changed", "Retry the same area"),
            ("building_artifact_too_large", "trying again won't help"),
            ("building_pathological_block", "leaves out the densest city centre"),
            ("poi_artifact_too_large", "too many places of interest"),
            ("source_cache_unavailable", "temporarily unavailable"),
            ("building_relation_incomplete", "Adjust the selected area slightly"),
            ("building_calibration_unavailable", "3D building data could not be prepared"),
            ("building_scope_policy_invalid", "temporarily misconfigured"),
            ("map_build_failed", "after several attempts"),
            ("map_stream_format_invalid", "generated map data was invalid"),
            ("map_stream_build_failed", "could not be prepared"),
            ("map_stream_signing_failed", "secured for download"),
            ("artifact_storage_failed", "stored for download"),
            ("future_failure_code", "couldn't build this map"),
            (nil, "couldn't build this map"),
        ]

        for (code, recoveryText) in expectations {
            let codeLabel = code ?? "missing code"
            let displayMessage = OfflineMapPlatformError
                .mapJobFailed(code: code, message: internalDiagnostic)
                .localizedDescription
            assert(
                displayMessage.contains(recoveryText),
                "\(codeLabel) provides actionable recovery guidance"
            )
            assert(
                !displayMessage.contains("jobId=") &&
                    !displayMessage.contains("/private/server/path"),
                "\(codeLabel) hides internal diagnostics from the user"
            )
        }
    }

    static func offlineMapJob(
        jobId: String? = nil,
        status: String,
        mapId: String? = nil,
        error: String? = nil,
        errorCode: String? = nil,
        attempts: Int? = nil,
        maxAttempts: Int? = nil,
        createdAt: String? = nil,
        updatedAt: String? = nil,
        clientInstallationId: String? = nil,
        clientRequestId: String? = nil,
        installOnDevice: Bool? = nil
    ) -> OfflineMapJob? {
        var payload: [String: Any] = ["jobId": jobId ?? "job-\(status)", "status": status]
        if let mapId { payload["mapId"] = mapId }
        if let error { payload["error"] = error }
        if let errorCode { payload["errorCode"] = errorCode }
        if let attempts { payload["attempts"] = attempts }
        if let maxAttempts { payload["maxAttempts"] = maxAttempts }
        if let createdAt { payload["createdAt"] = createdAt }
        if let updatedAt { payload["updatedAt"] = updatedAt }
        if let clientInstallationId { payload["clientInstallationId"] = clientInstallationId }
        if let clientRequestId { payload["clientRequestId"] = clientRequestId }
        if let installOnDevice { payload["installOnDevice"] = installOnDevice }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return try? JSONDecoder().decode(OfflineMapJob.self, from: data)
    }

    static func testOfflineMapCreateJobURLRequest() {
        let request = OfflineMapJobRequest
            .customBBox(
                OfflineMapBounds(minLon: 10, minLat: 20, maxLon: 11, maxLat: 21)
            )
            .identified(
                clientInstallationId: "installation-test",
                clientRequestId: "request-test-123",
                installOnDevice: false
            )
        guard let url = URL(string: "https://maps.example.com/api") else {
            assert(false, "base URL should parse")
            return
        }
        guard let urlRequest = try? OfflineMapPlatformClient.makeCreateJobURLRequest(
            baseURL: url,
            jobRequest: request
        ) else {
            assert(false, "create job URL request should build")
            return
        }
        assertEqual(urlRequest.url?.absoluteString, "https://maps.example.com/api/v1/map-jobs", "create job URL appends API path")
        assert(
            urlRequest.value(forHTTPHeaderField: "Authorization") == nil,
            "create job request contains no shared authorization token"
        )
        let body = String(data: urlRequest.httpBody ?? Data(), encoding: .utf8) ?? ""
        assert(body.contains("\"mode\":\"custom_bbox\""), "create job body includes mode")
        assert(body.contains("\"bbox\":[10,20,11,21]"), "create job body includes bbox")
        assert(body.contains("\"clientInstallationId\":\"installation-test\""), "create job body includes installation identity")
        assert(body.contains("\"clientRequestId\":\"request-test-123\""), "create job body includes request identity")
        assert(body.contains("\"installOnDevice\":false"), "create job body includes workflow intent")
    }

    static func testOfflineMapListJobsURLRequest() {
        guard let baseURL = URL(string: "https://maps.example.com/api"),
              let request = try? OfflineMapPlatformClient.makeListJobsURLRequest(
                baseURL: baseURL,
                clientInstallationId: "installation-test"
              ) else {
            assert(false, "list jobs URL request should build")
            return
        }

        assertEqual(
            request.url?.absoluteString,
            "https://maps.example.com/api/v1/map-jobs?clientInstallationId=installation-test",
            "list jobs request filters by installation identity"
        )
        assert(request.value(forHTTPHeaderField: "Authorization") == nil,
               "list jobs request contains no shared authorization token")
        guard let jobRequest = try? OfflineMapPlatformClient.makeInstallationScopedURLRequest(
            baseURL: baseURL,
            path: "/v1/map-jobs/job-12345678",
            method: "GET",
            clientInstallationId: "installation-test"
        ),
        let downloadRequest = try? OfflineMapPlatformClient.makeInstallationScopedURLRequest(
            baseURL: baseURL,
            path: "/v1/map-packs/map-12345678/download-url",
            method: "POST",
            clientInstallationId: "installation-test",
            additionalQueryItems: [
                URLQueryItem(name: "jobId", value: "job-12345678")
            ]
        ) else {
            assert(false, "installation-scoped requests should build")
            return
        }
        assertEqual(
            jobRequest.url?.absoluteString,
            "https://maps.example.com/api/v1/map-jobs/job-12345678?clientInstallationId=installation-test",
            "job polling is scoped to the installation"
        )
        assertEqual(downloadRequest.httpMethod, "POST", "download URL keeps its POST method")
        assert(
            downloadRequest.url?.query?.contains("clientInstallationId=installation-test") == true,
            "download URL lookup is scoped to the installation"
        )
        assert(
            downloadRequest.url?.query?.contains("jobId=job-12345678") == true,
            "download URL lookup stays bound to the recovered job"
        )
    }

    static func testOfflineMapDownloadReceiptSyncPolicy() {
        typealias Policy = OfflineMapDownloadReceiptSyncPolicy
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("receipt-policy-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let packURL = directory.appendingPathComponent("receipt-map.bmap")
        try! Data("map".utf8).write(to: packURL)
        var metadata = SavedMapArtifactMetadata(
            schemaVersion: 1, mapID: "receipt-map", displayName: "Receipt map",
            localArtifactFilename: packURL.lastPathComponent,
            streamFormatVersion: 1, rendererFormatVersion: 3,
            jobID: "expiredjob0000000001", serverURLString: "https://maps.example.com",
            clientInstallationID: "installation-test",
            primaryArtifact: nil, legacyArtifact: nil,
            lastTransferProtocol: nil, lastTransferStreamFormat: nil,
            lastTransferSessionID: nil, lastBackgroundTaskID: nil,
            lastDeviceSequence: nil, lastDeviceState: nil, lastDeviceStep: nil,
            lastDeviceStepCount: nil, lastDeviceProgress: nil,
            expectedActiveMapID: nil, expectedActiveSessionID: nil,
            lastTransferOutcome: "installed",
            downloadReceiptID: "receipt-12345678"
        )

        assertEqual(Policy.decision(for: metadata, jobStatus: "ready", now: now), .send,
                    "an unsettled receipt for a ready job is sent")
        for status in ["expired", "failed", "cancelled"] {
            assertEqual(Policy.decision(for: metadata, jobStatus: status, now: now),
                        .settleJobEnded,
                        "a receipt for an ended job settles without a request (\(status))")
        }
        assertEqual(Policy.decision(for: metadata, jobStatus: "converting_features", now: now),
                    .jobNotReady, "a job still running records nothing yet")
        assert(!Policy.jobAcceptsInventoryMutations(status: "expired"),
               "catalog attachment is skipped for an expired job")

        // Acknowledgment survives a relaunch: it is persisted with the map.
        let acknowledged = Policy.applying(.settled(.acknowledged), to: metadata, now: now)
        try! SavedMapArtifactMetadataStore.save(acknowledged, for: packURL)
        let reloaded = SavedMapArtifactMetadataStore.load(for: packURL)
        assertEqual(reloaded?.downloadReceiptState, "acknowledged",
                    "an acknowledged receipt is stored with the saved map")
        assertEqual(reloaded?.downloadReceiptID, "receipt-12345678",
                    "the stable receipt ID is kept for idempotent replay")
        assertEqual(reloaded.map { Policy.decision(for: $0, jobStatus: "ready", now: now) },
                    .settled, "an acknowledged receipt is never sent again")
        assertEqual(reloaded.map { Policy.decision(for: $0, jobStatus: "expired", now: now) },
                    .settled, "an acknowledged receipt stays settled after the job expires")

        // Older metadata without the new fields still decodes.
        let legacyJSON = try! JSONSerialization.jsonObject(
            with: try! JSONEncoder.offlineMap.encode(metadata)
        ) as! [String: Any]
        assert(legacyJSON["downloadReceiptState"] == nil,
               "unsettled metadata omits the receipt state")
        let legacy = try! JSONDecoder().decode(
            SavedMapArtifactMetadata.self,
            from: try! JSONSerialization.data(withJSONObject: legacyJSON)
        )
        assertEqual(legacy.downloadReceiptState, nil, "saved maps from older builds load unsettled")

        // Server answers.
        let jobEndedBody = #"{"detail":{"code":"map_job_not_ready","message":"map job is not ready","status":"expired"}}"#
        assertEqual(Policy.outcome(for: OfflineMapPlatformError.serverStatus(409, jobEndedBody)),
                    .settled(.jobEnded), "a typed not-ready conflict settles as job ended")
        for status in [400, 404, 409, 410, 422] {
            assertEqual(
                Policy.outcome(for: OfflineMapPlatformError.serverStatus(status, #"{"detail":"map job is not ready"}"#)),
                .settled(.rejected),
                "a permanent HTTP \(status) stops resending the receipt"
            )
        }
        for status in [401, 403, 408, 425, 429, 500, 503] {
            assertEqual(Policy.outcome(for: OfflineMapPlatformError.serverStatus(status, "")),
                        .retryLater, "HTTP \(status) is retried later")
        }
        assertEqual(Policy.outcome(for: URLError(.notConnectedToInternet)), .retryLater,
                    "an offline phone retries later")
        assertEqual(Policy.outcome(for: CancellationError()), .unchanged,
                    "a cancelled sync leaves the receipt as it was")
        assertEqual(Policy.outcome(for: URLError(.cancelled)), .unchanged,
                    "a cancelled request leaves the receipt as it was")

        // Transient failures back off exponentially and only they do.
        let firstFailure = Policy.applying(.retryLater, to: metadata, now: now)
        assertEqual(firstFailure.downloadReceiptFailureCount, 1, "one transient failure is counted")
        assertEqual(firstFailure.downloadReceiptRetryAfter, now.timeIntervalSince1970 + 300,
                    "the first retry waits five minutes")
        assertEqual(firstFailure.downloadReceiptState, nil, "a transient failure does not settle")
        assertEqual(Policy.decision(for: firstFailure, jobStatus: "ready", now: now),
                    .waitForRetry(until: now.timeIntervalSince1970 + 300),
                    "the receipt waits during the back-off")
        assertEqual(Policy.decision(for: firstFailure, jobStatus: "ready",
                                    now: now.addingTimeInterval(301)),
                    .send, "the receipt is sent again after the back-off")
        let secondFailure = Policy.applying(.retryLater, to: firstFailure, now: now)
        assertEqual(secondFailure.downloadReceiptRetryAfter, now.timeIntervalSince1970 + 600,
                    "the second retry waits twice as long")
        assertEqual(Policy.retryDelaySeconds(failureCount: 40), 86_400,
                    "the back-off is capped at one day")
        let settledAfterFailures = Policy.applying(.settled(.rejected), to: secondFailure, now: now)
        assertEqual(settledAfterFailures.downloadReceiptFailureCount, nil,
                    "settling clears the failure count")
        assertEqual(settledAfterFailures.downloadReceiptRetryAfter, nil,
                    "settling clears the back-off")
        assertEqual(Policy.decision(for: settledAfterFailures, jobStatus: "ready", now: now),
                    .settled, "a rejected receipt is not sent again")
        assertEqual(Policy.applying(.unchanged, to: metadata, now: now), metadata,
                    "an unchanged outcome writes nothing")
        assertEqual(metadata.lastTransferOutcome, "installed",
                    "receipt bookkeeping never changes the transfer outcome")
        metadata.downloadReceiptState = "unknown-future-state"
        assertEqual(Policy.decision(for: metadata, jobStatus: "ready", now: now), .send,
                    "an unknown stored state is treated as unsettled")
    }

    static func testOfflineMapInventoryMutationURLRequests() {
        guard let baseURL = URL(string: "https://maps.example.com/api"),
              let displayNameRequest = try? OfflineMapPlatformClient.makeUpdateDisplayNameURLRequest(
                baseURL: baseURL,
                clientInstallationId: "installation-test",
                jobId: "job-12345678",
                displayName: "Shanghai and Suzhou"
              ),
              let downloadReceiptRequest = try? OfflineMapPlatformClient.makeRecordDownloadURLRequest(
                baseURL: baseURL,
                clientInstallationId: "installation-test",
                jobId: "job-12345678",
                receipt: OfflineMapDownloadReceiptRequest(
                    receiptId: "receipt-12345678",
                    artifactFormat: "bike-map-stream-v1",
                    sha256: "0123456789abcdef",
                    bytes: 1_234_567
                )
              ) else {
            assert(false, "inventory mutation URL requests should build")
            return
        }

        assertEqual(displayNameRequest.httpMethod, "PATCH", "display name update uses PATCH")
        assertEqual(
            displayNameRequest.url?.absoluteString,
            "https://maps.example.com/api/v1/map-jobs/job-12345678/display-name?clientInstallationId=installation-test",
            "display name update is scoped to the installation"
        )
        assert(displayNameRequest.value(forHTTPHeaderField: "Authorization") == nil,
               "display name update contains no shared authorization token")
        assertEqual(
            displayNameRequest.value(forHTTPHeaderField: "Content-Type"),
            "application/json",
            "display name update sends JSON"
        )
        let displayNameBody = (try? JSONSerialization.jsonObject(
            with: displayNameRequest.httpBody ?? Data()
        )) as? [String: Any]
        assertEqual(
            displayNameBody?["displayName"] as? String,
            "Shanghai and Suzhou",
            "display name update encodes the user label"
        )

        assertEqual(downloadReceiptRequest.httpMethod, "POST", "download receipt uses POST")
        assertEqual(
            downloadReceiptRequest.url?.absoluteString,
            "https://maps.example.com/api/v1/map-jobs/job-12345678/downloads?clientInstallationId=installation-test",
            "download receipt is scoped to the installation"
        )
        assert(downloadReceiptRequest.value(forHTTPHeaderField: "Authorization") == nil,
               "download receipt contains no shared authorization token")
        assertEqual(
            downloadReceiptRequest.value(forHTTPHeaderField: "Content-Type"),
            "application/json",
            "download receipt sends JSON"
        )
        let receiptBody = (try? JSONSerialization.jsonObject(
            with: downloadReceiptRequest.httpBody ?? Data()
        )) as? [String: Any]
        assertEqual(receiptBody?["receiptId"] as? String, "receipt-12345678", "receipt ID is encoded")
        assertEqual(receiptBody?["artifactFormat"] as? String, "bike-map-stream-v1", "artifact format is encoded")
        assertEqual(receiptBody?["sha256"] as? String, "0123456789abcdef", "artifact digest is encoded")
        assertEqual(receiptBody?["bytes"] as? Int, 1_234_567, "artifact size is encoded")
    }

    static func testOfflineMapManagerMigratesProductionConfig() {
        let suite = "offline-map-test-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assert(false, "test defaults should create")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("http://rhi0maej6bwo33hn0im6h4lf.178.18.245.246.sslip.io", forKey: "offlineMap.serverURL")
        defaults.set("stale-bundled-token", forKey: "offlineMap.apiToken")

        assertEqual(
            OfflineMapManager.resolvedServerURL(defaults: defaults),
            "https://maps.8o.vc",
            "legacy offline map server URL migrates to production domain"
        )
        OfflineMapSharedSecretMigration.removeLegacyValues(defaults: defaults)
        assert(
            defaults.object(forKey: "offlineMap.apiToken") == nil,
            "app launch removes the legacy shared map API token"
        )
    }

    static func testSavedMapReplacementCrashRecovery() {
        let migrationRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: migrationRoot) }
        do {
            let legacy = migrationRoot.appendingPathComponent("Caches")
            let saved = migrationRoot.appendingPathComponent("Saved")
            try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
            try Data("saved".utf8).write(to: legacy.appendingPathComponent("one.zip"))
            _ = try SavedMapStorageDirectory.prepare(directory: saved, legacy: legacy)
            assert(FileManager.default.fileExists(atPath: saved.appendingPathComponent("one.zip").path), "legacy artifact moves outside caches")
            try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
            try Data("older".utf8).write(to: legacy.appendingPathComponent("one.zip"))
            try Data("other".utf8).write(to: legacy.appendingPathComponent("two.zip"))
            _ = try SavedMapStorageDirectory.prepare(directory: saved, legacy: legacy)
            assertEqual(try Data(contentsOf: saved.appendingPathComponent("one.zip")), Data("saved".utf8), "downgrade migration preserves current map")
            assert(FileManager.default.fileExists(atPath: saved.appendingPathComponent("two.zip").path), "downgrade migration merges missing map")
            assert(FileManager.default.fileExists(atPath: migrationRoot.appendingPathComponent("OfflineMapLegacyRecovery").path), "conflicting legacy bytes retained outside caches")
        } catch { assert(false, "saved map directory migration failed: \(error)") }
        for boundary in 0...4 {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let artifact = root.appendingPathComponent("map.zip")
                let metadata = SavedMapArtifactMetadataStore.metadataURL(for: artifact)
                try Data("old".utf8).write(to: artifact)
                try Data("old-meta".utf8).write(to: metadata)
                var journal = try SavedMapReplacementJournal.begin(at: artifact)
                let backup = journal.backup(in: root)
                if boundary >= 1 { try FileManager.default.moveItem(at: artifact, to: backup) }
                if boundary >= 2 {
                    try FileManager.default.moveItem(at: metadata, to: SavedMapArtifactMetadataStore.metadataURL(for: backup))
                    try Data("new".utf8).write(to: artifact)
                }
                if boundary >= 3 { try Data("new-meta".utf8).write(to: metadata) }
                if boundary == 4 { journal.committed = true; try journal.save(in: root) }
                // New process-equivalent state: no in-memory rollback flags.
                try SavedMapReplacementJournal.recover(in: root)
                try SavedMapReplacementJournal.recover(in: root)
                let actual = try String(contentsOf: artifact, encoding: .utf8)
                let actualMetadata = try String(contentsOf: metadata, encoding: .utf8)
                assertEqual(actual, boundary == 4 ? "new" : "old", "crash artifact decision")
                assertEqual(actualMetadata, boundary == 4 ? "new-meta" : "old-meta", "crash metadata decision")
                assert(!FileManager.default.fileExists(atPath: journal.url(in: root).path), "completed recovery removes journal")
            } catch {
                assert(false, "replacement crash recovery failed: \(error)")
            }
        }
        let constraints = OfflineMapDownloadConstraints(
            exactBytes: 100, maximumBytes: 1024,
            allowedDownloadHosts: ["download.example"], artifactSHA256: String(repeating: "a", count: 64)
        )
        let descriptor = DurableMapDownloadCoordinator.Descriptor(constraints: constraints)
        assertEqual(descriptor.key, String(repeating: "a", count: 64) + "-100", "download identity pins digest and bytes")
        assert(descriptor.allows(URL(string: "https://download.example/map")), "approved download host")
        assert(!descriptor.allows(URL(string: "https://127.0.0.1/map")), "download redirects reject other origins")
    }

    static func testSavedMapDefaultNamePolicy() {
        assertEqual(
            SavedMapDisplayNamePolicy.resolve(
                artifactDisplayName: "custom-map-4dc48b9bcb",
                sourceRegionName: "China",
                mapID: "custom-map-4dc48b9bcb"
            ),
            "China",
            "a generated artifact ID never outranks the Geofabrik area name"
        )
        assertEqual(
            SavedMapDisplayNamePolicy.resolve(
                artifactDisplayName: "Shanghai Suzhou",
                sourceRegionName: "China",
                mapID: "shanghai-suzhou"
            ),
            "Shanghai Suzhou",
            "an explicit pack name still outranks the source area"
        )
        assertEqual(
            SavedMapDisplayNamePolicy.resolve(
                artifactDisplayName: "COVID-19 Rides",
                sourceRegionName: "China",
                mapID: "covid-19-rides"
            ),
            "COVID-19 Rides",
            "explicit artifact punctuation and casing are preserved"
        )
        assertEqual(
            SavedMapDisplayNamePolicy.resolve(
                artifactDisplayName: "gravel loop",
                sourceRegionName: "China",
                mapID: "gravel-loop"
            ),
            "gravel loop",
            "explicit lowercase artifact names are preserved"
        )
        assertEqual(
            SavedMapDisplayNamePolicy.preferredSourceName("china-latest.osm.pbf"),
            "China",
            "legacy Geofabrik filenames become readable area names"
        )
        assert(
            !SavedMapDisplayNamePolicy.isGeneratedGenericName("custom-map-weekend"),
            "a user label sharing the old prefix is not mistaken for a generated ID"
        )
        assertEqual(
            SavedMapDisplayNamePolicy.resolve(
                artifactDisplayName: "custom-map-deadbeef00",
                sourceRegionName: nil,
                mapID: "custom-map-deadbeef00"
            ),
            "Offline Map",
            "generic IDs are never shown even when legacy metadata has no source"
        )
    }

    @MainActor
    static func testOfflineMapManagerRepairsGeneratedPackDefaults() {
        let suite = "offline-map-default-repair-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assert(false, "default repair test defaults should create")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-default-repair-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let mapID = "custom-map-4dc48b9bcb"
        let packURL = cacheDirectory.appendingPathComponent("\(mapID).zip")
        let sourceName = "Shanghai and Suzhou"
        let manifest = try! JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "mapId": mapID,
            "displayName": mapID,
            "bounds": [120.90, 30.70, 121.95, 31.55],
            "source": [
                "provider": "geofabrik",
                "region": "geofabrik-asia-china",
                "name": sourceName,
                "url": "https://download.geofabrik.de/asia/china-latest.osm.pbf",
            ],
        ])
        try! makeStoredZip(entries: [
            ("manifest.json", manifest),
            ("VECTMAP/\(mapID)/+0000+0000/1.fmb", Data("map-block".utf8)),
        ]).write(to: packURL)

        let explicitMapID = "marina-bay-rides-deadbeef00"
        let explicitPackURL = cacheDirectory.appendingPathComponent("\(explicitMapID).zip")
        let explicitManifest = try! JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "mapId": explicitMapID,
            "displayName": "COVID-19 Rides",
            "bounds": [103.80, 1.25, 103.90, 1.35],
            "source": [
                "provider": "geofabrik",
                "region": "geofabrik-asia-malaysia-singapore-brunei",
                "name": "Malaysia, Singapore, and Brunei",
            ],
        ])
        try! makeStoredZip(entries: [
            ("manifest.json", explicitManifest),
            ("VECTMAP/\(explicitMapID)/+0000+0000/1.fmb", Data("map-block".utf8)),
        ]).write(to: explicitPackURL)

        let prefixedUserMapID = "custom-map-aabbccddee"
        let prefixedUserPackURL = cacheDirectory
            .appendingPathComponent("\(prefixedUserMapID).zip")
        let prefixedUserManifest = try! JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "mapId": prefixedUserMapID,
            "displayName": prefixedUserMapID,
            "bounds": [120.90, 30.70, 121.95, 31.55],
            "source": ["name": "China"],
        ])
        try! makeStoredZip(entries: [
            ("manifest.json", prefixedUserManifest),
            ("VECTMAP/\(prefixedUserMapID)/+0000+0000/1.fmb", Data("map-block".utf8)),
        ]).write(to: prefixedUserPackURL)

        let streamMapID = "custom-map-cafebabe00"
        let streamPackURL = cacheDirectory.appendingPathComponent("\(streamMapID).bmap")
        let streamManifest = try! JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "mapId": streamMapID,
            "displayName": streamMapID,
            "boundsE7": [1_209_000_000, 307_000_000, 1_219_500_000, 315_500_000],
            "source": ["name": "Yangtze Delta"],
        ])
        try! makePreviewReadableBikeMapStream(manifest: streamManifest)
            .write(to: streamPackURL)
        defaults.set(
            [
                packURL.lastPathComponent: mapID,
                prefixedUserPackURL.lastPathComponent: "custom-map-weekend",
            ],
            forKey: "offlineMap.packDisplayNames"
        )

        let manager = OfflineMapManager(
            defaults: defaults,
            cacheDirectory: cacheDirectory
        )

        assertEqual(
            manager.displayName(forCachedPack: packURL),
            sourceName,
            "restart repairs an old generated label from manifest source.name"
        )
        assertEqual(
            manager.displayName(forCachedPack: explicitPackURL),
            "COVID-19 Rides",
            "an explicit ZIP manifest name outranks and preserves source metadata"
        )
        assertEqual(
            manager.displayName(forCachedPack: prefixedUserPackURL),
            "custom-map-weekend",
            "a legacy user label sharing the generated prefix is preserved"
        )
        assertEqual(
            defaults.dictionary(forKey: "offlineMap.packDisplayNames")?[
                prefixedUserPackURL.lastPathComponent
            ] as? String,
            "custom-map-weekend",
            "repair does not rewrite a legacy user label that only shares the prefix"
        )
        assertEqual(
            manager.displayName(forCachedPack: streamPackURL),
            "Yangtze Delta",
            "a BMAP manifest source.name is used through the manager display path"
        )
        assertEqual(
            OfflineMapPackPreviewReader.content(for: packURL)?.bounds,
            OfflineMapPreviewBounds(coordinates: [120.90, 30.70, 121.95, 31.55]),
            "a preview-less legacy artifact still exposes bounds for local rendering"
        )
        assertEqual(
            OfflineMapPackPreviewReader.content(for: packURL)?.imageData,
            nil,
            "the bounds fallback does not pretend a legacy artifact embedded an image"
        )
    }

    @MainActor
    static func testOfflineMapManagerRenamesCachedPack() {
        let suite = "offline-map-rename-test-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assert(false, "rename test defaults should create")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-rename-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let packURL = cacheDirectory.appendingPathComponent("custom-map-shanghai.zip")

        let manager = OfflineMapManager(defaults: defaults, cacheDirectory: cacheDirectory)
        var renameInteraction = SavedMapRenameInteraction()
        assertEqual(
            renameInteraction.begin(
                filename: packURL.lastPathComponent,
                currentName: "Shanghai"
            ),
            nil,
            "starting a rename has no previous draft to commit"
        )
        renameInteraction.updateDraft("  Shanghai Riverside  ")
        assertEqual(
            renameInteraction.finishIfFocusMoved(to: packURL.lastPathComponent),
            nil,
            "tapping within the active name field keeps editing"
        )
        guard let tapAwayCommit = renameInteraction.finishIfFocusMoved(to: nil) else {
            assert(false, "tapping elsewhere should produce a rename commit")
            return
        }
        assertEqual(
            tapAwayCommit.filename,
            packURL.lastPathComponent,
            "tap-away commit retains the edited map identity"
        )
        assertEqual(
            manager.renameCachedPack(at: packURL, to: tapAwayCommit.proposedName),
            "Shanghai Riverside",
            "tap-away commit trims surrounding whitespace"
        )
        assertEqual(
            manager.displayName(forCachedPack: packURL),
            "Shanghai Riverside",
            "renamed map is shown immediately"
        )

        let restoredManager = OfflineMapManager(
            defaults: defaults,
            cacheDirectory: cacheDirectory
        )
        assertEqual(
            restoredManager.displayName(forCachedPack: packURL),
            "Shanghai Riverside",
            "renamed map survives app restart"
        )
        assertEqual(
            restoredManager.renameCachedPack(at: packURL, to: "   \n "),
            "Shanghai Riverside",
            "blank rename preserves the existing name"
        )
    }

    /// "Switch Bicino map?" and the download offer show in the same place
    /// about the same device, so both call it the rider's Bicino.
    static func testMapPromptsNameTheBicino() {
        let sourceURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Views/OfflineMapOnboardingView.swift"
        )
        guard let source = try? String(contentsOf: sourceURL, encoding: .utf8) else {
            assert(false, "map prompt view source should be available to the integration test")
            return
        }
        assert(
            source.contains("is already saved to your Bicino."),
            "the switch prompt names the Bicino"
        )
        assert(
            source.contains("\"Choose an area to download to your Bicino.\""),
            "the download offer names the Bicino"
        )
        assert(
            source.contains(
                "\"Your current location is used to prepare the right offline map for your Bicino.\""
            ),
            "the download offer names the Bicino before location access is granted"
        )
        assert(
            !source.contains("Bike Computer"),
            "the map prompts do not call the Bicino a Bike Computer"
        )
    }

    /// Messages on iPhone and Apple Watch call the device a Bicino. Comments,
    /// log lines and scan reasons are not shown to riders. A message split
    /// over lines with `+` is read as one. The two texts listed here keep
    /// "bike computer" on purpose: they say what a Bicino is.
    static func testMessagesNameTheBicino() {
        let textsKeptOnPurpose: Set<String> = [
            "Bicino bike computer",
            "Shows a screen on the connected Bicino bike computer."
        ]
        let roots = [
            "ios-app/BikeComputer/BikeComputer",
            "ios-app/BikeComputer/BikeComputerWatch",
            "ios-app/BikeComputer/RideShared"
        ]
        var scannedFileCount = 0
        var oldWording: [String] = []
        for root in roots {
            let files = (FileManager.default.enumerator(
                at: URL(fileURLWithPath: root),
                includingPropertiesForKeys: nil
            )?.allObjects as? [URL]) ?? []
            for file in files where file.pathExtension == "swift" {
                guard let source = try? String(contentsOf: file, encoding: .utf8) else {
                    continue
                }
                scannedFileCount += 1
                for message in deviceNamingMessages(in: source)
                where !textsKeptOnPurpose.contains(message) {
                    oldWording.append("\(file.lastPathComponent): \(message)")
                }
            }
        }
        assert(
            scannedFileCount > 150,
            "the wording check reads the iPhone, Watch and shared sources"
        )
        assertEqual(
            oldWording,
            [],
            "messages call the device a Bicino, not a Bike Computer"
        )

        let sample = """
        // "a Bike Computer in a comment"
        log("Restored Bike Computer connection")
        stopPhysicalScan(reason: "Bike Computer connected")
        .confirmationDialog("Disconnect the current Bike Computer?", isPresented: $shown)
        Text("Update this Bike "
            + "Computer's firmware.")
        Label("Your Bicino is ready", systemImage: "bicycle")
        Button(first ? "Find your Bicino" : "Connect a new bike computer") {}
        """
        assertEqual(
            deviceNamingMessages(in: sample),
            [
                "Disconnect the current Bike Computer?",
                "Update this Bike Computer's firmware.",
                "Connect a new bike computer"
            ],
            "the wording check reads dialog titles, split messages and every text on a line"
        )
    }

    /// The texts in a Swift source that call the device a Bike Computer and
    /// reach the screen.
    private static func deviceNamingMessages(in source: String) -> [String] {
        let shown = source.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in
                !line.hasPrefix("//") && !line.contains("reason:") &&
                    line.range(
                        of: "(^|[^A-Za-z])(log|NSLog|print)\\(",
                        options: .regularExpression
                    ) == nil
            }
            .joined(separator: "\n")
            .replacingOccurrences(
                of: "\"\\s*\\+\\s*\"",
                with: "",
                options: .regularExpression
            )
        var messages: [String] = []
        var remaining = shown.startIndex..<shown.endIndex
        while let literal = shown.range(
            of: "\"[^\"\\n]*[Bb]ike [Cc]omputer[^\"\\n]*\"",
            options: .regularExpression,
            range: remaining
        ) {
            messages.append(String(shown[literal].dropFirst().dropLast()))
            remaining = literal.upperBound..<shown.endIndex
        }
        return messages
    }

    static func testSavedMapRenameViewWiring() {
        let sourceURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Views/SettingsView.swift"
        )
        guard let source = try? String(contentsOf: sourceURL, encoding: .utf8) else {
            assert(false, "settings view source should be available to the integration test")
            return
        }
        assert(
            source.contains("focusedPackFilename: $focusedSavedMapFilename"),
            "settings form passes its focus binding into Saved Maps"
        )
        guard let savedMapsSectionStart = source.range(
            of: "private struct SavedMapsSettingsSection"
        )?.lowerBound,
        let savedMapRowStart = source.range(
            of: "private struct SavedMapRow",
            range: savedMapsSectionStart..<source.endIndex
        )?.lowerBound else {
            assert(false, "saved-map view source boundaries should be present")
            return
        }
        let settingsRootSource = String(source[..<savedMapsSectionStart])
        let savedMapsSectionSource = String(
            source[savedMapsSectionStart..<savedMapRowStart]
        )
        guard let pendingSavedMapRowStart = source.range(
            of: "private struct PendingSavedMapRow",
            range: savedMapsSectionStart..<source.endIndex
        )?.lowerBound,
        let offlineMapProgressRowStart = source.range(
            of: "private struct OfflineMapProgressRow",
            range: pendingSavedMapRowStart..<source.endIndex
        )?.lowerBound else {
            assert(false, "pending saved-map row source boundaries should be present")
            return
        }
        let pendingSavedMapRowSource = String(
            source[pendingSavedMapRowStart..<offlineMapProgressRowStart]
        )
        assert(
            settingsRootSource.contains(
                "item: settingsSheetPresentation,"
            ) &&
                settingsRootSource.contains(
                    "case .savedMapShare(let url):"
                ) &&
                settingsRootSource.contains(
                    "SavedMapShareSheet(url: url)"
                ) &&
                settingsRootSource.contains(
                    "presentCreatedShareIfNeeded"
                ) &&
                !savedMapsSectionSource.contains("createdShareURL") &&
                !savedMapsSectionSource.contains(".sheet("),
            "share-map presentation is item-driven from the stable Settings root"
        )
        let normalizedSource = source.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
        assert(
            normalizedSource.contains(
                "Spacer()\n.contentShape(Rectangle())\n.onTapGesture { focusedPackFilename = nil }"
            ),
            "tapping outside the saved-map name clears focus without covering form controls"
        )
        assert(
            normalizedSource.contains(
                "manager.beginMapAreaSelection()\n}\nif manager.isMapAreaSelectionActive {\ndismiss()"
            ) &&
                source.contains("manager.discardPendingMapAndBeginSelection()") &&
                source.contains("requestNewMapSelection()"),
            "Download a new Map resolves a pending map before selection and dismisses Settings"
        )
        assert(
            savedMapsSectionSource.contains("onChooseAnotherMap: requestNewMapSelection\n") &&
                !savedMapsSectionSource.contains("isShowingPendingMapChoice = true\n                    }") &&
                normalizedSource.contains(
                    "switch OfflineMapNewSelectionPolicy.step(\nhasPendingMapJob: manager.hasPendingMapJob,\n" +
                        "jobEndedForGood: manager.hasTerminalMapJobFailure,\nisBusy: manager.isBusy,\n" +
                        "hasDownloadedPack: manager.downloadedPackURL != nil\n) {"
                ) &&
                normalizedSource.contains(
                    "case .askRetryOrDiscard:\nisShowingPendingMapChoice = true\n" +
                        "case .replaceEnded:\nbeginNewMapSelection(discardPendingMap: true)"
                ),
            "Download a new Map and Choose Another Map replace a download that ended for good without the retry dialog"
        )
        assert(
            normalizedSource.contains(
                "if !manager.hasTerminalMapJobFailure {\nButton(\"Retry Existing Map\") {"
            ) &&
                normalizedSource.contains(
                    "manager.hasTerminalMapJobFailure\n? \"This Map Download Has Ended\"\n: \"A Map Download Is Pending\","
                ) &&
                normalizedSource.contains(
                    "manager.hasTerminalMapJobFailure\n? \"This map download has ended and cannot be retried. Discard it before choosing another area.\""
                ),
            "the retry dialog offers no Retry Existing Map for a download that has ended for good, and says that it ended"
        )
        let pendingChoiceWatch =
            ".onChange(of: [manager.hasPendingMapJob, manager.hasTerminalMapJobFailure]) { _ in\n"
        let pendingChoiceWatchBody = normalizedSource
            .components(separatedBy: pendingChoiceWatch)
            .dropFirst()
            .first?
            .components(separatedBy: "\n}\n")
            .first ?? ""
        assert(
            normalizedSource.components(separatedBy: pendingChoiceWatch).count == 2 &&
                pendingChoiceWatchBody.hasSuffix("isShowingPendingMapChoice = false") &&
                !pendingChoiceWatchBody.contains("isShowingPendingMapChoice = true"),
            "the retry dialog closes when its download ends, comes back or goes away while it is open"
        )
        assert(
            savedMapsSectionSource.contains("let hasPendingMapRow") &&
                savedMapsSectionSource.contains(
                    "OfflineMapDownloadingSectionPresentation.isRecoveryOnly("
                ) &&
                savedMapsSectionSource.contains(
                    "!manager.hasLocallySavedPendingMap"
                ) &&
                savedMapsSectionSource.contains("PendingSavedMapRow(") &&
                source.contains("private struct PendingSavedMapRow") &&
                !savedMapsSectionSource.contains(".listRowBackground(") &&
                source.contains("title: String(localized: \"Progress\")") &&
                source.contains("let progressFraction = manager.activityProgress") &&
                !source.contains("title: \"Feature Conversion\"") &&
                !source.contains("title: \"Download Progress\"") &&
                source.contains("preparationEstimatePresentation") &&
                source.contains(
                    "OfflineMapPreparationEstimatePresentation.presentation(for: job)"
                ) &&
                pendingSavedMapRowSource.contains(
                    "Text(preparationEstimatePresentation.value)"
                ) &&
                pendingSavedMapRowSource.contains(
                    ".frame(maxWidth: .infinity, alignment: .trailing)"
                ) &&
                !pendingSavedMapRowSource.contains(
                    "Text(preparationEstimatePresentation.title)"
                ) &&
                source.contains("\"Retry Check\" : \"Retry Download\"") &&
                source.contains("Button(\"Choose Another Map\"") &&
                source.contains("if manager.errorMessage != nil"),
            "the pending download uses one friendly progress row and the normal Saved Maps background"
        )
        assert(
            source.contains(".onChange(of: focusedPackFilename) { newValue in\n            scheduleRenameCommitIfNeeded(focusedFilename: newValue)\n        }"),
            "Saved Maps commits a rename when form focus moves away"
        )
        assert(
            !source.contains("title: \"Installed on Device\"") &&
                !source.contains("title: \"Last Transfer\""),
            "Saved Maps omits redundant device and transfer summary rows"
        )
        assert(
            source.contains("if item.isActiveOnDevice {") &&
                source.contains("Image(systemName: \"checkmark.circle.fill\")") &&
                source.contains("? \"arrow.clockwise.circle\"") &&
                source.contains("\"arrow.up.circle\"") &&
                !source.contains("\"arrow.triangle.swap\"") &&
                !source.contains("IPhoneDownloadStatusIcon") &&
                !source.contains("Image(systemName: \"iphone\")") &&
                !source.contains("BikeComputerMapStatusIcon") &&
                !source.contains("Text(\"b\")"),
            "saved maps use the upload icon for retained SD maps and keep active and retry states"
        )
        assert(
            source.contains("Text(\"No offline maps yet\")"),
            "Saved Maps uses the agreed empty-state copy"
        )
        assert(
            source.contains("This map is not saved on this iPhone") &&
                source.contains("is active on your Bicino") &&
                source.contains("Install \\(displayName) on your Bicino") &&
                source.contains("already installed on the SD card"),
            "saved-map presence indicators expose accessible state labels"
        )
        assert(
            source.contains("manager.resumePausedMapUpload(bleManager: bleManager)") &&
                source.contains("Map upload paused. Tap to resume."),
            "the paused status row resumes the matching map transfer"
        )
        assert(
            source.contains(".alert(\"Already on Device\""),
            "tapping installed status explains that the map is already on the device"
        )
        assert(
            source.contains("manager.isAwaitingMapActivationConfirmation") &&
                source.contains("clock.arrow.circlepath") &&
                source.contains("Waiting for your Bicino to confirm") &&
                source.contains("bleManager.requestMapTransferStatus()"),
            "ambiguous activation waits for authenticated status instead of offering another upload"
        )
        assert(
            source.contains("isShowingDeleteConfirmation = true") &&
                source.contains("\"Delete Saved Map?\"") &&
                source.contains("Button(\"Delete\", role: .destructive)"),
            "deleting a saved map requires explicit confirmation"
        )
        assert(
            source.contains("if item.canRemoveFromMapLibrary") &&
                source.contains(
                    "Button(\"Remove from Map Library\", role: .destructive)"
                ) &&
                source.contains("manager.removeCatalogMapFromLibrary(map)"),
            "remote-only maps expose a clearly named confirmed library removal action"
        )
        assert(
            source.contains("let catalogStatusText = row.catalogStatusText") &&
                source.contains("if let status = catalogStatusText") &&
                source.contains("!catalogCanDownload") &&
                source.contains("clock.badge.exclamationmark"),
            "catalog rows explain and disable downloads that are pending or incompatible"
        )
        assert(
            source.contains("DevelopmentMapsSettingsView(manager: offlineMapManager)") &&
                source.contains("scope: .developerMaps") &&
                source.contains("scope: scope") &&
                source.contains("if scope == .savedMaps"),
            "Developer Settings owns development-only rows without a new-map action"
        )
        assert(
            savedMapsSectionSource.contains("manager.savedMapSectionSnapshot(") &&
                source.contains("let catalogArtifactNeedsRefresh = row.catalogArtifactNeedsRefresh") &&
                source.contains("Label(\"Updated map available\"") &&
                source.contains(".accessibilityLabel(\"Update \\(displayName) on this iPhone\")") &&
                source.contains("manager.isDeviceTransferBusy ||") &&
                source.contains("manager.hasActiveBackgroundUpload ||") &&
                source.contains("isPausedUpload ||"),
            "a stale local catalog artifact offers a current verified download before transfer"
        )
        assertEqual(
            source.components(
                separatedBy: "deviceStreamTrust: bleManager.mapTransferStreamTrust"
            ).count - 1,
            3,
            "the refresh check and both catalog downloads follow the connected bike's map trust"
        )
        let contentSource = (try? String(
            contentsOfFile: "ios-app/BikeComputer/BikeComputer/ContentView.swift",
            encoding: .utf8
        ))?.filter { !$0.isWhitespace } ?? ""
        assert(
            contentSource.contains(
                "claimPendingShare(deviceStreamTrust:coordinator.bleManager.mapTransferStreamTrust)"
            ),
            "a claimed share downloads the copy the connected bike trusts"
        )
        assert(
            !contentSource.contains("CyclOSM") &&
                settingsRootSource.contains("Bike lane tiles by CyclOSM") &&
                settingsRootSource.contains("https://www.cyclosm.org/") &&
                settingsRootSource.contains("https://www.openstreetmap.org/copyright"),
            "Settings links to the bike lane tile and map data providers"
        )
        assert(
            source.contains("SavedMapDeviceTransferPolicy.canStart(") &&
                source.contains("isDeviceTransferBusy: manager.isDeviceTransferBusy") &&
                source.contains("manager.hasActiveBackgroundUpload") &&
                source.contains("manager.retryPendingMapJob(bleManager: bleManager)"),
            "map controls separate server work from conflicting device transfers"
        )
        assert(
            source.contains("let uploadProgress = packURL.flatMap") &&
                source.contains("title: String(localized: \"Uploading to your Bicino\")") &&
                source.contains("title: manager.lastTransferOutcome == \"uploading\"") &&
                source.contains("\"Installing on your Bicino\""),
            "the matching Saved Maps row shows upload and activation progress beneath its name"
        )
        assert(
            source.contains("SavedMapThumbnail(") &&
                source.contains("let previewImage = row.previewCacheKey.flatMap") &&
                source.contains("manager.previewImage(forCacheKey: $0)") &&
                source.contains("manager.loadPreviewIfNeeded(for: item)") &&
                source.contains(".frame(width: 52, height: 36)"),
            "each saved map shows a fixed-size preview before its editable name"
        )
        assert(
            source.contains("presentedPreview = SavedMapPreviewPresentation(") &&
                source.contains(".sheet(item: $presentedPreview, onDismiss:") &&
                source.contains("SavedMapPreviewSheet(manager: manager, preview: preview)") &&
                source.contains(".accessibilityLabel(\"Show preview for \\(displayName)\")") &&
                source.contains("Button(\"Close\")"),
            "tapping an available saved-map thumbnail opens an accessible preview modal"
        )
        let previewSource = String(source.components(separatedBy: "private struct SavedMapPreviewSheet: View {").last ?? "")
        assert(
            previewSource.contains("Label(\"Share this map\", systemImage: \"square.and.arrow.up\")") &&
                previewSource.contains(".font(.subheadline.weight(.semibold))") &&
                previewSource.contains("RoundedRectangle(cornerRadius: 24, style: .continuous)") &&
                previewSource.contains("onShareRequested()") &&
                source.contains("guard shareAfterPreviewDismissal else { return }") &&
                !source.contains(".accessibilityLabel(\"Share \\(displayName)\")"),
            "sharing lives beneath the preview with workout styling and waits for modal dismissal"
        )
        assert(
            source.contains("manager.detailPreviewImage(for: preview.item)") &&
                source.contains("Loading map preview…") &&
                !previewSource.contains("fallbackImage") &&
                source.contains(".interpolation(.high)") &&
                source.contains(".task(id: preview.id)") &&
                source.contains(
                    "await manager.loadDetailPreviewIfNeeded(for: preview.item)"
                ),
            "the preview modal loads Retina directly without showing the list thumbnail first"
        )
        assert(
            source.contains("manager.savedMapListItems(") &&
                source.contains("activeDeviceMap: bleManager.activeDeviceMap") &&
                source.contains("manager.updateActiveDeviceMap(descriptor)"),
            "Saved Maps includes and tracks the connected Bike Computer inventory"
        )
        let managerSourceURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Managers/OfflineMapManager.swift"
        )
        guard let managerSource = try? String(contentsOf: managerSourceURL, encoding: .utf8) else {
            assert(false, "offline map manager source should be available to the integration test")
            return
        }
        assert(
            managerSource.contains("Task.detached(priority: .utility)") &&
                managerSource.contains("OfflineMapPackPreviewReader.content(for: packURL)") &&
                managerSource.contains("OfflineMapFallbackPreviewRenderer.image") &&
                !managerSource.contains("packURLs.forEach(cachePreviewIfAvailable)"),
            "saved-map previews load lazily and render bounds when an old pack has no image"
        )
        assert(
            managerSource.contains("size: CGSize(width: 400, height: 240)") &&
                managerSource.contains("scale: 3") &&
                managerSource.contains("detail-preview-v\\(cacheVersion).png") &&
                managerSource.contains("minimumLongestEdge: UInt32 = 600") &&
                managerSource.contains("SavedMapSnapshotPreviewStore.save(") &&
                managerSource.contains("SavedMapDetailPreviewStore.save("),
            "thumbnail and versioned Retina detail previews use independent cache policies"
        )
        assert(
            managerSource.contains(
                "refreshCachedPacks()\n#if canImport(UIKit)\n        loadPreviewIfNeeded(forCachedPack: destination)"
            ),
            "replacing a pack at the same URL explicitly reloads its invalidated preview"
        )
        assert(
            !managerSource.contains("uploadArchiveInBackground(") &&
                !managerSource.contains("materializeLegacyFallback(") &&
                managerSource.contains(
                    "throw OfflineMapPlatformError.firmwareMapStreamUnsupported"
                ) &&
                managerSource.range(
                    of: #"\btlsCertificateSHA256:\s*transferSession\.tlsCertificateSHA256\s*,"#,
                    options: .regularExpression
                ) != nil,
            "device map installation is signed-stream-only and pins background TLS"
        )
        assert(
            managerSource.components(separatedBy: " packDownload(").count == 2 &&
                managerSource.contains("        return try await packDownload(\n") &&
                managerSource.components(separatedBy: "try await watchedPackDownload(").count == 4,
            "every map file is fetched through the watch that notices one that stops arriving"
        )
        let platformSourceURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Models/OfflineMapPlatform.swift"
        )
        let securitySourceURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Managers/DeviceTransferSecurity.swift"
        )
        guard let platformSource = try? String(
            contentsOf: platformSourceURL,
            encoding: .utf8
        ), let securitySource = try? String(
            contentsOf: securitySourceURL,
            encoding: .utf8
        ) else {
            assert(false, "device transfer security sources should be available")
            return
        }
        assert(
            securitySource.contains(
                "_ session: URLSession,\n        didReceive challenge: URLAuthenticationChallenge"
            ) &&
                platformSource.contains("session.getAllTasks { tasks in") &&
                platformSource.contains(
                    "challenge.protectionSpace.port"
                ),
            "foreground and restorable transfers pin connection-level TLS challenges"
        )
    }

    static func testSettingsSheetPresentationWiring() {
        let screensSource = try! String(contentsOfFile:
            "ios-app/BikeComputer/BikeComputer/Views/DeviceScreensSettingsView.swift",
            encoding: .utf8
        )
        let settingsURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Views/SettingsView.swift"
        )
        let routesURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Views/PlannedRoutesView.swift"
        )
        guard let settingsSource = try? String(
            contentsOf: settingsURL,
            encoding: .utf8
        ), let routesSource = try? String(
            contentsOf: routesURL,
            encoding: .utf8
        ) else {
            assert(
                false,
                "settings and saved-routes sources should be available to the integration test"
            )
            return
        }

        assert(
            settingsSource.contains(
                "private enum SettingsSheetDestination: Identifiable, Equatable"
            ) &&
                settingsSource.contains(
                    "@State private var presentedSheet: SettingsSheetDestination?"
                ) &&
                settingsSource.contains(
                    "item: settingsSheetPresentation,"
                ) &&
                settingsSource.contains(
                    "presentedSheet = .stravaRouteImport"
                ) &&
                settingsSource.contains("case .stravaRouteImport:") &&
                settingsSource.contains("StravaRouteImportView("),
            "Strava import is item-driven from the stable Settings root"
        )
        assert(
            routesSource.contains("let onImportFromStrava: () -> Void") &&
                routesSource.contains("onImportFromStrava()") &&
                !routesSource.contains("isImportingStrava") &&
                !routesSource.contains(".sheet("),
            "Saved Routes requests presentation without owning a transient sheet"
        )
        assert(
            !settingsSource.contains("addDeviceScreen") &&
                !screensSource.contains("Add Screen") &&
                screensSource.contains("DeviceScreenCatalog(") &&
                screensSource.contains("Touch and hold to reorder.") &&
                screensSource.contains("ScreenHoldGesture(") &&
                screensSource.contains("positions.rows.holdableRow(at: point, in: catalog)") &&
                screensSource.contains("positions.rows.canHold(id, at: point, in: catalog)") &&
                screensSource.contains("positions.rows.slot(") &&
                screensSource.contains("order: controller.displayOrder") &&
                screensSource.contains("let rows = preview(catalog)"),
            "The screen catalog supports direct reorder outside switches, without Add Screen"
        )
        assert(
            !settingsSource.contains("Refresh Saved Maps") &&
                settingsSource.contains("scope == .savedMaps, !savedMapRows.isEmpty") &&
                settingsSource.contains("savedMaps.add") &&
                routesSource.contains("savedRoutes.add") &&
                routesSource.components(separatedBy: "routeActions").count == 4 &&
                settingsSource.contains("StravaRidesSection(\n                    layout: collectionLayout"),
            "Nonempty maps and routes have header actions, routes retain the footer, and rides share layout"
        )
        assert(
            !screensSource.contains("Reorder Screens") &&
                !screensSource.contains("Done Reordering") &&
                !screensSource.contains("Button(\"Save to Bicino\")") &&
                !screensSource.contains("Button(\"Cancel Changes\"") &&
                screensSource.contains("Text(\"Bicino Screens\")") &&
                settingsSource.contains("Text(\"Bicino Screens\")") &&
                !screensSource.contains("Changes save automatically.") &&
                !screensSource.contains("Changes will save automatically.") &&
                !screensSource.contains("Saving changes to Bicino…") &&
                screensSource.contains("Text(\"Saving changes\")") &&
                screensSource.contains("Saved to Bicino") &&
                screensSource.contains("2_000_000_000") &&
                !screensSource.contains("Button(\"Save to Bike Computer\")") &&
                !screensSource.contains(".disabled(!controller.canSave)"),
            "Bicino screen actions autosave with transient feedback below the catalog"
        )
        assert(
            screensSource.contains("Text(\"Preferred\").tag(UInt8(1))") &&
                screensSource.contains("Text(\"Local + Preferred\").tag(UInt8(2))") &&
                screensSource.contains("Text(\"Follow Roads\").tag(UInt8(0))") &&
                screensSource.contains("Text(\"Keep Upright\").tag(UInt8(1))"),
            "per-instance label controls preserve the established wire semantics"
        )
        assert(
            screensSource.contains("TextField(\"Name\", text: instanceBinding.name)") &&
                screensSource.contains("controller.editTarget(for: initialInstance, in: catalog, deviceID: deviceID)") &&
                screensSource.contains("if target == .gone { close() }") &&
                screensSource.contains("|| !target.isEditable)") &&
                !screensSource.contains("@State private var instance:"),
            "screen editors bind to current controller state after snapshot refresh, or close"
        )
        guard let remoteStart = settingsSource.range(
            of: "private struct RemoteDeviceDebugSettingsSection"
        )?.lowerBound,
        let replayStart = settingsSource.range(
            of: "private struct RendererBenchmarkReplaySettingsSection",
            range: remoteStart..<settingsSource.endIndex
        )?.lowerBound else {
            assert(false, "remote-debug settings source should be available")
            return
        }
        let remoteSource = String(settingsSource[remoteStart..<replayStart])
        assert(
            remoteSource.contains("NavigationLink {") &&
                remoteSource.contains(
                    "RemoteDeviceDebugConsoleView(session: session)"
                ) &&
                !remoteSource.contains(".sheet("),
            "the secure console stays in Settings navigation instead of presenting a nested sheet"
        )
    }

    static func testStravaRouteCatalogUIWiring() {
        let viewURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Views/StravaRouteImportView.swift"
        )
        let coordinatorURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Services/StravaIntegrationCoordinator.swift"
        )
        let clientURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Services/StravaIntegrationClient.swift"
        )
        guard let view = try? String(contentsOf: viewURL, encoding: .utf8),
              let coordinator = try? String(
                  contentsOf: coordinatorURL,
                  encoding: .utf8
              ),
              let client = try? String(contentsOf: clientURL, encoding: .utf8)
        else {
            assert(false, "Strava route catalog sources should be available")
            return
        }

        assert(
            view.contains("if coordinator.isRouteCatalogAuthorized {") &&
                view.contains(
                    "routeCatalogSection\n                    routeURLSection"
                ) &&
                view.contains("} else {\n                    connectSection") &&
                view.contains("coordinator.connect()") &&
                view.contains("Text(\"Connect with Strava\")"),
            "the disconnected sheet offers connection while catalog and URL import are authorization-gated"
        )
        assert(
            view.contains("ForEach(coordinator.athleteRoutes)") &&
                view.contains("Text(route.name)") &&
                view.contains("distanceText(route.distanceMeters)") &&
                view.contains("elevationText(route.elevationGainMeters)") &&
                view.contains("route.type.displayName") &&
                view.contains("coordinator.importRoute(route)") &&
                view.contains("Text(\"Import\")"),
            "authorized athlete routes show the required summary and import action"
        )
        assert(
            view.contains("case .idle, .loading:") &&
                view.contains("case .empty, .loaded:") &&
                view.contains("case .loadingMore(let loadedRouteCount):") &&
                view.contains("case .authorizationExpired:") &&
                view.contains("case .failed(let message):") &&
                view.contains("Button(\"Try Again\")"),
            "the route catalog presents loading, empty, pagination, expired, and retryable error states"
        )
        assert(
            coordinator.contains("while true {") &&
                coordinator.contains("client.athleteRoutes(page: page)") &&
                coordinator.contains("guard let nextPage = result.nextPage") &&
                coordinator.contains("page = nextPage") &&
                client.contains("/v1/integrations/strava/routes") &&
                client.contains("URLQueryItem(name: \"page\"") &&
                !view.contains("accessToken") &&
                !view.contains("refreshToken") &&
                !client.contains("accessToken") &&
                !client.contains("refreshToken"),
            "pagination stays behind the installation-authenticated client without exposing Strava tokens"
        )
        assert(
            coordinator.contains("let disposition = await self.cleanup.completePendingCleanup(") &&
                coordinator.contains("guard self.isCurrentTask(generation), !Task.isCancelled else {") &&
                coordinator.contains("case .reloadAuthoritativeState:\n                self.refreshAndRevalidate()") &&
                coordinator.contains("case .remainPaused:"),
            "completed pending Strava cleanup reloads authoritative capabilities and status without stale callbacks or retry loops"
        )
    }

    static func testLandingMapConnectionStatusPositioning() {
        let sourceURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/ContentView.swift"
        )
        guard let source = try? String(contentsOf: sourceURL, encoding: .utf8),
              let overlayStart = source.range(
                  of: "private var topOverlay: some View"
              )?.lowerBound,
              let overlayEnd = source.range(
                  of: "private var mapAppearance: IPhoneMapAppearance",
                  range: overlayStart..<source.endIndex
              )?.lowerBound
        else {
            assert(false, "landing-map connection overlay source should be available")
            return
        }

        let overlaySource = String(source[overlayStart..<overlayEnd])
        assert(
            overlaySource.contains("ConnectionStatusView(") &&
                overlaySource.contains(".frame(maxWidth: .infinity, alignment: .center)") &&
                overlaySource.contains(".offset(y: -8)"),
            "the landing map raises the Bicino connection status without changing its layout space"
        )
        let auxiliaryURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Views/AuxiliaryViews.swift"
        )
        guard let auxiliary = try? String(contentsOf: auxiliaryURL, encoding: .utf8),
              let statusStart = auxiliary.range(of: "struct ConnectionStatusView: View")?.lowerBound,
              let statusEnd = auxiliary.range(
                  of: "// MARK: - Calculation Status View",
                  range: statusStart..<auxiliary.endIndex
              )?.lowerBound
        else {
            assert(false, "connection status source should be available")
            return
        }
        let statusSource = String(auxiliary[statusStart..<statusEnd])
        assert(
            statusSource.contains(".mapOverlayGlassSurface(cornerRadius: 16)") &&
                statusSource.contains(".foregroundStyle(isConnected ? .primary : .secondary)") &&
                statusSource.contains(".frame(minHeight: 44)") &&
                !statusSource.contains(".shadow("),
            "the connection status has the map overlays' backing and keeps its touch target"
        )
        assert(
            source.contains("guard let key = mapSwitchPromptKey, isMapFree else { return false }") &&
                source.contains("showsMapSwitchPrompt(isMapFree: isMapFreeForDevicePrompt(ignoringSavedRoute: false))") &&
                source.contains("offlineMapOnboardingStep(isMapFree: isMapFreeForDevicePrompt(ignoringSavedRoute: false))") &&
                source.contains("isMapFreeForDevicePrompt: isMapFree\n") &&
                source.contains("isCreatingRoute: routeCreation.isActive") &&
                source.contains("isSearching: isSearchPanelExpanded"),
            "the prompts about the Bicino's map wait while the rider is busy with a route on the main map"
        )
        assert(
            source.contains("!offlineMapManager.hasActiveBackgroundUpload &&\n            !mapWorkHoldsMapSwitchPrompt\n") &&
                source.contains("isOfflineMapOperationBlocking: mapWorkHoldsDevicePrompt,") &&
                source.contains("jobEndedForGood: offlineMapManager.hasTerminalMapJobFailure"),
            "both prompts about the Bicino's map ask one rule whether map work holds them"
        )
        assert(
            source.contains(
                "OfflineMapOnboardingPolicy.mapWorkHoldsMapSwitchPrompt(\n" +
                    "            holdsDevicePrompt: mapWorkHoldsDevicePrompt,\n" +
                    "            isWaitingForMapServer: offlineMapManager.isWaitingForMapServer,\n" +
                    "            hasDownloadedPack: offlineMapManager.downloadedPackURL != nil\n"
            ) &&
                !source.contains("isOfflineMapOperationBlocking: mapWorkHoldsMapSwitchPrompt"),
            "only Switch Bicino map? passes a download that waits for a map server out of reach"
        )
        assert(
            source.contains("        if offlineMapManager.hasTerminalMapJobFailure {\n") &&
                source.contains("            offlineMapManager.discardPendingMapAndBeginSelection()\n        } else {\n            offlineMapManager.beginMapAreaSelection()\n"),
            "Choose Area on the offer replaces a download that ended for good instead of refusing"
        )
        assert(
            source.contains("preview?.identity != devicePromptReleasedSavedRoute") &&
                source.contains("if savedRouteHoldsDevicePrompt {") &&
                source.contains("devicePromptReleasedSavedRoute = preview.identity") &&
                source.contains("startPreviewedOfflineRoute(preview)") &&
                source.contains("devicePromptReleasedSavedRoute = nil") &&
                source.contains("showsPromptNow: showsPrompt(ignoringSavedRoute: false)") &&
                source.contains("wouldShowPromptWithoutSavedRoute: showsPrompt(ignoringSavedRoute: true)"),
            "Start on a saved route's card shows a held prompt first, and a new card holds prompts again"
        )
        guard let statusTitleStart = source.range(
            of: "private var offlineMapStatusTitle: String"
        )?.lowerBound,
        let mapViewStart = source.range(
            of: "// MARK: - Map View",
            range: statusTitleStart..<source.endIndex
        )?.lowerBound else {
            assert(false, "offline-map status title source boundaries should be present")
            return
        }
        let statusTitleSource = String(source[statusTitleStart..<mapViewStart])
        assert(
            statusTitleSource.contains("Map is downloading") &&
                statusTitleSource.contains(
                    "Map is ready to upload to your Bicino"
                ) &&
                !statusTitleSource.contains(
                    "return offlineMapManager.statusMessage"
                ),
            "the landing map uses friendly stable download and upload-ready copy"
        )
    }

    static func testActionStatusChipLargeTextLayout() {
        let sourceURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Views/ActionStatusChip.swift"
        )
        guard let source = try? String(contentsOf: sourceURL, encoding: .utf8) else {
            assert(false, "status chip source should be available to the integration test")
            return
        }

        let compactSource = source.filter { !$0.isWhitespace }
        assert(
            compactSource.contains(
                "privatestaticletshape=RoundedRectangle(cornerRadius:32)"
            ) &&
                compactSource.contains(".background(.regularMaterial,in:Self.shape)") &&
                compactSource.contains(".overlay(Self.shape.stroke(") &&
                !compactSource.contains("Capsule("),
            "status chips stay capsules only while short, so wrapped large text stays inside their corners"
        )
        assert(
            compactSource.contains(
                ".dynamicTypeSize(...DynamicTypeSize.xxxLarge).frame(width:22,height:22)"
            ),
            "a status chip's symbol stops growing at XXXL in its own slot instead of spilling into the text"
        )
    }

    static func testDeviceScreenUISettingsWiring() {
        let sourceURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Views/SettingsView.swift"
        )
        guard let source = try? String(contentsOf: sourceURL, encoding: .utf8) else {
            assert(false, "settings view source should be available to the integration test")
            return
        }

        assert(
            !source.contains("UICustomizationSettingsView") &&
                !source.contains("UI Customization"),
            "Settings removes the standalone UI Customization destination"
        )

        guard let deviceSectionStart = source.range(
            of: "private struct DeviceScreensSettingsSection"
        )?.lowerBound,
        let overlaySectionStart = source.range(
            of: "private struct NavigationOverlaysSettingsSection",
            range: deviceSectionStart..<source.endIndex
        )?.lowerBound,
        let mapStyleStart = source.range(
            of: "private enum MapStyleScreen",
            range: overlaySectionStart..<source.endIndex
        )?.lowerBound else {
            assert(false, "device-screen settings source boundaries should be present")
            return
        }
        let deviceSection = String(source[deviceSectionStart..<overlaySectionStart])
        let overlaySection = String(source[overlaySectionStart..<mapStyleStart])

        let compactDeviceSection = deviceSection.filter { !$0.isWhitespace }
        assert(
            compactDeviceSection.contains(
                "HStack(spacing:4){Text(screen.wireType.displayTitle)mapStyleLink(for:screen)Spacer()screenToggle(screen)}"
            ),
            "list rows place the map gear beside the name and the switch at the trailing edge"
        )
        assert(
            compactDeviceSection.contains(
                "ifletstyleScreen=mapStyleScreen(for:screen){NavigationLink{MapStyleSettingsView(screen:styleScreen,"
            ) &&
                compactDeviceSection.contains(
                    "Image(systemName:\"gearshape\").frame(width:44,height:44,alignment:.leading).contentShape(Rectangle())"
                ) &&
                compactDeviceSection.contains(".buttonStyle(.borderless).accessibilityLabel(mapStyleAccessibilityLabel(for:screen))"),
            "map gears open the matching style and provide a labeled 44-point control"
        )
        assert(
            compactDeviceSection.contains(
                "Toggle(screen.wireType.displayTitle,isOn:Binding(get:{bleManager.isDeviceScreenEnabled(screen)},set:{bleManager.setDeviceScreen(screen,enabled:$0)})).labelsHidden()"
            ) &&
                compactDeviceSection.contains(".disabled(bleManager.isOnlyEnabledDeviceScreen(screen))"),
            "the switch updates its own screen and keeps the last enabled screen visible"
        )
        assert(
            deviceSection.contains("case .map:\n            return .map") &&
                deviceSection.contains("case .mapPlusNavigation:") &&
                deviceSection.contains("? .mapPlusNavigation\n                : .map") &&
                deviceSection.contains(
                    "case .navigation, .rideStats, .batteryStatus, .worldRadio, .elevation:\n            return nil"
                ),
            "only Map rows receive gears and legacy firmware opens the shared map profile"
        )
        assert(
            deviceSection.contains(
                "This firmware uses one shared style for Map and Map + Navigation."
            ) &&
                deviceSection.contains(
                    "Shared Map Screens UI settings, affects Map and Map + Navigation"
                ),
            "legacy shared-profile behavior is visible and accurately announced"
        )

        guard let developerStart = source.range(
            of: "private struct DeveloperSettingsView"
        )?.lowerBound else {
            assert(false, "developer settings source boundary should be present")
            return
        }
        let developerSource = String(source[developerStart...])
        let rootSettingsSource = String(source[..<developerStart])
        guard let rootBodyStart = source.range(
            of: "var body: some View {"
        )?.lowerBound,
        let rootBodyEnd = source.range(
            of: "private var shouldPromoteBikeComputerSettings",
            range: rootBodyStart..<source.endIndex
        )?.lowerBound else {
            assert(false, "root settings body boundaries should be present")
            return
        }
        let rootBodySource = String(source[rootBodyStart..<rootBodyEnd])
        assert(
            !rootBodySource.contains("MapLibrarySettingsView") &&
                developerSource.contains(
                    "MapLibrarySettingsView(manager: offlineMapManager)"
                ) &&
                developerSource.contains(
                    "Label(\"Map Library\", systemImage: \"map.circle\")"
                ),
            "Map Library is available only from Developer Settings"
        )
        let developerDownloadStatus = developerSource.range(
            of: "DownloadingMapsSettingsSection(manager: offlineMapManager)"
        )
        let developerMapServer = developerSource.range(
            of: "Section(header: Text(\"Map Server\"))"
        )
        assert(
            !rootBodySource.contains(
                "DownloadingMapsSettingsSection(manager: offlineMapManager)"
            ) &&
                developerSource.contains("offlineMapManager.hasActiveBackgroundUpload") &&
                developerDownloadStatus != nil &&
                developerMapServer != nil &&
                developerDownloadStatus!.lowerBound < developerMapServer!.lowerBound,
            "the full active map status appears only at the top of Developer Settings"
        )
        assert(
            developerSource.contains("Button(action: useProductionMapServer)") &&
                developerSource.contains(
                    "OfflineMapServiceConfig.productionServerURLString"
                ) &&
                developerSource.contains("Button(action: useDevelopmentMapServer)") &&
                developerSource.contains(
                    "OfflineMapServiceConfig.developmentServerURLString"
                ),
            "Developer Settings explicitly selects production or development maps"
        )
        assert(
            !rootSettingsSource.contains("title: String(localized: \"App Version\")") &&
                developerSource.contains("Section(header: Text(\"App\"))") &&
                developerSource.contains("title: String(localized: \"App Version\")") &&
                developerSource.contains("value: appVersionText"),
            "App Version appears only in Developer Settings"
        )
        assert(
            developerSource.contains(
                "NavigationOverlaysSettingsSection()\n        }\n        .navigationTitle(\"Developer Settings\")"
            ),
            "Navigation Overlays is the final Developer Settings form section"
        )
        assert(
            overlaySection.contains(
                "Toggle(\"Route Line\", isOn: $bleManager.showRouteOverlay)\n" +
                    "                .onChange(of: bleManager.showRouteOverlay) { _ in\n" +
                    "                    bleManager.sendVisibilityMask()"
            ) &&
                overlaySection.contains(
                    "Toggle(\"Current Position\", isOn: $bleManager.showCurrentPosition)\n" +
                        "                .onChange(of: bleManager.showCurrentPosition) { _ in\n" +
                        "                    bleManager.sendVisibilityMask()"
                ) &&
                overlaySection.components(
                    separatedBy: "bleManager.sendVisibilityMask()"
                ).count - 1 == 2 &&
                overlaySection.contains(
                    ".disabled(!bleManager.supportsDeviceSettings)"
                ),
            "Navigation Overlays retains both BLE callbacks and its capability guard"
        )
    }

    static func testSavedRouteNamingAndViewWiring() {
        let suite = "saved-route-name-test-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assert(false, "route rename test defaults should create")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstRouteID = UUID()
        let secondRouteID = UUID()
        var names = SavedRouteDisplayNames(defaults: defaults)
        assertEqual(
            names.displayName(routeID: firstRouteID, defaultName: "Original"),
            "Original",
            "a route starts with its archive name"
        )
        assertEqual(
            names.rename(
                routeID: firstRouteID,
                defaultName: "Original",
                to: "  Riverside Ride  "
            ),
            "Riverside Ride",
            "route rename trims surrounding whitespace"
        )
        names.persist(to: defaults)
        var restoredNames = SavedRouteDisplayNames(defaults: defaults)
        assertEqual(
            restoredNames.displayName(
                routeID: firstRouteID,
                defaultName: "Original"
            ),
            "Riverside Ride",
            "route rename survives app restart"
        )
        assertEqual(
            restoredNames.rename(
                routeID: firstRouteID,
                defaultName: "Original",
                to: "  \n "
            ),
            "Riverside Ride",
            "blank route rename preserves the existing name"
        )
        _ = restoredNames.rename(
            routeID: secondRouteID,
            defaultName: "Second",
            to: "Second Ride"
        )
        assert(restoredNames.remove(routeID: secondRouteID),
               "deleting a route removes its local display name")
        assertEqual(
            restoredNames.displayName(
                routeID: secondRouteID,
                defaultName: "Second"
            ),
            "Second",
            "pruned routes fall back to their archive name"
        )

        var interaction = SavedRouteRenameInteraction()
        assertEqual(
            interaction.begin(routeID: firstRouteID, currentName: "Original"),
            nil,
            "starting a route rename has no previous draft"
        )
        interaction.updateDraft("Morning Ride")
        assertEqual(
            interaction.finishIfFocusMoved(to: firstRouteID),
            nil,
            "focus inside the active route field keeps editing"
        )
        assertEqual(
            interaction.finishIfFocusMoved(to: nil),
            SavedRouteRenameCommit(
                routeID: firstRouteID,
                proposedName: "Morning Ride"
            ),
            "moving focus commits the matching route rename"
        )

        let sourceURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Views/PlannedRoutesView.swift"
        )
        guard let source = try? String(
            contentsOf: sourceURL,
            encoding: .utf8
        ) else {
            assert(false, "Saved Routes source should be available")
            return
        }
        assert(
            source.contains("Text(\"Saved Routes\")") &&
                source.contains(
                    "Create a route or preview a saved route. Watch-supported routes are queued automatically."
                ),
            "Saved Routes uses the requested title and explanatory copy"
        )
        assert(
            source.contains("favoriteButton(for: route") &&
                source.contains("Image(systemName: favorite == nil ? \"star\" : \"star.fill\")") &&
                source.contains("Label(\"Create a Route\"") &&
                !source.contains("Navigate on iPhone") &&
                !source.contains("Available offline") &&
                !source.contains("Apple Maps · Saved on this iPhone"),
            "Saved Routes merges favorite state and removes obsolete route labels"
        )
        assert(
            source.contains("retrySendButton(route") &&
                !source.contains("arrow.up.circle") &&
                !source.contains("cancelSendButton("),
            "Saved Routes auto-queues Watch routes and only exposes failed-transfer retry"
        )
        assert(
            source.contains("TextField(\n                \"Route name\"") &&
                source.contains("SavedRouteRenameInteraction()"),
            "saved route names are editable inline"
        )
        assert(
            !source.contains("Image(systemName: \"checkmark.circle.fill\")") &&
                !source.contains("Ready on Watch"),
            "Watch-ready routes avoid passive green checkmarks"
        )
        assert(
            !source.contains("Powered by Strava") &&
                source.contains("Link(\"View on Strava\", destination: url)"),
            "saved Strava routes keep their source link without the Powered by Strava label"
        )
    }

    @MainActor
    static func testTopographicMapChoicesAreIndependent() {
        let suite = "topographic-map-choices-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assert(false, "test defaults should create")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let manager = OfflineMapManager(defaults: defaults)
        manager.topographicMapsEnabled = true
        assertEqual(
            try? manager.makeCustomBBoxRequest().target?.rendererFormatVersion,
            3,
            "showing saved iPhone contours does not turn a new map into a topo job"
        )
        manager.serverURLString =
            OfflineMapServiceConfig.developmentServerURLString
        manager.includeTopographyInNewMaps = true
        manager.topographicMapsEnabled = false
        assertEqual(
            try? manager.makeCustomBBoxRequest().target?.rendererFormatVersion,
            4,
            "topographic map detail requests format 4 independently of iPhone visibility"
        )
        assertEqual(try? manager.makeCustomBBoxRequest().target?.terrainProfileVersion,
                    nil, "custom cutouts must not assume a diagnostics peer")
        assertEqual(try? manager.makeCustomBBoxRequest(supportsTerrainExperiments: true).target?.terrainProfileVersion,
                    1, "terrain requires an explicit compatible-peer choice")
        let coarseRequest = try? manager.makeCustomBBoxRequest(supportsTerrainExperiments: true)
        let fineRequest = coarseRequest?.withFineHillshade(true)
        assertEqual(fineRequest?.target?.terrainProfileVersion, 2,
                    "fine hillshade upgrades the terrain request")
        assertEqual(fineRequest?.withFineHillshade(false).target?.terrainProfileVersion, 1,
                    "an older service can use the same request with coarse terrain")
        assertEqual(try? manager.makeCustomBBoxRequest().withFineHillshade(true).target?.terrainProfileVersion,
                    nil, "fine hillshade preserves contour-only downloads")
        let restored = OfflineMapManager(defaults: defaults)
        assert(restored.includeTopographyInNewMaps,
               "topographic map detail remains selected on the supported production server")
        assert(!restored.topographicMapsEnabled,
               "iPhone contour visibility survives independently")

        manager.serverURLString =
            OfflineMapServiceConfig.productionServerURLString
        assert(manager.includeTopographyInNewMaps,
               "switching to production preserves the supported topo choice")
        assertEqual(
            try? manager.makeCustomBBoxRequest().target?.rendererFormatVersion,
            4,
            "production map creation requests topography when selected")

        let contentView = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/ContentView.swift"
        )
        guard let source = try? String(contentsOf: contentView, encoding: .utf8) else {
            assert(false, "content view source should be available")
            return
        }
        assert(source.contains("$offlineMapManager.includeTopographyInNewMaps") &&
               source.contains("$offlineMapManager.topographicMapsEnabled"),
               "active map selection and Layers menu expose separate topo controls")
    }

    @MainActor
    static func testOfflineMapManagerRetiresOnlyFencedUnavailablePrecommit() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        for scenario in ["retire", "same-epoch", "commit", "accepted", "wrong-admission-device",
                         "wrong-receipt-operation", "foreign-app", "cleanup-failed", "cleanup-stale",
                         "device-changed", "epoch-changed", "write-failed",
                         "query-disconnected", "query-epoch-changed", "query-token-rotated",
                         "query-no-http-context"] {
            let suite = "fenced-retirement-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let namespace = BackgroundMapUploadSessionNamespace.identifier(bundleIdentifier: Bundle.main.bundleIdentifier)
            var operation = DeviceMapOperationRecord(schemaVersion: 1,
                deviceID: String(repeating: "a", count: 32), operationID: UUID(),
                sessionID: "old-session", mapID: "old-map", manifestReceipt: String(repeating: "b", count: 64),
                signedManifestReceipt: String(repeating: "c", count: 64), streamSHA256: String(repeating: "d", count: 64),
                streamBytes: 123, artifactFilename: "old.bmap", appNamespace: scenario == "foreign-app" ? "other-app" : namespace,
                createdAt: Date(timeIntervalSince1970: 1), connectionEpoch: 7, observation: "result_unknown",
                cleanup: "pending", usesDurableProtocol: true, lastReceipt: nil,
                admissionEpoch: String(repeating: "e", count: 32), admissionRevision: 42,
                commitRequestedAt: scenario == "commit" ? Date(timeIntervalSince1970: 2) : nil,
                cancellationRequestedAt: Date(timeIntervalSince1970: 2))
            if scenario == "accepted" {
                operation.lastReceipt = DeviceMapOperationReceipt(schemaVersion: 1, deviceID: operation.deviceID,
                    operationID: operation.wireOperationID, sessionID: operation.sessionID, mapID: operation.mapID,
                    manifestReceipt: operation.manifestReceipt, signedManifestReceipt: operation.signedManifestReceipt,
                    streamSHA256: operation.streamSHA256, streamBytes: operation.streamBytes,
                    phase: "accepted", revision: 3, status: nil)
            }
            let fixture = operation
            defaults.set(fixture.operationID.uuidString, forKey: "offlineMap.deviceOperationID")
            defaults.set(fixture.mapID, forKey: "offlineMap.lastTransfer.mapId")
            defaults.set(fixture.sessionID, forKey: "offlineMap.lastTransfer.sessionId")
            defaults.set("unconfirmed", forKey: "offlineMap.lastTransfer.outcome")
            let storeURL = directory.appendingPathComponent("\(scenario)/operations.json")
            try! DeviceMapOperationStore(url: storeURL).save(fixture)
            let store = scenario == "write-failed" ? DeviceMapOperationStore(url: storeURL, atomicWriter: { _, _ in
                throw DeviceMapOperationStore.StoreError.invalidStore
            }) : DeviceMapOperationStore(url: storeURL)
            let manager = OfflineMapManager(defaults: defaults,
                cacheDirectory: directory.appendingPathComponent("\(scenario)/cache"))
            manager.useMapOperationStoreForTesting(store)
            let ble = MapOperationRecoveryTestBLEManager()
            ble.recoveryDeviceID = fixture.deviceID
            ble.setConnectedDeviceIDForTesting(fixture.deviceID)
            ble.recoveryEpoch = 2
            ble.isConnected = true
            ble.isNavigationReady = true
            ble.deviceTransferSessionToken = scenario == "query-no-http-context" ? nil : "test-token"
            ble.deviceTransferMode = "map"
            var cleanupCount = 0
            manager.useFencedRetirementCleanupForTesting { _ in
                cleanupCount += 1
                if scenario == "cleanup-failed" { return false }
                if scenario != "cleanup-stale" {
                    assert(ble.handleDeviceTransferStatusNotification(Data("DSTS{\"enabled\":false,\"mode\":\"\"}".utf8)),
                           "cleanup uses the real fresh device-status parser")
                }
                if scenario == "device-changed" {
                    ble.recoveryDeviceID = "other-device"
                    ble.setConnectedDeviceIDForTesting("other-device")
                }
                if scenario == "epoch-changed" { ble.recoveryEpoch += 1 }
                return true
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [FirmwareRequestCaptureProtocol.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel(); FirmwareRequestCaptureProtocol.handler = nil }
            var paths: [String] = []
            FirmwareRequestCaptureProtocol.handler = { request, _ in
                paths.append(request.url!.lastPathComponent)
                if request.url!.lastPathComponent == fixture.wireOperationID,
                   scenario.hasPrefix("query-") {
                    let changeConnection = {
                        MainActor.assumeIsolated {
                            switch scenario {
                            case "query-disconnected": ble.isConnected = false
                            case "query-epoch-changed": ble.recoveryEpoch += 1
                            case "query-token-rotated": ble.deviceTransferSessionToken = "replacement-test-token"
                            default: break
                            }
                        }
                    }
                    if Thread.isMainThread { changeConnection() }
                    else { DispatchQueue.main.sync(execute: changeConnection) }
                }
                let object: [String: Any]
                if request.url!.lastPathComponent == "admission" {
                    object = ["schemaVersion": 1,
                        "deviceID": scenario == "wrong-admission-device" ? "other-device" : fixture.deviceID,
                        "admissionEpoch": scenario == "same-epoch" ? fixture.admissionEpoch! : String(repeating: "f", count: 32),
                        "admissionRevision": 42]
                } else {
                    object = ["schemaVersion": 1, "deviceID": fixture.deviceID,
                        "operationID": scenario == "wrong-receipt-operation" ? String(repeating: "0", count: 32) : fixture.wireOperationID,
                        "status": "result_unavailable"]
                }
                return (HTTPURLResponse(url: request.url!, statusCode: request.httpMethod == "POST" ? 409 : 200,
                    httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: object))
            }
            let client = MapTransferDeviceClient(baseURL: URL(string: "https://device.test:8080")!,
                sessionToken: "test-token", session: session)
            var clock = Date(timeIntervalSince1970: 100)
            var pollSleeps = 0
            var result: MapActivationConfirmationResult?
            do {
                result = try await manager.confirmActivatedMap(expectedMapId: fixture.mapID, sessionId: fixture.sessionID,
                    previousMapId: nil, previousSessionId: nil, previousSequence: nil, acceptedSequence: nil,
                    client: client, bleManager: ble, timeout: 1, now: { clock }, sleep: { _ in
                        pollSleeps += 1
                        clock.addTimeInterval(2)
                    })
            } catch {
                assertEqual(scenario, "write-failed", "only injected persistence failure may throw")
            }
            if scenario == "retire" {
                let persisted = try! store.records()[0]
                assertEqual(result, .retiredUnknown, "fresh fence plus verified cleanup retires only as unknown")
                assert(persisted.isRetiredUnknown && !persisted.isTerminal && persisted.lastReceipt == nil,
                       "retirement never fabricates cancellation, installation or a device receipt")
                assertEqual(paths, [fixture.wireOperationID, "admission"],
                            "retirement uses fresh reads and never refreshes an old PUT or sends old commit/cancel")
                assertEqual(cleanupCount, 1, "retirement requires transport cleanup")
                assert(!persisted.blocksNewTransfer(connectionEpoch: 2, processID: UUID()),
                       "the verified retired attempt releases admission for a new operation")
                manager.reconcileLastTransfer(bleManager: ble)
                assertEqual(manager.lastTransferOutcome, "unknown", "the UI stops waiting without claiming success")
                assert(!manager.canCancelCurrentMapOperation, "retired history cannot reacquire old cancellation")
                let queries = ble.requestedOperationIDs.count
                manager.reconcileLastTransfer(bleManager: ble)
                assertEqual(ble.requestedOperationIDs.count, queries, "retired history cannot restart polling")
            } else {
                assert(result != .retiredUnknown, "\(scenario) cannot release admission")
                assertEqual(try! store.records(), [fixture], "\(scenario) preserves the original operation")
                if scenario.hasPrefix("query-") {
                    assertEqual(paths, scenario == "query-no-http-context" ? [] : [fixture.wireOperationID],
                        "a stale recovery owner sends no further HTTP controls")
                    assertEqual(ble.requestedOperationIDs.count, 0, "a stale recovery owner must not poll the replacement BLE connection")
                    assertEqual(pollSleeps, 0, "a stale recovery owner exits immediately, not at the ten-minute deadline")
                    if case .continuesOnDevice? = result {} else {
                        assert(false, "a changed recovery session preserves the unresolved result")
                    }
                }
                if ["same-epoch", "commit", "accepted", "wrong-admission-device", "wrong-receipt-operation", "foreign-app"].contains(scenario) {
                    assertEqual(cleanupCount, 0, "\(scenario) cannot stop transport without a valid fence")
                }
            }
        }
    }

    @MainActor
    static func testOfflineMapManagerConfirmsAcceptedOperationAfterTransportExit() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        // After accepting a commit the device installs on its own, pushes the
        // MSTS receipt and then leaves transfer mode, revoking the HTTP session
        // while the BLE link that carries the receipt stays current.
        for scenario in ["exit-during-sleep", "exit-during-query", "exit-before-receipt",
                         "saved-result-link-not-ready", "accepted-link-lost"] {
            let suite = "accepted-exit-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let namespace = BackgroundMapUploadSessionNamespace.identifier(bundleIdentifier: Bundle.main.bundleIdentifier)
            let base = DeviceMapOperationRecord(schemaVersion: 1,
                deviceID: String(repeating: "a", count: 32), operationID: UUID(),
                sessionID: "accepted-session", mapID: "accepted-map", manifestReceipt: String(repeating: "b", count: 64),
                signedManifestReceipt: String(repeating: "c", count: 64), streamSHA256: String(repeating: "d", count: 64),
                streamBytes: 123, artifactFilename: "accepted.bmap", appNamespace: namespace,
                createdAt: Date(timeIntervalSince1970: 1), connectionEpoch: 2, observation: "commit_accepted",
                cleanup: "pending", usesDurableProtocol: true, lastReceipt: nil,
                admissionEpoch: String(repeating: "e", count: 32), admissionRevision: 42,
                commitRequestedAt: Date(timeIntervalSince1970: 2))
            let receipt = { (phase: String, revision: UInt64) in
                DeviceMapOperationReceipt(schemaVersion: 1, deviceID: base.deviceID,
                    operationID: base.wireOperationID, sessionID: base.sessionID, mapID: base.mapID,
                    manifestReceipt: base.manifestReceipt, signedManifestReceipt: base.signedManifestReceipt,
                    streamSHA256: base.streamSHA256, streamBytes: base.streamBytes,
                    phase: phase, revision: revision, status: nil)
            }
            let accepted = receipt("accepted", 3)
            let installed = receipt("installed", 4)
            var operation = base
            operation.lastReceipt = accepted
            if scenario == "saved-result-link-not-ready" {
                operation.observation = "installed_confirmed"
                operation.lastReceipt = installed
            }
            let fixture = operation
            defaults.set(fixture.operationID.uuidString, forKey: "offlineMap.deviceOperationID")
            defaults.set(fixture.mapID, forKey: "offlineMap.lastTransfer.mapId")
            defaults.set(fixture.sessionID, forKey: "offlineMap.lastTransfer.sessionId")
            defaults.set("unconfirmed", forKey: "offlineMap.lastTransfer.outcome")
            let store = DeviceMapOperationStore(url: directory.appendingPathComponent("\(scenario)/operations.json"))
            try! store.save(fixture)
            let manager = OfflineMapManager(defaults: defaults,
                cacheDirectory: directory.appendingPathComponent("\(scenario)/cache"))
            manager.useMapOperationStoreForTesting(store)
            let ble = MapOperationRecoveryTestBLEManager()
            ble.recoveryDeviceID = fixture.deviceID
            ble.setConnectedDeviceIDForTesting(fixture.deviceID)
            ble.recoveryEpoch = 2
            ble.isConnected = true
            ble.isNavigationReady = scenario != "saved-result-link-not-ready"
            ble.deviceTransferSessionToken = "test-token"
            ble.deviceTransferMode = "map"
            let deliverReceipt = { (operationReceipt: DeviceMapOperationReceipt) in
                let object = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(operationReceipt))
                let body = try! JSONSerialization.data(withJSONObject: ["operation": object])
                assert(ble.handleMapTransferStatusNotification(Data(DeviceBLEProtocol.mapTransferStatusPrefix.utf8) + body),
                       "the real MSTS parser accepts the device operation receipt")
            }
            let deliverAutomaticExit = {
                assert(ble.handleDeviceTransferStatusNotification(Data("DSTS{\"enabled\":false,\"mode\":\"\"}".utf8)),
                       "the real DSTS parser accepts the automatic transfer exit")
            }
            if scenario == "exit-before-receipt" {
                ble.onOperationStatusRequest = { deliverReceipt(installed) }
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [FirmwareRequestCaptureProtocol.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel(); FirmwareRequestCaptureProtocol.handler = nil }
            var paths: [String] = []
            FirmwareRequestCaptureProtocol.handler = { request, _ in
                var linkDropped = false
                let observe = {
                    MainActor.assumeIsolated {
                        paths.append(request.url!.lastPathComponent)
                        guard request.url!.lastPathComponent == fixture.wireOperationID else { return }
                        switch scenario {
                        case "exit-during-query":
                            deliverReceipt(installed)
                            deliverAutomaticExit()
                            linkDropped = true
                        case "accepted-link-lost":
                            ble.isConnected = false
                        default: break
                        }
                    }
                }
                if Thread.isMainThread { observe() } else { DispatchQueue.main.sync(execute: observe) }
                if linkDropped { throw URLError(.networkConnectionLost) }
                let body = request.url!.lastPathComponent == fixture.wireOperationID
                    ? try JSONEncoder().encode(accepted) : Data()
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            let client = MapTransferDeviceClient(baseURL: URL(string: "https://device.test:8080")!,
                sessionToken: "test-token", session: session)
            var clock = Date(timeIntervalSince1970: 100)
            var pollSleeps = 0
            var result: MapActivationConfirmationResult?
            do {
                result = try await manager.confirmActivatedMap(expectedMapId: fixture.mapID, sessionId: fixture.sessionID,
                    previousMapId: nil, previousSessionId: nil, previousSequence: nil, acceptedSequence: nil,
                    client: client, bleManager: ble, timeout: 60, now: { clock }, sleep: { _ in
                        pollSleeps += 1
                        clock.addTimeInterval(2)
                        guard pollSleeps == 1 else { return }
                        switch scenario {
                        case "exit-during-sleep":
                            deliverReceipt(installed)
                            deliverAutomaticExit()
                        case "exit-before-receipt":
                            deliverAutomaticExit()
                        default: break
                        }
                    })
            } catch {
                assert(false, "\(scenario) cannot fail an accepted operation: \(error)")
            }
            let persisted = try! store.records()[0]
            if scenario == "accepted-link-lost" {
                if case .continuesOnDevice? = result {} else {
                    assert(false, "a changed BLE link still yields accepted work to a fresh owner")
                }
                assertEqual(persisted, fixture, "a lost link preserves the accepted operation")
                assertEqual(ble.requestedOperationIDs.count, 0, "accepted work never polls a changed BLE link")
                assertEqual(pollSleeps, 0, "a lost link exits immediately")
                continue
            }
            assertEqual(result, .installed, "\(scenario) confirms the autonomous installation in the foreground")
            assertEqual(persisted.observation, "installed_confirmed", "\(scenario) records the installed receipt")
            assertEqual(persisted.lastReceipt?.phase, "installed", "\(scenario) keeps the device receipt")
            assertEqual(paths.filter { $0 == fixture.wireOperationID }.count,
                scenario == "saved-result-link-not-ready" ? 0 : 1,
                "\(scenario) sends no operation query through the revoked HTTP session")
            if scenario == "saved-result-link-not-ready" {
                assertEqual(ble.requestedOperationIDs.count, 0, "a saved result needs no live link")
            }
        }
    }

    @MainActor
    static func testOfflineMapManagerCancelsUnusedIncompatibleMapAdmission() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        for scenario in ["cancelled", "response-lost", "wrong-receipt", "response-context-changed", "device-changed",
                         "selected-mismatch", "context-changed", "prior-upload", "prior-commit", "foreign-app", "write-failed"] {
            let suite = "incompatible-map-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let namespace = BackgroundMapUploadSessionNamespace.identifier(bundleIdentifier: Bundle.main.bundleIdentifier)
            let fixture = DeviceMapOperationRecord(schemaVersion: 1,
                deviceID: String(repeating: "a", count: 32), operationID: UUID(), sessionID: "session", mapID: "map",
                manifestReceipt: String(repeating: "b", count: 64), signedManifestReceipt: String(repeating: "c", count: 64),
                streamSHA256: String(repeating: "d", count: 64), streamBytes: 123, artifactFilename: "map.bmap",
                appNamespace: scenario == "foreign-app" ? "other-app" : namespace, createdAt: Date(), connectionEpoch: 2,
                observation: "in_progress", cleanup: "pending", usesDurableProtocol: true, lastReceipt: nil,
                admissionEpoch: String(repeating: "e", count: 32), admissionRevision: 42,
                uploadAttemptID: scenario == "prior-upload" ? UUID() : nil,
                observationProcessID: DeviceMapOperationStore.observationProcessID,
                commitRequestedAt: scenario == "prior-commit" ? Date() : nil)
            let url = directory.appendingPathComponent("\(scenario)/operations.json")
            try! DeviceMapOperationStore(url: url).save(fixture)
            let store = scenario == "write-failed" ? DeviceMapOperationStore(url: url, atomicWriter: { _, _ in
                throw DeviceMapOperationStore.StoreError.invalidStore
            }) : DeviceMapOperationStore(url: url)
            defaults.set(fixture.operationID.uuidString, forKey: "offlineMap.deviceOperationID")
            let manager = OfflineMapManager(defaults: defaults, cacheDirectory: directory.appendingPathComponent("\(scenario)/cache"))
            manager.useMapOperationStoreForTesting(store)
            let ble = MapOperationRecoveryTestBLEManager()
            ble.recoveryDeviceID = fixture.deviceID
            ble.setConnectedDeviceIDForTesting(fixture.deviceID)
            ble.recoveryEpoch = 2
            ble.isConnected = true
            ble.isNavigationReady = true
            ble.deviceTransferSessionToken = "test-token"
            ble.deviceTransferMode = "map"
            if scenario == "selected-mismatch" { ble.recoveryDeviceID = "other-device" }
            let context = ble.captureMapTransferHTTPStatusContext()!
            if scenario == "device-changed" { ble.recoveryDeviceID = "other-device" }
            if scenario == "context-changed" { ble.recoveryEpoch += 1 }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [FirmwareRequestCaptureProtocol.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel(); FirmwareRequestCaptureProtocol.handler = nil }
            var paths: [String] = []
            FirmwareRequestCaptureProtocol.handler = { request, _ in
                paths.append(request.url!.lastPathComponent)
                assertEqual(request.httpMethod, "POST", "rejection never uploads a stream or sends commit")
                if request.url!.lastPathComponent == "acknowledge" {
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
                }
                assertEqual(request.url!.lastPathComponent, "cancel", "only explicit cancellation releases an unused admission")
                assertEqual(request.value(forHTTPHeaderField: "X-Map-Operation-ID"), fixture.wireOperationID, "cancel preserves exact operation")
                assertEqual(request.value(forHTTPHeaderField: "X-Map-Operation-Admission-Epoch"), fixture.admissionEpoch, "cancel preserves original epoch")
                let persisted = try! store.records()[0]
                assert(persisted.cancellationRequestedAt != nil, "intent is durable before POST")
                if scenario == "response-lost" { throw URLError(.networkConnectionLost) }
                if scenario == "response-context-changed" {
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { ble.recoveryEpoch += 1 }
                    } else {
                        DispatchQueue.main.sync {
                            MainActor.assumeIsolated { ble.recoveryEpoch += 1 }
                        }
                    }
                }
                let receipt: [String: Any] = ["schemaVersion": 1, "deviceID": fixture.deviceID,
                    "operationID": scenario == "wrong-receipt" ? String(repeating: "0", count: 32) : fixture.wireOperationID,
                    "sessionID": fixture.sessionID, "mapID": fixture.mapID, "manifestReceipt": fixture.manifestReceipt,
                    "signedManifestReceipt": fixture.signedManifestReceipt, "streamSHA256": fixture.streamSHA256,
                    "streamBytes": fixture.streamBytes, "phase": "cancelled", "revision": 1]
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                        try JSONSerialization.data(withJSONObject: receipt))
            }
            let client = MapTransferDeviceClient(baseURL: URL(string: "https://device.test:8080")!, sessionToken: "test-token", session: session)
            do {
                try await manager.rejectMapStreamBeforeUploadForTesting(.signingKeyNotTrusted,
                    operation: fixture, client: client, bleManager: ble, context: context)
                assert(false, "a rejection must always reach the caller")
            } catch OfflineMapPlatformError.mapStreamCompatibilityRejected(let rejection) {
                assertEqual(rejection, .signingKeyNotTrusted, "control failure cannot hide the original rejection")
            } catch { assert(false, "the original rejection is preserved") }
            assert(manager.errorMessage?.contains("does not trust this map's signing key") == true, "the preflight cause remains visible")
            let persisted = try! store.records()[0]
            if scenario == "cancelled" {
                assertEqual(paths, ["cancel", "acknowledge"], "matching saved terminal receipt permits ACK")
                assertEqual(persisted.observation, "cancelled_before_commit", "device cancellation releases the journal")
                assert(persisted.acknowledgedAt != nil && persisted.commitRequestedAt == nil, "cancel never commits or claims installed")
            } else if ["response-lost", "wrong-receipt", "response-context-changed"].contains(scenario) {
                assertEqual(paths, ["cancel"], "uncertain cancellation never ACKs")
                assert(persisted.cancellationRequestedAt != nil && !persisted.isTerminal && persisted.lastReceipt == nil,
                       "lost or foreign response remains unresolved with durable intent")
            } else {
                assert(paths.isEmpty, "\(scenario) cannot acquire automatic cancellation")
                assertEqual(persisted, fixture, "\(scenario) preserves existing ownership")
            }
        }
    }

    @MainActor
    static func testOfflineMapManagerRecoversDurableOperationIndependentlyOfSummary() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let deviceID = String(repeating: "a", count: 32)
        let namespace = BackgroundMapUploadSessionNamespace.identifier(
            bundleIdentifier: Bundle.main.bundleIdentifier)

        func cancellationReceipt(for record: DeviceMapOperationRecord) throws -> DeviceMapOperationReceipt {
            try JSONDecoder().decode(DeviceMapOperationReceipt.self,
                from: JSONSerialization.data(withJSONObject: [
                    "schemaVersion": 1, "deviceID": record.deviceID,
                    "operationID": record.wireOperationID, "sessionID": record.sessionID,
                    "mapID": record.mapID, "manifestReceipt": record.manifestReceipt,
                    "signedManifestReceipt": record.signedManifestReceipt,
                    "streamSHA256": record.streamSHA256, "streamBytes": record.streamBytes,
                    "phase": "cancelled", "revision": 1]))
        }

        for scenario in ["unknown", "installed", "unconfirmed", "missing-pointer", "stale-pointer", "stale-legacy-pointer", "ambiguous-pointer", "unavailable-pointer", "legacy", "other-device", "other-app", "terminal"] {
            let suite = "map-operation-recovery-\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suite) else {
                fatalError("test defaults unavailable")
            }
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("previous-map", forKey: "offlineMap.lastTransfer.mapId")
            defaults.set("previous-session", forKey: "offlineMap.lastTransfer.sessionId")
            defaults.set("previous.bmap", forKey: "offlineMap.lastTransfer.artifactFilename")
            let previousOutcome = ["unknown", "installed", "unconfirmed"].contains(scenario)
                ? scenario : "unknown"
            defaults.set(previousOutcome, forKey: "offlineMap.lastTransfer.outcome")

            let fixtureDeviceID = scenario == "other-device"
                ? String(repeating: "e", count: 32) : deviceID
            let fixtureNamespace = scenario == "other-app"
                ? "other.app.map-transfer.background" : namespace
            var record = DeviceMapOperationRecord(
                schemaVersion: 1, deviceID: fixtureDeviceID, operationID: UUID(),
                sessionID: "pending-session", mapID: "pending-map",
                manifestReceipt: String(repeating: "b", count: 64),
                signedManifestReceipt: String(repeating: "c", count: 64),
                streamSHA256: String(repeating: "d", count: 64), streamBytes: 123,
                artifactFilename: "pending.bmap", appNamespace: fixtureNamespace,
                createdAt: Date(timeIntervalSince1970: 1), connectionEpoch: 7,
                observation: "result_unknown", cleanup: "pending", usesDurableProtocol: true,
                lastReceipt: nil, cancellationRequestedAt: Date(timeIntervalSince1970: 2))
            if scenario == "legacy" { record.usesDurableProtocol = false }
            if scenario == "installed" { record.observation = "cancel_requested" }
            if scenario == "terminal" {
                let receipt = try! cancellationReceipt(for: record)
                assert(record.apply(receipt), "terminal history requires an exact device receipt")
                record.cleanup = "complete"
            }
            if !["missing-pointer", "ambiguous-pointer"].contains(scenario) {
                defaults.set(record.operationID.uuidString, forKey: "offlineMap.deviceOperationID")
            }
            let store = DeviceMapOperationStore(url: directory
                .appendingPathComponent("\(scenario)/operations.json"))
            do {
                try store.save(record)
                if ["stale-pointer", "stale-legacy-pointer", "ambiguous-pointer"].contains(scenario) {
                    var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as! [String: Any]
                    object["operationID"] = UUID().uuidString
                    var other = try JSONDecoder().decode(DeviceMapOperationRecord.self,
                        from: JSONSerialization.data(withJSONObject: object))
                    if scenario == "stale-pointer" {
                        let receipt = try cancellationReceipt(for: other)
                        assert(other.apply(receipt), "old pointer names exact terminal history")
                    }
                    if scenario == "stale-legacy-pointer" { other.usesDurableProtocol = false }
                    if scenario != "ambiguous-pointer" {
                        defaults.set(other.operationID.uuidString, forKey: "offlineMap.deviceOperationID")
                    }
                    try store.save(other)
                }
                if scenario == "unavailable-pointer" {
                    defaults.set(UUID().uuidString, forKey: "offlineMap.deviceOperationID")
                }
                let original = try store.records()
                let manager = OfflineMapManager(defaults: defaults,
                    cacheDirectory: directory.appendingPathComponent("\(scenario)/cache"))
                manager.useMapOperationStoreForTesting(store)
                let ble = MapOperationRecoveryTestBLEManager()
                ble.recoveryDeviceID = deviceID
                ble.isConnected = true
                ble.isNavigationReady = true
                manager.reconcileLastTransfer(bleManager: ble)

                if ["unknown", "installed", "unconfirmed", "missing-pointer", "stale-pointer", "stale-legacy-pointer"].contains(scenario) {
                    assertEqual(ble.requestedOperationIDs, [record.wireOperationID],
                        "an unresolved durable operation is queried independently of the \(scenario) summary")
                    assertEqual(manager.lastTransferMapId, record.mapID,
                        "recovery projects the operation's canonical map identity")
                    assertEqual(defaults.string(forKey: "offlineMap.lastTransfer.sessionId"), record.sessionID,
                        "recovery projects the exact operation session")
                    assertEqual(defaults.string(forKey: "offlineMap.lastTransfer.artifactFilename"), record.artifactFilename,
                        "recovery cannot retain an unrelated artifact filename")
                    assertEqual(manager.lastTransferOutcome, "unconfirmed",
                        "recovery awaits a device receipt instead of inferring success")
                    assert(record.blocksNewTransfer(connectionEpoch: ble.transferConnectionEpoch,
                        processID: DeviceMapOperationStore.observationProcessID),
                        "admission remains fenced until an exact terminal receipt")
                } else {
                    assert(ble.requestedOperationIDs.isEmpty,
                        "\(scenario) history cannot acquire durable recovery")
                    assertEqual(manager.lastTransferMapId, "previous-map",
                        "\(scenario) history cannot replace the transfer summary")
                    assertEqual(manager.lastTransferOutcome, previousOutcome,
                        "\(scenario) history keeps its outcome")
                }
                assertEqual(try store.records(), original,
                    "summary recovery preserves cancellation, receipts and the original observation binding")
                if scenario == "unknown" {
                    let unavailable = try JSONSerialization.data(withJSONObject: [
                        "operation": ["schemaVersion": 1, "deviceID": record.deviceID,
                            "operationID": record.wireOperationID, "status": "result_unavailable"]])
                    assert(ble.handleMapTransferStatusNotification(
                        Data(DeviceBLEProtocol.mapTransferStatusPrefix.utf8) + unavailable),
                        "recovery receives a fresh authenticated exact-operation reply")
                    let queriesBeforeRecovery = ble.requestedOperationIDs.count
                    manager.reconcileLastTransfer(bleManager: ble)
                    assert(manager.isDeviceTransferBusy,
                        "a fresh unavailable result starts the saved precommit cancellation recovery")
                    assertEqual(ble.requestedOperationIDs.count, queriesBeforeRecovery,
                        "polling must not clear the fresh proof before the scheduled recovery uses it")
                    manager.reconcileLastTransfer(bleManager: ble)
                    assertEqual(ble.requestedOperationIDs.count, queriesBeforeRecovery,
                        "polling yields while the foreground recovery owns query and control")
                    let statusRequestsBeforeMonitor = ble.mapStatusRequests
                    manager.pollActivationReconciliationForTesting(bleManager: ble)
                    assertEqual(ble.mapStatusRequests, statusRequestsBeforeMonitor,
                        "the background monitor cannot queue status snapshots during foreground recovery")
                    assertEqual(ble.requestedOperationIDs.count, queriesBeforeRecovery,
                        "the background monitor cannot invalidate the foreground operation proof")
                    assertEqual(try store.records(), original,
                        "starting transport recovery does not infer a terminal map result")
                }
                if ["unknown", "installed", "unconfirmed"].contains(scenario) {
                    var receipt = try cancellationReceipt(for: record)
                    if scenario == "installed" {
                        // Exercise the retained-terminal branch after the UI
                        // already presented accepted/wait state for this map.
                        var fields: [String: Any] = [
                            "schemaVersion": 1, "deviceID": record.deviceID,
                            "operationID": record.wireOperationID, "sessionID": record.sessionID,
                            "mapID": record.mapID, "manifestReceipt": record.manifestReceipt,
                            "signedManifestReceipt": record.signedManifestReceipt,
                            "streamSHA256": record.streamSHA256, "streamBytes": record.streamBytes,
                            "phase": "accepted", "revision": 1]
                        let accepted = try JSONDecoder().decode(DeviceMapOperationReceipt.self,
                            from: JSONSerialization.data(withJSONObject: fields))
                        let persistedAccepted = try store.ingest(accepted)
                        assert(persistedAccepted != nil, "the exact accepted receipt is persisted")
                        manager.reconcileLastTransfer(bleManager: ble)
                        assert(manager.statusMessage.contains("Waiting for installation"),
                            "the real manager presents accepted/wait state")
                        fields["phase"] = "failed"
                        fields["revision"] = 2
                        receipt = try JSONDecoder().decode(DeviceMapOperationReceipt.self,
                            from: JSONSerialization.data(withJSONObject: fields))
                    }
                    guard let terminal = try store.ingest(receipt) else {
                        fatalError("exact cancellation receipt must reconcile the original operation")
                    }
                    ble.isConnected = false
                    ble.isNavigationReady = false
                    manager.reconcileLastTransfer(bleManager: ble)
                    assertEqual(manager.lastTransferOutcome, scenario == "installed" ? "failed" : "cancelled",
                        "an exact device receipt settles the canonical recovered map")
                    if scenario == "installed" {
                        assertEqual(manager.statusMessage, "Map installation failed",
                            "a retained failed receipt replaces stale accepted/wait text")
                        assert(manager.errorMessage != nil,
                            "the terminal failure still presents its device error")
                    }
                    assert(!terminal.blocksNewTransfer(connectionEpoch: ble.transferConnectionEpoch,
                        processID: DeviceMapOperationStore.observationProcessID),
                        "only the exact terminal result releases operation admission")
                }
            } catch {
                fatalError("map operation recovery fixture \(scenario) failed: \(error)")
            }
        }
    }

    @MainActor
    static func testOfflineMapManagerRestoresLastTransferIdentity() {
        let suite = "offline-map-transfer-test-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assert(false, "test defaults should create")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("custom-map-shanghai", forKey: "offlineMap.lastTransfer.mapId")
        defaults.set("unconfirmed", forKey: "offlineMap.lastTransfer.outcome")
        defaults.set("shanghai-session", forKey: "offlineMap.lastTransfer.sessionId")
        defaults.set(
            ["custom-map-shanghai.zip": "Shanghai"],
            forKey: "offlineMap.packDisplayNames"
        )

        let manager = OfflineMapManager(defaults: defaults)
        assertEqual(manager.lastTransferMapId, "custom-map-shanghai", "last transfer map id survives app restart")
        assertEqual(manager.lastTransferOutcome, "unconfirmed", "last transfer outcome survives app restart")
        assertEqual(manager.lastTransferDescription, "Shanghai — unconfirmed", "last transfer identifies the selected saved map")
        assert(manager.hasPendingDeviceActivation,
               "unconfirmed activation keeps its status visible after app restart")

        let bleManager = BLEManager()
        bleManager.mapTransferActiveMapId = "old-map"
        bleManager.mapTransferActiveSessionId = "old-session"
        bleManager.mapTransferActivationStatus = "idle"
        manager.reconcileLastTransfer(bleManager: bleManager)
        assertEqual(
            manager.statusMessage,
            "Waiting for device map status",
            "a restored transfer waits for fresh authenticated device status"
        )
        for staleState in ["installed", "failed", "activating"] {
            bleManager.mapTransferActiveMapId = "custom-map-shanghai"
            bleManager.mapTransferActiveSessionId = "shanghai-session"
            bleManager.mapTransferActivationMapId = "custom-map-shanghai"
            bleManager.mapTransferActivationSessionId = "shanghai-session"
            bleManager.mapTransferActivationStatus = staleState
            bleManager.mapTransferActivationSequence = 3
            bleManager.mapTransferActivationStep = 2
            bleManager.mapTransferActivationStepCount = 3
            bleManager.mapTransferActivationProgress = 90
            manager.reconcileLastTransfer(bleManager: bleManager)
            assertEqual(manager.lastTransferOutcome, "unconfirmed",
                        "stale cached \(staleState) cannot settle the restored attempt")
            assertEqual(manager.statusMessage, "Waiting for device map status",
                        "stale cached \(staleState) preserves the fresh-status wait")
            assert(manager.activationProgress == nil && manager.errorMessage == nil,
                   "stale progress and failures are not projected before authenticated status")
        }
        bleManager.applyAuthenticatedMapTransferStatus(
            MapTransferDeviceStatus(
                enabled: false,
                activeMapId: "old-map",
                activeSessionId: "old-session",
                activation: nil,
                protocols: [1, 2],
                streamFormatVersions: [1],
                streamTrust: nil,
                firmwareVersion: nil,
                firmwareBuild: nil,
                firmwareGitSha: nil
            )
        )
        manager.reconcileLastTransfer(bleManager: bleManager)
        assertEqual(manager.lastTransferOutcome, "unknown",
                    "an idle rebooted device does not claim activation is still running")
        assertEqual(
            manager.statusMessage,
            "The device result for this map was not observed. Send it again to verify the installation.",
            "an unobservable result asks for a verifying re-send instead of polling forever"
        )
        assert(!manager.hasPendingDeviceActivation, "an unknown result stops activation polling")
    }

    @MainActor
    static func testOfflineMapManagerResendsUnobservedLegacyResult() {
        let suite = "offline-map-unobserved-result-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assert(false, "test defaults should create")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("map-1", forKey: "offlineMap.lastTransfer.mapId")
        defaults.set("unconfirmed", forKey: "offlineMap.lastTransfer.outcome")
        defaults.set("map-1-manifest", forKey: "offlineMap.lastTransfer.sessionId")
        defaults.set(4, forKey: "offlineMap.lastTransfer.previousSequence")
        // The device rebooted after selecting this session: the pointer remains,
        // but no activation for it survives and no terminal result will arrive.
        let bleManager = BLEManager()
        bleManager.applyAuthenticatedMapTransferStatus(
            try! JSONDecoder().decode(MapTransferDeviceStatus.self, from: Data("""
            {"activeMapId":"map-1","activeSessionId":"map-1-manifest"}
            """.utf8)))

        let observing = OfflineMapManager(defaults: defaults)
        observing.recordTransferObservationForTesting(connectionEpoch: bleManager.transferConnectionEpoch)
        observing.reconcileLastTransfer(bleManager: bleManager)
        assertEqual(observing.lastTransferOutcome, "unconfirmed",
                    "the observing connection keeps waiting for its own terminal activation")

        let unbound = OfflineMapManager(defaults: defaults)
        unbound.recordTransferObservationForTesting(connectionEpoch: bleManager.transferConnectionEpoch &+ 1)
        unbound.reconcileLastTransfer(bleManager: bleManager)
        assertEqual(unbound.lastTransferOutcome, "unknown",
                    "an exact pointer after a reconnect or reboot is not installation evidence")
        assert(!unbound.hasPendingDeviceActivation && unbound.activationProgress == nil,
               "an unknown result stops polling and clears stale progress")

        for state in ["installed", "failed"] {
            bleManager.applyAuthenticatedMapTransferStatus(
                try! JSONDecoder().decode(MapTransferDeviceStatus.self, from: Data("""
                {"activeMapId":"map-1","activeSessionId":"map-1-manifest","activation":{"status":"\(state)","sequence":5,"sessionId":"map-1-manifest","mapId":"map-1"}}
                """.utf8)))
            for reconnected in [false, true] {
                defaults.set("unconfirmed", forKey: "offlineMap.lastTransfer.outcome")
                let restored = OfflineMapManager(defaults: defaults)
                if reconnected {
                    restored.recordTransferObservationForTesting(
                        connectionEpoch: bleManager.transferConnectionEpoch &+ 1)
                }
                restored.reconcileLastTransfer(bleManager: bleManager)
                assertEqual(restored.lastTransferOutcome, "unknown",
                            "a terminal \(state) cannot bind after relaunch or reconnect")
                assert(!restored.hasPendingDeviceActivation && restored.activationProgress == nil &&
                       restored.errorMessage == nil,
                       "an unbound terminal result leaves the verifying re-send available")
            }
            defaults.set("unconfirmed", forKey: "offlineMap.lastTransfer.outcome")
            let current = OfflineMapManager(defaults: defaults)
            current.recordTransferObservationForTesting(connectionEpoch: bleManager.transferConnectionEpoch)
            current.reconcileLastTransfer(bleManager: bleManager)
            assertEqual(current.lastTransferOutcome, state,
                        "the original observing connection still accepts matching terminal status")
        }
    }

    private struct SavedGoldenMap {
        let packURL: URL
        let artifact: OfflineMapArtifact
        let trustStore: BikeMapStreamTrustStore
        let installed: DeviceInstalledMap
    }

    /// Saves the signed golden map, with its record, as a downloaded map.
    private static func saveGoldenMap(in directory: URL, jobID: String? = nil) -> SavedGoldenMap {
        let signedFixtureURL = URL(
            fileURLWithPath: "map-platform/backend/tests/fixtures/map_stream_v1_golden.txt"
        )
        let signedFixtureText = try! String(contentsOf: signedFixtureURL, encoding: .utf8)
        let signedFixture = Dictionary(
            uniqueKeysWithValues: signedFixtureText.split(separator: "\n").map { line in
                let parts = line.split(
                    separator: "=",
                    maxSplits: 1,
                    omittingEmptySubsequences: false
                )
                return (String(parts[0]), String(parts[1]))
            }
        )
        let signedStream = Data(hex: signedFixture["stream_hex"]!)!
        let signedPublicKey = Data(hex: signedFixture["public_key_x963_hex"]!)!
        let signedPublicKeyHash = FirmwareUpdateManager.sha256Hex(signedPublicKey)
        let signedArtifact = OfflineMapArtifact(
            format: OfflineMapArtifact.bikeMapStreamFormat,
            mediaType: "application/vnd.openbikecomputer.map-stream",
            filename: "golden-map.bmap",
            objectKey: "maps/golden-map/bike-map-stream-v1/map-test-2026-01/" +
                "\(signedPublicKeyHash)/\(String(repeating: "1", count: 64))/" +
                "\(String(repeating: "2", count: 64))/" +
                "\(signedFixture["signed_manifest_receipt"]!).bmap",
            bytes: Int64(signedStream.count),
            sha256: FirmwareUpdateManager.sha256Hex(signedStream),
            manifestReceipt: signedFixture["manifest_receipt"],
            signedManifestReceipt: signedFixture["signed_manifest_receipt"],
            signatureKeyId: "map-test-2026-01",
            signatureKeySha256: signedPublicKeyHash,
            producerBuildSha256: String(repeating: "1", count: 64),
            producerImageDigest: "sha256:" + String(repeating: "2", count: 64),
            requiredIosBuild: "100",
            requiredIosGitSha: String(repeating: "a", count: 40),
            requiredIosBuildSha256: String(repeating: "b", count: 64),
            requiredFirmwareVersion: nil,
            requiredFirmwareBuild: nil,
            requiredFirmwareGitSha: nil
        )
        let signedTrustStore = BikeMapStreamTrustStore(publicKeysByID: [
            "map-test-2026-01": signedPublicKey,
        ])

        let packURL = directory.appendingPathComponent(signedArtifact.filename)
        try! signedStream.write(to: packURL)
        try! SavedMapArtifactMetadataStore.save(SavedMapArtifactMetadata(
            schemaVersion: 1, mapID: "golden-map", displayName: "Golden map",
            localArtifactFilename: packURL.lastPathComponent,
            streamFormatVersion: 1, rendererFormatVersion: nil,
            jobID: jobID, serverURLString: nil, clientInstallationID: nil,
            primaryArtifact: signedArtifact, legacyArtifact: nil,
            lastTransferProtocol: 2, lastTransferStreamFormat: 1,
            lastTransferSessionID: signedArtifact.signedManifestReceipt,
            lastBackgroundTaskID: nil, lastDeviceSequence: nil, lastDeviceState: nil,
            lastDeviceStep: nil, lastDeviceStepCount: nil, lastDeviceProgress: nil,
            expectedActiveMapID: nil, expectedActiveSessionID: nil, lastTransferOutcome: nil
        ), for: packURL)
        let installed = DeviceInstalledMap(
            sessionID: signedArtifact.signedManifestReceipt!, mapID: "golden-map",
            manifestReceipt: signedArtifact.manifestReceipt!,
            signedManifestReceipt: signedArtifact.signedManifestReceipt!,
            displayName: "Golden map", payloadBytes: UInt64(signedStream.count), boundsE7: nil)
        return SavedGoldenMap(packURL: packURL, artifact: signedArtifact,
                              trustStore: signedTrustStore, installed: installed)
    }

    @MainActor
    static func testUnknownInstalledMapRetryBypassesSelection() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("unknown-map-retry-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let golden = saveGoldenMap(in: directory)
        let packURL = golden.packURL
        let installed = golden.installed

        for outcome in ["installed", "unknown"] {
            let suite = "unknown-map-retry-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("golden-map", forKey: "offlineMap.lastTransfer.mapId")
            defaults.set(outcome, forKey: "offlineMap.lastTransfer.outcome")
            defaults.set(packURL.lastPathComponent, forKey: "offlineMap.lastTransfer.artifactFilename")
            defaults.set(installed.sessionID, forKey: "offlineMap.lastTransfer.sessionId")
            let manager = OfflineMapManager(defaults: defaults, cacheDirectory: directory,
                mapStreamTrustStore: golden.trustStore)
            let store = DeviceMapOperationStore(url: directory.appendingPathComponent(outcome + ".json"))
            manager.useMapOperationStoreForTesting(store)
            let ble = MapLibraryCommandTestBLEManager()
            ble.publish(maps: [installed], selected: installed.sessionID, command: "previous")
            assertEqual(manager.needsMapInstallationRetry(packURL), outcome == "unknown",
                        "only an unknown result offers an installation retry")
            defaults.set("different-session", forKey: "offlineMap.lastTransfer.sessionId")
            assert(!manager.needsMapInstallationRetry(packURL), "retry belongs to the exact signed artifact")
            defaults.set(installed.sessionID, forKey: "offlineMap.lastTransfer.sessionId")

            manager.transferCachedPack(at: packURL, bleManager: ble)
            let deadline = Date().addingTimeInterval(3)
            while manager.isDeviceTransferBusy && Date() < deadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            assert(!manager.isDeviceTransferBusy, "cached transfer settles without a device")
            let records = try! store.records()
            if outcome == "installed" {
                assert(records.isEmpty && manager.statusMessage == "map already in use",
                       "normal installed maps retain the selection shortcut")
            } else {
                assert(records.count == 1 && records.first?.sessionID == installed.sessionID,
                       "retry of an unknown result creates a fresh upload operation despite installed inventory")
                assert(manager.errorMessage != nil && manager.lastTransferOutcome != "installed",
                       "a disconnected test device cannot manufacture installation proof")
            }
        }
    }

    /// A map transferred earlier, together with the summary of that transfer.
    private static func saveEarlierInstalledMap(
        in directory: URL, like golden: SavedGoldenMap, defaults: UserDefaults
    ) -> URL {
        let packURL = directory.appendingPathComponent("earlier-map.bmap")
        try! Data("earlier map".utf8).write(to: packURL)
        var metadata = SavedMapArtifactMetadataStore.load(for: golden.packURL)!
        metadata = SavedMapArtifactMetadata(
            schemaVersion: 1, mapID: "earlier-map", displayName: "Earlier map",
            localArtifactFilename: packURL.lastPathComponent,
            streamFormatVersion: 1, rendererFormatVersion: nil,
            jobID: nil, serverURLString: nil, clientInstallationID: nil,
            primaryArtifact: metadata.primaryArtifact, legacyArtifact: nil,
            lastTransferProtocol: 2, lastTransferStreamFormat: 1,
            lastTransferSessionID: "earlier-session",
            lastBackgroundTaskID: nil, lastDeviceSequence: nil, lastDeviceState: nil,
            lastDeviceStep: nil, lastDeviceStepCount: nil, lastDeviceProgress: nil,
            expectedActiveMapID: "earlier-map", expectedActiveSessionID: "earlier-session",
            lastTransferOutcome: "installed")
        try! SavedMapArtifactMetadataStore.save(metadata, for: packURL)
        defaults.set("earlier-map", forKey: "offlineMap.lastTransfer.mapId")
        defaults.set("installed", forKey: "offlineMap.lastTransfer.outcome")
        defaults.set(packURL.lastPathComponent, forKey: "offlineMap.lastTransfer.artifactFilename")
        defaults.set("earlier-session", forKey: "offlineMap.lastTransfer.sessionId")
        return packURL
    }

    @MainActor
    static func testMapTransferOutcomeBelongsToItsOwnMap() async {
        // "join-failed": the transfer ends before the upload.
        // "newer-version": the earlier transfer sent an older version of this map.
        // "refused": another transfer still owns the device, so none starts.
        for scenario in ["join-failed", "newer-version", "refused"] {
            let suite = "transfer-outcome-owner-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(suite, isDirectory: true)
            try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let golden = saveGoldenMap(in: directory)
            let earlierURL = saveEarlierInstalledMap(in: directory, like: golden, defaults: defaults)
            let earlier = SavedMapArtifactMetadataStore.load(for: earlierURL)
            if scenario == "newer-version" {
                defaults.set("golden-map", forKey: "offlineMap.lastTransfer.mapId")
                defaults.set(golden.packURL.lastPathComponent, forKey: "offlineMap.lastTransfer.artifactFilename")
                defaults.set("older-version-session", forKey: "offlineMap.lastTransfer.sessionId")
            }
            let manager = OfflineMapManager(defaults: defaults, cacheDirectory: directory,
                                            mapStreamTrustStore: golden.trustStore)
            let store = DeviceMapOperationStore(url: directory.appendingPathComponent("operations.json"))
            manager.useMapOperationStoreForTesting(store)
            let ble = MapLibraryCommandTestBLEManager()
            if scenario == "refused" {
                try! store.save(DeviceMapOperationRecord(
                    schemaVersion: 1, deviceID: ble.activeDeviceID!, operationID: UUID(),
                    sessionID: "third-session", mapID: "third-map",
                    manifestReceipt: String(repeating: "b", count: 64),
                    signedManifestReceipt: String(repeating: "c", count: 64),
                    streamSHA256: String(repeating: "d", count: 64), streamBytes: 1,
                    artifactFilename: "third-map.bmap", appNamespace: "other-app",
                    createdAt: Date(), connectionEpoch: 1, observation: "in_progress",
                    cleanup: "pending", usesDurableProtocol: true, lastReceipt: nil))
            }

            // The test device has no link, so entering transfer mode fails as a
            // cancelled Wi-Fi join does: before any byte is uploaded.
            manager.transferCachedPack(at: golden.packURL, bleManager: ble)
            let deadline = Date().addingTimeInterval(3)
            while manager.isDeviceTransferBusy && Date() < deadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            assert(!manager.isDeviceTransferBusy && manager.errorMessage != nil,
                   "\(scenario): the transfer reports why it did not start")
            assertEqual(SavedMapArtifactMetadataStore.load(for: earlierURL), earlier,
                        "\(scenario): another map's transfer never changes the earlier map's record")
            let requested = SavedMapArtifactMetadataStore.load(for: golden.packURL)!
            if scenario == "refused" {
                assertEqual(manager.lastTransferMapId, "earlier-map",
                            "a transfer that never started leaves the summary alone")
                assertEqual(manager.lastTransferOutcome, "installed",
                            "a transfer that never started has no outcome")
                assertEqual(requested.lastTransferOutcome, nil,
                            "a transfer that never started leaves its map's record alone")
                continue
            }
            assertEqual(manager.lastTransferMapId, "golden-map", "\(scenario): the summary names the requested map")
            assertEqual(manager.lastTransferOutcome, "failed", "\(scenario): the requested transfer failed")
            assertEqual(defaults.string(forKey: "offlineMap.lastTransfer.artifactFilename"),
                        golden.packURL.lastPathComponent, "\(scenario): the summary names the requested file")
            assertEqual(defaults.string(forKey: "offlineMap.lastTransfer.sessionId"),
                        golden.installed.sessionID, "\(scenario): the summary names the requested version")
            assertEqual(requested.lastTransferOutcome, "failed", "\(scenario): the failure is on the requested map")
            assertEqual(requested.lastTransferSessionID, golden.installed.sessionID,
                        "\(scenario): the failure is on the requested version")
            let operation = try! store.records().first!
            assert(operation.isTerminal && !operation.blocksNewTransfer(
                       connectionEpoch: ble.transferConnectionEpoch,
                       processID: DeviceMapOperationStore.observationProcessID),
                   "\(scenario): a transfer that ended before its upload does not block the next map")
        }
    }

    @MainActor
    static func testMapTransferBeforeUploadIsNotPendingAfterRestart() {
        let suite = "transfer-preparing-restart-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("golden-map", forKey: "offlineMap.lastTransfer.mapId")
        defaults.set("golden-session", forKey: "offlineMap.lastTransfer.sessionId")
        defaults.set("preparing", forKey: "offlineMap.lastTransfer.outcome")
        let manager = OfflineMapManager(defaults: defaults)
        assertEqual(manager.lastTransferOutcome, "failed",
                    "an app that stopped before the upload has no device result to wait for")
        assert(!manager.hasPendingDeviceActivation, "no upload means no pending activation")
    }

    @MainActor
    static func testRecoveredInstalledMapKeepsOtherMapsRecord() async {
        let suite = "recovered-installed-map-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let golden = saveGoldenMap(in: directory, jobID: "golden-job")
        let earlierURL = saveEarlierInstalledMap(in: directory, like: golden, defaults: defaults)
        var earlier = SavedMapArtifactMetadataStore.load(for: earlierURL)!
        earlier.lastTransferOutcome = "failed"
        try! SavedMapArtifactMetadataStore.save(earlier, for: earlierURL)
        defaults.set("failed", forKey: "offlineMap.lastTransfer.outcome")

        let ble = MapLibraryCommandTestBLEManager()
        ble.setConnectedDeviceIDForTesting(ble.activeDeviceID)
        ble.isConnected = true
        ble.isNavigationReady = true
        // The device already confirmed this download's installation, but the
        // summary still describes the transfer of another map.
        var operation = DeviceMapOperationRecord(
            schemaVersion: 1, deviceID: ble.activeDeviceID!, operationID: UUID(),
            sessionID: golden.installed.sessionID, mapID: "golden-map",
            manifestReceipt: golden.artifact.manifestReceipt!,
            signedManifestReceipt: golden.artifact.signedManifestReceipt!,
            streamSHA256: golden.artifact.sha256, streamBytes: UInt64(golden.artifact.bytes),
            artifactFilename: golden.packURL.lastPathComponent, appNamespace: "test-app",
            createdAt: Date(), connectionEpoch: 1, observation: "installed_confirmed",
            cleanup: "complete", usesDurableProtocol: true, lastReceipt: nil)
        operation.lastReceipt = DeviceMapOperationReceipt(
            schemaVersion: 1, deviceID: operation.deviceID, operationID: operation.wireOperationID,
            sessionID: operation.sessionID, mapID: operation.mapID,
            manifestReceipt: operation.manifestReceipt,
            signedManifestReceipt: operation.signedManifestReceipt,
            streamSHA256: operation.streamSHA256, streamBytes: operation.streamBytes,
            phase: "installed", revision: 4, status: nil)
        let store = DeviceMapOperationStore(url: directory.appendingPathComponent("operations.json"))
        try! store.save(operation)
        defaults.set(operation.operationID.uuidString, forKey: "offlineMap.deviceOperationID")
        OfflineMapJobPersistence.save(jobId: "golden-job", installOnDevice: true,
                                      targetDeviceID: ble.activeDeviceID, defaults: defaults)
        OfflineMapJobPersistence.markPackDownloaded(jobId: "golden-job", mapId: "golden-map", defaults: defaults)

        let manager = OfflineMapManager(defaults: defaults, cacheDirectory: directory,
                                        mapStreamTrustStore: golden.trustStore)
        manager.useMapOperationStoreForTesting(store)
        do {
            try await manager.recoverPendingMapJobForTesting(bleManager: ble)
        } catch { assert(false, "a confirmed installation finishes its download: \(error)") }
        assert(OfflineMapJobPersistence.activeJobId(defaults: defaults) == nil,
               "the confirmed download is finished")
        assertEqual(SavedMapArtifactMetadataStore.load(for: earlierURL), earlier,
                    "one map's installation never marks another map as installed")
        assertEqual(manager.lastTransferOutcome, "failed",
                    "the summary keeps the outcome of the map it names")
    }

    @MainActor
    static func testOfflineMapManagerKeepsLegacyBindingAcrossSameBootReconnect() {
        let boot = "0123456789abcdef0123456789abcdef"
        let otherBoot = "fedcba9876543210fedcba9876543210"

        // The binding rule: the original connection always binds; after a
        // reconnect only the same well-formed boot ID on both sides does.
        assert(LegacyObservationBinding.binds(observedEpoch: 7, observedBootID: nil,
                                              currentEpoch: 7, currentBootID: nil),
               "the observing connection binds without a boot ID")
        assert(LegacyObservationBinding.binds(observedEpoch: 7, observedBootID: boot,
                                              currentEpoch: 8, currentBootID: boot),
               "a reconnect to the same boot binds")
        assert(!LegacyObservationBinding.binds(observedEpoch: 7, observedBootID: boot,
                                               currentEpoch: 8, currentBootID: otherBoot),
               "a reboot ends the binding")
        assert(!LegacyObservationBinding.binds(observedEpoch: 7, observedBootID: nil,
                                               currentEpoch: 8, currentBootID: boot) &&
               !LegacyObservationBinding.binds(observedEpoch: 7, observedBootID: boot,
                                               currentEpoch: 8, currentBootID: nil),
               "a missing boot ID on either side keeps the connection-only rule")
        assert(!LegacyObservationBinding.binds(observedEpoch: 7, observedBootID: "BOOT",
                                               currentEpoch: 8, currentBootID: "BOOT"),
               "a malformed boot ID never binds across connections")
        assert(!LegacyObservationBinding.binds(observedEpoch: nil, observedBootID: boot,
                                               currentEpoch: 8, currentBootID: boot),
               "an observation without a connection never binds")

        func statusData(_ state: String, bootID: String?) -> Data {
            let health = bootID.map {
                ",\"selectionHealth\":{\"schemaVersion\":1,\"bootID\":\"\($0)\",\"revision\":1," +
                "\"state\":\"ready\",\"root\":\"/VECTMAP/.maps/map-1-manifest\",\"operationID\":\"\"," +
                "\"mapID\":\"map-1\",\"sessionID\":\"map-1-manifest\",\"affectedOperationID\":\"\"}"
            } ?? ""
            return Data(("""
            {"activeMapId":"map-1","activeSessionId":"map-1-manifest","activation":{"status":"\(state)","sequence":5,"sessionId":"map-1-manifest","mapId":"map-1"}
            """ + health + "}").utf8)
        }

        func status(_ state: String, bootID: String?) -> MapTransferDeviceStatus {
            try! JSONDecoder().decode(MapTransferDeviceStatus.self,
                from: statusData(state, bootID: bootID))
        }

        let bleManager = BLEManager()
        bleManager.applyAuthenticatedMapTransferStatus(status("installed", bootID: "NOT-A-BOOT-ID"))
        assert(bleManager.mapTransferBootID == nil, "a malformed boot ID is not a boot identity")
        bleManager.applyAuthenticatedMapTransferStatus(status("installed", bootID: nil))
        assert(bleManager.mapTransferBootID == nil, "older firmware reports no boot ID")
        bleManager.applyAuthenticatedMapTransferStatus(status("installed", bootID: boot))
        assertEqual(bleManager.mapTransferBootID, boot, "the map status names its device boot")

        for reportedBoot in [otherBoot, nil, boot, "NOT-A-BOOT-ID", boot] {
            assert(bleManager.handleMapTransferStatusNotification(
                Data(DeviceBLEProtocol.mapTransferStatusPrefix.utf8) +
                    statusData("installed", bootID: reportedBoot)))
            assertEqual(bleManager.mapTransferBootID,
                reportedBoot == "NOT-A-BOOT-ID" ? nil : reportedBoot,
                "BLE status replaces or clears the boot identity after reconnect")
        }

        let chunkedStatus = statusData("installed", bootID: otherBoot)
        let midpoint = chunkedStatus.count / 2
        let chunkPrefix = Data(DeviceBLEProtocol.mapTransferStatusChunkPrefix.utf8)
        assert(bleManager.handleMapTransferStatusNotification(
            chunkPrefix + Data([1, 0, 2]) + chunkedStatus.prefix(midpoint)))
        assertEqual(bleManager.mapTransferBootID, boot,
            "an incomplete status cannot replace the last complete boot identity")
        assert(bleManager.handleMapTransferStatusNotification(
            chunkPrefix + Data([1, 1, 2]) + chunkedStatus.suffix(from: midpoint)))
        assertEqual(bleManager.mapTransferBootID, otherBoot,
            "a complete chunked BLE status reports the new device boot")

        let reconnected = bleManager.transferConnectionEpoch &+ 1
        for state in ["installed", "failed"] {
            // (boot recorded with the upload, boot the device reports now, binds)
            let cases: [(String?, String?, Bool, String)] = [
                (boot, boot, true, "a reconnect to the same boot accepts the result it finished"),
                (otherBoot, boot, false, "a reboot during the upload never binds its result"),
                (nil, boot, false, "an upload observed without a boot ID keeps today's rule"),
                (boot, nil, false, "older firmware after the reconnect keeps today's rule"),
            ]
            for (recordedBoot, reportedBoot, binds, message) in cases {
                let suite = "offline-map-same-boot-\(UUID().uuidString)"
                guard let defaults = UserDefaults(suiteName: suite) else {
                    assert(false, "test defaults should create")
                    return
                }
                defaults.set("map-1", forKey: "offlineMap.lastTransfer.mapId")
                defaults.set("unconfirmed", forKey: "offlineMap.lastTransfer.outcome")
                defaults.set("map-1-manifest", forKey: "offlineMap.lastTransfer.sessionId")
                defaults.set(4, forKey: "offlineMap.lastTransfer.previousSequence")
                assert(bleManager.handleMapTransferStatusNotification(
                    Data(DeviceBLEProtocol.mapTransferStatusPrefix.utf8) +
                        statusData(state, bootID: reportedBoot)))
                let manager = OfflineMapManager(defaults: defaults)
                manager.recordTransferObservationForTesting(connectionEpoch: reconnected,
                                                            bootID: recordedBoot)
                manager.reconcileLastTransfer(bleManager: bleManager)
                assertEqual(manager.lastTransferOutcome, binds ? state : "unknown",
                            "\(state): \(message)")
                defaults.removePersistentDomain(forName: suite)
            }
        }

        // The durable record's terminal proof follows the same rule.
        func legacyRecord(bootID: String?) -> DeviceMapOperationRecord {
            DeviceMapOperationRecord(schemaVersion: 1, deviceID: String(repeating: "a", count: 32),
                operationID: UUID(), sessionID: "session-1", mapID: "map-1",
                manifestReceipt: String(repeating: "b", count: 64),
                signedManifestReceipt: String(repeating: "c", count: 64),
                streamSHA256: String(repeating: "d", count: 64), streamBytes: 123,
                artifactFilename: "map.bmap", appNamespace: "test", createdAt: Date(),
                connectionEpoch: 7, observation: "enter_requested", cleanup: "pending",
                usesDurableProtocol: false, lastReceipt: nil,
                observationProcessID: DeviceMapOperationStore.observationProcessID,
                legacyBootID: bootID)
        }
        var sameBoot = legacyRecord(bootID: boot)
        assert(sameBoot.confirmLegacyTerminal(outcome: "installed_confirmed",
            deviceID: sameBoot.deviceID, connectionEpoch: 8,
            processID: DeviceMapOperationStore.observationProcessID, currentBootID: boot),
               "a same-boot reconnect records the legacy terminal proof")
        var rebooted = legacyRecord(bootID: boot)
        assert(!rebooted.confirmLegacyTerminal(outcome: "installed_confirmed",
            deviceID: rebooted.deviceID, connectionEpoch: 8,
            processID: DeviceMapOperationStore.observationProcessID, currentBootID: otherBoot),
               "a different boot never records the proof")
        var relaunched = legacyRecord(bootID: boot)
        assert(!relaunched.confirmLegacyTerminal(outcome: "installed_confirmed",
            deviceID: relaunched.deviceID, connectionEpoch: 8, processID: UUID(), currentBootID: boot),
               "the boot ID does not survive an app relaunch")
        assert(legacyRecord(bootID: boot).blocksNewTransfer(connectionEpoch: 7,
                   processID: DeviceMapOperationStore.observationProcessID) &&
               !legacyRecord(bootID: boot).blocksNewTransfer(connectionEpoch: 8,
                   processID: DeviceMapOperationStore.observationProcessID),
               "admission stays per connection: a reconnect never blocks a new transfer")
    }

    @MainActor
    static func testOfflineMapManagerReconcilesInterruptedActivation() {
        let suite = "offline-map-reconcile-test-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assert(false, "test defaults should create")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("map-1", forKey: "offlineMap.lastTransfer.mapId")
        defaults.set("activating", forKey: "offlineMap.lastTransfer.outcome")
        defaults.set("map-1-manifest", forKey: "offlineMap.lastTransfer.sessionId")
        defaults.set("map-1", forKey: "offlineMap.lastTransfer.previousMapId")
        defaults.set(4, forKey: "offlineMap.lastTransfer.previousSequence")

        let manager = OfflineMapManager(defaults: defaults)
        assertEqual(manager.lastTransferOutcome, "unconfirmed", "interrupted activation restores as unconfirmed")

        let bleManager = BLEManager()
        let provisional = try! JSONDecoder().decode(MapTransferDeviceStatus.self, from: Data("""
        {"activeMapId":"map-1","activeSessionId":"map-1-manifest","activation":{"status":"finalizing","sequence":5,"sessionId":"map-1-manifest","mapId":"map-1","step":2,"steps":3,"progress":90}}
        """.utf8))
        bleManager.applyAuthenticatedMapTransferStatus(provisional)
        manager.reconcileLastTransfer(bleManager: bleManager)
        assertEqual(manager.lastTransferOutcome, "unconfirmed",
                    "restored candidate pointer cannot complete finalizing activation")
        assert(manager.hasPendingDeviceActivation, "restored operation remains pending before renderer acceptance")
        let terminal = try! JSONDecoder().decode(MapTransferDeviceStatus.self, from: Data("""
        {"activeMapId":"map-1","activeSessionId":"map-1-manifest","activation":{"status":"installed","sequence":5,"sessionId":"map-1-manifest","mapId":"map-1"}}
        """.utf8))
        bleManager.applyAuthenticatedMapTransferStatus(terminal)
        manager.reconcileLastTransfer(bleManager: bleManager)

        assertEqual(manager.lastTransferOutcome, "unknown", "a terminal legacy result cannot bind after app restart")
        assert(!manager.hasPendingDeviceActivation,
               "an unbound terminal result clears pending activation status for a verifying re-send")
        assertEqual(
            manager.activationProgress,
            nil,
            "installed reconciliation clears restored in-progress presentation"
        )
    }

    @MainActor
    static func testOfflineMapManagerReconcilesAcknowledgedFirstInstall() {
        let suite = "offline-map-first-install-reconcile-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assert(false, "test defaults should create")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("map-1", forKey: "offlineMap.lastTransfer.mapId")
        defaults.set("unconfirmed", forKey: "offlineMap.lastTransfer.outcome")
        defaults.set("map-1-manifest", forKey: "offlineMap.lastTransfer.sessionId")
        defaults.set(9, forKey: "offlineMap.lastTransfer.acceptedSequence")

        let manager = OfflineMapManager(defaults: defaults)
        let bleManager = BLEManager()
        manager.recordTransferObservationForTesting(connectionEpoch: bleManager.transferConnectionEpoch)
        let terminal = try! JSONDecoder().decode(MapTransferDeviceStatus.self, from: Data("""
        {"activeMapId":"map-1","activeSessionId":"map-1-manifest","activation":{"status":"installed","sequence":9,"sessionId":"map-1-manifest","mapId":"map-1"}}
        """.utf8))
        bleManager.applyAuthenticatedMapTransferStatus(terminal)
        manager.reconcileLastTransfer(bleManager: bleManager)

        assertEqual(manager.lastTransferOutcome, "installed",
                    "the original observing connection reconciles its activation acknowledgement")
    }

    @MainActor
    static func testOfflineMapManagerAdoptsLiveAttemptOfTakenOverUpload() {
        func status(_ state: String, _ sequence: Int, session: String = "map-1-manifest",
                    error: String? = nil) -> MapTransferDeviceStatus {
            let errorField = error.map { ",\"error\":{\"code\":\"\($0)\",\"message\":\"attempts exhausted\"}" } ?? ""
            return try! JSONDecoder().decode(MapTransferDeviceStatus.self, from: Data("""
            {"activeMapId":"map-0","activeSessionId":"map-0-manifest","activation":{"status":"\(state)","sequence":\(sequence),"sessionId":"\(session)","mapId":"map-1"\(errorField)}}
            """.utf8))
        }
        let acceptedKey = "offlineMap.lastTransfer.acceptedSequence"
        for ending in ["installed", "failed"] {
            let suite = "offline-map-taken-over-\(ending)-\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suite) else {
                assert(false, "test defaults should create")
                return
            }
            defer { defaults.removePersistentDomain(forName: suite) }
            // An upload taken over during reception stores no baseline: stream
            // statuses number their own sequence.
            defaults.set("map-1", forKey: "offlineMap.lastTransfer.mapId")
            defaults.set("unconfirmed", forKey: "offlineMap.lastTransfer.outcome")
            defaults.set("map-1-manifest", forKey: "offlineMap.lastTransfer.sessionId")
            let manager = OfflineMapManager(defaults: defaults)
            let bleManager = BLEManager()
            manager.recordTransferObservationForTesting(connectionEpoch: bleManager.transferConnectionEpoch)

            // Between the upload and its activation the device still reports
            // this session's result from an earlier attempt, under a sequence
            // above the stream's.
            for (state, sequence) in [("receiving", 40), ("ready", 41), ("failed", 120), ("installed", 120)] {
                bleManager.applyAuthenticatedMapTransferStatus(status(state, sequence))
                manager.reconcileLastTransfer(bleManager: bleManager)
                assertEqual(manager.lastTransferOutcome, "unconfirmed",
                            "\(state) cannot end an upload taken over without a baseline")
                assert(defaults.object(forKey: acceptedKey) == nil,
                       "\(state) is not adopted as the upload's live attempt")
            }
            bleManager.applyAuthenticatedMapTransferStatus(status("activating", 121, session: "map-2-manifest"))
            manager.reconcileLastTransfer(bleManager: bleManager)
            assert(defaults.object(forKey: acceptedKey) == nil,
                   "another session's live attempt is not adopted")

            bleManager.applyAuthenticatedMapTransferStatus(status("activating", 121))
            manager.reconcileLastTransfer(bleManager: bleManager)
            assertEqual(defaults.integer(forKey: acceptedKey), 121,
                        "the session's first live attempt becomes the baseline")
            assertEqual(manager.lastTransferOutcome, "unconfirmed", "a live attempt keeps the upload pending")
            bleManager.applyAuthenticatedMapTransferStatus(status("recovering", 121, error: "stream_active_write"))
            manager.reconcileLastTransfer(bleManager: bleManager)
            bleManager.applyAuthenticatedMapTransferStatus(status("activating", 122))
            manager.reconcileLastTransfer(bleManager: bleManager)
            assertEqual(manager.lastTransferOutcome, "unconfirmed", "the device's retry keeps the upload pending")
            assertEqual(defaults.integer(forKey: acceptedKey), 121, "a retry continues the adopted attempt")

            bleManager.applyAuthenticatedMapTransferStatus(
                status(ending, 122, error: ending == "failed" ? "activation_retry_limit" : nil))
            manager.reconcileLastTransfer(bleManager: bleManager)
            assertEqual(manager.lastTransferOutcome, ending,
                        "the retry's \(ending) result ends the upload taken over mid-way")
            assertEqual(manager.errorMessage, ending == "failed"
                ? "Your Bicino could not install this map after several tries. Upload it again." : nil,
                        "the final retry failure reads as the device's give-up")
        }

        // An activation already live when the upload was taken over binds the
        // first attempt too.
        let suite = "offline-map-taken-over-activating-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            assert(false, "test defaults should create")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("map-1", forKey: "offlineMap.lastTransfer.mapId")
        defaults.set("unconfirmed", forKey: "offlineMap.lastTransfer.outcome")
        defaults.set("map-1-manifest", forKey: "offlineMap.lastTransfer.sessionId")
        let manager = OfflineMapManager(defaults: defaults)
        let bleManager = BLEManager()
        manager.recordTransferObservationForTesting(connectionEpoch: bleManager.transferConnectionEpoch)
        bleManager.applyAuthenticatedMapTransferStatus(status("activating", 8))
        manager.reconcileLastTransfer(bleManager: bleManager)
        bleManager.applyAuthenticatedMapTransferStatus(status("installed", 8))
        manager.reconcileLastTransfer(bleManager: bleManager)
        assertEqual(manager.lastTransferOutcome, "installed",
                    "an activation live at take-over completes its upload")

        // Another connection's transfer stays unbound: it adopts nothing.
        defaults.set("unconfirmed", forKey: "offlineMap.lastTransfer.outcome")
        defaults.removeObject(forKey: acceptedKey)
        let unbound = OfflineMapManager(defaults: defaults)
        unbound.recordTransferObservationForTesting(connectionEpoch: bleManager.transferConnectionEpoch &+ 1)
        bleManager.applyAuthenticatedMapTransferStatus(status("activating", 9))
        unbound.reconcileLastTransfer(bleManager: bleManager)
        assert(defaults.object(forKey: acceptedKey) == nil,
               "a transfer observed in another connection adopts no attempt")
    }

    /// A Bicino that restarts while it installs a map finishes the job on its
    /// own, but the result of the attempt is gone. Its map list then proves the
    /// installation; anything less keeps the result unknown.
    @MainActor
    static func testOfflineMapManagerConfirmsInstallationFromMapList() {
        let receipt = String(repeating: "a", count: 64)
        let otherReceipt = String(repeating: "b", count: 64)
        func map(_ session: String, id: String = "map-1", signed: String? = nil,
                 available: Bool? = nil) -> DeviceInstalledMap {
            DeviceInstalledMap(
                sessionID: session, mapID: id, manifestReceipt: String(repeating: "c", count: 64),
                signedManifestReceipt: signed ?? session, displayName: "Map", payloadBytes: 1,
                boundsE7: nil, available: available)
        }
        func outcome(from start: String = "unconfirmed", maps: [DeviceInstalledMap], selected: String,
                     busy: Bool = false, operationID: String? = nil,
                     then: ((OfflineMapManager, MapLibraryCommandTestBLEManager) -> Void)? = nil) -> String {
            let suite = "offline-map-list-proof-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("map-1", forKey: "offlineMap.lastTransfer.mapId")
            defaults.set(start, forKey: "offlineMap.lastTransfer.outcome")
            defaults.set(receipt, forKey: "offlineMap.lastTransfer.sessionId")
            defaults.set(operationID, forKey: "offlineMap.deviceOperationID")
            let manager = OfflineMapManager(defaults: defaults)
            let ble = MapLibraryCommandTestBLEManager()
            ble.publish(maps: maps, selected: selected, command: "", busy: busy)
            manager.reconcileLastTransfer(bleManager: ble)
            then?(manager, ble)
            return manager.lastTransferOutcome
        }

        assertEqual(outcome(maps: [map(receipt)], selected: receipt) { manager, _ in
            assert(manager.errorMessage == nil && !manager.hasPendingDeviceActivation &&
                   manager.statusMessage.hasPrefix("map installed"), "a proven installation reads as installed")
        }, "installed", "the map list proves a map the restarted Bicino completed and shows")
        assertEqual(outcome(from: "unknown", maps: [map(receipt)], selected: receipt), "installed",
                    "a result given up before the list arrived is settled by it")

        assertEqual(outcome(maps: [map(otherReceipt)], selected: otherReceipt), "unknown",
                    "another version of the same map is no proof")
        assertEqual(outcome(maps: [map(receipt), map(otherReceipt, id: "map-2")], selected: otherReceipt),
                    "unknown", "a completed map that is not on the display is no proof")
        assertEqual(outcome(maps: [map(receipt)], selected: ""), "unknown",
                    "a pointer to a map the display has not loaded is no proof")
        assertEqual(outcome(maps: [map(receipt, available: false)], selected: receipt), "unknown",
                    "a map with damaged files is no proof")
        assertEqual(outcome(maps: [map(receipt, signed: otherReceipt)], selected: receipt), "unknown",
                    "a different signature is no proof")
        assertEqual(outcome(maps: [map(receipt, id: "map-2")], selected: receipt), "unknown",
                    "a different map is no proof")
        for settled in ["failed", "cancelled"] {
            assertEqual(outcome(from: settled, maps: [map(receipt)], selected: receipt), settled,
                        "the list does not rewrite a \(settled) result")
        }
        assertEqual(outcome(maps: [map(receipt)], selected: receipt, operationID: UUID().uuidString),
                    "unconfirmed", "a missing operation record still needs its own recovery")

        // The list is still being built after the restart: no result yet.
        assertEqual(outcome(maps: [map(receipt)], selected: receipt, busy: true) { manager, ble in
            assertEqual(manager.lastTransferOutcome, "unconfirmed", "an unfinished list settles nothing")
            assert(manager.errorMessage == nil, "waiting for the list is not an error")
            ble.publish(maps: [map(receipt)], selected: receipt, command: "")
            manager.reconcileLastTransfer(bleManager: ble)
        }, "installed", "the finished list settles the result")
    }

    static func testMapErrorTextIsReadable() {
        let address = "https://192.0.2.1:8080/map-transfer/sessions/secret-session/install-stream"
        func transport(_ code: Int, _ text: String?) -> NSError {
            var info: [String: Any] = [NSURLErrorFailingURLErrorKey: URL(string: address)!]
            info[NSLocalizedDescriptionKey] = text
            return NSError(domain: NSURLErrorDomain, code: code, userInfo: info)
        }
        let cancelled = transport(NSURLErrorCancelled, "cancelled")
        let interrupted = "The connection to your Bicino was lost during the upload. " +
            "The maps already on it are unchanged. Upload this map again."
        func rider(_ error: Error, started: Bool = true, succeeded: Bool = false) -> String {
            OfflineMapErrorText.riderMessage(for: MapTransferOutcomePolicy.riderError(
                for: error, uploadStarted: started, uploadSucceeded: succeeded))
        }
        assertEqual(rider(cancelled), interrupted, "a Bicino that lost power during the upload is explained")
        assertEqual(rider(transport(NSURLErrorNetworkConnectionLost, nil)), interrupted,
                    "a lost connection during the upload is explained")
        assertEqual(rider(cancelled, started: false), "The connection was interrupted. Try again.",
                    "nothing was uploaded yet")
        assertEqual(rider(cancelled, succeeded: true), "The connection was interrupted. Try again.",
                    "a finished upload was not interrupted")
        let rejected = OfflineMapPlatformError.deviceSDCardUnavailable
        assertEqual(rider(rejected), rejected.localizedDescription, "the Bicino's own answer stays")
        assertEqual(rider(transport(NSURLErrorFileDoesNotExist, "The file is missing.")), "The file is missing.",
                    "a problem on the phone is not a lost connection")

        struct Undescribed: Error {}
        let errors: [Error] = [
            cancelled, transport(NSURLErrorTimedOut, nil), transport(NSURLErrorTimedOut, "The request timed out."),
            Undescribed(), NSError(domain: "Some.Domain", code: 7),
            NSError(domain: "Some.Domain", code: 7, userInfo: [NSLocalizedDescriptionKey: "Failed at \(address)"]),
            NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError),
            OfflineMapPlatformError.transferServerProbeFailed(
                "Bicino-Transfer", "no authenticated pinned HTTP 200 (timed_out, NSURLErrorDomain -1001)"),
        ]
        for error in errors {
            let text = OfflineMapErrorText.riderMessage(for: error)
            assert(!text.isEmpty && !text.contains("\n") && !text.contains("://") && !text.contains("secret") &&
                   !text.contains("Domain") && !text.contains("Undescribed") && !text.contains("HTTP"),
                   "a map error stays free of technical details: \(text)")
        }
        assertEqual(OfflineMapErrorText.riderMessage(for: transport(NSURLErrorTimedOut, "The request timed out.")),
                    "The request timed out.", "readable system text is kept")
    }

    @MainActor
    static func testActivationProgressBelongsToOwnUnfinishedTransfer() {
        // Every activation the device reports, whoever started it: an upload
        // has three steps, a switch to an installed map only one.
        func status(_ state: String, session: String, step: Int, steps: Int,
                    progress: Int) -> MapTransferDeviceStatus {
            try! JSONDecoder().decode(MapTransferDeviceStatus.self, from: Data("""
            {"activeMapId":"map-0","activeSessionId":"map-0-session","activation":{"status":"\(state)","sequence":9,"sessionId":"\(session)","mapId":"map-of-\(session)","step":\(step),"steps":\(steps),"progress":\(progress)}}
            """.utf8))
        }
        let switchToOtherMap = status("activating", session: "map-2-session", step: 1, steps: 1, progress: 0)
        let switchToSentMap = status("activating", session: "map-1-session", step: 1, steps: 1, progress: 0)
        let otherUpload = status("receiving", session: "map-2-session", step: 1, steps: 3, progress: 30)
        let ownUpload = status("receiving", session: "map-1-session", step: 1, steps: 3, progress: 60)
        let ownInstall = status("activating", session: "map-1-session", step: 3, steps: 3, progress: 50)

        // A manager whose last transfer sent map-1 and whose saved record
        // holds what the device last reported about it.
        func withManager(outcome: String,
                         _ body: (OfflineMapManager, BLEManager, URL, () -> OfflineMapManager) -> Void) {
            let suite = "activation-progress-owner-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent(suite, isDirectory: true)
            try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let packURL = directory.appendingPathComponent("map-1.bmap")
            try! Data("map".utf8).write(to: packURL)
            try! SavedMapArtifactMetadataStore.save(SavedMapArtifactMetadata(
                schemaVersion: 1, mapID: "map-1", displayName: "Map 1",
                localArtifactFilename: packURL.lastPathComponent,
                streamFormatVersion: 1, rendererFormatVersion: nil,
                jobID: nil, serverURLString: nil, clientInstallationID: nil,
                primaryArtifact: nil, legacyArtifact: nil,
                lastTransferProtocol: 2, lastTransferStreamFormat: 1,
                lastTransferSessionID: "map-1-session",
                lastBackgroundTaskID: nil, lastDeviceSequence: 4, lastDeviceState: "receiving",
                lastDeviceStep: 1, lastDeviceStepCount: 3, lastDeviceProgress: 42,
                expectedActiveMapID: "map-1", expectedActiveSessionID: "map-1-session",
                lastTransferOutcome: outcome), for: packURL)
            defaults.set("map-1", forKey: "offlineMap.lastTransfer.mapId")
            defaults.set("map-1-session", forKey: "offlineMap.lastTransfer.sessionId")
            defaults.set(packURL.lastPathComponent, forKey: "offlineMap.lastTransfer.artifactFilename")
            defaults.set(outcome, forKey: "offlineMap.lastTransfer.outcome")
            let bleManager = BLEManager()
            let manager = OfflineMapManager(defaults: defaults, cacheDirectory: directory)
            manager.recordTransferObservationForTesting(
                connectionEpoch: bleManager.transferConnectionEpoch, outcome: outcome)
            body(manager, bleManager, packURL) {
                OfflineMapManager(defaults: defaults, cacheDirectory: directory)
            }
        }

        // A finished transfer has no progress left to show, not even when the
        // rider switches back to the very map it sent.
        for outcome in ["installed", "failed", "cancelled", "unknown", ""] {
            withManager(outcome: outcome) { manager, bleManager, _, _ in
                for (name, report) in [("another map", switchToOtherMap), ("the sent map", switchToSentMap),
                                       ("another app's upload", otherUpload)] {
                    bleManager.applyAuthenticatedMapTransferStatus(report)
                    manager.reconcileLastTransfer(bleManager: bleManager)
                    assertEqual(manager.activationProgress, nil,
                                "a finished transfer (\(outcome)) shows no progress for \(name)")
                }
            }
        }

        // While the app itself transfers, the device's steps for that session
        // are the transfer's progress; another session's never are.
        for outcome in ["preparing", "uploading", "activating", "unconfirmed"] {
            withManager(outcome: outcome) { manager, bleManager, _, _ in
                for report in [switchToOtherMap, otherUpload] {
                    bleManager.applyAuthenticatedMapTransferStatus(report)
                    manager.reconcileLastTransfer(bleManager: bleManager)
                    assertEqual(manager.activationProgress, nil,
                                "another session's activation is not the \(outcome) transfer's progress")
                }
                bleManager.applyAuthenticatedMapTransferStatus(ownUpload)
                manager.reconcileLastTransfer(bleManager: bleManager)
                assertEqual(manager.activationProgress?.label, "Step 1/3 - 60%",
                            "a \(outcome) transfer shows its own upload")
                bleManager.applyAuthenticatedMapTransferStatus(ownInstall)
                manager.reconcileLastTransfer(bleManager: bleManager)
                assertEqual(manager.activationProgress?.label, "Step 3/3 - 50%",
                            "a \(outcome) transfer shows its own installation")
            }
        }

        // The saved record outlives the app and sets where a resumed upload
        // starts counting, so it follows the same rule.
        withManager(outcome: "unconfirmed") { manager, bleManager, packURL, relaunch in
            bleManager.applyAuthenticatedMapTransferStatus(switchToOtherMap)
            manager.reconcileLastTransfer(bleManager: bleManager)
            let record = SavedMapArtifactMetadataStore.load(for: packURL)
            assertEqual(record?.lastDeviceState, "receiving", "a switch leaves the upload's saved state alone")
            assertEqual(record?.lastDeviceProgress, 42, "a switch leaves the upload's saved progress alone")
            assertEqual(manager.statusMessage, "Waiting for device map status",
                        "a switch is not described as the upload's activation")
            assertEqual(relaunch().activationProgress?.label, "Step 1/3 - 42%",
                        "an app restart during a switch restores the upload's own progress")

            bleManager.applyAuthenticatedMapTransferStatus(ownUpload)
            manager.reconcileLastTransfer(bleManager: bleManager)
            assertEqual(relaunch().activationProgress?.label, "Step 1/3 - 60%",
                        "an app restart restores the progress of an upload the device still receives")
        }
    }

    static func testOfflineMapPolygonClosesRing() {
        let request = OfflineMapJobRequest.customPolygon(ring: [
            CLLocationCoordinate2D(latitude: 1, longitude: 2),
            CLLocationCoordinate2D(latitude: 1, longitude: 3),
            CLLocationCoordinate2D(latitude: 2, longitude: 3),
            CLLocationCoordinate2D(latitude: 2, longitude: 2)
        ])
        guard case .polygon(let rings)? = request.geometry?.coordinates else {
            assert(false, "custom polygon should encode polygon coordinates")
            return
        }
        assertEqual(rings[0].first, rings[0].last, "custom polygon closes outer ring")
    }

    static func testOfflineMapStoredZipReader() {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("offline-map-test-\(UUID().uuidString).zip")
        let manifest = Data("{\"schemaVersion\":1}".utf8)
        let block = Data("map-block".utf8)
        let zip = makeStoredZip(entries: [
            ("manifest.json", manifest),
            ("ATTRIBUTION.txt", Data("OpenStreetMap".utf8)),
            ("VECTMAP/map-1/+0032+0008/123_456.fmb", block)
        ])
        try? zip.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        guard let archive = try? OfflineMapPackArchive(url: url) else {
            assert(false, "stored zip archive should parse")
            return
        }

        assertEqual(archive.mapFileEntries.count, 1, "zip reader exposes VECTMAP file entries")
        assertEqual(archive.manifestEntry?.path, "manifest.json", "zip reader exposes manifest entry")
        assertEqual(try? archive.data(for: archive.mapFileEntries[0]), block, "zip reader reads entry data")
        assert(
            !MapArchiveUploadStrategy.requiresCompatibilityArchive(for: archive),
            "legacy ZIPs without preview entries retain background archive transfer"
        )

        let duplicateURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("offline-map-duplicate-test-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: duplicateURL) }
        let duplicatePath = "VECTMAP/map-1/+0032+0008/123_456.fmb"
        let duplicateManifest = try! JSONSerialization.data(withJSONObject: [
            "mapId": "map-1",
            "files": [[
                "path": duplicatePath,
                "bytes": block.count,
                "sha256": FirmwareUpdateManager.sha256Hex(block),
            ]],
        ])
        let duplicateZip = makeStoredZip(entries: [
            ("manifest.json", duplicateManifest),
            (duplicatePath, block),
            (duplicatePath, block),
        ])
        try? duplicateZip.write(to: duplicateURL)
        do {
            let duplicateArchive = try OfflineMapPackArchive(url: duplicateURL)
            try duplicateArchive.validate(expectedMapId: "map-1")
            assert(false, "duplicate map entries should be rejected")
        } catch OfflineMapPlatformError.invalidPack {
            // Expected.
        } catch {
            assert(false, "duplicate map entries should produce invalidPack")
        }
    }

    static func testOfflineMapPackPreviewReader() {
        let preview = Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        )!
        let previewMetadata: [String: Any] = [
            "type": "boundary-png",
            "path": "preview.png",
            "width": 1,
            "height": 1,
            "background": "transparent",
            "dataBase64": preview.base64EncodedString(),
        ]
        let manifest = try! JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "mapId": "map-1",
            "boundsE7": [1_037_500_000, 12_400_000, 1_039_300_000, 13_700_000],
            "preview": previewMetadata,
        ])
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-preview-\(UUID().uuidString).zip")
        try? makeStoredZip(entries: [
            ("manifest.json", manifest),
            ("ATTRIBUTION.txt", Data("OpenStreetMap contributors".utf8)),
            ("LICENSES/OpenStreetMap-ODbL.txt", Data("ODbL".utf8)),
            ("preview.png", preview),
            ("VECTMAP/map-1/+0032+0008/123_456.fmb", Data("map-block".utf8)),
        ]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        assertEqual(
            OfflineMapPackPreviewReader.imageData(for: url),
            preview,
            "stored map packs expose their boundary preview"
        )
        guard let previewArchive = try? OfflineMapPackArchive(url: url) else {
            assert(false, "preview ZIP should parse for transfer strategy")
            return
        }
        assert(
            MapArchiveUploadStrategy.requiresCompatibilityArchive(for: previewArchive),
            "preview ZIPs require a device-compatible upload archive"
        )
        let archiveDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try! FileManager.default.createDirectory(at: archiveDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: archiveDirectory) }
        let compatibilityURL = try! OfflineMapPackCompatibilityArchive.make(
            from: previewArchive, in: archiveDirectory
        )
        defer { OfflineMapPackCompatibilityArchive.remove(compatibilityURL) }
        let compatibilityArchive = try! OfflineMapPackArchive(url: compatibilityURL)
        let orphanURL = archiveDirectory
            .appendingPathComponent("bike-map-device-\(UUID().uuidString).zip")
        try! Data("orphan".utf8).write(to: orphanURL)
        OfflineMapPackCompatibilityArchive.removeOrphans(in: archiveDirectory)
        assert(
            FileManager.default.fileExists(atPath: compatibilityURL.path),
            "orphan cleanup protects a compatibility archive in active preparation"
        )
        assert(
            !FileManager.default.fileExists(atPath: orphanURL.path),
            "orphan cleanup removes a compatibility archive left by a prior process"
        )
        assert(
            !compatibilityArchive.entries.contains(where: { $0.path == "preview.png" }),
            "device compatibility archive omits the local-only preview"
        )
        assert(
            compatibilityArchive.entries.contains(where: {
                $0.path == "ATTRIBUTION.txt"
            }) && compatibilityArchive.entries.contains(where: {
                $0.path == "LICENSES/OpenStreetMap-ODbL.txt"
            }),
            "device compatibility archive preserves attribution and license files"
        )
        assert(
            !MapArchiveUploadStrategy.requiresCompatibilityArchive(
                for: compatibilityArchive
            ),
            "sanitized ZIP remains on the resumable background upload path"
        )
        assertEqual(
            try? compatibilityArchive.data(for: compatibilityArchive.manifestEntry!),
            manifest,
            "device compatibility archive preserves the manifest"
        )
        assertEqual(
            try? compatibilityArchive.data(for: compatibilityArchive.mapFileEntries[0]),
            Data("map-block".utf8),
            "device compatibility archive preserves map payloads"
        )
        let compatibilityData = try! Data(contentsOf: compatibilityURL)
        let endRecordOffset = compatibilityData.count - 22
        assertEqual(
            readUInt32LE(compatibilityData, offset: endRecordOffset),
            0x0605_4B50,
            "device compatibility archive writes a ZIP end record"
        )
        assertEqual(
            readUInt16LE(compatibilityData, offset: endRecordOffset + 10),
            UInt16(compatibilityArchive.entries.count),
            "device compatibility archive indexes every retained entry"
        )
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-t", compatibilityURL.path]
        unzip.standardOutput = Pipe()
        unzip.standardError = Pipe()
        try! unzip.run()
        unzip.waitUntilExit()
        assertEqual(
            unzip.terminationStatus,
            0,
            "device compatibility archive is structurally valid ZIP"
        )
        assertEqual(
            OfflineMapPackPreviewReader.imageData(fromManifestData: manifest),
            preview,
            "stream manifests expose their inline signed boundary preview"
        )
        let stream = makePreviewReadableBikeMapStream(manifest: manifest)
        let streamURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-preview-\(UUID().uuidString).bmap")
        try? stream.write(to: streamURL)
        defer { try? FileManager.default.removeItem(at: streamURL) }
        assertEqual(
            OfflineMapPackPreviewReader.imageData(for: streamURL),
            preview,
            "cached signed streams expose their inline boundary preview"
        )
        assertEqual(
            OfflineMapPackPreviewReader.content(for: streamURL)?.bounds,
            OfflineMapPreviewBounds(coordinates: [103.75, 1.24, 103.93, 1.37]),
            "cached signed streams retain bounds for the local thumbnail fallback"
        )

        var corruptPreview = previewMetadata
        corruptPreview["width"] = "wide"
        let corruptManifest = try! JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "mapId": "map-1",
            "preview": corruptPreview,
        ])
        let corruptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-corrupt-preview-\(UUID().uuidString).zip")
        try? makeStoredZip(entries: [
            ("manifest.json", corruptManifest),
            ("preview.png", Data("not-a-png".utf8)),
            ("VECTMAP/map-1/+0032+0008/123_456.fmb", Data("map-block".utf8)),
        ]).write(to: corruptURL)
        defer { try? FileManager.default.removeItem(at: corruptURL) }

        guard let archive = try? OfflineMapPackArchive(url: corruptURL),
              let decodedManifest = try? archive.manifest() else {
            assert(false, "a corrupt optional preview must not invalidate the map archive")
            return
        }
        assertEqual(decodedManifest.preview, nil, "malformed preview metadata is ignored")
        assertEqual(archive.mapFileEntries.count, 1, "map transfer entries remain available")
        assertEqual(
            OfflineMapPackPreviewReader.imageData(for: corruptURL),
            nil,
            "corrupt previews fall back without throwing"
        )
    }

    @MainActor
    static func testOfflineMapPreviewLoadRegistry() {
        let registry = OfflineMapPreviewLoadRegistry()
        let key = "/maps/shanghai.zip"
        let stale = registry.begin(for: key)
        registry.invalidate(key)
        let current = registry.begin(for: key)

        assert(
            !registry.finishIfCurrent(stale, for: key),
            "a stale preview completion cannot retire its replacement load"
        )
        assert(
            registry.finishIfCurrent(current, for: key),
            "the replacement preview load remains current and publishable"
        )
        let invalidated = registry.begin(for: key)
        registry.removeAll()
        assert(
            !registry.finishIfCurrent(invalidated, for: key),
            "cache reset invalidates every outstanding preview load"
        )
    }

    static func testOfflineMapCompatibilityArchiveCancellation() async {
        let sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-map-compat-cancel-\(UUID().uuidString).zip")
        let mapPath = "VECTMAP/map-1/+0032+0008/123_456.fmb"
        try? makeStoredZip(entries: [
            ("manifest.json", Data("{\"mapId\":\"map-1\"}".utf8)),
            ("preview.png", Data("preview".utf8)),
            (mapPath, Data(repeating: 0x5a, count: 2 * 1_048_576)),
        ]).write(to: sourceURL)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        guard let archive = try? OfflineMapPackArchive(url: sourceURL) else {
            assert(false, "compatibility cancellation archive should parse")
            return
        }
        let archiveDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try! FileManager.default.createDirectory(at: archiveDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: archiveDirectory) }
        func temporaryCompatibilityPaths() -> Set<String> {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: archiveDirectory,
                includingPropertiesForKeys: nil
            )) ?? []
            return Set(files.filter {
                $0.lastPathComponent.hasPrefix("bike-map-device-") &&
                    $0.pathExtension.lowercased() == "zip"
            }.map { $0.standardizedFileURL.path })
        }

        let pathsBefore = temporaryCompatibilityPaths()
        let gate = AsyncTestGate()
        let preparation = Task.detached {
            await gate.wait()
            return try OfflineMapPackCompatibilityArchive.make(from: archive, in: archiveDirectory)
        }
        preparation.cancel()
        await gate.open()
        do {
            let unexpectedURL = try await preparation.value
            OfflineMapPackCompatibilityArchive.remove(unexpectedURL)
            assert(false, "cancelled compatibility preparation should not publish a ZIP")
        } catch is CancellationError {
            // Expected.
        } catch {
            assert(false, "cancelled compatibility preparation should throw CancellationError")
        }
        assertEqual(
            temporaryCompatibilityPaths(),
            pathsBefore,
            "cancelled compatibility preparation removes its registered partial ZIP"
        )
    }

    static func testOfflineMapArchiveValidationCancellation() async {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("offline-map-cancel-test-\(UUID().uuidString).zip")
        let path = "VECTMAP/map-1/+0032+0008/123_456.fmb"
        let block = Data(repeating: 0x5a, count: 2 * 1_048_576)
        let manifest = try! JSONSerialization.data(withJSONObject: [
            "mapId": "map-1",
            "files": [[
                "path": path,
                "bytes": block.count,
                "sha256": FirmwareUpdateManager.sha256Hex(block),
            ]],
        ])
        try? makeStoredZip(entries: [
            ("manifest.json", manifest),
            (path, block),
        ]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        guard let archive = try? OfflineMapPackArchive(url: url) else {
            assert(false, "cancellation test archive should parse")
            return
        }
        let validation = Task.detached {
            while !Task.isCancelled {
                await Task.yield()
            }
            try archive.validate(expectedMapId: "map-1")
        }
        validation.cancel()
        do {
            try await validation.value
            assert(false, "cancelled archive validation should not publish a result")
        } catch is CancellationError {
            // Expected.
        } catch {
            assert(false, "cancelled archive validation should throw CancellationError")
        }
    }

    @MainActor
    static func testCachedMapInstalledIdentityUsesManifestSession() {
        // Keep the map ID as the filename while isolating concurrent test runs.
        let suite = "cached-map-identity-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let url = directory.appendingPathComponent("map-1.zip")
        let newManifest = Data("{\"schemaVersion\":1,\"mapId\":\"map-1\",\"revision\":2}".utf8)
        let oldManifest = Data("{\"schemaVersion\":1,\"mapId\":\"map-1\",\"revision\":1}".utf8)
        let zip = makeStoredZip(entries: [
            ("manifest.json", newManifest),
            ("VECTMAP/map-1/+0032+0008/123_456.fmb", Data("map-block".utf8))
        ])
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try zip.write(to: url)
        } catch {
            fatalError("Could not create cached map identity fixture: \(error)")
        }

        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = OfflineMapManager(defaults: defaults)
        let oldSession = MapTransferSessionIdentity.make(
            mapId: "map-1",
            manifestData: oldManifest
        )
        let newSession = MapTransferSessionIdentity.make(
            mapId: "map-1",
            manifestData: newManifest
        )

        assert(
            !manager.isCachedPackInstalled(
                url,
                activeMapId: "map-1",
                activeSessionId: oldSession
            ),
            "a regenerated same-ID cached pack is not marked installed for the old session"
        )
        assert(
            manager.isCachedPackInstalled(
                url,
                activeMapId: "map-1",
                activeSessionId: newSession
            ),
            "the exact cached manifest session is marked installed"
        )
        assert(
            !manager.isCachedPackInstalled(
                url,
                activeMapId: "map-1",
                activeSessionId: ""
            ),
            "legacy firmware cannot hide upload for a regenerated same-area pack"
        )

        let streamURL = url.deletingPathExtension().appendingPathExtension("bmap")
        try? Data([0x01]).write(to: streamURL)
        defer {
            try? FileManager.default.removeItem(at: streamURL)
            try? SavedMapArtifactMetadataStore.delete(for: streamURL)
        }
        let signedReceipt = String(repeating: "a", count: 64)
        let legacyFallbackSession = "map-1-legacy-session"
        let streamArtifact = OfflineMapArtifact(
            format: OfflineMapArtifact.bikeMapStreamFormat,
            mediaType: "application/vnd.openbikecomputer.map-stream",
            filename: "map-1.bmap",
            objectKey: "maps/map-1/bike-map-stream-v1/key/\(signedReceipt).bmap",
            bytes: 1,
            sha256: String(repeating: "b", count: 64),
            manifestReceipt: String(repeating: "c", count: 64),
            signedManifestReceipt: signedReceipt,
            signatureKeyId: "key",
            signatureKeySha256: String(repeating: "d", count: 64),
            producerBuildSha256: String(repeating: "1", count: 64),
            requiredIosBuild: nil,
            requiredFirmwareVersion: nil,
            requiredFirmwareBuild: nil,
            requiredFirmwareGitSha: nil
        )
        try? SavedMapArtifactMetadataStore.save(
            SavedMapArtifactMetadata(
                schemaVersion: 1,
                mapID: "map-1",
                displayName: "Map 1",
                localArtifactFilename: streamURL.lastPathComponent,
                streamFormatVersion: 1,
                rendererFormatVersion: nil,
                jobID: "job-1",
                serverURLString: "https://maps.example",
                clientInstallationID: "installation",
                primaryArtifact: streamArtifact,
                legacyArtifact: nil,
                lastTransferProtocol: 1,
                lastTransferStreamFormat: nil,
                lastTransferSessionID: legacyFallbackSession,
                lastBackgroundTaskID: nil,
                lastDeviceSequence: nil,
                lastDeviceState: "installed",
                lastDeviceStep: 3,
                lastDeviceStepCount: 3,
                lastDeviceProgress: 100,
                expectedActiveMapID: "map-1",
                expectedActiveSessionID: legacyFallbackSession,
                lastTransferOutcome: "installed"
            ),
            for: streamURL
        )
        assert(
            manager.isCachedPackInstalled(
                streamURL,
                activeMapId: "map-1",
                activeSessionId: legacyFallbackSession
            ),
            "a canonical stream map installed through v1 recognizes its legacy session"
        )
        assert(
            manager.isCachedPackInstalled(
                streamURL,
                activeMapId: "map-1",
                activeSessionId: signedReceipt
            ),
            "the same canonical stream map still recognizes a later v2 install"
        )
    }

    @MainActor
    static func testSavedMapInventoryMergesOnlyExactDeviceContent() {
        let cacheDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("saved-map-inventory-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }

        let manifestData = Data("""
        {"schemaVersion":1,"mapId":"map-1","displayName":"Phone Map"}
        """.utf8)
        let packURL = cacheDirectory.appendingPathComponent("map-1.zip")
        try? makeStoredZip(entries: [
            ("manifest.json", manifestData),
            ("VECTMAP/map-1/+0032+0008/123_456.fmb", Data("map-block".utf8)),
        ]).write(to: packURL)
        let suite = "saved-map-inventory-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = OfflineMapManager(
            defaults: defaults,
            cacheDirectory: cacheDirectory
        )
        let exactSession = MapTransferSessionIdentity.make(
            mapId: "map-1",
            manifestData: manifestData
        )
        let exactDevice = DeviceActiveMapDescriptor(
            mapID: "map-1",
            sessionID: exactSession,
            displayName: "Device Name",
            boundsE7: [1_209_000_000, 307_000_000, 1_219_500_000, 315_500_000]
        )!

        var items = manager.savedMapListItems(activeDeviceMap: exactDevice)
        assertEqual(items.count, 1, "the exact device and iPhone map collapse into one row")
        assert(items[0].isOnIPhone && items[0].isActiveOnDevice,
               "the merged row exposes both presence states")
        assertEqual(items[0].displayName, "Phone Map",
                    "a local saved name wins when exact content is merged")

        let regeneratedDevice = DeviceActiveMapDescriptor(
            mapID: "map-1",
            sessionID: "different-session",
            displayName: "Cloned SD Map",
            boundsE7: [1_209_000_000, 307_000_000, 1_219_500_000, 315_500_000]
        )!
        items = manager.savedMapListItems(activeDeviceMap: regeneratedDevice)
        assertEqual(items.count, 2,
                    "same map ID with different content stays as separate device and phone rows")
        assert(!items[0].isOnIPhone && items[0].isActiveOnDevice,
               "device-only content sorts first and is not claimed by the iPhone")
        assert(items[1].isOnIPhone && !items[1].isActiveOnDevice,
               "the local regenerated map remains uploadable")

        items = manager.savedMapListItems(activeDeviceMap: nil)
        assertEqual(items.count, 1, "disconnect removes live device-only inventory")
        assert(items[0].isOnIPhone && !items[0].isActiveOnDevice,
               "disconnect preserves the iPhone cache without stale device presence")

        let pendingSuite = "saved-map-pending-\(UUID().uuidString)"
        let pendingDefaults = UserDefaults(suiteName: pendingSuite)!
        defer { pendingDefaults.removePersistentDomain(forName: pendingSuite) }
        pendingDefaults.set("map-1", forKey: "offlineMap.lastTransfer.mapId")
        pendingDefaults.set(exactSession, forKey: "offlineMap.lastTransfer.sessionId")
        pendingDefaults.set("unconfirmed", forKey: "offlineMap.lastTransfer.outcome")
        let pendingManager = OfflineMapManager(defaults: pendingDefaults, cacheDirectory: cacheDirectory)
        let pendingItems = pendingManager.savedMapListItems(activeDeviceMap: exactDevice)
        assert(!pendingItems.contains { $0.isActiveOnDevice },
               "a live unconfirmed transfer cannot get a Saved Maps installed badge from its pointer")
        assert(!pendingManager.isCachedPackInstalled(packURL, activeMapId: "map-1", activeSessionId: exactSession),
               "cached identity cannot complete an unconfirmed live transfer")

        manager.deleteCachedPack(at: packURL)
        items = manager.savedMapListItems(activeDeviceMap: exactDevice)
        assertEqual(items.count, 1,
                    "deleting the iPhone copy keeps the active device map visible")
        assert(!items[0].isOnIPhone && items[0].isActiveOnDevice,
               "local deletion converts a merged row into device-only inventory")
        assert(manager.savedMapListItems(activeDeviceMap: nil).isEmpty,
               "no local or connected-device map produces an empty inventory")

        let streamCacheDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(
                "saved-stream-inventory-\(UUID().uuidString)",
                isDirectory: true
            )
        try? FileManager.default.createDirectory(
            at: streamCacheDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: streamCacheDirectory) }
        let streamURL = streamCacheDirectory.appendingPathComponent("stream-map.bmap")
        try? Data([1, 2, 3, 4]).write(to: streamURL)
        let signedReceipt = String(repeating: "d", count: 64)
        let streamArtifact = OfflineMapArtifact(
            format: OfflineMapArtifact.bikeMapStreamFormat,
            mediaType: "application/vnd.openbikecomputer.map-stream",
            filename: streamURL.lastPathComponent,
            objectKey: "maps/stream-map.bmap",
            bytes: 4,
            sha256: String(repeating: "a", count: 64),
            manifestReceipt: String(repeating: "b", count: 64),
            signedManifestReceipt: signedReceipt
        )
        let streamMetadata = SavedMapArtifactMetadata(
            schemaVersion: SavedMapArtifactMetadata.currentSchemaVersion,
            mapID: "stream-map",
            displayName: "Stream Map",
            localArtifactFilename: streamURL.lastPathComponent,
            streamFormatVersion: 1,
            rendererFormatVersion: 2,
            jobID: nil,
            serverURLString: nil,
            clientInstallationID: nil,
            primaryArtifact: streamArtifact,
            legacyArtifact: nil,
            lastTransferProtocol: nil,
            lastTransferStreamFormat: nil,
            lastTransferSessionID: nil,
            lastBackgroundTaskID: nil,
            lastDeviceSequence: nil,
            lastDeviceState: nil,
            lastDeviceStep: nil,
            lastDeviceStepCount: nil,
            lastDeviceProgress: nil,
            expectedActiveMapID: nil,
            expectedActiveSessionID: nil,
            lastTransferOutcome: nil
        )
        try? SavedMapArtifactMetadataStore.save(streamMetadata, for: streamURL)
        let streamManager = OfflineMapManager(
            defaults: defaults,
            cacheDirectory: streamCacheDirectory
        )
        let legacySession = "stream-map-legacy-session"
        let legacyDevice = DeviceActiveMapDescriptor(
            mapID: "stream-map",
            sessionID: legacySession
        )!
        assertEqual(
            streamManager.savedMapListItems(activeDeviceMap: legacyDevice).count,
            2,
            "a stream pack does not claim an unknown legacy fallback session"
        )
        streamManager.updateSavedMapTransferMetadata(
            mapID: "stream-map",
            protocolVersion: 1,
            streamFormatVersion: nil,
            sessionID: legacySession,
            outcome: "installed"
        )
        let refreshedItems = streamManager.savedMapListItems(
            activeDeviceMap: legacyDevice
        )
        assertEqual(refreshedItems.count, 1,
                    "recorded legacy transfer identity refreshes the live inventory")
        assert(refreshedItems[0].isOnIPhone && refreshedItems[0].isActiveOnDevice,
               "protocol-v1 fallback installation merges without an app relaunch")

        let installedStream = DeviceInstalledMap(
            sessionID: "retained-stream", mapID: "stream-map",
            manifestReceipt: streamArtifact.manifestReceipt!,
            signedManifestReceipt: signedReceipt, displayName: "Stream Map",
            payloadBytes: 1024, boundsE7: nil
        )
        let sdOnlyMap = DeviceInstalledMap(
            sessionID: "retained-city", mapID: "sd-city",
            manifestReceipt: String(repeating: "e", count: 64),
            signedManifestReceipt: String(repeating: "f", count: 64),
            displayName: "SD-only City", payloadBytes: 8192,
            boundsE7: [-1_000_000, -1_000_000, 1_000_000, 1_000_000]
        )
        var library = DeviceMapLibrary(schemaVersion: 1, known: true,
            automatic: true, busy: false, revision: 1, error: "",
            selectedSessionID: "", maps: [installedStream, sdOnlyMap])
        let sidecarURL = SavedMapArtifactMetadataStore.metadataURL(for: streamURL)
        let sidecar = try! Data(contentsOf: sidecarURL)
        try! FileManager.default.removeItem(at: sidecarURL)
        var retainedItems = streamManager.savedMapListItems(
            activeDeviceMap: nil, deviceMapLibrary: library)
        try! sidecar.write(to: sidecarURL, options: .atomic)
        assertEqual(retainedItems.count, 2,
                    "Saved Maps merges the exact installed version and includes SD-only maps")
        assert(retainedItems.contains { $0.isOnIPhone && $0.installedDeviceMap == installedStream },
               "a retained map matches the cached receipt without rereading its sidecar")
        assert(retainedItems.contains {
            !$0.isOnIPhone && !$0.isActiveOnDevice && $0.installedDeviceMap == sdOnlyMap &&
                $0.previewDeviceMap?.bounds != nil
        }, "inactive SD-only maps remain previewable and selectable in Saved Maps")
        var damaged = installedStream
        damaged.available = false
        library.maps = [damaged, sdOnlyMap]
        retainedItems = streamManager.savedMapListItems(activeDeviceMap: nil, deviceMapLibrary: library)
        assertEqual(retainedItems.count, 2, "damaged maps stay visible for explicit SD removal")
        assert(retainedItems.contains { $0.installedDeviceMap?.isAvailable == false },
               "damaged copies do not become a healthy saved-on-Bicino status")
        let differentVersion = DeviceInstalledMap(
            sessionID: "another-stream-version", mapID: "stream-map",
            manifestReceipt: String(repeating: "c", count: 64),
            signedManifestReceipt: signedReceipt, displayName: "Stream Map",
            payloadBytes: 2048, boundsE7: nil
        )
        library.maps = [differentVersion, sdOnlyMap]
        retainedItems = streamManager.savedMapListItems(activeDeviceMap: nil, deviceMapLibrary: library)
        assertEqual(retainedItems.count, 3, "different signed versions of the same city stay distinct")
        assertEqual(streamManager.savedMapListItems(activeDeviceMap: nil).count, 1,
                    "disconnect removes SD-only entries and preserves the local map")
        library.coverage = DeviceMapCoverage(known: true, currentCovered: false,
            blockX: 0, blockY: 0, boundsMask: 2, selectedSessionID: "", suggestedSessionID: sdOnlyMap.sessionID)
        assertEqual(DeviceMapAssistance.evaluate(library: library, latitude: 0, longitude: 0),
                    .switchMap(sdOnlyMap), "a verified covering SD map offers switching instead of downloading")
        assertEqual(DeviceMapAssistance.evaluate(library: library, latitude: 1, longitude: 1),
                    .none, "coverage from an earlier GPS block cannot prompt at a new location")
        assertEqual(DeviceMapAssistance.evaluate(library: library, latitude: .nan, longitude: 0),
                    .none, "invalid GPS cannot produce a map prompt")
        library.coverage = DeviceMapCoverage(known: true, currentCovered: false,
            blockX: 0, blockY: 0, boundsMask: 2, selectedSessionID: "stale-selection", suggestedSessionID: sdOnlyMap.sessionID)
        assertEqual(DeviceMapAssistance.evaluate(library: library, latitude: 0, longitude: 0),
                    .none, "a changed active map invalidates a previously checked suggestion")
        library.coverage = DeviceMapCoverage(known: true, currentCovered: true,
            blockX: 0, blockY: 0, boundsMask: 2, selectedSessionID: "", suggestedSessionID: "")
        assertEqual(DeviceMapAssistance.evaluate(library: library, latitude: 0, longitude: 0),
                    .none, "working current coverage needs neither prompt")
        library.coverage = DeviceMapCoverage(known: true, currentCovered: false,
            blockX: 0, blockY: 0, boundsMask: 2, selectedSessionID: "", suggestedSessionID: "")
        assertEqual(DeviceMapAssistance.evaluate(library: library, latitude: 0, longitude: 0),
                    .download, "a checked hole with no covering installed map keeps Download Map")
        let smallMap = DeviceInstalledMap(sessionID: "small-map", mapID: "small-map",
            manifestReceipt: String(repeating: "a", count: 64),
            signedManifestReceipt: String(repeating: "b", count: 64), displayName: "Small Map",
            payloadBytes: 2048, boundsE7: [10_000, 10_000, 100_000, 100_000])
        var smallLibrary = DeviceMapLibrary(schemaVersion: 1, known: true, automatic: false,
            busy: false, revision: 2, error: "", selectedSessionID: "", maps: [smallMap])
        smallLibrary.coverage = DeviceMapCoverage(known: true, currentCovered: false,
            blockX: 0, blockY: 0, boundsMask: 0, selectedSessionID: "", suggestedSessionID: "")
        assertEqual(DeviceMapAssistance.evaluate(library: smallLibrary, latitude: 0.002, longitude: 0.002),
                    .none, "entering a small map inside the same renderer block waits for a new probe")
        smallLibrary.coverage = DeviceMapCoverage(known: true, currentCovered: false,
            blockX: 0, blockY: 0, boundsMask: 1, selectedSessionID: "", suggestedSessionID: smallMap.sessionID)
        assertEqual(DeviceMapAssistance.evaluate(library: smallLibrary, latitude: 0.002, longitude: 0.002),
                    .switchMap(smallMap), "the refreshed bounds context offers the installed small map")
        library.coverage = nil
        assertEqual(DeviceMapAssistance.evaluate(library: library, latitude: 0, longitude: 0),
                    .none, "an inventory without a completed coverage check cannot claim no suitable map exists")
        let inventoryJSON = try! JSONEncoder().encode(library)
        let inventoryStatus = try! JSONDecoder().decode(MapTransferDeviceStatus.self,
            from: Data("{\"mapLibrary\":".utf8) + inventoryJSON + Data("}".utf8))
        assert(inventoryStatus.hasMapLibrary && inventoryStatus.mapLibrary != nil,
               "valid inventory advertises the installed-map capability")
        let malformedInventory = try! JSONDecoder().decode(MapTransferDeviceStatus.self,
            from: Data("{\"mapLibrary\":{\"schemaVersion\":999}}".utf8))
        assert(malformedInventory.hasMapLibrary && malformedInventory.mapLibrary == nil,
               "malformed modern inventory cannot masquerade as firmware without a map library")
    }

    static func testOfflineMapManifestDecoding() {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("offline-map-manifest-test-\(UUID().uuidString).zip")
        let manifest = Data("""
        {
          "schemaVersion": 1,
          "displayName": "custom-map",
          "source": {
            "region": "geofabrik-asia-malaysia-singapore-brunei",
            "url": "https://download.geofabrik.de/asia/malaysia-singapore-brunei-latest.osm.pbf"
          }
        }
        """.utf8)
        let zip = makeStoredZip(entries: [
            ("manifest.json", manifest),
            ("VECTMAP/map-1/+0032+0008/123_456.fmb", Data("map-block".utf8))
        ])
        try? zip.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        guard let archive = try? OfflineMapPackArchive(url: url),
              let decoded = try? archive.manifest() else {
            assert(false, "stored zip manifest should decode")
            return
        }

        assertEqual(decoded.displayName, "custom-map", "manifest exposes display name")
        assertEqual(decoded.source?.region, "geofabrik-asia-malaysia-singapore-brunei", "manifest exposes source region")
        assertEqual(decoded.source?.url, "https://download.geofabrik.de/asia/malaysia-singapore-brunei-latest.osm.pbf", "manifest exposes source URL")
    }

    static func testMapTransferUploadURLEncodesPlusPathComponents() {
        let baseURL = URL(string: "http://192.168.4.20:8080")!
        let url = MapTransferDeviceClient.uploadURL(
            baseURL: baseURL,
            sessionId: "session-1",
            relativePath: "VECTMAP/map-1/+0032+0008/123_456.fmb"
        )

        assertEqual(
            url.absoluteString,
            "http://192.168.4.20:8080/map-transfer/sessions/session-1/VECTMAP/map-1/%2B0032%2B0008/123_456.fmb",
            "upload URL percent-encodes plus signs so firmware does not decode them as spaces"
        )
        let archiveRequest = MapTransferDeviceClient.archiveUploadRequest(
            baseURL: baseURL,
            sessionId: "session-1",
            sessionToken: "transfer-secret"
        )
        assertEqual(
            archiveRequest.url?.absoluteString,
            "http://192.168.4.20:8080/map-transfer/sessions/session-1/pack.zip",
            "background map transfer uploads one archive to the session endpoint"
        )
        assertEqual(archiveRequest.httpMethod, "PUT", "archive transfer uses PUT")
        assertEqual(
            archiveRequest.value(forHTTPHeaderField: "X-BikeComputer-Transfer-Token"),
            "transfer-secret",
            "archive transfer carries the BLE-issued session token"
        )
        assert(
            MapArchiveUploadFallback.shouldUseForeground(
                for: OfflineMapPlatformError.serverStatus(400, "unknown path")
            ),
            "older firmware falls back to foreground per-file transfer"
        )
        assert(
            MapArchiveUploadFallback.shouldUseForeground(
                for: OfflineMapPlatformError.serverStatus(413, "archive too large")
            ),
            "oversized archives fall back to the supported per-file protocol"
        )
        assert(
            !MapArchiveUploadFallback.shouldUseForeground(
                for: OfflineMapPlatformError.serverStatus(500, "write failed")
            ),
            "device failures are not disguised as compatibility fallback"
        )
        let outOfSpace = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileWriteOutOfSpaceError
        )
        assert(
            MapArchiveUploadFallback.shouldUseForeground(
                for: outOfSpace,
                allowLocalStorageFailure: true
            ),
            "compatibility staging falls back when local storage is exhausted"
        )
        assert(
            !MapArchiveUploadFallback.shouldUseForeground(
                for: outOfSpace
            ),
            "ordinary archive failures do not broaden the compatibility fallback"
        )
        assert(
            !MapArchiveUploadFallback.shouldUseForeground(
                for: CancellationError(),
                allowLocalStorageFailure: true
            ),
            "cancellation never becomes an implicit foreground transfer"
        )
    }

    static func testMapTransferOutcomePolicy() {
        assertEqual(
            MapTransferOutcomePolicy.outcome(
                after: CancellationError(),
                activationMayBeInFlight: true
            ),
            "unconfirmed",
            "cancelling after activation starts remains reconcilable"
        )
        assertEqual(
            MapTransferOutcomePolicy.outcome(
                after: CancellationError(),
                activationMayBeInFlight: false
            ),
            "failed",
            "cancelling before activation does not claim a device-side attempt"
        )
        assertEqual(
            MapTransferOutcomePolicy.outcome(
                after: URLError(.networkConnectionLost),
                activationMayBeInFlight: true
            ),
            "unconfirmed",
            "an interrupted stream remains resumable and reconcilable"
        )
        assertEqual(
            MapTransferOutcomePolicy.outcome(
                after: OfflineMapPlatformError.serverStatus(408, "stream_paused"),
                activationMayBeInFlight: true
            ),
            "unconfirmed",
            "device checkpoint timeout remains resumable"
        )
    }

    static func testCachedPackRecoveryDecision() {
        for state in ["activating", "ready", "finalizing"] {
            assertEqual(CachedPackRecoveryDecision.evaluate(
                expectedSessionId: "session-new", activeSessionId: "session-new",
                activationStatus: state, activationSessionId: "session-new"
            ), .pending, "a provisional pointer never completes cached recovery")
            assertEqual(ExistingMapStreamAttemptDisposition.evaluate(
                expectedSessionID: "session-new", activeSessionID: "session-new",
                activationStatus: state, activationSessionID: "session-new"
            ), .awaitDevice, "a provisional pointer never completes stream recovery")
        }
        assertEqual(CachedPackRecoveryDecision.evaluate(
            expectedSessionId: "session-new", activeSessionId: "session-new",
            activationStatus: "installed", activationSessionId: "session-new",
            bindsOriginalObservation: true
        ), .installed, "matching terminal state confirms cached recovery")
        assertEqual(CachedPackRecoveryDecision.evaluate(
            expectedSessionId: "session-new", activeSessionId: "session-new",
            activationStatus: "installed", activationSessionId: "session-new"
        ), .absent, "an unbound terminal result requires a verifying re-send")
        assertEqual(ExistingMapStreamAttemptDisposition.evaluate(
            expectedSessionID: "session-new", activeSessionID: "session-new",
            activationStatus: "installed", activationSessionID: "session-new"
        ), .upload, "a verifying re-send cannot be skipped by an old terminal status")
        assertEqual(ExistingMapStreamAttemptDisposition.evaluate(
            expectedSessionID: "session-new", activeSessionID: "session-new",
            activationStatus: "installed", activationSessionID: "session-new",
            bindsOriginalObservation: true
        ), .installed, "the original observing connection may retain its installed result")
        for activationSessionId in ["session-new", ""] {
            assertEqual(
                CachedPackRecoveryDecision.evaluate(
                    expectedSessionId: "session-new",
                    activeSessionId: "session-new",
                    activationStatus: "idle",
                    activationSessionId: activationSessionId
                ),
                .absent,
                "an exact pointer without a live activation is re-sent for a fresh result"
            )
            assertEqual(ExistingMapStreamAttemptDisposition.evaluate(
                expectedSessionID: "session-new", activeSessionID: "session-new",
                activationStatus: "idle", activationSessionID: activationSessionId
            ), .upload, "an exact pointer never completes installation or blocks a verifying re-send")
        }
        assertEqual(
            CachedPackRecoveryDecision.evaluate(
                expectedSessionId: "session-new",
                activeSessionId: "session-old",
                activationStatus: "activating",
                activationSessionId: "session-new"
            ),
            .pending,
            "matching device activation blocks a redundant archive upload"
        )
        assertEqual(CachedPackRecoveryDecision.evaluate(
            expectedSessionId: "session-new", activeSessionId: "session-old",
            activationStatus: "recovering", activationSessionId: "session-new"
        ), .pending, "a device retrying this session blocks a redundant archive upload")
        assertEqual(ExistingMapStreamAttemptDisposition.evaluate(
            expectedSessionID: "session-new", activeSessionID: "session-old",
            activationStatus: "recovering", activationSessionID: "session-new"
        ), .awaitDevice, "a device retrying this session is awaited instead of sent the map again")
        assertEqual(
            CachedPackRecoveryDecision.evaluate(
                expectedSessionId: "session-new",
                activeSessionId: "session-old",
                activationStatus: "failed",
                activationSessionId: "session-new"
            ),
            .absent,
            "failed activation remains eligible for an explicit retry"
        )
    }

    @MainActor
    static func testMapTransferUploadResumeContract() async {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("map-upload-resume-\(UUID().uuidString).zip")
        let manifest = Data("{\"schemaVersion\":1,\"mapId\":\"map-1\"}".utf8)
        let firstBlock = Data("first-block".utf8)
        let secondBlock = Data("second-block".utf8)
        let zip = makeStoredZip(entries: [
            ("manifest.json", manifest),
            ("preview.png", Data("preview-only-local".utf8)),
            ("VECTMAP/map-1/+0032+0008/001_001.fmb", firstBlock),
            ("VECTMAP/map-1/+0032+0008/002_002.fmb", secondBlock)
        ])
        try? zip.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let archive = try? OfflineMapPackArchive(url: url) else {
            assert(false, "resume test archive should parse")
            return
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FirmwareRequestCaptureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            FirmwareRequestCaptureProtocol.handler = nil
        }
        var headPaths: [String] = []
        var manifestHeadAttempts = 0
        var putBodies: [String: Data] = [:]
        FirmwareRequestCaptureProtocol.handler = { request, body in
            let path = request.url!.path
            let method = request.httpMethod ?? ""
            let status: Int
            var headers: [String: String] = [:]
            if method == "HEAD" {
                headPaths.append(path)
                if path.hasSuffix("manifest.json") {
                    manifestHeadAttempts += 1
                    if manifestHeadAttempts == 1 {
                        throw URLError(.timedOut)
                    } else if manifestHeadAttempts == 2 {
                        status = 503
                    } else {
                        status = 200
                        headers["Content-Length"] = String(manifest.count)
                    }
                } else if path.hasSuffix("001_001.fmb") {
                    status = 200
                    headers["Content-Length"] = String(firstBlock.count)
                } else {
                    status = 404
                }
            } else if method == "PUT" {
                status = 200
                putBodies[path] = body
            } else {
                status = 405
            }
            return (
                HTTPURLResponse(
                    url: request.url!,
                    statusCode: status,
                    httpVersion: nil,
                    headerFields: headers
                )!,
                Data()
            )
        }

        var progress: [(String, Bool)] = []
        let client = MapTransferDeviceClient(
            baseURL: URL(string: "http://192.168.4.20:8080")!,
            session: session,
            recoveryRetryNanoseconds: 1_000_000
        )
        await runMainActorAsyncTest {
            try await client.upload(
                archive: archive,
                sessionId: "session-1"
            ) { _, _, path, didUpload in
                progress.append((path, didUpload))
            }
        }

        assertEqual(manifestHeadAttempts, 3,
                    "resume waits through timeout and busy recovery responses")
        assertEqual(headPaths.count, 5, "resume checks every declared upload entry")
        assert(
            !headPaths.contains(where: { $0.hasSuffix("preview.png") }),
            "foreground compatibility transfer never stages preview.png on older firmware"
        )
        assertEqual(progress.map { $0.1 }, [false, false, true],
                    "verified entries are skipped while a missing receipt is reuploaded")
        assertEqual(putBodies.count, 1, "resume uploads only the unverified file")
        let uploaded = putBodies.first
        assert(uploaded?.key.hasSuffix("002_002.fmb") == true,
               "resume retries the file whose HEAD check returned missing")
        assertEqual(uploaded?.value, secondBlock,
                    "resume PUT sends the exact archive entry bytes")

        var blindTimeoutAttempts = 0
        FirmwareRequestCaptureProtocol.handler = { _, _ in
            blindTimeoutAttempts += 1
            throw URLError(.timedOut)
        }
        await runMainActorAsyncTest {
            do {
                try await client.upload(
                    archive: archive,
                    sessionId: "session-1"
                ) { _, _, _, _ in }
                assert(false, "an ordinary Wi-Fi outage should not enter the long recovery wait")
            } catch let error as URLError {
                assertEqual(error.code, .timedOut,
                            "blind manifest timeout surfaces the transport error")
            }
        }
        assertEqual(blindTimeoutAttempts, 3,
                    "blind recovery retries are bounded without an explicit device signal")
    }

    @MainActor
    static func testMapTransferActivationAcknowledgementSequence() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FirmwareRequestCaptureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            FirmwareRequestCaptureProtocol.handler = nil
        }
        FirmwareRequestCaptureProtocol.handler = { request, _ in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 202, httpVersion: nil,
                headerFields: nil
            )!
            return (
                response,
                Data("{\"ok\":true,\"sessionId\":\"session-1\",\"sequence\":9}".utf8)
            )
        }
        let client = MapTransferDeviceClient(
            baseURL: URL(string: "http://192.168.4.20:8080")!,
            session: session
        )
        var acceptedSequence: UInt32?
        await runMainActorAsyncTest {
            acceptedSequence = try await client.activate(sessionId: "session-1")
        }
        assertEqual(acceptedSequence, 9,
                    "activation acknowledgement exposes the queued attempt sequence")
        let operation = DeviceMapOperationRecord(schemaVersion: 1, deviceID: String(repeating: "a", count: 32),
            operationID: UUID(), sessionID: "session-1", mapID: "map-1",
            manifestReceipt: String(repeating: "b", count: 64), signedManifestReceipt: String(repeating: "c", count: 64),
            streamSHA256: String(repeating: "d", count: 64), streamBytes: 123, artifactFilename: "map.bmap",
            appNamespace: "test", createdAt: Date(), connectionEpoch: 1, observation: "in_progress",
            cleanup: "pending", usesDurableProtocol: true, lastReceipt: nil,
            admissionEpoch: String(repeating: "e", count: 32), admissionRevision: 42)
        let responseReceipt = DeviceMapOperationReceipt(schemaVersion: 1, deviceID: operation.deviceID,
            operationID: operation.wireOperationID, sessionID: operation.sessionID, mapID: operation.mapID,
            manifestReceipt: operation.manifestReceipt, signedManifestReceipt: operation.signedManifestReceipt,
            streamSHA256: operation.streamSHA256, streamBytes: operation.streamBytes, phase: "accepted", revision: 3, status: nil)
        var controls: [String] = []
        FirmwareRequestCaptureProtocol.handler = { request, body in
            let action = request.url!.lastPathComponent
            controls.append(action)
            assertEqual(request.httpMethod, "POST", "operation controls are explicit POSTs")
            assertEqual(request.value(forHTTPHeaderField: "X-Map-Operation-ID"), operation.wireOperationID,
                        "commit/cancel retain original operation ID")
            assertEqual(request.value(forHTTPHeaderField: "X-Map-Stream-SHA256"), operation.streamSHA256,
                        "commit/cancel bind exact body digest")
            assert(body.isEmpty, "operation controls use an empty body")
            if action == "cancel" {
                assertEqual(request.value(forHTTPHeaderField: "X-Map-Content-Session"), operation.sessionID,
                            "cancel can fence a pre-manifest upload with full saved identity")
                assertEqual(request.value(forHTTPHeaderField: "X-Map-Operation-Admission-Epoch"), operation.admissionEpoch,
                            "cancel never refreshes admission after reboot")
                assertEqual(request.value(forHTTPHeaderField: "X-Map-Operation-Admission-Revision"), "42", "cancel retains original revision")
            }
            return (HTTPURLResponse(url: request.url!, statusCode: action == "cancel" ? 409 : 200,
                                    httpVersion: nil, headerFields: nil)!, try JSONEncoder().encode(responseReceipt))
        }
        var committed: DeviceMapOperationReceipt?
        var lateCancellation: DeviceMapOperationReceipt?
        await runMainActorAsyncTest {
            committed = try await client.commitOperation(operationID: operation.wireOperationID, streamSHA256: operation.streamSHA256)
            lateCancellation = try await client.cancelOperation(record: operation)
        }
        assertEqual(controls, ["commit", "cancel"], "prepare upload is separate from explicit controls")
        assertEqual(committed?.phase, "accepted", "commit returns accepted, never installed by HTTP alone")
        assertEqual(lateCancellation?.phase, "accepted", "409 cancellation retains the accepted winner")
    }

    static func testMapTransferSessionIdentityUsesManifestContent() {
        let first = MapTransferSessionIdentity.make(
            mapId: "custom-map-shanghai",
            manifestData: Data("manifest-one".utf8)
        )
        let firstRetry = MapTransferSessionIdentity.make(
            mapId: "custom-map-shanghai",
            manifestData: Data("manifest-one".utf8)
        )
        let regenerated = MapTransferSessionIdentity.make(
            mapId: "custom-map-shanghai",
            manifestData: Data("manifest-two".utf8)
        )

        assertEqual(first, firstRetry, "the same pack resumes the same staged session")
        assert(first != regenerated, "regenerated same-ID packs use distinct staged sessions")
        assert(first.count <= 80, "content-derived session id fits the firmware contract")
    }

    static func testMapActivationReconciliationMatrix() {
        let settingsURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("BikeComputer/BikeComputer/Views/SettingsView.swift")
        let settingsSource = try! String(contentsOf: settingsURL, encoding: .utf8)
        assert(settingsSource.contains("manager.cancelCurrentMapOperation(bleManager: bleManager)") &&
               settingsSource.contains("manager.canCancelCurrentMapOperation") &&
               settingsSource.contains("manager.isCurrentMapOperationAccepted"),
               "UI distinguishes requested pregrant cancellation from an accepted operation")
        let operationID = String(repeating: "a", count: 32)
        assertEqual(MapOperationQueryPacket.make(operationID: operationID), Data("MOPQ|\(operationID)".utf8),
                    "operation status query preserves its exact bounded identity")
        for invalidID in ["", String(repeating: "a", count: 31), String(repeating: "a", count: 33),
                          String(repeating: "A", count: 32), String(repeating: "a", count: 31) + "|"] {
            assert(MapOperationQueryPacket.make(operationID: invalidID) == nil,
                   "malformed operation IDs cannot enter the BLE query channel")
        }
        func evaluate(previousMapId: String? = "map-1",
                      previousSessionId: String? = "session-1",
                      previousSequence: UInt32? = 7,
                      acceptedSequence: UInt32? = nil,
                      observedCurrentAttempt: Bool = false,
                      activeMapId: String? = "map-1",
                      activeSessionId: String? = nil,
                      activationStatus: String? = "installed",
                      activationSequence: UInt32? = 7,
                      activationSessionId: String? = "session-1",
                      activationMapId: String? = "map-1",
                      activationError: String? = nil) -> MapActivationEvaluation {
            MapActivationReconciler.evaluate(
                expectedMapId: "map-1",
                sessionId: "session-1",
                previousMapId: previousMapId,
                previousSessionId: previousSessionId,
                previousSequence: previousSequence,
                acceptedSequence: acceptedSequence,
                observedCurrentAttempt: observedCurrentAttempt,
                activeMapId: activeMapId,
                activeSessionId: activeSessionId,
                activationStatus: activationStatus,
                activationSequence: activationSequence,
                activationSessionId: activationSessionId,
                activationMapId: activationMapId,
                activationError: activationError
            )
        }

        for (previousMap, previousSession) in [(nil, nil), ("old-map", "old-session"), ("map-1", "old-session"), ("map-1", "session-1")] as [(String?, String?)] {
            let activating = evaluate(
                previousMapId: previousMap,
                previousSessionId: previousSession,
                activeSessionId: "session-1",
                activationStatus: "activating",
                activationSequence: 8
            )
            assertEqual(activating.decision, .pending("activating"),
                        "first, replacement and same-ID candidates wait for renderer acknowledgement")
            assertEqual(evaluate(
                previousMapId: previousMap,
                previousSessionId: previousSession,
                observedCurrentAttempt: activating.observedCurrentAttempt,
                activeMapId: previousMap,
                activeSessionId: previousSession,
                activationStatus: "failed",
                activationSequence: 8,
                activationError: "renderer rejected candidate"
            ).decision, .failed("renderer rejected candidate"),
                        "renderer rejection remains a failure after previous pointer restoration")
        }
        assertEqual(evaluate(observedCurrentAttempt: true, activationSequence: 7).decision,
                    .pending("installed"), "an observed attempt cannot promote a duplicate baseline receipt")
        assertEqual(evaluate(activationSequence: 6).decision, .pending("installed"),
                    "out-of-order terminal status is not a new attempt")
        assertEqual(evaluate(previousSequence: UInt32.max, activationSequence: 0).decision,
                    .installed, "activation sequence wrap is a forward transition")
        assertEqual(evaluate(acceptedSequence: 9, activationSequence: 8).decision,
                    .pending("installed"), "another acknowledged attempt cannot complete this operation")
        assertEqual(evaluate(acceptedSequence: 8, activationStatus: "recovering", activationSequence: 8).decision,
                    .pending("recovering"), "the device keeps an acknowledged attempt between its retries")
        assertEqual(evaluate(acceptedSequence: 8, activationSequence: 9).decision, .installed,
                    "a device retry of the acknowledged attempt completes it under the next sequence")
        assertEqual(evaluate(previousSequence: nil, acceptedSequence: 8, activationStatus: "failed",
                             activationSequence: 10, activationError: "activation_retry_limit").decision,
                    .failed("activation_retry_limit"),
                    "the device's last retry ends the acknowledged attempt without a pre-upload sequence")
        assertEqual(evaluate(previousSequence: 9, acceptedSequence: 8, activationSequence: 9).decision,
                    .pending("installed"), "a status from before the upload never completes a later attempt")
        for status in ["receiving", "paused", "finalizing", "ready", "idle", "prepared", "failed", nil] as [String?] {
            assertEqual(MapActivationReconciler.attemptSequence(status: status, sequence: 1), nil,
                        "stream reception numbers its own sequence and shares some status words")
        }
        assertEqual(MapActivationReconciler.attemptSequence(status: "recovering", sequence: 9), 9,
                    "an activation status binds an upload taken over mid-way to its attempt")
        for status in ["receiving", "paused", "finalizing", "ready", "idle", "prepared", "failed", "installed",
                       nil] as [String?] {
            assertEqual(MapActivationReconciler.liveAttemptSequence(status: status, sequence: 1), nil,
                        "a stream or terminal status is never adopted as a live attempt")
        }
        for status in ["activating", "recovering"] {
            assertEqual(MapActivationReconciler.liveAttemptSequence(status: status, sequence: 9), 9,
                        "\(status) is a live attempt an upload without a baseline can adopt")
        }
        assertEqual(evaluate(previousSequence: nil, acceptedSequence: nil, activationStatus: "failed",
                             activationSequence: 9, activationError: "activation_retry_limit").decision,
                    .pending("failed"), "a result left from before an upload taken over mid-way cannot end it")
        let managerURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("BikeComputer/BikeComputer/Managers/OfflineMapManager.swift")
        let managerSource = try! String(contentsOf: managerURL, encoding: .utf8)
        assert(managerSource.contains("previousSequence: attemptSequence,") &&
               managerSource.contains("Int(attemptSequence),"),
               "an upload taken over mid-way keeps only an activation sequence as its baseline")
        assertEqual(evaluate(activationSequence: 8, activationSessionId: "foreign-session").decision,
                    .pending("active map is map-1; waiting for current activation"),
                    "another content session cannot complete this operation")
        assertEqual(
            evaluate().decision,
            .pending("installed"),
            "same-ID reinstall rejects a retained installed activation"
        )
        assertEqual(
            evaluate(activationSequence: 8).decision,
            .installed,
            "a newer activation sequence proves same-ID installation"
        )
        assertEqual(
            evaluate(
                previousSequence: nil,
                acceptedSequence: 8,
                activationSequence: 8
            ).decision,
            .installed,
            "the acknowledged activation sequence proves a fast same-session completion"
        )
        assertEqual(
            evaluate(
                previousSessionId: "old-session",
                previousSequence: nil,
                activeSessionId: "session-1"
            ).decision,
            .pending("installed"),
            "an exact active-session transition needs terminal attempt evidence"
        )
        assertEqual(
            evaluate(
                previousMapId: nil,
                previousSessionId: nil,
                previousSequence: nil,
                activeSessionId: "session-1"
            ).decision,
            .pending("installed"),
            "an exact first-install pointer needs terminal attempt evidence"
        )
        assertEqual(
            evaluate(
                activeSessionId: "session-1",
                activationStatus: "idle",
                activationSessionId: nil,
                activationMapId: nil
            ).decision,
            .pending("active map is map-1; waiting for current activation"),
            "an exact pointer after restart without terminal state remains unconfirmed"
        )
        assertEqual(
            evaluate(
                activeSessionId: "session-1",
                activationStatus: "activating"
            ).decision,
            .pending("activating"),
            "an old exact-session root does not complete an in-progress same-session repair"
        )
        assertEqual(
            evaluate(
                activeSessionId: "session-1",
                activationStatus: "failed"
            ).decision,
            .pending("failed"),
            "an unobserved matching failure is not hidden by an old exact-session root"
        )
        assertEqual(
            evaluate(activeSessionId: "session-1").decision,
            .pending("installed"),
            "a cached terminal state cannot complete a same-session retry"
        )
        assertEqual(
            evaluate(
                previousMapId: "old-map",
                activeMapId: "map-1",
                activationStatus: "idle",
                activationSessionId: nil,
                activationMapId: nil
            ).decision,
            .pending("active map is map-1; waiting for current activation"),
            "a changed legacy map pointer without terminal state remains unconfirmed"
        )
        assertEqual(
            evaluate(
                activationStatus: "failed",
                activationSequence: 8,
                activationError: "file_sha256"
            ).decision,
            .failed("file_sha256"),
            "matching failed activation surfaces the device error"
        )
        assertEqual(
            evaluate(
                activationSequence: 8,
                activationMapId: "wrong-map"
            ).decision,
            .failed("device activated wrong-map instead of map-1"),
            "matching session rejects a different activated map"
        )
        let inProgress = evaluate(
            activeMapId: nil,
            activationStatus: "activating",
            activationSequence: nil
        )
        assert(inProgress.observedCurrentAttempt, "observing activating proves a response-lost request reached legacy firmware")
        assertEqual(
            evaluate(
                observedCurrentAttempt: inProgress.observedCurrentAttempt,
                activationSequence: nil
            ).decision,
            .installed,
            "legacy firmware installs after an observed activating transition"
        )
        assertEqual(
            evaluate(
                previousMapId: nil,
                activeMapId: "map-1",
                activationStatus: "idle",
                activationSessionId: nil,
                activationMapId: nil
            ).decision,
            .pending("active map is map-1; waiting for current activation"),
            "an unknown baseline is not proof that a same-ID activation ran"
        )
        assert(
            MapActivationTransport.isAmbiguousResponseError(URLError(.timedOut)),
            "activation request timeout enters reconciliation"
        )
        assert(
            MapActivationTransport.isAmbiguousResponseError(URLError(.networkConnectionLost)),
            "lost activation response enters reconciliation"
        )
        assert(
            MapActivationTransport.isAmbiguousResponseError(URLError(.cannotConnectToHost)),
            "automatic activation may close device HTTP before the redundant POST connects"
        )
        assert(
            MapActivationTransport.isAmbiguousResponseError(URLError(.notConnectedToInternet)),
            "accessory AP shutdown proceeds to BLE activation reconciliation"
        )
    }

    @MainActor
    static func testMapActivationConfirmationOrchestration() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FirmwareRequestCaptureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            FirmwareRequestCaptureProtocol.handler = nil
        }
        let defaults = UserDefaults(suiteName: "map-confirmation-\(UUID().uuidString)")!
        let manager = OfflineMapManager(defaults: defaults)
        let bleManager = BLEManager()
        bleManager.isConnected = true
        bleManager.setConnectedDeviceIDForTesting("map-test-device")
        bleManager.deviceTransferSessionToken = "map-test-token"
        let client = MapTransferDeviceClient(
            baseURL: URL(string: "http://192.168.4.20:8080")!,
            session: session
        )

        let clock = TestClock()
        var pollWaits: [UInt64] = []
        let advancePollClock: (UInt64) async throws -> Void = { nanoseconds in
            pollWaits.append(nanoseconds)
            clock.advance(by: TimeInterval(nanoseconds) / 1_000_000_000)
        }
        var statusRequests = 0
        FirmwareRequestCaptureProtocol.handler = { _, _ in
            statusRequests += 1
            throw URLError(.timedOut)
        }
        let terminalStatus = try! JSONDecoder().decode(MapTransferDeviceStatus.self, from: Data("""
        {"activeMapId":"map-1","activeSessionId":"session-1","activation":{"status":"installed","sequence":8,"sessionId":"session-1","mapId":"map-1","ownerRecoveryCode":"stream_active_write","terminalCode":"installed"}}
        """.utf8))
        bleManager.applyAuthenticatedMapTransferStatus(terminalStatus)
        assertEqual(bleManager.mapTransferActivationOwnerRecoveryCode, "stream_active_write",
            "authenticated status retains the first owner failure alongside terminal success")
        assertEqual(bleManager.mapTransferActivationTerminalCode, "installed",
            "authenticated status decodes the bounded terminal code")
        var confirmation: MapActivationConfirmationResult?
        await runMainActorAsyncTest {
            confirmation = try await manager.confirmActivatedMap(
                expectedMapId: "map-1",
                sessionId: "session-1",
                previousMapId: "map-1",
                previousSessionId: "old-session",
                previousSequence: 7,
                acceptedSequence: nil,
                client: client,
                bleManager: bleManager,
                timeout: 0.2,
                pollIntervalNanoseconds: 1_000_000,
                now: clock.now,
                sleep: advancePollClock
            )
        }
        assertEqual(confirmation, .installed, "BLE fallback confirms installation")
        assertEqual(statusRequests, 1, "HTTP status failure falls back to BLE")
        assertEqual(pollWaits.count, 0, "BLE installation confirms without waiting")

        statusRequests = 0
        FirmwareRequestCaptureProtocol.handler = { request, _ in
            statusRequests += 1
            let state = statusRequests == 1 ? "activating" : "installed"
            let activeSession = statusRequests == 1 ? "old-session" : "session-1"
            let body = Data("""
            {"activeMapId":"map-1","activeSessionId":"\(activeSession)","activeManifestReceipt":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","activeMapDisplayName":"Singapore new","activeMapBoundsE7":[1038375134,12767316,1038683621,13075725],"activation":{"status":"\(state)","sequence":8,"sessionId":"session-1","mapId":"map-1","step":3,"steps":3,"progress":100}}
            """.utf8)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: nil
            )!
            return (response, body)
        }
        confirmation = nil
        await runMainActorAsyncTest {
            confirmation = try await manager.confirmActivatedMap(
                expectedMapId: "map-1",
                sessionId: "session-1",
                previousMapId: "map-1",
                previousSessionId: "old-session",
                previousSequence: 7,
                acceptedSequence: nil,
                client: client,
                bleManager: bleManager,
                timeout: 0.2,
                pollIntervalNanoseconds: 1_000_000,
                now: clock.now,
                sleep: advancePollClock
            )
        }
        assertEqual(confirmation, .installed, "HTTP polling confirms installation")
        assertEqual(statusRequests, 2,
                    "confirmation polls from activating through installed")
        assertEqual(bleManager.activeDeviceMap?.mapID, "map-1",
                    "authenticated HTTP status refreshes the active map row")
        assertEqual(bleManager.activeDeviceMap?.sessionID, "session-1",
                    "the active row keeps the exact installed stream session")
        assertEqual(bleManager.activeDeviceMap?.manifestReceipt,
                    String(repeating: "a", count: 64),
                    "the active row keeps the authenticated manifest receipt")
        assertEqual(bleManager.activeDeviceMap?.displayName, "Singapore new",
                    "the active row uses the device-confirmed map name")
        assertEqual(bleManager.mapTransferActivationStep, 3,
                    "HTTP reconciliation projects terminal activation progress")
        assertEqual(bleManager.mapTransferActivationProgress, 100,
                    "HTTP reconciliation projects terminal activation completion")

        statusRequests = 0
        pollWaits.removeAll()
        let pendingStartedAt = clock.now()
        FirmwareRequestCaptureProtocol.handler = { request, _ in
            statusRequests += 1
            let body = Data("""
            {"activeMapId":"map-1","activation":{"status":"installed","sequence":7,"sessionId":"session-1","mapId":"map-1"}}
            """.utf8)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: nil
            )!
            return (response, body)
        }
        confirmation = nil
        await runMainActorAsyncTest {
            confirmation = try await manager.confirmActivatedMap(
                expectedMapId: "map-1",
                sessionId: "session-1",
                previousMapId: "map-1",
                previousSessionId: "session-1",
                previousSequence: 7,
                acceptedSequence: nil,
                client: client,
                bleManager: bleManager,
                timeout: 0.02,
                pollIntervalNanoseconds: 1_000_000,
                now: clock.now,
                sleep: advancePollClock
            )
        }
        guard let confirmation,
              case .continuesOnDevice = confirmation else {
            assert(false, "retained activation should continue on device without an error")
            return
        }
        assertEqual(manager.statusMessage.hasPrefix("activating map-1"), true,
                    "pending confirmation retains activation status")
        assert(statusRequests > 1, "confirmation limit covers repeated pending polls")
        assertEqual(statusRequests, pollWaits.count,
                    "every pending poll uses the confirmation wait")
        assert(pollWaits.allSatisfy { $0 == 1_000_000 },
               "pending confirmation preserves the requested poll interval")
        let elapsed = clock.now().timeIntervalSince(pendingStartedAt)
        assert(elapsed >= 0.02 && elapsed < 0.022,
               "pending confirmation stops at its deadline within one poll interval")
        FirmwareRequestCaptureProtocol.handler = { request, _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { bleManager.deviceTransferSessionToken = "rotated-token" }
            } else {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { bleManager.deviceTransferSessionToken = "rotated-token" }
                }
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data("{\"activeMapId\":\"stale-map\",\"activation\":{\"status\":\"installed\",\"sequence\":8,\"sessionId\":\"session-1\",\"mapId\":\"map-1\"}}".utf8))
        }
        var staleConfirmation: MapActivationConfirmationResult?
        await runMainActorAsyncTest {
            staleConfirmation = try await manager.confirmActivatedMap(expectedMapId: "map-1", sessionId: "session-1",
                previousMapId: "old", previousSessionId: "old", previousSequence: 7, acceptedSequence: 8,
                client: client, bleManager: bleManager, timeout: 0.02, pollIntervalNanoseconds: 1_000_000)
        }
        if case .continuesOnDevice? = staleConfirmation {} else {
            assert(false, "a rotated token during HTTP status await cannot complete activation")
        }
        assert(bleManager.mapTransferActiveMapId != "stale-map", "late old-token HTTP status cannot overwrite BLE state")
    }

    static func testMapActivationConfirmationFollowsDeviceRetries() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FirmwareRequestCaptureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            FirmwareRequestCaptureProtocol.handler = nil
        }
        let defaults = UserDefaults(suiteName: "map-retry-confirmation-\(UUID().uuidString)")!
        let manager = OfflineMapManager(defaults: defaults)
        let bleManager = BLEManager()
        bleManager.isConnected = true
        bleManager.setConnectedDeviceIDForTesting("map-test-device")
        bleManager.deviceTransferSessionToken = "map-test-token"
        let client = MapTransferDeviceClient(
            baseURL: URL(string: "http://192.168.4.20:8080")!,
            session: session
        )
        let clock = TestClock()
        let advancePollClock: (UInt64) async throws -> Void = { nanoseconds in
            clock.advance(by: TimeInterval(nanoseconds) / 1_000_000_000)
        }
        // Each device retry starts under the next sequence; the last status repeats.
        var statusRequests = 0
        func serve(_ activations: [String]) {
            statusRequests = 0
            FirmwareRequestCaptureProtocol.handler = { request, _ in
                let activation = activations[min(statusRequests, activations.count - 1)]
                statusRequests += 1
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                        Data("{\"activeMapId\":\"old-map\",\"activation\":\(activation)}".utf8))
            }
        }
        func confirm() async -> (MapActivationConfirmationResult?, Error?) {
            var confirmation: MapActivationConfirmationResult?
            var failure: Error?
            await runMainActorAsyncTest {
                do {
                    confirmation = try await manager.confirmActivatedMap(
                        expectedMapId: "map-1", sessionId: "session-1",
                        previousMapId: "old-map", previousSessionId: "old-session",
                        previousSequence: 7, acceptedSequence: 8,
                        client: client, bleManager: bleManager,
                        timeout: 0.2, pollIntervalNanoseconds: 1_000_000,
                        now: clock.now, sleep: advancePollClock)
                } catch {
                    failure = error
                }
            }
            return (confirmation, failure)
        }
        let firstAttempt = """
        {"status":"activating","sequence":8,"sessionId":"session-1","mapId":"map-1","step":3,"steps":3,"progress":40}
        """
        let betweenAttempts = """
        {"status":"recovering","sequence":8,"sessionId":"session-1","step":3,"steps":3,"progress":40,"error":{"code":"stream_active_write","message":"active map pointer write failed"}}
        """

        serve([firstAttempt, betweenAttempts,
               #"{"status":"activating","sequence":9,"sessionId":"session-1","mapId":"map-1","step":3,"steps":3,"progress":0}"#,
               #"{"status":"installed","sequence":9,"sessionId":"session-1","mapId":"map-1","step":3,"steps":3,"progress":100}"#])
        let retried = await confirm()
        assertEqual(retried.0, .installed, "a device retry that installs the map completes the confirmation")
        assert(retried.1 == nil, "the failed first attempt is not reported while the device retries")
        assertEqual(statusRequests, 4, "confirmation waits through the retry before reporting")

        serve([firstAttempt, betweenAttempts,
               #"{"status":"activating","sequence":9,"sessionId":"session-1","mapId":"map-1","step":3,"steps":3,"progress":0}"#,
               #"{"status":"failed","sequence":9,"sessionId":"session-1","mapId":"map-1","error":{"code":"activation_retry_limit","message":"map activation kept failing; upload the map again"}}"#])
        let exhausted = await confirm()
        assert(exhausted.0 == nil, "the device's retry limit is not reported as installed or still running")
        assertEqual(exhausted.1?.localizedDescription,
                    "Your Bicino could not install this map after several tries. Upload it again.",
                    "the retry limit reads as a request to upload again")

        // Without Wi-Fi status the loop reads BLE, whose compact status carries codes without messages.
        FirmwareRequestCaptureProtocol.handler = { _, _ in throw URLError(.timedOut) }
        func confirmOverBLE(_ activations: [String]) async -> (MapActivationConfirmationResult?, Error?) {
            var pending = activations.map { activation in
                try! JSONDecoder().decode(MapTransferDeviceStatus.self,
                    from: Data("{\"activeMapId\":\"old-map\",\"activation\":\(activation)}".utf8))
            }
            bleManager.applyAuthenticatedMapTransferStatus(pending.removeFirst())
            var confirmation: MapActivationConfirmationResult?
            var failure: Error?
            await runMainActorAsyncTest {
                do {
                    confirmation = try await manager.confirmActivatedMap(
                        expectedMapId: "map-1", sessionId: "session-1",
                        previousMapId: "old-map", previousSessionId: "old-session",
                        previousSequence: 7, acceptedSequence: 8,
                        client: client, bleManager: bleManager,
                        timeout: 0.2, pollIntervalNanoseconds: 1_000_000,
                        now: clock.now, sleep: { nanoseconds in
                            clock.advance(by: TimeInterval(nanoseconds) / 1_000_000_000)
                            guard !pending.isEmpty else { return }
                            let next = pending.removeFirst()
                            await MainActor.run { bleManager.applyAuthenticatedMapTransferStatus(next) }
                        })
                } catch {
                    failure = error
                }
            }
            return (confirmation, failure)
        }
        let bleBetweenAttempts = #"{"status":"recovering","sequence":8,"sessionId":"session-1","error":{"code":"stream_active_write"}}"#
        let bleRetried = await confirmOverBLE([firstAttempt, bleBetweenAttempts,
            #"{"status":"installed","sequence":9,"sessionId":"session-1","mapId":"map-1","terminalCode":"installed"}"#])
        assertEqual(bleRetried.0, .installed, "BLE status confirms a device retry that installs the map")
        let bleExhausted = await confirmOverBLE([firstAttempt, bleBetweenAttempts,
            #"{"status":"failed","sequence":9,"sessionId":"session-1","mapId":"map-1","error":{"code":"activation_retry_limit"},"terminalCode":"activation_retry_limit"}"#])
        assertEqual(bleExhausted.1?.localizedDescription,
                    "Your Bicino could not install this map after several tries. Upload it again.",
                    "BLE status reports the retry limit by its code alone")

        for failure in ["activation_retry_limit", "activation_retry_limit: map activation kept failing; upload the map again"] {
            assertEqual(OfflineMapPlatformError.mapActivationFailed(failure).localizedDescription,
                        "Your Bicino could not install this map after several tries. Upload it again.",
                        "BLE status reports the retry limit by code, with or without its message")
        }
        assertEqual(OfflineMapPlatformError.mapActivationFailed("file_sha256").localizedDescription,
                    "Map activation failed: file_sha256", "other device failures keep their code")
        assertEqual(MapActivationFailureText.statusFailure(code: "file_sha256", message: "sha mismatch"),
                    "sha mismatch", "HTTPS status keeps the device's own message for other failures")
    }

    static func testMapTransferDeviceStatusDecodesActivationFailure() {
        let body = Data("""
        {
          "enabled": true,
          "activeMapId": "old-map",
          "activeSessionId": "old-map-session",
          "activeManifestReceipt": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "activeMapDisplayName": "Old Map",
          "activeMapBoundsE7": [1037500000, 12400000, 1039300000, 13700000],
          "activation": {
            "status": "failed",
            "sequence": 9,
            "sessionId": "new-map",
            "mapId": "new-map",
            "error": {
              "code": "file_sha256",
              "message": "sha mismatch for VECTMAP/new-map/1.fmb"
            }
          }
        }
        """.utf8)

        guard let status = try? JSONDecoder().decode(MapTransferDeviceStatus.self, from: body) else {
            assert(false, "device transfer status should decode activation failure")
            return
        }

        assertEqual(status.enabled, true, "status exposes transfer mode")
        assertEqual(status.activeMapId, "old-map", "status exposes active map id")
        assertEqual(status.activation?.status, "failed", "status exposes activation state")
        assertEqual(status.activation?.sequence, 9, "status exposes activation sequence")
        assertEqual(status.activation?.error?.code, "file_sha256", "status exposes activation error code")
        assertEqual(status.activation?.error?.message, "sha mismatch for VECTMAP/new-map/1.fmb", "status exposes activation error message")
        assertEqual(status.activeSessionId, "old-map-session", "status exposes durable active session identity")
        assertEqual(status.activeManifestReceipt, String(repeating: "a", count: 64),
                    "HTTP status exposes the active manifest receipt")
        assertEqual(status.activeMapDisplayName, "Old Map",
                    "HTTP status exposes the active display name")
        assertEqual(status.activeMapBoundsE7,
                    [1_037_500_000, 12_400_000, 1_039_300_000, 13_700_000],
                    "HTTP status exposes normalized preview bounds")

        let bleManager = BLEManager()
        bleManager.applyAuthenticatedMapTransferStatus(status)
        assertEqual(bleManager.activeDeviceMap?.mapID, "old-map",
                    "authenticated HTTP status updates the active-device model")
        assertEqual(bleManager.activeDeviceMap?.sessionID, "old-map-session",
                    "authenticated HTTP status preserves the active session")
        assertEqual(bleManager.mapTransferActivationStatus, "failed",
                    "authenticated HTTP status projects activation state")
        assertEqual(
            bleManager.mapTransferActivationError,
            "file_sha256: sha mismatch for VECTMAP/new-map/1.fmb",
            "authenticated HTTP status projects the device activation error"
        )
        bleManager.isConnected = true
        bleManager.setConnectedDeviceIDForTesting("device-a")
        bleManager.deviceTransferSessionToken = "token-a"
        let context = bleManager.captureMapTransferHTTPStatusContext()!
        assert(bleManager.applyAuthenticatedMapTransferStatus(status, context: context), "matching HTTP context applies")
        bleManager.deviceTransferSessionToken = "token-b"
        assert(!bleManager.applyAuthenticatedMapTransferStatus(status, context: context), "token rotation fences late response")
        bleManager.deviceTransferSessionToken = "token-a"
        let wrongGeneration = MapTransferHTTPStatusContext(deviceID: context.deviceID,
            selectedDeviceID: context.selectedDeviceID, connectionEpoch: context.connectionEpoch,
            transferGeneration: context.transferGeneration &+ 1, authorizationDigest: context.authorizationDigest)
        assert(!bleManager.applyAuthenticatedMapTransferStatus(status, context: wrongGeneration), "authorization generation is independent of BLE epoch")
        let wrongEpoch = MapTransferHTTPStatusContext(deviceID: context.deviceID,
            selectedDeviceID: context.selectedDeviceID, connectionEpoch: context.connectionEpoch &+ 1,
            transferGeneration: context.transferGeneration, authorizationDigest: context.authorizationDigest)
        assert(!bleManager.applyAuthenticatedMapTransferStatus(status, context: wrongEpoch), "same-device reconnect fences late response")
        bleManager.setConnectedDeviceIDForTesting("device-b")
        assert(!bleManager.applyAuthenticatedMapTransferStatus(status, context: context), "another device cannot receive old HTTP state")
        bleManager.isConnected = false
        assert(bleManager.captureMapTransferHTTPStatusContext() == nil, "disconnected state cannot authorize HTTP projection")
        let operationID = String(repeating: "a", count: 32)
        let operationBody = Data("""
        {"operation":{"schemaVersion":1,"deviceID":"device-a","operationID":"\(operationID)","status":"result_unavailable"}}
        """.utf8)
        let priorObservation = bleManager.mapOperationObservationGeneration
        assert(bleManager.handleMapTransferStatusNotification(
            Data(DeviceBLEProtocol.mapTransferStatusPrefix.utf8) + operationBody
        ), "operation query response uses authenticated map-status assembly")
        assertEqual(bleManager.mapOperationStatus?.operationID, operationID,
                    "BLE operation response retains exact operation identity")
        assertEqual(bleManager.mapOperationStatus?.status, "result_unavailable",
                    "missing receipt is explicit and never maps to installed")
        assert(bleManager.mapOperationObservationGeneration > priorObservation,
               "a completed BLE response advances freshness independently of durable revision")
        assertEqual(bleManager.mapOperationConnectionEpoch, bleManager.transferConnectionEpoch,
                    "operation observation carries the current connection epoch")
        for state in ["activating", "failed", "installed"] {
            let data = Data("""
            {"activeMapId":"new-map","activeSessionId":"new-session","activation":{"status":"\(state)","sequence":10,"sessionId":"new-session","mapId":"new-map"}}
            """.utf8)
            let candidate = try! JSONDecoder().decode(MapTransferDeviceStatus.self, from: data)
            bleManager.applyAuthenticatedMapTransferStatus(candidate)
            assertEqual(bleManager.activeDeviceMap != nil, state == "installed",
                        "HTTP Saved Maps projection requires renderer acceptance of a candidate")
            let packet = Data(DeviceBLEProtocol.mapTransferStatusPrefix.utf8) + data
            assert(bleManager.handleMapTransferStatusNotification(packet), "candidate BLE status is consumed")
            assertEqual(bleManager.activeDeviceMap != nil, state == "installed",
                        "BLE Saved Maps projection requires renderer acceptance of a candidate")
        }
    }

    static func testFirmwareManifestDecodingAndHash() {
        let body = Data("""
        {
          "schemaVersion": 1,
          "target": "WAVESHARE_AMOLED_175",
          "version": "0.4.0",
          "build": 87,
          "gitSha": "abcdef123456",
          "size": 3,
          "sha256": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
          "url": "https://github.com/seichris/open-bike-computer/releases/download/v0.4.0/WAVESHARE_AMOLED_175.bin",
          "minUpdaterProtocol": 1,
          "signature": "MEUCIQCoFhwd6SnmvltHkUu5jfNQce/pPk87c84AcHt2u9DmDQIgfwklONo1MEyfgfX0VhlTDyi/B+dGZdsvckb/rFEGOM8="
        }
        """.utf8)

        guard let manifest = try? JSONDecoder().decode(FirmwareReleaseManifest.self, from: body) else {
            assert(false, "firmware manifest should decode")
            return
        }

        assertEqual(manifest.target, "WAVESHARE_AMOLED_175", "manifest exposes target")
        assertEqual(manifest.build, 87, "manifest exposes build")
        assert(manifest.isSupportedByApp, "manifest updater protocol is supported")
        assertEqual(FirmwareUpdateManager.sha256Hex(Data("abc".utf8)), manifest.sha256, "firmware hash verification uses SHA-256 hex")
        assert(
            FirmwareManifestSignatureVerifier.verify(
                manifest,
                publicKeyBase64: "BGsX0fLhLEJH+Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT+NC4v4af5uO5+tKfA+eFivOM1drMV7Oy7ZAaDe/UfU="
            ),
            "firmware manifest signature verifies over canonical release metadata"
        )

        var attested = manifest
        attested.mapMetadataReaderVersion = 1
        let readerKey = try! P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0, count: 31) + Data([1]))
        attested.mapMetadataReaderSignature = try! readerKey.signature(for: Data(
            FirmwareManifestSignatureVerifier.canonicalPayload(for: attested, readerAttestation: true).utf8))
            .derRepresentation.base64EncodedString()
        let readerPublicKey = readerKey.publicKey.x963Representation.base64EncodedString()
        assert(FirmwareManifestSignatureVerifier.verify(attested, publicKeyBase64: readerPublicKey),
               "additive reader attestation verifies without changing schema1 image signature")
        attested.mapMetadataReaderVersion = 0
        assert(!FirmwareManifestSignatureVerifier.verify(attested, publicKeyBase64: readerPublicKey),
               "reader capability cannot be altered independently of signed exact image")
        attested.mapMetadataReaderVersion = 1
        attested.mapMetadataReaderSignature = nil
        assert(!FirmwareManifestSignatureVerifier.verify(attested, publicKeyBase64: readerPublicKey),
               "unsigned reader declaration cannot bypass downgrade floor")

        let tampered = FirmwareReleaseManifest(
            schemaVersion: manifest.schemaVersion,
            target: manifest.target,
            version: manifest.version,
            build: manifest.build + 1,
            gitSha: manifest.gitSha,
            size: manifest.size,
            sha256: manifest.sha256,
            url: manifest.url,
            minUpdaterProtocol: manifest.minUpdaterProtocol,
            signature: manifest.signature
        )
        assert(
            !FirmwareManifestSignatureVerifier.verify(
                tampered,
                publicKeyBase64: "BGsX0fLhLEJH+Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT+NC4v4af5uO5+tKfA+eFivOM1drMV7Oy7ZAaDe/UfU="
            ),
            "firmware manifest signature rejects tampered metadata"
        )
    }

    @MainActor
    static func testFirmwareUpdateManagerRestoresPendingStatus() {
        let suiteName = "FirmwareUpdateManagerTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            assert(false, "test defaults should be available")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pending = PendingFirmwareUpdate(
            target: "WAVESHARE_AMOLED_175",
            version: "0.4.0",
            build: 87,
            gitSha: "abcdef123456",
            startedAt: Date(timeIntervalSince1970: 10),
            status: "device rebooting"
        )
        let data = try? JSONEncoder().encode(pending)
        defaults.set(data, forKey: "firmware.pendingUpdate")

        let manager = FirmwareUpdateManager(defaults: defaults)
        assertEqual(manager.statusMessage,
                    "device rebooting",
                    "firmware manager restores pending reboot status after app relaunch")
    }

    @MainActor
    static func testDevicePositionSourceStatusParsing() {
        let bleManager = BLEManager()
        bleManager.setConnectedDeviceIDForTesting("device-gnss")
        func apply(_ positionSource: [String: Any]?) {
            var object: [String: Any] = ["configured": true, "enabled": false]
            if let positionSource { object["positionSource"] = positionSource }
            let body = try! JSONSerialization.data(withJSONObject: object)
            let packet = Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8) + body
            assert(bleManager.handleDeviceTransferStatusNotification(packet),
                   "a position-source DSTS should be consumed")
        }
        apply([
            "active": "gnss", "gnssFitted": true, "module": "lc76g",
            "transport": "i2c", "present": true, "locked": true,
            "fixValid": true, "satellites": 13, "fixes": 182,
            "sentences": 2975, "invalid": 0, "lastFixAgeMs": 400,
            "resetPulses": 1, "uptimeMs": 3_725_000
        ])
        let status = bleManager.devicePositionSourceStatus
        assertEqual(status?.active, "gnss", "the active source is parsed")
        assertEqual(status?.uptimeLabel, "1:02:05", "the uptime is formatted")
        assert(bleManager.devicePositionSourceStatusReceivedAt != nil,
               "the report's arrival time is recorded")
        assertEqual(status?.activeLabel, "Device GNSS", "the active source has a label")
        assertEqual(status?.receiverLabel, "Quectel LC76G", "the module is named")
        assertEqual(status?.transport, "i2c", "the transport is parsed")
        assertEqual(status?.satellites, 13, "satellites used are parsed")
        assertEqual(status?.fixes, 182, "delivered fixes are parsed")
        assertEqual(status?.fixLabel, "valid", "a valid fix reads as valid")
        assertEqual(status?.sentencesLabel, "\(2975.formatted()) valid, 0 invalid",
                    "sentence counts are labelled, grouped for the locale")
        assertEqual(status?.lastFixLabel, "now", "a fresh fix reads as now")
        apply([
            "active": "phone", "gnssFitted": true, "module": "lc76g",
            "transport": "i2c", "present": true, "locked": true,
            "fixValid": true, "satellites": 13, "fixes": 190,
            "sentences": 3100, "invalid": 0, "lastFixAgeMs": 42_000,
            "resetPulses": 2, "uptimeMs": 3_800_000
        ])
        assertEqual(bleManager.devicePositionSourceStatus?.fixLabel,
                    "stale, last fix 42 s ago",
                    "a valid fix older than the hold reads as stale")
        apply([
            "active": "phone", "gnssFitted": true, "module": "lc76g",
            "transport": "i2c", "present": true, "locked": true,
            "fixValid": false, "satellites": 0, "fixes": 40,
            "sentences": 600, "invalid": 2, "resetPulses": 1
        ])
        assertEqual(bleManager.devicePositionSourceStatus?.activeLabel, "iPhone",
                    "the phone shows as the active source without a fix")
        assertEqual(bleManager.devicePositionSourceStatus?.fixLabel, "no fix yet",
                    "a locked receiver without a fix reads as no fix yet")
        assertEqual(bleManager.devicePositionSourceStatus?.lastFixLabel, "never",
                    "no fix age means never")
        apply(["active": "phone", "gnssFitted": false])
        assertEqual(bleManager.devicePositionSourceStatus?.receiverLabel, "not fitted",
                    "a plain board reports no receiver")
        apply(["active": "teleport", "gnssFitted": true])
        assert(bleManager.devicePositionSourceStatus == nil,
               "an unknown active source is rejected")
        apply(nil)
        assert(bleManager.devicePositionSourceStatus == nil,
               "older firmware reports no position source")
    }

    static func testFirmwareStorageMigrationFlow() {
        let suiteName = "FirmwareStorageMigrationTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            assert(false, "test defaults should be available")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let deviceA = "device-a"
        let deviceB = "device-b"
        let bleManager = BLEManager()
        bleManager.setConnectedDeviceIDForTesting(deviceA)
        let manager = FirmwareUpdateManager(defaults: defaults)
        manager.selectStorageMigrationDevice(deviceA)

        func applyStorageStatus(
            backend: String?,
            powerCycleRequired: Bool?
        ) {
            var object: [String: Any] = [
                "configured": true,
                "enabled": false,
                "firmware": [
                    "status": "idle",
                    "target": "WAVESHARE_AMOLED_175",
                    "version": "0.4.0",
                    "build": 87,
                    "gitSha": "abcdef123456",
                    "receivedBytes": 0,
                    "totalBytes": 0
                ]
            ]
            if let backend, let powerCycleRequired {
                object["storage"] = [
                    "backend": backend,
                    "powerCycleRequired": powerCycleRequired
                ]
            }
            let body = try! JSONSerialization.data(withJSONObject: object)
            let packet = Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8)
                + body
            assert(
                bleManager.handleDeviceTransferStatusNotification(packet),
                "storage migration DSTS should be consumed"
            )
            manager.reconcileStorageMigrationStatus(bleManager: bleManager)
        }

        applyStorageStatus(
            backend: "legacy_spi_migration",
            powerCycleRequired: true
        )
        assertEqual(manager.storageMigrationNotice?.deviceID,
                    deviceA,
                    "legacy compatibility mode creates a device-scoped notice")
        assert(manager.isStorageMigrationAlertPresented,
               "legacy compatibility mode presents the user-facing action")
        assertEqual(manager.statusMessage,
                    FirmwareStorageMigrationNotice.statusMessage,
                    "firmware status remains actionable while migration is pending")

        bleManager.setConnectedDeviceIDForTesting(deviceB)
        manager.selectStorageMigrationDevice(deviceB)
        assert(manager.storageMigrationNotice == nil,
               "another device does not inherit the migration notice")
        assert(!manager.isStorageMigrationAlertPresented,
               "another device does not inherit the migration alert")
        assert(manager.statusMessage != FirmwareStorageMigrationNotice.statusMessage,
               "another device does not inherit the migration status text")

        bleManager.setConnectedDeviceIDForTesting(deviceA)
        manager.selectStorageMigrationDevice(deviceA)
        manager.dismissStorageMigrationAlert()
        let restored = FirmwareUpdateManager(defaults: defaults)
        restored.selectStorageMigrationDevice(deviceA)
        assertEqual(restored.storageMigrationNotice?.deviceID,
                    deviceA,
                    "migration guidance survives app relaunch")
        assert(restored.isStorageMigrationAlertPresented,
               "migration guidance is presented again after app relaunch")

        // Firmware predating the optional storage object and an FFat fallback
        // are not proof of native SDMMC, so neither may clear the notice.
        applyStorageStatus(backend: nil, powerCycleRequired: nil)
        assertEqual(manager.storageMigrationNotice?.deviceID,
                    deviceA,
                    "legacy DSTS without storage fields preserves the notice")
        applyStorageStatus(backend: "ffat", powerCycleRequired: false)
        assertEqual(manager.storageMigrationNotice?.deviceID,
                    deviceA,
                    "internal fallback does not falsely complete migration")

        bleManager.setConnectedDeviceIDForTesting(deviceB)
        manager.selectStorageMigrationDevice(deviceB)
        applyStorageStatus(backend: "sdmmc", powerCycleRequired: false)
        manager.selectStorageMigrationDevice(deviceA)
        assertEqual(manager.storageMigrationNotice?.deviceID,
                    deviceA,
                    "native status from another device cannot clear this device")

        bleManager.setConnectedDeviceIDForTesting(deviceA)
        applyStorageStatus(backend: "sdmmc", powerCycleRequired: false)
        assert(manager.storageMigrationNotice == nil,
               "only native SDMMC on the same device clears the notice")
        assertEqual(manager.statusMessage,
                    FirmwareStorageMigrationNotice.completionStatus,
                    "native confirmation reports migration completion")

        let settingsURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Views/SettingsView.swift"
        )
        let settingsSource = try? String(
            contentsOf: settingsURL,
            encoding: .utf8
        )
        assert(
            settingsSource?.contains(
                "FirmwareStorageMigrationNotice.title"
            ) == true &&
                settingsSource?.contains(
                    "Section(header: Text(\"SD Card Upgrade\"))"
                ) == true &&
                settingsSource?.contains("Check Device Again") == true,
            "Settings presents both the one-time alert and persistent recovery section"
        )
    }

    @MainActor
    static func testFirmwareUpdateAvailabilitySemantics() {
        let suiteName = "FirmwareUpdateAvailabilityTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            assert(false, "test defaults should be available")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = FirmwareUpdateManager(defaults: defaults)
        let bleManager = BLEManager()
        bleManager.firmwareTarget = "WAVESHARE_AMOLED_206"
        bleManager.firmwareVersion = "0.2.4"
        bleManager.firmwareBuild = 88
        bleManager.firmwareGitSha = "abcdef123456abcdef123456abcdef123456abcd"

        let current = FirmwareReleaseManifest(
            schemaVersion: 1,
            target: "WAVESHARE_AMOLED_206",
            version: "0.2.4",
            build: 88,
            gitSha: "abcdef123456abcdef123456abcdef123456abcd",
            size: 3,
            sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            url: URL(string: "https://github.com/seichris/open-bike-computer/releases/download/v0.2.4/WAVESHARE_AMOLED_206.bin")!,
            minUpdaterProtocol: 1,
            signature: "signature"
        )
        manager.allowDeveloperDowngrade = true
        assert(!manager.isUpdateAllowed(current, bleManager: bleManager),
               "exactly installed firmware should not be installable as an update even with developer downgrade enabled")
        assert(!manager.isNewerUpdateAvailable(current, bleManager: bleManager),
               "exactly installed firmware should not show in the main update prompt")
        assertEqual(manager.availabilityMessage(for: current, bleManager: bleManager),
                    "firmware is current",
                    "exactly installed firmware reports current")

        let newer = FirmwareReleaseManifest(
            schemaVersion: current.schemaVersion,
            target: current.target,
            version: "0.2.5",
            build: 89,
            gitSha: "bbbbbb123456",
            size: current.size,
            sha256: current.sha256,
            url: current.url,
            minUpdaterProtocol: current.minUpdaterProtocol,
            signature: current.signature
        )
        assert(manager.isUpdateAllowed(newer, bleManager: bleManager),
               "newer build should be installable")
        assert(manager.isNewerUpdateAvailable(newer, bleManager: bleManager),
               "newer build should show in the main update prompt")
        assertEqual(manager.availabilityMessage(for: newer, bleManager: bleManager),
                    "firmware update available",
                    "newer build reports update available")

        let older = FirmwareReleaseManifest(
            schemaVersion: current.schemaVersion,
            target: current.target,
            version: "0.2.3",
            build: 87,
            gitSha: "aaaaaa123456",
            size: current.size,
            sha256: current.sha256,
            url: current.url,
            minUpdaterProtocol: current.minUpdaterProtocol,
            signature: current.signature
        )
        assert(manager.isUpdateAllowed(older, bleManager: bleManager),
               "older build remains installable behind developer downgrade")
        assert(!manager.isNewerUpdateAvailable(older, bleManager: bleManager),
               "developer downgrade should not show in the main update prompt")
        assertEqual(manager.availabilityMessage(for: older, bleManager: bleManager),
                    "developer firmware install available",
                    "developer downgrade is not labeled as a normal update")
    }

    static func testFirmwareOperationReceiptReconciliation() {
        let suite = "FirmwareOperationReceipt.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let operation = String(repeating: "a", count: 32)
        let image = String(repeating: "b", count: 64)
        let pending = PendingFirmwareUpdate(target: "WAVESHARE_AMOLED_175", version: "0.4.0", build: 100,
            gitSha: String(repeating: "c", count: 40), startedAt: Date(), status: "device rebooting",
            deviceID: "device-a", transactionStage: .unresolved,
            operationID: operation, imageSHA256: image, requiresOperationReceipt: true)
        for (result, id, hash, device, ready, shouldInstall) in [
            ("accepted", operation, image, "device-a", true, false),
            ("installed", String(repeating: "d", count: 32), image, "device-a", true, false),
            ("installed", operation, String(repeating: "e", count: 64), "device-a", true, false),
            ("installed", operation, image, "device-b", true, false),
            ("installed", operation, image, "device-a", false, false),
            ("failed", operation, image, "device-a", true, false),
            ("installed", operation, image, "device-a", true, true)
        ] {
            defaults.set(try! JSONEncoder().encode(pending), forKey: "firmware.pendingUpdate")
            let manager = FirmwareUpdateManager(defaults: defaults)
            let ble = BLEManager()
            ble.setConnectedDeviceIDForTesting(device)
            ble.isNavigationReady = ready
            let object: [String: Any] = ["enabled": false, "mode": "",
                "bootCheckpoint": ["normalReady": true, "profile": pending.target + "_PRODUCTION", "otaState": "valid"],
                "firmwareOperation": ["protocolVersion": 1, "operationId": id, "imageSha256": hash, "result": result]]
            let body = try! JSONSerialization.data(withJSONObject: object)
            assert(ble.handleDeviceTransferStatusNotification(Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8) + body), "receipt parses")
            ble.firmwareTarget = pending.target; ble.firmwareVersion = pending.version
            ble.firmwareBuild = pending.build; ble.firmwareGitSha = pending.gitSha
            ble.setFirmwareBootCheckpointForTesting(normalReady: true)
            manager.reconcilePendingUpdate(bleManager: ble)
            assertEqual(defaults.data(forKey: "firmware.pendingUpdate") == nil, shouldInstall,
                "only exact authenticated operation/image/device plus accepted boot can complete")
            if shouldInstall {
                assert(defaults.data(forKey: "firmware.retainedResult") != nil, "terminal identity retained for explicit device acknowledgement")
            }
            assert(ble.handleDeviceTransferStatusNotification(Data("DSTS{\"enabled\":false,\"mode\":\"\"}".utf8)), "missing receipt parses")
            assert(ble.firmwareOperation == nil, "omitted receipt clears stale evidence")
        }
        let disabled = try! JSONDecoder().decode(FirmwareOperationReceipt.self, from: Data("{\"protocolVersion\":0}".utf8))
        assert(!disabled.matches(operationID: operation, image: image), "disabled capability cannot establish result")
    }

    static func testFirmwareSourceIdentityMigration() {
        let full = String(repeating: "a", count: 40)
        assertEqual(FirmwareSourceIdentity.fullSHA(full, target: "WAVESHARE_EPAPER_397", version: "0.3.4", build: 94), full,
                    "new board preserves a full immutable source identity")
        assert(FirmwareSourceIdentity.fullSHA("8a0c9df6db26", target: "WAVESHARE_EPAPER_397", version: "0.3.4", build: 93) == nil,
               "new board cannot reuse an AMOLED historical short-SHA exception")
        assertEqual(FirmwareSourceIdentity.fullSHA(full, target: "WAVESHARE_AMOLED_175", version: "0.3.4", build: 94), full,
                    "full immutable identity is preserved")
        for target in ["WAVESHARE_AMOLED_175", "WAVESHARE_AMOLED_206"] {
            assertEqual(FirmwareSourceIdentity.fullSHA("02bce8150d2c", target: target, version: "0.3.3", build: 92),
                        "02bce8150d2c0f88fa0481d9b6fcef76da8865ef", "previous immutable release migrates exactly")
            assertEqual(FirmwareSourceIdentity.fullSHA("8a0c9df6db26", target: target, version: "0.3.4", build: 93),
                        FirmwareSourceIdentity.legacySHA, "known immutable release migrates exactly")
            assert(FirmwareSourceIdentity.fullSHA("8a0c9df6db26", target: target, version: "0.3.4", build: 94) == nil,
                   "legacy prefix cannot identify a different build")
        }
        for sha in ["a", String(repeating: "a", count: 12), String(repeating: "A", count: 40), full + "a"] {
            assert(FirmwareSourceIdentity.fullSHA(sha, target: "WAVESHARE_AMOLED_175", version: "0.3.4", build: 94) == nil,
                   "arbitrary prefixes and malformed source identities fail closed")
        }
        assert(!FirmwareHTTPSRedirectPolicy.allows(URL(string: "http://example.test/image")!), "HTTPS downgrade rejected")
        assert(!FirmwareHTTPSRedirectPolicy.allows(URL(string: "https://user:pass@example.test/image")!), "URL credentials rejected")
        assert(FirmwareHTTPSRedirectPolicy.allows(URL(string: "https://release-assets.githubusercontent.com/image")!), "HTTPS CDN redirect allowed")
    }

    static func testFirmwareDownloadBounds() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FirmwareRequestCaptureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); FirmwareRequestCaptureProtocol.handler = nil }
        let url = URL(string: "https://example.test/firmware")!
        // URLProtocol delivers decoded bytes, matching the application's
        // boundary after HTTP decompression; Content-Length is never authority.
        for (count, header, shouldPass) in [(2048, nil, true), (2049, nil, false),
                                          (2049, "1", false), (1, "99999999", false)] as [(Int, String?, Bool)] {
            FirmwareRequestCaptureProtocol.handler = { request, _ in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                 headerFields: header.map { ["Content-Length": $0] })!, Data(repeating: 65, count: count))
            }
            runAsyncTest {
                do {
                    let data = try await FirmwareDownload.read(url, session: session, maximumBytes: 2048)
                    assert(shouldPass && data.count == count, "only exactly bounded responses pass")
                } catch {
                    assert(!shouldPass, "at-limit response must not fail: \(error)")
                }
            }
        }
        FirmwareRequestCaptureProtocol.handler = { request, _ in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("abc".utf8))
        }
        runAsyncTest {
            let hash = FirmwareUpdateManager.sha256Hex(Data("abc".utf8))
            let image = try await FirmwareDownload.read(url, session: session, maximumBytes: 3, expectedSHA256: hash)
            assertEqual(image, Data("abc".utf8), "streaming hash verifies exact image")
            for (size, digest) in [(4, hash), (3, String(repeating: "0", count: 64))] {
                do {
                    _ = try await FirmwareDownload.read(url, session: session, maximumBytes: size, expectedSHA256: digest)
                    assert(false, "truncated or corrupt image must fail")
                } catch { }
            }
        }
    }

    static func testFirmwareSlotCapacityPolicy() {
        let legacy = FirmwareSlotLayout.legacySlotBytes
        let current = FirmwareSlotLayout.currentSlotBytes
        let reserve = FirmwareSlotLayout.applicationReserveBytes
        assertEqual(FirmwareSlotLayout.capacity(otaEligible: true, maxImageBytes: current),
                    .slot(current), "an eligible dual-4-MiB device reports its inactive slot")
        assertEqual(FirmwareSlotLayout.capacity(otaEligible: true, maxImageBytes: nil),
                    .unknown, "older status without capacity stays unknown")
        assertEqual(FirmwareSlotLayout.capacity(otaEligible: nil, maxImageBytes: current),
                    .unknown, "capacity without eligibility is not trusted")
        assertEqual(FirmwareSlotLayout.capacity(otaEligible: false, maxImageBytes: 8_388_608),
                    .ineligible, "a single-slot developer layout reports its running slot only")
        assertEqual(FirmwareSlotLayout.channels(for: .slot(current)).map(\.pathComponent),
                    ["dual4m", nil], "migrated devices prefer the dual-4-MiB channel")
        for capacity in [FirmwareSlotCapacity.slot(legacy), .unknown, .ineligible, .slot(current - 1)] {
            assertEqual(FirmwareSlotLayout.channels(for: capacity).map(\.pathComponent), [nil],
                        "\(capacity) is served only the legacy-compatible channel")
        }
        assert(FirmwareSlotLayout.channels(for: .slot(2 * 1024 * 1024)).isEmpty,
               "a smaller unknown slot receives no channel")
        for (bytes, capacity, fits) in [
            (legacy - reserve, FirmwareSlotCapacity.slot(legacy), true),
            (legacy - reserve + 1, .slot(legacy), false),
            (legacy - reserve + 1, .unknown, false),
            (current - reserve, .slot(current), true),
            (current - reserve + 1, .slot(current), false),
            (0, .slot(current), false)
        ] as [(Int, FirmwareSlotCapacity, Bool)] {
            assertEqual(FirmwareSlotLayout.fits(imageBytes: bytes, capacity: capacity), fits,
                        "\(bytes) bytes against \(capacity) keeps the 64 KiB reserve")
        }
        func manifest(size: Int) -> FirmwareReleaseManifest {
            FirmwareReleaseManifest(schemaVersion: 1, target: "WAVESHARE_AMOLED_175", version: "0.4.0",
                                    build: 120, gitSha: String(repeating: "a", count: 40), size: size,
                                    sha256: String(repeating: "b", count: 64),
                                    url: URL(string: "https://firmware.invalid/image.bin")!,
                                    minUpdaterProtocol: 1, signature: "s")
        }
        do {
            try FirmwareUpdateManager.requireImageFits(manifest(size: legacy), capacity: .slot(legacy))
            assert(false, "a dual-4-MiB image is rejected on a legacy slot")
        } catch {
            assertEqual(error as? FirmwareUpdateError,
                        .layoutMigrationRequired(version: "0.4.0", build: 120),
                        "a larger-layout image asks for the USB migration before any write")
        }
        do {
            try FirmwareUpdateManager.requireImageFits(manifest(size: current), capacity: .slot(current))
            assert(false, "an image without its reserve is rejected")
        } catch {
            assertEqual(error as? FirmwareUpdateError,
                        .imageExceedsDeviceSlot(imageBytes: current, slotBytes: current),
                        "an oversized image is rejected before any write")
        }
        do {
            try FirmwareUpdateManager.requireImageFits(manifest(size: 3_500_000), capacity: .slot(current))
        } catch {
            assert(false, "a migrated device accepts an image above 3 MiB: \(error)")
        }
        for (code, expected) in [(nil, "inactive_ota_partition_missing"),
                                 ("running_partition_missing", "running_partition_missing")] as [(String?, String)] {
            do {
                try FirmwareUpdateManager.requireImageFits(manifest(size: 3_500_000), capacity: .ineligible,
                                                           eligibilityCode: code)
                assert(false, "an ineligible device is rejected")
            } catch {
                assertEqual(error as? FirmwareUpdateError, .otaIneligible(expected),
                            "ineligibility is reported as such, never as a needed migration")
            }
        }
    }

    private static func signedOffer(_ manifest: FirmwareReleaseManifest, key: P256.Signing.PrivateKey,
                                    build: Int? = nil) -> Data {
        func copy(signature: String?) -> FirmwareReleaseManifest {
            FirmwareReleaseManifest(
                schemaVersion: manifest.schemaVersion, target: manifest.target, version: manifest.version,
                build: build ?? manifest.build, gitSha: manifest.gitSha, size: manifest.size, sha256: manifest.sha256,
                url: manifest.url, minUpdaterProtocol: manifest.minUpdaterProtocol, signature: signature)
        }
        let payload = Data(FirmwareManifestSignatureVerifier.canonicalPayload(for: copy(signature: nil)).utf8)
        let signature = try! key.signature(for: payload).derRepresentation.base64EncodedString()
        return try! JSONEncoder().encode(copy(signature: signature))
    }

    @MainActor
    static func testFirmwareManifestChannelSelection() async {
        let key = P256.Signing.PrivateKey()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FirmwareRequestCaptureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); FirmwareRequestCaptureProtocol.handler = nil }
        let base = "https://firmware.invalid/firmware/WAVESHARE_AMOLED_175"
        func signed(build: Int, size: Int, updater: Int = 1,
                    signer: P256.Signing.PrivateKey? = nil) -> Data {
            let manifest = FirmwareReleaseManifest(
                schemaVersion: 1, target: "WAVESHARE_AMOLED_175", version: "0.4.\(build)", build: build,
                gitSha: String(repeating: "c", count: 40), size: size,
                sha256: String(repeating: "d", count: 64),
                url: URL(string: "https://firmware.invalid/\(build).bin")!,
                minUpdaterProtocol: updater, signature: nil)
            return signedOffer(manifest, key: signer ?? key)
        }
        let legacy = signed(build: 110, size: 3_000_000)
        let migrated = signed(build: 120, size: 3_500_000)
        struct Case { let name: String; let maxImageBytes: Int?; let published: [String: Data]
                      let build: Int?; let requests: [String]; let notice: Int?
                      var failure: FirmwareUpdateError? = nil; var serverErrors: Set<String> = [] }
        let cases = [
            Case(name: "migrated device", maxImageBytes: 4_194_304,
                 published: ["/dual4m/manifest.json": migrated, "/manifest.json": legacy],
                 build: 120, requests: ["/dual4m/manifest.json"], notice: nil),
            Case(name: "migrated device before the first dual-4-MiB release", maxImageBytes: 4_194_304,
                 published: ["/manifest.json": legacy],
                 build: 110, requests: ["/dual4m/manifest.json", "/manifest.json"], notice: nil),
            Case(name: "legacy device left behind", maxImageBytes: 3_145_728,
                 published: ["/dual4m/manifest.json": migrated, "/manifest.json": legacy],
                 build: 110, requests: ["/manifest.json", "/dual4m/manifest.json"], notice: 120),
            Case(name: "legacy device on a shared release", maxImageBytes: 3_145_728,
                 published: ["/dual4m/manifest.json": legacy, "/manifest.json": legacy],
                 build: 110, requests: ["/manifest.json", "/dual4m/manifest.json"], notice: nil),
            Case(name: "unknown capacity", maxImageBytes: nil,
                 published: ["/dual4m/manifest.json": migrated, "/manifest.json": legacy],
                 build: 110, requests: ["/manifest.json"], notice: nil),
            Case(name: "oversized legacy channel", maxImageBytes: 3_145_728,
                 published: ["/manifest.json": migrated],
                 build: nil, requests: ["/manifest.json"], notice: nil,
                 failure: .invalidManifest),
            // Only "not published" falls back; every other dual-4-MiB failure
            // is reported instead of silently serving the legacy build.
            Case(name: "dual-4-MiB release needs a newer app", maxImageBytes: 4_194_304,
                 published: ["/dual4m/manifest.json": signed(build: 130, size: 3_500_000, updater: 2),
                             "/manifest.json": legacy],
                 build: nil, requests: ["/dual4m/manifest.json"], notice: nil,
                 failure: .unsupportedUpdaterProtocol),
            Case(name: "mis-signed dual-4-MiB release", maxImageBytes: 4_194_304,
                 published: ["/dual4m/manifest.json": signed(build: 130, size: 3_500_000,
                                                             signer: P256.Signing.PrivateKey()),
                             "/manifest.json": legacy],
                 build: nil, requests: ["/dual4m/manifest.json"], notice: nil,
                 failure: .invalidManifestSignature),
            Case(name: "dual-4-MiB channel server error", maxImageBytes: 4_194_304,
                 published: ["/manifest.json": legacy],
                 build: nil, requests: ["/dual4m/manifest.json"], notice: nil,
                 serverErrors: ["/dual4m/manifest.json"]),
            Case(name: "no channel published", maxImageBytes: 4_194_304, published: [:],
                 build: nil, requests: ["/dual4m/manifest.json", "/manifest.json"], notice: nil,
                 failure: .notPublished)
        ]
        for testCase in cases {
            let suite = "firmware-channel-test.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            var requests: [String] = []
            FirmwareRequestCaptureProtocol.handler = { request, _ in
                let path = String(request.url!.absoluteString.dropFirst(base.count))
                requests.append(path)
                let body = testCase.published[path]
                let status = testCase.serverErrors.contains(path) ? 500 : body == nil ? 404 : 200
                return (HTTPURLResponse(url: request.url!, statusCode: status,
                                        httpVersion: nil, headerFields: nil)!, body ?? Data())
            }
            let manager = FirmwareUpdateManager(defaults: defaults, session: session)
            manager.manifestBaseURLString = "https://firmware.invalid/firmware"
            manager.manifestPublicKeyForTesting = key.publicKey.x963Representation.base64EncodedString()
            let ble = BLEManager()
            let capacity = testCase.maxImageBytes.map { #","maxImageBytes":\#($0)"# } ?? ""
            _ = ble.handleDeviceTransferStatusNotification(
                Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8) + Data(
                    (#"{"enabled":false,"mode":"","firmware":{"target":"WAVESHARE_AMOLED_175","otaEligible":true,"eligibilityCode":"eligible""#
                        + capacity + "}}").utf8))
            do {
                let manifest = try await manager.fetchLatestManifestForTesting(bleManager: ble)
                assertEqual(manifest.build, testCase.build ?? -1, "\(testCase.name) selects its channel")
            } catch {
                assert(testCase.build == nil, "\(testCase.name) fetch failed: \(error)")
                if let failure = testCase.failure {
                    assertEqual(error as? FirmwareUpdateError, failure, "\(testCase.name) reports its cause")
                }
            }
            assertEqual(requests, testCase.requests, "\(testCase.name) requests only fitting channels")
            assertEqual(manager.layoutMigrationNotice?.build, testCase.notice,
                        "\(testCase.name) explains a newer layout-only release")
        }
    }

    @MainActor
    static func testFirmwareInstallRejectsOversizedImageBeforeAnyWrite() async {
        let suite = "firmware-slot-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FirmwarePausedDownloadProtocol.self]
        let session = URLSession(configuration: configuration)
        var downloads = 0
        defer { session.invalidateAndCancel(); FirmwarePausedDownloadProtocol.onStart = nil }
        let manager = FirmwareUpdateManager(defaults: defaults, session: session)
        // Verified manifest for a dual-4-MiB release that no longer fits 3 MiB.
        let manifest = FirmwareReleaseManifest(
            schemaVersion: 1, target: "WAVESHARE_AMOLED_175", version: "0.5.0", build: 130,
            gitSha: String(repeating: "e", count: 40), size: 3_200_000,
            sha256: String(repeating: "f", count: 64),
            url: URL(string: "https://firmware.invalid/130.bin")!, minUpdaterProtocol: 1, signature: "s")
        let key = P256.Signing.PrivateKey()
        manager.manifestPublicKeyForTesting = key.publicKey.x963Representation.base64EncodedString()
        manager.manifestBaseURLString = "https://firmware.invalid"
        let dual = signedOffer(manifest, key: key)
        let legacy = signedOffer(FirmwareReleaseManifest(
            schemaVersion: 1, target: manifest.target, version: "0.4.0", build: 105,
            gitSha: manifest.gitSha, size: 2_900_000, sha256: manifest.sha256, url: manifest.url,
            minUpdaterProtocol: 1, signature: nil), key: key)
        FirmwarePausedDownloadProtocol.onStart = { request in
            Task { @MainActor in
                let path = request.request.url!.path
                if !path.hasSuffix("/manifest.json") { downloads += 1 }
                request.complete(with: path.contains("/dual4m/") ? dual : legacy)
            }
        }
        let ble = BLEManager()
        ble.setConnectedDeviceIDForTesting("ota-slot-device")
        ble.isConnected = true
        ble.isNavigationReady = true
        ble.firmwareTarget = manifest.target
        ble.firmwareBuild = 105
        var packets: [String] = []
        let legacyStatus = #"{"enabled":false,"mode":"","capabilities":{"firmwareMaintenanceV1":true},"maintenance":{"supported":true,"active":false,"stage":"normal","correlation":0},"firmware":{"target":"WAVESHARE_AMOLED_175","otaEligible":true,"eligibilityCode":"eligible","maxImageBytes":3145728}}"#
        ble.installNavigationWriteEndpoint(NavigationWriteEndpoint(
            maximumWriteLength: 96, canSend: { true }, write: { packet in
                let text = String(decoding: packet, as: UTF8.self)
                packets.append(text)
                if text == "DSTS" {
                    Task { @MainActor in
                        _ = ble.handleDeviceTransferStatusNotification(
                            Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8) + Data(legacyStatus.utf8))
                    }
                }
            }))
        _ = ble.handleDeviceTransferStatusNotification(
            Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8) +
            Data(legacyStatus.replacingOccurrences(of: "3145728", with: "4194304").utf8))
        manager.checkForUpdate(bleManager: ble)
        for _ in 0..<400 where manager.latestManifest == nil {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        assertEqual(manager.latestManifest?.build, 130, "first board receives dual-slot offer")
        ble.setConnectedDeviceIDForTesting("same-build-legacy")
        manager.installLatest(bleManager: ble)
        for _ in 0..<400 where manager.layoutMigrationNotice == nil {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        assertEqual(manager.layoutMigrationNotice?.build, 130, "new board is shown the migration notice")
        assertEqual(manager.latestManifest?.build, 105, "legacy board gets its own compatible offer")
        assertEqual(packets, ["DSTS"], "only the fresh status read happens; no maintenance or transfer command")
        assertEqual(downloads, 0, "the image is never downloaded")
        assert(defaults.data(forKey: "firmware.pendingUpdate") == nil, "no pending operation is recorded")
        assert(!manager.isUpdateAllowed(manifest, bleManager: ble), "the install button stays disabled")
    }

    @MainActor
    static func testFirmwareInstallRetainsOriginalDevice() async {
        for boundary in ["download", "eligibility", "before-task", "reconnect", "withdrawn", "replaced",
                         "refresh-error", "manual-error", "origin", "other-board", "partial-status",
                         "busy", "refused", "unchanged"] {
            let suite = "firmware-intent-test.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [FirmwarePausedDownloadProtocol.self]
            let session = URLSession(configuration: configuration)
            defer {
                session.invalidateAndCancel()
                FirmwarePausedDownloadProtocol.onStart = nil
            }
            // Isolate persistent transfer ownership as well as the pending update.
            let manager = FirmwareUpdateManager(
                defaults: defaults, session: session,
                operationCoordinator: DeviceOperationCoordinator(defaults: defaults)
            )
            let image = Data("abc".utf8)
            let manifest = FirmwareReleaseManifest(
                schemaVersion: 1, target: "WAVESHARE_AMOLED_175", version: "0.4.0",
                build: 87, gitSha: String(repeating: "a", count: 40), size: image.count,
                sha256: FirmwareUpdateManager.sha256Hex(image),
                url: URL(string: "https://firmware.invalid/image.bin")!,
                minUpdaterProtocol: 1, signature: nil)
            let key = P256.Signing.PrivateKey()
            manager.manifestPublicKeyForTesting = key.publicKey.x963Representation.base64EncodedString()
            manager.manifestBaseURLString = "https://firmware.invalid"
            let offer = signedOffer(manifest, key: key)
            let replacement = signedOffer(manifest, key: key, build: boundary == "withdrawn" ? 1 : 88)
            let ble = BLEManager()
            func ready() {
                ble.setConnectedDeviceIDForTesting("ota-intent-device-a")
                ble.isConnected = true
                ble.isNavigationReady = true
                ble.firmwareTarget = manifest.target
                ble.firmwareBuild = 1
            }
            ready()
            var packets: [String] = []
            func status(_ json: String) {
                _ = ble.handleDeviceTransferStatusNotification(
                    Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8) + Data(json.utf8))
            }
            let eligible = #"{"enabled":false,"mode":"","capabilities":{"firmwareMaintenanceV1":true},"maintenance":{"supported":true,"active":false,"stage":"normal","correlation":0},"firmware":{"otaEligible":true,"eligibilityCode":"eligible"}}"#
            let endpoint = NavigationWriteEndpoint(maximumWriteLength: 96, canSend: { true }, write: { packet in
                let text = String(decoding: packet, as: UTF8.self)
                packets.append(text)
                if text == "DTRNprepare|firmware" {
                    Task { @MainActor in
                        status(#"{"enabled":false,"mode":"","lastError":{"code":"fixture_rejected","message":"fixture rejection","sequence":1}}"#)
                    }
                } else if text == "DTRNexit" {
                    Task { @MainActor in status(eligible) }
                }
            })
            ble.installNavigationWriteEndpoint(endpoint)
            var download: FirmwarePausedDownloadProtocol?
            var downloadCount = 0
            var offers = 0
            FirmwarePausedDownloadProtocol.onStart = { request in
                Task { @MainActor in
                    if request.request.url!.lastPathComponent == "manifest.json" {
                        offers += 1
                        if offers > 1 && ["withdrawn", "replaced"].contains(boundary) {
                            request.complete(with: replacement)
                        } else if offers > 1 && ["refresh-error", "manual-error"].contains(boundary) {
                            request.complete(with: Data("invalid".utf8))
                        } else {
                            request.complete(with: offer)
                        }
                        return
                    }
                    downloadCount += 1
                    download = request
                }
            }
            func waitUntil(_ condition: () -> Bool) async {
                for _ in 0..<400 where !condition() {
                    try? await Task.sleep(nanoseconds: 25_000_000)
                }
                assert(condition(), "firmware intent fixture reached \(boundary) boundary")
            }

            if boundary == "partial-status" {
                status(eligible.replacingOccurrences(of: #""otaEligible":true"#,
                                                     with: #""otaEligible":true,"maxImageBytes":4194304"#))
            }
            manager.checkForUpdate(bleManager: ble)
            await waitUntil { manager.latestManifest?.build == 87 }
            if boundary == "manual-error" {
                manager.checkForUpdate(bleManager: ble)
                await waitUntil { manager.errorMessage != nil }
                assert(manager.latestManifest == nil, "failed manual refresh removes the offer")
                continue
            }
            if boundary == "origin" {
                manager.manifestBaseURLString += "/different"
                assert(manager.latestManifest == nil, "origin changes invalidate the offer")
            }
            if boundary == "other-board" { ble.setConnectedDeviceIDForTesting("ota-intent-device-b") }
            manager.installLatest(bleManager: ble)
            if boundary == "before-task" {
                ble.setConnectedDeviceIDForTesting("ota-intent-device-b")
                await waitUntil { manager.errorMessage != nil }
                assert(packets.isEmpty, "a changed install intent must not request status from another device")
                continue
            }
            await waitUntil { packets.contains("DSTS") }
            if boundary == "eligibility" {
                ble.setConnectedDeviceIDForTesting("ota-intent-device-b")
            }
            if boundary == "partial-status" {
                status(#"{"enabled":false,"mode":"","capabilities":{"firmwareMaintenanceV1":true}}"#)
                await waitUntil { !manager.isBusy || download != nil }
                assert(ble.firmwareOTAEligible == nil && ble.firmwareMaximumImageBytes == nil,
                       "partial DSTS cannot inherit earlier slot evidence")
                assertEqual(offers, 1, "incomplete status cannot select a channel")
                assert(manager.latestManifest == nil && download == nil, "no install from stale eligibility")
                assertEqual(packets, ["DSTS"], "no prepare on incomplete status")
                continue
            }
            status(eligible)
            if ["withdrawn", "replaced", "refresh-error", "origin", "other-board"].contains(boundary) {
                await waitUntil { !manager.isBusy || download != nil }
                assertEqual(offers, 2, "install rechecks the live channel")
                assertEqual(downloadCount, 0, "stale selection never downloads the immutable image")
                assertEqual(packets, ["DSTS"], "no prepare for changed offer or board")
                let revised: Int? = boundary == "refresh-error" ? nil :
                    boundary == "withdrawn" ? 1 : boundary == "replaced" ? 88 : 87
                assertEqual(manager.latestManifest?.build, revised, "only the refreshed offer survives")
                continue
            }
            if boundary == "eligibility" {
                await waitUntil { !manager.isBusy || download != nil }
                assert(download == nil, "stale eligibility must stop before downloading an update")
            } else {
                await waitUntil { download != nil }
                let persisted = defaults.data(forKey: "firmware.pendingUpdate")!
                let downloading = try! JSONDecoder().decode(PendingFirmwareUpdate.self, from: persisted)
                assertEqual(downloading.deviceID, "ota-intent-device-a",
                            "download intent is durably bound before the response arrives")
                manager.installLatest(bleManager: ble)
                try? await Task.sleep(nanoseconds: 25_000_000)
                let retained = try! JSONDecoder().decode(PendingFirmwareUpdate.self,
                    from: defaults.data(forKey: "firmware.pendingUpdate")!)
                assert(manager.isBusy, "a repeated install cannot release the active operation")
                assertEqual(retained.operationID, downloading.operationID, "a repeated install keeps the active intent")
                assertEqual(downloadCount, 1, "a repeated install does not start a second download")
                if boundary == "download" {
                    ble.setConnectedDeviceIDForTesting("ota-intent-device-b")
                } else if boundary == "reconnect" {
                    let oldEpoch = ble.transferConnectionEpoch
                    ble.clearConnectionStateForTesting()
                    ready()
                    ble.installNavigationWriteEndpoint(endpoint)
                    assert(ble.transferConnectionEpoch != oldEpoch, "fixture reconnect changes epoch")
                }
                if boundary == "busy" {
                    status(#"{"enabled":true,"mode":"debug","firmware":{"otaEligible":true}}"#)
                } else if boundary == "refused" {
                    ble.installNavigationWriteEndpoint(nil)
                }
                download!.complete(with: image)
                if boundary == "busy" || boundary == "refused" {
                    await waitUntil { !manager.isBusy }
                    assert(!packets.contains("DTRNprepare|firmware"), "local refusal sends no prepare")
                    assert(defaults.data(forKey: "firmware.pendingUpdate") == nil,
                           "untransmitted preparation never blocks a second install")
                    // Ending the reconnect window queues GET_NAME on the
                    // physical auth characteristic. This navigation-only
                    // fixture reconnects the same bike for the explicit retry.
                    ble.clearConnectionStateForTesting()
                    ready()
                    status(eligible)
                    ble.installNavigationWriteEndpoint(endpoint)
                    packets.removeAll()
                    let beforeRetry = offers
                    manager.checkForUpdate(bleManager: ble)
                    await waitUntil { offers > beforeRetry && !manager.isBusy }
                    assertEqual(manager.latestManifest?.build, 87, "retry confirms a new connection's offer")
                    manager.installLatest(bleManager: ble)
                    await waitUntil { packets.contains("DSTS") }
                    status(eligible)
                    await waitUntil { downloadCount == 2 }
                    download!.complete(with: image)
                }
                await waitUntil { !manager.isBusy || packets.contains("DTRNprepare|firmware") }
            }
            let prepared = packets.contains("DTRNprepare|firmware")
            let shouldPrepare = ["unchanged", "busy", "refused"].contains(boundary)
            assertEqual(prepared, shouldPrepare,
                        "only the original live connection may enter firmware maintenance after \(boundary)")
            await waitUntil { !manager.isBusy }
            if !shouldPrepare {
                assertEqual(manager.errorMessage, FirmwareUpdateError.deviceNotReady.errorDescription,
                            "changed install owner is rejected at \(boundary)")
            }
            if shouldPrepare, let data = defaults.data(forKey: "firmware.pendingUpdate") {
                let pending = try! JSONDecoder().decode(PendingFirmwareUpdate.self, from: data)
                assertEqual(pending.deviceID, "ota-intent-device-a", "pending OTA keeps the original device")
                assertEqual(pending.transactionStage, .maintenanceRequested, "prepare uncertainty survives errors")
            } else {
                assert(!shouldPrepare, "a possibly accepted command retains its pending operation")
                manager.reconcilePendingUpdate(bleManager: ble)
                assert(defaults.data(forKey: "firmware.pendingUpdate") == nil,
                       "an aborted local preparation remains retryable after status reconciliation")
            }
        }
    }

    @MainActor
    static func testFirmwareTransactionDisplaySeparatedFromOffer() async {
        let suite = "firmware-transaction-display.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FirmwarePausedDownloadProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            FirmwarePausedDownloadProtocol.onStart = nil
        }
        let manager = FirmwareUpdateManager(
            defaults: defaults, session: session,
            operationCoordinator: DeviceOperationCoordinator(defaults: defaults)
        )
        let image = Data("abc".utf8)
        let manifest = FirmwareReleaseManifest(
            schemaVersion: 1,
            target: "WAVESHARE_AMOLED_175",
            version: "0.4.0",
            build: 87,
            gitSha: String(repeating: "a", count: 40),
            size: image.count,
            sha256: FirmwareUpdateManager.sha256Hex(image),
            url: URL(string: "https://firmware.invalid/image.bin")!,
            minUpdaterProtocol: 1,
            signature: nil
        )
        let key = P256.Signing.PrivateKey()
        manager.manifestPublicKeyForTesting = key.publicKey.x963Representation.base64EncodedString()
        manager.manifestBaseURLString = "https://firmware.invalid"
        let offer = signedOffer(manifest, key: key)

        let ble = BLEManager()
        let otherBLE = BLEManager()
        func connectDeviceB() {
            otherBLE.setConnectedDeviceIDForTesting("device-b")
            otherBLE.isConnected = true
            otherBLE.isNavigationReady = true
            otherBLE.firmwareTarget = manifest.target
            otherBLE.firmwareBuild = 1
        }
        connectDeviceB()

        var packets: [String] = []
        var maintenanceDSTSReply: String?
        func status(_ json: String, on target: BLEManager = ble) {
            _ = target.handleDeviceTransferStatusNotification(
                Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8) + Data(json.utf8)
            )
        }
        let eligible = #"{"enabled":false,"mode":"","capabilities":{"firmwareMaintenanceV1":true},"maintenance":{"supported":true,"active":false,"stage":"normal","correlation":0},"firmware":{"otaEligible":true,"eligibilityCode":"eligible"}}"#
        let rebootPending = #"{"enabled":false,"mode":"","capabilities":{"firmwareMaintenanceV1":true},"maintenance":{"supported":true,"active":false,"stage":"reboot_pending","correlation":77},"firmware":{"otaEligible":true,"eligibilityCode":"eligible"}}"#
        let maintenanceReady = #"{"enabled":false,"mode":"","capabilities":{"firmwareMaintenanceV1":true},"maintenance":{"supported":true,"active":true,"stage":"awaiting_authentication","correlation":77},"bootCheckpoint":{"schemaVersion":1,"normalReady":false,"maintenance":true,"bootSequence":10,"bootFingerprint":5678},"firmware":{"status":"idle","target":"WAVESHARE_AMOLED_175","version":"0.3.0","build":1,"gitSha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","otaEligible":true,"eligibilityCode":"eligible"}}"#
        let enterRejection = #"{"enabled":false,"mode":"","maintenance":{"supported":true,"active":true,"stage":"awaiting_authentication","correlation":77},"lastError":{"code":"fixture_transfer_rejected","message":"fixture transfer rejection","sequence":2}}"#
        let idleNormal = #"{"enabled":false,"mode":"","maintenance":{"supported":true,"active":false,"stage":"normal","correlation":0},"bootCheckpoint":{"normalReady":true,"maintenance":false},"firmware":{"status":"idle","target":"WAVESHARE_AMOLED_175","version":"0.3.0","build":1,"gitSha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}"#

        let endpoint = NavigationWriteEndpoint(maximumWriteLength: 96, canSend: { true }, write: { packet in
            let text = String(decoding: packet, as: UTF8.self)
            packets.append(text)
            if text == "DSTS", let reply = maintenanceDSTSReply {
                Task { @MainActor in status(reply) }
            } else if text == "DTRNexit" {
                Task { @MainActor in status(#"{"configured":true,"enabled":false,"mode":""}"#) }
            }
        })
        func connectDeviceA() {
            ble.setConnectedDeviceIDForTesting("device-a")
            ble.isConnected = true
            ble.isNavigationReady = true
            ble.firmwareTarget = manifest.target
            ble.firmwareBuild = 1
            ble.installNavigationWriteEndpoint(endpoint)
        }
        connectDeviceA()
        manager.selectStorageMigrationDevice("device-a")

        var download: FirmwarePausedDownloadProtocol?
        var failManifest = false
        FirmwarePausedDownloadProtocol.onStart = { request in
            Task { @MainActor in
                if request.request.url!.lastPathComponent == "manifest.json" {
                    request.complete(with: failManifest ? Data("invalid".utf8) : offer)
                    return
                }
                download = request
            }
        }
        func waitUntil(_ condition: () -> Bool, _ label: String) async {
            for _ in 0..<400 where !condition() {
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            assert(condition(), "firmware transaction display fixture reached \(label)")
        }

        // 1. Initial offer is authorized only for device-a.
        manager.checkForUpdate(bleManager: ble)
        await waitUntil({ manager.latestManifest?.build == 87 && !manager.isBusy }, "initial offer")
        assertEqual(manager.offeredManifest(for: ble)?.build, 87,
                    "connected device-a receives its bound offer")
        assert(manager.offeredManifest(for: otherBLE) == nil,
               "device-a's offer never authorizes device-b")
        assert(manager.transactionDisplay(for: ble) == nil,
               "no active or pending transaction exists before install starts")

        // 2. Start install and drive into maintenance reboot disconnect.
        manager.installLatest(bleManager: ble)
        await waitUntil({ packets.contains("DSTS") }, "eligibility status request")
        status(eligible)
        await waitUntil({ download != nil }, "firmware download started")
        download!.complete(with: image)
        await waitUntil({ packets.contains("DTRNprepare|firmware") }, "maintenance prepare sent")
        status(rebootPending)
        await waitUntil({ manager.statusMessage == "waiting for firmware maintenance" },
                        "maintenance reboot wait")

        // Coordinator clears the offer on BLE disconnect during maintenance reboot.
        ble.clearConnectionStateForTesting()
        manager.selectStorageMigrationDevice(nil)
        assert(manager.latestManifest == nil && manager.offeredManifest(for: ble) == nil,
               "maintenance disconnect invalidates the install offer")
        let disconnectedActive = manager.transactionDisplay(for: ble)
        assertEqual(disconnectedActive?.kind, .active,
                    "active install transaction stays visible across maintenance disconnect")
        assertEqual(disconnectedActive?.isBusy, true,
                    "active install transaction remains busy across maintenance disconnect")
        assertEqual(disconnectedActive?.deviceID, "device-a",
                    "active install transaction retains device-a binding")
        assertEqual(disconnectedActive?.version, "0.4.0",
                    "active install transaction preserves version")
        assertEqual(disconnectedActive?.build, 87,
                    "active install transaction preserves build")
        assertEqual(disconnectedActive?.statusMessage, "waiting for firmware maintenance",
                    "active install transaction keeps live maintenance status")
        assert(manager.transactionDisplay(for: otherBLE) == nil,
               "another connected device never displays device-a's active transaction")

        // Reconnect synchronously, before the maintenance task can sample the outage.

        // 3. Reconnect device-a in maintenance mode; offer stays cleared while active display continues.
        packets.removeAll()
        maintenanceDSTSReply = maintenanceReady
        connectDeviceA()
        manager.selectStorageMigrationDevice("device-a")
        await waitUntil({ packets.contains("DTRNenter|firmware") }, "enter firmware transfer")
        maintenanceDSTSReply = nil
        assert(manager.latestManifest == nil && manager.offeredManifest(for: ble) == nil,
               "offer remains expired after maintenance reconnect")
        let reconnectedActive = manager.transactionDisplay(for: ble)
        assertEqual(reconnectedActive?.kind, .active,
                    "active transaction stays visible after maintenance reconnect")
        assertEqual(reconnectedActive?.deviceID, "device-a",
                    "reconnected active transaction belongs to device-a")

        // 4. Fail post-prepare: errorMessage is cleared to nil, offer stays nil, unresolved status stays visible.
        status(enterRejection)
        await waitUntil({ !manager.isBusy }, "post-prepare failure completion")
        assert(manager.latestManifest == nil && manager.offeredManifest(for: ble) == nil,
               "post-prepare failure leaves no stale install offer")
        assert(manager.errorMessage == nil,
               "post-prepare remote failure keeps errorMessage nil while unresolved")
        let unresolvedConnected = manager.transactionDisplay(for: ble)
        assertEqual(unresolvedConnected?.kind, .pending,
                    "unresolved post-prepare transaction stays surfaced for device-a")
        assertEqual(unresolvedConnected?.isBusy, false,
                    "unresolved post-prepare transaction is no longer busy")
        assertEqual(unresolvedConnected?.deviceID, "device-a",
                    "unresolved post-prepare transaction stays bound to device-a")
        assertEqual(unresolvedConnected?.versionSummary, "0.4.0 (87)",
                    "unresolved post-prepare transaction retains version summary")
        assertEqual(unresolvedConnected?.statusMessage, "firmware update status unresolved",
                    "unresolved post-prepare transaction surfaces unresolved status")

        // Disconnecting right after failure still keeps device-a's unresolved status visible.
        ble.clearConnectionStateForTesting()
        manager.selectStorageMigrationDevice(nil)
        assertEqual(manager.transactionDisplay(for: ble)?.kind, .pending,
                    "unresolved transaction stays visible immediately after disconnect")

        // 5. Switching to device-b must never display device-a's pending status.
        manager.selectStorageMigrationDevice("device-b")
        assert(manager.transactionDisplay(for: otherBLE) == nil,
               "device-b never displays device-a's pending transaction")
        manager.reconcilePendingUpdate(bleManager: otherBLE)
        assert(manager.transactionDisplay(for: otherBLE) == nil,
               "reconciling on device-b never surfaces device-a's pending transaction")
        manager.checkForUpdate(bleManager: otherBLE)
        await waitUntil({ manager.latestManifest?.build == 87 && !manager.isBusy }, "device-b offer")
        assertEqual(manager.offeredManifest(for: otherBLE)?.build, 87,
                    "device-b can receive its own offer while device-a has a pending update")
        assert(manager.transactionDisplay(for: otherBLE) == nil,
               "device-b still displays no transaction for device-a")

        // Disconnecting device-b invalidates device-b's offer without surfacing device-a's status.
        otherBLE.clearConnectionStateForTesting()
        manager.selectStorageMigrationDevice(nil)
        assert(manager.offeredManifest(for: otherBLE) == nil,
               "disconnecting device-b invalidates device-b's offer")
        assert(manager.transactionDisplay(for: otherBLE) == nil,
               "disconnecting device-b does not flash device-a's unrelated pending update")

        // 6. Reconnecting device-a restores its unresolved status (never device-b's status) and reconciles cleanly.
        connectDeviceA()
        manager.selectStorageMigrationDevice("device-a")
        assertEqual(manager.transactionDisplay(for: ble)?.statusMessage,
                    "firmware update status unresolved",
                    "reconnecting device-a shows device-a's pending status instead of device-b's offer status")
        status(maintenanceReady)
        manager.reconcilePendingUpdate(bleManager: ble)
        assertEqual(manager.transactionDisplay(for: ble)?.statusMessage,
                    "firmware update awaiting completion",
                    "correlated maintenance reconciliation updates device-a's displayed transaction status")
        status(idleNormal)
        manager.reconcilePendingUpdate(bleManager: ble)
        assert(manager.transactionDisplay(for: ble) == nil,
               "idle normal reconciliation resolves the pending transaction and clears transaction display")

        // 7. Error display is device-bound and never leaks across devices.
        connectDeviceB()
        failManifest = true
        manager.checkForUpdate(bleManager: ble)
        await waitUntil({ manager.errorMessage != nil && !manager.isBusy }, "device-a check error")
        assert(manager.errorMessage(for: ble) != nil,
               "device-a displays its own check error")
        assert(manager.errorMessage(for: otherBLE) == nil,
               "device-b never displays device-a's check error")
        manager.selectStorageMigrationDevice("device-b")
        assert(manager.errorMessage == nil && manager.errorMessage(for: otherBLE) == nil,
               "selecting device-b clears device-a's error")

        // 8. MainFirmwareUpdateSection uses shared device-scoped presentation separated from offer authorization.
        let settingsSource = try? String(
            contentsOf: URL(fileURLWithPath: "ios-app/BikeComputer/BikeComputer/Views/SettingsView.swift"),
            encoding: .utf8
        )
        assert(
            settingsSource?.contains("manager.sectionPresentation(\n            for: bleManager,\n            prompt: prompt\n        )") == true &&
                settingsSource?.contains("case .transaction(let transaction):") == true &&
                settingsSource?.contains("case .offer(let manifest):") == true &&
                settingsSource?.contains("presentation.showsPromptContent") == true &&
                settingsSource?.contains("Check Device Status") == true,
            "MainFirmwareUpdateSection and NavigationFirmwareUpdateView share device-scoped presentation"
        )
    }

    @MainActor
    static func testFirmwareNavigationPromptAndSectionPresentation() async {
        let suite = "firmware-prompt-presentation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FirmwarePausedDownloadProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            FirmwarePausedDownloadProtocol.onStart = nil
        }

        let manager = FirmwareUpdateManager(
            defaults: defaults, session: session,
            operationCoordinator: DeviceOperationCoordinator(defaults: defaults)
        )
        let image = Data("abc".utf8)
        let manifest = FirmwareReleaseManifest(
            schemaVersion: 1,
            target: "WAVESHARE_AMOLED_175",
            version: "0.4.0",
            build: 87,
            gitSha: String(repeating: "a", count: 40),
            size: image.count,
            sha256: FirmwareUpdateManager.sha256Hex(image),
            url: URL(string: "https://firmware.invalid/image.bin")!,
            minUpdaterProtocol: 1,
            signature: nil
        )
        let dualManifest = FirmwareReleaseManifest(
            schemaVersion: 1,
            target: "WAVESHARE_AMOLED_175",
            version: "0.5.0",
            build: 130,
            gitSha: String(repeating: "d", count: 40),
            size: 3_200_000,
            sha256: String(repeating: "f", count: 64),
            url: URL(string: "https://firmware.invalid/130.bin")!,
            minUpdaterProtocol: 1,
            signature: nil
        )
        let key = P256.Signing.PrivateKey()
        manager.manifestPublicKeyForTesting = key.publicKey.x963Representation.base64EncodedString()
        manager.manifestBaseURLString = "https://firmware.invalid"
        let offer = signedOffer(manifest, key: key)
        let dualOffer = signedOffer(dualManifest, key: key)

        let cap2WithoutDeviceLanguage = Data(DeviceBLEProtocol.deviceCapabilitiesV2Prefix.utf8) + Data([1, 0, 0, 0, 0])
        let bleA = BLEManager()
        let bleB = BLEManager()
        var packetsA: [String] = []
        var packetsB: [String] = []
        var dstsReplyA: String?

        func status(_ json: String, on target: BLEManager) {
            _ = target.handleDeviceTransferStatusNotification(
                Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8) + Data(json.utf8)
            )
        }

        let endpointA = NavigationWriteEndpoint(maximumWriteLength: 96, canSend: { true }, write: { packet in
            let text = String(decoding: packet, as: UTF8.self)
            packetsA.append(text)
            if text == "DSTS", let reply = dstsReplyA {
                Task { @MainActor in status(reply, on: bleA) }
            } else if text == "DTRNexit" {
                Task { @MainActor in status(#"{"configured":true,"enabled":false,"mode":""}"#, on: bleA) }
            }
        })
        let endpointB = NavigationWriteEndpoint(maximumWriteLength: 96, canSend: { true }, write: { packet in
            packetsB.append(String(decoding: packet, as: UTF8.self))
        })

        let idleNormal = #"{"enabled":false,"mode":"","capabilities":{"firmwareMaintenanceV1":true},"maintenance":{"supported":true,"active":false,"stage":"normal","correlation":0},"bootCheckpoint":{"normalReady":true,"maintenance":false},"firmware":{"status":"idle","target":"WAVESHARE_AMOLED_175","version":"0.3.0","build":1,"gitSha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","otaEligible":true,"eligibilityCode":"eligible"}}"#
        let ineligible = #"{"enabled":false,"mode":"","capabilities":{"firmwareMaintenanceV1":true},"maintenance":{"supported":true,"active":false,"stage":"normal","correlation":0},"bootCheckpoint":{"normalReady":true,"maintenance":false},"firmware":{"status":"idle","target":"WAVESHARE_AMOLED_175","version":"0.3.0","build":1,"gitSha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","otaEligible":false,"eligibilityCode":"inactive_ota_partition_missing"}}"#
        let migrationStatus = #"{"enabled":false,"mode":"","capabilities":{"firmwareMaintenanceV1":true},"maintenance":{"supported":true,"active":false,"stage":"normal","correlation":0},"bootCheckpoint":{"normalReady":true,"maintenance":false},"storage":{"backend":"legacy_spi_migration","powerCycleRequired":true},"firmware":{"status":"idle","target":"WAVESHARE_AMOLED_175","version":"0.3.0","build":1,"gitSha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","otaEligible":true,"eligibilityCode":"eligible"}}"#
        let rebootPending = #"{"enabled":false,"mode":"","capabilities":{"firmwareMaintenanceV1":true},"maintenance":{"supported":true,"active":false,"stage":"reboot_pending","correlation":77},"firmware":{"otaEligible":true,"eligibilityCode":"eligible"}}"#
        let maintenanceReady = #"{"enabled":false,"mode":"","capabilities":{"firmwareMaintenanceV1":true},"maintenance":{"supported":true,"active":true,"stage":"awaiting_authentication","correlation":77},"bootCheckpoint":{"schemaVersion":1,"normalReady":false,"maintenance":true,"bootSequence":10,"bootFingerprint":5678},"firmware":{"status":"idle","target":"WAVESHARE_AMOLED_175","version":"0.3.0","build":1,"gitSha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","otaEligible":true,"eligibilityCode":"eligible"}}"#
        let enterRejection = #"{"enabled":false,"mode":"","maintenance":{"supported":true,"active":true,"stage":"awaiting_authentication","correlation":77},"lastError":{"code":"fixture_transfer_rejected","message":"fixture transfer rejection","sequence":2}}"#

        func connectA(build: Int = 1) {
            bleA.setConnectedDeviceIDForTesting("device-a")
            bleA.isConnected = true
            bleA.isNavigationReady = true
            bleA.installNavigationWriteEndpoint(endpointA)
            _ = bleA.handleDeviceCapabilitiesNotification(cap2WithoutDeviceLanguage)
            status(idleNormal, on: bleA)
            bleA.firmwareTarget = manifest.target
            bleA.firmwareVersion = "0.3.0"
            bleA.firmwareBuild = build
            bleA.firmwareGitSha = String(repeating: "b", count: 40)
        }
        func connectB(build: Int = 1) {
            bleB.setConnectedDeviceIDForTesting("device-b")
            bleB.isConnected = true
            bleB.isNavigationReady = true
            bleB.installNavigationWriteEndpoint(endpointB)
            _ = bleB.handleDeviceCapabilitiesNotification(cap2WithoutDeviceLanguage)
            status(idleNormal, on: bleB)
            bleB.firmwareTarget = manifest.target
            bleB.firmwareVersion = "0.3.0"
            bleB.firmwareBuild = build
            bleB.firmwareGitSha = String(repeating: "c", count: 40)
        }

        connectA()
        connectB()
        let promptA = NavigationFirmwarePrompt(
            deviceID: "device-a",
            navigating: true,
            ready: true,
            receivedCapabilities: true,
            supportsDeviceLanguage: false
        )!
        let promptB = NavigationFirmwarePrompt(
            deviceID: "device-b",
            navigating: true,
            ready: true,
            receivedCapabilities: true,
            supportsDeviceLanguage: false
        )!

        var manifestFetchCount = 0
        var failManifest = false
        var pauseManifest = false
        var pausedManifestRequest: FirmwarePausedDownloadProtocol?
        var pausedDownload: FirmwarePausedDownloadProtocol?
        FirmwarePausedDownloadProtocol.onStart = { request in
            Task { @MainActor in
                let path = request.request.url!.path
                if path.hasSuffix("/manifest.json") {
                    manifestFetchCount += 1
                    if pauseManifest {
                        pausedManifestRequest = request
                        return
                    }
                    if path.contains("/dual4m/") {
                        request.complete(with: failManifest ? Data("invalid".utf8) : dualOffer)
                    } else {
                        request.complete(with: failManifest ? Data("invalid".utf8) : offer)
                    }
                    return
                }
                pausedDownload = request
            }
        }

        func waitUntil(_ condition: () -> Bool, _ label: String) async {
            for _ in 0..<400 where !condition() {
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            assert(condition(), "firmware prompt/presentation fixture reached \(label)")
        }

        // INT-001: Storage migration notice must not suppress actionable errors, retry, or Forget.
        manager.selectStorageMigrationDevice("device-a")
        status(migrationStatus, on: bleA)
        manager.reconcileStorageMigrationStatus(bleManager: bleA)
        assertEqual(manager.storageMigrationNotice(for: bleA)?.deviceID, "device-a",
                    "storage migration notice is active for device-a")
        // With no offer and no error, migration notice suppresses the empty prompt fallback.
        let migrationOnlyPrompt = manager.sectionPresentation(for: bleA, prompt: promptA)
        assert(migrationOnlyPrompt.storageMigrationNotice != nil, "prompt surfaces storage migration notice")
        assertEqual(migrationOnlyPrompt.primaryContent, .none,
                    "migration notice without error or offer does not add a redundant fallback section")

        // Fetch an offer while migration notice is present, then fail eligibility during install.
        manager.checkForUpdate(bleManager: bleA)
        await waitUntil({ manager.offeredManifest(for: bleA)?.build == 87 && !manager.isBusy }, "offer with migration")
        let offerWithMigration = manager.sectionPresentation(for: bleA, prompt: promptA)
        assert(offerWithMigration.storageMigrationNotice != nil, "offer keeps storage migration notice visible")
        if case .offer(let offered) = offerWithMigration.primaryContent {
            assertEqual(offered.build, 87, "offer renders while storage migration is active")
        } else {
            assert(false, "expected offer presentation while storage migration is active")
        }

        dstsReplyA = ineligible
        manager.installLatest(bleManager: bleA, prompt: promptA)
        await waitUntil({ !manager.isBusy && manager.errorMessage(for: bleA) != nil }, "eligibility failure with migration")
        dstsReplyA = nil
        assert(manager.offeredManifest(for: bleA) == nil, "eligibility failure clears the offer")
        assert(manager.storageMigrationNotice(for: bleA) != nil, "eligibility failure preserves storage migration notice")
        // Also persist an unrelated pending update on device-b to confirm Forget stays reachable.
        let deviceBPending = PendingFirmwareUpdate(
            target: manifest.target,
            version: "0.4.0",
            build: 87,
            gitSha: manifest.gitSha,
            startedAt: Date(),
            status: "firmware update status unresolved",
            deviceID: "device-b",
            maintenanceCorrelation: 55,
            transactionStage: .unresolved
        )
        defaults.set(try! JSONEncoder().encode(deviceBPending), forKey: "firmware.pendingUpdate")
        for prompt: NavigationFirmwarePrompt? in [nil, promptA] {
            let presentation = manager.sectionPresentation(for: bleA, prompt: prompt)
            assert(presentation.storageMigrationNotice != nil,
                   "INT-001 keeps storage migration notice visible (prompt=\(prompt != nil))")
            assert(presentation.errorMessage != nil,
                   "INT-001 keeps actionable error visible alongside storage migration notice")
            assertEqual(presentation.primaryContent, .checkFallback(statusMessage: nil, isBusy: false),
                        "INT-001 keeps retry fallback mounted alongside storage migration notice")
            assert(presentation.canForgetPendingUpdate,
                   "INT-001 keeps Forget action reachable alongside storage migration notice")
        }
        // Clean up device-a migration notice and device-b pending record.
        defaults.removeObject(forKey: "firmware.pendingUpdate")
        status(#"{"enabled":false,"mode":"","storage":{"backend":"sdmmc","powerCycleRequired":false}}"#, on: bleA)
        manager.reconcileStorageMigrationStatus(bleManager: bleA)
        assert(manager.storageMigrationNotice == nil, "native sdmmc clears device-a migration notice")

        // INT-001 (layout migration): layoutMigrationNotice with no error hides empty prompt fallback,
        // while an actionable error alongside layoutMigrationNotice still renders retry and Forget.
        let legacySlotStatus = #"{"enabled":false,"mode":"","capabilities":{"firmwareMaintenanceV1":true},"maintenance":{"supported":true,"active":false,"stage":"normal","correlation":0},"bootCheckpoint":{"normalReady":true,"maintenance":false},"firmware":{"status":"idle","target":"WAVESHARE_AMOLED_175","version":"0.4.0","build":87,"gitSha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","otaEligible":true,"eligibilityCode":"eligible","maxImageBytes":3145728}}"#
        status(legacySlotStatus, on: bleA)
        manager.checkForUpdate(bleManager: bleA)
        await waitUntil({ !manager.isBusy && manager.layoutMigrationNotice(for: bleA)?.build == 130 }, "layout migration notice")
        let layoutOnlyPrompt = manager.sectionPresentation(for: bleA, prompt: promptA)
        assertEqual(layoutOnlyPrompt.layoutMigrationNotice?.build, 130, "prompt surfaces layout migration notice")
        assertEqual(layoutOnlyPrompt.primaryContent, .none,
                    "layout migration notice without error or newer offer does not add a redundant fallback section")
        // Trigger unfinishedUpdateOnAnotherBicino before clearOffer so layoutMigrationNotice stays active with an error.
        defaults.set(try! JSONEncoder().encode(deviceBPending), forKey: "firmware.pendingUpdate")
        manager.installLatest(bleManager: bleA, prompt: promptA)
        await waitUntil({ !manager.isBusy && manager.errorMessage(for: bleA) != nil }, "error alongside layout migration")
        for prompt: NavigationFirmwarePrompt? in [nil, promptA] {
            let presentation = manager.sectionPresentation(for: bleA, prompt: prompt)
            assertEqual(presentation.layoutMigrationNotice?.build, 130,
                        "INT-001 keeps layout migration notice visible alongside error")
            assert(presentation.errorMessage != nil,
                   "INT-001 surfaces error alongside layout migration notice")
            assertEqual(presentation.primaryContent, .checkFallback(statusMessage: nil, isBusy: false),
                        "INT-001 keeps retry fallback mounted alongside layout migration notice")
            assert(presentation.canForgetPendingUpdate,
                   "INT-001 keeps Forget reachable alongside layout migration notice")
        }
        defaults.removeObject(forKey: "firmware.pendingUpdate")
        connectA(build: 1)

        // INT-003: reviewUpdate checks bound offeredManifest(for:) rather than unbound latestManifest,
        // and skips checking while a pending transaction is active.
        manifestFetchCount = 0
        manager.checkForUpdate(bleManager: bleA)
        await waitUntil({ manager.offeredManifest(for: bleA)?.build == 87 && !manager.isBusy }, "bound offer before reconnect")
        assertEqual(manifestFetchCount, 1, "initial bound offer fetched once")
        assert(promptA.reviewUpdate(on: bleA, using: manager), "reviewUpdate opens sheet for bound offer")
        try? await Task.sleep(nanoseconds: 50_000_000)
        assertEqual(manifestFetchCount, 1, "reviewUpdate does not refetch when a newer bound offer already exists")

        // Same device reconnects at a new transferConnectionEpoch without selectStorageMigrationDevice(nil):
        // latestManifest stays non-nil, while offeredManifest(for:) becomes nil.
        let oldEpoch = bleA.transferConnectionEpoch
        bleA.clearConnectionStateForTesting()
        connectA(build: 1)
        assert(bleA.transferConnectionEpoch != oldEpoch, "reconnect advances transferConnectionEpoch")
        assert(manager.latestManifest != nil && manager.offeredManifest(for: bleA) == nil,
               "reconnected device has stale latestManifest but nil offeredManifest")
        assert(promptA.reviewUpdate(on: bleA, using: manager), "reviewUpdate opens sheet on new epoch")
        await waitUntil({ manifestFetchCount == 2 && manager.offeredManifest(for: bleA)?.build == 87 && !manager.isBusy },
                        "INT-003 refresh on new epoch")

        // Slot capacity changes in place: latestManifest stays non-nil, offeredManifest becomes nil.
        status(#"{"enabled":false,"mode":"","firmware":{"otaEligible":true,"maxImageBytes":4194304}}"#, on: bleA)
        assert(manager.latestManifest != nil && manager.offeredManifest(for: bleA) == nil,
               "slot capacity change invalidates bound offeredManifest")
        assert(promptA.reviewUpdate(on: bleA, using: manager), "reviewUpdate opens sheet after slot change")
        await waitUntil({ manifestFetchCount >= 3 && !manager.isBusy }, "INT-003 refresh on slot change")
        status(idleNormal, on: bleA)
        manager.checkForUpdate(bleManager: bleA)
        await waitUntil({ manager.offeredManifest(for: bleA)?.build == 87 && !manager.isBusy }, "fresh offer for install")

        // INT-002 + action guards: NavigationFirmwareUpdateView stays mounted across maintenance reboots
        // and guards all actions for disconnect and wrong-device even when viewing pending.
        dstsReplyA = idleNormal
        packetsA.removeAll()
        manager.installLatest(bleManager: bleA, prompt: promptA)
        await waitUntil({ pausedDownload != nil }, "download started for INT-002")
        pausedDownload!.complete(with: image)
        await waitUntil({ packetsA.contains("DTRNprepare|firmware") }, "prepare sent for INT-002")
        status(rebootPending, on: bleA)
        await waitUntil({ manager.statusMessage == "waiting for firmware maintenance" }, "maintenance reboot wait")

        bleA.clearConnectionStateForTesting()
        manager.selectStorageMigrationDevice(nil)
        assert(!promptA.isConnected(to: bleA.connectedDeviceID, ready: bleA.isNavigationReady),
               "device-a is disconnected during maintenance reboot")
        let rebootPresentation = manager.sectionPresentation(for: bleA, prompt: promptA)
        assert(rebootPresentation.showsPromptContent,
               "INT-002 keeps MainFirmwareUpdateSection mounted across maintenance reboot disconnect")
        if case .transaction(let active) = rebootPresentation.primaryContent {
            assertEqual(active.kind, .active, "INT-002 shows active transaction across reboot")
            assertEqual(active.deviceID, "device-a", "INT-002 transaction stays bound to device-a")
            assert(active.isBusy, "INT-002 active transaction stays busy")
        } else {
            assert(false, "INT-002 expected active transaction presentation during maintenance reboot")
        }
        assert(!rebootPresentation.canPerformDeviceAction,
               "disconnected active transaction disables device actions")

        // Reconnect in maintenance mode and fail post-prepare to enter pending state.
        // Reconnect synchronously, before the maintenance task can sample the outage.
        packetsA.removeAll()
        dstsReplyA = maintenanceReady
        connectA(build: 1)
        manager.selectStorageMigrationDevice("device-a")
        await waitUntil({ packetsA.contains("DTRNenter|firmware") }, "enter firmware transfer")
        dstsReplyA = nil
        status(enterRejection, on: bleA)
        await waitUntil({ !manager.isBusy }, "post-prepare failure leaves pending transaction")

        // INT-003 (pending): reviewUpdate must not trigger checkForUpdate during a pending transaction.
        let fetchesBeforePendingReview = manifestFetchCount
        assert(promptA.reviewUpdate(on: bleA, using: manager), "reviewUpdate opens sheet for pending transaction")
        try? await Task.sleep(nanoseconds: 50_000_000)
        assertEqual(manifestFetchCount, fetchesBeforePendingReview,
                    "INT-003 skips checkForUpdate while a pending transaction is displayed")

        // Disconnect while viewing pending: stays mounted, but all actions are guarded.
        bleA.clearConnectionStateForTesting()
        manager.selectStorageMigrationDevice(nil)
        let pendingDisconnected = manager.sectionPresentation(for: bleA, prompt: promptA)
        assert(pendingDisconnected.showsPromptContent,
               "INT-002 keeps pending transaction mounted for prompt device across disconnect")
        if case .transaction(let pendingDisplay) = pendingDisconnected.primaryContent {
            assertEqual(pendingDisplay.kind, .pending, "pending display remains visible when disconnected")
            assertEqual(pendingDisplay.deviceID, "device-a", "pending display remains bound to device-a")
        } else {
            assert(false, "expected pending transaction presentation when disconnected")
        }
        assert(!pendingDisconnected.canPerformDeviceAction && !pendingDisconnected.canForgetPendingUpdate,
               "disconnected pending view disables device actions and Forget")
        packetsA.removeAll()
        let fetchesBeforeGuardedActions = manifestFetchCount
        manager.refreshDeviceFirmwareStatus(bleManager: bleA, refreshOfferIfResolved: true, prompt: promptA)
        manager.checkForUpdate(bleManager: bleA, prompt: promptA)
        manager.installLatest(bleManager: bleA, prompt: promptA)
        manager.forgetPendingUpdate(bleManager: bleA, prompt: promptA)
        try? await Task.sleep(nanoseconds: 50_000_000)
        assert(packetsA.isEmpty && manifestFetchCount == fetchesBeforeGuardedActions,
               "disconnected prompt actions send no BLE packets or manifest requests")
        assert(defaults.data(forKey: "firmware.pendingUpdate") != nil,
               "disconnected Forget guard preserves pending record")

        // Wrong-device guard: device-b connected while viewing promptA must hide promptA content and block all actions.
        packetsB.removeAll()
        let wrongDevicePresentation = manager.sectionPresentation(for: bleB, prompt: promptA)
        assert(!wrongDevicePresentation.showsPromptContent,
               "wrong device replaces promptA content with Reconnect Bicino")
        assert(!wrongDevicePresentation.canPerformDeviceAction && !wrongDevicePresentation.canForgetPendingUpdate,
               "wrong device disables all promptA actions including Forget")
        assert(!promptA.reviewUpdate(on: bleB, using: manager),
               "reviewUpdate refuses wrong device")
        manager.refreshDeviceFirmwareStatus(bleManager: bleB, refreshOfferIfResolved: true, prompt: promptA)
        manager.checkForUpdate(bleManager: bleB, prompt: promptA)
        manager.installLatest(bleManager: bleB, prompt: promptA)
        manager.forgetPendingUpdate(bleManager: bleB, prompt: promptA)
        try? await Task.sleep(nanoseconds: 50_000_000)
        assert(packetsB.isEmpty && manifestFetchCount == fetchesBeforeGuardedActions,
               "wrong-device prompt actions send no BLE packets or manifest requests")
        assert(defaults.data(forKey: "firmware.pendingUpdate") != nil,
               "wrong-device Forget guard preserves pending record")

        // INT-004: Device A's pending update, failed check, and busy check must never leak status, error,
        // or busy spinner onto Device B's prompt fallback.
        manager.selectStorageMigrationDevice("device-b")
        manager.reconcilePendingUpdate(bleManager: bleB)
        assert(manager.statusMessage(for: bleB) == nil,
               "INT-004 device-a pending reconciliation never leaks status to device-b")
        let deviceBPromptAfterReconcile = manager.sectionPresentation(for: bleB, prompt: promptB)
        assertEqual(deviceBPromptAfterReconcile.errorMessage, nil,
                    "INT-004 device-b has no leaked error after device-a pending reconciliation")
        assertEqual(deviceBPromptAfterReconcile.primaryContent,
                    .checkFallback(statusMessage: nil, isBusy: false),
                    "INT-004 device-b fallback never renders device-a unresolved status")

        // Automatic check on device-b runs reconcilePendingUpdate in defer; device-a's pending record
        // must not overwrite or leak unresolved status onto device-b.
        connectB(build: 87)
        let fetchesBeforeAutoCheckB = manifestFetchCount
        manager.checkForUpdateAutomatically(bleManager: bleB)
        await waitUntil({ manifestFetchCount > fetchesBeforeAutoCheckB && !manager.isBusy }, "auto-check on device-b")
        let deviceBPromptAfterAutoCheck = manager.sectionPresentation(for: bleB, prompt: promptB)
        if case .checkFallback(let statusText, let busy) = deviceBPromptAfterAutoCheck.primaryContent {
            assert(statusText != "firmware update status unresolved" && !busy,
                   "INT-004 auto-check defer reconciliation never leaks device-a unresolved status onto device-b")
        } else {
            assert(false, "expected checkFallback on current device-b")
        }
        connectB(build: 1)

        // Clear device-a pending record so we can test cross-device busy spinner and failed check isolation.
        defaults.removeObject(forKey: "firmware.pendingUpdate")
        connectA(build: 1)
        manager.selectStorageMigrationDevice("device-a")
        pauseManifest = true
        pausedManifestRequest = nil
        manager.checkForUpdate(bleManager: bleA, prompt: promptA)
        await waitUntil({ pausedManifestRequest != nil && manager.isBusy }, "paused device-a check")
        assert(manager.isBusy(for: bleA) && !manager.isBusy(for: bleB),
               "INT-004 busy state is scoped to the checking device")
        assertEqual(manager.sectionPresentation(for: bleA, prompt: promptA).primaryContent,
                    .checkFallback(statusMessage: "checking firmware manifest", isBusy: true),
                    "device-a shows its own checking status and spinner")
        assertEqual(manager.sectionPresentation(for: bleB, prompt: promptB).primaryContent,
                    .checkFallback(statusMessage: nil, isBusy: false),
                    "INT-004 device-b never shows device-a's checking status or busy spinner")

        // Fail device-a's manifest check and confirm neither error nor statusMessage leaks onto device-b.
        pauseManifest = false
        failManifest = true
        pausedManifestRequest!.complete(with: Data("invalid".utf8))
        await waitUntil({ !manager.isBusy && manager.errorMessage(for: bleA) != nil }, "device-a failed check")
        assert(manager.statusMessage(for: bleB) == nil && manager.errorMessage(for: bleB) == nil,
               "INT-004 device-a check failure never leaks status or error to device-b before selection")
        assertEqual(manager.sectionPresentation(for: bleB, prompt: promptB).primaryContent,
                    .checkFallback(statusMessage: nil, isBusy: false),
                    "INT-004 device-b prompt fallback stays clean when device-a check fails")
        manager.selectStorageMigrationDevice("device-b")
        assert(manager.statusMessage.isEmpty && manager.errorMessage == nil,
               "INT-004 selecting device-b clears stale device-a statusMessage and errorMessage")

        // Unbound pending record: visible when promptA is connected & ready, hidden and protected on disconnect/wrong device.
        let unboundPending = PendingFirmwareUpdate(
            target: manifest.target,
            version: "0.4.0",
            build: 87,
            gitSha: manifest.gitSha,
            startedAt: Date(),
            status: "firmware update status unresolved",
            deviceID: nil,
            maintenanceCorrelation: nil,
            transactionStage: .unresolved
        )
        defaults.set(try! JSONEncoder().encode(unboundPending), forKey: "firmware.pendingUpdate")
        let unboundManager = FirmwareUpdateManager(defaults: defaults, session: session)
        let unboundConnected = unboundManager.sectionPresentation(for: bleA, prompt: promptA)
        assert(unboundConnected.showsPromptContent && unboundConnected.canForgetPendingUpdate,
               "connected prompt device can inspect and forget an unbound pending record")
        bleA.clearConnectionStateForTesting()
        assert(!unboundManager.sectionPresentation(for: bleA, prompt: promptA).showsPromptContent,
               "unbound pending record does not keep a disconnected prompt mounted")
        unboundManager.forgetPendingUpdate(bleManager: bleA, prompt: promptA)
        unboundManager.forgetPendingUpdate(bleManager: bleB, prompt: promptA)
        assert(defaults.data(forKey: "firmware.pendingUpdate") != nil,
               "disconnect and wrong-device guards protect unbound pending record from Forget")
    }

    @MainActor
    static func testFirmwareLocalPreparationRecovery() {
        let suite = "firmware-local-recovery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let ble = BLEManager()
        ble.setConnectedDeviceIDForTesting("device-b")
        ble.isNavigationReady = true
        ble.firmwareTarget = "WAVESHARE_AMOLED_175"
        ble.firmwareVersion = "0.3.0"
        ble.firmwareBuild = 1
        ble.firmwareGitSha = String(repeating: "a", count: 40)
        ble.setFirmwareBootCheckpointForTesting(normalReady: true)
        for deviceID: String? in [nil, "device-a"] {
            for stage: FirmwareUpdateTransactionStage in [.downloading, .imageVerified, .maintenanceRequested, .finalizing] {
                let pending = PendingFirmwareUpdate(target: ble.firmwareTarget, version: "0.4.0", build: 87,
                    gitSha: String(repeating: "b", count: 40), startedAt: Date(), status: "interrupted",
                    deviceID: deviceID, transactionStage: stage)
                defaults.set(try! JSONEncoder().encode(pending), forKey: "firmware.pendingUpdate")
                let restored = FirmwareUpdateManager(defaults: defaults)
                restored.reconcilePendingUpdate(bleManager: ble)
                let local = stage == .downloading || stage == .imageVerified
                assertEqual(defaults.data(forKey: "firmware.pendingUpdate") == nil, local,
                            "only a known local preparation is cleared on relaunch: \(stage)")
                assertEqual(restored.statusMessage,
                            local ? "firmware update cancelled" : "firmware update status unresolved",
                            "relaunch keeps remote uncertainty distinct from an unstarted install")
            }
        }
        for receipt in [false, true] {
            let contradictory = PendingFirmwareUpdate(target: ble.firmwareTarget, version: "0.4.0", build: 87,
                gitSha: String(repeating: "b", count: 40), startedAt: Date(), status: "interrupted",
                deviceID: "device-a", maintenanceCorrelation: receipt ? nil : 42,
                transactionStage: .downloading, requiresOperationReceipt: receipt)
            defaults.set(try! JSONEncoder().encode(contradictory), forKey: "firmware.pendingUpdate")
            FirmwareUpdateManager(defaults: defaults).reconcilePendingUpdate(bleManager: ble)
            assert(defaults.data(forKey: "firmware.pendingUpdate") != nil,
                   "remote operation evidence prevents discarding a contradictory local stage")
        }
    }

    @MainActor
    static func testFirmwareStalePendingRecordRecovery() async {
        let suite = "firmware-stale-pending.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "firmware.pendingUpdate"
        // The record seen on a real phone: written before records named their
        // board, by an interrupted 0.3.4 (96) update.
        let legacy = PendingFirmwareUpdate(target: "WAVESHARE_AMOLED_175", version: "0.3.4", build: 96,
            gitSha: String(repeating: "c", count: 40), startedAt: Date(timeIntervalSince1970: 1_790_000_000),
            status: "firmware update status unresolved", transactionStage: .unresolved)
        func board(build: Int, target: String = "WAVESHARE_AMOLED_175",
                   device: String = "device-b", maintenance: Bool = false) -> BLEManager {
            let ble = BLEManager()
            ble.setConnectedDeviceIDForTesting(device)
            ble.isNavigationReady = true
            ble.firmwareTarget = target
            ble.firmwareVersion = "0.3.6"
            ble.firmwareBuild = build
            ble.firmwareGitSha = String(repeating: "a", count: 40)
            ble.setFirmwareBootCheckpointForTesting(normalReady: !maintenance, maintenance: maintenance)
            return ble
        }
        func store(_ pending: PendingFirmwareUpdate) -> Data {
            let data = try! JSONEncoder().encode(pending)
            defaults.set(data, forKey: key)
            return data
        }

        // A strictly newer build of the same target in normal mode retires it.
        _ = store(legacy)
        let retiring = FirmwareUpdateManager(defaults: defaults)
        retiring.reconcilePendingUpdate(bleManager: board(build: 110))
        assert(defaults.data(forKey: key) == nil, "a superseded unbound record is retired")
        assertEqual(retiring.statusMessage, "earlier unfinished firmware update cleared",
                    "the rider sees that the earlier record was cleared")

        // The connected board's own record, left behind when the board was
        // recovered to a newer build (for example over USB), retires the same
        // way; a receipt-bearing one keeps its result for acknowledgement.
        var bound = legacy; bound.deviceID = "device-b"
        var boundReceipt = bound
        boundReceipt.requiresOperationReceipt = true
        boundReceipt.operationID = String(repeating: "a", count: 32)
        boundReceipt.imageSHA256 = String(repeating: "b", count: 64)
        for (pending, retains) in [(bound, false), (boundReceipt, true)] {
            defaults.removeObject(forKey: "firmware.retainedResult")
            _ = store(pending)
            FirmwareUpdateManager(defaults: defaults).reconcilePendingUpdate(bleManager: board(build: 110))
            assert(defaults.data(forKey: key) == nil, "a superseded record of the connected board is retired")
            assertEqual(defaults.data(forKey: "firmware.retainedResult") != nil, retains,
                        "only a receipt-bearing result stays retained for device acknowledgement")
        }

        // Anything short of that proof keeps the record.
        var withReceipt = legacy; withReceipt.requiresOperationReceipt = true
        var withCorrelation = legacy; withCorrelation.maintenanceCorrelation = 9
        var otherBoard = legacy; otherBoard.deviceID = "device-a"
        let kept: [(PendingFirmwareUpdate, BLEManager, String)] = [
            (legacy, board(build: 96), "same build"),
            (legacy, board(build: 90), "older build"),
            (legacy, board(build: 110, target: "WAVESHARE_AMOLED_206"), "other target"),
            (legacy, board(build: 110, maintenance: true), "board in maintenance"),
            (withReceipt, board(build: 110), "unbound receipt has no device to retain it under"),
            (bound, board(build: 96), "connected board's record at the same build"),
            (otherBoard, board(build: 110), "another board's record")
        ]
        for (pending, ble, reason) in kept {
            _ = store(pending)
            FirmwareUpdateManager(defaults: defaults).reconcilePendingUpdate(bleManager: ble)
            assert(defaults.data(forKey: key) != nil, "record kept: \(reason)")
        }
        _ = store(withCorrelation)
        FirmwareUpdateManager(defaults: defaults).reconcilePendingUpdate(bleManager: board(build: 110))
        let correlated = try! JSONDecoder().decode(PendingFirmwareUpdate.self, from: defaults.data(forKey: key)!)
        assertEqual(correlated.transactionStage, .failed,
                    "a legacy unresolved record does not claim confirmed rollback")

        // A refused install names the reason and leaves the record untouched.
        var forOtherBoard = legacy; forOtherBoard.deviceID = "device-a"
        var forThisBoard = legacy; forThisBoard.deviceID = "device-b"
        let refusals: [(PendingFirmwareUpdate, FirmwareUpdateError, Bool)] = [
            (legacy, .unfinishedUpdateWithoutBicino, true),
            (forOtherBoard, .unfinishedUpdateOnAnotherBicino, true),
            (forThisBoard, .unfinishedUpdateOnThisBicino, false)
        ]
        for (pending, expected, forgettable) in refusals {
            let before = store(pending)
            let manager = FirmwareUpdateManager(defaults: defaults)
            let ble = board(build: 90)
            ble.isConnected = true
            manager.installLatest(bleManager: ble)
            for _ in 0..<200 where manager.errorMessage == nil || manager.isBusy {
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            assert(manager.errorMessage != nil && !manager.isBusy,
                   "the refused install finishes: \(expected)")
            assertEqual(manager.errorMessage, expected.errorDescription,
                        "the blocking reason stays visible instead of a silent no-op")
            assertEqual(defaults.data(forKey: key), before, "the earlier record is not rewritten")
            assertEqual(manager.canForgetPendingUpdate(bleManager: ble), forgettable,
                        "only a record that is not this board's can be forgotten")
            manager.forgetPendingUpdate(bleManager: ble)
            assertEqual(defaults.data(forKey: key) == nil, forgettable,
                        "forget drops exactly the forgettable records")
            if forgettable {
                assertEqual(manager.statusMessage, "unfinished firmware update forgotten", "forget reports itself")
                assertEqual(manager.errorMessage, nil, "forget clears the blocking error")
            }
        }

        // Forget needs an idle board, and never takes unbound operation evidence.
        _ = store(forOtherBoard)
        assert(!FirmwareUpdateManager(defaults: defaults)
                   .canForgetPendingUpdate(bleManager: board(build: 90, maintenance: true)),
               "nothing is forgotten while the connected board is in maintenance")
        for evidence in [withReceipt, withCorrelation] {
            var unbound = evidence; unbound.transactionStage = .unresolved
            _ = store(unbound)
            assert(!FirmwareUpdateManager(defaults: defaults).canForgetPendingUpdate(bleManager: board(build: 90)),
                   "an unbound record with operation evidence may describe this board and is not forgettable")
        }

        // A record that no longer blocks installs offers nothing to forget.
        var failed = forOtherBoard; failed.transactionStage = .failed
        _ = store(failed)
        assert(!FirmwareUpdateManager(defaults: defaults).canForgetPendingUpdate(bleManager: board(build: 90)),
               "a failed record does not block, so there is nothing to forget")
    }

    @MainActor
    static func testFirmwarePendingIdentityReconciliation() async {
        let suiteName = "FirmwarePendingIdentity.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        for sha in [FirmwareSourceIdentity.legacySHA, "8a0c9df6db26"] {
            let pending = PendingFirmwareUpdate(target: "WAVESHARE_AMOLED_175", version: "0.3.4", build: 93,
                                                gitSha: sha, startedAt: Date(), status: "device rebooting")
            defaults.set(try! JSONEncoder().encode(pending), forKey: "firmware.pendingUpdate")
            let manager = FirmwareUpdateManager(defaults: defaults) // actual persisted relaunch path
            let ble = BLEManager()
            ble.isNavigationReady = true
            ble.firmwareTarget = pending.target
            ble.firmwareVersion = pending.version
            ble.firmwareBuild = pending.build
            ble.firmwareGitSha = String(repeating: "0", count: 40) // rollback/different image
            ble.setFirmwareBootCheckpointForTesting(normalReady: true)
            manager.refreshDeviceFirmwareStatus(bleManager: ble)
            try? await Task.sleep(nanoseconds: 800_000_000)
            assert(defaults.data(forKey: "firmware.pendingUpdate") != nil, "different running image does not clear pending update")
            ble.firmwareGitSha = FirmwareSourceIdentity.legacySHA
            manager.refreshDeviceFirmwareStatus(bleManager: ble)
            for _ in 0..<100 {
                if defaults.data(forKey: "firmware.pendingUpdate") == nil { break }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            assert(defaults.data(forKey: "firmware.pendingUpdate") == nil,
                   "exact full running identity clears both new and legacy persisted updates")
            assertEqual(manager.statusMessage, "firmware update installed", "relaunch reports verified identity completion")
        }

        let requested = PendingFirmwareUpdate(
            target: "WAVESHARE_AMOLED_175",
            version: "0.4.0",
            build: 100,
            gitSha: String(repeating: "b", count: 40),
            startedAt: Date(),
            status: "restarting in firmware maintenance",
            deviceID: "device-a",
            maintenanceCorrelation: 77,
            transactionStage: .maintenanceReady
        )
        defaults.set(
            try! JSONEncoder().encode(requested),
            forKey: "firmware.pendingUpdate"
        )
        let cancelledManager = FirmwareUpdateManager(defaults: defaults)
        let cancelledBLE = BLEManager()
        cancelledBLE.isNavigationReady = true
        cancelledBLE.setConnectedDeviceIDForTesting("device-a")
        cancelledBLE.firmwareTarget = requested.target
        cancelledBLE.firmwareVersion = "0.3.4"
        cancelledBLE.firmwareBuild = 96
        cancelledBLE.firmwareGitSha = String(repeating: "a", count: 40)
        cancelledBLE.setFirmwareBootCheckpointForTesting(normalReady: true)
        cancelledManager.refreshDeviceFirmwareStatus(bleManager: cancelledBLE)
        try? await Task.sleep(nanoseconds: 800_000_000)
        assertEqual(
            cancelledManager.statusMessage,
            "firmware update cancelled",
            "a pre-commit transaction returning to the old ready image is cancelled"
        )

        var postCommit = requested
        postCommit.status = "device rebooting"
        postCommit.transactionStage = .rebooting
        defaults.set(
            try! JSONEncoder().encode(postCommit),
            forKey: "firmware.pendingUpdate"
        )
        let rollbackManager = FirmwareUpdateManager(defaults: defaults)
        rollbackManager.refreshDeviceFirmwareStatus(bleManager: cancelledBLE)
        try? await Task.sleep(nanoseconds: 800_000_000)
        assertEqual(
            rollbackManager.statusMessage,
            "firmware update rolled back",
            "a post-commit transaction returning to the old ready image is rollback"
        )

        func stored() -> PendingFirmwareUpdate {
            try! JSONDecoder().decode(PendingFirmwareUpdate.self, from: defaults.data(forKey: "firmware.pendingUpdate")!)
        }
        for outcome in [FirmwareUpdateTransactionStage.rolledBack, .failed, .cancelled] {
            var terminal = stored()
            terminal.transactionStage = outcome
            defaults.set(try! JSONEncoder().encode(terminal), forKey: "firmware.pendingUpdate")
            for device in ["device-a", "device-b", "device-a"] {
                cancelledBLE.setConnectedDeviceIDForTesting(device)
                FirmwareUpdateManager(defaults: defaults).reconcilePendingUpdate(bleManager: cancelledBLE)
                assertEqual(stored(), terminal, "terminal history is immutable on poll and device change")
                assert(!FirmwareUpdateManager.blocksNewInstall(stored()), "a finished record cannot block another install")
            }
        }

        var lostFinalize = postCommit
        lostFinalize.transactionStage = .finalizing
        defaults.set(try! JSONEncoder().encode(lostFinalize), forKey: "firmware.pendingUpdate")
        cancelledBLE.setConnectedDeviceIDForTesting("device-b")
        rollbackManager.reconcilePendingUpdate(bleManager: cancelledBLE)
        assertEqual(stored(), lostFinalize, "another board cannot erase the finalize boundary")
        cancelledBLE.setConnectedDeviceIDForTesting("device-a")
        rollbackManager.reconcilePendingUpdate(bleManager: cancelledBLE)
        assertEqual(stored().transactionStage, .failed, "lost finalize response alone cannot prove rollback")

        let release = FirmwareReleaseManifest(schemaVersion: 1, target: postCommit.target, version: postCommit.version,
            build: postCommit.build, gitSha: postCommit.gitSha, size: 30, sha256: String(repeating: "d", count: 64),
            url: URL(string: "https://firmware.invalid/100.bin")!, minUpdaterProtocol: 1, signature: nil)
        for (suffix, state, current, installed) in [
            ("_PRODUCTION", "valid", true, true), ("_PRODUCTION", "untracked", true, false),
            ("_PRODUCTION", "undefined", true, false), ("_PRODUCTION", "pending_verify", false, false),
            ("_PERSONAL", "valid", false, false), ("_USB_RECOVERY_VALIDATION", "valid", false, false),
            ("", "valid", false, false)
        ] {
            defaults.set(try! JSONEncoder().encode(postCommit), forKey: "firmware.pendingUpdate")
            let ble = BLEManager()
            ble.setConnectedDeviceIDForTesting("device-a")
            ble.isNavigationReady = true
            var checkpoint: [String: Any] = ["normalReady": true, "otaState": state]
            if !suffix.isEmpty { checkpoint["profile"] = release.target + suffix }
            let object: [String: Any] = ["enabled": false, "mode": "", "bootCheckpoint": checkpoint,
                "firmware": ["target": release.target, "version": release.version, "build": release.build,
                             "gitSha": release.gitSha]]
            let body = try! JSONSerialization.data(withJSONObject: object)
            assert(ble.handleDeviceTransferStatusNotification(
                Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8) + body), "boot checkpoint parses")
            let manager = FirmwareUpdateManager(defaults: defaults)
            assertEqual(manager.availabilityMessage(for: release, bleManager: ble) == "firmware is current",
                        current, "display checks source and profile \(suffix) \(state)")
            manager.reconcilePendingUpdate(bleManager: ble)
            assertEqual(defaults.data(forKey: "firmware.pendingUpdate") == nil, installed,
                        "only confirmed production OTA completes \(suffix) \(state)")
            if state == "pending_verify" {
                assertEqual(stored().transactionStage, .rebooting, "a trial remains unresolved")
            }
        }

        defaults.set(
            try! JSONEncoder().encode(requested),
            forKey: "firmware.pendingUpdate"
        )
        let maintenanceManager = FirmwareUpdateManager(defaults: defaults)
        let maintenanceBLE = BLEManager()
        maintenanceBLE.isNavigationReady = true
        maintenanceBLE.setConnectedDeviceIDForTesting("device-a")
        let maintenanceStatus = """
        {"enabled":false,"mode":"","maintenance":{"supported":true,"active":true,"stage":"awaiting_authentication","correlation":77},"bootCheckpoint":{"schemaVersion":1,"normalReady":false,"maintenance":true,"bootSequence":10,"bootFingerprint":5678},"firmware":{"status":"idle","target":"WAVESHARE_AMOLED_175","version":"0.3.4","build":96,"gitSha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}
        """
        assert(maintenanceBLE.handleDeviceTransferStatusNotification(
            Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8) +
                Data(maintenanceStatus.utf8)
        ), "maintenance reconciliation status should parse")
        maintenanceManager.refreshDeviceFirmwareStatus(
            bleManager: maintenanceBLE
        )
        try? await Task.sleep(nanoseconds: 800_000_000)
        assertEqual(
            maintenanceManager.statusMessage,
            "firmware update awaiting completion",
            "app relaunch recognizes the same maintenance transaction without replay"
        )

        var lostAcknowledgement = requested
        lostAcknowledgement.maintenanceCorrelation = nil
        lostAcknowledgement.transactionStage = .maintenanceRequested
        defaults.set(
            try! JSONEncoder().encode(lostAcknowledgement),
            forKey: "firmware.pendingUpdate"
        )
        let unresolvedManager = FirmwareUpdateManager(defaults: defaults)
        unresolvedManager.refreshDeviceFirmwareStatus(
            bleManager: maintenanceBLE
        )
        try? await Task.sleep(nanoseconds: 800_000_000)
        assertEqual(
            unresolvedManager.statusMessage,
            "firmware update status unresolved",
            "lost acknowledgement remains unresolved and is never replayed blindly"
        )
        assertEqual(stored().transactionStage, .maintenanceRequested, "active maintenance preserves possible send")
        let idleStatus = """
        {"enabled":false,"mode":"","maintenance":{"supported":true,"active":false,"stage":"normal"},"bootCheckpoint":{"normalReady":true,"maintenance":false},"firmware":{"status":"idle","target":"WAVESHARE_AMOLED_175","version":"0.3.4","build":96}}
        """
        for stage in [FirmwareUpdateTransactionStage.maintenanceRequested, .unresolved] {
            var interrupted = lostAcknowledgement
            interrupted.transactionStage = stage
            interrupted.operationID = String(repeating: "e", count: 32)
            interrupted.imageSHA256 = String(repeating: "f", count: 64)
            defaults.set(try! JSONEncoder().encode(interrupted), forKey: "firmware.pendingUpdate")
            let relaunched = FirmwareUpdateManager(defaults: defaults)
            relaunched.reconcilePendingUpdate(bleManager: cancelledBLE)
            assertEqual(stored(), interrupted, "no status received since relaunch")
            assert(maintenanceBLE.handleDeviceTransferStatusNotification(
                Data(DeviceBLEProtocol.deviceTransferStatusPrefix.utf8) + Data(idleStatus.utf8)), "fresh idle status")
            relaunched.reconcilePendingUpdate(bleManager: maintenanceBLE)
            assertEqual(stored().transactionStage, .cancelled, "fresh same-board idle resolves prepare-only uncertainty")
            assert(!FirmwareUpdateManager.blocksNewInstall(stored()), "retry allowed only after idle confirmation")
        }
    }

    static func testFirmwareDeviceClientSendsSignedBeginRequest() {
        let manifest = FirmwareReleaseManifest(
            schemaVersion: 1,
            target: "WAVESHARE_AMOLED_175",
            version: "0.4.0",
            build: 87,
            gitSha: "abcdef123456",
            size: 3,
            sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            url: URL(string: "https://github.com/seichris/open-bike-computer/releases/download/v0.4.0/WAVESHARE_AMOLED_175.bin")!,
            minUpdaterProtocol: 1,
            signature: "MEUCIQCoFhwd6SnmvltHkUu5jfNQce/pPk87c84AcHt2u9DmDQIgfwklONo1MEyfgfX0VhlTDyi/B+dGZdsvckb/rFEGOM8="
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FirmwareRequestCaptureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            FirmwareRequestCaptureProtocol.handler = nil
        }

        FirmwareRequestCaptureProtocol.handler = { request, body in
            assertEqual(request.httpMethod, "POST", "begin request uses POST")
            assertEqual(request.url?.path, "/firmware-update/begin", "begin request uses firmware path")
            assertEqual(request.value(forHTTPHeaderField: "X-BikeComputer-Transfer-Token"), "token-123", "begin request includes transfer token")
            assertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json", "begin request declares JSON")
            guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                assert(false, "begin request body should be JSON")
                throw FirmwareUpdateError.invalidManifest
            }
            assertEqual(object["target"] as? String, manifest.target, "begin request sends target")
            assertEqual(object["gitSha"] as? String, manifest.gitSha, "begin request sends git SHA")
            assertEqual(object["manifestSignature"] as? String, manifest.signature, "begin request sends manifest signature")
            assertEqual(object["releaseUrl"] as? String, manifest.url.absoluteString, "begin request sends release URL")
            assertEqual(object["allowDowngrade"] as? Bool, true, "begin request sends developer downgrade flag")

            let data = Data("""
            {
              "status": "receiving",
              "target": "WAVESHARE_AMOLED_175",
              "runningVersion": "0.2.2",
              "runningBuild": 86,
              "runningPartition": "ota_0",
              "inactivePartition": "ota_1",
              "otaState": "valid",
              "maxImageBytes": 3145728,
              "receivedBytes": 0,
              "totalBytes": 3,
              "sha256": null,
              "lastError": null
            }
            """.utf8)
            let response = HTTPURLResponse(url: request.url!,
                                           statusCode: 200,
                                           httpVersion: nil,
                                           headerFields: nil)!
            return (response, data)
        }

        runAsyncTest {
            let client = FirmwareUpdateDeviceClient(
                baseURL: URL(string: "http://192.168.4.1:8080")!,
                sessionToken: "token-123",
                session: session
            )
            let status = try await client.begin(manifest: manifest, allowDowngrade: true)
            assertEqual(status.status, "receiving", "begin response decodes firmware status")
            assertEqual(status.totalBytes, 3, "begin response decodes expected byte count")
        }
    }

    nonisolated static func runAsyncTest(
        _ operation: @escaping @Sendable () async throws -> Void
    ) {
        let semaphore = DispatchSemaphore(value: 0)
        var failure: Error?
        Task.detached {
            do {
                try await operation()
            } catch {
                failure = error
            }
            semaphore.signal()
        }
        semaphore.wait()
        if let failure {
            assert(false, "async test failed: \(failure)")
        }
    }

    @MainActor
    static func runMainActorAsyncTest(
        _ operation: @MainActor @escaping () async throws -> Void
    ) async {
        do {
            try await operation()
        } catch {
            assert(false, "main-actor async test failed: \(error)")
        }
    }

    static func testNavigationPacketBuilder() {
        let separator = "\u{1F}"
        for letterSet in RideBLEDeviceLetterSetV1.allCases {
            let capabilities = WatchDeviceCapabilitiesV1(
                featureFlags: 0,
                extendedFeatureFlags: RideBLEGeneratedProtocolV1.extendedDeviceLanguageV1Feature,
                letterSet: letterSet
            )
            for name in ["南京路", "Тверская улица", "Straße", "🚲", "° •", String(repeating: "南京路", count: 30)] {
                let snapshot = NavigationSnapshotV1(
                    navigationGeneration: 1, routeID: UUID(), revision: 1, contentHash: nil,
                    currentStepIndex: 0, maneuver: .left, instruction: name, distanceToManeuverMeters: 150,
                    routeRemainingDistanceMeters: 450, expectedArrival: nil, offRouteDistanceMeters: nil,
                    mode: .online, routeWindow: Data()
                )
                let watch = WatchRidePacketEncoderV1.maneuver(snapshot, capabilities: capabilities, maximumBytes: 96)
                let phone = NavigationPacketBuilder.data(from: "2|150|\(name)", maxLength: 96, letterSet: letterSet)
                assert(phone == watch && watch.count <= 96 && snapshot.instruction == name,
                       "both controllers spell and bound the cue for \(letterSet) without changing native text")
                let text = String(decoding: watch.dropFirst(6), as: UTF8.self)
                assert(!text.isEmpty && text.unicodeScalars.allSatisfy(letterSet.contains),
                       "live and replay maneuver uses glyphs in \(letterSet)")
                if name == "🚲" { assertEqual(text, "Continue", "an empty spelling uses the fallback") }
            }
        }
        assertEqual(NavigationPacketBuilder.data(from: "1|0|•", maxLength: 5), nil,
                    "a multibyte character that cannot fit fails closed without an oversized fallback")
        assertEqual(NavigationPacketBuilder.data(from: "1|0|🚲", maxLength: 5), Data("1|0|C".utf8),
                    "an empty-spelling fallback cannot exceed the byte limit")
        assertEqual(NavigationPacketBuilder.data(from: "1|0|•", maxLength: 7), Data("1|0|•".utf8),
                    "a multibyte character encodes once the byte limit fits it")
        let shortPacket = "2|150|Turn left"
        guard let shortData = NavigationPacketBuilder.data(from: shortPacket, maxLength: NavigationPacketBuilder.protocolMaxBytes) else {
            assert(false, "short packet should encode")
            return
        }
        assertEqual(String(data: shortData, encoding: .utf8), shortPacket, "short packet passes unchanged")
        assertEqual(String(data: NavigationPacketBuilder.data(
                        from: WatchRidePacketEncoderV1.navigationIdlePacket,
                        maxLength: NavigationPacketBuilder.protocolMaxBytes,
                        letterSet: .centralEuropean) ?? Data(), encoding: .utf8),
                    WatchRidePacketEncoderV1.navigationIdlePacket,
                    "the navigation clear stays the exact packet the firmware recognizes")
        assertEqual(NavigationPacketBuilder.protocolMaxBytes, 256,
                    "a packet holds two 120-byte parts, the separator and its prefix")
        assertEqual(RideBLEGeneratedProtocolV1.maximumInstructionPartBytes, 120, "each part holds up to 120 bytes")
        assertEqual(RideBLEGeneratedProtocolV1.instructionPartSeparator, 0x1F, "the unit separator splits the parts")

        let longInstruction = String(repeating: "直行", count: 80)
        guard let data = NavigationPacketBuilder.data(
            from: "1|4294967295|\(longInstruction)",
            maxLength: NavigationPacketBuilder.protocolMaxBytes
        ) else {
            assert(false, "long UTF-8 packet should truncate")
            return
        }

        assert(data.count <= NavigationPacketBuilder.protocolMaxBytes, "truncated packet respects byte limit")
        let packet = String(data: data, encoding: .utf8)
        assert(packet?.hasPrefix("1|4294967295|") == true, "truncated packet keeps prefix")
        assert(packet?.contains("\u{FFFD}") == false, "truncated packet remains valid UTF-8")
        let instruction = packet?.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).last
        assert(instruction?.data(using: .utf8)?.count ?? Int.max <= RideBLEGeneratedProtocolV1.maximumInstructionPartBytes,
               "an action respects the firmware's part limit")

        assert(NavigationPacketBuilder.data(from: "not-a-packet", maxLength: 8) == nil, "malformed packets fail when truncation is needed")
        assert(NavigationPacketBuilder.data(from: "1|4294967295|Turn", maxLength: 4) == nil, "oversized prefix fails")
        let fallbackData = NavigationPacketBuilder.data(from: "1|100|", maxLength: NavigationPacketBuilder.protocolMaxBytes)
        assertEqual(String(data: fallbackData ?? Data(), encoding: .utf8), "1|100|Continue", "empty instruction falls back to continue")

        // The instruction travels as the action and the street. The phone's own text is not touched:
        // only the packet is. `sent` shows the separator as " | ".
        func sent(_ instruction: String, letterSet: RideBLEDeviceLetterSetV1 = .ascii,
                  maxLength: Int = NavigationPacketBuilder.protocolMaxBytes) -> String {
            let data = NavigationPacketBuilder.data(
                from: "1|100|\(instruction)",
                maxLength: maxLength,
                letterSet: letterSet
            )
            assert(data.map { $0.count <= maxLength } ?? false, "a packet fits its write: \(instruction)")
            let packet = String(data: data ?? Data(), encoding: .utf8) ?? ""
            assert(packet.hasPrefix("1|100|"), "a spelled packet keeps its prefix")
            assert(packet.components(separatedBy: separator).count <= 2, "a packet holds at most one separator")
            return String(packet.dropFirst("1|100|".count)).replacingOccurrences(of: separator, with: " | ")
        }
        assertEqual(sent("Turn left onto Main Street."), "Turn left | Main Street.",
                    "the street after \"onto\" is the second part, without the word")
        assertEqual(sent("Turn left onto Main Street"), "Turn left | Main Street", "with or without a full stop")
        assertEqual(sent("Keep right onto the ramp onto A 100"), "Keep right | the ramp onto A 100",
                    "the first \"onto\" splits")
        assertEqual(sent("Turn left onto ."), "Turn left onto .", "a sentence with no street after \"onto\" is drawn whole")
        assertEqual(sent("Continue on Unter den Linden"), "Continue on Unter den Linden",
                    "a sentence without \"onto\" is an action alone")
        assertEqual(sent("Arrive at Alexanderplatz"), "Arrive at Alexanderplatz", "arrivals are one part")
        assertEqual(sent("Turn left\(separator)Main Street"), "Turn left | Main Street",
                    "parts written by the caller pass as they are")
        assertEqual(sent("Links abbiegen\(separator)Kurfürstendamm", letterSet: .westernEuropean),
                    "Links abbiegen | Kurfürstendamm", "the separator works for every language")
        assertEqual(sent("\(separator)Main Street"), "Main Street", "a street alone is drawn whole")
        assertEqual(sent("Turn left\(separator)Main\(separator)Street\nNorth"), "Turn left | Main Street North",
                    "control characters inside a part become spaces")
        assertEqual(sent("Turn right onto Rua António Maria Cardoso."),
                    "Turn right | Rua Antonio Maria Cardoso.", "accents are dropped from Latin letters for ASCII fonts")
        assertEqual(sent("Turn right onto Rua António Maria Cardoso.", letterSet: .westernEuropean),
                    "Turn right | Rua António Maria Cardoso.", "Western European fonts draw the accent")
        assertEqual(sent("Bear left onto Straße des 17. Juni."),
                    "Bear left | Strasse des 17. Juni.", "a sharp s is spelled out for ASCII fonts")
        assertEqual(sent("Bear left onto Straße des 17. Juni.", letterSet: .westernEuropean),
                    "Bear left | Straße des 17. Juni.", "and drawn by the European fonts")
        assertEqual(sent("Turn left onto Đường Nguyễn Huệ."),
                    "Turn left | Duong Nguyen Hue.", "Vietnamese is spelled without its marks")
        assertEqual(sent("Turn left onto Ærøskøbing Łódź."),
                    "Turn left | AEroskobing Lodz.", "letters with no accent to drop are spelled too")
        assertEqual(sent("Turn left onto Ærøskøbing Łódź.", letterSet: .westernEuropean),
                    "Turn left | Ærøskøbing Lódz.", "Western European fonts lack the Polish letters")
        assertEqual(sent("Turn left onto Ærøskøbing Łódź.", letterSet: .centralEuropean),
                    "Turn left | Ærøskøbing Łódź.", "Central European fonts draw them")
        assertEqual(sent("Turn left onto Тверская улица/М10."),
                    "Turn left | Tverskaya ulitsa/M10.", "Cyrillic is spelled the way English texts write it")
        assertEqual(sent("Turn left onto Тверская улица/М10.", letterSet: .centralEuropean),
                    "Turn left | Tverskaya ulitsa/M10.", "with every letter set")
        // The system's spelling of these is "Puskin\"", "Nevskij prospekt", "Selkovskoe sosse".
        for (cyrillic, latin) in [
            ("Кафе Пушкинъ", "Kafe Pushkin"),
            ("Невский проспект", "Nevsky prospekt"),
            ("Красный Октябрь", "Krasny Oktyabr"),
            ("Щёлковское шоссе", "Shchyolkovskoe shosse"),
            ("улица Чайковского", "ulitsa Chaykovskogo"),
            ("Юго-Западная", "Yugo-Zapadnaya"),
            ("Подъезд 3", "Podyezd 3"),
            ("Васильевский остров", "Vasilyevsky ostrov"),
            ("бульвар Эрмитаж", "bulvar Ermitazh"),
            ("ПЛОЩАДЬ ЖУКОВА", "PLOSHCHAD ZHUKOVA"),
            ("Цветной Бульвар", "Tsvetnoy Bulvar"),
            ("Я", "Ya"),
            ("Улица Я. Гашека", "Ulitsa Ya. Gasheka"),
            ("Велико Търново", "Veliko Tarnovo"),
            ("Кольо Фичето", "Kolyo Ficheto"),
            ("Їжакова, Європейська, Ґонти, вулиця", "Yizhakova, Yevropeyska, Gonti, vulitsya"),
            ("вуліца Лазо", "vulitsa Lazo"),
            ("Његошева, Ђорђа, Џона", "Njegosheva, Djordja, Dzona"),
        ] {
            assertEqual(DeviceText.drawable(cyrillic), latin, "\(cyrillic) is spelled for an English reader")
            assertEqual(DeviceText.drawable(cyrillic, letterSet: .centralEuropean), latin,
                        "\(cyrillic) is spelled the same for the European fonts")
        }
        assertEqual(DeviceText.drawable("Невски\u{438}\u{306} и Щ\u{435}\u{308}лково"), "Nevsky i Shchyolkovo",
                    "a letter that arrives with a separate mark is spelled like the composed one")
        assertEqual(DeviceText.drawable("Mu\u{308}nchen", letterSet: .westernEuropean), "München",
                    "a letter with a separate mark is composed into the fonts' letter")
        assertEqual(CyrillicSpelling.spelled("Rua António • 21°"), "Rua António • 21°",
                    "text with no Cyrillic letter is left to the system's spelling")
        // A letter the table does not hold, here a Kazakh one, still gets the system's spelling.
        let kazakh = DeviceText.drawable("Көктем көшесі")
        assert(kazakh.utf8.allSatisfy { $0 < 0x80 } && kazakh.hasPrefix("K") && kazakh.contains("ktem k"),
               "a Cyrillic letter outside the table is spelled by the system: \(kazakh)")
        assertEqual(sent("Turn right onto Οδός Ερμού."),
                    "Turn right | Odos Ermou.", "Greek is spelled in Latin letters")
        for letterSet in RideBLEDeviceLetterSetV1.allCases {
            for name in ["شارع اليمامة", "中山路", "外堀通り", "さくら通り", "테헤란로", "ถนนสุขุมวิท", "רחוב דיזנגוף",
                         "रिंग रोड", "რუსთაველის გამზირი"] {
                let text = sent("Turn right onto \(name).", letterSet: letterSet)
                assert(text.unicodeScalars.allSatisfy(letterSet.contains),
                       "\(name) reaches the Bicino in its letters: \(text)")
                assert(text.hasPrefix("Turn right | ") && text.hasSuffix(".") &&
                       text.dropFirst("Turn right | ".count).dropLast().contains(where: \.isLetter),
                       "\(name) keeps a name the rider can read: \(text)")
            }
        }
        assertEqual(sent("Climb 25° • l’Église “north”"), "Climb 25° • l'Eglise \"north\"",
                    "the degree sign and the bullet stay, quotes become plain")
        assertEqual(sent("Climb 25° • l’Église “north”", letterSet: .centralEuropean), "Climb 25° • l’Église “north”",
                    "Central European fonts draw typographic quotes")
        assertEqual(sent("Ride 🚲 on"), "Ride on", "a character with no spelling leaves no gap")
        assertEqual(sent("🚲"), "Continue", "an instruction with nothing to draw falls back to continue")
        assertEqual(sent("Turn left onto 🚲"), "Turn left", "a street with nothing to draw leaves the action")
        // Spelling comes before the cut.
        let longCyrillic = sent("Поверните направо на улицу Большая Садовая и следуйте по ней до конца",
                                maxLength: 6 + 63)
        assert(longCyrillic.utf8.allSatisfy { $0 < 0x80 }, "a long instruction is spelled before it is cut")
        assert((56...63).contains(longCyrillic.utf8.count),
               "a spelled instruction fills the write: \(longCyrillic.utf8.count)")
        assert(!longCyrillic.hasSuffix(" "), "a cut instruction does not end in a space")
        assertEqual(DeviceText.drawable("  Zürich\u{A0}Hauptbahnhof  "), "Zurich Hauptbahnhof",
                    "text for the Bicino is trimmed and a no-break space is a space")
        testInstructionPartBoundaries()
    }

    /// Two 120-byte parts at the protocol's limit; tighter writes share the
    /// room without cutting a letter or an exit number.
    static func testInstructionPartBoundaries() {
        func parts(_ instruction: String, letterSet: RideBLEDeviceLetterSetV1 = .westernEuropean,
                   maxLength: Int = NavigationPacketBuilder.protocolMaxBytes) -> (action: String, street: String) {
            guard let data = NavigationPacketBuilder.data(from: "6|50|\(instruction)", maxLength: maxLength,
                                                          letterSet: letterSet),
                  let packet = String(data: data, encoding: .utf8) else {
                assert(false, "\(instruction) encodes as valid UTF-8 within \(maxLength) bytes")
                return ("", "")
            }
            assert(data.count <= maxLength, "\(instruction) fits \(maxLength) bytes")
            assert(!packet.contains("\u{FFFD}"), "no part ends in half a letter")
            let text = packet.dropFirst("6|50|".count)
            let split = text.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(split[0]), split.count > 1 ? String(split[1]) : "")
        }
        // 200 two-byte letters: each part keeps 60 of them, 120 bytes, never a lone lead byte.
        let umlauts = String(repeating: "ä", count: 200)
        let whole = parts("Turn left\u{1F}\(umlauts)")
        assertEqual(whole.street.utf8.count, 120, "a street keeps 120 bytes")
        assertEqual(whole.street, String(repeating: "ä", count: 60), "of whole letters")
        let oddBudget = parts("\(umlauts)", maxLength: 5 + 61)
        assertEqual(oddBudget.action, String(repeating: "ä", count: 30), "an odd budget stops before half a letter")
        let chinese = parts("\(String(repeating: "直行", count: 80))", letterSet: .ascii, maxLength: 5 + 61)
        assert(chinese.action.utf8.count <= 61 && !chinese.action.hasSuffix(" "), "a spelled run is cut between letters")
        // Roundabout exits stay distinct even when the street is long and the write is small.
        let longStreet = "Sheikh Mohammed bin Rashid Al Maktoum Boulevard Service Road North"
        for maxLength in [NavigationPacketBuilder.protocolMaxBytes, 5 + 63, 5 + 50] {
            let second = parts("At the roundabout, take the 2nd exit onto \(longStreet)", maxLength: maxLength)
            let third = parts("At the roundabout, take the 3rd exit onto \(longStreet)", maxLength: maxLength)
            assert(second.action != third.action, "exits stay distinct within \(maxLength) bytes: \(second.action)")
            assert(second.action.contains("2nd") && third.action.contains("3rd"),
                   "the exit number survives within \(maxLength) bytes: \(second.action)")
            assert(!second.street.isEmpty, "the street keeps a share of \(maxLength) bytes")
        }
        // Long walk and turn cues keep their words at the protocol limit.
        let walk = "Walk your bike for 350 m through the pedestrian zone and the market square, then ride again"
        assertEqual(parts(walk).action, walk, "a long walking cue is sent whole")
        let turn = "Make a sharp left turn after the bridge and keep to the bike lane onto Avenida da República"
        let turnParts = parts(turn)
        assertEqual(turnParts.action, "Make a sharp left turn after the bridge and keep to the bike lane",
                    "a long action is whole")
        assertEqual(turnParts.street, "Avenida da República", "and so is its street")
        let tight = parts(turn, maxLength: 5 + 63)
        assertEqual(tight.action, String(turnParts.action.prefix(63)), "the maneuver has priority")
        assert(tight.street.isEmpty, "no dangling separator or partial name when the action fills the write")
        // Both parts at their limit fill the packet exactly.
        let a = String(repeating: "a", count: 130), b = String(repeating: "b", count: 130)
        let full = parts("\(a)\u{1F}\(b)")
        assertEqual(full.action.utf8.count, 120, "an action stops at 120 bytes")
        assertEqual(full.street.utf8.count, 120, "a street stops at 120 bytes")
    }

    static func testNavigationWriteQueue() {
        do {
            func frame(_ name: String, _ kind: NavigationWriteClass = .settingsControl) -> NavigationWrite {
                NavigationWrite(data: Data([1]), label: name, writeClass: kind)
            }
            var burst = NavigationWriteQueue(maxCount: 80)
            var delivered: [String] = []
            let first = burst.enqueueAtomically([frame("a"), frame("b"), frame("c")])
            assert(first, "first atomic group admitted")
            burst.flush(canSend: { true }, maxWrites: 1) { delivered.append($0.label) }
            for index in 0..<61 {
                let accepted = burst.enqueueAtomically([frame("sync-\(index)")])
                assert(accepted, "reconnect settings admitted")
            }
            for id in 1...2 {
                let accepted = burst.enqueueAtomically([
                    frame("core-\(id)", .workoutTelemetry),
                    frame("ext-\(id)", .workoutTelemetry)
                ])
                assert(accepted, "complete workout admitted")
            }
            let priority = burst.enqueuePrioritizedAtomically([frame("urgent")])
            assert(priority, "priority traffic admitted separately")
            burst.flush(canSend: { true }) { delivered.append($0.label) }
            assertEqual(delivered, ["a", "urgent", "b", "c", "core-1", "ext-1", "sync-0",
                                    "core-2", "ext-2"] + (1..<61).map { "sync-\($0)" },
                        "workouts advance between complete groups without starving bulk or skipping priority")
            delivered.removeAll()
            _ = burst.enqueueAtomically([frame("held", .workoutTelemetry)])
            _ = burst.enqueueAtomically([frame("settings")])
            burst.flush(canSend: { _ in true }, holdingRide: true) { delivered.append($0.label) }
            assertEqual(delivered, ["settings"], "promotion never bypasses a held ride lease")
            burst.flush(canSend: { true }) { delivered.append($0.label) }
            assertEqual(delivered, ["settings", "held"], "lease recovery resumes held workout")

            var clock: TimeInterval = 0
            var drops = 0
            var stalled = NavigationWriteQueue(maxCount: 4, now: { clock })
            let pair = ["core", "ext"].map { label in
                NavigationWrite(data: Data([1]), label: label, onDrop: { drops += 1 },
                                writeClass: .workoutTelemetry)
            }
            delivered.removeAll()
            _ = stalled.enqueueAtomically(pair)
            stalled.flush(canSend: { false }) { delivered.append($0.label) }
            clock = 5
            stalled.flush(canSend: { true }) { delivered.append($0.label) }
            assertEqual(drops, 2, "one heartbeat expires every unstarted workout frame")
            assert(delivered.isEmpty && stalled.count == 0, "stale group cannot refresh the display")
            _ = stalled.enqueueAtomically(pair)
            clock = 9.99
            stalled.flush(canSend: { true }, maxWrites: 1) { delivered.append($0.label) }
            clock = 11
            stalled.flush(canSend: { true }) { delivered.append($0.label) }
            assertEqual(delivered, ["core", "ext"], "expiration never splits a started group")

            delivered.removeAll()
            for index in 0..<61 {
                _ = burst.enqueueAtomically([frame("sync-\(index)")])
            }
            for sample in ["old motion", "motion"] {
                _ = burst.enqueueCoalescing(NavigationWrite(data: Data([1]), label: sample,
                    writeClass: .workoutTelemetry, coalescingKey: "motion"), prioritized: false)
            }
            _ = burst.enqueueAtomically(pair)
            burst.flush(canSend: { true }, maxWrites: 5) { delivered.append($0.label) }
            assertEqual(delivered, ["sync-0", "motion", "sync-1", "core", "ext"],
                        "coalesced motion cannot pin a later workout behind the entire sync")
        }
        var queue = NavigationWriteQueue(maxCount: 2)
        queue.enqueue(NavigationWrite(data: Data([1]), label: "first"))
        queue.enqueue(NavigationWrite(data: Data([2]), label: "second"))
        assertEqual(queue.count, 2, "queue stores pending writes")

        let didDrop = queue.enqueue(NavigationWrite(data: Data([3]), label: "third"))
        assert(didDrop, "queue reports overflow")
        assertEqual(queue.count, 2, "queue caps pending writes")

        var sent: [Data] = []
        var labels: [String] = []
        queue.flush(canSend: { sent.count < 1 }) {
            sent.append($0.data)
            labels.append($0.label)
        }
        assertEqual(sent, [Data([2])], "queue drops oldest packet first")
        assertEqual(labels, ["second"], "queue preserves write metadata")
        assertEqual(queue.count, 1, "queue retains unsent packet under backpressure")

        queue.flush(canSend: { true }) {
            sent.append($0.data)
            labels.append($0.label)
        }
        assertEqual(sent, [Data([2]), Data([3])], "queue flushes remaining packet")
        assertEqual(labels, ["second", "third"], "queue flushes write metadata in order")
        assertEqual(queue.count, 0, "queue is empty after flush")
        assertEqual(queue.metrics.enqueuedFrames, 3,
                    "diagnostic metrics count accepted regular frames")
        assertEqual(queue.metrics.flushedFrames, 2,
                    "diagnostic metrics count flushed frames")
        assertEqual(queue.metrics.droppedFrames, 1,
                    "diagnostic metrics count capacity evictions")
        assertEqual(queue.metrics.currentDepth, 0,
                    "diagnostic metrics expose current queue depth")
        assertEqual(queue.metrics.maxDepth, 2,
                    "diagnostic metrics retain peak bounded depth")

        var pacedQueue = NavigationWriteQueue(maxCount: 3)
        pacedQueue.enqueue(NavigationWrite(data: Data([1]), label: "first"))
        pacedQueue.enqueue(NavigationWrite(data: Data([2]), label: "second"))
        var pacedWrites: [Data] = []
        pacedQueue.flush(canSend: { true }, maxWrites: 1) {
            pacedWrites.append($0.data)
        }
        assertEqual(pacedWrites, [Data([1])],
                    "paced flush sends only the configured batch size")
        assertEqual(pacedQueue.count, 1,
                    "paced flush retains later writes for the next transport tick")

        var reconnectQueue = NavigationWriteQueue(
            maxCount: DeviceBLEProtocol.fallbackWriteQueueCapacity
        )
        for index in 0..<30 {
            assert(!reconnectQueue.enqueue(NavigationWrite(
                data: Data([UInt8(index)]),
                label: "reconnect-\(index)"
            )), "bounded automatic reconnect traffic must not evict persisted settings")
        }
        var reconnectWrites: [NavigationWrite] = []
        reconnectQueue.flush(canSend: { true }) { reconnectWrites.append($0) }
        assertEqual(reconnectWrites.count, 30,
                    "fallback queue retains the complete automatic reconnect burst")
        assertEqual(reconnectWrites.first?.label, "reconnect-0",
                    "fallback queue preserves the oldest reconnect setting")

        var didNotifyDrop = false
        var trackedQueue = NavigationWriteQueue(maxCount: 1)
        trackedQueue.enqueue(NavigationWrite(
            data: Data([1]),
            label: "tracked",
            onDrop: { didNotifyDrop = true }
        ))
        assert(trackedQueue.enqueue(NavigationWrite(data: Data([2]), label: "replacement")),
               "overflow reports that the oldest write was dropped")
        assert(didNotifyDrop, "tracked writes are notified when queue overflow evicts them")

        var targetedWrites: [Data] = []
        var fallbackWrites: [Data] = []
        let targetedWrite = NavigationWrite(
            data: Data([3]),
            label: "targeted",
            transportWrite: { targetedWrites.append($0) }
        )
        targetedWrite.perform { fallbackWrites.append($0) }
        assertEqual(targetedWrites, [Data([3])],
                    "targeted writes use their native characteristic transport")
        assertEqual(fallbackWrites.count, 0,
                    "targeted writes do not leak onto the fallback characteristic")

        var atomicQueue = NavigationWriteQueue(maxCount: 3)
        atomicQueue.enqueue(NavigationWrite(data: Data([1]), label: "existing"))
        assert(!atomicQueue.enqueueAtomically([
            NavigationWrite(data: Data([2]), label: "chunk-1"),
            NavigationWrite(data: Data([3]), label: "chunk-2"),
            NavigationWrite(data: Data([4]), label: "chunk-3")
        ]), "an oversized logical message is rejected atomically")
        assertEqual(atomicQueue.count, 1,
                    "atomic rejection leaves existing queue traffic unchanged")
        assert(atomicQueue.enqueueAtomically([
            NavigationWrite(data: Data([2]), label: "chunk-1"),
            NavigationWrite(data: Data([3]), label: "chunk-2")
        ]), "a complete logical message fits in the remaining capacity")
        assertEqual(atomicQueue.remainingCapacity, 0,
                    "remaining queue capacity accounts for atomic writes")

        var protectedBatchQueue = NavigationWriteQueue(maxCount: 3)
        assert(protectedBatchQueue.enqueueAtomically([
            NavigationWrite(data: Data([1]), label: "catalog-1"),
            NavigationWrite(data: Data([2]), label: "catalog-2"),
            NavigationWrite(data: Data([3]), label: "catalog-3")
        ]), "a complete logical message can fill the queue")
        var overflowWasDropped = false
        assert(protectedBatchQueue.enqueue(NavigationWrite(
            data: Data([4]),
            label: "later-write",
            onDrop: { overflowWasDropped = true }
        )), "queue pressure reports a dropped regular write")
        var protectedWrites: [Data] = []
        protectedBatchQueue.flush(canSend: { true }) { protectedWrites.append($0.data) }
        assert(overflowWasDropped,
               "a later regular write is dropped when only atomic chunks are pending")
        assertEqual(protectedWrites, [Data([1]), Data([2]), Data([3])],
                    "later queue pressure cannot fragment an accepted atomic message")

        var protectedSettingQueue = NavigationWriteQueue(maxCount: 1)
        assert(protectedSettingQueue.enqueueAtomically([
            NavigationWrite(data: Data([5]), label: "protected-transfer")
        ]), "a protected transfer can occupy the bounded queue")
        assert(!protectedSettingQueue.enqueueCoalescing(
            NavigationWrite(
                data: Data([6]),
                label: "automatic-display-off",
                coalescingKey: DeviceBLEProtocol.automaticDisplayOffSettingCoalescingKey
            ),
            prioritized: false
        ), "automatic display-off rejects a full protected queue instead of reporting success")
        assertEqual(protectedSettingQueue.count, 1,
                    "a rejected automatic display-off write preserves the protected transfer")

        var rejectedCoalescingDropCount = 0
        var fullProtectedCoalescingQueue = NavigationWriteQueue(maxCount: 2)
        assert(fullProtectedCoalescingQueue.enqueueAtomically([
            NavigationWrite(data: Data([1]), label: "atomic-1"),
            NavigationWrite(data: Data([2]), label: "atomic-2"),
        ]), "an atomic batch fills the queue for coalescing rejection coverage")
        assert(!fullProtectedCoalescingQueue.enqueueCoalescing(
            NavigationWrite(
                data: Data([3]),
                label: "rejected-telemetry",
                onDrop: { rejectedCoalescingDropCount += 1 },
                coalescingKey: "workout-core"
            ),
            prioritized: false
        ), "a coalesced write reports rejection behind a full protected batch")
        assertEqual(rejectedCoalescingDropCount, 0,
                    "a never-admitted write does not also fire its queued-drop callback")
        assertEqual(fullProtectedCoalescingQueue.count, 2,
                    "coalescing rejection preserves the full atomic batch")

        var retainedReplacementWasDropped = false
        var transactionalReplacementQueue = NavigationWriteQueue(
            maxCount: 2,
            maxPendingBytes: 5
        )
        assert(transactionalReplacementQueue.enqueueAtomically([
            NavigationWrite(
                data: Data([1, 2, 3]),
                label: "protected-batch"
            )
        ]), "a protected batch leaves one small replaceable slot")
        assert(transactionalReplacementQueue.enqueueCoalescing(
            NavigationWrite(
                data: Data([4]),
                label: "retained-state",
                onDrop: { retainedReplacementWasDropped = true },
                coalescingKey: "latest-state"
            ),
            prioritized: false
        ), "the first small replaceable state is admitted")
        assert(!transactionalReplacementQueue.enqueueCoalescing(
            NavigationWrite(
                data: Data([5, 6, 7]),
                label: "oversized-replacement",
                coalescingKey: "latest-state"
            ),
            prioritized: false
        ), "a larger replacement rejects transactionally at the byte ceiling")
        assert(!retainedReplacementWasDropped,
               "rejected replacement preserves the prior authoritative state")
        var transactionalReplacementWrites: [Data] = []
        transactionalReplacementQueue.flush(canSend: { true }) {
            transactionalReplacementWrites.append($0.data)
        }
        assertEqual(
            transactionalReplacementWrites,
            [Data([1, 2, 3]), Data([4])],
            "transactional rejection leaves the protected batch and old state intact"
        )

        var prioritizedQueue = NavigationWriteQueue(maxCount: 3)
        var droppedRegularWrite = false
        prioritizedQueue.enqueue(NavigationWrite(
            data: Data([1]),
            label: "regular-1",
            onDrop: { droppedRegularWrite = true }
        ))
        prioritizedQueue.enqueue(NavigationWrite(data: Data([2]), label: "regular-2"))
        prioritizedQueue.enqueue(NavigationWrite(data: Data([3]), label: "regular-3"))
        assert(prioritizedQueue.enqueuePrioritizedAtomically([
            NavigationWrite(data: Data([9]), label: "destination-status")
        ]), "a destination status uses its dedicated lane at bulk capacity")
        assert(!droppedRegularWrite,
               "priority admission does not evict ordinary traffic")
        assertEqual(prioritizedQueue.count, 4,
                    "the bounded priority lane is separate from bulk capacity")
        var prioritizedWrites: [Data] = []
        prioritizedQueue.flush(canSend: { true }) {
            prioritizedWrites.append($0.data)
        }
        assertEqual(prioritizedWrites,
                    [Data([9]), Data([1]), Data([2]), Data([3])],
                    "destination status is sent before queued ordinary traffic")

        var catalogAndStatusQueue = NavigationWriteQueue(maxCount: 3)
        assert(catalogAndStatusQueue.enqueueAtomically([
            NavigationWrite(data: Data([4]), label: "catalog-1"),
            NavigationWrite(data: Data([5]), label: "catalog-2"),
            NavigationWrite(data: Data([6]), label: "catalog-3")
        ]), "catalog batch can fill bulk capacity before priority traffic")
        var supersededStatusWasDropped = false
        assert(catalogAndStatusQueue.enqueuePrioritizedAtomically([
            NavigationWrite(
                data: Data([8]),
                label: "calculating-status",
                onDrop: { supersededStatusWasDropped = true },
                coalescingKey: "destination-status"
            )
        ]), "first priority status is admitted despite a full catalog lane")
        assert(catalogAndStatusQueue.enqueuePrioritizedAtomically([
            NavigationWrite(
                data: Data([9]),
                label: "terminal-status",
                coalescingKey: "destination-status"
            )
        ]), "new terminal status replaces an older queued status")
        assert(supersededStatusWasDropped,
               "priority replacement reports the superseded status")
        var catalogAndStatusWrites: [Data] = []
        catalogAndStatusQueue.flush(canSend: { true }) {
            catalogAndStatusWrites.append($0.data)
        }
        assertEqual(catalogAndStatusWrites,
                    [Data([9]), Data([4]), Data([5]), Data([6])],
                    "priority replacement preserves the complete catalog batch")

        var mixedPriorityQueue = NavigationWriteQueue(
            maxCount: 3,
            priorityMaxCount: 2
        )
        assert(mixedPriorityQueue.enqueueCoalescing(NavigationWrite(
            data: Data([7]),
            label: "workout-core",
            coalescingKey: "workout-telemetry-core"
        ), prioritized: true), "workout core uses one priority slot")
        var replacedDestinationStatusWasDropped = false
        assert(mixedPriorityQueue.enqueueCoalescing(NavigationWrite(
            data: Data([8]),
            label: "calculating-status",
            onDrop: { replacedDestinationStatusWasDropped = true },
            coalescingKey: "destination-status"
        ), prioritized: true), "calculating status uses the other priority slot")
        assert(mixedPriorityQueue.enqueueCoalescing(NavigationWrite(
            data: Data([9]),
            label: "terminal-status",
            coalescingKey: "destination-status"
        ), prioritized: true), "terminal status replaces only its predecessor")
        assert(replacedDestinationStatusWasDropped,
               "capacity-two replacement reports the superseded status")
        var mixedPriorityWrites: [Data] = []
        mixedPriorityQueue.flush(canSend: { true }) {
            mixedPriorityWrites.append($0.data)
        }
        assertEqual(mixedPriorityWrites, [Data([7]), Data([9])],
                    "unrelated workout priority survives latest-status replacement")

        var catalogWriteFailureWasReported = false
        var failureTrackingQueue = NavigationWriteQueue(maxCount: 1)
        assert(failureTrackingQueue.enqueueAtomically([
            NavigationWrite(
                data: Data([7]),
                label: "catalog",
                onWriteFailure: { catalogWriteFailureWasReported = true }
            )
        ]), "catalog failure callback is accepted with the atomic batch")
        failureTrackingQueue.flush(canSend: { true }) { write in
            write.onWriteFailure?()
        }
        assert(catalogWriteFailureWasReported,
               "atomic batch protection preserves the transport failure callback")

        var metricsQueue = NavigationWriteQueue(maxCount: 1)
        assert(metricsQueue.enqueueCoalescing(NavigationWrite(
            data: Data([1]),
            label: "gps-1",
            writeClass: .gpsPosition,
            coalescingKey: "gps"
        ), prioritized: false), "first replaceable state is accepted")
        assert(metricsQueue.enqueueCoalescing(NavigationWrite(
            data: Data([2]),
            label: "gps-2",
            writeClass: .gpsPosition,
            coalescingKey: "gps"
        ), prioritized: false), "new state replaces the stale state")
        assert(!metricsQueue.enqueueAtomically([
            NavigationWrite(data: Data([3]), label: "oversized-1"),
            NavigationWrite(data: Data([4]), label: "oversized-2")
        ]), "oversized atomic diagnostics fixture is rejected")
        metricsQueue.flush(canSend: { false }) { _ in
            assert(false, "backpressured queue must not write")
        }
        metricsQueue.noteRetryScheduled()
        metricsQueue.flush(canSend: { true }) { _ in }
        metricsQueue.enqueue(NavigationWrite(data: Data([5]), label: "clear"))
        metricsQueue.removeAll()

        let queueMetrics = metricsQueue.snapshotMetricsAndReset()
        assertEqual(NavigationWriteQueueMetrics.schemaVersion, 3,
                    "queue metrics schema is explicitly versioned")
        assertEqual(queueMetrics.enqueuedFrames, 3,
                    "queue metrics distinguish accepted frames")
        assertEqual(queueMetrics.flushedFrames, 1,
                    "queue metrics count transport writes")
        assertEqual(queueMetrics.rejectedFrames, 2,
                    "queue metrics count rejected atomic frames")
        assertEqual(queueMetrics.coalescedFrames, 1,
                    "queue metrics count superseded replaceable state")
        assertEqual(queueMetrics.coalescedFrames(for: .gpsPosition), 1,
                    "queue metrics attribute coalescing to GPS state")
        assertEqual(queueMetrics.clearedFrames, 1,
                    "queue metrics count disconnect-style clearing")
        assertEqual(queueMetrics.retrySchedules, 1,
                    "queue metrics count retry scheduling")
        assertEqual(queueMetrics.backpressureStops, 1,
                    "queue metrics count transport backpressure")
        assertEqual(queueMetrics.currentDepth, 0,
                    "queue metrics depth returns to zero")
        assertEqual(metricsQueue.metrics.enqueuedFrames, 0,
                    "queue interval metrics reset after a snapshot")
        assertEqual(metricsQueue.metrics.maxDepth, 0,
                    "an empty queue starts the next interval at zero depth")

        var byteQueue = NavigationWriteQueue(
            maxCount: 4,
            priorityMaxCount: 2,
            maxPendingBytes: 4,
            priorityMaxPendingBytes: 3
        )
        assert(byteQueue.enqueueAtomically([
            NavigationWrite(data: Data([1, 2]), label: "byte-1"),
            NavigationWrite(data: Data([3, 4]), label: "byte-2"),
        ]), "an atomic batch may fill the regular byte ceiling")
        assert(!byteQueue.enqueueAtomically([
            NavigationWrite(data: Data([5]), label: "byte-overflow")
        ]), "regular byte overflow rejects the entire new batch")
        assert(byteQueue.enqueuePrioritizedAtomically([
            NavigationWrite(data: Data([6, 7, 8]), label: "priority-bytes")
        ]), "the independent priority byte lane admits its exact ceiling")
        assert(!byteQueue.enqueuePrioritizedAtomically([
            NavigationWrite(data: Data([9]), label: "priority-overflow")
        ]), "priority byte overflow is rejected without eviction")
        assertEqual(byteQueue.pendingByteCount, 7,
                    "queue exposes the combined bounded byte footprint")

        var boundaryQueue = NavigationWriteQueue(maxCount: 3)
        boundaryQueue.enqueue(NavigationWrite(data: Data([6]), label: "pending-1"))
        boundaryQueue.enqueue(NavigationWrite(data: Data([7]), label: "pending-2"))
        let boundarySnapshot = boundaryQueue.snapshotMetricsAndReset()
        assertEqual(boundarySnapshot.enqueuedFrames, 2,
                    "the completed interval retains pre-boundary events")
        assertEqual(boundarySnapshot.currentDepth, 2,
                    "the completed interval reports pending queue depth")

        let nextBoundarySnapshot = boundaryQueue.snapshotMetricsAndReset()
        assertEqual(nextBoundarySnapshot.enqueuedFrames, 0,
                    "the next interval starts with cleared event counters")
        assertEqual(nextBoundarySnapshot.currentDepth, 2,
                    "the next interval retains pending queue depth")
        assertEqual(nextBoundarySnapshot.maxDepth, 2,
                    "the next interval starts at the existing queue depth")

        var boundaryWrites: [Data] = []
        boundaryQueue.flush(canSend: { _ in true }) { write in
            boundaryWrites.append(write.data)
        }
        assertEqual(boundaryWrites, [Data([6]), Data([7])],
                    "metrics snapshots do not mutate pending writes")
    }

    static func testGPSQueuePolicy() {
        assertEqual(GPSPositionWriteRouting.route(
            hasNativeWriteWithResponse: true,
            hasNativeWriteWithoutResponse: true,
            payloadLength: 36,
            protectionOverhead: 22,
            withResponseMaximum: 58,
            withoutResponseMaximum: 58
        ), .nativeWithResponse,
                    "protected 36-byte GPS quality packets fit the acknowledged route")
        assertEqual(GPSPositionWriteRouting.route(
            hasNativeWriteWithResponse: true,
            hasNativeWriteWithoutResponse: true,
            payloadLength: 30,
            protectionOverhead: 22,
            withResponseMaximum: 512,
            withoutResponseMaximum: 512
        ), .nativeWithResponse,
                    "map-driving GPS prefers acknowledged native delivery")
        assertEqual(GPSPositionWriteRouting.route(
            hasNativeWriteWithResponse: true,
            hasNativeWriteWithoutResponse: false,
            payloadLength: 30,
            protectionOverhead: 22,
            withResponseMaximum: 512,
            withoutResponseMaximum: 512
        ), .nativeWithResponse,
                    "GPS remains acknowledged when that is the only native transport")
        assertEqual(GPSPositionWriteRouting.route(
            hasNativeWriteWithResponse: false,
            hasNativeWriteWithoutResponse: false,
            payloadLength: 30,
            protectionOverhead: 22,
            withResponseMaximum: 512,
            withoutResponseMaximum: 512
        ), .navigationFallback,
                    "missing native GPS uses the reliable navigation endpoint")
        assertEqual(GPSPositionWriteRouting.route(
            hasNativeWriteWithResponse: true,
            hasNativeWriteWithoutResponse: true,
            payloadLength: 30,
            protectionOverhead: 22,
            withResponseMaximum: 20,
            withoutResponseMaximum: 512
        ), .nativeWithoutResponse,
                    "GPS uses native write-without-response only when acknowledgment is unavailable")
        assertEqual(GPSPositionWriteRouting.route(
            hasNativeWriteWithResponse: true,
            hasNativeWriteWithoutResponse: true,
            payloadLength: 30,
            protectionOverhead: 22,
            withResponseMaximum: 20,
            withoutResponseMaximum: 20
        ), .navigationFallback,
                    "insufficient native MTU falls back without dropping current GPS")

        let channelManager = BLEManager()
        let writeSession = AuthenticatedBLEWriteSession(
            ownerKey: Data((0..<32).map(UInt8.init)),
            deviceID: "00112233445566778899aabbccddeeff",
            clientNonce: "102132435465768798a9babbdcddedef",
            serverNonce: "ffeeddccbbaa99887766554433221100"
        )
        let gpsPayload = DeviceGPSPacketBuilder.data(
            lat: 1.3,
            lon: 103.8,
            heading: 45
        )
        let protectedGPS = channelManager.devicePayloadForTesting(
            gpsPayload,
            for: DeviceBLEProtocol.gpsPositionCharacteristicUUID,
            authenticatedWriteSession: writeSession
        )
        let protectedNavigation = channelManager.devicePayloadForTesting(
            gpsPayload,
            for: DeviceBLEProtocol.navigationCharacteristicUUID,
            authenticatedWriteSession: writeSession
        )
        let protectedScreenConfiguration = channelManager.devicePayloadForTesting(
            gpsPayload,
            for: DeviceBLEProtocol.screenConfigurationCharacteristicUUID,
            authenticatedWriteSession: writeSession
        )
        assertEqual(
            protectedGPS?.count,
            gpsPayload.count + AuthenticatedBLEWriteSession.frameOverhead,
            "native GPS capacity accounts for authenticated framing overhead"
        )
        assert(protectedGPS != protectedNavigation,
               "native GPS uses its characteristic-bound authenticated channel")
        assertEqual(
            protectedScreenConfiguration?.count,
            gpsPayload.count + AuthenticatedBLEWriteSession.frameOverhead,
            "screen configuration uses the protected owner transport"
        )
        assert(protectedScreenConfiguration != protectedNavigation,
               "screen configuration has an independent replay sequence")

        var transportReady = false
        var queue = NavigationWriteQueue(maxCount: 4, priorityMaxCount: 2)
        func gpsWrite(_ value: UInt8) -> NavigationWrite {
            NavigationWrite(
                data: Data([value]),
                label: "gps-\(value)",
                transportCanSend: { transportReady },
                transportExpectsWriteResponse: false,
                writeClass: .gpsPosition,
                coalescingKey: DeviceBLEProtocol.gpsPositionCoalescingKey
            )
        }

        assert(queue.enqueueCoalescing(gpsWrite(1), prioritized: false),
               "first GPS state enters the regular lane")
        assert(queue.enqueueCoalescing(gpsWrite(2), prioritized: false),
               "second GPS state replaces the first pending state")
        assert(queue.enqueueAtomically([
            NavigationWrite(
                data: Data([40]),
                label: "route-1",
                writeClass: .route
            ),
            NavigationWrite(
                data: Data([41]),
                label: "route-2",
                writeClass: .route
            )
        ]), "protected route chunks are admitted atomically")
        assert(queue.enqueueCoalescing(NavigationWrite(
            data: Data([9]),
            label: "maneuver",
            transportCanSend: { true },
            transportExpectsWriteResponse: true,
            writeClass: .navigationSnapshot,
            coalescingKey: DeviceBLEProtocol.navigationSnapshotCoalescingKey
        ), prioritized: true), "complete maneuver state enters the priority lane")

        var sent: [Data] = []
        queue.flush(canSend: { write in
            write.transportCanSend?() ?? true
        }, maxWrites: 1) { sent.append($0.data) }
        assertEqual(sent, [Data([9])],
                    "maneuver state is delivered ahead of stalled GPS and route traffic")

        queue.flush(canSend: { write in
            write.transportCanSend?() ?? true
        }) { _ in
            assert(false, "write-without-response backpressure must stop GPS dequeue")
        }
        assert(queue.enqueueCoalescing(gpsWrite(3), prioritized: false),
               "latest GPS replaces the stalled pending value")
        assert(queue.enqueueCoalescing(gpsWrite(4), prioritized: false),
               "another GPS update still leaves only one pending position")

        transportReady = true
        queue.flush(canSend: { write in
            write.transportCanSend?() ?? true
        }) { sent.append($0.data) }
        assertEqual(sent, [Data([9]), Data([40]), Data([41]), Data([4])],
                    "recovery preserves the atomic route and sends only latest GPS state")
        assertEqual(queue.metrics.coalescedFrames(for: .gpsPosition), 3,
                    "GPS replacements are attributed separately in diagnostics")

        var priorityCapacityQueue = NavigationWriteQueue(
            maxCount: 1,
            priorityMaxCount: 6
        )
        assert(priorityCapacityQueue.enqueuePrioritizedAtomically([
            NavigationWrite(
                data: Data([20]),
                label: "workout-core",
                writeClass: .workoutTelemetry,
                coalescingKey:
                    DeviceBLEProtocol.workoutTelemetryCoreCoalescingKey
            ),
            NavigationWrite(
                data: Data([21]),
                label: "workout-extended",
                writeClass: .workoutTelemetry,
                coalescingKey:
                    DeviceBLEProtocol.workoutTelemetryExtendedCoalescingKey
            )
        ]), "complete workout pair retains its existing priority transaction")
        assert(priorityCapacityQueue.enqueueCoalescing(NavigationWrite(
            data: Data([22]),
            label: "destination-status",
            writeClass: .transfer,
            coalescingKey: "destination-status"
        ), prioritized: true), "destination status retains its priority slot")
        assert(priorityCapacityQueue.enqueueCoalescing(NavigationWrite(
            data: Data([23]),
            label: "maneuver",
            writeClass: .navigationSnapshot,
            coalescingKey: DeviceBLEProtocol.navigationSnapshotCoalescingKey
        ), prioritized: true), "maneuver has a dedicated fourth priority slot")
        assert(priorityCapacityQueue.enqueueCoalescing(NavigationWrite(
            data: Data([24]),
            label: "transfer-control",
            writeClass: .transfer,
            coalescingKey: "transfer.map.control"
        ), prioritized: true), "transfer control has a dedicated fifth priority slot")
        assert(priorityCapacityQueue.enqueueCoalescing(NavigationWrite(
            data: Data([25]),
            label: "transfer-status",
            writeClass: .transfer,
            coalescingKey: "transfer.device.status"
        ), prioritized: true), "transfer status has a dedicated sixth priority slot")
        assertEqual(priorityCapacityQueue.count, 6,
                    "workout, navigation, and transfer priority traffic coexist")
        assert(!priorityCapacityQueue.enqueuePrioritizedAtomically([
            NavigationWrite(
                data: Data([28]),
                label: "issue-marker",
                writeClass: .transfer
            )
        ]), "an unkeyed issue marker cannot evict active priority controls")
        assertEqual(priorityCapacityQueue.count, 6,
                    "a rejected marker preserves every active priority control")
        assert(priorityCapacityQueue.enqueuePrioritizedAtomically([
            NavigationWrite(
                data: Data([26]),
                label: "new-workout-core",
                writeClass: .workoutTelemetry,
                coalescingKey:
                    DeviceBLEProtocol.workoutTelemetryCoreCoalescingKey
            ),
            NavigationWrite(
                data: Data([27]),
                label: "new-workout-extended",
                writeClass: .workoutTelemetry,
                coalescingKey:
                    DeviceBLEProtocol.workoutTelemetryExtendedCoalescingKey
            )
        ]), "new workout pair replaces only its prior complete pair")
        var priorityCapacityWrites: [Data] = []
        priorityCapacityQueue.flush(canSend: { true }) {
            priorityCapacityWrites.append($0.data)
        }
        assertEqual(
            priorityCapacityWrites,
            [
                Data([22]), Data([23]), Data([24]), Data([25]),
                Data([26]), Data([27])
            ],
            "workout replacement preserves navigation and transfer priority state"
        )
        assertEqual(
            priorityCapacityQueue.metrics.coalescedFrames(
                for: .workoutTelemetry
            ),
            2,
            "atomic workout replacement is recorded as class coalescing"
        )

        var dropMetricsQueue = NavigationWriteQueue(maxCount: 1)
        dropMetricsQueue.enqueue(NavigationWrite(
            data: Data([30]),
            label: "old-gps",
            writeClass: .gpsPosition
        ))
        assert(dropMetricsQueue.enqueue(NavigationWrite(
            data: Data([31]),
            label: "new-setting",
            writeClass: .settingsControl
        )), "ordinary overflow evicts the oldest packet")
        assertEqual(dropMetricsQueue.metrics.droppedFrames(for: .gpsPosition), 1,
                    "drop metrics attribute capacity eviction to packet class")

        var uptime: TimeInterval = 10
        var ageQueue = NavigationWriteQueue(
            maxCount: 1,
            now: { uptime }
        )
        assert(ageQueue.enqueueCoalescing(gpsWrite(5), prioritized: false),
               "age fixture admits one pending GPS state")
        uptime = 10.25
        ageQueue.noteRetryScheduled()
        uptime = 10.5
        assert(ageQueue.enqueueCoalescing(gpsWrite(6), prioritized: false),
               "coalescing retains the active transport retry interval")
        uptime = 11
        assertEqual(ageQueue.metrics.oldestPendingAgeMs, 500,
                    "oldest age follows the newest pending GPS replacement")
        assertEqual(ageQueue.metrics.retryAgeMs, 750,
                    "retry age survives replacement while backpressure remains active")
    }

    static func testRendererBenchmarkProtocol() {
        let fixtureURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Resources/renderer-benchmark-shanghai-v1.json"
        )
        guard let fixtureData = try? Data(contentsOf: fixtureURL),
              let fixture = try? RendererBenchmarkFixture.decode(fixtureData) else {
            assert(false, "checked-in renderer benchmark fixture decodes")
            return
        }
        assertEqual(fixture.id, "shanghai-jingan-renderer-v1",
                    "renderer benchmark keeps its pinned fixture identity")
        assertEqual(fixture.cadenceHz, 1,
                    "renderer benchmark fixture stays at exactly 1 Hz")
        assertEqual(fixture.points.count, 120,
                    "renderer benchmark fixture retains the full Shanghai loop")
        assertEqual(fixture.points.map(\.latitude).min(), 31.2245400,
                    "renderer benchmark loop stays south of Jing'an Temple")
        assertEqual(fixture.points.map(\.latitude).max(), 31.2258900,
                    "renderer benchmark loop stays north of Jing'an Temple")
        assertEqual(fixture.points.map(\.longitude).min(), 121.4409173,
                    "renderer benchmark loop starts just east of Jing'an Temple")
        assertEqual(fixture.points.map(\.longitude).max(), 121.4436673,
                    "renderer benchmark loop stays in the Jing'an neighborhood")
        assert(
            !RendererBenchmarkCleanupPolicy.requiresCurrentProfileRestore(
                after: .current
            ),
            "an already-current ordinary replay does not queue redundant cleanup"
        )
        for profile in RendererBenchmarkProfile.allCases
            where profile != .current {
            assert(
                RendererBenchmarkCleanupPolicy.requiresCurrentProfileRestore(
                    after: profile
                ),
                "a non-current ordinary replay restores the production profile"
            )
        }
        guard let broadMapBounds = OfflineMapPreviewBounds(coordinates: [
            121.4403621, 31.2158861, 121.4743744, 31.2449696,
        ]),
        let broadCoverage = RendererBenchmarkRouteCoverage(
            fixture: fixture,
            mapBounds: broadMapBounds
        ) else {
            assert(false, "renderer benchmark evaluates valid map coverage")
            return
        }
        assert(broadCoverage.coversEntireRoute,
               "signed benchmark map bounds cover the Jing'an Temple fixture")
        assertEqual(broadCoverage.firstOutsidePointIndex, nil,
                    "covered fixture has no rejected sample")

        guard let narrowMapBounds = OfflineMapPreviewBounds(coordinates: [
            121.4410, 31.2248, 121.4420, 31.2254,
        ]),
        let narrowCoverage = RendererBenchmarkRouteCoverage(
            fixture: fixture,
            mapBounds: narrowMapBounds
        ) else {
            assert(false, "renderer benchmark evaluates narrow map coverage")
            return
        }
        assert(!narrowCoverage.coversEntireRoute,
               "narrow map bounds reject the full Jing'an Temple fixture")
        assertEqual(narrowCoverage.firstOutsidePointIndex, 0,
                    "coverage reports the first rejected fixture sample")
        assertEqual(
            narrowCoverage.failureDescription(mapBounds: narrowMapBounds),
            "The active signed map does not cover the pinned Shanghai route. " +
                "map=[121.4410000,31.2248000,121.4420000,31.2254000] " +
                "route=[121.4409173,31.2245400,121.4436673,31.2258900] " +
                "firstOutside=0:(121.4409173,31.2250400)",
            "coverage failure exposes only bounded map and route coordinates"
        )
        let shortFixture = Data(
            #"{"schema":1,"id":"short","cadenceHz":1,"nominalSpeedMetersPerSecond":4,"points":[{"latitude":31.2,"longitude":121.4},{"latitude":31.2001,"longitude":121.4001}]}"#.utf8
        )
        assert(
            (try? RendererBenchmarkFixture.decode(shortFixture)) == nil,
            "renderer replay rejects fixtures shorter than the declared 60-second window"
        )

        let fixtureHash = Data(SHA256.hash(data: fixtureData))
        assertEqual(
            fixtureHash.map { String(format: "%02x", $0) }.joined(),
            "0fec6228e89cdb6841b971226c5fdedcc5e711dcb9b0e72bcaf95da4f6452f64",
            "fixture edits require an explicit pinned-hash update"
        )
        guard let geometry = RendererBenchmarkRouteGeometry.data(
            fixture: fixture,
            sampleIndex: 119
        ) else {
            assert(false, "renderer benchmark geometry encodes across loop boundary")
            return
        }
        assertEqual(geometry.count, 164,
                    "40 renderer route points use the bounded wire payload")
        assertEqual(
            readInt32LE(geometry, offset: 0),
            Int32(fixture.points[119].latitude * 1_000_000),
            "renderer geometry starts at the selected fixture sample"
        )

        guard let marker = RendererBenchmarkMarkerPacket.data(
            fixtureSHA256: fixtureHash,
            sampleIndex: 119,
            sampleCount: fixture.points.count,
            loop: 0x1234_5678
        ) else {
            assert(false, "valid renderer benchmark marker encodes")
            return
        }
        assertEqual(marker.count, 44, "renderer marker has the firmware frame size")
        assertEqual(String(data: marker.prefix(4), encoding: .utf8), "RBM1",
                    "renderer marker prefix stays firmware-compatible")
        assertEqual(readUInt16LE(marker, offset: 36), 119,
                    "renderer marker carries its sample index")
        assertEqual(readUInt16LE(marker, offset: 38), 120,
                    "renderer marker carries fixture sample count")
        assertEqual(readUInt32LE(marker, offset: 40), 0x1234_5678,
                    "renderer marker carries replay loop")

        let replayGPS = DeviceGPSPacketBuilder.data(
            lat: fixture.points[119].latitude,
            lon: fixture.points[119].longitude,
            heading: 90,
            speedMetersPerSecond: fixture.nominalSpeedMetersPerSecond,
            altitudeMeters: 8,
            distanceTraveledMeters: 119,
            elapsedSeconds: 119,
            routeRemainingMeters: 4,
            horizontalAccuracyMeters: 3,
            locationTimestamp: Date(timeIntervalSince1970: 1_700_000_000),
            includeRideDetectionQuality: true
        )
        guard let sample = RendererBenchmarkSamplePacket.data(
            gpsPosition: replayGPS,
            marker: marker
        ) else {
            assert(false, "valid renderer benchmark sample encodes")
            return
        }
        assertEqual(sample.count, 85,
                    "one protected write contains a 36-byte GPS and marker")
        assertEqual(String(data: sample.prefix(4), encoding: .utf8), "RBS1",
                    "atomic renderer sample uses the negotiated prefix")
        assertEqual(sample[4], 36,
                    "atomic renderer sample bounds its GPS member")
        assertEqual(String(data: sample[41..<45], encoding: .utf8), "RBM1",
                    "marker follows GPS in the same transport payload")
        assert(
            RendererBenchmarkSamplePacket.data(
                gpsPosition: Data(repeating: 0, count: 35),
                marker: marker
            ) == nil,
            "non-canonical GPS members fail closed"
        )

        guard let window = RendererBenchmarkWindowPacket.data(
            profile: .medium,
            repeatNumber: 7,
            runNonce: 0x0102_0304_0506_0708,
            fixtureSHA256: fixtureHash,
            fixtureID: fixture.id
        ) else {
            assert(false, "valid ordinary renderer window encodes")
            return
        }
        assertEqual(String(data: window.prefix(4), encoding: .utf8), "RBW1",
                    "ordinary renderer window prefix stays firmware-compatible")
        assertEqual(window[4], 1, "ordinary renderer window carries schema 1")
        assertEqual(window[5], RendererBenchmarkProfile.medium.rawValue,
                    "ordinary renderer window carries the selected profile")
        assertEqual(readUInt16LE(window, offset: 6), 7,
                    "ordinary renderer window carries repeat number")
        assertEqual(Array(window[8..<16]),
                    [8, 7, 6, 5, 4, 3, 2, 1],
                    "ordinary renderer run nonce is little-endian")
        assertEqual(Int(window[48]), fixture.id.utf8.count,
                    "ordinary renderer window bounds its route identity")

        let body = Data(
            #"{"ok":true,"schema":1,"identity":{},"memory":{},"render":{}}"#.utf8
        )
        var reassembler = RendererDiagnosticsChunkReassembler()
        let chunks = stride(from: 0, to: body.count, by: 17).map {
            body.subdata(in: $0..<min($0 + 17, body.count))
        }
        var completedBody: Data?
        for index in chunks.indices.reversed() {
            var frame = Data(DeviceBLEProtocol.rendererMetricsChunkPrefix.utf8)
            frame.append(9)
            frame.append(UInt8(index))
            frame.append(UInt8(chunks.count))
            frame.append(chunks[index])
            if case let .complete(reassembled)? = reassembler.consume(frame) {
                completedBody = reassembled
            }
        }
        assertEqual(completedBody, body,
                    "out-of-order renderer chunks reassemble deterministically")
        assert(
            RendererDiagnosticsSnapshotEnvelope.normalizedJSONString(body) != nil,
            "shared renderer snapshot envelope validates"
        )
        var interruptedReassembler = RendererDiagnosticsChunkReassembler()
        var firstInterruptedChunk = Data(
            DeviceBLEProtocol.rendererMetricsChunkPrefix.utf8
        )
        firstInterruptedChunk.append(contentsOf: [3, 0, 2])
        firstInterruptedChunk.append(contentsOf: body.prefix(10))
        assertEqual(
            interruptedReassembler.consume(firstInterruptedChunk),
            .pending,
            "a partial renderer snapshot waits for its remaining chunks"
        )
        assertEqual(
            interruptedReassembler.consume(firstInterruptedChunk),
            .rejected,
            "duplicate renderer chunks fail closed and clear partial state"
        )
        assertEqual(
            interruptedReassembler.consume(firstInterruptedChunk),
            .pending,
            "a fresh renderer transfer can start after duplicate rejection"
        )
        assertEqual(
            interruptedReassembler.consume(
                Data(DeviceBLEProtocol.rendererMetricsChunkPrefix.utf8)
            ),
            .rejected,
            "malformed renderer chunks clear partial state"
        )
        guard let ordinaryCapture = RendererOrdinaryDiagnosticsCapture.json(
            fixtureID: fixture.id,
            fixtureSHA256: fixtureHash,
            snapshots: [String(decoding: body, as: UTF8.self)],
            generatedAt: Date(timeIntervalSince1970: 0)
        ),
              let ordinaryObject = try? JSONSerialization.jsonObject(
                with: Data(ordinaryCapture.utf8)
              ) as? [String: Any],
              let ordinarySnapshots = ordinaryObject["snapshots"] as? [Any]
        else {
            assert(false, "ordinary diagnostics capture exports valid JSON")
            return
        }
        assertEqual(
            ordinaryObject["kind"] as? String,
            "ordinary-renderer-diagnostics",
            "ordinary capture is machine-identifiable"
        )
        assertEqual(ordinarySnapshots.count, 1,
                    "ordinary capture retains validated snapshots")

        let manager = BLEManager()
        var cap2 = Data(DeviceBLEProtocol.deviceCapabilitiesV2Prefix.utf8)
        cap2.append(contentsOf: [1, 0, 0, 0x84, 0])
        assert(manager.handleDeviceCapabilitiesNotification(cap2),
               "renderer diagnostics CAP2 response is consumed")
        assert(manager.supportsRendererDiagnostics,
               "CAP2 bit 18 enables renderer diagnostics")
        assert(manager.supportsRendererBenchmarkSample,
               "CAP2 bit 23 enables atomic renderer replay samples")
        manager.isConnected = true
        manager.isNavigationReady = true
        var writes: [Data] = []
        manager.installNavigationWriteEndpoint(NavigationWriteEndpoint(
            maximumWriteLength: 185,
            canSend: { true },
            write: { writes.append($0) }
        ))
        assert(manager.beginRendererBenchmarkWindow(
            profile: .medium,
            repeatNumber: 7,
            runNonce: 0x0102_0304_0506_0708,
            fixtureSHA256: fixtureHash,
            fixtureID: fixture.id
        ), "BLE manager queues an ordinary renderer benchmark window")
        assertEqual(String(data: writes.last?.prefix(4) ?? Data(), encoding: .utf8),
                    "RBW1", "renderer window uses the authenticated navigation fallback")
        assert(manager.sendRendererBenchmarkMarker(
            fixtureSHA256: fixtureHash,
            sampleIndex: 1,
            sampleCount: fixture.points.count,
            loop: 2
        ), "BLE manager queues renderer benchmark markers")
        assertEqual(String(data: writes.last?.prefix(4) ?? Data(), encoding: .utf8),
                    "RBM1", "renderer marker uses the authenticated navigation fallback")
        assert(manager.requestRendererDiagnosticsSnapshot(),
               "BLE manager queues an explicit metrics request")
        assertEqual(String(data: writes.last?.prefix(4) ?? Data(), encoding: .utf8),
                    "RDMS", "renderer metrics request uses the shared prefix")

        var direct = Data(DeviceBLEProtocol.rendererMetricsResponsePrefix.utf8)
        var partial = Data(DeviceBLEProtocol.rendererMetricsChunkPrefix.utf8)
        partial.append(contentsOf: [5, 0, 2])
        partial.append(contentsOf: body.prefix(10))
        assert(manager.handleRendererDiagnosticsNotification(partial),
               "BLE manager accepts a partial renderer snapshot")
        direct.append(body)
        assert(manager.handleRendererDiagnosticsNotification(direct),
               "BLE manager consumes direct renderer snapshots")
        assertEqual(manager.rendererDiagnosticsRevision, 1,
                    "valid renderer snapshots advance the observable revision")
        var staleRemainder = Data(
            DeviceBLEProtocol.rendererMetricsChunkPrefix.utf8
        )
        staleRemainder.append(contentsOf: [5, 1, 2])
        staleRemainder.append(contentsOf: body.dropFirst(10))
        assert(manager.handleRendererDiagnosticsNotification(staleRemainder),
               "stale chunk remainder is consumed as a new incomplete stream")
        assertEqual(manager.rendererDiagnosticsRevision, 1,
                    "a newer direct snapshot invalidates older partial chunks")
    }


    static func testRendererBenchmarkAtomicDelivery() {
        // Full-size atomic samples use the same protected native routing as
        // ordinary GPS, including MTU boundaries and legacy compatibility.
        for (withResponse, withoutResponse, acknowledgedLimit, creditLimit, expected) in [
            (true, true, 107, 107, GPSPositionWriteRoute.nativeWithResponse),
            (true, false, 107, 0, .nativeWithResponse),
            (false, true, 0, 107, .nativeWithoutResponse),
            (true, true, 106, 107, .nativeWithoutResponse),
            (true, true, 106, 106, .navigationFallback),
            (false, false, 512, 512, .navigationFallback),
        ] {
            assertEqual(GPSPositionWriteRouting.route(
                hasNativeWriteWithResponse: withResponse,
                hasNativeWriteWithoutResponse: withoutResponse,
                payloadLength: 85, protectionOverhead: 22,
                withResponseMaximum: acknowledgedLimit,
                withoutResponseMaximum: creditLimit
            ), expected, "atomic replay respects native properties and protected MTU")
        }
        let manager = BLEManager()
        manager.isConnected = true
        manager.isNavigationReady = true
        var ready = false
        var writes: [Data] = []
        manager.installNavigationWriteEndpoint(NavigationWriteEndpoint(
            maximumWriteLength: 185,
            expectsWriteResponse: false,
            canSend: { ready },
            write: { writes.append($0) }
        ))
        let hash = Data(repeating: 0x12, count: 32)
        func send(_ index: Int) -> Bool {
            manager.sendRendererBenchmarkSample(
                gpsPosition: Data(repeating: UInt8(index), count: 36),
                fixtureSHA256: hash, sampleIndex: index,
                sampleCount: 120, loop: 0
            )
        }
        assert(!send(0), "atomic replay requires negotiated firmware capability")
        var cap2 = Data(DeviceBLEProtocol.deviceCapabilitiesV2Prefix.utf8)
        cap2.append(contentsOf: [1, 0, 0, 0x84, 0])
        assert(manager.handleDeviceCapabilitiesNotification(cap2),
               "atomic replay capability is consumed")
        assert(!send(0), "atomic replay requires the exclusive GPS lease")
        guard let lease = manager.beginDeviceGPSOverride() else {
            assert(false, "atomic replay acquires GPS lease")
            return
        }
        assert(send(1), "first complete GPS and marker queue together")
        assert(send(2), "latest complete sample replaces a backpressured sample")
        assertEqual(writes.count, 0, "transport credit is respected")
        ready = true
        manager.flushPendingNavigationWritesForTesting()
        assertEqual(writes.count, 1, "only the newest atomic sample is dispatched")
        assertEqual(String(data: writes[0].prefix(4), encoding: .utf8), "RBS1",
                    "native replay preserves atomic framing")
        assertEqual(writes[0][5], 2, "latest GPS is paired with latest marker")
        assertEqual(readUInt16LE(writes[0], offset: 77), 2,
                    "marker index matches its GPS inside the same payload")
        ready = false
        assert(send(3), "another sample can wait for credit")
        manager.endDeviceGPSOverride(lease)
        ready = true
        manager.flushPendingNavigationWritesForTesting()
        assertEqual(writes.filter {
            String(data: $0.prefix(4), encoding: .utf8) == "RBS1"
        }.count, 1, "stop discards pending replay state")
        assert(writes.count > 1, "stop preserves unrelated setup traffic")
        assert(!send(4), "ended lease cannot emit stale replay")

        let acknowledged = BLEManager()
        assert(acknowledged.handleDeviceCapabilitiesNotification(cap2),
               "acknowledged replay negotiates the same atomic capability")
        acknowledged.isConnected = true
        acknowledged.isNavigationReady = true
        var acknowledgedWrites: [Data] = []
        acknowledged.installNavigationWriteEndpoint(NavigationWriteEndpoint(
            maximumWriteLength: 185, expectsWriteResponse: true,
            canSend: { true }, write: { acknowledgedWrites.append($0) }
        ))
        guard let acknowledgedLease = acknowledged.beginDeviceGPSOverride() else {
            assert(false, "acknowledged replay obtains exclusive GPS lease")
            return
        }
        func sendAcknowledged(_ index: Int) -> Bool {
            acknowledged.sendRendererBenchmarkSample(
                gpsPosition: Data(repeating: UInt8(index), count: 36),
                fixtureSHA256: hash, sampleIndex: index, sampleCount: 120, loop: 0
            )
        }
        assert(sendAcknowledged(1), "acknowledged native replay is supported")
        assert(acknowledged.hasPendingATTWriteForTesting,
               "atomic replay enters the shared ATT response wait")
        assert(sendAcknowledged(2) && sendAcknowledged(3),
               "ticks during ATT wait retain the newest complete sample")
        assertEqual(acknowledgedWrites.count, 1,
                    "no sample bypasses the outstanding ATT response")
        acknowledged.completeNavigationWriteForTesting(error: nil)
        assertEqual(acknowledgedWrites.count, 2,
                    "next sample progresses on ATT completion without a credit callback")
        assertEqual(acknowledgedWrites[1][5], 3,
                    "acknowledged coalescing retains the latest GPS")
        assertEqual(readUInt16LE(acknowledgedWrites[1], offset: 77), 3,
                    "acknowledged coalescing keeps GPS and marker paired")
        assert(sendAcknowledged(4), "a later tick waits behind the second ATT write")
        acknowledged.endDeviceGPSOverride(acknowledgedLease)
        acknowledged.completeNavigationWriteForTesting(error: nil)
        assertEqual(acknowledgedWrites.count, 2,
                    "Stop drops pending samples without replaying completed writes")
        assert(!acknowledged.hasPendingATTWriteForTesting,
               "the final ATT completion releases the writer")
        assert(!sendAcknowledged(5), "stopped acknowledged replay cannot emit")

        var queue = NavigationWriteQueue(maxCount: 8)
        _ = queue.enqueueCoalescing(NavigationWrite(
            data: Data([1]), label: "one", writeClass: .gpsPosition,
            coalescingKey: "sample"
        ), prioritized: false)
        _ = queue.snapshotMetricsAndReset()
        _ = queue.enqueueCoalescing(NavigationWrite(
            data: Data([2]), label: "two", writeClass: .gpsPosition,
            coalescingKey: "sample"
        ), prioritized: false)
        assertEqual(queue.cumulativeMetrics.enqueuedFrames, 2,
                    "benchmark counters survive logging interval reset")
        assertEqual(queue.cumulativeMetrics.coalescedFrames, 1,
                    "cumulative metrics retain coalescing")
        _ = queue.snapshotMetricsAndReset()
        assertEqual(queue.cumulativeMetrics.enqueuedFrames, 2,
                    "repeated snapshots do not double-count")
        assertEqual(queue.cumulativeMetrics.currentDepth, 1,
                    "cumulative queue depth remains a live gauge")
    }

    static func testRouteSnapshotManagerAdmission() {
        let manager = BLEManager()
        manager.isConnected = true
        manager.isNavigationReady = true
        var writes: [Data] = []
        manager.installNavigationWriteEndpoint(NavigationWriteEndpoint(
            maximumWriteLength: 185, expectsWriteResponse: true,
            canSend: { true }, write: { writes.append($0) }
        ))
        assert(manager.enqueueRouteSnapshotForTesting(Data([1])), "first route enters ATT")
        let originalID = manager.rendererBenchmarkBLETransportEvidence().inFlightWriteID
        for index in 2...100 {
            assert(manager.enqueueRouteSnapshotForTesting(Data([UInt8(index)])),
                   "new unsent route replaces obsolete snapshot through real admission")
        }
        let blocked = manager.rendererBenchmarkBLETransportEvidence()
        assertEqual(writes.count, 1, "route replacement cannot bypass ATT wait")
        assertEqual(blocked.inFlightWriteID, originalID, "pending identity unchanged")
        assertEqual(blocked.queueDepth, 1, "manager bounds pending route backlog")
        assertEqual(blocked.routeCoalescedFrames, 98, "manager uses snapshot admission")
        manager.completeNavigationWriteForTesting(error: nil)
        assertEqual(writes, [Data([1]), Data([100])], "only newest unsent route recovers")
        assert(manager.enqueueRouteSnapshotForTesting(Data()), "empty clear remains admitted")
        assert(manager.enqueueRouteSnapshotForTesting(Data([101])), "route after clear")
        assert(manager.enqueueRouteSnapshotForTesting(Data([102])), "replace only after clear")
        manager.completeNavigationWriteForTesting(error: nil)
        assertEqual(writes.last, Data(), "clear boundary is not coalesced away")
        manager.completeNavigationWriteForTesting(error: nil)
        assertEqual(writes.last, Data([102]), "latest route follows clear")
        manager.completeNavigationWriteForTesting(error: nil)
        assert(!manager.hasPendingATTWriteForTesting, "writer drains normally")
    }

    static func testATTWriteSubmissionEvidence() {
        let manager = BLEManager()
        manager.isConnected = true
        manager.isNavigationReady = true
        manager.installNavigationWriteEndpoint(NavigationWriteEndpoint(
            maximumWriteLength: 185, expectsWriteResponse: true,
            canSend: { true }, write: { _ in }
        ))
        assert(manager.requestDeviceCapabilities(), "diagnostic test queues an ATT write")
        let prepared = manager.rendererBenchmarkBLETransportEvidence()
        guard let writeID = prepared.inFlightWriteID else {
            assert(false, "ATT preparation assigns a correlation ID")
            return
        }
        assertEqual(prepared.inFlightSubmissionStage, .prepared,
                    "dequeuing is not proof of CoreBluetooth submission")
        manager.noteATTWriteSubmissionForTesting(
            writeID: writeID, stage: .submitted, matchingCharacteristic: false
        )
        assertEqual(manager.rendererBenchmarkBLETransportEvidence().inFlightSubmissionStage,
                    .prepared, "a different characteristic cannot tag this write")
        manager.noteATTWriteSubmissionForTesting(writeID: writeID, stage: .callingCoreBluetooth)
        assertEqual(manager.rendererBenchmarkBLETransportEvidence().inFlightSubmissionStage,
                    .callingCoreBluetooth, "API entry is distinct from return")
        manager.noteATTWriteSubmissionForTesting(writeID: writeID, stage: .submitted)
        manager.timeoutATTWriteForTesting()
        let timedOut = manager.rendererBenchmarkBLETransportEvidence()
        assert(timedOut.inFlightWriteID == nil && timedOut.lastTimedOutWriteID == writeID,
               "timeout evidence survives clearing the pending write")
        assertEqual(timedOut.lastTimedOutSubmissionStage, .submitted,
                    "timeout records that CoreBluetooth returned without an ACK")
        let timing = timedOut.lastWriteTiming!
        assertEqual(timing.writeID, writeID, "timing uses the real pending ATT identity")
        assert(timing.apiEntryAtUptimeMs != nil && timing.apiReturnAtUptimeMs != nil,
               "actual manager stage transitions retain API timestamps")
        assert(timing.delegateEntryAtUptimeMs == nil,
               "timeout does not invent a delegate callback")
        assertEqual(timing.outcome, "timeout", "timing retains completion reason")
        assert(timedOut.slowestWriteTiming != nil, "tail evidence survives pending-slot removal")
        assert(manager.requestDeviceCapabilities(), "next ATT write starts independently")
        manager.noteATTWriteSubmissionForTesting(writeID: writeID, stage: .submitted)
        assertEqual(manager.rendererBenchmarkBLETransportEvidence().inFlightSubmissionStage,
                    .prepared, "a delayed return cannot mark a successor write submitted")
        manager.ignoreATTWriteCallbackForTesting()
        let next = manager.rendererBenchmarkBLETransportEvidence()
        assertEqual(next.ignoredWriteCallbacks, 1, "unmatched callbacks are counted")
        assertEqual(next.lastTimedOutSubmissionStage, .submitted,
                    "new activity preserves the last timeout evidence")
        guard let nextID = next.inFlightWriteID else { return }
        manager.noteATTWriteSubmissionForTesting(writeID: nextID, stage: .rejectedBeforeSubmission)
        manager.timeoutATTWriteForTesting()
        let rejected = manager.rendererBenchmarkBLETransportEvidence()
        assertEqual(rejected.lastTimedOutSubmissionStage, .rejectedBeforeSubmission,
                    "a local preparation failure is distinguishable from a missing ACK")
        guard let encoded = try? JSONEncoder().encode(rejected),
              var legacy = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        else { assert(false, "submission evidence encodes"); return }
        assert(RendererBenchmarkEvidenceSecurityPolicy.isSecretFree(jsonData: encoded),
               "submission evidence contains no credentials or packet contents")
        for key in ["inFlightWriteID", "inFlightSubmissionStage", "lastTimedOutWriteID",
                    "lastTimedOutSubmissionStage", "ignoredWriteCallbacks",
                    "lastWriteTiming", "slowestWriteTiming"] {
            legacy.removeValue(forKey: key)
        }
        let legacyData = try! JSONSerialization.data(withJSONObject: legacy)
        let decoded = try! JSONDecoder().decode(RendererBenchmarkBLETransportEvidence.self,
                                                from: legacyData)
        assert(decoded.lastTimedOutSubmissionStage == nil && decoded.ignoredWriteCallbacks == nil,
               "legacy evidence remains unknown rather than inventing submission state")
        assert(decoded.lastWriteTiming == nil && decoded.slowestWriteTiming == nil,
               "older app traces need no new timing fields")
        for key in ["attemptId", "connectionGeneration", "class", "bytes", "phase", "reason", "kind"] {
            assert(RideDiagnosticsFieldPolicy.isAllowed(key),
                   "submission trace metadata survives the recorder privacy filter")
        }
    }

    static func testNavigationDrainIncludesAcknowledgement() {
        let manager = BLEManager()
        manager.isConnected = true
        manager.isNavigationReady = true
        manager.installNavigationWriteEndpoint(NavigationWriteEndpoint(
            maximumWriteLength: 20,
            expectsWriteResponse: true,
            canSend: { true },
            write: { _ in }
        ))
        assert(manager.requestDeviceCapabilities(), "setup request queues")
        assert(manager.navigationHasUnsettledWritesForTesting,
               "drain must include the outstanding ATT acknowledgement")
        manager.completeNavigationWriteForTesting(error: nil)
        assert(!manager.navigationHasUnsettledWritesForTesting,
               "setup settles only after its acknowledgement")
    }

    static func testDeviceNetworkJoinTimeoutPolicy() {
        let transferManagerURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Managers/DeviceTransferManager.swift"
        )
        guard let transferManagerSource = try? String(
            contentsOf: transferManagerURL,
            encoding: .utf8
        ), let remoteEntryStart = transferManagerSource.range(
            of: "func enterRemoteDebug("
        )?.lowerBound,
        let remoteWaitStart = transferManagerSource.range(
            of: "private func waitForRemoteDebugSession(",
            range: remoteEntryStart..<transferManagerSource.endIndex
        )?.lowerBound else {
            assert(false, "remote-debug transfer source should be available")
            return
        }
        let remoteEntrySource = String(
            transferManagerSource[remoteEntryStart..<remoteWaitStart]
        )
        assert(
            remoteEntrySource.contains("try await joinDeviceNetworkIfNeeded(") &&
                remoteEntrySource.contains(
                    "statusPath: \"device-debug/v1/info\""
                ),
            "hotspot remote debugging joins and probes the pinned device endpoint"
        )
        typealias Policy = DeviceNetworkJoinPolicy
        assert(!Policy.shouldRetry(domain: Policy.hotspotErrorDomain, code: 9),
               "iOS can still have a pending request after relaunch")
        let timeout = Policy.configurationApplyTimeout(for: .diagnostics)
        assert(timeout == 120 && Policy.applyWaitDecision(
            elapsed: 61, observation: .other, timeout: timeout
        ) == .continueWaiting, "delayed diagnostics approval has its own window")
        for mode in [DeviceTransferSession.Mode.map, .debug, .firmware] {
            assert(Policy.configurationApplyTimeout(for: mode) == 60,
                   "other modes retain their established budget")
        }
        for mode in [DeviceTransferSession.Mode.map, .debug, .firmware, .diagnostics] {
            for resolution in Policy.ApplyResolution.allCases {
                for observation in [DeviceTransferNetworkObservation.target, .other, .unavailable] {
                    for attempt in 0...1 {
                        for accepted in [false, true] {
                            let restart = Policy.shouldRestartHotspot(
                                mode: mode, attempt: attempt, resolution: resolution,
                                accepted: accepted, observation: observation
                            )
                            let expected = mode == .diagnostics && resolution == .callback &&
                                observation == .other && attempt == 0 && accepted
                            assert(restart == expected, "only confirmed failure to associate may restart diagnostics once")
                        }
                    }
                }
            }
        }
        func hotspot(_ generation: UInt32, _ token: String, ssid: String = "Bicino-Transfer") -> DeviceTransferSession {
            DeviceTransferSession(mode: .diagnostics, baseURL: URL(string: "https://192.168.4.1")!,
                accessPointSSID: ssid, sessionToken: token, networkTransport: "hotspot",
                transferGeneration: generation)
        }
        let old = hotspot(2, "first")
        assert(Policy.isFreshDiagnosticsHotspot(hotspot(4, "next"), replacing: old),
               "restart accepts a fresh hotspot on the same accessory network")
        for invalid in [old, hotspot(2, "next"), hotspot(4, "first"), hotspot(4, "next", ssid: "other")] {
            assert(!Policy.isFreshDiagnosticsHotspot(invalid, replacing: old),
                   "never reuse an old generation or credential, or change networks")
        }
        assert(
            DeviceNetworkJoinPolicy.currentNetworkFetchTimeout > 0 &&
                DeviceNetworkJoinPolicy.currentNetworkFetchTimeout <= 3,
            "current-network inspection cannot stall accessory association"
        )
        assert(
            !DeviceNetworkJoinPolicy.shouldRetry(
                domain: DeviceNetworkJoinPolicy.joinErrorDomain,
                code: DeviceNetworkJoinPolicy.configurationApplyTimeoutCode
            ),
            "an unresolved system apply cannot overlap a second apply"
        )
        let applyTimeout =
            DeviceNetworkJoinPolicy.configurationApplyTimeoutError(after: timeout)
        assertEqual(
            applyTimeout.domain,
            DeviceNetworkJoinPolicy.joinErrorDomain,
            "the bounded apply failure retains its typed diagnostic domain"
        )
        assertEqual(
            applyTimeout.code,
            DeviceNetworkJoinPolicy.configurationApplyTimeoutCode,
            "the bounded apply failure retains its typed diagnostic code"
        )
        assertEqual(
            DeviceNetworkJoinPolicy.applyWaitDecision(
                elapsed: 5,
                observation: .target, timeout: timeout
            ),
            DeviceNetworkJoinPolicy.ApplyWaitDecision.associated,
            "an observed accessory association proceeds before the system callback"
        )
        assertEqual(
            DeviceNetworkJoinPolicy.applyWaitDecision(
                elapsed: 5,
                observation: .other, timeout: timeout
            ),
            DeviceNetworkJoinPolicy.ApplyWaitDecision.continueWaiting,
            "another active network keeps waiting for the system callback"
        )
        assertEqual(
            DeviceNetworkJoinPolicy.applyWaitDecision(
                elapsed: 5,
                observation: .unavailable, timeout: timeout
            ),
            DeviceNetworkJoinPolicy.ApplyWaitDecision.continueWaiting,
            "no active network keeps waiting for the system callback"
        )
        assertEqual(
            DeviceNetworkJoinPolicy.applyWaitDecision(
                elapsed: timeout,
                observation: .unavailable, timeout: timeout
            ),
            DeviceNetworkJoinPolicy.ApplyWaitDecision.timedOut,
            "the bounded apply window still ends the wait"
        )
        assert(
            DeviceNetworkJoinPolicy.applyObservationIntervalNanoseconds >=
                1_000_000_000 &&
                DeviceNetworkJoinPolicy.applyObservationIntervalNanoseconds <=
                5_000_000_000,
            "association is observed a few times within the apply window"
        )
        let lateError = DeviceNetworkJoinPolicy.lateCallbackFields(
            error: NSError(
                domain: DeviceNetworkJoinPolicy.hotspotErrorDomain,
                code: 7,
                userInfo: nil
            ),
            elapsed: 72.4
        )
        assertEqual(
            lateError["phase"] ?? "",
            "late_callback",
            "a system callback after the wait is attributed as late"
        )
        assertEqual(
            lateError["applyResult"] ?? "",
            "error",
            "a late error keeps its result"
        )
        assertEqual(
            lateError["applyErrorDomain"] ?? "",
            DeviceNetworkJoinPolicy.hotspotErrorDomain,
            "a late error keeps its domain"
        )
        assertEqual(lateError["applyErrorCode"] ?? "", "7", "a late error keeps its code")
        assertEqual(lateError["durationMs"] ?? "", "72400", "a late callback records its delay")
        let lateAccepted = DeviceNetworkJoinPolicy.lateCallbackFields(
            error: nil,
            elapsed: 61
        )
        assertEqual(
            lateAccepted["applyResult"] ?? "",
            "accepted",
            "a late success is recorded as accepted"
        )
        assert(
            lateAccepted["applyErrorDomain"] == nil,
            "a late success carries no error fields"
        )
        assert(
            DeviceNetworkJoinPolicy.acceptedWithoutAssociation(
                applyAccepted: true,
                observation: .other
            ),
            "an accepted configuration that never joined is recognised"
        )
        assert(
            DeviceNetworkJoinPolicy.acceptedWithoutAssociation(
                applyAccepted: true,
                observation: .unavailable
            ),
            "an accepted configuration with no active network is recognised"
        )
        assert(
            !DeviceNetworkJoinPolicy.acceptedWithoutAssociation(
                applyAccepted: true,
                observation: .target
            ),
            "a joined configuration is not a retry case"
        )
        assert(
            !DeviceNetworkJoinPolicy.acceptedWithoutAssociation(
                applyAccepted: false,
                observation: .other
            ),
            "a rejected configuration keeps the typed error path"
        )
        assertEqual(
            DeviceNetworkJoinPolicy.ApplyResolution.allCases.map(\.rawValue),
            ["callback", "associated", "timeout", "refused"],
            "a refused apply (no lease or an outstanding apply) is labelled apart from a timed-out one"
        )
        assert(
            DeviceNetworkJoinPolicy.retryJoinsOnce(afterAcceptedWithoutAssociation: true) &&
                !DeviceNetworkJoinPolicy.retryJoinsOnce(afterAcceptedWithoutAssociation: false),
            "only the retry after an unjoined persistent configuration joins once"
        )
        assert(
            DeviceNetworkJoinPolicy.retrySettleDelayNanoseconds(
                afterAcceptedWithoutAssociation: true
            ) > DeviceNetworkJoinPolicy.retrySettleDelayNanoseconds(
                afterAcceptedWithoutAssociation: false
            ) &&
                DeviceNetworkJoinPolicy.retrySettleDelayNanoseconds(
                    afterAcceptedWithoutAssociation: true
                ) <= 5_000_000_000,
            "the join-once retry waits longer for the removal, still bounded"
        )
        testDeviceNetworkJoinSpeedAndEvidence()
    }

    static func testDeviceNetworkJoinSpeedAndEvidence() {
        typealias Policy = DeviceNetworkJoinPolicy
        let ssid = "Bicino-Transfer"
        assert(!Policy.clearsSavedConfiguration(
            ssid: ssid, savedSSIDs: ["Another"], afterStaleAssociation: false
        ), "with no saved Bicino network there is nothing to remove or wait for")
        assert(Policy.clearsSavedConfiguration(
            ssid: ssid, savedSSIDs: [ssid], afterStaleAssociation: false
        ), "a saved network is removed first")
        assert(Policy.clearsSavedConfiguration(
            ssid: ssid, savedSSIDs: nil, afterStaleAssociation: false
        ), "an unknown answer counts as saved")
        assert(Policy.clearsSavedConfiguration(
            ssid: ssid, savedSSIDs: [], afterStaleAssociation: true
        ), "a stale association is always removed")
        assertEqual(Policy.retrySettleDelayNanoseconds(afterAcceptedWithoutAssociation: false),
                    500_000_000, "a removed network keeps its settle delay")

        func quick(
            accepted: Bool = true, resolution: Policy.ApplyResolution = .callback,
            elapsed: TimeInterval = 0.2, promptShown: Bool = false
        ) -> Bool {
            Policy.isQuickAcceptance(accepted: accepted, resolution: resolution,
                                     elapsed: elapsed, promptShown: promptShown)
        }
        assert(quick(), "an acceptance in 0.2 s without a question joined nothing yet")
        assert(!quick(elapsed: 4.8), "a normal join takes seconds")
        assert(!quick(promptShown: true), "a rider who tapped Join gets the full window")
        assert(!quick(accepted: false), "a refusal is not an acceptance")
        for resolution in Policy.ApplyResolution.allCases where resolution != .callback {
            assert(!quick(resolution: resolution), "only iOS's own answer counts")
        }
        assertEqual(Policy.associationTimeout(quickAcceptance: false),
                    Policy.associationObservationTimeout, "normal joins keep their window")
        let confirmation = Policy.associationTimeout(quickAcceptance: true)
        assert(confirmation >= 5 && confirmation < Policy.associationObservationTimeout,
               "a quick acceptance is confirmed over several seconds")

        func probe(_ code: Int) -> DeviceTransferServerProbeResult {
            DeviceTransferServerProbeResult(
                outcome: .transportError(domain: NSURLErrorDomain, code: code),
                diagnostics: DeviceTransferPinnedSessionDiagnostics().snapshot()
            )
        }
        let limit = Policy.quickAcceptanceNoRouteProbeLimit
        assert(Policy.quickAcceptanceFailed(
            quickAcceptance: true, observation: .unavailable, consecutiveNoRouteProbes: limit
        ), "a network never seen and never reached ends the attempt")
        assert(!Policy.quickAcceptanceFailed(
            quickAcceptance: true, observation: .unavailable, consecutiveNoRouteProbes: limit - 1
        ) && !Policy.quickAcceptanceFailed(
            quickAcceptance: false, observation: .unavailable, consecutiveNoRouteProbes: limit
        ) && !Policy.quickAcceptanceFailed(
            quickAcceptance: true, observation: .target, consecutiveNoRouteProbes: limit
        ), "a joined, slow or normal attempt keeps the full probe window")
        assert(DeviceTransferServerProbePolicy.retryDelaysNanoseconds.prefix(limit).reduce(0, +) >=
                   2_000_000_000, "those probes cover more than one moment")
        assert(Policy.neverJoined(observation: .unavailable, probe: probe(NSURLErrorNotConnectedToInternet)),
               "no network and no route is a failed join")
        assert(!Policy.neverJoined(observation: .target, probe: probe(NSURLErrorNotConnectedToInternet)) &&
                   !Policy.neverJoined(observation: .unavailable, probe: probe(NSURLErrorTimedOut)),
               "a joined phone, or a server that did not answer, is a server failure")

        var prompt = DeviceNetworkPromptTimeline()
        assert(prompt.appBecameActive() == nil && !prompt.wasShown,
               "becoming active alone is no question")
        assertEqual(prompt.appBecameInactive(), .shown, "the question makes the app inactive")
        assertEqual(prompt.appBecameInactive(), nil, "it is recorded once")
        assertEqual(prompt.appBecameActive(), .closed, "the answer makes it active again")
        assertEqual(prompt.appBecameActive(), nil, "and is recorded once")
        assertEqual(prompt.appBecameInactive(), nil, "a later interruption is not a second question")
        for field in ["phase", "attempt", "generation", "durationMs", "origin", "kind"] {
            assert(RideDiagnosticsFieldPolicy.isAllowed(field), "\(field) is exportable")
        }
    }

    @MainActor
    static func testDiagnosticsHotspotRestart() async {
        for cancellation in RestartCancellation.allCases {
            await checkDiagnosticsRestart(cancellation)
        }
        let suite = "diagnostics-unconfirmed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = DeviceOperationCoordinator(defaults: defaults)
        do {
            let lease = try coordinator.acquire(deviceID: "bike-a", mode: "diagnostics", epoch: 3)
            coordinator.recordAuthorization(lease, digest: "previous", generation: 2)
            try coordinator.retireAuthorization(lease)
            // After a replacement entry times out, the old empty status is
            // still visible. Neither an exit timeout nor a marker proves idle.
            let failure = RemoteDeviceDebugError.diagnosticsExitUnconfirmed
            let rejected = DeviceDiagnosticsRejectionPolicy.rejectedBeforeSession
            assert(!rejected(failure, "") && !rejected(RemoteDeviceDebugError.rejected(
                code: failure.diagnosticCode, message: "timeout"), ""),
                "unconfirmed exit must preserve the cleanup obligation")
            let denial = RemoteDeviceDebugError.rejected(code: "diagnostics_mount_failed", message: "failed")
            assert(rejected(denial, "") && !rejected(denial, "diagnostics") && !rejected(denial, "map"),
                   "only an entry refusal with no active mode can skip cleanup")
            coordinator.finish(lease, remoteClear: rejected(failure, ""))
            let restored = DeviceOperationCoordinator(defaults: defaults)
            assert(!restored.isCleanupComplete && restored.unresolved == lease &&
                   restored.tokenDigest == nil && restored.transferGeneration == nil,
                   "unconfirmed exit survives relaunch without the retired authorization")
        } catch {
            assert(false, "failed to simulate unconfirmed fallback exit: \(error)")
        }
    }

    private enum RestartCancellation: CaseIterable { case none, beforeStatus, afterStatus }

    @MainActor
    private static func checkDiagnosticsRestart(_ cancellation: RestartCancellation) async {
        let suite = "diagnostics-restart.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = DeviceOperationCoordinator(defaults: defaults)
        let manager = DeviceTransferManager(coordinator: coordinator)
        let ble = MapOperationRecoveryTestBLEManager()
        ble.setConnectedDeviceIDForTesting("bike-a")
        ble.recoveryDeviceID = "bike-a"
        ble.recoveryEpoch = 3
        ble.isConnected = true
        ble.isNavigationReady = true
        let capabilities = Data(DeviceBLEProtocol.deviceCapabilitiesV2Prefix.utf8) +
            Data([1, 0, 0, UInt8(DeviceBLEProtocol.rideDiagnosticsCapabilityMask >> 16), 0])
        assert(ble.handleDeviceCapabilitiesNotification(capabilities) && ble.supportsRideDiagnostics,
               "the simulated board advertises diagnostics over CAP2")
        var generation = 0
        var controls: [String] = []
        var retry: Task<DeviceTransferSession, Error>?
        ble.installNavigationWriteEndpoint(NavigationWriteEndpoint(
            maximumWriteLength: 256, canSend: { true }, write: { [weak ble] packet in
                let command = String(decoding: packet, as: UTF8.self)
                let idle = command == "DTRNexit"
                guard idle || command.hasPrefix("DTRNenter|diagnostics") else { return }
                controls.append(idle ? "exit" : "enter")
                if !idle { generation += 2 }
                let token = String(repeating: generation == 2 ? "a" : "b", count: 32)
                let ready = diagnosticsReadyStatus
                    .replacingOccurrences(of: "192.168.4.20", with: "192.168.4.1")
                    .replacingOccurrences(of: String(repeating: "d", count: 32), with: token)
                    .replacingOccurrences(of: #""transferGeneration":4"#, with: "\"transferGeneration\":\(generation)")
                let status = idle ? #"{"configured":true,"enabled":false,"mode":""}"# : ready
                let packet = Data((DeviceBLEProtocol.deviceTransferStatusPrefix + status).utf8)
                let replacement = !idle && generation == 4
                Task { @MainActor in
                    if replacement && cancellation != .none {
                        assert(coordinator.tokenDigest == nil && coordinator.transferGeneration == nil,
                               "confirmed idle retires the previous authorization before re-entry")
                        if cancellation == .afterStatus {
                            _ = ble?.handleDeviceTransferStatusNotification(packet)
                        }
                        retry?.cancel()
                        return
                    }
                    _ = ble?.handleDeviceTransferStatusNotification(packet)
                }
            }))
        do {
            let first = try await manager.enterDiagnostics(bleManager: ble, status: { _ in })
            let lease = coordinator.lease
            ble.recoveryEpoch += 1
            do {
                _ = try await manager.restartDiagnosticsHotspotForTesting(first, bleManager: ble)
                assert(false, "a replacement BLE connection cannot exit the old session")
            } catch DeviceOperationCoordinator.Failure.staleOwner { }
            ble.recoveryEpoch -= 1
            let replacement = Task { @MainActor in
                try await manager.restartDiagnosticsHotspotForTesting(first, bleManager: ble)
            }
            retry = replacement
            defer { retry = nil }
            if cancellation != .none {
                do {
                    _ = try await replacement.value
                    assert(false, "cancelled session must not be admitted")
                } catch is CancellationError { }
                try await manager.exitDiagnostics(bleManager: ble)
                assert(controls == ["enter", "exit", "enter", "exit"] && coordinator.isCleanupComplete,
                       "cancel before or after replacement status exits the new hotspot")
                return
            }
            let next = try await replacement.value
            assert(next.transferGeneration == 4 && next.sessionToken != first.sessionToken &&
                   coordinator.lease == lease && coordinator.transferGeneration == 4,
                   "a fresh authorized transport replaces only the session, preserving the operation")
            do {
                _ = try await manager.restartDiagnosticsHotspotForTesting(first, bleManager: ble)
                assert(false, "a delayed retry cannot disturb the replacement generation")
            } catch DeviceOperationCoordinator.Failure.staleOwner { }
            try await manager.exitDiagnostics(bleManager: ble)
            assert(controls == ["enter", "exit", "enter", "exit"] && coordinator.isCleanupComplete,
                   "a single confirmed exit precedes the fresh entry and normal cleanup")
        } catch {
            assert(false, "diagnostics restart fixture failed: \(error)")
        }
    }

    @MainActor
    static func testDeviceNetworkApplyGate() async {
        let sink = LocationDiagnosticsProbe()
        let lease = DeviceOperationCoordinator.Lease(id: UUID(), deviceID: "bike-a",
                                                     mode: "diagnostics", connectionEpoch: 1)
        var manager: DeviceTransferManager? = DeviceTransferManager()
        manager?.diagnosticsRecorder = sink
        weak var retired = manager
        let late = manager!.makeLateApplyRecorder(lease: lease, attempt: 0, generation: 2,
                                                  started: ProcessInfo.processInfo.systemUptime)
        manager = nil
        late(nil)
        assert(retired == nil && sink.events == ["wifi_apply"],
               "a late callback records its outcome after the manager is released")
        for first in [DeviceNetworkJoinPolicy.ApplyResolution.callback, .timeout, .associated, .refused] {
            let gate = DeviceNetworkApplyGate()
            let result = try? await gate.wait {
                gate.resolve(first)
            }
            assert(result?.1 == first && !gate.isPending, "the first resolution wins")
            assert(!gate.resolve(.callback), "a late callback must not resume the old wait twice")
        }
        let gate = DeviceNetworkApplyGate()
        let task = Task { @MainActor in try await gate.wait {} }
        await Task.yield()
        task.cancel()
        do {
            _ = try await task.value
            assert(false, "a cancelled wait must throw")
        } catch {
            assert(error is CancellationError && !gate.isPending && !gate.resolve(.callback),
                   "cancellation ends only the wait, even if iOS answers late")
        }
    }

    static func testDeviceNetworkStaleAssociationPolicy() async {
        let noRoute = DeviceTransferServerProbeResult(
            outcome: .transportError(
                domain: NSURLErrorDomain,
                code: NSURLErrorNotConnectedToInternet
            ),
            diagnostics: DeviceTransferPinnedSessionSnapshot(metricsAvailable: true)
        )
        assert(
            noRoute.indicatesNoRoute,
            "a -1009 failure before any connection attempt means no route to the accessory"
        )
        var connected = DeviceTransferPinnedSessionSnapshot(metricsAvailable: true)
        connected.transactionCount = 1
        connected.connectStarted = true
        assert(
            !DeviceTransferServerProbeResult(
                outcome: .transportError(
                    domain: NSURLErrorDomain,
                    code: NSURLErrorNotConnectedToInternet
                ),
                diagnostics: connected
            ).indicatesNoRoute,
            "a failure after the connection started is not a missing route"
        )
        assert(
            !DeviceTransferServerProbeResult(
                outcome: .transportError(
                    domain: NSURLErrorDomain,
                    code: NSURLErrorTimedOut
                ),
                diagnostics: DeviceTransferPinnedSessionSnapshot()
            ).indicatesNoRoute,
            "a timeout is not a missing route"
        )
        let ready = DeviceTransferServerProbeResult(
            outcome: .ready,
            diagnostics: DeviceTransferPinnedSessionSnapshot()
        )
        assert(!ready.indicatesNoRoute, "a ready probe is not a missing route")
        assertEqual(
            DeviceNetworkJoinPolicy.consecutiveNoRouteProbes(after: 2, probe: noRoute),
            3,
            "consecutive no-route probes count up"
        )
        assertEqual(
            DeviceNetworkJoinPolicy.consecutiveNoRouteProbes(after: 2, probe: ready),
            0,
            "a probe that reached the device resets the count"
        )

        let count = DeviceNetworkJoinPolicy.staleAssociationProbeCount
        let minimum = DeviceNetworkJoinPolicy.staleAssociationMinimumElapsed
        assert(
            count >= 3 && minimum >= 5 &&
                minimum < DeviceTransferServerProbePolicy.absoluteTimeout / 2,
            "stale detection waits past a healthy association's third-probe answer and keeps most of the probe window"
        )
        assert(
            DeviceNetworkJoinPolicy.staleAssociationSuspected(
                observation: .target,
                consecutiveNoRouteProbes: count,
                elapsed: minimum
            ),
            "a confirmed association with no route past the threshold is stale"
        )
        assert(
            !DeviceNetworkJoinPolicy.staleAssociationSuspected(
                observation: .target,
                consecutiveNoRouteProbes: count - 1,
                elapsed: minimum + 10
            ),
            "fewer consecutive no-route probes keep probing"
        )
        assert(
            !DeviceNetworkJoinPolicy.staleAssociationSuspected(
                observation: .target,
                consecutiveNoRouteProbes: count + 2,
                elapsed: minimum - 0.1
            ),
            "an early run of no-route probes keeps probing"
        )
        assert(
            !DeviceNetworkJoinPolicy.staleAssociationSuspected(
                observation: .other,
                consecutiveNoRouteProbes: count + 4,
                elapsed: minimum + 10
            ) && !DeviceNetworkJoinPolicy.staleAssociationSuspected(
                observation: .unavailable,
                consecutiveNoRouteProbes: count + 4,
                elapsed: minimum + 10
            ),
            "only a confirmed accessory association can be stale"
        )
        assert(
            DeviceNetworkJoinPolicy.rejoinsAfterStaleAssociation(rejoinsUsed: 0) &&
                !DeviceNetworkJoinPolicy.rejoinsAfterStaleAssociation(rejoinsUsed: 1),
            "a stale association is re-joined once per join"
        )
        assert(
            DeviceNetworkJoinPolicy.retryJoinsOnce(
                afterAcceptedWithoutAssociation: false,
                afterStaleAssociation: true
            ),
            "the re-join after a stale association joins once"
        )
        assertEqual(
            DeviceNetworkJoinPolicy.retrySettleDelayNanoseconds(
                afterAcceptedWithoutAssociation: false,
                afterStaleAssociation: true
            ),
            DeviceNetworkJoinPolicy.unassociatedRetrySettleDelayNanoseconds,
            "the re-join waits the longer settle for the configuration removal"
        )
        let fields = DeviceNetworkJoinPolicy.staleRejoinFields(
            consecutiveNoRouteProbes: 5,
            elapsed: 6.8
        )
        assertEqual(fields["phase"] ?? "", "stale_rejoin", "the abandoned window is recorded as a stale re-join")
        assertEqual(fields["result"] ?? "", "stale_association", "the record names the stale association")
        assertEqual(fields["kind"] ?? "", "join_once", "the re-join is a join-once application")
        assertEqual(fields["consecutiveEarlyFailures"] ?? "", "5", "the record keeps the no-route probe count")
        assertEqual(fields["durationMs"] ?? "", "6800", "the record keeps the time spent probing")

        // The probe window ends early only when the caller abandons it as
        // stale; a healthy association still answers by its third probe, and
        // without the hook the window runs to its timeout.
        var now: TimeInterval = 0
        var consecutive = 0
        var abandonedAt = 0
        let abandoned = try? await DeviceTransferServerProbePolicy.waitForReadiness(
            timeout: DeviceTransferServerProbePolicy.absoluteTimeout,
            clock: { now },
            sleep: { now += TimeInterval($0) / 1_000_000_000 },
            probe: { _ in noRoute },
            observe: { _, _, _, _ in },
            abandon: { attempt, elapsed, probe in
                consecutive = DeviceNetworkJoinPolicy.consecutiveNoRouteProbes(
                    after: consecutive,
                    probe: probe
                )
                guard DeviceNetworkJoinPolicy.staleAssociationSuspected(
                    observation: .target,
                    consecutiveNoRouteProbes: consecutive,
                    elapsed: elapsed
                ) else { return false }
                abandonedAt = attempt
                return true
            }
        )
        assert(
            abandoned?.indicatesNoRoute == true && abandonedAt >= count &&
                now >= minimum &&
                now < DeviceTransferServerProbePolicy.absoluteTimeout / 2,
            "a stale association ends the window within a few probes, well before the probe timeout"
        )
        now = 0
        var healthyProbes = 0
        var healthyNoRoute = 0
        let healthy = try? await DeviceTransferServerProbePolicy.waitForReadiness(
            timeout: DeviceTransferServerProbePolicy.absoluteTimeout,
            clock: { now },
            sleep: { now += TimeInterval($0) / 1_000_000_000 },
            probe: { _ in
                healthyProbes += 1
                return healthyProbes < 3 ? noRoute : ready
            },
            observe: { _, _, _, _ in },
            abandon: { _, elapsed, probe in
                healthyNoRoute = DeviceNetworkJoinPolicy.consecutiveNoRouteProbes(
                    after: healthyNoRoute,
                    probe: probe
                )
                return DeviceNetworkJoinPolicy.staleAssociationSuspected(
                    observation: .target,
                    consecutiveNoRouteProbes: healthyNoRoute,
                    elapsed: elapsed
                )
            }
        )
        assert(
            healthy?.isReady == true && healthyProbes == 3,
            "an association that answers by the third probe is never abandoned"
        )
        now = 0
        var defaultProbes = 0
        let exhausted = try? await DeviceTransferServerProbePolicy.waitForReadiness(
            timeout: DeviceTransferServerProbePolicy.absoluteTimeout,
            clock: { now },
            sleep: { now += TimeInterval($0) / 1_000_000_000 },
            probe: { _ in
                defaultProbes += 1
                return noRoute
            },
            observe: { _, _, _, _ in }
        )
        assert(
            exhausted?.indicatesNoRoute == true &&
                now >= DeviceTransferServerProbePolicy.absoluteTimeout &&
                defaultProbes > count,
            "without the stale hook the probe window still runs to its timeout"
        )

        let transferManagerURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Managers/DeviceTransferManager.swift"
        )
        guard let source = try? String(
            contentsOf: transferManagerURL,
            encoding: .utf8
        ), let joinStart = source.range(
            of: "private func joinDeviceNetworkIfNeeded("
        )?.lowerBound,
        let applyStart = source.range(
            of: "private func apply(",
            range: joinStart..<source.endIndex
        )?.lowerBound else {
            assert(false, "device network join source should be available")
            return
        }
        let joinSource = String(source[joinStart..<applyStart])
        assert(
            joinSource.components(
                separatedBy: "waitForTransferServerOrStaleAssociation("
            ).count == 3 &&
                joinSource.contains(
                    "afterStaleAssociation: rejoinAfterStaleAssociation"
                ) &&
                joinSource.contains("staleRejoinsUsed += 1"),
            "both probe paths of the join abandon a stale association and re-join once"
        )
    }

    static func testDeviceTransferLinkRebindPolicy() {
        typealias Policy = DeviceTransferLinkRebindPolicy
        func link(
            ready: Bool = true, device: String? = "bike-a", epoch: UInt64 = 9,
            revision: UInt64 = 1, mode: String = "diagnostics",
            token: String? = "tok", generation: UInt32 = 7
        ) -> Policy.Link {
            Policy.Link(navigationReady: ready, deviceID: device, connectionEpoch: epoch,
                        statusRevision: revision, mode: mode, sessionToken: token,
                        transferGeneration: generation)
        }
        func decide(
            _ value: Policy.Link, token: String? = "tok", generation: UInt32? = 7
        ) -> Policy.Decision {
            Policy.decision(leaseDeviceID: "bike-a", leaseMode: "diagnostics", leaseEpoch: 3,
                            authorizedToken: token, authorizedGeneration: generation, link: value)
        }
        assertEqual(decide(link(epoch: 3)), Policy.Decision.keep, "the link that authorized the session needs no rebind")
        assertEqual(decide(link()), Policy.Decision.rebind, "the same device showing the same session on a new link is rebound")
        assertEqual(
            decide(link(ready: false, device: nil, revision: 0, mode: "", token: nil, generation: 0)),
            Policy.Decision.wait, "no link yet keeps waiting for the owner to come back"
        )
        assertEqual(
            decide(link(revision: 0, mode: "", token: nil, generation: 0)),
            Policy.Decision.wait, "a new link without a transfer status yet keeps waiting"
        )
        assertEqual(
            decide(link(ready: false, revision: 0, mode: "", token: nil, generation: 0)),
            Policy.Decision.wait, "a link that has yet to authenticate keeps waiting"
        )
        assertEqual(decide(link(device: "bike-b")), Policy.Decision.stale, "another device is a stale owner")
        assertEqual(
            decide(link(mode: "", token: nil, generation: 0)),
            Policy.Decision.stale, "a fresh empty status means the device tore the session down"
        )
        assertEqual(decide(link(token: "other")), Policy.Decision.stale, "a different token is another session")
        assertEqual(decide(link(generation: 8)), Policy.Decision.stale, "a rotated generation is another session")
        assertEqual(decide(link(mode: "map")), Policy.Decision.stale, "a different mode is another session")
        assertEqual(
            decide(link(), token: nil, generation: nil),
            Policy.Decision.stale, "a session that never authorized a token has nothing to carry over"
        )
        assert(
            Policy.linkWindow == 15 && Policy.windowCap == 45,
            "the wait mirrors the firmware's window and cap"
        )
        assertEqual(
            Policy.deadline(lossUptime: 100, lastConnectUptime: nil), 115,
            "with no link back the firmware gives up 15 s after the loss"
        )
        assertEqual(
            Policy.deadline(lossUptime: 100, lastConnectUptime: 90), 115,
            "a connect before the loss is the lost link itself"
        )
        assertEqual(
            Policy.deadline(lossUptime: 100, lastConnectUptime: 110), 125,
            "a link that came back moves the deadline to 15 s from that link"
        )
        assertEqual(
            Policy.deadline(lossUptime: 100, lastConnectUptime: 140), 145,
            "the deadline never passes 45 s after the loss"
        )
        assert(
            !Policy.expired(now: 114.9, lossUptime: 100, lastConnectUptime: nil) &&
                Policy.expired(now: 115, lossUptime: 100, lastConnectUptime: nil) &&
                !Policy.expired(now: 120, lossUptime: 100, lastConnectUptime: 110),
            "the wait is anchored at the loss, not at the cleanup call"
        )
        assert(
            Policy.remoteCleared(
                leaseDeviceID: "bike-a",
                link: link(revision: 1, mode: "", token: nil, generation: 0)
            ),
            "a fresh empty status on the same device means the session already ended"
        )
        assert(
            Policy.remoteCleared(
                leaseDeviceID: "bike-a",
                link: link(revision: 1, mode: "", token: "", generation: 0)
            ),
            "an empty token reads as no session too"
        )
        assert(
            !Policy.remoteCleared(leaseDeviceID: "bike-a", link: link()) &&
                !Policy.remoteCleared(
                    leaseDeviceID: "bike-a",
                    link: link(revision: 0, mode: "", token: nil, generation: 0)
                ) &&
                !Policy.remoteCleared(
                    leaseDeviceID: "bike-a",
                    link: link(device: "bike-b", revision: 1, mode: "", token: nil, generation: 0)
                ) &&
                !Policy.remoteCleared(
                    leaseDeviceID: "bike-a",
                    link: link(ready: false, revision: 1, mode: "", token: nil, generation: 0)
                ),
            "a live session, no status yet, another device or an unauthenticated link are not a cleared remote"
        )
        assert(
            Policy.shouldRequestStatus(now: 10, lastRequest: nil) &&
                !Policy.shouldRequestStatus(now: 11, lastRequest: 10) &&
                Policy.shouldRequestStatus(now: 12, lastRequest: 10),
            "a status is requested at most every two seconds while waiting"
        )

        let transferManagerURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Managers/DeviceTransferManager.swift"
        )
        guard let source = try? String(contentsOf: transferManagerURL, encoding: .utf8),
              let cleanupStart = source.range(
                of: "private func cleanupOperation(bleManager: BLEManager) async -> Bool {"
              )?.lowerBound,
              let cleanupEnd = source.range(
                of: "func releaseFirmwareAfterReboot(",
                range: cleanupStart..<source.endIndex
              )?.lowerBound else {
            assert(false, "device transfer cleanup source should be available")
            return
        }
        let cleanupSource = String(source[cleanupStart..<cleanupEnd])
        assert(
            cleanupSource.contains("await self.rebindAfterLinkLoss(bleManager: bleManager)") &&
                cleanupSource.contains("let lease = self.operationLease ?? lease") &&
                cleanupSource.range(of: "rebindAfterLinkLoss")!.lowerBound <
                    cleanupSource.range(of: "let alreadyClear")!.lowerBound,
            "the session exit rebinds the lease to a replacing link before deciding ownership"
        )
        assert(
            cleanupSource.contains("case .stale(remoteCleared: true) =") &&
                cleanupSource.range(of: "rebindAfterLinkLoss")!.lowerBound <
                    cleanupSource.range(of: "coordinator.finish(lease, remoteClear: clear)")!.lowerBound,
            "a status the rebind itself requested on the replacing link, showing no session, completes the cleanup as remotely clear"
        )
        guard let rebindStart = source.range(
            of: "private func rebindAfterLinkLoss(bleManager: BLEManager) async -> LinkRebindOutcome {"
        )?.lowerBound else {
            assert(false, "the link rebind source should be available")
            return
        }
        let rebindSource = String(source[rebindStart..<cleanupStart])
        assert(
            rebindSource.contains("let remoteCleared = answeredOwnRequest &&") &&
                rebindSource.contains("statusRequest = (link.connectionEpoch, link.statusRevision)"),
            "only a status answered on the same link to the rebind's own request can clear the remote"
        )
    }

    static func testRendererCrossRunRetainedMemoryPolicy() {
        assert(
            RendererBenchmarkEvaluator.progressiveCrossRunDecline(
                [46_000, 44_500, 43_000],
                allowedDecline: 1_024
            ),
            "progressive retained DMA decline is rejected"
        )
        assert(
            !RendererBenchmarkEvaluator.progressiveCrossRunDecline(
                [46_000, 44_000, 43_990],
                allowedDecline: 1_024
            ),
            "one-time transition followed by a plateau is accepted"
        )
        assert(
            !RendererBenchmarkEvaluator.progressiveCrossRunDecline(
                [46_000, 45_920, 46_010],
                allowedDecline: 1_024
            ),
            "stable retained memory with jitter is accepted"
        )
        assert(
            !RendererBenchmarkEvaluator.progressiveCrossRunDecline(
                [39_307, 37_803, 37_779],
                allowedDecline: 1_024
            ),
            "the physical three-point minimum series is not progressive"
        )

        let sourceURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Utilities/SecureRendererBenchmarkProtocol.swift"
        )
        guard let source = try? String(
            contentsOf: sourceURL,
            encoding: .utf8
        ), let start = source.range(
            of: "    static func applyCrossRunMemoryGates("
        ), let end = source.range(
            of: "    static func aggregate(",
            range: start.upperBound..<source.endIndex
        ) else {
            assert(false, "cross-run memory source contract is readable")
            return
        }
        let body = String(source[start.lowerBound..<end.lowerBound])
        assert(
            body.contains("finalSnapshot.memory.dmaHeap.free") &&
                body.contains("finalSnapshot.memory.dmaHeap.largestBlock"),
            "cross-run DMA gates use terminal current state"
        )
        assert(
            !body.contains(".summary.minimumDmaFree") &&
                !body.contains(".summary.minimumDmaLargest"),
            "heterogeneous window minima are not treated as retained state"
        )
    }

    static func testSecureRendererBenchmarkProtocol() {
        let cameraHeader = "1,1,7,3,100,120,20,-900,-910,3590,600,1,1,2,1,0,1,1"
        let camera = RendererCameraEvidence.frameHeader(cameraHeader)
        assertEqual(camera?.frameSequence, 7, "captured frame keeps camera identity")
        assertEqual(camera?.displayedBearingTenths, -900, "camera uses signed bearing")
        assertEqual(camera?.markerAngleTenths, 3590, "camera keeps residual marker angle")
        assertEqual(RendererCameraEvidence.frameHeader("1,1"), nil, "truncated camera header fails closed")
        assertEqual(RendererCameraEvidence.frameHeader(cameraHeader + ",0"), nil, "extra camera field fails closed")
        assertEqual(RendererCameraEvidence.frameHeader(cameraHeader.replacingOccurrences(of: "3590", with: "3600")), nil, "camera angle range is validated")
        if let camera {
            do {
                let roundTrip = try JSONDecoder().decode(RendererCameraEvidence.self,
                    from: JSONEncoder().encode(camera))
                assertEqual(roundTrip, camera, "camera evidence survives export")
            } catch { fatalError("camera evidence round trip failed: \(error)") }
        }
        // Additive timing fields must survive evidence export while older
        // schema-1 snapshots remain readable.
        let callback: [String: Any] = [
            "session": 3, "ordinal": 694, "channel": 2, "startedAtMs": 100,
            "callbackUs": 120, "setupUs": 1, "authenticationUs": 80,
            "allocationUs": 1, "mailboxWaitUs": 1, "mailboxHoldUs": 1,
            "authenticated": true, "mailboxAccepted": true,
            "frameActiveAtEntry": false, "frameActiveAtExit": false
        ]
        let owner: [String: Any] = [
            "session": 3, "ordinal": 694, "channel": 2, "startedAtMs": 100,
            "mailboxAgeUs": 10, "processingUs": 20
        ]
        var timing: [String: Any] = [
            "schema": 1, "session": 3, "completed": 694,
            "latest": callback, "slowestRoute": callback,
            "slowestGps": callback, "latestOwner": owner, "slowestOwner": owner
        ]
        do {
            let old = try JSONDecoder().decode(RendererDeliveryTimingEvidence.self,
                from: JSONSerialization.data(withJSONObject: timing))
            assert(old.latestStarted == nil && old.started == nil,
                   "old timing evidence does not fabricate callback entry proof")
            timing["started"] = 695
            timing["latestStarted"] = [
                "session": 3, "ordinal": 695, "channel": 2,
                "startedAtMs": 200, "updatedAtMs": 201,
                "phase": "waiting_for_mailbox"
            ]
            let updated = try JSONDecoder().decode(RendererDeliveryTimingEvidence.self,
                from: JSONSerialization.data(withJSONObject: timing))
            assertEqual(updated.latestStarted?.ordinal, 695,
                        "incomplete callback remains distinct from latest completed callback")
            assertEqual(updated.latestStarted?.phase, "waiting_for_mailbox",
                        "callback progress is retained")
            let exported = try JSONDecoder().decode(RendererDeliveryTimingEvidence.self,
                from: JSONEncoder().encode(updated))
            assertEqual(exported, updated, "entry evidence survives export round trip")
        } catch {
            assert(false, "delivery timing compatibility: \(error)")
        }
        assertEqual(
            SecureRendererBenchmarkHTTPPolicy.connectionReuseHeaderName,
            "X-BikeComputer-Connection-Reuse",
            "the serial sweep uses the firmware connection-reuse contract"
        )
        assertEqual(
            SecureRendererBenchmarkHTTPPolicy.connectionReuseHeaderValue,
            "1",
            "the serial sweep explicitly opts into connection reuse"
        )
        assertEqual(
            SecureRendererBenchmarkHTTPPolicy.controlRequestTimeout,
            5,
            "control and metrics requests retain the tight five-second bound"
        )
        assertEqual(
            SecureRendererBenchmarkHTTPPolicy.frameRequestTimeout,
            12,
            "large pinned frame bodies receive physical tail headroom"
        )
        assert(
            SecureRendererBenchmarkHTTPPolicy.frameRequestTimeout > 8,
            "the frame deadline exceeds the failed physical deadline"
        )
        assert(
            SecureRendererBenchmarkHTTPPolicy.metricsRecoveryTimeout >
                SecureRendererBenchmarkHTTPPolicy.controlRequestTimeout * 2,
            "metrics recovery permits a fresh pinned-session retry"
        )
        assert(
            SecureRendererBenchmarkHTTPPolicy.screenshotRecoveryTimeout >
                SecureRendererBenchmarkHTTPPolicy.frameRequestTimeout,
            "checkpoint capture can retry after renewing its pinned session"
        )
        assert(
            SecureRendererBenchmarkHTTPPolicy.cleanupRecoveryTimeout >
                SecureRendererBenchmarkHTTPPolicy.controlRequestTimeout * 2,
            "Current cleanup can recover after a poisoned persistent socket"
        )
        assertEqual(
            SecureRendererBenchmarkHTTPPolicy.resourceTimeout,
            20,
            "the session resource ceiling remains bounded above the frame deadline"
        )
        var reuseRequest = URLRequest(url: URL(string: "https://device.invalid")!)
        SecureRendererBenchmarkHTTPPolicy.enableConnectionReuse(
            on: &reuseRequest
        )
        assertEqual(
            reuseRequest.value(forHTTPHeaderField:
                SecureRendererBenchmarkHTTPPolicy.connectionReuseHeaderName),
            "1",
            "the secure sweep request carries only the non-secret reuse marker"
        )
        let appGatesURL = URL(fileURLWithPath:
            "ios-app/BikeComputer/BikeComputer/Resources/renderer-benchmark-gates-v1.json"
        )
        let firmwareGatesURL = URL(fileURLWithPath:
            "esp32/tools/renderer_benchmark_gates.json"
        )
        guard let appGatesData = try? Data(contentsOf: appGatesURL),
              let firmwareGatesData = try? Data(contentsOf: firmwareGatesURL),
              let gates = try? RendererBenchmarkGates.decode(appGatesData) else {
            assert(false, "secure renderer benchmark gates decode")
            return
        }
        assertEqual(
            appGatesData,
            firmwareGatesData,
            "the in-app sweep uses the exact firmware benchmark gate contract"
        )
        assertEqual(gates.schema, 1, "secure benchmark gates retain schema 1")
        assertEqual(gates.absolute.maximumCoverageRejectedRenders, 4,
                    "temporary coverage allowance remains explicit until issue 402 is resolved")
        assertEqual(gates.absolute.maximumStaleRenders, 3,
                    "temporary coverage allowance does not relax the independent stale gate")
        assertEqual(
            gates.absolute.minimumMetricsSampleFraction,
            0.3,
            "secure benchmark sampling reflects serialized pinned HTTPS frames"
        )

        let mapFixture = RendererBenchmarkMapFixtureIdentity(
            id: "shanghai-map",
            sha256: String(repeating: "a", count: 64)
        )
        let routeFixture = RendererBenchmarkRouteFixtureIdentity(
            id: "shanghai-jingan-renderer-v1",
            sha256: String(repeating: "b", count: 64),
            mode: "ios-fixture-1hz"
        )
        guard let windowRequestData = try?
                RendererBenchmarkWindowWireContract.requestData(
                    profile: "current",
                    runId: "test-run",
                    repeatNumber: 2,
                    mapFixture: mapFixture,
                    routeFixture: routeFixture
                ),
              let windowRequest = try? JSONSerialization.jsonObject(
                with: windowRequestData
              ) as? [String: Any],
              let encodedMapFixture = windowRequest["mapFixture"]
                as? [String: Any],
              let encodedRouteFixture = windowRequest["routeFixture"]
                as? [String: Any] else {
            assert(false, "secure benchmark encodes the renderer-window request")
            return
        }
        assertEqual(
            windowRequest.keys.sorted(),
            [
                "mapFixture", "profile", "repeat", "routeFixture",
                "routeMode", "runId", "schema",
            ],
            "renderer-window request has exactly the firmware top-level fields"
        )
        assertEqual(
            encodedMapFixture.keys.sorted(),
            ["id", "sha256"],
            "renderer-window map identity has exactly two fields"
        )
        assertEqual(
            encodedRouteFixture.keys.sorted(),
            ["id", "sha256"],
            "renderer-window route identity excludes the evidence-only mode field"
        )
        assertEqual(
            windowRequest["routeMode"] as? String,
            routeFixture.mode,
            "renderer-window route mode remains a top-level firmware field"
        )
        assertEqual(
            windowRequest["repeat"] as? Int,
            2,
            "renderer-window repeat uses the firmware field name"
        )
        assertEqual(
            RendererBenchmarkWindowWireContract.acceptedStatusCode,
            202,
            "renderer-window requests accept the firmware asynchronous status"
        )
        assertEqual(
            RendererBenchmarkWindowWireContract.requestID(
                from: Data(#"{"ok":true,"requestId":17}"#.utf8)
            ),
            17,
            "renderer-window response decodes the firmware 202 body"
        )
        assert(
            RendererBenchmarkWindowWireContract.requestID(
                from: Data(#"{"ok":true,"requestId":0}"#.utf8)
            ) == nil,
            "renderer-window response rejects request ID zero"
        )
        assert(
            RendererBenchmarkWindowWireContract.requestID(
                from: Data(#"{"ok":false,"requestId":17}"#.utf8)
            ) == nil,
            "renderer-window response rejects a negative acknowledgement"
        )
        assert(
            RendererBenchmarkWindowWireContract.requestID(
                from: Data(#"{"ok":true}"#.utf8)
            ) == nil,
            "renderer-window response rejects a missing request ID"
        )

        let schedule = SecureRendererBenchmarkPlan.balancedSchedule().map {
            $0.map(\.wireName)
        }
        assertEqual(
            schedule,
            [
                ["flat", "current", "high", "medium"],
                ["current", "medium", "flat", "high"],
                ["medium", "high", "current", "flat"],
            ],
            "secure benchmark reproduces the balanced firmware-tool schedule"
        )
        assertEqual(
            SecureRendererBenchmarkPlan.checkpointIndexes(
                sampleCount: 120,
                fractions: gates.checkpointFractions
            ),
            [0, 30, 60, 90],
            "secure benchmark captures the four route checkpoints"
        )
        guard let fingerprints = try? String(
            contentsOfFile: "protocol/fixtures/renderer-tuning-v1.txt",
            encoding: .utf8
        ) else {
            assert(false, "secure benchmark loads the shared tuning fingerprints")
            return
        }
        assertEqual(
            RendererBenchmarkProfile.allCases.map {
                "\($0.wireName) \($0.expectedTuningFingerprint)"
            },
            fingerprints.split(whereSeparator: \.isNewline).map(String.init),
            "secure benchmark pins the firmware tuning fingerprints"
        )

        let metricsURL = URL(fileURLWithPath:
            "ios-app/BikeComputerTests/Fixtures/renderer-metrics-v1.json"
        )
        guard let metricsData = try? Data(contentsOf: metricsURL),
              let metrics = try? JSONDecoder().decode(
                RendererBenchmarkMetricsSnapshot.self,
                from: metricsData
              ) else {
            assert(false, "secure benchmark decodes the firmware metrics contract")
            return
        }
        let sample = RendererBenchmarkEvaluator.sample(
            snapshot: metrics,
            elapsedSeconds: 42
        )
        assertEqual(metrics.remoteDebug.lastFrameSnapshotWaitUs, 110,
                    "secure benchmark retains frame snapshot wait evidence")
        assertEqual(metrics.replayTransport?.markerRejectedNoActiveWindow, 221,
                    "export retains the missing-window diagnostic counter")
        assertEqual(metrics.memory.dmaHeap.windowMinimumFreeAttribution?.frameTransferActive, true,
                    "export retains DMA minimum attribution")
        let interrupted = RendererBenchmarkInterruptedEvidence(
            schema: 1, source: "bicino-debug-secure-sweep-interrupted-v1",
            automatedPassed: false, stopped: true, reason: "Stopped",
            cleanupRestoredCurrent: true, completedRuns: [],
            partialSamples: [], lastSnapshot: metrics
        )
        let interruptedData = try! JSONEncoder().encode(interrupted)
        let interruptedObject = try! JSONSerialization.jsonObject(
            with: interruptedData
        ) as! [String: Any]
        assertEqual(interruptedObject["automatedPassed"] as? Bool, false,
                    "partial evidence cannot claim a completed passing run")
        assert(RendererBenchmarkEvidenceSecurityPolicy.isSecretFree(
            jsonData: interruptedData
        ), "partial evidence uses the same secret-free export policy")
        assertEqual(metrics.remoteDebug.lastHttpActualBytes, 434_344,
                    "secure benchmark retains actual response body bytes")
        assertEqual(metrics.remoteDebug.lastHttpZeroWriteCalls, 4,
                    "secure benchmark retains TLS zero-write evidence")
        assertEqual(metrics.remoteDebug.lastHttpActiveTlsWriteUs, 500_000,
                    "secure benchmark retains active TLS-write time")
        guard let summary = RendererBenchmarkEvaluator.summary(
            snapshots: [metrics],
            samples: [sample]
        ) else {
            assert(false, "secure benchmark summarizes a metrics window")
            return
        }
        assertEqual(
            summary.minimumDmaFree,
            20_000,
            "secure benchmark retains the firmware DMA minimum"
        )
        for (coverage, stale) in [(3, 3), (4, 0), (5, 0), (4, 4)] {
            guard let summaryData = try? JSONEncoder().encode(summary),
                  var object = try? JSONSerialization.jsonObject(with: summaryData)
                    as? [String: Any] else {
                assert(false, "coverage boundary fixture encodes")
                return
            }
            object["coverageRejectedRenders"] = coverage
            object["staleRenders"] = stale
            guard let data = try? JSONSerialization.data(withJSONObject: object),
                  let boundarySummary = try? JSONDecoder().decode(
                    RendererBenchmarkRunSummary.self, from: data
                  ) else {
                assert(false, "coverage boundary fixture decodes")
                return
            }
            let failures = RendererBenchmarkEvaluator.evaluate(
                snapshots: [metrics], samples: [sample], summary: boundarySummary,
                durationSeconds: 1, screenshotCount: 0, checkpointCount: 0,
                expectedRouteSampleCount: 120, gates: gates
            )
            assertEqual(
                failures.filter { $0.hasPrefix("coverage_rejections:") },
                coverage > 4 ? ["coverage_rejections:5"] : [],
                "coverage allowance accepts four but rejects five"
            )
            assertEqual(
                failures.filter { $0.hasPrefix("stale_renders:") },
                stale > 3 ? ["stale_renders:4"] : [],
                "stale render gate remains independent of coverage allowance"
            )
        }
        assertEqual(
            summary.cryptoHeadroomRejections,
            0,
            "secure benchmark retains the zero crypto-rejection gate"
        )
        assertEqual(
            summary.cryptoOperationFailures,
            0,
            "secure benchmark retains the zero crypto-failure gate"
        )
        guard var diagnosticMetricsObject = try? JSONSerialization.jsonObject(
            with: metricsData
        ) as? [String: Any] else {
            assert(false, "secure benchmark creates diagnostic metrics fixture")
            return
        }
        diagnosticMetricsObject["replayTransport"] = [
            "gpsAuthenticationAccepted": 5,
            "gpsAuthenticationRejected": 1,
            "rbs1Detected": 4,
            "rbs1Decoded": 3,
            "rbs1Malformed": 1,
            "rbs1Unnegotiated": 0,
            "gpsMailboxAccepted": 3,
            "gpsMailboxRejected": 0,
            "markerAccepted": 2,
            "markerRejectedInvalid": 0,
            "markerRejectedNoActiveWindow": 1,
            "markerRejectedActiveFixtureUnavailable": 0,
            "markerRejectedFixtureMismatch": 0,
            "lastTransportEventAtMs": 12_345,
            "lastMarkerAtMs": 12_344,
            "lastActiveWindowId": 41,
            "lastSampleIndex": 12,
            "lastSampleCount": 120,
            "lastLoop": 2,
            "lastCandidateFixtureTag": 0x0fec_6228,
            "lastCandidateFixtureTagValid": true,
            "lastExpectedFixtureTag": 0x0fec_6228,
            "lastExpectedFixtureTagValid": true,
            "lastMarkerResult": "accepted",
        ] as [String: Any]
        if var memory = diagnosticMetricsObject["memory"] as? [String: Any],
           var dmaHeap = memory["dmaHeap"] as? [String: Any] {
            dmaHeap["windowMinimumFreeAttribution"] = [
                "phase": "render_complete",
                "observedAtMs": 12_300,
                "value": 20_000,
                "frameTransferActive": true,
            ] as [String: Any]
            dmaHeap["windowMinimumLargestBlockAttribution"] = [
                "phase": "metrics_snapshot",
                "observedAtMs": 12_345,
                "value": 10_000,
                "frameTransferActive": false,
            ] as [String: Any]
            memory["dmaHeap"] = dmaHeap
            diagnosticMetricsObject["memory"] = memory
        }
        guard let diagnosticMetricsData = try? JSONSerialization.data(
            withJSONObject: diagnosticMetricsObject
        ), let diagnosticMetrics = try? JSONDecoder().decode(
            RendererBenchmarkMetricsSnapshot.self,
            from: diagnosticMetricsData
        ), let replayTransport = diagnosticMetrics.replayTransport,
              let roundTripData = try? JSONEncoder().encode(diagnosticMetrics),
              let roundTripObject = try? JSONSerialization.jsonObject(
                with: roundTripData
              ) as? [String: Any],
              roundTripObject["replayTransport"] != nil else {
            assert(false, "replay transport diagnostics survive evidence decoding and encoding")
            return
        }
        assertEqual(
            replayTransport.markerRejectedNoActiveWindow,
            1,
            "pre-window replay rejection remains available to exported evidence"
        )
        assertEqual(
            replayTransport.lastMarkerResult,
            "accepted",
            "the last firmware admission result survives the evidence round trip"
        )
        assertEqual(
            diagnosticMetrics.memory.dmaHeap
                .windowMinimumFreeAttribution?.phase,
            "render_complete",
            "DMA low-water phase attribution survives evidence decoding"
        )
        assertEqual(
            diagnosticMetrics.memory.dmaHeap
                .windowMinimumFreeAttribution?.frameTransferActive,
            true,
            "DMA attribution retains only the non-secret frame-overlap bit"
        )
        let baseline = RendererBenchmarkEvidenceIdentity(
            deviceId: metrics.identity.deviceId,
            firmwareCommit: metrics.identity.firmwareCommit,
            firmwareVersion: "test",
            firmwareBuild: 1,
            board: metrics.identity.board,
            buildProfile: metrics.identity.buildProfile,
            storageBackend: "sdmmc",
            storagePowerCycleRequired: false,
            bootId: metrics.identity.bootId,
            resetReason: metrics.identity.resetReason
        )
        assertEqual(
            RendererBenchmarkEvaluator.identityFailures(
                snapshot: metrics,
                baseline: baseline,
                profile: .medium,
                runId: metrics.window.runId,
                repeatNumber: metrics.window.repeatNumber,
                mapFixture: metrics.identity.mapFixture,
                routeFixture: metrics.identity.routeFixture,
                windowId: metrics.window.id
            ),
            [],
            "secure benchmark accepts an exact window/build/fixture identity"
        )
        if var legacyMetricsObject = try? JSONSerialization.jsonObject(
            with: metricsData
        ) as? [String: Any],
           var memory = legacyMetricsObject["memory"] as? [String: Any],
           var dmaHeap = memory["dmaHeap"] as? [String: Any] {
            dmaHeap.removeValue(forKey: "cryptoCountersScope")
            memory["dmaHeap"] = dmaHeap
            legacyMetricsObject["memory"] = memory
            if let legacyMetricsData = try? JSONSerialization.data(
                withJSONObject: legacyMetricsObject
            ),
               let legacyMetrics = try? JSONDecoder().decode(
                RendererBenchmarkMetricsSnapshot.self,
                from: legacyMetricsData
               ) {
                assertEqual(
                    RendererBenchmarkEvaluator.identityFailures(
                        snapshot: legacyMetrics,
                        baseline: baseline,
                        profile: .medium,
                        runId: legacyMetrics.window.runId,
                        repeatNumber: legacyMetrics.window.repeatNumber,
                        mapFixture: legacyMetrics.identity.mapFixture,
                        routeFixture: legacyMetrics.identity.routeFixture,
                        windowId: legacyMetrics.window.id
                    ),
                    ["stale_identity:crypto_counter_scope"],
                    "secure benchmark reports old cumulative crypto counters"
                )
            } else {
                assert(false, "secure benchmark decodes the legacy crypto-counter shape")
            }
        } else {
            assert(false, "secure benchmark constructs a legacy crypto-counter fixture")
        }

        let pixels = Data([0x00, 0xf8, 0xe0, 0x07])
        var frame = Data("BCF1".utf8)
        appendUInt16LE(32, to: &frame)
        appendUInt16LE(0, to: &frame)
        appendUInt32LE(7, to: &frame)
        appendUInt32LE(9, to: &frame)
        appendUInt16LE(2, to: &frame)
        appendUInt16LE(1, to: &frame)
        appendUInt16LE(4, to: &frame)
        frame.append(contentsOf: [1, 0])
        appendUInt32LE(UInt32(pixels.count), to: &frame)
        appendUInt32LE(RendererBenchmarkFrameDecoder.crc32(pixels), to: &frame)
        frame.append(pixels)
        guard let decoded = try? RendererBenchmarkFrameDecoder.decode(
            frame,
            expectedPanelWidth: 2,
            expectedPanelHeight: 1,
            rotationQuarters: 1
        ) else {
            assert(false, "secure benchmark frame decoder accepts valid RGB565")
            return
        }
        assertEqual(decoded.sequence, 7, "decoded frame retains its sequence")
        assertEqual(decoded.width, 1, "quarter-turn frame width is rotated")
        assertEqual(decoded.height, 2, "quarter-turn frame height is rotated")
        assertEqual(
            Array(decoded.rgba),
            [0, 255, 0, 255, 255, 0, 0, 255],
            "RGB565 frames are rotated and converted to RGBA deterministically"
        )
        assertEqual(
            RendererBenchmarkCheckpointFramePolicy.decision(
                capturedAtMs: 1_005,
                markerReceivedAtMs: 1_000,
                maximumAgeMs: 2_500
            ),
            .accept(lagMs: 5),
            "the first timestamp-bound checkpoint frame is accepted"
        )
        assertEqual(
            RendererBenchmarkCheckpointFramePolicy.decision(
                capturedAtMs: 999,
                markerReceivedAtMs: 1_000,
                maximumAgeMs: 2_500
            ),
            .beforeMarker,
            "a cached frame from before the marker is consumed but rejected"
        )
        assertEqual(
            RendererBenchmarkCheckpointFramePolicy.decision(
                capturedAtMs: 3_501,
                markerReceivedAtMs: 1_000,
                maximumAgeMs: 2_500
            ),
            .tooLate(lagMs: 2_501),
            "a checkpoint frame outside the marker-age gate is rejected"
        )
        var corruptFrame = frame
        corruptFrame[corruptFrame.count - 1] ^= 0xff
        assert(
            (try? RendererBenchmarkFrameDecoder.decode(
                corruptFrame,
                expectedPanelWidth: 2,
                expectedPanelHeight: 1,
                rotationQuarters: 1
            )) == nil,
            "secure benchmark rejects a corrupt screenshot frame"
        )

        assert(
            RendererBenchmarkEvidenceSecurityPolicy.isSecretFree(
                jsonData: Data(#"{"deviceId":"abc","passed":true}"#.utf8)
            ),
            "non-secret benchmark evidence is exportable"
        )
        let transportEvidence = RendererBenchmarkBLETransportEvidence(
            schema: 1,
            capturedAtUptimeMs: 12_345,
            queueDepth: 2,
            queueMaximumDepth: 7,
            oldestPendingAgeMs: 1_200,
            retryAgeMs: 800,
            enqueuedFrames: 100,
            flushedFrames: 90,
            droppedFrames: 0,
            rejectedFrames: 1,
            coalescedFrames: 9,
            retrySchedules: 3,
            backpressureStops: 4,
            gpsCoalescedFrames: 6,
            routeCoalescedFrames: 2,
            settingsCoalescedFrames: 1,
            inFlightClass: NavigationWriteClass.gpsPosition.rawValue,
            inFlightAgeMs: 1_500,
            acknowledgementCompletions: 89,
            acknowledgementErrors: 1,
            acknowledgementTimeouts: 0,
            lastAcknowledgementMs: 40,
            maximumAcknowledgementMs: 1_700
        )
        guard let transportEvidenceData = try? JSONEncoder().encode(
            transportEvidence
        ) else {
            assert(false, "BLE transport evidence encodes")
            return
        }
        assert(
            RendererBenchmarkEvidenceSecurityPolicy.isSecretFree(
                jsonData: transportEvidenceData
            ),
            "BLE queue and acknowledgement evidence contains no secret fields"
        )
        let legacyTimingJSON = Data(#"{"schema":1,"emittedSamples":1,"timerCallbacks":0,"lastTimerLatenessMs":0,"maximumTimerLatenessMs":0}"#.utf8)
        guard var timing = try? JSONDecoder().decode(
            RendererBenchmarkReplayTimingEvidence.self, from: legacyTimingJSON
        ) else {
            assert(false, "legacy replay timing evidence decodes")
            return
        }
        assert(timing.schedulerActive == nil,
               "older evidence does not invent a scheduler state")
        timing.schedulerActive = true
        var startupTrace = RendererBenchmarkStartupTrace()
        startupTrace.recordNetworkTransport("hotspot")
        assertEqual(startupTrace.networkTransport, "hotspot", "record network mode, not network identity")
        startupTrace.recordNetworkTransport("private-network-name")
        assert(startupTrace.networkTransport == nil, "unknown transport cannot export an SSID or URL")
        startupTrace.recordNetworkTransport("lan")
        for index in 0..<(RendererBenchmarkStartupTrace.maximumSamples + 3) {
            let startupSample = RendererBenchmarkStartupSample(
                phase: "metrics_\(index)",
                bleTransport: transportEvidence,
                replayTiming: timing,
                window: metrics.window,
                routeReplay: metrics.routeReplay,
                replayTransport: metrics.replayTransport,
                renderCount: metrics.render.jobs.completed,
                psramFree: metrics.memory.psram.free,
                psramLargest: metrics.memory.psram.largestBlock
            )
            startupTrace.record(startupSample)
            startupTrace.recordWarmupBoundary(startupSample)
        }
        assert(startupTrace.samples.count == 128 && startupTrace.droppedSamples == 3,
               "startup trace remains bounded and counts discarded samples")
        assert(startupTrace.samples.first?.phase == "metrics_3" &&
               startupTrace.samples.last?.phase == "metrics_130",
               "startup trace retains the latest failure context")
        assert(startupTrace.warmupBoundaries?.count == 32 &&
               startupTrace.warmupBoundaries?.first?.phase == "metrics_0",
               "bounded warm-up evidence survives failure-ring eviction")
        guard let traceData = try? JSONEncoder().encode(startupTrace),
              let decodedTrace = try? JSONDecoder().decode(
                RendererBenchmarkStartupTrace.self, from: traceData
              ) else {
            assert(false, "startup trace round trips")
            return
        }
        assert(decodedTrace.samples == startupTrace.samples &&
               decodedTrace.droppedSamples == startupTrace.droppedSamples,
               "startup evidence preserves scheduler, queue, window and marker state")
        assert(decodedTrace.warmupBoundaries == startupTrace.warmupBoundaries &&
               decodedTrace.networkTransport == "lan",
               "warm-up boundaries and sanitized network mode survive export")
        let oldTrace = Data(#"{"samples":[],"droppedSamples":0}"#.utf8)
        let decodedOldTrace = try? JSONDecoder().decode(RendererBenchmarkStartupTrace.self,
                                                       from: oldTrace)
        assert(decodedOldTrace != nil && decodedOldTrace?.warmupBoundaries == nil,
               "older startup exports remain readable")
        assert(RendererBenchmarkEvidenceSecurityPolicy.isSecretFree(jsonData: traceData),
               "startup trace follows the same secret-free export policy")
        assert(
            !RendererBenchmarkEvidenceSecurityPolicy.isSecretFree(
                jsonData: Data(#"{"sessionToken":"secret"}"#.utf8)
            ),
            "benchmark evidence rejects transfer tokens"
        )
        assert(
            !RendererBenchmarkEvidenceSecurityPolicy.isSecretFree(
                jsonData: Data(#"{"baseURL":"https://device"}"#.utf8)
            ),
            "benchmark evidence rejects device session origins"
        )
    }


    static func testSecureRendererBenchmarkReadiness() {
        func blocker(
            isConnected: Bool = true,
            isNavigationReady: Bool = true,
            supportsRendererDiagnostics: Bool = true,
            supportsRendererBenchmarkSample: Bool = true,
            isNavigationActive: Bool = false,
            hasSecureSession: Bool = true,
            hasActiveMap: Bool = true,
            hasManifestReceipt: Bool = true,
            hasMapBounds: Bool = true,
            storageBackend: String? = "sdmmc",
            storagePowerCycleRequired: Bool? = false,
            manualReplayIsRunning: Bool = false
        ) -> SecureRendererBenchmarkReadinessBlocker? {
            SecureRendererBenchmarkReadiness.blocker(
                for: SecureRendererBenchmarkReadinessInputs(
                    isConnected: isConnected,
                    isNavigationReady: isNavigationReady,
                    supportsRendererDiagnostics: supportsRendererDiagnostics,
                    supportsRendererBenchmarkSample:
                        supportsRendererBenchmarkSample,
                    isNavigationActive: isNavigationActive,
                    hasSecureSession: hasSecureSession,
                    hasActiveMap: hasActiveMap,
                    hasManifestReceipt: hasManifestReceipt,
                    hasMapBounds: hasMapBounds,
                    storageBackend: storageBackend,
                    storagePowerCycleRequired: storagePowerCycleRequired,
                    manualReplayIsRunning: manualReplayIsRunning
                )
            )
        }

        assertEqual(blocker(), nil, "complete secure sweep state is ready")
        assertEqual(
            blocker(supportsRendererBenchmarkSample: false),
            .rendererBenchmarkSampleUnsupported,
            "secure sweep requires atomic GPS-plus-marker delivery"
        )
        assertEqual(
            blocker(hasSecureSession: false),
            .secureSessionUnavailable,
            "secure sweep requires the in-memory pinned HTTPS session"
        )
        assertEqual(
            blocker(hasActiveMap: false),
            .activeMapUnavailable,
            "secure sweep reports missing active-map status"
        )
        assertEqual(
            blocker(hasManifestReceipt: false),
            .manifestReceiptUnavailable,
            "secure sweep requires the active manifest receipt"
        )
        assertEqual(
            blocker(hasMapBounds: false),
            .mapBoundsUnavailable,
            "secure sweep requires validated active-map bounds"
        )
        assertEqual(
            blocker(storageBackend: nil),
            .storageStatusUnavailable,
            "secure sweep distinguishes missing storage status"
        )
        assertEqual(
            blocker(storageBackend: "legacy_spi_migration"),
            .nativeSDMMCRequired,
            "secure sweep rejects the migration storage fallback"
        )
        assertEqual(
            blocker(storagePowerCycleRequired: true),
            .nativeSDMMCRequired,
            "secure sweep retains the full-power-cycle SDMMC gate"
        )
        assertEqual(
            blocker(manualReplayIsRunning: true),
            .manualReplayRunning,
            "secure sweep cannot overlap the manual replay"
        )
    }

    static func testDeviceBLEProtocolConstants() {
        assertEqual(DeviceBLEProtocol.serviceUUIDString, "9D7B3F30-3F6A-4D1C-9F6D-1FBF0E8B1800", "service UUID must stay firmware-compatible")
        assertEqual(DeviceBLEProtocol.navigationCharacteristicUUIDString, "2A6E", "navigation characteristic UUID must stay firmware-compatible")
        assertEqual(DeviceBLEProtocol.routeGeometryCharacteristicUUIDString, "2A6F", "route characteristic UUID must stay firmware-compatible")
        assertEqual(DeviceBLEProtocol.gpsPositionCharacteristicUUIDString, "2A72", "GPS characteristic UUID must stay firmware-compatible")
        assertEqual(DeviceBLEProtocol.settingsCharacteristicUUIDString, "2A73", "settings characteristic UUID must stay firmware-compatible")
        assertEqual(DeviceBLEProtocol.routeGeometryFallbackPrefix, "MAPR", "route fallback remains framed over navigation writes")
        assertEqual(DeviceBLEProtocol.gpsPositionFallbackPrefix, "GPSP", "GPS fallback remains framed over navigation writes")
        assertEqual(DeviceBLEProtocol.settingsFallbackPrefix, "MSET", "settings fallback remains framed over navigation writes")
        assertEqual(DeviceBLEProtocol.mapTransferControlPrefix, "MTRN", "map transfer control remains framed over navigation writes")
        assertEqual(DeviceBLEProtocol.mapTransferStatusPrefix, "MSTS", "map transfer status remains framed over navigation notifications")
        assertEqual(DeviceBLEProtocol.mapTransferStatusChunkPrefix, "MSTC", "chunked map transfer status remains firmware-compatible")
        assertEqual(DeviceBLEProtocol.deviceTransferControlPrefix, "DTRN", "generic transfer control remains firmware-compatible")
        assertEqual(DeviceBLEProtocol.deviceTransferStatusPrefix, "DSTS", "generic transfer status remains firmware-compatible")
        assertEqual(DeviceBLEProtocol.soundPlayPrefix, "SNDP", "sound playback remains firmware-compatible")
        assertEqual(DeviceBLEProtocol.powerButtonHonkPrefix, "SNDH", "PWR honk configuration remains firmware-compatible")
        assertEqual(DeviceBLEProtocol.powerButtonHonkStatusPrefix, "SNHA", "PWR honk acknowledgement remains firmware-compatible")
        assertEqual(DeviceBLEProtocol.destinationCatalogChunkPrefix, "DLST", "destination catalogs use DLST chunks")
        assertEqual(DeviceBLEProtocol.destinationRequestPrefix, "DREQ", "device destination requests use DREQ")
        assertEqual(DeviceBLEProtocol.destinationStatusPrefix, "DNST", "destination route statuses use DNST")
        assertEqual(DeviceBLEProtocol.workoutStartRequestPrefix, "WREQ", "device workout starts use WREQ")
        assertEqual(DeviceBLEProtocol.powerButtonHonkAcknowledgementCapabilityMask, 4, "PWR honk acknowledgement uses capability bit 2")
        assertEqual(DeviceBLEProtocol.independentMapProfilesCapabilityMask, 8, "independent map profiles use capability bit 3")
        assertEqual(DeviceBLEProtocol.extendedMapVisibilityCapabilityMask, 16, "extended map visibility uses capability bit 4")
        assertEqual(DeviceBLEProtocol.batteryStatusScreenCapabilityMask, 32, "Battery Status support uses capability bit 5")
        assertEqual(DeviceBLEProtocol.destinationPickerCapabilityMask, 64, "destination picker support uses capability bit 6")
        assertEqual(DeviceBLEProtocol.workoutTelemetryCapabilityMask, 128, "workout telemetry uses capability bit 7")
        assertEqual(DeviceBLEProtocol.birdsEyeMapNavigationExtendedCapabilityMask, 1, "bird's-eye Map + Navigation uses extended capability bit 0")
        assertEqual(DeviceBLEProtocol.birdsEyeMapNavigationPerspectiveExtendedCapabilityMask, 2, "bird's-eye perspective uses extended capability bit 1")
        assertEqual(DeviceBLEProtocol.birdsEyeMapNavigationStrongerPerspectiveExtendedCapabilityMask, 4, "stronger bird's-eye perspectives use extended capability bit 2")
        assertEqual(DeviceBLEProtocol.streetLabelsCapabilityMask, 1 << 8, "CAP2 bit 8 advertises street-label profiles")
        assertEqual(DeviceBLEProtocol.birdsEyeMapNavigationCapabilityMask, 1 << 9, "CAP2 bit 9 advertises bird's-eye Map + Navigation")
        assertEqual(DeviceBLEProtocol.birdsEyeMapNavigationPerspectiveCapabilityMask, 1 << 10, "CAP2 bit 10 advertises bird's-eye perspective")
        assertEqual(DeviceBLEProtocol.birdsEyeMapNavigationStrongerPerspectiveCapabilityMask, 1 << 11, "CAP2 bit 11 advertises stronger bird's-eye perspectives")
        assertEqual(DeviceBLEProtocol.osm3DBuildingsCapabilityMask, 1 << 12, "CAP2 bit 12 advertises OSM 3D buildings")
        assertEqual(DeviceBLEProtocol.explicitInvalidGPSHeadingCapabilityMask, 1 << 13, "CAP2 bit 13 advertises explicit invalid GPS headings")
        assertEqual(DeviceBLEProtocol.scopedWatchControllerCapabilityMask, 1 << 14, "CAP2 bit 14 advertises scoped Watch control")
        assertEqual(DeviceBLEProtocol.rideAutomationCapabilityMask, 1 << 15, "CAP2 bit 15 advertises ride automation without colliding with Watch control")
        assertEqual(DeviceBLEProtocol.remoteDeviceDebugCapabilityMask, 1 << 16, "CAP2 bit 16 advertises remote device debugging without colliding with ride automation")
        assertEqual(DeviceBLEProtocol.gpsPositionQualityV1CapabilityMask, 1 << 17, "CAP2 bit 17 advertises GPS quality v1")
        assertEqual(DeviceBLEProtocol.rendererDiagnosticsCapabilityMask, 1 << 18, "CAP2 bit 18 advertises renderer diagnostics")
        assertEqual(DeviceBLEProtocol.automaticDisplayOffCapabilityMask, 1 << 19, "CAP2 bit 19 advertises automatic display-off")
        assertEqual(DeviceBLEProtocol.displayInactivityTimeoutsCapabilityMask, 1 << 28, "CAP2 bit 28 advertises configurable display inactivity timeouts")
        assertEqual(DeviceBLEProtocol.rideDiagnosticsCapabilityMask, 1 << 20, "CAP2 bit 20 advertises persistent ride diagnostics")
        assertEqual(DeviceBLEProtocol.detailedRideDiagnosticsCapabilityMask, 1 << 21, "CAP2 bit 21 advertises detailed ride diagnostics")
        assertEqual(DeviceBLEProtocol.rideDeliveryAcknowledgementCapabilityMask, 1 << 22, "CAP2 bit 22 advertises reliable ride delivery")
        assertEqual(DeviceBLEProtocol.screenConfigurationCapabilityMask, 1 << 26, "CAP2 bit 26 advertises configurable screen instances")
        assertEqual(DeviceBLEProtocol.worldRadioCapabilityMask, 1 << 27, "CAP2 bit 27 stays reserved for World Radio firmware without colliding with renderer or Watch capabilities")
        assertEqual(DeviceBLEProtocol.rendererBenchmarkSampleCapabilityMask, 1 << 23, "CAP2 bit 23 advertises atomic renderer replay samples")
        assertEqual(DeviceBLEProtocol.watchGPSMotionEvidenceV1CapabilityMask, 1 << 25, "CAP2 bit 25 advertises Watch GPS motion evidence")
        assertEqual(DeviceBLEProtocol.rendererBenchmarkWindowPrefix, "RBW1", "ordinary renderer windows stay firmware-compatible")
        assertEqual(DeviceBLEProtocol.deviceCapabilitiesVersion, 44,
                    "capability version negotiates per-screen 3D Map Details")
        assertEqual(RideBLEGeneratedProtocolV1.extendedMap3DDetailsFeature, 1 << 15,
                    "extended bit 15 advertises 3D Map Details")
        assertEqual(RideBLEGeneratedProtocolV1.extendedMap3DDetailsMinimumClientVersion, 44,
                    "the opt-out is available to version 44 clients")
        assertEqual(RideBLEGeneratedProtocolV1.extendedExplicitLeaseFeature, 1 << 12,
                    "extended bit 12 advertises explicit owner leases")
        assertEqual(RideBLEGeneratedProtocolV1.extendedExplicitLeaseMinimumClientVersion, 41,
                    "explicit leases require the version 41 client")
        assertEqual(RideBLEGeneratedProtocolV1.extendedMusicLifecycleFeature, 1 << 13,
                    "extended bit 13 advertises the Music pairing lifecycle")
        assertEqual(RideBLEGeneratedProtocolV1.extendedMusicLifecycleMinimumClientVersion, 42,
                    "the Music pairing lifecycle requires the version 42 client")
        assertEqual(RideBLEGeneratedProtocolV1.extendedDeviceLanguageV1Feature, 1 << 14,
                    "extended bit 14 advertises the device language")
        assertEqual(RideBLEGeneratedProtocolV1.extendedDeviceLanguageV1MinimumClientVersion, 43,
                    "the device language requires the version 43 client")
        assertEqual(RideBLEGeneratedProtocolV1.deviceLanguageTLVType, 7, "the language record is CAP2 type 7")
        assertEqual(RideBLEGeneratedProtocolV1.deviceLanguageSettingID, 42, "the language is map setting 42")
        assertEqual(RideBLEGeneratedProtocolV1.extendedMapNavigationStreetNameFeature, 1 << 10,
                    "extended bit 10 advertises the Map + Navigation street-name setting")
        assertEqual(RideBLEGeneratedProtocolV1.extendedMapNavigationStreetNameMinimumClientVersion, 39,
                    "the street-name setting requires the version 39 client")
        assertEqual(RideBLEGeneratedProtocolV1.extendedMapNavigationGuidanceSizeFeature, 1 << 11,
                    "extended bit 11 advertises the Map + Navigation turn panel size")
        assertEqual(RideBLEGeneratedProtocolV1.extendedMapNavigationGuidanceSizeMinimumClientVersion, 40,
                    "the turn panel size requires the version 40 client")
        assertEqual(RideBLEGeneratedProtocolV1.extendedBoardDisplayMetadataFeature, 1 << 4, "extended bit 4 advertises board display metadata without reusing terrain bit 31")
        assertEqual(RideBLEGeneratedProtocolV1.extendedBoardDisplayMetadataMinimumClientVersion, 34, "board metadata requires the coordinated version 34 client")
        assertEqual(RideBLEGeneratedProtocolV1.boardDisplayTLVType, 4, "board metadata has its own TLV after the extended feature word")
        assertEqual(RideBLEGeneratedProtocolV1.extendedPositionSourceMetadataFeature, 1 << 5, "extended bit 5 advertises the position-source record")
        assertEqual(RideBLEGeneratedProtocolV1.extendedPositionSourceMetadataMinimumClientVersion, 35, "the position-source record requires the coordinated version 35 client")
        assertEqual(RideBLEGeneratedProtocolV1.positionSourceTLVType, 5, "the position-source record has its own TLV after the display record")
        assertEqual(RideBLEGeneratedProtocolV1.positionSourcePayloadBytes, 4, "the position-source record is four bytes")
        assert(DevicePositionSourceMetadata(payload: Data([1, 3, 1, 0]))?.hasGNSSReceiver == true, "phone plus LC76G parses as a receiver board")
        assert(DevicePositionSourceMetadata(payload: Data([1, 3, 1, 0]))?.receiverName == "Quectel LC76G", "module 1 names the Quectel LC76G")
        assert(DevicePositionSourceMetadata(payload: Data([1, 1, 0, 0]))?.hasGNSSReceiver == false, "phone-only boards parse without a receiver")
        assert(DevicePositionSourceMetadata(payload: Data([1, 1, 0, 0]))?.label == "iPhone", "phone-only boards are labelled by the phone")
        assert(DevicePositionSourceMetadata(payload: Data([1, 2, 1, 0])) == nil, "a record without the phone source is rejected")
        assert(DevicePositionSourceMetadata(payload: Data([1, 3, 0, 0])) == nil, "the GNSS flag without a module is rejected")
        assert(DevicePositionSourceMetadata(payload: Data([1, 1, 1, 0])) == nil, "a module without the GNSS flag is rejected")
        assert(DevicePositionSourceMetadata(payload: Data([1, 3, 2, 0])) == nil, "an unknown receiver module is rejected")
        assert(DevicePositionSourceMetadata(payload: Data([2, 1, 0, 0])) == nil, "an unknown record version is rejected")
        assert(DevicePositionSourceMetadata(payload: Data([1, 1, 0])) == nil, "a short record is rejected")
        assertEqual(RideBLEGeneratedProtocolV1.extendedRouteElevationV1Feature, 1 << 2, "extended bit 2 advertises route elevation profiles")
        assertEqual(RideBLEGeneratedProtocolV1.extendedRouteElevationV1MinimumClientVersion, 32, "route elevation negotiation requires protocol 32")
        assertEqual(RideBLEGeneratedProtocolV1.extendedMapPoisFeature, 1 << 3, "extended bit 3 advertises map POIs and Nearby")
        assertEqual(RideBLEGeneratedProtocolV1.extendedMapPoisMinimumClientVersion, 33, "POI negotiation requires protocol 33")
        assertEqual(RideBLEGeneratedProtocolV1.extendedFriendMarkerScaleV1Feature, 1 << 1, "extended bit 1 advertises the shared friend-marker size")
        assertEqual(RideBLEGeneratedProtocolV1.extendedFriendMarkerScaleV1MinimumClientVersion, 31, "friend-marker size negotiation requires protocol 31")
        assertEqual(DeviceBLEProtocol.friendMarkerScaleSettingID, 39, "the friend-marker size uses the first free global setting ID")
        assertEqual(RideBLEGeneratedProtocolV1.workoutZonesV1Feature, 1 << 29, "CAP2 bit 29 advertises versioned workout zones without reusing the display inactivity capability")
        assertEqual(RideBLEGeneratedProtocolV1.workoutZonesV1MinimumClientVersion, 27, "zone negotiation requires protocol 27, independent of the iOS version")
        assertEqual(DeviceBLEProtocol.topographicContoursCapabilityMask, 1 << 30, "CAP2 bit 30 advertises signed topographic contour support")
        assertEqual(RideBLEGeneratedProtocolV1.topographicContoursMinimumClientVersion, 28, "topographic contour negotiation requires protocol 28")
        assertEqual(RideBLEGeneratedProtocolV1.workoutZoneMaximumFrameBytes, 132, "bounded zone frames fit the documented protected ATT write budget")
        assertEqual(DeviceBLEProtocol.rendererBenchmarkSampleCapabilityMask, 1 << 23, "CAP2 bit 23 advertises atomic renderer replay samples")
        assertEqual(DeviceBLEProtocol.watchGPSMotionEvidenceV1CapabilityMask, 1 << 25, "CAP2 bit 25 advertises Watch GPS motion evidence")
        assertEqual(DeviceBLEProtocol.rendererBenchmarkWindowPrefix, "RBW1", "ordinary renderer windows stay firmware-compatible")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationRotationSettingID, 37, "navigation orientation has an independent setting")
        assertEqual(RideBLEGeneratedProtocolV1.mapNavigationOrientationFeature, 1 << 24, "orientation capability has its own bit")
        assertEqual(DeviceBLEProtocol.rendererMetricsRequestPrefix, "RDMS", "renderer metrics requests use RDMS")
        assertEqual(DeviceBLEProtocol.rendererMetricsResponsePrefix, "RDMT", "renderer metrics responses use RDMT")
        assertEqual(DeviceBLEProtocol.rendererMetricsChunkPrefix, "RDMC", "renderer metrics chunks use RDMC")
        assertEqual(DeviceBLEProtocol.rendererBenchmarkMarkerPrefix, "RBM1", "renderer replay markers use RBM1")
        assertEqual(DeviceBLEProtocol.workoutTelemetryCharacteristicUUIDString,
                    "9D7B3F30-3F6A-4D1C-9F6D-1FBF0E8B1003",
                    "workout telemetry uses the dedicated 128-bit characteristic")
        assertEqual(DeviceBLEProtocol.screenConfigurationCharacteristicUUIDString,
                    "9D7B3F30-3F6A-4D1C-9F6D-1FBF0E8B1005",
                    "screen configuration uses the dedicated owner-only characteristic")
        assertEqual(DeviceBLEProtocol.workoutTelemetryFallbackPrefix, "WTLM",
                    "workout telemetry fallback remains explicitly framed")
        assertEqual(DeviceBLEProtocol.serviceRoadsVisibilityMask, 0x400, "service roads use visibility bit 10")
        assertEqual(DeviceBLEProtocol.tracksVisibilityMask, 0x800, "tracks use visibility bit 11")
        assertEqual(DeviceBLEProtocol.extendedVisibilityMarker, 0x1000, "extended visibility uses marker bit 12")
        assertEqual(DeviceBLEProtocol.contoursVisibilityMask, 0x2000, "topographic contours use visibility bit 13")
        assertEqual(DeviceBLEProtocol.defaultStreetWidth, 4, "street width defaults to 4 px")
        assertEqual(DeviceBLEProtocol.absoluteStreetWidth(fromLegacyBoost: 0), 4, "legacy zero boost migrates to the default absolute width")
        assertEqual(DeviceBLEProtocol.absoluteStreetWidth(fromLegacyBoost: 4), 8, "legacy boosts migrate relative to the default width")
        assertEqual(DeviceBLEProtocol.legacyStreetWidthBoost(fromAbsoluteWidth: 1), -3, "one-pixel streets retain the legacy wire encoding")
        assertEqual(DeviceBLEProtocol.legacyStreetWidthBoost(fromAbsoluteWidth: 4), 0, "default street width uses a zero wire boost")
        assertEqual(DeviceBLEProtocol.brightnessSettingID, 12, "brightness uses firmware setting ID 12")
        assertEqual(DeviceBLEProtocol.normalizedBrightnessPercent(-1), 5, "brightness clamps below the device range")
        assertEqual(DeviceBLEProtocol.normalizedBrightnessPercent(65.4), 65, "brightness uses whole-number percent")
        assertEqual(DeviceBLEProtocol.normalizedBrightnessPercent(101), 100, "brightness clamps above the device range")
        assertEqual(DeviceBLEProtocol.normalizedBrightnessPercent(.nan), 100, "invalid stored brightness restores the compatibility default")
        assertEqual(DeviceBLEProtocol.enabledScreensSettingID, 13, "enabled screens use firmware setting ID 13")
        assertEqual(DeviceBLEProtocol.defaultScreenSettingID, 14, "default screen uses firmware setting ID 14")
        assertEqual(DeviceBLEProtocol.disconnectedSleepTimeoutSettingID, 15, "disconnected sleep timeout uses firmware setting ID 15")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationMinPolygonSizeSettingID, 16, "Map + Navigation polygon size uses setting ID 16")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationDetailLevelSettingID, 17, "Map + Navigation detail uses setting ID 17")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationRouteLineWidthSettingID, 18, "Map + Navigation route width uses setting ID 18")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationZoomLevelSettingID, 19, "Map + Navigation zoom uses setting ID 19")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationVisibilityMaskSettingID, 20, "Map + Navigation visibility uses setting ID 20")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationStreetLineWidthSettingID, 21, "Map + Navigation street width uses setting ID 21")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationPositionMarkerScaleSettingID, 22, "Map + Navigation marker scale uses setting ID 22")
        assertEqual(DeviceBLEProtocol.phoneBatteryLevelSettingID, 23, "phone battery level uses firmware setting ID 23")
        assertEqual(DeviceBLEProtocol.phoneBatteryChargingSettingID, 24, "phone charging state uses firmware setting ID 24")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationBirdsEyeViewSettingID, 25, "bird's-eye Map + Navigation uses setting ID 25")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationBirdsEyePerspectiveSettingID, 26, "bird's-eye perspective uses setting ID 26")
        assertEqual(DeviceBLEProtocol.mapLabelDensitySettingID, 27, "Map street-label density uses setting ID 27")
        assertEqual(DeviceBLEProtocol.mapLabelLanguageModeSettingID, 28, "Map street-label language uses setting ID 28")
        assertEqual(DeviceBLEProtocol.mapLabelTextSizeSettingID, 29, "Map street-label size uses setting ID 29")
        assertEqual(DeviceBLEProtocol.mapLabelOrientationSettingID, 30, "Map street-label orientation uses setting ID 30")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationLabelDensitySettingID, 31, "Map + Navigation street-label density uses setting ID 31")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationLabelLanguageModeSettingID, 32, "Map + Navigation street-label language uses setting ID 32")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationLabelTextSizeSettingID, 33, "Map + Navigation street-label size uses setting ID 33")
        assertEqual(DeviceBLEProtocol.mapPlusNavigationLabelOrientationSettingID, 34, "Map + Navigation street-label orientation uses setting ID 34")
        assertEqual(DeviceBLEProtocol.mapPlusNavigation3DBuildingsSettingID, 35, "Map + Navigation 3D buildings use setting ID 35")
        assertEqual(DeviceBLEProtocol.automaticDisplayOffSettingID, 36, "automatic display-off uses firmware setting ID 36")
        assertEqual(DeviceBLEProtocol.displayInactivityTimeoutsSettingID, 38, "display inactivity timeouts use firmware setting ID 38")
        assertEqual(
            DeviceBLEProtocol.displayInactivityTimeoutsSettingValue(
                dimAfterSeconds: 15,
                displayOffAfterSeconds: 45
            )!,
            Int32(0x002D000F),
            "display inactivity timeouts use one atomic packed value"
        )
        assertEqual(
            DeviceBLEProtocol.displayInactivityTimeoutsSettingValue(
                dimAfterSeconds: 60,
                displayOffAfterSeconds: 45
            ),
            nil,
            "display inactivity timeout encoding rejects off-before-dim values"
        )
        assertEqual(DeviceBLEProtocol.defaultMapStreetLabelsEnabled, true, "Map street labels default to enabled")
        assertEqual(DeviceBLEProtocol.defaultMapPlusNavigationStreetLabelsEnabled, false, "Map + Navigation street labels default to disabled")
        assertEqual(DeviceBLEProtocol.defaultStreetLabelDensity, 2, "street labels default to Balanced density")
        assertEqual(DeviceBLEProtocol.defaultStreetLabelLanguageMode, 2, "street labels default to Local + Preferred language")
        assertEqual(DeviceBLEProtocol.defaultStreetLabelTextSize, 0, "street labels default to the new Small tier")
        assertEqual(DeviceBLEProtocol.defaultStreetLabelOrientation, 1, "street labels default to Keep Upright")
        assertEqual(DeviceBLEProtocol.effectiveStreetLabelDensity(enabled: true, density: 2), 2, "enabled labels send their selected density")
        assertEqual(DeviceBLEProtocol.effectiveStreetLabelDensity(enabled: false, density: 2), 0, "disabled labels preserve density locally and send wire value zero")
        assertEqual(DeviceBLEProtocol.normalizedStreetLabelDensity(0), 2, "legacy Off density restores Balanced when labels are enabled")
        assertEqual(MapNavigationBirdsEyePerspective.normalized(rawValue: -1), .standard, "unknown bird's-eye perspectives use Standard")
        assertEqual(MapNavigationBirdsEyePerspective.normalized(rawValue: 0), .gentle, "perspective zero is Gentle")
        assertEqual(MapNavigationBirdsEyePerspective.normalized(rawValue: 2), .strong, "perspective two is Strong")
        assertEqual(MapNavigationBirdsEyePerspective.normalized(rawValue: 3), .veryStrong, "perspective three is Very Strong")
        assertEqual(MapNavigationBirdsEyePerspective.normalized(rawValue: 4), .maximum, "perspective four is Maximum")
        assertEqual(MapNavigationBirdsEyePerspective.maximum.supportedValue(supportsStrongerPerspectives: false), .strong, "older firmware receives Strong instead of Maximum")
        assertEqual(MapNavigationBirdsEyePerspective.maximum.supportedValue(supportsStrongerPerspectives: true), .maximum, "new firmware retains Maximum")
        assertEqual(DeviceBLEProtocol.currentScreenMaskMarker, 1 << 30, "current screen masks use bit 30 as a compatibility marker")
        assertEqual(DeviceBLEProtocol.phoneBatteryPercentage(from: -1), nil, "unavailable iPhone battery levels stay unknown")
        assertEqual(DeviceBLEProtocol.phoneBatteryPercentage(from: 0), 0, "empty iPhone battery maps to zero percent")
        assertEqual(DeviceBLEProtocol.phoneBatteryPercentage(from: 0.735), 74, "iPhone battery levels round to whole percentages")
        assertEqual(DeviceBLEProtocol.phoneBatteryPercentage(from: 1), 100, "full iPhone battery maps to 100 percent")
        assertEqual(DeviceBLEProtocol.phoneBatteryChargingValue(isCharging: false), 0, "unplugged iPhones send not charging")
        assertEqual(DeviceBLEProtocol.phoneBatteryChargingValue(isCharging: true), 1, "charging iPhones send charging")
        assertEqual(DeviceScreen.map.rawValue, 0, "Map screen protocol value stays stable")
        assertEqual(DeviceScreen.navigation.rawValue, 1, "Navigation screen protocol value stays stable")
        assertEqual(DeviceScreen.rideStats.rawValue, 2, "Ride Stats screen protocol value stays stable")
        assertEqual(DeviceScreen.mapPlusNavigation.rawValue, 3, "Map + Navigation screen protocol value stays stable")
        assertEqual(DeviceScreen.batteryStatus.rawValue, 4, "Battery Status screen uses protocol value 4")
        assertEqual(DeviceScreen.worldRadio.rawValue, 5, "World Radio screen uses protocol value 5")
        assertEqual(DeviceScreen.elevation.rawValue, 6, "Elevation screen uses protocol value 6")
        assertEqual(DeviceScreen.elevation.title, "Elevation", "Elevation has a user-facing label")
        assertEqual(DeviceScreen.mapPlusNavigation.title, "Map + Navigation", "combined map/navigation screen keeps user-facing label")
        assertEqual(DeviceScreen.batteryStatus.title, "Battery Status", "battery screen has a user-facing label")
        assertEqual(DeviceScreen.displayOrder,
                    [.mapPlusNavigation, .rideStats, .elevation, .map, .navigation, .batteryStatus],
                    "Elevation follows Ride Stats and the app no longer lists World Radio")
        assertEqual(DeviceScreen.allScreensMask, 0x7F, "all wire screen values use the low seven mask bits")
        assertEqual(DeviceScreen.appScreensMask, 0x5F, "the app offers every wire screen except World Radio")
        assertEqual(DeviceScreen.normalizedMask(0x7F), 0x5F, "a stored World Radio bit is dropped and other screens kept")
        assertEqual(DeviceScreen.normalizedMask(DeviceScreen.worldRadio.bit), 0x5F,
                    "a radio-only stored mask leaves every app screen enabled")
        assertEqual(DeviceScreen.fallbackDefault(for: DeviceScreen.worldRadio.rawValue, mask: 0x7F),
                    .mapPlusNavigation, "a stored World Radio default falls back to a remaining screen")
        assertEqual(DeviceScreen.defaultScreensMask, 0x1F, "World Radio and Elevation are off by default")
        assertEqual(DeviceScreen.legacyScreensMask, 0x0F, "legacy firmware receives only the original four screen bits")
        assertEqual(DisconnectedSleepTimeout.oneMinute.settingValue, 60, "one-minute sleep timeout sends seconds")
        assertEqual(DisconnectedSleepTimeout.twoMinutes.settingValue, 120, "two-minute sleep timeout sends seconds")
        assertEqual(DisconnectedSleepTimeout.fiveMinutes.settingValue, 300, "five-minute sleep timeout sends seconds")
        assertEqual(DisconnectedSleepTimeout.tenMinutes.settingValue, 600, "ten-minute sleep timeout sends seconds")
        assertEqual(DisconnectedSleepTimeout.never.settingValue, 0, "never sleep sends zero seconds")
        assertEqual(DisconnectedSleepTimeout.normalized(rawValue: 999), .twoMinutes, "unknown sleep timeout falls back to two minutes")
    }

    static func testDeviceScreenValidation() {
        assertEqual(DeviceScreen.normalizedMask(0), DeviceScreen.appScreensMask,
                    "zero screen mask falls back to all app screens")
        assertEqual(DeviceScreen.normalizedMask(0xFF), DeviceScreen.appScreensMask,
                    "unknown and retired screen mask bits are ignored")
        assertEqual(DeviceScreen.normalizedMask(DeviceScreen.batteryStatus.bit,
                                                supportedMask: DeviceScreen.legacyScreensMask),
                    DeviceScreen.legacyScreensMask,
                    "a Battery-only mask falls back to all screens supported by legacy firmware")

        let rideStatsOnly = DeviceScreen.rideStats.bit
        assertEqual(DeviceScreen.fallbackDefault(for: DeviceScreen.mapPlusNavigation.rawValue, mask: rideStatsOnly),
                    .rideStats,
                    "disabled default falls back to the first enabled non-map screen")

        let mapAndStats = DeviceScreen.map.bit | DeviceScreen.rideStats.bit
        assertEqual(DeviceScreen.fallbackDefault(for: DeviceScreen.navigation.rawValue, mask: mapAndStats),
                    .rideStats,
                    "disabled default follows the device screen display order")

        let batteryAndStats = DeviceScreen.batteryStatus.bit | DeviceScreen.rideStats.bit
        assertEqual(DeviceScreen.fallbackDefault(for: DeviceScreen.map.rawValue, mask: batteryAndStats),
                    .rideStats,
                    "Battery Status remains last in fallback order")
        assertEqual(DeviceScreen.fallbackDefault(
            for: DeviceScreen.batteryStatus.rawValue,
            mask: DeviceScreen.allScreensMask,
            supportedMask: DeviceScreen.legacyScreensMask
        ), .mapPlusNavigation,
        "legacy firmware never receives Battery Status as its default")
    }

    static func workoutDeviceSample(
        state: WorkoutDeviceSessionState = .running,
        sessionToken: UInt16 = 0x1234,
        hasLiveNumerics: Bool = true,
        isCurrentSnapshot: Bool? = nil,
        elapsedSeconds: Double? = 3_661,
        distanceMeters: Double? = 12_345,
        speedMetersPerSecond: Double? = 12.34,
        currentHeartRateBPM: Double? = 157,
        averageHeartRateBPM: Double? = 148,
        activeEnergyKilocalories: Double? = 456.7,
        cyclingPowerWatts: Double? = 321,
        cyclingCadenceRPM: Double? = 87.6,
        currentHeartRateZone: UInt8? = 4,
        altitudeMeters: Double? = -12,
        heartRateZoneCount: UInt8? = 5,
        sourceFlags: WorkoutDeviceSourceFlags = [
            .pairedSpeedSensor,
            .watchSpeed,
            .healthKitDistance,
            .watchAltitude,
            .liveHeartRateZone,
        ],
        pauseOrigin: WorkoutTransitionOrigin? = nil,
        wallElapsedSeconds: Double? = 4_000,
        sessionID: UUID? = UUID(
            uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"
        ),
        detectorProfileVersion: UInt16? = 1,
        lastTransitionOrigin: WorkoutTransitionOrigin? = .automatic
    ) -> WorkoutDeviceTelemetrySample {
        WorkoutDeviceTelemetrySample(
            state: state,
            sessionToken: sessionToken,
            hasLiveNumerics: hasLiveNumerics,
            isCurrentSnapshot: isCurrentSnapshot ?? hasLiveNumerics,
            elapsedSeconds: elapsedSeconds,
            distanceMeters: distanceMeters,
            speedMetersPerSecond: speedMetersPerSecond,
            currentHeartRateBPM: currentHeartRateBPM,
            averageHeartRateBPM: averageHeartRateBPM,
            activeEnergyKilocalories: activeEnergyKilocalories,
            cyclingPowerWatts: cyclingPowerWatts,
            cyclingCadenceRPM: cyclingCadenceRPM,
            currentHeartRateZone: currentHeartRateZone,
            altitudeMeters: altitudeMeters,
            heartRateZoneCount: heartRateZoneCount,
            sourceFlags: sourceFlags,
            pauseOrigin: pauseOrigin,
            wallElapsedSeconds: wallElapsedSeconds,
            sessionID: sessionID,
            detectorProfileVersion: detectorProfileVersion,
            lastTransitionOrigin: lastTransitionOrigin
        )
    }

    static func testWorkoutDeviceFrameVectors() {
        guard let frames = WorkoutDeviceFrameBuilder.frames(
            for: workoutDeviceSample()
        ) else {
            assert(false, "valid workout telemetry produces frames")
            return
        }
        assertEqual(frames.core, Data([
            0x01, 0x02, 0x34, 0x12,
            0x4D, 0x0E, 0x00, 0x00,
            0x39, 0x30, 0x00, 0x00,
            0xD2, 0x04, 0x9D, 0x00,
        ]), "core workout frame matches the protocol byte vector")
        assertEqual(frames.extended, Data([
            0x02, 0x3F, 0x34, 0x12,
            0x94, 0x00, 0xD7, 0x11,
            0x41, 0x01, 0x6C, 0x03,
            0x04, 0xF4, 0xFF, 0x05,
        ]), "extended workout frame matches the protocol byte vector")
        assertEqual(frames.origin, Data([
            0x03, 0x00, 0x34, 0x12,
            0xA0, 0x0F, 0x00, 0x00,
            0x00, 0x11, 0x22, 0x33,
            0x44, 0x55, 0x66, 0x77,
            0x88, 0x99, 0xAA, 0xBB,
            0xCC, 0xDD, 0xEE, 0xFF,
            0x01, 0x00, 0x02, 0x00,
        ]), "origin workout frame matches the protocol byte vector")
        assertEqual(frames.core.count, 16, "core workout frame is exactly 16 bytes")
        assertEqual(frames.extended.count, 16, "extended workout frame is exactly 16 bytes")
        assertEqual(frames.origin.count, 28, "origin workout frame carries the full Watch session UUID")

        let maskedFlags = WorkoutDeviceFrameBuilder.frames(for: workoutDeviceSample(
            sourceFlags: WorkoutDeviceSourceFlags(rawValue: 0xFF)
        ))
        assertEqual(maskedFlags?.extended[1], 0x3F,
                    "pair-generation bits are assigned only by the relay scheduler")

        assertEqual(WorkoutDeviceFrameBuilder.frames(for: workoutDeviceSample(
            state: .running,
            sessionToken: 0
        )), nil, "active workout frames reject token zero")
        assertEqual(WorkoutDeviceFrameBuilder.frames(for: workoutDeviceSample(
            state: .idle,
            sessionToken: 1
        )), nil, "idle workout frames require token zero")
        let idle = WorkoutDeviceFrameBuilder.frames(for: workoutDeviceSample(
            state: .idle,
            sessionToken: 0,
            hasLiveNumerics: false
        ))
        assertEqual(idle?.core[1], WorkoutDeviceSessionState.idle.rawValue,
                    "idle frame explicitly clears device workout state")
        assertEqual(readUInt16LE(idle?.core ?? Data(repeating: 0, count: 16), offset: 2), 0,
                    "idle clear frame carries token zero")
        assert(idle?.originAvailable == false,
               "idle clear frames never publish a synthetic provenance identity")
    }

    static func testWorkoutDeviceFrameSentinelsAndSaturation() {
        let unavailable = WorkoutDeviceFrameBuilder.frames(for: workoutDeviceSample(
            elapsedSeconds: -.infinity,
            distanceMeters: -1,
            speedMetersPerSecond: .nan,
            currentHeartRateBPM: 0,
            averageHeartRateBPM: -.infinity,
            activeEnergyKilocalories: -0.1,
            cyclingPowerWatts: .nan,
            cyclingCadenceRPM: -1,
            currentHeartRateZone: 6,
            altitudeMeters: .infinity,
            heartRateZoneCount: 5
        ))!
        assertEqual(readUInt32LE(unavailable.core, offset: 4), UInt32.max,
                    "non-finite elapsed time is unavailable")
        assertEqual(readUInt32LE(unavailable.core, offset: 8), UInt32.max,
                    "negative distance is unavailable")
        assertEqual(readUInt16LE(unavailable.core, offset: 12), UInt16.max,
                    "non-finite speed is unavailable")
        assertEqual(readUInt16LE(unavailable.core, offset: 14), UInt16.max,
                    "zero heart rate is unavailable")
        for offset in [4, 6, 8, 10] {
            assertEqual(readUInt16LE(unavailable.extended, offset: offset), UInt16.max,
                        "invalid extended UInt16 metric uses the sentinel")
        }
        assertEqual(unavailable.extended[12], 0,
                    "invalid current zone stays unavailable")
        assertEqual(readUInt16LE(unavailable.extended, offset: 13), 0x8000,
                    "invalid altitude uses Int16.min sentinel")
        assertEqual(unavailable.extended[15], 0,
                    "invalid zone count stays unavailable")
        assertEqual(unavailable.extended[1], 0x20,
                    "a current snapshot remains distinguishable when every metric is unavailable")

        let saturated = WorkoutDeviceFrameBuilder.frames(for: workoutDeviceSample(
            elapsedSeconds: Double(UInt32.max) * 2,
            distanceMeters: Double(UInt32.max) * 2,
            speedMetersPerSecond: Double(UInt16.max),
            currentHeartRateBPM: Double(UInt16.max) * 2,
            averageHeartRateBPM: Double(UInt16.max) * 2,
            activeEnergyKilocalories: 6_553.5,
            cyclingPowerWatts: Double(UInt16.max) * 2,
            cyclingCadenceRPM: Double(UInt16.max),
            altitudeMeters: Double(Int16.min)
        ))!
        assertEqual(readUInt32LE(saturated.core, offset: 4), UInt32.max - 1,
                    "elapsed time saturates below its sentinel")
        assertEqual(readUInt32LE(saturated.core, offset: 8), UInt32.max - 1,
                    "distance saturates below its sentinel")
        assertEqual(readUInt16LE(saturated.core, offset: 12), UInt16.max - 1,
                    "speed saturates below its sentinel")
        assertEqual(readUInt16LE(saturated.core, offset: 14), UInt16.max - 1,
                    "current heart rate saturates below its sentinel")
        for offset in [4, 6, 8, 10] {
            assertEqual(readUInt16LE(saturated.extended, offset: offset), UInt16.max - 1,
                        "extended values saturate below their sentinel")
        }
        assertEqual(readUInt16LE(saturated.extended, offset: 13), 0x8001,
                    "valid low altitude saturates above Int16.min")

        let stale = WorkoutDeviceFrameBuilder.frames(for: workoutDeviceSample(
            hasLiveNumerics: false
        ))!
        assertEqual(stale.core[1], WorkoutDeviceSessionState.running.rawValue,
                    "stale frame preserves session state")
        assertEqual(readUInt16LE(stale.core, offset: 2), 0x1234,
                    "stale frame preserves session token")
        assertEqual(readUInt32LE(stale.core, offset: 4), UInt32.max,
                    "stale frame strips core numerics")
        assertEqual(stale.extended[1], 0,
                    "stale frame strips source flags and current-snapshot freshness")
        assertEqual(readUInt16LE(stale.extended, offset: 4), UInt16.max,
                    "stale frame strips extended numerics")
    }

    static func testWorkoutDeviceTelemetryMapping() {
        let date = Date(timeIntervalSince1970: 1_000)
        let sessionID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        func metric(
            _ value: Double,
            _ unit: WorkoutMetricUnitV1,
            source: WorkoutMetricSourceV1? = nil
        ) -> WorkoutMetricV1 {
            WorkoutMetricV1(
                value: value,
                unit: unit,
                capturedAt: date,
                source: source
            )
        }
        let watchLocation = WorkoutLocationV1(
            latitude: 1,
            longitude: 2,
            capturedAt: date,
            horizontalAccuracy: 3,
            altitude: 42,
            verticalAccuracy: 4,
            course: nil,
            speed: 8
        )
        let snapshot = WorkoutSnapshotV1(
            state: .running,
            startDate: date,
            elapsedTime: metric(10, .seconds),
            currentHeartRate: metric(150, .beatsPerMinute, source: .healthKit),
            averageHeartRate: metric(140, .beatsPerMinute, source: .healthKit),
            activeEnergy: metric(20, .kilocalories, source: .healthKit),
            cyclingDistance: metric(100, .meters, source: .healthKit),
            currentSpeed: metric(8, .metersPerSecond, source: .pairedCyclingSensor),
            cyclingPower: metric(250, .watts, source: .pairedCyclingSensor),
            cyclingCadence: metric(90, .revolutionsPerMinute, source: .pairedCyclingSensor),
            currentHeartRateZone: 3,
            heartRateZoneCount: 5,
            location: watchLocation,
            availability: [
                .elapsedTime, .currentHeartRate, .averageHeartRate,
                .activeEnergy, .cyclingDistance, .currentSpeed,
                .cyclingPower, .cyclingCadence, .heartRateZone,
                .location, .altitude,
            ]
        )
        let envelope = WorkoutEnvelopeV1(
            kind: .snapshot,
            sessionID: sessionID,
            sessionToken: 77,
            sequence: 1,
            capturedAt: date,
            snapshot: snapshot
        )
        func presentation(
            connectionState: WorkoutMirrorConnectionStateV1,
            snapshot presentedSnapshot: WorkoutSnapshotV1 = snapshot,
            confirmedState: WorkoutSessionStateV1? = nil,
            finalSnapshot: WorkoutSnapshotV1? = nil
        ) -> WorkoutMirrorPresentationV1 {
            WorkoutMirrorPresentationV1(
                connectionState: connectionState,
                snapshot: presentedSnapshot,
                sessionID: sessionID,
                capturedAt: date,
                receivedAt: date,
                confirmedSessionState: confirmedState,
                errorCode: nil,
                pendingControl: nil,
                finalSnapshot: finalSnapshot,
                navigation: .empty
            )
        }

        let live = WorkoutDeviceTelemetryMapper.sample(
            presentation: presentation(connectionState: .connected),
            envelope: envelope
        )
        assertEqual(live?.state, .running,
                    "mapper preserves authoritative running state")
        assertEqual(live?.sessionToken, 77,
                    "mapper preserves the Watch session token")
        assert(live?.hasLiveNumerics == true,
               "connected coherent snapshots retain live numerics")
        assert(live?.sourceFlags.contains(.pairedSpeedSensor) == true,
               "mapper reports paired speed source")
        assert(live?.sourceFlags.contains(.healthKitDistance) == true,
               "mapper reports HealthKit distance source")
        assert(live?.sourceFlags.contains(.watchAltitude) == true,
               "mapper reports authoritative Watch altitude")
        assert(live?.sourceFlags.contains(.liveHeartRateZone) == true,
               "mapper reports live heart-rate zone availability")

        let stale = WorkoutDeviceTelemetryMapper.sample(
            presentation: presentation(connectionState: .stale),
            envelope: envelope
        )
        assertEqual(stale?.state, .running,
                    "stale mapping preserves active session state")
        assert(stale?.hasLiveNumerics == false,
               "stale mapping strips live numerics")
        assert(stale?.sessionID == nil,
               "stale mapping strips origin identity with its Watch snapshot")
        assert(stale.flatMap { WorkoutDeviceFrameBuilder.frames(for: $0) }?
            .originAvailable == false,
               "stale relay frames cannot publish zero-identity provenance")

        let stoppedAwaitingFinal = WorkoutDeviceTelemetryMapper.sample(
            presentation: presentation(
                connectionState: .connected,
                confirmedState: .ending
            ),
            envelope: envelope
        )
        assertEqual(stoppedAwaitingFinal?.state, .ending,
                    "a connected stopped callback remains ending")
        assert(stoppedAwaitingFinal?.hasLiveNumerics == false,
               "connected ending cannot replay frozen running metrics")
        assert(stoppedAwaitingFinal?.isCurrentSnapshot == true,
               "connected ending remains a current awaiting-final update")

        let awaitingFinal = WorkoutDeviceTelemetryMapper.sample(
            presentation: presentation(
                connectionState: .ended,
                confirmedState: .ended
            ),
            envelope: envelope
        )
        assertEqual(awaitingFinal?.state, .ending,
                    "native end without a final Watch snapshot stays ending")
        assert(awaitingFinal?.hasLiveNumerics == false,
               "awaiting-final state cannot heartbeat frozen health metrics")
        assert(awaitingFinal?.isCurrentSnapshot == true,
               "awaiting-final state remains a current mirrored snapshot")
        let awaitingFinalFrames = awaitingFinal.flatMap {
            WorkoutDeviceFrameBuilder.frames(for: $0)
        }
        assertEqual(
            awaitingFinalFrames?.extended[1],
            WorkoutDeviceSourceFlags.currentSnapshot.rawValue,
            "awaiting-final pair distinguishes current unavailable metrics"
        )

        let disconnectedEnding = WorkoutDeviceTelemetryMapper.sample(
            presentation: presentation(
                connectionState: .disconnected,
                confirmedState: .ended
            ),
            envelope: envelope
        )
        assertEqual(disconnectedEnding?.state, .ending,
                    "disconnected finalization stays in ending state")
        assert(disconnectedEnding?.isCurrentSnapshot == false,
               "disconnected finalization is not marked current")
        let disconnectedEndingFrames = disconnectedEnding.flatMap {
            WorkoutDeviceFrameBuilder.frames(for: $0)
        }
        assertEqual(disconnectedEndingFrames?.extended[1], 0,
                    "disconnected ending pair carries no freshness bit")

        let endedSnapshot = WorkoutSnapshotV1(
            state: .ended,
            startDate: date,
            elapsedTime: metric(10, .seconds),
            currentHeartRate: metric(150, .beatsPerMinute, source: .healthKit),
            availability: [.elapsedTime, .currentHeartRate],
            terminalOutcome: .saved
        )
        let endedEnvelope = WorkoutEnvelopeV1(
            kind: .snapshot,
            sessionID: sessionID,
            sessionToken: 77,
            sequence: 2,
            capturedAt: date,
            snapshot: endedSnapshot
        )
        let ended = WorkoutDeviceTelemetryMapper.sample(
            presentation: presentation(
                connectionState: .ended,
                snapshot: endedSnapshot,
                finalSnapshot: endedSnapshot
            ),
            envelope: endedEnvelope
        )
        assertEqual(ended?.state, .ended,
                    "authoritative final Watch snapshot maps to ended")
        assert(ended?.hasLiveNumerics == true,
               "authoritative ended summary retains final numerics")

        let failedSnapshot = WorkoutSnapshotV1(
            state: .failed,
            errorCode: .sessionFailed
        )
        let failedEnvelope = WorkoutEnvelopeV1(
            kind: .snapshot,
            sessionID: sessionID,
            sessionToken: 77,
            sequence: 3,
            capturedAt: date,
            snapshot: failedSnapshot
        )
        let failed = WorkoutDeviceTelemetryMapper.sample(
            presentation: presentation(
                connectionState: .failed,
                snapshot: failedSnapshot,
                confirmedState: .failed
            ),
            envelope: failedEnvelope
        )
        assertEqual(failed?.state, .failed,
                    "authoritative Watch failure maps to failed")
        assert(failed?.hasLiveNumerics == false,
               "failed sessions do not relay frozen live metrics")
        assert(failed?.isCurrentSnapshot == true,
               "an authoritative failed envelope remains current")
        assertEqual(
            failed.flatMap {
                WorkoutDeviceFrameBuilder.frames(for: $0)
            }?.extended[1],
            WorkoutDeviceSourceFlags.currentSnapshot.rawValue,
            "authoritative failure can cross a same-token collision boundary"
        )

        let phoneLocation = WorkoutLocationV1(
            latitude: 1,
            longitude: 2,
            capturedAt: date,
            horizontalAccuracy: 3,
            altitude: 99,
            verticalAccuracy: 4,
            course: nil,
            speed: 8
        )
        let rawWithoutLocation = WorkoutSnapshotV1(
            state: .running,
            startDate: date,
            elapsedTime: metric(10, .seconds),
            availability: [.elapsedTime]
        )
        let mergedWithPhoneAltitude = WorkoutSnapshotV1(
            state: .running,
            startDate: date,
            elapsedTime: metric(10, .seconds),
            location: phoneLocation,
            availability: [.elapsedTime, .location, .altitude]
        )
        let rawEnvelope = WorkoutEnvelopeV1(
            kind: .snapshot,
            sessionID: sessionID,
            sessionToken: 77,
            sequence: 4,
            capturedAt: date,
            snapshot: rawWithoutLocation
        )
        let phoneAltitude = WorkoutDeviceTelemetryMapper.sample(
            presentation: presentation(
                connectionState: .connected,
                snapshot: mergedWithPhoneAltitude
            ),
            envelope: rawEnvelope
        )
        assertEqual(phoneAltitude?.altitudeMeters, 99,
                    "valid iPhone altitude remains a relay fallback")
        assert(phoneAltitude?.sourceFlags.contains(.watchAltitude) == false,
               "iPhone altitude is not mislabeled as Watch altitude")

        assertEqual(WorkoutDeviceTelemetryMapper.sample(
            presentation: presentation(connectionState: .connected),
            envelope: WorkoutEnvelopeV1(
                kind: .snapshot,
                sessionID: UUID(),
                sessionToken: 77,
                sequence: 1,
                capturedAt: date,
                snapshot: snapshot
            )
        ), nil, "mapper rejects a mismatched session envelope")
    }

    static func testWorkoutDeviceRelayScheduling() {
        let start = Date(timeIntervalSince1970: 10_000)
        let initial = WorkoutDeviceFrameBuilder.frames(
            for: workoutDeviceSample()
        )!
        let changed = WorkoutDeviceFrameBuilder.frames(for: workoutDeviceSample(
            speedMetersPerSecond: 13,
            activeEnergyKilocalories: 457
        ))!
        let paused = WorkoutDeviceFrameBuilder.frames(for: workoutDeviceSample(
            state: .paused,
            speedMetersPerSecond: 0
        ))!
        let stale = WorkoutDeviceFrameBuilder.frames(for: workoutDeviceSample(
            state: .paused,
            hasLiveNumerics: false
        ))!
        let currentEnding = WorkoutDeviceFrameBuilder.frames(
            for: workoutDeviceSample(
                state: .ending,
                hasLiveNumerics: false,
                isCurrentSnapshot: true
            )
        )!
        let disconnectedEnding = WorkoutDeviceFrameBuilder.frames(
            for: workoutDeviceSample(
                state: .ending,
                hasLiveNumerics: false,
                isCurrentSnapshot: false
            )
        )!

        var scheduler = WorkoutDeviceRelayScheduler()
        var schedule = scheduler.update(
            frames: initial,
            transportReady: true,
            at: start
        )
        assertEqual(schedule.transmissions.map(\.kind), [.core, .extended, .origin],
                    "authentication sends workout metrics and provenance")
        assert(schedule.transmissions.first?.prioritized == true,
               "initial core synchronization uses the priority lane")
        assert(schedule.transmissions.count == 3,
               "initial synchronization includes the complete metric pair and provenance")
        let initialPairGeneration = schedule.transmissions[0].data[1] >> 6
        assert(initialPairGeneration > 0,
               "new relay frames carry a non-zero pair generation")
        assertEqual(schedule.transmissions[1].data[1] >> 6,
                    initialPairGeneration,
                    "core and extended frames share one pair generation")
        assertEqual(schedule.transmissions[0].data[1] & 0x3F,
                    WorkoutDeviceSessionState.running.rawValue,
                    "pair generation leaves the core session state intact")
        for transmission in schedule.transmissions {
            scheduler.didWrite(
                kind: transmission.kind,
                data: transmission.data,
                at: start
            )
        }

        var legacyScheduler = WorkoutDeviceRelayScheduler()
        let legacyInitial = legacyScheduler.update(
            frames: initial,
            transportReady: true,
            originTransportReady: false,
            at: start
        )
        assertEqual(legacyInitial.transmissions.map(\.kind), [.core, .extended],
                    "legacy peers receive only the original frame pair")
        for transmission in legacyInitial.transmissions {
            legacyScheduler.didWrite(
                kind: transmission.kind,
                data: transmission.data,
                at: start
            )
        }
        let legacyIdle = legacyScheduler.update(
            frames: initial,
            transportReady: true,
            originTransportReady: false,
            at: start.addingTimeInterval(0.1)
        )
        assert(legacyIdle.transmissions.isEmpty,
               "unsupported provenance does not create phantom work")
        assertEqual(
            legacyIdle.nextEvaluationAt,
            start.addingTimeInterval(5),
            "legacy scheduling waits for the metric heartbeat"
        )

        schedule = scheduler.update(
            frames: changed,
            transportReady: true,
            at: start.addingTimeInterval(0.2)
        )
        assert(schedule.transmissions.isEmpty,
               "high-rate numeric changes coalesce for one second")
        assertEqual(schedule.nextEvaluationAt, start.addingTimeInterval(1),
                    "coalesced change schedules the next exact deadline")

        schedule = scheduler.update(
            frames: changed,
            transportReady: true,
            at: start.addingTimeInterval(1)
        )
        assertEqual(schedule.transmissions.map(\.kind), [.core, .extended],
                    "coalesced changed frames send when due")
        for transmission in schedule.transmissions {
            scheduler.didWrite(
                kind: transmission.kind,
                data: transmission.data,
                at: start.addingTimeInterval(1)
            )
        }

        schedule = scheduler.update(
            frames: paused,
            transportReady: true,
            at: start.addingTimeInterval(1.1)
        )
        assertEqual(schedule.transmissions.map(\.kind), [.core, .extended],
                    "session-state transitions bypass metric coalescing")
        assert(schedule.transmissions[0].prioritized,
               "session-state core transition is prioritized")
        for transmission in schedule.transmissions {
            scheduler.didWrite(
                kind: transmission.kind,
                data: transmission.data,
                at: start.addingTimeInterval(1.1)
            )
        }

        schedule = scheduler.update(
            frames: stale,
            transportReady: true,
            at: start.addingTimeInterval(1.2)
        )
        assertEqual(schedule.transmissions.map(\.kind), [.core, .extended, .origin],
                    "fresh-to-stale transition sends sentinels immediately")
        for transmission in schedule.transmissions {
            scheduler.didWrite(
                kind: transmission.kind,
                data: transmission.data,
                at: start.addingTimeInterval(1.2)
            )
        }

        _ = scheduler.update(
            frames: stale,
            transportReady: false,
            at: start.addingTimeInterval(2)
        )
        schedule = scheduler.update(
            frames: stale,
            transportReady: true,
            at: start.addingTimeInterval(2.1)
        )
        assertEqual(schedule.transmissions.map(\.kind), [.core, .extended, .origin],
                    "reconnect resynchronizes metrics and provenance once")

        var heartbeatScheduler = WorkoutDeviceRelayScheduler()
        let heartbeatStart = heartbeatScheduler.update(
            frames: initial,
            transportReady: true,
            at: start
        )
        for transmission in heartbeatStart.transmissions {
            heartbeatScheduler.didWrite(
                kind: transmission.kind,
                data: transmission.data,
                at: start
            )
        }
        assert(heartbeatScheduler.update(
            frames: initial,
            transportReady: true,
            at: start.addingTimeInterval(4.9)
        ).transmissions.isEmpty, "extended heartbeat waits five seconds")
        let firstLiveHeartbeat = heartbeatScheduler.update(
            frames: initial,
            transportReady: true,
            at: start.addingTimeInterval(5)
        )
        assertEqual(firstLiveHeartbeat.transmissions.map(\.kind), [.core, .extended],
                    "unchanged live frames heartbeat every five seconds")
        for transmission in firstLiveHeartbeat.transmissions {
            heartbeatScheduler.didWrite(
                kind: transmission.kind,
                data: transmission.data,
                at: start.addingTimeInterval(5)
            )
        }
        assert(heartbeatScheduler.update(
            frames: initial,
            transportReady: true,
            at: start.addingTimeInterval(9.9)
        ).transmissions.isEmpty, "the recurring heartbeat waits for its next interval")
        assertEqual(heartbeatScheduler.update(
            frames: initial,
            transportReady: true,
            at: start.addingTimeInterval(10)
        ).transmissions.map(\.kind), [.core, .extended],
        "live core and extended heartbeats recur beyond the first interval")

        var pausedHeartbeatScheduler = WorkoutDeviceRelayScheduler()
        let pausedHeartbeatStart = pausedHeartbeatScheduler.update(
            frames: paused,
            transportReady: true,
            at: start
        )
        for transmission in pausedHeartbeatStart.transmissions {
            pausedHeartbeatScheduler.didWrite(
                kind: transmission.kind,
                data: transmission.data,
                at: start
            )
        }
        let firstPausedHeartbeat = pausedHeartbeatScheduler.update(
            frames: paused,
            transportReady: true,
            at: start.addingTimeInterval(5)
        )
        assertEqual(firstPausedHeartbeat.transmissions.map(\.kind), [.core, .extended],
                    "a healthy paused workout keeps core freshness alive")
        for transmission in firstPausedHeartbeat.transmissions {
            pausedHeartbeatScheduler.didWrite(
                kind: transmission.kind,
                data: transmission.data,
                at: start.addingTimeInterval(5)
            )
        }
        assertEqual(pausedHeartbeatScheduler.update(
            frames: paused,
            transportReady: true,
            at: start.addingTimeInterval(10)
        ).transmissions.map(\.kind), [.core, .extended],
        "paused core freshness continues across recurring heartbeat intervals")

        var staleHeartbeatScheduler = WorkoutDeviceRelayScheduler()
        let staleHeartbeatStart = staleHeartbeatScheduler.update(
            frames: stale,
            transportReady: true,
            at: start
        )
        for transmission in staleHeartbeatStart.transmissions {
            staleHeartbeatScheduler.didWrite(
                kind: transmission.kind,
                data: transmission.data,
                at: start
            )
        }
        assertEqual(staleHeartbeatScheduler.update(
            frames: stale,
            transportReady: true,
            at: start.addingTimeInterval(5)
        ).transmissions.map(\.kind), [.core, .extended],
        "stale heartbeats remain a complete transactional pair")

        var partialPairScheduler = WorkoutDeviceRelayScheduler()
        let partialPair = partialPairScheduler.update(
            frames: initial,
            transportReady: true,
            at: start
        )
        partialPairScheduler.didWrite(
            kind: .core,
            data: partialPair.transmissions[0].data,
            at: start
        )
        partialPairScheduler.didNotWrite(
            kind: .extended,
            data: partialPair.transmissions[1].data
        )
        partialPairScheduler.didNotWrite(
            kind: .origin,
            data: partialPair.transmissions[2].data
        )
        let retriedPair = partialPairScheduler.update(
            frames: initial,
            transportReady: true,
            at: start.addingTimeInterval(0.1)
        )
        assertEqual(retriedPair.transmissions.map(\.kind), [.core, .extended, .origin],
                    "a partial publication retries metrics and provenance")
        assert(retriedPair.transmissions[0].data[1] >> 6 != initialPairGeneration,
               "a retried pair advances its correlation generation")

        var endingFreshnessScheduler = WorkoutDeviceRelayScheduler()
        let currentEndingPair = endingFreshnessScheduler.update(
            frames: currentEnding,
            transportReady: true,
            at: start
        )
        for transmission in currentEndingPair.transmissions {
            endingFreshnessScheduler.didWrite(
                kind: transmission.kind,
                data: transmission.data,
                at: start
            )
        }
        let disconnectedEndingPair = endingFreshnessScheduler.update(
            frames: disconnectedEnding,
            transportReady: true,
            at: start.addingTimeInterval(0.1)
        )
        assertEqual(
            disconnectedEndingPair.transmissions.map(\.kind),
            [.core, .extended],
            "current-ending to disconnected-ending bypasses coalescing"
        )
        assert(disconnectedEndingPair.transmissions.first?.prioritized == true,
               "ending freshness loss uses the priority lane")
    }

    static func testDeviceMapRowActivityBelongsToOneRow() {
        let pack = DeviceMapRowActivity(kind: .uploading, artifactFilename: "a.bmap")
        assert(pack.concerns(artifactFilename: "a.bmap", sessionID: nil), "wrong row for \(#line)")
        assert(pack.concerns(artifactFilename: "a.bmap", sessionID: "s1"), "wrong row for \(#line)")
        assert(!pack.concerns(artifactFilename: "b.bmap", sessionID: nil), "wrong row for \(#line)")
        assert(!pack.concerns(artifactFilename: nil, sessionID: "s1"),
               "a map only on the Bicino has no file to match")
        let installed = DeviceMapRowActivity(kind: .switching, sessionID: "s1")
        assert(installed.concerns(artifactFilename: nil, sessionID: "s1"), "wrong row for \(#line)")
        assert(installed.concerns(artifactFilename: "a.bmap", sessionID: "s1"), "wrong row for \(#line)")
        assert(!installed.concerns(artifactFilename: "a.bmap", sessionID: "s2"), "wrong row for \(#line)")
        assert(!installed.concerns(artifactFilename: "a.bmap", sessionID: nil))
    }

    static func testDeviceMapLibraryCommandDelivery() async {
        let map = DeviceInstalledMap(sessionID: "saved-map", mapID: "shanghai",
            manifestReceipt: String(repeating: "a", count: 64),
            signedManifestReceipt: String(repeating: "b", count: 64),
            displayName: "Shanghai", payloadBytes: 100, boundsE7: nil)
        let ble = MapLibraryCommandTestBLEManager()
        ble.onQueue = { [weak ble] in ble?.failWrite?() }
        let started = ProcessInfo.processInfo.systemUptime
        do {
            try await ble.performDeviceMapLibraryCommand("select", map: map)
            assert(false, "an ATT rejection must fail selection")
        } catch {
            assert(error.localizedDescription.contains("Bluetooth map command failed"),
                   "transport rejection has an actionable error")
        }
        assert(ProcessInfo.processInfo.systemUptime - started < 1,
               "a rejected write does not wait for the ten-minute activation timeout")
        assert(ble.statusRequests == 0 && ble.commandIsValid?() == false,
               "failed/finished commands cannot poll or dispatch later")

        // Retry is an explicit new operation. ATT success and a stale selected
        // map do not settle it; only its renderer-confirmed inventory does.
        ble.onQueue = { [weak ble] in
            ble?.finishWrite?()
            ble?.publish(maps: [map], selected: map.sessionID, command: "old-command")
        }
        ble.onStatus = { [weak ble] in
            guard let ble else { return }
            ble.publish(maps: [map], selected: map.sessionID, command: ble.commandID)
        }
        do { try await ble.performDeviceMapLibraryCommand("select", map: map) }
        catch { assert(false, "fresh matching inventory must confirm selection: \(error)") }
        assert(ble.statusRequests == 1 && ble.commandIsValid?() == false,
               "stale status was ignored and the confirmed operation is no longer dispatchable")

        ble.onStatus = { [weak ble] in ble?.epoch += 1 }
        do {
            try await ble.performDeviceMapLibraryCommand("select", map: map)
            assert(false, "another connection cannot confirm this command")
        } catch {
            assert(error.localizedDescription.contains("connection changed"), "connection loss is explicit")
        }

        ble.onQueue = nil
        ble.onStatus = nil
        let cancelled = Task { try await ble.performDeviceMapLibraryCommand("select", map: map) }
        await Task.yield()
        try? await Task.sleep(nanoseconds: 100_000_000)
        assert(ble.commandIsValid?() == true, "queued command remains scoped to this operation")
        cancelled.cancel()
        do { try await cancelled.value; assert(false, "cancelled selection must stop") }
        catch { assert(error is CancellationError, "task cancellation remains cancellation") }
        assert(ble.commandIsValid?() == false, "cancellation invalidates the unsent command")

        ble.onQueue = { [weak ble] in ble?.finishWrite?() }
        ble.onStatus = { [weak ble] in
            guard let ble else { return }
            ble.publish(maps: [map], selected: map.sessionID, command: ble.commandID, busy: true)
        }
        do {
            try await ble.performDeviceMapLibraryCommand("select", map: map, timeoutSeconds: 0.15)
            assert(false, "busy inventory is not renderer confirmation")
        } catch { assert(error.localizedDescription.contains("not confirmed"), "unconfirmed stays unconfirmed") }

        // The Bicino can find damage right after the switch and be back on the
        // map before by the time its list arrives. That ends the wait.
        var damaged = map
        damaged.available = false
        let earlier = DeviceInstalledMap(sessionID: "earlier-map", mapID: "singapore",
            manifestReceipt: String(repeating: "c", count: 64),
            signedManifestReceipt: String(repeating: "d", count: 64),
            displayName: "Singapore", payloadBytes: 100, boundsE7: nil)
        ble.onStatus = { [weak ble] in
            guard let ble else { return }
            ble.publish(maps: [earlier, damaged], selected: earlier.sessionID, command: ble.commandID)
        }
        do {
            try await ble.performDeviceMapLibraryCommand("select", map: map, timeoutSeconds: 5)
            assert(false, "a map that was left again is not selected")
        } catch { assert(error.localizedDescription.contains("needs repair"), "damage is named: \(error)") }
        // Without a map to go back to it stays in use, and its row says so.
        ble.onStatus = { [weak ble] in
            guard let ble else { return }
            ble.publish(maps: [damaged], selected: damaged.sessionID, command: ble.commandID)
        }
        do { try await ble.performDeviceMapLibraryCommand("select", map: map, timeoutSeconds: 5) }
        catch { assert(false, "the switch itself succeeded: \(error)") }

        ble.onStatus = { [weak ble] in
            guard let ble else { return }
            ble.publish(maps: [], selected: "", command: ble.commandID)
        }
        do { try await ble.performDeviceMapLibraryCommand("remove", map: map) }
        catch { assert(false, "removal uses the same confirmation contract: \(error)") }

        let suite = "map-selection-failure-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = OfflineMapManager(defaults: defaults)
        ble.onQueue = { [weak ble] in ble?.failWrite?() }
        manager.selectInstalledMap(map, bleManager: ble)
        while manager.isDeviceTransferBusy { await Task.yield() }
        assert(manager.errorMessage?.contains("Bluetooth map command failed") == true,
               "the device-only map row surfaces the failed command")
        assert(manager.statusMessage.isEmpty, "failed selection clears its pending status")

        let previousCommand = ble.commandID
        manager.removeInstalledMap(map, bleManager: ble)
        ble.epoch += 1 // reconnect before the manager's task gets to run
        while manager.isDeviceTransferBusy { await Task.yield() }
        assertEqual(ble.commandID, previousCommand, "a queued UI action cannot retarget another connection")
        assert(manager.errorMessage?.contains("connection changed") == true,
               "a pre-dispatch connection change is visible")
    }

    static func testDeviceMapLibrary() {
        let receipt = String(repeating: "a", count: 64)
        let signed = String(repeating: "b", count: 64)
        let map = DeviceInstalledMap(sessionID: "shanghai-1", mapID: "shanghai",
            manifestReceipt: receipt, signedManifestReceipt: signed, displayName: "Shanghai",
            payloadBytes: 1_354_311, boundsE7: [1_210_000_000, 310_000_000, 1_220_000_000, 320_000_000])
        let library = DeviceMapLibrary(schemaVersion: 1, known: true, automatic: true, busy: false,
            revision: 7, error: "", selectedSessionID: "", maps: [map])
        assert(library.isValid, "valid installed map inventory")
        assertEqual(library.installed(mapID: "shanghai", manifestReceipt: receipt, signedManifestReceipt: signed), map,
                    "exact verified version can be reused")
        assert(library.installed(mapID: "shanghai", manifestReceipt: String(repeating: "c", count: 64),
            signedManifestReceipt: signed) == nil, "same name with different content must upload")
        assert(library.installed(mapID: "shanghai", manifestReceipt: receipt,
            signedManifestReceipt: String(repeating: "c", count: 64)) == nil, "different signed version must upload")
        let packet = DeviceMapLibrary.command("select", map: map)!
        assertEqual(String(data: packet, encoding: .utf8), "MTRNlibrary-select|shanghai-1|" + receipt,
                    "library selection binds the installed session and receipt")
        assert(MapLibraryControlPacket.make(action: "select", sessionID: "../map", manifestReceipt: receipt) == nil,
               "reject unsafe session")
        assert(MapLibraryControlPacket.make(action: "remove", sessionID: "map|injected", manifestReceipt: receipt) == nil,
               "reject command delimiter injection")
        assert(MapLibraryControlPacket.make(action: "remove", sessionID: "map", manifestReceipt: "short") == nil,
               "reject truncated identity")
        assert(DeviceMapLibrary.command("unknown") == nil, "reject unknown library actions")
        assertEqual(String(data: MapLibraryControlPacket.page(offset: 4)!, encoding: .utf8), "MTRNlibrary-page|4",
                    "small BLE pages use a bounded read-only command")
        assert(MapLibraryControlPacket.page(offset: 3) == nil && MapLibraryControlPacket.page(offset: 32) == nil,
               "reject invalid page offsets")
        let pagedMaps = (0..<6).map { index in
            DeviceInstalledMap(sessionID: "page-\(index)", mapID: "map-\(index)",
                manifestReceipt: receipt, signedManifestReceipt: signed, displayName: "Map \(index)",
                payloadBytes: 100, boundsE7: nil)
        }
        var firstPage = DeviceMapLibrary(schemaVersion: 1, known: true, automatic: true, busy: false,
            revision: 9, error: "", selectedSessionID: "", maps: Array(pagedMaps.prefix(4)))
        firstPage.offset = 0; firstPage.total = 6
        var lastPage = DeviceMapLibrary(schemaVersion: 1, known: true, automatic: true, busy: false,
            revision: 9, error: "", selectedSessionID: "", maps: Array(pagedMaps.suffix(2)))
        lastPage.offset = 4; lastPage.total = 6
        var malformed = firstPage; malformed.offset = Int.min; malformed.total = Int.max
        assert(!malformed.isValid, "untrusted pagination integers cannot overflow validation")
        var pages = DeviceMapLibraryPages()
        let partial = pages.ingest(firstPage)
        assert(partial.library?.isComplete == false && partial.nextOffset == 4,
               "partial inventories never authorize reuse")
        var stale = lastPage; stale = DeviceMapLibrary(schemaVersion: 1, known: true, automatic: true, busy: false,
            revision: 8, error: "", selectedSessionID: "", maps: stale.maps, offset: 4, total: 6)
        assertEqual(pages.ingest(stale).nextOffset, 0, "mixed revisions restart from page zero")
        _ = pages.ingest(firstPage)
        let assembled = pages.ingest(lastPage)
        assertEqual(assembled.library?.maps.count, 6, "all maps assemble from one snapshot")
        assert(assembled.library?.isComplete == true && assembled.nextOffset == nil,
               "only a complete snapshot enables commands")
        assertEqual(pages.ingest(firstPage).library?.maps.count, 6, "late duplicate pages cannot replace a complete snapshot")
        // A busy device serves one four-map BLE page from whatever offset it
        // last served; the HTTPS status lists every map. Neither may reshape
        // Saved Maps while the device stays busy.
        func busyPage(_ page: DeviceMapLibrary, revision: UInt32 = 9, error: String = "library_owner") -> DeviceMapLibrary {
            DeviceMapLibrary(schemaVersion: 1, known: true, automatic: true, busy: true,
                revision: revision, error: error, selectedSessionID: "", maps: page.maps,
                offset: page.offset, total: page.total)
        }
        var wholeInventory = firstPage; wholeInventory.maps = pagedMaps; wholeInventory.total = 6
        for busy in [busyPage(lastPage), busyPage(firstPage), busyPage(wholeInventory)] {
            let shown = pages.ingest(busy)
            assertEqual(shown.library?.maps.map(\.sessionID), pagedMaps.map(\.sessionID),
                        "busy pages keep the last whole inventory in Saved Maps")
            assert(shown.library?.busy == true && shown.library?.isComplete == false && shown.nextOffset == nil,
                   "a busy inventory is never reuse authority and does not page")
            assertEqual(shown.library?.error, "library_owner", "busy pages still report the device's state")
        }
        let settled = pages.ingest(lastPage)
        assert(settled.library?.isComplete == true && settled.library?.maps.count == 6 && settled.nextOffset == nil,
               "the same revision settles without reassembling pages")
        assertEqual(pages.ingest(busyPage(firstPage, revision: 10)).library?.maps.count, 6,
                    "a busy revision change keeps the list until the device settles")
        let nextFirst = DeviceMapLibrary(schemaVersion: 1, known: true, automatic: true, busy: false,
            revision: 11, error: "", selectedSessionID: "", maps: Array(pagedMaps.prefix(4)), offset: 0, total: 5)
        let reassembling = pages.ingest(nextFirst)
        assert(reassembling.library?.maps.count == 6 && reassembling.library?.isComplete == false &&
               reassembling.nextOffset == 4, "a new revision keeps the previous list visible while it pages")
        let nextLast = DeviceMapLibrary(schemaVersion: 1, known: true, automatic: true, busy: false,
            revision: 11, error: "", selectedSessionID: "", maps: [pagedMaps[5]], offset: 4, total: 5)
        let replaced = pages.ingest(nextLast)
        assert(replaced.library?.isComplete == true && replaced.library?.maps.map(\.sessionID) ==
               (Array(pagedMaps.prefix(4)) + [pagedMaps[5]]).map(\.sessionID), "the next whole snapshot replaces the list")
        pages = DeviceMapLibraryPages()
        let unlisted = pages.ingest(busyPage(lastPage))
        assert(unlisted.library?.known == false && unlisted.library?.maps.isEmpty == true &&
               unlisted.library?.busy == true, "one busy page is never shown as the whole SD card")
        pages = DeviceMapLibraryPages()
        assertEqual(pages.ingest(lastPage).nextOffset, 0, "a new connection cannot inherit old partial pages")

        // A status read and a notification can both carry the board's current page.
        let nineMaps = (0..<9).map { index in
            DeviceInstalledMap(sessionID: "sd-\(index)", mapID: "map-\(index)",
                manifestReceipt: receipt, signedManifestReceipt: signed, displayName: "Map \(index)",
                payloadBytes: 100, boundsE7: nil)
        }
        func sdPage(_ offset: Int) -> DeviceMapLibrary {
            DeviceMapLibrary(schemaVersion: 1, known: true, automatic: true, busy: false,
                revision: 20, error: "", selectedSessionID: "", maps: Array(nineMaps[offset..<min(offset + 4, 9)]),
                offset: offset, total: 9)
        }
        let malformedBounds: [(offset: Int, total: Int?)] = [
            (Int.min, 9), (-4, 9), (Int.max, 9), (8, 9), (4, nil)
        ]
        for (offset, total) in malformedBounds {
            var malformedPage = sdPage(4)
            malformedPage.offset = offset
            malformedPage.total = total

            // A malformed page must never index either partial slots or a completed snapshot.
            for cachedOffsets in [[0], [0, 4, 8]] {
                pages = DeviceMapLibraryPages()
                for cachedOffset in cachedOffsets { _ = pages.ingest(sdPage(cachedOffset)) }
                let rejected = pages.ingest(malformedPage)
                assert(rejected.library == nil && rejected.nextOffset == nil,
                       "reject invalid inventory bounds before indexing with offset \(offset)")
                assertEqual(pages.ingest(sdPage(8)).nextOffset, 0, "malformed input clears the cached snapshot")
                _ = pages.ingest(sdPage(0))
                assertEqual(pages.ingest(sdPage(4)).library?.maps, nineMaps,
                            "fresh valid pages rebuild the inventory after rejection")
            }
        }
        for offsets in [[0, 4, 4, 0, 8], [8, 0, 0, 4], [4, 8, 4, 0]] {
            pages = DeviceMapLibraryPages()
            var received = Set<Int>()
            for offset in offsets {
                received.insert(offset)
                let observed = pages.ingest(sdPage(offset))
                assertEqual(observed.nextOffset, [0, 4, 8].first { !received.contains($0) },
                            "reordered and repeated status pages request only a missing page")
                if received.count == 3 {
                    assert(observed.library?.isComplete == true && observed.library?.maps == nineMaps,
                           "all nine maps become actionable in SD order")
                } else {
                    assert(observed.library?.isComplete == false, "a partial SD list cannot enable install")
                }
            }
        }
        pages = DeviceMapLibraryPages()
        _ = pages.ingest(sdPage(0))
        _ = pages.ingest(sdPage(4))
        var conflict = sdPage(4)
        conflict.maps.swapAt(0, 1)
        let restarted = pages.ingest(conflict)
        assert(restarted.nextOffset == 0 && restarted.library?.isComplete == false,
               "a contradictory copy of the same page invalidates partial assembly")
        for offset in [0, 4, 8] { _ = pages.ingest(sdPage(offset)) }
        let staleList = pages.ingest(conflict)
        assert(staleList.nextOffset == 0 && staleList.library?.isComplete == false &&
               staleList.library?.maps == nineMaps, "a conflicting page makes the cached list display-only")
        assertEqual(pages.ingest(sdPage(0)).nextOffset, 4, "recovery requests fresh pages after a conflict")
        pages = DeviceMapLibraryPages()
        _ = pages.ingest(sdPage(0))
        var duplicateSession = sdPage(4)
        duplicateSession.maps[0] = nineMaps[1]
        let invalid = pages.ingest(duplicateSession)
        assert(invalid.nextOffset == 0 && invalid.library?.isComplete == false,
               "two different SD slots cannot claim the same session")

        let nonce = String(repeating: "a", count: 32)
        assertEqual(String(data: MapLibraryControlPacket.make(action: "select", sessionID: "city", manifestReceipt: receipt, requestID: nonce)!, encoding: .utf8),
                    "MTRNlibrary-select|city|\(receipt)|\(nonce)", "selection results match an exact request nonce")
        assert(MapLibraryControlPacket.make(action: "select", sessionID: "city", manifestReceipt: receipt, requestID: "bad") == nil,
               "reject malformed selection request identity")
        let futureStatus = try! JSONDecoder().decode(MapTransferDeviceStatus.self,
            from: Data("{\"enabled\":false,\"mapLibrary\":{\"schemaVersion\":2}}".utf8))
        assert(futureStatus.mapLibrary == nil && futureStatus.enabled == false,
               "a future optional inventory cannot break ordinary HTTP transfer status")
        var damagedMap = map; damagedMap.available = false
        let damagedLibrary = DeviceMapLibrary(schemaVersion: 1, known: true, automatic: true, busy: false,
            revision: 10, error: "", selectedSessionID: "", maps: [damagedMap])
        assert(damagedLibrary.installed(mapID: map.mapID, manifestReceipt: receipt, signedManifestReceipt: signed) == nil,
               "damaged payloads remain removable but never authorize reuse")
        assert(OfflineMapPlatformError.serverStatus(503, "{\"code\":\"stream_storage_unavailable\"}").localizedDescription.contains("busy or unavailable"),
               "temporary SD unavailability is distinct from a full card")
        let fullCard = OfflineMapPlatformError.serverStatus(507,
            "{\"ok\":false,\"error\":{\"code\":\"stream_sd_full\",\"message\":\"remove a map\"},\"operation\":{\"phase\":\"failed\"}}")
        assert(DeviceMapLibrary.requiresLibraryAction(fullCard) && fullCard.localizedDescription.contains("needs space"),
               "a full-card refusal names the SD-library remedy even when an upload pauses")
        assert(OfflineMapPlatformError.serverStatus(409, "{\"error\":{\"code\":\"stream_repair_requires_removal\"}}")
                .localizedDescription.contains("damaged"), "a damaged SD copy is repaired by removal, then reinstall")
        assert(OfflineMapPlatformError.serverStatus(409, "{\"error\":{\"code\":\"stream_session_conflict\"}}")
                .localizedDescription.contains("Another copy"), "a protected or different copy needs an explicit choice")
        let readyPending = OfflineMapPlatformError.serverStatus(409,
            "{\"ok\":false,\"error\":{\"code\":\"stream_ready_pending\",\"message\":\"another verified stream is pending activation\"}}")
            .localizedDescription
        assert(readyPending.contains("Restart your Bicino") && !readyPending.contains("{"),
               "a stranded verified upload names the restart remedy instead of raw JSON")
        for code in ["activation_busy", "operation_busy"] {
            let busy = OfflineMapPlatformError.serverStatus(409, "{\"ok\":false,\"error\":{\"code\":\"\(code)\"}}")
                .localizedDescription
            assert(busy.contains("still installing another map") && !busy.contains("{"),
                   "\(code) explains that another installation must finish first")
        }
        assert(!DeviceMapLibrary.requiresLibraryAction(OfflineMapPlatformError.serverStatus(409,
            "{\"error\":{\"code\":\"stream_ready_pending\"}}")), "a pending installation is not an SD-library action")
        let settlePrevious = OfflineMapPlatformError.serverStatus(503,
            "{\"ok\":false,\"error\":{\"code\":\"stream_settle_previous\",\"message\":\"previous map cleanup will retry\"}}")
        assert(settlePrevious.localizedDescription.contains("cleaning up the map it used before") &&
               !settlePrevious.localizedDescription.contains("{"),
               "an unsettled previous map explains the cleanup retry instead of raw JSON")
        assert(!DeviceMapLibrary.requiresLibraryAction(settlePrevious),
               "an unsettled previous map is retried by Resume, not an SD-library action")
        assert(DeviceMapLibrary.errorDescription("stream_settle_previous").contains("earlier map"),
               "a refused selection names the earlier map as the way out")
        assert(DeviceMapLibrary.errorDescription("library_owner").contains("restart your Bicino"),
               "an owner refusal says the device retries and how to clear it")
        assert(DeviceMapLibrary.requiresLibraryAction(OfflineMapPlatformError.serverStatus(409,
            "{\"error\":{\"code\":\"stream_repair_requires_removal\"}}")), "repair refusals are not resumable")
        assert(!DeviceMapLibrary.requiresLibraryAction(OfflineMapPlatformError.serverStatus(500, "{}")) &&
               !DeviceMapLibrary.requiresLibraryAction(CancellationError()), "ordinary interruptions still resume")
        assert(DeviceMapLibrary.errorDescription("library_operation_pending").contains("cancel"),
               "a pending installation prerequisite is actionable")
        assert(DeviceMapLibrary.errorDescription("library_in_use").contains("as a backup"),
               "protected removal explains why it is refused")
        // A Bike Computer without a card for this boot answers its list with an
        // error instead of staying busy, so Saved Maps names the card.
        let noCard = DeviceMapLibrary(schemaVersion: 1, known: false, automatic: true, busy: false,
            revision: 1, error: "library_storage_unavailable", selectedSessionID: "", maps: [],
            offset: 0, total: 0)
        var noCardPages = DeviceMapLibraryPages()
        let noCardShown = noCardPages.ingest(noCard)
        assert(noCard.isValid && noCardShown.library == noCard && noCardShown.nextOffset == nil,
               "a list without map storage is shown as reported and does not page")
        assert(noCardShown.library?.busy == false && noCardShown.library?.isComplete == false,
               "a list without map storage is neither busy nor reuse authority")
        let noCardText = DeviceMapLibrary.errorDescription("library_storage_unavailable")
        assert(noCardText.contains("microSD card") && noCardText.contains("restart your Bicino"),
               "a missing card is named with the way out")
        assert(noCardText != DeviceMapLibrary.errorDescription("unknown_code"),
               "a missing card is not the generic refresh advice")
        // The list is usable while the Bicino still checks the files behind it.
        var listed = library
        listed.filesChecked = false
        assert(listed.isComplete, "an unchecked list already enables Saved Maps")
        assertEqual(listed.installed(mapID: "shanghai", manifestReceipt: receipt, signedManifestReceipt: signed), map,
                    "a listed map is selected, not uploaded again; the selection verifies it")
        pages = DeviceMapLibraryPages()
        for offset in [0, 4, 8] {
            var page = sdPage(offset); page.filesChecked = false
            _ = pages.ingest(page)
        }
        var settledPage = sdPage(8); settledPage.filesChecked = true
        let settledCheck = pages.ingest(settledPage)
        assert(settledCheck.library?.isComplete == true && settledCheck.library?.filesChecked == true &&
               settledCheck.library?.maps == nineMaps && settledCheck.nextOffset == nil,
               "the end of the file check neither pages again nor disables the list")
        assertEqual(pages.ingest(settledPage).library?.filesChecked, true, "the finished check is kept")

        // Saved Maps explains every wait, and holds uploads until the list is known.
        let unknown = DeviceMapLibrary(schemaVersion: 1, known: false, automatic: true, busy: true,
            revision: 0, error: "", selectedSessionID: "", maps: [], offset: 0, total: 0)
        let updating = DeviceMapLibrary(schemaVersion: 1, known: true, automatic: true, busy: true,
            revision: 8, error: "", selectedSessionID: "", maps: [map])
        let interrupted = DeviceMapLibrary(schemaVersion: 1, known: false, automatic: true, busy: false,
            revision: 1, error: "", selectedSessionID: "", maps: [])
        let listStates: [(DeviceMapLibrary?, Bool, Bool, DeviceMapListState, Bool)] = [
            (nil, false, false, .none, true),
            (nil, true, false, .checking, false),
            (nil, true, true, .none, true),
            (unknown, true, true, .checking, false),
            (interrupted, true, true, .checking, false),
            (updating, true, true, .updating, false),
            (noCard, true, true, .failed, false),
            (library, true, true, .ready, true),
            (listed, true, true, .ready, true)
        ]
        for (index, entry) in listStates.enumerated() {
            let state = DeviceMapListState.evaluate(library: entry.0, isConnected: entry.1, hasFreshStatus: entry.2)
            assertEqual(state, entry.3, "Saved Maps list state \(index)")
            assertEqual(state.allowsUpload, entry.4, "Saved Maps upload gate \(index)")
        }
        func copyState(_ installed: DeviceInstalledMap?, active: Bool = false,
                       _ library: DeviceMapLibrary?, connected: Bool = true,
                       fresh: Bool = true) -> DeviceMapCopyState {
            DeviceMapCopyState.evaluate(installed: installed, isActive: active, library: library,
                                        isConnected: connected, hasFreshStatus: fresh)
        }
        assertEqual(copyState(map, listed), .checking, "an unchecked copy is not called saved")
        assertEqual(copyState(map, library), .saved, "a checked copy is saved")
        assertEqual(copyState(map, updating), .saved, "an unrelated map action does not reset a checked copy")
        assertEqual(copyState(map, active: true, listed), .saved, "the map on screen is saved")
        assertEqual(copyState(damagedMap, active: true, damagedLibrary), .needsRepair, "damage comes first")
        assertEqual(copyState(nil, library), .missing, "a complete list proves that a map is missing")
        assertEqual(copyState(nil, unknown), .checking, "an unknown list proves nothing")
        assertEqual(copyState(nil, updating), .checking, "a changing list proves nothing")
        assertEqual(copyState(nil, nil, fresh: false), .checking, "a new connection proves nothing")
        assertEqual(copyState(nil, noCard), .unknown, "without a card there is no check to wait for")
        assertEqual(copyState(nil, nil), .unknown, "without a map library there is no check to wait for")
        assertEqual(copyState(nil, nil, connected: false), .disconnected, "a disconnected Bicino cannot be checked")
        for code in ["library_file", "library_integrity"] {
            assert(DeviceMapLibrary.errorDescription(code).contains("needs repair"),
                   "a refused damaged copy names the repair")
        }
        let encoded = try! JSONEncoder().encode(listed)
        assertEqual(try! JSONDecoder().decode(DeviceMapLibrary.self, from: encoded), listed, "inventory wire round trip")
        let duplicate = DeviceMapLibrary(schemaVersion: 1, known: true, automatic: true, busy: false,
            revision: 8, error: "", selectedSessionID: "", maps: [map, map])
        assert(!duplicate.isValid, "duplicate installed identities cannot drive actions")
        let future = DeviceMapLibrary(schemaVersion: 2, known: true, automatic: true, busy: false,
            revision: 8, error: "", selectedSessionID: "", maps: [map])
        assert(!future.isValid, "future inventory schemas fail closed")
        let busy = DeviceMapLibrary(schemaVersion: 1, known: true, automatic: true, busy: true,
            revision: 8, error: "", selectedSessionID: "", maps: [map])
        assert(busy.installed(mapID: "shanghai", manifestReceipt: receipt, signedManifestReceipt: signed) == nil,
               "busy inventory is not reuse authority")
    }

}

private func installedMapOperationRecord(deviceID: String, appNamespace: String? = nil) -> DeviceMapOperationRecord {
    var record = DeviceMapOperationRecord(
        schemaVersion: 1, deviceID: deviceID, operationID: UUID(),
        sessionID: String(repeating: "6", count: 64), mapID: "cleanup-map",
        manifestReceipt: String(repeating: "a", count: 64),
        signedManifestReceipt: String(repeating: "6", count: 64),
        streamSHA256: String(repeating: "b", count: 64), streamBytes: 1234,
        artifactFilename: "cleanup-map.bmap",
        appNamespace: appNamespace ?? BackgroundMapUploadSessionNamespace.identifier(
            bundleIdentifier: Bundle.main.bundleIdentifier),
        createdAt: Date(timeIntervalSince1970: 1_000), connectionEpoch: 2,
        observation: "installed_confirmed", cleanup: "pending", usesDurableProtocol: true,
        lastReceipt: nil, admissionEpoch: String(repeating: "e", count: 32), admissionRevision: 15,
        uploadAttemptID: UUID(), uploadCompletedAt: Date(timeIntervalSince1970: 1_100),
        uploadHTTPStatus: 200, observationProcessID: DeviceMapOperationStore.observationProcessID,
        commitRequestedAt: Date(timeIntervalSince1970: 1_101),
        acknowledgedAt: Date(timeIntervalSince1970: 1_200))
    record.lastReceipt = DeviceMapOperationReceipt(
        schemaVersion: 1, deviceID: deviceID, operationID: record.wireOperationID,
        sessionID: record.sessionID, mapID: record.mapID, manifestReceipt: record.manifestReceipt,
        signedManifestReceipt: record.signedManifestReceipt, streamSHA256: record.streamSHA256,
        streamBytes: record.streamBytes, phase: "installed", revision: 19, status: nil)
    return record
}

extension NavigationProtocolTests {
    /// Firmware refuses a map exit while it finalizes an install, which used to
    /// strand the cleanup record until the next explicit transfer. The device's
    /// own automatic exit must now converge it with one fresh status request.
    @MainActor
    static func testMapTransportCleanupConvergesAfterRefusedExit() async {
        let suite = "map-transport-cleanup.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = DeviceOperationCoordinator(defaults: defaults)
        let manager = DeviceTransferManager(coordinator: coordinator)
        var resolved: [String] = []
        manager.onMapTransportCleanupResolved = { resolved.append($0) }
        let device = MapTransportCleanupDevice()
        let ble = mapTransportCleanupBLE(deviceID: "device-a", device: device)
        do {
            _ = try await manager.enterMapTransfer(bleManager: ble, status: { _ in })
        } catch {
            assert(false, "map transfer entry fixture: \(error)")
            return
        }
        device.state = .finalizing
        let exited = await manager.exitMapTransfer(bleManager: ble)
        assert(!exited && coordinator.lease == nil && coordinator.unresolved != nil,
               "an exit refused during finalize leaves the cleanup record")
        device.packets.removeAll()
        for _ in 0..<3 {
            _ = ble.handleDeviceTransferStatusNotification(device.statusPacket())
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        assert(device.packets.isEmpty && coordinator.unresolved != nil && resolved.isEmpty,
               "nothing is sent while the device still reports the recorded session")
        // Finalize completed; the firmware leaves transfer mode by itself.
        device.state = .idle
        _ = ble.handleDeviceTransferStatusNotification(device.statusPacket())
        for _ in 0..<100 where !coordinator.isCleanupComplete {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        assert(coordinator.isCleanupComplete, "the device's own exit converges the stranded cleanup")
        assertEqual(device.packets, ["DSTS"], "one fresh status request confirms it and no exit is sent")
        assertEqual(resolved, ["device-a"], "the journal owner learns the recorded device once")
        assert(defaults.data(forKey: "device-operation-cleanup-v1") == nil,
               "the saved cleanup record is removed only after fresh confirmation")
        _ = ble.handleDeviceTransferStatusNotification(device.statusPacket())
        try? await Task.sleep(nanoseconds: 100_000_000)
        assertEqual(device.packets, ["DSTS"], "later status traffic does not restart the confirmation")
    }

    /// Passive confirmation never displaces another device, an OS upload, the
    /// recorded or an unrelated active session, or a replaced link, and a stale
    /// cached idle status without a fresh answer is not enough.
    @MainActor
    static func testPassiveMapCleanupKeepsOwnerSessionAndLinkFences() async {
        for scenario in ["other-device", "os-upload-claim", "recorded-session-active",
                         "unrelated-session-active", "link-changed", "no-fresh-status"] {
            let suite = "map-transport-fence.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let coordinator = DeviceOperationCoordinator(defaults: defaults)
            let manager = DeviceTransferManager(coordinator: coordinator)
            let device = MapTransportCleanupDevice()
            var ble = mapTransportCleanupBLE(deviceID: "device-a", device: device)
            do {
                try strandMapTransport(coordinator, deviceID: "device-a")
            } catch {
                assert(false, "\(scenario): stranded cleanup fixture: \(error)")
                continue
            }
            guard let stored = coordinator.unresolved else {
                assert(false, "\(scenario): stranded cleanup record")
                continue
            }
            var claim: UUID?
            switch scenario {
            case "other-device":
                ble = mapTransportCleanupBLE(deviceID: "device-b", device: device)
            case "os-upload-claim":
                claim = coordinator.restoreClaim(operationID: stored.id, deviceID: "device-a", network: nil)
                assert(claim != nil && coordinator.lease != nil, "\(scenario): restored OS upload claim")
            case "recorded-session-active":
                device.onStatusRequest = { device.state = .finalizing }
            case "unrelated-session-active":
                device.onStatusRequest = { device.state = .otherSession }
            case "link-changed":
                let link = ble
                device.onStatusRequest = { link.recoveryEpoch += 1 }
            default:
                device.answersStatus = false
            }
            device.packets.removeAll()
            let converged = await manager.reconcileUnresolvedMapCleanup(bleManager: ble)
            assert(!converged, "\(scenario): no convergence")
            assertEqual(coordinator.unresolved?.id, stored.id, "\(scenario): the cleanup record is kept")
            assert(!device.packets.contains("DTRNexit"), "\(scenario): no exit is sent")
            assert(scenario == "os-upload-claim" ? coordinator.lease != nil : coordinator.lease == nil,
                   "\(scenario): no session is adopted")
            if scenario == "other-device" || scenario == "os-upload-claim" {
                assertEqual(device.packets, [], "\(scenario): rejected before any BLE command")
            }
            if let claim { coordinator.release(claim) }
        }
    }

    /// An explicit transfer started while a passive confirmation waits for its
    /// fresh status waits for it instead of failing busy or repeating recovery.
    @MainActor
    static func testExplicitTransferWaitsForPassiveMapCleanup() async {
        let suite = "map-transport-serialize.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = DeviceOperationCoordinator(defaults: defaults)
        let manager = DeviceTransferManager(coordinator: coordinator)
        let device = MapTransportCleanupDevice()
        let ble = mapTransportCleanupBLE(deviceID: "device-a", device: device)
        do {
            try strandMapTransport(coordinator, deviceID: "device-a")
        } catch {
            assert(false, "stranded cleanup fixture: \(error)")
            return
        }
        device.answersStatus = false // the fresh reply is late
        device.packets.removeAll()
        let passive = Task { await manager.reconcileUnresolvedMapCleanup(bleManager: ble) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let explicit = Task { try await manager.enterMapTransfer(bleManager: ble, status: { _ in }) }
        try? await Task.sleep(nanoseconds: 500_000_000)
        device.answersStatus = true
        _ = ble.handleDeviceTransferStatusNotification(device.statusPacket())
        let confirmed = await passive.value
        do {
            let session = try await explicit.value
            assert(confirmed && session.operationLeaseID != nil,
                   "the explicit transfer waits for the confirmation, then acquires")
            assertEqual(device.packets.filter { $0 == "DTRNenter|map" }.count, 1, "one entry request")
            assert(!device.packets.contains("DTRNexit"), "no exit while confirming")
            device.state = .map
            let cleaned = await manager.exitMapTransfer(bleManager: ble)
            assert(cleaned && coordinator.isCleanupComplete, "the new transfer cleans up normally")
        } catch {
            assert(false, "explicit transfer beside a passive confirmation: \(error)")
        }
    }

    /// Firmware, diagnostics and remote debug own separate managers on the
    /// shared coordinator. Their recoveries must not race a passive one.
    @MainActor
    static func testOtherManagersSerializeWithPassiveMapCleanup() async {
        for scenario in ["passive-first", "explicit-first"] {
            let suite = "map-transport-managers.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let coordinator = DeviceOperationCoordinator(defaults: defaults)
            let mapManager = DeviceTransferManager(coordinator: coordinator)
            let otherManager = DeviceTransferManager(coordinator: coordinator)
            let device = MapTransportCleanupDevice()
            let ble = mapTransportCleanupBLE(deviceID: "device-a", device: device)
            do {
                try strandMapTransport(coordinator, deviceID: "device-a")
            } catch {
                assert(false, "\(scenario): stranded cleanup fixture: \(error)")
                continue
            }
            device.answersStatus = false // the fresh reply is late
            device.packets.removeAll()
            var passiveConfirmed = false
            let explicit: Task<DeviceTransferSession, Error>
            if scenario == "passive-first" {
                let passive = Task { await mapManager.reconcileUnresolvedMapCleanup(bleManager: ble) }
                try? await Task.sleep(nanoseconds: 100_000_000)
                explicit = Task { try await otherManager.enterMapTransfer(bleManager: ble, status: { _ in }) }
                try? await Task.sleep(nanoseconds: 500_000_000)
                device.answersStatus = true
                _ = ble.handleDeviceTransferStatusNotification(device.statusPacket())
                passiveConfirmed = await passive.value
            } else {
                explicit = Task { try await otherManager.enterMapTransfer(bleManager: ble, status: { _ in }) }
                try? await Task.sleep(nanoseconds: 100_000_000)
                let started = ProcessInfo.processInfo.systemUptime
                let confirmed = await mapManager.reconcileUnresolvedMapCleanup(bleManager: ble)
                assert(!confirmed && ProcessInfo.processInfo.systemUptime - started < 0.1,
                       "a passive confirmation does not start beside another manager's recovery")
                device.answersStatus = true
                _ = ble.handleDeviceTransferStatusNotification(device.statusPacket())
            }
            do {
                let session = try await explicit.value
                assert(session.operationLeaseID != nil,
                       "\(scenario): the other manager's transfer recovers the record, then acquires")
                assert(scenario != "passive-first" || passiveConfirmed,
                       "the passive confirmation still completes first")
                assertEqual(device.packets.filter { $0 == "DTRNenter|map" }.count, 1,
                            "\(scenario): one entry request")
                assert(!device.packets.contains("DTRNexit"), "\(scenario): no exit while recovering")
                device.state = .map
                let cleaned = await otherManager.exitMapTransfer(bleManager: ble)
                assert(cleaned && coordinator.isCleanupComplete, "\(scenario): the transfer cleans up normally")
            } catch {
                assert(false, "\(scenario): another manager's transfer beside a passive confirmation: \(error)")
            }
        }
    }

    /// The app journal marks a terminal operation's transport cleanup only once
    /// the recorded device is confirmed idle, whatever the displayed outcome, and
    /// never for another device, another app or a device still in its session.
    @MainActor
    static func testTerminalJournalCleanupConvergesFromFreshIdleStatus() async {
        let deviceID = String(repeating: "a", count: 32)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        for scenario in ["clean-transport", "stranded-device-idle", "stranded-device-in-session",
                         "other-app", "other-device", "selected-device-not-connected"] {
            let suite = "map-cleanup-journal.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let coordinator = DeviceOperationCoordinator(defaults: defaults)
            if scenario != "clean-transport" {
                do {
                    try strandMapTransport(coordinator, deviceID: deviceID)
                } catch {
                    assert(false, "\(scenario): stranded cleanup fixture: \(error)")
                    continue
                }
            }
            let otherDevice = scenario == "other-device" || scenario == "selected-device-not-connected"
            let record = installedMapOperationRecord(
                deviceID: otherDevice ? String(repeating: "b", count: 32) : deviceID,
                appNamespace: scenario == "other-app" ? "other.app.map-transfer.background" : nil)
            let store = DeviceMapOperationStore(url: directory.appendingPathComponent("\(scenario)/operations.json"))
            try! store.save(record)
            defaults.set(record.operationID.uuidString, forKey: "offlineMap.deviceOperationID")
            defaults.set(record.mapID, forKey: "offlineMap.lastTransfer.mapId")
            defaults.set(record.sessionID, forKey: "offlineMap.lastTransfer.sessionId")
            defaults.set("installed", forKey: "offlineMap.lastTransfer.outcome")
            let manager = OfflineMapManager(defaults: defaults,
                cacheDirectory: directory.appendingPathComponent("\(scenario)/cache"),
                deviceTransferManager: DeviceTransferManager(coordinator: coordinator))
            manager.useMapOperationStoreForTesting(store)
            let device = MapTransportCleanupDevice()
            device.state = scenario == "stranded-device-in-session" ? .finalizing : .idle
            let ble = mapTransportCleanupBLE(deviceID: deviceID, device: device)
            if scenario == "selected-device-not-connected" {
                // The journal's device is selected while the previous one is
                // still connected; that one's idle status says nothing about it.
                ble.recoveryDeviceID = record.deviceID
            }
            device.packets.removeAll()
            for _ in 0..<4 {
                manager.reconcileLastTransfer(bleManager: ble)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            let saved = (try? store.records())?.first { $0.operationID == record.operationID }
            let transfer = device.packets.filter { $0.hasPrefix("DTRN") || $0 == "DSTS" }
            switch scenario {
            case "clean-transport":
                assertEqual(saved?.cleanup, "complete", "a clean transport marks the pending journal")
                assertEqual(transfer, [], "without any BLE command")
            case "stranded-device-idle":
                assertEqual(saved?.cleanup, "complete", "a fresh idle status marks the journal")
                assert(coordinator.isCleanupComplete, "and clears the transport record")
                assertEqual(transfer, ["DSTS"], "with one fresh status request and no exit")
            default:
                assertEqual(saved?.cleanup, "pending", "\(scenario): the journal stays pending")
                assertEqual(transfer, [], "\(scenario): nothing is sent")
            }
        }
    }
}
