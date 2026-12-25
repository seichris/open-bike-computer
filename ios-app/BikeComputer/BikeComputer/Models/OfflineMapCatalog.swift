import Foundation
#if canImport(Security)
import Security
#endif

nonisolated enum OfflineMapCatalogConfig {
    static let productionHost = "maps-share.8o.vc"
    static let developmentHost = "maps-share-staging.8o.vc"
    static let proxyHost = "maps-library.bicino.com"
    static let sharedKeychainAccessGroup =
        "4H5PK8686H.LetItRide.BikeComputer.map-library"
    static let catalogHostInfoKey = "BicinoMapCatalogHost"
    static let r2DownloadHostInfoKey = "BicinoMapR2DownloadHost"
    static let developmentSigningKeyIDInfoKey =
        "BicinoMapDevelopmentSigningKeyID"
    static let developmentSigningPublicKeyInfoKey =
        "BicinoMapDevelopmentSigningPublicKeyX963Hex"

    private static let allowedCatalogHosts = [
        developmentHost,
        productionHost,
    ]

    static var catalogHost: String? {
        catalogHost(infoDictionary: Bundle.main.infoDictionary ?? [:])
    }

    static var baseURL: URL? {
        guard let catalogHost else { return nil }
        return URL(string: "https://\(catalogHost)")
    }

    static func catalogHost(infoDictionary: [String: Any]) -> String? {
        guard let raw = infoDictionary[catalogHostInfoKey] as? String else { return nil }
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return isAllowedCatalogHost(host) ? host : nil
    }

    static func isAllowedCatalogHost(_ host: String) -> Bool {
        allowedCatalogHosts.contains(host.lowercased())
    }

    static var r2DownloadHost: String? {
        r2DownloadHost(infoDictionary: Bundle.main.infoDictionary ?? [:])
    }

    static func r2DownloadHost(infoDictionary: [String: Any]) -> String? {
        guard let raw = infoDictionary[r2DownloadHostInfoKey] as? String else { return nil }
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard host.range(
            of: "^[0-9a-f]{32}\\.r2\\.cloudflarestorage\\.com$",
            options: .regularExpression
        ) != nil else {
            return nil
        }
        return host
    }

    static func channel(generationServerURLString: String) -> String {
        OfflineMapServerIdentity.normalized(generationServerURLString) ==
            OfflineMapServerIdentity.normalized(
                OfflineMapServiceConfig.developmentServerURLString
            ) ? "development" : "production"
    }

    static var mapStreamTrustStore: BikeMapStreamTrustStore {
        mapStreamTrustStore(infoDictionary: Bundle.main.infoDictionary ?? [:])
    }

    static func mapStreamTrustStore(
        infoDictionary: [String: Any]
    ) -> BikeMapStreamTrustStore {
        let production = BikeMapStreamTrustStore.production
        guard OfflineMapServiceConfig.serverURLString(
            infoDictionary: infoDictionary
        ) == OfflineMapServiceConfig.developmentServerURLString,
        let rawKeyID = infoDictionary[developmentSigningKeyIDInfoKey] as? String,
        let rawPublicKey = infoDictionary[
            developmentSigningPublicKeyInfoKey
        ] as? String else {
            return production
        }
        let keyID = rawKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let publicKeyHex = rawPublicKey.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).lowercased()
        guard keyID.range(
            of: "^[A-Za-z0-9._-]{1,64}$",
            options: .regularExpression
        ) != nil,
        publicKeyHex.range(
            of: "^04[0-9a-f]{128}$",
            options: .regularExpression
        ) != nil,
        let publicKey = hexadecimalData(publicKeyHex),
        let development = production.including(
            keyID: keyID,
            publicKeyX963: publicKey
        ) else {
            return production
        }
        return development
    }

    private static func hexadecimalData(_ value: String) -> Data? {
        guard value.count.isMultiple(of: 2) else { return nil }
        var data = Data()
        data.reserveCapacity(value.count / 2)
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16) else {
                return nil
            }
            data.append(byte)
            index = next
        }
        return data
    }
}

nonisolated enum OfflineMapCatalogError: LocalizedError, Equatable {
    case invalidConfiguration
    case invalidResponse
    case serverStatus(Int, String)
    case missingBuildIdentity
    case missingCompatibleArtifact
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            return String(localized: "The shared map library configuration is invalid.")
        case .invalidResponse:
            return String(localized: "The shared map library returned an invalid response.")
        case .serverStatus(let status, _):
            return String(localized: "The shared map library returned HTTP \(status).")
        case .missingBuildIdentity:
            return String(localized: "This app build cannot verify shared map artifacts.")
        case .missingCompatibleArtifact:
            return String(localized: "No compatible shared map artifact is available for this app.")
        case .keychain(let status):
            return String(localized: "The shared map library credential could not be saved (\(status)).")
        }
    }
}

nonisolated struct OfflineMapCatalogCredential: Codable, Equatable {
    let libraryId: String
    let credential: String
}

nonisolated enum SavedMapListScope: Hashable, Sendable {
    case savedMaps
    case developerMaps

    func includes(_ map: OfflineMapCatalogMap?, channel: String) -> Bool {
        // Filter after local/catalog reconciliation so a map cannot reappear
        // as a duplicate local row. Unknown legacy provenance stays visible.
        let isDeveloperOnly = channel == "production" &&
            map?.originChannel == "development" &&
            map?.deliveryState != "production"
        switch self {
        case .savedMaps: return !isDeveloperOnly
        case .developerMaps: return isDeveloperOnly
        }
    }
}

nonisolated enum OfflineMapCatalogAvailability: Equatable, Sendable {
    case available
    case awaitingProductionPromotion
    case incompatible
    case unavailable

    var canDownload: Bool { self == .available }

    var statusText: String? {
        switch self {
        case .available:
            return nil
        case .awaitingProductionPromotion:
            return String(localized: "Development map — not published for production")
        case .incompatible:
            return String(localized: "Not compatible with this app build")
        case .unavailable:
            return String(localized: "Map is unavailable")
        }
    }

    var claimActionTitle: String {
        canDownload ? String(localized: "Add and Download") : String(localized: "Add to Library")
    }

    var postClaimStatusMessage: String {
        switch self {
        case .available:
            return String(localized: "shared map added")
        case .awaitingProductionPromotion:
            return String(localized: "shared map added; awaiting production promotion")
        case .incompatible:
            return String(localized: "shared map added; no compatible download is available")
        case .unavailable:
            return String(localized: "shared map added; map is unavailable")
        }
    }
}

