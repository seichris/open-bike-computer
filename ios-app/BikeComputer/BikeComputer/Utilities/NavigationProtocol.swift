//
//  NavigationProtocol.swift
//  BikeComputer
//
//  Testable navigation helpers shared by route UI and BLE packet generation.
//

import Foundation
import CoreLocation
import MapKit

// Pointer identity can be visible while the renderer ACK is still pending.
nonisolated enum MapActivationVisibilityPolicy {
    static func hidesActiveSelection(activeMapID: String, activeSessionID: String?,
                                     activationStatus: String, activationMapID: String,
                                     activationSessionID: String) -> Bool {
        guard activationStatus != "installed", activationStatus != "idle" else { return false }
        // Session identity is published at begin(), before activation mapID is
        // known. A stale/empty mapID must not expose this provisional pointer.
        if let activeSessionID, !activeSessionID.isEmpty, !activationSessionID.isEmpty {
            return activeSessionID == activationSessionID
        }
        // Legacy descriptors without a session can only be fenced by map ID.
        return !activationMapID.isEmpty && activeMapID == activationMapID
    }
}

// Current renderer health is independent of a historical Installed receipt.
nonisolated struct MapSelectionHealth: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let bootID: String
    let revision: UInt64
    let state: String
    let root: String
    let operationID: String
    let mapID: String
    let sessionID: String
    let affectedOperationID: String

    var isValid: Bool {
        schemaVersion == 1 && MapOperationQueryPacket.make(operationID: bootID) != nil &&
        ["unknown", "ready", "degraded", "rolling_back", "rollback_failed"].contains(state) &&
        (operationID.isEmpty || MapOperationQueryPacket.make(operationID: operationID) != nil) &&
        (affectedOperationID.isEmpty || MapOperationQueryPacket.make(operationID: affectedOperationID) != nil) &&
        (root.isEmpty || Self.isInstallerRoot(root))
    }

    // Firmware reports installer roots without /sdcard, exactly as its
    // safeActiveRoot() accepts them: /VECTMAP or /VECTMAP/.maps/<safe ID>.
    static func isInstallerRoot(_ root: String) -> Bool {
        if root == "/VECTMAP" { return true }
        let prefix = "/VECTMAP/.maps/"
        guard root.hasPrefix(prefix) else { return false }
        let id = root.dropFirst(prefix.count)
        return !id.isEmpty && id.utf8.count <= 80 && !id.hasPrefix(".") && !id.contains("..") &&
            id.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                    $0 == 45 || $0 == 46 || $0 == 95
            }
    }
}

nonisolated struct MapSelectionHealthProjection {
    private(set) var health: MapSelectionHealth?
    private(set) var hasObservedHealth = false

    // A changed boot requires a new authenticated connection epoch. Revision
    // monotonicity is meaningful only within that pinned boot.
    mutating func apply(_ incoming: MapSelectionHealth?, fieldPresent: Bool,
                        activeRoot: String?, mapID: String?, sessionID: String?) -> Bool {
        hasObservedHealth = hasObservedHealth || fieldPresent
        guard let incoming else { return !hasObservedHealth } // old firmware only
        guard incoming.isValid else { return false }
        if let health {
            guard incoming.bootID == health.bootID, incoming.revision >= health.revision,
                  incoming.revision != health.revision || incoming == health else { return false }
            if !health.operationID.isEmpty && incoming.root == health.root &&
                incoming.mapID == health.mapID && incoming.sessionID == health.sessionID {
                guard incoming.operationID == health.operationID else { return false }
            }
        }
        guard (incoming.state == "unknown" && incoming.root.isEmpty) ||
              (incoming.root == activeRoot && !incoming.root.isEmpty &&
               incoming.mapID == mapID && incoming.sessionID == sessionID) else { return false }
        health = incoming
        return incoming.state == "ready" && incoming.revision > 0 &&
            !incoming.mapID.isEmpty && (!incoming.sessionID.isEmpty || incoming.operationID.isEmpty)
    }
}

// Durable operation queries are deliberately bounded and cannot carry delimiters.
nonisolated enum MapLibraryControlPacket {
    static func page(offset: Int) -> Data? {
        guard (0..<32).contains(offset), offset.isMultiple(of: 4) else { return nil }
        return Data("MTRNlibrary-page|\(offset)".utf8)
    }
    static func validSession(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 80 && !value.hasPrefix(".") && !value.contains("..") &&
            value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                (97...122).contains($0) || [45, 46, 95].contains($0) }
    }
    static func validReceipt(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func make(action: String, sessionID: String = "", manifestReceipt: String = "", requestID: String? = nil) -> Data? {
        if let requestID, requestID.utf8.count != 32 || !requestID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) { return nil }
        var command: String
        switch action {
        case "refresh": command = "library"
        case "auto", "manual": command = "library-\(action)"
        case "select", "remove":
            guard validSession(sessionID), validReceipt(manifestReceipt) else { return nil }
            command = "library-\(action)|\(sessionID)|\(manifestReceipt)"
        default: return nil
        }
        if let requestID, action == "select" || action == "remove" { command += "|" + requestID }
        return Data(("MTRN" + command).utf8)
    }
}

nonisolated enum MapOperationQueryPacket {
    static func make(operationID: String) -> Data? {
        guard operationID.utf8.count == 32,
              operationID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        return Data("MOPQ|\(operationID)".utf8)
    }
}

enum DeviceDestinationKind: String, Codable, Equatable {
    case favorite
    case recent
}

struct DeviceDestinationCatalogItem: Codable, Equatable {
    let token: UInt16
    let kind: DeviceDestinationKind
    let label: String
}

struct DeviceDestinationCatalogPayload: Codable, Equatable {
    let version: UInt8
    let generation: UInt32
    let items: [DeviceDestinationCatalogItem]
}

struct DeviceDestinationCatalogBuild {
    let payload: DeviceDestinationCatalogPayload
    let destinationsByToken: [UInt16: SavedDestination]
    let sourceFingerprint: String
}

enum DeviceDestinationCatalogGeneration {
    static func initial(
        randomValue: UInt32 = UInt32.random(in: 1...UInt32.max)
    ) -> UInt32 {
        randomValue == 0 ? 1 : randomValue
    }

    static func next(after current: UInt32) -> UInt32 {
        current == UInt32.max ? 1 : current + 1
    }
}

