//
//  OfflineMapPlatform.swift
//  BikeComputer
//
//  Backend models for offline map cut-outs.
//

import CoreLocation
import CryptoKit
import Foundation

nonisolated struct MapStreamAppBuildIdentity: Codable, Equatable {
    let schemaVersion: Int
    let build: String
    let gitSha: String
    let componentSha256: String

    var isReleaseGrade: Bool {
        schemaVersion == 1 &&
            build.range(
                of: "^[0-9]{1,18}(?:\\.[0-9]{1,18}){0,2}$",
                options: .regularExpression
            ) != nil &&
            gitSha.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil &&
            componentSha256.range(
                of: "^[0-9a-f]{64}$",
                options: .regularExpression
            ) != nil
    }

    static var current: MapStreamAppBuildIdentity? {
        guard let url = Bundle.main.url(
            forResource: "MapStreamBuildIdentity",
            withExtension: "json"
        ), let data = try? Data(contentsOf: url),
           let identity = try? JSONDecoder().decode(Self.self, from: data),
           identity.isReleaseGrade else {
            return nil
        }
        return identity
    }
}

struct OfflineMapBounds: Codable, Equatable {
    let minLon: Double
    let minLat: Double
    let maxLon: Double
    let maxLat: Double

    init(minLon: Double, minLat: Double, maxLon: Double, maxLat: Double) {
        self.minLon = minLon
        self.minLat = minLat
        self.maxLon = maxLon
        self.maxLat = maxLat
    }

    init(center: CLLocationCoordinate2D, sideLengthKm: Double) {
        let halfSideKm = max(sideLengthKm, 0.1) / 2
        let latDelta = halfSideKm / 111.32
        let lonScale = max(cos(center.latitude * .pi / 180), 0.01)
        let lonDelta = halfSideKm / (111.32 * lonScale)
        self.init(
            minLon: max(center.longitude - lonDelta, -180),
            minLat: max(center.latitude - latDelta, -85.05112878),
            maxLon: min(center.longitude + lonDelta, 180),
            maxLat: min(center.latitude + latDelta, 85.05112878)
        )
    }

    var apiArray: [Double] {
        [minLon, minLat, maxLon, maxLat]
    }
}

struct OfflineMapJobRequest: Encodable, Equatable {
    struct RendererTarget: Encodable, Equatable {
        let renderer: String
        let rendererFormatVersion: Int
        let firmwareVersion: String?
        var terrainProfileVersion: Int? = nil
        var requestedFeatures: [String]? = nil
    }

    struct LabelProfile: Encodable, Equatable {
        let profileVersion: Int
        let preferredLanguages: [String]
        let internationalFallback: String
    }

    let mode: String
    let bbox: [Double]?
    let geometry: GeoJSONGeometry?
    let route: GeoJSONGeometry?
    let corridorWidthM: Double?
    let clientInstallationId: String?
    let clientRequestId: String?
    let installOnDevice: Bool?
    private(set) var target: RendererTarget?
    let labels: LabelProfile?

    /// The server stores up to three preferred spellings in priority order.
    /// Each map keeps its own language list until the rider rebuilds it.
    static func labelProfile(
        for deviceLanguage: RideBLEDeviceLanguageV1?,
        phoneLanguages: [String] = Locale.preferredLanguages
    ) -> LabelProfile {
        var languages: [String] = []
        for raw in phoneLanguages {
            let tag = raw.replacingOccurrences(of: "_", with: "-")
            guard tag.range(of: #"^[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8}){0,3}\z"#,
                            options: .regularExpression) != nil else { continue }
            let normalized = tag.split(separator: "-").enumerated().map { index, part -> String in
                if index == 0 { return part.lowercased() }
                if part.count == 4 && part.allSatisfy(\.isLetter) {
                    return part.prefix(1).uppercased() + part.dropFirst().lowercased()
                }
                if part.count == 2 && part.allSatisfy(\.isLetter) { return part.uppercased() }
                return part.lowercased()
            }.joined(separator: "-")
            if !languages.contains(normalized) { languages.append(normalized) }
        }

        if let deviceLanguage {
            // The extractor checks the exact tag, then the base language.
            // Keep a matching region for Latin languages. Use the explicit
            // Chinese script so zh-Hant-TW cannot skip name:zh-Hant.
            let preferred: String
            switch deviceLanguage {
            case .zhHans, .zhHant:
                preferred = deviceLanguage.code
            default:
                preferred = languages.first {
                    RideBLEDeviceLanguageV1(localization: $0) == deviceLanguage
                } ?? deviceLanguage.code
            }
            languages.removeAll { $0 == preferred }
            languages.insert(preferred, at: 0)
        }
        return LabelProfile(
            profileVersion: 1,
            preferredLanguages: languages.isEmpty ? ["en"] : Array(languages.prefix(3)),
            internationalFallback: "en"
        )
    }

    private static var defaultLabelProfile: LabelProfile {
        labelProfile(for: nil)
    }

    // Renderer target 3 remains the standard new-map format. The development
    // topography canary explicitly requests target 4; older targets remain
    // supported only for transferring already-saved legacy artifacts.
    private static var targetThree: RendererTarget {
        RendererTarget(
            renderer: "esp32-fmb",
            rendererFormatVersion: 3,
            firmwareVersion: nil
        )
    }

    private static var targetFour: RendererTarget {
        RendererTarget(
            renderer: "esp32-fmb",
            rendererFormatVersion: 4,
            firmwareVersion: nil
        )
    }

    func withTopography(_ enabled: Bool, terrain: Bool = false) -> OfflineMapJobRequest {
        OfflineMapJobRequest(
            mode: mode,
            bbox: bbox,
            geometry: geometry,
            route: route,
            corridorWidthM: corridorWidthM,
            clientInstallationId: clientInstallationId,
            clientRequestId: clientRequestId,
            installOnDevice: installOnDevice,
            target: enabled ? RendererTarget(renderer: "esp32-fmb", rendererFormatVersion: 4, firmwareVersion: nil, terrainProfileVersion: terrain ? 1 : nil) : Self.targetThree,
            labels: labels ?? Self.defaultLabelProfile
        )
    }

    func withFineHillshade(_ enabled: Bool) -> Self {
        guard target?.terrainProfileVersion != nil else { return self }
        var request = self
        request.target?.terrainProfileVersion = enabled ? 2 : 1
        return request
    }

    func withMapPois(_ enabled: Bool) -> OfflineMapJobRequest {
        guard enabled else { return self }
        return OfflineMapJobRequest(
            mode: mode, bbox: bbox, geometry: geometry, route: route,
            corridorWidthM: corridorWidthM,
            clientInstallationId: clientInstallationId,
            clientRequestId: clientRequestId, installOnDevice: installOnDevice,
            target: RendererTarget(
                renderer: "esp32-fmb", rendererFormatVersion: 5,
                firmwareVersion: target?.firmwareVersion,
                // Terrain experiments have a separate target-4 contract.
                // Target 5 supports the independent contour layer, not FME.
                terrainProfileVersion: nil,
                requestedFeatures: (["3d-buildings", "map-pois", "street-labels"] +
                    (target?.rendererFormatVersion == 4 ? ["contours"] : [])).sorted()
            ), labels: labels ?? Self.defaultLabelProfile
        )
    }

    static func customBBox(
        _ bounds: OfflineMapBounds,
        labels: LabelProfile = defaultLabelProfile
    ) -> OfflineMapJobRequest {
        OfflineMapJobRequest(
            mode: "custom_bbox",
            bbox: bounds.apiArray,
            geometry: nil,
            route: nil,
            corridorWidthM: nil,
            clientInstallationId: nil,
            clientRequestId: nil,
            installOnDevice: nil,
            target: targetThree,
            labels: labels
        )
    }

    static func customPolygon(ring: [CLLocationCoordinate2D]) -> OfflineMapJobRequest {
        OfflineMapJobRequest(
            mode: "custom_polygon",
            bbox: nil,
            geometry: GeoJSONGeometry.polygon(ring: ring),
            route: nil,
            corridorWidthM: nil,
            clientInstallationId: nil,
            clientRequestId: nil,
            installOnDevice: nil,
            target: targetThree,
            labels: defaultLabelProfile
        )
    }

    static func routeCorridor(route: [CLLocationCoordinate2D], widthMeters: Double) -> OfflineMapJobRequest {
        OfflineMapJobRequest(
            mode: "route_corridor",
            bbox: nil,
            geometry: nil,
            route: GeoJSONGeometry.lineString(route),
            corridorWidthM: widthMeters,
            clientInstallationId: nil,
            clientRequestId: nil,
            installOnDevice: nil,
            target: targetThree,
            labels: defaultLabelProfile
        )
    }

    func identified(
        clientInstallationId: String,
        clientRequestId: String,
        installOnDevice: Bool
    ) -> OfflineMapJobRequest {
        OfflineMapJobRequest(
            mode: mode,
            bbox: bbox,
            geometry: geometry,
            route: route,
            corridorWidthM: corridorWidthM,
            clientInstallationId: clientInstallationId,
            clientRequestId: clientRequestId,
            installOnDevice: installOnDevice,
            target: target,
            labels: labels
        )
    }

    func forDevice(firmwareVersion: String) -> OfflineMapJobRequest {
        OfflineMapJobRequest(
            mode: mode,
            bbox: bbox,
            geometry: geometry,
            route: route,
            corridorWidthM: corridorWidthM,
            clientInstallationId: clientInstallationId,
            clientRequestId: clientRequestId,
            installOnDevice: installOnDevice,
            target: RendererTarget(
                renderer: "esp32-fmb",
                rendererFormatVersion: target?.rendererFormatVersion ?? 3,
                firmwareVersion: firmwareVersion.isEmpty ? nil : firmwareVersion,
                terrainProfileVersion: target?.terrainProfileVersion,
                requestedFeatures: target?.requestedFeatures
            ),
            labels: labels ?? Self.defaultLabelProfile
        )
    }
}

struct GeoJSONGeometry: Codable, Equatable {
    let type: String
    let coordinates: GeoJSONCoordinates

    static func polygon(ring: [CLLocationCoordinate2D]) -> GeoJSONGeometry {
        var closed = ring
        if let first = ring.first, let last = ring.last,
           first.latitude != last.latitude || first.longitude != last.longitude {
            closed.append(first)
        }
        return GeoJSONGeometry(
            type: "Polygon",
            coordinates: .polygon([closed.map { [$0.longitude, $0.latitude] }])
        )
    }

    static func lineString(_ points: [CLLocationCoordinate2D]) -> GeoJSONGeometry {
        GeoJSONGeometry(
            type: "LineString",
            coordinates: .lineString(points.map { [$0.longitude, $0.latitude] })
        )
    }
}

enum GeoJSONCoordinates: Codable, Equatable {
    case lineString([[Double]])
    case polygon([[[Double]]])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let polygon = try? container.decode([[[Double]]].self) {
            self = .polygon(polygon)
            return
        }
        self = .lineString(try container.decode([[Double]].self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .lineString(let points):
            try container.encode(points)
        case .polygon(let rings):
            try container.encode(rings)
        }
    }
}

struct OfflineMapJob: Decodable, Equatable {
    let jobId: String
    let status: String
    let queuePosition: Int?
    let createdAt: String?
    let updatedAt: String?
    let error: String?
    let errorCode: String?
    let attempts: Int?
    let maxAttempts: Int?
    let mapId: String?
    let packPath: String?
    let geometry: OfflineMapJobGeometry?
    let sourceRegion: OfflineMapSourceRegion?
    let progress: OfflineMapJobProgress?
    let buildingProgress: OfflineMapBuildingProgress?
    let clientInstallationId: String?
    let clientRequestId: String?
    let installOnDevice: Bool?
    let artifacts: [OfflineMapArtifact]?
    let userLabel: String?
    let reuseStrategy: String?
    let preparationEstimate: OfflineMapPreparationEstimate?
    let catalogMapEntryId: String?
    let downloadCount: Int?
    let firstDownloadedAt: String?
    let lastDownloadedAt: String?

    var isTerminal: Bool {
        return ["ready", "failed", "expired", "cancelled"].contains(status)
    }

    var queueDescription: String? {
        guard status == "queued" || queuePosition != nil else { return nil }
        guard let queuePosition, queuePosition > 0 else { return String(localized: "Waiting in map queue") }
        return String(localized: "Estimated queue position: \(queuePosition)")
    }

    var mayBeLegacyRetryTransition: Bool {
        guard status == "failed", let attempts, let maxAttempts else { return false }
        return attempts >= 0 && maxAttempts > 0 && attempts < maxAttempts
    }

    /// The error a download that has ended for good is reported with: it
    /// failed, expired or was cancelled. Nil while the download is under way
    /// or ready.
    var endedForGoodError: OfflineMapPlatformError? {
        switch status {
        case "cancelled":
            return .mapJobCancelled
        case "expired":
            return .mapJobExpired
        case "failed":
            return .mapJobFailed(
                code: errorCode,
                message: error ?? String(localized: "Map job ended with status \(status)")
            )
        default:
            return nil
        }
    }
}

nonisolated struct OfflineMapCatalogAttachment: Decodable, Equatable {
    let jobId: String
    let catalogPublicationId: String
    let catalogMapEntryId: String
    let alias: String
    let aliasRevision: Int
}

/// Durable whole-job progress from the chunk coordinator.
///
/// `progress` remains the phase-local detail shown below the overall bar. The
/// coordinator's block receipts are the stable denominator for the overall
/// percentage; chunk counts are supporting diagnostics because chunks can
/// contain different numbers of output blocks.
struct OfflineMapBuildingProgress: Decodable, Equatable {
    let completedBlocks: Int?
    let totalBlocks: Int?
    let readyChunks: Int?
    let totalChunks: Int?
    let activeChunks: Int?
    let indeterminate: Bool?

    var fraction: Double? {
        guard indeterminate != true,
              let completedBlocks,
              let totalBlocks,
              totalBlocks > 0 else {
            return nil
        }
        return min(max(Double(completedBlocks) / Double(totalBlocks), 0), 1)
    }

    var percentage: Int? {
        guard let fraction else { return nil }
        return Int((fraction * 100).rounded())
    }

    var detail: String {
        var parts: [String] = []
        if let completedBlocks, let totalBlocks, totalBlocks > 0 {
            parts.append(String(localized: "\(completedBlocks) of \(totalBlocks) map blocks"))
        }
        if let readyChunks, let totalChunks, totalChunks > 0 {
            parts.append(String(localized: "\(readyChunks) of \(totalChunks) chunks ready"))
        }
        if let activeChunks, activeChunks > 0 {
            parts.append(String(localized: "\(activeChunks) active"))
        }
        return parts.isEmpty ? String(localized: "Planning map chunks") : parts.joined(separator: " · ")
    }
}

nonisolated struct OfflineMapArtifact: Codable, Equatable, Sendable {
    static let bikeMapStreamFormat = "bike-map-stream-v1"
    static let storedZipFormat = "zip-stored-v1"
    static let topographyCompanionFormat = "topography-ios-v1"

    let format: String
    let mediaType: String
    let filename: String
    let objectKey: String
    let bytes: Int64
    let sha256: String
    let manifestReceipt: String?
    let signedManifestReceipt: String?
    let signatureKeyId: String?
    let signatureKeySha256: String?
    let producerBuildSha256: String?
    let producerImageDigest: String?
    let requiredIosBuild: String?
    let requiredIosGitSha: String?
    let requiredIosBuildSha256: String?
    let requiredFirmwareVersion: String?
    let requiredFirmwareBuild: UInt32?
    let requiredFirmwareGitSha: String?
    let mapContentReceipt: String?
    let intermediateSha256: String?
    let sourcePolicySha256: String?
    let attributionSha256: String?

    init(
        format: String,
        mediaType: String,
        filename: String,
        objectKey: String,
        bytes: Int64,
        sha256: String,
        manifestReceipt: String? = nil,
        signedManifestReceipt: String? = nil,
        signatureKeyId: String? = nil,
        signatureKeySha256: String? = nil,
        producerBuildSha256: String? = nil,
        producerImageDigest: String? = nil,
        requiredIosBuild: String? = nil,
        requiredIosGitSha: String? = nil,
        requiredIosBuildSha256: String? = nil,
        requiredFirmwareVersion: String? = nil,
        requiredFirmwareBuild: UInt32? = nil,
        requiredFirmwareGitSha: String? = nil,
        mapContentReceipt: String? = nil,
        intermediateSha256: String? = nil,
        sourcePolicySha256: String? = nil,
        attributionSha256: String? = nil
    ) {
        self.format = format
        self.mediaType = mediaType
        self.filename = filename
        self.objectKey = objectKey
        self.bytes = bytes
        self.sha256 = sha256
        self.manifestReceipt = manifestReceipt
        self.signedManifestReceipt = signedManifestReceipt
        self.signatureKeyId = signatureKeyId
        self.signatureKeySha256 = signatureKeySha256
        self.producerBuildSha256 = producerBuildSha256
        self.producerImageDigest = producerImageDigest
        self.requiredIosBuild = requiredIosBuild
        self.requiredIosGitSha = requiredIosGitSha
        self.requiredIosBuildSha256 = requiredIosBuildSha256
        self.requiredFirmwareVersion = requiredFirmwareVersion
        self.requiredFirmwareBuild = requiredFirmwareBuild
        self.requiredFirmwareGitSha = requiredFirmwareGitSha
        self.mapContentReceipt = mapContentReceipt
        self.intermediateSha256 = intermediateSha256
        self.sourcePolicySha256 = sourcePolicySha256
        self.attributionSha256 = attributionSha256
    }

    var isBikeMapStream: Bool { format == Self.bikeMapStreamFormat }
    var isStoredZip: Bool { format == Self.storedZipFormat }
    var isTopographyCompanion: Bool { format == Self.topographyCompanionFormat }
}

nonisolated struct OfflineMapArtifactDownloadURL: Decodable, Equatable {
    let format: String
    let mediaType: String
    let filename: String
    let objectKey: String
    let bytes: Int64
    let sha256: String
    let manifestReceipt: String?
    let signedManifestReceipt: String?
    let signatureKeyId: String?
    let signatureKeySha256: String?
    let producerBuildSha256: String?
    let producerImageDigest: String?
    let requiredIosBuild: String?
    let requiredIosGitSha: String?
    let requiredIosBuildSha256: String?
    let requiredFirmwareVersion: String?
    let requiredFirmwareBuild: UInt32?
    let requiredFirmwareGitSha: String?
    let mapContentReceipt: String?
    let intermediateSha256: String?
    let sourcePolicySha256: String?
    let attributionSha256: String?
    let url: String
    let expiresAt: Int
    let expiresInSeconds: Int
}

nonisolated struct OfflineMapInstallationCredential: Codable, Equatable {
    let clientInstallationId: String
    let clientInstallationToken: String
    let appAttestKeyId: String?

    init(
        clientInstallationId: String,
        clientInstallationToken: String,
        appAttestKeyId: String? = nil
    ) {
        self.clientInstallationId = clientInstallationId
        self.clientInstallationToken = clientInstallationToken
        self.appAttestKeyId = appAttestKeyId
    }
}

nonisolated struct OfflineMapDisplayNameRequest: Encodable, Equatable {
    let displayName: String
}

nonisolated struct OfflineMapDownloadReceiptRequest: Encodable, Equatable {
    let receiptId: String
    let artifactFormat: String
    let sha256: String?
    let bytes: Int64
}

nonisolated struct OfflineMapInventoryMutationResponse: Decodable, Equatable {
    let jobId: String
    let userLabel: String?
    let downloadCount: Int
    let firstDownloadedAt: String?
    let lastDownloadedAt: String?
}

struct OfflineMapJobsResponse: Decodable, Equatable {
    let jobs: [OfflineMapJob]
}

enum OfflineMapJobRecoverySelector {
    static func select(
        jobs: [OfflineMapJob],
        clientInstallationId: String,
        excludedJobIds: Set<String> = [],
        legacyFailedGraceSeconds: TimeInterval = 30,
        now: Date = Date()
    ) -> OfflineMapJob? {
        jobs
            .filter { job in
                guard job.clientInstallationId == clientInstallationId else { return false }
                guard !excludedJobIds.contains(job.jobId) else { return false }
                return job.status == "ready"
                    ? job.mapId != nil
                    : !job.isTerminal || isRecentLegacyRetryTransition(
                        job,
                        graceSeconds: legacyFailedGraceSeconds,
                        now: now
                    )
            }
            .max { ($0.createdAt ?? "") < ($1.createdAt ?? "") }
    }

    private static func isRecentLegacyRetryTransition(
        _ job: OfflineMapJob,
        graceSeconds: TimeInterval,
        now: Date
    ) -> Bool {
        guard job.mayBeLegacyRetryTransition,
              let updatedAt = job.updatedAt,
              let updated = serverDate(updatedAt) else {
            return false
        }
        let age = now.timeIntervalSince(updated)
        return age >= 0 && age < graceSeconds
    }

