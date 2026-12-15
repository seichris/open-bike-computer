//
//  FirmwareUpdateManager.swift
//  BikeComputer
//
//  iPhone-driven firmware OTA over the shared device transfer channel.
//

import Combine
import CryptoKit
import Foundation

enum FirmwareUpdateError: LocalizedError, Equatable {
    case deviceNotReady
    case transferCommandNotSent
    case missingTransferSession
    case firmwareMaintenanceUnsupported
    case otaIneligible(String)
    case maintenanceReconnectFailed
    case deviceTransferRejected(code: String, message: String)
    case missingFirmwareTarget
    case invalidManifest
    case updateNotAvailable
    case unsupportedUpdaterProtocol
    case targetMismatch
    case downgradeNotAllowed
    case invalidManifestSignature
    case postRebootVerificationFailed
    case downloadSizeMismatch
    case downloadHashMismatch
    case imageExceedsDeviceSlot(imageBytes: Int, slotBytes: Int)
    case layoutMigrationRequired(version: String, build: Int)
    case notPublished
    case unfinishedUpdateOnAnotherBicino
    case unfinishedUpdateWithoutBicino
    case unfinishedUpdateOnThisBicino
    case serverError(String)

    /// The install was refused because of an earlier operation's record, not
    /// because this attempt started. Such errors must reach the rider and must
    /// never rewrite that earlier record.
    var isPendingRecordBlock: Bool {
        switch self {
        case .unfinishedUpdateOnAnotherBicino, .unfinishedUpdateWithoutBicino,
             .unfinishedUpdateOnThisBicino:
            return true
        default:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .deviceNotReady:
            return String(localized: "Device is not ready")
        case .transferCommandNotSent:
            return String(localized: "Could not send transfer command")
        case .missingTransferSession:
            return String(localized: "Device did not report a firmware transfer session")
        case .firmwareMaintenanceUnsupported:
            return String(localized: "Firmware update requires Bicino firmware with maintenance mode")
        case .otaIneligible(let code):
            return String(localized: "Device cannot install OTA firmware (\(code))")
        case .maintenanceReconnectFailed:
            return String(localized: "Device did not return in firmware maintenance mode")
        case .deviceTransferRejected(let code, let message):
            if message == code {
                return String(localized: "Device rejected firmware transfer (\(code))")
            }
            return String(localized: "Device rejected firmware transfer: \(message) [\(code)]")
        case .missingFirmwareTarget:
            return String(localized: "Device firmware target is unknown")
        case .invalidManifest:
            return String(localized: "Firmware manifest is invalid")
        case .updateNotAvailable:
            return String(localized: "No newer firmware is available")
        case .unsupportedUpdaterProtocol:
            return String(localized: "Firmware update requires a newer app")
        case .targetMismatch:
            return String(localized: "Firmware target does not match this device")
        case .downgradeNotAllowed:
            return String(localized: "Firmware downgrade is disabled")
        case .invalidManifestSignature:
            return String(localized: "Firmware manifest signature is invalid")
        case .postRebootVerificationFailed:
            return String(localized: "Device did not report the updated firmware after reboot")
        case .downloadSizeMismatch:
            return String(localized: "Downloaded firmware size does not match the manifest")
        case .downloadHashMismatch:
            return String(localized: "Downloaded firmware hash does not match the manifest")
        case .imageExceedsDeviceSlot(let imageBytes, let slotBytes):
            return String(localized: "Firmware image (\(imageBytes) bytes) does not fit this device's \(slotBytes)-byte firmware slot. No firmware was written.")
        case .layoutMigrationRequired(let version, let build):
            return String(localized: "Firmware \(version) (\(build)) needs a one-time USB update of the device storage layout at bicino.com/update. No firmware was written.")
        case .notPublished:
            return String(localized: "Firmware is not published at this address")
        case .unfinishedUpdateOnAnotherBicino:
            return String(localized: "Another Bicino has an unfinished firmware update. Connect that Bicino to finish it, or forget the unfinished update.")
        case .unfinishedUpdateWithoutBicino:
            return String(localized: "An earlier firmware update didn't finish and can't be matched to a Bicino. Forget it to install this update.")
        case .unfinishedUpdateOnThisBicino:
            return String(localized: "The last firmware update on this Bicino hasn't finished yet. Keep it connected and try again.")
        case .serverError(let message):
            return message
        }
    }
}

struct FirmwareReleaseManifest: Codable, Equatable {
    let schemaVersion: Int
    let target: String
    let version: String
    let build: Int
    let gitSha: String
    let size: Int
    let sha256: String
    let url: URL
    let minUpdaterProtocol: Int
    let signature: String?
    var mapMetadataReaderVersion: Int? = nil
    var mapMetadataReaderSignature: String? = nil

    var isSupportedByApp: Bool {
        (schemaVersion == 1 || schemaVersion == 2) && minUpdaterProtocol <= 1 &&
            (schemaVersion != 2 || mapMetadataReaderVersion != nil)
    }
}

// New releases use full source identity. The two immutable short-SHA releases
// have exact signed factory mappings; arbitrary prefixes never establish identity.
nonisolated enum FirmwareSourceIdentity {
    static let legacySHA = "8a0c9df6db26120bc988651d6a43a99ac04ef778"

    static func fullSHA(_ sha: String, target: String, version: String, build: Int) -> String? {
        if sha.count == 40 && sha.allSatisfy({ "0123456789abcdef".contains($0) }) {
            return sha
        }
        if ["WAVESHARE_AMOLED_175", "WAVESHARE_AMOLED_206"].contains(target) {
            if sha == "8a0c9df6db26", version == "0.3.4", build == 93 {
                return legacySHA
            }
            if sha == "02bce8150d2c", version == "0.3.3", build == 92 {
                return "02bce8150d2c0f88fa0481d9b6fcef76da8865ef"
            }
        }
        return nil
    }
}

nonisolated final class FirmwareHTTPSRedirectPolicy: NSObject, URLSessionTaskDelegate {
    static func allows(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false &&
        url.user == nil && url.password == nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // GitHub release assets redirect to its HTTPS asset CDN. Never permit
        // a downgrade to plaintext or a credential-bearing URL.
        completionHandler(request.url.map(Self.allows) == true ? request : nil)
    }
}

/// Release OTA channel for devices whose inactive slot holds `slotBytes`.
nonisolated struct FirmwareOTAChannel: Equatable {
    let slotBytes: Int
    /// Directory under `<base>/<target>/`; the legacy channel keeps the
    /// historical `manifest.json` that older apps read.
    let pathComponent: String?
}

/// What the device last reported about the slot an OTA would write.
nonisolated enum FirmwareSlotCapacity: Equatable {
    case slot(Int)
    case ineligible
    case unknown
}

/// Production OTA slot sizes from esp32/partition_layouts.json; the
/// firmware-slot contract test pins these numbers to that registry.
nonisolated enum FirmwareSlotLayout {
    static let applicationReserveBytes = 65_536
    static let legacySlotBytes = 3_145_728
    static let currentSlotBytes = 4_194_304
    /// Largest slot first. Images on a smaller channel fit every larger slot.
    static let channels = [
        FirmwareOTAChannel(slotBytes: currentSlotBytes, pathComponent: "dual4m"),
        FirmwareOTAChannel(slotBytes: legacySlotBytes, pathComponent: nil)
    ]

    /// Only an eligible device's fresh inactive-slot size counts. Unknown or
    /// older reports are treated as the smallest supported slot; never infer
    /// a migrated layout from firmware version or build.
    static func capacity(otaEligible: Bool?, maxImageBytes: Int?) -> FirmwareSlotCapacity {
        if otaEligible == false {
            return .ineligible
        }
        if otaEligible == true, let bytes = maxImageBytes, bytes > 0 {
            return .slot(bytes)
        }
        return .unknown
    }

    static func slotBytes(for capacity: FirmwareSlotCapacity) -> Int {
        if case .slot(let bytes) = capacity {
            return bytes
        }
        return legacySlotBytes
    }

    /// Channels whose images fit, preferred first.
    static func channels(for capacity: FirmwareSlotCapacity) -> [FirmwareOTAChannel] {
        let slot = slotBytes(for: capacity)
        return channels.filter { $0.slotBytes <= slot }
    }

    static func fits(imageBytes: Int, capacity: FirmwareSlotCapacity) -> Bool {
        imageBytes > 0 && imageBytes <= slotBytes(for: capacity) - applicationReserveBytes
    }
}

/// A newer release exists only for a larger layout than this device has.
struct FirmwareLayoutMigrationNotice: Equatable {
    let version: String
    let build: Int

    static let title = String(localized: "Storage Layout Update")
    static let updateURL = URL(string: "https://bicino.com/update")!
    var message: String {
        String(localized: "Firmware \(version) (\(build)) needs a one-time USB update of this Bicino's storage layout at bicino.com/update. Until then it keeps receiving updates that fit its current layout over Bluetooth.")
    }
}