enum DeviceDestinationCatalogSyncPolicy {
    static func shouldPublish(
        force: Bool,
        lastFingerprint: String?,
        nextFingerprint: String
    ) -> Bool {
        force || lastFingerprint != nextFingerprint
    }
}

nonisolated enum DeviceDestinationLocationPolicy {
    static let maximumAge: TimeInterval = 5
    static let maximumHorizontalAccuracy: CLLocationAccuracy = 100
    static let maximumFutureSkew: TimeInterval = 5

    /// A route that starts at this position needs one from the last 5 s,
    /// good to 100 m. A prompt about the Bicino's map allows an older and
    /// coarser one; see `OfflineMapOnboardingPolicy.locationCanBackDevicePrompt`.
    static func isUsable(
        _ location: CLLocation,
        now: Date = Date(),
        maximumAge: TimeInterval = DeviceDestinationLocationPolicy.maximumAge,
        maximumHorizontalAccuracy: CLLocationAccuracy =
            DeviceDestinationLocationPolicy.maximumHorizontalAccuracy
    ) -> Bool {
        guard location.horizontalAccuracy >= 0,
              location.horizontalAccuracy <= maximumHorizontalAccuracy else {
            return false
        }
        let age = now.timeIntervalSince(location.timestamp)
        return age >= -maximumFutureSkew && age <= maximumAge
    }
}

enum DeviceDestinationRequestTiming {
    static let locationRefreshTimeout: TimeInterval = 5
    static let firmwareRequestTimeout: TimeInterval = 15
    // Leave enough time for the terminal DNST write to reach firmware before
    // its own pending-request timeout expires.
    static let appRequestDeadline: TimeInterval = 13
}

enum DeviceDestinationStatusRetryPolicy {
    static let maximumRetryCount = 2
    static let retryDelay: TimeInterval = 0.15

    static func shouldRetry(afterAttempt attempt: Int) -> Bool {
        attempt < maximumRetryCount
    }
}

enum DeviceDestinationCatalogBuilder {
    static let version: UInt8 = 1
    static let favoriteLimit = 3
    static let labelMaxBytes = 64

    static func build(
        favorites: [SavedDestination],
        generation: UInt32
    ) -> DeviceDestinationCatalogBuild {
        var selected: [(
            kind: DeviceDestinationKind,
            destination: SavedDestination,
            label: String
        )] = []
        var seenIdentities = Set<String>()

        for (index, destination) in favorites.enumerated() where selected.count < favoriteLimit {
            var label = utf8Prefix(destination.name, maxBytes: labelMaxBytes)
            if label.isEmpty, hasVisibleText(destination.name) {
                // A name the fonts cannot spell, such as an emoji alone, keeps its place
                // on the Bicino under its position among the phone's favorites.
                label = "Favorite \(index + 1)"
            }
            let identity = destinationIdentity(destination)
            guard !label.isEmpty,
                  seenIdentities.insert(identity).inserted else { continue }
            selected.append((.favorite, destination, label))
        }

        var destinationsByToken: [UInt16: SavedDestination] = [:]
        let items = selected.enumerated().map { index, entry in
            let token = UInt16(index + 1)
            destinationsByToken[token] = entry.destination
            return DeviceDestinationCatalogItem(
                token: token,
                kind: entry.kind,
                label: entry.label
            )
        }
        let fingerprintParts: [String] = selected.map { entry in
            let kind = entry.kind
            let destination = entry.destination
            let latitude = destination.latitude.map { String($0) } ?? "-"
            let longitude = destination.longitude.map { String($0) } ?? "-"
            return "\(kind.rawValue)|\(destination.id.uuidString)|\(latitude)|\(longitude)|\(destination.name)"
        }
        let fingerprint = fingerprintParts.joined(separator: "\u{1F}")

        return DeviceDestinationCatalogBuild(
            payload: DeviceDestinationCatalogPayload(
                version: version,
                generation: generation,
                items: items
            ),
            destinationsByToken: destinationsByToken,
            sourceFingerprint: fingerprint
        )
    }

    static func utf8Prefix(_ value: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var sanitized = ""
        for scalar in value.unicodeScalars {
            if scalar.value == 0 {
                continue
            }
            sanitized.unicodeScalars.append(
                CharacterSet.controlCharacters.contains(scalar) ? " " : scalar
            )
        }
        var result = DeviceText.drawable(sanitized)
        while result.utf8.count > maxBytes && !result.isEmpty {
            result.removeLast()
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func hasVisibleText(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            !CharacterSet.controlCharacters.contains(scalar)
                && !CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
    }

    private static func destinationIdentity(_ destination: SavedDestination) -> String {
        if let coordinate = destination.coordinate {
            return String(format: "coordinate|%.5f|%.5f", locale: Locale(identifier: "en_US_POSIX"),
                          coordinate.latitude, coordinate.longitude)
        }
        return "query|\(destination.name.lowercased())"
    }
}

enum DeviceDestinationCatalogChunker {
    static let headerSize = 7
    static let maxChunkCount = 160
    static let maxCatalogBytes = 4096

    static func frames(
        payload: DeviceDestinationCatalogPayload,
        transferID: UInt8,
        maximumWriteLength: Int
    ) -> [Data]? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(payload),
              data.count <= maxCatalogBytes,
              maximumWriteLength > headerSize else {
            return nil
        }

        let payloadLength = maximumWriteLength - headerSize
        let chunkCount = max(1, (data.count + payloadLength - 1) / payloadLength)
        guard chunkCount <= maxChunkCount, chunkCount <= Int(UInt8.max) else { return nil }

        return (0..<chunkCount).map { index in
            let start = index * payloadLength
            let end = min(start + payloadLength, data.count)
            var frame = Data(DeviceBLEProtocol.destinationCatalogChunkPrefix.utf8)
            frame.append(transferID)
            frame.append(UInt8(index))
            frame.append(UInt8(chunkCount))
            frame.append(data.subdata(in: start..<end))
            return frame
        }
    }
}

struct DeviceDestinationRequest: Equatable {
    let generation: UInt32
    let token: UInt16

    static func parse(_ data: Data) -> DeviceDestinationRequest? {
        guard data.count == 10,
              String(data: data.prefix(4), encoding: .utf8) ==
                DeviceBLEProtocol.destinationRequestPrefix else { return nil }
        return DeviceDestinationRequest(
            generation: data.readUInt32LE(at: 4),
            token: data.readUInt16LE(at: 8)
        )
    }
}

enum DeviceWorkoutStartRequest {
    static func matches(_ data: Data) -> Bool {
        data.count == 4 &&
            String(data: data, encoding: .utf8) ==
                DeviceBLEProtocol.workoutStartRequestPrefix
    }
}

enum DeviceDestinationStatusCode: UInt8, Equatable {
    case calculating = 1
    case started = 2
    case failed = 3
    case stale = 4
}

enum DeviceDestinationStatusPacketBuilder {
    static let messageMaxBytes = 64