    private static func serverDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}

struct SavedMapRenameCommit: Equatable {
    let filename: String
    let proposedName: String
}

struct SavedMapRenameInteraction: Equatable {
    private(set) var editingFilename: String?
    private(set) var draftName = ""

    mutating func begin(filename: String, currentName: String) -> SavedMapRenameCommit? {
        let previous = finish()
        editingFilename = filename
        draftName = currentName
        return previous
    }

    mutating func updateDraft(_ value: String) {
        draftName = value
    }

    mutating func finishIfFocusMoved(to focusedFilename: String?) -> SavedMapRenameCommit? {
        guard focusedFilename != editingFilename else { return nil }
        return finish()
    }

    mutating func finish() -> SavedMapRenameCommit? {
        guard let editingFilename else { return nil }
        let commit = SavedMapRenameCommit(
            filename: editingFilename,
            proposedName: draftName
        )
        self.editingFilename = nil
        draftName = ""
        return commit
    }
}

struct OfflineMapJobProgress: Decodable, Equatable {
    let completedBlocks: Int
    let totalBlocks: Int
    let phase: String?
    let unit: String?
    let completed: Int?
    let total: Int?
    let indeterminate: Bool?

    private enum CodingKeys: String, CodingKey {
        case completedBlocks
        case totalBlocks
        case phase
        case unit
        case completed
        case total
        case indeterminate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        completedBlocks = try container.decodeIfPresent(Int.self, forKey: .completedBlocks) ?? 0
        totalBlocks = try container.decodeIfPresent(Int.self, forKey: .totalBlocks) ?? 0
        phase = try container.decodeIfPresent(String.self, forKey: .phase)
        unit = try container.decodeIfPresent(String.self, forKey: .unit)
        completed = try container.decodeIfPresent(Int.self, forKey: .completed)
        total = try container.decodeIfPresent(Int.self, forKey: .total)
        indeterminate = try container.decodeIfPresent(Bool.self, forKey: .indeterminate)
    }

    var fraction: Double {
        guard totalBlocks > 0 else { return 0 }
        return min(max(Double(completedBlocks) / Double(totalBlocks), 0), 1)
    }

    var percentage: Int {
        Int(((displayFraction ?? fraction) * 100).rounded())
    }

    var displayFraction: Double? {
        if indeterminate == true { return nil }
        if phase == "building_preprocessing",
           let completed,
           let total,
           total > 0 {
            return min(max(Double(completed) / Double(total), 0), 1)
        }
        return fraction
    }

    var detail: String {
        if phase == "building_preprocessing" {
            switch unit {
            case "source_cache_wait": return String(localized: "Waiting for the verified map source")
            case "source_index": return String(localized: "Indexing source buildings and relations")
            case "relation_closure": return String(localized: "Resolving boundary building relations")
            case "calibration_cells", "calibration_cache":
                return String(localized: "Preparing deterministic building heights")
            case "scope_plan": return String(localized: "Planning the selected map area")
            default: return String(localized: "Preparing 3D buildings")
            }
        }
        return String(localized: "\(completedBlocks) of \(totalBlocks) map blocks")
    }
}

enum OfflineMapProgressPresentation {
    static func value(job: OfflineMapJob?, downloadProgress: Double) -> Double? {
        if downloadProgress > 0,
           job == nil || job?.status == "ready" {
            // This row still represents a pending job. File transfer reaching
            // 100% precedes artifact verification and saving the map locally.
            return min(0.99, 0.95 + (clamped(downloadProgress) * 0.05))
        }

        guard let job else { return 0.01 }
        switch job.status {
        case "queued":
            return 0.02
        case "validating":
            return 0.04
        case "resolving_source":
            return 0.06
        case "extracting_pbf":
            return 0.08
        case "converting_features":
            let phaseProgress = job.buildingProgress?.fraction
                ?? job.progress?.displayFraction
                ?? 0
            return 0.10 + (clamped(phaseProgress) * 0.80)
        case "packaging", "ready":
            return 0.95
        case "failed", "expired", "cancelled":
            return nil
        default:
            return job.isTerminal ? nil : 0.01
        }
    }

    private static func clamped(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }
}

enum OfflineMapDownloadingSectionPresentation {
    static func isRecoveryOnly(
        isServerRecoveryCheckPending: Bool,
        hasCurrentJob: Bool,
        hasDownloadedPack: Bool,
        errorMessage: String?
    ) -> Bool {
        // Discovery is authoritative: these selections can belong to a
        // previously completed map, not to a job found by this server scan.
        isServerRecoveryCheckPending && errorMessage == nil
    }

    static func isVisible(
        isBusy: Bool,
        hasPendingJob: Bool,
        hasPendingActivation: Bool,
        isServerRecoveryCheckPending: Bool,
        hasCurrentJob: Bool,
        hasDownloadedPack: Bool,
        errorMessage: String?
    ) -> Bool {
        let isOnlyCheckingForServerMaps = isRecoveryOnly(
            isServerRecoveryCheckPending: isServerRecoveryCheckPending,
            hasCurrentJob: hasCurrentJob,
            hasDownloadedPack: hasDownloadedPack,
            errorMessage: errorMessage
        ) && !hasPendingActivation
        guard !isOnlyCheckingForServerMaps else { return false }

        return isBusy || hasPendingJob || hasPendingActivation || errorMessage != nil
    }
}

struct MapActivationProgressPresentation: Equatable {
    let step: Int
    let stepCount: Int
    let percentage: Int

    var fraction: Double {
        Double(percentage) / 100
    }

    var label: String {
        String(localized: "Step \(step)/\(stepCount) - \(percentage)%")
    }

    static func make(
        status: String?,
        step: Int?,
        stepCount: Int?,
        percentage: Int?
    ) -> Self? {
        guard let status,
              ["receiving", "finalizing", "ready", "activating"]
                .contains(status),
              let step,
              let stepCount,
              let percentage,
              step > 0,
              stepCount >= step else {
            return nil
        }
        return Self(
            step: step,
            stepCount: stepCount,
            percentage: min(max(percentage, 0), 100)
        )
    }

    static func shouldClear(
        forTransferOutcome outcome: String,
        durableObservation: String? = nil
    ) -> Bool {
        ["installed", "failed", "cancelled", "unknown"].contains(outcome) ||
            (outcome == "unconfirmed" && durableObservation == "result_unknown")
    }
}

nonisolated enum MapActivationFailureText {
    // BLE status carries a failure as its code, or as "code: message".
    static func readable(for failure: String) -> String? {
        let code = failure.split(separator: ":", maxSplits: 1).first.map(String.init) ?? failure
        switch code {
        case "activation_retry_limit":
            return String(localized: "Your Bicino could not install this map after several tries. Upload it again.")
        default:
            return nil
        }
    }

    // HTTPS status keeps the device's own message unless the app explains the code.
    static func statusFailure(code: String?, message: String?) -> String? {
        if let code, readable(for: code) != nil { return code }
        return message ?? code
    }
}

nonisolated enum MapUploadProgressReconciler {
    static func percentage(
        retryTransportPercentage: Int?,
        durableDevicePercentage: Int?
    ) -> Int? {
        [retryTransportPercentage, durableDevicePercentage]
            .compactMap { $0 }
            .map { min(max($0, 0), 100) }
            .max()
    }
}

enum OfflineMapAutomaticRecoveryTrigger {
    static func shouldResume(
        hasPendingInstall: Bool,
        isBusy: Bool,
        isConnected: Bool,
        isNavigationReady: Bool
    ) -> Bool {
        hasPendingInstall && !isBusy && isConnected && isNavigationReady
    }
}

nonisolated enum PausedMapUploadResumePolicy {
    static func isAvailable(
        lastTransferOutcome: String,
        lastTransferMapID: String,
        candidateMapID: String,
        lastTransferArtifactFilename: String? = nil,
        candidateArtifactFilename: String? = nil,
        lastDeviceState: String?,
        backgroundUploadSucceeded: Bool? = nil,
        observedIdleOnAnotherMap: Bool = false,
        statusMessage: String = ""
    ) -> Bool {
        guard lastTransferOutcome == "unconfirmed",
              !lastTransferMapID.isEmpty,
              lastTransferMapID == candidateMapID else {
            return false
        }
        if let lastTransferArtifactFilename {
            guard !lastTransferArtifactFilename.isEmpty,
                  lastTransferArtifactFilename == candidateArtifactFilename else {
                return false
            }
        }
        if backgroundUploadSucceeded == true {
            // A successful protocol-2 upload may close the accessory HTTP
            // server before iOS receives the terminal activation response.
            // Wait for authenticated device reconciliation. A fresh status
            // that is idle on another map can then expose an explicit retry.
            return lastDeviceState == "paused" ||
                (lastDeviceState == "idle" && observedIdleOnAnotherMap)
        }
        return lastDeviceState == "paused" ||
            lastDeviceState == "idle" ||
            statusMessage == String(localized: "Map upload paused. Tap Upload to resume.") ||
            statusMessage == String(localized: "Activation paused. Tap Upload to resume.")
    }
}

nonisolated enum SavedMapDeviceTransferPolicy {
    // Server-side preparation is independent; only device-side conflicts block transfer.
    static func canStart(
        isDeviceTransferBusy: Bool,
        hasActiveBackgroundUpload: Bool,
        isPausedUpload: Bool,
        isNavigationReady: Bool
    ) -> Bool {
        !isDeviceTransferBusy &&
            (isPausedUpload || !hasActiveBackgroundUpload) &&
            isNavigationReady
    }
}

struct OfflineMapJobGeometry: Decodable, Equatable {
    let mode: String
    let bounds: [Double]
    let areaKm2: Double
    let vertexCount: Int
    let routePointCount: Int
}

struct OfflineMapPreparationEstimate: Decodable, Equatable {
    let schemaVersion: Int?
    let modelVersion: String?
    let revision: Int?
    let state: String?
    let generatedAt: String?
    let attempt: Int?
    let basedOnPhase: String?
    let confidence: String?
    let remaining: OfflineMapPreparationEstimateRange?
    let queue: OfflineMapPreparationEstimateRange?
    let basis: [String]?
    let sampleCount: Int?
    let reason: String?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, modelVersion, revision, state, generatedAt
        case attempt, basedOnPhase, confidence, remaining, queue, basis
        case sampleCount, reason
    }

    init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            schemaVersion = nil
            modelVersion = nil
            revision = nil
            state = nil
            generatedAt = nil
            attempt = nil
            basedOnPhase = nil
            confidence = nil
            remaining = nil
            queue = nil
            basis = nil
            sampleCount = nil
            reason = nil
            return
        }
        schemaVersion = try? container.decode(Int.self, forKey: .schemaVersion)
        modelVersion = try? container.decode(String.self, forKey: .modelVersion)
        revision = try? container.decode(Int.self, forKey: .revision)
        state = try? container.decode(String.self, forKey: .state)
        generatedAt = try? container.decode(String.self, forKey: .generatedAt)
        attempt = try? container.decode(Int.self, forKey: .attempt)
        basedOnPhase = try? container.decode(String.self, forKey: .basedOnPhase)
        confidence = try? container.decode(String.self, forKey: .confidence)
        remaining = try? container.decode(
            OfflineMapPreparationEstimateRange.self,
            forKey: .remaining
        )
        queue = try? container.decode(
            OfflineMapPreparationEstimateRange.self,
            forKey: .queue
        )
        basis = try? container.decode([String].self, forKey: .basis)
        sampleCount = try? container.decode(Int.self, forKey: .sampleCount)
        reason = try? container.decode(String.self, forKey: .reason)
    }

    var validRemainingRange: OfflineMapPreparationEstimateRange? {
        guard schemaVersion == 1,
              state == "available",
              let modelVersion,
              !modelVersion.isEmpty,
              let revision,
              revision > 0,
              let attempt,
              attempt >= 0,
              let generatedAt,
              OfflineMapPreparationEstimatePresentation.date(from: generatedAt) != nil,
              let basedOnPhase,
              !basedOnPhase.isEmpty,
              let confidence,
              ["low", "medium", "high"].contains(confidence),
              let remaining,
              remaining.isValid,
              let sampleCount,
              sampleCount >= 0 else {
            return nil
        }
        if let queue, !queue.isValid || queue.upperSeconds > remaining.upperSeconds {
            return nil
        }
        return remaining
    }
}

struct OfflineMapPreparationEstimateRange: Decodable, Equatable {
    let lowerSeconds: Int
    let upperSeconds: Int

    var isValid: Bool {
        lowerSeconds >= 0 &&
            lowerSeconds <= upperSeconds &&
            upperSeconds <= 604_800
    }
}

struct OfflineMapPreparationEstimatePresentation: Equatable {
    let title: String
    let value: String

    // These conservative bootstrap ranges mirror the checked-in
    // map-preparation-v1 selected-area profile. They keep the UI useful while
    // production collects shadow evidence. A valid server estimate always
    // takes precedence, so publishing a calibrated model needs no app update.
    private static let bootstrapFullRange = OfflineMapPreparationEstimateRange(
        lowerSeconds: 137,
        upperSeconds: 6_080
    )
    private static let bootstrapEncodingRange = OfflineMapPreparationEstimateRange(
        lowerSeconds: 22,
        upperSeconds: 725
    )
    private static let bootstrapPackagingRange = OfflineMapPreparationEstimateRange(
        lowerSeconds: 2,
        upperSeconds: 95
    )

    static func presentation(
        for job: OfflineMapJob,
        now: Date = Date()
    ) -> Self? {
        guard !job.isTerminal else { return nil }
        let title = job.status == "queued"
            ? String(localized: "Estimated Preparation")
            : String(localized: "Estimated Remaining")
        if let estimate = job.preparationEstimate {
            if let jobAttempt = job.attempts,
               let estimateAttempt = estimate.attempt,
               jobAttempt != estimateAttempt {
                // A previous attempt's estimate is stale. Use the conservative
                // bootstrap until the server publishes this attempt's range.
            } else if let range = estimate.validRemainingRange {
                return Self(
                    title: title,
                    value: description(for: range)
                )
            }
        }
        return Self(
            title: title,
            value: description(for: bootstrapRange(for: job))
        )
    }

    private static func bootstrapRange(
        for job: OfflineMapJob
    ) -> OfflineMapPreparationEstimateRange {
        if job.status == "packaging" {
            return bootstrapPackagingRange
        }
        if job.progress?.phase == "block_encoding" {
            return bootstrapEncodingRange
        }
        return bootstrapFullRange
    }

    static func availablePresentation(for job: OfflineMapJob) -> Self? {
        guard !job.isTerminal,
              let estimate = job.preparationEstimate,
              let range = estimate.validRemainingRange else {
            return nil
        }
        if let jobAttempt = job.attempts,
           let estimateAttempt = estimate.attempt,
           jobAttempt != estimateAttempt {
            return nil
        }
        return Self(
            title: job.status == "queued"
                ? String(localized: "Estimated Preparation")
                : String(localized: "Estimated Remaining"),
            value: description(for: range)
        )
    }

    static func description(
        for range: OfflineMapPreparationEstimateRange
    ) -> String {
        if range.upperSeconds < 60 {
            return String(localized: "Less than a minute")
        }
        let step: Int
        switch range.upperSeconds {
        case ..<600:
            step = 60
        case ..<3_600:
            step = 300
        default:
            step = 900
        }
        let lower = max(
            0,
            (range.lowerSeconds / step) * step
        )
        let upper = max(
            lower,
            ((range.upperSeconds + step - 1) / step) * step
        )
        if lower == upper {
            return String(localized: "About \(durationDescription(lower)) remaining")
        }
        if lower == 0 {
            return String(localized: "Up to \(durationDescription(upper)) remaining")
        }
        return String(localized: "About \(durationDescription(lower))–\(durationDescription(upper)) remaining")
    }

    static func date(from value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    private static func durationDescription(_ seconds: Int) -> String {
        if seconds < 3_600 {
            return String(localized: "\(max(1, seconds / 60)) min")
        }
        if seconds >= 86_400 {
            let days = seconds / 86_400
            let hours = (seconds % 86_400) / 3_600
            let minutes = (seconds % 3_600) / 60
            var parts = [days == 1 ? String(localized: "1 day") : String(localized: "\(days) days")]
            if hours > 0 {
                parts.append(hours == 1 ? String(localized: "1 hr") : String(localized: "\(hours) hr"))
            }
            if minutes > 0 {
                parts.append(String(localized: "\(minutes) min"))
            }
            return parts.joined(separator: " ")
        }
        if seconds % 3_600 == 0 {
            let hours = seconds / 3_600
            return hours == 1 ? String(localized: "1 hr") : String(localized: "\(hours) hr")
        }
        let hours = seconds / 3_600
        let minutes = (seconds % 3_600) / 60
        return String(localized: "\(hours) hr \(minutes) min")
    }
}

struct OfflineMapSourceRegion: Decodable, Equatable {
    let id: String
    let name: String
    let provider: String
}

struct OfflineMapGenerationProfile: Decodable, Equatable {
    let id: String
    let rendererFormatVersion: Int
    let features: [String]
    let optionalFeatures: [String]?
}

struct OfflineMapGenerationCapabilities: Decodable, Equatable {
    let schemaVersion: Int
    let deploymentChannel: String
    let policySha256: String
    let generationProfiles: [OfflineMapGenerationProfile]
    var supportsFineHillshade: Bool? = nil

    func require(rendererFormatVersion: Int) throws {
        try validate()
        let supported = generationProfiles.map(\.rendererFormatVersion)
        guard supported.contains(rendererFormatVersion) else {
            throw OfflineMapPlatformError.unsupportedRendererTarget(
                requestedRendererFormatVersion: rendererFormatVersion,
                supportedRendererFormatVersions: supported,
                message: String(localized: "Renderer format \(rendererFormatVersion) generation is not available in the \(deploymentChannel) map service.")
            )
        }
    }

    /// The installation-scoped target-5 profile, after validating the whole
    /// response. Its optional features are this installation's authorization.
    func mapPoiProfile() throws -> OfflineMapGenerationProfile? {
        try validate()
        return generationProfiles.first { $0.rendererFormatVersion == 5 }
    }

    func validate() throws {
        let supported = generationProfiles.map(\.rendererFormatVersion)
        let profileIDs = generationProfiles.map(\.id)
        let profileContracts: [Int: (id: String, features: Set<String>)] = [
            1: ("legacy-vector-v1", []),
            2: ("street-labels-v1", ["street-labels"]),
            3: ("buildings-3d-v1", ["street-labels", "3d-buildings"]),
            4: (
                "topographic-contours-v1",
                ["3d-buildings", "contours", "street-labels"]
            ),
            5: (
                "map-pois-v1",
                ["3d-buildings", "map-pois", "street-labels"]
            ),
        ]
        guard schemaVersion == 1,
              ["development", "production"].contains(deploymentChannel),
              policySha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              Set(supported).count == supported.count,
              Set(profileIDs).count == profileIDs.count,
              generationProfiles.allSatisfy({
                  guard let contract = profileContracts[$0.rendererFormatVersion] else {
                      return false
                  }
                  let features = Set($0.features)
                  return $0.id == contract.id &&
                      contract.features.isSubset(of: features) &&
                      features.count == $0.features.count &&
                      ($0.rendererFormatVersion == 5
                        ? Set($0.optionalFeatures ?? []).isSubset(of: ["contours"]) &&
                          Set($0.optionalFeatures ?? []).count ==
                            ($0.optionalFeatures ?? []).count
                        : $0.optionalFeatures == nil)
              }) else {
            throw OfflineMapPlatformError.invalidResponse
        }
    }
}

// Default (MainActor in the app) isolation, matching the request and
// capability models these policies read; callers are UI/manager code.
enum OfflineMapRegenerationPurpose: Equatable {
    /// Street-label refresh: add POIs only when available, but never drop the
    /// POI layer of an active target-5 map.
    case streetLabels
    /// The Points of Interest action: POIs are the reason for the request.
    case pointsOfInterest
}

/// Chooses the renderer target before submission. Target 5 is selected only
/// when the device and this installation's validated service capabilities
/// support every requested layer. The create endpoint stays authoritative and
/// a submitted request is never retried as another target.
enum OfflineMapPoiRequestPolicy {
    enum Requirement: Equatable {
        /// Otherwise keep the existing target-3/4 request unchanged.
        case opportunistic
        /// Fail closed before submission instead of dropping POIs or contours.
        case required
    }

    static func regenerationRequirement(
        purpose: OfflineMapRegenerationPurpose,
        activeRendererFormatVersion: Int?
    ) -> Requirement {
        purpose == .pointsOfInterest || activeRendererFormatVersion == 5
            ? .required : .opportunistic
    }