nonisolated enum OfflineMapCatalogAvailabilityPolicy {
    static func availability(
        for map: OfflineMapCatalogMap,
        channel: String,
        trustStore: BikeMapStreamTrustStore,
        readerCapabilities: OfflineMapReaderCapabilities = .current
    ) -> OfflineMapCatalogAvailability {
        let deliveryState = map.deliveryState.lowercased()
        if deliveryState == "blocked" || deliveryState == "tombstoned" {
            return .unavailable
        }

        if !preferredCompatibleArtifacts(
            for: map,
            channel: channel,
            trustStore: trustStore,
            readerCapabilities: readerCapabilities
        ).isEmpty {
            return .available
        }

        if channel == "production" {
            let hasProductionStream = map.artifacts.contains {
                $0.platformArtifact.isBikeMapStream &&
                    $0.deliveryTier.lowercased() == "production"
            }
            if !hasProductionStream ||
                deliveryState == "development" ||
                deliveryState == "promotion_pending" {
                return .awaitingProductionPromotion
            }
        }
        return .incompatible
    }

    static func localArtifactNeedsRefresh(
        localArtifactSHA256s: Set<String>,
        localPrimaryArtifact: OfflineMapArtifact? = nil,
        map: OfflineMapCatalogMap,
        channel: String,
        trustStore: BikeMapStreamTrustStore,
        readerCapabilities: OfflineMapReaderCapabilities = .current
    ) -> Bool {
        let deliveryState = map.deliveryState.lowercased()
        guard deliveryState != "blocked", deliveryState != "tombstoned" else {
            return false
        }
        let preferredArtifacts = preferredCompatibleArtifacts(
            for: map,
            channel: channel,
            trustStore: trustStore,
            readerCapabilities: readerCapabilities
        )
        guard !preferredArtifacts.isEmpty else { return false }
        // ZIP and BMAP are different containers, not different map content.
        // Only accept the actual local primary ZIP when the catalog still lists
        // its exact hash as a live head in the preferred delivery tier. A legacy
        // fallback must not mask a stale/untrusted primary BMAP. This freshness
        // check does not change download eligibility or device validation.
        if let primary = localPrimaryArtifact, primary.isStoredZip, !primary.sha256.isEmpty,
           map.artifacts.contains(where: { artifact in
               artifact.platformArtifact.isStoredZip &&
                   artifact.sha256.lowercased() == primary.sha256.lowercased() &&
                   preferredArtifacts.contains {
                       $0.deliveryTier.lowercased() == artifact.deliveryTier.lowercased()
                   }
           }) {
            return false
        }
        let localSHA256s = Set(localArtifactSHA256s.map { $0.lowercased() })
        return preferredArtifacts.allSatisfy {
            !localSHA256s.contains($0.sha256.lowercased())
        }
    }

    /// The signers that choose which catalog copy to download and keep. When
    /// the connected bike reports `streamTrust`, only copies it trusts are
    /// preferred, so Bicino Dev takes the production copy for stock firmware.
    /// Without a report, or when the bike trusts none of the copies, the app's
    /// own signers decide as before. Availability never changes: this only
    /// narrows when a downloadable copy remains.
    static func selectionTrustStore(
        for map: OfflineMapCatalogMap,
        channel: String,
        trustStore: BikeMapStreamTrustStore,
        deviceStreamTrust: [String]?,
        readerCapabilities: OfflineMapReaderCapabilities = .current
    ) -> BikeMapStreamTrustStore {
        guard let deviceStreamTrust else { return trustStore }
        let bikeTrustStore = trustStore.restricted(to: Set(deviceStreamTrust))
        return preferredCompatibleArtifacts(
            for: map,
            channel: channel,
            trustStore: bikeTrustStore,
            readerCapabilities: readerCapabilities
        ).isEmpty ? trustStore : bikeTrustStore
    }

    static func availability(
        for preview: OfflineMapSharePreview,
        channel: String
    ) -> OfflineMapCatalogAvailability {
        switch preview.deliveryState.lowercased() {
        case "blocked", "tombstoned":
            return .unavailable
        case "development", "promotion_pending":
            return channel == "production" ? .awaitingProductionPromotion : .available
        case "production":
            return .available
        default:
            return .incompatible
        }
    }

    private static func preferredCompatibleArtifacts(
        for map: OfflineMapCatalogMap,
        channel: String,
        trustStore: BikeMapStreamTrustStore,
        readerCapabilities: OfflineMapReaderCapabilities
    ) -> [OfflineMapCatalogArtifact] {
        let normalizedChannel = channel.lowercased()
        let compatibleArtifacts = map.artifacts.filter {
            isCompatible(
                $0,
                map: map,
                channel: normalizedChannel,
                trustStore: trustStore,
                readerCapabilities: readerCapabilities
            )
        }
        if normalizedChannel == "development" {
            let developmentArtifacts = compatibleArtifacts.filter {
                $0.deliveryTier.lowercased() == "development"
            }
            if !developmentArtifacts.isEmpty {
                return developmentArtifacts
            }
        }
        return compatibleArtifacts.filter {
            $0.deliveryTier.lowercased() == "production"
        }
    }

    private static func isCompatible(
        _ artifact: OfflineMapCatalogArtifact,
        map: OfflineMapCatalogMap,
        channel: String,
        trustStore: BikeMapStreamTrustStore,
        readerCapabilities: OfflineMapReaderCapabilities
    ) -> Bool {
        guard artifact.platformArtifact.isBikeMapStream else { return false }
        let tier = artifact.deliveryTier.lowercased()
        guard tier == "production" || (channel == "development" && tier == "development"),
              let keyID = artifact.signatureKeyId,
              let keySHA256 = artifact.signatureKeySha256,
              trustStore.capability(for: keyID) == "\(keyID)=\(keySHA256)",
              OfflineMapReaderCompatibilityPolicy.isCompatible(
                artifact: artifact,
                map: map,
                capabilities: readerCapabilities
              ) else {
            return false
        }
        if OfflineMapTopographyCompanionPolicy.requiresCompanion(features: map.features),
           OfflineMapTopographyCompanionPolicy.compatibleCompanion(
            for: map,
            deliveryTier: artifact.deliveryTier
           ) == nil {
            return false
        }
        return true
    }
}