    static func data(
        generation: UInt32,
        token: UInt16,
        status: DeviceDestinationStatusCode,
        message: String,
        maximumLength: Int = 11 + messageMaxBytes
    ) -> Data {
        var data = Data(DeviceBLEProtocol.destinationStatusPrefix.utf8)
        data.appendUInt32LE(generation)
        data.appendUInt16LE(token)
        data.append(status.rawValue)
        let availableMessageBytes = max(0, maximumLength - data.count)
        data.append(Data(DeviceDestinationCatalogBuilder.utf8Prefix(
            message,
            maxBytes: min(messageMaxBytes, availableMessageBytes)
        ).utf8))
        return data
    }
}

private extension Data {
    mutating func appendUInt16LE(_ value: UInt16) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value >> 16))
        append(UInt8(truncatingIfNeeded: value >> 24))
    }

    func readUInt16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        UInt32(self[offset]) |
            (UInt32(self[offset + 1]) << 8) |
            (UInt32(self[offset + 2]) << 16) |
            (UInt32(self[offset + 3]) << 24)
    }
}

enum RoutePolylineEndpoint {
    static func location(for polyline: MKPolyline) -> CLLocation? {
        let pointCount = polyline.pointCount
        guard pointCount > 0 else { return nil }

        var coordinate = CLLocationCoordinate2D()
        polyline.getCoordinates(&coordinate, range: NSRange(location: pointCount - 1, length: 1))
        return CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }
}

enum RouteProgress {
    private struct ProjectionCandidate {
        let crossTrackDistance: CLLocationDistance
        let distanceAlongPolyline: CLLocationDistance
    }

    private static let minimumAmbiguityTolerance: CLLocationDistance = 10

    static func remainingDistance(from location: CLLocation, in route: MKRoute) -> CLLocationDistance? {
        remainingDistance(
            from: location,
            along: route.polyline,
            referenceDistance: route.distance,
            preferredRemainingDistance: nil,
            ambiguityTolerance: minimumAmbiguityTolerance
        )
    }

    static func remainingDistance(
        from location: CLLocation,
        in step: MKRoute.Step,
        preferredRemainingDistance: CLLocationDistance? = nil,
        ambiguityTolerance: CLLocationDistance = minimumAmbiguityTolerance
    ) -> CLLocationDistance? {
        remainingDistance(
            from: location,
            along: step.polyline,
            referenceDistance: step.distance,
            preferredRemainingDistance: preferredRemainingDistance,
            ambiguityTolerance: ambiguityTolerance
        )
    }

    private static func remainingDistance(
        from location: CLLocation,
        along polyline: MKPolyline,
        referenceDistance: CLLocationDistance,
        preferredRemainingDistance: CLLocationDistance?,
        ambiguityTolerance requestedAmbiguityTolerance: CLLocationDistance
    ) -> CLLocationDistance? {
        let pointCount = polyline.pointCount
        guard pointCount > 1 else { return nil }

        let polylinePoints = polyline.points()
        let target = MKMapPoint(location.coordinate)
        var totalDistance: CLLocationDistance = 0
        var candidates: [ProjectionCandidate] = []

        for index in 0..<(pointCount - 1) {
            let start = polylinePoints[index]
            let end = polylinePoints[index + 1]
            let dx = end.x - start.x
            let dy = end.y - start.y
            let segmentLengthSquared = dx * dx + dy * dy
            let segmentLength = start.distance(to: end)

            if segmentLengthSquared > 0 {
                let rawProjection = ((target.x - start.x) * dx + (target.y - start.y) * dy) / segmentLengthSquared
                let projection = min(max(rawProjection, 0), 1)
                let projected = MKMapPoint(x: start.x + projection * dx, y: start.y + projection * dy)
                let distanceToSegment = target.distance(to: projected)
                candidates.append(ProjectionCandidate(
                    crossTrackDistance: distanceToSegment,
                    distanceAlongPolyline: totalDistance + start.distance(to: projected)
                ))
            }

            totalDistance += segmentLength
        }

        guard totalDistance > 0, !candidates.isEmpty else { return nil }

        let measuredDistance = referenceDistance.isFinite && referenceDistance > 0
            ? referenceDistance
            : totalDistance

        func remainingDistance(for candidate: ProjectionCandidate) -> CLLocationDistance {
            let scaledDistanceAlongPolyline =
                (candidate.distanceAlongPolyline / totalDistance) * measuredDistance
            return max(measuredDistance - scaledDistanceAlongPolyline, 0)
        }

        let closestCrossTrackDistance = candidates
            .map(\.crossTrackDistance)
            .min() ?? Double.greatestFiniteMagnitude
        let reportedAccuracy = location.horizontalAccuracy.isFinite && location.horizontalAccuracy >= 0
            ? location.horizontalAccuracy
            : 0
        let sanitizedAmbiguityTolerance = requestedAmbiguityTolerance.isFinite
            && requestedAmbiguityTolerance >= 0
            ? requestedAmbiguityTolerance
            : 0
        let ambiguityTolerance = max(
            max(reportedAccuracy, sanitizedAmbiguityTolerance),
            minimumAmbiguityTolerance
        )
        let plausibleCandidates = candidates.filter {
            $0.crossTrackDistance <= closestCrossTrackDistance + ambiguityTolerance
        }

        let selectedCandidate: ProjectionCandidate?
        if let preferredRemainingDistance,
           preferredRemainingDistance.isFinite,
           preferredRemainingDistance >= 0 {
            selectedCandidate = plausibleCandidates.min { lhs, rhs in
                let lhsProgressDelta = abs(remainingDistance(for: lhs) - preferredRemainingDistance)
                let rhsProgressDelta = abs(remainingDistance(for: rhs) - preferredRemainingDistance)
                if lhsProgressDelta == rhsProgressDelta {
                    return lhs.crossTrackDistance < rhs.crossTrackDistance
                }
                return lhsProgressDelta < rhsProgressDelta
            }
        } else {
            selectedCandidate = candidates.min {
                $0.crossTrackDistance < $1.crossTrackDistance
            }
        }

        guard let selectedCandidate else { return nil }
        return remainingDistance(for: selectedCandidate)
    }
}