    static func request(
        _ base: OfflineMapJobRequest,
        deviceSupportsMapPois: Bool,
        capabilities: OfflineMapGenerationCapabilities?,
        requirement: Requirement
    ) throws -> OfflineMapJobRequest {
        // A malformed response is never evidence for any target.
        let profile = try capabilities?.mapPoiProfile()
        let baseFormat = base.target?.rendererFormatVersion
        let unavailable: String?
        if !deviceSupportsMapPois {
            unavailable = String(localized: "Update your Bicino's firmware to add points of interest.")
        } else if baseFormat != 3 && baseFormat != 4 {
            unavailable = String(localized: "Points of interest require a street-label and 3D-building map.")
        } else if base.target?.terrainProfileVersion != nil {
            // Target 5 carries the independent contour layer, not the target-4
            // terrain experiment; never drop a requested layer silently.
            unavailable = String(localized: "Points of interest cannot be combined with terrain experiments.")
        } else if capabilities == nil {
            unavailable = String(localized: "This map service does not report point-of-interest map support.")
        } else if let profile {
            unavailable = baseFormat == 4 &&
                !(profile.optionalFeatures ?? []).contains("contours")
                ? String(localized: "This map service cannot add points of interest while keeping this map's contours.")
                : nil
        } else {
            unavailable = String(localized: "Points of interest are not available from this map service for this app installation.")
        }
        guard let unavailable else { return base.withMapPois(true) }
        guard requirement == .opportunistic else {
            throw OfflineMapPlatformError.unsupportedRendererTarget(
                requestedRendererFormatVersion: 5,
                supportedRendererFormatVersions:
                    capabilities?.generationProfiles.map(\.rendererFormatVersion) ?? [],
                message: unavailable
            )
        }
        return base
    }
}

struct OfflineMapDownloadURL: Decodable, Equatable {
    let mapId: String
    let url: String
    let expiresAt: Int
    let expiresInSeconds: Int
}

nonisolated enum OfflineMapPlatformError: LocalizedError {
    case invalidBaseURL
    case missingMapId
    case missingDownloadURL
    case transferCommandNotSent
    case missingTransferBaseURL
    case deviceSDCardUnavailable
    case deviceMapTransferRejected(String)
    case firmwareMapStreamUnsupported
    case mapStreamCompatibilityRejected(MapInstallProtocolRejection)
    case backgroundMapUploadInProgress
    case mapUploadInterrupted
    case mapActivationFailed(String)
    case deviceMapLibraryCommandFailed(String)
    case transferWiFiJoinFailed(String, String)
    case transferServerProbeFailed(String, String)
    case invalidPack(String)
    case unsupportedPackCompression(String)
    case invalidResponse
    case unsupportedRendererTarget(
        requestedRendererFormatVersion: Int,
        supportedRendererFormatVersions: [Int],
        message: String
    )
    case mapJobCancelled
    case mapJobExpired
    case mapJobFailed(code: String?, message: String)
    case serverStatus(Int, String)

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return String(localized: "Invalid map server URL")
        case .missingMapId:
            return String(localized: "Map pack is not ready")
        case .missingDownloadURL:
            return String(localized: "Download URL is not ready")
        case .transferCommandNotSent:
            return String(localized: "Device did not accept the map transfer command over BLE")
        case .missingTransferBaseURL:
            return String(localized: "Device map transfer mode is not ready")
        case .deviceSDCardUnavailable:
            return String(localized: "Device SD card is unavailable. Insert a microSD card, then restart the device.")
        case .deviceMapTransferRejected(let message):
            return String(localized: "Device could not start map transfer mode: \(message)")
        case .firmwareMapStreamUnsupported:
            return String(localized: "This saved map cannot be installed securely. Update the device firmware and regenerate the map as a signed stream.")
        case .mapStreamCompatibilityRejected(let rejection):
            switch rejection {
            case .readerRequirementsUnsupported:
                return String(localized: "This map uses a format this app does not support. Update Bicino and try again.")
            case .deviceReaderUnsupported:
                return String(localized: "This Bicino's firmware can't read this map's features. Install firmware that supports them, or download the area without them.")
            case .deviceReaderUnknown:
                return String(localized: "Reconnect your Bicino so the app can check which maps the device can read, then try again.")
            case .deviceProtocolUnsupported:
                return String(localized: "This map needs compatible Bicino firmware. Update the device firmware and try again.")
            case .firmwareIdentityIncomplete, .firmwareIdentityMismatch:
                // Only maps outside the durable contract carry an exact
                // firmware identity.
                return String(localized: "This isn't a durable map, so it only installs on the firmware it was approved for. Download the area again with current firmware to get a copy that keeps working after updates.")
            case .signingKeyNotTrusted:
                return String(localized: "Your Bicino does not trust this map's signing key. Update its firmware and try again.")
            case .notSignedStream, .missingSignatureCapability:
                return String(localized: "This map could not be verified. Download it again and try again.")
            }
        case .backgroundMapUploadInProgress:
            return String(localized: "Another map upload is already in progress. Wait for it to finish before transferring a different map.")
        case .mapUploadInterrupted:
            return String(localized: "The connection to your Bicino was lost during the upload. The maps already on it are unchanged. Upload this map again.")
        case .mapActivationFailed(let message):
            return MapActivationFailureText.readable(for: message) ??
                String(localized: "Map activation failed: \(message)")
        case .deviceMapLibraryCommandFailed(let message):
            return message
        case .transferWiFiJoinFailed:
            // The transfer diagnostics keep the platform error and its code.
            return String(localized: "Your iPhone did not join Bicino’s Wi-Fi. Check that Wi-Fi is on and turn off Personal Hotspot. Then try again and tap Join when your iPhone asks.")
        case .transferServerProbeFailed:
            // The associated values are for the log: they name the network and
            // the transport error.
            return String(localized: "Your iPhone could not reach your Bicino over Wi-Fi. Keep Bicino nearby and try again.")
        case .invalidPack(let message):
            return String(localized: "Invalid map pack: \(message)")
        case .unsupportedPackCompression(let path):
            return String(localized: "Map pack entry is compressed and cannot be transferred: \(path)")
        case .invalidResponse:
            return String(localized: "Map server returned an invalid response")
        case .unsupportedRendererTarget(_, _, let message):
            return message
        case .mapJobCancelled:
            return String(localized: "This map download was cancelled. Start a new download when you're ready.")
        case .mapJobExpired:
            return String(localized: "This map download expired. Start a new download to build it again.")
        case .mapJobFailed(let code, _):
            switch code {
            case "building_scope_exceeded":
                return String(localized: "This selection is too large for 3D buildings. Choose a smaller area and try again. The processing limit includes the required buffer, and water inside the selection counts.")
            case "building_artifact_too_large", "building_pathological_block":
                // Deterministic single-block limits: the server never splits or
                // retries these, so the rider must change the selection.
                return String(localized: "Part of this area has too much map detail, such as buildings, to fit in a Bicino map, so trying again won't help. Choose a smaller area that leaves out the densest city centre.")
            case "poi_artifact_too_large":
                return String(localized: "This area has too many places of interest to fit in a Bicino map, so trying again won't help. Choose a smaller area.")
            case "building_source_snapshot_changed":
                return String(localized: "Map data changed while your map was being built. Retry the same area.")
            case "source_cache_unavailable":
                return String(localized: "Map data for this area is temporarily unavailable. Try again later.")
            case "building_relation_incomplete":
                return String(localized: "Some buildings could not be included completely. Adjust the selected area slightly and try again.")
            case "building_calibration_unavailable":
                return String(localized: "3D building data could not be prepared. Try again later.")
            case "building_scope_policy_invalid":
                return String(localized: "The map service is temporarily misconfigured. Try again later.")
            case "map_build_failed":
                return String(localized: "We couldn't build this map after several attempts. Try again. If it keeps failing, report the problem.")
            case "map_stream_format_invalid":
                return String(localized: "The generated map data was invalid. Try again. If it keeps failing, report the problem.")
            case "map_stream_build_failed":
                return String(localized: "The map file could not be prepared. Try again later.")
            case "map_stream_signing_failed":
                return String(localized: "The map file could not be secured for download. Try again later.")
            case "artifact_storage_failed":
                return String(localized: "The finished map could not be stored for download. Try again later.")
            default:
                return String(localized: "We couldn't build this map. Try again. If it keeps failing, report the problem.")
            }
        case .serverStatus(let status, let body):
            if body.contains("\"library_full\"") || body.contains("\"stream_sd_full\"") {
                return String(localized: "The SD card needs space. Remove a map in Settings → Saved Maps (swipe left on the map), then try again.")
            }
            if body.contains("\"stream_storage_unavailable\"") {
                return String(localized: "The SD card is busy or unavailable. Try again shortly.")
            }
            if body.contains("\"stream_repair_requires_removal\"") {
                return String(localized: "This map's copy on your Bicino is damaged. Remove it in Settings → Saved Maps (swipe left on the map), then install it again.")
            }
            if body.contains("\"stream_session_conflict\"") {
                return String(localized: "Another copy of this map is on your Bicino. Choose another map first if this copy is in use. Then swipe left on it in Settings → Saved Maps, remove it from your Bicino, and try again.")
            }
            if body.contains("\"library_busy\"") {
                return String(localized: "Your Bicino is finishing a map switch. Try again shortly.")
            }
            // The Bike Computer keeps one verified upload until it is installed.
            // Firmware resumes that installation when it starts.
            if body.contains("\"stream_ready_pending\"") {
                return String(localized: "Another map is still waiting to finish installing on your Bicino. Restart your Bicino to finish it, then try again.")
            }
            // The previous map's cleanup keeps failing; each later upload
            // retries it, and choosing that map again lets uploads resume.
            if body.contains("\"stream_settle_previous\"") {
                return String(localized: "Your Bicino is still cleaning up the map it used before. Try again shortly. If this keeps happening, choose that earlier map again in Settings → Saved Maps, then retry.")
            }
            if body.contains("\"activation_busy\"") || body.contains("\"operation_busy\"") {
                return String(localized: "Your Bicino is still installing another map. Wait for it to finish, then try again.")
            }
            if status == 429,
               let data = body.data(using: .utf8),
               let envelope = try? JSONDecoder().decode(OfflineMapAPIErrorEnvelope.self, from: data) {
                switch envelope.detail.code {
                case "map_queue_full":
                    return String(localized: "The map queue is full. Try again after a map starts.")
                case "installation_queue_full":
                    return String(localized: "You already have maps waiting in the queue. Try again after one starts.")
                default:
                    break
                }
            }
            return String(localized: "Map server returned \(status): \(body)")
        }
    }
}

/// What the rider reads when a map action fails: one plain sentence, never an
/// error domain, a code or an address.
nonisolated enum OfflineMapErrorText {
    static func riderMessage(for error: Error) -> String {
        if let description = (error as? LocalizedError)?.errorDescription { return description }
        let nsError = error as NSError
        let description = nsError.localizedDescription
        // iOS describes a cancelled request with the bare word "cancelled", and
        // an error without its own text by naming the domain and the code.
        let isReadable = !description.contains(nsError.domain) && !description.contains("://")
        if nsError.domain == NSURLErrorDomain {
            return isReadable && nsError.code != NSURLErrorCancelled ? description
                : String(localized: "The connection was interrupted. Try again.")
        }
        return isReadable ? description
            : String(localized: "This map action did not finish. Try again.")
    }
}

private struct OfflineMapAPIErrorEnvelope: Decodable {
    let detail: OfflineMapAPIErrorDetail
}

private struct OfflineMapAPIErrorDetail: Decodable {
    let code: String
    let message: String
    let requestedRendererFormatVersion: Int?
    let supportedRendererFormatVersions: [Int]?
}

private struct OfflineMapAPILegacyErrorEnvelope: Decodable {
    let detail: String
}

struct OfflineMapPackEntry: Equatable {
    let path: String
    let offset: UInt64
    let byteCount: Int
    let crc32: UInt32
}

nonisolated enum SavedMapDisplayNamePolicy {
    static func resolve(
        artifactDisplayName: String?,
        sourceRegionName: String?,
        mapID: String?
    ) -> String {
        if let artifactName = preferred(artifactDisplayName) {
            return artifactName
        }
        if let sourceName = preferred(sourceRegionName) {
            return sourceName
        }
        if let mapName = preferredSourceName(mapID) {
            return mapName
        }
        return "Offline Map"
    }

    static func preferred(_ candidate: String?) -> String? {
        guard let candidate else { return nil }
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isGeneratedGenericName(trimmed) else { return nil }
        return trimmed
    }

    static func preferredSourceName(_ candidate: String?) -> String? {
        guard let candidate = preferred(candidate) else { return nil }
        let cleaned = clean(candidate)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func isGeneratedGenericName(_ candidate: String?) -> Bool {
        guard let candidate else { return false }
        let normalized = candidate
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return normalized == "custom-map" || normalized.range(
            of: "^custom-map-[0-9a-f]{10}$",
            options: .regularExpression
        ) != nil
    }

    static func clean(_ candidate: String) -> String {
        var value = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in ["-latest.osm.pbf", ".osm.pbf", ".zip", ".bmap"]
            where value.lowercased().hasSuffix(suffix) {
            value.removeLast(suffix.count)
            break
        }
        if value.lowercased().hasPrefix("geofabrik-") {
            value.removeFirst("geofabrik-".count)
        }
        value = value
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        if value == value.lowercased() {
            return value.localizedCapitalized
        }
        return value
    }
}

nonisolated struct OfflineMapPreviewBounds: Equatable, Sendable {
    let minLongitude: Double
    let minLatitude: Double
    let maxLongitude: Double
    let maxLatitude: Double

    init?(coordinates: [Double]) {
        guard coordinates.count == 4,
              coordinates.allSatisfy(\.isFinite) else {
            return nil
        }
        let minLongitude = coordinates[0]
        let minLatitude = coordinates[1]
        let maxLongitude = coordinates[2]
        let maxLatitude = coordinates[3]
        guard (-180...180).contains(minLongitude),
              (-180...180).contains(maxLongitude),
              (-90...90).contains(minLatitude),
              (-90...90).contains(maxLatitude),
              minLongitude < maxLongitude,
              minLatitude < maxLatitude else {
            return nil
        }
        self.minLongitude = minLongitude
        self.minLatitude = minLatitude
        self.maxLongitude = maxLongitude
        self.maxLatitude = maxLatitude
    }
}

nonisolated struct OfflineMapPackPreviewContent: Equatable, Sendable {
    let imageData: Data?
    let bounds: OfflineMapPreviewBounds?
}

nonisolated struct OfflineMapPackManifest: Decodable, Equatable {
    struct File: Decodable, Equatable {
        let path: String
        let bytes: Int
        let sha256: String
    }

    struct Source: Decodable, Equatable {
        let region: String?
        let name: String?
        let url: String?
    }

    struct Preview: Decodable, Equatable {
        let type: String
        let path: String
        let width: Int
        let height: Int
        let background: String?
        let dataBase64: String?
    }

    struct Target: Decodable, Equatable {
        let renderer: String?
        let formatVersion: Int?
        var requestedFeatures: [String]? = nil
    }

    let mapId: String?
    let displayName: String?
    let source: Source?
    let target: Target?
    let preview: Preview?
    let files: [File]?
    let bounds: [Double]?
    let boundsE7: [Int]?
    /// A manifest carries `topography` exactly when it declares contours,
    /// independent of renderer version.
    let declaresContours: Bool
    /// Durable map contract marker, read for display only; installation
    /// re-verifies the signed manifest.
    let compatibilityContract: Int?

    private struct Compatibility: Decodable {
        let contract: Int
    }

    var previewBounds: OfflineMapPreviewBounds? {
        if let bounds, let decoded = OfflineMapPreviewBounds(coordinates: bounds) {
            return decoded
        }
        guard let boundsE7, boundsE7.count == 4 else { return nil }
        return OfflineMapPreviewBounds(
            coordinates: boundsE7.map { Double($0) / 10_000_000 }
        )
    }

    private enum CodingKeys: String, CodingKey {
        case mapId
        case displayName
        case source
        case target
        case preview
        case files
        case bounds
        case boundsE7
        case topography
        case compatibility
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mapId = try container.decodeIfPresent(String.self, forKey: .mapId)
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        source = try container.decodeIfPresent(Source.self, forKey: .source)
        target = try container.decodeIfPresent(Target.self, forKey: .target)
        preview = try? container.decode(Preview.self, forKey: .preview)
        files = try container.decodeIfPresent([File].self, forKey: .files)
        bounds = try? container.decode([Double].self, forKey: .bounds)
        boundsE7 = try? container.decode([Int].self, forKey: .boundsE7)
        declaresContours = container.contains(.topography)
        compatibilityContract = (try? container.decodeIfPresent(
            Compatibility.self, forKey: .compatibility
        ))?.contract
    }
}

nonisolated enum SavedMapCompatibilityPolicy {
    /// Whether a saved file is outside the durable map contract: archives
    /// always are, and a signed stream is when its manifest has no contract
    /// marker (it predates the baseline or uses an uncovered profile).
    /// Unreadable files are reported by their own validation errors instead.
    static func lacksDurableContract(packURL: URL) -> Bool {
        switch packURL.pathExtension.lowercased() {
        case "zip":
            return true
        case "bmap":
            guard let manifest = OfflineMapPackPreviewReader.manifest(for: packURL) else {
                return false
            }
            return manifest.compatibilityContract == nil
        default:
            return false
        }
    }
}

nonisolated struct DeviceInstalledMap: Codable, Equatable, Identifiable, Sendable {
    let sessionID: String
    let mapID: String
    let manifestReceipt: String
    let signedManifestReceipt: String
    let displayName: String
    let payloadBytes: UInt64
    let boundsE7: [Int]?
    var available: Bool? = nil
    var isAvailable: Bool { available != false }
    var id: String { sessionID }
    var name: String { displayName.isEmpty ? mapID : displayName }

    var isValid: Bool {
        Self.safeSession(sessionID) && !mapID.isEmpty && mapID.utf8.count <= 160 &&
            Self.receipt(manifestReceipt) &&
            (signedManifestReceipt.isEmpty || Self.receipt(signedManifestReceipt)) &&
            displayName.utf8.count <= 240 && payloadBytes > 0 && payloadBytes <= 512 * 1024 * 1024 &&
            (boundsE7 == nil || Self.validBounds(boundsE7!))
    }
    static func safeSession(_ value: String) -> Bool { MapLibraryControlPacket.validSession(value) }
    static func receipt(_ value: String) -> Bool { MapLibraryControlPacket.validReceipt(value) }
    private static func validBounds(_ b: [Int]) -> Bool {
        b.count == 4 && b[0] >= -1_800_000_000 && b[2] <= 1_800_000_000 &&
            b[1] >= -900_000_000 && b[3] <= 900_000_000 && b[0] < b[2] && b[1] < b[3]
    }
}

nonisolated struct DeviceMapCoverage: Codable, Equatable, Sendable {
    let known: Bool
    let currentCovered: Bool
    let blockX: Int
    let blockY: Int
    let boundsMask: UInt32
    let selectedSessionID: String
    let suggestedSessionID: String

    var isValid: Bool {
        (-5000...5000).contains(blockX) && (-5000...5000).contains(blockY) &&
            (selectedSessionID.isEmpty || DeviceInstalledMap.safeSession(selectedSessionID)) &&
            (suggestedSessionID.isEmpty || DeviceInstalledMap.safeSession(suggestedSessionID))
    }

    func matches(latitude: Double, longitude: Double, maps: [DeviceInstalledMap]) -> Bool {
        guard isValid, latitude.isFinite, longitude.isFinite,
              maps.count <= 32,
              (-85.0511287...85.0511287).contains(latitude),
              (-180.0...180.0).contains(longitude) else { return false }
        // Match the firmware's E7 truncation and 4096 m Mercator block key.
        let latitudeE7 = Int(latitude * 10_000_000), longitudeE7 = Int(longitude * 10_000_000)
        let lat = Double(latitudeE7) / 10_000_000
        let lon = Double(longitudeE7) / 10_000_000
        let radians = 0.017453292519943295, radius = 6_378_137.0
        let x = Int32(lon * radians * radius)
        let y = Int32(log(tan(lat * radians / 2 + 0.7853981633974483)) * radius)
        var mask: UInt32 = 0
        for (index, map) in maps.enumerated() {
            if let b = map.boundsE7, b.count == 4,
               longitudeE7 >= b[0], latitudeE7 >= b[1],
               longitudeE7 <= b[2], latitudeE7 <= b[3] {
                mask |= UInt32(1) << index
            }
        }
        return Int(x >> 12) == blockX && Int(y >> 12) == blockY && mask == boundsMask
    }
}

/// The map action the rider just started, so that its row can show it at once.
/// The upload's own progress takes over as soon as there is some.
nonisolated struct DeviceMapRowActivity: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case uploading, switching, removing }

    var kind: Kind
    var artifactFilename: String?
    var sessionID: String?

    func concerns(artifactFilename: String?, sessionID: String?) -> Bool {
        if let own = self.artifactFilename { return own == artifactFilename }
        return self.sessionID != nil && self.sessionID == sessionID
    }
}