nonisolated enum FirmwareDownload {
    static let maximumManifestBytes = 2048 // device begin-body contract
    static let maximumImageBytes = FirmwareSlotLayout.currentSlotBytes

    static func read(_ url: URL, session: URLSession, maximumBytes: Int,
                     expectedSHA256: String? = nil) async throws -> Data {
        guard FirmwareHTTPSRedirectPolicy.allows(url), maximumBytes > 0,
              maximumBytes <= maximumImageBytes else {
            throw FirmwareUpdateError.invalidManifest
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 60)
        request.httpShouldHandleCookies = false
        if expectedSHA256 == nil {
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        }
        let (bytes, response) = try await session.bytes(for: request, delegate: FirmwareHTTPSRedirectPolicy())
        defer { bytes.task.cancel() } // including headers, decode, oversize and cancellation errors
        if (response as? HTTPURLResponse)?.statusCode == 404 {
            throw FirmwareUpdateError.notPublished
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let finalURL = http.url, FirmwareHTTPSRedirectPolicy.allows(finalURL) else {
            throw FirmwareUpdateError.serverError(String(localized: "Firmware server request failed"))
        }
        guard response.expectedContentLength <= Int64(maximumBytes) else {
            throw FirmwareUpdateError.downloadSizeMismatch
        }
        var data = Data()
        var chunk = Data()
        var hash = SHA256()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count + chunk.count < maximumBytes else {
                throw FirmwareUpdateError.downloadSizeMismatch
            }
            chunk.append(byte)
            if chunk.count == 16 * 1024 {
                hash.update(data: chunk)
                data.append(chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        hash.update(data: chunk)
        data.append(chunk)
        if let expectedSHA256 {
            guard data.count == maximumBytes else { throw FirmwareUpdateError.downloadSizeMismatch }
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard digest == expectedSHA256.lowercased() else { throw FirmwareUpdateError.downloadHashMismatch }
        }
        return data
    }
}

struct FirmwareDeviceStatus: Decodable, Equatable {
    let status: String
    let target: String
    let runningVersion: String
    let runningBuild: Int
    let runningGitSha: String?
    let runningPartition: String
    let inactivePartition: String
    let otaEligible: Bool?
    let eligibilityCode: String?
    let otaState: String
    let maxImageBytes: Int
    let receivedBytes: Int
    let totalBytes: Int
    let flashOwnerStackHighWaterBytes: Int?
    let sha256: String?
    let firmwareOperation: FirmwareOperationReceipt?
    let lastError: FirmwareStatusError?
}

struct FirmwareStatusError: Codable, Equatable {
    let code: String
    let message: String
}

enum FirmwareUpdateTransactionStage: String, Codable, Equatable {
    case downloading
    case imageVerified = "image_verified"
    case maintenanceRequested = "maintenance_requested"
    case maintenanceReady = "maintenance_ready"
    case uploading
    case finalizing
    case rebooting
    case unresolved
    case cancelled
    case rolledBack = "rolled_back"
    case failed
}

struct PendingFirmwareUpdate: Codable, Equatable {
    let target: String
    let version: String
    let build: Int
    let gitSha: String
    let startedAt: Date
    var status: String
    var deviceID: String? = nil
    var maintenanceCorrelation: UInt32? = nil
    var transactionStage: FirmwareUpdateTransactionStage? = nil
    var operationID: String? = nil
    var imageSHA256: String? = nil
    var requiresOperationReceipt: Bool? = nil

    var isLocalPreparation: Bool {
        maintenanceCorrelation == nil && requiresOperationReceipt != true &&
            (transactionStage == .downloading || transactionStage == .imageVerified)
    }
}

/// Display state for an active or unresolved firmware update transaction,
/// kept separate from install-authorizing offers (`latestManifest` / `offeredTo`).
struct FirmwareUpdateTransactionDisplay: Equatable {
    enum Kind: Equatable {
        case active
        case pending
    }

    let kind: Kind
    let deviceID: String?
    let version: String?
    let build: Int?
    let statusMessage: String

    var isBusy: Bool { kind == .active }

    var versionSummary: String? {
        guard let version, let build, !version.isEmpty, build > 0 else { return nil }
        return "\(version) (\(build))"
    }
}

/// Shared device-scoped presentation state for Settings and the navigation
/// firmware update prompt. Keeps migration notices, active/pending
/// transactions, bound offers, actionable errors, and fallback status
/// decoupled and bound to the target device.
struct FirmwareUpdateSectionPresentation: Equatable {
    enum PrimaryContent: Equatable {
        case none
        case transaction(FirmwareUpdateTransactionDisplay)
        case offer(FirmwareReleaseManifest)
        case checkFallback(statusMessage: String?, isBusy: Bool)
    }

    let canPerformDeviceAction: Bool
    let canForgetPendingUpdate: Bool
    let storageMigrationNotice: FirmwareStorageMigrationNotice?
    let layoutMigrationNotice: FirmwareLayoutMigrationNotice?
    let errorMessage: String?
    let primaryContent: PrimaryContent

    /// Keeps the navigation prompt sheet mounted while the target device is
    /// connected or owns the active/pending OTA transaction across reboots.
    var showsPromptContent: Bool {
        if canPerformDeviceAction {
            return true
        }
        if case .transaction = primaryContent {
            return true
        }
        return false
    }
}

struct FirmwareStorageMigrationNotice: Codable, Equatable {
    let deviceID: String
    let target: String
    let version: String
    let build: Int
    let gitSha: String
    let detectedAt: Date

    static let title = String(localized: "Finish SD Card Upgrade")
    static let statusMessage = String(localized: "SD card upgrade needs one full power cycle")
    static let completionStatus = String(localized: "SD card upgrade complete")
    static let instructions = String(localized:
        "Your maps are available in compatibility mode. Fully power your Bicino off, disconnect USB power, wait 10 seconds, then turn it on again. The app will clear this notice after the device confirms native SD card mode.")
}

enum FirmwareManifestSignatureVerifier {
    static let publicKeyBase64 = "BLaIQlnOfdWu7uvpUR2V/Nhbk92m95BL+MP2ovOCAGkf4N0eDhMNH4cTiD8g6qm0IgAi2/xe0sNOMvCMGYwPlCs="

    static func verify(_ manifest: FirmwareReleaseManifest,
                       publicKeyBase64: String = publicKeyBase64) -> Bool {
        guard let signature = manifest.signature,
              let publicKeyData = Data(base64Encoded: publicKeyBase64),
              let signatureData = Data(base64Encoded: signature),
              let publicKey = try? P256.Signing.PublicKey(x963Representation: publicKeyData),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: signatureData) else {
            return false
        }
        let payload = canonicalPayload(for: manifest)
        guard publicKey.isValidSignature(signature, for: Data(payload.utf8)) else { return false }
        if manifest.schemaVersion == 1,
           manifest.mapMetadataReaderVersion != nil || manifest.mapMetadataReaderSignature != nil {
            guard manifest.mapMetadataReaderVersion != nil,
                  let encoded = manifest.mapMetadataReaderSignature,
                  let data = Data(base64Encoded: encoded),
                  let readerSignature = try? P256.Signing.ECDSASignature(derRepresentation: data) else { return false }
            return publicKey.isValidSignature(readerSignature,
                for: Data(canonicalPayload(for: manifest, readerAttestation: true).utf8))
        }
        return true
    }

    static func canonicalPayload(for manifest: FirmwareReleaseManifest, readerAttestation: Bool = false) -> String {
        var fields = [
            "schemaVersion=\(readerAttestation ? 2 : manifest.schemaVersion)",
            "target=\(manifest.target)",
            "version=\(manifest.version)",
            "build=\(manifest.build)",
            "gitSha=\(manifest.gitSha)",
            "size=\(manifest.size)",
            "sha256=\(manifest.sha256)",
            "url=\(manifest.url.absoluteString)",
            "minUpdaterProtocol=\(manifest.minUpdaterProtocol)"
        ]
        if readerAttestation || manifest.schemaVersion == 2 {
            fields.append("mapMetadataReaderVersion=\(manifest.mapMetadataReaderVersion ?? 0)")
        }
        return fields.joined(separator: "\n") + "\n"
    }
}

@MainActor
final class FirmwareUpdateManager: ObservableObject {
    @Published var manifestBaseURLString: String {
        didSet {
            defaults.set(manifestBaseURLString, forKey: Defaults.manifestBaseURLKey)
            if oldValue != manifestBaseURLString { clearOffer() }
        }
    }
    @Published var allowDeveloperDowngrade: Bool {
        didSet { defaults.set(allowDeveloperDowngrade, forKey: Defaults.allowDowngradeKey) }
    }
    @Published private(set) var latestManifest: FirmwareReleaseManifest?
    @Published private(set) var deviceStatus: FirmwareDeviceStatus? {
        didSet {
#if DEBUG
            guard let status = deviceStatus else { return }
            let flashStack = status.flashOwnerStackHighWaterBytes
                .map(String.init) ?? "unknown"
            print(
                "Firmware device status: status=\(status.status) " +
                "build=\(status.runningBuild) received=\(status.receivedBytes)/" +
                "\(status.totalBytes) flashOwnerStackHighWaterBytes=" +
                flashStack
            )
#endif
        }
    }
    @Published private(set) var downloadProgress: Double = 0
    @Published private(set) var uploadProgress: Double = 0
    @Published private(set) var statusMessage: String = ""
    @Published private(set) var errorMessage: String?
    @Published private(set) var lastManifestURLString: String = ""
    @Published private(set) var isBusy = false
    @Published private(set) var pendingUpdate: PendingFirmwareUpdate?
    @Published private(set) var storageMigrationNotice:
        FirmwareStorageMigrationNotice?
    @Published private(set) var isStorageMigrationAlertPresented = false
    @Published private(set) var layoutMigrationNotice: FirmwareLayoutMigrationNotice?

    weak var diagnosticsRecorder: (any RideDiagnosticsEventSink)? {
        didSet {
            deviceTransferManager.diagnosticsRecorder = diagnosticsRecorder
        }
    }

    private enum Defaults {
        static let manifestBaseURLKey = "firmware.manifestBaseURL"
        static let allowDowngradeKey = "firmware.allowDeveloperDowngrade"
        static let pendingUpdateKey = "firmware.pendingUpdate"
        static let acknowledgedResultKey = "firmware.retainedResult"
        static let storageMigrationsKey = "firmware.storageMigrations.v1"
        static let defaultManifestBaseURL = "https://seichris.github.io/open-bike-computer/firmware"
    }

    private let defaults: UserDefaults
    private let session: URLSession
    private let deviceTransferManager: DeviceTransferManager
    private struct OfferContext: Equatable {
        let deviceID: String
        let epoch: UInt64
        let origin: String
        let target: String
        let capacity: FirmwareSlotCapacity
        let version: String
        let build: Int
        let gitSha: String
        let profile: String?
    }

    private struct ActiveInstallTransaction: Equatable {
        let deviceID: String
        let version: String?
        let build: Int?
    }

    private struct ReconciledPendingStatus: Equatable {
        let target: String
        let version: String
        let build: Int
        let startedAt: Date
        let operationID: String?
        let deviceID: String?
        let message: String

        func matches(_ pending: PendingFirmwareUpdate, connectedDeviceID: String?) -> Bool {
            target == pending.target &&
                version == pending.version &&
                build == pending.build &&
                startedAt == pending.startedAt &&
                operationID == pending.operationID &&
                (deviceID == nil || connectedDeviceID == nil || deviceID == connectedDeviceID)
        }
    }

    // A status from before enqueue cannot settle a lost prepare. On
    // relaunch the BLE revision starts at zero until a new status arrives.
    private var prepareFence: (epoch: UInt64, revision: UInt64)?
    private var offeredTo: OfferContext?
    private var offeredChannel: String?
    private var lastSuccessfulAutomaticCheckDeviceKey: OfferContext?
    private var selectedStorageMigrationDeviceID: String?
    private var alertedStorageMigrationDeviceIDs: Set<String> = []
    @Published private var activeInstallTransaction: ActiveInstallTransaction?
    @Published private var reconciledPendingStatus: ReconciledPendingStatus?
    @Published private var lastNonNilDeviceID: String?
    @Published private var errorDeviceID: String?
    @Published private var statusDeviceID: String?
    @Published private var busyDeviceID: String?

    init(
        defaults: UserDefaults = .standard,
        session: URLSession = .shared,
        operationCoordinator: DeviceOperationCoordinator? = nil
    ) {
        self.deviceTransferManager = DeviceTransferManager(coordinator: operationCoordinator)
        self.defaults = defaults
        self.session = session
        self.manifestBaseURLString = defaults.string(forKey: Defaults.manifestBaseURLKey) ?? Defaults.defaultManifestBaseURL
        self.allowDeveloperDowngrade = defaults.bool(forKey: Defaults.allowDowngradeKey)
        if let pending = loadPendingUpdate() {
            self.pendingUpdate = pending
            self.setStatus(pending.status, for: pending.deviceID)
        }
    }

    private func setStatus(_ message: String, for deviceID: String?) {
        statusMessage = message
        statusDeviceID = message.isEmpty ? nil : deviceID
    }

    func offeredManifest(for bleManager: BLEManager) -> FirmwareReleaseManifest? {
        guard let manifest = latestManifest,
              let offeredTo,
              offeredTo == context(bleManager) else {
            return nil
        }
        return manifest
    }

    func storageMigrationNotice(for bleManager: BLEManager) -> FirmwareStorageMigrationNotice? {
        guard let notice = storageMigrationNotice,
              let connectedDeviceID = bleManager.connectedDeviceID,
              notice.deviceID == connectedDeviceID else {
            return nil
        }
        return notice
    }

    func layoutMigrationNotice(for bleManager: BLEManager) -> FirmwareLayoutMigrationNotice? {
        guard let notice = layoutMigrationNotice,
              let offeredTo,
              offeredTo == context(bleManager) else {
            return nil
        }
        return notice
    }

    func statusMessage(for bleManager: BLEManager) -> String? {
        guard !statusMessage.isEmpty,
              let connectedDeviceID = bleManager.connectedDeviceID,
              statusDeviceID == connectedDeviceID else {
            return nil
        }
        return statusMessage
    }

    func isBusy(for bleManager: BLEManager) -> Bool {
        guard isBusy,
              let connectedDeviceID = bleManager.connectedDeviceID else {
            return false
        }
        return busyDeviceID == connectedDeviceID
    }

    func canPerformDeviceAction(
        for bleManager: BLEManager,
        prompt: NavigationFirmwarePrompt? = nil
    ) -> Bool {
        if let prompt {
            return prompt.isConnected(
                to: bleManager.connectedDeviceID,
                ready: bleManager.isNavigationReady
            )
        }
        return bleManager.isNavigationReady
    }

    func sectionPresentation(
        for bleManager: BLEManager,
        prompt: NavigationFirmwarePrompt? = nil
    ) -> FirmwareUpdateSectionPresentation {
        let canPerformDeviceAction = self.canPerformDeviceAction(
            for: bleManager,
            prompt: prompt
        )

        let scopedStorageNotice: FirmwareStorageMigrationNotice?
        if let notice = storageMigrationNotice(for: bleManager),
           prompt == nil || notice.deviceID == prompt?.deviceID {
            scopedStorageNotice = notice
        } else {
            scopedStorageNotice = nil
        }

        let scopedLayoutNotice: FirmwareLayoutMigrationNotice? =
            (prompt == nil || canPerformDeviceAction)
                ? layoutMigrationNotice(for: bleManager)
                : nil

        let scopedTransaction: FirmwareUpdateTransactionDisplay?
        if let transaction = transactionDisplay(for: bleManager) {
            if let prompt {
                if transaction.deviceID == prompt.deviceID ||
                    (transaction.deviceID == nil && canPerformDeviceAction) {
                    scopedTransaction = transaction
                } else {
                    scopedTransaction = nil
                }
            } else {
                scopedTransaction = transaction
            }
        } else {
            scopedTransaction = nil
        }

        let scopedError: String?
        if let error = errorMessage(for: bleManager) {
            if let prompt {
                if canPerformDeviceAction ||
                    (scopedTransaction?.deviceID == prompt.deviceID &&
                     errorDeviceID == prompt.deviceID) {
                    scopedError = error
                } else {
                    scopedError = nil
                }
            } else {
                scopedError = error
            }
        } else {
            scopedError = nil
        }

        let primaryContent: FirmwareUpdateSectionPresentation.PrimaryContent
        if let transaction = scopedTransaction {
            primaryContent = .transaction(transaction)
        } else if canPerformDeviceAction,
                  let manifest = offeredManifest(for: bleManager),
                  isNewerUpdateAvailable(manifest, bleManager: bleManager) {
            primaryContent = .offer(manifest)
        } else if canPerformDeviceAction,
                  scopedError != nil ||
                    (prompt != nil &&
                     scopedStorageNotice == nil &&
                     scopedLayoutNotice == nil) {
            primaryContent = .checkFallback(
                statusMessage: scopedError == nil ? statusMessage(for: bleManager) : nil,
                isBusy: scopedError == nil ? isBusy(for: bleManager) : false
            )
        } else {
            primaryContent = .none
        }

        return FirmwareUpdateSectionPresentation(
            canPerformDeviceAction: canPerformDeviceAction,
            canForgetPendingUpdate: canForgetPendingUpdate(
                bleManager: bleManager,
                prompt: prompt
            ),
            storageMigrationNotice: scopedStorageNotice,
            layoutMigrationNotice: scopedLayoutNotice,
            errorMessage: scopedError,
            primaryContent: primaryContent
        )
    }

    func transactionDisplay(for bleManager: BLEManager) -> FirmwareUpdateTransactionDisplay? {
        if let active = activeInstallTransaction {
            guard matchesTransactionDevice(active.deviceID, bleManager: bleManager) else {
                return nil
            }
            let message = statusMessage.isEmpty
                ? String(localized: "preparing firmware update")
                : statusMessage
            return FirmwareUpdateTransactionDisplay(
                kind: .active,
                deviceID: active.deviceID,
                version: active.version,
                build: active.build,
                statusMessage: message
            )
        }
        guard let pending = loadPendingUpdate(),
              !pending.isLocalPreparation,
              Self.blocksNewInstall(pending),
              matchesTransactionDevice(pending.deviceID, bleManager: bleManager) else {
            return nil
        }
        let message: String
        if let reconciled = reconciledPendingStatus,
           reconciled.matches(pending, connectedDeviceID: bleManager.connectedDeviceID) {
            message = reconciled.message
        } else if !pending.status.isEmpty {
            message = pending.status
        } else {
            message = String(localized: "firmware update status unresolved")
        }
        return FirmwareUpdateTransactionDisplay(
            kind: .pending,
            deviceID: pending.deviceID,
            version: pending.version,
            build: pending.build,
            statusMessage: message
        )
    }

    func errorMessage(for bleManager: BLEManager) -> String? {
        guard let errorMessage else { return nil }
        if let connectedDeviceID = bleManager.connectedDeviceID {
            guard errorDeviceID == connectedDeviceID else { return nil }
            return errorMessage
        }
        if let errorDeviceID,
           let lastNonNilDeviceID,
           lastNonNilDeviceID != errorDeviceID {
            return nil
        }
        return errorMessage
    }

    private func matchesTransactionDevice(_ transactionDeviceID: String?, bleManager: BLEManager) -> Bool {
        guard let transactionDeviceID else { return true }
        if let connectedDeviceID = bleManager.connectedDeviceID {
            return connectedDeviceID == transactionDeviceID
        }
        return lastNonNilDeviceID == nil || lastNonNilDeviceID == transactionDeviceID
    }

    private func recordPendingStatus(
        _ message: String,
        for pending: PendingFirmwareUpdate,
        bleManager: BLEManager
    ) {
        setStatus(message, for: pending.deviceID ?? bleManager.connectedDeviceID)
        reconciledPendingStatus = ReconciledPendingStatus(
            target: pending.target,
            version: pending.version,
            build: pending.build,
            startedAt: pending.startedAt,
            operationID: pending.operationID,
            deviceID: bleManager.connectedDeviceID,
            message: message
        )
    }

    private func clearOffer() {
        latestManifest = nil
        offeredTo = nil
        offeredChannel = nil
        layoutMigrationNotice = nil
        lastSuccessfulAutomaticCheckDeviceKey = nil
    }

    private func context(_ ble: BLEManager) -> OfferContext? {
        guard ble.isNavigationReady, let id = ble.connectedDeviceID else { return nil }
        return OfferContext(deviceID: id, epoch: ble.transferConnectionEpoch,
                            origin: manifestBaseURLString, target: ble.firmwareTarget,
                            capacity: Self.deviceCapacity(ble), version: ble.firmwareVersion,
                            build: ble.firmwareBuild, gitSha: ble.firmwareGitSha, profile: ble.firmwareBuildProfile)
    }

    // An offer is for display and confirmation only. Never start a download
    // using a cached selection or publish a late response for another bike.
    private func refreshOffer(_ ble: BLEManager) async throws -> FirmwareReleaseManifest {
        clearOffer()
        guard let initial = context(ble) else { throw FirmwareUpdateError.deviceNotReady }
        if initial.target.isEmpty {
            ble.requestDeviceTransferStatus()
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        guard let expected = context(ble), expected.deviceID == initial.deviceID,
              expected.epoch == initial.epoch, expected.origin == initial.origin else {
            throw FirmwareUpdateError.deviceNotReady
        }
        do {
            let manifest = try await fetchLatestManifest(bleManager: ble)
            guard context(ble) == expected else { throw FirmwareUpdateError.deviceNotReady }
            offeredTo = expected
            offeredChannel = lastManifestURLString
            latestManifest = manifest
            setStatus(availabilityMessage(for: manifest, bleManager: ble), for: expected.deviceID)
            return manifest
        } catch {
            clearOffer()
            throw error
        }
    }

    func checkForUpdate(
        bleManager: BLEManager,
        prompt: NavigationFirmwarePrompt? = nil
    ) {
        guard canPerformDeviceAction(for: bleManager, prompt: prompt) else { return }
        let requestedDeviceID = bleManager.connectedDeviceID
        Task {
            guard self.canPerformDeviceAction(for: bleManager, prompt: prompt),
                  bleManager.connectedDeviceID == requestedDeviceID else { return }
            await runBusy(deviceID: requestedDeviceID) {
                self.setStatus(
                    String(localized: "checking firmware manifest"),
                    for: requestedDeviceID
                )
                _ = try await self.refreshOffer(bleManager)
            }
        }
    }

    func checkForUpdateAutomatically(bleManager: BLEManager) {
        guard !isBusy, let key = context(bleManager), !key.target.isEmpty,
              !key.version.isEmpty, key.build > 0, !key.gitSha.isEmpty,
              key != lastSuccessfulAutomaticCheckDeviceKey else { return }
        Task {
            guard !isBusy, context(bleManager) == key else { return }
            busyDeviceID = key.deviceID
            isBusy = true
            defer {
                isBusy = false
                busyDeviceID = nil
                reconcilePendingUpdate(bleManager: bleManager)
                if context(bleManager) != key {
                    checkForUpdateAutomatically(bleManager: bleManager)
                }
            }
            await runQuietly {
                _ = try await self.refreshOffer(bleManager)
                self.errorMessage = nil
                self.errorDeviceID = nil
                self.lastSuccessfulAutomaticCheckDeviceKey = key
            }
        }
    }

    func installLatest(
        bleManager: BLEManager,
        prompt: NavigationFirmwarePrompt? = nil
    ) {
        if let prompt, !canPerformDeviceAction(for: bleManager, prompt: prompt) {
            return
        }
        // Bind the user's intent before scheduling work or awaiting a download.
        let confirmedManifest = latestManifest
        let confirmedContext = offeredTo
        let confirmedChannel = offeredChannel
        let requestedDeviceID = bleManager.connectedDeviceID
        let requestedEpoch = bleManager.transferConnectionEpoch
        let requestedConnectionReady = bleManager.isNavigationReady
        // Retire an obsolete record first, so it cannot block this
        // install. Every other record keeps its stage untouched here.
        if !isBusy { _ = retireObsoleteRecord(bleManager: bleManager) }
        Task {
            await runBusy(deviceID: requestedDeviceID) {
                guard requestedConnectionReady, let requestedDeviceID else {
                    throw FirmwareUpdateError.deviceNotReady
                }
                self.lastNonNilDeviceID = requestedDeviceID
                self.activeInstallTransaction = ActiveInstallTransaction(
                    deviceID: requestedDeviceID,
                    version: confirmedManifest?.version,
                    build: confirmedManifest?.build
                )
                defer { self.activeInstallTransaction = nil }
                @MainActor func requireRequestedConnection() throws {
                    guard bleManager.isNavigationReady,
                          bleManager.connectedDeviceID == requestedDeviceID,
                          bleManager.transferConnectionEpoch == requestedEpoch else {
                        throw FirmwareUpdateError.deviceNotReady
                    }
                }
                try requireRequestedConnection()
                if let pending = self.loadPendingUpdate(), Self.blocksNewInstall(pending) {
                    if pending.deviceID == nil {
                        throw FirmwareUpdateError.unfinishedUpdateWithoutBicino
                    }
                    if pending.deviceID == requestedDeviceID {
                        // Request new evidence only. Never replay the old operation.
                        self.refreshDeviceFirmwareStatus(bleManager: bleManager)
                        throw FirmwareUpdateError.unfinishedUpdateOnThisBicino
                    }
                    throw FirmwareUpdateError.unfinishedUpdateOnAnotherBicino
                }
                self.setStatus(
                    String(localized: "preparing firmware update"),
                    for: requestedDeviceID
                )
                do {
                    try await self.deviceTransferManager
                        .requireFirmwareMaintenanceEligibility(bleManager: bleManager)
                } catch {
                    self.clearOffer()
                    throw error
                }
                try requireRequestedConnection()
                // DSTS selects the installed layout. Verify Pages again even
                // when the immutable binary URL still works after a rollback.
                let manifest = try await self.refreshOffer(bleManager)
                try requireRequestedConnection()
                guard confirmedContext == self.offeredTo, confirmedManifest == manifest,
                      confirmedChannel == self.offeredChannel else {
                    // The refreshed offer needs its own explicit confirmation.
                    return
                }
                self.activeInstallTransaction = ActiveInstallTransaction(
                    deviceID: requestedDeviceID,
                    version: manifest.version,
                    build: manifest.build
                )
                try self.validateInstall(manifest, bleManager: bleManager)
                try Self.requireImageFits(manifest, capacity: Self.deviceCapacity(bleManager))
                bleManager.beginFirmwareMaintenanceReconnect()
                defer { bleManager.endFirmwareMaintenanceReconnect() }
                self.setStatus(
                    String(localized: "downloading firmware"),
                    for: requestedDeviceID
                )
                self.persistPendingUpdate(manifest: manifest, deviceID: requestedDeviceID,
                                          status: self.statusMessage)
                self.downloadProgress = 0
                self.uploadProgress = 0
                let image = try await self.downloadFirmware(manifest: manifest)
                try requireRequestedConnection()
                self.downloadProgress = 1
                guard self.offeredTo == confirmedContext, self.context(bleManager) == confirmedContext else {
                    throw FirmwareUpdateError.deviceNotReady
                }
                try self.verify(image: image, manifest: manifest)
                self.updatePending(
                    status: String(localized: "firmware image verified"),
                    stage: .imageVerified
                )

                self.setStatus(
                    String(localized: "restarting in firmware maintenance"),
                    for: requestedDeviceID
                )
                _ = try await self.deviceTransferManager.prepareFirmwareMaintenance(
                    bleManager: bleManager,
                    expectedDeviceID: requestedDeviceID,
                    expectedConnectionEpoch: requestedEpoch,
                    progress: { event in
                        // Lease acquisition and cleanup cannot have sent prepare.
                        // Persist remote intent just before the synchronous enqueue.
                        switch event {
                        case .willSend:
                            self.prepareFence = (requestedEpoch, bleManager.deviceTransferStatusRevision)
                            self.updatePending(status: self.statusMessage, stage: .maintenanceRequested)
                        case .notSent:
                            self.clearPendingUpdate()
                        case .rebootPending(let correlation):
                            self.updatePendingMaintenanceCorrelation(correlation)
                        }
                    }
                ) { message in
                    self.setStatus(message, for: requestedDeviceID)
                    self.updatePendingStatus(message)
                }
                self.updatePending(
                    status: String(localized: "firmware maintenance ready"),
                    stage: .maintenanceReady
                )

                var finalized = false
                let transferSession = try await self.deviceTransferManager.enterFirmwareTransfer(
                    bleManager: bleManager
                ) { message in
                    self.setStatus(message, for: requestedDeviceID)
                }
                defer {
                    if !finalized {
                        self.deviceTransferManager.exitFirmwareTransfer(bleManager: bleManager)
                    } else {
                        self.deviceTransferManager.releaseFirmwareAfterReboot(bleManager: bleManager)
                    }
                }

                guard let deviceSession = DeviceTransferPinnedSessionFactory.make(
                    configuration: .ephemeral,
                    baseURL: transferSession.baseURL,
                    certificateSHA256:
                        transferSession.tlsCertificateSHA256
                ) else {
                    throw DeviceTransferSecurityError.secureTransferRequired
                }
                defer { deviceSession.invalidateAndCancel() }

                let transferDeviceID = requestedDeviceID
                let transferEpoch = bleManager.transferConnectionEpoch
                @MainActor func requireTransferOwner() throws {
                    guard bleManager.isNavigationReady,
                          bleManager.connectedDeviceID == transferDeviceID,
                          bleManager.transferConnectionEpoch == transferEpoch,
                          bleManager.deviceTransferGeneration == transferSession.transferGeneration else {
                        throw FirmwareUpdateError.deviceNotReady
                    }
                }
                try requireTransferOwner()
                let client = FirmwareUpdateDeviceClient(
                    baseURL: transferSession.baseURL,
                    sessionToken: transferSession.sessionToken ?? "",
                    session: deviceSession
                )
                self.setStatus(
                    String(localized: "preparing device update"),
                    for: transferDeviceID
                )
                self.updatePendingStatus(self.statusMessage)
                let initialDeviceStatus = try await client.status()
                try requireTransferOwner()
                var operation = initialDeviceStatus.firmwareOperation
                // Reconciling an earlier operation never depends on this image.
                if operation?.protocolVersion == 1,
                   let retained = self.loadRetainedResult(deviceID: transferDeviceID),
                   retained.deviceID == bleManager.connectedDeviceID,
                   operation?.matches(operationID: retained.operationID, image: retained.imageSHA256) == true,
                   ["installed", "failed", "acknowledged"].contains(operation?.result ?? "") {
                    operation = try await client.acknowledge(operationID: retained.operationID!, image: retained.imageSHA256!)
                    try requireTransferOwner()
                }
                // The maintenance owner reports the exact slot `begin` erases.
                try Self.requireImageFits(manifest, capacity: FirmwareSlotLayout.capacity(
                    otaEligible: initialDeviceStatus.otaEligible,
                    maxImageBytes: initialDeviceStatus.maxImageBytes),
                    eligibilityCode: initialDeviceStatus.eligibilityCode)
                if operation?.protocolVersion == 1 {
                    guard let revision = operation?.admissionRevision, let epoch = operation?.admissionEpoch,
                          epoch.count == 32,
                          ["unavailable", "acknowledged"].contains(operation?.result ?? ""),
                          let pending = self.loadPendingUpdate(), let id = pending.operationID else {
                        throw FirmwareUpdateError.serverError(String(localized: "The device has an unresolved firmware operation"))
                    }
                    let begun = try await client.begin(manifest: manifest,
                        allowDowngrade: self.allowDeveloperDowngrade, operationID: id, admissionRevision: revision, admissionEpoch: epoch)
                    try requireTransferOwner()
                    self.deviceStatus = begun
                } else {
                    let begun = try await client.begin(manifest: manifest,
                        allowDowngrade: self.allowDeveloperDowngrade)
                    try requireTransferOwner()
                    self.deviceStatus = begun
                }
                self.setStatus(
                    String(localized: "uploading firmware"),
                    for: transferDeviceID
                )
                self.updatePending(
                    status: self.statusMessage,
                    stage: .uploading
                )
                self.uploadProgress = 0
                let uploaded = try await client.upload(image: image) { progress in
                    guard (try? requireTransferOwner()) != nil else { return }
                    self.uploadProgress = progress
                }
                try requireTransferOwner()
                self.deviceStatus = uploaded
                self.setStatus(
                    String(localized: "finalizing firmware"),
                    for: transferDeviceID
                )
                self.updatePending(
                    status: self.statusMessage,
                    stage: .finalizing,
                    requiresOperationReceipt: operation?.protocolVersion == 1
                )
                // A lost finalize response is unknown: ownership may already
                // have transferred to the device. Never send an exit/cancel.
                finalized = true
                let finalizedStatus = try await client.finalize()
                guard bleManager.connectedDeviceID == nil || bleManager.connectedDeviceID == transferDeviceID else {
                    throw FirmwareUpdateError.postRebootVerificationFailed
                }
                self.deviceStatus = finalizedStatus
                self.setStatus(
                    String(localized: "device rebooting"),
                    for: transferDeviceID
                )
                self.updatePending(
                    status: self.statusMessage,
                    stage: .rebooting
                )
                try await self.waitForPostRebootVerification(
                    bleManager: bleManager, manifest: manifest,
                    deviceID: transferDeviceID, transferEpoch: transferEpoch
                )
                self.reconcileStorageMigrationStatus(bleManager: bleManager)
                self.setStatus(
                    self.storageMigrationNotice == nil
                        ? String(localized: "firmware update installed")
                        : FirmwareStorageMigrationNotice.statusMessage,
                    for: transferDeviceID
                )
                self.clearPendingUpdate()
            }
        }
    }

    func refreshDeviceFirmwareStatus(
        bleManager: BLEManager,
        refreshOfferIfResolved: Bool = false,
        prompt: NavigationFirmwarePrompt? = nil
    ) {
        guard canPerformDeviceAction(for: bleManager, prompt: prompt) else { return }
        let expectedDeviceID = prompt?.deviceID ?? bleManager.connectedDeviceID
        bleManager.requestDeviceTransferStatus()
        Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard self.canPerformDeviceAction(for: bleManager, prompt: prompt) else { return }
            if let expectedDeviceID, bleManager.connectedDeviceID != expectedDeviceID {
                return
            }
            self.reconcileStorageMigrationStatus(bleManager: bleManager)
            self.reconcilePendingUpdate(bleManager: bleManager)
            if refreshOfferIfResolved, self.transactionDisplay(for: bleManager) == nil {
                self.checkForUpdateAutomatically(bleManager: bleManager)
            }
        }
    }

    func selectStorageMigrationDevice(_ deviceID: String?) {
        if offeredTo?.deviceID != deviceID { clearOffer() }
        if let deviceID {
            lastNonNilDeviceID = deviceID
            if errorDeviceID != deviceID {
                errorMessage = nil
                self.errorDeviceID = nil
            }
            if statusDeviceID != deviceID,
               statusDeviceID == nil || activeInstallTransaction?.deviceID != statusDeviceID {
                setStatus("", for: nil)
            }
        }
        if selectedStorageMigrationDeviceID != deviceID {
            isStorageMigrationAlertPresented = false
        }
        selectedStorageMigrationDeviceID = deviceID

        guard let deviceID else {
            storageMigrationNotice = nil
            isStorageMigrationAlertPresented = false
            clearStorageMigrationStatusMessageIfNeeded()
            return
        }
        storageMigrationNotice = loadStorageMigrations()[deviceID]
        if storageMigrationNotice != nil {
            setStatus(FirmwareStorageMigrationNotice.statusMessage, for: deviceID)
        } else {
            clearStorageMigrationStatusMessageIfNeeded()
        }
        if storageMigrationNotice != nil,
           !alertedStorageMigrationDeviceIDs.contains(deviceID) {
            alertedStorageMigrationDeviceIDs.insert(deviceID)
            isStorageMigrationAlertPresented = true
        }
    }

    func reconcileStorageMigrationStatus(bleManager: BLEManager) {
        guard let deviceID = bleManager.connectedDeviceID else { return }
        if selectedStorageMigrationDeviceID != deviceID {
            selectStorageMigrationDevice(deviceID)
        }
        var migrations = loadStorageMigrations()

        if bleManager.deviceStorageBackend == "legacy_spi_migration",
           bleManager.deviceStoragePowerCycleRequired == true {
            let notice = migrations[deviceID] ?? FirmwareStorageMigrationNotice(
                deviceID: deviceID,
                target: bleManager.firmwareTarget,
                version: bleManager.firmwareVersion,
                build: bleManager.firmwareBuild,
                gitSha: bleManager.firmwareGitSha,
                detectedAt: Date()
            )
            migrations[deviceID] = notice
            saveStorageMigrations(migrations)
            storageMigrationNotice = notice
            setStatus(FirmwareStorageMigrationNotice.statusMessage, for: deviceID)
            if !alertedStorageMigrationDeviceIDs.contains(deviceID) {
                alertedStorageMigrationDeviceIDs.insert(deviceID)
                isStorageMigrationAlertPresented = true
            }
            return
        }

        // Missing fields, FFat, an unavailable card, and unknown future
        // backends are not proof that the card completed the migration. Only
        // an explicit native-SDMMC status can clear a persisted warning.
        if bleManager.deviceStorageBackend == "sdmmc",
           bleManager.deviceStoragePowerCycleRequired == false {
            let hadMigration = migrations.removeValue(forKey: deviceID) != nil
            if hadMigration {
                saveStorageMigrations(migrations)
            }
            if storageMigrationNotice?.deviceID == deviceID {
                storageMigrationNotice = nil
                isStorageMigrationAlertPresented = false
            }
            if hadMigration {
                setStatus(FirmwareStorageMigrationNotice.completionStatus, for: deviceID)
            }
            alertedStorageMigrationDeviceIDs.remove(deviceID)
            return
        }

        storageMigrationNotice = migrations[deviceID]
    }

    func dismissStorageMigrationAlert() {
        isStorageMigrationAlertPresented = false
    }

    private func clearStorageMigrationStatusMessageIfNeeded() {
        if statusMessage == FirmwareStorageMigrationNotice.statusMessage ||
            statusMessage == FirmwareStorageMigrationNotice.completionStatus {
            setStatus("", for: nil)
        }
    }

    private func fetchLatestManifest(bleManager: BLEManager) async throws -> FirmwareReleaseManifest {
        guard !bleManager.firmwareTarget.isEmpty else {
            throw FirmwareUpdateError.missingFirmwareTarget
        }
        let target = bleManager.firmwareTarget
        let capacity = Self.deviceCapacity(bleManager)
        let channels = FirmwareSlotLayout.channels(for: capacity)
        guard !channels.isEmpty else {
            throw FirmwareUpdateError.imageExceedsDeviceSlot(
                imageBytes: FirmwareSlotLayout.legacySlotBytes,
                slotBytes: FirmwareSlotLayout.slotBytes(for: capacity))
        }
        // Prefer the largest channel the installed slot accepts. A smaller
        // channel's images fit too, so it is the fallback only while a larger
        // channel is not published; every other failure is reported.
        var manifest: FirmwareReleaseManifest?
        for channel in channels {
            do {
                manifest = try await fetchManifest(target: target, channel: channel)
                break
            } catch FirmwareUpdateError.notPublished where channel != channels.last {
                continue
            }
        }
        guard let manifest else {
            throw FirmwareUpdateError.notPublished
        }
        await refreshLayoutMigrationNotice(target: target, capacity: capacity,
                                           compatible: manifest)
        return manifest
    }

    private func fetchManifest(target: String,
                               channel: FirmwareOTAChannel) async throws -> FirmwareReleaseManifest {
        guard var manifestURL = URL(string: manifestBaseURLString) else {
            throw FirmwareUpdateError.invalidManifest
        }
        manifestURL.appendPathComponent(target)
        if let component = channel.pathComponent {
            manifestURL.appendPathComponent(component)
        }
        manifestURL.appendPathComponent("manifest.json")
        lastManifestURLString = manifestURL.absoluteString
        let data = try await FirmwareDownload.read(manifestURL, session: session,
                                                  maximumBytes: FirmwareDownload.maximumManifestBytes)
        let manifest = try JSONDecoder().decode(FirmwareReleaseManifest.self, from: data)
        guard manifest.isSupportedByApp else {
            throw FirmwareUpdateError.unsupportedUpdaterProtocol
        }
        guard manifest.target == target else {
            throw FirmwareUpdateError.targetMismatch
        }
        guard !manifest.version.isEmpty,
              FirmwareSourceIdentity.fullSHA(manifest.gitSha, target: manifest.target,
                                              version: manifest.version, build: manifest.build) != nil,
              manifest.size > 0,
              manifest.size <= channel.slotBytes - FirmwareSlotLayout.applicationReserveBytes,
              !manifest.sha256.isEmpty,
              manifest.signature?.isEmpty == false else {
            throw FirmwareUpdateError.invalidManifest
        }
        guard verifySignature(manifest) else {
            throw FirmwareUpdateError.invalidManifestSignature
        }
        return manifest
    }

    private func verifySignature(_ manifest: FirmwareReleaseManifest) -> Bool {
#if HOST_TESTING
        if let publicKey = manifestPublicKeyForTesting {
            return FirmwareManifestSignatureVerifier.verify(manifest, publicKeyBase64: publicKey)
        }
#endif
        return FirmwareManifestSignatureVerifier.verify(manifest)
    }

    /// A device whose slots are smaller than the newest channel stays on its
    /// compatible channel; tell the owner why instead of stranding it silently.
    private func refreshLayoutMigrationNotice(target: String,
                                              capacity: FirmwareSlotCapacity,
                                              compatible: FirmwareReleaseManifest) async {
        guard let newest = FirmwareSlotLayout.channels.first,
              case .slot(let slotBytes) = capacity,
              slotBytes < newest.slotBytes else {
            layoutMigrationNotice = nil
            return
        }
        let compatibleURL = lastManifestURLString
        defer { lastManifestURLString = compatibleURL }
        guard let candidate = try? await fetchManifest(target: target, channel: newest),
              candidate.build > compatible.build,
              !FirmwareSlotLayout.fits(imageBytes: candidate.size, capacity: capacity) else {
            layoutMigrationNotice = nil
            return
        }
        layoutMigrationNotice = FirmwareLayoutMigrationNotice(
            version: candidate.version, build: candidate.build)
    }

    static func deviceCapacity(_ bleManager: BLEManager) -> FirmwareSlotCapacity {
        FirmwareSlotLayout.capacity(otaEligible: bleManager.firmwareOTAEligible,
                                    maxImageBytes: bleManager.firmwareMaximumImageBytes)
    }

    static func requireImageFits(_ manifest: FirmwareReleaseManifest,
                                 capacity: FirmwareSlotCapacity,
                                 eligibilityCode: String? = nil) throws {
        // Ineligibility is not a slot-size problem; never ask for a migration.
        if capacity == .ineligible {
            throw FirmwareUpdateError.otaIneligible(
                eligibilityCode ?? "inactive_ota_partition_missing")
        }
        guard FirmwareSlotLayout.fits(imageBytes: manifest.size, capacity: capacity) else {
            if manifest.size <= FirmwareSlotLayout.currentSlotBytes
                - FirmwareSlotLayout.applicationReserveBytes {
                throw FirmwareUpdateError.layoutMigrationRequired(
                    version: manifest.version, build: manifest.build)
            }
            throw FirmwareUpdateError.imageExceedsDeviceSlot(
                imageBytes: manifest.size,
                slotBytes: FirmwareSlotLayout.slotBytes(for: capacity))
        }
    }

    private func validateInstall(_ manifest: FirmwareReleaseManifest, bleManager: BLEManager) throws {
        guard manifest.target == bleManager.firmwareTarget else {
            throw FirmwareUpdateError.targetMismatch
        }
        if isCurrentFirmware(manifest, bleManager: bleManager) {
            throw FirmwareUpdateError.updateNotAvailable
        }
        if manifest.build <= bleManager.firmwareBuild && !allowDeveloperDowngrade {
            throw FirmwareUpdateError.updateNotAvailable
        }
    }

    func isUpdateAllowed(_ manifest: FirmwareReleaseManifest, bleManager: BLEManager) -> Bool {
        guard manifest.target == bleManager.firmwareTarget,
              !isCurrentFirmware(manifest, bleManager: bleManager),
              FirmwareSlotLayout.fits(imageBytes: manifest.size,
                                      capacity: Self.deviceCapacity(bleManager)) else {
            return false
        }
        return manifest.build > bleManager.firmwareBuild || allowDeveloperDowngrade
    }

    func isNewerUpdateAvailable(_ manifest: FirmwareReleaseManifest, bleManager: BLEManager) -> Bool {
        manifest.target == bleManager.firmwareTarget &&
        manifest.build > bleManager.firmwareBuild
    }

    func availabilityMessage(for manifest: FirmwareReleaseManifest, bleManager: BLEManager) -> String {
        guard manifest.target == bleManager.firmwareTarget else {
            return String(localized: "firmware target mismatch")
        }
        if isCurrentFirmware(manifest, bleManager: bleManager) {
            return String(localized: "firmware is current")
        }
        if manifest.build > bleManager.firmwareBuild {
            return String(localized: "firmware update available")
        }
        if allowDeveloperDowngrade {
            return String(localized: "developer firmware install available")
        }
        return String(localized: "No newer firmware is available")
    }

    private func isCurrentFirmware(_ manifest: FirmwareReleaseManifest, bleManager: BLEManager) -> Bool {
        matchesRelease(bleManager, target: manifest.target, version: manifest.version,
                       build: manifest.build, sha: manifest.gitSha, confirmingOTA: false)
    }

    // A matching source commit alone cannot distinguish production from
    // personal or USB validation builds. Only pre-94 records may omit fields.
    private func matchesRelease(_ ble: BLEManager, target: String, version: String,
                                build: Int, sha: String, confirmingOTA: Bool) -> Bool {
        guard target == ble.firmwareTarget, version == ble.firmwareVersion,
              build == ble.firmwareBuild,
              FirmwareSourceIdentity.fullSHA(sha, target: target, version: version, build: build)
                == ble.firmwareGitSha,
              ble.firmwareBuildProfile == target + "_PRODUCTION" ||
                (ble.firmwareBuildProfile == nil && build <= 93) else { return false }
        if confirmingOTA && !Self.isBoardIdle(ble) { return false }
        switch ble.firmwareOTAState {
        case "valid": return true
        case "untracked", "undefined": return !confirmingOTA
        case nil: return build <= 93
        default: return false
        }
    }

    private func downloadFirmware(manifest: FirmwareReleaseManifest) async throws -> Data {
        try await FirmwareDownload.read(manifest.url, session: session,
                                        maximumBytes: manifest.size,
                                        expectedSHA256: manifest.sha256)
    }

    private func verify(image: Data, manifest: FirmwareReleaseManifest) throws {
        guard image.count == manifest.size else {
            throw FirmwareUpdateError.downloadSizeMismatch
        }
        guard Self.sha256Hex(image) == manifest.sha256.lowercased() else {
            throw FirmwareUpdateError.downloadHashMismatch
        }
    }

    private func waitForPostRebootVerification(
        bleManager: BLEManager, manifest: FirmwareReleaseManifest,
        deviceID: String, transferEpoch: UInt64
    ) async throws {
        // The board may have already rebooted while finalize() was in flight.
        var probe = FirmwareReconnectProbe(deviceID: deviceID, originalEpoch: transferEpoch)
        for attempt in 0..<90 {
            if bleManager.isNavigationReady {
                guard bleManager.connectedDeviceID == deviceID else {
                    throw FirmwareUpdateError.postRebootVerificationFailed
                }
                probe.request(on: bleManager, maintenance: false)
                try await Task.sleep(nanoseconds: 500_000_000)
                if probe.hasFreshStatus(on: bleManager),
                   isDeviceRunning(manifest, bleManager: bleManager) {
                    return
                }
            } else {
                if attempt % 4 == 0 {
                    bleManager.reconnectToLastDevice()
                }
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw FirmwareUpdateError.postRebootVerificationFailed
    }

    func reconcilePendingUpdate(bleManager: BLEManager) {
        guard !isBusy, let pending = loadPendingUpdate(), Self.blocksNewInstall(pending) else { return }
        if pending.isLocalPreparation {
            // No maintenance command was attempted at these durable stages.
            // Relaunch may discard the interrupted local download on any bike.
            setStatus(String(localized: "firmware update cancelled"), for: pending.deviceID)
            clearPendingUpdate()
            return
        }
        if retireObsoleteRecord(bleManager: bleManager) { return }
        if let expectedDeviceID = pending.deviceID,
           bleManager.connectedDeviceID != expectedDeviceID {
            if statusDeviceID == nil || statusDeviceID == expectedDeviceID {
                setStatus(
                    String(localized: "firmware update status unresolved"),
                    for: expectedDeviceID
                )
            }
            return
        }
        guard bleManager.isNavigationReady else { return }
        let pendingOwnerDeviceID = pending.deviceID ?? bleManager.connectedDeviceID
        if pending.requiresOperationReceipt == true {
            guard let result = bleManager.firmwareOperation,
                  result.matches(operationID: pending.operationID, image: pending.imageSHA256) else {
                recordPendingStatus(
                    String(localized: "firmware update status unresolved"),
                    for: pending,
                    bleManager: bleManager
                )
                return
            }
            if result.result == "failed" {
                setStatus(
                    String(localized: "firmware update failed or rolled back"),
                    for: pendingOwnerDeviceID
                )
                updatePending(status: statusMessage, stage: .failed)
                retainResultForAcknowledgement()
                return
            }
            guard result.result == "installed" else {
                recordPendingStatus(
                    String(localized: "firmware update awaiting completion"),
                    for: pending,
                    bleManager: bleManager
                )
                return
            }
        }
        // Older clients flattened pre-send errors to unresolved. Those
        // operation-bound records always saved correlation before begin.
        let prepareOnly = pending.transactionStage == .maintenanceRequested ||
            (pending.transactionStage == .unresolved && pending.operationID != nil &&
             pending.imageSHA256 != nil && pending.maintenanceCorrelation == nil &&
             pending.requiresOperationReceipt != true)
        let idle = Self.isBoardIdle(bleManager) && bleManager.firmwareTarget == pending.target
        if prepareOnly {
            if bleManager.firmwareMaintenanceActive, let correlation = pending.maintenanceCorrelation,
               correlation == bleManager.firmwareMaintenanceCorrelation {
                recordPendingStatus(
                    String(localized: "firmware update awaiting completion"),
                    for: pending,
                    bleManager: bleManager
                )
                return
            }
            guard idle, pending.deviceID != nil, pending.requiresOperationReceipt != true,
                  bleManager.deviceTransferStatusRevision > 0,
                  prepareFence?.epoch != bleManager.transferConnectionEpoch ||
                    prepareFence?.revision != bleManager.deviceTransferStatusRevision else {
                recordPendingStatus(
                    String(localized: "firmware update status unresolved"),
                    for: pending,
                    bleManager: bleManager
                )
                return
            }
            setStatus(String(localized: "firmware update cancelled"), for: pendingOwnerDeviceID)
            updatePending(status: statusMessage, stage: .cancelled)
        } else if pending.transactionStage != .maintenanceReady, pending.transactionStage != .uploading,
                  matchesRelease(bleManager, target: pending.target, version: pending.version,
                                 build: pending.build, sha: pending.gitSha, confirmingOTA: true) {
            setStatus(
                storageMigrationNotice == nil
                    ? String(localized: "firmware update installed")
                    : FirmwareStorageMigrationNotice.statusMessage,
                for: pendingOwnerDeviceID
            )
            clearPendingUpdate()
        } else if bleManager.firmwareMaintenanceActive {
            if let correlation = pending.maintenanceCorrelation,
               correlation == bleManager.firmwareMaintenanceCorrelation {
                recordPendingStatus(
                    String(localized: "firmware update awaiting completion"),
                    for: pending,
                    bleManager: bleManager
                )
            } else {
                recordPendingStatus(
                    String(localized: "firmware update status unresolved"),
                    for: pending,
                    bleManager: bleManager
                )
            }
        } else if idle, let error = bleManager.firmwareUpdateLastError {
            setStatus(
                String(localized: "firmware update failed: \(error)"),
                for: pendingOwnerDeviceID
            )
            updatePending(status: statusMessage, stage: .failed)
            retainResultForAcknowledgement()
        } else if idle, pending.maintenanceCorrelation != nil {
            switch pending.transactionStage {
            case .rebooting where bleManager.firmwareBuild > 0 && bleManager.firmwareBuild < pending.build:
                setStatus(
                    String(localized: "firmware update rolled back"),
                    for: pendingOwnerDeviceID
                )
                updatePending(status: statusMessage, stage: .rolledBack)
            case .maintenanceReady, .uploading:
                setStatus(
                    String(localized: "firmware update cancelled"),
                    for: pendingOwnerDeviceID
                )
                updatePending(status: statusMessage, stage: .cancelled)
            default:
                // A lost finalize response does not prove boot selection.
                // Leave a matching trial pending until its result is known.
                if bleManager.firmwareBuild == pending.build,
                   bleManager.firmwareBuildProfile == pending.target + "_PRODUCTION",
                   !["valid", "untracked", "undefined"].contains(bleManager.firmwareOTAState ?? "") {
                    recordPendingStatus(
                        String(localized: "firmware update status unresolved"),
                        for: pending,
                        bleManager: bleManager
                    )
                    return
                }
                setStatus(
                    String(localized: "firmware update failed or rolled back"),
                    for: pendingOwnerDeviceID
                )
                updatePending(status: statusMessage, stage: .failed)
            }
            retainResultForAcknowledgement()
        } else {
            recordPendingStatus(
                String(localized: "firmware update status unresolved"),
                for: pending,
                bleManager: bleManager
            )
        }
    }

    nonisolated static func blocksNewInstall(_ pending: PendingFirmwareUpdate) -> Bool {
        switch pending.transactionStage {
        case .cancelled, .failed, .rolledBack:
            return false
        default:
            return true
        }
    }

    /// The connected board is running normally, with no maintenance in
    /// progress: no firmware operation can be under way on it.
    static func isBoardIdle(_ bleManager: BLEManager) -> Bool {
        bleManager.isNavigationReady &&
            bleManager.firmwareBootNormalReady &&
            !bleManager.firmwareBootMaintenance &&
            !bleManager.firmwareMaintenanceActive &&
            bleManager.firmwareMaintenanceStage == "normal" &&
            bleManager.deviceTransferMode.isEmpty
    }

    /// A blocking record is obsolete when the idle connected board runs a
    /// strictly newer build of the record's target: the update is over, or was
    /// overtaken (for example by a USB recovery), and reconciliation can never
    /// match it again. It must be the connected board's own record, or one
    /// written before records named their board. Correlation-bearing records
    /// resolve through their own rollback path; an unbound receipt has no
    /// device under which its result could stay retained.
    static func isObsoleteRecord(_ pending: PendingFirmwareUpdate,
                                 bleManager: BLEManager) -> Bool {
        let ownedHere: Bool
        if let deviceID = pending.deviceID {
            ownedHere = deviceID == bleManager.connectedDeviceID
        } else {
            ownedHere = pending.requiresOperationReceipt != true
        }
        return ownedHere &&
            pending.maintenanceCorrelation == nil &&
            !pending.isLocalPreparation &&
            blocksNewInstall(pending) &&
            isBoardIdle(bleManager) &&
            !bleManager.firmwareTarget.isEmpty &&
            bleManager.firmwareTarget == pending.target &&
            bleManager.firmwareBuild > pending.build
    }

    private func retireObsoleteRecord(bleManager: BLEManager) -> Bool {
        guard let pending = loadPendingUpdate(),
              Self.isObsoleteRecord(pending, bleManager: bleManager) else { return false }
        print("Firmware pending update retired: record for \(pending.target) " +
              "\(pending.version) (\(pending.build)) device=\(pending.deviceID ?? "none") " +
              "superseded by running build \(bleManager.firmwareBuild)")
        setStatus(
            String(localized: "earlier unfinished firmware update cleared"),
            for: bleManager.connectedDeviceID
        )
        clearPendingUpdate()
        return true
    }

    /// The rider may drop a blocking record that does not belong to the
    /// connected board: one for another Bicino, or one with no board at all.
    /// A record for the connected board stays with its device reconciliation.
    /// The connected board must be idle, and an unbound record must not carry
    /// operation evidence that could describe work on this very board.
    func canForgetPendingUpdate(
        bleManager: BLEManager,
        prompt: NavigationFirmwarePrompt? = nil
    ) -> Bool {
        if let prompt,
           !prompt.isConnected(
               to: bleManager.connectedDeviceID,
               ready: bleManager.isNavigationReady
           ) {
            return false
        }
        guard !isBusy,
              let connectedDeviceID = bleManager.connectedDeviceID,
              Self.isBoardIdle(bleManager),
              let pending = loadPendingUpdate(),
              !pending.isLocalPreparation,
              Self.blocksNewInstall(pending) else { return false }
        guard let deviceID = pending.deviceID else {
            return pending.requiresOperationReceipt != true &&
                pending.maintenanceCorrelation == nil
        }
        return deviceID != connectedDeviceID
    }

    func forgetPendingUpdate(
        bleManager: BLEManager,
        prompt: NavigationFirmwarePrompt? = nil
    ) {
        guard canForgetPendingUpdate(bleManager: bleManager, prompt: prompt),
              let pending = loadPendingUpdate() else { return }
        print("Firmware pending update forgotten by rider: \(pending.target) " +
              "\(pending.version) (\(pending.build)) device=\(pending.deviceID ?? "none") " +
              "stage=\(pending.transactionStage?.rawValue ?? "none")")
        // Receipt-bearing results stay retained per device for acknowledgement.
        clearPendingUpdate()
        errorMessage = nil
        errorDeviceID = nil
        setStatus(
            String(localized: "unfinished firmware update forgotten"),
            for: bleManager.connectedDeviceID
        )
    }

    private func isDeviceRunning(_ manifest: FirmwareReleaseManifest,
                                 bleManager: BLEManager) -> Bool {
        guard let pending = loadPendingUpdate(),
              pending.deviceID == bleManager.connectedDeviceID,
              bleManager.isNavigationReady else { return false }
        if pending.requiresOperationReceipt == true {
            guard let receipt = bleManager.firmwareOperation,
                  receipt.matches(operationID: pending.operationID, image: pending.imageSHA256),
                  receipt.result == "installed" else { return false }
        }
        return matchesRelease(bleManager, target: manifest.target, version: manifest.version,
                              build: manifest.build, sha: manifest.gitSha, confirmingOTA: true)
    }

    private func persistPendingUpdate(manifest: FirmwareReleaseManifest, deviceID: String, status: String) {
        let pending = PendingFirmwareUpdate(target: manifest.target,
                                            version: manifest.version,
                                            build: manifest.build,
                                            gitSha: FirmwareSourceIdentity.fullSHA(
                                                manifest.gitSha, target: manifest.target,
                                                version: manifest.version, build: manifest.build) ?? manifest.gitSha,
                                            startedAt: Date(),
                                            status: status,
                                            deviceID: deviceID,
                                            maintenanceCorrelation: nil,
                                            transactionStage: .downloading,
                                            operationID: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                                            imageSHA256: manifest.sha256.lowercased())
        savePendingUpdate(pending)
    }

    private func updatePendingMaintenanceCorrelation(_ correlation: UInt32) {
        guard var pending = loadPendingUpdate() else { return }
        pending.maintenanceCorrelation = correlation
        savePendingUpdate(pending)
    }

    private func updatePending(
        status: String,
        stage: FirmwareUpdateTransactionStage,
        requiresOperationReceipt: Bool? = nil
    ) {
        guard var pending = loadPendingUpdate() else { return }
        // The device can first persist a receipt at finalize. Save both
        // together so interrupted uploads never wait for an impossible receipt.
        if let requiresOperationReceipt { pending.requiresOperationReceipt = requiresOperationReceipt }
        pending.status = status
        pending.transactionStage = stage
        savePendingUpdate(pending)
    }

    private func updatePendingStatus(_ status: String) {
        guard var pending = loadPendingUpdate() else { return }
        pending.status = status
        savePendingUpdate(pending)
    }

    private func loadPendingUpdate() -> PendingFirmwareUpdate? {
        guard let data = defaults.data(forKey: Defaults.pendingUpdateKey) else {
            return nil
        }
        return try? JSONDecoder().decode(PendingFirmwareUpdate.self, from: data)
    }

    private func savePendingUpdate(_ pending: PendingFirmwareUpdate) {
        if let data = try? JSONEncoder().encode(pending) {
            defaults.set(data, forKey: Defaults.pendingUpdateKey)
        }
        pendingUpdate = pending
        reconciledPendingStatus = nil
    }

    private func retainResultForAcknowledgement() {
        guard let pending = loadPendingUpdate(), pending.requiresOperationReceipt == true,
              let deviceID = pending.deviceID else { return }
        var retained = loadRetainedResults()
        retained[deviceID] = pending
        guard let data = try? JSONEncoder().encode(retained) else { return }
        defaults.set(data, forKey: Defaults.acknowledgedResultKey)
    }

    private func loadRetainedResults() -> [String: PendingFirmwareUpdate] {
        guard let data = defaults.data(forKey: Defaults.acknowledgedResultKey) else { return [:] }
        return (try? JSONDecoder().decode([String: PendingFirmwareUpdate].self, from: data)) ?? [:]
    }

    private func loadRetainedResult(deviceID: String?) -> PendingFirmwareUpdate? {
        guard let deviceID else { return nil }
        return loadRetainedResults()[deviceID]
    }

    private func clearPendingUpdate() {
        retainResultForAcknowledgement()
        defaults.removeObject(forKey: Defaults.pendingUpdateKey)
        pendingUpdate = nil
        reconciledPendingStatus = nil
    }

    private func loadStorageMigrations() ->
        [String: FirmwareStorageMigrationNotice] {
        guard let data = defaults.data(forKey: Defaults.storageMigrationsKey),
              let migrations = try? JSONDecoder().decode(
                  [String: FirmwareStorageMigrationNotice].self,
                  from: data
              ) else {
            return [:]
        }
        return migrations
    }

    private func saveStorageMigrations(
        _ migrations: [String: FirmwareStorageMigrationNotice]
    ) {
        if migrations.isEmpty {
            defaults.removeObject(forKey: Defaults.storageMigrationsKey)
        } else if let data = try? JSONEncoder().encode(migrations) {
            defaults.set(data, forKey: Defaults.storageMigrationsKey)
        }
    }

    private func runBusy(
        deviceID: String? = nil,
        _ operation: @MainActor @escaping () async throws -> Void
    ) async {
        guard !isBusy else { return }
        let priorOperationID = loadPendingUpdate()?.operationID
        busyDeviceID = deviceID
        isBusy = true
        defer {
            isBusy = false
            busyDeviceID = nil
        }
        errorMessage = nil
        errorDeviceID = nil
        do {
            try await operation()
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            errorDeviceID = deviceID
            setStatus(
                errorMessage ?? String(localized: "firmware update failed"),
                for: deviceID
            )
            if (error as? FirmwareUpdateError)?.isPendingRecordBlock == true {
                // Refused before this attempt began: show why and leave the
                // earlier record exactly as it was.
            } else if let pending = loadPendingUpdate(), pending.operationID != priorOperationID {
                if pending.isLocalPreparation {
                    clearPendingUpdate()
                    if error is CancellationError {
                        errorMessage = nil
                        errorDeviceID = nil
                        setStatus(
                            String(localized: "firmware update cancelled"),
                            for: deviceID
                        )
                    }
                } else {
                    switch pending.transactionStage {
                    case .maintenanceRequested, .maintenanceReady, .uploading, .finalizing, .rebooting, .unresolved:
                        errorMessage = nil
                        errorDeviceID = nil
                        setStatus(
                            String(localized: "firmware update status unresolved"),
                            for: deviceID
                        )
                        updatePendingStatus(statusMessage)
                    default:
                        if error is CancellationError {
                            errorMessage = nil
                            errorDeviceID = nil
                            setStatus(
                                String(localized: "firmware update cancelled"),
                                for: deviceID
                            )
                        }
                        updatePending(
                            status: statusMessage,
                            stage: error is CancellationError ? .cancelled : .failed
                        )
                    }
                }
            }
        }
    }

    private func runQuietly(_ operation: @MainActor @escaping () async throws -> Void) async {
        do {
            try await operation()
        } catch {
            print("Firmware auto-check failed: \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
        }
    }

    private static func validateHTTP(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw FirmwareUpdateError.serverError(String(localized: "Firmware server request failed"))
        }
    }

    nonisolated static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

#if HOST_TESTING
    /// Host tests sign fixtures with their own P-256 key; app builds always
    /// verify against the release key.
    var manifestPublicKeyForTesting: String?

    func fetchLatestManifestForTesting(bleManager: BLEManager) async throws -> FirmwareReleaseManifest {
        try await fetchLatestManifest(bleManager: bleManager)
    }
#endif
}

extension NavigationFirmwarePrompt {
    @MainActor
    func reviewUpdate(on device: BLEManager, using manager: FirmwareUpdateManager) -> Bool {
        guard device.navigationRequiresFirmwareUpdate,
              isConnected(to: device.connectedDeviceID, ready: device.isNavigationReady)
        else { return false }
        let presentation = manager.sectionPresentation(for: device, prompt: self)
        if !manager.isBusy,
           presentation.storageMigrationNotice == nil,
           presentation.layoutMigrationNotice == nil,
           case .checkFallback = presentation.primaryContent {
            manager.checkForUpdate(bleManager: device, prompt: self)
        }
        return true
    }
}

struct FirmwareUpdateDeviceClient {
    let baseURL: URL
    let sessionToken: String
    let session: URLSession

    func status() async throws -> FirmwareDeviceStatus {
        try await request(path: "firmware-update/status", method: "GET", body: nil)
    }

    func acknowledge(operationID: String, image: String) async throws -> FirmwareOperationReceipt {
        let body = try JSONSerialization.data(withJSONObject: ["operationId": operationID, "imageSha256": image])
        return try await request(path: "firmware-update/operation/acknowledge", method: "POST", body: body, contentType: "application/json")
    }

    func begin(manifest: FirmwareReleaseManifest,
               allowDowngrade: Bool, operationID: String? = nil,
               admissionRevision: UInt32? = nil, admissionEpoch: String? = nil) async throws -> FirmwareDeviceStatus {
        var body: [String: Any] = [
            "schemaVersion": manifest.schemaVersion,
            "version": manifest.version,
            "build": manifest.build,
            "target": manifest.target,
            "gitSha": manifest.gitSha,
            "size": manifest.size,
            "sha256": manifest.sha256,
            "minUpdaterProtocol": manifest.minUpdaterProtocol,
            "manifestSignature": manifest.signature ?? "",
            "releaseUrl": manifest.url.absoluteString,
            "allowDowngrade": allowDowngrade
        ]
        if let reader = manifest.mapMetadataReaderVersion {
            body["mapMetadataReaderVersion"] = reader
        }
        if let signature = manifest.mapMetadataReaderSignature {
            body["mapMetadataReaderSignature"] = signature
        }
        if let operationID, let admissionRevision, let admissionEpoch {
            body["operationId"] = operationID
            body["admissionRevision"] = admissionRevision
            body["admissionEpoch"] = admissionEpoch
        }
        let data = try JSONSerialization.data(withJSONObject: body)
        return try await request(path: "firmware-update/begin",
                                 method: "POST",
                                 body: data,
                                 contentType: "application/json")
    }

    @MainActor
    func upload(image: Data,
                progress: @escaping @MainActor (Double) -> Void) async throws -> FirmwareDeviceStatus {
        progress(0)
        let status: FirmwareDeviceStatus = try await request(path: "firmware-update/image",
                                                             method: "PUT",
                                                             body: image,
                                                             contentType: "application/octet-stream")
        progress(1)
        return status
    }

    func finalize() async throws -> FirmwareDeviceStatus {
        try await request(path: "firmware-update/finalize",
                          method: "POST",
                          body: Data(),
                          contentType: "application/json")
    }

    private func request<T: Decodable>(path: String,
                                       method: String,
                                       body: Data?,
                                       contentType: String? = nil) async throws -> T {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 60
        request.setValue(sessionToken, forHTTPHeaderField: "X-BikeComputer-Transfer-Token")
        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.upload(for: request, from: body ?? Data())
        guard let http = response as? HTTPURLResponse else {
            throw FirmwareUpdateError.serverError(String(localized: "Device did not return HTTP"))
        }
        guard (200..<300).contains(http.statusCode) else {
            if let message = Self.errorMessage(from: data) {
                throw FirmwareUpdateError.serverError(message)
            }
            throw FirmwareUpdateError.serverError(String(localized: "Device firmware request failed"))
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func errorMessage(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = object["error"] as? [String: Any] else {
            return nil
        }
        let code = error["code"] as? String ?? "error"
        let message = error["message"] as? String ?? ""
        return message.isEmpty ? code : "\(code): \(message)"
    }
}