nonisolated enum OfflineMapCatalogLocalArtifactPolicy {
    static func filename(mapEntryID: String, fileExtension: String) -> String? {
        guard mapEntryID.range(
            of: "^map_v1_[A-Za-z0-9_-]{43}$",
            options: .regularExpression
        ) != nil,
        fileExtension.range(
            of: "^[a-z0-9]{1,8}$",
            options: .regularExpression
        ) != nil else {
            return nil
        }
        return "catalog-\(mapEntryID).\(fileExtension)"
    }
}

@MainActor
enum OfflineMapCatalogInventorySyncPolicy {
    static func bestEffortCredential(
        _ load: () async throws -> OfflineMapCatalogCredential?
    ) async -> OfflineMapCatalogCredential? {
        do {
            return try await load()
        } catch {
            return nil
        }
    }
}

nonisolated struct OfflineMapReaderCapabilities: Codable, Equatable, Sendable {
    struct StreamFormat: Codable, Equatable, Sendable {
        let format: String
        let manifestSchemaVersions: [Int]
    }

    struct Renderer: Codable, Equatable, Sendable {
        let renderer: String
        let formatVersions: [Int]
        let features: [String]
    }

    let schemaVersion: Int
    let streamFormats: [StreamFormat]
    let renderers: [Renderer]

    static let current = Self(
        schemaVersion: 1,
        streamFormats: [
            StreamFormat(
                format: OfflineMapArtifact.bikeMapStreamFormat,
                manifestSchemaVersions: [1]
            ),
        ],
        renderers: [
            Renderer(
                renderer: "esp32-fmb",
                formatVersions: [1, 2, 3, 4, 5],
                features: [
                    "3d-buildings", "building-pages", "contours", "map-pois",
                    "street-labels", "fine-hillshade",
                ]
            ),
        ]
    )
}

nonisolated struct OfflineMapReaderRequirements: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let streamFormat: String
    let manifestSchemaVersion: Int
    let renderer: String
    let rendererFormatVersion: Int
    let requiredFeatures: [String]
}

nonisolated struct OfflineMapTopographyCompanionRequirements: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let role: String
    let mapContentReceipt: String
    let mapId: String
    let profileVersion: Int
    let intermediateSha256: String
    let sourcePolicySha256: String
    let attributionSha256: String
}

nonisolated enum OfflineMapReaderCompatibilityPolicy {
    static func isCompatible(
        artifact: OfflineMapCatalogArtifact,
        map: OfflineMapCatalogMap,
        capabilities: OfflineMapReaderCapabilities = .current
    ) -> Bool {
        guard let requirements = artifact.readerRequirements,
              requirements.streamFormat == artifact.format,
              requirements.renderer == map.renderer,
              requirements.rendererFormatVersion == map.rendererFormatVersion,
              // Features derived from the files (not declared by the map):
              // fine hillshade on target 4, building pages on any target.
              Set(requirements.requiredFeatures).subtracting(
                map.rendererFormatVersion == 4
                    ? ["fine-hillshade", "building-pages"] : ["building-pages"]
              ) == Set(map.features) else {
            return false
        }
        return supports(requirements, capabilities: capabilities)
    }

    static func supports(
        _ requirements: OfflineMapReaderRequirements,
        capabilities: OfflineMapReaderCapabilities = .current
    ) -> Bool {
        guard capabilities.schemaVersion == 1,
              requirements.schemaVersion == 1,
              requirements.manifestSchemaVersion > 0,
              requirements.rendererFormatVersion > 0,
              isUniqueBounded(requirements.requiredFeatures, allowsEmpty: true) else {
            return false
        }
        let supportsStream = capabilities.streamFormats.contains { stream in
            stream.format == requirements.streamFormat &&
                isUniqueBounded(stream.manifestSchemaVersions) &&
                stream.manifestSchemaVersions.contains(requirements.manifestSchemaVersion)
        }
        guard supportsStream else { return false }
        return capabilities.renderers.contains { renderer in
            renderer.renderer == requirements.renderer &&
                isUniqueBounded(renderer.formatVersions) &&
                renderer.formatVersions.contains(requirements.rendererFormatVersion) &&
                isUniqueBounded(renderer.features) &&
                Set(requirements.requiredFeatures).isSubset(of: Set(renderer.features))
        }
    }

    private static func isUniqueBounded<T: Hashable>(
        _ values: [T],
        allowsEmpty: Bool = false
    ) -> Bool {
        (allowsEmpty || !values.isEmpty) &&
            values.count <= 32 &&
            Set(values).count == values.count
    }
}