enum RouteDeviation {
    static func distance(from location: CLLocation, to polyline: MKPolyline) -> CLLocationDistance? {
        let pointCount = polyline.pointCount
        guard pointCount > 0 else { return nil }

        let routePoints = polyline.points()
        let target = MKMapPoint(location.coordinate)
        if pointCount == 1 {
            return target.distance(to: routePoints[0])
        }

        var closestDistance = Double.greatestFiniteMagnitude
        for index in 0..<(pointCount - 1) {
            let start = routePoints[index]
            let end = routePoints[index + 1]
            let dx = end.x - start.x
            let dy = end.y - start.y
            let segmentLengthSquared = dx * dx + dy * dy

            guard segmentLengthSquared > 0 else {
                closestDistance = min(closestDistance, target.distance(to: start))
                continue
            }

            let rawProjection = ((target.x - start.x) * dx + (target.y - start.y) * dy) / segmentLengthSquared
            let projection = min(max(rawProjection, 0), 1)
            let projected = MKMapPoint(x: start.x + projection * dx, y: start.y + projection * dy)
            closestDistance = min(closestDistance, target.distance(to: projected))
        }

        return closestDistance.isFinite ? closestDistance : nil
    }
}

enum RouteStepSelection {
    static func closestNavigableStepIndex(
        to location: CLLocation,
        in route: MKRoute
    ) -> Int? {
        var candidates: [(index: Int, distance: CLLocationDistance)] = []
        for (index, step) in route.steps.enumerated() {
            if let distance = RouteDeviation.distance(from: location, to: step.polyline) {
                candidates.append((
                    index: index,
                    distance: distance
                ))
            }
        }
        guard let closestDistance = candidates.map(\.distance).min() else { return nil }

        let horizontalAccuracy = location.horizontalAccuracy
        let ambiguityTolerance = horizontalAccuracy.isFinite && horizontalAccuracy >= 0
            ? max(horizontalAccuracy, 5)
            : 5

        // Prefer the earliest step whenever multiple route segments are within the
        // current fix's uncertainty. Distance traveled while a request is pending
        // cannot prove forward route progress (for example after an out-and-back).
        return candidates
            .filter { $0.distance <= closestDistance + ambiguityTolerance }
            .map(\.index)
            .min()
    }
}

struct RouteDeviationDetector {
    let distanceThreshold: CLLocationDistance
    let requiredConsecutiveSamples: Int
    let maxHorizontalAccuracy: CLLocationAccuracy
    private(set) var consecutiveOffRouteSamples = 0

    init(
        distanceThreshold: CLLocationDistance = 30,
        requiredConsecutiveSamples: Int = 3,
        maxHorizontalAccuracy: CLLocationAccuracy = 50
    ) {
        self.distanceThreshold = distanceThreshold
        self.requiredConsecutiveSamples = max(requiredConsecutiveSamples, 1)
        self.maxHorizontalAccuracy = maxHorizontalAccuracy
    }

    mutating func reset() {
        consecutiveOffRouteSamples = 0
    }

    func isEligible(horizontalAccuracy: CLLocationAccuracy) -> Bool {
        horizontalAccuracy.isFinite &&
            horizontalAccuracy >= 0 &&
            horizontalAccuracy <= maxHorizontalAccuracy
    }

    func isOffRoute(
        distanceToRoute: CLLocationDistance,
        horizontalAccuracy: CLLocationAccuracy
    ) -> Bool {
        guard distanceToRoute.isFinite,
              isEligible(horizontalAccuracy: horizontalAccuracy) else {
            return false
        }

        let accuracyAdjustedThreshold = max(distanceThreshold, horizontalAccuracy * 2)
        return distanceToRoute > accuracyAdjustedThreshold
    }

    mutating func shouldReroute(
        distanceToRoute: CLLocationDistance,
        horizontalAccuracy: CLLocationAccuracy
    ) -> Bool {
        guard isOffRoute(
            distanceToRoute: distanceToRoute,
            horizontalAccuracy: horizontalAccuracy
        ) else {
            reset()
            return false
        }

        consecutiveOffRouteSamples += 1
        guard consecutiveOffRouteSamples >= requiredConsecutiveSamples else { return false }

        reset()
        return true
    }
}

enum RouteEndpointSelection {
    static func sourceEndpoint(hasSelectedSource: Bool, sourceAddress: String) -> RouteEndpoint {
        hasSelectedSource ? .query(sourceAddress) : .currentLocation
    }
}

enum RouteInitialLocation {
    static func location(for coordinate: CLLocationCoordinate2D) -> CLLocation {
        return CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }
}

enum RouteTransportTypes {
    static let cycling = MKDirectionsTransportType(rawValue: 1 << 3)
}


enum NavigationHeading {
    static func normalized(_ raw: Double?) -> Double? {
        guard let raw, raw.isFinite, raw >= 0 else { return nil }
        let wrapped = raw.truncatingRemainder(dividingBy: 360)
        return wrapped >= 0 ? wrapped : wrapped + 360
    }

    static func bearing(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D
    ) -> CLLocationDirection? {
        let lat1 = start.latitude * .pi / 180
        let lat2 = end.latitude * .pi / 180
        let deltaLongitude = (end.longitude - start.longitude) * .pi / 180
        let y = sin(deltaLongitude) * cos(lat2)
        let x = cos(lat1) * sin(lat2) -
            sin(lat1) * cos(lat2) * cos(deltaLongitude)
        guard abs(x) > 1e-12 || abs(y) > 1e-12 else { return nil }
        // atan2 yields (-180, 180]; `normalized` treats a negative value as
        // Core Location's invalid-course sentinel, so bring every westward
        // bearing into [0, 360) first or a leg heading west, or due north
        // with the slightest westward skew, would be dropped and the last
        // valid course would stick.
        let degrees = atan2(y, x) * 180 / .pi
        return normalized(degrees < 0 ? degrees + 360 : degrees)
    }
}

struct NavigationCourseResolver {
    private(set) var navigationEpoch: UInt32 = 0
    private(set) var lastValidCourse: CLLocationDirection?

    mutating func reset(epoch: UInt32) {
        navigationEpoch = epoch
        lastValidCourse = nil
    }