/// Why the last map action failed, for the row it was started on.
nonisolated struct DeviceMapRowFailure: Equatable, Sendable {
    let activity: DeviceMapRowActivity
    let message: String
}

nonisolated struct DeviceMapLibrary: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let known: Bool
    let automatic: Bool
    let busy: Bool
    let revision: UInt32
    let error: String
    let selectedSessionID: String
    var maps: [DeviceInstalledMap]
    var offset: Int? = nil
    var total: Int? = nil
    var commandID: String? = nil
    var commandError: String? = nil
    var coverage: DeviceMapCoverage? = nil
    /// False while the Bicino still compares the file sizes of the listed maps
    /// with their manifests. The list is usable meanwhile: the Bicino checks a
    /// map again when it is selected and reads it in full afterwards.
    var filesChecked: Bool? = nil
    var isComplete: Bool { known && !busy && isValid && (offset ?? 0) == 0 && maps.count == (total ?? maps.count) }
    var isValid: Bool {
        let count = total ?? maps.count, start = offset ?? 0
        // Bound untrusted integers before subtraction or addition.
        guard (0...32).contains(count), (0...32).contains(start), maps.count <= 32 else { return false }
        let shape = (start == 0 && maps.count == count) ||
            (start.isMultiple(of: 4) && start < count && maps.count == min(4, count - start))
        return shape && schemaVersion == 1 && coverage?.isValid != false && maps.count <= 32 && maps.allSatisfy(\.isValid) &&
            Set(maps.map(\.sessionID)).count == maps.count &&
            (0...32).contains(total ?? maps.count) && (0...32).contains(offset ?? 0) &&
            (offset ?? 0) + maps.count <= (total ?? maps.count) &&
            (!(known && !busy) || maps.count > 0 || (total ?? 0) == 0) &&
            (selectedSessionID.isEmpty || DeviceInstalledMap.safeSession(selectedSessionID))
    }
    func installed(mapID: String, manifestReceipt: String, signedManifestReceipt: String) -> DeviceInstalledMap? {
        guard isComplete, !manifestReceipt.isEmpty else { return nil }
        return maps.first { $0.isAvailable && $0.mapID == mapID && $0.manifestReceipt == manifestReceipt &&
            $0.signedManifestReceipt == signedManifestReceipt }
    }
    /// Whether the Bicino completed the installation of this exact signed map
    /// and shows it. A signed map's session ID is its signed manifest receipt.
    func shows(mapID: String, signedManifestReceipt: String) -> Bool {
        isComplete && selectedSessionID == signedManifestReceipt && maps.contains {
            $0.isAvailable && $0.sessionID == signedManifestReceipt && $0.mapID == mapID &&
                $0.signedManifestReceipt == signedManifestReceipt
        }
    }
    static func command(_ action: String, map: DeviceInstalledMap? = nil, requestID: String? = nil) -> Data? {
        if action == "select" || action == "remove" {
            guard let map, map.isValid else { return nil }
            return MapLibraryControlPacket.make(action: action, sessionID: map.sessionID,
                manifestReceipt: map.manifestReceipt, requestID: requestID)
        }
        return MapLibraryControlPacket.make(action: action)
    }
    /// Actionable text for a device library error code.
    static func errorDescription(_ code: String) -> String {
        switch code {
        case "library_in_use":
            return String(localized: "Your Bicino still needs this map as a backup. Switch to another map, then try again.")
        case "library_operation_pending":
            return String(localized: "A map installation on your Bicino is still pending. Resume it, or cancel the map installation, then try again.")
        case "library_policy_write":
            return String(localized: "Your Bicino could not save the map choice yet. It keeps the choice and retries; refresh to check.")
        case "library_owner":
            return String(localized: "Your Bicino is busy with another map task and updates its saved maps when it finishes. If this does not clear, restart your Bicino.")
        case "stream_settle_previous":
            return String(localized: "Your Bicino is still cleaning up the map it used before. Try again shortly, or choose that earlier map again first.")
        case "library_file", "library_integrity":
            return String(localized: "This map's copy on your Bicino needs repair.")
        case "library_storage_unavailable":
            return String(localized: "Your Bicino has no usable microSD card, so it cannot show or store maps. Insert or reseat the card, then restart your Bicino.")
        default:
            return String(localized: "Could not update the device maps. Refresh and try again.")
        }
    }
    /// Device upload refusals that need an SD-library action rather than a resume.
    static func requiresLibraryAction(_ error: Error) -> Bool {
        guard let platformError = error as? OfflineMapPlatformError,
              case .serverStatus(_, let body) = platformError else { return false }
        return ["library_full", "stream_sd_full", "stream_storage_unavailable",
                "stream_repair_requires_removal", "stream_session_conflict"]
            .contains { body.contains("\"\($0)\"") }
    }
}

// Connection-scoped snapshot assembly. A page is never reuse/removal authority
// until every entry belongs to the same revision and selection snapshot.
// While the device is busy or the next snapshot pages, Saved Maps keeps the
// last whole inventory instead of whichever four maps the latest page holds.
nonisolated struct DeviceMapLibraryPages {
    private var snapshot: DeviceMapLibrary?
    private var slots: [DeviceInstalledMap?] = []
    private var complete: DeviceMapLibrary?
    private var listed: [DeviceInstalledMap]?

    mutating func ingest(_ page: DeviceMapLibrary) -> (library: DeviceMapLibrary?, nextOffset: Int?) {
        guard page.isValid else { self = Self(); return (nil, nil) }
        guard page.known else { self = Self(); return (page, nil) }
        if page.busy {
            // A busy device reports one page from whatever offset it last
            // served. Inventory changes always bump the revision, so the
            // completed snapshot stays valid for when the same revision settles.
            snapshot = nil
            slots = []
            if (page.offset ?? 0) == 0, page.maps.count == (page.total ?? page.maps.count) {
                listed = page.maps
            }
            return (pending(page), nil)
        }
        let same: (DeviceMapLibrary, DeviceMapLibrary) -> Bool = { a, b in
            a.revision == b.revision && a.total == b.total && a.automatic == b.automatic &&
                a.error == b.error && a.selectedSessionID == b.selectedSessionID &&
                a.commandID == b.commandID && a.commandError == b.commandError && a.coverage == b.coverage
        }
        if page.isComplete {
            snapshot = nil
            slots = []
            complete = page
            listed = page.maps
            return (page, nil)
        }
        let offset = page.offset ?? 0
        if var complete, same(complete, page) {
            guard complete.maps[offset..<(offset + page.maps.count)].elementsEqual(page.maps) else {
                return restart(page)
            }
            // The file check behind the list ends without a new revision
            // unless it found a difference.
            complete.filesChecked = page.filesChecked
            self.complete = complete
            return (complete, nil)
        }
        if snapshot.map({ same($0, page) }) != true {
            complete = nil
            snapshot = page
            slots = Array(repeating: nil, count: page.total ?? page.maps.count)
        }
        // Reads and notifications can repeat or reorder the same four-map page.
        for (index, map) in page.maps.enumerated() {
            let slot = offset + index
            if let previous = slots[slot], previous != map { return restart(page) }
            slots[slot] = map
        }
        let maps = slots.compactMap { $0 }
        guard Set(maps.map(\.sessionID)).count == maps.count else { return restart(page) }
        if let missing = slots.firstIndex(of: nil) {
            return (pending(page), missing)
        }
        var result = page
        result.maps = maps
        result.offset = 0
        snapshot = nil
        slots = []
        complete = result
        listed = maps
        return (result, nil)
    }

    private mutating func restart(_ page: DeviceMapLibrary) -> (library: DeviceMapLibrary?, nextOffset: Int?) {
        snapshot = nil
        slots = []
        complete = nil
        return (pending(page), 0)
    }

    /// Display-only: never complete, so it cannot authorize reuse or removal.
    private func pending(_ page: DeviceMapLibrary) -> DeviceMapLibrary {
        DeviceMapLibrary(schemaVersion: 1, known: listed != nil, automatic: page.automatic,
            busy: true, revision: page.revision, error: page.error,
            selectedSessionID: page.selectedSessionID, maps: listed ?? [],
            commandID: page.commandID, commandError: page.commandError, coverage: page.coverage,
            filesChecked: page.filesChecked)
    }
}

/// What Saved Maps can say about the list of maps on the Bicino.
nonisolated enum DeviceMapListState: Equatable {
    /// No list to wait for: disconnected, or firmware without a map library.
    case none
    /// Connected, but this connection has no list yet.
    case checking
    /// A known list is changing.
    case updating
    /// The Bicino reported why it has no list.
    case failed
    case ready

    static func evaluate(library: DeviceMapLibrary?, isConnected: Bool, hasFreshStatus: Bool) -> Self {
        guard isConnected else { return .none }
        guard let library else { return hasFreshStatus ? .none : .checking }
        if library.isComplete { return .ready }
        if library.known { return .updating }
        return library.busy || library.error.isEmpty ? .checking : .failed
    }

    /// Whether an upload can start. It waits for the list: only the list tells
    /// whether the Bicino already holds the exact map, which then needs no
    /// upload at all.
    var allowsUpload: Bool { self == .ready || self == .none }
}

/// What a map's preview says about its copy on the Bicino.
nonisolated enum DeviceMapCopyState: Equatable {
    case needsRepair, saved, missing, checking, disconnected
    /// The Bicino has no list and none is coming, for example without a card.
    case unknown

    static func evaluate(installed: DeviceInstalledMap?, isActive: Bool, library: DeviceMapLibrary?,
                         isConnected: Bool, hasFreshStatus: Bool) -> Self {
        if installed?.isAvailable == false { return .needsRepair }
        if isActive { return .saved }
        guard isConnected else { return .disconnected }
        // A listed map stays listed while the list changes around it.
        if installed != nil { return library?.filesChecked == false ? .checking : .saved }
        switch DeviceMapListState.evaluate(library: library, isConnected: isConnected,
                                           hasFreshStatus: hasFreshStatus) {
        case .ready: return .missing
        case .checking, .updating: return .checking
        case .none, .failed: return .unknown
        }
    }
}

nonisolated struct MapTransferDeviceStatus: Decodable, Equatable {
    struct TransferError: Decodable, Equatable {
        let code: String?
        let message: String?
    }

    struct Activation: Decodable, Equatable {
        let status: String?
        let sequence: UInt32?
        let sessionId: String?
        let mapId: String?
        let step: Int?
        let steps: Int?
        let progress: Int?
        let error: TransferError?
        var ownerRecoveryCode: String? = nil
        var terminalCode: String? = nil
    }

    var selectionHealth: MapSelectionHealth? = nil
    var mapLibrary: DeviceMapLibrary? = nil
    var hasMapLibrary: Bool = false
    var activeRoot: String? = nil
    var mapOperationsV1: Bool? = nil
    let enabled: Bool?
    let activeMapId: String?
    let activeSessionId: String?
    var activeManifestReceipt: String? = nil
    var activeMapDisplayName: String? = nil
    var activeMapBoundsE7: [Int]? = nil
    var activeRendererFormat: Int? = nil
    var labelProfileVersion: Int? = nil
    var labelLanguages: [String]? = nil
    var fontAssetHealthy: Bool? = nil
    var poiProfileVersion: Int? = nil
    var poiIndexProfileVersion: Int? = nil
    var poiDataHealthy: Bool? = nil
    var poiIndexHealthy: Bool? = nil
    var contourLayerIncluded: Bool? = nil
    let activation: Activation?
    let protocols: [Int]?
    let streamFormatVersions: [Int]?
    let streamTrust: [String]?
    let firmwareVersion: String?
    let firmwareBuild: UInt32?
    let firmwareGitSha: String?
    /// Reader formats and features this firmware installs and draws. Older
    /// firmware omits it; see DeviceMapReaderCapabilityPolicy.
    var mapReader: OfflineMapReaderCapabilities? = nil

    var supportsBikeMapStreamV1: Bool {
        protocols?.contains(2) == true &&
            streamFormatVersions?.contains(1) == true
    }

    func supportsBikeMapStreamV1(trustCapability: String) -> Bool {
        supportsBikeMapStreamV1 && streamTrust?.contains(trustCapability) == true
    }
}


extension MapTransferDeviceStatus {
    private enum CodingKeys: String, CodingKey { case selectionHealth, mapLibrary, activeRoot, mapOperationsV1, enabled, activeMapId, activeSessionId, activeManifestReceipt, activeMapDisplayName, activeMapBoundsE7, activeRendererFormat, labelProfileVersion, labelLanguages, fontAssetHealthy, poiProfileVersion, poiIndexProfileVersion, poiDataHealthy, poiIndexHealthy, contourLayerIncluded, activation, protocols, streamFormatVersions, streamTrust, firmwareVersion, firmwareBuild, firmwareGitSha, mapReader }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        selectionHealth = try container.decodeIfPresent(MapSelectionHealth.self, forKey: .selectionHealth)
        mapLibrary = try? container.decodeIfPresent(DeviceMapLibrary.self, forKey: .mapLibrary)
        hasMapLibrary = container.contains(.mapLibrary)
        activeRoot = try container.decodeIfPresent(String.self, forKey: .activeRoot)
        mapOperationsV1 = try container.decodeIfPresent(Bool.self, forKey: .mapOperationsV1)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled)
        activeMapId = try container.decodeIfPresent(String.self, forKey: .activeMapId)
        activeSessionId = try container.decodeIfPresent(String.self, forKey: .activeSessionId)
        activeManifestReceipt = try container.decodeIfPresent(String.self, forKey: .activeManifestReceipt)
        activeMapDisplayName = try container.decodeIfPresent(String.self, forKey: .activeMapDisplayName)
        activeMapBoundsE7 = try container.decodeIfPresent([Int].self, forKey: .activeMapBoundsE7)
        // Renderer-layer fields are advisory: an unexpected shape from older
        // firmware must not reject an otherwise valid authenticated status.
        activeRendererFormat = try? container.decodeIfPresent(Int.self, forKey: .activeRendererFormat)
        labelProfileVersion = try? container.decodeIfPresent(Int.self, forKey: .labelProfileVersion)
        labelLanguages = try? container.decodeIfPresent([String].self, forKey: .labelLanguages)
        fontAssetHealthy = try? container.decodeIfPresent(Bool.self, forKey: .fontAssetHealthy)
        poiProfileVersion = try? container.decodeIfPresent(Int.self, forKey: .poiProfileVersion)
        poiIndexProfileVersion = try? container.decodeIfPresent(Int.self, forKey: .poiIndexProfileVersion)
        poiDataHealthy = try? container.decodeIfPresent(Bool.self, forKey: .poiDataHealthy)
        poiIndexHealthy = try? container.decodeIfPresent(Bool.self, forKey: .poiIndexHealthy)
        contourLayerIncluded = try? container.decodeIfPresent(Bool.self, forKey: .contourLayerIncluded)
        activation = try container.decodeIfPresent(Activation.self, forKey: .activation)
        protocols = try container.decodeIfPresent([Int].self, forKey: .protocols)
        streamFormatVersions = try container.decodeIfPresent([Int].self, forKey: .streamFormatVersions)
        streamTrust = try container.decodeIfPresent([String].self, forKey: .streamTrust)
        firmwareVersion = try container.decodeIfPresent(String.self, forKey: .firmwareVersion)
        firmwareBuild = try container.decodeIfPresent(UInt32.self, forKey: .firmwareBuild)
        firmwareGitSha = try container.decodeIfPresent(String.self, forKey: .firmwareGitSha)
        // A malformed report falls back to the renderer feature bits rather
        // than rejecting an otherwise valid authenticated status.
        mapReader = try? container.decodeIfPresent(
            OfflineMapReaderCapabilities.self, forKey: .mapReader
        )
        if mapLibrary?.isValid == false { mapLibrary = nil }
    }
}

nonisolated struct MapTransferActivationAcknowledgement: Decodable, Equatable {
    let sessionId: String?
    let sequence: UInt32?
}

nonisolated enum MapInstallProtocolSelection: Equatable {
    case streamV2
    case legacyArtifactRequired
}

nonisolated enum MapInstallProtocolRejection: String, Equatable {
    case notSignedStream = "not_signed_stream"
    case missingSignatureCapability = "missing_signature_capability"
    case deviceProtocolUnsupported = "device_protocol_unsupported"
    case signingKeyNotTrusted = "signing_key_not_trusted"
    case readerRequirementsUnsupported = "reader_requirements_unsupported"
    case deviceReaderUnsupported = "device_reader_unsupported"
    case deviceReaderUnknown = "device_reader_unknown"
    case firmwareIdentityIncomplete = "firmware_identity_incomplete"
    case firmwareIdentityMismatch = "firmware_identity_mismatch"
}

nonisolated struct MapInstallProtocolEvaluation: Equatable {
    let selection: MapInstallProtocolSelection
    let rejection: MapInstallProtocolRejection?

    static let streamV2 = Self(selection: .streamV2, rejection: nil)

    static func rejected(
        _ rejection: MapInstallProtocolRejection
    ) -> Self {
        Self(selection: .legacyArtifactRequired, rejection: rejection)
    }
}

nonisolated enum MapInstallProtocolSelector {
    static func select(
        isBikeMapStream: Bool,
        signatureTrustCapability: String? = nil,
        readerRequirements: OfflineMapReaderRequirements? = nil,
        compatibilityContract: Int? = nil,
        deviceReaderCapabilities: OfflineMapReaderCapabilities? = nil,
        requiredFirmwareVersion: String? = nil,
        requiredFirmwareBuild: UInt32? = nil,
        requiredFirmwareGitSha: String? = nil,
        containsTerrain: Bool = false,
        supportsTerrainExperiments: Bool = false,
        deviceStatus: MapTransferDeviceStatus
    ) -> MapInstallProtocolSelection {
        evaluate(
            isBikeMapStream: isBikeMapStream,
            signatureTrustCapability: signatureTrustCapability,
            readerRequirements: readerRequirements,
            compatibilityContract: compatibilityContract,
            deviceReaderCapabilities: deviceReaderCapabilities,
            requiredFirmwareVersion: requiredFirmwareVersion,
            requiredFirmwareBuild: requiredFirmwareBuild,
            requiredFirmwareGitSha: requiredFirmwareGitSha,
            containsTerrain: containsTerrain,
            supportsTerrainExperiments: supportsTerrainExperiments,
            deviceStatus: deviceStatus
        ).selection
    }

    /// `compatibilityContract` comes only from the verified signed manifest and
    /// `deviceReaderCapabilities` from the pinned transfer status (or the
    /// legacy feature bits). A durable map installs wherever those and the
    /// device trust cover it; firmware identities from delivery metadata are
    /// ignored. Maps outside the contract keep their exact-firmware rule.
    static func evaluate(
        isBikeMapStream: Bool,
        signatureTrustCapability: String? = nil,
        readerRequirements: OfflineMapReaderRequirements? = nil,
        compatibilityContract: Int? = nil,
        deviceReaderCapabilities: OfflineMapReaderCapabilities? = nil,
        requiredFirmwareVersion: String? = nil,
        requiredFirmwareBuild: UInt32? = nil,
        requiredFirmwareGitSha: String? = nil,
        containsTerrain: Bool = false,
        supportsTerrainExperiments: Bool = false,
        deviceStatus: MapTransferDeviceStatus
    ) -> MapInstallProtocolEvaluation {
        guard isBikeMapStream else {
            return .rejected(.notSignedStream)
        }
        guard let signatureTrustCapability else {
            return .rejected(.missingSignatureCapability)
        }
        guard deviceStatus.supportsBikeMapStreamV1 else {
            return .rejected(.deviceProtocolUnsupported)
        }
        guard deviceStatus.streamTrust?.contains(signatureTrustCapability) == true else {
            return .rejected(.signingKeyNotTrusted)
        }
        guard let readerRequirements,
              readerRequirements.streamFormat == OfflineMapArtifact.bikeMapStreamFormat,
              OfflineMapReaderCompatibilityPolicy.supports(readerRequirements) else {
            return .rejected(.readerRequirementsUnsupported)
        }
        if let deviceReaderCapabilities {
            guard OfflineMapReaderCompatibilityPolicy.supports(
                readerRequirements,
                capabilities: deviceReaderCapabilities
            ) else {
                return .rejected(.deviceReaderUnsupported)
            }
        } else if compatibilityContract != nil {
            return .rejected(.deviceReaderUnknown)
        }
        // A durable map's optional terrain layer installs on every firmware
        // that reports mapReader. Older firmware, and any map outside the
        // contract, needs the terrain experiment to accept terrain files.
        if containsTerrain && !supportsTerrainExperiments &&
            (compatibilityContract == nil || deviceStatus.mapReader == nil) {
            return .rejected(.deviceReaderUnsupported)
        }
        if compatibilityContract != nil {
            return .streamV2
        }
        let deviceRequirements = (
            requiredFirmwareVersion,
            requiredFirmwareBuild,
            requiredFirmwareGitSha
        )
        if deviceRequirements.0 == nil && deviceRequirements.1 == nil &&
            deviceRequirements.2 == nil {
            return .streamV2
        }
        guard let requiredVersion = deviceRequirements.0,
              let requiredBuild = deviceRequirements.1,
              let requiredGitSHA = deviceRequirements.2 else {
            return .rejected(.firmwareIdentityIncomplete)
        }
        guard deviceStatus.firmwareVersion == requiredVersion,
              deviceStatus.firmwareBuild == requiredBuild,
              deviceStatus.firmwareGitSha == requiredGitSHA else {
            return .rejected(.firmwareIdentityMismatch)
        }
        return .streamV2
    }
}

