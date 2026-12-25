//
//  OfflineMapManager.swift
//  BikeComputer
//
//  Coordinates offline map platform requests from the settings UI.
//

import CoreLocation
import Combine
import Foundation
import Darwin
#if canImport(UIKit)
import UIKit
#endif
#if canImport(UIKit) && canImport(MapKit)
import MapKit
#endif
#if os(iOS)
import Security
#endif

private enum OfflineMapDefaults {
    nonisolated static let serverURLKey = "offlineMap.serverURL"
    nonisolated static let centerLatitudeKey = "offlineMap.centerLatitude"
    nonisolated static let centerLongitudeKey = "offlineMap.centerLongitude"
    nonisolated static let sideLengthKey = "offlineMap.sideLengthKm"
    nonisolated static let topographicMapsEnabledKey =
        "offlineMap.topographicMapsEnabled.v1"
    nonisolated static let includeTopographyInNewMapsKey =
        "offlineMap.includeTopographyInNewMaps.v1"
    nonisolated static let activeTopographyAssociationKey =
        "offlineMap.activeTopographyAssociation.v1"
    nonisolated static let packDisplayNamesKey = "offlineMap.packDisplayNames"
    nonisolated static let lastTransferMapIdKey = "offlineMap.lastTransfer.mapId"
    nonisolated static let lastTransferSessionIdKey = "offlineMap.lastTransfer.sessionId"
    nonisolated static let lastTransferPreviousMapIdKey = "offlineMap.lastTransfer.previousMapId"
    nonisolated static let lastTransferPreviousSessionIdKey = "offlineMap.lastTransfer.previousSessionId"
    nonisolated static let lastTransferPreviousSequenceKey = "offlineMap.lastTransfer.previousSequence"
    nonisolated static let lastTransferAcceptedSequenceKey = "offlineMap.lastTransfer.acceptedSequence"
    nonisolated static let lastTransferOutcomeKey = "offlineMap.lastTransfer.outcome"
    nonisolated static let lastTransferProtocolKey = "offlineMap.lastTransfer.protocol"
    nonisolated static let lastTransferStreamFormatKey = "offlineMap.lastTransfer.streamFormat"
    nonisolated static let lastTransferArtifactFilenameKey = "offlineMap.lastTransfer.artifactFilename"
    nonisolated static let lastTransferBackgroundTaskIDKey = "offlineMap.lastTransfer.backgroundTaskID"
    nonisolated static let mapJobPollIntervalNanoseconds: UInt64 = 2_000_000_000
    nonisolated static let activationConfirmationTimeout: TimeInterval = 10 * 60
    nonisolated static let activationPollIntervalNanoseconds: UInt64 = 2_000_000_000
    nonisolated static let legacyServerURLs = [
        "http://rhi0maej6bwo33hn0im6h4lf.178.18.245.246.sslip.io"
    ]
}

nonisolated enum OfflineMapSharedSecretMigration {
    private static let legacyKeys = [
        "offlineMap.apiToken",
        "offlineMap.activeJobAPIToken",
    ]

    static func removeLegacyValues(defaults: UserDefaults) {
        for key in legacyKeys {
            defaults.removeObject(forKey: key)
        }
    }

    static func migrateCustomServerValues(
        defaults: UserDefaults,
        tokenStore: OfflineMapLegacyBearerTokenStore
    ) {
        let candidates = [
            (
                serverKey: "offlineMap.activeJobServerURL",
                tokenKey: "offlineMap.activeJobAPIToken"
            ),
            (
                serverKey: "offlineMap.serverURL",
                tokenKey: "offlineMap.apiToken"
            ),
        ]
        for candidate in candidates {
            let server = defaults.string(forKey: candidate.serverKey) ?? ""
            let token = defaults.string(forKey: candidate.tokenKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !token.isEmpty, !OfflineMapServerIdentity.isManaged(server) else {
                defaults.removeObject(forKey: candidate.tokenKey)
                continue
            }
            do {
                try tokenStore.save(token, serverURLString: server)
                defaults.removeObject(forKey: candidate.tokenKey)
            } catch {
                // Leave the legacy value available if secure migration failed.
            }
        }
    }

    static func legacyCustomToken(
        serverURLString: String,
        defaults: UserDefaults
    ) -> String? {
        guard !OfflineMapServerIdentity.isManaged(serverURLString) else { return nil }
        let candidates = [
            (
                serverKey: "offlineMap.serverURL",
                tokenKey: "offlineMap.apiToken"
            ),
            (
                serverKey: "offlineMap.activeJobServerURL",
                tokenKey: "offlineMap.activeJobAPIToken"
            ),
        ]
        for candidate in candidates {
            guard let candidateServer = defaults.string(forKey: candidate.serverKey),
                  OfflineMapServerIdentity.normalized(candidateServer) ==
                    OfflineMapServerIdentity.normalized(serverURLString) else {
                continue
            }
            let token = defaults.string(forKey: candidate.tokenKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !token.isEmpty {
                return token
            }
        }
        return nil
    }
}

@MainActor
enum OfflineMapSnapshotPreviewRenderer {
    nonisolated struct Configuration: Equatable, Sendable {
        let size: CGSize
        let scale: CGFloat

        static let thumbnail = Configuration(
            size: CGSize(width: 160, height: 96),
            scale: 1
        )
        static let detail = Configuration(
            size: CGSize(width: 400, height: 240),
            scale: 3
        )
    }

#if canImport(UIKit) && canImport(MapKit)
    struct Request {
        let options: MKMapSnapshotter.Options
        let northWestCoordinate: CLLocationCoordinate2D
        let southEastCoordinate: CLLocationCoordinate2D
        let configuration: Configuration
    }

    struct SnapshotResult {
        let image: UIImage
        let pointForCoordinate: @MainActor (CLLocationCoordinate2D) -> CGPoint
    }

    typealias SnapshotOperation = @MainActor (
        MKMapSnapshotter.Options
    ) async throws -> SnapshotResult
#endif

    static func pngData(
        for bounds: OfflineMapPreviewBounds,
        configuration: Configuration = .thumbnail
    ) async throws -> Data? {
#if canImport(UIKit) && canImport(MapKit)
        try await pngData(for: bounds, configuration: configuration) { options in
            let snapshotter = MKMapSnapshotter(options: options)
            let snapshot = try await withTaskCancellationHandler {
                try await snapshotter.start()
            } onCancel: {
                snapshotter.cancel()
            }
            return SnapshotResult(
                image: snapshot.image,
                pointForCoordinate: { snapshot.point(for: $0) }
            )
        }
#else
        nil
#endif
    }

    static func detailPNGData(for bounds: OfflineMapPreviewBounds) async throws -> Data? {
#if canImport(UIKit) && canImport(MapKit)
        try await pngData(for: bounds, configuration: .detail)
#else
        nil
#endif
    }

#if canImport(UIKit) && canImport(MapKit)
    static func request(
        for bounds: OfflineMapPreviewBounds,
        configuration: Configuration = .thumbnail
    ) -> Request {
        let options = MKMapSnapshotter.Options()
        let northWestCoordinate = CLLocationCoordinate2D(
            latitude: bounds.maxLatitude,
            longitude: bounds.minLongitude
        )
        let southEastCoordinate = CLLocationCoordinate2D(
            latitude: bounds.minLatitude,
            longitude: bounds.maxLongitude
        )
        let northWest = MKMapPoint(northWestCoordinate)
        let southEast = MKMapPoint(southEastCoordinate)
        options.mapRect = MKMapRect(
            x: min(northWest.x, southEast.x),
            y: min(northWest.y, southEast.y),
            width: abs(southEast.x - northWest.x),
            height: abs(southEast.y - northWest.y)
        )
        options.size = configuration.size
        options.scale = configuration.scale
        options.traitCollection = UITraitCollection(userInterfaceStyle: .light)
        if #available(iOS 17.0, macCatalyst 17.0, *) {
            options.preferredConfiguration = MKStandardMapConfiguration(elevationStyle: .flat)
        } else {
            options.mapType = .standard
        }
        return Request(
            options: options,
            northWestCoordinate: northWestCoordinate,
            southEastCoordinate: southEastCoordinate,
            configuration: configuration
        )
    }

    static func pngData(
        for bounds: OfflineMapPreviewBounds,
        configuration: Configuration = .thumbnail,
        snapshot: SnapshotOperation
    ) async throws -> Data? {
        let request = request(for: bounds, configuration: configuration)
        let result = try await snapshot(request.options)
        try Task.checkCancellation()
        guard let croppedImage = croppedImage(
            from: result.image,
            request: request,
            pointForCoordinate: result.pointForCoordinate
        ), hasMeaningfulVisualVariation(croppedImage) else {
            return nil
        }
        return croppedImage.pngData()
    }

    static func croppedImage(
        from image: UIImage,
        request: Request,
        pointForCoordinate: @MainActor (CLLocationCoordinate2D) -> CGPoint
    ) -> UIImage? {
        croppedImage(
            from: image,
            northWestPoint: pointForCoordinate(request.northWestCoordinate),
            southEastPoint: pointForCoordinate(request.southEastCoordinate),
            configuration: request.configuration
        )
    }

    static func hasMeaningfulVisualVariation(_ image: UIImage) -> Bool {
        guard let source = image.cgImage else { return false }
        return hasMeaningfulVisualVariation(source)
    }

    nonisolated static func hasMeaningfulVisualVariation(_ source: CGImage) -> Bool {
        let width = min(source.width, 64)
        let height = min(source.height, 64)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return false }

        var minimum = [UInt8](repeating: .max, count: 3)
        var maximum = [UInt8](repeating: .min, count: 3)
        for offset in stride(from: 0, to: pixels.count, by: 4)
            where pixels[offset + 3] >= 128 {
            for channel in 0..<3 {
                minimum[channel] = min(minimum[channel], pixels[offset + channel])
                maximum[channel] = max(maximum[channel], pixels[offset + channel])
            }
        }
        return zip(minimum, maximum).contains { minimum, maximum in
            Int(maximum) - Int(minimum) >= 8
        }
    }

    private static func croppedImage(
        from image: UIImage,
        northWestPoint: CGPoint,
        southEastPoint: CGPoint,
        configuration: Configuration
    ) -> UIImage? {
        guard let source = image.cgImage else { return nil }
        let scale = image.scale
        let minimumX = max(
            0,
            ceil(min(northWestPoint.x, southEastPoint.x) * scale)
        )
        let minimumY = max(
            0,
            ceil(min(northWestPoint.y, southEastPoint.y) * scale)
        )
        let maximumX = min(
            CGFloat(source.width),
            floor(max(northWestPoint.x, southEastPoint.x) * scale)
        )
        let maximumY = min(
            CGFloat(source.height),
            floor(max(northWestPoint.y, southEastPoint.y) * scale)
        )
        guard maximumX > minimumX, maximumY > minimumY,
              let cropped = source.cropping(to: CGRect(
                  x: minimumX,
                  y: minimumY,
                  width: maximumX - minimumX,
                  height: maximumY - minimumY
              )) else {
            return nil
        }
        let croppedImage = UIImage(
            cgImage: cropped,
            scale: scale,
            orientation: image.imageOrientation
        )
        let normalizedSize = CGSize(
            width: min(
                configuration.size.width,
                max(1, floor(croppedImage.size.width))
            ),
            height: min(
                configuration.size.height,
                max(1, floor(croppedImage.size.height))
            )
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = configuration.scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: normalizedSize, format: format).image { _ in
            croppedImage.draw(in: CGRect(origin: .zero, size: normalizedSize))
        }
    }
#endif
}

typealias OfflineMapSnapshotOperation = @MainActor (
    OfflineMapPreviewBounds
) async throws -> Data?

nonisolated struct OfflineMapPreviewLoadResult: Sendable {
    let snapshotData: Data?
    let packContent: OfflineMapPackPreviewContent?
}

typealias OfflineMapPreviewLoadOperation = @MainActor (
    URL
) async -> OfflineMapPreviewLoadResult

#if canImport(UIKit)
nonisolated private enum SavedMapPreviewPNGValidator {
    private static let pngSignature = Data([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    ])

    static func isValid(
        _ data: Data,
        maximumImageBytes: Int,
        maximumPixelDimension: UInt32,
        minimumLongestEdge: UInt32 = 1
    ) -> Bool {
        guard (33...maximumImageBytes).contains(data.count),
              data.starts(with: pngSignature),
              uint32BE(data, at: 8) == 13,
              data.subdata(in: 12..<16) == Data("IHDR".utf8) else {
            return false
        }
        let width = uint32BE(data, at: 16)
        let height = uint32BE(data, at: 20)
        return (1...maximumPixelDimension).contains(width) &&
            (1...maximumPixelDimension).contains(height) &&
            max(width, height) >= minimumLongestEdge
    }

    private static func uint32BE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset]) << 24 |
            UInt32(data[offset + 1]) << 16 |
            UInt32(data[offset + 2]) << 8 |
            UInt32(data[offset + 3])
    }
}

nonisolated enum SavedMapSnapshotPreviewStore {
    static let maximumImageBytes = 1_048_576

    static func imageURL(for artifactURL: URL) -> URL {
        artifactURL.appendingPathExtension("thumbnail.png")
    }

    static func imageData(for artifactURL: URL) -> Data? {
        let url = imageURL(for: artifactURL)
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true,
              let fileSize = values.fileSize,
              (33...maximumImageBytes).contains(fileSize),
              let data = try? Data(contentsOf: url),
              isValidPNG(data) else {
            return nil
        }
        return data
    }

    static func save(_ data: Data, for artifactURL: URL) throws {
        guard isValidPNG(data) else {
            throw OfflineMapPlatformError.invalidPack("map snapshot preview is not a valid PNG")
        }
        try data.write(to: imageURL(for: artifactURL), options: .atomic)
    }

    static func delete(for artifactURL: URL) throws {
        let url = imageURL(for: artifactURL)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    static func isValidPNG(_ data: Data) -> Bool {
        SavedMapPreviewPNGValidator.isValid(
            data,
            maximumImageBytes: maximumImageBytes,
            maximumPixelDimension: 1_024
        )
    }
}

nonisolated enum SavedMapDetailPreviewStore {
    static let cacheVersion = 1
    static let maximumImageBytes = 4_194_304
    static let maximumPixelDimension: UInt32 = 1_200
    static let minimumLongestEdge: UInt32 = 600

    static func imageURL(for artifactURL: URL) -> URL {
        artifactURL.appendingPathExtension("detail-preview-v\(cacheVersion).png")
    }

    static func imageData(for artifactURL: URL) -> Data? {
        imageData(at: imageURL(for: artifactURL))
    }

    static func save(_ data: Data, for artifactURL: URL) throws {
        guard isValidPNG(data) else {
            throw OfflineMapPlatformError.invalidPack(
                "map detail preview is not a high-resolution PNG"
            )
        }
        try data.write(to: imageURL(for: artifactURL), options: .atomic)
    }

    static func delete(for artifactURL: URL) throws {
        let url = imageURL(for: artifactURL)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    static func isValidPNG(_ data: Data) -> Bool {
        SavedMapPreviewPNGValidator.isValid(
            data,
            maximumImageBytes: maximumImageBytes,
            maximumPixelDimension: maximumPixelDimension,
            minimumLongestEdge: minimumLongestEdge
        )
    }

    static func imageData(at url: URL) -> Data? {
        guard let values = try? url.resourceValues(
            forKeys: [.fileSizeKey, .isRegularFileKey]
        ),
        values.isRegularFile == true,
        let fileSize = values.fileSize,
        (33...maximumImageBytes).contains(fileSize),
        let data = try? Data(contentsOf: url),
        isValidPNG(data) else {
            return nil
        }
        return data
    }
}

nonisolated private enum DeviceMapPreviewCachePolicy {
    private static let maximumEntryCount = 16
    private static let maximumEntryAge: TimeInterval = 30 * 24 * 60 * 60

    static func prune(directory: URL, now: Date = Date()) {
        guard var entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [
                .contentModificationDateKey,
                .isRegularFileKey,
            ],
            options: []
        ) else {
            return
        }
        entries = entries.filter { url in
            let values = try? url.resourceValues(
                forKeys: [.contentModificationDateKey, .isRegularFileKey]
            )
            return values?.isRegularFile == true &&
                url.pathExtension.lowercased() == "png"
        }
        entries.sort { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(
                forKeys: [.contentModificationDateKey]
            ).contentModificationDate) ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(
                forKeys: [.contentModificationDateKey]
            ).contentModificationDate) ?? .distantPast
            return lhsDate > rhsDate
        }
        for (index, url) in entries.enumerated() {
            let date = (try? url.resourceValues(
                forKeys: [.contentModificationDateKey]
            ).contentModificationDate) ?? .distantPast
            if index >= maximumEntryCount || now.timeIntervalSince(date) > maximumEntryAge {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}

nonisolated enum DeviceMapSnapshotPreviewStore {

    static func imageData(
        for descriptor: DeviceActiveMapDescriptor,
        in cacheRoot: URL
    ) -> Data? {
        let url = imageURL(for: descriptor, in: cacheRoot)
        guard let values = try? url.resourceValues(
            forKeys: [.fileSizeKey, .isRegularFileKey]
        ),
        values.isRegularFile == true,
        let fileSize = values.fileSize,
        (33...SavedMapSnapshotPreviewStore.maximumImageBytes).contains(fileSize),
        let data = try? Data(contentsOf: url),
        SavedMapSnapshotPreviewStore.isValidPNG(data) else {
            return nil
        }
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: url.path
        )
        return data
    }

    static func save(
        _ data: Data,
        for descriptor: DeviceActiveMapDescriptor,
        in cacheRoot: URL
    ) throws {
        guard SavedMapSnapshotPreviewStore.isValidPNG(data) else {
            throw OfflineMapPlatformError.invalidPack(
                "device map snapshot preview is not a valid PNG"
            )
        }
        let directory = previewDirectory(in: cacheRoot)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        try data.write(
            to: imageURL(for: descriptor, in: cacheRoot),
            options: .atomic
        )
        DeviceMapPreviewCachePolicy.prune(directory: directory)
    }

    static func imageURL(
        for descriptor: DeviceActiveMapDescriptor,
        in cacheRoot: URL
    ) -> URL {
        previewDirectory(in: cacheRoot)
            .appendingPathComponent(descriptor.previewFilename, isDirectory: false)
    }

    private static func previewDirectory(in cacheRoot: URL) -> URL {
        cacheRoot.appendingPathComponent("DeviceMapPreviews", isDirectory: true)
    }
}

nonisolated enum DeviceMapDetailPreviewStore {
    static func imageData(
        for descriptor: DeviceActiveMapDescriptor,
        in cacheRoot: URL
    ) -> Data? {
        let url = imageURL(for: descriptor, in: cacheRoot)
        guard let data = SavedMapDetailPreviewStore.imageData(at: url) else {
            return nil
        }
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: url.path
        )
        return data
    }

    static func save(
        _ data: Data,
        for descriptor: DeviceActiveMapDescriptor,
        in cacheRoot: URL
    ) throws {
        guard SavedMapDetailPreviewStore.isValidPNG(data) else {
            throw OfflineMapPlatformError.invalidPack(
                "device map detail preview is not a high-resolution PNG"
            )
        }
        let directory = previewDirectory(in: cacheRoot)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        try data.write(
            to: imageURL(for: descriptor, in: cacheRoot),
            options: .atomic
        )
        DeviceMapPreviewCachePolicy.prune(directory: directory)
    }

    static func imageURL(
        for descriptor: DeviceActiveMapDescriptor,
        in cacheRoot: URL
    ) -> URL {
        previewDirectory(in: cacheRoot).appendingPathComponent(
            descriptor.previewFilename + ".detail-v\(SavedMapDetailPreviewStore.cacheVersion).png",
            isDirectory: false
        )
    }

    static func delete(
        for descriptor: DeviceActiveMapDescriptor,
        in cacheRoot: URL
    ) throws {
        let url = imageURL(for: descriptor, in: cacheRoot)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private static func previewDirectory(in cacheRoot: URL) -> URL {
        cacheRoot.appendingPathComponent(
            "DeviceMapDetailPreviews-v\(SavedMapDetailPreviewStore.cacheVersion)",
            isDirectory: true
        )
    }
}

@MainActor
private enum OfflineMapFallbackPreviewRenderer {
    private static let size = CGSize(width: 160, height: 96)
    private static let padding: CGFloat = 8

    static func image(for bounds: OfflineMapPreviewBounds) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let centerLatitude = (bounds.minLatitude + bounds.maxLatitude) / 2
            let longitudeScale = max(0.1, cos(centerLatitude * .pi / 180))
            let projectedWidth = (bounds.maxLongitude - bounds.minLongitude) * longitudeScale
            let projectedHeight = bounds.maxLatitude - bounds.minLatitude
            let scale = min(
                (Double(size.width - padding * 2) / projectedWidth),
                (Double(size.height - padding * 2) / projectedHeight)
            )
            let width = CGFloat(projectedWidth * scale)
            let height = CGFloat(projectedHeight * scale)
            let rect = CGRect(
                x: (size.width - width) / 2,
                y: (size.height - height) / 2,
                width: width,
                height: height
            )
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 3)
            UIColor(
                red: 76 / 255,
                green: 139 / 255,
                blue: 168 / 255,
                alpha: 0.82
            ).setFill()
            path.fill()
            UIColor(
                red: 40 / 255,
                green: 96 / 255,
                blue: 124 / 255,
                alpha: 1
            ).setStroke()
            path.lineWidth = 2
            path.stroke()
        }
    }
}
#endif

nonisolated enum OfflineMapServerIdentity {
    private static var managedIdentity: String {
        "managed:\(normalized(OfflineMapServiceConfig.defaultServerURLString))"
    }

    static func normalized(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed) else {
            return trimmed.lowercased()
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if (components.scheme == "https" && components.port == 443) ||
            (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        while !components.path.isEmpty && components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        components.query = nil
        components.fragment = nil
        switch components.string {
        case OfflineMapServiceConfig.developmentProxyURLString:
            return OfflineMapServiceConfig.developmentServerURLString
        case OfflineMapServiceConfig.productionProxyURLString:
            return OfflineMapServiceConfig.productionServerURLString
        default:
            return components.string ?? trimmed.lowercased()
        }
    }

    static func isManaged(_ value: String?) -> Bool {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return true
        }
        let normalizedValue = normalized(value)
        return ([
            OfflineMapServiceConfig.developmentServerURLString,
            OfflineMapServiceConfig.productionServerURLString,
        ] + OfflineMapDefaults.legacyServerURLs)
            .contains { normalized($0) == normalizedValue }
    }

    static func recoveryKey(_ value: String) -> String {
        isManaged(value) ? managedIdentity : normalized(value)
    }
}

nonisolated enum MapActivationDecision: Equatable {
    case pending(String)
    case installed
    case failed(String)
}

nonisolated struct MapActivationEvaluation: Equatable {
    let decision: MapActivationDecision
    let observedCurrentAttempt: Bool
}

nonisolated enum MapActivationReconciler {
    // Stream reception numbers its own sequence from 1 for each upload, apart
    // from the activation sequence that the device's attempts advance, and
    // shares the idle, prepared and failed words. Only these activation
    // statuses give an upload taken over mid-way a sequence to bind its result to.
    static func attemptSequence(status: String?, sequence: UInt32?) -> UInt32? {
        ["activating", "recovering", "installed"].contains(status ?? "") ? sequence : nil
    }

    // A live attempt that an observed transfer without a baseline can adopt.
    // A terminal status may be a result left from an earlier attempt of the
    // same session, so it is never adopted.
    static func liveAttemptSequence(status: String?, sequence: UInt32?) -> UInt32? {
        ["activating", "recovering"].contains(status ?? "") ? sequence : nil
    }

    static func evaluate(expectedMapId: String,
                         sessionId: String,
                         previousMapId: String?,
                         previousSessionId: String?,
                         previousSequence: UInt32?,
                         acceptedSequence: UInt32?,
                         observedCurrentAttempt: Bool,
                         activeMapId: String?,
                         activeSessionId: String?,
                         activationStatus: String?,
                         activationSequence: UInt32?,
                         activationSessionId: String?,
                         activationMapId: String?,
                         activationError: String?) -> MapActivationEvaluation {
        let activeMapId = activeMapId?.isEmpty == false ? activeMapId : nil
        let sessionMatches = activationSessionId == sessionId
        let sequenceAdvanced: Bool
        if let previousSequence, let activationSequence {
            // Serial-number arithmetic accepts wrap but rejects stale/out-of-order status.
            let distance = activationSequence &- previousSequence
            sequenceAdvanced = distance != 0 && distance < 0x8000_0000
        } else {
            sequenceAdvanced = false
        }

        let acknowledgedSequenceMatches = acceptedSequence != nil &&
            activationSequence == acceptedSequence
        // The device retries failed accepted work itself, and each retry takes
        // the next sequence. A later sequence of this session continues the
        // acknowledged attempt; an earlier one belongs to another attempt.
        let continuesAcknowledgedAttempt: Bool
        if let acceptedSequence, let activationSequence {
            continuesAcknowledgedAttempt = activationSequence &- acceptedSequence < 0x8000_0000
        } else {
            continuesAcknowledgedAttempt = false
        }
        let sequenceMatchesAttempt = acceptedSequence == nil || continuesAcknowledgedAttempt
        let statusIsNotOlder = previousSequence == nil || activationSequence == nil ||
            sequenceAdvanced || acknowledgedSequenceMatches
        var observedCurrentAttempt = observedCurrentAttempt
        if sessionMatches, sequenceMatchesAttempt, statusIsNotOlder {
            observedCurrentAttempt = observedCurrentAttempt || sequenceAdvanced ||
                continuesAcknowledgedAttempt || activationStatus == "activating"
        }

        if sessionMatches, sequenceMatchesAttempt, statusIsNotOlder, observedCurrentAttempt {
            if activationStatus == "failed" {
                return MapActivationEvaluation(
                    decision: .failed(activationError ?? "device reported activation failure"),
                    observedCurrentAttempt: true
                )
            }
            if activationStatus == "installed" {
                if let activationMapId,
                   !activationMapId.isEmpty,
                   activationMapId != expectedMapId {
                    return MapActivationEvaluation(
                        decision: .failed(
                            "device activated \(activationMapId) instead of \(expectedMapId)"
                        ),
                        observedCurrentAttempt: true
                    )
                }
                return MapActivationEvaluation(
                    decision: .installed,
                    observedCurrentAttempt: true
                )
            }
        }

        // Pointer selection precedes renderer acknowledgement. Neither exact session
        // identity nor a changed map ID can complete a live attempt, including after
        // reboot on legacy firmware that has lost its terminal activation status.

        let state: String
        if sessionMatches, let activationStatus, !activationStatus.isEmpty {
            state = activationStatus
        } else if activeMapId == expectedMapId {
            state = "active map is \(expectedMapId); waiting for current activation"
        } else {
            state = "waiting for activation status"
        }
        return MapActivationEvaluation(
            decision: .pending(state),
            observedCurrentAttempt: observedCurrentAttempt
        )
    }
}

nonisolated enum MapActivationTransport {
    static func isConnectionLoss(_ error: Error) -> Bool {
        let nsError = error as NSError
        return isAmbiguousResponseError(error) ||
            (nsError.domain == NSURLErrorDomain &&
                [NSURLErrorCancelled, NSURLErrorSecureConnectionFailed].contains(nsError.code))
    }

    static func isAmbiguousResponseError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        return [
            NSURLErrorTimedOut,
            NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorDNSLookupFailed,
            NSURLErrorNotConnectedToInternet,
            NSURLErrorInternationalRoamingOff,
            NSURLErrorCallIsActive,
            NSURLErrorDataNotAllowed,
        ].contains(nsError.code)
    }
}

nonisolated enum MapArchiveUploadFallback {
    static func shouldUseForeground(
        for error: Error,
        allowLocalStorageFailure: Bool = false
    ) -> Bool {
        if let platformError = error as? OfflineMapPlatformError,
           case .serverStatus(let status, _) = platformError,
           status == 400 || status == 413 {
            // Older firmware rejects pack.zip as an unknown path (400).
            // Current firmware caps a single archive at 512 MiB (413), while
            // its per-file protocol can still accept the same valid map.
            return true
        }
        return allowLocalStorageFailure && isLocalStorageFailure(error)
    }

    private static func isLocalStorageFailure(
        _ error: Error,
        depth: Int = 0
    ) -> Bool {
        guard depth < 4 else { return false }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain &&
            nsError.code == NSFileWriteOutOfSpaceError {
            return true
        }
        if nsError.domain == NSURLErrorDomain && [
            URLError.Code.fileDoesNotExist.rawValue,
            URLError.Code.noPermissionsToReadFile.rawValue,
            URLError.Code.cannotOpenFile.rawValue,
            URLError.Code.cannotCreateFile.rawValue,
            URLError.Code.dataLengthExceedsMaximum.rawValue,
        ].contains(nsError.code) {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == 28 {
            return true
        }
        guard let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error else {
            return false
        }
        return isLocalStorageFailure(underlying, depth: depth + 1)
    }
}

nonisolated enum MapArchiveUploadStrategy {
    static func requiresCompatibilityArchive(for archive: OfflineMapPackArchive) -> Bool {
        archive.entries.contains { $0.path == "preview.png" }
    }
}

@MainActor
final class OfflineMapPreviewLoadRegistry {
    private var tokens: [String: UUID] = [:]

    func begin(for key: String) -> UUID {
        let token = UUID()
        tokens[key] = token
        return token
    }

    func finishIfCurrent(_ token: UUID, for key: String) -> Bool {
        guard tokens[key] == token else { return false }
        tokens.removeValue(forKey: key)
        return true
    }

    func isCurrent(_ token: UUID, for key: String) -> Bool {
        tokens[key] == token
    }

    func invalidate(_ key: String) {
        tokens.removeValue(forKey: key)
    }

    func removeAll() {
        tokens.removeAll()
    }
}

private struct PreparedMapTransfer {
    let artifact: VerifiedBikeMapArtifact

    var mapID: String { artifact.mapID }
    var sessionID: String { artifact.signedManifestReceipt }
}

nonisolated enum MapTransferOutcomePolicy {
    static func outcome(after error: Error, activationMayBeInFlight: Bool) -> String {
        if activationMayBeInFlight,
           let platformError = error as? OfflineMapPlatformError,
           case .serverStatus(let status, _) = platformError,
           status == 408 {
            return "unconfirmed"
        }
        if activationMayBeInFlight,
           error is CancellationError || MapActivationTransport.isAmbiguousResponseError(error) {
            return "unconfirmed"
        }
        return "failed"
    }

    /// The error the rider sees when a transfer failed. A Bicino that lost
    /// power or its link mid-upload ends the phone's upload task with a bare
    /// transport error such as "cancelled", which says nothing about the map.
    static func riderError(
        for error: Error,
        uploadStarted: Bool,
        uploadSucceeded: Bool
    ) -> Error {
        uploadStarted && !uploadSucceeded && MapActivationTransport.isConnectionLoss(error)
            ? OfflineMapPlatformError.mapUploadInterrupted : error
    }
}

nonisolated enum MapActivationConfirmationResult: Equatable {
    case installed
    case cancelled
    case retiredUnknown
    case continuesOnDevice(lastState: String)
}

nonisolated enum CachedPackRecoveryDecision: Equatable {
    case installed
    case pending
    case absent

    static func evaluate(
        expectedSessionId: String,
        activeSessionId: String,
        activationStatus: String,
        activationSessionId: String,
        bindsOriginalObservation: Bool = false
    ) -> CachedPackRecoveryDecision {
        if activationSessionId == expectedSessionId, activationStatus == "installed" {
            return bindsOriginalObservation ? .installed : .absent
        }
        // Only a live activation for this session waits, including one the
        // device is retrying. An exact active pointer alone (for example after
        // a reboot lost the terminal result) is not evidence: re-send the same
        // signed stream for a fresh terminal result.
        if activationSessionId == expectedSessionId,
           ["receiving", "paused", "finalizing", "ready", "activating", "recovering", "installed"]
            .contains(activationStatus) {
            return .pending
        }
        return .absent
    }
}

nonisolated enum ExistingMapStreamAttemptDisposition: Equatable {
    case upload
    case awaitDevice
    case installed

    static func evaluate(
        expectedSessionID: String,
        activeSessionID: String?,
        activationStatus: String?,
        activationSessionID: String?,
        bindsOriginalObservation: Bool = false
    ) -> Self {
        // activeSessionID is deliberately not evidence: the pointer precedes the
        // renderer ACK and survives reboots that lose the terminal result. With
        // no live activation for this session, re-send the identical signed
        // stream; the device verifies its bytes and reports a fresh result.
        guard activationSessionID == expectedSessionID else { return .upload }
        switch activationStatus {
        case "installed":
            return bindsOriginalObservation ? .installed : .upload
        case "receiving", "finalizing", "ready", "activating", "recovering":
            // Between its own retries the device refuses a new upload.
            return .awaitDevice
        default:
            // Paused and failed streams need a matching retry from byte zero.
            return .upload
        }
    }
}

nonisolated enum MapTransferSessionIdentity {
    static func make(mapId: String, manifestData: Data) -> String {
        let allowed = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_."
        )
        let sanitized = mapId.unicodeScalars.map { scalar in
            allowed.contains(scalar) ? Character(scalar) : "-"
        }
        let value = String(sanitized).trimmingCharacters(
            in: CharacterSet(charactersIn: ".-")
        )
        if value.isEmpty {
            return UUID().uuidString.lowercased()
        }
        let manifestDigest = FirmwareUpdateManager.sha256Hex(manifestData)
        let suffix = String(manifestDigest.prefix(16))
        return "\(String(value.prefix(63)))-\(suffix)"
    }
}

nonisolated enum OfflineMapPollingRetryPolicy {
    static func shouldRetry(_ error: Error) -> Bool {
        if error is CancellationError {
            return false
        }
        if let platformError = error as? OfflineMapPlatformError,
           case .serverStatus(let status, _) = platformError {
            return status == 408 || status == 425 || status == 429 || (500...599).contains(status)
        }
        guard let urlError = error as? URLError else { return false }
        return [
            .timedOut,
            .cannotFindHost,
            .cannotConnectToHost,
            .networkConnectionLost,
            .dnsLookupFailed,
            .notConnectedToInternet,
            .resourceUnavailable,
            .dataNotAllowed,
        ].contains(urlError.code)
    }

    static func delayNanoseconds(failureCount: Int) -> UInt64 {
        let exponent = min(max(failureCount - 1, 0), 4)
        let seconds = min(2 * (1 << exponent), 30)
        return UInt64(seconds) * 1_000_000_000
    }

    /// Attempts in a row that have to fail before the map server counts as
    /// out of reach. One failed attempt is retried two seconds later and is
    /// too little to say so.
    static let unreachableFailureStreak = 2

    static func isOutOfReach(failureStreak: Int) -> Bool {
        failureStreak >= unreachableFailureStreak
    }
}

/// Decides when the saved-map inventory sync sends a download receipt, and
/// how the server's answer settles it. A receipt records a transfer that
/// already succeeded: its own failures never mark the download as failed,
/// and a receipt the server cannot accept is not retried.
nonisolated enum OfflineMapDownloadReceiptSyncPolicy {
    enum State: String, Equatable {
        case acknowledged
        case jobEnded
        case rejected
    }

    enum Decision: Equatable {
        case send
        /// The server already settled this receipt.
        case settled
        /// The job ended before the receipt was recorded; settle it locally.
        case settleJobEnded
        /// A transient failure is backing off until the given time.
        case waitForRetry(until: Double)
        /// The job is not ready yet; nothing can be recorded now.
        case jobNotReady
    }

    enum Outcome: Equatable {
        case settled(State)
        case retryLater
        case unchanged
    }

    static let baseRetryDelaySeconds: Double = 300
    static let maximumRetryDelaySeconds: Double = 86_400

    private static let endedJobStatuses: Set<String> = ["expired", "failed", "cancelled"]

    static func jobAcceptsInventoryMutations(status: String) -> Bool {
        status == "ready"
    }

    static func isSettled(_ metadata: SavedMapArtifactMetadata) -> Bool {
        metadata.downloadReceiptState.flatMap(State.init(rawValue:)) != nil
    }

    static func decision(
        for metadata: SavedMapArtifactMetadata,
        jobStatus: String,
        now: Date
    ) -> Decision {
        if isSettled(metadata) {
            return .settled
        }
        if endedJobStatuses.contains(jobStatus) {
            return .settleJobEnded
        }
        guard jobAcceptsInventoryMutations(status: jobStatus) else {
            return .jobNotReady
        }
        if let retryAfter = metadata.downloadReceiptRetryAfter,
           retryAfter > now.timeIntervalSince1970 {
            return .waitForRetry(until: retryAfter)
        }
        return .send
    }

    static func outcome(for error: Error) -> Outcome {
        if error is CancellationError {
            return .unchanged
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return .unchanged
        }
        if let platformError = error as? OfflineMapPlatformError,
           case .serverStatus(let status, let body) = platformError {
            if status == 409, isJobNotReadyConflict(body) {
                return .settled(.jobEnded)
            }
            switch status {
            case 400, 404, 409, 410, 422:
                // The server refused this receipt for good: retrying the same
                // receipt ID cannot succeed.
                return .settled(.rejected)
            default:
                // 401/403 (credential refresh), 408, 425, 429 and 5xx are
                // retried later with a back-off.
                return .retryLater
            }
        }
        return .retryLater
    }

    static func applying(
        _ outcome: Outcome,
        to metadata: SavedMapArtifactMetadata,
        now: Date
    ) -> SavedMapArtifactMetadata {
        var updated = metadata
        switch outcome {
        case .settled(let state):
            updated.downloadReceiptState = state.rawValue
            updated.downloadReceiptFailureCount = nil
            updated.downloadReceiptRetryAfter = nil
        case .retryLater:
            let failures = (metadata.downloadReceiptFailureCount ?? 0) + 1
            updated.downloadReceiptFailureCount = failures
            updated.downloadReceiptRetryAfter = now.timeIntervalSince1970
                + retryDelaySeconds(failureCount: failures)
        case .unchanged:
            break
        }
        return updated
    }

    static func retryDelaySeconds(failureCount: Int) -> Double {
        let exponent = min(max(failureCount - 1, 0), 16)
        return min(
            baseRetryDelaySeconds * Double(1 << exponent),
            maximumRetryDelaySeconds
        )
    }

    private static func isJobNotReadyConflict(_ body: String) -> Bool {
        struct Envelope: Decodable {
            struct Detail: Decodable { let code: String? }
            let detail: Detail?
        }
        guard let data = body.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
            return false
        }
        return envelope.detail?.code == "map_job_not_ready"
    }
}

/// Whether a map file transfer is moving. Such a transfer waits for the
/// connection instead of failing, so nothing else reports that it is stuck.
/// It counts as stalled when a few looks in a row have seen no new byte.
nonisolated struct OfflineMapFileTransferStall: Equatable {
    /// The time between two looks at a transfer.
    static let checkIntervalNanoseconds: UInt64 = 5_000_000_000
    /// Looks in a row without a new byte before the transfer counts as
    /// stalled: fifteen seconds. A slow connection still delivers within that.
    static let stalledChecks = 3

    private var lastFraction: Double?
    private var lastBytes: OfflineMapByteProgress?
    private var movedSinceCheck = false
    private var isComplete = false
    private(set) var checksWithoutProgress = 0

    var isStalled: Bool { checksWithoutProgress >= Self.stalledChecks }

    mutating func note(fraction: Double) {
        if fraction != lastFraction {
            lastFraction = fraction
            movedSinceCheck = true
        }
        if fraction >= 1 { isComplete = true }
    }

    mutating func note(_ bytes: OfflineMapByteProgress) {
        if bytes != lastBytes {
            lastBytes = bytes
            movedSinceCheck = true
        }
        if bytes.totalBytes > 0, bytes.completedBytes >= bytes.totalBytes {
            isComplete = true
        }
    }

    /// One look at the transfer. A file that has arrived in full is being
    /// checked and stored: it no longer waits for anything.
    mutating func check() {
        if movedSinceCheck || isComplete {
            checksWithoutProgress = 0
        } else {
            checksWithoutProgress += 1
        }
        movedSinceCheck = false
    }

    /// Whether work on a download only waits: for a map server out of reach
    /// or for map files that do not move. A file that moves means a map is
    /// coming, whatever else is stuck.
    static func onlyWaiting(
        serverOutOfReach: Bool,
        transfers: [OfflineMapFileTransferStall]
    ) -> Bool {
        if transfers.contains(where: { !$0.isStalled }) { return false }
        return serverOutOfReach || !transfers.isEmpty
    }
}

nonisolated enum OfflineMapOnboardingStep: Equatable {
    case welcome
    case location
    case download
}

nonisolated enum OfflineMapOnboardingPresentation: Equatable {
    case hidden
    case step(OfflineMapOnboardingStep)
}

nonisolated enum DeviceMapAssistance: Equatable {
    case none
    case download
    case switchMap(DeviceInstalledMap)

    static func evaluate(library: DeviceMapLibrary, latitude: Double, longitude: Double) -> Self {
        guard library.isComplete, let coverage = library.coverage, coverage.known,
              coverage.selectedSessionID == library.selectedSessionID,
              coverage.matches(latitude: latitude, longitude: longitude, maps: library.maps),
              !coverage.currentCovered else { return .none }
        if coverage.suggestedSessionID.isEmpty { return .download }
        guard let map = library.maps.first(where: {
            $0.sessionID == coverage.suggestedSessionID && $0.isAvailable &&
                $0.sessionID != library.selectedSessionID
        }) else { return .none }
        return .switchMap(map)
    }
}

/// What "Download a new Map" and "Choose Another Map" do in Saved Maps while
/// another download is still recorded.
nonisolated enum OfflineMapNewSelectionPolicy {
    enum Step: Equatable {
        /// Nothing is recorded: open the area selection.
        case select
        /// Something can still come of the recorded download: ask before a
        /// new area replaces it.
        case askRetryOrDiscard
        /// The recorded download has ended for good (failed, expired or
        /// cancelled) and nothing is left of it. It cannot be retried, so
        /// there is nothing to ask: the new area replaces it.
        case replaceEnded
    }

    /// Draws the same line as `mapWorkHoldsDevicePrompt`: an ended download
    /// is only done with when the app is not working on it and holds no map
    /// of it that is still to be installed.
    static func step(
        hasPendingMapJob: Bool,
        jobEndedForGood: Bool,
        isBusy: Bool,
        hasDownloadedPack: Bool
    ) -> Step {
        guard hasPendingMapJob else { return .select }
        if jobEndedForGood, !isBusy, !hasDownloadedPack { return .replaceEnded }
        return .askRetryOrDiscard
    }
}

nonisolated enum OfflineMapOnboardingPolicy {
    static func presentation(
        hasCompletedFirstRun: Bool,
        hasCompletedLocationStep: Bool,
        needsLocationAuthorization: Bool,
        confirmedDeviceMapMissing: Bool
    ) -> OfflineMapOnboardingPresentation {
        if !hasCompletedFirstRun {
            return .step(.welcome)
        }

        if !hasCompletedLocationStep && needsLocationAuthorization {
            return .step(.location)
        }

        return confirmedDeviceMapMissing ? .step(.download) : .hidden
    }

    /// How old the phone's position may be for a prompt about the map on
    /// the Bicino. Ten minutes covers getting ready for a ride.
    static let devicePromptMaximumLocationAge: TimeInterval = 10 * 60
    /// How coarse that position may be: half the 4 km block it is compared
    /// with. Indoors a phone often knows its place only to 1.4 km.
    static let devicePromptMaximumLocationAccuracy: CLLocationAccuracy = 2_000

    /// Whether the phone's position can back "Switch Bicino map?" or the
    /// download offer. The Bicino judges coverage from its own GPS fix; the
    /// phone's position only confirms that the phone is still in the 4 km
    /// block the Bicino reported (`DeviceMapCoverage.matches`). A phone lying
    /// still indoors gets a position every minute or so, often a coarse
    /// one, so the rule for starting a route (5 s, 100 m) kept both prompts
    /// away until the rider was outside.
    static func locationCanBackDevicePrompt(_ location: CLLocation, now: Date = Date()) -> Bool {
        DeviceDestinationLocationPolicy.isUsable(
            location, now: now,
            maximumAge: devicePromptMaximumLocationAge,
            maximumHorizontalAccuracy: devicePromptMaximumLocationAccuracy)
    }

    /// Whether work on an offline map holds the prompts about the map on
    /// the Bicino. A download that is running, waiting or can be retried
    /// does: the rider is already getting a map. One that has ended for good
    /// (failed, expired or cancelled, with only "Choose Another Map" left)
    /// does not. Nothing is coming from it, and its card in Saved Maps kept
    /// both prompts away until someone found and discarded it.
    static func mapWorkHoldsDevicePrompt(
        isBusy: Bool,
        hasPendingMapJob: Bool,
        hasCurrentJob: Bool,
        hasDownloadedPack: Bool,
        hasError: Bool,
        jobEndedForGood: Bool
    ) -> Bool {
        if isBusy || hasDownloadedPack { return true }
        if jobEndedForGood { return false }
        return hasPendingMapJob || hasCurrentJob || hasError
    }

    /// Whether work on an offline map holds "Switch Bicino map?". The work
    /// that holds the download offer holds it too, with one exception: a
    /// download that only waits, for a map server it cannot reach or for a
    /// map file that does not move. Nothing is coming from that download for
    /// now, and the other map is already on the Bicino's card, so switching
    /// to it needs no connection. A rider without coverage is the one who
    /// needs it. The download offer stays held: it could only start a second
    /// download, which needs the same connection.
    static func mapWorkHoldsMapSwitchPrompt(
        holdsDevicePrompt: Bool,
        isWaitingForMapServer: Bool,
        hasDownloadedPack: Bool
    ) -> Bool {
        guard holdsDevicePrompt else { return false }
        // A map that is already on the iPhone is still to be installed.
        if hasDownloadedPack { return true }
        return !isWaitingForMapServer
    }

    /// The prompts about the map on the Bicino ("Switch Bicino map?" and
    /// the download offer) cover the main map. They wait while the rider is
    /// busy with a route there: creating one, looking at a saved route's
    /// card or typing a destination. A Bicino that connects by itself must
    /// not put a prompt over that. A planned ride to a destination does not
    /// hold them: it starts from here, where the Bicino's map matters.
    static func mapIsFreeForDevicePrompt(
        isCreatingRoute: Bool,
        showsSavedRoute: Bool,
        isSearching: Bool
    ) -> Bool {
        !(isCreatingRoute || showsSavedRoute || isSearching)
    }

    /// A ride can start from a saved route's card. A prompt that waited for
    /// the card then comes first, so the rider hears about the Bicino's map
    /// before riding; the next Start starts the ride.
    static func savedRouteStartShowsHeldDevicePrompt(
        showsPromptNow: Bool,
        wouldShowPromptWithoutSavedRoute: Bool
    ) -> Bool {
        !showsPromptNow && wouldShowPromptWithoutSavedRoute
    }

    static func visibleStep(
        presentation: OfflineMapOnboardingPresentation,
        isStatePrepared: Bool,
        isDismissed: Bool,
        isMapAreaSelectionActive: Bool,
        isOfflineMapOperationBlocking: Bool,
        isMapFreeForDevicePrompt: Bool = true
    ) -> OfflineMapOnboardingStep? {
        guard isStatePrepared,
              !isDismissed,
              !isMapAreaSelectionActive,
              case .step(let step) = presentation else {
            return nil
        }

        switch step {
        case .welcome, .location:
            return step
        case .download:
            return isOfflineMapOperationBlocking || !isMapFreeForDevicePrompt ? nil : step
        }
    }

    static func shouldOfferDownload(
        isLocationAuthorized: Bool,
        isNavigationReady: Bool,
        hasSDCard: Bool?,
        activeMapId: String,
        mapStateKnown: Bool,
        mapFoundForCurrentLocation: Bool?
    ) -> Bool {
        guard isLocationAuthorized,
              isNavigationReady,
              hasSDCard == true else {
            return false
        }
        if activeMapId.isEmpty {
            return true
        }
        return mapStateKnown && mapFoundForCurrentLocation == false
    }
}

@MainActor
enum OfflineMapJobPoller {
    static func waitForReady(
        jobId: String,
        pollIntervalNanoseconds: UInt64,
        fetch: @escaping (String) async throws -> OfflineMapJob,
        sleep: @escaping (UInt64) async throws -> Void,
        onUpdate: @escaping (OfflineMapJob) -> Void,
        onRetry: @escaping () -> Void,
        legacyFailedGraceSeconds: TimeInterval = 30,
        monotonicNow: @escaping () -> TimeInterval = {
            ProcessInfo.processInfo.systemUptime
        }
    ) async throws -> OfflineMapJob {
        var consecutiveFailures = 0
        var legacyFailedAttempt: Int?
        var legacyFailedDeadline: TimeInterval?
        while !Task.isCancelled {
            let job: OfflineMapJob
            do {
                job = try await fetch(jobId)
                consecutiveFailures = 0
            } catch {
                guard OfflineMapPollingRetryPolicy.shouldRetry(error) else { throw error }
                consecutiveFailures += 1
                onRetry()
                try await sleep(
                    OfflineMapPollingRetryPolicy.delayNanoseconds(
                        failureCount: consecutiveFailures
                    )
                )
                continue
            }

            if job.status != "failed" {
                legacyFailedAttempt = nil
                legacyFailedDeadline = nil
            }
            if job.mayBeLegacyRetryTransition,
               let attempt = job.attempts {
                // Older workers briefly persisted FAILED before QUEUED. Confirm
                // this ambiguous state for a bounded grace window so rolling
                // deployments do not discard a job the server is retrying.
                // Inline-worker failures remain terminal when the window ends.
                let observedAt = monotonicNow()
                if legacyFailedAttempt != attempt || legacyFailedDeadline == nil {
                    legacyFailedAttempt = attempt
                    legacyFailedDeadline = observedAt + max(
                        0,
                        legacyFailedGraceSeconds
                    )
                }
                if let deadline = legacyFailedDeadline, observedAt < deadline {
                    try await sleep(pollIntervalNanoseconds)
                    continue
                }
            }

            onUpdate(job)
            if job.status == "ready", job.mapId != nil {
                return job
            }
            if let endedForGood = job.endedForGoodError {
                throw endedForGood
            }
            if job.isTerminal {
                throw OfflineMapPlatformError.mapJobFailed(
                    code: job.errorCode,
                    message: job.error ?? String(localized: "Map job ended with status \(job.status)")
                )
            }
            try await sleep(pollIntervalNanoseconds)
        }
        throw CancellationError()
    }
}

@MainActor
enum OfflineMapJobCreator {
    static func create(
        request: OfflineMapJobRequest,
        client: OfflineMapPlatformClient,
        clientForReconciliation: (OfflineMapPlatformClient) async throws -> OfflineMapPlatformClient,
        refreshUnavailableKey: (OfflineMapPlatformClient) async throws -> OfflineMapPlatformClient,
        sleep: (UInt64) async throws -> Void,
        onRetry: () -> Void
    ) async throws -> OfflineMapJob {
        let submissionOrigin = client.baseURL
        let selector = client.endpointSelector
        let keepsDirectRetries = selector == nil || (
            selector?.channel == .production &&
                submissionOrigin == BicinoEndpointSelector.Service.api.direct(in: .production)
        )
        var submissionClient = client
        var reconciliationOrigin = submissionOrigin
        var recoveredUnavailableKey = false

        return try await create(
            request: request,
            maximumAttempts: keepsDirectRetries ? 3 : 1,
            canResubmit: { reconciliationOrigin == submissionOrigin },
            create: { identifiedRequest in
                do {
                    return try await submissionClient.createJob(identifiedRequest)
                } catch ManagedAppAttestError.keyUnavailable where !recoveredUnavailableKey {
                    recoveredUnavailableKey = true
                    submissionClient = try await refreshUnavailableKey(submissionClient)
                        .atOrigin(submissionOrigin)
                    return try await submissionClient.createJob(identifiedRequest)
                }
            },
            list: {
                // A read can follow failover. An ambiguous submission stays on
                // its original origin and stops if reconciliation switches.
                let client = try await clientForReconciliation(submissionClient)
                reconciliationOrigin = client.baseURL
                return try await client.jobs()
            },
            sleep: sleep,
            onRetry: onRetry
        )
    }

    static func create(
        request: OfflineMapJobRequest,
        maximumAttempts: Int = 3,
        canResubmit: () -> Bool = { true },
        create: (OfflineMapJobRequest) async throws -> OfflineMapJob,
        list: () async throws -> [OfflineMapJob],
        sleep: (UInt64) async throws -> Void,
        onRetry: () -> Void
    ) async throws -> OfflineMapJob {
        precondition(maximumAttempts > 0)
        var lastError: Error?
        for attempt in 1...maximumAttempts {
            do {
                return try await create(request)
            } catch {
                guard OfflineMapPollingRetryPolicy.shouldRetry(error) else { throw error }
                lastError = error
            }

            do {
                if let recovered = try await list().first(where: { job in
                    job.clientInstallationId == request.clientInstallationId &&
                        job.clientRequestId == request.clientRequestId
                }) {
                    return recovered
                }
            } catch {
                guard OfflineMapPollingRetryPolicy.shouldRetry(error) else { throw error }
                lastError = error
            }

            guard attempt < maximumAttempts, canResubmit() else { break }
            onRetry()
            try await sleep(
                OfflineMapPollingRetryPolicy.delayNanoseconds(failureCount: attempt)
            )
        }
        throw lastError ?? OfflineMapPlatformError.invalidResponse
    }
}

nonisolated enum OfflineMapJobPersistence {
    private static let activeJobIdKey = "offlineMap.activeJobId"
    private static let targetKey = "offlineMap.activeJobTarget"
    private static let downloadGenerationKey = "offlineMap.activeJobDownloadGeneration"
    private static let installOnDeviceKey = "offlineMap.activeJobInstallOnDevice"
    private static let serverURLKey = "offlineMap.activeJobServerURL"
    private static let downloadedJobIdKey = "offlineMap.activeJobDownloadedJobId"
    private static let downloadedMapIdKey = "offlineMap.activeJobDownloadedMapId"
    private static let endedJobKey = "offlineMap.activeJobEnded"

    /// The active job's last state once the server reported it as ended for
    /// good, as JSON that `OfflineMapJob` decodes. The next launch shows it
    /// from here at once instead of waiting for the server.
    static func endedJobData(defaults: UserDefaults) -> Data? {
        defaults.data(forKey: endedJobKey)
    }

    static func saveEndedJobData(_ data: Data, defaults: UserDefaults) {
        defaults.set(data, forKey: endedJobKey)
    }

    static func clearEndedJobData(defaults: UserDefaults) {
        defaults.removeObject(forKey: endedJobKey)
    }

    static func activeJobId(defaults: UserDefaults) -> String? {
        guard let value = defaults.string(forKey: activeJobIdKey), !value.isEmpty else {
            return nil
        }
        return value
    }

    static func targetDeviceID(jobId: String, defaults: UserDefaults) -> String? {
        guard activeJobId(defaults: defaults) == jobId,
              shouldInstallOnDevice(defaults: defaults),
              let target = defaults.dictionary(forKey: targetKey),
              target["job"] as? String == jobId,
              let device = target["device"] as? String, !device.isEmpty else { return nil }
        return device
    }

    static func shouldInstallOnDevice(defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: installOnDeviceKey)
    }

    static func serverURLString(defaults: UserDefaults) -> String? {
        guard let value = defaults.string(forKey: serverURLKey), !value.isEmpty else {
            return nil
        }
        return value
    }

    static func downloadedJobId(defaults: UserDefaults) -> String? {
        guard let value = defaults.string(forKey: downloadedJobIdKey), !value.isEmpty else {
            return nil
        }
        return value
    }

    static func downloadedMapId(defaults: UserDefaults) -> String? {
        guard let value = defaults.string(forKey: downloadedMapIdKey), !value.isEmpty else {
            return nil
        }
        return value
    }

    static func save(
        jobId: String,
        installOnDevice: Bool = false,
        targetDeviceID: String? = nil,
        serverURLString: String? = nil,
        defaults: UserDefaults
    ) {
        if activeJobId(defaults: defaults) != jobId {
            defaults.removeObject(forKey: endedJobKey)
        }
        if installOnDevice, let targetDeviceID, !targetDeviceID.isEmpty {
            defaults.set(["job": jobId, "device": targetDeviceID], forKey: targetKey)
        } else {
            defaults.removeObject(forKey: targetKey)
        }
        defaults.set(jobId, forKey: activeJobIdKey)
        defaults.set(installOnDevice, forKey: installOnDeviceKey)
        if downloadedJobId(defaults: defaults) != jobId {
            invalidateDownload(defaults: defaults)
        }
        if let serverURLString, !serverURLString.isEmpty {
            defaults.set(serverURLString, forKey: serverURLKey)
        }
    }

    static func markPackDownloaded(
        jobId: String,
        mapId: String,
        defaults: UserDefaults
    ) {
        guard activeJobId(defaults: defaults) == jobId else { return }
        defaults.set(UUID().uuidString, forKey: downloadGenerationKey)
        defaults.set(mapId, forKey: downloadedMapIdKey)
        defaults.set(jobId, forKey: downloadedJobIdKey)
    }

    static func downloadGeneration(defaults: UserDefaults) -> String? {
        defaults.string(forKey: downloadGenerationKey)
    }

    static func invalidateDownload(defaults: UserDefaults) {
        defaults.removeObject(forKey: downloadedJobIdKey)
        defaults.removeObject(forKey: downloadedMapIdKey)
        defaults.removeObject(forKey: downloadGenerationKey)
    }

    static func clear(defaults: UserDefaults) {
        defaults.removeObject(forKey: activeJobIdKey)
        defaults.removeObject(forKey: targetKey)
        defaults.removeObject(forKey: installOnDeviceKey)
        defaults.removeObject(forKey: serverURLKey)
        invalidateDownload(defaults: defaults)
        defaults.removeObject(forKey: endedJobKey)
    }
}

nonisolated enum OfflineMapInstallationIdentity {
    private static let key = "offlineMap.clientInstallationId"

    static func resolve(defaults: UserDefaults) -> String {
        if let existing = defaults.string(forKey: key),
           existing.range(of: "^[A-Za-z0-9_-]{8,128}$", options: .regularExpression) != nil {
            return existing
        }
        let created = UUID().uuidString.lowercased()
        defaults.set(created, forKey: key)
        return created
    }
}

nonisolated enum OfflineMapInstallationRefreshBackoff {
    private static let keyPrefix = "offlineMap.installationRefreshDeferredUntil."
    static let retryInterval: TimeInterval = 25 * 60 * 60

    private static func key(serverURLString: String) -> String {
        keyPrefix + OfflineMapServerIdentity.normalized(serverURLString)
    }

    static func shouldDefer(
        serverURLString: String,
        defaults: UserDefaults,
        now: Date = Date()
    ) -> Bool {
        defaults.double(forKey: key(serverURLString: serverURLString)) >
            now.timeIntervalSince1970
    }

    static func deferRefresh(
        serverURLString: String,
        defaults: UserDefaults,
        now: Date = Date()
    ) {
        defaults.set(
            now.addingTimeInterval(retryInterval).timeIntervalSince1970,
            forKey: key(serverURLString: serverURLString)
        )
    }

    static func clear(serverURLString: String, defaults: UserDefaults) {
        defaults.removeObject(forKey: key(serverURLString: serverURLString))
    }
}

nonisolated enum OfflineMapInstallationCredentialStoreError: LocalizedError {
    case persistenceFailure(Int32)

    var errorDescription: String? {
        switch self {
        case .persistenceFailure(let status):
            String(localized: "Could not securely save the map service installation credential (\(status)).")
        }
    }
}

nonisolated struct OfflineMapInstallationCredentialStore {
    private static let service = "org.openbikecomputer.map-platform-installation-v1"
    private static let fallbackKeyPrefix = "offlineMap.installationCredential."
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func load(serverURLString: String) -> OfflineMapInstallationCredential? {
        let account = OfflineMapServerIdentity.normalized(serverURLString)
#if os(iOS)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else {
            return nil
        }
#else
        guard let data = defaults.data(forKey: Self.fallbackKeyPrefix + account) else {
            return nil
        }
#endif
        return try? JSONDecoder().decode(OfflineMapInstallationCredential.self, from: data)
    }

    func save(
        _ credential: OfflineMapInstallationCredential,
        serverURLString: String
    ) throws {
        let account = OfflineMapServerIdentity.normalized(serverURLString)
        let data = try JSONEncoder().encode(credential)
#if os(iOS)
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(identity as CFDictionary, update as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var item = identity
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw OfflineMapInstallationCredentialStoreError.persistenceFailure(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw OfflineMapInstallationCredentialStoreError.persistenceFailure(updateStatus)
        }
#else
        defaults.set(data, forKey: Self.fallbackKeyPrefix + account)
#endif
    }

    func delete(serverURLString: String) {
        let account = OfflineMapServerIdentity.normalized(serverURLString)
#if os(iOS)
        _ = SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ] as CFDictionary)
#else
        defaults.removeObject(forKey: Self.fallbackKeyPrefix + account)
#endif
    }
}

nonisolated struct OfflineMapLegacyBearerTokenStore {
    private static let service = "org.openbikecomputer.map-platform-legacy-bearer-v1"
    private static let fallbackKeyPrefix = "offlineMap.legacyBearerCredential."
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func load(serverURLString: String) -> String? {
        let account = OfflineMapServerIdentity.normalized(serverURLString)
#if os(iOS)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else {
            return nil
        }
#else
        guard let data = defaults.data(forKey: Self.fallbackKeyPrefix + account) else {
            return nil
        }
#endif
        guard let token = String(data: data, encoding: .utf8), !token.isEmpty else {
            return nil
        }
        return token
    }

    func save(_ token: String, serverURLString: String) throws {
        let account = OfflineMapServerIdentity.normalized(serverURLString)
        let data = Data(token.utf8)
#if os(iOS)
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(identity as CFDictionary, update as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var item = identity
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw OfflineMapInstallationCredentialStoreError.persistenceFailure(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw OfflineMapInstallationCredentialStoreError.persistenceFailure(updateStatus)
        }
#else
        defaults.set(data, forKey: Self.fallbackKeyPrefix + account)
#endif
    }
}

nonisolated struct SavedMapArtifactMetadata: Codable, Equatable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let mapID: String
    var displayName: String?
    let localArtifactFilename: String
    let streamFormatVersion: Int?
    let rendererFormatVersion: Int?
    let jobID: String?
    let serverURLString: String?
    let clientInstallationID: String?
    let primaryArtifact: OfflineMapArtifact?
    let legacyArtifact: OfflineMapArtifact?
    var lastTransferProtocol: Int?
    var lastTransferStreamFormat: Int?
    var lastTransferSessionID: String?
    var lastBackgroundTaskID: Int?
    var lastDeviceSequence: UInt32?
    var lastDeviceState: String?
    var lastDeviceStep: Int?
    var lastDeviceStepCount: Int?
    var lastDeviceProgress: Int?
    var expectedActiveMapID: String?
    var expectedActiveSessionID: String?
    var lastTransferOutcome: String?
    var userDefinedDisplayName: Bool? = nil
    var downloadReceiptID: String? = nil
    /// How the map server settled `downloadReceiptID`, kept across launches so
    /// a settled receipt is never sent again: `acknowledged` (2xx), `jobEnded`
    /// (the job expired, failed or was cancelled before it was recorded) or
    /// `rejected` (the server refused it for good). Nil while unsettled.
    var downloadReceiptState: String? = nil
    /// Transient receipt failures in a row, and the time (seconds since 1970)
    /// before which the receipt is not sent again. Both nil once settled.
    var downloadReceiptFailureCount: Int? = nil
    var downloadReceiptRetryAfter: Double? = nil
    /// The user label the map server last accepted for this job, so label
    /// sync sends a name once per change instead of on every inventory sync.
    var serverSyncedDisplayName: String? = nil
    var catalogMapEntryID: String? = nil
    var catalogLibraryID: String? = nil
    var originChannel: String? = nil
    var catalogAliasRevision: Int? = nil
    var sourceShareID: String? = nil
    var catalogSyncState: String? = nil
    var readerRequirements: OfflineMapReaderRequirements? = nil
    var catalogContentReceipt: String? = nil
    /// The signed manifest's contours layer. Present exactly when the saved
    /// map requires `topographyCompanion`.
    var topography: VerifiedBikeMapTopography? = nil
    /// The companion this map was saved with, fixed at download time. Later
    /// catalog attachment never changes which companion belongs to the map.
    var topographyCompanion: TopographyCompanionReceipt? = nil
    /// The bike `streamTrust` this catalog copy was chosen for; nil when no
    /// bike had reported one. While no bike reports, the copy is judged and
    /// re-downloaded for that bike, so a production copy chosen for stock
    /// firmware is not traded back for a development copy.
    var catalogDeviceStreamTrust: [String]? = nil
}

/// Resolves the iPhone contour companion of each saved map from the map's own
/// signed contours layer and saved companion receipt.
nonisolated enum SavedTopographyCompanionSelection: Equatable {
    /// No saved map declares contours.
    case none
    /// A saved map declares contours but its companion is missing, stale or
    /// saved under an unsupported contract; the map must be downloaded again.
    case unavailable(mapID: String)
    case ready(
        associationID: String,
        companionURL: URL,
        association: SavedTopographyCompanionAssociation
    )

    static func companion(
        for metadata: SavedMapArtifactMetadata,
        in directory: URL
    ) -> (URL, SavedTopographyCompanionAssociation)? {
        guard let topography = metadata.topography,
              let receipt = metadata.topographyCompanion,
              (try? receipt.validate()) != nil,
              receipt.mapID == metadata.mapID,
              receipt.intermediateSha256 == topography.intermediateSHA256,
              receipt.sourcePolicySha256 == topography.sourcePolicySHA256,
              receipt.attributionSha256 == topography.attributionSHA256,
              let streamSHA256 = metadata.primaryArtifact?.sha256,
              let filename = SavedTopographyCompanionStorage.filename(
                mapEntryID: receipt.mapEntryID
              ) else {
            return nil
        }
        let companionURL = directory.appendingPathComponent(filename)
        guard let association = SavedTopographyCompanionStorage.load(
            for: companionURL,
            expectedMapEntryID: receipt.mapEntryID,
            expectedMapContentReceipt: receipt.mapContentReceipt,
            expectedStreamArtifactSHA256: streamSHA256
        ), association.receipt == receipt else {
            return nil
        }
        return (companionURL, association)
    }

    /// The preferred map is the most recently saved contour map; if its
    /// companion is unusable the state is explicit rather than silently
    /// showing another map's contours.
    static func select(
        _ maps: [SavedMapArtifactMetadata],
        in directory: URL,
        preferredAssociationID: String?
    ) -> Self {
        let contourMaps = maps.filter { $0.topography != nil }.sorted {
            let lhs = $0.topographyCompanion?.mapEntryID
            let rhs = $1.topographyCompanion?.mapEntryID
            if lhs == preferredAssociationID, rhs != preferredAssociationID { return true }
            if rhs == preferredAssociationID, lhs != preferredAssociationID { return false }
            return (lhs ?? $0.mapID) < (rhs ?? $1.mapID)
        }
        guard let first = contourMaps.first else { return .none }
        if let preferredAssociationID,
           first.topographyCompanion?.mapEntryID == preferredAssociationID,
           companion(for: first, in: directory) == nil {
            return .unavailable(mapID: first.mapID)
        }
        for metadata in contourMaps {
            if let found = companion(for: metadata, in: directory) {
                return .ready(
                    associationID: found.1.receipt.mapEntryID,
                    companionURL: found.0,
                    association: found.1
                )
            }
        }
        return .unavailable(mapID: first.mapID)
    }
}

extension SavedTopographyCompanionReplacementJournal {
    /// Recovers companion replacements after saved-map recovery, keeping a new
    /// companion only when its saved map committed the exact bound stream.
    /// Saved-map journals are settled first; if that fails, companion journals
    /// stay untouched so uncommitted map metadata never decides them.
    static func recoverBoundToSavedMaps(in directory: URL) throws {
        try SavedMapReplacementJournal.recover(in: directory)
        try recover(in: directory) { filename in
            guard !filename.isEmpty, !filename.hasPrefix("."),
                  !filename.contains("/"), !filename.contains("\\") else {
                return nil
            }
            return SavedMapArtifactMetadataStore.load(
                for: directory.appendingPathComponent(filename)
            )?.primaryArtifact?.sha256
        }
    }
}

nonisolated enum SavedMapRendererCompatibilityPolicy {
    static func isCompatible(
        rendererFormatVersion: Int?,
        supportsStreetLabels: Bool,
        supports3DBuildings: Bool,
        supportsTopographicContours: Bool,
        containsTerrain: Bool = false,
        supportsTerrainExperiments: Bool = false,
        supportsMapPois: Bool = false,
        includesContours: Bool = false,
        compatibilityContract: Int? = nil
    ) -> Bool {
        // A durable map's optional terrain layer is checked against the bike's
        // mapReader report at install time (MapInstallProtocolSelector).
        guard !containsTerrain || supportsTerrainExperiments || compatibilityContract != nil else {
            return false
        }
        switch rendererFormatVersion {
        case nil, 1:
            return true
        case 2:
            return supportsStreetLabels
        case 3:
            return supports3DBuildings
        case 4:
            return supportsStreetLabels && supports3DBuildings &&
                supportsTopographicContours
        case 5:
            return supportsStreetLabels && supports3DBuildings && supportsMapPois &&
                (!includesContours || supportsTopographicContours)
        default:
            return false
        }
    }
}

nonisolated enum SavedMapArtifactMetadataStore {
    static func metadataURL(for artifactURL: URL) -> URL {
        artifactURL.appendingPathExtension("map.json")
    }

    static func load(for artifactURL: URL) -> SavedMapArtifactMetadata? {
        guard let data = try? Data(contentsOf: metadataURL(for: artifactURL)),
              let metadata = try? JSONDecoder().decode(SavedMapArtifactMetadata.self, from: data),
              metadata.schemaVersion == SavedMapArtifactMetadata.currentSchemaVersion,
              metadata.localArtifactFilename == artifactURL.lastPathComponent else {
            return nil
        }
        return metadata
    }

    static func save(_ metadata: SavedMapArtifactMetadata, for artifactURL: URL) throws {
        guard metadata.schemaVersion == SavedMapArtifactMetadata.currentSchemaVersion,
              metadata.localArtifactFilename == artifactURL.lastPathComponent else {
            throw OfflineMapPlatformError.invalidPack("saved map metadata does not match its artifact")
        }
        let data = try JSONEncoder.offlineMap.encode(metadata)
        try data.write(to: metadataURL(for: artifactURL), options: .atomic)
    }

    static func delete(for artifactURL: URL) throws {
        let url = metadataURL(for: artifactURL)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
#if canImport(UIKit)
        try SavedMapSnapshotPreviewStore.delete(for: artifactURL)
#endif
    }
}

typealias SavedMapArtifactMetadataSaveOperation = @MainActor (
    SavedMapArtifactMetadata,
    URL
) throws -> Void

// A replacement is a two-file transaction. Catch-based rollback alone cannot
// survive process termination between the artifact and metadata renames.
nonisolated enum SavedMapStorageDirectory {
    static func prepare(directory: URL, legacy: URL) throws -> URL {
        let manager = FileManager.default
        if manager.fileExists(atPath: legacy.path) {
            try SavedMapReplacementJournal.recover(in: legacy)
            if !manager.fileExists(atPath: directory.path) {
                try manager.moveItem(at: legacy, to: directory)
            } else {
                // An older app may have populated Caches after a downgrade.
                // Merge missing pairs; never overwrite a current saved artifact.
                try mergeMissingPairs(from: legacy, to: directory)
                let recovery = directory.deletingLastPathComponent()
                    .appendingPathComponent("OfflineMapLegacyRecovery", isDirectory: true)
                try manager.createDirectory(at: recovery, withIntermediateDirectories: true)
                try manager.moveItem(at: legacy, to: recovery.appendingPathComponent(UUID().uuidString))
                var recoveryURL = recovery
                var excluded = URLResourceValues()
                excluded.isExcludedFromBackup = true
                try recoveryURL.setResourceValues(excluded)
            }
        }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var directory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try SavedMapReplacementJournal.recover(in: directory)
        return directory
    }

    private static func mergeMissingPairs(from legacy: URL, to directory: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        for artifact in try manager.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil) {
            let destination = directory.appendingPathComponent(artifact.lastPathComponent)
            if artifact.lastPathComponent == "Compatibility" {
                try mergeMissingPairs(from: artifact, to: destination)
            } else if ["zip", "bmap"].contains(artifact.pathExtension),
                      !manager.fileExists(atPath: destination.path) {
                let metadata = SavedMapArtifactMetadataStore.metadataURL(for: artifact)
                let newMetadata = SavedMapArtifactMetadataStore.metadataURL(for: destination)
                if manager.fileExists(atPath: metadata.path) {
                    if manager.fileExists(atPath: newMetadata.path) { try manager.removeItem(at: newMetadata) }
                    try manager.moveItem(at: metadata, to: newMetadata)
                    try SavedMapReplacementJournal.sync(directory)
                }
                try manager.moveItem(at: artifact, to: destination)
                try SavedMapReplacementJournal.sync(directory)
                try SavedMapReplacementJournal.sync(legacy)
            }
        }
    }
}

nonisolated struct SavedMapReplacementJournal: Codable {
    let filename: String
    let id: UUID
    let hadArtifact: Bool
    let hadMetadata: Bool
    var committed: Bool

    func artifact(in directory: URL) -> URL { directory.appendingPathComponent(filename) }
    func backup(in directory: URL) -> URL {
        directory.appendingPathComponent(".\(filename).\(id.uuidString).backup")
    }
    func url(in directory: URL) -> URL {
        directory.appendingPathComponent(".\(filename).replacement.json")
    }

    static func sync(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(descriptor) }
        guard Darwin.fsync(descriptor) == 0 else { throw POSIXError(.EIO) }
    }

    func save(in directory: URL) throws {
        try JSONEncoder().encode(self).write(to: url(in: directory), options: .atomic)
        try Self.sync(url(in: directory))
        try Self.sync(directory)
    }

    static func begin(at destination: URL) throws -> Self {
        let manager = FileManager.default
        let value = Self(
            filename: destination.lastPathComponent, id: UUID(),
            hadArtifact: manager.fileExists(atPath: destination.path),
            hadMetadata: manager.fileExists(atPath: SavedMapArtifactMetadataStore.metadataURL(for: destination).path),
            committed: false
        )
        try value.save(in: destination.deletingLastPathComponent())
        return value
    }

    func finish(in directory: URL) throws {
        let manager = FileManager.default
        let destination = artifact(in: directory)
        let old = backup(in: directory)
        let pairs = [
            (destination, old, hadArtifact),
            (SavedMapArtifactMetadataStore.metadataURL(for: destination),
             SavedMapArtifactMetadataStore.metadataURL(for: old), hadMetadata)
        ]
        for (current, previous, existed) in pairs {
            if manager.fileExists(atPath: previous.path) {
                if committed {
                    try manager.removeItem(at: previous)
                } else {
                    if manager.fileExists(atPath: current.path) { try manager.removeItem(at: current) }
                    try manager.moveItem(at: previous, to: current)
                }
            } else if !committed && !existed && manager.fileExists(atPath: current.path) {
                try manager.removeItem(at: current)
            }
        }
        try Self.sync(directory)
        try manager.removeItem(at: url(in: directory))
        try Self.sync(directory)
    }

    static func recover(in directory: URL) throws {
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
        )
        for file in files where file.lastPathComponent.hasSuffix(".replacement.json") {
            let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                  (attributes.fileSize ?? Int.max) <= 4096 else { throw POSIXError(.EINVAL) }
            let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
            guard !value.filename.isEmpty, !value.filename.hasPrefix("."),
                  !value.filename.contains("/"), !value.filename.contains("\\"),
                  ["zip", "bmap"].contains(URL(fileURLWithPath: value.filename).pathExtension),
                  value.url(in: directory).standardizedFileURL == file.standardizedFileURL else {
                throw POSIXError(.EINVAL)
            }
            try value.finish(in: directory)
        }
        // Older releases left UUID backups without a journal. Recover only an
        // unambiguous missing artifact; preserve conflicting copies for repair.
        let backups = files.filter { $0.lastPathComponent.hasSuffix(".backup") }
        for old in backups {
            let name = old.lastPathComponent
            guard name.hasPrefix("."), name.count > 45 else { continue }
            let suffix = String(name.dropLast(7).suffix(36))
            guard UUID(uuidString: suffix) != nil else { continue }
            let filename = String(name.dropFirst().dropLast(44))
            let destination = directory.appendingPathComponent(filename)
            guard ["zip", "bmap"].contains(destination.pathExtension),
                  !FileManager.default.fileExists(atPath: destination.path),
                  backups.filter({ $0.lastPathComponent.hasPrefix(".\(filename).") }).count == 1 else { continue }
            // Publish metadata first so a restart can safely repeat artifact recovery.
            let oldMetadata = SavedMapArtifactMetadataStore.metadataURL(for: old)
            let metadata = SavedMapArtifactMetadataStore.metadataURL(for: destination)
            if FileManager.default.fileExists(atPath: oldMetadata.path) {
                if FileManager.default.fileExists(atPath: metadata.path) { try FileManager.default.removeItem(at: metadata) }
                try FileManager.default.moveItem(at: oldMetadata, to: metadata)
            }
            try FileManager.default.moveItem(at: old, to: destination)
            try Self.sync(directory)
        }
    }
}

nonisolated enum SavedMapStreamMigrationFallback {
    static func shouldUseLegacyArtifact(
        for metadata: SavedMapArtifactMetadata
    ) -> Bool {
        guard let primary = metadata.primaryArtifact,
              primary.isBikeMapStream,
              primary.signatureKeySha256 == nil,
              primary.producerBuildSha256 == nil,
              metadata.legacyArtifact?.isStoredZip == true else {
            return false
        }
        return true
    }
}

nonisolated enum OfflineMapArtifactDownloadChoice: Equatable {
    case bikeMapStream(OfflineMapArtifact, legacy: OfflineMapArtifact?)
    case legacyZip(OfflineMapArtifact?)
}

nonisolated enum OfflineMapArtifactSelector {
    static func select(
        artifacts: [OfflineMapArtifact],
        trustStore: BikeMapStreamTrustStore,
        canDownloadStreamArtifact: Bool = true
    ) throws -> OfflineMapArtifactDownloadChoice {
        let streams = artifacts.filter(\.isBikeMapStream)
        let legacyArtifacts = artifacts.filter(\.isStoredZip)
        guard streams.count <= 1, legacyArtifacts.count <= 1 else {
            throw OfflineMapPlatformError.invalidResponse
        }
        let legacy = legacyArtifacts.first
        // Jobs owned by the pre-registration installation UUID cannot use the
        // new installation-token-protected immutable artifact endpoint. Keep
        // their durable ZIP path recoverable throughout the migration window.
        guard canDownloadStreamArtifact else { return .legacyZip(legacy) }
        let trustedStreams = streams.filter { artifact in
            artifact.signatureKeyId.map(trustStore.contains(keyID:)) == true
        }
        if let stream = trustedStreams.first {
            return .bikeMapStream(stream, legacy: legacy)
        }
        if !streams.isEmpty, !trustStore.isEmpty {
            throw BikeMapStreamFormatError.unknownKeyID(
                streams.compactMap(\.signatureKeyId).first ?? "missing"
            )
        }
        return .legacyZip(legacy)
    }
}

nonisolated enum OfflineMapRecoveryHistory {
    private static let key = "offlineMap.handledServerJobIds"
    private static let forgottenDiscoveryServersKey = "offlineMap.forgottenDiscoveryServers"
    private static let maximumCount = 1_000

    static func handledJobIds(defaults: UserDefaults) -> Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }

    static func markHandled(jobId: String, defaults: UserDefaults) {
        markHandled(jobIds: [jobId], defaults: defaults)
    }

    static func markHandled(jobIds: [String], defaults: UserDefaults) {
        var values = defaults.stringArray(forKey: key) ?? []
        let additions = Set(jobIds)
        values.removeAll { additions.contains($0) }
        values.append(contentsOf: jobIds)
        defaults.set(Array(values.suffix(maximumCount)), forKey: key)
    }

    static func forgetNextDiscovery(serverURLString: String, defaults: UserDefaults) {
        var servers = Set(defaults.stringArray(forKey: forgottenDiscoveryServersKey) ?? [])
        servers.insert(serverIdentity(serverURLString))
        defaults.set(Array(servers).sorted(), forKey: forgottenDiscoveryServersKey)
    }

    static func shouldForgetNextDiscovery(
        serverURLString: String,
        defaults: UserDefaults
    ) -> Bool {
        let servers = Set(defaults.stringArray(forKey: forgottenDiscoveryServersKey) ?? [])
        return servers.contains(serverIdentity(serverURLString))
    }

    static func consumeForgottenDiscovery(
        serverURLString: String,
        jobIds: [String],
        defaults: UserDefaults
    ) -> Bool {
        let identity = serverIdentity(serverURLString)
        var servers = Set(defaults.stringArray(forKey: forgottenDiscoveryServersKey) ?? [])
        guard servers.remove(identity) != nil else { return false }
        markHandled(jobIds: jobIds, defaults: defaults)
        defaults.set(Array(servers).sorted(), forKey: forgottenDiscoveryServersKey)
        return true
    }

    private static func serverIdentity(_ value: String) -> String {
        OfflineMapServerIdentity.recoveryKey(value)
    }
}

nonisolated enum OfflineMapDownloadResponseValidator {
    static func validate(response: URLResponse?, errorBody: @autoclosure () -> String) throws {
        guard let http = response as? HTTPURLResponse else {
            throw OfflineMapPlatformError.invalidResponse
        }
        guard 200..<300 ~= http.statusCode else {
            throw OfflineMapPlatformError.serverStatus(http.statusCode, errorBody())
        }
    }
}

nonisolated struct OfflineMapActivityCounter {
    private(set) var count = 0

    var isBusy: Bool { count > 0 }

    mutating func begin() {
        count += 1
    }

    mutating func end() {
        precondition(count > 0, "offline map activity counter is unbalanced")
        count -= 1
    }
}

nonisolated struct SavedMapLocalRecord: Equatable, Sendable {
    let packURL: URL
    let mapID: String
    let acceptedSessionIDs: Set<String>
    let displayName: String
    let catalogMapEntryID: String?
    // Saved Maps uses this snapshot when SwiftUI reevaluates the list.
    var primaryArtifact: OfflineMapArtifact? = nil
    var artifactSHA256s: Set<String> = []
    var hasPendingCatalogSync = false
    var catalogDeviceStreamTrust: [String]? = nil
    var hasContours = false
}

nonisolated struct SavedMapRowSnapshot: Identifiable, Equatable, Sendable {
    let item: SavedMapListItem
    let installedDeviceMap: DeviceInstalledMap?
    let hasContours: Bool
    let catalogCanDownload: Bool
    let catalogStatusText: String?
    let catalogArtifactNeedsRefresh: Bool
    let previewCacheKey: String?

    var id: String { item.id }
}

nonisolated struct SavedMapSectionSnapshot: Equatable, Sendable {
    let rows: [SavedMapRowSnapshot]
}

nonisolated extension DeviceInstalledMap {
    var previewDescriptor: DeviceActiveMapDescriptor? {
        DeviceActiveMapDescriptor(mapID: mapID, sessionID: sessionID,
            manifestReceipt: manifestReceipt, displayName: name, boundsE7: boundsE7)
    }
}

nonisolated struct SavedMapListItem: Identifiable, Equatable, Sendable {
    let id: String
    let localRecord: SavedMapLocalRecord?
    let deviceMap: DeviceActiveMapDescriptor?
    let displayName: String
    let catalogMap: OfflineMapCatalogMap?
    var installedDeviceMap: DeviceInstalledMap? = nil

    var packURL: URL? { localRecord?.packURL }
    var isOnIPhone: Bool { localRecord != nil }
    var isActiveOnDevice: Bool { deviceMap != nil }
    var previewDeviceMap: DeviceActiveMapDescriptor? {
        deviceMap ?? installedDeviceMap?.previewDescriptor
    }
    var isAvailableInLibrary: Bool { catalogMap != nil }
    var hasKnownMapLibraryCopy: Bool {
        isAvailableInLibrary || localRecord?.catalogMapEntryID != nil
    }
    var canRemoveFromMapLibrary: Bool {
        SavedMapRemovalPolicy.canRemoveFromMapLibrary(
            isOnIPhone: isOnIPhone,
            isActiveOnDevice: isActiveOnDevice,
            isAvailableInLibrary: isAvailableInLibrary
        )
    }
}

nonisolated enum SavedMapRemovalPolicy {
    static func canRemoveFromMapLibrary(
        isOnIPhone: Bool,
        isActiveOnDevice _: Bool,
        isAvailableInLibrary: Bool
    ) -> Bool {
        isAvailableInLibrary && !isOnIPhone
    }

    static func localDeletionMessage(
        displayName: String,
        libraryCopyRemains: Bool
    ) -> String {
        if libraryCopyRemains {
            return String(localized: "This removes \(displayName) from Saved Maps on this iPhone. The copy in your Map Library remains and can be removed separately. A copy already installed on your Bicino remains there.")
        }
        return String(localized: "This removes \(displayName) from Saved Maps on this iPhone. A copy already installed on your Bicino remains there.")
    }

    static func libraryRemovalMessage(displayName: String) -> String {
        String(localized: "This removes \(displayName) from your Map Library. Copies already downloaded to an iPhone, installed on a Bicino, or added by friends are unaffected.")
    }
}

/// A library download saves its copy as `catalog-<mapEntryId>.bmap`. Any other
/// saved copy attached to the same library entry, such as the direct-job file
/// that inventory sync attached, is the version it replaces, unless something
/// still uses it.
nonisolated enum SupersededLibraryCopyPolicy {
    /// What can still use a saved copy when a library download lands. Every
    /// field is required so that no source of use is left out by accident.
    struct Usage: Equatable {
        let transferRunning: Bool
        /// Files named by device operations that have not finished.
        let operationFilenames: Set<String>
        let pausedUploadFilenames: Set<String>
        /// The downloaded file of a direct job that still waits to install.
        let pendingInstallFilename: String?
        let lastTransferFilename: String?
        let lastTransferOutcome: String
    }

    /// Outcomes after which the last transfer no longer needs its file. Any
    /// other outcome, including one added later, keeps it.
    static let settledTransferOutcomes: Set<String> = [
        "", "installed", "failed", "cancelled", "unknown",
    ]

    static func retirableCopies(
        of mapEntryID: String,
        keeping kept: URL,
        in records: [SavedMapLocalRecord],
        usage: Usage
    ) -> [URL] {
        guard !usage.transferRunning else { return [] }
        return records.compactMap { record in
            let filename = record.packURL.lastPathComponent
            guard record.catalogMapEntryID == mapEntryID,
                  record.packURL.standardizedFileURL.path != kept.standardizedFileURL.path,
                  !usage.operationFilenames.contains(filename),
                  !usage.pausedUploadFilenames.contains(filename),
                  filename != usage.pendingInstallFilename,
                  filename != usage.lastTransferFilename ||
                    settledTransferOutcomes.contains(usage.lastTransferOutcome) else {
                return nil
            }
            return record.packURL
        }
    }
}

@MainActor
extension BLEManager {
    /// A disconnected or older device has no negotiated language. Maps
    /// created then keep the phone's language list.
    var offlineMapLabelProfile: OfflineMapJobRequest.LabelProfile {
        OfflineMapJobRequest.labelProfile(for: deviceLanguageRecord == nil ? nil : requestedDeviceLanguage)
    }
}

@MainActor
final class OfflineMapManager: ObservableObject {
    private static let maximumInMemoryDetailPreviewCount = 3

    typealias PackDownloadOperation = (
        URL,
        OfflineMapDownloadConstraints,
        @escaping @MainActor @Sendable (Double) -> Void,
        @escaping @MainActor @Sendable (OfflineMapByteProgress) -> Void
    ) async throws -> URL

    @Published var serverURLString: String {
        didSet {
            defaults.set(serverURLString, forKey: OfflineMapDefaults.serverURLKey)
            if !canRequestTopographicMap {
                includeTopographyInNewMaps = false
            }
        }
    }
    @Published var centerLatitude: String {
        didSet { defaults.set(centerLatitude, forKey: OfflineMapDefaults.centerLatitudeKey) }
    }
    @Published var centerLongitude: String {
        didSet { defaults.set(centerLongitude, forKey: OfflineMapDefaults.centerLongitudeKey) }
    }
    @Published var sideLengthKm: String {
        didSet { defaults.set(sideLengthKm, forKey: OfflineMapDefaults.sideLengthKey) }
    }
    @Published var topographicMapsEnabled: Bool {
        didSet {
            defaults.set(
                topographicMapsEnabled,
                forKey: OfflineMapDefaults.topographicMapsEnabledKey
            )
#if canImport(UIKit) && canImport(MapKit)
            reloadTopographyOverlay()
#endif
        }
    }
    @Published var includeTopographyInNewMaps: Bool {
        didSet {
            defaults.set(
                includeTopographyInNewMaps,
                forKey: OfflineMapDefaults.includeTopographyInNewMapsKey
            )
        }
    }
    var canRequestTopographicMap: Bool {
        serverURLString == OfflineMapServiceConfig.developmentServerURLString ||
            serverURLString == OfflineMapServiceConfig.productionServerURLString
    }
    @Published private(set) var currentJob: OfflineMapJob?
    @Published private(set) var downloadURL: URL?
    @Published private(set) var downloadedPackURL: URL?
    @Published private(set) var cachedPackURLs: [URL] = []
    @Published private(set) var cachedMapRecords: [SavedMapLocalRecord] = [] {
        didSet {
            if cachedMapRecords != oldValue { cachedMapRecordsRevision &+= 1 }
        }
    }
    @Published private(set) var downloadProgress: Double = 0
    @Published private(set) var downloadByteProgress: OfflineMapByteProgress?
    @Published private(set) var transferProgress: Double = 0
    @Published private(set) var deviceMapRowActivity: DeviceMapRowActivity?
    @Published private(set) var deviceMapRowFailure: DeviceMapRowFailure?
    @Published private(set) var isBusy = false
    @Published private(set) var isMapJobProcessing = false
    /// True while work on a download only waits: for a map server it cannot
    /// reach (its last attempts failed in a row and it keeps trying), or for
    /// a map file that does not move. Nothing is coming from the download
    /// for now.
    @Published private(set) var isWaitingForMapServer = false
    private var mapServerFailureStreak = 0
    /// The map file transfers that are under way, by transfer.
    private var mapFileTransfers: [UUID: OfflineMapFileTransferStall] = [:]
    @Published private(set) var isDeviceTransferBusy = false
    @Published private(set) var hasActiveBackgroundUpload = false
    @Published private(set) var isServerRecoveryCheckPending = false
    @Published private(set) var isMapAreaSelectionActive = false
    @Published private(set) var selectedMapBounds: OfflineMapBounds?
    @Published private(set) var statusMessage = ""
    @Published private(set) var errorMessage: String?
    @Published private(set) var activationProgress: MapActivationProgressPresentation?
    @Published private(set) var lastTransferMapId: String
    @Published private(set) var lastTransferOutcome: String
    @Published private(set) var lastTransferObservedIdleOnAnotherMap = false
    // In memory only: like a legacy record, a relaunched process has not
    // observed the last transfer and cannot bind its result to this epoch.
    private var lastTransferConnectionEpoch: UInt64?
    // The device boot ID reported on lastTransferConnectionEpoch, if any.
    private var lastTransferBootID: String?
    @Published private(set) var catalogMaps: [OfflineMapCatalogMap] = [] {
        didSet {
            if catalogMaps != oldValue { catalogMapsRevision &+= 1 }
        }
    }
    @Published private(set) var catalogShares: [OfflineMapCatalogShare] = []
    @Published private(set) var libraryLinkCode: OfflineMapLibraryLinkCode?
    @Published private(set) var pendingSharePreview: OfflineMapSharePreview?
    @Published private(set) var createdShareURL: URL?
#if canImport(UIKit) && canImport(MapKit)
    @Published private(set) var topographyOverlay: MKTileOverlay?
    @Published private(set) var topographyOverlayStatus =
        String(localized: "Download a topographic map to show offline contours.")
#endif
    @Published private var pendingCatalogAliases: [
        String: OfflineMapCatalogPendingAlias
    ]
    private var pendingCatalogAliasTokens: [String: UUID]

    weak var diagnosticsRecorder: (any RideDiagnosticsEventSink)?

    // Discovery has no selected job yet. A completed job/cache selection may
    // still be retained for other UI, but must not masquerade as pending work.
    var isCheckingForServerMaps: Bool {
        isServerRecoveryCheckPending &&
            OfflineMapJobPersistence.activeJobId(defaults: defaults) == nil
    }

    var activityProgress: Double? {
        guard !isCheckingForServerMaps else { return nil }
        return OfflineMapProgressPresentation.value(
            job: currentJob,
            downloadProgress: downloadProgress
        )
    }

    var hasPendingMapJob: Bool {
        OfflineMapJobPersistence.activeJobId(defaults: defaults) != nil ||
            isServerRecoveryCheckPending
    }

    var hasTerminalMapJobFailure: Bool {
        guard !isCheckingForServerMaps else { return false }
        return ["failed", "expired", "cancelled"].contains(currentJob?.status ?? "")
    }

    var hasPendingDeviceActivation: Bool {
        lastTransferOutcome == "unconfirmed"
    }

    var hasPausedMapUpload: Bool {
        guard let packURL = lastTransferArtifactURL(mapID: lastTransferMapId) else {
            return false
        }
        return isPausedMapUpload(packURL)
    }

    var hasDownloadedPendingDeviceInstall: Bool {
        OfflineMapJobPersistence.shouldInstallOnDevice(defaults: defaults) &&
            hasLocallySavedPendingMap
    }

    var hasLocallySavedPendingMap: Bool {
        guard let jobId = OfflineMapJobPersistence.activeJobId(defaults: defaults),
              OfflineMapJobPersistence.downloadedJobId(defaults: defaults) == jobId,
              let mapId = OfflineMapJobPersistence.downloadedMapId(defaults: defaults),
              let cachedURL = try? cachedPackURL(mapId: mapId) else {
            return false
        }
        return FileManager.default.fileExists(atPath: cachedURL.path)
    }

    private let defaults: UserDefaults
    private let mapPlatformSession: URLSession
    private let bicinoServiceSession: BicinoServiceSession
    private let packDownload: PackDownloadOperation
    /// The wait between two attempts to reach the map server, and between
    /// two looks at a map that is being prepared or at a map file that is
    /// being fetched. Tests shorten it.
    private let mapServerRetrySleep: @MainActor (UInt64) async throws -> Void
    private let previewLoad: OfflineMapPreviewLoadOperation
    private let mapSnapshot: OfflineMapSnapshotOperation
    private let detailMapSnapshot: OfflineMapSnapshotOperation
    private let metadataSave: SavedMapArtifactMetadataSaveOperation
    private let cacheDirectoryOverride: URL?
    private let mapStreamTrustStore: BikeMapStreamTrustStore
    private let catalogAppIdentity: MapStreamAppBuildIdentity?
    private let catalogHost: String?
    private let catalogCredentialStore: OfflineMapCatalogCredentialStore
    private let catalogPendingAliasStore: OfflineMapCatalogPendingAliasStore
    private let catalogClient: OfflineMapCatalogClient?
    private let catalogCredentialCoordinator = OfflineMapCatalogCredentialCoordinator()
    private(set) var clientInstallationId: String
    private(set) var clientInstallationToken: String?
    private let deviceTransferManager: DeviceTransferManager
    private var deviceMapOperationStore = DeviceMapOperationStore.shared
#if HOST_TESTING
    private var fencedRetirementCleanupForTesting: ((BLEManager) async -> Bool)?
#endif
    @Published private var packDisplayNames: [String: String]
    private var nonDurableSavedMaps: [String: (revision: String, nonDurable: Bool)] = [:]
    private var mapJobTask: Task<Void, Never>?
    private var mapJobTaskID: UUID?
    private var endedJobRecheckTask: Task<Void, Never>?
    private var inventorySyncTask: Task<Void, Never>?
    private var catalogSyncTask: Task<Void, Never>?
    private var pendingShareToken: String?
    private var activationReconciliationTask: Task<Void, Never>?
    private var terminalTransportCleanupTask: Task<Void, Never>?
    private var terminalTransportCleanupAttempts: (epoch: UInt64, count: Int) = (0, 0)
    private var backgroundUploadObserver: AnyCancellable?
    private struct SavedMapSectionSnapshotKey: Equatable {
        let cachedMapRecordsRevision: UInt64
        let catalogMapsRevision: UInt64
        let activeDeviceMap: DeviceActiveMapDescriptor?
        let deviceMapLibrary: DeviceMapLibrary?
        let deviceStreamTrust: [String]?
        let serverChannel: String
    }

    private var cachedMapRecordsRevision: UInt64 = 0
    private var catalogMapsRevision: UInt64 = 0
    private var savedMapSectionSnapshots: [
        SavedMapListScope: (key: SavedMapSectionSnapshotKey, snapshot: SavedMapSectionSnapshot)
    ] = [:]
    private var activityCounter = OfflineMapActivityCounter()
#if canImport(UIKit) && canImport(MapKit)
    private var topographyOverlayTask: Task<Void, Never>?
    private var topographyOverlayGeneration = UUID()
#endif
#if canImport(UIKit)
    @Published private var packPreviewImages: [String: UIImage] = [:]
    @Published private var detailPreviewImages: [String: UIImage] = [:]
    @Published private var detailPreviewLoadingKeys: Set<String> = []
    private var detailPreviewAccessOrder: [String] = []
    private var unavailablePackPreviews: Set<String> = []
    private var unavailableDetailPreviews: Set<String> = []
    private var previewLoadTasks: [String: Task<Void, Never>] = [:]
    private let previewLoadRegistry = OfflineMapPreviewLoadRegistry()
    private let detailPreviewLoadRegistry = OfflineMapPreviewLoadRegistry()
    private var currentActiveDeviceMap: DeviceActiveMapDescriptor?
    private var currentInstalledDeviceMaps: [DeviceInstalledMap] = []
#endif

    init(
        defaults: UserDefaults = .standard,
        mapPlatformSession: URLSession = .shared,
        bicinoServiceSession: BicinoServiceSession? = nil,
        cacheDirectory: URL? = nil,
        mapStreamTrustStore: BikeMapStreamTrustStore? = nil,
        catalogAppIdentity: MapStreamAppBuildIdentity? = .current,
        catalogHost: String? = OfflineMapCatalogConfig.catalogHost,
        catalogClient: OfflineMapCatalogClient? = nil,
        packDownload: @escaping PackDownloadOperation = { url, constraints, onProgress, onByteProgress in
            try await DurableMapDownloadCoordinator.shared.download(
                from: url,
                constraints: constraints,
                onProgress: onProgress,
                onByteProgress: onByteProgress
            )
        },
        previewLoad: @escaping OfflineMapPreviewLoadOperation = { packURL in
            await Task.detached(priority: .utility) {
#if canImport(UIKit)
                let snapshotData = SavedMapSnapshotPreviewStore.imageData(for: packURL)
#else
                let snapshotData: Data? = nil
#endif
                return OfflineMapPreviewLoadResult(
                    snapshotData: snapshotData,
                    packContent: OfflineMapPackPreviewReader.content(for: packURL)
                )
            }.value
        },
        mapSnapshot: @escaping OfflineMapSnapshotOperation = { bounds in
            try await OfflineMapSnapshotPreviewRenderer.pngData(for: bounds)
        },
        detailMapSnapshot: @escaping OfflineMapSnapshotOperation = { bounds in
            try await OfflineMapSnapshotPreviewRenderer.detailPNGData(for: bounds)
        },
        metadataSave: @escaping SavedMapArtifactMetadataSaveOperation = { metadata, url in
            try SavedMapArtifactMetadataStore.save(metadata, for: url)
        },
        diagnosticsRecorder: (any RideDiagnosticsEventSink)? = nil,
        deviceTransferManager: DeviceTransferManager? = nil,
        mapServerRetrySleep: @escaping @MainActor (UInt64) async throws -> Void = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        }
    ) {
        OfflineMapPackCompatibilityArchive.removeOrphans()
        self.defaults = defaults
        self.deviceTransferManager = deviceTransferManager ?? DeviceTransferManager()
        self.mapPlatformSession = mapPlatformSession
        let bicinoServiceSession = bicinoServiceSession ??
            BicinoServiceSession(
                defaults: defaults,
                urlSession: mapPlatformSession
            )
        self.bicinoServiceSession = bicinoServiceSession
        self.packDownload = packDownload
        self.mapServerRetrySleep = mapServerRetrySleep
        self.previewLoad = previewLoad
        self.mapSnapshot = mapSnapshot
        self.detailMapSnapshot = detailMapSnapshot
        self.metadataSave = metadataSave
        self.cacheDirectoryOverride = cacheDirectory
        self.mapStreamTrustStore = mapStreamTrustStore ??
            OfflineMapCatalogConfig.mapStreamTrustStore
        self.catalogAppIdentity = catalogAppIdentity
        self.catalogHost = catalogHost
        self.catalogCredentialStore = OfflineMapCatalogCredentialStore(
            defaults: defaults,
            catalogHost: catalogHost
        )
        let catalogPendingAliasStore = OfflineMapCatalogPendingAliasStore(
            defaults: defaults,
            catalogHost: catalogHost
        )
        self.catalogPendingAliasStore = catalogPendingAliasStore
        let pendingCatalogAliases = catalogPendingAliasStore.load()
        self.pendingCatalogAliases = pendingCatalogAliases
        self.pendingCatalogAliasTokens = Dictionary(
            uniqueKeysWithValues: pendingCatalogAliases.keys.map { ($0, UUID()) }
        )
#if HOST_TESTING
        self.catalogClient = catalogClient
#else
        self.catalogClient = catalogClient ?? (try? OfflineMapCatalogClient(
            session: mapPlatformSession,
            endpointSelector: bicinoServiceSession.endpointSelector
        ))
#endif
        let resolvedServerURL = Self.resolvedServerURL(defaults: defaults)
        let installationCredential = bicinoServiceSession.loadedCredential(
            serverURLString: resolvedServerURL
        )
        self.clientInstallationId = installationCredential?.clientInstallationId ??
            OfflineMapInstallationIdentity.resolve(defaults: defaults)
        self.clientInstallationToken = installationCredential?.clientInstallationToken
        self.packDisplayNames = defaults.dictionary(forKey: OfflineMapDefaults.packDisplayNamesKey) as? [String: String] ?? [:]
        self.serverURLString = resolvedServerURL
        self.centerLatitude = defaults.string(forKey: OfflineMapDefaults.centerLatitudeKey) ?? "35.16755"
        self.centerLongitude = defaults.string(forKey: OfflineMapDefaults.centerLongitudeKey) ?? "136.89451"
        self.sideLengthKm = defaults.string(forKey: OfflineMapDefaults.sideLengthKey) ?? "25"
        self.topographicMapsEnabled = defaults.object(
            forKey: OfflineMapDefaults.topographicMapsEnabledKey
        ) as? Bool ?? false
        self.includeTopographyInNewMaps = (defaults.object(
            forKey: OfflineMapDefaults.includeTopographyInNewMapsKey
        ) as? Bool ?? false) &&
            (resolvedServerURL == OfflineMapServiceConfig.developmentServerURLString ||
             resolvedServerURL == OfflineMapServiceConfig.productionServerURLString)
        self.lastTransferMapId = defaults.string(forKey: OfflineMapDefaults.lastTransferMapIdKey) ?? ""
        let restoredTransferOutcome = defaults.string(
            forKey: OfflineMapDefaults.lastTransferOutcomeKey
        ) ?? ""
        if restoredTransferOutcome == "preparing" {
            // The app stopped before the upload. A transfer the device may
            // still know about is restored from the operation journal.
            self.lastTransferOutcome = "failed"
        } else if ["uploading", "activating"].contains(restoredTransferOutcome) {
            self.lastTransferOutcome = "unconfirmed"
        } else {
            self.lastTransferOutcome = restoredTransferOutcome
        }
        defaults.set(serverURLString, forKey: OfflineMapDefaults.serverURLKey)
        defaults.set(lastTransferOutcome, forKey: OfflineMapDefaults.lastTransferOutcomeKey)
        refreshCachedPacks()
        restoreLastTransferPresentation()
        self.diagnosticsRecorder = diagnosticsRecorder
        self.deviceTransferManager.diagnosticsRecorder = diagnosticsRecorder
        self.deviceTransferManager.onMapTransportCleanupResolved = { [weak self] deviceID in
            self?.markTerminalTransportCleanupResolved(deviceID: deviceID)
        }
#if os(iOS)
        backgroundUploadObserver = NotificationCenter.default.publisher(
            for: BackgroundMapUploadStateStore.didChangeNotification
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            Task { @MainActor in
                self?.restoreLastTransferPresentation()
                self?.refreshBackgroundUploadActivity()
            }
        }
        BackgroundMapUploadCoordinator.shared.restorePersistedTasks()
        refreshBackgroundUploadActivity()
#endif
    }

    func createCustomCutoutJob() {
        do {
            try createJobAndDownload(request: makeCustomBBoxRequest())
        } catch {
            errorMessage = riderMessage(for: error)
        }
    }

    func beginMapAreaSelection() {
        guard canStartNewMapJob() else { return }
        errorMessage = nil
        selectedMapBounds = nil
        isMapAreaSelectionActive = true
    }

    func cancelMapAreaSelection() {
        isMapAreaSelectionActive = false
    }

    func updateMapAreaSelection(bounds: OfflineMapBounds) {
        selectedMapBounds = bounds
    }

    func createJobFromSelectedMapArea(bleManager: BLEManager) {
        guard canStartNewMapJob() else { return }
        guard !includeTopographyInNewMaps || canRequestTopographicMap else {
            errorMessage = String(localized: "This map server does not support topographic map creation.")
            return
        }
        guard !includeTopographyInNewMaps ||
                !bleManager.hasReceivedDeviceCapabilities ||
                bleManager.supportsTopographicContours else {
            errorMessage = String(localized: "Update your Bicino's firmware before creating a topographic map.")
            return
        }
        guard let selectedMapBounds else {
            errorMessage = OfflineMapPlatformError.invalidResponse.localizedDescription
            return
        }
        isMapAreaSelectionActive = false
        createJobAndDownload(
            request: OfflineMapJobRequest
                .customBBox(selectedMapBounds, labels: bleManager.offlineMapLabelProfile)
                .withTopography(includeTopographyInNewMaps, terrain: bleManager.supportsTerrainExperiments)
                .withFineHillshade(bleManager.supportsFineHillshade),
            deviceSupportsMapPois: bleManager.supportsMapPois
        )
    }

    func installCurrentLocationMap(location: CLLocation, bleManager: BLEManager) {
        guard canStartNewMapJob() else { return }
        centerLatitude = String(format: "%.6f", location.coordinate.latitude)
        centerLongitude = String(format: "%.6f", location.coordinate.longitude)

        installBoundsMap(
            OfflineMapBounds(
                center: location.coordinate,
                sideLengthKm: Double(sideLengthKm) ?? 25
            ),
            bleManager: bleManager
        )
    }

    func regenerateActiveMap(
        bleManager: BLEManager,
        purpose: OfflineMapRegenerationPurpose = .streetLabels
    ) {
        guard canStartNewMapJob(),
              !bleManager.mapTransferActiveMapId.isEmpty,
              let packURL = cachedPackURLs.first(where: {
                  savedMapID(for: $0) == bleManager.mapTransferActiveMapId
              }),
              let manifest = OfflineMapPackPreviewReader.manifest(for: packURL),
              let bounds = manifest.previewBounds else {
            errorMessage = String(localized: "The active map area is unavailable. Choose the area again in Saved Maps.")
            return
        }
        // The POI action and every active target-5 map require POIs; a label
        // refresh of target 3/4 adds them only when the service offers them.
        let poiRequirement = OfflineMapPoiRequestPolicy.regenerationRequirement(
            purpose: purpose,
            activeRendererFormatVersion: manifest.target?.formatVersion
        )
        guard poiRequirement == .opportunistic || bleManager.supportsMapPois else {
            errorMessage = bleManager.hasReceivedDeviceCapabilities
                ? String(localized: "Update your Bicino's firmware to add points of interest.")
                : String(localized: "Connect your Bicino to check point-of-interest support.")
            return
        }
        installBoundsMap(
            OfflineMapBounds(
                minLon: bounds.minLongitude, minLat: bounds.minLatitude,
                maxLon: bounds.maxLongitude, maxLat: bounds.maxLatitude
            ),
            bleManager: bleManager,
            preserveContours: manifest.declaresContours ||
                bleManager.activeMapContourLayerIncluded,
            poiRequirement: poiRequirement
        )
    }

    private func installBoundsMap(
        _ bounds: OfflineMapBounds,
        bleManager: BLEManager,
        preserveContours: Bool = false,
        poiRequirement: OfflineMapPoiRequestPolicy.Requirement = .opportunistic
    ) {
        let includeContours = includeTopographyInNewMaps || preserveContours
        guard canStartNewMapJob() else { return }
        guard !includeContours || canRequestTopographicMap else {
            errorMessage = String(localized: "This map server does not support topographic map creation.")
            return
        }
        guard !includeContours ||
                bleManager.supportsTopographicContours else {
            errorMessage = bleManager.hasReceivedDeviceCapabilities
                ? String(localized: "Update your Bicino's firmware to install topographic maps.")
                : String(localized: "Connect your Bicino to check topographic map support.")
            return
        }

        // Bind the request before registration, negotiation or creation suspends.
        let target = bleManager.activeDeviceID
        let labels = bleManager.offlineMapLabelProfile
        startMapJobTask { manager in
            var client = try await manager.makeClient()
            client = try await manager.ensureRegisteredInstallation(client: client)
            if try await manager.recoverOwnedServerJobIfAvailable(
                client: client,
                bleManager: bleManager
            ) {
                return
            }
            guard target == bleManager.activeDeviceID else { throw CancellationError() }
            let request = try await manager.negotiatedGenerationRequest(
                OfflineMapJobRequest
                    .customBBox(bounds, labels: labels)
                    .withTopography(includeContours, terrain: bleManager.supportsTerrainExperiments)
                    .withFineHillshade(bleManager.supportsFineHillshade)
                    .forDevice(
                        firmwareVersion: bleManager.firmwareVersion
                    )
                    .identified(
                        clientInstallationId: client.clientInstallationId,
                        clientRequestId: UUID().uuidString.lowercased(),
                        installOnDevice: target != nil
                    ),
                deviceSupportsMapPois: bleManager.supportsMapPois,
                poiRequirement: poiRequirement,
                client: client
            )
            manager.currentJob = try await manager.createJob(request, client: client)
            manager.persistCurrentJob(installOnDevice: target != nil, targetDeviceID: target)
            manager.downloadURL = nil
            manager.downloadedPackURL = nil
            manager.downloadProgress = 0
            manager.downloadByteProgress = nil
            manager.transferProgress = 0
            manager.statusMessage = String(localized: "creating map")

            try await manager.waitForReadyMap(client: client)
            try await manager.downloadReadyPack(client: client)
            guard let jobID = manager.currentJob?.jobId else { throw CancellationError() }
            try await manager.finishDownloadedJob(jobId: jobID, bleManager: bleManager)
        }
    }

    func resumePendingMapJobIfNeeded(bleManager: BLEManager? = nil) {
        syncDownloadedMapInventoryIfNeeded()
        syncCatalogLibraryIfNeeded()
        guard mapJobTask == nil, !isBusy else {
            return
        }
        if restoreEndedJobIfRecorded() {
            recheckEndedJob(bleManager: bleManager)
            return
        }
        if OfflineMapJobPersistence.activeJobId(defaults: defaults) == nil {
            isServerRecoveryCheckPending = true
        }
        startMapJobTask { manager in
            try await manager.recoverPendingMapJob(bleManager: bleManager)
        }
    }

    /// Shows the active download's ended state again without waiting for the
    /// map server.
    ///
    /// Recovery asks the server for the download's state and retries without
    /// end while the server cannot be reached. For a download that had already
    /// ended, that made it look like a running one after a relaunch without
    /// network, and it held the prompts about the Bicino's map for the whole
    /// ride. The state the server last reported is shown at once instead, and
    /// `recheckEndedJob` asks the server in the background.
    private func restoreEndedJobIfRecorded() -> Bool {
        guard let jobId = OfflineMapJobPersistence.activeJobId(defaults: defaults),
              OfflineMapJobPersistence.downloadedJobId(defaults: defaults) != jobId,
              let data = OfflineMapJobPersistence.endedJobData(defaults: defaults),
              let job = try? JSONDecoder().decode(OfflineMapJob.self, from: data),
              job.jobId == jobId,
              let endedForGood = job.endedForGoodError else {
            return false
        }
        currentJob = job
        statusMessage = job.status
        errorMessage = riderMessage(for: endedForGood)
        return true
    }

    /// Asks the map server once, without marking the app busy, whether the
    /// download shown as ended still is.
    ///
    /// The server can put a failed download back in its queue (a worker that
    /// was down, a retry it still owes), and it can drop the download. In both
    /// cases the record is dropped and the usual recovery takes over. While
    /// the server cannot be reached or agrees, the ended state stays.
    private func recheckEndedJob(bleManager: BLEManager?) {
        guard endedJobRecheckTask == nil,
              let jobId = OfflineMapJobPersistence.activeJobId(defaults: defaults) else {
            return
        }
        let serverURL = recoveryServerURL(
            persistedServerURL: OfflineMapJobPersistence.serverURLString(defaults: defaults)
        )
        endedJobRecheckTask = Task { [weak self, weak bleManager] in
            guard let self else { return }
            var serverJob: OfflineMapJob?
            var serverForgotJob = false
            do {
                let client = try await self.ensureRegisteredInstallation(
                    client: try await self.makeClient(serverURLString: serverURL)
                )
                serverJob = try await client.job(id: jobId)
            } catch {
                serverForgotJob = self.shouldForgetPersistedJob(after: error)
            }
            self.endedJobRecheckTask = nil
            guard OfflineMapJobPersistence.activeJobId(defaults: self.defaults) == jobId,
                  OfflineMapJobPersistence.endedJobData(defaults: self.defaults) != nil,
                  self.mapJobTask == nil else {
                return
            }
            if let serverJob {
                guard serverJob.endedForGoodError == nil else { return }
                self.currentJob = serverJob
                self.statusMessage = serverJob.status
            } else if !serverForgotJob {
                return
            }
            OfflineMapJobPersistence.clearEndedJobData(defaults: self.defaults)
            self.resumePendingMapJobIfNeeded(bleManager: bleManager)
        }
    }

    /// Keeps what Saved Maps shows of the active download once the server
    /// reported it as ended for good, for `restoreEndedJobIfRecorded`.
    private func recordEndedJob(after error: Error) {
        guard let platformError = error as? OfflineMapPlatformError else { return }
        switch platformError {
        case .mapJobCancelled, .mapJobExpired, .mapJobFailed:
            break
        default:
            return
        }
        guard let job = currentJob,
              job.endedForGoodError != nil,
              OfflineMapJobPersistence.activeJobId(defaults: defaults) == job.jobId else {
            return
        }
        var record: [String: Any] = ["jobId": job.jobId, "status": job.status]
        record["error"] = job.error
        record["errorCode"] = job.errorCode
        record["userLabel"] = job.userLabel
        if let region = job.sourceRegion {
            record["sourceRegion"] = [
                "id": region.id, "name": region.name, "provider": region.provider,
            ]
        }
        if let geometry = job.geometry {
            record["geometry"] = [
                "mode": geometry.mode,
                "bounds": geometry.bounds,
                "areaKm2": geometry.areaKm2,
                "vertexCount": geometry.vertexCount,
                "routePointCount": geometry.routePointCount,
            ] as [String: Any]
        }
        // `data(withJSONObject:)` raises instead of throwing for a value JSON
        // cannot hold, such as a number that is not finite.
        guard JSONSerialization.isValidJSONObject(record),
              let data = try? JSONSerialization.data(withJSONObject: record) else {
            return
        }
        OfflineMapJobPersistence.saveEndedJobData(data, defaults: defaults)
    }

    func retryPendingMapJob(bleManager: BLEManager? = nil) {
        guard hasPendingMapJob, !hasTerminalMapJobFailure else { return }
        guard mapJobTask != nil || !isBusy else { return }
        syncDownloadedMapInventoryIfNeeded()
        syncCatalogLibraryIfNeeded()

        let previousTask = mapJobTask
        previousTask?.cancel()
        let taskID = UUID()
        mapJobTaskID = taskID
        isMapJobProcessing = true
        mapJobTask = Task { [weak self] in
            if let previousTask {
                await previousTask.value
            }
            guard let self, mapJobTaskID == taskID else { return }

            downloadURL = nil
            downloadProgress = 0
            downloadByteProgress = nil
            errorMessage = nil
            statusMessage = currentJob?.mapId == nil
                ? String(localized: "resuming map preparation")
                : String(localized: "retrying map download")

            await runBusy {
                try await self.recoverPendingMapJob(bleManager: bleManager)
            }
            if mapJobTaskID == taskID {
                mapJobTask = nil
                mapJobTaskID = nil
                isMapJobProcessing = false
            }
        }
    }

    func pausePendingMapJob() {
        guard mapJobTask != nil else { return }
        mapJobTask?.cancel()
        statusMessage = currentJob?.mapId == nil
            ? String(localized: "map preparation paused")
            : String(localized: "map download paused")
    }

    func forgetPendingMapJob() {
        guard hasPendingMapJob else { return }
        if OfflineMapJobPersistence.activeJobId(defaults: defaults) == nil,
           isServerRecoveryCheckPending {
            OfflineMapRecoveryHistory.forgetNextDiscovery(
                serverURLString: serverURLString,
                defaults: defaults
            )
        }
        mapJobTask?.cancel()
        mapJobTask = nil
        mapJobTaskID = nil
        isMapJobProcessing = false
        clearPersistedJob(markHandled: true)
        currentJob = nil
        downloadURL = nil
        downloadProgress = 0
        downloadByteProgress = nil
        transferProgress = 0
        statusMessage = String(localized: "pending map forgotten")
        errorMessage = nil
    }

    func discardPendingMapAndBeginSelection() {
        forgetPendingMapJob()
        beginMapAreaSelection()
    }

    func refreshJob() {
        guard let jobId = currentJob?.jobId else { return }
        Task {
            await runBusy {
                let client = try await self.ensureRegisteredInstallation(
                    client: self.makeClient()
                )
                self.currentJob = try await client.job(id: jobId)
                self.statusMessage = self.currentJob?.status ?? ""
                if self.currentJob?.mapId == nil {
                    self.downloadURL = nil
                    self.downloadedPackURL = nil
                    self.downloadProgress = 0
                    self.downloadByteProgress = nil
                    self.transferProgress = 0
                }
            }
        }
    }

    func fetchDownloadURL() {
        guard let mapId = currentJob?.mapId,
              let jobId = currentJob?.jobId else {
            errorMessage = OfflineMapPlatformError.missingMapId.localizedDescription
            return
        }
        Task {
            await runBusy {
                let client = try await self.ensureRegisteredInstallation(
                    client: self.makeClient()
                )
                self.downloadURL = try await client.downloadURL(mapId: mapId, jobId: jobId)
                self.statusMessage = String(localized: "download ready")
            }
        }
    }

    func downloadPack() {
        Task {
            await runBusy {
                let client = try await self.ensureRegisteredInstallation(
                    client: self.makeClient()
                )
                try await self.downloadReadyPack(client: client)
            }
        }
    }

    func transferDownloadedPack(bleManager: BLEManager) {
        startDeviceTransfer(showing: downloadedPackURL.map {
            rowActivity(forCachedPack: $0, resumePausedUpload: false, bleManager: bleManager)
        }) { manager in
            guard let packURL = manager.downloadedPackURL else {
                throw OfflineMapPlatformError.missingDownloadURL
            }
            try await manager.transferPack(at: packURL, bleManager: bleManager)
        }
    }

    func transferCachedPack(at packURL: URL, bleManager: BLEManager) {
        startCachedPackTransfer(
            at: packURL,
            bleManager: bleManager,
            resumePausedUpload: isPausedMapUpload(packURL)
        )
    }

    func selectInstalledMap(_ map: DeviceInstalledMap, bleManager: BLEManager) {
        startInstalledMapAction("select", map: map, bleManager: bleManager)
    }

    func removeInstalledMap(_ map: DeviceInstalledMap, bleManager: BLEManager) {
        startInstalledMapAction("remove", map: map, bleManager: bleManager)
    }

    private func startInstalledMapAction(
        _ action: String, map: DeviceInstalledMap, bleManager: BLEManager
    ) {
        let deviceID = bleManager.activeDeviceID
        let epoch = bleManager.transferConnectionEpoch
        startDeviceTransfer(showing: DeviceMapRowActivity(
            kind: action == "remove" ? .removing : .switching, sessionID: map.sessionID
        )) { manager in
            try await manager.performInstalledMapAction(action, map: map, bleManager: bleManager,
                deviceID: deviceID, connectionEpoch: epoch)
        }
    }

    private func performInstalledMapAction(
        _ action: String, map: DeviceInstalledMap, bleManager: BLEManager,
        deviceID: String?, connectionEpoch: UInt64
    ) async throws {
        guard deviceID == bleManager.activeDeviceID,
              connectionEpoch == bleManager.transferConnectionEpoch else {
            throw OfflineMapPlatformError.deviceMapLibraryCommandFailed(String(localized: "The connection changed before the map action started. Reconnect and try again."))
        }
        let pending = try deviceMapOperationStore.records().contains {
            $0.deviceID == deviceID && $0.blocksNewTransfer(
                connectionEpoch: connectionEpoch,
                processID: DeviceMapOperationStore.observationProcessID)
        }
        guard !hasActiveBackgroundUpload, !pending else {
            throw OfflineMapPlatformError.backgroundMapUploadInProgress
        }
        if action == "select", bleManager.hasFreshMapTransferStatus,
           let library = bleManager.deviceMapLibrary, library.isComplete,
           library.selectedSessionID == map.sessionID,
           library.installed(mapID: map.mapID, manifestReceipt: map.manifestReceipt,
                             signedManifestReceipt: map.signedManifestReceipt) == map {
            statusMessage = String(localized: "map already in use")
            transferProgress = 1
            return
        }
        statusMessage = action == "select" ? String(localized: "selecting installed map") : String(localized: "removing installed map")
        transferProgress = 0
        activationProgress = nil
        do {
            try await bleManager.performDeviceMapLibraryCommand(action, map: map)
            statusMessage = action == "select" ? String(localized: "map selected") : String(localized: "map removed from SD card")
            transferProgress = 1
        } catch {
            statusMessage = ""
            throw error
        }
    }

    func installedDeviceMap(for record: SavedMapLocalRecord, library: DeviceMapLibrary?) -> DeviceInstalledMap? {
        guard let artifact = record.primaryArtifact,
              let receipt = artifact.manifestReceipt,
              let signedReceipt = artifact.signedManifestReceipt else { return nil }
        return library?.installed(mapID: record.mapID, manifestReceipt: receipt,
            signedManifestReceipt: signedReceipt)
    }

    func resumePausedMapUpload(bleManager: BLEManager) {
        guard let packURL = lastTransferArtifactURL(mapID: lastTransferMapId),
              isPausedMapUpload(packURL) else {
            return
        }
        startCachedPackTransfer(
            at: packURL,
            bleManager: bleManager,
            resumePausedUpload: true
        )
    }

    func isPausedMapUpload(_ packURL: URL) -> Bool {
        guard lastTransferOutcome == "unconfirmed", !lastTransferMapId.isEmpty else { return false }
        let lastArtifactFilename = defaults.string(forKey: OfflineMapDefaults.lastTransferArtifactFilenameKey)
        if let lastArtifactFilename, lastArtifactFilename != packURL.lastPathComponent { return false }
        let metadata = SavedMapArtifactMetadataStore.load(for: packURL)
        let candidateMapID = metadata?.mapID ?? packURL.deletingPathExtension().lastPathComponent
        guard lastTransferMapId == candidateMapID else { return false }
        if let operation = currentDeviceMapOperation, operation.mapID == candidateMapID,
           operation.cancellationRequestedAt != nil || ["prepared", "accepted"].contains(operation.lastReceipt?.phase ?? "") {
            return false
        }
        let sessionID = metadata?.lastTransferSessionID ?? defaults.string(
            forKey: OfflineMapDefaults.lastTransferSessionIdKey
        )
        let backgroundUploadSucceeded = sessionID.flatMap { sessionID in
            BackgroundMapUploadStateStore.latest(
                mapID: candidateMapID,
                sessionID: sessionID,
                defaults: defaults
            )?.succeeded
        }
        return PausedMapUploadResumePolicy.isAvailable(
            lastTransferOutcome: lastTransferOutcome,
            lastTransferMapID: lastTransferMapId,
            candidateMapID: candidateMapID,
            lastTransferArtifactFilename: lastArtifactFilename,
            candidateArtifactFilename: packURL.lastPathComponent,
            lastDeviceState: metadata?.lastDeviceState,
            backgroundUploadSucceeded: backgroundUploadSucceeded,
            observedIdleOnAnotherMap: lastTransferObservedIdleOnAnotherMap,
            statusMessage: statusMessage
        )
    }

    func needsMapInstallationRetry(_ packURL: URL) -> Bool {
        guard lastTransferOutcome == "unknown",
              defaults.string(forKey: OfflineMapDefaults.lastTransferArtifactFilenameKey)
                == packURL.lastPathComponent,
              let metadata = SavedMapArtifactMetadataStore.load(for: packURL),
              lastTransferMapId == metadata.mapID,
              let signedReceipt = metadata.primaryArtifact?.signedManifestReceipt else { return false }
        return defaults.string(forKey: OfflineMapDefaults.lastTransferSessionIdKey) == signedReceipt
    }

    func isAwaitingMapActivationConfirmation(_ packURL: URL) -> Bool {
        guard lastTransferOutcome == "unconfirmed",
              defaults.string(
                  forKey: OfflineMapDefaults.lastTransferArtifactFilenameKey
              ) == packURL.lastPathComponent,
              let sessionID = defaults.string(
                  forKey: OfflineMapDefaults.lastTransferSessionIdKey
              ),
              !sessionID.isEmpty,
              !isPausedMapUpload(packURL) else {
            return false
        }
        let metadata = SavedMapArtifactMetadataStore.load(for: packURL)
        let candidateMapID = metadata?.mapID ?? packURL.deletingPathExtension().lastPathComponent
        guard lastTransferMapId == candidateMapID, metadata?.lastDeviceState != "paused" else { return false }
        return BackgroundMapUploadStateStore.latest(
            mapID: candidateMapID,
            sessionID: sessionID,
            defaults: defaults
        )?.succeeded == true
    }

    func mapUploadProgress(for packURL: URL, savedMapID: String? = nil) -> Double? {
        guard lastTransferOutcome == "uploading" || hasActiveBackgroundUpload,
              (savedMapID ?? self.savedMapID(for: packURL)) == lastTransferMapId,
              !isPausedMapUpload(packURL) else {
            return nil
        }
        return min(0.99, max(0.02, transferProgress))
    }

    private func startCachedPackTransfer(
        at packURL: URL,
        bleManager: BLEManager,
        resumePausedUpload: Bool
    ) {
        startDeviceTransfer(showing: rowActivity(
            forCachedPack: packURL, resumePausedUpload: resumePausedUpload, bleManager: bleManager
        )) { manager in
            try await manager.transferPack(
                at: packURL,
                bleManager: bleManager,
                resumePausedUpload: resumePausedUpload
            )
        }
    }

    private func rowActivity(
        forCachedPack packURL: URL, resumePausedUpload: Bool, bleManager: BLEManager
    ) -> DeviceMapRowActivity {
        let isInstalled = cachedMapRecords.first { $0.packURL == packURL }.map {
            installedDeviceMap(for: $0, library: bleManager.deviceMapLibrary) != nil
        } ?? false
        return DeviceMapRowActivity(
            kind: isInstalled && !resumePausedUpload && !needsMapInstallationRetry(packURL)
                ? .switching : .uploading,
            artifactFilename: packURL.lastPathComponent)
    }

    func deleteCachedPack(at packURL: URL) {
        do {
            try removeCachedPack(at: packURL)
        } catch {
            errorMessage = riderMessage(for: error)
        }
    }

    private func removeCachedPack(at packURL: URL) throws {
        let mapID = savedMapID(for: packURL)
        let metadata = SavedMapArtifactMetadataStore.load(for: packURL)
        let deletesLastTransferArtifact = defaults.string(
            forKey: OfflineMapDefaults.lastTransferArtifactFilenameKey
        ) == packURL.lastPathComponent
        if FileManager.default.fileExists(atPath: packURL.path) {
            try FileManager.default.removeItem(at: packURL)
        }
        if deletesLastTransferArtifact {
            invalidateLastTransferForDeletedArtifact()
        }
        invalidateCachedPreview(for: packURL)
        try SavedMapArtifactMetadataStore.delete(for: packURL)
        try deleteTopographyCompanions(matching: metadata)
        try deleteCompatibilityArtifacts(mapID: mapID)
        packDisplayNames.removeValue(forKey: packURL.lastPathComponent)
        persistPackDisplayNames()
        if downloadedPackURL == packURL {
            downloadedPackURL = nil
            transferProgress = 0
        }
        refreshCachedPacks()
    }

    /// After a library download is saved, removes the copies it superseded so
    /// the library entry keeps one Saved Maps row (see
    /// `SupersededLibraryCopyPolicy` for what keeps a copy).
    private func retireSupersededLibraryCopies(of mapEntryID: String, keeping kept: URL) {
        guard let operations = try? deviceMapOperationStore.records() else { return }
        let usage = SupersededLibraryCopyPolicy.Usage(
            transferRunning: isDeviceTransferBusy || hasActiveBackgroundUpload,
            operationFilenames: Set(operations.filter { !$0.isTerminal }.map(\.artifactFilename)),
            pausedUploadFilenames: Set(cachedMapRecords.map(\.packURL).filter {
                isPausedMapUpload($0)
            }.map(\.lastPathComponent)),
            pendingInstallFilename: hasLocallySavedPendingMap
                ? OfflineMapJobPersistence.downloadedMapId(defaults: defaults)
                    .flatMap { try? cachedPackURL(mapId: $0) }?.lastPathComponent
                : nil,
            lastTransferFilename: defaults.string(
                forKey: OfflineMapDefaults.lastTransferArtifactFilenameKey
            ),
            lastTransferOutcome: lastTransferOutcome
        )
        let retirable = SupersededLibraryCopyPolicy.retirableCopies(
            of: mapEntryID,
            keeping: kept,
            in: cachedMapRecords,
            usage: usage
        )
        for packURL in retirable {
            // The new copy is already saved; a leftover row is the only cost.
            try? removeCachedPack(at: packURL)
        }
    }

    func displayName(forCachedPack packURL: URL) -> String {
        let metadata = SavedMapArtifactMetadataStore.load(for: packURL)
        if let displayName = packDisplayNames[packURL.lastPathComponent],
           !displayName.isEmpty,
           (metadata?.userDefinedDisplayName == true ||
               !SavedMapDisplayNamePolicy.isGeneratedGenericName(displayName)) {
            return displayName
        }
        if metadata?.userDefinedDisplayName == true,
           let displayName = metadata?.displayName,
           !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return displayName
        }
        if let displayName = SavedMapDisplayNamePolicy.preferred(metadata?.displayName) {
            return displayName
        }
        if let manifestName = manifestDisplayName(for: packURL) {
            return manifestName
        }
        if currentJob?.mapId == packURL.deletingPathExtension().lastPathComponent {
            return displayNameForCurrentJob()
        }
        return SavedMapDisplayNamePolicy.resolve(
            artifactDisplayName: nil,
            sourceRegionName: nil,
            mapID: packURL.deletingPathExtension().lastPathComponent
        )
    }

    func savedMapListItems(
        activeDeviceMap: DeviceActiveMapDescriptor?,
        deviceMapLibrary: DeviceMapLibrary? = nil,
        scope: SavedMapListScope = .savedMaps
    ) -> [SavedMapListItem] {
        var remainingRecords = cachedMapRecords
        var remainingCatalogMaps = catalogMaps
        var items: [SavedMapListItem] = []

        func takeCatalogMap(for record: SavedMapLocalRecord) -> OfflineMapCatalogMap? {
            let index = OfflineMapCatalogReconciliationPolicy.matchingMapIndex(
                catalogMapEntryID: record.catalogMapEntryID,
                localArtifactSHA256s: record.artifactSHA256s,
                catalogMaps: remainingCatalogMaps
            )
            guard let index else { return nil }
            return remainingCatalogMaps.remove(at: index)
        }

        func reconciledDisplayName(
            for record: SavedMapLocalRecord,
            catalogMap: OfflineMapCatalogMap?
        ) -> String {
            if record.hasPendingCatalogSync {
                return record.displayName
            }
            return catalogMap?.alias ?? record.displayName
        }

        if let activeDeviceMap,
           !isUnconfirmedTransferIdentity(mapID: activeDeviceMap.mapID, sessionID: activeDeviceMap.sessionID) {
            let matchingIndex = activeDeviceMap.sessionID.flatMap { sessionID in
                remainingRecords.firstIndex { record in
                    record.mapID == activeDeviceMap.mapID &&
                        record.acceptedSessionIDs.contains(sessionID)
                }
            }
            if let matchingIndex {
                let record = remainingRecords.remove(at: matchingIndex)
                let catalogMap = takeCatalogMap(for: record)
                items.append(
                    SavedMapListItem(
                        id: "local:\(record.packURL.standardizedFileURL.path)",
                        localRecord: record,
                        deviceMap: activeDeviceMap,
                        displayName: reconciledDisplayName(
                            for: record,
                            catalogMap: catalogMap
                        ),
                        catalogMap: catalogMap
                    )
                )
            } else {
                items.append(
                    SavedMapListItem(
                        id: "device:\(activeDeviceMap.mapID):\(activeDeviceMap.stableIdentity)",
                        localRecord: nil,
                        deviceMap: activeDeviceMap,
                        displayName: SavedMapDisplayNamePolicy.resolve(
                            artifactDisplayName: activeDeviceMap.displayName,
                            sourceRegionName: nil,
                            mapID: activeDeviceMap.mapID
                        ),
                        catalogMap: nil
                    )
                )
            }
        }

        items.append(contentsOf: remainingRecords.map { record in
            let catalogMap = takeCatalogMap(for: record)
            return SavedMapListItem(
                id: "local:\(record.packURL.standardizedFileURL.path)",
                localRecord: record,
                deviceMap: nil,
                displayName: reconciledDisplayName(
                    for: record,
                    catalogMap: catalogMap
                ),
                catalogMap: catalogMap
            )
        })
        items.append(contentsOf: remainingCatalogMaps.map { map in
            SavedMapListItem(
                id: "catalog:\(map.mapEntryId)",
                localRecord: nil,
                deviceMap: nil,
                displayName: map.alias,
                catalogMap: map
            )
        })
        // Reconcile exact versions, never just city names or map IDs. Include
        // retained SD-only versions even when their iPhone copy was deleted.
        if let library = deviceMapLibrary, library.known, library.isValid {
            var remainingInstalledMaps = library.maps
            for index in items.indices {
                let item = items[index]
                let artifact = item.localRecord?.primaryArtifact
                if let match = remainingInstalledMaps.firstIndex(where: { map in
                    if let active = item.deviceMap, active.sessionID == map.sessionID {
                        return active.mapID == map.mapID
                    }
                    if let local = item.localRecord, local.mapID == map.mapID,
                       local.acceptedSessionIDs.contains(map.sessionID) {
                        return true
                    }
                    return item.localRecord?.mapID == map.mapID &&
                        artifact?.manifestReceipt == map.manifestReceipt &&
                        artifact?.signedManifestReceipt == map.signedManifestReceipt
                }) {
                    items[index].installedDeviceMap = remainingInstalledMaps.remove(at: match)
                }
            }
            items.append(contentsOf: remainingInstalledMaps.map { map in
                SavedMapListItem(
                    id: "installed:\(map.sessionID)", localRecord: nil,
                    deviceMap: nil, displayName: map.name, catalogMap: nil,
                    installedDeviceMap: map
                )
            })
        }
        let channel = OfflineMapCatalogConfig.channel(
            generationServerURLString: serverURLString
        )
        return items.filter { scope.includes($0.catalogMap, channel: channel) }
    }

    func savedMapSectionSnapshot(
        activeDeviceMap: DeviceActiveMapDescriptor?,
        deviceMapLibrary: DeviceMapLibrary?,
        deviceStreamTrust: [String]?,
        scope: SavedMapListScope = .savedMaps
    ) -> SavedMapSectionSnapshot {
        let confirmedActiveMap = activeDeviceMap.flatMap { descriptor in
            isUnconfirmedTransferIdentity(mapID: descriptor.mapID, sessionID: descriptor.sessionID)
                ? nil : descriptor
        }
        let serverChannel = OfflineMapCatalogConfig.channel(
            generationServerURLString: serverURLString
        )
        let key = SavedMapSectionSnapshotKey(
            cachedMapRecordsRevision: cachedMapRecordsRevision,
            catalogMapsRevision: catalogMapsRevision,
            activeDeviceMap: confirmedActiveMap,
            deviceMapLibrary: deviceMapLibrary,
            deviceStreamTrust: deviceStreamTrust,
            serverChannel: serverChannel
        )
        if let cached = savedMapSectionSnapshots[scope], cached.key == key {
            return cached.snapshot
        }
        let items = savedMapListItems(
            activeDeviceMap: confirmedActiveMap,
            deviceMapLibrary: deviceMapLibrary,
            scope: scope
        )
        let rows = items.map { item -> SavedMapRowSnapshot in
            let installedDeviceMap = item.installedDeviceMap ?? item.localRecord.flatMap {
                self.installedDeviceMap(for: $0, library: deviceMapLibrary)
            }
            let availability = item.catalogMap.map { catalogAvailability(for: $0) }
            let needsRefresh = catalogArtifactNeedsRefresh(
                for: item,
                deviceStreamTrust: deviceStreamTrust
            )
            let previewKey: String?
#if canImport(UIKit)
            previewKey = previewCacheKey(for: item)
#else
            previewKey = nil
#endif
            return SavedMapRowSnapshot(
                item: item,
                installedDeviceMap: installedDeviceMap,
                hasContours: item.localRecord?.hasContours == true,
                catalogCanDownload: availability?.canDownload == true,
                catalogStatusText: availability?.statusText,
                catalogArtifactNeedsRefresh: needsRefresh,
                previewCacheKey: previewKey
            )
        }
        let snapshot = SavedMapSectionSnapshot(rows: rows)
        savedMapSectionSnapshots[scope] = (key, snapshot)
        return snapshot
    }

#if canImport(UIKit)
    func updateDeviceMapLibrary(_ library: DeviceMapLibrary?) {
        // Keep preview work alive while a new connection-scoped snapshot pages.
        // A nil library still invalidates every SD-only preview on disconnect.
        if let library, !library.known && library.busy { return }
        let previous = currentInstalledDeviceMaps
        currentInstalledDeviceMaps = library.flatMap {
            $0.known && $0.isValid ? $0.maps : nil
        } ?? []
        for map in previous where !currentInstalledDeviceMaps.contains(map) {
            guard let descriptor = map.previewDescriptor,
                  !isDevicePreviewCurrent(descriptor) else { continue }
            invalidateDevicePreview(descriptor)
        }
    }

    private func isDevicePreviewCurrent(_ descriptor: DeviceActiveMapDescriptor) -> Bool {
        descriptor == currentActiveDeviceMap ||
            currentInstalledDeviceMaps.contains { $0.previewDescriptor == descriptor }
    }

    private func invalidateDevicePreview(_ descriptor: DeviceActiveMapDescriptor) {
        let key = devicePreviewCacheKey(for: descriptor)
        previewLoadRegistry.invalidate(key)
        previewLoadTasks.removeValue(forKey: key)?.cancel()
        packPreviewImages.removeValue(forKey: key)
        unavailablePackPreviews.remove(key)
        detailPreviewLoadRegistry.invalidate(key)
        removeDetailPreviewImage(forKey: key)
        detailPreviewLoadingKeys.remove(key)
        unavailableDetailPreviews.remove(key)
    }

    func updateActiveDeviceMap(_ descriptor: DeviceActiveMapDescriptor?) {
        guard descriptor != currentActiveDeviceMap else { return }
        let previous = currentActiveDeviceMap
        currentActiveDeviceMap = descriptor
        if let previous, !isDevicePreviewCurrent(previous) {
            invalidateDevicePreview(previous)
        }
    }

    func previewImage(forCacheKey key: String) -> UIImage? {
        packPreviewImages[key]
    }

    func previewImage(for item: SavedMapListItem) -> UIImage? {
        guard let key = previewCacheKey(for: item) else { return nil }
        return packPreviewImages[key]
    }

    private func previewCacheKey(for item: SavedMapListItem) -> String? {
        if let packURL = item.packURL {
            return previewCacheKey(for: packURL)
        }
        guard let descriptor = item.previewDeviceMap else { return nil }
        return devicePreviewCacheKey(for: descriptor)
    }

    func loadPreviewIfNeeded(for item: SavedMapListItem) {
        if let packURL = item.packURL {
            loadPreviewIfNeeded(forCachedPack: packURL)
            return
        }
        guard let descriptor = item.previewDeviceMap else { return }
        loadDevicePreviewIfNeeded(for: descriptor)
    }

    func detailPreviewImage(for item: SavedMapListItem) -> UIImage? {
        guard let key = detailPreviewCacheKey(for: item),
              let image = detailPreviewImages[key] else {
            return nil
        }
        recordDetailPreviewAccess(forKey: key)
        return image
    }

    func isDetailPreviewLoading(for item: SavedMapListItem) -> Bool {
        guard let key = detailPreviewCacheKey(for: item) else { return false }
        return detailPreviewLoadingKeys.contains(key)
    }

    func loadDetailPreviewIfNeeded(for item: SavedMapListItem) async {
        guard let key = detailPreviewCacheKey(for: item),
              detailPreviewImages[key] == nil,
              !unavailableDetailPreviews.contains(key) else {
            return
        }
        let token = detailPreviewLoadRegistry.begin(for: key)
        detailPreviewLoadingKeys.insert(key)
        defer {
            if detailPreviewLoadRegistry.finishIfCurrent(token, for: key) {
                detailPreviewLoadingKeys.remove(key)
            }
        }

        let storedData: Data?
        let bounds: OfflineMapPreviewBounds?
        let storedFileExists: Bool
        let cacheRoot: URL?
        if let packURL = item.packURL {
            let loaded = await Task.detached(priority: .utility) {
                let storedURL = SavedMapDetailPreviewStore.imageURL(for: packURL)
                return (
                    SavedMapDetailPreviewStore.imageData(for: packURL),
                    OfflineMapPackPreviewReader.content(for: packURL)?.bounds,
                    FileManager.default.fileExists(atPath: storedURL.path)
                )
            }.value
            storedData = loaded.0
            bounds = loaded.1
            storedFileExists = loaded.2
            cacheRoot = nil
        } else if let descriptor = item.previewDeviceMap,
                  let root = try? cachedPackDirectory() {
            let loaded = await Task.detached(priority: .utility) {
                let storedURL = DeviceMapDetailPreviewStore.imageURL(
                    for: descriptor,
                    in: root
                )
                return (
                    DeviceMapDetailPreviewStore.imageData(
                        for: descriptor,
                        in: root
                    ),
                    FileManager.default.fileExists(atPath: storedURL.path)
                )
            }.value
            storedData = loaded.0
            bounds = descriptor.bounds
            storedFileExists = loaded.1
            cacheRoot = root
        } else {
            unavailableDetailPreviews.insert(key)
            return
        }

        guard detailPreviewLoadRegistry.isCurrent(token, for: key),
              !Task.isCancelled,
              isDetailPreviewTargetCurrent(item, key: key) else {
            return
        }
        if let image = usableDetailPreviewImage(from: storedData) {
            cacheDetailPreviewImage(image, forKey: key)
            return
        }
        if storedFileExists {
            if let packURL = item.packURL {
                try? SavedMapDetailPreviewStore.delete(for: packURL)
            } else if let descriptor = item.previewDeviceMap, let cacheRoot {
                try? DeviceMapDetailPreviewStore.delete(
                    for: descriptor,
                    in: cacheRoot
                )
            }
        }
        guard let bounds else {
            unavailableDetailPreviews.insert(key)
            return
        }

        let generatedData: Data?
        do {
            generatedData = try await detailMapSnapshot(bounds)
        } catch is CancellationError {
            return
        } catch {
            generatedData = nil
        }
        guard detailPreviewLoadRegistry.isCurrent(token, for: key),
              !Task.isCancelled,
              isDetailPreviewTargetCurrent(item, key: key),
              let generatedData,
              let image = usableDetailPreviewImage(from: generatedData) else {
            return
        }
        if let packURL = item.packURL {
            try? SavedMapDetailPreviewStore.save(generatedData, for: packURL)
        } else if let descriptor = item.previewDeviceMap, let cacheRoot {
            try? DeviceMapDetailPreviewStore.save(
                generatedData,
                for: descriptor,
                in: cacheRoot
            )
        }
        cacheDetailPreviewImage(image, forKey: key)
    }

    func previewImage(forCachedPack packURL: URL) -> UIImage? {
        packPreviewImages[previewCacheKey(for: packURL)]
    }

    func loadPreviewIfNeeded(forCachedPack packURL: URL) {
        let key = previewCacheKey(for: packURL)
        guard packPreviewImages[key] == nil,
              !unavailablePackPreviews.contains(key),
              previewLoadTasks[key] == nil else {
            return
        }
        let token = previewLoadRegistry.begin(for: key)
        let previewLoad = self.previewLoad
        previewLoadTasks[key] = Task { [weak self] in
            let loaded = await previewLoad(packURL)
            guard let self else { return }
            if let image = self.usableSnapshotImage(from: loaded.snapshotData) {
                guard self.previewLoadRegistry.finishIfCurrent(token, for: key) else {
                    return
                }
                self.previewLoadTasks.removeValue(forKey: key)
                guard !Task.isCancelled,
                      self.cachedPackURLs.contains(where: {
                          self.previewCacheKey(for: $0) == key
                      }) else {
                    return
                }
                self.packPreviewImages[key] = image
                return
            }
            guard self.previewLoadRegistry.isCurrent(token, for: key),
                  !Task.isCancelled,
                  self.cachedPackURLs.contains(where: {
                      self.previewCacheKey(for: $0) == key
                  }) else {
                return
            }
            if loaded.snapshotData != nil {
                try? SavedMapSnapshotPreviewStore.delete(for: packURL)
            }
            var publishedFallback = false
            if let image = self.usablePreviewImage(from: loaded.packContent?.imageData) {
                self.packPreviewImages[key] = image
                publishedFallback = true
            } else if let bounds = loaded.packContent?.bounds {
                self.packPreviewImages[key] = OfflineMapFallbackPreviewRenderer.image(
                    for: bounds
                )
                publishedFallback = true
            }

            guard let bounds = loaded.packContent?.bounds else {
                guard self.previewLoadRegistry.finishIfCurrent(token, for: key) else {
                    return
                }
                self.previewLoadTasks.removeValue(forKey: key)
                if !publishedFallback {
                    self.unavailablePackPreviews.insert(key)
                }
                return
            }

            let generatedSnapshotData: Data?
            do {
                generatedSnapshotData = try await self.mapSnapshot(bounds)
            } catch is CancellationError {
                if self.previewLoadRegistry.finishIfCurrent(token, for: key) {
                    self.previewLoadTasks.removeValue(forKey: key)
                }
                return
            } catch {
                generatedSnapshotData = nil
            }

            guard self.previewLoadRegistry.finishIfCurrent(
                token,
                for: key
            ) else { return }
            self.previewLoadTasks.removeValue(forKey: key)
            guard !Task.isCancelled,
                  self.cachedPackURLs.contains(where: {
                      self.previewCacheKey(for: $0) == key
                  }) else {
                return
            }
            if let image = self.usableSnapshotImage(from: generatedSnapshotData),
               let generatedSnapshotData {
                try? SavedMapSnapshotPreviewStore.save(
                    generatedSnapshotData,
                    for: packURL
                )
                self.packPreviewImages[key] = image
                return
            }
            if !publishedFallback {
                self.unavailablePackPreviews.insert(key)
            }
        }
    }

    private func usablePreviewImage(from data: Data?) -> UIImage? {
        guard let data,
              let image = UIImage(data: data),
              image.size.width > 0,
              image.size.height > 0,
              image.size.width <= 512,
              image.size.height <= 512 else {
            return nil
        }
        return image
    }

    private func usableSnapshotImage(from data: Data?) -> UIImage? {
        guard let image = usablePreviewImage(from: data),
              OfflineMapSnapshotPreviewRenderer.hasMeaningfulVisualVariation(image) else {
            return nil
        }
        return image
    }

    private func usableDetailPreviewImage(from data: Data?) -> UIImage? {
        guard let data,
              SavedMapDetailPreviewStore.isValidPNG(data),
              let image = UIImage(data: data),
              OfflineMapSnapshotPreviewRenderer.hasMeaningfulVisualVariation(image) else {
            return nil
        }
        return image
    }

    private func cacheDetailPreviewImage(_ image: UIImage, forKey key: String) {
        detailPreviewImages[key] = image
        recordDetailPreviewAccess(forKey: key)
        while detailPreviewAccessOrder.count > Self.maximumInMemoryDetailPreviewCount {
            let evictedKey = detailPreviewAccessOrder.removeFirst()
            detailPreviewImages.removeValue(forKey: evictedKey)
        }
    }

    private func recordDetailPreviewAccess(forKey key: String) {
        detailPreviewAccessOrder.removeAll { $0 == key }
        detailPreviewAccessOrder.append(key)
    }

    private func removeDetailPreviewImage(forKey key: String) {
        detailPreviewImages.removeValue(forKey: key)
        detailPreviewAccessOrder.removeAll { $0 == key }
    }

    private func detailPreviewCacheKey(for item: SavedMapListItem) -> String? {
        if let packURL = item.packURL {
            return previewCacheKey(for: packURL)
        }
        guard let descriptor = item.previewDeviceMap else { return nil }
        return devicePreviewCacheKey(for: descriptor)
    }

    private func isDetailPreviewTargetCurrent(
        _ item: SavedMapListItem,
        key: String
    ) -> Bool {
        if item.packURL != nil {
            return cachedPackURLs.contains { previewCacheKey(for: $0) == key }
        }
        return item.previewDeviceMap.map(isDevicePreviewCurrent) ?? false
    }

    private func loadDevicePreviewIfNeeded(
        for descriptor: DeviceActiveMapDescriptor
    ) {
        guard isDevicePreviewCurrent(descriptor) else { return }
        let key = devicePreviewCacheKey(for: descriptor)
        guard packPreviewImages[key] == nil,
              !unavailablePackPreviews.contains(key),
              previewLoadTasks[key] == nil else {
            return
        }
        if let bounds = descriptor.bounds {
            packPreviewImages[key] = OfflineMapFallbackPreviewRenderer.image(
                for: bounds
            )
        }
        guard let cacheRoot = try? cachedPackDirectory() else {
            unavailablePackPreviews.insert(key)
            return
        }
        let token = previewLoadRegistry.begin(for: key)
        previewLoadTasks[key] = Task { [weak self] in
            let storedData = await Task.detached(priority: .utility) {
                DeviceMapSnapshotPreviewStore.imageData(
                    for: descriptor,
                    in: cacheRoot
                )
            }.value
            guard let self,
                  self.previewLoadRegistry.isCurrent(token, for: key),
                  !Task.isCancelled,
                  self.isDevicePreviewCurrent(descriptor) else {
                return
            }
            if let storedImage = self.usableSnapshotImage(from: storedData) {
                _ = self.previewLoadRegistry.finishIfCurrent(token, for: key)
                self.previewLoadTasks.removeValue(forKey: key)
                self.packPreviewImages[key] = storedImage
                return
            }
            guard let bounds = descriptor.bounds else {
                _ = self.previewLoadRegistry.finishIfCurrent(token, for: key)
                self.previewLoadTasks.removeValue(forKey: key)
                self.unavailablePackPreviews.insert(key)
                return
            }

            let generatedData: Data?
            do {
                generatedData = try await self.mapSnapshot(bounds)
            } catch is CancellationError {
                if self.previewLoadRegistry.finishIfCurrent(token, for: key) {
                    self.previewLoadTasks.removeValue(forKey: key)
                }
                return
            } catch {
                generatedData = nil
            }
            guard self.previewLoadRegistry.finishIfCurrent(token, for: key) else {
                return
            }
            self.previewLoadTasks.removeValue(forKey: key)
            guard !Task.isCancelled,
                  self.isDevicePreviewCurrent(descriptor) else {
                return
            }
            if let generatedData,
               let image = self.usableSnapshotImage(from: generatedData) {
                try? DeviceMapSnapshotPreviewStore.save(
                    generatedData,
                    for: descriptor,
                    in: cacheRoot
                )
                self.packPreviewImages[key] = image
            }
        }
    }
#endif

    @discardableResult
    func renameCachedPack(at packURL: URL, to proposedName: String) -> String {
        let displayName = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !displayName.isEmpty else {
            return self.displayName(forCachedPack: packURL)
        }
        packDisplayNames[packURL.lastPathComponent] = displayName
        var catalogTarget: (String, Int)?
        if var metadata = SavedMapArtifactMetadataStore.load(for: packURL) {
            metadata.displayName = displayName
            metadata.userDefinedDisplayName = true
            if let mapEntryID = metadata.catalogMapEntryID,
               let revision = metadata.catalogAliasRevision {
                catalogTarget = (mapEntryID, revision)
                metadata.catalogSyncState = "pending"
            }
            try? SavedMapArtifactMetadataStore.save(metadata, for: packURL)
        }
        persistPackDisplayNames()
        syncSavedMapInventory(packURL)
        refreshCachedPacks()
        if let catalogTarget {
            updateCatalogAlias(
                mapEntryID: catalogTarget.0,
                alias: displayName,
                expectedRevision: catalogTarget.1,
                packURL: packURL
            )
        }
        return displayName
    }

    @discardableResult
    func renameCatalogMap(
        _ map: OfflineMapCatalogMap,
        to proposedName: String
    ) -> String {
        guard let alias = OfflineMapCatalogAliasPolicy.normalizedAlias(
            proposedName
        ) else {
            return map.alias
        }
        if pendingCatalogAliases[map.mapEntryId] == nil,
           alias == map.alias {
            return alias
        }
        let pendingToken = setPendingCatalogAlias(
            OfflineMapCatalogPendingAlias(
                mapEntryID: map.mapEntryId,
                alias: alias,
                expectedRevision: map.aliasRevision,
                state: .pending
            )
        )
        if let index = catalogMaps.firstIndex(where: {
            $0.mapEntryId == map.mapEntryId
        }) {
            catalogMaps[index].alias = alias
        }
        updateCatalogAlias(
            mapEntryID: map.mapEntryId,
            alias: alias,
            expectedRevision: map.aliasRevision,
            packURL: nil,
            pendingToken: pendingToken
        )
        return alias
    }

    private func updateCatalogAlias(
        mapEntryID: String,
        alias: String,
        expectedRevision: Int,
        packURL: URL?,
        pendingToken: UUID? = nil
    ) {
        Task { [weak self] in
            guard let self,
                  let client = self.catalogClient else { return }
            do {
                guard let credential = try await self.ensureCatalogCredential() else { return }
                let updated = try await client.updateAlias(
                    mapEntryId: mapEntryID,
                    alias: alias,
                    expectedRevision: expectedRevision,
                    credential: credential.credential
                )
                var visibleMap = updated
                let requestOwnsPendingAlias =
                    OfflineMapCatalogPendingAliasPolicy.belongsToRequestSnapshot(
                        currentToken: self.pendingCatalogAliasTokens[mapEntryID],
                        requestStartToken: pendingToken
                    )
                if packURL == nil,
                   !requestOwnsPendingAlias,
                   let newerPending = self.pendingCatalogAliases[mapEntryID] {
                    visibleMap.alias = newerPending.alias
                }
                if let index = self.catalogMaps.firstIndex(where: {
                    $0.mapEntryId == mapEntryID
                }) {
                    self.catalogMaps[index] = visibleMap
                } else {
                    self.catalogMaps.append(visibleMap)
                }
                if packURL == nil, requestOwnsPendingAlias {
                    self.removePendingCatalogAlias(mapEntryID: mapEntryID)
                }
                if let packURL,
                   var metadata = SavedMapArtifactMetadataStore.load(for: packURL) {
                    metadata.catalogAliasRevision = updated.aliasRevision
                    metadata.catalogSyncState = "synced"
                    try? SavedMapArtifactMetadataStore.save(metadata, for: packURL)
                }
                self.refreshCachedPacks()
            } catch {
                if packURL == nil,
                   case OfflineMapCatalogError.serverStatus(409, _) = error,
                   OfflineMapCatalogPendingAliasPolicy.belongsToRequestSnapshot(
                    currentToken: self.pendingCatalogAliasTokens[mapEntryID],
                    requestStartToken: pendingToken
                   ),
                   var pending = self.pendingCatalogAliases[mapEntryID],
                   pending.alias == alias,
                   pending.expectedRevision == expectedRevision {
                    pending.state = .conflict
                    self.setPendingCatalogAlias(pending)
                    self.syncCatalogLibraryIfNeeded()
                }
                // A catalog-only alias remains durable and visible. Transient
                // failures retry on the next library refresh; conflicts wait
                // for an explicit rename against the refreshed revision.
            }
        }
    }

    func catalogAliasStatus(for mapEntryID: String) -> String? {
        guard let pending = pendingCatalogAliases[mapEntryID] else { return nil }
        switch pending.state {
        case .pending:
            return String(localized: "Name change pending; retries automatically")
        case .conflict:
            return String(localized: "Name changed in another app; rename again to apply this name")
        }
    }

    @discardableResult
    private func setPendingCatalogAlias(
        _ pending: OfflineMapCatalogPendingAlias
    ) -> UUID {
        let token = UUID()
        pendingCatalogAliases[pending.mapEntryID] = pending
        pendingCatalogAliasTokens[pending.mapEntryID] = token
        catalogPendingAliasStore.save(pendingCatalogAliases)
        return token
    }

    private func removePendingCatalogAlias(mapEntryID: String) {
        pendingCatalogAliases.removeValue(forKey: mapEntryID)
        pendingCatalogAliasTokens.removeValue(forKey: mapEntryID)
        catalogPendingAliasStore.save(pendingCatalogAliases)
    }

    func catalogAvailability(
        for map: OfflineMapCatalogMap
    ) -> OfflineMapCatalogAvailability {
        OfflineMapCatalogAvailabilityPolicy.availability(
            for: map,
            channel: OfflineMapCatalogConfig.channel(
                generationServerURLString: serverURLString
            ),
            trustStore: mapStreamTrustStore
        )
    }

    /// `deviceStreamTrust` is the connected bike's reported signer list, so a
    /// saved copy that bike cannot install is offered as an update. Without a
    /// report, the copy is judged for the bike it was chosen for.
    func catalogArtifactNeedsRefresh(
        for item: SavedMapListItem,
        deviceStreamTrust: [String]?
    ) -> Bool {
        guard let record = item.localRecord,
              let map = item.catalogMap else {
            return false
        }
        return OfflineMapCatalogAvailabilityPolicy.localArtifactNeedsRefresh(
            localArtifactSHA256s: record.artifactSHA256s,
            localPrimaryArtifact: record.primaryArtifact,
            map: map,
            channel: OfflineMapCatalogConfig.channel(
                generationServerURLString: serverURLString
            ),
            trustStore: catalogSelectionTrustStore(
                for: map,
                deviceStreamTrust: deviceStreamTrust ?? record.catalogDeviceStreamTrust
            )
        )
    }

    private func catalogSelectionTrustStore(
        for map: OfflineMapCatalogMap,
        deviceStreamTrust: [String]?
    ) -> BikeMapStreamTrustStore {
        OfflineMapCatalogAvailabilityPolicy.selectionTrustStore(
            for: map,
            channel: OfflineMapCatalogConfig.channel(
                generationServerURLString: serverURLString
            ),
            trustStore: mapStreamTrustStore,
            deviceStreamTrust: deviceStreamTrust
        )
    }

    func catalogAvailability(
        for preview: OfflineMapSharePreview
    ) -> OfflineMapCatalogAvailability {
        OfflineMapCatalogAvailabilityPolicy.availability(
            for: preview,
            channel: OfflineMapCatalogConfig.channel(
                generationServerURLString: serverURLString
            )
        )
    }

    private func upsertCatalogMap(_ map: OfflineMapCatalogMap) {
        if let index = catalogMaps.firstIndex(where: {
            $0.mapEntryId == map.mapEntryId
        }) {
            catalogMaps[index] = map
        } else {
            catalogMaps.append(map)
        }
    }

    func createShare(for item: SavedMapListItem) {
        guard let mapEntryID = item.catalogMap?.mapEntryId ?? item.localRecord.flatMap({ record in
            SavedMapArtifactMetadataStore.load(for: record.packURL)?.catalogMapEntryID
        }) else {
            errorMessage = String(localized: "This map is still syncing to the shared library.")
            syncDownloadedMapInventoryIfNeeded()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await self.runBusy {
                guard let client = self.catalogClient,
                      let credential = try await self.ensureCatalogCredential() else {
                    throw OfflineMapCatalogError.invalidConfiguration
                }
                let share = try await client.createShare(
                    mapEntryId: mapEntryID,
                    credential: credential.credential
                )
                self.createdShareURL = share.url
                if let shares = try? await client.shares(
                    credential: credential.credential
                ) {
                    self.catalogShares = shares
                }
                self.statusMessage = String(localized: "share link ready")
            }
        }
    }

    func removeCatalogMapFromLibrary(_ map: OfflineMapCatalogMap) {
        Task { [weak self] in
            guard let self else { return }
            await self.runBusy {
                guard let client = self.catalogClient,
                      let credential = try await self.ensureCatalogCredential() else {
                    throw OfflineMapCatalogError.invalidConfiguration
                }
                try await client.removeMapFromLibrary(
                    mapEntryId: map.mapEntryId,
                    credential: credential.credential
                )
                self.removePendingCatalogAlias(mapEntryID: map.mapEntryId)
                self.catalogMaps.removeAll { $0.mapEntryId == map.mapEntryId }
                self.refreshCachedPacks()
                self.catalogMaps = try await client.maps(
                    credential: credential.credential
                )
                self.catalogShares = try await client.shares(
                    credential: credential.credential
                )
                self.refreshCachedPacks()
                self.statusMessage = String(localized: "removed from map library")
            }
        }
    }

    func refreshCatalogShares() {
        Task { [weak self] in
            guard let self else { return }
            await self.runBusy {
                guard let client = self.catalogClient,
                      let credential = try await self.ensureCatalogCredential() else {
                    throw OfflineMapCatalogError.invalidConfiguration
                }
                self.catalogShares = try await client.shares(
                    credential: credential.credential
                )
            }
        }
    }

    func revokeCatalogShare(_ share: OfflineMapCatalogShare) {
        Task { [weak self] in
            guard let self else { return }
            await self.runBusy {
                guard let client = self.catalogClient,
                      let credential = try await self.ensureCatalogCredential() else {
                    throw OfflineMapCatalogError.invalidConfiguration
                }
                try await client.revokeShare(
                    shareId: share.shareId,
                    credential: credential.credential
                )
                self.catalogShares = try await client.shares(
                    credential: credential.credential
                )
                self.statusMessage = String(localized: "share link revoked")
            }
        }
    }

    func createLibraryLinkCode() {
        Task { [weak self] in
            guard let self else { return }
            await self.runBusy {
                guard let client = self.catalogClient,
                      let credential = try await self.ensureCatalogCredential() else {
                    throw OfflineMapCatalogError.invalidConfiguration
                }
                self.libraryLinkCode = try await client.createLinkCode(
                    credential: credential.credential
                )
                self.statusMessage = String(localized: "one-time link code ready")
            }
        }
    }

    func clearLibraryLinkCode() {
        libraryLinkCode = nil
    }

    func claimLibraryLinkCode(_ code: String) {
        Task { [weak self] in
            guard let self else { return }
            await self.runBusy {
                guard let client = self.catalogClient,
                      let current = try await self.ensureCatalogCredential() else {
                    throw OfflineMapCatalogError.invalidConfiguration
                }
                let linked = try await client.claimLinkCode(
                    code,
                    credential: current.credential
                )
                try self.catalogCredentialStore.save(linked)
                self.libraryLinkCode = nil
                self.catalogMaps = try await client.maps(
                    credential: linked.credential
                )
                self.catalogShares = try await client.shares(
                    credential: linked.credential
                )
                self.refreshCachedPacks()
                self.statusMessage = String(localized: "map libraries linked")
            }
        }
    }

    func clearCreatedShareURL() {
        createdShareURL = nil
    }

    func handleShareURL(_ url: URL) {
        guard let token = OfflineMapShareLink.token(
            from: url,
            catalogHost: catalogHost
        ) else {
            errorMessage = String(localized: "That is not a valid Bicino map share link.")
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await self.runBusy {
                guard let client = self.catalogClient else {
                    throw OfflineMapCatalogError.invalidConfiguration
                }
                let preview = try await client.previewShare(token: token)
                self.pendingShareToken = token
                self.pendingSharePreview = preview
                self.statusMessage = String(localized: "shared map preview ready")
            }
        }
    }

    func dismissPendingShare() {
        pendingShareToken = nil
        pendingSharePreview = nil
    }

    func claimPendingShare(deviceStreamTrust: [String]?) {
        guard let token = pendingShareToken,
              let preview = pendingSharePreview else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.runBusy {
                guard let client = self.catalogClient,
                      let credential = try await self.ensureCatalogCredential() else {
                    throw OfflineMapCatalogError.invalidConfiguration
                }
                let map = try await client.claimShare(
                    token: token,
                    credential: credential.credential
                )
                self.upsertCatalogMap(map)
                self.refreshCachedPacks()
                self.pendingShareToken = nil
                self.pendingSharePreview = nil
                let availability = self.catalogAvailability(for: map)
                guard availability.canDownload else {
                    self.statusMessage = availability.postClaimStatusMessage
                    return
                }
                try await self.downloadCatalogMap(
                    map,
                    sourceShareID: preview.shareId,
                    deviceStreamTrust: deviceStreamTrust,
                    client: client,
                    credential: credential
                )
            }
        }
    }

    /// Downloads the copy the connected bike can install when the library has
    /// one; `deviceStreamTrust` is that bike's reported signer list.
    func downloadCatalogMap(
        _ map: OfflineMapCatalogMap,
        deviceStreamTrust: [String]?
    ) {
        let availability = catalogAvailability(for: map)
        guard availability.canDownload else {
            statusMessage = availability.statusText ?? String(localized: "shared map is unavailable")
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await self.runBusy {
                guard let client = self.catalogClient,
                      let credential = try await self.ensureCatalogCredential() else {
                    throw OfflineMapCatalogError.invalidConfiguration
                }
                try await self.downloadCatalogMap(
                    map,
                    sourceShareID: nil,
                    deviceStreamTrust: deviceStreamTrust,
                    client: client,
                    credential: credential
                )
            }
        }
    }

    private func downloadCatalogMap(
        _ map: OfflineMapCatalogMap,
        sourceShareID: String?,
        deviceStreamTrust: [String]?,
        client: OfflineMapCatalogClient,
        credential: OfflineMapCatalogCredential
    ) async throws {
        guard catalogAvailability(for: map).canDownload else {
            throw OfflineMapCatalogError.missingCompatibleArtifact
        }
        // Without a report, an update keeps choosing for the bike that the
        // saved copy was chosen for.
        let deviceStreamTrust = deviceStreamTrust ?? (try? cachedCatalogPackURL(
            mapEntryID: map.mapEntryId,
            fileExtension: "bmap"
        )).flatMap(SavedMapArtifactMetadataStore.load(for:))?.catalogDeviceStreamTrust
        let selectionTrustStore = catalogSelectionTrustStore(
            for: map,
            deviceStreamTrust: deviceStreamTrust
        )
        let grant = try await client.downloadGrant(
            mapEntryId: map.mapEntryId,
            channel: OfflineMapCatalogConfig.channel(
                generationServerURLString: serverURLString
            ),
            trustStore: selectionTrustStore,
            appIdentity: catalogAppIdentity,
            credential: credential.credential
        )
        let artifact = grant.artifact.platformArtifact
        guard artifact.isBikeMapStream,
              let keyID = grant.artifact.signatureKeyId,
              let keySHA256 = grant.artifact.signatureKeySha256,
              selectionTrustStore.capability(for: keyID) == "\(keyID)=\(keySHA256)",
              OfflineMapReaderCompatibilityPolicy.isCompatible(
                artifact: grant.artifact,
                map: map
              ) else {
            throw OfflineMapCatalogError.missingCompatibleArtifact
        }
        let requiresCompanion = OfflineMapTopographyCompanionPolicy
            .requiresCompanion(features: map.features)
        if requiresCompanion {
            guard let expectedCompanion = OfflineMapTopographyCompanionPolicy
                    .compatibleCompanion(
                        for: map,
                        deliveryTier: grant.artifact.deliveryTier
                    ),
                  let grantedCompanion = grant.companion?.artifact,
                  grantedCompanion.artifactId == expectedCompanion.artifactId,
                  grantedCompanion.platformArtifact ==
                    expectedCompanion.platformArtifact,
                  grantedCompanion.deliveryTier ==
                    expectedCompanion.deliveryTier else {
                throw OfflineMapTopographyCompanionError.missing
            }
        } else if grant.companion != nil {
            throw OfflineMapTopographyCompanionError.undeclared
        }
        downloadURL = grant.downloadURL
        statusMessage = String(localized: "downloading shared map")
        downloadProgress = 0
        downloadByteProgress = nil
        guard let catalogHost = client.downloadHost(for: grant.downloadURL),
              let r2DownloadHost = OfflineMapCatalogConfig.r2DownloadHost else {
            throw OfflineMapCatalogError.invalidConfiguration
        }
        let constraints = try OfflineMapDownloadConstraints.catalogArtifact(
            artifact,
            catalogHost: catalogHost,
            r2DownloadHost: r2DownloadHost
        )
        let temporaryURL: URL
        do {
            temporaryURL = try await watchedPackDownload(
                grant.downloadURL,
                constraints,
                { [weak self] progress in self?.downloadProgress = progress },
                { [weak self] byteProgress in self?.downloadByteProgress = byteProgress }
            )
        } catch {
            await client.recordConnectionFailure(error, requestURL: grant.downloadURL)
            throw error
        }
        let verifiedReaderRequirements: OfflineMapReaderRequirements
        var verifiedTopography: VerifiedBikeMapTopography?
        var topographyDownload: (
            temporaryURL: URL,
            association: SavedTopographyCompanionAssociation
        )?
        do {
            let trustStore = mapStreamTrustStore
            let mapID = map.mapId
            let verified = try await Task.detached(priority: .userInitiated) {
                try BikeMapStreamArtifactValidator.validate(
                    url: temporaryURL,
                    artifact: artifact,
                    expectedMapID: mapID,
                    trustStore: trustStore,
                    readerRequirements: grant.artifact.readerRequirements
                )
            }.value
            guard let requirements = verified.readerRequirements else {
                throw OfflineMapCatalogError.missingCompatibleArtifact
            }
            verifiedReaderRequirements = requirements
            verifiedTopography = verified.topography
            // Reader requirements already equal the signed manifest's
            // features; the signed contours layer must agree with the grant.
            guard (verified.topography != nil) == requiresCompanion else {
                throw OfflineMapTopographyCompanionError.mismatched
            }
            if let companionGrant = grant.companion,
               let signedTopography = verified.topography,
               let contentReceipt = map.contentReceipt {
                let companion = companionGrant.artifact.platformArtifact
                try OfflineMapTopographyCompanionPolicy.validate(
                    companion,
                    mapID: map.mapId,
                    mapContentReceipt: contentReceipt,
                    signedTopography: signedTopography
                )
                topographyDownload = try await
                    downloadAndValidateTopographyCompanion(
                        from: companionGrant.downloadURL,
                        artifact: companion,
                        associationID: map.mapEntryId,
                        mapID: map.mapId,
                        streamArtifactSHA256: artifact.sha256,
                        allowedDownloadHosts: [
                            catalogHost.lowercased(),
                            r2DownloadHost.lowercased(),
                        ]
                    )
            } else if requiresCompanion {
                throw OfflineMapTopographyCompanionError.missing
            }
        } catch {
            if let companionURL = grant.companion?.downloadURL {
                await client.recordConnectionFailure(error, requestURL: companionURL)
            }
            try? FileManager.default.removeItem(at: temporaryURL)
            downloadURL = nil
            throw error
        }
        let destination = try cachedCatalogPackURL(
            mapEntryID: map.mapEntryId,
            fileExtension: "bmap"
        )
        let obsoleteDestination = try cachedCatalogPackURL(
            mapEntryID: map.mapEntryId,
            fileExtension: "zip"
        )
        let metadata = SavedMapArtifactMetadata(
            schemaVersion: SavedMapArtifactMetadata.currentSchemaVersion,
            mapID: map.mapId,
            displayName: map.alias,
            localArtifactFilename: destination.lastPathComponent,
            streamFormatVersion: 1,
            rendererFormatVersion: map.rendererFormatVersion,
            jobID: nil,
            serverURLString: nil,
            clientInstallationID: nil,
            primaryArtifact: artifact,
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
            expectedActiveMapID: map.mapId,
            expectedActiveSessionID: nil,
            lastTransferOutcome: nil,
            userDefinedDisplayName: map.aliasSource == "user",
            downloadReceiptID: nil,
            catalogMapEntryID: map.mapEntryId,
            catalogLibraryID: credential.libraryId,
            originChannel: map.originChannel,
            catalogAliasRevision: map.aliasRevision,
            sourceShareID: sourceShareID,
            catalogSyncState: "synced",
            readerRequirements: verifiedReaderRequirements,
            catalogContentReceipt: map.contentReceipt,
            topography: verifiedTopography,
            topographyCompanion: topographyDownload?.association.receipt,
            catalogDeviceStreamTrust: deviceStreamTrust
        )
        try saveDownloadedMap(
            at: temporaryURL,
            destination: destination,
            metadata: metadata,
            mapID: map.mapId,
            fileExtension: "bmap",
            obsoleteDestination: obsoleteDestination,
            topography: topographyDownload
        )
        upsertCatalogMap(map)
        packDisplayNames[destination.lastPathComponent] = map.alias
        persistPackDisplayNames()
        downloadedPackURL = destination
        refreshCachedPacks()
        retireSupersededLibraryCopies(of: map.mapEntryId, keeping: destination)
#if canImport(UIKit)
        loadPreviewIfNeeded(forCachedPack: destination)
#endif
        downloadProgress = 1
        downloadByteProgress = nil
        statusMessage = String(localized: "shared map downloaded")
    }

    /// Cached per file revision: Saved Maps renders this for every row.
    func savedMapLacksDurableContract(_ packURL: URL) -> Bool {
        let values = try? packURL.resourceValues(
            forKeys: [.fileSizeKey, .contentModificationDateKey]
        )
        let revision = "\(values?.fileSize ?? -1):" +
            "\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        let key = packURL.lastPathComponent
        if let cached = nonDurableSavedMaps[key], cached.revision == revision {
            return cached.nonDurable
        }
        let nonDurable = SavedMapCompatibilityPolicy.lacksDurableContract(packURL: packURL)
        nonDurableSavedMaps[key] = (revision, nonDurable)
        return nonDurable
    }

    func isCachedPackInstalled(_ packURL: URL,
                               activeMapId: String,
                               activeSessionId: String) -> Bool {
        guard !activeMapId.isEmpty,
              activeMapId == savedMapID(for: packURL),
              !isUnconfirmedTransferIdentity(mapID: activeMapId, sessionID: activeSessionId) else {
            return false
        }
        // A stable map ID identifies an area, not a particular generated pack.
        // Older firmware does not expose the content-derived session, so it
        // cannot prove that a regenerated same-area pack is already installed.
        guard !activeSessionId.isEmpty else { return false }
        return acceptedActiveSessionIDs(
            for: packURL,
            mapID: activeMapId
        ).contains(activeSessionId)
    }

    private func isUnconfirmedTransferIdentity(mapID: String, sessionID: String?) -> Bool {
        !lastTransferOutcome.isEmpty && lastTransferOutcome != "installed" &&
            lastTransferMapId == mapID &&
            defaults.string(forKey: OfflineMapDefaults.lastTransferSessionIdKey) == sessionID
    }

    var lastTransferDescription: String? {
        guard !lastTransferMapId.isEmpty else { return nil }
        let outcome = lastTransferOutcome.isEmpty ? "unknown" : lastTransferOutcome
        return "\(displayName(forMapId: lastTransferMapId)) — \(outcome)"
    }

    func displayName(forMapId mapId: String) -> String {
        if let packURL = lastTransferArtifactURL(mapID: mapId) {
            return displayName(forCachedPack: packURL)
        }
        for filename in ["\(mapId).bmap", "\(mapId).zip"] {
            if let displayName = packDisplayNames[filename], !displayName.isEmpty {
                return displayName
            }
            if let directory = try? cachedPackDirectory(),
               let displayName = SavedMapArtifactMetadataStore.load(
                   for: directory.appendingPathComponent(filename)
               )?.displayName,
               !displayName.isEmpty {
                return displayName
            }
        }
        return mapId
    }

    private var currentDeviceMapOperation: DeviceMapOperationRecord? {
        guard let rawID = defaults.string(forKey: "offlineMap.deviceOperationID"),
              let id = UUID(uuidString: rawID) else { return nil }
        return try? self.deviceMapOperationStore.records().first { $0.operationID == id }
    }

    private func recordDeviceOperationReceipt(_ receipt: DeviceMapOperationReceipt,
                                               bleManager: BLEManager) throws -> DeviceMapOperationRecord? {
        guard let current = currentDeviceMapOperation,
              bleManager.isConnected, bleManager.isNavigationReady,
              current.deviceID == bleManager.activeDeviceID,
              current.appNamespace == BackgroundMapUploadSessionNamespace.identifier(bundleIdentifier: Bundle.main.bundleIdentifier),
              current.wireOperationID == receipt.operationID else { return nil }
        return try self.deviceMapOperationStore.ingest(receipt)
    }

    var canCancelCurrentMapOperation: Bool {
        guard let record = currentDeviceMapOperation, record.usesDurableProtocol,
              !record.isTerminal, !record.isRetiredUnknown, record.lastReceipt?.phase != "accepted" else { return false }
        return record.cancellationRequestedAt == nil
    }

    var isCurrentMapOperationAccepted: Bool {
        currentDeviceMapOperation?.lastReceipt?.phase == "accepted"
    }

    func cancelCurrentMapOperation(bleManager: BLEManager) async {
        guard let current = currentDeviceMapOperation,
              current.deviceID == bleManager.activeDeviceID else { return }
        do {
            let record = try self.deviceMapOperationStore.requestCancellation(operationID: current.operationID)
            guard !record.isTerminal else { return }
            if record.lastReceipt?.phase == "accepted" {
                statusMessage = String(localized: "Device already accepted this map. Waiting for installation to finish.")
                startActivationReconciliationMonitor(bleManager: bleManager)
                return
            }
            statusMessage = String(localized: "Cancelling map upload; checking the device result")
            settleTransfer("unconfirmed", mapID: record.mapID, sessionID: record.sessionID)
#if os(iOS)
            // Cancel only the exact OS upload. The durable cancellation intent
            // already prevents the active foreground task from issuing commit.
            _ = await BackgroundMapUploadCoordinator.shared.retireActiveUpload(
                mapID: record.mapID, sessionID: record.sessionID,
                deviceID: record.deviceID, operationID: record.operationID
            )
#endif
            if !isDeviceTransferBusy {
                startDeviceTransfer { manager in
                    try await manager.resumeDurableMapControl(bleManager: bleManager)
                }
            }
            startActivationReconciliationMonitor(bleManager: bleManager)
        } catch {
            errorMessage = String(localized: "Could not save the cancellation request. The map result remains unresolved.")
        }
    }

    private func acknowledgeDurableResult(_ record: DeviceMapOperationRecord,
                                          client: MapTransferDeviceClient) async {
        guard record.isTerminal, record.acknowledgedAt == nil else { return }
        do {
            try await client.acknowledgeOperation(operationID: record.wireOperationID)
            try self.deviceMapOperationStore.markAcknowledged(operationID: record.operationID)
        } catch { /* Keep receipt and retry ACK on a later authenticated session. */ }
    }

    private func advanceDurableMapControl(_ observed: DeviceMapOperationRecord,
                                         client: MapTransferDeviceClient,
                                         bleManager: BLEManager,
                                         connectionEpoch: UInt64) async throws -> DeviceMapOperationRecord? {
        guard let current = currentDeviceMapOperation, current.operationID == observed.operationID,
              current.deviceID == bleManager.activeDeviceID,
              connectionEpoch == bleManager.transferConnectionEpoch else { return nil }
        guard let httpContext = bleManager.captureMapTransferHTTPStatusContext() else { return nil }
        let action = current.nextControlAction
        guard action == .commit || action == .cancel else { return current }
        try Task.checkCancellation()
        let requested: DeviceMapOperationRecord
        if action == .commit {
            requested = try self.deviceMapOperationStore.requestCommit(operationID: current.operationID)
        } else {
            requested = try self.deviceMapOperationStore.requestCancellation(operationID: current.operationID)
            guard requested.nextControlAction == .cancel else { return requested }
        }
        do {
            let receipt: DeviceMapOperationReceipt
            if action == .commit {
                receipt = try await client.commitOperation(operationID: requested.wireOperationID,
                                                           streamSHA256: requested.streamSHA256)
            } else {
                receipt = try await client.cancelOperation(record: requested)
            }
            guard requested.deviceID == bleManager.activeDeviceID,
                  connectionEpoch == bleManager.transferConnectionEpoch,
                  bleManager.isCurrentMapTransferHTTPStatusContext(httpContext) else { return nil }
            guard let updated = try recordDeviceOperationReceipt(receipt, bleManager: bleManager) else {
                throw OfflineMapPlatformError.invalidResponse
            }
            if requested.cancellationRequestedAt != nil, updated.lastReceipt?.phase == "accepted" {
                statusMessage = String(localized: "Device already accepted this map. Waiting for installation to finish.")
            }
            if updated.lastReceipt?.phase == "accepted", requested.cancellationRequestedAt == nil {
                statusMessage = String(localized: "Device accepted the map. Waiting for renderer confirmation.")
            }
            return updated
        } catch {
            // Losing a POST response does not cancel accepted work. Preserve the
            // intent and re-query this same ID before another control request.
            try self.deviceMapOperationStore.markControlResponseUnknown(operationID: requested.operationID)
            return nil
        }
    }

    private func hasVerifiedPrecommitRecovery(_ record: DeviceMapOperationRecord,
                                             bleManager: BLEManager) -> Bool {
        guard bleManager.isConnected, bleManager.isNavigationReady,
              record.deviceID == bleManager.activeDeviceID,
              bleManager.mapOperationConnectionEpoch == bleManager.transferConnectionEpoch,
              let receipt = bleManager.mapOperationStatus else { return false }
        return record.permitsPrecommitSessionRecovery(after: receipt)
    }

    private func rejectMapStreamBeforeUpload(
        _ rejection: MapInstallProtocolRejection,
        operation: DeviceMapOperationRecord?,
        client: MapTransferDeviceClient,
        bleManager: BLEManager,
        context: MapTransferHTTPStatusContext
    ) async throws {
        errorMessage = OfflineMapPlatformError.mapStreamCompatibilityRejected(rejection).localizedDescription
        diagnosticsRecorder?.record(category: .map, event: "stream_compatibility_rejected",
                                    fields: ["reason": rejection.rawValue])
        // Only this unused admission may be cancelled automatically. A prior
        // PUT or commit keeps its existing reconciliation requirements.
        if let operation, operation.usesDurableProtocol,
           operation.uploadAttemptID == nil, operation.commitRequestedAt == nil,
           operation.lastReceipt == nil, !operation.isTerminal, !operation.isRetiredUnknown,
           operation.deviceID == context.deviceID,
           operation.deviceID == context.selectedDeviceID,
           operation.appNamespace == BackgroundMapUploadSessionNamespace.identifier(bundleIdentifier: Bundle.main.bundleIdentifier),
           currentDeviceMapOperation == operation,
           bleManager.isCurrentMapTransferHTTPStatusContext(context) {
            do {
                let requested = try deviceMapOperationStore.requestCancellation(operationID: operation.operationID)
                if let result = try await advanceDurableMapControl(requested, client: client,
                    bleManager: bleManager, connectionEpoch: context.connectionEpoch),
                   result.isTerminal, bleManager.isCurrentMapTransferHTTPStatusContext(context) {
                    await acknowledgeDurableResult(result, client: client)
                }
            } catch {
                // A failed save/control response is still unresolved. The
                // original compatibility error must remain visible either way.
            }
        }
        throw OfflineMapPlatformError.mapStreamCompatibilityRejected(rejection)
    }

    private func resumeDurableMapControl(bleManager: BLEManager) async throws {
        guard let record = currentDeviceMapOperation, record.usesDurableProtocol,
              record.deviceID == bleManager.activeDeviceID else { return }
        let recoveryEpoch = bleManager.transferConnectionEpoch
        let session = try await deviceTransferManager.resumeMapTransfer(
            bleManager: bleManager,
            verifiedPrecommitRecovery: hasVerifiedPrecommitRecovery(record, bleManager: bleManager),
            recoveryDeviceID: record.deviceID, recoveryConnectionEpoch: recoveryEpoch
        ) {
            self.statusMessage = $0
        }
        try await withBackgroundTransferLifecycle(bleManager: bleManager) {
            guard let pinnedSession = DeviceTransferPinnedSessionFactory.make(
                configuration: .ephemeral, baseURL: session.baseURL,
                certificateSHA256: session.tlsCertificateSHA256
            ) else { throw DeviceTransferSecurityError.secureTransferRequired }
            defer { pinnedSession.invalidateAndCancel() }
            let client = MapTransferDeviceClient(baseURL: session.baseURL,
                                                 sessionToken: session.sessionToken, session: pinnedSession)
            try await finishActivationConfirmation(expectedMapID: record.mapID, sessionID: record.sessionID,
                previousMapID: nil, previousSessionID: nil, previousSequence: nil, acceptedSequence: nil,
                client: client, bleManager: bleManager)
        }
    }

    private func hasBoundLegacyTransferObservation(mapID: String, sessionID: String,
                                                    bleManager: BLEManager) -> Bool {
        lastTransferMapId == mapID &&
            defaults.string(forKey: OfflineMapDefaults.lastTransferSessionIdKey) == sessionID &&
            LegacyObservationBinding.binds(observedEpoch: lastTransferConnectionEpoch,
                                           observedBootID: lastTransferBootID,
                                           currentEpoch: bleManager.transferConnectionEpoch,
                                           currentBootID: bleManager.mapTransferBootID)
    }

    // A legacy result is only bound in the app process that observed its
    // transfer, on that BLE connection or a reconnect to the same device boot
    // (LegacyObservationBinding); a device reboot always ends the binding.
    // Elsewhere, wait only for a live activation of this session. Otherwise
    // nothing can still confirm it: stop polling and let a re-send of the same
    // signed stream produce a fresh terminal result. Never infer from a pointer.
    private func resolveUnboundLegacyResult(sessionID: String, bleManager: BLEManager) {
        guard bleManager.hasFreshMapTransferStatus else {
            statusMessage = String(localized: "Waiting for device map status")
            startActivationReconciliationMonitor(bleManager: bleManager)
            return
        }
        if bleManager.mapTransferActivationSessionId == sessionID,
           ["receiving", "paused", "finalizing", "ready", "activating", "recovering"]
            .contains(bleManager.mapTransferActivationStatus) {
            statusMessage = bleManager.mapTransferActivationStatus == "paused"
                ? String(localized: "Map upload paused. Tap Upload to resume.")
                : String(localized: "Activation continues on device")
            errorMessage = nil
            startActivationReconciliationMonitor(bleManager: bleManager)
            return
        }
        if confirmShownInstallation(sessionID: sessionID, bleManager: bleManager) {
            errorMessage = nil
            return
        }
        // The list can still prove the installation, and no upload can start
        // before it is there. The fresh status is from the current connection.
        if [.checking, .updating].contains(DeviceMapListState.evaluate(
            library: bleManager.deviceMapLibrary, isConnected: true, hasFreshStatus: true)) {
            statusMessage = String(localized: "Waiting for device map status")
            errorMessage = nil
            startActivationReconciliationMonitor(bleManager: bleManager)
            return
        }
        updateLastTransferOutcome("unknown")
        statusMessage = String(localized: "The device result for this map was not observed. Send it again to verify the installation.")
        errorMessage = nil
    }

    /// Settles a transfer whose own result was lost, for example because the
    /// Bicino restarted while it installed the map.
    ///
    /// The map pointer alone proves nothing: it moves before the map is loaded.
    /// The map list does. It holds only installations the Bicino completed, by
    /// their signed receipt, and it names a map as selected only once this boot
    /// has loaded it on the display. The attempt's journal record stays
    /// unresolved, because the list is not the receipt of that attempt.
    private func confirmShownInstallation(sessionID: String, bleManager: BLEManager) -> Bool {
        let record = currentDeviceMapOperation
        guard bleManager.hasFreshMapTransferStatus, record?.usesDurableProtocol != true,
              record != nil || defaults.string(forKey: "offlineMap.deviceOperationID") == nil,
              bleManager.deviceMapLibrary?.shows(
                  mapID: lastTransferMapId, signedManifestReceipt: sessionID) == true else { return false }
        updateLastTransferOutcome("installed", updateOperationRecord: false)
        statusMessage = String(localized: "map installed: \(displayName(forMapId: lastTransferMapId))")
        return true
    }

    private func reconcileDurableMapOperation(bleManager: BLEManager) -> Bool {
        guard let record = currentDeviceMapOperation else {
            guard defaults.string(forKey: "offlineMap.deviceOperationID") != nil else { return false }
            statusMessage = String(localized: "Saved map operation needs recovery before its result can be confirmed")
            return true
        }
        guard record.mapID == lastTransferMapId else { return false }
        guard record.deviceID == bleManager.activeDeviceID else {
            statusMessage = String(localized: "Reconnect the device that started this map transfer")
            return true
        }
        guard record.usesDurableProtocol else {
            // A legacy sequence retained across a reboot or relaunch is not an
            // exact-operation receipt. Only its connection or a reconnect to the
            // same device boot may bind it.
            if !LegacyObservationBinding.binds(observedEpoch: record.connectionEpoch,
                                               observedBootID: record.legacyBootID,
                                               currentEpoch: bleManager.transferConnectionEpoch,
                                               currentBootID: bleManager.mapTransferBootID) ||
                record.observationProcessID != DeviceMapOperationStore.observationProcessID {
                resolveUnboundLegacyResult(sessionID: record.sessionID, bleManager: bleManager)
                return true
            }
            return false
        }
        if record.isRetiredUnknown {
            updateLastTransferOutcome("unknown")
            statusMessage = String(localized: "The previous map result is unknown. Send the map again to verify installation.")
            errorMessage = nil
            return true
        }
        if record.observation == "installed_confirmed", record.lastReceipt?.phase == "installed" {
            updateLastTransferOutcome("installed")
            statusMessage = String(localized: "map installed: \(displayName(forMapId: record.mapID))")
            errorMessage = nil
            cleanupTerminalMapOperationInBackground(bleManager: bleManager)
            return true
        }
        if record.isTerminal {
            updateLastTransferOutcome(record.observation == "cancelled_before_commit" ? "cancelled" : "failed")
            if record.observation == "cancelled_before_commit" {
                statusMessage = String(localized: "Map upload cancelled before installation")
                errorMessage = nil
            } else {
                errorMessage = String(localized: "Device reported \(record.lastReceipt?.phase ?? "failed") for this map operation")
            }
            cleanupTerminalMapOperationInBackground(bleManager: bleManager)
            return true
        }
        if let receipt = bleManager.mapOperationStatus,
           bleManager.mapOperationConnectionEpoch == bleManager.transferConnectionEpoch,
           let updated = try? recordDeviceOperationReceipt(receipt, bleManager: bleManager) {
            switch updated.observation {
            case "installed_confirmed":
                updateLastTransferOutcome("installed")
                statusMessage = String(localized: "map installed: \(displayName(forMapId: updated.mapID))")
                errorMessage = nil
                cleanupTerminalMapOperationInBackground(bleManager: bleManager)
                return true
            case "failed_or_rolled_back", "cancelled_before_commit":
                updateLastTransferOutcome(updated.observation == "cancelled_before_commit" ? "cancelled" : "failed")
                statusMessage = updated.observation == "cancelled_before_commit" ? String(localized: "Map upload cancelled before installation") : ""
                errorMessage = updated.observation == "cancelled_before_commit" ? nil :
                    String(localized: "Device reported \(receipt.phase ?? "failed") for this map operation")
                cleanupTerminalMapOperationInBackground(bleManager: bleManager)
                return true
            default:
                if (updated.nextControlAction == .commit || updated.nextControlAction == .cancel),
                   !isDeviceTransferBusy, !hasActiveBackgroundUpload {
                    startDeviceTransfer { manager in
                        try await manager.resumeDurableMapControl(bleManager: bleManager)
                    }
                }
            }
        }
        if record.cancellationRequestedAt != nil, !isDeviceTransferBusy, !hasActiveBackgroundUpload,
           bleManager.mapOperationConnectionEpoch == bleManager.transferConnectionEpoch,
           bleManager.mapOperationStatus?.operationID == record.wireOperationID {
            startDeviceTransfer { manager in
                try await manager.resumeDurableMapControl(bleManager: bleManager)
            }
        }
        // The foreground recovery owns polling while it runs. A new query
        // clears the fresh BLE receipt before its scheduled task can verify
        // precommit recovery, and would also overwrite its connection status.
        guard !isDeviceTransferBusy else { return true }
        _ = bleManager.requestMapOperationStatus(operationID: record.wireOperationID)
        statusMessage = currentDeviceMapOperation?.lastReceipt?.phase == "accepted"
            ? String(localized: "Device accepted this map. Waiting for installation to finish.")
            : String(localized: "Waiting for the device's saved map result")
        return true
    }

    // A terminal result does not mean the transport was torn down. After an
    // expired exit window, mark this app's journal once the recorded device is
    // confirmed idle, whatever the displayed outcome. Never beside a foreground
    // transfer or an OS upload, and never by sending an exit.
    private func scheduleTerminalTransportCleanupIfNeeded(bleManager: BLEManager) {
        guard terminalTransportCleanupTask == nil, !isDeviceTransferBusy, !hasActiveBackgroundUpload,
              bleManager.isConnected, bleManager.isNavigationReady,
              bleManager.deviceTransferMode.isEmpty,
              bleManager.deviceTransferSessionToken?.isEmpty != false,
              let record = currentDeviceMapOperation, record.isTerminal, record.cleanup != "complete",
              // Only the connected device's own status can confirm its cleanup;
              // a newly selected one may still be waiting for its link.
              record.deviceID == bleManager.activeDeviceID,
              record.deviceID == bleManager.connectedDeviceID,
              record.appNamespace == BackgroundMapUploadSessionNamespace.identifier(
                bundleIdentifier: Bundle.main.bundleIdentifier) else { return }
        // Bounded per link so repeated status refreshes cannot flood BLE.
        let epoch = bleManager.transferConnectionEpoch
        let attempts = terminalTransportCleanupAttempts.epoch == epoch ? terminalTransportCleanupAttempts.count : 0
        guard attempts < 3 else { return }
        terminalTransportCleanupAttempts = (epoch, attempts + 1)
        let operationID = record.operationID
        terminalTransportCleanupTask = Task { [weak self] in
            guard let self else { return }
            defer { self.terminalTransportCleanupTask = nil }
            guard await self.deviceTransferManager.reconcileUnresolvedMapCleanup(bleManager: bleManager),
                  !self.isDeviceTransferBusy,
                  let current = self.currentDeviceMapOperation, current.operationID == operationID,
                  current.isTerminal, current.cleanup != "complete",
                  current.deviceID == bleManager.connectedDeviceID,
                  bleManager.transferConnectionEpoch == epoch else { return }
            try? self.deviceMapOperationStore.markCleanupComplete(operationID: operationID)
        }
    }

    private func markTerminalTransportCleanupResolved(deviceID: String) {
        guard !isDeviceTransferBusy, let record = currentDeviceMapOperation, record.isTerminal,
              record.cleanup != "complete", record.deviceID == deviceID,
              record.appNamespace == BackgroundMapUploadSessionNamespace.identifier(
                bundleIdentifier: Bundle.main.bundleIdentifier) else { return }
        try? deviceMapOperationStore.markCleanupComplete(operationID: record.operationID)
    }

    private func restorePendingDurableTransfer(bleManager: BLEManager) {
        // The atomic journal is the recovery authority. UserDefaults may retain
        // an older selection (or no pointer) when the app is terminated.
        let referenced = currentDeviceMapOperation
        if let deviceID = bleManager.activeDeviceID,
           defaults.string(forKey: "offlineMap.deviceOperationID") == nil ||
            referenced.map({ $0.deviceID != deviceID || !$0.usesDurableProtocol ||
                $0.isTerminal || $0.isRetiredUnknown }) == true {
            let namespace = BackgroundMapUploadSessionNamespace.identifier(
                bundleIdentifier: Bundle.main.bundleIdentifier)
            do {
                let pending = try deviceMapOperationStore.records().filter {
                    $0.deviceID == deviceID && $0.appNamespace == namespace &&
                        $0.usesDurableProtocol && !$0.isTerminal && !$0.isRetiredUnknown
                }
                // Multiple unresolved records need reconciliation, never an
                // arbitrary choice. An unreadable store is likewise retained.
                if pending.count == 1 {
                    defaults.set(pending[0].operationID.uuidString, forKey: "offlineMap.deviceOperationID")
                }
            } catch {
                statusMessage = String(localized: "Saved map operation needs recovery before its result can be confirmed")
                return
            }
        }
        guard let record = currentDeviceMapOperation,
              record.usesDurableProtocol, !record.isTerminal, !record.isRetiredUnknown,
              record.deviceID == bleManager.activeDeviceID,
              record.appNamespace == BackgroundMapUploadSessionNamespace.identifier(
                bundleIdentifier: Bundle.main.bundleIdentifier) else { return }
        if lastTransferOutcome != "unconfirmed" || lastTransferMapId != record.mapID ||
            defaults.string(forKey: OfflineMapDefaults.lastTransferSessionIdKey) != record.sessionID ||
            defaults.string(forKey: OfflineMapDefaults.lastTransferArtifactFilenameKey) != record.artifactFilename {
            // The durable journal owns recovery even when the display summary
            // was left on an older map or settled by the legacy status path.
            recordTransfer(mapId: record.mapID, sessionId: record.sessionID,
                previousMapId: record.previousConfirmedSelection?.mapID,
                previousSessionId: record.previousConfirmedSelection?.sessionID,
                previousSequence: nil, outcome: "unconfirmed",
                connectionEpoch: record.connectionEpoch, bootID: record.legacyBootID, protocolVersion: 2,
                streamFormatVersion: 1,
                artifactURL: (try? cachedPackDirectory())?.appendingPathComponent(record.artifactFilename),
                updateOperationRecord: false)
        }
        startActivationReconciliationMonitor(bleManager: bleManager)
    }

    func reconcileLastTransfer(bleManager: BLEManager) {
        restorePendingDurableTransfer(bleManager: bleManager)
        scheduleTerminalTransportCleanupIfNeeded(bleManager: bleManager)
        if lastTransferOutcome == "unconfirmed", reconcileDurableMapOperation(bleManager: bleManager) { return }
        guard bleManager.hasFreshMapTransferStatus else {
            lastTransferObservedIdleOnAnotherMap = false
            if lastTransferOutcome == "unconfirmed", !lastTransferMapId.isEmpty {
                activationProgress = nil
                statusMessage = String(localized: "Waiting for device map status")
                errorMessage = nil
            }
            return
        }
        updateActivationProgress(
            status: bleManager.mapTransferActivationStatus,
            sessionID: bleManager.mapTransferActivationSessionId,
            step: bleManager.mapTransferActivationStep,
            stepCount: bleManager.mapTransferActivationStepCount,
            percentage: bleManager.mapTransferActivationProgress
        )
        guard ["unconfirmed", "unknown"].contains(lastTransferOutcome),
              !lastTransferMapId.isEmpty,
              let sessionId = defaults.string(
                forKey: OfflineMapDefaults.lastTransferSessionIdKey
              ),
              !sessionId.isEmpty else {
            lastTransferObservedIdleOnAnotherMap = false
            return
        }
        if lastTransferOutcome == "unknown" {
            // The map list can arrive after the result was given up.
            lastTransferObservedIdleOnAnotherMap = false
            _ = confirmShownInstallation(sessionID: sessionId, bleManager: bleManager)
            return
        }

        guard hasBoundLegacyTransferObservation(mapID: lastTransferMapId, sessionID: sessionId,
                                               bleManager: bleManager) else {
            resolveUnboundLegacyResult(sessionID: sessionId, bleManager: bleManager)
            return
        }

        let previousMapId = defaults.string(
            forKey: OfflineMapDefaults.lastTransferPreviousMapIdKey
        )
        let previousSessionId = defaults.string(
            forKey: OfflineMapDefaults.lastTransferPreviousSessionIdKey
        )
        let previousSequence = (
            defaults.object(forKey: OfflineMapDefaults.lastTransferPreviousSequenceKey)
                as? NSNumber
        )?.uint32Value
        var acceptedSequence = (
            defaults.object(forKey: OfflineMapDefaults.lastTransferAcceptedSequenceKey)
                as? NSNumber
        )?.uint32Value
        // An upload taken over mid-way can lack an activation sequence to bind
        // its result to, and this poll keeps nothing between statuses. Until
        // that upload's activation ends, the device refuses other uploads and
        // library tasks, and a reboot ends the binding, so the first live
        // attempt of this session is that activation. It becomes the baseline,
        // and the device's retries continue it.
        if acceptedSequence == nil,
           bleManager.mapTransferActivationSessionId == sessionId,
           let liveSequence = MapActivationReconciler.liveAttemptSequence(
               status: bleManager.mapTransferActivationStatus,
               sequence: bleManager.mapTransferActivationSequence
           ) {
            defaults.set(Int(liveSequence), forKey: OfflineMapDefaults.lastTransferAcceptedSequenceKey)
            acceptedSequence = liveSequence
        }
        let evaluation = MapActivationReconciler.evaluate(
            expectedMapId: lastTransferMapId,
            sessionId: sessionId,
            previousMapId: previousMapId,
            previousSessionId: previousSessionId,
            previousSequence: previousSequence,
            acceptedSequence: acceptedSequence,
            observedCurrentAttempt: false,
            activeMapId: bleManager.mapTransferActiveMapId,
            activeSessionId: bleManager.mapTransferActiveSessionId,
            activationStatus: bleManager.mapTransferActivationStatus,
            activationSequence: bleManager.mapTransferActivationSequence,
            activationSessionId: bleManager.mapTransferActivationSessionId,
            activationMapId: bleManager.mapTransferActivationMapId,
            activationError: bleManager.mapTransferActivationError ??
                bleManager.mapTransferLastError
        )
        updateSavedMapDeviceState(
            mapID: lastTransferMapId,
            sessionID: sessionId,
            reportedSessionID: bleManager.mapTransferActivationSessionId,
            sequence: bleManager.mapTransferActivationSequence,
            state: bleManager.mapTransferActivationStatus,
            step: bleManager.mapTransferActivationStep,
            stepCount: bleManager.mapTransferActivationStepCount,
            progress: bleManager.mapTransferActivationProgress
        )
        switch evaluation.decision {
        case .installed:
            recordLegacyTerminalProof("installed_confirmed", mapID: lastTransferMapId, sessionID: sessionId, bleManager: bleManager)
            lastTransferObservedIdleOnAnotherMap = false
            updateLastTransferOutcome("installed")
            statusMessage = String(localized: "map installed: \(displayName(forMapId: lastTransferMapId))")
            errorMessage = nil
        case .failed(let message):
            recordLegacyTerminalProof("failed_or_rolled_back", mapID: lastTransferMapId, sessionID: sessionId, bleManager: bleManager)
            lastTransferObservedIdleOnAnotherMap = false
            updateLastTransferOutcome("failed")
            statusMessage = ""
            errorMessage = OfflineMapPlatformError
                .mapActivationFailed(message)
                .localizedDescription
        case .pending:
            let deviceIsIdleOnAnotherMap =
                bleManager.hasFreshMapTransferStatus &&
                bleManager.mapTransferActivationStatus == "idle" &&
                bleManager.mapTransferActiveSessionId != sessionId
            if deviceIsIdleOnAnotherMap &&
                !lastTransferObservedIdleOnAnotherMap {
                diagnosticsRecorder?.record(
                    category: .map,
                    event: "activation_retry_available",
                    fields: ["mapId": lastTransferMapId, "state": "idle"]
                )
            }
            lastTransferObservedIdleOnAnotherMap = deviceIsIdleOnAnotherMap
            // Another session's activation is not described as this transfer's.
            switch bleManager.mapTransferActivationSessionId == sessionId
                ? bleManager.mapTransferActivationStatus : "" {
            case "receiving":
                statusMessage = String(localized: "Map upload continues on device")
            case "paused":
                statusMessage = String(localized: "Map upload paused. Tap Upload to resume.")
            case "finalizing", "ready", "activating", "recovering":
                statusMessage = String(localized: "Activation continues on device")
            default:
                statusMessage = deviceIsIdleOnAnotherMap
                    ? String(localized: "Activation paused. Tap Upload to resume.")
                    : String(localized: "Waiting for device map status")
            }
            errorMessage = nil
            startActivationReconciliationMonitor(bleManager: bleManager)
        }
    }

    func makeCustomBBoxRequest(supportsTerrainExperiments: Bool = false) throws -> OfflineMapJobRequest {
        guard let latitude = Double(centerLatitude),
              let longitude = Double(centerLongitude),
              let sizeKm = Double(sideLengthKm) else {
            throw OfflineMapPlatformError.invalidResponse
        }
        let bounds = OfflineMapBounds(
            center: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            sideLengthKm: sizeKm
        )
        return OfflineMapJobRequest
            .customBBox(bounds)
            .withTopography(includeTopographyInNewMaps, terrain: supportsTerrainExperiments)
    }

    private func createJobAndDownload(
        request: OfflineMapJobRequest,
        deviceSupportsMapPois: Bool = false
    ) {
        guard canStartNewMapJob() else { return }
        startMapJobTask { manager in
            var client = try await manager.makeClient()
            client = try await manager.ensureRegisteredInstallation(client: client)
            if try await manager.recoverOwnedServerJobIfAvailable(
                client: client,
                bleManager: nil
            ) {
                return
            }
            manager.currentJob = nil
            manager.downloadURL = nil
            manager.downloadedPackURL = nil
            manager.downloadProgress = 0
            manager.downloadByteProgress = nil
            manager.transferProgress = 0
            manager.statusMessage = String(localized: "creating map job")

            let identifiedRequest = try await manager.negotiatedGenerationRequest(
                request.identified(
                    clientInstallationId: client.clientInstallationId,
                    clientRequestId: UUID().uuidString.lowercased(),
                    installOnDevice: false
                ),
                deviceSupportsMapPois: deviceSupportsMapPois,
                poiRequirement: .opportunistic,
                client: client
            )
            manager.currentJob = try await manager.createJob(identifiedRequest, client: client)
            manager.persistCurrentJob(installOnDevice: false)
            manager.statusMessage = manager.currentJob?.status ?? ""
            try await manager.waitForReadyMap(client: client)
            try await manager.downloadReadyPack(client: client)
            manager.clearPersistedJob(markHandled: true)
        }
    }

    private func startMapJobTask(
        _ operation: @MainActor @escaping (OfflineMapManager) async throws -> Void
    ) {
        guard mapJobTask == nil else { return }
        let taskID = UUID()
        mapJobTaskID = taskID
        isMapJobProcessing = true
        mapJobTask = Task { [weak self] in
            guard let self else { return }
            await runBusy {
                try await operation(self)
            }
            if mapJobTaskID == taskID {
                mapJobTask = nil
                mapJobTaskID = nil
                isMapJobProcessing = false
            }
        }
    }

    private func recoverPendingMapJob(bleManager: BLEManager?) async throws {
        let persistedJobId = OfflineMapJobPersistence.activeJobId(defaults: defaults)
        let persistedInstallIntent = OfflineMapJobPersistence.shouldInstallOnDevice(
            defaults: defaults
        )
        let persistedServerURL = OfflineMapJobPersistence.serverURLString(
            defaults: defaults
        )
        if let persistedJobId,
           try await finishDownloadedRecoveredJobIfAvailable(
                jobId: persistedJobId,
                installOnDevice: persistedInstallIntent,
                bleManager: bleManager
           ) {
            return
        }
        let recoveryServerURL = recoveryServerURL(
            persistedServerURL: persistedServerURL
        )
        let client = try await ensureRegisteredInstallationWithRetry(
            serverURLString: recoveryServerURL
        )
        var jobId = persistedJobId
        var shouldInstallOnDevice = persistedInstallIntent

        if jobId == nil {
            statusMessage = String(localized: "checking for server maps")
            let jobs = try await listJobsWithRetry(client: client)
            if consumeForgottenDiscovery(
                jobs: jobs,
                serverURLString: recoveryServerURL,
                clientInstallationId: client.clientInstallationId
            ) {
                isServerRecoveryCheckPending = false
                statusMessage = ""
                return
            }
            guard let recovered = selectOwnedRecoverableJob(
                from: jobs,
                clientInstallationId: client.clientInstallationId
            ) else {
                isServerRecoveryCheckPending = false
                statusMessage = ""
                return
            }
            adoptRecoveredJob(recovered)
            jobId = recovered.jobId
            // A server-only install flag has no authenticated local destination.
            shouldInstallOnDevice = false
            persistCurrentJob(installOnDevice: shouldInstallOnDevice)
            isServerRecoveryCheckPending = false
        }

        guard let jobId else { return }
        try await finishRecoveredJob(
            jobId: jobId,
            installOnDevice: shouldInstallOnDevice,
            client: client,
            bleManager: bleManager
        )
    }

    private func createJob(
        _ request: OfflineMapJobRequest,
        client: OfflineMapPlatformClient
    ) async throws -> OfflineMapJob {
        let activeClient = try await bicinoServiceSession.clientForCurrentNetwork(client)
        return try await OfflineMapJobCreator.create(
            request: request,
            client: activeClient,
            clientForReconciliation: { client in
                try await self.bicinoServiceSession.clientForCurrentNetwork(client)
            },
            refreshUnavailableKey: { client in
                try await self.ensureRegisteredInstallation(
                    client: client,
                    honorRefreshBackoff: false
                )
            },
            sleep: { nanoseconds in
                try await Task.sleep(nanoseconds: nanoseconds)
            },
            onRetry: { [weak self] in
                self?.statusMessage = String(localized: "reconnecting to map server")
            }
        )
    }

    /// Fetches this installation's capabilities once, chooses the renderer
    /// target before submission, then checks that exact target. Nothing here
    /// runs after createJob, so a rejected request is never resubmitted.
    private func negotiatedGenerationRequest(
        _ base: OfflineMapJobRequest,
        deviceSupportsMapPois: Bool,
        poiRequirement: OfflineMapPoiRequestPolicy.Requirement,
        client: OfflineMapPlatformClient
    ) async throws -> OfflineMapJobRequest {
        let capabilities: OfflineMapGenerationCapabilities?
        do {
            capabilities = try await client.generationCapabilities()
        } catch OfflineMapPlatformError.serverStatus(let status, _) where status == 404 {
            // Preserve compatibility while the production control plane rolls
            // to the capabilities contract. Without that evidence target 5 is
            // never selected; the create endpoint remains authoritative.
            capabilities = nil
        }
        let terrainRequest = base.target?.terrainProfileVersion == 2 &&
            capabilities?.supportsFineHillshade != true
            ? base.withFineHillshade(false) : base
        let request = try OfflineMapPoiRequestPolicy.request(
            terrainRequest,
            deviceSupportsMapPois: deviceSupportsMapPois,
            capabilities: capabilities,
            requirement: poiRequirement
        )
        if let capabilities,
           let rendererFormatVersion = request.target?.rendererFormatVersion {
            try capabilities.require(rendererFormatVersion: rendererFormatVersion)
        }
        return request
    }

    private func listJobsWithRetry(
        client: OfflineMapPlatformClient
    ) async throws -> [OfflineMapJob] {
        var failureCount = 0
        while !Task.isCancelled {
            do {
                let currentClient = try await bicinoServiceSession.clientForCurrentNetwork(client)
                let jobs = try await currentClient.jobs()
                noteMapServerReached()
                return jobs
            } catch {
                guard OfflineMapPollingRetryPolicy.shouldRetry(error) else { throw error }
                failureCount += 1
                noteMapServerRetry()
                try await mapServerRetrySleep(
                    OfflineMapPollingRetryPolicy.delayNanoseconds(
                        failureCount: failureCount
                    )
                )
            }
        }
        throw CancellationError()
    }

    func ensureRegisteredInstallationWithRetry(
        serverURLString: String
    ) async throws -> OfflineMapPlatformClient {
        var failureCount = 0
        while !Task.isCancelled {
            do {
                // Origin selection may fail transiently before an installation request is sent.
                let client = try await makeClient(serverURLString: serverURLString)
                let registered = try await ensureRegisteredInstallation(client: client)
                noteMapServerReached()
                return registered
            } catch {
                guard OfflineMapPollingRetryPolicy.shouldRetry(error) else {
                    throw error
                }
                failureCount += 1
                noteMapServerRetry()
                try await mapServerRetrySleep(
                    OfflineMapPollingRetryPolicy.delayNanoseconds(
                        failureCount: failureCount
                    )
                )
            }
        }
        throw CancellationError()
    }

    private func selectOwnedRecoverableJob(
        from jobs: [OfflineMapJob],
        clientInstallationId: String
    ) -> OfflineMapJob? {
        OfflineMapJobRecoverySelector.select(
            jobs: jobs,
            clientInstallationId: clientInstallationId,
            excludedJobIds: OfflineMapRecoveryHistory.handledJobIds(defaults: defaults)
        )
    }

    private func consumeForgottenDiscovery(
        jobs: [OfflineMapJob],
        serverURLString: String,
        clientInstallationId: String
    ) -> Bool {
        OfflineMapRecoveryHistory.consumeForgottenDiscovery(
            serverURLString: serverURLString,
            jobIds: jobs
                .filter { $0.clientInstallationId == clientInstallationId }
                .map(\.jobId),
            defaults: defaults
        )
    }

    private func recoverOwnedServerJobIfAvailable(
        client: OfflineMapPlatformClient,
        bleManager: BLEManager?
    ) async throws -> Bool {
        let jobs = try await client.jobs()
        if consumeForgottenDiscovery(
            jobs: jobs,
            serverURLString: client.baseURL.absoluteString,
            clientInstallationId: client.clientInstallationId
        ) {
            return false
        }
        guard let recovered = selectOwnedRecoverableJob(
            from: jobs,
            clientInstallationId: client.clientInstallationId
        ) else { return false }
        adoptRecoveredJob(recovered)
        let installOnDevice = false
        persistCurrentJob(installOnDevice: installOnDevice)
        statusMessage = String(localized: "resuming previous map")
        try await finishRecoveredJob(
            jobId: recovered.jobId,
            installOnDevice: installOnDevice,
            client: client,
            bleManager: bleManager
        )
        return true
    }

    private func syncDownloadedMapInventoryIfNeeded() {
        guard inventorySyncTask == nil else { return }
        let packURLs = cachedPackURLs
        inventorySyncTask = Task { [weak self] in
            guard let self else { return }
            defer { self.inventorySyncTask = nil }
            do {
                let catalogCredential = await OfflineMapCatalogInventorySyncPolicy
                    .bestEffortCredential {
                        try await self.ensureCatalogCredential()
                    }
                let client = try await self.makeClient()
                guard client.clientInstallationToken?.isEmpty == false else { return }
                let jobs = try await client.jobs()
                for packURL in packURLs {
                    await self.syncSavedMapInventory(
                        packURL,
                        client: client,
                        jobs: jobs,
                        catalogCredential: catalogCredential
                    )
                }
            } catch {
                // Inventory sync is best-effort. A later app activation retries
                // the stable receipt and any explicit user label.
            }
        }
    }

    private func syncSavedMapInventory(_ packURL: URL) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let catalogCredential = await OfflineMapCatalogInventorySyncPolicy
                    .bestEffortCredential {
                        try await self.ensureCatalogCredential()
                    }
                let client = try await self.makeClient()
                guard client.clientInstallationToken?.isEmpty == false else { return }
                let jobs = try await client.jobs()
                await self.syncSavedMapInventory(
                    packURL,
                    client: client,
                    jobs: jobs,
                    catalogCredential: catalogCredential
                )
            } catch {
                // The app remains the local source of truth until the next
                // idempotent background sync succeeds.
            }
        }
    }

    private func syncSavedMapInventory(
        _ packURL: URL,
        client: OfflineMapPlatformClient,
        jobs: [OfflineMapJob],
        catalogCredential: OfflineMapCatalogCredential?
    ) async {
        guard var metadata = SavedMapArtifactMetadataStore.load(for: packURL),
              let jobID = metadata.jobID,
              let savedServerURL = metadata.serverURLString,
              let savedInstallationID = metadata.clientInstallationID,
              savedInstallationID == client.clientInstallationId,
              OfflineMapServerIdentity.normalized(savedServerURL) ==
                OfflineMapServerIdentity.normalized(client.baseURL.absoluteString),
              let job = jobs.first(where: { $0.jobId == jobID }) else {
            return
        }

        if metadata.downloadReceiptID == nil {
            metadata.downloadReceiptID = UUID().uuidString.lowercased()
            metadata.downloadReceiptState = nil
            metadata.downloadReceiptFailureCount = nil
            metadata.downloadReceiptRetryAfter = nil
        }
        if metadata.userDefinedDisplayName == nil {
            let localName = metadata.displayName?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let sourceName = job.sourceRegion?.name
                .trimmingCharacters(in: .whitespacesAndNewlines)
            metadata.userDefinedDisplayName = {
                guard let localName, !localName.isEmpty,
                      let sourceName, !sourceName.isEmpty else {
                    return false
                }
                guard !SavedMapDisplayNamePolicy.isGeneratedGenericName(localName) else {
                    return false
                }
                return SavedMapDisplayNamePolicy.clean(localName)
                    .localizedCaseInsensitiveCompare(
                        SavedMapDisplayNamePolicy.clean(sourceName)
                ) != .orderedSame
            }()
        }
        try? SavedMapArtifactMetadataStore.save(metadata, for: packURL)

        if let catalogCredential,
           OfflineMapDownloadReceiptSyncPolicy.jobAcceptsInventoryMutations(status: job.status),
           metadata.catalogMapEntryID == nil || metadata.catalogSyncState != "synced" {
            do {
                let attachment = try await client.attachCatalogLibrary(
                    jobId: jobID,
                    libraryCredential: catalogCredential.credential
                )
                var aliasRevision = attachment.aliasRevision
                if let alias = OfflineMapCatalogAliasPolicy.aliasToApplyAfterAttachment(
                    localDisplayName: metadata.displayName,
                    userDefinedDisplayName: metadata.userDefinedDisplayName,
                    attachedAlias: attachment.alias
                ) {
                    guard let catalogClient else {
                        throw OfflineMapCatalogError.invalidConfiguration
                    }
                    let updated = try await catalogClient.updateAlias(
                        mapEntryId: attachment.catalogMapEntryId,
                        alias: alias,
                        expectedRevision: attachment.aliasRevision,
                        credential: catalogCredential.credential
                    )
                    aliasRevision = updated.aliasRevision
                    if let index = catalogMaps.firstIndex(where: {
                        $0.mapEntryId == updated.mapEntryId
                    }) {
                        catalogMaps[index] = updated
                    } else {
                        catalogMaps.append(updated)
                    }
                }
                metadata.catalogMapEntryID = attachment.catalogMapEntryId
                metadata.catalogLibraryID = catalogCredential.libraryId
                metadata.originChannel = OfflineMapCatalogConfig.channel(
                    generationServerURLString: savedServerURL
                )
                metadata.catalogAliasRevision = aliasRevision
                metadata.catalogSyncState = "synced"
                try saveCatalogPresentationMetadata(metadata, for: packURL)
            } catch {
                metadata.catalogSyncState = "pending"
                try? saveCatalogPresentationMetadata(metadata, for: packURL)
            }
        }

        await syncDownloadReceipt(
            metadata: metadata,
            packURL: packURL,
            client: client,
            job: job
        )
        await syncServerDisplayName(
            metadata: metadata,
            packURL: packURL,
            client: client,
            jobID: jobID
        )
    }

    /// Sends the saved map's stable download receipt once, until the server
    /// settles it. Receipt failures are recorded on the receipt only: they
    /// never change the saved map, its transfer outcome or label sync.
    private func syncDownloadReceipt(
        metadata: SavedMapArtifactMetadata,
        packURL: URL,
        client: OfflineMapPlatformClient,
        job: OfflineMapJob
    ) async {
        let now = Date()
        switch OfflineMapDownloadReceiptSyncPolicy.decision(
            for: metadata,
            jobStatus: job.status,
            now: now
        ) {
        case .settled, .waitForRetry, .jobNotReady:
            return
        case .settleJobEnded:
            persistDownloadReceiptOutcome(
                .settled(.jobEnded),
                receiptID: metadata.downloadReceiptID,
                packURL: packURL,
                now: now
            )
            return
        case .send:
            break
        }
        let artifact = metadata.primaryArtifact ?? job.artifacts?.first(where: { value in
            if packURL.pathExtension.lowercased() == "bmap" {
                return value.isBikeMapStream
            }
            return value.isStoredZip
        })
        let fileBytes = (try? packURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            .map(Int64.init)
        guard let receiptID = metadata.downloadReceiptID,
              let byteCount = artifact?.bytes ?? fileBytes,
              byteCount > 0 else {
            return
        }
        let receipt = OfflineMapDownloadReceiptRequest(
            receiptId: receiptID,
            artifactFormat: artifact?.format ?? OfflineMapArtifact.storedZipFormat,
            sha256: artifact?.sha256,
            bytes: byteCount
        )
        await recordDownloadReceipt(
            receipt,
            jobID: job.jobId,
            packURL: packURL,
            client: client
        )
    }

    private func recordDownloadReceipt(
        _ receipt: OfflineMapDownloadReceiptRequest,
        jobID: String,
        packURL: URL,
        client: OfflineMapPlatformClient
    ) async {
        let outcome: OfflineMapDownloadReceiptSyncPolicy.Outcome
        do {
            try await client.recordDownload(jobId: jobID, receipt: receipt)
            outcome = .settled(.acknowledged)
        } catch {
            outcome = OfflineMapDownloadReceiptSyncPolicy.outcome(for: error)
        }
        persistDownloadReceiptOutcome(
            outcome,
            receiptID: receipt.receiptId,
            packURL: packURL,
            now: Date()
        )
    }

    /// Applies a receipt outcome to the metadata as it is on disk now, so the
    /// receipt fields never overwrite a rename or transfer state written while
    /// the request was in flight.
    private func persistDownloadReceiptOutcome(
        _ outcome: OfflineMapDownloadReceiptSyncPolicy.Outcome,
        receiptID: String?,
        packURL: URL,
        now: Date
    ) {
        guard outcome != .unchanged,
              let current = SavedMapArtifactMetadataStore.load(for: packURL),
              current.downloadReceiptID == receiptID else {
            return
        }
        let updated = OfflineMapDownloadReceiptSyncPolicy.applying(
            outcome,
            to: current,
            now: now
        )
        guard updated != current else { return }
        try? SavedMapArtifactMetadataStore.save(updated, for: packURL)
    }

    /// Sends an explicit user label once per change. It runs whether or not
    /// the receipt is settled, and a label failure never touches the receipt.
    private func syncServerDisplayName(
        metadata: SavedMapArtifactMetadata,
        packURL: URL,
        client: OfflineMapPlatformClient,
        jobID: String
    ) async {
        guard metadata.userDefinedDisplayName == true,
              let displayName = metadata.displayName?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !displayName.isEmpty,
              metadata.serverSyncedDisplayName != displayName else {
            return
        }
        do {
            try await client.updateDisplayName(jobId: jobID, displayName: displayName)
        } catch {
            return
        }
        guard var current = SavedMapArtifactMetadataStore.load(for: packURL),
              current.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
                == displayName else {
            return
        }
        current.serverSyncedDisplayName = displayName
        try? SavedMapArtifactMetadataStore.save(current, for: packURL)
    }

    private func ensureCatalogCredential() async throws -> OfflineMapCatalogCredential? {
        guard let catalogClient else { return nil }
        return try await catalogCredentialCoordinator.credential(
            loadExisting: { [catalogCredentialStore] in
                catalogCredentialStore.load()
            },
            bootstrap: { existingCredential in
                try await catalogClient.bootstrap(
                    existingCredential: existingCredential
                )
            },
            persistAnonymousBootstrap: { [catalogCredentialStore] credential in
                try catalogCredentialStore.saveAnonymousBootstrapIfAbsent(credential)
            }
        )
    }

    private func syncCatalogLibraryIfNeeded() {
        guard catalogSyncTask == nil else { return }
        catalogSyncTask = Task { [weak self] in
            guard let self else { return }
            defer { self.catalogSyncTask = nil }
            do {
                guard let credential = try await self.ensureCatalogCredential(),
                      let catalogClient = self.catalogClient else { return }
                let pendingCatalogAliasesAtRequestStart = self.pendingCatalogAliases
                let pendingCatalogAliasTokensAtRequestStart = self.pendingCatalogAliasTokens
                var maps = try await catalogClient.maps(
                    credential: credential.credential
                )
                maps = await self.pushPendingCatalogAliases(
                    into: maps,
                    client: catalogClient,
                    credential: credential
                )
                maps = await self.pushPendingCatalogOnlyAliases(
                    into: maps,
                    client: catalogClient,
                    credential: credential,
                    pendingAtRequestStart: pendingCatalogAliasesAtRequestStart,
                    pendingTokensAtRequestStart: pendingCatalogAliasTokensAtRequestStart
                )
                self.catalogMaps = maps
                self.refreshCachedPacks()
            } catch {
                // Keep local maps available and retry the shared library on the
                // next activation.
            }
        }
    }

#if HOST_TESTING
    func syncCatalogLibraryForTesting() {
        syncCatalogLibraryIfNeeded()
    }

    func recordTransferObservationForTesting(connectionEpoch: UInt64, bootID: String? = nil,
                                             outcome: String? = nil) {
        lastTransferConnectionEpoch = connectionEpoch
        lastTransferBootID = bootID
        if let outcome { lastTransferOutcome = outcome }
    }

    func useMapOperationStoreForTesting(_ store: DeviceMapOperationStore) {
        deviceMapOperationStore = store
    }

    func useFencedRetirementCleanupForTesting(_ cleanup: @escaping (BLEManager) async -> Bool) {
        fencedRetirementCleanupForTesting = cleanup
    }

    func pollActivationReconciliationForTesting(bleManager: BLEManager) {
        pollActivationReconciliation(bleManager: bleManager)
    }

    func recoverPendingMapJobForTesting(bleManager: BLEManager) async throws {
        try await recoverPendingMapJob(bleManager: bleManager)
    }

    func rejectMapStreamBeforeUploadForTesting(_ rejection: MapInstallProtocolRejection,
        operation: DeviceMapOperationRecord?, client: MapTransferDeviceClient,
        bleManager: BLEManager, context: MapTransferHTTPStatusContext) async throws {
        try await rejectMapStreamBeforeUpload(rejection, operation: operation, client: client,
                                             bleManager: bleManager, context: context)
    }
#endif

    private func pushPendingCatalogAliases(
        into maps: [OfflineMapCatalogMap],
        client: OfflineMapCatalogClient,
        credential: OfflineMapCatalogCredential
    ) async -> [OfflineMapCatalogMap] {
        var reconciled = maps
        for record in cachedMapRecords {
            guard var metadata = SavedMapArtifactMetadataStore.load(
                for: record.packURL
            ),
            metadata.catalogSyncState == "pending",
            metadata.userDefinedDisplayName == true,
            let pendingAlias = metadata.displayName,
            let mapEntryID = metadata.catalogMapEntryID,
            let remoteIndex = reconciled.firstIndex(where: {
                $0.mapEntryId == mapEntryID
            }) else {
                continue
            }
            do {
                let updated = try await client.updateAlias(
                    mapEntryId: mapEntryID,
                    alias: pendingAlias,
                    expectedRevision: reconciled[remoteIndex].aliasRevision,
                    credential: credential.credential
                )
                reconciled[remoteIndex] = updated
                metadata.catalogAliasRevision = updated.aliasRevision
                metadata.catalogSyncState = "synced"
                try saveCatalogPresentationMetadata(
                    metadata,
                    for: record.packURL
                )
            } catch {
                // Preserve the local pending alias and retry after the next
                // authoritative catalog refresh.
            }
        }
        return reconciled
    }

    private func pushPendingCatalogOnlyAliases(
        into maps: [OfflineMapCatalogMap],
        client: OfflineMapCatalogClient,
        credential: OfflineMapCatalogCredential,
        pendingAtRequestStart: [String: OfflineMapCatalogPendingAlias],
        pendingTokensAtRequestStart: [String: UUID]
    ) async -> [OfflineMapCatalogMap] {
        var reconciled = maps
        for mapEntryID in pendingAtRequestStart.keys.sorted() {
            guard let pending = pendingAtRequestStart[mapEntryID],
                  let pendingToken = pendingTokensAtRequestStart[mapEntryID],
                  OfflineMapCatalogPendingAliasPolicy.belongsToRequestSnapshot(
                    currentToken: pendingCatalogAliasTokens[mapEntryID],
                    requestStartToken: pendingToken
                  ) else {
                // State created or changed while the list request was in
                // flight belongs to a newer snapshot and must survive.
                continue
            }
            guard let remoteIndex = reconciled.firstIndex(where: {
                    $0.mapEntryId == mapEntryID
                  }) else {
                // A complete successful library listing is authoritative. The
                // map may have been detached by the other app, or this app may
                // have lost the response after a successful DELETE. In either
                // case the old alias must not survive and replay on reclaim.
                removePendingCatalogAlias(mapEntryID: mapEntryID)
                continue
            }
            let remote = reconciled[remoteIndex]
            switch OfflineMapCatalogPendingAliasPolicy.resolution(
                pending: pending,
                remoteAlias: remote.alias,
                remoteRevision: remote.aliasRevision
            ) {
            case .fulfilled:
                removePendingCatalogAlias(mapEntryID: mapEntryID)
            case .conflict:
                var conflict = pending
                conflict.state = .conflict
                setPendingCatalogAlias(conflict)
                reconciled[remoteIndex].alias = pending.alias
            case .retry:
                do {
                    var updated = try await client.updateAlias(
                        mapEntryId: mapEntryID,
                        alias: pending.alias,
                        expectedRevision: pending.expectedRevision,
                        credential: credential.credential
                    )
                    let requestOwnsPendingAlias =
                        OfflineMapCatalogPendingAliasPolicy.belongsToRequestSnapshot(
                            currentToken: pendingCatalogAliasTokens[mapEntryID],
                            requestStartToken: pendingToken
                        )
                    if requestOwnsPendingAlias {
                        removePendingCatalogAlias(mapEntryID: mapEntryID)
                    } else if let newerPending = pendingCatalogAliases[mapEntryID] {
                        updated.alias = newerPending.alias
                    }
                    reconciled[remoteIndex] = updated
                } catch {
                    let requestOwnsPendingAlias =
                        OfflineMapCatalogPendingAliasPolicy.belongsToRequestSnapshot(
                            currentToken: pendingCatalogAliasTokens[mapEntryID],
                            requestStartToken: pendingToken
                        )
                    let isRevisionConflict: Bool
                    if case OfflineMapCatalogError.serverStatus(409, _) = error {
                        isRevisionConflict = true
                    } else {
                        isRevisionConflict = false
                    }
                    if requestOwnsPendingAlias, isRevisionConflict {
                        var conflict = pending
                        conflict.state = .conflict
                        setPendingCatalogAlias(conflict)
                        if let refreshed = try? await client.maps(
                            credential: credential.credential
                        ) {
                            reconciled = refreshed
                        }
                    }
                    if let currentPending = pendingCatalogAliases[mapEntryID],
                       let currentIndex = reconciled.firstIndex(where: {
                        $0.mapEntryId == mapEntryID
                       }) {
                        reconciled[currentIndex].alias = currentPending.alias
                    }
                }
            }
        }
        return reconciled
    }

    private func makeClient(
        serverURLString: String? = nil
    ) async throws -> OfflineMapPlatformClient {
        let value = serverURLString ?? self.serverURLString
        return try await bicinoServiceSession.makeOfflineMapClient(
            serverURLString: value,
            mapStreamTrustCapabilities: mapStreamTrustStore.capabilityHeaderValue
        )
    }

    private func ensureRegisteredInstallation(
        client: OfflineMapPlatformClient,
        honorRefreshBackoff: Bool = true
    ) async throws -> OfflineMapPlatformClient {
        let registered = try await bicinoServiceSession
            .ensureRegisteredInstallation(
                client: client,
                honorRefreshBackoff: honorRefreshBackoff
            )
        if OfflineMapServerIdentity.normalized(
            registered.baseURL.absoluteString
        ) == OfflineMapServerIdentity.normalized(serverURLString) {
            clientInstallationId = registered.clientInstallationId
            clientInstallationToken = registered.clientInstallationToken
        }
        return registered
    }

    private func recoveryServerURL(
        persistedServerURL: String?
    ) -> String {
        guard let persistedServerURL,
              !persistedServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return serverURLString
        }
        if OfflineMapServerIdentity.isManaged(persistedServerURL) {
            return OfflineMapServiceConfig.defaultServerURLString
        }
        if OfflineMapServerIdentity.normalized(persistedServerURL) ==
            OfflineMapServerIdentity.normalized(serverURLString) {
            return serverURLString
        }
        return persistedServerURL
    }

    private func adoptRecoveredJob(_ job: OfflineMapJob) {
        if currentJob?.jobId != job.jobId {
            downloadedPackURL = nil
            downloadProgress = 0
            downloadByteProgress = nil
            transferProgress = 0
        }
        currentJob = job
        downloadURL = nil
        diagnosticsRecorder?.record(
            category: .map,
            event: "job_recovered",
            fields: ["mapId": job.mapId ?? ""]
        )
    }

    nonisolated static func resolvedServerURL(defaults: UserDefaults) -> String {
        let stored = defaults.string(forKey: OfflineMapDefaults.serverURLKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if OfflineMapServerIdentity.isManaged(stored) {
            return OfflineMapServiceConfig.defaultServerURLString
        }
        return stored
    }

    private func readyMapId() throws -> String {
        guard let mapId = currentJob?.mapId else {
            throw OfflineMapPlatformError.missingMapId
        }
        return mapId
    }

    private func waitForReadyMap(
        client: OfflineMapPlatformClient,
        jobId explicitJobId: String? = nil
    ) async throws {
        guard let jobId = explicitJobId ?? currentJob?.jobId else {
            throw OfflineMapPlatformError.invalidResponse
        }

        do {
            currentJob = try await OfflineMapJobPoller.waitForReady(
                jobId: jobId,
                pollIntervalNanoseconds: OfflineMapDefaults.mapJobPollIntervalNanoseconds,
                fetch: { id in
                    let currentClient = try await self.bicinoServiceSession.clientForCurrentNetwork(client)
                    let job = try await currentClient.job(id: id)
                    self.noteMapServerReached()
                    return job
                },
                sleep: { nanoseconds in try await self.mapServerRetrySleep(nanoseconds) },
                onUpdate: { [weak self] job in
                    self?.currentJob = job
                    self?.statusMessage = job.status
                },
                onRetry: { [weak self] in
                    self?.noteMapServerRetry()
                }
            )
        } catch {
            // Keep terminal jobs until the user discards them. Recovery can then
            // show the server's failure after an app relaunch instead of making
            // the pending map silently disappear from Saved Maps.
            if shouldForgetPersistedJob(after: error) {
                clearPersistedJob()
            } else {
                recordEndedJob(after: error)
            }
            throw error
        }
    }

    private func downloadAndValidateTopographyCompanion(
        from url: URL,
        artifact: OfflineMapArtifact,
        associationID: String,
        mapID: String,
        streamArtifactSHA256: String,
        allowedDownloadHosts: Set<String>? = nil
    ) async throws -> (
        temporaryURL: URL,
        association: SavedTopographyCompanionAssociation
    ) {
        guard artifact.filename == "\(mapID).btopo",
              let mapContentReceipt = artifact.mapContentReceipt,
              let intermediateSha256 = artifact.intermediateSha256,
              let sourcePolicySha256 = artifact.sourcePolicySha256,
              let attributionSha256 = artifact.attributionSha256,
              SavedTopographyCompanionStorage.filename(
                mapEntryID: associationID
              ) != nil else {
            throw OfflineMapTopographyCompanionError.mismatched
        }
        let constraints = try OfflineMapDownloadConstraints
            .topographyCompanion(
                artifact,
                allowedDownloadHosts: allowedDownloadHosts
            )
        statusMessage = String(localized: "downloading topographic contours")
        let temporaryURL = try await watchedPackDownload(
            url,
            constraints,
            { [weak self] progress in self?.downloadProgress = progress },
            { [weak self] byteProgress in
                self?.downloadByteProgress = byteProgress
            }
        )
        let receipt = TopographyCompanionReceipt(
            mapEntryID: associationID,
            mapContentReceipt: mapContentReceipt,
            mapID: mapID,
            sha256: artifact.sha256,
            bytes: artifact.bytes,
            intermediateSha256: intermediateSha256,
            sourcePolicySha256: sourcePolicySha256,
            attributionSha256: attributionSha256
        )
        let association = SavedTopographyCompanionAssociation(
            schemaVersion:
                SavedTopographyCompanionAssociation.currentSchemaVersion,
            localArtifactFilename:
                SavedTopographyCompanionStorage.filename(
                    mapEntryID: associationID
                )!,
            streamArtifactSHA256: streamArtifactSHA256,
            receipt: receipt
        )
        do {
            try association.validate()
            let store = TopographyCompanionStore(
                url: temporaryURL,
                receipt: receipt
            )
            _ = try await store.validate()
            await store.close()
            try Task.checkCancellation()
            return (temporaryURL, association)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            if error is TopographyCompanionError {
                throw OfflineMapTopographyCompanionError.unverified
            }
            throw error
        }
    }

    private func downloadReadyPack(client initialClient: OfflineMapPlatformClient) async throws {
        let client = try await bicinoServiceSession.clientForCurrentNetwork(initialClient)
        let mapId = try readyMapId()
        guard let job = currentJob else {
            throw OfflineMapPlatformError.invalidResponse
        }
        let choice = try OfflineMapArtifactSelector.select(
            artifacts: job.artifacts ?? [],
            trustStore: mapStreamTrustStore,
            canDownloadStreamArtifact: client.clientInstallationToken?.isEmpty == false
        )
        let url: URL
        let fileExtension: String
        let primaryArtifact: OfflineMapArtifact?
        let legacyArtifact: OfflineMapArtifact?
        switch choice {
        case .bikeMapStream(let artifact, let legacy):
            url = try await client.artifactDownloadURL(
                mapId: mapId,
                jobId: job.jobId,
                artifact: artifact
            )
            fileExtension = "bmap"
            primaryArtifact = artifact
            legacyArtifact = legacy
        case .legacyZip(let artifact):
            url = try await client.downloadURL(mapId: mapId, jobId: job.jobId)
            fileExtension = "zip"
            primaryArtifact = artifact
            legacyArtifact = nil
        }
        downloadURL = url

        statusMessage = String(localized: "downloading map")
        downloadProgress = 0
        downloadByteProgress = nil
        var temporaryURL: URL?
        var topographyDownload: (
            temporaryURL: URL,
            association: SavedTopographyCompanionAssociation
        )?
        var artifactDisplayName: String?
        var rendererFormatVersion: Int?
        var verifiedTopography: VerifiedBikeMapTopography?
        var unsignedContourDeclaration = false
        let trustStore = mapStreamTrustStore
        do {
            let constraints = try OfflineMapDownloadConstraints.mapArtifact(primaryArtifact)
            let downloadedURL = try await watchedPackDownload(url, constraints, { [weak self] progress in
                self?.downloadProgress = progress
            }, { [weak self] byteProgress in
                self?.downloadByteProgress = byteProgress
            })
            temporaryURL = downloadedURL
            let validationTask = Task.detached(priority: .userInitiated) {
                () throws -> (String?, Int?, VerifiedBikeMapTopography?, Bool) in
                switch choice {
                case .bikeMapStream(let artifact, _):
                    let verified = try BikeMapStreamArtifactValidator.validate(
                        url: downloadedURL,
                        artifact: artifact,
                        expectedMapID: mapId,
                        trustStore: trustStore
                    )
                    return (
                        verified.displayName,
                        verified.rendererFormatVersion,
                        verified.topography,
                        false
                    )
                case .legacyZip(let artifact):
                    if let artifact {
                        try OfflineMapArtifactFileValidator.validate(
                            url: downloadedURL,
                            artifact: artifact
                        )
                    }
                    let archive = try OfflineMapPackArchive(url: downloadedURL)
                    try archive.validate(expectedMapId: mapId)
                    let manifest = try archive.manifest()
                    return (
                        manifest.displayName,
                        manifest.target?.formatVersion,
                        nil,
                        manifest.declaresContours
                    )
                }
            }
            let validation = try await withTaskCancellationHandler {
                try await validationTask.value
            } onCancel: {
                validationTask.cancel()
            }
            artifactDisplayName = validation.0
            rendererFormatVersion = validation.1
            verifiedTopography = validation.2
            unsignedContourDeclaration = validation.3
            try Task.checkCancellation()
        } catch {
            await client.recordConnectionFailure(error, requestURL: url)
            if let temporaryURL {
                try? FileManager.default.removeItem(at: temporaryURL)
            }
            downloadURL = nil
            throw error
        }
        guard let temporaryURL else {
            downloadURL = nil
            throw OfflineMapPlatformError.missingDownloadURL
        }
        do {
            // Only a signed stream can bind an iPhone companion; an unsigned
            // archive that declares contours is an unsupported contract.
            guard !unsignedContourDeclaration else {
                throw OfflineMapTopographyCompanionError.requiresSignedStream
            }
            if let companion = try OfflineMapTopographyCompanionPolicy.requiredCompanion(
                in: job.artifacts ?? [],
                signedTopography: verifiedTopography
            ) {
                guard let signedTopography = verifiedTopography,
                      let streamArtifact = primaryArtifact,
                      streamArtifact.isBikeMapStream else {
                    throw OfflineMapTopographyCompanionError.requiresSignedStream
                }
                let archives = (job.artifacts ?? []).filter(\.isStoredZip)
                guard archives.count == 1,
                      let contentReceipt = archives[0].manifestReceipt else {
                    throw OfflineMapTopographyCompanionError.mismatched
                }
                try OfflineMapTopographyCompanionPolicy.validate(
                    companion,
                    mapID: mapId,
                    mapContentReceipt: contentReceipt,
                    signedTopography: signedTopography
                )
                // Each saved copy owns its companion: a direct job never shares
                // a file with a catalog download of the same entry.
                let associationID = "job_v1_\(job.jobId)"
                let companionURL = try await client.artifactDownloadURL(
                    mapId: mapId,
                    jobId: job.jobId,
                    artifact: companion
                )
                topographyDownload = try await
                    downloadAndValidateTopographyCompanion(
                        from: companionURL,
                        artifact: companion,
                        associationID: associationID,
                        mapID: mapId,
                        streamArtifactSHA256: streamArtifact.sha256
                    )
            }
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            downloadURL = nil
            throw error
        }
        let destination = try cachedPackURL(mapId: mapId, fileExtension: fileExtension)
        let existingMetadata = ["bmap", "zip"]
            .compactMap { try? cachedPackURL(mapId: mapId, fileExtension: $0) }
            .compactMap { SavedMapArtifactMetadataStore.load(for: $0) }
            .first
        let existingDisplayName = ["\(mapId).bmap", "\(mapId).zip"]
            .compactMap { packDisplayNames[$0] }
            .first {
                !$0.isEmpty &&
                    (existingMetadata?.userDefinedDisplayName == true ||
                        !SavedMapDisplayNamePolicy.isGeneratedGenericName($0))
            }
        let defaultDisplayName = SavedMapDisplayNamePolicy.resolve(
            artifactDisplayName: artifactDisplayName,
            sourceRegionName: job.sourceRegion?.name,
            mapID: mapId
        )
        let displayName = existingDisplayName ?? defaultDisplayName
        let userDefinedDisplayName = existingMetadata?.userDefinedDisplayName ?? {
            guard let existingDisplayName else { return false }
            return SavedMapDisplayNamePolicy.clean(existingDisplayName)
                .localizedCaseInsensitiveCompare(
                    SavedMapDisplayNamePolicy.clean(defaultDisplayName)
            ) != .orderedSame
        }()
        let downloadReceiptID = UUID().uuidString.lowercased()
        let metadata = SavedMapArtifactMetadata(
            schemaVersion: SavedMapArtifactMetadata.currentSchemaVersion,
            mapID: mapId,
            displayName: displayName,
            localArtifactFilename: destination.lastPathComponent,
            streamFormatVersion: fileExtension == "bmap" ? 1 : nil,
            rendererFormatVersion: rendererFormatVersion,
            jobID: job.jobId,
            serverURLString: client.baseURL.absoluteString,
            clientInstallationID: client.clientInstallationId,
            primaryArtifact: primaryArtifact,
            legacyArtifact: legacyArtifact,
            lastTransferProtocol: nil,
            lastTransferStreamFormat: nil,
            lastTransferSessionID: nil,
            lastBackgroundTaskID: nil,
            lastDeviceSequence: nil,
            lastDeviceState: nil,
            lastDeviceStep: nil,
            lastDeviceStepCount: nil,
            lastDeviceProgress: nil,
            expectedActiveMapID: mapId,
            expectedActiveSessionID: nil,
            lastTransferOutcome: nil,
            userDefinedDisplayName: userDefinedDisplayName,
            downloadReceiptID: downloadReceiptID,
            topography: verifiedTopography,
            topographyCompanion: topographyDownload?.association.receipt
        )
        do {
            try saveDownloadedMap(
                at: temporaryURL,
                destination: destination,
                metadata: metadata,
                mapID: mapId,
                fileExtension: fileExtension,
                topography: topographyDownload
            )
        } catch {
            downloadURL = nil
            throw error
        }
        downloadedPackURL = destination
        OfflineMapJobPersistence.markPackDownloaded(
            jobId: job.jobId,
            mapId: mapId,
            defaults: defaults
        )
        if packDisplayNames[destination.lastPathComponent]?.isEmpty != false {
            packDisplayNames[destination.lastPathComponent] = displayName
        }
        persistPackDisplayNames()
        refreshCachedPacks()
#if canImport(UIKit)
        loadPreviewIfNeeded(forCachedPack: destination)
#endif
        let receiptBytes = primaryArtifact?.bytes ?? Int64(
            (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        )
        // The transfer above already succeeded. The receipt and the label are
        // follow-up bookkeeping: their failures are kept on the saved map for
        // the inventory sync and never reported as a download failure.
        if receiptBytes > 0 {
            await recordDownloadReceipt(
                OfflineMapDownloadReceiptRequest(
                    receiptId: downloadReceiptID,
                    artifactFormat: primaryArtifact?.format ?? OfflineMapArtifact.storedZipFormat,
                    sha256: primaryArtifact?.sha256,
                    bytes: receiptBytes
                ),
                jobID: job.jobId,
                packURL: destination,
                client: client
            )
        }
        if userDefinedDisplayName, !displayName.isEmpty,
           let savedMetadata = SavedMapArtifactMetadataStore.load(for: destination) {
            await syncServerDisplayName(
                metadata: savedMetadata,
                packURL: destination,
                client: client,
                jobID: job.jobId
            )
        }
        downloadProgress = 1
        downloadByteProgress = nil
        transferProgress = 0
        statusMessage = String(localized: "map downloaded")
    }

    func replaceDownloadedArtifact(
        at temporaryURL: URL,
        destination: URL,
        metadata: SavedMapArtifactMetadata,
        mapID: String,
        fileExtension: String,
        obsoleteDestination: URL? = nil
    ) throws {
        defer { invalidateCachedPreview(for: destination) }
        let directory = destination.deletingLastPathComponent()
        var journal = try SavedMapReplacementJournal.begin(at: destination)
        let backup = journal.backup(in: directory)
        let metadataURL = SavedMapArtifactMetadataStore.metadataURL(for: destination)
        let metadataBackup = SavedMapArtifactMetadataStore.metadataURL(for: backup)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.moveItem(at: destination, to: backup)
                try SavedMapReplacementJournal.sync(directory)
            }
            if FileManager.default.fileExists(atPath: metadataURL.path) {
                try FileManager.default.moveItem(at: metadataURL, to: metadataBackup)
                try SavedMapReplacementJournal.sync(directory)
            }
            try FileManager.default.moveItem(at: temporaryURL, to: destination)
            try metadataSave(metadata, destination)
            try SavedMapReplacementJournal.sync(destination)
            try SavedMapReplacementJournal.sync(metadataURL)
            try SavedMapReplacementJournal.sync(directory)
            journal.committed = true
            try journal.save(in: directory)
            // Once committed, recovery must keep the new coherent pair. Cleanup
            // failure is retried at launch, never treated as installation failure.
            try? journal.finish(in: directory)
            let obsoleteExtension = fileExtension == "bmap" ? "zip" : "bmap"
            let obsolete = try obsoleteDestination ?? cachedPackURL(
                mapId: mapID,
                fileExtension: obsoleteExtension
            )
            if FileManager.default.fileExists(atPath: obsolete.path) {
                try? FileManager.default.removeItem(at: obsolete)
                try? SavedMapArtifactMetadataStore.delete(for: obsolete)
                packDisplayNames.removeValue(forKey: obsolete.lastPathComponent)
                invalidateCachedPreview(for: obsolete)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            // Read the persisted commit decision, not an in-memory flag whose
            // journal write may have failed. Preserve the journal on repair error.
            try? SavedMapReplacementJournal.recover(in: directory)
            throw error
        }
    }

    private func finishRecoveredJob(
        jobId: String,
        installOnDevice: Bool,
        client: OfflineMapPlatformClient,
        bleManager: BLEManager?
    ) async throws {
        if try await finishDownloadedRecoveredJobIfAvailable(
            jobId: jobId,
            installOnDevice: installOnDevice,
            bleManager: bleManager
        ) {
            return
        }

        try await waitForReadyMap(client: client, jobId: jobId)
        try await downloadReadyPack(client: client)
        try await finishDownloadedJob(jobId: jobId, bleManager: bleManager)
    }

    private func finishDownloadedRecoveredJobIfAvailable(
        jobId: String,
        installOnDevice: Bool,
        bleManager: BLEManager?
    ) async throws -> Bool {
        guard try await restoreDownloadedPackIfAvailable(jobId: jobId) else { return false }
        try await finishDownloadedJob(jobId: jobId, bleManager: installOnDevice ? bleManager : nil)
        return true
    }

    private func matchesInstallTarget(_ jobId: String, _ bleManager: BLEManager) -> Bool {
        guard let target = OfflineMapJobPersistence.targetDeviceID(jobId: jobId, defaults: defaults)
        else { return false }
        return bleManager.isConnected && bleManager.isNavigationReady &&
            bleManager.activeDeviceID == target && bleManager.connectedDeviceID == target
    }

    private func finishDownloadedJob(jobId: String, bleManager: BLEManager?) async throws {
        try Task.checkCancellation()
        guard OfflineMapJobPersistence.activeJobId(defaults: defaults) == jobId,
              let downloadedPackURL else { throw CancellationError() }
        // Jobs from older clients or rediscovered from the service can be
        // installed manually from Saved Maps once a destination is chosen.
        guard OfflineMapJobPersistence.targetDeviceID(jobId: jobId, defaults: defaults) != nil else {
            clearPersistedJob(markHandled: true)
            statusMessage = String(localized: "map downloaded")
            return
        }
        guard let bleManager, matchesInstallTarget(jobId, bleManager) else {
            statusMessage = String(localized: "map downloaded; reconnect device to install")
            return
        }
        let epoch = bleManager.transferConnectionEpoch
        let state = await cachedPackDeviceState(downloadedPackURL, bleManager: bleManager)
        try Task.checkCancellation()
        guard matchesInstallTarget(jobId, bleManager), epoch == bleManager.transferConnectionEpoch else {
            return
        }
        switch state {
        case .pending:
            statusMessage = String(localized: "map activation is still running on device")
            return
        case .installed:
            statusMessage = String(localized: "map installed: \(displayName(forCachedPack: downloadedPackURL))")
            if let identity = try? transferIdentity(for: downloadedPackURL) {
                settleTransfer("installed", mapID: identity.mapID, sessionID: identity.sessionID)
            }
        case .absent:
            try await transferReadyPack(jobId: jobId, bleManager: bleManager)
        }
        if OfflineMapJobPersistence.activeJobId(defaults: defaults) == jobId {
            clearPersistedJob(markHandled: true)
        }
    }

    private func cachedPackDeviceState(
        _ packURL: URL,
        bleManager: BLEManager
    ) async -> CachedPackRecoveryDecision {
        guard let identity = try? transferIdentity(for: packURL) else {
            return .absent
        }
        let expectedSessionId = identity.sessionID
        if defaults.string(forKey: "offlineMap.deviceOperationID") != nil,
           currentDeviceMapOperation == nil { return .pending }
        if let operation = currentDeviceMapOperation,
           operation.mapID == identity.mapID, operation.sessionID == expectedSessionId {
            guard operation.deviceID == bleManager.activeDeviceID else { return .pending }
            if operation.usesDurableProtocol {
                _ = reconcileDurableMapOperation(bleManager: bleManager)
                if currentDeviceMapOperation?.observation == "installed_confirmed" { return .installed }
                if currentDeviceMapOperation?.isRetiredUnknown == true { return .absent }
                if currentDeviceMapOperation?.isTerminal == true { return .absent }
                startActivationReconciliationMonitor(bleManager: bleManager)
                return .pending
            }
            // A legacy journal alone is not an observation in this process.
            // Only the in-memory transfer binding may accept its terminal result.
        }
        let target = bleManager.activeDeviceID
        let epoch = bleManager.transferConnectionEpoch
        guard bleManager.requestMapTransferStatus() else { return .absent }
        _ = await bleManager.waitForNavigationWritesToDrain(timeoutSeconds: 2)
        let initialDeadline = Date().addingTimeInterval(2)
        var activationDeadline: Date?
        var pollCount = 0
        while true {
            guard !Task.isCancelled, target == bleManager.activeDeviceID,
                  target == bleManager.connectedDeviceID,
                  epoch == bleManager.transferConnectionEpoch else { return .pending }
            let decision = CachedPackRecoveryDecision.evaluate(
                expectedSessionId: expectedSessionId,
                activeSessionId: bleManager.mapTransferActiveSessionId,
                activationStatus: bleManager.mapTransferActivationStatus,
                activationSessionId: bleManager.hasFreshMapTransferStatus
                    ? bleManager.mapTransferActivationSessionId : "",
                bindsOriginalObservation: hasBoundLegacyTransferObservation(
                    mapID: identity.mapID, sessionID: expectedSessionId, bleManager: bleManager)
            )
            switch decision {
            case .installed:
                return .installed
            case .pending:
                if activationDeadline == nil {
                    activationDeadline = Date().addingTimeInterval(
                        OfflineMapDefaults.activationConfirmationTimeout
                    )
                }
            case .absent:
                if bleManager.mapTransferActivationSessionId == expectedSessionId,
                   bleManager.mapTransferActivationStatus == "failed" {
                    return .absent
                }
                break
            }
            let now = Date()
            if let activationDeadline {
                if now >= activationDeadline { return .pending }
            } else if now >= initialDeadline {
                return .absent
            }
            pollCount += 1
            if pollCount % 10 == 0 {
                bleManager.requestMapTransferStatus()
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func restoreDownloadedPackIfAvailable(jobId: String) async throws -> Bool {
        guard OfflineMapJobPersistence.downloadedJobId(defaults: defaults) == jobId,
              let mapId = OfflineMapJobPersistence.downloadedMapId(defaults: defaults)
        else { return false }
        let cachedURL = try cachedPackURL(mapId: mapId)
        let generation = OfflineMapJobPersistence.downloadGeneration(defaults: defaults)
        let trust = mapStreamTrustStore
        let validation = Task.detached(priority: .userInitiated) {
            try await Self.validateRecoveredPack(
                cachedURL, mapID: mapId, jobID: jobId, trust: trust
            )
        }
        let reusable = try await withTaskCancellationHandler {
            try await validation.value
        } onCancel: {
            validation.cancel()
        }
        try Task.checkCancellation()
        guard OfflineMapJobPersistence.activeJobId(defaults: defaults) == jobId,
              OfflineMapJobPersistence.downloadedJobId(defaults: defaults) == jobId,
              OfflineMapJobPersistence.downloadedMapId(defaults: defaults) == mapId,
              OfflineMapJobPersistence.downloadGeneration(defaults: defaults) == generation
        else { throw CancellationError() }
        guard reusable else {
            // Never delete bytes here. A replacement uses the normal journaled
            // download path, preserving any newer or otherwise usable copy.
            OfflineMapJobPersistence.invalidateDownload(defaults: defaults)
            if downloadedPackURL == cachedURL { downloadedPackURL = nil }
            downloadProgress = 0
            return false
        }
        downloadedPackURL = cachedURL
        downloadProgress = 1
        downloadByteProgress = nil
        statusMessage = String(localized: "pack downloaded")
        return true
    }

    nonisolated private static func validateRecoveredPack(
        _ url: URL, mapID: String, jobID: String, trust: BikeMapStreamTrustStore
    ) async throws -> Bool {
        do {
            let sidecar = SavedMapArtifactMetadataStore.metadataURL(for: url)
            let metadata: SavedMapArtifactMetadata?
            if url.pathExtension == "bmap" || FileManager.default.fileExists(atPath: sidecar.path) {
                let saved = try JSONDecoder().decode(
                    SavedMapArtifactMetadata.self, from: Data(contentsOf: sidecar)
                )
                guard saved.schemaVersion == SavedMapArtifactMetadata.currentSchemaVersion,
                      saved.localArtifactFilename == url.lastPathComponent,
                      saved.mapID == mapID, saved.jobID == jobID else { return false }
                metadata = saved
            } else {
                metadata = nil // Historical ZIPs can predate sidecars.
            }
            if url.pathExtension == "zip" {
                if let artifact = metadata?.primaryArtifact {
                    try OfflineMapArtifactFileValidator.validate(url: url, artifact: artifact)
                }
                try OfflineMapPackArchive(url: url).validate(expectedMapId: mapID)
                return true
            }
            guard let metadata, let artifact = metadata.primaryArtifact,
                  artifact.isBikeMapStream else { return false }
            if let requirements = metadata.readerRequirements,
               !OfflineMapReaderCompatibilityPolicy.supports(requirements) {
                throw OfflineMapPlatformError.firmwareMapStreamUnsupported
            }
            let verified = try BikeMapStreamArtifactValidator.validate(
                url: url, artifact: artifact, expectedMapID: mapID,
                trustStore: trust, readerRequirements: metadata.readerRequirements
            )
            if let topography = verified.topography {
                guard let receipt = metadata.topographyCompanion,
                      receipt.mapID == mapID, receipt.intermediateSha256 == topography.intermediateSHA256,
                      receipt.sourcePolicySha256 == topography.sourcePolicySHA256,
                      receipt.attributionSha256 == topography.attributionSHA256,
                      let name = SavedTopographyCompanionStorage.filename(mapEntryID: receipt.mapEntryID)
                else { return false }
                let companion = url.deletingLastPathComponent().appendingPathComponent(name)
                guard SavedTopographyCompanionStorage.load(
                    for: companion, expectedMapEntryID: receipt.mapEntryID,
                    expectedMapContentReceipt: receipt.mapContentReceipt,
                    expectedStreamArtifactSHA256: verified.sha256
                )?.receipt == receipt else { return false }
                let store = TopographyCompanionStore(url: companion, receipt: receipt)
                do {
                    _ = try await store.validate()
                    await store.close()
                } catch {
                    await store.close()
                    throw error
                }
            }
            return true
        } catch let error as BikeMapStreamFormatError {
            switch error {
            case .unknownKeyID, .unsupportedVersion, .unsupportedFlags:
                // A damaged header can look like a reader incompatibility.
                // Preserve intact unsupported downloads for a newer reader.
                if let artifact = SavedMapArtifactMetadataStore.load(for: url)?.primaryArtifact {
                    do {
                        try OfflineMapArtifactFileValidator.validate(url: url, artifact: artifact)
                    } catch is BikeMapStreamFormatError {
                        return false
                    }
                }
                throw error
            default: return false
            }
        } catch OfflineMapPlatformError.invalidPack, is DecodingError, is TopographyCompanionError {
            return false
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    private func persistCurrentJob(installOnDevice: Bool, targetDeviceID: String? = nil) {
        guard let jobId = currentJob?.jobId else { return }
        OfflineMapJobPersistence.save(
            jobId: jobId,
            installOnDevice: installOnDevice,
            targetDeviceID: targetDeviceID,
            serverURLString: serverURLString,
            defaults: defaults
        )
        diagnosticsRecorder?.record(
            category: .map,
            event: "job_persisted",
            fields: [
                "mapId": currentJob?.mapId ?? "",
                "outcome": installOnDevice ? "device" : "iphone",
            ]
        )
    }

    private func clearPersistedJob(markHandled: Bool = false) {
        diagnosticsRecorder?.record(
            category: .map,
            event: "job_cleared",
            fields: [
                "mapId": currentJob?.mapId ?? "",
                "outcome": markHandled ? "handled" : "cleared",
            ]
        )
        if markHandled,
           let jobId = OfflineMapJobPersistence.activeJobId(defaults: defaults) {
            OfflineMapRecoveryHistory.markHandled(jobId: jobId, defaults: defaults)
        }
        OfflineMapJobPersistence.clear(defaults: defaults)
        isServerRecoveryCheckPending = false
    }

    private func canStartNewMapJob() -> Bool {
        guard !hasPendingMapJob else {
            errorMessage = String(localized: "Resume the pending map before starting another download.")
            return false
        }
        return true
    }

    private func shouldForgetPersistedJob(after error: Error) -> Bool {
        guard let platformError = error as? OfflineMapPlatformError,
              case .serverStatus(let status, _) = platformError else {
            return false
        }
        return status == 404
    }

    private func transferReadyPack(jobId: String, bleManager: BLEManager) async throws {
        guard let packURL = downloadedPackURL else {
            throw OfflineMapPlatformError.missingDownloadURL
        }
        while isDeviceTransferBusy || hasActiveBackgroundUpload {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try Task.checkCancellation()
        guard matchesInstallTarget(jobId, bleManager), packURL == downloadedPackURL else {
            throw CancellationError()
        }
        isDeviceTransferBusy = true
        defer { isDeviceTransferBusy = false }
        try await transferPack(at: packURL, bleManager: bleManager)
    }

    private func startDeviceTransfer(
        showing activity: DeviceMapRowActivity? = nil,
        _ operation: @MainActor @escaping (OfflineMapManager) async throws -> Void
    ) {
        guard !isDeviceTransferBusy else { return }
        isDeviceTransferBusy = true
        deviceMapRowActivity = activity
        deviceMapRowFailure = nil
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.isDeviceTransferBusy = false
                self.deviceMapRowActivity = nil
            }
            await self.runBusy {
                try await operation(self)
            }
            if let activity = self.deviceMapRowActivity, let message = self.errorMessage {
                self.deviceMapRowFailure = DeviceMapRowFailure(activity: activity, message: message)
            }
        }
    }

    private func transferPack(
        at packURL: URL,
        bleManager: BLEManager,
        resumePausedUpload: Bool = false
    ) async throws {
        let transferDeviceID = bleManager.activeDeviceID
        let transferEpoch = bleManager.transferConnectionEpoch
        var resumeProgressFloor: Int
        if resumePausedUpload {
            let lastVisibleProgress = max(
                activationProgress?.percentage ?? 0,
                SavedMapArtifactMetadataStore.load(for: packURL)?.lastDeviceProgress ?? 0
            )
            resumeProgressFloor = min(max(lastVisibleProgress, 0), 100)
        } else {
            resumeProgressFloor = 0
        }
        if let metadata = SavedMapArtifactMetadataStore.load(for: packURL),
           !SavedMapRendererCompatibilityPolicy.isCompatible(
               rendererFormatVersion: metadata.rendererFormatVersion,
               supportsStreetLabels: bleManager.supportsStreetLabels,
               supports3DBuildings: bleManager.supports3DBuildings,
               supportsTopographicContours:
                   bleManager.supportsTopographicContours,
               supportsMapPois: bleManager.supportsMapPois,
               includesContours: metadata.topography != nil
           ) {
            throw OfflineMapPlatformError.mapStreamCompatibilityRejected(
                bleManager.hasReceivedDeviceCapabilities
                    ? .deviceReaderUnsupported : .deviceReaderUnknown
            )
        }
        statusMessage = DeviceNetworkJoinPolicy.preparingText
        transferProgress = 0
        activationProgress = resumeProgressFloor > 0
            ? MapActivationProgressPresentation(
                step: 1,
                stepCount: 3,
                percentage: resumeProgressFloor
            )
            : nil
        if packURL.pathExtension.lowercased() == "bmap",
           let metadata = SavedMapArtifactMetadataStore.load(for: packURL),
           SavedMapStreamMigrationFallback.shouldUseLegacyArtifact(for: metadata) {
            throw OfflineMapPlatformError.firmwareMapStreamUnsupported
        }
        let trustStore = mapStreamTrustStore
        let validationTask = Task.detached(priority: .userInitiated) {
            if packURL.pathExtension.lowercased() == "bmap" {
                guard let metadata = SavedMapArtifactMetadataStore.load(for: packURL),
                      let artifact = metadata.primaryArtifact,
                      artifact.isBikeMapStream else {
                    throw OfflineMapPlatformError.invalidPack(
                        "signed map metadata is missing or does not match"
                    )
                }
                let verified = try BikeMapStreamArtifactValidator.validate(
                    url: packURL,
                    artifact: artifact,
                    expectedMapID: metadata.mapID,
                    trustStore: trustStore,
                    readerRequirements: metadata.readerRequirements
                )
                return PreparedMapTransfer(artifact: verified)
            }
            throw OfflineMapPlatformError.firmwareMapStreamUnsupported
        }
        let prepared = try await withTaskCancellationHandler {
            try await validationTask.value
        } onCancel: {
            validationTask.cancel()
        }
        try Task.checkCancellation()
        if !SavedMapRendererCompatibilityPolicy.isCompatible(
               rendererFormatVersion: prepared.artifact.rendererFormatVersion,
               supportsStreetLabels: bleManager.supportsStreetLabels,
               supports3DBuildings: bleManager.supports3DBuildings,
               supportsTopographicContours:
                   bleManager.supportsTopographicContours,
               containsTerrain: prepared.artifact.containsTerrain,
               supportsTerrainExperiments: bleManager.supportsTerrainExperiments,
               supportsMapPois: bleManager.supportsMapPois,
               includesContours: prepared.artifact.topography != nil,
               compatibilityContract: prepared.artifact.compatibilityContract
           ) {
            throw OfflineMapPlatformError.mapStreamCompatibilityRejected(
                bleManager.hasReceivedDeviceCapabilities
                    ? .deviceReaderUnsupported : .deviceReaderUnknown
            )
        }
        guard transferDeviceID == bleManager.activeDeviceID,
              transferEpoch == bleManager.transferConnectionEpoch else { throw CancellationError() }
        let expectedMapId = prepared.mapID
        let sessionId = prepared.sessionID
        var activationMayBeInFlight = false

#if os(iOS)
        let activeUploadActivity = await BackgroundMapUploadCoordinator.shared
            .activeUploadActivity()
        guard transferDeviceID == bleManager.activeDeviceID,
              transferEpoch == bleManager.transferConnectionEpoch else { throw CancellationError() }
        guard activeUploadActivity.descriptors.allSatisfy({
            $0.deviceID == transferDeviceID && $0.deviceID != nil &&
            $0.appNamespace == BackgroundMapUploadSessionNamespace.identifier(bundleIdentifier: Bundle.main.bundleIdentifier)
        }) else { throw OfflineMapPlatformError.backgroundMapUploadInProgress }
        switch BackgroundMapUploadArbitration.evaluate(
            active: activeUploadActivity.descriptors,
            hasUnidentifiedActiveUpload: activeUploadActivity.hasUnidentifiedTask,
            mapID: expectedMapId,
            sessionID: sessionId,
            resumeRequested: resumePausedUpload
        ) {
        case .retainExisting:
            retainExistingStreamAttempt(
                mapID: expectedMapId,
                sessionID: sessionId,
                artifactURL: packURL,
                activeMapID: bleManager.mapTransferActiveMapId,
                activeSessionID: bleManager.mapTransferActiveSessionId,
                activationStatus: "receiving",
                activationSequence: bleManager.mapTransferActivationSequence,
                activationSessionID: sessionId,
                activationStep: 1,
                activationStepCount: 3,
                activationProgress: BackgroundMapUploadStateStore.latest(
                    mapID: expectedMapId,
                    sessionID: sessionId,
                    defaults: defaults
                )?.percentage,
                bleManager: bleManager,
                bindsOriginalObservation: hasBoundLegacyTransferObservation(
                    mapID: expectedMapId, sessionID: sessionId, bleManager: bleManager)
            )
            return
        case .retireExisting:
            break
        case .blockForOther:
            throw OfflineMapPlatformError.backgroundMapUploadInProgress
        case .begin:
            break
        }
        if resumePausedUpload {
            guard await BackgroundMapUploadCoordinator.shared.retireActiveUpload(
                mapID: expectedMapId,
                sessionID: sessionId
            ) else {
                throw OfflineMapPlatformError.backgroundMapUploadInProgress
            }
            let remainingActivity = await BackgroundMapUploadCoordinator.shared
                .activeUploadActivity()
            hasActiveBackgroundUpload = remainingActivity.hasActiveTask
            guard BackgroundMapUploadArbitration.evaluate(
                active: remainingActivity.descriptors,
                hasUnidentifiedActiveUpload: remainingActivity.hasUnidentifiedTask,
                mapID: expectedMapId,
                sessionID: sessionId
            ) == .begin else {
                throw OfflineMapPlatformError.backgroundMapUploadInProgress
            }
        }
#endif

        guard transferDeviceID == bleManager.activeDeviceID,
              transferEpoch == bleManager.transferConnectionEpoch else { throw CancellationError() }
        let requiresDurableReconciliation = bleManager.supportsMapOperationsV1 ||
            defaults.string(forKey: "offlineMap.deviceOperationID") != nil
        let disposition: ExistingMapStreamAttemptDisposition = requiresDurableReconciliation ||
            !bleManager.hasFreshMapTransferStatus ? .upload : ExistingMapStreamAttemptDisposition.evaluate(
            expectedSessionID: sessionId,
            activeSessionID: bleManager.mapTransferActiveSessionId,
            activationStatus: bleManager.mapTransferActivationStatus,
            activationSessionID: bleManager.mapTransferActivationSessionId,
            bindsOriginalObservation: hasBoundLegacyTransferObservation(
                mapID: expectedMapId, sessionID: sessionId, bleManager: bleManager)
        )
        if disposition != .upload {
            retainExistingStreamAttempt(
                mapID: expectedMapId,
                sessionID: sessionId,
                artifactURL: packURL,
                activeMapID: bleManager.mapTransferActiveMapId,
                activeSessionID: bleManager.mapTransferActiveSessionId,
                activationStatus: bleManager.mapTransferActivationStatus,
                activationSequence: bleManager.mapTransferActivationSequence,
                activationSessionID: bleManager.mapTransferActivationSessionId,
                activationStep: bleManager.mapTransferActivationStep,
                activationStepCount: bleManager.mapTransferActivationStepCount,
                activationProgress: bleManager.mapTransferActivationProgress,
                bleManager: bleManager,
                bindsOriginalObservation: hasBoundLegacyTransferObservation(
                    mapID: expectedMapId, sessionID: sessionId, bleManager: bleManager)
            )
            return
        }

        // An SD inventory entry cannot verify a transfer whose terminal result
        // was lost across a reboot. Retry must obtain a fresh upload result.
        if !resumePausedUpload, !needsMapInstallationRetry(packURL),
           bleManager.hasFreshMapTransferStatus,
           let library = bleManager.deviceMapLibrary, library.isComplete {
            if let installed = library.installed(mapID: prepared.mapID,
                manifestReceipt: prepared.artifact.manifestReceipt,
                signedManifestReceipt: prepared.artifact.signedManifestReceipt) {
                deviceMapRowActivity?.kind = .switching
                try await performInstalledMapAction("select", map: installed, bleManager: bleManager,
                    deviceID: transferDeviceID, connectionEpoch: transferEpoch)
                return
            }
        }

        deviceMapRowActivity?.kind = .uploading
        var deviceOperation: DeviceMapOperationRecord?
        if let deviceID = bleManager.activeDeviceID, !deviceID.hasPrefix("legacy:") {
            let existing = try self.deviceMapOperationStore.records().first {
                $0.deviceID == deviceID && $0.blocksNewTransfer(
                    connectionEpoch: bleManager.transferConnectionEpoch,
                    processID: DeviceMapOperationStore.observationProcessID)
            }
            if let existing {
                guard existing.mapID == expectedMapId && existing.sessionID == sessionId &&
                    existing.streamSHA256 == prepared.artifact.sha256 &&
                    existing.streamBytes == UInt64(prepared.artifact.bytes) &&
                    existing.manifestReceipt == prepared.artifact.manifestReceipt &&
                    existing.signedManifestReceipt == prepared.artifact.signedManifestReceipt &&
                    existing.appNamespace == BackgroundMapUploadSessionNamespace.identifier(bundleIdentifier: Bundle.main.bundleIdentifier) else {
                    throw OfflineMapPlatformError.backgroundMapUploadInProgress
                }
                deviceOperation = existing
            } else {
                let artifact = prepared.artifact
                let previousSelection = previousConfirmedSelection(bleManager: bleManager)
                deviceOperation = DeviceMapOperationRecord(
                    schemaVersion: 1, deviceID: deviceID, operationID: UUID(),
                    sessionID: sessionId, mapID: expectedMapId,
                    manifestReceipt: artifact.manifestReceipt,
                    signedManifestReceipt: artifact.signedManifestReceipt,
                    streamSHA256: artifact.sha256, streamBytes: UInt64(artifact.bytes),
                    artifactFilename: packURL.lastPathComponent,
                    appNamespace: BackgroundMapUploadSessionNamespace.identifier(bundleIdentifier: Bundle.main.bundleIdentifier),
                    createdAt: Date(), connectionEpoch: bleManager.transferConnectionEpoch,
                    observation: "enter_requested", cleanup: "pending", usesDurableProtocol: false,
                    lastReceipt: nil,
                    observationProcessID: DeviceMapOperationStore.observationProcessID,
                    previousConfirmedSelection: previousSelection,
                    legacyBootID: bleManager.mapTransferBootID
                )
            }
            if let deviceOperation {
                try self.deviceMapOperationStore.save(deviceOperation)
                defaults.set(deviceOperation.operationID.uuidString, forKey: "offlineMap.deviceOperationID")
            }
        } else {
            // An old operation must never attach to a legacy/unidentified device.
            guard currentDeviceMapOperation == nil else {
                throw OfflineMapPlatformError.backgroundMapUploadInProgress
            }
        }
        // From here on this attempt can fail, so the summary must already name
        // it and not the previous transfer. Nothing is uploaded yet: a legacy
        // attempt keeps an earlier observation of this same session, but never
        // starts one, or an old terminal result would count as this attempt's.
        let resumesDurableOperation = deviceOperation?.usesDurableProtocol == true
        let observationEpoch = resumesDurableOperation || hasBoundLegacyTransferObservation(
            mapID: expectedMapId, sessionID: sessionId, bleManager: bleManager)
            ? bleManager.transferConnectionEpoch : nil
        recordTransfer(mapId: expectedMapId, sessionId: sessionId,
                       previousMapId: bleManager.mapTransferActiveMapId,
                       previousSessionId: bleManager.mapTransferActiveSessionId,
                       previousSequence: bleManager.mapTransferActivationSequence,
                       outcome: resumesDurableOperation ? "unconfirmed" : "preparing",
                       connectionEpoch: observationEpoch, bootID: bleManager.mapTransferBootID,
                       protocolVersion: 2, streamFormatVersion: 1, artifactURL: packURL)
        do {
            if resumePausedUpload, !resumesDurableOperation {
                statusMessage = String(localized: "restarting device transfer mode")
                await deviceTransferManager.exitMapTransfer(bleManager: bleManager)
            }
            let transferSession: DeviceTransferSession
            if let recoveryRecord = deviceOperation, recoveryRecord.usesDurableProtocol {
                transferSession = try await deviceTransferManager.resumeMapTransfer(
                    bleManager: bleManager,
                    verifiedPrecommitRecovery: hasVerifiedPrecommitRecovery(recoveryRecord, bleManager: bleManager),
                    recoveryDeviceID: recoveryRecord.deviceID,
                    recoveryConnectionEpoch: bleManager.transferConnectionEpoch
                ) {
                    self.statusMessage = $0
                }
            } else {
                transferSession = try await deviceTransferManager.enterMapTransfer(
                    bleManager: bleManager, expectedDeviceID: transferDeviceID,
                    expectedConnectionEpoch: transferEpoch
                ) {
                    self.statusMessage = $0
                }
            }
            try await withBackgroundTransferLifecycle(bleManager: bleManager) {
                guard transferDeviceID == bleManager.activeDeviceID,
                      transferEpoch == bleManager.transferConnectionEpoch else { throw CancellationError() }
                guard let pinnedSession =
                        DeviceTransferPinnedSessionFactory.make(
                    configuration: .ephemeral,
                    baseURL: transferSession.baseURL,
                    certificateSHA256:
                        transferSession.tlsCertificateSHA256
                ) else {
                    throw DeviceTransferSecurityError.secureTransferRequired
                }
                defer { pinnedSession.invalidateAndCancel() }
                let client = MapTransferDeviceClient(
                    baseURL: transferSession.baseURL,
                    sessionToken: transferSession.sessionToken,
                    session: pinnedSession
                )
                let originalDeviceID = bleManager.activeDeviceID
                let originalEpoch = bleManager.transferConnectionEpoch
                guard let httpContext = bleManager.captureMapTransferHTTPStatusContext() else { throw CancellationError() }
                let initialDeviceStatus = try await client.status()
                guard originalDeviceID == bleManager.activeDeviceID,
                      originalEpoch == bleManager.transferConnectionEpoch,
                              bleManager.isCurrentMapTransferHTTPStatusContext(httpContext) else { throw CancellationError() }
                guard bleManager.applyAuthenticatedMapTransferStatus(initialDeviceStatus, context: httpContext) else {
                    throw CancellationError()
                }
                guard initialDeviceStatus.mapOperationsV1 != true || deviceOperation != nil else {
                    throw OfflineMapPlatformError.invalidResponse
                }
                // ACK may have been impossible after the previous automatic AP
                // exit. Retire only already-durable terminal results for this
                // exact device once a fresh authenticated session is available.
                for terminal in try self.deviceMapOperationStore.records().filter({
                    $0.deviceID == originalDeviceID && $0.isTerminal && $0.usesDurableProtocol &&
                    $0.acknowledgedAt == nil && $0.lastReceipt != nil
                }).prefix(32) {
                    await acknowledgeDurableResult(terminal, client: client)
                    guard bleManager.isCurrentMapTransferHTTPStatusContext(httpContext) else { throw CancellationError() }
                }
                if var record = deviceOperation {
                    if record.usesDurableProtocol {
                        let receipt = try await client.operationStatus(operationID: record.wireOperationID)
                        guard originalDeviceID == bleManager.activeDeviceID,
                              originalEpoch == bleManager.transferConnectionEpoch,
                              bleManager.isCurrentMapTransferHTTPStatusContext(httpContext) else { throw CancellationError() }
                        if receipt.status != nil {
                            guard receipt.status == "result_unavailable", receipt.deviceID == record.deviceID,
                                  receipt.operationID == record.wireOperationID else {
                                throw OfflineMapPlatformError.invalidResponse
                            }
                            let admission = try await client.operationAdmission()
                            guard originalDeviceID == bleManager.activeDeviceID,
                                  originalEpoch == bleManager.transferConnectionEpoch,
                              bleManager.isCurrentMapTransferHTTPStatusContext(httpContext) else { throw CancellationError() }
                            record = try self.deviceMapOperationStore.prepareReplayAfterUnavailable(
                                operationID: record.operationID, admission: admission
                            )
                        } else {
                            guard let updated = try self.deviceMapOperationStore.ingest(receipt) else {
                                throw OfflineMapPlatformError.invalidResponse
                            }
                            record = updated
                        }
                        if record.isTerminal {
                            await acknowledgeDurableResult(record, client: client)
                            guard originalDeviceID == bleManager.activeDeviceID,
                                  originalEpoch == bleManager.transferConnectionEpoch,
                              bleManager.isCurrentMapTransferHTTPStatusContext(httpContext) else { throw CancellationError() }
                            settleTransfer(record.observation == "installed_confirmed" ? "installed" : "failed",
                                           mapID: expectedMapId, sessionID: sessionId)
                            return
                        }
                        if record.lastReceipt?.phase == "prepared" || record.lastReceipt?.phase == "accepted" ||
                            record.cancellationRequestedAt != nil {
                            deviceOperation = record
                            try await finishActivationConfirmation(expectedMapID: expectedMapId, sessionID: sessionId,
                                previousMapID: nil, previousSessionID: nil, previousSequence: nil,
                                acceptedSequence: nil, client: client, bleManager: bleManager)
                            return
                        }
                        if record.lastReceipt?.phase == "receiving" {
                            record = try self.deviceMapOperationStore.retireInterruptedTransport(operationID: record.operationID)
                        }
                    }
                    record.usesDurableProtocol = record.usesDurableProtocol || initialDeviceStatus.mapOperationsV1 == true
                    if record.usesDurableProtocol, record.admissionRevision == nil {
                        // Only an operation that has never uploaded may obtain a new
                        // admission revision. Retries keep their original admission.
                        guard record.uploadAttemptID == nil, record.lastReceipt == nil else {
                            throw OfflineMapPlatformError.invalidResponse
                        }
                        let admission = try await client.operationAdmission()
                        guard admission.schemaVersion == 1, admission.deviceID == record.deviceID,
                              DeviceMapOperationReceipt.isLowerHex(admission.admissionEpoch, count: 32),
                              originalDeviceID == bleManager.activeDeviceID,
                              originalEpoch == bleManager.transferConnectionEpoch,
                              bleManager.isCurrentMapTransferHTTPStatusContext(httpContext) else {
                            throw OfflineMapPlatformError.invalidResponse
                        }
                        record.admissionRevision = admission.admissionRevision
                        record.admissionEpoch = admission.admissionEpoch
                    }
                    record.observation = "in_progress"
                    try self.deviceMapOperationStore.save(record)
                    deviceOperation = record
                }
                if let activation = initialDeviceStatus.activation,
                   activation.sessionId == sessionId,
                   activation.step == 1,
                   let deviceProgress = activation.progress {
                    resumeProgressFloor = MapUploadProgressReconciler.percentage(
                        retryTransportPercentage: resumeProgressFloor,
                        durableDevicePercentage: deviceProgress
                    ) ?? 0
                    updateSavedMapDeviceState(
                        mapID: expectedMapId,
                        sessionID: sessionId,
                        reportedSessionID: activation.sessionId,
                        sequence: activation.sequence,
                        state: activation.status ?? "paused",
                        step: activation.step,
                        stepCount: activation.steps,
                        progress: deviceProgress
                    )
                }
                let artifact = prepared.artifact
                let protocolEvaluation = MapInstallProtocolSelector.evaluate(
                       isBikeMapStream: true,
                       signatureTrustCapability:
                           "\(artifact.signatureKeyID)=\(artifact.signatureKeySHA256)",
                       readerRequirements: artifact.readerRequirements,
                       compatibilityContract: artifact.compatibilityContract,
                       deviceReaderCapabilities: DeviceMapReaderCapabilityPolicy.capabilities(
                           reported: initialDeviceStatus.mapReader,
                           legacyFeatures: bleManager.hasReceivedDeviceCapabilities
                               ? LegacyDeviceRendererFeatures(
                                   streetLabels: bleManager.supportsStreetLabels,
                                   buildings3D: bleManager.supports3DBuildings,
                                   contours: bleManager.supportsTopographicContours,
                                   mapPois: bleManager.supportsMapPois
                               )
                               : nil
                       ),
                       requiredFirmwareVersion: artifact.requiredFirmwareVersion,
                       requiredFirmwareBuild: artifact.requiredFirmwareBuild,
                       requiredFirmwareGitSha: artifact.requiredFirmwareGitSHA,
                       containsTerrain: artifact.containsTerrain,
                       supportsTerrainExperiments: bleManager.supportsTerrainExperiments,
                       deviceStatus: initialDeviceStatus
                   )
                if let rejection = protocolEvaluation.rejection {
                    try await rejectMapStreamBeforeUpload(rejection, operation: deviceOperation,
                        client: client, bleManager: bleManager, context: httpContext)
                }
                let disposition: ExistingMapStreamAttemptDisposition = deviceOperation?.usesDurableProtocol == true
                    ? .upload : ExistingMapStreamAttemptDisposition.evaluate(
                    expectedSessionID: sessionId,
                    activeSessionID: initialDeviceStatus.activeSessionId,
                    activationStatus: initialDeviceStatus.activation?.status,
                    activationSessionID: initialDeviceStatus.activation?.sessionId,
                    bindsOriginalObservation: hasBoundLegacyTransferObservation(
                        mapID: expectedMapId, sessionID: sessionId, bleManager: bleManager)
                )
                if disposition != .upload {
                    retainExistingStreamAttempt(
                        mapID: expectedMapId,
                        sessionID: sessionId,
                        artifactURL: packURL,
                        activeMapID: initialDeviceStatus.activeMapId,
                        activeSessionID: initialDeviceStatus.activeSessionId,
                        activationStatus: initialDeviceStatus.activation?.status,
                        activationSequence: initialDeviceStatus.activation?.sequence,
                        activationSessionID: initialDeviceStatus.activation?.sessionId,
                        activationStep: initialDeviceStatus.activation?.step,
                        activationStepCount: initialDeviceStatus.activation?.steps,
                        activationProgress: initialDeviceStatus.activation?.progress,
                        bleManager: bleManager,
                        bindsOriginalObservation: hasBoundLegacyTransferObservation(
                            mapID: expectedMapId, sessionID: sessionId, bleManager: bleManager)
                    )
                    return
                }
                transferProgress = 0
                statusMessage = String(localized: "uploading \(displayName(forMapId: expectedMapId)) to device")
                recordTransfer(
                    mapId: expectedMapId,
                    sessionId: sessionId,
                    previousMapId: initialDeviceStatus.activeMapId ??
                        bleManager.mapTransferActiveMapId,
                    previousSessionId: initialDeviceStatus.activeSessionId ??
                        bleManager.mapTransferActiveSessionId,
                    previousSequence: initialDeviceStatus.activation?.sequence ??
                        bleManager.mapTransferActivationSequence,
                    outcome: "uploading",
                    connectionEpoch: bleManager.transferConnectionEpoch, bootID: bleManager.mapTransferBootID,
                    protocolVersion: 2,
                    streamFormatVersion: 1,
                    artifactURL: packURL
                )

                activationMayBeInFlight = true
                let retryProgressFloor = resumeProgressFloor
                let uploadOperationID = deviceOperation?.operationID
                do {
                    try await client.uploadStreamInBackground(
                        artifact: artifact,
                        sessionId: sessionId,
                        descriptor: BackgroundMapUploadDescriptor(
                            mapID: expectedMapId,
                            sessionID: sessionId,
                            protocolVersion: 2,
                            streamFormatVersion: 1,
                            artifactFilename: packURL.lastPathComponent,
                            accessPointSSID: transferSession.accessPointSSID,
                            tlsCertificateSHA256:
                                transferSession.tlsCertificateSHA256,
                            operationLeaseID: transferSession.operationLeaseID,
                            deviceID: deviceOperation?.deviceID,
                            operationID: deviceOperation?.usesDurableProtocol == true ? deviceOperation?.operationID : nil,
                            uploadAttemptID: UUID(),
                            appNamespace: deviceOperation?.appNamespace,
                            connectionEpoch: originalEpoch,
                            operationAdmissionRevision: deviceOperation?.admissionRevision,
                            operationAdmissionEpoch: deviceOperation?.admissionEpoch
                        ),
                        onTaskStarted: { taskID in
                            guard originalDeviceID == bleManager.activeDeviceID,
                                  originalEpoch == bleManager.transferConnectionEpoch,
                                  self.currentDeviceMapOperation?.operationID == uploadOperationID else { return }
                            self.recordBackgroundUploadTask(
                                taskID,
                                mapID: expectedMapId
                            )
                        },
                        isBindingCurrent: {
                            originalDeviceID == bleManager.activeDeviceID &&
                                originalEpoch == bleManager.transferConnectionEpoch &&
                                bleManager.isCurrentMapTransferHTTPStatusContext(httpContext) &&
                                self.currentDeviceMapOperation?.operationID == uploadOperationID
                        }
                    ) { completedBytes, totalBytes in
                        guard originalDeviceID == bleManager.activeDeviceID,
                              originalEpoch == bleManager.transferConnectionEpoch,
                              self.currentDeviceMapOperation?.operationID == uploadOperationID else { return }
                        self.transferProgress = totalBytes == 0 ? 0 :
                            Double(completedBytes) / Double(totalBytes)
                        let percent = MapUploadProgressReconciler.percentage(
                            retryTransportPercentage:
                                Int((self.transferProgress * 100).rounded()),
                            durableDevicePercentage: retryProgressFloor
                        ) ?? 0
                        self.activationProgress = MapActivationProgressPresentation(
                            step: 1,
                            stepCount: 3,
                            percentage: percent
                        )
                    }
                } catch {
                    guard self.currentDeviceMapOperation?.cancellationRequestedAt != nil else { throw error }
                    // Intent is durable; query/cancel even when stopping the OS
                    // upload surfaced transport cancellation instead of a receipt.
                }
                guard originalDeviceID == bleManager.activeDeviceID,
                      originalEpoch == bleManager.transferConnectionEpoch,
                              bleManager.isCurrentMapTransferHTTPStatusContext(httpContext) else { throw CancellationError() }
                transferProgress = 1
                try await confirmStreamActivation(
                    expectedMapID: expectedMapId,
                    sessionID: sessionId,
                    initialDeviceStatus: initialDeviceStatus,
                    client: client,
                    bleManager: bleManager,
                    artifactURL: packURL
                )
                bleManager.requestMapTransferStatus()
            }
        } catch {
            let durablePending = currentDeviceMapOperation.map {
                $0.mapID == expectedMapId && $0.sessionID == sessionId && $0.usesDurableProtocol &&
                    !$0.isTerminal && !$0.isRetiredUnknown
            } ?? false
            let outcome = durablePending ? "unconfirmed" : MapTransferOutcomePolicy.outcome(
                after: error,
                activationMayBeInFlight: activationMayBeInFlight
            )
            settleTransfer(outcome, mapID: expectedMapId, sessionID: sessionId)
            if outcome == "unconfirmed" {
                let uploadSucceeded = BackgroundMapUploadStateStore.latest(
                    mapID: expectedMapId,
                    sessionID: sessionId,
                    defaults: defaults
                )?.succeeded == true
                statusMessage = currentDeviceMapOperation?.cancellationRequestedAt != nil
                    ? String(localized: "Cancellation requested. Waiting for the device's saved result.")
                    : (uploadSucceeded ? String(localized: "Activation confirmation delayed. Reconnecting to device…")
                       : String(localized: "Map upload paused. Tap Upload to resume."))
                if case OfflineMapPlatformError.mapStreamCompatibilityRejected = error {
                    errorMessage = riderMessage(for: error)
                } else if case OfflineMapPlatformError.transferWiFiJoinFailed = error {
                    // Resume fails the same way until the rider acts.
                    errorMessage = error.localizedDescription
                } else if DeviceMapLibrary.requiresLibraryAction(error) {
                    // A paused upload refused for SD space/content still needs
                    // the rider's library action before Resume can succeed.
                    errorMessage = error.localizedDescription
                } else {
                    errorMessage = nil
                }
                startActivationReconciliationMonitor(bleManager: bleManager)
                return
            }
            if case OfflineMapPlatformError.transferWiFiJoinFailed = error {
                // Do not leave "Tap Join" beside the failure.
                statusMessage = ""
            }
            let riderError = MapTransferOutcomePolicy.riderError(
                for: error,
                uploadStarted: activationMayBeInFlight,
                uploadSucceeded: BackgroundMapUploadStateStore.latest(
                    mapID: expectedMapId,
                    sessionID: sessionId,
                    defaults: defaults
                )?.succeeded == true
            )
            if riderError is OfflineMapPlatformError { recordErrorDetails(error) }
            throw riderError
        }
    }

    private func retainExistingStreamAttempt(
        mapID: String,
        sessionID: String,
        artifactURL: URL,
        activeMapID: String?,
        activeSessionID: String?,
        activationStatus: String?,
        activationSequence: UInt32?,
        activationSessionID: String?,
        activationStep: Int?,
        activationStepCount: Int?,
        activationProgress: Int?,
        bleManager: BLEManager,
        bindsOriginalObservation: Bool = false
    ) {
        let disposition = ExistingMapStreamAttemptDisposition.evaluate(
            expectedSessionID: sessionID,
            activeSessionID: activeSessionID,
            activationStatus: activationStatus,
            activationSessionID: activationSessionID,
            bindsOriginalObservation: bindsOriginalObservation
        )
        let attemptSequence = MapActivationReconciler.attemptSequence(
            status: activationStatus, sequence: activationSequence)
        recordTransfer(
            mapId: mapID,
            sessionId: sessionID,
            previousMapId: activeMapID,
            previousSessionId: activeSessionID,
            previousSequence: attemptSequence,
            outcome: disposition == .installed ? "installed" : "unconfirmed",
            connectionEpoch: bindsOriginalObservation ? bleManager.transferConnectionEpoch : nil, bootID: bindsOriginalObservation ? bleManager.mapTransferBootID : nil,
            protocolVersion: 2,
            streamFormatVersion: 1,
            artifactURL: artifactURL
        )
        updateSavedMapDeviceState(
            mapID: mapID,
            sessionID: sessionID,
            reportedSessionID: activationSessionID,
            sequence: activationSequence,
            state: activationStatus ?? "receiving",
            step: activationStep,
            stepCount: activationStepCount,
            progress: activationProgress
        )
        updateActivationProgress(
            status: activationStatus ?? "receiving",
            sessionID: activationSessionID,
            step: activationStep,
            stepCount: activationStepCount,
            percentage: activationProgress
        )
        if let attemptSequence {
            defaults.set(
                Int(attemptSequence),
                forKey: OfflineMapDefaults.lastTransferAcceptedSequenceKey
            )
        }
        switch disposition {
        case .installed:
            transferProgress = 1
            statusMessage = String(localized: "map installed: \(displayName(forMapId: mapID))")
        case .awaitDevice:
            statusMessage = activationStatus == "receiving"
                ? String(localized: "Map upload continues on device")
                : String(localized: "Activation continues on device")
            startActivationReconciliationMonitor(bleManager: bleManager)
        case .upload:
            break
        }
    }

    private func confirmStreamActivation(
        expectedMapID: String,
        sessionID: String,
        initialDeviceStatus: MapTransferDeviceStatus,
        client: MapTransferDeviceClient,
        bleManager: BLEManager,
        artifactURL: URL
    ) async throws {
        if let record = currentDeviceMapOperation, record.usesDurableProtocol,
           record.mapID == expectedMapID, record.sessionID == sessionID {
            try await finishActivationConfirmation(expectedMapID: expectedMapID, sessionID: sessionID,
                previousMapID: nil, previousSessionID: nil, previousSequence: nil, acceptedSequence: nil,
                client: client, bleManager: bleManager)
            return
        }
        guard let httpContext = bleManager.captureMapTransferHTTPStatusContext() else { throw CancellationError() }
        let statusAfterUpload = try? await client.status()
        guard bleManager.isCurrentMapTransferHTTPStatusContext(httpContext) else { throw CancellationError() }
        if let statusAfterUpload {
            guard bleManager.applyAuthenticatedMapTransferStatus(statusAfterUpload, context: httpContext) else {
                throw CancellationError()
            }
        }
        let previousMapID = initialDeviceStatus.activeMapId ?? bleManager.mapTransferActiveMapId
        let previousSessionID = initialDeviceStatus.activeSessionId ??
            bleManager.mapTransferActiveSessionId
        let previousSequence = initialDeviceStatus.activation?.sequence ??
            bleManager.mapTransferActivationSequence
        let acceptedSequence = statusAfterUpload?.activation?.sessionId == sessionID
            ? statusAfterUpload?.activation?.sequence
            : nil
        recordTransfer(
            mapId: expectedMapID,
            sessionId: sessionID,
            previousMapId: previousMapID,
            previousSessionId: previousSessionID,
            previousSequence: previousSequence,
            outcome: "activating",
            connectionEpoch: bleManager.transferConnectionEpoch, bootID: bleManager.mapTransferBootID,
            protocolVersion: 2,
            streamFormatVersion: 1,
            artifactURL: artifactURL
        )
        if let acceptedSequence {
            defaults.set(
                Int(acceptedSequence),
                forKey: OfflineMapDefaults.lastTransferAcceptedSequenceKey
            )
        }
        bleManager.resetMapTransferActivationObservation()
        try await finishActivationConfirmation(
            expectedMapID: expectedMapID,
            sessionID: sessionID,
            previousMapID: previousMapID,
            previousSessionID: previousSessionID,
            previousSequence: previousSequence,
            acceptedSequence: acceptedSequence,
            client: client,
            bleManager: bleManager
        )
    }

    private func finishActivationConfirmation(
        expectedMapID: String,
        sessionID: String,
        previousMapID: String?,
        previousSessionID: String?,
        previousSequence: UInt32?,
        acceptedSequence: UInt32?,
        client: MapTransferDeviceClient,
        bleManager: BLEManager
    ) async throws {
        let confirmation = try await confirmActivatedMap(
            expectedMapId: expectedMapID,
            sessionId: sessionID,
            previousMapId: previousMapID,
            previousSessionId: previousSessionID,
            previousSequence: previousSequence,
            acceptedSequence: acceptedSequence,
            client: client,
            bleManager: bleManager
        )
        transferProgress = 1
        switch confirmation {
        case .retiredUnknown:
            settleTransfer("unknown", mapID: expectedMapID, sessionID: sessionID)
            statusMessage = String(localized: "The previous map result is unknown. Send the map again to verify installation.")
            errorMessage = nil
        case .cancelled:
            settleTransfer("cancelled", mapID: expectedMapID, sessionID: sessionID)
            statusMessage = String(localized: "Map upload cancelled before installation")
            errorMessage = nil
        case .installed:
            statusMessage = String(localized: "map installed: \(displayName(forMapId: expectedMapID))")
            settleTransfer("installed", mapID: expectedMapID, sessionID: sessionID)
        case .continuesOnDevice:
            if currentDeviceMapOperation?.lastReceipt?.phase == "accepted" {
                statusMessage = String(localized: "Device accepted this map. Waiting for installation to finish.")
            } else if currentDeviceMapOperation?.cancellationRequestedAt != nil {
                statusMessage = String(localized: "Cancellation requested. Waiting for the device's saved result.")
            } else {
                statusMessage = String(localized: "Activation continues on device")
            }
            settleTransfer("unconfirmed", mapID: expectedMapID, sessionID: sessionID)
            startActivationReconciliationMonitor(bleManager: bleManager)
        }
    }

    private func withBackgroundTransferLifecycle<T>(
        bleManager: BLEManager,
        operation: () async throws -> T
    ) async throws -> T {
        do {
            let value = try await operation()
            await cleanupTerminalMapOperationIfNeeded(bleManager: bleManager)
            return value
        } catch {
            await cleanupTerminalMapOperationIfNeeded(bleManager: bleManager)
            throw error
        }
    }

    // A foreground transfer exits its own transport after acknowledging the
    // result; a background exit could otherwise race that acknowledgement.
    private func cleanupTerminalMapOperationInBackground(bleManager: BLEManager) {
        guard !isDeviceTransferBusy else { return }
        Task { await self.cleanupTerminalMapOperationIfNeeded(bleManager: bleManager) }
    }

    private func cleanupTerminalMapOperationIfNeeded(bleManager: BLEManager) async {
        let record = currentDeviceMapOperation
        if defaults.string(forKey: "offlineMap.deviceOperationID") != nil, record == nil {
            return // A missing/corrupt journal is unresolved ownership, not legacy cleanup.
        }
        if let record, record.usesDurableProtocol, !record.isTerminal, !record.isRetiredUnknown { return }
        if await deviceTransferManager.exitMapTransfer(bleManager: bleManager), let record {
            try? self.deviceMapOperationStore.markCleanupComplete(operationID: record.operationID)
        }
    }

    private func retireUnavailablePrecommitIfFenced(
        _ unavailable: DeviceMapOperationReceipt, operation: DeviceMapOperationRecord,
        client: MapTransferDeviceClient, bleManager: BLEManager,
        context: MapTransferHTTPStatusContext
    ) async throws -> Bool {
        guard operation.commitRequestedAt == nil, operation.cancellationRequestedAt != nil,
              operation.lastReceipt?.phase != "accepted", !operation.isTerminal,
              operation.fencedRetirement == nil,
              bleManager.isCurrentMapTransferHTTPStatusContext(context) else { return false }
        let admission = try await client.operationAdmission()
        try Task.checkCancellation()
        guard bleManager.isCurrentMapTransferHTTPStatusContext(context),
              let current = currentDeviceMapOperation, current.operationID == operation.operationID,
              current.appNamespace == BackgroundMapUploadSessionNamespace.identifier(
                bundleIdentifier: Bundle.main.bundleIdentifier),
              current.originalUploadIsFenced(unavailable: unavailable, admission: admission) else { return false }
#if os(iOS)
        _ = await BackgroundMapUploadCoordinator.shared.retireActiveUpload(
            mapID: current.mapID, sessionID: current.sessionID,
            deviceID: current.deviceID, operationID: current.operationID)
        let uploads = await BackgroundMapUploadCoordinator.shared.activeUploadActivity()
        guard !uploads.hasActiveTask else { return false }
#else
        guard !hasActiveBackgroundUpload else { return false }
#endif
        guard bleManager.isCurrentMapTransferHTTPStatusContext(context),
              let beforeCleanup = currentDeviceMapOperation,
              beforeCleanup.operationID == current.operationID,
              beforeCleanup.permitsFencedRetirement(unavailable: unavailable, admission: admission) else { return false }
        let cleanupRevision = bleManager.deviceTransferStatusRevision
        let cleared: Bool
#if HOST_TESTING
        if let cleanup = fencedRetirementCleanupForTesting {
            cleared = await cleanup(bleManager)
        } else {
            cleared = await deviceTransferManager.exitMapTransfer(bleManager: bleManager)
        }
#else
        cleared = await deviceTransferManager.exitMapTransfer(bleManager: bleManager)
#endif
        guard cleared, bleManager.isConnected, bleManager.isNavigationReady,
              bleManager.activeDeviceID == current.deviceID,
              bleManager.connectedDeviceID == current.deviceID,
              bleManager.transferConnectionEpoch == context.connectionEpoch,
              bleManager.deviceTransferStatusRevision > cleanupRevision,
              bleManager.deviceTransferMode.isEmpty,
              bleManager.deviceTransferSessionToken?.isEmpty != false else { return false }
        let proof = DeviceMapFencedRetirement(unavailable: unavailable, admission: admission,
            connectionEpoch: context.connectionEpoch,
            observationProcessID: DeviceMapOperationStore.observationProcessID,
            cleanupRevisionBefore: cleanupRevision,
            cleanupRevisionAfter: bleManager.deviceTransferStatusRevision, observedAt: Date())
        _ = try deviceMapOperationStore.retireFencedPrecommit(operationID: current.operationID,
            deviceID: current.deviceID, appNamespace: current.appNamespace, proof: proof)
        return true
    }

    func confirmActivatedMap(expectedMapId: String,
                             sessionId: String,
                             previousMapId: String?,
                             previousSessionId: String?,
                             previousSequence: UInt32?,
                             acceptedSequence: UInt32?,
                             client: MapTransferDeviceClient,
                             bleManager: BLEManager,
                             timeout: TimeInterval = OfflineMapDefaults.activationConfirmationTimeout,
                             pollIntervalNanoseconds: UInt64 = OfflineMapDefaults.activationPollIntervalNanoseconds,
                             now: () -> Date = Date.init,
                             sleep: (UInt64) async throws -> Void = {
                                 try await Task.sleep(nanoseconds: $0)
                             }) async throws -> MapActivationConfirmationResult {
        let startedAt = now()
        var deadline = startedAt.addingTimeInterval(timeout)
        var lastObservedState = "activation request accepted"
        var observedCurrentAttempt = false
        var lastProgress: MapActivationProgressPresentation?

        let confirmationDeviceID = bleManager.activeDeviceID
        let confirmationEpoch = bleManager.transferConnectionEpoch
        let confirmationHTTPContext = bleManager.captureMapTransferHTTPStatusContext()
        var consumedOperationObservation = bleManager.mapOperationObservationGeneration
        while now() < deadline {
            try Task.checkCancellation()
            if defaults.string(forKey: "offlineMap.deviceOperationID") != nil,
               currentDeviceMapOperation == nil {
                return .continuesOnDevice(lastState: "saved operation journal requires recovery")
            }
            guard confirmationDeviceID == bleManager.activeDeviceID else { return .continuesOnDevice(lastState: "device connection changed; exact result remains unconfirmed") }
            if let operation = currentDeviceMapOperation, operation.usesDurableProtocol,
               operation.mapID == expectedMapId && operation.sessionID == sessionId {
                guard operation.deviceID == confirmationDeviceID else {
                    return .continuesOnDevice(lastState: "device connection changed; exact result remains unconfirmed")
                }
                if operation.isRetiredUnknown { return .retiredUnknown }
                if operation.observation == "installed_confirmed", operation.lastReceipt?.phase == "installed" {
                    if bleManager.isCurrentMapTransferHTTPStatusContext(confirmationHTTPContext) {
                        await acknowledgeDurableResult(operation, client: client)
                    }
                    guard confirmationDeviceID == bleManager.activeDeviceID else {
                        return .continuesOnDevice(lastState: "device connection changed")
                    }
                    return .installed
                }
                if operation.isTerminal {
                    if bleManager.isCurrentMapTransferHTTPStatusContext(confirmationHTTPContext) {
                        await acknowledgeDurableResult(operation, client: client)
                    }
                    if operation.observation == "cancelled_before_commit" { return .cancelled }
                    throw OfflineMapPlatformError.mapActivationFailed(operation.lastReceipt?.phase ?? "failed")
                }
                // A saved terminal result above is durable evidence on its own;
                // live queries and controls still need the original link.
                guard bleManager.isConnected, bleManager.isNavigationReady,
                      confirmationEpoch == bleManager.transferConnectionEpoch else {
                    return .continuesOnDevice(lastState: "device connection changed; exact result remains unconfirmed")
                }
                if confirmationHTTPContext == nil, operation.lastReceipt?.phase != "accepted" {
                    // Precommit recovery needs a live pinned session to cancel
                    // or obtain the boot fence. BLE polling alone cannot settle
                    // it. Accepted work may still finish autonomously via BLE.
                    return .continuesOnDevice(lastState: "secure transfer session unavailable; exact result remains unconfirmed")
                }
                var receipt: DeviceMapOperationReceipt?
                var receivedHTTPReceipt = false
                if bleManager.isCurrentMapTransferHTTPStatusContext(confirmationHTTPContext) {
                    receipt = try? await client.operationStatus(operationID: operation.wireOperationID)
                    if !bleManager.isCurrentMapTransferHTTPStatusContext(confirmationHTTPContext) { receipt = nil }
                    receivedHTTPReceipt = receipt != nil
                }
                try Task.checkCancellation()
                guard confirmationDeviceID == bleManager.activeDeviceID,
                      bleManager.isConnected, bleManager.isNavigationReady,
                      confirmationEpoch == bleManager.transferConnectionEpoch else {
                    return .continuesOnDevice(lastState: "device connection changed; exact result remains unconfirmed")
                }
                // A replaced/revoked secure session cannot perform the saved
                // precommit control or boot-fence reads. Yield ownership instead
                // of polling the replacement BLE link until the ten-minute limit.
                // Keep the durable intent intact for a fresh recovery session.
                // Accepted work needs no session: the device installs and then
                // exits transfer mode itself, so its receipt arrives over BLE.
                if let confirmationHTTPContext, operation.lastReceipt?.phase != "accepted",
                   !bleManager.isCurrentMapTransferHTTPStatusContext(confirmationHTTPContext) {
                    return .continuesOnDevice(lastState: "secure transfer session changed; exact result remains unconfirmed")
                }
                if receipt == nil {
                    if bleManager.mapOperationConnectionEpoch == bleManager.transferConnectionEpoch,
                       bleManager.mapOperationObservationGeneration != consumedOperationObservation {
                        receipt = bleManager.mapOperationStatus
                        consumedOperationObservation = bleManager.mapOperationObservationGeneration
                    }
                    _ = bleManager.requestMapOperationStatus(operationID: operation.wireOperationID)
                }
                var observedRecord: DeviceMapOperationRecord?
                if receivedHTTPReceipt, let receipt, receipt.status == "result_unavailable",
                   let context = confirmationHTTPContext,
                   try await retireUnavailablePrecommitIfFenced(receipt, operation: operation,
                       client: client, bleManager: bleManager, context: context) {
                    return .retiredUnknown
                }
                if let receipt {
                    observedRecord = try recordDeviceOperationReceipt(receipt, bleManager: bleManager)
                }
                // A cancellation carries its complete saved identity and original
                // admission, so even a pre-manifest upload can be tombstoned.
                if observedRecord == nil, currentDeviceMapOperation?.nextControlAction == .cancel {
                    observedRecord = currentDeviceMapOperation
                }
                if var record = observedRecord {
                    if (record.nextControlAction == .commit || record.nextControlAction == .cancel),
                       bleManager.isCurrentMapTransferHTTPStatusContext(confirmationHTTPContext),
                       let controlled = try await advanceDurableMapControl(record, client: client,
                            bleManager: bleManager, connectionEpoch: confirmationEpoch) {
                        record = controlled
                    }
                    if record.isTerminal, bleManager.isCurrentMapTransferHTTPStatusContext(confirmationHTTPContext) {
                        await acknowledgeDurableResult(record, client: client)
                    }
                    guard confirmationDeviceID == bleManager.activeDeviceID else {
                        return .continuesOnDevice(lastState: "device connection changed; exact result remains unconfirmed")
                    }
                    switch record.observation {
                    case "installed_confirmed": return .installed
                    case "cancelled_before_commit": return .cancelled
                    case "failed_or_rolled_back":
                        throw OfflineMapPlatformError.mapActivationFailed(record.lastReceipt?.phase ?? "failed")
                    default: break
                    }
                }
                try await sleep(pollIntervalNanoseconds)
                continue
            }
            if let operation = currentDeviceMapOperation, !operation.usesDurableProtocol,
               operation.connectionEpoch != confirmationEpoch ||
                operation.observationProcessID != DeviceMapOperationStore.observationProcessID {
                return .continuesOnDevice(lastState: "legacy operation requires fresh recovery evidence")
            }
            guard confirmationEpoch == bleManager.transferConnectionEpoch else { return .continuesOnDevice(lastState: "device connection changed; exact result remains unconfirmed") }
            var receivedHTTPStatus = false
            do {
                let status = try await client.status()
                guard confirmationDeviceID == bleManager.activeDeviceID,
                      confirmationEpoch == bleManager.transferConnectionEpoch else { return .continuesOnDevice(lastState: "device connection changed; exact result remains unconfirmed") }
                receivedHTTPStatus = true
                guard let confirmationHTTPContext,
                      bleManager.applyAuthenticatedMapTransferStatus(status, context: confirmationHTTPContext) else {
                    return .continuesOnDevice(lastState: "authenticated transfer session changed")
                }
                let activation = status.activation
                updateActivationProgress(
                    status: activation?.status,
                    sessionID: activation?.sessionId,
                    step: activation?.step,
                    stepCount: activation?.steps,
                    percentage: activation?.progress
                )
                updateSavedMapDeviceState(
                    mapID: expectedMapId,
                    sessionID: sessionId,
                    reportedSessionID: activation?.sessionId,
                    sequence: activation?.sequence,
                    state: activation?.status ?? "idle",
                    step: activation?.step,
                    stepCount: activation?.steps,
                    progress: activation?.progress
                )
                if let activationProgress,
                   activationProgress != lastProgress {
                    lastProgress = activationProgress
                    deadline = now().addingTimeInterval(timeout)
                }
                let evaluation = MapActivationReconciler.evaluate(
                    expectedMapId: expectedMapId,
                    sessionId: sessionId,
                    previousMapId: previousMapId,
                    previousSessionId: previousSessionId,
                    previousSequence: previousSequence,
                    acceptedSequence: acceptedSequence,
                    observedCurrentAttempt: observedCurrentAttempt,
                    activeMapId: status.activeMapId,
                    activeSessionId: status.activeSessionId,
                    activationStatus: activation?.status,
                    activationSequence: activation?.sequence,
                    activationSessionId: activation?.sessionId,
                    activationMapId: activation?.mapId,
                    activationError: MapActivationFailureText.statusFailure(
                        code: activation?.error?.code, message: activation?.error?.message)
                )
                observedCurrentAttempt = evaluation.observedCurrentAttempt
                switch evaluation.decision {
                case .installed:
                    recordLegacyTerminalProof("installed_confirmed", mapID: expectedMapId, sessionID: sessionId, bleManager: bleManager)
                    return .installed
                case .failed(let message):
                    recordLegacyTerminalProof("failed_or_rolled_back", mapID: expectedMapId, sessionID: sessionId, bleManager: bleManager)
                    throw OfflineMapPlatformError.mapActivationFailed(message)
                case .pending(let state):
                    lastObservedState = state
                }
            } catch let error as OfflineMapPlatformError {
                if case .mapActivationFailed = error {
                    throw error
                }
                receivedHTTPStatus = false
                lastObservedState = "device Wi-Fi status unavailable: \(error.localizedDescription)"
            } catch {
                receivedHTTPStatus = false
                lastObservedState = "device Wi-Fi status unavailable"
            }

            if !receivedHTTPStatus {
                bleManager.requestMapTransferStatus()
                updateActivationProgress(
                    status: bleManager.mapTransferActivationStatus,
                    sessionID: bleManager.mapTransferActivationSessionId,
                    step: bleManager.mapTransferActivationStep,
                    stepCount: bleManager.mapTransferActivationStepCount,
                    percentage: bleManager.mapTransferActivationProgress
                )
                updateSavedMapDeviceState(
                    mapID: expectedMapId,
                    sessionID: sessionId,
                    reportedSessionID: bleManager.mapTransferActivationSessionId,
                    sequence: bleManager.mapTransferActivationSequence,
                    state: bleManager.mapTransferActivationStatus,
                    step: bleManager.mapTransferActivationStep,
                    stepCount: bleManager.mapTransferActivationStepCount,
                    progress: bleManager.mapTransferActivationProgress
                )
                if let activationProgress,
                   activationProgress != lastProgress {
                    lastProgress = activationProgress
                    deadline = now().addingTimeInterval(timeout)
                }
                let evaluation = MapActivationReconciler.evaluate(
                    expectedMapId: expectedMapId,
                    sessionId: sessionId,
                    previousMapId: previousMapId,
                    previousSessionId: previousSessionId,
                    previousSequence: previousSequence,
                    acceptedSequence: acceptedSequence,
                    observedCurrentAttempt: observedCurrentAttempt,
                    activeMapId: bleManager.mapTransferActiveMapId,
                    activeSessionId: bleManager.mapTransferActiveSessionId,
                    activationStatus: bleManager.mapTransferActivationStatus,
                    activationSequence: bleManager.mapTransferActivationSequence,
                    activationSessionId: bleManager.hasFreshMapTransferStatus
                        ? bleManager.mapTransferActivationSessionId : nil,
                    activationMapId: bleManager.mapTransferActivationMapId,
                    activationError: bleManager.mapTransferActivationError ??
                        bleManager.mapTransferLastError
                )
                observedCurrentAttempt = evaluation.observedCurrentAttempt
                switch evaluation.decision {
                case .installed:
                    recordLegacyTerminalProof("installed_confirmed", mapID: expectedMapId, sessionID: sessionId, bleManager: bleManager)
                    return .installed
                case .failed(let message):
                    recordLegacyTerminalProof("failed_or_rolled_back", mapID: expectedMapId, sessionID: sessionId, bleManager: bleManager)
                    throw OfflineMapPlatformError.mapActivationFailed(message)
                case .pending(let state):
                    lastObservedState = state
                }
            }

            statusMessage = activationProgress?.label ??
                String(localized: "activating \(displayName(forMapId: expectedMapId))")
            try await sleep(pollIntervalNanoseconds)
        }

        return .continuesOnDevice(
            lastState: lastObservedState
        )
    }

    /// Projects the device's activation as the progress of the transfer the
    /// summary names. The device reports every activation this way, also a
    /// switch to an installed map or an upload by another app, so only the
    /// session of a transfer that has not finished counts.
    private func updateActivationProgress(
        status: String?,
        sessionID: String?,
        step: Int?,
        stepCount: Int?,
        percentage: Int?
    ) {
        guard ["preparing", "uploading", "activating", "unconfirmed"].contains(lastTransferOutcome),
              let sessionID, !sessionID.isEmpty,
              sessionID == defaults.string(forKey: OfflineMapDefaults.lastTransferSessionIdKey) else {
            activationProgress = nil
            return
        }
        activationProgress = MapActivationProgressPresentation.make(
            status: status,
            step: step,
            stepCount: stepCount,
            percentage: percentage
        )
    }

    private func restoreLastTransferPresentation() {
        guard lastTransferOutcome == "unconfirmed",
              !lastTransferMapId.isEmpty,
              let url = lastTransferArtifactURL(mapID: lastTransferMapId),
              let metadata = SavedMapArtifactMetadataStore.load(for: url) else {
            return
        }
        if let operation = currentDeviceMapOperation, operation.usesDurableProtocol {
            if MapActivationProgressPresentation.shouldClear(
                forTransferOutcome: lastTransferOutcome,
                durableObservation: operation.observation
            ) {
                activationProgress = nil
                statusMessage = String(localized: "Map upload result unknown. Waiting for the device's saved result.")
                return
            }
            if operation.lastReceipt?.phase == "accepted" {
                activationProgress = nil
                statusMessage = String(localized: "Device accepted this map. Waiting for installation to finish.")
                return
            }
            if operation.cancellationRequestedAt != nil {
                activationProgress = nil
                statusMessage = String(localized: "Cancellation requested. Waiting for the device's saved result.")
                return
            }
            if operation.lastReceipt?.phase == "prepared" {
                activationProgress = nil
                statusMessage = String(localized: "Map prepared. Waiting to confirm installation.")
                return
            }
        }
        activationProgress = MapActivationProgressPresentation.make(
            status: metadata.lastDeviceState,
            step: metadata.lastDeviceStep,
            stepCount: metadata.lastDeviceStepCount,
            percentage: metadata.lastDeviceProgress
        )
        let sessionID = defaults.string(
            forKey: OfflineMapDefaults.lastTransferSessionIdKey
        ) ?? ""
        if metadata.lastDeviceStep ?? 0 <= 1,
           let upload = BackgroundMapUploadStateStore.latest(
               mapID: lastTransferMapId,
               sessionID: sessionID,
               defaults: defaults
           ),
           currentDeviceMapOperation?.usesDurableProtocol != true ||
                upload.descriptor.operationID == currentDeviceMapOperation?.operationID,
           let percentage = MapUploadProgressReconciler.percentage(
               retryTransportPercentage: upload.percentage,
               durableDevicePercentage: metadata.lastDeviceProgress
           ) {
            activationProgress = MapActivationProgressPresentation(
                step: 1,
                stepCount: 3,
                percentage: percentage
            )
            if upload.completedAt == nil {
                statusMessage = String(localized: "Map upload continues on device")
            } else if upload.succeeded == true {
                statusMessage = String(localized: "Activation continues on device")
            } else {
                statusMessage = String(localized: "Map upload paused. Tap Upload to resume.")
            }
            return
        }
        switch metadata.lastDeviceState {
        case "receiving":
            statusMessage = String(localized: "Map upload continues on device")
        case "paused":
            statusMessage = String(localized: "Map upload paused. Tap Upload to resume.")
        case "finalizing", "ready", "activating", "recovering":
            statusMessage = String(localized: "Activation continues on device")
        case "failed":
            statusMessage = String(localized: "Map installation needs attention")
        default:
            statusMessage = String(localized: "Checking device map transfer")
        }
    }

    private func refreshBackgroundUploadActivity() {
#if os(iOS)
        Task { @MainActor [weak self] in
            let active = await BackgroundMapUploadCoordinator.shared
                .activeUploadActivity()
            self?.hasActiveBackgroundUpload = active.hasActiveTask
        }
#endif
    }

    private func pollActivationReconciliation(bleManager: BLEManager) {
        // Foreground entry/recovery owns status and control while busy. A second
        // BLE poller can queue stale snapshots over its authenticated handshake.
        guard bleManager.isNavigationReady, !isDeviceTransferBusy else { return }
        bleManager.requestMapTransferStatus()
        reconcileLastTransfer(bleManager: bleManager)
    }

    private func startActivationReconciliationMonitor(bleManager: BLEManager) {
        guard activationReconciliationTask == nil,
              lastTransferOutcome == "unconfirmed" else {
            return
        }
        activationReconciliationTask = Task { @MainActor [weak self, weak bleManager] in
            while !Task.isCancelled,
                  let self,
                  let bleManager,
                  self.lastTransferOutcome == "unconfirmed" {
                self.pollActivationReconciliation(bleManager: bleManager)
                try? await Task.sleep(
                    nanoseconds: OfflineMapDefaults.activationPollIntervalNanoseconds
                )
            }
            self?.activationReconciliationTask = nil
        }
    }

    private func recordTransfer(mapId: String,
                                sessionId: String,
                                previousMapId: String?,
                                previousSessionId: String?,
                                previousSequence: UInt32?,
                                outcome: String,
                                connectionEpoch: UInt64?,
                                bootID: String? = nil,
                                protocolVersion: Int = 1,
                                streamFormatVersion: Int? = nil,
                                artifactURL: URL? = nil,
                                updateOperationRecord: Bool = true) {
        lastTransferObservedIdleOnAnotherMap = false
        lastTransferConnectionEpoch = connectionEpoch
        lastTransferBootID = connectionEpoch == nil ? nil : bootID
        lastTransferMapId = mapId
        defaults.set(mapId, forKey: OfflineMapDefaults.lastTransferMapIdKey)
        defaults.set(sessionId, forKey: OfflineMapDefaults.lastTransferSessionIdKey)
        defaults.set(previousMapId ?? "", forKey: OfflineMapDefaults.lastTransferPreviousMapIdKey)
        defaults.set(previousSessionId ?? "", forKey: OfflineMapDefaults.lastTransferPreviousSessionIdKey)
        defaults.set(protocolVersion, forKey: OfflineMapDefaults.lastTransferProtocolKey)
        if let streamFormatVersion {
            defaults.set(streamFormatVersion, forKey: OfflineMapDefaults.lastTransferStreamFormatKey)
        } else {
            defaults.removeObject(forKey: OfflineMapDefaults.lastTransferStreamFormatKey)
        }
        if let artifactURL {
            defaults.set(
                artifactURL.lastPathComponent,
                forKey: OfflineMapDefaults.lastTransferArtifactFilenameKey
            )
        }
        if outcome == "uploading" {
            defaults.removeObject(
                forKey: OfflineMapDefaults.lastTransferBackgroundTaskIDKey
            )
            clearSavedMapBackgroundTask(mapID: mapId)
        }
        defaults.removeObject(forKey: OfflineMapDefaults.lastTransferAcceptedSequenceKey)
        if let previousSequence {
            defaults.set(Int(previousSequence), forKey: OfflineMapDefaults.lastTransferPreviousSequenceKey)
        } else {
            defaults.removeObject(forKey: OfflineMapDefaults.lastTransferPreviousSequenceKey)
        }
        updateSavedMapTransferMetadata(
            mapID: mapId,
            protocolVersion: protocolVersion,
            streamFormatVersion: streamFormatVersion,
            sessionID: sessionId,
            outcome: outcome
        )
        updateLastTransferOutcome(outcome, updateOperationRecord: updateOperationRecord)
    }

    private func previousConfirmedSelection(bleManager: BLEManager) -> DeviceMapConfirmedSelectionSnapshot? {
        guard bleManager.isConnected, let deviceID = bleManager.activeDeviceID,
              bleManager.connectedDeviceID == deviceID,
              let selected = bleManager.activeDeviceMap else { return nil }
        let health = bleManager.mapSelectionHealth
        let confirmed: Bool
        if let health {
            confirmed = health.state == "ready" && health.mapID == selected.mapID &&
                health.sessionID == (selected.sessionID ?? "")
        } else {
            // Legacy firmware requires an exact terminal selection, never an
            // idle or pending pointer by itself.
            confirmed = bleManager.mapTransferActivationStatus == "installed" &&
                bleManager.mapTransferActivationMapId == selected.mapID &&
                selected.sessionID != nil &&
                bleManager.mapTransferActivationSessionId == selected.sessionID
        }
        let observation = DeviceMapConfirmedSelectionSnapshot(deviceID: deviceID,
            mapID: selected.mapID, sessionID: selected.sessionID,
            manifestReceipt: selected.manifestReceipt, root: health?.root,
            operationID: health.flatMap { $0.operationID.isEmpty ? nil : $0.operationID },
            healthBootID: health?.bootID, healthRevision: health?.revision,
            connectionEpoch: bleManager.transferConnectionEpoch,
            observationProcessID: DeviceMapOperationStore.observationProcessID, observedAt: Date())
        return DeviceMapConfirmedSelectionSnapshot.capture(observation,
            currentDeviceID: bleManager.connectedDeviceID, currentEpoch: bleManager.transferConnectionEpoch,
            currentProcessID: DeviceMapOperationStore.observationProcessID,
            hasFreshStatus: bleManager.hasFreshMapTransferStatus, isConfirmed: confirmed,
            isUnconfirmed: isUnconfirmedTransferIdentity(mapID: selected.mapID, sessionID: selected.sessionID))
    }

    private func recordLegacyTerminalProof(_ outcome: String, mapID: String, sessionID: String, bleManager: BLEManager) {
        guard bleManager.isConnected, let deviceID = bleManager.activeDeviceID,
              bleManager.connectedDeviceID == deviceID,
              var record = currentDeviceMapOperation, record.mapID == mapID, record.sessionID == sessionID,
              record.confirmLegacyTerminal(outcome: outcome, deviceID: deviceID,
                connectionEpoch: bleManager.transferConnectionEpoch,
                processID: DeviceMapOperationStore.observationProcessID,
                currentBootID: bleManager.mapTransferBootID) else { return }
        try? self.deviceMapOperationStore.save(record)
    }

    /// Settles the transfer of one map version. The summary may describe
    /// another transfer by now; its outcome is not this one's to change.
    private func settleTransfer(_ outcome: String, mapID: String, sessionID: String) {
        guard lastTransferMapId == mapID,
              defaults.string(forKey: OfflineMapDefaults.lastTransferSessionIdKey) == sessionID else { return }
        updateLastTransferOutcome(outcome)
    }

    /// Changes the outcome of whichever transfer the summary names. Code that
    /// works on a particular map uses `settleTransfer` instead.
    private func updateLastTransferOutcome(_ requestedOutcome: String, updateOperationRecord: Bool = true) {
        let outcome: String = {
            if defaults.string(forKey: "offlineMap.deviceOperationID") != nil,
               currentDeviceMapOperation == nil, ["installed", "failed"].contains(requestedOutcome) { return "unconfirmed" }
            guard let record = currentDeviceMapOperation, record.mapID == lastTransferMapId,
                  record.usesDurableProtocol else { return requestedOutcome }
            if record.isRetiredUnknown { return "unknown" }
            if requestedOutcome == "installed", record.observation != "installed_confirmed" { return "unconfirmed" }
            if requestedOutcome == "failed", !record.isTerminal { return "unconfirmed" }
            return requestedOutcome
        }()
        if updateOperationRecord, var record = currentDeviceMapOperation,
           record.mapID == lastTransferMapId, !record.isRetiredUnknown {
            if !record.usesDurableProtocol && ["installed", "failed"].contains(requestedOutcome) {
                record.observation = requestedOutcome == "installed" ? "installed_confirmed" : "failed_or_rolled_back"
            } else if requestedOutcome == "unconfirmed", !record.isTerminal, record.lastReceipt?.phase != "accepted" {
                record.observation = "result_unknown"
            }
            // Persistence failure cannot manufacture a successful durable result.
            try? self.deviceMapOperationStore.save(record)
        }
        let changed = lastTransferOutcome != outcome
        lastTransferOutcome = outcome
        defaults.set(outcome, forKey: OfflineMapDefaults.lastTransferOutcomeKey)
        if outcome == "failed" {
            statusMessage = String(localized: "Map installation failed")
        } else if outcome == "cancelled" {
            statusMessage = String(localized: "Map upload cancelled before installation")
        }
        if changed {
            diagnosticsRecorder?.record(
                category: .map,
                event: "transfer_outcome",
                fields: ["mapId": lastTransferMapId, "outcome": outcome]
            )
        }
        if MapActivationProgressPresentation.shouldClear(
            forTransferOutcome: outcome,
            durableObservation: currentDeviceMapOperation?.observation
        ) {
            activationProgress = nil
        }
        if !lastTransferMapId.isEmpty {
            let protocolVersion = defaults.object(
                forKey: OfflineMapDefaults.lastTransferProtocolKey
            ) as? NSNumber
            let streamFormatVersion = defaults.object(
                forKey: OfflineMapDefaults.lastTransferStreamFormatKey
            ) as? NSNumber
            let sessionID = defaults.string(
                forKey: OfflineMapDefaults.lastTransferSessionIdKey
            )
            updateSavedMapTransferMetadata(
                mapID: lastTransferMapId,
                protocolVersion: protocolVersion?.intValue,
                streamFormatVersion: streamFormatVersion?.intValue,
                sessionID: sessionID,
                outcome: outcome
            )
        }
        if outcome != "unconfirmed" {
            lastTransferObservedIdleOnAnotherMap = false
            activationReconciliationTask?.cancel()
            activationReconciliationTask = nil
        }
    }

    private func invalidateLastTransferForDeletedArtifact() {
        activationReconciliationTask?.cancel()
        activationReconciliationTask = nil
        for key in [
            OfflineMapDefaults.lastTransferMapIdKey,
            OfflineMapDefaults.lastTransferSessionIdKey,
            OfflineMapDefaults.lastTransferPreviousMapIdKey,
            OfflineMapDefaults.lastTransferPreviousSessionIdKey,
            OfflineMapDefaults.lastTransferPreviousSequenceKey,
            OfflineMapDefaults.lastTransferAcceptedSequenceKey,
            OfflineMapDefaults.lastTransferOutcomeKey,
            OfflineMapDefaults.lastTransferProtocolKey,
            OfflineMapDefaults.lastTransferStreamFormatKey,
            OfflineMapDefaults.lastTransferArtifactFilenameKey,
            OfflineMapDefaults.lastTransferBackgroundTaskIDKey,
        ] {
            defaults.removeObject(forKey: key)
        }
        lastTransferMapId = ""
        lastTransferOutcome = ""
        lastTransferObservedIdleOnAnotherMap = false
        transferProgress = 0
        activationProgress = nil
        statusMessage = ""
    }

    func updateSavedMapTransferMetadata(
        mapID: String,
        protocolVersion: Int?,
        streamFormatVersion: Int?,
        sessionID: String?,
        outcome: String
    ) {
        for url in transferArtifactURLs(mapID: mapID) {
            guard var metadata = SavedMapArtifactMetadataStore.load(for: url) else { continue }
            let mergeIdentityChanged =
                metadata.lastTransferProtocol != protocolVersion ||
                metadata.lastTransferSessionID != sessionID ||
                metadata.expectedActiveMapID != mapID ||
                metadata.expectedActiveSessionID != sessionID
            metadata.lastTransferProtocol = protocolVersion
            metadata.lastTransferStreamFormat = streamFormatVersion
            metadata.lastTransferSessionID = sessionID
            metadata.expectedActiveMapID = mapID
            metadata.expectedActiveSessionID = sessionID
            metadata.lastTransferOutcome = outcome
            try? SavedMapArtifactMetadataStore.save(metadata, for: url)
            if mergeIdentityChanged {
                refreshCachedMapRecord(for: url)
            }
        }
    }

    func refreshCachedMapRecord(for packURL: URL) {
        guard let index = cachedMapRecords.firstIndex(where: {
            $0.packURL.standardizedFileURL == packURL.standardizedFileURL
        }) else {
            return
        }
        let record = cachedMapRecord(for: packURL)
        if record != cachedMapRecords[index] {
            cachedMapRecords[index] = record
        }
    }

    private func saveCatalogPresentationMetadata(_ metadata: SavedMapArtifactMetadata, for packURL: URL) throws {
        try SavedMapArtifactMetadataStore.save(metadata, for: packURL)
        refreshCachedMapRecord(for: packURL)
    }

    /// Saves what the device reports about one map's transfer. A report that
    /// names another session says nothing about it; an idle device names none.
    private func updateSavedMapDeviceState(
        mapID: String,
        sessionID: String,
        reportedSessionID: String?,
        sequence: UInt32?,
        state: String,
        step: Int?,
        stepCount: Int?,
        progress: Int?
    ) {
        if let reportedSessionID, !reportedSessionID.isEmpty, reportedSessionID != sessionID { return }
        for url in transferArtifactURLs(mapID: mapID) {
            guard var metadata = SavedMapArtifactMetadataStore.load(for: url) else { continue }
            if metadata.lastDeviceSequence == sequence,
               metadata.lastDeviceState == state,
               metadata.lastDeviceStep == step,
               metadata.lastDeviceStepCount == stepCount,
               metadata.lastDeviceProgress == progress {
                continue
            }
            metadata.lastDeviceSequence = sequence
            metadata.lastDeviceState = state
            metadata.lastDeviceStep = step
            metadata.lastDeviceStepCount = stepCount
            metadata.lastDeviceProgress = progress
            try? SavedMapArtifactMetadataStore.save(metadata, for: url)
        }
    }

    private func recordBackgroundUploadTask(_ taskID: Int, mapID: String) {
        defaults.set(taskID, forKey: OfflineMapDefaults.lastTransferBackgroundTaskIDKey)
        for url in transferArtifactURLs(mapID: mapID) {
            guard var metadata = SavedMapArtifactMetadataStore.load(for: url) else { continue }
            metadata.lastBackgroundTaskID = taskID
            try? SavedMapArtifactMetadataStore.save(metadata, for: url)
        }
    }

    private func clearSavedMapBackgroundTask(mapID: String) {
        for url in transferArtifactURLs(mapID: mapID) {
            guard var metadata = SavedMapArtifactMetadataStore.load(for: url) else { continue }
            metadata.lastBackgroundTaskID = nil
            try? SavedMapArtifactMetadataStore.save(metadata, for: url)
        }
    }

    private func displayNameForCurrentJob() -> String {
        SavedMapDisplayNamePolicy.resolve(
            artifactDisplayName: nil,
            sourceRegionName: currentJob?.sourceRegion?.name,
            mapID: currentJob?.mapId
        )
    }

    private func persistPackDisplayNames() {
        defaults.set(packDisplayNames, forKey: OfflineMapDefaults.packDisplayNamesKey)
    }

    private func cachedTopographyCompanionURL(
        associationID: String
    ) throws -> URL {
        guard let filename = SavedTopographyCompanionStorage.filename(
            mapEntryID: associationID
        ) else {
            throw OfflineMapCatalogError.invalidResponse
        }
        return try cachedPackDirectory().appendingPathComponent(filename)
    }

    /// Saves a verified map and, when its signed manifest declares contours,
    /// the companion it was verified with as one unit. The saved map pair is
    /// the commit point: the staged companion is finalized only by recovery
    /// against the saved map, so success, failure and relaunch share one rule.
    private func saveDownloadedMap(
        at temporaryURL: URL,
        destination: URL,
        metadata: SavedMapArtifactMetadata,
        mapID: String,
        fileExtension: String,
        obsoleteDestination: URL? = nil,
        topography: (
            temporaryURL: URL,
            association: SavedTopographyCompanionAssociation
        )?
    ) throws {
        guard (metadata.topography != nil) == (topography != nil),
              metadata.topographyCompanion == topography?.association.receipt else {
            try? FileManager.default.removeItem(at: temporaryURL)
            if let topography {
                try? FileManager.default.removeItem(at: topography.temporaryURL)
            }
            throw OfflineMapTopographyCompanionError.mismatched
        }
        let directory = destination.deletingLastPathComponent()
        let previous = SavedMapArtifactMetadataStore.load(for: destination)
        if let topography {
            do {
                try stageTopographyCompanion(
                    at: topography.temporaryURL,
                    destination: try cachedTopographyCompanionURL(
                        associationID: topography.association.receipt.mapEntryID
                    ),
                    association: topography.association,
                    mapArtifactFilename: destination.lastPathComponent
                )
            } catch {
                try? FileManager.default.removeItem(at: temporaryURL)
                try? FileManager.default.removeItem(at: topography.temporaryURL)
                throw error
            }
        }
        do {
            try replaceDownloadedArtifact(
                at: temporaryURL,
                destination: destination,
                metadata: metadata,
                mapID: mapID,
                fileExtension: fileExtension,
                obsoleteDestination: obsoleteDestination
            )
        } catch {
            // The staged companion survives only if the new map pair committed.
            try? SavedTopographyCompanionReplacementJournal
                .recoverBoundToSavedMaps(in: directory)
            throw error
        }
        if let companion = metadata.topographyCompanion {
            // The map committed, so recovery keeps its bound companion; a
            // failure here is repeated by launch recovery with the same result.
            try? SavedTopographyCompanionReplacementJournal
                .recoverBoundToSavedMaps(in: directory)
            defaults.set(
                companion.mapEntryID,
                forKey: OfflineMapDefaults.activeTopographyAssociationKey
            )
        }
        if let superseded = previous?.topographyCompanion,
           superseded.mapEntryID != metadata.topographyCompanion?.mapEntryID,
           let companionURL = try? cachedTopographyCompanionURL(
            associationID: superseded.mapEntryID
           ),
           SavedTopographyCompanionStorage.load(
            for: companionURL,
            expectedMapEntryID: superseded.mapEntryID,
            expectedMapContentReceipt: superseded.mapContentReceipt,
            expectedStreamArtifactSHA256: previous?.primaryArtifact?.sha256 ?? ""
           ) != nil {
            try? SavedTopographyCompanionStorage.delete(for: companionURL)
        }
    }

    private func stageTopographyCompanion(
        at temporaryURL: URL,
        destination: URL,
        association: SavedTopographyCompanionAssociation,
        mapArtifactFilename: String
    ) throws {
        let directory = destination.deletingLastPathComponent()
        var journal = try SavedTopographyCompanionReplacementJournal.begin(
            at: destination,
            mapArtifactFilename: mapArtifactFilename,
            streamArtifactSHA256: association.streamArtifactSHA256
        )
        let backup = journal.backup(in: directory)
        let associationURL = SavedTopographyCompanionStorage.associationURL(
            for: destination
        )
        let associationBackup = SavedTopographyCompanionStorage.associationURL(
            for: backup
        )
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.moveItem(at: destination, to: backup)
                try SavedTopographyCompanionReplacementJournal.sync(directory)
            }
            if FileManager.default.fileExists(atPath: associationURL.path) {
                try FileManager.default.moveItem(
                    at: associationURL,
                    to: associationBackup
                )
                try SavedTopographyCompanionReplacementJournal.sync(directory)
            }
            try FileManager.default.moveItem(at: temporaryURL, to: destination)
            try SavedTopographyCompanionStorage.save(
                association,
                for: destination
            )
            try SavedTopographyCompanionReplacementJournal.sync(destination)
            try SavedTopographyCompanionReplacementJournal.sync(associationURL)
            try SavedTopographyCompanionReplacementJournal.sync(directory)
            journal.staged = true
            try journal.save(in: directory)
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            try? SavedTopographyCompanionReplacementJournal
                .recoverBoundToSavedMaps(in: directory)
            throw error
        }
    }

    private func deleteTopographyCompanions(
        matching metadata: SavedMapArtifactMetadata?
    ) throws {
        guard let receipt = metadata?.topographyCompanion,
              let companionURL = try? cachedTopographyCompanionURL(
                associationID: receipt.mapEntryID
              ),
              let association = SavedTopographyCompanionStorage.load(
                for: companionURL,
                expectedMapEntryID: receipt.mapEntryID,
                expectedMapContentReceipt: receipt.mapContentReceipt,
                expectedStreamArtifactSHA256:
                    metadata?.primaryArtifact?.sha256 ?? ""
              ),
              association.receipt == receipt else {
            return
        }
        try SavedTopographyCompanionStorage.delete(for: companionURL)
    }

    /// The companion state the iPhone contour overlay shows, derived only from
    /// downloaded saved maps; display switches never regenerate a map.
    var topographyCompanionSelection: SavedTopographyCompanionSelection {
        guard let directory = try? cachedPackDirectory() else {
            return .none
        }
        return SavedTopographyCompanionSelection.select(
            cachedMapRecords.compactMap {
                SavedMapArtifactMetadataStore.load(for: $0.packURL)
            },
            in: directory,
            preferredAssociationID: defaults.string(
                forKey: OfflineMapDefaults.activeTopographyAssociationKey
            )
        )
    }

#if canImport(UIKit) && canImport(MapKit)
    func load3DTerrain() async throws -> [TerrainGrid] {
        switch topographyCompanionSelection {
        case .none:
            return []
        case .unavailable:
            throw TopographyCompanionError.receipt
        case .ready(_, let url, let association):
            let overlay: BicinoTopographyTileOverlay
            if let current = topographyOverlay as? BicinoTopographyTileOverlay,
               current.receipt == association.receipt {
                overlay = current
            } else {
                overlay = try await BicinoTopographyTileOverlay.open(url: url, receipt: association.receipt)
            }
            guard overlay.hasTerrainFeatures else { return [] }
            return try await overlay.terrain(near: overlay.coordinate)
        }
    }

    private func reloadTopographyOverlay() {
        topographyOverlayGeneration = UUID()
        let generation = topographyOverlayGeneration
        topographyOverlayTask?.cancel()
        topographyOverlayTask = nil
        guard topographicMapsEnabled else {
            topographyOverlay = nil
            topographyOverlayStatus = String(localized: "Topographic contours are turned off.")
            return
        }
        guard (try? cachedPackDirectory()) != nil else {
            topographyOverlay = nil
            topographyOverlayStatus = String(localized: "Topographic map storage is unavailable.")
            return
        }
        let selected: (URL, SavedTopographyCompanionAssociation)
        switch topographyCompanionSelection {
        case .none:
            topographyOverlay = nil
            topographyOverlayStatus =
                String(localized: "Download a topographic map to show offline contours.")
            return
        case .unavailable:
            topographyOverlay = nil
            topographyOverlayStatus =
                String(localized: "The saved map's contour file is missing or outdated. Download the map again to show offline contours.")
            return
        case .ready(_, let companionURL, let association):
            selected = (companionURL, association)
        }
        topographyOverlayStatus = String(localized: "Verifying topographic contours…")
        topographyOverlayTask = Task { [weak self] in
            do {
                let overlay = try await BicinoTopographyTileOverlay.open(
                    url: selected.0,
                    receipt: selected.1.receipt
                )
                try Task.checkCancellation()
                guard let self,
                      self.topographyOverlayGeneration == generation else {
                    return
                }
                self.topographyOverlay = overlay
                self.topographyOverlayStatus =
                    String(localized: "Offline contours are shown for the selected saved map.")
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      self.topographyOverlayGeneration == generation else {
                    return
                }
                self.topographyOverlay = nil
                self.topographyOverlayStatus =
                    String(localized: "The saved contour file could not be verified. Download the map again to show offline contours.")
            }
        }
    }
#endif

    private func cachedPackURL(mapId: String) throws -> URL {
        let bmap = try cachedPackURL(mapId: mapId, fileExtension: "bmap")
        if FileManager.default.fileExists(atPath: bmap.path) {
            return bmap
        }
        return try cachedPackURL(mapId: mapId, fileExtension: "zip")
    }

    private func cachedPackURL(mapId: String, fileExtension: String) throws -> URL {
        let directory = try cachedPackDirectory()
        return directory.appendingPathComponent("\(mapId).\(fileExtension)")
    }

    private func lastTransferArtifactURL(mapID: String) -> URL? {
        guard !mapID.isEmpty else { return nil }
        if let filename = defaults.string(
            forKey: OfflineMapDefaults.lastTransferArtifactFilenameKey
        ) {
            guard !filename.isEmpty,
                  URL(fileURLWithPath: filename).lastPathComponent == filename,
                  let directory = try? cachedPackDirectory() else {
                return nil
            }
            let candidate = directory.appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: candidate.path),
               savedMapID(for: candidate) == mapID {
                return candidate
            }
            return nil
        }
        for fileExtension in ["bmap", "zip"] {
            guard let candidate = try? cachedPackURL(
                mapId: mapID,
                fileExtension: fileExtension
            ) else { continue }
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return cachedMapRecords.first(where: { $0.mapID == mapID })?.packURL
    }

    private func transferArtifactURLs(mapID: String) -> [URL] {
        if defaults.string(
            forKey: OfflineMapDefaults.lastTransferArtifactFilenameKey
        ) != nil {
            return lastTransferArtifactURL(mapID: mapID).map { [$0] } ?? []
        }
        if let exact = lastTransferArtifactURL(mapID: mapID) {
            return [exact]
        }
        return cachedMapRecords
            .filter { $0.mapID == mapID }
            .map(\.packURL)
    }

    private func cachedCatalogPackURL(
        mapEntryID: String,
        fileExtension: String
    ) throws -> URL {
        guard let filename = OfflineMapCatalogLocalArtifactPolicy.filename(
            mapEntryID: mapEntryID,
            fileExtension: fileExtension
        ) else {
            throw OfflineMapCatalogError.invalidResponse
        }
        return try cachedPackDirectory().appendingPathComponent(filename)
    }

    private func cachedPackDirectory() throws -> URL {
        if let cacheDirectoryOverride {
            try FileManager.default.createDirectory(
                at: cacheDirectoryOverride,
                withIntermediateDirectories: true
            )
            try SavedTopographyCompanionReplacementJournal.recoverBoundToSavedMaps(
                in: cacheDirectoryOverride
            )
            return cacheDirectoryOverride
        }
        let directory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("OfflineMapPacks", isDirectory: true)
        let legacy = try FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        ).appendingPathComponent("OfflineMapPacks", isDirectory: true)
        let prepared = try SavedMapStorageDirectory.prepare(
            directory: directory,
            legacy: legacy
        )
        try SavedTopographyCompanionReplacementJournal.recoverBoundToSavedMaps(
            in: prepared
        )
        return prepared
    }

    private func deleteCompatibilityArtifacts(mapID: String) throws {
        let directory = try cachedPackDirectory()
            .appendingPathComponent("Compatibility", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        for url in files where url.pathExtension.lowercased() == "zip" {
            guard SavedMapArtifactMetadataStore.load(for: url)?.mapID == mapID else { continue }
            try FileManager.default.removeItem(at: url)
            try SavedMapArtifactMetadataStore.delete(for: url)
        }
    }

    private func refreshCachedPacks() {
        do {
            let directory = try cachedPackDirectory()
            let packURLs = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
            .filter { ["bmap", "zip"].contains($0.pathExtension.lowercased()) }
            .sorted { lhs, rhs in
                let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lhsDate > rhsDate
            }
#if canImport(UIKit)
            var activePreviewKeys = Set(packURLs.map(previewCacheKey))
            for map in currentInstalledDeviceMaps {
                if let descriptor = map.previewDescriptor {
                    activePreviewKeys.insert(devicePreviewCacheKey(for: descriptor))
                }
            }
            if let currentActiveDeviceMap {
                activePreviewKeys.insert(
                    devicePreviewCacheKey(for: currentActiveDeviceMap)
                )
            }
            for key in Array(packPreviewImages.keys) where !activePreviewKeys.contains(key) {
                packPreviewImages.removeValue(forKey: key)
            }
            for key in Array(detailPreviewImages.keys) where !activePreviewKeys.contains(key) {
                removeDetailPreviewImage(forKey: key)
            }
            for key in Array(previewLoadTasks.keys) where !activePreviewKeys.contains(key) {
                previewLoadTasks.removeValue(forKey: key)?.cancel()
                previewLoadRegistry.invalidate(key)
            }
            for key in detailPreviewLoadingKeys where !activePreviewKeys.contains(key) {
                detailPreviewLoadRegistry.invalidate(key)
            }
            detailPreviewLoadingKeys.formIntersection(activePreviewKeys)
            unavailablePackPreviews.formIntersection(activePreviewKeys)
            unavailableDetailPreviews.formIntersection(activePreviewKeys)
#endif
            cacheDefaultDisplayNames(for: packURLs)
            cachedMapRecords = packURLs.map(cachedMapRecord)
            cachedPackURLs = packURLs
#if canImport(UIKit) && canImport(MapKit)
            reloadTopographyOverlay()
#endif
        } catch {
#if canImport(UIKit)
            for task in previewLoadTasks.values {
                task.cancel()
            }
            previewLoadTasks.removeAll()
            previewLoadRegistry.removeAll()
            packPreviewImages.removeAll()
            detailPreviewLoadRegistry.removeAll()
            detailPreviewImages.removeAll()
            detailPreviewAccessOrder.removeAll()
            detailPreviewLoadingKeys.removeAll()
            unavailablePackPreviews.removeAll()
            unavailableDetailPreviews.removeAll()
#endif
            cachedPackURLs = []
            cachedMapRecords = []
#if canImport(UIKit) && canImport(MapKit)
            reloadTopographyOverlay()
#endif
        }
    }

#if canImport(UIKit)
    private func previewCacheKey(for packURL: URL) -> String {
        packURL.standardizedFileURL.path
    }

    private func devicePreviewCacheKey(
        for descriptor: DeviceActiveMapDescriptor
    ) -> String {
        "device:\(descriptor.previewFilename)"
    }

    private func invalidateCachedPreview(for packURL: URL) {
        let key = previewCacheKey(for: packURL)
        previewLoadRegistry.invalidate(key)
        previewLoadTasks.removeValue(forKey: key)?.cancel()
        packPreviewImages.removeValue(forKey: key)
        unavailablePackPreviews.remove(key)
        detailPreviewLoadRegistry.invalidate(key)
        removeDetailPreviewImage(forKey: key)
        detailPreviewLoadingKeys.remove(key)
        unavailableDetailPreviews.remove(key)
        try? SavedMapSnapshotPreviewStore.delete(for: packURL)
        try? SavedMapDetailPreviewStore.delete(for: packURL)
    }
#else
    private func invalidateCachedPreview(for packURL: URL) {}
#endif

    private func cacheDefaultDisplayNames(for packURLs: [URL]) {
        var didChange = false
        for packURL in packURLs {
            let metadata = SavedMapArtifactMetadataStore.load(for: packURL)
            let existing = packDisplayNames[packURL.lastPathComponent]
            if existing?.isEmpty != false,
               metadata?.userDefinedDisplayName == true,
               let userName = metadata?.displayName,
               !userName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                packDisplayNames[packURL.lastPathComponent] = userName
                didChange = true
                continue
            }
            let needsDefault = existing?.isEmpty != false ||
                (metadata?.userDefinedDisplayName != true &&
                    SavedMapDisplayNamePolicy.isGeneratedGenericName(existing))
            guard needsDefault else { continue }
            guard let displayName = manifestDisplayName(for: packURL) else { continue }
            packDisplayNames[packURL.lastPathComponent] = displayName
            if var metadata, metadata.userDefinedDisplayName != true {
                metadata.displayName = displayName
                try? SavedMapArtifactMetadataStore.save(metadata, for: packURL)
            }
            didChange = true
        }
        if didChange {
            persistPackDisplayNames()
        }
    }

    private func manifestDisplayName(for packURL: URL) -> String? {
        if let displayName = SavedMapDisplayNamePolicy.preferred(
            SavedMapArtifactMetadataStore.load(for: packURL)?.displayName
        ) {
            return displayName
        }
        guard let manifest = OfflineMapPackPreviewReader.manifest(for: packURL) else {
            return nil
        }
        if let displayName = SavedMapDisplayNamePolicy.preferred(manifest.displayName) {
            return displayName
        }
        if let sourceName = SavedMapDisplayNamePolicy.preferred(manifest.source?.name) {
            return sourceName
        }
        let sourceCandidates = [
            manifest.source?.url.flatMap { URL(string: $0)?.lastPathComponent },
            manifest.source?.region
        ]
        for candidate in sourceCandidates {
            if let sourceName = SavedMapDisplayNamePolicy.preferredSourceName(candidate) {
                return sourceName
            }
        }
        return nil
    }

    private func savedMapID(for packURL: URL) -> String {
        SavedMapArtifactMetadataStore.load(for: packURL)?.mapID ??
            packURL.deletingPathExtension().lastPathComponent
    }

    private func cachedMapRecord(for packURL: URL) -> SavedMapLocalRecord {
        let metadata = SavedMapArtifactMetadataStore.load(for: packURL)
        let mapID = metadata?.mapID ?? packURL.deletingPathExtension().lastPathComponent
        let artifactSHA256s = Set([metadata?.primaryArtifact?.sha256, metadata?.legacyArtifact?.sha256]
            .compactMap { $0 }.filter { !$0.isEmpty })
        return SavedMapLocalRecord(
            packURL: packURL,
            mapID: mapID,
            acceptedSessionIDs: acceptedActiveSessionIDs(
                for: packURL,
                mapID: mapID
            ),
            displayName: displayName(forCachedPack: packURL),
            catalogMapEntryID: metadata?.catalogMapEntryID,
            primaryArtifact: metadata?.primaryArtifact,
            artifactSHA256s: artifactSHA256s,
            hasPendingCatalogSync: metadata?.catalogSyncState == "pending",
            catalogDeviceStreamTrust: metadata?.catalogDeviceStreamTrust,
            hasContours: metadata?.topography != nil
        )
    }

    private func acceptedActiveSessionIDs(
        for packURL: URL,
        mapID: String
    ) -> Set<String> {
        if let metadata = SavedMapArtifactMetadataStore.load(for: packURL),
           metadata.primaryArtifact?.isBikeMapStream == true,
           let signedReceipt = metadata.primaryArtifact?.signedManifestReceipt,
           !signedReceipt.isEmpty {
            return Set([
                signedReceipt,
                metadata.expectedActiveSessionID,
                metadata.lastTransferSessionID,
            ].compactMap { value in
                value?.isEmpty == false ? value : nil
            })
        }
        guard let archive = try? OfflineMapPackArchive(url: packURL),
              let manifest = try? archive.manifest(),
              manifest.mapId == mapID,
              let manifestEntry = archive.manifestEntry,
              let manifestData = try? archive.data(for: manifestEntry) else {
            return []
        }
        return [MapTransferSessionIdentity.make(
            mapId: mapID,
            manifestData: manifestData
        )]
    }

    private func transferIdentity(for packURL: URL) throws -> (mapID: String, sessionID: String) {
        if let metadata = SavedMapArtifactMetadataStore.load(for: packURL),
           metadata.primaryArtifact?.isBikeMapStream == true,
           let signedReceipt = metadata.primaryArtifact?.signedManifestReceipt,
           !signedReceipt.isEmpty {
            if metadata.lastTransferProtocol == 1,
               let legacySessionID = metadata.expectedActiveSessionID,
               !legacySessionID.isEmpty {
                return (metadata.mapID, legacySessionID)
            }
            return (metadata.mapID, signedReceipt)
        }
        let archive = try OfflineMapPackArchive(url: packURL)
        guard let manifestEntry = archive.manifestEntry,
              let mapID = try archive.manifest().mapId,
              !mapID.isEmpty else {
            throw OfflineMapPlatformError.invalidPack("manifest.json has no mapId")
        }
        return (
            mapID,
            MapTransferSessionIdentity.make(
                mapId: mapID,
                manifestData: try archive.data(for: manifestEntry)
            )
        )
    }

    /// An attempt to reach the map server failed and will be made again.
    private func noteMapServerRetry() {
        mapServerFailureStreak += 1
        statusMessage = String(localized: "reconnecting to map server")
        refreshMapServerWait()
    }

    /// The map server answered, or nothing is trying to reach it any more.
    private func noteMapServerReached() {
        mapServerFailureStreak = 0
        refreshMapServerWait()
    }

    private func refreshMapServerWait() {
        let isWaiting = OfflineMapFileTransferStall.onlyWaiting(
            serverOutOfReach: OfflineMapPollingRetryPolicy.isOutOfReach(
                failureStreak: mapServerFailureStreak
            ),
            transfers: Array(mapFileTransfers.values)
        )
        if isWaitingForMapServer != isWaiting { isWaitingForMapServer = isWaiting }
    }

    /// Fetches one map file and watches whether it moves. The transfer waits
    /// for the connection instead of failing, so a file that stops arriving
    /// would otherwise look like a download in full swing.
    private func watchedPackDownload(
        _ url: URL,
        _ constraints: OfflineMapDownloadConstraints,
        _ onProgress: @escaping @MainActor @Sendable (Double) -> Void,
        _ onByteProgress: @escaping @MainActor @Sendable (OfflineMapByteProgress) -> Void
    ) async throws -> URL {
        let transferID = UUID()
        mapFileTransfers[transferID] = OfflineMapFileTransferStall()
        refreshMapServerWait()
        let watch = Task { [weak self] in
            while !Task.isCancelled {
                guard let sleep = self?.mapServerRetrySleep else { return }
                do {
                    try await sleep(OfflineMapFileTransferStall.checkIntervalNanoseconds)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled,
                      self.mapFileTransfers[transferID] != nil else { return }
                self.mapFileTransfers[transferID]?.check()
                self.refreshMapServerWait()
            }
        }
        defer {
            watch.cancel()
            mapFileTransfers[transferID] = nil
            refreshMapServerWait()
        }
        return try await packDownload(
            url,
            constraints,
            { [weak self] fraction in
                self?.mapFileTransfers[transferID]?.note(fraction: fraction)
                onProgress(fraction)
            },
            { [weak self] byteProgress in
                self?.mapFileTransfers[transferID]?.note(byteProgress)
                onByteProgress(byteProgress)
            }
        )
    }

    private func runBusy(_ operation: @MainActor @escaping () async throws -> Void) async {
        activityCounter.begin()
        isBusy = activityCounter.isBusy
        errorMessage = nil
        defer {
            activityCounter.end()
            isBusy = activityCounter.isBusy
            if !isBusy { noteMapServerReached() }
        }
        do {
            try await operation()
        } catch is CancellationError {
            return
        } catch {
            errorMessage = riderMessage(for: error)
        }
    }

    /// The text for the rider. Technical details go to the diagnostics log.
    private func riderMessage(for error: Error) -> String {
        recordErrorDetails(error)
        return OfflineMapErrorText.riderMessage(for: error)
    }

    private func recordErrorDetails(_ error: Error) {
        // These describe themselves, and their causes are recorded where they occur.
        if error is OfflineMapPlatformError { return }
        let nsError = error as NSError
        var fields = [
            "errorDomain": nsError.domain,
            "errorCode": String(nsError.code),
            "mapId": lastTransferMapId,
        ]
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            fields["underlyingErrorDomain"] = underlying.domain
            fields["underlyingErrorCode"] = String(underlying.code)
        }
        diagnosticsRecorder?.record(category: .map, event: "operation_error", fields: fields)
    }
}

struct OfflineMapByteProgress: Equatable {
    let completedBytes: Int64
    let totalBytes: Int64

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(completedBytes) / Double(totalBytes), 0), 1)
    }

    var percentage: Int {
        Int((fraction * 100).rounded())
    }
}

nonisolated struct OfflineMapDownloadConstraints: Codable, Equatable {
    let exactBytes: Int64?
    let maximumBytes: Int64
    let allowedDownloadHosts: Set<String>?
    let artifactSHA256: String?

    init(
        exactBytes: Int64?,
        maximumBytes: Int64,
        allowedDownloadHosts: Set<String>? = nil,
        artifactSHA256: String? = nil
    ) {
        self.exactBytes = exactBytes
        self.maximumBytes = maximumBytes
        self.allowedDownloadHosts = allowedDownloadHosts
        self.artifactSHA256 = artifactSHA256
    }

    static let defaultMap = Self(
        exactBytes: nil,
        maximumBytes: BikeMapStreamFormat.maximumArtifactBytes,
        allowedDownloadHosts: nil
    )

    static func mapArtifact(_ artifact: OfflineMapArtifact?) throws -> Self {
        let exactBytes = artifact?.bytes
        if let exactBytes, exactBytes <= 0 {
            throw BikeMapStreamFormatError.invalidArtifactMetadata(
                "artifact byte count is invalid"
            )
        }
        let maximumBytes = BikeMapStreamFormat.maximumArtifactBytes
        if let exactBytes, exactBytes > maximumBytes {
            throw BikeMapStreamFormatError.invalidArtifactMetadata(
                "artifact exceeds the supported map size"
            )
        }
        return Self(
            exactBytes: exactBytes,
            maximumBytes: maximumBytes,
            allowedDownloadHosts: nil,
            artifactSHA256: artifact?.sha256
        )
    }

    static func catalogArtifact(
        _ artifact: OfflineMapArtifact,
        catalogHost: String,
        r2DownloadHost: String
    ) throws -> Self {
        let base = try mapArtifact(artifact)
        guard !catalogHost.isEmpty, !r2DownloadHost.isEmpty else {
            throw OfflineMapCatalogError.invalidConfiguration
        }
        return Self(
            exactBytes: base.exactBytes,
            maximumBytes: base.maximumBytes,
            allowedDownloadHosts: [catalogHost.lowercased(), r2DownloadHost.lowercased()],
            artifactSHA256: base.artifactSHA256
        )
    }

    static func topographyCompanion(
        _ artifact: OfflineMapArtifact,
        allowedDownloadHosts: Set<String>? = nil
    ) throws -> Self {
        guard artifact.isTopographyCompanion,
              artifact.mediaType ==
                OfflineMapTopographyCompanionPolicy.mediaType,
              artifact.filename.hasSuffix(".btopo"),
              (512...Int64(256 * 1024 * 1024)).contains(artifact.bytes),
              TopographyCompanionReceipt.isDigest(artifact.sha256),
              artifact.mapContentReceipt.map(
                TopographyCompanionReceipt.isDigest
              ) == true,
              artifact.intermediateSha256.map(
                TopographyCompanionReceipt.isDigest
              ) == true,
              artifact.sourcePolicySha256.map(
                TopographyCompanionReceipt.isDigest
              ) == true,
              artifact.attributionSha256.map(
                TopographyCompanionReceipt.isDigest
              ) == true else {
            throw OfflineMapCatalogError.invalidResponse
        }
        return Self(
            exactBytes: artifact.bytes,
            maximumBytes: 256 * 1024 * 1024,
            allowedDownloadHosts: allowedDownloadHosts,
            artifactSHA256: artifact.sha256
        )
    }
}

// One background session serves catalog and job downloads. Tasks are identified
// by immutable digest/length, not a short-lived grant URL. Completed bytes and
// opaque URLSession resume data remain private, excluded-from-backup app data.

final class OfflineMapPackDownloader: NSObject, URLSessionDownloadDelegate {
    private static let maximumErrorBodyBytes = 4 * 1024

    private let constraints: OfflineMapDownloadConstraints
    private let onProgress: @MainActor @Sendable (Double) -> Void
    private let onByteProgress: @MainActor @Sendable (OfflineMapByteProgress) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private var session: URLSession?

    private init(
        constraints: OfflineMapDownloadConstraints,
        onProgress: @escaping @MainActor @Sendable (Double) -> Void,
        onByteProgress: @escaping @MainActor @Sendable (OfflineMapByteProgress) -> Void
    ) {
        self.constraints = constraints
        self.onProgress = onProgress
        self.onByteProgress = onByteProgress
    }

    static func download(
        from url: URL,
        constraints: OfflineMapDownloadConstraints = .defaultMap,
        onProgress: @escaping @MainActor @Sendable (Double) -> Void,
        onByteProgress: @escaping @MainActor @Sendable (OfflineMapByteProgress) -> Void,
        configuration: URLSessionConfiguration = .default
    ) async throws -> URL {
        let downloader = OfflineMapPackDownloader(
            constraints: constraints,
            onProgress: onProgress,
            onByteProgress: onByteProgress
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                downloader.continuation = continuation
                configuration.timeoutIntervalForRequest = 120
                configuration.timeoutIntervalForResource = 60 * 60
                configuration.waitsForConnectivity = true
                let session = URLSession(configuration: configuration, delegate: downloader, delegateQueue: nil)
                downloader.session = session
                session.downloadTask(with: url).resume()
            }
        } onCancel: {
            downloader.session?.invalidateAndCancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if let exactBytes = constraints.exactBytes,
           totalBytesExpectedToWrite > 0,
           totalBytesExpectedToWrite != exactBytes {
            failDownload(
                downloadTask,
                error: BikeMapStreamFormatError.invalidArtifactMetadata(
                    "download content length does not match"
                )
            )
            return
        }
        let permittedBytes = constraints.exactBytes ?? constraints.maximumBytes
        guard totalBytesWritten <= permittedBytes else {
            failDownload(
                downloadTask,
                error: BikeMapStreamFormatError.invalidArtifactMetadata(
                    "download exceeds the declared map size"
                )
            )
            return
        }
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
        let byteProgress = OfflineMapByteProgress(
            completedBytes: totalBytesWritten,
            totalBytes: totalBytesExpectedToWrite
        )
        Task { @MainActor [onProgress, onByteProgress] in
            onProgress(progress)
            onByteProgress(byteProgress)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let allowedHosts = constraints.allowedDownloadHosts else {
            completionHandler(request)
            return
        }
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              url.port == nil,
              let host = url.host?.lowercased(),
              allowedHosts.contains(host) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        do {
            if let allowedHosts = constraints.allowedDownloadHosts {
                guard let finalURL = downloadTask.response?.url,
                      finalURL.scheme?.lowercased() == "https",
                      finalURL.port == nil,
                      let finalHost = finalURL.host?.lowercased(),
                      allowedHosts.contains(finalHost) else {
                    throw OfflineMapCatalogError.invalidResponse
                }
            }
            let values = try location.resourceValues(forKeys: [.fileSizeKey])
            guard let fileSize = values.fileSize else {
                throw BikeMapStreamFormatError.invalidArtifactMetadata(
                    "download size is unavailable"
                )
            }
            let downloadedBytes = Int64(fileSize)
            if let exactBytes = constraints.exactBytes {
                guard downloadedBytes == exactBytes else {
                    throw BikeMapStreamFormatError.invalidArtifactMetadata(
                        "download size does not match"
                    )
                }
            } else {
                guard downloadedBytes <= constraints.maximumBytes else {
                    throw BikeMapStreamFormatError.invalidArtifactMetadata(
                        "download exceeds the supported map size"
                    )
                }
            }
            try OfflineMapDownloadResponseValidator.validate(
                response: downloadTask.response,
                errorBody: Self.boundedErrorBody(at: location)
            )
            let temporaryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("zip")
            try FileManager.default.moveItem(at: location, to: temporaryURL)
            continuation?.resume(returning: temporaryURL)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
        session.finishTasksAndInvalidate()
    }

    private func failDownload(_ task: URLSessionDownloadTask, error: Error) {
        guard continuation != nil else { return }
        task.cancel()
        continuation?.resume(throwing: error)
        continuation = nil
        session?.invalidateAndCancel()
    }

    private static func boundedErrorBody(at url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maximumErrorBodyBytes + 1)) ?? Data()
        let prefix = data.prefix(maximumErrorBodyBytes)
        let value = String(decoding: prefix, as: UTF8.self)
        return data.count > maximumErrorBodyBytes ? value + "\u{2026}" : value
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error, continuation != nil {
            continuation?.resume(throwing: error)
            continuation = nil
        }
        session.finishTasksAndInvalidate()
    }
}