    mutating func resolve(
        measuredCourse: CLLocationDirection?,
        routeBearing: CLLocationDirection?,
        navigationActive: Bool
    ) -> CLLocationDirection? {
        guard navigationActive else {
            lastValidCourse = nil
            return NavigationHeading.normalized(measuredCourse)
        }
        if let measured = NavigationHeading.normalized(measuredCourse) {
            lastValidCourse = measured
            return measured
        }
        if let route = NavigationHeading.normalized(routeBearing) {
            lastValidCourse = route
            return route
        }
        return lastValidCourse
    }
}

struct RouteGeometryProjection {
    let segmentIndex: Int
    let fraction: Double
    let coordinate: CLLocationCoordinate2D
    let distanceSquared: Double
    let distanceMeters: CLLocationDistance
}

enum RouteGeometryMath {
    private static func projectedXY(
        _ coordinate: CLLocationCoordinate2D,
        referenceLatitude: CLLocationDegrees
    ) -> (x: Double, y: Double) {
        let latitudeRadians = referenceLatitude * .pi / 180
        return (
            coordinate.longitude * cos(latitudeRadians),
            coordinate.latitude
        )
    }

    static func nearestProjection(
        to coordinate: CLLocationCoordinate2D,
        on points: [CLLocationCoordinate2D],
        segmentRange: ClosedRange<Int>? = nil
    ) -> RouteGeometryProjection? {
        guard points.count >= 2 else { return nil }
        let referenceLatitude = coordinate.latitude
        let target = projectedXY(coordinate, referenceLatitude: referenceLatitude)
        var best: RouteGeometryProjection?

        let lastSegmentIndex = points.count - 2
        let lowerBound = max(0, segmentRange?.lowerBound ?? 0)
        let upperBound = min(lastSegmentIndex, segmentRange?.upperBound ?? lastSegmentIndex)
        guard lowerBound <= upperBound else { return nil }

        for index in lowerBound...upperBound {
            let start = projectedXY(points[index], referenceLatitude: referenceLatitude)
            let end = projectedXY(points[index + 1], referenceLatitude: referenceLatitude)
            let segmentX = end.x - start.x
            let segmentY = end.y - start.y
            let lengthSquared = segmentX * segmentX + segmentY * segmentY
            guard lengthSquared > 0 else { continue }
            let unclamped = ((target.x - start.x) * segmentX +
                             (target.y - start.y) * segmentY) / lengthSquared
            let fraction = min(max(unclamped, 0), 1)
            let projectedX = start.x + segmentX * fraction
            let projectedY = start.y + segmentY * fraction
            let deltaX = target.x - projectedX
            let deltaY = target.y - projectedY
            let distanceSquared = deltaX * deltaX + deltaY * deltaY
            let projectedCoordinate = CLLocationCoordinate2D(
                latitude: points[index].latitude +
                    (points[index + 1].latitude - points[index].latitude) * fraction,
                longitude: points[index].longitude +
                    (points[index + 1].longitude - points[index].longitude) * fraction
            )
            if best == nil || distanceSquared < best!.distanceSquared {
                let distanceMeters = CLLocation(
                    latitude: coordinate.latitude,
                    longitude: coordinate.longitude
                ).distance(from: CLLocation(
                    latitude: projectedCoordinate.latitude,
                    longitude: projectedCoordinate.longitude
                ))
                best = RouteGeometryProjection(
                    segmentIndex: index,
                    fraction: fraction,
                    coordinate: projectedCoordinate,
                    distanceSquared: distanceSquared,
                    distanceMeters: distanceMeters
                )
            }
        }
        return best
    }

    static func bearing(
        for projection: RouteGeometryProjection,
        routePoints: [CLLocationCoordinate2D]
    ) -> CLLocationDirection? {
        guard projection.segmentIndex >= 0,
              projection.segmentIndex + 1 < routePoints.count else {
            return nil
        }
        return NavigationHeading.bearing(
            from: routePoints[projection.segmentIndex],
            to: routePoints[projection.segmentIndex + 1]
        )
    }

    static func bearingNear(
        _ coordinate: CLLocationCoordinate2D,
        routePoints: [CLLocationCoordinate2D]
    ) -> CLLocationDirection? {
        guard let projection = nearestProjection(to: coordinate, on: routePoints) else {
            return nil
        }
        return bearing(for: projection, routePoints: routePoints)
    }

    /// The retained packet contains route geometry only: the exact projection
    /// followed by future route vertices. The firmware prepends its *current*
    /// presented rider pose every frame. Including the rider here would retain
    /// a stale off-route connector until the next window refresh and could
    /// make closest-segment heading resolution jump away from the route.
    static func slidingWindow(
        riderCoordinate: CLLocationCoordinate2D,
        routePoints: [CLLocationCoordinate2D],
        maximumPointCount: Int,
        projection knownProjection: RouteGeometryProjection? = nil
    ) -> [CLLocationCoordinate2D] {
        guard maximumPointCount > 0 else { return [] }
        guard routePoints.count >= 2 else { return [] }
        let projection: RouteGeometryProjection
        if let knownProjection {
            projection = knownProjection
        } else if let nearest = nearestProjection(
            to: riderCoordinate,
            on: routePoints
        ) {
            projection = nearest
        } else {
            return []
        }

        var result = [projection.coordinate]

        var nextIndex = projection.segmentIndex + 1
        while nextIndex < routePoints.count && result.count < maximumPointCount {
            let next = routePoints[nextIndex]
            if let last = result.last {
                let lastLocation = CLLocation(latitude: last.latitude, longitude: last.longitude)
                let nextLocation = CLLocation(latitude: next.latitude, longitude: next.longitude)
                if lastLocation.distance(from: nextLocation) <= 0.25 {
                    nextIndex += 1
                    continue
                }
            }
            result.append(next)
            nextIndex += 1
        }
        return result
    }
}

/// Epoch-scoped, bounded route matching. Once a rider has established forward
/// progress, self-intersections and nearby return lanes cannot snap the match
/// to an arbitrarily old segment. A fix far from the bounded window performs a
/// global reacquisition, which preserves deliberate large backtracking and
/// off-route recovery. Replacing a route must reset the matcher.
struct RouteProgressMatcher {
    private(set) var segmentIndex: Int?
    let lookBehindSegments: Int
    let lookAheadSegments: Int
    let reacquireDistanceMeters: CLLocationDistance

    init(
        lookBehindSegments: Int = 3,
        lookAheadSegments: Int = 48,
        reacquireDistanceMeters: CLLocationDistance = 75
    ) {
        self.lookBehindSegments = max(lookBehindSegments, 0)
        self.lookAheadSegments = max(lookAheadSegments, 1)
        self.reacquireDistanceMeters = max(reacquireDistanceMeters, 1)
    }