/// The single contour-companion contract shared by catalog and direct-job
/// delivery. A map's contours layer is declared by its signed manifest (and
/// mirrored by its verified feature list); that layer alone decides whether
/// exactly one iPhone companion is required. Renderer versions never do.
nonisolated enum OfflineMapTopographyCompanionPolicy {
    static let format = "topography-ios-v1"
    static let mediaType = "application/vnd.bicino.topography+sqlite3"
    static let contoursFeature = "contours"
    static let maximumBytes: Int64 = 256 * 1024 * 1024

    static func requiresCompanion(features: [String]) -> Bool {
        features.contains(contoursFeature)
    }

    static func compatibleCompanion(
        for map: OfflineMapCatalogMap,
        deliveryTier: String
    ) -> OfflineMapCatalogArtifact? {
        guard requiresCompanion(features: map.features),
              let contentReceipt = map.contentReceipt,
              isSHA256(contentReceipt) else {
            return nil
        }
        let preferredTier = deliveryTier.lowercased()
        guard ["development", "production"].contains(preferredTier) else {
            return nil
        }
        let candidates = map.artifacts.filter { artifact in
            guard artifact.format == format,
                  artifact.deliveryTier.lowercased() == preferredTier,
                  let requirements = artifact.companionRequirements,
                  requirements.schemaVersion == 1,
                  requirements.role == format,
                  requirements.profileVersion == 1 else {
                return false
            }
            return (try? validateDeliveryIdentity(
                artifact.platformArtifact,
                mapID: map.mapId,
                mapContentReceipt: contentReceipt
            )) != nil
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// Selects the companion a verified stream requires, or proves that a
    /// contour-free stream was delivered without one.
    static func requiredCompanion(
        in artifacts: [OfflineMapArtifact],
        signedTopography: VerifiedBikeMapTopography?
    ) throws -> OfflineMapArtifact? {
        let companions = artifacts.filter(\.isTopographyCompanion)
        guard signedTopography != nil else {
            guard companions.isEmpty else {
                throw OfflineMapTopographyCompanionError.undeclared
            }
            return nil
        }
        guard companions.count <= 1 else {
            throw OfflineMapTopographyCompanionError.ambiguous
        }
        guard let companion = companions.first else {
            throw OfflineMapTopographyCompanionError.missing
        }
        return companion
    }

    /// Binds one delivery record to the exact signed map it decorates before
    /// any companion byte is downloaded or saved.
    static func validate(
        _ artifact: OfflineMapArtifact,
        mapID: String,
        mapContentReceipt: String,
        signedTopography: VerifiedBikeMapTopography
    ) throws {
        try validateDeliveryIdentity(
            artifact,
            mapID: mapID,
            mapContentReceipt: mapContentReceipt
        )
        guard signedTopography.profileVersion == 1,
              artifact.intermediateSha256 == signedTopography.intermediateSHA256,
              artifact.sourcePolicySha256 == signedTopography.sourcePolicySHA256,
              artifact.attributionSha256 == signedTopography.attributionSHA256 else {
            throw OfflineMapTopographyCompanionError.mismatched
        }
    }

    private static func validateDeliveryIdentity(
        _ artifact: OfflineMapArtifact,
        mapID: String,
        mapContentReceipt: String
    ) throws {
        let objectKeyPrefix = "maps/\(mapID)/\(format)"
        let objectKeySuffix = "\(mapContentReceipt)/\(artifact.sha256).btopo"
        guard artifact.isTopographyCompanion,
              artifact.mediaType == mediaType,
              artifact.filename == "\(mapID).btopo",
              (512...maximumBytes).contains(artifact.bytes),
              isSHA256(artifact.sha256),
              isSHA256(mapContentReceipt),
              artifact.mapContentReceipt == mapContentReceipt,
              [
                  "\(objectKeyPrefix)/\(objectKeySuffix)",
                  "\(objectKeyPrefix)/production/\(objectKeySuffix)",
              ].contains(artifact.objectKey),
              [
                  artifact.intermediateSha256,
                  artifact.sourcePolicySha256,
                  artifact.attributionSha256,
              ].allSatisfy({ $0.map(isSHA256) == true }) else {
            throw OfflineMapTopographyCompanionError.mismatched
        }
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
    }
}

nonisolated enum OfflineMapTopographyCompanionError: LocalizedError, Equatable {
    case missing
    case ambiguous
    case undeclared
    case mismatched
    case unverified
    case requiresSignedStream

    var errorDescription: String? {
        switch self {
        case .missing:
            return String(localized: "This map includes contours, but its iPhone contour file is missing. Download the map again.")
        case .ambiguous:
            return String(localized: "This map arrived with more than one iPhone contour file. Download the map again.")
        case .undeclared:
            return String(localized: "This map has no contour layer but arrived with a contour file. Download the map again.")
        case .mismatched:
            return String(localized: "The iPhone contour file does not belong to this map. Download the map again.")
        case .unverified:
            return String(localized: "The iPhone contour file failed verification. Download the map again.")
        case .requiresSignedStream:
            return String(localized: "Contour maps require a signed map stream. Download the map again with the current app.")
        }
    }
}

nonisolated final class OfflineMapCatalogCredentialStore: @unchecked Sendable {
    private static let service = "vc.8o.bicino.map-library"
    private static let productionAccount = "shared-library-v1"
#if os(iOS)
    private static let missingEntitlementStatus = OSStatus(-34_018)
#endif
    private let defaults: UserDefaults
    private let account: String
    private let fallbackDefaultsKey: String

    init(
        defaults: UserDefaults = .standard,
        catalogHost: String? = OfflineMapCatalogConfig.catalogHost
    ) {
        self.defaults = defaults
        if catalogHost?.lowercased() == OfflineMapCatalogConfig.developmentHost {
            self.account = "\(Self.productionAccount).\(OfflineMapCatalogConfig.developmentHost)"
            self.fallbackDefaultsKey =
                "\(Self.service).\(OfflineMapCatalogConfig.developmentHost)"
        } else {
            self.account = Self.productionAccount
            self.fallbackDefaultsKey = Self.service
        }
    }

    func load() -> OfflineMapCatalogCredential? {
#if os(iOS)
        let shared = loadFromKeychain(
            accessGroup: OfflineMapCatalogConfig.sharedKeychainAccessGroup
        )
        if let credential = shared.credential {
            return credential
        }
        guard shared.status == errSecItemNotFound ||
                shared.status == Self.missingEntitlementStatus else {
            return nil
        }
        return loadFromKeychain(accessGroup: nil).credential
#else
        guard let data = defaults.data(forKey: fallbackDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(OfflineMapCatalogCredential.self, from: data)
#endif
    }

    func save(_ credential: OfflineMapCatalogCredential) throws {
        let data = try JSONEncoder().encode(credential)
#if os(iOS)
        let sharedStatus = saveToKeychain(
            data,
            accessGroup: OfflineMapCatalogConfig.sharedKeychainAccessGroup
        )
        if sharedStatus == errSecSuccess {
            return
        }
        guard sharedStatus == Self.missingEntitlementStatus else {
            throw OfflineMapCatalogError.keychain(sharedStatus)
        }
        let localStatus = saveToKeychain(data, accessGroup: nil)
        guard localStatus == errSecSuccess else {
            throw OfflineMapCatalogError.keychain(localStatus)
        }
#else
        defaults.set(data, forKey: fallbackDefaultsKey)
#endif
    }

    func saveAnonymousBootstrapIfAbsent(
        _ credential: OfflineMapCatalogCredential
    ) throws -> OfflineMapCatalogCredential {
        let data = try JSONEncoder().encode(credential)
#if os(iOS)
        let sharedStatus = addToKeychain(
            data,
            accessGroup: OfflineMapCatalogConfig.sharedKeychainAccessGroup
        )
        switch sharedStatus {
        case errSecSuccess:
            return credential
        case errSecDuplicateItem:
            guard let winner = loadFromKeychain(
                accessGroup: OfflineMapCatalogConfig.sharedKeychainAccessGroup
            ).credential else {
                throw OfflineMapCatalogError.invalidResponse
            }
            return winner
        case Self.missingEntitlementStatus:
            let localStatus = addToKeychain(data, accessGroup: nil)
            switch localStatus {
            case errSecSuccess:
                return credential
            case errSecDuplicateItem:
                guard let winner = loadFromKeychain(accessGroup: nil).credential else {
                    throw OfflineMapCatalogError.invalidResponse
                }
                return winner
            default:
                throw OfflineMapCatalogError.keychain(localStatus)
            }
        default:
            throw OfflineMapCatalogError.keychain(sharedStatus)
        }
#else
        if let winner = load() {
            return winner
        }
        defaults.set(data, forKey: fallbackDefaultsKey)
        return load() ?? credential
#endif
    }

#if os(iOS)
    private func keychainIdentity(accessGroup: String?) -> [String: Any] {
        var identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup {
            identity[kSecAttrAccessGroup as String] = accessGroup
        }
        return identity
    }

    private func loadFromKeychain(
        accessGroup: String?
    ) -> (status: OSStatus, credential: OfflineMapCatalogCredential?) {
        var query = keychainIdentity(accessGroup: accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let credential = try? JSONDecoder().decode(
                OfflineMapCatalogCredential.self,
                from: data
              ) else {
            return (status, nil)
        }
        return (status, credential)
    }

    private func saveToKeychain(
        _ data: Data,
        accessGroup: String?
    ) -> OSStatus {
        let identity = keychainIdentity(accessGroup: accessGroup)
        let update = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(
            identity as CFDictionary,
            update as CFDictionary
        )
        guard updateStatus == errSecItemNotFound else {
            return updateStatus
        }
        var item = identity
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] =
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(item as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            return SecItemUpdate(
                identity as CFDictionary,
                update as CFDictionary
            )
        }
        return addStatus
    }

    private func addToKeychain(
        _ data: Data,
        accessGroup: String?
    ) -> OSStatus {
        var item = keychainIdentity(accessGroup: accessGroup)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] =
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil)
    }
#endif
}

nonisolated struct OfflineMapCatalogArtifact: Codable, Equatable, Sendable {
    let artifactId: String
    let objectKey: String
    let format: String
    let mediaType: String
    let filename: String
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
    let deliveryTier: String
    var readerRequirements: OfflineMapReaderRequirements? = nil
    var companionRequirements: OfflineMapTopographyCompanionRequirements? = nil

    var platformArtifact: OfflineMapArtifact {
        OfflineMapArtifact(
            format: format,
            mediaType: mediaType,
            filename: filename,
            objectKey: objectKey,
            bytes: bytes,
            sha256: sha256,
            manifestReceipt: manifestReceipt,
            signedManifestReceipt: signedManifestReceipt,
            signatureKeyId: signatureKeyId,
            signatureKeySha256: signatureKeySha256,
            producerBuildSha256: producerBuildSha256,
            producerImageDigest: producerImageDigest,
            requiredIosBuild: requiredIosBuild,
            requiredIosGitSha: requiredIosGitSha,
            requiredIosBuildSha256: requiredIosBuildSha256,
            requiredFirmwareVersion: requiredFirmwareVersion,
            requiredFirmwareBuild: requiredFirmwareBuild,
            requiredFirmwareGitSha: requiredFirmwareGitSha,
            mapContentReceipt: companionRequirements?.mapContentReceipt,
            intermediateSha256: companionRequirements?.intermediateSha256,
            sourcePolicySha256: companionRequirements?.sourcePolicySha256,
            attributionSha256: companionRequirements?.attributionSha256
        )
    }
}

nonisolated struct OfflineMapCatalogMap: Codable, Equatable, Sendable, Identifiable {
    var id: String { mapEntryId }
    let mapEntryId: String
    let mapId: String
    var contentReceipt: String? = nil
    var alias: String
    let aliasSource: String
    let aliasRevision: Int
    let canonicalName: String
    let originChannel: String
    let sourceRegionName: String?
    let bounds: [Double]?
    let renderer: String
    let rendererFormatVersion: Int
    let features: [String]
    let deliveryState: String
    let generatedAt: String?
    let addedAt: String
    let updatedAt: String
    let artifacts: [OfflineMapCatalogArtifact]
}

nonisolated struct OfflineMapSharePreview: Codable, Equatable, Sendable {
    let shareId: String
    let mapEntryId: String
    let title: String
    let bounds: [Double]?
    let renderer: String
    let rendererFormatVersion: Int
    let features: [String]
    let approximateBytes: Int64
    let deliveryState: String
    let expiresAt: String?
}

nonisolated struct OfflineMapCreatedShare: Codable, Equatable, Sendable {
    let shareId: String
    let url: URL
    let title: String
    let expiresAt: String?
}

nonisolated struct OfflineMapCatalogShare: Codable, Equatable, Sendable, Identifiable {
    var id: String { shareId }
    let shareId: String
    let mapEntryId: String
    let title: String
    let createdAt: String
    let expiresAt: String?
    let revokedAt: String?
    let claimCount: Int

    var isActive: Bool {
        guard revokedAt == nil else { return false }
        guard let expiresAt else { return true }
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [
            .withInternetDateTime,
            .withFractionalSeconds,
        ]
        let date = fractionalFormatter.date(from: expiresAt) ??
            ISO8601DateFormatter().date(from: expiresAt)
        return date.map { $0 > Date() } ?? false
    }
}

nonisolated struct OfflineMapLibraryLinkCode: Codable, Equatable, Sendable {
    let code: String
    let expiresAt: String
}

nonisolated struct OfflineMapCatalogDownloadGrant: Codable, Equatable, Sendable {
    let downloadURL: URL
    let expiresAt: String
    let artifact: OfflineMapCatalogArtifact
    let companion: OfflineMapCatalogCompanionDownloadGrant?
}

nonisolated struct OfflineMapCatalogCompanionDownloadGrant: Codable, Equatable, Sendable {
    let downloadURL: URL
    let expiresAt: String
    let artifact: OfflineMapCatalogArtifact
}

nonisolated enum OfflineMapCatalogAliasPolicy {
    static func normalizedAlias(_ value: String) -> String? {
        guard !value.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .control
        }) else {
            return nil
        }
        // Match ECMAScript String.prototype.trim exactly after rejecting Cc.
        // Foundation's whitespace set also contains U+200B, which JavaScript
        // deliberately preserves, so using it would split the client/server
        // alias contract for invisible format scalars.
        let catalogTrimCharacters = CharacterSet(
            charactersIn:
                "\u{0020}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}" +
                "\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}" +
                "\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}"
        )
        let alias = value
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: catalogTrimCharacters)
        guard !alias.isEmpty,
              alias.unicodeScalars.count <= 80,
              alias.utf8.count <= 240 else {
            return nil
        }
        return alias
    }

    static func aliasToApplyAfterAttachment(
        localDisplayName: String?,
        userDefinedDisplayName: Bool?,
        attachedAlias: String
    ) -> String? {
        guard userDefinedDisplayName == true,
              let localDisplayName,
              let alias = normalizedAlias(localDisplayName),
              alias != attachedAlias else {
            return nil
        }
        return alias
    }
}