/// Renderer feature bits from the BLE capability exchange, for firmware that
/// predates the `mapReader` report. They only gate the attempt: the firmware
/// parser still refuses any target it cannot read before writing a payload.
nonisolated struct LegacyDeviceRendererFeatures: Equatable, Sendable {
    let streetLabels: Bool
    let buildings3D: Bool
    let contours: Bool
    let mapPois: Bool
}

nonisolated enum DeviceMapReaderCapabilityPolicy {
    /// The firmware's own report when present; otherwise the reader implied
    /// by the renderer feature bits of firmware that predates the report.
    static func capabilities(
        reported: OfflineMapReaderCapabilities?,
        legacyFeatures: LegacyDeviceRendererFeatures?
    ) -> OfflineMapReaderCapabilities? {
        // A later report schema is not this app's to interpret, but the
        // renderer feature bits still describe what that firmware reads.
        if let reported, reported.schemaVersion == 1 { return reported }
        return legacyFeatures.map(legacy)
    }

    /// Mirrors SavedMapRendererCompatibilityPolicy: each renderer target needs
    /// exactly the feature readers that its signed manifest can declare.
    static func legacy(
        _ features: LegacyDeviceRendererFeatures
    ) -> OfflineMapReaderCapabilities {
        var formats = [1]
        var names: [String] = []
        if features.streetLabels {
            formats.append(2)
            names.append("street-labels")
        }
        if features.buildings3D { names.append("3d-buildings") }
        if features.contours { names.append("contours") }
        if features.mapPois { names.append("map-pois") }
        if features.streetLabels && features.buildings3D {
            formats.append(3)
            if features.contours { formats.append(4) }
            if features.mapPois { formats.append(5) }
        }
        return OfflineMapReaderCapabilities(
            schemaVersion: 1,
            streamFormats: OfflineMapReaderCapabilities.current.streamFormats,
            renderers: [
                .init(renderer: "esp32-fmb", formatVersions: formats,
                      features: names.sorted()),
            ]
        )
    }
}

struct OfflineMapPackArchive {
    let url: URL
    let entries: [OfflineMapPackEntry]

    nonisolated var manifestEntry: OfflineMapPackEntry? {
        entries.first { $0.path == "manifest.json" }
    }

    nonisolated var mapFileEntries: [OfflineMapPackEntry] {
        entries.filter { $0.path.hasPrefix("VECTMAP/") }
    }

    nonisolated init(url: URL) throws {
        self.url = url
        self.entries = try Self.readEntries(url: url)
        guard manifestEntry != nil else {
            throw OfflineMapPlatformError.invalidPack("manifest.json is missing")
        }
        guard !mapFileEntries.isEmpty else {
            throw OfflineMapPlatformError.invalidPack("no VECTMAP files found")
        }
    }

    nonisolated func data(for entry: OfflineMapPackEntry) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: entry.offset)
        let data = try handle.read(upToCount: entry.byteCount) ?? Data()
        guard data.count == entry.byteCount else {
            throw OfflineMapPlatformError.invalidPack("truncated entry \(entry.path)")
        }
        return data
    }

    nonisolated func manifest() throws -> OfflineMapPackManifest {
        guard let manifestEntry else {
            throw OfflineMapPlatformError.invalidPack("manifest.json is missing")
        }
        return try JSONDecoder().decode(OfflineMapPackManifest.self, from: data(for: manifestEntry))
    }

    nonisolated func previewImageData() -> Data? {
        guard let manifest = try? manifest(),
              let preview = OfflineMapPackPreviewReader.validPreview(manifest.preview) else {
            return nil
        }
        if let entry = entries.first(where: { $0.path == preview.path }),
           entry.byteCount <= OfflineMapPackPreviewReader.maximumImageBytes,
           let data = try? data(for: entry),
           OfflineMapPackPreviewReader.isValidPNG(
               data,
               expectedWidth: preview.width,
               expectedHeight: preview.height
           ) {
            return data
        }
        return OfflineMapPackPreviewReader.inlineImageData(preview)
    }

    nonisolated func validate(expectedMapId: String) throws {
        try Task.checkCancellation()
        let manifest = try manifest()
        guard manifest.mapId == expectedMapId else {
            throw OfflineMapPlatformError.invalidPack(
                "manifest mapId \(manifest.mapId ?? "missing") does not match \(expectedMapId)"
            )
        }
        guard let files = manifest.files, !files.isEmpty else {
            throw OfflineMapPlatformError.invalidPack("manifest contains no file hashes")
        }
        let declaredPaths = Set(files.map(\.path))
        let archivePaths = Set(mapFileEntries.map(\.path))
        guard declaredPaths.count == files.count,
              archivePaths.count == mapFileEntries.count,
              declaredPaths == archivePaths else {
            throw OfflineMapPlatformError.invalidPack("manifest file list does not match the archive")
        }
        let entriesByPath = Dictionary(uniqueKeysWithValues: mapFileEntries.map { ($0.path, $0) })
        for file in files {
            try Task.checkCancellation()
            guard let entry = entriesByPath[file.path], file.bytes == entry.byteCount else {
                throw OfflineMapPlatformError.invalidPack("file size mismatch for \(file.path)")
            }
            let actualHash = try sha256Hex(for: entry)
            guard file.sha256.count == 64,
                  file.sha256.allSatisfy({ $0.isHexDigit }),
                  actualHash == file.sha256.lowercased() else {
                throw OfflineMapPlatformError.invalidPack("file hash mismatch for \(file.path)")
            }
        }
    }

    private nonisolated func sha256Hex(for entry: OfflineMapPackEntry) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: entry.offset)
        var remaining = entry.byteCount
        var hasher = SHA256()
        while remaining > 0 {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: min(remaining, 1_048_576)) ?? Data()
            guard !chunk.isEmpty else {
                throw OfflineMapPlatformError.invalidPack("truncated entry \(entry.path)")
            }
            hasher.update(data: chunk)
            remaining -= chunk.count
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func readEntries(url: URL) throws -> [OfflineMapPackEntry] {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let fileSize = (attributes[.size] as? NSNumber)?.uint64Value else {
            throw OfflineMapPlatformError.invalidPack("file size unavailable")
        }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var offset: UInt64 = 0
        var entries: [OfflineMapPackEntry] = []

        while offset + 4 <= fileSize {
            try handle.seek(toOffset: offset)
            let signatureData = try handle.read(upToCount: 4) ?? Data()
            guard signatureData.count == 4 else { break }
            let signature = signatureData.uint32LE(at: 0)
            if signature == 0x0201_4B50 || signature == 0x0605_4B50 {
                break
            }
            guard signature == 0x0403_4B50 else {
                throw OfflineMapPlatformError.invalidPack("unexpected zip header")
            }

            let header = try handle.read(upToCount: 26) ?? Data()
            guard header.count == 26 else {
                throw OfflineMapPlatformError.invalidPack("truncated local header")
            }

            let flags = header.uint16LE(at: 2)
            let compression = header.uint16LE(at: 4)
            let crc32 = header.uint32LE(at: 10)
            let compressedSize = UInt64(header.uint32LE(at: 14))
            let uncompressedSize = UInt64(header.uint32LE(at: 18))
            let nameLength = Int(header.uint16LE(at: 22))
            let extraLength = UInt64(header.uint16LE(at: 24))

            guard flags & 0x0008 == 0 else {
                throw OfflineMapPlatformError.invalidPack("zip data descriptors are unsupported")
            }
            guard compression == 0 else {
                let nameData = try handle.read(upToCount: nameLength) ?? Data()
                let path = String(data: nameData, encoding: .utf8) ?? "unknown"
                throw OfflineMapPlatformError.unsupportedPackCompression(path)
            }
            guard compressedSize == uncompressedSize,
                  compressedSize <= UInt64(Int.max) else {
                throw OfflineMapPlatformError.invalidPack("entry size is invalid")
            }

            let nameData = try handle.read(upToCount: nameLength) ?? Data()
            guard nameData.count == nameLength,
                  let path = String(data: nameData, encoding: .utf8) else {
                throw OfflineMapPlatformError.invalidPack("entry name is invalid")
            }
            guard isSafePackPath(path) else {
                throw OfflineMapPlatformError.invalidPack("unsafe entry path \(path)")
            }

            let dataOffset = offset + 30 + UInt64(nameLength) + extraLength
            guard dataOffset + compressedSize <= fileSize else {
                throw OfflineMapPlatformError.invalidPack("entry extends past end of file")
            }

            if !path.hasSuffix("/") {
                entries.append(OfflineMapPackEntry(
                    path: path,
                    offset: dataOffset,
                    byteCount: Int(compressedSize),
                    crc32: crc32
                ))
            }
            offset = dataOffset + compressedSize
        }

        return entries
    }

    private nonisolated static func isSafePackPath(_ path: String) -> Bool {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.contains("\\"),
              !path.contains("//"),
              !path.contains("..") else {
            return false
        }
        if path == "manifest.json" ||
            path == "preview.png" ||
            path == "ATTRIBUTION.txt" ||
            path.hasPrefix("LICENSES/") {
            return true
        }
        guard path.hasPrefix("VECTMAP/") else {
            return false
        }
        return path.split(separator: "/").allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." && !part.hasPrefix(".")
        }
    }
}

nonisolated enum OfflineMapPackCompatibilityArchive {
    private static let filenamePrefix = "bike-map-device-"
    private static let activePathsLock = NSLock()
    nonisolated(unsafe) private static var activePaths: Set<String> = []

    private struct CentralDirectoryEntry {
        let name: Data
        let byteCount: UInt32
        let crc32: UInt32
        let localHeaderOffset: UInt32
    }

    static func make(
        from archive: OfflineMapPackArchive,
        in directory: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        let entries = archive.entries.filter { $0.path != "preview.png" }
        guard entries.contains(where: { $0.path == "manifest.json" }),
              entries.contains(where: { $0.path.hasPrefix("VECTMAP/") }),
              Set(entries.map(\.path)).count == entries.count,
              entries.count <= Int(UInt16.max) else {
            throw OfflineMapPlatformError.invalidPack(
                "compatibility archive has invalid entries"
            )
        }

        let outputURL = directory
            .appendingPathComponent("\(filenamePrefix)\(UUID().uuidString).zip")
        activePathsLock.lock()
        let created = FileManager.default.createFile(
            atPath: outputURL.path,
            contents: nil
        )
        if created {
            activePaths.insert(outputURL.standardizedFileURL.path)
        }
        activePathsLock.unlock()
        guard created else {
            throw OfflineMapPlatformError.invalidPack(
                "compatibility archive could not be created"
            )
        }

        do {
            let input = try FileHandle(forReadingFrom: archive.url)
            let output = try FileHandle(forWritingTo: outputURL)
            defer {
                try? input.close()
                try? output.close()
            }

            var outputOffset: UInt64 = 0
            var directoryEntries: [CentralDirectoryEntry] = []
            directoryEntries.reserveCapacity(entries.count)

            for entry in entries {
                try Task.checkCancellation()
                let name = Data(entry.path.utf8)
                guard !name.isEmpty,
                      name.count <= Int(UInt16.max),
                      entry.byteCount >= 0,
                      UInt64(entry.byteCount) <= UInt64(UInt32.max),
                      outputOffset <= UInt64(UInt32.max) else {
                    throw OfflineMapPlatformError.invalidPack(
                        "compatibility archive entry is too large"
                    )
                }

                let byteCount = UInt32(entry.byteCount)
                var localHeader = Data()
                appendUInt32LE(0x0403_4B50, to: &localHeader)
                appendUInt16LE(20, to: &localHeader)
                appendUInt16LE(0, to: &localHeader)
                appendUInt16LE(0, to: &localHeader)
                appendUInt16LE(0, to: &localHeader)
                appendUInt16LE(0, to: &localHeader)
                appendUInt32LE(entry.crc32, to: &localHeader)
                appendUInt32LE(byteCount, to: &localHeader)
                appendUInt32LE(byteCount, to: &localHeader)
                appendUInt16LE(UInt16(name.count), to: &localHeader)
                appendUInt16LE(0, to: &localHeader)
                try output.write(contentsOf: localHeader)
                try output.write(contentsOf: name)

                let localHeaderOffset = UInt32(outputOffset)
                outputOffset += UInt64(localHeader.count + name.count)
                try input.seek(toOffset: entry.offset)
                var remaining = entry.byteCount
                while remaining > 0 {
                    try Task.checkCancellation()
                    let chunk = try input.read(
                        upToCount: min(remaining, 1_048_576)
                    ) ?? Data()
                    guard !chunk.isEmpty else {
                        throw OfflineMapPlatformError.invalidPack(
                            "truncated entry \(entry.path)"
                        )
                    }
                    try output.write(contentsOf: chunk)
                    remaining -= chunk.count
                    outputOffset += UInt64(chunk.count)
                }

                directoryEntries.append(CentralDirectoryEntry(
                    name: name,
                    byteCount: byteCount,
                    crc32: entry.crc32,
                    localHeaderOffset: localHeaderOffset
                ))
            }

            guard outputOffset <= UInt64(UInt32.max) else {
                throw OfflineMapPlatformError.invalidPack(
                    "compatibility archive is too large"
                )
            }
            let directoryOffset = UInt32(outputOffset)
            for entry in directoryEntries {
                try Task.checkCancellation()
                var centralHeader = Data()
                appendUInt32LE(0x0201_4B50, to: &centralHeader)
                appendUInt16LE(0x0314, to: &centralHeader)
                appendUInt16LE(20, to: &centralHeader)
                appendUInt16LE(0, to: &centralHeader)
                appendUInt16LE(0, to: &centralHeader)
                appendUInt16LE(0, to: &centralHeader)
                appendUInt16LE(0, to: &centralHeader)
                appendUInt32LE(entry.crc32, to: &centralHeader)
                appendUInt32LE(entry.byteCount, to: &centralHeader)
                appendUInt32LE(entry.byteCount, to: &centralHeader)
                appendUInt16LE(UInt16(entry.name.count), to: &centralHeader)
                appendUInt16LE(0, to: &centralHeader)
                appendUInt16LE(0, to: &centralHeader)
                appendUInt16LE(0, to: &centralHeader)
                appendUInt16LE(0, to: &centralHeader)
                appendUInt32LE(UInt32(0o100644) << 16, to: &centralHeader)
                appendUInt32LE(entry.localHeaderOffset, to: &centralHeader)
                try output.write(contentsOf: centralHeader)
                try output.write(contentsOf: entry.name)
                outputOffset += UInt64(centralHeader.count + entry.name.count)
            }

            let directorySize = outputOffset - UInt64(directoryOffset)
            guard directorySize <= UInt64(UInt32.max),
                  outputOffset <= UInt64(UInt32.max) else {
                throw OfflineMapPlatformError.invalidPack(
                    "compatibility archive directory is too large"
                )
            }
            var endRecord = Data()
            appendUInt32LE(0x0605_4B50, to: &endRecord)
            appendUInt16LE(0, to: &endRecord)
            appendUInt16LE(0, to: &endRecord)
            appendUInt16LE(UInt16(directoryEntries.count), to: &endRecord)
            appendUInt16LE(UInt16(directoryEntries.count), to: &endRecord)
            appendUInt32LE(UInt32(directorySize), to: &endRecord)
            appendUInt32LE(directoryOffset, to: &endRecord)
            appendUInt16LE(0, to: &endRecord)
            try output.write(contentsOf: endRecord)
            try output.synchronize()
        } catch {
            remove(outputURL)
            throw error
        }
        return outputURL
    }

    static func remove(_ url: URL) {
        activePathsLock.lock()
        activePaths.remove(url.standardizedFileURL.path)
        activePathsLock.unlock()
        try? FileManager.default.removeItem(at: url)
    }

    static func removeOrphans(in temporaryDirectory: URL = FileManager.default.temporaryDirectory) {
        let fileManager = FileManager.default
        let candidates = (try? fileManager.contentsOfDirectory(
            at: temporaryDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        activePathsLock.lock()
        let protectedPaths = activePaths
        activePathsLock.unlock()
        for candidate in candidates where
            candidate.lastPathComponent.hasPrefix(filenamePrefix) &&
            candidate.pathExtension.lowercased() == "zip" &&
            !protectedPaths.contains(candidate.standardizedFileURL.path) {
            try? fileManager.removeItem(at: candidate)
        }
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8(value >> 8))
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 24) & 0xff))
    }
}

nonisolated enum OfflineMapPackPreviewReader {
    static let maximumImageBytes = 512 * 1024
    private static let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    static func imageData(for packURL: URL) -> Data? {
        content(for: packURL)?.imageData
    }

    static func content(for packURL: URL) -> OfflineMapPackPreviewContent? {
        switch packURL.pathExtension.lowercased() {
        case "zip":
            guard let archive = try? OfflineMapPackArchive(url: packURL),
                  let manifest = try? archive.manifest() else {
                return nil
            }
            return OfflineMapPackPreviewContent(
                imageData: archive.previewImageData(),
                bounds: manifest.previewBounds
            )
        case "bmap":
            guard let manifestData = streamManifestData(for: packURL),
                  let manifest = try? JSONDecoder().decode(
                    OfflineMapPackManifest.self,
                    from: manifestData
                  ) else {
                return nil
            }
            return OfflineMapPackPreviewContent(
                imageData: imageData(from: manifest),
                bounds: manifest.previewBounds
            )
        default:
            return nil
        }
    }

    static func manifest(for packURL: URL) -> OfflineMapPackManifest? {
        switch packURL.pathExtension.lowercased() {
        case "zip":
            guard let archive = try? OfflineMapPackArchive(url: packURL) else { return nil }
            return try? archive.manifest()
        case "bmap":
            guard let data = streamManifestData(for: packURL) else { return nil }
            return try? JSONDecoder().decode(OfflineMapPackManifest.self, from: data)
        default:
            return nil
        }
    }

    static func imageData(fromManifestData data: Data) -> Data? {
        guard data.count <= BikeMapStreamFormat.maximumManifestBytes,
              let manifest = try? JSONDecoder().decode(OfflineMapPackManifest.self, from: data) else {
            return nil
        }
        return imageData(from: manifest)
    }

    private static func imageData(from manifest: OfflineMapPackManifest) -> Data? {
        guard let preview = validPreview(manifest.preview) else { return nil }
        return inlineImageData(preview)
    }

    static func validPreview(
        _ preview: OfflineMapPackManifest.Preview?
    ) -> OfflineMapPackManifest.Preview? {
        guard let preview,
              preview.type == "boundary-png",
              preview.path == "preview.png",
              (1...512).contains(preview.width),
              (1...512).contains(preview.height) else {
            return nil
        }
        return preview
    }

    static func inlineImageData(_ preview: OfflineMapPackManifest.Preview) -> Data? {
        guard let encoded = preview.dataBase64,
              encoded.utf8.count <= maximumImageBytes * 2,
              let data = Data(base64Encoded: encoded),
              isValidPNG(
                  data,
                  expectedWidth: preview.width,
                  expectedHeight: preview.height
              ) else {
            return nil
        }
        return data
    }

    static func isValidPNG(
        _ data: Data,
        expectedWidth: Int,
        expectedHeight: Int
    ) -> Bool {
        guard data.count >= 33,
              data.count <= maximumImageBytes,
              data.starts(with: pngSignature),
              data.uint32BE(at: 8) == 13,
              data.subdata(in: 12..<16) == Data("IHDR".utf8) else {
            return false
        }
        return data.uint32BE(at: 16) == UInt32(expectedWidth) &&
            data.uint32BE(at: 20) == UInt32(expectedHeight)
    }

    private static func streamManifestData(for url: URL) -> Data? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true,
              let fileSize = values.fileSize,
              fileSize >= BikeMapStreamFormat.fixedHeaderBytes,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }

        do {
            let headerData = try readExactly(
                BikeMapStreamFormat.fixedHeaderBytes,
                from: handle
            )
            let header = try BikeMapStreamFormat.parseHeader(headerData)
            _ = try BikeMapStreamFormat.layout(
                header: header,
                contentBytes: UInt64(fileSize)
            )
            return try readExactly(Int(header.manifestBytes), from: handle)
        } catch {
            return nil
        }
    }

    private static func readExactly(_ count: Int, from handle: FileHandle) throws -> Data {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            let chunk = try handle.read(upToCount: count - data.count) ?? Data()
            guard !chunk.isEmpty else {
                throw OfflineMapPlatformError.invalidPack("map preview manifest is truncated")
            }
            data.append(chunk)
        }
        return data
    }
}