    mutating func reset() {
        segmentIndex = nil
    }

    mutating func projection(
        to coordinate: CLLocationCoordinate2D,
        on points: [CLLocationCoordinate2D]
    ) -> RouteGeometryProjection? {
        guard points.count >= 2 else {
            segmentIndex = nil
            return nil
        }

        if let segmentIndex {
            let lastSegment = points.count - 2
            let localRange = ClosedRange(
                uncheckedBounds: (
                    lower: max(0, segmentIndex - lookBehindSegments),
                    upper: min(lastSegment, segmentIndex + lookAheadSegments)
                )
            )
            if let local = RouteGeometryMath.nearestProjection(
                to: coordinate,
                on: points,
                segmentRange: localRange
            ), local.distanceMeters <= reacquireDistanceMeters {
                self.segmentIndex = local.segmentIndex
                return local
            }
        }

        let global = RouteGeometryMath.nearestProjection(to: coordinate, on: points)
        segmentIndex = global?.segmentIndex
        return global
    }
}

enum RouteGeometryTransmissionPolicy {
    /// Refresh when the bounded matcher advances to another segment. The
    /// caller rate-limits this decision, so short segments are coalesced while
    /// loops and self-intersections promptly receive a new unambiguous forward
    /// window. Firmware treats route revisions as live-foreground input, not a
    /// reason to cancel an in-flight 3D base render.
    static func shouldSend(
        currentSegmentIndex: Int,
        lastSentSegmentIndex: Int?,
        maximumPointCount: Int
    ) -> Bool {
        guard maximumPointCount > 0, currentSegmentIndex >= 0 else { return false }
        guard let lastSentSegmentIndex else { return true }
        return currentSegmentIndex != lastSentSegmentIndex
    }
}

enum DeviceGPSPacketBuilder {
    static let invalidHeadingDegrees = UInt16.max
    static let invalidSpeedCmps = UInt16.max
    static let invalidRouteRemainingMeters = UInt32.max
    static let unavailableQualityValue = UInt16.max
    static let qualityV1Schema: UInt8 = 1
    static let qualityFixValid: UInt8 = 1 << 0
    static let qualityAccuracyAvailable: UInt8 = 1 << 1
    static let futureTimestampTolerance: TimeInterval = 1

    static func data(
        lat: Double,
        lon: Double,
        heading: Double? = nil,
        unixTime: UInt32 = UInt32(Date().timeIntervalSince1970),
        speedMetersPerSecond: Double? = nil,
        altitudeMeters: Double? = nil,
        distanceTraveledMeters: Double? = nil,
        elapsedSeconds: TimeInterval? = nil,
        routeRemainingMeters: Double? = nil,
        horizontalAccuracyMeters: Double? = nil,
        locationTimestamp: Date? = nil,
        includeRideDetectionQuality: Bool = false,
        now: Date = Date()
    ) -> Data {
        let sampleClock = RideGPSSampleClock(timestamp: locationTimestamp, now: now, uptime: 0)
        return RideGPSPacketEncoder.data(
            lat: lat, lon: lon, heading: heading, unixTime: unixTime,
            speed: speedMetersPerSecond, altitude: altitudeMeters,
            distance: distanceTraveledMeters, elapsed: elapsedSeconds,
            remaining: routeRemainingMeters, accuracy: horizontalAccuracyMeters,
            sampleAgeMs: sampleClock.ageMilliseconds(at: 0),
            includeQuality: includeRideDetectionQuality
        )
    }
}

/// Compatibility boundary for the GPS heading field. Firmware that did not
/// advertise the explicit invalid-heading capability interprets every UInt16
/// as a real heading, so preserve its historical zero fallback. Once bit 13
/// is negotiated, nil can use DeviceGPSPacketBuilder.invalidHeadingDegrees and
/// the firmware is free to resolve course from the route instead of north.
enum DeviceGPSHeadingWirePolicy {
    static func heading(
        _ heading: CLLocationDirection?,
        supportsExplicitInvalidHeading: Bool
    ) -> CLLocationDirection? {
        if supportsExplicitInvalidHeading {
            return NavigationHeading.normalized(heading)
        }
        return NavigationHeading.normalized(heading) ?? 0
    }
}

/// Cyrillic in the letters English texts use for it ("Тверская улица" as
/// "Tverskaya ulitsa"). The system's transliteration is the scholarly one
/// ("Tverskaâ ulica", "Puškinʺ"), which reads wrongly once its marks are gone.
/// One table serves every language: a letter Russian does not have gets its
/// usual value, a letter the table does not hold is left for the system, and
/// a Ukrainian "и" or "г" comes out as the Russian letter does.
nonisolated enum CyrillicSpelling {
    private static let letters: [Unicode.Scalar: String] = [
        "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "yo", "ж": "zh", "з": "z",
        "и": "i", "й": "y", "к": "k", "л": "l", "м": "m", "н": "n", "о": "o", "п": "p", "р": "r",
        "с": "s", "т": "t", "у": "u", "ф": "f", "х": "kh", "ц": "ts", "ч": "ch", "ш": "sh",
        "щ": "shch", "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
        // Ukrainian and Belarusian
        "є": "ye", "і": "i", "ї": "yi", "ґ": "g", "ў": "u",
        // Serbian and Macedonian
        "ђ": "dj", "ј": "j", "љ": "lj", "њ": "nj", "ћ": "c", "џ": "dz", "ѓ": "gj", "ќ": "kj", "ѕ": "dz",
    ]
    private static let vowels: Set<Unicode.Scalar> = [
        "а", "е", "ё", "и", "о", "у", "ы", "э", "ю", "я", "є", "і", "ї",
    ]

    static func spelled(_ text: String) -> String {
        // Composed first: "й" and "ё" may arrive as a letter and a mark.
        let scalars = Array(text.precomposedStringWithCanonicalMapping.unicodeScalars)
        guard scalars.contains(where: { letters[lowercase($0)] != nil }) else { return text }

        var result = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            let letter = lowercase(scalar)
            guard var latin = letters[letter] else {
                result.append(scalar)
                index += 1
                continue
            }
            let previous = index > 0 ? lowercase(scalars[index - 1]) : nil
            let next = index + 1 < scalars.count ? lowercase(scalars[index + 1]) : nil
            var taken = 1
            switch letter {
            case "ъ":
                // Bulgarian writes a vowel with it ("Търново"). In Russian it
                // stands before a vowel or, in old spelling, ends the word.
                if let next, letters[next] != nil, !vowels.contains(next) { latin = "a" }
            case "ь":
                if next == "о" { latin = "y" }
            case "е":
                if previous == "ъ" || previous == "ь" { latin = "ye" }
            case "и", "ы":
                // "Невский", "Красный": the ending is written with one "y".
                let afterNext = index + 2 < scalars.count ? scalars[index + 2] : nil
                if next == "й", !(afterNext?.properties.isAlphabetic ?? false) {
                    latin = "y"
                    taken = 2
                }
            default:
                break
            }
            if scalar.properties.isUppercase, let first = latin.first {
                let after = index + taken < scalars.count ? scalars[index + taken] : nil
                let before = index > 0 ? scalars[index - 1] : nil
                // "ШОССЕ" is "SHOSSE" and "Шоссе" is "Shosse": the next letter
                // decides, and the one before when the word ends here.
                let allCapitals: Bool
                if let after, after.properties.isAlphabetic {
                    allCapitals = after.properties.isUppercase
                } else {
                    allCapitals = before?.properties.isUppercase ?? false
                }
                latin = latin.count == 1 || allCapitals
                    ? latin.uppercased()
                    : first.uppercased() + latin.dropFirst()
            }
            result.append(contentsOf: latin.unicodeScalars)
            index += taken
        }
        return String(result)
    }

    private static func lowercase(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        let mapped = scalar.properties.lowercaseMapping.unicodeScalars
        return mapped.count == 1 ? mapped[mapped.startIndex] : scalar
    }
}