nonisolated enum OfflineMapCatalogPendingAliasState: String, Codable, Equatable, Sendable {
    case pending
    case conflict
}

nonisolated struct OfflineMapCatalogPendingAlias: Codable, Equatable, Sendable {
    let mapEntryID: String
    let alias: String
    let expectedRevision: Int
    var state: OfflineMapCatalogPendingAliasState
}

nonisolated enum OfflineMapCatalogPendingAliasPolicy {
    enum Resolution: Equatable {
        case retry
        case fulfilled
        case conflict
    }

    static func resolution(
        pending: OfflineMapCatalogPendingAlias,
        remoteAlias: String,
        remoteRevision: Int
    ) -> Resolution {
        if remoteAlias == pending.alias {
            return .fulfilled
        }
        guard pending.state == .pending,
              remoteRevision == pending.expectedRevision else {
            return .conflict
        }
        return .retry
    }

    static func belongsToRequestSnapshot(
        currentToken: UUID?,
        requestStartToken: UUID?
    ) -> Bool {
        guard let requestStartToken else { return false }
        return currentToken == requestStartToken
    }
}

nonisolated final class OfflineMapCatalogPendingAliasStore: @unchecked Sendable {
    private static let keyPrefix = "vc.8o.bicino.map-library.pending-aliases-v1"
    private let defaults: UserDefaults
    private let key: String

    init(
        defaults: UserDefaults = .standard,
        catalogHost: String? = OfflineMapCatalogConfig.catalogHost
    ) {
        self.defaults = defaults
        let namespace = catalogHost?.lowercased() == OfflineMapCatalogConfig.developmentHost
            ? OfflineMapCatalogConfig.developmentHost
            : OfflineMapCatalogConfig.productionHost
        self.key = "\(Self.keyPrefix).\(namespace)"
    }

    func load() -> [String: OfflineMapCatalogPendingAlias] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(
                [String: OfflineMapCatalogPendingAlias].self,
                from: data
              ) else {
            return [:]
        }
        return decoded.filter { mapEntryID, pending in
            mapEntryID == pending.mapEntryID &&
                OfflineMapCatalogLocalArtifactPolicy.filename(
                    mapEntryID: mapEntryID,
                    fileExtension: "bmap"
                ) != nil &&
                OfflineMapCatalogAliasPolicy.normalizedAlias(pending.alias) == pending.alias &&
                pending.expectedRevision >= 0
        }
    }

    func save(_ pendingAliases: [String: OfflineMapCatalogPendingAlias]) {
        guard !pendingAliases.isEmpty else {
            defaults.removeObject(forKey: key)
            return
        }
        guard let data = try? JSONEncoder().encode(pendingAliases) else { return }
        defaults.set(data, forKey: key)
    }
}