struct MapTransferDeviceClient {
    let baseURL: URL
    var sessionToken: String? = nil
    let session: URLSession
    var recoveryRetryNanoseconds: UInt64 = 2_000_000_000

    nonisolated func upload(
        archive: OfflineMapPackArchive,
        sessionId: String,
        progress: @escaping @MainActor (_ completed: Int, _ total: Int, _ path: String, _ didUpload: Bool) -> Void
    ) async throws {
        guard let manifest = archive.manifestEntry else {
            throw OfflineMapPlatformError.invalidPack("manifest.json is missing")
        }

        let uploadEntries = [manifest] + archive.mapFileEntries.sorted { $0.path < $1.path }
        for (index, entry) in uploadEntries.enumerated() {
            if try await stagedByteCount(sessionId: sessionId, path: entry.path) == entry.byteCount {
                await progress(index + 1, uploadEntries.count, entry.path, false)
                continue
            }
            let data = try archive.data(for: entry)
            try await put(sessionId: sessionId, path: entry.path, data: data)
            await progress(index + 1, uploadEntries.count, entry.path, true)
        }
    }

    nonisolated func uploadArchiveInBackground(
        archiveURL: URL,
        sessionId: String,
        descriptor: BackgroundMapUploadDescriptor,
        onTaskStarted: @escaping @MainActor (Int) -> Void = { _ in },
        progress: @escaping @MainActor (_ completedBytes: Int64, _ totalBytes: Int64) -> Void
    ) async throws {
        let values = try archiveURL.resourceValues(forKeys: [.fileSizeKey])
        guard let fileSize = values.fileSize, fileSize > 0 else {
            throw OfflineMapPlatformError.invalidPack("archive size is unavailable")
        }
        if try await stagedByteCount(sessionId: sessionId, path: "pack.zip") == fileSize {
            await progress(Int64(fileSize), Int64(fileSize))
            return
        }

        let request = Self.archiveUploadRequest(
            baseURL: baseURL,
            sessionId: sessionId,
            sessionToken: sessionToken
        )

#if os(iOS)
        try await BackgroundMapUploadCoordinator.shared.upload(
            request: request,
            fileURL: archiveURL,
            expectedBytes: Int64(fileSize),
            descriptor: descriptor,
            onTaskStarted: onTaskStarted,
            progress: progress
        )
#else
        let response = try await session.upload(for: request, fromFile: archiveURL)
        try Self.validate(response: response.1, body: response.0)
        await progress(Int64(fileSize), Int64(fileSize))
#endif
    }

    nonisolated func uploadStreamInBackground(
        artifact: VerifiedBikeMapArtifact,
        sessionId: String,
        descriptor: BackgroundMapUploadDescriptor,
        onTaskStarted: @escaping @MainActor (Int) -> Void = { _ in },
        isBindingCurrent: (@MainActor () -> Bool)? = nil,
        progress: @escaping @MainActor (_ completedBytes: Int64, _ totalBytes: Int64) -> Void
    ) async throws {
        var request = Self.streamUploadRequest(
            baseURL: baseURL,
            sessionId: sessionId,
            sessionToken: sessionToken,
            contentLength: artifact.bytes
        )

        if descriptor.operationID != nil && !descriptor.hasDurableIdentity {
            throw OfflineMapPlatformError.invalidResponse
        }
        if let operationID = descriptor.operationID, descriptor.hasDurableIdentity {
            guard let deviceID = descriptor.deviceID, let appNamespace = descriptor.appNamespace,
                  let uploadAttemptID = descriptor.uploadAttemptID else {
                throw OfflineMapPlatformError.invalidResponse
            }
            guard let admissionRevision = descriptor.operationAdmissionRevision,
                  let admissionEpoch = descriptor.operationAdmissionEpoch,
                  DeviceMapOperationReceipt.isLowerHex(admissionEpoch, count: 32) else {
                throw OfflineMapPlatformError.invalidResponse
            }
            try DeviceMapOperationStore.shared.beginUpload(
                operationID: operationID, deviceID: deviceID,
                appNamespace: appNamespace, uploadAttemptID: uploadAttemptID
            )
            request.setValue(
                operationID.uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                forHTTPHeaderField: "X-Map-Operation-ID"
            )
            request.setValue(artifact.sha256, forHTTPHeaderField: "X-Map-Stream-SHA256")
            request.setValue(String(admissionRevision), forHTTPHeaderField: "X-Map-Operation-Admission-Revision")
            request.setValue(admissionEpoch, forHTTPHeaderField: "X-Map-Operation-Admission-Epoch")
        }

#if os(iOS)
        try await BackgroundMapUploadCoordinator.shared.upload(
            request: request,
            fileURL: artifact.url,
            expectedBytes: artifact.bytes,
            descriptor: descriptor,
            onTaskStarted: onTaskStarted,
            isBindingCurrent: isBindingCurrent,
            progress: progress
        )
#else
        await onTaskStarted(0)
        do {
            let response = try await session.upload(for: request, fromFile: artifact.url)
            if descriptor.hasDurableIdentity, let operationID = descriptor.operationID,
               let deviceID = descriptor.deviceID, let namespace = descriptor.appNamespace,
               let attemptID = descriptor.uploadAttemptID {
                guard try DeviceMapOperationStore.shared.completeUpload(
                    operationID: operationID, deviceID: deviceID, appNamespace: namespace,
                    mapID: descriptor.mapID, sessionID: descriptor.sessionID, uploadAttemptID: attemptID,
                    responseBody: response.0, httpStatus: (response.1 as? HTTPURLResponse)?.statusCode,
                    errorCode: nil
                ) else { throw DeviceMapOperationStore.StoreError.conflict }
            }
            try Self.validate(response: response.1, body: response.0)
            await progress(artifact.bytes, artifact.bytes)
        } catch {
            if descriptor.hasDurableIdentity, let operationID = descriptor.operationID,
               let deviceID = descriptor.deviceID, let namespace = descriptor.appNamespace,
               let attemptID = descriptor.uploadAttemptID {
                _ = try DeviceMapOperationStore.shared.completeUpload(
                    operationID: operationID, deviceID: deviceID, appNamespace: namespace,
                    mapID: descriptor.mapID, sessionID: descriptor.sessionID, uploadAttemptID: attemptID,
                    responseBody: Data(), httpStatus: nil, errorCode: (error as NSError).code
                )
            }
            throw error
        }
#endif
    }

    nonisolated func activate(sessionId: String) async throws -> UInt32? {
        var request = URLRequest(url: Self.uploadURL(
            baseURL: baseURL,
            sessionId: sessionId,
            relativePath: "activate"
        ))
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        authorize(&request)
        let data = try await send(request: request, data: nil)
        let acknowledgement = try JSONDecoder().decode(
            MapTransferActivationAcknowledgement.self,
            from: data
        )
        guard acknowledgement.sessionId == nil ||
                acknowledgement.sessionId == sessionId else {
            throw OfflineMapPlatformError.invalidResponse
        }
        return acknowledgement.sequence
    }

    nonisolated func status() async throws -> MapTransferDeviceStatus {
        var request = URLRequest(url: Self.statusURL(baseURL: baseURL))
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 2
        authorize(&request)
        let data = try await send(request: request, data: nil)
        return try JSONDecoder().decode(MapTransferDeviceStatus.self, from: data)
    }

    nonisolated func operationAdmission() async throws -> DeviceMapOperationAdmission {
        var request = URLRequest(url: baseURL.appendingPathComponent("map-transfer/operations/admission"))
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 2
        authorize(&request)
        let data = try await send(request: request, data: nil)
        guard data.count <= 4096 else { throw OfflineMapPlatformError.invalidResponse }
        return try JSONDecoder().decode(DeviceMapOperationAdmission.self, from: data)
    }

    nonisolated func acknowledgeOperation(operationID: String) async throws {
        guard DeviceMapOperationReceipt.isLowerHex(operationID, count: 32) else {
            throw OfflineMapPlatformError.invalidResponse
        }
        var request = URLRequest(url: baseURL.appendingPathComponent("map-transfer/operations/" + operationID + "/acknowledge"))
        request.httpMethod = "POST"
        request.setValue("0", forHTTPHeaderField: "Content-Length")
        request.timeoutInterval = 2
        authorize(&request)
        _ = try await send(request: request, data: Data())
    }

    nonisolated func commitOperation(operationID: String, streamSHA256: String) async throws -> DeviceMapOperationReceipt {
        try await controlOperation(operationID: operationID, streamSHA256: streamSHA256, action: .commit)
    }

    nonisolated func cancelOperation(record: DeviceMapOperationRecord) async throws -> DeviceMapOperationReceipt {
        try await controlOperation(operationID: record.wireOperationID, streamSHA256: record.streamSHA256,
                                   action: .cancel, cancellationIdentity: record)
    }

    private nonisolated func controlOperation(operationID: String, streamSHA256: String,
                                              action: DeviceMapOperationControlAction,
                                              cancellationIdentity: DeviceMapOperationRecord? = nil) async throws -> DeviceMapOperationReceipt {
        guard DeviceMapOperationReceipt.isLowerHex(operationID, count: 32),
              DeviceMapOperationReceipt.isLowerHex(streamSHA256, count: 64),
              action == .commit || action == .cancel else { throw OfflineMapPlatformError.invalidResponse }
        var request = URLRequest(url: baseURL.appendingPathComponent("map-transfer/operations/" + operationID + "/" + action.rawValue))
        request.httpMethod = "POST"
        request.setValue("0", forHTTPHeaderField: "Content-Length")
        request.setValue(operationID, forHTTPHeaderField: "X-Map-Operation-ID")
        request.setValue(streamSHA256, forHTTPHeaderField: "X-Map-Stream-SHA256")
        if action == .cancel {
            guard let record = cancellationIdentity, let epoch = record.admissionEpoch,
                  let revision = record.admissionRevision,
                  DeviceMapOperationReceipt.isLowerHex(epoch, count: 32),
                  DeviceMapOperationReceipt.isLowerHex(record.manifestReceipt, count: 64),
                  DeviceMapOperationReceipt.isLowerHex(record.signedManifestReceipt, count: 64),
                  [record.sessionID, record.mapID].allSatisfy({
                      !$0.isEmpty && $0.utf8.count <= 128 && !$0.contains("\r") && !$0.contains("\n")
                  }) else { throw OfflineMapPlatformError.invalidResponse }
            request.setValue(record.sessionID, forHTTPHeaderField: "X-Map-Content-Session")
            request.setValue(record.mapID, forHTTPHeaderField: "X-Map-Map-ID")
            request.setValue(record.manifestReceipt, forHTTPHeaderField: "X-Map-Manifest-Receipt")
            request.setValue(record.signedManifestReceipt, forHTTPHeaderField: "X-Map-Signed-Manifest-Receipt")
            request.setValue(String(record.streamBytes), forHTTPHeaderField: "X-Map-Stream-Bytes")
            request.setValue(epoch, forHTTPHeaderField: "X-Map-Operation-Admission-Epoch")
            request.setValue(String(revision), forHTTPHeaderField: "X-Map-Operation-Admission-Revision")
        }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 2
        authorize(&request)
        let response = try await session.upload(for: request, from: Data())
        guard let http = response.1 as? HTTPURLResponse, response.0.count <= 4096 else {
            throw OfflineMapPlatformError.invalidResponse
        }
        // A conflict carries the winner's durable receipt (for example accepted
        // after a too-late cancel), rather than a fabricated cancellation error.
        guard http.statusCode == 200 || http.statusCode == 409 else {
            try Self.validate(response: response.1, body: response.0)
            throw OfflineMapPlatformError.invalidResponse
        }
        let receipt = try JSONDecoder().decode(DeviceMapOperationReceipt.self, from: response.0)
        guard receipt.schemaVersion == 1, receipt.operationID == operationID,
              receipt.streamSHA256 == streamSHA256 else { throw OfflineMapPlatformError.invalidResponse }
        return receipt
    }

    nonisolated func operationStatus(operationID: String) async throws -> DeviceMapOperationReceipt {
        guard DeviceMapOperationReceipt.isLowerHex(operationID, count: 32) else {
            throw OfflineMapPlatformError.invalidResponse
        }
        var request = URLRequest(url: baseURL.appendingPathComponent("map-transfer/operations/" + operationID))
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 2
        authorize(&request)
        let data = try await send(request: request, data: nil)
        guard data.count <= 4096 else { throw OfflineMapPlatformError.invalidResponse }
        return try JSONDecoder().decode(DeviceMapOperationReceipt.self, from: data)
    }

    private nonisolated func put(sessionId: String, path: String, data: Data) async throws {
        var request = URLRequest(url: Self.uploadURL(
            baseURL: baseURL,
            sessionId: sessionId,
            relativePath: path
        ))
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        authorize(&request)
        _ = try await send(request: request, data: data)
    }

    private nonisolated func stagedByteCount(sessionId: String, path: String) async throws -> Int? {
        let toleratesRecovery = path == "manifest.json"
        let recoveryDeadline = Date().addingTimeInterval(10 * 60)
        var observedRecoveryResponse = false
        var blindTransportRetries = 0
        while true {
            var request = URLRequest(url: Self.uploadURL(
                baseURL: baseURL,
                sessionId: sessionId,
                relativePath: path
            ))
            request.httpMethod = "HEAD"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 3
            authorize(&request)

            do {
                let response = try await session.data(for: request)
                guard let http = response.1 as? HTTPURLResponse else {
                    throw OfflineMapPlatformError.invalidResponse
                }
                if http.statusCode == 404 {
                    return nil
                }
                if toleratesRecovery,
                   (http.statusCode == 409 || http.statusCode == 503),
                   Date() < recoveryDeadline {
                    observedRecoveryResponse = true
                    try await Task.sleep(nanoseconds: recoveryRetryNanoseconds)
                    continue
                }
                guard 200..<300 ~= http.statusCode else {
                    return nil
                }
                guard let value = http.value(forHTTPHeaderField: "Content-Length"),
                      let count = Int(value) else {
                    return nil
                }
                return count
            } catch {
                let urlError = error as? URLError
                let isAmbiguousRecoveryWait = urlError?.code == .timedOut ||
                    urlError?.code == .networkConnectionLost
                if isAmbiguousRecoveryWait && !observedRecoveryResponse {
                    blindTransportRetries += 1
                }
                guard toleratesRecovery,
                      isAmbiguousRecoveryWait,
                      (observedRecoveryResponse || blindTransportRetries <= 2),
                      Date() < recoveryDeadline else {
                    throw error
                }
                try await Task.sleep(nanoseconds: recoveryRetryNanoseconds)
            }
        }
    }

    private nonisolated func send(request: URLRequest, data: Data?) async throws -> Data {
        let response: (Data, URLResponse)
        if let data {
            response = try await session.upload(for: request, from: data)
        } else {
            response = try await session.data(for: request)
        }
        try Self.validate(response: response.1, body: response.0)
        return response.0
    }

    private nonisolated func authorize(_ request: inout URLRequest) {
        if let sessionToken, !sessionToken.isEmpty {
            request.setValue(sessionToken, forHTTPHeaderField: "X-BikeComputer-Transfer-Token")
        }
    }