/// Text the Bicino can draw. Its fonts hold ASCII, the degree sign and the
/// bullet, so every other character is spelled in ASCII first ("Straße" as
/// "Strasse", "Тверская улица" as "Tverskaya ulitsa") and left out when it
/// has no spelling. The phone's own screens keep the text as it is.
nonisolated enum DeviceText {
    private static let spelling = StringTransform("Any-Latin; Latin-ASCII")
    private static let degreeSign: Unicode.Scalar = "\u{B0}"
    private static let bullet: Unicode.Scalar = "\u{2022}"

    static func drawable(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.utf8.allSatisfy({ $0 < 0x80 }) else { return trimmed }
        let cyrillic = CyrillicSpelling.spelled(trimmed)
        let spelled = cyrillic.applyingTransform(spelling, reverse: false) ?? cyrillic
        var drawn = String.UnicodeScalarView()
        for scalar in spelled.unicodeScalars
        where scalar.isASCII || scalar == degreeSign || scalar == bullet {
            drawn.append(scalar)
        }
        // A character that was left out, or spelled with a space of its own,
        // must not leave two spaces behind.
        return String(drawn).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }
}

enum NavigationPacketBuilder {
    static let protocolMaxBytes = 96
    static let instructionMaxBytes = 63

    /// The packet in at most `maxLength` bytes (the negotiated write length
    /// or the protocol's 96). With the step's `turn`, the instruction is
    /// written to fit: the street gives way before the maneuver, the exit or
    /// a walk notice. Without one (off route, a fixed text) it is cut.
    static func data(from packet: String, maxLength: Int, turn: NavigationTurnV1? = nil) -> Data? {
        guard maxLength > 0 else { return nil }

        let parts = packet.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }

        let prefix = "\(parts[0])|\(parts[1])|"
        guard let prefixData = prefix.data(using: .utf8), prefixData.count < maxLength else {
            return nil
        }

        let maxInstructionBytes = min(instructionMaxBytes, maxLength - prefixData.count)
        guard maxInstructionBytes > 0 else { return nil }

        // Spelled for the Bicino's fonts before the cut, so the 63 bytes hold
        // as much of the instruction as they can.
        var instruction = turn.map {
            NavigationInstructionWriterV1.deviceSentence(
                for: $0, maximumBytes: maxInstructionBytes, spelling: DeviceText.drawable
            )
        } ?? DeviceText.drawable(String(parts[2]))
        if instruction.isEmpty {
            instruction = "Continue"
        }
        while let instructionData = instruction.data(using: .utf8), instructionData.count > maxInstructionBytes {
            guard !instruction.isEmpty else { return nil }
            instruction.removeLast()
        }
        instruction = instruction.trimmingCharacters(in: .whitespaces)
        if instruction.isEmpty {
            instruction = "Continue"
        }

        return "\(prefix)\(instruction)".data(using: .utf8)
    }
}

struct NavigationManeuverSnapshot: Equatable {
    static let maximumTransportDistance = Int(UInt16.max)

    let iconID: Int
    let distance: Int
    let instruction: String
    /// The step as data, so the packet's instruction can be fitted to the
    /// write length; nil for a fixed text such as off route.
    var turn: NavigationTurnV1? = nil

    var packet: String {
        let transportDistance = min(max(distance, 0), Self.maximumTransportDistance)
        return "\(iconID)|\(transportDistance)|\(instruction)"
    }
}

struct NavigationSendTracker {
    let distanceThreshold: Int
    private var lastSentSnapshot: NavigationManeuverSnapshot?

    init(distanceThreshold: Int) {
        self.distanceThreshold = distanceThreshold
    }

    mutating func reset() {
        lastSentSnapshot = nil
    }

    mutating func resetForReadinessRetry() {
        lastSentSnapshot = nil
    }

    mutating func markSent(_ snapshot: NavigationManeuverSnapshot) {
        lastSentSnapshot = snapshot
    }

    func shouldSend(_ snapshot: NavigationManeuverSnapshot) -> Bool {
        guard let lastSentSnapshot else {
            return true
        }

        if snapshot.instruction != lastSentSnapshot.instruction {
            return true
        }

        if snapshot.iconID != lastSentSnapshot.iconID {
            return true
        }

        return abs(snapshot.distance - lastSentSnapshot.distance) >= distanceThreshold
    }
}

// Exact SD-independent OTA result. Omitted/disabled status is never success.
struct FirmwareOperationReceipt: Codable, Equatable, Sendable {
    let protocolVersion: Int
    let operationId: String?
    let imageSha256: String?
    let result: String?
    let admissionRevision: UInt32?
    let admissionEpoch: String?

    func matches(operationID: String?, image: String?) -> Bool {
        protocolVersion == 1 && operationID != nil && image != nil &&
        operationId == operationID && imageSha256 == image
    }
}