@MainActor
final class OfflineMapCatalogCredentialCoordinator {
    private var inFlight: (
        id: UUID,
        task: Task<OfflineMapCatalogCredential, Error>
    )?

    func credential(
        loadExisting: @escaping @MainActor () -> OfflineMapCatalogCredential?,
        bootstrap: @escaping @MainActor (String?) async throws -> OfflineMapCatalogCredential,
        persistAnonymousBootstrap: @escaping @MainActor (
            OfflineMapCatalogCredential
        ) throws -> OfflineMapCatalogCredential
    ) async throws -> OfflineMapCatalogCredential {
        if let inFlight {
            return try await inFlight.task.value
        }

        let id = UUID()
        let task = Task { @MainActor in
            let existing = loadExisting()
            let credential = try await bootstrap(existing?.credential)
            return try persistAnonymousBootstrap(credential)
        }
        inFlight = (id, task)
        do {
            let credential = try await task.value
            if inFlight?.id == id {
                inFlight = nil
            }
            return credential
        } catch {
            if inFlight?.id == id {
                inFlight = nil
            }
            throw error
        }
    }
}

nonisolated enum OfflineMapCatalogReconciliationPolicy {
    static func matchingMapIndex(
        catalogMapEntryID: String?,
        localArtifactSHA256s: Set<String>,
        catalogMaps: [OfflineMapCatalogMap]
    ) -> Int? {
        if let catalogMapEntryID {
            return catalogMaps.firstIndex { $0.mapEntryId == catalogMapEntryID }
        }
        guard !localArtifactSHA256s.isEmpty else { return nil }
        let matches = catalogMaps.indices.filter { index in
            catalogMaps[index].artifacts.contains {
                localArtifactSHA256s.contains($0.sha256)
            }
        }
        return matches.count == 1 ? matches[0] : nil
    }
}

nonisolated enum OfflineMapShareLink {
    static func token(
        from url: URL,
        catalogHost: String? = OfflineMapCatalogConfig.catalogHost
    ) -> String? {
        guard let catalogHost else { return nil }
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == catalogHost.lowercased(),
              url.user == nil,
              url.password == nil,
              url.port == nil,
              url.query == nil,
              url.fragment == nil else {
            return nil
        }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true)
        let token: Substring
        if parts.count == 2, parts[0] == "s" {
            token = parts[1]
        } else if parts.count == 3, parts[0] == "dev", parts[1] == "s" {
            token = parts[2]
        } else {
            return nil
        }
        guard token.range(of: "^[A-Za-z0-9_-]{32,128}$", options: .regularExpression) != nil else {
            return nil
        }
        return String(token)
    }
}