    fileprivate nonisolated static func validate(response: URLResponse, body: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw OfflineMapPlatformError.invalidResponse
        }
        guard 200..<300 ~= http.statusCode else {
            let bodyText = String(data: body, encoding: .utf8) ?? ""
            throw OfflineMapPlatformError.serverStatus(http.statusCode, bodyText)
        }
    }

    nonisolated static func uploadURL(baseURL: URL, sessionId: String, relativePath: String) -> URL {
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encodedSegments = (["map-transfer", "sessions", sessionId] + relativePath.split(separator: "/").map(String.init))
            .map(percentEncodedPathComponent)
            .joined(separator: "/")
        return URL(string: "\(base)/\(encodedSegments)")!
    }

    nonisolated static func archiveUploadRequest(
        baseURL: URL,
        sessionId: String,
        sessionToken: String?
    ) -> URLRequest {
        var request = URLRequest(url: uploadURL(
            baseURL: baseURL,
            sessionId: sessionId,
            relativePath: "pack.zip"
        ))
        request.httpMethod = "PUT"
        request.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 120
        if let sessionToken, !sessionToken.isEmpty {
            request.setValue(sessionToken, forHTTPHeaderField: "X-BikeComputer-Transfer-Token")
        }
        return request
    }

    nonisolated static func streamUploadRequest(
        baseURL: URL,
        sessionId: String,
        sessionToken: String?,
        contentLength: Int64
    ) -> URLRequest {
        var request = URLRequest(url: uploadURL(
            baseURL: baseURL,
            sessionId: sessionId,
            relativePath: "install-stream"
        ))
        request.httpMethod = "PUT"
        request.setValue(
            "application/vnd.openbikecomputer.map-stream",
            forHTTPHeaderField: "Content-Type"
        )
        request.setValue(String(contentLength), forHTTPHeaderField: "Content-Length")
        request.timeoutInterval = 6 * 60 * 60
        if let sessionToken, !sessionToken.isEmpty {
            request.setValue(sessionToken, forHTTPHeaderField: "X-BikeComputer-Transfer-Token")
        }
        return request
    }

    nonisolated static func statusURL(baseURL: URL) -> URL {
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: "\(base)/map-transfer/status")!
    }

    private nonisolated static func percentEncodedPathComponent(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/+?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

nonisolated struct BackgroundMapUploadDescriptor: Codable, Equatable {
    // Optional fields preserve decoding of legacy v1 descriptors. Such records
    // are never implicitly bound to whichever device happens to reconnect.
    let schemaVersion: Int?
    let deviceID: String?
    let operationID: UUID?
    let uploadAttemptID: UUID?
    let appNamespace: String?
    let connectionEpoch: UInt64?
    let operationLeaseID: UUID?
    let operationAdmissionRevision: UInt64?
    let operationAdmissionEpoch: String?
    let mapID: String
    let sessionID: String
    let protocolVersion: Int
    let streamFormatVersion: Int?
    let artifactFilename: String
    let accessPointSSID: String?
    let tlsCertificateSHA256: String?

    init(
        mapID: String,
        sessionID: String,
        protocolVersion: Int,
        streamFormatVersion: Int?,
        artifactFilename: String,
        accessPointSSID: String? = nil,
        tlsCertificateSHA256: String? = nil,
        operationLeaseID: UUID? = nil,
        deviceID: String? = nil,
        operationID: UUID? = nil,
        uploadAttemptID: UUID? = nil,
        appNamespace: String? = nil,
        connectionEpoch: UInt64? = nil,
        operationAdmissionRevision: UInt64? = nil,
        operationAdmissionEpoch: String? = nil
    ) {
        self.schemaVersion = 2
        self.deviceID = deviceID
        self.operationID = operationID
        self.uploadAttemptID = uploadAttemptID
        self.appNamespace = appNamespace
        self.connectionEpoch = connectionEpoch
        self.operationLeaseID = operationLeaseID
        self.operationAdmissionRevision = operationAdmissionRevision
        self.operationAdmissionEpoch = operationAdmissionEpoch
        self.mapID = mapID
        self.sessionID = sessionID
        self.protocolVersion = protocolVersion
        self.streamFormatVersion = streamFormatVersion
        self.artifactFilename = artifactFilename
        self.accessPointSSID = accessPointSSID
        self.tlsCertificateSHA256 = tlsCertificateSHA256
    }

    var hasDurableIdentity: Bool {
        schemaVersion == 2 && deviceID?.isEmpty == false &&
            operationID != nil && uploadAttemptID != nil &&
            appNamespace?.isEmpty == false && connectionEpoch != nil
    }
}

nonisolated enum BackgroundMapUploadArbitration: Equatable {
    case begin
    case retainExisting
    case retireExisting
    case blockForOther

    static func evaluate(
        active: [BackgroundMapUploadDescriptor],
        hasUnidentifiedActiveUpload: Bool = false,
        mapID: String,
        sessionID: String,
        resumeRequested: Bool = false
    ) -> Self {
        guard !hasUnidentifiedActiveUpload else { return .blockForOther }
        guard !active.isEmpty else { return .begin }
        guard active.allSatisfy({
            $0.mapID == mapID && $0.sessionID == sessionID
        }) else {
            return .blockForOther
        }
        return resumeRequested ? .retireExisting : .retainExisting
    }
}

nonisolated struct BackgroundMapUploadActivitySnapshot: Equatable {
    let descriptors: [BackgroundMapUploadDescriptor]
    let hasUnidentifiedTask: Bool

    var hasActiveTask: Bool {
        hasUnidentifiedTask || !descriptors.isEmpty
    }
}

nonisolated struct BackgroundMapUploadRecord: Codable, Equatable {
    let taskID: Int
    let descriptor: BackgroundMapUploadDescriptor
    let startedAt: Date
    var completedAt: Date?
    var succeeded: Bool?
    var errorCode: Int?
    var completedBytes: Int64?
    var expectedBytes: Int64?
    var httpStatusCode: Int?
    var responseBody: Data?

    init(
        taskID: Int,
        descriptor: BackgroundMapUploadDescriptor,
        startedAt: Date,
        completedAt: Date?,
        succeeded: Bool?,
        errorCode: Int?,
        completedBytes: Int64? = nil,
        expectedBytes: Int64? = nil,
        httpStatusCode: Int? = nil,
        responseBody: Data? = nil
    ) {
        self.taskID = taskID
        self.descriptor = descriptor
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.succeeded = succeeded
        self.errorCode = errorCode
        self.completedBytes = completedBytes
        self.expectedBytes = expectedBytes
        self.httpStatusCode = httpStatusCode
        self.responseBody = responseBody
    }

    var percentage: Int? {
        guard let completedBytes,
              let expectedBytes,
              expectedBytes > 0 else { return nil }
        return min(max(Int((Double(completedBytes) / Double(expectedBytes) * 100).rounded()), 0), 100)
    }
}

nonisolated struct BackgroundMapUploadResponseBuffer {
    static let maximumBytes = 4 * 1024

    private(set) var data = Data()

    mutating func append(_ chunk: Data) -> Bool {
        guard chunk.count <= Self.maximumBytes - data.count else { return false }
        data.append(chunk)
        return true
    }
}

nonisolated enum BackgroundMapUploadStateStore {
    private static let key = "offlineMap.backgroundUploads.v1"
    static let didChangeNotification = Notification.Name(
        "OfflineMapBackgroundUploadStateDidChange"
    )

    static func records(defaults: UserDefaults = .standard) -> [BackgroundMapUploadRecord] {
        // UserDefaults returns an independent Data snapshot. UI reads never
        // wait for a delegate or hold a store lock across framework callbacks.
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([BackgroundMapUploadRecord].self, from: data)) ?? []
    }

    private static func mutate(_ body: () -> Void) {
        // Serialize the entire read/modify/persist operation. UserDefaults.set
        // synchronously notifies SwiftUI, so a delegate must reach the main
        // executor BEFORE acquiring anything a view could wait on. Completion
        // still persists before returning to the URLSession completion barrier.
        if Thread.isMainThread {
            body()
        } else {
            DispatchQueue.main.sync(execute: body)
        }
    }

    static func markStarted(
        taskID: Int,
        descriptor: BackgroundMapUploadDescriptor,
        expectedBytes: Int64? = nil,
        now: Date = Date(),
        defaults: UserDefaults = .standard
    ) {
        mutate {
            var values = records(defaults: defaults)
            if values.contains(where: { $0.taskID == taskID && $0.descriptor == descriptor }) {
                return // Duplicate/late callbacks cannot reset a completed record.
            }
            values.removeAll {
                $0.taskID == taskID && $0.descriptor.appNamespace == descriptor.appNamespace &&
                    $0.descriptor.uploadAttemptID == descriptor.uploadAttemptID
            }
            values.append(BackgroundMapUploadRecord(
                taskID: taskID,
                descriptor: descriptor,
                startedAt: now,
                completedAt: nil,
                succeeded: nil,
                errorCode: nil,
                completedBytes: 0,
                expectedBytes: expectedBytes.flatMap { $0 > 0 ? $0 : nil },
                httpStatusCode: nil
            ))
            persist(values, defaults: defaults)
        }
    }

    static func markProgress(
        taskID: Int,
        completedBytes: Int64,
        descriptor: BackgroundMapUploadDescriptor? = nil,
        expectedBytes: Int64?,
        defaults: UserDefaults = .standard
    ) {
        mutate {
            var values = records(defaults: defaults)
            guard let index = values.lastIndex(where: {
                $0.taskID == taskID && (descriptor == nil || $0.descriptor == descriptor)
            }),
                  values[index].completedAt == nil else { return }
            let boundedCompleted = max(completedBytes, 0)
            let previousPercentage = values[index].percentage
            values[index].completedBytes = boundedCompleted
            if let expectedBytes, expectedBytes > 0 {
                values[index].expectedBytes = expectedBytes
            }
            let newPercentage = values[index].percentage
            guard previousPercentage != newPercentage || boundedCompleted == 0 else { return }
            persist(values, defaults: defaults)
        }
    }

    static func markCompleted(
        taskID: Int,
        succeeded: Bool,
        descriptor: BackgroundMapUploadDescriptor? = nil,
        responseBody: Data? = nil,
        errorCode: Int?,
        httpStatusCode: Int? = nil,
        completedBytes: Int64? = nil,
        expectedBytes: Int64? = nil,
        now: Date = Date(),
        defaults: UserDefaults = .standard
    ) {
        mutate {
            var values = records(defaults: defaults)
            guard let index = values.lastIndex(where: {
                $0.taskID == taskID && (descriptor == nil || $0.descriptor == descriptor)
            }) else { return }
            guard values[index].completedAt == nil else { return }
            values[index].responseBody = responseBody.flatMap {
                $0.count <= BackgroundMapUploadResponseBuffer.maximumBytes ? $0 : nil
            }
            values[index].completedAt = now
            values[index].succeeded = succeeded
            values[index].errorCode = errorCode
            values[index].httpStatusCode = httpStatusCode
            if let completedBytes {
                values[index].completedBytes = max(completedBytes, 0)
            }
            if let expectedBytes, expectedBytes > 0 {
                values[index].expectedBytes = expectedBytes
            }
            persist(values, defaults: defaults)
        }
    }

    static func latest(
        mapID: String,
        sessionID: String,
        defaults: UserDefaults = .standard
    ) -> BackgroundMapUploadRecord? {
        records(defaults: defaults)
            .filter {
                $0.descriptor.mapID == mapID &&
                    $0.descriptor.sessionID == sessionID
            }
            .max { $0.startedAt < $1.startedAt }
    }

    private static func persist(
        _ values: [BackgroundMapUploadRecord],
        defaults: UserDefaults
    ) {
        // Never evict an unresolved upload to satisfy a history bound.
        let unresolved = values.filter { $0.completedAt == nil }
        let terminal = values.filter { $0.completedAt != nil }.suffix(32)
        if let data = try? JSONEncoder().encode(unresolved + terminal) {
            defaults.set(data, forKey: key)
            NotificationCenter.default.post(name: didChangeNotification, object: nil)
        }
    }
}

nonisolated enum BackgroundMapUploadSessionNamespace {
    static func identifier(bundleIdentifier: String?) -> String {
        let normalizedIdentifier = bundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedIdentifier: String
        if let normalizedIdentifier, !normalizedIdentifier.isEmpty {
            resolvedIdentifier = normalizedIdentifier
        } else {
            resolvedIdentifier = "LetItRide.BikeComputer"
        }
        return "\(resolvedIdentifier).map-transfer.background"
    }
}