/// CAP2 board display TLV (`boardDisplayTLVType`), negotiated by extended
/// feature bit 4. Absent metadata preserves old firmware behavior; an advertised
/// but malformed record is rejected by the capability transaction as a whole.
struct DeviceDisplayMetadata: Equatable {
    let displayKind: UInt8
    let inputFlags: UInt8
    let width: UInt16
    let height: UInt16
    let supportedSettings: UInt8

    init?(payload: Data) {
        let bytes = Array(payload)
        guard bytes.count == Int(RideBLEGeneratedProtocolV1.boardDisplayPayloadBytes),
              bytes[0] == RideBLEGeneratedProtocolV1.boardDisplayVersion,
              bytes[1] == 1 || bytes[1] == 2,
              bytes[2] & ~3 == 0, bytes[2] != 0,
              bytes[7] & ~31 == 0 else { return nil }
        displayKind = bytes[1]
        inputFlags = bytes[2]
        width = UInt16(bytes[3]) | UInt16(bytes[4]) << 8
        height = UInt16(bytes[5]) | UInt16(bytes[6]) << 8
        supportedSettings = bytes[7]
        guard width > 0, height > 0, width <= 2048, height <= 2048 else { return nil }
        if displayKind == 2 && supportedSettings & 1 != 0 { return nil }
    }

    var isEPaper: Bool { displayKind == 2 }
    var supportsBrightness: Bool { supportedSettings & 1 != 0 }
    var supportsTapToCycle: Bool { inputFlags & 2 != 0 && supportedSettings & 4 != 0 }
    var supportsContinuousCamera: Bool { supportedSettings & 8 != 0 }
    var supportsDisconnectedSleep: Bool { supportedSettings & 16 != 0 }
}

/// CAP2 TLV type 5: which position sources the device has (bit 0 phone
/// positions over BLE, bit 1 an onboard GNSS receiver) and its receiver module.
struct DevicePositionSourceMetadata: Equatable {
    static let phoneSourceFlag: UInt8 = 1
    static let gnssSourceFlag: UInt8 = 2

    let sourceFlags: UInt8
    let receiverModule: UInt8

    init?(payload: Data) {
        let bytes = Array(payload)
        guard bytes.count == Int(RideBLEGeneratedProtocolV1.positionSourcePayloadBytes),
              bytes[0] == RideBLEGeneratedProtocolV1.positionSourceVersion,
              bytes[1] & ~3 == 0, bytes[1] & Self.phoneSourceFlag != 0,
              bytes[2] <= 1, bytes[3] == 0 else { return nil }
        // The GNSS flag and a receiver module come together or not at all.
        guard (bytes[1] & Self.gnssSourceFlag != 0) == (bytes[2] != 0) else { return nil }
        sourceFlags = bytes[1]
        receiverModule = bytes[2]
    }

    var hasGNSSReceiver: Bool { sourceFlags & Self.gnssSourceFlag != 0 }
    var receiverName: String? {
        switch receiverModule {
        case 1: return "Quectel LC76G"
        default: return nil
        }
    }
    /// Copy for the device details: the phone alone, or the receiver first.
    var label: String {
        if let receiverName { return String(localized: "Device GNSS (\(receiverName)), iPhone when no fix") }
        return "iPhone"
    }
}

/// The device's live position-source report from its `DSTS` status: which
/// input populates its position record now and, where a receiver is fitted,
/// the receiver's state. Diagnostic; it carries no coordinate.
struct DevicePositionSourceStatus: Equatable {
    let active: String
    let uptimeMs: Int?
    let gnssFitted: Bool
    let module: String?
    let transport: String?
    let present: Bool?
    let locked: Bool?
    let fixValid: Bool?
    let satellites: Int?
    let fixes: Int?
    let sentences: Int?
    let invalid: Int?
    let lastFixAgeMs: Int?
    let resetPulses: Int?

    init?(json: [String: Any]) {
        guard let active = json["active"] as? String,
              ["none", "phone", "gnss"].contains(active),
              let gnssFitted = json["gnssFitted"] as? Bool else { return nil }
        self.active = active
        self.gnssFitted = gnssFitted
        uptimeMs = (json["uptimeMs"] as? NSNumber)?.intValue
        module = json["module"] as? String
        transport = json["transport"] as? String
        present = json["present"] as? Bool
        locked = json["locked"] as? Bool
        fixValid = json["fixValid"] as? Bool
        satellites = (json["satellites"] as? NSNumber)?.intValue
        fixes = (json["fixes"] as? NSNumber)?.intValue
        sentences = (json["sentences"] as? NSNumber)?.intValue
        invalid = (json["invalid"] as? NSNumber)?.intValue
        lastFixAgeMs = (json["lastFixAgeMs"] as? NSNumber)?.intValue
        resetPulses = (json["resetPulses"] as? NSNumber)?.intValue
    }

    var activeLabel: String {
        switch active {
        case "gnss": return String(localized: "Device GNSS")
        case "phone": return "iPhone"
        default: return String(localized: "none yet")
        }
    }

    var receiverLabel: String {
        guard gnssFitted else { return String(localized: "not fitted") }
        switch module {
        case "lc76g": return "Quectel LC76G"
        case let name?: return name
        default: return String(localized: "fitted")
        }
    }

    var fixLabel: String {
        guard gnssFitted else { return String(localized: "n/a") }
        if fixValid == true {
            // The device holds the last interval's state; a fix older than
            // the arbiter's three-second hold no longer feeds the record.
            if let lastFixAgeMs, lastFixAgeMs > 3000 {
                return String(localized: "stale, last fix \(lastFixAgeMs / 1000) s ago")
            }
            return String(localized: "valid")
        }
        if locked == true { return String(localized: "no fix yet") }
        return present == true ? String(localized: "waiting for sentences") : String(localized: "receiver not answering")
    }

    var sentencesLabel: String {
        guard let sentences else { return String(localized: "unknown") }
        let invalidCount = invalid ?? 0
        return String(localized: "\(sentences) valid, \(invalidCount) invalid")
    }

    var lastFixLabel: String {
        guard let lastFixAgeMs else { return String(localized: "never") }
        return lastFixAgeMs < 1000 ? String(localized: "now") : String(localized: "\(lastFixAgeMs / 1000) s ago")
    }

    var uptimeLabel: String {
        guard let uptimeMs else { return String(localized: "unknown") }
        let seconds = uptimeMs / 1000
        return String(format: "%d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
    }
}