nonisolated struct OfflineMapCatalogClient: Sendable {
    let baseURL: URL
    let session: URLSession
    private let endpointSelector: BicinoEndpointSelector?

    init(
        baseURL: URL? = nil,
        session: URLSession = .shared,
        endpointSelector: BicinoEndpointSelector? = nil
    ) throws {
        guard let baseURL = baseURL ?? OfflineMapCatalogConfig.baseURL,
              baseURL.scheme == "https",
              let host = baseURL.host?.lowercased(),
              OfflineMapCatalogConfig.isAllowedCatalogHost(host),
              baseURL.port == nil,
              baseURL.path.isEmpty || baseURL.path == "/" else {
            throw OfflineMapCatalogError.invalidConfiguration
        }
        self.baseURL = baseURL
        self.session = session
        self.endpointSelector =
            baseURL == URL(string: "https://\(OfflineMapCatalogConfig.productionHost)")
            ? endpointSelector : nil
    }

    func bootstrap(existingCredential: String?) async throws -> OfflineMapCatalogCredential {
        var request = try request(path: "/v1/libraries/bootstrap", method: "POST")
        authorize(existingCredential, request: &request)
        let response: BootstrapResponse = try await send(request)
        if let credential = response.credential {
            return OfflineMapCatalogCredential(
                libraryId: response.libraryId,
                credential: credential
            )
        }
        guard let existingCredential else { throw OfflineMapCatalogError.invalidResponse }
        return OfflineMapCatalogCredential(
            libraryId: response.libraryId,
            credential: existingCredential
        )
    }

    func maps(credential: String) async throws -> [OfflineMapCatalogMap] {
        var result: [OfflineMapCatalogMap] = []
        var cursor: String?
        repeat {
            var path = "/v1/library/maps?limit=100"
            if let cursor {
                path += "&cursor=\(cursor.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")"
            }
            var request = try request(path: path)
            authorize(credential, request: &request)
            let page: MapsResponse = try await send(request)
            result.append(contentsOf: page.maps)
            cursor = page.nextCursor
            if result.count > 10_000 { throw OfflineMapCatalogError.invalidResponse }
        } while cursor != nil
        return result
    }

    func updateAlias(
        mapEntryId: String,
        alias: String,
        expectedRevision: Int,
        credential: String
    ) async throws -> OfflineMapCatalogMap {
        try await mutation(
            path: "/v1/library/maps/\(encodedPath(mapEntryId))",
            method: "PATCH",
            body: AliasRequest(alias: alias, expectedRevision: expectedRevision),
            credential: credential
        )
    }

    func removeMapFromLibrary(
        mapEntryId: String,
        credential: String
    ) async throws {
        var request = try request(
            path: "/v1/library/maps/\(encodedPath(mapEntryId))",
            method: "DELETE"
        )
        authorize(credential, request: &request)
        try await sendNoContent(request, expectedStatus: 204)
    }

    func createShare(
        mapEntryId: String,
        credential: String
    ) async throws -> OfflineMapCreatedShare {
        try await mutation(
            path: "/v1/library/maps/\(encodedPath(mapEntryId))/shares",
            method: "POST",
            body: EmptyRequest(),
            credential: credential
        )
    }

    func shares(credential: String) async throws -> [OfflineMapCatalogShare] {
        var result: [OfflineMapCatalogShare] = []
        var cursor: String?
        repeat {
            var path = "/v1/library/shares?limit=100"
            if let cursor {
                path += "&cursor=\(cursor.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")"
            }
            var request = try request(path: path)
            authorize(credential, request: &request)
            let page: SharesResponse = try await send(request)
            result.append(contentsOf: page.shares)
            cursor = page.nextCursor
            if result.count > 10_000 { throw OfflineMapCatalogError.invalidResponse }
        } while cursor != nil
        return result
    }

    func revokeShare(
        shareId: String,
        credential: String
    ) async throws {
        var request = try request(
            path: "/v1/library/shares/\(encodedPath(shareId))",
            method: "DELETE"
        )
        authorize(credential, request: &request)
        try await sendNoContent(request, expectedStatus: 204)
    }

    func createLinkCode(
        credential: String
    ) async throws -> OfflineMapLibraryLinkCode {
        try await mutation(
            path: "/v1/libraries/link-codes",
            method: "POST",
            body: EmptyRequest(),
            credential: credential
        )
    }

    func claimLinkCode(
        _ code: String,
        credential: String
    ) async throws -> OfflineMapCatalogCredential {
        let normalized = code
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        guard normalized.range(
            of: "^[A-Z0-9_-]{4}-[A-Z0-9_-]{4}$",
            options: .regularExpression
        ) != nil else {
            throw OfflineMapCatalogError.invalidResponse
        }
        let response: LinkClaimResponse = try await mutation(
            path: "/v1/libraries/link-codes/\(encodedPath(normalized))/claim",
            method: "POST",
            body: EmptyRequest(),
            credential: credential
        )
        return OfflineMapCatalogCredential(
            libraryId: response.libraryId,
            credential: credential
        )
    }

    func previewShare(token: String) async throws -> OfflineMapSharePreview {
        let request = try request(path: "/v1/shares/\(encodedPath(token))")
        return try await send(request)
    }

    func claimShare(
        token: String,
        credential: String
    ) async throws -> OfflineMapCatalogMap {
        try await mutation(
            path: "/v1/shares/\(encodedPath(token))/claim",
            method: "POST",
            body: EmptyRequest(),
            credential: credential
        )
    }

    func downloadGrant(
        mapEntryId: String,
        channel: String,
        trustStore: BikeMapStreamTrustStore,
        appIdentity: MapStreamAppBuildIdentity?,
        credential: String
    ) async throws -> OfflineMapCatalogDownloadGrant {
        guard let appIdentity, appIdentity.isReleaseGrade else {
            throw OfflineMapCatalogError.missingBuildIdentity
        }
        let acceptedSigners = (trustStore.capabilityHeaderValue ?? "")
            .split(separator: ",")
            .compactMap { value -> AcceptedSigner? in
                let parts = value.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { return nil }
                return AcceptedSigner(keyId: String(parts[0]), keySha256: String(parts[1]))
            }
        guard !acceptedSigners.isEmpty else {
            throw OfflineMapCatalogError.missingCompatibleArtifact
        }
        let origin = try await selectedOrigin()
        let grant: OfflineMapCatalogDownloadGrant = try await mutation(
            path: "/v1/library/maps/\(encodedPath(mapEntryId))/download-grants",
            method: "POST",
            body: DownloadGrantRequest(
                channel: channel,
                acceptedSigners: acceptedSigners,
                readerCapabilities: .current,
                appIdentity: AppIdentityRequest(
                    build: appIdentity.build,
                    gitSha: appIdentity.gitSha,
                    buildSha256: appIdentity.componentSha256
                )
            ),
            credential: credential,
            selectedOrigin: origin
        )
        guard origin.host == OfflineMapCatalogConfig.proxyHost else { return grant }
        return OfflineMapCatalogDownloadGrant(
            downloadURL: try Self.proxyDownloadURL(grant.downloadURL),
            expiresAt: grant.expiresAt,
            artifact: grant.artifact,
            companion: try grant.companion.map {
                OfflineMapCatalogCompanionDownloadGrant(
                    downloadURL: try Self.proxyDownloadURL($0.downloadURL),
                    expiresAt: $0.expiresAt,
                    artifact: $0.artifact
                )
            }
        )
    }

    static func proxyDownloadURL(_ url: URL) throws -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "https",
              components.host == OfflineMapCatalogConfig.productionHost,
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil,
              components.percentEncodedPath.range(
                  of: "^/v1/downloads/[A-Za-z0-9_-]+$", options: .regularExpression
              ) != nil else { throw OfflineMapCatalogError.invalidResponse }
        components.host = OfflineMapCatalogConfig.proxyHost
        guard let url = components.url else { throw OfflineMapCatalogError.invalidResponse }
        return url
    }

    func downloadHost(for grantURL: URL) -> String? {
        guard let host = grantURL.host?.lowercased() else { return nil }
        if host == baseURL.host?.lowercased() { return host }
        if endpointSelector != nil,
           host == OfflineMapCatalogConfig.proxyHost { return host }
        return nil
    }

    private func mutation<Request: Encodable, Response: Decodable>(
        path: String,
        method: String,
        body: Request,
        credential: String,
        selectedOrigin: URL? = nil
    ) async throws -> Response {
        var request = try request(path: path, method: method)
        authorize(credential, request: &request)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try await send(request, selectedOrigin: selectedOrigin)
    }

    private func request(path: String, method: String = "GET") throws -> URLRequest {
        guard path.hasPrefix("/v1/"),
              let url = URL(string: path, relativeTo: baseURL)?.absoluteURL,
              url.scheme == "https",
              url.host?.lowercased() == baseURL.host?.lowercased() else {
            throw OfflineMapCatalogError.invalidConfiguration
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    private func authorize(_ credential: String?, request: inout URLRequest) {
        if let credential, !credential.isEmpty {
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        }
    }

    private func selectedOrigin() async throws -> URL {
        guard let endpointSelector else { return baseURL }
        return try await endpointSelector.endpoint(for: .catalog)
    }

    private func routedRequest(_ request: URLRequest, origin: URL) throws -> URLRequest {
        guard origin != baseURL else { return request }
        guard var components = request.url.flatMap({
            URLComponents(url: $0, resolvingAgainstBaseURL: false)
        }), components.host == baseURL.host, let host = origin.host else {
            throw OfflineMapCatalogError.invalidConfiguration
        }
        components.host = host
        guard let url = components.url else { throw OfflineMapCatalogError.invalidConfiguration }
        var routed = request
        routed.url = url
        return routed
    }

    private func send<Response: Decodable>(
        _ request: URLRequest, selectedOrigin: URL? = nil
    ) async throws -> Response {
        let origin: URL
        if let selectedOrigin {
            origin = selectedOrigin
        } else {
            origin = try await self.selectedOrigin()
        }
        let (data, response) = try await data(for: routedRequest(request, origin: origin))
        guard let http = response as? HTTPURLResponse else {
            throw OfflineMapCatalogError.invalidResponse
        }
        guard 200..<300 ~= http.statusCode else {
            let detail = String(data: data.prefix(4096), encoding: .utf8) ?? ""
            throw OfflineMapCatalogError.serverStatus(http.statusCode, detail)
        }
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw OfflineMapCatalogError.invalidResponse
        }
    }

    private func sendNoContent(
        _ request: URLRequest,
        expectedStatus: Int
    ) async throws {
        let origin = try await selectedOrigin()
        let (data, response) = try await data(for: routedRequest(request, origin: origin))
        guard let http = response as? HTTPURLResponse else {
            throw OfflineMapCatalogError.invalidResponse
        }
        guard http.statusCode == expectedStatus else {
            let detail = String(data: data.prefix(4096), encoding: .utf8) ?? ""
            throw OfflineMapCatalogError.serverStatus(http.statusCode, detail)
        }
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
            error, for: .catalog, requestURL: requestURL
        )
    }

    private func encodedPath(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
    }
}

nonisolated private struct BootstrapResponse: Decodable {
    let libraryId: String
    let credential: String?
}

nonisolated private struct MapsResponse: Decodable {
    let maps: [OfflineMapCatalogMap]
    let nextCursor: String?
}
nonisolated private struct SharesResponse: Decodable {
    let shares: [OfflineMapCatalogShare]
    let nextCursor: String?
}
nonisolated private struct LinkClaimResponse: Decodable {
    let libraryId: String
}

nonisolated private struct EmptyRequest: Encodable {}
nonisolated private struct AliasRequest: Encodable {
    let alias: String
    let expectedRevision: Int
}
nonisolated private struct AcceptedSigner: Encodable {
    let keyId: String
    let keySha256: String
}
nonisolated private struct AppIdentityRequest: Encodable {
    let build: String
    let gitSha: String
    let buildSha256: String
}
nonisolated private struct DownloadGrantRequest: Encodable {
    let channel: String
    let acceptedSigners: [AcceptedSigner]
    let readerCapabilities: OfflineMapReaderCapabilities
    let appIdentity: AppIdentityRequest
}