#if os(iOS)
final class BackgroundMapUploadCoordinator: NSObject,
                                            URLSessionDataDelegate,
                                            URLSessionTaskDelegate {
    static let shared = BackgroundMapUploadCoordinator()
    static let sessionIdentifier = BackgroundMapUploadSessionNamespace.identifier(
        bundleIdentifier: Bundle.main.bundleIdentifier
    )

    private struct PendingUpload {
        let continuation: CheckedContinuation<Void, Error>
        let progress: @MainActor (Int64, Int64) -> Void
        let expectedBytes: Int64
    }

    private let lock = NSLock()
    private let completionBarrier = DeviceMapUploadCompletionBarrier()
    private var pendingUploads: [Int: PendingUpload] = [:]
    private var retiredTaskIDs: Set<Int> = []
    private var networkClaims: [Int: UUID] = [:]
    private var completedTaskIDs: Set<Int> = []
    private var responseBuffers: [Int: BackgroundMapUploadResponseBuffer] = [:]
    private var backgroundCompletionHandler: (() -> Void)?

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(
            withIdentifier: Self.sessionIdentifier
        )
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.waitsForConnectivity = true
        configuration.allowsCellularAccess = false
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = true
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 6 * 60 * 60
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    func upload(
        request: URLRequest,
        fileURL: URL,
        expectedBytes: Int64,
        descriptor: BackgroundMapUploadDescriptor,
        onTaskStarted: @escaping @MainActor (Int) -> Void = { _ in },
        isBindingCurrent: (@MainActor () -> Bool)? = nil,
        progress: @escaping @MainActor (Int64, Int64) -> Void
    ) async throws {
        let descriptorData = try JSONEncoder().encode(descriptor)
        guard let description = String(data: descriptorData, encoding: .utf8) else {
            throw OfflineMapPlatformError.invalidPack(
                "background upload identity could not be encoded"
            )
        }
        let claim = await MainActor.run {
            descriptor.operationLeaseID.flatMap {
                DeviceTransferManager.retainNetworkClaim(operationLeaseID: $0)
            }
        }
        let task = session.uploadTask(with: request, fromFile: fileURL)
        task.taskDescription = description
        BackgroundMapUploadStateStore.markStarted(
            taskID: task.taskIdentifier,
            descriptor: descriptor,
            expectedBytes: expectedBytes
        )
        task.countOfBytesClientExpectsToSend = expectedBytes
        task.countOfBytesClientExpectsToReceive = 512
        await onTaskStarted(task.taskIdentifier)
        try await wait(for: task, descriptor: descriptor, claim: claim,
                       expectedBytes: expectedBytes, isBindingCurrent: isBindingCurrent,
                       progress: progress)
    }

    private func wait(
        for task: URLSessionUploadTask,
        descriptor: BackgroundMapUploadDescriptor,
        claim: UUID?,
        expectedBytes: Int64,
        isBindingCurrent: (@MainActor () -> Bool)?,
        progress: @escaping @MainActor (Int64, Int64) -> Void
    ) async throws {
        // Only a live invocation can observe its original BLE binding. Restored
        // OS jobs retain their persisted identity and use normal reconciliation.
        let bindingMonitor = isBindingCurrent.map { isBindingCurrent in
            Task { @MainActor in
                while !Task.isCancelled {
                    if !isBindingCurrent(),
                       self.cancelForegroundUpload(task, descriptor: descriptor) { return }
                    do { try await Task.sleep(nanoseconds: 250_000_000) }
                    catch { return }
                }
            }
        }
        defer { bindingMonitor?.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                // Cancellation may complete the suspended OS task before this
                // continuation is registered. Never install an orphan waiter.
                if completedTaskIDs.contains(task.taskIdentifier) {
                    lock.unlock()
                    if let claim {
                        Task { @MainActor in DeviceTransferManager.releaseNetworkClaim(claim) }
                    }
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let claim { networkClaims[task.taskIdentifier] = claim }
                pendingUploads[task.taskIdentifier] = PendingUpload(
                    continuation: continuation,
                    progress: progress,
                    expectedBytes: expectedBytes
                )
                lock.unlock()
                if Task.isCancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: {
            task.cancel()
        }
    }

    @discardableResult
    private func cancelForegroundUpload(
        _ task: URLSessionUploadTask, descriptor: BackgroundMapUploadDescriptor
    ) -> Bool {
        lock.lock()
        let canCancel = descriptor.uploadAttemptID != nil &&
            Self.descriptor(for: task) == descriptor &&
            pendingUploads[task.taskIdentifier] != nil &&
            !completedTaskIDs.contains(task.taskIdentifier) &&
            (task.state == .running || task.state == .suspended)
        lock.unlock()
        guard canCancel else { return false }
        // Cancel only this attempt. Completion persists its uncertain transport
        // outcome and releases its own network claim before resuming the caller.
        task.cancel()
        return true
    }

    func handleEvents(completionHandler: @escaping () -> Void) {
        lock.lock()
        backgroundCompletionHandler = completionHandler
        lock.unlock()
        _ = session
        restorePersistedTasks()
    }

    private func installRestoredClaim(_ claim: UUID, for task: URLSessionTask) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !completedTaskIDs.contains(task.taskIdentifier),
              networkClaims[task.taskIdentifier] == nil,
              task.state == .running || task.state == .suspended else { return false }
        networkClaims[task.taskIdentifier] = claim
        return true
    }

    func restorePersistedTasks() {
        session.getAllTasks { tasks in
            for task in tasks {
                if let descriptor = Self.descriptor(for: task) {
                    if descriptor.hasDurableIdentity,
                       descriptor.appNamespace == Self.sessionIdentifier,
                       let leaseID = descriptor.operationLeaseID,
                       let deviceID = descriptor.deviceID {
                        Task { @MainActor in
                            if let claim = DeviceTransferManager.restoreNetworkClaim(
                                operationLeaseID: leaseID, deviceID: deviceID,
                                ssid: descriptor.accessPointSSID
                            ), !self.installRestoredClaim(claim, for: task) {
                                // Completion or a second restore can beat this
                                // actor hop. Release only this duplicate claim.
                                DeviceTransferManager.releaseNetworkClaim(claim)
                            }
                        }
                    }
                    if !Self.hasMatchingStateRecord(
                        taskID: task.taskIdentifier,
                        descriptor: descriptor
                    ) {
                        BackgroundMapUploadStateStore.markStarted(
                            taskID: task.taskIdentifier,
                            descriptor: descriptor,
                            expectedBytes: task.countOfBytesExpectedToSend
                        )
                    }
                    BackgroundMapUploadStateStore.markProgress(
                        taskID: task.taskIdentifier,
                        completedBytes: task.countOfBytesSent,
                        descriptor: descriptor,
                        expectedBytes: task.countOfBytesExpectedToSend
                    )
                }
                if task.state == .suspended {
                    task.resume()
                }
            }
        }
    }

    func activeUploadActivity() async -> BackgroundMapUploadActivitySnapshot {
        await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                let activeTasks = tasks.filter {
                    $0.state == .running || $0.state == .suspended
                }
                let descriptors = activeTasks.compactMap(Self.descriptor(for:))
                continuation.resume(returning: BackgroundMapUploadActivitySnapshot(
                    descriptors: descriptors,
                    hasUnidentifiedTask: descriptors.count != activeTasks.count
                ))
            }
        }
    }

    func activeUploadDescriptors() async -> [BackgroundMapUploadDescriptor] {
        await activeUploadActivity().descriptors
    }

    func retireActiveUpload(mapID: String, sessionID: String,
                            deviceID: String? = nil, operationID: UUID? = nil) async -> Bool {
        let tasks = await allTasks()
        let matchingTasks = tasks.filter { task in
            guard let descriptor = Self.descriptor(for: task) else {
                return false
            }
            return descriptor.mapID == mapID && descriptor.sessionID == sessionID &&
                (deviceID == nil || descriptor.deviceID == deviceID) &&
                (operationID == nil || descriptor.operationID == operationID)
        }
        markTasksRetired(matchingTasks.map(\.taskIdentifier))
        for task in matchingTasks
            where task.state == .running || task.state == .suspended {
            task.cancel()
        }
        guard !matchingTasks.isEmpty else { return true }

        for _ in 0..<20 {
            let remaining = await activeUploadActivity()
            if !remaining.hasUnidentifiedTask,
               remaining.descriptors.allSatisfy({
                   $0.mapID != mapID || $0.sessionID != sessionID ||
                       (deviceID != nil && $0.deviceID != deviceID) ||
                       (operationID != nil && $0.operationID != operationID)
               }) {
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        unmarkTasksRetired(matchingTasks.map(\.taskIdentifier))
        return false
    }

    func hasActiveUpload(mapID: String, sessionID: String) async -> Bool {
        let activity = await activeUploadActivity()
        guard !activity.hasUnidentifiedTask else { return true }
        return activity.descriptors.contains {
            $0.mapID == mapID && $0.sessionID == sessionID
        }
    }

    private func allTasks() async -> [URLSessionTask] {
        await withCheckedContinuation { continuation in
            session.getAllTasks { continuation.resume(returning: $0) }
        }
    }

    private func markTasksRetired(_ taskIDs: [Int]) {
        lock.lock()
        retiredTaskIDs.formUnion(taskIDs)
        lock.unlock()
    }

    private func unmarkTasksRetired(_ taskIDs: [Int]) {
        lock.lock()
        retiredTaskIDs.subtract(taskIDs)
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (
            URLSession.AuthChallengeDisposition,
            URLCredential?
        ) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod ==
                NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        session.getAllTasks { tasks in
            let pins = Set(tasks.compactMap { task -> String? in
                guard task.state == .running || task.state == .suspended,
                      let descriptor = Self.descriptor(for: task),
                      let pin = DeviceTransferSecurityPolicy
                        .normalizedCertificateSHA256(
                            descriptor.tlsCertificateSHA256 ?? ""
                        ),
                      let url = task.currentRequest?.url ??
                        task.originalRequest?.url,
                      url.scheme?.lowercased() == "https",
                      url.host?.caseInsensitiveCompare(
                        challenge.protectionSpace.host
                      ) == .orderedSame,
                      (url.port ?? 443) == challenge.protectionSpace.port else {
                    return nil
                }
                return pin
            })
            guard pins.count == 1, let pin = pins.first else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let result = DeviceTransferSecurityPolicy.evaluate(
                challenge: challenge,
                expectedHost: challenge.protectionSpace.host,
                certificateSHA256: pin
            )
            completionHandler(result.0, result.1)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (
            URLSession.AuthChallengeDisposition,
            URLCredential?
        ) -> Void
    ) {
        guard let descriptor = Self.descriptor(for: task),
              let certificateSHA256 = descriptor.tlsCertificateSHA256,
              let originalURL = task.originalRequest?.url,
              originalURL.scheme?.lowercased() == "https",
              originalURL.user == nil,
              originalURL.password == nil,
              originalURL.query == nil,
              originalURL.fragment == nil,
              let expectedHost = originalURL.host,
              expectedHost.caseInsensitiveCompare(
                challenge.protectionSpace.host
              ) == .orderedSame,
              (originalURL.port ?? 443) ==
                challenge.protectionSpace.port else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let result = DeviceTransferSecurityPolicy.evaluate(
            challenge: challenge,
            expectedHost: expectedHost,
            certificateSHA256: certificateSHA256
        )
        completionHandler(result.0, result.1)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        if let descriptor = Self.descriptor(for: task),
           !Self.hasMatchingStateRecord(
               taskID: task.taskIdentifier,
               descriptor: descriptor
           ) {
            BackgroundMapUploadStateStore.markStarted(
                taskID: task.taskIdentifier,
                descriptor: descriptor,
                expectedBytes: totalBytesExpectedToSend
            )
        }
        BackgroundMapUploadStateStore.markProgress(
            taskID: task.taskIdentifier,
            completedBytes: totalBytesSent,
            descriptor: Self.descriptor(for: task),
            expectedBytes: totalBytesExpectedToSend
        )
        lock.lock()
        let pending = pendingUploads[task.taskIdentifier]
        lock.unlock()
        guard let pending else { return }
        let expectedBytes = totalBytesExpectedToSend > 0
            ? totalBytesExpectedToSend
            : pending.expectedBytes
        Task { @MainActor in
            pending.progress(totalBytesSent, expectedBytes)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        lock.lock()
        var response = responseBuffers[dataTask.taskIdentifier] ?? BackgroundMapUploadResponseBuffer()
        guard response.append(data) else {
            lock.unlock()
            dataTask.cancel()
            return
        }
        responseBuffers[dataTask.taskIdentifier] = response
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        let pending = pendingUploads.removeValue(forKey: task.taskIdentifier)
        completedTaskIDs.insert(task.taskIdentifier)
        retiredTaskIDs.remove(task.taskIdentifier)
        let networkClaim = networkClaims.removeValue(forKey: task.taskIdentifier)
        let responseBody = responseBuffers.removeValue(forKey: task.taskIdentifier)?.data ?? Data()
        lock.unlock()
        let descriptor = Self.descriptor(for: task)
        if let descriptor,
           !Self.hasMatchingStateRecord(
               taskID: task.taskIdentifier,
               descriptor: descriptor
           ) {
            BackgroundMapUploadStateStore.markStarted(
                taskID: task.taskIdentifier,
                descriptor: descriptor,
                expectedBytes: task.countOfBytesExpectedToSend
            )
        }
        let nsError = error as NSError?
        let httpStatus = (task.response as? HTTPURLResponse)?.statusCode
        completionBarrier.complete(persist: {
            if let descriptor, descriptor.hasDurableIdentity,
               let operationID = descriptor.operationID, let deviceID = descriptor.deviceID,
               let namespace = descriptor.appNamespace, let attemptID = descriptor.uploadAttemptID {
                guard try DeviceMapOperationStore.shared.completeUpload(
                    operationID: operationID, deviceID: deviceID, appNamespace: namespace,
                    mapID: descriptor.mapID, sessionID: descriptor.sessionID,
                    uploadAttemptID: attemptID, responseBody: responseBody,
                    httpStatus: httpStatus, errorCode: nsError?.code
                ) else { throw DeviceMapOperationStore.StoreError.conflict }
            }
        }, publish: { persistenceError in
            let succeeded = error == nil && persistenceError == nil && httpStatus.map { 200..<300 ~= $0 } == true
            if let descriptor {
                BackgroundMapUploadStateStore.markCompleted(
                taskID: task.taskIdentifier,
                succeeded: succeeded,
                descriptor: descriptor,
                responseBody: responseBody,
                errorCode: nsError?.code,
                httpStatusCode: httpStatus,
                completedBytes: task.countOfBytesSent,
                expectedBytes: task.countOfBytesExpectedToSend
                )
            }
            NotificationCenter.default.post(
                name: BackgroundMapUploadStateStore.didChangeNotification,
                object: nil
            )
            // The delegate owns only its upload claim. The session owner's root
            // claim spans confirmation and is the only authority to leave the AP.
            // Legacy/restored descriptors with no live claim cannot remove by SSID.
            if let networkClaim {
                Task { @MainActor in
                    DeviceTransferManager.releaseNetworkClaim(networkClaim)
                }
            }
            guard let pending else { return }
            if let persistenceError {
                pending.continuation.resume(throwing: persistenceError)
                return
            }
            if let error {
                pending.continuation.resume(throwing: error)
                return
            }
            do {
                guard let response = task.response else {
                    throw OfflineMapPlatformError.invalidResponse
                }
                try MapTransferDeviceClient.validate(
                    response: response,
                    body: responseBody
                )
                pending.continuation.resume()
            } catch {
                pending.continuation.resume(throwing: error)
            }
        })
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let completionHandler = backgroundCompletionHandler
        backgroundCompletionHandler = nil
        lock.unlock()
        if let completionHandler {
            completionBarrier.finishEvents {
                DispatchQueue.main.async(execute: completionHandler)
            }
        }
    }

    private static func descriptor(for task: URLSessionTask) -> BackgroundMapUploadDescriptor? {
        guard let description = task.taskDescription,
              let data = description.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(BackgroundMapUploadDescriptor.self, from: data)
    }

    private static func hasMatchingStateRecord(
        taskID: Int,
        descriptor: BackgroundMapUploadDescriptor
    ) -> Bool {
        BackgroundMapUploadStateStore.records().contains {
            $0.taskID == taskID && $0.descriptor == descriptor
        }
    }


}
#endif

struct OfflineMapPlatformClient {
    private(set) var baseURL: URL
    let legacyBearerToken: String?
    let clientInstallationId: String
    let clientInstallationToken: String?
    let clientAppAttestKeyId: String?
    let mapStreamTrustCapabilities: String?
    let mapStreamAppBuildIdentity: MapStreamAppBuildIdentity?
    let managedAppAttestClient: ManagedOfflineMapAppAttestClient?
    var endpointSelector: BicinoEndpointSelector?
    var session: URLSession = .shared

    init(
        baseURL: URL,
        legacyBearerToken: String? = nil,
        clientInstallationId: String,
        clientInstallationToken: String? = nil,
        clientAppAttestKeyId: String? = nil,
        mapStreamTrustCapabilities: String? = BikeMapStreamTrustStore.production.capabilityHeaderValue,
        mapStreamAppBuildIdentity: MapStreamAppBuildIdentity? = .current,
        managedAppAttestClient: ManagedOfflineMapAppAttestClient? = nil,
        session: URLSession = .shared,
        endpointSelector: BicinoEndpointSelector? = nil
    ) {
        self.baseURL = baseURL
        self.legacyBearerToken = legacyBearerToken?.isEmpty == true ? nil : legacyBearerToken
        self.clientInstallationId = clientInstallationId
        self.clientInstallationToken = clientInstallationToken
        self.clientAppAttestKeyId = clientAppAttestKeyId
        self.mapStreamTrustCapabilities = mapStreamTrustCapabilities
        self.mapStreamAppBuildIdentity = mapStreamAppBuildIdentity
        self.managedAppAttestClient = managedAppAttestClient
        self.session = session
        self.endpointSelector = endpointSelector
    }

    func atOrigin(_ origin: URL) -> OfflineMapPlatformClient {
        var client = self
        client.baseURL = origin
        return client
    }

    func createJob(_ jobRequest: OfflineMapJobRequest) async throws -> OfflineMapJob {
        guard jobRequest.clientInstallationId == clientInstallationId else {
            throw OfflineMapPlatformError.invalidResponse
        }
        // Do not silently downgrade a new map to a 2D/legacy renderer. A
        // target-3 generation failure is surfaced to the caller so the app
        // cannot present a map that lacks 3D buildings.
        return try await createJobOnce(jobRequest)
    }

    private func createJobOnce(
        _ jobRequest: OfflineMapJobRequest,
        retryingAppAttestFailure: Bool = false
    ) async throws -> OfflineMapJob {
        var request = try Self.makeCreateJobURLRequest(
            baseURL: baseURL,
            jobRequest: jobRequest
        )
        authorizeInstallation(&request)
        if let managedAppAttestClient {
            guard let token = clientInstallationToken,
                  let keyID = clientAppAttestKeyId else {
                throw OfflineMapPlatformError.invalidResponse
            }
            let credential = OfflineMapInstallationCredential(
                clientInstallationId: clientInstallationId,
                clientInstallationToken: token,
                appAttestKeyId: keyID
            )
            do {
                request = try await managedAppAttestClient.authorizeMapCreate(
                    request: request,
                    jobRequest: jobRequest,
                    credential: credential,
                    baseURL: baseURL
                )
            } catch {
                await recordConnectionFailure(error, requestURL: baseURL)
                throw error
            }
        }
        do {
            return try await send(request: request)
        } catch let error as OfflineMapPlatformError {
            if managedAppAttestClient != nil,
               case .serverStatus(let status, let body) = error,
               status == 401,
               let data = body.data(using: .utf8),
               let envelope = try? JSONDecoder().decode(
                   OfflineMapAPIErrorEnvelope.self,
                   from: data
               ) {
                if !retryingAppAttestFailure,
                   Self.appAttestRetryableCodes.contains(
                       envelope.detail.code
                   ) {
                    return try await createJobOnce(
                        jobRequest,
                        retryingAppAttestFailure: true
                    )
                }
            }
            throw error
        }
    }

    func registerInstallation() async throws -> OfflineMapInstallationCredential {
        let endpoint = try Self.endpointURL(baseURL: baseURL, path: "/v1/installations")
        let url: URL
        if clientInstallationToken?.isEmpty == false {
            guard var components = URLComponents(
                url: endpoint,
                resolvingAgainstBaseURL: false
            ) else {
                throw OfflineMapPlatformError.invalidBaseURL
            }
            components.queryItems = [
                URLQueryItem(
                    name: "clientInstallationId",
                    value: clientInstallationId
                )
            ]
            guard let refreshedURL = components.url else {
                throw OfflineMapPlatformError.invalidBaseURL
            }
            url = refreshedURL
        } else {
            url = endpoint
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if managedAppAttestClient != nil {
            request.setValue("required", forHTTPHeaderField: "X-Bicino-App-Attest")
        }
        authorizeInstallation(&request)
        let credential: OfflineMapInstallationCredential = try await send(request: request)
        let appAttestKeyIsValid = credential.appAttestKeyId.map(
            OfflineMapAppAttestKeyStore.isValidKeyID
        ) ?? true
        guard credential.clientInstallationId.range(
            of: "^inst_v2_[0-9a-f]{32}$",
            options: .regularExpression
        ) != nil,
        credential.clientInstallationToken.range(
            of: "^v1\\.[A-Za-z0-9_-]{43}$",
            options: .regularExpression
        ) != nil,
        appAttestKeyIsValid,
        (managedAppAttestClient == nil || credential.appAttestKeyId != nil) else {
            throw OfflineMapPlatformError.invalidResponse
        }
        return credential
    }

    func generationCapabilities() async throws -> OfflineMapGenerationCapabilities {
        var request = try Self.makeInstallationScopedURLRequest(
            baseURL: baseURL,
            path: "/v1/capabilities",
            method: "GET",
            clientInstallationId: clientInstallationId
        )
        authorizeInstallation(&request)
        return try await send(request: request)
    }

    func canAdoptInstallationCredential(
        _ credential: OfflineMapInstallationCredential
    ) -> Bool {
        clientInstallationToken?.isEmpty != false ||
            credential.clientInstallationId == clientInstallationId
    }

    func job(id: String) async throws -> OfflineMapJob {
        let request = try Self.makeInstallationScopedURLRequest(
            baseURL: baseURL,
            path: "/v1/map-jobs/\(id)",
            method: "GET",
            clientInstallationId: clientInstallationId
        )
        var authorized = request
        authorizeInstallation(&authorized)
        return try await send(request: authorized)
    }

    func jobs() async throws -> [OfflineMapJob] {
        let request = try Self.makeListJobsURLRequest(
            baseURL: baseURL,
            clientInstallationId: clientInstallationId
        )
        var authorized = request
        authorizeInstallation(&authorized)
        let (data, response) = try await data(for: authorized)
        guard let http = response as? HTTPURLResponse else {
            throw OfflineMapPlatformError.invalidResponse
        }
        guard 200..<300 ~= http.statusCode else {
            throw Self.platformError(statusCode: http.statusCode, data: data)
        }
        return try JSONDecoder().decode(OfflineMapJobsResponse.self, from: data).jobs
    }

    func updateDisplayName(jobId: String, displayName: String) async throws {
        var request = try Self.makeUpdateDisplayNameURLRequest(
            baseURL: baseURL,
            clientInstallationId: clientInstallationId,
            jobId: jobId,
            displayName: displayName
        )
        authorizeInstallation(&request)
        let response: OfflineMapInventoryMutationResponse = try await send(request: request)
        guard response.jobId == jobId else {
            throw OfflineMapPlatformError.invalidResponse
        }
    }

    func attachCatalogLibrary(
        jobId: String,
        libraryCredential: String
    ) async throws -> OfflineMapCatalogAttachment {
        var request = try Self.makeInstallationScopedURLRequest(
            baseURL: baseURL,
            path: "/v1/map-jobs/\(jobId)/catalog-library",
            method: "POST",
            clientInstallationId: clientInstallationId
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder.offlineMap.encode(
            ["libraryCredential": libraryCredential]
        )
        authorizeInstallation(&request)
        let response: OfflineMapCatalogAttachment = try await send(request: request)
        guard response.jobId == jobId else {
            throw OfflineMapPlatformError.invalidResponse
        }
        return response
    }

    func recordDownload(
        jobId: String,
        receipt: OfflineMapDownloadReceiptRequest
    ) async throws {
        var request = try Self.makeRecordDownloadURLRequest(
            baseURL: baseURL,
            clientInstallationId: clientInstallationId,
            jobId: jobId,
            receipt: receipt
        )
        authorizeInstallation(&request)
        let response: OfflineMapInventoryMutationResponse = try await send(request: request)
        guard response.jobId == jobId, response.downloadCount > 0 else {
            throw OfflineMapPlatformError.invalidResponse
        }
    }

    func downloadURL(mapId: String, jobId: String) async throws -> URL {
        let request = try Self.makeInstallationScopedURLRequest(
            baseURL: baseURL,
            path: "/v1/map-packs/\(mapId)/download-url",
            method: "POST",
            clientInstallationId: clientInstallationId,
            additionalQueryItems: [URLQueryItem(name: "jobId", value: jobId)]
        )
        var authorized = request
        authorizeInstallation(&authorized)
        let response: OfflineMapDownloadURL = try await send(request: authorized)
        return try absoluteURL(for: response.url, baseURL: baseURL)
    }

    func artifactDownloadURL(
        mapId: String,
        jobId: String,
        artifact: OfflineMapArtifact
    ) async throws -> URL {
        if artifact.isBikeMapStream,
           artifact.signedManifestReceipt?.isEmpty != false {
            throw OfflineMapPlatformError.invalidResponse
        }
        var query = [URLQueryItem(name: "jobId", value: jobId)]
        if let signedManifestReceipt = artifact.signedManifestReceipt {
            query.append(URLQueryItem(
                name: "signedManifestReceipt",
                value: signedManifestReceipt
            ))
        }
        var request = try Self.makeInstallationScopedURLRequest(
            baseURL: baseURL,
            path: "/v1/map-packs/\(mapId)/artifacts/\(artifact.format)/download-url",
            method: "POST",
            clientInstallationId: clientInstallationId,
            additionalQueryItems: query
        )
        authorizeInstallation(&request)
        let response: OfflineMapArtifactDownloadURL = try await send(request: request)
        guard response.format == artifact.format,
              response.mediaType == artifact.mediaType,
              response.filename == artifact.filename,
              response.objectKey == artifact.objectKey,
              response.bytes == artifact.bytes,
              response.sha256 == artifact.sha256,
              response.manifestReceipt == artifact.manifestReceipt,
              response.signedManifestReceipt == artifact.signedManifestReceipt,
              response.signatureKeyId == artifact.signatureKeyId,
              response.signatureKeySha256 == artifact.signatureKeySha256,
              response.producerBuildSha256 == artifact.producerBuildSha256,
              response.producerImageDigest == artifact.producerImageDigest,
              // Firmware requirements are delivery metadata, not the immutable
              // identity being refreshed: a durable map ignores them and a
              // map outside the contract keeps the values it was listed with. A new
              // approval or backend version must not break a re-download.
              response.mapContentReceipt == artifact.mapContentReceipt,
              response.intermediateSha256 == artifact.intermediateSha256,
              response.sourcePolicySha256 == artifact.sourcePolicySha256,
              response.attributionSha256 == artifact.attributionSha256 else {
            throw OfflineMapPlatformError.invalidResponse
        }
        return try absoluteURL(for: response.url, baseURL: baseURL)
    }

    static func makeCreateJobURLRequest(
        baseURL: URL,
        jobRequest: OfflineMapJobRequest
    ) throws -> URLRequest {
        var request = URLRequest(url: try endpointURL(baseURL: baseURL, path: "/v1/map-jobs"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder.offlineMap.encode(jobRequest)
        return request
    }

    static func makeListJobsURLRequest(
        baseURL: URL,
        clientInstallationId: String
    ) throws -> URLRequest {
        let endpoint = try endpointURL(baseURL: baseURL, path: "/v1/map-jobs")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw OfflineMapPlatformError.invalidBaseURL
        }
        components.queryItems = [URLQueryItem(name: "clientInstallationId", value: clientInstallationId)]
        guard let url = components.url else {
            throw OfflineMapPlatformError.invalidBaseURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        return request
    }

    static func makeInstallationScopedURLRequest(
        baseURL: URL,
        path: String,
        method: String,
        clientInstallationId: String,
        additionalQueryItems: [URLQueryItem] = []
    ) throws -> URLRequest {
        let endpoint = try endpointURL(baseURL: baseURL, path: path)
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw OfflineMapPlatformError.invalidBaseURL
        }
        components.queryItems = [
            URLQueryItem(name: "clientInstallationId", value: clientInstallationId)
        ] + additionalQueryItems
        guard let url = components.url else {
            throw OfflineMapPlatformError.invalidBaseURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        return request
    }

    static func makeUpdateDisplayNameURLRequest(
        baseURL: URL,
        clientInstallationId: String,
        jobId: String,
        displayName: String
    ) throws -> URLRequest {
        var request = try makeInstallationScopedURLRequest(
            baseURL: baseURL,
            path: "/v1/map-jobs/\(jobId)/display-name",
            method: "PATCH",
            clientInstallationId: clientInstallationId
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder.offlineMap.encode(
            OfflineMapDisplayNameRequest(displayName: displayName)
        )
        return request
    }

    static func makeRecordDownloadURLRequest(
        baseURL: URL,
        clientInstallationId: String,
        jobId: String,
        receipt: OfflineMapDownloadReceiptRequest
    ) throws -> URLRequest {
        var request = try makeInstallationScopedURLRequest(
            baseURL: baseURL,
            path: "/v1/map-jobs/\(jobId)/downloads",
            method: "POST",
            clientInstallationId: clientInstallationId
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder.offlineMap.encode(receipt)
        return request
    }

    private func send<Body: Encodable, Response: Decodable>(
        path: String,
        method: String,
        body: Body?
    ) async throws -> Response {
        var request = URLRequest(url: try Self.endpointURL(baseURL: baseURL, path: path))
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder.offlineMap.encode(body)
        }

        return try await send(request: request)
    }

    private func send<Response: Decodable>(request: URLRequest) async throws -> Response {
        let (data, response) = try await data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OfflineMapPlatformError.invalidResponse
        }
        guard 200..<300 ~= http.statusCode else {
            throw Self.platformError(statusCode: http.statusCode, data: data)
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    private func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch {
            await recordConnectionFailure(error, requestURL: request.url)
            throw error
        }
    }

    func recordConnectionFailure(_ error: Error, requestURL: URL?) async {
        await endpointSelector?.recordConnectionFailure(
            error, for: .api, requestURL: requestURL
        )
    }

    static func platformError(
        statusCode: Int,
        data: Data
    ) -> OfflineMapPlatformError {
        if let envelope = try? JSONDecoder().decode(
            OfflineMapAPIErrorEnvelope.self,
            from: data
        ),
           envelope.detail.code == "unsupported_renderer_target",
           let requested = envelope.detail.requestedRendererFormatVersion,
           let supported = envelope.detail.supportedRendererFormatVersions {
            return .unsupportedRendererTarget(
                requestedRendererFormatVersion: requested,
                supportedRendererFormatVersions: supported,
                message: envelope.detail.message
            )
        }
        // The renderer-format-2 control plane predates the typed target error
        // envelope. Recognize only its exact target-3 rejection so the app
        // can surface a useful typed error during a rolling deployment;
        // arbitrary HTTP 400 responses must remain hard failures.
        if statusCode == 400,
           let legacy = try? JSONDecoder().decode(
               OfflineMapAPILegacyErrorEnvelope.self,
               from: data
           ),
           legacy.detail == "target rendererFormatVersion must be 1 or 2" {
            return .unsupportedRendererTarget(
                requestedRendererFormatVersion: 3,
                supportedRendererFormatVersions: [2, 1],
                message: legacy.detail
            )
        }
        return .serverStatus(
            statusCode,
            String(data: data, encoding: .utf8) ?? ""
        )
    }

    private static let appAttestRetryableCodes = [
        "app_attest_invalid_challenge",
        "app_attest_counter_replay",
    ]

    private func authorizeInstallation(_ request: inout URLRequest) {
        request.setValue("1", forHTTPHeaderField: "X-Map-Stream-Reader-Contract")
        if let legacyBearerToken {
            request.setValue(
                "Bearer \(legacyBearerToken)",
                forHTTPHeaderField: "Authorization"
            )
        }
        if let clientInstallationToken, !clientInstallationToken.isEmpty {
            request.setValue(
                clientInstallationToken,
                forHTTPHeaderField: "X-Installation-Token"
            )
        }
        if let mapStreamTrustCapabilities, !mapStreamTrustCapabilities.isEmpty {
            request.setValue(
                mapStreamTrustCapabilities,
                forHTTPHeaderField: "X-Map-Stream-Trust"
            )
            if let identity = mapStreamAppBuildIdentity, identity.isReleaseGrade {
                request.setValue(
                    identity.build,
                    forHTTPHeaderField: "X-Map-Stream-App-Build"
                )
                request.setValue(
                    identity.gitSha,
                    forHTTPHeaderField: "X-Map-Stream-App-Git-Sha"
                )
                request.setValue(
                    identity.componentSha256,
                    forHTTPHeaderField: "X-Map-Stream-App-Build-Sha256"
                )
            }
        }
    }

    private static func endpointURL(baseURL: URL, path: String) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw OfflineMapPlatformError.invalidBaseURL
        }
        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let endpointPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = "/" + [basePath, endpointPath].filter { !$0.isEmpty }.joined(separator: "/")
        guard let url = components.url else {
            throw OfflineMapPlatformError.invalidBaseURL
        }
        return url
    }

    private func absoluteURL(for value: String, baseURL: URL) throws -> URL {
        if let absolute = URL(string: value), absolute.scheme != nil {
            return absolute
        }
        guard let url = URL(string: value, relativeTo: baseURL)?.absoluteURL else {
            throw OfflineMapPlatformError.invalidResponse
        }
        return url
    }
}

private extension Data {
    nonisolated func uint32BE(at offset: Int) -> UInt32 {
        UInt32(self[offset]) << 24 |
            UInt32(self[offset + 1]) << 16 |
            UInt32(self[offset + 2]) << 8 |
            UInt32(self[offset + 3])
    }

    nonisolated func uint16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    nonisolated func uint32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset]) |
            (UInt32(self[offset + 1]) << 8) |
            (UInt32(self[offset + 2]) << 16) |
            (UInt32(self[offset + 3]) << 24)
    }
}

extension JSONEncoder {
    nonisolated static var offlineMap: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}
